"""Paired A/B execution engine driving Hanu headless runs and independent checks."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tempfile
import time
from typing import Any

from .sandbox import (
    NeutralSlot,
    archive_arm_slot,
    build_arm_env,
    collect_active_secrets,
    compute_input_digest,
    materialize_initial_state,
    materialize_seed_session,
    stage_slot_config,
    verify_seed_session,
)
from .schema import (
    ArmSpec,
    CaseSpec,
    CheckSpec,
    EvalError,
    PlanSpec,
    ReceiptExistsError,
    SafetyError,
    SchemaError,
    SeedSessionError,
    UsageError,
    format_microusd,
    is_native_int,
    load_case,
    load_plan,
    read_regular_file_safe,
)
from .verdict import RECEIPT_SCHEMA_VERSION, classify_pair, compute_verdict, write_immutable_receipt

ARM_NEUTRAL_SESSION_ID = "eval-arm"
MAX_CHECK_SNIPPET_BYTES = 4096
OUTER_TIMEOUT_GRACE_S = 60


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _probe_hanu_binary(hanu_bin: Path, parent_env: dict[str, str] | None = None) -> tuple[Path, str, str]:
    raw_bin = Path(hanu_bin)
    if not raw_bin.exists():
        raise UsageError("HanuBinaryNotFound", f"hanu binary not found: {hanu_bin}")
    resolved = Path(os.path.realpath(raw_bin))
    st = os.stat(resolved)
    if not stat.S_ISREG(st.st_mode) or not os.access(resolved, os.X_OK):
        raise UsageError("HanuBinaryNotExecutable", f"hanu binary is not an executable regular file: {resolved}")
    bin_sha = _sha256_file(resolved)
    src = os.environ if parent_env is None else parent_env
    clean_env = {"PATH": src.get("PATH", "/usr/bin:/bin"), "LANG": "en_US.UTF-8"}
    try:
        proc = subprocess.run(
            [os.fspath(resolved), "--version"],
            env=clean_env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=15,
        )
    except (subprocess.TimeoutExpired, OSError) as exc:
        raise UsageError("HanuBinaryError", f"failed to run '{resolved} --version': {exc}") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()[:200]
        raise UsageError("HanuBinaryError", f"'{resolved} --version' exited {proc.returncode}: {detail}")
    version_str = proc.stdout.strip()
    return resolved, bin_sha, version_str


def _sanitize_config_for_digest(raw_bytes: bytes) -> str:
    """Hash config.json with extra_headers values redacted so secrets never enter environment digest."""
    try:
        obj = json.loads(raw_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return hashlib.sha256(raw_bytes).hexdigest()
    if isinstance(obj, dict):
        obj = dict(obj)
        if isinstance(obj.get("extra_headers"), dict):
            obj["extra_headers"] = {k: "[REDACTED]" for k in sorted(obj["extra_headers"].keys())}
        if isinstance(obj.get("providers"), dict):
            redacted_providers = {}
            for pname, pval in sorted(obj["providers"].items()):
                if isinstance(pval, dict):
                    pcopy = dict(pval)
                    if isinstance(pcopy.get("extra_headers"), dict):
                        pcopy["extra_headers"] = {k: "[REDACTED]" for k in sorted(pcopy["extra_headers"].keys())}
                    redacted_providers[pname] = pcopy
                else:
                    redacted_providers[pname] = pval
            obj["providers"] = redacted_providers
        canon = json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        return hashlib.sha256(canon).hexdigest()
    return hashlib.sha256(raw_bytes).hexdigest()


def _freeze_case_digest(case: CaseSpec) -> str:
    """Deterministic SHA-256 of a frozen case directory before Pair 0."""
    h = hashlib.sha256()
    h.update(f"CASE:{case.id}:{case.case_json_sha256}\n".encode("utf-8"))
    h.update(f"TASK:{hashlib.sha256(case.task_bytes).hexdigest()}\n".encode("utf-8"))
    root = case.case_dir
    for cur_str, dirs, files in os.walk(root, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        cur_p = Path(cur_str)
        rel_d = cur_p.relative_to(root).as_posix()
        h.update(f"D:{rel_d}\n".encode("utf-8"))
        for name in dirs:
            dp = cur_p / name
            if os.path.islink(dp):
                h.update(f"L:{dp.relative_to(root).as_posix()}->{os.readlink(dp)}\n".encode("utf-8"))
        for name in files:
            fp = cur_p / name
            rel_f = fp.relative_to(root).as_posix()
            st = os.lstat(fp)
            if stat.S_ISLNK(st.st_mode):
                h.update(f"L:{rel_f}->{os.readlink(fp)}\n".encode("utf-8"))
            else:
                h.update(f"F:{rel_f}:{st.st_size}:{_sha256_file(fp)}\n".encode("utf-8"))
    return h.hexdigest()


def _arm_content_digest(arm: ArmSpec) -> str:
    if arm.overlay_spec is not None:
        return arm.overlay_spec.raw_sha256
    return hashlib.sha256(b'{"kind":"base"}').hexdigest()


def _parse_events_jsonl(raw_bytes: bytes) -> dict[str, Any]:
    start_event: dict[str, Any] | None = None
    start_error: dict[str, Any] | None = None
    result_event: dict[str, Any] | None = None
    limit_events: list[dict[str, Any]] = []
    parse_errors: list[str] = []

    text = raw_bytes.decode("utf-8", errors="replace")
    for line_no, raw_line in enumerate(text.splitlines(), start=1):
        line = raw_line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as exc:
            parse_errors.append(f"line {line_no}: {exc.msg}")
            continue
        if not isinstance(obj, dict):
            parse_errors.append(f"line {line_no}: expected JSON object")
            continue
        if "start" in obj and isinstance(obj["start"], dict) and start_event is None:
            start_event = obj["start"]
        if "start_error" in obj and isinstance(obj["start_error"], dict) and start_error is None:
            start_error = obj["start_error"]
        if "result" in obj and isinstance(obj["result"], dict):
            result_event = obj["result"]
        if "limit" in obj and isinstance(obj["limit"], dict):
            limit_events.append(obj["limit"])

    return {
        "start": start_event,
        "start_error": start_error,
        "result": result_event,
        "limits": limit_events,
        "parse_errors": parse_errors,
    }


def _inspect_arm_journal(
    session_dir: Path,
    *,
    start_head: int,
    expected_profile_hash: str | None,
) -> dict[str, Any]:
    """Read newly published `model_turn` nodes (`id > start_head`) and verify eval provenance."""
    journal_path = session_dir / "session.jsonl"
    out: dict[str, Any] = {
        "published_turns": 0,
        "route_key": None,
        "effective_prompt_hash": None,
        "effective_prompt_hashes": [],
        "profile_hash": None,
        "profile_hashes": [],
        "served_models": [],
        "system_fingerprints": [],
        "invalid_reasons": [],
    }
    if not journal_path.is_file():
        return out

    route_keys: list[str] = []
    prompt_hashes: list[str] = []
    profile_hashes: list[str | None] = []
    served_models: list[str | None] = []
    fingerprints: list[str | None] = []
    invalid_reasons: list[str] = []

    record_tip: int | None = None
    unpublished_ends: set[int] = set()
    meta_path = session_dir / "meta.json"
    if meta_path.is_file():
        try:
            meta_obj = json.loads(meta_path.read_text(encoding="utf-8", errors="replace"))
            if isinstance(meta_obj, dict):
                rt = meta_obj.get("record_tip")
                if is_native_int(rt):
                    record_tip = rt
                unpub = meta_obj.get("unpublished")
                if isinstance(unpub, list):
                    unpublished_ends = {x for x in unpub if is_native_int(x)}
        except json.JSONDecodeError:
            invalid_reasons.append("CorruptMetaJson")

    raw_text = journal_path.read_text(encoding="utf-8", errors="replace")
    for line_no, raw_line in enumerate(raw_text.splitlines(), start=1):
        line = raw_line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            invalid_reasons.append(f"CorruptJournalLine:{line_no}")
            continue
        nodes = rec.get("nodes")
        if not isinstance(nodes, list) or len(nodes) == 0:
            continue
        last_id = nodes[-1].get("id") if isinstance(nodes[-1], dict) else None
        if is_native_int(last_id):
            if record_tip is not None and last_id > record_tip:
                continue
            if last_id in unpublished_ends:
                continue
        for node in nodes:
            if not isinstance(node, dict):
                continue
            nid = node.get("id")
            if not is_native_int(nid) or nid <= start_head:
                continue
            kind = node.get("kind")
            if not isinstance(kind, dict) or "model_turn" not in kind:
                continue
            mt = kind["model_turn"]
            if not isinstance(mt, dict):
                continue

            out["published_turns"] += 1

            rp = mt.get("run_purpose")
            if rp != "eval":
                invalid_reasons.append(f"InvalidRunPurpose:{rp!r}")

            ph = mt.get("profile_hash")
            profile_hashes.append(ph)
            if expected_profile_hash is None:
                if ph is not None:
                    invalid_reasons.append("UnexpectedProfileHash")
            else:
                if ph != expected_profile_hash:
                    invalid_reasons.append("ProfileHashMismatch")

            rk = mt.get("route_key")
            if isinstance(rk, str) and rk:
                route_keys.append(rk)
            eph = mt.get("effective_prompt_hash")
            if isinstance(eph, str) and eph:
                prompt_hashes.append(eph)

            sm = mt.get("served_model")
            served_models.append(sm if isinstance(sm, str) and sm else None)
            fp = mt.get("system_fingerprint")
            fingerprints.append(fp if isinstance(fp, str) and fp else None)

    unique_rks = list(dict.fromkeys(route_keys))
    if len(unique_rks) > 1:
        invalid_reasons.append("MixedRouteKey")

    unique_phs = list(dict.fromkeys(prompt_hashes))
    unique_prof = list(dict.fromkeys(profile_hashes))

    out["route_key"] = unique_rks[0] if unique_rks else None
    out["effective_prompt_hashes"] = unique_phs
    out["effective_prompt_hash"] = unique_phs[0] if unique_phs else None
    out["profile_hashes"] = unique_prof
    out["profile_hash"] = unique_prof[0] if len(unique_prof) == 1 else (unique_prof[0] if unique_prof else None)
    out["served_models"] = served_models
    out["system_fingerprints"] = fingerprints
    out["invalid_reasons"] = list(dict.fromkeys(invalid_reasons))
    return out


def _truncate_snippet(data: bytes) -> str:
    text = data[:MAX_CHECK_SNIPPET_BYTES].decode("utf-8", errors="replace")
    if len(data) > MAX_CHECK_SNIPPET_BYTES:
        text += "\n...[truncated]"
    return text


def _run_independent_checks(
    case: CaseSpec,
    slot: NeutralSlot,
    *,
    arm_session_dir: Path,
    events_file: Path,
    result_file: Path,
    parent_env: dict[str, str] | None = None,
) -> list[dict[str, Any]]:
    """Run every declared case check script independently with HANU_EVAL_* environment variables."""
    src = os.environ if parent_env is None else parent_env
    check_env = {
        "PATH": src.get("PATH", "/usr/bin:/bin"),
        "HOME": os.path.realpath(slot.home),
        "TMPDIR": os.path.realpath(slot.tmp),
        "LANG": "en_US.UTF-8",
        "HANU_EVAL_WORKDIR": slot.real_worktree(),
        "HANU_EVAL_SESSION_DIR": os.fspath(arm_session_dir),
        "HANU_EVAL_CONTEXT_FILE": os.fspath(arm_session_dir / "working" / "context.jsonl"),
        "HANU_EVAL_JOURNAL_FILE": os.fspath(arm_session_dir / "session.jsonl"),
        "HANU_EVAL_EVENTS_FILE": os.path.realpath(events_file),
        "HANU_EVAL_RESULT_FILE": os.path.realpath(result_file),
        "HANU_EVAL_CASE_DIR": os.path.realpath(case.case_dir),
    }

    results: list[dict[str, Any]] = []
    for chk in case.checks:
        if chk.broken_reason is not None or chk.resolved_path is None:
            results.append(
                {
                    "id": chk.id,
                    "status": "invalid",
                    "exit_code": None,
                    "reason": f"BrokenChecker:{chk.broken_reason or 'missing'}",
                    "duration_ms": 0,
                    "stdout": "",
                    "stderr": "",
                }
            )
            continue

        if chk.runner_kind == "python":
            argv = [sys.executable, "-IB", os.fspath(chk.resolved_path)]
        elif chk.runner_kind == "bash":
            argv = ["bash", os.fspath(chk.resolved_path)]
        else:
            argv = [os.fspath(chk.resolved_path)]

        t0 = time.monotonic()
        try:
            proc = subprocess.run(
                argv,
                cwd=slot.real_worktree(),
                env=check_env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                timeout=chk.timeout_s,
            )
            dur_ms = int((time.monotonic() - t0) * 1000)
            if proc.returncode == 0:
                status = "pass"
                reason = None
            elif proc.returncode == 1:
                status = "fail"
                reason = "CheckFailed"
            else:
                status = "invalid"
                reason = f"BrokenChecker:exit_{proc.returncode}"
            results.append(
                {
                    "id": chk.id,
                    "status": status,
                    "exit_code": proc.returncode,
                    "reason": reason,
                    "duration_ms": dur_ms,
                    "stdout": _truncate_snippet(proc.stdout),
                    "stderr": _truncate_snippet(proc.stderr),
                }
            )
        except subprocess.TimeoutExpired as exc:
            dur_ms = int((time.monotonic() - t0) * 1000)
            results.append(
                {
                    "id": chk.id,
                    "status": "invalid",
                    "exit_code": None,
                    "reason": "BrokenChecker:timeout",
                    "duration_ms": dur_ms,
                    "stdout": _truncate_snippet(exc.stdout or b""),
                    "stderr": _truncate_snippet(exc.stderr or b""),
                }
            )
        except OSError as exc:
            dur_ms = int((time.monotonic() - t0) * 1000)
            results.append(
                {
                    "id": chk.id,
                    "status": "invalid",
                    "exit_code": None,
                    "reason": f"BrokenChecker:{type(exc).__name__}",
                    "duration_ms": dur_ms,
                    "stdout": "",
                    "stderr": str(exc)[:MAX_CHECK_SNIPPET_BYTES],
                }
            )
    return results


def _run_single_arm(
    *,
    arm_name: str,
    arm_spec: ArmSpec,
    plan: PlanSpec,
    case: CaseSpec,
    case_pair_index: int,
    slot: NeutralSlot,
    hanu_bin: Path,
    remaining_microusd: int | None,
    artifacts_dir: Path | None,
    config_dir: Path | None,
    models_json: Path | None,
    base_url: str | None,
    transport: str | None,
    parent_env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Execute one completely isolated arm inside the neutral slot, check it, archive, and wipe."""
    slot.reset()
    extra_key_vars = stage_slot_config(slot, config_dir=config_dir, models_json=models_json)
    arm_env = build_arm_env(slot, parent_env=parent_env, extra_key_env_names=extra_key_vars)
    active_secrets = collect_active_secrets(parent_env=parent_env, extra_key_env_names=extra_key_vars)

    arm_session_dir = slot.sessions_root() / ARM_NEUTRAL_SESSION_ID
    expected_profile_hash = arm_spec.overlay_spec.profile_hash if arm_spec.overlay_spec is not None else None

    events_bytes = b""
    stderr_bytes = b""
    result_obj: dict[str, Any] | None = None
    checks_report: list[dict[str, Any]] = []
    invalid_reasons: list[str] = []
    failure_reasons: list[str] = []
    input_digest: str | None = None
    exit_code: int | None = None
    duration_ms = 0
    stop_reason: str | None = None
    result_status: str | None = None
    effects_unknown = False
    ledger_truncated = False
    cost_total_microusd: int | None = None
    cost_own_microusd: int | None = None
    cost_children_microusd: int | None = None
    cost_unknown = False
    input_tokens = 0
    cached_tokens = 0
    output_tokens = 0
    journal_info: dict[str, Any] = {
        "published_turns": 0,
        "route_key": None,
        "effective_prompt_hash": None,
        "effective_prompt_hashes": [],
        "profile_hash": None,
        "profile_hashes": [],
        "served_models": [],
        "system_fingerprints": [],
        "invalid_reasons": [],
    }
    start_error_obj: dict[str, Any] | None = None
    seeded_ok = True

    try:
        materialize_initial_state(case, slot)
        if case.seed_session_dir is not None:
            try:
                materialize_seed_session(case.seed_session_dir, slot, active_secrets=active_secrets)
                verify_seed_session(hanu_bin, slot, arm_env)
            except (SeedSessionError, SafetyError) as exc:
                seeded_ok = False
                invalid_reasons.append(f"SeedSessionInvalid:{exc.code}")
                cost_total_microusd = 0
                cost_unknown = False

        if seeded_ok:
            input_digest = compute_input_digest(slot, case)

            argv = [os.fspath(hanu_bin), plan.role]
            if case.seed_session_dir is not None:
                argv.extend(["--resume", "seed", "--fork", "--session-id", ARM_NEUTRAL_SESSION_ID])
            else:
                argv.extend(["--session-id", ARM_NEUTRAL_SESSION_ID])
            argv.extend(
                [
                    "-p",
                    case.task_text,
                    "--json-events",
                    "--hard-limits",
                    "--run-purpose",
                    "eval",
                    "--model",
                    plan.model,
                    "--effort",
                    plan.effort,
                    "--max-turns",
                    str(plan.max_turns_per_arm),
                    "--timeout",
                    plan.timeout_per_arm,
                ]
            )
            if remaining_microusd is not None:
                argv.extend(["--max-cost", format_microusd(remaining_microusd)])
            if base_url is not None:
                argv.extend(["--base-url", base_url])
            if transport is not None:
                argv.extend(["--transport", transport])
            if arm_spec.resolved_overlay_path is not None:
                argv.extend(["--prompt-overlay", os.fspath(arm_spec.resolved_overlay_path)])

            outer_timeout = max(30, plan.timeout_per_arm_s + OUTER_TIMEOUT_GRACE_S)
            t0 = time.monotonic()
            outer_timed_out = False
            try:
                proc = subprocess.run(
                    argv,
                    cwd=slot.real_worktree(),
                    env=arm_env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    timeout=outer_timeout,
                )
                duration_ms = int((time.monotonic() - t0) * 1000)
                exit_code = proc.returncode
                events_bytes = proc.stdout
                stderr_bytes = proc.stderr
            except subprocess.TimeoutExpired as exc:
                duration_ms = int((time.monotonic() - t0) * 1000)
                outer_timed_out = True
                exit_code = 124
                events_bytes = exc.stdout or b""
                stderr_bytes = exc.stderr or b""

            parsed = _parse_events_jsonl(events_bytes)
            start_event = parsed["start"]
            start_error_obj = parsed["start_error"]
            result_obj = parsed["result"]
            limit_events = parsed["limits"]
            ledger_truncated = any(bool(ev.get("ledger_truncated")) for ev in limit_events)

            events_file = slot.tmp / "events.jsonl"
            result_file = slot.tmp / "result.json"
            events_file.write_bytes(events_bytes)
            os.chmod(events_file, 0o600)
            result_file.write_bytes(
                (json.dumps(result_obj if result_obj is not None else {}, indent=2, ensure_ascii=False) + "\n").encode(
                    "utf-8"
                )
            )
            os.chmod(result_file, 0o600)

            if start_error_obj is not None:
                code = str(start_error_obj.get("code") or "Unknown")
                invalid_reasons.append(f"StartError:{code}")
                if code == "CostUnenforceable":
                    cost_total_microusd = None
                    cost_unknown = True
                elif start_event is None:
                    cost_total_microusd = 0
                    cost_unknown = False
            elif start_event is None:
                invalid_reasons.append(f"MissingStartEvent:exit_{exit_code}")
                cost_total_microusd = None
                cost_unknown = True

            if start_event is not None:
                start_head = start_event.get("head")
                start_head_int = start_head if is_native_int(start_head) else 0
                actual_sid = start_event.get("session_id")
                if isinstance(actual_sid, str) and actual_sid:
                    arm_session_dir = slot.sessions_root() / actual_sid

                journal_info = _inspect_arm_journal(
                    arm_session_dir,
                    start_head=start_head_int,
                    expected_profile_hash=expected_profile_hash,
                )
                invalid_reasons.extend(journal_info["invalid_reasons"])

                if result_obj is not None:
                    stop_reason = result_obj.get("stop_reason")
                    result_status = result_obj.get("status")
                    effects_unknown = bool(result_obj.get("effects_unknown"))
                    if is_native_int(result_obj.get("duration_ms")):
                        duration_ms = int(result_obj["duration_ms"])
                    input_tokens = int(result_obj.get("input_tokens") or 0)
                    cached_tokens = int(result_obj.get("cached_tokens") or 0)
                    output_tokens = int(result_obj.get("output_tokens") or 0)

                    raw_ct = result_obj.get("cost_total")
                    raw_co = result_obj.get("cost_own")
                    raw_cc = result_obj.get("cost_children")
                    cost_own_microusd = raw_co if is_native_int(raw_co) and raw_co >= 0 else None
                    cost_children_microusd = raw_cc if is_native_int(raw_cc) and raw_cc >= 0 else None
                    if is_native_int(raw_ct) and raw_ct >= 0 and not ledger_truncated:
                        cost_total_microusd = int(raw_ct)
                        cost_unknown = False
                    else:
                        cost_total_microusd = None
                        cost_unknown = True
                else:
                    if outer_timed_out:
                        stop_reason = "timeout"
                    cost_total_microusd = None
                    cost_unknown = True

                # RFC v2 §5.2: Run checks whenever workspace is intact, even after timeouts/limit violations.
                if slot.worktree.is_dir():
                    checks_report = _run_independent_checks(
                        case,
                        slot,
                        arm_session_dir=arm_session_dir,
                        events_file=events_file,
                        result_file=result_file,
                        parent_env=parent_env,
                    )
                    for chk_res in checks_report:
                        if chk_res["status"] == "invalid":
                            invalid_reasons.append(chk_res["reason"] or "BrokenChecker")

                # Classify runtime / limit failures (count as arm `fail`, never `pass`).
                if stop_reason in ("timeout", "turn_limit", "cost_limit") or exit_code in (3, 124) or outer_timed_out:
                    failure_reasons.append(f"LimitViolation:{stop_reason or f'exit_{exit_code}'}")
                elif (
                    result_obj is None
                    or result_status == "error"
                    or stop_reason in ("error", "cancelled", "stream_dropped_after_tool")
                    or effects_unknown
                    or exit_code != 0
                ):
                    failure_reasons.append(
                        f"RuntimeError:{result_obj.get('error') if result_obj and result_obj.get('error') else (stop_reason or f'exit_{exit_code}')}"
                    )

        invalid_reasons = list(dict.fromkeys(invalid_reasons))
        failure_reasons = list(dict.fromkeys(failure_reasons))

        if invalid_reasons:
            arm_status = "invalid"
        elif failure_reasons:
            arm_status = "fail"
        elif checks_report and all(c["status"] == "pass" for c in checks_report):
            arm_status = "pass"
        else:
            arm_status = "fail"
            if not any(c["status"] == "fail" for c in checks_report):
                failure_reasons.append("NoPassingChecks")
            else:
                for c in checks_report:
                    if c["status"] == "fail":
                        failure_reasons.append(f"CheckFailed:{c['id']}")

        arm_summary: dict[str, Any] = {
            "arm": arm_name,
            "label": arm_spec.label,
            "status": arm_status,
            "input_digest": input_digest,
            "exit_code": exit_code,
            "result_status": result_status,
            "stop_reason": stop_reason,
            "effects_unknown": effects_unknown,
            "start_error": start_error_obj,
            "invalid_reasons": invalid_reasons,
            "failure_reasons": failure_reasons,
            "published_turns": journal_info["published_turns"],
            "route_key": journal_info["route_key"],
            "effective_prompt_hash": journal_info["effective_prompt_hash"],
            "effective_prompt_hashes": journal_info["effective_prompt_hashes"],
            "expected_profile_hash": expected_profile_hash,
            "profile_hash": journal_info["profile_hash"],
            "served_models": journal_info["served_models"],
            "system_fingerprints": journal_info["system_fingerprints"],
            "cost_own_microusd": cost_own_microusd,
            "cost_children_microusd": cost_children_microusd,
            "cost_total_microusd": cost_total_microusd,
            "cost_unknown": cost_unknown,
            "ledger_truncated": ledger_truncated,
            "input_tokens": input_tokens,
            "cached_tokens": cached_tokens,
            "output_tokens": output_tokens,
            "duration_ms": duration_ms,
            "checks": checks_report,
            "artifact_dir": None,
        }

        if artifacts_dir is not None:
            dest = Path(artifacts_dir) / case.id / f"pair-{case_pair_index:02d}-{arm_name}"
            archived = archive_arm_slot(
                slot,
                dest,
                arm_session_dir=arm_session_dir if arm_session_dir.is_dir() else None,
                events_bytes=events_bytes,
                stderr_bytes=stderr_bytes,
                result_obj=result_obj,
                checks_report=checks_report,
                arm_summary=arm_summary,
            )
            arm_summary["artifact_dir"] = os.path.realpath(archived)

        return arm_summary
    finally:
        slot.wipe()


