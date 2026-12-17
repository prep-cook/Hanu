//! Width-dependent display list for a sanitized Markdown document. A row borrows
//! text until the next edit. Inline parsing, wrapping and table measurement share
//! the same spans; no terminal escape sequences or padding bytes are synthesized.

const std = @import("std");
const v = @import("vaxis");
const units = @import("text_units.zig");
const t = @import("theme.zig");
const media = @import("media.zig");
const mem = std.mem;
const A = mem.Allocator;
const Layout = @This();

// The display list outlives a theme change. Cache roles, not resolved RGB values.
const Role = std.meta.FieldEnum(t.Palette);

const Style = struct {
    fg: Role = .text,
    bg: ?Role = null,
    bold: bool = false,
    italic: bool = false,

    fn color(pal: *const t.Palette, role: Role) v.Color {
        return switch (role) {
            inline else => |key| @field(pal, @tagName(key)),
        };
    }

    fn resolve(st: Style, pal: *const t.Palette) v.Style {
        return .{
            .fg = color(pal, st.fg),
            .bg = if (st.bg) |r| color(pal, r) else .default,
            .bold = st.bold,
            .italic = st.italic,
        };
    }
};

const border_style: Style = .{ .fg = .border };

pub const Part = struct {
    x: u16,
    text: []const u8 = "",
    style: Style = .{},
    link: ?[]const u8 = null,
    repeat: u16 = 0,
    kind: enum { decoration, content, gap, cell } = .decoration,
    card: ?*media.Card = null,

    pub fn paint(p: Part, pal: *const t.Palette, w: v.Window, y: u16, g: ?*media.Graphics, links: anytype) void {
        if (p.kind == .gap) return;
        if (p.card) |card| return card.paint(pal, g, w, y, p.x);
        var style = p.style.resolve(pal);
        if (p.repeat != 0) return pal.fill(w, y, p.x, p.x + p.repeat, p.text, style);
        const link: v.Cell.Hyperlink = if (links != null and p.link != null) links.?.get(p.link.?) else .{};
        if (link.uri.len != 0) {
            style.fg = pal.link;
            style.ul_style = .single;
        }
        _ = pal.writeLinked(w, y, p.x, p.text, style, link);
    }
};

a: A,
text: []const u8,
rows: *std.ArrayList(units.Row),
parts: *std.ArrayList(Part),
media_cache: *media.Cache,
width: u16,

fn begin(l: *Layout, start: usize, end: usize) !void {
    try l.rows.append(l.a, .{ .start = start, .end = end, .first = @intCast(l.parts.items.len) });
}

fn add(l: *Layout, part: Part) !void {
    try l.parts.append(l.a, part);
    l.rows.items[l.rows.items.len - 1].count += 1;
}

fn put(l: *Layout, x: u16, text: []const u8, style: Style) !void {
    if (text.len != 0) try l.add(.{ .x = x, .text = text, .style = style });
}

fn fill(l: *Layout, x: u16, n: u16, glyph: []const u8, style: Style) !void {
    if (n > 0) try l.add(.{ .x = x, .text = glyph, .style = style, .repeat = n });
}

fn picture(l: *Layout, start: usize, end: usize, alt: []const u8, path: []const u8) !void {
    const card = try l.media_cache.get(l.a, alt, path);
    try card.layout(l.a, l.width);
    const count = if (card.rows == 0) 1 else card.rows + 2;
    for (0..count) |i| {
        try l.begin(start, end);
        try l.add(.{ .x = @intCast(i), .card = card });
    }
}

const Span = struct {
    text: []const u8,
    style: Style,
    image: ?[]const u8 = null,
    link: ?[]const u8 = null,

    fn part(span: Span, x: u16, text: []const u8) Part {
        return .{ .x = x, .text = text, .style = span.style, .link = span.link, .kind = .content };
    }

    fn suffix(span: Span, at: usize) Span {
        var tail = span;
        tail.text = span.text[at..];
        return tail;
    }
};

