"""Pure Python 3 stdlib unit tests for Phase 3 paired A/B evaluator (tools/rsi_eval)."""

from __future__ import annotations

from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest

if not __debug__:
    raise SystemExit("eval_unit.py requires Python assertions")

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.rsi_eval import cli, runner, sandbox, schema, verdict  # noqa: E402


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
    bkw = dict(base_kw or {})
    ckw = dict(cand_kw or {})
    order = ["baseline", "candidate"] if idx % 2 == 0 else ["candidate", "baseline"]
    return verdict.classify_pair(
        pair_index=idx,
        case_pair_index=idx,
        case_id=case_id,
        role_set=role_set,
        order=order,
        baseline=_make_arm(arm="baseline", status=base_status, **bkw),
        candidate=_make_arm(arm="candidate", status=cand_status, **ckw),
    )


def _write_json(path: Path, obj: object) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    return path


def _journal_line(nodes: list[dict]) -> str:
    canon = json.dumps(nodes, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    digest = hashlib.sha256(canon).hexdigest()
    return json.dumps({"hash": digest, "nodes": nodes}, separators=(",", ":"), ensure_ascii=False)


def _build_minimal_seed_session(
    seed_dir: Path,
    *,
    orig_cwd: str = sandbox.CASE_WORKDIR_PLACEHOLDER,
    meta_overrides: dict | None = None,
    extra_nodes: list[list[dict]] | None = None,
    opaque_blobs: list[dict] | None = None,
    env_delta: list[dict] | None = None,
    snapshot_blob_bytes: bytes | None = None,
) -> tuple[Path, str]:
    seed_dir.mkdir(parents=True, exist_ok=True)
    (seed_dir / "blobs").mkdir(exist_ok=True)
    (seed_dir / "working").mkdir(exist_ok=True)

    zero_digest = {"digest": [0] * 32}
    nodes_0 = [
        {
            "id": 0,
            "parent_id": None,
            "kind": {
                "session_init": {
                    "initial_shell": {
                        "cwd": orig_cwd,
                        "env_delta": [] if env_delta is None else env_delta,
                    },
                    "base_env_hash": zero_digest,
                    "model": "gpt-5.4",
                    "prompt_hash": zero_digest,
                    "key_names": ["ARTIFICIAL_ANALYSIS_API_KEY", "HANU_API_KEY"],
                }
            },
            "ts_ms": 1000,
        }
    ]
    nodes_1 = [
        {
            "id": 1,
            "parent_id": 0,
            "kind": {"user_message": {"text": "keep build req", "source": "prompt"}},
            "ts_ms": 1001,
        },
        {
            "id": 2,
            "parent_id": 1,
            "kind": {
                "model_turn": {
                    "model": "gpt-5.4",
                    "effort": "high",
                    "assistant_text": "noted",
                    "reasoning_summary": "",
                    "tool_calls": [
                        {
                            "call_id": "c1",
                            "name": "bash",
                            "args": {"command": "pwd", "timeout_s": 30, "cwd": None},
                        }
                    ],
                    "opaque_blobs": [] if opaque_blobs is None else opaque_blobs,
                    "usage": {},
                    "status": "completed",
                    "run_purpose": "normal",
                }
            },
            "ts_ms": 1002,
        },
        {
            "id": 3,
            "parent_id": 2,
            "kind": {
                "tool_exec": {
                    "call_id": "c1",
                    "command": "pwd",
                    "effective_cwd": f"{orig_cwd}/sub",
                    "exit_code": 0,
                    "timed_out": False,
                    "cancelled": False,
                    "head_tail_output": "ok\n",
                    "total_bytes": 3,
                    "spill_path": None,
                    "log_incomplete": False,
                    "duration_ms": 5,
                    "next_shell": {"cwd": f"{orig_cwd}/sub", "env_delta": []},
                }
            },
            "ts_ms": 1003,
        },
    ]

    batches = [nodes_0, nodes_1]
    head = 3
    if snapshot_blob_bytes is not None:
        blob_hex = hashlib.sha256(snapshot_blob_bytes).hexdigest()
        (seed_dir / "blobs" / blob_hex).write_bytes(snapshot_blob_bytes)
        snap_digest = {"digest": list(bytes.fromhex(blob_hex))}
        batches.append(
            [
                {
                    "id": 4,
                    "parent_id": 3,
                    "kind": {
                        "context_edit": {
                            "prev_hash": zero_digest,
                            "snapshot_blob": snap_digest,
                        }
                    },
                    "ts_ms": 1004,
                }
            ]
        )
        head = 4
    if extra_nodes:
        batches.extend(extra_nodes)

    lines = [_journal_line(batch) for batch in batches]
    (seed_dir / "session.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8")

    meta: dict = {
        "role": "agent",
        "env_hash_version": 2,
        "launch_hash": zero_digest,
        "private_env": [],
        "environment_notice": False,
        "git_branch": "feat/old",
        "git_worktree": "/old/repo",
        "git_common_dir": "/old/repo/.git",
        "fork": None,
        "head": head,
        "branch": "main",
        "branches": [{"name": "main", "head": head}],
        "epoch": 2,
        "context_hash": zero_digest,
        "intents": [],
        "retired_call_ids": [],
        "pending_bg": [],
        "auto_used": 0,
        "intent_details": [],
        "record_tip": head,
        "unpublished": [],
        "status": "idle",
        "turn_count": 1,
        "usage": {},
        "context_edits": 1 if snapshot_blob_bytes is not None else 0,
        "cwd": f"{orig_cwd}/sub",
    }
    if meta_overrides:
        meta.update(meta_overrides)
    (seed_dir / "meta.json").write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
    return seed_dir, lines[0]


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
        bad_input = _make_pair(
            0,
            "ctx-01",
            "target",
            "pass",
            "pass",
            base_kw={"input_digest": "1" * 64},
            cand_kw={"input_digest": "2" * 64},
        )
        self.assertEqual(bad_input["outcome"], "invalid")
        self.assertIn("InputEquivalenceFailed", bad_input["invalid_reasons"])

        bad_rk = _make_pair(
            0,
            "ctx-01",
            "target",
            "pass",
            "pass",
            base_kw={"route_key": "a" * 64},
            cand_kw={"route_key": "b" * 64},
        )
        self.assertEqual(bad_rk["outcome"], "invalid")
        self.assertIn("RouteKeyMismatch", bad_rk["invalid_reasons"])


class ImmutableReceiptTests(unittest.TestCase):
    def test_0600_immutable_receipt_and_no_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "nested" / "sub" / "receipt.json"
            payload = {"schema": 1, "experiment_id": "exp-1", "verdict": "pass"}
            written = verdict.write_immutable_receipt(dest, payload)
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
            ov_a = _write_json(
                root / "a.json",
                {
                    "version": 1,
                    "base_prompt_version": 1,
                    "role": "agent",
                    "rules": [
                        {
                            "id": "r1",
                            "text": "Keep build requirements.",
                            "evidence_refs": ["fb-1"],
                        }
                    ],
                },
            )
            ov_b = _write_json(
                root / "b.json",
                {
                    "version": 1,
                    "base_prompt_version": 1,
                    "role": "agent",
                    "rules": [
                        {
                            "id": "r1",
                            "text": "Keep build requirements.",
                            "evidence_refs": ["fb-99", "ctx-02"],
                        }
                    ],
                },
            )
            ov_empty = _write_json(
                root / "empty.json",
                {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []},
            )
            sa = schema.load_overlay(ov_a)
            sb = schema.load_overlay(ov_b)
            se = schema.load_overlay(ov_empty)
            self.assertEqual(sa.profile_hash, sb.profile_hash)
            self.assertNotEqual(sa.raw_sha256, sb.raw_sha256)
            self.assertEqual(se.prompt_bytes, 0)
            self.assertEqual(sa.prompt_bytes, len("\nAdditional instructions:\n- Keep build requirements.\n".encode()))
            self.assertGreater(sa.prompt_bytes, se.prompt_bytes)

            # Compatibility checks.
            with self.assertRaises(schema.SchemaError) as e_ver:
                schema.check_overlay_compatibility(sa, expected_base_prompt_version=2)
            self.assertEqual(e_ver.exception.code, "IncompatibleOverlayVersion")
            with self.assertRaises(schema.SchemaError) as e_role:
                schema.check_overlay_compatibility(sa, expected_role="advisor")
            self.assertEqual(e_role.exception.code, "OverlayRoleMismatch")

            # Reject unknown key (core_mode), duplicate key, duplicate rule id, oversize, symlink, FIFO.
            bad_core = _write_json(
                root / "bad_core.json",
                {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": [], "core_mode": "replace"},
            )
            with self.assertRaises(schema.SchemaError):
                schema.load_overlay(bad_core)

            dup_key = root / "dup_key.json"
            dup_key.write_text('{"version":1,"version":1,"base_prompt_version":1,"role":"agent","rules":[]}', encoding="utf-8")
            with self.assertRaises(schema.SchemaError) as e_dup:
                schema.load_overlay(dup_key)
            self.assertEqual(e_dup.exception.code, "DuplicateKey")

            dup_rule = _write_json(
                root / "dup_rule.json",
                {
                    "version": 1,
                    "base_prompt_version": 1,
                    "role": "agent",
                    "rules": [{"id": "x", "text": "one"}, {"id": "x", "text": "two"}],
                },
            )
            with self.assertRaises(schema.SchemaError) as e_dr:
                schema.load_overlay(dup_rule)
            self.assertEqual(e_dr.exception.code, "DuplicateOverlayRuleId")

            oversize = _write_json(
                root / "big.json",
                {
                    "version": 1,
                    "base_prompt_version": 1,
                    "role": "agent",
                    "rules": [{"id": "big", "text": "x" * 8200}],
                },
            )
            with self.assertRaises(schema.SchemaError):
                schema.load_overlay(oversize)

            # Leaf symlink rejected.
            leaf_sym = root / "leaf_sym.json"
            os.symlink(ov_a, leaf_sym)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay(leaf_sym)

            # Relative intermediate symlink escaping base_dir rejected.
            outside = root / "outside"
            outside.mkdir()
            secret_ov = _write_json(outside / "c.json", {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []})
            proj = root / "proj"
            proj.mkdir()
            ok_in_proj = _write_json(proj / "ok.json", {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []})
            os.symlink(outside, proj / "escape")
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay("escape/c.json", base_dir=proj)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay("../outside/c.json", base_dir=proj)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay(proj / "escape" / "c.json", base_dir=proj)

            # Absolute path under a symlinked logical base_dir traversing an escaping symlink must be rejected.
            link_proj = root / "link_proj"
            os.symlink(proj, link_proj)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay(link_proj / "escape" / "c.json", base_dir=link_proj)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay(link_proj / "escape" / "c.json", base_dir=proj)
            # Legitimate internal file under symlinked logical base_dir is accepted.
            ok_loaded = schema.load_overlay(link_proj / "ok.json", base_dir=link_proj)
            self.assertEqual(ok_loaded.resolved_path, ok_in_proj)

            # Plan loaded via symlinked logical dir must also reject logical-path escaping overlay.
            plan_escape = _write_json(
                proj / "plan_esc.json",
                {
                    "experiment_id": "exp-esc",
                    "target": "p1/r1/agent",
                    "base_rev": 1,
                    "baseline": "base",
                    "candidate": {"label": "cand", "overlay": str(link_proj / "escape" / "c.json")},
                    "suite": "s1",
                    "model": "provider/model",
                    "effort": "high",
                    "mode": "headless",
                    "primary": "task_pass",
                    "target_cases": ["c1"],
                    "regression_cases": [],
                    "pairs_per_case": 1,
                    "order": "alternate",
                    "min_target_net_wins": 1,
                    "max_regression_losses": 0,
                    "max_turns_per_arm": 4,
                    "timeout_per_arm": "1m",
                    "max_total_cost_usd": "1.00",
                },
            )
            with self.assertRaises(schema.SafetyError):
                schema.load_plan(link_proj / plan_escape.name)

            # External absolute regular file outside both canonical and logical base_dir is permitted.
            ext = schema.load_overlay(secret_ov, base_dir=proj)
            self.assertEqual(ext.role, "agent")
            ext_via_link_base = schema.load_overlay(secret_ov, base_dir=link_proj)
            self.assertEqual(ext_via_link_base.role, "agent")

            # FIFO rejected nonblocking (does not hang).
            fifo = root / "pipe.json"
            os.mkfifo(fifo)
            with self.assertRaises(schema.SafetyError):
                schema.load_overlay(fifo)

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

            # Mismatched id vs directory name rejected.
            bad_id = _build_valid_case(cases, "case-dir", case_overrides={"id": "other-id"})
            with self.assertRaises(schema.SchemaError):
                schema.load_case(bad_id)

            # `..` in task rejected.
            bad_dotdot = _build_valid_case(cases, "case-dd", case_overrides={"task": "../outside.txt"})
            with self.assertRaises(schema.SafetyError):
                schema.load_case(bad_dotdot)

            # Escaping symlink inside initial_state rejected.
            esc_init = _build_valid_case(cases, "case-esc-init")
            os.symlink(outside, esc_init / "initial-state" / "leak.txt")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_init)

            # Symlink inside initial_state targeting excluded nested seed_session rejected.
            seed_link_case = _build_valid_case(cases, "case-seed-link", with_seed=True)
            os.symlink("session/meta.json", seed_link_case / "initial-state" / "leak_seed.json")
            with self.assertRaises(schema.SafetyError) as e_sl:
                schema.load_case(seed_link_case)
            self.assertEqual(e_sl.exception.code, "EscapingSymlink")

            # Escaping symlink in task.md rejected.
            esc_task = _build_valid_case(cases, "case-esc-task")
            (esc_task / "task.md").unlink()
            os.symlink(outside, esc_task / "task.md")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_task)

            # Escaping symlink in checks/ rejected.
            esc_chk = _build_valid_case(cases, "case-esc-chk")
            (esc_chk / "checks" / "verify.py").unlink()
            os.symlink(outside, esc_chk / "checks" / "verify.py")
            with self.assertRaises(schema.SafetyError):
                schema.load_case(esc_chk)

            # Ambiguous check (both .py and .sh) marked broken cleanly.
            amb_chk = _build_valid_case(cases, "case-amb")
            (amb_chk / "checks" / "verify.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            amb_spec = schema.load_case(amb_chk)
            self.assertEqual(amb_spec.checks[0].broken_reason, "ambiguous")

            # Missing check marked broken cleanly.
            miss_chk = _build_valid_case(cases, "case-miss", case_overrides={"checks": ["nope"]})
            miss_spec = schema.load_case(miss_chk)
            self.assertEqual(miss_spec.checks[0].broken_reason, "missing")

            # Non-executable bare check marked broken cleanly.
            noexec = _build_valid_case(cases, "case-noexec", case_overrides={"checks": ["runme"]})
            (noexec / "checks" / "runme").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            os.chmod(noexec / "checks" / "runme", 0o600)
            noexec_spec = schema.load_case(noexec)
            self.assertEqual(noexec_spec.checks[0].broken_reason, "not_executable")

    def test_plan_schema_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            ov = _write_json(root / "cand.json", {"version": 1, "base_prompt_version": 1, "role": "agent", "rules": []})
            base_plan = {
                "version": 1,
                "experiment_id": "exp-7",
                "target": "p1/route1/agent",
                "base_rev": 4,
                "baseline": "base",
                "candidate": {"label": "cand", "overlay": ov.name},
                "suite": "suite-3",
                "model": "provider/model",
                "effort": "high",
                "mode": "headless",
                "primary": "task_pass",
                "target_cases": ["ctx-01"],
                "regression_cases": ["keep-01"],
                "pairs_per_case": 2,
                "order": "alternate",
                "min_target_net_wins": 1,
                "max_regression_losses": 0,
                "max_turns_per_arm": 12,
                "timeout_per_arm": "3m",
                "max_total_cost_usd": "2.00",
            }
            pfile = _write_json(root / "plan.json", base_plan)
            plan = schema.load_plan(pfile)
            self.assertEqual(plan.role, "agent")
            self.assertEqual(plan.timeout_per_arm_s, 180)
            self.assertEqual(plan.max_total_cost_microusd, 2_000_000)
            self.assertEqual(plan.drift_policy, "stratify")

            # Overlapping target_cases & regression_cases rejected.
            bad_overlap = dict(base_plan, regression_cases=["ctx-01"])
            with self.assertRaises(schema.SchemaError):
                schema.load_plan(_write_json(root / "p_ov.json", bad_overlap))

            # Role mismatch with target suffix rejected.
            bad_role = dict(base_plan, role="advisor")
            with self.assertRaises(schema.SchemaError):
                schema.load_plan(_write_json(root / "p_role.json", bad_role))

            # Invalid decimal cost (>6 frac digits, zero, float) rejected.
            for bad_cost in ("0", "0.00", "-1.00", "1.1234567", 2.0):
                bad_p = dict(base_plan, max_total_cost_usd=bad_cost)
                with self.assertRaises(schema.SchemaError):
                    schema.load_plan(_write_json(root / "p_cost.json", bad_p))

            # Boolean rejected as native int.
            bad_bool = dict(base_plan, base_rev=True)
            with self.assertRaises(schema.SchemaError):
                schema.load_plan(_write_json(root / "p_bool.json", bad_bool))


class SandboxAndSeedSanitizationTests(unittest.TestCase):
    def test_neutral_slot_input_digest_equivalence_and_isolation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            cases = root / "cases"
            cdir = _build_valid_case(cases, "ctx-01", with_seed=True)
            case = schema.load_case(cdir)

            # Stage config dir containing credentials — verify credentials is NEVER copied.
            cfg_dir = root / "user_cfg"
            cfg_dir.mkdir()
            (cfg_dir / "config.json").write_text('{"api_key_env":"CUSTOM_KEY"}', encoding="utf-8")
            (cfg_dir / "models.json").write_text('{"version":1,"models":{}}', encoding="utf-8")
            (cfg_dir / "credentials").write_text("top-secret-token", encoding="utf-8")

            slot = sandbox.NeutralSlot.under(root / "run")
            slot.reset()
            config = sandbox.freeze_config(cfg_dir, None)
            sandbox.stage_slot_config(slot, config)
            key_names = config.key_env_names
            self.assertIn("CUSTOM_KEY", key_names)
            self.assertFalse((slot.xdg_config / "hanu" / "credentials").exists())
            self.assertTrue((slot.xdg_config / "hanu" / "config.json").is_file())
            self.assertEqual(stat.S_IMODE((slot.xdg_config / "hanu" / "config.json").stat().st_mode), 0o600)

            # Verify ambient HANU_* overrides are stripped while API key vars are forwarded.
            arm_env = sandbox.build_arm_env(
                slot,
                parent_env={
                    "PATH": "/usr/bin:/bin",
                    "HANU_API_KEY": "k-123456",
                    "CUSTOM_KEY": "c-999999",
                    "HANU_RUN_PURPOSE": "rsi",
                    "HANU_MODEL": "hijack",
                    "HANU_MAX_TURNS": "1",
                },
                extra_key_env_names=key_names,
            )
            self.assertEqual(arm_env["HANU_API_KEY"], "k-123456")
            self.assertEqual(arm_env["CUSTOM_KEY"], "c-999999")
            self.assertNotIn("HANU_RUN_PURPOSE", arm_env)
            self.assertNotIn("HANU_MODEL", arm_env)
            self.assertNotIn("HANU_MAX_TURNS", arm_env)

            # Arm 1 materialization + digest.
            sandbox.materialize_initial_state(case, slot)
            self.assertFalse((slot.worktree / "session").exists(), "seed_session subpath must be excluded from worktree")
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            digest_arm1 = sandbox.compute_input_digest(slot, case)

            # Dirty worktree with read-only file, then reset & materialize Arm 2 -> identical digest!
            ro = slot.worktree / "leftover.txt"
            ro.write_text("arm1 contamination", encoding="utf-8")
            os.chmod(ro, 0o400)

            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            self.assertFalse((slot.worktree / "leftover.txt").exists())
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            digest_arm2 = sandbox.compute_input_digest(slot, case)
            self.assertEqual(digest_arm1, digest_arm2)

            # Mutating one byte in worktree changes input_digest.
            (slot.worktree / "README.txt").write_text("tampered\n", encoding="utf-8")
            self.assertNotEqual(sandbox.compute_input_digest(slot, case), digest_arm1)

    def test_initial_state_symlink_canonicalization_and_excluded_seed_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            cases = root / "cases"
            cdir = _build_valid_case(cases, "sym-01", with_seed=True)
            init_dir = cdir / "initial-state"
            sub_dir = init_dir / "sub"
            sub_dir.mkdir()
            # Relative symlink that bounces above initial-state/ and back in.
            os.symlink("../../initial-state/README.txt", sub_dir / "bounce.txt")
            # Internal absolute symlink pointing to README.txt inside initial-state/.
            os.symlink(os.path.realpath(init_dir / "README.txt"), sub_dir / "abs_link.txt")

            case = schema.load_case(cdir)
            slot = sandbox.NeutralSlot.under(root / "run")
            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            sandbox.materialize_seed_session(case.seed_session_dir, slot)

            mat_bounce = slot.worktree / "sub" / "bounce.txt"
            mat_abs = slot.worktree / "sub" / "abs_link.txt"
            self.assertTrue(os.path.islink(mat_bounce))
            self.assertTrue(os.path.islink(mat_abs))
            self.assertEqual(os.readlink(mat_bounce), "../README.txt")
            self.assertEqual(os.readlink(mat_abs), "../README.txt")
            real_wt = Path(os.path.realpath(slot.worktree))
            self.assertTrue(schema.is_path_inside(real_wt, Path(os.path.realpath(mat_bounce))))
            self.assertTrue(schema.is_path_inside(real_wt, Path(os.path.realpath(mat_abs))))
            self.assertEqual(mat_bounce.read_text(encoding="utf-8"), "hello world\n")
            self.assertEqual(mat_abs.read_text(encoding="utf-8"), "hello world\n")

            digest_1 = sandbox.compute_input_digest(slot, case)
            slot.reset()
            sandbox.materialize_initial_state(case, slot)
            sandbox.materialize_seed_session(case.seed_session_dir, slot)
            self.assertEqual(sandbox.compute_input_digest(slot, case), digest_1)

            # Adding a symlink targeting the excluded nested seed_session after load_case
            # must also be caught directly by materialize_initial_state.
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

            # Valid seed with context_edit snapshot blob + placeholder cwd -> rewrites cwd, hashes, clears git_*.
            snap_bytes = b'{"kind":"user","text":"keep build req"}\n{"kind":"assistant","text":"noted"}\n'
            seed_ok, _ = _build_minimal_seed_session(
                root / "seed_ok",
                orig_cwd="/orig/project/root",
                snapshot_blob_bytes=snap_bytes,
            )
            dest = sandbox.materialize_seed_session(seed_ok, slot)
            self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((dest / "meta.json").stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE((dest / "session.jsonl").stat().st_mode), 0o600)

            meta_after = json.loads((dest / "meta.json").read_text(encoding="utf-8"))
            self.assertEqual(meta_after["git_branch"], "")
            self.assertEqual(meta_after["git_worktree"], "")
            self.assertEqual(meta_after["git_common_dir"], "")
            self.assertEqual(meta_after["cwd"], f"{slot.real_worktree()}/sub")

            lines_after = (dest / "session.jsonl").read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(lines_after), 3)
            for ln in lines_after:
                rec = json.loads(ln)
                canon = json.dumps(rec["nodes"], separators=(",", ":"), ensure_ascii=False).encode("utf-8")
                self.assertEqual(rec["hash"], hashlib.sha256(canon).hexdigest())
            init_cwd = json.loads(lines_after[0])["nodes"][0]["kind"]["session_init"]["initial_shell"]["cwd"]
            self.assertEqual(init_cwd, slot.real_worktree())
            te = json.loads(lines_after[1])["nodes"][2]["kind"]["tool_exec"]
            self.assertEqual(te["effective_cwd"], f"{slot.real_worktree()}/sub")
            self.assertEqual(te["next_shell"]["cwd"], f"{slot.real_worktree()}/sub")

            # Reject credentials in seed_session.
            seed_cred, _ = _build_minimal_seed_session(root / "seed_cred")
            (seed_cred / "credentials").write_text("nope", encoding="utf-8")
            with self.assertRaises(schema.SeedSessionError) as e_cred:
                sandbox.materialize_seed_session(seed_cred, slot)
            self.assertEqual(e_cred.exception.code, "SeedCredentialsForbidden")

            # Reject symlink inside seed_session.
            seed_sym, _ = _build_minimal_seed_session(root / "seed_sym")
            os.symlink("/etc/hosts", seed_sym / "evil")
            with self.assertRaises(schema.SeedSessionError) as e_sym:
                sandbox.materialize_seed_session(seed_sym, slot)
            self.assertEqual(e_sym.exception.code, "SeedEscapingSymlink")

            # Reject non-empty intents and pending_bg.
            seed_int, _ = _build_minimal_seed_session(root / "seed_int", meta_overrides={"intents": ["c1"]})
            with self.assertRaises(schema.SeedSessionError) as e_int:
                sandbox.materialize_seed_session(seed_int, slot)
            self.assertEqual(e_int.exception.code, "SeedUnsettledMeta")

            seed_bg, _ = _build_minimal_seed_session(root / "seed_bg", meta_overrides={"pending_bg": [{"slot": 0}]})
            with self.assertRaises(schema.SeedSessionError) as e_bg:
                sandbox.materialize_seed_session(seed_bg, slot)
            self.assertEqual(e_bg.exception.code, "SeedUnsettledMeta")

            # Reject non-empty model_turn.opaque_blobs.
            seed_op, _ = _build_minimal_seed_session(
                root / "seed_op",
                opaque_blobs=[{"digest": [1] * 32}],
            )
            with self.assertRaises(schema.SeedSessionError) as e_op:
                sandbox.materialize_seed_session(seed_op, slot)
            self.assertEqual(e_op.exception.code, "SeedOpaqueBlobsForbidden")

            # Reject unpermitted extra blob file in blobs/.
            seed_extra_blob, _ = _build_minimal_seed_session(root / "seed_extra_blob")
            extra_bytes = b"opaque reasoning payload"
            extra_hex = hashlib.sha256(extra_bytes).hexdigest()
            (seed_extra_blob / "blobs" / extra_hex).write_bytes(extra_bytes)
            with self.assertRaises(schema.SeedSessionError) as e_eb:
                sandbox.materialize_seed_session(seed_extra_blob, slot)
            self.assertEqual(e_eb.exception.code, "SeedOpaqueBlobsForbidden")

            # Reject private_env secret leak in env_delta.
            seed_leak1, _ = _build_minimal_seed_session(
                root / "seed_leak1",
                env_delta=[{"key": "HANU_API_KEY", "value": "sk-secret"}],
            )
            with self.assertRaises(schema.SeedSessionError) as e_l1:
                sandbox.materialize_seed_session(seed_leak1, slot)
            self.assertEqual(e_l1.exception.code, "SeedPrivateEnvLeak")

            # Reject private_env secret leak as KEY=VAL in meta.private_env.
            seed_leak2, _ = _build_minimal_seed_session(
                root / "seed_leak2",
                meta_overrides={"private_env": ["SECRET_TOKEN=leaked"]},
            )
            with self.assertRaises(schema.SeedSessionError) as e_l2:
                sandbox.materialize_seed_session(seed_leak2, slot)
            self.assertEqual(e_l2.exception.code, "SeedPrivateEnvLeak")

            # Reject active runtime secret value present in seed session text.
            seed_leak3, _ = _build_minimal_seed_session(root / "seed_leak3")
            with self.assertRaises(schema.SeedSessionError) as e_l3:
                sandbox.materialize_seed_session(seed_leak3, slot, active_secrets=("keep build req",))
            self.assertEqual(e_l3.exception.code, "SeedPrivateEnvLeak")


