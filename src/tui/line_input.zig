//! Bounded fields. Session edits admit a whole key or none; find can
//! salvage printable scalars from a multiline paste, up to capacity.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");

pub fn LineInput(comptime capacity: usize) type {
    return struct {
        const Line = @This();
        buf: [capacity]u8 = undefined,
        len: usize = 0,
        cursor: usize = 0,

        pub fn text(l: *const Line) []const u8 {
            return l.buf[0..l.len];
        }

        pub fn set(l: *Line, s: []const u8) void {
            l.len = @min(s.len, capacity);
            l.cursor = l.len;
            std.mem.copyForwards(u8, l.buf[0..l.len], s[0..l.len]);
        }

        /// The existing find and session fields still append at the end.
        /// Cursor-aware callers use insert, step and remove instead.
        pub fn step(l: *Line, forward: bool) void {
            var it = v.unicode.graphemeIterator(l.text());
            var last: usize = 0;
            while (it.next()) |g| {
                if (forward and g.start > l.cursor) {
                    l.cursor = g.start;
                    return;
                }
                if (!forward and g.start >= l.cursor) break;
                last = g.start;
            }
            l.cursor = if (forward) l.len else last;
        }

        pub fn remove(l: *Line, back: bool) void {
            const old = l.cursor;
            l.step(!back);
            l.cut(@min(old, l.cursor), @max(old, l.cursor));
        }

        /// Delete [first, end), whole graphemes, and put the cursor there.
        pub fn cut(l: *Line, first: usize, end: usize) void {
            std.mem.copyForwards(u8, l.buf[first..], l.text()[end..]);
            l.len -= end - first;
            l.cursor = first;
            l.snap();
        }

        /// An edit can join two neighboring clusters (for instance at a ZWJ).
        fn snap(l: *Line) void {
            if (l.cursor == 0 or l.cursor == l.len) return;
            l.cursor -= 1;
            l.step(true);
        }

        pub fn insert(l: *Line, bytes: []const u8) bool {
            if (bytes.len == 0 or bytes.len > capacity - l.len) return false;
            const utf = std.unicode.Utf8View.init(bytes) catch return false;
            var it = utf.iterator();
            while (it.nextCodepoint()) |c| if (m.isControlOrLineBreak(c)) return false;
            std.mem.copyBackwards(u8, l.buf[l.cursor + bytes.len ..][0 .. l.len - l.cursor], l.text()[l.cursor..]);
            @memcpy(l.buf[l.cursor..][0..bytes.len], bytes);
            l.len += bytes.len;
            l.cursor += bytes.len;
            l.snap();
            return true;
        }

        /// Keep one cell for the caret. The painter clips the right edge.
        pub fn visible(l: *const Line, width: u16) []const u8 {
            const left = l.text()[0..l.cursor];
            var skip = @import("theme.zig").width(left) -| (width -| 1);
            var it = v.unicode.graphemeIterator(left);
            while (it.next()) |g| {
                if (skip == 0) return l.text()[g.start..];
                skip -|= v.gwidth.gwidth(g.bytes(left), .unicode);
            }
            return l.text()[l.cursor..];
        }

        /// Hit-test the same slice the field painted. Both cells of a wide
        /// grapheme point at its start. Padding belongs to the end of the line.
        pub fn place(l: *Line, active: bool, width: u16, col: u16) void {
            const shown = if (active) l.visible(width) else l.text();
            var x: u16 = 0;
            var it = v.unicode.graphemeIterator(shown);
            while (it.next()) |g| {
                x +|= v.gwidth.gwidth(g.bytes(shown), .unicode);
                if (col < x) {
                    l.cursor = l.len - shown.len + g.start;
                    return;
                }
            }
            l.cursor = l.len;
        }

        pub fn erase(l: *Line) void {
            var it = v.unicode.graphemeIterator(l.text());
            while (it.next()) |g| l.len = g.start;
            l.cursor = l.len;
        }

        fn append(l: *Line, bytes: []const u8) bool {
            if (bytes.len == 0 or bytes.len > capacity - l.len) return false;
            @memcpy(l.buf[l.len..][0..bytes.len], bytes);
            l.len += bytes.len;
            l.cursor = l.len;
            return true;
        }

        pub fn keyText(k: v.Key, one: *[4]u8) ?[]const u8 {
            // A pasted tab: one line has no use for it.
            if (k.text) |bytes| return if (std.mem.eql(u8, bytes, "\t")) "    " else bytes;
            const cp = k.codepoint;
            if (cp < 32 or (cp >= 127 and cp < 160) or (cp >= 57344 and cp <= 63743)) return null;
            return one[0..(std.unicode.utf8Encode(cp, one) catch return null)];
        }

        pub fn typeKey(l: *Line, k: v.Key, comptime filter: bool) bool {
            var one: [4]u8 = undefined;
            const bytes = keyText(k, &one) orelse return false;
            if (!filter) {
                for (bytes) |b| if (b < 32 or b == 127) return false;
                return l.append(bytes);
            }
            const utf = std.unicode.Utf8View.init(bytes) catch return false;
            var it = utf.iterator();
            const start = l.len;
            while (it.nextCodepointSlice()) |s| {
                const c = std.unicode.utf8Decode(s) catch unreachable;
                if (m.isControlOrLineBreak(c)) continue;
                if (!l.append(s)) break;
            }
            return l.len != start;
        }
    };
}

test "pan and edit at whole grapheme boundaries" {
    const t = std.testing;
    var l: LineInput(14) = .{};
    l.set("漢a\u{301}語");
    try t.expectEqualStrings("語", l.visible(3));
    l.step(false);
    l.remove(true);
    try t.expectEqualStrings("漢語", l.text());
    try t.expect(l.insert("文字"));
    try t.expect(!l.insert("字"));
    try t.expectEqualStrings("字語", l.visible(3));
    l.remove(false);
    try t.expectEqualStrings("漢文字", l.text());
}

test "a pasted tab enters a one-line field as spaces" {
    const t = std.testing;
    var l: LineInput(8) = .{};
    try t.expect(l.typeKey(.{ .codepoint = ' ', .text = "\t" }, false));
    try t.expectEqualStrings("    ", l.text());
}
