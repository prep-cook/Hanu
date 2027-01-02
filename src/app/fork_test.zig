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

    fn absent(p: *const Project) !void {
        try t.expectError(error.FileNotFound, p.dir.statFile(t.io, try p.a.print("{s}/copy", .{p.sessions}), .{}));
    }
};

test "probe rejects an invalid configured key before trying either transport" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    _ = p.env.swapRemove("HANU_API_KEY");
    try p.env.put("HANU_API_KEY_ENV", "PROBE_KEY");
    try p.env.put("PROBE_KEY", "invalid key");
    const r = try p.run(&.{"probe"}, 1);
    // A raw environment lookup instead reports InvalidCredential per wire on stdout.
    try t.expectEqualStrings("", r.stdout);
    try t.expect(std.mem.find(u8, r.stderr, "InvalidCredential") != null);
}

test "status reports the key source without printing the credential" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    const key = "fixture-status-key";
    try p.env.put("HANU_API_KEY", key);
    const r = try p.run(&.{"status"}, 0);
    try t.expect(std.mem.find(u8, r.stdout, "Key: env HANU_API_KEY") != null);
    try t.expect(std.mem.find(u8, r.stdout, key) == null);
    try t.expect(std.mem.find(u8, r.stderr, key) == null);
}

fn environOf(a: std.mem.Allocator, child: std.process.Child, buf: []u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(t.io, try a.print("/proc/{d}/environ", .{child.id.?}), .{});
    defer file.close(t.io);
    // procfs reports size zero, which readFileAlloc takes for an empty file.
    return buf[0..try file.readPositionalAll(t.io, buf, 0)];
}

test "on Linux another process of the same user cannot read the environment of a running Hanu" {
    // Root can hold CAP_SYS_PTRACE, which still reads it.
    if (@import("builtin").os.tag != .linux or std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try Project.init(a, tmp.dir);
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(t.io, @import("bin").hanu, a);
    var opts: std.process.SpawnOptions = .{ .argv = &.{"cat"}, .environ_map = &p.env, .cwd = .{ .dir = p.dir }, .stdin = .pipe, .stdout = .pipe };

    // Where policy already hides an unprotected process, a refusal below proves nothing.
    var plain = try std.process.spawn(t.io, opts);
    defer plain.kill(t.io);
    // spawn can return before the kernel has set the new environment. An echo proves cat runs.
    try plain.stdin.?.writeStreamingAll(t.io, "\n");
    var echo: [1]u8 = undefined;
    try t.expectEqual(1, try plain.stdout.?.readStreaming(t.io, &.{&echo}));
    var environ: [65536]u8 = undefined;
    const seen = environOf(a, plain, &environ) catch return error.SkipZigTest;
    if (std.mem.find(u8, seen, "HANU_API_KEY=fixture") == null) return error.SkipZigTest;

    opts.argv = &.{ exe, "--json-events" };
    var hanu = try std.process.spawn(t.io, opts);
    defer hanu.kill(t.io);
    var buf: [65536]u8 = undefined;
    var reader = hanu.stdout.?.readerStreaming(t.io, &buf);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    try t.expect(std.mem.startsWith(u8, line, "{\"start\":"));
    try t.expectError(error.AccessDenied, environOf(a, hanu, &environ));
}

test "a hard cost cap reports the missing model price or Kimi write rate at startup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{
        \\  "unpriced":{"api":"responses"},
        \\  "kimi":{"api":"chat_completions","profile":"kimi","price":{"input":4,"output":8}}
        \\}}
    });
    const args = .{ "--json-events", "--max-cost", "1", "--hard-limits", "--model" };
    try p.failure(&(args ++ .{"kimi"}), 2, "CostUnenforceable", "set price.cache_write for this model in models.json");
    try p.failure(&(args ++ .{"unpriced"}), 2, "CostUnenforceable", "set price for this model in models.json");
}

const CatalogCase = struct {
    project: ?Text = null,
    user: ?Text = null,
    mode: std.posix.mode_t = 0o600,
    symlink: bool = false,
    escaped_reason: ?Text = null,
};

fn expectCatalogFailure(case: CatalogCase, path: Text, reason: Text) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    if (case.user) |raw| {
        try tmp.dir.createDirPath(t.io, ".config/hanu");
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data = raw });
    }
    try tmp.dir.createDirPath(t.io, ".hanu");
    if (case.project) |raw| {
        const file = try tmp.dir.createFile(t.io, ".hanu/models.json", .{ .permissions = .fromMode(case.mode) });
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(case.mode));
        try file.writeStreamingAll(t.io, raw);
    }
    if (case.symlink) try tmp.dir.symLink(t.io, "missing", ".hanu/models.json", .{});
    const r = try p.run(&.{"--json-events"}, 1);
    const Failure = struct { start_error: struct { code: Text, message: Text } };
    const e = (try std.json.parseFromSliceLeaky(Failure, p.a, r.stdout, .{ .ignore_unknown_fields = true })).start_error;
    try t.expectEqualStrings("InvalidModelsCatalog", e.code);
    try t.expectEqualStrings(try p.a.print("hanu: invalid models catalog {s}: {s}\n", .{ path, case.escaped_reason orelse reason }), r.stderr);
    try t.expectEqualStrings(try p.a.print("invalid models catalog {s}: {s}", .{ path, reason }), e.message);
}

