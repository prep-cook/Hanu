//! Exercise main's launch wiring, including -C, in an isolated working directory.
const std = @import("std");
const t = std.testing;
const config = @import("config");
const Text = []const u8;
const fork = [_]Text{ "--resume", "source", "--fork", "--session-id", "copy", "--json-events" };

const Project = struct {
    a: std.mem.Allocator,
    dir: std.Io.Dir,
    env: std.process.Environ.Map,
    sessions: Text,

    fn init(a: std.mem.Allocator, dir: std.Io.Dir) !Project {
        const cwd = try dir.realPathFileAlloc(t.io, ".", a);
        var env = std.process.Environ.Map.init(a);
        try env.put("HOME", cwd);
        try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
        try env.put("HANU_API_KEY", "fixture");
        try dir.createDir(t.io, ".git", .default_dir);
        const p: Project = .{ .a = a, .dir = dir, .env = env, .sessions = (try config.sessionRoot(a, t.io, dir, &env)).? };
        _ = try p.run(&.{ "--session-id", "source", "--json-events" }, 0);
        return p;
    }

    fn run(p: *const Project, argv: []const Text, code: u8) !std.process.RunResult {
        const exe = try std.Io.Dir.cwd().realPathFileAlloc(t.io, @import("bin").hanu, p.a);
        const r = try std.process.run(p.a, t.io, .{
            .argv = try std.mem.concat(p.a, Text, &.{ &.{exe}, argv }),
            .environ_map = &p.env,
            .cwd = .{ .dir = p.dir },
        });
        errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout, r.stderr });
        try t.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
        return r;
    }

    fn failure(p: *const Project, argv: []const Text, code: u8, cause: Text, detail: Text) !void {
        const r = try p.run(argv, code);
        errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout, r.stderr });
        const Failure = struct { start_error: struct { code: Text, message: Text } };
        const e = (try std.json.parseFromSliceLeaky(Failure, p.a, r.stdout, .{ .ignore_unknown_fields = true })).start_error;
        try t.expectEqualStrings(cause, e.code);
        try t.expect(std.mem.find(u8, e.message, detail) != null);
        try t.expect(std.mem.find(u8, r.stderr, e.message) != null);
        try t.expectEqual(1, std.mem.count(u8, r.stderr, "error:"));
    }
};

test "-C --fork rejects another worktree and gives the original project's handoff command" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, "other/.git");
    const hint = "hanu session export source -f md";
    try p.failure(&(.{ "-C", "other" } ++ fork), 2, "CrossWorktree", hint);
    try p.failure(&.{ "-C", "other", "-c", "--fork", "--json-events" }, 2, "CrossWorktree", hint);
}

test "-c --fork skips an unpublished copy and launches with the new session key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const half = try tmp.dir.createDirPathOpen(t.io, try p.a.print("{s}/aaa", .{p.sessions}), .{});
    defer half.close(t.io);
    try half.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = "" });
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try p.a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    var peer = try t.io.concurrent(expectForkKey, .{&listener});
    defer _ = peer.cancel(t.io) catch {};
    const r = try p.run(&.{ "-c", "--fork", "--session-id", "copy", "--json-events", "--base-url", url, "--transport", "sse", "-p", "hello" }, 0);
    try peer.await(t.io);
    const Start = struct { start: struct { session_id: Text, forked_from: Text } };
    const start = (try std.json.parseFromSliceLeaky(Start, p.a, std.mem.sliceTo(r.stdout, '\n'), .{ .ignore_unknown_fields = true })).start;
    try t.expectEqualStrings("source", start.forked_from);
    try t.expectEqualStrings("copy", start.session_id);
}

fn expectForkKey(listener: *std.Io.net.Server) !void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [8192]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    const body = try request.readerExpectNone(&.{}).allocRemaining(t.allocator, .limited(64 * 1024));
    defer t.allocator.free(body);
    try request.respond("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n", .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
    });
    const row = try std.json.parseFromSlice(struct { prompt_cache_key: Text }, t.allocator, body, .{ .ignore_unknown_fields = true });
    defer row.deinit();
    try t.expectEqualStrings("copy", row.value.prompt_cache_key);
}
