const std = @import("std");
const builtin = @import("builtin");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const proto = @import("term_proto");
const media = @import("media.zig");
const theme = @import("theme.zig");
const View = @import("view.zig");
const overlays = @import("panel/overlays.zig");
const Region = @import("region.zig");
const Index = @import("panel/sessions_scan.zig");
const Sessions = @import("panel/sessions.zig");
const i18n = @import("i18n.zig");
const Settings = @import("panel/settings.zig");
const Usage = @import("panel/usage.zig");
const kit = @import("ui.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const posix = std.posix;
const term = @import("term.zig");
const Signals = term.Signals;
const Handback = term.Handback;
const projection = @import("projection.zig");
const history = @import("transcript.zig");
const chrome = @import("chrome.zig");
const App = @import("app.zig");
const relaunch = App.relaunch;
const recover = App.recover;

const Worker = @import("worker.zig").Worker(App);
const PanelIO = @import("panel_io.zig").PanelIO(App);
const Commands = @import("commands.zig").Commands(App);
const Opener = @import("opener.zig").Opener(App);
const Frame = @import("frame.zig").Frame(App);
const Terminal = @import("term.zig").Terminal(App);
test {
    _ = @import("panel/overlays_test.zig");
    _ = @import("panel/feedback_picker.zig");
    _ = @import("cells_test.zig");
    _ = @import("region_test.zig");
    _ = @import("panel/config_test.zig");
    _ = @import("panel/connection_test.zig");
    _ = @import("glyph_guard_test.zig");
    _ = @import("slash.zig");
    _ = @import("ui.zig");
    _ = @import("render_text.zig");
    _ = @import("todo.zig");
    _ = @import("previews.zig");
    _ = @import("panel/progress_test.zig");
    _ = @import("panel/context.zig");
    _ = @import("panel/sessions_test.zig");
    _ = Usage;
    _ = relaunch;
    _ = media;
    _ = @import("input_test.zig");
    _ = @import("alert_test.zig");
    _ = @import("overlay_guard_test.zig");
    _ = @import("fullscreen_test.zig");
    _ = i18n;
}

test "a completed /skill command resolves to its advertised absolute path" {
    const t = std.testing;
    const skills = [_][]const u8{"sample (/mnt/project/sample/SKILL.md): verify"};
    const selected = (try Commands.skillPrompt(t.allocator, &skills, "/skill sample")).?;
    defer t.allocator.free(selected);
    try t.expectEqualStrings("Use skill sample (/mnt/project/sample/SKILL.md): verify", selected);
    try t.expect(try Commands.skillPrompt(t.allocator, &skills, "/skill missing") == null);
    const pasted = (try Commands.skillPrompt(t.allocator, &skills, "/skill\tsample")).?;
    defer t.allocator.free(pasted);
    try t.expectEqualStrings(selected, pasted);
}

test "a pasted tab neither completes a command nor moves focus" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.decoder.feed(&s, "/the\x1b[200~\t\x1b[201~");
    try t.expectEqualStrings("/the\t", s.editor.bytes.items);
    s.editor.clear(s.a);
    s.overlay = .{ .settings = .{ .tab = .status } };
    defer s.closeOverlay();
    try s.decoder.feed(&s, "\x1b[200~\t\x1b[201~");
    try t.expectEqual(Settings.Tab.status, s.overlay.?.settings.tab);
}

pub fn testApp(engine: *rt) App {
    const t = std.testing;
    return .{
        .a = t.allocator,
        .io = t.io,
        .engine = engine,
        .view = .{
            .a = t.allocator,
            .io = t.io,
            .host = "local",
            .model = "m",
            .effort = "low",
        },
        .skills = &.{"sample (/tmp/SKILL.md): test"},
        .wake_fds = .{ -1, -1 },
        .terminal = undefined,
        .tty = undefined,
        .region = .{ .a = t.allocator },
    };
}

test "wake hints coalesce on a full pipe, drain to WouldBlock, and distinguish closure" {
    const t = std.testing;
    var s = testApp(undefined);
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    const rd = s.wake_fds[0];
    defer Io.Threaded.closeFd(rd);
    var poll = [_]posix.pollfd{.{ .fd = rd, .events = posix.POLL.IN }};
    {
        defer Io.Threaded.closeFd(s.wake_fds[1]);
        s.wake();
        try t.expectEqual(1, try posix.poll(&poll, 0));
        while (true) switch (posix.errno(posix.system.write(s.wake_fds[1], "x", 1))) {
            .SUCCESS, .INTR => continue,
            .AGAIN => break,
            else => return error.WriteFailed,
        };
        s.wake();
        try Terminal.drainWake(&s, poll[0].revents);
        try t.expectEqual(0, try posix.poll(&poll, 0));
        s.wake();
        try t.expectEqual(1, try posix.poll(&poll, 0));
        try Terminal.drainWake(&s, poll[0].revents);
    }
    try t.expectEqual(1, try posix.poll(&poll, 0));
    try t.expectError(error.WakeClosed, Terminal.drainWake(&s, poll[0].revents));
    try t.expectError(error.WakeClosed, Terminal.drainWake(&s, posix.POLL.IN)); // read EOF
}

test "/compact [focus] sends one user turn asking for a context edit, or queues it like a typed message while busy" {
    const t = std.testing;
    const ask = "Compact your context now: rewrite $HANU_CONTEXT_FILE as a shorter history that keeps what you still need.";
    const Trace = struct {
        users: usize = 0,
        text: std.ArrayList(u8) = .empty,

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                self.users += 1;
                self.text.clearRetainingCapacity();
                try self.text.appendSlice(t.allocator, e.user);
            }
            if (e == .connecting) return error.StopBeforeTransport;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var trace: Trace = .{};
    defer trace.text.deinit(t.allocator);
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &trace, .receive = Trace.receive });
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const cases = [_][2][]const u8{
        .{ "/compact", ask },
        .{ "  /compact keep the test plan \n", ask ++ " Keep what matters for: keep the test plan" },
        .{ "/compacted", "/compacted" }, // not the command
    };
    for (cases, 1..) |c, n| {
        try Commands.submit(&s, c[0]);
        s.worker.?.await(t.io);
        try t.expect(try Worker.joinFinished(&s));
        try t.expectEqual(n, trace.users);
        try t.expectEqualStrings(c[1], trace.text.items);
    }
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    try Commands.submit(&s, "/compact keep the test plan");
    try t.expectEqual(3, trace.users);
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings(ask ++ " Keep what matters for: keep the test plan", queued.data.command.enqueue.text);
    try t.expectEqualStrings("/compact keep the test plan", queued.data.command.enqueue.raw.?);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
}

test "submit keeps draft bytes and cursor on rejection, clears only after acceptance" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    for ([_][]const u8{ "/retry 界\n未完", "/skill 界\n未完" }) |draft| {
        try s.editor.set(s.a, draft);
        const pos = draft.len - "未完".len;
        s.editor.cursor = pos;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(pos, s.editor.cursor);
    }
    try s.decoder.feed(&s, "\x03/rewind 999\r");
    try t.expectEqualStrings("Not a rewind point; use /rewind", s.view.hint.items);
    try t.expectEqual(0, s.editor.history.items.len);
    try s.editor.set(s.a, "/skill sam");
    s.editor.cursor = 8;
    try s.decoder.feed(&s, "\r\t");
    try t.expectEqualStrings("/skill sample", s.editor.bytes.items);
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(@as(usize, 0), s.editor.bytes.items.len);
    try t.expectEqual(@as(usize, 0), s.editor.cursor);
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings("Use skill sample (/tmp/SKILL.md): test", queued.data.command.enqueue.text);
    try t.expectEqualStrings("/skill sample", queued.data.command.enqueue.raw.?);
    while (true) engine.post(.{ .retry = null }) catch |err| switch (err) {
        error.QueueFull => break,
        else => return err,
    };
    const draft = "排队\n👩‍🚀!";
    try s.editor.set(s.a, draft);
    s.editor.cursor = "排队".len;
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings(draft, s.editor.bytes.items);
    try t.expectEqual(@as(usize, "排队".len), s.editor.cursor);
    try t.expectEqualStrings("Input queue full; try again", s.view.hint.items);
    try t.expectEqual(1, s.editor.history.items.len);
    try t.expectEqualStrings("/skill sample", s.editor.history.items[0]);
    try s.editor.set(s.a, "/help");
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(@as(usize, 0), s.editor.bytes.items.len);
    try t.expectEqual(@as(usize, 0), s.editor.cursor);
    try t.expect(s.overlay.? == .help);
    try s.decoder.feed(&s, "q\x1b[A");
    try t.expectEqualStrings("/help", s.editor.bytes.items);
}

fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        @setEvalBranchQuota(100_000);
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &out;
}

test "pasted placeholders are sent, queued and remembered as the full text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const log = comptime rep("日志 line\n", 20);
    const wide = @as([2048]u8, @splat('x'));
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "see \x1b[200~" ++ log ++ "\x1b[201~ and \x1b[200~" ++ wide ++ "\x1b[201~");
    try t.expectEqualStrings("see \u{100000} and \u{100001}", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(0, s.editor.bytes.items.len);
    const full = "see " ++ log ++ " and " ++ wide;
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings(full, queued.data.command.enqueue.text);
    try t.expect(queued.data.command.enqueue.raw == null);
    try t.expectEqualStrings(full, s.editor.history.items[0]);
}

test "keys the editor never sees end a yank chain; each paste is its own undo step" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.decoder.feed(&s, "one two\x17\x17\x19\x10\x1by");
    try t.expectEqualStrings("one ", s.editor.bytes.items);
    try s.decoder.feed(&s, "\x19\x1by");
    try t.expectEqualStrings("one two", s.editor.bytes.items);
    try s.editor.set(s.a, "");
    try s.decoder.feed(&s, "\x1b[200~a\x1b[201~\x1b[200~b\x1b[201~\x1f");
    try t.expectEqualStrings("a", s.editor.bytes.items);
}

test "Tab completion of recalled input discards the stashed draft" {
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.editor.remember(s.a, "/the");
    try s.decoder.feed(&s, "draft\x1b[A\t\x1b[B");
    try std.testing.expectEqualStrings("/theme", s.editor.bytes.items);
    try std.testing.expect(s.editor.draft == null);
}

test "a chat key cannot replace an intervening panel or reopen after a generation change" {
    const t = std.testing;
    const Interleave = struct {
        app: *App,
        change: enum { reopened, occupied, replaced },
        called: bool = false,

        fn now(ptr: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            const s = self.app;
            // The TTY samples the editor clock after releasing the modal dispatch lock.
            if (self.called or !s.view.mutex.tryLock()) @panic("expected exactly one unlocked editor clock sample");
            defer s.view.mutex.unlock(t.io);
            self.called = true;
            if (self.change != .occupied) s.closeOverlay();
            if (self.change != .reopened) s.overlay = .{ .help = .{} };
            return clock.now(t.io);
        }
    };
    var ops = t.io.vtable.*;
    ops.now = Interleave.now;
    for ([_]v.Key{ kit.ctrl('o'), kit.ctrl('t'), .{ .codepoint = v.Key.page_up }, .{ .codepoint = v.Key.home } }) |key| {
        for (std.enums.values(@FieldType(Interleave, "change"))) |change| {
            var s = testApp(undefined);
            defer s.view.deinit();
            defer s.editor.deinit(s.a);
            defer s.closeOverlay();
            s.region.rows = 8;
            s.region.cols = 24;
            s.view.ui.transcript.anchor = .{ .block = 7 };
            s.view.ui.progress.anchor = .{ .block = 9 };
            var gap: Interleave = .{ .app = &s, .change = change };
            s.io = .{ .vtable = &ops, .userdata = &gap };
            try s.event(.{ .key = .{ .k = key, .pasted = false } });
            try t.expect(gap.called);
            try t.expectEqual(@as(u64, @intFromBool(change != .occupied)), s.opened.load(.monotonic));
            if (change == .reopened) try t.expect(s.overlay == null) else try t.expect(s.overlay != null and s.overlay.? == .help);
            try t.expect(s.view.ui.transcript.anchor != null and s.view.ui.transcript.anchor.?.block == 7);
            try t.expect(s.view.ui.progress.anchor != null and s.view.ui.progress.anchor.?.block == 9);
        }
    }
}

test "only an actual inline panel opening advances the generation" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    s.region.rows = 8;
    s.region.cols = 24;
    try s.decoder.feed(&s, "\x1b[F\x1b[6~");
    try t.expectEqual(0, s.opened.load(.monotonic));
    for ([_][]const u8{ "\x0f", "\x14", "\x1b[H", "\x1b[5~" }) |bytes| {
        const before = s.opened.load(.monotonic);
        try s.decoder.feed(&s, bytes);
        try t.expect(s.overlay != null);
        try t.expectEqual(before + 1, s.opened.load(.monotonic));
        s.closeOverlay();
    }
}

test "Home and PgUp with an empty draft open the viewer; with a draft Home and End move in the line" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    s.region.rows = 8;
    s.region.cols = 24;
    _ = try s.view.block(.user, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\na\nb\nc\nd\ne\nf", false);
    try s.decoder.feed(&s, "\x01\x1b[F\x1b[6~");
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "\x1b[H");
    try t.expect(s.overlay.? == .transcript and s.view.ui.transcript.selection.port.top == 0);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "\x1b[5~");
    try t.expect(s.overlay.? == .transcript and s.view.ui.transcript.selection.port.top == 7);
    s.closeOverlay();
    try s.editor.set(s.a, "one\n界abc\nthree");
    s.editor.cursor = "one\n界".len;
    try s.decoder.feed(&s, "\x1b[F");
    try t.expect(s.overlay == null and s.editor.cursor == "one\n界abc".len);
    try s.decoder.feed(&s, "\x1b[H");
    try t.expectEqual(@as(usize, "one\n".len), s.editor.cursor);
}

test "theme completion, selection and cycling stay local even with a busy worker" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    s.background = .dark;
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const head = engine.session.meta.head;
    try t.expectEqualStrings("main", s.view.ui.active.name.text());
    const prefixes = [_][]const u8{ "/th", "/theme ma", "/theme mo", "/theme da", "/theme mi" };
    const completions = [_][]const u8{ "/theme", "/theme main", "/theme moon", "/theme dawn", "/theme mist" };
    for (prefixes, completions) |prefix, completed| {
        try s.editor.set(s.a, prefix);
        try s.decoder.feed(&s, "\t");
        try t.expectEqualStrings(completed, s.editor.bytes.items);
        try t.expectEqual(completed.len, s.editor.cursor);
    }
    s.repaint = false;
    try s.decoder.feed(&s, "\r");
    try t.expect(s.repaint and s.worker == null);
    try t.expectEqualStrings("mist", s.view.ui.active.name.text());
    try t.expectEqualStrings("theme: mist", s.view.hint.items);
    s.view.status = .done;
    try s.decoder.feed(&s, "/theme moon\r");
    try t.expectEqualStrings("moon", s.view.ui.active.name.text());
    try t.expectEqualStrings("theme: moon", s.view.hint.items);
    s.worker = .{ .any_future = null, .result = {} };
    s.view.status = .working;
    for ([_][]const u8{ "dawn", "mist", "auto", "main", "moon" }) |name| {
        try s.decoder.feed(&s, "/theme\r");
        try t.expectEqualStrings(name, s.view.ui.active.name.text());
        try t.expectEqual(0, s.editor.bytes.items.len);
        try t.expectEqual(0, s.editor.cursor);
    }
    for ([_][]const u8{ "/theme bad", "/theme Mist", "/theme 3", "/theme main dawn", "/theme dawn\nmore" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 8;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("moon", s.view.ui.active.name.text());
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(8, s.editor.cursor);
        try t.expectEqualStrings("Invalid theme; check name or JSON", s.view.hint.items);
    }
    try s.editor.set(s.a, "/theme main");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("main", s.view.ui.active.name.text());
    try t.expectEqual(.working, s.view.status);
    try t.expectEqual(head, engine.session.meta.head);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
    try t.expectEqual(0, s.view.blocks.items.len);
}

test "the background a terminal answers with stays with its App and reaches the settings" {
    const t = std.testing;
    const Config = @import("panel/config.zig");
    const Seen = struct {
        background: ?theme.Background = null,
        fn apply(ctx: *const anyopaque, _: std.mem.Allocator, req: Config.Request) !Config.Result {
            const seen: *@This() = @ptrCast(@alignCast(@constCast(ctx)));
            seen.background = req.background;
            return error.Unexpected;
        }
    };
    var seen: Seen = .{};
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.closeOverlay();
    s.config = .{ .ctx = &seen, .apply = Seen.apply };
    try s.event(.{ .background = true });
    try t.expectEqual(.light, s.background.?);
    s.overlay = .{ .settings = .{ .tab = .config } };
    PanelIO.configAction(&s, s.opened.load(.monotonic), .{});
    try t.expectEqual(.light, seen.background.?);
    const other = testApp(undefined);
    try t.expect(other.background == null);
}

test "user themes are discovered on demand, same-name reload is atomic and failed drafts survive" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = testApp(undefined);
    s.background = .dark;
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", s.a);
    defer s.a.free(dir);
    s.config_dir = dir;
    try s.decoder.feed(&s, "/theme mist\r");
    const path = "themes/local-blue.json";
    try tmp.dir.createDir(t.io, "themes", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"base":"dawn","colors":{}}
    });
    try s.decoder.feed(&s, "/theme\r");
    try t.expectEqualStrings("local-blue", s.view.ui.active.name.text());
    try t.expectEqualDeep(theme.palette(.dawn).*, s.view.ui.active.colors);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"base":"moon","colors":{"user_bg":""}}
    });
    try s.decoder.feed(&s, "/theme lo\t");
    try t.expectEqualStrings("/theme local-blue", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("theme: local-blue", s.view.hint.items);
    try t.expectEqual(v.Color.default, s.view.ui.active.colors.user_bg);
    try t.expectEqual(theme.palette(.moon).tool_bg, s.view.ui.active.colors.tool_bg);
    const before = s.view.ui.active.colors;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{" });
    try s.editor.set(s.a, "/theme local-blue");
    s.editor.cursor = 9;
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("Invalid theme; check name or JSON", s.view.hint.items);
    try t.expectEqualStrings("/theme local-blue", s.editor.bytes.items);
    try t.expectEqual(9, s.editor.cursor);
    try t.expectEqualStrings("local-blue", s.view.ui.active.name.text());
    try t.expectEqualDeep(before, s.view.ui.active.colors);
    try tmp.dir.deleteFile(t.io, path);
    try s.editor.set(s.a, "/theme");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("auto", s.view.ui.active.name.text());
}

test "Ctrl+P in the Ctrl+O viewer opens the logs on the last call it shows" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    for ([_][]const u8{ "first", "last" }) |id| {
        try projection.update(&s.view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = "echo" } } });
        try projection.update(&s.view, .{ .tool_summary = .{ .id = id, .output = "out\n", .code = 0, .failed = false, .bytes = 4, .ms = 1 } });
    }
    s.overlay = overlays.transcript(&s.view);
    try s.decoder.feed(&s, "\x10");
    try t.expect(s.overlay.? == .logs);
    try t.expectEqual(1, s.overlay.?.logs.picker.selected);
    // Home and Logs arrive in the same read on a short screen.
    s.region.rows = 4;
    s.region.cols = 24;
    try s.decoder.feed(&s, "q\x0f\x1b[H\x10");
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.view.syncUi();
    try t.expect(s.view.ui.transcript.anchor == null);
}

test "smart Ctrl+P, /logs and /pager open the selected archive or inline output without editing" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.decoder.feed(&s, "/lo\t");
    try t.expectEqualStrings("/logs", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("No Bash card in this history", s.view.hint.items);
    s.editor.clear(s.a);

    try tmp.dir.createDirPath(t.io, "artifacts");
    const path = "artifacts/1-" ++ @as([64]u8, @splat('b')) ++ ".log";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "first full output\n" });
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "first", .args = .{ .command = "echo first" } } });
    try projection.update(&s.view, .{ .tool_summary = .{
        .id = "first",
        .output = "preview",
        .archive = path,
        .code = 0,
        .failed = false,
        .bytes = 18,
        .ms = 7,
    } });
    try s.decoder.feed(&s, "\x10b");
    try t.expect(s.overlay.? == .pager);
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "q/logs\r");
    try t.expect(s.overlay.? == .logs);
    try s.decoder.feed(&s, "\rb");
    try t.expect(s.overlay.? == .logs);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);

    try projection.update(&s.view, .{ .answer = "between calls" });
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "last", .args = .{ .command = "echo last" } } });
    try projection.update(&s.view, .{ .tool_summary = .{
        .id = "last",
        .output = "last inline\n",
        .code = 0,
        .failed = false,
        .bytes = 12,
        .ms = 5,
    } });
    try s.decoder.feed(&s, "draft\x10");
    try t.expect(s.overlay.? == .logs);
    try t.expectEqual(1, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("last inline\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "\x1bb\x1b\x7f");
    try t.expect(s.overlay.? == .pager);
    try s.decoder.feed(&s, "\x7f\x1b[A\r");
    try t.expect(s.overlay.? == .pager);
    try t.expect(s.overlay.?.pager.archive != null);
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b");
    try t.expect(s.overlay.? == .logs);
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "\r\x1b");
    try s.decoder.expire(&s);
    try t.expect(s.overlay.? == .logs);
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/pager\r");
    try t.expect(s.overlay.? == .pager);
    try t.expectEqualStrings("last inline\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b");
    try t.expect(s.overlay.? == .logs);
    try s.decoder.feed(&s, "\rq");
    try t.expect(s.overlay == null and s.editor.bytes.items.len == 0);
    s.view.ui.chat.home();
    try s.decoder.feed(&s, "\x10");
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "q/pager\r");
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
}

test "search owns q b Esc and bounded single-line pasted text without touching the draft" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.editor.set(s.a, "keep");
    s.overlay = .{ .pager = .{ .source = .{ .call = .{ .back = .{} } } } };
    try s.overlay.?.pager.text.body.replace(s.a, "a match: 问题");
    try s.decoder.feed(&s, "\x1b[200~/qb\r\x1b[201~");
    try t.expect(s.overlay != null and s.overlay.?.pager.text.find.prompt.input == null);
    try s.decoder.feed(&s, "/qb");
    try t.expect(s.overlay != null and s.overlay.? == .pager);
    try t.expectEqual(2, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try s.decoder.feed(&s, "\x7f\x1b");
    try t.expectEqual(1, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try s.decoder.expire(&s);
    try t.expect(s.overlay != null and s.overlay.?.pager.text.find.prompt.input == null);
    try s.decoder.feed(&s, "/\x1b[200~问\n\x07题\r\x1b[201~");
    try t.expectEqual("问题".len, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try t.expect(s.overlay.?.pager.text.find.hit == null);
    try s.decoder.feed(&s, "\r");
    try t.expectEqual("a match: ".len, s.overlay.?.pager.text.find.hit.?);
    const long: [256]u8 = @splat('a');
    try s.decoder.feed(&s, "/\x1b[200~" ++ long[0..255] ++ "界aa\x1b[201~");
    const q = &s.overlay.?.pager.text.find.prompt.input.?.line;
    try t.expectEqualStrings(&long, q.buf[0..q.len]);
    try t.expectEqualStrings("keep", s.editor.bytes.items);
}

test "wheel and keyboard close the pager on a short archive read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    for ([_][]const u8{ "\x1b[<65;3;4M", "\x1b[B" }) |keys| {
        const file = try tmp.dir.createFile(t.io, "log", .{ .read = true });
        try file.setLength(t.io, 1024 * 1024);
        s.overlay = .{ .pager = .{
            .archive = .{
                .io = t.io,
                .file = file,
                .name = try s.a.dupe(u8, "log"),
                .size = try file.length(t.io),
            },
        } };
        const o = &s.overlay.?.pager;
        _ = try o.archive.?.window(s.a, &o.text.body, &o.text.info, .{ .raw = 0 });
        try file.setLength(t.io, 0);
        try s.decoder.feed(&s, keys);
        try t.expect(s.overlay == null);
        try t.expectEqualStrings("Failed: EndOfStream", s.view.hint.items);
    }
}

test "draw schedules frames only for visible work and keeps the separate Progress clock" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    // TestTty normally discards bytes on Darwin. Capture the actual writer
    // across flushes and put it back before the platform-specific deinit.
    const output = try t.allocator.alloc(u8, 128 * 1024);
    defer t.allocator.free(output);
    const saved = tty.writer().*;
    tty.writer().* = .fixed(output);
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.tty = &tty;
    app.terminal = &vx;
    app.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (app.wake_fds) |fd| Io.Threaded.closeFd(fd);
    var poll = [_]posix.pollfd{.{ .fd = app.wake_fds[0], .events = posix.POLL.IN }};
    try t.expectEqual(150, View.frame_ms);
    for (0..2) |pass| {
        app.view.reduced_motion = pass != 0;
        if (pass != 0) {
            const row: rt.TaskView = .{ .id = .{ .epoch = 1, .call = 1, .op = 1 }, .state = .running, .start_ms = 1, .timeout_s = 42 };
            const tasks: rt.TaskViews = .{ .version = 1, .rows = &.{row}, .total = 1 };
            try app.view.todo.update(app.view.a, "- [>] still working", 1);
            Worker.observeTasks(&app, tasks);
            try t.expect(app.view.tasks[0].?.state == .running);
            try t.expectEqual(1, try posix.poll(&poll, 0));
            try Terminal.drainWake(&app, poll[0].revents);
            Worker.observeTasks(&app, tasks); // unchanged projection must not schedule another frame
        }
        for ([_]m.ProgramStatus{ .idle, .{ .working = .{} }, .{ .done = .{} }, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} }, .idle }) |state| {
            const before = tty.writer().end;
            try projection.update(&app.view, .{ .status = state });
            const interval: i32 = if (app.view.reduced_motion) 1000 else View.frame_ms;
            try t.expectEqual(if (state == .working) interval else -1, try app.draw(&frame));
            const osc = "\x1b]7501;";
            try t.expectEqual(1, std.mem.count(u8, tty.writer().buffered()[before..], osc));
            if (pass != 0 and state != .working) {
                const flushed = tty.writer().end;
                for (0..3) |_| try t.expectEqual(@as(i32, -1), try app.draw(&frame));
                var changed = app.view.tasks[0].?;
                changed.preview(if (changed.command[0] == 'a') "b" else "a");
                Worker.observeTasks(&app, .{ .rows = &.{changed}, .total = 1, .version = app.view.task_version + 1 });
                try t.expectEqual(1, try posix.poll(&poll, 0));
                try Terminal.drainWake(&app, poll[0].revents);
                try t.expectEqual(@as(i32, -1), try app.draw(&frame));
                const delta = tty.writer().buffered()[flushed..];
                try t.expect(delta.len != 0 and std.mem.find(u8, delta, osc) == null);
            }
        }
        try t.expect(app.view.pending.items.len == 0);
        try t.expectEqual(0, try posix.poll(&poll, 0));
    }
    app.view.reduced_motion = false;
    try projection.update(&app.view, .{ .status = .{ .working = .{} } });
    app.next_stream_frame = Io.Clock.awake.now(app.io).toMilliseconds() + 1000;
    for ([_]overlays.Overlay{ .{ .help = .{} }, .{ .pager = .{} } }) |overlay| {
        app.overlay = overlay;
        defer app.closeOverlay();
        try t.expectEqual(@as(i32, -1), try app.draw(&frame));
    }
    app.overlay = overlays.transcript(&app.view);
    const settle = try app.draw(&frame);
    try t.expect(settle > View.frame_ms and settle <= 1000);
    app.next_stream_frame = 0;
    try t.expectEqual(@as(i32, -1), try app.draw(&frame));
    app.closeOverlay();
    app.overlay = overlays.progressView(&app.view);
    const busy = try app.draw(&frame);
    try t.expect(app.poll_wait and busy > View.frame_ms and busy <= 1000);
    app.closeOverlay();
    try t.expectEqual(View.frame_ms, try app.draw(&frame));
    try projection.update(&app.view, .{ .status = .idle });
    // Ctrl+T Progress keeps a slow clock while idle, for its elapsed times and follow view.
    app.overlay = overlays.progressView(&app.view);
    const slow = try app.draw(&frame);
    try t.expect(slow > 0 and slow <= 1000);
    app.closeOverlay();
    try t.expectEqual(@as(i32, -1), try app.draw(&frame));
}

test "while idle, Progress reads the task window once a second, at once on a page change, and not on every redraw" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const output = try t.allocator.alloc(u8, 128 * 1024);
    defer t.allocator.free(output);
    const saved = tty.writer().*;
    tty.writer().* = .fixed(output);
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.tty = &tty;
    app.terminal = &vx;
    app.view.owner = &engine;
    app.overlay = overlays.progressView(&app.view);
    // Archive activity without new file bytes still reaches Progress.
    _ = engine.archive_version.fetchAdd(1, .release);
    const wait = try app.draw(&frame);
    try t.expect(wait > 0 and wait <= 1000);
    const first = engine.taskWindow(0).version;
    try t.expectEqual(first, app.view.task_version);
    // A key's redraw before the deadline reads nothing and keeps the deadline.
    _ = engine.archive_version.fetchAdd(1, .release);
    const left = try app.draw(&frame);
    try t.expect(left > 0 and left <= 1000);
    try t.expectEqual(first, app.view.task_version);
    // At the deadline the next redraw reads again.
    app.poll_at = 0;
    _ = try app.draw(&frame);
    try t.expectEqual(first + 1, app.view.task_version);
    // A page change loads at once, through the runtime, not the redraw.
    engine.observer = Worker.observer(&app);
    defer engine.observer = .{};
    app.view.task_cursor = 100;
    try Worker.askWindow(&app, .ask);
    try t.expectEqual(100, app.view.window_cursor);
    // The wait runs to the deadline: time spent painting and after it counts.
    app.poll_at = 0;
    const interval = try app.draw(&frame);
    try app.io.sleep(.fromMilliseconds(50), .awake);
    try t.expect(Worker.pollWait(&app, interval) <= 950);
}

test "during a turn the owner delivers the window Progress asked for, and a live pager follows the copied rows at the deadline" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    s.view.owner = &engine;
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    // Progress asked for the window at slot 100; the owner's refresh of the
    // first window reads that one too, on the owner's thread.
    s.view.task_cursor = 100;
    Worker.observeTasks(&s, .{ .version = 1 });
    try t.expectEqual(100, s.view.window_cursor);
    // During a silent Bash call the version stays put: a page asked for
    // with PgUp or PgDn still lands, and a stale one does not.
    s.view.task_cursor = 0;
    Worker.observeTasks(&s, .{ .version = 1 });
    try t.expectEqual(0, s.view.window_cursor);
    Worker.observeTasks(&s, .{ .version = 1, .cursor = 100 });
    try t.expectEqual(0, s.view.window_cursor);
    s.view.task_cursor = 100;
    Worker.observeTasks(&s, .{ .version = 1, .cursor = 100 });
    try t.expectEqual(100, s.view.window_cursor);
    // A pager on a running task takes its facts from the rows the owner delivered.
    s.view.task_cursor = 0;
    const id: m.task.Id = .{ .epoch = 2, .call = 1, .op = 1 };
    var row: rt.TaskView = .{ .id = id, .state = .running, .start_ms = 1, .timeout_s = 60, .progress = .{ .observed_bytes = 4, .saved_bytes = 4 } };
    s.overlay = try overlays.backgroundPager(t.allocator, &engine, .en, null, row.progress.?, id);
    row.progress.?.observed_bytes = 40;
    Worker.observeTasks(&s, .{ .version = 2, .rows = &.{row}, .total = 1 });
    const now = s.view.now();
    try Worker.pollTasks(&s, now);
    try t.expectEqual(40, s.overlay.?.pager.source.background.facts.observed_bytes);
    // A key's redraw before the deadline leaves the pager and its file alone;
    // the deadline brings the newer rows.
    row.progress.?.observed_bytes = 80;
    Worker.observeTasks(&s, .{ .version = 3, .rows = &.{row}, .total = 1 });
    try Worker.pollTasks(&s, now + 10);
    try t.expectEqual(40, s.overlay.?.pager.source.background.facts.observed_bytes);
    try Worker.pollTasks(&s, now + 1000);
    try t.expectEqual(80, s.overlay.?.pager.source.background.facts.observed_bytes);
}

test "a report that closes a panel leaves the pane's task window to the TTY" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.closeOverlay();
    const reports = [_]rt.Report{
        .{ .inspect = .context },
        .{ .reconciled = .{ .branch = "main", .head = engine.position().head, .action = .segment } },
    };
    for (reports) |report| {
        s.closeOverlay();
        s.view.ui.pane = .{ .content = .{ .progress = .{ .cursor = 100 } } };
        s.overlay = .{ .logs = .init(0, null) };
        s.view.task_cursor = 0;
        try Worker.observe(&s, report);
        // The pane is the TTY's: a worker reads none of it.
        try t.expectEqual(0, s.view.task_cursor);
        try s.view.syncUi();
        try t.expectEqual(100, s.view.task_cursor);
    }
}

