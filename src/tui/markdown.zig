//! Width-dependent display list for a sanitized Markdown document. A row borrows
//! text until the next edit. Inline parsing, wrapping and table measurement share
//! the same spans; no terminal escape sequences or padding bytes are synthesized.

const std = @import("std");
const v = @import("vaxis");
const units = @import("text_units.zig");
const t = @import("theme.zig");
const marks = @import("ui.zig").glyph;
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
    file: ?[]const u8 = null,
    repeat: u16 = 0,
    kind: enum { decoration, content, gap, cell } = .decoration,
    card: ?*media.Card = null,

    pub fn paint(p: Part, pal: *const t.Palette, w: v.Window, y: u16, links: anytype) void {
        if (p.kind == .gap) return;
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
    file: ?[]const u8 = null,

    fn part(span: Span, x: u16, text: []const u8) Part {
        return .{ .x = x, .text = text, .style = span.style, .link = span.link, .file = span.file, .kind = .content };
    }

    fn suffix(span: Span, at: usize) Span {
        var tail = span;
        tail.text = span.text[at..];
        return tail;
    }
};

const punctuation = "。，；：！？（）【】《》「」、";

fn fileName(s: []const u8) ?[]const u8 {
    var n: usize = 0;
    while (n < s.len) : (n += 1) {
        if (n >= std.Io.Dir.max_path_bytes) return null;
        if (s[n] < 128) {
            if (!std.ascii.isAlphanumeric(s[n]) and mem.findScalar(u8, "_./-+:~", s[n]) == null) break;
        } else {
            const len = std.unicode.utf8ByteSequenceLength(s[n]) catch return null;
            if (len == 3 and mem.find(u8, punctuation, s[n..][0..3]) != null) break;
            n += len - 1;
        }
    }
    const token = mem.trimEnd(u8, s[0..n], ".:");
    const path = @import("panel/reader.zig").Request.parse(token).path;
    if (path.len == 0 or path[path.len - 1] == '/' or mem.findScalar(u8, path, ':') != null or mem.find(u8, path, "//") != null) return null;
    const slash = mem.findScalarLast(u8, path, '/') orelse return null;
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (mem.eql(u8, part, "..")) return null;
    if (mem.startsWith(u8, path, "./")) return token;
    const dot = mem.findScalarLast(u8, path, '.') orelse return null;
    if (dot <= slash + 1) return null;
    // Digits alone are a version, as in 1.2/1.3.
    for (path[dot + 1 ..]) |c| if (!std.ascii.isDigit(c)) return token;
    return null;
}

const Flank = enum {
    space,
    punct,
    word,

    fn at(s: []const u8, last: bool) Flank {
        if (s.len == 0) return .space;
        var i = if (last) s.len - 1 else 0;
        while (s[i] & 0xc0 == 0x80) i -= 1;
        const unicode = @import("uucode");
        const cp = unicode.utf8.Iterator.init(s[i..]).peek().?;
        return switch (unicode.get(.general_category, cp)) {
            .separator_space => .space,
            .punctuation_connector, .punctuation_dash, .punctuation_open, .punctuation_close, .punctuation_initial_quote, .punctuation_final_quote, .punctuation_other => .punct,
            .symbol_math, .symbol_currency, .symbol_modifier, .symbol_other => .punct,
            else => .word,
        };
    }

    fn allows(inner: Flank, outer: Flank) bool {
        return inner == .word or (inner == .punct and outer != .word);
    }
};

