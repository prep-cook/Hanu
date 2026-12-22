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

/// Test-only VT screen: enough of xterm and tmux to replay what the region
/// writes, with scrollback and counters for the sequences the region must
/// not use. ED 2 keeps the cleared rows in history as tmux does; ED 3 drops
/// the history.
const Vt = struct {
    a: A,
    rows: u16,
    cols: u16,
    grid: [][]u21,
    history: std.ArrayList([]const u8) = .empty,
    y: u16 = 0,
    x: u16 = 0,
    wrap: bool = false,
    cuu: usize = 0,
    erase_up: usize = 0, // ED 1, or ED 0 from the home position
    ri_top: usize = 0, // a reverse index on the top row scrolls the screen down

    fn init(a: A, rows: u16, cols: u16) !Vt {
        const grid = try a.alloc([]u21, rows);
        for (grid) |*row| row.* = try a.alloc(u21, cols);
        var vt: Vt = .{ .a = a, .rows = rows, .cols = cols, .grid = grid };
        vt.erase(0, rows);
        return vt;
    }

    fn erase(vt: *Vt, from: u16, to: u16) void {
        for (vt.grid[from..to]) |row| @memset(row, ' ');
    }

    fn line(vt: *const Vt, a: A, y: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (vt.grid[y]) |c| {
            var buf: [4]u8 = undefined;
            try out.appendSlice(a, buf[0 .. std.unicode.utf8Encode(c, &buf) catch unreachable]);
        }
        return mem.trimEnd(u8, out.items, " ");
    }

    fn down(vt: *Vt) !void {
        if (vt.y + 1 < vt.rows) {
            vt.y += 1;
            return;
        }
        try vt.history.append(vt.a, try vt.line(vt.a, 0));
        const top = vt.grid[0];
        mem.copyForwards([]u21, vt.grid[0 .. vt.rows - 1], vt.grid[1..]);
        vt.grid[vt.rows - 1] = top;
        @memset(top, ' ');
    }

    /// The terminal's own resize, without reflow: rows above a cursor that
    /// would fall off the bottom go to history, and rows are cut or padded.
    fn resize(vt: *Vt, rows: u16, cols: u16) !void {
        while (vt.y >= rows) : (vt.y -= 1) {
            try vt.history.append(vt.a, try vt.line(vt.a, 0));
            mem.copyForwards([]u21, vt.grid[0 .. vt.rows - 1], vt.grid[1..vt.rows]);
            vt.rows -= 1;
        }
        const grid = try vt.a.alloc([]u21, rows);
        for (grid, 0..) |*row, y| {
            row.* = try vt.a.alloc(u21, cols);
            @memset(row.*, ' ');
            if (y < vt.rows) {
                const n = @min(cols, vt.cols);
                @memcpy(row.*[0..n], vt.grid[y][0..n]);
            }
        }
        vt.grid = grid;
        vt.rows = rows;
        vt.cols = cols;
        vt.x = @min(vt.x, cols - 1);
        vt.wrap = false;
    }

    fn feed(vt: *Vt, bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            if (b == 0x1b) {
                i += 1;
                if (i >= bytes.len) return;
                switch (bytes[i]) {
                    '[' => {
                        var j = i + 1;
                        while (j < bytes.len and (bytes[j] < 0x40 or bytes[j] > 0x7e)) j += 1;
                        const params = bytes[i + 1 .. j];
                        const n = std.fmt.parseInt(u16, mem.trimStart(u8, params, "?"), 10) catch 1;
                        const p0 = std.fmt.parseInt(u16, params, 10) catch 0;
                        switch (bytes[j]) {
                            'A' => vt.cuu += 1,
                            'B' => vt.y = @min(vt.rows - 1, vt.y + n),
                            'C' => vt.x = @min(vt.cols - 1, vt.x + n),
                            'H' => {
                                vt.y = 0;
                                vt.x = 0;
                            },
                            // tmux keeps a screen erased from its home in its history.
                            'J' => if (p0 == 0 and (vt.y != 0 or vt.x != 0)) {
                                @memset(vt.grid[vt.y][vt.x..], ' ');
                                vt.erase(vt.y + 1, vt.rows);
                            } else if (p0 == 2) {
                                for (0..vt.rows) |y| try vt.history.append(vt.a, try vt.line(vt.a, y));
                                vt.erase(0, vt.rows);
                            } else if (p0 == 3) {
                                vt.history.clearRetainingCapacity();
                            } else {
                                vt.erase_up += 1;
                            },
                            'K' => @memset(vt.grid[vt.y][vt.x..], ' '),
                            else => {},
                        }
                        vt.wrap = false;
                        i = j + 1;
                    },
                    'M' => {
                        if (vt.y == 0) vt.ri_top += 1 else vt.y -= 1;
                        i += 1;
                    },
                    ']', '_', 'P' => {
                        // OSC, APC, DCS: skip to BEL or ST.
                        var j = i + 1;
                        while (j < bytes.len and bytes[j] != 0x07 and !(bytes[j] == 0x1b and j + 1 < bytes.len and bytes[j + 1] == '\\')) j += 1;
                        i = if (j < bytes.len and bytes[j] == 0x07) j + 1 else j + 2;
                    },
                    else => i += 1,
                }
                continue;
            }
            if (b == '\r') {
                vt.x = 0;
                vt.wrap = false;
                i += 1;
                continue;
            }
            if (b == '\n') {
                try vt.down();
                vt.wrap = false;
                i += 1;
                continue;
            }
            if (b < 0x20) {
                i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(b) catch 1;
            const c = std.unicode.utf8Decode(bytes[i..][0..len]) catch '?';
            i += len;
            if (vt.wrap) {
                vt.x = 0;
                try vt.down();
                vt.wrap = false;
            }
            vt.grid[vt.y][vt.x] = c;
            if (vt.x + 1 < vt.cols) vt.x += 1 else vt.wrap = true;
        }
    }
};

