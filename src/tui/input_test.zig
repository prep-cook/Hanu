const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const mem = std.mem;

const decoder = @import("decoder.zig");
const Decoder = decoder.Decoder;
const Event = decoder.Event;
const Mouse = decoder.Mouse;
const Editor = @import("editor.zig").Editor;
const Action = @import("editor.zig").Action;

const Capture = struct {
    a: A,
    e: Editor = .{},
    submits: usize = 0,
    refused: usize = 0,
    pages: usize = 0,
    mouse: ?Mouse = null,
    queries: usize = 0,
    cursor: ?[2]u16 = null,
    light: ?bool = null,
    last: []const u8 = "",

    pub fn event(s: *Capture, vv: Event) !void {
        switch (vv) {
            .key => |v_| if (try s.e.press(s.a, v_.k, v_.pasted, false, 0) == .submit) {
                s.submits += 1;
                s.last = try s.e.expand(s.a) orelse try s.a.dupe(u8, s.e.bytes.items);
                s.e.clear(s.a);
            },
            .mouse => |mouse| {
                s.mouse = mouse;
                if (mouse.kind == .wheel_up or mouse.kind == .wheel_down) s.pages += 1;
            },
            .query => s.queries += 1,
            .keyboard, .focus_in, .focus_out, .graphics => {},
            .paste_start => s.e.startPaste(),
            .paste_end => s.refused += @intFromBool(try s.e.endPaste(s.a) == .too_long),
            .invalid_text => {},
            .unbound => s.e.interrupt(),
            .cursor_position => |p| s.cursor = .{ p.row, p.col },
            .background => |light| s.light = light,
        }
    }
};

test "a cursor position reply is a position only while a request is pending" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    try d.feed(&h, "\x1b[12;1R");
    try t.expect(h.cursor == null);
    d.cpr_pending = 1;
    for ("\x1b[24;80R") |b| try d.feed(&h, &.{b});
    try t.expectEqual([2]u16{ 23, 79 }, h.cursor.?);
    try t.expectEqual(0, d.cpr_pending);
    h.cursor = null;
    d.cpr_pending = 1;
    try d.feed(&h, "\x1b[0;1R\x1b[1;2;3R");
    try t.expect(h.cursor == null and d.cpr_pending == 1);
    try t.expectEqual(0, h.e.bytes.items.len);
}

test "a background reply is light or dark, never text, however it is split" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    for ([_]struct { []const u8, ?bool }{
        .{ "rgb:ffff/ffff/ffff", true },
        .{ "rgb:fafa/f4f4/eded\x07", true },
        .{ "rgb:0000/0000/0000", false },
        .{ "rgb:1919/1717/2424", false },
        .{ "rgba:ffff/ffff/ffff/8000", true },
        .{ "rgb:f/f/f", true },
        .{ "rgb:0000/0000/ffff", false }, // blue is dark
        .{ "rgb:ffff/ffff", null },
        .{ "rgb:fffff/fffff/fffff", null },
        .{ "rgb:/ff/ff", null },
        .{ "cmyk:0/0/0/0", null },
        .{ "?", null },
    }) |case| {
        h.light = null;
        const reply = try t.allocator.print("a\x1b]11;{s}{s}b", .{ case[0], if (mem.endsWith(u8, case[0], "\x07")) "" else "\x1b\\" });
        defer t.allocator.free(reply);
        for (reply) |b| try d.feed(&h, &.{b});
        try t.expectEqual(case[1], h.light);
        try t.expectEqualStrings("ab", h.e.bytes.items);
        h.e.clear(h.a);
    }
}

test "SGR 1006 fragmented coordinates, modifiers, motion and wheel" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    for ([_]struct { []const u8, Mouse }{
        .{ "28;1;4M", .{
            .kind = .press,
            .button = .left,
            .col = 0,
            .row = 3,
            .shift = true,
            .alt = true,
            .ctrl = true,
        } },
        .{ "17;5;1m", .{ .kind = .release, .button = .middle, .col = 4, .row = 0, .ctrl = true } },
        .{ "42;2;7M", .{ .kind = .drag, .button = .right, .col = 1, .row = 6, .alt = true } },
        .{ "35;65535;1M", .{ .kind = .move, .button = .none, .col = 65534, .row = 0 } },
        .{ "68;1;2M", .{ .kind = .wheel_up, .button = .none, .col = 0, .row = 1, .shift = true } },
        .{ "65;3;4M", .{ .kind = .wheel_down, .button = .none, .col = 2, .row = 3 } },
    }) |case| {
        try d.feed(&h, "\x1b[<");
        for (case[0]) |b| try d.feed(&h, &.{b});
        try t.expectEqualDeep(case[1], h.mouse.?);
    }
    try t.expectEqual(2, h.pages);
    try t.expectEqual(0, h.e.bytes.items.len);
}