const Inline = struct {
    rest: []const u8,
    base: Style,
    literal: bool = false,
    prose: ?Span = null,

    fn match(it: *Inline, s: []const u8) ?struct { Span, usize } {
        var style = it.base;
        if (s[0] == '\\' and s.len > 1 and s[1] == '|') return .{ .{ .text = s[1..2], .style = style }, 2 };
        if (s[0] == '`' or mem.startsWith(u8, s, "**")) {
            const code = s[0] == '`';
            const delim: []const u8 = if (code) "`" else "**";
            const body, const tail = mem.cut(u8, s[delim.len..], delim) orelse return null;
            if (body.len == 0) return null;
            if (code) {
                style.fg = .code;
                style.bg = .overlay_bg;
            } else style.bold = true;
            return .{ .{ .text = body, .style = style }, s.len - tail.len };
        }
        const image = s[0] == '!';
        if (s[0] == '[' or (image and s.len > 1 and s[1] == '[')) {
            // Stop at the next bracket: a run of '[' in a stream must not
            // repeatedly scan the rest of a potentially very long line.
            const text = if (image) s[2..] else s[1..];
            const end = mem.findAny(u8, text, "[]") orelse return null;
            const target = mem.cutPrefix(u8, text[end..], "](") orelse return null;
            const label = text[0..end];
            var depth: usize = 1;
            for (target, 0..) |ch, i| {
                if (ch == '(') depth += 1;
                if (ch == ')') depth -= 1;
                if (depth != 0) continue;
                return .{ .{
                    .text = label,
                    .style = style,
                    .image = if (image) target[0..i] else null,
                    .link = if (image) null else target[0..i],
                }, s.len - target.len + i + 1 };
            }
        }
        return null;
    }

    fn markup(it: *Inline) ?Span {
        const s = it.rest;
        if (s.len == 0) return null;
        var i: usize = 0;
        while (!it.literal and i < s.len) : (i += 1) {
            if (it.match(s[i..])) |pair| {
                if (i == 0) {
                    it.rest = s[pair[1]..];
                    return pair[0];
                }
                it.rest = s[i..];
                return .{ .text = s[0..i], .style = it.base };
            }
        }
        it.rest = "";
        return .{ .text = s, .style = it.base };
    }

    fn next(it: *Inline) ?Span {
        var span = it.prose orelse it.markup() orelse return null;
        it.prose = null;
        if (it.literal or span.style.fg == .code or span.image != null or span.link != null) return span;
        var at: usize = 0;
        while (mem.findAnyPos(u8, span.text, at, "hf")) |i| : (at = i + 1) {
            const url = units.bareUrl(span.text[i..]) orelse continue;
            if (i != 0) {
                it.prose = span.suffix(i);
                span.text = span.text[0..i];
                break;
            }
            if (url.len < span.text.len) it.prose = span.suffix(url.len);
            span.text = url;
            span.link = url;
            break;
        }
        return span;
    }
};

/// One cursor per column; retain a partly consumed span across soft rows.
const Flow = struct {
    tokens: Inline,
    pending: ?Span = null,

    fn rest(f: *const Flow) []const u8 {
        if (f.pending orelse f.tokens.prose) |span| return span.text;
        return f.tokens.rest;
    }

    // A word may cross inline style boundaries. Save both the source cursor
    // and the display-list cut so a soft break can put all of it on the next row.
    const Break = struct { used: u16, count: u32, prefix: Part, next: Flow };

    // Retain exactly the omitted spans. Markdown markers (including link
    // targets) between two runs of spaces must not reach the clipboard.
    fn skipSpaces(f: *Flow, l: *Layout, x: u16) !void {
        while (f.pending orelse f.tokens.next()) |span| {
            f.pending = null;
            var it = v.unicode.graphemeIterator(span.text);
            const end = while (it.next()) |g| {
                if (!units.isSpace(g.bytes(span.text))) break g.start;
            } else span.text.len;
            if (end != 0) try l.add(.{ .x = x, .text = span.text[0..end], .kind = .gap });
            if (end < span.text.len) {
                f.pending = span.suffix(end);
                return;
            }
        }
    }

    fn take(f: *Flow, l: *Layout, start: u16, width: u16) !u16 {
        const row = &l.rows.items[l.rows.items.len - 1];
        var gap: ?Break = null;
        var spaced = true;
        var used: u16 = 0;
        while (f.pending orelse f.tokens.next()) |span| {
            f.pending = null;
            var it = v.unicode.graphemeIterator(span.text);
            const x = start + used;
            while (it.next()) |g| {
                const glyph = g.bytes(span.text);
                if (!f.tokens.literal) {
                    const space = units.isSpace(glyph);
                    if (space and !spaced) gap = .{
                        .used = used,
                        .count = row.count,
                        .prefix = span.part(x, span.text[0..g.start]),
                        .next = .{ .tokens = f.tokens, .pending = span.suffix(g.start) },
                    };
                    spaced = space;
                }
                const n = v.gwidth.gwidth(glyph, .unicode);
                if (n > width - used) {
                    if (gap) |br| {
                        row.count = br.count;
                        l.parts.shrinkRetainingCapacity(row.first + row.count);
                        if (br.prefix.text.len != 0) try l.add(br.prefix);
                        f.* = br.next;
                        try f.skipSpaces(l, start);
                        return br.used;
                    }
                    if (g.start != 0) try l.add(span.part(x, span.text[0..g.start]));
                    var tail = g.start;
                    if (used == 0) {
                        try l.add(span.part(x, "…"));
                        tail += g.bytes(span.text).len;
                        used = width;
                    }
                    if (tail < span.text.len) f.pending = span.suffix(tail);
                    if (!f.tokens.literal and tail != g.start) try f.skipSpaces(l, start);
                    return used;
                }
                used += n;
            }
            if (span.text.len != 0) try l.add(span.part(x, span.text));
        }
        return used;
    }
};

