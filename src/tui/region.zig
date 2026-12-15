//! The inline frontend's place on the primary screen. The region runs from
//! `origin` to the bottom row: committed rows still on screen (`tail`), a
//! blank pad, then the live area. The vaxis grids always have the region's
//! size, so `screen_last` describes the rows really on screen.
//!
//! Rows leave the screen only by scrolling, and only after they were painted.
//! Hanu never moves up past the region's top, never erases above it and never
//! clears scrollback.

const std = @import("std");
const v = @import("vaxis");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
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
tail: std.ArrayList(Row) = .empty,
/// Tail rows the last paint left visible. The rest were committed under the
/// live area and have not been on screen yet.
shown: usize = 0,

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
pub fn paintTail(r: *R, win: v.Window, n: usize) void {
    r.shown = @min(n, r.tail.items.len, win.height);
    for (r.tail.items[0..r.shown], 0..) |row, y| {
        for (row.cells[0..@min(row.cells.len, win.width)], 0..) |cell, x| win.writeCell(@intCast(x), @intCast(y), cell);
    }
}

/// Start at the row the terminal reported for the cursor. Without a reply,
/// erase below the cursor and continue from the bottom row.
pub fn start(r: *R, vx: *v.Vaxis, w: *Io.Writer, rows: u16, cols: u16, caret: ?u16) !void {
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

/// The terminal changed size. A grow (or no change) in width with the caret
/// where it was predicted keeps the region: its rows are hard-broken and
/// narrower than the screen, so the terminal did not reflow them. Anything
/// else starts a fresh region at the caret line and leaves the rows above
/// it to the terminal.
pub fn resize(r: *R, vx: *v.Vaxis, w: *Io.Writer, rows: u16, cols: u16, caret: ?u16) !void {
    const known = if (caret) |row|
        cols >= r.cols and row == r.origin + vx.state.cursor.row and row < rows
    else
        false;
    r.rows = @max(1, rows);
    r.cols = @max(1, cols);
    if (!known) {
        try w.writeAll(v.ctlseqs.sgr_reset);
        try r.place(w, caret);
        try w.writeAll("\x1b[J");
        // Rows still on screen stay with the terminal. Rows the live area
        // covered were never shown: they start the new region.
        r.drop(r.shown);
        r.shown = 0;
        try r.rewrap();
        vx.state.cursor = .{ .row = 0, .col = 0 };
    }
    try r.regrid(vx, w);
}

/// Break the tail rows for the current width, one column narrower like
/// every committed row, never inside a wide character.
fn rewrap(r: *R) !void {
    if (r.tail.items.len == 0) return;
    const limit = @max(1, r.cols - 1);
    var screen = try v.Screen.init(r.a, size(1, limit));
    defer screen.deinit(r.a);
    const win: v.Window = .{ .screen = &screen, .width = limit, .height = 1, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    var out: std.ArrayList(Row) = .empty;
    errdefer {
        for (out.items) |row| row.deinit(r.a);
        out.deinit(r.a);
    }
    for (r.tail.items) |row| {
        var end = row.cells.len;
        while (end > 0 and blank(row.cells[end - 1])) end -= 1;
        var from: usize = 0;
        var x: usize = 0;
        while (true) {
            const done = x >= end;
            const w = if (done) 0 else width(row.cells[x]);
            if (done or (x > from and x + w - from > limit)) {
                // The last piece keeps its trailing fill, such as a bar's background.
                const to = if (done) @min(row.cells.len, from + limit) else x;
                win.clear();
                for (row.cells[from..to], 0..) |cell, i| win.writeCell(@intCast(i), 0, cell);
                const piece = try capture(r.a, win, 0);
                errdefer piece.deinit(r.a);
                try out.append(r.a, piece);
                if (done) break;
                from = x;
            }
            x += w;
        }
    }
    for (r.tail.items) |row| row.deinit(r.a);
    r.tail.deinit(r.a);
    r.tail = out;
}

fn blank(cell: v.Cell) bool {
    return cell.char.grapheme.len == 0 or mem.eql(u8, cell.char.grapheme, " ");
}

fn width(cell: v.Cell) usize {
    if (cell.char.width != 0) return cell.char.width;
    return @max(1, v.gwidth.gwidth(cell.char.grapheme, .unicode));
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
    try vx.render(&buf.writer);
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
    try vx.render(w);
    const target = r.tail.items.len;
    const at = vx.state.cursor.row;
    try w.writeByte('\r');
    if (at < target) {
        for (at..target) |_| try w.writeByte('\n');
    } else for (target..at) |_| try w.writeAll(v.ctlseqs.ri);
    vx.state.cursor = .{ .row = 0, .col = 0 };
}

/// Test-only VT screen: enough of xterm to replay what the region writes,
/// with scrollback and counters for the sequences the region must not use.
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
    erase_up: usize = 0, // ED 1, 2, 3, or ED 0 from the home position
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
                            // tmux keeps a screen erased from its home in its history.
                            'J' => if (p0 == 0 and (vt.y != 0 or vt.x != 0)) {
                                @memset(vt.grid[vt.y][vt.x..], ' ');
                                vt.erase(vt.y + 1, vt.rows);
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

test "a width grow with the predicted caret keeps the region; anything else starts below the caret" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 12, 40, &.{});
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 0);
    try rig.flush();
    try rig.frame(5, 4);
    const caret = rig.r.origin + rig.vx.state.cursor.row;
    // Grow: same rows on screen, repainted in place.
    try rig.r.resize(&rig.vx, &rig.out.writer, 12, 50, caret);
    try t.expectEqual(5, rig.r.tail.items.len);
    try t.expect(mem.find(u8, rig.out.written(), "\x1b[J") == null); // repainted, never erased
    try rig.flush();
    rig.vt.cols = 50;
    for (rig.vt.grid) |*row| {
        const wide = try a.alloc(u21, 50);
        @memset(wide, ' ');
        @memcpy(wide[0..40], row.*);
        row.* = wide;
    }
    try rig.frame(0, 4);
    try rig.expectCommitted(&.{});
    // A shrink, a caret elsewhere or no reply: a fresh region at the caret.
    for ([_]struct { u16, ?u16 }{ .{ 40, caret }, .{ 50, caret - 1 }, .{ 50, null } }) |case| {
        rig.out.clearRetainingCapacity();
        try rig.r.resize(&rig.vx, &rig.out.writer, 12, case[0], case[1]);
        try t.expectEqual(0, rig.r.tail.items.len);
        try t.expectEqual(case[1] orelse 11, rig.r.origin);
        const bytes = rig.out.written();
        try t.expect(mem.find(u8, bytes, "\x1b[A") == null and mem.find(u8, bytes, "\x1b[1J") == null and mem.find(u8, bytes, "\x1b[2J") == null and mem.find(u8, bytes, "\x1b[3J") == null);
        try t.expectEqual(case[1] == null, mem.find(u8, bytes, "\x1b[999B") != null);
        try t.expectEqual(0, mem.count(u8, bytes, v.ctlseqs.ri));
    }
}

