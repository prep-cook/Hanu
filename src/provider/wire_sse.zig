//! Incremental SSE field parsing, independent of HTTP chunk boundaries. Only blank lines dispatch.

const std = @import("std");
const A = std.mem.Allocator;

pub const Frame = struct { event: ?[]const u8, data: []const u8 };

pub const Frames = struct {
    line: std.ArrayList(u8) = .empty,
    event: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    heartbeat: ?*@import("deadline.zig") = null,
    limit: usize = @import("common.zig").event_limit,
    first: bool = true,
    after_cr: bool = false,

    pub fn deinit(s: *Frames, a: A) void {
        s.line.deinit(a);
        s.event.deinit(a);
        s.data.deinit(a);
    }

    /// Both slices borrow storage until the next call or deinit.
    pub fn next(s: *Frames, a: A, r: *std.Io.Reader) !Frame {
        s.event.clearRetainingCapacity();
        s.data.clearRetainingCapacity();
        var has_data = false;
        while (true) {
            s.line.clearRetainingCapacity();
            while (true) {
                const b = try r.takeByte();
                if (s.after_cr) {
                    s.after_cr = false;
                    if (b == '\n') continue;
                }
                if (b == '\r' or b == '\n') {
                    s.after_cr = b == '\r';
                    break;
                }
                if (s.line.items.len >= s.limit) return error.MessageTooLong;
                try s.line.append(a, b);
            }
            var line: []const u8 = s.line.items;
            if (s.first) {
                line = std.mem.cutPrefix(u8, line, "\xef\xbb\xbf") orelse line;
                s.first = false;
            }
            if (line.len == 0) {
                if (has_data) return .{
                    .event = if (s.event.items.len == 0) null else s.event.items,
                    .data = s.data.items,
                };
                s.event.clearRetainingCapacity();
                continue;
            }
            if (line[0] == ':') {
                if (s.heartbeat) |h| h.beat();
                continue;
            }
            var parts = std.mem.splitScalar(u8, line, ':');
            const name = parts.first();
            const val = std.mem.cutPrefix(u8, parts.rest(), " ") orelse parts.rest();
            if (std.mem.eql(u8, name, "event")) {
                s.event.clearRetainingCapacity();
                try s.event.appendSlice(a, val);
                continue;
            }
            if (!std.mem.eql(u8, name, "data")) continue;
            if (val.len + @intFromBool(has_data) > s.limit - s.data.items.len) return error.MessageTooLong;
            if (has_data) try s.data.append(a, '\n');
            try s.data.appendSlice(a, val);
            has_data = true;
        }
    }
};
