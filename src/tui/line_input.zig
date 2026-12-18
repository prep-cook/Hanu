//! Bounded fields. Session edits admit a whole key or none; find can
//! salvage printable scalars from a multiline paste, up to capacity.
const std = @import("std");
const v = @import("vaxis");

pub fn LineInput(comptime capacity: usize) type {
    return struct {
        const Line = @This();
        buf: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn text(l: *const Line) []const u8 {
            return l.buf[0..l.len];
        }

        pub fn set(l: *Line, s: []const u8) void {
            l.len = @min(s.len, capacity);
            std.mem.copyForwards(u8, l.buf[0..l.len], s[0..l.len]);
        }

        pub fn erase(l: *Line) void {
            var it = v.unicode.graphemeIterator(l.text());
            while (it.next()) |g| l.len = g.start;
        }

        fn append(l: *Line, bytes: []const u8) bool {
            if (bytes.len == 0 or bytes.len > capacity - l.len) return false;
            @memcpy(l.buf[l.len..][0..bytes.len], bytes);
            l.len += bytes.len;
            return true;
        }

        pub fn typeKey(l: *Line, k: v.Key, comptime filter: bool) bool {
            var one: [4]u8 = undefined;
            const cp = k.codepoint;
            const bytes = k.text orelse if ((cp >= 32 and cp < 127) or (cp >= 160 and (cp < 57344 or cp > 63743)))
                one[0..(std.unicode.utf8Encode(cp, &one) catch return false)]
            else
                return false;
            if (!filter) {
                for (bytes) |b| if (b < 32 or b == 127) return false;
                return l.append(bytes);
            }
            const utf = std.unicode.Utf8View.init(bytes) catch return false;
            var it = utf.iterator();
            const start = l.len;
            while (it.nextCodepointSlice()) |s| {
                const c = std.unicode.utf8Decode(s) catch unreachable;
                if (c < 32 or (c >= 127 and c <= 159) or c == 0x2028 or c == 0x2029) continue;
                if (!l.append(s)) break;
            }
            return l.len != start;
        }
    };
}
