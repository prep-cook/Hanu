# Working on Hanu

## Build

Use Zig 0.17.1. From the repository root, fetch libvaxis (`build.zig.zon`) once, then build offline. `tests/check.sh` checks the exact version and reads `HANU_ZIG_PKG_DIR` (default `./zig-pkg`).

```sh
export HANU_ZIG_PKG_DIR="$PWD/zig-pkg"
ZIG_LOCAL_PKG_DIR="$HANU_ZIG_PKG_DIR" zig build --fetch=all
zig build --system "$HANU_ZIG_PKG_DIR"
```

For headless only, skip the fetch. Set `EMPTY_DIR` to an empty directory and run `zig build -Dtui=false --system "$EMPTY_DIR"`.

## Gates

Before opening a PR, set both directories and run from the root:

```sh
zig fmt --check build.zig build.zig.zon src tests/fixup
zig build test -Dtui=false --system "$EMPTY_DIR"
zig build test --system "$HANU_ZIG_PKG_DIR"
tests/check.sh fast
```

- CI runs `fast` on every PR (`.github/workflows/ci.yml`). It runs the checks above, script checks and PTY smoke tests. On Linux use Docker or `HANU_M3_RUNNER=namespace`.
- `nightly` adds ReleaseSafe tests and, on Linux, long PTY cases, fixup tests and bounded fuzzing. `nightly --hard-only` runs the 482-second wait case on Linux.
- For TUI changes, also run `tests/check.sh hc-ui` on Linux. Set `HANU_M3_HC` to a private herdr-core binary for `ui.py`.

## Releasing

1. Run **Release binaries** manually on `main` to test packaging. The run uploads three archives and `SHA256SUMS` without creating a release.
2. Push a tag on a commit reachable from `main`. Use `v` followed by the exact `.version` in that commit’s `build.zig.zon`. A suffix such as `-alpha` marks the draft as a prerelease.
3. Download the four draft assets into one directory. Run `sha256sum -c SHA256SUMS` there, review the draft and publish it on GitHub.

## Changes and commits

- When a linked dependency or the Zig version changes, update [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES). Release archives include it.
- Read [DESIGN](docs/en/DESIGN.md) before changing behavior. Update the contract in the same change: [§1 layers](docs/en/design/1-layers.md), [§5.1 config](docs/en/design/5.1-config.md), [§5.2 TUI](docs/en/design/5.2-tui.md), [§6 invariants](docs/en/design/6-invariants.md), [§7 source layout](docs/en/design/7-source-layout.md). Update resource bounds and phases in the same commit as the code.
- Change `docs/en` and `docs/zh` together, likewise `README.md` and `README.zh-CN.md`.
- Update callers instead of keeping compatibility shims.
- Include before and after screenshots in TUI and CLI PRs.
- Use `type(scope): summary` with `feat`, `fix`, `refactor`, `perf`, `test` or `docs`.

## Layout

- `src/model`: values, lineage, projection, prompts and tasks.
- `src/store`: journals, session inventory and handoffs.
- `src/provider`: Responses and Chat codecs, transports, retries and catalog queries.
- `src/exec`: Bash, output capture and snapshots.
- `src/mcp`: stdio client and JSON-RPC.
- `src/runtime`: engine, mailbox, background tasks, ledger and project instructions.
- `src/app`: CLI, object commands, output and wiring.
- `src/config`: settings, model catalog and Skills.
- `src/headless`: plain text and JSONL.
- `src/tui`: libvaxis terminal lifecycle, input and transcript; `src/tui/panel` holds session, context, usage and other panels.
- `src/term_proto`: OSC encoding.
- `tests/`: `check.sh`, PTY scenarios (`m3`), `fixup` and CI helpers (`ci`).
