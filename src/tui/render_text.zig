//! Streaming text -> sanitized UTF-8, style runs and width-dependent visual rows.
//! Store offsets, not slices into growable buffers. Painting never emits input bytes to the tty.
const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const Doc = @This();
const Run = struct { at: usize, style: v.Style };
const Context = enum { plain, code, diff, hunk };
pub const Row = struct { start: usize, end: usize, logical: usize, context: Context };
const State = enum { normal, esc, esc_intermediate, csi, osc, string, osc_esc, string_esc };
text: std.ArrayList(u8) = .empty,
runs: std.ArrayList(Run) = .empty,
rows: std.ArrayList(Row) = .empty,
state: State = .normal,
style: v.Style = .{},
params: [96]u8 = undefined,
pn: usize = 0,
overflow: bool = false,
utf: [4]u8 = undefined,
un: u3 = 0,
need: u3 = 0,
width: u16 = 0,
laid: usize = 0,
pub fn deinit(d: *Doc, a: A) void {
    d.text.deinit(a);
    d.runs.deinit(a);
    d.rows.deinit(a);
}
pub fn reset(d: *Doc) void {
    d.text.clearRetainingCapacity();
    d.runs.clearRetainingCapacity();
    d.rows.clearRetainingCapacity();
    d.state = .normal;
    d.style = .{};
    d.un = 0;
    d.width = 0;
    d.laid = 0;
}
fn emit(d: *Doc, a: A, bytes: []const u8) !void {
    const prior = if (d.runs.getLastOrNull()) |r| r.style else v.Style{};
    if (!v.Style.eql(d.style, prior)) try d.runs.append(a, .{ .at = d.text.items.len, .style = d.style });
    try d.text.appendSlice(a, bytes);
}
fn sgr(d: *Doc) void {
    if (d.overflow) return;
    var vals: [48]u16 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, d.params[0..d.pn], ';');
    while (it.next()) |p| {
        if (n == vals.len) return;
        vals[n] = if (p.len == 0) 0 else std.fmt.parseUnsigned(u16, p, 10) catch return;
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) switch (vals[i]) {
        0 => d.style = .{},
        1 => d.style.bold = true,
        2 => d.style.dim = true,
        3 => d.style.italic = true,
        4 => d.style.ul_style = .single,
        7 => d.style.reverse = true,
        9 => d.style.strikethrough = true,
        22 => {
            d.style.bold = false;
            d.style.dim = false;
        },
        23 => d.style.italic = false,
        24 => d.style.ul_style = .off,
        27 => d.style.reverse = false,
        29 => d.style.strikethrough = false,
        30...37, 90...97 => |k| d.style.fg = .{ .index = @intCast(if (k < 90) k - 30 else k - 82) },
        40...47, 100...107 => |k| d.style.bg = .{ .index = @intCast(if (k < 100) k - 40 else k - 92) },
        39 => d.style.fg = .default,
        49 => d.style.bg = .default,
        38, 48 => |k| {
            if (i + 2 >= n) return;
            const color: v.Color = switch (vals[i + 1]) {
                5 => blk: {
                    i += 2;
                    break :blk .{ .index = std.math.cast(u8, vals[i]) orelse return };
                },
                2 => blk: {
                    if (i + 4 >= n) return;
                    const rgb = [3]u8{ std.math.cast(u8, vals[i + 2]) orelse return, std.math.cast(u8, vals[i + 3]) orelse return, std.math.cast(u8, vals[i + 4]) orelse return };
                    i += 4;
                    break :blk .{ .rgb = rgb };
                },
                else => return,
            };
            if (k == 38) d.style.fg = color else d.style.bg = color;
        },
        else => {},
    };
}
fn code(d: *Doc, a: A, cp: u21, bytes: []const u8) !void {
    switch (d.state) {
        .osc, .string, .osc_esc, .string_esc => {
            const osc = d.state == .osc or d.state == .osc_esc;
            if (cp == 0x9c or (osc and cp == 7) or ((d.state == .osc_esc or d.state == .string_esc) and cp == '\\')) {
                d.state = .normal;
            } else if (cp == 27) {
                d.state = if (osc) .osc_esc else .string_esc;
            } else d.state = if (osc) .osc else .string;
            return;
        },
        else => {},
    }
    if (cp == 27) {
        d.state = .esc;
        return;
    }
    if (cp == 0x9b) {
        d.state = .csi;
        d.pn = 0;
        d.overflow = false;
        return;
    }
    if (cp == 0x9d) {
        d.state = .osc;
        return;
    }
    if (cp == 0x90 or cp == 0x98 or cp == 0x9e or cp == 0x9f) {
        d.state = .string;
        return;
    }
    switch (d.state) {
        .esc => switch (cp) {
            '[' => {
                d.state = .csi;
                d.pn = 0;
                d.overflow = false;
            },
            ']' => d.state = .osc,
            'P', 'X', '^', '_' => d.state = .string,
            0x20...0x2f => d.state = .esc_intermediate,
            else => d.state = .normal,
        },
        .esc_intermediate => if (cp >= 0x30) {
            d.state = .normal;
        },
        .csi => {
            if (cp >= 0x40 and cp <= 0x7e) {
                if (cp == 'm') d.sgr();
                d.state = .normal;
            } else if (cp <= 127 and d.pn < d.params.len) {
                d.params[d.pn] = @intCast(cp);
                d.pn += 1;
            } else d.overflow = true;
        },
        .normal => {
            if (cp == '\t') {
                try d.emit(a, "    ");
            } else if (cp == '\n' or cp == 0x2028 or cp == 0x2029) {
                try d.emit(a, "\n");
            } else if (cp >= 32 and !(cp >= 127 and cp <= 159)) {
                try d.emit(a, bytes);
            }
        },
        else => unreachable,
    }
}
pub fn append(d: *Doc, a: A, bytes: []const u8) !void {
    for (bytes) |b| {
        if (d.un != 0) {
            if ((b & 0xc0) == 0x80) {
                d.utf[d.un] = b;
                d.un += 1;
                if (d.un == d.need) {
                    const raw = d.utf[0..d.un];
                    d.un = 0;
                    const cp = std.unicode.utf8Decode(raw) catch {
                        try d.code(a, 0xfffd, "�");
                        continue;
                    };
                    try d.code(a, cp, raw);
                }
                continue;
            }
            d.un = 0;
            try d.code(a, 0xfffd, "�");
        }
        if (b < 0xa0) {
            try d.code(a, b, &.{b});
        } else if (std.unicode.utf8ByteSequenceLength(b)) |n| {
            d.need = n;
            d.utf[0] = b;
            d.un = 1;
        } else |_| try d.code(a, 0xfffd, "�");
    }
}
pub fn finish(d: *Doc, a: A) !void {
    if (d.un != 0) {
        d.un = 0;
        try d.code(a, 0xfffd, "�");
    }
}
pub fn replace(d: *Doc, a: A, bytes: []const u8) !void {
    d.reset();
    try d.append(a, bytes);
    try d.finish(a);
}
fn fence(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "```") or std.mem.startsWith(u8, s, "~~~");
}
fn diffHeader(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "@@") or std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ ");
}
fn nextContext(context: Context, line: []const u8) Context {
    if (fence(line)) {
        if (context == .code or context == .diff) return .plain;
        const lang = std.mem.sliceTo(std.mem.trimStart(u8, line[3..], " "), ' ');
        return if (std.ascii.eqlIgnoreCase(lang, "diff") or std.ascii.eqlIgnoreCase(lang, "patch")) .diff else .code;
    }
    if (context == .code or context == .diff) return context;
    if (diffHeader(line)) return .hunk;
    if (context == .hunk and line.len != 0 and std.mem.findScalar(u8, " +-\\", line[0]) != null) return .hunk;
    return .plain;
}
/// Only the last soft row may change when more bytes arrive (including a combining mark).
pub fn layout(d: *Doc, a: A, cols: u16) !void {
    const width = @max(cols, 1);
    if (d.width == width and d.laid == d.text.items.len and d.rows.items.len != 0) return;
    var start: usize = 0;
    var logical: usize = 0;
    var context: Context = .plain;
    if (d.width == width and d.rows.items.len != 0) {
        const last = d.rows.pop().?;
        start = last.start;
        logical = last.logical;
        context = last.context;
    } else d.rows.clearRetainingCapacity();
    var col: u16 = 0;
    const s = d.text.items;
    const suffix = s[start..];
    const origin = start;
    var it = v.unicode.graphemeIterator(suffix);
    while (it.next()) |g| {
        const at = origin + g.start;
        const glyph = g.bytes(suffix);
        if (std.mem.eql(u8, glyph, "\n")) {
            try d.rows.append(a, .{ .start = start, .end = at, .logical = logical, .context = context });
            context = nextContext(context, s[logical..at]);
            start = at + 1;
            logical = start;
            col = 0;
            continue;
        }
        const cells = @min(width, v.gwidth.gwidth(glyph, .unicode));
        if (col != 0 and cells > width - col) {
            try d.rows.append(a, .{ .start = start, .end = at, .logical = logical, .context = context });
            start = at;
            col = 0;
        }
        col += cells;
    }
    try d.rows.append(a, .{ .start = start, .end = s.len, .logical = logical, .context = context });
    d.width = width;
    d.laid = s.len;
}
fn lineStyle(s: []const u8, row: Row, base: v.Style) v.Style {
    var b = base;
    const line = s[row.logical..];
    const diff = row.context == .diff or row.context == .hunk or diffHeader(line);
    if (fence(line)) {
        b.fg = .{ .index = 5 };
    } else if (row.context == .code) {
        b.fg = .{ .index = 3 };
    } else if (std.mem.startsWith(u8, line, "@@")) {
        b.fg = .{ .index = 6 };
        b.bold = true;
    } else if (diff and std.mem.startsWith(u8, line, "+")) {
        b.fg = .{ .index = 2 };
    } else if (diff and std.mem.startsWith(u8, line, "-")) {
        b.fg = .{ .index = 1 };
    } else if (row.context == .diff) {
        b.fg = .{ .index = 3 };
    } else if (std.mem.startsWith(u8, line, "#")) {
        b.bold = true;
        b.fg = .{ .index = 6 };
    }
    return b;
}
pub fn paint(d: *const Doc, w: v.Window, y: u16, row: Row, base: v.Style) void {
    const s = d.text.items;
    const md = lineStyle(s, row, base);
    var lo: usize = 0;
    var hi = d.runs.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (d.runs.items[mid].at <= row.start) lo = mid + 1 else hi = mid;
    }
    var ansi = if (lo > 0) d.runs.items[lo - 1].style else v.Style{};
    var col: u16 = 0;
    const text = s[row.start..row.end];
    var it = v.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        while (lo < d.runs.items.len and d.runs.items[lo].at <= row.start + g.start) : (lo += 1) ansi = d.runs.items[lo].style;
        var style = ansi;
        if (style.fg == .default) style.fg = md.fg;
        style.bold = style.bold or md.bold;
        style.dim = style.dim or md.dim;
        style.italic = style.italic or md.italic;
        style.reverse = style.reverse or md.reverse;
        const glyph = g.bytes(text);
        const n = v.gwidth.gwidth(glyph, .unicode);
        if (n == 0) continue;
        if (col >= w.width) break;
        if (n > w.width - col) {
            w.writeCell(col, y, .{ .char = .{ .grapheme = "…", .width = 1 }, .style = style });
            break;
        }
        w.writeCell(col, y, .{ .char = .{ .grapheme = glyph, .width = @intCast(n) }, .style = style });
        col += n;
    }
}

