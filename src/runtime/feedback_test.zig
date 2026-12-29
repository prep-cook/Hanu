//! Runtime L2 tests for provenance, route.json, turn_end annotations,
//! live/idle/explicit feedback targeting, bounded async FIFO writer and picker queries.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const provider = @import("hanu_provider");
const Mail = @import("queue.zig");
const Runtime = @import("engine.zig");
const Turn = @import("turn.zig").Turn(Runtime);
const uf = m.user_feedback;
const Io = std.Io;
const A = std.mem.Allocator;

const project_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

const AckRec = struct {
    id: []u8,
    saved: bool,
    binding: ?uf.BindState = null,
    deduplicated: bool = false,
    err: ?[]u8 = null,

    fn deinit(rec: AckRec, a: A) void {
        a.free(rec.id);
        if (rec.err) |e| a.free(e);
    }
};

const FeedbackObserver = struct {
    a: A,
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    acks: std.ArrayList(AckRec) = .empty,
    target_snapshots: usize = 0,
    last_first_live: bool = false,
    last_first_type: ?uf.TargetType = null,
    last_first_call_id: ?[]u8 = null,
    on_text: ?*const fn (*anyopaque, []const u8) void = null,
    on_tool_started: ?*const fn (*anyopaque, []const u8) void = null,
    hook_ctx: ?*anyopaque = null,

    fn deinit(o: *FeedbackObserver) void {
        for (o.acks.items) |rec| rec.deinit(o.a);
        o.acks.deinit(o.a);
        if (o.last_first_call_id) |c| o.a.free(c);
    }

    fn observer(o: *FeedbackObserver) Runtime.Observer {
        return .{
            .ptr = o,
            .receive = receive,
            .feedback_targets = receiveTargets,
        };
    }

    fn receive(ptr: *anyopaque, e: Runtime.Report) !void {
        const o: *FeedbackObserver = @ptrCast(@alignCast(ptr));
        switch (e) {
            .feedback_ack => |ack| {
                o.mutex.lockUncancelable(o.io);
                defer o.mutex.unlock(o.io);
                const id = try o.a.dupe(u8, ack.id);
                errdefer o.a.free(id);
                const err_copy = if (ack.@"error") |msg| try o.a.dupe(u8, msg) else null;
                errdefer if (err_copy) |msg| o.a.free(msg);
                try o.acks.append(o.a, .{
                    .id = id,
                    .saved = ack.saved,
                    .binding = ack.binding,
                    .deduplicated = ack.deduplicated,
                    .err = err_copy,
                });
                o.cond.broadcast(o.io);
            },
            .text => |delta| if (o.on_text) |cb| cb(o.hook_ctx.?, delta),
            .tool_started => |cid| if (o.on_tool_started) |cb| cb(o.hook_ctx.?, cid),
            else => {},
        }
    }

    fn receiveTargets(ptr: *anyopaque, choices: []const Runtime.FeedbackTargetChoice) !void {
        const o: *FeedbackObserver = @ptrCast(@alignCast(ptr));
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        o.target_snapshots += 1;
        if (choices.len != 0) {
            o.last_first_live = choices[0].live;
            o.last_first_type = choices[0].target_type;
            if (o.last_first_call_id) |old| o.a.free(old);
            o.last_first_call_id = if (choices[0].call_id) |c| try o.a.dupe(u8, c) else null;
        }
        o.cond.broadcast(o.io);
    }

    fn waitAcks(o: *FeedbackObserver, want: usize, timeout_ms: u64) !void {
        const until: Io.Clock.Timestamp = .{
            .clock = .awake,
            .raw = .fromNanoseconds((@as(i96, Io.Clock.awake.now(o.io).toMilliseconds()) + @as(i96, @intCast(timeout_ms))) * std.time.ns_per_ms),
        };
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        while (o.acks.items.len < want) {
            try o.cond.waitTimeout(o.io, &o.mutex, .{ .deadline = until });
        }
    }
};

const TestEnv = struct {
    tmp: std.testing.TmpDir,
    data_root_path: [:0]u8,
    session_dir: Io.Dir,
    base: std.process.Environ.Map,
    cwd: [:0]u8,

    fn init(a: A, io: Io, sid: []const u8) !TestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const data_dir = try tmp.dir.createDirPathOpen(io, "data", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer data_dir.close(io);
        const data_root_path = try tmp.dir.realPathFileAlloc(io, "data", a);
        errdefer a.free(data_root_path);
        const rel_session = try std.fmt.allocPrint(a, "data/sessions/{s}/{s}", .{ project_key, sid });
        defer a.free(rel_session);
        const session_dir = try tmp.dir.createDirPathOpen(io, rel_session, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        errdefer session_dir.close(io);
        const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(cwd);
        var base = std.process.Environ.Map.init(a);
        errdefer base.deinit();
        if (std.testing.environ.getPosix("PATH")) |path| try base.put("PATH", path);
        return .{
            .tmp = tmp,
            .data_root_path = data_root_path,
            .session_dir = session_dir,
            .base = base,
            .cwd = cwd,
        };
    }

    fn deinit(e: *TestEnv, a: A, io: Io) void {
        e.base.deinit();
        e.session_dir.close(io);
        a.free(e.data_root_path);
        a.free(e.cwd);
        e.tmp.cleanup();
    }

    fn options(e: *const TestEnv, url: []const u8, sid: []const u8) Runtime.Options {
        return .{
            .model = "openai/gpt-test",
            .provider_name = "openai",
            .session_id = sid,
            .data_root = e.data_root_path,
            .project_key = project_key,
            .base_url = provider.transport.baseUrl(url),
            .run_purpose = .normal,
            .link = .{
                .mode = .sse,
                .url = url,
                .key = "sk-secret-fixture-key",
                .policy = .{ .max_attempts = 1 },
            },
        };
    }
};

const PeerScript = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    /// If non-null, write `body` in raw SSE chunk 1, wait on `gate`, then write `tail` (or close if `tail == null`).
    gate: ?*Io.Event = null,
    entered: ?*Io.Event = null,
    tail: ?[]const u8 = null,
};

fn serveScript(listener: *Io.net.Server, a: A, script: PeerScript) !void {
    const t = std.testing;
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    _ = try request.readerExpectNone(&.{}).allocRemaining(a, .limited(2 * 1024 * 1024));
    if (script.status != .ok) {
        try request.respond("{\"error\":{\"code\":\"server_error\"}}", .{ .status = script.status, .keep_alive = false });
        return;
    }
    if (script.gate == null) {
        try request.respond(script.body, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
        return;
    }
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    try writer.interface.writeAll(script.body);
    try writer.interface.flush();
    if (script.entered) |ev| ev.set(t.io);
    script.gate.?.wait(t.io) catch return;
    if (script.tail) |tail| {
        try writer.interface.writeAll(tail);
        try writer.interface.flush();
    }
}

fn completedResponsesSse(a: A, model: []const u8, fp: ?[]const u8, items_json: []const u8) ![]u8 {
    if (fp) |f| {
        return std.fmt.allocPrint(
            a,
            "data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"model\":\"{s}\",\"system_fingerprint\":\"{s}\",\"output\":[{s}],\"usage\":{{\"input_tokens\":5,\"output_tokens\":3}}}}}}\n\n",
            .{ model, f, items_json },
        );
    }
    return std.fmt.allocPrint(
        a,
        "data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"model\":\"{s}\",\"output\":[{s}],\"usage\":{{\"input_tokens\":5,\"output_tokens\":3}}}}}}\n\n",
        .{ model, items_json },
    );
}

fn assistantItem(a: A, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "{{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}",
        .{text},
    );
}

fn bashCallItem(a: A, call_id: []const u8, cmd: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "{{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"{s}\",\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"{s}\\\"}}\"}}",
        .{ call_id, cmd },
    );
}

