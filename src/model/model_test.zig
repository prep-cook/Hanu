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
    const both = s.value(bool);
    if (both) try c.validateWorkingContext(t.allocator, call ++ result, &.{}) else try t.expectError(error.OpenTurn, c.validateWorkingContext(t.allocator, call, &.{}));
}