// Draw only the first sanitized visual row of an untrusted one-line label.
pub fn label(a: A, w: v.Window, y: u16, text: []const u8, style: v.Style) !void {
    if (w.width == 0 or y >= w.height) return;
    var d: Doc = .{};
    try d.replace(a, text);
    try d.layout(a, w.width);
    d.paint(w, y, d.rows.items[0], style);
}

test "incremental split SGR and control strings do not escape into CJK or diff rows" {
    const t = std.testing;
    var d: Doc = .{};
    defer d.deinit(t.allocator);
    for ([_][]const u8{ "\x1b[3", "1m+界", "\x1b]2;no\x1b", "\\X\x1bPignored\x1b\\\x1b_saved\x1b\\\x1b[2J\n", "@@ h" }) |s| try d.append(t.allocator, s);
    try t.expectEqualStrings("+界X\n@@ h", d.text.items);
    try t.expectEqual(@as(u8, 1), d.runs.items[0].style.fg.index);
    try d.layout(t.allocator, 3);
    try t.expectEqualStrings("+界", d.text.items[0..d.rows.items[0].end]);
    try t.expectEqual(@as(u8, 6), lineStyle(d.text.items, d.rows.items[2], .{}).fg.index);
}
test "fuzz render_text: split VT strings, Markdown, unified diff and Unicode wraps" {
    try std.testing.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, smith: *std.testing.Smith) !void {
    const t = std.testing;
    var data: [256]u8 = undefined;
    const raw = data[0..smith.valueRangeAtMost(u16, 0, 256)];
    smith.bytes(raw);
    const a = t.allocator;
    const s = try std.mem.concat(a, u8, &.{ "## 界\n```diff\n+\x1b[32m", raw, "\x1b\\\n-👩‍🚀\n@@\n```" });
    defer a.free(s);
    const width = smith.valueRangeAtMost(u8, 1, 26);
    var d: Doc = .{};
    defer d.deinit(a);
    var other: Doc = .{};
    defer other.deinit(a);
    try other.replace(a, s);
    try other.layout(a, width);
    var i: usize = 0;
    while (i < s.len) {
        const n = @min(s.len - i, smith.valueRangeAtMost(u8, 1, 23));
        try d.append(a, s[i..][0..n]);
        try d.layout(a, width);
        i += n;
    }
    try d.finish(a);
    try d.layout(a, width);
    try t.expect(std.unicode.utf8ValidateSlice(d.text.items));
    try t.expectEqualStrings(other.text.items, d.text.items);
    try t.expect(std.mem.findAny(u8, d.text.items, "\x1b\x07\r") == null);
    for (d.rows.items) |r| {
        try t.expect(std.unicode.utf8ValidateSlice(d.text.items[r.start..r.end]));
    }
}

