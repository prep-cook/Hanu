"""Verdict precedence (RFC v2 Section 5.3 / Blueprint #65 Section 3.4) and immutable 0600 receipts."""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import json
import os
from pathlib import Path
import secrets
from typing import Any, Sequence

from ._fs import mkdir_0700
from .schema import PlanSpec, ReceiptExistsError

RECEIPT_SCHEMA_VERSION = 1


def _stratum(baseline: dict[str, Any], candidate: dict[str, Any], field: str) -> tuple[str | None, bool]:
    observations = {v for arm in (baseline, candidate) for v in arm.get(field) or () if isinstance(v, str) and v}
    if len(observations) > 1:
        return "<mixed>", True
    return next(iter(observations), None), False


def classify_pair(
    *,
    pair_index: int,
    case_pair_index: int,
    case_id: str,
    role_set: str,
    order: list[str],
    baseline: dict[str, Any],
    candidate: dict[str, Any],
) -> dict[str, Any]:
    """Classify one completed A/B pair into win | loss | both_pass | both_fail | invalid."""
    invalid_reasons: list[str] = []

    if baseline.get("status") == "invalid":
        for reason in baseline.get("invalid_reasons") or ["BaselineInvalid"]:
            invalid_reasons.append(f"Baseline:{reason}")
    if candidate.get("status") == "invalid":
        for reason in candidate.get("invalid_reasons") or ["CandidateInvalid"]:
            invalid_reasons.append(f"Candidate:{reason}")

    base_digest = baseline.get("input_digest")
    cand_digest = candidate.get("input_digest")
    if not base_digest or not cand_digest or base_digest != cand_digest:
        invalid_reasons.append("InputEquivalenceFailed")

    base_rk = baseline.get("route_key")
    cand_rk = candidate.get("route_key")
    if base_rk is not None and cand_rk is not None and base_rk != cand_rk:
        invalid_reasons.append("RouteKeyMismatch")

    stratum_model, model_drift = _stratum(baseline, candidate, "served_models")
    stratum_fp, fp_drift = _stratum(baseline, candidate, "system_fingerprints")
    within_pair_drift = model_drift or fp_drift
    if within_pair_drift:
        invalid_reasons.append("WithinPairProviderDrift")

    if invalid_reasons:
        outcome = "invalid"
    else:
        base_pass = baseline.get("status") == "pass"
        cand_pass = candidate.get("status") == "pass"
        if cand_pass and not base_pass:
            outcome = "win"
        elif base_pass and not cand_pass:
            outcome = "loss"
        elif base_pass and cand_pass:
            outcome = "both_pass"
        else:
            outcome = "both_fail"

    return {
        "pair_index": pair_index,
        "case_pair_index": case_pair_index,
        "case_id": case_id,
        "role_set": role_set,
        "order": list(order),
        "outcome": outcome,
        "within_pair_drift": within_pair_drift,
        "invalid_reasons": invalid_reasons,
        "stratum": {
            "served_model": stratum_model,
            "system_fingerprint": stratum_fp,
        },
        "baseline": baseline,
        "candidate": candidate,
    }


def _empty_counts(planned_pairs: int = 0) -> dict[str, int]:
    return {
        "planned_pairs": planned_pairs,
        "completed_pairs": 0,
        "win": 0,
        "loss": 0,
        "both_pass": 0,
        "both_fail": 0,
        "invalid": 0,
        "net_wins": 0,
    }


def _add_outcome(bucket: dict[str, int], outcome: str) -> None:
    bucket["completed_pairs"] += 1
    if outcome in ("win", "loss", "both_pass", "both_fail", "invalid"):
        bucket[outcome] += 1
    bucket["net_wins"] = bucket["win"] - bucket["loss"]