test "catalog errors explain syntax, schema, and entry constraints" {
    const cases: []const struct { json: Text, reason: Text } = &.{
        .{ .json = "{\n\"version\": 1,\n\"models\":\n ?}", .reason = "not valid JSON at line 4" },
        // Compare decoded keys even when the first value was an object.
        .{ .json =
        \\{"version":1,"models":{"m":{"price":{"input":1},"\u0070rice":{"output":2}}}}
        , .reason = "duplicate key \"price\"" },
        .{ .json = "{\"version\":1,\"model\":{}}", .reason = "top level must have exactly \"version\" and \"models\"" },
        .{ .json = "{\"version\":2,\"models\":{}}", .reason = "version must be 1" },
        .{ .json = "{\"version\":1,\"models\":[]}", .reason = "models must be an object" },
        .{ .json = "{\"version\":1,\"models\":{\"x y\":{}}}", .reason = "model id \"x y\" is not allowed" },
        .{ .json = "{\"version\":1,\"models\":{\"m\":{\"efforts\":[\"extreme\"]}}}", .reason = "model \"m\": effort \"extreme\" is not a valid level" },
    };
    try expectCatalogFailure(.{ .user = "{\"version\":1,\"models\":{\"m\":{\"price\":{\"input\":1}}}}" }, "~/.config/hanu/models.json", "model \"m\": price: missing output rate");
    for (cases) |case| try expectCatalogFailure(.{ .project = case.json }, ".hanu/models.json", case.reason);
}

test "catalog error escapes a quoted key once in JSON mode" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"quo\"ted":0}}}
    });
    const r = try p.run(&.{"--json-events"}, 1);
    const expected_json =
        \\{"start_error":{"schema":2,"code":"InvalidModelsCatalog","message":"invalid models catalog .hanu/models.json: model \"m\": unknown field \"quo\"ted\""}}
    ;
    try t.expectEqualStrings(expected_json ++ "\n", r.stdout);
    const plain = try p.run(&.{ "-p", "hi" }, 1);
    const expected_stderr =
        \\hanu: invalid models catalog .hanu/models.json: model "m": unknown field "quo\"ted"
    ;
    try t.expectEqualStrings(expected_stderr ++ "\n", plain.stderr);
    try t.expectEqualStrings(plain.stderr, r.stderr);
}

test "catalog error gives the maximum number of entries" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var json: std.Io.Writer.Allocating = .init(ar.allocator());
    const w = &json.writer;
    try w.writeAll("{\"version\":1,\"models\":{");
    for (0..1025) |i| try w.print("{s}\"m{d}\":{{}}", .{ if (i == 0) "" else ",", i });
    try w.writeAll("}}");
    try expectCatalogFailure(.{ .project = json.written() }, ".hanu/models.json", "models must have at most 1024 entries");
}

test "catalog error truncates a 300-byte key without splitting UTF-8" {
    // After decoding the escapes, 界 straddles the 64-byte boundary.
    const padding = @as([60]u8, @splat('x'));
    const prefix = "\\n\\\\" ++ padding;
    const key = prefix ++ "界" ++ @as([235]u8, @splat('x'));
    try expectCatalogFailure(
        .{
            .project = "{\"version\":1,\"models\":{\"m\":{\"" ++ key ++ "\":0}}}",
            .escaped_reason = "model \"m\": unknown field \"" ++ prefix ++ "…\"",
        },
        ".hanu/models.json",
        "model \"m\": unknown field \"\n\\" ++ padding ++ "…\"",
    );
}

test "catalog error names the user file that set Chat Completions without a profile" {
    try expectCatalogFailure(.{ .user =
        \\{"version":1,"models":{"kimi-k3":{"api":"chat_completions"}}}
    , .project =
        \\{"version":1,"models":{"kimi-k3":{"notes":"harmless override"}}}
    }, "~/.config/hanu/models.json", "model \"kimi-k3\": api chat_completions needs a profile");
}

test "catalog error names the project file that set a profile without Chat Completions" {
    try expectCatalogFailure(.{ .project =
        \\{"version":1,"models":{"m":{"profile":"glm"}}}
    }, ".hanu/models.json", "model \"m\": profile requires api chat_completions");
}

test "catalog error names the effort that is invalid for the merged API" {
    try expectCatalogFailure(.{ .user =
        \\{"version":1,"models":{"m":{"efforts":["medium"]}}}
    , .project =
        \\{"version":1,"models":{"m":{"api":"chat_completions","profile":"kimi"}}}
    }, "~/.config/hanu/models.json and .hanu/models.json", "model \"m\": effort \"medium\" is not valid for api chat_completions");
}

test "catalog error names the unsupported default and both files when fields conflict" {
    try expectCatalogFailure(.{ .user =
        \\{"version":1,"models":{"m":{"default_effort":"minimal"}}}
    , .project =
        \\{"version":1,"models":{"m":{"efforts":["low","max"]}}}
    }, "~/.config/hanu/models.json and .hanu/models.json", "model \"m\": default_effort \"minimal\" is not in its efforts");
}