test "init and install write route.json best-effort and track route_key changes" {
    const t = std.testing;
    var te = try TestEnv.init(t.allocator, t.io, "sess-route");
    defer te.deinit(t.allocator, t.io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var opts = te.options("https://api.example.test/v1/responses", "sess-route");
    opts.link.api = .{ .chat_completions = .kimi };
    opts.link.mode = .sse;
    opts.base_url = "https://api.example.test/v1";

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
    defer r.deinit();

    const rk1 = try a.dupe(u8, r.currentRouteKey());
    const expected_rk1 = try uf.routeKey(a, .{
        .version = uf.schema_version,
        .normalized_base_url = "https://api.example.test/v1",
        .api = "chat_completions",
        .profile = "kimi",
        .wire_model = "gpt-test",
    });
    try t.expectEqualStrings(&expected_rk1, rk1);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);
    const desc1 = (try Runtime.feedback.readRoute(a, t.io, data_dir, rk1)).?;
    try t.expectEqualStrings("https://api.example.test/v1", desc1.normalized_base_url);
    try t.expectEqualStrings("chat_completions", desc1.api);
    try t.expectEqualStrings("kimi", desc1.profile.?);
    try t.expectEqualStrings("gpt-test", desc1.wire_model);

    // Effort-only install leaves route_key unchanged.
    r.install(.{ .model = "openai/gpt-test", .effort = .high });
    try t.expectEqualStrings(rk1, r.currentRouteKey());

    // Model switch updates route_key and persists a new route.json.
    r.install(.{ .model = "openai/gpt-next", .effort = .high });
    const rk2 = r.currentRouteKey();
    try t.expect(!std.mem.eql(u8, rk1, rk2));
    const desc2 = (try Runtime.feedback.readRoute(a, t.io, data_dir, rk2)).?;
    try t.expectEqualStrings("gpt-next", desc2.wire_model);

    // Unwritable data_root (a regular file) must NOT fail init.
    const bad_root = try std.fs.path.join(a, &.{ te.cwd, "not-a-dir" });
    try te.tmp.dir.writeFile(t.io, .{ .sub_path = "not-a-dir", .data = "x" });
    var bad_opts = te.options("https://api.example.test/v1/responses", "sess-route-bad");
    bad_opts.data_root = bad_root;
    const bad_sdir = try te.tmp.dir.createDirPathOpen(t.io, "bad_sess", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer bad_sdir.close(t.io);
    var r2 = try Runtime.init(t.allocator, t.io, bad_sdir, &te.base, te.cwd, bad_opts, false, .{});
    defer r2.deinit();
    try t.expectEqual(@as(usize, 64), r2.currentRouteKey().len);
}

test "complete, incomplete and interrupted ModelTurns carry all 5 provenance fields and single turn_end" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    // 1. Complete turn with run_purpose = .eval, served_model, and system_fingerprint.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-complete");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-complete");
        opts.run_purpose = .eval;
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
        defer r.deinit();

        const body = try completedResponsesSse(a, "gpt-test-2026-01", "fp_abc123", try assistantItem(a, "all good"));
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = body } });
        defer _ = peer.cancel(t.io) catch {};
        try r.run(.human, "say hi");
        try peer.await(t.io);

        const head = r.session.meta.head;
        const turn = (try r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.completed, turn.status);
        try t.expectEqualStrings(r.currentRouteKey(), turn.route_key.?);
        try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
        try t.expectEqual(m.RunPurpose.eval, turn.run_purpose.?);
        try t.expectEqualStrings("gpt-test-2026-01", turn.served_model.?);
        try t.expectEqualStrings("fp_abc123", turn.system_fingerprint.?);

        const te_ann = r.session.turnEnd(head).?;
        try t.expectEqual(head, te_ann.head);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try t.expectEqual(m.StopReason.done, te_ann.stop_reason);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }

    // 2. Incomplete turn (stream drops after model/fingerprint + text delta).
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-incomplete");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-incomplete");
        opts.run_purpose = .rsi;
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
        defer r.deinit();

        const partial_sse =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-partial-srv\",\"system_fingerprint\":\"fp_partial_9\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"halfway\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = partial_sse } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.ProviderFailed, r.run(.human, "cut mid stream"));
        try peer.await(t.io);

        const head = r.session.meta.head;
        const turn = (try r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.incomplete, turn.status);
        try t.expectEqualStrings("halfway", turn.assistant_text);
        try t.expectEqualStrings(r.currentRouteKey(), turn.route_key.?);
        try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
        try t.expectEqual(m.RunPurpose.rsi, turn.run_purpose.?);
        try t.expectEqualStrings("gpt-partial-srv", turn.served_model.?);
        try t.expectEqualStrings("fp_partial_9", turn.system_fingerprint.?);

        const te_ann = r.session.turnEnd(head).?;
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try t.expectEqual(m.StopReason.@"error", te_ann.stop_reason);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }

    // 3. Interrupted turn (interactive cancel mid-stream preserves all 5 provenance fields + turn_end(.cancelled)).
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-interrupted");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-interrupted");
        opts.interactive = true;
        opts.run_purpose = .eval;

        const Hook = struct {
            r: *Runtime = undefined,
            cancelled: bool = false,
            fn onText(ptr: *anyopaque, _: []const u8) void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.cancelled) return;
                self.cancelled = true;
                self.r.post(.cancel) catch {};
            }
        };
        var hook: Hook = .{};
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io, .on_text = Hook.onText, .hook_ctx = &hook };
        defer obs.deinit();

        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, obs.observer());
        defer r.deinit();
        hook.r = &r;

        var gate: Io.Event = .unset;
        const chunk1 =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r2\",\"model\":\"gpt-int-srv\",\"system_fingerprint\":\"fp_int_7\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial answer\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk1, .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }

        try t.expectError(error.Canceled, r.run(.human, "stop me"));
        gate.set(t.io);
        peer.await(t.io) catch {};

        const head = r.session.meta.head;
        const turn = (try r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.interrupted, turn.status);
        try t.expectEqualStrings("partial answer", turn.assistant_text);
        try t.expectEqualStrings(r.currentRouteKey(), turn.route_key.?);
        try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
        try t.expectEqual(m.RunPurpose.eval, turn.run_purpose.?);
        try t.expectEqualStrings("gpt-int-srv", turn.served_model.?);
        try t.expectEqualStrings("fp_int_7", turn.system_fingerprint.?);

        const te_ann = r.session.turnEnd(head).?;
        try t.expectEqual(head, te_ann.head);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try t.expectEqual(m.StopReason.cancelled, te_ann.stop_reason);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }
}

test "multi-batch turn emits turn_end once on final head; limit after batch 1 records turn_limit" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    // 1. Multi-batch: tool call batch 1 + final answer batch 2 -> turn_end ONLY on final head.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-multi");
        defer te.deinit(t.allocator, t.io);
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-multi"), false, .{});
        defer r.deinit();

        const b1 = try completedResponsesSse(a, "gpt-test", "fp1", try bashCallItem(a, "call-1", "printf ok"));
        const b2 = try completedResponsesSse(a, "gpt-test", "fp1", try assistantItem(a, "finished"));
        const Serve2 = struct {
            fn run(l: *Io.net.Server, alloc: A, s1: []const u8, s2: []const u8) !void {
                try serveScript(l, alloc, .{ .body = s1 });
                try serveScript(l, alloc, .{ .body = s2 });
            }
        };
        var peer = try t.io.concurrent(Serve2.run, .{ &listener, a, b1, b2 });
        defer _ = peer.cancel(t.io) catch {};

        try r.run(.human, "run tool then answer");
        try peer.await(t.io);

        try t.expectEqual(@as(usize, 1), r.session.turn_ends.count());
        const head = r.session.meta.head;
        const te_ann = r.session.turnEnd(head).?;
        try t.expectEqual(m.StopReason.done, te_ann.stop_reason);
        // Intermediate batch end must NOT have a turn_end.
        try t.expect(r.session.ends.items.len >= 3);
        try t.expect(!r.session.hasTurnEnd(r.session.ends.items[r.session.ends.items.len - 2]));
        try Store.verify(t.allocator, t.io, te.session_dir);
    }

    // 2. Hard turn limit hit after batch 1 commits -> turn_end on batch 1 with .turn_limit.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-limit");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-limit");
        opts.limits = .{ .max_turns = 1, .hard = true };
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
        defer r.deinit();

        const b1 = try completedResponsesSse(a, "gpt-test", null, try bashCallItem(a, "call-lim", "printf ok"));
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = b1 } });
        defer _ = peer.cancel(t.io) catch {};

        try t.expectError(error.LimitReached, r.run(.human, "hit limit"));
        try peer.await(t.io);

        const head = r.session.meta.head;
        try t.expect(head != .root);
        const te_ann = r.session.turnEnd(head).?;
        try t.expectEqual(m.StopReason.turn_limit, te_ann.stop_reason);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }
}