const Line = struct {
    style: Style = .{},
    marker: []const u8 = "",
    accent: Role = .accent,
    indent: u16 = 0,
    hang: u16 = 0,
    rail: bool = false,
    code: bool = false,
};

fn wrap(l: *Layout, start: usize, end: usize, text: []const u8, line: Line) !void {
    const hang = @min(l.width - 1, line.hang);
    var flow: Flow = .{ .tokens = .{ .rest = text, .base = line.style, .literal = line.code } };
    var off = start;
    while (true) {
        try l.begin(off, end);
        if (line.code) try l.fill(0, l.width, " ", line.style);
        if ((line.rail or off == start) and hang >= line.indent +| t.width(line.marker))
            try l.put(line.indent, line.marker, .{ .fg = line.accent, .bg = line.style.bg });
        _ = try flow.take(l, hang, l.width - hang);
        const next = flow.rest();
        if (next.len == 0) break;
        off = @intFromPtr(next.ptr) - @intFromPtr(l.text.ptr);
        l.rows.items[l.rows.items.len - 1].end = off;
    }
}

fn paragraph(l: *Layout, start: usize, end: usize, s: []const u8, line: Line) !void {
    var text = s;
    var off = start;
    if (mem.find(u8, s, "![") != null) {
        var it: Inline = .{ .rest = s, .base = line.style };
        while (it.next()) |span| {
            if (span.image) |path| {
                const before = @intFromPtr(span.text.ptr) - @intFromPtr(text.ptr) - 2;
                const prefix = mem.trimEnd(u8, text[0..before], " ");
                const at = @intFromPtr(text.ptr) - @intFromPtr(l.text.ptr) + before;
                if (prefix.len > 0) try l.wrap(off, at, prefix, line);
                off = end - it.rest.len;
                try l.picture(at, off, span.text, path);
                text = it.rest;
            }
        }
        if (off != start) {
            text = mem.trimStart(u8, text, " ");
            if (text.len == 0) return;
        }
    }
    try l.wrap(off, end, text, line);
}

fn codeLine(line: []const u8, diff: bool) Line {
    var st: Style = .{ .fg = .text, .bg = .tool_bg };
    if (diff and line.len != 0) {
        if (mem.startsWith(u8, line, "@@")) {
            st.fg = .focus;
            st.bold = true;
        } else if (line[0] == '+') {
            st.fg = .success;
            st.bg = .diff_add_bg;
        } else if (line[0] == '-') {
            st.fg = .@"error";
            st.bg = .diff_del_bg;
        }
    }
    return .{ .code = true, .marker = "│", .rail = true, .hang = 2, .accent = .border, .style = st };
}