test "during a turn Progress posts a page once, and retries a post the full queue refused at the deadline" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    s.view.owner = &engine;
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    s.overlay = overlays.progressView(&s.view);
    // PgDn asked for slot 100 and the owner took the request.
    s.overlay.?.progress.cursor = 100;
    s.view.task_cursor = 100;
    try Worker.askWindow(&s, .ask);
    (engine.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult).release(engine.gpa);
    // While that delivery is pending an arrow key posts nothing.
    try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.down }, .pasted = false } });
    try t.expectEqual(0, engine.queue.len);
    Worker.observeTasks(&s, engine.taskWindow(100));
    try t.expectEqual(100, s.view.window_cursor);
    // A full queue refuses the next page. Keys before the deadline post
    // nothing even once there is room; the deadline posts it again.
    while (true) engine.post(.ack_effects) catch |err| switch (err) {
        error.QueueFull => break,
        else => return err,
    };
    s.overlay.?.progress.cursor = 200;
    s.view.task_cursor = 200;
    try Worker.askWindow(&s, .ask);
    engine.queue.clear(t.io, engine.gpa);
    for (0..3) |_| try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.down }, .pasted = false } });
    try t.expectEqual(0, engine.queue.len);
    s.poll_at = 0;
    try Worker.pollTasks(&s, s.view.now());
    const ev = engine.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
    defer ev.release(engine.gpa);
    try t.expectEqual(200, ev.data.command.task_window);
    Worker.observeTasks(&s, engine.taskWindow(200));
    try t.expectEqual(200, s.view.window_cursor);
}

test "Ctrl-click reads stable painted links across view, overlay, frame reset and diff; motion is quiet" {
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try t.expectEqual(builtin.os.tag == .linux, Opener.copyOnly(&env));
    try env.put("DISPLAY", ":1");
    try env.put("SSH_CONNECTION", "");
    try t.expect(!Opener.copyOnly(&env));
    try env.put("SSH_CONNECTION", "remote");
    try t.expect(Opener.copyOnly(&env));
    var engine: rt = undefined;
    engine.base = &env;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer Worker.stop(&app);
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, &out.writer);
    app.terminal = &vx;
    try vx.enterAltScreen(&out.writer);
    try vx.resize(a, &out.writer, .{ .rows = 12, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    try projection.update(&app.view, .{ .cwd = "/tmp" });
    app.view.pending.clearRetainingCapacity();
    try projection.update(&app.view, .{ .answer = "[界](foo bar#L5) [no](javascript:alert(1))" });
    const file = "file://local/tmp/foo%20bar#L5";
    // The main view leaves links to the terminal; the viewer opens them itself.
    app.overlay = overlays.transcript(&app.view);
    for (0..3) |_| {
        try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
        try vx.render(&out.writer);
        _ = frame.reset(.free_all);
        try t.expectEqualStrings(file, w.readCell(3, 2).?.link.uri);
        try t.expectEqualStrings("", w.readCell(5, 2).?.link.uri);
        try t.expectEqualStrings("", w.readCell(19, 11).?.link.uri);
    }
    try t.expect(std.mem.find(u8, out.written(), "\x1b]8;id=hanu-1;" ++ file ++ "\x1b\\") != null);
    app.repaint = false;
    try app.decoder.feed(&app, "\x1b[<35;11;3M\x1b[<0;4;3M\x1b[<16;4;3m\x1b[<18;4;3M\x1b[<16;91;91M");
    try t.expect(!app.repaint and app.view.pending.items.len == 0);
    try app.decoder.feed(&app, "\x1b[<35;4;3M");
    try t.expect(!app.repaint and vx.screen.mouse_shape == .pointer);
    app.repaint = false;
    try app.decoder.feed(&app, "\x1b[<35;3;3M");
    try t.expect(!app.repaint);
    try app.decoder.feed(&app, "\x1b[<35;6;3M");
    try t.expect(!app.repaint and vx.screen.mouse_shape == .default);
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    try paintHits(&app, frame.allocator(), w);
    try app.decoder.feed(&app, "\x1b[<35;18;12M");
    try t.expect(!app.repaint and vx.screen.mouse_shape == .pointer);
    try app.decoder.feed(&app, "\x1b[<35;1;12M");
    try t.expect(!app.repaint and vx.screen.mouse_shape == .default);
    app.view.clearHistory(); // no document left when a late click arrives
    try app.decoder.feed(&app, "\x1b[<16;4;3M");

    const record = try proto.clipboard(a, file);
    defer a.free(record);
    try t.expectEqualStrings(record, app.view.pending.items);
    try t.expectEqualStrings("copied link (remote/no display)", app.view.feedback.items);
    app.view.pending.clearRetainingCapacity();
    app.closeOverlay();
    app.overlay = .{ .pager = .{} };
    const url = "https://example.test";
    try app.overlay.?.pager.text.body.replace(a, "http://a.test/\x1b[31mlong/wrapped\x1b[0m.\n\n\n\n\n\n\n" ++ url);
    out.clearRetainingCapacity();
    try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
    try vx.render(&out.writer);
    _ = frame.reset(.free_all);
    // The text starts in the margin's next column.
    const left = w.readCell(2, 2).?;
    try t.expectEqualStrings("http://a.test/long/wrapped", left.link.uri);
    try t.expectEqualStrings(left.link.params, w.readCell(3, 3).?.link.params);
    try t.expectEqual(app.view.palette().link, left.style.fg);
    try t.expectEqual(.single, left.style.ul_style);
    try t.expectEqualStrings(url, w.readCell(10, 10).?.link.uri);
    try t.expectEqualStrings("", w.readCell(10, 11).?.link.uri);
    const last = std.mem.findLast(u8, out.written(), "\x1b]8;").?;
    try t.expect(std.mem.startsWith(u8, out.written()[last..], v.ctlseqs.osc8_clear));
    try app.decoder.feed(&app, "\x1b[<16;11;11M");
    const copied = try proto.clipboard(a, url);
    defer a.free(copied);
    try t.expectEqualStrings(copied, app.view.pending.items);
    app.closeOverlay();
    try t.expectEqualStrings(url, w.readCell(10, 10).?.link.uri);
    try chrome.render(&app.view, frame.allocator(), w, &.{});
    try vx.render(&out.writer);
    try t.expectEqualStrings("", w.readCell(10, 10).?.link.uri);
}

test "inside tmux the newest copy goes to load-buffer, or to OSC 52 when tmux fails" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("OUT", dir);
    try env.put("PATH", dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "tmux", .data = "#!/bin/sh\necho \"$*\" >>\"$OUT/args\"\n[ -e \"$OUT/fail\" ] && exit 1\n/bin/cat >>\"$OUT/got\"\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var engine: rt = undefined;
    engine.base = &env;
    var s = testApp(&engine);
    defer s.view.deinit();
    s.view.tmux = true;
    const large = try a.alloc(u8, proto.max_clipboard + 1);
    defer a.free(large);
    @memset(large, 'x');
    try t.expectError(error.ClipboardTooLarge, s.view.enqueueCopy(large));

    try s.view.enqueueCopy("older ");
    try s.view.enqueueCopy("first ");
    {
        try s.view.mutex.lock(t.io);
        defer s.view.mutex.unlock(t.io);
        Opener.startCopy(&s);
        // One waits while tmux has another.
        try s.view.enqueueCopy(large[1..]);
        Opener.startCopy(&s);
        try t.expect(s.copying and s.view.tmux_copy != null);
    }
    Opener.finishCopies(&s);
    const got = try tmp.dir.readFileAlloc(t.io, "got", a, .unlimited);
    defer a.free(got);
    try t.expect(std.mem.startsWith(u8, got, "first x") and got.len == "first ".len + proto.max_clipboard);
    const args = try tmp.dir.readFileAlloc(t.io, "args", a, .unlimited);
    defer a.free(args);
    try t.expectEqualStrings("load-buffer -w -\nload-buffer -w -\n", args);
    try t.expectEqual(0, s.view.pending.items.len);

    // Refused without reading its input, then not found at all.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "fail", .data = "" });
    for (0..2) |_| {
        try s.view.enqueueCopy(large[1..]);
        {
            try s.view.mutex.lock(t.io);
            defer s.view.mutex.unlock(t.io);
            Opener.startCopy(&s);
            try s.view.enqueueCopy("newer");
        }
        Opener.finishCopies(&s);
        const record = try proto.clipboard(a, "newer");
        defer a.free(record);
        try t.expectEqualStrings(record, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
        try env.put("PATH", "relative");
    }
}

test "local copy completes, chooses last complete fence or raw Bash, rejects oversize and misses" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.decoder.feed(&s, "/cop\t");
    try t.expectEqualStrings("/copy", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("No assistant answer to copy", s.view.feedback.items);
    const prev_len = s.editor.history.items.len;
    for ([_][]const u8{ "/copy bad", "/copy code\nnotes" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 4;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("Usage: /copy [code|bash]", s.view.feedback.items);
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(4, s.editor.cursor);
        try t.expectEqual(prev_len, s.editor.history.items.len);
        try s.decoder.feed(&s, "\x03");
    }
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expectEqualStrings("No Bash output to copy", s.view.feedback.items);
    try t.expectEqual(0, s.view.pending.items.len);
    const answer = "```\nignored\n```\n~~~~lang\n  code\n~~~\n~~~~\n```open";
    try projection.update(&s.view, .{ .answer = answer });
    try projection.update(&s.view, .{ .answer = " " });
    const raw = "hello\n[meter reading]\n";
    try projection.update(&s.view, .{ .tool_summary = .{
        .id = "a",
        .output = raw,
        .code = 0,
        .failed = false,
        .bytes = raw.len,
        .ms = 1,
    } });
    for ([_][]const u8{ "/copy\r", "/copy c\t\r", "/copy b\t\r" }, [_][]const u8{ answer, "  code\n~~~\n", raw }) |keys, text| {
        try s.decoder.feed(&s, keys);
        const record = try proto.clipboard(t.allocator, text);
        defer t.allocator.free(record);
        try t.expectEqualStrings(record, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
    try projection.update(&s.view, .{ .answer = "no fence here" });
    try s.decoder.feed(&s, "/copy code\r");
    try t.expectEqualStrings("No fenced code in last answer", s.view.feedback.items);
    const huge = try s.a.alloc(u8, proto.max_clipboard + 1);
    defer s.a.free(huge);
    @memset(huge, 'x');
    try s.view.copy(huge);
    try t.expect(std.mem.find(u8, s.view.feedback.items, "1 MiB") != null);
    try t.expect(s.worker == null and s.view.pending.items.len == 0);
}

test "overlay y copies selection or loaded body, never steals a search or paste" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    inline for (.{ .context, .help, .pager }) |kind| {
        s.overlay = switch (kind) {
            .context => .{ .context = .{ .ledger = .{ .arena = .init(s.a), .open = .raw } } },
            .help => .{ .help = .{} },
            .pager => .{ .pager = .{} },
            else => unreachable,
        };
        const panel = &s.overlay.?;
        const o = &@field(panel.*, @tagName(kind)).text;
        const text = "abc xyz\ntail\n\treal    spaces\n";
        try o.body.replace(s.a, text);
        try o.body.layout(s.a, 4);
        o.selection.range = .{ .anchor = .{ .row = 1, .col = 0 }, .focus = .{ .row = 1, .col = 2 } };
        for ([_][]const u8{ "xyz", text }) |expected| {
            try s.decoder.feed(&s, "y");
            const record = try proto.clipboard(t.allocator, expected);
            defer t.allocator.free(record);
            try t.expectEqualStrings(record, s.view.pending.items);
            s.view.pending.clearRetainingCapacity();
            o.selection.clear();
        }
        o.selection.range = .{ .anchor = .{ .row = 1, .col = 3 }, .focus = .{ .row = 1, .col = 6 } };
        try s.decoder.feed(&s, "y");
        try t.expect(o.selection.range == null and s.view.pending.items.len == 0);
        try s.decoder.feed(&s, "\x1b[200~y\x1b[201~/y");
        try t.expectEqual(1, o.find.prompt.input.?.line.len);
        try t.expectEqual('y', o.find.prompt.input.?.line.buf[0]);
        try t.expectEqual(0, s.view.pending.items.len);
        s.closeOverlay();
    }
}

test "real TAB and four spaces stay distinct in OSC 52 for answer, code, Bash and inline pager" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const body = "all:\n\techo a\n    echo b\n";
    const answer = "\tbefore\n  ```make\n" ++ body ++ "  ```";
    try projection.update(&s.view, .{ .answer = "\tbefore\r\n  ```make\r\nall:\r\n\t\x1b[31mecho a\x1b[0m\r\n    echo b\r\n  ```" });
    try projection.update(&s.view, .{ .tool_summary = .{
        .id = "x",
        .output = body,
        .code = 0,
        .failed = false,
        .bytes = body.len,
        .ms = 1,
    } });
    try t.expectEqualStrings("all:\n    echo a\n    echo b\n", s.view.callAt(0).doc.text.items);
    for ([_][]const u8{ "/copy\r", "/copy code\r", "/copy bash\r", "/pager\ry" }, [_][]const u8{ answer, body, body, body }) |keys, expected| {
        try s.decoder.feed(&s, keys);
        const record = try proto.clipboard(s.a, expected);
        defer s.a.free(record);
        try t.expectEqualStrings(record, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
}

test "Ctrl-C resynchronizes partial and overlong SGR reports outside paste" {
    const t = std.testing;
    const long: [600]u8 = @splat('1');
    for ([_][]const u8{ "\x1b[<0;1;", "\x1b[<32;" ++ long }) |prefix| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer Worker.stop(&s);
        try s.decoder.feed(&s, "draft");
        try s.decoder.feed(&s, prefix);
        try s.decoder.feed(&s, "\x03");
        try t.expectEqual(0, s.editor.bytes.items.len);
        try t.expect(!s.quitting and s.editor.armed == null);
        try s.decoder.feed(&s, "\x1b[200~\x03\x1b[201~");
        try t.expect(s.editor.armed == null);
        for ([_]bool{ false, true }) |quit| {
            try s.decoder.feed(&s, prefix);
            try s.decoder.feed(&s, "\x03");
            try t.expectEqual(quit, s.quitting);
        }
    }
}

test "double Ctrl-C exits once the turn ends while the worker is still joining" {
    const t = std.testing;
    for ([_]bool{ true, false }) |turn_ended| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer Worker.stop(&s);
        r.observer = Worker.observer(&s);
        s.worker = .{ .any_future = null, .result = {} }; // not yet joined
        try Worker.observe(&s, .{ .status = .{ .done = .{} } });
        if (turn_ended) r.observer.ended.?(r.observer.ptr.?);
        try s.decoder.feed(&s, "\x03\x03");
        try t.expectEqual(turn_ended, s.quitting);
    }
}

test "a settlement pause keeps Esc and Ctrl-C on cancel until the turn ends" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.worker = .{ .any_future = null, .result = {} };
    // A human turn can drain a paused settlement before reporting working.
    try Worker.observe(&s, .{ .status = .{ .blocked = .{ .kind = .question, .msg = "paused" } } });
    for ([_][]const u8{ "\x1b", "draft\x03" }) |keys| {
        try s.decoder.feed(&s, keys);
        try s.decoder.expire(&s);
        const ev = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
        defer ev.release(t.allocator);
        try t.expect(ev.data.command == .cancel and r.queue.popCommandMatching(t.io, .all) == null);
    }
    try t.expect(!s.quitting and s.editor.armed == null);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try Worker.observe(&s, .{ .status = .{ .working = .{} } });
    r.observer.ended.?(r.observer.ptr.?);
    try s.decoder.feed(&s, "\x03");
    try t.expect(!s.quitting and s.editor.bytes.items.len == 0);
    try s.decoder.feed(&s, "\x03\x03");
    try t.expect(s.quitting);
}

test "ordered starts repair missing or out-of-order ready calls, anchors and open log selection" {
    const t = std.testing;
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "first" } }, .{ .call_id = "b", .args = .{ .command = "second\nline" } } };
    for ([_][]const usize{ &.{1}, &.{ 1, 0 }, &.{}, &.{ 0, 1 } }, 0..) |previews, case| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer Worker.stop(&s);
        for (previews) |i| try Worker.observe(&s, .{ .tool_call = calls[i] });
        if (case < 2) {
            try s.decoder.feed(&s, "/logs\r\x1b[H");
            s.view.ui.chat.anchor = .{ .serial = s.view.callAt(0).serial, .block = 0, .on_command = true, .byte = null };
        }
        for (calls, 0..) |call, i| {
            if (case != 3) {
                try Worker.observe(&s, .{ .tool_call = call });
                try Worker.observe(&s, .{ .tool_started = call.call_id });
            }
            try Worker.observe(&s, .{ .tool_summary = .{
                .id = call.call_id,
                .output = if (i == 0) "A" else "B",
                .code = if (i == 0) 0 else 7,
                .failed = i != 0,
                .bytes = 1,
                .ms = 3,
            } });
            try t.expectEqual(i + 1, s.view.callAt(i).ordinal);
            try t.expectEqualStrings(call.args.command, s.view.callAt(i).cmd);
        }
        if (case < 2) {
            try t.expectEqual(1, s.overlay.?.logs.picker.selected);
            try s.view.syncUi();
            try t.expectEqual(1, s.view.ui.chat.anchor.?.block);
            s.view.ui.chat.end();
        } else try s.decoder.feed(&s, "\x10");
        try s.decoder.feed(&s, "cy");
        try t.expect(s.overlay.? == .command);
        const raw = try proto.clipboard(s.a, calls[1].args.command);
        defer s.a.free(raw);
        try t.expectEqualStrings(raw, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
        try s.decoder.feed(&s, "b\ry");
        const result = try proto.clipboard(s.a, "B");
        defer s.a.free(result);
        try t.expectEqualStrings(result, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
        try s.decoder.feed(&s, "q/copy bash\r");
        try t.expectEqualStrings(result, s.view.pending.items);
    }
}

test "whole-output copy refuses a live tail, incomplete log and length mismatch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const path = "artifacts/1-" ++ @as([64]u8, @splat('d')) ++ ".log";
    try tmp.dir.createDirPath(t.io, "artifacts");
    const file = try tmp.dir.createFile(t.io, path, .{});
    defer file.close(t.io);
    try file.writePositionalAll(t.io, "A\tB\n", 0);
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "demo" } } });
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expect(s.view.pending.items.len == 0);
    try projection.update(&s.view, .{ .tool_started = "x" });
    try projection.update(&s.view, .{ .tool_preview = .{ .id = "x", .text = "tail", .total = 6000 } });
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expect(s.view.pending.items.len == 0);
    const max = proto.max_clipboard;
    for ([_]u64{ 4, 999, max + 1, max, max - 1 }, 0..) |total, i| {
        if (i >= 2) try file.setLength(t.io, total);
        try projection.update(&s.view, .{ .tool_summary = .{
            .id = "x",
            .output = "omitted",
            .archive = path,
            .log_incomplete = i == 0,
            .code = 0,
            .failed = false,
            .bytes = total,
            .ms = 0,
        } });
        try s.decoder.feed(&s, "/copy bash\r");
        if (i < 3) {
            try t.expect(s.view.pending.items.len == 0);
            try t.expect(std.mem.find(u8, s.view.feedback.items, ([_][]const u8{ "incomplete", "size mismatch", "1 MiB" })[i]) != null);
        } else {
            const record = try proto.clipboard(s.a, "A\tB\n");
            defer s.a.free(record);
            try t.expectEqualStrings(record, s.view.pending.items);
            s.view.pending.clearRetainingCapacity();
        }
    }
    const arc = try @import("panel/pager.zig").open(s.a, &engine, .en, path, null);
    defer arc.close(s.a);
    try file.setLength(t.io, 2);
    var doc: @import("render_text.zig") = .{};
    defer doc.deinit(s.a);
    try t.expectError(error.EndOfStream, arc.complete(s.a, arc.size, &doc));
}

test "log filters restore original ordinal, query, issues and scroll position from both pages" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 80, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 80,
        .height = 7,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const pal = s.view.palette();
    for (1..21) |n| {
        const id = try a.print("id{d}", .{n});
        try Worker.observe(&s, .{ .tool_call = .{ .call_id = id, .args = .{ .command = try a.print("command\nbody-{d}", .{n}) } } });
        try Worker.observe(&s, .{ .tool_summary = .{
            .id = id,
            .output = try a.print("\x1b[31mApple {d}\x1b[0m", .{n}),
            .code = if (n % 2 == 0) 5 else 0,
            .failed = n % 2 == 0,
            .log_incomplete = n == 1,
            .bytes = 12,
            .ms = 10,
        } });
    }
    try s.decoder.feed(&s, "draft\x10f/apple");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(11, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\r\x1b[A\x1b[A");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(7, s.overlay.?.logs.picker.list.top);
    try t.expectEqual(15, s.overlay.?.call(&s.view).?.raw);
    for ([_][]const u8{ "c", "\r", "\rc" }, 0..) |keys, i| {
        try s.decoder.feed(&s, keys);
        try t.expectEqualStrings(if (i == 1) "Apple 16" else "command\nbody-16", if (i == 1) s.overlay.?.pager.text.body.text.items else s.overlay.?.command.text.body.text.items);
        try s.decoder.feed(&s, "/bqcfynN/\x1b");
        try s.decoder.expire(&s);
        try t.expect(s.overlay.? != .logs and (if (i == 1) s.overlay.?.pager.text.find.prompt.input else s.overlay.?.command.text.find.prompt.input) == null);
        try s.decoder.feed(&s, if (i == 0) "b" else "\x1b");
        try s.decoder.expire(&s);
        try s.overlay.?.render(&s.view, a, w, pal);
        try t.expect(s.overlay.? == .logs);
        try t.expectEqualStrings("apple", s.overlay.?.logs.filter.query.line.text());
        try t.expect(s.overlay.?.logs.only);
        try t.expectEqual(7, s.overlay.?.logs.picker.list.top);
        try t.expectEqual(15, s.overlay.?.call(&s.view).?.raw);
    }
    try s.decoder.feed(&s, "/aP");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(0, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\x7fp");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(11, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\x1b[200~cbfqynN/\x1b[201~");
    try t.expectEqualStrings("apcbfqynN/", s.overlay.?.logs.filter.input.?.line.text());
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    try t.expectEqualStrings("apple", s.overlay.?.logs.filter.query.line.text());
    try s.decoder.feed(&s, "/no-match\r\rc\x1b[F");
    try t.expect(s.overlay.? == .logs);
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(0, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "/#12\rc");
    try t.expectEqualStrings("command\nbody-12", s.overlay.?.command.text.body.text.items);
    try s.decoder.feed(&s, "b/body-18\r\r");
    try t.expectEqualStrings("Apple 18", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null and s.view.pending.items.len == 0);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
}

test "a filtered log list follows reordered starts and changes membership on rollback and output" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const a = m.Call{ .call_id = "a", .args = .{ .command = "job A" } };
    const b = m.Call{ .call_id = "b", .args = .{ .command = "job B" } };
    try Worker.observe(&s, .{ .tool_call = b });
    try s.decoder.feed(&s, "/logs\r/job\r\x1b[H");
    try Worker.observe(&s, .{ .tool_call = a });
    try Worker.observe(&s, .{ .tool_started = "a" });
    try s.decoder.feed(&s, "c");
    try t.expectEqual(1, s.overlay.?.command.call.raw);
    try t.expectEqualStrings("job B", s.overlay.?.command.text.body.text.items);
    try s.decoder.feed(&s, "b/live\r\r");
    try t.expect(s.overlay.? == .logs);
    try Worker.observe(&s, .{ .tool_preview = .{ .id = "a", .text = "live", .total = 4 } });
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("live", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b/job B\r\x1b[H");
    try Worker.observe(&s, .rollback);
    try s.decoder.feed(&s, "\rc");
    try t.expect(s.overlay.? == .logs);
    try s.decoder.feed(&s, "/\rfc");
    try t.expectEqualStrings("job A", s.overlay.?.command.text.body.text.items);
}

test "unknown effects block steering restart before and after acknowledgement" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    engine.armed = true;
    try rt.testWatches(&engine, &.{"true"});
    engine.slots.get(0).?.awaitWorker();
    try t.expect(try engine.drainBackground());
    try t.expect(engine.canAutoWake());
    try t.expect(try Worker.ctl(&s, .{ .steer = "never replay" }));
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const g = try engine.session.begin(ar.allocator(), .human);
    try engine.session.markIntent(g, .{ .call_id = "lost" });
    engine.session.releaseGuard(g);
    try t.expect(engine.steered == 1 and engine.session.unknown());
    try Worker.endTurn(&s);
    try t.expect(s.worker == null);
    try t.expect(try Worker.ctl(&s, .ack_effects));
    try Worker.endTurn(&s);
    try t.expect(s.worker == null and engine.steered == 0 and !engine.session.unknown());
}

test "background pager shares copy and mouse selection but never binds a Bash call" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 96, .rows = 14, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{
        .screen = &screen,
        .width = 96,
        .height = 14,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    for ([_][]const u8{ "a", "b" }) |id| try projection.update(&s.view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = "other" } } });
    const text = "data from archive";
    const task_id = "bg-2-1-1";
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
    try projection.update(&s.view, .{ .background_result = .{ .result = .{
        .id = task_id,
        .archive = path,
        .branch_ref = &m.BlobHash.of("main").hex(),
        .origin_head = @fromBackingInt(1),
        .observed_bytes = text.len,
        .saved_bytes = text.len,
        .duration_ms = 1,
        .log_incomplete = false,
        .status = .exited,
        .exit_code = 0,
    } } });
    try Commands.submit(&s, " /pager\t" ++ task_id ++ " ");
    const o = &s.overlay.?;
    try t.expect(o.pager.source == .background and o.focusedCall(&s.view) == null);
    try o.render(&s.view, a, win, s.view.palette());
    try s.decoder.feed(&s, "cby");
    try t.expect(o.* == .pager and o.pager.source == .background);
    try t.expectEqualStrings(try proto.clipboard(a, text), s.view.pending.items);
    s.view.pending.clearRetainingCapacity();
    const y = o.pager.text.selection.port.y;
    // From the margin to the fourth text column, two columns in.
    _ = try o.mouse(&s.view, .{ .row = y, .col = 0, .kind = .press, .button = .left });
    _ = try o.mouse(&s.view, .{ .row = y, .col = 5, .kind = .drag, .button = .left });
    _ = try o.mouse(&s.view, .{ .row = y, .col = 5, .kind = .release, .button = .left });
    try t.expectEqualStrings(try proto.clipboard(a, "data"), s.view.pending.items);
    try s.decoder.feed(&s, "q");
    try Commands.submit(&s, "/pager\t ");
    try t.expect(s.overlay.? == .pager and s.overlay.?.pager.source == .call);
    try s.decoder.feed(&s, "q");
    try Commands.submit(&s, "/image\ta.png");
    try t.expectEqual(.image, s.view.blocks.getLast().kind);
}

test "endTurn prioritizes steering over wake and never steals a live editor draft" {
    const t = std.testing;
    const Trace = struct {
        users: usize = 0,

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                try t.expectEqualStrings("steering", e.user);
                self.users += 1;
            }
            if (e == .connecting) return error.StopBeforeTransport;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var trace: Trace = .{};
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &trace, .receive = Trace.receive });
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.editor.remember(s.a, "previous");
    try s.editor.set(s.a, "draft 保留");
    const cursor = s.editor.cursor;
    for ([_]bool{ true, false }) |steering| {
        engine.armed = true;
        try rt.testWatches(&engine, &.{"true"});
        engine.slots.get(0).?.awaitWorker();
        try t.expect(try engine.drainBackground());
        try t.expect(engine.canAutoWake());
        if (steering) try t.expect(try Worker.ctl(&s, .{ .steer = "steering" }));
        s.quitting = true;
        try Worker.endTurn(&s);
        try t.expect(s.worker == null);
        s.quitting = false;
        try Worker.endTurn(&s);
        try t.expect(s.worker != null);
        s.worker.?.await(t.io);
        try t.expect(try Worker.joinFinished(&s));
        try t.expectEqual(1, trace.users);
        try t.expectEqual(@as(u32, @intFromBool(!steering)), engine.session.meta.auto_used);
        try t.expectEqualStrings("draft 保留", s.editor.bytes.items);
        try t.expectEqual(cursor, s.editor.cursor);
        try t.expectEqual(1, s.editor.history.items.len);
        try t.expectEqualStrings("previous", s.editor.history.items[0]);
    }
}

test "missing credential consumes queued steering once and leaves endTurn idle" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer Worker.stop(&s);
    engine.observer = .{ .ptr = &s, .receive = Worker.observe };
    for ([_][]const u8{ "\u{3000}", "\u{a0}", " \t\u{3000}\u{a0}" }) |blank| {
        try Commands.submit(&s, blank);
        try s.editor.set(s.a, blank);
        try t.expectEqual(@import("editor.zig").Action.none, try s.editor.press(s.a, .{ .codepoint = v.Key.enter }, false, false, 0));
        try t.expect(s.worker == null and !engine.armed and s.editor.history.items.len == 0);
    }
    try t.expect(try Worker.ctl(&s, .{ .steer = "waiting" }));
    try t.expectEqual(1, s.view.queued);
    try Worker.endTurn(&s);
    s.worker.?.await(t.io);
    try t.expect(try Worker.joinFinished(&s));
    try t.expectEqual(0, engine.steered);
    try t.expect(s.view.queued == 0 and s.view.status == .blocked);
    try Worker.endTurn(&s);
    try t.expect(s.worker == null);
    try t.expect(try Worker.ctl(&s, .{ .steer = "cannot start" }));
    engine.session.usable = false;
    try Worker.endTurn(&s);
    try t.expect(s.worker == null);
    engine.opts.link.key = "fixture";
    try t.expectError(error.ReopenRequired, engine.run(.human, null));
    try t.expect(engine.steered == 0 and s.view.queued == 0);
}

const edit_opts: rt.Options = .{
    .interactive = true,
    .identity = .{ .role = .advisor },
    .link = .{ .url = "http://fixture.invalid", .key = "" },
    .session_id = "edit",
    .model = "m",
};
const alt_up = "\x1b[1;3A";

test "queued input recalled by Alt-Up never aliases a live placeholder" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "\x1b[200~" ++ comptime rep("row\n", 20) ++ "\x1b[201~\x7f");
    try t.expect(s.editor.bytes.items.len == 0 and s.editor.pastes.items.len == 1);
    try t.expect(try Worker.ctl(&s, .{ .steer = "q\u{100000}" }));
    try s.decoder.feed(&s, alt_up);
    try t.expectEqualStrings("q\u{fffd}", s.editor.bytes.items);
    try t.expectEqual("q\u{fffd}".len, s.editor.cursor);
}

test "Alt-Up byte sequences recall only unsent input, never history or a live draft" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.editor.remember(s.a, "history");
    try s.decoder.feed(&s, alt_up);
    try t.expect(s.editor.bytes.items.len == 0 and s.editor.draft == null and s.view.hint.items.len > 0);
    for ([_][]const u8{ alt_up, "\x1b[1;3:1A", "\x1b[57352;3u" }) |seq| {
        const raw = "  retry\n界 👩‍🚀  ";
        try t.expect(try Worker.ctl(&s, .{ .steer = raw }));
        try s.decoder.feed(&s, "\x1b[1;3:3A\x1b[57352;3:3u");
        try t.expect(r.steered == 1 and s.editor.bytes.items.len == 0);
        s.editor.armed = 1;
        s.editor.goal = 7;
        for (seq) |b| try s.decoder.feed(&s, &.{b});
        try t.expectEqualStrings(raw, s.editor.bytes.items);
        try t.expect(s.editor.cursor == raw.len and s.editor.armed == null and s.editor.goal == null);
        try t.expect(s.editor.history.items.len == 1 and r.steered == 0 and s.view.steering.len == 0);
        s.editor.clear(s.a);
    }
    try t.expect(try Worker.ctl(&s, .{ .steer = "untouched" }));
    const serial = s.request;
    for ([_][]const u8{ " ", "abc", "line1\nline2" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 0;
        s.editor.goal = 9;
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expect(s.editor.cursor == 0 and s.editor.goal == 9 and s.editor.draft == null);
    }
    for ([_][]const u8{ "\x1b[A", "\x1b[1;7A" }) |up| {
        try s.editor.set(s.a, "draft");
        try s.decoder.feed(&s, up);
        try t.expectEqualStrings("history", s.editor.bytes.items);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("draft", s.editor.draft.?.text);
        s.editor.bytes.clearRetainingCapacity();
        s.editor.cursor = 0;
        try s.decoder.feed(&s, alt_up);
        try t.expect(s.editor.draft != null and s.editor.bytes.items.len == 0);
        try s.decoder.feed(&s, "\x1b[B");
        try t.expectEqualStrings("draft", s.editor.bytes.items);
    }
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "\x1b[200~" ++ alt_up ++ "\x1b[201~");
    try t.expectEqualStrings("[1;3A", s.editor.bytes.items);
    s.editor.clear(s.a);
    try Commands.submit(&s, "/help");
    try s.decoder.feed(&s, alt_up);
    try t.expect(s.overlay != null and s.editor.bytes.items.len == 0);
    try s.decoder.feed(&s, "q");
    try t.expect(s.request == serial and r.steered == 1);
}