test "idle implicit, explicit, host, validation and idempotency feedback rules" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var te = try TestEnv.init(t.allocator, t.io, "sess-idle");
    defer te.deinit(t.allocator, t.io);
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
    defer obs.deinit();

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-idle"), false, obs.observer());
    defer r.deinit();

    // 1. Empty session implicit feedback -> targets .session, acceptance allowed.
    try r.post(.{ .feedback = .{
        .id = "fb-empty",
        .rating = .up,
        .acceptance = .accepted,
        .note = "empty session ok",
    } });
    try r.drainCommands();
    try obs.waitAcks(1, 5000);
    try t.expect(obs.acks.items[0].saved);
    try t.expectEqual(uf.BindState.bound, obs.acks.items[0].binding.?);
    try t.expect(!obs.acks.items[0].deduplicated);

    // 2. Idempotent retry with identical payload -> deduplicated = true.
    try r.post(.{ .feedback = .{
        .id = "fb-empty",
        .rating = .up,
        .acceptance = .accepted,
        .note = "empty session ok",
    } });
    try r.drainCommands();
    try obs.waitAcks(2, 5000);
    try t.expect(obs.acks.items[1].saved);
    try t.expect(obs.acks.items[1].deduplicated);

    // 3. Conflicting ID reuse -> saved = false, error = ConflictingSubmissionId.
    try r.post(.{ .feedback = .{
        .id = "fb-empty",
        .rating = .down,
        .note = "different",
    } });
    try r.drainCommands();
    try obs.waitAcks(3, 5000);
    try t.expect(!obs.acks.items[2].saved);
    try t.expectEqualStrings("ConflictingSubmissionId", obs.acks.items[2].err.?);

    // Commit a published task with user prompt, model_turn, tool_exec, and a steer follow-up.
    const g1 = try r.session.begin(a, .human);
    try r.session.markIntent(g1, .{ .call_id = "call-a", .command = "echo a", .cwd = te.cwd });
    const c1 = try r.session.commit(g1, &.{
        .{ .user_message = .{ .text = "fix build", .source = .prompt } },
        .{ .model_turn = .{
            .model = "openai/gpt-test",
            .effort = .medium,
            .route_key = r.currentRouteKey(),
            .effective_prompt_hash = r.currentPromptHash(),
            .run_purpose = .normal,
            .served_model = "gpt-test-served",
            .system_fingerprint = "fp_idle",
            .tool_calls = &.{.{ .call_id = "call-a", .args = .{ .command = "echo a" } }},
        } },
        .{ .tool_exec = .{ .call_id = "call-a", .command = "echo a", .exit_code = 0 } },
    }, 100);
    try Turn.reportCommit(&r, c1);
    const prompt_id = @backingInt(c1.head) - 2;
    const turn_id = @backingInt(c1.head) - 1;
    const tool_id = @backingInt(c1.head);

    // 4. Idle implicit feedback now targets .episode(prompt_id..head).
    try r.post(.{ .feedback = .{ .id = "fb-ep", .rating = .down, .kind = .prompt, .note = "missed flag" } });
    // 5. Explicit model_turn target.
    try r.post(.{ .feedback = .{ .id = "fb-mt", .rating = .down, .node_id = turn_id, .target_type = .model_turn } });
    // 6. Explicit tool_call target with matching call_id.
    try r.post(.{ .feedback = .{ .id = "fb-tc", .rating = .down, .node_id = tool_id, .target_type = .tool_call, .call_id = "call-a" } });
    // 7. Explicit host target -> stored in _global.jsonl.
    try r.post(.{ .feedback = .{ .id = "fb-host", .rating = .down, .kind = .hanu_bug, .target_type = .host, .note = "ui flicker" } });
    // 8. Validation refusals: acceptance on tool_call, wrong kind for model_turn, call_id mismatch, missing node, >1024 B note.
    try r.post(.{ .feedback = .{ .id = "fb-bad-acc", .rating = .up, .node_id = tool_id, .acceptance = .accepted } });
    try r.post(.{ .feedback = .{ .id = "fb-bad-kind", .rating = .down, .node_id = tool_id, .target_type = .model_turn } });
    try r.post(.{ .feedback = .{ .id = "fb-bad-cid", .rating = .down, .node_id = tool_id, .target_type = .tool_call, .call_id = "wrong" } });
    try r.post(.{ .feedback = .{ .id = "fb-missing", .rating = .down, .node_id = 999 } });
    const big_note: [1025]u8 = @splat('x');
    try r.post(.{ .feedback = .{ .id = "fb-big", .rating = .note, .note = &big_note } });
    try r.drainCommands();
    try obs.waitAcks(12, 5000);

    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    // Only fb-empty conflicting write failed on disk (validation refusals are not writer failures).
    try t.expectEqual(@as(usize, 1), flush.failed);

    // Check refusal error names.
    var by_id = std.StringHashMap(AckRec).init(a);
    for (obs.acks.items) |rec| try by_id.put(rec.id, rec);
    try t.expectEqualStrings("AcceptanceRequiresTaskTarget", by_id.get("fb-bad-acc").?.err.?);
    try t.expectEqualStrings("InvalidTarget", by_id.get("fb-bad-kind").?.err.?);
    try t.expectEqualStrings("CallIdMismatch", by_id.get("fb-bad-cid").?.err.?);
    try t.expectEqualStrings("TargetNotFound", by_id.get("fb-missing").?.err.?);
    try t.expectEqualStrings("NoteTooLarge", by_id.get("fb-big").?.err.?);

    // Verify stored records and resolved provenance through Store.feedback.
    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);

    const ep_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-ep")).?;
    try t.expectEqual(uf.TargetType.episode, ep_show.entry.folded.target.type);
    try t.expectEqual(prompt_id, ep_show.entry.folded.target.start_node.?);
    try t.expectEqual(tool_id, ep_show.entry.folded.target.end_node.?);
    try t.expectEqual(uf.BindState.bound, ep_show.entry.binding);
    try t.expectEqualStrings("fp_idle", ep_show.entry.provenance.system_fingerprint.?);

    const tc_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-tc")).?;
    try t.expectEqual(uf.TargetType.tool_call, tc_show.entry.folded.target.type);
    try t.expectEqual(tool_id, tc_show.entry.folded.target.node_id.?);
    try t.expectEqualStrings("call-a", tc_show.entry.folded.target.call_id.?);
    try t.expectEqualStrings("gpt-test-served", tc_show.entry.provenance.served_model.?);

    const host_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-host")).?;
    try t.expectEqualStrings(Runtime.feedback.global_stem, host_show.stem);
    try t.expectEqual(uf.TargetType.host, host_show.entry.folded.target.type);
    try t.expectEqual(uf.BindState.bound, host_show.entry.binding);
}

