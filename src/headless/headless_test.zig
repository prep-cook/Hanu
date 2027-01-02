const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const headless = @import("root.zig");
const run = headless.run;
const Launch = headless.Launch;
const startCode = headless.startCode;
const Controller = @import("controller.zig");
const HeadlessHost = @import("host.zig");
const Outcome = HeadlessHost.Outcome;
const Signals = @import("signals.zig");
const input = @import("input.zig");

test "completion wins over a simultaneous SIGINT and leaves no pending record" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const old = try Signals.changeMask(posix.SIG.BLOCK, &mask);
    defer Signals.restoreMask(&old);
    var source = try Signals.Source.open(&mask);
    defer source.close(&mask);
    const ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(ends[0]);
    Io.Threaded.closeFd(ends[1]);
    try source.watch(ends[0], &mask);
    try posix.raise(.INT);
    try std.testing.expect(try source.interrupted(-1) == null);
    var info: linux.signalfd_siginfo = undefined;
    try std.testing.expectError(error.WouldBlock, posix.read(source.fds[0].fd, std.mem.asBytes(&info)));
}

test "idle, startup error and local command restore the prior SIGINT action and thread mask" {
    const t = std.testing;
    const Prior = struct {
        fn handler(_: posix.SIG) callconv(.c) void {}
    };
    var action_mask = posix.sigemptyset();
    posix.sigaddset(&action_mask, .HUP);
    var saved: posix.Sigaction = undefined;
    posix.sigaction(.INT, &.{
        .handler = .{ .handler = Prior.handler },
        .mask = action_mask,
        .flags = posix.SA.NODEFER,
    }, &saved);
    defer posix.sigaction(.INT, &saved, null);
    var before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before); // Include any kernel-added flags.
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .WINCH);
    const original = try Signals.changeMask(posix.SIG.SETMASK, &mask);
    defer Signals.restoreMask(&original);
    const opts: rt.Options = .{
        .model = "local",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    const env = std.process.Environ.Map.init(t.allocator);
    for ([_]enum { idle, fail, control }{ .idle, .fail, .control }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var failing = Io.Writer.failing;
        if (case == .control) {
            posix.sigaddset(&mask, .INT);
            _ = try Signals.changeMask(posix.SIG.SETMASK, &mask);
        }
        const result = testRun(tmp.dir, &env, "/", opts, false, if (case == .control) "/retry off" else null, if (case == .fail) &failing else &out.writer);
        if (case == .fail) try t.expectError(error.WriteFailed, result) else try t.expectEqual(0, try result);
        if (case == .control) try t.expect(std.mem.find(u8, out.written(), "\"retry_enabled\":false") != null);
        var after: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &after);
        try t.expectEqual(before.handler.handler, after.handler.handler);
        try t.expectEqual(before.flags, after.flags);
        try t.expectEqual(before.mask, after.mask);
        try t.expectEqual(mask, try Signals.changeMask(posix.SIG.BLOCK, &posix.sigemptyset()));
    }
}

test "Git probe is not scheduled until start has flushed" {
    const t = std.testing;
    const Trap = struct {
        var scheduled: usize = 0;

        fn concurrent(ctx: ?*anyopaque, len: usize, alignment: std.mem.Alignment, args: []const u8, args_align: std.mem.Alignment, runFn: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            scheduled += 1;
            if (scheduled > 1) return error.ConcurrencyUnavailable;
            return t.io.vtable.concurrent(ctx, len, alignment, args, args_align, runFn);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var io = t.io;
    var vtable = io.vtable.*;
    vtable.concurrent = Trap.concurrent;
    io.vtable = &vtable;
    var buf: [8192]u8 = undefined;
    var out = Io.Writer.failing;
    out.buffer = &buf;
    try t.expectError(error.WriteFailed, run(t.allocator, io, tmp.dir, &env, "/", test_effects_opts, .{
        .version = "test",
        .json = true,
        .out = &out,
        .err = &out,
    }));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "{\"start\":") and std.mem.endsWith(u8, out.buffered(), "\n"));
    try t.expectEqual(1, Trap.scheduled); // only the driver, not the probe
}

test "headless slash grammar; a user entry refuses what -p refuses" {
    try std.testing.expect((try rt.control("/retry off")).?.retry.? == false);
    try std.testing.expect((try rt.control("/cancel")).? == .cancel);
    try std.testing.expect((try rt.control("/clear\x0c")).? == .clear);
    try std.testing.expect((try rt.control("next")) == null);
    try std.testing.expectError(error.TuiOnly, rt.control("/rewind"));
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    inline for (.{ "/model", "/effort", "/fb", "/feedback" }) |verb| {
        try std.testing.expect((try rt.control(verb)) == null);
        try std.testing.expectError(error.InvalidControl, input.command(ar.allocator(), "{\"control\":\"" ++ verb ++ "\"}"));
        try std.testing.expectError(error.TuiOnly, input.command(ar.allocator(), "{\"user\":\"" ++ verb ++ " x\"}"));
    }
    try std.testing.expectError(error.UnknownSlashCommand, input.command(ar.allocator(), "{\"user\":\"/claer\"}"));
    inline for (.{ "/clear", "/retry off", "/bg", "/bg cancel", "/rewind 99", "/branch my branch", " /cancel", "/clear it" }) |text|
        try std.testing.expectError(error.HeadlessCommand, input.command(ar.allocator(), "{\"user\":\"" ++ text ++ "\"}"));
    inline for (.{ "/etc/hosts is wrong", "/modle gpt-6", "use /clear", "use /model" }) |text| {
        const sent = try input.command(ar.allocator(), "{\"user\":\"" ++ text ++ "\"}");
        try std.testing.expectEqualStrings(text, sent.steer);
    }
}

test "heartbeat requires quiet, the same turn, an empty unlocked stream and a writable pipe" {
    const t = std.testing;
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer Io.Threaded.closeFd(pipe[0]);
    defer Io.Threaded.closeFd(pipe[1]);
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &w, .err = &w, .tty = null, .host = "", .json = true };
    var c: Controller = .{ .v = &v, .r = undefined, .active = true, .turn_id = 2 };
    v.heartbeat.last_write_ms.store(1000, .monotonic);
    try t.expect(!Controller.Ticker.beat(&c, pipe[1], 3, 1000, 1999, 0));
    try t.expect(!Controller.Ticker.beat(&c, pipe[1], 2, 1000, 2000, 0));
    v.stream_lock.lockUncancelable(t.io);
    const locked = Controller.Ticker.beat(&c, pipe[1], 3, 1000, 2000, 0);
    v.stream_lock.unlock(t.io);
    try t.expect(!locked);
    try w.writeByte('x');
    try t.expect(!Controller.Ticker.beat(&c, pipe[1], 3, 1000, 2000, 0));
    w.end = 0;
    try t.expect(Controller.Ticker.beat(&c, pipe[1], 3, 1000, 2000, 0));
    const n = try posix.read(pipe[0], &buf);
    try t.expectEqualStrings("{\"heartbeat\":{\"turn\":3,\"phase\":\"model\",\"call_id\":null,\"phase_ms\":2000,\"quiet_ms\":1000,\"elapsed_ms\":2000}}\n", buf[0..n]);
    for (0..4096) |_| {
        const rc = posix.system.write(pipe[1], &buf, buf.len);
        if (posix.errno(rc) == .AGAIN) break;
        try t.expect(posix.errno(rc) == .SUCCESS);
    } else return error.PipeNotFull;
    try t.expect(!Controller.Ticker.beat(&c, pipe[1], 3, 1000, 3000, 0));
}

test "JSONL tool_call includes the optional description alongside the command" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "pwd", .description = "Show the current directory" } } });
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "y", .args = .{ .command = "true" } } });
    try t.expectEqualStrings(
        \\{"tool_call":{"call_id":"x","name":"bash","args":{"command":"pwd","timeout_s":120,"cwd":null,"description":"Show the current directory"}}}
        \\{"tool_call":{"call_id":"y","name":"bash","args":{"command":"true","timeout_s":120,"cwd":null}}}
        \\
    , out.written());
}

test "JSONL tool_summary keeps ordinary calls byte-identical and includes a handover ID" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    try HeadlessHost.emit(&v, rt.Report.tool(.{ .call_id = "x", .exit_code = 0, .total_bytes = 2, .duration_ms = 7 }, "ok"));
    try HeadlessHost.emit(&v, rt.Report.tool(.{ .call_id = "y", .task_id = "bg-1-2-17" }, "moved"));
    try t.expectEqualStrings(
        \\{"tool_summary":{"id":"x","output":"ok","code":0,"failed":false,"timed_out":false,"cancelled":false,"bytes":2,"ms":7,"archive":null,"log_incomplete":false}}
        \\{"tool_summary":{"id":"y","output":"moved","code":null,"failed":false,"task_id":"bg-1-2-17","timed_out":false,"cancelled":false,"bytes":0,"ms":0,"archive":null,"log_incomplete":false}}
        \\
    , out.written());
}

test "compact plain output owns one bounded command and quotes every terminal fact" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    defer v.call.deinit(t.allocator);
    const long: [1400][3]u8 = @splat("界".*);
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = std.mem.asBytes(&long) } } });
    try t.expect(v.call.items.len <= 4097 and std.unicode.utf8ValidateSlice(v.call.items));
    try t.expect(std.mem.endsWith(u8, v.call.items, "…"));
    try HeadlessHost.emit(&v, .rollback);
    try t.expectEqual(0, v.call.items.len);
    for ([_][]const u8{ "ok exit=0", "failed exit=3", "failed no exit code", "timed_out", "cancelled" }, 0..) |label, i| {
        var command = "echo \x1b\n".*;
        try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "id", .args = .{ .command = &command } } });
        @memset(&command, 'z');
        const at = out.written().len;
        try HeadlessHost.emit(&v, .{ .tool_summary = .{
            .id = "id",
            .code = if (i == 0) 0 else if (i == 2) null else 3,
            .failed = i != 0,
            .timed_out = i >= 3,
            .cancelled = i == 4,
            .output = "never echo the tool body",
            .bytes = 99,
            .ms = 3,
            .archive = "out.log",
            .log_incomplete = true,
        } });
        const line = out.written()[at..];
        try t.expectEqual(1, std.mem.countScalar(u8, line, '\n'));
        for ([_][]const u8{ label, "echo", "archive=\"out.log\"", "output incomplete" }) |fact| try t.expect(std.mem.find(u8, line, fact) != null);
        try t.expect(std.mem.find(u8, line, "tool body") == null and v.call.items.len == 0);
    }
    const at = out.written().len;
    try HeadlessHost.emit(&v, .{ .status = .{ .done = .{} } });
    try t.expectEqual(at, out.written().len);
    try HeadlessHost.emit(&v, .{ .context_edited = .{} });
    try HeadlessHost.emit(&v, .{ .answer = "answer\x1b" });
    try HeadlessHost.emit(&v, .{ .status = .{ .blocked = .{ .kind = .auth, .msg = "missing" } } });
    try HeadlessHost.emit(&v, .{ .status = .{ .@"error" = .{ .msg = "drop\x07" } } });
    try t.expectEqualStrings("context edited · bytes 0 → 0 · rows 0 → 0 · notes 0 · users removed 0, added 0 · tools altered 0\nanswer\n[blocked: auth] missing\n[error] drop\n", out.written()[at..]);
    try t.expect(std.mem.findScalar(u8, out.written(), 27) == null);
}

test "plain budget and edit reports are complete, one line each and never silently stale" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    try HeadlessHost.emit(&v, .{ .budget = .{} });
    const initial = out.written();
    try t.expect(std.mem.startsWith(u8, initial, "[budget] last_in=?/? last_cached=? last_out=?"));
    try t.expect(std.mem.find(u8, initial, "cost=?") != null and std.mem.find(u8, initial, "0%") == null);
    const root: m.Budget = .{ .capacity = 200 };
    const b = root.measured(.{ .input = 50, .cached = 5, .output = 3 }).measured(.{ .input = 80, .output = 2 });
    try HeadlessHost.emit(&v, .{ .budget = b });
    try HeadlessHost.emit(&v, .{ .budget = b.projected(.{ .bytes = 31 }, 1) });
    for ([_]m.EditSummary{ .{ .users_added = 1 }, .{ .users_removed = 1 }, .{ .tools_altered = 1 } }) |edit| {
        const offset = out.written().len;
        try HeadlessHost.emit(&v, .{ .context_edited = edit });
        const line = out.written()[offset..];
        try t.expect(std.mem.startsWith(u8, line, "[warning] context edited"));
        try t.expect(std.mem.find(u8, line, "check /context") != null and std.mem.find(u8, line, "session.jsonl") != null);
    }
    const text = out.written();
    try t.expectEqual(6, std.mem.countScalar(u8, text, '\n'));
    try t.expectEqual(3, std.mem.count(u8, text, "[budget] "));
    for ([_][]const u8{ "last_in=80/200(cfg) last_cached=0*", "last_in=80(pre-edit)/200(cfg) last_cached=?", "input share pre-edit (stale)", "total_in=130 cached=5 (3%) total_out=5", "users removed 1", "added 1", "tools altered 1" }) |fact| try t.expect(std.mem.find(u8, text, fact) != null);
    try t.expectEqual(1, std.mem.count(u8, text, "~40%"));
    try t.expect(std.mem.find(u8, text, "$0") == null and std.mem.findScalar(u8, text, 27) == null);
}

test "an input over the context window is reported once, after its budget" {
    const t = std.testing;
    const over = (m.Budget{ .capacity = 10000 }).measured(.{ .input = 12000 });
    const text = "input 12000 exceeds the context window 10000";
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(pipe[0]);
    defer Io.Threaded.closeFd(pipe[1]);
    var buf: [1024]u8 = undefined;
    var stderr = (Io.File{ .handle = pipe[1], .flags = .{ .nonblocking = false } }).writerStreaming(t.io, &buf);
    for ([_]bool{ false, true }) |json| {
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &stderr.interface, .tty = null, .host = "local", .json = json, .heartbeat = .{ .fd = pipe[1] } };
        try HeadlessHost.emit(&v, .{ .budget = over }); // from history
        HeadlessHost.charge(&v, .{ .input = 12000 }, .{});
        // At the limit, without a known window, and measured before an edit.
        for ([_]m.Budget{ over.configured(12000, 0), over.configured(0, 0), over.projected(.{}, 1) }) |b| try HeadlessHost.emit(&v, .{ .budget = b });
        for (0..2) |_| try HeadlessHost.emit(&v, .{ .budget = over });
        var got: [8192]u8 = undefined;
        var lines = std.mem.splitScalar(u8, if (json) out.written() else got[0..try posix.read(pipe[0], &got)], '\n');
        for (0..5) |_| try t.expect(std.mem.find(u8, lines.next().?, "budget") != null);
        try t.expectEqualStrings(if (json) "{\"diagnostic\":\"" ++ text ++ "\"}" else "[warning] " ++ text, lines.next().?);
        try t.expect(std.mem.find(u8, lines.next().?, "budget") != null);
        try t.expectEqualStrings("", lines.rest());
    }
    // A full stderr drops the line. The budget goes elsewhere here, so only the warning meets the pipe.
    try fillBlockingPipe(pipe[1]);
    var sink: Io.Writer.Discarding = .init(&.{});
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &sink.writer, .err = &sink.writer, .tty = null, .host = "local", .json = false, .heartbeat = .{ .fd = pipe[1] } };
    HeadlessHost.charge(&v, .{ .input = 12000 }, null);
    try HeadlessHost.emit(&v, .{ .budget = over });
    const plain = sink.fullCount();
    HeadlessHost.charge(&v, .{ .input = 12000 }, .{});
    v.models.pending = false; // without the model names
    try HeadlessHost.emit(&v, .{ .budget = over });
    try t.expect(v.window_warned);
    try t.expectEqual(2 * plain, sink.fullCount());
}