test "a refused /skill or /branch names the next step and keeps the draft" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    // Busy, so anything sent would reach the queue instead of a provider.
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    const loaded = s.skills;
    const none = "No Skills loaded; add NAME/SKILL.md to a skills_dirs folder";
    const branch = "Usage: /branch NAME [ID]; NAME is 1 to 96 ASCII letters, digits or - . _ /";
    for ([_]struct { []const []const u8, []const u8, []const u8, []const u8 }{
        .{ &.{}, "/skill sample", "\r", none },
        .{ &.{}, "/skill ", "\t", none },
        .{ loaded, "/skill missing", "\r", "Tab completes skill name in /skill" },
        .{ loaded, "/skill missing", "\t", "no completion" },
        .{ loaded, "/branch 分支", "\r", branch },
        .{ loaded, "/branch " ++ @as([97]u8, @splat('x')), "\r", branch },
        .{ loaded, "/branch next nan", "\r", branch },
        .{ loaded, "/clear now", "\r", "Invalid control; see /help" },
    }) |case| {
        s.skills = case[0];
        try s.editor.set(s.a, case[1]);
        try s.decoder.feed(&s, case[2]);
        try t.expectEqualStrings(case[3], s.view.hint.items);
        try t.expectEqualStrings(case[1], s.editor.bytes.items);
        try t.expect(r.queue.popCommandMatching(t.io, .all) == null);
    }
    // A row too short for the notice cuts it, also beside a long error.
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    const a = frame.allocator();
    for ([_]struct { []const []const u8, []const u8, u16, []const u8, []const u8 }{
        .{ &.{}, "/skill missing", 50, none[0..49] ++ "…", " · " ++ none[0..21] ++ "…" },
        .{ loaded, "/branch 分支", 60, branch[0..59] ++ "…", " · " ++ branch[0..26] ++ "…" },
    }) |case| {
        s.skills = case[0];
        try s.editor.set(s.a, case[1]);
        try s.decoder.feed(&s, "\r");
        const w = try Frame.sheet(a, case[2], 1);
        s.view.status = .idle;
        try chrome.statusLine(&s.view, a, w, 0, 0, .{}, .{});
        try t.expectEqualStrings(case[3], try screenRow(a, w, 0));
        s.view.status = .@"error";
        try @TypeOf(s.view).put(s.a, &s.view.problem, "the gateway closed the connection before it sent the whole answer");
        w.clear();
        try chrome.statusLine(&s.view, a, w, 0, 0, .{}, .{});
        const row = try screenRow(a, w, 0);
        try t.expect(std.mem.startsWith(u8, row, "▲ error the gateway") and std.mem.endsWith(u8, row, case[4]));
    }
    // An error stays whole while ten columns are left, after any count on the row.
    try @TypeOf(s.view).put(s.a, &s.view.problem, "authentication failed: expired token");
    const whole = "▲ error authentication failed: expired token · ";
    const shared = "▲ error authentication fail… · ";
    for ([_]struct { u16, u16, []const u8 }{
        .{ 100, 0, whole ++ branch[0..52] ++ "…" },
        .{ 60, 0, whole ++ branch[0..12] ++ "…" },
        .{ 57, 0, whole ++ branch[0..9] ++ "…" },
        .{ 56, 0, shared ++ branch[0..24] ++ "…" },
        .{ 57, 2, shared ++ "bg 2 · " ++ branch[0..18] ++ "…" },
    }) |case| {
        const w = try Frame.sheet(a, case[0], 1);
        try chrome.statusLine(&s.view, a, w, 0, 0, .{ .count = case[1] }, .{});
        try t.expectEqualStrings(case[2], try screenRow(a, w, 0));
    }
}

test "same packet Enter Alt-Up targets the submitted skill; a key paste or modal can revoke the loan" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.worker = .{ .any_future = null, .result = {} }; // explicitly step the owner between byte packets
    try s.decoder.feed(&s, "A\r  /skill sample  \r" ++ alt_up ++ "\x1b[1;3:2A");
    try t.expect(s.request == 1 and r.steered == 0 and r.queue.len == 3);
    try s.decoder.feed(&s, "\x1b[Z");
    try t.expect(s.loan != null);
    try r.drainCommands();
    try t.expect(r.steered == 1 and s.view.steering.len == 1);
    try s.decoder.feed(&s, "!"); // acknowledgement won: publish the edit before this key
    try t.expectEqualStrings("  /skill sample  !", s.editor.bytes.items);
    try t.expect(s.editor.cursor == s.editor.bytes.items.len and s.editor.history.items.len == 2);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up ++ "X");
    try r.drainCommands();
    try t.expectEqualStrings("X", s.editor.bytes.items);
    try t.expect(r.steered == 1 and s.received == 0);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up ++ "\x1b[200~");
    try r.drainCommands();
    try s.decoder.feed(&s, "p\x1b[201~");
    try t.expectEqualStrings("p", s.editor.bytes.items);
    try t.expect(r.steered == 1 and s.received == 0);
    s.editor.clear(s.a);
    try r.post(.{ .inspect = .tree });
    try s.decoder.feed(&s, alt_up);
    try r.drainCommands();
    try t.expect(s.overlay != null and r.steered == 1 and s.received == 0);
    try s.decoder.feed(&s, "q" ++ alt_up ++ "z" ++ "\x7f" ++ alt_up);
    try r.drainCommands();
    try s.decoder.feed(&s, "!");
    try t.expectEqualStrings("A!", s.editor.bytes.items);
    try t.expect(r.steered == 0 and s.editor.history.items.len == 2);
    s.worker = null;
}

test "steering reservations protect full drafts and oversize skill expansion without moving the tail" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.worker = .{ .any_future = null, .result = {} };
    for (0..16) |_| try s.decoder.feed(&s, "x\r");
    const tail = r.mail().tail;
    try s.decoder.feed(&s, "draft\r");
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try t.expectEqual(16, r.queue.len);
    try r.post(.cancel);
    s.worker = null;
    try r.drainCommands();
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try t.expect(r.held and r.steered == 16 and s.editor.cursor == 5);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up);
    try t.expectEqualStrings("x", s.editor.bytes.items);
    const last = r.mail().tail;
    try t.expect(last == tail - 1);
    const huge = try s.a.alloc(u8, 65537);
    defer s.a.free(huge);
    @memset(huge, 'a');
    @memcpy(huge[0..4], "big ");
    s.skills = &.{huge};
    try s.editor.set(s.a, "/skill big");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("/skill big", s.editor.bytes.items);
    try t.expectError(error.MessageTooLong, r.post(.{ .steer = huge }));
    try t.expect(r.mail().tail == last and r.steered == 15 and r.held);
    try s.editor.set(s.a, huge[0..65536]);
    try s.decoder.feed(&s, "\r" ++ alt_up);
    try t.expectEqualStrings(huge[0..65536], s.editor.bytes.items);
    try t.expect(r.steered == 15 and !r.held);
}

test "/bg cancel all leaves one stop cell per task, including those beyond the dock" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    const jobs: [6][]const u8 = @splat("exec sleep 60");
    try rt.testWatches(&r, &jobs);
    try t.expectEqual(2, s.view.hidden_tasks);
    try t.expect(try Worker.ctl(&s, .{ .bg = .all }));
    try r.shutdownBackground();
    var stops: usize = 0;
    for (s.view.blocks.items) |b| if (b.kind == .stop) {
        try t.expectEqual(.stopped, b.stop);
        stops += 1;
    };
    try t.expectEqual(jobs.len, stops);
    try t.expectEqual(0, s.view.stopping.count());
}

test "interactive cancellation parks drafts across endTurn resize and background completion until explicit input" {
    const t = std.testing;
    for ([_][]const u8{ "\x03", "\x1b" }) |cancel| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer Worker.stop(&s);
        r.observer = Worker.observer(&s);
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, "A\rB\rdraft");
        try s.decoder.feed(&s, cancel);
        try s.decoder.expire(&s);
        s.finished.store(true, .release);
        try Worker.endTurn(&s);
        try t.expect(s.worker == null and r.held and s.view.steering.held and s.view.queued == 2);
        try t.expectEqualStrings("draft", s.editor.bytes.items);
        try t.expectEqual(5, s.editor.cursor);
        try rt.testWatches(&r, &.{"true"});
        r.slots.get(0).?.awaitWorker();
        Worker.resized(&s);
        try Worker.endTurn(&s);
        try Worker.endTurn(&s);
        try t.expect(r.session.meta.pending_bg.len == 0 and r.session.meta.auto_used == 0 and !r.armed);
        try t.expectEqualStrings("draft", s.editor.bytes.items);
        try Commands.submit(&s, " \t");
        try Commands.submit(&s, "/retry off");
        try Worker.endTurn(&s);
        try t.expect(s.worker == null and r.held and s.view.steering.held);
        try s.decoder.feed(&s, "C\r");
        try t.expect(r.steered == 3 and !r.held and !s.view.steering.held);
        for (r.steering[0..3], [_][]const u8{ "A", "B", "C" }) |item, want| try t.expectEqualStrings(want, item.text);
        try t.expect(try Worker.ctl(&s, .cancel));
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("C", s.editor.bytes.items);
        s.editor.clear(s.a);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("B", s.editor.bytes.items);
        try t.expect(r.held and !r.armed);
        s.editor.clear(s.a);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("A", s.editor.bytes.items);
        try t.expect(!r.held and !r.armed and r.steered == 0 and s.view.steering.len == 0);
    }
}

test "hard input fences clear queued projection mail and outstanding recalls before ack or exit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    r.observer = Worker.observer(&s);
    try t.expect(try Worker.ctl(&s, .{ .steer = "unknown" }));
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const g = try r.session.begin(ar.allocator(), .human);
    try r.session.markIntent(g, .{ .call_id = "unsettled" });
    r.session.releaseGuard(g);
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, alt_up);
    try t.expectError(error.EffectsUnknown, r.run(.human, null));
    try t.expect(s.loan == null and s.view.queued == 0 and r.mail().tail == 0);
    s.worker = null;
    try t.expect(try Worker.ctl(&s, .ack_effects));
    try t.expect(try Worker.ctl(&s, .{ .steer = "missing credential" }));
    try t.expectError(error.MissingCredential, r.run(.human, null));
    try t.expect(s.view.queued == 0 and s.view.steering.len == 0 and r.steered == 0);
    try t.expect(try Worker.ctl(&s, .{ .steer = "unusable" }));
    r.session.usable = false;
    try Worker.endTurn(&s);
    try t.expect(r.steered == 0 and s.view.steering.len == 0);
    r.session.usable = true;
    try t.expect(try Worker.ctl(&s, .{ .steer = "exit" }));
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "late\r" ++ alt_up);
    s.quitting = true;
    s.shutdown();
    try t.expect(r.steered == 0 and s.view.queued == 0 and s.loan == null and r.mail().tail == 0);
}

test "ordered controls preserve later Alt-Up loans but not superseded tail IDs" {
    const t = std.testing;
    for ([_][]const u8{ "old\r/segment\rC\r", "\x03C\r", "A\r\x03", "old\r/clear\rC\r", "old\r/rewind root\rC\r", "old\r/branch next\rC\r" }, 0..) |packet, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer Worker.stop(&s);
        r.observer = Worker.observer(&s);
        // Hold the owner until the entire read (including the loan) is posted.
        s.worker = .{ .any_future = null, .result = {} };
        var buf: [96]u8 = undefined;
        try s.decoder.feed(&s, try std.fmt.bufPrint(&buf, "{s}" ++ alt_up, .{packet}));
        try t.expect(s.loan != null);
        s.finished.store(true, .release);
        try t.expect(try Worker.joinFinished(&s));
        try t.expect(r.steered == 0 and !r.held and s.received == 1 and s.loan == null);
        try Worker.endTurn(&s);
        try t.expect(s.worker == null and !r.mail().work);
        try s.decoder.feed(&s, "!");
        try t.expectEqualStrings(if (i == 2) "A!" else "C!", s.editor.bytes.items);
        try t.expectEqual(0, s.received);

        s.editor.clear(s.a);
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, "old\r/segment\r" ++ alt_up);
        try r.post(.{ .steer = "new" });
        try t.expect(try Worker.joinFinished(&s));
        try t.expect(s.loan == null and s.received == 0 and r.steered == 1);
        try t.expectEqualStrings("new", r.steering[0].text);
    }
}

test "wake before tty drains rejected controls without ghost drafts or reversed FIFO" {
    const t = std.testing;
    const Trace = struct {
        users: [2]u8 = @splat(0),
        n: usize = 0,
        attempts: usize = 0,

        fn record(ptr: *anyopaque, e: rt.Report) !void {
            const trace: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                if (trace.n < trace.users.len and e.user.len == 1) trace.users[trace.n] = e.user[0];
                trace.n += 1;
            }
            if (e == .connecting) {
                trace.attempts += 1;
                return error.StopBeforeTransport;
            }
        }
    };
    for ([_][]const u8{ "A\r\x03/rewind 999\r/rewind 998\r", "/rewind 999\rB\r", "/bg\rB\r" }, 0..) |packet, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var opts = edit_opts;
        opts.identity.role = .agent; // /bg is a recoverable TaskUnavailable
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        var trace: Trace = .{};
        var s = testApp(&r);
        defer s.view.deinit();
        defer Worker.stop(&s);
        r.observer = Worker.observer(&s);
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, packet);
        s.finished.store(true, .release);
        if (i == 1) {
            // Exercise the direct-send guard independently of App.drain's retry:
            // the owner returned an error with B still only in the mailbox.
            s.worker.?.await(t.io);
            s.worker = null;
            try t.expectError(error.NotCommittedBoundary, r.drainCommands());
            try t.expect(r.steered == 0 and r.mail().tail != 0);
        } else {
            // Same order as loop when both descriptors are readable. No intervening endTurn.
            _ = try Worker.joinFinished(&s);
        }
        try s.decoder.feed(&s, "C\r");
        try t.expect(s.worker == null and s.editor.bytes.items.len == 0 and s.editor.cursor == 0);
        try t.expectEqualStrings("C", s.editor.history.items[s.editor.history.items.len - 1]);
        try t.expect(r.steered == 2 and !r.held and !r.mail().work);
        try s.decoder.feed(&s, "\r"); // empty Enter must not duplicate C
        r.opts.link.key = "fixture";
        r.observer = .{ .ptr = &trace, .receive = Trace.record };
        try Worker.endTurn(&s);
        s.worker.?.await(t.io);
        try t.expect(try Worker.joinFinished(&s));
        try Worker.endTurn(&s);
        try t.expect(s.worker == null and trace.attempts == 1 and trace.n == 2);
        try t.expectEqualStrings(if (i == 0) "AC" else "BC", &trace.users);
        try t.expectEqual(0, r.mail().tail);
    }
}

test "unusable worker without a terminal report stops the TUI frame clock on join" {
    const t = std.testing;
    const Fault = struct {
        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const app: *App = @ptrCast(@alignCast(ptr));
            if (e == .connecting) {
                app.engine.session.usable = false;
                return error.ReopenRequired;
            }
            try Worker.observe(ptr, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var opts = edit_opts;
    opts.link.key = "fixture";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.tty = &tty;
    s.terminal = &vx;
    r.observer = Worker.observer(&s);
    r.observer.receive = Fault.receive;
    try Worker.startTurn(&s, .human, "fail before transport", &.{});
    s.worker.?.await(t.io);
    try t.expect(!r.session.usable and s.view.status == .working);
    try Worker.endTurn(&s);
    try t.expectEqual(@as(i32, -1), try s.draw(&frame));
    try t.expect(s.worker == null and s.view.status == .@"error");
}

test "overlays take the alternate screen in draw: a replaced overlay stays there; closing restores mouse, pointer and region" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var engine: rt = undefined;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 12, 40, 2);
    try projection.update(&app.view, .{ .user = "hi" });
    try Frame.paint(&app, a, &out.writer, 12, 40, null);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse);
    const h = app.region.height();
    out.clearRetainingCapacity();
    app.overlay = overlays.transcript(&app.view);
    try Frame.paint(&app, a, &out.writer, 12, 40, null);
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    try t.expect(std.mem.find(u8, out.written(), v.ctlseqs.smcup) != null);
    // Replacing the overlay inside one event (logs → pager) keeps the alternate screen.
    app.closeOverlay();
    app.overlay = overlays.transcript(&app.view);
    vx.setMouseShape(.pointer);
    out.clearRetainingCapacity();
    try Frame.paint(&app, a, &out.writer, 12, 40, null);
    try t.expect(std.mem.find(u8, out.written(), v.ctlseqs.rmcup) == null);
    app.closeOverlay();
    out.clearRetainingCapacity();
    try Frame.paint(&app, a, &out.writer, 12, 40, null);
    const bytes = out.written();
    const reset = std.mem.find(u8, bytes, v.ctlseqs.mouse_reset).?;
    const pointer = std.mem.find(u8, bytes, "\x1b]22;default\x1b\\").?;
    const leave = std.mem.find(u8, bytes, v.ctlseqs.rmcup).?;
    try t.expect(reset < leave and pointer < leave);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse and vx.screen_last.mouse_shape == .default);
    try t.expectEqual(h, vx.screen.height);
    try t.expect(vx.state.cursor.row < h);
}

test "viewer mouse: the wheel scrolls, double and triple clicks copy a word and a line, a drag copies on release" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 16, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 16, .height = 7, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try projection.update(&s.view, .{ .user = "first word\nb\nc\nd\ne\nf" });
    // The main view has no mouse: reporting is off and events are ignored.
    try s.decoder.feed(&s, "\x1b[<0;4;3M\x1b[<0;4;3m");
    try t.expect(s.view.pending.items.len == 0);
    s.overlay = overlays.transcript(&s.view);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("f", win.readCell(2, 5).?.char.grapheme);
    try s.decoder.feed(&s, "\x1b[<64;4;3M");
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("f", win.readCell(2, 2).?.char.grapheme); // "❯ first word"
    const click = "\x1b[<0;4;3M\x1b[<0;4;3m";
    try s.decoder.feed(&s, click);
    try t.expect(s.view.pending.items.len == 0);
    for ([_][]const u8{ "first", "first word" }) |text| {
        try s.decoder.feed(&s, click);
        try t.expectEqualStrings(try proto.clipboard(a, text), s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
    try s.decoder.feed(&s, "\x1b[<0;3;3M\x1b[<32;9;3M");
    try t.expect(s.view.pending.items.len == 0);
    try s.decoder.feed(&s, "\x1b[<0;9;3m");
    try t.expectEqualStrings(try proto.clipboard(a, "first w"), s.view.pending.items);
    try t.expectEqualStrings("copied 7 chars", s.view.feedback.items);
}

test "viewer drag copies every output row of a call the main view folds" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 30, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 30, .height = 16, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    const out = "o1\no2\no3\no4\no5\no6\no7\n";
    try projection.update(&s.view, .{ .user = "go" });
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "seq" } } });
    try projection.update(&s.view, .{ .tool_started = "x" });
    try projection.update(&s.view, .{ .tool_summary = .{ .id = "x", .output = out, .code = 0, .failed = false, .bytes = out.len, .ms = 1 } });
    // The main view first shows the call compact in the live area, then commits it folded.
    try chrome.render(&s.view, a, try Frame.sheet(a, 30, 16), &s.editor);
    try projection.update(&s.view, .{ .published = @fromBackingInt(1) });
    _ = try history.commitInto(&s.view, a, try Frame.sheet(a, 29, 16));
    try chrome.render(&s.view, a, try Frame.sheet(a, 30, 16), &s.editor);
    s.overlay = overlays.transcript(&s.view);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    var first: u16 = 0;
    var last: u16 = 0;
    for (0..16) |y| {
        const row = try screenRow(a, win, @intCast(y));
        if (std.mem.find(u8, row, "❯ go") != null) first = @intCast(y + 1);
        if (std.mem.find(u8, row, "o7") != null) last = @intCast(y + 1);
    }
    try t.expect(first != 0 and last != 0);
    try s.decoder.feed(&s, try std.fmt.allocPrint(a, "\x1b[<0;1;{d}M\x1b[<32;30;{d}M\x1b[<0;30;{d}m", .{ first, last, last }));
    try t.expectEqualStrings(try proto.clipboard(a, "go\nseq\no1\no2\no3\no4\no5\no6\no7"), s.view.pending.items);
}

pub fn screenRow(a: A, w: v.Window, y: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try out.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn tailText(a: A, r: *const Region) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.tail.items) |row| {
        var line: std.ArrayList(u8) = .empty;
        for (row.cells) |cell| try line.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        try out.print(a, "{s}\n", .{std.mem.trimEnd(u8, line.items, " ")});
    }
    return out.items;
}

test "real layout commits published cells once and paints the live chrome on the last rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try projection.update(&app.view, .{ .status = .{ .working = .{} } });
    try projection.update(&app.view, .{ .user = "request" });
    try projection.update(&app.view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo hello" } } });
    try projection.update(&app.view, .{ .tool_started = "x" });
    try projection.update(&app.view, .{ .tool_preview = .{ .id = "x", .text = "live tail", .total = 9 } });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    try t.expectEqual(0, app.region.tail.items.len);
    const win = vx.window();
    try t.expectEqual(14, win.height);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 13), "◆ Hanu  m · low"));
    try t.expectEqualStrings("❯ Queue another message…", try screenRow(a, win, 11));
    const status = try screenRow(a, win, 9);
    try t.expect(std.mem.find(u8, status, "echo hello") == null and std.mem.endsWith(u8, status, " · Esc to interrupt"));
    try t.expectEqualStrings("❯ request", try screenRow(a, win, 0));
    try t.expectEqualStrings("● Running 1 shell command… (Ctrl+O to expand)", try screenRow(a, win, 2));
    try t.expectEqualStrings("  ⎿  $ echo hello", try screenRow(a, win, 3));
    for (4..9) |y| try t.expectEqualStrings("", try screenRow(a, win, @intCast(y)));
    try projection.update(&app.view, .{ .tool_summary = .{ .id = "x", .output = "hello\n", .code = 0, .failed = false, .bytes = 6, .ms = 3 } });
    try projection.update(&app.view, .{ .published = @fromBackingInt(1) });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    try t.expectEqual(2, app.region.tail.items.len);
    try t.expectEqualStrings("● Running 1 shell command… (Ctrl+O to expand)", try screenRow(a, win, 2));
    try t.expectEqualStrings("  ⎿  $ echo hello", try screenRow(a, win, 3));
    for (4..9) |y| try t.expectEqualStrings("", try screenRow(a, win, @intCast(y)));
    try projection.update(&app.view, .{ .answer = "done." });
    try projection.update(&app.view, .{ .status = .{ .done = .{} } });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    const committed = try tailText(a, &app.region);
    try t.expect(std.mem.startsWith(u8, committed, "❯ request\n\n● Bash(echo hello)\n  ⎿  hello\n\n◆ done.\n\n"));
    try t.expectEqual(1, std.mem.count(u8, committed, "◆ done."));
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    try t.expectEqualStrings(committed, try tailText(a, &app.region));
    // The notice overflows the screen even before reserving the live rows.
    // Each scroll starts with a style reset, carriage return and newline.
    _ = try app.view.block(.background, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight", false);
    out.clearRetainingCapacity();
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    try t.expectEqual(1, std.mem.count(u8, out.written(), v.ctlseqs.sgr_reset ++ "\r\n"));
    try t.expectEqual(app.view.ui.live_top, app.region.tail.items.len);
    // Narrow and short terminals keep the composer and never fail.
    for ([_]u16{ 1, 2, 3, 5, 9, 16, 31, 32, 80, 160 }) |cols| {
        try Frame.paint(&app, a, &out.writer, @min(12, cols), cols, null);
        try t.expect(vx.state.cursor.row < app.region.height());
    }
}

test "a width change or a shorter screen reprints the transcript in one frame; a taller one does not" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try projection.update(&app.view, .{ .status = .{ .working = .{} } });
    try projection.update(&app.view, .{ .user = "request" });
    try projection.update(&app.view, .{ .published = @fromBackingInt(1) });
    try projection.update(&app.view, .{ .answer = "done and dusted, then laid out again at every width the terminal takes" });
    try projection.update(&app.view, .{ .status = .{ .done = .{} } });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    const wide = try tailText(a, &app.region);
    try t.expect(std.mem.find(u8, wide, "❯ request") != null);
    // The same size, or a taller screen with a caret: no erase.
    out.clearRetainingCapacity();
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    const caret = app.region.origin + vx.state.cursor.row;
    try Frame.paint(&app, a, &out.writer, 16, 60, .{ caret, 0 });
    try t.expect(std.mem.find(u8, out.written(), "\x1b[2J") == null and std.mem.find(u8, out.written(), "\x1b[3J") == null);
    for ([_][2]u16{ .{ 16, 40 }, .{ 10, 40 }, .{ 11, 40 } }) |size| {
        out.clearRetainingCapacity();
        // A taller screen without a caret cannot find the region either.
        try Frame.paint(&app, a, &out.writer, size[0], size[1], null);
        const bytes = out.written();
        // Erase screen, erase scrollback, home, the rows, the live area.
        var at: usize = 0;
        for ([_][]const u8{ v.ctlseqs.sync_set, "\x1b[2J", "\x1b[3J", v.ctlseqs.home, "request", "dusted", "Message", v.ctlseqs.sync_reset }) |part| {
            at += std.mem.find(u8, bytes[at..], part) orelse return error.TestUnexpectedResult;
        }
        try t.expect(std.mem.startsWith(u8, bytes, v.ctlseqs.sync_set));
        try t.expectEqual(1, std.mem.count(u8, bytes, "\x1b[2J"));
        try t.expectEqual(1, std.mem.count(u8, bytes, "request"));
        try t.expectEqual(0, app.region.origin);
        try t.expect(!history.committing(&app.view));
    }
}

test "exit after a resize behind an overlay reprints at the terminal's size" {
    const t = std.testing;
    if (comptime @hasField(v.Tty, "tty_writer")) {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        var tty = try v.Tty.init(t.io, &.{});
        defer tty.deinit();
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, tty.writer());
        var app = testApp(undefined);
        defer app.view.deinit();
        defer app.region.deinit();
        defer app.closeOverlay();
        app.terminal = &vx;
        app.tty = &tty;
        const w = tty.writer();
        try app.region.start(&vx, w, 14, 60, 0);
        try projection.update(&app.view, .{ .status = .{ .working = .{} } });
        try projection.update(&app.view, .{ .user = "request" });
        try projection.update(&app.view, .{ .published = @fromBackingInt(1) });
        try projection.update(&app.view, .{ .answer = "done." });
        try projection.update(&app.view, .{ .status = .{ .done = .{} } });
        try Frame.paint(&app, a, w, 14, 60, null);
        app.overlay = overlays.transcript(&app.view);
        try Frame.paint(&app, a, w, 14, 60, null);
        // The terminal takes the test tty's 40x80 while the viewer is open, which
        // closes; Hanu quits before another frame.
        try Frame.paint(&app, a, w, 40, 80, null);
        app.closeOverlay();
        tty.tty_writer.clearRetainingCapacity();
        Frame.finishScreen(&app);
        try t.expectEqual(80, app.region.cols);
        try t.expect(std.mem.find(u8, tty.tty_writer.written(), "\x1b[3J") != null);
        try t.expectEqual(1, std.mem.count(u8, try tailText(a, &app.region), "request"));
    } else return error.SkipZigTest;
}

test "keys read while waiting for the caret keep their Escape deadline" {
    const t = std.testing;
    if (comptime @hasField(v.Tty, "pipe_write")) {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var env = std.process.Environ.Map.init(ar.allocator());
        var tty = try v.Tty.init(t.io, &.{});
        defer tty.deinit();
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, tty.writer());
        var app = testApp(undefined);
        defer app.view.deinit();
        defer app.region.deinit();
        app.terminal = &vx;
        app.tty = &tty;
        app.held = true;
        // The caret report, then the first byte of an arrow key.
        const bytes = "\x1b[5;1R\x1b";
        _ = std.os.linux.write(tty.pipe_write, bytes, bytes.len);
        const before = Io.Clock.awake.now(t.io).toMilliseconds();
        try t.expect(try app.awaitCaret(200) != null);
        try t.expectEqual(1, app.decoder.len);
        try t.expect(app.esc_at > before);
        // Without a report the wait outlasts that deadline: Escape was a key.
        try t.expect(try app.awaitCaret(200) == null);
        try t.expectEqual(0, app.decoder.len);
    } else return error.SkipZigTest;
}

test "exit commits the cells published while the viewer was open, once" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try projection.update(&app.view, .{ .status = .{ .working = .{} } });
    try projection.update(&app.view, .{ .user = "request" });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    app.overlay = overlays.transcript(&app.view);
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    // The turn ends behind the viewer; it closes and Hanu quits before another frame.
    try projection.update(&app.view, .{ .published = @fromBackingInt(1) });
    try projection.update(&app.view, .{ .answer = "done." });
    try projection.update(&app.view, .{ .status = .{ .done = .{} } });
    try Frame.paint(&app, a, &out.writer, 14, 60, null);
    app.closeOverlay();
    try Frame.finishTo(&app, &out.writer, 14, 60);
    const committed = try tailText(a, &app.region);
    try t.expectEqual(1, std.mem.count(u8, committed, "❯ request"));
    try t.expectEqual(1, std.mem.count(u8, committed, "◆ done."));
    try t.expect(!history.committing(&app.view));
}

/// One finished turn, `hi` and `done.`, ready to commit.
fn publishTurn(view: *View) !void {
    try projection.update(view, .{ .status = .{ .working = .{} } });
    try projection.update(view, .{ .user = "hi" });
    try projection.update(view, .{ .published = @fromBackingInt(1) });
    try projection.update(view, .{ .answer = "done." });
    try projection.update(view, .{ .status = .{ .done = .{} } });
}

/// A test terminal whose output stays readable on every platform: TestTty
/// discards it outside Linux. Put `saved` back before the TestTty goes.
fn capture(tty: *v.Tty, buffer: []u8) Io.Writer {
    const saved = tty.writer().*;
    tty.writer().* = .fixed(buffer);
    return saved;
}

test "release hands the terminal back once, from an overlay; acquire turns its modes on again" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    app.tty = &tty;
    app.held = true;
    const w = tty.writer();
    try vx.setBracketedPaste(w, true);
    try app.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&app.view);
    app.overlay = overlays.transcript(&app.view);
    try Frame.paint(&app, a, w, 40, 80, null);
    vx.screen_last.mouse_shape = .pointer; // as sent over a link
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    const from = w.end;
    Terminal.release(&app);
    const bytes = w.buffered()[from..];
    for ([_][]const u8{ v.ctlseqs.mouse_reset, "\x1b]22;default\x1b\\", v.ctlseqs.bp_reset, v.ctlseqs.rmcup, proto.clear }) |seq| {
        if (std.mem.find(u8, bytes, seq) == null) {
            std.debug.print("missing {f}\n", .{std.ascii.hexEscape(seq, .upper)});
            return error.TestExpectedEqual;
        }
    }
    try t.expect(!app.held and !vx.state.alt_screen and !vx.state.mouse and !vx.state.bracketed_paste);
    // The committed row stays on the primary screen; the overlay waits for `fg`.
    try t.expectEqual(1, std.mem.count(u8, try tailText(a, &app.region), "hi"));
    try t.expect(app.overlay != null);
    const end = w.end;
    Terminal.release(&app);
    try t.expectEqual(end, w.end);
    try Terminal.acquire(&app);
    try t.expect(app.held and vx.state.bracketed_paste);
    try t.expect(std.mem.find(u8, w.buffered()[end..], v.ctlseqs.bp_set) != null);
}

test "shutdown hands the terminal back before it joins the worker, then prints what the join published" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 64 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    try s.region.start(&vx, tty.writer(), 40, 80, 0);
    const MockWorker = struct {
        // A turn that ends only once shutdown has begun, as a Bash call being reaped.
        fn run(app: *App, held: *?bool) void {
            while (!app.engine.exiting.load(.acquire)) app.io.sleep(.fromMilliseconds(1), .awake) catch {};
            held.* = app.held;
            // The cancellation's receipt, published while shutdown joins.
            app.view.mutex.lockUncancelable(app.io);
            defer app.view.mutex.unlock(app.io);
            projection.update(&app.view, .{ .interrupted = .{ .action = .cancel, .calls = &.{} } }) catch {};
        }
    };
    var seen: ?bool = null;
    s.worker = try t.io.concurrent(MockWorker.run, .{ &s, &seen });
    s.shutdown();
    try t.expectEqual(@as(?bool, false), seen);
    // It follows the handback as plain lines, while Hanu owns the terminal.
    try t.expect(Terminal.owns(&s));
    Frame.printLate(&s);
    const out = tty.writer().buffered();
    const back = std.mem.find(u8, out, proto.clear) orelse return error.TestExpectedEqual;
    const late = out[back..];
    try t.expect(std.mem.find(u8, late, "Interrupted (/cancel)\n") != null);
    try t.expect(std.mem.find(u8, late, "\x1b[") == null);
}

test "SIGTERM ends the caret wait and the main loop before any join or terminal read" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var env = std.process.Environ.Map.init(ar.allocator());
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    // A finished worker the wake would otherwise join.
    s.worker = .{ .any_future = null, .result = {} };
    s.finished.store(true, .release);
    try posix.raise(.TERM);
    const before = Io.Clock.awake.now(t.io).toMilliseconds();
    try t.expect(try s.awaitCaret(5000) == null);
    try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - before < 1000);
    try t.expect(s.quitting and s.worker != null and !Signals.exit.load(.acquire));
    // The main loop: the terminal is at end of input, so a loop that read it
    // first would return without quitting.
    s.quitting = false;
    s.finished.store(false, .release);
    s.repaint = false;
    _ = std.os.linux.close(tty.pipe_write);
    tty.pipe_write = -1;
    try posix.raise(.HUP);
    try s.loop();
    try t.expect(s.quitting and !Signals.exit.load(.acquire));
}

