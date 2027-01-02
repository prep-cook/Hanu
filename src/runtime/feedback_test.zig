//! Runtime L2 tests for provenance, route.json, turn_end annotations,
//! live/idle/explicit feedback targeting, bounded async FIFO writer and picker queries.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const Mail = @import("queue.zig");
const Runtime = @import("engine.zig");
const Turn = @import("turn.zig").Turn(Runtime);
const uf = m.user_feedback;
const Io = std.Io;
const A = std.mem.Allocator;

const fixture = @import("test_fixture.zig");
const TestEnv = fixture.TestEnv;
const PeerScript = fixture.PeerScript;
const serveScript = fixture.serveScript;
const serveScripts = fixture.serveScripts;
const project_key = fixture.project_key;

const Loopback = struct {
    listener: Io.net.Server,
    url: []u8,

    fn init(a: A, io: Io) !Loopback {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(io, .{});
        errdefer listener.deinit(io);
        return .{ .listener = listener, .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}) };
    }

    fn deinit(l: *Loopback, io: Io) void {
        l.listener.deinit(io);
    }
};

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
    owner: std.Thread.Id,
    foreign_acks: usize = 0,
    ack_gate: ?*Io.Event = null,
    /// Returned for every acknowledgment after recording it.
    ack_error: ?anyerror = null,
    target_snapshots: usize = 0,
    last_first_live: bool = false,
    last_first_type: ?uf.TargetType = null,
    last_first_call_id: ?[]u8 = null,
    r: *Runtime = undefined,
    text_cmds: []const Mail.Command = &.{},
    tool_cmds: []const Mail.Command = &.{},
    text_gate: ?*Io.Event = null,
    text_fired: bool = false,
    tool_fired: bool = false,

    fn deinit(o: *FeedbackObserver) void {
        for (o.acks.items) |rec| rec.deinit(o.a);
        o.acks.deinit(o.a);
        if (o.last_first_call_id) |c| o.a.free(c);
    }

    fn observer(o: *FeedbackObserver) Runtime.Observer {
        return .{ .ptr = o, .receive = receive, .feedback_targets = receiveTargets, .notifyIdle = notifyIdle };
    }

    fn arm(o: *FeedbackObserver, text_cmds: []const Mail.Command, tool_cmds: []const Mail.Command, gate: ?*Io.Event) void {
        o.text_cmds = text_cmds;
        o.tool_cmds = tool_cmds;
        o.text_gate = gate;
        o.text_fired = false;
        o.tool_fired = false;
    }

    fn notifyIdle(ptr: *anyopaque) void {
        const o: *FeedbackObserver = @ptrCast(@alignCast(ptr));
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        o.cond.broadcast(o.io);
    }

    fn receive(ptr: *anyopaque, e: Runtime.Report) !void {
        const o: *FeedbackObserver = @ptrCast(@alignCast(ptr));
        switch (e) {
            .feedback_ack => |ack| {
                {
                    o.mutex.lockUncancelable(o.io);
                    defer o.mutex.unlock(o.io);
                    const id = try o.a.dupe(u8, ack.id);
                    errdefer o.a.free(id);
                    const err_copy = if (ack.@"error") |msg| try o.a.dupe(u8, msg) else null;
                    errdefer if (err_copy) |msg| o.a.free(msg);
                    try o.acks.append(o.a, .{ .id = id, .saved = ack.saved, .binding = ack.binding, .deduplicated = ack.deduplicated, .err = err_copy });
                }
                if (std.Thread.getCurrentId() != o.owner) o.foreign_acks += 1;
                if (o.ack_gate) |gate| gate.set(o.io);
                if (o.ack_error) |err| return err;
            },
            .text => if (!o.text_fired and o.text_cmds.len != 0) {
                o.text_fired = true;
                for (o.text_cmds) |cmd| o.r.post(cmd) catch {};
                if (o.text_gate) |g| g.set(o.io);
            },
            .tool_started => if (!o.tool_fired and o.tool_cmds.len != 0) {
                o.tool_fired = true;
                for (o.tool_cmds) |cmd| o.r.post(cmd) catch {};
            },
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
        while (true) {
            try o.r.drainReceipts();
            if (o.acks.items.len >= want) break;
            o.mutex.lockUncancelable(o.io);
            defer o.mutex.unlock(o.io);
            while (!o.r.mail().receipts) try o.cond.waitTimeout(o.io, &o.mutex, .{ .deadline = until });
        }
        try std.testing.expectEqual(0, o.foreign_acks);
    }
};

const TestRig = struct {
    te: TestEnv,
    obs: FeedbackObserver,
    r: Runtime,

    fn init(rig: *TestRig, sid: []const u8, url: []const u8, cfg: struct {
        purpose: m.RunPurpose = .normal,
        interactive: bool = false,
        overlay: ?m.prompt_overlay.Overlay = null,
        limits: m.Limits = .{},
        role: m.Role = .agent,
    }) !void {
        const t = std.testing;
        rig.te = try TestEnv.init(t.allocator, t.io, sid);
        errdefer rig.te.deinit(t.allocator, t.io);
        rig.obs = .{ .a = t.allocator, .io = t.io, .owner = std.Thread.getCurrentId() };
        errdefer rig.obs.deinit();
        var opts = rig.te.options(url, sid, cfg.purpose);
        opts.interactive = cfg.interactive;
        opts.prompt_overlay = cfg.overlay;
        opts.limits = cfg.limits;
        opts.identity = .{ .role = cfg.role };
        rig.r = try Runtime.init(t.allocator, t.io, rig.te.session_dir, &rig.te.base, rig.te.cwd, opts, false, rig.obs.observer());
        rig.obs.r = &rig.r;
    }

    fn deinit(rig: *TestRig) void {
        rig.r.deinit();
        rig.obs.deinit();
        rig.te.deinit(std.testing.allocator, std.testing.io);
    }

    fn openRoot(rig: *const TestRig) !Io.Dir {
        return Runtime.feedback.openDataRoot(std.testing.io, rig.te.data_root_path, false);
    }
};

fn savedBinds(a: A, data_root: Io.Dir) ![]const uf.BindRecord {
    const raw = try data_root.readFileAlloc(std.testing.io, "feedback/" ++ project_key ++ ".jsonl", a, .limited(64 * 1024));
    var binds: std.ArrayList(uf.BindRecord) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    while (lines.next()) |line| switch ((try uf.Envelope.decode(a, line)).payload) {
        .bind => |b| try binds.append(a, b),
        else => {},
    };
    return binds.items;
}

fn completedResponsesSse(a: A, model: []const u8, fp: ?[]const u8, items_json: []const u8) ![]u8 {
    if (fp) |f| return std.fmt.allocPrint(a, "data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"model\":\"{s}\",\"system_fingerprint\":\"{s}\",\"output\":[{s}],\"usage\":{{\"input_tokens\":5,\"output_tokens\":3}}}}}}\n\n", .{ model, f, items_json });
    return std.fmt.allocPrint(a, "data: {{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"model\":\"{s}\",\"output\":[{s}],\"usage\":{{\"input_tokens\":5,\"output_tokens\":3}}}}}}\n\n", .{ model, items_json });
}

