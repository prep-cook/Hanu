"""Pure Python 3 stdlib unit tests for Phase 3 paired A/B evaluator (tools/rsi_eval)."""

from __future__ import annotations

from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import textwrap
import unittest

if not __debug__:
    raise SystemExit("eval_unit.py requires Python assertions")

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.rsi_eval import _fs, cli, runner, sandbox, schema, verdict  # noqa: E402


def _make_arm(
    *,
    arm: str = "baseline",
    status: str = "pass",
    input_digest: str = "a" * 64,
    route_key: str | None = "r" * 64,
    served_models: list[str | None] | None = None,
    system_fingerprints: list[str | None] | None = None,
    cost_total_microusd: int | None = 1000,
    cost_unknown: bool = False,
    ledger_truncated: bool = False,
    invalid_reasons: list[str] | None = None,
    published_turns: int = 1,
) -> dict:
    return {
        "arm": arm,
        "label": arm,
        "status": status,
        "input_digest": input_digest,
        "route_key": route_key,
        "served_models": ["gpt-5.4-served"] if served_models is None else served_models,
        "system_fingerprints": ["fp_a"] if system_fingerprints is None else system_fingerprints,
        "cost_total_microusd": cost_total_microusd,
        "cost_unknown": cost_unknown,
        "ledger_truncated": ledger_truncated,
        "invalid_reasons": [] if invalid_reasons is None else list(invalid_reasons),
        "published_turns": published_turns,
        "input_tokens": 100,
        "cached_tokens": 20,
        "output_tokens": 50,
        "duration_ms": 250,
    }


def _make_pair(
    idx: int,
    case_id: str,
    role_set: str,
    base_status: str,
    cand_status: str,
    *,
    base_kw: dict | None = None,
    cand_kw: dict | None = None,
) -> dict:
    order = ["baseline", "candidate"] if idx % 2 == 0 else ["candidate", "baseline"]
    return verdict.classify_pair(
        pair_index=idx,
        case_pair_index=idx,
        case_id=case_id,
        role_set=role_set,
        order=order,
        baseline=_make_arm(arm="baseline", status=base_status, **(base_kw or {})),
        candidate=_make_arm(arm="candidate", status=cand_status, **(cand_kw or {})),
    )


def _write_json(path: Path, obj: object) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    return path


