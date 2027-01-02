//! Streaming text -> sanitized UTF-8, style runs and width-dependent visual rows.
//! Raw documents retain incremental byte offsets. Markdown layout is invalidated by
//! edits, not by a paint, and shares its source anchors with the raw viewport.

const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const Doc = @This();

const Run = struct { at: usize, style: v.Style };
const units = @import("text_units.zig");
const Markdown = @import("markdown.zig");
const media = @import("media.zig");
const theme = @import("theme.zig");
const proto = @import("term_proto");
const Hyperlink = v.Cell.Hyperlink;

/// Never evict: both the terminal diff and a mouse event can still refer to a
/// previous frame after the document, overlay or frame arena has gone away.
pub const LinkPool = struct {
    entries: std.StringHashMapUnmanaged(Hyperlink) = .empty,
    bytes: usize = 0,

    pub fn deinit(pool: *LinkPool, a: A) void {
        var it = pool.entries.valueIterator();
        while (it.next()) |link| {
            a.free(link.uri);
            a.free(link.params);
        }
        pool.entries.deinit(a);
    }

    fn intern(pool: *LinkPool, a: A, uri: []const u8) !Hyperlink {
        if (pool.entries.get(uri)) |link| return link;
        const count = pool.entries.count();
        if (count >= 1024 or pool.bytes + uri.len + "id=hanu-1024".len > 512 * 1024) return .{};
        const key = try a.dupe(u8, uri);
        errdefer a.free(key);
        const id = try a.print("id=hanu-{d}", .{count + 1});
        errdefer a.free(id);
        const link: Hyperlink = .{ .uri = key, .params = id };
        try pool.entries.putNoClobber(a, key, link);
        pool.bytes += key.len + id.len;
        return link;
    }
};

/// Borrow the current committed cwd for one paint, not for the life of the pool.
pub const Links = struct {
    a: A,
    pool: *LinkPool,
    host: []const u8,
    cwd: []const u8,

    pub fn get(ctx: Links, raw: []const u8) Hyperlink {
        if (raw.len > proto.max_link) return .{};
        if (ctx.pool.entries.get(raw)) |link| return link;
        var buf: [8 * proto.max_link]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&buf);
        const uri = (proto.linkUri(scratch.allocator(), ctx.host, ctx.cwd, raw) catch return .{}) orelse return .{};
        return ctx.pool.intern(ctx.a, uri) catch .{};
    }
};

/// A visible raw row can start in a soft-wrapped URL. Look back at most one
/// target, and keep a single link across graphemes and ANSI run boundaries.
const RawLinks = struct {
    next: usize,
    link: Hyperlink = .{},

    fn at(r: *RawLinks, ctx: Links, text: []const u8, pos: usize, limit: usize) Hyperlink {
        while (r.next <= pos) {
            r.link = .{};
            const start = std.mem.findAnyPos(u8, text[0..limit], r.next, "hf") orelse limit;
            if (start > pos) {
                r.next = start;
                break;
            }
            const url = units.bareUrl(text[start..]) orelse {
                r.next = start + 1;
                continue;
            };
            r.next = start + url.len;
            if (r.next > pos) r.link = ctx.get(url);
        }
        return r.link;
    }
};

pub const Row = units.Row;
const State = enum { normal, esc, esc_intermediate, csi, osc, string, osc_esc, string_esc };
/// `lines` wraps only indented lines; the painter cuts the others at the width.
const Mode = enum { raw, prose, markdown, lines };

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
// Display offsets only; copy never guesses which spaces came from a TAB.
tabs: std.ArrayList(usize) = .empty,
runs: std.ArrayList(Run) = .empty,
rows: std.ArrayList(Row) = .empty,
decoder: Decoder = .{},
text_limit: usize = std.math.maxInt(usize),
width: u16 = 0,
laid: usize = 0,
/// `units.Before.cjk` where the last row starts, to lay it out again.
after_cjk: bool = false,

