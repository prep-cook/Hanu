<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu is a terminal coding assistant for Linux and macOS whose model uses a single tool, `bash`, to read and write files and run programs.

**English** | [简体中文](README.zh-CN.md)

Hanu follows FreeHand's single-tool philosophy and `omp`-style terminal interaction. Zig `0.17.x` builds a four-layer unidirectional DAG from the domain model, storage/transport/execution dataplanes, runtime and frontends. The inline terminal interface uses `libvaxis`; headless script mode shares the same session and execution runtime; interactive `advisor` sessions add four isolated background task slots with budgeted auto-wake. See [philosophy](docs/en/design/0-philosophy.md), [architecture](docs/en/design/1-layers.md) and the [TUI behavior](docs/en/design/5.2-tui.md).

## Build

Requires Linux or macOS, Zig `0.17.x`, `bash`, and an `env` supporting `-0` on `PATH`. From the repository root:

```sh
zig build                 # Installs to zig-out/bin/hanu; first TUI build fetches pinned dependencies
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

For script mode only, run `zig build -Dtui=false` (skips fetching `libvaxis`); the matching test command is `zig build test -Dtui=false`.

## Quick start

By default Hanu connects to the OpenAI Responses API at `http://127.0.0.1:8317/v1` with model `gpt-5.4`. Export your gateway credential in `HANU_API_KEY`.

```sh
hanu                                    # Start TUI in default agent role; accepts an optional first message
hanu advisor                            # Start TUI in Advisor role (~/.config/hanu/advisor.md, background tasks on Responses)
hanu -p 'Explain how to run the tests'  # Final answer on stdout; diagnostics on stderr
hanu probe                              # Responses: WS and SSE by default. Chat and Messages: SSE only
hanu model list --refresh               # Query and cache gateway models alongside local capability metadata
hanu skill list                         # List local Skills without making a model request
hanu mcp ls                             # List live tools from configured servers
hanu mcp show SERVER TOOL               # Inspect a tool's input schema
hanu mcp call SERVER TOOL '{}'          # Call a tool that takes no arguments
hanu config show                        # Show each setting and the layer that set it
```

`probe` reads the model catalog and makes one attempt per selected transport. Without a key it prints `SKIP` and exits `77` without sending a request. Any failed check exits `1`.

## Commands and keys

`hanu agent --help` and `hanu advisor --help` list all flags (`--effort` is an alias for `--reasoning-effort`); `hanu help OBJECT` covers `session`, `model`, `skill`, `mcp` and `config`; `hanu help mcp [ACTION]` lists the MCP commands or explains one action; `hanu help task` covers background tasks. Every `list` and `show` prints a table; add `-f json` for scripts and `-c COLUMN` (repeatable) to choose columns. `hanu config set KEY VALUE` writes the user config; `--project` writes `.hanu/config.json` and refuses the user-only keys listed under Configuration.