test "only a new response uses up the context window warning of a resumed session" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "{\"control\":\"/segment\"}\n{\"user\":\"again\"}" });
    const session = try tmp.dir.createDirPathOpen(t.io, "session", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer session.close(t.io);
    const large: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ TestPeer.text ++ "],\"usage\":{\"input_tokens\":12000,\"output_tokens\":2}}}\n\n" };
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    for ([_]bool{ false, true }) |resumed| {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &.{large} });
        defer peer.cancel(t.io) catch {};
        const stdin = if (resumed) try tmp.dir.openFile(t.io, "input", .{}) else try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
        defer stdin.close(t.io);
        var out: Io.Writer.Allocating = .init(a);
        try t.expectEqual(0, try run(t.allocator, t.io, session, &env, "/", .{
            .model = "local",
            .session_id = "turn-session",
            .context_window = if (resumed) 10000 else 0,
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, .{ .in = stdin, .out = &out.writer, .err = &out.writer, .version = "test", .prompt = if (resumed) null else "go", .json = true, .resumed = resumed }));
        try peer.await(t.io);
        const text = out.written();
        const warning = std.mem.find(u8, text, "{\"diagnostic\":\"input 12000 exceeds the context window 10000\"}");
        if (!resumed) {
            try t.expect(warning == null);
            continue;
        }
        try t.expect(std.mem.find(u8, text, "\"last_in\":12000").? < std.mem.find(u8, text, "\"action\":\"segment\"").?);
        try t.expect(std.mem.find(u8, text, "\"action\":\"segment\"").? < warning.?);
        try t.expect(std.mem.find(u8, text, "{\"user\":\"again\"}").? < warning.?);
        try t.expectEqual(1, std.mem.count(u8, text, " exceeds the context window "));
    }
}

test "plain soft share and JSON budget use the same measurement, never journal usage" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    const b: m.Budget = .{ .soft_budget = 40, .last_in = 52 };
    try HeadlessHost.emit(&v, .{ .budget = b });
    try t.expect(std.mem.find(u8, out.written(), " · soft 40 (130%) · ") != null);
    const offset = out.written().len;
    v.json = true;
    try HeadlessHost.emit(&v, .{ .budget = b });
    const row = try std.json.parseFromSlice(struct { budget: m.Budget }, t.allocator, out.written()[offset..], .{});
    defer row.deinit();
    try t.expectEqualDeep(b, row.value.budget);
    try t.expectEqual(1, std.mem.count(u8, out.written()[offset..], "\"soft_budget\""));
}

fn testRun(dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resumed: bool, prompt: ?[]const u8, out: *Io.Writer) !u8 {
    const t = std.testing;
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    return run(t.allocator, t.io, dir, env, cwd, opts, .{ .version = "test", .in = stdin, .out = out, .err = out, .resumed = resumed, .prompt = prompt, .json = true });
}

const test_effects_opts: rt.Options = .{
    .interactive = true,
    .identity = .{ .role = .advisor },
    .model = "local",
    .session_id = "s",
    .link = .{ .url = "http://fixture.invalid", .key = "" },
};

fn leaveUnknownEffects(dir: Io.Dir, env: *const std.process.Environ.Map) !void {
    const t = std.testing;
    var r = try rt.init(t.allocator, t.io, dir, env, "/", test_effects_opts, false, .{});
    defer r.deinit();
    try rt.testWatches(&r, &.{"never expose this command"});
    r.slots.get(0).?.awaitWorker();
    r.slots.get(0).?.result = null;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
}

test "JSON events retain the exact restore and ack sequence without a task projection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    try leaveUnknownEffects(tmp.dir, &env);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "/ack-effects", &out.writer));
    const bytes = out.written();
    try t.expect(std.mem.findScalar(u8, bytes, 27) == null and std.mem.find(u8, bytes, "never expose") == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const header = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
    defer header.deinit();
    try t.expectEqual(1, header.value.object.get("start").?.object.get("unknown_bg").?.array.items.len);
    for ([_][]const u8{ "cwd", "status", "effects_resolved", "status" }) |key| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
    }
    try t.expect(lines.next() == null);

    const at = bytes.len;
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "/rewind root", &out.writer));
    const rewind = out.written()[at..];
    try t.expect(std.mem.find(u8, rewind, "\"reconciled\":") != null);
    try t.expect(std.mem.find(u8, rewind, "\"result\":") == null);
}

test "headless result uses error for unknown effects and preserves a reported auth block" {
    const t = std.testing;
    for ([_]bool{ true, false }) |unknown| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const env = std.process.Environ.Map.init(a);
        if (unknown) try leaveUnknownEffects(tmp.dir, &env);
        var out: Io.Writer.Allocating = .init(a);
        try t.expectEqual(@as(u8, if (unknown) 4 else 1), try testRun(tmp.dir, &env, "/", test_effects_opts, unknown, "go", &out.writer));
        try expectResultRows(a, out.written(), 0, test_effects_opts.session_id, if (unknown) "error" else "blocked", 0, 0);
        try expectHandoff(a, out.written(), "error", 1);
    }
}

fn expectHandoff(a: std.mem.Allocator, bytes: []const u8, reason: []const u8, turn: usize) !void {
    const t = std.testing;
    var rows = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (rows.next()) |row| {
        if (!std.mem.startsWith(u8, row, "{\"result\":")) continue;
        const result = (try std.json.parseFromSliceLeaky(std.json.Value, a, row, .{})).object.get("result").?.object;
        if (result.get("turn").?.integer != turn) continue;
        try t.expectEqualStrings(reason, result.get("stop_reason").?.string);
        const paths = result.get("handoff").?;
        if (std.mem.eql(u8, reason, "done")) return t.expect(paths == .null);
        try t.expect(paths == .object);
        inline for (.{ "json", "md" }) |ext| {
            const path = paths.object.get(ext).?.string;
            try t.expect(std.mem.endsWith(u8, path, try a.print("-t{d}." ++ ext, .{turn})));
            const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(65536));
            try t.expect(std.mem.find(u8, text, reason) != null);
            if (comptime std.mem.eql(u8, ext, "json")) {
                const data = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
                try t.expectEqualStrings(reason, data.get("stop_reason").?.string);
                if (std.mem.eql(u8, reason, "error")) { // the effects fixture has no PATH
                    try t.expect(data.get("changed_files").? == .null);
                    try t.expectEqualStrings("NoExecutable", data.get("changed_files_error").?.string);
                }
            }
        }
        return;
    }
    return error.NoResult;
}

test "failed handoff cannot replace an unknown-effects result" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    try leaveUnknownEffects(tmp.dir, &env);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "handoff", .data = "occupied" });
    try t.expectEqual(4, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "go", &out.writer));
    try t.expect(std.mem.find(u8, out.written(), "\"status\":\"error\",\"stop_reason\":\"error\",\"effects_unknown\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"handoff\":null,\"handoff_error\":\"") != null);
}

test "JSONL empty EOF exits cleanly, emits one start and no result" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, false, null, &out.writer));
    try t.expect(std.mem.startsWith(u8, out.written(), "{\"start\":{\"schema\":2,"));
    try t.expectEqual(1, std.mem.count(u8, out.written(), "\"start\":"));
    try t.expectEqual(0, std.mem.count(u8, out.written(), "\"result\":"));
}

test "JSONL stdin stays literal and reports only input codes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "input";
    const line_prefix = "{\"cancel\":true}\n{\"control\":\"/rewind root\"}\n{\"SECRET\":\"SECRET\"}\n{\"user\":\"one\",\"user\":\"two\"}\n\x03\x1b\n";
    const line_suffix = "\n{\"user\":\"\"}\n{\"user\":\" \\t\\u3000\"}\n{\"user\":\"/usage SECRET\"}\n{\"user\":\"/claer\"}\n{\"user\":\"/rewind 1\"}\n{\"user\":\"/etc/hosts is wrong\"}";
    const data = try t.allocator.alloc(u8, line_prefix.len + input.json_line_max + 1 + line_suffix.len);
    defer t.allocator.free(data);
    @memcpy(data[0..line_prefix.len], line_prefix);
    @memset(data[line_prefix.len .. data.len - line_suffix.len], 'x');
    @memcpy(data[data.len - line_suffix.len ..], line_suffix);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    const stdin = try tmp.dir.openFile(t.io, path, .{});
    defer stdin.close(t.io);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &out.writer, .version = "test", .json = true }, &.{TestPeer.answered}, 0);
    const text = out.written();
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"NoActiveTurn\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 3: unknown key\"") != null);
    try t.expectEqual(9, std.mem.count(u8, text, "\"diagnostic\":\"InvalidInput at line "));
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 6: line too long\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 7: empty user text\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 8: empty user text\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 9: terminal interface command\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 10: unknown command\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 11: headless command; use control\"") != null);
    try t.expect(std.mem.find(u8, text, "SECRET") == null);
    try t.expect(std.mem.find(u8, text, "\"user\":\"/etc/hosts is wrong\"") != null);
    try t.expectEqual(1, std.mem.count(u8, text, "\"reconciled\":"));
    try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
}

test "JSON user bound counts decoded bytes, not escape sequences" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "{\"user\":\"";
    const suffix = "\"}";
    const bytes = try a.alloc(u8, prefix.len + input.user_max + suffix.len + 2);
    @memcpy(bytes[0..prefix.len], prefix);
    @memset(bytes[prefix.len .. prefix.len + input.user_max - 1], 'x');
    @memcpy(bytes[prefix.len + input.user_max - 1 ..][0..2], "\\n");
    @memcpy(bytes[bytes.len - suffix.len - 1 ..][0..suffix.len], suffix);
    const command = try input.command(a, bytes[0 .. bytes.len - 1]);
    try t.expectEqual(input.user_max, command.steer.len);
    try t.expectEqual('\n', command.steer[input.user_max - 1]);
    bytes[bytes.len - suffix.len - 1] = 'x';
    @memcpy(bytes[bytes.len - suffix.len ..], suffix);
    try t.expectError(error.UserTooLong, input.command(a, bytes));
}

test "plain stdout is only the final answer and remains empty on failure" {
    const t = std.testing;
    const note = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"intermediate\"}]}";
    const final = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"final\"}]}";
    const call = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"command\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}";
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_]bool{ false, true }) |fail| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(t.allocator);
        defer err.deinit();
        try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go" }, &.{
            TestPeer.served("local", note ++ "," ++ call),
            if (fail) .{ .body = "bad request", .status = .bad_request } else TestPeer.complete(final),
        }, if (fail) 5 else 0);
        try t.expectEqualStrings(if (fail) "" else "final\n", out.written());
        try t.expectEqual(if (fail) @as(usize, 2) else 1, std.mem.count(u8, err.written(), "model=local"));
        try t.expect(std.mem.find(u8, err.written(), if (fail) "[result] status=error model=local" else "[result] status=done requested=local served=?") != null);
        for ([_][]const u8{ "[session turn-session]", "[budget]", "intermediate\n", "Bash" }) |fact|
            try t.expect(std.mem.find(u8, err.written(), fact) != null);
    }
}

test "headless budget and result distinguish the served model from the request" {
    try expectServedModel(TestPeer.served("gpt-6.2-sol", TestPeer.text), "gpt-6.2-sol");
}

test "headless budget and result treat a served model with controls as missing" {
    inline for (.{ "\\u001b", "\\u007f", "\\u009b", "\\u202e", "\\u2066", "\\u061c", "\\u200f" }) |control| {
        try expectServedModel(TestPeer.served("gpt" ++ control ++ "-fake", TestPeer.text), null);
    }
}

fn expectServedModel(reply: TestPeer.Reply, comptime expected: ?[]const u8) !void {
    const t = std.testing;
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_]bool{ false, true }) |json| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(t.allocator);
        defer err.deinit();
        try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go", .json = json }, &.{reply}, 0);
        if (!json) {
            try t.expectEqualStrings("ok\n", out.written());
            try t.expectEqual(2, std.mem.count(u8, err.written(), "requested=local served=" ++ (expected orelse "?")));
            continue;
        }
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var found: usize = 0;
        while (lines.next()) |line| {
            const row = try std.json.parseFromSlice(std.json.Value, t.allocator, line, .{});
            defer row.deinit();
            const fields = row.value.object.get("budget") orelse row.value.object.get("result") orelse continue;
            try t.expectEqualStrings("local", fields.object.get("requested_model").?.string);
            const model = fields.object.get("model").?;
            if (expected) |name| try t.expectEqualStrings(name, model.string) else try t.expect(model == .null);
            found += 1;
        }
        try t.expectEqual(2, found);
    }
}

fn runFixture(dir: Io.Dir, launch: Launch, replies: []const TestPeer.Reply, code: u8) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
    defer peer.cancel(t.io) catch {};
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    try t.expectEqual(code, try run(t.allocator, t.io, dir, &env, try dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "local",
        .session_id = "turn-session",
        .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
    }, launch));
    try peer.await(t.io);
}

test "steering queued before a rewind extends the same turn" {
    const t = std.testing;
    const Hook = struct {
        ctl: *Controller,
        requests: usize = 0,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (e == .connecting) h.requests += 1;
            if (e == .status and e.status == .done and h.requests == 1) {
                try input.submitLine(h.ctl, "{\"user\":\"A\"}", 1, false);
                try input.submitLine(h.ctl, "{\"control\":\"/rewind root\"}", 2, false);
                try h.ctl.submit(.{ .branch = .{ .name = "chosen" } });
            }
        }
    };
    const replies = [_]TestPeer.Reply{ TestPeer.answered, TestPeer.answered };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var ctl: Controller = undefined;
    var hook: Hook = .{ .ctl = &ctl };
    var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
    defer rig.deinit();
    ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    // A extends the turn with a second request; check it before awaiting the
    // peer, which would otherwise wait forever for that request.
    try t.expectEqual(2, hook.requests);
    try peer.await(t.io);
    const text = out.written();
    try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
    try t.expect(std.mem.find(u8, text, "\"user\":\"A\"") != null);
    try t.expect(std.mem.find(u8, text, "\"input_tokens\":6,\"output_tokens\":4") != null);
    const result_at = std.mem.find(u8, text, "\"result\":").?;
    const branch_at = std.mem.find(u8, text, "\"action\":\"branch\"").?;
    const rewind_at = std.mem.find(u8, text, "\"action\":\"rewind\"").?;
    try t.expect(result_at < rewind_at and rewind_at < branch_at);
    try t.expectEqualStrings("chosen", rig.r.session.meta.branch);
    try t.expectEqual(m.NodeId.root, rig.r.position().head);
}

test "a user entry refused during a turn leaves that turn running" {
    const t = std.testing;
    const Hook = struct {
        ctl: *Controller,
        requests: usize = 0,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (e != .connecting) return;
            h.requests += 1;
            if (h.requests == 1) try input.submitLine(h.ctl, "{\"user\":\"/usage\"}", 1, false);
        }
    };
    const replies = [_]TestPeer.Reply{ TestPeer.answered, TestPeer.answered };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var ctl: Controller = undefined;
    var hook: Hook = .{ .ctl = &ctl };
    var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
    defer rig.deinit();
    ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies }); // The second reply serves a turn that wrongly continues.
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    try t.expectEqual(1, hook.requests);
    const text = out.written();
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 1: terminal interface command\"") != null);
    try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
    try t.expect(std.mem.find(u8, text, "\"status\":\"done\"") != null);
}

