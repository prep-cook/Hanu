const std = @import("std");
const t = std.testing;
const Io = std.Io;
const m = @import("hanu_model");
const S = @import("session.zig");
const p = S.model_profile;
const schema = m.model_profile;
const route = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const project = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
const model_path = "models/" ++ route;
const project_binding = model_path ++ "/bindings/" ++ project ++ "/agent.json";
const initial: p.PromoteRequest = .{
    .route_key = route,
    .scope = "global",
    .role = .agent,
    .receipt_id = "passed-1",
    .overlay = .{ .base_prompt_version = m.prompt.base_prompt_version, .role = .agent, .rules = &.{.{ .id = "a", .text = "Check constraints." }} },
};

test "profile inspection creates nothing; stale approvals fail and inherited promotion counts locally" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = tmp.dir;
    const base = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(base.overlay == null and base.warning == null and base.binding == null);
    try t.expect(try p.readMemory(a, t.io, root, route) == null);
    try t.expect(try p.readObservations(a, t.io, root, route) == null);
    try t.expectEqual(0, (try p.readHistory(t.allocator, a, t.io, root, route)).len);
    try t.expectEqual(0, (try p.listModelSummaries(t.allocator, a, t.io, root)).len);
    try t.expectError(error.FileNotFound, root.statFile(t.io, "models", .{}));
    var req = initial;
    req.scope = "../project";
    try t.expectError(error.InvalidScope, p.promote(t.allocator, a, t.io, root, req));
    const first = try p.promote(t.allocator, a, t.io, root, initial);
    try t.expectEqual(1, first.rev);
    const inherited = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expectEqualDeep(first, inherited.binding.?);
    try t.expectEqualDeep(initial.overlay, inherited.overlay.?);
    try t.expect((try p.resolveActive(t.allocator, a, t.io, root, route, project, .advisor)).binding == null);
    try t.expectError(error.StaleBaseline, p.promote(t.allocator, a, t.io, root, initial));
    req.scope = project;
    req.expected_rev = 1;
    req.expected_scope = "global";
    req.expected_profile_hash = project;
    try t.expectError(error.StaleBaseline, p.promote(t.allocator, a, t.io, root, req));
    req.expected_profile_hash = first.profile_hash;
    req.expected_rev = 2;
    try t.expectError(error.StaleBaseline, p.promote(t.allocator, a, t.io, root, req));
    req.expected_rev = 1;
    req.overlay.rules = &.{.{ .id = "a", .text = "Check constraints.", .evidence_refs = &.{"fb-2"} }};
    const local = try p.promote(t.allocator, a, t.io, root, req);
    try t.expectEqual(1, local.rev);
    try t.expectEqualStrings(first.profile_hash.?, local.profile_hash.?);
    const resolved = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expectEqualStrings(project, resolved.binding.?.scope);
    // Identical content with new evidence must not replace either immutable file.
    try t.expectEqualDeep(initial.overlay, resolved.overlay.?);
    try t.expectError(error.StaleBaseline, p.promote(t.allocator, a, t.io, root, req));
    try t.expectEqualDeep(first, (try p.readBinding(a, t.io, root, route, "global", .agent)).?);
    try t.expectEqual(2, (try p.readHistory(t.allocator, a, t.io, root, route)).len);
}

test "project base pin and corruption both stop inheritance, only corruption warns" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = tmp.dir;
    _ = try p.promote(t.allocator, a, t.io, root, initial);
    _ = try p.pinBase(t.allocator, a, t.io, root, .{ .route_key = route, .scope = project, .role = .agent });
    const pin = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(pin.overlay == null and pin.warning == null and pin.binding.?.kind == .base);
    try S.fs.atomic(t.io, root, project_binding, "{bad");
    const broken = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(broken.warning != null and broken.overlay == null);
    try root.deleteFile(t.io, project_binding);
    try root.symLink(t.io, "../global/agent.json", project_binding, .{});
    const unsafe = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(unsafe.warning != null and unsafe.overlay == null);
}