fn assistantItem(a: A, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}", .{text});
}

fn bashCallItem(a: A, call_id: []const u8, cmd: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"{s}\",\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"{s}\\\"}}\"}}", .{ call_id, cmd });
}

fn expectProvenance(r: *const Runtime, turn: m.ModelTurn, purpose: m.RunPurpose, served: []const u8, fp: ?[]const u8, profile_hash: ?[]const u8) !void {
    const t = std.testing;
    try t.expectEqualStrings(r.currentRouteKey(), turn.route_key.?);
    try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
    try t.expectEqual(purpose, turn.run_purpose.?);
    try t.expectEqualStrings(served, turn.served_model.?);
    if (fp) |want| try t.expectEqualStrings(want, turn.system_fingerprint.?) else try t.expect(turn.system_fingerprint == null);
    if (profile_hash) |want| try t.expectEqualStrings(want, turn.profile_hash.?) else try t.expect(turn.profile_hash == null);
}

test "route.json is not written when the URL or the model contains a secret" {
    const t = std.testing;
    const secret = "fixture-route-secret";
    const Case = struct { url: []const u8, model: []const u8, saved: bool };
    for ([_]Case{
        .{ .url = "https://api.example.test/" ++ secret ++ "/v1", .model = "openai/gpt-test", .saved = false },
        .{ .url = "https://api.example.test/v1", .model = "openai/gpt-" ++ secret, .saved = false },
        .{ .url = "https://api.example.test/v1", .model = "openai/gpt-test", .saved = true },
    }) |case| {
        var te = try TestEnv.init(t.allocator, t.io, "sess-secret");
        defer te.deinit(t.allocator, t.io);
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var opts = te.options("https://api.example.test/v1/responses", "sess-secret", .normal);
        opts.link.key = secret;
        opts.base_url = case.url;
        opts.model = case.model;
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
        defer r.deinit();
        var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, true);
        defer data_dir.close(t.io);
        const route = try Runtime.feedback.readRoute(ar.allocator(), t.io, data_dir, r.currentRouteKey());
        try t.expectEqual(case.saved, route != null);
    }
}

test "init and install write route.json best-effort and track route_key changes" {
    const t = std.testing;
    var te = try TestEnv.init(t.allocator, t.io, "sess-route");
    defer te.deinit(t.allocator, t.io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var opts = te.options("https://api.example.test/v1/responses", "sess-route", .normal);
    opts.link.api = .{ .chat_completions = .kimi };
    opts.link.mode = .sse;
    opts.base_url = "https://api.example.test/v1";

    var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
    defer r.deinit();

    const rk1 = try a.dupe(u8, r.currentRouteKey());
    const expected_rk1 = try uf.routeKey(a, .{ .version = uf.schema_version, .normalized_base_url = "https://api.example.test/v1", .api = "chat_completions", .profile = "kimi", .wire_model = "gpt-test" });
    try t.expectEqualStrings(&expected_rk1, rk1);

    var data_dir = try Runtime.feedback.openDataRoot(t.io, te.data_root_path, false);
    defer data_dir.close(t.io);
    const desc1 = (try Runtime.feedback.readRoute(a, t.io, data_dir, rk1)).?;
    try t.expectEqualStrings("https://api.example.test/v1", desc1.normalized_base_url);
    try t.expectEqualStrings("chat_completions", desc1.api);
    try t.expectEqualStrings("kimi", desc1.profile.?);
    try t.expectEqualStrings("gpt-test", desc1.wire_model);

    // Effort-only install leaves route_key unchanged; model switch updates route_key and persists route.json.
    try r.install(.{ .model = "openai/gpt-test", .effort = .high });
    try t.expectEqualStrings(rk1, r.currentRouteKey());
    try r.install(.{ .model = "openai/gpt-next", .effort = .high });
    const rk2 = r.currentRouteKey();
    try t.expect(!std.mem.eql(u8, rk1, rk2));
    try t.expectEqualStrings("gpt-next", (try Runtime.feedback.readRoute(a, t.io, data_dir, rk2)).?.wire_model);

    // Unwritable data_root (a regular file) must NOT fail init.
    const bad_root = try std.fs.path.join(a, &.{ te.cwd, "not-a-dir" });
    try te.tmp.dir.writeFile(t.io, .{ .sub_path = "not-a-dir", .data = "x" });
    var bad_opts = te.options("https://api.example.test/v1/responses", "sess-route-bad", .normal);
    bad_opts.data_root = bad_root;
    const bad_sdir = try te.tmp.dir.createDirPathOpen(t.io, "bad_sess", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer bad_sdir.close(t.io);
    var r2 = try Runtime.init(t.allocator, t.io, bad_sdir, &te.base, te.cwd, bad_opts, false, .{});
    defer r2.deinit();
    try t.expectEqual(@as(usize, 64), r2.currentRouteKey().len);
}

test "complete, incomplete and interrupted ModelTurns carry provenance, profile_hash, reflected-secret stripping and single turn_end" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    const ov = try m.prompt_overlay.parse(a,
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"Keep build constraints.","evidence_refs":["fb-1"]}]}
    );
    const want_profile_hash = try m.prompt_overlay.profileHash(a, ov);

    // 1. Baseline complete turn omits profile_hash in JSONL; resume with AGENTS.md updates effective_prompt_hash
    //    without mutating session_init.prompt_hash and strips reflected API keys from system_fingerprint.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-complete");
        defer te.deinit(t.allocator, t.io);
        try te.tmp.dir.createDir(t.io, ".git", .default_dir);

        var orig_hash: [64]u8 = undefined;
        {
            var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(lb.url, "sess-complete", .eval), false, .{});
            defer r.deinit();
            @memcpy(&orig_hash, r.currentPromptHash());

            var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-test-2026-01", "fp_abc123", try assistantItem(a, "all good")) } });
            defer _ = peer.cancel(t.io) catch {};
            try r.run(.human, "say hi");
            try peer.await(t.io);

            const head = r.session.meta.head;
            const turn = (try r.session.tree().get(head)).kind.model_turn;
            try t.expectEqual(.completed, turn.status);
            try expectProvenance(&r, turn, .eval, "gpt-test-2026-01", "fp_abc123", null);
            try t.expect(std.mem.indexOf(u8, try te.session_dir.readFileAlloc(t.io, "session.jsonl", a, .limited(64 * 1024)), "profile_hash") == null);
            const te_ann = r.session.turnEnd(head).?;
            try t.expectEqual(head, te_ann.head);
            try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
            try t.expectEqual(m.StopReason.done, te_ann.stop_reason);
            try Store.verify(t.allocator, t.io, te.session_dir);
        }

        try te.tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "Always test offline.\n" });
        var r2 = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(lb.url, "sess-complete", .normal), true, .{});
        defer r2.deinit();
        try t.expect(!std.mem.eql(u8, &orig_hash, r2.currentPromptHash()));
        try t.expectEqualStrings(&orig_hash, &(try r2.session.tree().get(.root)).kind.session_init.prompt_hash.hex());

        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-test-srv", "prefix-sk-secret-fixture-key", try assistantItem(a, "ok")) } });
        defer _ = peer.cancel(t.io) catch {};
        try r2.run(.human, "check resume");
        try peer.await(t.io);
        try expectProvenance(&r2, (try r2.session.tree().get(r2.session.meta.head)).kind.model_turn, .normal, "gpt-test-srv", null, null);
    }

    // 2. Active overlay stamps profile_hash on complete turn (renders rule text, omits evidence_refs).
    {
        var rig: TestRig = undefined;
        try rig.init("sess-ov-done", lb.url, .{ .purpose = .eval, .overlay = ov });
        defer rig.deinit();
        try t.expect(std.mem.indexOf(u8, rig.r.prompt, "\nAdditional instructions:\n- Keep build constraints.\n") != null);
        try t.expect(std.mem.indexOf(u8, rig.r.prompt, "fb-1") == null);

        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-ov-srv", "fp_ov_1", try assistantItem(a, "ok")) } });
        defer _ = peer.cancel(t.io) catch {};
        try rig.r.run(.human, "hi");
        try peer.await(t.io);
        const turn = (try rig.r.session.tree().get(rig.r.session.meta.head)).kind.model_turn;
        try t.expectEqual(.completed, turn.status);
        try expectProvenance(&rig.r, turn, .eval, "gpt-ov-srv", "fp_ov_1", &want_profile_hash);
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }

    // 3. Incomplete turn (stream drops after metadata + delta) stamps profile_hash + turn_end(.error).
    {
        var rig: TestRig = undefined;
        try rig.init("sess-incomplete", lb.url, .{ .purpose = .rsi, .overlay = ov });
        defer rig.deinit();

        const partial_sse =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-partial-srv\",\"system_fingerprint\":\"fp_partial_9\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"halfway\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = partial_sse } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.ProviderFailed, rig.r.run(.human, "cut mid stream"));
        try peer.await(t.io);

        const head = rig.r.session.meta.head;
        const turn = (try rig.r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.incomplete, turn.status);
        try t.expectEqualStrings("halfway", turn.assistant_text);
        try expectProvenance(&rig.r, turn, .rsi, "gpt-partial-srv", "fp_partial_9", &want_profile_hash);
        const te_ann = rig.r.session.turnEnd(head).?;
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try t.expectEqual(m.StopReason.@"error", te_ann.stop_reason);
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }

    // 4. Interrupted turn (interactive cancel mid-stream) stamps profile_hash + turn_end(.cancelled).
    {
        var rig: TestRig = undefined;
        try rig.init("sess-interrupted", lb.url, .{ .purpose = .eval, .interactive = true, .overlay = ov });
        defer rig.deinit();
        rig.obs.arm(&.{.cancel}, &.{}, null);

        var gate: Io.Event = .unset;
        const chunk1 =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r2\",\"model\":\"gpt-int-srv\",\"system_fingerprint\":\"fp_int_7\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial answer\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = chunk1, .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        try t.expectError(error.Canceled, rig.r.run(.human, "stop me"));
        gate.set(t.io);
        peer.await(t.io) catch {};

        const head = rig.r.session.meta.head;
        const turn = (try rig.r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.interrupted, turn.status);
        try t.expectEqualStrings("partial answer", turn.assistant_text);
        try expectProvenance(&rig.r, turn, .eval, "gpt-int-srv", "fp_int_7", &want_profile_hash);
        const te_ann = rig.r.session.turnEnd(head).?;
        try t.expectEqual(head, te_ann.head);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try t.expectEqual(m.StopReason.cancelled, te_ann.stop_reason);
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }
}

