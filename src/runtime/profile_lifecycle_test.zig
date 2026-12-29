//! Exercise the runtime owner against real bindings, journals and loopback requests.
const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const Runtime = @import("engine.zig");
const fixture = @import("test_fixture.zig");
const profiles = Store.model_profile;
const t = std.testing;
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const project = fixture.project_key;
const global = profiles.schema.global_scope;
const other = "openai/gpt-next";
const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
const empty: m.prompt_overlay.Overlay = .{ .role = .agent, .base_prompt_version = m.prompt.base_prompt_version };

fn rule(comptime id: Text, comptime text: Text) m.prompt_overlay.Overlay {
    var ov = empty;
    ov.rules = &.{.{ .id = id, .text = text }};
    return ov;
}

const Case = struct {
    env: fixture.TestEnv,
    root: Io.Dir,
    arena: std.heap.ArenaAllocator,
    opts: Runtime.Options,

    fn init(listener: ?*const Io.net.Server) !Case {
        const sid = "profile-lifecycle";
        var env = try fixture.TestEnv.init(t.allocator, t.io, sid);
        errdefer env.deinit(t.allocator, t.io);
        // Do not inherit the repository instructions through .zig-cache/tmp.
        try env.tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "" });
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        errdefer arena.deinit();
        const port = if (listener) |l| l.socket.address.getPort() else 9;
        const url = try arena.allocator().print("http://127.0.0.1:{d}/responses", .{port});
        var opts = env.options(url, sid, .normal);
        opts.link.mode = .ws;
        opts.link.idle_timeout_ms = 3000;
        return .{
            .env = env,
            .opts = opts,
            .arena = arena,
            .root = try Store.feedback.openDataRoot(t.io, env.data_root_path, false),
        };
    }

    fn deinit(c: *Case) void {
        c.root.close(t.io);
        c.arena.deinit();
        c.env.deinit(t.allocator, t.io);
    }

    fn start(c: *Case, resuming: bool) !Runtime {
        return Runtime.init(t.allocator, t.io, c.env.session_dir, &c.env.base, c.env.cwd, c.opts, resuming, .{});
    }

    fn route(c: *Case, model: Text) ![64]u8 {
        var opts = c.opts;
        opts.model = model;
        return m.user_feedback.routeKey(c.arena.allocator(), Runtime.routeIdentity(opts));
    }

    fn promote(c: *Case, key: Text, scope: Text, ov: m.prompt_overlay.Overlay, prev: ?profiles.SwitchReceipt) !profiles.SwitchReceipt {
        return profiles.promote(t.allocator, c.arena.allocator(), t.io, c.root, .{
            .route_key = key,
            .scope = scope,
            .role = .agent,
            .overlay = ov,
            .expected_rev = if (prev) |b| b.rev else 0,
            .expected_profile_hash = if (prev) |b| b.profile_hash else null,
            .expected_scope = if (prev) |b| b.scope else null,
        });
    }
};

fn initHash(r: *Runtime) !m.BlobHash {
    return (try r.session.tree().get(.root)).kind.session_init.prompt_hash;
}

fn expectProfile(r: *Runtime, binding: profiles.SwitchReceipt, text: Text) !void {
    try t.expectEqualStrings(binding.route_key, r.currentRouteKey());
    try t.expectEqualStrings(binding.profile_hash.?, r.currentProfileHash().?);
    try t.expectEqualStrings(&m.BlobHash.of(r.prompt).hex(), r.currentPromptHash());
    try t.expect(std.mem.find(u8, r.prompt, text) != null);
}

const completed =
    \\{"type":"response.completed","response":{"id":"prefix","model":"served","system_fingerprint":"fp_example","status":"completed","output":[],"usage":{"input_tokens":4,"output_tokens":1}}}
;

fn runSse(r: *Runtime, listener: *Io.net.Server) !m.ModelTurn {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var peer = try t.io.concurrent(fixture.serveScript, .{ listener, arena.allocator(), fixture.PeerScript{ .body = "data: " ++ completed ++ "\n\n" } });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "hello");
    try peer.await(t.io);
    return (try r.session.tree().get(r.position().head)).kind.model_turn;
}