def _journal_line(nodes: list[dict]) -> str:
    canon = json.dumps(nodes, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return json.dumps({"hash": hashlib.sha256(canon).hexdigest(), "nodes": nodes}, separators=(",", ":"), ensure_ascii=False)


def _tree_sha256(root: Path) -> str:
    h = hashlib.sha256()
    _fs.hash_tree(h, root)
    return h.hexdigest()


def _build_minimal_seed_session(
    seed_dir: Path,
    *,
    orig_cwd: str = sandbox.CASE_WORKDIR_PLACEHOLDER,
    meta_overrides: dict | None = None,
    opaque_blobs: list[dict] | None = None,
    env_delta: list[dict] | None = None,
    snapshot_blob_bytes: bytes | None = None,
) -> Path:
    seed_dir.mkdir(parents=True, exist_ok=True)
    (seed_dir / "blobs").mkdir(exist_ok=True)
    (seed_dir / "working").mkdir(exist_ok=True)

    nodes_0 = [{
        "id": 0, "parent_id": None, "ts_ms": 1000,
        "kind": {"session_init": {
            "initial_shell": {"cwd": orig_cwd, "env_delta": [] if env_delta is None else env_delta},
            "key_names": ["ARTIFICIAL_ANALYSIS_API_KEY", "HANU_API_KEY"],
        }},
    }]
    nodes_1 = [
        {"id": 1, "parent_id": 0, "ts_ms": 1001, "kind": {"user_message": {"text": "keep build req", "source": "prompt"}}},
        {"id": 2, "parent_id": 1, "ts_ms": 1002, "kind": {"model_turn": {"opaque_blobs": [] if opaque_blobs is None else opaque_blobs}}},
        {"id": 3, "parent_id": 2, "ts_ms": 1003, "kind": {"tool_exec": {
            "effective_cwd": f"{orig_cwd}/sub",
            "next_shell": {"cwd": f"{orig_cwd}/sub", "env_delta": []},
        }}},
    ]
    batches = [nodes_0, nodes_1]
    head = 3
    if snapshot_blob_bytes is not None:
        blob_hex = hashlib.sha256(snapshot_blob_bytes).hexdigest()
        (seed_dir / "blobs" / blob_hex).write_bytes(snapshot_blob_bytes)
        batches.append([{
            "id": 4, "parent_id": 3, "ts_ms": 1004,
            "kind": {"context_edit": {"prev_hash": {"digest": [0] * 32}, "snapshot_blob": {"digest": list(bytes.fromhex(blob_hex))}}},
        }])
        head = 4
    (seed_dir / "session.jsonl").write_text("\n".join(_journal_line(b) for b in batches) + "\n", encoding="utf-8")

    meta: dict = {
        "head": head,
        "git_branch": "feat/old",
        "git_worktree": "/old/repo",
        "git_common_dir": "/old/repo/.git",
        "cwd": f"{orig_cwd}/sub",
    }
    if meta_overrides:
        meta.update(meta_overrides)
    (seed_dir / "meta.json").write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
    return seed_dir


def _build_valid_case(
    cases_dir: Path,
    case_id: str,
    *,
    with_seed: bool = False,
    check_py_body: str = "import sys\nsys.exit(0)\n",
    case_overrides: dict | None = None,
) -> Path:
    cdir = cases_dir / case_id
    (cdir / "initial-state").mkdir(parents=True, exist_ok=True)
    (cdir / "initial-state" / "README.txt").write_text("hello world\n", encoding="utf-8")
    (cdir / "task.md").write_text("Complete the task cleanly.\n", encoding="utf-8")
    (cdir / "checks").mkdir(parents=True, exist_ok=True)
    (cdir / "checks" / "verify.py").write_text(check_py_body, encoding="utf-8")

    case_obj: dict = {
        "version": 1,
        "id": case_id,
        "kind": "synthetic",
        "family": "context_edit",
        "source": {"feedback_id": "fb-19", "session_id": "s1", "before_node": 3},
        "initial_state": "initial-state/",
        "task": "task.md",
        "checks": ["verify"],
        "pass": "all",
    }
    if with_seed:
        _build_minimal_seed_session(cdir / "initial-state" / "session")
        case_obj["seed_session"] = "initial-state/session/"
    if case_overrides:
        case_obj.update(case_overrides)
    _write_json(cdir / "case.json", case_obj)
    return cdir


class VerdictPrecedenceTests(unittest.TestCase):
    def test_compute_verdict(self) -> None:
        default = verdict.VerdictPolicy(
            target_cases=("ctx-01",), regression_cases=(), pairs_per_case=1, primary="task_pass",
            min_target_net_wins=1, max_regression_losses=0, max_total_cost_usd=None, max_total_cost_microusd=None,
        )
        gated = replace(default, max_total_cost_usd="1.00", max_total_cost_microusd=1_000_000)
        regression = replace(default, regression_cases=("keep-01",))
        prune = replace(regression, primary="prune_prompt_bytes", min_target_net_wins=0, baseline_prompt_bytes=200)
        across = replace(default, pairs_per_case=2, min_target_net_wins=2)
        rfc = replace(
            gated, target_cases=("ctx-01", "ctx-02"), regression_cases=("keep-01", "keep-02"),
            pairs_per_case=3, min_target_net_wins=2, max_total_cost_usd="2.00", max_total_cost_microusd=2_000_000,
        )
        win = _make_pair(0, "ctx-01", "target", "fail", "pass")
        second_win = _make_pair(1, "ctx-01", "target", "fail", "pass")
        tie = _make_pair(1, "ctx-01", "target", "pass", "pass")
        rfc_pairs = [
            win, second_win, _make_pair(2, "ctx-01", "target", "pass", "pass"),
            _make_pair(3, "ctx-02", "target", "fail", "pass"),
            _make_pair(4, "ctx-02", "target", "pass", "fail"),
            _make_pair(5, "ctx-02", "target", "pass", "pass"),
            *[_make_pair(i, "keep-01" if i < 9 else "keep-02", "regression", "pass", "pass") for i in range(6, 12)],
        ]
        reg_pairs = [win, second_win, _make_pair(2, "keep-01", "regression", "pass", "fail"),
                     _make_pair(3, "keep-01", "regression", "pass", "pass")]
        prune_pairs = [_make_pair(0, "ctx-01", "target", "pass", "pass"),
                       _make_pair(1, "keep-01", "regression", "pass", "pass")]
        invalid_pairs = [
            _make_pair(0, "ctx-01", "target", "invalid", "pass", base_kw={"invalid_reasons": ["BrokenChecker"]}),
            _make_pair(1, "keep-01", "regression", "pass", "fail"),
        ]
        expensive = {"cost_total_microusd": 600_000}
        over = _make_pair(0, "ctx-01", "target", "fail", "pass", base_kw=expensive, cand_kw=expensive)
        unknown = _make_pair(0, "ctx-01", "target", "fail", "pass",
                             base_kw={"cost_total_microusd": None, "cost_unknown": True})
        truncated = _make_pair(0, "ctx-01", "target", "fail", "pass", cand_kw={"ledger_truncated": True})
        fp_b = {"system_fingerprints": ["fp_b"]}
        missing = {"system_fingerprints": [None]}
        mixed = _make_pair(0, "ctx-01", "target", "fail", "pass", cand_kw=fp_b)
        across_pairs = [win, _make_pair(1, "ctx-01", "target", "fail", "pass", base_kw=fp_b, cand_kw=fp_b)]
        null = _make_pair(0, "ctx-01", "target", "fail", "pass", base_kw=missing, cand_kw=missing)

        scenarios = [
            ("rfc_v2_illustrative_pass", rfc, rfc_pairs, "pass", ["PrimaryTargetMet"]),
            ("regression_despite_target_wins", replace(gated, regression_cases=("keep-01",), pairs_per_case=2),
             reg_pairs, "fail", ["RegressionLossThresholdExceeded"]),
            ("total_cost_budget_exceeded", gated, [over], "fail", ["TotalCostBudgetExceeded"]),
            ("missed_primary_target", across, [win, tie], "fail", ["PrimaryTargetMissed"]),
            ("prune_prompt_bytes_reduced", replace(prune, candidate_prompt_bytes=80),
             prune_pairs, "pass", ["PrimaryTargetMet", "PromptBytesReduced"]),
            ("prune_prompt_bytes_equal", replace(prune, candidate_prompt_bytes=200),
             prune_pairs, "fail", ["PromptBytesNotReduced"]),
            ("missing_pair_preempts_regression", replace(gated, regression_cases=("keep-01",)),
             [_make_pair(0, "keep-01", "regression", "pass", "fail")], "inconclusive", ["MissingPlannedPairs"]),
            ("invalid_pair_preempts_regression", regression, invalid_pairs, "inconclusive", ["InvalidPairsPresent"]),
            ("unknown_cost_with_budget", gated, [unknown], "inconclusive", ["UnverifiableMonetaryBudget"]),
            ("unknown_cost_no_budget", default, [unknown], "pass", ["PrimaryTargetMet"]),
            ("truncated_ledger", gated, [truncated], "inconclusive", ["UnverifiableMonetaryBudget"]),
            ("within_pair_drift", default, [mixed], "inconclusive", ["InvalidPairsPresent", "WithinPairProviderDrift"]),
            ("across_pair_stratify", across, across_pairs, "pass", ["PrimaryTargetMet"]),
            ("across_pair_strict", replace(across, drift_policy="strict"),
             across_pairs, "inconclusive", ["IncomparableEnvironment"]),
            ("null_fingerprints", default, [null], "pass", ["PrimaryTargetMet"]),
        ]
        for name, policy, pairs, expected, reasons in scenarios:
            with self.subTest(name=name):
                res = verdict.compute_verdict(pairs=pairs, policy=policy)
                self.assertEqual(res["verdict"], expected)
                self.assertEqual(res["reasons"], reasons)
                if name == "rfc_v2_illustrative_pass":
                    self.assertEqual(res["aggregates"]["target"]["net_wins"], 2)
                    self.assertEqual(res["aggregates"]["regression"]["loss"], 0)
                    self.assertFalse(res["drift"]["common_backend_unproven"])
                    self.assertEqual(res["costs"]["total_cost_microusd"], 24_000)
                elif name == "unknown_cost_with_budget":
                    self.assertIsNone(res["costs"]["total_cost_microusd"])
                elif name == "within_pair_drift":
                    self.assertEqual(mixed["outcome"], "invalid")
                    self.assertTrue(mixed["within_pair_drift"])
                    self.assertEqual(res["drift"]["within_pair_drift_pairs"], 1)
                elif name == "across_pair_stratify":
                    self.assertTrue(res["drift"]["across_pair_drift"])
                    self.assertEqual(len(res["drift"]["strata"]), 2)
                elif name == "null_fingerprints":
                    self.assertEqual(null["outcome"], "win")
                    self.assertFalse(null["within_pair_drift"])
                    self.assertTrue(res["drift"]["common_backend_unproven"])
                    self.assertEqual(res["drift"]["fingerprint_missing_turns"], 2)

    def test_classify_pair_input_and_route_key_mismatch(self) -> None:
        bad_input = _make_pair(0, "ctx-01", "target", "pass", "pass", base_kw={"input_digest": "1" * 64}, cand_kw={"input_digest": "2" * 64})
        self.assertEqual(bad_input["outcome"], "invalid")
        self.assertIn("InputEquivalenceFailed", bad_input["invalid_reasons"])

        bad_rk = _make_pair(0, "ctx-01", "target", "pass", "pass", base_kw={"route_key": "a" * 64}, cand_kw={"route_key": "b" * 64})
        self.assertEqual(bad_rk["outcome"], "invalid")
        self.assertIn("RouteKeyMismatch", bad_rk["invalid_reasons"])


class ImmutableReceiptTests(unittest.TestCase):
    def test_0600_immutable_receipt_and_no_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "nested" / "sub" / "receipt.json"
            written = verdict.write_immutable_receipt(dest, {"schema": 1, "experiment_id": "exp-1", "verdict": "pass"})
            self.assertEqual(written, dest)
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(dest.parent.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(dest.parent.parent.stat().st_mode), 0o700)
            original_bytes = dest.read_bytes()

            with self.assertRaises(FileExistsError) as ctx:
                verdict.write_immutable_receipt(dest, {"verdict": "fail"})
            self.assertIsInstance(ctx.exception, schema.ReceiptExistsError)
            self.assertEqual(dest.read_bytes(), original_bytes)


class SchemaAndSafetyTests(unittest.TestCase):
    def test_overlay_validation_profile_hash_and_prompt_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            base = {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []}
            ov_a = _write_json(root / "a.json", {**base, "rules": [{"id": "r1", "text": "Keep build requirements.", "evidence_refs": ["fb-1"]}]})
            ov_b = _write_json(root / "b.json", {**base, "rules": [{"id": "r1", "text": "Keep build requirements.", "evidence_refs": ["fb-99", "ctx-02"]}]})
            ov_empty = _write_json(root / "empty.json", base)
            sa, sb, se = schema.load_overlay(ov_a), schema.load_overlay(ov_b), schema.load_overlay(ov_empty)
            self.assertEqual(sa.profile_hash, sb.profile_hash)
            self.assertNotEqual(sa.raw_sha256, sb.raw_sha256)
            self.assertEqual(se.prompt_bytes, 0)
            self.assertEqual(sa.prompt_bytes, len("\nAdditional instructions:\n- Keep build requirements.\n".encode()))
            self.assertGreater(sa.prompt_bytes, se.prompt_bytes)

            with self.assertRaises(schema.SchemaError) as e_ver:
                schema.check_overlay_compatibility(sa, expected_base_prompt_version=2)
            self.assertEqual(e_ver.exception.code, "IncompatibleOverlayVersion")
            with self.assertRaises(schema.SchemaError) as e_role:
                schema.check_overlay_compatibility(sa, expected_role="advisor")
            self.assertEqual(e_role.exception.code, "OverlayRoleMismatch")

            dup_key = root / "dup_key.json"
            dup_key.write_text('{"version":1,"version":1,"base_prompt_version":1,"role":"agent","rules":[]}', encoding="utf-8")
            schema_cases = [
                ("core_mode", _write_json(root / "bad_core.json", {**base, "core_mode": "replace"}), None),
                ("dup_key", dup_key, "DuplicateKey"),
                ("dup_rule", _write_json(root / "dup_rule.json", {**base, "rules": [{"id": "x", "text": "one"}, {"id": "x", "text": "two"}]}), "DuplicateOverlayRuleId"),
                ("oversize", _write_json(root / "big.json", {**base, "rules": [{"id": "big", "text": "x" * 8200}]}), None),
            ]
            for label, path, code in schema_cases:
                with self.subTest(schema_reject=label), self.assertRaises(schema.SchemaError) as ctx:
                    schema.load_overlay(path)
                if code is not None:
                    self.assertEqual(ctx.exception.code, code)

            leaf_sym = root / "leaf_sym.json"
            os.symlink(ov_a, leaf_sym)
            outside, proj, link_proj = root / "outside", root / "proj", root / "link_proj"
            outside.mkdir()
            proj.mkdir()
            secret_ov = _write_json(outside / "c.json", base)
            ok_in_proj = _write_json(proj / "ok.json", base)
            os.symlink(outside, proj / "escape")
            os.symlink(proj, link_proj)
            fifo = root / "pipe.json"
            os.mkfifo(fifo)

            for label, arg, bdir in [
                ("leaf_symlink", leaf_sym, None),
                ("rel_escape", "escape/c.json", proj),
                ("dotdot_escape", "../outside/c.json", proj),
                ("abs_escape", proj / "escape" / "c.json", proj),
                ("logical_base_escape", link_proj / "escape" / "c.json", link_proj),
                ("logical_path_escape", link_proj / "escape" / "c.json", proj),
                ("fifo_nonblocking", fifo, None),
            ]:
                with self.subTest(safety_reject=label), self.assertRaises(schema.SafetyError):
                    schema.load_overlay(arg, base_dir=bdir)

            # Legitimate internal file under symlinked logical base_dir and external absolute files succeed.
            self.assertEqual(schema.load_overlay(link_proj / "ok.json", base_dir=link_proj).resolved_path, ok_in_proj)
            self.assertEqual(schema.load_overlay(secret_ov, base_dir=proj).role, "agent")
            self.assertEqual(schema.load_overlay(secret_ov, base_dir=link_proj).role, "agent")

            # Plan loaded via symlinked logical dir must also reject logical-path escaping overlay.
            plan_escape = _write_json(proj / "plan_esc.json", {
                "experiment_id": "exp-esc", "target": "p1/r1/agent", "base_rev": 1, "baseline": "base",
                "candidate": {"label": "cand", "overlay": str(link_proj / "escape" / "c.json")},
                "suite": "s1", "model": "provider/model", "effort": "high", "mode": "headless",
                "primary": "task_pass", "target_cases": ["c1"], "regression_cases": [],
                "pairs_per_case": 1, "order": "alternate", "min_target_net_wins": 1, "max_regression_losses": 0,
                "max_turns_per_arm": 4, "timeout_per_arm": "1m", "max_total_cost_usd": "1.00",
            })
            with self.assertRaises(schema.SafetyError):
                schema.load_plan(link_proj / plan_escape.name)

    def test_case_schema_and_escaping_symlink_rejections(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            outside = root / "outside.txt"
            outside.write_text("secret\n", encoding="utf-8")
            cases = root / "cases"

            cdir = _build_valid_case(cases, "ctx-01", with_seed=True)
            spec = schema.load_case(cdir)
            self.assertEqual(spec.id, "ctx-01")
            self.assertEqual(str(spec.seed_session_rel_in_initial_state), "session")
            self.assertEqual(spec.checks[0].runner_kind, "python")
            self.assertIsNone(spec.checks[0].broken_reason)

            bad_id = _build_valid_case(cases, "case-dir", case_overrides={"id": "other-id"})
            with self.assertRaises(schema.SchemaError):
                schema.load_case(bad_id)

            bad_dotdot = _build_valid_case(cases, "case-dd", case_overrides={"task": "../outside.txt"})
            with self.assertRaises(schema.SafetyError):
                schema.load_case(bad_dotdot)

            esc_init = _build_valid_case(cases, "case-esc-init")
            os.symlink(outside, esc_init / "initial-state" / "leak.txt")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_init)

            seed_link_case = _build_valid_case(cases, "case-seed-link", with_seed=True)
            os.symlink("session/meta.json", seed_link_case / "initial-state" / "leak_seed.json")
            with self.assertRaises(schema.SafetyError) as e_sl:
                schema.load_case(seed_link_case)
            self.assertEqual(e_sl.exception.code, "EscapingSymlink")

            esc_task = _build_valid_case(cases, "case-esc-task")
            (esc_task / "task.md").unlink()
            os.symlink(outside, esc_task / "task.md")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_task)

            esc_chk = _build_valid_case(cases, "case-esc-chk")
            (esc_chk / "checks" / "verify.py").unlink()
            os.symlink(outside, esc_chk / "checks" / "verify.py")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_chk)

            amb_chk = _build_valid_case(cases, "case-amb")
            (amb_chk / "checks" / "verify.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            self.assertEqual(schema.load_case(amb_chk).checks[0].broken_reason, "ambiguous")

            miss_chk = _build_valid_case(cases, "case-miss", case_overrides={"checks": ["nope"]})
            self.assertEqual(schema.load_case(miss_chk).checks[0].broken_reason, "missing")

            noexec = _build_valid_case(cases, "case-noexec", case_overrides={"checks": ["runme"]})
            (noexec / "checks" / "runme").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            os.chmod(noexec / "checks" / "runme", 0o600)
            self.assertEqual(schema.load_case(noexec).checks[0].broken_reason, "not_executable")

    def test_plan_schema_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            ov = _write_json(root / "cand.json", {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []})
            base_plan = {
                "version": 1, "experiment_id": "exp-7", "target": "p1/route1/agent", "base_rev": 4,
                "baseline": "base", "candidate": {"label": "cand", "overlay": ov.name}, "suite": "suite-3",
                "model": "provider/model", "effort": "high", "mode": "headless", "primary": "task_pass",
                "target_cases": ["ctx-01"], "regression_cases": ["keep-01"], "pairs_per_case": 2,
                "order": "alternate", "min_target_net_wins": 1, "max_regression_losses": 0,
                "max_turns_per_arm": 12, "timeout_per_arm": "3m", "max_total_cost_usd": "2.00",
            }
            plan = schema.load_plan(_write_json(root / "plan.json", base_plan))
            self.assertEqual((plan.role, plan.timeout_per_arm_s, plan.max_total_cost_microusd, plan.drift_policy),
                             ("agent", 180, 2_000_000, "stratify"))

            for label, overrides in [
                ("overlap", {"regression_cases": ["ctx-01"]}),
                ("role_mismatch", {"role": "advisor"}),
                ("bool_int", {"base_rev": True}),
                *[(f"cost_{c}", {"max_total_cost_usd": c}) for c in ("0", "0.00", "-1.00", "1.1234567", 2.0)],
            ]:
                with self.subTest(plan_reject=label), self.assertRaises(schema.SchemaError):
                    schema.load_plan(_write_json(root / "bad.json", dict(base_plan, **overrides)))


class SandboxAndSeedSanitizationTests(unittest.TestCase):
    def test_neutral_slot_input_digest_equivalence_and_isolation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            case = schema.load_case(_build_valid_case(root / "cases", "ctx-01", with_seed=True))

            cfg_dir = root / "user_cfg"
            cfg_dir.mkdir()
            (cfg_dir / "config.json").write_text('{"api_key_env":"CUSTOM_KEY"}', encoding="utf-8")
            (cfg_dir / "models.json").write_text('{"version":1,"models":{}}', encoding="utf-8")
            (cfg_dir / "credentials").write_text("top-secret-token", encoding="utf-8")

            slot = sandbox.NeutralSlot.under(root / "run")
            slot.reset()
            config = sandbox.freeze_config(cfg_dir, None)
            sandbox.stage_slot_config(slot, config)
            self.assertIn("CUSTOM_KEY", config.key_env_names)
            self.assertFalse((slot.xdg_config / "hanu" / "credentials").exists())
            self.assertTrue((slot.xdg_config / "hanu" / "config.json").is_file())
            self.assertEqual(stat.S_IMODE((slot.xdg_config / "hanu" / "config.json").stat().st_mode), 0o600)

            arm_env = sandbox.build_arm_env(
                slot,
                parent_env={
                    "PATH": "/usr/bin:/bin", "HANU_API_KEY": "k-123456", "CUSTOM_KEY": "c-999999",
                    "HANU_RUN_PURPOSE": "rsi", "HANU_MODEL": "hijack", "HANU_MAX_TURNS": "1",
                },
                extra_key_env_names=config.key_env_names,
            )
            self.assertEqual(arm_env["HANU_API_KEY"], "k-123456")
            self.assertEqual(arm_env["CUSTOM_KEY"], "c-999999")
            for k in ("HANU_RUN_PURPOSE", "HANU_MODEL", "HANU_MAX_TURNS"):
                self.assertNotIn(k, arm_env)

            sandbox.materialize_initial_state(case, slot)
            self.assertFalse((slot.worktree / "session").exists(), "seed_session subpath must be excluded from worktree")
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            digest_arm1 = sandbox.compute_input_digest(slot, case)

            ro = slot.worktree / "leftover.txt"
            ro.write_text("arm1 contamination", encoding="utf-8")
            os.chmod(ro, 0o400)

            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            self.assertFalse((slot.worktree / "leftover.txt").exists())
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            self.assertEqual(sandbox.compute_input_digest(slot, case), digest_arm1)

            (slot.worktree / "README.txt").write_text("tampered\n", encoding="utf-8")
            self.assertNotEqual(sandbox.compute_input_digest(slot, case), digest_arm1)

    def test_initial_state_symlink_canonicalization_and_excluded_seed_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            cdir = _build_valid_case(root / "cases", "sym-01", with_seed=True)
            init_dir = cdir / "initial-state"
            sub_dir = init_dir / "sub"
            sub_dir.mkdir()
            os.symlink("../../initial-state/README.txt", sub_dir / "bounce.txt")
            os.symlink(os.path.realpath(init_dir / "README.txt"), sub_dir / "abs_link.txt")

            case = schema.load_case(cdir)
            slot = sandbox.NeutralSlot.under(root / "run")
            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            sandbox.materialize_seed_session(case.seed_session_dir, slot)

            real_wt = Path(os.path.realpath(slot.worktree))
            for name in ("bounce.txt", "abs_link.txt"):
                mat = slot.worktree / "sub" / name
                self.assertTrue(os.path.islink(mat))
                self.assertEqual(os.readlink(mat), "../README.txt")
                self.assertTrue(schema.is_path_inside(real_wt, Path(os.path.realpath(mat))))
                self.assertEqual(mat.read_text(encoding="utf-8"), "hello world\n")

            digest_1 = sandbox.compute_input_digest(slot, case)
            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            self.assertEqual(sandbox.compute_input_digest(slot, case), digest_1)

            os.symlink("../../initial-state/session/meta.json", sub_dir / "sneaky_seed.json")
            slot.reset()
            with self.assertRaises(schema.SafetyError) as e_mat:
                sandbox.materialize_initial_state(case, slot)
            self.assertEqual(e_mat.exception.code, "EscapingSymlink")

    def test_seed_rewriting_hashes_and_sanitization_rejections(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            slot = sandbox.NeutralSlot.under(root / "run")
            slot.reset()

            snap_bytes = b'{"kind":"user","text":"keep build req"}\n{"kind":"assistant","text":"noted"}\n'
            seed_ok = _build_minimal_seed_session(root / "seed_ok", orig_cwd="/orig/project/root", snapshot_blob_bytes=snap_bytes)
            dest = sandbox.materialize_seed_session(seed_ok, slot)
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((dest / "meta.json").stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE((dest / "session.jsonl").stat().st_mode), 0o600)

            meta_after = json.loads((dest / "meta.json").read_text(encoding="utf-8"))
            self.assertEqual((meta_after["git_branch"], meta_after["git_worktree"], meta_after["git_common_dir"]), ("", "", ""))
            self.assertEqual(meta_after["cwd"], f"{slot.real_worktree()}/sub")

            lines_after = (dest / "session.jsonl").read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(lines_after), 3)
            for ln in lines_after:
                rec = json.loads(ln)
                canon = json.dumps(rec["nodes"], separators=(",", ":"), ensure_ascii=False).encode("utf-8")
                self.assertEqual(rec["hash"], hashlib.sha256(canon).hexdigest())
            self.assertEqual(json.loads(lines_after[0])["nodes"][0]["kind"]["session_init"]["initial_shell"]["cwd"], slot.real_worktree())
            te = json.loads(lines_after[1])["nodes"][2]["kind"]["tool_exec"]
            self.assertEqual((te["effective_cwd"], te["next_shell"]["cwd"]), (f"{slot.real_worktree()}/sub",) * 2)

            extra_blob = b"opaque reasoning payload"
            extra_hex = hashlib.sha256(extra_blob).hexdigest()
            rejections = [
                ("credentials", {}, lambda d: (d / "credentials").write_text("nope", encoding="utf-8"), (), "SeedCredentialsForbidden"),
                ("symlink", {}, lambda d: os.symlink("/etc/hosts", d / "evil"), (), "SeedEscapingSymlink"),
                ("intents", {"meta_overrides": {"intents": ["c1"]}}, None, (), "SeedUnsettledMeta"),
                ("pending_bg", {"meta_overrides": {"pending_bg": [{"slot": 0}]}}, None, (), "SeedUnsettledMeta"),
                ("opaque_blobs", {"opaque_blobs": [{"digest": [1] * 32}]}, None, (), "SeedOpaqueBlobsForbidden"),
                ("extra_blob", {}, lambda d: (d / "blobs" / extra_hex).write_bytes(extra_blob), (), "SeedOpaqueBlobsForbidden"),
                ("env_delta_leak", {"env_delta": [{"key": "HANU_API_KEY", "value": "sk-secret"}]}, None, (), "SeedPrivateEnvLeak"),
                ("private_env_kv", {"meta_overrides": {"private_env": ["SECRET_TOKEN=leaked"]}}, None, (), "SeedPrivateEnvLeak"),
                ("active_secret", {}, None, ("keep build req",), "SeedPrivateEnvLeak"),
            ]
            for label, build_kw, mutate, secrets, code in rejections:
                with self.subTest(seed_reject=label):
                    sdir = _build_minimal_seed_session(root / f"seed_{label}", **build_kw)
                    if mutate is not None:
                        mutate(sdir)
                    with self.assertRaises(schema.SeedSessionError) as ctx:
                        sandbox.materialize_seed_session(sdir, slot, active_secrets=secrets)
                    self.assertEqual(ctx.exception.code, code)


def _write_fake_hanu(path: Path, *, mode: str = "fix") -> Path:
    """Create a minimal stdlib fake `hanu` executable for pure offline runner/CLI unit tests."""
    script = f"#!{sys.executable} -IB\n" + textwrap.dedent(f"""\
        import hashlib, json, os, sys
        from pathlib import Path

        MODE = {mode!r}
        argv = sys.argv[1:]
        if argv == ["--version"]:
            print("hanu 0.1.0-fake")
            sys.exit(0)

        assert "FAKE_AMBIENT_LEAK" not in os.environ, "ambient env leaked into arm"

        if argv[:3] == ["session", "show", "seed"]:
            print(json.dumps({{"id": "seed", "role": "agent", "complete": MODE != "seed_incomplete"}}))
            sys.exit(0)

        if MODE == "require_manual":
            assert argv[argv.index("--rsi-mode") + 1] == "manual"

        sid, overlay, resumed, run_purpose, i = "eval-arm", None, False, "normal", 0
        while i < len(argv):
            a = argv[i]
            if a == "--session-id":
                sid = argv[i + 1]; i += 2
            elif a == "--prompt-overlay":
                overlay = argv[i + 1]; i += 2
            elif a == "--resume":
                resumed = True; i += 2
            elif a == "--run-purpose":
                run_purpose = argv[i + 1]; i += 2
            else:
                i += 1

        cwd = os.path.realpath(os.getcwd())
        pkey = hashlib.sha256(cwd.encode()).hexdigest()
        sdir = Path(os.environ["XDG_DATA_HOME"]) / "hanu" / "sessions" / pkey / sid
        (sdir / "working").mkdir(parents=True, exist_ok=True)
        (sdir / "blobs").mkdir(parents=True, exist_ok=True)

        start_head, lines = 0, []
        if resumed:
            seed_journal = Path(os.environ["XDG_DATA_HOME"]) / "hanu" / "sessions" / pkey / "seed" / "session.jsonl"
            lines.extend(ln for ln in seed_journal.read_text().splitlines() if ln.strip())
            start_head = json.loads((seed_journal.parent / "meta.json").read_text())["head"]

        if MODE == "observe_inputs":
            cfg = Path(os.environ["XDG_CONFIG_HOME"]) / "hanu"
            seen = {{"task": argv[argv.index("-p") + 1]}}
            for filename in ("config.json", "models.json"):
                seen[filename] = hashlib.sha256((cfg / filename).read_bytes()).hexdigest()
            if overlay is not None:
                seen["overlay"] = hashlib.sha256(Path(overlay).read_bytes()).hexdigest()
            Path("observed.json").write_text(json.dumps(seen))

        profile_hash = None
        if overlay is not None:
            assert Path(overlay).parent == Path(os.environ["TMPDIR"])
            assert Path(overlay).stat().st_mode & 0o777 == 0o600
            ov = json.loads(Path(overlay).read_text())
            canon = json.dumps([ov["version"], ov["base_prompt_version"], ov["role"], [[r["id"], r["text"]] for r in ov["rules"]]], separators=(",", ":"), ensure_ascii=False).encode()
            profile_hash = hashlib.sha256(canon).hexdigest()

        print(json.dumps({{"start": {{"schema": 2, "session_id": sid, "head": start_head, "cwd": cwd}}}}), flush=True)
        (Path(cwd) / "result.txt").write_text("FIXED\\n" if (MODE == "always_pass" or overlay is not None) else "BROKEN\\n", encoding="utf-8")
        (sdir / "working" / "context.jsonl").write_text('{{"kind":"user","text":"ok"}}\\n', encoding="utf-8")

        new_id = start_head + 1
        mt = {{
            "model": "mock/m1", "effort": "high", "assistant_text": "done",
            "route_key": "" if MODE == "no_route" else "e" * 64,
            "effective_prompt_hash": hashlib.sha256((cwd + (profile_hash or "")).encode()).hexdigest(),
            "run_purpose": run_purpose, "served_model": "mock-served", "system_fingerprint": "fp_fake",
        }}
        if profile_hash is not None:
            mt["profile_hash"] = profile_hash
        nodes = [{{"id": new_id, "parent_id": start_head, "kind": {{"model_turn": mt}}, "ts_ms": 2000}}]
        if MODE == "mixed_profile" and overlay is not None:
            new_id += 1
            nodes.append({{"id": new_id, "kind": {{"model_turn": dict(mt, profile_hash=None)}}}})
        rec_hash = hashlib.sha256(json.dumps(nodes, separators=(",", ":")).encode()).hexdigest()
        lines.append(json.dumps({{"hash": rec_hash, "nodes": nodes}}, separators=(",", ":")))
        journal = sdir / "session.jsonl"
        journal.write_text("\\n".join(lines) + "\\n", encoding="utf-8")
        (sdir / "meta.json").write_text(json.dumps({{"head": new_id, "record_tip": new_id, "unpublished": []}}), encoding="utf-8")

        if MODE in ("timeout", "turn_limit"):
            journal.unlink()
            print(json.dumps({{"result": {{
                "schema": 2, "turn": 1, "status": "cancelled", "stop_reason": MODE,
                "effects_unknown": False, "cost_own": 1000, "cost_children": 0, "cost_total": 1000,
                "input_tokens": 10, "output_tokens": 5, "cached_tokens": 0, "duration_ms": 100,
            }}}}), flush=True)
            sys.exit(124 if MODE == "timeout" else 3)
        if MODE == "seed_only":
            journal.write_bytes(seed_journal.read_bytes())

        print(json.dumps({{"result": {{
            "schema": 2, "turn": 1, "status": "done", "stop_reason": "done",
            "effects_unknown": False, "cost_own": 1000, "cost_children": 0, "cost_total": 1000,
            "input_tokens": 10, "output_tokens": 5, "cached_tokens": 0, "duration_ms": 50,
        }}}}), flush=True)
        sys.exit(0)
    """)
    path.write_text(script, encoding="utf-8")
    os.chmod(path, 0o755)
    return path


class RunnerAndCliTests(unittest.TestCase):
    def _setup_fixture(
        self,
        root: Path,
        *,
        mode: str = "fix",
        pairs_per_case: int = 2,
        max_cost: str | None = "2.00",
        check_code: str | None = None,
        include_regression: bool = True,
        primary: str = "task_pass",
        baseline_arm: object = "base",
        candidate_rules: list[dict] | None = None,
        min_target_net_wins: int | None = None,
    ) -> tuple[Path, Path, Path]:
        fake_hanu = _write_fake_hanu(root / "fake-hanu", mode=mode)
        cases_dir = root / "cases"
        target_chk = check_code or (
            "import os, pathlib, sys\n"
            "for k in ('HANU_EVAL_WORKDIR','HANU_EVAL_SESSION_DIR','HANU_EVAL_CONTEXT_FILE',"
            "'HANU_EVAL_JOURNAL_FILE','HANU_EVAL_EVENTS_FILE','HANU_EVAL_RESULT_FILE','HANU_EVAL_CASE_DIR'):\n"
            "    assert os.environ.get(k), k\n"
            "txt = (pathlib.Path(os.environ['HANU_EVAL_WORKDIR']) / 'result.txt').read_text().strip()\n"
            "sys.exit(0 if txt == 'FIXED' else 1)\n"
        )
        _build_valid_case(cases_dir, "ctx-01", with_seed=True, check_py_body=target_chk)
        reg_cases: list[str] = []
        if include_regression:
            keep_dir = _build_valid_case(cases_dir, "keep-01", case_overrides={"checks": ["verify_sh"]})
            (keep_dir / "checks" / "verify.py").unlink()
            (keep_dir / "checks" / "verify_sh.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            reg_cases = ["keep-01"]
        ov = _write_json(root / "cand.json", {
            "version": 1, "base_prompt_version": 1, "role": "agent",
            "rules": [{"id": "fix-1", "text": "Keep build requirements."}] if candidate_rules is None else candidate_rules,
        })
        plan_file = _write_json(root / "plan.json", {
            "version": 1, "experiment_id": "exp-unit-1", "target": "p1/route1/agent", "base_rev": 1,
            "baseline": baseline_arm, "candidate": {"label": "cand", "overlay": ov.name},
            "suite": "suite-unit", "model": "mock/m1", "effort": "high", "mode": "headless",
            "primary": primary, "target_cases": ["ctx-01"], "regression_cases": reg_cases,
            "pairs_per_case": pairs_per_case, "order": "alternate",
            "min_target_net_wins": pairs_per_case if min_target_net_wins is None else min_target_net_wins,
            "max_regression_losses": 0, "max_turns_per_arm": 5, "timeout_per_arm": "30s",
            "max_total_cost_usd": max_cost, "cases_dir": "cases",
        })
        return fake_hanu, plan_file, cases_dir

    def test_frozen_sources_and_receipt_digests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            checker = textwrap.dedent("""\
                from pathlib import Path
                case = Path(__file__).parents[1]
                root = case.parents[1]
                for path in (root / 'cfg/config.json', root / 'catalog.json', root / 'cand.json', case / 'task.md'):
                    path.write_text('changed')
                raise SystemExit(0 if Path('result.txt').read_text().strip() == 'FIXED' else 1)
            """)
            hanu, plan, cases = self._setup_fixture(
                root, mode="observe_inputs", pairs_per_case=1, include_regression=False, check_code=checker,
            )
            cfg = root / "cfg"
            config = _write_json(cfg / "config.json", {"extra_headers": {"Authorization": "test-secret"}})
            _write_json(cfg / "models.json", {"ignored": True})
            models = _write_json(root / "catalog.json", {"version": 1, "models": {}})
            overlay = schema.load_overlay(root / "cand.json")
            expected = {
                "config.json": hashlib.sha256(config.read_bytes()).hexdigest(),
                "models.json": hashlib.sha256(models.read_bytes()).hexdigest(),
                "task": (cases / "ctx-01/task.md").read_text(),
            }
            out = root / "receipt.json"
            receipt = runner.run_experiment(plan_path=plan, hanu_bin=hanu, out_path=out, config_dir=cfg,
                                            models_json=models, artifacts_dir=root / "artifacts")
            self.assertEqual(receipt["verdict"], "pass")
            self.assertEqual(config.read_text(), "changed")
            self.assertNotIn("test-secret", out.read_text())
            redacted = b'{"extra_headers":{"Authorization":"[REDACTED]"}}'
            self.assertEqual(receipt["environment"]["config_json_digest"], hashlib.sha256(redacted).hexdigest())
            self.assertEqual(receipt["environment"]["models_json_digest"], expected["models.json"])
            self.assertEqual(receipt["digests"]["candidate"], overlay.raw_sha256)
            self.assertEqual(receipt["digests"]["candidate_profile_hash"], overlay.profile_hash)
            for arm in ("baseline", "candidate"):
                art = Path(receipt["pairs"][0][arm]["artifact_dir"])
                seen = json.loads((art / "worktree/observed.json").read_bytes())
                self.assertEqual(seen, expected if arm == "baseline" else dict(expected, overlay=overlay.raw_sha256))
                self.assertFalse((art / "tmp").exists())

    def test_explicit_eval_overrides_disabled_rsi_for_both_arms(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            hanu, plan, _ = self._setup_fixture(root, mode="require_manual", pairs_per_case=1, include_regression=False)
            _write_json(root / "cfg/config.json", {"rsi": {"mode": "off"}})
            receipt = runner.run_experiment(plan_path=plan, hanu_bin=hanu, out_path=root / "r.json", config_dir=root / "cfg")
            self.assertEqual(len(receipt["pairs"]), 1)
            self.assertEqual(receipt["verdict"], "pass")

    def test_drift_stops_before_next_arm_and_keeps_cost(self) -> None:
        for target in ("fake-hanu", "cases/ctx-01/checks/verify.py", "cases/ctx-01/initial-state/README.txt"):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp).resolve()
                checker = f"from pathlib import Path\nPath({str(root / target)!r}).write_bytes(b'changed')\n"
                hanu, plan, _ = self._setup_fixture(root, pairs_per_case=1, include_regression=False, check_code=checker)
                original = hashlib.sha256(hanu.read_bytes()).hexdigest()
                receipt = runner.run_experiment(plan_path=plan, hanu_bin=hanu, out_path=root / "r.json")
                self.assertEqual(receipt["environment"]["hanu_binary_sha256"], original)
                self.assertEqual(receipt["verdict"], "inconclusive")
                self.assertIn("IncomparableEnvironment", receipt["reasons"])
                self.assertEqual(receipt["pairs"], [])
                self.assertEqual(receipt["incomplete_attempts"][0]["arm"]["arm"], "baseline")
                self.assertEqual(receipt["costs"]["known_cost_microusd"], 1000)

    def test_artifact_isolation_and_refusal_to_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            hanu, plan, cases_dir = self._setup_fixture(root, pairs_per_case=1, include_regression=False)
            cases_before = _tree_sha256(cases_dir)
            artifacts = root / "artifacts"
            args = dict(plan_path=plan, hanu_bin=hanu, artifacts_dir=artifacts)
            for exp in ("first", "second"):
                _write_json(plan, dict(json.loads(plan.read_bytes()), experiment_id=exp))
                rec = runner.run_experiment(**args, out_path=root / f"{exp}.json")
                dest = artifacts / exp / "ctx-01/pair-00-baseline"
                self.assertEqual(Path(rec["pairs"][0]["baseline"]["artifact_dir"]), dest)
                self.assertTrue((dest / "events.jsonl").is_file())
                self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o700)
                self.assertEqual(stat.S_IMODE((dest / "events.jsonl").stat().st_mode), 0o600)
                (dest / "sentinel").write_text(exp)
            self.assertEqual(_tree_sha256(cases_dir), cases_before, "cases dir must remain untouched")
            before = _tree_sha256(artifacts)
            with self.assertRaises(FileExistsError):
                runner.run_experiment(**args, out_path=root / "third.json")
            self.assertEqual(_tree_sha256(artifacts), before)
            self.assertFalse((root / "third.json").exists())

    def test_journal_evidence_and_limits(self) -> None:
        for mode in ("seed_only", "no_route", "mixed_profile", "timeout", "turn_limit"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp).resolve()
                hanu, plan, _ = self._setup_fixture(
                    root, mode=mode, pairs_per_case=1, include_regression=False, check_code="raise SystemExit(0)",
                )
                rec = runner.run_experiment(plan_path=plan, hanu_bin=hanu, out_path=root / "r.json")
                arm = rec["pairs"][0]["candidate"]
                self.assertEqual(arm["checks"][0]["status"], "pass")
                if mode in ("timeout", "turn_limit"):
                    self.assertEqual(arm["status"], "fail")
                    self.assertEqual(arm["failure_reasons"], [f"LimitViolation:{mode}"])
                    self.assertEqual(arm["invalid_reasons"], [])
                    self.assertEqual(rec["verdict"], "fail")
                    continue
                self.assertEqual(rec["verdict"], "inconclusive")
                self.assertEqual(arm["status"], "invalid")
                if mode == "mixed_profile":
                    self.assertIsNone(arm["profile_hash"])
                    self.assertIn("MixedProfileHash", arm["invalid_reasons"])
                    self.assertIn("ProfileHashMismatch", arm["invalid_reasons"])
                else:
                    self.assertEqual(arm["published_turns"], 1 if mode == "no_route" else 0)
                    self.assertIn("MissingJournalEvidence", arm["invalid_reasons"])

    def test_cli_exit_codes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            fake_hanu, plan_file, _ = self._setup_fixture(root, mode="fix", pairs_per_case=1, include_regression=False)
            out = root / "out" / "receipt.json"
            old_leak = os.environ.get("FAKE_AMBIENT_LEAK")
            os.environ["FAKE_AMBIENT_LEAK"] = "must-not-leak"
            try:
                self.assertEqual(cli.main(["--plan", str(plan_file), "--hanu", str(fake_hanu), "--out", str(out), "--strict-exit"]), 0)
            finally:
                if old_leak is None:
                    os.environ.pop("FAKE_AMBIENT_LEAK", None)
                else:
                    os.environ["FAKE_AMBIENT_LEAK"] = old_leak

            # Duplicate --out refuses overwrite (exit 1); invalid plan exits 2.
            self.assertEqual(cli.main(["--plan", str(plan_file), "--hanu", str(fake_hanu), "--out", str(out)]), 1)
            bad_plan = _write_json(root / "bad_plan.json", {"bad": True})
            self.assertEqual(cli.main(["--plan", str(bad_plan), "--hanu", str(fake_hanu), "--out", str(root / "r2.json")]), 2)

            # --strict-exit returns 1 on fail and 3 on inconclusive.
            fail_hanu = _write_fake_hanu(root / "fail-hanu", mode="timeout")
            self.assertEqual(cli.main(["--plan", str(plan_file), "--hanu", str(fail_hanu), "--out", str(root / "r_fail.json"), "--strict-exit"]), 1)
            inc_hanu = _write_fake_hanu(root / "inc-hanu", mode="no_route")
            self.assertEqual(cli.main(["--plan", str(plan_file), "--hanu", str(inc_hanu), "--out", str(root / "r_inc.json"), "--strict-exit"]), 3)

    def test_broken_checker_seed_invalid_and_prune(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            clean_env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "FAKE_AMBIENT_LEAK": "nope"}

            # 1. Broken checker exit 2 -> inconclusive (InvalidPairsPresent).
            r1 = root / "s1"
            r1.mkdir()
            fh, pf, _ = self._setup_fixture(r1, mode="fix", pairs_per_case=1, include_regression=False, check_code="import sys\nsys.exit(2)\n")
            rec = runner.run_experiment(plan_path=pf, hanu_bin=fh, out_path=r1 / "rec.json", parent_env=clean_env)
            self.assertEqual((rec["verdict"], rec["reasons"]), ("inconclusive", ["InvalidPairsPresent"]))

            # 2. Seed verification failure (`complete == false`) -> SeedSessionInvalid -> inconclusive.
            r2 = root / "s2"
            r2.mkdir()
            fh2, pf2, _ = self._setup_fixture(r2, mode="seed_incomplete", pairs_per_case=1, include_regression=False)
            rec2 = runner.run_experiment(plan_path=pf2, hanu_bin=fh2, out_path=r2 / "rec.json", parent_env=clean_env)
            self.assertEqual((rec2["verdict"], rec2["reasons"]), ("inconclusive", ["InvalidPairsPresent"]))
            self.assertTrue(any(r.startswith("SeedSessionInvalid") for r in rec2["pairs"][0]["baseline"]["invalid_reasons"]))

            # 3. prune_prompt_bytes end-to-end: fewer prompt bytes + no net loss -> pass.
            r3 = root / "s3"
            r3.mkdir()
            base_ov = _write_json(r3 / "base_ov.json", {
                "version": 1, "base_prompt_version": 1, "role": "agent",
                "rules": [
                    {"id": "r1", "text": "Keep active build requirements."},
                    {"id": "r2", "text": "Redundant verbose extra rule that can be pruned safely."},
                ],
            })
            fh3, pf3, _ = self._setup_fixture(
                r3, mode="always_pass", pairs_per_case=1, include_regression=False,
                primary="prune_prompt_bytes", baseline_arm={"label": "heavy", "overlay": base_ov.name},
                candidate_rules=[{"id": "r1", "text": "Keep active build requirements."}], min_target_net_wins=0,
            )
            rec3 = runner.run_experiment(plan_path=pf3, hanu_bin=fh3, out_path=r3 / "rec.json", parent_env=clean_env)
            self.assertEqual((rec3["verdict"], rec3["reasons"]), ("pass", ["PrimaryTargetMet", "PromptBytesReduced"]))
            self.assertLess(rec3["costs"]["candidate_prompt_bytes"], rec3["costs"]["baseline_prompt_bytes"])

            # 4. Object check timeout -> BrokenChecker:timeout -> inconclusive.
            r4 = root / "s4"
            r4.mkdir()
            fh4, pf4, cases4 = self._setup_fixture(r4, mode="fix", pairs_per_case=1, include_regression=False)
            (cases4 / "ctx-01" / "checks" / "slow.py").write_text("import time\ntime.sleep(5)\n", encoding="utf-8")
            cj = cases4 / "ctx-01" / "case.json"
            _write_json(cj, dict(json.loads(cj.read_text(encoding="utf-8")), checks=[{"id": "slow", "path": "checks/slow.py", "timeout_s": 1}]))
            rec4 = runner.run_experiment(plan_path=pf4, hanu_bin=fh4, out_path=r4 / "rec.json", parent_env=clean_env)
            self.assertEqual((rec4["verdict"], rec4["reasons"]), ("inconclusive", ["InvalidPairsPresent"]))
            self.assertEqual(rec4["pairs"][0]["baseline"]["checks"][0]["reason"], "BrokenChecker:timeout")


if __name__ == "__main__":
    unittest.main()