fn ordinary(l: *Layout, start: usize, end: usize, s: []const u8) !void {
    const trim = mem.trim(u8, s, " ");
    if (mem.eql(u8, trim, "---") or mem.eql(u8, trim, "***") or mem.eql(u8, trim, "___")) {
        try l.begin(start, end);
        return l.fill(0, l.width, "─", border_style);
    }
    const left = mem.trimStart(u8, s, " ");
    const indent: u16 = @intCast(@min(s.len - left.len, l.width - 1));
    for ([_][]const u8{ "# ", "## ", "### " }, [_]Role{ .accent, .focus, .text }) |prefix, fg| {
        if (mem.cutPrefix(u8, left, prefix)) |text| return l.paragraph(start, end, text, .{ .style = .{ .fg = fg, .bold = true } });
    }
    if (left.len >= 2 and left[1] == ' ') {
        if (left[0] == '-' or left[0] == '*') return l.paragraph(start, end, left[2..], .{
            .marker = "•",
            .indent = indent,
            .hang = indent +| 2,
        });
        if (left[0] == '>') return l.paragraph(start, end, left[2..], .{
            .marker = "▎",
            .accent = .accent,
            .indent = indent,
            .hang = indent +| 2,
            .rail = true,
            .style = .{ .fg = .subtle, .italic = true },
        });
    }
    var n: usize = 0;
    while (n < left.len and std.ascii.isDigit(left[n])) n += 1;
    if (n > 0 and n <= 9 and mem.startsWith(u8, left[n..], ". ")) return l.paragraph(start, end, left[n + 2 ..], .{
        .marker = left[0 .. n + 1],
        .accent = .subtle,
        .indent = indent,
        .hang = indent +| @as(u16, @intCast(n + 2)),
    });
    try l.paragraph(start, end, s, .{});
}

const Fence = struct {
    mark: u8,
    count: usize,
    lang: []const u8,

    fn parse(line: []const u8) ?Fence {
        const trim = mem.trimStart(u8, line, " ");
        if (line.len - trim.len > 3) return null;
        if (trim.len < 3 or (trim[0] != '`' and trim[0] != '~')) return null;
        var count: usize = 1;
        while (count < trim.len and trim[count] == trim[0]) count += 1;
        if (count < 3 or (trim[0] == '`' and mem.findScalar(u8, trim[count..], '`') != null)) return null;
        return .{
            .mark = trim[0],
            .count = count,
            .lang = mem.sliceTo(mem.trimStart(u8, trim[count..], " "), ' '),
        };
    }

    fn closes(open: Fence, line: []const u8) bool {
        const end = parse(line) orelse return false;
        return end.mark == open.mark and end.count >= open.count and end.lang.len == 0;
    }
};

/// Borrow the literal body of the last complete fence, including its final LF.
pub fn lastCode(text: []const u8) ?[]const u8 {
    var body: ?[]const u8 = null;
    var inside: ?Fence = null;
    var from: usize = 0;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const at = @intFromPtr(line.ptr) - @intFromPtr(text.ptr);
        if (inside) |f| {
            if (f.closes(line)) {
                body = text[from..at];
                inside = null;
            }
        } else if (Fence.parse(line)) |f| {
            inside = f;
            from = at + line.len + 1;
        }
    }
    return body;
}

fn fence(l: *Layout, start: usize, end: usize, lang: ?[]const u8) !void {
    try l.begin(start, end);
    try l.put(0, if (lang != null) "╭" else "╰", border_style);
    try l.fill(1, l.width - 1, "─", border_style);
    if (lang) |label| {
        if (label.len > 0 and l.width > 5) {
            try l.put(2, " ", border_style);
            try l.put(3, label, .{ .fg = .code });
            if (t.width(label) < l.width - 3) try l.put(3 + t.width(label), " ", border_style);
        }
    }
}

pub fn layout(d: anytype, a: A, width: u16) !void {
    var l: Layout = .{ .a = a, .text = d.text.items, .rows = &d.rows, .parts = &d.parts, .media_cache = &d.media_cache, .width = width };
    const s = d.text.items;
    if (d.preview) return l.picture(0, s.len, "", s);
    var inside: ?Fence = null;
    var diff = false;
    var hunk = false;
    var pos: usize = 0;
    while (pos <= s.len) {
        const line = mem.sliceTo(s[pos..], '\n');
        const end = pos + line.len;
        const start = pos;
        pos = end + 1;
        const trim = mem.trim(u8, line, " ");
        if (inside) |f| {
            if (f.closes(line)) {
                inside = null;
                try l.fence(start, end, null);
            } else try l.wrap(start, end, line, codeLine(line, diff));
            continue;
        }
        if (Fence.parse(line)) |f| {
            hunk = false;
            inside = f;
            diff = std.ascii.eqlIgnoreCase(f.lang, "diff") or std.ascii.eqlIgnoreCase(f.lang, "patch");
            try l.fence(start, end, f.lang);
            continue;
        }
        hunk = mem.startsWith(u8, line, "@@") or mem.startsWith(u8, line, "--- ") or mem.startsWith(u8, line, "+++ ") or
            (hunk and line.len != 0 and mem.findScalar(u8, " +-\\", line[0]) != null);
        if (hunk) {
            try l.wrap(start, end, line, codeLine(line, true));
        } else if (pos < s.len and trim.len > 1 and trim[0] == '|' and try l.table(start, trim, &pos)) {
            continue;
        } else try l.ordinary(start, end, line);
    }
}

