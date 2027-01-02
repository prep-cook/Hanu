# 3. Independent I/O data planes

## 3.1 Session storage (`hanu_store`)

- The project key is the SHA-256 of the launch directory's canonical absolute path (64 lowercase hex characters). Neither the Git branch nor the current Bash cwd affects the key.
- Sessions live at `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`. If `XDG_DATA_HOME` is missing or relative, use `.local/share` under an absolute `HOME`. Without either absolute root, session creation and resume fail with `MissingDataHome`.

```text
<data_root>/
├── feedback/<project_key>.jsonl   # Checksummed feedback, bind and resolution records (rotates at 16 MiB)
├── feedback/_global.jsonl         # Hanu-wide host feedback
├── models/<route_key>/
│   ├── route.json                 # Immutable write-once reverse map for route_key (no credentials/headers)
│   ├── memory.json
│   ├── memory.intent.json
│   ├── observations.json
│   ├── history.jsonl
│   ├── profiles/<profile_hash>/{manifest.json,profile.json}
│   └── bindings/<scope>/<role>.{json,intent.json,lock}
└── sessions/<project_key>/<sid>/
    ├── session.jsonl                  # Single writer; checksummed node batches, turn_files and turn_end annotations
    ├── name                           # Optional display name from -n, set at creation or renamed later
    ├── meta.json                      # Atomic publication of head, branches, epoch, context_hash, intents, pending_bg & telemetry
    ├── working/context.jsonl          # Closed projection; during execution points to epoch draft edit-<epoch>.jsonl
    ├── working/context.jsonl.rejected # Most recently preserved rejected draft
    ├── working/todo.md                # The model's plan ($HANU_TODO_FILE), read by the TUI only
    ├── working/task-<epoch>-<call>-<nonce>/{state,staging}.json   # Ephemeral handoff, ignored on recovery
    ├── handoff/<nonce>-t<turn>.{json,md}  # Host export per stopped turn
    ├── handoff/<nonce>-note.md            # Optional model note per run
    ├── agents/<parent_run>/<child_run>.json  # latest usage per worker process
    ├── bin/hanu                       # Link to the running binary, made when PATH has no hanu
    ├── artifacts/bg/<epoch>-<sha256(id)>.log
    ├── blobs/<sha256>                 # Shared by edit baselines, images and private replay blobs
    └── artifacts/<epoch>-<sha256(call_id)>.log
```

Always propagate write and sync errors on `session.jsonl`, `meta.json` and `working/context.jsonl`. Removing retired `edit-<epoch>.jsonl` files and saving `working/context.jsonl.rejected` are best-effort. Never delete directories recursively for either operation. Failures cannot block publication or recovery, or invalidate published state.

### Stats snapshot and cache

On the worker, call `hanu_runtime.stats.load(gpa, io, root, cache, now_ms)` with an iterable sessions root, the optional directory from `Config.openCacheDir(io)` and one clock reading. The caller closes both directories. The owned snapshot serves `summary(.all)`, `summary(.week)` and `summary(.month)` without I/O. Release it with `destroy()`.