test "promoted empty rules preserve base bytes but stamp the profile on new turns" {
    var listener = try loopback.listen(t.io, .{});
    defer listener.deinit(t.io);
    var c = try Case.init(&listener);
    defer c.deinit();
    c.opts.link.mode = .sse;
    const base = blk: {
        var r = try c.start(false);
        defer r.deinit();
        try t.expect(r.profile_hash == null);
        break :blk try c.arena.allocator().dupe(u8, r.prompt);
    };
    const key = try c.route(c.opts.model);
    const b = try c.promote(&key, global, empty, null);
    var r = try c.start(true);
    defer r.deinit();
    try t.expectEqualStrings(base, r.prompt);
    try t.expectEqualStrings(&m.BlobHash.of(base).hex(), r.currentPromptHash());
    try t.expectEqualStrings(b.profile_hash.?, r.currentProfileHash().?);
    const turn = try runSse(&r, &listener);
    try t.expectEqualStrings(b.profile_hash.?, turn.profile_hash.?);
    try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
    try Store.verify(t.allocator, t.io, c.env.session_dir);
}

test "project override, pin-base and broken binding all block global inheritance" {
    var c = try Case.init(null);
    defer c.deinit();
    const a = c.arena.allocator();
    const key = try c.route(c.opts.model);
    const inherited = try c.promote(&key, global, rule("global", "GLOBAL_ONLY"), null);
    const base = blk: {
        var r = try c.start(false);
        defer r.deinit();
        try expectProfile(&r, inherited, "GLOBAL_ONLY");
        try r.install(.{ .model = other, .effort = .low });
        try t.expect(r.profile_hash == null);
        const local = try c.promote(&key, project, rule("local", "PROJECT_ONLY"), inherited);
        try r.install(.{ .model = c.opts.model, .effort = .low });
        try expectProfile(&r, local, "PROJECT_ONLY");
        try t.expect(std.mem.find(u8, r.prompt, "GLOBAL_ONLY") == null);
        _ = try profiles.pinBase(t.allocator, a, t.io, c.root, .{ .route_key = &key, .scope = project, .role = .agent });
        try r.install(.{ .model = other, .effort = .low });
        const base = try a.dupe(u8, r.prompt);
        try r.install(.{ .model = c.opts.model, .effort = .low });
        try t.expect(r.profile_hash == null);
        try t.expectEqualStrings(base, r.prompt);
        break :blk base;
    };

    const path = try a.print("models/{s}/bindings/{s}/agent.json", .{ &key, project });
    try c.root.writeFile(t.io, .{ .sub_path = path, .data = "{" });
    var r = try c.start(true);
    defer r.deinit();
    try t.expect(r.profile_hash == null);
    try t.expectEqualStrings(base, r.prompt);
    try r.install(.{ .model = other, .effort = .low });
    var prepared = try r.prepareSelection(.{ .model = c.opts.model, .effort = .high });
    defer r.finishSelection(&prepared);
    r.installPrepared(&prepared);
    try t.expect(prepared.instructions.?.warning != null);
    try t.expectEqualStrings(base, r.prompt);
    try t.expect(r.profile_hash == null);
}

test "explicit overlay stays pinned and failed preparation leaves every live setting intact" {
    var c = try Case.init(null);
    defer c.deinit();
    const a = c.arena.allocator();
    const key = try c.route(other);
    _ = try c.promote(&key, global, rule("stored", "STORED"), null);
    c.opts.prompt_overlay = rule("temporary", "TEMPORARY");
    var r = try c.start(false);
    defer r.deinit();
    const before = r.selection();
    const frozen = r.freezeProvenance();
    const budget = r.budget;
    const prompt = r.prompt;
    const choice: Runtime.Selection = .{ .model = other, .effort = .high, .context_window = 1234, .context_budget = 456, .max_tokens = 100, .price = .{ .input = 1, .output = 2 } };
    r.opts.prompt_overlay.?.role = .advisor;
    try t.expectError(error.OverlayRoleMismatch, r.install(choice));
    try t.expectEqualDeep(before, r.selection());
    try t.expectEqualDeep(frozen, r.freezeProvenance());
    try t.expectEqualDeep(budget, r.budget);
    try t.expectEqual(prompt.ptr, r.prompt.ptr);
    r.opts.prompt_overlay = c.opts.prompt_overlay;
    var prepared = try r.prepareSelection(choice);
    try t.expectEqualDeep(before, r.selection());
    r.installPrepared(&prepared);
    try t.expect((try Store.feedback.readRoute(a, t.io, c.root, &key)) == null);
    r.finishSelection(&prepared);
    try t.expect((try Store.feedback.readRoute(a, t.io, c.root, &key)) != null);
    try t.expectEqualDeep(choice, r.selection());
    try t.expectEqualStrings(&key, r.currentRouteKey());
    try t.expectEqualStrings(&frozen.profile_hash.?, r.currentProfileHash().?);
    try t.expectEqualStrings(&frozen.effective_prompt_hash, r.currentPromptHash());
    try t.expect(std.mem.find(u8, r.prompt, "TEMPORARY") != null);
}

