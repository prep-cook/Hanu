const std = @import("std");
const config = @import("config");
const provider = @import("hanu_provider");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");

const agent = @import("launch.zig");
const launch_model = @import("launch_model.zig");
const app = @import("main.zig");
const startup = @import("startup_log.zig");
const Held = startup.Held;

test "startup rejects incomplete pricing only for a hard cost cap" {
    const t = std.testing;
    const kimi: provider.transport.Api = .{ .chat_completions = .kimi };
    const cap: config.Limits = .{ .hard = true, .max_cost_microusd = 1 };
    const base: launch_model.RunPrice = .{ .input = 4, .output = 8 };
    try t.expectError(error.CostUnenforceable, launch_model.startupPrice(kimi, base, cap));
    try t.expectError(error.CostUnenforceable, launch_model.startupPrice(.responses, null, cap));
    try t.expectEqual(null, try launch_model.startupPrice(kimi, base, .{ .max_cost_microusd = 1 }));
    try t.expectEqual(null, try launch_model.startupPrice(kimi, base, .{ .hard = true }));
    try t.expectEqualDeep(base, try launch_model.startupPrice(.responses, base, cap));
    const free_writes: launch_model.RunPrice = .{ .input = 4, .output = 8, .cache_write = 0 };
    try t.expectEqualDeep(free_writes, try launch_model.startupPrice(kimi, free_writes, cap));
}

test "worker key must be present, nonempty and different from the parent" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const flat: config.schema.Settings = .{ .api_key_env = "PARENT", .worker_api_key_env = "SOURCE" };
    try t.expectError(error.InvalidConfig, config.auth.workerKey(&env, &flat, "fixture"));
    try env.put("SOURCE", "");
    try t.expectError(error.InvalidConfig, config.auth.workerKey(&env, &flat, "fixture"));
    try env.put("SOURCE", "fixture");
    try t.expectError(error.SameWorkerKey, config.auth.workerKey(&env, &flat, "fixture"));
    try env.put("SOURCE", "distinct");
    try t.expectEqualStrings("distinct", (try config.auth.workerKey(&env, &flat, "fixture")).delegated);
}

test "an inherited worker key never authorizes another generation" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const child: config.schema.Settings = .{ .api_key_env = "HANU_WORKER_KEY", .worker_api_key_env = "SOURCE" };
    try env.put("HANU_WORKER_KEY", "fixture");
    try t.expect(try config.auth.workerKey(&env, &.{}, "fixture") == .none);
    try t.expect(try config.auth.workerKey(&env, &child, "fixture") == .none);
    try env.put("SOURCE", "other");
    try t.expect(try config.auth.workerKey(&env, &child, "fixture") == .none);
}

test "missing credential is one schema-2 start error for prompt and idle JSON" {
    const t = std.testing;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    for ([_]?[]const u8{ null, "hi" }) |prompt| {
        out.clearRetainingCapacity();
        const code = try agent.skipCredential(prompt orelse "idle", true, &out.writer);
        try t.expectEqual(77, code);
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\n"));
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, text, .{});
        defer row.deinit();
        const failure = row.value.object.get("start_error").?.object;
        try t.expectEqual(2, failure.get("schema").?.integer);
        try t.expectEqualStrings("MissingCredential", failure.get("code").?.string);
        try t.expectEqualStrings(prompt orelse "idle", failure.get("message").?.string);
    }
}

test "a /resume relaunch refuses a launch directory that now maps to another project" {
    const t = std.testing;
    try t.expect(agent.sameProject("aaaa", "/data/hanu/sessions/aaaa"));
    try t.expect(!agent.sameProject("aaaa", "/data/hanu/sessions/bbbb"));
    try t.expect(!agent.sameProject("aaaa", null));
}

test "a start without the relaunch's project is never refused" {
    const t = std.testing;
    try t.expect(agent.sameProject(null, "/data/hanu/sessions/aaaa"));
    try t.expect(agent.sameProject(null, null));
}