test "malformed, oversized and incomplete SGR mouse frames never become editor text" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    const long: [600]u8 = @splat('1');
    for ([_][]const u8{ "0;0;1M", "1;2;0m", "64;1;65536M", "0;1;2;3M", "0;1M", "0;;1M", "64;1;1m", "66;2;3M", "128;1;2M", "0;1_2;2M", "x;3;4M", "0;1;" ++ long ++ "M", "", "16;2;", &long }) |bad| {
        try d.feed(&h, "\x1b[<");
        try d.feed(&h, bad);
        try d.expire(&h);
    }
    try d.feed(&h, "ok");
    try t.expect(h.mouse == null);
    try t.expectEqualStrings("ok", h.e.bytes.items);
}

test "bracketed paste never emits mouse events for SGR clicks" {
    var h: Capture = .{ .a = std.testing.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    for ("\x1b[200~\x1b[<0;78;12M\x1b[<0;78;12m\x1b[201~") |b| try d.feed(&h, &.{b});
    try std.testing.expect(h.mouse == null);
    try std.testing.expect(std.mem.find(u8, h.e.bytes.items, "[<0;78;12M") != null);
}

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
    try h.e.remember(a, "a\n界e\u{301}👩‍🚀");
    var raw: [600]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, raw.len);
    s.bytes(raw[0..n]);
    try dec.feed(&h, raw[0..n]);
    try dec.expire(&h);
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.e.bytes.items));
    try std.testing.expect(h.e.cursor <= h.e.bytes.items.len);
    try std.testing.expectEqual(h.e.extraIn(h.e.bytes.items), h.e.extra);
    if (h.e.cursor > 0) {
        const g = h.e.before();
        try std.testing.expectEqual(h.e.cursor, g.start + g.len);
    }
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

test "complete, fragmented and overlong APC replies never enter the editor" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(t.allocator);
    var d: Decoder = .{};
    try d.feed(&h, "\x1b_Gi=1;EINVAL\x1b\\\x1b]Gi=1;OK\x07");
    for ("\x1b_Gi=1;OK\x1b\\") |b| try d.feed(&h, &.{b});
    try d.feed(&h, "\x1b_" ++ @as([1021]u8, @splat('x')) ++ "\x1b");
    try d.feed(&h, "\\a");
    try t.expectEqualStrings("a", h.e.bytes.items);
    try t.expect(h.submits == 0 and h.queries == 0 and h.cursor == null);
}

test "vertical arrows retain display column across short lines and whole graphemes" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const mixed = "界e\u{301}👩‍🚀";
    const prefix = mixed ++ "!\nx\n";
    try h.e.set(h.a, prefix ++ "12345");
    try dec.feed(&h, "\x1b[A");
    try t.expectEqual(prefix.len - 1, h.e.cursor);
    try dec.feed(&h, "\x1b[A");
    try t.expectEqual(mixed.len, h.e.cursor);
    try dec.feed(&h, "\x1b[B\x1b[B");
    try t.expectEqual(prefix.len + 5, h.e.cursor);
    try dec.feed(&h, "\x1b[D\x1b[A\x1b[A"); // column 4 falls inside the ZWJ emoji
    try t.expectEqual("界e\u{301}".len, h.e.cursor);
    try dec.feed(&h, "\x1b[C!");
    try t.expectEqualStrings(mixed ++ "!!\nx\n12345", h.e.bytes.items);
}

test "history crosses multiline entries and restores only an untouched draft" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const up = "\x1b[A";
    const down = "\x1b[B";
    try h.e.remember(h.a, "older\nline");
    try h.e.remember(h.a, "newer\nentry");
    try h.e.set(h.a, "界here\nab");
    try dec.feed(&h, up ++ up);
    try t.expectEqualStrings("newer\nentry", h.e.bytes.items);
    try dec.feed(&h, up ++ up);
    try t.expectEqualStrings("older\nline", h.e.bytes.items);
    try dec.feed(&h, down ++ down);
    try t.expectEqualStrings("界here\nab", h.e.bytes.items);
    try t.expectEqual("界".len, h.e.cursor);
    for ([_][]const u8{ "!", "\x7f", "\x01\x1b[3~", "\x03", "\t", "\x17", "\x15", "\x01\x0b", "\x1b[200~paste\x1b[201~" }) |edit| {
        try h.e.set(h.a, "draft");
        try dec.feed(&h, up);
        try dec.feed(&h, edit);
        try dec.feed(&h, down);
        try t.expect(h.e.draft == null and !mem.eql(u8, "draft", h.e.bytes.items));
        try t.expectEqualStrings("newer\nentry", h.e.history.items[1]);
    }
}

