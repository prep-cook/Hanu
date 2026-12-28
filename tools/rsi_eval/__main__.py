"""Module entrypoint for `tools/hanu-eval` and `python3 -m tools.rsi_eval`."""

import os
import sys

if __package__ in (None, ""):
    _repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
    if _repo_root not in sys.path:
        sys.path.insert(0, _repo_root)
    from tools.rsi_eval.cli import main
else:
    from .cli import main


if __name__ == "__main__":
    raise SystemExit(main())