test "catalog error explains a catalog denied by its file mode" {
    try expectCatalogFailure(.{ .project = "{\"version\":1,\"models\":{}}", .mode = 0o622 }, ".hanu/models.json", "file is writable by other users");
}

test "catalog error explains why a symlink cannot be read" {
    try expectCatalogFailure(.{ .symlink = true }, ".hanu/models.json", "file must not be a symbolic link");
}

test "fork compares against its immediate source, never updating that source" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    try p.env.put("PATH", "/changed");
    const notice = "Launch environment differs";
    try t.expectEqual(1, std.mem.count(u8, (try p.run(&fork, 0)).stdout, notice));
    const second = try p.run(&.{ "--resume", "copy", "--fork", "--json-events" }, 0);
    try t.expectEqual(0, std.mem.count(u8, second.stdout, notice));
    const source = try p.run(&.{ "--resume", "source", "--json-events" }, 0);
    try t.expectEqual(1, std.mem.count(u8, source.stdout, notice));
}

test "fork rejects an invalid live key before reserving the destination" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    try p.env.put("HANU_API_KEY", "invalid key");
    try p.failure(&fork, 1, "InvalidCredential", "session source");
    try p.absent();
    const copy = try p.a.print("{s}/copy", .{p.sessions});
    try tmp.dir.createDir(t.io, copy, .default_dir);
    try p.failure(&fork, 1, "InvalidCredential", "session source");
    try tmp.dir.deleteDir(t.io, copy);
    try p.env.put("HANU_API_KEY", "fixture");
    _ = try p.run(&fork, 0);
}

test "fork startup names the colliding destination and the unreadable source" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    _ = try p.run(&fork, 0);
    try p.failure(&fork, 1, "PathAlreadyExists", "copy");
    try tmp.dir.writeFile(t.io, .{ .sub_path = try p.a.print("{s}/source/meta.json", .{p.sessions}), .data = "{" });
    try p.failure(&fork, 1, "InvalidMeta", "source");
    _ = try p.run(&.{ "--resume", "copy", "--json-events" }, 0);
}

test "-C --fork rejects another worktree and gives the original project's handoff command" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, "other/.git");
    _ = try p.run(&.{ "--resume", "source", "-p", "/branch side", "--json-events" }, 0);
    const hint = "hanu session export source -f md";
    try p.failure(&(.{ "-C", "other" } ++ fork), 2, "CrossWorktree", hint);
    try p.failure(&.{ "-C", "other", "-c", "--fork", "--json-events" }, 2, "CrossWorktree", hint);
    // The command needs the ID, whatever --resume was given.
    try tmp.dir.writeFile(t.io, .{ .sub_path = try p.a.print("{s}/source/name", .{p.sessions}), .data = "the source" });
    try p.failure(&.{ "-C", "other", "--resume", "the source", "--fork", "--json-events" }, 2, "CrossWorktree", hint);
}

test "--resume takes an ID, then a name only one session has" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    for ([_][2]Text{
        .{ "one", "flaky test" },
        .{ "two", "twice" },
        .{ "three", "twice" },
        .{ "four", "source" }, // the ID of another session
        .{ "five", "../decoy" },
        .{ "six", "work" }, // also a valid ID
    }) |s| _ = try p.run(&.{ "--session-id", s[0], "-n", s[1], "--json-events" }, 0);
    // A session where the name would lead if it were a path.
    const decoy = try p.a.print("{s}/../decoy", .{p.sessions});
    try tmp.dir.createDir(t.io, decoy, .default_dir);
    // A name that cannot be read is not a match and stops nothing.
    try tmp.dir.createDirPath(t.io, try p.a.print("{s}/broken/name", .{p.sessions}));
    for ([_][2]Text{ .{ "flaky test", "one" }, .{ "source", "source" }, .{ "../decoy", "five" }, .{ "work", "six" }, .{ "two", "two" } }) |c| {
        const r = try p.run(&.{ "--resume", c[0], "--json-events" }, 0);
        const Start = struct { start: struct { session_id: Text, resumed: bool } };
        const s = (try std.json.parseFromSliceLeaky(Start, p.a, std.mem.sliceTo(r.stdout, '\n'), .{ .ignore_unknown_fields = true })).start;
        try t.expectEqualStrings(c[1], s.session_id);
        try t.expect(s.resumed);
    }
    try p.failure(&.{ "--resume", "twice", "--json-events" }, 1, "AmbiguousSession", "2 sessions are named 'twice'; --resume needs an ID");
    // Exact: no prefix, no other case.
    for ([_]Text{ "flaky", "Flaky test", "decoy", "../five" }) |name| {
        const r = try p.run(&.{ "--resume", name, "--json-events" }, 1);
        try t.expect(std.mem.find(u8, r.stdout, "\"code\":\"SessionNotFound\"") != null);
        try t.expect(std.mem.find(u8, r.stderr, try p.a.print("no session {s} in this project", .{name})) != null);
        try t.expect(std.mem.find(u8, r.stderr, "--resume takes an ID or a unique name") != null);
    }
    _ = try p.run(&.{ "--resume", "flaky test", "--fork", "--session-id", "copy", "--json-events" }, 0);
}

