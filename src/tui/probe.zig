//! Build-time smoke executable: force code generation of the native TTY/render path.
const std = @import("std");
const vaxis = @import("vaxis");

fn frame(io: std.Io, alloc: std.mem.Allocator, env: *std.process.Environ.Map, tty: *vaxis.Tty) !void {
    var vx = try vaxis.init(io, alloc, env, .{});
    defer vx.deinit(alloc, tty.writer());
    try vx.resize(alloc, tty.writer(), .{ .rows = 1, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
    _ = vx.window().print(&.{.{ .text = "Hanu" }}, .{});
    try vx.render(tty.writer());
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(init.io, &buf);
    defer tty.deinit();
    try frame(init.io, init.gpa, init.environ_map, &tty);
}

test "render through vaxis's in-memory test TTY" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tty = try vaxis.Tty.init(std.testing.io, &.{});
    defer tty.deinit();
    try frame(std.testing.io, std.testing.allocator, &env, &tty);
    if (@hasField(vaxis.Tty, "tty_writer"))
        try std.testing.expect(std.mem.find(u8, tty.tty_writer.written(), "Hanu") != null);
}