test "revert selects an earlier activation of this scope, preserves history and verifies digest" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = tmp.dir;
    const first = try p.promote(t.allocator, a, t.io, root, initial);
    _ = try p.pinBase(t.allocator, a, t.io, root, .{ .route_key = route, .scope = "global", .role = .agent });
    const req: p.RevertRequest = .{ .route_key = route, .scope = "global", .role = .agent, .target_rev = 1 };
    const back = try p.revert(t.allocator, a, t.io, root, req);
    try t.expectEqual(3, back.rev);
    try t.expectEqual(1, back.reverted_from_rev.?);
    try t.expectEqualStrings(first.profile_hash.?, back.profile_hash.?);
    const events = try p.readHistory(t.allocator, a, t.io, root, route);
    try t.expectEqual(3, events.len);
    try t.expectEqual(1, events[2].revert.target_rev.?);
    try t.expect(try p.loadRevision(t.allocator, a, t.io, root, route, project, .agent, 1) == null);
    const path = try a.print(model_path ++ "/profiles/{s}/profile.json", .{first.profile_hash.?});
    var tampered = initial.overlay;
    tampered.rules = &.{};
    try S.fs.atomic(t.io, root, path, try std.json.Stringify.valueAlloc(a, tampered, .{}));
    const broken = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(broken.warning != null and broken.overlay == null);
    try t.expectError(error.ProfileHashMismatch, p.revert(t.allocator, a, t.io, root, req));
    try t.expectEqual(3, (try p.readBinding(a, t.io, root, route, "global", .agent)).?.rev);
}

test "memory edits are sorted, bounded, sourced and inert; observations rebuild separately" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = tmp.dir;
    var item: schema.MemoryEntry = .{
        .id = "b",
        .scope = "global",
        .task_family = "review",
        .hypothesis = "Check edges.",
        .supporting_refs = &.{"fb-1"},
        .contrary_refs = &.{},
        .supporting_projects = &.{ project, project },
        .sample_count = 2,
        .confidence_rationale = "two samples",
        .last_reviewed_ts_ms = 12,
    };
    try t.expectError(error.InsufficientProjectSupport, p.upsertMemoryEntry(t.allocator, a, t.io, root, route, item));
    item.supporting_projects = &.{ project, route };
    _ = try p.upsertMemoryEntry(t.allocator, a, t.io, root, route, item);
    item.id = "a";
    const sorted = try p.upsertMemoryEntry(t.allocator, a, t.io, root, route, item);
    try t.expectEqualStrings("a", sorted.entries[0].id);
    _ = try p.obsoleteMemoryEntry(t.allocator, a, t.io, root, route, "a");
    _ = try p.setRoutingSummary(t.allocator, a, t.io, root, route, "Check edge cases");
    const huge = try a.alloc(u8, schema.max_memory_bytes);
    @memset(huge, 'x');
    try t.expectError(error.MemoryTooLarge, p.setRoutingSummary(t.allocator, a, t.io, root, route, huge));
    const memory = (try p.readMemory(a, t.io, root, route)).?;
    try t.expectEqual(.obsolete, memory.entries[0].status);
    try t.expectEqualStrings("Check edge cases", memory.routing_summary.?);
    try t.expect((try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent)).binding == null);
    const obs = try p.rebuildObservations(t.allocator, a, t.io, root, route, .{});
    try t.expectEqual(0, obs.everyday_episodes);
    try t.expectEqualDeep(obs, (try p.readObservations(a, t.io, root, route)).?);
    const summary = (try p.listModelSummaries(t.allocator, a, t.io, root))[0];
    try t.expectEqual(1, summary.active_entries);
    try t.expectEqual(1, summary.obsolete_entries);
    const events = try p.readHistory(t.allocator, a, t.io, root, route);
    try t.expectEqual(4, events.len);
    try t.expectEqual(.routing_summary, events[3].memory_update.action);
}

test "an intact revision from a different base version cannot be activated or reverted to" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = tmp.dir;
    var prior = initial.overlay;
    prior.base_prompt_version += 1;
    const hash = try m.prompt_overlay.profileHash(a, prior);
    const dir = try root.createDirPathOpen(t.io, try a.print(model_path ++ "/profiles/{s}", .{&hash}), S.fs.create_dirs);
    defer dir.close(t.io);
    try S.fs.create(t.io, dir, "profile.json", try std.json.Stringify.valueAlloc(a, prior, .{}));
    try S.fs.create(t.io, dir, "manifest.json", try schema.encode(a, schema.ProfileManifest{
        .profile_hash = &hash,
        .role = .agent,
        .base_prompt_version = prior.base_prompt_version,
        .created_ts_ms = 1,
    }));
    const old: schema.SwitchIntent = .{
        .op_id = "prior",
        .action = .promote,
        .route_key = route,
        .scope = "global",
        .role = .agent,
        .rev = 1,
        .prev_rev = 0,
        .kind = .profile,
        .profile_hash = &hash,
        .ts_ms = 1,
    };
    const bindings = try root.createDirPathOpen(t.io, model_path ++ "/bindings/global", S.fs.create_dirs);
    defer bindings.close(t.io);
    try S.fs.create(t.io, bindings, "agent.json", try schema.encode(a, old.binding()));
    const line = try schema.HistoryEnvelope.encode(a, old.event());
    try S.fs.create(t.io, root, model_path ++ "/history.000001.jsonl", try a.print("{s}\n", .{line}));
    const bad = try p.resolveActive(t.allocator, a, t.io, root, route, project, .agent);
    try t.expect(bad.warning != null and bad.overlay == null);
    const pin = try p.pinBase(t.allocator, a, t.io, root, .{ .route_key = route, .scope = "global", .role = .agent });
    try t.expectError(error.IncompatibleOverlayVersion, p.revert(t.allocator, a, t.io, root, .{
        .route_key = route,
        .scope = "global",
        .role = .agent,
        .target_rev = 1,
    }));
    try t.expectEqualDeep(pin, (try p.readBinding(a, t.io, root, route, "global", .agent)).?);
    try t.expectEqual(2, (try p.readHistory(t.allocator, a, t.io, root, route)).len);
}