test "-c --fork skips an unpublished copy and launches with the new session key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    _ = try p.run(&.{ "--resume", "source", "-p", "/branch side", "--json-events" }, 0);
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

    // The CLI has exited and drained its one result. Export needs neither Git nor a key.
    _ = p.env.swapRemove("HANU_API_KEY");
    try p.env.put("PATH", "/no-programs");
    const result = try p.run(&.{ "session", "export", "copy", "-f", "json" }, 0);
    const Export = struct { head: u64, complete: bool, changed_files: []const struct { head: u64, state: enum { ok, unavailable, not_git } } };
    const row = try std.json.parseFromSliceLeaky(Export, p.a, result.stdout, .{ .ignore_unknown_fields = true });
    try t.expect(row.complete);
    try t.expectEqual(1, row.changed_files.len);
    try t.expectEqual(row.head, row.changed_files[0].head);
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
    try request.respond("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n", .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
    });
    const row = try std.json.parseFromSlice(struct { prompt_cache_key: Text }, t.allocator, body, .{ .ignore_unknown_fields = true });
    defer row.deinit();
    try t.expectEqualStrings("copy", row.value.prompt_cache_key);
}

test "fork reports an invalid source journal without leaving a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const path = try p.a.print("{s}/source/session.jsonl", .{p.sessions});
    const file = try tmp.dir.openFile(t.io, path, .{ .mode = .write_only });
    defer file.close(t.io);
    try file.setLength(t.io, 0);
    try p.failure(&fork, 1, "MissingSessionInit", "source");
    try p.absent();
}

test "fork startup keeps the missing credential exit code and names the source" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    _ = p.env.swapRemove("HANU_API_KEY");
    try p.failure(&fork, 77, "MissingCredential", "source");
    try p.absent();
}

test "fork usage errors report the requested SID" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    try p.failure(&(.{ "-C", "absent" } ++ fork), 1, "FileNotFound", "source");
    try p.env.put("HANU_MAX_TURNS", "invalid");
    try p.failure(&fork, 2, "InvalidRunLimit", "source");
    try p.absent();
}

test "session show and JSON export retain the fork source after resume" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    _ = try p.run(&fork, 0);
    _ = try p.run(&.{ "--resume", "copy", "--json-events" }, 0);
    const Row = struct { forked_from: ?Text };
    for ([_]Text{ "show", "export" }) |cmd| {
        for ([_]Text{ "copy", "source" }) |id| {
            const r = try p.run(&.{ "session", cmd, id, "-f", "json" }, 0);
            const row = try std.json.parseFromSliceLeaky(Row, p.a, r.stdout, .{ .ignore_unknown_fields = true });
            if (std.mem.eql(u8, id, "copy")) try t.expectEqualStrings("source", row.forked_from.?) else try t.expectEqual(null, row.forked_from);
        }
    }
}

test "continue skips empty sessions but keeps names and branches" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const cont: []const Text = &.{ "-c", "--json-events" };
    _ = try p.run(cont, 1);
    _ = try p.run(&.{ "--session-id", "named", "-n", "later", "--json-events" }, 0);
    _ = try p.run(&.{ "--session-id", "blank", "--json-events" }, 0);
    try t.expect(std.mem.find(u8, (try p.run(cont, 0)).stdout, "\"session_id\":\"named\"") != null);
    _ = try p.run(&.{ "--session-id", "branched", "--json-events", "-p", "/branch side" }, 0);
    _ = try p.run(&.{ "--resume", "branched", "--json-events", "-p", "/branch main" }, 0);
    try t.expect(std.mem.find(u8, (try p.run(cont, 0)).stdout, "\"session_id\":\"branched\"") != null);
}

test "continue reports the newest session even without a readable journal or metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    _ = try p.run(&.{ "--session-id", "saved", "-n", "keep", "--json-events" }, 0);
    for ([_]Text{ "session.jsonl", "meta.json" }, [_]Text{ "lost-log", "lost-meta" }) |file, id| {
        _ = try p.run(&.{ "--session-id", id, "--json-events" }, 0);
        try tmp.dir.deleteFile(t.io, try p.a.print("{s}/{s}/{s}", .{ p.sessions, id, file }));
    }
    const r = try p.run(&.{ "-c", "--json-events" }, 0);
    try t.expect(std.mem.find(u8, r.stdout, "\"session_id\":\"saved\"") != null);
    for ([_]Text{ "lost-log", "lost-meta" }) |id| try t.expect(std.mem.find(u8, r.stderr, try p.a.print("skipped {s}: damaged", .{id})) != null);
}

test "a session that cannot be stored names the directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "" });
    try p.env.put("XDG_DATA_HOME", try p.a.print("{s}/file", .{p.env.get("HOME").?}));
    const root = (try config.sessionRoot(p.a, t.io, tmp.dir, &p.env)).?;
    try p.failure(&.{ "--session-id", "new", "--json-events" }, 1, "NotDir", try p.a.print("cannot start a session in {s}: NotDir", .{root}));
}

