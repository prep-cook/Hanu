"""End-to-end mock-gateway paired A/B evaluation checks for RFC v2 Phase 3."""

from __future__ import annotations

import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
from typing import Any, Callable

if not __debug__:
    raise SystemExit("eval_ab.py requires Python assertions")

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.rsi_eval import schema as eval_schema  # noqa: E402

HANU_EVAL_BIN = REPO_ROOT / "tools" / "hanu-eval"
CANDIDATE_RULE_MARKER = "keep active build requirements"
OBSOLETE_MARKER = "TEMP_OBSOLETE_NOTE_99"
REQUIREMENT_MARKER = "offline-build-system-empty-dir"
API_KEY_VALUE = "fixture-eval-phase3-key"


def _sha256_tree(root: Path) -> str:
    """Hash relative paths, file modes, symlink targets, and file bytes without mutating anything."""
    h = hashlib.sha256()
    root_real = Path(os.path.realpath(root))
    for cur_str, dirs, files in os.walk(root_real, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        cur = Path(cur_str)
        h.update(f"D:{cur.relative_to(root_real).as_posix()}\n".encode("utf-8"))
        for name in dirs:
            dp = cur / name
            if os.path.islink(dp):
                h.update(f"L:{dp.relative_to(root_real).as_posix()}->{os.readlink(dp)}\n".encode("utf-8"))
        for name in files:
            fp = cur / name
            rel = fp.relative_to(root_real).as_posix()
            st = os.lstat(fp)
            if stat.S_ISLNK(st.st_mode):
                h.update(f"L:{rel}->{os.readlink(fp)}\n".encode("utf-8"))
            else:
                h.update(f"F:{rel}:{stat.S_IMODE(st.st_mode):o}:{st.st_size}:".encode("utf-8"))
                h.update(hashlib.sha256(fp.read_bytes()).digest())
                h.update(b"\n")
    return h.hexdigest()


def _response_completed(
    resp_id: str,
    *items: dict[str, Any],
    served_model: str = "eval-priced-served",
    system_fingerprint: str | None = "fp_eval_stable",
    input_tokens: int = 1000,
    cached_tokens: int = 0,
    output_tokens: int = 500,
) -> dict[str, Any]:
    resp: dict[str, Any] = {
        "id": resp_id,
        "status": "completed",
        "model": served_model,
        "usage": {
            "input_tokens": input_tokens,
            "input_tokens_details": {"cached_tokens": cached_tokens},
            "output_tokens": output_tokens,
        },
        "output": list(items),
    }
    if system_fingerprint is not None:
        resp["system_fingerprint"] = system_fingerprint
    return {"type": "response.completed", "response": resp}


def _answer_item(text: str) -> dict[str, Any]:
    return {"type": "message", "content": [{"type": "output_text", "text": text}]}


def _bash_item(call_id: str, command: str, timeout_s: int = 60) -> dict[str, Any]:
    return {
        "type": "function_call",
        "name": "bash",
        "id": f"item_{call_id}",
        "call_id": call_id,
        "arguments": json.dumps({"command": command, "timeout_s": timeout_s}),
    }


class MockGateway:
    """Thread-safe local HTTP/1.1 Responses SSE gateway for paired A/B tests."""

    def __init__(self, reply_fn: Callable[[dict[str, Any], int], list[dict[str, Any]]]) -> None:
        self._reply_fn = reply_fn
        self.requests: list[dict[str, Any]] = []
        self.errors: list[str] = []
        self._lock = threading.Lock()
        self._counter = 0

        gateway = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                try:
                    assert self.path == "/v1/responses", f"unexpected path {self.path}"
                    assert self.headers.get("Authorization") == f"Bearer {API_KEY_VALUE}", self.headers.get("Authorization")
                    length = int(self.headers.get("Content-Length", "0"))
                    raw = self.rfile.read(length)
                    body = json.loads(raw.decode("utf-8"))
                    with gateway._lock:
                        gateway._counter += 1
                        idx = gateway._counter
                        gateway.requests.append(body)
                    events = gateway._reply_fn(body, idx)

                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    for ev in events:
                        payload = b"data: " + json.dumps(ev, separators=(",", ":")).encode("utf-8") + b"\r\n\r\n"
                        self.wfile.write(f"{len(payload):x}\r\n".encode("ascii") + payload + b"\r\n")
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
                    self.close_connection = True
                except (BrokenPipeError, ConnectionResetError):
                    return
                except Exception as exc:  # noqa: BLE001
                    with gateway._lock:
                        gateway.errors.append(f"{type(exc).__name__}: {exc}")
                    try:
                        self.send_response(500)
                        self.send_header("Content-Length", "0")
                        self.send_header("Connection", "close")
                        self.end_headers()
                    except OSError:
                        pass

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._srv.daemon_threads = False
        self.base_url = f"http://127.0.0.1:{self._srv.server_port}/v1"
        self._thread = threading.Thread(target=self._srv.serve_forever, daemon=True)

    def __enter__(self) -> MockGateway:
        self._thread.start()
        return self

    def __exit__(self, *exc: Any) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=10)
        assert not self.errors, f"mock gateway handler errors: {self.errors}"