test "multi-batch turn emits turn_end once; limit and post-tool stream drop record distinct stop reasons" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);

    // 1. Multi-batch: tool call batch 1 + final answer batch 2 -> turn_end ONLY on final head.
    {
        var rig: TestRig = undefined;
        try rig.init("sess-multi", lb.url, .{});
        defer rig.deinit();

        const scripts = [_]PeerScript{
            .{ .body = try completedResponsesSse(a, "gpt-test", "fp1", try bashCallItem(a, "call-1", "printf ok")) },
            .{ .body = try completedResponsesSse(a, "gpt-test", "fp1", try assistantItem(a, "finished")) },
        };
        var peer = try t.io.concurrent(serveScripts, .{ &lb.listener, a, &scripts });
        defer _ = peer.cancel(t.io) catch {};
        try rig.r.run(.human, "run tool then answer");
        try peer.await(t.io);

        try t.expectEqual(@as(usize, 1), rig.r.session.turn_ends.count());
        try t.expectEqual(m.StopReason.done, rig.r.session.turnEnd(rig.r.session.meta.head).?.stop_reason);
        try t.expect(rig.r.session.ends.items.len >= 3);
        try t.expect(!rig.r.session.hasTurnEnd(rig.r.session.ends.items[rig.r.session.ends.items.len - 2]));
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }

    // 2. Hard turn limit hit after batch 1 commits -> turn_end on batch 1 with .turn_limit.
    {
        var rig: TestRig = undefined;
        try rig.init("sess-limit", lb.url, .{ .limits = .{ .max_turns = 1, .hard = true } });
        defer rig.deinit();

        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-test", null, try bashCallItem(a, "call-lim", "printf ok")) } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.LimitReached, rig.r.run(.human, "hit limit"));
        try peer.await(t.io);

        const head = rig.r.session.meta.head;
        try t.expect(head != .root);
        const te_ann = rig.r.session.turnEnd(head).?;
        try t.expectEqual(m.StopReason.turn_limit, te_ann.stop_reason);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }

    // 3. Stream dropped after tool call -> turn_end(.stream_dropped_after_tool) with incomplete provenance.
    {
        var rig: TestRig = undefined;
        try rig.init("sess-drop-after-tool", lb.url, .{});
        defer rig.deinit();

        const scripts = [_]PeerScript{
            .{ .body = try completedResponsesSse(a, "gpt-test", "fp_b1", try bashCallItem(a, "call-drop-1", "printf ok")) },
            .{ .body = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r-drop\",\"model\":\"gpt-drop-srv\",\"system_fingerprint\":\"fp_drop_2\"}}\n\n" ++
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"cut off\"}\n\n" },
        };
        var peer = try t.io.concurrent(serveScripts, .{ &lb.listener, a, &scripts });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.ProviderFailed, rig.r.run(.human, "run tool then drop"));
        try peer.await(t.io);

        const head = rig.r.session.meta.head;
        const turn = (try rig.r.session.tree().get(head)).kind.model_turn;
        try t.expectEqual(.incomplete, turn.status);
        try expectProvenance(&rig.r, turn, .normal, "gpt-drop-srv", "fp_drop_2", null);
        const te_ann = rig.r.session.turnEnd(head).?;
        try t.expectEqual(m.StopReason.stream_dropped_after_tool, te_ann.stop_reason);
        try t.expectEqual(uf.TurnOrigin.human, te_ann.origin);
        try Store.verify(t.allocator, t.io, rig.te.session_dir);
    }
}