const Rig = struct {
    a: A,
    vx: v.Vaxis,
    out: Io.Writer.Allocating,
    vt: Vt,
    r: R,
    serial: usize = 0,
    /// Live rows of the `/` popup, which may cover the newest tail rows.
    cover: u16 = 0,

    fn init(a: A, env: *std.process.Environ.Map, rows: u16, cols: u16, shell: []const []const u8) !Rig {
        var rig: Rig = .{ .a = a, .vx = try v.init(std.testing.io, a, env, .{}), .out = .init(a), .vt = try Vt.init(a, rows, cols), .r = .{ .a = a } };
        for (shell) |text| {
            try rig.vt.feed(text);
            try rig.vt.feed("\r\n");
        }
        return rig;
    }

    fn flush(rig: *Rig) !void {
        try rig.vt.feed(rig.out.written());
        rig.out.clearRetainingCapacity();
    }

    fn row(rig: *Rig, text: []const u8) !Row {
        const screen = try rig.a.create(v.Screen);
        screen.* = try v.Screen.init(rig.a, size(1, rig.r.cols - 1));
        const win: v.Window = .{ .screen = screen, .width = rig.r.cols - 1, .height = 1, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
        _ = win.printSegment(.{ .text = text }, .{});
        return capture(rig.a, win, 0);
    }

    /// Commit `n` numbered rows in screen-sized chunks, then paint `live` rows.
    fn frame(rig: *Rig, n: usize, live: u16) !void {
        const w = &rig.out.writer;
        try w.writeAll(v.ctlseqs.sync_set);
        var left = n;
        while (left != 0) {
            const chunk = @min(left, rig.r.rows);
            for (0..chunk) |_| {
                rig.serial += 1;
                try rig.r.tail.append(rig.a, try rig.row(try std.fmt.allocPrint(rig.a, "c-{d:0>3}", .{rig.serial})));
            }
            left -= chunk;
            try rig.r.settle(&rig.vx, w, live, rig.cover);
        }
        try rig.r.settle(&rig.vx, w, live, rig.cover);
        const win = rig.vx.window();
        win.clear();
        const h = rig.r.height();
        const at = h -| live;
        rig.r.paintTail(win, at);
        for (at..h) |y| _ = win.print(&.{.{ .text = try std.fmt.allocPrint(rig.a, "live-{d}", .{y - at}) }}, .{ .row_offset = @intCast(y) });
        try rig.vx.render(w);
        try rig.flush();
        try rig.check();
    }

    /// The vaxis grid is exactly the region's rows on screen.
    fn check(rig: *Rig) !void {
        const t = std.testing;
        const h = rig.r.height();
        try t.expectEqual(rig.r.rows, rig.r.origin + h);
        try t.expect(rig.vx.state.cursor.row < h);
        try t.expectEqual(h, rig.vx.screen_last.height);
        for (0..h) |y| {
            var want: std.ArrayList(u8) = .empty;
            for (0..rig.vx.screen_last.width) |x| {
                const cell = rig.vx.screen_last.readCell(@intCast(x), @intCast(y)).?;
                try want.appendSlice(rig.a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
            }
            try t.expectEqualStrings(mem.trimEnd(u8, want.items, " "), try rig.vt.line(rig.a, rig.r.origin + y));
        }
        try t.expectEqual(0, rig.vt.cuu + rig.vt.erase_up + rig.vt.ri_top);
    }

    /// Everything above the live area, scrollback first, without blank rows.
    fn transcript(rig: *Rig) ![]const []const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        for (rig.vt.history.items) |text| if (text.len != 0) try all.append(rig.a, text);
        for (0..rig.r.origin + @min(rig.r.tail.items.len, rig.r.height())) |y| {
            const text = try rig.vt.line(rig.a, y);
            if (text.len != 0) try all.append(rig.a, text);
        }
        return all.items;
    }

    fn expectCommitted(rig: *Rig, shell: []const []const u8) !void {
        const t = std.testing;
        const all = try rig.transcript();
        try t.expectEqual(shell.len + rig.serial, all.len);
        for (shell, all[0..shell.len]) |want, got| try t.expectEqualStrings(want, got);
        for (all[shell.len..], 1..) |got, i| try t.expectEqualStrings(try std.fmt.allocPrint(rig.a, "c-{d:0>3}", .{i}), got);
    }
};

test "each committed row reaches scrollback exactly once, painted first, and the grids match the screen" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const shell = [_][]const u8{ "$ ls", "a b c", "$ hanu" };
    var rig = try Rig.init(a, &env, 12, 40, &shell);
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 3);
    try rig.flush();
    try rig.frame(2, 4); // the header fits between the shell and the live area
    try std.testing.expectEqual(3, rig.r.origin);
    try rig.frame(3, 4);
    try rig.frame(0, 9); // a tall live area scrolls the oldest rows away, then shrinks
    try rig.frame(0, 3);
    try rig.frame(57, 5); // longer than the screen: chunked, every row painted
    try rig.frame(1, 4);
    try rig.frame(0, 12);
    try rig.frame(4, 4);
    try rig.expectCommitted(&shell);
    for (rig.vt.history.items) |text| try std.testing.expect(!mem.startsWith(u8, text, "live-"));
}