test "history skips empty and adjacent duplicates and evicts by count and bytes" {
    const t = std.testing;
    const a = t.allocator;
    var e: Editor = .{};
    defer e.deinit(a);
    for (0..129) |i| {
        var buf: [4]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try e.remember(a, text);
        try e.remember(a, "");
        try e.remember(a, text);
    }
    try t.expectEqual(128, e.history.items.len);
    try t.expectEqualStrings("1", e.history.items[0]);
    try t.expectEqualStrings("128", e.history.items[127]);
    const large = try a.alloc(u8, 256 * 1024 + 1);
    defer a.free(large);
    @memset(large, 'a');
    for ("abab") |ch| {
        large[0] = ch;
        try e.remember(a, large[0..65536]);
    }
    try t.expectEqual(4, e.history.items.len);
    try t.expectEqual(256 * 1024, e.history_bytes);
    try e.remember(a, "z");
    try e.remember(a, large);
    try t.expectEqual(4, e.history.items.len);
    try t.expectEqual('b', e.history.items[0][0]);
    try t.expectEqualStrings("z", e.history.items[3]);
    try t.expectEqual(3 * 65536 + 1, e.history_bytes);
    try e.remember(a, large[1..]);
    try t.expectEqual(1, e.history.items.len);
    _ = try e.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try t.expectEqual(Action.too_long, try e.press(a, .{ .codepoint = 'z' }, false, false, 0));
    try t.expectEqual(Action.too_long, try e.press(a, .{ .codepoint = v.Key.enter }, false, false, 0));
}

test "terminal line edits and fragmented word keys never split graphemes" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const word = "e\u{301}👩‍🚀";
    const start = "head\n";
    const left = start ++ "界  ";
    const line = left ++ word;
    try h.e.set(h.a, line ++ "\ntail");
    try dec.feed(&h, "\x1b[A\x01");
    try t.expectEqual(start.len, h.e.cursor);
    try dec.feed(&h, "\x05");
    try t.expectEqual(line.len, h.e.cursor);
    for ([_][]const u8{ "\x1b[1;5D", "\x1b[1;3D", "\x1bb", "\x1bB" }, [_][]const u8{ "\x1b[1;5C", "\x1b[1;3C", "\x1bf", "\x1bF" }) |back, forward| {
        for (back) |b| try dec.feed(&h, &.{b});
        try t.expectEqual(left.len, h.e.cursor);
        for (forward) |b| try dec.feed(&h, &.{b});
        try t.expectEqual(line.len, h.e.cursor);
    }
    try dec.feed(&h, "\x1bb\x15");
    try t.expectEqualStrings(start ++ word ++ "\ntail", h.e.bytes.items);
    try dec.feed(&h, "\x0b");
    try t.expectEqualStrings(start ++ "\ntail", h.e.bytes.items);
    for ([_][]const u8{ "\x17", "\x1b\x7f", "\x1b\x08" }) |erase| {
        try h.e.set(h.a, line ++ " \u{3000}");
        try dec.feed(&h, erase);
        try t.expectEqualStrings(left, h.e.bytes.items);
    }
    try h.e.remember(h.a, "ignored");
    for ("\x1bq\x1b界\x1b(B\x1b[999~\x1b[999A\x1b[?25h\x1b]2;ignored\x07\x1c") |b| try dec.feed(&h, &.{b});
    try t.expectEqualStrings(left, h.e.bytes.items);
}

test "busy Ctrl-C and Esc preserve the stashed history draft and cursor" {
    const t = std.testing;
    for ([_]v.Key{ .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, .{ .codepoint = v.Key.escape } }) |key| {
        var e: Editor = .{};
        defer e.deinit(t.allocator);
        try e.remember(t.allocator, "history");
        try e.set(t.allocator, "界draft");
        e.cursor = "界".len;
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.up }, false, true, 0);
        try t.expectEqualStrings("history", e.bytes.items);
        try t.expectEqual(Action.cancel, try e.press(t.allocator, key, false, true, 1));
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.down }, false, false, 2);
        try t.expectEqualStrings("界draft", e.bytes.items);
        try t.expectEqual("界".len, e.cursor);
        try t.expect(e.draft == null);
    }
}