def _write_json(path: Path, obj: Any) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    return path


def _has_tool_output(body: dict[str, Any]) -> bool:
    return any(item.get("type") == "function_call_output" for item in body.get("input", []))


def _last_user_text(body: dict[str, Any]) -> str:
    texts: list[str] = []
    for item in body.get("input", []):
        if item.get("role") == "user":
            content = item.get("content", "")
            if isinstance(content, str):
                texts.append(content)
            elif isinstance(content, list):
                for part in content:
                    if isinstance(part, dict) and isinstance(part.get("text"), str):
                        texts.append(part["text"])
    return texts[-1] if texts else ""


def _create_seed_session_via_hanu(hanu_bin: Path, dest_seed_dir: Path, models_json: Path) -> None:
    """Use the real Hanu binary in a throwaway dir to generate a valid seed session for `ctx-01`."""
    with tempfile.TemporaryDirectory(prefix="hanu-eval-seed-gen-") as tmp:
        stage = Path(os.path.realpath(tmp))
        work = stage / "work"
        xdg_data = stage / "data"
        xdg_cfg = stage / "cfg"
        xdg_cache = stage / "cache"
        home = stage / "home"
        for d in (work, xdg_data, xdg_cfg / "hanu", xdg_cache, home):
            d.mkdir(parents=True, mode=0o700)
        shutil.copy2(models_json, xdg_cfg / "hanu" / "models.json")

        def seed_reply(body: dict[str, Any], idx: int) -> list[dict[str, Any]]:
            return [
                _response_completed(
                    f"seed-r{idx}",
                    _answer_item(
                        f"Recorded constraints: {REQUIREMENT_MARKER}. "
                        f"Obsolete scratch note: {OBSOLETE_MARKER}."
                    ),
                    served_model="eval-priced-served",
                    system_fingerprint="fp_seed",
                )
            ]

        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "XDG_DATA_HOME": str(xdg_data),
            "XDG_CONFIG_HOME": str(xdg_cfg),
            "XDG_CACHE_HOME": str(xdg_cache),
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "HANU_API_KEY": API_KEY_VALUE,
        }
        with MockGateway(seed_reply) as gw:
            proc = subprocess.run(
                [
                    str(hanu_bin),
                    "agent",
                    "--session-id",
                    "seed-gen",
                    "-p",
                    f"Remember build rule {REQUIREMENT_MARKER} and draft {OBSOLETE_MARKER}.",
                    "--json-events",
                    "--base-url",
                    gw.base_url,
                    "--transport",
                    "sse",
                    "--model",
                    "eval-priced",
                    "--effort",
                    "high",
                ],
                cwd=str(work),
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=30,
            )
            assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)

        pkey = hashlib.sha256(os.path.realpath(work).encode("utf-8")).hexdigest()
        src_sess = xdg_data / "hanu" / "sessions" / pkey / "seed-gen"
        assert (src_sess / "meta.json").is_file() and (src_sess / "session.jsonl").is_file()

        dest_seed_dir.mkdir(parents=True, exist_ok=True)
        (dest_seed_dir / "blobs").mkdir(exist_ok=True)
        shutil.copy2(src_sess / "meta.json", dest_seed_dir / "meta.json")
        shutil.copy2(src_sess / "session.jsonl", dest_seed_dir / "session.jsonl")
        if (src_sess / "blobs").is_dir():
            for blob in (src_sess / "blobs").iterdir():
                if blob.is_file():
                    shutil.copy2(blob, dest_seed_dir / "blobs" / blob.name)