test "only a real size change counts; only a taller screen keeps the region" {
    const t = std.testing;
    const r: R = .{ .a = t.allocator, .rows = 12, .cols = 40 };
    try t.expectEqual(Change.none, r.change(12, 40));
    try t.expectEqual(Change.taller, r.change(13, 40));
    try t.expectEqual(Change.reprint, r.change(11, 40));
    try t.expectEqual(Change.reprint, r.change(12, 41));
    try t.expectEqual(Change.reprint, r.change(12, 39));
    try t.expectEqual(Change.reprint, r.change(20, 80));
}

test "a taller screen keeps the region and moves only the live area down" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 12, 40, &.{"$ hanu"});
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 1);
    try rig.flush();
    try rig.frame(20, 4);
    try t.expect(rig.vt.history.items.len != 0);
    // Rows added below the screen, then rows the terminal pulls back from
    // its history: either way the caret tells where the region now starts.
    for ([_]u16{ 0, 2 }) |pulled| {
        const caret = rig.r.origin + rig.vx.state.cursor.row + pulled;
        const rows = rig.r.rows + 3;
        try rig.vt.resize(rows, 40);
        for (0..pulled) |_| {
            const top = rig.vt.grid[rig.vt.rows - 1];
            mem.copyBackwards([]u21, rig.vt.grid[1..], rig.vt.grid[0 .. rig.vt.rows - 1]);
            rig.vt.grid[0] = top;
            const text = rig.vt.history.pop().?;
            @memset(top, ' ');
            for (text, 0..) |c, x| top[x] = c;
            rig.vt.y += 1;
        }
        rig.out.clearRetainingCapacity();
        const origin = caret - rig.vx.state.cursor.row;
        try t.expect(try rig.r.taller(&rig.vx, &rig.out.writer, rows, caret));
        try t.expectEqual(origin, rig.r.origin);
        try t.expect(mem.find(u8, rig.out.written(), "J") == null); // nothing erased
        try rig.flush();
        try rig.frame(1, 4);
        try rig.expectCommitted(&.{"$ hanu"});
    }
    // Without a caret, or with one above the live area, the region is lost.
    try t.expect(!try rig.r.taller(&rig.vx, &rig.out.writer, rig.r.rows + 1, null));
    try t.expect(!try rig.r.taller(&rig.vx, &rig.out.writer, rig.r.rows + 1, rig.vx.state.cursor.row -| 1));
}