const Frame = struct {
    reply: Text = completed,
    reconnect: bool = false,
    body: Text = "",

    fn json(frame: Frame, a: A) !std.json.ObjectMap {
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, frame.body, .{})).object;
    }
};

/// Keep each socket healthy until the client itself decides to replay.
fn serveWs(listener: *Io.net.Server, frames: []Frame) !void {
    var i: usize = 0;
    while (i < frames.len) {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in: [32768]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in);
        var writer = stream.writer(t.io, &out);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
        try writer.interface.flush();
        while (i < frames.len) {
            const frame = &frames[i];
            frame.body = try t.allocator.dupe(u8, (try socket.readSmallMessage()).data);
            try socket.writeMessage(frame.reply, .text);
            i += 1;
            if (i < frames.len and frames[i].reconnect) {
                try t.expectError(error.EndOfStream, reader.interface.takeByte());
                break;
            }
        }
    }
}

fn roundTrip(r: *Runtime, model: Text, b: profiles.SwitchReceipt) !void {
    try r.checkSelection();
    try r.install(.{ .model = other, .effort = .low });
    try expectProfile(r, b, "B_ONLY");
    try r.install(.{ .model = model, .effort = .medium });
    try t.expectEqualStrings("prefix", r.link.previous.?);
}

test "WS tracks rendered A across memory edits, unsent A B A, revisions and effort, then replays changed A" {
    var listener = try loopback.listen(t.io, .{});
    defer listener.deinit(t.io);
    var c = try Case.init(&listener);
    defer c.deinit();
    const a = c.arena.allocator();
    const key = try c.route(c.opts.model);
    const other_key = try c.route(other);
    const first = try c.promote(&key, global, rule("first", "A_ORIGINAL"), null);
    const b = try c.promote(&other_key, global, rule("other", "B_ONLY"), null);
    var r = try c.start(false);
    defer r.deinit();
    const original = try a.dupe(u8, r.prompt);
    const initial = try initHash(&r);
    try t.expectEqualStrings(&initial.hex(), r.currentPromptHash());
    var frames: [5]Frame = @splat(.{});
    frames[4].reconnect = true;
    defer for (frames) |frame| t.allocator.free(frame.body);
    var peer = try t.io.concurrent(serveWs, .{ &listener, &frames });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "first question");
    const seq = r.link.segment_seq;

    var entry: profiles.schema.MemoryEntry = .{
        .id = "note",
        .scope = project,
        .task_family = "edits",
        .hypothesis = "MEMORY_ONLY",
        .supporting_refs = &.{"feedback-1"},
        .contrary_refs = &.{},
        .supporting_projects = &.{project},
        .sample_count = 1,
        .confidence_rationale = "one example",
        .last_reviewed_ts_ms = 1,
    };
    for (0..3) |i| {
        if (i == 2) {
            _ = try profiles.obsoleteMemoryEntry(t.allocator, a, t.io, c.root, &key, entry.id);
        } else {
            if (i == 1) entry.hypothesis = "UPDATED_MEMORY_ONLY";
            _ = try profiles.upsertMemoryEntry(t.allocator, a, t.io, c.root, &key, entry);
        }
        // Force a fresh binding resolution, not just an inspection of cached bytes.
        try roundTrip(&r, c.opts.model, b);
        try expectProfile(&r, first, "A_ORIGINAL");
        try t.expectEqualStrings(original, r.prompt);
        try t.expectEqualStrings(&initial.hex(), r.currentPromptHash());
    }
    try r.run(.human, "after memory");

    // A changed rule ID changes the profile hash, not the rendered instructions.
    const same = try c.promote(&key, global, rule("renamed", "A_ORIGINAL"), first);
    try t.expect(same.rev > first.rev and !std.mem.eql(u8, same.profile_hash.?, first.profile_hash.?));
    try roundTrip(&r, c.opts.model, b);
    try expectProfile(&r, same, "A_ORIGINAL");
    try t.expectEqualStrings(original, r.prompt);
    try r.run(.human, "after revision");
    const recorded = (try r.session.tree().get(r.position().head)).kind.model_turn;
    try t.expectEqualStrings(same.profile_hash.?, recorded.profile_hash.?);

    const changed = try c.promote(&key, global, rule("renamed", "A_REPLACEMENT"), same);
    const ptr = r.prompt.ptr;
    try r.install(.{ .model = c.opts.model, .effort = .high });
    try t.expectEqual(ptr, r.prompt.ptr);
    try expectProfile(&r, same, "A_ORIGINAL");
    try r.run(.human, "after effort");
    try t.expectEqual(seq, r.link.segment_seq);
    try roundTrip(&r, c.opts.model, b);
    try expectProfile(&r, changed, "A_REPLACEMENT");
    try t.expect(!std.mem.eql(u8, &initial.hex(), r.currentPromptHash()));
    try t.expect(initial.eql(try initHash(&r)));
    try r.run(.human, "after replacement");
    try peer.await(t.io);
    try t.expectEqual(seq + 1, r.link.segment_seq);
    for (frames, 0..) |frame, i| {
        const wire = try frame.json(a);
        try t.expectEqualStrings(c.opts.wireModel(), wire.get("model").?.string);
        try t.expectEqualStrings(if (i == 4) r.prompt else original, wire.get("instructions").?.string);
        if (i == 0 or i == 4) {
            try t.expect(!wire.contains("previous_response_id"));
            try t.expect(std.mem.find(u8, frame.body, "first question") != null);
        } else {
            try t.expectEqualStrings("prefix", wire.get("previous_response_id").?.string);
        }
        if (i == 3) try t.expectEqualStrings("high", wire.get("reasoning").?.object.get("effort").?.string);
    }
}