test "a full pending FIFO still admits the next cancel" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view };
    defer ctl.deinit();
    for (0..rt.steering_bound) |_| try ctl.submit(.{ .retry = false });
    ctl.active = true;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "{\"cancel\":true}\n" });
    const stdin = try tmp.dir.openFile(t.io, "input", .{});
    defer stdin.close(t.io);
    const Event = union(enum) { read: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var race = Io.Select(Event).init(t.io, &storage);
    defer race.cancelDiscard();
    try race.concurrent(.read, input.read, .{ &ctl, stdin });
    try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
    switch (try race.await()) {
        .read => |read| try read,
        .timeout => return error.CancelStarved,
    }
    try t.expectEqual(130, try ctl.driveJson("never sent"));
    try t.expectEqual(rt.steering_bound, std.mem.count(u8, out.written(), "\"retry_enabled\":false"));
}

test "duplicate cancel is silent and EOF drains the full FIFO in order" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
    defer ctl.deinit();
    try ctl.submit(.cancel);
    for (0..15) |i| try ctl.submit(.{ .steer = try a.print("message-{d}", .{i}) });
    try ctl.submit(.cancel);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "{\"user\":\"message-15\"}\n{\"user\":\"message-16\"}\n" });
    const stdin = try tmp.dir.openFile(t.io, "input", .{});
    defer stdin.close(t.io);
    var reader = try t.io.concurrent(input.read, .{ &ctl, stdin });
    defer reader.cancel(t.io) catch {};
    const replies: [17]TestPeer.Reply = @splat(TestPeer.answered);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("never sent"));
    try reader.await(t.io);
    try peer.await(t.io);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    var turns: usize = 0;
    var messages: usize = 0;
    while (lines.next()) |line| {
        const row = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        if (row.get("user")) |user| {
            try t.expectEqual(turns, messages + 1);
            try t.expectEqualStrings(try a.print("message-{d}", .{messages}), user.string);
            messages += 1;
        }
        if (row.get("result")) |result| {
            turns += 1;
            try t.expectEqual(@as(i64, @intCast(turns)), result.object.get("turn").?.integer);
            try t.expectEqualStrings(if (turns == 1) "cancelled" else "done", result.object.get("stop_reason").?.string);
        }
    }
    try t.expectEqual(18, turns);
    try t.expectEqual(17, messages);
    try t.expect(std.mem.indexOf(u8, out.written(), "NoActiveTurn") == null);
}

test "pipelined user reserves a turn before the owner pops it" {
    try expectPipelinedUser(false);
}

test "pipelined user reserves a turn for cancellation" {
    try expectPipelinedUser(true);
}

fn expectPipelinedUser(cancel: bool) !void {
    const t = std.testing;
    {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view };
        defer ctl.deinit();
        try rig.r.post(.{ .retry = true });
        try ctl.submit(.{ .retry = false });
        try ctl.submit(.{ .steer = "first" });
        try ctl.submit(if (cancel) .cancel else .{ .steer = "second" });
        ctl.finishInput();
        const replies: [2]TestPeer.Reply = @splat(TestPeer.answered);
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(@as(u8, if (cancel) 130 else 0), try ctl.driveJson(null));
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
        try t.expect(std.mem.indexOf(u8, text, "NoActiveTurn") == null);
        const first_control = std.mem.indexOf(u8, text, "\"retry_enabled\":true").?;
        const second_control = std.mem.indexOf(u8, text, "\"retry_enabled\":false").?;
        const result_at = std.mem.indexOf(u8, text, "\"result\":").?;
        try t.expect(first_control < second_control and second_control < result_at);
        try t.expect(std.mem.indexOf(u8, text, "\"user\":\"second\"") != null or cancel);
        if (cancel) try t.expect(std.mem.indexOf(u8, text, "\"stop_reason\":\"cancelled\"") != null);
    }
}

test "active steering beyond sixteen is never dropped" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
    defer ctl.deinit();
    for (0..17) |i| try ctl.submit(.{ .steer = try a.print("burst-{d}", .{i}) });
    ctl.finishInput();
    const replies: [18]TestPeer.Reply = @splat(TestPeer.answered);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    var user_at: usize = 0;
    for (0..17) |i| {
        const expected = try a.print("\"user\":\"burst-{d}\"", .{i});
        user_at = (std.mem.indexOfPos(u8, out.written(), user_at, expected) orelse return error.MissingSteering) + expected.len;
    }
}

test "cancel after final response does not cancel the next turn" {
    const t = std.testing;
    const Hook = struct {
        ctl: *Controller,
        sent: bool = false,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (!h.sent and e == .status and e.status == .done) {
                h.sent = true;
                try h.ctl.submit(.{ .steer = "late first-turn steering" });
                try h.ctl.submit(.cancel);
                try h.ctl.submit(.{ .steer = "next" });
            }
        }
    };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var ctl: Controller = undefined;
    var hook: Hook = .{ .ctl = &ctl };
    var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
    defer rig.deinit();
    ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
    defer ctl.deinit();
    var export_run = try rt.HandoffRun.init(a, &rig.r, "/", null);
    ctl.handoff = &export_run;
    const replies: [2]TestPeer.Reply = @splat(TestPeer.answered);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    try t.expect(std.mem.indexOf(u8, out.written(), "\"turn\":1,\"status\":\"cancelled\"") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"turn\":2,\"status\":\"done\"") != null);
    try t.expectEqual(2, std.mem.count(u8, out.written(), "\"result\":"));
    try t.expect(std.mem.indexOf(u8, out.written(), "\"user\":\"next\"") != null);
    try expectHandoff(a, out.written(), "cancelled", 1);
    try expectHandoff(a, out.written(), "done", 2);
}

test "headless exit table prioritizes unknown effects and cancellation" {
    const t = std.testing;
    try t.expectEqual(0, Outcome.of({}, .done).code);
    try t.expectEqual(130, Outcome.of(error.Canceled, .done).code);
    try t.expectEqual(1, Outcome.of(error.ProviderFailed, .@"error").code);
    try t.expectEqual(1, Outcome.of(error.MissingCredential, .blocked).code);
    try t.expectEqual(4, Outcome.of(error.EffectsUnknown, .blocked).code);
    try t.expectEqualStrings("error", Outcome.of(error.EffectsUnknown, .blocked).status);
    try t.expectEqual(77, startCode(error.MissingCredential));
    try t.expectEqual(2, startCode(error.InvalidCommand));
    try t.expectEqual(1, startCode(error.RoleMismatch));
}

const ControllerFixture = struct {
    r: rt,
    listener: Io.net.Server,

    fn hooked(hook: anytype) rt.Observer {
        const Hook = @TypeOf(hook.*);
        return .{ .ptr = hook, .receive = Hook.report, .charged = struct {
            fn charge(ptr: *anyopaque, usage: m.MeterSnapshot, served: ?rt.ServedModel) void {
                const h: *Hook = @ptrCast(@alignCast(ptr));
                HeadlessHost.charge(h.ctl.v, usage, served);
            }
        }.charge };
    }

    fn init(a: std.mem.Allocator, dir: Io.Dir, observer: rt.Observer) !ControllerFixture {
        const t = std.testing;
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        errdefer listener.deinit(t.io);
        const env = try a.create(std.process.Environ.Map);
        env.* = .init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        const r = try rt.init(t.allocator, t.io, dir, env, "/", .{
            .model = "fixture",
            .session_id = "turn-session",
            .defer_navigation = true,
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, false, observer);
        return .{ .r = r, .listener = listener };
    }

    fn deinit(f: *ControllerFixture) void {
        f.r.deinit();
        f.listener.deinit(std.testing.io);
    }
};

const TestPeer = struct {
    const Reply = struct { body: []const u8, status: std.http.Status = .ok };
    const text = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}";
    const answered = complete(text);

    fn complete(comptime items: []const u8) Reply {
        return served(null, items);
    }

    fn served(comptime model: ?[]const u8, comptime items: []const u8) Reply {
        const field = if (model) |name| "\"model\":\"" ++ name ++ "\"," else "";
        return .{ .body = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"," ++ field ++ "\"output\":[" ++ items ++ "],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n" };
    }

    fn reply(listener: *Io.net.Server, replies: []const Reply) !void {
        const t = std.testing;
        for (replies) |response| {
            var fds = [_]posix.pollfd{.{ .fd = listener.socket.handle, .events = posix.POLL.IN }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
            });
        }
    }
};

test "truncated worker ledger is marked in the limit event and handoff JSON" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    const r = &rig.r;
    r.opts.limits.max_cost_microusd = 1;
    const dir = try Io.Dir.openDirAbsolute(t.io, r.ledger_path, .{});
    defer dir.close(t.io);
    for (0..257) |i| {
        const id = try a.print("{x:0>32}", .{i});
        const data = try std.json.Stringify.valueAlloc(a, rt.ledger.Entry{ .schema = 1, .parent_run = &r.run_id, .child_run = id, .session_id = "child", .launch_path = "/", .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 0, .cost_microusd = 1, .estimated = false, .children_cost_microusd = 0 }, .{});
        try dir.writeFile(t.io, .{ .sub_path = try a.print("{s}.json", .{id}), .data = data });
    }
    try r.observeLimits(false);
    const Flag = struct { ledger_truncated: bool };
    const event = try std.json.parseFromSliceLeaky(struct { limit: Flag }, a, out.written(), .{ .ignore_unknown_fields = true });
    try t.expect(event.limit.ledger_truncated);
    var info = try rt.HandoffRun.init(a, r, "/", null);
    const paths = try r.writeHandoff(a, &info, 1, "done", .cost_limit, false, &.{.cost}, null);
    const bytes = try Io.Dir.cwd().readFileAlloc(t.io, paths.json, a, .unlimited);
    const handoff = try std.json.parseFromSliceLeaky(Flag, a, bytes, .{ .ignore_unknown_fields = true });
    try t.expect(handoff.ledger_truncated);
}

test "a full disk during a turn names the session directory" {
    const t = std.testing;
    const Full = struct {
        fn write(_: ?*anyopaque, _: Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) Io.File.WritePositionalError!usize {
            return error.NoSpaceLeft;
        }
    };
    for ([_]bool{ false, true }) |json| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = json };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
        defer ctl.deinit();
        var ops = t.io.vtable.*;
        ops.fileWritePositional = Full.write;
        rig.r.session.io.vtable = &ops;
        defer rig.r.session.io = t.io;
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &.{TestPeer.answered} });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(1, try ctl.turn("go"));
        const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        const line = if (json) try a.print("\"error\":\"NoSpaceLeft\",\"error_detail\":\"{s}\"", .{dir}) else try a.print("error: NoSpaceLeft: {s}\n", .{dir});
        try t.expect(std.mem.find(u8, out.written(), line) != null);
    }
}

test "soft zero announces before input" {
    const t = std.testing;
    const env = std.process.Environ.Map.init(t.allocator);
    for ([_]m.Limits{ .{ .max_turns = 0 }, .{ .max_cost_microusd = 0 }, .{ .timeout_ms = 0 } }) |limits| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var opts = test_effects_opts;
        opts.interactive = false;
        opts.limits = limits;
        try t.expectEqual(0, try testRun(tmp.dir, &env, "/", opts, false, null, &out.writer));
        try t.expectEqual(1, std.mem.count(u8, out.written(), "\"limit\":{"));
    }
}

test "cost enforcement describes startup pricing, not later spend" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const replies = [_]TestPeer.Reply{ .{ .body = "" }, TestPeer.answered };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &replies });
    defer peer.cancel(t.io) catch {};
    for ([_]?u64{ 1, null }) |cap| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        _ = try testRun(tmp.dir, &env, "/", .{
            .model = "fixture",
            .session_id = "cost",
            .price = .{ .input = 1, .output = 1 },
            .limits = .{ .max_cost_microusd = cap, .max_turns = 2, .hard = true },
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .idle_timeout_ms = 2000, .policy = .{ .max_attempts = 1 } },
        }, false, "go", &out.writer);
        try t.expectEqual(2, std.mem.count(u8, out.written(), if (cap != null) "\"cost_enforced\":true" else "\"cost_enforced\":null"));
    }
    try peer.await(t.io);
}

test "a published notice cannot override error or cancellation" {
    for ([_]anyerror{ error.ProviderFailed, error.Canceled }) |err| {
        const result = Outcome.limited(err, null, .cost, false, false);
        try std.testing.expectEqual(if (err == error.Canceled) m.StopReason.cancelled else m.StopReason.@"error", result.reason);
    }
}

test "process deadline wakes idle JSON without creating a turn" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(pipe[0]);
    var opts = test_effects_opts;
    opts.limits = .{ .hard = true, .timeout_ms = 50 };
    const launch: Launch = .{ .version = "test", .json = true, .in = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .out = &out.writer, .err = &out.writer };
    const Race = union(enum) { done: anyerror!u8, timeout: Io.Cancelable!void };
    var storage: [2]Race = undefined;
    var race = Io.Select(Race).init(t.io, &storage);
    defer while (race.cancel()) |_| {};
    defer Io.Threaded.closeFd(pipe[1]);
    try race.concurrent(.done, run, .{ t.allocator, t.io, tmp.dir, &env, "/", opts, launch });
    try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(5), .awake });
    const result = try race.await();
    if (result == .timeout) return error.Timeout;
    try t.expectEqual(124, try result.done);
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"time\",\"hard\":true,\"idle\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"result\":") == null);
}

test "failed commit still charges and leaves the notice for the next tool batch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    const r = &rig.r;
    r.opts.limits = .{ .max_turns = 1 };
    r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    r.link.opts.idle_timeout_ms = 2000;
    const replies = [_]TestPeer.Reply{
        TestPeer.complete(
            \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"}
        ),
        TestPeer.complete(
            \\{"type":"function_call","name":"bash","call_id":"b","arguments":"{\"command\":\"true\"}"}
        ),
        TestPeer.complete(""),
    };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    const huge = try a.alloc(u8, m.context.max_bytes);
    @memset(huge, 'a');
    try t.expectError(error.ContextTooLarge, r.run(.human, huge));
    for (r.limit_state.values) |state| try t.expect(!state.noticed);
    try t.expect(r.spend.cost_microusd == 5);
    try r.run(.human, "again");
    try peer.await(t.io);
    try t.expect(r.limit_state.get(.turns).noticed and r.spend.cost_microusd == 15);
    try t.expectEqual(1, std.mem.count(u8, (try r.session.snapshot(a)).bytes, "[host: turn limit 1 reached."));
}

test "wait failure after a sent preview cannot refund the attempt" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var observer = view.observer();
    observer.receive = struct {
        fn fail(_: *anyopaque, report: rt.Report) !void {
            if (report == .text) return error.PreviewFailed;
        }
    }.fail;
    var rig = try ControllerFixture.init(a, tmp.dir, observer);
    defer rig.deinit();
    rig.r.link.opts.idle_timeout_ms = 1000;
    const replies = [_]TestPeer.Reply{.{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n" }};
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectError(error.PreviewFailed, rig.r.run(.human, "go"));
    try peer.await(t.io);
    try t.expect(rig.r.spend.cost_microusd == null and view.turn_usage.cost_microusd == null);
}

test "hard deadline cancels a live sleep process group and exits 124" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const replies = [_]TestPeer.Reply{TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"sleep","arguments":"{\"command\":\"echo $$ > group; exec sleep 60\",\"timeout_s\":5}"}
    )};
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &replies });
    defer peer.cancel(t.io) catch {};
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const code = try testRun(tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "timeout",
        .limits = .{ .timeout_ms = 1000, .hard = true },
        .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .idle_timeout_ms = 2000, .policy = .{ .max_attempts = 1 } },
    }, false, "go", &out.writer);
    try peer.await(t.io);
    try t.expectEqual(124, code);
    try t.expect(std.mem.find(u8, out.written(), "\"status\":\"cancelled\",\"stop_reason\":\"timeout\"") != null);
    try expectHandoff(a, out.written(), "timeout", 1);
    const group = try tmp.dir.readFileAlloc(t.io, "group", a, .limited(32));
    const pid = try std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, group, "\n"), 10);
    try t.expectError(error.ProcessNotFound, posix.kill(-pid, @fromBackingInt(0)));
}

