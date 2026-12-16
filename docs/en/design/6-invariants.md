## 6. Module Contracts, Bounded Resources & Negative-Space Audit (Hard Invariants)

> Any PR changing any capacity, budget, or phase below must update this table in the same commit.

### 6.1 Compile-Time Bounded Resource Contracts

| Module | Resource | Compile-Time Constant / Default Upper Bound | Saturation / Overflow Behavior |
|---|---|---|---|
| **L0 `feedback`** | Batch-end `cwd` field (incl. leading space) / rejection diagnostic body | `256 B` each | Falls back to `cwd=?` if escaped path overflows; diagnostic falls back to short error code |
| **L2 `engine`** | Mailbox / Steering | `256` events / `16` messages | Drops previews to reserve room for control and worker-exit events; full Steering rejects with notice |
| **Worker ledger** | Reports per scan / file size | `256` / `4 KiB` | Read regular files without following symlinks. Invalid, oversized or unreadable reports make the sum unknown. Above 256 reports per parent run, warn and set `ledger_truncated:true` in limit events and handoffs. Soft limits use the subtotal; hard limits treat it as unknown. |
| **L3 headless JSON** | Stdin lines / pending FIFO | `256 KiB` per line, `64 KiB` decoded user text / `16` lines plus one lookahead | Rejects oversized input with a diagnostic; a full FIFO holds the next non-cancel line without dropping it |
| **L3 heartbeat** | Quiet interval / line | `1 s`–`1 h` / `256 B` | Skip stale turns, busy locks, buffered output or a failed zero-time `POLLOUT` check. One raw write, no retry or descriptor mode change. |
| **Headless handoff** | Commands / paths / Git probe / note | Latest 200 / 200 / 64 KiB and 2 s each / 32 KiB | Report `commands_omitted` and `truncated`. Cut notes at a UTF-8 boundary and append `[truncated]`. |
| **L2 auto-wake** | Logical requests per human cycle, independent of run limits | At most 1 coalesced hint, 3 rapid-exit timestamps | 6th request may close authorized tools, but 6/6 or tripped breaker rejects new auto `watch`; unfollowed batches clear WS prefix and replay on next human turn |
| **L2 background slots** | Reserved + active + unsettled `<= 4`, no wait queue | Command UTF-8 `<= 4096 B`, required `--timeout-s` (`1..86400`); `<= 16` ops/call, `<= 64`/batch, state/staging `<= 8/64 KiB` | Reserves `128 B` projection space per item; `<= 64 MiB` per archive (`256 MiB` concurrent max); 4 collector payloads = `192 KiB` (`240 KiB` incl. foreground), excluding snapshots, stacks, and historical archives |
| **L2 `engine`** | Turn scan / mailbox receipt | One capture worker and one owned result | A baseline still running at first tool dispatch or close yields `scan incomplete`. Before another turn or navigation, cancel unfinished work on its original head. Reap before reuse and drain after output on shutdown. |
| **L1 `exec/turn_diff`** | Per endpoint / Git stdout / dirty paths / dirty data | `2 s` on the awake clock / `64 KiB` per command / `1,024` / `16 MiB` | Reject partial status. Timeout, excess paths or bytes, Git errors and races make the snapshot unavailable. Hash up to 512 scratch files per batch. |
| **L1 `exec/turn_diff`** | File size / patch / total patches / list | `1 MiB` per side / `64 KiB` / `256 KiB` / `200` files and `64 KiB` each for raw and encoded metadata | Compare oversized dirty files by size, modification time and executable bit. Mark changes `unknown`. Omit content for large or binary files. Keep counts on patch overflow and only complete entries on list overflow. |
| **L3 TUI turn files** | Folded files / rows per file / copied hunks | `5` files and `5` wrapped rows; all in `Ctrl+O` / the L1 patch bounds above | Paths escape controls; hunks drop escapes and SGR. Restored turns show journaled headers, never hunks. |
| **L1 `exec/sink`** | Collector payload (not process RSS) | `48 KiB` = 4 KiB head + 12 KiB tail + 32 KiB preview | Beyond `16 KiB` or `200` lines best-effort archives raw bytes; mailbox UTF-8 preview copies counted separately |
| **L1 `exec/bash`** | Timeout / candidate `env_delta` | Default `120 s`, max `86400 s` / `64 KiB`, `512` entries | Timeout/cancel sends `SIGTERM(-pgid)`, escalates to `SIGKILL` and reaps; delta overflow **discards the entire candidate snapshot**, keeping the previous one without truncation |
| **L3 `mcp`** | Formatted stdout / deadline | `4 MiB` / `30 s` for `ls` and `show`, `60 s` for `call` | Buffer before printing. Reject overflow without partial JSON. Share one deadline across servers. SIGINT and SIGTERM trigger [§3.4](3-dataplanes.md#34-hanu_mcp-mcp-tools-over-stdio) cleanup. |
| **L3 config** | `mcp_servers` | `64 KiB` per config file, `16` servers | Require distinct names matching `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. Reject invalid definitions before contact. |
| **L1 `mcp`** | Arguments / line / command stdout / nesting / list | `64 KiB` / `1 MiB` / `4 MiB` / `128` levels / `32` pages and `256` tools | Reject overflow, invalid UTF-8 and malformed base64. Never truncate JSON. |
| **L1 `mcp`** | Monotonic command deadline | List `30 s`, call `60 s`, including spawn and negotiation | Progress never extends the deadline. Cancel and reap ([§3.4](3-dataplanes.md#34-hanu_mcp-mcp-tools-over-stdio)). |
| **L1 `provider`** | Bash `description` | `160 B` | Collapse runs of control characters and whitespace to one space, trim, and cut at a UTF-8 boundary. Omit empty descriptions. |
| **L1 `provider`** | Responses over SSE and WS, Chat over SSE | Kimi requests at most `16,384` output tokens. `1 MiB` per SSE line and per event payload, `16 MiB` of payloads per stream, `1,024` output items | Reject oversized input as a protocol error. SSE payload size includes the LF separators between `data` fields. |
| **L1 `provider`** | WS soft/hard/idle/ping; retries | Defaults `45m/53m/8m/25s`; `max_attempts <= 64` (default `11`), `max_delay_ms <= 300000` (default `60000`) | Rolls segments at request boundaries only; handshake fallback, backoff, and fail-fast rules in [§3.2](3-dataplanes.md#32-hanu_provider-api-codecs-ws-segmentation--retries) |
| **L1 `store`** | Draft & final closed projection | `8 MiB` | Rejected drafts saved to `.rejected` (oversize drafts keep bounded read prefix); if original baseline + turn cannot fit, head does not advance ([§2.2](2-model.md#22-layered-context-closed-history-materialization-invariant-fixing-the-open-call_id-race)) |
| **L3 `config`** | Skills index (not scan time limit) | `64` entries / `160` codepoints each | Sorted, deduplicated; `hanu skill list` warns on truncation |

### 6.2 Explicit Negative-Space Checklist

| # | Bypass / Boundary Scenario | Closure Policy |
|---|---|---|
| 0 | Pending foreground intent or unowned `pending_bg` after crash | `--fork` refuses pending or unknown effects, even on a live source. `EffectsUnknown` blocks sending, head changes, and reruns; never guesses final state from staging, unpublished lines, PIDs, or logs. `start` reports `unknown_effects` / `unknown_bg` and `auto_rerun:false`. A blocked turn reports `effects_unknown:true` and exits `4` if it is the last turn. After verifying external processes and workspace, `/ack-effects` clears both, advances epoch, leaves `head` untouched, and reverts nothing. Published results never double-settle. |
| 1 | Child explicitly leaves PGID via `setsid` etc. | V0 allows autonomous background daemons; PGID reaping covers all descendants that did not detach, never killing unrelated host processes. |
| 2 | `/rewind` does not revert workspace Git/files | Rewinds only `EventTree`, `working/context.jsonl`, `ShellSnapshot`, and WS chain; picker explicitly warns workspace files are untouched. |
| 3 | WS/SSE mid-stream drop (after partial text/args) | With `retry_on_midstream_drop = true` (default), discard only the partial response and retry within budget, even after earlier tool rounds. If retries are disabled, attempts run out or the WS close code is not retryable, commit `model_turn(status = .incomplete)`. |
| 4 | `cook-router` restart / `store: false` cache eviction | L0+L1 hold complete `WorkingSnapshot` and `blobs/`; `previous_response_not_found` opens a fresh segment and replays in full within budget if the selected private refs pass the checks in [§2.2](2-model.md#22-layered-context-closed-history-materialization-invariant-fixing-the-open-call_id-race). |
| 5 | Model corrupts `working/context.jsonl` or orphans a `call_id` | Validated strictly on closed history; failure preserves `.rejected`, rolls back to prior baseline, and returns diagnostics for self-correction. |
| 6 | Command overwrites/clears `EXIT` trap or uses `exec` to bypass capture | No secondary normal-exit capture; incomplete capture retains prior valid `ShellSnapshot` without polluting `$?` or output. |
| 7 | Non-exported local shell variables/functions do not persist across turns | Persists only `cwd` and exported env vars (`export`/`PATH`/`.venv`), preventing completion functions from bloating snapshots. |
| 8 | Attempting to replenish auto-budget via restart, fork, rewind, local controls, or edited history | Forks preserve the auto-budget and breaker. Counters and latches never move with lineage. Authorization is never reconstructed from history, turn count, or idle state; startup and `--resume` start disarmed. `/cancel`, `/segment`, navigation, exit, and terminal provider errors clear hints and disarm; read-only controls (`/bg`, `/theme`, `/retry`, `/ack-effects`) never replenish budget. |
| 9 | Hard run limits | No extra model turn. The last attempt may exceed the cap before usage arrives. Limits are best-effort, not tamper-proof. Enforce strict budgets at the gateway. |
| 10 | Worker credentials | The user chooses a separate secret. Every Bash command can read it. Environment filtering is not a sandbox. A Bash child can still read the parent’s environment through `/proc/<pid>/environ` on Linux or `ps` on macOS. If the model copies the worker key into another exported variable, the session records that value in `env_delta`. |
| 11 | Lost `tools/call` reply | Never retry. Mark `effects_unknown` in the command diagnostic. RPC errors expose the method and code, not the peer’s message or data. |

---