| Goal | In the TUI |
|---|---|
| Send or steer | `Enter` submits (queues as steering while busy); `Alt+Enter` / `Shift+Enter` inserts a newline; `Tab` completes; supports multiline navigation, word editing and input history. `Ctrl+Y` / `Alt+Y` yank text erased by `Ctrl+U/K/W`, `Ctrl+_` undoes, `Ctrl+R` searches input history. Multi-line paste submits once on `Enter`; a paste of 20+ lines or 2 KiB shows as one `[pasted N lines]` or `[pasted N KiB]` token sent in full. |
| Edit queued messages | With an empty editor, `Alt+↑` takes back the newest unsent message; `↑` still navigates history. Canceling pauses the queue; the next message sends paused inputs first, in order. Queued messages are not saved on exit. |
| Inspect context | Finished output stays in the terminal's scrollback. `Ctrl+O` opens a full-window transcript viewer with every cell expanded (also `PgUp` / `Home` on an empty draft); inside it, `Ctrl+T` toggles Thinking. `/context` lists committed context rows largest first, with kind, turn, preview, size and share (`r` switches to file order, `Enter` opens a row, `i` shows the raw file, `y` copies the file). `/compact [focus]` asks the model to shorten its own context; Hanu sends only that request. `q` / `Esc` closes full-window views. |
| Inspect progress | `Ctrl+T` opens Progress with `main` and each background task, its todo bar or state and elapsed time (`1`–`9` jump, `Enter` expands todo items, `o` follows live, `[` `]` switch lines). The model keeps the plan in `$HANU_TODO_FILE`; while busy, the status row shows `todo 3/6 ▸ <current item>`. |
| Bash logs | `Ctrl+P` opens Pager for a single call or `/logs` for multiple calls. In `/logs`, `f` filters failures/anomalies, `/` filters live, `↑`/`↓` selects, `Enter` opens, `c` views the full command and `b`/`Esc` returns. In Pager, `/` searches and `Home`/`End` jumps to the first/last 512 KiB. |
| Copy and links | In the main view, mouse selection and `Cmd`/`Ctrl`-click on links are the terminal's own. In full-window views, left-drag, double-click or triple-click copies via OSC 52 on release, and `y` copies the selection or loaded text; `/copy`, `/copy code` and `/copy bash` copy the latest answer, code fence or full Bash output. `Ctrl`+click opens links (`open` on macOS, `xdg-open` on Linux, falling back to OSC 52 copy over SSH/headless). |
| Branch and recover | `/rewind` opens the boundary picker (`Enter` confirms), `/rewind ID` jumps directly, `/branch NAME [ID]` creates or switches branches, `/clear` returns to root and `/ack-effects` unlocks pending crash effects. |
| Advisor background tasks | Interactive `hanu advisor` on Responses only: the model stages `hanu task watch --timeout-s N -- '<cmd>'` (N is required, 1–86400), `task ls` and `task cancel ID` from Bash across up to 4 isolated slots with budgeted auto-wake (6 requests per human cycle + rapid-exit circuit breaker). Inspect or stop with `/bg [ls\|cancel ID\|cancel all]`; view archives with `/pager bg-…`. A worker Hanu started this way uses its own key: set the user-only `worker_api_key_env` (or `HANU_WORKER_API_KEY_ENV`) to the name of the variable that holds it. Bash can read that key, the parent key never reaches Bash, and workers do not pass it on. |
| Control, themes and help | `/retry` checks status, `/retry on` / `/retry off` toggles automatic retries and `/segment` resets the connection segment. While busy, `Esc` / `Ctrl+C` or `/cancel` cancels (an open `/` popup takes `Esc` first); when idle, `Ctrl+C` clears the draft, and double `Ctrl+C` within 1.5 s on an empty prompt or `/exit` exits. `Ctrl+Z` suspends Hanu as a shell job (`fg` brings it back); SIGTERM and SIGHUP exit like `/exit`, handing the terminal back first; after SIGHUP, or from the background, the last thing Hanu writes to the terminal is that handback's mode reset (best effort after SIGHUP): the exit line is dropped and a `/resume` relaunch does not start. `/theme` cycles built-in and user themes, or `/theme NAME` selects/reloads directly (local redraw only, works while busy). `/image PATH` previews a local image without writing it to model context; local Markdown images in assistant replies render automatically. `/` opens the grouped command popup (`Tab` completes, `Enter` runs, `Esc` closes); `/skill NAME` requests an indexed Skill; `/help` shows shortcuts. |

## Sessions and resume

Run `hanu --resume <sid>` from the original launch directory to resume a session, or `hanu -c` to continue the newest one there. `-C DIR` (placed first) acts as if Hanu started in `DIR`. The session role and launch environment fingerprint must match; the fingerprint includes `PATH` and `HOME` but excludes terminal, pane, window and connection variables such as `TERM`, `TMUX_PANE`, `WINDOWID` and `SSH_CONNECTION`. `-n NAME` names a new session and `--session-id ID` picks its ID.

To try another approach without changing the original conversation, run `hanu --resume <sid> --fork` or `hanu -c --fork`. The new session starts from the published history, even if the original is still open. `-n NAME` and `--session-id ID` apply to the new session. **Both sessions edit the same files.** Wait for pending commands and background tasks to finish before forking.

If a crash leaves pending foreground or background effects (`EffectsUnknown`), inspect the workspace and external processes and run `/ack-effects` to unlock (no automatic rerun).

`hanu usage --agents [SID]` lists worker runs and totals in micro-USD. Omit `SID` inside Hanu Bash. `--max-cost` includes reported worker costs.

