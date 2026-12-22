//! Virtual rows, inclusive cell ranges and pointer capture. Borrow display runs
//! only while answering an event; no screen snapshot, clock or terminal I/O.

const std = @import("std");
const v = @import("vaxis");
const proto = @import("term_proto");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Doc = @import("render_text.zig");
const Part = @import("markdown.zig").Part;
const Mouse = @import("decoder.zig").Mouse;
const Selection = @This();

const max_col = std.math.maxInt(u16);
const click_ms = 400; // between the presses of a double click

pub const Point = struct { row: usize, col: u16 };

pub const Range = struct {
    anchor: Point,
    focus: Point,

    pub fn ordered(r: Range) Range {
        const a = r.anchor;
        const b = r.focus;
        if (a.row < b.row or (a.row == b.row and a.col <= b.col)) return r;
        return .{ .anchor = b, .focus = a };
    }

    pub fn includes(r: Range, i: usize, g: Glyph) bool {
        return (i > r.anchor.row or (i == r.anchor.row and g.last >= r.anchor.col)) and
            (i < r.focus.row or (i == r.focus.row and g.first <= r.focus.col));
    }

    fn append(a: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
        if (bytes.len > proto.max_clipboard - out.items.len) return error.ClipboardTooLarge;
        try out.appendSlice(a, bytes);
    }

    // A table is painted row-major but copied column-major within each record.
    // Walk the actual cell rails (including empty slots), never inferred gaps.
    fn record(r: Range, a: std.mem.Allocator, out: *std.ArrayList(u8), src: anytype, start: usize, row: Row, prior: *bool) !usize {
        var end = start + 1;
        while (end <= r.focus.row) : (end += 1) {
            const next = src.selectionRow(end) orelse break;
            if (!next.table() or next.join == null) break;
        }
        var left: u16 = 0;
        var sep: []const u8 = if (prior.*) "\n" else "";
        for (row.parts[1..]) |edge| {
            if (edge.kind != .cell) continue;
            defer left = edge.x;
            var selected = false;
            var gaps: []const Part = &.{};
            for (start..end) |i| {
                const cell = src.selectionRow(i).?.cell(left, edge.x);
                // Include an empty slot if its interior is in the range. Never
                // turn a drag over just a rail or alignment padding into text.
                const whole = (i > r.anchor.row or r.anchor.col <= left + 1) and
                    (i < r.focus.row or r.focus.col >= edge.x - 1);
                var it = cell.glyphs();
                var hit = false;
                while (it.next()) |g| {
                    if (!r.includes(i, g)) continue;
                    if (!selected) try append(a, out, sep);
                    if (!hit) for (gaps) |gap| try append(a, out, gap.text);
                    try append(a, out, g.text);
                    selected = true;
                    hit = true;
                }
                if (whole and !selected) {
                    try append(a, out, sep);
                    selected = true;
                }
                gaps = if (hit) cell.gaps() else &.{};
            }
            if (selected) {
                prior.* = true;
                sep = "\t";
            }
        }
        return end;
    }

    pub fn extract(r: Range, a: std.mem.Allocator, src: anytype) !std.ArrayList(u8) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        const span = r.ordered();
        var prior = false;
        var i = span.anchor.row;
        while (i <= span.focus.row) {
            const row = src.selectionRow(i) orelse {
                i += 1;
                continue;
            };
            if (row.table()) {
                i = try span.record(a, &out, src, i, row, &prior);
                continue;
            }
            var it = row.glyphs();
            var hit = false;
            while (it.next()) |g| {
                if (!span.includes(i, g)) continue;
                if (!hit and prior) {
                    try append(a, &out, row.join orelse "\n");
                    for (row.skipped) |gap| try append(a, &out, gap.text);
                }
                try append(a, &out, g.text);
                hit = true;
            }
            if (row.empty() and prior) try append(a, &out, "\n");
            prior = prior or hit or row.empty();
            i += 1;
        }
        return out;
    }
};

