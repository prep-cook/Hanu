const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const p = m.model_profile;
const route = &@as([64]u8, @splat('a'));
const hash = &@as([64]u8, @splat('b'));

const intent: p.SwitchIntent = .{
    .op_id = "op-1",
    .action = .promote,
    .route_key = route,
    .scope = "global",
    .role = .agent,
    .rev = 1,
    .prev_rev = 0,
    .kind = .profile,
    .profile_hash = hash,
    .ts_ms = 10,
};

test "canonical digest keys require exactly 64 lowercase hex digits" {
    const digest = m.BlobHash.of("test").hex();
    try t.expect(m.BlobHash.validHex(&digest));
    for ([_][]const u8{ digest[1..], route ++ "0", &@as([64]u8, @splat('A')), &@as([64]u8, @splat('g')), &@as([64]u8, @splat('/')) }) |bad| {
        try t.expect(!m.BlobHash.validHex(bad));
        try t.expect(!p.validHash(bad));
    }
}

test "strict v1 manifests, bindings, and intents reject coercions and inconsistent states" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expect(p.validScope("global") and p.validScope(route));
    for ([_][]const u8{ "../global", "", "Global", route[1..], &@as([64]u8, @splat('A')) }) |bad| try t.expect(!p.validScope(bad));
    const manifest: p.ProfileManifest = .{ .profile_hash = hash, .base_prompt_version = 1, .role = .agent, .created_ts_ms = 0 };
    inline for (.{ manifest, intent, intent.binding() }) |value| {
        const bytes = try p.encode(a, value);
        try t.expect(std.mem.find(u8, bytes, "null") == null);
        try t.expectEqualDeep(value, try p.decode(@TypeOf(value), a, bytes));
    }
    const prefix = "{\"profile_hash\":\"" ++ hash ++ "\",\"base_prompt_version\":1,\"created_ts_ms\":0,";
    try t.expectError(error.UnknownField, p.decode(p.ProfileManifest, a, prefix ++ "\"version\":1,\"role\":\"agent\",\"x\":0}"));
    try t.expectError(error.MissingField, p.decode(p.ProfileManifest, a, prefix ++ "\"role\":\"agent\"}"));
    try t.expectError(error.InvalidEnumTag, p.decode(p.ProfileManifest, a, prefix ++ "\"version\":1,\"role\":0}"));
    try t.expectError(error.UnexpectedToken, p.decode(p.ProfileManifest, a, prefix ++ "\"version\":\"1\",\"role\":\"agent\"}"));
    try t.expectError(error.UnsupportedSchemaVersion, p.decode(p.ProfileManifest, a, prefix ++ "\"version\":2,\"role\":\"agent\"}"));
    var invalid = intent;
    invalid.kind = .base;
    try t.expectError(error.InvalidBinding, invalid.validate());
    invalid.profile_hash = null;
    try t.expectError(error.InvalidIntent, invalid.validate());
}

test "history checksum protects activation and rejects duplicate fields" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const line = try p.HistoryEnvelope.encode(a, intent.event());
    try t.expectEqualDeep(intent, (try p.HistoryEnvelope.decode(a, line)).payload.promote);
    const tampered = try a.dupe(u8, line);
    tampered[std.mem.find(u8, tampered, "op-1").? + 3] = '2';
    try t.expectError(error.RecordHashMismatch, p.HistoryEnvelope.decode(a, tampered));
    try t.expectError(error.DuplicateField, p.HistoryEnvelope.decode(a, try a.print("{{\"v\":1,{s}", .{line[1..]})));
    const event: p.HistoryPayload = .{ .experiment = .{ .route_key = route, .op_id = "e", .ts_ms = 2, .role = .agent, .scope = "global", .receipt_id = "r", .verdict = .fail } };
    try t.expectEqualDeep(event, (try p.HistoryEnvelope.decode(a, try p.HistoryEnvelope.encode(a, event))).payload);
}

test "memory enforces sorted unique ids, cross-project evidence and the encoded byte cap" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var entry: p.MemoryEntry = .{
        .id = "b",
        .scope = "global",
        .task_family = "review",
        .hypothesis = "Check edges.",
        .supporting_refs = &.{"fb-1"},
        .contrary_refs = &.{},
        .supporting_projects = &.{ route, route },
        .sample_count = 2,
        .confidence_rationale = "two samples",
        .last_reviewed_ts_ms = 4,
    };
    try t.expectError(error.InsufficientProjectSupport, entry.validate());
    entry.supporting_projects = &.{ route, "other" };
    try t.expectError(error.InvalidMemoryEntry, entry.validate());
    entry.supporting_projects = &.{ route, hash };
    var entries = [_]p.MemoryEntry{ entry, entry };
    var snapshot: p.MemorySnapshot = .{ .route_key = route, .updated_ts_ms = 5, .entries = &entries };
    try t.expectError(error.InvalidMemoryOrder, p.encode(a, snapshot));
    entries[1].id = "a";
    try t.expectError(error.InvalidMemoryOrder, p.encode(a, snapshot));
    entries[1].id = "c";
    snapshot.routing_summary = "x";
    const padding = try a.alloc(u8, p.max_memory_bytes - (try p.encode(a, snapshot)).len + 2);
    @memset(padding, 'x');
    snapshot.routing_summary = padding[1..];
    const bytes = try p.encode(a, snapshot);
    try t.expectEqual(p.max_memory_bytes, bytes.len);
    try t.expectEqualDeep(snapshot, try p.decode(p.MemorySnapshot, a, bytes));
    snapshot.routing_summary = padding;
    try t.expectError(error.MemoryTooLarge, p.encode(a, snapshot));
}

test "diff overlays compares text, surviving order and byte delta, not evidence" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const before: m.prompt_overlay.Overlay = .{ .base_prompt_version = 1, .role = .agent, .rules = &.{
        .{ .id = "a", .text = "x" }, .{ .id = "b", .text = "y" }, .{ .id = "c", .text = "z" },
    } };
    var after = before;
    after.rules = &.{ .{ .id = "b", .text = "y", .evidence_refs = &.{"fb"} }, .{ .id = "c", .text = "zzz" }, .{ .id = "d", .text = "!" } };
    const diff = try p.diffOverlays(a, before, after);
    try t.expectEqualStrings("a", diff.removed[0].id);
    try t.expectEqualStrings("d", diff.added[0].id);
    try t.expectEqual(1, diff.changed.len);
    try t.expectEqualStrings("c", diff.changed[0].after.id);
    try t.expectEqual(2, diff.byte_delta);
    try t.expectEqual(-3, (try p.diffOverlays(a, before, null)).byte_delta);
    after.rules = &.{ before.rules[1], before.rules[0] };
    try t.expectEqual(2, (try p.diffOverlays(a, before, after)).changed.len);
}