test "a new session that cannot be written names the directory and leaves no session" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(t.io, @import("bin").hanu, p.a);
    // No file can grow, as on a full disk; the pipes still work.
    const script = "trap '' XFSZ; ulimit -f 0; exec \"$0\" --session-id copy \"$@\"";
    const want = try p.a.print("cannot start a session in {s}: FileTooBig", .{p.sessions});
    for ([_][]const Text{ &.{"--json-events"}, &.{ "-p", "/branch side" } }) |args| {
        const r = try std.process.run(p.a, t.io, .{
            .argv = try std.mem.concat(p.a, Text, &.{ &.{ "/bin/sh", "-c", script, exe }, args }),
            .environ_map = &p.env,
            .cwd = .{ .dir = p.dir },
        });
        errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout, r.stderr });
        try t.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
        try t.expect(std.mem.endsWith(u8, r.stderr, try p.a.print("error: {s}\n", .{want})));
        try t.expectEqual(1, std.mem.count(u8, r.stderr, "FileTooBig"));
        if (args.len == 1) try t.expect(std.mem.find(u8, r.stdout, want) != null);
        try p.absent();
    }
}

test "a damaged session names the command that prints the rest" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const path = try p.a.print("{s}/source/session.jsonl", .{p.sessions});
    const log = try tmp.dir.readFileAlloc(t.io, path, p.a, .unlimited);
    log[std.mem.findScalar(u8, log, ':').? + 1] ^= 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = log });
    const r = try p.run(&.{ "--resume", "source", "--json-events" }, 1);
    try t.expect(std.mem.find(u8, r.stderr, "; 'hanu session export source' prints what is still readable") != null);
    _ = try p.run(&.{ "session", "export", "source" }, 0);
}

test "fork recovers a session damaged after its last saved record, not before" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const path = try p.a.print("{s}/source/session.jsonl", .{p.sessions});
    const log = try tmp.dir.readFileAlloc(t.io, path, p.a, .unlimited);
    const resume_source = [_]Text{ "--resume", "source", "--json-events" };
    // A stray line, then the last record twice.
    for ([_]Text{ "stray\n", log }) |extra| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = try std.mem.concat(p.a, u8, &.{ log, extra }) });
        try p.failure(&resume_source, 1, if (extra.ptr == log.ptr) "InvalidNode" else "SyntaxError", "session source cannot be resumed: damaged");
        _ = try p.run(&fork, 0);
        _ = try p.run(&.{ "--resume", "copy", "--json-events" }, 0);
        try t.expectEqualStrings(log, try tmp.dir.readFileAlloc(t.io, try p.a.print("{s}/copy/session.jsonl", .{p.sessions}), p.a, .unlimited));
        _ = try p.run(&.{ "session", "rm", "copy" }, 0);
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = try std.mem.concat(p.a, u8, &.{ "stray\n", log }) });
    try p.failure(&fork, 1, "SyntaxError", "source");
    try p.absent();
}

test "continue and explicit resume explain permission errors" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    _ = try p.run(&.{ "--session-id", "saved", "-n", "keep", "--json-events" }, 0);
    for ([_]Text{ "session.jsonl", "meta.json" }, [_]Text{ "log", "meta" }) |file, id| {
        _ = try p.run(&.{ "--session-id", id, "--json-events" }, 0);
        const path = try p.a.print("{s}/{s}/{s}", .{ p.sessions, id, file });
        const f = try tmp.dir.openFile(t.io, path, .{});
        defer f.close(t.io);
        try f.setPermissions(t.io, .fromMode(0));
        if (tmp.dir.openFile(t.io, path, .{})) |readable| {
            readable.close(t.io);
            return error.SkipZigTest;
        } else |_| {}
        const failed = try p.run(&.{ "--resume", id, "--json-events" }, 1);
        try t.expect(std.mem.find(u8, failed.stderr, "permission denied") != null);
        const r = try p.run(&.{ "-c", "--json-events" }, 0);
        try t.expect(std.mem.find(u8, r.stderr, try p.a.print("skipped {s}: permission denied", .{id})) != null);
    }
}

test "project cannot enable storage or disable a hard cost limit with a zero price" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"a":{"price":{"input":0,"output":0}},"b":{"price":{"input":0,"output":0}}}}
    });
    const r = try p.run(&.{ "--json-events", "--max-cost", "1", "--hard-limits", "--model", "a" }, 2);
    try t.expectEqual(1, std.mem.count(u8, r.stderr, "ignoring project prices"));
    try t.expect(std.mem.find(u8, r.stdout, "CostUnenforceable") != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"store\":true}" });
    const key = try p.run(&.{ "--json-events", "--no-store" }, 1);
    // Parsing all of stdout also rejects a second record.
    const only = (try std.json.parseFromSliceLeaky(struct { start_error: struct { schema: u8, code: Text, message: Text } }, p.a, key.stdout, .{})).start_error;
    try t.expectEqualStrings("InvalidConfig", only.code);
    try t.expectEqualStrings(".hanu/config.json does not work: store is a user-only key; correct it", only.message);
    try t.expectEqualStrings(try p.a.print("hanu: {s}\n", .{only.message}), key.stderr);
}

