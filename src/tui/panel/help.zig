//! /help laid out for one width: the intro, groups of keys under headings
//! with their descriptions in one column, the note on the panels and the
//! warning. The text is plain, one line per row; a mark per row says how to
//! draw it, so the palette applies at paint time.

const std = @import("std");
const v = @import("vaxis");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const A = std.mem.Allocator;

pub const Role = enum { text, heading, warning };

/// Row style and byte offsets in the displayed and unwrapped help text.
pub const Mark = struct {
    role: Role = .text,
    bold: [2]u16 = .{ 0, 0 },
    indent: u16 = 0,
    start: usize = 0,
    source: usize = 0,
};

pub fn sourceOffset(marks: []const Mark, hit: usize) usize {
    var it = std.mem.reverseIterator(marks);
    while (it.next()) |m| {
        if (m.start <= hit) return m.source + (hit - m.start -| m.indent);
    }
    return 0;
}

pub fn displayOffset(marks: []const Mark, source: usize) usize {
    var it = std.mem.reverseIterator(marks);
    var next: usize = std.math.maxInt(usize);
    while (it.next()) |m| {
        if (m.source == source) return m.start;
        // Padding between a key and its description can disappear.
        if (m.source < source) return @min(next, m.start + m.indent + (source - m.source));
        next = m.start;
    }
    return 0;
}

/// Columns between the widest key and the descriptions.
const gap = 2;
/// Below this many columns for the descriptions, each goes under its key.
const narrow = 16;
/// The indent of a description under its key, and of the warning's next lines.
const hang = 2;

const Builder = struct {
    a: A,
    text: *std.ArrayList(u8),
    marks: *std.ArrayList(Mark),
    // In the unwrapped text all descriptions start in the same column.
    source: usize = 0,

    fn line(b: *Builder, indent: u16, parts: []const []const u8, mark: Mark) !void {
        if (b.marks.items.len != 0) try b.text.append(b.a, '\n');
        var row = mark;
        row.start = b.text.items.len;
        row.indent = indent;
        row.source = b.source;
        try b.text.appendNTimes(b.a, ' ', indent);
        for (parts) |p| try b.text.appendSlice(b.a, p);
        try b.marks.append(b.a, row);
        b.source += b.text.items.len - row.start - indent + 1;
    }

    /// `text` wrapped in `cols` columns, each line from `indent`.
    fn wrapped(b: *Builder, indent: u16, cols: u16, text: []const u8, role: Role) !void {
        var it: Lines = .{ .text = text, .cols = cols };
        try b.rest(&it, b.source, indent, role);
    }

    fn rest(b: *Builder, it: *Lines, base: usize, indent: u16, role: Role) !void {
        // A break can consume a space or split a word without consuming one.
        while (it.at < it.text.len) {
            b.source = base + it.at;
            try b.line(indent, &.{it.next().?}, .{ .role = role });
        }
        b.source = base + it.text.len + 1;
    }
};

/// Lay out `words` in `width` columns into `text`, rows split by `\n`, with
/// one mark per row in `marks`. No row is wider than `width`, except a key
/// wider than the window. Fullscreen chat has keys of its own.
pub fn build(a: A, words: *const i18n.Strings.Help, fullscreen: bool, width: u16, text: *std.ArrayList(u8), marks: *std.ArrayList(Mark)) !void {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    text.clearRetainingCapacity();
    marks.clearRetainingCapacity();
    var b: Builder = .{ .a = a, .text = text, .marks = marks };
    const w = @max(width, 1);
    try b.line(0, &.{}, .{});
    const intro = theme.width(words.intro[0]);
    if (intro + theme.width(words.intro[1]) + theme.width(words.intro[2]) <= w) {
        try b.line(0, &words.intro, .{ .bold = .{ intro, intro + theme.width(words.intro[1]) } });
    } else try b.wrapped(0, w, try std.mem.concat(tmp, u8, &words.intro), .text);
    var keys: u16 = 0;
    for (0..words.groups.len) |i| for (words.rows(i, fullscreen)) |r| {
        keys = @max(keys, theme.width(r.key));
    };
    // Descriptions share one column right of the widest key, or each goes
    // under its own key when that column would be too narrow.
    const column = keys + gap;
    const beside = w >= column + narrow;
    for (words.groups, 0..) |g, i| {
        try b.line(0, &.{}, .{});
        try b.line(0, &.{g.title}, .{ .role = .heading });
        for (words.rows(i, fullscreen)) |r| {
            const key = theme.width(r.key);
            const bold: Mark = .{ .bold = .{ 0, key } };
            const about = b.source + r.key.len + (column - key);
            if (!beside) {
                try b.line(0, &.{r.key}, bold);
                b.source = about;
                try b.wrapped(hang, w -| hang, r.about, .text);
                continue;
            }
            var it: Lines = .{ .text = r.about, .cols = w - column };
            try b.line(0, &.{ r.key, try spaces(tmp, column - key), it.next() orelse "" }, bold);
            try b.rest(&it, about, column, .text);
        }
    }
    try b.line(0, &.{}, .{});
    try b.line(0, &.{words.panels.title}, .{ .role = .heading });
    try b.wrapped(0, w, words.panels.text, .text);
    try b.line(0, &.{}, .{});
    const warning = b.source + kit.glyph.warn.len + 1;
    var it: Lines = .{ .text = words.warning, .cols = w -| hang };
    try b.line(0, &.{ kit.glyph.warn, " ", it.next() orelse "" }, .{ .role = .warning });
    try b.rest(&it, warning, hang, .warning);
}

