//! Slash completion and submission, including the handoff to a human turn.

const std = @import("std");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const overlays = @import("panel/overlays.zig");
const Settings = @import("panel/settings.zig");
const Config = @import("panel/config.zig");
const Editor = @import("editor.zig").Editor;
const slash = @import("slash.zig");
const image_input = @import("image_input.zig");
const kit = @import("ui.zig");
const A = std.mem.Allocator;
const task_view = @import("tasks_view.zig");
const history = @import("transcript.zig");

pub fn Commands(comptime App: type) type {
    return struct {
        const Worker = @import("worker.zig").Worker(App);
        const PanelIO = @import("panel_io.zig").PanelIO(App);

        /// Both /pager and Progress resolve the complete ID under the view lock.
        /// Move Progress only after opening succeeds, so a refusal loses nothing.
        pub fn openTask(s: *App, task: m.task.Id, from_progress: bool) !bool {
            const view = &s.view;
            var path: [128]u8 = undefined;
            const archive: ?[]const u8, const facts: m.task.Progress, const live: ?m.task.Id, const slot: ?u32 = if (task_view.settled(view, task)) |b|
                .{ b.archive, b.bg.?, null, null }
            else blk: {
                const row = if (task_view.findTask(view, task)) |r| (if (r.state == .unknown) null else r) else null;
                const progress = if (row) |r| (if (r.archive_pending) null else r.progress) else null;
                if (progress) |p| break :blk .{ try Worker.livePath(&path, task, p), p, task, row.?.slot };
                try view.showFeedback(if (row == null) view.words().no_task else view.words().no_archive_yet);
                return false;
            };
            var next = overlays.backgroundPager(s.a, s.engine, view.lang, archive, facts, live) catch |err| {
                try view.showError(err);
                return false;
            };
            if (from_progress) {
                next.pager.previous = s.visibleProgress().?.*;
                if (view.progressPane()) view.closePane();
            }
            s.closeOverlay();
            if (slot) |at| view.task_cursor = at;
            s.overlay = next;
            return true;
        }

        // Caller holds view.mutex across selection, archive lookup and modal replacement.
        pub fn openLog(s: *App, mode: enum { smart, logs, pager }) !bool {
            const count = s.view.calls.items.len;
            const call = if (s.overlay) |*o| o.call(&s.view) else null;
            const origin = if (call) |c| c.back else null;
            const vp = if (s.overlay != null and s.overlay.? == .transcript) &s.view.ui.transcript else &s.view.ui.chat;
            const selected = if (call) |c| (if (c.raw < count or s.overlay.? == .logs) c.raw else 0) else history.visibleCall(&s.view, vp) orelse count -| 1;
            if (count == 0 and origin == null) {
                s.closeOverlay();
                try s.view.note(s.view.words().no_call);
                return false;
            }
            if (mode == .logs or (mode == .smart and count > 1)) {
                s.closeOverlay();
                s.overlay = .{ .logs = .init(@min(selected, count -| 1), origin) };
                return true;
            }
            const b = s.view.callAt(selected);
            var next = overlays.pager(s.a, s.engine, s.view.lang, b.archive, &b.doc) catch |err| {
                try s.view.showError(err);
                return false;
            };
            s.closeOverlay();
            next.pager.source.call = .{ .raw = selected, .back = origin };
            s.overlay = next;
            return true;
        }

        /// Keys the open `/` popup takes before the editor. Enter falls through to
        /// submit once the draft names a command that needs no argument.
        pub fn slashKey(s: *App, k: v.Key) !bool {
            const p = &s.view.ui.slash;
            const draft = s.editor.bytes.items;
            if (!p.active(draft, s.editor.search != null)) return false;
            if (k.matches(v.Key.up, .{}) or k.matches(v.Key.down, .{})) {
                p.move(draft, k.matches(v.Key.down, .{}));
                return true;
            }
            if (k.matches(v.Key.escape, .{}) or k.matches('c', .{ .ctrl = true })) {
                p.dismiss(draft);
                return true;
            }
            const tab = k.matches(v.Key.tab, .{});
            if (!tab and !k.matches(v.Key.enter, .{})) return false;
            const c = p.selection(draft) orelse return false;
            if (!tab and slash.find(draft) != null) return false;
            const loose = p.found(draft).loose;
            var buf: [64]u8 = undefined;
            try s.editor.set(s.a, slash.completion(c, draft, &buf));
            return tab or loose or c.args == .required;
        }

        /// Enter on a `/word` that names no command or file sends nothing: the
        /// draft stays and the hint names the likely command.
        pub fn mistyped(s: *App, text: []const u8) !bool {
            const word = text[0 .. std.mem.findAny(u8, text, &std.ascii.whitespace) orelse text.len];
            const name = std.mem.cutPrefix(u8, word, "/") orelse return false;
            if (name.len == 0 or slash.find(word) != null) return false;
            for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
            // `/tmp is full` is a message about a path.
            if (std.Io.Dir.cwd().access(s.io, word, .{})) |_| return false else |_| {}
            var arena = std.heap.ArenaAllocator.init(s.a);
            defer arena.deinit();
            const a = arena.allocator();
            const words = &i18n.of(s.view.lang).chat.mistyped;
            const tail = for (s.skills) |skill| {
                if (std.mem.eql(u8, std.mem.sliceTo(skill, ' '), name)) break try a.print("{s}/skill {s}", .{ words[1], name });
            } else if (s.view.ui.slash.similar(name)) |c| try a.print("{s}{s}", .{ words[1], c.name }) else " · /help";
            // Cut the typed word, never the suggestion: 49 columns fit beside an error in 60.
            const room = @max(2, 49 -| theme.width(words[0]) -| theme.width(tail));
            const cut = word.len > room;
            try s.note(try a.print("{s}{s}{s}{s}", .{ words[0], word[0..if (cut) room - 1 else word.len], if (cut) kit.glyph.ellipsis else "", tail }));
            return true;
        }

        pub fn complete(s: *App) !void {
            if (!s.editor.tabCompletes()) return;
            var arena = std.heap.ArenaAllocator.init(s.a);
            defer arena.deinit();
            // Argument completion reads the command's own name.
            const typed = s.editor.bytes.items;
            const prefix = if (std.mem.findScalar(u8, typed, ' ') == null) typed else try slash.canonical(arena.allocator(), typed);
            var out: [64]u8 = undefined;
            if (std.mem.findScalar(u8, prefix, ' ')) |space| {
                const rest = prefix[space + 1 ..];
                if (slash.find(prefix[0..space])) |c| for (c.subs) |sub| if (std.mem.startsWith(u8, sub, rest) and sub.len > rest.len) {
                    return s.editor.set(s.a, try std.fmt.bufPrint(&out, "{s} {s}", .{ c.name, sub }));
                };
            } else {
                const f = s.view.ui.slash.found(prefix);
                if (!f.loose) for (0..f.len) |i| {
                    const text = slash.completion(f.at(i), prefix, &out);
                    if (!std.mem.eql(u8, text, prefix)) return s.editor.set(s.a, text);
                };
            }
            if (std.mem.cutPrefix(u8, prefix, "/theme ")) |partial| {
                const names = theme.listNames(s.io, s.config_dir) catch return s.note(s.view.words().list_themes);
                for (names.items[0..names.len]) |*name| {
                    if (name.len <= partial.len or !std.mem.startsWith(u8, name.text(), partial)) continue;
                    var buf: [64]u8 = undefined;
                    return s.editor.set(s.a, try std.fmt.bufPrint(&buf, "/theme {s}", .{name.text()}));
                }
            }
            if (std.mem.cutPrefix(u8, prefix, "/skill ")) |name| {
                if (s.skills.len == 0) return s.notify(.no_skills);
                for (s.skills) |line| {
                    const skill = std.mem.sliceTo(line, ' ');
                    if (std.mem.startsWith(u8, skill, name)) {
                        const text = try s.a.print("/skill {s}", .{skill});
                        defer s.a.free(text);
                        try s.editor.set(s.a, text);
                        return;
                    }
                }
            }
            try s.note(s.view.words().completion);
        }

        pub fn skillPrompt(a: A, skills: []const []const u8, line: []const u8) !?[]const u8 {
            const name = localArg(line, "/skill") orelse return null;
            for (skills) |skill| if (std.mem.eql(u8, std.mem.sliceTo(skill, ' '), name)) return try a.print("Use skill {s}", .{skill});
            return null;
        }

        /// `/compact [FOCUS]` is an ordinary user turn at the end of the history. The
        /// model edits its own context; the host never summarizes or rewrites it.
        fn compactPrompt(a: A, line: []const u8) !?[]const u8 {
            const focus = localArg(line, "/compact") orelse return null;
            const ask = "Compact your context now: rewrite $HANU_CONTEXT_FILE as a shorter history that keeps what you still need.";
            return if (focus.len == 0) ask else try a.print("{s} Keep what matters for: {s}", .{ ask, focus });
        }

        fn localArg(line: []const u8, name: []const u8) ?[]const u8 {
            const rest = std.mem.cutPrefix(u8, line, name) orelse return null;
            if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
            return std.mem.trim(u8, rest, " \t\r\n");
        }

        fn copyBash(s: *App) !void {
            const ui = &s.view;
            const b = (try ui.copyBash()) orelse return;
            const total = b.total;
            const arc = @import("panel/pager.zig").open(s.a, s.engine, ui.lang, b.archive.?, null) catch return ui.showFeedback(s.view.words().open_log);
            defer arc.close(s.a);
            var doc: @import("render_text.zig") = .{};
            defer doc.deinit(s.a);
            // Hold only an owned descriptor across the read, never a transcript pointer.
            ui.mutex.unlock(s.io);
            const result = arc.complete(s.a, total, &doc);
            ui.mutex.lockUncancelable(s.io);
            result catch |err| return ui.showFeedback(switch (err) {
                error.SizeMismatch => s.view.words().size_mismatch,
                error.ClipboardTooLarge => i18n.of(ui.lang).viewer.copy_limit,
                error.EndOfStream => s.view.words().short_read,
                else => s.view.words().read_log,
            });
            try ui.copyDoc(&doc, doc.text.items);
        }

        /// Run `!COMMAND`. A refusal keeps the draft.
        pub fn shell(s: *App, raw: []const u8) !void {
            const command = std.mem.trim(u8, raw[1..], &std.ascii.whitespace);
            if (command.len == 0) return;
            const words = &i18n.of(s.view.lang).shell;
            if (raw.len > Editor.limit) return s.note(s.view.words().too_long);
            if (!try Worker.joinFinished(s) or s.worker != null) return s.note(words.busy);
            s.engine.checkShell() catch |err| return if (err == error.UnsentFull) s.note(words.unsent) else Worker.refusal(s, err);
            try Worker.startTurn(s, null, command, &.{});
            try s.editor.remember(s.a, raw);
            s.editor.clear(s.a);
        }

        /// Send a draft with images. A refusal keeps the draft.
        pub fn illustrated(s: *App, text: []const u8) !void {
            const words = &i18n.of(s.view.lang).images;
            if (!try Worker.joinFinished(s) or s.worker != null or s.engine.steered != 0 or s.engine.mail().tail != 0) return s.note(words.busy);
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const files = try s.editor.images(ar.allocator());
            var room = s.engine.imageRoom(ar.allocator()) catch |err| return if (err == error.TooManyImageBytes) s.note(words.session) else Worker.refusal(s, err);
            for (files) |bytes| room = std.math.sub(usize, room, bytes.len) catch return s.note(words.session);
            try Worker.startTurn(s, .human, text, files);
            if (s.engine.opts.link.key.len == 0) return; // the turn says why it sends nothing
            try s.editor.remember(s.a, try image_input.withoutLabels(ar.allocator(), text, files.len));
            s.editor.clear(s.a);
        }

        /// Send `raw`, even if it reads like a command.
        pub fn message(s: *App, raw: []const u8) !void {
            return send(s, raw, "");
        }

        pub fn submit(s: *App, raw: []const u8) !void {
            return send(s, raw, std.mem.trim(u8, raw, &std.ascii.whitespace));
        }

        /// `line` is the command to look for in `raw`; empty for none.
        fn send(s: *App, raw: []const u8, line: []const u8) !void {
            if (m.isBlank(raw)) return;
            for ([_][]const u8{ "/model", "/effort" }) |verb| {
                if (localArg(line, verb)) |arg| {
                    const mode: @import("panel/model.zig").Mode = if (std.mem.eql(u8, verb, "/model")) .model else .effort;
                    if (arg.len != 0 and mode == .effort) {
                        s.editor.clear(s.a);
                        return s.note(i18n.of(s.view.lang).picker.args);
                    }
                    if (try PanelIO.openModel(s, mode, if (arg.len == 0) null else arg)) s.editor.clear(s.a);
                    return;
                }
            }
            const tab: ?Settings.Tab = if (std.mem.eql(u8, line, "/status"))
                .status
            else if (std.mem.eql(u8, line, "/config"))
                .config
            else if (std.mem.eql(u8, line, "/usage") or std.mem.eql(u8, line, "/cost"))
                .usage
            else
                null;
            if (tab) |entry| {
                try PanelIO.openSettings(s, entry);
                return s.editor.clear(s.a);
            }
            if (localArg(line, "/tui")) |arg| return switchMode(s, arg);
            if (localArg(line, "/copy")) |arg| {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (std.mem.eql(u8, arg, "bash")) try copyBash(s) else s.view.copyCommand(arg) catch |err| switch (err) {
                    error.InvalidCopyArgument => return s.view.notify(.copy_usage),
                    else => return err,
                };
            } else if (localArg(line, "/theme")) |arg| {
                // Only the TTY owner switches themes. Do file I/O outside the view lock,
                // including for the current name so that resubmitting reloads it.
                const names = if (arg.len == 0) theme.listNames(s.io, s.config_dir) catch return s.note(s.view.words().list_themes) else null;
                const name = if (names) |*list| list.next(s.view.ui.active.name.text()) else arg;
                // Its palette needs the background first; the loop asks and installs it.
                if (s.background == null and std.mem.eql(u8, name, "auto")) s.follow = true else try s.chooseTheme(theme.load(s.a, s.io, s.config_dir, name, s.background) catch |err| switch (err) {
                    error.InvalidTheme => return s.note(s.view.words().bad_theme),
                    else => return err,
                });
            } else if (std.mem.eql(u8, line, "/exit")) {
                s.quitting = true; // as a second Ctrl+C on an empty draft
            } else if (std.mem.eql(u8, line, "/resume")) {
                try PanelIO.openSessions(s);
            } else if (localArg(line, "/rename")) |arg| {
                try rename(s, arg);
            } else if (std.mem.eql(u8, line, "/help")) {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.closeOverlay();
                s.overlay = .{ .help = .{} };
            } else if (localArg(line, "/open")) |path| {
                try PanelIO.openFile(s, path, null, s.opened.load(.monotonic));
            } else if (localArg(line, "/fb") orelse localArg(line, "/feedback")) |arg| {
                if (!try feedback(s, arg)) return;
            } else if (localArg(line, "/export")) |path| {
                try exportChat(s, path);
            } else if (localArg(line, "/image")) |path| {
                if (path.len == 0 or std.mem.findScalar(u8, path, '\n') != null) return s.notify(.image_usage);
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                try s.view.previewImage(path);
            } else if (localArg(line, "/pager")) |id| {
                {
                    try s.view.mutex.lock(s.io);
                    defer s.view.mutex.unlock(s.io);
                    if (id.len == 0) {
                        if (!try openLog(s, .pager)) return;
                    } else {
                        const task = m.task.Id.parse(id) catch return s.view.notify(.pager_usage);
                        if (!try openTask(s, task, false)) return;
                    }
                }
                try Worker.askWindow(s, .ask);
            } else if (std.mem.eql(u8, line, "/logs")) {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (!try openLog(s, .logs)) return;
            } else {
                var cmd: ?rt.Command = if (std.mem.eql(u8, line, "/rewind"))
                    .{ .inspect = .tree }
                else if (std.mem.eql(u8, line, "/context"))
                    .{ .inspect = .context }
                else
                    rt.control(line) catch return s.notify(if (localArg(line, "/branch") != null) .branch_usage else .invalid);
                var temp = std.heap.ArenaAllocator.init(s.a);
                defer temp.deinit();
                if (cmd == null) {
                    // A command without arguments never becomes a message.
                    if (std.mem.findAny(u8, line, &std.ascii.whitespace)) |end| if (slash.find(line[0..end])) |c| if (c.args == .none) return s.note(s.view.words().invalid);
                    const msg = if (localArg(line, "/skill") != null)
                        (try skillPrompt(temp.allocator(), s.skills, line)) orelse return s.notify(if (s.skills.len == 0) .no_skills else .skill_hint)
                    else
                        (try compactPrompt(temp.allocator(), line)) orelse raw;
                    if (msg.len > Editor.limit or raw.len > Editor.limit) return s.note(s.view.words().too_long);
                    if (s.worker != null or s.engine.steered != 0 or s.engine.mail().tail != 0) {
                        cmd = .{ .enqueue = .{ .text = msg, .raw = if (msg.ptr == raw.ptr) null else raw } };
                    } else try Worker.startTurn(s, .human, msg, &.{});
                }
                if (cmd) |c| {
                    const accepted = Worker.ctl(s, c) catch |err| switch (err) {
                        error.QueueFull => return s.note(s.view.words().queue_full),
                        error.SteeringFull => return s.note(s.view.words().steering_full),
                        error.MessageTooLong => return s.note(s.view.words().too_long),
                        else => return err,
                    };
                    if (!accepted) {
                        if (c == .enqueue) return;
                        return s.editor.clear(s.a);
                    }
                }
            }
            try s.editor.remember(s.a, raw);
            s.editor.clear(s.a);
        }

        /// Rewind to the turn chosen in the picker. When idle, the first message this
        /// drops goes to an empty composer, to be edited. Nothing is sent.
        pub fn rewind(s: *App, to: m.NodeId) !void {
            var text: []const u8 = "";
            _ = try Worker.joinFinished(s);
            if (s.worker == null and s.editor.bytes.items.len == 0 and s.editor.draft == null) {
                var walk = s.engine.published();
                while (try walk.next()) |node| {
                    if (node.id == to) break;
                    if (node.kind != .user_message or node.kind.user_message.shell != null) continue;
                    const msg = node.kind.user_message;
                    // Sent again, these would lose the image or run as a command.
                    const unfit = msg.images.len != 0 or std.mem.startsWith(u8, msg.text, "/") or std.mem.startsWith(u8, msg.text, "!");
                    text = if (unfit) "" else msg.text;
                } else text = ""; // the turn is on another branch
            }
            if (!try Worker.ctl(s, .{ .rewind = to }) or text.len == 0) return;
            _ = try s.editor.replace(s.a, 0, 0, text); // a text over the limit changes nothing
        }

        /// `/fb [+|-|bug|model] [NOTE]` submits feedback non-blocking; bare `/fb` opens
        /// the target picker. Refusals keep the draft and cursor intact.
        fn feedback(s: *App, arg: []const u8) !bool {
            const words = &i18n.of(s.view.lang).feedback;
            if (arg.len == 0) return PanelIO.openFeedback(s);
            const sep = std.mem.findAny(u8, arg, &std.ascii.whitespace);
            const head = arg[0 .. sep orelse arg.len];
            const note_raw = if (sep) |i| std.mem.trim(u8, arg[i..], &std.ascii.whitespace) else "";
            const parsed: struct { rating: m.user_feedback.Rating, kind: m.user_feedback.Kind } =
                if (std.mem.eql(u8, head, "+"))
                    .{ .rating = .up, .kind = .unknown }
                else if (std.mem.eql(u8, head, "-"))
                    .{ .rating = .down, .kind = .unknown }
                else if (std.mem.eql(u8, head, "bug"))
                    .{ .rating = .down, .kind = .hanu_bug }
                else if (std.mem.eql(u8, head, "model"))
                    .{ .rating = .down, .kind = .model }
                else {
                    try s.note(words.usage);
                    return false;
                };
            const note: ?[]const u8 = if (note_raw.len == 0) null else note_raw;
            if (note) |text| m.user_feedback.validateNote(text) catch |err| {
                try s.note(if (err == error.NoteTooLarge) words.note_too_long else words.note_invalid);
                return false;
            };
            return switch (try Worker.submitFeedback(s, .{
                .source = .human,
                .rating = parsed.rating,
                .kind = parsed.kind,
                .note = note,
            })) {
                .accepted => true,
                .queue_full => blk: {
                    try s.note(words.queue_full);
                    break :blk false;
                },
                .refused => false,
            };
        }

        /// Off the TTY: a long journal takes time to read, and a turn can go on.
        fn exportChat(s: *App, path: []const u8) !void {
            var ar = std.heap.ArenaAllocator.init(s.a);
            const a = ar.allocator();
            {
                errdefer ar.deinit();
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                const cwd = try a.dupe(u8, s.view.cwd.items);
                const target = if (path.len == 0) null else if (std.mem.cutPrefix(u8, path, "~/")) |rest|
                    try std.Io.Dir.path.join(a, &.{ s.view.home_dir, rest })
                else if (std.Io.Dir.path.isAbsolute(path)) try a.dupe(u8, path) else try std.Io.Dir.path.join(a, &.{ cwd, path });
                s.view.ui.chat.end();
                if (s.exports.concurrent(s.io, writeChat, .{ s, ar.state, cwd, target })) |_| return else |_| {}
                try s.view.note(s.view.words().export_failed);
            }
            ar.deinit();
        }

        fn writeChat(s: *App, state: std.heap.ArenaAllocator.State, cwd: []const u8, target: ?[]const u8) void {
            var ar = state.promote(s.a);
            defer ar.deinit();
            const done = saveChat(s, ar.allocator(), cwd, target);
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            defer s.wake();
            const words = s.view.words();
            if (done) |text| _ = s.view.block(.exported, text, false) catch {} else |err| s.view.note(switch (err) {
                error.PathAlreadyExists => words.export_exists,
                error.FileNotFound, error.NotDir => words.export_folder,
                error.UnreadableSession => words.export_read,
                else => words.export_failed,
            }) catch {};
        }

        /// The line for the chat. A click looks for its path in the launch directory.
        fn saveChat(s: *App, a: A, cwd: []const u8, target: ?[]const u8) ![]const u8 {
            const seconds = @divFloor(std.Io.Clock.real.now(s.io).toMilliseconds(), 1000);
            const time: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @import("turn_status.zig").localTime(s.view.zone, seconds))) };
            const day = time.getEpochDay().calculateYearDay();
            const month = day.calculateMonthDay();
            const clock = time.getDaySeconds();
            const dir = s.engine.sessionDir();
            const full = try rt.inventory.saveConversation(a, s.io, dir, .{
                .id = s.engine.opts.session_id,
                .name = rt.inventory.readName(a, s.io, dir) catch null,
                .path = target,
                .cwd = cwd,
                .stamp = try a.print("{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}", .{ day.year, month.month.numeric(), month.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour() }),
            });
            const shown = if (under(full, s.launch_dir)) |rest| try a.print("./{s}", .{rest}) else if (under(full, s.view.home_dir)) |rest| try a.print("~/{s}", .{rest}) else full;
            return a.print("{s} {s}", .{ s.view.words().exported, try @import("turn_files.zig").escapePath(a, shown) });
        }

        fn under(path: []const u8, dir: []const u8) ?[]const u8 {
            const rest = std.mem.cutPrefix(u8, path, dir) orelse return null;
            return if (dir.len == 0) null else std.mem.cutPrefix(u8, rest, "/");
        }

        const Mode = enum { default, fullscreen };

        /// What /model or /effort chose. The reopened session reads it as typed options.
        pub fn choice(s: *App) !?[]const u8 {
            if (!s.chosen.effort) return null;
            const live = s.engine.selection();
            return try std.json.Stringify.valueAlloc(s.a, .{
                .model = if (s.chosen.model) live.model else null,
                .effort = @tagName(live.effort),
            }, .{});
        }

        /// /tui MODE saves the user setting and reopens this session in that mode;
        /// alone it shows the mode. A refusal keeps the file, the screen and the draft.
        fn switchMode(s: *App, arg: []const u8) !void {
            const words = i18n.of(s.view.lang);
            if (arg.len == 0) return showMode(s);
            const mode = std.meta.stringToEnum(Mode, arg) orelse return s.note(words.tui.usage);
            const switching = (mode == .fullscreen) != s.view.ui.fullscreen;
            if (switching) if (try s.unsettled()) |why| return s.note(why);
            const service = s.config orelse return s.note(words.config.failed);
            var ar = std.heap.ArenaAllocator.init(Config.Hidden.wiping(&s.a));
            defer ar.deinit();
            const a = ar.allocator();
            const now = service.apply(service.ctx, a, .{}) catch return s.note(words.config.failed);
            const row = for (now.rows) |r| {
                if (r.is("tui")) break r;
            } else unreachable;
            if (row.env != null) return s.note(words.tui.env);
            // Allocate before the save: nothing may fail between it and the restart.
            var next = if (switching) try s.same() else null;
            defer if (next) |n| n.free(s.a);
            if (next) |*n| n.choice = try choice(s);
            if (!std.mem.eql(u8, row.value, arg)) {
                const saved = service.apply(service.ctx, a, .{
                    .action = .save,
                    .version = now.version,
                    .changes = &.{.{ .key = "tui", .text = arg, .original = row.original }},
                }) catch |err| return s.note(if (err == error.FileChanged) words.tui.stale else words.config.failed);
                s.display = saved.display;
                if (saved.dir_sync_failed) std.log.warn("display mode saved, but the directory sync failed", .{});
            } else s.display = now.display;
            const same = next orelse return showMode(s);
            next = null;
            s.editor.clear(s.a);
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            s.reopen(same);
        }

        /// The active mode, and the saved one when the next start changes it.
        fn showMode(s: *App) !void {
            const words = i18n.of(s.view.lang);
            const w = &words.tui;
            const active: Mode = if (s.view.ui.fullscreen) .fullscreen else .default;
            const set = std.meta.stringToEnum(Mode, s.display.requested).?;
            const by = if (std.mem.eql(u8, s.display.source, "env")) "HANU_TUI" else if (std.mem.eql(u8, s.display.source, "user")) "config.json" else words.config.sources.default;
            var buf: [128]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            try out.print("{s}{s}", .{ w.active, modeName(w, active) });
            if (set != active) try out.print("{s}{s}{s}{s}{s}{s}", .{ kit.glyph.sep, w.set[0], modeName(w, set), w.set[1], by, w.set[2] });
            try s.note(out.buffered());
            s.editor.clear(s.a);
        }

        fn modeName(w: *const i18n.Strings.Tui, mode: Mode) []const u8 {
            return switch (mode) {
                inline else => |tag| @field(w.modes, @tagName(tag)),
            };
        }

        /// /rename NAME names this session as `hanu -n` does; alone it shows the name.
        fn rename(s: *App, arg: []const u8) !void {
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const a = ar.allocator();
            const dir = s.engine.sessionDir();
            if (arg.len == 0) {
                const name = rt.inventory.readName(a, s.io, dir) catch return s.note(s.view.words().read_name);
                return if (name) |n| s.note(try a.print("{s}{s}", .{ s.view.words().name, n })) else s.notify(.no_name);
            }
            if (!rt.inventory.validName(arg)) return s.note(s.view.words().invalid_name);
            rt.inventory.writeName(s.io, dir, arg) catch |err| return s.note(try a.print("{s}{t}", .{ s.view.words().rename_failed, err }));
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try s.view.session_name.replaceRange(s.a, 0, s.view.session_name.items.len, arg);
            try s.view.note(try a.print("{s}{s}", .{ s.view.words().renamed, arg }));
        }
    };
}
