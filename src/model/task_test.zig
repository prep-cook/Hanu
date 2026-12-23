const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const task = m.task;
const Text = []const u8;

test "handoff enums require names and origin heads require unsigned integer tokens" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "\"0\"", "\"1\"", "0", "1" }) |tag| {
        const wire = try a.print("{{\"op\":{s},\"id\":\"bg-1-1-1\"}}", .{tag});
        try t.expectError(error.InvalidTask, task.decode(task.Op, a, wire));
    }
    try t.expect((try task.decode(task.Op, a, "{\"op\":\"cancel\",\"id\":\"bg-1-1-1\"}")).op == .cancel);
    for ([_]Text{ "", "-1", "1.0", "1e0" }) |token| try t.expectError(error.InvalidTask, task.strict(m.NodeId, .{ .number_string = token }));
    try t.expectError(error.InvalidTask, task.strict(m.NodeId, .{ .string = "1" }));
    try task.strict(m.NodeId, .{ .number_string = "42" });
}

test "S1 ls cursor uses native decimal u32" {
    const id: task.Id = .{ .epoch = 2, .call = 1, .op = 1 };
    for ([_]Text{ "0", "100", "65536" }) |n| try t.expect(try task.request(&.{ "ls", "--cursor", n }, t.allocator, id) == null);
    for ([_]Text{ "", "-1", "+2", "1_0", "4294967296" }) |n| try t.expectError(error.InvalidTask, task.request(&.{ "ls", "--cursor", n }, t.allocator, id));
}

test "S1 dynamic table validates ordered slots, IDs and reuses the lowest hole" {
    try t.expectEqual(@as(u32, 65536), task.capacity);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const slots = try a.alloc(task.Slot, task.capacity);
    for (slots, 0..) |*slot, i| slot.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1-1", .{i + 1}), .state = .running };
    var s: task.State = .{ .v = 1, .tx = "00000000000000000000000000000000", .epoch = 70000, .call = 2, .capacity = task.capacity, .remaining_ops = 64, .slots = slots };
    var st = task.empty(s);
    for ([_]usize{ 1, 5, 257, task.capacity }) |n| {
        s.slots = slots[0..n];
        const table = try task.fold(a, s, st);
        try t.expectEqual(n - 1, table.find(slots[n - 1].id).?);
    }
    st.ops = &.{.{ .op = .watch, .id = "bg-70000-2-1", .command = &@as([4096]u8, @splat('x')), .timeout_s = 1 }};
    try t.expectError(error.TaskLimit, task.fold(a, s, st));
    s.capacity = task.capacity + 1;
    try t.expectError(error.InvalidTask, task.fold(a, s, st));
    s.capacity = 2;
    s.slots = slots[task.capacity - 1 ..];
    try t.expectEqual(0, (try task.fold(a, s, st)).find(st.ops[0].id).?);
    s.slots = slots[task.capacity - 2 ..];
    try t.expectError(error.TaskLimit, task.fold(a, s, st));
    s.capacity = task.capacity;
    s.slots = slots[0..3];
    slots[1].id = "bg-70000-1-1";
    slots[1].state = .staged;
    st.ops = &.{ .{ .op = .cancel, .id = slots[1].id }, .{ .op = .watch, .id = "bg-70000-2-2", .command = "true", .timeout_s = 1 } };
    try t.expectEqual(1, (try task.fold(a, s, st)).find(st.ops[1].id).?);
    s.remaining_ops = 1;
    try t.expectError(error.TaskLimit, task.fold(a, s, st));
    s.remaining_ops = 65;
    try t.expectError(error.InvalidTask, task.fold(a, s, st));
    s.remaining_ops = 64;
    slots[2].slot = 1;
    try t.expectError(error.InvalidTask, task.fold(a, s, st));
    slots[2].slot = 2;
    slots[2].id = slots[0].id;
    try t.expectError(error.InvalidTask, task.fold(a, s, st));
}

test "S3 cuts require a discarded byte and exactly the saved offset" {
    var p: task.Progress = .{ .cut = .archive_max, .cut_offset = 4, .observed_bytes = 5, .saved_bytes = 4, .log_incomplete = true };
    try p.validate();
    p.log_incomplete = false;
    try t.expectError(error.InvalidBackground, p.validate());
    p.log_incomplete = true;
    p.observed_bytes = 4;
    try t.expectError(error.InvalidBackground, p.validate());
    p.observed_bytes = 10;
    p.cut_offset = 2;
    try t.expectError(error.InvalidBackground, p.validate());
    p.cut_offset = null;
    try t.expectError(error.InvalidBackground, p.validate());
    p.cut = null;
    p.archive_error = .write;
    try p.validate();
}

test "pausedMessage formats dynamic limits and pausedPrefix matches only valid prefixes" {
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Auto paused 6/6 · send a message", task.pausedMessage(&buf, 6, 6));
    try t.expectEqualStrings("Auto paused 12800/12800 · send a message", task.pausedMessage(&buf, 12800, 12800));
    try t.expectEqualStrings("Auto paused 4294967295/4294967295 · send a message", task.pausedMessage(&buf, std.math.maxInt(u32), std.math.maxInt(u32)));
    try t.expectEqualStrings("Auto paused 12800/12800 · send a message", task.pausedPrefix("Auto paused 12800/12800 · send a message · 1 failed").?);
    try t.expectEqualStrings("Auto paused 10/6 · send a message", task.pausedPrefix("Auto paused 10/6 · send a message").?);
    for ([_]Text{ "", "1 failed", "Auto paused 0/0 · send a message", "Auto paused 6/6", "Auto paused a/6 · send a message" }) |bad|
        try t.expect(task.pausedPrefix(bad) == null);
}