test "retry charges, hard send boundaries, soft publication and final crossings" {
    const t = std.testing;
    const failed: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.failed\",\"status\":500,\"response\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" };
    const dropped: TestPeer.Reply = .{ .body = "" };
    const call = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"},{"type":"function_call","name":"bash","call_id":"b","arguments":"{\"command\":\"true\"}"}
    );
    const end = TestPeer.answered;
    const Case = struct { replies: []const TestPeer.Reply, limits: m.Limits, code: u8, cost: ?u64, reason: []const u8, unknown_price: bool = false };
    for ([_]Case{
        .{ .replies = &.{ failed, call }, .limits = .{ .hard = true, .max_turns = 1 }, .code = 3, .cost = 7, .reason = "turn_limit" },
        .{ .replies = &.{failed}, .limits = .{ .hard = true, .max_cost_microusd = 2 }, .code = 3, .cost = 2, .reason = "cost_limit" },
        .{ .replies = &.{dropped}, .limits = .{ .hard = true, .max_cost_microusd = 10 }, .code = 3, .cost = null, .reason = "cost_limit" },
        .{ .replies = &.{ dropped, end }, .limits = .{ .max_cost_microusd = 10 }, .code = 0, .cost = null, .reason = "done" },
        .{ .replies = &.{ call, end }, .limits = .{ .max_cost_microusd = 1 }, .code = 0, .cost = null, .reason = "done", .unknown_price = true },
        .{ .replies = &.{end}, .limits = .{ .hard = true, .max_cost_microusd = 1 }, .code = 0, .cost = 5, .reason = "done" },
        .{ .replies = &.{ call, end }, .limits = .{ .max_cost_microusd = 5, .max_turns = 1 }, .code = 0, .cost = 10, .reason = "cost_limit" },
        // A soft limit keeps its reason, but does not excuse an empty answer.
        .{ .replies = &.{ call, TestPeer.complete("") }, .limits = .{ .max_cost_microusd = 5, .max_turns = 1 }, .code = 5, .cost = 10, .reason = "cost_limit" },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        const r = &rig.r;
        r.opts.limits = case.limits;
        var export_run = try rt.HandoffRun.init(a, r, "/", null);
        if (!case.unknown_price) r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
        r.link.opts.policy = .{ .max_attempts = 2, .initial_delay_ms = 0 };
        r.link.opts.idle_timeout_ms = 1000;
        var ctl: Controller = .{ .r = r, .v = &view, .active = true, .eof = true };
        ctl.handoff = &export_run;
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, case.replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(case.code, try ctl.driveJson("go"));
        try peer.await(t.io);
        try t.expectEqual(case.replies.len, std.mem.count(u8, out.written(), "\"connecting\":"));
        try t.expectEqual(case.cost, r.spend.cost_microusd);
        try t.expectEqualDeep(r.spend, view.turn_usage);
        try t.expect(std.mem.find(u8, out.written(), try a.print("\"stop_reason\":\"{s}\"", .{case.reason})) != null);
        try expectHandoff(a, out.written(), case.reason, 1);
        if (case.code == 3) try t.expect(r.session.meta.status == .blocked and std.mem.find(u8, out.written(), "\"kind\":\"limit\"") != null);
        if (case.cost == null) try t.expectEqual(1, std.mem.count(u8, out.written(), "\"known\":false"));
        if (case.cost == 5) try t.expect(std.mem.find(u8, out.written(), "\"limits_crossed\":[\"cost\"]") != null);
        if (case.cost == 10) {
            const bytes = (try r.session.snapshot(a)).bytes;
            try t.expectEqual(1, std.mem.count(u8, bytes, "[host: turn limit 1, cost limit $0.000005 reached."));
            try t.expect(std.mem.find(u8, bytes, "[host:").? > std.mem.findLast(u8, bytes, "\"call_id\":\"b\"").?);
        }
    }
}

test "an answer without usage keeps its tool calls and makes the cost unknown" {
    const t = std.testing;
    const unmetered: TestPeer.Reply = .{ .body =
        \\data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"echo ran; echo cap=$HANU_MAX_COST\"}"}]}}
    ++ "\n\n" };
    const end = TestPeer.answered;
    for ([_]bool{ true, false }) |hard| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        const r = &rig.r;
        r.opts.limits = .{ .hard = hard, .max_cost_microusd = 1000 };
        r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
        r.link.opts.policy = .{ .max_attempts = 1 };
        r.link.opts.idle_timeout_ms = 1000;
        var ctl: Controller = .{ .r = r, .v = &view, .active = true, .eof = true };
        const replies: []const TestPeer.Reply = if (hard) &.{unmetered} else &.{ unmetered, end };
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(@as(u8, if (hard) 3 else 0), try ctl.driveJson("go"));
        try peer.await(t.io);
        const text = out.written();
        try t.expectEqual(replies.len, std.mem.count(u8, text, "\"connecting\":"));
        const snapshot = try r.session.snapshot(a);
        if (hard) try t.expect(!r.spend.estimated and snapshot.budget.last_in == null and snapshot.budget.usage.turn == 1);
        const bytes = snapshot.bytes;
        try t.expect(std.mem.find(u8, bytes, if (hard) "ran\\ncap=0\\n" else "ran\\ncap=\\n") != null);
        try t.expect(std.mem.find(u8, bytes, "[meter last_in=?/? last_cached=?") != null);
        try t.expectEqual(1, std.mem.count(u8, text, "\"known\":false"));
        try t.expect(std.mem.find(u8, text, "\"known\":false").? < std.mem.find(u8, text, "\"tool_started\":").?);
        for ([_][]const u8{ "\"cost_microusd\":null", "\"cost_own\":null", "\"cost_total\":null" }) |field| {
            try t.expect(std.mem.findPos(u8, text, std.mem.find(u8, text, "{\"result\":").?, field) != null);
        }
    }
}

test "a soft time limit ends retries, not an attempt in progress" {
    const t = std.testing;
    const Step = struct {
        status: []const u8 = "200 OK",
        wait_ms: u32 = 0,
        first: []const u8 = "",
        pause_ms: u32 = 0,
        rest: []const u8 = "",

        fn asks(comptime wait: []const u8) @This() {
            return .{ .status = "429 Too Many Requests\r\nRetry-After: " ++ wait, .rest = "rate limited" };
        }

        fn serve(listener: *Io.net.Server, steps: []const @This()) !void {
            for (steps) |step| {
                const stream = try listener.accept(t.io);
                defer stream.close(t.io);
                var in: [8192]u8 = undefined;
                var buffer: [1024]u8 = undefined;
                var reader = stream.reader(t.io, &in);
                var writer = stream.writer(t.io, &buffer);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var request = try server.receiveHead();
                _ = try request.readerExpectNone(&.{}).discardRemaining();
                try t.io.sleep(.fromMilliseconds(step.wait_ms), .awake);
                const w = &writer.interface;
                try w.print("HTTP/1.1 {s}\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n{s}", .{ step.status, step.first });
                try w.flush();
                try t.io.sleep(.fromMilliseconds(step.pause_ms), .awake);
                try w.writeAll(step.rest);
                try w.flush();
            }
        }
    };
    const busy: Step = .{ .status = "429 Too Many Requests", .rest = "rate limited" };
    const work: Step = .{ .rest = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"sleep 0.4\"}"}
    ).body };
    const text = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}\n\n";
    const end = TestPeer.answered.body;
    const Case = struct {
        name: []const u8,
        steps: []const Step,
        timeout_ms: u64 = 300,
        hard: bool = false,
        delay_ms: u32 = 0,
        factor: f64 = 2,
        idle_ms: u32 = 30_000,
        attempts: u8 = 3,
        retry: bool = true,
        huge: bool = false,
        crossed: bool = true,
        /// How long the reader blocks the retry report.
        block_ms: u32 = 0,
        /// Generous for slow machines, but below the 30 s of a silent request
        /// and the 60 s of a retry wait that ignores the limit.
        max_ms: i64 = 15_000,
        requests: usize,
        retries: usize = 0,
        code: u8 = 1,
        reason: []const u8 = "timeout",
        failure: []const u8 = "ProviderFailed",
        detail: ?[]const u8 = null,
    };
    const Slow = struct {
        var block_ms: u32 = 0;

        fn emit(ptr: *anyopaque, report: rt.Report) !void {
            try HeadlessHost.emit(ptr, report);
            if (report == .retrying) try t.io.sleep(.fromMilliseconds(block_ms), .awake);
        }
    };
    for ([_]Case{
        .{ .name = "retry wait crosses the limit", .steps = &.{ busy, busy }, .timeout_ms = 2000, .delay_ms = 60_000, .requests = 1, .retries = 1, .detail = "http 429: rate limited" },
        .{ .name = "second wait crosses the limit", .steps = &.{ busy, busy, busy }, .timeout_ms = 3000, .delay_ms = 100, .factor = 600, .requests = 2, .retries = 2, .detail = "http 429: rate limited" },
        .{ .name = "wait after a partial drop crosses the limit", .steps = &.{ .{ .first = text }, busy }, .timeout_ms = 2000, .delay_ms = 60_000, .requests = 1, .retries = 1, .detail = "drop" },
        // A wait that ignores the blocked time takes at least timeout_ms + block_ms.
        .{ .name = "retry report blocks", .steps = &.{ busy, busy }, .timeout_ms = 4000, .delay_ms = 60_000, .block_ms = 3500, .requests = 1, .retries = 1, .max_ms = 7400, .detail = "http 429: rate limited" },
        .{ .name = "commit fails after the limit", .steps = &.{.{ .first = text }}, .timeout_ms = 0, .huge = true, .requests = 1, .reason = "error", .failure = "ContextTooLarge" },
        .{ .name = "not retryable", .steps = &.{.{ .status = "401 Unauthorized", .rest = "bad key" }}, .timeout_ms = 0, .requests = 1, .reason = "error", .detail = "http 401" },
        .{ .name = "retry disabled", .steps = &.{busy}, .timeout_ms = 0, .retry = false, .requests = 1, .reason = "error", .detail = "http 429: rate limited" },
        .{ .name = "attempts exhausted", .steps = &.{busy}, .timeout_ms = 0, .attempts = 1, .requests = 1, .reason = "error", .detail = "http 429: rate limited" },
        .{ .name = "long Retry-After", .steps = &.{Step.asks("2778")}, .timeout_ms = 10_000, .crossed = false, .attempts = 11, .requests = 1, .reason = "error", .detail = "http 429, retry after 46m18s: rate limited" },
        .{ .name = "two days of Retry-After", .steps = &.{Step.asks("172800")}, .timeout_ms = 10_000, .crossed = false, .attempts = 11, .requests = 1, .reason = "error", .detail = "http 429, retry after 2880m: rate limited" },
        .{ .name = "long Retry-After after the limit", .steps = &.{Step.asks("2778")}, .timeout_ms = 0, .attempts = 11, .requests = 1, .detail = "http 429, retry after 46m18s: rate limited" },
        .{ .name = "limit passed before the first failure", .steps = &.{ busy, busy }, .timeout_ms = 0, .requests = 1, .detail = "http 429: rate limited" },
        .{ .name = "limit passed before a later request fails", .steps = &.{ work, busy, busy }, .requests = 2, .code = 5, .detail = "http 429: rate limited" },
        .{ .name = "no response", .steps = &.{.{ .wait_ms = 30_000 }}, .idle_ms = 700, .requests = 1, .detail = "response headers timed out" },
        .{ .name = "dropped after output", .steps = &.{ .{ .first = text, .pause_ms = 600 }, busy }, .requests = 1, .detail = "drop" },
        .{ .name = "dropped after a tool call", .steps = &.{ work, .{ .first = text }, busy }, .requests = 2, .code = 5, .detail = "drop" },
        .{ .name = "slow headers", .steps = &.{.{ .wait_ms = 600, .rest = end }}, .requests = 1, .code = 0, .reason = "done" },
        .{ .name = "streaming", .steps = &.{.{ .first = text, .pause_ms = 600, .rest = end }}, .requests = 1, .code = 0, .reason = "done" },
        .{ .name = "request starts after the limit", .steps = &.{ work, .{ .rest = end } }, .requests = 2, .code = 0 },
        .{ .name = "hard limit", .steps = &.{busy}, .hard = true, .timeout_ms = 2000, .delay_ms = 2500, .requests = 1, .retries = 1, .code = 124 },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var observer = view.observer();
        observer.receive = Slow.emit;
        var rig = try ControllerFixture.init(a, tmp.dir, observer);
        defer rig.deinit();
        const r = &rig.r;
        r.opts.limits = .{ .timeout_ms = case.timeout_ms, .hard = case.hard };
        r.link.opts.policy = .{ .enabled = case.retry, .max_attempts = case.attempts, .initial_delay_ms = case.delay_ms, .backoff_factor = case.factor, .jitter = false };
        r.link.opts.idle_timeout_ms = case.idle_ms;
        var handoff = try rt.HandoffRun.init(a, r, "/", null);
        var ctl: Controller = .{ .r = r, .v = &view, .active = true, .eof = true, .handoff = &handoff };
        defer ctl.deinit();
        var peer = try t.io.concurrent(Step.serve, .{ &rig.listener, case.steps });
        defer peer.cancel(t.io) catch {};
        const prompt = if (case.huge) try a.alloc(u8, m.context.max_bytes) else "go";
        if (case.huge) @memset(@constCast(prompt), 'a');
        Slow.block_ms = case.block_ms;
        r.started_ms = Io.Clock.awake.now(t.io).toMilliseconds();
        try t.expectEqual(case.code, try ctl.driveJson(prompt));
        try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - r.started_ms < case.max_ms);
        try t.expectEqual(case.requests, std.mem.count(u8, out.written(), "\"connecting\":"));
        try t.expect(std.mem.find(u8, out.written(), "\"stream_dropped_after_tool\"") == null);
        try t.expectEqual(case.retries, std.mem.count(u8, out.written(), "\"retrying\":"));
        // Each report gives the time that is left, so the waits never add up to more than the limit.
        var waits = std.mem.splitSequence(u8, out.written(), "\"wait_ms\":");
        _ = waits.next();
        var waited: u64 = 0;
        while (waits.next()) |rest| waited += try std.fmt.parseInt(u64, std.mem.sliceTo(rest, ','), 10);
        if (!case.hard) try t.expect(waited <= case.timeout_ms);
        try t.expectEqual(@intFromBool(case.crossed), std.mem.count(u8, out.written(), "\"limit\":{"));
        const failed = std.mem.eql(u8, case.reason, "error");
        if (!failed) try expectHandoff(a, out.written(), case.reason, 1);
        if (case.code != 1 and case.code != 5) continue;
        const Result = struct { result: struct { status: []const u8, stop_reason: []const u8, @"error": []const u8, error_detail: ?[]const u8, limits_crossed: []const m.LimitKind } };
        const row = out.written()[std.mem.find(u8, out.written(), "{\"result\":").?..];
        const result = (try std.json.parseFromSliceLeaky(Result, a, std.mem.sliceTo(row, '\n'), .{ .ignore_unknown_fields = true })).result;
        try t.expectEqualStrings("error", result.status);
        try t.expectEqualStrings(case.reason, result.stop_reason);
        try t.expectEqualStrings(case.failure, result.@"error");
        if (case.detail != null and std.mem.eql(u8, case.detail.?, "drop")) {
            try t.expect(std.mem.find(u8, out.written(), "{\"turn_incomplete\":{\"text\":\"draft\"") != null);
            try t.expectEqual(2, std.mem.count(u8, out.written(), "\"stop_reason\":\"timeout\""));
            const head = try r.session.tree().get(r.session.meta.head);
            try t.expectEqualStrings("draft", head.kind.model_turn.assistant_text);
        }
        if (case.detail) |detail| try t.expect(std.mem.find(u8, result.error_detail.?, detail) != null) else try t.expect(result.error_detail == null);
        try t.expectEqualSlices(m.LimitKind, if (case.crossed) &.{.time} else &.{}, result.limits_crossed);
    }
}

