//! Literal search over the same decoded text that the overlay paints.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("render_text.zig");
const Archive = @import("pager.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const A = std.mem.Allocator;
const Find = @This();
const mem = std.mem;

pub const Query = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    exact: bool = false,

    pub fn text(q: *const Query) []const u8 {
        return q.buf[0..q.len];
    }

    fn smartCase(q: *Query) void {
        q.exact = for (q.text()) |b| {
            if (std.ascii.isUpper(b)) break true;
        } else false;
    }

    fn push(q: *Query, bytes: []const u8) void {
        const utf = std.unicode.Utf8View.init(bytes) catch return;
        var it = utf.iterator();
        while (it.nextCodepointSlice()) |s| {
            const cp = std.unicode.utf8Decode(s) catch unreachable;
            if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) continue;
            if (q.len + s.len > q.buf.len) break;
            @memcpy(q.buf[q.len..][0..s.len], s);
            q.len += s.len;
        }
    }

    pub fn find(q: *const Query, bytes: []const u8, reverse: bool) ?usize {
        if (q.len == 0 or bytes.len < q.len) return null;
        if (q.exact) return if (reverse) mem.findLast(u8, bytes, q.text()) else mem.find(u8, bytes, q.text());
        if (!reverse) return std.ascii.findIgnoreCase(bytes, q.text());
        var end = bytes.len;
        while (end >= q.len) : (end -= 1) {
            if (std.ascii.eqlIgnoreCase(bytes[end - q.len .. end], q.text())) return end - q.len;
        }
        return null;
    }
};

const Scan = struct {
    reverse: bool,
    wrapped: bool = false,
    pos: u64 = 0,
    decoder: Doc.Decoder = .{},
    carry: Query = .{},
    best: ?Archive.Anchor = null,
    prior: Archive.Checkpoint = .{},
    recent: Archive.Checkpoint = .{},

    fn overlap(s: *Scan, bytes: []const u8, len: usize) void {
        const tail = bytes[bytes.len -| (len - 1)..];
        @memcpy(s.carry.buf[0..tail.len], tail);
        s.carry.len = tail.len;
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

query: Query = .{},
input: ?Query = null,
hit: ?usize = null,
scan: ?Scan = null,
status: enum { idle, found, wrapped, missing, limited } = .idle,

pub fn moved(f: *Find) void {
    f.hit = null;
    f.scan = null;
    f.status = .idle;
}

/// Keep the hit on the same match after `old` is laid out again as `new`:
/// the match with as many matches before it. Without one the search is idle.
pub fn remap(f: *Find, old: []const u8, new: []const u8) void {
    const at = f.hit orelse return;
    const q = &f.query;
    var before: usize = 0;
    var pos: usize = 0;
    while (pos < at) : (before += 1) pos += 1 + (q.find(old[pos..@min(old.len, at + q.len - 1)], false) orelse break);
    pos = 0;
    while (q.find(new[pos..], false)) |i| : (before -= 1) {
        if (before == 0) {
            f.hit = pos + i;
            return;
        }
        pos += i + 1;
    }
    f.moved();
}

/// Return true only for an accepted, nonempty query.
pub fn edit(f: *Find, k: v.Key, pasted: bool) bool {
    const q = &f.input.?;
    if (!pasted) switch (k.codepoint) {
        v.Key.escape => {
            f.input = null;
            return false;
        },
        v.Key.enter => {
            f.query = q.*;
            f.input = null;
            f.moved();
            return f.query.len != 0;
        },
        v.Key.backspace => {
            var it = v.unicode.graphemeIterator(q.text());
            while (it.next()) |g| q.len = g.start;
            q.smartCase();
            return false;
        },
        else => {},
    };
    if (k.mods.ctrl or k.mods.alt or k.mods.super) return false;
    if (k.text) |text| {
        q.push(text);
    } else if (k.codepoint >= 32 and (k.codepoint < 57344 or k.codepoint > 63743)) {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(k.codepoint, &buf) catch return false;
        q.push(buf[0..n]);
    }
    q.smartCase();
    return false;
}

// The decoder must run forward even for N. Keep only the last candidate of
// the preceding range, plus up to one query's worth of decoded overlap.
fn outside(f: *Find, a: A, arc: *const Archive, body: *const Doc, reverse: bool) !?Archive.Anchor {
    var buf: [Archive.chunk]u8 = undefined;
    var block: Doc = .{};
    defer block.deinit(a);
    var budget: usize = 16 * 1024 * 1024;
    if (f.scan == null) f.scan = Scan.begin(reverse, false, arc, body, f.query.len);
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
                    try block.text.appendSlice(a, body.text.items[0..@min(f.query.len - 1, body.text.items.len)]);
                } else try block.finish(a);
            }
            if (f.query.find(block.text.items, reverse)) |at| {
                s.best = .{
                    .raw = s.pos,
                    .seed = s.prior,
                    .delta = @as(i64, @intCast(at)) - @as(i64, @intCast(s.carry.len)),
                };
                if (!reverse) break;
            }
            s.overlap(block.text.items, f.query.len);
            s.decoder = block.decoder;
            s.pos += part.len;
        }
        if (s.best) |p| {
            f.status = if (s.wrapped) .wrapped else .found;
            f.scan = null;
            return p;
        }
        if (s.wrapped) break;
        s.* = Scan.begin(reverse, true, arc, body, f.query.len);
    }
    f.scan = null;
    return null;
}

pub fn seek(f: *Find, a: A, body: *Doc, archive: ?*Archive, info: *Doc, start: usize, reverse: bool) !void {
    const q = &f.query;
    if (q.len == 0) return;
    if (f.scan) |s| if (s.reverse != reverse) {
        f.scan = null;
    };
    const bytes = body.text.items;
    const pivot = if (f.hit) |i| i + @as(usize, @intFromBool(!reverse)) else start;
    const before = bytes[0..@min(bytes.len, pivot + q.len - 1)];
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

pub fn hint(f: *const Find, a: A, words: *const i18n.Viewer) !?[]const u8 {
    if (f.input) |*q| return try a.print(" /{s}  · {s} · {s}", .{ q.text(), words.enter_find, words.cancel });
    const state = switch (f.status) {
        .idle => return null,
        .found => words.match,
        .wrapped => words.wrapped,
        .missing => words.missing,
        // Only an archive scan stops here, and only the pager reads archives.
        .limited => return " 16 MiB limit · n/N continue · q close",
    };
    return try a.print(" {s} · /{s} · {s} · {s}", .{ state, f.query.text(), words.next, words.quit });
}

pub fn highlight(f: *const Find, win: v.Window, pal: *const theme.Palette, y: u16, text: []const u8, row: Doc.Row) void {
    const q = &f.query;
    if (q.len == 0 or row.start == row.end) return;
    const end = @min(text.len, row.end + q.len - 1);
    var start = row.start -| (q.len - 1);
    start += q.find(text[start..end], false) orelse return;
    var x: u16 = 0;
    var it = v.unicode.graphemeIterator(text[row.start..row.end]);
    while (it.next()) |g| {
        const at = row.start + g.start;
        while (at >= start + q.len) {
            start += 1;
            start += q.find(text[start..end], false) orelse return;
        }
        var cell = win.readCell(x, y) orelse break;
        if (at < start + q.len and at + g.len > start) {
            cell.style = .{
                .fg = pal.tool_bg,
                .bg = if (f.hit == start) pal.warning else pal.focus,
                .bold = true,
            };
            win.writeCell(x, y, cell);
        }
        x +|= v.gwidth.gwidth(g.bytes(text[row.start..row.end]), .unicode);
    }
}