test "Ctrl+Z suspends from an open overlay, never from a paste; fg starts a new region at the caret" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    // The test process must not stop: the default action of SIGTSTP is ignored here.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    try s.region.start(&vx, tty.writer(), 40, 80, 0);
    try publishTurn(&s.view);
    try Frame.paint(&s, a, tty.writer(), 40, 80, null);
    s.overlay = overlays.transcript(&s.view);
    try Frame.paint(&s, a, tty.writer(), 40, 80, null);
    // The decoder drops control bytes inside a paste; a key marked pasted never suspends either.
    try s.decoder.feed(&s, "\x1b[200~\x1a\x1b[201~");
    try s.event(.{ .key = .{ .k = .{ .codepoint = 'z', .mods = .{ .ctrl = true } }, .pasted = true } });
    try t.expect(s.held and vx.state.alt_screen);
    try s.decoder.feed(&s, "\x1b[<0;3;3M\x1b[<32;4;3M\x1b[<0;4;3m");
    try t.expectEqualStrings(try proto.clipboard(a, "hi"), s.view.pending.items);
    s.view.pending.clearRetainingCapacity();
    // Handback must also commit a cell that arrived behind the viewer.
    _ = try s.view.block(.effects, "later", false);
    try s.decoder.feed(&s, "\x1a");
    try t.expect(!s.held and !vx.state.alt_screen and s.overlay != null);
    try t.expect(s.region.tail.items.len != 0);
    if (comptime !@hasField(v.Tty, "pipe_write")) return;
    // fg: the caret is below what the shell printed; the region starts there with no old rows.
    const reply = "\x1b[9;1R";
    _ = std.os.linux.write(tty.pipe_write, reply, reply.len);
    try Terminal.reacquire(&s);
    try t.expect(s.held and s.repaint and s.region.origin == 8 and s.region.tail.items.len == 0);
    try Frame.paint(&s, a, tty.writer(), 40, 80, null);
    s.view.pending.clearRetainingCapacity();
    try s.decoder.feed(&s, "y");
    try t.expectEqualStrings(try proto.clipboard(a, "hi"), s.view.pending.items);
}

test "Ctrl+Z ends decoding: a mode reply read in the same chunk changes nothing in the background" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    const from = w.end;
    // Ctrl+Z, then the kitty keyboard reply and a key, in one read.
    try s.decoder.feed(&s, "\x1a\x1b[?1ux");
    try t.expect(!s.held and !vx.caps.kitty_keyboard and !vx.state.kitty_keyboard);
    try t.expect(std.mem.find(u8, w.buffered()[from..], "\x1b[>") == null);
    try t.expectEqual(0, s.decoder.len);
    try t.expectEqualStrings("", s.editor.bytes.items);
}

test "SIGTERM pending when the job comes back wins over a join, the reacquisition and a frame" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try Frame.paint(&s, a, w, 40, 80, null);
    Terminal.release(&s); // as Ctrl+Z does, then `fg`
    // Pending before the loop runs: no join, no raw mode, no frame.
    s.worker = .{ .any_future = null, .result = {} };
    s.finished.store(true, .release);
    try posix.raise(.TERM);
    var from = w.end;
    try s.loop();
    try t.expect(s.quitting and s.worker != null and !s.held);
    try t.expectEqual(from, w.end);
    // Arriving during fg's caret query: the old region is not painted.
    s.quitting = false;
    s.worker = null;
    s.finished.store(false, .release);
    const Late = struct {
        fn run(io: Io) void {
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            posix.raise(.TERM) catch {};
        }
    };
    var late = try t.io.concurrent(Late.run, .{t.io});
    defer late.await(t.io);
    from = w.end;
    try s.loop();
    try t.expect(s.quitting);
    const bytes = w.buffered()[from..];
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.cursor_position_request) != null);
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.sync_set) == null);
}

test "resized while stopped, then SIGTERM during fg's caret query: teardown restores the modes and paints nothing of the old region" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try Frame.paint(&s, a, w, 40, 80, null);
    Terminal.pause(&s);
    // Resized while stopped. The test terminal always reports 40x80, so the
    // region records the other size.
    s.region.rows = 30;
    s.region.cols = 60;
    const Late = struct {
        fn run(io: Io) void {
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            posix.raise(.TERM) catch {};
        }
    };
    var late = try t.io.concurrent(Late.run, .{t.io});
    defer late.await(t.io);
    // fg: the caret query gets no reply before SIGTERM.
    try s.loop();
    try t.expect(s.quitting and s.held);
    const from = w.end;
    Terminal.release(&s);
    const bytes = w.buffered()[from..];
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.bp_reset) != null);
    try t.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try t.expect(std.mem.find(u8, bytes, "done.") == null);
}

test "end of input during a frame's caret query quits as a hangup does and paints nothing" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const w = tty.writer();
    // A 30-row region on the 40-row test terminal: taller, so the frame asks for the caret.
    try s.region.start(&vx, w, 30, 80, 0);
    _ = std.os.linux.close(tty.pipe_write);
    tty.pipe_write = -1;
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    const from = w.end;
    try t.expectEqual(-1, try s.draw(&frame));
    try t.expect(s.quitting and s.hung_up);
    try t.expect(std.mem.find(u8, w.buffered()[from..], v.ctlseqs.sync_set) == null);
}

test "a panic first: release afterwards touches neither the terminal nor its descriptor" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try Frame.paint(&s, a, w, 40, 80, null);
    const was = v.tty.global_tty;
    defer v.tty.global_tty = was;
    v.tty.global_tty = tty;
    defer Handback.recovered = false;
    // A worker's panic takes the handback before the main thread's teardown.
    recover();
    const from = w.end;
    Terminal.release(&s);
    try t.expectEqual(from, w.end);
    // Still open: serve closes it, once.
    try t.expectEqual(.SUCCESS, posix.errno(posix.system.fcntl(tty.fd, posix.F.GETFD, @as(u32, 0))));
}

test "disarm waits for a handler that has taken the wake descriptor" {
    const t = std.testing;
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(fds[1]);
    // Simulate a handler preempted after it took the fd. Start the delay
    // only once disarm has withdrawn the fd, not at thread creation.
    const Handler = struct {
        fn finish(io: Io, fd: posix.fd_t) bool {
            defer _ = Signals.writing.fetchSub(1, .release);
            while (Signals.wake_fd.load(.seq_cst) == fd) std.Thread.yield() catch {};
            io.sleep(.fromMilliseconds(50), .awake) catch return false;
            return posix.system.write(fd, "x", 1) == 1;
        }
    };
    _ = Signals.writing.fetchAdd(1, .seq_cst);
    const fd = Signals.wake_fd.load(.seq_cst);
    var f = t.io.concurrent(Handler.finish, .{ t.io, fd }) catch |err| {
        _ = Signals.writing.fetchSub(1, .release);
        signals.disarm();
        return err;
    };
    signals.disarm();
    const writers_at_return = Signals.writing.load(.acquire);
    try t.expect(f.await(t.io));
    try t.expectEqual(0, writers_at_return);
}

test "a panic on another thread waits for release; on release's own thread it goes ahead" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const was = v.tty.global_tty;
    defer v.tty.global_tty = was;
    // release on this thread, halfway: the terminal is still recorded for a panic.
    Handback.lock();
    v.tty.global_tty = tty;
    const Panic = struct {
        fn run(done: *std.atomic.Value(bool)) void {
            recover();
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var f = try t.io.concurrent(Panic.run, .{&done});
    try Io.sleep(t.io, .fromMilliseconds(50), .awake);
    const early = done.load(.acquire);
    const wrote = tty.writer().end;
    // release ends: nothing is left to undo.
    v.tty.global_tty = null;
    Handback.unlock();
    f.await(t.io);
    try t.expect(!early and done.load(.acquire));
    try t.expectEqual(0, wrote);
    try t.expectEqual(0, tty.writer().end);
    // A panic inside release, on its own thread, does not wait for itself.
    Handback.lock();
    defer Handback.unlock();
    recover();
    try t.expect(v.tty.global_tty == null);
}

test "SIGHUP during the engine's last join keeps the exit line and the relaunch off" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    const Engine = struct {
        hangup: bool,
        pub fn deinit(e: *@This()) void {
            // What SIGHUP's handler leaves while the file snapshot is joined.
            if (!e.hangup) return;
            Signals.hangup.store(true, .release);
            Signals.exit.store(true, .release);
        }
    };
    var quiet: Engine = .{ .hangup = false };
    try t.expect(Terminal.stopEngine(&s, &quiet, true));
    try t.expect(!Terminal.stopEngine(&s, &quiet, false));
    var hup: Engine = .{ .hangup = true };
    defer {
        Signals.exit.store(false, .release);
        Signals.hangup.store(false, .release);
    }
    try t.expect(!Terminal.stopEngine(&s, &hup, true));
    try t.expect(s.hung_up and !Signals.exit.load(.acquire) and !Signals.hangup.load(.acquire));
}

test "a failed relaunch, an allocation included, is reported once with the session to resume" {
    const t = std.testing;
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try t.expectEqual(1, App.relaunchOrSay(failing.allocator(), t.io, "/", .{}, .{ .id = "next" }, &out.writer));
    try t.expectEqualStrings("could not relaunch: OutOfMemory · hanu --resume next\n", out.written());
}

fn seedSession(r: *rt) !void {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    _ = try r.session.commit(try r.session.begin(ar.allocator(), .human), &.{ .{ .user_message = .{ .text = r.opts.session_id } }, .{ .model_turn = .{} } }, 1);
}

test "/resume lists this directory's sessions; Enter on another ends this one and names it for run" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const other = try tmp.dir.createDirPathOpen(t.io, "sessions/other", .{});
    defer other.close(t.io);
    const held = try tmp.dir.createDirPathOpen(t.io, "sessions/held", .{});
    defer held.close(t.io);
    const away = try tmp.dir.createDirPathOpen(t.io, "sessions/away", .{});
    defer away.close(t.io);
    var pane = std.process.Environ.Map.init(t.allocator);
    defer pane.deinit();
    try pane.put("PICKER_FIXTURE_FLAG", "other");
    var opts = edit_opts;
    opts.session_id = "other";
    var done = try rt.init(t.allocator, t.io, other, &env, "/", opts, false, .{});
    try seedSession(&done);
    done.deinit();
    opts.session_id = "away";
    var elsewhere = try rt.init(t.allocator, t.io, away, &pane, "/", opts, false, .{});
    try seedSession(&elsewhere);
    elsewhere.deinit();
    opts.session_id = "held";
    var busy = try rt.init(t.allocator, t.io, held, &env, "/", opts, false, .{});
    try seedSession(&busy);
    defer busy.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    try seedSession(&r);
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    defer if (s.next) |n| n.free(s.a);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\r");
    const list = &s.overlay.?.sessions;
    try t.expectEqual(4, list.index.entries.len);
    for (list.index.entries) |e| {
        const want: Index.State = if (std.mem.eql(u8, e.id, "cur")) .current else if (std.mem.eql(u8, e.id, "held")) .busy else .free;
        try t.expectEqual(want, e.state);
    }
    try list.search("other");
    try t.expectEqualStrings("other", list.index.chosen().?.id);
    // Keys read together with Enter belong to no session: this one has ended.
    try s.decoder.feed(&s, "\r/rename departing\r");
    try t.expect(s.overlay == null and s.quitting);
    try t.expectEqualStrings("other", s.next.?.id);
    const kept = (try rt.inventory.readName(t.allocator, t.io, cur)).?;
    defer t.allocator.free(kept);
    try t.expectEqualStrings("here", kept);
}

test "/resume checks the target again on Enter: one taken or broken since the list opened stays put" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const other = try tmp.dir.createDirPathOpen(t.io, "sessions/other", .{});
    defer other.close(t.io);
    const broken = try tmp.dir.createDirPathOpen(t.io, "sessions/broken", .{});
    defer broken.close(t.io);
    const spare = try tmp.dir.createDirPathOpen(t.io, "sessions/spare", .{});
    defer spare.close(t.io);
    var opts = edit_opts;
    for ([_]struct { []const u8, Io.Dir }{ .{ "other", other }, .{ "broken", broken }, .{ "spare", spare } }) |one| {
        opts.session_id = one[0];
        var done = try rt.init(t.allocator, t.io, one[1], &env, "/", opts, false, .{});
        try seedSession(&done);
        done.deinit();
    }
    // A repeated first line: recovery refuses the journal.
    const journal = try broken.readFileAlloc(t.io, "session.jsonl", t.allocator, .unlimited);
    defer t.allocator.free(journal);
    const first = journal[0 .. std.mem.findScalar(u8, journal, '\n').? + 1];
    const twice = try std.mem.concat(t.allocator, u8, &.{ first, journal });
    defer t.allocator.free(twice);
    try broken.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = twice });
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    try seedSession(&r);
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    defer if (s.next) |n| n.free(s.a);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\r");
    try t.expectEqual(4, s.overlay.?.sessions.index.entries.len);
    // Every project, then this directory again: the broad list stays for the picker's life.
    try s.decoder.feed(&s, "\x01\x01");
    try t.expect(s.overlay.?.sessions.index.every);
    // Another Hanu takes `other` after the list was read.
    const taken = try other.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
    defer taken.close(t.io);
    for ([_]struct { []const u8, Index.State, []const u8 }{ .{ "other", .busy, "running in another process" }, .{ "broken", .damaged, "damaged" } }) |c| {
        try s.decoder.feed(&s, "\x15");
        try s.decoder.feed(&s, c[0]);
        try t.expectEqualStrings(c[0], s.overlay.?.sessions.index.chosen().?.id);
        // Keep other choices in view, including a free session.
        try s.decoder.feed(&s, "\x15e\r");
        // This session goes on, the list is read again and says why.
        try t.expect(!s.quitting and s.next == null);
        const list = &s.overlay.?.sessions;
        try t.expectEqualStrings(c[0], list.index.chosen().?.id);
        try t.expectEqualStrings("e", list.query.text());
        try t.expectEqual(c[1], list.index.chosen().?.state);
        for (list.index.entries) |e| if (std.mem.eql(u8, e.id, c[0])) try t.expectEqual(c[1], e.state);
        try t.expect(std.mem.find(u8, s.view.feedback.items, c[2]) != null);
        try t.expect(list.index.every);
        try s.decoder.feed(&s, "\r");
        try t.expect(!s.quitting and s.next == null);
    }
    try s.decoder.feed(&s, "\x15spare\x15");
    try tmp.dir.deleteTree(t.io, "sessions/spare");
    try s.decoder.feed(&s, "\r\r");
    try t.expect(!s.quitting and s.next == null);
    try t.expectEqual(Index.State.gone, s.overlay.?.sessions.index.chosen().?.state);
}

test "/resume opens no other session while a turn runs, and does once it ends" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const other = try tmp.dir.createDirPathOpen(t.io, "sessions/other", .{});
    defer other.close(t.io);
    var opts = edit_opts;
    opts.session_id = "other";
    var done = try rt.init(t.allocator, t.io, other, &env, "/", opts, false, .{});
    try seedSession(&done);
    done.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    defer if (s.next) |n| n.free(s.a);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\rother");
    // The turn starts after the list opened.
    s.worker = .{ .any_future = null, .result = {} };
    for (std.enums.values(m.Language)) |lang| {
        s.view.lang = lang;
        try s.decoder.feed(&s, "\r");
        try t.expect(!s.quitting and s.next == null);
        try t.expectEqualStrings(i18n.of(lang).tui.turn, s.view.feedback.items);
        try t.expectEqualStrings("other", s.overlay.?.sessions.index.chosen().?.id);
    }
    s.worker = null;
    // Nor while the output of a user's command waits for a message.
    try r.unsent.results.append(r.unsent.mem.allocator(), .{ .call_id = "user", .command = "true", .effective_cwd = "/", .head_tail_output = "" });
    try s.decoder.feed(&s, "\r");
    try t.expect(!s.quitting and s.next == null);
    try t.expectEqualStrings(i18n.of(s.view.lang).shell.unsent, s.view.feedback.items);
    r.unsent.clear();
    try s.decoder.feed(&s, "\r");
    try t.expect(s.quitting);
    try t.expectEqualStrings("other", s.next.?.id);
}

test "a finished cancellation keeps the panel opened since; a rewind closes it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.closeOverlay();
    try projection.restore(&s.view, &r);
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "true" } } });
    s.overlay = .{ .help = .{} };
    for ([_]m.Action{ .cancel, .rewind }) |action| {
        try Worker.observe(&s, .{ .reconciled = .{ .branch = r.session.meta.branch, .head = r.session.meta.head, .action = action } });
        try t.expectEqual(0, s.view.calls.items.len);
        try t.expectEqual(action == .cancel, s.overlay != null);
    }
}

test "the /rewind picker puts the first dropped message in an empty composer, only when idle" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.interactive = true;
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try projection.restore(&s.view, &r);
    const long: [@import("editor.zig").Editor.limit + 1]u8 = @splat('x');
    const png = "\x89PNG\r\n\x1a\n";
    const image = try m.Image.init(ar.allocator(), png);
    _ = try r.session.putBlob(png);
    var heads: [7]m.NodeId = undefined;
    for ([_][]const u8{ "first", "second\nline", "/tmp is full", "!important", &long, "look", "last" }, &heads, 0..) |text, *head, i| {
        const g = try r.session.begin(ar.allocator(), .human);
        defer r.session.releaseGuard(g);
        head.* = (try r.session.commit(g, &.{ .{ .user_message = .{ .text = text, .images = if (i == 5) &.{image} else &.{} } }, .{ .model_turn = .{} } }, 1)).head;
    }
    const tip = heads[6];
    const Case = struct { to: m.NodeId, draft: []const u8 = "", worker: enum { none, busy, finished } = .none, text: []const u8 };
    for ([_]Case{
        .{ .to = .root, .text = "first" },
        .{ .to = heads[0], .text = "second\nline" },
        .{ .to = heads[1], .text = "" },
        .{ .to = heads[2], .text = "" },
        .{ .to = heads[3], .text = "" },
        .{ .to = heads[4], .text = "" },
        .{ .to = heads[5], .text = "last" },
        .{ .to = tip, .text = "" },
        .{ .to = heads[0], .draft = "my draft", .text = "my draft" },
        .{ .to = heads[0], .worker = .busy, .text = "" },
        .{ .to = heads[0], .worker = .finished, .text = "second\nline" },
    }) |case| {
        try Worker.observe(&s, .{ .inspect = .tree });
        const tree = &s.overlay.?.tree;
        tree.picker.selected = for (tree.entries.items, 0..) |e, i| {
            if (e.id == case.to) break i;
        } else return error.NoRow;
        try s.editor.set(s.a, case.draft);
        if (case.worker != .none) s.worker = .{ .any_future = null, .result = {} };
        s.finished.store(case.worker == .finished, .release);
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings(case.text, s.editor.bytes.items);
        try t.expectEqual(s.editor.bytes.items.len, s.editor.cursor);
        s.worker = null;
        try r.drainCommands();
        try t.expectEqual(case.to, r.position().head);
        try t.expectEqual(0, r.steered);
        // From here the turns above are on another branch.
        if (case.to == .root) {
            try Worker.observe(&s, .{ .inspect = .tree });
            s.overlay.?.tree.picker.selected = s.overlay.?.tree.entries.items.len - 1;
            s.editor.clear(s.a);
            try s.decoder.feed(&s, "\r");
            try t.expectEqualStrings("", s.editor.bytes.items);
        }
        s.editor.clear(s.a);
        try r.post(.{ .rewind = tip });
        try r.drainCommands();
    }
}

test "the /resume preview follows the interface language" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    s.view.lang = .@"zh-TW";
    const preview = try PanelIO.previewView(&s);
    defer s.a.destroy(preview);
    defer preview.deinit();
    try t.expectEqual(m.Language.@"zh-TW", preview.lang);
}

test "/resume: Ctrl+R renames under the journal lock; Ctrl+A lists every project and resumes one in its launch directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(t.allocator);
    (try tmp.dir.createDirPathOpen(t.io, "work", .{})).close(t.io);
    const work = try tmp.dir.realPathFileAlloc(t.io, "work", a);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(work, &digest, .{});
    const key = std.fmt.bytesToHex(digest, .lower);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const near = try tmp.dir.createDirPathOpen(t.io, "sessions/near", .{});
    defer near.close(t.io);
    const far = try tmp.dir.createDirPathOpen(t.io, try a.print("{s}/far", .{&key}), .{});
    defer far.close(t.io);
    var opts = edit_opts;
    opts.session_id = "far";
    var other = try rt.init(t.allocator, t.io, far, &env, work, opts, false, .{});
    try seedSession(&other);
    other.deinit();
    opts.session_id = "near";
    var done = try rt.init(t.allocator, t.io, near, &env, "/", opts, false, .{});
    try seedSession(&done);
    done.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    try seedSession(&r);
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    defer if (s.next) |n| n.free(s.a);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\r");
    try t.expectEqual(2, s.overlay.?.sessions.index.entries.len);
    // Ctrl+R on `near`: written beside its journal, and shown in the list.
    try s.decoder.feed(&s, "\x12docs pass\r");
    try t.expectEqualStrings("docs pass", (try rt.inventory.readName(a, t.io, near)).?);
    try t.expectEqualStrings("docs pass", s.overlay.?.sessions.index.chosen().?.name.?);
    // Held by another Hanu since the list was read: refused and marked in use.
    {
        const taken = try near.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
        defer taken.close(t.io);
        try s.decoder.feed(&s, "\x12\x15x\r");
        try t.expect(std.mem.find(u8, s.view.feedback.items, "In use by another Hanu: not renamed") != null);
        try t.expectEqualStrings("docs pass", (try rt.inventory.readName(a, t.io, near)).?);
        try t.expectEqual(Index.State.busy, s.overlay.?.sessions.index.chosen().?.state);
    }
    try s.decoder.feed(&s, "cur\x15");
    // Ctrl+A: every project. The other project's session resumes in its own directory.
    try s.decoder.feed(&s, "\x01");
    const list = &s.overlay.?.sessions;
    try t.expectEqual(.projects, list.index.filter.range);
    try t.expectEqual(3, list.index.entries.len);
    try t.expectEqualStrings("cur", list.index.chosen().?.id);
    try s.decoder.feed(&s, "far");
    try t.expectEqualStrings("far", list.index.chosen().?.id);
    try t.expectEqualStrings(work, list.index.chosen().?.elsewhere.?);
    try s.decoder.feed(&s, "\r");
    try t.expect(s.quitting);
    try t.expectEqualStrings("far", s.next.?.id);
    try t.expectEqualStrings(work, s.next.?.dir.?);
}

test "/rename names this session under the rule hanu -n applies; alone it shows the name" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try Commands.submit(&s, "/rename");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "No name"));
    try Commands.submit(&s, "/rename  billing split ");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("billing split", try tmp.dir.readFile(t.io, rt.inventory.name_file, &buf));
    try Commands.submit(&s, "/rename");
    try t.expectEqualStrings("name: billing split", s.view.hint.items);
    // A name never starts or ends with a space, as `hanu -n` requires.
    try Commands.submit(&s, "/rename \u{a0}padded");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Name must"));
    try Commands.submit(&s, "/rename tab\there");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Name must"));
    try Commands.submit(&s, "/rename " ++ @as([65]u8, @splat('x')));
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Name must"));
    try t.expectEqualStrings("billing split", try tmp.dir.readFile(t.io, rt.inventory.name_file, &buf));
}

test "/export names its file from the launch directory, home or the root, and exit waits for the write" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    var stopped = false;
    defer if (!stopped) Worker.stop(&s);
    try tmp.dir.createDirPath(t.io, "home/work/src");
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", a);
    s.view.home_dir = home;
    s.launch_dir = try a.print("{s}/work", .{home});
    try s.view.cwd.appendSlice(t.allocator, try a.print("{s}/work/src", .{home}));
    const other = try a.print("{s}/other.md", .{try tmp.dir.realPathFileAlloc(t.io, ".", a)});
    for ([_][2][]const u8{
        .{ "/export a.md", "Exported ./src/a.md" },
        .{ "/export ~/b.md", "Exported ~/b.md" },
        .{ try a.print("/export {s}", .{other}), try a.print("Exported {s}", .{other}) },
    }) |case| {
        try Commands.submit(&s, case[0]);
        try s.exports.await(t.io);
        try t.expectEqualStrings(case[1], s.view.blocks.items[s.view.blocks.items.len - 1].doc.text.items);
    }
    var written = false;
    try s.exports.concurrent(t.io, struct {
        fn slow(done: *bool) void {
            t.io.sleep(.fromMilliseconds(50), .awake) catch return;
            done.* = true;
        }
    }.slow, .{&written});
    Worker.stop(&s);
    stopped = true;
    try t.expect(written);
}

test "slash popup: arrows select without history, Tab completes, Enter runs or accepts, Esc and /exit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    r.observer = Worker.observer(&s);
    try s.editor.remember(s.a, "older");
    // ↑ wraps to the last command instead of recalling history; ↓ wraps back.
    try s.decoder.feed(&s, "/\x1b[A");
    try t.expectEqualStrings("/", s.editor.bytes.items);
    try t.expectEqualStrings("/export", s.view.ui.slash.selection("/").?.name);
    try s.decoder.feed(&s, "\x1b[B\x1b[B");
    try t.expectEqualStrings("/rewind", s.view.ui.slash.selection("/").?.name);
    // Tab inserts the selection, and a space where an argument must follow.
    try s.decoder.feed(&s, "\t");
    try t.expectEqualStrings("/rewind", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/sk\t");
    try t.expectEqualStrings("/skill ", s.editor.bytes.items);
    try t.expect(!s.view.ui.slash.active(s.editor.bytes.items, false));
    s.editor.clear(s.a);
    // Enter accepts a command that needs an argument and waits for it.
    try s.decoder.feed(&s, "/br\r");
    try t.expectEqualStrings("/branch ", s.editor.bytes.items);
    s.editor.clear(s.a);
    // Enter on a prefix runs the selected command; on an exact name it runs that.
    try s.decoder.feed(&s, "/he\r");
    try t.expect(s.overlay.? == .help and s.editor.bytes.items.len == 0);
    s.closeOverlay();
    try s.decoder.feed(&s, "/help\r");
    try t.expect(s.overlay.? == .help);
    s.closeOverlay();
    // While busy, Esc closes the popup and keeps the turn; the next Esc on the
    // unchanged draft reaches the editor and cancels.
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "/he\x1b");
    try s.decoder.expire(&s);
    try t.expect(r.queue.popCommandMatching(t.io, .all) == null);
    try t.expectEqualStrings("/he", s.editor.bytes.items);
    try t.expect(!s.view.ui.slash.active("/he", false));
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    const ev = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
    defer ev.release(t.allocator);
    try t.expect(ev.data.command == .cancel);
    // Editing the draft opens it again; a command recalled from history does not.
    try s.decoder.feed(&s, "l");
    try t.expect(s.view.ui.slash.active("/hel", false));
    s.worker = null;
    s.editor.clear(s.a);
    try s.editor.remember(s.a, "/pager");
    try s.decoder.feed(&s, "\x1b[A");
    try t.expectEqualStrings("/pager", s.editor.bytes.items);
    try t.expect(!s.view.ui.slash.active("/pager", false));
    try s.decoder.feed(&s, "\x1b[A");
    try t.expect(!std.mem.eql(u8, "/pager", s.editor.bytes.items)); // ↑ kept browsing history
    s.editor.clear(s.a);
    // Enter on a guess only completes it; the next Enter runs the command.
    s.closeOverlay();
    try s.decoder.feed(&s, "/hlp\r");
    try t.expectEqualStrings("/help", s.editor.bytes.items);
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "\r");
    try t.expect(s.overlay.? == .help);
    s.closeOverlay();
    // Another name runs its command, typed whole or as a prefix.
    for ([_][]const u8{ "/keys\r", "/comm\r", "/KEYS\r" }) |typed| {
        try s.decoder.feed(&s, typed);
        try t.expect(s.overlay.? == .help and s.editor.bytes.items.len == 0);
        s.closeOverlay();
    }
    // With an argument too.
    try s.decoder.feed(&s, "/reasoning x\r");
    try t.expectEqualStrings(i18n.of(.en).picker.args, s.view.hint.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/fullscreen f\t");
    try t.expectEqualStrings("/tui fullscreen", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/quit\r");
    try t.expect(s.quitting);
}

test "a mistyped command sends nothing, keeps the draft and names the likely command" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    r.observer = Worker.observer(&s);
    s.skills = &.{ "deploy ships it", "architecture-review x" };
    // Busy, so anything sent would reach the queue instead of a provider.
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    for ([_][2][]const u8{
        // A swap counts once; `/confg` needs Esc, or Enter completes the popup's guess.
        .{ "/cofnig", "Unknown command: /cofnig · similar: /config" },
        .{ "/confg\x1b", "Unknown command: /confg · similar: /config" },
        .{ "/setings now", "Unknown command: /setings · similar: /config" },
        .{ "/zzz", "Unknown command: /zzz · /help" },
        .{ "/deploy", "Unknown command: /deploy · similar: /skill deploy" },
    }) |case| {
        s.editor.clear(s.a);
        try s.decoder.feed(&s, case[0]);
        try s.decoder.expire(&s);
        const draft = try t.allocator.dupe(u8, s.editor.bytes.items);
        defer t.allocator.free(draft);
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqualStrings(case[1], s.view.hint.items);
        try t.expect(r.queue.popCommandMatching(t.io, .all) == null);
    }
    // Short names allow one edit; a tie takes the first command in the registry.
    for ([_][2][]const u8{
        .{ "/xit", " · similar: /exit" },
        .{ "/tiu", " · similar: /tui" },
        .{ "/xt", " · /help" },
        .{ "/cosy", " · similar: /cost" },
        .{ "/CONFGI", " · similar: /config" },
        .{ "/a_b-9", " · /help" },
    }) |case| {
        try t.expect(try Commands.mistyped(&s, case[0]));
        try t.expect(std.mem.endsWith(u8, s.view.hint.items, case[1]));
    }
    for ([_][]const u8{ "/tmp is full", "/usr/bin is a folder", " /zzz", "/retry nonsense", "/settings", "/", "/é", "hello /zzz" }) |text|
        try t.expect(!try Commands.mistyped(&s, text));
    // Hanu was started with these: a space or another name makes no command.
    for ([_][]const u8{ " /clear", "/reset" }) |text| {
        s.initial = text;
        try s.decoder.feed(&s, "\x15");
        const queued = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
        defer queued.release(t.allocator);
        try t.expectEqualStrings(text, queued.data.command.enqueue.text);
    }
    // A command that takes no argument never becomes a message.
    for ([_][]const u8{ "/settings extra", "/QUIT now" }) |text| {
        s.editor.clear(s.a);
        try s.decoder.feed(&s, text);
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings(i18n.of(.en).chat.invalid, s.view.hint.items);
        try t.expect(!s.quitting and s.overlay == null and r.queue.popCommandMatching(t.io, .all) == null);
    }
    // Paths, a collapsed paste and anything after a space are still messages.
    for ([_][]const u8{ "/tmp is full", " /zzz", " /quit", " /reset", " /clear", " /rewind root", "\x1b[200~/reset" ++ @as([22]u8, @splat('\n')) ++ "\x1b[201~" }) |text| {
        s.editor.clear(s.a);
        try s.decoder.feed(&s, text);
        try s.decoder.feed(&s, "\r");
        const ev = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
        defer ev.release(t.allocator);
        try t.expect(ev.data.command == .enqueue);
    }
    for ([_]i18n.Language{ .@"zh-TW", .@"zh-CN" }, [_][2][]const u8{
        .{ "無此命令：/cofnig · 相近命令：/config", "無此命令：/zzz · /help" },
        .{ "无此命令：/cofnig · 相近命令：/config", "无此命令：/zzz · /help" },
    }) |lang, want| {
        s.view.lang = lang;
        for ([_][]const u8{ "/cofnig", "/zzz" }, want) |text, line| {
            try t.expect(try Commands.mistyped(&s, text));
            try t.expectEqualStrings(line, s.view.hint.items);
        }
    }
    // At 60 columns the typed word is cut, never the suggestion.
    s.view.lang = .en;
    s.editor.clear(s.a);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var screen = try v.Screen.init(ar.allocator(), .{ .cols = 60, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{ .screen = &screen, .width = 60, .height = 12, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    for ([_][2][]const u8{
        .{ "/" ++ @as([80]u8, @splat('q')), "… · /help" },
        .{ "/architecture-review", "/… · similar: /skill architecture-review" },
    }) |case| {
        try t.expect(try Commands.mistyped(&s, case[0]));
        screen.clear();
        try chrome.render(&s.view, ar.allocator(), w, &s.editor);
        var seen = false;
        for (0..12) |y| seen = seen or std.mem.endsWith(u8, try screenRow(ar.allocator(), w, @intCast(y)), case[1]);
        try t.expect(seen);
    }
}

test "the slash popup opens upward on the composer rule, capped at rows - 6; the composer and footer stay put" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    var screen = try v.Screen.init(a, .{ .cols = 72, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 72, .height = 16, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try s.editor.set(s.a, "x");
    try chrome.render(&s.view, a, win, &s.editor);
    const footer = try screenRow(a, win, 15);
    try s.editor.set(s.a, "/");
    try chrome.render(&s.view, a, win, &s.editor);
    try t.expectEqualStrings(std.mem.trimEnd(u8, footer[0..std.mem.find(u8, footer, "Enter send").?], " "), try screenRow(a, win, 15));
    try t.expectEqualStrings("❯ /", try screenRow(a, win, 13));
    // Ten rows: the list fills rows 2..11 above the rule on row 12, starting at its first group.
    // The first row carries the keys flush right.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 2), "Session ") and std.mem.endsWith(u8, try screenRow(a, win, 2), "Esc close"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 3), "❯ /clear"));
    try t.expectEqual(s.view.palette().selection_bg, win.readCell(71, 3).?.style.bg);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 6), "  /resume"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "  /ack-effects"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 11), "Model & settings"));
    try t.expectEqual(2, s.view.ui.live_top);
    // A narrower filter shrinks it to its rows.
    try s.editor.set(s.a, "/co");
    try chrome.render(&s.view, a, win, &s.editor);
    try t.expect(std.mem.endsWith(u8, try screenRow(a, win, 3), "Esc close"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 4), "❯ /context"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 5), "  /compact"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 6), "  /cost"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 7), "  /copy"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 8), "  /config"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 9), "  /resume"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "  /theme"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 11), "  /help"));
    try t.expectEqual(3, s.view.ui.live_top);
}