test "missing credential identifies the provider, variable and gateway setup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    _ = p.env.swapRemove("HANU_API_KEY");
    const first = try p.run(&.{ "-p", "hello" }, 77);
    for ([_]Text{ "Responses", "HANU_API_KEY", "run hanu setup" }) |part| try t.expect(std.mem.find(u8, first.stderr, part) != null);
    try p.env.put("HANU_API_KEY_ENV", "TEST_KEY");
    try p.failure(&fork, 77, "MissingCredential", "export TEST_KEY");

    // A worker never receives the main key, so exporting its variable cannot help.
    try p.env.put("HANU_AGENT_RUN", "run");
    const worker = try p.run(&.{ "-p", "hello" }, 77);
    try t.expectEqualStrings("SKIP: Responses: no gateway request sent; set worker_api_key_env to the variable that holds the worker key and restart Hanu\n", worker.stderr);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"model":"gw/m","providers":{"gw":{"base_url":"http://127.0.0.1:9/v1","api_key_env":"GW_KEY"}}}
    });
    const named = try p.run(&.{ "-p", "hello" }, 77);
    try t.expect(std.mem.endsWith(u8, named.stderr, "GW_KEY is unset or empty; worker keys are for the flat gateway only\n"));
}

test "model show names the model the gateway answered 404 for; JSON reports ModelNotFound" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var p = try Project.init(ar.allocator(), tmp.dir);
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    try p.env.put("HANU_BASE_URL", try p.a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()}));
    const absent = "error: the gateway answered 404 for model 'nope'; check the name and base_url\n";
    for ([_]std.http.Status{ .not_found, .not_found, .internal_server_error }, [_]Text{ "json", "table", "table" }, [_]Text{ "", absent, "error: CatalogUnavailable\n" }) |status, format, want| {
        var peer = try t.io.concurrent(refuseModel, .{ &listener, status });
        defer _ = peer.cancel(t.io) catch {};
        const r = try p.run(&.{ "model", "show", "nope", "--refresh", "-f", format }, 1);
        try peer.await(t.io);
        try t.expect(std.mem.endsWith(u8, r.stderr, want));
        if (want.len == 0) try t.expect(std.mem.find(u8, r.stdout, "\"error\":\"ModelNotFound\"") != null);
    }
}

fn refuseModel(listener: *std.Io.net.Server, status: std.http.Status) !void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [4096]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try t.expectEqualStrings("/v1/models/nope", request.head.target);
    try request.respond("{}", .{ .status = status, .keep_alive = false });
}

test "mcp ls reports how a server ended before the handshake, never what it printed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"mcp_servers":{"db":{"transport":"stdio","command":"/bin/sh","args":["-c","echo private >&2; exit 7"]}}}
    });
    const r = try p.run(&.{ "mcp", "ls" }, 1);
    // The write of the first request can also fail, so the error name varies.
    try t.expect(std.mem.startsWith(u8, r.stderr, "error: db: server/discover: "));
    try t.expect(std.mem.endsWith(u8, r.stderr, "; the server exited with code 7\n"));
    try t.expect(std.mem.find(u8, r.stderr, "private") == null);
}

test "a refused headless command says what is wrong" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    const branch = "InvalidCommand: usage: /branch NAME [ID]; NAME is 1 to 96 ASCII letters, digits or - . _ /";
    for ([_][2]Text{
        .{ "/bg cancel", "InvalidCommand: invalid arguments for '/bg'" },
        .{ "/rewind x", "InvalidCommand: invalid arguments for '/rewind'" },
        .{ "/branch", branch },
        .{ "/branch a x", branch },
    }) |case| {
        const r = try p.run(&.{ "-p", case[0] }, 2);
        try t.expectEqualStrings(try p.a.print("error: {s}\n", .{case[1]}), r.stderr);
        try p.failure(&.{ "-p", case[0], "--json-events" }, 2, "InvalidCommand", case[1]);
    }
    const plain = try p.run(&.{ "--resume", "source", "-p", "/rewind 999" }, 1);
    try t.expect(std.mem.endsWith(u8, plain.stderr, "warning: NotCommittedBoundary: no committed point has this ID\n"));
    try t.expectEqual(1, std.mem.count(u8, plain.stderr, "NotCommittedBoundary"));
    const json = try p.run(&.{ "--resume", "source", "-p", "/rewind 999", "--json-events" }, 1);
    try t.expect(std.mem.find(u8, json.stdout, "{\"diagnostic\":\"NotCommittedBoundary\"}\n") != null);

    const revision = "error: no such prompt revision for this model, role and scope\n";
    for ([_][]const Text{
        &.{ "model", "prompt", "diff", "m", "0", "9" },
        &.{ "model", "prompt", "revert", "m", "9" },
        &.{ "model", "memory", "obsolete", "m", "--id", "nosuch" },
    }, [_]Text{ revision, revision, "error: no memory entry 'nosuch' for this model\n" }) |argv, want|
        try t.expectEqualStrings(want, (try p.run(argv, 1)).stderr);
}