test "observations mine only everyday responses of the requested route" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sessions/" ++ project ++ "/sid-1", S.fs.create_dirs);
    defer dir.close(t.io);
    var session = try S.create(t.allocator, t.io, dir, .{}, .{
        .initial_shell = .{ .cwd = "/work" },
        .base_env_hash = m.BlobHash.of("base"),
        .model = "m",
        .prompt_hash = m.BlobHash.of("prompt"),
    }, .agent);
    defer session.close();
    for ([_]m.RunPurpose{ .normal, .normal, .rsi, .eval }, 0..) |purpose, i| {
        const result = try session.commit(try session.begin(a, .human), &.{
            .{ .user_message = .{ .text = "task" } },
            .{ .model_turn = .{
                .model = "m",
                .route_key = if (i == 1) project else route,
                .run_purpose = purpose,
                .assistant_text = "ok",
                .system_fingerprint = if (i == 0) "first" else "other",
            } },
        }, @intCast(100 + i));
        try session.appendTurnEnd(.{ .head = result.head, .origin = .human, .stop_reason = .done });
    }
    const obs = try p.rebuildObservations(t.allocator, a, t.io, tmp.dir, route, .{});
    try t.expectEqual(1, obs.everyday_episodes);
    try t.expectEqual(1, obs.distinct_fingerprints);
    try t.expect(!obs.drift_hint);
    try t.expect(try p.readObservations(a, t.io, tmp.dir, project) == null);
    try t.expectEqualDeep(obs, (try p.readObservations(a, t.io, tmp.dir, route)).?);
}

const pin_project: p.PinBaseRequest = .{ .route_key = route, .scope = project, .role = .agent };

// Run the other writer with unhooked I/O at the exact open/stat boundary.
// This exercises real renames and link counts without timing a thread race.
const FileRace = struct {
    const Action = enum { replace, unlink, rotate };
    threadlocal var pending: ?Action = null;
    threadlocal var root: Io.Dir = undefined;

    fn stat(ctx: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
        if (pending) |action| {
            pending = null;
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            switch (action) {
                .replace => _ = p.pinBase(t.allocator, a, t.io, root, pin_project) catch unreachable,
                .unlink => root.deleteFile(t.io, project_binding) catch unreachable,
                .rotate => {
                    root.rename(model_path ++ "/history.jsonl", root, model_path ++ "/history.000001.jsonl", t.io) catch unreachable;
                    _ = p.pinBase(t.allocator, a, t.io, root, pin_project) catch unreachable;
                },
            }
        }
        return t.io.vtable.fileStat(ctx, file);
    }
};

test "atomic binding replacement retries unlinked descriptors but rejects hard links" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try p.pinBase(t.allocator, a, t.io, tmp.dir, pin_project);
    var io = t.io;
    var hooks = io.vtable.*;
    hooks.fileStat = FileRace.stat;
    io.vtable = &hooks;
    FileRace.root = tmp.dir;
    FileRace.pending = .replace;
    const active = try p.resolveActive(t.allocator, a, io, tmp.dir, route, project, .agent);
    try t.expect(active.warning == null and active.overlay == null);
    try t.expectEqual(2, active.binding.?.rev);
    try tmp.dir.hardLink(project_binding, tmp.dir, "copy", t.io, .{});
    try t.expectError(error.UnsafeFile, p.readBinding(a, io, tmp.dir, route, project, .agent));
    try tmp.dir.deleteFile(t.io, "copy");
    FileRace.pending = .unlink;
    try t.expect(try p.readBinding(a, io, tmp.dir, route, project, .agent) == null);
}