test "idle implicit, explicit, host, validation and feedbackTargets ordering rules" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var rig: TestRig = undefined;
    try rig.init("sess-idle", "http://127.0.0.1:9/responses", .{});
    defer rig.deinit();
    const r = &rig.r;

    // Empty session: feedbackTargets lists [.session, .host]; implicit feedback targets .session.
    const empty_targets = try r.feedbackTargets(a);
    try t.expectEqual(@as(usize, 2), empty_targets.len);
    try t.expectEqual(uf.TargetType.session, empty_targets[0].target_type);
    try t.expectEqual(uf.TargetType.host, empty_targets[1].target_type);

    try r.post(.{ .feedback = .{ .id = "fb-empty", .rating = .up, .acceptance = .accepted, .note = "empty session ok" } });
    try r.drainCommands();
    try rig.obs.waitAcks(1, 5000);
    try t.expect(rig.obs.acks.items[0].saved and !rig.obs.acks.items[0].deduplicated);
    try t.expectEqual(uf.BindState.bound, rig.obs.acks.items[0].binding.?);

    // Commit a published task with user prompt, model_turn, and tool_exec.
    const g1 = try r.session.begin(a, .human);
    try r.session.markIntent(g1, .{ .call_id = "call-a", .command = "echo a", .cwd = rig.te.cwd });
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
    try Turn.reportCommit(r, c1);
    const prompt_id = @backingInt(c1.head) - 2;
    const turn_id = @backingInt(c1.head) - 1;
    const tool_id = @backingInt(c1.head);

    const big_note: [1025]u8 = @splat('x');
    const valid = [_]Runtime.FeedbackInput{
        .{ .id = "fb-ep", .rating = .down, .kind = .prompt, .note = "missed flag" },
        .{ .id = "fb-mt", .rating = .down, .node_id = turn_id, .target_type = .model_turn },
        .{ .id = "fb-tc", .rating = .down, .node_id = tool_id, .target_type = .tool_call, .call_id = "call-a" },
        .{ .id = "fb-host", .rating = .down, .kind = .hanu_bug, .target_type = .host, .note = "ui flicker" },
    };
    const refusals = [_]struct { input: Runtime.FeedbackInput, err: []const u8 }{
        .{ .input = .{ .id = "fb-bad-acc", .rating = .up, .node_id = tool_id, .acceptance = .accepted }, .err = "AcceptanceRequiresTaskTarget" },
        .{ .input = .{ .id = "fb-bad-kind", .rating = .down, .node_id = tool_id, .target_type = .model_turn }, .err = "InvalidTarget" },
        .{ .input = .{ .id = "fb-bad-cid", .rating = .down, .node_id = tool_id, .target_type = .tool_call, .call_id = "wrong" }, .err = "CallIdMismatch" },
        .{ .input = .{ .id = "fb-missing", .rating = .down, .node_id = 999 }, .err = "TargetNotFound" },
        .{ .input = .{ .id = "fb-big", .rating = .note, .note = &big_note }, .err = "NoteTooLarge" },
    };
    for (valid) |in| try r.post(.{ .feedback = in });
    for (refusals) |ref| try r.post(.{ .feedback = ref.input });
    try r.drainCommands();
    try rig.obs.waitAcks(1 + valid.len + refusals.len, 5000);
    // Validation refusals are synchronous and do not count as writer failures.
    try t.expectEqualDeep(Runtime.FlushSummary{}, r.flushFeedback(5000));

    var by_id = std.StringHashMap(AckRec).init(a);
    for (rig.obs.acks.items) |rec| try by_id.put(rec.id, rec);
    for (refusals) |ref| try t.expectEqualStrings(ref.err, by_id.get(ref.input.id.?).?.err.?);

    var data_dir = try rig.openRoot();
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

    // Commit a second episode and verify feedbackTargets orders newest episode -> older -> ... -> .session, .host.
    _ = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "second task" } },
        .{ .model_turn = .{ .assistant_text = "all done" } },
    }, 200);
    const targets = try r.feedbackTargets(a);
    try t.expect(targets.len >= 6);
    try t.expectEqual(uf.TargetType.episode, targets[0].target_type);
    try t.expectEqualStrings("second task", targets[0].label);
    try t.expect(!targets[0].live);
    try t.expectEqual(uf.TargetType.episode, targets[1].target_type);
    try t.expectEqualStrings("fix build", targets[1].label);
    try t.expectEqual(uf.TargetType.session, targets[targets.len - 2].target_type);
    try t.expectEqual(uf.TargetType.host, targets[targets.len - 1].target_type);
}