const Inline = struct {
    rest: []const u8,
    base: Style,
    literal: bool = false,
    images_as_text: bool = false,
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
        if (s[0] == '*') {
            const left = it.rest[0 .. it.rest.len - s.len];
            if (left.len != 0 and mem.findScalar(u8, "*\\", left[left.len - 1]) != null) return null;
            const n = mem.findAny(u8, s[1..], "*`\\") orelse return null;
            const body, const right = .{ s[1..][0..n], s[n + 2 ..] };
            if (n == 0 or s[n + 1] != '*' or mem.startsWith(u8, right, "*")) return null;
            // A file pattern or a product can also flank both stars.
            if (body[0] == '/' or body[n - 1] == '/' or mem.eql(u8, body, ".")) return null;
            if (mem.endsWith(u8, left, "/") or (n > 1 and body[0] == '.' and std.ascii.isAlphanumeric(body[1]))) return null;
            if (right.len > 1 and right[0] == '.' and std.ascii.isAlphanumeric(right[1])) return null;
            if (left.len > 0 and std.ascii.isDigit(left[left.len - 1]) and std.ascii.isDigit(body[0])) return null;
            if (!Flank.at(body, false).allows(Flank.at(left, true)) or !Flank.at(body, true).allows(Flank.at(right, false))) return null;
            style.italic = true;
            return .{ .{ .text = body, .style = style }, n + 2 };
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
                    .text = if (image and it.images_as_text) s[0 .. s.len - target.len + i + 1] else label,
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
        if (it.literal or span.image != null or span.link != null) return span;
        for (span.text, 0..) |ch, i| {
            const url = if ((ch == 'h' or ch == 'f') and span.style.fg != .code) units.bareUrl(span.text[i..]) else null;
            const name = url orelse blk: {
                if (i != 0 and mem.findScalar(u8, " (['\"<,;", span.text[i - 1]) == null and
                    !(i >= 3 and span.text[i - 3] >= 0xe0 and mem.find(u8, punctuation, span.text[i - 3 .. i]) != null)) continue;
                break :blk fileName(span.text[i..]) orelse continue;
            };
            if (i != 0) {
                it.prose = span.suffix(i);
                span.text = span.text[0..i];
                break;
            }
            if (name.len < span.text.len) it.prose = span.suffix(name.len);
            span.text = name;
            if (url == null) span.file = name else span.link = url;
            break;
        }
        return span;
    }
};

