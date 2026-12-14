//! Incremental SSE field parsing, independent of HTTP chunk boundaries. Only blank lines dispatch.

const std = @import("std");
const A = std.mem.Allocator;
const limit = @import("wire_ws.zig").limit;

pub const Frames = struct {
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    first: bool = true,
    after_cr: bool = false,

    pub fn deinit(s: *Frames, a: A) void {
        s.line.deinit(a);
        s.data.deinit(a);
    }

    pub fn next(s: *Frames, a: A, r: *std.Io.Reader) ![]const u8 {
        s.data.clearRetainingCapacity();
        var field = false;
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
                if (s.line.items.len >= limit) return error.MessageTooLong;
                try s.line.append(a, b);
            }
            var line: []const u8 = s.line.items;
            if (s.first) {
                line = std.mem.cutPrefix(u8, line, "\xef\xbb\xbf") orelse line;
                s.first = false;
            }
            if (line.len == 0) {
                if (!field) continue;
                if (std.mem.eql(u8, s.data.items, "[DONE]")) return error.IncompleteResponse;
                return s.data.items;
            }
            const data = std.mem.cutPrefix(u8, line, "data:") orelse if (std.mem.eql(u8, line, "data")) @as([]const u8, "") else continue;
            const val = std.mem.cutPrefix(u8, data, " ") orelse data;
            if (val.len + @intFromBool(field) > limit - s.data.items.len) return error.MessageTooLong;
            if (field) try s.data.append(a, '\n');
            try s.data.appendSlice(a, val);
            field = true;
        }
    }
};
