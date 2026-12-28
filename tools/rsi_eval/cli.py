"""CLI entrypoint for `tools/hanu-eval`."""

from __future__ import annotations

import argparse
import sys
from typing import Sequence

from .runner import run_experiment
from .schema import EvalError, ReceiptExistsError, UsageError


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="hanu-eval",
        description=(
            "Standalone paired A/B evaluator for Hanu (RFC v2 Phase 3). "
            "Runs alternating baseline/candidate arms in isolated neutral slots and emits an immutable 0600 receipt."
        ),
    )
    parser.add_argument("--plan", required=True, metavar="FILE", help="Frozen experiment plan JSON file")
    parser.add_argument("--hanu", required=True, metavar="BIN", help="Path to hanu executable")
    parser.add_argument("--out", required=True, metavar="RECEIPT.json", help="Destination path for immutable 0600 receipt (must not exist)")
    parser.add_argument("--artifacts-dir", metavar="DIR", help="Optional directory to archive per-pair arm artifacts (0700/0600)")
    parser.add_argument("--config-dir", metavar="DIR", help="Optional Hanu config dir (copies config.json/models.json only, never credentials)")
    parser.add_argument("--base-url", metavar="URL", help="Optional gateway base URL forwarded to hanu via --base-url")
    parser.add_argument(
        "--transport",
        choices=("auto", "ws", "sse"),
        help="Optional gateway transport forwarded to hanu via --transport",
    )
    parser.add_argument("--models-json", metavar="FILE", help="Optional models.json catalog staged into each isolated arm")
    parser.add_argument(
        "--strict-exit",
        action="store_true",
        help="Exit 0 only on pass (1 on fail, 3 on inconclusive); by default exit 0 whenever a receipt is written",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    try:
        receipt = run_experiment(
            plan_path=args.plan,
            hanu_bin=args.hanu,
            out_path=args.out,
            artifacts_dir=args.artifacts_dir,
            config_dir=args.config_dir,
            base_url=args.base_url,
            transport=args.transport,
            models_json=args.models_json,
        )
    except UsageError as exc:
        print(f"hanu-eval: error ({exc.code}): {exc.message}", file=sys.stderr)
        return 2
    except ReceiptExistsError as exc:
        print(f"hanu-eval: error ({exc.code}): {exc.message}", file=sys.stderr)
        return 1
    except EvalError as exc:
        print(f"hanu-eval: error ({exc.code}): {exc.message}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"hanu-eval: I/O error: {exc}", file=sys.stderr)
        return 1

    verdict = receipt["verdict"]
    reasons = ",".join(receipt["reasons"])
    print(f"verdict={verdict} reasons={reasons} receipt={args.out}")

    if args.strict_exit:
        if verdict == "pass":
            return 0
        if verdict == "fail":
            return 1
        return 3
    return 0
