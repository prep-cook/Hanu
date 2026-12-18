const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const Controller = @import("controller.zig");
const HeadlessHost = @import("host.zig");

pub const json_line_max = 256 * 1024;
pub const user_max = 64 * 1024;

fn jsonString(token: std.json.Token) ?[]const u8 {
    return switch (token) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
}

pub fn command(a: std.mem.Allocator, line: []const u8) !rt.Command {
    var scan = std.json.Scanner.initCompleteInput(a, line);
    defer scan.deinit();
    if (try scan.next() != .object_begin) return error.ExpectedOneKey;
    const key = jsonString(try scan.nextAlloc(a, .alloc_if_needed)) orelse return error.ExpectedOneKey;
    const value = try scan.nextAlloc(a, .alloc_if_needed);
    const cmd: rt.Command = if (std.mem.eql(u8, key, "user")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        if (text.len > user_max) return error.UserTooLong;
        if (m.isBlank(text)) return error.EmptyUser;
        break :blk .{ .steer = text };
    } else if (std.mem.eql(u8, key, "cancel")) blk: {
        if (value != .true) return error.ExpectedTrue;
        break :blk .cancel;
    } else if (std.mem.eql(u8, key, "control")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        break :blk (rt.control(text) catch return error.InvalidControl) orelse return error.InvalidControl;
    } else return error.UnknownKey;
    if (try scan.next() != .object_end or try scan.next() != .end_of_document) return error.ExpectedOneKey;
    return cmd;
}

pub fn submitLine(c: *Controller, bytes: []const u8, number: usize, overflow: bool) !void {
    var arena = std.heap.ArenaAllocator.init(c.r.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const reason = if (overflow) "line too long" else blk: {
        const cmd = command(a, bytes) catch |err| break :blk switch (err) {
            error.OutOfMemory => return err,
            error.UnknownKey => "unknown key",
            error.ExpectedOneKey => "expected exactly one key",
            error.ExpectedString => "expected string",
            error.ExpectedTrue => "expected true",
            error.UserTooLong => "user text too long",
            error.EmptyUser => "empty user text",
            error.InvalidControl => "invalid control",
            else => "invalid JSON",
        };
        return c.submit(cmd);
    };
    try HeadlessHost.emit(c.v, .{ .diagnostic = try a.print("InvalidInput at line {d}: {s}", .{ number, reason }) });
}

pub fn read(c: *Controller, in: Io.File) !void {
    defer c.finishInput();
    const a = c.r.gpa;
    var bytes: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    var number: usize = 1;
    var overflow = false;
    while (true) {
        // Read through the next line even if the FIFO is full. A non-cancel
        // line waits in submit; a cancel must reach the active turn first.
        const n = in.readStreaming(c.r.io, &.{&bytes}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var chunk = bytes[0..n];
        while (chunk.len != 0) {
            const end = std.mem.findScalar(u8, chunk, '\n') orelse chunk.len;
            if (end > json_line_max - line.items.len) overflow = true;
            if (!overflow) try line.appendSlice(a, chunk[0..end]);
            if (end == chunk.len) break;
            try submitLine(c, line.items, number, overflow);
            line.clearRetainingCapacity();
            overflow = false;
            number += 1;
            chunk = chunk[end + 1 ..];
        }
    }
    if (line.items.len != 0 or overflow) try submitLine(c, line.items, number, overflow);
}