test "kill ring: Ctrl+Y yanks the newest kill and Alt+Y cycles only right after a yank" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqual(0, h.e.bytes.items.len);
    try h.e.set(h.a, "one two three");
    try dec.feed(&h, "\x17\x17");
    try t.expectEqualStrings("one ", h.e.bytes.items);
    try dec.feed(&h, "\x19");
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("one three", h.e.bytes.items);
    try t.expectEqual("one three".len, h.e.cursor);
    try dec.feed(&h, "\x1b[121;3u"); // Kitty Alt+Y wraps to the newest
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try dec.feed(&h, "\x1b[D\x1by");
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try h.e.set(h.a, "head\ntail");
    h.e.cursor = 2;
    try dec.feed(&h, "\x0b\x15");
    try t.expectEqualStrings("\ntail", h.e.bytes.items);
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqualStrings("ad\ntail", h.e.bytes.items);
    try h.e.set(h.a, "x界y");
    try dec.feed(&h, "\x7f\x1b[D\x1b[3~\x19");
    try t.expectEqualStrings("xhe", h.e.bytes.items);
    try h.e.set(h.a, "a b");
    try dec.feed(&h, "\x1b\x7f\x19\x19");
    try t.expectEqualStrings("a bb", h.e.bytes.items);
}

test "undo coalesces each typed word and restores erased text with its cursor" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "hello world");
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("hello ", h.e.bytes.items);
    try dec.feed(&h, "\x1b[47;5u"); // Kitty Ctrl+/
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try h.e.set(h.a, "alpha beta gamma");
    h.e.cursor = "alpha beta".len;
    try dec.feed(&h, "\x17");
    try t.expectEqualStrings("alpha  gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1b[55;5u"); // Kitty Ctrl+7
    try t.expectEqualStrings("alpha beta gamma", h.e.bytes.items);
    try t.expectEqual("alpha beta".len, h.e.cursor);
    // Backspace and a paste are one step each.
    try dec.feed(&h, "\x7f\x1b[200~x\ny\x1b[201~");
    try t.expectEqualStrings("alpha betx\ny gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1b[45:95;6u"); // Kitty Ctrl+Shift+- reports '_' as shifted
    try t.expectEqualStrings("alpha bet gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("alpha beta gamma", h.e.bytes.items);
    try t.expectEqual("alpha beta".len, h.e.cursor);
}

test "set, clear, submit and history recall reset undo" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "abc\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "abc");
    try h.e.set(h.a, "/theme moon");
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("/theme moon", h.e.bytes.items);
    try dec.feed(&h, "x\x03\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "sent\r\x1f");
    h.a.free(h.last);
    try t.expectEqualStrings("", h.e.bytes.items);
    try h.e.remember(h.a, "older");
    try dec.feed(&h, "draft\x1b[A\x1f");
    try t.expectEqualStrings("older", h.e.bytes.items);
    try dec.feed(&h, "\x1b[B\x1f");
    try t.expectEqualStrings("draft", h.e.bytes.items);
}

test "kill ring and undo stack stay bounded; forget drops undo" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    for (0..100) |_| try dec.feed(&h, "x\x1b[D");
    try t.expectEqual(Editor.undo_depth, h.e.undo.items.len);
    for (0..100) |_| try dec.feed(&h, "\x1f");
    try t.expectEqual(100 - Editor.undo_depth, h.e.bytes.items.len);
    try t.expectEqual(0, h.e.undo_bytes);
    const big: [60 * 1024]u8 = @splat('b');
    try h.e.set(h.a, &big);
    for (0..Editor.undo_depth) |_| try dec.feed(&h, "\x7f");
    try t.expect(h.e.undo_bytes <= Editor.undo_budget and h.e.undo.items.len == Editor.undo_budget / big.len);
    for (0..20) |i| {
        var buf: [4]u8 = undefined;
        try h.e.set(h.a, try std.fmt.bufPrint(&buf, "k{d}", .{i}));
        try dec.feed(&h, "\x15");
    }
    try t.expectEqual(Editor.ring, h.e.kills.items.len);
    try dec.feed(&h, "\x19");
    try t.expectEqualStrings("k19", h.e.bytes.items);
    for (0..Editor.ring - 1) |_| try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("k12", h.e.bytes.items);
    try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("k19", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "gone\x7f\x7f\x7f\x7f");
    h.e.forget(h.a); // what queued-input recall does before loading its text
    try dec.feed(&h, "\x1f");
    try t.expectEqual(0, h.e.bytes.items.len);
    try t.expectEqual(0, h.e.undo.items.len);
}

test "undo after a yank and its Alt+Y swap restores the draft and cursor" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one 界界 \u{e9} tail");
    h.e.cursor = "one 界界 \u{e9}".len;
    try dec.feed(&h, "\x17\x17");
    try t.expectEqualStrings("one  tail", h.e.bytes.items);
    try t.expectEqual(4, h.e.cursor);
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqualStrings("one \u{e9} tail", h.e.bytes.items);
    try t.expectEqual("one \u{e9}".len, h.e.cursor);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one  tail", h.e.bytes.items);
    try t.expectEqual(4, h.e.cursor);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one 界界  tail", h.e.bytes.items);
    try t.expectEqual("one 界界 ".len, h.e.cursor);
}

