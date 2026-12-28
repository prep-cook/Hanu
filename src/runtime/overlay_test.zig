//! Runtime L2 tests for Phase 3 temporary prompt overlays and `ModelTurn.profile_hash`.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const provider = @import("hanu_provider");
const Runtime = @import("engine.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const project_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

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
            .run_purpose = .eval,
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
    body: []const u8,
    gate: ?*Io.Event = null,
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
    script.gate.?.wait(t.io) catch return;
}

test "Runtime records profile_hash on complete, incomplete and interrupted turns, and keeps empty overlay prompt byte-identical" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});

    const ov = try m.prompt_overlay.parse(a,
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"Keep build constraints.","evidence_refs":["fb-1"]}]}
    );
    const want_profile_hash = try m.prompt_overlay.profileHash(a, ov);
    const empty_ov = try m.prompt_overlay.parse(a,
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[]}
    );
    const empty_profile_hash = try m.prompt_overlay.profileHash(a, empty_ov);

    // 1. Baseline vs empty overlay vs active overlay in the same launch cwd.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-base");
        defer te.deinit(t.allocator, t.io);
        const sdir_empty = try te.tmp.dir.createDirPathOpen(t.io, "sess_empty", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer sdir_empty.close(t.io);
        const sdir_ov = try te.tmp.dir.createDirPathOpen(t.io, "sess_ov", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer sdir_ov.close(t.io);

        var r_base = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-base"), false, .{});
        defer r_base.deinit();
        var empty_opts = te.options(url, "sess-empty");
        empty_opts.prompt_overlay = empty_ov;
        var r_empty = try Runtime.init(t.allocator, t.io, sdir_empty, &te.base, te.cwd, empty_opts, false, .{});
        defer r_empty.deinit();
        var ov_opts = te.options(url, "sess-ov");
        ov_opts.prompt_overlay = ov;
        var r_ov = try Runtime.init(t.allocator, t.io, sdir_ov, &te.base, te.cwd, ov_opts, false, .{});
        defer r_ov.deinit();

        // Empty overlay produces byte-identical prompt & effective_prompt_hash to baseline, while setting profile_hash.
        try t.expectEqualStrings(r_base.prompt, r_empty.prompt);
        try t.expectEqualStrings(r_base.currentPromptHash(), r_empty.currentPromptHash());
        try t.expectEqual(@as(?[]const u8, null), r_base.currentProfileHash());
        try t.expectEqualStrings(&empty_profile_hash, r_empty.currentProfileHash().?);

        // Active overlay changes prompt & effective_prompt_hash, includes rule text, excludes evidence_refs.
        try t.expect(!std.mem.eql(u8, r_base.currentPromptHash(), r_ov.currentPromptHash()));
        try t.expect(std.mem.indexOf(u8, r_ov.prompt, "\nAdditional instructions:\n- Keep build constraints.\n") != null);
        try t.expect(std.mem.indexOf(u8, r_ov.prompt, "fb-1") == null);
        try t.expectEqualStrings(&m.BlobHash.of(r_ov.prompt).hex(), r_ov.currentPromptHash());
        try t.expectEqualStrings(&want_profile_hash, r_ov.currentProfileHash().?);

        // Complete turn on baseline omits profile_hash; complete turn on active overlay records profile_hash.
        const sse =
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"gpt-srv\",\"system_fingerprint\":\"fp_1\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":4,\"output_tokens\":2}}}\n\n";
        var p1 = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = sse } });
        defer _ = p1.cancel(t.io) catch {};
        try r_base.run(.human, "hi");
        try p1.await(t.io);
        const base_turn = (try r_base.session.tree().get(r_base.session.meta.head)).kind.model_turn;
        try t.expectEqual(@as(?[]const u8, null), base_turn.profile_hash);
        const base_journal = try te.session_dir.readFileAlloc(t.io, "session.jsonl", a, .limited(64 * 1024));
        try t.expect(std.mem.indexOf(u8, base_journal, "profile_hash") == null);
        try Store.verify(t.allocator, t.io, te.session_dir);

        var p2 = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = sse } });
        defer _ = p2.cancel(t.io) catch {};
        try r_ov.run(.human, "hi");
        try p2.await(t.io);
        const ov_turn = (try r_ov.session.tree().get(r_ov.session.meta.head)).kind.model_turn;
        try t.expectEqualStrings(&want_profile_hash, ov_turn.profile_hash.?);
        try t.expectEqualStrings(r_ov.currentPromptHash(), ov_turn.effective_prompt_hash.?);
        try Store.verify(t.allocator, t.io, sdir_ov);
    }

    // 2. Incomplete turn records profile_hash.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-ov-inc");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-ov-inc");
        opts.prompt_overlay = ov;
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{});
        defer r.deinit();

        const partial =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-srv\",\"system_fingerprint\":\"fp_p\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"half\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = partial } });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.ProviderFailed, r.run(.human, "cut"));
        try peer.await(t.io);

        const turn = (try r.session.tree().get(r.session.meta.head)).kind.model_turn;
        try t.expectEqual(.incomplete, turn.status);
        try t.expectEqualStrings(&want_profile_hash, turn.profile_hash.?);
        try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }

    // 3. Interrupted turn (interactive cancel mid-stream) records profile_hash.
    {
        var te = try TestEnv.init(t.allocator, t.io, "sess-ov-int");
        defer te.deinit(t.allocator, t.io);
        var opts = te.options(url, "sess-ov-int");
        opts.interactive = true;
        opts.prompt_overlay = ov;

        const Hook = struct {
            r: *Runtime = undefined,
            cancelled: bool = false,
            fn receive(ptr: *anyopaque, report: Runtime.Report) !void {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (report == .text and !self.cancelled) {
                    self.cancelled = true;
                    try self.r.post(.cancel);
                }
            }
        };
        var hook: Hook = .{};
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, false, .{
            .ptr = &hook,
            .receive = Hook.receive,
        });
        defer r.deinit();
        hook.r = &r;

        var gate: Io.Event = .unset;
        const chunk1 =
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r2\",\"model\":\"gpt-srv\",\"system_fingerprint\":\"fp_i\"}}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n";
        var peer = try t.io.concurrent(serveScript, .{ &listener, a, PeerScript{ .body = chunk1, .gate = &gate } });
        defer {
            gate.set(t.io);
            _ = peer.cancel(t.io) catch {};
        }

        try t.expectError(error.Canceled, r.run(.human, "stop"));
        gate.set(t.io);
        peer.await(t.io) catch {};

        const turn = (try r.session.tree().get(r.session.meta.head)).kind.model_turn;
        try t.expectEqual(.interrupted, turn.status);
        try t.expectEqualStrings(&want_profile_hash, turn.profile_hash.?);
        try t.expectEqualStrings(r.currentPromptHash(), turn.effective_prompt_hash.?);
        try Store.verify(t.allocator, t.io, te.session_dir);
    }
}