test "parsed launch flags reach /resume relaunch argv without the old session or fork" {
    if (!@import("features").tui) return error.SkipZigTest;
    const relaunch = @import("tui").relaunch;
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: std.Io.Writer = .failing;
    var err: std.Io.Writer = .failing;
    const args: []const []const u8 = &.{ "hanu", "-C", "rel", "--retry-max-delay-ms", "500", "--no-store", "--prompt-overlay", "tmp.json", "--resume", "old", "--fork" };
    const parsed = switch (try @import("parse.zig").start(a, args, true, &out, &err)) {
        .run => |p| p,
        .exit => return error.TestUnexpectedResult,
    };
    // Match the Carry that main passes to tui.run after entering -C.
    const carry: relaunch.Carry = .{ .moved = parsed.cwd != null, .flags = parsed.carry };
    const got = try relaunch.argv(a, "/opt/hanu", "/work/rel", carry, .{ .id = "next", .project = "bbbb" });
    const want: []const []const u8 = &.{ "/opt/hanu", "-C", "/work/rel", "--retry-max-delay-ms", "500", "--no-store", "--resume", "next", "--resume-project", "bbbb" };
    try t.expectEqualDeep(want, got);
}

test "the held HTTP key warning fits a 4096-byte destination" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const prefix = "http://example.test/";
    const path: [4096 - prefix.len - "/responses".len]u8 = @splat('x');
    const urls = try provider.transport.endpoints(ar.allocator(), prefix ++ path, .responses);
    try t.expectEqual(4096, urls.http.len);

    var h: Held = .{ .on = true };
    try t.expect(h.keep(.text, .warn, .default, "HTTP sends the gateway key unencrypted to {s}", .{urls.http}));
    const line = &h.lines[0];
    try t.expect(std.mem.endsWith(u8, line.text[0..line.len], urls.http));
}

test "an interactive start keeps warnings for the TUI, bounded, and counts the rest" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Notice = struct { kind: enum { text, api_unconfirmed } = .text, level: std.log.Level, text: []const u8 };
    var h: Held = .{ .on = true };
    try t.expect(h.keep(.api_unconfirmed, .warn, .default, "API unconfirmed; assuming {s}", .{"Responses"}));
    const long: [Held.line_limit + 1]u8 = @splat('x');
    try t.expect(h.keep(.text, .err, .vaxis, "{s}", .{&long}));
    for (0..16) |i| try t.expect(h.keep(.text, .warn, .default, "line {d}", .{i}));
    const lines = try h.take(Notice, a);
    try t.expectEqual(17, lines.len);
    try t.expectEqualDeep(Notice{ .kind = .api_unconfirmed, .level = .warn, .text = "warning: API unconfirmed; assuming Responses" }, lines[0]);
    try t.expectEqual(.err, lines[1].level);
    try t.expectEqualStrings("error(vaxis): " ++ long[0 .. Held.line_limit - "error(vaxis): ".len], lines[1].text);
    try t.expectEqualStrings("warning: line 13", lines[15].text);
    try t.expectEqualDeep(Notice{ .level = .warn, .text = "warning: 2 more log lines dropped" }, lines[16]);
    // Holding goes on: a line logged after this take shows in the next.
    try t.expectEqual(0, (try h.take(Notice, a)).len);
    try t.expect(h.keep(.text, .warn, .vaxis, "late", .{}));
    try t.expectEqualStrings("warning(vaxis): late", (try h.take(Notice, a))[0].text);
}

test "an exit before the TUI starts writes the kept lines to stderr in order" {
    const t = std.testing;
    var h: Held = .{ .on = true };
    try t.expect(h.keep(.text, .warn, .default, "API unconfirmed; assuming Responses", .{}));
    try t.expect(h.keep(.text, .err, .default, "no session to continue in this directory", .{}));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    h.flush(&w);
    try t.expectEqualStrings("warning: API unconfirmed; assuming Responses\nerror: no session to continue in this directory\n", w.buffered());
    // Anything later, such as a returned error, goes straight to stderr.
    try t.expect(!h.on and !h.keep(.text, .err, .default, "late", .{}));
}