fn spaces(a: A, n: u16) ![]const u8 {
    const s = try a.alloc(u8, n);
    @memset(s, ' ');
    return s;
}

/// Paint `mark` over row `y` of `w`, already drawn in the text colour.
pub fn style(pal: *const theme.Palette, w: v.Window, y: u16, mark: Mark) void {
    const from: u16, const to: u16, const fg: ?v.Color = switch (mark.role) {
        .heading => .{ 0, w.width, pal.accent },
        .warning => .{ 0, w.width, pal.warning },
        .text => .{ mark.bold[0], mark.bold[1], null },
    };
    for (from..@min(to, w.width)) |x| {
        var cell = w.readCell(@intCast(x), y) orelse continue;
        if (fg) |c| cell.style.fg = c;
        cell.style.bold = mark.role != .warning;
        w.writeCell(@intCast(x), y, cell);
    }
}

/// Greedy lines of at most `cols` columns. A line breaks at its last space,
/// or next to a wide character, as between two CJK characters; a word
/// longer than a line breaks anywhere.
pub const Lines = struct {
    text: []const u8,
    cols: u16,
    at: usize = 0,

    const Cut = struct { end: usize, next: usize };

    /// Closing punctuation never starts a line.
    const closing = [_][]const u8{ "，", "。", "、", "：", "；", "）", "」", ")", ",", "." };

    pub fn next(it: *Lines) ?[]const u8 {
        if (it.at >= it.text.len) return null;
        const rest = it.text[it.at..];
        const cols = @max(it.cols, 1);
        var col: usize = 0;
        // The last break: where this line would end and the next start.
        var cut: ?Cut = null;
        var wide = false;
        var g = v.unicode.graphemeIterator(rest);
        while (g.next()) |c| {
            const glyph = c.bytes(rest);
            const n = theme.width(glyph);
            const blank = std.mem.eql(u8, glyph, " ");
            const shut = for (closing) |p| {
                if (std.mem.eql(u8, p, glyph)) break true;
            } else false;
            if (c.start != 0 and !shut and (blank or n > 1 or wide)) cut = .{ .end = c.start, .next = c.start + @intFromBool(blank) };
            if (col + n > cols and c.start != 0) {
                const brk = cut orelse Cut{ .end = c.start, .next = c.start };
                it.at += brk.next;
                return std.mem.trimEnd(u8, rest[0..brk.end], " ");
            }
            col += n;
            wide = n > 1;
        }
        it.at = it.text.len;
        return rest;
    }
};

const t = std.testing;

fn lines(a: A, text: []const u8, cols: u16) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it: Lines = .{ .text = text, .cols = cols };
    while (it.next()) |l| try out.append(a, l);
    return out.items;
}

test "lines break at spaces, between CJK characters, never before closing punctuation" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualDeep(@as([]const []const u8, &.{ "cancel when", "busy" }), try lines(a, "cancel when busy", 12));
    try t.expectEqualDeep(@as([]const []const u8, &.{ "忙碌時取消，", "並暫停" }), try lines(a, "忙碌時取消，並暫停", 12));
    try t.expectEqualDeep(@as([]const []const u8, &.{ "abcd", "efgh" }), try lines(a, "abcdefgh", 4));
    try t.expectEqualDeep(@as([]const []const u8, &.{"fits"}), try lines(a, "fits", 4));
}