@dataclass(frozen=True)
class VerdictPolicy:
    """Only predeclared thresholds, populations and prompt sizes; no paths or raw inputs."""

    target_cases: tuple[str, ...]
    regression_cases: tuple[str, ...]
    pairs_per_case: int
    primary: str
    min_target_net_wins: int
    max_regression_losses: int
    max_total_cost_usd: str | None
    max_total_cost_microusd: int | None
    drift_policy: str = "stratify"
    baseline_prompt_bytes: int | None = None
    candidate_prompt_bytes: int | None = None
    baseline_rule_text_bytes: int | None = None
    candidate_rule_text_bytes: int | None = None

    @classmethod
    def from_plan(cls, plan: PlanSpec) -> VerdictPolicy:
        base, cand = plan.baseline.overlay_spec, plan.candidate.overlay_spec
        return cls(
            target_cases=plan.target_cases,
            regression_cases=plan.regression_cases,
            pairs_per_case=plan.pairs_per_case,
            primary=plan.primary,
            min_target_net_wins=plan.min_target_net_wins,
            max_regression_losses=plan.max_regression_losses,
            max_total_cost_usd=plan.max_total_cost_usd,
            max_total_cost_microusd=plan.max_total_cost_microusd,
            drift_policy=plan.drift_policy,
            baseline_prompt_bytes=base.prompt_bytes if base else 0,
            candidate_prompt_bytes=cand.prompt_bytes if cand else 0,
            baseline_rule_text_bytes=base.rule_text_bytes if base else 0,
            candidate_rule_text_bytes=cand.rule_text_bytes if cand else 0,
        )