`hanu session list` shows this directory's sessions, newest activity first; `session show <sid>` shows one. `session log <sid>` scans and verifies the published lineage up to `head` read-only and outputs JSONL without loading model/retry config or credentials. `session export <sid> [-f json|md]` reports executed commands with exit codes, usage and the last answer without a model call, marking any journal line that fails verification as incomplete. `session rm <sid>` and `session prune --older 30d` never delete a running or starting session. Sessions are stored at `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`; relative `XDG_DATA_HOME` is ignored, and without an absolute `HOME` persistence is unavailable.

`hanu session export <sid> -f json` includes `changed_files` for turns on the selected history. Each entry reports net worktree changes, including concurrent edits, by session `head`. `ok` with an empty `files` list means no changes if `truncated` is false. `unavailable` and `not_git` explain why there is no list. A missing entry means Hanu has no record for that turn. Export reads the journal without running Git. It includes paths and line counts, not patches. Markdown and run-wide handoffs keep their own formats.

In the TUI, `/resume` lists this directory's sessions, newest first, two lines each: the name or first message, then the last activity, Git branch, role, journal size, `bg` while background tasks are pending, and the state. Typing searches and `Esc` clears the search; `Space` previews the whole transcript; `Enter` ends this session and continues the selected one in the same terminal; `Ctrl+R` renames the selected session; `Ctrl+A` switches between this directory and all projects; `Ctrl+B` shows only the current Git branch; `Ctrl+W` adds this repository's other worktrees; `Esc` on an empty search closes. The current session, sessions another Hanu holds (`in use`) and sessions launched in another environment (`other env`) cannot be chosen; one taken or broken after the list opened is caught on `Enter`, and this session goes on. The new process keeps this launch's flags and starts another project's session in its launch directory. `/rename NAME` names the current session; `/rename` shows the name.

`/rewind` is not `git reset`: it moves the session head, restores closed context and committed Bash `cwd`/exported environment, and resets the WS prefix. Modified workspace files, Git refs and other external side effects are never reverted.

## Headless mode

`hanu -p 'PROMPT'` runs one turn: the final answer goes to stdout, diagnostics to stderr, and stdin is never read.

`--json-events` reads one JSON object per stdin line: `{"user":"text"}`, `{"cancel":true}`, or `{"control":"/retry off"}`. An optional `-p PROMPT` starts the first turn. The stream opens with one schema-2 `start` record (or `start_error` if startup fails) and emits one `result` with `stop_reason` per turn; controls emit no `result`. EOF finishes the active turn and drains queued input before exit. JSON input from a pipe or file is read until EOF; terminal stdin is ignored, so `-p PROMPT --json-events` exits after the first turn.

With `-p` or `--json-events`, set process-wide limits such as `--max-turns 10 --max-cost 0.50 --timeout 30m`. Hanu counts completed model responses, charges reported usage even on failed attempts, and includes idle time. By default the model receives a notice on the next tool receipt and can continue; `--hard-limits` blocks the next request (exit `3`) or cancels on timeout (`124`). A sent request can exceed the limit, so use a gateway budget for a strict cap. `stop_reason` is `done`, `cancelled`, `error`, `stream_dropped_after_tool`, `turn_limit`, `cost_limit` or `timeout`. A limit reason can also mean the turn completed after a soft notice.

For `--max-cost`, set `price.input` and `price.output` in the model catalog. Kimi and Messages also require `price.cache_write`. If a required rate is missing, a soft limit warns and cost stays unknown. With `--hard-limits`, Hanu exits before sending a request (`CostUnenforceable`, exit `2`). If cost becomes unknown during a run, a hard cost limit blocks the next request or retry.

If the connection drops mid-response, Hanu retries by default without repeating earlier tool calls. Set `retry.retry_on_midstream_drop` to `false` to disable mid-stream retries. If a disconnect leaves a partial response incomplete after tools ran earlier in the same turn, `result` and the handoff report `stream_dropped_after_tool`.

`--heartbeat 30s` reports an active turn after 30 seconds without output (choose an interval from `1s` to `1h`). Heartbeats go to the JSON stream, or to stderr with plain `-p`, and are skipped while the stream is busy.

