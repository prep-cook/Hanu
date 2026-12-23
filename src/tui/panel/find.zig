//! Literal search over the same decoded text that the overlay paints.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("../render_text.zig");
const Archive = @import("pager.zig");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const Selection = @import("../selection.zig");
const cells = @import("../cells.zig");
const A = std.mem.Allocator;
const Find = @This();
const mem = std.mem;

const Line = @import("../line_input.zig").LineInput(256);
pub const Query = struct {
    line: Line = .{},
    exact: bool = false,

    pub fn find(q: *const Query, bytes: []const u8, reverse: bool) ?usize {
        if (q.line.len == 0 or bytes.len < q.line.len) return null;
        if (q.exact) return if (reverse) mem.findLast(u8, bytes, q.line.text()) else mem.find(u8, bytes, q.line.text());
        if (!reverse) return std.ascii.findIgnoreCase(bytes, q.line.text());
        var end = bytes.len;
        while (end >= q.line.len) : (end -= 1) {
            if (std.ascii.eqlIgnoreCase(bytes[end - q.line.len .. end], q.line.text())) return end - q.line.len;
        }
        return null;
    }
};

const Scan = struct {
    reverse: bool,
    wrapped: bool = false,
    pos: u64 = 0,
    decoder: Doc.Decoder = .{},
    carry: Line = .{},
    best: ?Archive.Anchor = null,
    prior: Archive.Checkpoint = .{},
    recent: Archive.Checkpoint = .{},

    fn overlap(s: *Scan, bytes: []const u8, len: usize) void {
        const tail = bytes[bytes.len -| (len - 1)..];
        s.carry.set(tail);
    }

    fn begin(reverse: bool, wrapped: bool, arc: *const Archive, body: *const Doc, len: usize) Scan {
        var s: Scan = .{ .reverse = reverse, .wrapped = wrapped };
        if (reverse == wrapped) {
            s.prior = arc.start;
            s.recent = .{ .pos = arc.end, .decoder = body.decoder };
            s.pos = arc.end;
            s.decoder = body.decoder;
            s.overlap(body.text.items, len);
        }
        return s;
    }
};

pub const Prompt = struct {
    query: Query = .{},
    input: ?Query = null,
    /// Return true only for an accepted, nonempty query.
    pub fn edit(f: *Prompt, k: v.Key, pasted: bool) bool {
        const q = &f.input.?;
        if (!pasted) switch (k.codepoint) {
            v.Key.escape => {
                f.input = null;
                return false;
            },
            v.Key.enter => {
                f.query = q.*;
                f.input = null;
                return f.query.line.len != 0;
            },
            else => {},
        };
        if (!pasted and k.codepoint == v.Key.backspace) {
            q.line.erase();
        } else if (k.mods.ctrl or k.mods.alt or k.mods.super or !q.line.typeKey(k, true)) return false;
        q.exact = for (q.line.text()) |b| {
            if (std.ascii.isUpper(b)) break true;
        } else false;
        return false;
    }
};

pub const Status = enum {
    idle,
    found,
    wrapped,
    missing,
    limited,

    pub fn text(s: Status, words: *const i18n.Strings.Viewer) ?[]const u8 {
        return switch (s) {
            .idle => null,
            .found => words.match,
            .wrapped => words.wrapped,
            .missing => words.missing,
            .limited => words.limit,
        };
    }
};

/// Find across a transcript's cells. The next search starts at the hit, or at
/// the top of the viewport once the reader has moved.
pub const Cells = struct {
    prompt: Prompt = .{ .input = .{} },
    /// The cell and the place in it where the current match starts.
    hit: ?struct { serial: usize, at: cells.Place } = null,
    status: Status = .idle,

    pub fn moved(f: *Cells) void {
        f.hit = null;
        f.status = .idle;
    }
};

/// A match as the range a drag over it would select, and the text that starts it.
pub const Match = struct { span: Selection.Range, text: []const u8 };

/// The matches in rows [first, stop). Soft wraps join as in a copy. Table
/// columns never do. Matches can overlap, so none depends on where rows start.
pub fn matches(a: A, q: *const Query, src: anytype, first: usize, stop: usize) ![]const Match {
    var text: std.ArrayList(u8) = .empty;
    var glyphs: std.ArrayList(struct { start: usize, text: []const u8, row: usize, first: u16, last: u16 }) = .empty;
    for (first..stop) |i| {
        const row = src.selectionRow(i) orelse {
            try text.append(a, '\n');
            continue;
        };
        try text.appendSlice(a, if (row.table()) "\n" else row.join orelse "\n");
        for (row.skipped) |gap| try text.appendSlice(a, gap.text);
        var it = row.glyphs();
        var next: ?u16 = null;
        while (it.next()) |g| : (next = g.last + 1) {
            if (next != null and g.first != next.?) try text.append(a, '\n');
            const start = text.items.len;
            try text.appendSlice(a, g.text);
            try glyphs.append(a, .{ .start = start, .text = g.text, .row = i, .first = g.first, .last = g.last });
        }
    }
    var out: std.ArrayList(Match) = .empty;
    var rest = glyphs.items;
    var pos: usize = 0;
    while (q.find(text.items[pos..], false)) |at| {
        const start = pos + at;
        const end = start + q.line.len;
        pos = start + 1;
        while (rest.len != 0 and rest[0].start + rest[0].text.len <= start) rest = rest[1..];
        // Whitespace a soft wrap dropped has no cell to mark.
        if (rest.len == 0 or rest[0].start >= end) continue;
        var last: usize = 0;
        while (last + 1 < rest.len and rest[last + 1].start < end) last += 1;
        try out.append(a, .{ .text = rest[0].text, .span = .{ .anchor = .{ .row = rest[0].row, .col = rest[0].first }, .focus = .{ .row = rest[last].row, .col = rest[last].last } } });
    }
    return out.items;
}