def _write_fake_hanu(path: Path, *, mode: str = "fix") -> Path:
    """Create a minimal stdlib fake `hanu` executable for pure offline runner/CLI unit tests."""
    script = (
        f"#!{sys.executable} -IB\n"
        + textwrap.dedent(
            f"""\
        import hashlib, json, os, sys
        from pathlib import Path

        MODE = {mode!r}
        argv = sys.argv[1:]
        if argv == ["--version"]:
            print("hanu 0.1.0-fake")
            sys.exit(0)

        # Ensure ambient non-credential env never leaks into arm process.
        assert "FAKE_AMBIENT_LEAK" not in os.environ, "ambient env leaked into arm"

        if argv[:3] == ["session", "show", "seed"]:
            complete = MODE != "seed_incomplete"
            print(json.dumps({{"id": "seed", "role": "agent", "complete": complete}}))
            sys.exit(0)

        if MODE == "require_manual":
            assert argv[argv.index("--rsi-mode") + 1] == "manual"

        # Parse flags passed by runner.
        sid = "eval-arm"
        overlay = None
        resumed = False
        run_purpose = "normal"
        i = 0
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

        if MODE == "incompatible_overlay" and overlay is not None:
            print(json.dumps({{"start_error": {{"schema": 2, "code": "IncompatibleOverlayVersion", "message": "bad ver"}}}}))
            sys.exit(1)
        if MODE == "cost_unenforceable":
            print(json.dumps({{"start_error": {{"schema": 2, "code": "CostUnenforceable", "message": "set price"}}}}))
            sys.exit(2)

        cwd = os.path.realpath(os.getcwd())
        pkey = hashlib.sha256(cwd.encode()).hexdigest()
        sdir = Path(os.environ["XDG_DATA_HOME"]) / "hanu" / "sessions" / pkey / sid
        (sdir / "working").mkdir(parents=True, exist_ok=True)
        (sdir / "blobs").mkdir(parents=True, exist_ok=True)

        start_head = 0
        lines = []
        if resumed:
            seed_journal = Path(os.environ["XDG_DATA_HOME"]) / "hanu" / "sessions" / pkey / "seed" / "session.jsonl"
            seed_lines = [ln for ln in seed_journal.read_text().splitlines() if ln.strip()]
            lines.extend(seed_lines)
            seed_meta = json.loads((seed_journal.parent / "meta.json").read_text())
            start_head = seed_meta["head"]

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

        # Write workspace marker: candidate writes FIXED when overlay present (or in always_pass mode).
        if MODE == "always_pass" or overlay is not None:
            (Path(cwd) / "result.txt").write_text("FIXED\\n", encoding="utf-8")
        else:
            (Path(cwd) / "result.txt").write_text("BROKEN\\n", encoding="utf-8")
        (sdir / "working" / "context.jsonl").write_text('{{"kind":"user","text":"ok"}}\\n', encoding="utf-8")

        new_id = start_head + 1
        fp = "fp_fake"
        if MODE == "within_pair_drift":
            fp = "fp_cand" if overlay is not None else "fp_base"
        elif MODE == "null_fp":
            fp = None

        mt = {{
            "model": "mock/m1",
            "effort": "high",
            "assistant_text": "done",
            "route_key": "e" * 64,
            "effective_prompt_hash": hashlib.sha256((cwd + (profile_hash or "")).encode()).hexdigest(),
            "run_purpose": run_purpose,
            "served_model": "mock-served",
            "system_fingerprint": fp,
        }}
        if profile_hash is not None:
            mt["profile_hash"] = profile_hash
        if MODE == "no_route":
            mt["route_key"] = ""
        nodes = [{{"id": new_id, "parent_id": start_head, "kind": {{"model_turn": mt}}, "ts_ms": 2000}}]
        if MODE == "mixed_profile" and overlay is not None:
            new_id += 1
            nodes.append({{"id": new_id, "kind": {{"model_turn": dict(mt, profile_hash=None)}}}})
        rec_hash = hashlib.sha256(json.dumps(nodes, separators=(",", ":")).encode()).hexdigest()
        lines.append(json.dumps({{"hash": rec_hash, "nodes": nodes}}, separators=(",", ":")))
        (sdir / "session.jsonl").write_text("\\n".join(lines) + "\\n", encoding="utf-8")
        (sdir / "meta.json").write_text(json.dumps({{"head": new_id, "record_tip": new_id, "unpublished": []}}), encoding="utf-8")

        journal = sdir / "session.jsonl"
        if MODE in ("missing_journal", "timeout", "turn_limit", "cost_limit"):
            journal.unlink()
        elif MODE == "empty_journal":
            journal.write_bytes(b"")
        elif MODE == "seed_only":
            journal.write_bytes(seed_journal.read_bytes())

        if MODE in ("timeout", "turn_limit", "cost_limit"):
            print(json.dumps({{
                "result": {{
                    "schema": 2, "turn": 1, "status": "cancelled", "stop_reason": MODE,
                    "effects_unknown": False, "cost_own": 1000, "cost_children": 0, "cost_total": 1000,
                    "input_tokens": 10, "output_tokens": 5, "cached_tokens": 0, "duration_ms": 100,
                }}
            }}), flush=True)
            sys.exit(124 if MODE == "timeout" else 3)

        cost = 600000 if MODE == "expensive" else 1000
        print(json.dumps({{
            "result": {{
                "schema": 2, "turn": 1, "status": "done", "stop_reason": "done",
                "effects_unknown": False, "cost_own": cost, "cost_children": 0, "cost_total": cost,
                "input_tokens": 10, "output_tokens": 5, "cached_tokens": 0, "duration_ms": 50,
            }}
        }}), flush=True)
        sys.exit(0)
        """
        )
    )
    path.write_text(script, encoding="utf-8")
    os.chmod(path, 0o755)
    return path


