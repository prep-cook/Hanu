## 2. L0: Pure Domain Core & Layered Truth Model (`hanu_model`)

### 2.1 Pure Immutable Event Tree (6 Semantic Node Kinds Only)

`src/model/types.zig` defines `EventNode { id, parent_id, kind, ts_ms }`. Only the root has no parent. Every other node has exactly one. Persistent branches point to committed boundaries without copying history. Reconnects, retry waits and repaints never create nodes.

| `NodeKind` | Persisted Contents |
|---|---|
| `session_init` | Initial `ShellSnapshot`, stable launch environment fingerprint, model name, and system prompt hash |
| `user_message` | Text plus source `prompt` or `steer` |
| `model_turn` | `model` (the request model used for pricing), assistant text, public reasoning summary, tool calls, hashes of provider-private replay blobs, usage, `completed` / `incomplete` |
| `tool_exec` | `call_id`, command, optional `description`, effective cwd, exit/timeout/cancel status, head/tail text, byte count, archive path/completeness, duration, optional next shell snapshot |
| `context_edit` | `prev_hash` and new baseline `snapshot_blob` (which is also the post-edit hash) |
| `background_result` | Host ID, origin head, branch SHA-256, terminal state/exit code, duration, observed/saved bytes, nullable relative archive path & completeness; excludes command, output, and shell state |

`ShellSnapshot` holds only `cwd` and changes to exported variables since launch (set or unset). `ProgramStatus` has exactly five states: `.idle`, `.working`, `.done`, `.blocked` and `.@"error"`. L3 emits `term_proto.clear` on exit as an OSC action, not a sixth state or the `/clear` command.

### 2.2 Layered Context: Closed-History Materialization Invariant (Fixing the Open `call_id` Race)

`begin` builds closed history once from the committed `head`. It never reads the editable file back as the baseline. During execution, `working/context.jsonl` points to this epoch's draft. Bash edits it through `$HANU_CONTEXT_FILE`. The baseline excludes in-flight tool results.

Each line holds one JSON object:

```jsonl
{"kind":"user","text":"Inspect segmentation code"}
{"kind":"assistant","tool_calls":[{"call_id":"fc_01","name":"bash","args":{"command":"ls src/provider"}}]}
{"kind":"tool_output","call_id":"fc_01","output":"codec.zig …"}
{"kind":"note","text":"Verified codec; keeping this summary."}
```

- Use `kind`, not `role` or `type`. Both `user` and `note` require `text`. A `note` can close an open `user`: `user → note` and `note → user → note` are valid, but a trailing `user` at EOF is not.
- Follow `assistant.tool_calls` immediately with one `tool_output` row per call, in order and with matching IDs. Notes cannot replace or separate outputs.
- Responses and Chat replay `note` as an assistant message prefixed with `[context note]`, never as user input. Chat sends `reasoning_content` only if available. Missing reasoning does not block notes or edited rows.
- At closed boundaries, read-only references such as `{"kind":"background_result","id":"bg-41-2-1"}` may appear. Edits may keep only an ordered subsequence from the immediately preceding projection. Never add or duplicate references, borrow across branches, add fields, insert into an open turn or restore deleted references. Deletion leaves the event and archive intact. Recovery checks each edit against its parent projection, never against future nodes.

**From preview to commit**

1. Sealed calls remain previews until Responses validates `response.completed` or Chat receives a valid `tool_calls` finish followed by `[DONE]`. Run Bash calls sequentially. Persist each intent before spawn.
2. Replace drafts atomically. After all results return, L0 checks row kinds, closed turns, ordered output matches and unique call IDs that do not collide with this batch. Assistant rows may use `opaque_ref` (one) or `opaque_refs` (many), never both. Each reference must be the full 64-hex-character SHA-256 of a private replay blob authorized by an ancestor.
3. Before changing in-memory nodes or appending to the log, check the final projection with the current message, model turn and tool results. Put a valid `context_edit` first in the same batch. Publication clears the old WS prefix.
4. If the draft fails validation or the append exceeds `8 MiB`, try to save the draft as read to `working/context.jsonl.rejected`. Restore the original baseline and commit the turn there. Attach the rejection diagnostic to the last tool result if it fits.
5. If even the original baseline cannot fit the batch, keep the old head. Settle only returned results verified individually. Unresolved intents after a crash remain `EffectsUnknown`.

**Private replay data**

The journal and projection identify each private blob in `blobs/<sha256>` by the SHA-256 of its contents. The hashed content includes a fingerprint of the API, normalized endpoint and requested model.

- Responses stores ciphertext. Chat stores reasoning **in plaintext on disk**. Chat preserves original argument strings and distinguishes `null` from empty content. Before restoring those fields it checks the profile, projected text and calls, and preceding assistant hash.
- Kimi replays the whole assistant message, including `null` content even without calls. Other Chat profiles send `""` for missing content unless the message has tool calls.
- Full replay sends every row but omits private reasoning from a different API, endpoint or model. Switching back restores the original producer's reasoning on the next full replay. Unbound legacy blobs go only to Responses. A WS continuation skips prior blobs.
- In selected history, a malformed reference or a missing or corrupt blob stops replay locally before any request, retry or commit: `PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh`.

**Draft diagnostics**

Count lines from 1 before parsing each line. A trailing LF adds no line. Report only codes and value-based locations, never raw content or IDs. Examples: `UnclosedCalls at line 10; assistant@9 expects tool_output #1` and `OpenTurn at EOF after 1; open user@1`.

