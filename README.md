**English** | [简体中文](README.zh-CN.md)

# Hanu

Hanu is a terminal coding assistant for Linux and macOS: the model uses a single tool, `bash`, to read/write files and run programs. It carries forward FreeHand's single-tool philosophy and `omp`-style terminal interaction; Zig `0.17.x` composes the domain model, storage/transport/execution dataplanes, runtime, and frontends into a strict four-layer unidirectional DAG. The inline terminal interface is built directly on `libvaxis`, headless script mode shares the exact same session and execution runtime, and interactive `advisor` sessions add four isolated background task slots with budgeted auto-wake.

## Design Philosophy

Hanu preserves the spirit of FreeHand while strengthening three dimensions:

- **Minimal for the model**: Shell, Memory, and Meter — as little host interference as possible.
- **Friendly for humans**: A comfortable, high-density TUI with clear execution visibility and instant intervention.
- **Rigorous for the system**: Reliable persistence, crash recovery, retries, cancellation, and side-effect accounting.

Distilled into one core principle:

> **The model owns decisions, the user owns control, and the host owns factual reliability.**

Before adding any feature, ask three questions:

1. Is this something the model cannot solve on its own?
2. Is this necessary for a human to understand or control the agent?
3. Is this a responsibility the host must take to guarantee correctness?

If all three answers are no, it does not belong in Hanu.

## Build & First Run

Requires Linux or macOS, Zig `0.17.x`, plus `bash` and an `env` supporting `-0` on `PATH`. From the repository root:

```sh
zig build                 # Installs to zig-out/bin/hanu; first TUI build fetches pinned dependencies
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

Need script mode only? Run `zig build -Dtui=false` (skips fetching `libvaxis`); the matching test command is `zig build test -Dtui=false`.

**Verify the project trust boundary first.** Hanu automatically loads `.hanu/config.json` from the launch directory without a trust prompt. Project configuration can never set `base_url`, `api_key_env`, `extra_headers`, or `aa_api_key_env`: every command that reads one of these keys rejects a non-null project value with `InvalidConfig`, and commands that do not read it ignore it. Only user config, `HANU_*` environment variables, and CLI flags override their built-in defaults (`aa_api_key_env` has `HANU_AA_API_KEY_ENV` but no CLI flag). Project configuration can still change the Skills directories, and `bash` runs with the current user's privileges, with no per-command approval prompt or built-in sandbox. Inspect unfamiliar project configs before supplying credentials.

For the agent role, Hanu adds up to 32 KiB of the nearest `AGENTS.md` to the model prompt at session start and on `--resume`. The search starts at the launch directory and stops at the Git worktree root (or the filesystem root outside Git); Advisor skips the search.

By default Hanu connects to the OpenAI Responses API at `http://127.0.0.1:8317/v1` with model `gpt-5.4`. Export your gateway credential in `HANU_API_KEY`; override the gateway, model, reasoning effort, context window, or soft budget via `HANU_BASE_URL`, `HANU_MODEL`, `HANU_REASONING_EFFORT`, `HANU_CONTEXT_WINDOW`, `HANU_CONTEXT_BUDGET`, or CLI flags.

```sh
hanu probe                              # auto probes both WS and SSE; missing key: SKIP (exit 77), no request sent
hanu model list --refresh               # Query and cache gateway models alongside local capability metadata
hanu                                    # Start TUI in default agent role; accepts an optional first message
hanu advisor                            # Start TUI in Advisor role (~/.config/hanu/advisor.md, /bg & background tasks)
hanu -p 'Explain how to run the tests'  # Final answer on stdout; diagnostics on stderr
printf '%s\n' '{"user":"List the tests"}' | hanu --json-events
hanu skill list                         # List local Skills without making a model request
hanu config show                        # Show each setting and the layer that set it
```

`--json-events` reads one JSON object per stdin line: `{"user":"text"}`, `{"cancel":true}`, or `{"control":"/retry off"}`. An optional `-p PROMPT` starts the first turn. The stream opens with one schema-2 `start` record (or `start_error` if startup fails) and emits one `result` with `stop_reason` per turn. Controls emit no `result`. EOF finishes the active turn and drains queued input before exit.

JSON input from a pipe or file is read until EOF. Terminal stdin is ignored, so `-p PROMPT --json-events` exits after the first turn. Plain `-p` never reads stdin.

With `-p` or `--json-events`, set process-wide limits such as `--max-turns 10 --max-cost 0.50 --timeout 30m`. Hanu counts completed model responses, charges reported usage even on failed attempts, and includes idle time. By default the model receives a notice on the next tool receipt and can continue. Add `--hard-limits` to block the next request (exit `3`) or cancel on timeout (`124`). A hard cost limit requires a catalog price. A sent request can exceed the limit; use a gateway budget for a strict cap.