test "a width change or a shorter screen clears screen and scrollback, then every row prints once" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 12, 40, &.{ "$ ls", "$ hanu" });
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 2);
    try rig.flush();
    try rig.frame(30, 4);
    rig.cover = 3;
    try rig.frame(0, 7); // the popup covers committed rows not on screen yet
    rig.cover = 0;
    for ([_][2]u16{ .{ 12, 20 }, .{ 8, 20 }, .{ 12, 40 }, .{ 5, 12 } }) |to| {
        try t.expectEqual(Change.reprint, rig.r.change(to[0], to[1]));
        try rig.vt.resize(to[0], to[1]);
        rig.out.clearRetainingCapacity();
        try rig.r.reprint(&rig.vx, &rig.out.writer, to[0], to[1]);
        const bytes = rig.out.written();
        const clear = mem.find(u8, bytes, "\x1b[2J").?;
        try t.expect(clear < mem.find(u8, bytes, "\x1b[3J").? and mem.find(u8, bytes, "\x1b[3J").? < mem.find(u8, bytes, v.ctlseqs.home).?);
        try t.expectEqual(0, rig.r.tail.items.len);
        try t.expectEqual(0, rig.r.origin);
        // The caller commits every cell again, as the first frame did.
        const n = rig.serial;
        rig.serial = 0;
        try rig.frame(n, @min(4, to[0]));
        // Output from before Hanu started is gone with the scrollback.
        try rig.expectCommitted(&.{});
        for (rig.vt.history.items) |text| try t.expect(!mem.startsWith(u8, text, "live-"));
    }
}

test "the popup near the bottom grows the region over shell rows and keeps the composer" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const shell = [_][]const u8{ "$ a", "$ b", "$ c", "$ d", "$ e", "$ f", "$ g", "$ h", "$ hanu" };
    var rig = try Rig.init(a, &env, 12, 40, &shell);
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 9);
    try rig.flush();
    try rig.frame(1, 2);
    // The popup needs five rows, but only one committed row is there to cover.
    rig.cover = 5;
    try rig.frame(0, 7);
    try t.expect(rig.r.height() >= 7);
    try t.expectEqualStrings("live-6", try rig.vt.line(a, rig.r.rows - 1));
    rig.cover = 0;
    try rig.frame(0, 2);
    try rig.expectCommitted(&shell);
}

test "a page break scrolls the old rows away, then the new page commits; exit keeps committed rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 10, 30, &.{"$ hanu"});
    try rig.r.start(&rig.vx, &rig.out.writer, 10, 30, 1);
    try rig.flush();
    try rig.frame(4, 3);
    try rig.out.writer.writeAll(v.ctlseqs.sync_set);
    try rig.r.pageBreak(&rig.vx, &rig.out.writer);
    try rig.flush();
    for (0..10) |y| try t.expect(!mem.startsWith(u8, try rig.vt.line(a, y), "c-"));
    try rig.frame(2, 3);
    try rig.expectCommitted(&.{"$ hanu"});
    try rig.r.finish(&rig.vx, &rig.out.writer);
    try rig.vx.resetState(&rig.out.writer);
    try rig.flush();
    const all = try rig.transcript();
    try t.expectEqualStrings("c-006", all[all.len - 1]);
    for (rig.r.origin + rig.r.tail.items.len..10) |y| try t.expectEqualStrings("", try rig.vt.line(a, y));
}

test "exit before the region started writes nothing" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 10, 30, &.{"$ hanu"});
    try rig.r.finish(&rig.vx, &rig.out.writer);
    try t.expectEqual(0, rig.out.written().len);
}
