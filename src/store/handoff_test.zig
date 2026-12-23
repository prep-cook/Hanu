const std = @import("std");
const Io = std.Io;
const t = std.testing;
const task = @import("hanu_model").task;
const fs = @import("files.zig");
const Handoff = @import("handoff.zig");

test "S1 ls pages occupied slots and notice facts without spending operations" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "working", .fromMode(0o700));
    const working = try tmp.dir.openDir(t.io, "working", .{});
    defer working.close(t.io);
    const slots = try a.alloc(task.Slot, 101);
    for (slots, 0..) |*slot, i| slot.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1-1", .{i + 1}), .state = .running };
    slots[0].state = .ready;
    slots[1].state = .cancel_requested;
    const h = try Handoff.create(a, t.io, working, @fromBackingInt(200), 1, 64, slots, .{
        .starts = &.{.{ .id = slots[1].id }},
        .results = &.{.{ .id = "bg-150-1-1", .origin_head = @fromBackingInt(1), .branch_ref = &@as([64]u8, @splat('a')), .status = .exited, .exit_code = 0, .duration_ms = 2, .observed_bytes = 0, .saved_bytes = 0, .archive = null, .log_incomplete = false }},
    });
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    try t.expect(!try Handoff.cli(a, t.io, &env, &.{"ls"}, &out.writer, null));
    const page = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{})).object;
    try t.expectEqual(100, page.get("slots").?.array.items.len);
    try t.expectEqual(100, page.get("running").?.integer);
    try t.expectEqual(101, page.get("occupied").?.integer);
    try t.expectEqual(100, page.get("next_cursor").?.integer);
    var last: Io.Writer.Allocating = .init(a);
    try t.expect(!try Handoff.cli(a, t.io, &env, &.{ "ls", "--cursor", "100" }, &last.writer, null));
    const tail = (try std.json.parseFromSliceLeaky(std.json.Value, a, last.written(), .{})).object;
    try t.expectEqual(1, tail.get("slots").?.array.items.len);
    const notices = tail.get("notices").?.array.items;
    try t.expectEqual(2, notices.len);
    try t.expectEqualStrings("bg-150-1-1", notices[0].object.get("id").?.string);
    try t.expectEqualStrings("exited", notices[0].object.get("status").?.string);
    try t.expectEqualStrings(slots[1].id, notices[1].object.get("id").?.string);
    try t.expectEqualStrings("start", notices[1].object.get("kind").?.string);
    try t.expectEqual(64, tail.get("remaining_ops").?.integer);
    try t.expect(tail.get("next_cursor").? == .null);
    try t.expectError(error.InvalidTask, Handoff.cli(a, t.io, &env, &.{ "ls", "--cursor", "104" }, &last.writer, null));
    var broken = Io.Writer.fixed(&.{});
    try t.expectError(error.WriteFailed, Handoff.cli(a, t.io, &env, &.{ "watch", "--timeout-s", "1", "--", "true" }, &broken, null));
    try t.expectEqual(0, (try h.seal(a)).ops.len);
}

test "configured max_tasks refuses another staged watch and names the cap" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "working", .fromMode(0o700));
    const working = try tmp.dir.openDir(t.io, "working", .{});
    defer working.close(t.io);
    const h = try Handoff.create(a, t.io, working, @fromBackingInt(2), 1, 64, &.{}, .{ .policy = .{ .max_tasks = 1 } });
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    const args = &.{ "watch", "--timeout-s", "1", "--", "true" };
    var cap: u32 = 0;
    try t.expect(try Handoff.cli(a, t.io, &env, args, &out.writer, &cap));
    try t.expectError(error.MaxTasks, Handoff.cli(a, t.io, &env, args, &out.writer, &cap));
    try t.expectEqual(1, cap);
    try t.expectEqual(1, (try h.seal(a)).ops.len);
}

test "handover overflow slots page after ordinary capacity, never admit a watch there" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const slots = try a.alloc(task.Slot, 65537);
    for (slots, 0..) |*s, i| s.* = .{ .slot = @intCast(i), .state = .running, .id = if (i == 65536) "bg-70000-1-17" else try a.print("bg-{d}-1-1", .{i + 1}) };
    const working = try tmp.dir.createDirPathOpen(t.io, "working", fs.create_dirs);
    defer working.close(t.io);
    const h = try Handoff.create(a, t.io, working, @fromBackingInt(70000), 2, 64, slots, .{});
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    try t.expect(!try Handoff.cli(a, t.io, &env, &.{ "ls", "--cursor", "65536" }, &out.writer, null));
    try t.expect(std.mem.find(u8, out.written(), "bg-70000-1-17") != null);
    try t.expectError(error.MaxTasks, Handoff.cli(a, t.io, &env, &.{ "watch", "--timeout-s", "1", "--", "true" }, &out.writer, null));
}