test "runtime, read-only targeting and signals agree on task starts and recorded ends" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const sid = "sess-boundaries";
    var rig: TestRig = undefined;
    try rig.init(sid, "http://127.0.0.1:9/responses", .{});
    defer rig.deinit();
    const r = &rig.r;

    const g = try r.session.begin(a, .human);
    try r.session.markIntent(g, .{ .call_id = "tool", .command = "true", .cwd = rig.te.cwd });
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
    const sv = try Runtime.inventory.peek(a, t.io, rig.te.session_dir);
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
    try rig.obs.waitAcks(invalid.len, 5000);
    for (rig.obs.acks.items) |ack| try t.expectEqualStrings("InvalidTarget", ack.err.?);
    for ([_]Runtime.FeedbackInput{
        .{ .id = "idle", .rating = .up },
        .{ .id = "explicit", .rating = .up, .target_type = .episode, .node_id = 1 },
        .{ .id = "infer", .rating = .up, .node_id = 1 },
        .{ .id = "picker", .rating = .up, .start_node = picked.start_node, .end_node = picked.end_node },
    }) |in| try r.post(.{ .feedback = in });
    try r.drainCommands();
    try rig.obs.waitAcks(invalid.len + 4, 5000);
    const root = try rig.openRoot();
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

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-live-bind", lb.url, .{});
    defer rig.deinit();

    var gate: Io.Event = .unset;
    rig.obs.arm(
        &.{ .feedback_targets, .{ .feedback = .{ .id = "fb-live-ep", .rating = .down, .note = "mid stream" } } },
        &.{ .feedback_targets, .{ .feedback = .{ .id = "fb-live-call", .rating = .down, .kind = .project, .note = "slow cmd" } } },
        &gate,
    );

    // Pause feedback writer during the turn to prove FIFO ordering (pending before bind) under backpressure.
    var writer_gate: Io.Event = .unset;
    rig.r.feedback_writer.test_pause = &writer_gate;

    const chunk1 =
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r-live\",\"model\":\"gpt-live-srv\",\"system_fingerprint\":\"fp_live_1\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"thinking...\"}\n\n";
    const scripts = [_]PeerScript{
        .{ .body = chunk1, .gate = &gate, .tail = try completedResponsesSse(a, "gpt-live-srv", "fp_live_1", try bashCallItem(a, "call-live-1", "sleep 0.15; printf hi")) },
        .{ .body = try completedResponsesSse(a, "gpt-live-srv", "fp_live_1", try assistantItem(a, "done now")) },
    };
    var peer = try t.io.concurrent(serveScripts, .{ &lb.listener, a, &scripts });
    defer {
        gate.set(t.io);
        writer_gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }

    try rig.r.run(.human, "run and observe");
    try peer.await(t.io);

    writer_gate.set(t.io);
    try t.expectEqualDeep(Runtime.FlushSummary{}, rig.r.flushFeedback(5000));
    try rig.obs.waitAcks(2, 5000);
    for (rig.obs.acks.items) |rec| {
        try t.expect(rec.saved);
        try t.expectEqual(uf.BindState.pending, rec.binding.?);
    }

    try t.expect(rig.obs.target_snapshots >= 2 and rig.obs.last_first_live);
    try t.expectEqual(uf.TargetType.tool_call, rig.obs.last_first_type.?);
    try t.expectEqualStrings("call-live-1", rig.obs.last_first_call_id.?);

    var data_dir = try rig.openRoot();
    defer data_dir.close(t.io);
    const raw = try data_dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "feedback/{s}.jsonl", .{project_key}), a, .limited(64 * 1024));
    var lines_it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    var ep_fb: ?usize = null;
    var ep_bind: ?usize = null;
    var call_fb: ?usize = null;
    var call_bind: ?usize = null;
    var idx: usize = 0;
    while (lines_it.next()) |line| : (idx += 1) {
        switch ((try uf.Envelope.decode(a, line)).payload) {
            .feedback => |fb| {
                if (std.mem.eql(u8, fb.id, "fb-live-ep")) ep_fb = idx;
                if (std.mem.eql(u8, fb.id, "fb-live-call")) call_fb = idx;
            },
            .bind => |b| {
                if (std.mem.eql(u8, b.fb_id, "fb-live-ep")) ep_bind = idx;
                if (std.mem.eql(u8, b.fb_id, "fb-live-call")) call_bind = idx;
            },
            .resolution => {},
        }
    }
    try t.expect(ep_fb.? < ep_bind.? and call_fb.? < call_bind.?);

    const ep_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-live-ep")).?;
    try t.expectEqual(uf.BindState.bound, ep_show.entry.binding);
    try t.expectEqual(uf.TargetType.episode, ep_show.entry.folded.target.type);
    try t.expect(ep_show.entry.folded.target.start_node != null and ep_show.entry.folded.target.end_node != null);
    try t.expectEqualStrings(&rig.r.run_id, ep_show.entry.folded.target.run_id.?);
    try t.expectEqual(@as(u64, 1), ep_show.entry.folded.target.turn_seq.?);
    try t.expectEqualStrings("fp_live_1", ep_show.entry.provenance.system_fingerprint.?);

    const call_show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-live-call")).?;
    try t.expectEqual(uf.BindState.bound, call_show.entry.binding);
    try t.expectEqual(uf.TargetType.tool_call, call_show.entry.folded.target.type);
    try t.expect(call_show.entry.folded.target.node_id != null);
    try t.expectEqualStrings("call-live-1", call_show.entry.folded.target.call_id.?);
    try t.expectEqualStrings("gpt-live-srv", call_show.entry.provenance.served_model.?);
}

test "the owner delivers a writer's acknowledgment during the turn, and losing it does not stop the turn" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-ack-owner", lb.url, .{});
    defer rig.deinit();

    // The answer ends only after the acknowledgment arrived.
    var gate: Io.Event = .unset;
    rig.obs.arm(&.{.{ .feedback = .{ .id = "fb-owner", .rating = .up } }}, &.{}, null);
    rig.obs.ack_gate = &gate;
    rig.obs.ack_error = error.WriteFailed;
    const body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n";
    const tail = try completedResponsesSse(a, "gpt-test", null, try assistantItem(a, "done"));
    var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = body, .gate = &gate, .tail = tail } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }
    const Release = struct {
        fn run(g: *Io.Event) bool {
            g.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
                g.set(std.testing.io);
                return false;
            };
            return true;
        }
    };
    var release = try t.io.concurrent(Release.run, .{&gate});
    defer _ = release.await(t.io);
    try rig.r.run(.human, "ack me");
    try t.expect(release.await(t.io));
    try t.expectEqual(1, rig.obs.acks.items.len);
    try t.expect(rig.obs.acks.items[0].saved);
    try t.expectEqual(0, rig.obs.foreign_acks);
}

test "undelivered receipts count towards the submission limit, and teardown releases every one" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const capacity = @import("feedback.zig").queue_cap;
    var rig: TestRig = undefined;
    try rig.init("sess-receipts", "http://127.0.0.1:9/responses", .{});
    defer rig.deinit();
    const w = &rig.r.feedback_writer;

    // pollControls handles commands like a turn does, without delivering receipts.
    for (0..capacity) |i| try rig.r.post(.{ .feedback = .{ .id = try a.print("fb-{d}", .{i}), .rating = .up } });
    try rig.r.pollControls();
    {
        w.mutex.lockUncancelable(t.io);
        defer w.mutex.unlock(t.io);
        while (w.count != 0 or w.busy) try w.cond.waitTimeout(t.io, &w.mutex, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    }
    try t.expectEqual(0, rig.obs.acks.items.len);
    try rig.r.post(.{ .feedback = .{ .id = "fb-over", .rating = .up } });
    try rig.r.pollControls();
    try t.expectEqual(1, rig.obs.acks.items.len);
    try t.expectEqualStrings("FeedbackQueueFull", rig.obs.acks.items[0].err.?);

    try rig.r.drainReceipts();
    try t.expectEqual(1 + capacity, rig.obs.acks.items.len);
    for ([_][]const u8{ "fb-last-1", "fb-last-2", "fb-last-3" }) |id| try rig.r.post(.{ .feedback = .{ .id = id, .rating = .up } });
    try rig.r.pollControls();
    // The testing allocator reports any receipt that a cancelled report leaves behind.
    rig.obs.ack_error = error.Canceled;
    rig.r.shutdownFeedback();
    try t.expectEqual(1 + capacity + 3, rig.obs.acks.items.len);
    try t.expectEqualStrings("fb-last-3", rig.obs.acks.items[capacity + 3].id);
}