test "runtime, read-only targeting and signals agree on task starts and recorded ends" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sid = "sess-boundaries";
    var te = try TestEnv.init(t.allocator, t.io, sid);
    defer te.deinit(t.allocator, t.io);
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
    defer obs.deinit();
    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", sid), false, obs.observer());
    defer r.deinit();

    const g = try r.session.begin(a, .human);
    try r.session.markIntent(g, .{ .call_id = "tool", .command = "true", .cwd = te.cwd });
    const task = try r.session.commit(g, &.{
        .{ .user_message = .{ .text = "first" } },
        .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "tool", .args = .{ .command = "true" } }} } },
        .{ .tool_exec = .{ .call_id = "tool", .command = "true", .exit_code = 0 } },
        .{ .user_message = .{ .text = "steer", .source = .steer } },
        .{ .model_turn = .{ .assistant_text = "done" } },
    }, 100);
    try r.session.appendTurnEnd(.{ .head = task.head, .origin = .human, .stop_reason = .done });
    const auto = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "", .shell = .{ .call_id = "bang", .command = "pwd", .exit_code = 0 } } },
        .{ .model_turn = .{ .assistant_text = "auto" } },
    }, 200);
    try r.session.appendTurnEnd(.{ .head = auto.head, .origin = .auto, .stop_reason = .done });
    const end = @backingInt(task.head);
    const sv = try Runtime.inventory.peek(a, t.io, te.session_dir);
    const picked = (try r.feedbackTargets(a))[0];
    try t.expectEqual(@as(?u64, 1), picked.start_node);
    try t.expectEqual(end, picked.end_node.?);
    const want = try Runtime.feedback.resolvePublishedTarget(a, &sv, project_key, sid, null);
    try t.expectEqual(end, want.end_node.?);
    try t.expect(want.eql(try Runtime.feedback.resolvePublishedTarget(a, &sv, project_key, sid, 1)));
    try t.expectError(error.InvalidTarget, Runtime.feedback.resolvePublishedTarget(a, &sv, project_key, sid, 4));

    const invalid = [_]Runtime.FeedbackInput{
        .{ .id = "model", .target_type = .episode, .node_id = 2, .rating = .down },
        .{ .id = "tool", .target_type = .episode, .node_id = 3, .rating = .down },
        .{ .id = "steer", .target_type = .episode, .node_id = 4, .rating = .down },
        .{ .id = "infer-steer", .node_id = 4, .rating = .down },
        .{ .id = "range-steer", .start_node = 4, .end_node = end, .rating = .down },
        .{ .id = "range-auto", .start_node = 1, .end_node = @backingInt(auto.head), .rating = .down },
        .{ .id = "shell", .target_type = .episode, .node_id = @backingInt(auto.head) - 1, .rating = .down },
    };
    for (invalid) |input| try r.post(.{ .feedback = input });
    try r.drainCommands();
    try obs.waitAcks(invalid.len, 5000);
    for (obs.acks.items) |ack| try t.expectEqualStrings("InvalidTarget", ack.err.?);
    try r.post(.{ .feedback = .{ .id = "idle", .rating = .up } });
    try r.post(.{ .feedback = .{ .id = "explicit", .rating = .up, .target_type = .episode, .node_id = 1 } });
    try r.post(.{ .feedback = .{ .id = "infer", .rating = .up, .node_id = 1 } });
    try r.post(.{ .feedback = .{ .id = "picker", .rating = .up, .start_node = picked.start_node, .end_node = picked.end_node } });
    try r.drainCommands();
    try obs.waitAcks(invalid.len + 4, 5000);
    const root = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer root.close(t.io);
    const result = try Runtime.feedback.query(t.allocator, a, t.io, root, .{ .scope = .{ .stem = project_key } });
    try t.expectEqual(@as(usize, 4), result.entries.len);
    for (result.entries) |entry| try t.expect(want.eql(entry.folded.target));
    const mined = try Runtime.signals.mine(t.allocator, a, t.io, root, .{ .scope = .{ .stem = project_key } });
    try t.expectEqual(@as(usize, 2), mined.episodes.len);
    try t.expectEqual(end, mined.episodes[0].id.end_node);
    try t.expectEqual(@as(usize, 4), mined.episodes[0].outcome.feedback_ids.len);
}

test "mid-run feedback during streaming and during Bash call records pending then binds in FIFO order on commit" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-live-bind");
    defer te.deinit(t.allocator, t.io);

    const Hook = struct {
        r: *Runtime = undefined,
        obs: *FeedbackObserver = undefined,
        sent_text_fb: bool = false,
        sent_tool_fb: bool = false,
        peer_gate: *Io.Event = undefined,

        fn onText(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.sent_text_fb) return;
            self.sent_text_fb = true;
            // Query live targets + submit implicit feedback mid-stream without blocking/cancelling!
            self.r.post(.feedback_targets) catch {};
            self.r.post(.{ .feedback = .{ .id = "fb-live-ep", .rating = .down, .note = "mid stream" } }) catch {};
            self.peer_gate.set(std.testing.io);
        }

        fn onToolStarted(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.sent_tool_fb) return;
            self.sent_tool_fb = true;
            // Query live targets + submit implicit feedback while Bash call is executing!
            self.r.post(.feedback_targets) catch {};
            self.r.post(.{ .feedback = .{ .id = "fb-live-call", .rating = .down, .kind = .project, .note = "slow cmd" } }) catch {};
        }
    };

    var gate: Io.Event = .unset;
    var hook: Hook = .{ .peer_gate = &gate };
    var obs: FeedbackObserver = .{
        .a = t.allocator,
        .io = t.io,
        .on_text = Hook.onText,
        .on_tool_started = Hook.onToolStarted,
        .hook_ctx = &hook,
    };
    defer obs.deinit();

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-live-bind"), false, obs.observer());
    defer r.deinit();
    hook.r = &r;
    hook.obs = &obs;

    // Pause feedback writer during the turn to ALSO prove FIFO ordering (pending before bind) under backpressure!
    var writer_gate: Io.Event = .unset;
    r.feedback_writer.test_pause = &writer_gate;

    // Batch 1 streams text (triggers fb-live-ep), then finishes with a Bash call (triggers fb-live-call during sleep).
    const chunk1 =
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r-live\",\"model\":\"gpt-live-srv\",\"system_fingerprint\":\"fp_live_1\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"thinking...\"}\n\n";
    const tail1 = try completedResponsesSse(a, "gpt-live-srv", "fp_live_1", try bashCallItem(a, "call-live-1", "sleep 0.15; printf hi"));
    const body2 = try completedResponsesSse(a, "gpt-live-srv", "fp_live_1", try assistantItem(a, "done now"));

    const Serve2 = struct {
        fn run(l: *Io.net.Server, alloc: A, c1: []const u8, g: *Io.Event, t1: []const u8, b2: []const u8) !void {
            try serveScript(l, alloc, .{ .body = c1, .gate = g, .tail = t1 });
            try serveScript(l, alloc, .{ .body = b2 });
        }
    };
    var peer = try t.io.concurrent(Serve2.run, .{ &listener, a, chunk1, &gate, tail1, body2 });
    defer {
        gate.set(t.io);
        writer_gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }

    try r.run(.human, "run and observe");
    try peer.await(t.io);

    // Release writer gate AFTER the turn finished committing; FIFO queue must write pending before bind!
    writer_gate.set(t.io);
    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    try t.expectEqual(@as(usize, 0), flush.failed);
    try obs.waitAcks(2, 5000);

    // Both initial acks report saved = true, binding = .pending (only emitted post-sync).
    for (obs.acks.items) |rec| {
        try t.expect(rec.saved);
        try t.expectEqual(uf.BindState.pending, rec.binding.?);
    }

    // Verify picker observed live tool_call while Bash was running.
    try t.expect(obs.target_snapshots >= 2);
    try t.expect(obs.last_first_live);
    try t.expectEqual(uf.TargetType.tool_call, obs.last_first_type.?);
    try t.expectEqualStrings("call-live-1", obs.last_first_call_id.?);

    // Verify JSONL file order: pending records strictly precede their bind records, and folded views are .bound!
    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);

    const log_path = try std.fmt.allocPrint(a, "feedback/{s}.jsonl", .{project_key});
    const raw = try data_dir.readFileAlloc(t.io, log_path, a, .limited(64 * 1024));
    var lines_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    var ep_fb_line: ?usize = null;
    var ep_bind_line: ?usize = null;
    var call_fb_line: ?usize = null;
    var call_bind_line: ?usize = null;
    var idx: usize = 0;
    while (lines_it.next()) |line| : (idx += 1) {
        const env = try uf.Envelope.decode(a, line);
        switch (env.payload) {
            .feedback => |fb| {
                if (std.mem.eql(u8, fb.id, "fb-live-ep")) ep_fb_line = idx;
                if (std.mem.eql(u8, fb.id, "fb-live-call")) call_fb_line = idx;
            },
            .bind => |b| {
                if (std.mem.eql(u8, b.fb_id, "fb-live-ep")) ep_bind_line = idx;
                if (std.mem.eql(u8, b.fb_id, "fb-live-call")) call_bind_line = idx;
            },
            .resolution => {},
        }
    }
    try t.expect(ep_fb_line.? < ep_bind_line.?);
    try t.expect(call_fb_line.? < call_bind_line.?);

    const ep_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-live-ep")).?;
    try t.expectEqual(uf.BindState.bound, ep_show.entry.binding);
    try t.expectEqual(uf.TargetType.episode, ep_show.entry.folded.target.type);
    try t.expect(ep_show.entry.folded.target.start_node != null);
    try t.expect(ep_show.entry.folded.target.end_node != null);
    try t.expectEqualStrings(&r.run_id, ep_show.entry.folded.target.run_id.?);
    try t.expectEqual(@as(u64, 1), ep_show.entry.folded.target.turn_seq.?);
    try t.expectEqualStrings("fp_live_1", ep_show.entry.provenance.system_fingerprint.?);

    const call_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-live-call")).?;
    try t.expectEqual(uf.BindState.bound, call_show.entry.binding);
    try t.expectEqual(uf.TargetType.tool_call, call_show.entry.folded.target.type);
    try t.expect(call_show.entry.folded.target.node_id != null);
    try t.expectEqualStrings("call-live-1", call_show.entry.folded.target.call_id.?);
    try t.expectEqualStrings("gpt-live-srv", call_show.entry.provenance.served_model.?);
}

