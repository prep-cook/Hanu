//! Slash completion and submission, including the handoff to a human turn.

const std = @import("std");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const overlays = @import("panel/overlays.zig");
const Settings = @import("panel/settings.zig");
const Editor = @import("editor.zig").Editor;
const slash = @import("slash.zig");
const A = std.mem.Allocator;
const task_view = @import("tasks_view.zig");
const history = @import("transcript.zig");

pub fn Commands(comptime App: type) type {
    return struct {
        const Worker = @import("worker.zig").Worker(App);
        const PanelIO = @import("panel_io.zig").PanelIO(App);

        // Caller holds view.mutex across selection, archive lookup and modal replacement.
        pub fn openLog(s: *App, mode: enum { smart, logs, pager }) !bool {
            const count = s.view.calls.items.len;
            const call = if (s.overlay) |*o| o.call(&s.view) else null;
            const origin = if (call) |c| c.back else null;
            const vp = if (s.overlay != null and s.overlay.? == .transcript) &s.view.ui.transcript else &s.view.ui.chat;
            const selected = if (call) |c| (if (c.raw < count or s.overlay.? == .logs) c.raw else 0) else history.visibleCall(&s.view, vp) orelse count -| 1;
            if (count == 0 and origin == null) {
                s.closeOverlay();
                try s.view.note("No Bash card in this history");
                return false;
            }
            if (mode == .logs or (mode == .smart and count > 1)) {
                s.closeOverlay();
                s.overlay = .{ .logs = .init(@min(selected, count -| 1), origin) };
                return true;
            }
            const b = s.view.callAt(selected);
            var next = overlays.pager(s.a, s.engine, s.view.lang, b.archive, &b.doc) catch |err| {
                try s.view.showFeedback(@errorName(err));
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
            var buf: [64]u8 = undefined;
            try s.editor.set(s.a, slash.completion(c, draft, &buf));
            return tab or c.args == .required;
        }

        pub fn complete(s: *App) !void {
            const prefix = s.editor.bytes.items;
            if (!std.mem.startsWith(u8, prefix, "/")) return;
            var out: [64]u8 = undefined;
            if (std.mem.findScalar(u8, prefix, ' ')) |space| {
                const rest = prefix[space + 1 ..];
                if (slash.find(prefix[0..space])) |c| for (c.subs) |sub| if (std.mem.startsWith(u8, sub, rest) and sub.len > rest.len) {
                    return s.editor.set(s.a, try std.fmt.bufPrint(&out, "{s} {s}", .{ c.name, sub }));
                };
            } else for (&slash.registry) |*c| if (std.mem.startsWith(u8, c.name, prefix)) {
                const text = slash.completion(c, prefix, &out);
                if (text.len > prefix.len) return s.editor.set(s.a, text);
            };
            if (std.mem.cutPrefix(u8, prefix, "/theme ")) |partial| {
                const names = theme.listNames(s.io, s.config_dir) catch return s.note("Cannot list themes");
                for (names.items[0..names.len]) |*name| {
                    if (name.len <= partial.len or !std.mem.startsWith(u8, name.text(), partial)) continue;
                    var buf: [64]u8 = undefined;
                    return s.editor.set(s.a, try std.fmt.bufPrint(&buf, "/theme {s}", .{name.text()}));
                }
            }
            if (std.mem.cutPrefix(u8, prefix, "/skill ")) |name| {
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
            try s.note("no completion");
        }

        pub fn skillPrompt(a: A, skills: []const []const u8, line: []const u8) !?[]const u8 {
            const arg = std.mem.cutPrefix(u8, line, "/skill ") orelse return null;
            const name = std.mem.trim(u8, arg, " ");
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
            const arc = @import("panel/pager.zig").open(s.a, s.engine, ui.lang, b.archive.?, null) catch return ui.showFeedback("Cannot open Bash log");
            defer arc.close(s.a);
            var doc: @import("render_text.zig") = .{};
            defer doc.deinit(s.a);
            // Hold only an owned descriptor across the read, never a transcript pointer.
            ui.mutex.unlock(s.io);
            const result = arc.complete(s.a, total, &doc);
            ui.mutex.lockUncancelable(s.io);
            result catch |err| return ui.showFeedback(switch (err) {
                error.SizeMismatch => "Cannot copy: Bash log size mismatch",
                error.ClipboardTooLarge => i18n.of(ui.lang).viewer.copy_limit,
                error.EndOfStream => "Cannot copy: short read of Bash log",
                else => "Cannot read Bash log",
            });
            try ui.copyDoc(&doc, doc.text.items);
        }

        pub fn submit(s: *App, raw: []const u8) !void {
            if (m.isBlank(raw)) return;
            const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
            for ([_][]const u8{ "/model", "/effort" }) |verb| {
                if (localArg(line, verb)) |arg| {
                    defer s.editor.clear(s.a);
                    if (arg.len != 0) return s.note(@import("i18n.zig").of(s.view.lang).picker.args);
                    return PanelIO.openModel(s, if (std.mem.eql(u8, verb, "/model")) .model else .effort);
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
            if (std.mem.eql(u8, line, "/tui")) {
                const words = &@import("i18n.zig").of(s.view.lang).config;
                const fallback = std.mem.eql(u8, s.display.requested, "fullscreen");
                var buf: [256]u8 = undefined;
                try s.note(try std.fmt.bufPrint(&buf, "{s}: {s} ({s}) · {s}{s}{s}", .{
                    words.requested,                                   s.display.requested,                  s.display.source, words.active,
                    if (fallback) @import("ui.zig").glyph.sep else "", if (fallback) words.fallback else "",
                }));
                return s.editor.clear(s.a);
            }
            if (localArg(line, "/copy")) |arg| {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (std.mem.eql(u8, arg, "bash")) try copyBash(s) else s.view.copyCommand(arg) catch |err| switch (err) {
                    error.InvalidCopyArgument => return s.view.showFeedback("Usage: /copy [code|bash]"),
                    else => return err,
                };
            } else if (localArg(line, "/theme")) |arg| {
                // Only the TTY owner switches themes. Do file I/O outside the view lock,
                // including for the current name so that resubmitting reloads it.
                const names = if (arg.len == 0) theme.listNames(s.io, s.config_dir) catch return s.note("Cannot list themes") else null;
                const name = if (names) |*list| list.next(s.view.ui.active.name.text()) else arg;
                const active = theme.load(s.a, s.io, s.config_dir, name) catch |err| switch (err) {
                    error.InvalidTheme => return s.note("Invalid theme; check name or JSON"),
                    else => return err,
                };
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.view.ui.active = active;
                var buf: [64]u8 = undefined;
                try s.view.note(try std.fmt.bufPrint(&buf, "theme: {s}", .{name}));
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
            } else if (std.mem.eql(u8, line, "/image") or std.mem.startsWith(u8, line, "/image ")) {
                const path = std.mem.trim(u8, line[6..], " ");
                if (path.len == 0 or std.mem.findScalar(u8, path, '\n') != null) return s.note("Usage: /image PATH (local file)");
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                try s.view.previewImage(path);
            } else if (localArg(line, "/pager")) |id| {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (id.len == 0) {
                    if (!try openLog(s, .pager)) return;
                } else {
                    const task = m.task.Id.parse(id) catch return s.view.note("Usage: /pager bg-EPOCH-CALL-OP");
                    // A settled result reads only its verified file; a live task its
                    // own archive by full ID, never the slot's next occupant.
                    var path: [128]u8 = undefined;
                    const next = if (task_view.settled(&s.view, task)) |b|
                        overlays.backgroundPager(s.a, s.engine, s.view.lang, b.archive, b.bg.?, null) catch |err| return s.view.note(@errorName(err))
                    else if (task_view.findTask(&s.view, task)) |row| blk: {
                        const facts = row.progress orelse return s.view.note("No archive yet: the task has not started");
                        break :blk overlays.backgroundPager(s.a, s.engine, s.view.lang, try Worker.livePath(&path, task, facts), facts, task) catch |err| return s.view.note(@errorName(err));
                    } else return s.view.note("No background task or result for that ID");
                    s.closeOverlay();
                    s.overlay = next;
                }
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
                    rt.control(line) catch return s.note("Invalid control; see /help");
                var temp = std.heap.ArenaAllocator.init(s.a);
                defer temp.deinit();
                if (cmd == null) {
                    const msg = if (std.mem.eql(u8, line, "/skill") or std.mem.startsWith(u8, line, "/skill "))
                        (try skillPrompt(temp.allocator(), s.skills, line)) orelse return s.note("Type /skill and press Tab to complete a skill name")
                    else
                        (try compactPrompt(temp.allocator(), line)) orelse raw;
                    if (msg.len > Editor.limit or raw.len > Editor.limit) return s.note("Message exceeds 64 KiB; not sent");
                    if (s.worker != null or s.engine.steered != 0 or s.engine.mail().tail != 0) {
                        cmd = .{ .enqueue = .{ .text = msg, .raw = if (msg.ptr == raw.ptr) null else raw } };
                    } else try Worker.startTurn(s, .human, msg);
                }
                if (cmd) |c| {
                    const accepted = Worker.ctl(s, c) catch |err| switch (err) {
                        error.QueueFull => return s.note("input queue full; not sent"),
                        error.SteeringFull => return s.note("Steering queue full (16); not sent"),
                        error.MessageTooLong => return s.note("Message exceeds 64 KiB; not sent"),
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

        /// /rename NAME names this session as `hanu -n` does; alone it shows the name.
        fn rename(s: *App, arg: []const u8) !void {
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const a = ar.allocator();
            const dir = s.engine.sessionDir();
            if (arg.len == 0) {
                const name = rt.inventory.readName(a, s.io, dir) catch return s.note("Cannot read the session name");
                return s.note(if (name) |n| try a.print("name: {s}", .{n}) else "No name · /rename NAME sets one");
            }
            if (!rt.inventory.validName(arg)) return s.note("Invalid name: use " ++ rt.inventory.name_rule);
            rt.inventory.writeName(s.io, dir, arg) catch |err| return s.note(try a.print("Cannot rename: {t}", .{err}));
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try s.view.session_name.replaceRange(s.a, 0, s.view.session_name.items.len, arg);
            try s.view.note(try a.print("renamed: {s}", .{arg}));
        }
    };
}