test "a new paste starts a new undo step even when its delimiters split across reads" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    for ([_][]const u8{ "\x1b[200~o", "ne\x1b[20", "1~\x1b[2", "00~two\x1b[201~" }) |chunk| try dec.feed(&h, chunk);
    try t.expectEqualStrings("onetwo", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
}

test "unbound keys end a yank chain; terminal replies do not" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17");
    for ([_][]const u8{ "\x1bq", "\x1b\x01", "\x1bOP", "\x1c" }) |key| {
        try h.e.set(h.a, "");
        try dec.feed(&h, "\x19");
        try dec.feed(&h, key);
        try dec.feed(&h, "\x1by");
        try t.expectEqualStrings("one ", h.e.bytes.items);
    }
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b[<0;1;1M\x1b[I\x1b[?62;4c\x1b]11;rgb:0/0/0\x07\x1b[?1u\x1by");
    try t.expectEqualStrings("two", h.e.bytes.items);
}

test "ESC y split across reads is Alt+Y before expire and Esc, y after; pasted ESC y and 0x1f stay text" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17\x19\x1b");
    try dec.feed(&h, "y");
    try t.expectEqualStrings("two", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b");
    try dec.expire(&h);
    try dec.feed(&h, "y");
    try t.expectEqualStrings("one y", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b[200~a\x1byb\x1fc\x1b[201~");
    try t.expectEqualStrings("one aybc", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one ", h.e.bytes.items);
}

test "legacy Shift+Tab ends a yank chain, even split across reads" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17");
    for ([_][]const []const u8{ &.{"\x1b[Z"}, &.{ "\x1b", "[", "Z" } }) |chunks| {
        try h.e.set(h.a, "");
        try dec.feed(&h, "\x19");
        for (chunks) |chunk| try dec.feed(&h, chunk);
        try dec.feed(&h, "\x1by");
        try t.expectEqualStrings("one ", h.e.bytes.items);
    }
}

test "Ctrl+R narrows history case-insensitively, steps to older matches and Enter only loads the match" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    for ([_][]const u8{ "zig build test", "fix the failing Test\nin root.zig", "deploy", "run the TESTS again" }) |text| try h.e.remember(h.a, text);
    try h.e.set(h.a, "draft");
    try dec.feed(&h, "\x12e");
    try t.expectEqualStrings("draft", h.e.bytes.items);
    try t.expectEqual(Editor.Tally{ .rank = 1, .total = 4 }, h.e.tally());
    try dec.feed(&h, "p");
    try t.expectEqual(Editor.Tally{ .rank = 1, .total = 1 }, h.e.tally());
    try dec.feed(&h, "\x7f\x7fTes\x12");
    try t.expectEqual(Editor.Tally{ .rank = 2, .total = 3 }, h.e.tally());
    try dec.feed(&h, "\x12\x12\x1b[B\r");
    try t.expectEqual(0, h.submits);
    try t.expectEqualStrings("fix the failing Test\nin root.zig", h.e.bytes.items);
    try t.expect(h.e.search == null);
    // The loaded match behaves like a history recall: Down returns to the draft.
    try dec.feed(&h, "\x1b[B\x1b[B");
    try t.expectEqualStrings("run the TESTS again", h.e.bytes.items);
    try dec.feed(&h, "\x1b[B");
    try t.expectEqualStrings("draft", h.e.bytes.items);
    // Any other key takes the match and then acts.
    try dec.feed(&h, "\x12bui\x01#");
    try t.expectEqualStrings("#zig build test", h.e.bytes.items);
}

test "Esc and Ctrl+G restore the draft and cursor; no match keeps the draft" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.remember(h.a, "deploy 界");
    for ([_][]const u8{ "\x1b", "\x07", "zzz\r", "\x03" }) |exit| {
        try h.e.set(h.a, "界 draft");
        h.e.cursor = "界".len;
        try dec.feed(&h, "\x12de");
        try dec.feed(&h, exit);
        try dec.expire(&h);
        try t.expect(h.e.search == null);
        try t.expectEqualStrings("界 draft", h.e.bytes.items);
        try t.expectEqual("界".len, h.e.cursor);
    }
    try t.expectEqual(0, h.submits);
    try dec.feed(&h, "\x12zz");
    try t.expectEqual(Editor.Tally{}, h.e.tally());
    try t.expect(h.e.search.?.at == null);
    try t.expectEqual(Action.cancel, try h.e.press(h.a, .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, false, true, 0));
    try t.expect(h.e.search == null);
    try t.expectEqualStrings("界 draft", h.e.bytes.items);
}

test "keys with no editor binding keep the search open; bound keys load the match, then act" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.remember(h.a, "deploy");
    try h.e.set(h.a, "draft");
    try dec.feed(&h, "\x12d");
    // Ctrl+X, Alt+X (CSI u), Insert, F5.
    for ([_][]const u8{ "\x18", "\x1b[120;3u", "\x1b[2~", "\x1b[15~" }) |key| {
        try dec.feed(&h, key);
        try t.expect(h.e.search != null);
        try t.expectEqualStrings("d", h.e.search.?.query());
        try t.expectEqualStrings("draft", h.e.bytes.items);
    }
    try dec.feed(&h, "e");
    try t.expectEqual(Editor.Tally{ .rank = 1, .total = 1 }, h.e.tally());
    for ([_]struct { []const u8, usize }{ .{ "\x01", 0 }, .{ "\x1b[D", "deplo".len } }) |case| {
        try h.e.set(h.a, "draft");
        try dec.feed(&h, "\x12de");
        try dec.feed(&h, case[0]);
        try t.expect(h.e.search == null);
        try t.expectEqualStrings("deploy", h.e.bytes.items);
        try t.expectEqual(case[1], h.e.cursor);
    }
}

fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        @setEvalBranchQuota(100_000);
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &out;
}

fn pasteInto(h: *Capture, dec: *Decoder, text: []const u8) !void {
    try dec.feed(h, "\x1b[200~");
    try dec.feed(h, text);
    try dec.feed(h, "\x1b[201~");
}

test "a paste of 20 lines or 2048 bytes becomes one placeholder; 19 lines or 2047 bytes stay text" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const lines19 = comptime rep("row\n", 18) ++ "row";
    const bytes2047 = @as([2047]u8, @splat('x'));
    for ([_][]const u8{ lines19, lines19 ++ "\nrow", &bytes2047, bytes2047 ++ "x" }, 0..) |text, i| {
        h.e.clear(h.a);
        try pasteInto(&h, &dec, text);
        if (i % 2 == 0) {
            try t.expectEqualStrings(text, h.e.bytes.items);
            continue;
        }
        try t.expectEqualStrings("\u{100000}", h.e.bytes.items);
        try t.expectEqual(4, h.e.cursor);
        var buf: [32]u8 = undefined;
        try t.expectEqualStrings(if (i == 1) "[pasted 20 lines]" else "[pasted 2 KiB]", h.e.label(&buf, .{ .text = "", .slot = 0 }, .en));
        const width = h.e.label(&buf, .{ .text = "", .slot = 0 }, .en).len;
        for (std.enums.values(@import("hanu_model").Language)) |lang| try t.expectEqual(width, @import("theme.zig").width(h.e.label(&buf, .{ .text = "", .slot = 0 }, lang)));
    }
    // A trailing newline does not count as another line.
    h.e.clear(h.a);
    try pasteInto(&h, &dec, rep("row\n", 19));
    try t.expectEqualStrings(rep("row\n", 19), h.e.bytes.items);
}