test "project pin before a racing global promotion blocks inheritance" {
    const Race = struct {
        var root: Io.Dir = undefined;
        var fired = false;

        fn open(ctx: ?*anyopaque, dir: Io.Dir, name: []const u8, opts: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            if (!fired and std.mem.eql(u8, name, "global")) {
                fired = true;
                var ar = std.heap.ArenaAllocator.init(t.allocator);
                defer ar.deinit();
                _ = p.pinBase(t.allocator, ar.allocator(), t.io, root, pin_project) catch unreachable;
                _ = p.promote(t.allocator, ar.allocator(), t.io, root, initial) catch unreachable;
            }
            return t.io.vtable.dirOpenDir(ctx, dir, name, opts);
        }
    };
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bindings = try tmp.dir.createDirPathOpen(t.io, model_path ++ "/bindings", S.fs.create_dirs);
    defer bindings.close(t.io);
    var io = t.io;
    var hooks = io.vtable.*;
    hooks.dirOpenDir = Race.open;
    io.vtable = &hooks;
    Race.root = tmp.dir;
    const active = try p.resolveActive(t.allocator, a, io, tmp.dir, route, project, .agent);
    try t.expect(Race.fired and active.warning == null and active.overlay == null);
    try t.expectEqualStrings(project, active.binding.?.scope);
    try t.expect((try p.resolveActive(t.allocator, a, t.io, tmp.dir, route, null, .agent)).overlay != null);
}

test "history rotation during a scan retries without missing or duplicating events" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try p.promote(t.allocator, a, t.io, tmp.dir, initial);
    var io = t.io;
    var hooks = io.vtable.*;
    hooks.fileStat = FileRace.stat;
    io.vtable = &hooks;
    FileRace.root = tmp.dir;
    FileRace.pending = .rotate;
    const events = try p.readHistory(t.allocator, a, io, tmp.dir, route);
    try t.expectEqual(2, events.len);
    try t.expectEqualDeep(first, events[0].activation().?);
    try t.expectEqualStrings(project, events[1].pin_base.scope);
}

test "memory intent recovers exactly committed updates after intent, snapshot and history crashes" {
    const Crash = struct {
        const Point = enum { intent, snapshot, history };
        var point: Point = undefined;

        fn rename(ctx: ?*anyopaque, from: Io.Dir, old: []const u8, to: Io.Dir, name: []const u8) Io.Dir.RenameError!void {
            try t.io.vtable.dirRename(ctx, from, old, to, name);
            if (point == .intent and std.mem.eql(u8, name, "memory.intent.json")) return error.Canceled;
            if (point == .snapshot and std.mem.eql(u8, name, "memory.json")) return error.Canceled;
        }

        fn unlink(ctx: ?*anyopaque, dir: Io.Dir, name: []const u8) Io.Dir.DeleteFileError!void {
            if (point == .history and std.mem.eql(u8, name, "memory.intent.json")) return error.Canceled;
            return t.io.vtable.dirDeleteFile(ctx, dir, name);
        }
    };
    var io = t.io;
    var hooks = io.vtable.*;
    hooks.dirRename = Crash.rename;
    hooks.dirDeleteFile = Crash.unlink;
    io.vtable = &hooks;
    for (std.meta.tags(Crash.Point)) |point| {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const root = tmp.dir;
        const path = model_path ++ "/memory.intent.json";
        Crash.point = point;
        const before = try p.setRoutingSummary(t.allocator, a, t.io, root, route, "before");
        try t.expectError(error.Canceled, p.setRoutingSummary(t.allocator, a, io, root, route, "interrupted"));
        const current = (try p.readMemory(a, t.io, root, route)).?;
        try t.expectEqualStrings(if (point == .intent) "before" else "interrupted", current.routing_summary.?);
        const pending = try schema.decode(schema.MemoryUpdate, a, try root.readFileAlloc(t.io, path, a, .limited(schema.max_history_record_bytes)));
        try t.expectEqual(@as(usize, if (point == .history) 2 else 1), (try p.readHistory(t.allocator, a, t.io, root, route)).len);
        const next = try p.setRoutingSummary(t.allocator, a, t.io, root, route, "after");
        try t.expectError(error.FileNotFound, root.access(t.io, path, .{}));
        const events = try p.readHistory(t.allocator, a, t.io, root, route);
        try t.expectEqual(@as(usize, if (point == .intent) 2 else 3), events.len);
        try t.expectEqualStrings(&m.BlobHash.of(try schema.encode(a, before)).hex(), events[0].memory_update.snapshot_hash);
        if (point != .intent) try t.expectEqualDeep(pending, events[1].memory_update);
        try t.expectEqualStrings(&m.BlobHash.of(try schema.encode(a, next)).hex(), events[events.len - 1].memory_update.snapshot_hash);
    }
}