def compute_verdict(
    *,
    policy: VerdictPolicy,
    pairs: Sequence[dict[str, Any]],
    incomplete_attempts: Sequence[dict[str, Any]] = (),
    environment_comparable: bool = True,
) -> dict[str, Any]:
    """Compute aggregates, costs, drift strata, verdict, and reasons with exact RFC v2 §5.3 precedence."""
    target_planned = len(policy.target_cases) * policy.pairs_per_case
    reg_planned = len(policy.regression_cases) * policy.pairs_per_case
    planned_pairs = target_planned + reg_planned

    target_agg = _empty_counts(target_planned)
    target_by_case = {cid: _empty_counts(policy.pairs_per_case) for cid in policy.target_cases}
    reg_agg = _empty_counts(reg_planned)
    reg_by_case = {cid: _empty_counts(policy.pairs_per_case) for cid in policy.regression_cases}

    served_model_counts: Counter[str] = Counter()
    system_fp_counts: Counter[str] = Counter()
    observed_turns = 0
    fingerprint_missing_turns = 0
    served_model_missing_turns = 0
    within_pair_drift_pairs = 0
    invalid_pairs = 0

    non_drift_pair_fps: set[str] = set()
    non_drift_pair_models: set[str] = set()
    strata_map: dict[tuple[str | None, str | None], dict[str, Any]] = {}

    # Incomplete attempts count towards the global budget, not pair/arm comparisons.
    unknown_cost_arms = known_cost_microusd = 0
    ledger_truncated = False
    for attempt in incomplete_attempts:
        arm = attempt["arm"]
        ledger_truncated |= bool(arm.get("ledger_truncated"))
        if arm.get("cost_unknown") or arm.get("cost_total_microusd") is None:
            unknown_cost_arms += 1
        else:
            known_cost_microusd += int(arm["cost_total_microusd"])

    base_cost_sum = 0
    base_cost_unknown = False
    cand_cost_sum = 0
    cand_cost_unknown = False
    total_input_tokens = 0
    total_cached_tokens = 0
    total_output_tokens = 0
    total_duration_ms = 0

    for pair in pairs:
        role_set = pair["role_set"]
        case_id = pair["case_id"]
        outcome = pair["outcome"]

        if outcome == "invalid":
            invalid_pairs += 1
        if pair.get("within_pair_drift"):
            within_pair_drift_pairs += 1

        agg, by_case = (target_agg, target_by_case) if role_set == "target" else (reg_agg, reg_by_case)
        _add_outcome(agg, outcome)
        if case_id not in by_case:
            by_case[case_id] = _empty_counts(policy.pairs_per_case)
        _add_outcome(by_case[case_id], outcome)

        st = pair.get("stratum") or {}
        skey = (st.get("served_model"), st.get("system_fingerprint"))
        if skey not in strata_map:
            strata_map[skey] = {
                "served_model": skey[0],
                "system_fingerprint": skey[1],
                "target": _empty_counts(0),
                "regression": _empty_counts(0),
            }
        _add_outcome(strata_map[skey]["target" if role_set == "target" else "regression"], outcome)

        if not pair.get("within_pair_drift"):
            if isinstance(skey[0], str) and skey[0] != "<mixed>":
                non_drift_pair_models.add(skey[0])
            if isinstance(skey[1], str) and skey[1] != "<mixed>":
                non_drift_pair_fps.add(skey[1])

        for arm_key in ("baseline", "candidate"):
            arm = pair[arm_key]
            arm_turns = arm.get("published_turns", 0)
            fps = list(arm.get("system_fingerprints") or [])
            models = list(arm.get("served_models") or [])
            turn_count = max(arm_turns, len(fps), len(models))
            observed_turns += turn_count

            for fp in fps:
                if fp is None or fp == "":
                    fingerprint_missing_turns += 1
                else:
                    system_fp_counts[fp] += 1
            if turn_count > len(fps):
                fingerprint_missing_turns += turn_count - len(fps)

            for sm in models:
                if sm is None or sm == "":
                    served_model_missing_turns += 1
                else:
                    served_model_counts[sm] += 1
            if turn_count > len(models):
                served_model_missing_turns += turn_count - len(models)

            arm_truncated = bool(arm.get("ledger_truncated"))
            if arm_truncated:
                ledger_truncated = True

            arm_cost = arm.get("cost_total_microusd")
            arm_cost_unknown = bool(arm.get("cost_unknown")) or arm_truncated or (arm_cost is None)
            if arm_cost_unknown:
                unknown_cost_arms += 1
                if arm_key == "baseline":
                    base_cost_unknown = True
                else:
                    cand_cost_unknown = True
            else:
                known_cost_microusd += int(arm_cost)
                if arm_key == "baseline":
                    base_cost_sum += int(arm_cost)
                else:
                    cand_cost_sum += int(arm_cost)

            total_input_tokens += int(arm.get("input_tokens") or 0)
            total_cached_tokens += int(arm.get("cached_tokens") or 0)
            total_output_tokens += int(arm.get("output_tokens") or 0)
            total_duration_ms += int(arm.get("duration_ms") or 0)

    completed_pairs = len(pairs)
    across_pair_drift = (len(non_drift_pair_fps) > 1) or (len(non_drift_pair_models) > 1)
    common_backend_unproven = (fingerprint_missing_turns > 0) or (observed_turns == 0)

    total_cost_microusd = None if (unknown_cost_arms > 0 or ledger_truncated) else known_cost_microusd
    baseline_cost_microusd = None if (base_cost_unknown or ledger_truncated) else base_cost_sum
    candidate_cost_microusd = None if (cand_cost_unknown or ledger_truncated) else cand_cost_sum

    # Precedence Stage 1: Comparability -> inconclusive (checked FIRST).
    comparability_reasons: list[str] = []
    if completed_pairs < planned_pairs:
        comparability_reasons.append("MissingPlannedPairs")
    if invalid_pairs > 0:
        comparability_reasons.append("InvalidPairsPresent")
    if policy.max_total_cost_microusd is not None and (unknown_cost_arms > 0 or ledger_truncated):
        comparability_reasons.append("UnverifiableMonetaryBudget")
    if within_pair_drift_pairs > 0:
        comparability_reasons.append("WithinPairProviderDrift")
    if (policy.drift_policy == "strict" and across_pair_drift) or not environment_comparable:
        comparability_reasons.append("IncomparableEnvironment")

    if comparability_reasons:
        verdict = "inconclusive"
        reasons = comparability_reasons
    else:
        # Stage 2: regression and cost failures preempt the primary metric.
        reasons = []
        if reg_agg["loss"] > policy.max_regression_losses:
            reasons.append("RegressionLossThresholdExceeded")
        if policy.max_total_cost_microusd is not None and known_cost_microusd > policy.max_total_cost_microusd:
            reasons.append("TotalCostBudgetExceeded")

        if reasons:
            verdict = "fail"
        elif policy.primary not in ("task_pass", "prune_prompt_bytes"):
            verdict, reasons = "inconclusive", ["UnsupportedPrimaryMetric"]
        else:
            # Stage 3: pruning requires both the target threshold and a strict reduction.
            prune = policy.primary == "prune_prompt_bytes"
            if target_agg["net_wins"] < policy.min_target_net_wins:
                reasons.append("PrimaryTargetMissed")
            if prune and (
                policy.baseline_prompt_bytes is None
                or policy.candidate_prompt_bytes is None
                or policy.candidate_prompt_bytes >= policy.baseline_prompt_bytes
            ):
                reasons.append("PromptBytesNotReduced")
            verdict = "fail" if reasons else "pass"
            if not reasons:
                reasons = ["PrimaryTargetMet"] + (["PromptBytesReduced"] if prune else [])

    strata_list = [
        strata_map[k]
        for k in sorted(strata_map.keys(), key=lambda x: ("" if x[0] is None else x[0], "" if x[1] is None else x[1]))
    ]

    return {
        "aggregates": {
            "planned_pairs": planned_pairs,
            "completed_pairs": completed_pairs,
            "invalid_pairs": invalid_pairs,
            "target": {**target_agg, "by_case": target_by_case},
            "regression": {**reg_agg, "by_case": reg_by_case},
        },
        "costs": {
            "max_total_cost_usd": policy.max_total_cost_usd,
            "max_total_cost_microusd": policy.max_total_cost_microusd,
            "total_cost_microusd": total_cost_microusd,
            "known_cost_microusd": known_cost_microusd,
            "baseline_cost_microusd": baseline_cost_microusd,
            "candidate_cost_microusd": candidate_cost_microusd,
            "unknown_cost_arms": unknown_cost_arms,
            "ledger_truncated": ledger_truncated,
            "baseline_prompt_bytes": policy.baseline_prompt_bytes,
            "candidate_prompt_bytes": policy.candidate_prompt_bytes,
            "baseline_rule_text_bytes": policy.baseline_rule_text_bytes,
            "candidate_rule_text_bytes": policy.candidate_rule_text_bytes,
            "total_input_tokens": total_input_tokens,
            "total_cached_tokens": total_cached_tokens,
            "total_output_tokens": total_output_tokens,
            "total_duration_ms": total_duration_ms,
        },
        "drift": {
            "policy": policy.drift_policy,
            "observed_turns": observed_turns,
            "served_models": dict(sorted(served_model_counts.items())),
            "system_fingerprints": dict(sorted(system_fp_counts.items())),
            "served_model_missing_turns": served_model_missing_turns,
            "fingerprint_missing_turns": fingerprint_missing_turns,
            "common_backend_unproven": common_backend_unproven,
            "within_pair_drift_pairs": within_pair_drift_pairs,
            "across_pair_drift": across_pair_drift,
            "strata": strata_list,
        },
        "verdict": verdict,
        "reasons": reasons,
    }