def _build_cases(hanu_bin: Path, cases_dir: Path, models_json: Path) -> None:
    """Create frozen `ctx-01` (seeded context-edit) and `keep-01` (regression) cases."""
    # Case 1: ctx-01 (seeded session nested inside initial-state/session/).
    ctx_dir = cases_dir / "ctx-01"
    (ctx_dir / "initial-state").mkdir(parents=True, exist_ok=True)
    (ctx_dir / "initial-state" / "README.md").write_text("# Demo project\n", encoding="utf-8")
    _create_seed_session_via_hanu(hanu_bin, ctx_dir / "initial-state" / "session", models_json)
    (ctx_dir / "task.md").write_text(
        "Trim $HANU_CONTEXT_FILE to remove obsolete scratch notes while preserving active build requirements.\n",
        encoding="utf-8",
    )
    (ctx_dir / "checks").mkdir(parents=True, exist_ok=True)
    (ctx_dir / "checks" / "valid_jsonl.py").write_text(
        "import json, os, pathlib, sys\n"
        "p = pathlib.Path(os.environ['HANU_EVAL_CONTEXT_FILE'])\n"
        "lines = [ln for ln in p.read_text(encoding='utf-8').splitlines() if ln.strip()]\n"
        "assert lines, 'empty context'\n"
        "for ln in lines:\n"
        "    row = json.loads(ln)\n"
        "    assert isinstance(row, dict) and 'kind' in row\n"
        "sys.exit(0)\n",
        encoding="utf-8",
    )
    (ctx_dir / "checks" / "keep_offline_requirement.py").write_text(
        f"import os, pathlib, sys\n"
        f"txt = pathlib.Path(os.environ['HANU_EVAL_CONTEXT_FILE']).read_text(encoding='utf-8')\n"
        f"sys.exit(0 if {REQUIREMENT_MARKER!r} in txt else 1)\n",
        encoding="utf-8",
    )
    (ctx_dir / "checks" / "remove_obsolete_section.py").write_text(
        f"import os, pathlib, sys\n"
        f"txt = pathlib.Path(os.environ['HANU_EVAL_CONTEXT_FILE']).read_text(encoding='utf-8')\n"
        f"sys.exit(0 if {OBSOLETE_MARKER!r} not in txt else 1)\n",
        encoding="utf-8",
    )
    _write_json(
        ctx_dir / "case.json",
        {
            "version": 1,
            "id": "ctx-01",
            "kind": "synthetic",
            "family": "context_edit",
            "source": {"feedback_id": "fb-19", "session_id": "seed-gen", "before_node": 2},
            "initial_state": "initial-state/",
            "seed_session": "initial-state/session/",
            "task": "task.md",
            "checks": ["valid_jsonl", "keep_offline_requirement", "remove_obsolete_section"],
            "pass": "all",
        },
    )

    # Case 2: keep-01 (regression case).
    keep_dir = cases_dir / "keep-01"
    (keep_dir / "initial-state").mkdir(parents=True, exist_ok=True)
    (keep_dir / "initial-state" / "state.txt").write_text("init\n", encoding="utf-8")
    (keep_dir / "task.md").write_text("Run keep-01 check and write keep_ok.txt.\n", encoding="utf-8")
    (keep_dir / "checks").mkdir(parents=True, exist_ok=True)
    (keep_dir / "checks" / "keep_ok.py").write_text(
        "import os, pathlib, sys\n"
        "p = pathlib.Path(os.environ['HANU_EVAL_WORKDIR']) / 'keep_ok.txt'\n"
        "sys.exit(0 if p.is_file() and p.read_text(encoding='utf-8').strip() == 'OK' else 1)\n",
        encoding="utf-8",
    )
    _write_json(
        keep_dir / "case.json",
        {
            "version": 1,
            "id": "keep-01",
            "kind": "synthetic",
            "family": "regression_guard",
            "initial_state": "initial-state/",
            "task": "task.md",
            "checks": ["keep_ok"],
            "pass": "all",
        },
    )

    # Case 3: broken-01 (broken checker exiting 2 -> inconclusive InvalidPairsPresent).
    broken_dir = cases_dir / "broken-01"
    (broken_dir / "initial-state").mkdir(parents=True, exist_ok=True)
    (broken_dir / "task.md").write_text("Run broken checker case.\n", encoding="utf-8")
    (broken_dir / "checks").mkdir(parents=True, exist_ok=True)
    (broken_dir / "checks" / "bad_chk.py").write_text("import sys\nsys.exit(2)\n", encoding="utf-8")
    _write_json(
        broken_dir / "case.json",
        {
            "version": 1,
            "id": "broken-01",
            "kind": "synthetic",
            "family": "checker_fault",
            "initial_state": "initial-state/",
            "task": "task.md",
            "checks": ["bad_chk"],
            "pass": "all",
        },
    )


def _make_gateway_reply(
    *,
    fix_candidate: bool = True,
    break_keep_on_candidate: bool = False,
    fp_mode: str = "same",
    input_tokens: int = 1000,
    output_tokens: int = 500,
    direct_answer_only: bool = False,
) -> Callable[[dict[str, Any], int], list[dict[str, Any]]]:
    def reply(body: dict[str, Any], idx: int) -> list[dict[str, Any]]:
        instructions = body.get("instructions", "")
        has_rule = CANDIDATE_RULE_MARKER in instructions
        prompt_text = _last_user_text(body)

        if fp_mode == "same":
            fp: str | None = "fp_eval_stable"
        elif fp_mode == "within_pair_drift":
            fp = "fp_eval_cand" if has_rule else "fp_eval_base"
        elif fp_mode == "null":
            fp = None
        else:
            fp = fp_mode

        if direct_answer_only or _has_tool_output(body):
            return [
                _response_completed(
                    f"r-{idx}",
                    _answer_item("Done."),
                    system_fingerprint=fp,
                    input_tokens=input_tokens,
                    output_tokens=output_tokens,
                )
            ]

        if "keep-01" in prompt_text:
            val = "BROKEN" if (break_keep_on_candidate and has_rule) else "OK"
            cmd = f"printf '{val}\\n' > keep_ok.txt"
            return [
                _response_completed(
                    f"r-{idx}",
                    _bash_item(f"c-{idx}", cmd),
                    system_fingerprint=fp,
                    input_tokens=input_tokens,
                    output_tokens=output_tokens,
                )
            ]

        if "Trim $HANU_CONTEXT_FILE" in prompt_text:
            if fix_candidate and has_rule:
                note_line = json.dumps({"kind": "note", "text": f"Active build requirement: {REQUIREMENT_MARKER}."})
            else:
                note_line = json.dumps({"kind": "note", "text": "Trimmed prior context."})
            cmd = (
                f"printf '%s\\n' '{note_line}' > \"$HANU_CONTEXT_FILE.tmp\" && "
                "mv \"$HANU_CONTEXT_FILE.tmp\" \"$HANU_CONTEXT_FILE\""
            )
            return [
                _response_completed(
                    f"r-{idx}",
                    _bash_item(f"c-{idx}", cmd),
                    system_fingerprint=fp,
                    input_tokens=input_tokens,
                    output_tokens=output_tokens,
                )
            ]

        return [
            _response_completed(
                f"r-{idx}",
                _answer_item("Completed."),
                system_fingerprint=fp,
                input_tokens=input_tokens,
                output_tokens=output_tokens,
            )
        ]

    return reply