When `stop_reason` is not `done`, Hanu exports JSON and Markdown to the session's `handoff/` directory without calling the model; `result.handoff` gives both paths. Use `--handoff DIR` to change the directory or `--no-handoff` to disable exports. `--handoff-note` (off by default) asks the model at a soft limit to write progress and next steps to `$HANU_NOTE_FILE`; hard limits never request a note or grant another turn.

## Configuration

Precedence is **CLI > `HANU_*` environment > `.hanu/config.json` > user config > built-in defaults**. User config is read from absolute `$XDG_CONFIG_HOME/hanu/config.json`, otherwise `$HOME/.config/hanu/config.json` (requires an absolute `HOME`). The optional user catalog `models.json` goes beside the user config. `.hanu/models.json` overrides individual fields for matching model IDs.

Override the gateway, model, reasoning effort, context window or soft budget via `HANU_BASE_URL`, `HANU_MODEL`, `HANU_REASONING_EFFORT`, `HANU_CONTEXT_WINDOW`, `HANU_CONTEXT_BUDGET`, or CLI flags.

Trust boundary: Hanu loads `.hanu/config.json` from the launch directory without a trust prompt. Project configuration can never set `base_url`, `api_key_env`, `extra_headers`, `worker_api_key_env`, `mcp_servers` or `aa_api_key_env`: every command that reads one of these keys rejects a non-null project value with `InvalidConfig`, and commands that do not read it ignore it. Only user config can set `mcp_servers`. Other protected keys may have environment or flag overrides (`aa_api_key_env` and `worker_api_key_env` have environment overrides but no CLI flags). Hanu reserves `Authorization`, `x-api-key` and `anthropic-version` regardless of case. Project configuration can still change the Skills directories, and `bash` runs with the current user's privileges, with no per-command approval prompt or built-in sandbox. Inspect unfamiliar project configs before supplying credentials.

For the agent role, Hanu adds up to 32 KiB of the nearest `AGENTS.md` to the model prompt at session start and on `--resume`. The search starts at the launch directory and stops at the Git worktree root (or the filesystem root outside Git); Advisor skips the search.

### Use a local MCP server

**Even `ls` runs local programs as you, without a sandbox.** Configure only servers you trust. Bash can read MCP credentials, and server output can enter the session archive. The model runs these commands through Bash, its only tool. No model API key is required for the MCP CLI.

