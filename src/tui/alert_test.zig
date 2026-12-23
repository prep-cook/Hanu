//! When a notification goes out, what it says and through which channel.

const std = @import("std");
const t = std.testing;
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const App = @import("app.zig");
const Alert = @import("alert.zig");
const Worker = @import("worker.zig").Worker(App);
const projection = @import("projection.zig");
const app_test = @import("app_test.zig");

test "the channel follows the setting, tmux and the terminal's name" {
    for ([_]struct { program: []const u8, term: []const u8, osc: bool }{
        .{ .program = "ghostty", .term = "xterm-ghostty", .osc = true },
        .{ .program = "", .term = "xterm-kitty", .osc = true },
        .{ .program = "iTerm.app", .term = "xterm-256color", .osc = true },
        .{ .program = "WezTerm", .term = "xterm-256color", .osc = true },
        .{ .program = "", .term = "xterm-sumie", .osc = true },
        .{ .program = "Apple_Terminal", .term = "xterm-256color", .osc = false },
        .{ .program = "", .term = "linux", .osc = false },
    }) |c| {
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        try env.put("TERM_PROGRAM", c.program);
        try env.put("TERM", c.term);
        try t.expect((Alert.channel(.auto, &env, false, false).? != .bell) == c.osc);
        const sumie = std.mem.eql(u8, c.term, "xterm-sumie");
        try t.expect((Alert.channel(.auto, &env, false, true).? != .bell) == (c.osc and !sumie));
        try t.expect(Alert.channel(.auto, &env, true, false).? == .bell);
        try t.expect(Alert.channel(.bell, &env, false, false).? == .bell);
        try t.expect(Alert.channel(.off, &env, false, false) == null);
    }
}

test "the text names the directory and says done, failed or blocked, only from 10 s on" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { []const u8, Alert, @FieldType(App.Preferences, "language") }{
        .{ "\x1b]9;Hanu · demo · 完成，3 分 12 秒\x1b\\", .{ .what = .done, .ms = 192_400 }, .@"zh-TW" },
        .{ "\x1b]9;Hanu · demo · 失敗，10 秒\x1b\\", .{ .what = .failed, .ms = 10_000 }, .@"zh-TW" },
        .{ "\x1b]9;Hanu · demo · 需要你處理\x1b\\", .{ .what = .blocked, .ms = 10_000 }, .@"zh-TW" },
        .{ "\x1b]9;Hanu · demo · Action needed\x1b\\", .{ .what = .blocked, .ms = null }, .en },
        .{ "\x1b]9;Hanu · demo · Done, 3m 12s\x1b\\", .{ .what = .done, .ms = 192_400 }, .en },
    }) |c| {
        try t.expectEqualStrings(c[0], (try c[1].record(a, .osc9, c[2], "/home/me/demo")).?);
        try t.expectEqualStrings("\x07", (try c[1].record(a, .bell, c[2], "/home/me/demo")).?);
        try t.expect(try c[1].record(a, null, c[2], "/home/me/demo") == null);
    }
    for ([_]@FieldType(Alert, "what"){ .done, .failed, .blocked }) |what|
        try t.expect(try (Alert{ .what = what, .ms = 9_999 }).record(a, .bell, .en, "/x") == null);
    // A name cannot end the sequence or start another.
    try t.expectEqualStrings("\x1b]9;Hanu · a]0;b · Action needed\x1b\\", (try (Alert{ .what = .blocked, .ms = null }).record(a, .osc9, .en, "/x/a\x07\x1b]0;b\n")).?);
    try t.expectEqualStrings("\x1b]9;Hanu · / · Action needed\x1b\\", (try (Alert{ .what = .blocked, .ms = null }).record(a, .osc9, .en, "/")).?);
    // A long directory is cut, not the result.
    try t.expectEqualStrings("\x1b]9;Hanu · " ++ @as([96]u8, @splat('d')) ++ " · Action needed\x1b\\", (try (Alert{ .what = .blocked, .ms = null }).record(a, .osc9, .en, "/x/" ++ @as([255]u8, @splat('d')))).?);
}