def run_experiment(
    *,
    plan_path: str | Path,
    hanu_bin: str | Path,
    out_path: str | Path,
    artifacts_dir: str | Path | None = None,
    config_dir: str | Path | None = None,
    base_url: str | None = None,
    transport: str | None = None,
    models_json: str | Path | None = None,
    parent_env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Run a full frozen paired A/B experiment and write an immutable 0600 receipt."""
    dest = Path(out_path)
    if os.path.lexists(dest):
        raise ReceiptExistsError(dest)

    hanu_resolved, hanu_sha, hanu_version = _probe_hanu_binary(Path(hanu_bin), parent_env=parent_env)
    plan = load_plan(plan_path)

    cfg_dir_path: Path | None = None
    config_json_digest: str | None = None
    models_json_digest: str | None = None
    if config_dir is not None:
        cfg_dir_path = Path(os.path.realpath(config_dir))
        if not cfg_dir_path.is_dir():
            raise UsageError("ConfigDirNotFound", f"config dir not found: {config_dir}")
        cfg_file = cfg_dir_path / "config.json"
        if os.path.lexists(cfg_file):
            raw_cfg, _ = read_regular_file_safe(cfg_file, label="config.json", root=cfg_dir_path, nofollow_leaf=True)
            config_json_digest = _sanitize_config_for_digest(raw_cfg)
        cfg_models = cfg_dir_path / "models.json"
        if os.path.lexists(cfg_models):
            raw_m, _ = read_regular_file_safe(cfg_models, label="models.json", root=cfg_dir_path, nofollow_leaf=True)
            models_json_digest = hashlib.sha256(raw_m).hexdigest()

    models_json_path: Path | None = None
    if models_json is not None:
        raw_m, resolved_m = read_regular_file_safe(Path(models_json), label="models_json", nofollow_leaf=True)
        models_json_path = resolved_m
        models_json_digest = hashlib.sha256(raw_m).hexdigest()

    # Freeze and validate every declared case before Pair 0.
    all_case_ids = list(plan.target_cases) + list(plan.regression_cases)
    cases: dict[str, CaseSpec] = {}
    suite_entries: list[list[str]] = []
    for role_set, cid_list in (("target", plan.target_cases), ("regression", plan.regression_cases)):
        for cid in cid_list:
            case_spec = load_case(plan.cases_dir / cid)
            cases[cid] = case_spec
            suite_entries.append([cid, role_set, _freeze_case_digest(case_spec)])

    environment_obj: dict[str, Any] = {
        "hanu_version": hanu_version,
        "hanu_binary_sha256": hanu_sha,
        "os": platform.system(),
        "arch": platform.machine(),
        "model": plan.model,
        "effort": plan.effort,
        "role": plan.role,
        "mode": plan.mode,
        "transport": transport,
        "base_url": base_url,
        "config_json_digest": config_json_digest,
        "models_json_digest": models_json_digest,
    }
    env_digest = hashlib.sha256(
        json.dumps(environment_obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()
    suite_digest = hashlib.sha256(
        json.dumps(suite_entries, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()

    digests = {
        "plan": plan.plan_raw_sha256,
        "baseline": _arm_content_digest(plan.baseline),
        "candidate": _arm_content_digest(plan.candidate),
        "baseline_profile_hash": plan.baseline.overlay_spec.profile_hash if plan.baseline.overlay_spec else None,
        "candidate_profile_hash": plan.candidate.overlay_spec.profile_hash if plan.candidate.overlay_spec else None,
        "environment": env_digest,
        "suite": suite_digest,
    }

    artifacts_path = Path(artifacts_dir) if artifacts_dir is not None else None
    pairs: list[dict[str, Any]] = []
    incomplete_attempts: list[dict[str, Any]] = []
    known_spent_microusd = 0
    extra_unknown_cost_arms = 0
    extra_ledger_truncated = False
    extra_known_cost_microusd = 0

    schedule: list[tuple[int, int, str, str]] = []
    pair_idx = 0
    for role_set, cid_list in (("target", plan.target_cases), ("regression", plan.regression_cases)):
        for cid in cid_list:
            for rep in range(plan.pairs_per_case):
                schedule.append((pair_idx, rep, cid, role_set))
                pair_idx += 1

    with tempfile.TemporaryDirectory(prefix="hanu-eval-") as run_tmp_str:
        run_tmp = Path(os.path.realpath(run_tmp_str))
        os.chmod(run_tmp, 0o700)
        slot = NeutralSlot.under(run_tmp)

        for p_idx, case_rep, cid, role_set in schedule:
            if plan.max_total_cost_microusd is not None and known_spent_microusd >= plan.max_total_cost_microusd:
                break

            order = ["baseline", "candidate"] if (p_idx % 2 == 0) else ["candidate", "baseline"]
            arms_by_name: dict[str, dict[str, Any]] = {}
            aborted_mid_pair = False

            for pos, arm_name in enumerate(order):
                if pos > 0 and plan.max_total_cost_microusd is not None and known_spent_microusd >= plan.max_total_cost_microusd:
                    aborted_mid_pair = True
                    break

                rem: int | None = None
                if plan.max_total_cost_microusd is not None:
                    rem = max(1, plan.max_total_cost_microusd - known_spent_microusd)

                arm_spec = plan.baseline if arm_name == "baseline" else plan.candidate
                arm_res = _run_single_arm(
                    arm_name=arm_name,
                    arm_spec=arm_spec,
                    plan=plan,
                    case=cases[cid],
                    case_pair_index=case_rep,
                    slot=slot,
                    hanu_bin=hanu_resolved,
                    remaining_microusd=rem,
                    artifacts_dir=artifacts_path,
                    config_dir=cfg_dir_path,
                    models_json=models_json_path,
                    base_url=base_url,
                    transport=transport,
                    parent_env=parent_env,
                )
                arms_by_name[arm_name] = arm_res
                if arm_res["cost_total_microusd"] is not None:
                    known_spent_microusd += int(arm_res["cost_total_microusd"])

            if aborted_mid_pair:
                for executed_arm in arms_by_name.values():
                    incomplete_attempts.append(
                        {
                            "pair_index": p_idx,
                            "case_pair_index": case_rep,
                            "case_id": cid,
                            "role_set": role_set,
                            "reason": "BudgetExhaustedMidPair",
                            "arm": executed_arm,
                        }
                    )
                    if executed_arm.get("ledger_truncated"):
                        extra_ledger_truncated = True
                    if executed_arm.get("cost_unknown") or executed_arm.get("cost_total_microusd") is None:
                        extra_unknown_cost_arms += 1
                    else:
                        extra_known_cost_microusd += int(executed_arm["cost_total_microusd"])
                break

            pair_record = classify_pair(
                pair_index=p_idx,
                case_pair_index=case_rep,
                case_id=cid,
                role_set=role_set,
                order=order,
                baseline=arms_by_name["baseline"],
                candidate=arms_by_name["candidate"],
            )
            pairs.append(pair_record)

    base_prompt_bytes = plan.baseline.overlay_spec.prompt_bytes if plan.baseline.overlay_spec else 0
    cand_prompt_bytes = plan.candidate.overlay_spec.prompt_bytes if plan.candidate.overlay_spec else 0
    base_rule_text_bytes = plan.baseline.overlay_spec.rule_text_bytes if plan.baseline.overlay_spec else 0
    cand_rule_text_bytes = plan.candidate.overlay_spec.rule_text_bytes if plan.candidate.overlay_spec else 0

    summary = compute_verdict(
        pairs=pairs,
        target_cases=plan.target_cases,
        regression_cases=plan.regression_cases,
        pairs_per_case=plan.pairs_per_case,
        primary=plan.primary,
        min_target_net_wins=plan.min_target_net_wins,
        max_regression_losses=plan.max_regression_losses,
        max_total_cost_usd=plan.max_total_cost_usd,
        max_total_cost_microusd=plan.max_total_cost_microusd,
        drift_policy=plan.drift_policy,
        baseline_prompt_bytes=base_prompt_bytes,
        candidate_prompt_bytes=cand_prompt_bytes,
        baseline_rule_text_bytes=base_rule_text_bytes,
        candidate_rule_text_bytes=cand_rule_text_bytes,
        environment_comparable=True,
        extra_unknown_cost_arms=extra_unknown_cost_arms,
        extra_ledger_truncated=extra_ledger_truncated,
        extra_known_cost_microusd=extra_known_cost_microusd,
    )

    receipt: dict[str, Any] = {
        "schema": RECEIPT_SCHEMA_VERSION,
        "experiment_id": plan.experiment_id,
        "created_at_ms": int(time.time() * 1000),
        "target": plan.target,
        "role": plan.role,
        "base_rev": plan.base_rev,
        "digests": digests,
        "environment": environment_obj,
        "plan": {
            "version": plan.version,
            "experiment_id": plan.experiment_id,
            "target": plan.target,
            "role": plan.role,
            "base_rev": plan.base_rev,
            "baseline": {
                "label": plan.baseline.label,
                "overlay": plan.baseline.overlay,
                "profile_hash": digests["baseline_profile_hash"],
                "prompt_bytes": base_prompt_bytes,
            },
            "candidate": {
                "label": plan.candidate.label,
                "overlay": plan.candidate.overlay,
                "profile_hash": digests["candidate_profile_hash"],
                "prompt_bytes": cand_prompt_bytes,
            },
            "suite": plan.suite,
            "model": plan.model,
            "effort": plan.effort,
            "mode": plan.mode,
            "primary": plan.primary,
            "target_cases": list(plan.target_cases),
            "regression_cases": list(plan.regression_cases),
            "pairs_per_case": plan.pairs_per_case,
            "order": plan.order,
            "min_target_net_wins": plan.min_target_net_wins,
            "max_regression_losses": plan.max_regression_losses,
            "max_turns_per_arm": plan.max_turns_per_arm,
            "timeout_per_arm": plan.timeout_per_arm,
            "max_total_cost_usd": plan.max_total_cost_usd,
            "drift_policy": plan.drift_policy,
        },
        "pairs": pairs,
        "incomplete_attempts": incomplete_attempts,
        "aggregates": summary["aggregates"],
        "costs": summary["costs"],
        "drift": summary["drift"],
        "verdict": summary["verdict"],
        "reasons": summary["reasons"],
    }

    write_immutable_receipt(dest, receipt)
    return receipt
