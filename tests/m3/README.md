# Offline checks and M3 black boxes

From the repository root, use the same entrypoint as GitHub Actions:

```sh
bash tests/check.sh fast
bash tests/check.sh nightly
bash tests/check.sh hc-ui       # Linux only, never part of the hosted score
```

The host needs Zig **0.17.1**, Git, Bash, Python 3.9+ and `env` with `-0` support.
The full Linux PTY suites require Python 3.11+ in the container or namespace.
Keep the packages from `build.zig.zon` in `zig-pkg/` or `$HANU_ZIG_PKG_DIR`.
The checks do not fetch anything. On a connected staging machine, provision
`tests/ci/install-zig.sh /path/to/zig-tool` (put that directory first on
`PATH`), `ZIG_LOCAL_PKG_DIR=/path/to/zig-pkg zig build --fetch=all` and,
for Linux containers:

```sh
docker pull mirror.gcr.io/library/python@sha256:a01e48f10f90ac3ee65ef6937b9d7c831a3570c81b98d39a547ff09fb359de7f
```

`fast` checks formatting and syntax, then tests and installs both binaries
with separate temporary caches. Headless must work with an empty `--system`;
`tui-probe` must fail there for missing vaxis. For TUI, `--system` makes Zig's
package lookup read-only and disables fetching; it does not change filesystem
permissions. The cache stays writable for restore, save and cleanup.
Both binaries must print usage for `--help` and skip `probe` with exit 77 and no
key. Linux runs the fast cases below. On Darwin, `tests/ci/macos_smoke.py`
instead checks native tools, loopback WS, log, budget, SIGINT/PGID and a
controlling PTY. The hosted arm64 first-run log is non-blocking; Linux's
cross-builds are not a substitute for it.

`nightly` adds dual ReleaseSafe tests and, on Linux, all remaining non-hc
cases and 1,000 iterations each of `fuzz-lineage` and `fuzz-overlay` in
ReleaseFast. Include the real TTL test locally with `HANU_RUN_HARD=1`;
CI runs `nightly --hard-only` as a separate timed step.

## Linux: one fresh sandbox per case

By default `HANU_M3_RUNNER=container` requires a Docker-compatible engine
and the preloaded image above (`HANU_M3_IMAGE` may override it with a
nonempty reference without whitespace or a leading dash). No pull,
network, capabilities, checkout or host HOME mount. Only
`config_connection.py` and `fullscreen.py` get `SYS_PTRACE`, to inspect
Hanu through `/proc`. The read-only mount
contains the staged Hanu binary and Python inputs. The Zig tests run Git in a temporary repository on the host.
Records disappear with the container. For example, with a previously built TUI binary:

```sh
tests/m3/container.sh zig-out/bin/hanu matrix.py live
tests/m3/container.sh zig-out/bin/hanu w4_budget.py
```

Alternatively set `HANU_M3_RUNNER=namespace`. This requires `unshare`,
`mount`, `ip` and permission to create PID, mount and network namespaces.
For retained raw wire logs, snapshots and PTY bytes use the launcher
directly with a **new** case directory. Remove its parent when finished:

```sh
scratch=$(mktemp -d)
tests/m3/namespace.sh "$scratch/case" "$PWD/zig-out/bin/hanu" python3 -IB /tmp/matrix.py live
ls "$scratch/case/records"
bash tests/fixup/build-observer.sh "$scratch/observer"
tests/m3/container.sh "$scratch/observer" fixup.py rewind
rm -rf "$scratch"
```

`namespace.sh` stages the case and `private-hc.sh` verifies namespace
inodes, mounts private `/tmp`, sysfs and PTYs, masks `/root` and buses,
and raises private loopback. `fixture.py` checks PID 1, mounts, environment,
absence of sockets and only `lo` UP before starting any loopback peer.
`config_connection.py` and `fullscreen.py` also need `CAP_SYS_PTRACE` with this runner.
Never run M3 Python cases directly. `hc-ui` requires a private copy of the
binary from `$HANU_M3_HC` or `/root/.local/bin/herdr-core`; `container.sh`
rejects `ui.py`. There is no automatic fallback or skip.