test "a placeholder moves, deletes and undoes as one unit" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const text = rep("line\n", 20);
    const token = "\u{100000}";
    try h.e.set(h.a, "ab");
    h.e.cursor = 1;
    try pasteInto(&h, &dec, text);
    try t.expectEqualStrings("a" ++ token ++ "b", h.e.bytes.items);
    try dec.feed(&h, "\x1b[D");
    try t.expectEqual(1, h.e.cursor);
    try dec.feed(&h, "\x1b[C");
    try t.expectEqual(1 + token.len, h.e.cursor);
    try dec.feed(&h, "\x7f");
    try t.expectEqualStrings("ab", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("a" ++ token ++ "b", h.e.bytes.items);
    try t.expectEqual(1 + token.len, h.e.cursor);
    try dec.feed(&h, "\x1b[D\x1b[3~");
    try t.expectEqualStrings("ab", h.e.bytes.items);
    try t.expectEqual(0, h.e.extra);
    try dec.feed(&h, "\x1f");
    try t.expectEqual(text.len - 4, h.e.extra);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("ab", h.e.bytes.items); // the paste itself is one step
    try t.expectEqual(0, h.e.extra);
    // Ctrl+W, Ctrl+K and Ctrl+U never split it; the kill ring keeps the pasted text.
    try h.e.set(h.a, "ab ");
    try pasteInto(&h, &dec, text);
    try dec.feed(&h, " c\x17\x17");
    try t.expectEqualStrings("ab ", h.e.bytes.items);
    try dec.feed(&h, "\x1f\x01\x0b");
    try t.expectEqual(0, h.e.bytes.items.len);
    try dec.feed(&h, "\x1f\x05\x15");
    try t.expectEqual(0, h.e.bytes.items.len);
    try dec.feed(&h, "\x19");
    try t.expectEqualStrings("ab " ++ text ++ " ", h.e.bytes.items);
    try t.expectEqual(0, h.e.extra);
}