/// One already laid-out row. null join means a hard break, "" a split
/// inside a word, otherwise the actual whitespace omitted at a soft break.
pub const Row = struct {
    x: u16 = 0,
    limit: u16 = max_col,
    text: []const u8 = "",
    parts: []const Part = &.{},
    join: ?[]const u8 = null,
    skipped: []const Part = &.{},

    pub fn table(row: Row) bool {
        return row.parts.len != 0 and row.parts[0].kind == .cell;
    }

    fn cell(row: Row, left: u16, right: u16) Row {
        var first: usize = 0;
        for (row.parts, 0..) |p, i| {
            if (p.kind != .cell) continue;
            if (p.x == left) first = i + 1;
            if (p.x == right) return .{ .x = row.x, .limit = row.limit, .parts = row.parts[first..i] };
        }
        unreachable;
    }

    fn gaps(row: Row) []const Part {
        var i = row.parts.len;
        while (i > 0 and row.parts[i - 1].kind == .gap) i -= 1;
        return row.parts[i..];
    }

    pub fn fromDoc(d: *const Doc, index: usize) ?Row {
        // A stream may have replaced/reallocated text since the last paint.
        if (index >= d.rows.items.len or d.laid != d.text.items.len) return null;
        const row = d.rows.items[index];
        var result: Row = .{ .limit = d.width };
        if (d.mode == .markdown) result.parts = d.parts.items[row.first..][0..row.count];
        if (index > 0) {
            const prev = d.rows.items[index - 1];
            if (result.table()) {
                if (prev.start == row.start and prev.end == row.end) result.join = "";
            } else if (prev.end <= row.start and row.start > 0 and d.text.items[row.start - 1] != '\n') {
                result.join = d.text.items[prev.end..row.start];
                if (d.mode == .markdown) {
                    const before: Row = .{ .parts = d.parts.items[prev.first..][0..prev.count] };
                    result.skipped = before.gaps();
                }
            }
        }
        if (d.mode == .markdown) {
            if (result.table()) return result;
            // Rules, fences, table borders and media have no selectable text.
            for (result.parts) |p| {
                if (p.kind == .content) return result;
            }
            if (row.start != row.end or (result.parts.len > 0 and result.parts[0].repeat == 0)) return null;
            result.parts = &.{};
        } else {
            result.text = d.text.items[row.start..row.end];
            if (d.width == 1 and theme.width(result.text) > 1) result.text = kit.glyph.ellipsis;
        }
        return result;
    }

    fn empty(row: Row) bool {
        return row.text.len == 0 and row.parts.len == 0;
    }

    pub fn glyphs(row: Row) Glyphs {
        return .{ .x = row.x, .origin = row.x, .limit = row.limit, .parts = row.parts, .it = v.unicode.graphemeIterator(row.text) };
    }
};

const Glyph = struct { text: []const u8, first: u16, last: u16 };

const Glyphs = struct {
    x: u16,
    origin: u16, // where the row starts on screen; Markdown parts are row-relative
    limit: u16,
    parts: []const Part,
    it: v.unicode.GraphemeIterator,

    pub fn next(g: *Glyphs) ?Glyph {
        while (true) {
            while (g.it.next()) |cluster| {
                const text = cluster.bytes(g.it.str);
                const n = v.gwidth.gwidth(text, .unicode);
                if (n == 0) continue;
                const x = g.x;
                if (n > g.limit -| x) return null;
                g.x += n;
                return .{ .text = text, .first = x, .last = g.x - 1 };
            }
            if (g.parts.len == 0) return null;
            const part = g.parts[0];
            g.parts = g.parts[1..];
            if (part.kind != .content) continue;
            g.x = g.origin +| part.x;
            g.it = v.unicode.graphemeIterator(part.text);
        }
    }
};

const Class = enum { word, cjk, space, single };

fn classify(g: Glyph) Class {
    if (@import("text_units.zig").isSpace(g.text)) return .space;
    const n = std.unicode.utf8ByteSequenceLength(g.text[0]) catch unreachable;
    const cp = std.unicode.utf8Decode(g.text[0..n]) catch unreachable;
    return switch (cp) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '-', '/', '\\', '~', ':', '@' => .word,
        0x3040...0x30ff, 0x3400...0x9fff, 0xac00...0xd7af, 0x20000...0x323af => .cjk,
        else => if (cp >= 0xc0 and cp < 0x2000) .word else .single,
    };
}