`stop_reason` is `done`, `cancelled`, `error`, `turn_limit`, `cost_limit`, or `timeout`. A limit reason can also mean the turn completed after a soft notice.

`--heartbeat 30s` reports an active turn after 30 seconds without output. Choose an interval from `1s` to `1h`. Heartbeats go to the JSON stream or, with plain `-p`, to stderr. Hanu skips them when the stream is busy.

When `stop_reason` is not `done`, Hanu exports JSON and Markdown to the session's `handoff/` directory without calling the model. `result.handoff` gives both paths. Use `--handoff DIR` to change the directory or `--no-handoff` to disable exports.

Separately, `--handoff-note` asks the model at a soft limit to write progress and next steps to `$HANU_NOTE_FILE`. This is off by default. Hard limits never request a note or grant another turn.

`probe` makes a single attempt per selected transport; if credentials are present and any probe fails, it exits `1` (never `SKIP`). Run `hanu --help` for the full flag list (`--effort` is an alias for `--reasoning-effort`) and `hanu help OBJECT` for `session`, `model`, `skill` and `config`. Every `list` and `show` prints a table; add `-f json` for scripts and `-c COLUMN` (repeatable) to pick columns. `hanu config set KEY VALUE` writes the user config; `--project` writes `.hanu/config.json` and refuses the user-only keys above. Precedence is **CLI > `HANU_*` environment > `.hanu/config.json` > user config > built-in defaults**. User config is read from `$XDG_CONFIG_HOME/hanu/config.json` (when absolute), otherwise `$HOME/.config/hanu/config.json` (requires an absolute `HOME`). Optional static model metadata lives in `~/.config/hanu/models.json` and `.hanu/models.json`.

Set a model's `price` in the catalog, for example `{"version":1,"models":{"my-model":{"price":{"input":1.25,"cached_input":0.125,"output":10}}}}`. Prices are USD per million tokens. If `cached_input` is omitted, cached tokens use the `input` rate. `hanu model show ID` and `hanu model list -c id -c price` show configured prices. The meter and `/context` show `?` for unknown cost, `$0` for known zero, and a `~` prefix if the provider omitted cache usage.

The TUI ships with four built-in themes: `main` (default), `moon`, `dawn` (Rosé Pine), and light `mist`. Select one via `hanu --theme dawn`, `HANU_THEME`, or `"theme": "dawn"`. Custom JSON palettes can be placed at `~/.config/hanu/themes/<name>.json` and reloaded live with `/theme <name>`.

## Sessions & Interaction

Run `hanu --resume <sid>` from the **original launch directory** to resume a session, or `hanu -c` to continue the newest one there; `-C DIR` (placed first) acts as if Hanu started in `DIR`. The session role and launch environment fingerprint must match. The fingerprint includes `PATH` and `HOME` but excludes terminal, pane, window and connection variables such as `TERM`, `TMUX_PANE`, `WINDOWID` and `SSH_CONNECTION`. `-n NAME` names a new session and `--session-id ID` picks its ID. If a crash leaves pending foreground or background effects (`EffectsUnknown`), inspect the workspace and external processes and run `/ack-effects` to unlock (no automatic rerun). `hanu session list` shows the directory's sessions, newest activity first; `session show <sid>` shows one. `hanu session log <sid>` scans and verifies the published lineage up to `head` read-only and outputs JSONL without loading model/retry config or credentials. `session export <sid> [-f json|md]` reports the commands with exit codes, usage and the last answer without a model call, marking any journal line that fails verification as incomplete. `session rm <sid>` and `session prune --older 30d` never delete a running or starting session. Sessions are stored at `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`; relative `XDG_DATA_HOME` is ignored, and without an absolute `HOME` persistence is unavailable.

