# Hanu

Hanu is a coding agent written in Zig. It has a headless frontend and an optional libvaxis TUI. Read [docs/en/DESIGN.md](docs/en/DESIGN.md) before changing behaviour.

## Build

Zig 0.17.1 exactly; `tests/check.sh` rejects other versions. The TUI needs the libvaxis package from `build.zig.zon`, and offline builds take it from a package directory:

```sh
ZIG_LOCAL_PKG_DIR=<pkg dir> zig build --fetch=all   # once, with network
zig build --system <pkg dir>                        # offline build
zig build -Dtui=false --system <empty dir>          # headless only, no packages
```

`tests/check.sh` reads the directory from `HANU_ZIG_PKG_DIR` (default `./zig-pkg`).

## Gates

Run before opening a PR:

```sh
zig fmt --check build.zig build.zig.zon src tests/fixup
zig build test -Dtui=false --system <empty dir>
zig build test --system <pkg dir>
tests/check.sh fast
```

- `fast` runs both test builds, format and script checks, and the PTY smoke tests. CI runs it on every PR (`.github/workflows/ci.yml`). On Linux it needs Docker, or `HANU_M3_RUNNER=namespace`.
- `nightly` adds the long PTY and fixup cases, bounded fuzzing and ReleaseSafe test builds. `nightly --hard-only` runs the 482-second wait case; both are Linux only.
- TUI changes also run `tests/check.sh hc-ui`. It runs `ui.py` against a real herdr-core binary, Linux only, and needs `HANU_M3_HC` to point at that binary.

## Rules

- DESIGN is the contract. Update [docs/en/DESIGN.md](docs/en/DESIGN.md) in the same change as the behaviour. Layering and forbidden imports: [§1](docs/en/design/1-layers.md#1-strict-l0l3-layered-isomorphic-architecture-compile-time-locked-by-buildzig). Hard invariants: [§6](docs/en/design/6-invariants.md#6-module-contracts-bounded-resources--negative-space-audit-hard-invariants). TUI: [§5.2](docs/en/design/5.2-tui.md#52-single-authoritative-libvaxis-tui-no-pseudo-dual-mode-no-wrapper-shells).
- Change English and Chinese together: `docs/en` and `docs/zh`, `README.md` and `README.zh-CN.md`.
- Commit subjects use `type(scope): summary`, for example `fix(tui): keep the header chick two columns from the left edge`. Types in use: `feat`, `fix`, `refactor`, `perf`, `test`, `docs`.
- Keep no backward-compatibility shims. Change the callers instead.
- TUI and CLI PRs include before and after screenshots.

## Layout

- `src/model`: L0 pure domain values, lineage, projection, tasks.
- `src/store`: L1 persistence, handoff, session inventory.
- `src/provider`: L1 Responses transport (WebSocket, SSE), codec, model catalog.
- `src/exec`: L1 Bash execution and snapshots.
- `src/runtime`: L2 control plane: engine, queue, background slots, recovery.
- `src/app`: L3 CLI grammar, object commands, output, wiring.
- `src/config`: L3 config, model catalog, skills.
- `src/headless`: L3 plain-text and JSONL frontend.
- `src/tui`: L3 interactive libvaxis frontend.
- `src/term_proto`: L3 terminal OSC encoding.
- `tests/`: `check.sh`, PTY scenarios (`m3`), `fixup`, CI helpers (`ci`).
