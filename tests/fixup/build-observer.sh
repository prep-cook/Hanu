#!/usr/bin/env bash
# From the repository root: bash tests/fixup/build-observer.sh /tmp/observer [Zig cache options]
set -euo pipefail
exec zig build-exe -femit-bin="$1" --dep hanu_runtime -Mroot=tests/fixup/observer.zig --dep hanu_store --dep hanu_model --dep hanu_exec --dep hanu_provider -Mhanu_runtime=src/runtime/engine.zig --dep hanu_model --dep hanu_ownership -Mhanu_store=src/store/session.zig -Mhanu_ownership=src/ownership.zig -Mhanu_model=src/model/types.zig --dep hanu_model --dep hanu_ownership -Mhanu_exec=src/exec/bash.zig --dep hanu_model -Mhanu_provider=src/provider/probe.zig "${@:2}"