For example, suppose `/opt/bin/notes` is a stdio server with an `echo` tool. Export `MCP_NOTES_TOKEN` before starting Hanu if the server needs a token. `config set` replaces the entire server map. Omit `env` if no token is needed.

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
hanu mcp call notes echo '{"text":"hello"}' -f json -c tool -c content
```

Use an absolute executable path. Hanu passes arguments literally in `/` and forwards only `PATH`, `HOME` and explicit bindings. Map each target to an `MCP_` variable name, never a secret value. `config get mcp_servers` shows only server names and transports. A missing or empty binding makes that server unavailable. Every command contacts servers live over stdio. There is no cache or HTTP transport.

`call` prints text even on a pipe. Use `-f json` for typed content or `-c` to select fields. For a tool named `-echo`, use `hanu mcp show notes -- -echo`. Partial lists and tool errors still print results but exit `1`. If a reply is lost, check what happened before calling again.

### Model catalog: DeepSeek, GLM and Kimi

Set `api` and `profile` in `models.json`. Hanu never infers either from a model ID or the gateway's `/models` list. If `api` is absent or `"unknown"`, Hanu warns and uses Responses. Chat Completions requires a `deepseek`, `glm` or `kimi` profile. Other APIs do not accept `profile`. If the catalog is invalid, Hanu names the file and the reason on stderr. If fields from both catalogs cause the error, Hanu names both files.

```json
{
  "version": 1,
  "models": {
    "deepseek-flash": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "deepseek-v4-pro": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "glm-5.3": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "glm-5.4": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "kimi-k3": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"},
    "kimi-k3.1-pro": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"}
  }
}
```

Choose one trusted base URL per run. Export the corresponding Bearer token in `HANU_API_KEY` or the variable named by `--api-key-env`. The profile never sets the destination. Use `base_url` in the user config, `HANU_BASE_URL` or `--base-url`. Hanu preserves proxy paths and appends `/chat/completions` once.

```sh
hanu model list --offline -c id -c api -c profile
hanu probe --model deepseek-flash --base-url https://api.deepseek.com --api-key-env DEEPSEEK_API_KEY
hanu probe --model glm-5.4 --base-url https://api.z.ai/api/paas/v4 --api-key-env GLM_API_KEY
hanu probe --model kimi-k3 --base-url https://api.moonshot.ai/v1 --api-key-env MOONSHOT_API_KEY
```

Chat uses SSE for `transport: "auto"` or `"sse"`. `"ws"` and `store: true` cause `InvalidConfig`. DeepSeek and GLM explicitly enable thinking. Kimi’s thinking mode is always on. Hanu omits `thinking` and requests up to 16,384 output tokens. The Kimi probe reports cache writes as `writes`. Use `--effort low|high|max` (default `high`). `hanu model show ID` shows the profile and its source.

**Chat reasoning is stored in plaintext** under the session's `blobs/` directory. Hanu omits private reasoning when switching APIs, endpoints or models. Notes and edited rows can replay without reasoning. Chat does not support Advisor background tasks: `/bg` returns `TaskUnavailable`. If the selected history contains background results, resume on Responses or rewind before those results.

### Claude via Anthropic Messages

Set the endpoint and key variable in your **user** `config.json`:

```json
{
  "base_url": "https://api.anthropic.com",
  "api_key_env": "ANTHROPIC_API_KEY",
  "model": "claude-sonnet-5-5"
}
```

In `models.json` beside it, select `messages` without a `profile`:

```json
{
  "version": 1,
  "models": {
    "claude-sonnet-5-5": {"api": "messages"},
    "claude-opus-5-5": {"api": "messages"}
  }
}
```

Export `ANTHROPIC_API_KEY` in your shell. From your project, run `hanu probe`. Look for `sse PASS: api=messages` and token counts, including cache writes. Then try `hanu -p 'Run pwd and report the directory.'` and `hanu -c -p 'Which directory was that?'`.

Messages requires SSE (`auto` or `sse`) and `store:false`. It uses adaptive thinking with `--effort low|medium|high|xhigh|max` (default `medium`). **Hanu stores thinking text in plaintext** in the session's `blobs/` directory. On resume it replays signed blocks unchanged only for the original API, endpoint and model.

### Pricing and usage

Add `price` to the model entry in `models.json`. Replace these example rates with your own in USD per million tokens. Use nonnegative decimals without exponents and at most nine fractional digits, excluding trailing zeros. A project `price` replaces the entire user price for that model. Check the rates with `hanu model show ID` or `hanu model list -c id -c price`.

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

Input includes cache reads and writes. `cached` counts reads only. Without `cached_input`, reads cost the same as ordinary input. For 10 input tokens including 3 reads and 2 writes, plus 7 output tokens, the example rates give `5×4 + 3×1 + 2×5 + 7×8 = 89` µUSD. Hanu rounds the sum once per attempt.

The meter and `/context` show `?` for unknown cost and `$0` for known zero. If the provider omits reads, Hanu estimates the cost with zero reads and adds a `~` prefix.

If a Kimi response omits `prompt_tokens_details.cache_write_tokens`, Hanu counts zero writes. Moonshot reports writes only for models that bill them, so if it ever drops the field after a real write, the shown cost is a lower bound. A hard cost cap still requires `price.cache_write` at startup.

In the TUI, `/usage` (or `/cost`) opens a panel with three tabs. Session shows this session's cost, cache hit rate and tokens from the meter. Agents lists this session's workers from the same ledger as `hanu usage --agents`, with a total; `r` reads it again. Stats covers every session on this machine: a 52-week activity heatmap, then sessions, active days and per-model tokens, cost and share; `r` switches between all time, 7 days and 30 days. A model without a price shows `—` and a note to set one.

### Themes

The TUI ships with four built-in themes: `main` (default), `moon`, `dawn` (Rosé Pine) and light `mist`. Select one via `hanu --theme dawn`, `HANU_THEME`, or `"theme": "dawn"`. Custom JSON palettes can be placed at `~/.config/hanu/themes/<name>.json` and reloaded live with `/theme <name>`.

## Contributing

This repository does not accept pull requests from outside contributors. Report bugs and suggestions in issues.

[Architecture & Design](docs/en/DESIGN.md) · [AGPL-3.0-only](LICENSE)
