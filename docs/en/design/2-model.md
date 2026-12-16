## 2. L0: Pure Domain Core & Layered Truth Model (`hanu_model`)

### 2.1 Pure Immutable Event Tree (6 Semantic Node Kinds Only)

`src/model/types.zig` defines `EventNode { id, parent_id, kind, ts_ms }`. The root node has no parent; every other node has exactly one parent; persistent branches are references pointing to committed boundaries without duplicating history. Transport reconnects, retry waits, and screen repaints are never event-tree nodes.

| `NodeKind` | Persisted Contents |
|---|---|
| `session_init` | Initial `ShellSnapshot`, stable launch environment fingerprint, model name, and system prompt hash |
| `user_message` | Text plus source `prompt` or `steer` |
| `model_turn` | `model` (the request model used for pricing), assistant text, public reasoning summary, tool calls, hashes of provider-private replay blobs, usage, `completed` / `incomplete` |
| `tool_exec` | `call_id`, command, optional `description`, effective cwd, exit/timeout/cancel status, head/tail text, byte count, archive path/completeness, duration, optional next shell snapshot |
| `context_edit` | `prev_hash` and new baseline `snapshot_blob` (which is also the post-edit hash) |
| `background_result` | Host ID, origin head, branch SHA-256, terminal state/exit code, duration, observed/saved bytes, nullable relative archive path & completeness; excludes command, output, and shell state |

`ShellSnapshot` stores only `cwd` and exported environment variable deltas relative to the launch environment (set or unset). `ProgramStatus` has **exactly five states**: `.idle`, `.working`, `.done`, `.blocked`, and `.@"error"`. `term_proto.clear` is an L3 OSC action emitted on exit — not a sixth state, and not the `/clear` command.

### 2.2 Layered Context: Closed-History Materialization Invariant (Fixing the Open `call_id` Race)

`begin` materializes a closed history once from the committed `head` rather than reading back an editable file. During execution `working/context.jsonl` points to the current epoch's draft, editable by Bash via `$HANU_CONTEXT_FILE`; in-flight tool results are not yet in the baseline. Example (one JSON object per line):

```jsonl
{"kind":"user","text":"Inspect segmentation code"}
{"kind":"assistant","tool_calls":[{"call_id":"fc_01","name":"bash","args":{"command":"ls src/provider"}}]}
{"kind":"tool_output","call_id":"fc_01","output":"codec.zig …"}
{"kind":"note","text":"Verified codec; keeping this summary."}
```

The discriminator key is `kind`, not `role` or `type`. `user` and `note` require `text`. A `note` may close an open `user`, so both `user → note` and `note → user → note` are valid, whereas a trailing `user` at EOF is still rejected. **Notes cannot replace or separate tool outputs**: `assistant.tool_calls` must be immediately followed by the exact count, order, and IDs of matching `tool_output` rows. Responses and Chat replay `note` as an assistant message prefixed with `[context note]`, never as user input. Chat sends `reasoning_content` only when available. Missing reasoning does not block notes or edited rows.

Read-only rows `{"kind":"background_result","id":"bg-41-2-1"}` may also appear at closed boundaries. Edits may only retain an ordered subsequence of references already present in the immediately preceding projection — never adding, duplicating, borrowing across branches, attaching extra fields, inserting into an open turn, or resurrecting deleted references. Deleting a row does not delete the event or archive. During recovery, each edit is validated against its parent projection, never authorizing the past with future nodes.

