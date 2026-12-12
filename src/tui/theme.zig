//! Refined Rosé Pine. Leave the transcript canvas on the terminal default.
const v = @import("vaxis");

fn rgb(hex: u24) v.Color {
    return .{ .rgb = .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex) } };
}
pub const surface = rgb(0x1f1d2e);
pub const overlay = rgb(0x26233a);
pub const highlight_med = rgb(0x403d52);
pub const muted = rgb(0x6e6a86);
pub const subtle = rgb(0x908caa);
pub const text = rgb(0xe0def4);
pub const iris = rgb(0xc4a7e7);
pub const foam = rgb(0x9ccfd8);
pub const pine = rgb(0x31748f);
pub const rose = rgb(0xebbcba);
pub const gold = rgb(0xf6c177);
pub const love = rgb(0xeb6f92);
pub const sage = rgb(0x9ad1b3);
pub const diff_add_bg = rgb(0x1e2b2b);
pub const diff_del_bg = rgb(0x2d1f2b);
pub const border: v.Style = .{ .fg = highlight_med };
pub const brand: v.Style = .{ .fg = iris, .bold = true };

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
pub fn fill(w: v.Window, y: u16, start: u16, end: u16, glyph: []const u8, st: v.Style) void {
    var x = start;
    while (x < @min(w.width, end)) : (x += 1) w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = st });
}
pub fn bar(w: v.Window, y: u16, color: v.Color) void {
    fill(w, y, 0, w.width, " ", .{ .bg = color });
}
pub fn rule(w: v.Window, y: u16, color: v.Color) void {
    fill(w, y, 0, w.width, "─", .{ .fg = color });
}
/// Trusted or already sanitized single-line text only. Truncate at grapheme boundaries.
pub fn write(w: v.Window, y: u16, start: u16, s: []const u8, st: v.Style) u16 {
    var x = start;
    var it = v.unicode.graphemeIterator(s);
    while (it.next()) |g| {
        const glyph = g.bytes(s);
        const n = v.gwidth.gwidth(glyph, .unicode);
        if (n == 0) continue;
        if (x >= w.width) break;
        const left = w.width - x;
        if (left < n or (left == n and g.start + glyph.len < s.len)) {
            fill(w, y, x, x + 1, "…", st);
            return x + 1;
        }
        w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = @intCast(n) }, .style = st });
        x += n;
    }
    return x;
}