test "a refused effort lists the levels the model accepts" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const p = try Project.init(ar.allocator(), tmp.dir);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"claude-haiku-5-5":{"api":"messages"},"listed":{"efforts":["low","high"]}}}
    });
    const claude = "UnsupportedEffort: claude-haiku-5-5 accepts low, medium, high, xhigh, max";
    for ([_][3]Text{ .{ "claude-haiku-5-5", "minimal", claude }, .{ "listed", "max", "UnsupportedEffort: listed accepts low, high" } }) |case| {
        const argv = [_]Text{ "-p", "x", "--model", case[0], "--effort", case[1] };
        try t.expectEqualStrings(try p.a.print("hanu: {s}\n", .{case[2]}), (try p.run(&argv, 1)).stderr);
        const r = try p.run(&(argv ++ .{"--json-events"}), 1);
        try t.expect(std.mem.find(u8, r.stdout, try p.a.print("\"code\":\"UnsupportedEffort\",\"message\":\"{s}\"", .{case[2]})) != null);
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"model\":\"claude-haiku-5-5\",\"reasoning_effort\":\"none\"}" });
    const r = try p.run(&.{"status"}, 1);
    try t.expect(std.mem.endsWith(u8, r.stderr, "/.config/hanu/config.json does not work: " ++ claude ++ "; correct it or run hanu setup\n"));
}