test "mid-run feedback on cancel or failure without publication becomes unbound and never guesses head" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-unbound");
    defer te.deinit(t.allocator, t.io);

    // Pre-commit an earlier turn so session.meta.head is non-root (proves cancel NEVER guesses old head!).
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
    defer obs.deinit();

    const Hook = struct {
        r: *Runtime = undefined,
        step: enum { idle, cancel_stream, cancel_tool } = .idle,
        fired: bool = false,

        fn onText(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.step != .cancel_stream or self.fired) return;
            self.fired = true;
            self.r.post(.{ .feedback = .{ .id = "fb-cancel-stream", .rating = .down, .note = "aborting" } }) catch {};
            self.r.post(.cancel) catch {};
        }

        fn onToolStarted(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.step != .cancel_tool or self.fired) return;
            self.fired = true;
            self.r.post(.{ .feedback = .{ .id = "fb-cancel-tool", .rating = .down, .note = "cancel cmd" } }) catch {};
            self.r.post(.cancel) catch {};
        }
    };

    var hook: Hook = .{};
    obs.on_text = Hook.onText;
    obs.on_tool_started = Hook.onToolStarted;
    obs.hook_ctx = &hook;

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-unbound"), false, obs.observer());
    defer r.deinit();
    hook.r = &r;

    const g0 = try r.session.begin(a, .human);
    const prev = try r.session.commit(g0, &.{
        .{ .user_message = .{ .text = "prior task" } },
        .{ .model_turn = .{ .assistant_text = "prior answer" } },
    }, 10);
    try Turn.reportCommit(&r, prev);
    const old_head = r.session.meta.head;
    try t.expect(old_head != .root);

    // 1. Cancel during non-interactive streaming (no commit) -> unbound, no turn_end on old_head.
    {
        hook.step = .cancel_stream;
        hook.fired = false;
        var gate: Io.Event = .unset;
        const chunk = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"will cancel\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk, .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        try t.expectError(error.Canceled, r.run(.human, "second task"));
        gate.set(t.io);
        peer.await(t.io) catch {};
        try t.expectEqual(old_head, r.session.meta.head);
        try t.expect(!r.session.hasTurnEnd(old_head));
    }

    // 2. Cancel during running Bash call (no commit) -> tool_call feedback becomes unbound.
    {
        hook.step = .cancel_tool;
        hook.fired = false;
        const body = try completedResponsesSse(a, "gpt-test", null, try bashCallItem(a, "call-abort", "sleep 5"));
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = body } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.Canceled, r.run(.human, "run sleeping bash"));
        try peer.await(t.io);
        try t.expectEqual(old_head, r.session.meta.head);
    }

    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    try t.expectEqual(@as(usize, 0), flush.failed);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);

    const s1 = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-cancel-stream")).?;
    try t.expectEqual(uf.BindState.unbound, s1.entry.binding);
    try t.expect(s1.entry.folded.target.node_id == null);
    try t.expect(s1.entry.folded.target.start_node == null);
    try t.expect(s1.entry.folded.target.end_node == null);
    try t.expectEqualStrings("cancelled", s1.entry.folded.latest_bind.?.reason.?);

    const s2 = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-cancel-tool")).?;
    try t.expectEqual(uf.BindState.unbound, s2.entry.binding);
    try t.expect(s2.entry.folded.target.node_id == null);
    try t.expectEqualStrings("call-abort", s2.entry.folded.target.call_id.?);
    try t.expectEqualStrings("cancelled", s2.entry.folded.latest_bind.?.reason.?);
}

