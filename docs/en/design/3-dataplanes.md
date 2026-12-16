## 3. L1: Four Independent I/O Dataplanes (`hanu_store` · `hanu_provider` · `hanu_exec` · `hanu_mcp`)

### 3.1 `hanu_store`: Content-Addressed Storage & Crash-Consistent Durability

- The project key is the SHA-256 of the launch directory's canonical absolute path (64 lowercase hex characters). Neither the Git branch nor the current Bash cwd affects the key.
- Sessions live at `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`. If `XDG_DATA_HOME` is missing or relative, use `.local/share` under an absolute `HOME`. Without either absolute root, session creation and resume fail with `MissingDataHome`.
- Run `--resume` and `hanu session …` from the original launch directory or pass `-C DIR` first. Hanu enters `DIR` before reading config, the prompt or sessions.

```text
<sid>/
├── session.jsonl                  # Single writer; checksummed node batches and optional turn_files records
├── name                           # Optional display name from -n, written once at creation
├── meta.json                      # Atomic publication of head, branches, epoch, context_hash, intents, pending_bg & telemetry
├── working/context.jsonl          # Closed projection; during execution points to epoch draft edit-<epoch>.jsonl
├── working/context.jsonl.rejected # Most recently preserved rejected draft
├── working/todo.md                # The model's plan ($HANU_TODO_FILE), read by the TUI only
├── working/task-<epoch>-<call>-<nonce>/{state,staging}.json   # Ephemeral handoff, ignored on recovery
├── handoff/<nonce>-t<turn>.{json,md}  # Host export per stopped turn
├── handoff/<nonce>-note.md            # Optional model note per run
├── agents/<parent_run>/<child_run>.json  # latest usage per worker process
├── artifacts/bg/<epoch>-<sha256(id)>.log
├── blobs/<sha256>                 # Shared by edit baselines and private replay blobs
└── artifacts/<epoch>-<sha256(call_id)>.log
```

Always propagate write and sync errors on `session.jsonl`, `meta.json` and `working/context.jsonl`. Removing retired `edit-<epoch>.jsonl` files and saving `working/context.jsonl.rejected` are best-effort. Never delete directories recursively for either operation. Failures cannot block publication or recovery, or invalidate published state.

**Turn files.** The store syncs the final foreground batch and publishes its head in `meta.json`. Only after `Report.published` does the owner append and sync one optional `turn_files` record per turn. Its `head` is the session node ID, not Git HEAD. A crash before append leaves no record, not a clean result.

- Only this record has `nodes:[]`. Its `hash` is the lowercase SHA-256 of compact JSON `{"turn_files":{…}}`. Node batches hash just the node array.
- Fields: `head`, `state`, nullable `reason`, `truncated` and `files`. Each file has a worktree-relative `path`, `status` (`A`, `M`, `D`, `T` or `unknown`) and nullable `added`, `deleted` and `reason`.
- Sort by path bytes. Omit hunks. Keep complete entries up to 200 files and 64 KiB per encoded record. Mark a partial list with `truncated`.
- Clean turns have `state:"ok"`, `truncated:false` and `files:[]`. The `unavailable` and `not_git` states give a reason instead of changes.
- Readers verify the hash, limits, strict path order and previously published foreground boundary. Reject a second record for the same head. During journal ingestion the session indexes each verified record by location and whole-line digest. `Session.turnFiles` reads one head's record and accepts only those exact bytes. Payloads stay on disk and frontends never rescan the journal.
- Annotations never advance `record_tip`, add batch boundaries or affect projection or usage. If an append fails, the store truncates to the previous offset and syncs. Failed repair requires recovery. The runtime warns without retrying commands or changing the turn outcome.

**Launch environment and Git**

The launch fingerprint includes `PATH` and `HOME` but excludes terminal, pane, window and connection variables such as `TERM`, `TMUX_PANE`, `WINDOWID`, `DISPLAY`, `SSH_TTY`, `SSH_CONNECTION`, `SSH_AUTH_SOCK` and `MOSH_*`. Resumed commands inherit their current values unless the shell delta overrides them.

On creation or resume, Hanu probes Git once in the launch directory. This applies to TUI and headless launches, including `-c`, `--resume` and `/resume` relaunches. Turns and directory changes never refresh these fields. `meta.json` keeps only the latest Git values:

- `git_branch`: latest launch's short branch name. `git symbolic-ref` works before the first commit. A detached HEAD gives an empty branch.
- `git_worktree` and `git_common_dir`: absolute worktree root and absolute Git directory shared by the repository's worktrees. `git rev-parse` reads these independently of the branch, even with detached HEAD.
- Git commands share a 2-second deadline. Each can return up to 64 KiB. At the deadline, Hanu sends `SIGKILL` before reaping any remaining command, so ignoring `SIGTERM` cannot stall the probe. Failed lookups leave the affected fields empty and launch continues.
- `hanu session list -c git_branch` selects the saved Git branch. `hanu session show SID` and `hanu session export SID -f json` include all three fields. The `branch` column and the branch beside cwd in the TUI header and footer show the conversation branch selected by `/branch`.

**Recovery and background registration**

- `meta.json` tracks `status`, `turn_count`, `usage` (including `cost_microusd`), `context_edits` and `cwd`. `session_init` holds the initial model name. Recovery validates the log, published boundary and environment fingerprint before truncating a partial trailing line and rebuilding projection and telemetry for the selected lineage.
- Hanu checks new private replay blobs at commit and verifies the selected blobs when it builds a full replay ([§2.2](2-model.md#22-layered-context-closed-history-materialization-invariant-fixing-the-open-call_id-race)). Recovery does not read those blobs. If one is missing or corrupt, you can still resume the session and rewind to a point before the affected turn.
- Journals whose `model_turn` records lack `model` fail checksum verification. On `RecordHashMismatch`, `--resume` warns of possible damage or an older Hanu journal and suggests a new session.
- A registration batch publishes up to four `pending_bg` records atomically with `head` before spawn. Each entry records the slot, ID, origin epoch/head/branch, timeout, `command_sha256` and cancel marker. The one-line preview stays in memory. Ordinary commits never clear background tasks. With a closed `head` and no active Guard or foreground intent, commit background-only results in slot order and clear the corresponding entries in the same publication.

**Forks.** `hanu --resume SID --fork` creates a session from published history. `-c --fork` chooses the newest complete session here, even if running, skipping copies without published metadata. Neither form writes to the source or takes its journal lock. Pending foreground intents, `pending_bg` or unknown effects prevent a fork. Settle them in the source or check external effects before using `/ack-effects` there.

1. Before creating the directory, check the launch fingerprint as on resume. Read `meta.json` once for the snapshot. Verify every batch through `record_tip`, even if `head` is earlier.
2. Briefly lock the source directory in shared mode to pin the file end. The annotation writer holds the exclusive directory lock through append and sync or rollback. After the tip, include complete annotations until the next node batch, unparseable line or pinned end. Without a watermark, copy through the last complete line. Never copy a torn tail or Git scratch files.
3. Keep all branch heads, selected branch and head, epoch, `context_hash`, `record_tip` and `unpublished`. Hard-link immutable blobs when possible, otherwise copy them. Verify their hashes. Without a baseline blob, rebuild the baseline from history.
4. Copy archives referenced on every branch and check their sizes. The TUI can open the copies. The checksummed journal stays unchanged, so earlier foreground `[archive: /abs/...]` paths shown to the model still point to the source. Deleting it breaks those paths even though copies remain.
5. Skip `working/`, including `working/todo.md`. Verify the copy before normal recovery, which rebuilds `working/context.jsonl` from selected history. The fork inherits lineage usage. Run limits count only this process and its workers, so leave the original run's `agents/` ledger behind.

- The fork gets a new SID and `prompt_cache_key`. `-n` and `--session-id` name the new session. Probe Git for this launch instead of copying Git fields. Record `fork: {"session":"SID"}` in the new `meta.json`. Session show and JSON export report this source SID in `forked_from` even after resume. Sessions created without `--fork` report `null`.
- If copying, recovery or frontend startup fails, remove only the directory created for the fork. Report the cause and session ID, with one `start_error` under `--json-events`. After startup, even a failed turn leaves a resumable fork.

**Both sessions edit the same files.** With `-C DIR`, compare the nearest ancestors containing a `.git` file or directory, starting at the original cwd and at `DIR`. If the original has a worktree and the roots differ, exit `2` without searching other projects. Export a handoff with `hanu session export SID -f md` and start a new session there.

**Session commands**

- `hanu session log <sid>` needs only the project path, not model or retry config or credentials. It reads `meta.json`, scans and verifies the log sequentially through published `head`, then prints the root-to-head chain as JSONL. This is not O(1). It never repairs tails, edits drafts or takes a write lock.
- `hanu session list`, `show` and `export` read the same files without a lock, config or credentials. Check each journal line against its own record hash. Report failures by line number in `incomplete` and keep reading. `complete` is true exactly when recovery would accept the session. A torn tail appears in `incomplete` but leaves `complete` true because recovery drops it. Unreadable `meta.json` appears as `meta_error`.
- `list` orders sessions by newest published node `ts_ms`. Without a turn, use journal modification time because `meta.json` has no timestamp.
- `export` reports status, launch path, head, published lineage commands and exit codes, usage and last answer without a model call. JSON is deterministic. `-f md` produces Markdown.
- JSON export includes verified `turn_files` in `changed_files` from root to selected head, without running Git. Bad lines never hide later valid records. Markdown and `session log` omit these annotations.
- `hanu session rm` and `prune --older DURATION` hold the same exclusive journal lock as a running session from check through deletion. Never delete a running session or a directory without a journal (still starting). `prune` checks only valid session ID directories and rereads activity under lock.
- `-n NAME` writes up to 64 printable bytes without leading or trailing spaces to `name`. `/rename` uses the same rule. `--session-id ID` uses the `--resume` ID rule for a new session. Neither naming option changes `session.jsonl` or `meta.json`.
- `session show`, `session log`, `session export` and handoffs never expand private replay blobs or print private reasoning. Hanu never previews it. Only public summaries enter `ModelTurn.reasoning_summary`. Chat leaves it empty.

**Headless handoffs** use the same verified lineage and JSON/Markdown rules. Publish each file atomically with mode `0600`. Add the resume command, starting head, stop reason, crossed limits, process spend, elapsed time and optional note.

Handoff `changed_files` covers the whole run independently. After `start`, check Git status in the background to mark preexisting paths. Include dirty paths at the end and, if HEAD moved, paths in the commit diff. Keep up to 200 complete paths. Set `changed_files.truncated` above 200 paths or 64 KiB of Git output. Probe failure or a non-Git directory gives `changed_files:null` with `changed_files_error`. Neither probe nor export failure changes the turn outcome or exit code.

### 3.2 `hanu_provider`: API Codecs, WS Segmentation & Retries

L3 passes the catalog selection to `transport.zig`. This L1 module alone selects the codec, endpoint path and transport. It owns connections, keeps proxy paths, strips trailing `/responses` or `/chat/completions` suffixes and appends the selected path once. Both APIs use Bearer authentication and refuse redirects. Before allocating retries, Chat maps `auto` and `sse` to SSE and rejects `ws` or `store:true` with `InvalidConfig`.

**SSE frames.** `wire_sse.Frames.next` returns `{event?, data}`. Skip an initial UTF-8 BOM, comments and blank keep-alives. Accept LF, CRLF and CR. A blank line ends a frame. With at least one `data` field, return the last event name and the data values joined by LF. Pass `[DONE]` through as data.

- Responses reads the event type from JSON, ignoring the SSE name. `[DONE]` before a terminal event means disconnect, not success.
- Chat requires a successful finish and a usage report before `[DONE]`. One finish may seal several calls. Drain all ready previews before reading the next frame. Only `[DONE]` authorizes dispatch.
- DeepSeek and GLM can complete with invalid reports. For Kimi, any invalid report (for example, reads plus writes exceeding input) rejects an otherwise successful finish before Bash. Charge the latest valid report or mark cost unknown if all reports are invalid.

Kimi can send usage with `choices:[]` between finish and `[DONE]`. Prefer root `usage`, then choice 0. `prompt_tokens` includes reads and writes. `completion_tokens` includes reasoning. Chat accepts `prompt_tokens_details.cached_tokens`, root `cached_tokens` and `prompt_cache_hit_tokens`. All supplied read counts must agree. If present, `prompt_cache_miss_tokens` must equal input minus reads (zero reads if absent). For writes use `prompt_tokens_details.cache_write_tokens` per [Moonshot’s caching guide](https://platform.moonshot.ai/docs/guide/context-caching.md). Moonshot reports writes only for models that bill them, so an omitted count means zero. If it ever omits a real write, cost is a lower bound. Other supported profiles count zero writes.

**Replay and segment boundaries.** Only Responses uses `previous_response_id`, WS segment clocks and the session ID as `prompt_cache_key`. Keep transport fields out of L0. `Link.roll` and `Budget.failed` in `segment.zig` make pure decisions.

Publishing background results resets the link immediately, before notifying observers. Chat rejects any selected `background_result` locally with `BackgroundReplayUnsupported` before sending or spending an attempt. Responses performs a full replay on the next request:

- Resolve references through the lineage authorization table. Send them only as `developer` items with a fixed caution and bounded metadata (`<= 1024 B` each). Never send commands, raw branch names, cwd or output in these items. Actual user messages follow history.
- Auto-wake sends only closed history, `messages=[]` and no WS `previous_response_id`. SSE has the same semantics. Never invent user or note rows. If the provider rejects `developer`, report an explicit error and disarm auto-wake without retrying under another role.

| Segment Roll Trigger | Condition | Next Request |
|---|---|---|
| User message boundary | Segment age ≥ `ws_soft_ttl_s` (default `2700 s`) or idle ≥ `ws_idle_ttl_s` (default `480 s`) | New WS, full replay |
| Tool boundary | Segment age ≥ `min(ws_soft_ttl_s + 480, 3300)` (default `3180 s`) | Wait for active Bash to return, then roll before sending; never interrupts a running tool |
| Prefix change | Accepted context edit, head change, or explicit `/segment` | Clear old prefix; replay from selected head |
| Peer lost state | `websocket_connection_limit_reached` / `previous_response_not_found` | Reconnect and full replay under shared budget; even with HTTP 400, handle as state loss rather than WS unsupported |

**Retries and I/O**

- During an `auto` WS upgrade handshake, fall back to SSE within the same request budget on plain `400/404/426/501` or 3 consecutive transient handshake failures. These include EOF before response headers and truncated headers. Explicit `ws` never silently switches.
- For HTTP POST, plain `400` and `401/403/404/422` fail immediately without fallback. The named state-loss exceptions still apply. Never retry invalid headers, TLS initialization errors or certificate failures as transient disconnects.
- After SSE success headers or a WS request send, abort as a disconnect after `300 s` without decoded API progress. Only that progress resets the deadline, not SSE comments, blank lines or WS Ping/Pong. Cancellation is immediate. This timeout is independent of turn duration and inter-request `ws_idle_ttl_s`.
- Retry drops before first content, timeouts, HTTP `408/429/500/502/503/504/529`, known transient stream errors such as `server_error` and WS closes `1001/1006/1011/1012/1013`. Even on Responses, a transient code no longer makes an unlisted HTTP status such as `402` or `409` retryable. WS state loss remains an exception. Chat never interprets WS recovery codes.
- Text, private reasoning and tool data all count as content. By default retry mid-stream drops and the listed WS closes unless the current response has an open side effect. Responses runs tools only after `response.completed`, so dropped responses have run none. Earlier calls and results stay committed. Use the same `retry.max_attempts` and backoff. Set `retry.retry_on_midstream_drop` to `false` to keep the partial response as `incomplete` instead.
- `max_attempts` includes the initial attempt. Compute `ms = min(max_delay_ms, initial_delay_ms × backoff_factor^(attempt−1))`. Use integer Full Jitter in `[0, ms]`. With `respect_retry_after`, apply `Retry-After` as a floor capped at `max_delay_ms`. Stay `.working` and show attempt count, reason and countdown above the editor. Cancel or `/retry off` ends the wait immediately.
- One dedicated task services WS reads and writes even while Bash runs. Send Ping every `25 s`, answer Ping with Pong and try to flush a Close reply before reporting disconnect. SSE always sends full history independently of the WS prefix.

### 3.3 `hanu_exec`: Real `bash -c` + Host-Managed `ShellSnapshot` (Design C) & Bounded Sink

The only tool is `bash(command: string, timeout_s?: int [1..86400, default 120], cwd?: string, description?: string)`. Only `command` is required. The model can describe it in 5–10 words in active voice. Reject non-string descriptions. Never execute the description. Replaceable L1 contract: `(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`.

**Shell transaction**

1. Remove the parent key variable, worker key source, `HANU_WORKER_KEY`, `HANU_API_KEY_ENV`, `HANU_CONTEXT_FILE`, `HANU_TODO_FILE`, `HANU_NOTE_FILE`, `HANU_TASK_*`, `HANU_AGENT_*`, `HANU_MAX_*`, `HANU_TIMEOUT` and `HANU_HARD_LIMITS` from `base_env`. Remove both default and configured AA key variables before computing the version 2 fingerprint. For version 1 recovery, compute the legacy hash before removing the AA variables. Bash never receives them.
2. Combine `base_env` and `snapshot.env_delta` per call, excluding those names. Add host context, task, todo and note paths only for foreground calls. If configured, give both foreground and background calls `HANU_API_KEY_ENV=HANU_WORKER_KEY` and the worker secret in `HANU_WORKER_KEY`.
3. `spawn` uses native `chdir` and `execve`. It runs `bash -c` with `chdir(effective_cwd)`, `setpgid(0, 0)` and `stdin = /dev/null`. Using a non-login shell prevents `bash -lc` from overwriting `.venv` `PATH`. An explicit `cwd` applies to one invocation.
4. The wrapper silently probes the resolved absolute `env -0`. If unsupported, fail explicitly with exit `126` before running the command. Otherwise install one `EXIT` trap. Normal completion (`builtin exit "$?"`), early `exit` and `set -e` all write `pwd -P` and `env -0` to a host-private temp fd without affecting `stdout`, `stderr` or `$?`.
5. Filter private keys and transient variables (`PWD`, `SHLVL`, `HANU_*`, `HC_*`, `REX_*`) to form `env_delta` (at most `64 KiB` and `512` entries). Commit only valid captures on normal exit, even non-zero. Timeout or cancellation keeps the previous snapshot. Timeout and `Esc` use `SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`.

**Background tasks.** Each task freezes the effective environment from before the registering Bash call and that call's effective `cwd`. Each has a separate PGID, timeout, cancellation flag and snapshot. Tasks receive no foreground host paths or parent credentials, capture no exports and change neither main shell nor OSC state. Archive exclusively from byte 0 (`0700` directory, `0600` file). On write error or truncation set `log_incomplete` and keep draining. This is not a filesystem sandbox.

**Foreground output.** Hanu drains `stdout` and `stderr` into one collector in observation order. Above `16 KiB` or `200` lines, flush prior bytes and stream subsequent raw bytes to `artifacts/<epoch>-<sha256(call_id)>.log`. Never use model IDs as path components. Successful archives are byte-exact. On write failure keep draining and set `log_incomplete`.

Insert a separator with the omitted byte count only when bytes are missing between head and tail. Replace invalid UTF-8, including split code points, only in model head/tail strings and UI previews so wire JSON strings stay valid.

**Worktree snapshots**

- `exec/turn_diff` pins Git HEAD separately at each endpoint and rechecks it before returning. A private repository reads source objects via `alternates`. Git status uses an index copy with the original mtime. A fresh index starts at HEAD and overlays only dirty worktree bytes, including nonignored untracked files and symlink text. Include concurrent edits and commits. Count a rename as deletion plus addition. Exclude submodules and nested repositories. Handoff keeps its own direct Git probe.
- Use launch PATH, ignore inherited `GIT_*` variables and disable hooks, fsmonitor, paging and automatic maintenance. The private repository runs no user filters, external diff or textconv. If Git conversion may make a cached blob differ from checkout, mark only that path `unknown` with reason `Git conversion`. Ordinary LF edits retain counts under `text=auto` or `text eol=lf`. Keep directories under `/tmp/hanu-diff-<uid>` owner-only, lock them during use and remove them after capture.

### 3.4 `hanu_mcp`: MCP tools over stdio

Only L3 `hanu mcp` commands use this module. The runtime has no MCP dependency. `Command.list` and `Command.call` each start one server as the user in its own process group, without a sandbox. Run an absolute executable with literal arguments in `/` without a shell. A missing executable returns `SpawnFailed` on Linux and macOS. Pass only `PATH`, `HOME` and explicit bindings. Discard stderr and exchange one UTF-8 JSON-RPC 2.0 message per line.

- Send `server/discover` with `2026-07-28` metadata. On a non-modern RPC error, send `initialize` once on the same child. If still waiting after `3 s`, process buffered lines before sending `initialize` and leave discovery open. Answer `ping` at any time. The first valid result wins, even late discovery. Modern errors `-32020` through `-32022` stop negotiation.
- Require the tools capability. For `2025-03-26`, `2025-06-18` or `2025-11-25`, send `notifications/initialized` before using tools.
- Follow opaque cursors, including `""`, until absent or null. Skip names outside `[A-Za-z0-9_.-]{1,128}`. Count them toward the list limit but never call them. Reject duplicate callable names and incomplete lists. Preserve input schemas.
- For calls, validate one JSON object before spawn. Preserve typed content and distinguish `isError` from RPC failures. June and November add resource links and structured objects. Modern results require `resultType: complete` and allow any structured JSON value. Never fetch references or act on server instructions.
- On timeout or cancellation, try to send `notifications/cancelled` for the outstanding request, never for `initialize`. Close stdin and wait up to `250 ms` for exit. If still running, send SIGTERM to the process group and wait up to `500 ms` more. On server exit or grace expiry, immediately send SIGKILL to the group before reaping the server. This stops remaining descendants before group ID reuse.