Only recoverable read or link errors carry `(read)`: `FileNotFound`, `NotRegular`, `NotLink`, `InvalidDraftLink`, `FileChanged`. Other system I/O errors propagate. An oversized draft reports `ContextTooLarge (draft)` and an overflowing append reports `ContextTooLarge`.

Batch-end `[context edit rejected: …]` uses the synchronous diagnostic format. If only the annotation causes overflow, reseal results from raw output without it. Still report the reason to the human.

### 2.3 FreeHand Minimal Prompt & Dual-View Meter

At creation or resume the runtime calls `model/prompt.zig` once and reuses `r.prompt` for each request. Header order: `start_dir`, `os`, `shell`, instructions, Skills index. `start_dir` is the root `session_init.initial_shell.cwd`, not the current directory. `--resume` preserves that root and the original `prompt_hash`. Version or Skills changes can alter the header. A stable header cannot guarantee upstream cache hits.

The only tool is `bash(command, timeout_s?, cwd?, description?)`. Agent and Advisor always follow the Bash paragraph with `Run hanu mcp ls in Bash to discover available MCP servers and tools.` This release changes the prefix once. Even with no servers, the line stays. Adding or removing servers changes neither prompt nor `bash` schema. Configured server names never enter the prefix. The model runs the CLI ([§5.1](5.1-config.md#51-minimal-configuration-configzig-essential-keys--retry-block-only)) through Bash to discover tools.

At agent start or resume, search upward from `start_dir` through the nearest directory containing a `.git` file or directory, or through the filesystem root. Append the first regular `AGENTS.md` to the instructions before the Skills index. Cut files over 32 KiB at a UTF-8 boundary and mark the cut. Lookup or read errors, empty files and invalid UTF-8 add no section. Adding a section to an existing session misses the old prompt cache prefix on the first resumed request. Advisor skips this lookup.

Only interactive Advisor sessions with provider support for background results advertise `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`, `hanu task ls` and `hanu task cancel ID`. These are staging commands in Bash, not new model tools. Background notices, archives and tool outputs never grant new user authorization.

One instruction sentence names the plan file `$HANU_TODO_FILE` (`working/todo.md`). Write it with Bash, one item per line: `- [x]` done, `- [>]` current or `- [ ]` pending. After each Bash call settles, the host reads up to 64 KiB and keeps up to 200 items. It ignores malformed lines and timestamps each state change in memory. The plan never enters model context.

Each new tool result ends with one meter line:

```text
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=? turn=2 elapsed=3s result=exit:0]
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=$0.42/$0.50 turns=8/10 time=24m33s/30m result=exit:0]
[meter last_in=(pre-edit)/200(cfg) last_cached=? file=42/8388608 total=220/105/9 cost=? turn=3 elapsed=4s result=exit:7 cwd="/work"]
```

**Input and soft budget**

- `last_in` shows measured input tokens for this turn, including cache reads and writes, over configured capacity. `last_cached` counts only reads. `0*` means recorded zero (the provider may not report hits), `?` unknown. After an accepted edit, show `(pre-edit)` instead of the old input and omit stale cache counts. The footer omits the cache breakdown. `/context` and headless text use the same definitions. JSON keeps raw numbers or `null`.
- When enabled, `soft=461000(130%)` follows `last_in`. Compute `last_in * 100 / soft_budget` with integer truncation, no cap, no cache deduction and no cumulative totals. Stale or unmeasured turns show `soft=461000(?)`. `/context` and headless `[budget]` show `soft 461000 (130%)`, substituting `pre-edit (stale)` or `?` in parentheses. Disabled budgets disappear from text. `--json-events` always reports the final token count in `budget.soft_budget` (`0` when disabled).
- Use active config, never historical settings on resume or head change. Only new receipts record the active budget. Old receipts replay verbatim as data without changing `MeterSnapshot` or logged `usage`. The prompt explains the soft budget only in a static legend. Reaching the budget never compacts, prunes or blocks requests.

**Lineage and run limits**

- `total` sums lineage `in/cached/out`. For each completed response, use active catalog prices and round the sum of charges half up to micro-USD. Cumulative `cost` is `?` if any response cost is unknown and `$0` for known zero. Missing read counts imply zero reads and a `~` estimate prefix.
- `turn` counts completed model turns. `elapsed` measures time from the start of the run to model completion, counted once even for multiple calls in a batch. Each `result` is `cancelled`, `timeout`, `exit:<code>` or `no_exit_code`.
- Run limits replace only their corresponding `turn`, `cost` and `elapsed` fields. Numerators cover this process, including earlier stdin turns. A cost cap adds reported worker costs without listing workers. The timeout starts at `Runtime.init` after config and session setup. It includes idle time between stdin turns.
- Charge each attempt once at its latest valid usage, even if incomplete, failed, retried, cancelled, rewound or never committed. Rejection without usage, failed handshake and unfinished writes cost nothing. Otherwise missing usage after a full send makes cost unknown.

**Files and shell state**

`file` shows closed baseline bytes over the limit before adding this batch's user, assistant and tool rows. Accepted edits use the new baseline. Fallbacks reseal raw output against the old one. After publication the Budget shown to the user covers the full projection.

Apply valid `next_shell` snapshots in order from the pre-batch `ShellSnapshot`. Normal non-zero exits may commit, timeouts and cancellations never do. Only the last receipt includes `cwd`, and only if the default directory changed or an edit was accepted. Never report a call-local override. Encode the path as a single-line JSON string or `cwd=?` if unrepresentable. Check with `pwd -P`. Batches without tools have no receipt. The TUI and OSC 7/2 use only the authoritative snapshot.