test "bounded async FIFO writer enforces cap 32 and flushFeedback reports timeout unsaved count" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // 1. Writer cap 32: 1 in-flight + 32 queued accepted; 34th rejected immediately with FeedbackQueueFull.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-cap");
        defer te.deinit(t.allocator, t.io);
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
        defer obs.deinit();

        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-cap"), false, obs.observer());
        defer r.deinit();

        var pause: Io.Event = .unset;
        defer pause.set(t.io);
        var entered: Io.Event = .unset;
        r.feedback_writer.test_pause = &pause;
        r.feedback_writer.test_entered = &entered;

        // First submission enters the writer worker and blocks on `pause`.
        try r.post(.{ .feedback = .{ .id = "fb-00", .rating = .up } });
        try r.drainCommands();
        try entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

        // Next 32 fill the bounded queue to capacity.
        for (1..33) |i| {
            const id = try a.print("fb-{d:0>2}", .{i});
            try r.post(.{ .feedback = .{ .id = id, .rating = .up } });
        }
        // 34th exceeds cap 32 -> immediate FeedbackQueueFull ack!
        try r.post(.{ .feedback = .{ .id = "fb-overflow", .rating = .down } });
        try r.drainCommands();

        // Overflow ack arrived immediately even while writer is paused!
        try obs.waitAcks(1, 5000);
        try t.expectEqualStrings("fb-overflow", obs.acks.items[0].id);
        try t.expect(!obs.acks.items[0].saved);
        try t.expectEqualStrings("FeedbackQueueFull", obs.acks.items[0].err.?);

        pause.set(t.io);
        const flush = r.flushFeedback(5000);
        try t.expectEqual(@as(usize, 0), flush.unsaved);
        try t.expectEqual(@as(usize, 1), flush.failed);
        try obs.waitAcks(34, 5000);
    }

    // 2. flushFeedback timeout reports unsaved > 0, stops draining remaining queued jobs even
    //    if the in-flight job unblocks before deinit(), and drops/frees them cleanly without leaks.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-timeout");
        defer te.deinit(t.allocator, t.io);
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
        defer obs.deinit();

        {
            var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-timeout"), false, obs.observer());
            defer r.deinit();

            var pause: Io.Event = .unset;
            defer pause.set(t.io);
            var entered: Io.Event = .unset;
            r.feedback_writer.test_pause = &pause;
            r.feedback_writer.test_entered = &entered;

            try r.post(.{ .feedback = .{ .id = "fb-slow-1", .rating = .up } });
            try r.post(.{ .feedback = .{ .id = "fb-slow-2", .rating = .up } });
            try r.post(.{ .feedback = .{ .id = "fb-slow-3", .rating = .up } });
            try r.drainCommands();
            try entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

            const flush = r.flushFeedback(25);
            try t.expectEqual(@as(usize, 3), flush.unsaved);
            try t.expectEqual(@as(usize, 0), flush.failed);

            // Unblock the in-flight job before deinit(): writerLoop must exit immediately on
            // timed_out rather than draining fb-slow-2 / fb-slow-3 or emitting their acks.
            pause.set(t.io);
            try obs.waitAcks(1, 5000);
        }

        try t.expectEqual(@as(usize, 1), obs.acks.items.len);
        try t.expectEqualStrings("fb-slow-1", obs.acks.items[0].id);

        var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
        defer data_dir.close(t.io);
        try t.expect((try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-slow-1")) != null);
        try t.expect((try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-slow-2")) == null);
        try t.expect((try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-slow-3")) == null);
    }
}

test "mailbox treats feedback as non-urgent (QueueFull at 252) while reserving cancel" {
    const t = std.testing;
    var q: Mail = .{};
    defer q.clear(t.io, t.allocator);
    for (0..252) |_| try q.post(t.io, t.allocator, .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = .{ .retry = null } } });
    try t.expectError(error.QueueFull, q.post(t.io, t.allocator, .{
        .key = .{ .epoch = .initial, .attempt = 0 },
        .data = .{ .command = .{ .feedback = .{ .rating = .up, .note = "full" } } },
    }));
    // Urgent cancel still fits in the reserved slots.
    try q.post(t.io, t.allocator, .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = .cancel } });
}

test "feedbackTargets orders idle episodes, calls, turns, session and host cleanly" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var te = try TestEnv.init(t.allocator, t.io, "sess-targets");
    defer te.deinit(t.allocator, t.io);
    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-targets"), false, .{});
    defer r.deinit();

    // Empty session -> index 0 is .session, index 1 is .host.
    const empty_targets = try r.feedbackTargets(a);
    try t.expectEqual(@as(usize, 2), empty_targets.len);
    try t.expectEqual(uf.TargetType.session, empty_targets[0].target_type);
    try t.expectEqual(uf.TargetType.host, empty_targets[1].target_type);

    // Commit two episodes (first with tool call, second with assistant answer).
    const g1 = try r.session.begin(a, .human);
    try r.session.markIntent(g1, .{ .call_id = "c1", .command = "ls", .cwd = te.cwd });
    _ = try r.session.commit(g1, &.{
        .{ .user_message = .{ .text = "first task" } },
        .{ .model_turn = .{ .assistant_text = "running", .tool_calls = &.{.{ .call_id = "c1", .args = .{ .command = "ls" } }} } },
        .{ .tool_exec = .{ .call_id = "c1", .command = "ls", .exit_code = 0 } },
    }, 1);

    const g2 = try r.session.begin(a, .human);
    _ = try r.session.commit(g2, &.{
        .{ .user_message = .{ .text = "second task" } },
        .{ .model_turn = .{ .assistant_text = "all done" } },
    }, 2);

    const targets = try r.feedbackTargets(a);
    try t.expect(targets.len >= 6);
    // Index 0: newest episode ("second task").
    try t.expectEqual(uf.TargetType.episode, targets[0].target_type);
    try t.expectEqualStrings("second task", targets[0].label);
    try t.expect(!targets[0].live);
    // Index 1: older episode ("first task").
    try t.expectEqual(uf.TargetType.episode, targets[1].target_type);
    try t.expectEqualStrings("first task", targets[1].label);
    // Tail entries are .session then .host.
    try t.expectEqual(uf.TargetType.session, targets[targets.len - 2].target_type);
    try t.expectEqual(uf.TargetType.host, targets[targets.len - 1].target_type);
}

test "control marks /fb and /feedback as TuiOnly" {
    const t = std.testing;
    for ([_][]const u8{ "/fb", "/fb + good", "/fb - bad", "/fb bug crash", "/feedback", "/feedback + ok" }) |line| {
        try t.expectError(error.TuiOnly, Runtime.control(line));
    }
}

test "stream dropped after tool call emits turn_end(stream_dropped_after_tool) and preserves provenance" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-drop-after-tool");
    defer te.deinit(t.allocator, t.io);
    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-drop-after-tool"), false, .{});
    defer r.deinit();

    const b1 = try completedResponsesSse(a, "gpt-test", "fp_b1", try bashCallItem(a, "call-drop-1", "printf ok"));
    const b2_drop =
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r-drop\",\"model\":\"gpt-drop-srv\",\"system_fingerprint\":\"fp_drop_2\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"cut off\"}\n\n";
    const Serve2 = struct {
        fn run(l: *Io.net.Server, alloc: A, s1: []const u8, s2: []const u8) !void {
            try serveScript(l, alloc, .{ .body = s1 });
            try serveScript(l, alloc, .{ .body = s2 });
        }
    };
    var peer = try t.io.concurrent(Serve2.run, .{ &listener, a, b1, b2_drop });
    defer _ = peer.cancel(t.io) catch {};

    try t.expectError(error.ProviderFailed, r.run(.human, "run tool then drop"));
    try peer.await(t.io);

    const head = r.session.meta.head;
    const turn = (try r.session.tree().get(head)).kind.model_turn;
    try t.expectEqual(.incomplete, turn.status);
    try t.expectEqualStrings("gpt-drop-srv", turn.served_model.?);
    try t.expectEqualStrings("fp_drop_2", turn.system_fingerprint.?);
    try t.expectEqualStrings(r.currentRouteKey(), turn.route_key.?);
    try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);

    const te_ann = r.session.turnEnd(head).?;
    try t.expectEqual(m.StopReason.stream_dropped_after_tool, te_ann.stop_reason);
    try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
    try Store.verify(t.allocator, t.io, te.session_dir);
}