test "a feedback error during a turn is a refusal; cancellation and out of memory still end the turn" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const Fault = struct {
        r: *Runtime,
        gate: *Io.Event,
        fail: anyerror,
        refusals: usize = 0,
        posted: bool = false,

        fn receive(ptr: *anyopaque, e: Runtime.Report) !void {
            const f: *@This() = @ptrCast(@alignCast(ptr));
            switch (e) {
                .text => if (!f.posted) {
                    f.posted = true;
                    try f.r.post(.feedback_targets);
                    // The note is invalid, so its refusal comes from the owner during the turn.
                    try f.r.post(.{ .feedback = .{ .id = "fb-fault", .rating = .down, .note = "a\x00b" } });
                },
                .feedback_ack => |ack| {
                    try std.testing.expect(!ack.saved);
                    return f.fail;
                },
                .diagnostic => |text| {
                    try std.testing.expectEqualStrings(@errorName(f.fail), text);
                    f.refusals += 1;
                    // The answer ends only after both errors had their chance to stop the turn.
                    if (f.refusals == 2) f.gate.set(std.testing.io);
                    return error.WriteFailed;
                },
                else => {},
            }
        }

        fn targets(ptr: *anyopaque, _: []const Runtime.FeedbackTargetChoice) !void {
            const f: *@This() = @ptrCast(@alignCast(ptr));
            return f.fail;
        }
    };

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    // TaskUnavailable is also an ordinary command's refusal, whose report may fail the turn.
    for ([_]anyerror{ error.WriteFailed, error.TaskUnavailable, error.Canceled, error.OutOfMemory }, 0..) |fail, i| {
        var rig: TestRig = undefined;
        try rig.init(try a.print("sess-fault-{d}", .{i}), lb.url, .{});
        defer rig.deinit();
        var gate: Io.Event = .unset;
        var fault: Fault = .{ .r = &rig.r, .gate = &gate, .fail = fail };
        rig.r.observer = .{ .ptr = &fault, .receive = Fault.receive, .feedback_targets = Fault.targets };
        const body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n";
        const tail = try completedResponsesSse(a, "gpt-test", null, try assistantItem(a, "still done"));
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = body, .gate = &gate, .tail = tail } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        if (fail != error.Canceled and fail != error.OutOfMemory) {
            try rig.r.run(.human, "keep going");
            try t.expectEqual(2, fault.refusals);
            try t.expect(rig.r.session.hasTurnEnd(rig.r.session.meta.head));
        } else {
            try t.expectError(fail, rig.r.run(.human, "keep going"));
            try t.expectEqual(0, fault.refusals);
        }
    }
}

test "mid-run feedback binds to the turn a cancel publishes; failure or rewind leaves it unbound" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-unbound", lb.url, .{});
    defer rig.deinit();
    const r = &rig.r;

    // Pre-commit an earlier turn so session.meta.head is non-root (proves none of these cases guess old_head).
    const prev = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "prior task" } },
        .{ .model_turn = .{ .assistant_text = "prior answer" } },
    }, 10);
    try Turn.reportCommit(r, prev);
    var old_head = r.session.meta.head;
    try t.expect(old_head != .root);

    // 1. Cancel during non-interactive streaming -> bound to the interrupted turn, which gets the turn_end.
    {
        rig.obs.arm(&.{ .{ .feedback = .{ .id = "fb-cancel-stream", .rating = .down, .note = "aborting" } }, .cancel }, &.{}, null);
        var gate: Io.Event = .unset;
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"will cancel\"}\n\n", .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        try t.expectError(error.Canceled, r.run(.human, "second task"));
        gate.set(t.io);
        peer.await(t.io) catch {};
        try t.expect(!r.session.hasTurnEnd(old_head));
        try t.expect(r.session.hasTurnEnd(r.session.meta.head));
    }
    const stream_head = r.session.meta.head;

    // 2. Cancel during running Bash call -> tool_call feedback binds to the cancelled result.
    {
        rig.obs.arm(&.{}, &.{ .{ .feedback = .{ .id = "fb-cancel-tool", .rating = .down, .note = "cancel cmd" } }, .cancel }, null);
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-test", null, try bashCallItem(a, "call-abort", "sleep 5")) } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.Canceled, r.run(.human, "run sleeping bash"));
        try peer.await(t.io);
        try t.expect(r.session.hasTurnEnd(r.session.meta.head));
    }
    old_head = r.session.meta.head;
    const ends = r.session.turn_ends.count();

    // 3. Provider HTTP 500 failure without publication -> unbound(turn_failed), head unchanged.
    {
        rig.obs.arm(&.{}, &.{}, null);
        var entered: Io.Event = .unset;
        var gate: Io.Event = .unset;
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .status = .internal_server_error, .entered = &entered, .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        var poster = try t.io.concurrent(struct {
            fn run(rt: *Runtime, ready: *Io.Event, release: *Io.Event) void {
                ready.wait(std.testing.io) catch return;
                rt.post(.{ .feedback = .{ .id = "fb-500", .rating = .down, .note = "slow fail" } }) catch {};
                std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
                release.set(std.testing.io);
            }
        }.run, .{ r, &entered, &gate });
        defer poster.await(t.io);

        try t.expectError(error.ProviderFailed, r.run(.human, "will 500"));
        try peer.await(t.io);
        try t.expectEqual(old_head, r.session.meta.head);
        try t.expectEqual(ends, r.session.turn_ends.count());
    }

    // 4. Mid-turn rewind to .root -> unbound(reconciled), head rewound, no turn_end.
    {
        rig.obs.arm(&.{ .{ .feedback = .{ .id = "fb-rewind", .rating = .down, .note = "rewinding" } }, .{ .rewind = .root } }, &.{}, null);
        var gate: Io.Event = .unset;
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"streaming\"}\n\n", .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        try t.expectError(error.Canceled, r.run(.human, "rewind me"));
        gate.set(t.io);
        peer.await(t.io) catch {};
        try t.expectEqual(m.NodeId.root, r.session.meta.head);
        try t.expectEqual(ends, r.session.turn_ends.count());
    }

    try t.expectEqualDeep(Runtime.FlushSummary{}, r.flushFeedback(5000));
    var data_dir = try rig.openRoot();
    defer data_dir.close(t.io);
    for ([_]struct { []const u8, m.NodeId, ?[]const u8 }{
        .{ "fb-cancel-stream", stream_head, null },
        .{ "fb-cancel-tool", old_head, "call-abort" },
    }) |c| {
        const s = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, c[0])).?;
        try t.expectEqual(uf.BindState.bound, s.entry.binding);
        const target = s.entry.folded.target;
        try t.expectEqual(@backingInt(c[1]), target.node_id orelse target.end_node.?);
        if (c[2]) |cid| try t.expectEqualStrings(cid, target.call_id.?);
    }
    for ([_]struct { id: []const u8, reason: []const u8 }{
        .{ .id = "fb-500", .reason = "turn_failed" },
        .{ .id = "fb-rewind", .reason = "reconciled" },
    }) |c| {
        const s = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, c.id)).?;
        try t.expectEqual(uf.BindState.unbound, s.entry.binding);
        try t.expect(s.entry.folded.target.node_id == null and s.entry.folded.target.start_node == null and s.entry.folded.target.end_node == null);
        try t.expectEqualStrings(c.reason, s.entry.folded.latest_bind.?.reason.?);
    }
}

