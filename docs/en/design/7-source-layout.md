# 7. Source layout

See the [directory map](../../../AGENTS.md#layout) for source and test locations and [§1](1-layers.md) for module ownership and allowed imports.

`src/model/types.zig` owns UTF-8 cleanup, including the end of a bounded read, and the exact `BashHandover` receipt marker used by the runtime, journal validation and TUI replay. `src/model/user_feedback.zig` defines pure `std`-only user-feedback records, checksummed envelopes, folding, `RouteIdentity`/`RouteDescriptor` and `TurnEnd` (tested by `user_feedback_test.zig`). `src/model/episode.zig` defines pure L0 `Episode`, `OutcomeSummary`, `NodeFrictionFacts`, `DerivedSignals`, `EpisodeCost` and `DriftSummary` types and reducers (tested by `episode_test.zig`). `model_test.zig` covers public values and prompts; `task_test.zig` covers task parsing and folding. Tests that need private helpers stay with the implementation.

Inside `src/provider`:

- `codec.zig` (Responses), `chat.zig` (Chat Completions) and `messages.zig` (Messages) share projection, replay, Bash, usage and redacted error excerpts in `common.zig`. `semantics_test.zig` checks the shared contracts.
- `transport.zig` owns the session. `exchange.zig` tracks one attempt, including its progress deadline and terminal result. `ws_link.zig` keeps a single reader and writer task across attempts: TLS 1.3 KeyUpdate can change both directions. Check both buffered plaintext and underlying stream bytes before polling.
- `http.zig` owns credentials, headers, endpoints, content type and `Retry-After`. `catalog.zig` uses it directly. The HTTP client and each page’s scratch arena use the supplied general-purpose allocator. Release scratch before the next GET; only decoded rows and their strings go into the output arena owned by the model report.

Inside `src/app/`:

- `settings.zig` adapts Config requests to the launch directory, environment and flags. It keeps saved secrets out of the TUI, validates collection edits offline and uses the same writer as the CLI. `selection.zig` builds model choices and checks them again before saving or applying them. Only TUI builds load `settings_test.zig` and `selection_test.zig`.
- `connection.zig` borrows the launch directory, environment, flags and I/O through `Context`. It checks the catalog and credential binding for Config, prepares writes and reports the files replaced.
- `launch_model.zig` supplies the provider label and startup pricing rules to both launch and live model selection without depending on a frontend. `output_test.zig` checks CLI output in both builds.
- `setup.zig` decides whether a start opens setup, fills in its choices, requests the model list, checks the next launch and saves through `settings.zig`.
- `cli.zig` defines command names, output columns and option rules. `parse.zig` reads operands once, keeping the first usage error while checking for help, version and JSON events. `help.zig` builds help at compile time from the command specifications and `config.keys`. `feedback_cmd.zig` implements `hanu feedback add|list|show|resolve|export|mine` (including `export --include-implicit`) through `hanu_runtime` (never importing `hanu_store`) and supplies active redaction secrets from resolved config/credentials for mining and export.
- `main.zig` dispatches commands. `launch.zig` checks the launch directory, resolves `data_root`, `project_key`, `base_url` and `run_purpose`, creates or resumes the session and starts the frontend. A new fork is removed on failure only until the frontend signals startup. `startup_log.zig` holds up to 16 warnings or errors of 4,224 bytes each for the TUI and counts dropped lines.

Inside `src/config/`:

- `settings.zig` defines keys and reads individual layers. `config.zig` resolves them and explains each value. `edit.zig` stages one layer and validates model default saves. The Config adapter checks the combined preview before `files.zig` checks, reads, locks and publishes the batch. `escape.zig` escapes untrusted text for the terminal.
- `providers.zig` holds named connections and matches model prefixes. `models.zig` loads local capabilities and records the trusted API before applying project overrides. Only `catalog.zig` combines remote observations with benchmark data. All gateway requests use `config.gateway`. It selects the provider and calls `auth.zig`, which checks the environment before reading the saved key directly through `credentials.zig`. The resolved `auth.Gateway` is shared with `catalog.zig`.

`src/ownership.zig` checks open descriptors for `config`, `hanu_store` and `hanu_exec`. Config and Store also share private creation modes and directory sync. `src/ownership_test.zig` checks descriptor ownership.

`src/exec/child.zig` launches Bash and Git with SIGHUP, SIGINT, SIGQUIT and SIGTERM unblocked and their default actions restored. It gives each Bash call its own session. `src/exec/git.zig` owns the launch and status probes. `src/exec/bash.zig` shares its executable lookup and non-reaping exit check. `src/exec/turn_diff.zig` uses the Git runner directly and clears inherited `GIT_*` variables for each scan.

In `src/store/`:

- `session.zig` owns the writer, turn guards and commits. `metadata.zig` checks publication metadata and plans pending tasks. `background_history.zig` indexes their origins and settlements.
- `journal.zig` frames JSONL records in 16 KiB chunks, verifies hashes and annotations (`turn_files` and `turn_end`), and replays the journal for recovery and hot forks. `files.zig` handles bounded reads, file identity and atomic replacement. `archives.zig` opens, creates, copies and collects archives. It renames pinned spills on adoption. `call_files.zig` isolates editable files per movable call.
- `scan.zig` walks sessions, streams verified batches and salvages damaged logs. `inventory.zig` handles names, listings and locked removal. `report.zig` builds exports, `/export` files and run handoffs; `handoff.zig` manages the separate live task exchange. `handoff_test.zig` checks paging and admission through the task CLI.
- `feedback.zig` owns `0700`/`0600` ownership-verified append-only feedback logs (`feedback/<stem>.jsonl` with 16 MiB rotation and dedicated `<stem>.lock`), write-once `models/<route_key>/route.json`, lock-free queries with evidence verification and bounded redacted explicit export (tested by `feedback_test.zig`).
- `signals.zig` owns lock-free read-only episode reconstruction, tree-ancestry fork deduplication, stratified mining, per-route fingerprint drift summaries and combined redacted `--include-implicit` bundle export (tested by `signals_test.zig`).
- `stats.zig` owns the daily cache and range summaries. A clean zero-byte journal with no `meta.json` means the session has not started. After publication, a zero-byte journal is unreadable, including in a fork. `src/runtime/engine.zig` exposes inventory, Stats, feedback and signals. L3 supplies the private cache directory and clock reading.

Inside `src/runtime/`:

- `engine.zig` owns runtime state, initialization, shutdown and frontend queries. It binds sibling implementations to the owner type at compile time. Only test builds load `engine_test.zig`, `image_test.zig` and `recovery_test.zig`.
- `controls.zig` parses commands, manages steering and reconciles navigation. `turn.zig` owns foreground attempts, tool authorization and publication. `queue.zig` is the single mailbox.
- `shell.zig` runs a command the user typed and holds its result until a message carries it. Only test builds load `shell_test.zig`.
- `handover.zig` owns the Bash job and transfers the future at the publication boundary. `handover_test.zig` exercises that boundary without a terminal.
- `tasks.zig` plans, activates and settles background work and checks auto-wake eligibility. `background.zig` manages slots, workers and archive verification.
- `files.zig` reads the plan and captures turn files. `project_instructions.zig` locates project instructions. `project_instructions_test.zig` checks lookup boundaries and truncation. `accounting.zig` tracks limits, child budgets and run handoffs; `ledger.zig` reads and writes run reports. `feedback.zig` owns live feedback targeting, pending-bind tracking and the bounded async FIFO writer (tested by `feedback_test.zig`).

Inside `src/headless/`:

- `root.zig` owns launch and shutdown. It creates the host before the runtime and releases it after runtime shutdown. Only test builds load `headless_test.zig`.
- `input.zig` reads bounded JSONL commands. `controller.zig` reserves turns, queues input and handles cancellation, deadlines and handoffs.
- `host.zig` renders plain text, JSONL and terminal status. `heartbeat.zig` tracks quiet periods and checks the active turn before trying the output stream. The turn and stream locks never nest.
- `signals.zig` handles termination signals and worker completion with `signalfd` on Linux and `kqueue` on macOS.

Inside `src/tui/`:

- `setup.zig` holds the setup screens, their event loop and painter.
- `app.zig` wires the TTY loop to the runtime. `model_choice.zig` defines the provider and catalog fields, public rows and selection callbacks. `worker.zig` coordinates turns, controls and observer callbacks. It copies the Bash move token and spawn time under the view lock. `term.zig` owns signals and terminal modes. `external.zig` runs the outside editor and reads its file back. `alert.zig` decides whether and how to notify an absent user. `frame.zig` normalizes terminal dimensions and paints the primary region (`region.zig`) and alternate screen. Fullscreen chat and panels share the alternate screen. `hit.zig` matches presses and releases against the controls painted by `ui.zig` and the list views. `opener.zig` handles other mouse events, opens links and passes copies to tmux. `symbols.zig` replaces symbols the terminal cannot draw as frames are printed.
- `decoder.zig` frames input. `editor.zig` owns the draft, history, undo, kill ring and paste tokens. `image_input.zig` reads pasted image files and finds their labels in a message. `file_picker.zig` holds the `@` list and starts its scans, which `exec/paths.zig` runs behind `Runtime.listPaths`. `slash.zig` defines the popup and registry; `commands.zig` handles completion and submission.
- `view.zig` separates shared state from TTY-only `View.ui`. `viewport.zig` holds each surface’s position and selection. `view.zig` applies invalidations to all viewports. `projection.zig` builds cells from reports and journal replay. `transcript.zig` handles commits, layout, selection and scrolling. `chrome.zig` paints the composer and status lines. `turn_status.zig` tracks streamed output and thinking time and formats turn clocks. `tasks_view.zig` manages the task window, dock and archive tails.
- `cells.zig` measures blocks and scroll anchors. `bash_cell.zig` groups calls, `bash_activity.zig` classifies them for the summary and `turn_files.zig` maps changed files to rows. Only painting interns links. `text_units.zig` defines text boundaries for raw and Markdown layout. `media.zig` caches local raster previews.
- `markdown.zig` keeps answer paths across wraps. `panel_io.zig` opens files from clicks or `/open`. `panel/reader.zig` owns the snapshot, checks added lines and draws the gutter beside the searchable text in `panel/text_viewer.zig`. `app.zig` moves the reader between the overlay and `View.ui.pane`. `frame.zig` paints both child windows into one hit map. `opener.zig` translates mouse coordinates for the pane.
- `media.zig` decodes previews and full pictures. `picture.zig` fits the picture to the page, paints half blocks or Unicode placeholders and frames Kitty commands. `previews.zig` uploads and deletes the pictures of fullscreen chat. `app.zig` sends one chunk per input loop. `term.zig` deletes the image before terminal handback.
- `panel_io.zig` manages session and preview reads, usage snapshots, agent ledgers and plan reads. `panel/overlays.zig` dispatches the tagged union. `panel/picker.zig` draws rewind and log lists. `panel/text_viewer.zig` and the transcript viewer use `panel/find.zig` for search, and `text_viewer.zig` uses `panel/pager.zig` for archive windows.
- `panel/sessions_scan.zig` scans and filters without libvaxis. `panel/sessions.zig` handles keys, preview and drawing. `panel/progress.zig` follows work by ID. `panel/context.zig` and `panel/help.zig` draw the context and help panels. `panel/feedback_picker.zig` draws the `/fb` target picker and single-line note form without importing `config` or `hanu_store`.
- `panel/model.zig` draws the model and effort form and handles its keys. `panel_io.zig` loads the catalog and submits an owned choice outside the view lock.
- `panel/connection.zig` combines the model picker and hidden field in Config. `panel/connection_view.zig` draws the forms, review, HTTP confirmation and restart options.
- `panel/settings.zig` owns tab navigation and scrolling. `panel/status.zig` shows the running session. `panel/config.zig` owns the draft and previews. `panel/hidden.zig` masks input and wipes buffers. `panel/config_view.zig` draws the list, form and review. `panel/usage.zig` and `panel/stats.zig` share the table layout in `panel/report.zig`. `panel/stats.zig` draws Overview and Models and formats the selected text report.
- `list_cursor.zig` and `line_input.zig` provide allocation-free viewport and single-line editing state. Locales share `i18n/strings.zig`. Only tests load sibling `*_test.zig` files, including `app_test.zig`, `view_test.zig`, `markdown_test.zig` and those in `panel/`.
- `panel/status.zig` defines the settings display input. `panel/report.zig` owns the model usage rows. `region_test.zig` keeps the test terminal and scrollback checks. `panel/config_test.zig` and `panel/connection_test.zig` exercise the forms through their public interfaces.
- `glyph_guard_test.zig` checks surface literals and drawing calls. `overlay_guard_test.zig` checks how the overlay and hidden input are borrowed. `i18n.zig` checks help group sizes and distinguishes time, display mode and log source in both Chinese locales.