test "promotion during retry stays pinned through tool continuation; resume uses new content and original start_dir" {
    const Hook = struct {
        c: *Case,
        first: profiles.SwitchReceipt,
        promoted: ?profiles.SwitchReceipt = null,

        fn receive(ptr: *anyopaque, report: Runtime.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (report == .retrying) self.promoted = try self.c.promote(self.first.route_key, global, rule("new", "AFTER_RESUME"), self.first);
        }
    };
    var listener = try loopback.listen(t.io, .{});
    defer listener.deinit(t.io);
    var c = try Case.init(&listener);
    defer c.deinit();
    c.opts.link.policy = .{ .initial_delay_ms = 0, .max_attempts = 2 };
    const a = c.arena.allocator();
    const key = try c.route(c.opts.model);
    const first = try c.promote(&key, global, rule("old", "PINNED"), null);
    var hook: Hook = .{ .c = &c, .first = first };
    var frames = [_]Frame{
        .{ .reply =
        \\{"type":"error","status":503,"error":{"code":"server_error"}}
        },
        .{ .reconnect = true, .reply =
        \\{"type":"response.completed","response":{"id":"tool","status":"completed","output":[{"type":"function_call","name":"bash","call_id":"cd","arguments":"{\"command\":\"cd data\"}"}],"usage":{"input_tokens":1,"output_tokens":1}}}
        },
        .{},
        .{ .reconnect = true },
    };
    defer for (frames) |frame| t.allocator.free(frame.body);
    var peer = try t.io.concurrent(serveWs, .{ &listener, &frames });
    defer _ = peer.cancel(t.io) catch {};
    const initial = blk: {
        var r = try c.start(false);
        defer r.deinit();
        r.observer = .{ .ptr = &hook, .receive = Hook.receive };
        try r.run(.human, "run a tool");
        try t.expect(hook.promoted != null);
        try expectProfile(&r, first, "PINNED");
        try t.expectEqualStrings(c.env.data_root_path, r.position().cwd);
        var turns: usize = 0;
        for (r.session.tree().nodes) |node| if (node.kind == .model_turn) {
            turns += 1;
            try t.expectEqualStrings(first.profile_hash.?, node.kind.model_turn.profile_hash.?);
            try t.expectEqualStrings(r.currentPromptHash(), node.kind.model_turn.effective_prompt_hash.?);
        };
        try t.expectEqual(2, turns);
        break :blk try initHash(&r);
    };
    var r = try Runtime.init(t.allocator, t.io, c.env.session_dir, &c.env.base, c.env.data_root_path, c.opts, true, .{});
    defer r.deinit();
    try expectProfile(&r, hook.promoted.?, "AFTER_RESUME");
    try t.expectEqualStrings(c.env.cwd, r.root_cwd);
    try t.expect(initial.eql(try initHash(&r)));
    const resumed = try a.dupe(u8, r.prompt);
    try r.install(.{ .model = other, .effort = .low });
    try r.install(.{ .model = c.opts.model, .effort = .medium });
    try t.expectEqualStrings(resumed, r.prompt);
    try r.run(.human, "resumed");
    try peer.await(t.io);
    const turn = (try r.session.tree().get(r.position().head)).kind.model_turn;
    try t.expectEqualStrings(hook.promoted.?.profile_hash.?, turn.profile_hash.?);
    for (frames[0..3]) |frame| {
        const wire = try frame.json(a);
        try t.expect(initial.eql(m.BlobHash.of(wire.get("instructions").?.string)));
    }
    const wire = try frames[3].json(a);
    try t.expectEqualStrings(resumed, wire.get("instructions").?.string);
    try t.expect(!wire.contains("previous_response_id"));
    try t.expect(std.mem.find(u8, frames[3].body, "run a tool") != null);
    try Store.verify(t.allocator, t.io, c.env.session_dir);
}

