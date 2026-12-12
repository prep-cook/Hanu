//! Immutable Rosé Pine palettes. Every frame supplies its own canvas colors.
const std = @import("std");
const v = @import("vaxis");

pub const Name = enum {
    main,
    moon,
    dawn,

    pub fn next(name: Name) Name {
        return switch (name) {
            .main => .moon,
            .moon => .dawn,
            .dawn => .main,
        };
    }
};

pub const Palette = struct {
    base: v.Color,
    surface: v.Color,
    overlay: v.Color,
    highlight_med: v.Color,
    muted: v.Color,
    subtle: v.Color,
    text: v.Color,
    love: v.Color,
    gold: v.Color,
    rose: v.Color,
    pine: v.Color,
    foam: v.Color,
    iris: v.Color,
    sage: v.Color,
    diff_add_bg: v.Color,
    diff_del_bg: v.Color,

    /// A vaxis cell replaces the underlying cell, including both colors.
    pub fn style(pal: *const Palette, st: v.Style) v.Style {
        var result = st;
        if (result.fg == .default) result.fg = pal.text;
        if (result.bg == .default) result.bg = pal.base;
        return result;
    }
    pub fn canvas(pal: *const Palette, w: v.Window) void {
        w.fill(.{ .style = pal.style(.{}) });
    }
    pub fn fill(pal: *const Palette, w: v.Window, y: u16, start: u16, end: u16, glyph: []const u8, st: v.Style) void {
        const cell_style = pal.style(st);
        var x = start;
        while (x < @min(w.width, end)) : (x += 1) w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = cell_style });
    }
    pub fn bar(pal: *const Palette, w: v.Window, y: u16, color: v.Color) void {
        pal.fill(w, y, 0, w.width, " ", .{ .bg = color });
    }
    pub fn rule(pal: *const Palette, w: v.Window, y: u16, color: v.Color) void {
        pal.fill(w, y, 0, w.width, "─", .{ .fg = color });
    }
    /// Trusted or already sanitized single-line text only. Truncate at grapheme boundaries.
    pub fn write(pal: *const Palette, w: v.Window, y: u16, start: u16, s: []const u8, st: v.Style) u16 {
        const cell_style = pal.style(st);
        var x = start;
        var it = v.unicode.graphemeIterator(s);
        while (it.next()) |g| {
            const glyph = g.bytes(s);
            const n = v.gwidth.gwidth(glyph, .unicode);
            if (n == 0) continue;
            if (x >= w.width) break;
            const left = w.width - x;
            if (left < n or (left == n and g.start + glyph.len < s.len)) {
                pal.fill(w, y, x, x + 1, "…", st);
                return x + 1;
            }
            w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = @intCast(n) }, .style = cell_style });
            x += n;
        }
        return x;
    }
};

fn rgb(hex: u24) v.Color {
    return .{ .rgb = .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex) } };
}

pub fn palette(name: Name) *const Palette {
    return palettes.getPtrConst(name);
}

const palettes = std.enums.EnumArray(Name, Palette).init(.{
    .main = .{
        .base = rgb(0x191724),
        .surface = rgb(0x1f1d2e),
        .overlay = rgb(0x26233a),
        .highlight_med = rgb(0x403d52),
        .muted = rgb(0x6e6a86),
        .subtle = rgb(0x908caa),
        .text = rgb(0xe0def4),
        .love = rgb(0xeb6f92),
        .gold = rgb(0xf6c177),
        .rose = rgb(0xebbcba),
        .pine = rgb(0x31748f),
        .foam = rgb(0x9ccfd8),
        .iris = rgb(0xc4a7e7),
        .sage = rgb(0x9ad1b3),
        .diff_add_bg = rgb(0x1e2b2b),
        .diff_del_bg = rgb(0x2d1f2b),
    },
    .moon = .{
        .base = rgb(0x232136),
        .surface = rgb(0x2a273f),
        .overlay = rgb(0x393552),
        .highlight_med = rgb(0x44415a),
        .muted = rgb(0x6e6a86),
        .subtle = rgb(0x908caa),
        .text = rgb(0xe0def4),
        .love = rgb(0xeb6f92),
        .gold = rgb(0xf6c177),
        .rose = rgb(0xea9a97),
        .pine = rgb(0x3e8fb0),
        .foam = rgb(0x9ccfd8),
        .iris = rgb(0xc4a7e7),
        .sage = rgb(0x9ad1b3),
        .diff_add_bg = rgb(0x243436),
        .diff_del_bg = rgb(0x362538),
    },
    .dawn = .{
        .base = rgb(0xfaf4ed),
        .surface = rgb(0xfffaf3),
        .overlay = rgb(0xf2e9e1),
        .highlight_med = rgb(0xdfdad9),
        .muted = rgb(0x9893a5),
        .subtle = rgb(0x797593),
        .text = rgb(0x575279),
        .love = rgb(0xb4637a),
        .gold = rgb(0xea9d34),
        .rose = rgb(0xd7827e),
        .pine = rgb(0x286983),
        .foam = rgb(0x56949f),
        .iris = rgb(0x907aa9),
        .sage = rgb(0x4c7a69),
        .diff_add_bg = rgb(0xe6f0ea),
        .diff_del_bg = rgb(0xf6e4e7),
    },
});

/// Width of sanitized text. Unlike gwidth on a whole log line, cannot overflow u16.
pub fn width(s: []const u8) u16 {
    var it = v.unicode.graphemeIterator(s);
    var n: u16 = 0;
    while (it.next()) |g| n +|= v.gwidth.gwidth(g.bytes(s), .unicode);
    return n;
}
pub fn strip(w: v.Window, x: u16, cols: u16) v.Window {
    return w.child(.{ .x_off = x, .y_off = 0, .width = @min(cols, w.width -| x), .height = w.height });
}

test "Rosé Pine canvas colors are explicit, including on partially styled cells" {
    const t = std.testing;
    for ([_]Name{ .main, .moon, .dawn }, [_]u24{ 0x191724, 0x232136, 0xfaf4ed }, [_]u24{ 0xe0def4, 0xe0def4, 0x575279 }) |name, bg, fg| {
        const pal = palette(name);
        try t.expectEqual(rgb(bg), pal.style(.{ .fg = pal.iris }).bg);
        try t.expectEqual(rgb(fg), pal.style(.{ .bg = pal.surface }).fg);
    }
}