test "headless runs, other commands and a redirected stderr log straight to stderr" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { argv: []const []const u8, tty: bool, stderr_tty: bool = true, holds: bool };
    for ([_]Case{
        .{ .argv = &.{"hanu"}, .tty = true, .holds = true },
        .{ .argv = &.{"hanu"}, .tty = true, .stderr_tty = false, .holds = false },
        .{ .argv = &.{ "hanu", "-p", "x" }, .tty = true, .holds = false },
        .{ .argv = &.{ "hanu", "--json-events" }, .tty = true, .holds = false },
        .{ .argv = &.{ "hanu", "session", "list" }, .tty = true, .holds = false },
    }) |case| {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const parsed = (try @import("parse.zig").start(a, case.argv, case.tty, &w, &w)).run;
        try t.expectEqual(case.holds, agent.holdsLog(parsed, case.tty, case.stderr_tty));
    }
    var h: Held = .{};
    try t.expect(!h.keep(.text, .warn, .default, "API unconfirmed; assuming Responses", .{}));
}

test "app assembles the headless frontend and runtime" {
    _ = cli;
    _ = objects;
    _ = output;
    _ = @import("headless");
    _ = runtime;
}

test "-C with --fork refuses another worktree even when .git is a file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDirPath(t.io, "repo/.git");
    try tmp.dir.createDirPath(t.io, "repo/sub");
    try tmp.dir.createDirPath(t.io, "repo/other/deep");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/other/.git", .data = "gitdir: ../.git/worktrees/other" });
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const sub = try tmp.dir.realPathFileAlloc(t.io, "repo/sub", a);
    const other = try tmp.dir.realPathFileAlloc(t.io, "repo/other/deep", a);
    try t.expectEqual(null, try agent.foreignWorktree(t.io, sub, repo));
    try t.expectEqualStrings(repo, (try agent.foreignWorktree(t.io, sub, other)).?);
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "repo/other", a), (try agent.foreignWorktree(t.io, other, repo)).?);
}

test "status identifies the running provider and key source" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"chat_completions","profile":"glm"}}}
    });
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "m" }, .run);
    var writes = config.files.Writes.initFill(null);
    writes.set(.credentials, try config.credentials.prepare(a, t.io, cfg.home, cfg.settings.providerName(), cfg.api, cfg.urls.base, "fixture-saved", null));
    var done: config.files.Completed = .empty;
    try config.files.publish(a, t.io, tmp.dir, writes, &done, null);
    const saved = try config.auth.load(a, t.io, cfg, &env);
    const text = try app.selectionText(a, cfg, saved.source);
    try t.expectEqualStrings("Model: m\nProvider: GLM\nEffort: high\nKey: saved (GLM)", text);
    try env.put("HANU_API_KEY", "fixture-live");
    const live = try config.auth.load(a, t.io, cfg, &env);
    const next = try app.selectionText(a, cfg, live.source);
    try t.expect(std.mem.endsWith(u8, next, "Key: env HANU_API_KEY"));
}

test "fork removes the recovered copy if writing the start event fails" {
    // Calling runAgent directly would instantiate the real TUI against libvaxis's test TTY.
    if (@import("features").tui) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_API_KEY", "fixture");
    try env.put("HANU_MODEL", "m");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"responses"}}}
    });
    const init: std.process.Init = .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{} } },
        .arena = &ar,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    };
    var messages: std.Io.Writer.Allocating = .init(a);
    var source: agent.Launch = .{};
    var diagnostic: ?config.models.CatalogDiagnostic = null;
    try t.expectEqual(0, try agent.runAgent(init, tmp.dir, .{ .new_id = "source" }, false, &messages.writer, &messages.writer, &source, &diagnostic));

    // The JSON start event follows recovery but precedes the startup commit.
    var prefix: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&prefix);
    var launch: agent.Launch = .{};
    const args: cli.Args = .{ .session = "source", .fork = true, .new_id = "copy", .json = true };
    try t.expectError(error.WriteFailed, agent.runAgent(init, tmp.dir, args, false, &out, &messages.writer, &launch, &diagnostic));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "{\"start\":"));
    try t.expect(!launch.started);
    const sessions = (try config.sessionRoot(a, t.io, tmp.dir, &env)).?;
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, try a.print("{s}/copy", .{sessions}), .{}));
    _ = try tmp.dir.statFile(t.io, try a.print("{s}/source/session.jsonl", .{sessions}), .{});
}