/// One cursor per column; retain a partly consumed span across soft rows.
const Flow = struct {
    tokens: Inline,
    pending: ?Span = null,
    prev: units.Before = .{},

    fn rest(f: *const Flow) []const u8 {
        if (f.pending orelse f.tokens.prose) |span| return span.text;
        return f.tokens.rest;
    }

    // A word may cross inline style boundaries, and a row may break at one
    // beside CJK text (`units.breaks`). Save both the source cursor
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

    /// The next visible grapheme, or "" at the end.
    fn peek(f: Flow) []const u8 {
        var ahead = f;
        while (ahead.pending orelse ahead.tokens.next()) |span| {
            ahead.pending = null;
            var it = v.unicode.graphemeIterator(span.text);
            while (it.next()) |g| {
                const glyph = g.bytes(span.text);
                if (!units.isSpace(glyph)) return glyph;
            }
        }
        return "";
    }

    fn take(f: *Flow, l: *Layout, start: u16, width: u16) !u16 {
        const row = &l.rows.items[l.rows.items.len - 1];
        var gap: ?Break = null;
        // Spaces beside punctuation that should not start or end a row: the last resort.
        var loose: ?Break = null;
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
                    // Inside inline code only a space breaks.
                    const inside = g.start != 0 and span.style.fg == .code;
                    if (if (space) !spaced else used != 0 and !inside and units.breaks(f.prev.glyph, glyph)) {
                        const next: Flow = .{ .tokens = f.tokens, .pending = span.suffix(g.start), .prev = f.prev };
                        const allowed = !space or inside or f.prev.breaksAtSpace(next.peek());
                        (if (allowed) &gap else &loose).* = .{
                            .used = used,
                            .count = row.count,
                            .prefix = span.part(x, span.text[0..g.start]),
                            .next = next,
                        };
                    }
                    spaced = space;
                }
                const n = v.gwidth.gwidth(glyph, .unicode);
                if (n > width - used) {
                    if (gap orelse loose) |br| {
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
                        try l.add(span.part(x, marks.ellipsis));
                        tail += g.bytes(span.text).len;
                        used = width;
                    }
                    if (tail < span.text.len) f.pending = span.suffix(tail);
                    if (!f.tokens.literal and tail != g.start) try f.skipSpaces(l, start);
                    return used;
                }
                if (!f.tokens.literal) f.prev.push(glyph);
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
    var flow: Flow = .{ .tokens = .{ .rest = text, .base = line.style, .literal = line.code, .images_as_text = l.media_cache.as_text } };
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
    if (!l.media_cache.as_text and mem.find(u8, s, "![") != null) {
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
    return .{ .code = true, .marker = marks.gutter, .rail = true, .hang = 2, .accent = .border, .style = st };
}

fn ordinary(l: *Layout, start: usize, end: usize, s: []const u8) !void {
    const trim = mem.trim(u8, s, " ");
    if (mem.eql(u8, trim, "---") or mem.eql(u8, trim, "***") or mem.eql(u8, trim, "___")) {
        try l.begin(start, end);
        return l.fill(0, l.width, marks.rule, border_style);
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
    try l.put(0, if (lang != null) marks.top_left else marks.bottom_left, border_style);
    try l.fill(1, l.width - 1, marks.rule, border_style);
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
        hunk = mem.startsWith(u8, line, "diff --git ") or mem.startsWith(u8, line, "@@") or mem.startsWith(u8, line, "--- ") or mem.startsWith(u8, line, "+++ ") or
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
    /// The widest run that does not wrap without splitting a word.
    word: u16 = 2,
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

fn measure(cols: []Column, line: []const u8, images_as_text: bool) void {
    var p = Pipes.init(line);
    for (cols) |*c| {
        var it: Inline = .{ .base = .{}, .rest = p.next() orelse break, .images_as_text = images_as_text };
        var n: u16 = 0;
        var word: u16 = 0;
        var prev: []const u8 = " ";
        while (it.next()) |span| {
            var graphemes = v.unicode.graphemeIterator(span.text);
            while (graphemes.next()) |g| {
                const glyph = g.bytes(span.text);
                const w = v.gwidth.gwidth(glyph, .unicode);
                n +|= w;
                // An emoji counts as a word of its own.
                const emoji = w > 1 and !units.isCjk(prev) and !units.isCjk(glyph);
                word = if (units.isSpace(glyph)) 0 else if (emoji or units.breaks(prev, glyph)) w else word +| w;
                c.word = @max(c.word, word);
                prev = glyph;
            }
        }
        c.natural = @max(c.natural, n);
    }
}

/// Short columns keep their natural width and the long ones share the rest
/// evenly. When the words alone overflow, as many columns as can keep theirs
/// whole, the shortest words first.
fn fit(cols: []Column, room: usize) void {
    var order: [max_columns]u8 = undefined;
    for (order[0..cols.len], 0..) |*o, i| o.* = @intCast(i);
    mem.sort(u8, order[0..cols.len], cols, shorterWord);
    var free = room -| 2 * cols.len;
    for (order[0..cols.len]) |i| {
        const extra = cols[i].word - 2;
        if (extra <= free) free -= extra else cols[i].word = 2;
    }
    var level: u16 = 2;
    while (level < room and sum(cols, level + 1) <= room) level += 1;
    var spare = room -| sum(cols, level);
    for (cols) |*c| {
        c.width = clamped(c.*, level);
        if (spare != 0 and clamped(c.*, level + 1) > c.width) {
            c.width += 1;
            spare -= 1;
        }
    }
}

fn shorterWord(cols: []const Column, l: u8, r: u8) bool {
    return cols[l].word < cols[r].word;
}

fn clamped(c: Column, level: u16) u16 {
    return @max(c.word, @min(c.natural, level));
}

fn sum(cols: []const Column, level: u16) usize {
    var n: usize = 0;
    for (cols) |c| n += clamped(c, level);
    return n;
}

fn border(l: *Layout, off: usize, cols: []Column, pad: u16, symbols: [3][]const u8) !void {
    try l.begin(off, off);
    try l.put(0, symbols[0], border_style);
    var x: u16 = 1;
    for (cols, 0..) |c, i| {
        const n = c.width + 2 * pad;
        try l.fill(x, n, marks.rule, border_style);
        x += n;
        try l.put(x, if (i + 1 == cols.len) symbols[2] else symbols[1], border_style);
        x += 1;
    }
}

fn tableRow(l: *Layout, off: usize, line: []const u8, cols: []Column, pad: u16, header: bool) !void {
    var cells: [max_columns]Flow = undefined;
    var p = Pipes.init(line);
    const base: Style = if (header) .{ .bold = true, .fg = .accent, .bg = .tool_bg } else .{};
    for (cells[0..cols.len]) |*cell| cell.* = .{ .tokens = .{ .rest = p.next() orelse "", .base = base, .images_as_text = l.media_cache.as_text } };
    var more = true;
    while (more) {
        more = false;
        try l.begin(off, off + line.len);
        try l.add(.{ .x = 0, .text = marks.gutter, .style = border_style, .kind = .cell });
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
            try l.add(.{ .x = x, .text = marks.gutter, .style = border_style, .kind = .cell });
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
    measure(cols, header, l.media_cache.as_text);
    const body = pos.* + sep.len + 1;
    var end = body;
    while (end < s.len) {
        const line = mem.sliceTo(s[end..], '\n');
        if (!mem.startsWith(u8, mem.trimStart(u8, line, " "), "|")) break;
        measure(cols, line, l.media_cache.as_text);
        end += line.len + 1;
    }
    const pad: u16 = @intFromBool(l.width >= count * 5 + 1);
    fit(cols, l.width - 1 - count * (1 + 2 * pad));
    try l.border(start, cols, pad, .{ marks.top_left, "┬", marks.top_right });
    try l.tableRow(start, s[start .. pos.* - 1], cols, pad, true);
    try l.border(pos.*, cols, pad, .{ "├", marks.axis, marks.tick });
    pos.* = body;
    while (pos.* < end) {
        const line = mem.sliceTo(s[pos.*..], '\n');
        try l.tableRow(pos.*, line, cols, pad, false);
        pos.* += line.len + 1;
    }
    try l.border(end - 1, cols, pad, .{ marks.bottom_left, "┴", marks.bottom_right });
    return true;
}

test {
    _ = @import("markdown_test.zig");
}

test "a table that cannot keep every word whole keeps as many as it can, never fewer than a proportional split" {
    const T = std.testing;
    for ([_][2]u16{ .{ 8, 7 }, .{ 12, 4 } }, [_]u16{ 8, 2 }, [_][2]u16{ .{ 6, 7 }, .{ 9, 4 } }) |natural, first, want| {
        var cols = [_]Column{ .{ .natural = natural[0], .word = @max(first, natural[0]) }, .{ .natural = natural[1], .word = if (natural[1] == 4) 2 else natural[1] } };
        fit(&cols, 13);
        try T.expectEqualSlices(u16, &want, &.{ cols[0].width, cols[1].width });
    }
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..2000) |_| {
        var storage: [6]Column = undefined;
        var words: [6]u16 = undefined;
        const cols = storage[0..random.intRangeAtMost(usize, 1, 6)];
        var total: usize = 0;
        for (cols, words[0..cols.len]) |*c, *word| {
            c.* = .{ .natural = random.intRangeAtMost(u16, 2, 40) };
            c.word = random.intRangeAtMost(u16, 2, c.natural);
            word.* = c.word;
            total += c.natural;
        }
        const room = random.intRangeAtMost(usize, cols.len * 2, 120);
        fit(cols, room);
        // The previous widths: spare cells in proportion to demand.
        var budget = @min(total, room) - cols.len * 2;
        var demand = total - cols.len * 2;
        var before: usize = 0;
        var after: usize = 0;
        var used: usize = 0;
        for (cols, words[0..cols.len]) |c, word| {
            const extra = c.natural - 2;
            const share = budget * extra / @max(1, demand);
            demand -= extra;
            budget -= share;
            before += @intFromBool(share + 2 >= word);
            after += @intFromBool(c.width >= word);
            used += c.width;
        }
        try T.expect(after >= before);
        try T.expectEqual(@min(total, room), used);
    }
}