test "bounded async FIFO writer enforces cap 32 and flushFeedback reports timeout unsaved count" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // The one in flight counts towards the limit too.
    const capacity = @import("feedback.zig").queue_cap;
    try t.expectEqual(@as(usize, 32), capacity);
    {
        var rig: TestRig = undefined;
        try rig.init("sess-cap", "http://127.0.0.1:9/responses", .{});
        defer rig.deinit();

        var pause: Io.Event = .unset;
        defer pause.set(t.io);
        var entered: Io.Event = .unset;
        rig.r.feedback_writer.test_pause = &pause;
        rig.r.feedback_writer.test_entered = &entered;

        try rig.r.post(.{ .feedback = .{ .id = "fb-00", .rating = .up } });
        try rig.r.drainCommands();
        try entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

        for (1..capacity) |i| try rig.r.post(.{ .feedback = .{ .id = try a.print("fb-{d:0>2}", .{i}), .rating = .up } });
        try rig.r.post(.{ .feedback = .{ .id = "fb-overflow", .rating = .down } });
        try rig.r.drainCommands();

        // Overflow ack arrived immediately even while writer is paused.
        try rig.obs.waitAcks(1, 5000);
        try t.expectEqualStrings("fb-overflow", rig.obs.acks.items[0].id);
        try t.expect(!rig.obs.acks.items[0].saved);
        try t.expectEqualStrings("FeedbackQueueFull", rig.obs.acks.items[0].err.?);

        pause.set(t.io);
        try t.expectEqualDeep(Runtime.FlushSummary{ .failed = 1 }, rig.r.flushFeedback(5000));
        try rig.obs.waitAcks(capacity + 1, 5000);
        for (rig.obs.acks.items[1..], 0..) |ack, i| {
            try t.expect(ack.saved);
            try t.expectEqualStrings(try a.print("fb-{d:0>2}", .{i}), ack.id);
        }
    }

    // After timeout only the in-flight job may finish, even if unblocked before deinit().
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-timeout");
        defer te.deinit(t.allocator, t.io);
        var obs: FeedbackObserver = .{ .a = t.allocator, .io = t.io, .owner = std.Thread.getCurrentId() };
        defer obs.deinit();
        {
            var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options("http://127.0.0.1:9/responses", "sess-timeout", .normal), false, obs.observer());
            defer r.deinit();
            obs.r = &r;

            var pause: Io.Event = .unset;
            defer pause.set(t.io);
            var entered: Io.Event = .unset;
            r.feedback_writer.test_pause = &pause;
            r.feedback_writer.test_entered = &entered;

            for ([_][]const u8{ "fb-slow-1", "fb-slow-2", "fb-slow-3" }) |id| try r.post(.{ .feedback = .{ .id = id, .rating = .up } });
            try r.drainCommands();
            try entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

            try t.expectEqualDeep(Runtime.FlushSummary{ .unsaved = 3 }, r.flushFeedback(25));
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
    try q.post(t.io, t.allocator, .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = .cancel } });
}

test "autonomous background wake emits turn_end with origin = .auto" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-auto-turn-end", lb.url, .{ .interactive = true, .role = .advisor });
    defer rig.deinit();
    const r = &rig.r;

    // Publish an initial human turn + settled background_result so canAutoWake() is true.
    const c0 = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "start bg" } },
        .{ .model_turn = .{ .assistant_text = "watching" } },
    }, 10);
    r.armed = true;
    const g1 = try r.session.begin(a, .human);
    const bg_id = try a.print("bg-{d}-1-1", .{@backingInt(g1.epoch)});
    try r.session.markIntent(g1, .{ .call_id = "c-bg", .command = "true", .cwd = rig.te.cwd });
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
        .result = .{ .id = bg_id, .origin_head = c1.head, .branch_ref = &m.BlobHash.of(r.session.meta.branch).hex(), .status = .exited, .exit_code = 0, .duration_ms = 5, .observed_bytes = 0, .saved_bytes = 0, .archive = null, .log_incomplete = false },
    }});
    // Without an annotation the trailing background batch still isn't part of the human task.
    try t.expectEqual(@backingInt(c1.head), (try r.feedbackTargets(a))[0].end_node.?);
    const snapshot = try Runtime.inventory.peek(a, t.io, rig.te.session_dir);
    const latest = try Runtime.feedback.resolvePublishedTarget(a, &snapshot, project_key, r.opts.session_id, null);
    try t.expectEqual(@backingInt(c0.head) - 1, latest.start_node.?);
    try t.expectEqual(@backingInt(c1.head), latest.end_node.?);
    r.pending_wake = .{ .control = r.control_generation, .head = r.session.meta.head, .last_id = m.BlobHash.of(bg_id) };

    var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = try completedResponsesSse(a, "gpt-auto-srv", "fp_auto", try assistantItem(a, "handled bg")) } });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.background, null);
    try peer.await(t.io);

    const head = r.session.meta.head;
    const te_ann = r.session.turnEnd(head).?;
    try t.expectEqual(head, te_ann.head);
    try t.expectEqual(uf.TurnOrigin.auto, te_ann.origin);
    try t.expectEqual(m.StopReason.done, te_ann.stop_reason);
    try Store.verify(t.allocator, t.io, rig.te.session_dir);
}

test "mid-run idempotent retry emits one bind and conflicting ID does not suppress original bind" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-mid-conflict", lb.url, .{});
    defer rig.deinit();

    var gate: Io.Event = .unset;
    rig.obs.arm(&.{
        .{ .feedback = .{ .id = "fb-mid-id", .rating = .down, .note = "first" } },
        .{ .feedback = .{ .id = "fb-mid-id", .rating = .down, .note = "first" } },
        .{ .feedback = .{ .id = "fb-mid-id", .rating = .up, .note = "conflict" } },
    }, &.{}, &gate);

    const tail1 = try completedResponsesSse(a, "gpt-mid-srv", "fp_mid", try assistantItem(a, "done"));
    var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n", .gate = &gate, .tail = tail1 } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }
    try rig.r.run(.human, "run task");
    try peer.await(t.io);

    try t.expectEqualDeep(Runtime.FlushSummary{ .failed = 1 }, rig.r.flushFeedback(5000));
    try rig.obs.waitAcks(3, 5000);
    try t.expect(rig.obs.acks.items[0].saved and !rig.obs.acks.items[0].deduplicated);
    try t.expect(rig.obs.acks.items[1].saved and rig.obs.acks.items[1].deduplicated);
    try t.expect(!rig.obs.acks.items[2].saved);
    try t.expectEqualStrings("ConflictingSubmissionId", rig.obs.acks.items[2].err.?);

    var data_dir = try rig.openRoot();
    defer data_dir.close(t.io);
    const raw = try data_dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "feedback/{s}.jsonl", .{project_key}), a, .limited(64 * 1024));
    var binds: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, raw, "\n"), '\n');
    while (it.next()) |line| {
        const env = try uf.Envelope.decode(a, line);
        if (env.payload == .bind and std.mem.eql(u8, env.payload.bind.fb_id, "fb-mid-id")) binds += 1;
    }
    try t.expectEqual(@as(usize, 1), binds);

    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-mid-id")).?;
    try t.expectEqual(uf.BindState.bound, show.entry.binding);
    try t.expect(show.entry.folded.target.start_node != null and show.entry.folded.target.end_node != null);
}