test "NOFILE fallback preserves hard, never lowers soft and stops at the kernel ceiling" {
    const Sim = struct {
        limit: std.posix.rlimit,
        ceiling: u64,
        calls: usize = 0,

        pub fn apply(self: *@This(), limit: std.posix.rlimit) bool {
            std.debug.assert(limit.max == self.limit.max and limit.cur > self.limit.cur);
            self.calls += 1;
            if (limit.cur > self.ceiling) return false;
            self.limit = limit;
            return true;
        }
    };
    for ([_]u64{ 256, 10233, 65535 }) |ceiling| {
        var sim: Sim = .{ .limit = .{ .cur = 256, .max = 65535 }, .ceiling = ceiling };
        app.raiseSoft(sim.limit, &sim);
        try std.testing.expectEqual(ceiling, sim.limit.cur);
        try std.testing.expect(sim.calls <= 17);
        sim.limit.cur = sim.limit.max;
        sim.calls = 0;
        app.raiseSoft(sim.limit, &sim);
        try std.testing.expectEqual(0, sim.calls);
    }
}

fn serveOneTurn(listener: *std.Io.net.Server) !void {
    const t = std.testing;
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in_buf: [8192]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in_buf);
    var writer = stream.writer(t.io, &out_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    const body = try request.readerExpectNone(&.{}).allocRemaining(t.allocator, .limited(64 * 1024));
    defer t.allocator.free(body);
    try request.respond("data: {\"type\":\"response.completed\",\"response\":{\"model\":\"m-served\",\"system_fingerprint\":\"fp_launch_1\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n", .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
    });
}

test "launch wires data_root, project_key, base_url and run_purpose into Runtime.Options" {
    if (@import("features").tui) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base_url = try a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});

    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);
    try env.put("HANU_API_KEY", "fixture");
    try env.put("HANU_MODEL", "m");
    try env.put("HANU_RUN_PURPOSE", "bogus");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"responses"}}}
    });

    const init: std.process.Init = .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{} } },
        .arena = &ar,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    };

    // Invalid HANU_RUN_PURPOSE is rejected by config.runPurpose.
    try t.expectError(error.InvalidRunPurpose, config.runPurpose(&env, null));

    // HANU_RUN_PURPOSE=rsi flows through launch into ModelTurn provenance, and CLI --run-purpose eval overrides it.
    try env.put("HANU_RUN_PURPOSE", "rsi");
    for ([_]struct { sid: []const u8, cli_purpose: ?config.RunPurpose, want: config.RunPurpose }{
        .{ .sid = "prov-env", .cli_purpose = null, .want = .rsi },
        .{ .sid = "prov-cli", .cli_purpose = .eval, .want = .eval },
    }) |case| {
        var peer = try t.io.concurrent(serveOneTurn, .{&listener});
        defer _ = peer.cancel(t.io) catch {};
        var out: std.Io.Writer.Allocating = .init(a);
        var err_w: std.Io.Writer.Allocating = .init(a);
        var launch: agent.Launch = .{};
        var diag: ?config.models.CatalogDiagnostic = null;
        const args: cli.Args = .{
            .new_id = case.sid,
            .prompt = "hello",
            .print_once = true,
            .run_purpose = case.cli_purpose,
            .flags = &.{ "--base-url", base_url, "--transport", "sse" },
        };
        const code = try agent.runAgent(init, tmp.dir, args, false, &out.writer, &err_w.writer, &launch, &diag);
        try peer.await(t.io);
        try t.expectEqual(@as(u8, 0), code);

        const sessions = (try config.sessionRoot(a, t.io, tmp.dir, &env)).?;
        const sess_dir = try std.Io.Dir.openDirAbsolute(t.io, try std.Io.Dir.path.join(a, &.{ sessions, case.sid }), .{});
        defer sess_dir.close(t.io);
        const sv = try runtime.inventory.peek(a, t.io, sess_dir);
        var saw_turn = false;
        var route_key: ?[]const u8 = null;
        for (sv.lineage) |step| {
            if (step.node.kind == .model_turn) {
                const mt = step.node.kind.model_turn;
                saw_turn = true;
                try t.expectEqual(case.want, mt.run_purpose.?);
                try t.expectEqualStrings("m-served", mt.served_model.?);
                try t.expectEqualStrings("fp_launch_1", mt.system_fingerprint.?);
                try t.expectEqual(@as(usize, 64), mt.effective_prompt_hash.?.len);
                route_key = mt.route_key.?;
            }
        }
        try t.expect(saw_turn and route_key != null);

        const data_root_path = (try config.dataRoot(a, &env)).?;
        const dr = try runtime.feedback.openDataRoot(t.io, data_root_path, false);
        defer dr.close(t.io);
        const desc = (try runtime.feedback.readRoute(a, t.io, dr, route_key.?)).?;
        try t.expectEqualStrings(base_url, desc.normalized_base_url);
        try t.expectEqualStrings("responses", desc.api);
        try t.expectEqualStrings("m", desc.wire_model);
    }
}