test "provider failure without publication resolves pending feedback to unbound(turn_failed)" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-fail-unbound");
    defer te.deinit(t.allocator, t.io);
    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-fail-unbound"), false, .{});
    defer r.deinit();

    // Hold HTTP 500 server until we post a mid-turn feedback command while waiting on the model.
    const Slow500 = struct {
        fn run(l: *Io.net.Server, alloc: A, entered: *Io.Event, gate: *Io.Event) !void {
            const stream = try l.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var in: [4096]u8 = undefined;
            var out: [1024]u8 = undefined;
            var reader = stream.reader(std.testing.io, &in);
            var writer = stream.writer(std.testing.io, &out);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            _ = try req.readerExpectNone(&.{}).allocRemaining(alloc, .limited(1024 * 1024));
            entered.set(std.testing.io);
            gate.wait(std.testing.io) catch return;
            try req.respond("{\"error\":{\"code\":\"boom\"}}", .{ .status = .internal_server_error, .keep_alive = false });
        }
    };
    var entered: Io.Event = .unset;
    var gate: Io.Event = .unset;
    var peer = try t.io.concurrent(Slow500.run, .{ &listener, a, &entered, &gate });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }

    const Poster = struct {
        fn run(rt: *Runtime, ready: *Io.Event, release: *Io.Event) void {
            ready.wait(std.testing.io) catch return;
            rt.post(.{ .feedback = .{ .id = "fb-500", .rating = .down, .note = "slow fail" } }) catch {};
            // Brief yield so owner consumes .feedback from mailbox before HTTP 500 arrives.
            std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
            release.set(std.testing.io);
        }
    };
    var poster = try t.io.concurrent(Poster.run, .{ &r, &entered, &gate });
    defer poster.await(t.io);

    try t.expectError(error.ProviderFailed, r.run(.human, "will 500"));
    try peer.await(t.io);

    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    try t.expectEqual(@as(usize, 0), flush.failed);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);
    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-500")).?;
    try t.expectEqual(uf.BindState.unbound, show.entry.binding);
    try t.expectEqualStrings("turn_failed", show.entry.folded.latest_bind.?.reason.?);
    try t.expect(show.entry.folded.target.node_id == null);
    try t.expect(show.entry.folded.target.start_node == null);
    try t.expectEqual(@as(usize, 0), r.session.turn_ends.count());
}

test "resume updates effective_prompt_hash without altering session_init.prompt_hash and strips reflected fingerprint" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-resume-prov");
    defer te.deinit(t.allocator, t.io);
    try te.tmp.dir.createDir(t.io, ".git", .default_dir);

    var initial_hash: [64]u8 = undefined;
    {
        var r1 = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-resume-prov"), false, .{});
        defer r1.deinit();
        @memcpy(&initial_hash, r1.currentPromptHash());
    }

    // Add AGENTS.md before resuming: effective_prompt_hash changes, session_init.prompt_hash stays immutable!
    try te.tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "Always test offline.\n" });

    var r2 = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-resume-prov"), true, .{});
    defer r2.deinit();
    try t.expect(!std.mem.eql(u8, &initial_hash, r2.currentPromptHash()));
    const root_hash = (try r2.session.tree().get(.root)).kind.session_init.prompt_hash.hex();
    try t.expectEqualStrings(&initial_hash, &root_hash);

    // Provider reflects the API key inside system_fingerprint -> must be sanitized to null on published ModelTurn!
    const reflected_body = try completedResponsesSse(a, "gpt-test-srv", "prefix-sk-secret-fixture-key", try assistantItem(a, "ok"));
    var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = reflected_body } });
    defer _ = peer.cancel(t.io) catch {};
    try r2.run(.human, "check resume");
    try peer.await(t.io);

    const turn = (try r2.session.tree().get(r2.session.meta.head)).kind.model_turn;
    try t.expectEqualStrings(r2.currentPromptHash(), turn.effective_prompt_hash.?);
    try t.expectEqualStrings("gpt-test-srv", turn.served_model.?);
    try t.expect(turn.system_fingerprint == null);
}

test "FeedbackAck jsonStringify emits exact contract fields" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const ok_json = try std.json.Stringify.valueAlloc(a, Runtime.FeedbackAck{
        .id = "fb-20",
        .saved = true,
        .binding = .bound,
        .deduplicated = false,
    }, .{});
    try t.expectEqualStrings("{\"id\":\"fb-20\",\"saved\":true,\"binding\":\"bound\",\"deduplicated\":false}", ok_json);

    const err_json = try std.json.Stringify.valueAlloc(a, Runtime.FeedbackAck{
        .id = "fb-21",
        .saved = false,
        .@"error" = "FeedbackQueueFull",
    }, .{});
    try t.expectEqualStrings("{\"id\":\"fb-21\",\"saved\":false,\"deduplicated\":false,\"error\":\"FeedbackQueueFull\"}", err_json);
}

test "autonomous background wake emits turn_end with origin = .auto" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-auto-turn-end");
    defer te.deinit(t.allocator, t.io);
    var opts = te.options(url, "sess-auto-turn-end");
    opts.interactive = true;
    opts.identity = .{ .role = .advisor };
    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
    defer r.deinit();

    // Publish an initial human turn + settled background_result so canAutoWake() is true.
    const g0 = try r.session.begin(a, .human);
    const c0 = try r.session.commit(g0, &.{
        .{ .user_message = .{ .text = "start bg" } },
        .{ .model_turn = .{ .assistant_text = "watching" } },
    }, 10);
    r.armed = true;
    // Register & settle a background task via Store so the wake hint matches a real background_result.
    const g1 = try r.session.begin(a, .human);
    const bg_id = try a.print("bg-{d}-1-1", .{@backingInt(g1.epoch)});
    try r.session.markIntent(g1, .{ .call_id = "c-bg", .command = "true", .cwd = te.cwd });
    var g1_mut = g1;
    g1_mut.background = .{ .new = &.{.{ .slot = 0, .id = bg_id, .timeout_s = 10, .command_hash = m.BlobHash.of("true") }} };
    const c1 = try r.session.commit(g1_mut, &.{
        .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "c-bg", .args = .{ .command = "true" } }} } },
        .{ .tool_exec = .{ .call_id = "c-bg", .command = "true", .exit_code = 0 } },
    }, 20);
    const token: m.task.Token = .{
        .generation = 1,
        .control = r.control_generation,
        .slot = 0,
        .origin_head = c1.head,
        .id = m.BlobHash.of(bg_id),
        .branch = m.BlobHash.of(r.session.meta.branch),
    };
    r.session.claim(token);
    _ = try r.session.commitBackground(&.{.{
        .token = token,
        .result = .{
            .id = bg_id,
            .origin_head = c1.head,
            .branch_ref = &m.BlobHash.of(r.session.meta.branch).hex(),
            .status = .exited,
            .exit_code = 0,
            .duration_ms = 5,
            .observed_bytes = 0,
            .saved_bytes = 0,
            .archive = null,
            .log_incomplete = false,
        },
    }});
    // Without an annotation the trailing background batch still isn't part of the human task.
    try t.expectEqual(@backingInt(c1.head), (try r.feedbackTargets(a))[0].end_node.?);
    const snapshot = try Runtime.inventory.peek(a, t.io, te.session_dir);
    const latest = try Runtime.feedback.resolvePublishedTarget(a, &snapshot, project_key, r.opts.session_id, null);
    try t.expectEqual(@backingInt(c0.head) - 1, latest.start_node.?);
    try t.expectEqual(@backingInt(c1.head), latest.end_node.?);
    r.pending_wake = .{
        .control = r.control_generation,
        .head = r.session.meta.head,
        .last_id = m.BlobHash.of(bg_id),
    };

    const body = try completedResponsesSse(a, "gpt-auto-srv", "fp_auto", try assistantItem(a, "handled bg"));
    var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = body } });
    defer _ = peer.cancel(t.io) catch {};

    try r.run(.background, null);
    try peer.await(t.io);

    const head = r.session.meta.head;
    const te_ann = r.session.turnEnd(head).?;
    try t.expectEqual(head, te_ann.head);
    try t.expectEqual(uf.TurnOrigin.auto, te_ann.origin);
    try t.expectEqual(m.StopReason.done, te_ann.stop_reason);
    try Store.verify(t.allocator, t.io, te.session_dir);
}