const max_columns = 48; // bound stack storage per table, independent of terminal width

const Column = struct {
    alignment: enum { left, center, right } = .left,
    natural: u16 = 2,
    width: u16 = 0,
};

const Pipes = struct {
    rest: ?[]const u8,

    fn init(line: []const u8) Pipes {
        const trimmed = mem.trim(u8, line, " ");
        const body = mem.cutPrefix(u8, trimmed, "|") orelse return .{ .rest = null };
        return .{ .rest = mem.cutSuffix(u8, body, "|") orelse body };
    }

    fn next(p: *Pipes) ?[]const u8 {
        const s = p.rest orelse return null;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
            } else if (s[i] == '|') {
                p.rest = s[i + 1 ..];
                return mem.trim(u8, s[0..i], " ");
            }
        }
        p.rest = null;
        return mem.trim(u8, s, " ");
    }
};

fn measure(cols: []Column, line: []const u8) void {
    var p = Pipes.init(line);
    for (cols) |*c| {
        var it: Inline = .{ .base = .{}, .rest = p.next() orelse break };
        var n: u16 = 0;
        while (it.next()) |span| n +|= t.width(span.text);
        c.natural = @max(c.natural, n);
    }
}

fn border(l: *Layout, off: usize, cols: []Column, pad: u16, symbols: [3][]const u8) !void {
    try l.begin(off, off);
    try l.put(0, symbols[0], border_style);
    var x: u16 = 1;
    for (cols, 0..) |c, i| {
        const n = c.width + 2 * pad;
        try l.fill(x, n, "─", border_style);
        x += n;
        try l.put(x, if (i + 1 == cols.len) symbols[2] else symbols[1], border_style);
        x += 1;
    }
}

fn tableRow(l: *Layout, off: usize, line: []const u8, cols: []Column, pad: u16, header: bool) !void {
    var cells: [max_columns]Flow = undefined;
    var p = Pipes.init(line);
    const base: Style = if (header) .{ .bold = true, .fg = .accent, .bg = .tool_bg } else .{};
    for (cells[0..cols.len]) |*cell| cell.* = .{ .tokens = .{ .rest = p.next() orelse "", .base = base } };
    var more = true;
    while (more) {
        more = false;
        try l.begin(off, off + line.len);
        try l.add(.{ .x = 0, .text = "│", .style = border_style, .kind = .cell });
        var x: u16 = 1;
        for (cols, cells[0..cols.len]) |c, *cell| {
            const n = c.width + pad * 2;
            if (header) try l.fill(x, n, " ", base);
            const first = l.parts.items.len;
            const used = try cell.take(l, x + pad, c.width);
            const gap = c.width - used;
            const shift = switch (c.alignment) {
                .left => 0,
                .right => gap,
                .center => gap / 2,
            };
            for (l.parts.items[first..]) |*part| part.x += shift;
            more = more or cell.rest().len != 0;
            x += n;
            try l.add(.{ .x = x, .text = "│", .style = border_style, .kind = .cell });
            x += 1;
        }
    }
}