fn serveCapturingBody(listener: *std.Io.net.Server, a: std.mem.Allocator, out_body: *?[]u8) !void {
    const t = std.testing;
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in_buf: [8192]u8 = undefined;
    var out_buf: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in_buf);
    var writer = stream.writer(t.io, &out_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    out_body.* = try request.readerExpectNone(&.{}).allocRemaining(a, .limited(256 * 1024));
    try request.respond("data: {\"type\":\"response.completed\",\"response\":{\"model\":\"m-served\",\"system_fingerprint\":\"fp_ov_1\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n", .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
    });
}

test "launch gates overlays and provenance with rsi.mode=off and validates rules before creating sessions" {
    if (@import("features").tui) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = t.tmpDir(.{ .iterate = true });
    defer outside.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const outside_real = try outside.dir.realPathFileAlloc(t.io, ".", a);
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base_url = try a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});

    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);
    try env.put("HANU_API_KEY", "fixture");
    try env.put("HANU_MODEL", "m");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"responses"}}}
    });

    const init: std.process.Init = .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{} } },
        .arena = &ar,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    };

    // Prepare invalid, incompatible, mismatched, symlink, and valid overlay fixtures.
    const valid_json =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r-keep","text":"Keep offline build constraints.","evidence_refs":["fb-19"]}]}
    ;
    const empty_json =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[]}
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "valid.json", .data = valid_json });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "empty.json", .data = empty_json });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "core_mode.json", .data = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"core_mode\":\"replace\",\"rules\":[]}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old_ver.json", .data = "{\"version\":1,\"base_prompt_version\":9,\"role\":\"agent\",\"rules\":[]}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "adv.json", .data = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}" });
    try tmp.dir.symLink(t.io, "valid.json", "leaf_link.json", .{});
    try outside.dir.writeFile(t.io, .{ .sub_path = "ext.json", .data = valid_json });
    try tmp.dir.symLink(t.io, outside_real, "escape", .{});
    const big_bytes = try a.alloc(u8, config.prompt_overlay.max_bytes + 1);
    @memset(big_bytes, ' ');
    try tmp.dir.writeFile(t.io, .{ .sub_path = "big.json", .data = big_bytes });

    // Every invalid overlay fails with exit 1, exact JSON start_error code, zero session created, zero gateway requests.
    const bad_cases = [_]struct { path: []const u8, sid: []const u8, code: []const u8, mode: []const u8 = "manual" }{
        .{ .path = "core_mode.json", .sid = "no-sess-1", .code = "InvalidOverlay" },
        .{ .path = "old_ver.json", .sid = "no-sess-2", .code = "IncompatibleOverlayVersion" },
        .{ .path = "adv.json", .sid = "no-sess-3", .code = "OverlayRoleMismatch" },
        .{ .path = "leaf_link.json", .sid = "no-sess-4", .code = "UnsafeFile" },
        .{ .path = "escape/ext.json", .sid = "no-sess-5", .code = "UnsafeFile" },
        .{ .path = "../valid.json", .sid = "no-sess-6", .code = "UnsafePath" },
        .{ .path = "big.json", .sid = "no-sess-7", .code = "OverlayTooLarge" },
        .{ .path = "missing.json", .sid = "no-sess-8", .code = "FileNotFound" },
        // Same missing file: the RSI gate must win before opening it.
        .{ .path = "missing.json", .sid = "off-rejected", .code = "RsiDisabled", .mode = "off" },
    };
    const sessions = (try config.sessionRoot(a, t.io, tmp.dir, &env)).?;
    // Capture expected startup error/warning diagnostics through startup.held so std.testing does not fail on logged errors.
    startup.held = .{ .on = true };
    defer startup.held = .{};
    for (bad_cases) |case| {
        var out: std.Io.Writer.Allocating = .init(a);
        var err_w: std.Io.Writer.Allocating = .init(a);
        var launch: agent.Launch = .{};
        var diag: ?config.models.CatalogDiagnostic = null;
        const code = try agent.runAgent(init, tmp.dir, .{
            .new_id = case.sid,
            .prompt = "hello",
            .print_once = true,
            .json = true,
            .prompt_overlay = case.path,
            .flags = &.{ "--base-url", base_url, "--transport", "sse", "--rsi-mode", case.mode },
        }, false, &out.writer, &err_w.writer, &launch, &diag);
        try t.expectEqual(@as(u8, 1), code);
        try t.expect(!launch.started);
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
        try t.expectEqualStrings(case.code, row.object.get("start_error").?.object.get("code").?.string);
        try t.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(t.io, try std.Io.Dir.path.join(a, &.{ sessions, case.sid }), .{}));
    }
    try t.expectEqual(bad_cases.len, startup.held.len);
    startup.held = .{ .on = true };

    // Create an Advisor session, then verify --resume with an Agent overlay fails with OverlayRoleMismatch.
    {
        var out: std.Io.Writer.Allocating = .init(a);
        var err_w: std.Io.Writer.Allocating = .init(a);
        var launch: agent.Launch = .{};
        var diag: ?config.models.CatalogDiagnostic = null;
        try t.expectEqual(@as(u8, 0), try agent.runAgent(init, tmp.dir, .{ .role = .advisor, .new_id = "adv-sess" }, false, &out.writer, &err_w.writer, &launch, &diag));

        out.clearRetainingCapacity();
        var bad_launch: agent.Launch = .{};
        const code = try agent.runAgent(init, tmp.dir, .{
            .session = "adv-sess",
            .prompt = "hi",
            .print_once = true,
            .json = true,
            .prompt_overlay = "valid.json",
            .flags = &.{ "--base-url", base_url, "--transport", "sse" },
        }, false, &out.writer, &err_w.writer, &bad_launch, &diag);
        try t.expectEqual(@as(u8, 1), code);
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
        try t.expectEqualStrings("OverlayRoleMismatch", row.object.get("start_error").?.object.get("code").?.string);
    }

    // Advisory oversize (> 2048 B rule text) emits one warning without failing startup.
    const adv_text = try a.alloc(u8, config.prompt_overlay.advisory_text_bytes + 1);
    @memset(adv_text, 'z');
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "advisory_big.json",
        .data = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"big\",\"text\":\"{s}\"}}]}}", .{adv_text}),
    });
    startup.held = .{ .on = true };
    {
        var req_body: ?[]u8 = null;
        var peer = try t.io.concurrent(serveCapturingBody, .{ &listener, a, &req_body });
        defer _ = peer.cancel(t.io) catch {};
        var out: std.Io.Writer.Allocating = .init(a);
        var err_w: std.Io.Writer.Allocating = .init(a);
        var launch: agent.Launch = .{};
        var diag: ?config.models.CatalogDiagnostic = null;
        const code = try agent.runAgent(init, tmp.dir, .{
            .new_id = "ov-advisory",
            .prompt = "hello",
            .print_once = true,
            .prompt_overlay = "advisory_big.json",
            .flags = &.{ "--base-url", base_url, "--transport", "sse" },
        }, false, &out.writer, &err_w.writer, &launch, &diag);
        try peer.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        var saw_advisory_warn = false;
        for (startup.held.lines[0..startup.held.len]) |*line| {
            if (line.level == .warn and std.mem.indexOf(u8, line.text[0..line.len], "advisory target <= 2048 bytes") != null) saw_advisory_warn = true;
        }
        try t.expect(saw_advisory_warn);
    }
    startup.held = .{};

    // A real off-mode turn omits both hashes even with an explicit run purpose.
    var base_prompt_hash: []const u8 = "";
    var empty_prompt_hash: []const u8 = "";
    var active_prompt_hash: []const u8 = "";

    const runs = [_]struct { sid: []const u8, overlay: ?[]const u8, mode: []const u8 = "manual" }{
        .{ .sid = "ov-base", .overlay = null },
        .{ .sid = "ov-empty", .overlay = "empty.json" },
        .{ .sid = "ov-active", .overlay = "valid.json" },
        .{ .sid = "ov-off", .overlay = null, .mode = "off" },
    };
    for (runs, 0..) |r, idx| {
        var req_body: ?[]u8 = null;
        var peer = try t.io.concurrent(serveCapturingBody, .{ &listener, a, &req_body });
        defer _ = peer.cancel(t.io) catch {};
        var out: std.Io.Writer.Allocating = .init(a);
        var err_w: std.Io.Writer.Allocating = .init(a);
        var launch: agent.Launch = .{};
        var diag: ?config.models.CatalogDiagnostic = null;
        const code = try agent.runAgent(init, tmp.dir, .{
            .new_id = r.sid,
            .prompt = "hello",
            .print_once = true,
            .run_purpose = .eval,
            .prompt_overlay = r.overlay,
            .flags = &.{ "--base-url", base_url, "--transport", "sse", "--rsi-mode", r.mode },
        }, false, &out.writer, &err_w.writer, &launch, &diag);
        try peer.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        try t.expect(req_body != null);

        const sess_dir = try std.Io.Dir.openDirAbsolute(t.io, try std.Io.Dir.path.join(a, &.{ sessions, r.sid }), .{});
        defer sess_dir.close(t.io);
        const sv = try runtime.inventory.peek(a, t.io, sess_dir);
        var mt: ?@FieldType(@FieldType(@TypeOf(sv.lineage[0].node.kind), "model_turn"), "effective_prompt_hash") = null;
        var ph: ?[]const u8 = null;
        for (sv.lineage) |step| {
            if (step.node.kind == .model_turn) {
                mt = step.node.kind.model_turn.effective_prompt_hash;
                ph = step.node.kind.model_turn.profile_hash;
            }
        }
        if (std.mem.eql(u8, r.mode, "off")) {
            try t.expect(mt != null and mt.? == null and ph == null);
            continue;
        }
        try t.expect(mt != null and mt.? != null);
        if (idx == 0) {
            base_prompt_hash = mt.?.?;
            try t.expectEqual(@as(?[]const u8, null), ph);
            try t.expect(std.mem.indexOf(u8, req_body.?, "Keep offline build constraints.") == null);
        } else if (idx == 1) {
            empty_prompt_hash = mt.?.?;
            try t.expect(ph != null and ph.?.len == 64);
            try t.expect(std.mem.indexOf(u8, req_body.?, "Additional instructions:") == null);
        } else {
            active_prompt_hash = mt.?.?;
            try t.expect(ph != null and ph.?.len == 64);
            try t.expect(std.mem.indexOf(u8, req_body.?, "Keep offline build constraints.") != null);
            try t.expect(std.mem.indexOf(u8, req_body.?, "fb-19") == null);
        }
    }
    try t.expectEqualStrings(base_prompt_hash, empty_prompt_hash);
    try t.expect(!std.mem.eql(u8, base_prompt_hash, active_prompt_hash));
}