prompt: Prompt = .{},
hit: ?usize = null,
scan: ?Scan = null,
status: Status = .idle,

pub fn moved(f: *Find) void {
    f.hit = null;
    f.scan = null;
    f.status = .idle;
}

/// Keep the first match at or after the remapped byte, without wrapping.
pub fn remap(f: *Find, text: []const u8, start: usize) void {
    if (f.prompt.query.find(text[start..], false)) |i| {
        f.hit = start + i;
    } else f.moved();
}

// The decoder must run forward even for N. Keep only the last candidate of
// the preceding range, plus up to one query's worth of decoded overlap.
fn outside(f: *Find, a: A, arc: *const Archive, body: *const Doc, reverse: bool) !?Archive.Anchor {
    var buf: [Archive.chunk]u8 = undefined;
    var block: Doc = .{};
    defer block.deinit(a);
    var budget: usize = 16 * 1024 * 1024;
    if (f.scan == null) f.scan = Scan.begin(reverse, false, arc, body, f.prompt.query.line.len);
    const s = &f.scan.?;
    while (true) {
        const prefix = reverse != s.wrapped;
        const stop = if (prefix) arc.start.pos else arc.size;
        while (s.pos < stop) {
            if (budget == 0) {
                f.status = .limited;
                return null;
            }
            const part = buf[0..@min(stop - s.pos, budget, buf.len)];
            if (try arc.file.readPositionalAll(arc.io, part, s.pos) != part.len) return error.EndOfStream;
            budget -= part.len;
            if (s.pos - s.recent.pos >= Archive.limit) {
                s.prior = s.recent;
                s.recent = .{ .pos = s.pos, .decoder = s.decoder };
            }
            block.reset();
            block.decoder = s.decoder;
            try block.text.appendSlice(a, s.carry.text());
            try block.append(a, part);
            if (s.pos + part.len == stop) {
                if (prefix) {
                    try block.text.appendSlice(a, body.text.items[0..@min(f.prompt.query.line.len - 1, body.text.items.len)]);
                } else try block.finish(a);
            }
            if (f.prompt.query.find(block.text.items, reverse)) |at| {
                s.best = .{
                    .raw = s.pos,
                    .seed = s.prior,
                    .delta = @as(i64, @intCast(at)) - @as(i64, @intCast(s.carry.len)),
                };
                if (!reverse) break;
            }
            s.overlap(block.text.items, f.prompt.query.line.len);
            s.decoder = block.decoder;
            s.pos += part.len;
        }
        if (s.best) |p| {
            f.status = if (s.wrapped) .wrapped else .found;
            f.scan = null;
            return p;
        }
        if (s.wrapped) break;
        s.* = Scan.begin(reverse, true, arc, body, f.prompt.query.line.len);
    }
    f.scan = null;
    return null;
}

pub fn seek(f: *Find, a: A, body: *Doc, archive: ?*Archive, info: *Doc, start: usize, reverse: bool) !void {
    const q = &f.prompt.query;
    if (q.line.len == 0) return;
    if (f.scan) |s| if (s.reverse != reverse) {
        f.scan = null;
    };
    const bytes = body.text.items;
    const pivot = if (f.hit) |i| i + @as(usize, @intFromBool(!reverse)) else start;
    const before = bytes[0..@min(bytes.len, pivot + q.line.len - 1)];
    const after = bytes[@min(bytes.len, pivot)..];
    if (f.scan == null) {
        if (q.find(if (reverse) before else after, reverse)) |at| {
            f.hit = if (reverse) at else pivot + at;
            f.status = .found;
            return;
        }
    }
    if (archive) |arc| {
        if (try f.outside(a, arc, body, reverse)) |p| {
            f.hit = try arc.window(a, body, info, p);
            return;
        }
        if (f.scan != null) return;
    }
    if (q.find(if (reverse) after else before, reverse)) |at| {
        f.hit = if (reverse) pivot + at else at;
        f.status = .wrapped;
    } else {
        f.status = .missing;
    }
}

pub fn highlight(f: *const Find, win: v.Window, pal: *const theme.Palette, y: u16, doc: *const Doc, index: usize) void {
    const q = &f.prompt.query;
    const row = doc.rows.items[index];
    const text = doc.text.items;
    if (q.line.len == 0 or row.start == row.end) return;
    const end = @min(text.len, row.end + q.line.len - 1);
    var start = row.start -| (q.line.len - 1);
    start += q.find(text[start..end], false) orelse return;
    const visible = Selection.Row.fromDoc(doc, index) orelse return;
    var it = visible.glyphs();
    while (it.next()) |g| {
        const at = cells.offset(text, g.text) orelse continue;
        while (at >= start + q.line.len) {
            start += 1;
            start += q.find(text[start..end], false) orelse return;
        }
        var cell = win.readCell(g.first, y) orelse break;
        if (at < start + q.line.len and at + g.text.len > start) {
            cell.style = .{
                .fg = pal.tool_bg,
                .bg = if (f.hit == start) pal.warning else pal.focus,
                .bold = true,
            };
            win.writeCell(g.first, y, cell);
        }
    }
}