fn table(l: *Layout, start: usize, header: []const u8, pos: *usize) !bool {
    if (header[header.len - 1] != '|') return false;
    const s = l.text;
    const sep = mem.sliceTo(s[pos.*..], '\n');
    var p = Pipes.init(sep);
    var heads = Pipes.init(header);
    var storage: [max_columns]Column = undefined;
    var count: u16 = 0;
    while (p.next()) |mark| {
        if (count == storage.len or heads.next() == null) return false;
        const left = mem.startsWith(u8, mark, ":");
        const right = mem.endsWith(u8, mark, ":");
        const dashes = mem.trim(u8, mark, ":");
        if (dashes.len < 3 or dashes.len + @as(usize, @intFromBool(left)) + @as(usize, @intFromBool(right)) != mark.len or mem.trim(u8, dashes, "-").len != 0) return false;
        storage[count] = .{ .alignment = if (!right) .left else if (left) .center else .right };
        count += 1;
    }
    // When even an unpadded grid cannot hold one CJK glyph per column, keep the text.
    if (heads.next() != null or count == 0 or l.width < count * 3 + 1) return false;
    const cols = storage[0..count];
    measure(cols, header);
    const body = pos.* + sep.len + 1;
    var end = body;
    while (end < s.len) {
        const line = mem.sliceTo(s[end..], '\n');
        if (!mem.startsWith(u8, mem.trimStart(u8, line, " "), "|")) break;
        measure(cols, line);
        end += line.len + 1;
    }
    const pad: u16 = @intFromBool(l.width >= count * 5 + 1);
    var budget: usize = l.width - 1 - count * (1 + 2 * pad);
    var total: usize = 0;
    for (cols) |c| total += c.natural;
    // Reserve the minimum, then distribute spare cells in proportion to demand.
    budget = @min(total, budget) - count * 2;
    total -= count * 2;
    for (cols) |*c| {
        const extra = c.natural - 2;
        const share = budget * extra / @max(1, total);
        c.width = @intCast(share + 2);
        total -= extra;
        budget -= share;
    }
    try l.border(start, cols, pad, .{ "╭", "┬", "╮" });
    try l.tableRow(start, s[start .. pos.* - 1], cols, pad, true);
    try l.border(pos.*, cols, pad, .{ "├", "┼", "┤" });
    pos.* = body;
    while (pos.* < end) {
        const line = mem.sliceTo(s[pos.*..], '\n');
        try l.tableRow(pos.*, line, cols, pad, false);
        pos.* += line.len + 1;
    }
    try l.border(end - 1, cols, pad, .{ "╰", "┴", "╯" });
    return true;
}

fn rowParts(d: anytype, i: usize) []const Part {
    const r = d.rows.items[i];
    return d.parts.items[r.first..][0..r.count];
}

test "streaming Markdown: bullets are not deletions; only patches and hunks color code" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const cases = [_]struct { []const u8, []const u8, Role }{
        .{ "- item", "item", .text },               .{ "+ list", "+ list", .text },               .{ "```zig", "zig", .code },
        .{ "- item", "- item", .text },             .{ "@@ not a hunk", "@@ not a hunk", .text },
        .{ "```", "╰", .border },
        .{ "```diff", "diff", .code },              .{ "- removed", "- removed", .@"error" },     .{ "+ added", "+ added", .success },
        .{ "```", "╰", .border },
        .{ "- item", "item", .text },               .{ "~~~patch", "patch", .code },              .{ "+ added", "+ added", .success },
        .{ "~~~", "╰", .border },
        .{ "--- a/file", "--- a/file", .@"error" }, .{ "+++ b/file", "+++ b/file", .success },    .{ "@@ -1 +1 @@", "@@ -1 +1 @@", .focus },
        .{ "-old", "-old", .@"error" },             .{ "+new", "+new", .success },                .{ "", "", .text },
        .{ "- item", "item", .text },
    };
    for (cases, 0..) |case, i| {
        try d.append(a, case[0]);
        try d.layout(a, 80);
        const parts = rowParts(&d, i);
        if (case[0].len == 0) {
            try test_.expectEqual(0, parts.len);
        } else for (parts) |part| {
            if (!mem.eql(u8, part.text, case[1])) continue;
            try test_.expectEqual(case[2], part.style.fg);
            if (case[2] == .@"error") try test_.expectEqual(.diff_del_bg, part.style.bg);
            if (case[2] == .success) try test_.expectEqual(.diff_add_bg, part.style.bg);
            if (case[2] == .focus) try test_.expect(part.style.bold);
            break;
        } else return error.MissingPart;
        try d.append(a, "\n");
    }
    try test_.expectEqual(.tool_bg, rowParts(&d, 3)[0].style.bg);
    try test_.expectEqualStrings("│", rowParts(&d, 3)[1].text);
    try test_.expectEqualStrings("•", rowParts(&d, 20)[0].text);
}

