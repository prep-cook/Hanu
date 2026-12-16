## 4. L2: Sole Control Plane & Generational Fencing (`hanu_runtime`)

Workers post events to one bounded mailbox in `runtime/queue.zig`. Only `engine.zig` dispatches and commits. UI observers receive reports and never change the published head directly. After each foreground or background commit, the runtime reports `published` with the new head. `reconcileTo` never does, so frontends commit only published history.

**Turn ownership**

One headless JSON controller calls `Runtime.run` and `drainCommands`, resets the turn meter and numbers turns. After a successful run, if no cancel is pending, the controller calls `takeSteering()` under the turn lock. Leading steering extends the same turn. Once the controller fixes the outcome, input during export belongs to the next turn. Under the input lock, it writes `result` and clears the active flag. Pending navigation then runs in order. `reconciled` follows `result`.

Turn file capture requires `Options.record_files` or `Observer.files`:

- The first admitted Guard starts an asynchronous baseline scan at the launch path. Retries, steering and tool batches share it. The end scan starts when interactive `run` returns or the headless controller fixes the outcome. Neither result nor handoff waits for it.
- Only the owner delivers files, and only for the last published foreground head on the current lineage, even for incomplete turns. Controls, background settlement and unpublished work have no file result.
- The app binds `Options.record_files` to `Session.appendTurnFiles` ([§3.1](3-dataplanes.md#31-hanu_store-content-addressed-storage--crash-consistent-durability)). Capture adds no model input or JSON event. Startup removes abandoned, unlocked scan directories.

**Background tasks and auto-wake**

The mailbox lock protects a 4-bit ready mask and 4 expected tokens. Reject stale generations before setting bits. Workers signal through a nonblocking wake pipe without touching Store or UI. At closed safe points the foreground owner joins workers, publishes results and frees slots outside the lock, leaving the foreground terminal queue alone. The UI takes over after the foreground worker exits.

A real head change or exit first stops foreground work, drops unpublished plans and cancels and settles background tasks on the old branch. If settlement fails, leave `head` unchanged. `/segment` and foreground cancellation leave background tasks running.

Auto-wake requires `Options.canTask()`. Arm it only after publishing real, non-blank human input, including the first message, a `/skill` expansion or steering.

- Only a newly settled batch with at least one non-cancelled result can create a wake hint. Keep one hint with control epoch, published `head` and last item ID. Combine hints in the same epoch without queueing them. Any request covering the batch consumes the hint.
- Priority, highest first: exit, cancel, navigation and `EffectsUnknown` as a group; human input; existing tool follow-up; a new hint. Check controls, `head`, credentials and budget both when idle and before opening a Guard. Only one owner may send.

`meta.json` persists `auto_used` (native integer `0..6`, default `0`) and `auto_tripped` (bool, default `false`). Validate both strictly before tail repair. Forks inherit both. Reset them only in the `meta.json` write that publishes a human turn. Clear the in-process rapid-exit window then too.

For an explicit background-origin request, `begin` charges once per logical request before issuing a Ticket. Transport retries share the Guard. Failure and cancellation give no refund. Tool follow-ups in an auto turn keep charging until a human takes over. Human-turn follow-ups neither charge nor reset the budget.

The rapid-exit breaker uses `.awake` monotonic completion order. Within one human cycle it trips on the 3rd distinct task lasting `<= 2,000 ms` in a sliding `10,000 ms` window.

- Count normal and non-zero exits, signals, timeouts and explicit launch failures (as `0 ms`).
- Exclude human-requested cancellations, revocations before start, duplicate notices, missing evidence and late reports of completions before reset.
- Latch the breaker atomically with settlement. Suppress even the current auto-send. Cooldown, head navigation and restart never unlock it.

**Fencing and head changes**

Cancel, `/rewind`, `/branch`, `/clear` and `/segment` advance the runtime Epoch and invalidate older send credentials. Retries advance only the Ticket generation within that Epoch. Previews, completions and wakes carry matching keys. Recheck the Ticket before send. The store's transactional epoch fences on-disk drafts separately.

To reconcile the head:

1. Stop model and backoff tasks and reap started Bash process groups. Accept only published batch boundaries. Clear intents only with all returned results for that epoch.
2. `selectHead` atomically publishes the new ref and restores closed context, `cwd` and exported environment.
3. Before any frontend notification that can fail, `reconcileTo` resets the link, clears steering (parks it on interactive cancellation) and syncs the meter. It then reports cwd, branch and `.idle`. `--resume` recovers the same lineage from disk with a fresh link.

**Steering and paused input**

Ordinary input while busy shares one FIFO of 16 messages including in-flight submissions. Assign interactive submissions non-reused IDs under the mailbox lock. At the next request snapshot the owner consumes them in order as `user_message(source = .steer)`. Retries and interruptions cannot restore recall. Unconsumed text never enters the session or headless events.

Recall removes only the expected tail ID after the empty editor accepts the original text. If typing, paste or an overlay wins the race, leave the item queued.

Interactive cancellation (`Esc`, `Ctrl+C` or `/cancel`) parks all unconsumed items, even mail that cancel overtook in a full mailbox. Background tasks can settle without sending.

- Recall all items to empty the queue, or send a new message to resume in FIFO order, paused items first. Blank input, local inspection and rejected submissions do not resume it.
- Successful `/rewind ID`, `/branch`, `/clear` and `/segment` discard the queue. Unknown effects, missing credentials, unusable sessions and exit also clear it. Neither acknowledgment nor restore replays it.

For headless JSON, the first idle user line reserves a turn. Active steering uses the runtime's 16 slots. Overflow and lines after a cancel wait in a 16-entry FIFO for later turns. When full, read one line ahead. Handle a cancel immediately or hold any other line until space opens. Ignore duplicate cancels until turn end. Without an active or reserved turn, cancel reports `NoActiveTurn`.

**Run limits**

`-p` and `--json-events` accept these flags. Flags override the corresponding environment variables. None of these limits is a file key:

- `--max-turns` / `HANU_MAX_TURNS`: 1–10000 completed responses.
- `--max-cost` / `HANU_MAX_COST`: positive USD with up to six decimal places.
- `--timeout` / `HANU_TIMEOUT`: positive integer followed by `s`, `m`, `h`, `d` or `w`. Include idle time.
- `--hard-limits` / `HANU_HARD_LIMITS` (`1` or `0`).

By default the last tool receipt carries one combined notice for each newly reached set of limits. Only publication counts. If the notice would exceed 8 MiB, omit it and retry on the next receipt.

L3 passes no price unless all required rates exist. Kimi requires `cache_write` even with zero writes. A soft cost limit warns on unknown cost (`known:false`). Missing prices set `start.limits.cost_enforced:false`.

Hard mode refuses an unpriced cost cap at startup. `CostUnenforceable` names the missing `models.json` field: `price` or `price.cache_write`. If usage reaches a cap or cost becomes unknown, block the next turn or retry. A hard timeout cancels active work. An idle deadline emits `limit` with `idle:true` and no `result`.

If enabled, the soft notice asks the model to write progress, remaining work, next step and pitfalls to `$HANU_NOTE_FILE` before stopping. Only foreground Bash receives the path. The request grants no extra turn. Hard limits suppress it even if configured. Accept only a regular UTF-8 file modified since launch, never a symlink.

**Workers and accounting**

Every Bash launch, including background tasks, receives the remaining `HANU_MAX_TURNS` (own responses), `HANU_MAX_COST` (own plus reported worker costs), `HANU_TIMEOUT` (whole seconds with `s`) and, in hard mode, `HANU_HARD_LIMITS=1`. Unknown cost omits the soft cap and leaves no hard allowance.

At `0` or `0s`, a hard child refuses startup (`BudgetExhausted`, exit `3`). A soft child emits `limit` at startup and adds a notice to its first tool receipt. Explicit child flags can raise inherited limits.

Bash receives `HANU_AGENT_LEDGER` (the session's `agents/<parent_run>/`, mode `0700`) and `HANU_AGENT_RUN` (parent's run ID). A headless child uses a fresh random run ID even on resume. After each charge and at exit it atomically replaces its `0600` report.

For notices and hard checks, count only this run's direct children, including the descendant costs they report. Grandchild spend reaches the parent on the child's next write, so a background child's amounts can lag. A hard parent stops sending when the reported sum reaches the cap. Each child enforces its own cap, but concurrent children each get the entire remainder.

Totals can be low if a child dies before reporting, a report disappears, a worker is not Hanu, ledger variables are missing or a soft-limit scan truncates. Bash runs as the same user and can change reports. For strict caps see [§6.2](6-invariants.md#62-explicit-negative-space-checklist).