test "placeholders expand on send, including two pastes and CJK text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var h: Capture = .{ .a = ar.allocator() };
    var dec: Decoder = .{};
    const log = comptime rep("日志 第一行\r\n", 20);
    const wide = comptime rep("界", 683);
    try dec.feed(&h, "看 ");
    try pasteInto(&h, &dec, log);
    try dec.feed(&h, " 和 ");
    try pasteInto(&h, &dec, wide);
    try t.expectEqualStrings("看 \u{100000} 和 \u{100001}", h.e.bytes.items);
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("[pasted 3 KiB]", h.e.label(&buf, .{ .text = "", .slot = 1 }, .en));
    try dec.feed(&h, "\r");
    try t.expectEqual(1, h.submits);
    try t.expectEqualStrings(comptime "看 " ++ rep("日志 第一行\n", 20) ++ " 和 " ++ wide, h.last);
    // Submit frees the pastes; a typed Plane 16 character never acts as one.
    try t.expectEqual(0, h.e.pastes.items.len);
    try dec.feed(&h, "\u{100000}\r");
    try t.expectEqualStrings("\u{fffd}", h.last);
}

test "a paste inside a search query stays text; placeholders count toward the 64 KiB limit" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.remember(h.a, "row row");
    try dec.feed(&h, "\x12");
    try pasteInto(&h, &dec, rep("row\n", 30));
    try t.expectEqualStrings(rep("row", 30), h.e.search.?.query());
    try t.expectEqual(0, h.e.pastes.items.len);
    try dec.feed(&h, "\x1b");
    try dec.expire(&h);
    const big = @as([Editor.limit - 10]u8, @splat('y'));
    try pasteInto(&h, &dec, &big);
    try t.expectEqual(4, h.e.bytes.items.len);
    try pasteInto(&h, &dec, &@as([20]u8, @splat('z')));
    try t.expectEqual(4, h.e.bytes.items.len);
    try t.expectEqual(1, h.refused);
    try pasteInto(&h, &dec, "zzzzzzzzzz");
    try t.expectEqual(4 + 10, h.e.bytes.items.len);
    try t.expectEqual(Action.too_long, try h.e.press(h.a, .{ .codepoint = 'q', .text = "qqqqqqqqqqq" }, false, false, 0));
}

test "a paste that does not fit whole is refused and leaves the draft" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const full = @as([Editor.limit - 1]u8, @splat('y'));
    try h.e.set(h.a, &full);
    try pasteInto(&h, &dec, "好X");
    try t.expectEqualStrings(&full, h.e.bytes.items);
    h.e.clear(h.a);
    try dec.feed(&h, "ab\x1b[D");
    try pasteInto(&h, &dec, &@as([Editor.limit * 3]u8, @splat('z')));
    try t.expectEqualStrings("ab", h.e.bytes.items);
    try t.expect(h.e.cursor == 1 and h.refused == 2 and h.e.pastes.items.len == 0);
}

test "a paste goes in as one piece before text it could join" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "🇺🇸");
    h.e.cursor = 0;
    try pasteInto(&h, &dec, "🇨🇦");
    try t.expectEqualStrings("🇨🇦🇺🇸", h.e.bytes.items);
    try t.expectEqual("🇨🇦".len, h.e.cursor);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("🇺🇸", h.e.bytes.items);
}

test "a paste whose opener expired in pieces never submits" {
    const t = std.testing;
    const text = "\x1b[200~one\ntwo\x1b[201~";
    // Bit `i` of `cuts`: the wait after byte `i` of the opener outlasts the deadline.
    for (0..1 << 5) |cuts| {
        var h: Capture = .{ .a = t.allocator };
        defer h.e.deinit(h.a);
        var dec: Decoder = .{};
        for (text, 0..) |b, i| {
            try dec.feed(&h, &.{b});
            if (i < 5 and cuts >> @intCast(i) & 1 != 0) try dec.expire(&h);
        }
        try t.expect(h.submits == 0 and dec.late == 0);
        try t.expectEqualStrings("one\ntwo", h.e.bytes.items);
    }
    // After Escape, `[` is text as soon as anything else follows.
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "\x1b");
    try dec.expire(&h);
    try dec.feed(&h, "[");
    try dec.expire(&h);
    try t.expectEqual(0, h.e.bytes.items.len);
    try dec.feed(&h, "x\x1b");
    try dec.expire(&h);
    try dec.feed(&h, "[2x");
    try t.expectEqualStrings("[x[2x", h.e.bytes.items);
}