test "headings, hanging markers, rules, balanced spans and cards are Markdown-only" {
    const test_ = std.testing;
    const a = test_.allocator;
    const input = "# A\n## B\n### C\n  * nested\n12. order\n> quote\n---\n***\n___\n**bold** `x` [go](here) **open\n" ++
        "before ![alt](missing) after\n```\n![literal](ignored) **x**\n```";
    var d: @import("render_text.zig") = .{};
    defer d.deinit(a);
    try d.replace(a, input);
    try d.layout(a, 120);
    try test_.expectEqualStrings(input, d.text.items);
    try test_.expect(d.parts.items.len == 0 and d.media_cache.head == null);
    d.mode = .markdown;
    try d.replace(a, input);
    try d.layout(a, 120);
    for ([_]Role{ .accent, .focus, .text }, 0..) |color, i| {
        const h = rowParts(&d, i)[0];
        try test_.expect(h.style.bold and h.text.len == 1);
        try test_.expectEqual(color, h.style.fg);
    }
    const bullet = rowParts(&d, 3)[0];
    try test_.expectEqualStrings("•", bullet.text);
    try test_.expectEqual(2, bullet.x);
    try test_.expectEqual(.accent, bullet.style.fg);
    try test_.expectEqualStrings("12.", rowParts(&d, 4)[0].text);
    try test_.expectEqualStrings("▎", rowParts(&d, 5)[0].text);
    try test_.expect(rowParts(&d, 5)[1].style.italic);
    for (6..9) |i| try test_.expectEqual(120, rowParts(&d, i)[0].repeat);
    const inline_parts = rowParts(&d, 9);
    try test_.expect(inline_parts[0].style.bold);
    try test_.expectEqualStrings("bold", inline_parts[0].text);
    try test_.expectEqual(.overlay_bg, inline_parts[2].style.bg);
    try test_.expectEqual(.code, inline_parts[2].style.fg);
    try test_.expectEqualStrings("go", inline_parts[4].text);
    try test_.expectEqual(.text, inline_parts[4].style.fg);
    try test_.expectEqualStrings("here", inline_parts[4].link.?);
    try test_.expectEqualStrings(" **open", inline_parts[5].text);
    try test_.expectEqualStrings("before", rowParts(&d, 10)[0].text);
    try test_.expectEqualStrings("alt", rowParts(&d, 11)[0].card.?.alt);
    try test_.expectEqualStrings("after", rowParts(&d, 12)[0].text);
    try test_.expectEqualStrings("![literal](ignored) **x**", rowParts(&d, 14)[2].text);
    try test_.expect(d.media_cache.head.?.next == null);
}

test "words wrap across inline styles and align under markers and in table cells" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    try d.replace(a, "alpha **ch**ange\n- alpha   change\n> alpha change\n1. hello change\n```\nalpha change\n```\n@@ a change");
    try d.layout(a, 9);
    try test_.expectEqualStrings("alpha", rowParts(&d, 0)[0].text);
    const styled = rowParts(&d, 1);
    try test_.expectEqualStrings("ch", styled[0].text);
    try test_.expect(styled[0].style.bold);
    try test_.expectEqualStrings("ange", styled[1].text);
    for ([_]usize{ 3, 5, 7 }, [_]u16{ 2, 2, 3 }) |i, indent| {
        const continuation = rowParts(&d, i);
        const word = continuation[continuation.len - 1];
        try test_.expectEqual(indent, word.x);
        try test_.expectEqualStrings("change", word.text);
    }
    try test_.expectEqualStrings("▎", rowParts(&d, 5)[0].text);
    try test_.expectEqualStrings("alpha c", rowParts(&d, 9)[2].text);
    try test_.expectEqualStrings("hange", rowParts(&d, 10)[2].text);
    try test_.expectEqualStrings("@@ a ch", rowParts(&d, 12)[2].text);

    try d.replace(a, "界  x");
    try d.layout(a, 1);
    try test_.expectEqual(2, d.rows.items.len);
    try test_.expectEqualStrings("…", rowParts(&d, 0)[0].text);
    try test_.expectEqualStrings("x", rowParts(&d, 1)[0].text);

    try d.replace(a, "| Value |\n| --- |\n| alpha change |");
    try d.layout(a, 11);
    for ([_][]const u8{ "alpha", "change" }, 3..) |word, i| {
        const cell = rowParts(&d, i);
        try test_.expectEqualStrings(word, cell[1].text);
        try test_.expectEqual(2, cell[1].x);
        try test_.expectEqual(10, cell[cell.len - 1].x);
    }
}