test "RSI off bypasses profile storage, omits journal metadata and refuses live feedback without a writer" {
    const Probe = struct {
        var opens: usize = 0;
        r: *Runtime,
        refused: bool = false,

        fn open(ctx: ?*anyopaque, dir: Io.Dir, name: Text, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (std.mem.eql(u8, name, "bindings") or std.mem.eql(u8, name, "profiles") or std.mem.eql(u8, name, "feedback")) opens += 1;
            return t.io.vtable.dirOpenDir(ctx, dir, name, opts);
        }

        fn receive(ptr: *anyopaque, report: Runtime.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (report) {
                .connecting => try self.r.post(.{ .feedback = .{ .id = "live-off", .rating = .down } }),
                .feedback_ack => |ack| {
                    try t.expect(self.r.active_turn != null and !self.refused);
                    try t.expectEqualStrings("live-off", ack.id);
                    try t.expect(!ack.saved);
                    try t.expectEqualStrings("RsiDisabled", ack.@"error".?);
                    self.refused = true;
                },
                else => {},
            }
        }
    };
    var listener = try loopback.listen(t.io, .{});
    defer listener.deinit(t.io);
    var c = try Case.init(&listener);
    defer c.deinit();
    const a = c.arena.allocator();
    c.opts.link.mode = .sse;
    c.opts.rsi_enabled = false;
    c.opts.prompt_overlay = empty;
    try t.expectError(error.RsiDisabled, c.start(false));
    c.opts.prompt_overlay = null;
    const key = try c.route(c.opts.model);
    const other_key = try c.route(other);
    for ([_]Text{ &key, &other_key }) |route| {
        _ = try c.promote(route, project, rule("inactive", "MUST_NOT_LOAD"), null);
    }
    var hooks = t.io.vtable.*;
    hooks.dirOpenDir = Probe.open;
    var io = t.io;
    io.vtable = &hooks;
    var r = try Runtime.init(t.allocator, io, c.env.session_dir, &c.env.base, c.env.cwd, c.opts, false, .{});
    defer r.deinit();
    const base = try m.prompt.build(a, c.env.cwd, Runtime.host_os, "bash", &.{}, .{ .mode = .unattended });
    try t.expectEqualStrings(base, r.prompt);
    try t.expect(r.profile_hash == null);
    try r.install(.{ .model = other, .effort = .high });
    try t.expectEqualStrings(base, r.prompt);
    try t.expect(r.profile_hash == null);
    var probe: Probe = .{ .r = &r };
    r.observer = .{ .ptr = &probe, .receive = Probe.receive };
    const turn = try runSse(&r, &listener);
    try t.expect(probe.refused);
    try t.expectEqualDeep(Runtime.FlushSummary{}, r.flushFeedback(100));
    try t.expect(r.feedback_writer.worker == null and r.pending_feedback.items.len == 0);
    try t.expectEqual(0, Probe.opens);
    try t.expectError(error.FileNotFound, c.root.access(t.io, "feedback", .{}));
    try t.expect((try Store.feedback.readRoute(a, t.io, c.root, &key)) == null);
    try t.expect((try Store.feedback.readRoute(a, t.io, c.root, &other_key)) == null);
    try t.expect(!r.session.hasTurnEnd(r.position().head));
    const bytes = try c.env.session_dir.readFileAlloc(t.io, "session.jsonl", a, .limited(64 * 1024));
    try t.expect(std.mem.find(u8, bytes, "\"turn_end\"") == null);
    inline for (.{ "route_key", "effective_prompt_hash", "run_purpose", "profile_hash", "served_model", "system_fingerprint" }) |field| {
        try t.expect(@field(turn, field) == null);
        try t.expect(std.mem.find(u8, bytes, "\"" ++ field ++ "\"") == null);
    }
    try Store.verify(t.allocator, t.io, c.env.session_dir);
}