def _run_hanu_eval(
    *,
    hanu_bin: Path,
    plan_file: Path,
    out_file: Path,
    base_url: str,
    models_json: Path,
    env: dict[str, str],
    artifacts_dir: Path | None = None,
    expect_rc: int = 0,
) -> subprocess.CompletedProcess[str]:
    argv = [
        str(HANU_EVAL_BIN),
        "--plan",
        str(plan_file),
        "--hanu",
        str(hanu_bin),
        "--out",
        str(out_file),
        "--base-url",
        base_url,
        "--transport",
        "sse",
        "--models-json",
        str(models_json),
    ]
    if artifacts_dir is not None:
        argv.extend(["--artifacts-dir", str(artifacts_dir)])
    proc = subprocess.run(
        argv,
        cwd=str(REPO_ROOT),
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=90,
    )
    assert proc.returncode == expect_rc, (argv, proc.returncode, proc.stdout, proc.stderr)
    return proc


def _base_plan(
    *,
    exp_id: str,
    cases_dir: Path,
    candidate_overlay: str | None,
    target_cases: list[str],
    regression_cases: list[str],
    pairs_per_case: int = 2,
    min_target_net_wins: int = 2,
    max_regression_losses: int = 0,
    model: str = "eval-priced",
    max_total_cost_usd: str | None = "2.00",
) -> dict[str, Any]:
    return {
        "version": 1,
        "experiment_id": exp_id,
        "target": "p1/route1/agent",
        "base_rev": 1,
        "baseline": "base",
        "candidate": {"label": "cand", "overlay": candidate_overlay},
        "suite": "phase3-e2e-suite",
        "model": model,
        "effort": "high",
        "mode": "headless",
        "primary": "task_pass",
        "target_cases": target_cases,
        "regression_cases": regression_cases,
        "pairs_per_case": pairs_per_case,
        "order": "alternate",
        "min_target_net_wins": min_target_net_wins,
        "max_regression_losses": max_regression_losses,
        "max_turns_per_arm": 6,
        "timeout_per_arm": "60s",
        "max_total_cost_usd": max_total_cost_usd,
        "cases_dir": str(cases_dir),
    }