test "Runtime resume updates effective_prompt_hash without mutating session_init.prompt_hash and defensively checks compatibility" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var te = try TestEnv.init(t.allocator, t.io, "sess-res");
    defer te.deinit(t.allocator, t.io);
    const url = "http://127.0.0.1:9/responses";

    // Create baseline session without overlay.
    var orig_init_hash: m.BlobHash = undefined;
    var base_effective_hash: [64]u8 = undefined;
    {
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, te.options(url, "sess-res"), false, .{});
        defer r.deinit();
        orig_init_hash = (try r.session.tree().get(.root)).kind.session_init.prompt_hash;
        @memcpy(&base_effective_hash, r.currentPromptHash());
    }

    // Resume with an active overlay: effective_prompt_hash changes, session_init.prompt_hash stays unchanged.
    const ov = try m.prompt_overlay.parse(a,
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r-res","text":"Resume rule."}]}
    );
    {
        var opts = te.options(url, "sess-res");
        opts.prompt_overlay = ov;
        var r = try Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, opts, true, .{});
        defer r.deinit();
        const after_init_hash = (try r.session.tree().get(.root)).kind.session_init.prompt_hash;
        try t.expect(orig_init_hash.eql(after_init_hash));
        try t.expect(!std.mem.eql(u8, &base_effective_hash, r.currentPromptHash()));
        try t.expectEqualStrings(&m.BlobHash.of(r.prompt).hex(), r.currentPromptHash());
        try t.expectEqualStrings(&(try m.prompt_overlay.profileHash(a, ov)), r.currentProfileHash().?);
    }

    // Defensively reject incompatible base_prompt_version and role mismatch in Runtime.init.
    const bad_ver = try m.prompt_overlay.parse(a, "{\"version\":1,\"base_prompt_version\":99,\"role\":\"agent\",\"rules\":[]}");
    var bad_ver_opts = te.options(url, "sess-res");
    bad_ver_opts.prompt_overlay = bad_ver;
    try t.expectError(error.IncompatibleOverlayVersion, Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, bad_ver_opts, true, .{}));

    const bad_role = try m.prompt_overlay.parse(a, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}");
    var bad_role_opts = te.options(url, "sess-res");
    bad_role_opts.prompt_overlay = bad_role;
    try t.expectError(error.OverlayRoleMismatch, Runtime.init(t.allocator, t.io, te.session_dir, &te.base, te.cwd, bad_role_opts, true, .{}));
}
