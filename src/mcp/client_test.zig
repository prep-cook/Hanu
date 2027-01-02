const std = @import("std");
const t = std.testing;
const posix = std.posix;
const mcp = @import("root.zig");
const Text = []const u8;
const Revision = mcp.Revision;
const modern: Revision = .@"2026-07-28";
const march: Revision = .@"2025-03-26";
const june: Revision = .@"2025-06-18";
const november: Revision = .@"2025-11-25";
const args = " {\n\"n\":123456789012345678901,\"s\":\"\\n\"} ";

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    cmd: mcp.Command,
    descriptors: usize = 0,

    fn init() Fixture {
        return .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator), .cmd = .start(t.io) };
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn options(f: *Fixture, script: Text, case: Text, revision: Revision) !mcp.Options {
        f.descriptors = try fdCount();
        const a = f.arena.allocator();
        const dir = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        const path = try std.Io.Dir.cwd().realPathFileAlloc(t.io, script, a);
        const base = try a.create(std.process.Environ.Map);
        base.* = .init(a);
        try base.put("PATH", "/bin:/user/bin");
        try base.put("HOME", "/user");
        try base.put("HANU_API_KEY", "secret");
        try base.put("MCP_TOKEN", "secret");
        const argv = try a.dupe(Text, &.{ "/usr/bin/python3", "-BS", path, case, @tagName(revision), try a.print("{s}/trace", .{dir}), "a b; $(false) *" });
        return .{ .argv = argv, .environ = base, .env = &.{.{ .name = "TOKEN", .value = "a b=$" }}, .version = "1.2.3" };
    }

    fn fault(f: *Fixture, case: Text) !mcp.Options {
        return f.options("tests/mcp/faults.py", case, modern);
    }

    fn trace(f: *Fixture) !Text {
        return f.tmp.dir.readFileAlloc(t.io, "trace", f.arena.allocator(), .limited(256));
    }

    fn reaped(f: *Fixture, markers: Text) !void {
        try t.expectEqual(f.descriptors, try fdCount());
        const log = try f.trace();
        const end = std.mem.findScalar(u8, log, '\n') orelse return error.MissingPid;
        const pid = try std.fmt.parseInt(posix.pid_t, log[0..end], 10);
        try t.expectError(error.ProcessNotFound, posix.kill(pid, @fromBackingInt(0)));
        try t.expectEqualStrings(markers, log[end + 1 ..]);
    }
};

test "list: four revisions, opaque cursors, stale and unknown ids, ping and batches" {
    for ([_]Revision{ modern, march, june, november }) |rev| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.options("tests/mcp/tools.py", "list", rev);
        const result = try f.cmd.list(f.arena.allocator(), opts);
        try t.expectEqual(rev, result.revision);
        try t.expectEqual(0, result.skipped);
        try t.expectEqual(2, result.tools.len);
        try t.expectEqualStrings("a.B-_0", result.tools[0].name);
        try t.expectEqualStrings("A.B-_0", result.tools[1].name);
        try t.expectEqualStrings("你好", result.tools[1].description.?);
        try t.expect(result.tools[0].input_schema.object.contains("properties"));
        try f.reaped("");
    }
}

test "list: initialize already queued when the modern peer answers discovery" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.options("tests/mcp/tools.py", "queued-init", modern);
    const result = try f.cmd.list(f.arena.allocator(), opts);
    try t.expectEqual(modern, result.revision);
    try t.expectEqual(2, result.tools.len);
    try f.reaped("");
}

test "list: peer closes stdin before delivering discovery" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("probe-closed");
    try t.expectError(error.BrokenPipe, f.cmd.list(f.arena.allocator(), opts));
    try t.expectEqualStrings("tools/list", f.cmd.diagnostic.method);
    try f.reaped("");
}

test "list: skip unsupported names across pages but reject them on call" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("name");
    const a = f.arena.allocator();
    const result = try f.cmd.list(a, opts);
    try t.expectEqual(2, result.tools.len);
    try t.expectEqual(2, result.skipped);
    try t.expectEqualStrings("abc", result.tools[0].name);
    try t.expectEqualStrings("xyz", result.tools[1].name);
    try t.expectError(error.InvalidToolName, f.cmd.call(a, opts, "bad name", "{}"));
    try f.reaped("");
}