test "/resume: Ctrl+B takes the branch the launch directory is on now, not the one it was launched on" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    (try tmp.dir.createDirPathOpen(t.io, "work", .{})).close(t.io);
    const work = try tmp.dir.realPathFileAlloc(t.io, "work", a);
    const git = struct {
        fn run(al: A, dir: []const u8, e: *std.process.Environ.Map, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(al, &.{ "git", "-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.org" });
            try full.appendSlice(al, argv);
            const result = try std.process.run(al, t.io, .{ .argv = full.items, .environ_map = e });
            try t.expect(result.term.success());
        }
    };
    try git.run(a, work, &env, &.{ "init", "-q", "-b", "main" });
    try git.run(a, work, &env, &.{ "commit", "-q", "--allow-empty", "-m", "initial" });
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, work, opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    try seedSession(&r);
    // Launched on main; on topic now.
    try git.run(a, work, &env, &.{ "switch", "-q", "-c", "topic" });
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    s.launch_dir = work;
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\r");
    try s.git_probe.await(t.io);
    try s.decoder.feed(&s, "\x02");
    const list = &s.overlay.?.sessions;
    try t.expectEqualStrings("topic", list.index.branch);
    try t.expect(list.index.filter.branch);
    // The recorded launch still says main.
    try t.expectEqualStrings("main", list.index.entries[0].git_branch);
    try t.expectEqual(0, list.index.visible.items.len);
}

test "/resume: closing the picker never waits for its Git probe, even one that ignores SIGTERM" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    (try tmp.dir.createDirPathOpen(t.io, "bin", .{})).close(t.io);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bin/git", .data = "#!/bin/sh\ntrap '' TERM\n/bin/sleep 4\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", try tmp.dir.realPathFileAlloc(t.io, "bin", a));
    const work = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, work, opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    s.launch_dir = work;
    r.observer = Worker.observer(&s);
    const start = Io.Clock.awake.now(t.io).toMilliseconds();
    try s.decoder.feed(&s, "/resume\r");
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "/resume\r");
    try t.expect(s.overlay.? == .sessions);
    try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - start < 1000);
}

test "/resume: a Ctrl-click that arrives after the preview closed copies a live link" {
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("SSH_CONNECTION", "remote");
    var engine: rt = undefined;
    engine.base = &env;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer Worker.stop(&app);
    defer app.closeOverlay();
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, &out.writer);
    app.terminal = &vx;
    try vx.enterAltScreen(&out.writer);
    try vx.resize(a, &out.writer, .{ .rows = 12, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    const list = [_]Index.Session{ .{ .id = "me", .last_ms = 2 }, .{ .id = "other", .first = "links", .last_ms = 1 } };
    app.overlay = .{ .sessions = try Sessions.init(a, &list, .{ .current = "me", .now_ms = 2 }) };
    const picker = &app.overlay.?.sessions;
    _ = try picker.key(.{ .codepoint = v.Key.space }, false);
    const url = "https://example.test/docs";
    const tv = try PanelIO.previewView(&app);
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = "see [docs](" ++ url ++ ")" } } }};
    try projection.replay(tv, &.{&nodes[0]});
    try picker.showTranscript("", "other", tv, 40, "");
    try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
    try vx.render(&out.writer);
    const at = for (0..w.height) |y| {
        const row: u16 = @intCast(y);
        const hit = for (0..w.width) |x| {
            if (std.mem.eql(u8, w.readCell(@intCast(x), row).?.link.uri, url)) break x;
        } else null;
        if (hit) |x| break .{ x, row };
    } else return error.LinkNotPainted;
    // Esc drops the preview; the click lands before the next frame.
    _ = try app.overlay.?.key(&app.view, .{ .codepoint = v.Key.escape }, false);
    var buf: [32]u8 = undefined;
    try app.decoder.feed(&app, try std.fmt.bufPrint(&buf, "\x1b[<16;{d};{d}M", .{ at[0] + 1, at[1] + 1 }));
    const record = try proto.clipboard(a, url);
    defer a.free(record);
    try t.expectEqualStrings(record, app.view.pending.items);
}

test "/resume: the preview names an image without reading it" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const path = try Io.Dir.path.join(a, &.{ dir, "pair.png" });
    defer a.free(path);
    var png = try v.zigimg.Image.create(a, 2, 2, .rgba32);
    defer png.deinit(a);
    var pixels: [8192]u8 = undefined;
    try png.writeToFilePath(a, t.io, path, &pixels, .{ .png = .{} });
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try PanelIO.previewView(&app);
    defer {
        tv.deinit();
        a.destroy(tv);
    }
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const text = try ar.allocator().print("![shot]({s})", .{path});
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = text } } }};
    try projection.replay(tv, &.{&nodes[0]});
    const screen = try ar.allocator().create(v.Screen);
    screen.* = try v.Screen.init(ar.allocator(), .{ .rows = 12, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = screen, .width = 60, .height = 12, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try history.previewInto(tv, &tv.ui.transcript, ar.allocator(), win);
    var shown: std.ArrayList(u8) = .empty;
    for (screen.buf) |cell| try shown.appendSlice(ar.allocator(), cell.char.grapheme);
    try t.expect(std.mem.find(u8, shown.items, "shot") != null);
    try t.expect(std.mem.find(u8, shown.items, "2×2") == null);
}

test "/resume: a taller preview never leaves the scroll anchor past the new bottom" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try PanelIO.previewView(&app);
    defer {
        tv.deinit();
        t.allocator.destroy(tv);
    }
    var text: std.ArrayList(u8) = .empty;
    for (0..40) |i| try text.print(a, "line {d}\n\n", .{i});
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = text.items } } }};
    try projection.replay(tv, &.{&nodes[0]});
    var screens: [2]v.Window = undefined;
    for (&screens, [_]u16{ 10, 30 }) |*w, rows| {
        const screen = try a.create(v.Screen);
        screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
        w.* = .{ .screen = screen, .width = 40, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    }
    try history.previewInto(tv, &tv.ui.transcript, a, screens[0]);
    history.scroll(tv, &tv.ui.transcript, -3);
    try history.previewInto(tv, &tv.ui.transcript, a, screens[0]);
    const tall = screens[1];
    try history.previewInto(tv, &tv.ui.transcript, a, tall);
    // The last line sits at the bottom, not above a run of blank rows.
    var last: ?usize = null;
    for (0..tall.height) |y| {
        var row: std.ArrayList(u8) = .empty;
        for (0..tall.width) |x| try row.appendSlice(a, tall.readCell(@intCast(x), @intCast(y)).?.char.grapheme);
        if (std.mem.find(u8, row.items, "line 39") != null) last = y;
    }
    try t.expect(last.? + 3 >= tall.height);
}

test "/resume: a transcript that fits the full width gets no scrollbar gutter" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try PanelIO.previewView(&app);
    defer {
        tv.deinit();
        t.allocator.destroy(tv);
    }
    // Each word fills a 20-column row and wraps one column narrower.
    const word = "aaaaaaaaaaaaaaaaaa";
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = word ++ "\n\n" ++ word } } }};
    try projection.replay(tv, &.{&nodes[0]});
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = 3, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = screen, .width = 20, .height = 3, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try history.previewInto(tv, &tv.ui.transcript, a, win);
    var row: std.ArrayList(u8) = .empty;
    for (0..win.width) |x| try row.appendSlice(a, win.readCell(@intCast(x), 0).?.char.grapheme);
    try t.expect(std.mem.find(u8, row.items, word) != null);
}

/// Paint a frame of the main view under a session header, then one with
/// /resume open over two sessions.
fn panelFrame(a: A, vx: *v.Vaxis, out: *Io.Writer.Allocating, app: *App, rows: u16, cols: u16) !void {
    try app.region.start(vx, &out.writer, rows, cols, 0);
    try projection.update(&app.view, .{ .cwd = "/repo" });
    _ = try app.view.block(.header, "", false);
    try Frame.paint(app, a, &out.writer, rows, cols, null);
    const list = [_]Index.Session{ .{ .id = "me", .first = "this one", .last_ms = 2 }, .{ .id = "other", .first = "older work", .last_ms = 1 } };
    app.overlay = .{ .sessions = try Sessions.init(app.a, &list, .{ .current = "me", .now_ms = 2 }) };
    try Frame.paint(app, a, &out.writer, rows, cols, null);
}

test "/resume is a bottom panel on the primary screen: the header stays above its ▔ rule, closing gives the rows back" {
    const t = std.testing;
    for ([_]u16{ 120, 80, 40 }) |cols| for ([_]u16{ 24, 40 }) |rows| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        var out = Io.Writer.Allocating.init(a);
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, &out.writer);
        var engine: rt = undefined;
        var app = testApp(&engine);
        defer app.view.deinit();
        defer app.region.deinit();
        defer app.closeOverlay();
        app.terminal = &vx;
        try panelFrame(a, &vx, &out, &app, rows, cols);
        const w = vx.window();
        try t.expect(!vx.state.alt_screen and vx.state.mouse);
        try t.expectEqual(rows, w.height);
        // The header and its gap, then the panel to the bottom row. The
        // committed header is one line at 40 columns: rows are cols - 1 wide.
        const wide = cols > 40;
        const top: u16 = if (wide) 4 else 2;
        if (wide) {
            try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 0), "   Hanu"));
            try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 2), "/repo"));
        } else try t.expectEqualStrings(kit.glyph.assistant ++ " Hanu  m · low · /repo", try screenRow(a, w, 0));
        try t.expectEqualStrings("", try screenRow(a, w, top - 1));
        for (0..cols) |x| try t.expectEqualStrings(kit.glyph.edge, w.readCell(@intCast(x), top).?.char.grapheme);
        try t.expectEqualStrings("  Resume session", try screenRow(a, w, top + 1));
        try t.expectEqualStrings("  ⌕ type to search", try screenRow(a, w, top + 3));
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, rows - 1), "Esc close"));
        // As many entries as fit: both here.
        var found: usize = 0;
        for (0..rows) |y| {
            const row = try screenRow(a, w, @intCast(y));
            if (std.mem.endsWith(u8, row, "this one") or std.mem.endsWith(u8, row, "older work")) found += 1;
        }
        try t.expectEqual(2, found);
        try t.expect(w.screen.cursor_vis and w.screen.cursor.row == top + 3);
        // Esc: the composer and footer come back under the same header.
        const first = try screenRow(a, w, 0);
        app.closeOverlay();
        try Frame.paint(&app, a, &out.writer, rows, cols, null);
        try t.expect(!vx.state.mouse);
        try t.expectEqualStrings(first, try screenRow(a, w, 0));
        try t.expect(std.mem.startsWith(u8, try screenRow(a, w, rows - 1), kit.glyph.assistant ++ " Hanu"));
    };
}

test "/resume on a short screen takes the whole screen; the preview still takes the alternate screen" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var engine: rt = undefined;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer Worker.stop(&app);
    defer app.closeOverlay();
    app.terminal = &vx;
    try panelFrame(a, &vx, &out, &app, 14, 80);
    const w = vx.window();
    try t.expect(!vx.state.alt_screen and vx.state.mouse);
    try t.expectEqualStrings(kit.glyph.edge, w.readCell(0, 0).?.char.grapheme);
    try t.expectEqualStrings("  Resume session", try screenRow(a, w, 1));
    _ = try app.overlay.?.sessions.key(.{ .codepoint = v.Key.space }, false);
    try Frame.paint(&app, a, &out.writer, 14, 80, null);
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    _ = try app.overlay.?.sessions.key(.{ .codepoint = v.Key.escape }, false);
    try Frame.paint(&app, a, &out.writer, 14, 80, null);
    try t.expect(!vx.state.alt_screen and vx.state.mouse);
}

test "live and restored Bash groups count relative paths in each execution directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    try projection.restore(&s.view, &r);
    const guard = try r.session.begin(a, .human);
    var calls: [3]m.Call = undefined;
    var nodes: [4]m.NodeKind = undefined;
    for ([_][]const u8{ "a", "b", "c" }, [_][]const u8{ "/one", "/two", "/one" }, 0..) |id, dir, i| {
        try r.session.markIntent(guard, .{ .call_id = id });
        calls[i] = .{ .call_id = id, .args = .{ .command = "cat README /shared", .cwd = dir } };
        nodes[i + 1] = .{ .tool_exec = .{ .call_id = id, .effective_cwd = dir, .exit_code = 0 } };
        try projection.update(&s.view, .{ .tool_call = calls[i] });
        try projection.update(&s.view, .{ .tool_started = id });
        try projection.update(&s.view, rt.Report.tool(nodes[i + 1].tool_exec, ""));
    }
    nodes[0] = .{ .model_turn = .{ .model = edit_opts.model, .tool_calls = &calls } };
    const result = try r.session.commit(guard, &nodes, 1);
    try Worker.observe(&s, .{ .published = result.head });
    for ([_]bool{ false, true }) |restore| {
        if (restore) try projection.restore(&s.view, &r);
        const line = try @import("bash_activity.zig").summary(a, s.view.blocks.items, i18n.of(.en).activity);
        try t.expectEqualStrings("Read 3 files", line);
    }
}

test "Session keeps separate usage rows for restored and newly published models" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var opts = edit_opts;
    opts.model = "first";
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        _ = try r.session.commit(try r.session.begin(a, .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 13 } } }}, 1);
    }
    opts.model = "second";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    s.view.model = opts.model;
    try projection.restore(&s.view, &r);
    const result = try r.session.commit(try r.session.begin(a, .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 26 } } }}, 2);
    try Worker.observe(&s, .{ .published = result.head });
    const rows = s.view.usage_rows.items;
    try t.expectEqual(2, rows.len);
    try t.expectEqualStrings("first", rows[0].model);
    try t.expectEqual(13, rows[0].cost);
    try t.expectEqualStrings("second", rows[1].model);
    try t.expectEqual(26, rows[1].cost);
}

test "/cost opens /usage full-window; Stats reads every project's sessions on a worker and counts a corrupt one" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(t.allocator);
    const now = Io.Clock.real.now(t.io).toMilliseconds();
    const Fixture = struct { path: []const u8, id: []const u8, model: []const u8, cost: ?u64 };
    for ([_]Fixture{
        .{ .path = "sessions/alpha/one", .id = "one", .model = "sol", .cost = 2_000_000 },
        .{ .path = "sessions/beta/two", .id = "two", .model = "sol", .cost = 1_000_000 },
        .{ .path = "sessions/beta/three", .id = "three", .model = "free", .cost = null },
    }) |f| {
        const dir = try tmp.dir.createDirPathOpen(t.io, f.path, .{});
        defer dir.close(t.io);
        var opts = edit_opts;
        opts.session_id = f.id;
        opts.model = f.model;
        var r = try rt.init(t.allocator, t.io, dir, &env, "/", opts, false, .{});
        defer r.deinit();
        _ = try r.session.commit(try r.session.begin(a, .human), &.{
            .{ .user_message = .{ .text = "go" } },
            .{ .model_turn = .{ .model = f.model, .assistant_text = "done", .usage = .{ .input = 1000, .cached = 400, .output = 100, .cost_microusd = f.cost } } },
        }, now - 1000);
    }
    const broken = try tmp.dir.createDirPathOpen(t.io, "sessions/beta/broken", .{});
    defer broken.close(t.io);
    try broken.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = "{not a record}\n" });
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try projection.update(&s.view, .{ .budget = (m.Budget{}).measured(.{ .input = 41_200, .cached = 30_500, .output = 3_100, .cost_microusd = 420_000 }) });
    try s.decoder.feed(&s, "/cost\r");
    try t.expect(s.overlay != null and s.overlay.? == .settings and Frame.fullWindow(&s));
    try t.expect(s.stats_load.token.load(.acquire) == null);
    try t.expect(s.overlay.?.settings.stats.state == .idle);
    var venv = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &venv, .{});
    defer vx.deinit(t.allocator, &out.writer);
    s.terminal = &vx;
    try s.region.start(&vx, &out.writer, 30, 120, 0);
    const Screen = struct {
        fn text(alloc: A, w: v.Window) ![]const u8 {
            var all_rows: std.ArrayList(u8) = .empty;
            for (0..w.height) |y| {
                try all_rows.appendSlice(alloc, try screenRow(alloc, w, @intCast(y)));
                try all_rows.append(alloc, '\n');
            }
            return all_rows.items;
        }
    };
    try Frame.paint(&s, a, &out.writer, 30, 120, null);
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    const session = try Screen.text(a, vx.window());
    try t.expect(std.mem.find(u8, session, "  Status · Config · Usage · Stats") != null);
    // The meter's own numbers.
    try t.expect(std.mem.find(u8, session, "cost $0.42 · cache hit 74% · 1 request") != null);
    try s.decoder.feed(&s, "\t");
    try s.stats_load.await(t.io);
    const st = s.overlay.?.settings.stats.state.ready;
    const all = st.summary(.all);
    try t.expectEqual(3, all.sessions);
    try t.expectEqual(1, st.unreadable);
    try t.expectEqual(3_000_000, all.totals.cost_microusd);
    try t.expectEqual(2, all.models.len);
    try t.expectEqual(2000, all.models[0].totals.input);

    try s.decoder.feed(&s, "\t\x1b[Zr");
    try t.expect(s.overlay.?.settings.stats.state.ready == st);
    try t.expect(s.stats_load.token.load(.acquire) == null);
    try Frame.paint(&s, a, &out.writer, 30, 120, null);
    const stats = try Screen.text(a, vx.window());
    try t.expect(std.mem.find(u8, stats, "sessions 3 · active days 1 · total $3.00*") != null);
    try t.expect(std.mem.find(u8, stats, "* no price for free; set it in the model catalog") != null);
    try t.expect(std.mem.find(u8, stats, "1 session unreadable") != null);
    try t.expectEqual(overlays.Action.close, try s.overlay.?.key(&s.view, .{ .codepoint = v.Key.escape }, false));
}

test "/usage Stats counts a fork prefix once and reopens from the private disk cache" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source = try tmp.dir.createDirPathOpen(t.io, "sessions/p/source", .{});
    defer source.close(t.io);
    const fork = try tmp.dir.createDirPathOpen(t.io, "sessions/p/fork", .{});
    defer fork.close(t.io);
    const cache = try tmp.dir.createDirPathOpen(t.io, "cache", .{ .permissions = .fromMode(0o700) });
    defer cache.close(t.io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.session_id = "source";
    {
        var parent = try rt.init(t.allocator, t.io, source, &env, "/", opts, false, .{});
        defer parent.deinit();
        _ = try parent.session.commit(try parent.session.begin(ar.allocator(), .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 13 } } }}, 1);
    }
    var failure: rt.ForkFailure = .{};
    try rt.fork(t.allocator, t.io, source, opts.session_id, fork, &failure);
    opts.session_id = "fork";
    var r = try rt.init(t.allocator, t.io, fork, &env, "/", opts, true, .{});
    defer r.deinit();
    _ = try r.session.commit(try r.session.begin(ar.allocator(), .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 26 } } }}, 2);
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    // Snapshot.reads is frozen after loading. Observe the underlying reads
    // too, including synchronous scans that discard their results.
    const Probe = struct {
        var bytes = std.atomic.Value(usize).init(0);

        fn read(_: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
            const n = try file.readPositional(t.io, data, offset);
            _ = bytes.fetchAdd(n, .monotonic);
            return n;
        }
    };
    var ops = t.io.vtable.*;
    ops.fileReadPositional = Probe.read;
    s.io.vtable = &ops;
    s.view.io.vtable = &ops;
    s.view.session_dir = r.sessionDir();
    r.io.vtable = &ops;
    Probe.bytes.store(0, .monotonic);
    s.cache_dir = cache;
    for ([_]usize{ 2, 0 }) |opens| {
        try s.decoder.feed(&s, "/usage\r\t");
        try s.stats_load.await(t.io);
        const st = s.overlay.?.settings.stats.state.ready;
        const all = st.summary(.all);
        try t.expectEqual(0, st.unreadable);
        try t.expectEqual(2, all.sessions);
        try t.expectEqual(2, all.totals.requests);
        try t.expectEqual(39, all.totals.cost_microusd);
        try t.expectEqual(opens, st.reads.opens);
        try t.expectEqual(opens == 0, st.reads.bytes == 0);
        try t.expect(s.overlay.?.settings.stats.mode == .overview and s.overlay.?.settings.stats.range == .all);
        const bytes = Probe.bytes.load(.monotonic);
        try t.expect(bytes != 0);
        try s.decoder.feed(&s, "r]r[r]\x13r");
        try t.expect(s.overlay.?.settings.stats.mode == .models and s.overlay.?.settings.stats.range == .week);
        try t.expect(s.overlay.?.settings.stats.state.ready == st);
        try t.expectEqual(bytes, Probe.bytes.load(.monotonic));
        try t.expect(s.stats_load.token.load(.acquire) == null);
        try s.decoder.feed(&s, "q");
    }
    try cache.access(t.io, "usage-stats-v1.json", .{});
}

test "closing /usage cancels and joins the Stats read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/usage\r\t");
    // The read may already be done on a fast machine; closing must leave none running.
    try t.expect(s.overlay != null);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    // Joined: no read outlives the panel.
    try t.expect(s.stats_load.token.load(.acquire) == null);
}

test "/usage Agents reads this session's ledger on a worker; r reads again; closing cancels the read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    // A worker this run started, as its ledger report records it.
    try rt.ledger.write(t.io, r.ledger_path, .{ .schema = 1, .parent_run = &r.run_id, .child_run = "77c0a100000000000000000000000000", .session_id = "child", .launch_path = "/", .model = "gpt-6.2-sol", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 4, .input = 1, .cached = 0, .output = 1, .cost_microusd = 81_200, .estimated = false, .children_cost_microusd = 0 });
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/usage\r");
    // The Session tab reads no ledger.
    try t.expect(s.agents_load.token.load(.acquire) == null);
    try s.decoder.feed(&s, "]");
    try s.agents_load.await(t.io);
    const u = &s.overlay.?.settings.usage;
    try t.expect(u.mode == .agents and u.agents != null);
    try t.expectEqual(1, u.agents.?.sum.entries.items.len);
    try t.expectEqual(@as(?u64, 81_200), u.agents.?.sum.own);
    // A second worker appears; `r` reads the ledger again. The read may finish
    // before the next line runs, so wait for it instead of checking the token.
    try rt.ledger.write(t.io, r.ledger_path, .{ .schema = 1, .parent_run = &r.run_id, .child_run = "77c0a200000000000000000000000000", .session_id = "child2", .launch_path = "/", .model = "gpt-6.2-sol", .effort = "high", .started_ms = 3, .updated_ms = 4, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 1, .cost_microusd = 1_000, .estimated = false, .children_cost_microusd = 0 });
    try s.decoder.feed(&s, "r");
    try s.agents_load.await(t.io);
    try t.expectEqual(2, s.overlay.?.settings.usage.agents.?.sum.entries.items.len);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    // Joined: no read outlives the panel.
    try t.expect(s.agents_load.token.load(.acquire) == null);
}

test "an inspect report that replaces /usage cancels and joins its readers first" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/usage\r]\t");
    // The readers scan an empty sessions root and may already be done here, so
    // only the panel is a precondition; the replacement must leave none running.
    try t.expect(s.overlay != null and s.overlay.? == .settings);
    // /context submitted during a turn answers while the panel is open.
    try Worker.observe(&s, .{ .inspect = .context });
    try t.expect(s.overlay != null and s.overlay.? == .context);
    try t.expect(s.stats_load.token.load(.acquire) == null and s.agents_load.token.load(.acquire) == null);
}

test "an Agents refresh asked before an inspect report replaced /usage starts no reader" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/usage\r");
    const opening = s.opened.load(.monotonic);
    try Worker.observe(&s, .{ .inspect = .context });
    // The key that asked for the refresh was read before the report landed.
    PanelIO.readAgents(&s, opening);
    try t.expect(s.overlay.? == .context and s.agents_load.token.load(.acquire) == null);
    try PanelIO.openSettings(&s, .status);
    PanelIO.readAgents(&s, opening);
    PanelIO.readStats(&s, opening);
    try t.expect(s.stats_load.token.load(.acquire) == null and s.agents_load.token.load(.acquire) == null);
    try s.decoder.feed(&s, "\x1b[");
    try s.decoder.feed(&s, "Z");
    try s.stats_load.await(t.io);
    try t.expect(s.overlay.?.settings.tab == .stats);
    try s.decoder.feed(&s, "\t\x1b[9;2u");
    try t.expect(s.overlay.?.settings.tab == .stats);
    try s.decoder.feed(&s, "\x1b[200~q");
    s.closeOverlay();
    try s.decoder.feed(&s, "lost\x1b[201~");
    try t.expectEqualStrings("", s.editor.bytes.items);
}

test "an inspect report that fails to build leaves /usage and its reads running" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/usage\r\t");
    // /context cannot be built: the head names no node.
    const head = r.session.meta.head;
    r.session.meta.head = @fromBackingInt(999);
    const failed = Worker.observe(&s, .{ .inspect = .context });
    r.session.meta.head = head;
    try t.expectError(error.InvalidNode, failed);
    // The read may already be done; that it still delivers its stats shows nothing cancelled it.
    try t.expect(s.overlay.? == .settings);
    try s.stats_load.await(t.io);
    try t.expect(s.overlay.?.settings.stats.state == .ready);
}

test "an inspect report wakes the loop so the new overlay paints at once" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.closeOverlay();
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    var poll = [_]posix.pollfd{.{ .fd = s.wake_fds[0], .events = posix.POLL.IN }};
    for ([_]@FieldType(rt.Report, "inspect"){ .context, .tree }) |kind| {
        try Worker.observe(&s, .{ .inspect = kind });
        try t.expect(s.overlay != null);
        try t.expectEqual(1, try posix.poll(&poll, 0));
        try Terminal.drainWake(&s, poll[0].revents);
    }
}

test "todo resets on /clear at head == .root and on cross-lineage navigation, and readTodo reads outside view.mutex" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.interactive = true;
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var app = testApp(&r);
    defer app.view.deinit();
    defer Worker.stop(&app);
    defer app.closeOverlay();
    r.observer = Worker.observer(&app);
    try projection.restore(&app.view, &r);
    app.view.session_dir = r.session.dir;

    // At head == .root (0 turns): write working/todo.md -> readTodo -> /clear removes disk file AND clears view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] step one\n- [ ] step two\n" });
    try PanelIO.readTodo(&app);
    try t.expectEqual(@as(usize, 2), app.view.todo.items.items.len);
    try t.expect(projection.sameLineage(&app.view, &r));
    try Commands.submit(&app, "/clear");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // Same-lineage /rewind to current head also removes working/todo.md and clears view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] rewind root\n" });
    try PanelIO.readTodo(&app);
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);
    try Commands.submit(&app, "/rewind root");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // /cancel preserves working/todo.md and view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] keep on cancel\n" });
    try PanelIO.readTodo(&app);
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);
    try Commands.submit(&app, "/cancel");
    _ = try r.session.working.statFile(t.io, rt.todo_file, .{});
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);

    // Cross-lineage /branch and /rewind remove working/todo.md and clear view.todo.
    const g = try r.session.begin(ar.allocator(), .human);
    defer r.session.releaseGuard(g);
    const committed = try r.session.commit(g, &.{ .{ .user_message = .{ .text = "hi" } }, .{ .model_turn = .{} } }, 1);
    app.view.head = committed.head;
    try Commands.submit(&app, "/branch alt root");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // Worker.observe(.tool_summary) runs readTodo() disk I/O outside view.mutex and updates view.todo.
    const LockProbe = struct {
        var target: *App = undefined;
        var saw_unlocked = false;
        var base_stat: @FieldType(Io.VTable, "fileStat") = undefined;

        fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            if (target.view.mutex.tryLock()) {
                saw_unlocked = true;
                target.view.mutex.unlock(t.io);
            }
            return base_stat(userdata, file);
        }
    };
    LockProbe.target = &app;
    LockProbe.saw_unlocked = false;
    LockProbe.base_stat = t.io.vtable.fileStat;
    var probe_vtable = t.io.vtable.*;
    probe_vtable.fileStat = LockProbe.fileStat;
    const saved_io = r.io;
    r.io.vtable = &probe_vtable;
    defer r.io = saved_io;

    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [x] done\n- [>] next\n" });
    try Worker.observe(&app, .{ .tool_call = .{ .call_id = "c1", .args = .{ .command = "true" } } });
    try Worker.observe(&app, .{ .tool_summary = .{
        .id = "c1",
        .output = "",
        .code = 0,
        .failed = false,
        .bytes = 0,
        .ms = 1,
    } });
    try t.expect(LockProbe.saw_unlocked);
    try t.expectEqual(@as(usize, 2), app.view.todo.items.items.len);
}

test "/resume preview, choose and rename reject a symlinked project directory under sessions root" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/projA/cur", .{});
    defer cur.close(t.io);
    const target_sess = try tmp.dir.createDirPathOpen(t.io, "outside/ext1", .{});
    defer target_sess.close(t.io);
    var opts = edit_opts;
    opts.session_id = "ext1";
    var ext_rt = try rt.init(t.allocator, t.io, target_sess, &env, "/", opts, false, .{});
    ext_rt.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    const sessions_root = try tmp.dir.openDir(t.io, "sessions", .{ .iterate = true });
    defer sessions_root.close(t.io);
    const outside_abs = try tmp.dir.realPathFileAlloc(t.io, "outside", a);
    try sessions_root.symLink(t.io, outside_abs, "proj_link", .{ .is_directory = true });

    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    defer if (s.next) |n| n.free(s.a);
    r.observer = Worker.observer(&s);
    try s.decoder.feed(&s, "/resume\r");

    const link_pick: Sessions.Pick = .{ .id = "ext1", .project = "proj_link", .head = 0 };
    if (PanelIO.readPreview(&s, a, link_pick, 0)) |_| return error.TestUnexpectedResult else |err| try t.expect(err == error.NotDir or err == error.SymLinkLoop);

    try PanelIO.choose(&s, link_pick);
    try t.expect(!s.quitting and s.next == null);

    try PanelIO.renameSession(&s, link_pick, "hijacked");
    try t.expectError(error.FileNotFound, target_sess.statFile(t.io, rt.inventory.name_file, .{}));
}

test "Observer messages leave View.ui untouched until the TTY consumes invalidations" {
    const t = std.testing;
    inline for (.{ "anchor", "selection", "fold", "thinking", "laid_blocks" }) |field| {
        try t.expect(!@hasField(View, field) and !@hasField(@FieldType(View, "ui"), field) and @hasField(@import("viewport.zig"), field));
    }
    inline for (.{ "chat", "transcript", "progress", "layout", "commit", "live_top", "popup_rows", "slash", "tails", "followed", "active", "link_pool", "borrowed_links" }) |field| {
        try t.expect(!@hasField(View, field) and @hasField(@FieldType(View, "ui"), field));
    }
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const observer = Worker.observer(&s);
    const ptr = observer.ptr.?;
    try observer.receive.?(ptr, .{ .text = "first" });
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    try history.viewer(&s.view, &s.view.ui.transcript, a, try Frame.sheet(a, 30, 10));
    s.view.ui.transcript.selection.press = .{ .row = 0, .col = 2 };
    s.view.ui.transcript.thinking = false;
    const before = s.view.ui;
    try observer.receive.?(ptr, .{ .text = " change" });
    observer.files.?(ptr, .{});
    observer.tasks.?(ptr, .{ .version = 2 });
    observer.steering.?(ptr, .{ .len = 1 }, true);
    observer.ended.?(ptr);
    try t.expectEqualDeep(before, s.view.ui);
    try t.expectEqualStrings("first change", s.view.blocks.items[0].doc.text.items);
    try t.expect(s.view.queued == 1 and s.view.task_version == 2 and s.turn_ended.load(.acquire));
    try t.expectEqual(0, s.view.changes.first);
    try s.view.syncUi();
    try t.expect(s.view.ui.transcript.selection.press == null and s.view.ui.transcript.laid_blocks == 0);
    try t.expectEqualStrings("Selection cancelled: output changed", s.view.feedback.items);
    s.overlay = .transcript;
    s.view.ui.commit.block = 1;
    const open = s.view.ui;
    s.closeOverlay();
    s.view.clearHistory();
    try t.expectEqualDeep(open, s.view.ui);
    try s.view.syncUi();
    try t.expect(s.view.ui.transcript.fold == .committed and s.view.ui.commit.block == 0);
    try t.expect(!s.view.ui.transcript.thinking);
}

test "backtab outside settings preserves feedback but breaks a yank chain" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.decoder.feed(&s, "/copy\r\x1b[Z");
    try t.expectEqualStrings("No assistant answer to copy", s.view.feedback.items);
    try s.decoder.feed(&s, "one two\x17\x17\x19\x1b[Z\x1by");
    try t.expectEqualStrings("one ", s.editor.bytes.items);
}

