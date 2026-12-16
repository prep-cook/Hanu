**English** | [简体中文](../zh/DESIGN.md)

# Hanu Architecture & Design (V2 · Converged Layered Isomorphism)

> **Positioning**: Combines [FreeHand](https://github.com/microsoft/FreeHand)'s minimal, high-autonomy model contract, [The Harness Playbook](https://stencil.so/blog/harness-playbook)'s unified state tree and deterministic reconciliation, and [`daeuniverse/honk`](https://github.com/daeuniverse/honk)'s strict unidirectional layered isomorphism discipline — built in **Zig `0.17.x` + `libvaxis`** as a lightweight, low-latency, high-density Agent Harness with native **`herdr-core` (`hc`)** integration (supporting Linux and macOS).

---

## 0. Philosophy, Feature Admission Gate & Anti-Bloat Red Lines

Hanu keeps the soul of FreeHand while strengthening three dimensions:

- **Minimal for the model**: Shell, Memory, and Meter — minimal host interference.
- **Friendly for humans**: A comfortable TUI, high information density, clear execution visibility, and instant intervention.
- **Rigorous for the system**: Reliable persistence, recovery, retries, cancellation, and side-effect management.

> **The model owns decisions, the user owns control, and the host owns factual reliability.**

**Feature Admission Gate (ask all three before adding any feature; three "no"s = reject):**

1. Is this a problem the model cannot solve on its own?
2. Is this necessary for a human to understand or control the agent?
3. Is this a responsibility the host must own to guarantee correctness?

**Architectural Precedence & Engineering Red Lines:**

1. **Proven hot-path performance exemption (sole exception) > Isomorphic unification (highest default) > Functional core / imperative shell**.
2. **Zero wire bleed & zero reverse dependencies**: API wire fields (`previous_response_id`, `prompt_cache_key`, `encrypted_content`, `reasoning_content`), HTTP/WS details, `libvaxis` types, and terminal escape sequences must never leak into the L0/L2 core; enforced at compile time by the `build.zig` module DAG.
3. **Zero fake abstractions & zero pseudo-dual-mode**: No 1-impl forwarding wrappers (e.g., a custom `Canvas` wrapping `libvaxis`), no speculative mode switches (e.g., dual `inline|alt` layout engines), no exposing internal queue/buffer sizes as config options, no `*_with` test hooks in production code, and zero global mutable state.
4. **Side channels never veto the main path**: The link task owns WS keepalive. Hanu can drop Bash previews and headless heartbeats rather than wait for a slow reader.
5. **V0 Non-Goals**: No command approval modals, no sandbox cage, no 20 specialized tools, no black-box automatic compaction, and no embedded scripting VM.

---

## 1. Strict L0–L3 Layered Isomorphic Architecture (Compile-Time Locked by `build.zig`)

Converged into **4 layers** (aligned with `honk`'s `IR → Dataplane → Control → Frontend/App` planes; L1 dataplanes accept narrow option structs only and have **zero dependency on `config`**):

```mermaid
graph TB
    subgraph L3["L3 · app & frontend (Wiring · Config · Isomorphic Frontends · Terminal Protocol)"]
        MAIN["main.zig · cli.zig · config\nCLI / Config Merge / Model Catalog / Skills Scan / DI Wiring"]
        TUI["tui (direct libvaxis)\nInline Region · Cells · Live Area · Composer · Footer"]
        HEAD["headless\nPlain Text / JSONL Event Stream Frontend"]
        TP["term_proto\nPure OSC 7501 / 7 / 2 / 8 / 52 Encoders"]
    end

    subgraph L2["L2 · runtime (Sole Control Plane)"]
        ENG["hanu_runtime (engine.zig · queue.zig · background.zig)\nSingle-Threaded State Machine · Single EventQueue · Epoch Fencing\nHead Reconciliation reconcileTo() · Steering · Background Slots & Auto-Wake"]
    end

    subgraph L1["L1 · dataplane (Four Mutually Independent I/O Dataplanes)"]
        STR["hanu_store\nsession.jsonl · meta.json · Content-Addressed blobs · working/context.jsonl · handoff"]
        PROV["hanu_provider\nResponses & Chat Completions Codecs · Retry Policy\nWS Wire / SSE Wire · Catalog Observation"]
        EXEC["hanu_exec\nReal bash -c + ShellSnapshot Transaction · PGID\n48 KiB Head+Tail+Preview · Raw-Byte Archiving"]
        MCP["hanu_mcp\nJSON-RPC 2.0 · stdio · tools/list · tools/call"]
    end

    subgraph L0["L0 · model (Zero-I/O Pure Domain Core)"]
        MOD["hanu_model\nEventTree · Pure WorkingContext Materialize/Validate\nShellSnapshot · ProgramStatus · MeterSnapshot · Prompt · Task"]
    end

    MAIN --> PROV
    MAIN --> MCP
    MAIN --> TUI
    MAIN --> HEAD
    MAIN --> ENG
    TUI --> ENG
    TUI --> TP
    TUI --> MOD
    HEAD --> ENG
    HEAD --> TP
    HEAD --> MOD
    TP --> MOD

    ENG --> STR
    ENG --> PROV
    ENG --> EXEC
    ENG --> MOD

    STR --> MOD
    PROV --> MOD
    EXEC --> MOD
```

| Layer | Module | `honk` Analogy | Sole Responsibility | Allowed Deps | Prohibitions (Compile-Time / Review Red Lines) |
|---|---|---|---|---|---|
| **L0** | `hanu_model` | `honk-ebpf-common` + IR | Closed ADTs, strongly typed IDs, `EventTree` (6 semantic node kinds only), pure `materialize`/`validate`, `ShellSnapshot`, `ProgramStatus`, `MeterSnapshot`, FreeHand ~200-word prompt | `std` only | **Zero I/O**, zero `std.Io`, zero OpenAI fields (no `response_id`/`segment_id`/`prompt_cache_key`), zero `libvaxis`, zero escape sequences |
| **L1** | `hanu_store`<br>`hanu_provider`<br>`hanu_exec`<br>`hanu_mcp` | `honk-outbound` + `honk-nfqueue` + persistence | Four **mutually independent** dataplanes: persistence & content-addressed blobs; API codecs, WS/SSE framing and retry policy; real `bash -c` + `ShellSnapshot` execution & bounded output capture; MCP tools over stdio. All take narrow `Opts` value structs only. | `L0` + `std`; `hanu_mcp` uses only `std` | Mutually independent; **zero dependency on `config`**; only `store` manages the persisted tree; `provider`/`exec`/`mcp` never mutate the tree directly |
| **L2** | `hanu_runtime` | `honk-core` control plane + generational registry | Sole control decision maker: single bounded `EventQueue`, **Epoch Fencing**, inline `reconcileTo()`, Steering queue, background slots & auto-wake, authoritative `ProgramStatus` derivation, synchronous frontend observer dispatch. | `L0` + `L1` | **Zero `libvaxis` dependency**, zero escape sequences, never holds a second event queue |
| **L3** | `hanu_app`<br>(`config` / `term_proto` / `tui` / `headless` / `main`) | `honk-config` + `observe` + UI/CLI entry | Layered config loading, model catalog & Skills scanning, pure OSC 7501/7/2/52 encoding & OSC 8 target validation, `omp`-inspired direct-`libvaxis` TUI, Headless frontend, DI wiring. | `L0`–`L2` (only `tui` depends on `libvaxis`) | Never issues network requests or spawns business subprocesses directly, never mutates `EventTree`, never wraps `libvaxis` in fake forwarding shells |

### 1.1 Five Isomorphic Unifications & Sole Proven Performance Exemption

- **Five isomorphic unifications**:
  1. **WS and HTTP SSE**: Responses uses `provider/codec.zig` over both transports. Chat Completions has its own SSE codec (`provider/chat.zig`). The codecs share `provider/common.zig` for history, Bash validation and results. `provider/segment.zig` defines retry policy.
  2. **TUI and Headless**: Share the exact same `L2.Runtime` and `L3.term_proto` (OSC 7501/7/2), with zero `if (is_tui)` branching in the core.
  3. **Forward progress / `ContextEdit` / `/rewind` / `--resume` / WS replay**: All converge on a single L0 pure function `materialize(tree, head)`.
  4. **Model `[meter ...]` and TUI footer / `/context`**: Two pure render views of the same `L0.Budget`, with cumulative totals from `MeterSnapshot`.
  5. **Content-addressed storage**: `ContextEdit` snapshots and provider `opaque_blobs` share a single L1 `blobs/<sha256>` store; TUI live streaming and model-truncated output share a single L1 `exec/sink.zig`.
- **Sole pre-registered performance exemption**:
  - **`L1 exec/sink.zig` (`KEEP(perf-exemption)`)**: Collector payload is fixed at `48 KiB` (`4 KiB` head + `12 KiB` tail + `32 KiB` preview ring). Both pipes read directly into the ring; exceeding `16 KiB` or `200` lines enters one unified spill-archive path (§3.3). This is the collector payload bound, not a total per-call or process RSS cap.
  - *(Note: `L3 tui` uses standard Zig `frame_arena.reset(.retain_capacity)` and simple width-keyed line-wrap caching — idiomatic Zig, not an isomorphism exemption.)*

---

## 2. L0: Pure Domain Core & Layered Truth Model (`hanu_model`)

### 2.1 Pure Immutable Event Tree (6 Semantic Node Kinds Only)

`src/model/types.zig` defines `EventNode { id, parent_id, kind, ts_ms }`. The root node has no parent; every other node has exactly one parent; persistent branches are references pointing to committed boundaries without duplicating history. Transport reconnects, retry waits, and screen repaints are never event-tree nodes.

| `NodeKind` | Persisted Contents |
|---|---|
| `session_init` | Initial `ShellSnapshot`, stable launch environment fingerprint, model name, and system prompt hash |
| `user_message` | Text plus source `prompt` or `steer` |
| `model_turn` | `model` (the request model used for pricing), assistant text, public reasoning summary, tool calls, hashes of provider-private replay blobs, usage, `completed` / `incomplete` |
| `tool_exec` | `call_id`, command, effective cwd, exit/timeout/cancel status, head/tail text, byte count, archive path/completeness, duration, optional next shell snapshot |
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
4. Hanu stores provider-private replay blobs in `blobs/<sha256>`. The journal and projection reference each blob by the SHA-256 of its contents, including a fingerprint of the API, normalized endpoint and requested model. Responses stores ciphertext. Chat stores reasoning **in plaintext on disk**. Its blob preserves the original argument strings and distinguishes `null` from empty content. Chat replays missing content as `null` only for messages with tool calls. Otherwise it sends `""`. Chat checks the profile, projected text and calls, and preceding assistant hash before restoring these fields.
5. On full replay, Hanu sends each row but omits private reasoning from a different API, endpoint or model. Switching back restores the original producer's reasoning on the next full replay. Unbound legacy blobs count as Responses data: Hanu sends them on Responses requests only. A continuable WS request skips prior blobs.
6. A malformed reference or a missing or corrupt blob in the selected history stops replay locally, before any request, retry or commit: `PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh`.

Line scanning counts before parsing each line (1-based; trailing LF does not add an extra line). Rejection diagnostics report only error codes and value-based locations — never raw content or IDs — e.g., `UnclosedCalls at line 10; assistant@9 expects tool_output #1`, `OpenTurn at EOF after 1; open user@1`. Only recoverable draft read/link errors (`FileNotFound`, `NotRegular`, `NotLink`, `InvalidDraftLink`, `FileChanged`) carry `(read)`; other system I/O errors propagate rather than downgrading to a rejection. Oversize drafts report `ContextTooLarge (draft)`; append overflow reports `ContextTooLarge`. Batch-end `[context edit rejected: …]` shares the same format as synchronous diagnostics; if the annotation alone causes overflow, results are resealed from raw output without the annotation while still reporting the reason to the human.

### 2.3 FreeHand Minimal Prompt & Dual-View Meter

`model/prompt.zig` constructs the prompt header in fixed order — `start_dir`, `os`, `shell`, instructions, Skills index — at session creation and on every request. `start_dir` is the root `session_init.initial_shell.cwd`, not the current directory. `--resume` preserves the original root without altering the original `prompt_hash`. Version or Skills changes can still alter the header; header stability does not guarantee upstream cache hits. The sole tool is `bash(command, timeout_s?, cwd?)`.

Agent and Advisor always include this line after the Bash paragraph, even with no configured servers: `Run hanu mcp ls in Bash to discover available MCP servers and tools.` This release changes the prefix once. Adding or removing servers changes neither the prompt nor the `bash` schema. Server names never enter the prefix through configuration. The model discovers tools by running the CLI (§5.1) through Bash.

At agent session start or resume, Hanu reads the first regular `AGENTS.md` from `start_dir` up through the nearest directory with a `.git` file or directory, or through the filesystem root. It appends the file to the instructions before the Skills index, cutting files over 32 KiB at a UTF-8 boundary and adding a truncation marker. Lookup or read errors, empty files, and invalid UTF-8 add no section. If this adds a section to an existing session, its first resumed request misses the old prompt cache prefix. Advisor does not read `AGENTS.md`.

Only an interactive Advisor session with provider support for background results advertises `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`, `hanu task ls`, and `hanu task cancel ID`. These are staging commands run inside Bash, not new model tools. Background notices, archives, and tool outputs never grant new user authorization.

The instructions name one plan file in one sentence: `$HANU_TODO_FILE` (`working/todo.md`), one item per line marked `- [x]` done, `- [>]` current or `- [ ]` pending, written with Bash like any file. The host reads it after each Bash call settles, ignores malformed lines, keeps at most 64 KiB and 200 items, and stamps in memory when each item changes state; nothing from it enters model context.

Each new tool result appends one meter line, for example:

```text
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=? turn=2 elapsed=3s result=exit:0]
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=$0.42/$0.50 turns=8/10 time=24m33s/30m result=exit:0]
[meter last_in=(pre-edit)/200(cfg) last_cached=? file=42/8388608 total=220/105/9 cost=? turn=3 elapsed=4s result=exit:7 cwd="/work"]
```

- `last_in` is measured input tokens for that turn over configured capacity; `last_cached` is cached tokens for that same turn. `0*` indicates a recorded zero (the upstream may not report cache hits); `?` indicates unknown. When a context edit is accepted, input was measured pre-edit and is reported as `(pre-edit)` without repeating stale cache counts. The TUI footer omits cache breakdown; `/context` and headless text use the same definitions, while JSON events preserve raw numbers or `null`.
- Optional soft budget reports facts only. When enabled, `last_in` is immediately followed by `soft=461000(130%)`, where the percentage is `last_in * 100 / soft_budget` (integer-truncated, uncapped, not deducting cached tokens, never using cumulative totals). Stale or unmeasured turns report `soft=461000(?)`. `/context` and headless `[budget]` render `soft 461000 (130%)`, or `pre-edit (stale)` / `?` in parentheses. Disabled budgets are omitted from text; `--json-events` always emits `budget.soft_budget` as final token count (`0` when disabled).
- Soft budget is projected from active config; resume and head changes do not inherit historical configs. Only newly sealed tool receipts record the active soft budget; historical receipts replay verbatim without mutating `MeterSnapshot` or logged `usage`. The system prompt includes only a static legend. Reaching the budget never triggers automatic compaction, pruning, or request blocking.
- Run limits replace only the corresponding `turn`, `cost` and `elapsed` fields. Their numerators cover this process, including prior stdin turns. With a cost cap, the meter adds reported worker costs to the same numerator without listing workers. `total` still follows the current lineage. Hanu charges each attempt once using its latest valid usage report, even if incomplete, failed, retried, cancelled, rewound or never committed. A rejection status without usage, a failed handshake or an unfinished write costs nothing. Otherwise missing usage after a full send makes the cost unknown (`?`); `~` marks estimated charges.
- The timeout clock starts at `Runtime.init`, after configuration and session setup. It includes idle time between stdin turns.
- `file` is the closed baseline byte size / limit **before appending the current batch's user, assistant, and tool rows**. Accepted edits use the new baseline; fallbacks reseal from raw against the old baseline. The human-facing Budget reflects the full post-batch projection after publication.
- `total` is cumulative lineage `in/cached/out`. Hanu calculates each completed response's cost from the active catalog price and rounds the sum of its charges half up to micro-USD. The cumulative cost is `?` if any response's cost is unknown, `$0` for a known zero, and prefixed with `~` if any included response omitted its cache count and was priced as uncached. `turn` counts completed model turns; `elapsed` measures from the start of the run to model completion (not double-counted across multiple calls in one batch). Each `result` is `cancelled`, `timeout`, `exit:<code>`, or `no_exit_code`.
- Valid `next_shell` snapshots are applied in order starting from the pre-batch `ShellSnapshot`. Only when the post-batch default directory changed or a context edit was accepted does the final tool receipt include `cwd` (never a call-local `cwd` override; normal non-zero exits may commit, timeouts/cancellations never do). The path is encoded as a single-line JSON string, falling back to `cwd=?` if unrepresentable (`pwd -P` can verify). Batches without tools emit no receipt; old receipts replay verbatim as data, while the TUI and OSC 7/2 read only the authoritative snapshot.

---

## 3. L1: Four Independent I/O Dataplanes (`hanu_store` · `hanu_provider` · `hanu_exec` · `hanu_mcp`)

### 3.1 `hanu_store`: Content-Addressed Storage & Crash-Consistent Durability

The project key is the SHA-256 (64 lowercase hex chars) of the **canonical absolute path of the launch directory**, never the Git branch or current Bash cwd. Session path: `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`. Only an absolute `XDG_DATA_HOME` is accepted; if absent or relative, `.local/share` under an absolute `HOME` is used; if neither is available, persistence is disabled. Run `--resume` and `hanu session …` from the original launch directory, or pass `-C DIR` first: Hanu enters `DIR` before it reads config, the prompt or sessions.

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

Cleaning up retired `edit-<epoch>.jsonl` files and saving `working/context.jsonl.rejected` are both best-effort: never recursively delete directories, and failures neither block publication/recovery nor invalidate published state. Write and sync failures on `session.jsonl`, `meta.json`, and `working/context.jsonl` always propagate.

The store syncs the final foreground batch and publishes its head in `meta.json`. Only after `Report.published` does the owner append and sync one optional `turn_files` record for the turn. Its `head` is the session node ID, not Git HEAD. Only this record has `nodes:[]`. Its `hash` is the lowercase SHA-256 of the compact JSON object `{"turn_files":{…}}`. Node batches still hash the node array alone.

`turn_files` contains `head`, `state`, nullable `reason`, `truncated` and `files`. Each file has a worktree-relative `path`, `status` (`A`, `M`, `D`, `T` or `unknown`) and nullable `added`, `deleted` and `reason`. The writer sorts by path bytes, omits hunks and keeps complete entries up to 200 files and 64 KiB per encoded record. `truncated` marks a partial list. A clean turn has `state:"ok"`, `truncated:false` and `files:[]`. `unavailable` and `not_git` carry a reason instead of changes. A crash before append leaves no record, not a clean result. While it ingests the journal, the session notes where each verified record lies; `Session.turnFiles` reads back one record by head and accepts only the exact bytes it verified (a digest of the whole line), so a frontend never scans the journal again and payloads stay on disk.

Readers check the hash, limits, strict path order and the previously published foreground boundary. A second record for the same head is invalid. Annotations do not advance `record_tip`, add batch boundaries or change projection or usage. If an append fails, the store truncates to the previous offset and syncs. A failed repair requires recovery. The runtime warns without retrying commands or changing the turn outcome.

The launch fingerprint includes `PATH` and `HOME` but excludes terminal, pane, window and connection variables such as `TERM`, `TMUX_PANE`, `WINDOWID`, `DISPLAY`, `SSH_TTY`, `SSH_CONNECTION`, `SSH_AUTH_SOCK` and `MOSH_*`. Resumed commands inherit their current values unless the shell delta overrides them.

Hanu probes Git once in the launch directory when it creates or resumes a session. This applies to the TUI and headless mode, including `-c`, `--resume` and a `/resume` relaunch. `meta.json` keeps only the latest launch's `git_branch` (short name), `git_worktree` (absolute worktree root) and `git_common_dir` (absolute Git directory shared by the repository's worktrees).

`git symbolic-ref` reads the branch even before the first commit. With a detached HEAD, the branch is empty. `git rev-parse` reads the paths independently, so they remain available with a detached HEAD. The commands share a 2-second deadline and each has a 64 KiB output limit; a command still running at the deadline gets `SIGKILL` before it is reaped, so one that ignores `SIGTERM` cannot hold the probe. If a lookup fails, Hanu leaves the affected fields empty and continues. Turns and changes of directory do not refresh these fields.

`hanu session list -c git_branch` selects the saved Git branch. `hanu session show SID` and `hanu session export SID -f json` include all three fields. The `branch` column and the branch beside the working directory in the TUI header and footer refer to the conversation branch selected by `/branch`.

`meta.json` telemetry fields are `status`, `turn_count`, `usage` (including `cost_microusd`), `context_edits`, and `cwd`; initial model name lives in `session_init`. Recovery validates the log, published boundary, and environment fingerprint first, then truncates any partial trailing line and rebuilds projection and telemetry for the selected lineage.

Hanu checks new private replay blobs at commit and verifies the selected blobs when it builds a full replay (§2.2). Recovery does not read those blobs. If one is missing or corrupt, you can still resume the session and rewind to a point before the affected turn.

A registration batch atomically publishes up to four `pending_bg` records (slot, ID, origin epoch/head/branch, timeout, command summary, cancel marker) alongside `head` before spawning them. When no Guard or foreground intent is active and `head` is closed, pure background results commit in slot order in the same publication point that clears their `pending_bg` entries. Ordinary commits do not clear background tasks. Journals with `model_turn` records that lack `model` fail checksum verification. On `RecordHashMismatch`, `--resume` warns that the journal may be damaged or from an older Hanu and suggests starting a new session.

`hanu --resume SID --fork` starts a new session from the source's published history. `-c --fork` selects the newest complete session here, including one still running. It skips copies that have not yet published their metadata. Neither form writes to the source or takes its journal lock. Pending foreground intents, `pending_bg` or unknown effects block the fork. Settle them in the source or, after checking for external effects, use `/ack-effects` there.

Before creating the new directory, Hanu checks the source's launch fingerprint just as it does on resume. Hanu reads `meta.json` once for the snapshot and verifies each journal batch through `record_tip`, even when the selected `head` is earlier. To pin the end of the file, the fork briefly takes a shared lock on the source directory. The writer holds the exclusive directory lock while appending a file annotation, through sync or rollback. After the tip, the fork includes complete annotations until the next node batch, an unparseable line or the pinned end of the file. Without a watermark it copies through the last complete line. It never copies a torn tail or Git scratch files. The copy retains all branch heads, the selected branch and head, epoch, `context_hash`, `record_tip` and `unpublished`. It hard-links immutable blobs when possible, copies them otherwise and verifies their hashes. It rebuilds the baseline from history if no baseline blob exists. Hanu verifies the copy before normal recovery.

Hanu copies the archives referenced on every branch and checks their sizes. The TUI can open the copies, but Hanu does not rewrite the checksummed journal. In the fork's history, the `[archive: /abs/...]` paths the model sees for earlier foreground commands still point to the source session's files. Deleting the source breaks those paths even though the copies remain.

Hanu does not copy files from `working/`, including the todo plan (`working/todo.md`). Recovery rebuilds `working/context.jsonl` from the selected history. The fork inherits lineage usage, but its run limits count only this process and its workers.

If copying, recovery or frontend startup fails, Hanu removes only the directory it created. The error names the cause and the session ID. With `--json-events`, Hanu emits one `start_error`. After startup, even a failed turn leaves the fork available for resume.

The new `meta.json` records the source as `fork: {"session":"SID"}`. `hanu session show SID` and `hanu session export SID -f json` report that SID in `forked_from` even after a later resume. For sessions created without `--fork`, the JSON value is `null`. The fork gets its own SID and `prompt_cache_key`. `-n` and `--session-id` name the new session. Hanu probes Git for this launch instead of copying the source's Git fields. It leaves the source's `agents/` ledger behind because those workers belong to the original run.

**Both sessions edit the same files.** With `-C DIR`, Hanu compares the nearest ancestors containing a `.git` file or directory, starting at the original working directory and at `DIR`. If the original has a worktree and the roots differ, Hanu exits `2` without searching other projects. Export a handoff with `hanu session export SID -f md` and start a new session there.

`hanu session log <sid>` locates the session by project path alone without loading model/retry config or credentials. It reads `meta.json`, sequentially scans and verifies the log through the published `head`, and emits the root-to-head chain as JSONL; it is **not O(1)** and never repairs log tails, modifies drafts, or acquires a write lock.

`hanu session list`, `show` and `export` read the same files without a lock, config or credentials, and check every journal line against its own record hash. A line that fails is reported as incomplete with its line number, never skipped, and later lines are still read. `list` orders sessions by their newest published node `ts_ms`; `meta.json` has no timestamp, so a session without a turn falls back to the journal's modification time. `export` reports status, launch path, head, the commands on the published lineage with exit codes, usage and the last answer, without a model call: JSON is deterministic and `-f md` renders a Markdown report. `complete` is true exactly when recovery would accept the session: a torn tail, which recovery drops, is still listed in `incomplete` but leaves `complete` true. An unreadable `meta.json` appears as `meta_error`. `hanu session rm` and `prune --older DURATION` hold the journal's exclusive lock, the one a running Hanu holds, from the check to the deletion, so a running session is never deleted, and a directory without a journal (a session still starting) is never deleted either. `prune` considers only directories named by a valid session ID and re-reads their activity under the lock. `-n NAME` writes up to 64 bytes of printable text, with no space at either end, to the optional `name` file; `/rename` applies the same rule; `--session-id ID` picks a new session's ID under the `--resume` ID rule. Neither changes `session.jsonl` or `meta.json`.

`hanu session export SID -f json` includes verified `turn_files` payloads in `changed_files`, ordered from root to selected head, without running Git. A bad line appears in `incomplete` and does not hide later valid entries. Markdown export and `session log` omit these annotations. The handoff's `changed_files` describes the whole run independently.

`session show`, `session log`, `session export` and handoffs never expand private replay blobs or print private reasoning. Hanu never previews private reasoning. Only public summaries enter `ModelTurn.reasoning_summary`. Chat leaves it empty.

Headless handoffs use the same verified lineage and JSON/Markdown export rules. Each file is published atomically with mode `0600`. The report adds the resume command, starting head, stop reason, crossed limits, process spend, elapsed time and optional note. After `start`, Hanu checks Git status in the background to mark preexisting paths. The final snapshot includes dirty paths and, if HEAD moved, paths in the diff between commits. Hanu keeps up to 200 complete paths and sets `changed_files.truncated` if the list exceeds 200 paths or Git output exceeds 64 KiB. A failed probe or a non-Git directory gives `changed_files:null` with `changed_files_error`. Neither probe nor export failure changes the turn outcome or exit code.

### 3.2 `hanu_provider`: API Codecs, WS Segmentation & Retries

`wire_sse.Frames.next` returns `{event?, data}`. It skips an initial UTF-8 BOM and accepts LF, CRLF and CR. A blank line ends the frame. If the frame has at least one `data` field, the reader returns the last event name and the `data` values joined with LF. It ignores comments and blank keep-alives.

The reader passes `[DONE]` through as data. Chat requires a successful finish and a usage report before `[DONE]`. Invalid reports do not block completion. Hanu charges the latest valid report or marks the cost unknown if every report is invalid. A single finish can seal several calls. The transport drains all ready previews before reading the next frame. Only `[DONE]` authorizes dispatch. The Responses codec ignores the SSE event name and reads the event type from JSON. It treats `[DONE]` before a terminal event as a disconnect, not a successful completion.

L3 passes the catalog selection to `transport.zig`. Only this L1 module selects the codec, endpoint path and transport. It preserves proxy paths, strips trailing `/responses` or `/chat/completions` suffixes and appends the selected path once. Both APIs use Bearer authentication and refuse redirects. Chat maps `auto` and `sse` to SSE before allocating the retry budget. It rejects `ws` and `store:true` with `InvalidConfig`.

`transport.zig` owns connections. Only Responses uses `previous_response_id`, WS segment clocks and the session ID as `prompt_cache_key`. `Link.roll` and `Budget.failed` in `segment.zig` are pure decisions. Transport fields never enter L0.

Every publication of background results immediately resets the transport link before notifying observers. Chat rejects any selected `background_result` locally with `BackgroundReplayUnsupported`, before sending or spending an attempt. On Responses the next request performs a full replay: references are resolved via the lineage authorization table and sent strictly as `developer` items with a fixed caution and bounded metadata (`<= 1024 B` per item; never sending commands, raw branch names, cwd, or outputs). Actual user messages follow the history. Auto-wake sends only closed history with `messages=[]`, no `previous_response_id` on WS, and identical semantics on SSE. It never fabricates user or note rows; if a provider rejects `developer`, Hanu reports an explicit error and disarms auto-wake rather than retrying under another role.

| Segment Roll Trigger | Condition | Next Request |
|---|---|---|
| User message boundary | Segment age ≥ `ws_soft_ttl_s` (default `2700 s`) or idle ≥ `ws_idle_ttl_s` (default `480 s`) | New WS, full replay |
| Tool boundary | Segment age ≥ `min(ws_soft_ttl_s + 480, 3300)` (default `3180 s`) | Wait for active Bash to return, then roll before sending; never interrupts a running tool |
| Prefix change | Accepted context edit, head change, or explicit `/segment` | Clear old prefix; replay from selected head |
| Peer lost state | `websocket_connection_limit_reached` / `previous_response_not_found` | Reconnect and full replay under shared budget; even with HTTP 400, handle as state loss rather than WS unsupported |

**Phase determines retry/fallback behavior.** During an `auto` WS **upgrade handshake**, plain `400/404/426/501` or 3 consecutive transient handshake failures (including EOF before response headers or truncated headers) fall back to SSE within the same request budget; explicit `ws` never silently switches to SSE. For **HTTP POST**, plain `400` and `401/403/404/422` fail fast without fallback (named state-loss exceptions above still apply). Invalid headers, TLS initialization failures, and certificate verification failures never retry as transient disconnects.

- **Request progress timeout**: After SSE receives success headers or WS sends a request, `300 s` without decoded API progress aborts the request under the disconnect rules below. Only decoded API progress resets the deadline. SSE comments, blank lines and WS Ping/Pong do not. Immediately cancelable; distinct from whole-turn duration and inter-request `ws_idle_ttl_s`.
- **Retryable**: Transport drop before first content, timeouts, HTTP `408/429/500/502/503/504/529`, known transient stream errors such as `server_error`, and WS close codes `1001/1006/1011/1012/1013`. This also changes Responses: a transient code such as `server_error` no longer triggers a retry for an HTTP status outside that list, such as `402` or `409`. The WS state-loss exceptions above still apply. Chat never interprets WS recovery codes. Text, private reasoning and tool data all count as content. By default, Hanu retries a mid-stream drop or one of these WS closes unless the current response has an open side effect. This is safe because tools run only after `response.completed`: a dropped response has run no tools, and earlier calls and results stay committed. Retries use the same `retry.max_attempts` and backoff. Set `retry.retry_on_midstream_drop` to `false` to keep the partial response as `incomplete` instead.
- **Backoff**: `max_attempts` counts from the initial attempt. Exponential delay `ms = min(max_delay_ms, initial_delay_ms × backoff_factor^(attempt−1))` with integer Full Jitter in `[0, ms]`; with `respect_retry_after`, floored by `Retry-After` (capped by `max_delay_ms`). Status remains `.working` while waiting, and the status line above the editor displays attempt count, reason, and countdown; cancel or `/retry off` interrupts waiting immediately.
- **I/O ownership**: A single dedicated task owns WS reads and writes so frames are still serviced while Bash runs; sends Ping every `25 s`, replies Pong to Ping, and best-effort flushes a Close reply before reporting disconnect. SSE always sends full history without WS prefix dependence.

### 3.3 `hanu_exec`: Real `bash -c` + Host-Managed `ShellSnapshot` (Design C) & Bounded Sink

- **Sole Tool Schema**: `bash(command: string, timeout_s?: int [1..86400, default 120], cwd?: string)`.
- **Replaceable L1 Contract**: `(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`.
- **Non-login `bash -c` + native `execve`/`chdir` (prevents `bash -lc` from clobbering `.venv` `PATH`)**:
  1. Before fingerprinting `base_env`, Hanu removes the parent key variable, both default and configured AA key variables, the worker key source, `HANU_WORKER_KEY`, `HANU_API_KEY_ENV`, `HANU_CONTEXT_FILE`, `HANU_TODO_FILE`, `HANU_NOTE_FILE`, `HANU_TASK_*`, `HANU_AGENT_*`, `HANU_MAX_*`, `HANU_TIMEOUT` and `HANU_HARD_LIMITS`.
  2. Each call combines `base_env` and `snapshot.env_delta`, excluding those same names. Only foreground calls then receive host paths for context, tasks, todos and notes. Finally, if configured, both foreground and background calls get `HANU_API_KEY_ENV=HANU_WORKER_KEY` and `HANU_WORKER_KEY` with the worker secret. `spawn` uses native `chdir(effective_cwd)` and `execve` to run non-login `bash -c` with `setpgid(0, 0)` and `stdin = /dev/null`.
  3. Exit capture: the wrapper first silently probes the resolved absolute `env -0`; if unsupported it fails explicitly with exit `126` without running the user command. Otherwise it installs a single `EXIT` trap so normal completion (`builtin exit "$?"`), early `exit`, and `set -e` all write `pwd -P` and `env -0` to a host-private temp fd without touching `stdout`, `stderr`, or `$?`.
  4. Transactional commit: filters private key variables and transient variables (`PWD`, `SHLVL`, `HANU_*`, `HC_*`, `REX_*`) to compute a compact `env_delta` (capped at `64 KiB` / `512` entries); accepts the candidate snapshot only on normal exit with valid capture and no timeout/cancellation (non-zero exit codes may still commit). On timeout or `Esc` kill (`SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`), the previous snapshot is retained. An explicit `cwd` override applies to that invocation only.
- **Background isolation**: Freezes the effective environment prior to the registering Bash call and that call's effective `cwd`; each task has its own PGID, timeout, cancellation flag, and snapshot, receives no foreground host paths or parent credentials, and neither captures exports nor mutates the main shell or OSC state. Exclusively archives from byte 0 (`0700` dir, `0600` file), marking `log_incomplete` on write error or truncation while continuing to drain. Not a filesystem sandbox.
- **Dual output contract (foreground)**: `stdout` and `stderr` drain into one collector in observation order. Beyond `16 KiB` or `200` lines, prior bytes are flushed and subsequent raw bytes stream to `artifacts/<epoch>-<sha256(call_id)>.log` (model-supplied IDs are never used as path components). Archiving is best-effort: write failure keeps draining and sets `log_incomplete`; successful archives are byte-exact. Only when bytes are actually omitted between head and tail does display text insert an omission separator with the omitted byte count. UTF-8 replacement (including mid-codepoint cuts) applies only to model head/tail strings and UI previews, ensuring valid JSON strings on the wire.
- **Worktree snapshots**: `exec/turn_diff` pins Git HEAD separately at each endpoint and checks it again before returning. A private repository reads the source objects through `alternates`. Status uses a copy of the index with its original mtime. A fresh index starts from HEAD and overlays only dirty worktree bytes, including nonignored untracked files and symlink text. The comparison includes concurrent edits and commits. Renames count as a deletion and an addition. Submodules and nested repositories are excluded. Handoff keeps its separate direct Git probe.
- **Turn scan isolation**: Git uses the launch PATH, ignores inherited `GIT_*` variables and disables hooks, fsmonitor, paging and automatic maintenance. The private repository runs no user filters, external diff or textconv. If a cached blob may differ from its checkout because of a Git conversion, only that path gets status `unknown` and reason `Git conversion`. Ordinary LF edits keep their counts under `text=auto` or `text eol=lf`. Private directories under `/tmp/hanu-diff-<uid>` are owner-only, locked during use and removed after capture.

### 3.4 `hanu_mcp`: MCP tools over stdio

`Command.list` and `Command.call` each start one server in its own process group. The client runs an absolute executable with literal arguments in `/`, without a shell. A missing executable returns `SpawnFailed` on Linux and macOS. The client passes only `PATH`, `HOME` and explicit bindings, discards stderr and exchanges one UTF-8 JSON-RPC 2.0 message per line. The server runs as the user, without a sandbox. Only the L3 `hanu mcp` commands invoke this module. The runtime has no MCP dependency.

- **Negotiation**: Send `server/discover` with `2026-07-28` metadata. On a non-modern RPC error, send `initialize` once on the same child. After `3 s`, process any buffered lines before sending `initialize` and keep discovery open. Answer `ping` at any time. The first valid result wins, even a late discovery. Modern errors (`-32020` through `-32022`) stop negotiation. Require the tools capability. For `2025-03-26`, `2025-06-18` or `2025-11-25`, send `notifications/initialized` before using tools.
- **Tools**: Follow opaque cursors, including `""`, until absent or null. Skip and count names outside `[A-Za-z0-9_.-]{1,128}`. They still count toward the list limit and cannot be called. Reject duplicate callable names and incomplete lists. Preserve input schemas. Validate one JSON object before spawning for a call. Preserve typed content and distinguish `isError` from RPC failures. June and November add resource links and structured objects. Modern results require `resultType: complete` and allow any structured JSON value. Never fetch references or act on server instructions.
- **Shutdown**: On timeout or cancellation, try to send `notifications/cancelled` for the outstanding request, never for `initialize`. Close stdin and wait up to `250 ms` for the server to exit. If it is still running, send SIGTERM to the process group and wait up to `500 ms` more. As soon as the server exits or the grace period expires, send SIGKILL to the group before reaping the server. This stops remaining descendants before the group ID can be reused.

---

## 4. L2: Sole Control Plane & Generational Fencing (`hanu_runtime`)

- **Ownership**: Workers post events into `runtime/queue.zig`'s single bounded mailbox; `engine.zig` dispatches and commits. UI observers receive reports and never mutate the published head directly. After each committed batch, foreground or background, the runtime reports `published` with the new head; `reconcileTo` never does, so frontends commit only published history.
- **Turn files**: Capture runs only with `Options.record_files` or `Observer.files`. The first admitted Guard starts an asynchronous baseline at the launch path. Retries, steering and tool batches share it. The end scan starts when interactive `run` returns or the headless controller fixes the outcome, without delaying the result or handoff. Only the owner delivers files for the last published foreground head on the current lineage, including incomplete turns. Controls, background settlement and unpublished work have no file result. The app binds `Options.record_files` to `Session.appendTurnFiles` (§3.1). Capture adds no model input or JSON event. Startup removes abandoned, unlocked scan directories.
- **Headless JSON turn owner**: One controller calls `Runtime.run` and `drainCommands`, resets the turn meter, and numbers turns. It takes leading steering at quiescence so late steering can extend the same turn. It writes `result` and clears the active flag under the input lock. Pending navigation executes in order after that boundary; `reconciled` follows `result`.
- **Background tasks**: The same mailbox lock protects a 4-bit ready mask and 4 expected tokens, rejecting stale generations before setting bits. Workers never touch Store or UI — they only poke a nonblocking wake pipe. The foreground owner (or the UI taking over after the foreground worker exits) joins, publishes, and frees slots outside the lock at closed safe points without consuming the foreground terminal queue. True head changes and exit stop the foreground first, drop unpublished plans, and cancel/settle background tasks on the old branch (failing without moving `head` if settlement fails). `/segment` and foreground cancel do not kill background tasks.
- **Auto-wake**: Requires `Options.canTask()` and arms only after publishing real, non-blank human input (including first message, `/skill` expansion, or steering). A newly settled batch may produce a wake hint only if it contains at least one non-cancelled result; a single hint binds control epoch, published `head`, and last item ID, coalescing within the same epoch without queueing. Priority order: exit, cancel, navigation, and `EffectsUnknown` > human input > existing tool follow-up > new wake hint. Any request already covering that batch consumes the hint. Controls, `head`, credentials, and budget are rechecked both when idle and before opening a Guard; only one owner may send.
- **Session auto-budget**: `meta.json` persists `auto_used` (native integer `0..6`) and `auto_tripped` (bool), defaulting to `0` and `false`, strictly validated before tail repair. A fork inherits both values unchanged. Both reset only in the same `meta.json` write that publishes a human turn, clearing the in-process rapid-exit window. Explicit background-origin requests pre-charge once per logical request inside `begin` before issuing a Ticket; transport retries share the Guard, and failure/cancellation does not refund. Follow-up tool calls inside an auto turn also charge the budget until real human takeover; tool follow-ups of a human turn neither charge nor reset.
- **Rapid-exit circuit breaker**: Ordered by `.awake` monotonic completion time; within one human cycle, a 3rd distinct task finishing in `<= 2,000 ms` inside a `10,000 ms` sliding window trips the breaker (including normal/non-zero exit, signals, timeouts, and explicit launch failures counted as `0 ms`). Excludes human-requested cancellation, unstarted revocations, duplicate notices, missing evidence, and late items completed prior to reset. Latched atomically alongside settlement, suppressing even the current auto-send; never unlocked by cooldown, head navigation, or restart.
- **Two-tier fencing**: Cancel, `/rewind`, `/branch`, `/clear`, and `/segment` advance the runtime **Epoch**, invalidating older send credentials. Retries stay in the same Epoch and bump only **Ticket generation**; previews, completions, and wakes carry matching keys and recheck Ticket before send. On-disk drafts are separately fenced by the store's transactional epoch.
- **Head reconciliation**: Stops model/backoff tasks and reaps started Bash process groups first. Accepts only published batch boundaries; clearing intents requires all returned results for that epoch. `selectHead` atomically publishes the new ref and restores closed context, `cwd`, and exported environment. `reconcileTo` resets the link, clears Steering (parks it on interactive cancellation), and syncs the meter before any fallible frontend notification, then reports cwd/branch/`.idle`. `--resume` recovers the same lineage from disk with a fresh transport link.
- **Steering**: Ordinary inputs submitted while busy share one FIFO (16 including in-flight submissions). Interactive submissions receive non-reused IDs under the mailbox lock. The owner consumes them in order as `user_message(source = .steer)` when taking the next request snapshot; retries or interruptions cannot make them recallable again. Recall removes only the expected tail ID after the empty editor accepts the original text. If typing, paste or an overlay wins the race, the item stays queued. Unconsumed text never enters the session or headless events.
- **Paused inputs**: Interactive cancellation (`Esc`, `Ctrl+C` or `/cancel`) parks all unconsumed items, even mail overtaken by a saturated cancel. Background tasks can settle without sending. Recall all items to empty the queue, or send a new message to resume in FIFO order, paused items first. Blank input, local inspection and rejected submissions do not resume it. Successful `/rewind ID`, `/branch`, `/clear` and `/segment` discard the old queue. Unknown effects, missing credentials, unusable sessions and exit also clear it; neither acknowledgment nor restore replays it.
- **Headless JSON input**: The first idle user reserves a turn. Active steering uses the runtime's 16 slots; overflow and lines following a cancel wait in a 16-entry FIFO for later turns. The reader parses one line ahead when the FIFO is full: it handles a cancel immediately or holds a non-cancel line until space is available. A duplicate cancel is ignored until the turn ends. A cancel with no active or reserved turn reports `NoActiveTurn`.
- **Run limits**: `-p` and `--json-events` accept `--max-turns` (1–10000 completed responses), `--max-cost` (positive USD, up to six decimal places), `--timeout` (positive integer followed by `s`, `m`, `h`, `d` or `w`, including idle time) and `--hard-limits`. Flags override `HANU_MAX_TURNS`, `HANU_MAX_COST`, `HANU_TIMEOUT` and `HANU_HARD_LIMITS` (`1` or `0`); these are not file keys. By default the last tool receipt carries one combined notice per newly reached set. Only publication counts: if the notice would exceed 8 MiB, omit it and try again on the next receipt. Unknown cost only warns (`known:false`); a missing price sets `start.limits.cost_enforced:false`. Hard mode refuses an unpriced cost cap at startup (`CostUnenforceable`), blocks before a new turn or retry when a cap is reached or cost becomes unknown, and cancels active work on timeout. An idle deadline emits `limit` with `idle:true` and no `result`.

- **Worker limits**: Each Bash launch, including a background task, receives the remaining `HANU_MAX_TURNS` (own responses), `HANU_MAX_COST` (own plus reported worker costs), `HANU_TIMEOUT` (whole seconds with `s`) and, in hard mode, `HANU_HARD_LIMITS=1`. Unknown cost omits the soft cap and leaves no hard allowance. At `0` or `0s`, a hard child refuses startup (`BudgetExhausted`, exit `3`); a soft child emits `limit` at startup and adds a notice to its first tool receipt. Explicit child flags can raise the inherited limits.
- **Accounting**: Bash receives `HANU_AGENT_LEDGER` (the session's `agents/<parent_run>/`, mode `0700`) and `HANU_AGENT_RUN` (the parent's run ID). After each charge and at exit a headless child atomically replaces its `0600` report, keyed by a fresh random run ID even on resume. For notices and hard checks the parent counts only its own run's direct children, including their reported descendant costs. A grandchild's spend reaches the parent only when the child next writes its report, so a background child's descendant costs can lag. A hard parent stops sending once the reported sum reaches the cap. Each child enforces its own cap, but concurrent children each get the entire remainder. A child that dies before reporting, a missing or deleted report, a non-Hanu worker, missing ledger variables or truncation under soft limits can all cause undercounts. Bash runs as the same user and can change the reports. Enforce strict caps at the gateway.

- **Agent note**: When enabled, the soft notice asks the model to write progress, remaining work, next step and pitfalls to `$HANU_NOTE_FILE` before stopping. Only foreground Bash receives the path. The request grants no extra turn. Hard limits suppress it even if configured. The host accepts only a regular UTF-8 file modified since launch, never a symlink.

---

## 5. L3: Isomorphic Frontends, `omp`-Inspired `libvaxis` TUI & Full `herdr` Support

### 5.1 Minimal Configuration (`config.zig`, Essential Keys + `retry` Block Only)

`Options.canTask()` requires the recovered Advisor role, an interactive session and `transport.Options.supportsBackground()`. Only Responses supports background results. On Chat the engine omits task instructions, creates no staging files and never arms auto-wake. `/bg` returns `TaskUnavailable`. The `hanu task` CLI never reads the session — it accesses only the invocation-private directory via `HANU_TASK_STATE` / `HANU_TASK_STAGING`, takes a timed lock on the pinned state FD, folds operations in order, and atomically replaces staging; the host seals and rechecks after Bash exits. Operations are accepted only on exit `0` and take effect on batch publication. Cancelling a staged `watch` prevents launch; cancelling a running task does not free its slot prematurely.

Precedence from highest to lowest: **CLI flags > `HANU_*` environment variables > launch-dir `.hanu/config.json` > user config > built-in defaults**. User config is absolute `$XDG_CONFIG_HOME/hanu/config.json`, else absolute `$HOME/.config/hanu/config.json`. `/retry [on|off|status]` is runtime-only and never modifies config files.

**Command line.** Bare verbs start or check things: `hanu [agent|advisor]`, `probe`, `task`, `usage --agents` and `help`. `hanu usage --agents [SID] [-f table|json] [-c COLUMN]` lists all worker runs in that session and ends with a `total` row. Without SID it reads `$HANU_AGENT_LEDGER` inside Hanu Bash. `cost` and `children_cost` are separate sums in micro-USD. State is managed through objects with actions: `session list|show|log|rm|prune|export`, `model list|show`, `skill list|show`, `mcp ls|show|call` and `config show|get|set`; `hanu help OBJECT [ACTION]` prints the same page as `--help`. Every `list` and `show` prints a table by default, also when piped, and takes `-f table|json` and a repeatable `-c COLUMN`; column names are both table headers and JSON keys. On a terminal, a row that would wrap cuts its last free-text column (such as `first_message`) with an ellipsis at a display-width boundary; IDs are never cut, and a pipe gets whole values. `model` JSON keeps its versioned envelope (`version`, `query`, `sources`, `models`, `warnings`, `error`), and `-c` trims each model to the picked columns. `-C DIR` must come first. At the top level `-c`/`--continue` resumes the newest session of the directory that no running Hanu holds (of the given role after `agent` or `advisor`); after an object action `-c` picks a column. `config show` lists each key's effective value and the layer that set it (`default`, `models.json`, `user`, `project` or `env`) and hides header values. `config set KEY VALUE` validates the file as the layer it writes; `--project` writes `.hanu/config.json` and refuses the user-only keys below. The removed `hanu log`, `hanu models` and `hanu skills` are unknown commands whose error names the replacement.

**Model catalog.** Version 1 `models.json` lives beside the user and project configs. Project entries override individual user fields by exact model ID. Validate the merged pairs and efforts. `hanu model list` and `show` include `api` and `profile`; `show` reports their sources. Neither model names nor `/models` responses select an API. Missing or `"unknown"` API warns and selects Responses.

`"api":"chat_completions"` requires `"profile":"deepseek"` or `"profile":"glm"`. Other APIs reject `profile`. Both profiles enable `thinking.type:"enabled"` and accept `reasoning_effort` of `low`, `high` (default) or `max`. DeepSeek requests `stream_options.include_usage:true`. GLM sets `thinking.clear_thinking:false` and `tool_stream:true` and omits `stream_options`. Both use `stream:true` and omit Responses-only fields.

**MCP commands.** Each command starts fresh stdio servers. `-f`/`--format table|json` and repeatable `-c`/`--column COLUMN` work on all three actions. Projections preserve column order. Put `--` before a dash-leading tool name, after all options. Pipes keep the same defaults.

- `hanu mcp ls` contacts servers sequentially. It prints `server`, `tool`, `status` sorted by server then tool. JSON is an array. Empty or failed servers get a null tool and status `live` or `unavailable`, respectively. Keep successful rows on partial failure. No servers gives just headers or `[]`.
- `hanu mcp show SERVER TOOL` lists the named server's tools and prints `server`, `tool`, `description`, `input_schema` for the exact match. JSON is one object.
- `hanu mcp call SERVER TOOL JSON` takes one JSON object (`{}` for no arguments). It calls once, without listing first. Plain output preserves text order and line breaks, escapes terminal controls and substitutes `[image]`, `[audio]`, `[resource]`, `[resource_link]` or `[structured only: use -f json]`. `-f table` alone keeps plain output. `-c` selects fields. `-f json` returns one object with `server`, `tool`, `is_error`, `content`, `structured_content` unless projected. Re-encode schemas and results as JSON, preserving typed blocks and base64.

Exit `0` on success, `2` for usage errors including bad argument JSON, `130` on interrupt and `1` otherwise. A missing or empty environment variable fails only that server, never with `77`. Report `MissingEnvironment` with the server and variable names before starting the server. Print tool errors (`isError: true`) and exit `1`. Omission means false. Report RPC errors on stderr by server, method and numeric code, never the payload. Warn if a lost reply leaves effects unknown. Do not retry.

Even `ls` runs programs as the user without a sandbox. They can read files or detach. Bash can read MCP credentials. A server can misuse inputs, mislead the model or echo secrets into Bash archives (§3.3). Replies grant no authority. Never fetch URIs or schema references.

**MCP configuration.** `mcp_servers` is a user-only map. `config set` replaces it, and `config show` and `get` reveal only names and transports. A project value of `null` inherits. Any other project value, including `{}`, fails before spawn. Chat validates definitions offline. MCP reads only this setting from both layers and needs no model credential.

Each entry requires `"transport":"stdio"` and an absolute `command`. Optional `args` (literal strings) and `env` (target name to `MCP_` variable name) default to empty. Names in `env` use shell variable syntax. Targets cannot be `HOME`, `PATH` or start with `LD_`, `DYLD_` or `HANU_`. Reject unknown or duplicate fields, control characters and invalid UTF-8.

**Trust Boundary (V0)**: Projects can silently override `skills_dirs`, but never `base_url`, `api_key_env`, `worker_api_key_env`, `mcp_servers`, `extra_headers`, or `aa_api_key_env`: every command that reads one of these keys rejects a non-null value in the launch-dir `.hanu/config.json` with `InvalidConfig`; commands that do not read it ignore it. Only user config can set `mcp_servers`. Other protected keys may have environment or flag overrides; `aa_api_key_env` and `worker_api_key_env` have environment overrides (`HANU_AA_API_KEY_ENV` and `HANU_WORKER_API_KEY_ENV`) but no CLI flags. Neither catalog can set the base URL or credentials. Hanu rejects `Authorization`, `x-api-key` and `anthropic-version` in extra headers, ignoring case. The worker source must name a non-reserved variable with a nonempty value different from the parent key. A child using `HANU_WORKER_KEY` ignores the worker setting and does not forward the key. Without a credential, `hanu -p` prints `SKIP` and exits `77`. Review unfamiliar project configs before supplying credentials or running models; Bash runs as the current user without approval prompts or sandboxing. Default configuration:

```json
{
  "base_url": "http://127.0.0.1:8317/v1",
  "api_key_env": "HANU_API_KEY",
  "worker_api_key_env": null,
  "mcp_servers": {},
  "model": "gpt-5.4",
  "context_window": 0,
  "context_budget": 0,
  "theme": "main",
  "reasoning_effort": "medium",
  "transport": "auto",
  "store": false,
  "handoff_note": false,
  "ws_soft_ttl_s": 2700,
  "ws_idle_ttl_s": 480,
  "retry": {
    "enabled": true,
    "max_attempts": 11,
    "initial_delay_ms": 1000,
    "max_delay_ms": 60000,
    "backoff_factor": 2.0,
    "jitter": true,
    "respect_retry_after": true,
    "retry_on_midstream_drop": true
  },
  "skills_dirs": ["~/.agents/skills", ".hanu/skills"],
  "extra_headers": {}
}
```

`handoff_note` defaults to `false`. Override it with `HANU_HANDOFF_NOTE` (`true`, `false`, `1` or `0`) or `--handoff-note` / `--no-handoff-note`. Explicit `--hard-limits --handoff-note` is a usage error. Even with `--no-handoff`, `start.handoff_note` reports whether the note is active and `start.note_file` gives its path when active. `result.note_file` is `null` unless the agent wrote a readable note this turn.

`context_window` (`HANU_CONTEXT_WINDOW`, `--context-window N`) configures model capacity (`0` = unknown). `context_budget` (`HANU_CONTEXT_BUDGET`, `--context-budget VALUE`) configures an optional soft budget. Both merge independently across layers before final conversion and range checks — e.g., user config `{"context_budget":0.5}` combined with `--context-window 200000` resolves to `100000` tokens.

- Integer `0`: disabled by default; `--context-budget 0` also disables an inherited value.
- Positive integer: absolute token count. Valid even when capacity is unknown; when capacity is known, must not exceed it.
- Fraction strictly between `0` and `1` (e.g., `0.25`): requires a known capacity. Multiplied by final capacity and rounded once; result must be strictly greater than `0` and strictly less than capacity.

In JSON, `context_budget` must be a number (not a string or `null`). All sources accept strict ASCII decimal syntax only: `0`, a positive integer without leading zeros, or `0.` followed by at least one digit not all zero. Signs, scientific notation, and leading/trailing whitespace in env/CLI values are rejected. Fractions compute exact decimal arithmetic and round once at the end.

Invalid budgets in valid JSON, env vars, or CLI flags fail with `InvalidConfig`. File-level JSON syntax errors (such as bare `010`) keep standard parse diagnostics; missing CLI option values report `MissingOptionValue`. These lexical rules apply to `context_budget` only and do not alter `context_window`.

Each model entry in `models.json` may set `"price":{"input":1.25,"cached_input":0.125,"output":10}` in USD per million tokens. `input` and `output` are required; `cached_input` defaults to `input`. Rates are nonnegative JSON decimals without exponent notation and with up to nine fractional digits (trailing zeros do not count). A project price replaces the whole user price for the same model. `hanu model show ID` shows the configured rates and their source; `hanu model list -c price` adds them to the table. AA benchmark prices are informational and never used to calculate cost.

### 5.2 Single Authoritative `libvaxis` TUI (No Pseudo-Dual-Mode, No Wrapper Shells)

The sole interactive frontend draws inline on the primary screen, directly with `vaxis.Window` / `Style` / `Key`; the main view never uses the alternate screen. Finished cells are printed once into the terminal and reach native scrollback by scrolling (a width change or a shorter screen prints them all again, see **Region**); a bottom-anchored live area holds everything still changing. One cell layout (`cells.zig`) paints three sinks: committed rows, the live area, and the `Ctrl+O` viewer. `region.zig` owns the region and `slash.zig` the `/` command popup. Every surface (cells, status row, dock, search panel, popup, overlays, viewer) draws its glyphs, rules, hints, aligned columns, selected row and panel header through one component module, `ui.zig`; a source-scan test keeps raw glyphs and hand-built rules out of the other files. Card layout and wrapping compute against terminal width; `render_text.zig` preserves visible SGR styling while stripping state-mutating escapes. Only `diff` / `patch` fenced blocks and unified diff hunks receive add/remove coloring; ordinary Markdown lists do not. Keys, resizes, and phase transitions wake drawing immediately; passive text/reasoning/tool previews coalesce within a `1000 ms` window. Idle loops block waiting for events; exit prints the session ID plus `hanu --resume` and `hanu session log` commands on the primary screen, after the terminal is handed back (see **Terminal lifecycle**).

**Live area, top to bottom**: cells still in flight, the `Ctrl+R` history panel, the status row, background tasks, queued inputs, top rule, 1–4 line composer, bottom rule, and a single-line identity/meter footer. The first terminal row stays with the committed transcript; a taller in-flight stack shows its newest rows under `… N lines above`. Very short terminals keep the composer and cursor first, then the status row and footer. Mouse reporting is off in the main view: the wheel, drag/double/triple-click selection, and `Cmd`/`Ctrl`-click on links are the terminal's own. The `Ctrl+O` viewer, `Ctrl+T` Progress, Pager, `/logs`, `/context`, `/help`, and the `/rewind` picker are full-window views on the alternate screen with mouse reporting on; closing one restores the region.

**Commit rule.** A lineage cell commits only after the runtime reports its batch as published (`Report.published`, emitted after each foreground or background commit). Answers and incomplete turns count as published; local notices commit when they reach the front. A cancel or `/segment` (same head) drops the unpublished cells. `/rewind`, `/branch`, and `/clear` (new head) scroll the visible rows away, then print a divider and the restored lineage.

**Region.** Startup asks the terminal for the cursor row (`CSI 6n`, 500 ms). A resize event with unchanged rows and columns is ignored. A width change or a shorter screen does what Claude Code does: Hanu clears the screen and the terminal's scrollback (`ED 2`, `ED 3`, cursor home), prints the whole transcript again at the new size from the cell model, then the live area, all in one write inside a synchronized update. Terminal output from before Hanu started is lost with the scrollback, and after `/rewind`, `/branch` or `/clear` only the current page is printed again. A taller screen keeps the region: Hanu asks for the caret and moves the live area down. A reply that does not arrive within 200 ms, or that arrives after another resize, counts as a failed query and Hanu reprints. While a full-window view holds the alternate screen, work on the primary screen waits; closing the view, or exiting, first brings the region to the current size. Apart from a reprint, Hanu never moves above its region, never erases upward, and never clears scrollback.

**Terminal lifecycle.** One teardown hands the terminal back. It leaves the committed rows on the primary screen, turns off the alternate screen, mouse reporting, the pointer shape, bracketed paste and the kitty keyboard, sends hc `clear`, and restores the line discipline Hanu found. A second call does nothing, and nothing changes the terminal's modes again unless `fg` gives the terminal back to Hanu. Exit runs it before shutdown joins the worker and the background slots, so a slow turn or a Bash call being reaped does not keep the terminal in raw mode or on the alternate screen. Cells those joins and the stopping background slots publish, such as the interruption notice of a canceled turn, follow as plain lines, then the exit line. Both are written only if, right before them, Hanu's process group is in the foreground of a terminal that has not hung up. Otherwise Hanu writes nothing more to the terminal: the plain lines are skipped, standard output and error go to `/dev/null` when they are terminals, so the exit line and held log lines are dropped, and a `/resume` relaunch does not start.
- **SIGTERM, SIGHUP.** The same exit path as `/exit`. The handlers for these and for SIGWINCH only record the signal and write to the wake pipe. The main loop takes the record before it joins a worker, takes the terminal back or paints; the caret wait takes it before it reads the terminal. A signal during the startup caret wait exits before the first frame. Before the wake pipe closes, the handlers are removed and any still running on another thread has finished. A terminal read that ends or fails, as after a hangup, exits the same way as SIGHUP, during a caret wait too, before anything is painted. After either, a teardown write that would block is dropped and the line discipline is restored without waiting for output to drain.
- **`Ctrl+Z`.** Raw mode turns `ISIG` off, so it arrives as a key. Unless pasted, it is taken before any overlay: Hanu hands the terminal back, drops the rest of the input read with it, and stops as the shell's job. Until its process group owns the terminal again, checked on each wake and every second, Hanu does no terminal I/O: after `bg` a running turn goes on without drawing, and SIGTERM exits without writing to the terminal, even under `stty tostop`. In the foreground it takes raw mode and its modes back, asks for the caret, and starts a new region there without `ED 2` or `ED 3`; the old region's rows stay above the shell's lines. A signal that ends Hanu before that region starts restores the modes and paints nothing of the old region, whose rows may have moved. An open full-window view comes back on the alternate screen.
- **`/resume` relaunch.** `exec` runs after teardown and the exit line. If it fails, stderr shows `could not relaunch: ERR · hanu --resume ID` once, and Hanu exits with status 1.
- **Not guaranteed.** A panic resets the basic modes and the line discipline, best effort, and leaves the descriptor open; a panic on another thread first waits for a teardown in progress, and a teardown after a panic does nothing. SIGKILL, a terminal that is already gone, a write blocked before a signal arrives, and a job-control change between the ownership check and the write it guards are not covered. After `Ctrl+Z`, if SIGTERM arrives after `fg` but before the caret reply, teardown's reset (`CR` and `ED 0`) can clear shell output printed below the cursor.

**Cells**: a session header with a pixel chick, `Hanu` and the build version (the short commit hash before the first release), model · effort, and cwd (branch); user messages on a `❯` bar; answers under `◆`; folded reasoning as `◇ Thought · size (ctrl+o)`; one cell per Bash call; a turn summary row (calls · time · tokens · issues); and the turn's changed files below it.

- Up to four rows below the transcript show background tasks in slot order, in aligned columns: ID, one-line command preview, state with its clock, and the last line of a running task's output, read from its archive at most once a second. `staged` and `cancel staged` await publication, `cancel requested` awaits shutdown, and `ready` awaits settlement. `unknown` has no inferred command or elapsed time. Running tasks show elapsed time from their own start against the timeout only while the foreground is working; otherwise the rows show a static state and timeout limit. Short screens fold extra tasks into `+N`, then fall back to `bg N` on the status row to preserve the last transcript row. Empty rows take no space.
- On Responses, interactive Advisor lets the user keep chatting while background tasks run. Auto turns never disturb the composer, cursor, or input history; `Enter` still steers. Exhausting the 6-request budget shows `Auto paused 6/6 · send a message`; rapid-exit tripping shows `rapid exits · /bg · send a message`; natural completion emits `done`, pending tool results emit `blocked(question)`, never masking `EffectsUnknown`, auth, or provider errors. Running tasks keep finishing and can be inspected/stopped via `/bg`.
- Queued inputs sit directly above the composer, below background tasks. The last three single-line previews appear in order, with `+N` for earlier items and `›` on the editable tail. Neither section reserves space when empty.
- The status row shows `◇ <command> · 41s · esc to interrupt` while busy (`◇ working` before the first call), or retry wait, errors, pending effects, and transient feedback; `steer N` appears only when no queued rows fit, and `bg N` only when no task rows fit. While busy with a plan, the row ends with `todo 3/6 ▸ <current item>`, cut to the width; anything that replaces the busy state (errors, retries, pending effects) drops it. Elapsed time progresses through seconds, `XmYs`, and `XhYm`. Transient feedback never overwrites errors, incomplete turns, pending effects, or retries. Idle with nothing to report, the row takes no space.
- The footer reads `◆ Hanu  model · effort · cwd (branch) · ctx ~14% · 150k/922k` (`◆ Hanu Advisor` for advisors). The `last_in/capacity` count shows only at 100 columns or more; narrower screens then drop the cwd, effort, and model in turn. Unknown capacity shows `ctx 1.2k/?`. When valid measured input reaches or exceeds `soft_budget`, the context figures tint `warning` (the percentage still divides by capacity). Edited/stale readings or working files reaching `6 MiB` switch to `edited · file …` or `file …`. Segment number, exact cache counts (including `0*`), cumulative totals, cost, and turn count live in `/context`.
- Whole `<hc from="ID">…</hc>` user messages render as `❯ hc:ID  …` with optional shortening of standalone deep paths; input history, link targets, and model messages retain verbatim text. Viewer drag selection follows actual rendered graphemes and columns without copying omitted command prefixes; `/copy` and log inspection never read shortened previews.

**Each Bash call** is its own cell: `● Bash(cmd)` with the command cut to one line, output under `⎿`. Output keeps its SGR styling. A running call shows its last 3 lines; the live area shows a finished call it cannot commit yet as one row (`● Bash(ls) · exit 0 · 1.2s`). A finished call shows its first 5 lines and `… +N lines (ctrl+o to expand)`, with the archive size when archived. Failures show their tail instead: the last 6 lines under `exit N` for a non-zero exit, the last 4 under the label for timeouts, unknown outcomes, missing exit codes, and incomplete logs, and the last 3, muted, for a cancel. The `Ctrl+O` viewer shows every call expanded. The turn summary counts `no exit` and unreaped `unknown` separately.

**Turn files** follow the turn's last cell: the summary of a finished turn, or the incomplete answer, interruption or last call of a turn that stopped. The owner delivers them through `Observer.files` (§4). A navigation retires the capture before the runtime reports the interruption, so files that arrive while the turn still works wait in the view until the status leaves `working`; Git never delays the last cell or rewrites scrollback. `View.restore` registers the callback with its own view pointer. The callback copies the files under the view lock and appends one summary cell, once per head, only while the view shows the session's lineage. Clean turns and directories outside Git show nothing. The cell reuses the Bash body: up to five files, each a header such as `src/界.zig  +3 −1` (path in `text`, added in `success`, deleted in `error`), then the first five wrapped hunk rows under `⎿` and `… +N lines (ctrl+o to expand)`, then `+N files`. `@@` rows use `focus`; `+` and `-` rows lie on `diff_add_bg` and `diff_del_bg`, a wrapped row keeping its line's colour. `Ctrl+O` shows every retained file and hunk. A narrow header elides leading directories (`…/src/界.zig`), then drops the counts, then cuts the name on a grapheme. Paths show control bytes, invalid UTF-8 and the backslash as escapes (`\x1b`, `\n`, `\\`); hunk lines lose terminal escapes and SGR, and an escape never runs past its line. In `warning`: `Diff unavailable (timeout)` (or `too many dirty paths`, `dirty data over 16 MiB`, `scan incomplete`, `snapshot failed`) for the whole turn, `PATH  unavailable (binary)` or `(file too large)` for a file, `patch unavailable (size limit)` under a header that keeps its counts, and `File list truncated`. A resumed session, and any rebuilt lineage, reads back each turn's `turn_files` record through the session's index (§3.1) and shows its headers in the same cell after each turn, without hunks.

Simple search, read, and Git invocations may summarize in the header as `search`, `read`, and `git <subcommand>`, abbreviating only unambiguously path-typed arguments relative to `cwd` or `HOME` (never search patterns); compound or multiline shell commands are not interpreted beyond single-line truncation. None of this affects executed arguments, raw logs, events, or persistence.

Theme selection follows `--theme NAME` → `HANU_THEME` → project config → user config, defaulting to `main`. Config validates `^[a-z][a-z0-9_-]{0,31}$` and passes the resolved user config directory to the TUI; `-Dtui=false` neither depends on `libvaxis` nor loads theme files. Built-in `main`, `moon`, `dawn`, and `mist` keep main canvas and composer transparent; `mist` uses light blue accents tailored for Rosé Pine Dawn terminal backgrounds (`#faf4ed`).

The TUI loads user themes strictly from `${XDG_CONFIG_HOME:-$HOME/.config}/hanu/themes/<name>.json` (absolute root only, regular file, `<= 16 KiB`). Projects may select a theme name but cannot supply palettes. User files override same-named built-ins; built-ins are checked only when no user file or config dir exists. Unresolvable themes at startup fail with `InvalidTheme` without leaving an empty session directory or deleting `--resume` targets; runtime failures report on the status row while keeping the active theme, draft, and cursor.

For example, save to `~/.config/hanu/themes/sky.json` and run `/theme sky` (re-running reloads the file without a file watcher; Markdown caches semantic roles rather than RGB so switching redraws directly):

```json
{
  "base": "mist",
  "vars": { "ink": "#164767" },
  "colors": { "user_fg": "ink", "link": "ink", "composer_bg": "" }
}
```

`base` is optional and references a built-in palette only (no recursive file loading). `vars` is optional and accepts `#RRGGBB` or `""` (terminal default / transparent background). `colors` is required and accepts literal colors or var references. Unknown keys, undefined vars, and invalid values fail validation. Omitting `base` requires all 21 roles:

- Text & structure: `text`, `subtle`, `muted`, `border`, `accent`.
- Backgrounds: `tool_bg`, `overlay_bg`, `user_bg`, `selection_bg`, `composer_bg`, `diff_add_bg`, `diff_del_bg`. Transparent images composite over `tool_bg`, else `overlay_bg`, else `#1f1d2e`.
- Foregrounds & status: `user_fg`, `user_border`, `focus`, `link`, `tool_cmd`, `code`, `success`, `warning`, `error`.

When `--resume` or head changes rebuild history, incomplete model turns explicitly mark `[incomplete — not in model context]`; Bash cards strip only the appended single-line `[meter …]` while preserving any trailing context-edit rejection diagnostics.

| Action | Semantics |
|---|---|
| `Enter`; `Alt/Shift+Enter`; `Tab` | Submit (queues while busy); newline; complete command/Skill/theme. Newlines inside Bracketed Paste do not submit. Invalid controls, unmatched Skills, or full queues preserve draft text and cursor |
| `Left/Right`, `Backspace/Delete` | Move or delete by grapheme cluster without splitting combining marks or ZWJ emoji |
| `Ctrl+Y`, `Alt+Y`; `Ctrl+_` | Text erased by `Ctrl+U`, `Ctrl+K`, `Ctrl+W` or `Alt+Backspace` (not `Backspace`/`Delete`) enters an 8-entry kill ring. `Ctrl+Y` yanks the newest at the cursor; `Alt+Y` right after a yank swaps in the next older entry, wrapping. `Ctrl+_` (also sent as `Ctrl+/` or `Ctrl+7`) undoes the last draft edit and restores the cursor: typing coalesces per word, a paste or a yank with its `Alt+Y` swaps is one step, at most 64 steps and 1 MiB. Submit, `Ctrl+C` clear, history recall, completion and `Alt+↑` drop undo steps; no redo |
| `Ctrl+R` | Searches input history newest first (substring, ASCII case-insensitive). The composer row shows `search: QUERY` and `N/M` or `no match`, so the search stays visible on any screen; when rows allow, a panel above the status row lists up to four matches. Typing narrows; `Ctrl+R`/`↑` steps to an older match, `↓` to a newer one. `Enter` loads the match without sending, like a history recall (`↓` returns to the draft); `Esc`/`Ctrl+G` close and keep the draft; `Ctrl+C` closes and also cancels while busy; any other editor key loads the match, then acts. `Ctrl+P` and keys with no binding leave the search open. Query up to 256 B; no match keeps the draft. Text loaded from history or the queue turns Plane 16 private-use characters into U+FFFD |
| Large Bracketed Paste | A paste of at least 20 lines or 2 KiB shows as one `[pasted N lines]` token (`[pasted N KiB]` for one long line). Cursor moves, `Backspace`/`Delete`, kills and undo treat it as one unit; the kill ring keeps the pasted text. Sending expands every token, so the session, transcript, queue and history hold the full text, and the 64 KiB limit counts it. Up to 256 tokens and 1 MiB per draft until it is sent or cleared; beyond that a paste stays text |
| `/` | Opens a grouped command popup above the composer. `Tab` completes, `Enter` runs; `Esc` closes the popup before it can cancel a turn. `/exit` exits like a double `Ctrl+C` |
| `Ctrl+O`; viewer `Ctrl+T` | Opens the full-window transcript viewer on the alternate screen with every cell expanded. Inside it, `Ctrl+T` shows or hides thinking, `y` copies the selection, `PgUp/PgDn`, `Home/End` and the wheel scroll, drag selects, and `Esc`/`q`/`Ctrl+O` close |
| `Ctrl+T` | Opens Progress: one row per line of work (`main`, each background task) with a state dot, ID, title, a todo bar or state word, and elapsed time; running lines first, then waiting and failed, finished ones folded into `N done`, the session cost flush right. `1`–`9` jump, `↑↓` select, `Enter` expands one line into its todo items (done dim with the time taken, the current one with its clock and `now`, pending dim); `PgUp/PgDn` and the wheel scroll; `o` follows the selected line read-only and live (main's recent cells, or a task's command and output tail; a task that finishes stays, with its last output), `[` `]` step between lines, `Esc` goes back, then closes |
| `/context` | Opens Context, a read-only snapshot of the committed `working/context.jsonl`: one row per context row, largest first, with rank, kind (`user`, `answer` for assistant text, `call` for an assistant row with tool calls, `bash`, `note`, `bg`), turn, a one-line preview with control bytes removed and a call's command first, a share bar, size, and share of the file. A row of 4 KiB or more that holds at least a tenth of the file shows its kind and size in the warning colour. The header carries the input share (`ctx ~14% · 150k/922k`), the file size and fill, and the soft-budget share, flush right; the file fill reads the same as in the ledger; one dim line above the key hints carries the turn, cost, cumulative and last-turn tokens, edit count, blobs, cwd and environment delta. `↑↓`, `PgUp/PgDn` and `Home/End` select; `r` switches between size order and file order and keeps the selected row; `Enter` opens the row in full, and `i` the view `/context` showed before the list: the whole ledger (head, rows, notes, user counts, exact figures, wire) above the raw file, titled `Context · working/context.jsonl (read only)`; in both, `/` finds, `y` copies and `Esc` goes back; in the list `y` copies the file and `Esc` closes. As the window narrows, whole columns drop in a fixed order so none overlap: the preview, the bar, the turn, the share, the kind, then the size |
| `Ctrl+P` or `/pager` | `Ctrl+P` opens `/logs` when multiple calls exist or Pager directly for a single call. `/logs` starts unfiltered; `/pager` opens the current call. In `/logs`, `Enter` opens output; `c` opens the raw `Bash command` page from list or Pager; `b` / `Esc` returns to `/logs` preserving filter, selection, and scroll. Large archives window `512 KiB` at a time with byte ranges; initial & `Home` show file head, `End` seeks the true tail |
| `/logs` `f` and `/` | `f` toggles all vs. non-zero/hard anomalies (including incomplete logs); `/` filters live over `#N`, full command, and retained sanitized output without reading archive middles (up to 256 B; smart-case on ASCII uppercase). `Enter` confirms, empty clears, `Esc` cancels; original `#N` indices stay intact. Use Pager `/` to search full archives |
| `PgUp/PgDn`, `Home/End`, wheel | Main view: with a draft `Home/End` move to the composer line start/end; with an empty draft `PgUp` opens the viewer one page up and `Home` opens it at the top, while `PgDn`/`End` do nothing. The wheel scrolls the terminal's own scrollback. Inside the viewer and other full-window views, they scroll that view; wheel, drag-selection, and scrollbar share one scroll position live; width changes re-anchor by body byte offset or search hit. Outside search edit mode, `q` closes overlays; `Esc` returns to source list first, else closes, never interrupting background turns |
| Left-drag, double-click, triple-click | In the viewer, Pager, Context, and Help, selects text, word, or logical line, copying on release; single click clears selection. Dragging to top/bottom scrolls one row per drag event with no idle timer. In the main view these are the terminal's own selection |
| Thin right scrollbar (viewers only) | Checks overflow against full width and decides once per frame whether to reserve the rightmost column; clicking the track jumps, dragging scrolls without triggering copy |
| `/copy`, `/copy code`, `/copy bash` | Copies latest non-empty assistant answer, last complete fenced code body in that answer (preserving trailing newline), or latest returned Bash output (rejects in-flight, unknown, or incomplete logs; verifies archive size against observed bytes and rejects mismatch, short read, or `> 1 MiB` rather than copying truncated fragments; restores inline output stripping only appended receipts, never user-printed `[meter …]`). Invalid args keep draft & cursor. Tab-completed, no model request, no session write |
| Overlay `y` | Copies selection in Pager, Context, or Help; with no selection copies loaded body (current archive window only). Fixed/scrolling metadata is excluded; empty range does not degrade to full-text copy on the same keypress. Inside `/` search, `y` types normally |
| Main view `Alt+↑` | Take back the newest unsent input with an empty editor outside history browsing. Restores the original multiline text or `/skill NAME` with the cursor at the end, without duplicating history. Plain `↑`/`↓` are unchanged. Requires a terminal that sends Alt-modified cursor keys |
| Main view `Esc`, `Ctrl+C` | An open viewer or overlay takes them first, then the `/` popup, then the editor. In the editor both cancel while busy. When idle, `Esc` does nothing; `Ctrl+C` clears draft, and double `Ctrl+C` within 1.5 s on an empty draft exits (never copies). Malformed or oversized mouse frames never swallow non-paste interrupts |
| `Ctrl+Z` | Unless pasted, suspends Hanu from any view as a shell job; `fg` brings it back below the shell's lines, `bg` keeps a turn running without drawing (see **Terminal lifecycle**) |
| `Ctrl+Click` | In the main view, `Cmd`/`Ctrl`-click is the terminal's own. In the viewer and overlays, opens links directly via `open` (macOS) or `xdg-open` (Linux) without a shell (max 4 in-flight openers; reports busy rather than queueing). Falls back to OSC 52 copy over SSH, headless Linux, or missing opener; updates status row on exit without overwriting newer feedback |
| `/rewind` or `/rewind ID`; `/branch NAME [ID]` | Opens committed boundary picker (`Enter` selects) or rewinds directly; creates/switches session branches (`ID` may be `root`; never touches Git) |
| `/resume`; `/rename [NAME]` | `/resume`, and `hanu --resume` without a session ID right after the session header, opens a picker of this directory's sessions, newest activity first, laid out like Claude Code's: a `▔` edge, the `Resume session` title, the search line (`⌕ type to search`) with the scope dim under it (this directory's name, the last part of the current session's launch directory, or `all projects`, followed by ` · BRANCH` while `Ctrl+B` is on), then two lines per session and a blank line between them. Line 1 is the name or first message, cut on a whole character at the window's width; line 2, dim, is the last activity (`3m ago`, `2h ago`, then the UTC date), the Git branch of the session's latest launch, the role when it is not `agent`, the journal size, `bg` while the session has background tasks registered and not settled, and its state. The list reads each journal only up to its first user message, so a long session costs no more than a short one, and takes the last activity from the journal's modification time. The current session is marked `current`, and is not listed before its first message or a name; the empty session a `hanu --resume` leaves when it switches stays, as one does when Hanu starts and quits at once; a session another running Hanu holds is marked `in use`; one launched in another stable environment, which `--resume` would refuse, `other env`; one without a journal `incomplete`; none of these can be chosen, and their titles are dim. Typing filters by name, ID or first message; with no match the list reads `No sessions match "TEXT".` and the footer `esc to clear`. `Esc` clears the search first and closes the picker when it is empty. The picker is a bottom panel on the primary screen that covers the live area and the newest transcript rows, which return when it closes: it fills the screen below the oldest rows on screen, leaving the session header and its blank line (two rows below 41 columns) when the session is short, and takes the whole screen when fewer than 12 rows would remain for it; mouse reporting stays off, as in the main view. `Space` reads the selected session's journal, only then and only up to the head the list saw, and shows its whole transcript in the main view's cells in a full-window view, read-only and starting at the end, with images named but not read, with its last activity and message count below; `↑`/`↓`, `PgUp`/`PgDn`, `Home` and `End` scroll it, `Enter` resumes it and `Esc` returns to the list. `Ctrl+R` edits the selected session's name on line 1: `Enter` saves it under the `hanu -n` rule while holding the session's journal lock, so a session another Hanu took meanwhile is refused, marked `in use` and named in the footer; `Esc` cancels; the wheel does not move the row being renamed; the search applies to the new name. After the wheel scrolls the selection out of view, `Enter` and `Space` only bring it back. `Ctrl+A` switches between this directory and every project under the sessions root, keeping the search; line 2 then ends with each session's launch directory, `~` for the home directory, cut from the left. `Ctrl+B` keeps only the sessions whose latest launch was on the current branch; `Ctrl+W` shows the sessions of every worktree of this repository, those whose `git_common_dir` is the current one. The current branch and Git directory are the launch directory's now: when the picker opens, one worker, never the terminal thread, probes it as a launch does, and until the probe finds a repository, or if it fails, the picker uses this session's latest launch values. The probe's result changes nothing on screen, not the list, the selection or a rename or preview in progress: `Ctrl+B` and `Ctrl+W` take the values known when pressed. Closing the picker does not wait for its probe, which drops its result. `Ctrl+B` combines with either range and keeps the search. `Ctrl+A` and `Ctrl+W` each switch to their range or back to this directory, and the footer offers what each key does from the range shown; the first of them reads every project's sessions once per opening, and later switches filter that list. Under `Ctrl+W`, as under `Ctrl+A`, line 2 also ends with the launch directory. Line 2 keeps the time, size and state whole: a long branch gives way first, down to four columns, then the directory, and the scope line cuts its branch, then the directory name, the same way. Without a current branch (a detached HEAD or no repository) `Ctrl+B` does nothing, and outside a repository `Ctrl+W` does nothing; the footer says why. The footer lists these keys in Claude Code's words, wrapped to the width. `Enter` checks the selected session again, its lock and whether recovery accepts its journal, and for another project's session whether its launch directory still exists and leads to the same project: if not, this session goes on and the list is read again, marking it `in use`, `incomplete` or `moved` with the reason in the footer. Otherwise `Enter` ends this session as `/exit` does and drops any keys read with it, then replaces the process with this launch's command line: every flag, such as `--base-url` or `--api-key-env`, is kept, `-C` becomes the absolute directory, or the launch directory of another project's session, and `-c`, `--resume`, `-n`, `--session-id`, the role and the initial prompt give way to `--resume ID`, which restores the role. The new command line also carries the checked project directory in `--resume-project`, an option only this relaunch adds; the new process refuses to start when its directory now maps to another project, with a `ProjectMoved` start error under `--json-events`. `/rename NAME` names this session under the rule `hanu -n` applies (1 to 64 bytes of printable text, no space at either end); alone it shows the name |
| `/bg`, `/bg ls`, `/bg cancel ID`, `/bg cancel all` | Interactive Advisor on Responses: lists slots and latest 16 results or stops tasks immediately (`all` also blocks further registration in the current batch). Status bar shows `bg` count when space allows; `/pager bg-…` views background archives |
| `/segment`, `/clear`, `/cancel` | Keeps `head` and resets segment; returns to root; cancels current turn. None reverts workspace files |
| `/compact [focus]` | Sends one ordinary user message at the end of the history that asks the model to compact its context by rewriting `$HANU_CONTEXT_FILE`, adding `Keep what matters for: <focus>` when given. The host never summarizes, rewrites history or changes the system prompt. While busy it queues like a typed message |
| `/usage`, `/cost` | Opens a bottom panel laid out as the `/resume` picker (the `▔` edge, the session header kept above it, the whole screen when fewer than 12 rows remain) with three tabs, `Session`, `Agents` and `Stats`: `←`/`→` or `Tab` cycle, `↑`/`↓`, `PgUp`/`PgDn`, `Home` and `End` scroll, `Esc` or `q` closes. Session reads the view's meter, the numbers the progress panel shows, never a second sum: the cost in exact dollars as the limits print them (`—` once a response had no catalog price, `~` when the provider omitted cache usage), the cache hit (cached over input tokens), the completed responses, and one row per model on the current lineage, with `* no price for MODEL; set it in the model catalog` for unpriced responses. JSON session exports group the same responses by model in `usage_by_model`. Agents reads this session's agent ledger as `hanu usage --agents SID` does, every run directory of the session, on a worker each time the tab opens and on `r` (`loading…` until the first read; closing the panel cancels it): one row per worker, oldest first, with its short run id, state, model, turns, cost and its own workers' cost (`—` when unknown), then a `total` row with the turns and costs summed. An unreadable or invalid entry is skipped, and the total shows `—*` with `* unreadable entries skipped; total unknown`; a session with no worker says `no worker runs in this session`. Every column is as wide as its widest cell, so money is never cut; narrow panels drop the children column, then model, turns and state, and cut a long model name or, last, the run id to the room left. Stats lists every session under the sessions root as `Ctrl+A` in `/resume` does and reads each journal on one worker, one record at a time, keeping only the sums (`loading…` until it is done; closing or reopening the panel cancels the read): every completed response on every branch, under the model recorded on that response. Stats thus counts the responses journals record, rewound branches included, while the run limits also count usage that a failed attempt reported and no journal keeps. A journal with a bad line is skipped and counted (`2 sessions unreadable`); an unterminated last line, a write a running Hanu has not finished, is skipped. It shows a heatmap of the last 52 weeks, one cell per UTC day by input plus output tokens (`·` for none, `░▒▓█` by quarter of the busiest day; dropped below 60 columns), then the sessions, active days and total cost (`—` when no response in the range has a price), and per model the input, cached and output tokens, cost and share of the total; `r` cycles all time, 7d and 30d by each response's time. Model names are cut to the width; share, then cached, go first on narrow panels. |
| `/theme [name]` | Selects or reloads a theme. Without args, cycles `main` → `moon` → `dawn` → `mist` → sorted user themes (deduplicated, up to 64 entries, shared with Tab completion); local redraw only |
| `/context`, `/skill NAME`, `/help` | Inspects committed projection; asks model to use an indexed Skill; shows interactive help |
| `/retry [on\|off\|status]` | Toggles or queries active automatic retry policy |

In viewers, selection anchors on wrapped virtual rows following body layout, highlighting and extracting full grapheme clusters; strips card borders/padding, rejoins soft wraps and wrap whitespace, and preserves hard newlines. Tables extract by logical row and column slot, joining soft wraps within cells and separating columns with TAB while preserving empty cells/rows. Streaming mutations or block replacements that invalidate selected rows cancel that selection with a notice rather than copying fragments; unaffected historical selections stay intact. Timer updates causing command truncation or sticky headers covering selected rows likewise cancel selection; icon-only updates do not. Scroll snapshots re-anchor by sanitized text overlap, falling back to command lines with a notice when ambiguous.

Body rendering expands TAB to 4 spaces; `/copy` commands and whole-body overlay `y` preserve sanitized raw TABs with normalized LF newlines. Rendering and `/copy code` share fence rules: at most 3 leading spaces, and backtick fence info strings cannot contain backticks. Clipboard copy emits OSC 52 with a `1 MiB` raw ceiling (never sent if exceeded); the status row reports dispatch status, while actual clipboard writes depend on terminal permissions.

Plain `-p` never reads stdin and writes only the final answer to stdout. It writes the session header, tool lines, budget, diagnostics and intermediate answers to stderr. A failed or cancelled turn leaves stdout empty. SIGINT cancels the turn. The interactive `/rewind` picker and other overlays remain TUI-only.

### 5.3 Full Native `herdr-core` (`hc`) Contract (Isomorphic with `rex` & Ghostty)

`src/term_proto/root.zig` is a pure encoder that never opens a terminal. The TUI emits OSC sequences and answers `OSC 7501 ; ?`; headless plain text emits OSC only when `stdout` is a TTY and `/dev/tty` can be opened. `--json-events` never emits OSC.

With `--json-events`, stdin accepts one object with exactly one key per line: `{"user":"text"}`, `{"cancel":true}`, or `{"control":"/rewind 3"}`. User text is always literal; empty or whitespace-only text is rejected without a turn. The control value uses the headless slash grammar, including `/branch`, `/segment`, `/clear`, `/retry`, and `/ack-effects`. Invalid input reports a line number and reason, never the input itself. Raw `Esc` and `Ctrl+C` bytes do not cancel JSON turns; a process SIGINT still does.

`--json-events` reads pipes and files until EOF. It does not read terminal stdin; with `-p`, it exits after the initial turn.

The first output line is `{"start":{...}}`, reporting schema, version, session ID, model, effort, role and recovered state. A fork reports `resumed:true` and the source SID in `forked_from`. Other launches report `forked_from:null`, including later resumes of the fork. If startup fails, the only record is `{"start_error":{"schema":2,"code":"MissingCredential","message":"missing credential; no request sent"}}` (example). `-p PROMPT` starts a turn immediately. Turns share one session and can reuse one WS segment. A written `result` ends the turn, before navigation or idle status. EOF lets the active turn finish and drains queued lines in order; controls emit no `result`.

While idle, accepting a user line reserves the next turn before the controller starts it. A following cancel can cancel that turn, and a following user line is steering for it.

`--heartbeat 30s` emits a line only after an active turn has been quiet for the interval. Phases are `model`, `tool`, `retry_wait` and `settling`. `elapsed_ms` counts from the start of this turn. `call_id` contains at most 64 bytes. Plain mode writes `[heartbeat] tool 1m35s · quiet 30s · turn 3` to stderr. JSON example:

```jsonl
{"heartbeat":{"turn":3,"phase":"tool","call_id":"c1","phase_ms":95000,"quiet_ms":30000,"elapsed_ms":1440000}}
```

After `run` returns, before `result`, Hanu exports every turn with `stop_reason != done`, including `EffectsUnknown`, without calling the model. `start.handoff_dir` defaults to the session's `handoff/` directory. `--handoff DIR` selects a directory and `--no-handoff` disables export. `result.handoff` holds `json` and `md` paths or `null` if no export was written. If initialization fails, `start.handoff_dir` is `null`. On a turn that needs an export, `result.handoff_error` and a warning on stderr explain any initialization or write failure.

```jsonl
{"result":{"schema":2,"turn":1,"status":"done","stop_reason":"done","effects_unknown":false,"error":null,"limits_crossed":[],"input_tokens":3,"output_tokens":2,"cached_tokens":0,"cost_microusd":12,"cost_own":12,"cost_children":0,"cost_total":12,"duration_ms":15,"session_id":"turn-session","head":4,"limits":null,"handoff":null,"handoff_error":null}}
```

- `turn`: One-based turn number within this process. Controls do not increment it.
- `status`: Terminal state: `done` for completion, `blocked` when a send is refused, `cancelled` for cancellation, or `error` for failure.
- `effects_unknown`: `true` when unresolved effects block the turn. Hanu does not rerun them automatically.
- `stop_reason`: Errors and user cancellation take precedence over limits. `result` and both handoff formats report `stream_dropped_after_tool` with `status: error` only when a transport drop (`.drop`) or WS close (`.closed`) leaves a partial response `incomplete` after earlier tool work in the same turn. The live TUI says the stream cut off after tool work ran. After resume, it shows the generic incomplete caption. A hard stop or success after a published soft notice reports `timeout`, `cost_limit` or `turn_limit`, in that order of priority. A final response without tools can cross a limit and still report `done`. `limits_crossed` lists all new crossings this turn.

Token counts and `cost_microusd` cover this turn's attempts. Both `limit` and `result` report process costs in micro-USD: `cost_own`, `cost_children` (reported workers and their descendants) and `cost_total`; unknown amounts are `null`. `duration_ms` measures monotonic turn time. The last turn sets the exit code: `0` success (including soft notices), `1` error, `3` blocked by a hard turn or cost limit, `4` unknown effects, `130` cancelled. A hard deadline (`124`) or process-ending SIGINT (`130`) overrides it. Clean EOF without turns exits `0`. Startup errors exit `3` for an exhausted hard budget, `77` for missing credentials, `2` for usage errors, or `1` otherwise.

| Capability | Observable Behavior |
|---|---|
| OSC 7501 | Emits the five `ProgramStatus` states with optional `kind`/`msg`; emits `term_proto.clear` on exit. Synchronizes `hc get`, `hc wait`, and `hc send --wait` / `--if` |
| OSC 7 / OSC 2 | Reports escaped directory URI and title on startup, committed `cwd` change, and head restore. `herdr-core 0.1.17` top-level `cwd` is the launch directory; the TUI mirrors committed `cwd` so `hc get --json`'s **`foreground.cwd`** reflects it |
| OSC 8 / OSC 52 (TUI only) | Detects `http://`, `https://`, and `file://`; explicit Markdown links may also target local paths resolved and escaped against committed `cwd`. Targets capped at `2048 B`, intern pool at `1024` entries / `512 KiB`. Bare URLs trim common ASCII/CJK sentence-ending punctuation; explicit targets do not; invalid links keep surrounding style. Wrapped lines share one link ID; hover/click read vaxis cells directly and re-calibrate on redraw, emitting OSC 22 only on cursor shape change |
| First message & multiline input | First `idle` emits only after the first rendered, input-ready frame so `hc` can deliver an initial prompt. `hc send` paste blocks enter the editor intact and the final Enter submits once |
| `hc read --lines N` | Reads native scrollback directly, since committed cells live there; no page stitching. This is screen reading, not a session log API. For published lineage, use read-only `hanu session log <sid>` (§3.1) |
| Interrupt & exit | While busy, `Esc` / single `Ctrl+C` cancels the turn without exiting; when idle, `Esc` does not exit and double `Ctrl+C` within `1.5 s` on an empty prompt exits. The runtime marks the turn over before emitting `done`, so double `Ctrl+C` can exit while the worker cleans up. With draft text, first `Ctrl+C` clears the draft |
| Host environment | Bash inherits launch-time `HC_*` / `REX_*` variables without persisting them in cross-turn `env_delta` |

---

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
| **L3 `mcp`** | Formatted stdout / deadline | `4 MiB` / `30 s` for `ls` and `show`, `60 s` for `call` | Buffer before printing. Reject overflow without partial JSON. Share one deadline across servers. SIGINT and SIGTERM trigger §3.4 cleanup. |
| **L3 config** | `mcp_servers` | `64 KiB` per config file, `16` servers | Require distinct names matching `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`. Reject invalid definitions before contact. |
| **L1 `mcp`** | Arguments / line / command stdout / nesting / list | `64 KiB` / `1 MiB` / `4 MiB` / `128` levels / `32` pages and `256` tools | Reject overflow, invalid UTF-8 and malformed base64. Never truncate JSON. |
| **L1 `mcp`** | Monotonic command deadline | List `30 s`, call `60 s`, including spawn and negotiation | Progress never extends the deadline. Cancel and reap (§3.4). |
| **L1 `provider`** | Responses over SSE and WS, Chat over SSE | `1 MiB` per SSE line and per event payload, `16 MiB` of payloads per stream, `1,024` output items | Reject oversized input as a protocol error. SSE payload size includes the LF separators between `data` fields. |
| **L1 `provider`** | WS soft/hard/idle/ping; retries | Defaults `45m/53m/8m/25s`; `max_attempts <= 64` (default `11`), `max_delay_ms <= 300000` (default `60000`) | Rolls segments at request boundaries only; handshake fallback, backoff, and fail-fast rules in §3.2 |
| **L1 `store`** | Draft & final closed projection | `8 MiB` | Rejected drafts saved to `.rejected` (oversize drafts keep bounded read prefix); if original baseline + turn cannot fit, head does not advance (§2.2) |
| **L3 `config`** | Skills index (not scan time limit) | `64` entries / `160` codepoints each | Sorted, deduplicated; `hanu skill list` warns on truncation |

### 6.2 Explicit Negative-Space Checklist

| # | Bypass / Boundary Scenario | Closure Policy |
|---|---|---|
| 0 | Pending foreground intent or unowned `pending_bg` after crash | `--fork` refuses pending or unknown effects, even on a live source. `EffectsUnknown` blocks sending, head changes, and reruns; never guesses final state from staging, unpublished lines, PIDs, or logs. `start` reports `unknown_effects` / `unknown_bg` and `auto_rerun:false`. A blocked turn reports `effects_unknown:true` and exits `4` if it is the last turn. After verifying external processes and workspace, `/ack-effects` clears both, advances epoch, leaves `head` untouched, and reverts nothing. Published results never double-settle. |
| 1 | Child explicitly leaves PGID via `setsid` etc. | V0 allows autonomous background daemons; PGID reaping covers all descendants that did not detach, never killing unrelated host processes. |
| 2 | `/rewind` does not revert workspace Git/files | Rewinds only `EventTree`, `working/context.jsonl`, `ShellSnapshot`, and WS chain; picker explicitly warns workspace files are untouched. |
| 3 | WS/SSE mid-stream drop (after partial text/args) | With `retry_on_midstream_drop = true` (default), discard only the partial response and retry within budget, even after earlier tool rounds. If retries are disabled, attempts run out or the WS close code is not retryable, commit `model_turn(status = .incomplete)`. |
| 4 | `cook-router` restart / `store: false` cache eviction | L0+L1 hold complete `WorkingSnapshot` and `blobs/`; `previous_response_not_found` opens a fresh segment and replays in full within budget if the selected private refs pass the checks in §2.2. |
| 5 | Model corrupts `working/context.jsonl` or orphans a `call_id` | Validated strictly on closed history; failure preserves `.rejected`, rolls back to prior baseline, and returns diagnostics for self-correction. |
| 6 | Command overwrites/clears `EXIT` trap or uses `exec` to bypass capture | No secondary normal-exit capture; incomplete capture retains prior valid `ShellSnapshot` without polluting `$?` or output. |
| 7 | Non-exported local shell variables/functions do not persist across turns | Persists only `cwd` and exported env vars (`export`/`PATH`/`.venv`), preventing completion functions from bloating snapshots. |
| 8 | Attempting to replenish auto-budget via restart, fork, rewind, local controls, or edited history | Forks preserve the auto-budget and breaker. Counters and latches never move with lineage. Authorization is never reconstructed from history, turn count, or idle state; startup and `--resume` start disarmed. `/cancel`, `/segment`, navigation, exit, and terminal provider errors clear hints and disarm; read-only controls (`/bg`, `/theme`, `/retry`, `/ack-effects`) never replenish budget. |
| 9 | Hard run limits | No extra model turn. The last attempt may exceed the cap before usage arrives. Limits are best-effort, not tamper-proof. Enforce strict budgets at the gateway. |
| 10 | Worker credentials | The user chooses a separate secret. Every Bash command can read it. Environment filtering is not a sandbox. A Bash child can still read the parent’s environment through `/proc/<pid>/environ` on Linux or `ps` on macOS. If the model copies the worker key into another exported variable, the session records that value in `env_delta`. |
| 11 | Lost `tools/call` reply | Never retry. Mark `effects_unknown` in the command diagnostic. RPC errors expose the method and code, not the peer’s message or data. |
| 12 | Terminal left in raw mode or on the alternate screen | One idempotent teardown runs on exit, SIGTERM, SIGHUP, `Ctrl+Z` and before a `/resume` relaunch, ahead of the shutdown joins, and ignores write errors; nothing restores the line discipline a second time. A panic resets the basic modes through vaxis, best effort. SIGKILL or a terminal that is already gone is not covered. |

---

## 7. Zig `0.17.x` Source Layout & Accepted Milestones

### 7.1 Directory Tree (brace notation groups sibling files; tests and forbidden-import fixtures omitted)

```text
build.zig                    # Module DAG assembly, optional TUI, unit tests & negative compile guards
build.zig.zon                # Pinned lazy libvaxis dependency
src/
├── model/{types,context,prompt,feedback,task}.zig                           # L0: values, lineage, projection, feedback, tasks
├── store/{files,session,handoff,inventory}.zig                              # L1: persistence, handoff & read-only session inventory
├── provider/{probe,common,codec,chat,segment,transport,wire_ws,wire_sse,catalog}.zig    # L1: API codecs, transport & catalog observation
├── exec/{bash,sink,snapshot,turn_diff}.zig                                  # L1: execution & snapshots
├── mcp/{root,rpc,stdio}.zig                                                 # L1: MCP over stdio
├── runtime/{engine,queue,background}.zig                                    # L2: control plane, mailbox & background slots
├── app/{main,cli,objects,output}.zig                                        # L3: CLI grammar, object commands, MCP wiring and output
├── config/{config,mcp,skills,models,advisor,cache,files}.zig                # L3: config, MCP definitions, model catalog & Skills
├── term_proto/root.zig                                                      # L3: OSC encoding
├── headless/root.zig                                                        # L3: plain text / JSONL frontend
└── tui/{app,region,cells,view,slash,ui,command,input,render_text,overlays,progress,todo,selection,find,pager,markdown,media,theme}.zig # L3: interactive frontend
```

### 7.2 Accepted Milestones (M0 → M3)

| Milestone | Implementation & Verification Boundary |
|---|---|
| M0 | Lock module DAG, dependencies, and config precedence; compile real `libvaxis` and `probe`. Missing credentials return `SKIP`, never auth success |
| M1a | Event tree, single-writer transactions, Bash snapshots, and bounded output capture; verified across restarts and byte-exact archives |
| M1b | Shared WS/SSE codec/budget, headless frontend driving the same runtime; verified by peer-observed wire frames and real Bash spawn counts under fencing |
| M2 | Alt-Screen editor (since replaced by the inline region, §5.2), cards, scrolling, and status protocol; verified in private PTY / `hc` server for first prompt, paste, paging, Steering, and interrupts |
| M3 | Branches & head reconciliation, `/context`, Pager, and crash recovery; verified for in-flight cancel & replay, TTL segmentation, handshake fallback, and persisted host telemetry |

---

## 8. Appendix: Future Directions (M4, Not Yet Implemented)

V0–V1 **strictly prohibit speculative empty interfaces or unused config keys**; M4 extensions grow naturally from existing boundaries:
- **Plugins / Hooks / RPC (`hanu_ext` in L3)**: Never embed a JS/Lua/WASM VM. Capability plugins = Skill + CLI or MCP; Hooks separate default async read-only `Observer` (bounded concurrency `4`, timeout `10 s`, non-blocking) from explicit opt-in hard-timeout (`3 s`) synchronous `pre_turn_inject` (persisted into `EventTree` for deterministic Rewind) and `pre_exec_gate`; external orchestration/ACP reuses L2's existing `Command / DomainEvent` protocol.

---

## 9. Fixed Deployment Defaults (M0–M3)

1. **Gateway**: Defaults to `http://127.0.0.1:8317/v1` targeting `/v1/responses`, reading the Bearer token from `HANU_API_KEY`; regular sessions default to `transport=auto`, `store=false`. `hanu probe --model ID` reads the same catalog. In `auto` it checks both WS and SSE for Responses and only SSE for Chat. Each check has one attempt, a 20 s deadline and no Bash execution. It reports the API, transport and usage. A failed check exits `1`; missing credentials skip networking and exit `77`.
2. **Session location**: Stored under the XDG user data directory rather than inside the project, isolated by the SHA-256 of the canonical absolute launch path (§3.1). `.hanu/config.json` is project config, not a session store.
3. **Segmentation windows**: Soft TTL `2700 s`, idle TTL `480 s`, tool hard guardrail `min(soft + 480, 3300) s`. These are client-side boundary policies and do not guarantee upstream socket longevity; premature disconnects follow §3.2.