test "final answer after tool rounds: retry, opt-out and exhaustion" {
    const t = std.testing;
    const first = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"}
    );
    const second = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"b","arguments":"{\"command\":\"true\"}"}
    );
    const drop: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}\n\n" };
    const answer = TestPeer.complete(
        \\{"type":"message","content":[{"type":"output_text","text":"full answer"}]}
    );
    const invalid = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"[]"}
    );
    const Case = struct { replies: []const TestPeer.Reply, opt_out: bool = false, reason: m.StopReason, started: usize = 2 };
    for ([_]Case{
        .{ .replies = &.{ first, second, drop }, .opt_out = true, .reason = .stream_dropped_after_tool },
        .{ .replies = &.{ first, second, drop, answer }, .reason = .done },
        .{ .replies = &.{ first, second, drop, drop }, .reason = .stream_dropped_after_tool },
        // A refused call ran nothing, so it is no tool work.
        .{ .replies = &.{ invalid, drop }, .opt_out = true, .reason = .@"error", .started = 0 },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        rig.r.link.opts.policy = .{ .max_attempts = 2, .initial_delay_ms = 0 };
        if (case.opt_out) rig.r.link.opts.policy.retry_on_midstream_drop = false;
        var handoff = try rt.HandoffRun.init(a, &rig.r, "/", null);
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true, .eof = true, .handoff = &handoff };
        defer ctl.deinit();
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, case.replies });
        defer peer.cancel(t.io) catch {};
        const code: u8 = if (case.reason == .done) 0 else if (case.started == 0) 1 else 5;
        try t.expectEqual(code, try ctl.driveJson("go"));
        try peer.await(t.io);
        try t.expectEqual(case.started, std.mem.count(u8, out.written(), "\"tool_started\":"));
        try t.expectEqual(@intFromBool(!case.opt_out), std.mem.count(u8, out.written(), "\"retrying\":"));
        if (case.reason == .done) try t.expectEqual(1, std.mem.count(u8, out.written(), "\"answer\":\"full answer\""));
        if (case.reason == .@"error") {
            try t.expect(std.mem.find(u8, out.written(), "\"stop_reason\":\"error\"") != null);
            try t.expect(std.mem.find(u8, out.written(), "stream_dropped_after_tool") == null);
        } else try expectHandoff(a, out.written(), @tagName(case.reason), 1);
    }
}

test "a last response without text to print fails the turn" {
    const t = std.testing;
    const message = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"";
    const call = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"a\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}";
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    const Case = struct { name: []const u8, replies: []const TestPeer.Reply, code: u8 = 1 };
    for ([_]Case{
        .{ .name = "empty", .replies = &.{TestPeer.complete("")} },
        .{ .name = "blank", .replies = &.{TestPeer.complete(message ++ " \\n\"}]}")} },
        .{ .name = "controls only", .replies = &.{TestPeer.complete(message ++ "\\u001b\"}]}")} },
        .{ .name = "reasoning only", .replies = &.{TestPeer.complete("{\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"thinking\"}]}")} },
        .{ .name = "text beside a call, then nothing", .replies = &.{ TestPeer.complete(message ++ "working\"}]}," ++ call), TestPeer.complete("") }, .code = 5 },
        .{ .name = "a call, then text", .replies = &.{ TestPeer.complete(call), TestPeer.answered }, .code = 0 },
    }) |case| for ([_]bool{ false, true }) |json| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(t.allocator);
        defer err.deinit();
        try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go", .json = json }, case.replies, case.code);
        const detail = "the last response has no answer text";
        if (json) {
            const want = if (case.code == 0) "\"status\":\"done\",\"stop_reason\":\"done\",\"effects_unknown\":false,\"error\":null,\"error_detail\":null" else "\"status\":\"error\",\"stop_reason\":\"error\",\"effects_unknown\":false,\"error\":\"EmptyAnswer\",\"error_detail\":\"" ++ detail ++ "\"";
            try t.expect(std.mem.find(u8, out.written(), want) != null);
            // The turn itself ended; only the result is an error.
            try t.expect(std.mem.find(u8, out.written(), "{\"status\":{\"done\":") != null);
        } else {
            try t.expectEqualStrings(if (case.code == 0) "ok\n" else "", out.written());
            try t.expectEqual(case.code != 0, std.mem.endsWith(u8, err.written(), "error: EmptyAnswer: " ++ detail ++ "\n"));
        }
    };
}

test "a plain run warns about a pipe on stdin that still holds data, and leaves the data there" {
    const t = std.testing;
    const warning = "warning: stdin was not read\n";
    for ([_]enum { data, ended, silent, empty, file, full }{ .data, .ended, .silent, .empty, .file, .full }) |case| for ([_]bool{ true, false }) |answers| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const pipe: Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
        defer pipe.close(t.io);
        const writer: Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
        if (case == .data or case == .ended or case == .full) try writer.writeStreamingAll(t.io, "log");
        const open = case == .data or case == .silent or case == .full;
        if (!open) writer.close(t.io);
        defer if (open) writer.close(t.io);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "log" });
        const file = try tmp.dir.openFile(t.io, "input", .{});
        defer file.close(t.io);
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(t.allocator);
        defer err.deinit();
        // The stderr that takes the line only if it has room; `full` has none.
        const stderr = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer for (stderr) |fd| Io.Threaded.closeFd(fd);
        if (case == .full) try fillBlockingPipe(stderr[1]);
        const reply = if (answers) TestPeer.answered else TestPeer.complete("");
        try runFixture(tmp.dir, .{ .in = if (case == .file) file else pipe, .out = &out.writer, .err = &err.writer, .heartbeat_fd = stderr[1], .version = "test", .prompt = "go" }, &.{reply}, @intFromBool(!answers));
        const warns = case == .data or case == .ended;
        try t.expectEqual(0, std.mem.count(u8, err.written(), warning));
        var ready = [_]posix.pollfd{.{ .fd = stderr[0], .events = posix.POLL.IN }};
        try t.expectEqual(@intFromBool(warns or case == .full), try posix.poll(&ready, 0));
        var line: [64]u8 = undefined;
        if (warns) try t.expectEqualStrings(warning, line[0..try posix.read(stderr[0], &line)]);
        try t.expectEqualStrings(if (answers) "ok\n" else "", out.written());
        if (!warns) continue;
        var left: [3]u8 = undefined;
        try t.expectEqual(3, try pipe.readStreaming(t.io, &.{&left}));
        try t.expectEqualStrings("log", &left);
    };
}

test "plain output says what a cancel or navigation did, once" {
    const t = std.testing;
    const calls = [_]m.CallFact{.{ .call_id = "a", .command = "true", .state = .not_started }};
    for ([_]struct { m.Action, []const u8 }{
        .{ .cancel, "[cancel] branch=main head=#3 · Workspace files and Git are not reverted.\n" },
        .{ .segment, "[/segment] branch=main head=#3 · Workspace files and Git are not reverted.\n" },
        .{ .branch, "[/branch] branch=main head=#3 · Workspace files and Git are not reverted.\n" },
        .{ .rewind, "[/rewind] branch=main head=#3 · Rewinds the conversation only. Workspace files and Git are not reverted.\n" },
        .{ .clear, "[/clear] branch=main head=#3 · Rewinds the conversation only. Workspace files and Git are not reverted.\n" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "", .json = false };
        try HeadlessHost.emit(&v, .{ .reconciled = .{ .branch = "main", .head = @fromBackingInt(3), .action = case[0] } });
        try t.expectEqualStrings(case[1], out.written());
        out.clearRetainingCapacity();
        try HeadlessHost.emit(&v, .{ .interrupted = .{ .action = case[0], .calls = &calls } });
        try t.expectEqualStrings("Interrupted\n  Planned but never started; no side effects: Bash \"a\" · not_started · \"true\"\n", out.written());
    }
}

test "a plain retry prints one line and drops it when stderr is full" {
    const t = std.testing;
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(pipe[0]);
    defer Io.Threaded.closeFd(pipe[1]);
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &w, .err = &w, .tty = null, .host = "", .json = false, .heartbeat = .{ .fd = pipe[1] } };
    const long: [600]u8 = @splat('x');
    for ([_][]const u8{ "http 429: rate\x1b limited", &long }, [_][]const u8{ "http 429: rate limited", long[0..400] }) |reason, shown| {
        try HeadlessHost.emit(&v, .{ .retrying = .{ .epoch = .initial, .attempt = 2, .max_attempts = 11, .wait_ms = 1000, .reason = reason } });
        var got: [1024]u8 = undefined;
        var fds = [_]posix.pollfd{.{ .fd = pipe[0], .events = posix.POLL.IN }};
        try t.expectEqual(1, try posix.poll(&fds, 0));
        var want: [512]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&want, "[retry 2/11] in 1000ms · {s}\n", .{shown}), got[0..try posix.read(pipe[0], &got)]);
    }
    // JSON reports the retry as an event on stdout only.
    v.json = true;
    try HeadlessHost.emit(&v, .{ .retrying = .{ .epoch = .initial, .attempt = 2, .max_attempts = 11, .wait_ms = 1000, .reason = "drop" } });
    try t.expectEqual(1, std.mem.count(u8, w.buffered(), "{\"retrying\":"));
    var ready = [_]posix.pollfd{.{ .fd = pipe[0], .events = posix.POLL.IN }};
    try t.expectEqual(0, try posix.poll(&ready, 0));
    w.end = 0;
    v.json = false;
    try fillBlockingPipe(pipe[1]);
    const Send = struct {
        fn run(host: *HeadlessHost, sent: *Io.Event) !void {
            defer sent.set(t.io);
            try HeadlessHost.emit(host, .{ .retrying = .{ .epoch = .initial, .attempt = 3, .max_attempts = 11, .wait_ms = 1000, .reason = "drop" } });
        }
    };
    var sent: Io.Event = .unset;
    var send = try t.io.concurrent(Send.run, .{ &v, &sent });
    const returned = sent.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    // Make room first, a whole page of any size, so that a blocked write ends and the test can report it.
    var got: [64 * 1024]u8 = undefined;
    _ = posix.read(pipe[0], &got) catch {};
    try send.await(t.io);
    while (try posix.poll(&ready, 0) != 0) {
        const n = try posix.read(pipe[0], &got);
        try t.expect(std.mem.findScalar(u8, got[0..n], '[') == null);
    }
    try returned;
    try t.expectEqual(0, w.end);
}

test "a failure after a command exits 5, only in that turn and also when the output is gone" {
    const t = std.testing;
    const call = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    );
    const refused: TestPeer.Reply = .{ .body = "bad request", .status = .bad_request };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
        defer ctl.deinit();
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &.{ call, refused, refused } });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(5, try ctl.turn("go"));
        try t.expectEqual(1, try ctl.turn("again"));
        try peer.await(t.io);
    }
    {
        // The command is announced, but its intent cannot be stored, so it never starts.
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const Block = struct {
            var dir: Io.Dir = undefined;

            fn emit(ptr: *anyopaque, report: rt.Report) !void {
                try HeadlessHost.emit(ptr, report);
                if (report != .tool_started) return;
                try dir.deleteFile(t.io, "meta.json");
                try dir.createDir(t.io, "meta.json", .default_dir);
            }
        };
        Block.dir = tmp.dir;
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var observer = view.observer();
        observer.receive = Block.emit;
        var rig = try ControllerFixture.init(a, tmp.dir, observer);
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
        defer ctl.deinit();
        // The fixture's shell starts in "/".
        const arguments = try std.json.Stringify.valueAlloc(a, .{ .command = try a.print("touch {s}/ran", .{try tmp.dir.realPathFileAlloc(t.io, ".", a)}) }, .{});
        const item = try std.json.Stringify.valueAlloc(a, .{ .type = "function_call", .name = "bash", .call_id = "one", .arguments = arguments }, .{});
        const touch: TestPeer.Reply = .{ .body = try a.print("data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"output\":[{s}],\"usage\":{{\"input_tokens\":3,\"output_tokens\":2}}}}}}\n\n", .{item}) };
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &.{touch} });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(1, try ctl.turn("go"));
        try t.expectEqual(1, std.mem.count(u8, out.written(), "\"tool_started\":"));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "ran", .{}));
        try peer.await(t.io);
    }
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_][]const TestPeer.Reply{ &.{ call, TestPeer.answered }, &.{TestPeer.answered} }) |replies| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
        defer peer.cancel(t.io) catch {};
        var closed: Io.Writer = .fixed(&.{});
        var err: Io.Writer.Allocating = .init(a);
        const code = run(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
            .model = "fixture",
            .session_id = "gone",
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, .{ .version = "test", .in = stdin, .out = &closed, .err = &err.writer, .prompt = "go" });
        if (replies.len == 2) try t.expectEqual(5, try code) else try t.expectError(error.WriteFailed, code);
        try peer.await(t.io);
    }
}

test "headless result ends a successful turn" {
    try expectResult(&.{TestPeer.answered}, null, "done", 3, 2);
}

test "headless result ends a failed provider turn" {
    try expectResult(&.{.{ .body = "bad request", .status = .bad_request }}, error.ProviderFailed, "error", 0, 0);
}

test "headless result covers both requests of a tool continuation" {
    const call =
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    ;
    try expectResult(&.{ TestPeer.complete(call), TestPeer.answered }, null, "done", 6, 4);
    const incomplete: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}\n\n" ++
        "data: {\"type\":\"response.incomplete\"}\n\n" };
    try expectResult(&.{ TestPeer.complete(call), incomplete }, error.ProviderFailed, "error", 3, 2);
}

fn expectResult(replies: []const TestPeer.Reply, failure: ?anyerror, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var out: Io.Writer.Allocating = .init(a);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
    defer peer.cancel(t.io) catch {};
    const handoff = try tmp.dir.createDirPathOpen(t.io, "handoff", .{ .open_options = .{ .iterate = true } });
    defer handoff.close(t.io);
    const outcome = try testRun(tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "turn-session",
        .link = .{ .url = url, .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
    }, false, "go", &out.writer);
    try t.expectEqual(@as(u8, if (failure == null) 0 else if (replies.len == 1) 1 else 5), outcome);
    try expectResultRows(a, out.written(), replies.len, "turn-session", status, input_tokens, output_tokens);
    if (failure == null) {
        var files = handoff.iterate();
        try t.expect(try files.next(t.io) == null);
    }
    try peer.await(t.io);
}

