//! The inline frontend's place on the primary screen. The region runs from
//! `origin` to the bottom row: committed rows still on screen (`tail`), live
//! cells, free space and the bottom chrome. The vaxis grids match the region,
//! so `screen_last` describes the rows really on screen.
//!
//! Rows leave the screen only by scrolling, and only after they were painted.
//! Hanu never moves up past the region's top and never erases above it. A
//! width change or a shorter screen is the exception: `reprint` clears the
//! screen and the scrollback, and the caller prints every cell again.

const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Symbols = @import("symbols.zig");
const R = @This();

/// A committed row, with its graphemes and links copied out of the frame.
pub const Row = struct {
    cells: []v.Cell,
    bytes: []u8,

    pub fn deinit(row: Row, a: A) void {
        a.free(row.cells);
        a.free(row.bytes);
    }
};

a: A,
origin: u16 = 0,
rows: u16 = 0,
cols: u16 = 0,
/// What every row is printed with. `tail` keeps the original text.
symbols: Symbols.Set = .unicode,
tail: std.ArrayList(Row) = .empty,

pub fn deinit(r: *R) void {
    for (r.tail.items) |row| row.deinit(r.a);
    r.tail.deinit(r.a);
}

pub fn height(r: *const R) u16 {
    return r.rows - r.origin;
}

fn size(rows: u16, cols: u16) v.Winsize {
    return .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 };
}

/// Copy row `y` of `win` into an owned row. Images never commit: the
/// primary screen holds only text and half-block rasters.
pub fn capture(a: A, win: v.Window, y: u16) !Row {
    var n: usize = 0;
    for (0..win.width) |x| {
        const c = win.readCell(@intCast(x), y).?;
        n += c.char.grapheme.len + c.link.uri.len + c.link.params.len;
    }
    const bytes = try a.alloc(u8, n);
    errdefer a.free(bytes);
    const cells = try a.alloc(v.Cell, win.width);
    var at: usize = 0;
    for (cells, 0..) |*cell, x| {
        cell.* = win.readCell(@intCast(x), y).?;
        inline for (.{ &cell.char.grapheme, &cell.link.uri, &cell.link.params }) |field| {
            @memcpy(bytes[at..][0..field.len], field.*);
            field.* = bytes[at..][0..field.len];
            at += field.len;
        }
        cell.image = null;
    }
    return .{ .cells = cells, .bytes = bytes };
}

/// Paint the first `n` tail rows from the window's top.
pub fn paintTail(r: *const R, win: v.Window, n: usize) void {
    for (r.tail.items[0..@min(n, r.tail.items.len, win.height)], 0..) |row, y| {
        for (row.cells[0..@min(row.cells.len, win.width)], 0..) |cell, x| win.writeCell(@intCast(x), @intCast(y), cell);
    }
}

/// Start at the row the terminal reported for the cursor. Without a reply,
/// erase below the cursor and continue from the bottom row. A start after
/// Ctrl+Z forgets the old region's rows; they stay where the shell left them.
pub fn start(r: *R, vx: *v.Vaxis, w: *Io.Writer, rows: u16, cols: u16, caret: ?u16) !void {
    r.drop(r.tail.items.len);
    r.rows = @max(1, rows);
    r.cols = @max(1, cols);
    try r.place(w, caret);
    vx.state.cursor = .{ .row = 0, .col = 0 };
    try r.regrid(vx, w);
}

fn place(r: *R, w: *Io.Writer, caret: ?u16) !void {
    if (caret) |row| {
        try w.writeByte('\r');
        r.origin = @min(row, r.rows - 1);
    } else {
        try w.writeAll("\r\x1b[J\x1b[999B");
        r.origin = r.rows - 1;
    }
}

/// What a new terminal size needs. Only a taller screen keeps the region:
/// after a width change the terminal has reflowed the rows Hanu printed, and
/// a shorter screen pushed rows into scrollback that cannot come back.
pub const Change = enum { none, taller, reprint };

pub fn change(r: *const R, rows: u16, cols: u16) Change {
    if (rows == r.rows and cols == r.cols) return .none;
    return if (cols == r.cols and rows > r.rows) .taller else .reprint;
}

/// A taller screen. The caret is still on row `vx.state.cursor.row` of the
/// region, wherever the terminal moved the rows, so the region now starts
/// that many rows above the caret and reaches the new bottom row. False
/// without a usable caret.
pub fn taller(r: *R, vx: *v.Vaxis, w: *Io.Writer, rows: u16, caret: ?u16) !bool {
    const row = caret orelse return false;
    if (row < vx.state.cursor.row or row >= rows) return false;
    r.rows = rows;
    r.origin = row - vx.state.cursor.row;
    try r.regrid(vx, w);
    return true;
}

/// Erase the screen and the scrollback, home the cursor and start an empty
/// region that fills the new screen. The caller commits every cell again
/// and paints the live area in the same write. ED 2 comes first: tmux keeps
/// a cleared screen in its history, which ED 3 then drops.
pub fn reprint(r: *R, vx: *v.Vaxis, w: *Io.Writer, rows: u16, cols: u16) !void {
    r.rows = @max(1, rows);
    r.cols = @max(1, cols);
    r.origin = 0;
    r.drop(r.tail.items.len);
    try w.writeAll(v.ctlseqs.hide_cursor ++ v.ctlseqs.sgr_reset ++ "\x1b[2J\x1b[3J" ++ v.ctlseqs.home);
    vx.state.cursor = .{ .row = 0, .col = 0 };
    var sink = Io.Writer.Discarding.init(&.{});
    try vx.resize(r.a, &sink.writer, size(r.height(), r.cols));
    vx.queueRefresh();
}