| Case | Coverage |
| --- | --- |
| `matrix.py drops`, `matrix.py effects` (fast, headless) | partial WS/SSE, retry and durable effects without replay |
| `fixup.py wire` (fast, headless) | transport failure and retry boundaries |
| `w4_budget.py soft-headless` (fast, headless) | CLI, JSONL, wire and plain budgets, stale edits, immutable receipts and static instructions |
| `w5_limits.py` (fast, headless) | WS/SSE charges, send counts, soft notices, timeouts, process group cancellation, heartbeats, handoff exports and agent notes |
| `apis.py` (fast, TUI binary) | Responses replay after SSE fallback and WS resume, Responses and Chat redirect refusal, DeepSeek and GLM probes, interleaved tools, private replay, cache charges, errors, drops, edits and Advisor task restrictions |
| `matrix.py prefix` (fast, TUI) | real post-rewind WS prefix |
| `matrix.py cwd`, `diagnosis`, `live`, `segment` | stable start directory, rejected drafts, live PGID/epoch, segmentation, budgets and TTL |
| `matrix.py hard` | 482 real seconds in Bash to cross `min(soft+480,3300)` before continuation |
| `fixup.py binary`, `projection`, `signals`, `controls`, `opaque` | byte boundaries, edit size, signal escalation, rejected controls and opaque replay |
| `fixup.py rewind`, `batch` | observer rejection; substitute the executable from `tests/fixup/observer.zig` |
| `fork.py` (fast, TUI) | headless fork of a live TUI, separate cache keys, WS continuity and fork refusals |
| `images.py` (fast, headless) | `--image` over WS and SSE: exact bytes on the first send and after a resume, bad files and both size limits |
| `resume.py` | headless restarts and 12 commands across Bash, partial streams and retry timers |
| `w3_recovery.py` | real process loss, interrupted batches, partial and failed turns |
| `w4_budget.py` | full edits, cache accounting, soft budgets, warning colors and PTY restores |
| `language.py` (fast, TUI) | `HANU_LANGUAGE` and the `language` key over the locale: translated popup lines and `/help` title |
| `look.py` (fast, TUI) | `auto` theme against terminals that answer OSC 11, answer late or never, or answer while a key is typed; symbols on the Linux console, by name and with Nerd Font |
| `typeahead.py` (fast, TUI) | input before the first frame with a fork, an initial prompt and `/tui`; a split paste opener, an oversized paste, input after `/exit` and double `Ctrl+C` |
| `image_paste.py` (fast, TUI) | pasted image paths: exact bytes on send and after a resume, the lines under the message, recall; other pastes stay text; `Ctrl+V` with a fake `wl-paste` that has a picture, none, or never answers |
| `settings.py` (fast, TUI) | CLI and running Status, credential sources, Config sources, Usage and lazy Stats, resize, suspend and busy Esc |
| `providers.py` (fast, TUI) | Two gateways, key and header isolation, catalog, limits, resume, workers and background tasks |
| `model_picker.py` (fast, TUI) | Inline model and effort choices, busy refusals, config precedence, WS and SSE replay, resume, fork, costs and headless slash handling |
| `config.py` (fast, TUI) | Scalar forms, scopes, CLI parity, review, reset, previews and stale saves |
| `config_connection.py` (fast, TUI) | Offline catalog edits, credential isolation, HTTP confirmation, key-variable changes on restart, resume and fork, and Bash isolation |
| `config_collections.py` (fast, TUI) | Skills order, header and MCP validation, per-key masking, suspend, paste rejection, tab re-entry, journal isolation and viewer copy |
| `groups.py` (fast, TUI) | three Bash calls in one turn commit as one group line with the failing call's tail |
| `external.py` (fast, TUI) | `Ctrl+G` with a fake editor: environment, files, refusals, stop, a turn and a resize meanwhile, SIGKILL of the editor, SIGTERM to Hanu, in both display modes |
| `alert.py` (fast, TUI) | notification bytes at the end of a turn: OSC 9 and bell by terminal, tmux, focus, the 10 s minimum, cancel, status query, `off` and a live change in `/config` |
| `file_picker.py` (fast, TUI) | the `@` list: outside Git, in repositories with bad names and with 100,000 paths from a slow Git, at 46 columns, with a click, and the message sent |
| `export.py` (fast, TUI) | `/export` during a turn, after it and at exit, names in use, a missing folder, and a click that opens the file |
| `reader.py` (fast, TUI) | File clicks, `/open`, search, return to chat and stale change marks |
| `pty_overlay.py` | completion, pager, themes, OSC, selection, links, Bash hierarchy and queue |
| `ui.py` (hc-ui only) | disposable hc server, idle ticks, picker, context, spill, branch refs and restart |