def _tree_sha256(root: Path) -> str:
    h = hashlib.sha256()
    for cur_str, dirs, files in os.walk(root, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        cur = Path(cur_str)
        h.update(cur.relative_to(root).as_posix().encode())
        for name in files:
            fp = cur / name
            h.update(fp.relative_to(root).as_posix().encode())
            h.update(fp.read_bytes())
    return h.hexdigest()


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
            keep_dir = _build_valid_case(
                cases_dir,
                "keep-01",
                with_seed=False,
                case_overrides={"checks": ["verify_sh"]},
            )
            (keep_dir / "checks" / "verify.py").unlink()
            (keep_dir / "checks" / "verify_sh.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            reg_cases = ["keep-01"]
        ov = _write_json(
            root / "cand.json",
            {
                "version": 1,
                "base_prompt_version": 1,
                "role": "agent",
                "rules": (
                    [{"id": "fix-1", "text": "Keep build requirements."}]
                    if candidate_rules is None
                    else candidate_rules
                ),
            },
        )
        plan_file = _write_json(
            root / "plan.json",
            {
                "version": 1,
                "experiment_id": "exp-unit-1",
                "target": "p1/route1/agent",
                "base_rev": 1,
                "baseline": baseline_arm,
                "candidate": {"label": "cand", "overlay": ov.name},
                "suite": "suite-unit",
                "model": "mock/m1",
                "effort": "high",
                "mode": "headless",
                "primary": primary,
                "target_cases": ["ctx-01"],
                "regression_cases": reg_cases,
                "pairs_per_case": pairs_per_case,
                "order": "alternate",
                "min_target_net_wins": pairs_per_case if min_target_net_wins is None else min_target_net_wins,
                "max_regression_losses": 0,
                "max_turns_per_arm": 5,
                "timeout_per_arm": "30s",
                "max_total_cost_usd": max_cost,
                "cases_dir": "cases",
            },
        )
        return fake_hanu, plan_file, cases_dir

    def test_frozen_sources_and_receipt_digests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            # Change all prompt/config sources after the baseline. No subsequent arm
            # should use these replacements or derive a receipt from them.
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
            hanu, plan, _ = self._setup_fixture(root, pairs_per_case=1, include_regression=False)
            artifacts = root / "artifacts"
            args = dict(plan_path=plan, hanu_bin=hanu, artifacts_dir=artifacts)
            for exp in ("first", "second"):
                _write_json(plan, dict(json.loads(plan.read_bytes()), experiment_id=exp))
                rec = runner.run_experiment(**args, out_path=root / f"{exp}.json")
                dest = artifacts / exp / "ctx-01/pair-00-baseline"
                self.assertEqual(Path(rec["pairs"][0]["baseline"]["artifact_dir"]), dest)
                (dest / "sentinel").write_text(exp)
            before = _tree_sha256(artifacts)
            with self.assertRaises(FileExistsError):
                runner.run_experiment(**args, out_path=root / "third.json")
            self.assertEqual(_tree_sha256(artifacts), before)
            self.assertFalse((root / "third.json").exists())

    def test_journal_evidence_and_limits(self) -> None:
        modes = ("missing_journal", "empty_journal", "seed_only", "no_route", "mixed_profile",
                 "timeout", "turn_limit", "cost_limit")
        for mode in modes:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp).resolve()
                hanu, plan, _ = self._setup_fixture(
                    root, mode=mode, pairs_per_case=1, include_regression=False, check_code="raise SystemExit(0)",
                )
                rec = runner.run_experiment(plan_path=plan, hanu_bin=hanu, out_path=root / "r.json")
                arm = rec["pairs"][0]["candidate"]
                self.assertEqual(arm["checks"][0]["status"], "pass")
                if mode in ("timeout", "turn_limit", "cost_limit"):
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

    def test_paired_pass_alternation_artifacts_and_cli_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            fake_hanu, plan_file, cases_dir = self._setup_fixture(root, mode="fix", pairs_per_case=2)
            cases_hash_before = _tree_sha256(cases_dir)
            out = root / "out" / "receipt.json"
            artifacts = root / "artifacts"

            old_leak = os.environ.get("FAKE_AMBIENT_LEAK")
            os.environ["FAKE_AMBIENT_LEAK"] = "must-not-leak"
            try:
                rc = cli.main(
                    [
                        "--plan", str(plan_file),
                        "--hanu", str(fake_hanu),
                        "--out", str(out),
                        "--artifacts-dir", str(artifacts),
                        "--strict-exit",
                    ]
                )
            finally:
                if old_leak is None:
                    os.environ.pop("FAKE_AMBIENT_LEAK", None)
                else:
                    os.environ["FAKE_AMBIENT_LEAK"] = old_leak

            self.assertEqual(rc, 0)
            self.assertEqual(_tree_sha256(cases_dir), cases_hash_before, "cases dir must remain untouched")
            self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
            receipt = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(receipt["verdict"], "pass")
            self.assertEqual(receipt["aggregates"]["target"]["net_wins"], 2)
            self.assertEqual(receipt["aggregates"]["regression"]["loss"], 0)
            self.assertEqual([p["order"] for p in receipt["pairs"]], [
                ["baseline", "candidate"],
                ["candidate", "baseline"],
                ["baseline", "candidate"],
                ["candidate", "baseline"],
            ])
            # Verify archived artifacts exist with 0700/0600 permissions.
            art0 = Path(receipt["pairs"][0]["baseline"]["artifact_dir"])
            self.assertTrue((art0 / "events.jsonl").is_file())
            self.assertEqual(stat.S_IMODE(art0.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((art0 / "events.jsonl").stat().st_mode), 0o600)

            # Re-running with same --out collides with exit 1 (immutable receipt).
            rc_dup = cli.main(["--plan", str(plan_file), "--hanu", str(fake_hanu), "--out", str(out)])
            self.assertEqual(rc_dup, 1)

            # Invalid plan exits 2.
            bad_plan = root / "bad_plan.json"
            bad_plan.write_text('{"bad": true}', encoding="utf-8")
            rc_bad = cli.main(["--plan", str(bad_plan), "--hanu", str(fake_hanu), "--out", str(root / "r2.json")])
            self.assertEqual(rc_bad, 2)

            # --strict-exit returns 1 on fail and 3 on inconclusive.
            fail_hanu = _write_fake_hanu(root / "fail-hanu", mode="timeout")
            rc_fail = cli.main(
                ["--plan", str(plan_file), "--hanu", str(fail_hanu), "--out", str(root / "r_fail.json"), "--strict-exit"]
            )
            self.assertEqual(rc_fail, 1)
            inc_hanu = _write_fake_hanu(root / "inc-hanu", mode="within_pair_drift")
            rc_inc = cli.main(
                ["--plan", str(plan_file), "--hanu", str(inc_hanu), "--out", str(root / "r_inc.json"), "--strict-exit"]
            )
            self.assertEqual(rc_inc, 3)

    def test_broken_checker_timeout_budget_prune_and_start_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            clean_env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "FAKE_AMBIENT_LEAK": "nope"}

            # 1. Broken checker exit 2 -> inconclusive (InvalidPairsPresent).
            r1 = root / "s1"
            r1.mkdir()
            fh, pf, _ = self._setup_fixture(
                r1, mode="fix", pairs_per_case=1, include_regression=False, check_code="import sys\nsys.exit(2)\n"
            )
            rec = runner.run_experiment(plan_path=pf, hanu_bin=fh, out_path=r1 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec["verdict"], "inconclusive")
            self.assertEqual(rec["reasons"], ["InvalidPairsPresent"])

            # 2. Timeout: checks still run on intact workspace, arm counts as fail (never pass).
            r2 = root / "s2"
            r2.mkdir()
            fh2, pf2, _ = self._setup_fixture(
                r2,
                mode="timeout",
                pairs_per_case=1,
                include_regression=False,
                check_code="import pathlib, os, sys\n(pathlib.Path(os.environ['HANU_EVAL_WORKDIR'])/'checked').write_text('1')\nsys.exit(0)\n",
            )
            rec2 = runner.run_experiment(plan_path=pf2, hanu_bin=fh2, out_path=r2 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec2["verdict"], "fail")
            arm_b = rec2["pairs"][0]["baseline"]
            self.assertEqual(arm_b["status"], "fail")
            self.assertEqual(arm_b["checks"][0]["status"], "pass")

            # 3. Budget exhausted mid-run -> stops early -> MissingPlannedPairs.
            r3 = root / "s3"
            r3.mkdir()
            fh3, pf3, _ = self._setup_fixture(r3, mode="expensive", pairs_per_case=2, max_cost="1.00", include_regression=False)
            rec3 = runner.run_experiment(plan_path=pf3, hanu_bin=fh3, out_path=r3 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec3["verdict"], "inconclusive")
            self.assertEqual(rec3["reasons"], ["MissingPlannedPairs"])
            self.assertLess(rec3["aggregates"]["completed_pairs"], rec3["aggregates"]["planned_pairs"])

            # 4. IncompatibleOverlayVersion start_error -> InvalidPairsPresent only (no spurious budget error).
            r4 = root / "s4"
            r4.mkdir()
            fh4, pf4, _ = self._setup_fixture(r4, mode="incompatible_overlay", pairs_per_case=1, max_cost="2.00", include_regression=False)
            rec4 = runner.run_experiment(plan_path=pf4, hanu_bin=fh4, out_path=r4 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec4["verdict"], "inconclusive")
            self.assertEqual(rec4["reasons"], ["InvalidPairsPresent"])

            # 5. CostUnenforceable start_error -> UnverifiableMonetaryBudget present.
            r5 = root / "s5"
            r5.mkdir()
            fh5, pf5, _ = self._setup_fixture(r5, mode="cost_unenforceable", pairs_per_case=1, max_cost="2.00", include_regression=False)
            rec5 = runner.run_experiment(plan_path=pf5, hanu_bin=fh5, out_path=r5 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec5["verdict"], "inconclusive")
            self.assertIn("UnverifiableMonetaryBudget", rec5["reasons"])

            # 6. Seed verification failure (`complete == false`) -> SeedSessionInvalid -> inconclusive.
            r6 = root / "s6"
            r6.mkdir()
            fh6, pf6, _ = self._setup_fixture(r6, mode="seed_incomplete", pairs_per_case=1, include_regression=False)
            rec6 = runner.run_experiment(plan_path=pf6, hanu_bin=fh6, out_path=r6 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec6["verdict"], "inconclusive")
            self.assertEqual(rec6["reasons"], ["InvalidPairsPresent"])
            self.assertTrue(
                any(r.startswith("SeedSessionInvalid") for r in rec6["pairs"][0]["baseline"]["invalid_reasons"])
            )

            # 7. Within-pair drift via runner -> inconclusive WithinPairProviderDrift.
            r7 = root / "s7"
            r7.mkdir()
            fh7, pf7, _ = self._setup_fixture(r7, mode="within_pair_drift", pairs_per_case=1, include_regression=False)
            rec7 = runner.run_experiment(plan_path=pf7, hanu_bin=fh7, out_path=r7 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec7["verdict"], "inconclusive")
            self.assertIn("WithinPairProviderDrift", rec7["reasons"])

            # 8. Null fingerprints via runner -> pass + common_backend_unproven=True.
            r8 = root / "s8"
            r8.mkdir()
            fh8, pf8, _ = self._setup_fixture(r8, mode="null_fp", pairs_per_case=1, include_regression=False)
            rec8 = runner.run_experiment(plan_path=pf8, hanu_bin=fh8, out_path=r8 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec8["verdict"], "pass")
            self.assertTrue(rec8["drift"]["common_backend_unproven"])
            self.assertEqual(rec8["drift"]["fingerprint_missing_turns"], 2)

            # 9. prune_prompt_bytes end-to-end: fewer prompt bytes + no net loss -> pass.
            r9 = root / "s9"
            r9.mkdir()
            base_ov = _write_json(
                r9 / "base_ov.json",
                {
                    "version": 1,
                    "base_prompt_version": 1,
                    "role": "agent",
                    "rules": [
                        {"id": "r1", "text": "Keep active build requirements."},
                        {"id": "r2", "text": "Redundant verbose extra rule that can be pruned safely."},
                    ],
                },
            )
            fh9, pf9, _ = self._setup_fixture(
                r9,
                mode="always_pass",
                pairs_per_case=1,
                include_regression=False,
                primary="prune_prompt_bytes",
                baseline_arm={"label": "heavy", "overlay": base_ov.name},
                candidate_rules=[{"id": "r1", "text": "Keep active build requirements."}],
                min_target_net_wins=0,
            )
            rec9 = runner.run_experiment(plan_path=pf9, hanu_bin=fh9, out_path=r9 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec9["verdict"], "pass")
            self.assertEqual(rec9["reasons"], ["PrimaryTargetMet", "PromptBytesReduced"])
            self.assertLess(rec9["costs"]["candidate_prompt_bytes"], rec9["costs"]["baseline_prompt_bytes"])

            # 10. Object check timeout -> BrokenChecker:timeout -> inconclusive.
            r10 = root / "s10"
            r10.mkdir()
            fh10, pf10, cases10 = self._setup_fixture(r10, mode="fix", pairs_per_case=1, include_regression=False)
            slow_chk = cases10 / "ctx-01" / "checks" / "slow.py"
            slow_chk.write_text("import time\ntime.sleep(5)\n", encoding="utf-8")
            cj = cases10 / "ctx-01" / "case.json"
            cdata = json.loads(cj.read_text(encoding="utf-8"))
            cdata["checks"] = [{"id": "slow", "path": "checks/slow.py", "timeout_s": 1}]
            cj.write_text(json.dumps(cdata, indent=2) + "\n", encoding="utf-8")
            rec10 = runner.run_experiment(plan_path=pf10, hanu_bin=fh10, out_path=r10 / "rec.json", parent_env=clean_env)
            self.assertEqual(rec10["verdict"], "inconclusive")
            self.assertEqual(rec10["reasons"], ["InvalidPairsPresent"])
            self.assertEqual(rec10["pairs"][0]["baseline"]["checks"][0]["reason"], "BrokenChecker:timeout")

    def test_wrapper_executable_help(self) -> None:
        wrapper = REPO_ROOT / "tools" / "hanu-eval"
        proc = subprocess.run(
            [str(wrapper), "--help"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("usage: hanu-eval", proc.stdout)


if __name__ == "__main__":
    unittest.main()