test "a refused setting is named with what it accepts, never its value" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p = try Project.init(a, tmp.dir);
    const url = "an http or https URL without credentials, query or fragment";
    const efforts = "one of none, minimal, low, medium, high, xhigh, max, ultra";
    // Parsed values, then values refused after parsing.
    for ([_][3]Text{
        .{ "HANU_STORE", "private", "true or false" },
        .{ "HANU_TRANSPORT", "private", "one of auto, ws, sse" },
        .{ "HANU_LANGUAGE", "private", "one of en, zh-TW, zh-CN" },
        .{ "HANU_RETRY_MAX", "private", "a whole number from 1 to 64" },
        .{ "HANU_CONTEXT_BUDGET", "private", "0, a number of tokens or a ratio, as in 0.8" },
        .{ "HANU_EXTRA_HEADERS", "{\"Authorization\":\"private\"}", "a JSON object of text headers that Hanu does not set itself" },
        .{ "HANU_RETRY_MAX", "65", "a whole number from 1 to 64" },
        .{ "HANU_WS_IDLE_TTL_S", "0", "a whole number of seconds from 1 to 4294967295" },
        .{ "HANU_REASONING_EFFORT", "private", efforts },
        .{ "HANU_BASE_URL", "private", url },
        .{ "HANU_AA_API_KEY_ENV", "private-", "the name of an environment variable" },
    }) |case| {
        try p.env.put(case[0], case[1]);
        const r = try p.run(&.{"status"}, 1);
        try t.expectEqualStrings(try a.print("hanu: {s} must be {s}\n", .{ case[0], case[2] }), r.stderr);
        _ = p.env.swapRemove(case[0]);
    }
    try p.env.put("HANU_RSI_MODE", "private");
    try t.expectEqualStrings("hanu: HANU_RSI_MODE must be one of off, manual\n", (try p.run(&.{ "feedback", "list" }, 1)).stderr);
    _ = p.env.swapRemove("HANU_RSI_MODE");
    for ([_][3]Text{ .{ "--effort", "private", efforts }, .{ "--base-url", "private", url }, .{ "--retry-max", "0", "a whole number from 1 to 64" }, .{ "--extra-headers", "[]", "a JSON object of text headers that Hanu does not set itself" } }) |case| {
        const r = try p.run(&.{ "-p", "x", case[0], case[1], "--json-events" }, 1);
        const want = try a.print("{s} must be {s}", .{ case[0], case[2] });
        try t.expectEqualStrings(try a.print("hanu: {s}\n", .{want}), r.stderr);
        try t.expect(std.mem.find(u8, r.stdout, want) != null);
    }
    for ([_][3]Text{
        .{ "tui", "private", "one of default, fullscreen" },
        .{ "theme", "Private", "a name of up to 32 lowercase letters, digits, - or _, starting with a letter" },
        .{ "retry.max_attempts", "256", "a whole number from 1 to 64" },
        .{ "retry.max_attempts", "0", "a whole number from 1 to 64" },
        .{ "background.archive_max", "0", "a size above 0, as in 65536 or 64 KiB" },
        .{ "base_url", "private", url },
        .{ "retry.max_delay_ms", "300001", "a whole number up to 300000" },
        .{ "retry.backoff_factor", "nan", "a number of at least 1" },
        .{ "retry.backoff_factor", "inf", "a number of at least 1" },
        .{ "retry.backoff_factor", "0.5", "a number of at least 1" },
        .{ "background.auto_limit", "4294967296", "a whole number up to 4294967295" },
        .{ "reasoning_effort", "private", efforts },
        .{ "transport", "1", "one of auto, ws, sse" },
        .{ "extra_headers", "{\"Authorization\":\"private\"}", "a JSON object of text headers that Hanu does not set itself" },
        .{ "providers", "{\"private\":{}}", "a JSON object in the documented form" },
        .{ "skills_dirs", "private", "a JSON array of paths" },
        .{ "skills_dirs", "[1]", "a JSON array of paths" },
        .{ "mcp_servers", "private", "a JSON object in the documented form" },
    }) |case| {
        const r = try p.run(&.{ "config", "set", case[0], case[1] }, 1);
        try t.expectEqualStrings(try a.print("hanu: {s} must be {s}\n", .{ case[0], case[2] }), r.stderr);
    }

    // Another bad key is blamed on its file, not on the key being set.
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"retry\":{\"max_attempts\":0}}" });
    const set_tui = [_]Text{ "config", "set", "tui", "default" };
    for ([_][]const Text{ &set_tui, &.{"status"} }) |argv|
        try t.expect(std.mem.endsWith(u8, (try p.run(argv, 1)).stderr, "/.config/hanu/config.json does not work: retry.max_attempts must be a whole number from 1 to 64; correct it or run hanu setup\n"));
    // Each command decodes the keys it uses. `config set` decodes re-encoded bytes, so it gives no line.
    for ([_][4]Text{
        .{ "{\n  \"store\": true,\n  \"private\": 1\n}", "unknown key at line 3", "unknown key", "" },
        .{ "{\n  \"retry\": {\n    \"max_attempts\": \"private\"\n  }\n}", "invalid value at line 3", "invalid value", "" },
        .{ "{\n  \"store\": 7,\n  \"tui\": \"default\"\n}", "invalid value at line 2", "invalid value", "" },
        .{ "{\n  \"model\": 7\n}", "invalid value at line 2", "invalid value", "model: invalid value" },
        .{ "{\n  \"extra_headers\": {\"Authorization\": \"private\"}\n}", "extra_headers must be a JSON object of text headers that Hanu does not set itself", "extra_headers must be a JSON object of text headers that Hanu does not set itself", "extra_headers must be a JSON object of text headers that Hanu does not set itself" },
        .{ "{\"reasoning_effort\": \"private\"}", "reasoning_effort must be " ++ efforts, "reasoning_effort must be " ++ efforts, "" },
        .{ "{\n  \"tui\": \"private\"\n}", "invalid value at line 2", "", "" },
        .{ "{\n  \"store\": true,\n  \"store\": true\n}", "duplicate key at line 3", "duplicate key at line 3", "duplicate key at line 3" },
        .{ "\n[\"private\",\n1]", "invalid value at line 2", "invalid value at line 2", "invalid value at line 2" },
        .{ "{\n  \"mcp_servers\": {\"private\": {}}\n}", "mcp_servers must be a JSON object in the documented form", "mcp_servers must be a JSON object in the documented form", "" },
    }) |case| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = case[0] });
        for ([_][]const Text{ &.{"status"}, &set_tui, &.{ "model", "list" } }, case[1..]) |argv, want| if (want.len != 0) {
            const r = try p.run(argv, 1);
            try t.expect(std.mem.endsWith(u8, r.stderr, try a.print("/.config/hanu/config.json does not work: {s}; correct it or run hanu setup\n", .{want})));
            try t.expect(std.mem.find(u8, r.stderr, "private") == null);
        };
    }
    const event = try p.run(&.{ "-p", "x", "--json-events" }, 1);
    for ([_]Text{ "\"code\":\"InvalidConfig\"", "config.json does not work: mcp_servers must be" }) |part| try t.expect(std.mem.find(u8, event.stdout, part) != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"retry\":false}" });
    try t.expect(std.mem.endsWith(u8, (try p.run(&.{ "config", "set", "retry.max_attempts", "2" }, 1)).stderr, "/.config/hanu/config.json does not work: retry: invalid value; correct it or run hanu setup\n"));
    for ([_]Text{ "{\n  \"store\": true,\n  \"tui\" private\n}", "{\n  \"store\": true,\n  \"context_budget\": 1.}" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = bad });
        for ([_][]const Text{ &.{ "config", "set", "store", "true" }, &.{"status"} }) |argv|
            try t.expect(std.mem.endsWith(u8, (try p.run(argv, 1)).stderr, "/.config/hanu/config.json does not work: not valid JSON at line 3; correct it or run hanu setup\n"));
    }
    try tmp.dir.deleteFile(t.io, ".config/hanu/config.json");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\n,}" });
    for ([_][]const Text{ &.{ "config", "set", "--project", "model", "m" }, &.{ "mcp", "ls" } }) |argv|
        try t.expectEqualStrings("hanu: .hanu/config.json does not work: not valid JSON at line 2; correct it\n", (try p.run(argv, 1)).stderr);
    for ([_][2]Text{
        .{ "{\"retry\":{\"max_attempts\":0}}", "retry.max_attempts must be a whole number from 1 to 64" },
        .{ "{\"api_key_env\":\"PRIVATE\"}", "api_key_env is a user-only key" },
    }) |case| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = case[0] });
        try t.expectEqualStrings(try a.print("hanu: .hanu/config.json does not work: {s}; correct it\n", .{case[1]}), (try p.run(&.{"status"}, 1)).stderr);
    }
}