test "probe: read buffered lines at cutoff and retain an incomplete frame" {
    const env = std.process.Environ.Map.init(t.allocator);
    var cmd = mcp.Command.start(t.io);
    var conn = try @import("stdio.zig").Connection.open(&cmd, .{
        .argv = &.{"/bin/cat"},
        .environ = &env,
        .version = "1.2.3",
    }, 30_000);
    defer _ = conn.close();
    const data = "first\nsecond\npartial";
    @memcpy(conn.buffers.rx[0..data.len], data);
    conn.end = data.len;
    const cutoff = conn.now();
    try t.expectEqualStrings("first", try conn.readLine(cutoff) orelse return error.MissingLine);
    try t.expectEqualStrings("second", try conn.readLine(cutoff) orelse return error.MissingLine);
    try t.expect(try conn.readLine(cutoff) == null);
    try t.expectEqualStrings("partial", conn.buffers.rx[conn.start..conn.end]);
}

test "probe: discover at five seconds still wins; initialize can win first too" {
    for ([_]Revision{ modern, november, modern }, [_]Text{ "late-modern", "late-legacy", "init-error" }) |rev, case| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.options("tests/mcp/tools.py", case, rev);
        const result = try f.cmd.list(f.arena.allocator(), opts);
        try t.expectEqual(rev, result.revision);
        try t.expectEqual(0, result.tools.len);
        try f.reaped("");
    }
}

test "call: preserve typed content, structured values and distinguish isError from RPC errors" {
    for ([_]Revision{ modern, march, june, november, modern }, 0..) |rev, n| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.options("tests/mcp/tools.py", if (n == 4) "null" else "call", rev);
        const result = try f.cmd.call(f.arena.allocator(), opts, "-test", args);
        try t.expectEqual(rev, result.revision);
        try t.expectEqual(rev != march, result.is_error);
        try t.expect(!f.cmd.diagnostic.effects_unknown);
        try f.reaped("");
        if (n == 4) {
            try t.expect(result.structured_content.? == .null);
            try t.expectEqual(0, result.content.len);
            continue;
        }
        const blocks = result.content;
        try t.expectEqualStrings("line 1\nline 2", blocks[0].object.get("text").?.string);
        try t.expectEqualStrings("AA==", blocks[1].object.get("data").?.string);
        try t.expectEqualStrings("audio/wav", blocks[2].object.get("mimeType").?.string);
        try t.expectEqualStrings("a", blocks[3].object.get("resource").?.object.get("text").?.string);
        try t.expectEqualStrings("AQID", blocks[4].object.get("resource").?.object.get("blob").?.string);
        if (rev == march) {
            try t.expect(result.structured_content == null);
        } else {
            try t.expectEqualStrings("resource_link", blocks[5].object.get("type").?.string);
            const v = result.structured_content.?;
            try t.expect(if (rev == modern) v == .array else v == .object);
        }
    }
}

test "call: stderr bursts before discovery and mid-reply cannot block stdout" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("stderr");
    f.cmd.started_ms -= 58_000;
    const result = try f.cmd.call(f.arena.allocator(), opts, "echo", "{}");
    try t.expectEqualStrings("ok", result.content[0].object.get("text").?.string);
    try f.reaped("");
}

test "call: endless stderr neither delays the reply nor the exit" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("stderr-flood");
    f.cmd.started_ms -= 50_000;
    const result = try f.cmd.call(f.arena.allocator(), opts, "echo", "{}");
    try t.expectEqualStrings("ok", result.content[0].object.get("text").?.string);
    try t.expectEqualStrings("", f.cmd.diagnostic.stderr);
    try f.reaped("eof\n");
}

test "a failed handshake keeps only the end of stderr" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("probe-noisy");
    try t.expectError(error.EndOfStream, f.cmd.list(f.arena.allocator(), opts));
    const tail = f.cmd.diagnostic.stderr;
    try t.expect(tail.len >= mcp.stderr_tail and tail.len <= 2 * mcp.stderr_tail);
    try t.expectStringEndsWith(tail, "x\nlast words\n");
    try t.expect(f.cmd.diagnostic.stderr_cut);
    try f.reaped("");
}

test "call: reject incompatible results, invalid media and input requests" {
    for ([_]Text{ "link", "object", "scalar", "input_required", "unknown", "missing", "bad64", "bad-block", "bad-flag" }, [_]Revision{ march, march, june, modern, modern, modern, modern, modern, modern }) |case, rev| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.options("tests/mcp/tools.py", case, rev);
        try t.expectError(error.ProtocolError, f.cmd.call(f.arena.allocator(), opts, "-test", args));
        try f.reaped("");
    }
}