fn expand(src: anytype, p: Point, line: bool) ?Range {
    _ = src.selectionRow(p.row) orelse return null;
    var first = p.row;
    while (first > 0) : (first -= 1) {
        const row = src.selectionRow(first) orelse break;
        const gap = row.join orelse break;
        if ((!line and (gap.len != 0 or row.skipped.len != 0 or row.table())) or src.selectionRow(first - 1) == null) break;
    }
    var last = p.row;
    while (src.selectionRow(last + 1)) |row| {
        const gap = row.join orelse break;
        if (!line and (gap.len != 0 or row.skipped.len != 0 or row.table())) break;
        last += 1;
    }
    if (line) return .{ .anchor = .{ .row = first, .col = 0 }, .focus = .{ .row = last, .col = max_col } };
    var kind: Class = .single;
    var token: Range = .{ .anchor = p, .focus = p };
    var found = false;
    for (first..last + 1) |i| {
        const row = src.selectionRow(i) orelse break;
        var it = row.glyphs();
        while (it.next()) |g| {
            const next = classify(g);
            if (next == .single or next != kind or (i == token.focus.row and g.first > token.focus.col +| 1)) {
                if (found) return token;
                token.anchor = .{ .row = i, .col = g.first };
            }
            kind = next;
            token.focus = .{ .row = i, .col = g.last };
            if (i == p.row and g.first <= p.col and p.col <= g.last) found = true;
        }
    }
    return if (found) token else null;
}

pub const Viewport = struct {
    width: u16 = 0,
    y: u16 = 0,
    height: u16 = 0,
    total: usize = 0,
    top: usize = 0,
    reserved: bool = false,
    /// The text's first window column, a selection's column 0.
    x: u16 = 0,
    /// Columns kept clear right of the text, the scrollbar in the last of
    /// them. Without them the scrollbar takes the text's last column.
    inset: u16 = 0,

    pub fn overflow(p: Viewport) bool {
        return p.width >= 4 and p.height > 0 and (p.reserved or p.total > p.height);
    }

    /// The window column right after the text.
    pub fn cols(p: Viewport) u16 {
        if (p.inset != 0) return p.width -| p.inset;
        return p.width - @as(u16, @intFromBool(p.overflow()));
    }

    /// The scrollbar's window column, when it overflows.
    pub fn bar(p: Viewport) u16 {
        return if (p.inset != 0) p.width - 1 else p.cols();
    }

    pub fn thumb(p: Viewport) ?Thumb {
        if (!p.overflow()) return null;
        // A grid can collapse to shorter plain text after the column is reserved.
        if (p.total <= p.height) return .{ .y = p.y, .len = p.height };
        const len: u16 = @intCast(@max(1, @as(usize, p.height) * p.height / p.total));
        const bottom = p.total - p.height;
        // Automatic compaction below a reader may leave blank space at the
        // bottom. Clamp the thumb to its track, not the reader to the tail.
        const offset = (@min(p.top, bottom) * (p.height - len) + bottom / 2) / bottom;
        return .{ .y = p.y + @as(u16, @intCast(offset)), .len = len };
    }

    /// Recolor the painted cells of an ordered `span`, including OSC 8
    /// continuation cells. Without `fg` a cell keeps its style.
    pub fn mark(p: Viewport, w: v.Window, src: anytype, span: Range, fg: ?v.Color, bg: v.Color) void {
        const start = @max(p.top, span.anchor.row);
        const end = @min(p.top + p.height, span.focus.row + 1, p.total);
        if (start >= end) return;
        const text = theme.strip(w, p.x, p.cols() -| p.x);
        for (start..end) |i| {
            const row = src.selectionRow(i) orelse continue;
            const y: u16 = @intCast(p.y + i - p.top);
            var it = row.glyphs();
            while (it.next()) |g| {
                if (!span.includes(i, g) or g.first >= text.width) continue;
                for (g.first..@min(text.width, g.last + 1)) |x| {
                    var cell = text.readCell(@intCast(x), y).?;
                    if (fg) |color| cell.style = .{ .fg = color, .bold = true };
                    cell.style.bg = bg;
                    text.writeCell(@intCast(x), y, cell);
                }
            }
        }
    }

    fn target(p: Viewport, y: u16, grab: u16) usize {
        const travel = p.height - p.thumb().?.len;
        if (travel == 0) return p.top;
        const at = @min(travel, y -| p.y -| grab);
        return (@as(usize, at) * (p.total - p.height) + travel / 2) / travel;
    }

    fn point(p: Viewport, m: Mouse) Point {
        const row = p.top + @min(m.row -| p.y, p.height - 1);
        const last = p.cols() -| p.x -| 1;
        if (row >= p.total) return .{ .row = p.total - 1, .col = last };
        return .{ .row = row, .col = @min(m.col -| p.x, last) };
    }
};