test "Markdown bullets are plain, fenced code is code, and only diffs color changes" {
    const t = std.testing;
    var d: Doc = .{};
    defer d.deinit(t.allocator);
    const lines = [_]struct { []const u8, ?u8 }{
        .{ "- item", null }, .{ "+ list", null }, .{ "```zig", 5 },     .{ "- item", 3 },     .{ "@@ not a hunk", 3 }, .{ "```", 5 },
        .{ "```diff", 5 },   .{ "- removed", 1 }, .{ "+ added", 2 },    .{ "```", 5 },        .{ "- item", null },     .{ "~~~patch", 5 },
        .{ "+ added", 2 },   .{ "~~~", 5 },       .{ "--- a/file", 1 }, .{ "+++ b/file", 2 }, .{ "@@ -1 +1 @@", 6 },   .{ "-old", 1 },
        .{ "+new", 2 },      .{ "", null },       .{ "- item", null },
    };
    for (lines, 0..) |pair, i| {
        try d.append(t.allocator, pair[0]);
        try d.layout(t.allocator, 80);
        const fg = lineStyle(d.text.items, d.rows.items[i], .{}).fg;
        if (pair[1]) |index| try t.expectEqual(index, fg.index) else try t.expect(fg == .default);
        try d.append(t.allocator, "\n");
    }
}
