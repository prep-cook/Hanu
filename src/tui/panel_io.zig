//! Snapshot reads, session actions and cancellable panel loaders.

const std = @import("std");
const projection = @import("projection.zig");
const history = @import("transcript.zig");
const Todo = @import("todo.zig");
const Picker = @import("panel/picker.zig");
const FeedbackPicker = @import("panel/feedback_picker.zig");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const View = @import("view.zig");
const overlays = @import("panel/overlays.zig");
const Index = @import("panel/sessions_scan.zig");
const Sessions = @import("panel/sessions.zig");
const Usage = @import("panel/usage.zig");
const Model = @import("panel/model.zig");
const Choice = @import("model_choice.zig");
const i18n = @import("i18n.zig");
const Config = @import("panel/config.zig");
const Settings = @import("panel/settings.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub fn PanelIO(comptime App: type) type {
    return struct {
        const Worker = @import("worker.zig").Worker(App);

        pub fn openFile(s: *App, path: []const u8, click: ?@import("hit.zig").Target, opening: u64) !void {
            const Reader = @import("panel/reader.zig");
            var arena = std.heap.ArenaAllocator.init(s.a);
            defer arena.deinit();
            const tmp = arena.allocator();
            const ui = &s.view;
            const busy = s.busy();
            const req = if (click) |t| blk: {
                try ui.mutex.lock(s.io);
                defer ui.mutex.unlock(s.io);
                var req = Reader.Request.resolve(ui, t) orelse return;
                req.path = try tmp.dupe(u8, req.path);
                break :blk req;
            } else Reader.Request.parse(path);
            var result = Reader.load(s.a, tmp, s.io, s.launch_dir, ui.home_dir, req);
            ui.mutex.lockUncancelable(s.io);
            defer ui.mutex.unlock(s.io);
            if (opening != s.opened.load(.monotonic) or (click != null and Reader.Request.resolve(ui, click.?) == null)) {
                if (result) |*stale| stale.reader.deinit(s.a) else |_| {}
                return;
            }
            const words = &i18n.of(ui.lang).viewer;
            var snapshot = result catch |err| return ui.showFeedback(switch (err) {
                error.FileNotFound => words.open_missing,
                error.InvalidSize => words.open_regular,
                error.Binary => words.open_binary,
                error.InvalidUtf8 => words.open_utf8,
                error.TextTooLong => words.open_large,
                error.NoPath => words.open_usage,
                else => words.open_failed,
            });
            if (req.turn != null) if (snapshot.relative) |rel| for (ui.blocks.items) |*b| {
                if (b.turn != req.turn or b.files == null) continue;
                for (b.files.?.list.items) |f| if (std.mem.eql(u8, rel, f.raw)) snapshot.reader.mark(snapshot.raw, f.patch);
            };
            const transcript = s.overlay != null;
            if (!transcript and snapshot.reader.picture == null) ui.closePane();
            snapshot.reader.transcript = transcript;
            ui.clearFeedback();
            _ = s.opened.fetchAdd(1, .monotonic);
            s.overlay = .{ .reader = snapshot.reader };
            if (ui.ui.fullscreen) s.fitPane(s.terminal.screen.width);
            if (busy and s.overlay != null) history.pin(ui, if (transcript) &ui.ui.transcript else &ui.ui.chat);
        }

        /// Read the plan file outside `view.mutex`, then update `view.todo` under it.
        pub fn readTodo(s: *App) !void {
            if (s.view.session_dir == null) return; // immutable after startup; null in engine-less tests
            const buf = try s.a.alloc(u8, Todo.max_bytes + 1);
            defer s.a.free(buf);
            const raw = s.engine.readTodo(buf);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try s.view.todo.update(s.a, raw, s.view.now());
            if (s.view.status != .working) s.view.todo.finish();
        }

        /// Read sessions outside the lock. Use the last launch until the Git probe succeeds.
        pub fn openSessions(s: *App) !void {
            var list = (try readSessions(s, false)) orelse return;
            errdefer list.deinit();
            const opening = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.closeOverlay();
                s.overlay = .{ .sessions = list };
                break :blk s.opened.load(.monotonic);
            };
            // An earlier probe is not waited for: the 2 s bound ends it, and closing
            // its picker makes it drop what it finds.
            if (s.launch_dir.len != 0) s.git_probe.concurrent(s.io, probeGit, .{ s, opening }) catch {};
        }

        /// The launch directory's branch and repository now, for the picker opened as `opening`.
        fn probeGit(s: *App, opening: u64) void {
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const git = rt.gitLaunch(ar.allocator(), s.io, s.engine.base, s.launch_dir) catch return;
            if (git.git_common_dir.len == 0) return;
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.opened.load(.monotonic) != opening) return;
            const list = sessionList(s) orelse return;
            list.index.live(list.arena.allocator(), git.git_branch, git.git_common_dir) catch {};
        }

        /// Without an effort, start on the running one or on the default of model `id`.
        fn readModel(s: *App, mode: Model.Mode, id: ?[]const u8, effort: ?m.Effort, hint: ?*?m.Refusal) !Model {
            var arena = std.heap.ArenaAllocator.init(s.a);
            errdefer arena.deinit();
            const catalog = try s.modelCatalog(arena.allocator(), id, hint);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const live = s.view.model;
            // Effort stays on the running entry, whatever the catalogs now say.
            const sel = s.engine.selection();
            const rows = if (mode == .effort) try arena.allocator().dupe(Choice.Row, &.{.{
                .model = try arena.allocator().dupe(u8, live),
                .notes = null,
                .levels = catalog.levels,
                .effort = sel.effort,
                .price = sel.price,
                .context_window = sel.context_window,
                .context_budget = sel.context_budget,
                .max_tokens = sel.max_tokens,
            }}) else catalog.rows;
            var form = try Model.Form.init(rows, live, id orelse live, effort orelse std.meta.stringToEnum(m.Effort, s.view.effort), mode);
            if (effort == null and form.moved()) form.effort = form.row().effort;
            if (mode == .model) form.group(catalog.tabs);
            return .{ .arena = arena, .versions = catalog.versions, .form = form };
        }

        /// Whether the picker opened. `typed` starts on that model, listed or not.
        pub fn openModel(s: *App, mode: Model.Mode, typed: ?[]const u8) !bool {
            const words = &i18n.of(s.view.lang).picker;
            if (s.selection == null) {
                try s.note(words.read);
                return false;
            }
            const opening = s.opened.load(.monotonic);
            var hint: ?m.Refusal = null;
            var result = readModel(s, mode, typed, null, &hint);
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.opened.load(.monotonic) != opening or s.overlay != null) {
                if (result) |*panel| panel.deinit() else |_| {}
                return false;
            }
            const panel = result catch |err| {
                if (hint) |refusal| {
                    const text = try refusal.text(s.a, &i18n.of(s.view.lang).config.refusal);
                    defer s.a.free(text);
                    try s.view.note(text);
                } else try s.view.note(if (err == error.UnknownModel) words.args else words.read);
                return false;
            };
            s.closeOverlay();
            s.overlay = .{ .model = panel };
            return true;
        }

        /// Why this model cannot be chosen now, or null.
        fn blocked(s: *App, req: Choice.Choice) !?[]const u8 {
            const words = &i18n.of(s.view.lang).picker;
            const restarts, const background = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                const o = if (s.overlay) |*o| o else return null;
                if (o.* != .model or req.model == null) return null;
                const row = o.model.form.row();
                break :blk .{ row.gateway != null, row.background };
            };
            if (restarts) if (try s.unsettled()) |why| return why;
            if (background) return null;
            // A worker may be appending to the session read below.
            if (!try Worker.joinFinished(s) or s.worker != null) return words.busy;
            return if (try s.engine.replaysBackground(s.a)) words.background else null;
        }

        pub fn modelAction(s: *App, a: A, opening: u64, req: Choice.Choice) void {
            const why = blocked(s, req) catch i18n.of(s.view.lang).picker.busy;
            if (why) |text| {
                s.view.mutex.lockUncancelable(s.io);
                defer s.view.mutex.unlock(s.io);
                if (s.opened.load(.monotonic) == opening and s.overlay != null and s.overlay.? == .model) s.overlay.?.model.notice = .{ .text = text };
                return;
            }
            var hint: ?m.Refusal = null;
            var choice = req;
            choice.hint = &hint;
            const result = s.confirmModel(a, opening, choice);
            // A masked save changed the User layer. Reload its versions and
            // model-bound settings so `s` can apply the draft without a write.
            var refreshed: ?Model = null;
            if (result) |done| {
                if (done.project) refreshed = readModel(s, if (req.model == null) .effort else .model, req.model, req.effort, null) catch null;
            } else |_| {}
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.opened.load(.monotonic) != opening or s.overlay == null or s.overlay.? != .model) {
                if (refreshed) |*panel| panel.deinit();
                return;
            }
            const p = &s.overlay.?.model;
            const words = &i18n.of(s.view.lang).picker;
            const done = result catch |err| {
                p.notice = if (hint) |refusal| .{ .refused = refusal } else switch (err) {
                    error.NotDefaultModel => .not_default,
                    error.Busy => .{ .text = words.busy },
                    error.FileChanged => .{ .text = words.stale },
                    error.ProviderBaseConflict => .{ .text = words.base_url },
                    error.UnsupportedEffort, error.EffortRequired => .{ .apply = words.invalid_effort },
                    error.InvalidConfig => if (req.save) .{ .apply = words.invalid } else .{ .text = words.budget },
                    error.UnsupportedTransport => .{ .text = words.transport },
                    error.WorkerKey => .{ .text = words.worker_key },
                    else => if (req.save) .{ .apply = words.failed } else .{ .text = words.read },
                };
                return;
            };
            if (done.no_key) |missing| {
                const text = p.arena.allocator().print("{s}{s}{s}{s}", .{ missing.provider, words.no_key[0], missing.variable, words.no_key[1] });
                p.notice = .{ .text = text catch words.read };
                return;
            }
            if (done.env) |name| {
                p.notice = .{ .apply = std.fmt.bufPrint(&p.message, "{s} {s}", .{ name, words.locked }) catch words.failed };
                return;
            }
            const text = Model.outcome(words, req.save, done);
            if (refreshed) |panel| {
                p.deinit();
                p.* = panel;
                p.notice = .{ .text = text };
                return;
            }
            s.closeOverlay();
            // confirmModel reserved this storage before the write.
            s.view.clearFeedback();
            s.view.clearHint();
            s.view.hint.appendSliceAssumeCapacity(text);
        }

        pub fn openSettings(s: *App, tab: Settings.Tab) !void {
            const opening = blk: {
                s.readers.lockUncancelable(s.io);
                defer s.readers.unlock(s.io);
                cancelReaders(s);
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.closeOverlay();
                s.overlay = .{ .settings = .{ .tab = tab } };
                break :blk s.opened.load(.monotonic);
            };
            if (tab == .config) configAction(s, opening, .{});
        }

        /// No worker owns a draft. The TTY completes a request before taking
        /// another key, but inspect can still replace the panel during a read.
        pub fn configAction(s: *App, opening: u64, req: Config.Request) void {
            const service = s.config orelse return;
            if (!settingsOpen(s, opening)) return;
            var ar = std.heap.ArenaAllocator.init(Config.Hidden.wiping(&s.a));
            var taken = false;
            defer if (!taken) ar.deinit();
            const preview = req.action == .preview;
            var hint: ?m.Refusal = null;
            var request = req;
            request.hint = &hint;
            request.background = s.background;
            const result: anyerror!Config.Result = if (preview) previewTheme(s, req.preview) else service.apply(service.ctx, ar.allocator(), request);
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.opened.load(.monotonic) != opening or s.overlay == null or s.overlay.? != .settings) return;
            const c = &s.overlay.?.settings.config;
            const data = result catch |err| {
                if (req.action == .save) c.suspendSecrets();
                if (hint) |refusal| {
                    c.repair = refusal;
                    c.notice = .repair;
                    return;
                }
                c.notice = switch (err) {
                    error.InvalidCredential => .bad_key,
                    error.MissingEnvironment => .no_env,
                    error.InvalidModelsCatalog, error.UnsupportedEffort, error.EffortRequired => .bad_model,
                    error.InvalidPrice => .bad_price,
                    error.InvalidCredentials, error.UnsafeCredentials, error.MissingHome, error.ReadableCredentials => .no_store,
                    error.ReflectedSecret => .unsafe,
                    error.BindingConflict, error.InsecureHttp => .binding,
                    error.ReservedHeader => .reserved,
                    error.HeaderTooLong => .header_limit,
                    error.InvalidBinding => .bad_binding,
                    error.InvalidArguments => .bad_args,
                    error.MissingSecret => .reenter,
                    error.DuplicateEntry => .duplicate,
                    error.InvalidName => .bad_name,
                    error.ReservedVariable => .taken,
                    error.Unsaved => .dirty,
                    error.FileChanged => .stale,
                    error.InvalidTheme => .bad_theme,
                    error.AccessDenied, error.PermissionDenied, error.UnsafeFile, error.UnsafeDirectory, error.MissingConfigHome => .failed,
                    else => switch (req.action) {
                        .load, .scope => .read_failed,
                        .save => .failed,
                        else => .invalid,
                    },
                };
                return;
            };
            if (preview) {
                c.form_palette = data.palette;
                return;
            }
            if (req.action == .save and data.partial.len == 0) {
                if (data.palette) |active| s.view.ui.active = active;
                if (data.language) |lang| s.view.lang = lang;
                if (data.notify) |mode| s.alerts = mode;
                s.display = data.display;
            }
            c.accept(ar, req, data);
            taken = true;
        }

        fn previewTheme(s: *App, name: []const u8) !Config.Result {
            return .{ .rows = &.{}, .version = null, .palette = try @import("theme.zig").load(s.a, s.io, s.config_dir, name, s.background) };
        }

        pub fn installFeedback(s: *App, choices: []const rt.FeedbackTargetChoice) !void {
            var picker = try FeedbackPicker.init(s.a, choices);
            errdefer picker.deinit();
            s.readers.lockUncancelable(s.io);
            defer s.readers.unlock(s.io);
            cancelReaders(s);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            s.loan = null;
            s.dropOverlay();
            s.overlay = .{ .feedback = picker };
        }

        pub fn openFeedback(s: *App) !bool {
            if (!s.engine.opts.rsiEnabled()) {
                try s.note(i18n.of(s.view.lang).feedback.disabled);
                return false;
            }
            if (try Worker.joinFinished(s) and s.worker == null) {
                var ar = std.heap.ArenaAllocator.init(s.a);
                defer ar.deinit();
                const choices = try s.engine.feedbackTargets(ar.allocator());
                try installFeedback(s, choices);
                return true;
            }
            _ = Worker.ctl(s, .feedback_targets) catch |err| switch (err) {
                error.QueueFull => {
                    try s.note(i18n.of(s.view.lang).feedback.queue_full);
                    return false;
                },
                else => return err,
            };
            return true;
        }

        pub fn feedbackAction(s: *App, opening: u64, req: rt.FeedbackInput) !void {
            const outcome = try Worker.submitFeedback(s, req);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const words = &i18n.of(s.view.lang).feedback;
            if (s.opened.load(.monotonic) == opening) if (s.overlay) |*o| if (o.* == .feedback) {
                switch (outcome) {
                    .accepted => s.closeOverlay(),
                    .queue_full => o.feedback.setNotice(words.queue_full),
                    .refused => o.feedback.setNotice(if (s.view.feedback.items.len != 0) s.view.feedback.items else words.unavailable),
                }
                return;
            };
            if (outcome == .queue_full) try s.view.showFeedback(words.queue_full);
        }

        /// Under readers. Build the replacement first so failure preserves the open panel.
        pub fn inspect(s: *App, kind: @FieldType(rt.Report, "inspect")) !void {
            var next = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                break :blk switch (kind) {
                    .tree => overlays.Overlay{ .tree = try Picker.Tree.init(s.a, s.engine, s.view.lang) },
                    .context => try overlays.context(s.a, s.engine, &s.view),
                };
            };
            errdefer next.deinit(s.a);
            cancelReaders(s);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            s.loan = null;
            s.dropOverlay();
            s.overlay = next;
        }

        fn settingsOpen(s: *App, opening: u64) bool {
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            return s.opened.load(.monotonic) == opening and s.overlay != null and s.overlay.? == .settings;
        }

        /// Under readers, outside view.mutex.
        pub fn cancelReaders(s: *App) void {
            s.stats_load.cancel(s.io);
            s.agents_load.cancel(s.io);
        }

        /// Cancel and join the settings readers. Never under view.mutex: a reader
        /// takes it to deliver.
        pub fn stopReaders(s: *App) void {
            s.readers.lockUncancelable(s.io);
            defer s.readers.unlock(s.io);
            cancelReaders(s);
        }

        /// Hand a reader's result, Stats or Agents, to the open settings panel, which
        /// takes it; dropped when the panel closed.
        fn deliver(s: *App, opening: u64, result: anytype) void {
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            const o = if (s.overlay) |*o| o else null;
            if (s.opened.load(.monotonic) != opening or o == null or o.?.* != .settings) {
                if (result) |done| done.destroy();
                return;
            }
            const u = &o.?.settings;
            if (@TypeOf(result) == ?*rt.stats.Snapshot) u.stats.loaded(result) else u.usage.agentsLoaded(result);
        }

        pub fn readStats(s: *App, opening: u64) void {
            s.readers.lockUncancelable(s.io);
            defer s.readers.unlock(s.io);
            if (!settingsOpen(s, opening)) return;
            const now = Io.Clock.real.now(s.io).toMilliseconds();
            s.stats_load.concurrent(s.io, loadStats, .{ s, opening, now }) catch deliver(s, opening, @as(?*rt.stats.Snapshot, null));
        }

        fn loadStats(s: *App, opening: u64, now: i64) void {
            const st = blk: {
                const root = sessionsRoot(s) catch |err| switch (err) {
                    error.Canceled => return,
                    else => break :blk null,
                };
                defer root.close(s.io);
                break :blk rt.stats.load(s.a, s.io, root, s.cache_dir, now) catch |err| switch (err) {
                    error.Canceled => return,
                    else => null,
                };
            };
            deliver(s, opening, st);
            s.wake();
        }

        /// Agents view or refresh: cancel and join the old read outside view.mutex.
        pub fn readAgents(s: *App, opening: u64) void {
            s.readers.lockUncancelable(s.io);
            defer s.readers.unlock(s.io);
            // A report may have replaced the panel since the key asked.
            if (!settingsOpen(s, opening)) return;
            s.agents_load.cancel(s.io);
            s.agents_load.concurrent(s.io, loadAgents, .{ s, opening }) catch deliver(s, opening, @as(?*Usage.Agents, null));
        }

        fn loadAgents(s: *App, opening: u64) void {
            const ag = Usage.Agents.load(s.a, s.io, s.engine.sessionDir()) catch |err| switch (err) {
                error.Canceled => return,
                else => null,
            };
            deliver(s, opening, ag);
            s.wake();
        }

        /// The open /resume list; under view.mutex.
        pub fn sessionList(s: *App) ?*Sessions {
            const o = if (s.overlay) |*o| o else return null;
            return if (o.* == .sessions) &o.sessions else null;
        }

        /// The sessions root, which holds one directory per project.
        fn sessionsRoot(s: *App) !Io.Dir {
            return s.engine.sessionDir().openDir(s.io, "../..", .{ .iterate = true });
        }

        /// This directory's sessions, or every project's, or null once a note says
        /// they cannot be read.
        fn readSessions(s: *App, all: bool) !?Sessions {
            const unreadable = i18n.of(s.view.lang).sessions.unreadable;
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const project = s.engine.sessionDir().realPathFileAlloc(s.io, "..", ar.allocator()) catch {
                try s.note(unreadable);
                return null;
            };
            const root = sessionsRoot(s) catch {
                try s.note(unreadable);
                return null;
            };
            defer root.close(s.io);
            const now = Io.Clock.real.now(s.io).toMilliseconds();
            return Sessions.load(s.a, s.io, root, .{
                .lang = s.view.lang,
                .current = s.engine.opts.session_id,
                .now_ms = now,
                .here = Io.Dir.path.basename(project),
                .home = s.view.home_dir,
                .all = all,
            }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try s.note(unreadable);
                    return null;
                },
            };
        }

        /// What /resume asked for, outside the view lock.
        pub fn sessionAction(s: *App, act: Sessions.Action) !void {
            switch (act) {
                .none, .close => {},
                .open => |p| try choose(s, p),
                .rename => |r| try renameSession(s, r.pick, r.name),
                .scope => |f| try reload(s, f.range != .directory, .{ .scope = f }),
                .preview => |p| try startPreview(s, p),
            }
        }

        /// Read and lay out a private preview off-thread. Copy the pick before unlocking.
        fn startPreview(s: *App, p: Sessions.Pick) !void {
            s.previews.cancel(s.io);
            const width = s.terminal.screen.width;
            const tv = try previewView(s);
            errdefer {
                tv.deinit();
                s.a.destroy(tv);
            }
            const ar = try s.a.create(std.heap.ArenaAllocator);
            ar.* = .init(s.a);
            errdefer {
                ar.deinit();
                s.a.destroy(ar);
            }
            const pick = try p.copy(ar.allocator());
            s.previews.concurrent(s.io, loadPreview, .{ s, tv, ar, pick, width }) catch |err| {
                // The preview says why it is empty.
                var buf: [128]u8 = undefined;
                try showPreview(s, p, tv, width, &.{}, try std.fmt.bufPrint(&buf, "{s}: {t}", .{ i18n.of(s.view.lang).sessions.preview_failed, err }));
                ar.deinit();
                s.a.destroy(ar);
            };
        }

        fn loadPreview(s: *App, tv: *View, ar: *std.heap.ArenaAllocator, p: Sessions.Pick, width: u16) void {
            defer {
                ar.deinit();
                s.a.destroy(ar);
            }
            previewSession(s, tv, p, width) catch {};
            s.wake();
        }

        /// Own tv through replay up to the listed head; cancellation between records and cells.
        fn previewSession(s: *App, tv: *View, p: Sessions.Pick, width: u16) !void {
            errdefer {
                tv.deinit();
                s.a.destroy(tv);
            }
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const a = ar.allocator();
            var nodes: std.ArrayList(*const m.EventNode) = .empty;
            if (p.head) |head| if (readPreview(s, a, p, head)) |sv| {
                for (sv.lineage) |step| if (sv.batches[step.batch].verified) try nodes.append(a, step.node);
            } else |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {},
            };
            try projection.replay(tv, nodes.items);
            try history.prepare(tv, &tv.ui.transcript, width);
            try showPreview(s, p, tv, width, nodes.items, null);
        }

        pub fn readPreview(s: *App, a: A, p: Sessions.Pick, head: u64) !rt.inventory.Salvage {
            const root = try sessionsRoot(s);
            defer root.close(s.io);
            const project = try root.openDir(s.io, p.project, .{ .follow_symlinks = false });
            defer project.close(s.io);
            const dir = try project.openDir(s.io, p.id, .{ .follow_symlinks = false });
            defer dir.close(s.io);
            return rt.inventory.peekUpTo(a, s.io, dir, head);
        }

        /// Hand `tv`, read from `nodes`, to the list, which drops it unless `p` is
        /// still being previewed; `why` replaces its facts when it could not be read.
        fn showPreview(s: *App, p: Sessions.Pick, tv: *View, width: u16, nodes: []const *const m.EventNode, why: ?[]const u8) !void {
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const list = sessionList(s);
            const e = (if (list) |l| l.index.chosen() else null) orelse {
                tv.deinit();
                s.a.destroy(tv);
                return;
            };
            try list.?.showTranscript(p.project, p.id, tv, width, why orelse try list.?.previewFacts(ar.allocator(), e, nodes));
        }

        /// A preview laid out for another width is read again at this one, on the worker.
        pub fn refreshPreview(s: *App) !void {
            var kept = std.heap.ArenaAllocator.init(s.a);
            defer kept.deinit();
            const p = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                const list = sessionList(s) orelse return;
                break :blk try (list.restale() orelse return).copy(kept.allocator());
            };
            try startPreview(s, p);
        }

        /// Preview links must outlive the picker. Name images without reading them.
        pub fn previewView(s: *App) !*View {
            const tv = try s.a.create(View);
            tv.* = .{ .a = s.a, .io = s.io, .lang = s.view.lang, .host = s.view.host, .model = "", .effort = "", .home_dir = s.view.home_dir, .read_images = false, .ui = .{
                .active = s.view.ui.active,
                .borrowed_links = &s.view.ui.link_pool,
            } };
            return tv;
        }

        const Refresh = union(enum) {
            scope: Index.Filter,
            refused: struct { pick: Sessions.Pick, why: Index.State },
        };

        /// Read outside the lock; preserve the filter and chosen identity on replacement.
        fn reload(s: *App, every: bool, change: Refresh) !void {
            var fresh = (try readSessions(s, every)) orelse return;
            defer fresh.deinit();
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const old = sessionList(s) orelse return;
            fresh.index.filter = if (change == .scope) change.scope else old.index.filter;
            try fresh.index.keep(fresh.arena.allocator(), &old.index);
            try fresh.search(old.query.text());
            if (change == .refused) {
                const p = change.refused.pick;
                const why = change.refused.why;
                // If the session vanished, leave its disabled row in place.
                if (fresh.refuse(p.project, p.id, why)) {
                    std.mem.swap(Sessions, old, &fresh);
                } else _ = old.refuse(p.project, p.id, why);
                var buf: [160]u8 = undefined;
                try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s}{s}", .{ old.words.cannot, why.refusal(old.words) }));
            } else {
                if (old.index.chosen()) |e| _ = fresh.index.select(e.project, e.id);
                std.mem.swap(Sessions, old, &fresh);
            }
        }

        /// Recheck the selected session, lock and project mapping before switching.
        /// On failure refresh the list and explain why the entry is disabled.
        pub fn choose(s: *App, p: Sessions.Pick) !void {
            const why = check: {
                const root = sessionsRoot(s) catch break :check Index.State.gone;
                defer root.close(s.io);
                const project = root.openDir(s.io, p.project, .{ .follow_symlinks = false }) catch break :check .gone;
                defer project.close(s.io);
                if (p.elsewhere) |dir| if (!Index.placed(s.a, s.io, dir, p.project)) break :check .moved;
                break :check Index.recheck(s.a, s.io, project, p.id) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.PermissionDenied, error.AccessDenied => break :check .denied,
                    else => break :check .damaged,
                };
            } orelse {
                // As in /tui: replacing the process would kill the running command
                // and lose the output of a user's command.
                const running = !try Worker.joinFinished(s) or s.worker != null;
                if (running or s.engine.unsent.results.items.len != 0) {
                    try s.view.mutex.lock(s.io);
                    defer s.view.mutex.unlock(s.io);
                    const words = i18n.of(s.view.lang);
                    return s.view.showFeedback(if (running) words.tui.turn else words.shell.unsent);
                }
                const id = try s.a.dupe(u8, p.id);
                errdefer s.a.free(id);
                const dir = if (p.elsewhere) |d| try s.a.dupe(u8, d) else null;
                errdefer if (dir) |d| s.a.free(d);
                const project = try s.a.dupe(u8, p.project);
                errdefer s.a.free(project);
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.reopen(.{ .id = id, .dir = dir, .project = project });
                return;
            };
            const every = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                break :blk (sessionList(s) orelse return).index.every;
            };
            try reload(s, every, .{ .refused = .{ .pick = p, .why = why } });
        }

        /// Ctrl+R in /resume: name `p` under its journal lock, so a session another
        /// Hanu holds is refused and marked in use.
        pub fn renameSession(s: *App, p: Sessions.Pick, name: []const u8) !void {
            const Outcome = union(enum) { done, held, failed: anyerror };
            const outcome: Outcome = blk: {
                const root = sessionsRoot(s) catch |err| break :blk .{ .failed = err };
                defer root.close(s.io);
                const project = root.openDir(s.io, p.project, .{ .follow_symlinks = false }) catch |err| break :blk .{ .failed = err };
                defer project.close(s.io);
                rt.inventory.renameIdle(s.io, project, p.id, name) catch |err| break :blk switch (err) {
                    error.SessionRunning => .held,
                    else => .{ .failed = err },
                };
                break :blk .done;
            };
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const list = sessionList(s) orelse return;
            var buf: [160]u8 = undefined;
            const short = p.id[0..@min(p.id.len, 8)];
            switch (outcome) {
                .done => {
                    try list.renamed(p.id, p.project, name);
                    try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s} {s}: {s}", .{ list.words.renamed, short, name }));
                },
                .held => {
                    _ = list.refuse(p.project, p.id, .busy);
                    try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s}: {s}", .{ short, list.words.rename_busy }));
                },
                .failed => |err| try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s} {s}: {t}", .{ list.words.rename_failed, short, err })),
            }
        }
    };
}