test "crash residue does not activate a prepared profile; incompatible published revision warns and falls back" {
    var c = try Case.init(null);
    defer c.deinit();
    const a = c.arena.allocator();
    const key = try c.route(c.opts.model);
    const first = try c.promote(&key, global, rule("old", "STILL_ACTIVE"), null);
    // Model a newer binary that staged a valid profile for a different base version.
    var newer = rule("new", "INCOMPATIBLE");
    newer.base_prompt_version += 1;
    const hash = try m.prompt_overlay.profileHash(a, newer);
    const dir = try c.root.createDirPathOpen(t.io, try a.print("models/{s}/profiles/{s}", .{ &key, &hash }), Store.fs.create_dirs);
    defer dir.close(t.io);
    try Store.fs.create(t.io, dir, "profile.json", try std.json.Stringify.valueAlloc(a, newer, .{}));
    try Store.fs.create(t.io, dir, "manifest.json", try profiles.schema.encode(a, profiles.schema.ProfileManifest{
        .profile_hash = &hash,
        .base_prompt_version = newer.base_prompt_version,
        .role = .agent,
        .created_ts_ms = 42,
    }));
    const intent: profiles.schema.SwitchIntent = .{
        .op_id = "crash",
        .action = .promote,
        .route_key = &key,
        .scope = global,
        .role = .agent,
        .prev_rev = first.rev,
        .prev_kind = first.kind,
        .prev_profile_hash = first.profile_hash,
        .rev = first.rev + 1,
        .kind = .profile,
        .profile_hash = &hash,
        .ts_ms = 42,
    };
    const bindings = try c.root.openDir(t.io, try a.print("models/{s}/bindings/global", .{&key}), .{ .iterate = true });
    defer bindings.close(t.io);
    try Store.fs.create(t.io, bindings, "agent.intent.json", try profiles.schema.encode(a, intent));
    {
        var r = try c.start(false);
        defer r.deinit();
        try expectProfile(&r, first, "STILL_ACTIVE");
        try bindings.access(t.io, "agent.intent.json", .{});
    }
    // Crash after the binding rename, before the history append. Readers must
    // honor the new activation without repairing it or silently using the old one.
    try Store.fs.atomic(t.io, bindings, "agent.json", try profiles.schema.encode(a, intent.binding()));
    var r = try c.start(true);
    defer r.deinit();
    try t.expect(r.profile_hash == null);
    try t.expect(std.mem.find(u8, r.prompt, "Additional instructions:") == null);
    try bindings.access(t.io, "agent.intent.json", .{});
    try r.install(.{ .model = other, .effort = .medium });
    var prepared = try r.prepareSelection(.{ .model = c.opts.model, .effort = .medium });
    r.installPrepared(&prepared);
    defer r.finishSelection(&prepared);
    try t.expect(std.mem.find(u8, prepared.instructions.?.warning.?, "IncompatibleOverlayVersion") != null);
    try t.expect(r.profile_hash == null);
    try t.expectEqual(1, (try profiles.readHistory(t.allocator, a, t.io, c.root, &key)).len);
    _ = try profiles.pinBase(t.allocator, a, t.io, c.root, .{ .route_key = &key, .scope = global, .role = .agent });
    try t.expectEqual(3, (try profiles.readHistory(t.allocator, a, t.io, c.root, &key)).len);
    try t.expectError(error.FileNotFound, bindings.access(t.io, "agent.intent.json", .{}));
}
