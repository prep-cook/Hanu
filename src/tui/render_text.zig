//! Streaming text -> sanitized UTF-8, style runs and width-dependent visual rows.
//! Raw documents retain incremental byte offsets. Markdown layout is invalidated by
//! edits, not by a paint, and shares its source anchors with the raw viewport.
const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const Doc = @This();
const Run = struct { at: usize, style: v.Style };
const Markdown = @import("markdown.zig");
const media = @import("media.zig");
const theme = @import("theme.zig");
pub const Row = struct { start: usize, end: usize, first: u32 = 0, count: u32 = 0 };
const State = enum { normal, esc, esc_intermediate, csi, osc, string, osc_esc, string_esc };
const Mode = enum { raw, prose, markdown };
// A checkpoint carries only the VT/UTF-8 state, never the decoded window.
pub const Decoder = struct {
    state: State = .normal,
    style: v.Style = .{},
    params: [96]u8 = undefined,
    pn: usize = 0,
    overflow: bool = false,
    utf: [4]u8 = undefined,
    un: u3 = 0,
    need: u3 = 0,
};
mode: Mode = .raw,
preview: bool = false,
media_cache: media.Cache = .{},
parts: std.ArrayList(Markdown.Part) = .empty,
text: std.ArrayList(u8) = .empty,
runs: std.ArrayList(Run) = .empty,
rows: std.ArrayList(Row) = .empty,
decoder: Decoder = .{},
text_limit: usize = std.math.maxInt(usize),
width: u16 = 0,
laid: usize = 0,
pub fn deinit(d: *Doc, a: A) void {
    d.parts.deinit(a);
    d.media_cache.deinit(a);
    d.text.deinit(a);
    d.runs.deinit(a);
    d.rows.deinit(a);
}
pub fn reset(d: *Doc) void {
    d.parts.clearRetainingCapacity();
    d.text.clearRetainingCapacity();
    d.runs.clearRetainingCapacity();
    d.rows.clearRetainingCapacity();
    d.decoder = .{};
    d.width = 0;
    d.laid = 0;
}
fn emit(d: *Doc, a: A, bytes: []const u8) !void {
    if (bytes.len > d.text_limit -| d.text.items.len) return error.TextTooLong;
    const prior = if (d.runs.getLastOrNull()) |r| r.style else v.Style{};
    if (!v.Style.eql(d.decoder.style, prior)) try d.runs.append(a, .{ .at = d.text.items.len, .style = d.decoder.style });
    try d.text.appendSlice(a, bytes);
}
fn sgr(d: *Decoder) void {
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
fn code(doc: *Doc, a: A, cp: u21, bytes: []const u8) !void {
    const d = &doc.decoder;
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
                if (cp == 'm') sgr(d);
                d.state = .normal;
            } else if (cp <= 127 and d.pn < d.params.len) {
                d.params[d.pn] = @intCast(cp);
                d.pn += 1;
            } else d.overflow = true;
        },
        .normal => {
            if (cp == '\t') {
                try doc.emit(a, "    ");
            } else if (cp == '\n' or cp == 0x2028 or cp == 0x2029) {
                try doc.emit(a, "\n");
            } else if (cp >= 32 and !(cp >= 127 and cp <= 159)) {
                try doc.emit(a, bytes);
            }
        },
        else => unreachable,
    }
}
pub fn append(doc: *Doc, a: A, bytes: []const u8) !void {
    const d = &doc.decoder;
    for (bytes) |b| {
        if (d.un != 0) {
            if ((b & 0xc0) == 0x80) {
                d.utf[d.un] = b;
                d.un += 1;
                if (d.un == d.need) {
                    const raw = d.utf[0..d.un];
                    d.un = 0;
                    const cp = std.unicode.utf8Decode(raw) catch {
                        try doc.code(a, 0xfffd, "�");
                        continue;
                    };
                    try doc.code(a, cp, raw);
                }
                continue;
            }
            d.un = 0;
            try doc.code(a, 0xfffd, "�");
        }
        if (b < 0xa0) {
            try doc.code(a, b, &.{b});
        } else if (std.unicode.utf8ByteSequenceLength(b)) |n| {
            d.need = n;
            d.utf[0] = b;
            d.un = 1;
        } else |_| try doc.code(a, 0xfffd, "�");
    }
}
pub fn finish(doc: *Doc, a: A) !void {
    const d = &doc.decoder;
    if (d.un != 0) {
        d.un = 0;
        try doc.code(a, 0xfffd, "�");
    }
}
pub fn replace(d: *Doc, a: A, bytes: []const u8) !void {
    d.reset();
    try d.append(a, bytes);
    try d.finish(a);
}
/// Markdown lookahead (balanced markers, table widths) can change earlier rows.
/// Raw streams only need the last soft row reparsed, even for split graphemes.
pub fn layout(d: *Doc, a: A, cols: u16) !void {
    const width = @max(cols, 1);
    if (d.width == width and d.laid == d.text.items.len and d.rows.items.len != 0) return;
    if (d.mode == .markdown) {
        d.parts.clearRetainingCapacity();
        d.rows.clearRetainingCapacity();
        try Markdown.layout(d, a, width);
    } else try d.wrap(a, width);
    d.width = width;
    d.laid = d.text.items.len;
}
// Tabs are already expanded by the decoder. Keep non-breaking spaces in words.
pub fn isSpace(glyph: []const u8) bool {
    if (glyph.len == 1) return glyph[0] == ' ';
    if (glyph.len != 3 or glyph[0] < 0xe0) return false;
    return switch (std.unicode.utf8Decode(glyph) catch return false) {
        0x1680, 0x2000...0x2006, 0x2008...0x200a, 0x205f, 0x3000 => true,
        else => false,
    };
}
fn wrap(d: *Doc, a: A, width: u16) !void {
    var start: usize = 0;
    if (d.width == width and d.rows.items.len != 0) {
        start = d.rows.pop().?.start;
    } else d.rows.clearRetainingCapacity();
    var col: usize = 0;
    var gap: ?struct { end: usize, next: usize, after: usize } = null;
    const s = d.text.items;
    const suffix = s[start..];
    const origin = start;
    var it = v.unicode.graphemeIterator(suffix);
    while (it.next()) |g| {
        const at = origin + g.start;
        const glyph = g.bytes(suffix);
        if (std.mem.eql(u8, glyph, "\n")) {
            try d.rows.append(a, .{ .start = start, .end = if (col > width) gap.?.end else at });
            start = at + 1;
            col = 0;
            gap = null;
            continue;
        }
        const cells = @min(width, v.gwidth.gwidth(glyph, .unicode));
        if (d.mode == .prose and col != 0 and isSpace(glyph)) {
            // Defer the decision until the next word; a whole run is one break.
            col += cells;
            const end = if (gap != null and gap.?.next == at) gap.?.end else at;
            gap = .{ .end = end, .next = at + glyph.len, .after = col };
            continue;
        }
        if (col + cells > width) {
            if (gap) |br| {
                try d.rows.append(a, .{ .start = start, .end = br.end });
                start = br.next;
                col -= br.after;
                gap = null;
            } else {
                try d.rows.append(a, .{ .start = start, .end = at });
                start = at;
                col = 0;
            }
        }
        col += cells;
    }
    try d.rows.append(a, .{ .start = start, .end = if (col > width) gap.?.end else s.len });
}
pub fn paint(d: *const Doc, pal: *const theme.Palette, w: v.Window, y: u16, row: Row, st: v.Style) void {
    const s = d.text.items;
    if (d.mode == .markdown) {
        for (d.parts.items[row.first..][0..row.count]) |part| part.paint(pal, w, y, d.media_cache.graphics);
        return;
    }
    const base = pal.style(st);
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
        if (style.fg == .default) style.fg = base.fg;
        if (style.bg == .default) style.bg = base.bg;
        style.bold = style.bold or base.bold;
        style.dim = style.dim or base.dim;
        style.italic = style.italic or base.italic;
        style.reverse = style.reverse or base.reverse;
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

/// Sanitize a label without letting embedded SGR override widget colors. The frame
/// arena outlives the vaxis cells, including the final terminal.render() call.
pub fn single(a: A, text: []const u8) ![]const u8 {
    var d: Doc = .{};
    try d.replace(a, text);
    return std.mem.sliceTo(d.text.items, '\n');
}
pub fn label(a: A, pal: *const theme.Palette, w: v.Window, y: u16, text: []const u8, style: v.Style) !void {
    _ = pal.write(w, y, 0, try single(a, text), style);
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
    try t.expectEqualStrings("@@ ", d.text.items[d.rows.items[2].start..d.rows.items[2].end]);
    try t.expectEqual(@as(usize, 0), d.parts.items.len);
}
test "prose skips wrap spaces without losing graphemes, raw output stays literal" {
    const t = std.testing;
    const a = t.allocator;
    var d: Doc = .{ .mode = .prose };
    defer d.deinit(a);
    const input = "alpha   change\nexactly\twide\n/abcdefghij\n一二三四👩‍🚀é\nabc　word";
    for (input) |byte| {
        try d.append(a, &.{byte});
        try d.layout(a, 7);
    }
    const expected = [_][]const u8{ "alpha", "change", "exactly", "wide", "/abcdef", "ghij", "一二三", "四👩‍🚀é", "abc", "word" };
    try t.expectEqual(expected.len, d.rows.items.len);
    for (d.rows.items, expected) |row, text| try t.expectEqualStrings(text, d.text.items[row.start..row.end]);
    for ([_]Mode{ .prose, .markdown }) |mode| {
        d.mode = mode;
        try d.replace(a, "一二三四👩‍🚀é/abcdefghij");
        for (2..9) |width| {
            try d.layout(a, @intCast(width));
            var off: usize = 0;
            for (d.rows.items) |row| {
                const text = if (mode == .prose) d.text.items[row.start..row.end] else d.parts.items[row.first].text;
                try t.expectEqual(off, row.start);
                try t.expect(std.unicode.utf8ValidateSlice(text));
                try t.expect(theme.width(text) <= width);
                off += text.len;
            }
            try t.expectEqual(d.text.items.len, off);
        }
    }
    d.mode = .raw;
    try d.replace(a, "alpha change");
    try d.layout(a, 7);
    try t.expectEqualStrings("alpha c", d.text.items[0..d.rows.items[0].end]);
    try t.expectEqualStrings("hange", d.text.items[d.rows.items[1].start..]);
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
    for ([_]Mode{ .raw, .prose, .markdown }) |mode| {
        var d: Doc = .{ .mode = mode };
        defer d.deinit(a);
        var other: Doc = .{ .mode = mode };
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
        try t.expectEqualSlices(Row, other.rows.items, d.rows.items);
        try t.expect(std.mem.findAny(u8, d.text.items, "\x1b\x07\r") == null);
        for (d.rows.items) |r| {
            try t.expect(std.unicode.utf8ValidateSlice(d.text.items[r.start..r.end]));
        }
    }
}