fn expectResultRows(a: std.mem.Allocator, bytes: []const u8, request_count: usize, session_id: []const u8, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const first = try std.json.parseFromSliceLeaky(std.json.Value, a, lines.next().?, .{});
    try t.expect(first.object.count() == 1 and first.object.contains("start"));
    const start = first.object.get("start").?.object;
    try t.expectEqual(2, start.get("schema").?.integer);
    try t.expectEqualStrings(session_id, start.get("session_id").?.string);
    try t.expectEqualStrings("test", start.get("version").?.string);
    var requests: usize = 0;
    var results: usize = 0;
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        try t.expect(!row.object.contains("feedback_ack"));
        if (row.object.contains("connecting")) requests += 1;
        if (row.object.contains("result")) {
            results += 1;
            try t.expect(lines.peek() == null);
            const result = try std.json.parseFromSliceLeaky(struct {
                result: struct { schema: u32, status: []const u8, input_tokens: u64, output_tokens: u64, duration_ms: u64, session_id: []const u8 },
            }, a, line, .{ .ignore_unknown_fields = true });
            try t.expectEqual(2, result.result.schema);
            const fields = row.object.get("result").?.object;
            try t.expectEqual(1, fields.get("turn").?.integer);
            try t.expectEqualStrings(start.get("model").?.string, fields.get("requested_model").?.string);
            try t.expect(fields.get("model").? == .null);
            try t.expectEqualStrings(if (std.mem.eql(u8, status, "done")) "done" else "error", fields.get("stop_reason").?.string);
            if (std.mem.eql(u8, status, "done")) try t.expect((fields.get("handoff") orelse .null) == .null);
            try t.expectEqual(fields.get("error").? == .string and std.mem.eql(u8, fields.get("error").?.string, "EffectsUnknown"), fields.get("effects_unknown").?.bool);
            try t.expectEqual(0, fields.get("limits_crossed").?.array.items.len);
            try t.expectEqualStrings(status, result.result.status);
            try t.expectEqual(input_tokens, result.result.input_tokens);
            try t.expectEqual(output_tokens, result.result.output_tokens);
            try t.expectEqualStrings(session_id, result.result.session_id);
        }
    }
    try t.expectEqual(request_count, requests);
    try t.expectEqual(1, results);
}

test "headless JSON normal turn and steer cancel keep event order and never emit the unsent sentinel" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var view: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try t.allocator.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    defer t.allocator.free(url);
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "m",
        .session_id = "s",
        .link = .{ .url = url, .key = "fixture", .mode = .sse },
    }, false, .{ .ptr = &view, .receive = HeadlessHost.emit });
    defer r.deinit();
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &.{TestPeer.complete("")} });
    defer peer.cancel(t.io) catch {};
    try r.run(.human, "sent");
    try peer.await(t.io);
    try r.post(.{ .steer = "UNSENT-SENTINEL" });
    try r.post(.cancel);
    try r.drainCommands();
    try t.expect(r.steered == 0 and !r.held);
    const bytes = out.written();
    try t.expect(std.mem.find(u8, bytes, "UNSENT-SENTINEL") == null and std.mem.findScalar(u8, bytes, 27) == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ "status", "steering_count", "user", "connecting", "link_state", "budget", "status", "steering_count", "cwd", "budget", "steering_count", "reconciled", "status" }, 0..) |key, i| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
        if (std.mem.eql(u8, key, "steering_count")) try t.expectEqual(@as(i64, @intFromBool(i == 7)), row.value.object.get(key).?.integer);
    }
    try t.expect(lines.next() == null);
}

const badModel: TestPeer.Reply = .{ .status = .bad_request, .body =
    \\{"error":{"message":"unknown model\ntry another\u001b"},"input":"private"}
};
const badModelDetail = "http 400: unknown model\\ntry another\\x1b";

fn expectFailureDetail(reply: TestPeer.Reply, expected: []const u8, field: enum { status, result, plain }) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(t.allocator);
    defer err.deinit();
    try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go", .json = field != .plain }, &.{reply}, 1);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (field == .plain) {
        try t.expectEqualStrings("", out.written());
        return t.expect(std.mem.endsWith(u8, err.written(), try a.print("error: ProviderFailed: {s}\n", .{expected})));
    }
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const value = row.object.get(@tagName(field)) orelse continue;
        if (field == .status) {
            const failure = value.object.get("error") orelse continue;
            return t.expectEqualStrings(expected, failure.object.get("msg").?.string);
        }
        try t.expectEqualStrings("ProviderFailed", value.object.get("error").?.string);
        const detail = value.object.get("error_detail") orelse return error.MissingErrorDetail;
        return t.expectEqualStrings(expected, detail.string);
    }
    return error.MissingEvent;
}

test "provider detail in status escapes controls and excludes other fields" {
    try expectFailureDetail(badModel, badModelDetail, .status);
}

test "provider detail in result accompanies the stable error name" {
    try expectFailureDetail(badModel, badModelDetail, .result);
}

test "provider detail in plain failure line goes to stderr" {
    try expectFailureDetail(badModel, badModelDetail, .plain);
}

test "provider detail keeps the first non-JSON line only" {
    try expectFailureDetail(.{ .body = "unknown model\r\nprivate", .status = .bad_request }, "http 400: unknown model", .result);
}

test "provider detail redacts the echoed Authorization header on HTTP 400" {
    const reply: TestPeer.Reply = .{ .status = .bad_request, .body = "Authorization: Bearer fixture\r\nprivate" };
    const expected = "http 400: Authorization: Bearer [redacted]";
    try expectFailureDetail(reply, expected, .result);
    try expectFailureDetail(reply, expected, .plain);
}

test "provider detail redacts every decoded key in a JSON error" {
    try expectFailureDetail(.{ .status = .bad_request, .body =
        \\{"error":{"message":"fixture and fi\u0078ture"}}
    }, "http 400: [redacted] and [redacted]", .status);
}

test "provider detail redacts a key across the excerpt boundary" {
    const prefix: [197]u8 = @splat('a');
    try expectFailureDetail(.{ .body = prefix ++ "fixture", .status = .bad_request }, "http 400: " ++ prefix, .result);
}

test "provider detail stops at a UTF-8 boundary within 200 bytes" {
    const prefix: [197]u8 = @splat('a');
    try expectFailureDetail(.{ .body = prefix ++ "界more", .status = .bad_request }, "http 400: " ++ prefix ++ "界", .status);
    try expectFailureDetail(.{ .body = prefix ++ "a界more", .status = .bad_request }, "http 400: " ++ prefix ++ "a", .status);
}

test "provider detail includes the reason in a remote 400 event" {
    try expectFailureDetail(.{ .body = "data: {\"type\":\"error\",\"status\":400,\"error\":{\"message\":\"invalid input\"}}\n\n" }, "http 400: invalid input", .result);
}

test "tool_started with 65 continuation bytes does not underflow UTF-8 backtrack" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{
        .a = t.allocator,
        .io = t.io,
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
        .host = "local",
        .json = true,
        .heartbeat = .{ .ms = 1000 },
    };
    const cont: [65]u8 = @splat(0x80);
    try HeadlessHost.emit(&v, .{ .tool_started = &cont });
    try t.expectEqual(0, v.heartbeat.tool_len);
    try t.expectEqual(.tool, v.heartbeat.phase);
    const boundary = @as([63]u8, @splat('a')) ++ "界";
    try HeadlessHost.emit(&v, .{ .tool_started = boundary });
    try t.expectEqual(63, v.heartbeat.tool_len);
    try t.expectEqualStrings(boundary[0..63], v.heartbeat.tool_id[0..v.heartbeat.tool_len]);
}

fn fillBlockingPipe(fd: posix.fd_t) !void {
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
    if (posix.errno(fl) != .SUCCESS) return error.FcntlFailed;
    const saved: usize = @intCast(fl);
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, saved | nonblock)) != .SUCCESS) return error.FcntlFailed;
    defer _ = posix.system.fcntl(fd, posix.F.SETFL, saved);
    const chunk: [4096]u8 = @splat(' ');
    while (true) {
        const rc = posix.system.write(fd, &chunk, chunk.len);
        if (posix.errno(rc) == .AGAIN) break;
        if (posix.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
    var one: [1]u8 = .{' '};
    while (true) {
        const rc = posix.system.write(fd, &one, 1);
        if (posix.errno(rc) == .AGAIN) break;
        if (posix.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
}

fn drainPipe(fd: posix.fd_t) void {
    var buf: [4096]u8 = undefined;
    while (posix.read(fd, &buf)) |n| {
        if (n == 0) return;
    } else |_| return;
}

fn waitStreamLocked(v: *HeadlessHost) !void {
    const deadline_ms = Io.Clock.awake.now(std.testing.io).toMilliseconds() + 2000;
    while (Io.Clock.awake.now(std.testing.io).toMilliseconds() < deadline_ms) {
        if (!v.stream_lock.tryLock()) return;
        v.stream_lock.unlock(std.testing.io);
        try Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.StreamNotLocked;
}

test "pipe backpressure never deadlocks SIGINT or submit(.cancel) on turn_lock/stream_lock" {
    const t = std.testing;
    // Case 1: stdout pipe fills just before turn finalization (writeResult).
    {
        const Hook = struct {
            ctl: *Controller,
            pipe_wr: posix.fd_t,
            filled: Io.Event = .unset,

            fn report(ctx: *anyopaque, e: rt.Report) !void {
                const h: *@This() = @ptrCast(@alignCast(ctx));
                try HeadlessHost.emit(h.ctl.v, e);
                if (e == .status and e.status == .done) {
                    try fillBlockingPipe(h.pipe_wr);
                    h.filled.set(t.io);
                }
            }
        };
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var ctl: Controller = undefined;
        var hook: Hook = .{ .ctl = &ctl, .pipe_wr = pipe[1] };
        var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
        defer rig.deinit();
        ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
        defer ctl.deinit();
        const replies = [_]TestPeer.Reply{TestPeer.answered};
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        var driver = try t.io.concurrent(Controller.driveJson, .{ &ctl, "go" });
        defer _ = driver.cancel(t.io) catch {};
        try hook.filled.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        try waitStreamLocked(&view);
        // While writeResult is blocked holding stream_lock on the full pipe,
        // interrupt() and submit(.steer) must acquire turn_lock immediately.
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, struct {
            fn act(c: *Controller) !void {
                try c.interrupt();
                try c.submit(.{ .steer = "queued" });
            }
        }.act, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        const code = try driver.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
        try peer.await(t.io);
    }

    // Case 2: stdout pipe fills during an active turn; submit(.cancel) + interrupt() cancel promptly.
    {
        const Hook = struct {
            ctl: *Controller,
            pipe_wr: posix.fd_t,
            filled: Io.Event = .unset,

            fn report(ctx: *anyopaque, e: rt.Report) !void {
                const h: *@This() = @ptrCast(@alignCast(ctx));
                try HeadlessHost.emit(h.ctl.v, e);
                if (e == .connecting) {
                    try fillBlockingPipe(h.pipe_wr);
                    h.filled.set(t.io);
                }
            }
        };
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var ctl: Controller = undefined;
        var hook: Hook = .{ .ctl = &ctl, .pipe_wr = pipe[1] };
        var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
        defer rig.deinit();
        ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
        defer ctl.deinit();
        const call = TestPeer.complete(
            \\{"type":"function_call","name":"bash","call_id":"slow","arguments":"{\"command\":\"sleep 30\",\"timeout_s\":30}"}
        );
        const replies = [_]TestPeer.Reply{call};
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        var driver = try t.io.concurrent(Controller.driveJson, .{ &ctl, "go" });
        defer _ = driver.cancel(t.io) catch {};
        try hook.filled.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        try waitStreamLocked(&view);
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, struct {
            fn act(c: *Controller) !void {
                try c.submit(.cancel);
                try c.interrupt();
            }
        }.act, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        const code = try driver.await(t.io);
        try t.expectEqual(@as(u8, 130), code);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
        try peer.await(t.io);
    }

    // Case 3: idle submit(.cancel) releases turn_lock before HeadlessHost.emit("NoActiveTurn").
    {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        try fillBlockingPipe(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = false };
        defer ctl.deinit();
        var sub = try t.io.concurrent(Controller.submit, .{ &ctl, .cancel });
        defer _ = sub.cancel(t.io) catch {};
        try waitStreamLocked(&view);
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, Controller.interrupt, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        try sub.await(t.io);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
    }

    // Case 4: plain-mode finish serializes under stream_lock without holding turn_lock.
    {
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(t.allocator);
        defer err_w.deinit();
        var view: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &err_w.writer, .tty = null, .host = "local", .json = false };
        defer view.answer.deinit(t.allocator);
        try view.answer.appendSlice(t.allocator, "final answer");
        view.stream_lock.lockUncancelable(t.io);
        var finished = try t.io.concurrent(HeadlessHost.finish, .{ &view, Outcome{ .code = 0, .status = "done", .reason = .done }, 0, 1, undefined, &.{} });
        defer _ = finished.cancel(t.io) catch {};
        try Io.sleep(t.io, .fromMilliseconds(20), .awake);
        // Must not have written while stream_lock is held by another caller.
        try t.expectEqual(@as(usize, 0), out.written().len);
        view.stream_lock.unlock(t.io);
        try finished.await(t.io);
        try t.expectEqualStrings("final answer\n", out.written());
    }
}

test "heartbeat writes to injected Launch.heartbeat_fd instead of hardcoded stdout/stderr" {
    const t = std.testing;
    const SlowPeer = struct {
        fn reply(listener: *Io.net.Server, heartbeat: posix.fd_t, response: TestPeer.Reply) !void {
            var fds = [_]posix.pollfd{.{ .fd = listener.socket.handle, .events = posix.POLL.IN }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            // Hold the response until a heartbeat arrives, however slow the host is.
            var beat = [_]posix.pollfd{.{ .fd = heartbeat, .events = posix.POLL.IN }};
            if (try posix.poll(&beat, 5000) == 0) return error.NoHeartbeat;
            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
            });
        }
    };
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_]bool{ true, false }) |json| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const hb = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        defer Io.Threaded.closeFd(hb[0]);
        defer Io.Threaded.closeFd(hb[1]);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var peer = try t.io.concurrent(SlowPeer.reply, .{ &listener, hb[0], TestPeer.answered });
        defer peer.cancel(t.io) catch {};
        var env = std.process.Environ.Map.init(a);
        const out_file = try tmp.dir.createFile(t.io, "out.log", .{});
        defer out_file.close(t.io);
        const err_file = try tmp.dir.createFile(t.io, "err.log", .{});
        defer err_file.close(t.io);
        var out_buf: [4096]u8 = undefined;
        var err_buf: [4096]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var err_w = err_file.writerStreaming(t.io, &err_buf);
        const code = try run(t.allocator, t.io, tmp.dir, &env, "/", .{
            .model = "fixture",
            .session_id = "hb",
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, .{
            .version = "test",
            .json = json,
            .prompt = "go",
            .heartbeat_ms = 20,
            .heartbeat_fd = hb[1],
            .in = stdin,
            .out = &out_w.interface,
            .err = &err_w.interface,
        });
        try peer.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        var buf: [4096]u8 = undefined;
        const n = try posix.read(hb[0], &buf);
        const got = buf[0..n];
        if (json) {
            try t.expect(std.mem.find(u8, got, "\"heartbeat\":{\"turn\":1,\"phase\":\"model\"") != null);
        } else {
            try t.expect(std.mem.find(u8, got, "[heartbeat] model ") != null);
        }
        const out_text = try tmp.dir.readFileAlloc(t.io, "out.log", a, .unlimited);
        const err_text = try tmp.dir.readFileAlloc(t.io, "err.log", a, .unlimited);
        try t.expect(std.mem.find(u8, out_text, "heartbeat") == null);
        try t.expect(std.mem.find(u8, err_text, "heartbeat") == null);
    }
}