1. Bash requires a validated `response.completed` on Responses or a valid `tool_calls` finish followed by `[DONE]` on Chat. Sealed calls are previews until then. Calls execute sequentially, persisting an intent before spawn.
2. Draft edits are written via atomic replacement. After all results return, L0 validates the draft: valid row kinds, unique call IDs not colliding with the current batch, exact ordered output matching, and closed turns. On assistant rows, `opaque_ref` (single) and `opaque_refs` (multiple) are mutually exclusive; every ref must be a **full 64-hex-character SHA-256** of a private replay blob authorized by an ancestor.
3. **Before** mutating in-memory nodes or appending to the log, the final projection including the current turn's message, model turn, and tool results is checked. A valid edit becomes the first `context_edit` in the same batch; publication clears the old WS prefix. If the draft is invalid or appending exceeds `8 MiB`, the read draft is best-effort saved to `working/context.jsonl.rejected`, the original baseline is restored, and the turn is committed on top of it (attaching the rejection diagnostic to the last tool result if it fits). If even the original baseline cannot fit the batch, the old head is kept and only item-verified returned results are settled; unresolved intents left by an actual crash remain `EffectsUnknown`.
4. Hanu stores provider-private replay blobs in `blobs/<sha256>`. The journal and projection reference each blob by the SHA-256 of its contents, including a fingerprint of the API, normalized endpoint and requested model. Responses stores ciphertext. Chat stores reasoning **in plaintext on disk**. Its blob preserves the original argument strings and distinguishes `null` from empty content. Kimi replays the whole assistant, including `null` content even without calls. Other Chat profiles send `""` for missing content unless the message has tool calls. Chat checks the profile, projected text and calls, and preceding assistant hash before restoring these fields.
5. On full replay, Hanu sends each row but omits private reasoning from a different API, endpoint or model. Switching back restores the original producer's reasoning on the next full replay. Unbound legacy blobs count as Responses data: Hanu sends them on Responses requests only. A continuable WS request skips prior blobs.
6. A malformed reference or a missing or corrupt blob in the selected history stops replay locally, before any request, retry or commit: `PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh`.

Line scanning counts before parsing each line (1-based; trailing LF does not add an extra line). Rejection diagnostics report only error codes and value-based locations — never raw content or IDs — e.g., `UnclosedCalls at line 10; assistant@9 expects tool_output #1`, `OpenTurn at EOF after 1; open user@1`. Only recoverable draft read/link errors (`FileNotFound`, `NotRegular`, `NotLink`, `InvalidDraftLink`, `FileChanged`) carry `(read)`; other system I/O errors propagate rather than downgrading to a rejection. Oversize drafts report `ContextTooLarge (draft)`; append overflow reports `ContextTooLarge`. Batch-end `[context edit rejected: …]` shares the same format as synchronous diagnostics; if the annotation alone causes overflow, results are resealed from raw output without the annotation while still reporting the reason to the human.

### 2.3 FreeHand Minimal Prompt & Dual-View Meter

`model/prompt.zig` constructs the prompt header in fixed order — `start_dir`, `os`, `shell`, instructions, Skills index — at session creation and on every request. `start_dir` is the root `session_init.initial_shell.cwd`, not the current directory. `--resume` preserves the original root without altering the original `prompt_hash`. Version or Skills changes can still alter the header; header stability does not guarantee upstream cache hits. The sole tool is `bash(command, timeout_s?, cwd?, description?)`.

