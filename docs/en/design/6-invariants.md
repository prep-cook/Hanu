# 6. Limits and invariants

## 6.1 Resource limits

| Module | Resource | Bound | At the boundary |
|---|---|---|---|
| L0 `feedback` | Batch-end `cwd` (including leading space) / rejection diagnostic body | `256 B` each | Use `cwd=?` if the escaped path overflows. Fall back to a short error code for diagnostics. |
| L2 `engine` | Mailbox / steering | `256` events / `16` messages | Drop previews to reserve space for control and worker-exit events. Reject steering with a notice when full. |
| Worker ledger | Reports per parent scan / file size | `256` / `4 KiB` | Read regular files without following symlinks. Invalid, oversized or unreadable reports make the sum unknown. On scan overflow, warn and set `ledger_truncated:true` in limit events and handoffs. Use the subtotal for soft limits. Treat it as unknown for hard limits. |
| L3 headless JSON | Stdin lines / pending FIFO | `256 KiB` per line, `64 KiB` decoded user text / `16` lines plus one lookahead | Reject oversized input with a diagnostic. When full, hold the next non-cancel line without dropping it. |
| L3 TUI | Click targets | 2 buffers per TTY, 256 entries each, at most 32 B per entry | Allocate once. On overflow discard all targets for that frame and cancel the press. Keys, scrolling and text selection still work. |
| L3 TUI | Transcript layout | 3 viewports and 1 shared layout per `View` | Keep one copy of each document. Remeasure rows after another surface overwrites them. Fullscreen uses the existing chat viewport. |
| L3 TUI | Config text field | One line, `256 B` per catalog field, `4096 B` for other public fields or `8192 B` masked | Reject multiline or oversized input before staging. Wipe masked buffers on discard, replacement, tab switch, save and terminal handback, including suspension and shutdown. Reject pasted controls and malformed UTF-8 rather than normalizing them. |
| L3 TUI | Model picker | Up to 6 visible models and 1 effort line | Scroll by model. Clip text at grapheme boundaries. Refuse confirmation when the selection, rates or action keys cannot fit. |
| L3 config | Local model choices | `1,024` IDs per catalog plus launch and live IDs. At most `2,050` rows, `256 B` per ID | Merge exact IDs, sort by bytes and copy public rows. Config reuses one array for the full and provider-specific pickers. The runtime reserves one ID buffer before any save. |
| L3 config | Extra headers | `64` names, `8192 B` per name and value combined | Compare names without regard to ASCII case. Reject reserved names before staging. |
| L3 `config` | Credentials file / key | `128 KiB` / `1`–`8192` visible ASCII bytes | Reject oversized reads and writes. Never include key bytes in diagnostics. |
| L3 startup | Held log lines | `16` lines of `4224 B` | Allow a full `4096 B` HTTP destination. Count dropped lines. |
| L3 heartbeat | Quiet interval / line | `1 s`–`1 h` / `256 B` | Skip stale turns, busy locks, buffered output or a failed zero-time `POLLOUT` check. Make one raw write without retry or descriptor mode change. |
| Headless handoff | Commands / paths / Git probe / note | Latest 200 / 200 / 64 KiB and 2 s each / 32 KiB | Report `commands_omitted` and `truncated`. Cut notes at a UTF-8 boundary and append `[truncated]`. |
| L2 auto-wake | Logical requests per human cycle, independent of run limits | `background.auto_limit` (default `0`, unlimited), 1 coalesced hint | When non-zero, the last allowed request may close authorized tools. At the limit, reject new auto `watch` and pause (`Auto paused N/M · send a message`). For batches without follow-up, clear the WS prefix and replay on the next human turn. |
| **L2 background slots** | Checked 32-bit indices and counts throughout | Ordinary slots 0–65,535. Only adopted processes can overflow into `u32` slots starting at 65,536. No wait queue. Unallocated slots cost 0 bytes, free indices 4 bytes each excluding allocator slack. | Count reserved, running, cancelling and ready or joined but unsettled tasks once each. Revoking a reservation frees it immediately. OS process or descriptor limits can cause earlier launch failure. Report the cause in the result. |
| **L1 task handoff** | Watch / operations / staging | UTF-8 command up to 4,096 bytes, required `--timeout-s` (1–86400). Watches and cancels share 16 operations per call and 64 per batch. Staging is capped at `64 KiB`. | `state.json` allows 256 envelope bytes plus 320 per slot including archive progress, at most 32,736,256 bytes. Reject excess before publication. |
| **Background policy** | Occupied slots / descriptor reserve | `background.max_tasks` defaults to `0`, watch ceiling 65,536 / 64 descriptors | Check occupancy, not the largest slot, at fold, reservation and publication. Refuse immediately with `max_tasks` naming the setting or ceiling. Lowering the limit preserves existing history. |
| **L1 watch startup** | Peak additional descriptors / notice index | Linux 6, macOS 4 / 384 bytes per start, 1,024 per result | Archive directories close before spawn. Count the archive, null device, one output pipe and Linux exec error pipe. |
| **L1 background storage** | `meta.json` / closed projection / journal record | 60,766,208 bytes (8 MiB excluding pending entries plus 512 bytes per entry including separators) / `8 MiB` (reserve 82 bytes per pending ID) / `64 MiB` (settle at most 65,536 results per batch in slot order) | The projection allows at most 102,300 pending IDs, fewer with history. Enforce both metadata bounds on cancellation and acknowledgment too. Leave room for journal framing. Reject overflow before mutation. |
| L2 `engine` | Turn scan / mailbox receipt | One capture worker and one owned result | If the baseline still runs at first tool dispatch or close, report `scan incomplete`. Before another turn or navigation, cancel unfinished work on its original head. Reap before reuse and drain after output on shutdown. |
| L1 `exec/turn_diff` | Per endpoint / Git stdout / dirty paths / dirty data | `2 s` on the awake clock / `64 KiB` per command / `1,024` / `16 MiB` | Count paths in Git status and bytes read from them. Partial status, timeout, excess paths or bytes, Git errors and races make the snapshot unavailable. Hash up to 512 scratch files per batch. |
| L1 `exec/turn_diff` | Baseline paths absent from the final status | Up to `1,024` paths / `16 MiB` within the end scan deadline | Reuse unchanged blobs without reading them. Reserve the original size for each recheck, separate from dirty data. If a file grows beyond the remaining space, list it as `unknown`. |
| L1 `exec/turn_diff` | File size / patch / total patches / list | `1 MiB` per side / `64 KiB` / `256 KiB` / `200` files. Raw and encoded metadata each have a `64 KiB` limit. | Compare oversized dirty files by size, modification time and executable bit. Mark changes `unknown`. Omit large or binary content. Keep counts on patch overflow and only complete entries on list overflow. |
| L1 `exec/sink` | Foreground buffer, not process RSS | Fixed `48 KiB` = `4 KiB` head + `12 KiB` tail + `32 KiB` preview ring | Above `16 KiB` or `200` lines try to archive raw bytes. Count mailbox UTF-8 preview copies separately. |
| L1 `exec/archive` | One writer per task | `16 KiB` read buffer. Defaults: `5 GiB` per task and `20 GiB` across live tasks. | Count reservations and saved bytes, not historical files. |
| L1 `exec/bash` | Timeout / candidate `env_delta` | Default `120 s`, max `86400 s` / `64 KiB`, `512` entries | On timeout or cancel: `SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`. Discard an overflowing delta in full and keep the previous snapshot. |
| L3 `tui` | Clock format at startup | One `/usr/bin/locale t_fmt` query, `200 ms` read timeout, `1 KiB` each for stdout and stderr | Use a 24-hour clock if the query fails. Never query during paint. |
| L3 `mcp` | Formatted stdout | `4 MiB` | Buffer before printing. Reject overflow without partial JSON. SIGINT and SIGTERM trigger cleanup. |
| L3 config | `mcp_servers` | `64 KiB` per config file, `16` servers | Require distinct names matching `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. Reject invalid definitions before contact. |
| L1 `mcp` | Arguments / line / command stdout / nesting / list | `64 KiB` / `1 MiB` / `4 MiB` / `128` levels / `32` pages and `256` tools | Reject overflow, invalid UTF-8 and malformed base64. Never truncate JSON. |
| MCP | Monotonic deadline | `30 s` for `ls` and `show`, `60 s` for `call` | Share one deadline across servers, including spawn and negotiation. Progress never extends it. [Cancel and reap](3-dataplanes.md#34-mcp-over-stdio-hanu_mcp). |
| L1 `provider` | Reported model ID | `256 B` | Keep the last valid ID in the response. C0, DEL, C1 and Unicode bidirectional controls make an ID invalid. Ignore invalid IDs and values containing the request key or a nonempty extra header value. Never truncate an ID. |
| L1 `provider` | Error message | `200 B` after escaping controls | Keep only JSON `error.message` or the first line of a non-JSON body. Before escaping or truncating HTTP, SSE or WebSocket errors, replace the request key (environment or saved) and each nonempty extra header value with `[redacted]`. Keep UTF-8 characters, escapes and redaction markers intact. Never append request data or headers. |
| L1 `provider` | Bash `description` | `160 B` | Collapse runs of controls and whitespace to one space. Trim and cut at a UTF-8 boundary. Omit empty descriptions. |
| L1 `provider` | Provider streams | `1 MiB` per SSE line and per event payload; `16 MiB` of payloads per stream; `1,024` output items. Kimi requests at most `16,384` output tokens. Messages uses the model’s configured `max_tokens` or `16,384` if unset. Messages allows at most 128 nesting levels per block. | Overflow is a protocol error. Count LF separators between SSE `data` fields in payload size. |
| L1 `provider` | Retries | `max_attempts <= 64`, `max_delay_ms <= 300000` | See [§3.2](3-dataplanes.md#retries-and-io) for fallback and backoff. |
| L1 `store/stats` | Serialized JSON cache including metadata | `16 MiB` | Check size before decoding. Evict whole sessions oldest journal mtime first. Measure the remaining JSON before allocating the write buffer. Verify evicted journals again on the next open. |
| L1 `store` | Draft and final closed projection | `8 MiB` | Preserve only the bounded read prefix of an oversized draft in `.rejected`. See [§2.2](2-model.md#22-closed-history) for rollback. |
| L3 `config` | Skills index, not scan time | `64` entries / `160` codepoints each | Sort and deduplicate. `hanu skill list` warns on truncation. |

## 6.2 Recovery and side effects

### Unknown effects

A pending foreground intent or unowned `pending_bg` after a crash means `EffectsUnknown`. Block sends, head changes and reruns. Never infer completion from staging, unpublished lines, PIDs or logs. `start` reports `unknown_effects` / `unknown_bg` and `auto_rerun:false`.
- Include every unowned pending ID in `unknown_bg`. A blocked turn reports `effects_unknown:true` and exits `4` if last. Even on a live source, `--fork` refuses pending or unknown effects.

Before metadata publication, even a synced handover leaves the original intent unresolved. When `/ack-effects` or a live rollback clears intents without publishing results, the same metadata write moves their IDs to `retired_call_ids`. Reject those IDs throughout the session.

After publication, the receipt and pending ID survive a tool-batch rollback. Reject reuse of the call ID on that lineage, even after `/ack-effects`. A terminal batch removes its pending entries atomically.

Check external processes and the workspace before `/ack-effects`. Acknowledgment clears both kinds of uncertainty, advances the epoch, keeps `head` and reverts nothing. Never settle published results twice.

### Process and persistence boundaries

- At startup raise soft `RLIMIT_NOFILE` to hard without changing hard. Bash children inherit the new soft limit. If the kernel refuses, find the highest permitted value, reread and report the actual limit. Workers share the session directory and serialize the descriptor check, archive open and Bash launch. Unknown capacity or fewer than 64 free descriptors at projected peak prevents launch. The published ID settles as `spawn_failed` with `cause` `fd_headroom` and a diagnostic listing limit, use, need and reserve. Foreground and background Bash both use `std.process.spawn`. If it fails, the task settles as `spawn_failed` with the Zig error name (for example, `SystemResources`) as the cause and no exit code. Hanu does not retry the launch or stop other tasks.
- Only the parent writes the archive. Never hold the mailbox lock during pipe or disk I/O. Never wait for another task to release space.
- Keep at most one Stats snapshot per open settings panel. Derive both views from it. Limit the Models chart to three series of 52 days and Stats clipboard text to 1 MiB before base64 encoding. Destroy results for a closed or replaced panel, even if another settings panel has opened.
- Publish Stats only in the private cache directory. Write a `0600` temporary file, sync it, rename it over the cache and sync the directory. On failure or cancellation before rename, remove the temporary file and keep the old cache. Cache failures do not invalidate totals. Propagate cancellation.
- V0 allows autonomous background daemons. If a child leaves the PGID explicitly, for example via `setsid`, reap only descendants still in the group, never unrelated host processes.
- Rewind only `EventTree`, `working/context.jsonl`, `ShellSnapshot` and the WS chain. Warn in the picker that Git and workspace files stay unchanged.
- A `cook-router` restart or `store: false` cache eviction cannot erase the local `WorkingSnapshot` or `blobs/`. [Full replay](3-dataplanes.md#replay-and-segment-boundaries) requires valid private references.
- Hard run limits allow no extra model turn. The last attempt can exceed the cap before usage arrives. Limits are best-effort and subject to tampering. Enforce strict budgets at the gateway.
- Reject gateway catalog strings that contain the request key or a nonempty extra header value before caching or displaying them. Artificial Analysis receives only its own environment key, never gateway headers.
- Remove the gateway and worker source variables and `HANU_EXTRA_HEADERS` from the Bash environment and snapshots. Compare the worker key with the resolved parent key, including a saved key. Nested workers use environment credentials only and never delegate again. Bash and MCP programs running as the user can still read the plaintext file.
- If the user sets a worker key, every Bash command can read it. Environment filtering is not a sandbox. A Bash child can still read the parent's environment via `/proc/<pid>/environ` on Linux or `ps` on macOS. If the model copies the worker key to another exported variable, the session records it in `env_delta`.
- Never retry a lost `tools/call` reply. Mark `effects_unknown` in the command diagnostic. Report RPC errors on stderr by server, method and numeric code, never the peer's message or data.
- The reserve cannot guarantee launch. Settle only the failed task. Missing evidence after spawn still requires `EffectsUnknown`.

| # | Failure | Rule |
|---|---|---|
| 12 | Terminal left in raw mode or on the alternate screen | Use one [teardown](5.2-tui.md#terminal-lifecycle) on exit, SIGTERM, SIGHUP, `Ctrl+Z` and before a `/resume` relaunch. Run it before shutdown joins, ignore write errors and never restore the line discipline twice. Erase only the active alternate grid on fullscreen exit. On panic, try to restore the primary screen, visible cursor and line discipline. SIGKILL and a terminal already gone are not covered. |
