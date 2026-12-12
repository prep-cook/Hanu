//! Byte framing and editor semantics are separate: in a paste, CR/LF are text, not keys.
const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const mem = std.mem;
pub const Event = union(enum) { key: struct { k: v.Key, pasted: bool }, wheel: i8, keyboard, graphics, query };
pub const Decoder = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    pasting: bool = false,
    cr: bool = false,
    parser: v.Parser = .{},
    skip: enum { none, csi, string } = .none,
    was_esc: bool = false,
    const end = "\x1b[201~";
    fn key(s: *Decoder, h: anytype, k: v.Key) !void {
        try h.event(.{ .key = .{ .k = k, .pasted = s.pasting } });
    }
    /// Only a bounded numeric keyboard CSI is delegated to the vaxis key parser. Mouse
    /// coordinates and unrecognized terminal replies never enter the text editor.
    fn seq(s: *Decoder, h: anytype, b: []const u8) !void {
        if (mem.eql(u8, b, "\x1b[200~")) {
            s.pasting = true;
            s.cr = false;
            return;
        }
        if (mem.eql(u8, b, end)) return;
        if (mem.startsWith(u8, b, "\x1b_G") and mem.endsWith(u8, b, ";OK\x1b\\")) {
            try h.event(.graphics);
            return;
        }
        if (@import("term_proto").isStatusQuery(b)) {
            try h.event(.query);
            return;
        }
        if (b.len >= 4 and b[1] == '[' and b[2] == '?' and b[b.len - 1] == 'u') {
            for (b[3 .. b.len - 1]) |ch| if (!std.ascii.isDigit(ch)) return;
            try h.event(.keyboard);
            return;
        }
        if (b.len < 3) return;
        const last = b[b.len - 1];
        if (b[1] == '[' and b[2] == '<' and (last == 'M' or last == 'm')) {
            if (b.len < 5 or last == 'm') return;
            var parts = mem.splitScalar(u8, b[3 .. b.len - 1], ';');
            const button = std.fmt.parseUnsigned(u16, parts.first(), 10) catch return;
            for (0..2) |_| {
                _ = std.fmt.parseUnsigned(u16, parts.next() orelse return, 10) catch return;
            }
            if (parts.next() != null) return;
            switch (button & 0xc3) {
                64 => try h.event(.{ .wheel = -1 }),
                65 => try h.event(.{ .wheel = 1 }),
                else => {},
            }
            return;
        }
        if (b.len > 64 or (b[1] != 'O' and b[1] != '[') or mem.findScalar(u8, "ABCDHF~u", last) == null) return;
        for (b[2 .. b.len - 1]) |ch| if (!std.ascii.isDigit(ch) and ch != ';' and ch != ':') return;
        const result = s.parser.parse(b, null) catch return;
        if (result.event) |e| if (e == .key_press) {
            try s.key(h, e.key_press);
        };
    }
    fn step(s: *Decoder, h: anytype, b: []const u8) !usize {
        if (s.skip != .none) {
            for (b, 0..) |ch, i| {
                const done = if (s.skip == .csi) ch >= 0x40 and ch <= 0x7e else ch == 7 or (s.was_esc and ch == '\\');
                s.was_esc = ch == 27;
                if (done) {
                    s.skip = .none;
                    return i + 1;
                }
            }
            return b.len;
        }
        const ch = b[0];
        if (s.pasting) {
            if (ch == 27) {
                if (b.len < end.len and mem.startsWith(u8, end, b)) return 0;
                if (mem.startsWith(u8, b, end)) {
                    s.pasting = false;
                    s.cr = false;
                    return end.len;
                }
                return 1;
            }
            if (ch == '\r' or ch == '\n') {
                const ignore = s.cr and ch == '\n';
                s.cr = ch == '\r';
                if (!ignore) try s.key(h, .{ .codepoint = v.Key.enter });
                return 1;
            }
            s.cr = false;
            if (ch == '\t') {
                try s.key(h, .{ .codepoint = ' ', .text = "    " });
                return 1;
            }
            if (ch < 32 or ch == 127) return 1;
        } else if (ch == 27) {
            if (b.len < 2) return 0;
            const kind = b[1];
            if (kind == '[' or kind == 'O') {
                for (b[2..], 2..) |c, i| if (c >= 0x40 and c <= 0x7e) {
                    try s.seq(h, b[0 .. i + 1]);
                    return i + 1;
                };
                if (b.len == s.buf.len) {
                    s.skip = .csi;
                    return b.len;
                }
                return 0;
            }
            if (mem.findScalar(u8, "]P_X^", kind) != null) {
                for (b[2..], 2..) |c, i| {
                    if (c == 7 or (c == '\\' and b[i - 1] == 27)) {
                        try s.seq(h, b[0 .. i + 1]);
                        return i + 1;
                    }
                }
                if (b.len == s.buf.len) {
                    s.skip = .string;
                    s.was_esc = b[b.len - 1] == 27;
                    return b.len;
                }
                return 0;
            }
            if (kind == 27) {
                try s.key(h, .{ .codepoint = v.Key.escape });
                return 1;
            }
            if (kind == '\r' or kind == '\n') {
                try s.key(h, .{ .codepoint = v.Key.enter, .mods = .{ .alt = true } });
                return 2;
            }
            return 2;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch {
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        if (n > b.len) return 0;
        const cp = std.unicode.utf8Decode(b[0..n]) catch {
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        if (cp >= 127 and cp <= 159 and cp != 127) return n;
        if (ch == '\n') {
            try s.key(h, .{ .codepoint = v.Key.enter });
            return 1;
        }
        if (cp >= 32 and cp != 127) {
            try s.key(h, .{ .codepoint = cp, .text = b[0..n] });
            return n;
        }
        if ((try s.parser.parse(b[0..1], null)).event) |e| if (e == .key_press) {
            try s.key(h, e.key_press);
        };
        return 1;
    }
    pub fn feed(s: *Decoder, h: anytype, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(s.buf.len - s.len, rest.len);
            @memcpy(s.buf[s.len..][0..n], rest[0..n]);
            s.len += n;
            rest = rest[n..];
            var used: usize = 0;
            while (used < s.len) {
                const amount = try s.step(h, s.buf[used..s.len]);
                if (amount == 0) break;
                used += amount;
            }
            mem.copyForwards(u8, s.buf[0 .. s.len - used], s.buf[used..s.len]);
            s.len -= used;
        }
    }
    pub fn expire(s: *Decoder, h: anytype) !void {
        if (!s.pasting and s.len == 1 and s.buf[0] == 27) try s.key(h, .{ .codepoint = v.Key.escape });
        s.len = 0;
    }
};
pub const Action = enum { none, submit, cancel, exit, hint, complete, page_up, page_down, home, end, thinking, card, too_long };
pub const Editor = struct {
    bytes: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    armed: ?i64 = null,
    pub fn deinit(e: *Editor, a: A) void {
        e.bytes.deinit(a);
    }
    pub fn clear(e: *Editor) void {
        e.bytes.clearRetainingCapacity();
        e.cursor = 0;
        e.armed = null;
    }
    fn lineStart(prefix: []const u8) usize {
        return if (mem.findScalarLast(u8, prefix, '\n')) |i| i + 1 else 0;
    }
    // Grapheme boundaries depend on the preceding text, but not on earlier lines.
    fn before(e: *const Editor) v.unicode.Grapheme {
        const start = lineStart(e.bytes.items[0 .. e.cursor - 1]);
        var it = v.unicode.graphemeIterator(e.bytes.items[start..]);
        while (it.next()) |g| {
            if (start + g.start + g.len >= e.cursor) return .{ .start = start + g.start, .len = g.len };
        }
        unreachable;
    }
    fn snap(e: *Editor) void {
        // Inserting a joiner or removing a separator can fuse the two sides.
        if (e.cursor == 0 or e.cursor == e.bytes.items.len) return;
        if (e.bytes.items[e.cursor - 1] < 128 and e.bytes.items[e.cursor] < 128) return;
        const g = e.before();
        e.cursor = g.start + g.len;
    }
    fn insert(e: *Editor, a: A, s: []const u8) !Action {
        if (s.len > 65536 - e.bytes.items.len) return .too_long;
        try e.bytes.insertSlice(a, e.cursor, s);
        e.cursor += s.len;
        e.snap();
        return .none;
    }
    pub fn set(e: *Editor, a: A, s: []const u8) !void {
        e.clear();
        _ = try e.insert(a, s);
    }
    pub fn press(e: *Editor, a: A, k: v.Key, pasted: bool, busy: bool, now: i64) !Action {
        if (k.codepoint == v.Key.enter) {
            e.armed = null;
            if (pasted or k.mods.alt or k.mods.shift) return e.insert(a, "\n");
            return if (e.bytes.items.len != 0) .submit else .none;
        }
        if (!pasted and k.matches('c', .{ .ctrl = true })) {
            if (busy) {
                e.armed = null;
                return .cancel;
            }
            if (e.bytes.items.len != 0) {
                e.clear();
                return .none;
            }
            if (e.armed) |ms| if (now - ms >= 0 and now - ms <= 1500) return .exit;
            e.armed = now;
            return .hint;
        }
        e.armed = null;
        if (!pasted) {
            if (k.matches('t', .{ .ctrl = true })) return .thinking;
            if (k.matches('o', .{ .ctrl = true })) return .card;
            switch (k.codepoint) {
                v.Key.escape => return if (busy) .cancel else .none,
                v.Key.page_up => return .page_up,
                v.Key.page_down => return .page_down,
                v.Key.home, v.Key.end => {
                    const home = k.codepoint == v.Key.home;
                    const text = e.bytes.items;
                    if (text.len == 0) return if (home) .home else .end;
                    e.cursor = if (home) lineStart(text[0..e.cursor]) else mem.findScalarPos(u8, text, e.cursor, '\n') orelse text.len;
                    return .none;
                },
                v.Key.tab => return .complete,
                v.Key.left, v.Key.backspace => {
                    if (e.cursor == 0) return .none;
                    const g = e.before();
                    e.cursor = g.start;
                    if (k.codepoint == v.Key.backspace) {
                        try e.bytes.replaceRange(a, g.start, g.len, "");
                        e.snap();
                    }
                    return .none;
                },
                v.Key.right, v.Key.delete => {
                    var it = v.unicode.graphemeIterator(e.bytes.items[e.cursor..]);
                    const g = it.next() orelse return .none;
                    if (k.codepoint == v.Key.delete) {
                        try e.bytes.replaceRange(a, e.cursor, g.len, "");
                        e.snap();
                    } else e.cursor += g.len;
                    return .none;
                },
                else => {},
            }
        }
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
        if (k.text) |txt| {
            if (!std.unicode.utf8ValidateSlice(txt) or mem.findAny(u8, txt, "\r\n\x1b\x00") != null) return .none;
            return e.insert(a, txt);
        }
        if (k.codepoint >= 32 and (k.codepoint < 57344 or k.codepoint > 63743)) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(k.codepoint, &b) catch return .none;
            return e.insert(a, b[0..n]);
        }
        return .none;
    }
};
const Capture = struct {
    a: A,
    e: Editor = .{},
    submits: usize = 0,
    pages: usize = 0,
    queries: usize = 0,
    graphics: usize = 0,
    last: []const u8 = "",
    pub fn event(s: *Capture, vv: Event) !void {
        switch (vv) {
            .key => |v_| if (try s.e.press(s.a, v_.k, v_.pasted, false, 0) == .submit) {
                s.submits += 1;
                s.last = try s.a.dupe(u8, s.e.bytes.items);
                s.e.clear();
            },
            .wheel => s.pages += 1,
            .query => s.queries += 1,
            .keyboard => {},
            .graphics => s.graphics += 1,
        }
    }
};
test "fragmented paste and CRLF produce one multiline submit only after Enter" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var h: Capture = .{ .a = ar.allocator() };
    var s: Decoder = .{};
    for ("\x1b[200~a\r\n中\nb\x1b[201~") |b| try s.feed(&h, &.{b});
    try std.testing.expectEqual(@as(usize, 0), h.submits);
    try s.feed(&h, "\r\x1b[<64;1;1M\x1b]7501;?\x1b\\");
    try std.testing.expectEqualStrings("a\n中\nb", h.last);
    try std.testing.expectEqual(@as(usize, 1), h.pages);
    try std.testing.expectEqual(@as(usize, 1), h.queries);
}
test "interrupt policy: busy cancels; empty idle editor needs two Ctrl-C within 1.5s" {
    const t = std.testing;
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    const ctrl: v.Key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } };
    try t.expectEqual(Action.cancel, try e.press(t.allocator, ctrl, false, true, 0));
    try e.set(t.allocator, "typed");
    try t.expectEqual(Action.none, try e.press(t.allocator, ctrl, false, false, 10));
    try t.expectEqual(Action.hint, try e.press(t.allocator, ctrl, false, false, 20));
    try t.expectEqual(Action.hint, try e.press(t.allocator, ctrl, false, false, 1521));
    try t.expectEqual(Action.exit, try e.press(t.allocator, ctrl, false, false, 3021));
}
test "fuzz input framing: arbitrary chunks, truncated escapes and bracketed paste" {
    try std.testing.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, s: *std.testing.Smith) !void {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var dec: Decoder = .{};
    var h: Capture = .{ .a = a };
    var raw: [600]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, raw.len);
    s.bytes(raw[0..n]);
    try dec.feed(&h, raw[0..n]);
    try dec.expire(&h);
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.e.bytes.items));
    dec = .{};
    h = .{ .a = a };
    const script = "\x1b[200~one\r\n两\nthree\x1b[201~";
    var i: usize = 0;
    while (i < script.len) {
        const j = @min(script.len, i + s.valueRangeAtMost(u8, 1, 12));
        try dec.feed(&h, script[i..j]);
        i = j;
    }
    try std.testing.expectEqual(@as(usize, 0), h.submits);
    try dec.feed(&h, "\r");
    try std.testing.expectEqualStrings("one\n两\nthree", h.last);
}