Agent and Advisor always include this line after the Bash paragraph, even with no configured servers: `Run hanu mcp ls in Bash to discover available MCP servers and tools.` This release changes the prefix once. Adding or removing servers changes neither the prompt nor the `bash` schema. Server names never enter the prefix through configuration. The model discovers tools by running the CLI ([§5.1](5.1-config.md#51-minimal-configuration-configzig-essential-keys--retry-block-only)) through Bash.

At agent session start or resume, Hanu reads the first regular `AGENTS.md` from `start_dir` up through the nearest directory with a `.git` file or directory, or through the filesystem root. It appends the file to the instructions before the Skills index, cutting files over 32 KiB at a UTF-8 boundary and adding a truncation marker. Lookup or read errors, empty files, and invalid UTF-8 add no section. If this adds a section to an existing session, its first resumed request misses the old prompt cache prefix. Advisor does not read `AGENTS.md`.

Only an interactive Advisor session with provider support for background results advertises `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`, `hanu task ls`, and `hanu task cancel ID`. These are staging commands run inside Bash, not new model tools. Background notices, archives, and tool outputs never grant new user authorization.

The instructions name one plan file in one sentence: `$HANU_TODO_FILE` (`working/todo.md`), one item per line marked `- [x]` done, `- [>]` current or `- [ ]` pending, written with Bash like any file. The host reads it after each Bash call settles, ignores malformed lines, keeps at most 64 KiB and 200 items, and stamps in memory when each item changes state; nothing from it enters model context.

Each new tool result appends one meter line, for example:

```text
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=? turn=2 elapsed=3s result=exit:0]
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=$0.42/$0.50 turns=8/10 time=24m33s/30m result=exit:0]
[meter last_in=(pre-edit)/200(cfg) last_cached=? file=42/8388608 total=220/105/9 cost=? turn=3 elapsed=4s result=exit:7 cwd="/work"]
```

- `last_in` is measured input tokens for that turn over configured capacity. Input includes both cache reads and writes. `last_cached` counts only reads for that turn. `0*` indicates a recorded zero (the upstream may not report cache hits); `?` indicates unknown. When a context edit is accepted, input was measured pre-edit and is reported as `(pre-edit)` without repeating stale cache counts. The TUI footer omits cache breakdown; `/context` and headless text use the same definitions, while JSON events preserve raw numbers or `null`.
- Optional soft budget reports facts only. When enabled, `last_in` is immediately followed by `soft=461000(130%)`, where the percentage is `last_in * 100 / soft_budget` (integer-truncated, uncapped, not deducting cached tokens, never using cumulative totals). Stale or unmeasured turns report `soft=461000(?)`. `/context` and headless `[budget]` render `soft 461000 (130%)`, or `pre-edit (stale)` / `?` in parentheses. Disabled budgets are omitted from text; `--json-events` always emits `budget.soft_budget` as final token count (`0` when disabled).
- Soft budget is projected from active config; resume and head changes do not inherit historical configs. Only newly sealed tool receipts record the active soft budget; historical receipts replay verbatim without mutating `MeterSnapshot` or logged `usage`. The system prompt includes only a static legend. Reaching the budget never triggers automatic compaction, pruning, or request blocking.
- Run limits replace only the corresponding `turn`, `cost` and `elapsed` fields. Their numerators cover this process, including prior stdin turns. With a cost cap, the meter adds reported worker costs to the same numerator without listing workers. `total` still follows the current lineage. Hanu charges each attempt once using its latest valid usage report, even if incomplete, failed, retried, cancelled, rewound or never committed. A rejection status without usage, a failed handshake or an unfinished write costs nothing. Otherwise missing usage after a full send makes the cost unknown (`?`); `~` marks estimated charges.
- The timeout clock starts at `Runtime.init`, after configuration and session setup. It includes idle time between stdin turns.
- `file` is the closed baseline byte size / limit **before appending the current batch's user, assistant, and tool rows**. Accepted edits use the new baseline; fallbacks reseal from raw against the old baseline. The human-facing Budget reflects the full post-batch projection after publication.
- `total` is cumulative lineage `in/cached/out`. Hanu calculates each completed response's cost from the active catalog price and rounds the sum of its charges half up to micro-USD. The cumulative cost is `?` if any response’s cost is unknown and `$0` for a known zero. If a response omits the read count, Hanu assumes zero reads and prefixes the estimate with `~`. `turn` counts completed model turns; `elapsed` measures from the start of the run to model completion (not double-counted across multiple calls in one batch). Each `result` is `cancelled`, `timeout`, `exit:<code>`, or `no_exit_code`.
- Valid `next_shell` snapshots are applied in order starting from the pre-batch `ShellSnapshot`. Only when the post-batch default directory changed or a context edit was accepted does the final tool receipt include `cwd` (never a call-local `cwd` override; normal non-zero exits may commit, timeouts/cancellations never do). The path is encoded as a single-line JSON string, falling back to `cwd=?` if unrepresentable (`pwd -P` can verify). Batches without tools emit no receipt; old receipts replay verbatim as data, while the TUI and OSC 7/2 read only the authoritative snapshot.

---