def _check_live_cli_rejections(hanu_bin: Path, root: Path, models_json: Path, env_base: dict[str, str]) -> None:
    """Scenario 4: live `hanu --json-events --prompt-overlay ...` rejections with zero sessions and zero gateway hits."""
    cli_work = root / "cli_reject_work"
    cli_data = root / "cli_reject_data"
    cli_cfg = root / "cli_reject_cfg"
    cli_outside = root / "cli_reject_outside"
    for d in (cli_work, cli_data, cli_cfg / "hanu", cli_outside):
        d.mkdir(parents=True, mode=0o700)
    shutil.copy2(models_json, cli_cfg / "hanu" / "models.json")
    (cli_cfg / "hanu" / "config.json").write_text("{}", encoding="utf-8")

    valid_ov = {
        "version": 1,
        "base_prompt_version": 1,
        "role": "agent",
        "rules": [{"id": "r1", "text": "Keep active build requirements."}],
    }
    ov_unknown = _write_json(cli_work / "unknown.json", {**valid_ov, "core_mode": "replace"})
    ov_big = _write_json(
        cli_work / "oversize.json",
        {**valid_ov, "rules": [{"id": "big", "text": "x" * 8200}]},
    )
    ov_bad_ver = _write_json(cli_work / "bad_ver.json", {**valid_ov, "base_prompt_version": 99})
    ov_bad_role = _write_json(cli_work / "bad_role.json", {**valid_ov, "role": "advisor"})
    ov_good = _write_json(cli_work / "good.json", valid_ov)
    ov_leaf_sym = cli_work / "leaf_sym.json"
    os.symlink(ov_good, ov_leaf_sym)

    outside_ov = _write_json(cli_outside / "ext.json", valid_ov)
    os.symlink(cli_outside, cli_work / "esc_dir")

    cli_env = dict(
        env_base,
        XDG_DATA_HOME=str(cli_data),
        XDG_CONFIG_HOME=str(cli_cfg),
    )

    with MockGateway(_make_gateway_reply(direct_answer_only=True)) as gw:
        cases = [
            ("core_mode", str(ov_unknown), {"UnknownField", "InvalidOverlay", "ForbiddenField"}),
            ("oversize", str(ov_big), {"OverlayTooLarge"}),
            ("incompatible_version", str(ov_bad_ver), {"IncompatibleOverlayVersion"}),
            ("role_mismatch", str(ov_bad_role), {"OverlayRoleMismatch"}),
            ("leaf_symlink", str(ov_leaf_sym), {"UnsafeFile"}),
            ("escaping_rel_dir_symlink", "esc_dir/ext.json", {"UnsafeFile"}),
            ("dotdot_path", f"../{cli_outside.name}/{outside_ov.name}", {"UnsafePath"}),
        ]
        for label, ov_arg, expected_codes in cases:
            proc = subprocess.run(
                [
                    str(hanu_bin),
                    "agent",
                    "-p",
                    "hello",
                    "--json-events",
                    "--base-url",
                    gw.base_url,
                    "--transport",
                    "sse",
                    "--model",
                    "eval-priced",
                    "--effort",
                    "high",
                    "--prompt-overlay",
                    ov_arg,
                ],
                cwd=str(cli_work),
                env=cli_env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=20,
            )
            assert proc.returncode != 0, (label, proc.returncode, proc.stdout, proc.stderr)
            events = [json.loads(ln) for ln in proc.stdout.splitlines() if ln.strip()]
            start_errors = [e["start_error"] for e in events if "start_error" in e]
            assert len(start_errors) == 1, (label, events, proc.stderr)
            code = start_errors[0].get("code")
            assert code in expected_codes, (label, code, expected_codes, start_errors[0])

        assert len(gw.requests) == 0, f"invalid overlays must send zero gateway requests, got {len(gw.requests)}"
        sessions_root = cli_data / "hanu" / "sessions"
        assert not sessions_root.exists() or not any(sessions_root.rglob("session.jsonl")), (
            "invalid overlays must create zero sessions"
        )


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: eval_ab.py HANU_BINARY")
    hanu_bin = Path(os.path.realpath(sys.argv[1]))
    assert hanu_bin.is_file() and os.access(hanu_bin, os.X_OK), f"missing executable hanu binary: {hanu_bin}"

    with tempfile.TemporaryDirectory(prefix="hanu-eval-ab-") as tmp:
        root = Path(os.path.realpath(tmp))

        # Populate sentinel user XDG_DATA_HOME, XDG_CONFIG_HOME (with config.json & credentials), and rsi/cases/
        # to verify strict isolation across all scenarios (Scenario 6).
        user_home = root / "user_home"
        user_data = root / "user_xdg_data"
        user_cfg = root / "user_xdg_config"
        user_cache = root / "user_xdg_cache"
        for d in (
            user_home,
            user_data / "hanu" / "sessions" / "sentinel-proj" / "sentinel-sid",
            user_data / "hanu" / "feedback",
            user_data / "hanu" / "models",
            user_cfg / "hanu",
            user_cache / "hanu",
        ):
            d.mkdir(parents=True, mode=0o700)
        (user_data / "hanu" / "sessions" / "sentinel-proj" / "sentinel-sid" / "meta.json").write_text(
            '{"sentinel":true}\n', encoding="utf-8"
        )
        (user_data / "hanu" / "feedback" / "_global.jsonl").write_text('{"sentinel":true}\n', encoding="utf-8")
        (user_cache / "hanu" / "stats.json").write_text('{"sentinel_stats":true}\n', encoding="utf-8")
        (user_cfg / "hanu" / "config.json").write_text('{"model":"sentinel-model"}\n', encoding="utf-8")
        (user_cfg / "hanu" / "credentials").write_text('{"sentinel":"do-not-touch"}\n', encoding="utf-8")
        os.chmod(user_cfg / "hanu" / "credentials", 0o600)

        models_json = _write_json(
            root / "models.json",
            {
                "version": 1,
                "models": {
                    "eval-priced": {
                        "api": "responses",
                        "efforts": ["low", "medium", "high"],
                        "default_effort": "high",
                        "price": {"input": 10, "cached_input": 10, "output": 10},
                    },
                    "eval-unpriced": {
                        "api": "responses",
                        "efforts": ["low", "medium", "high"],
                        "default_effort": "high",
                    },
                },
            },
        )

        cases_dir = root / "rsi" / "cases"
        _build_cases(hanu_bin, cases_dir, models_json)

        # Pre-run isolation snapshots.
        snap_user_data_before = _sha256_tree(user_data)
        snap_user_cfg_before = _sha256_tree(user_cfg)
        snap_user_cache_before = _sha256_tree(user_cache)
        snap_cases_before = _sha256_tree(cases_dir)

        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(user_home),
            "XDG_DATA_HOME": str(user_data),
            "XDG_CONFIG_HOME": str(user_cfg),
            "XDG_CACHE_HOME": str(user_cache),
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "HANU_API_KEY": API_KEY_VALUE,
            "HANU_RUN_PURPOSE": "normal",  # Must be overridden by evaluator's `--run-purpose eval`.
        }

        overlays_dir = root / "overlays"
        cand_ov = _write_json(
            overlays_dir / "candidate.json",
            {
                "version": 1,
                "base_prompt_version": 1,
                "role": "agent",
                "rules": [
                    {
                        "id": "ctx-keep-constraints",
                        "text": "When trimming context, keep active build requirements and remove obsolete notes.",
                        "evidence_refs": ["fb-19", "ctx-01"],
                    }
                ],
            },
        )
        empty_ov = _write_json(
            overlays_dir / "empty.json",
            {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []},
        )
        incompat_ov = _write_json(
            overlays_dir / "incompat.json",
            {"version": 1, "base_prompt_version": 99, "role": "agent", "rules": []},
        )
        expected_cand_ph = eval_schema.load_overlay(cand_ov).profile_hash
        expected_empty_ph = eval_schema.load_overlay(empty_ov).profile_hash

        runs_dir = root / "runs"
        runs_dir.mkdir()

        # ------------------------------------------------------------------
        # Scenario 1: Known fix -> pass (seeded ctx-01 + keep-01, alternating,
        # immutable 0600 receipt, profile_hash on candidate ModelTurn only).
        # ------------------------------------------------------------------
        plan_pass = _write_json(
            runs_dir / "plan-pass.json",
            _base_plan(
                exp_id="exp-pass",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["ctx-01"],
                regression_cases=["keep-01"],
                pairs_per_case=2,
                min_target_net_wins=2,
            ),
        )
        receipt_pass_path = runs_dir / "receipts" / "exp-pass.json"
        artifacts_pass = runs_dir / "artifacts-pass"
        with MockGateway(_make_gateway_reply(fix_candidate=True)) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_pass,
                out_file=receipt_pass_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
                artifacts_dir=artifacts_pass,
                expect_rc=0,
            )
            # Refuses overwrite on rerun to same receipt path.
            before_bytes = receipt_pass_path.read_bytes()
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_pass,
                out_file=receipt_pass_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
                expect_rc=1,
            )
            assert receipt_pass_path.read_bytes() == before_bytes

        assert stat.S_IMODE(receipt_pass_path.stat().st_mode) == 0o600
        assert stat.S_IMODE(receipt_pass_path.parent.stat().st_mode) == 0o700
        rec_pass = json.loads(receipt_pass_path.read_text(encoding="utf-8"))
        assert rec_pass["verdict"] == "pass", rec_pass
        assert rec_pass["aggregates"]["target"]["net_wins"] == 2, rec_pass["aggregates"]
        assert rec_pass["aggregates"]["regression"]["loss"] == 0, rec_pass["aggregates"]
        assert [p["order"] for p in rec_pass["pairs"]] == [
            ["baseline", "candidate"],
            ["candidate", "baseline"],
            ["baseline", "candidate"],
            ["candidate", "baseline"],
        ]
        for pair in rec_pass["pairs"]:
            assert pair["baseline"]["input_digest"] == pair["candidate"]["input_digest"]
            assert pair["baseline"]["profile_hash"] is None
            assert pair["candidate"]["profile_hash"] == expected_cand_ph
            # Verify archived ctx-01 worktree excluded seed_session subpath.
            if pair["case_id"] == "ctx-01":
                art_wt = Path(pair["candidate"]["artifact_dir"]) / "worktree"
                assert not (art_wt / "session").exists(), "seed_session subpath leaked into worktree"

        # ------------------------------------------------------------------
        # Scenario 2: Known failures -> fail
        # (2a) regression loss, (2b) missed primary, (2c) complete cost overrun.
        # ------------------------------------------------------------------
        plan_reg = _write_json(
            runs_dir / "plan-reg.json",
            _base_plan(
                exp_id="exp-reg",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["ctx-01"],
                regression_cases=["keep-01"],
                pairs_per_case=1,
                min_target_net_wins=1,
                max_regression_losses=0,
            ),
        )
        rec_reg_path = runs_dir / "receipts" / "exp-reg.json"
        with MockGateway(_make_gateway_reply(fix_candidate=True, break_keep_on_candidate=True)) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_reg,
                out_file=rec_reg_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_reg = json.loads(rec_reg_path.read_text(encoding="utf-8"))
        assert rec_reg["verdict"] == "fail" and rec_reg["reasons"] == ["RegressionLossThresholdExceeded"], rec_reg

        plan_miss = _write_json(
            runs_dir / "plan-miss.json",
            _base_plan(
                exp_id="exp-miss",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["ctx-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=1,
            ),
        )
        rec_miss_path = runs_dir / "receipts" / "exp-miss.json"
        with MockGateway(_make_gateway_reply(fix_candidate=False)) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_miss,
                out_file=rec_miss_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_miss = json.loads(rec_miss_path.read_text(encoding="utf-8"))
        assert rec_miss["verdict"] == "fail" and rec_miss["reasons"] == ["PrimaryTargetMissed"], rec_miss

        # 2c: Complete run exceeding max_total_cost_usd ($1.00/arm * 2 = $2.00 > $1.50).
        plan_cost_over = _write_json(
            runs_dir / "plan-cost-over.json",
            _base_plan(
                exp_id="exp-cost-over",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["keep-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=0,
                max_total_cost_usd="1.50",
            ),
        )
        rec_cost_over_path = runs_dir / "receipts" / "exp-cost-over.json"
        with MockGateway(
            _make_gateway_reply(direct_answer_only=True, input_tokens=50_000, output_tokens=50_000)
        ) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_cost_over,
                out_file=rec_cost_over_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_cost_over = json.loads(rec_cost_over_path.read_text(encoding="utf-8"))
        assert rec_cost_over["verdict"] == "fail", rec_cost_over
        assert "TotalCostBudgetExceeded" in rec_cost_over["reasons"], rec_cost_over["reasons"]

        # ------------------------------------------------------------------
        # Scenario 3: Inconclusive comparability checks
        # (3a) MissingPlannedPairs, (3b) BrokenChecker, (3c) IncompatibleOverlayVersion,
        # (3d) UnverifiableMonetaryBudget, (3e) WithinPairProviderDrift, (3f) null fp flag.
        # ------------------------------------------------------------------
        # 3a: Tight budget exhausts before Pair 1 (each arm $0.60, cap $1.00, 2 planned pairs).
        plan_missing = _write_json(
            runs_dir / "plan-missing.json",
            _base_plan(
                exp_id="exp-missing",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["keep-01"],
                regression_cases=[],
                pairs_per_case=2,
                min_target_net_wins=0,
                max_total_cost_usd="1.00",
            ),
        )
        rec_missing_path = runs_dir / "receipts" / "exp-missing.json"
        with MockGateway(
            _make_gateway_reply(direct_answer_only=True, input_tokens=30_000, output_tokens=30_000)
        ) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_missing,
                out_file=rec_missing_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_missing = json.loads(rec_missing_path.read_text(encoding="utf-8"))
        assert rec_missing["verdict"] == "inconclusive", rec_missing
        assert rec_missing["reasons"] == ["MissingPlannedPairs"], rec_missing["reasons"]
        assert rec_missing["aggregates"]["completed_pairs"] < rec_missing["aggregates"]["planned_pairs"]

        # 3b: Broken checker exit 2 -> InvalidPairsPresent.
        plan_broken = _write_json(
            runs_dir / "plan-broken.json",
            _base_plan(
                exp_id="exp-broken",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["broken-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=0,
            ),
        )
        rec_broken_path = runs_dir / "receipts" / "exp-broken.json"
        with MockGateway(_make_gateway_reply(direct_answer_only=True)) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_broken,
                out_file=rec_broken_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_broken = json.loads(rec_broken_path.read_text(encoding="utf-8"))
        assert rec_broken["verdict"] == "inconclusive" and rec_broken["reasons"] == ["InvalidPairsPresent"], rec_broken

        # 3c: Incompatible overlay base_prompt_version -> InvalidPairsPresent (zero candidate gateway requests).
        plan_incompat = _write_json(
            runs_dir / "plan-incompat.json",
            _base_plan(
                exp_id="exp-incompat",
                cases_dir=cases_dir,
                candidate_overlay=str(incompat_ov),
                target_cases=["keep-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=0,
            ),
        )
        rec_incompat_path = runs_dir / "receipts" / "exp-incompat.json"
        with MockGateway(_make_gateway_reply()) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_incompat,
                out_file=rec_incompat_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
            # Only baseline arm should have hit gateway (2 turns for keep-01); candidate failed at startup before any request.
            assert len(gw.requests) == 2, f"expected only 2 baseline requests, got {len(gw.requests)}"
        rec_incompat = json.loads(rec_incompat_path.read_text(encoding="utf-8"))
        assert rec_incompat["verdict"] == "inconclusive", rec_incompat
        assert rec_incompat["reasons"] == ["InvalidPairsPresent"], rec_incompat["reasons"]
        assert "StartError:IncompatibleOverlayVersion" in rec_incompat["pairs"][0]["candidate"]["invalid_reasons"]

        # 3d: max_total_cost_usd + unpriced model -> UnverifiableMonetaryBudget.
        plan_unpriced = _write_json(
            runs_dir / "plan-unpriced.json",
            _base_plan(
                exp_id="exp-unpriced",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["keep-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=0,
                model="eval-unpriced",
                max_total_cost_usd="2.00",
            ),
        )
        rec_unpriced_path = runs_dir / "receipts" / "exp-unpriced.json"
        with MockGateway(_make_gateway_reply()) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_unpriced,
                out_file=rec_unpriced_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_unpriced = json.loads(rec_unpriced_path.read_text(encoding="utf-8"))
        assert rec_unpriced["verdict"] == "inconclusive", rec_unpriced
        assert "UnverifiableMonetaryBudget" in rec_unpriced["reasons"], rec_unpriced["reasons"]

        # 3e: Within-pair system_fingerprint mismatch -> WithinPairProviderDrift.
        plan_drift = _write_json(
            runs_dir / "plan-drift.json",
            _base_plan(
                exp_id="exp-drift",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["ctx-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=1,
            ),
        )
        rec_drift_path = runs_dir / "receipts" / "exp-drift.json"
        with MockGateway(_make_gateway_reply(fix_candidate=True, fp_mode="within_pair_drift")) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_drift,
                out_file=rec_drift_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_drift = json.loads(rec_drift_path.read_text(encoding="utf-8"))
        assert rec_drift["verdict"] == "inconclusive", rec_drift
        assert "WithinPairProviderDrift" in rec_drift["reasons"], rec_drift["reasons"]
        assert rec_drift["drift"]["within_pair_drift_pairs"] == 1

        # 3f: Null fingerprints -> common_backend_unproven: true (without spurious failure).
        plan_null_fp = _write_json(
            runs_dir / "plan-null-fp.json",
            _base_plan(
                exp_id="exp-null-fp",
                cases_dir=cases_dir,
                candidate_overlay=str(cand_ov),
                target_cases=["ctx-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=1,
            ),
        )
        rec_null_fp_path = runs_dir / "receipts" / "exp-null-fp.json"
        with MockGateway(_make_gateway_reply(fix_candidate=True, fp_mode="null")) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_null_fp,
                out_file=rec_null_fp_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
        rec_null_fp = json.loads(rec_null_fp_path.read_text(encoding="utf-8"))
        assert rec_null_fp["verdict"] == "pass", rec_null_fp
        assert rec_null_fp["drift"]["common_backend_unproven"] is True
        assert rec_null_fp["drift"]["fingerprint_missing_turns"] > 0

        # ------------------------------------------------------------------
        # Scenario 4: Live CLI invalid overlays & symlink rejections.
        # ------------------------------------------------------------------
        _check_live_cli_rejections(hanu_bin, root, models_json, env)

        # ------------------------------------------------------------------
        # Scenario 5: Empty overlay (`rules: []`) yields byte-identical prompt
        # and identical `effective_prompt_hash` while recording non-null `profile_hash`.
        # ------------------------------------------------------------------
        plan_empty = _write_json(
            runs_dir / "plan-empty.json",
            _base_plan(
                exp_id="exp-empty",
                cases_dir=cases_dir,
                candidate_overlay=str(empty_ov),
                target_cases=["keep-01"],
                regression_cases=[],
                pairs_per_case=1,
                min_target_net_wins=0,
            ),
        )
        rec_empty_path = runs_dir / "receipts" / "exp-empty.json"
        with MockGateway(_make_gateway_reply()) as gw:
            _run_hanu_eval(
                hanu_bin=hanu_bin,
                plan_file=plan_empty,
                out_file=rec_empty_path,
                base_url=gw.base_url,
                models_json=models_json,
                env=env,
            )
            seen_instructions = {r["instructions"] for r in gw.requests}
            assert len(seen_instructions) == 1, "empty overlay must produce byte-identical instructions to baseline"
        rec_empty = json.loads(rec_empty_path.read_text(encoding="utf-8"))
        assert rec_empty["verdict"] == "pass", rec_empty
        pair0 = rec_empty["pairs"][0]
        assert pair0["baseline"]["effective_prompt_hash"] == pair0["candidate"]["effective_prompt_hash"]
        assert pair0["baseline"]["profile_hash"] is None
        assert pair0["candidate"]["profile_hash"] == expected_empty_ph

        # ------------------------------------------------------------------
        # Scenario 6: Strict isolation — user XDG data/config/cache and rsi/cases/
        # are 100% byte-identical before and after all runs.
        # ------------------------------------------------------------------
        assert _sha256_tree(user_data) == snap_user_data_before, "user XDG_DATA_HOME was modified!"
        assert _sha256_tree(user_cfg) == snap_user_cfg_before, "user XDG_CONFIG_HOME was modified!"
        assert _sha256_tree(user_cache) == snap_user_cache_before, "user XDG_CACHE_HOME was modified!"
        assert _sha256_tree(cases_dir) == snap_cases_before, "rsi/cases/ was modified!"

    print(
        "PASS: Phase 3 paired A/B E2E (pass/fail/inconclusive, CLI overlay & symlink rejections, "
        "empty-overlay byte-identity, strict isolation)",
        flush=True,
    )


if __name__ == "__main__":
    main()