test "a terminal reply whose ESC expired is still a reply" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{ .cpr_pending = 1 };
    for ([_][]const u8{ "]11;rgb:ffff/ffff/ffff\x07", "[24;80R" }) |rest| {
        try dec.feed(&h, "\x1b");
        try dec.expire(&h);
        try dec.feed(&h, rest);
    }
    try t.expect(h.light.? and h.e.bytes.items.len == 0 and dec.cpr_pending == 0);
    try t.expectEqual([2]u16{ 23, 79 }, h.cursor.?);
}

test "text recalled from history never aliases a live placeholder" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var h: Capture = .{ .a = ar.allocator() };
    var dec: Decoder = .{};
    try h.e.remember(h.a, "a\u{100000}b");
    for ([_][]const u8{ "\x1b[A", "\x12a\r" }) |load| {
        try pasteInto(&h, &dec, rep("row\n", 20));
        try dec.feed(&h, load);
        try t.expectEqualStrings("a\u{fffd}b", h.e.bytes.items);
        try dec.feed(&h, "\r");
        try t.expectEqualStrings("a\u{fffd}b", h.last);
    }
    try pasteInto(&h, &dec, rep("row\n", 20));
    _ = try h.e.insert(h.a, "\u{100000}");
    try t.expectEqualStrings("\u{100000}\u{fffd}", h.e.bytes.items);
}

test "a pasted tab stays one character four columns wide through moves, undo, history and search" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const code = "\tx\n12345\n\ta";
    try pasteInto(&h, &dec, code);
    try t.expectEqualStrings(code, h.e.bytes.items);
    try dec.feed(&h, "\x1b[A"); // column 5
    try t.expectEqual("\tx\n12345".len, h.e.cursor);
    try dec.feed(&h, "\x1b[D\x1b[A"); // column 4
    try t.expectEqual(1, h.e.cursor);
    try dec.feed(&h, "\x1b[D");
    try t.expectEqual(0, h.e.cursor);
    try dec.feed(&h, "\x1b[C\x7f");
    try t.expectEqualStrings(code[1..], h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings(code, h.e.bytes.items);
    try h.e.remember(h.a, code);
    h.e.clear(h.a);
    try dec.feed(&h, "\x12");
    try pasteInto(&h, &dec, "\ta");
    try dec.feed(&h, "\r");
    try t.expectEqualStrings(code, h.e.bytes.items);
    h.e.clear(h.a);
    const log = comptime rep("\ta\n", 20);
    try pasteInto(&h, &dec, log);
    const sent = (try h.e.expand(h.a)).?;
    defer h.a.free(sent);
    try t.expectEqualStrings(log, sent);
}

test "keypad keys of the kitty protocol are the main keys, modifiers kept" {
    const Keys = struct {
        k: v.Key = undefined,
        pub fn event(s: *@This(), e: Event) !void {
            s.k = e.key.k;
        }
    };
    const t = std.testing;
    var h: Keys = .{};
    var dec: Decoder = .{};
    const K = v.Key;
    for ([_]u21{ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '.', '/', '*', '-', '+', K.enter, '=', ',', K.left, K.right, K.up, K.down, K.page_up, K.page_down, K.home, K.end }, K.kp_0..) |want, cp| {
        var buf: [32]u8 = undefined;
        try dec.feed(&h, try std.fmt.bufPrint(&buf, "\x1b[{d}u", .{cp}));
        try t.expect(h.k.matchExact(want, .{}));
        try dec.feed(&h, try std.fmt.bufPrint(&buf, "\x1b[{d};133u", .{cp})); // Ctrl with Num Lock
        try t.expect(h.k.matches(want, .{ .ctrl = true }));
    }
    try dec.feed(&h, "\x1b[57426u");
    try t.expect(h.k.matchExact(K.delete, .{}));
    var c: Capture = .{ .a = t.allocator };
    defer c.e.deinit(c.a);
    defer t.allocator.free(c.last);
    try dec.feed(&c, "\x1b[57400u\x1b[57413u\x1b[57401u\x1b[57414;3u\x1b[57405u\x1b[57414u");
    try t.expectEqualStrings("1+2\n6", c.last);
    // The same codepoints as text are icon glyphs.
    try dec.feed(&c, "\u{e046}\x1b[200~\u{e046}\x1b[201~");
    try t.expectEqualStrings("\u{e046}\u{e046}", c.e.bytes.items);
}