test "call: validate before spawn" {
    var f = Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var opts = try f.fault("rpc");
    for ([_]Text{ "[]", "null", "{} {}", "{", "{\"x\":\"\xff\"}", "{\"x\":1,\"x\":2}" }) |bad| {
        try t.expectError(error.InvalidArguments, f.cmd.call(a, opts, "echo", bad));
    }
    const large = try a.alloc(u8, 65537);
    @memset(large, ' ');
    @memcpy(large[0..2], "{}");
    try t.expectError(error.InvalidArguments, f.cmd.call(a, opts, "echo", large));
    for ([_]Text{ "", "x y", &@as([129]u8, @splat('a')), "x/y", "中文" }) |name| {
        try t.expectError(error.InvalidToolName, f.cmd.call(a, opts, name, "{}"));
    }
    for ([_]Text{ "PATH", "HOME", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES", "HANU_KEY", "1TOKEN", "A=B" }) |name| {
        opts.env = &.{.{ .name = name, .value = "a b=$" }};
        try t.expectError(error.InvalidEnvironment, f.cmd.list(a, opts));
    }
    opts.argv = &.{"python3"};
    try t.expectError(error.InvalidCommand, f.cmd.list(a, opts));
    try t.expectError(error.FileNotFound, f.trace());
}

test "probe: modern errors never fall back" {
    for ([_]Text{ "probe-32020", "probe-32021", "probe-32022", "probe-new" }, [_]i64{ -32020, -32021, -32022, -32022 }, 0..) |case, code, i| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        try t.expectError(if (i == 3) error.NewerRevisionRequired else error.RpcError, f.cmd.list(f.arena.allocator(), opts));
        try t.expectEqualStrings("server/discover", f.cmd.diagnostic.method);
        try t.expectEqual(code, f.cmd.diagnostic.code.?);
        try f.reaped("");
    }
}

test "only a server that ends on its own before the handshake leaves an exit status" {
    const Term = std.process.Child.Term;
    for ([_]Text{ "probe-exit", "probe-killed", "probe-stuck", "probe-cap", "partial" }, [_]?Term{ .{ .exited = 7 }, .{ .signal = .KILL }, null, null, null }) |case, want| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        try t.expectError(if (std.mem.eql(u8, case, "probe-cap")) error.ProtocolError else error.EndOfStream, f.cmd.list(f.arena.allocator(), opts));
        try t.expectEqual(want, f.cmd.diagnostic.term);
        try f.reaped("");
    }
}

test "invalid frames and incomplete lists fail closed" {
    for ([_]Text{ "probe-version", "probe-cap", "probe-invalid-init", "missing", "both", "name-type", "server-request", "batch", "duplicate", "schema", "invalid-utf8" }) |case| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        try t.expectError(error.ProtocolError, f.cmd.list(f.arena.allocator(), opts));
        try f.reaped("");
    }
}

test "overflow: bound lines, cumulative traffic, pages and tools" {
    for ([_]Text{ "oversize", "flood", "pages", "tools", "skipped-limit" }) |case| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        try t.expectError(error.OutputLimit, f.cmd.list(f.arena.allocator(), opts));
        try f.reaped("");
    }
}

test "one call only on RPC failure or lost reply" {
    for ([_]Text{ "rpc", "dropped" }, 0..) |case, i| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        try t.expectError(if (i == 0) error.RpcError else error.EndOfStream, f.cmd.call(f.arena.allocator(), opts, "echo", "{}"));
        try t.expectEqualStrings("tools/call", f.cmd.diagnostic.method);
        try t.expectEqual(i == 1, f.cmd.diagnostic.effects_unknown);
        if (i == 0) try t.expectEqual(-32602, f.cmd.diagnostic.code.?);
        try f.reaped("called\n");
    }
}

test "timeout: silence, initialize exemption, progress and blocked stdin" {
    for ([_]Text{ "probe-silent", "probe-init", "timeout", "stalled-write", "probe-both" }, 0..) |case, i| {
        var f = Fixture.init();
        defer f.deinit();
        const opts = try f.fault(case);
        const a = f.arena.allocator();
        if (i == 3) {
            f.cmd.started_ms -= 59_400;
            const json = try a.print("{{\"x\":\"{s}\"}}", .{&@as([65000]u8, @splat('x'))});
            try t.expectError(error.Timeout, f.cmd.call(a, opts, "echo", json));
        } else {
            // Bracket the 3 s fallback on the client's clock: the silent peer must
            // see only cancellation at 2.8 s, and the other must see initialize by 4 s.
            const budget_ms: i64 = switch (i) {
                0 => 2800,
                4 => 4000,
                else => 600,
            };
            f.cmd.started_ms -= 30_000 - budget_ms;
            try t.expectError(error.Timeout, f.cmd.list(a, opts));
        }
        try f.reaped(switch (i) {
            1 => "eof\n",
            3 => "",
            else => "cancelled\n",
        });
    }
}