test "settings entry is local, preserves a draft and never completes on backtab" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    try s.editor.remember(s.a, "previous");
    try s.decoder.feed(&s, "/co\x1b[Z");
    try t.expectEqualStrings("/co", s.editor.bytes.items);
    s.editor.clear(s.a);
    for ([_][]const u8{ "/status", "/config", "/usage", "/cost" }, [_]Settings.Tab{ .status, .config, .usage, .usage }) |line, tab| {
        try s.decoder.feed(&s, line);
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("", s.editor.bytes.items);
        try t.expectEqual(tab, s.overlay.?.settings.tab);
        try t.expect(s.overlay.?.settings.stats.state == .idle and s.stats_load.token.load(.acquire) == null);
        try s.decoder.feed(&s, "\x1b[200~discard\x1b[201~\x0f\x14\x10\x12\x13\x1b");
        try s.decoder.expire(&s);
        try t.expect(s.overlay == null);
        try t.expectEqual(1, s.editor.history.items.len);
    }
    try s.editor.set(s.a, "draft 保留");
    const cursor = s.editor.cursor;
    try PanelIO.openSettings(&s, .status);
    try s.decoder.feed(&s, "\t\x1b[200~q\x1b[201~\x03");
    try t.expectEqualStrings("draft 保留", s.editor.bytes.items);
    try t.expectEqual(cursor, s.editor.cursor);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/co\t");
    try t.expectEqualStrings("/context", s.editor.bytes.items);
}

const moving_call: rt.Movable = .{ .token = .{ .key = .{ .epoch = .initial, .attempt = 4 }, .ordinal = 2 }, .start_ms = 1000 };

test "Ctrl+B only posts the spawned token from the composer, even before the hint" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    s.worker = .{ .any_future = null, .result = {} };
    try projection.update(&s.view, .{ .tool_started = "call" });
    try s.decoder.feed(&s, "draft\x02");
    try t.expectEqualStrings("No Bash command is ready to move.", s.view.hint.items);
    engine.queue.movable = moving_call.token;
    s.view.tmux = true;
    try Worker.observer(&s).movable.?(&s, .{ .token = moving_call.token, .start_ms = s.view.now() });
    try s.decoder.feed(&s, "\x1b[200~\x02\x1b[201~");
    s.overlay = overlays.progressView(&s.view);
    try s.decoder.feed(&s, "\x02");
    try t.expect(s.overlay.? == .progress);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
    s.closeOverlay();
    try s.decoder.feed(&s, "\x02");
    const event = engine.queue.popCommandMatching(s.io, .all) orelse return error.ExpectedMove;
    defer event.release(s.a);
    try t.expectEqualDeep(moving_call.token, event.data.command.move_to_background);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
}

test "Ctrl+B hint starts strictly after two seconds from spawn without output" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try Frame.sheet(a, 60, 12);
    var clock = t.io.vtable.*;
    clock.now = struct {
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(4000 * std.time.ns_per_ms);
        }
    }.now;
    var s = testApp(undefined);
    defer s.view.deinit();
    s.view.io.vtable = &clock;
    try projection.update(&s.view, .{ .status = .{ .working = .{} } });
    try projection.update(&s.view, .{ .tool_call = .{ .call_id = "call", .args = .{ .command = "sleep 30", .description = "Wait" } } });
    try projection.update(&s.view, .{ .tool_started = "call" });
    const spawned = Worker.observer(&s).movable orelse return error.MissingObserver;
    for ([_]i64{ 0, 2000, 2001, 3000 }) |elapsed| {
        if (elapsed != 0) try spawned(&s, .{ .token = moving_call.token, .start_ms = s.view.now() - elapsed });
        s.view.tmux = elapsed == 3000;
        try chrome.render(&s.view, a, w, &.{});
        try t.expectEqual(3, s.view.ui.live_rows);
        try t.expectEqualStrings("● Running 1 shell command… (Ctrl+O to expand)", try screenRow(a, w, 0));
        try t.expectEqualStrings("  ⎿  $ sleep 30", try screenRow(a, w, 1));
        try t.expectEqualStrings("❯ Queue another message…", try screenRow(a, w, 9));
        const status = try screenRow(a, w, 7);
        if (elapsed <= 2000) {
            try t.expect(std.mem.endsWith(u8, status, " Wait (↓ 0 tokens) · Esc to interrupt"));
        } else {
            try t.expect(std.mem.endsWith(u8, status, "Ctrl+B to run in background · Esc to interrupt"));
            try t.expectEqual(@as(usize, if (s.view.tmux) 2 else 1), std.mem.count(u8, status, "Ctrl+B"));
            try t.expect(std.mem.find(u8, status, "tokens") == null);
        }
    }
    const wide = try Frame.sheet(a, 100, 12);
    try chrome.render(&s.view, a, wide, &.{});
    try t.expect(std.mem.endsWith(u8, try screenRow(a, wide, 7), " Wait (↓ 0 tokens) · Ctrl+B Ctrl+B to run in background · Esc to interrupt"));
    try projection.update(&s.view, .rollback);
    try t.expect(s.view.movable == null);
}

/// One saved `tui` value behind Config.Service.
const ModeFile = struct {
    value: []const u8 = "default",
    source: []const u8 = "default",
    save_error: ?anyerror = null,
    saves: usize = 0,

    fn apply(ctx: *const anyopaque, a: std.mem.Allocator, req: App.Config.Request) !App.Config.Result {
        const f: *ModeFile = @ptrCast(@alignCast(@constCast(ctx)));
        if (req.action == .save) {
            if (f.save_error) |err| return err;
            f.saves += 1;
            f.value = if (std.mem.eql(u8, req.changes[0].text.?, "fullscreen")) "fullscreen" else "default";
            f.source = "user";
        }
        const rows = try a.alloc(App.Config.Row, 1);
        rows[0] = .{ .key = "tui", .value = f.value, .source = f.source, .env = if (std.mem.eql(u8, f.source, "env")) "HANU_TUI" else null };
        return .{ .version = null, .rows = rows, .display = .{ .requested = f.value, .source = f.source } };
    }
};

test "/tui MODE saves the setting and reopens this session; a refusal keeps the file, screen and draft" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    var file: ModeFile = .{};
    s.config = .{ .ctx = &file, .apply = ModeFile.apply };
    const words = &i18n.of(.en).tui;
    const refuse = struct {
        fn check(app: *App, f: *const ModeFile, draft: []const u8, why: []const u8) !void {
            const saves = f.saves;
            app.editor.clear(app.a);
            try app.decoder.feed(app, draft);
            try app.decoder.feed(app, "\r");
            try t.expectEqualStrings(why, app.view.hint.items);
            try t.expectEqualStrings(draft, app.editor.bytes.items);
            try t.expect(!app.quitting and app.next == null and f.saves == saves);
        }
    }.check;

    for ([_][]const u8{ "/tui full", "/tui fullscreen now" }) |bad| try refuse(&s, &file, bad, words.usage);
    s.worker = .{ .any_future = null, .result = {} };
    try refuse(&s, &file, "/tui fullscreen", words.turn);
    s.worker = null;
    file.source = "env";
    try refuse(&s, &file, "/tui fullscreen", words.env);
    file.source = "default";
    file.save_error = error.FileChanged;
    try refuse(&s, &file, "/tui fullscreen", words.stale);
    file.save_error = error.AccessDenied;
    try refuse(&s, &file, "/tui fullscreen", i18n.of(.en).config.failed);
    file.save_error = null;
    try t.expect(try Worker.ctl(&s, .{ .steer = "later" }));
    try refuse(&s, &file, "/tui fullscreen", words.queued);
    r.clearInputs();
    r.armed = true;
    try rt.testWatches(&r, &.{"true"});
    try refuse(&s, &file, "/tui fullscreen", words.tasks);
    r.slots.get(0).?.awaitWorker();
    try t.expect(try r.drainBackground());
    try refuse(&s, &file, "/tui fullscreen", words.tasks); // its result is about to start a turn
    r.armed = false;

    // The current mode needs no restart, so a turn does not stop it.
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "\x15/tui default\r");
    try t.expectEqualStrings("Display mode: inline", s.view.hint.items);
    try t.expect(s.editor.bytes.items.len == 0 and !s.quitting and file.saves == 0);
    s.worker = null;

    try s.decoder.feed(&s, "/tui fullscreen\rlost");
    defer if (s.next) |n| n.free(s.a);
    try t.expect(s.quitting and file.saves == 1 and s.editor.bytes.items.len == 0);
    const project = try tmp.dir.realPathFileAlloc(t.io, "..", t.allocator);
    defer t.allocator.free(project);
    try t.expectEqualStrings("test", s.next.?.id);
    try t.expectEqualStrings(Io.Dir.path.basename(project), s.next.?.project.?);
    try t.expectEqual(null, s.next.?.choice);
    try t.expectEqual(0, s.editor.history.items.len);
}

test "bare /tui names the active mode, and a different saved one with what set it" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    for ([_]struct { bool, []const u8, []const u8, m.Language, []const u8 }{
        .{ false, "default", "default", .en, "Display mode: inline" },
        .{ true, "fullscreen", "env", .en, "Display mode: fullscreen" },
        .{ false, "fullscreen", "user", .en, "Display mode: inline · set to fullscreen (config.json)" },
        .{ true, "default", "default", .en, "Display mode: fullscreen · set to inline (default)" },
        .{ false, "fullscreen", "env", .@"zh-TW", "顯示模式：行內 · 已設為全螢幕（HANU_TUI）" },
        .{ true, "default", "user", .@"zh-CN", "显示模式：全屏 · 已设为行内（config.json）" },
    }) |c| {
        s.view.ui.fullscreen = c[0];
        s.display = .{ .requested = c[1], .source = c[2] };
        s.view.lang = c[3];
        try s.decoder.feed(&s, "/tui\r");
        try t.expectEqualStrings(c[4], s.view.hint.items);
        try t.expectEqual(0, s.editor.bytes.items.len);
    }
    for ([_][2][]const u8{ .{ "/tui", "/tui " }, .{ "/tui ", "/tui fullscreen" }, .{ "/tui d", "/tui default" } }) |c| {
        s.editor.clear(s.a);
        try s.decoder.feed(&s, c[0]);
        try s.decoder.feed(&s, "\t");
        try t.expectEqualStrings(c[1], s.editor.bytes.items);
    }
}

test "Config suspends previews on tab switch and discards without touching live state" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const Fixture = struct {
        fn apply(_: *const anyopaque, _: std.mem.Allocator, req: App.Config.Request) !App.Config.Result {
            return .{
                .version = null,
                .rows = &.{
                    .{ .key = "theme", .value = "main", .source = "default", .choices = &.{ "main", "moon" } },
                    .{ .key = "language", .value = "en", .source = "locale", .choices = &.{ "en", "zh-TW" } },
                },
                .language = if (req.action == .save) .@"zh-TW" else null,
            };
        }
    };
    s.config = .{ .ctx = &s, .apply = Fixture.apply };
    try s.decoder.feed(&s, "/config\r\r]");
    const panel = &s.overlay.?.settings;
    try t.expectEqualDeep(theme.palette(.moon).*, panel.config.palette(s.view.palette()).*);
    try t.expectEqualStrings("main", s.view.ui.active.name.text());
    try s.decoder.feed(&s, "\x07\x1b[B\r]");
    try t.expectEqual(m.Language.@"zh-TW", panel.config.language(s.view.lang));
    try s.decoder.feed(&s, "\t");
    try t.expectEqual(Settings.Tab.usage, panel.tab);
    try t.expectEqual(m.Language.en, s.view.lang);
    try s.decoder.feed(&s, "\x1b[Z");
    try t.expectEqual(m.Language.@"zh-TW", panel.config.language(s.view.lang));
    try s.decoder.feed(&s, "\x03");
    try t.expect(s.overlay == null);
    try t.expectEqual(m.Language.en, s.view.lang);
    try t.expectEqualStrings("main", s.view.ui.active.name.text());
}

test "/config words a refused file in the interface language" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    defer s.closeOverlay();
    s.view.lang = .@"zh-TW";
    const Fixture = struct {
        fn apply(_: *const anyopaque, _: A, req: App.Config.Request) !App.Config.Result {
            req.hint.?.* = .{ .cause = .hard_links, .path = "~/.config/hanu/config.json" };
            return error.UnsafeFile;
        }
    };
    s.config = .{ .ctx = &s, .apply = Fixture.apply };
    try s.decoder.feed(&s, "/config\r");
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    const win = try Frame.sheet(frame.allocator(), 120, 24);
    try s.overlay.?.render(&s.view, frame.allocator(), win, s.view.palette());
    for (0..24) |y| {
        if (std.mem.find(u8, try screenRow(frame.allocator(), win, @intCast(y)), "config.json 有多個硬連結 · 直接編輯此檔案") != null) break;
    } else return error.TestUnexpectedResult;
}

test "hidden header typing stays out of composer, undo, history, clipboard and viewers" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    const Fixture = struct {
        fn apply(_: *const anyopaque, _: A, _: App.Config.Request) !App.Config.Result {
            return .{ .version = null, .rows = &.{.{ .key = "extra_headers", .collection = true, .value = "{}", .source = "default" }} };
        }
    };
    s.config = .{ .ctx = &s, .apply = Fixture.apply };
    try s.decoder.feed(&s, "/config\r\raX-Test\x1b[Bfixture-header-Y6r3K\x0f\x10\x12\x14");
    const c = &s.overlay.?.settings.config;
    try t.expectEqualStrings("fixture-header-Y6r3K", c.hidden.line.text());
    try t.expect(std.mem.find(u8, &s.decoder.buf, "fixture-header-Y6r3K") == null);
    try s.decoder.feed(&s, "\x07");
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try s.decoder.feed(&s, "aX-Test\x1b[B\x1b[200~fixture-header-Y6r3K\x1b[201~\t");
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try s.decoder.feed(&s, "\x1b[Z\x03");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("", s.editor.bytes.items);
    try t.expectEqual(0, s.editor.history.items.len);
    try t.expectEqual(0, s.editor.undo.items.len);
    try t.expectEqual(0, s.editor.kills.items.len);
    try t.expectEqual(0, s.editor.pastes.items.len);
}

test "terminal handback wipes open settings before suspension or exit joins" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var buffer: [8192]u8 = undefined;
    const saved = capture(&tty, &buffer);
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    for (0..4) |reason| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer Worker.stop(&s);
        s.terminal = &vx;
        s.tty = &tty;
        s.held = true;
        var bytes = "y4zD7m2Q".*;
        var secret: App.Config.Secret = .{ .bytes = &bytes };
        s.overlay = .{ .settings = .{ .tab = .config } };
        const c = &s.overlay.?.settings.config;
        c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "X", .secret = &secret }} }};
        try t.expect(c.hidden.line.insert("y4zD7m2Q"));
        s.quitting = reason == 1;
        Signals.exit.store(reason >= 2, .release);
        Signals.hangup.store(reason == 3, .release);
        try t.expectEqual(reason != 0, Terminal.signaled(&s));
        Terminal.release(&s);
        try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
        try t.expect(std.mem.allEqual(u8, &bytes, 0));
        try t.expect(c.require_secret and secret.missing);
    }
}

test "hidden paste refuses controls and malformed UTF-8 instead of storing a modified value" {
    const t = std.testing;
    for ([_][]const u8{ "\t", "\x00", "\x1b", "\x7f", "\xc2\x81", "\xff", "\n", "\r\n" }) |bad| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer Worker.stop(&s);
        s.overlay = .{ .settings = .{ .tab = .config } };
        const c = &s.overlay.?.settings.config;
        c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true }};
        try s.decoder.feed(&s, "\raX-Test\x1b[B\x1b[200~left");
        try s.decoder.feed(&s, bad);
        try s.decoder.feed(&s, "right\x1b[201~");
        try t.expectEqual(App.Config.Action.none, c.key(.{ .codepoint = v.Key.enter }, false));
        try t.expect(c.notice != .none and c.hidden.line.len == 0);
        try s.decoder.feed(&s, "\x15\x1b[200~  exact漢  \x1b[201~");
        try t.expectEqualStrings("  exact漢  ", c.hidden.line.text());
    }
}

test "pump wipes the terminal read as soon as the decoder accepts it" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.tty = &tty;
    s.held = true;
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true }};
    const bytes = "\raX-Test\x1b[BKz9Qw7Bn2Lc5Vg6D\x1b[5;1R";
    _ = std.os.linux.write(tty.pipe_write, bytes, bytes.len);
    try t.expect(try s.awaitCaret(500) != null);
    try t.expectEqualStrings("Kz9Qw7Bn2Lc5Vg6D", c.hidden.line.text());
    try t.expect(std.mem.allEqual(u8, s.read_buf[0..bytes.len], 0));
}

fn failedHiddenInsert(bad: []const u8, erase: bool) !void {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true }};
    try s.decoder.feed(&s, "\raX-Test\x1b[B\x1b[200~prefix");
    try s.decoder.feed(&s, bad);
    try s.decoder.feed(&s, "suffix\x1b[201~");
    try t.expectEqual(App.Config.Notice.hidden_limit, c.notice);
    if (erase) try s.decoder.feed(&s, "\x7f");
    // Backspace must not turn a failed paste into a valid, truncated change.
    try t.expectEqual(App.Config.Action.none, c.key(.{ .codepoint = v.Key.enter }, false));
    try t.expect(c.require_secret and c.hidden.line.len == 0);
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    if (!erase) try s.decoder.feed(&s, "\x15");
    try s.decoder.feed(&s, "\x1b[200~replacement\x1b[201~");
    try t.expectEqualStrings("replacement", c.hidden.line.text());
    try t.expectEqual(App.Config.Action.stage, c.key(.{ .codepoint = v.Key.enter }, false));
}

test "oversize hidden paste cannot be shortened into a valid value" {
    try failedHiddenInsert(&@as([8193]u8, @splat('v')), true);
}

test "Unicode line separators invalidate the whole hidden paste" {
    try failedHiddenInsert("\u{2028}", true);
    try failedHiddenInsert("\u{2029}", false);
}

test "hidden Backspace and Delete wipe the vacated bytes immediately" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true }};
    try s.decoder.feed(&s, "\raX-Test\x1b[Babc漢\x7f");
    try t.expectEqualStrings("abc", c.hidden.line.text());
    try t.expect(std.mem.allEqual(u8, c.hidden.line.buf[3..6], 0));
    try s.decoder.feed(&s, "\x02\x1b[3~");
    try t.expectEqualStrings("ab", c.hidden.line.text());
    try t.expectEqual(0, c.hidden.line.buf[2]);
}

test "failed stage releases both the request and the rejected result without secret bytes" {
    const t = std.testing;
    const Fixture = struct {
        const token = "Qx4fLa0HjUm6";
        const rejected = "MvX0eZp2FgbQ";
        fn apply(ctx: *const anyopaque, a: A, req: App.Config.Request) !App.Config.Result {
            const storage: *const [32768]u8 = @ptrCast(ctx);
            const value = req.changes[0].entries.?[0].secret.?.bytes;
            try t.expectEqualStrings(token, value);
            _ = try a.dupe(u8, rejected);
            try t.expect(std.mem.find(u8, storage, token) != null);
            try t.expect(std.mem.find(u8, storage, rejected) != null);
            return error.InvalidBinding;
        }
    };
    // This allocator returns arena pages without poisoning their bytes.
    var storage: [32768]u8 = @splat(0);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    var s = testApp(undefined);
    s.a = backing.allocator();
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.config = .{ .ctx = &storage, .apply = Fixture.apply };
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true }};
    try s.decoder.feed(&s, "\raX-Test\x1b[B" ++ Fixture.token ++ "\r");
    try t.expectEqual(App.Config.Notice.bad_binding, c.notice);
    try t.expect(std.mem.find(u8, &storage, Fixture.token) == null);
    try t.expect(std.mem.find(u8, &storage, Fixture.rejected) == null);
}

fn rejectOrdinary(bad: []const u8, clear: []const u8) !void {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "X-Test" }} }};
    try s.decoder.feed(&s, "\re\x1b[Babc");
    try s.decoder.feed(&s, bad);
    const notice = c.notice;
    try s.decoder.feed(&s, "def");
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    try t.expectEqual(App.Config.Action.none, c.key(enter, false));
    try t.expect(notice == .hidden_limit or notice == .bad_paste);
    try s.decoder.feed(&s, "\x1b[3~\x1b[A\t\x1b[Z\x1b[200~later\x1b[201~");
    try t.expectEqual(notice, c.notice);
    try t.expectEqual(App.Config.Action.none, c.key(enter, false));
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try s.decoder.feed(&s, clear);
    try t.expectEqual(App.Config.Action.none, c.key(enter, false));
    try t.expect(c.mode == .entry and c.require_secret and c.hidden.line.len == 0);
    try s.decoder.feed(&s, "fresh");
    try t.expectEqualStrings("fresh", c.hidden.line.text());
    try t.expectEqual(App.Config.Action.stage, c.key(enter, false));
}

test "ordinary overflow latches rejection until Backspace" {
    try rejectOrdinary(&@as([8194]u8, @splat('x')), "\x7f");
}

test "ordinary line separators latch rejection until Ctrl+U" {
    try rejectOrdinary("\u{2028}", "\x15");
    try rejectOrdinary("\u{2029}", "\x15");
}

test "ordinary C1 and malformed bytes cannot disappear from hidden input" {
    for ([_][]const u8{ "\xc2\x81", "\x81", "\xff", "\x1d" }) |bad| try rejectOrdinary(bad, "\x7f");
}

test "selection owner: ended worker, stale opening and shutdown cannot save; publish owned view" {
    const t = std.testing;
    const Choice = App.ModelChoice;
    const Callback = struct {
        fn load(_: *const anyopaque, a: A, live: rt.Selection, typed: ?[]const u8, hint: ?*?m.Refusal) !Choice.Catalog {
            try t.expectEqualStrings("m", live.model);
            if (typed) |id| if (std.mem.eql(u8, id, "bad id")) return error.UnknownModel;
            if (typed) |id| if (std.mem.eql(u8, id, "refused")) {
                hint.?.* = .{ .cause = .group, .path = "~/.config" };
                return error.UnsafeDirectory;
            };
            const rows = try a.alloc(Choice.Row, 2);
            for (rows, [_][]const u8{ "B", "m" }) |*row, id| row.* = .{ .model = try a.dupe(u8, id), .effort = .low, .levels = .initMany(&.{ .low, .high }), .price = null, .context_window = 0, .context_budget = 0, .notes = null, .max_tokens = null };
            return .{ .rows = rows, .versions = @splat(null), .levels = .initMany(&.{ .low, .medium, .high }) };
        }
        fn confirm(ctx: *const anyopaque, a: A, _: rt.Selection, req: Choice.Choice) !Choice.Result {
            const count: *usize = @ptrCast(@alignCast(@constCast(ctx)));
            count.* += 1;
            if (count.* == 1) return .{ .install = null, .project = true, .dir_sync_failed = true };
            return .{ .install = .{ .model = try a.dupe(u8, req.model.?), .effort = req.effort, .context_window = 400, .context_budget = 111 }, .dir_sync_failed = true };
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    var count: usize = 0;
    s.selection = .{ .ctx = &count, .load = Callback.load, .confirm = Callback.confirm };
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    try s.decoder.feed(&s, "/model bad id\r");
    try t.expectEqualStrings("/model bad id", s.editor.bytes.items);
    try t.expectEqualStrings(i18n.of(.en).picker.args, s.view.hint.items);
    s.view.lang = .@"zh-TW";
    try s.decoder.feed(&s, "\x15/model refused\r");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("群組可寫入 ~/.config · 執行 chmod g-w ~/.config", s.view.hint.items);
    s.view.lang = .en;
    try s.decoder.feed(&s, "\x15/model B\r");
    try t.expectEqualStrings("B", s.overlay.?.model.form.row().model);
    s.closeOverlay();
    try s.decoder.feed(&s, "/effort arg\r");
    try t.expect(s.overlay == null and s.editor.history.items.len == 0 and s.editor.bytes.items.len == 0);
    try t.expectEqualStrings(i18n.of(.en).picker.args, s.view.hint.items);
    try s.decoder.feed(&s, "/m\t");
    try t.expectEqualStrings("/model", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r\x1b[200~s\r");
    try t.expect(s.overlay.? == .model);
    s.closeOverlay();
    try t.expect(try PanelIO.openModel(&s, .effort, null));
    try s.decoder.feed(&s, "s\rq\x1b[201~");
    try t.expect(s.overlay.?.model.form.mode == .effort);
    try t.expectEqual(3, s.overlay.?.model.form.row().levels.count());
    try s.decoder.feed(&s, "\x03/m\r");
    const opening = s.opened.load(.monotonic);
    try t.expect(s.overlay.?.model.form.mode == .model);
    try t.expect(s.editor.history.items.len == 0 and s.editor.bytes.items.len == 0);
    s.worker = .{ .any_future = null, .result = {} };
    s.turn_ended.store(true, .release);
    try t.expect(!s.busy());
    {
        var draft = std.heap.ArenaAllocator.init(t.allocator);
        defer draft.deinit();
        const a = draft.allocator();
        const win = try Frame.sheet(a, 60, 12);
        try s.overlay.?.render(&s.view, a, win, s.view.palette());
        try s.decoder.feed(&s, "\x1b[A]\x02\x10\x0f\x14\x12\t\x13");
        const req = try s.overlay.?.model.request(a, true);
        try t.expectEqualStrings("B", req.model.?);
        try t.expectEqual(m.Effort.high, req.effort);
        try t.expectError(error.Busy, s.confirmModel(a, opening, req));
        s.finished.store(true, .release);
        try t.expectError(error.StaleOpening, s.confirmModel(a, opening - 1, req));
        s.quitting = true;
        try t.expectError(error.Busy, s.confirmModel(a, opening, req));
        s.quitting = false;
        try t.expectEqual(0, count);
        PanelIO.modelAction(&s, a, opening, req);
        try t.expect(s.overlay != null);
        try t.expectEqualStrings("m", s.view.model);
        try s.overlay.?.render(&s.view, a, win, s.view.palette());
        try t.expectEqualStrings("  Saved. Session unchanged. Directory sync failed.", try screenRow(a, win, 9));
        try t.expectEqualStrings("B", s.overlay.?.model.form.row().model);
        try t.expectEqual(m.Effort.high, s.overlay.?.model.form.effort);
        PanelIO.modelAction(&s, a, opening, req);
        try t.expect(s.overlay == null);
        try t.expectEqualStrings(i18n.of(.en).picker.sync, s.view.hint.items);
        PanelIO.modelAction(&s, a, opening, req);
    }
    try t.expectEqual(2, count);
    try t.expectEqualStrings("B", s.view.model);
    try t.expectEqualStrings("high", s.view.effort);
    try t.expectEqual(400, s.view.budget.capacity);
    try t.expectEqual(111, s.view.budget.soft_budget);
    try t.expectEqualDeep(s.view.budget, r.budget);
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    const a = frame.allocator();
    const w = try Frame.sheet(a, 120, 2);
    try projection.update(&s.view, .{ .status = .{ .working = .{} } });
    try projection.update(&s.view, .{ .reasoning = "thinking" });
    try chrome.statusLine(&s.view, a, w, 0, s.view.began + 3000, .{}, .{});
    try t.expect(std.mem.find(u8, try screenRow(a, w, 0), "thinking with high effort") != null);
}

test "a model on another gateway reopens this session with the pick; a refusal keeps the picker" {
    const t = std.testing;
    const Choice = App.ModelChoice;
    const Callback = struct {
        saves: usize = 0,
        key: bool = false,
        fail: ?anyerror = null,
        moved: bool = false,
        fn load(ctx: *const anyopaque, a: A, live: rt.Selection, _: ?[]const u8, _: ?*?m.Refusal) !Choice.Catalog {
            const f: *const @This() = @ptrCast(@alignCast(ctx));
            const rows = try a.alloc(Choice.Row, 2);
            for (rows, [_][]const u8{ "m", "gw/x" }, [_]?[]const u8{ if (f.moved) "" else null, "gw" }) |*row, id, gateway| row.* = .{ .model = id, .gateway = gateway, .effort = .low, .levels = .initMany(&.{ .low, .high }), .price = null, .context_window = 0, .context_budget = 0, .notes = null, .max_tokens = null };
            return .{ .rows = rows, .versions = @splat(null), .levels = live.levels, .tabs = try a.dupe(Choice.Tab, &.{
                .{ .prefix = "", .label = "flat.invalid", .rows = rows[0..1] },
                .{ .prefix = "gw/", .label = "gw", .rows = rows[1..] },
            }) };
        }
        fn confirm(ctx: *const anyopaque, _: A, _: rt.Selection, req: Choice.Choice) !Choice.Result {
            const f: *@This() = @ptrCast(@alignCast(@constCast(ctx)));
            if (f.fail) |err| {
                if (err == error.UnsafeFile) req.hint.?.* = .{ .cause = .owner, .path = "~/.config" };
                return err;
            }
            if (!f.key) return .{ .install = null, .no_key = .{ .provider = "gw", .variable = "GW_KEY" } };
            f.saves += 1;
            return .{ .install = .{ .model = req.model.?, .effort = req.effort, .context_window = 0, .context_budget = 0 } };
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.session_id = "test";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    var gateways: Callback = .{};
    s.selection = .{ .ctx = &gateways, .load = Callback.load, .confirm = Callback.confirm };
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    const a = frame.allocator();
    const words = i18n.of(.en);
    // Effort keeps the levels of the live connection when the running ID names another gateway.
    r.opts.levels = .initOne(.low);
    gateways.moved = true;
    try s.decoder.feed(&s, "/effort\r");
    try t.expect(s.overlay.?.model.form.row().levels.eql(r.opts.levels));
    s.closeOverlay();
    gateways.moved = false;
    try s.decoder.feed(&s, "/model gw/x\r");
    try t.expect(s.overlay.?.model.form.shown == 1 and s.overlay.?.model.form.row().gateway != null);
    s.closeOverlay();
    try s.decoder.feed(&s, "/model\r");
    const win = try Frame.sheet(a, 60, 12);
    try t.expectEqual(0, s.overlay.?.model.form.shown);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 1), "  Switch model   flat.invalid   gw "));
    try s.decoder.feed(&s, "\t\t\x1b[Z");
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("  Conversation preserved; restart required", try screenRow(a, win, 8));

    const refuse = struct {
        fn check(app: *App, arena: A, w: v.Window, why: []const u8) !void {
            try app.decoder.feed(app, "s");
            try t.expect(!app.quitting and app.next == null and app.overlay.? == .model);
            try app.overlay.?.render(&app.view, arena, w, app.view.palette());
            const row = try screenRow(arena, w, 9);
            try t.expectEqualStrings(why, std.mem.trim(u8, row, " "));
        }
    }.check;
    s.worker = .{ .any_future = null, .result = {} };
    try refuse(&s, a, win, words.tui.turn);
    s.worker = null;
    try t.expect(try Worker.ctl(&s, .{ .steer = "later" }));
    try refuse(&s, a, win, words.tui.queued);
    r.clearInputs();
    try refuse(&s, a, win, "gw has no key. Set GW_KEY and restart Hanu.");
    for ([_]anyerror{ error.ProviderBaseConflict, error.InvalidConfig, error.WorkerKey, error.UnsafeFile }, [_][]const u8{ words.picker.base_url, words.picker.budget, words.picker.worker_key, "~/.config is not owned by you" }) |err, why| {
        gateways.fail = err;
        try refuse(&s, a, win, why);
    }
    s.view.lang = .@"zh-TW";
    try refuse(&s, a, win, "~/.config 不屬於目前使用者 · 改用自己的目錄");
    s.view.lang = .en;
    gateways.fail = null;
    try t.expectEqual(0, gateways.saves);
    gateways.key = true;
    try s.decoder.feed(&s, "]slost");
    defer if (s.next) |n| n.free(s.a);
    try t.expect(s.quitting and s.overlay == null and gateways.saves == 1);
    try t.expectEqualStrings("test", s.next.?.id);
    try t.expectEqualStrings("{\"model\":\"gw/x\",\"effort\":\"high\"}", s.next.?.choice.?);
    // The running engine never switches gateways.
    try t.expectEqualStrings(edit_opts.model, r.selection().model);
}

// Capture every writer byte, including OSC, synchronization, and mode changes.
fn inlineFrame(s: *App, a: A, rows: u16, cols: u16, caret: ?[2]u16) !void {
    const w = s.tty.writer();
    try w.writeAll(s.view.pending.items);
    s.view.pending.clearRetainingCapacity();
    try Frame.paint(s, a, w, rows, cols, caret);
    if (!s.view.ready) {
        s.view.ready = true;
        try s.view.emitStatus();
        try w.writeAll(s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
}

fn inlineStream(a: A, rows: u16, cols: u16) ![]const u8 {
    const t = std.testing;
    var clock = t.io.vtable.*;
    clock.now = struct {
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(36000 * std.time.ns_per_s);
        }
    }.now;
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const w = tty.writer();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer w.* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, w);
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.closeOverlay();
    s.terminal = &vx;
    s.tty = &tty;
    const view = &s.view;
    view.io.vtable = &clock;
    var hits: @import("hit.zig") = .{};
    s.hits = &hits;
    view.session_id = "inline-test";
    view.reduced_motion = true;
    _ = try view.block(.header, "", false);
    try projection.update(view, .{ .cwd = "/project" });
    try projection.update(view, .{ .status = .idle });
    try Terminal.acquire(&s);
    defer Terminal.release(&s);
    try w.writeAll("\x1b[?u" ++ v.ctlseqs.cursor_position_request);
    try s.region.start(&vx, w, rows, cols, 2);
    try inlineFrame(&s, a, rows, cols, null);
    try projection.update(view, .{ .status = .{ .working = .{} } });
    try projection.update(view, .{ .user = "plain turn" });
    try projection.update(view, .{ .text = "early answer" });
    try inlineFrame(&s, a, rows, cols, null);
    try projection.update(view, .{ .published = @fromBackingInt(1) });
    try projection.update(view, .{ .answer = "early answer, complete" });
    try projection.update(view, .{ .status = .{ .done = .{} } });
    try inlineFrame(&s, a, rows, cols, null);
    try projection.update(view, .{ .status = .{ .working = .{} } });
    try projection.update(view, .{ .user = "run both" });
    for ([_][]const u8{ "echo one", "echo two" }) |cmd| {
        try projection.update(view, .{ .tool_call = .{ .call_id = cmd, .args = .{ .command = cmd } } });
        try projection.update(view, .{ .tool_started = cmd });
        try projection.update(view, .{ .tool_summary = .{ .id = cmd, .output = "out\n", .code = 0, .failed = false, .bytes = 4, .ms = 1 } });
    }
    try projection.update(view, .{ .published = @fromBackingInt(2) });
    try projection.update(view, .{ .answer = "both finished" });
    try projection.update(view, .{ .status = .{ .done = .{} } });
    try inlineFrame(&s, a, rows, cols, null);
    try s.decoder.feed(&s, "\x0f");
    try inlineFrame(&s, a, rows, cols, null);
    try s.decoder.feed(&s, "\x0f");
    try inlineFrame(&s, a, rows, cols, null);
    s.overlay = .{ .help = .{} };
    try inlineFrame(&s, a, rows, cols, null);
    try s.decoder.feed(&s, "q");
    try inlineFrame(&s, a, rows, cols, null);

    // The expanded viewer receives a new delta and publication before close.
    try projection.update(view, .{ .status = .{ .working = .{} } });
    try projection.update(view, .{ .user = "stream behind panel" });
    try projection.update(view, .{ .text = "before open" });
    try inlineFrame(&s, a, rows, cols, null);
    try s.decoder.feed(&s, "\x0f");
    try inlineFrame(&s, a, rows, cols, null);
    try projection.update(view, .{ .text = "\nwhile open" });
    try inlineFrame(&s, a, rows, cols, null);
    try projection.update(view, .{ .published = @fromBackingInt(3) });
    try projection.update(view, .{ .answer = "before open\nwhile open\npublished in viewer" });
    try projection.update(view, .{ .status = .{ .done = .{} } });
    try inlineFrame(&s, a, rows, cols, null);
    try s.decoder.feed(&s, "q");
    try inlineFrame(&s, a, rows, cols, null);

    try inlineFrame(&s, a, 12, 48, null);
    try w.writeAll(v.ctlseqs.cursor_position_request);
    try inlineFrame(&s, a, 16, 48, .{ s.region.origin + vx.state.cursor.row, 0 });
    // Match the vaxis test TTY size for release.
    try inlineFrame(&s, a, 40, 80, null);
    Terminal.release(&s);
    Frame.printLate(&s);
    App.writeExitLine(w, .en, view.session_id, null);
    return w.buffered();
}

test "whole inline writer stream keeps live cells below committed rows" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    inline for (.{ .{ 40, 120 }, .{ 20, 60 } }) |size| {
        const name = std.fmt.comptimePrint("fixtures/inline-{d}x{d}.vt", .{ size[1], size[0] });
        const stream = try inlineStream(ar.allocator(), size[0], size[1]);
        try std.testing.expect(std.mem.find(u8, stream, "\u{273b}") == null);
        try std.testing.expectEqualSlices(u8, @embedFile(name), stream);
    }
}

test "viewer starts a drag on unchanged painted rows during streaming" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.closeOverlay();
    try projection.update(&s.view, .{ .status = .{ .working = .{} } });
    try projection.update(&s.view, .{ .user = "start\nalpha\nomega" });
    try projection.update(&s.view, .{ .text = "partial" });
    try s.decoder.feed(&s, "\x0f");
    const win = try Frame.sheet(a, 24, 8);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 3), "  alpha"));
    s.view.pending.clearRetainingCapacity();
    // Following the new tail would put a different line under the pointer.
    try projection.update(&s.view, .{ .text = "\nmore" });
    try s.decoder.feed(&s, "\x1b[<0;3;4M\x1b[<32;7;4M\x1b[<0;7;4m");
    try t.expectEqualStrings(try proto.clipboard(a, "alpha"), s.view.pending.items);
    // A second drag into the unpainted suffix must not copy even a prefix.
    s.view.pending.clearRetainingCapacity();
    try s.decoder.feed(&s, "\x1b[<0;3;5M\x1b[<32;7;7M\x1b[<0;7;7m");
    try t.expectEqual(0, s.view.pending.items.len);
    try t.expectEqualStrings("Selection cancelled: output changed", s.view.feedback.items);
}