test "a focus report decides who is away; without one, 10 s without a key do" {
    try t.expect(Alert.away(false, 0) and !Alert.away(true, 60_000));
    try t.expect(Alert.away(null, 10_000) and !Alert.away(null, 9_999));
}

test "one notification per turn end: never for a cancel or a status query, and an auto-wake replaces the earlier one" {
    const Stop = struct {
        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            if (e == .connecting) return error.StopBeforeTransport;
            return Worker.observe(ptr, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var s = app_test.testApp(undefined);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &s, .receive = Stop.receive });
    defer engine.deinit();
    s.engine = &engine;
    defer s.view.deinit();
    defer Worker.stop(&s);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var output: [1024]u8 = undefined;
    const saved = tty.writer().*;
    tty.writer().* = .fixed(&output);
    defer tty.writer().* = saved;
    s.tty = &tty;
    s.held = true;
    s.view.ready = true;
    const bells = struct {
        fn sent(app: *App) !usize {
            try Alert.send(app);
            defer app.tty.writer().end = 0;
            return std.mem.count(u8, app.tty.writer().buffered(), "\x07");
        }
        fn turn(app: *App, status: @FieldType(rt.Report, "status")) !void {
            try projection.update(&app.view, .{ .status = .{ .working = .{} } });
            app.view.alert_since -= 20_000;
            try projection.update(&app.view, .{ .status = status });
        }
    };
    try bells.turn(&s, .{ .done = .{} });
    try t.expectEqual(1, try bells.sent(&s));
    try s.event(.query);
    try t.expectEqual(0, try bells.sent(&s));
    try bells.turn(&s, .idle); // cancelled, or a command the user typed
    try t.expectEqual(0, try bells.sent(&s));
    try projection.update(&s.view, .{ .status = .{ .@"error" = .{} } }); // no turn ran
    try t.expectEqual(0, try bells.sent(&s));
    // Blocked before the first request: no turn, so no length to compare.
    try projection.update(&s.view, .{ .status = .{ .blocked = .{ .kind = .auth } } });
    try t.expectEqual(1, try bells.sent(&s));
    // The user is here: a report says so, or a key just now.
    try s.event(.focus_in);
    try bells.turn(&s, .{ .done = .{} });
    try t.expectEqual(0, try bells.sent(&s));
    s.focused = null;
    s.last_key = s.view.now();
    try bells.turn(&s, .{ .@"error" = .{} });
    try t.expectEqual(0, try bells.sent(&s));
    try s.event(.focus_out);
    try t.expectEqual(0, try bells.sent(&s)); // dropped, not kept for later

    // A background result starts the next turn before the notification goes out.
    engine.armed = true;
    try rt.testWatches(&engine, &.{"true"});
    engine.slots.get(0).?.awaitWorker();
    try t.expect(try engine.drainBackground());
    try bells.turn(&s, .{ .done = .{} });
    try t.expect(engine.canAutoWake());
    try Worker.endTurn(&s);
    try t.expect(s.worker != null);
    try t.expectEqual(0, try bells.sent(&s));
    s.worker.?.await(t.io);
    try t.expectEqual(0, try bells.sent(&s)); // not joined yet
    try Worker.endTurn(&s);
    try t.expect(s.worker == null);
    // The short turn that followed counts from the start of the first.
    try t.expect(s.view.alert.?.what == .failed and s.view.alert.?.ms.? >= 20_000);
    try t.expectEqual(1, try bells.sent(&s));
    try t.expectEqual(0, try bells.sent(&s));
    // While another program has the terminal nothing is written.
    try bells.turn(&s, .{ .done = .{} });
    s.held = false;
    try t.expectEqual(0, try bells.sent(&s));
}