test "a fresh region keeps the committed rows the popup covered" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 12, 40, &.{});
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 0);
    try rig.flush();
    try rig.frame(5, 4);
    rig.cover = 5;
    try rig.frame(0, 9); // the popup grows over c-004 and c-005
    rig.cover = 0;
    try t.expectEqual(3, rig.r.shown);
    try rig.r.resize(&rig.vx, &rig.out.writer, 12, 40, rig.r.origin + rig.vx.state.cursor.row - 1);
    try t.expectEqual(2, rig.r.tail.items.len);
    try rig.flush();
    try rig.frame(0, 4);
    var seen: [5]usize = @splat(0);
    for (rig.vt.history.items) |text| if (mem.startsWith(u8, text, "c-")) {
        seen[try std.fmt.parseInt(usize, text[2..], 10) - 1] += 1;
    };
    for (0..rig.r.rows) |y| {
        const text = try rig.vt.line(a, y);
        if (mem.startsWith(u8, text, "c-")) seen[try std.fmt.parseInt(usize, text[2..], 10) - 1] += 1;
    }
    try t.expectEqualSlices(usize, &.{ 1, 1, 1, 1, 1 }, &seen);
}

test "a narrowing resize lays the covered rows out again at the new width" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var rig = try Rig.init(a, &env, 12, 40, &.{});
    try rig.r.start(&rig.vx, &rig.out.writer, 12, 40, 0);
    try rig.flush();
    try rig.frame(3, 4);
    // Two long rows commit under the popup: a wide character starts in the
    // new last column, and text runs past the new width.
    const long = [_][]const u8{ "xxxxxxxxxxxxxxxxxxx界yz", "the quick brown fox jumps over it" };
    for (long) |text| try rig.r.tail.append(a, try rig.row(text));
    rig.cover = 5;
    try rig.frame(0, 9);
    try t.expectEqual(3, rig.r.shown);
    try rig.r.resize(&rig.vx, &rig.out.writer, 12, 20, 0);
    const win = rig.vx.window();
    win.clear();
    rig.r.paintTail(win, rig.r.tail.items.len);
    var text: std.ArrayList(u8) = .empty;
    for (0..rig.r.tail.items.len) |y| {
        var line: std.ArrayList(u8) = .empty;
        var x: u16 = 0;
        while (x < win.width) {
            const cell = win.readCell(x, @intCast(y)).?;
            const w = @max(1, cell.char.width);
            // Committed rows stay one column narrower than the screen.
            if (cell.char.grapheme.len != 0 and !mem.eql(u8, cell.char.grapheme, " ")) try t.expect(x + w <= win.width - 1);
            try line.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
            x += w;
        }
        try text.appendSlice(a, mem.trimEnd(u8, line.items, " "));
    }
    try t.expectEqualStrings(long[0] ++ long[1], text.items);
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