const Thumb = struct { y: u16, len: u16 };

port: Viewport = .{},
range: ?Range = null,
press: ?Point = null,
grab: ?u16 = null,
click: ?struct { at: Point, ms: i64, count: u8 } = null,

pub fn touches(s: *const Selection, start: usize, stop: usize) bool {
    if (start >= stop) return false;
    if (s.range) |r| {
        const span = r.ordered();
        return span.focus.row >= start and span.anchor.row < stop;
    }
    return if (s.press) |p| p.row >= start and p.row < stop else false;
}

/// Whether a repaint must leave the rows under the pointer in place.
pub fn holds(s: *const Selection, ms: i64) bool {
    return s.range != null or s.press != null or (s.click != null and ms - s.click.?.ms <= click_ms);
}

pub fn clear(s: *Selection) void {
    s.* = .{ .port = s.port };
}

pub fn place(s: *Selection, port: Viewport) void {
    if (s.port.cols() != port.cols() or s.port.x != port.x or s.port.y != port.y or s.port.height != port.height or s.port.overflow() != port.overflow()) s.clear();
    s.port = port;
}

/// Composite onto the existing cells.
pub fn paint(s: *const Selection, pal: *const theme.Palette, w: v.Window, src: anytype) void {
    const p = s.port;
    if (p.thumb()) |bar_pos| {
        for (bar_pos.y..bar_pos.y + bar_pos.len) |y|
            _ = pal.write(w, @intCast(y), p.bar(), kit.glyph.scrollbar, .{ .fg = if (s.grab != null) pal.subtle else pal.muted });
    }
    p.mark(w, src, (s.range orelse return).ordered(), null, pal.selection_bg);
}

pub const Action = enum { none, paint, scroll, copy };

/// Only drag reports can autoscroll. Update the virtual top immediately so a
/// burst of SGR reports in a single read behaves just like separate frames.
pub fn mouse(s: *Selection, src: anytype, m: Mouse, ms: i64, selectable: bool) Action {
    if (m.button != .left) return .none;
    const p = &s.port;
    if (m.ctrl) {
        const active = s.range != null or s.grab != null;
        s.clear();
        return if (active) .paint else .none;
    }
    switch (m.kind) {
        .press => {
            const old = s.click;
            const clear_action: Action = if (s.range != null or s.grab != null) .paint else .none;
            s.clear();
            if (m.row < p.y or m.row - p.y >= p.height or m.col >= p.width) return clear_action;
            if (p.overflow() and m.col == p.bar()) {
                const bar = p.thumb().?;
                if (m.row >= bar.y and m.row - bar.y < bar.len) {
                    s.grab = m.row - bar.y;
                    return .paint;
                }
                s.grab = bar.len / 2;
                p.top = p.target(m.row, s.grab.?);
                return .scroll;
            }
            if (!selectable or m.row - p.y >= p.total - p.top) return clear_action;
            const at = p.point(m);
            s.press = at;
            const count = if (old) |c| if (c.count < 3 and std.meta.eql(at, c.at) and ms - c.ms <= click_ms) c.count + 1 else 1 else 1;
            s.click = .{ .at = at, .ms = ms, .count = count };
            if (count == 1) return clear_action;
            s.range = expand(src, at, count == 3);
            return .paint;
        },
        .drag => {
            if (s.grab) |grab| {
                p.top = p.target(m.row, grab);
                return .scroll;
            }
            const at = s.press orelse return .none;
            const prior = p.top;
            if (m.row <= p.y) p.top -|= 1 else if (m.row >= p.y + p.height - 1) p.top = @min(p.top + 1, p.total -| p.height);
            const focus = p.point(m);
            if (!std.meta.eql(at, focus) or s.click == null) {
                s.range = .{ .anchor = at, .focus = focus };
                s.click = null;
            }
            return if (prior != p.top) .scroll else .paint;
        },
        .release => {
            if (s.grab != null) {
                s.grab = null;
                return .paint;
            }
            if (s.press == null) return .none;
            s.press = null;
            return if (s.range != null) .copy else .none;
        },
        else => return .none,
    }
}