test "pipe tables: bytewise streaming, rendered grapheme widths, alignment and wrapping" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const input = "| **Key** | Column | Count |\n|:---|:---:|---:|\n| **界** | `👩‍🚀` | 7 |";
    for (input) |byte| {
        try d.append(a, &.{byte});
        try d.layout(a, 80);
        for (d.rows.items) |row| try test_.expect(std.unicode.utf8ValidateSlice(d.text.items[row.start..row.end]));
    }
    try test_.expectEqual(5, d.rows.items.len);
    const header = rowParts(&d, 1)[2];
    try test_.expectEqualStrings("Key", header.text);
    try test_.expect(header.style.bold);
    try test_.expectEqual(.accent, header.style.fg);
    try test_.expectEqual(.tool_bg, header.style.bg);
    const row = rowParts(&d, 3);
    try test_.expectEqualStrings("界", row[1].text);
    try test_.expect(row[1].style.bold);
    try test_.expectEqual(2, row[1].x);
    try test_.expectEqualStrings("👩‍🚀", row[3].text);
    try test_.expectEqual(.overlay_bg, row[3].style.bg);
    try test_.expectEqual(10, row[3].x);
    try test_.expectEqual(21, row[5].x);
    try test_.expectEqual(23, row[6].x);
    try d.append(a, "\n| more | abcdefghij\\|**klmno** | 1234567890");
    for (1..25) |cols| {
        try d.layout(a, @intCast(cols));
        if (cols < 10) continue; // gracefully unboxed when even CJK cannot fit
        const top = rowParts(&d, 0);
        try test_.expectEqualStrings("╭", top[0].text);
        try test_.expectEqual(cols - 1, top[6].x);
        try test_.expect(d.rows.items.len > 6);
        for (d.rows.items, 0..) |_, i| {
            var edges: usize = 0;
            for (rowParts(&d, i)) |p| {
                if (p.kind == .gap) continue;
                if (p.repeat == 0 and p.style.fg == .border) {
                    try test_.expectEqual(top[2 * edges].x, p.x);
                    edges += 1;
                } else try test_.expect(p.x + @max(p.repeat, t.width(p.text)) <= top[2 * edges].x);
            }
            try test_.expectEqual(4, edges);
        }
    }
}

test "a wrapped label or bare URL retains one borrowed target across word and grapheme breaks" {
    const T = std.testing;
    const a = T.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const url = "https://a.test/b(c)[d]{e}";
    const target = "./a b#L5";
    try d.replace(a, "see [long link 界面](" ++ target ++ ") and **here (" ++ url ++ ")).,;:!?**\n" ++
        "`https://inline` src/foo.zig:483\n```\nhttps://code\n```\n");
    for ([_]u16{ 3, 6, 11, 80 }) |width| {
        try d.layout(a, width);
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(a);
        var bare: std.ArrayList(u8) = .empty;
        defer bare.deinit(a);
        for (d.parts.items) |part| {
            const link = part.link orelse continue;
            try T.expectEqual(.text, part.style.fg); // resolved only at paint time
            if (mem.eql(u8, link, target)) {
                for (part.text) |b| if (b != ' ') try label.append(a, b);
            } else {
                try T.expectEqualStrings(url, link);
                try T.expect(part.style.bold);
                try bare.appendSlice(a, part.text);
            }
        }
        try T.expectEqualStrings("longlink界面", label.items);
        try T.expectEqualStrings(url, bare.items);
    }
    for ([_][]const u8{ " ", "\n", "\u{3000}", "\"", "<", ">", "\u{9c}", "\x9c", "\x1b" }) |sep| {
        const raw = try a.print("http://h/x(a))]}}.{s}tail", .{sep});
        defer a.free(raw);
        try T.expectEqualStrings("http://h/x(a)", units.bareUrl(raw).?);
    }
}

test "fence info and zero to three spaces agree in layout and lastCode" {
    const T = std.testing;
    const a = T.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const input = "```name```\n   ```zig\nvalid()\n    ```\n```\n    ```txt\nignored\n    ```";
    try d.replace(a, input);
    try d.layout(a, 50);
    try T.expectEqualStrings("valid()\n    ```\n", lastCode(input).?);
    try T.expectEqualStrings("╭", rowParts(&d, 1)[0].text);
    try T.expectEqualStrings("    ```", rowParts(&d, 3)[2].text);
    try T.expectEqualStrings("╰", rowParts(&d, 4)[0].text);
    try T.expectEqual(.text, rowParts(&d, 6)[0].style.fg);
}