| Goal | In the TUI |
|---|---|
| Send a message or steer | `Enter` submits (queues as steering while busy). `Alt+Enter` / `Shift+Enter` inserts a newline, `Tab` completes; supports multiline navigation, word editing, and input history; `Ctrl+Y` / `Alt+Y` yank text erased by `Ctrl+U/K/W`, `Ctrl+_` undoes; `Ctrl+R` searches input history; multi-line paste submits once on `Enter`, and a paste of 20+ lines or 2 KiB shows as one `[pasted N lines]` or `[pasted N KiB]` token that is sent in full |
| Edit a queued message | With an empty editor, `Alt+↑` takes back the newest unsent message. `↑` still navigates history. Canceling pauses the queue; your next message sends paused inputs first, in order. Queued messages are not saved on exit. |
| Inspect tools & context | Finished output stays in the terminal's own scrollback. `Ctrl+O` opens a full-window transcript viewer with every cell expanded, as do `PgUp` / `Home` on an empty draft; in it, `Ctrl+T` shows or hides Thinking and `PgUp/PgDn`, `Home/End`, the mouse wheel, or the draggable scrollbar scroll. `/context` lists the committed context rows largest first, with kind, turn, preview, size and share; `r` switches to file order, `Enter` opens a row in full, `i` shows the raw file under the whole ledger, `y` copies the file. `Ctrl+T` opens Progress: `main` and each background task with its todo bar or state and elapsed time; `1`–`9` jump, `Enter` expands a line into its todo items, `o` follows a line live, `[` `]` switch lines. While busy, the status row shows the plan as `todo 3/6 ▸ <current item>`; the model keeps it in `$HANU_TODO_FILE`. Close full-window views with `q` / `Esc` |
| Browse & search Bash logs | `Ctrl+P` opens the Pager directly for a single call or `/logs` for multiple calls. In `/logs`, `f` filters failures/anomalies, `/` filters live, `↑`/`↓` selects, `Enter` opens, `c` views the full command, and `b`/`Esc` returns. In Pager, `/` searches and `Home`/`End` jumps to the first/last 512 KiB of large archives |
| Select, copy & open links | In the main view, mouse selection and `Cmd`/`Ctrl`-click on links are the terminal's own. In the viewer and other full-window views, left-drag, double-click, or triple-click copies via OSC 52 on release, and `y` copies the selection or loaded text; `/copy`, `/copy code`, and `/copy bash` copy the latest answer, code fence, or full Bash output; `Ctrl+Click` in those views opens links (`open` on macOS, `xdg-open` on Linux, falling back to OSC 52 copy over SSH/headless) |
| Rewind, branch & recover | `/rewind` opens the boundary picker (`Enter` confirms), `/rewind ID` jumps directly, `/branch NAME [ID]` creates or switches branches, `/clear` returns to root, and `/ack-effects` unlocks pending crash effects |
| Switch or name sessions | `/resume` lists this directory's sessions, newest first, two lines each: the name or first message, then the last activity, role, journal size, `bg` while background tasks are pending, and the state. Typing searches and `Esc` clears the search; `Space` previews the whole transcript; `Enter` ends this session and continues the selected one in the same terminal; `Ctrl+R` renames the selected session; `Ctrl+A` switches between this directory and all projects; `Esc` on an empty search closes. The current session, sessions another Hanu holds (`in use`) and sessions launched in another environment (`other env`) cannot be chosen; one taken or broken after the list opened is caught on `Enter`, and this session goes on. The new process keeps this launch's flags and starts another project's session in its launch directory. `/rename NAME` names this session; `/rename` shows the name |
| Advisor background tasks | Interactive `hanu advisor` only: inside Bash the model stages `hanu task watch [--timeout-s N] -- '<cmd>'` / `task ls` / `task cancel ID` across up to 4 isolated slots with budgeted auto-wake (6 requests per human cycle + rapid-exit circuit breaker); inspect or stop with `/bg [ls\|cancel ID\|cancel all]`, view archives with `/pager bg-…` |
| Control requests & tools | `/retry` checks status, `/retry on` / `/retry off` toggles automatic retries; `/segment` resets the connection segment. While busy, `Esc` / `Ctrl+C` or `/cancel` cancels (an open `/` popup takes `Esc` first); when idle, `Ctrl+C` clears the draft, and double `Ctrl+C` within 1.5 s on an empty prompt or `/exit` exits |
| Switch themes | `/theme` cycles built-in and user themes, or `/theme NAME` selects/reloads directly. Local redraw only; works while busy |
| Preview local images | `/image PATH` previews a local image in the viewport (not written to model context); local Markdown images in assistant replies render automatically |
| Use commands, skills or help | `/` opens a grouped command popup above the composer (`Tab` completes, `Enter` runs, `Esc` closes); `/skill NAME` requests an indexed Skill; `/help` shows shortcuts |

**`/rewind` is not `git reset`**: it moves the session head, restores closed context and committed Bash `cwd`/exported environment, and resets the WS prefix. Modified workspace files, Git refs, and other external side effects are never reverted.

Works natively inside `herdr-core` (`hc`) with no plugin: the TUI emits OSC 7501 for status and OSC 7 / OSC 2 for directory and title, supporting `hc send --wait` and `hc read --lines N`. In `hc` 0.1.17, top-level `cwd` is the launch directory; committed foreground cwd appears in `foreground.cwd`.

[Architecture & Design](docs/en/DESIGN.md) · [MIT License](LICENSE)