/// Size the vaxis grids to the region and move to its top row. vaxis's own
/// resize also erases below the cursor; at the screen's home row tmux keeps
/// the whole erased screen in its history, so repaint every cell instead.
pub fn regrid(r: *const R, vx: *v.Vaxis, w: *Io.Writer) !void {
    try w.writeAll(v.ctlseqs.sgr_reset ++ "\r");
    for (0..vx.state.cursor.row) |_| try w.writeAll(v.ctlseqs.ri);
    var sink = Io.Writer.Discarding.init(&.{});
    try vx.resize(r.a, &sink.writer, size(r.height(), r.cols));
    vx.queueRefresh();
}

fn drop(r: *R, n: usize) void {
    const k = @min(n, r.tail.items.len);
    for (r.tail.items[0..k]) |row| row.deinit(r.a);
    r.tail.replaceRangeAssumeCapacity(0, k, &.{});
}

/// Scroll `k` rows off the top of the screen: move to the bottom row, which
/// stays inside the screen, then let each newline scroll. Shell rows above
/// the region go first; tail rows that leave are dropped.
fn scroll(r: *R, vx: *v.Vaxis, w: *Io.Writer, k: u16) !void {
    if (k == 0) return;
    const h = r.height();
    try w.writeAll(v.ctlseqs.sgr_reset ++ "\r");
    for (@min(vx.state.cursor.row, h - 1) + 1..h) |_| try w.writeByte('\n');
    for (0..k) |_| try w.writeByte('\n');
    r.drop(k -| r.origin);
    r.origin -|= k;
    vx.state.cursor = .{ .row = h - 1, .col = 0 };
    if (r.height() != h) {
        // The cursor is on the bottom row, so this moves exactly to the new top.
        vx.state.cursor.row = r.height() - 1;
        try r.regrid(vx, w);
    } else vx.queueRefresh();
}

/// Paint only the tail rows, inside the caller's synchronized update: the
/// render's closing `sync_reset` is dropped.
fn paintOnly(r: *R, vx: *v.Vaxis, w: *Io.Writer) !void {
    const win = vx.window();
    win.clear();
    win.hideCursor();
    r.paintTail(win, r.height());
    var buf: Io.Writer.Allocating = .init(r.a);
    defer buf.deinit();
    try Symbols.render(r.symbols, vx, &buf.writer);
    const out = buf.written();
    const at = mem.findLast(u8, out, v.ctlseqs.sync_reset) orelse out.len;
    try w.writeAll(out[0..at]);
    try w.writeAll(out[@min(out.len, at + v.ctlseqs.sync_reset.len)..]);
}

/// Fit `tail` and `live` rows. Grow over shell rows first, then scroll
/// the oldest tail rows away (painting them first) until every tail row
/// shows above the live area. Only the `cover` rows of the `/` popup may
/// hide the newest tail rows, which come back verbatim when it closes; the
/// region never gets shorter than the live area.
pub fn settle(r: *R, vx: *v.Vaxis, w: *Io.Writer, live: u16, cover: u16) !void {
    const need = r.span(live, cover);
    if (need > r.height() and r.origin > 0) try r.scroll(vx, w, @intCast(@min(r.origin, need - r.height())));
    while (r.tail.items.len != 0 and r.span(live, cover) > r.height()) {
        const lost = @min(r.span(live, cover) - r.height(), r.height(), r.tail.items.len);
        try r.paintOnly(vx, w);
        try r.scroll(vx, w, @intCast(lost));
    }
}

/// Rows for the tail and `live`, less the tail rows the popup may cover.
fn span(r: *const R, live: u16, cover: u16) usize {
    return r.tail.items.len + live - @min(cover, live, r.tail.items.len);
}

/// A new head: scroll every row on screen above the pad away, so the old
/// lineage stays only in scrollback.
pub fn pageBreak(r: *R, vx: *v.Vaxis, w: *Io.Writer) !void {
    if (r.tail.items.len == 0) return;
    try r.paintOnly(vx, w);
    const k = @min(r.rows, r.origin + r.tail.items.len);
    try r.scroll(vx, w, @intCast(k));
    r.drop(r.tail.items.len);
}

/// Paint a last frame with an empty live area and leave the cursor on the
/// first row after the committed rows, so vaxis's reset erases only below.
pub fn finish(r: *R, vx: *v.Vaxis, w: *Io.Writer) !void {
    // A start that failed before the region began left nothing on screen.
    if (r.rows == 0) return;
    if (r.tail.items.len >= r.height()) {
        try r.paintOnly(vx, w);
        try r.scroll(vx, w, @intCast(r.tail.items.len + 1 - r.height()));
    }
    const win = vx.window();
    win.clear();
    win.hideCursor();
    r.paintTail(win, r.tail.items.len);
    try Symbols.render(r.symbols, vx, w);
    const target = r.tail.items.len;
    const at = vx.state.cursor.row;
    try w.writeByte('\r');
    if (at < target) {
        for (at..target) |_| try w.writeByte('\n');
    } else for (target..at) |_| try w.writeAll(v.ctlseqs.ri);
    vx.state.cursor = .{ .row = 0, .col = 0 };
}