test "scrollbar geometry maps track, grab offset and both limits without selection" {
    const t = std.testing;
    const src = struct {
        pub fn selectionRow(_: usize) ?Row {
            return .{ .text = "no text grab" };
        }
    };
    var s: Selection = .{};
    for (0..5) |w| {
        s.place(.{ .width = @intCast(w), .y = 2, .height = 8, .total = 16 });
        try t.expectEqual(w >= 4, s.port.overflow());
        try t.expectEqual(@min(3, w), s.port.cols());
    }
    try t.expectEqual(2, s.port.thumb().?.y);
    try t.expectEqual(4, s.port.thumb().?.len);
    var m: Mouse = .{ .row = 4, .col = 3, .kind = .press, .button = .left };
    try t.expectEqual(.paint, s.mouse(src, m, 0, true));
    try t.expectEqual(2, s.grab.?);
    m.kind = .drag;
    m.row = 6;
    try t.expectEqual(.scroll, s.mouse(src, m, 1, true));
    try t.expectEqual(4, s.port.top);
    m.row = 40;
    _ = s.mouse(src, m, 2, true);
    try t.expectEqual(8, s.port.top);
    try t.expectEqual(6, s.port.thumb().?.y);
    m.kind = .release;
    try t.expectEqual(.paint, s.mouse(src, m, 3, true));
    try t.expect(s.grab == null and s.range == null);
    m.kind = .press;
    m.row = 2;
    m.ctrl = true;
    try t.expectEqual(.none, s.mouse(src, m, 4, true));
    try t.expectEqual(8, s.port.top);
    m.ctrl = false;
    try t.expectEqual(.scroll, s.mouse(src, m, 5, false));
    try t.expectEqual(0, s.port.top);
    s.place(.{ .width = 12, .height = 8, .total = 8 });
    try t.expect(s.port.thumb() == null and s.port.cols() == 12 and s.grab == null);
}

test "monotonic click window selects path and CJK across soft wraps; edge motion advances virtual focus" {
    const t = std.testing;
    const src = struct {
        pub fn selectionRow(i: usize) ?Row {
            return switch (i) {
                0 => .{ .text = "src/fi" },
                1 => .{ .text = "le_1.z", .join = "" },
                2 => .{ .text = "ig 界", .join = "" },
                3 => .{ .text = "面。", .join = "" },
                4 => .{ .text = "tail" },
                else => null,
            };
        }
    };
    var s: Selection = .{ .port = .{ .width = 7, .height = 3, .total = 5 } };
    var m: Mouse = .{ .row = 1, .col = 4, .kind = .press, .button = .left };
    for ([_]i64{ 0, 401, 801, 812 }, [_]?[]const u8{ null, null, "src/file_1.zig", "src/file_1.zig 界面。" }) |ms, expected| {
        m.kind = .press;
        _ = s.mouse(src, m, ms, true);
        m.kind = .release;
        const action = s.mouse(src, m, ms + 1, true);
        if (expected) |text| {
            try t.expectEqual(.copy, action);
            var result = try s.range.?.extract(t.allocator, src);
            defer result.deinit(t.allocator);
            try t.expectEqualStrings(text, result.items);
        } else try t.expectEqual(.none, action);
    }
    const cjk = expand(src, .{ .row = 2, .col = 4 }, false).?;
    var result = try cjk.extract(t.allocator, src);
    defer result.deinit(t.allocator);
    try t.expectEqualStrings("界面", result.items);
    m.kind = .press;
    _ = s.mouse(src, m, 900, true);
    m.kind = .drag;
    m.row = 2;
    for (1..3) |top| {
        try t.expectEqual(.scroll, s.mouse(src, m, 901, true));
        try t.expectEqual(top, s.port.top);
        try t.expectEqual(top + 2, s.range.?.focus.row);
    }
    m.row = 0;
    _ = s.mouse(src, m, 902, true);
    try t.expectEqual(1, s.port.top);
    try t.expectEqual(1, s.range.?.focus.row);
}