def _fsync_dir(directory: Path) -> None:
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    try:
        dfd = os.open(os.fspath(directory), flags)
    except OSError:
        return
    try:
        os.fsync(dfd)
    except OSError:
        pass
    finally:
        os.close(dfd)


def write_immutable_receipt(dest_path: str | Path, receipt: dict[str, Any]) -> Path:
    """Publish an immutable 0600 receipt via temp 0600 + fsync + os.link(tmp, dest) + unlink + dir fsync.

    Refuses overwrite if `dest_path` already exists (raises ReceiptExistsError, a subclass of FileExistsError).
    """
    dest = Path(dest_path)
    if os.path.lexists(dest):
        raise ReceiptExistsError(dest)

    mkdir_0700(dest.parent)
    payload = (json.dumps(receipt, indent=2, ensure_ascii=False) + "\n").encode("utf-8")

    nonce = secrets.token_hex(8)
    tmp_path = dest.parent / f".{dest.name}.tmp.{os.getpid()}.{nonce}"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC

    fd = os.open(os.fspath(tmp_path), flags, 0o600)
    try:
        view = memoryview(payload)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
    except Exception:
        os.close(fd)
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    os.close(fd)
    os.chmod(tmp_path, 0o600)

    try:
        try:
            os.link(tmp_path, dest)
        except FileExistsError as exc:
            raise ReceiptExistsError(dest) from exc
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

    _fsync_dir(dest.parent)
    return dest