test "chat still follows incoming rows after closing Transcript or Progress" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const body = try Frame.sheet(a, 30, 4);
    const panel = try Frame.sheet(a, 48, 10);
    for ([_][]const u8{ "\x0f\x1b[H", "\x14o" }) |open| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer s.closeOverlay();
        const chat = &s.view.ui.chat;
        try projection.update(&s.view, .{ .user = "request" });
        try projection.update(&s.view, .{ .text = "one\ntwo\nthree\nfour\nfive" });
        try history.paint(&s.view, chat, a, body, 0);
        try s.decoder.feed(&s, open);
        try s.overlay.?.render(&s.view, a, panel, s.view.palette());
        try projection.update(&s.view, .{ .text = "\nbehind panel" });
        try s.decoder.feed(&s, "q");
        try t.expect(s.overlay == null);
        try s.view.syncUi();
        try t.expect(chat.anchor == null);
        try history.paint(&s.view, chat, a, body, 0);
        try projection.update(&s.view, .{ .text = "\nafter close" });
        body.clear();
        try history.paint(&s.view, chat, a, body, 0);
        try t.expectEqualStrings("  after close", try screenRow(a, body, 3));
    }
}

test "viewer edge drags move one painted row despite new stream rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ false, true }) |upper| for ([_]usize{ 1, 2, 5 }) |added| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer s.closeOverlay();
        try projection.update(&s.view, .{ .user = "00\n01\n02\n03\n04\n05\n06\n07\n08\n09\n10\n11\n12\n13" });
        try projection.update(&s.view, .{ .text = "tail" });
        try s.decoder.feed(&s, "\x0f");
        const win = try Frame.sheet(a, 24, 8);
        const o = &s.overlay.?;
        try o.render(&s.view, a, win, s.view.palette());
        if (!upper) {
            try o.scroll(&s.view, -4);
            try o.render(&s.view, a, win, s.view.palette());
        }
        try t.expectEqualStrings(if (upper) "11" else "07", std.mem.sliceTo((try screenRow(a, win, 2))[2..], ' '));
        try s.decoder.feed(&s, "\x1b[<0;3;4M");
        for (0..added) |_| try projection.update(&s.view, .{ .text = "\nnew" });
        try s.decoder.feed(&s, if (upper) "\x1b[<32;4;3M" else "\x1b[<32;4;7M");
        try o.render(&s.view, a, win, s.view.palette());
        try t.expectEqualStrings(if (upper) "10" else "08", std.mem.sliceTo((try screenRow(a, win, 2))[2..], ' '));
    };
}

const ScrollChange = enum {
    open,
    preview,
    resize_width,
    resize_height,
    stream,
    retry,
    surface_switch,
    a_rewrap_and_resize,
    b_toggle_thinking_at_end,
    c_page_down_at_end,
    d_retry_answer_as_thought,
};

const page_up = "\x1b[5~";
const page_down = "\x1b[6~";
const wheel_up = "\x1b[<64;4;3M";

fn scrollAfter(change: ScrollChange, key: []const u8, paint_between: bool, full: bool) !@import("viewport.zig") {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const w = tty.writer();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, w);
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.closeOverlay();
    s.tty = &tty;
    s.terminal = &vx;
    s.held = true;
    // The test TTY reports 80x40. Only the preceding frame has the old size.
    const cols: u16 = if (change == .resize_width or change == .a_rewrap_and_resize) 32 else 80;
    const rows: u16 = if (change == .resize_height or change == .a_rewrap_and_resize) 74 else 40;
    s.view.ui.fullscreen = full;
    if (!full) try s.region.start(&vx, w, rows, cols, 0);
    var text: std.ArrayList(u8) = .empty;
    for (0..98) |n| try text.print(a, "a{d:0>2}{s}\n", .{ n, if (n < 17) " long enough to wrap at the old width" else "" });
    if (change == .b_toggle_thinking_at_end) _ = try s.view.block(.thought, text.items, false);
    const view = if (change == .preview) preview: {
        s.overlay = .{ .sessions = try Sessions.init(s.a, &.{.{ .id = "other", .first = "other" }}, .{ .current = "me", .now_ms = 2 }) };
        const picker = &s.overlay.?.sessions;
        picker.mode = .preview;
        const tv = try PanelIO.previewView(&s);
        try picker.showTranscript("", "other", tv, cols, "");
        break :preview tv;
    } else viewer: {
        if (!full) try s.decoder.feed(&s, "\x0f");
        break :viewer &s.view;
    };
    try projection.update(view, .{ .text = text.items });
    if (change != .open and change != .preview and change != .c_page_down_at_end) try Frame.paint(&s, a, w, rows, cols, null);
    switch (change) {
        .open, .preview, .resize_width, .resize_height, .a_rewrap_and_resize => {},
        .stream => try projection.update(&s.view, .{ .text = "new\nrows\n" }),
        .surface_switch => try history.followTail(&s.view, &s.view.ui.progress, a, try Frame.sheet(a, 32, 8)),
        .b_toggle_thinking_at_end => try s.decoder.feed(&s, "\x14"),
        .c_page_down_at_end => try s.decoder.feed(&s, page_down),
        .retry, .d_retry_answer_as_thought => {
            try s.decoder.feed(&s, page_up);
            try Frame.paint(&s, a, w, 40, 80, null);
            try projection.update(&s.view, .rollback);
            if (change == .d_retry_answer_as_thought) try projection.update(&s.view, .{ .reasoning = text.items });
            try projection.update(&s.view, .{ .text = text.items });
            if (change == .retry) try projection.update(&s.view, .{ .text = "extra\n" });
        },
    }
    if (paint_between) try Frame.paint(&s, a, w, 40, 80, null);
    if (paint_between and std.mem.startsWith(u8, key, wheel_up)) {
        // Even an offscreen refresh needs to allocate a screen.
        const saved = s.a;
        var counted = t.FailingAllocator.init(saved, .{});
        s.a = counted.allocator();
        defer s.a = saved;
        try s.decoder.feed(&s, key);
        try t.expectEqual(0, counted.allocations);
    } else try s.decoder.feed(&s, key);
    const vp = if (full) view.ui.chat else view.ui.transcript;
    try t.expect(history.ready(view, &vp));
    try Frame.paint(&s, a, w, 40, 80, null);
    if (full) {
        try t.expect(s.overlay == null and s.region.rows == 0);
        try t.expectEqualDeep(vp, view.ui.chat);
        return vp;
    }
    try t.expectEqualDeep(vp, view.ui.transcript);
    if (std.mem.eql(u8, key, page_up)) switch (change) {
        .d_retry_answer_as_thought => try t.expectEqual(0, vp.selection.port.top),
        .stream, .retry => {},
        else => try t.expectEqualStrings("  a25", try screenRow(a, vx.window(), vp.selection.port.y)),
    };
    if (change == .retry and std.mem.eql(u8, key, page_down)) try t.expectEqual(61, vp.selection.port.top);
    return vp;
}

test "fullscreen keeps a running group just below the prompt and Ctrl+B on status" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    const view = &s.view;
    view.ui.fullscreen = true;
    try projection.update(view, .{ .status = .{ .working = .{} } });
    try projection.update(view, .{ .user = "request" });
    try projection.update(view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo hello" } } });
    try projection.update(view, .{ .tool_started = "x" });
    const win = try Frame.sheet(a, 60, 12);
    for ([_]bool{ false, true }) |output| {
        if (output) {
            try projection.update(view, .{ .tool_preview = .{ .id = "x", .text = "hello\n", .total = 6 } });
            view.movable = .{ .token = moving_call.token, .start_ms = view.now() - 2001 };
        }
        try chrome.render(view, a, win, &s.editor);
        try t.expectEqualStrings("❯ request", try screenRow(a, win, 0));
        try t.expectEqualStrings("", try screenRow(a, win, 1));
        try t.expectEqualStrings("● Running 1 shell command… (Ctrl+O to expand)", try screenRow(a, win, 2));
        try t.expectEqualStrings("  ⎿  $ echo hello", try screenRow(a, win, 3));
        for (4..7) |y| try t.expectEqualStrings("", try screenRow(a, win, @intCast(y)));
        const status = try screenRow(a, win, 7);
        try t.expect(std.mem.find(u8, status, "echo hello") == null);
        try t.expectEqual(output, std.mem.find(u8, status, "Ctrl+B") != null);
    }
}

test "the model picker covers the bottom of fullscreen chat at its own height" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const w = tty.writer();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, w);
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.closeOverlay();
    s.tty = &tty;
    s.terminal = &vx;
    s.held = true;
    s.view.ui.fullscreen = true;
    var text: std.ArrayList(u8) = .empty;
    const long: [60]u8 = @splat('z');
    for (0..60) |n| try text.print(a, "chat {d:0>2} {s}\n", .{ n, long });
    try projection.update(&s.view, .{ .text = text.items });
    const rows = [_]@import("model_choice.zig").Row{.{ .model = "m", .notes = null, .levels = .full, .effort = .low, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null }};
    s.overlay = .{ .model = .{
        .arena = .init(s.a),
        .versions = @splat(null),
        .form = try @import("panel/model.zig").Form.init(&rows, "m", "m", .low, .model),
    } };
    const height = s.overlay.?.model.height();
    const title = i18n.of(.en).picker.switch_model;
    // The test TTY reports 80x40; one row is too short for the picker.
    for ([_]u16{ 40, 1 }) |total| {
        try Frame.paint(&s, a, w, total, 80, null);
        const top = total -| height;
        for (0..total) |y| {
            const line = try screenRow(a, vx.window(), @intCast(y));
            errdefer std.debug.print("rows={d}, y={d}: {s}\n", .{ total, y, line });
            try t.expectEqual(total == 40 and y == top + 1, std.mem.indexOf(u8, line, title) != null);
            try t.expectEqual(y < top, std.mem.indexOf(u8, line, "zzz") != null);
        }
        try t.expect(!vx.screen.cursor_vis);
    }
}

test "transcript scroll matches a paint between the change and the key" {
    for (std.enums.values(ScrollChange)) |change| {
        for ([_][]const u8{ page_up, page_down, "\x1b[H", "\x1b[F", wheel_up }) |key| {
            errdefer std.debug.print("change={t}, key={any}\n", .{ change, key });
            try std.testing.expectEqualDeep(try scrollAfter(change, key, true, false), try scrollAfter(change, key, false, false));
            if (change != .preview and change != .b_toggle_thinking_at_end) {
                try std.testing.expectEqualDeep(try scrollAfter(change, key, true, true), try scrollAfter(change, key, false, true));
            }
        }
    }
}

test "twenty wheel steps on unchanged rows move sixty lines without a paint" {
    const burst: [20][wheel_up.len]u8 = @splat(wheel_up.*);
    const vp = try scrollAfter(.open, std.mem.asBytes(&burst), true, false);
    try std.testing.expectEqual(1, vp.selection.port.top);
    const chat = try scrollAfter(.open, std.mem.asBytes(&burst), true, true);
    try std.testing.expectEqual(60, chat.selection.port.total - chat.selection.port.height - chat.selection.port.top);
}

test "viewer parity: retry replaces a streamed thought with an answer at the same byte" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.closeOverlay();
    var text: std.ArrayList(u8) = .empty;
    for (0..96) |n| try text.print(a, "row {d}\n", .{n});
    try projection.update(&s.view, .{ .reasoning = text.items });
    try s.decoder.feed(&s, "\x0f");
    const win = try Frame.sheet(a, 30, 9);
    const o = &s.overlay.?;
    try o.render(&s.view, a, win, s.view.palette());
    try o.scroll(&s.view, -30);
    try o.render(&s.view, a, win, s.view.palette());
    try t.expect(std.mem.endsWith(u8, try screenRow(a, win, 2), "row 60"));
    try projection.update(&s.view, .rollback);
    for (96..116) |n| try text.print(a, "row {d}\n", .{n});
    try projection.update(&s.view, .{ .text = text.items });
    try o.render(&s.view, a, win, s.view.palette());
    try t.expect(std.mem.endsWith(u8, try screenRow(a, win, 2), "row 60"));
}

test "viewer parity: an edge drag to the painted bottom follows new output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.closeOverlay();
    try projection.update(&s.view, .{ .user = "first\nsecond\nthird\nfourth\nfifth\nlast" });
    try s.decoder.feed(&s, "\x0f");
    const win = try Frame.sheet(a, 24, 8);
    const o = &s.overlay.?;
    try o.render(&s.view, a, win, s.view.palette());
    try s.decoder.feed(&s, "\x1b[A");
    try o.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("  fifth", try screenRow(a, win, 6));
    try s.decoder.feed(&s, "\x1b[<0;3;4M");
    try projection.update(&s.view, .{ .text = "stream" });
    try s.decoder.feed(&s, "\x1b[<32;4;7M");
    try o.render(&s.view, a, win, s.view.palette());
    try t.expect(std.mem.find(u8, try screenRow(a, win, 6), "stream") != null);
}

test "viewer parity: one Page Up from chat writes only the target frame" {
    try onePage(false);
    try onePage(true);
}

fn onePage(full: bool) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const w = tty.writer();
    const saved = capture(&tty, try a.alloc(u8, 128 * 1024));
    defer w.* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, w);
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.closeOverlay();
    s.tty = &tty;
    s.terminal = &vx;
    s.held = true;
    s.view.ui.fullscreen = full;
    if (!full) try s.region.start(&vx, w, 40, 80, 0);
    var text: std.ArrayList(u8) = .empty;
    for (0..100) |n| try text.print(a, "row {d}{s}\n", .{ n, if (n < 10) " wraps only at the narrower width" else "" });
    try projection.update(&s.view, .{ .user = text.items });
    const start = w.buffered().len;
    try s.decoder.feed(&s, "\x1b[5~");
    try Frame.paint(&s, a, w, 40, 80, null);
    try t.expectEqual(1, std.mem.count(u8, w.buffered()[start..], v.ctlseqs.sync_set));
    if (!full) return t.expectEqualStrings("  row 27", try screenRow(a, vx.window(), 2));
    const vp = &s.view.ui.chat;
    const port = &vp.selection.port;
    try t.expectEqual(port.height - 1, port.total - port.top - port.height);
    const top = port.top;
    try t.expectEqualStrings("  row 29", try screenRow(a, vx.window(), 0));
    const anchor = vp.anchor.?;
    try projection.update(&s.view, .{ .text = "another line" });
    try Frame.paint(&s, a, w, 20, 16, null);
    try t.expectEqualStrings("  row 29", try screenRow(a, vx.window(), 0));
    try t.expect(port.top > top);
    try t.expectEqualDeep(anchor, vp.anchor.?);
    try t.expectEqual(1, std.mem.count(u8, w.buffered(), v.ctlseqs.smcup));
    try t.expectEqual(0, std.mem.count(u8, w.buffered(), v.ctlseqs.rmcup));
    try t.expectEqual(0, s.view.ui.commit.block);
    try s.decoder.feed(&s, "\x1b[F");
    try t.expect(vp.anchor == null);
}

test "API key edits and rejected pastes never reach history, undo, transcript copy or the composer" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer Worker.stop(&s);
    s.overlay = .{ .settings = .{ .tab = .config } };
    const c = &s.overlay.?.settings.config;
    c.rows = &.{.{ .key = "api_key", .value = "none", .source = "" }};
    try s.decoder.feed(&s, "\r]]\x1b[B\x1b[200~bad\npaste\x1b[201~tail");
    try t.expectEqual(App.Config.Notice.bad_paste, c.notice);
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try s.decoder.feed(&s, "\x15\x1b[200~FQ7N4rKxb2Z9wGv8\x1b[201~\x02\x7f\x12\x10\x0f\x14");
    try t.expect(c.hidden.line.len != 0);
    try s.decoder.feed(&s, "\t\x1b[Z");
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try s.decoder.feed(&s, "example-replacement\x03");
    try t.expect(s.overlay == null);
    try t.expectEqual(0, s.editor.history.items.len);
    try t.expectEqual(0, s.editor.undo.items.len);
    try t.expectEqual(0, s.editor.bytes.items.len);
    try t.expectEqual(0, s.view.pending.items.len);
}

fn paintHits(app: *App, a: A, win: v.Window) !void {
    app.view.ui.hits = app.hits.?.begin(win, app.opened.load(.monotonic));
    defer app.view.ui.hits = null;
    try app.overlay.?.render(&app.view, a, win, app.view.palette());
    app.hits.?.publish();
}

test "painted clicks require a current same-cell release and survive cosmetic frames only" {
    const t = std.testing;
    const Hit = @import("hit.zig");
    var hits: Hit = .{};
    var app = testApp(undefined);
    app.hits = &hits;
    defer app.view.deinit();
    defer app.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try Frame.sheet(a, 80, 12);
    app.overlay = .{ .help = .{} };
    const down = "\x1b[<0;78;12M";
    const up = "\x1b[<0;78;12m";
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down ++ "\x1b[<0;77;12m" ++ down ++ "\x1b[<32;79;12M" ++ up);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down ++ "\x1b[200~" ++ down ++ up ++ "\x1b[201~" ++ up);
    try t.expect(app.overlay.? == .help);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down);
    try paintHits(&app, a, w.child(.{ .height = 10 }));
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, up ++ down);
    app.closeOverlay();
    app.overlay = .{ .help = .{} };
    // Release before the new opening publishes a replacement map.
    try app.decoder.feed(&app, up);
    try t.expect(app.overlay != null and app.overlay.? == .help);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down);
    app.closeOverlay();
    app.overlay = .{ .help = .{} };
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, up);
    try t.expect(app.overlay.? == .help);
    try app.decoder.feed(&app, down);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, up);
    try t.expect(app.overlay == null);
}

test "logs: the original serial must survive, first click picks and the second opens" {
    const t = std.testing;
    const Hit = @import("hit.zig");
    var hits: Hit = .{};
    var engine: rt = undefined;
    var app = testApp(&engine);
    app.hits = &hits;
    defer app.view.deinit();
    defer app.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try Frame.sheet(a, 100, 12);
    for ([_][]const u8{ "one", "two" }) |id| {
        try projection.update(&app.view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try projection.update(&app.view, .{ .tool_summary = .{ .id = id, .output = id, .bytes = 3, .code = 0, .failed = false, .ms = 1 } });
    }
    app.overlay = .{ .logs = .init(0, null) };
    const down = "\x1b[<0;4;4M";
    const up = "\x1b[<0;4;4m";
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down);
    std.mem.swap(usize, &app.view.calls.items[0], &app.view.calls.items[1]);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, up);
    try t.expectEqual(0, app.overlay.?.logs.picker.selected);
    try app.decoder.feed(&app, down ++ up ++ down ++ up); // no second action on the old map
    try t.expectEqual(1, app.overlay.?.logs.picker.selected);
    try paintHits(&app, a, w);
    try app.decoder.feed(&app, down ++ up);
    try t.expectEqualStrings("one", app.overlay.?.pager.text.body.text.items);
}

test "chat command labels match Enter completion, /help and the open transcript" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    for ([_]u16{ 60, 120 }) |cols| {
        var screen = try v.Screen.init(a, .{ .cols = cols, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
        const w: v.Window = .{ .screen = &screen, .width = cols, .height = 20, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
        try chrome.render(&s.view, a, w, &s.editor);
        try t.expect(std.mem.find(u8, try screenRow(a, w, 17), "/help for keys") != null);
        try s.decoder.feed(&s, "/help\r");
        try t.expect(s.overlay.? == .help);
        try s.decoder.feed(&s, "q/br");
        try chrome.render(&s.view, a, w, &s.editor);
        try t.expect(std.mem.find(u8, try screenRow(a, w, 14), "Enter complete") != null);
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("/branch ", s.editor.bytes.items);
        s.editor.clear(s.a);
        try s.decoder.feed(&s, "\x0f");
        try t.expect(s.overlay.? == .transcript);
        try s.decoder.feed(&s, "q");
    }
}

test "Chinese chat notices localize only UI text, never a command or a reply" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| for ([_]u16{ 60, 120 }) |cols| {
        var s = testApp(undefined);
        s.view.lang = lang;
        defer s.view.deinit();
        defer s.editor.deinit(s.a);
        var screen = try v.Screen.init(a, .{ .cols = cols, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
        const w: v.Window = .{ .screen = &screen, .width = cols, .height = 20, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
        try s.decoder.feed(&s, "\x03");
        try chrome.render(&s.view, a, w, &s.editor);
        const exit = try screenRow(a, w, 15);
        try t.expect(std.mem.find(u8, exit, "Ctrl+C") != null and std.mem.find(u8, exit, "again") == null);
        try s.decoder.feed(&s, "/copy\r");
        try t.expect(std.mem.find(u8, s.view.feedback.items, "answer") == null);
        try s.decoder.feed(&s, "/logs\r");
        s.editor.clear(s.a);
        try t.expect(std.mem.find(u8, s.view.hint.items, "history") == null);
        const data = "Message Hanu… (ctrl+o to expand)";
        try projection.update(&s.view, .{ .answer = data });
        try t.expectEqualStrings(data, s.view.blocks.items[0].doc.text.items);
        try s.decoder.feed(&s, "/copy\r");
        try t.expect(std.mem.find(u8, s.view.feedback.items, "copied") == null);
    };
}

test "primary model and effort clicks address terminal rows, change drafts only and hand back the mouse" {
    const t = std.testing;
    const Model = @import("panel/model.zig");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var rows = [_]App.ModelChoice.Row{ .{ .model = "atlas", .effort = .low, .levels = .initMany(&.{ .low, .high }), .context_window = 0, .context_budget = 0, .price = null, .notes = null, .max_tokens = null }, undefined };
    rows[1] = rows[0];
    rows[1].model = "月亮";
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    try app.region.start(&vx, &out.writer, 30, 60, 3);
    _ = try PanelClicks.init(&app, a, 60, 30); // the clock
    for ([_]Model.Mode{ .model, .effort }) |mode| {
        PanelClicks.ms += 500; // both panels paint Esc cancel in one cell
        app.overlay = .{ .model = .{ .form = try Model.Form.init(&rows, "atlas", "atlas", .low, mode), .arena = .init(t.allocator), .versions = @splat(null) } };
        const f = &app.overlay.?.model.form;
        for ([_][]const u8{ "月亮", "月亮", "high", "high", "Esc cancel" }) |label| {
            const model_row = std.mem.eql(u8, label, "月亮");
            if (mode == .effort and model_row) continue;
            try Frame.paint(&app, a, &out.writer, 30, 60, null);
            try t.expect(!vx.state.alt_screen and vx.state.mouse and app.region.origin != 0);
            var m_: @import("decoder.zig").Mouse = .{ .row = 0, .col = 0, .button = .left, .kind = .press };
            var found = false;
            for (0..vx.window().height) |y| {
                const line = try screenRow(a, vx.window(), @intCast(y));
                const i = std.mem.find(u8, line, label) orelse continue;
                m_.row = @intCast(y + app.region.origin);
                m_.col = theme.width(line[0..i]);
                found = true;
                break;
            }
            try t.expect(found);
            try app.event(.{ .mouse = m_ });
            m_.kind = .release;
            try app.event(.{ .mouse = m_ });
            if (model_row) try t.expectEqual(1, f.picker.selected);
            if (std.mem.eql(u8, label, "high")) try t.expect(f.effort == .high);
        }
        try t.expect(app.overlay == null);
        try Frame.paint(&app, a, &out.writer, 30, 60, null);
        try t.expect(!vx.state.mouse and hits.current().len == 0);
    }
}
const PanelClicks = struct {
    app: *App,
    a: A,
    win: v.Window,

    threadlocal var ms: i64 = 0;

    fn init(app: *App, a: A, width: u16, height: u16) !PanelClicks {
        const clock = try a.create(Io.VTable);
        clock.* = app.view.io.vtable.*;
        clock.now = struct {
            fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
                return .fromNanoseconds(ms * std.time.ns_per_ms);
            }
        }.now;
        app.view.io.vtable = clock;
        return .{ .app = app, .a = a, .win = try Frame.sheet(a, width, height) };
    }

    fn noWrite(_: *const anyopaque, _: A, _: App.Config.Request) !App.Config.Result {
        return error.UnexpectedConfigRequest;
    }

    fn press(p: PanelClicks, label: []const u8, offset: u16) !@import("decoder.zig").Mouse {
        ms += 500; // Allow time to read the next label.
        try paintHits(p.app, p.a, p.win);
        for (0..p.win.height) |row| {
            const y: u16 = @intCast(row);
            const line = try screenRow(p.a, p.win, y);
            const i = std.mem.find(u8, line, label) orelse continue;
            const x = theme.width(line[0..i]) + offset;
            var m_: @import("decoder.zig").Mouse = .{ .button = .left, .kind = .press, .row = y, .col = x };
            if (p.app.hits.?.current().at(m_) == null) continue;
            try p.app.event(.{ .mouse = m_ });
            m_.kind = .release;
            return m_;
        }
        std.debug.print("Missing painted label: {s}\n", .{label});
        return error.MissingControl;
    }
    fn click(p: PanelClicks, label: []const u8, offset: u16) !void {
        const release = try p.press(label, offset);
        try p.app.event(.{ .mouse = release });
    }
};

test "settings clicks: current tab, row, scalar preview, collection selection and review" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    app.config = .{ .ctx = &app, .apply = PanelClicks.noWrite };
    var rows = [_]App.Config.Row{
        .{ .group = .appearance, .key = "language", .value = "en", .source = "user", .changed = true, .choices = &.{ "en", "zh-TW", "zh-CN" } },
        .{ .group = .tools, .key = "skills_dirs", .value = "", .source = "user", .collection = true, .changed = true, .entries = &.{ .{ .name = "/one" }, .{ .name = "/two" } } },
    };
    for ([_]u16{ 60, 120 }) |width| {
        const p = try PanelClicks.init(&app, a, width, 30);
        app.overlay = .{ .settings = .{ .config = .{ .rows = &rows } } };
        defer app.closeOverlay();
        const s = &app.overlay.?.settings;
        const c = &s.config;
        try p.click("Config", 1);
        try t.expect(s.tab == .config);
        const release = try p.press("skills_dirs", 0);
        s.tab = .usage;
        try app.event(.{ .mouse = release });
        try t.expect(c.selected == 0);
        s.tab = .config;
        const old = try p.press("skills_dirs", 0);
        std.mem.swap(App.Config.Row, &rows[0], &rows[1]);
        try app.event(.{ .mouse = old });
        std.mem.swap(App.Config.Row, &rows[0], &rows[1]);
        try t.expect(c.selected == 0 and c.mode == .list);
        try p.click("skills_dirs", 0);
        try t.expect(c.selected == 1 and c.mode == .list);
        try p.click("skills_dirs", 0);
        try p.click("/two", 0);
        try t.expect(c.items.selected == 1 and c.mode == .collection);
        try p.click("/two", 0);
        try t.expect(c.mode == .entry);
        try p.click("/two", 2);
        try t.expectEqual(2, c.field.cursor);
        try p.click("Ctrl+B/F", 0);
        try t.expectEqual(1, c.field.cursor);
        try p.click("Ctrl+B/F", 7);
        try t.expectEqual(2, c.field.cursor);
        try p.click("Ctrl+G", 0);
        // An action on the old item may not remove the new selection.
        const drop = try p.press("d remove", 0);
        c.items.selected = 0;
        try app.event(.{ .mouse = drop });
        try t.expect(c.operation == .edit);
        try p.click("Ctrl+G", 0);
        try p.click("language", 0);
        try p.click("Enter edit", 0);
        try p.click("繁體中文", 3);
        try t.expect(c.choice.selected == 1);
        try p.click("Ctrl+G", 0);
        try p.click("Pending:", 0);
        try p.click("skills_dirs", 0);
        try p.click("skills_dirs", 0);
        try t.expect(c.mode == .review and c.review.selected == 1);
        const save = try p.press("Enter save", 1);
        c.review.selected = 0;
        try app.event(.{ .mouse = save });
        try t.expect(c.mode == .review and c.notice == .none);
        try p.click("Ctrl+G", 0);
        try p.click("Tab/", 1);
        try t.expect(s.tab == .usage);
        s.usage.mode = .agents;
        try p.click("Session", 0);
        try t.expect(s.usage.mode == .session);
        s.stats.state = .failed;
        try p.click("Stats", 0);
        try p.click("Models", 0);
        try t.expect(s.stats.mode == .models);
        try p.click("Esc close", 0);
        try t.expect(app.overlay == null);
    }
}

test "settings clicks: focus only for hidden input, CJK cursor, operations, HTTP and restart" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    app.config = .{ .ctx = &app, .apply = PanelClicks.noWrite };
    for ([_]u16{ 60, 120 }) |width| {
        const p = try PanelClicks.init(&app, a, width, 30);
        app.overlay = .{ .settings = .{ .tab = .config, .config = .{ .rows = &.{.{ .key = "api_key", .source = "", .value = "" }} } } };
        defer app.closeOverlay();
        const c = &app.overlay.?.settings.config;
        try p.click("API key", 0);
        try p.click("Save", 1);
        try t.expect(c.net.op == .save);
        try p.click("Save", 1);
        try t.expect(c.mode == .connect and c.net.op == .save);
        try p.click("Paste key", 1);
        try app.decoder.feed(&app, "\x1b[200~invented\x1b[201~");
        try p.click("*****", 1);
        try t.expectEqual(8, c.hidden.line.cursor);
        try p.click("base_url", 0);
        try app.decoder.feed(&app, "a台e\u{301}b");
        try t.expect(c.hidden.line.len == 0 and c.net.op == .keep);
        try p.click("a台", 2);
        try t.expectEqual(1, c.field.cursor);
        try p.click("a台", 4);
        try t.expectEqual(7, c.field.cursor);
        App.Config.Connection.edit(c, true);
        try p.click("Context window", 0);
        try t.expect(c.net.fieldAt(c.focus) == .context_window);
        try p.click("Efforts", 0);
        try app.decoder.feed(&app, "low,high");
        try p.click("Default effort", 0);
        try p.click("low" ++ kit.glyph.sep ++ "high", 0);
        try t.expectEqualStrings("low", c.net.fields.getPtrConst(.default_effort).text());
        c.mode = .summary;
        c.net.state.remote = true;
        try p.click("Enter continue", 0);
        try t.expect(c.mode == .http);
        try paintHits(&app, a, p.win);
        var actions: usize = 0;
        for (hits.current().entries[0..hits.current().len]) |e| if (e.cp == v.Key.enter) {
            try t.expect(e.row == 29);
            actions += 1;
        };
        try t.expectEqual(1, actions);
        // Clicking report text twice cannot approve HTTP.
        for (0..2) |_| {
            try app.decoder.feed(&app, "\x1b[<0;3;5M\x1b[<0;3;5m");
            try paintHits(&app, a, p.win);
        }
        try t.expect(c.mode == .http and c.notice == .none);
        c.busy = true;
        try paintHits(&app, a, p.win);
        for (hits.current().entries[0..hits.current().len]) |e| try t.expect(e.cp != v.Key.enter);
        c.busy = false;
        c.mode = .restart;
        try p.click("Restart now", 0);
        try p.click("Restart now", 0);
        try t.expect(c.net.restart and c.mode == .restart);
        const start = try p.press("Enter select", 1);
        c.net.restart = false;
        try app.event(.{ .mouse = start });
        try t.expect(c.mode == .restart);
        c.net.restart = true;
        try p.click("Later", 0);
        try p.click("Enter select", 0);
        try t.expect(c.mode == .list);
    }
}

test "settings clicks: a press at 499 ms cannot approve HTTP or save, one at 500 ms can" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    app.config = .{ .ctx = &app, .apply = PanelClicks.noWrite };
    const p = try PanelClicks.init(&app, a, 100, 30);
    for ([_]bool{ true, false }) |http| {
        app.overlay = .{ .settings = .{ .tab = .config } };
        defer app.closeOverlay();
        const c = &app.overlay.?.settings.config;
        c.rows = &.{
            .{ .key = "model", .source = "env", .env = "HANU_MODEL", .value = "atlas" },
            .{ .key = "skills_dirs", .group = .tools, .source = "user", .value = "", .changed = true },
        };
        c.mode = if (http) .summary else .list;
        c.net.state.remote = http;
        const up = try p.press(if (http) "Enter continue" else "Ctrl+S review", 0);
        try app.event(.{ .mouse = up });
        try t.expect(c.mode == if (http) App.Config.Mode.http else App.Config.Mode.review);
        try paintHits(&app, a, p.win);
        try t.expectEqual(v.Key.enter, hits.current().at(up).?.cp);
        var down = up;
        down.kind = .press;
        PanelClicks.ms += 499;
        var near = down;
        near.col += 2;
        for ([_]@TypeOf(down){ down, near }) |press| {
            try app.event(.{ .mouse = press });
            try t.expect(hits.press == null);
        }
        PanelClicks.ms += 1;
        try app.event(.{ .mouse = up });
        try t.expect(c.notice == .none);
        try app.event(.{ .mouse = down });
        try app.event(.{ .mouse = up });
        // The stub rejects the save request.
        try t.expect(c.notice == .failed);
    }
}