test "mid-turn rewind reconciles pending feedback to unbound(reconciled) and never guesses head" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-rewind-unbound");
    defer te.deinit(t.allocator, t.io);

    const Hook = struct {
        r: *Runtime = undefined,
        fired: bool = false,
        fn onText(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.fired) return;
            self.fired = true;
            self.r.post(.{ .feedback = .{ .id = "fb-rewind", .rating = .down, .note = "rewinding" } }) catch {};
            self.r.post(.{ .rewind = .root }) catch {};
        }
    };
    var hook: Hook = .{};
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io, .on_text = Hook.onText, .hook_ctx = &hook };
    defer obs.deinit();

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-rewind-unbound"), false, obs.observer());
    defer r.deinit();
    hook.r = &r;

    const g0 = try r.session.begin(a, .human);
    const prev = try r.session.commit(g0, &.{
        .{ .user_message = .{ .text = "earlier" } },
        .{ .model_turn = .{ .assistant_text = "done" } },
    }, 10);
    try Turn.reportCommit(&r, prev);
    try t.expect(r.session.meta.head != .root);

    var gate: Io.Event = .unset;
    const chunk = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"streaming\"}\n\n";
    var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk, .gate = &gate } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }
    try t.expectError(error.Canceled, r.run(.human, "second task"));
    gate.set(t.io);
    peer.await(t.io) catch {};

    try t.expectEqual(m.NodeId.root, r.session.meta.head);
    try t.expectEqual(@as(usize, 0), r.session.turn_ends.count());
    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    try t.expectEqual(@as(usize, 0), flush.failed);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);
    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-rewind")).?;
    try t.expectEqual(uf.BindState.unbound, show.entry.binding);
    try t.expect(show.entry.folded.target.start_node == null);
    try t.expect(show.entry.folded.target.end_node == null);
    try t.expectEqualStrings("reconciled", show.entry.folded.latest_bind.?.reason.?);
}

test "mid-run idempotent retry emits one bind and conflicting ID does not suppress original bind" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-mid-conflict");
    defer te.deinit(t.allocator, t.io);

    const Hook = struct {
        r: *Runtime = undefined,
        gate: *Io.Event = undefined,
        fired: bool = false,
        fn onText(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.fired) return;
            self.fired = true;
            self.r.post(.{ .feedback = .{ .id = "fb-mid-id", .rating = .down, .note = "first" } }) catch {};
            self.r.post(.{ .feedback = .{ .id = "fb-mid-id", .rating = .down, .note = "first" } }) catch {};
            self.r.post(.{ .feedback = .{ .id = "fb-mid-id", .rating = .up, .note = "conflict" } }) catch {};
            self.gate.set(std.testing.io);
        }
    };
    var gate: Io.Event = .unset;
    var hook: Hook = .{ .gate = &gate };
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io, .on_text = Hook.onText, .hook_ctx = &hook };
    defer obs.deinit();

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-mid-conflict"), false, obs.observer());
    defer r.deinit();
    hook.r = &r;

    const chunk1 = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n";
    const tail1 = try completedResponsesSse(a, "gpt-mid-srv", "fp_mid", try assistantItem(a, "done"));
    var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk1, .gate = &gate, .tail = tail1 } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }

    try r.run(.human, "run task");
    try peer.await(t.io);

    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    try t.expectEqual(@as(usize, 1), flush.failed);
    try obs.waitAcks(3, 5000);
    try t.expect(obs.acks.items[0].saved and !obs.acks.items[0].deduplicated);
    try t.expect(obs.acks.items[1].saved and obs.acks.items[1].deduplicated);
    try t.expect(!obs.acks.items[2].saved);
    try t.expectEqualStrings("ConflictingSubmissionId", obs.acks.items[2].err.?);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);
    const log_path = try std.fmt.allocPrint(a, "feedback/{s}.jsonl", .{project_key});
    const raw = try data_dir.readFileAlloc(t.io, log_path, a, .limited(64 * 1024));
    var binds: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    while (it.next()) |line| {
        const env = try uf.Envelope.decode(a, line);
        if (env.payload == .bind and std.mem.eql(u8, env.payload.bind.fb_id, "fb-mid-id")) binds += 1;
    }
    try t.expectEqual(@as(usize, 1), binds);

    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-mid-id")).?;
    try t.expectEqual(uf.BindState.bound, show.entry.binding);
    try t.expect(show.entry.folded.target.start_node != null);
    try t.expect(show.entry.folded.target.end_node != null);
}

test "corrupt active feedback log fails write ack and skips orphan bind" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    var te = try TestEnv.init(t.allocator, t.io, "sess-corrupt-fb");
    defer te.deinit(t.allocator, t.io);

    // Seed a corrupt newline-terminated active feedback log (0600 inside 0700 feedback/).
    {
        var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, true);
        defer data_dir.close(t.io);
        const fb_dir = try data_dir.createDirPathOpen(t.io, "feedback", .{ .permissions = .fromMode(0o700) });
        defer fb_dir.close(t.io);
        const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{project_key});
        const f = try fb_dir.createFile(t.io, name, .{ .permissions = .fromMode(0o600) });
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "{not-valid-envelope}\n", 0);
    }

    const Hook = struct {
        r: *Runtime = undefined,
        gate: *Io.Event = undefined,
        fired: bool = false,
        fn onText(ptr: *anyopaque, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.fired) return;
            self.fired = true;
            self.r.post(.{ .feedback = .{ .id = "fb-corrupt", .rating = .down, .note = "won't save" } }) catch {};
            self.gate.set(std.testing.io);
        }
    };
    var gate: Io.Event = .unset;
    var hook: Hook = .{ .gate = &gate };
    var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io, .on_text = Hook.onText, .hook_ctx = &hook };
    defer obs.deinit();

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-corrupt-fb"), false, obs.observer());
    defer r.deinit();
    hook.r = &r;

    const chunk1 = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n";
    const tail1 = try completedResponsesSse(a, "gpt-test", "fp1", try assistantItem(a, "done"));
    var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk1, .gate = &gate, .tail = tail1 } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }

    try r.run(.human, "run task");
    try peer.await(t.io);

    const flush = r.flushFeedback(5000);
    try t.expectEqual(@as(usize, 0), flush.unsaved);
    // Only the feedback write failed; follow-up bind was skipped cleanly via failed_ids.
    try t.expectEqual(@as(usize, 1), flush.failed);
    try obs.waitAcks(1, 5000);
    try t.expect(!obs.acks.items[0].saved);
    try t.expectEqualStrings("CorruptFeedbackLog", obs.acks.items[0].err.?);
}

test "flushFeedback drains queued mailbox feedback on shutdown and counts mailbox items on zero timeout" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // 1. Queued mailbox feedback posted without drainCommands is persisted by flushFeedback(2000).
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-mail-flush");
        defer te.deinit(t.allocator, t.io);
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
        defer obs.deinit();

        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-mail-flush"), false, obs.observer());
        defer r.deinit();

        try r.post(.{ .feedback = .{ .id = "fb-mail-1", .rating = .up, .note = "posted right before exit" } });
        const summary = r.flushFeedback(2000);
        try t.expectEqual(@as(usize, 0), summary.unsaved);
        try t.expectEqual(@as(usize, 0), summary.failed);
        try obs.waitAcks(1, 5000);
        try t.expect(obs.acks.items[0].saved);
        try t.expectEqualStrings("fb-mail-1", obs.acks.items[0].id);

        var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
        defer data_dir.close(t.io);
        const shown = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-mail-1")).?;
        try t.expectEqual(uf.BindState.bound, shown.entry.binding);
        try t.expectEqualStrings("posted right before exit", shown.entry.folded.feedback.note.?);
    }

    // 2. Zero-timeout flush reports undrained mailbox feedback as unsaved without blocking.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-mail-zero");
        defer te.deinit(t.allocator, t.io);
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io };
        defer obs.deinit();

        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-mail-zero"), false, obs.observer());
        defer r.deinit();

        try r.post(.{ .feedback = .{ .id = "fb-mail-zero", .rating = .down, .note = "not drained" } });
        const summary = r.flushFeedback(0);
        try t.expectEqual(@as(usize, 1), summary.unsaved);
        try t.expectEqual(@as(usize, 0), summary.failed);
    }
}