test "feedback refused for a reused ID in later turns leaves the original on its own turn" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-reused-id", lb.url, .{});
    defer rig.deinit();

    // Turn 2 publishes and writes a `bound`; the rewind in turn 3 writes an `unbound`.
    for ([_][]const u8{ "first", "second", "third" }, 0..) |note, i| {
        const cmd: Mail.Command = .{ .feedback = .{ .id = "fb-reused", .rating = .down, .note = note } };
        var gate: Io.Event = .unset;
        rig.obs.arm(if (i == 2) &.{ cmd, .{ .rewind = .root } } else &.{cmd}, &.{}, if (i == 2) null else &gate);
        const tail = try completedResponsesSse(a, "gpt-test", "fp1", try assistantItem(a, "done"));
        var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n", .gate = &gate, .tail = tail } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }
        if (i == 2) {
            try t.expectError(error.Canceled, rig.r.run(.human, "run task"));
        } else {
            try rig.r.run(.human, "run task");
            try peer.await(t.io);
        }
    }
    try t.expectEqualDeep(Runtime.FlushSummary{ .failed = 2 }, rig.r.flushFeedback(5000));
    try rig.obs.waitAcks(3, 5000);
    try t.expect(rig.obs.acks.items[0].saved);
    for (rig.obs.acks.items[1..]) |ack| try t.expectEqualStrings("ConflictingSubmissionId", ack.err.?);

    var data_dir = try rig.openRoot();
    defer data_dir.close(t.io);
    try t.expectEqual(3, (try savedBinds(a, data_dir)).len);
    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-reused")).?;
    try t.expectEqualStrings("first", show.entry.folded.feedback.note.?);
    try t.expectEqual(uf.BindState.bound, show.entry.binding);
    try t.expectEqual(@as(?u64, 1), show.entry.folded.target.turn_seq);
}

test "identical feedback repeated after part of the turn was committed keeps the first target" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-repeat", lb.url, .{});
    defer rig.deinit();

    // Saved while the command runs, then repeated while the second response streams.
    const cmd: Mail.Command = .{ .feedback = .{ .id = "fb-repeat", .rating = .down, .target_type = .episode } };
    var gate: Io.Event = .unset;
    rig.obs.arm(&.{cmd}, &.{cmd}, &gate);
    const scripts = [_]PeerScript{
        .{ .body = try completedResponsesSse(a, "gpt-test", null, try bashCallItem(a, "call-1", "sleep 0.15; printf hi")) },
        .{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n", .gate = &gate, .tail = try completedResponsesSse(a, "gpt-test", null, try assistantItem(a, "done")) },
    };
    var peer = try t.io.concurrent(serveScripts, .{ &lb.listener, a, &scripts });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }
    try rig.r.run(.human, "run task");
    try peer.await(t.io);
    try t.expectEqualDeep(Runtime.FlushSummary{}, rig.r.flushFeedback(5000));
    try rig.obs.waitAcks(2, 5000);
    try t.expect(rig.obs.acks.items[1].deduplicated);

    var data_dir = try rig.openRoot();
    defer data_dir.close(t.io);
    const binds = try savedBinds(a, data_dir);
    try t.expectEqual(2, binds.len);
    try t.expect(!binds[0].target.?.eql(binds[1].target.?));
    const show = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-repeat")).?;
    try t.expectEqual(uf.BindState.bound, show.entry.binding);
    try t.expectEqualDeep(binds[0].target.?, show.entry.folded.target);
}

test "corrupt active feedback log fails write ack and skips orphan bind" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var lb = try Loopback.init(a, t.io);
    defer lb.deinit(t.io);
    var rig: TestRig = undefined;
    try rig.init("sess-corrupt-fb", lb.url, .{});
    defer rig.deinit();

    // Seed a corrupt newline-terminated active feedback log (0600 inside 0700 feedback/).
    {
        var data_dir = try Runtime.feedback.openDataRoot(t.io, rig.te.data_root_path, true);
        defer data_dir.close(t.io);
        const fb_dir = try data_dir.createDirPathOpen(t.io, "feedback", .{ .permissions = .fromMode(0o700) });
        defer fb_dir.close(t.io);
        const f = try fb_dir.createFile(t.io, try std.fmt.allocPrint(a, "{s}.jsonl", .{project_key}), .{ .permissions = .fromMode(0o600) });
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "{not-valid-envelope}\n", 0);
    }

    var gate: Io.Event = .unset;
    rig.obs.arm(&.{.{ .feedback = .{ .id = "fb-corrupt", .rating = .down, .note = "won't save" } }}, &.{}, &gate);
    const tail1 = try completedResponsesSse(a, "gpt-test", "fp1", try assistantItem(a, "done"));
    var peer = try t.io.concurrent(serveScript, .{ &lb.listener, a, PeerScript{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"working\"}\n\n", .gate = &gate, .tail = tail1 } });
    defer {
        gate.set(t.io);
        _ = peer.cancel(t.io) catch {};
    }
    try rig.r.run(.human, "run task");
    try peer.await(t.io);

    // Only the feedback write failed; follow-up bind was skipped cleanly via failed_ids.
    try t.expectEqualDeep(Runtime.FlushSummary{ .failed = 1 }, rig.r.flushFeedback(5000));
    try rig.obs.waitAcks(1, 5000);
    try t.expect(!rig.obs.acks.items[0].saved);
    try t.expectEqualStrings("CorruptFeedbackLog", rig.obs.acks.items[0].err.?);
}

test "flushFeedback drains queued mailbox feedback on shutdown and counts mailbox items on zero timeout" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // 1. Queued mailbox feedback posted without drainCommands is persisted by flushFeedback(2000).
    {
        var rig: TestRig = undefined;
        try rig.init("sess-mail-flush", "http://127.0.0.1:9/responses", .{});
        defer rig.deinit();

        try rig.r.post(.{ .feedback = .{ .id = "fb-mail-1", .rating = .up, .note = "posted right before exit" } });
        try t.expectEqualDeep(Runtime.FlushSummary{}, rig.r.flushFeedback(2000));
        try rig.obs.waitAcks(1, 5000);
        try t.expect(rig.obs.acks.items[0].saved and std.mem.eql(u8, "fb-mail-1", rig.obs.acks.items[0].id));

        var data_dir = try rig.openRoot();
        defer data_dir.close(t.io);
        const shown = (try Runtime.feedback.show(t.allocator, a, t.io, data_dir, project_key, "fb-mail-1")).?;
        try t.expectEqual(uf.BindState.bound, shown.entry.binding);
        try t.expectEqualStrings("posted right before exit", shown.entry.folded.feedback.note.?);
    }

    // 2. Zero-timeout flush reports undrained mailbox feedback as unsaved without blocking.
    {
        var rig: TestRig = undefined;
        try rig.init("sess-mail-zero", "http://127.0.0.1:9/responses", .{});
        defer rig.deinit();

        try rig.r.post(.{ .feedback = .{ .id = "fb-mail-zero", .rating = .down, .note = "not drained" } });
        try t.expectEqualDeep(Runtime.FlushSummary{ .unsaved = 1 }, rig.r.flushFeedback(0));
    }
}
