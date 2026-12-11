const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const c = m.context;
const call = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"x\",\"args\":{\"command\":\"true\"}}]}\n";
const result = "{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":\"\"}\n";
const user = "{\"kind\":\"user\",\"text\":\"hi\"}\n";
const note = "{\"kind\":\"note\",\"text\":\"summary\"}\n";
const done = "{\"kind\":\"assistant\",\"text\":\"ok\"}\n";
const h = blk: {
    @setEvalBranchQuota(10000);
    break :blk m.BlobHash.of("opaque");
};
test "closed working history rejects partial, repeated, crossing and unauthorized calls" {
    for ([_][]const u8{ "", note, user ++ done, user ++ call ++ result }) |ok| try c.validateWorkingContext(t.allocator, ok, &.{});
    for ([_][]const u8{ "{}", user, result, call, call ++ user ++ result, call ++ result ++ result, call ++ result ++ call ++ result, "{\"kind\":\"other\"}\n" }) |bad| {
        if (c.validateWorkingContext(t.allocator, bad, &.{})) return error.ExpectedInvalid else |_| {}
    }
    const text = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}\n", .{h.hex()});
    defer t.allocator.free(text);
    try c.validateWorkingContext(t.allocator, text, &.{h});
    try t.expectError(error.UnauthorizedBlob, c.validateWorkingContext(t.allocator, text, &.{}));
}
test "every branch exposes only a closed prefix and resolved edit bytes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "a" } }, .{ .call_id = "b", .args = .{ .command = "b" } } };
    const kinds = [_]m.NodeKind{ .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .model = "m", .base_env_hash = h, .prompt_hash = h } }, .{ .context_edit = .{ .prev_hash = m.BlobHash.of(""), .snapshot_blob = m.BlobHash.of(note) } }, .{ .user_message = .{ .text = "test" } }, .{ .model_turn = .{ .tool_calls = &calls } }, .{ .tool_exec = .{ .call_id = "a", .exit_code = 0, .next_shell = .{ .cwd = "/next" } } }, .{ .tool_exec = .{ .call_id = "b" } }, .{ .model_turn = .{ .assistant_text = "alternate" } } };
    var nodes: [kinds.len]m.EventNode = undefined;
    for (&nodes, kinds, 0..) |*n, k, i| n.* = .{ .id = @fromBackingInt(@intCast(i)), .parent_id = if (i == 0) null else @fromBackingInt(@intCast(if (i == 6) 1 else i - 1)), .kind = k };
    const tree: m.EventTree = .{ .nodes = &nodes };
    const blobs = [_]c.ResolvedBlob{.{ .hash = m.BlobHash.of(note), .bytes = note }};
    const open = try c.materialize(a, tree, @fromBackingInt(@intCast(4)), &blobs);
    try t.expectEqualStrings(note, open.bytes);
    try t.expect(!open.closed);
    try t.expectEqualStrings("/", open.shell.cwd);
    const whole = try c.materialize(a, tree, @fromBackingInt(@intCast(5)), &blobs);
    try t.expect(whole.closed);
    try t.expectEqualStrings("/next", whole.shell.cwd);
    try c.validateWorkingContext(a, whole.bytes, &.{});
    const branch = try c.materialize(a, tree, @fromBackingInt(@intCast(6)), &blobs);
    try t.expect(std.mem.find(u8, branch.bytes, "alternate") != null);
    try t.expectEqualStrings("/", branch.shell.cwd);
    try t.expectError(error.MissingBlob, c.materialize(a, tree, @fromBackingInt(@intCast(1)), &.{}));
}
test "domain prompt and meter have bounded, shared facts" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try m.prompt.build(a, "/tmp", "Linux", "bash", &.{"review: check changes"});
    try t.expect(std.mem.find(u8, p, "$HANU_CONTEXT_FILE") != null);
    try t.expect(std.mem.endsWith(u8, p, "- review: check changes\n"));
    try t.expect(std.mem.find(u8, try (m.MeterSnapshot{ .cost_microusd = 41000 }).formatForModel(a), "$0.041000") != null);
}
test "fuzz closed JSONL and arbitrary bytes" {
    try t.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, s: *t.Smith) !void {
    var buf: [256]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, 256);
    s.bytes(buf[0..n]);
    c.validateWorkingContext(t.allocator, buf[0..n], &.{}) catch |err| if (err == error.OutOfMemory) return err;
    const call2 = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"a\",\"args\":{\"command\":\"a\"}},{\"call_id\":\"b\",\"args\":{\"command\":\"b\"}}]}\n";
    const shape = s.value(enum { valid, swapped, orphan, crossed, missing, duplicate });
    const a = t.allocator;
    const output = try std.json.Stringify.valueAlloc(a, .{ .kind = "tool_output", .call_id = if (shape == .swapped) @as([]const u8, "b") else "a", .output = buf[0..n] }, .{});
    defer a.free(output);
    const tail = "{\"kind\":\"tool_output\",\"call_id\":\"b\",\"output\":\"\"}\n";
    const script = try std.mem.concat(a, u8, &.{ if (shape == .orphan) @as([]const u8, "") else user ++ call2, output, "\n", if (shape == .crossed) @as([]const u8, user) else "", if (shape == .missing) @as([]const u8, "") else tail, if (shape == .duplicate) @as([]const u8, tail) else "" });
    defer a.free(script);
    if (c.validateWorkingContext(a, script, &.{})) try t.expect(shape == .valid) else |err| {
        if (err == error.OutOfMemory) return err;
        try t.expect(shape != .valid);
    }
}

test "edit cannot jump over an unfinished turn or borrow a future opaque reference" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const bytes = try a.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}\n", .{h.hex()});
    const blobs = [_]c.ResolvedBlob{.{ .hash = m.BlobHash.of(bytes), .bytes = bytes }};
    var nodes = [_]m.EventNode{ .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .model = "m", .prompt_hash = h, .base_env_hash = h } } }, .{ .id = @fromBackingInt(@intCast(1)), .parent_id = .root, .kind = .{ .user_message = .{ .text = "pending" } } }, .{ .id = @fromBackingInt(@intCast(2)), .parent_id = @fromBackingInt(@intCast(1)), .kind = .{ .context_edit = .{ .prev_hash = m.BlobHash.of(""), .snapshot_blob = blobs[0].hash } } }, .{ .id = @fromBackingInt(@intCast(3)), .parent_id = @fromBackingInt(@intCast(2)), .kind = .{ .model_turn = .{ .opaque_blobs = &.{h} } } } };
    try t.expectError(error.InvalidEditBase, c.materialize(a, .{ .nodes = &nodes }, nodes[3].id, &blobs));
    nodes[2].parent_id = .root;
    try t.expectError(error.UnauthorizedBlob, c.materialize(a, .{ .nodes = &nodes }, nodes[3].id, &blobs));
}

test "opaque spellings are mutually exclusive even when both refs are authorized" {
    const other = m.BlobHash.of("two");
    const bytes = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\",\"opaque_refs\":[\"{s}\"]}}", .{ h.hex(), other.hex() });
    defer t.allocator.free(bytes);
    try t.expectError(error.InvalidRow, c.validateForTurn(t.allocator, bytes, &.{ h, other }, &.{}));
    const plural = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_refs\":[\"{s}\",\"{s}\"]}}", .{ h.hex(), other.hex() });
    defer t.allocator.free(plural);
    try c.validateWorkingContext(t.allocator, plural, &.{ h, other });
}