test "composer arrows and deletion preserve combining and ZWJ grapheme boundaries" {
    const t = std.testing;
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    for ([_][]const u8{ "e\u{301}", "👩‍🚀" }) |glyph| {
        try e.set(t.allocator, "a");
        _ = try e.insert(t.allocator, glyph);
        _ = try e.insert(t.allocator, "b");
        for ([_]u21{ v.Key.left, v.Key.left, v.Key.right, v.Key.backspace }, [_]usize{ 1 + glyph.len, 1, 1 + glyph.len, 1 }) |key, pos| {
            _ = try e.press(t.allocator, .{ .codepoint = key }, false, false, 0);
            try t.expectEqual(pos, e.cursor);
        }
        try t.expectEqualStrings("ab", e.bytes.items);
        _ = try e.insert(t.allocator, glyph);
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.left }, false, false, 0);
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.delete }, false, false, 0);
        try t.expectEqualStrings("ab", e.bytes.items);
        try t.expectEqual(@as(usize, 1), e.cursor);
    }
    try e.set(t.allocator, "👩🚀");
    _ = try e.press(t.allocator, .{ .codepoint = v.Key.left }, false, false, 0);
    _ = try e.insert(t.allocator, "\u{200d}");
    try t.expectEqual(e.bytes.items.len, e.cursor);
}

test "only a complete successful Kitty APC advertises graphics" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(t.allocator);
    var d: Decoder = .{};
    try d.feed(&h, "\x1b_Gi=1;EINVAL\x1b\\\x1b]Gi=1;OK\x07");
    try t.expectEqual(@as(usize, 0), h.graphics);
    for ("\x1b_Gi=1;OK\x1b\\") |b| try d.feed(&h, &.{b});
    try t.expectEqual(@as(usize, 1), h.graphics);
    try t.expectEqual(@as(usize, 0), h.e.bytes.items.len);
}
