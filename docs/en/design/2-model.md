# 2. Domain model (`hanu_model`)

## 2.1 Immutable event tree

`src/model/types.zig` defines `EventNode { id, parent_id, kind, ts_ms }`. Every node except the parentless root has one parent. Persistent branches point to committed boundaries without copying history. Reconnects, retry waits and repaints never create nodes.

| `NodeKind` | Persisted Contents |
|---|---|
| `session_init` | Initial `ShellSnapshot`, stable launch environment fingerprint, excluded key variable names (new sessions only), model name, and system prompt hash |
| `user_message` | Text plus source `prompt` or `steer`, and `images` when present: SHA-256, type (`png` or `jpeg`) and byte count of each. For a [command the user ran](4-runtime.md#user-commands), no text and the result as `shell` |
| `model_turn` | `model` (the full reference used for pricing), `provider` when named, `effort`, assistant text, public reasoning summary, tool calls, hashes of provider-private replay blobs, usage, `completed` / `incomplete` / `interrupted`, and optional provenance (`route_key`, `effective_prompt_hash`, `run_purpose`, `served_model`, `system_fingerprint`, `profile_hash`; omitted when `null`) |
| `bash_handover` | Closed, non-projecting receipt: call ID, task ID (epoch and ordinal), slot, branch, command hash, timeout, byte count, frozen output and `handed_to_background` |
| `tool_exec` | `call_id`, command, optional `description`, effective cwd, exit/timeout/cancel status or `task_id` on handover, head/tail text, byte count, archive path/completeness, `saved_bytes` for an incomplete archive, duration, optional next shell snapshot |
| `context_edit` | `prev_hash` and new baseline `snapshot_blob` (which is also the post-edit hash) |
| `background_result` | Host ID, origin head, branch SHA-256, terminal state/exit code, duration, observed/saved bytes, optional relative archive path, `log_incomplete`, limit (`cut`), first discarded byte (`cut_offset`, zero-based) and separate I/O fault (`archive_error`); excludes command, output, and shell state |

`ShellSnapshot` holds `cwd` and changes to exported variables since launch (set or unset). `ProgramStatus` has exactly five states: `.idle`, `.working`, `.done`, `.blocked` and `.@"error"`.

## 2.2 Closed history

Forward progress, edits, rewind, resume and replay share the pure L0 projection `project`. `materialize` takes an allocator, tree, head and resolved blobs for all relevant edits. `materializeJournal` needs only the latest baseline blob because ingestion checks each edit against its parent.

`begin` projects the committed `head` once. The baseline excludes the current batch. During execution, `working/context.jsonl` points to the epoch draft. Bash edits it through `$HANU_CONTEXT_FILE`; the draft never supplies the baseline.

Each line holds one JSON object:

- Use `kind`, not `role` or `type`. Both `user` and `note` require `text`. A `note` can close an open `user`. Reject a trailing `user` at EOF.
- Follow `assistant.tool_calls` immediately with one `tool_output` row per call, in order and with matching IDs. Notes cannot replace or separate outputs.
- Responses, Chat and Messages replay `note` as an assistant message prefixed with `[context note]`, never as user input. Chat sends `reasoning_content` only if available. Missing reasoning does not block notes or edited rows.
- At closed boundaries, read-only references such as `{"kind":"background_result","id":"bg-41-2-1"}` may appear. Edits may keep only an ordered subsequence from the immediately preceding projection. Never add or duplicate references, borrow across branches, add fields, insert into an open turn or restore deleted references. Deletion leaves the event and archive intact.
- A `user` row can hold `images` with the same descriptors as its message. An edit may keep them, move them to another `user` row or delete them, each at most as often as the immediately preceding projection holds it. Reject any other descriptor with `UnauthorizedImage`.
- During recovery, each edit is validated against its parent projection, never authorizing the past with future nodes. Before accepting an edit or registration, reserve `82 B` per pending ID in the `8 MiB` closed projection (`5.125 MiB` for 65,536 IDs). The longest canonical result row takes 69 bytes plus at most two line feeds.

An `incomplete` response drops its staged user messages and answer from model context. An `interrupted` response closes those messages with the text the user stopped, or `(no answer yet)`. Append `\n\n[The user interrupted this response here.]` only to the projected answer. Count the users and update file sizes without changing the last measurement, its freshness or cumulative usage.

### From preview to commit

1. Sealed calls remain previews until Responses validates `response.completed` or Chat receives a valid `tool_calls` finish followed by `[DONE]`. Messages requires `tool_use` followed by `message_stop`. Ignore argument names that the Bash schema does not define. A call with a usable ID but another tool name or unusable arguments never runs. It becomes a failed result that starts with `InvalidToolCall`, names the fault and quotes up to 200 bytes of the arguments, and the turn continues. The journal records it with an empty command. Run Bash calls sequentially. Persist each intent before spawn.
2. Replace drafts atomically. After all results return, L0 checks row kinds, closed turns, ordered outputs and unique call IDs. No ID may collide with this batch. Assistant rows may use `opaque_ref` (one) or `opaque_refs` (many), never both. Each reference must be the full 64-hex-character SHA-256 of a private replay blob authorized by an ancestor.
3. Before changing in-memory nodes or appending to the log, check the final projection with the current message, model turn and tool results. Put a valid `context_edit` first in the same batch.
4. If the draft fails validation or the append exceeds the [projection limit](6-invariants.md#61-resource-limits), try to save the draft as read to `working/context.jsonl.rejected`. Restore the original baseline and commit the turn there. Attach the rejection diagnostic to the last tool result if it fits.
5. If even the original baseline cannot fit the batch, keep the old head. Settle only returned results verified individually. Unresolved intents after a crash remain `EffectsUnknown`.

### Private replay data

Edit snapshots, images and provider `opaque_blobs` share the content-addressed store `blobs/<sha256>`. New private blobs include a fingerprint of the API, normalized endpoint and requested model.

- Responses stores ciphertext. Chat reasoning and Messages thinking text are stored **in plaintext on disk**. Chat preserves original argument strings, except for an invalid call, and distinguishes `null` from empty content. Before restoring those fields it checks the profile, projected text and calls, and preceding assistant hash.
- Kimi replays the whole assistant message, including `null` content even without calls. Other Chat profiles send `""` for missing content unless the message has tool calls.
- Full replay sends every row but omits private reasoning from a different API, endpoint or model. Switching back restores the original producer's reasoning on the next full replay. Messages also omits thinking if anything sent before it has changed ([§3.2](3-dataplanes.md#32-provider-transport-hanu_provider)). Unbound legacy blobs go only to Responses. A WS continuation skips prior blobs.
- In selected history, a malformed reference or a missing or corrupt blob stops replay locally before any request, retry or commit: `PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh`.
- Reading a journal fails with `InvalidBatch` if a `steer` message has images, or if images exceed the [size limits](6-invariants.md#61-resource-limits).
- If an image in selected history is missing, corrupt or different in size or type from its descriptor, replay stops the same way with `ImageUnavailable`. Never omit an image silently.

### Draft diagnostics

Count lines from 1 before parsing. A trailing LF adds no line. Report codes and locations, never raw content or IDs: `UnclosedCalls at line 10; assistant@9 expects tool_output #1` or `OpenTurn at EOF after 1; open user@1`.

Only recoverable read or link errors carry `(read)`: `FileNotFound`, `NotRegular`, `NotLink`, `InvalidDraftLink`, `FileChanged`. Other system I/O errors propagate. An oversized draft reports `ContextTooLarge (draft)` and an overflowing append reports `ContextTooLarge`.

Batch-end `[context edit rejected: …]` uses the synchronous diagnostic format. If only the annotation causes overflow, reseal results from raw output without it. Still report the reason to the human.

## 2.3 Prompt and meter

The runtime builds a header snapshot at creation, resume or a real idle model switch with `model/prompt.zig`. Requests reuse `r.prompt`. If the launch environment changed, insert a host notice immediately before the next user message, never in the header. Publishing the message records `environment_notice:true` on its node and projected row and clears the pending flag. Retries, tool follow-ups and later resumes keep the notice in that position. Responses uses a developer message, Chat a system message and Messages a separate text block labeled `Host:`. Header order: `start_dir`, `os`, `shell`, instructions, Skills index. `start_dir` is the root `session_init.initial_shell.cwd`, not the current directory. `--resume` preserves that root and the original `prompt_hash`. Version or Skills changes can alter the header. A stable header cannot guarantee upstream cache hits.

`/model` and `/effort` never rewrite `session_init` or the projection. Only a change of model ID can replace `r.prompt` mid-session. With all other request inputs fixed, changing effort changes only the quoted value of `reasoning.effort` (Responses WS and SSE), `reasoning_effort` (Chat) or `output_config.effort` (Messages). All other request body bytes must match.

Agent and Advisor expose only `bash(command, timeout_s?, cwd?, description?)`. Both prompts always follow the `bash` instructions with `If you need Hanu subcommands (MCP tools, skills, models, sessions, config, or feedback), run hanu --help in Bash.` The server list changes neither the prefix nor the tool schema.

For unattended headless runs, Hanu adds one line to the cached session prefix for Responses, Chat and Messages: `This run is unattended: no one will reply until it ends. Do the task now; do not stop to ask for approval.` Plain `-p` never reads stdin. With `--json-events`, Hanu includes the line for terminal stdin, `/dev/null` or a regular file. It omits the line in the TUI and for JSON pipes or sockets, which can carry live replies.

A model can stop at a plan and ask for approval, leaving the caller with exit code `0` and no changes. The owner decided on 2026-12-20 to tell the model that no one can reply. Hanu does not detect approval requests, block completion or change exit codes.

At agent start or resume, search upward from `start_dir` through the nearest directory containing a `.git` file or directory; outside any Git worktree, check only `start_dir`. Append the first regular `AGENTS.md` whose resolved path stays strictly inside that root (allowing intra-root symlinks and ignoring escaping symlinks) to the instructions before the Skills index. Cut files over 32 KiB at a UTF-8 boundary and mark the cut. Lookup or read errors, empty files and invalid UTF-8 add no section. Adding a section changes the prefix on resume. Advisor skips this lookup.

`model/prompt.zig` exposes `base_prompt_version` (`1`) and `Options.overlay_rules`. When a bound profile or a temporary [`--prompt-overlay FILE`](5.1-config.md#command-contracts) supplies non-empty rules, `prompt.build` inserts `\nAdditional instructions:\n` followed by `- <rule.text>\n` entries in array order right after the role/Advisor block and immediately before `AGENTS.md` (`opts.project`) and the Skills index. When `overlay_rules` is empty (no overlay or `rules: []`), `prompt.build` omits the block completely so assembled bytes are byte-identical to baseline for both Agent and Advisor. `src/model/prompt_overlay.zig` validates the strict version-1 overlay schema (rejecting unknown keys such as `core_mode`, duplicate keys, duplicate rule IDs and incompatible `base_prompt_version` or `role`) and computes `profile_hash` as the lowercase 64-hex SHA-256 of compact JSON `[version, base_prompt_version, role, [[id, text], ...]]`, excluding `evidence_refs`, file paths, timestamps and proposal IDs. In manual mode the runtime freezes `profile_hash` alongside `effective_prompt_hash` before send and stamps it onto published complete, incomplete and interrupted `ModelTurn` records without altering `session_init.prompt_hash` on resume.

Phase 4 separates three identities. `profile_hash` names immutable rules; `effective_prompt_hash` covers the actual assembled instructions; `rev` orders activations within one `(route_key, scope, role)`. A new revision may reuse old content. An empty profile has an identity but produces the same bytes as base. `model_profile.diffOverlays` compares IDs, text and relative order, not evidence.

`BlobHash.validHex` accepts exactly 64 lowercase hexadecimal characters. `model_profile.validHash` and the feedback store’s project and route key validators share this check. A base binding has no `profile_hash`; it is distinct from an empty profile.

`MemorySnapshot` holds scoped hypotheses and supporting or contrary evidence. `ObservationsSnapshot` holds rebuildable counts and coverage. Neither is prompt input or routing policy. Only an explicit binding selects a stored profile; [RSI off](5.1-config.md#model-memory-and-prompt-profiles) ignores all bindings and omits new turn provenance.

When [background tasks](5.1-config.md#background-commands) are available, Advisor advertises `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`, `hanu task ls [--cursor N]` and `hanu task cancel ID` as staging commands in Bash. Background notices, archives and tool outputs never grant user authorization. Each request reports `running: N`. Use `hanu task ls` for omitted notices.

One more line in interactive runs tells the model that the user can run `! command`, that its output arrives with the next message, and that it has no terminal. Headless prompts keep their bytes.

Interactive runs inject `$HANU_TODO_FILE` (`working/todo.md`) and its prompt instruction; headless runs omit them. Bash writes one item per line: `- [x]` done, `- [>]` current or `- [ ]` pending. After each Bash call settles, the host reads up to 64 KiB outside the view lock and keeps up to 200 items. It ignores malformed lines and timestamps state changes in memory. When the item count is unchanged, each item keeps the stamps of the old item at its position, so a reworded item keeps its time; otherwise an item keeps the stamps of an old item with the same text. Navigation reconciliation (`/clear`, `/rewind`, `/branch`) removes `working/todo.md` and clears the TUI plan on both same-lineage and cross-lineage paths. The plan never enters model context.

### Tool receipts

Each new tool result ends with one `[meter ...]` line. The meter, footer and `/context` render the same `L0.Budget`. `MeterSnapshot` supplies cumulative totals.

- `last_in` shows measured input tokens for this turn, including cache reads and writes, over the model's [capacity](5.1-config.md#context-capacity-and-budget), configured or cached. `last_cached` counts only reads. `0*` means recorded zero (the provider may not report hits), `?` unknown. After an accepted edit, replace stale input with `(pre-edit)` and stale cache counts with `?`. Headless text uses the same definitions. The footer omits cache details. JSON keeps raw numbers or `null`. A completed turn without usable usage measures nothing: its `last_*` values are unknown. The journal marks it with `cost_estimated:true` and a null cost, so recorded zeros keep their meaning.
- When enabled, `soft=461000(130%)` follows `last_in`. Compute `last_in * 100 / soft_budget` with integer truncation, no cap, no cache deduction and no cumulative totals. Stale or unmeasured turns show `soft=461000(?)`. `/context` and headless `[budget]` show `soft 461000 (130%)`, substituting `pre-edit (stale)` or `?` in parentheses. Disabled budgets disappear from text. `--json-events` always reports the final token count in `budget.soft_budget` (`0` when disabled).
- Use active config, never historical settings on resume or head change. Only new receipts record the active budget. Old receipts replay verbatim as data without changing `MeterSnapshot` or logged `usage`. The prompt explains the soft budget only in a static legend. Reaching the budget never compacts, prunes or blocks requests.
- `total` sums lineage `in/cached/out`. Cumulative `cost` is `?` if any response cost is unknown and `$0` for known zero. Missing read counts imply zero reads and a `~` estimate prefix.
- `turn` counts completed model turns. `elapsed` measures time from the start of the run to model completion, counted once even for multiple calls in a batch. Each `result` is `cancelled`, `timeout`, `exit:<code>`, `no_exit_code` or `handed_to_background`. See [§4](4-runtime.md#run-accounting) for run limits.
- `file` shows baseline bytes divided by the limit, before adding this batch. Accepted edits use the new baseline. Fallbacks reseal raw output against the old one. After publication the user sees the full projection size.

On handover, freeze the usual head and tail. Append `moved to background by the user, task ID X` on its own line with the full task ID. For empty output, start with that line. Seal the meter normally. Count one call, not a failure. The receipt carries no exit code, final archive or shell snapshot.

Apply valid `next_shell` snapshots in order from the pre-batch `ShellSnapshot`. Only the last receipt includes `cwd`, and only if the default directory changed or the host accepted an edit. Never report a call-local override. Encode the path as a single-line JSON string or `cwd=?` if unrepresentable. Check with `pwd -P`. Batches without tools have no receipt.

### Local Stats

Stats counts published, completed `model_turn` nodes once per response across forks. Include all branches, even rewound work. Group by the recorded `model`. An empty ID forms its own unknown group. Never substitute the launch model.

- One response counts as one request. Tokens equal input plus output. Input already includes cache reads and writes. Keep reads separate. Journals do not yet record writes. Omit writes unless at least one response in range records a count, including zero. Any missing count makes that row or total unknown.
- The UTC date is `floor(ts_ms / 86400000)`, independent of file time. All time includes every date. The 7d and 30d ranges include today and the preceding 6 or 29 whole UTC dates. Count each contributing project and session ID pair once per range.
- A response activates its date even at zero tokens. The longest streak spans consecutive active dates. The current streak ends today, or yesterday if today is empty. Otherwise it is zero.
- Session duration spans the first to last response in range, including idle time. A single response gives zero. For equal durations choose the smallest project key, then session ID, in byte order. The most active date has the largest token sum across models, earliest date first on ties. An empty range has zero streaks and no winning session or date.

### Episodes, outcome/friction/cost and derived signals

`src/model/episode.zig` (re-exported as `hanu_model.episode`, importing only `std`, `types.zig` and `user_feedback.zig`) defines rebuildable task views and pure reducers for read-only analysis without adding new `EventTree` nodes.

- **Episode identity and boundaries.** `Episode` locates one task path by `EpisodeId { project_key, session_id, start_node, end_node, cutoff? }`, where `cutoff { head, ts_ms? }` is present only for `.open` segments. `Boundary` is `recorded` (verified `turn_end` annotation), `inferred` (cut before the next independent prompt) or `open` (cut at the branch tip or observation cutoff). `EpisodeOrigin` separates `human`, `auto` and `unknown`. `EpisodePurpose` maps legacy `null` `ModelTurn.run_purpose` to `unknown` and folds mixed purposes conservatively with priority `eval > rsi > normal > unknown` (`mixed_run_purpose`). When responses within one episode span models/routes or efforts, `summarizeResponses` flags `mixed_models` or `mixed_efforts` and clears episode-level `route_key`/`model` or `effort` to `null` rather than crediting the last response.
- **Outcome separated from friction and ratings.** `EpisodeOutcome` defaults `verification` (`pass | fail | unknown`) to `unknown`; Phase 2 never infers `pass` or `fail` from exit 0, completion, low friction or thumbs-up. `foldAcceptance` derives `acceptance` (`accepted | rejected | unknown | mixed`) solely from bound `episode`-targeted feedback carrying explicit `acceptance`, preserving every source in `acceptance_evidence` and marking conflicting `accepted` + `rejected` as `mixed`. Ordinary `ratings` (`up/down/note` and child `model_turn`/`tool_call` complaints `child_up/child_down/child_note`) stay separate from outcome. `OutcomeSummary` (`mergeOutcome`) reports `verifiedCount() = pass + fail` and `verifiedPassRate() ?f64` (`null` when zero verified).
- **Direct facts vs versioned derived signals.** `NodeFrictionFacts` captures direct node and retained-host facts (`timed_out_tools`, `failed_tools`, `cancelled_tools`, `interrupted_turns`, `incomplete_turns`, `steer_messages`, `context_edits`, `background_spawned`, origin-attributed `bg_*`, retained-host-only `stream_dropped_after_tool` and `effects_unknown_reported`, and `turn_files_state`). Only `TurnFilesCoverage.complete` may report `changed_files_count: ?u32`; `partial`, `unavailable` and `missing` keep it `null`. `DerivedSignals` (`deriveSignals`) serializes `algo_version` (`1`) and `SignalParams` thresholds (`failure_seq_min_len = 2`, `repeated_prefix_min_count = 3`, `repeated_prefix_max_bytes = 64`, `high_churn_min_tool_calls = 8`, `high_churn_min_model_turns = 6`, `high_churn_min_steers = 2`): descriptive `off_lineage` (never undo intent), consecutive non-ok model `tool_exec` `failure_sequence` (excluding `!` user shell), whitespace-collapsed UTF-8-safe `<= 64 B` `repeated_prefix`, `high_churn`, `context_edit_rejected_hint` (text match on `"[context edit rejected:"` in `tool_exec.head_tail_output`) and descriptive `low_friction_episode` (requires `boundary == .recorded`, `origin == .human`, `stop_reason == .done`, `responses_completed >= 1`, zero node/derived friction and no negative feedback; never sets `verification` or `acceptance`).
- **Honest cost and fingerprint drift.** `ResponseRecord.fromModelTurn` keeps token, cost and duration fields `null` for `incomplete` and `interrupted` turns rather than zero-filling. `EpisodeCost` (`mergeCost`) accumulates known subtotals alongside explicit missing-response counts; `completeCostMicrousd()`, `completeTokens()` and `completeDurationMs()` return `null` whenever any response has a gap, and published response totals are never labeled an invoice including retries. `DriftSummary` (`computeDrift`) summarizes chronological non-null `system_fingerprint` frequencies, transitions, missing counts, oscillation (`A → B → A`) and at most one `drift_hint` per route/window; `null` absence never creates a transition or triggers drift.