pub fn deinit(d: *Doc, a: A) void {
    d.parts.deinit(a);
    d.media_cache.deinit(a);
    d.text.deinit(a);
    d.tabs.deinit(a);
    d.runs.deinit(a);
    d.rows.deinit(a);
}

pub fn reset(d: *Doc) void {
    d.parts.clearRetainingCapacity();
    d.text.clearRetainingCapacity();
    d.tabs.clearRetainingCapacity();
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
                try doc.tabs.append(a, doc.text.items.len);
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
    // Archive look-behind discards decoded bytes but keeps the decoder.
    if (doc.text.items.len == 0) doc.tabs.clearRetainingCapacity();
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
        if (b < 0x80) {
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

fn wrap(d: *Doc, a: A, width: u16) !void {
    var start: usize = 0;
    if (d.width == width and d.rows.items.len != 0) {
        start = d.rows.pop().?.start;
    } else {
        d.rows.clearRetainingCapacity();
        d.after_cjk = false;
    }
    var col: usize = 0;
    const Cut = struct { end: usize, next: usize, after: usize, cjk: bool };
    var gap: ?Cut = null;
    // The spaces before this grapheme, and the last ones beside punctuation
    // that should not start or end a row: the last resort.
    var space: ?Cut = null;
    var loose: ?Cut = null;
    var prev: units.Before = .{ .cjk = d.after_cjk };
    const s = d.text.items;
    const suffix = s[start..];
    const origin = start;
    const spaced = d.mode == .prose or d.mode == .lines;
    var whole = d.wholeLine(start);
    var it = v.unicode.graphemeIterator(suffix);
    while (it.next()) |g| {
        const at = origin + g.start;
        const glyph = g.bytes(suffix);
        if (std.mem.eql(u8, glyph, "\n")) {
            try d.rows.append(a, .{ .start = start, .end = if (!whole and col > width) space.?.end else at });
            start = at + 1;
            whole = d.wholeLine(start);
            col = 0;
            gap = null;
            space = null;
            loose = null;
            prev = .{};
            d.after_cjk = false;
            continue;
        }
        const cells = @min(width, v.gwidth.gwidth(glyph, .unicode));
        if (spaced and col != 0 and units.isSpace(glyph)) {
            // Defer the decision until the next word; a whole run is one break.
            col += cells;
            const end = if (space) |run| run.end else at;
            space = .{ .end = end, .next = at + glyph.len, .after = col, .cjk = prev.cjk };
            continue;
        }
        if (space) |cut| {
            (if (prev.breaksAtSpace(glyph)) &gap else &loose).* = cut;
            space = null;
        } else if (spaced and col != 0 and units.breaks(prev.glyph, glyph)) gap = .{ .end = at, .next = at, .after = col, .cjk = prev.cjk };
        // After a break before unbreakable text, that text can still be too wide.
        while (!whole and col + cells > width) {
            if (gap orelse loose) |br| {
                try d.rows.append(a, .{ .start = start, .end = br.end });
                start = br.next;
                d.after_cjk = br.cjk;
                col -= br.after;
                gap = null;
                if (loose) |*cut| {
                    if (cut.next > br.next) cut.after -= br.after else loose = null;
                }
            } else {
                try d.rows.append(a, .{ .start = start, .end = at });
                start = at;
                d.after_cjk = prev.cjk;
                col = 0;
            }
        }
        col += cells;
        prev.push(glyph);
    }
    try d.rows.append(a, .{ .start = start, .end = if (!whole and col > width) space.?.end else s.len });
}

fn wholeLine(d: *const Doc, start: usize) bool {
    return d.mode == .lines and !std.mem.startsWith(u8, d.text.items[start..], " ");
}

pub fn paint(d: *const Doc, pal: *const theme.Palette, w: v.Window, y: u16, row: Row, base: v.Style, links: ?Links) void {
    const s = d.text.items;
    if (d.mode == .markdown) {
        for (d.parts.items[row.first..][0..row.count]) |part| part.paint(pal, w, y, links);
        return;
    }
    var lo: usize = 0;
    var hi = d.runs.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (d.runs.items[mid].at <= row.start) lo = mid + 1 else hi = mid;
    }
    var ansi = if (lo > 0) d.runs.items[lo - 1].style else v.Style{};
    var col: u16 = 0;
    const text = s[row.start..row.end];
    var scan: RawLinks = .{ .next = row.start -| proto.max_link };
    if (links != null) {
        if (std.mem.findLastAny(u8, s[scan.next..row.start], " \n<>\"")) |i| scan.next += i + 1;
    }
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
            w.writeCell(col, y, .{ .char = .{ .grapheme = theme.ellipsis, .width = 1 }, .style = style });
            break;
        }
        const link: Hyperlink = if (links) |ctx| scan.at(ctx, s, row.start + g.start, row.end) else .{};
        if (link.uri.len > 0) {
            style.fg = pal.link;
            style.ul_style = .single;
        }
        theme.glyphCell(w, col, y, glyph, n, style, link);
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

pub fn label(a: A, pal: *const theme.Palette, w: v.Window, y: u16, text: []const u8, style: v.Style, links: ?Links) !void {
    var d: Doc = .{};
    try d.replace(a, text);
    d.runs.clearRetainingCapacity();
    const line = std.mem.sliceTo(d.text.items, '\n');
    if (links == null or std.mem.find(u8, line, "://") == null) {
        _ = pal.write(w, y, 0, line, style);
    } else d.paint(pal, w, y, .{ .start = 0, .end = line.len }, style, links);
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

test "prose breaks beside CJK text in both modes, with kinsoku and exact source rows" {
    const t = std.testing;
    const a = t.allocator;
    var d: Doc = .{};
    defer d.deinit(a);
    const Case = struct { u16, []const u8, []const []const u8 };
    for ([_]Case{
        // A CJK run fills the row it starts on; a Latin word still moves whole.
        .{ 14, "修好 stats.py 的平均值", &.{ "修好 stats.py", "的平均值" } },
        .{ 16, "修好 stats.py 的平均值", &.{ "修好 stats.py 的", "平均值" } },
        .{ 10, "已修正stats.py檔", &.{ "已修正", "stats.py檔" } },
        .{ 9, "alpha beta gamma", &.{ "alpha", "beta", "gamma" } },
        // Closing punctuation takes the character before it along.
        .{ 6, "一二三，四", &.{ "一二", "三，四" } },
        .{ 6, "一二三。」四", &.{ "一二", "三。」", "四" } },
        .{ 6, "一二（三四）", &.{ "一二", "（三", "四）" } },
        // A wide character ends on the last column or moves; there is no half.
        .{ 6, "一二三四", &.{ "一二三", "四" } },
        .{ 5, "一二三四", &.{ "一二", "三四" } },
        // Without a permitted break, break anywhere.
        .{ 2, "一，二", &.{ "一", "，", "二" } },
        // Spaces do not separate punctuation from the character it belongs to,
        // unless nothing else can break.
        .{ 6, "一二（ 三", &.{ "一二", "（ 三" } },
        .{ 6, "一二“ abc”", &.{ "一二", "“ abc”" } },
        .{ 6, "一二( abc)", &.{ "一二", "( abc)" } },
        .{ 6, "aa文 ( (  ，b", &.{ "aa文", "( (", "，b" } },
        .{ 6, "ab “ abcd", &.{ "ab “", "abcd" } },
        .{ 6, "一二〘三〙", &.{ "一二", "〘三〙" } },
        .{ 6, "一〘二〙三", &.{ "一", "〘二〙", "三" } },
        .{ 5, "一二 ，三", &.{ "一", "二 ，", "三" } },
        .{ 4, "一二 ，三", &.{ "一", "二", "，三" } },
        .{ 6, "二   ，三", &.{ "二", "，三" } },
        .{ 5, "二 ，。三", &.{ "二", "，。", "三" } },
        .{ 5, "ab, (cd", &.{ "ab,", "(cd" } },
        .{ 7, "一二 .env", &.{ "一二", ".env" } },
        .{ 3, "a「二", &.{ "a", "「", "二" } },
    }) |case| for ([_]Mode{ .prose, .markdown }) |mode| {
        const width, const text, const want = case;
        errdefer std.debug.print("{t} {d} {s}\n", .{ mode, width, text });
        d.mode = mode;
        try d.replace(a, text);
        try d.layout(a, width);
        var streamed: Doc = .{ .mode = mode };
        defer streamed.deinit(a);
        for (text) |byte| {
            try streamed.append(a, &.{byte});
            try streamed.layout(a, width);
        }
        try t.expectEqualSlices(Row, d.rows.items, streamed.rows.items);
        try t.expectEqual(want.len, d.rows.items.len);
        var from: usize = 0;
        for (d.rows.items, want) |row, line| {
            const at = std.mem.findPos(u8, text, from, line).?;
            try t.expectEqual(at, row.start);
            from = at + line.len;
            try t.expectEqualStrings(line, std.mem.trimEnd(u8, text[row.start..row.end], " "));
        }
    };
    d.mode = .raw;
    try d.replace(a, "ab 一二三，四");
    try d.layout(a, 9);
    try t.expectEqualStrings("，四", d.text.items[d.rows.items[1].start..]);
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
        // No C0 or C1 control may reach the terminal.
        var it = std.unicode.Utf8View.initUnchecked(d.text.items).iterator();
        while (it.nextCodepoint()) |cp| try t.expect(cp == '\n' or cp == '\t' or (cp >= 0x20 and cp < 0x7f) or cp >= 0xa0);
        for (d.rows.items) |r| {
            try t.expect(std.unicode.utf8ValidateSlice(d.text.items[r.start..r.end]));
        }
    }
}

test "interned links are canonical, bounded and stable across cwd changes and map growth" {
    const t = std.testing;
    var count = std.testing.FailingAllocator.init(t.allocator, .{});
    const a = count.allocator();
    var pool: LinkPool = .{};
    defer pool.deinit(a);
    var ctx: Links = .{ .a = a, .pool = &pool, .host = "local", .cwd = "/one" };
    const first = ctx.get("./src/a");
    try t.expectEqualStrings("file://local/one/src/a", first.uri);
    const before = count.allocations;
    for (0..20) |_| {
        try t.expect(ctx.get("src/a").uri.ptr == first.uri.ptr);
        try t.expect(ctx.get(first.uri).params.ptr == first.params.ptr);
        try t.expect(ctx.get("javascript:x").uri.len == 0);
    }
    try t.expectEqual(before, count.allocations);
    ctx.cwd = "/two";
    try t.expectEqualStrings("file://local/two/src/a", ctx.get("src/a").uri);
    for (2..1024) |i| {
        var buf: [64]u8 = undefined;
        try t.expect(ctx.get(try std.fmt.bufPrint(&buf, "http://h/{d}", .{i})).uri.len != 0);
    }
    try t.expect(ctx.get("http://h/full").uri.len == 0);
    try t.expectEqualStrings("id=hanu-1", ctx.get(first.uri).params);
    try t.expectEqualStrings("file://local/one/src/a", first.uri);
}

test "an invalid byte becomes U+FFFD and hides nothing; a real C1 control stays neutralised" {
    const t = std.testing;
    var d: Doc = .{};
    defer d.deinit(t.allocator);
    for (0x80..0xa0) |b| {
        try d.replace(t.allocator, &.{ 'a', @intCast(b), 'b', '\n', 'c' });
        try t.expectEqualStrings("a�b\nc", d.text.items);
    }
    for ([_][]const u8{ "a\u{90}hidden\u{9c}b", "a\u{9d}2;t\x07b", "a\u{9b}2Jb", "a\u{85}b" }) |s| {
        try d.replace(t.allocator, s);
        try t.expectEqualStrings("ab", d.text.items);
    }
}