test "settings clicks: the collection mask focuses the hidden field without moving its cursor" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var app = testApp(undefined);
    defer app.view.deinit();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    const p = try PanelClicks.init(&app, ar.allocator(), 100, 30);
    app.overlay = .{ .settings = .{ .tab = .config } };
    defer app.closeOverlay();
    const c = &app.overlay.?.settings.config;
    c.rows = &.{.{ .key = "extra_headers", .source = "user", .value = "", .collection = true }};
    c.mode = .entry;
    c.hidden.line.set("invented");
    const release = try p.press("*****", 1);
    try t.expect(hits.current().at(release).?.target.control == .focus);
    try app.event(.{ .mouse = release });
    try t.expectEqual(1, c.focus);
    try t.expectEqual(8, c.hidden.line.cursor);
}

test "settings clicks: localized tabs and scrollbars follow the painted viewport" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |width| {
        app.view.lang = lang;
        const words = &i18n.of(lang).settings;
        const p = try PanelClicks.init(&app, a, width, 8);
        app.overlay = .{ .settings = .{ .tab = .usage, .config = .{ .rows = &.{.{ .key = "model", .value = "", .source = "user" }} } } };
        defer app.closeOverlay();
        const s = &app.overlay.?.settings;
        try p.click(words.tabs[0], theme.width(words.tabs[0]) - 1);
        try t.expect(s.tab == .status);
        try p.click(words.scroll, 2);
        try t.expectEqual(1, s.cursor().top);
        try p.click(words.scroll, 0);
        try t.expectEqual(0, s.cursor().top);
        try paintHits(&app, a, p.win);
        try app.event(.{ .mouse = .{ .button = .left, .kind = .press, .col = width - 1, .row = 2 } });
        try app.event(.{ .mouse = .{ .button = .left, .kind = .drag, .col = width - 1, .row = 6 } });
        try app.event(.{ .mouse = .{ .button = .left, .kind = .release, .col = width - 1, .row = 6 } });
        try t.expect(s.cursor().top > 0);
        try p.click(words.tabs[2], 0);
        try t.expect(s.tab == .usage);
        try p.click(words.switch_tab, 4);
        try t.expect(s.tab == .config);
    };
}

test "settings clicks: scope and embedded model use public IDs, never a screen row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Fixture = struct {
        fn apply(_: *const anyopaque, arena: A, req: App.Config.Request) !App.Config.Result {
            if (req.action != .scope) return error.UnexpectedConfigRequest;
            const rows = try arena.alloc(App.ModelChoice.Row, 2);
            rows[0] = .{ .model = "atlas", .effort = .low, .levels = .initMany(&.{ .low, .high }), .context_window = 0, .context_budget = 0, .price = null, .notes = null, .max_tokens = null };
            rows[1] = rows[0];
            rows[1].model = "月亮";
            return .{ .version = null, .rows = &.{.{ .key = "model", .value = "atlas", .source = "user" }}, .state = .{ .models = rows, .model = "atlas" } };
        }
    };
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.closeOverlay();
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    app.config = .{ .ctx = &app, .apply = Fixture.apply };
    app.overlay = .{ .settings = .{ .tab = .config, .config = .{ .rows = &.{.{ .key = "model", .value = "atlas", .source = "user" }} } } };
    const c = &app.overlay.?.settings.config;
    const p = try PanelClicks.init(&app, a, 60, 20);
    try p.click("Write to:", 0);
    try t.expect(c.scope == .project);
    try p.click("[ ] scope", 0);
    try t.expect(c.scope == .user);
    try p.click("model", 0);
    const old = try p.press("月亮", 3);
    c.net.state.models[1].model = "other";
    try app.event(.{ .mouse = old });
    try t.expect(c.net.form.?.picker.selected == 0);
    try p.click("other", 1);
    try p.click("other", 1);
    try p.click("high", 1);
    try p.click("high", 1);
    try t.expect(c.mode == .models and c.net.form.?.effort == .high and c.notice == .none);
    try p.click("e edit", 1);
    try t.expect(c.mode == .model_edit);
}

test "primary /resume clicks: the mouse is captured while open, and a reload between two clicks acts on no other row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    _ = try PanelClicks.init(&app, a, 80, 30); // the clock
    try app.region.start(&vx, &out.writer, 30, 80, 3);
    // The second row cannot be resumed, so opening it only says why.
    const list = [_]@import("panel/sessions_scan.zig").Session{
        .{ .id = "one", .first = "first session", .last_ms = 3 },
        .{ .id = "two", .first = "held elsewhere", .last_ms = 2, .busy = true },
        .{ .id = "three", .first = "third session", .last_ms = 1 },
    };
    app.overlay = .{ .sessions = try Sessions.init(t.allocator, &list, .{ .current = "me", .now_ms = 4 }) };

    const at = struct {
        fn row(app_: *App, a_: A, out_: *Io.Writer, label: []const u8) !@import("decoder.zig").Mouse {
            try Frame.paint(app_, a_, out_, 30, 80, null);
            for (0..app_.terminal.window().height) |y| {
                const line = try screenRow(a_, app_.terminal.window(), @intCast(y));
                const i = std.mem.find(u8, line, label) orelse continue;
                return .{ .row = @intCast(y + app_.region.origin), .col = theme.width(line[0..i]), .button = .left, .kind = .press };
            }
            return error.MissingControl;
        }
        fn click(app_: *App, m_: @import("decoder.zig").Mouse) !void {
            var event = m_;
            try app_.event(.{ .mouse = event });
            event.kind = .release;
            try app_.event(.{ .mouse = event });
        }
    };
    PanelClicks.ms = 1000;
    const held = try at.row(&app, a, &out.writer, "held elsewhere");
    try t.expect(!vx.state.alt_screen and vx.state.mouse);
    try at.click(&app, held);
    const s = &app.overlay.?.sessions;
    try t.expectEqualStrings("two", s.index.chosen().?.id);
    try t.expect(!s.refused);
    PanelClicks.ms += 100;
    _ = try at.row(&app, a, &out.writer, "held elsewhere");
    try at.click(&app, held);
    try t.expect(app.overlay != null and s.refused);

    // Read again between two clicks: another session now sits under the pointer.
    PanelClicks.ms += 1000;
    const third = try at.row(&app, a, &out.writer, "third session");
    try at.click(&app, third);
    try t.expectEqualStrings("three", s.index.chosen().?.id);
    s.deinit();
    s.* = try Sessions.init(t.allocator, &.{ list[0], list[1], .{ .id = "four", .first = "fourth session", .last_ms = 1 } }, .{ .current = "me", .now_ms = 4 });
    PanelClicks.ms += 100;
    _ = try at.row(&app, a, &out.writer, "fourth session");
    try at.click(&app, third);
    try t.expectEqualStrings("one", s.index.chosen().?.id);

    // A footer hint acts as its key, and closing hands the mouse back.
    PanelClicks.ms += 1000;
    try at.click(&app, try at.row(&app, a, &out.writer, "Esc close"));
    try t.expect(app.overlay == null);
    try Frame.paint(&app, a, &out.writer, 30, 80, null);
    try t.expect(!vx.state.mouse and hits.current().len == 0);
}

test "/resume clicks: the 500 ms guard outlasts a filter typed between two clicks and leaving the preview" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    var hits: @import("hit.zig") = .{};
    app.hits = &hits;
    _ = try PanelClicks.init(&app, a, 120, 30); // the clock
    try app.region.start(&vx, &out.writer, 30, 120, 3);
    const list = [_]@import("panel/sessions_scan.zig").Session{
        .{ .id = "drop", .first = "drop new", .last_ms = 3 },
        .{ .id = "mid", .first = "keep mid", .last_ms = 2 },
        .{ .id = "old", .first = "keep old", .last_ms = 1 },
    };
    app.overlay = .{ .sessions = try Sessions.init(t.allocator, &list, .{ .current = "me", .now_ms = 4 }) };
    const Mouse = @import("decoder.zig").Mouse;
    const at = struct {
        fn cell(app_: *App, a_: A, out_: *Io.Writer, label: []const u8) !Mouse {
            try Frame.paint(app_, a_, out_, 30, 120, null);
            const origin = if (app_.terminal.state.alt_screen) 0 else app_.region.origin;
            for (0..app_.terminal.window().height) |y| {
                const line = try screenRow(a_, app_.terminal.window(), @intCast(y));
                const i = std.mem.find(u8, line, label) orelse continue;
                return .{ .row = @intCast(y + origin), .col = theme.width(line[0..i]), .button = .left, .kind = .press };
            }
            return error.MissingControl;
        }
        fn click(app_: *App, m_: Mouse) !void {
            var event = m_;
            try app_.event(.{ .mouse = event });
            event.kind = .release;
            try app_.event(.{ .mouse = event });
        }
    };
    PanelClicks.ms = 1000;
    try app.event(.{ .key = .{ .k = .{ .codepoint = v.Key.down }, .pasted = false } });
    const first = try at.cell(&app, a, &out.writer, "drop new");
    try at.click(&app, first);
    for ("keep") |c| try app.event(.{ .key = .{ .k = .{ .codepoint = c, .text = &.{c} }, .pasted = false } });
    PanelClicks.ms += 165;
    try t.expectEqual(first.row, (try at.cell(&app, a, &out.writer, "keep mid")).row);
    try app.event(.{ .mouse = first });
    try t.expect(hits.press == null);

    PanelClicks.ms += 1000;
    _ = try app.overlay.?.sessions.key(.{ .codepoint = v.Key.space }, false);
    const back = try at.cell(&app, a, &out.writer, "Esc back");
    try at.click(&app, back);
    try t.expectEqual(.list, app.overlay.?.sessions.mode);
    PanelClicks.ms += 156;
    const under = try at.cell(&app, a, &out.writer, "Enter resume");
    try t.expectEqual(back.row, under.row);
    try app.event(.{ .mouse = back });
    try t.expect(hits.press == null);
    PanelClicks.ms += 500;
    try app.event(.{ .mouse = back });
    try t.expect(hits.press != null);
}

test "only Enter in the editor runs `!`; a leading space, a hidden paste, a queued draft and the command line send text" {
    const t = std.testing;
    const Trace = struct {
        app: *App,
        users: std.ArrayList(u8) = .empty,

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) try self.users.print(t.allocator, "{s}|", .{e.user});
            if (e == .connecting) return error.StopBeforeTransport;
            try Worker.observe(self.app, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = edit_opts;
    opts.link.key = "fixture";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer Worker.stop(&s);
    var trace: Trace = .{ .app = &s };
    defer trace.users.deinit(t.allocator);
    r.observer = .{ .ptr = &trace, .receive = Trace.receive };

    const pasted = "! touch pasted" ++ comptime rep("\n", 20);
    const hidden = "touch hidden" ++ comptime rep("\n", 20);
    for ([_][]const u8{ " ! touch space\r", "\x1b[200~" ++ pasted ++ "\x1b[201~\r", "!\x1b[200~" ++ hidden ++ "\x1b[201~\r" }) |typed| {
        try s.decoder.feed(&s, typed);
        s.worker.?.await(t.io);
        try t.expect(try Worker.joinFinished(&s));
    }
    s.initial = "! touch argument";
    try s.decoder.feed(&s, "x");
    s.worker.?.await(t.io);
    try t.expect(try Worker.joinFinished(&s));
    try t.expectEqualStrings(" ! touch space|" ++ pasted ++ "|!" ++ hidden ++ "|! touch argument|", trace.users.items);
    try t.expectEqual(0, r.unsent.results.items.len);
    s.editor.clear(s.a);

    // Nothing to run: the draft stays.
    try s.decoder.feed(&s, "!  \r");
    try t.expect(s.worker == null);
    try t.expectEqualStrings("!  ", s.editor.bytes.items);
    s.editor.clear(s.a);

    // Refused while a turn runs, with the draft kept and nothing queued.
    s.worker = .{ .any_future = null, .result = {} };
    s.finished.store(false, .release);
    try s.decoder.feed(&s, "! echo ran\r");
    try t.expectEqualStrings("! echo ran", s.editor.bytes.items);
    try t.expectEqualStrings(i18n.of(.en).shell.busy, s.view.hint.items);
    try t.expect(r.queue.popCommandMatching(s.io, .all) == null);
    s.worker = null;

    try s.decoder.feed(&s, "\r");
    s.worker.?.await(t.io);
    try t.expect(try Worker.joinFinished(&s));
    try t.expect(s.editor.bytes.items.len == 0 and s.view.status == .idle);
    try t.expectEqualStrings("! echo ran", s.editor.history.items[s.editor.history.items.len - 1]);
    try t.expectEqualStrings("echo ran", r.unsent.results.items[0].command);
    const cell = &s.view.blocks.items[s.view.blocks.items.len - 1];
    try t.expect(cell.typed == .unsent and cell.state == .ok);
    // It is out of a later cancel's reach, and /tui must not lose it.
    projection.dropUnpublished(&s.view);
    try t.expectEqual(.bash, s.view.blocks.items[s.view.blocks.items.len - 1].kind);
    try t.expectEqualStrings(i18n.of(.en).shell.unsent, (try s.unsettled()).?);
    // Nor may a restart from /config.
    s.overlay = .{ .settings = .{ .tab = .config } };
    const config = &s.overlay.?.settings.config;
    config.rows = &.{.{ .key = "transport", .value = "sse", .source = "user" }};
    config.mode = .restart;
    config.net.restart = true;
    config.net.visible = true;
    try s.decoder.feed(&s, "\r");
    try t.expect(!s.quitting and s.next == null and s.overlay == null);
    try t.expectEqualStrings(i18n.of(.en).shell.unsent, s.view.hint.items);

    // 32 wait: the next one is refused with its draft.
    try r.unsent.results.appendNTimes(r.unsent.mem.allocator(), r.unsent.results.items[0], 31);
    try s.decoder.feed(&s, "! true\r");
    try t.expect(s.worker == null);
    try t.expectEqualStrings("! true", s.editor.bytes.items);
    try t.expectEqualStrings(i18n.of(.en).shell.unsent, s.view.hint.items);

    // Leaving the branch drops them, and the screen says so.
    try r.post(.{ .branch = .{ .name = "other" } });
    try r.drainCommands();
    try t.expectEqual(0, r.unsent.results.items.len);
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, i18n.of(.en).shell.dropped));
}

test "a command being typed shows `!` for the prompt, what Enter does and where passwords go" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.editor.set(s.a, "! ls 界");
    for ([_]u16{ 120, 60 }) |cols| for (std.enums.values(i18n.Language)) |lang| {
        s.view.lang = lang;
        const words = &i18n.of(lang).shell;
        const win = try Frame.sheet(a, cols, 16);
        try chrome.render(&s.view, a, win, &s.editor);
        try t.expectEqualStrings("! ls 界", try screenRow(a, win, 13));
        try t.expectEqualDeep(s.view.palette().warning, win.readCell(0, 13).?.style.fg);
        try t.expect(std.mem.find(u8, try screenRow(a, win, 15), words.run) != null);
        const status = try screenRow(a, win, 11);
        try t.expect(std.mem.find(u8, status, words.hint) != null);
    };
    s.view.status = .working;
    const win = try Frame.sheet(a, 120, 16);
    try chrome.render(&s.view, a, win, &s.editor);
    for (0..16) |y| {
        const row = try screenRow(a, win, @intCast(y));
        for ([_][]const u8{ i18n.of(s.view.lang).shell.run, i18n.of(s.view.lang).shell.hint }) |text| try t.expect(std.mem.find(u8, row, text) == null);
    }
}

const fb_test_project_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const FbTestApp = struct {
    tmp: std.testing.TmpDir,
    data_root: ?[:0]u8 = null,
    env: std.process.Environ.Map,
    r: rt,
    s: App,

    fn init(f: *FbTestApp, cfg: struct { with_store: bool = true, rsi_mode: m.RsiMode = .manual }) !void {
        const t = std.testing;
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.data_root = if (cfg.with_store) blk: {
            try f.tmp.dir.createDirPath(t.io, "data");
            break :blk try f.tmp.dir.realPathFileAlloc(t.io, "data", t.allocator);
        } else null;
        errdefer if (f.data_root) |p| t.allocator.free(p);
        f.env = std.process.Environ.Map.init(t.allocator);
        errdefer f.env.deinit();
        var opts = edit_opts;
        opts.data_root = f.data_root;
        opts.project_key = fb_test_project_key;
        opts.rsi_mode = cfg.rsi_mode;
        f.s = testApp(undefined);
        errdefer f.s.view.deinit();
        f.r = try rt.init(t.allocator, t.io, f.tmp.dir, &f.env, "/", opts, false, .{});
        f.s.engine = &f.r;
        f.r.observer = Worker.observer(&f.s);
    }

    fn submit(f: *FbTestApp, cmd: []const u8) !void {
        try f.s.editor.set(f.s.a, cmd);
        try Commands.submit(&f.s, cmd);
    }

    fn setActive(f: *FbTestApp, turn: ?rt.ActiveTurn) void {
        f.s.worker = .{ .any_future = null, .result = {} };
        f.s.finished.store(false, .release);
        f.r.active_turn = turn;
    }

    fn deinit(f: *FbTestApp) void {
        Worker.stop(&f.s);
        f.r.deinit();
        f.s.view.deinit();
        f.env.deinit();
        if (f.data_root) |p| std.testing.allocator.free(p);
        f.tmp.cleanup();
    }
};

test "/fb quick forms and /feedback alias submit non-blocking while idle and during an active turn" {
    const t = std.testing;
    const uf = m.user_feedback;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var f: FbTestApp = undefined;
    try f.init(.{});
    defer f.deinit();
    const s, const r = .{ &f.s, &f.r };

    const cases = [_]struct { cmd: []const u8, rating: uf.Rating, kind: uf.Kind, note: []const u8 }{
        .{ .cmd = "/fb + crisp answer", .rating = .up, .kind = .unknown, .note = "crisp answer" },
        .{ .cmd = "/fb - missed edge case", .rating = .down, .kind = .unknown, .note = "missed edge case" },
        .{ .cmd = "/fb bug crashed on paste", .rating = .down, .kind = .hanu_bug, .note = "crashed on paste" },
        .{ .cmd = "/fb model wrong flag", .rating = .down, .kind = .model, .note = "wrong flag" },
        .{ .cmd = "/feedback + alias works", .rating = .up, .kind = .unknown, .note = "alias works" },
    };
    for (cases) |c| {
        try f.submit(c.cmd);
        try t.expectEqual(@as(usize, 0), s.editor.bytes.items.len);
    }
    try t.expectEqualDeep(rt.FlushSummary{}, r.flushFeedback(2000));
    try t.expect(s.fb_in_flight == 0 and s.fb_failed == 0);
    try t.expectEqualStrings(i18n.of(.en).feedback.saved, s.view.feedback.items);

    // Active-turn non-blocking submission: queues via mailbox without waiting on turn worker.
    f.setActive(.{ .turn_seq = 1, .origin = .human, .start_head = .root, .first_node = 0 });
    defer r.active_turn = null;
    try f.submit("/fb + mid turn");
    try t.expect(s.editor.bytes.items.len == 0 and s.fb_in_flight == 1);
    s.worker = null;

    try r.drainCommands();
    try t.expectEqualDeep(rt.FlushSummary{}, r.flushFeedback(2000));
    try t.expectEqual(@as(usize, 0), s.fb_in_flight);
    try t.expectEqualStrings(i18n.of(.en).feedback.saved_pending, s.view.feedback.items);

    const raw = try f.tmp.dir.readFileAlloc(t.io, "data/feedback/" ++ fb_test_project_key ++ ".jsonl", a, .limited(64 * 1024));
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const env_rec = try uf.Envelope.decode(a, line);
        if (env_rec.payload != .feedback) continue;
        const fb = env_rec.payload.feedback;
        try t.expectEqual(uf.Source.human, fb.source);
        if (count < cases.len) {
            try t.expect(fb.rating == cases[count].rating and fb.kind == cases[count].kind);
            try t.expectEqualStrings(cases[count].note, fb.note.?);
        } else {
            try t.expect(fb.rating == .up and fb.binding == .pending);
            try t.expectEqualStrings("mid turn", fb.note.?);
        }
        count += 1;
    }
    try t.expectEqual(cases.len + 1, count);
}

test "RSI off refuses /fb with a localized notice and no picker" {
    const t = std.testing;
    var f: FbTestApp = undefined;
    try f.init(.{ .with_store = false, .rsi_mode = .off });
    defer f.deinit();
    const s = &f.s;
    const disabled = i18n.of(s.view.lang).feedback.disabled;
    for ([_][]const u8{ "/fb", "/fb + good" }, 0..) |cmd, i| {
        try f.submit(cmd);
        try t.expect(s.overlay == null);
        try t.expectEqualStrings(cmd, s.editor.bytes.items);
        try t.expectEqualStrings(disabled, if (i == 0) s.view.hint.items else s.view.feedback.items);
    }
}

test "/fb refusals (invalid usage, oversized or invalid note, queue full, unavailable) keep draft intact" {
    const t = std.testing;
    var f: FbTestApp = undefined;
    try f.init(.{ .with_store = false }); // data_root = null forces FeedbackUnavailable on idle submit
    defer f.deinit();
    const s, const r = .{ &f.s, &f.r };
    const words = &i18n.of(.en).feedback;

    // 1-3. Unknown subcommand, oversized note (> 1024 B), and invalid UTF-8 note keep draft & cursor intact.
    const long_cmd = "/fb + " ++ comptime rep("x", m.user_feedback.max_note_bytes + 1);
    for ([_]struct { cmd: []const u8, hint: []const u8 }{
        .{ .cmd = "/fb unknown note", .hint = words.usage },
        .{ .cmd = long_cmd, .hint = words.note_too_long },
        .{ .cmd = "/fb - \xff\xfe", .hint = words.note_invalid },
    }) |case| {
        try s.editor.set(s.a, case.cmd);
        s.editor.cursor = 5;
        try Commands.submit(s, case.cmd);
        try t.expectEqualStrings(case.cmd, s.editor.bytes.items);
        try t.expect(s.editor.cursor == 5 and s.fb_in_flight == 0);
        try t.expectEqualStrings(case.hint, s.view.hint.items);
    }

    // 4-5. Synchronous FeedbackUnavailable keeps draft, and bare /fb picker stays open with inline notice.
    try f.submit("/fb + no store");
    try t.expectEqualStrings("/fb + no store", s.editor.bytes.items);
    try t.expectEqualStrings(words.unavailable, s.view.feedback.items);
    try t.expect(s.fb_in_flight == 0 and s.fb_failed >= 1);

    try Commands.submit(s, "/fb");
    try t.expect(s.overlay != null and s.overlay.? == .feedback);
    try s.decoder.feed(s, "\r");
    try t.expect(s.overlay != null and s.overlay.? == .feedback);
    try t.expectEqualStrings(words.unavailable, s.overlay.?.feedback.notice());
    try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.escape }, .pasted = false } });
    try t.expect(s.overlay == null);

    // 6. Mailbox QueueFull during active turn keeps draft and does not leak fb_in_flight.
    f.setActive(null);
    while (r.post(.feedback_targets)) |_| {} else |err| try t.expectEqual(error.QueueFull, err);
    for ([_][]const u8{ "/fb + queued full", "/fb" }) |cmd| {
        try f.submit(cmd);
        try t.expectEqualStrings(cmd, s.editor.bytes.items);
        try t.expectEqualStrings(words.queue_full, s.view.hint.items);
        try t.expect(s.fb_in_flight == 0 and s.overlay == null);
    }
    s.worker = null;
    while (r.queue.popCommandMatching(t.io, .all) != null) {}
}

test "an earlier failed write does not refuse the next idle /fb" {
    const t = std.testing;
    var f: FbTestApp = undefined;
    try f.init(.{});
    defer f.deinit();
    const s, const r = .{ &f.s, &f.r };

    // A file in place of the feedback directory fails the first write, whose answer waits in the mailbox.
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/feedback", .data = "" });
    try f.submit("/fb + first");
    for (0..5000) |_| {
        if (r.mail().receipts) break;
        try Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expect(r.mail().receipts and s.fb_in_flight == 1 and s.fb_failed == 0);
    try f.tmp.dir.deleteFile(t.io, "data/feedback");

    try f.submit("/fb + second");
    try t.expectEqualStrings("", s.editor.bytes.items);
    try t.expectEqual(1, s.fb_failed);
    try t.expectEqual(0, r.flushFeedback(5000).unsaved);
    try t.expectEqual(0, s.fb_in_flight);
    try t.expectEqualStrings(i18n.of(.en).feedback.saved, s.view.feedback.items);
}

test "bare /fb opens target picker while idle and active, submits non-blocking on Enter, and cancels on Esc" {
    const t = std.testing;
    const uf = m.user_feedback;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var f: FbTestApp = undefined;
    try f.init(.{});
    defer f.deinit();
    const s, const r = .{ &f.s, &f.r };

    // 1. Bare /fb while idle opens Overlay.feedback immediately with index 0 selected, Esc cancels.
    try f.submit("/fb");
    try t.expect(s.editor.bytes.items.len == 0 and s.overlay != null and s.overlay.? == .feedback);
    try t.expect(s.overlay.?.feedback.picker.selected == 0 and s.overlay.?.feedback.choices.len >= 2);
    try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.escape }, .pasted = false } });
    try t.expect(s.overlay == null);

    // 2. Bare /feedback while active turn requests targets asynchronously, installs picker, submits on Enter.
    f.setActive(.{ .turn_seq = 2, .origin = .human, .start_head = .root, .first_node = 0, .current_call_id = "call-9", .current_call_cmd = "zig build" });
    defer r.active_turn = null;
    try Commands.submit(s, "/feedback");
    try t.expect(s.overlay == null);
    try r.drainCommands();
    try t.expect(s.overlay != null and s.overlay.? == .feedback);
    try t.expect(s.overlay.?.feedback.picker.selected == 0 and s.overlay.?.feedback.choices[0].live);

    try s.decoder.feed(s, "+]\tpicker works\r");
    try t.expect(s.overlay == null and s.fb_in_flight == 1);
    s.worker = null;
    try r.drainCommands();
    try t.expectEqualDeep(rt.FlushSummary{}, r.flushFeedback(2000));
    try t.expectEqual(@as(usize, 0), s.fb_in_flight);

    const raw = try f.tmp.dir.readFileAlloc(t.io, "data/feedback/" ++ fb_test_project_key ++ ".jsonl", a, .limited(64 * 1024));
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    const rec = (try uf.Envelope.decode(a, lines.next().?)).payload.feedback;
    try t.expect(rec.rating == .up and rec.kind == .model and rec.target.type == .tool_call);
    try t.expectEqualStrings("picker works", rec.note.?);
    try t.expectEqualStrings("call-9", rec.target.call_id.?);
}

test "exit feedback warning formats unsaved and failed counts across all languages" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    for (std.enums.values(m.Language)) |lang| {
        const prefix = i18n.of(lang).feedback.exit_prefix;
        for ([_]struct { u: usize, f: usize, sep: bool, nums: []const []const u8 }{
            .{ .u = 0, .f = 0, .sep = false, .nums = &.{} },
            .{ .u = 1, .f = 0, .sep = false, .nums = &.{} },
            .{ .u = 3, .f = 0, .sep = false, .nums = &.{"3"} },
            .{ .u = 0, .f = 1, .sep = false, .nums = &.{} },
            .{ .u = 2, .f = 4, .sep = true, .nums = &.{ "2", "4" } },
        }) |c| {
            var w = Io.Writer.fixed(&buf);
            App.writeFeedbackExitWarning(&w, lang, c.u, c.f);
            const out = w.buffered();
            if (c.u == 0 and c.f == 0) {
                try t.expectEqual(@as(usize, 0), out.len);
            } else {
                try t.expect(std.mem.startsWith(u8, out, prefix) and std.mem.endsWith(u8, out, "\n"));
                try t.expectEqual(c.sep, std.mem.find(u8, out, kit.glyph.sep) != null);
                for (c.nums) |n| try t.expect(std.mem.find(u8, out, n) != null);
            }
        }
    }
}

test "pane preview reads only at poll deadlines, never during paint or after closing" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = testApp(undefined);
    defer s.view.deinit();
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    s.view.ui.fullscreen = true;
    s.view.session_dir = tmp.dir;
    var task: rt.TaskView = .init("bg-5-2-1", 60);
    task.state = .running;
    task.preview("make");
    task.progress = .{ .saved_bytes = 6, .observed_bytes = 6 };
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-5-2-1");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "first\n" });
    try @import("tasks_view.zig").setTasks(&s.view, .{ .rows = &.{task}, .total = 1 });
    s.overlay = overlays.progressView(&s.view);
    s.fitPane(121);
    const p = s.visibleProgress().?;
    _ = try p.key(&s.view, .{ .codepoint = '2' });
    try t.expect(Worker.watching(&s));
    try Worker.pollTasks(&s, 1000);
    try t.expectEqualStrings("first\n", s.view.ui.followed.raw.items);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "other\n" });
    const w = try Frame.sheet(a, 56, 14);
    for ([_]struct { i64, []const u8 }{ .{ 1999, "first\n" }, .{ 2000, "other\n" } }) |step| {
        try Worker.pollTasks(&s, step[0]);
        try p.render(a, w, &s.view);
        try t.expectEqualStrings(step[1], s.view.ui.followed.raw.items);
        try t.expectEqualStrings(step[1][0..1], w.readCell(5, 11).?.char.grapheme);
    }
    s.poll_wait = true;
    s.view.task_cursor = 100;
    p.cursor = 100;
    try s.decoder.feed(&s, "\x14");
    try t.expect(!Worker.watching(&s) and s.view.task_cursor == 0);
    try t.expectEqual(-1, Worker.pollWait(&s, -1));
}
