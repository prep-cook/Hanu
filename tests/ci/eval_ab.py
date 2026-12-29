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
    target_case: str = "ctx-01",
    regression_cases: tuple[str, ...] = (),
    pairs_per_case: int = 1,
    min_target_net_wins: int = 1,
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
        "target_cases": [target_case],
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
    if len(sys.argv) > 2:
        raise SystemExit("usage: eval_ab.py [HANU_BINARY]")
    hanu_bin = Path(sys.argv[1]).resolve() if len(sys.argv) == 2 else REPO_ROOT / "zig-out/bin/hanu"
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

        def scenario(
            name: str,
            *,
            overlay: Path = cand_ov,
            artifacts: Path | None = None,
            verify_immutable: bool = False,
            reply: dict[str, Any] | None = None,
            **plan_options: Any,
        ) -> tuple[dict[str, Any], list[dict[str, Any]]]:
            exp_id = f"exp-{name}"
            plan = _base_plan(exp_id=exp_id, cases_dir=cases_dir, candidate_overlay=str(overlay), **plan_options)
            plan_file = _write_json(runs_dir / f"plan-{name}.json", plan)
            out = runs_dir / "receipts" / f"{exp_id}.json"
            with MockGateway(_make_gateway_reply(**(reply or {}))) as gw:
                args = dict(hanu_bin=hanu_bin, plan_file=plan_file, out_file=out,
                            base_url=gw.base_url, models_json=models_json, env=env)
                _run_hanu_eval(**args, artifacts_dir=artifacts)
                if verify_immutable:
                    before = out.read_bytes()
                    _run_hanu_eval(**args, expect_rc=1)
                    assert out.read_bytes() == before
            assert stat.S_IMODE(out.stat().st_mode) == 0o600
            assert stat.S_IMODE(out.parent.stat().st_mode) == 0o700
            return json.loads(out.read_bytes()), gw.requests

        # 1. Known fix, seed isolation, alternation, immutable receipt and observed profiles.
        artifacts_pass = runs_dir / "artifacts-pass"
        rec_pass, _ = scenario(
            "pass", regression_cases=("keep-01",), pairs_per_case=2, min_target_net_wins=2,
            artifacts=artifacts_pass, verify_immutable=True,
        )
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
            for arm in pair["order"]:
                archive = artifacts_pass / "exp-pass" / pair["case_id"] / f"pair-{pair['case_pair_index']:02d}-{arm}"
                assert Path(pair[arm]["artifact_dir"]) == archive and archive.is_dir()
            # Verify archived ctx-01 worktree excluded seed_session subpath.
            if pair["case_id"] == "ctx-01":
                art_wt = Path(pair["candidate"]["artifact_dir"]) / "worktree"
                assert not (art_wt / "session").exists(), "seed_session subpath leaked into worktree"

        # 2. Complete experiments that fail regression, primary or monetary thresholds.
        rec_reg, _ = scenario("reg", regression_cases=("keep-01",), reply={"break_keep_on_candidate": True})
        assert rec_reg["verdict"] == "fail" and rec_reg["reasons"] == ["RegressionLossThresholdExceeded"], rec_reg
        rec_miss, _ = scenario("miss", reply={"fix_candidate": False})
        assert rec_miss["verdict"] == "fail" and rec_miss["reasons"] == ["PrimaryTargetMissed"], rec_miss

        keep = dict(target_case="keep-01", min_target_net_wins=0)
        # $1.00/arm * 2 = $2.00 > $1.50, but both arms started within budget.
        rec_cost_over, _ = scenario(
            "cost-over", **keep, max_total_cost_usd="1.50",
            reply=dict(direct_answer_only=True, input_tokens=50_000, output_tokens=50_000),
        )
        assert rec_cost_over["verdict"] == "fail", rec_cost_over
        assert "TotalCostBudgetExceeded" in rec_cost_over["reasons"], rec_cost_over["reasons"]

        # 3a. Budget exhausts before Pair 1 ($0.60/arm, $1.00 cap, two planned pairs).
        rec_missing, _ = scenario(
            "missing", **keep, pairs_per_case=2, max_total_cost_usd="1.00",
            reply=dict(direct_answer_only=True, input_tokens=30_000, output_tokens=30_000),
        )
        assert rec_missing["verdict"] == "inconclusive", rec_missing
        assert rec_missing["reasons"] == ["MissingPlannedPairs"], rec_missing["reasons"]
        assert rec_missing["aggregates"]["completed_pairs"] < rec_missing["aggregates"]["planned_pairs"]

        # 3b-d. Broken checks, incompatible overlay and unavailable pricing.
        rec_broken, _ = scenario("broken", target_case="broken-01", min_target_net_wins=0,
                                 reply={"direct_answer_only": True})
        assert rec_broken["verdict"] == "inconclusive" and rec_broken["reasons"] == ["InvalidPairsPresent"], rec_broken
        rec_incompat, requests = scenario("incompat", **keep, overlay=incompat_ov)
        assert len(requests) == 2, f"expected only 2 baseline requests, got {len(requests)}"
        assert rec_incompat["verdict"] == "inconclusive", rec_incompat
        assert rec_incompat["reasons"] == ["InvalidPairsPresent"], rec_incompat["reasons"]
        assert "StartError:IncompatibleOverlayVersion" in rec_incompat["pairs"][0]["candidate"]["invalid_reasons"]
        rec_unpriced, _ = scenario("unpriced", **keep, model="eval-unpriced")
        assert rec_unpriced["verdict"] == "inconclusive", rec_unpriced
        assert "UnverifiableMonetaryBudget" in rec_unpriced["reasons"], rec_unpriced["reasons"]

        # 3e-f. Missing fingerprints do not establish a common backend or prove drift.
        rec_drift, _ = scenario("drift", reply={"fp_mode": "within_pair_drift"})
        assert rec_drift["verdict"] == "inconclusive", rec_drift
        assert "WithinPairProviderDrift" in rec_drift["reasons"], rec_drift["reasons"]
        assert rec_drift["drift"]["within_pair_drift_pairs"] == 1
        rec_null_fp, _ = scenario("null-fp", reply={"fp_mode": "null"})
        assert rec_null_fp["verdict"] == "pass", rec_null_fp
        assert rec_null_fp["drift"]["common_backend_unproven"] is True
        assert rec_null_fp["drift"]["fingerprint_missing_turns"] > 0

        # 4. Live CLI invalid overlays and symlink rejections.
        _check_live_cli_rejections(hanu_bin, root, models_json, env)

        # 5. Empty overlay yields an identical prompt but still has a profile hash.
        rec_empty, requests = scenario("empty", **keep, overlay=empty_ov)
        seen_instructions = {r["instructions"] for r in requests}
        assert len(seen_instructions) == 1, "empty overlay must produce byte-identical instructions to baseline"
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
