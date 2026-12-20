//! Frame-owned lines and shared numeric columns for Settings reports.
const std = @import("std");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const A = std.mem.Allocator;
const Words = @import("../i18n.zig").Strings.Settings;
const v = @import("vaxis");
const m = @import("hanu_model");
const Doc = @import("../render_text.zig");
const Row = @import("usage.zig").Row;

pub const Tone = enum { border, text, subtle, muted, accent, warning };

/// Text at column `x`, cut at column `end`.
const Part = struct { x: u16, text: []const u8, tone: Tone = .text, end: ?u16 = null };

pub const Line = []const Part;

pub const Lines = struct {
    a: A,
    list: std.ArrayList(Line) = .empty,
    parts: std.ArrayList(Part) = .empty,
    x: u16 = 0,

    pub fn put(l: *Lines, text: []const u8, tone: Tone) !void {
        try l.parts.append(l.a, .{ .x = l.x, .text = text, .tone = tone });
        l.x +|= theme.width(text);
    }

    pub fn at(l: *Lines, x: u16, text: []const u8, tone: Tone, stop: ?u16) !void {
        try l.parts.append(l.a, .{ .x = x, .text = text, .tone = tone, .end = stop });
        l.x = x +| theme.width(text);
    }

    /// Align the values, stacking below labels when fewer than eight cells remain.
    pub fn pair(l: *Lines, width: u16, longest: u16, label: []const u8, value: []const u8) !void {
        const x = if (width >= longest + 10) longest + 2 else 0;
        if (x == 0) {
            try l.wrapped(width, 0, label, .subtle);
        } else try l.put(label, .subtle);
        try l.wrapped(width, x, value, .text);
    }

    fn wrapped(l: *Lines, width: u16, x: u16, value: []const u8, tone: Tone) !void {
        var doc: Doc = .{};
        try doc.replace(l.a, value);
        try doc.layout(l.a, width - x);
        for (doc.rows.items) |row| {
            try l.at(x, doc.text.items[row.start..row.end], tone, null);
            try l.end();
        }
        if (doc.rows.items.len == 0) try l.end();
    }

    pub fn sep(l: *Lines) !void {
        try l.put(kit.glyph.sep, .muted);
    }

    pub fn end(l: *Lines) !void {
        try l.list.append(l.a, try l.parts.toOwnedSlice(l.a));
        l.x = 0;
    }

    pub fn blank(l: *Lines) !void {
        try l.list.append(l.a, &.{});
    }

    pub fn say(l: *Lines, s: []const u8, tone: Tone) !void {
        try l.put(s, tone);
        try l.end();
    }
};

/// Exact dollars as the limits print them (`$0.42`, `$0.0481`), with `~`
/// when the provider omitted cache usage.
pub fn dollars(a: A, micro: u64, estimated: bool) ![]const u8 {
    var buf: [24]u8 = undefined;
    return a.print("{s}{s}", .{ if (estimated) "~" else "", m.feedback.dollars(&buf, micro) });
}

/// `812`, `41.2k`, `12.3M`.
fn count(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    const x: f64 = @floatFromInt(n);
    if (n < 1_000_000) return a.print("{d:.1}k", .{x / 1e3});
    if (n < 1_000_000_000) return a.print("{d:.1}M", .{x / 1e6});
    return a.print("{d:.1}G", .{x / 1e9});
}

const Col = enum { in, cached, out, cost, share };

// Exact dollars keep a space from the preceding column.
const col_width: std.EnumArray(Col, u16) = .init(.{ .in = 9, .cached = 9, .out = 9, .cost = 12, .share = 7 });

/// The model column and the numeric columns that fit `width`: share, then
/// cached go first; the model name is cut to what is left.
pub const Table = struct {
    cols: []const Col,
    model_w: u16,
    unpriced: std.ArrayList(u8) = .empty,
    words: *const Words,

    pub fn of(width: u16, share: bool, words: *const Words) Table {
        const sets: []const []const Col = &.{ &.{ .in, .cached, .out, .cost, .share }, &.{ .in, .cached, .out, .cost }, &.{ .in, .out, .cost }, &.{.cost} };
        for (sets[@intFromBool(!share)..]) |cols| {
            var numeric: u16 = 0;
            for (cols) |c| numeric += col_width.get(c);
            const room = width -| numeric;
            if (room >= 10 or (cols.len == 3 and room >= 4) or cols.len == 1) return .{ .cols = cols, .model_w = room, .words = words };
        }
        unreachable;
    }

    pub fn head(t: Table, l: *Lines) !void {
        try l.at(0, t.words.agent_columns[2], .muted, t.model_w);
        var x = t.model_w;
        for (t.cols) |c| {
            x += col_width.get(c);
            const label = t.words.columns[@backingInt(c)];
            try l.at(x - theme.width(label), label, .muted, null);
        }
        try l.end();
    }

    pub fn row(t: *Table, l: *Lines, r: Row, total: u64) !void {
        const a = l.a;
        const model = try Doc.single(a, r.model);
        if (r.unpriced()) {
            if (t.unpriced.items.len != 0) try t.unpriced.appendSlice(a, ", ");
            try t.unpriced.appendSlice(a, model);
        }
        try l.at(0, model, .text, t.model_w);
        var x = t.model_w;
        for (t.cols) |c| {
            x += col_width.get(c);
            const cell: []const u8 = switch (c) {
                .in => try count(a, r.input),
                .cached => try count(a, r.cached),
                .out => try count(a, r.output),
                .cost => if (r.priced == 0) "—*" else if (r.unpriced()) try a.print("{s}*", .{try dollars(a, r.cost, r.estimated)}) else try dollars(a, r.cost, r.estimated),
                .share => if (total == 0 or r.priced == 0) "—" else try a.print("{d}%", .{@as(u128, r.cost) * 100 / total}),
            };
            try l.at(x -| theme.width(cell), cell, if (c == .cost and r.unpriced()) .warning else .text, null);
        }
        try l.end();
    }

    pub fn priceNote(t: Table, l: *Lines) !void {
        if (t.unpriced.items.len > 0) try l.say(try l.a.print("{s}{s}{s}", .{ t.words.price_note, t.unpriced.items, t.words.price_help }), .muted);
    }
};

fn style(pal: *const theme.Palette, tone: Tone) v.Style {
    return .{ .fg = switch (tone) {
        .border => pal.border,
        .text => pal.text,
        .subtle => pal.subtle,
        .muted => pal.muted,
        .accent => pal.accent,
        .warning => pal.warning,
    } };
}

pub fn paintLine(pal: *const theme.Palette, w: v.Window, y: u16, line: Line) void {
    for (line) |p| {
        const room = if (p.end) |e| w.child(.{ .width = @min(e, w.width) }) else w;
        _ = pal.write(room, y, p.x, p.text, style(pal, p.tone));
    }
}