test "HeadlessHost notifyIdle closes the postFiles to changed.wait gap 1000 times" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var host: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(arena.allocator(), tmp.dir, host.observer());
    defer rig.deinit();
    const r = &rig.r;
    const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };
    for (0..1000) |i| {
        // The real worker's non-worktree path needs no provider or Git subprocess.
        r.capture = .{ .active = true };
        r.capture.worker = try t.io.concurrent(@TypeOf(r.capture).run, .{r});
        try r.capture.ready.waitTimeout(t.io, limit);
        {
            host.turn_lock.lockUncancelable(t.io);
            defer host.turn_lock.unlock(t.io);
            try t.expect(!r.mail().files);
            r.closeFiles();
            if (i % 2 == 0) {
                // Force publication in the gap after the negative predicate check,
                // before registering as a waiter. The other half race freely.
                const q = &r.queue;
                q.mutex.lockUncancelable(t.io);
                defer q.mutex.unlock(t.io);
                while (q.files == null) try q.ready.waitTimeout(t.io, &q.mutex, limit);
            }
            try host.changed.waitTimeout(t.io, &host.turn_lock, limit);
            try t.expect(r.mail().files);
        }
        r.drainFiles();
        try t.expect(!r.mail().files and r.capture.worker == null);
    }
}

test "headless watches termination signals but preserves ignored SIGHUP" {
    var prior: posix.Sigaction = undefined;
    posix.sigaction(.HUP, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, &prior);
    defer posix.sigaction(.HUP, &prior, null);
    var signals = try Signals.init();
    defer signals.deinit();
    for ([_]posix.SIG{ .TERM, .QUIT, .INT }) |sig| try std.testing.expect(posix.sigismember(&signals.mask, sig));
    try std.testing.expect(!posix.sigismember(&signals.mask, .HUP));
    var current: posix.Sigaction = undefined;
    posix.sigaction(.HUP, null, &current);
    try std.testing.expectEqual(posix.SIG.IGN, current.handler.handler);
}

test "second signal cannot bypass command cleanup but cuts short a stalled result" {
    const t = std.testing;
    var shutdown: Signals.Shutdown = .{ .first = .TERM };
    var progress: Signals.Progress = .{};
    progress.writing_since.store(100, .release);
    try t.expectEqual(null, shutdown.exitCode(0, false, .QUIT, &progress));
    try t.expectEqual(null, shutdown.exitCode(5000, false, .HUP, &progress));
    try t.expectEqual(null, shutdown.exitCode(5100, true, null, &progress));
    try t.expectEqual(129, shutdown.exitCode(5101, true, .HUP, &progress));
    try t.expectEqual(null, shutdown.exitCode(5599, true, null, &progress));
    try t.expectEqual(143, shutdown.exitCode(5600, true, null, &progress));
}

test "finishing expires independently of output progress" {
    const t = std.testing;
    var shutdown: Signals.Shutdown = .{ .first = .INT };
    var progress: Signals.Progress = .{};
    try t.expectEqual(null, shutdown.exitCode(100, true, null, &progress));
    try t.expect(!shutdown.expired(5099));
    try t.expect(shutdown.expired(5100));
    try t.expectEqual(null, shutdown.exitCode(5100, true, null, &progress));
    try t.expectEqual(null, shutdown.exitCode(5599, true, null, &progress));
    progress.flushed.store(5500, .release);
    try t.expectEqual(null, shutdown.exitCode(5700, true, null, &progress));
    progress.writing_since.store(5800, .release);
    try t.expectEqual(null, shutdown.exitCode(6000, true, null, &progress));
    try t.expectEqual(130, shutdown.exitCode(6300, true, null, &progress));
}

const fb_project_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const FeedbackEnv = struct {
    tmp: std.testing.TmpDir,
    data_root: [:0]u8,
    session_dir: Io.Dir,
    cwd: [:0]u8,
    env: std.process.Environ.Map,

    fn init(a: std.mem.Allocator, sid: []const u8) !FeedbackEnv {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const data_dir = try tmp.dir.createDirPathOpen(io, "data", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer data_dir.close(io);
        const data_root = try tmp.dir.realPathFileAlloc(io, "data", a);
        errdefer a.free(data_root);
        const rel = try std.fmt.allocPrint(a, "data/sessions/{s}/{s}", .{ fb_project_key, sid });
        defer a.free(rel);
        const session_dir = try tmp.dir.createDirPathOpen(io, rel, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        errdefer session_dir.close(io);
        const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(cwd);
        var env = std.process.Environ.Map.init(a);
        errdefer env.deinit();
        if (std.testing.environ.getPosix("PATH")) |path| try env.put("PATH", path);
        return .{ .tmp = tmp, .data_root = data_root, .session_dir = session_dir, .cwd = cwd, .env = env };
    }

    fn deinit(e: *FeedbackEnv, a: std.mem.Allocator) void {
        e.env.deinit();
        e.session_dir.close(std.testing.io);
        a.free(e.data_root);
        a.free(e.cwd);
        e.tmp.cleanup();
    }

    fn options(e: *const FeedbackEnv, url: []const u8, sid: []const u8) rt.Options {
        return .{
            .model = "fixture",
            .session_id = sid,
            .defer_navigation = true,
            .data_root = e.data_root,
            .project_key = fb_project_key,
            .link = .{ .url = url, .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        };
    }

    fn runJson(e: *FeedbackEnv, sid: []const u8, data: []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
        const t = std.testing;
        try e.tmp.dir.writeFile(t.io, .{ .sub_path = "in.jsonl", .data = data });
        const stdin = try e.tmp.dir.openFile(t.io, "in.jsonl", .{});
        defer stdin.close(t.io);
        return run(t.allocator, t.io, e.session_dir, &e.env, e.cwd, e.options("http://fixture.invalid", sid), .{
            .version = "test",
            .json = true,
            .in = stdin,
            .out = out,
            .err = err,
        });
    }
};

const FeedbackRig = struct {
    fe: FeedbackEnv,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    view: HeadlessHost,
    r: rt,
    ctl: Controller,
    entered: Io.Event = .unset,
    pause: Io.Event = .unset,

    fn init(rig: *FeedbackRig, sid: []const u8, url: []const u8) !void {
        const t = std.testing;
        rig.fe = try FeedbackEnv.init(t.allocator, sid);
        errdefer rig.fe.deinit(t.allocator);
        rig.out = .init(t.allocator);
        errdefer rig.out.deinit();
        rig.err = .init(t.allocator);
        errdefer rig.err.deinit();
        rig.entered = .unset;
        rig.pause = .unset;
        rig.view = .{ .a = t.allocator, .io = t.io, .out = &rig.out.writer, .err = &rig.err.writer, .tty = null, .host = "local", .json = true };
        rig.r = try rt.init(t.allocator, t.io, rig.fe.session_dir, &rig.fe.env, rig.fe.cwd, rig.fe.options(url, sid), false, rig.view.observer());
        errdefer rig.r.deinit();
        rig.ctl = .{ .r = &rig.r, .v = &rig.view };
    }

    fn pauseWriter(rig: *FeedbackRig) void {
        rig.r.feedback_writer.test_entered = &rig.entered;
        rig.r.feedback_writer.test_pause = &rig.pause;
    }

    fn deinit(rig: *FeedbackRig) void {
        rig.pause.set(std.testing.io);
        rig.ctl.deinit();
        rig.r.deinit();
        rig.err.deinit();
        rig.out.deinit();
        rig.fe.deinit(std.testing.allocator);
    }
};

fn parseFeedbackAcks(a: std.mem.Allocator, text: []const u8) ![]std.json.ObjectMap {
    var list: std.ArrayList(std.json.ObjectMap) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const row = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        if (row.get("feedback_ack")) |ack| try list.append(a, ack.object);
    }
    return list.items;
}

fn findAck(acks: []const std.json.ObjectMap, id: []const u8) ?std.json.ObjectMap {
    for (acks) |ack| if (std.mem.eql(u8, ack.get("id").?.string, id)) return ack;
    return null;
}

test "JSONL feedback input parser enforces strict fields, bounds and task-only acceptance" {
    const t = std.testing;
    const uf = m.user_feedback;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Minimal defaults, full task feedback with decoded escapes, and explicit nulls + tool_call + node_id 0.
    try t.expectEqualDeep(rt.Command{ .feedback = .{ .rating = .up } }, try input.command(a, "{\"feedback\":{\"rating\":\"up\"}}"));
    try t.expectEqualDeep(
        rt.Command{ .feedback = .{ .id = "fb-20", .source = .advisor, .rating = .down, .kind = .prompt, .note = "line1\nline2", .acceptance = .rejected, .target_type = .episode, .node_id = 42 } },
        try input.command(a,
            \\{"feedback":{"id":"fb-20","rating":"down","kind":"prompt","source":"advisor","target_type":"episode","node_id":42,"note":"line1\nline2","acceptance":"rejected"}}
        ),
    );
    try t.expectEqualDeep(
        rt.Command{ .feedback = .{ .source = .eval, .rating = .note, .kind = .hanu_bug, .target_type = .tool_call, .node_id = 0, .call_id = "call-7" } },
        try input.command(a,
            \\{"feedback":{"id":null,"rating":"note","kind":"hanu_bug","source":"eval","target_type":"tool_call","node_id":0,"call_id":"call-7","note":null,"acceptance":null}}
        ),
    );

    // Note length bound counts decoded bytes (1024 accepted with escape, 1025 rejected).
    const prefix = "{\"feedback\":{\"rating\":\"note\",\"note\":\"";
    const suffix = "\"}}";
    const note_buf = try a.alloc(u8, prefix.len + uf.max_note_bytes + suffix.len + 2);
    @memcpy(note_buf[0..prefix.len], prefix);
    @memset(note_buf[prefix.len .. prefix.len + uf.max_note_bytes - 1], 'a');
    @memcpy(note_buf[prefix.len + uf.max_note_bytes - 1 ..][0..2], "\\n");
    @memcpy(note_buf[note_buf.len - suffix.len - 1 ..][0..suffix.len], suffix);
    const max_note_cmd = try input.command(a, note_buf[0 .. note_buf.len - 1]);
    try t.expectEqual(uf.max_note_bytes, max_note_cmd.feedback.note.?.len);
    try t.expectEqual('\n', max_note_cmd.feedback.note.?[uf.max_note_bytes - 1]);
    note_buf[note_buf.len - suffix.len - 1] = 'a';
    @memcpy(note_buf[note_buf.len - suffix.len ..], suffix);
    try t.expectError(error.NoteTooLarge, input.command(a, note_buf));

    // Strict rejection matrix covering every distinct error path, jsonU64 edges, call_id NUL/empty and task-only acceptance.
    for ([_]struct { line: []const u8, err: anyerror }{
        .{ .line = "{\"feedback\":[]}", .err = error.ExpectedObject },
        .{ .line = "{\"feedback\":{}}", .err = error.MissingRating },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"unknown\":1}}", .err = error.UnknownFeedbackField },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"rating\":\"down\"}}", .err = error.DuplicateFeedbackField },
        .{ .line = "{\"feedback\":{\"rating\":\"up\"},\"user\":\"hi\"}", .err = error.ExpectedOneKey },
        .{ .line = "{\"feedback\":{\"id\":\"..\",\"rating\":\"up\"}}", .err = error.InvalidFeedbackId },
        .{ .line = "{\"feedback\":{\"id\":123,\"rating\":\"up\"}}", .err = error.InvalidFeedbackId },
        .{ .line = "{\"feedback\":{\"rating\":\"meh\"}}", .err = error.InvalidRating },
        .{ .line = "{\"feedback\":{\"rating\":null}}", .err = error.InvalidRating },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"kind\":\"bogus\"}}", .err = error.InvalidKind },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"source\":\"bot\"}}", .err = error.InvalidSource },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"target_type\":\"bad\"}}", .err = error.InvalidTargetType },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"acceptance\":\"yes\"}}", .err = error.InvalidAcceptance },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"node_id\":-1}}", .err = error.InvalidNodeId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"node_id\":1.5}}", .err = error.InvalidNodeId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"node_id\":1e2}}", .err = error.InvalidNodeId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"node_id\":\"42\"}}", .err = error.InvalidNodeId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"node_id\":18446744073709551616}}", .err = error.InvalidNodeId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"call_id\":\"\"}}", .err = error.InvalidCallId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"call_id\":\"a\\u0000b\"}}", .err = error.InvalidCallId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"call_id\":5}}", .err = error.InvalidCallId },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"note\":\"has\\u0000nul\"}}", .err = error.InvalidNote },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"note\":123}}", .err = error.InvalidNote },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"target_type\":\"model_turn\",\"acceptance\":\"accepted\"}}", .err = error.AcceptanceRequiresTaskTarget },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"target_type\":\"host\",\"acceptance\":\"accepted\"}}", .err = error.AcceptanceRequiresTaskTarget },
        .{ .line = "{\"feedback\":{\"rating\":\"up\",\"call_id\":\"c1\",\"acceptance\":\"accepted\"}}", .err = error.AcceptanceRequiresTaskTarget },
    }) |case| try t.expectError(case.err, input.command(a, case.line));
}

test "HeadlessHost feedback_ack emits single-line JSONL and warns only on failure in plain mode" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(t.allocator);
    defer err.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &err.writer, .tty = null, .host = "local", .json = true };
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-1", .saved = true, .binding = .bound, .deduplicated = false } });
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-1", .saved = true, .binding = .bound, .deduplicated = true } });
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-2", .saved = true, .binding = .pending, .deduplicated = false } });
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-3", .saved = false, .@"error" = "TargetNotFound" } });
    try t.expectEqualStrings(
        \\{"feedback_ack":{"id":"fb-1","saved":true,"binding":"bound","deduplicated":false}}
        \\{"feedback_ack":{"id":"fb-1","saved":true,"binding":"bound","deduplicated":true}}
        \\{"feedback_ack":{"id":"fb-2","saved":true,"binding":"pending","deduplicated":false}}
        \\{"feedback_ack":{"id":"fb-3","saved":false,"deduplicated":false,"error":"TargetNotFound"}}
        \\
    , out.written());
    try t.expectEqualStrings("", err.written());

    // Plain mode: saved is silent; failure warns on stderr with control bytes stripped.
    const plain_at = out.written().len;
    v.json = false;
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-ok", .saved = true, .binding = .bound } });
    try t.expectEqualStrings("", out.written()[plain_at..]);
    try t.expectEqualStrings("", err.written());
    try HeadlessHost.emit(&v, .{ .feedback_ack = .{ .id = "fb-bad\x1b", .saved = false, .@"error" = "DiskFull\x07" } });
    try t.expectEqualStrings("", out.written()[plain_at..]);
    try t.expectEqualStrings("[warning] feedback fb-bad: DiskFull\n", err.written());
    try t.expect(std.mem.findScalar(u8, err.written(), 27) == null);
}