1. Walk projects and valid session IDs on each open. Never follow directory symlinks. Match each project and ID against the journal’s device, inode, size and nanosecond mtime. Check `meta.json` the same way because publication can advance after journal sync.
2. On a miss, verify the journal from byte zero, one batch at a time. Ignore an unterminated final line. Keep published sums separate until verification succeeds. A missing journal is empty. Discard the entire contribution of a corrupt or unrooted journal and count it as unreadable. Also exclude sessions with unreadable publication metadata.
3. Process sources before forks. `meta.json` names the source but not the fork point. Chain the published batch hashes within each project to identify copied prefixes. Count a fork’s responses only after the last shared batch. Identical batches after divergent histories count separately.
4. Cache the session keys, source ID and IDs of the last shared response batch and all contributing batches. Store daily counters by model and each row’s first and last response times. Replace changed sessions and drop deleted ones. Recheck the shared boundary on cache hits so a surviving fork can account for a deleted source. Never cache transcripts or verifier state. Build all three ranges before [eviction](6-invariants.md#61-resource-limits).

`Config.cache_dir` selects `$XDG_CACHE_HOME/hanu/usage-stats-v1.json` or `$HOME/.cache/hanu/usage-stats-v1.json`. Ignore relative roots. Without an absolute root and a private directory, skip disk caching. Rebuild on invalid JSON, checksum failure, version mismatch or a different sessions root (device and inode). Bump the version when counting, verification or units change.

The cache is checked, not authenticated. Accept only a single-link `0600` file owned by the effective user. The unkeyed SHA-256 checksum detects corruption. Anyone who can rewrite the file can also replace its checksum. Reject duplicate day and model pairs within a session, cached tokens above input, inconsistent request counts and spans outside the row’s UTC day.

### Turn file records

The store syncs the final foreground batch and publishes its head in `meta.json`. Only after `Report.published` may the owner append and sync one `turn_files` record for the turn. Its `head` is a session node ID, not Git HEAD. A missing record does not mean a clean turn.

- Only this record has `nodes:[]`. Its `hash` is the lowercase SHA-256 of compact JSON `{"turn_files":{…}}`. Node batches hash just the node array.
- Fields: `head`, `state`, nullable `reason`, `truncated` and `files`. Each file has a worktree-relative `path`, `status` (`A`, `M`, `D`, `T` or `unknown`) and nullable `added`, `deleted` and `reason`.
- Sort by path bytes. Omit hunks. Keep complete entries within the [list limits](6-invariants.md#61-resource-limits). Mark a partial list with `truncated`.
- Clean turns have `state:"ok"`, `truncated:false` and `files:[]`. The `unavailable` and `not_git` states give a reason instead of changes.
- Readers verify the hash, limits, strict path order and previously published foreground boundary. Reject a second record for the same head. During journal ingestion the session indexes each verified record by location and whole-line digest. `Session.turnFiles` reads one head's record and accepts only those exact bytes. Payloads stay on disk and frontends never rescan the journal.
- Annotations never advance `record_tip`, add batch boundaries or affect projection or usage. If an append fails, the store truncates to the previous offset and syncs. Failed repair requires recovery. The runtime warns without retrying commands or changing the turn outcome.

### Feedback log, route map and turn-end annotations

- **Turn-end annotations.** In manual mode, after a foreground turn publishes at least one foreground batch, the owner appends one checksummed `turn_end` annotation (`nodes:[]`, hashed as compact JSON `{"turn_end":{…}}`) carrying `head`, `origin` (`human` or `auto`) and `stop_reason`. At most one `turn_end` annotates a given published foreground `head`; duplicate records fail verification. Like `turn_files`, `turn_end` never advances `record_tip` and is copied with verified annotations by `--fork`.
- **Feedback logs.** Project feedback lives in `feedback/<project_key>.jsonl` (and host-wide feedback in `feedback/_global.jsonl`) under the data root. Create `feedback/` with mode `0700` and log segments with mode `0600`, verifying open descriptors via `hanu_ownership` (owned by effective user, single link, no symlinks). Each line is a versioned, checksummed JSONL envelope (`<= 4 KiB`, notes `<= 1,024 B` valid UTF-8 without NUL) carrying a `feedback`, `bind` or `resolution` payload. A `bound` record sets the target of pending feedback only once, and only if its `run_id` and `turn_seq` match the pending record. It may replace an earlier `unbound`. Once the feedback is `bound`, later `bind` records are ignored.
- **Locking, recovery and rotation.** A short per-log writer lock guards append, idempotent deduplication (same submission ID and semantic payload returns the original receipt; conflicting reuse fails) and rotation at `16 MiB` without taking any session writer lock. Readers ignore an incomplete final line; writers repair torn tails under the lock and refuse interior corruption. Deleting a referenced session leaves folded feedback marked `missing_evidence`.
- **Route reverse map.** In manual mode, on first use of a pre-send `route_key`, the runtime best-effort writes `models/<route_key>/route.json` (`0700`/`0600`, verified via `hanu_ownership`) once with `{version, route_key, normalized_base_url, api, profile?, wire_model}` and no credentials or headers. It writes nothing if the URL or model contains the key or a header value. `ModelTurn` optionally carries frozen pre-send `route_key`, `effective_prompt_hash`, `profile_hash` and `run_purpose` alongside post-response `served_model` and `system_fingerprint`, omitting `null` fields in JSON to preserve legacy checksums. The overlay `profile_hash` follows the published turn into feedback provenance (`show` and export) and mined responses. An episode reports a common hash only when its responses agree.

### Model profiles and bindings

`src/store/private.zig` shares descriptor checks, locks and segmented append between feedback and model storage. Under `models/<route_key>/`, create private directories (`0700`) and regular files (`0600`), check ownership and do not follow symlinks. Multiple hard links are unsafe. An atomic replacement can unlink a file between open and stat (`nlink == 0`): only readers reopen by name, with at most four attempts. A missing path remains `FileNotFound`.

`profiles/<profile_hash>/` is published as an immutable pair: verify manifest, hash, role and base version on load. Each `bindings/<scope>/<role>.json` selects a profile or pins base; scope is the project key or `global`. Only absence allows inheritance. After loading a global binding, `resolveActive` checks the project again and retries if a local binding appeared, so it cannot skip a concurrent base pin. A broken binding or repeated churn yields base with a warning, not global.

Writers lock the target, then any inherited global source, then history, never a session. Promotion checks the effective revision, scope and hash under lock. Persist the switch intent, atomically rename the binding **to activate**, append the checksummed event to `history.jsonl`, then clear the intent. Readers use only the binding. On the next write, discard an uncommitted intent; if the binding matches its `op_id` and contents, complete the history append idempotently before clearing it. Revert creates a new local revision rather than truncating history.

Lock-free history readers compare the number and highest sequence of sealed segments before and after scanning. If either changes, or the listed active `history.jsonl` disappears during rotation, restart the scan (four attempts, then `HistoryChanged`). Creating the active file alone is not a rotation.

Under `memory.lock`, write `memory.intent.json` with the new snapshot digest, atomically replace `memory.json` **to commit**, append the history event and clear the intent. Before the next edit, finish the append idempotently only if the on-disk bytes match the digest. Discard an intent for a missing or different snapshot; never replay it into `memory.json`. `observations.json` is replaceable, derived from local signals. Neither snapshot activates rules.

### Read-only episode mining and implicit bundle export

`src/store/signals.zig` (exposed to L3 solely via `hanu_runtime.signals`) reconstructs episodes, aggregates stratified quality/friction/cost/drift summaries and builds combined explicit+implicit exports completely read-only and lock-free:

- **Lock-free bounded scanning and fork deduplication.** Walk `<data_root>/sessions/<project_key>/<sid>` via `scan` (`follow_symlinks = false`) without ever taking a `session.jsonl` writer lock or opening `blobs/` or `credentials`. Cap default scans to the newest `200` session segments (by `session.jsonl` mtime descending, tie-broken by `project_key` and `sid`), reporting `included_segments`, `omitted_segments`, `truncated`, `coverage_start_ms` and `coverage_end_ms`. Process sessions in cycle-safe topological source-before-fork order (traversing out-of-window ancestor sources solely to seed `seen_batch_chains`). Each verified published batch computes a tree-ancestry hash chain `chain(root) = sha256(sha256(project_key) || B.hash)`, `chain(B) = sha256(chain(parent_batch(B)) || B.hash)` so copied fork prefixes and mid-episode branches never double-count episodes, responses, tokens, cost or drift.
- **Corrupt and unpublished exclusions.** Corrupt or missing `meta.json` / `session_init` skips the session (`skipped_corrupt`). Torn EOF tails are ignored silently so live writers never fail scans. Interior corrupt lines and dependent nodes are excluded (`skipped_corrupt`); a corrupt `turn_end` is excluded so the episode falls back to `inferred`/`open`. Unpublished batches past `meta.record_tip` or listed in `meta.unpublished` are excluded (`skipped_unpublished`).
- **Episode reconstruction and stratification.** Mark `meta.head` ancestors as `on_selected_lineage`; walk every verified published root-to-tip path (`{leaves} ∪ {meta.head}`). Start human episodes at published `user_message(source=.prompt, shell=null)`; close any prior open episode before a batch whose leading `!` receipt precedes a new prompt, and keep `!` receipts out of task boundaries and model `tool_exec` failure/churn counts. Attribute `background_result` nodes to their `origin_head` episode rather than the next task (counting orphaned origins in `exclusions.ambiguous_nodes`). Standalone foreground `model_turn` nodes become `origin=auto` when closed by `turn_end(origin=.auto)`, else `unknown`. Read `stream_dropped_after_tool` only from `turn_end.stop_reason` or bounded read-only `handoff/*.json` (`<= 1 MiB` regular file, `O_NOFOLLOW`), and `effects_unknown_reported` only from matching retained `handoff/*.json` (`effects_unknown == true`) — never inferred from `incomplete` or live `meta.intents`. Join only `binding == .bound` explicit feedback from the `feedback.loadExplicit` snapshot (`unbound`/`pending`/`missing_evidence` stay in `exclusions`). Route per-response spend, tokens and drift of `mixed_models` episodes to each response's own stratum while keeping mixed episode outcome/friction in a dedicated `mixed` stratum. Keep `everyday` strictly to `run_purpose == .normal and origin == .human`, separate `eval`/`rsi` strata into `excluded_strata` and report legacy gaps in `legacy_coverage`.
- **Project scope.** The default `feedback mine --all` table adds `project_key` immediately after `model` to distinguish otherwise identical strata. `feedback list --all` similarly adds `project` after `id`. Single-project tables, explicit `-c` selections and JSON keep their existing columns or schema.
- **One explicit snapshot per export.** `feedback.loadExplicit` reads and folds the logs once. With `--include-implicit`, `signals.exportBundle` joins episodes against the full snapshot, including closed and pre-window evidence. `feedback.renderExplicit` then applies `--open` and `--since` to explicit output without rereading logs. The bundle adds per-session `episode` segments and per-route `drift_summary` records.
- **Redaction.** Mining and export exclude `blobs/` and `credentials`. A shared `Redactor` masks `private_env` names and values, gateway and worker keys from the environment and nonempty `extra_headers` values. Since the saved key is never read, it stays visible if someone pastes it into a note. In JSON, JSONL and Markdown, sensitive IDs and their references use the same stable `redacted-<32hex>` pseudonym instead of a shared text marker. Other IDs are unchanged. This covers the flat gateway, every provider and names that an environment variable replaces. If the settings cannot be read, mining and export fail, because the redactor cannot tell which header values are secret.
- **Export bounds.** For both export modes, `ExportBudget` reserves `512 B` within the `1 MiB` JSONL limit for the leading `export_meta` line including its newline. Select up to `200` whole segments newest first, emit them oldest first and charge drift records against the remaining bytes. Report truncation, omitted counts and coverage bounds.

### Launch environment and Git

The launch fingerprint includes `PATH` and `HOME` but excludes terminal, pane, window and connection variables such as `TERM`, `TMUX_PANE`, `WINDOWID`, `DISPLAY`, `SSH_TTY`, `SSH_CONNECTION`, `SSH_AUTH_SOCK` and `MOSH_*`. Resumed commands inherit their current values unless the shell delta overrides them.

Compare the filtered launch fingerprint under the journal lock with `meta.json`'s `launch_hash`, falling back to `session_init.base_env_hash` on first upgrade. Publish the latest hash with the Git fields. A difference sets `environment_notice` for the next user message and produces one line at startup. It never blocks recovery. A fork compares against its immediate source and updates only the copy.

Before resume or fork, `inspectLaunch` reads the role and private names and walks the verified lineage to the published head. Use the last `model_turn`, not the root model or a later turn on another branch. Older turns omit `effort` and `provider` from their checksum and use launch defaults. Recheck the head under the recovery lock before using the selection. A mismatch returns `SessionChanged`.

`session_init.key_names` records the distinct key variable names from the flat and named providers, worker and AA settings within the config and journal size limits. `meta.json` keeps the union of recorded and current names in `private_env` on resume. Filter these names before hashing or applying a shell delta. Never record the key values.

Both frontends probe Git once per launch in the launch directory, including `-c`, `--resume` and `/resume` relaunches. `meta.json` keeps only these latest values. Turns and directory changes never refresh them:

- `git_branch`: latest launch's short branch name. `git symbolic-ref` works before the first commit. A detached HEAD gives an empty branch.
- `git_worktree` and `git_common_dir`: absolute worktree root and absolute Git directory shared by the repository's worktrees. `git rev-parse` reads these independently of the branch, even with detached HEAD.
- Git commands share a 2-second deadline. Each can return up to 64 KiB. At the deadline, Hanu sends `SIGKILL` before reaping any remaining command, so ignoring `SIGTERM` cannot stall the probe. Failed lookups leave the affected fields empty and launch continues.

### Recovery and background registration

A live Bash move has its own checksummed `bash_handover` batch. After journal sync, one metadata replacement advances `head`, the branch tip and `record_tip`, replaces only this intent with a `pending_bg` entry and names the handover as its origin. Advance the Guard’s base head without changing its epoch, draft or projection. Validate `bg-<epoch>-<ordinal>-17` against that exact origin. Operations 1–16 still require a successful watch origin. Protect both possible archive paths while ownership changes.

- `meta.json` tracks `status`, `turn_count`, `usage` (including `cost_microusd`), `context_edits` and `cwd`. `session_init` holds the initial model name. Recovery validates the log and published boundary before truncating a partial trailing line and rebuilding projection and telemetry for the selected lineage.
- Check new private blobs and images at commit and selected blobs at full replay ([§2.2](2-model.md#private-replay-data)). Recovery skips blob reads so users can rewind before a corrupt or missing blob.
- Before journal mutation, check encoded sizes against §6.1. Creation, reads, writes and recovery use the same structural limits. Before tail repair, index IDs, branch ancestry, origin batches and prior settlements. Validate role, epoch, timeout, command hash, slot uniqueness and the matching ancestor. Preserve checksums, `record_tip` and unpublished exclusions. Omit absent optional fields from canonical encoding so valid earlier records open directly. Journals with `model_turn` records that lack `model` fail checksum verification. On `RecordHashMismatch`, `--resume` warns that the journal may be damaged or from an older Hanu and suggests starting a new session.
- An `interrupted` batch contains only staged user messages, if any, and one answer with nonblank raw text, or `(no answer yet)`. Store no calls, reasoning or private blobs for that answer. Export and handoff use the projected text for `last_answer`. The `complete` flag still describes journal integrity. Older versions cannot read the new status.
- Only exclusive recovery after validation collects orphan archives. Mark published references across all branches and protect possible artifacts of pending IDs and unresolved intents. Through pinned directories opened without following symlinks, remove only recognized, unreferenced regular files. Skip uncertain files and retry after `/ack-effects`. Inspection and fork never sweep the source.
- A registration batch publishes `pending_bg` records atomically with `head` before spawn. Each entry records the slot, ID, origin epoch/head/branch, timeout, `command_sha256` and cancel marker. The one-line preview stays in memory. Ordinary commits never clear background tasks. With a closed `head` and no active Guard or foreground intent, commit background-only results in slot order and clear the corresponding entries in the same publication. Publish at most 64 new tasks per batch. Never wait for a lower slot to finish.
- Validate `saved_bytes` and `observed_bytes` as 64-bit counts independent of current limits. A cut requires `cut_offset` equal to the saved count and less than the observed count. Replay and export use the recorded facts even if the archive is missing.

### Forks

`hanu --resume SID --fork` creates a session from published history. `-c --fork` chooses the newest complete session here, even if running, skipping copies without published metadata. Neither form writes to the source or takes its journal lock. Pending foreground intents, `pending_bg` or unknown effects prevent a fork. Settle them in the source or check external effects before using `/ack-effects` there.

1. Read `meta.json` once for the snapshot. Verify every batch through `record_tip`, even if `head` is earlier.
2. Briefly lock the source directory in shared mode to pin the file end. The annotation writer holds the exclusive directory lock through append and sync or rollback. After the tip, include complete annotations until the next node batch, unparseable line or pinned end. Without a watermark, copy through the last complete line. Never copy a torn tail or Git scratch files.
3. Keep all branch heads, selected branch and head, epoch, `context_hash`, `record_tip` and `unpublished`. Hard-link immutable blobs when possible, otherwise copy them. Verify their hashes. Without a baseline blob, rebuild the baseline from history.
4. Before creating archive entries, check destination space and inodes for the journal, metadata, blobs and clone overhead. Reflink settled archives from every branch into private, single-link files. If reflinks are unavailable, check space for a full copy before streaming with a bounded buffer. Verify source identity and size, destination length and successful sync. The expected size is `saved_bytes` for a background archive or an incomplete foreground archive, otherwise `total_bytes`. Older records of incomplete foreground archives lack `saved_bytes`: copy the file as it is unless it exceeds `total_bytes`. Any other size returns `ArchiveSizeMismatch`. The TUI can open the copies, but Hanu does not rewrite the checksummed journal. In the fork's history, the `[archive: /abs/...]` paths the model sees for earlier foreground commands still point to the source session's files. Deleting the source breaks those paths even though the copies remain.
5. Skip `working/`, including `working/todo.md`. Verify the copy before normal recovery, which rebuilds `working/context.jsonl` from selected history. Inherit lineage usage but leave the original run's `agents/` ledger behind.

The fork gets a new SID and `prompt_cache_key`. `-n` and `--session-id` apply to the new session. Probe Git again and record `fork: {"session":"SID"}` in `meta.json`.

If copying, recovery or frontend startup fails, remove only the directory created for the fork. Report the cause and session ID. After startup, even a failed turn leaves a resumable fork.

**Both sessions edit the same files.** With `-C DIR`, compare the nearest ancestors containing a `.git` file or directory, starting at the original cwd and at `DIR`. If the original has a worktree and the roots differ, exit `2` without searching other projects. Export a handoff with `hanu session export SID -f md` and start a new session there.

## 3.2 Provider transport (`hanu_provider`)

L3 passes the catalog selection to `transport.zig`. This L1 module selects the codec, endpoint path, authentication and transport. It keeps proxy paths, strips trailing `/responses`, `/chat/completions` or `/messages` suffixes and appends the selected path once. Responses and Chat use Bearer authentication. Messages adds `/v1` if absent and uses `x-api-key` instead of `Authorization`. All three refuse redirects. Before allocating retries, Chat and Messages map `auto` and `sse` to SSE and reject `ws` or `store:true` with `InvalidConfig`.

Responses shares `provider/codec.zig` across WS and HTTP SSE. Chat Completions uses `provider/chat.zig` over SSE. Messages has its own SSE codec in `provider/messages.zig`. The codecs use `provider/common.zig` for history, Bash validation, optional `served_model` / `system_fingerprint` observations (accepting `system_fingerprint` only as non-blank printable ASCII `<= 128 B` without reflected secrets or nonempty `extra_headers`, preserved across complete, interrupted and failed exchanges) and results, and `provider/segment.zig` for retries. `http.zig` (re-exported via `transport.zig`) supplies canonical base-URL normalization for `route_key`.

### SSE frames and usage

`wire_sse.Frames.next` returns `{event?, data}`. Skip an initial UTF-8 BOM. Comment lines signal liveness without dispatching or clearing a pending frame. Accept LF, CRLF and CR. A blank line ends a frame. With at least one `data` field, return the last event name and the data values joined by LF. Pass `[DONE]` through as data.

- Responses reads the event type from JSON, ignoring the SSE name. `[DONE]` before a terminal event means disconnect, not success.
- A gateway can add OpenAI's hosted `image_generation` tool to a Responses request on its own. Skip every `image_generation_call` item whatever its status, and keep the rest of the answer, including the reasoning before the picture. The final `output` can lack a picture that was streamed before; every other item must still match. The picture never reaches the journal, later requests or the frontends; one `diagnostic` says that it was not saved, and a frontend that fails to report it does not stop the turn. It can be billed apart from the tokens, so the token counts stay and the cost of that response is unknown, also if it then fails. Several pictures that together pass the [stream limit](6-invariants.md#61-resource-limits) fail the response.
- Chat requires a successful finish before `[DONE]`. One finish may seal several calls. Drain all ready previews before reading the next frame.
- Responses and Chat keep a complete answer whose usage report is absent or unusable (a count is missing, mistyped or contradictory) and mark its cost unknown. A reported zero remains zero.
- Chat counts are cumulative, so the last report decides. An unusable report after a valid one also makes the cost unknown.
- An unusable report on a failed Responses event makes its cost unknown, not zero.

Kimi can send usage with `choices:[]` between finish and `[DONE]`. Prefer root `usage`, then choice 0. `prompt_tokens` includes reads and writes. `completion_tokens` includes reasoning.

Chat accepts `prompt_tokens_details.cached_tokens`, root `cached_tokens` and `prompt_cache_hit_tokens`. All supplied read counts must agree. If present, `prompt_cache_miss_tokens` must equal input minus reads (zero reads if absent).

Responses reads `input_tokens_details.cached_tokens` and `input_tokens_details.cache_write_tokens`. OpenAI counts both inside `input_tokens` ([prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)), and Hanu assumes the same of every gateway. Count a missing write count as zero. If reads plus writes exceed the input, a complete answer keeps its token counts with an unknown cost. On a failed event the report is unusable.

For Kimi writes use `prompt_tokens_details.cache_write_tokens` per [Moonshot’s caching guide](https://platform.moonshot.ai/docs/guide/context-caching.md). Moonshot reports writes only for models that bill them. Count missing writes as zero; unreported writes would make cost a lower bound. Other profiles count zero writes.

**Anthropic Messages.** Hanu sends `anthropic-version: 2023-06-01` on both `POST /v1/messages` and catalog GETs. [Version `2026-10-21`](https://platform.claude.com/docs/en/api/versioning) rejects `temperature`, `top_p` and `top_k` on all models. Hanu sends none of them.

Turn requests use adaptive thinking with `display:"summarized"`, `output_config.effort`, automatic tool choice and the shared Bash schema as `input_schema`. No manual thinking budget. Hanu rejects `none`, `minimal` and `ultra` locally. The top-level `cache_control` and the final system block, when present, use five-minute `ephemeral` caching. The top-level breakpoint moves as the conversation grows.

The codec groups adjacent roles. It puts all `tool_result` blocks in call order at the start of the next user message, before steering. Each carries the matching ID and receipt, without `is_error`. No row needs a blob. A row without a reference, or with a foreign one, replays its public text and calls. Background results fail locally.

One blob per completed assistant preserves the [ordered content blocks](https://platform.claude.com/docs/en/build-with-claude/thinking-tool-workflows), including empty thinking, signatures, redacted data and original tool inputs without added defaults or changes to JSON number spelling. An invalid call is replayed under the name `bash`. `{}` replaces an input that is not a JSON object, and streamed arguments with 128 or more nested levels. An inline input that deep fails the response. The blob also stores two digests: one of this assistant’s projected text and calls, one of everything sent before it (system prompt, tool, and each block with its role, including thinking, results and images). Before each request the codec compares both. If the row itself was edited or has several references, it replays the public text and calls. If only the earlier content changed, or an older blob has no such digest, it sends the original blocks without `thinking` and `redacted_thinking`, because [a signature is bound to everything before it](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/prefix-checks). A prefix rejection from the server is never retried.

A named SSE event must match the JSON type. Between `message_start` and the first `message_delta`, blocks open and close in contiguous index order. Text, thinking summaries and sealed Bash calls generate previews. Signatures, redacted thinking and tool data also count as partial progress. The summary includes the text of `content_block_start` as well as the deltas. The signed block is replayed as received, and the summary is never sent separately. Ignore unknown notices. One or more deltas and `message_stop` must confirm `end_turn` or `stop_sequence` without calls, or `tool_use` with calls. Truncation and `pause_turn` are incomplete. `refusal` is a distinct incomplete failure that discards the stored partial text, summary and calls. Previews already shown are not retracted. Missing, unknown or contradictory stops fail the protocol. Stream rate limits, API errors, timeouts and overloads map to 429, 500, 504 and 529 respectively for retry decisions.

Messages merges each cumulative usage field by maximum from `message_start.message.usage` and `message_delta.usage`. It ignores usage on error events and does not read `total_tokens`. Input is `input_tokens` plus `cache_read_input_tokens` and `cache_creation_input_tokens`. When the [cache breakdown](https://platform.claude.com/docs/en/build-with-claude/prompt-caching#1-hour-cache-duration) is present, the codec sums its tiers. It uses the sum if the write total is missing or null and rejects a conflicting total. Only reads count as cached. Writes go separately to `Price.charge` at `price.cache_write`. Missing reads make the charge an estimate. Missing writes leave it unknown. A complete answer is kept if its usage is absent or if any report is invalid, with unknown usage and cost. A terminal error retains the latest valid merged report.

### Replay and segment boundaries

Only Responses uses `previous_response_id`, WS segment clocks and the session ID as `prompt_cache_key`. `Link.roll` and `Budget.failed` in `segment.zig` make pure decisions. SSE always sends full history. Segment limits cannot guarantee socket lifetime.

A user message with images sends its text first, then each image. Chat Completions and Messages leave out an empty text:

| API | Text | Image |
|---|---|---|
| Responses | `input_text` | `input_image` with a data URL |
| Chat Completions | `text` | `image_url` with a data URL |
| Messages | `text` | `image` with a base64 `source` |

A model without image input refuses the request. A refused new image does not enter the history. An image already there fails each later request, so the error of a request that carried images and got HTTP 400, 413, 415 or 422 ends with `rewind before it or start fresh`.

A WS continuation sends only the images in new messages. Write the base64 straight into the request body.

Confirming `/model` or `/effort` leaves the link intact. At the next send `Session.budget` compares **model ID and `effective_prompt_hash`** with the last request. A change in either resets the link and forces full replay. Effort alone, a new revision with identical instructions, or A → B → A without an intervening send preserves an otherwise valid WS prefix only if both final values match.

A move completes one tool call. Run remaining authorized siblings in order, then send their ordered results on the next legal Responses request without waiting for task exit. Do not emit a second start or tool output. One durable settlement can appear in multiple replays.

Publishing background results resets the link immediately, before notifying observers. Chat and Messages reject any selected `background_result` locally with `BackgroundReplayUnsupported` before sending or spending an attempt. Responses performs a full replay on the next request:

- Resolve references through the lineage authorization table. Send them only as `developer` items with a fixed caution and bounded metadata (`<= 1024 B` each). Never send commands, raw branch names, cwd or output in these items. Actual user messages follow history.
- At the next legal request, include `[background_archive]` for a live task that reached a limit or had an I/O failure. These notices share the same 15 places as starts and results. Keep the facts on `[background_result]` at settlement. A cut alone never triggers a request.
- Start results, completion notices and request summaries report the running count and `memory: X GiB available of Y GiB`. Linux reads `MemAvailable` and `MemTotal`. With a finite cgroup v2 limit, Y is `memory.max` and X is the smaller of `MemAvailable` and `max(0, memory.max − memory.current)`. On macOS, X is the sum of free, inactive and purgeable pages from `host_statistics64` times the page size. Y is `hw.memsize`. Missing values read `unknown`. The model decides how to proceed. Hanu neither warns nor refuses work based on memory.
- Each task-enabled Responses request carries at most 16 background `developer` items of at most 1,024 bytes each. One summary reports `[background] running: N` for live processes, including those stopping. Staged, ready and unknown tasks do not count. `[background_start]` identifies tasks started by the previous batch. Starts and terminal notices share 15 places. Validate every reference on the selected lineage, take the newest 15 notices and emit them in original order. On overflow the summary adds “+N more, see `hanu task ls`”, counting omitted notices. Replay uses the same newest-first selection on every request. Older results may never appear automatically. Even without a running count, overflow reserves a summary item for the omitted count. Host data is untrusted and excludes shell state.
- Freeze the selection for retries of the logical request. The same cap applies to WS continuation, full replay, SSE and resume. On continuation, verify tool-only history before appending metadata after the required outputs. Preserve every tool output, editable ID row and journal result. Overflow never triggers another request.
- Auto-wake sends only closed history, `messages=[]` and no WS `previous_response_id`. SSE has the same semantics. Never invent user or note rows. If the provider rejects `developer`, report an explicit error and disarm auto-wake without retrying under another role.

| Segment Roll Trigger | Condition | Next Request |
|---|---|---|
| User message boundary | Segment age ≥ `ws_soft_ttl_s` (default `2700 s`) or idle ≥ `ws_idle_ttl_s` (default `480 s`) | New WS, full replay |
| Tool boundary | Segment age ≥ `min(ws_soft_ttl_s + 480, 3300)` (default `3180 s`) | Wait for active Bash to return, then roll before sending; never interrupts a running tool |
| Prefix change | Accepted context edit, head change, explicit `/segment`, or a response with an [invalid call](2-model.md#from-preview-to-commit) | Clear old prefix; replay from selected head |
| Peer lost state | `websocket_connection_limit_reached` / `previous_response_not_found` | Reconnect and full replay under shared budget; even with HTTP 400, handle as state loss rather than WS unsupported |
| Peer refused the continuation | Status `400` with `param` set to `previous_response_id`, whatever the error code, for a request that carried it | Same as `previous_response_not_found`; for a request without it, the error keeps its own code |

### Retries and I/O

- During an `auto` WS upgrade handshake, fall back to SSE within the same request budget on plain `400/404/426/501` or 3 consecutive transient handshake failures. These include EOF before response headers and truncated headers. Explicit `ws` never silently switches.
- Report an HTTP response to a failed upgrade as `http N`, even if the error body times out. After two retryable WS disconnects before the first data frame, `auto` uses SSE for the remaining attempts of that request only. Ping and Pong do not count as data.
- For HTTP POST, plain `400` and `401/403/404/422` fail without retry or fallback. State loss remains an exception. Never retry invalid headers, TLS initialization errors or certificate failures as transient disconnects.
- Append the [bounded message](6-invariants.md#61-resource-limits) to HTTP and stream failure reports. Read at most `64 KiB` of an HTTP error body. For `401/403/404/422`, including a refused WS upgrade, wait at most 1 s for the body. Use a body cut short only if the received bytes are one complete JSON value. A cancellation during any error body keeps the received status, so the attempt is not charged. The message never determines whether to retry. Stream error frames tolerate numeric `code`/`status` fields and bare string `error` values. Responses `error` events can also carry `message` at the top level. Protocol failures record a bounded redacted stage and error name. A gap in Chat tool call indexes is the protocol failure `ToolCallIndexGap`; an entry without ID, name and arguments is `EmptyToolCall`. A missing, empty, oversized or repeated call ID is a protocol failure too, because no result can name that call. In all these cases none of the calls run.
- For connection refusals, open timeouts, DNS errors and TLS failures, report the stage and redacted gateway URL. For context overflow, suggest `/rewind` or `/branch` from an earlier turn because `/compact` also sends the full history. For a Messages `max_tokens` stop, name the model setting to raise.
- SSE and WS share the [provider deadlines and billing rules](../guide/headless.md#provider-deadlines-and-billing). Cancellation is immediate. The inter-request `ws_idle_ttl_s` does not affect active requests. Segment age and idle time include system sleep.
- [Anthropic Messages pings](https://platform.claude.com/docs/en/build-with-claude/streaming#ping-events), [SSE comments such as DeepSeek’s `: keep-alive`](https://api-docs.deepseek.com/quick_start/rate_limit) and incoming [WS Ping frames](https://www.rfc-editor.org/rfc/rfc6455#section-5.5.2) reset the idle timer. Blank lines and WS Pong do not.
- Retryable failures include drops, timeouts, HTTP `408/429/500/502/503/504/529`, known transient stream errors such as `server_error` and WS closes `1001/1006/1011/1012/1013`. After partial output, a stream error such as `server_error` ends the response as incomplete. Hanu retries only drops and retryable WS closes, and only with `retry_on_midstream_drop` on. After a full send, the second attempt of a request that ends at the idle timeout stops its retries, whatever arrived before the silence and even if other failures came between. An HTTP error whose body stalls until the idle timeout counts too, except `401/403/404/422`, and costs nothing. A transient code cannot make an unlisted HTTP status such as `402` or `409` retryable. Neither Chat nor Messages interprets WS recovery codes.
- Never retry a response with an open side effect. On retry, discard only the interrupted response. Earlier calls and results stay committed. If a disconnect after a full send ends without a retry, commit `model_turn(status = .incomplete)`.
- `max_attempts` includes the initial attempt. Compute `ms = min(max_delay_ms, initial_delay_ms × backoff_factor^(attempt−1))`. With jitter enabled, use integer Full Jitter in `[0, ms]`. With `respect_retry_after`, apply `Retry-After` (from HTTP headers or Responses WS `error` `headers`) as a floor capped at `max_delay_ms`. If that wait is longer than the remaining attempts × `max_delay_ms`, stop at once as for an exhausted budget and name the wait before the reason, such as `http 429, retry after 46m18s: rate limited`. If the soft timeout has expired, the turn still ends as `timeout`. A failure that switches from WS to SSE or requires a full resend is still retried. Accept only whole seconds or an IMF-fixdate such as `Sun, 06 Nov 1994 08:49:37 GMT`. Stay `.working` and show attempt count, reason and countdown above the editor. Cancel or `/retry off` ends the wait immediately.
- One dedicated task services WS reads and writes even while Bash runs. Send Ping every `25 s`, answer Ping with Pong and try to flush a Close reply before reporting disconnect. Unsolicited text frames on an idle socket retire the link as a retryable disconnect instead of failing the next request permanently.

## 3.3 Bash execution (`hanu_exec`)

`(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`

Require a `command` string. Optional fields: positive integer `timeout_s`, string `cwd` and string `description` (5–10 words in active voice). Reject non-string descriptions. Never execute a description. [§6.1](6-invariants.md#61-resource-limits) sets timeout, snapshot and output bounds.

### Shell transaction

1. Remove all flat and named provider key variables, the worker key source, `HANU_WORKER_KEY`, `HANU_API_KEY_ENV`, `HANU_EXTRA_HEADERS`, `HANU_CONTEXT_FILE`, `HANU_TODO_FILE`, `HANU_NOTE_FILE`, `HANU_TASK_*`, `HANU_AGENT_*`, `HANU_MAX_*`, `HANU_TIMEOUT` and `HANU_HARD_LIMITS` from `base_env`. Remove both default and configured AA key variables before computing the fingerprint. Bash never receives them.
2. Combine `base_env` and `snapshot.env_delta` per call, excluding those names and `GPG_TTY`, which tells pinentry which terminal to open. Keep agent sockets such as `SSH_AUTH_SOCK`. Add host context, task, todo and note paths only for foreground calls. A flat parent with a worker key sets `HANU_API_KEY_ENV=HANU_WORKER_KEY` and `HANU_WORKER_KEY` for foreground and background calls. It passes the resolved base in `HANU_BASE_URL` and the model reference in `HANU_MODEL`. If a named provider prevents delegation of a nonempty worker key, pass only `HANU_AGENT_WORKER_KEY_WITHHELD=1` so the child can explain why.

   The prompt tells the model to run `hanu`. If no PATH entry of the call, other than the link folder itself, holds an executable `hanu`, link the running binary as `bin/hanu` in the session folder and add that folder before the last PATH entry. L3 resolves the path of the binary once at start and passes it down. Check the link on each such call, because a resume can change the binary. If PATH is unset or the link cannot be made, Bash runs without it. The prompt, `base_env` and the fingerprint stay the same. A `hanu` started from Bash inherits the folder in its launch PATH, so resuming that session elsewhere can show an environment-change notice.
3. `spawn` uses `fork` and `execve` on Linux and `posix_spawn` on macOS. It runs `bash -c` with `chdir(effective_cwd)`, `setsid` and `stdin = /dev/null`. Bash inherits only the output pipe and the capture file. Linux before 5.11 also passes on files that Hanu itself inherited. Using a non-login shell prevents `bash -lc` from overwriting `.venv` `PATH`. An explicit `cwd` applies to one invocation.

   In its own session Bash has no controlling terminal. Opening `/dev/tty` fails at once, so a password prompt that needs it can neither paint over the TUI nor wait for a key. The PID of Bash is also its process group ID, which timeout, cancellation and handover use. This is not a sandbox: a command can still open a terminal by its device path, and a key agent or graphical askpass can still answer.

   If no child was created, the call becomes a failed result with the reason and the turn continues. `CommandTooLong` reports the command size and the system limit: 32 pages per argument on Linux (128 KiB with 4 KiB pages), 1 MiB for arguments and environment together on macOS. `CwdTooLong` reports a path or path component that is too long.
4. Probe `env -0` silently by absolute path. If unsupported, exit `126` before running the command. Otherwise install an `EXIT` trap that saves `pwd -P` and `env -0` to a private file descriptor, separate from command output. With this trap, Bash 3.2 can report success after a fatal expansion error. On Bash versions before 4 with `errexit` enabled, the wrapper changes status `0` to `1` unless `BASH_COMMAND` shows `exit`, `\exit`, `builtin exit` or `command exit`. The wrapper itself uses `builtin exit` when `eval` returns.
5. Filter private keys and transient variables (`PWD`, `SHLVL`, `GPG_TTY`, `HANU_*`, `HC_*`, `REX_*`) to form `env_delta`. First remove the session's link folder from PATH, whether or not this call added it, and change nothing else: a copy of PATH exported under another name keeps it. Because the folder is neither first nor last, `${PATH%:*}` and `${PATH#*:}` cut the entry the user meant. An edit that cuts several entries by position can count the folder as one and keep one entry more. If PATH has one entry, the folder is last and `${PATH#*:}` stores an empty PATH. Local variables and functions do not persist. Commit only valid captures on normal exit, even non-zero. Timeout, cancellation or missing capture keeps the previous snapshot. If the command overrides the trap or calls `exec`, never try a second capture. If the command ran and Bash exited normally without a valid capture, add one line to the tool result explaining that Hanu did not save directory or environment changes.

### Output capture

For every Bash call, connect `stdout` and `stderr` to the same pipe. Close the parent write end after spawn. Keep the kernel byte order. Shell state travels separately.

**Handover.** Between reads at byte N, flush and verify the pinned spill, rename it into `artifacts/bg/` on the same filesystem and keep the open descriptor. Never copy a spill. Without a spill, write the raw `[0,N)` bytes from the sink, not the preview. Charge only the allowed prefix, truncate any excess in the spill and record the cut. Before publication, reserve the same archive worker used for new watches. If no worker is available, keep the call in the foreground. After publication, the worker drains the pipe from N, even after an archive fault. The original supervisor waits on the task’s wake event so output, cancellation and shutdown interrupt the idle backoff.

**New watches.** Each task freezes the effective environment from before the registering Bash call and that call's effective `cwd`. Each has a separate PGID, timeout, cancellation flag and snapshot. Tasks receive no foreground host paths or parent credentials, capture no exports and change neither main shell nor OSC state. Archive exclusively from byte 0 (`0700` directory, `0600` file). Each task has one writer in the parent process. It drains only that task’s pipe. Before a read, use compare-and-swap to reserve the smallest of `16 KiB`, remaining task space and remaining live space. The shared counter includes reservations. Return unused bytes after each read and write, counting partial writes. A quiet pipe holds no reservation.

At zero space, switch permanently to discard reads without waiting for another writer. Exact fit followed by EOF is complete. The first discarded byte fixes `archive_max` or `archive_total` and the offset. Set `log_incomplete`. After handover, never overshoot the reservation or kill a child for output volume. Reading discarded output still costs CPU.

Flush and sync the file, check the open descriptor against the path and size, then close it. Record I/O failures separately from cuts. If the path or size no longer matches, report no archive.

On Linux, background Bash tries to set `oom_score_adj` to the greater of its current value and 500 before running the command. All descendants inherit the adjustment, including daemons. Read or write failure does not block launch. A `SIGKILL` result reports signal 9 without guessing the cause.

**Foreground output.** `exec/sink.zig` reads the merged stream. At either overflow threshold, flush prior bytes and stream subsequent raw bytes to `artifacts/<epoch>-<sha256(call_id)>.log`. Never use model IDs as path components. Save at most `background.archive_max` bytes. On the first discarded byte, set `log_incomplete` and report `cut archive_max` with the byte offset in the tool result. A failed write also sets `log_incomplete` and ends the archive. Record the bytes written, including partial writes, as `saved_bytes` whenever the archive is incomplete. Keep draining the pipe and updating the preview and tail. The live background budget applies only after handover.

For both kinds of archive, keep draining on write failure and set `log_incomplete`.

Insert a separator with the omitted byte count only when bytes are missing between head and tail. Replace invalid UTF-8, including split code points, only in model head/tail strings and UI previews so wire JSON strings stay valid.

## 3.4 MCP over stdio (`hanu_mcp`)

Only L3 `hanu mcp` commands use this module. `Command.list` and `Command.call` each start one server as the user in its own session, without a controlling terminal or a sandbox. Run the executable in `/` without a shell. A missing executable returns `SpawnFailed` on Linux and macOS. Pass only `PATH`, `HOME` and explicit bindings. Exchange one UTF-8 JSON-RPC 2.0 message per line. If the server ends without an answer before the handshake completes, report its exit code or signal.

Drain stderr through a separate pipe without ever waiting for it, and keep only its end in memory. Show at most its last 5 lines below the error, and only if the handshake fails and Hanu's own stderr is a terminal. Replace the values of the server's `env` bindings with `[redacted]`, drop a first line that the bound cut and escape control characters. In every other case discard it, so a model that runs `hanu mcp` through Bash never sees it.

- Send `server/discover` with `2026-07-28` metadata. On a non-modern RPC error, send `initialize` once on the same child. If still waiting after `3 s`, process buffered lines before sending `initialize` and leave discovery open. Answer `ping` at any time. The first valid result wins, even late discovery. Modern errors `-32020` through `-32022` stop negotiation.
- Require the tools capability. For `2025-03-26`, `2025-06-18` or `2025-11-25`, send `notifications/initialized` before using tools.
- Follow opaque cursors, including `""`, until absent or null. Skip names outside `[A-Za-z0-9_.-]{1,128}`. Count them toward the list limit but never call them. Reject duplicate callable names and incomplete lists. Preserve input schemas.
- For calls, validate one JSON object before spawn. Preserve typed content and distinguish `isError` from RPC failures. June and November add resource links and structured objects. Modern results require `resultType: complete` and allow any structured JSON value. Never fetch references or act on server instructions.
- On timeout or cancellation, try to send `notifications/cancelled` for the outstanding request, never for `initialize`. Close stdin and wait up to `250 ms` for exit. If still running, send SIGTERM to the process group and wait up to `500 ms` more. On server exit or grace expiry, immediately send SIGKILL to the group before reaping the server. This stops remaining descendants before group ID reuse.