test "shutdown: list returns promptly when the server exits on EOF" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("eof");
    const start = std.Io.Clock.awake.now(t.io);
    _ = try f.cmd.list(f.arena.allocator(), opts);
    try t.expect(start.untilNow(t.io, .awake).toMilliseconds() < 1000); // the whole grace
    try f.reaped("eof\n");
}

test "shutdown: list kills a sleeping grandchild when the server exits on EOF" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("eof-grandchild");
    const a = f.arena.allocator();
    _ = try f.cmd.list(a, opts);
    var lines = std.mem.splitScalar(u8, try f.trace(), '\n');
    _ = lines.first();
    const pid = try std.fmt.parseInt(posix.pid_t, lines.next() orelse return error.MissingPid, 10);
    try t.expect(pid > 1);
    try f.reaped(try a.print("{d}\neof\n", .{pid}));
    // The orphan's new parent may need a moment to reap it.
    for (0..100) |_| {
        posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.GrandchildStillAlive;
}

test "shutdown: list kills and reaps a server that ignores EOF and TERM" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("ignore-eof");
    const start = std.Io.Clock.awake.now(t.io);
    _ = try f.cmd.list(f.arena.allocator(), opts);
    const elapsed = start.untilNow(t.io, .awake).toMilliseconds();
    try t.expect(elapsed >= 1450 and elapsed < 3000);
    try f.reaped("eof\nterm\n");
}

test "cancel: notify, close stdin, TERM, KILL a stubborn server and reap within grace" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("cancel");
    var cancel = std.atomic.Value(bool).init(false);
    f.cmd.cancel = &cancel;
    var future = try t.io.concurrent(mcp.Command.call, .{ &f.cmd, f.arena.allocator(), opts, "echo", "{}" });
    defer _ = future.cancel(t.io) catch {};
    var buf: [128]u8 = undefined;
    for (0..250) |_| {
        const marker = f.tmp.dir.readFile(t.io, "trace", &buf) catch "";
        if (std.mem.endsWith(u8, marker, "called\n")) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    const start = std.Io.Clock.awake.now(t.io);
    cancel.store(true, .release);
    try t.expectError(error.Canceled, future.await(t.io));
    try t.expect(start.untilNow(t.io, .awake).toMilliseconds() < 3000);
    try f.reaped("called\ncancelled\nterm\n");
}

fn fdCount() !usize {
    var dir = try std.Io.Dir.openDirAbsolute(t.io, if (posix.SIG == std.os.linux.SIG) "/proc/self/fd" else "/dev/fd", .{ .iterate = true });
    defer dir.close(t.io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(t.io)) |_| count += 1;
    return count;
}

test "no inherited or leaked descriptors on EOF and failed exec" {
    const sentinel = try posix.openat(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    defer std.Io.Threaded.closeFd(sentinel);
    var f = Fixture.init();
    defer f.deinit();
    const before = try fdCount();
    var opts = try f.fault("partial");
    try t.expectError(error.EndOfStream, f.cmd.list(f.arena.allocator(), opts));
    try f.reaped("");
    opts.argv = &.{"/no/such/mcp-server"};
    try t.expectError(error.SpawnFailed, f.cmd.list(f.arena.allocator(), opts));
    try t.expectEqual(before, try fdCount());
    const linux = std.os.linux;
    if (posix.SIG == linux.SIG) {
        var info: linux.siginfo_t = undefined;
        try t.expectEqual(.CHILD, linux.errno(linux.waitid(.ALL, 0, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null)));
    }
}

test "the command budget covers all servers, including after an overflow" {
    var f = Fixture.init();
    defer f.deinit();
    const opts = try f.fault("flood");
    const a = f.arena.allocator();
    try t.expectError(error.OutputLimit, f.cmd.list(a, opts));
    try t.expectEqual(0, f.cmd.remaining);
    try t.expectError(error.OutputLimit, f.cmd.list(a, opts));
    try f.reaped("");
}