test "headless JSONL invalid feedback lines never echo secrets" {
    const t = std.testing;
    var fe = try FeedbackEnv.init(t.allocator, "fb-invalid");
    defer fe.deinit(t.allocator);
    const huge_note = @as([1025]u8, @splat('Z'));
    var input_bytes: std.ArrayList(u8) = .empty;
    defer input_bytes.deinit(t.allocator);
    try input_bytes.appendSlice(t.allocator,
        \\{"feedback":{"rating":"up","SECRET_KEY":"SECRET_VAL"}}
        \\{"feedback":{"rating":"up","note":"SECRET_NUL\u0000"}}
        \\{"feedback":{"rating":"up","target_type":"tool_call","acceptance":"accepted","note":"SECRET_ACC"}}
        \\{"feedback":{"rating":"up","note":"
    );
    try input_bytes.appendSlice(t.allocator, &huge_note);
    try input_bytes.appendSlice(t.allocator, "\"}}\n");
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(t.allocator);
    defer err.deinit();
    try t.expectEqual(@as(u8, 0), try fe.runJson("fb-invalid", input_bytes.items, &out.writer, &err.writer));
    const text = out.written();
    for ([_][]const u8{ "SECRET_", "\"result\":", "\"feedback_ack\":", "\"connecting\":" }) |absent| try t.expect(std.mem.find(u8, text, absent) == null);
    for ([_][]const u8{
        "\"diagnostic\":\"InvalidInput at line 1: unknown feedback field\"",
        "\"diagnostic\":\"InvalidInput at line 2: invalid feedback note\"",
        "\"diagnostic\":\"InvalidInput at line 3: acceptance requires task target\"",
        "\"diagnostic\":\"InvalidInput at line 4: feedback note too long\"",
    }) |diag| try t.expect(std.mem.find(u8, text, diag) != null);
    try t.expectEqualStrings("", err.written());
}

test "headless JSONL idle feedback emits acks without starting a turn, auto-generates IDs and warns on shutdown failure" {
    const t = std.testing;
    var fe = try FeedbackEnv.init(t.allocator, "fb-idle");
    defer fe.deinit(t.allocator);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(t.allocator);
    defer err.deinit();
    const lines =
        \\{"feedback":{"id":"fb-idle-1","rating":"up","kind":"project","note":"clean","acceptance":"accepted"}}
        \\{"feedback":{"id":"fb-idle-1","rating":"down","kind":"project","note":"conflict"}}
        \\{"feedback":{"rating":"note","kind":"hanu_bug","target_type":"host","note":"global note"}}
        \\
    ;
    try t.expectEqual(@as(u8, 0), try fe.runJson("fb-idle", lines, &out.writer, &err.writer));
    const text = out.written();
    try t.expect(std.mem.find(u8, text, "\"result\":") == null and std.mem.find(u8, text, "\"connecting\":") == null);

    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const acks = try parseFeedbackAcks(ar.allocator(), text);
    try t.expectEqual(@as(usize, 3), acks.len);
    try t.expectEqualStrings("fb-idle-1", acks[0].get("id").?.string);
    try t.expect(acks[0].get("saved").?.bool and !acks[0].get("deduplicated").?.bool and acks[0].get("error") == null);
    try t.expectEqualStrings("bound", acks[0].get("binding").?.string);
    try t.expect(!acks[1].get("saved").?.bool and acks[1].get("binding") == null);
    try t.expectEqualStrings("ConflictingSubmissionId", acks[1].get("error").?.string);
    try t.expect(std.mem.startsWith(u8, acks[2].get("id").?.string, "fb-"));
    try t.expect(acks[2].get("saved").?.bool and std.mem.eql(u8, "bound", acks[2].get("binding").?.string));
    try t.expectEqualStrings("warning: feedback shutdown: 1 failed\n", err.written());
}

test "headless JSONL live mid-turn feedback binds on commit, handles explicit node_id and binds to a cancelled turn" {
    const t = std.testing;
    const LiveHook = struct {
        ctl: *Controller,
        mode: enum { bind, cancel },
        requests: usize = 0,
        fired: bool = false,
        sent_ep: bool = false,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (h.mode == .bind) {
                if (e == .tool_started and !h.fired) {
                    h.fired = true;
                    try input.submitLine(h.ctl, "{\"feedback\":{\"id\":\"fb-live-tool\",\"rating\":\"down\",\"note\":\"slow call\"}}", 1, false);
                }
                if (e == .connecting) {
                    h.requests += 1;
                    if (h.requests == 2 and !h.sent_ep) {
                        h.sent_ep = true;
                        try input.submitLine(h.ctl, "{\"feedback\":{\"id\":\"fb-live-ep\",\"rating\":\"up\",\"target_type\":\"episode\",\"note\":\"good turn\"}}", 2, false);
                    }
                }
            } else if (e == .text and !h.fired) {
                h.fired = true;
                try input.submitLine(h.ctl, "{\"feedback\":{\"id\":\"fb-cancel\",\"rating\":\"down\",\"note\":\"aborting\"}}", 1, false);
                try input.submitLine(h.ctl, "{\"cancel\":true}", 2, false);
            }
        }
    };

    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    // 1. Live feedback freezes pending then binds on commit; subsequent explicit node_id does not advance turn_id.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-live", url);
        defer rig.deinit();
        var hook: LiveHook = .{ .ctl = &rig.ctl, .mode = .bind };
        rig.r.observer = ControllerFixture.hooked(&hook);
        rig.ctl.active = true;

        const call_item = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"live-call\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.1\\\"}\"}";
        const replies = [_]TestPeer.Reply{ TestPeer.complete(call_item), TestPeer.answered };
        var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(@as(u8, 0), try rig.ctl.turn("run live"));
        try peer.await(t.io);
        try t.expect(hook.fired and hook.sent_ep);

        const model_nid = for (rig.r.session.tree().nodes) |node| {
            if (node.kind == .model_turn) break @backingInt(node.id);
        } else return error.MissingModelTurn;
        try input.submitLine(&rig.ctl, try a.print("{{\"feedback\":{{\"id\":\"fb-explicit\",\"rating\":\"up\",\"node_id\":{d}}}}}", .{model_nid}), 3, false);
        rig.ctl.finishInput();
        try t.expectEqual(@as(u8, 0), try rig.ctl.driveJson(null));

        try t.expectEqual(@as(u64, 1), rig.ctl.turn_id);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, rig.out.written(), "\"result\":"));
        try t.expectEqualStrings("", rig.err.written());

        const acks = try parseFeedbackAcks(a, rig.out.written());
        try t.expectEqual(@as(usize, 3), acks.len);
        for ([_][]const u8{ "fb-live-tool", "fb-live-ep" }) |id| {
            const ack = findAck(acks, id).?;
            try t.expect(ack.get("saved").?.bool and !ack.get("deduplicated").?.bool and std.mem.eql(u8, "pending", ack.get("binding").?.string));
        }
        const ack_exp = findAck(acks, "fb-explicit").?;
        try t.expect(ack_exp.get("saved").?.bool and std.mem.eql(u8, "bound", ack_exp.get("binding").?.string));

        const data_dir = try rt.feedback.openDataRoot(t.io, rig.fe.data_root, false);
        defer data_dir.close(t.io);
        const q = try rt.feedback.query(t.allocator, a, t.io, data_dir, .{ .scope = .{ .stem = fb_project_key } });
        try t.expectEqual(@as(usize, 3), q.entries.len);
        for (q.entries) |entry| {
            try t.expectEqual(m.user_feedback.BindState.bound, entry.folded.binding);
            const target = entry.folded.target;
            if (std.mem.eql(u8, entry.folded.feedback.id, "fb-live-tool")) {
                try t.expect(target.type == .tool_call and target.node_id != null);
                try t.expectEqualStrings("live-call", target.call_id.?);
            } else if (std.mem.eql(u8, entry.folded.feedback.id, "fb-live-ep")) {
                try t.expect(target.type == .episode and target.start_node != null and target.end_node != null);
            } else {
                try t.expect(target.type == .model_turn and target.node_id.? == model_nid);
            }
        }
    }

    // 2. Live feedback on a cancelled turn exits 130 and binds to the interrupted answer.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-cancel", url);
        defer rig.deinit();
        var hook: LiveHook = .{ .ctl = &rig.ctl, .mode = .cancel };
        rig.r.observer = ControllerFixture.hooked(&hook);
        rig.ctl.active = true;
        rig.ctl.eof = true;

        var gate: Io.Event = .unset;
        var peer = try t.io.concurrent(struct {
            fn serve(l: *Io.net.Server, g: *Io.Event) !void {
                var fds = [_]posix.pollfd{.{ .fd = l.socket.handle, .events = posix.POLL.IN }};
                if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
                const stream = try l.accept(t.io);
                defer stream.close(t.io);
                var in: [8192]u8 = undefined;
                var buf: [1024]u8 = undefined;
                var reader = stream.reader(t.io, &in);
                var writer = stream.writer(t.io, &buf);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                _ = try req.readerExpectNone(&.{}).discardRemaining();
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n");
                try writer.interface.flush();
                g.wait(t.io) catch {};
            }
        }.serve, .{ &listener, &gate });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        try t.expectEqual(@as(u8, 130), try rig.ctl.driveJson("cancel me"));
        gate.set(t.io);
        try peer.await(t.io);

        try t.expectEqual(@as(u64, 1), rig.ctl.turn_id);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, rig.out.written(), "\"result\":"));
        try t.expect(std.mem.find(u8, rig.out.written(), "\"stop_reason\":\"cancelled\"") != null);
        try t.expectEqualStrings("", rig.err.written());

        const acks = try parseFeedbackAcks(a, rig.out.written());
        try t.expectEqual(@as(usize, 1), acks.len);
        try t.expectEqualStrings("fb-cancel", acks[0].get("id").?.string);
        try t.expect(acks[0].get("saved").?.bool and std.mem.eql(u8, "pending", acks[0].get("binding").?.string));

        const data_dir = try rt.feedback.openDataRoot(t.io, rig.fe.data_root, false);
        defer data_dir.close(t.io);
        const q = try rt.feedback.query(t.allocator, a, t.io, data_dir, .{ .scope = .{ .stem = fb_project_key } });
        try t.expect(q.entries.len == 1 and q.entries[0].folded.binding == .bound);
        const nodes = rig.r.session.tree().nodes;
        try t.expectEqual(3, nodes.len);
        try t.expectEqualStrings("cancel me", nodes[1].kind.user_message.text);
        try t.expect(nodes[2].kind.model_turn.status == .interrupted);
        try t.expectEqualStrings("working", nodes[2].kind.model_turn.assistant_text);
    }
}

test "headless EOF flush drains paused writer, reports unsaved on timeout and Pending.free leaks zero bytes" {
    const t = std.testing;
    const wait_2s: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };

    // 1. EOF flush waits for an in-flight feedback write and emits its ack before returning.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-flush", "http://fixture.invalid");
        defer rig.deinit();
        rig.pauseWriter();
        try input.submitLine(&rig.ctl, "{\"feedback\":{\"id\":\"fb-drain\",\"rating\":\"up\",\"note\":\"delayed sync\"}}", 1, false);
        rig.ctl.finishInput();
        var releaser = try t.io.concurrent(struct {
            fn release(ev_entered: *Io.Event, ev_pause: *Io.Event) void {
                ev_entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } }) catch {};
                Io.sleep(t.io, .fromMilliseconds(30), .awake) catch {};
                ev_pause.set(t.io);
            }
        }.release, .{ &rig.entered, &rig.pause });
        defer releaser.cancel(t.io);

        try t.expectEqual(@as(u8, 0), try rig.ctl.driveJson(null));
        releaser.await(t.io);
        try t.expect(std.mem.find(u8, rig.out.written(), "\"feedback_ack\":{\"id\":\"fb-drain\",\"saved\":true,\"binding\":\"bound\",\"deduplicated\":false}") != null);
        try t.expectEqualStrings("", rig.err.written());
    }

    // 2. Expired shutdown deadline reports unsaved feedback count on stderr without blocking.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-timeout", "http://fixture.invalid");
        defer rig.deinit();
        rig.pauseWriter();
        try rig.r.post(.{ .feedback = .{ .id = "fb-stuck", .rating = .down } });
        try rig.r.drainCommands();
        try rig.entered.waitTimeout(t.io, wait_2s);
        rig.ctl.finish_timeout.set(t.io);
        rig.ctl.flushFeedback();
        rig.ctl.flushFeedback(); // idempotent: must not duplicate warning
        try t.expectEqualStrings("warning: feedback shutdown: 1 unsaved\n", rig.err.written());
    }

    // 3. Signal shutdown (interrupt) flushes in-flight feedback writes before returning.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-sig", "http://fixture.invalid");
        defer rig.deinit();
        rig.pauseWriter();
        try input.submitLine(&rig.ctl, "{\"feedback\":{\"id\":\"fb-sig-1\",\"rating\":\"up\",\"note\":\"before sigint\"}}", 1, false);
        var driver = try t.io.concurrent(Controller.driveJson, .{ &rig.ctl, null });
        defer _ = driver.cancel(t.io) catch {};
        try rig.entered.waitTimeout(t.io, wait_2s);
        try rig.ctl.interrupt();
        rig.pause.set(t.io);

        try t.expectEqual(@as(u8, 0), try driver.await(t.io));
        try t.expect(std.mem.find(u8, rig.out.written(), "\"feedback_ack\":{\"id\":\"fb-sig-1\",\"saved\":true,\"binding\":\"bound\",\"deduplicated\":false}") != null);
        try t.expectEqualStrings("", rig.err.written());
    }

    // 4. Unpopped .feedback buffers in Controller.pending are freed cleanly by Controller.deinit.
    {
        var rig: FeedbackRig = undefined;
        try rig.init("fb-leak", "http://fixture.invalid");
        defer rig.deinit();
        try input.submitLine(&rig.ctl, "{\"feedback\":{\"id\":\"fb-queued\",\"rating\":\"down\",\"target_type\":\"tool_call\",\"node_id\":1,\"call_id\":\"c-owned\",\"note\":\"owned note\"}}", 1, false);
        try t.expect(rig.ctl.len == 1 and !rig.ctl.active);
    }
}

test "the line about a left-out picture appears once and is dropped when stderr is full" {
    const t = std.testing;
    const text = "The answer included a picture, which was not saved";
    const picture = "{\"type\":\"image_generation_call\",\"status\":\"generating\",\"result\":\"AAAAAAAA\"}";
    const call = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"a\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}";
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    const Case = struct { replies: []const TestPeer.Reply, code: u8 = 0, full: bool = false };
    for ([_]Case{
        .{ .replies = &.{TestPeer.complete(picture ++ "," ++ TestPeer.text)} },
        .{ .replies = &.{TestPeer.complete(picture ++ "," ++ TestPeer.text)}, .full = true },
        .{ .replies = &.{TestPeer.complete(picture)}, .code = 1 },
        .{ .replies = &.{ TestPeer.complete(call), TestPeer.complete(picture) }, .code = 5 },
    }, 0..) |case, i| for ([_]bool{ false, true }) |json| {
        errdefer std.debug.print("case {d} json={}\n", .{ i, json });
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer Io.Threaded.closeFd(pipe[0]);
        defer Io.Threaded.closeFd(pipe[1]);
        if (case.full) try fillBlockingPipe(pipe[1]);
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var sink: Io.Writer.Discarding = .init(&.{});
        // Only lines that must not block meet the pipe.
        try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &sink.writer, .heartbeat_fd = pipe[1], .version = "test", .prompt = "go", .json = json }, case.replies, case.code);
        try t.expect(std.mem.find(u8, out.written(), "AAAAAAAA") == null);
        if (json) {
            try t.expectEqual(1, std.mem.count(u8, out.written(), "{\"diagnostic\":\"" ++ text ++ "\"}\n"));
        } else try t.expectEqualStrings(if (case.code == 0) "ok\n" else "", out.written());
        if (case.full) continue;
        var fds = [_]posix.pollfd{.{ .fd = pipe[0], .events = posix.POLL.IN }};
        try t.expectEqual(@intFromBool(!json), try posix.poll(&fds, 0));
        var got: [256]u8 = undefined;
        if (!json) try t.expectEqualStrings("[warning] " ++ text ++ "\n", got[0..try posix.read(pipe[0], &got)]);
    };
}
