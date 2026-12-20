//! Commit published cells once; measure, anchor and select the expanded transcript.

const std = @import("std");
const v = @import("vaxis");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const kit = @import("ui.zig");
const cells = @import("cells.zig");
const Block = cells.Block;
const A = std.mem.Allocator;
const View = @import("view.zig");
const Anchor = View.Anchor;

/// An open group's hint keeps a command on screen at least this long.
pub const hint_ms = 700;

fn committable(s: *const View, i: usize) bool {
    const b = &s.blocks.items[i];
    if (b.dropped) return true;
    const lineage = switch (b.kind) {
        .user, .assistant, .thought, .bash => true,
        else => false,
    };
    if (lineage and i >= s.published_upto) return false;
    return switch (b.kind) {
        .assistant, .thought => !b.staged,
        .bash => (b.finished() or b.state == .not_started) and !b.group.open,
        else => true,
    };
}

/// Paint the next rows ready to commit into `win`, from its top and at most
/// its height, and move the commit cursor past them. Returns the row count.
pub fn commitInto(s: *View, a: A, win: v.Window) !u16 {
    try s.syncUi();
    var c = s.cellCtx(a, s.now());
    c.fold = .committed;
    regroup(s, .committed);
    var y: u16 = 0;
    while (y < win.height and s.ui.commit.block < s.blocks.items.len) {
        const i = s.ui.commit.block;
        if (!committable(s, i)) break;
        const b = &s.blocks.items[i];
        b.hidden = false;
        try cells.layout(b, c, win.width, s.cwd.items);
        const n = try cells.rows(b, c);
        while (s.ui.commit.row < n and y < win.height) : ({
            s.ui.commit.row += 1;
            y += 1;
        }) try cells.paint(b, c, win, y, s.ui.commit.row);
        if (s.ui.commit.row < n) break;
        s.ui.commit = .{ .block = i + 1 };
    }
    return y;
}

/// Whether a commit is waiting.
pub fn committing(s: *View) bool {
    regroup(s, .committed);
    return s.ui.commit.block < s.blocks.items.len and committable(s, s.ui.commit.block);
}

/// Group runs of Bash calls for `fold`. See `cells.Bash.foldGroups`.
fn regroup(s: *View, fold: cells.Fold) void {
    cells.Bash.foldGroups(s.blocks.items, s.status == .working, fold);
}

/// Pin the hint above the named call for at least hint_ms, then show the latest.
fn holdHint(s: *View, tick: i64) void {
    for (s.blocks.items, 0..) |*head, i| {
        if (head.group.role != .head or !head.group.open) continue;
        var latest: ?*Block = null;
        var held: ?*Block = null;
        for (s.blocks.items[i..]) |*b| {
            if (b.kind == .bash and b.group.role != .none) {
                latest = b;
                if (b.serial == s.ui.hint_call.serial) held = b;
            }
            if (b.group.last) break;
        }
        const newest = latest orelse return;
        if (held == null or (held != newest and tick - s.ui.hint_call.at >= hint_ms)) {
            s.ui.hint_call = .{ .serial = newest.serial, .at = tick };
            held = newest;
        }
        newest.group.hint = "";
        held.?.group.hint = held.?.cmd;
        return;
    }
}

/// Bottom-anchor uncommitted cells; reserve one column like the committed painter.
pub fn liveCells(s: *View, a: A, win: v.Window, tick: i64) !u16 {
    if (win.height == 0 or win.width == 0) return 0;
    var c = s.cellCtx(a, tick);
    c.fold = .live;
    // The working frame ticks on the awake clock even for a silent command.
    if (s.movable) |info| {
        if (tick - info.start_ms > 2000) {
            const text = i18n.of(s.lang).activity;
            c.move_hint = if (s.tmux) text.move_hint_tmux else text.move_hint;
        }
    }
    regroup(s, .live);
    holdHint(s, tick);
    const w = theme.strip(win, 0, win.width -| 1);
    const blocks = s.blocks.items[@min(s.ui.commit.block, s.blocks.items.len)..];
    cells.Bash.foldQueued(blocks, .live);
    var total: usize = 0;
    for (blocks) |*b| {
        try cells.layout(b, c, w.width, s.cwd.items);
        total += try cells.rows(b, c);
    }
    total -|= if (blocks.len != 0) s.ui.commit.row else 0;
    if (total == 0) return 0;
    const shown: u16 = @intCast(@min(total, win.height));
    const above = if (total > shown) total - shown + 1 else 0;
    var y: u16 = win.height - shown;
    if (above != 0) {
        _ = kit.dim(s.palette(), w, y, 2, try a.print(kit.glyph.ellipsis ++ " {d} lines above", .{above}));
        y += 1;
    }
    var r: usize = 0;
    for (blocks, 0..) |*b, bi| {
        const n = try cells.rows(b, c);
        for (if (bi == 0) @min(s.ui.commit.row, n) else 0..n) |j| {
            defer r += 1;
            if (r < above) continue;
            try cells.paint(b, c, w, y, j);
            y += 1;
        }
    }
    return shown;
}

/// Home and Ctrl+P can arrive together, before the first viewer layout.
/// Reuse measured heights up to the first block changed since that frame.
pub fn cellRows(s: *const View, i: usize) usize {
    const b = &s.blocks.items[i];
    if (i < s.ui.laid_blocks) return b.published.height;
    var buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return cells.rows(b, s.cellCtx(fba.allocator(), 0)) catch 1;
}

pub fn visibleEnd(s: *const View) usize {
    var i = s.blocks.items.len;
    if (s.ui.anchor) |p| {
        i = @min(p.block, s.blocks.items.len);
        var remaining: usize = @max(1, s.ui.selection.port.height);
        if (i < s.blocks.items.len) remaining += atOffset(s, &s.blocks.items[i], p);
        while (i < s.blocks.items.len and remaining != 0) : (i += 1) {
            remaining -|= cellRows(s, i);
        }
    }
    return i;
}

pub fn visibleCall(s: *const View) ?usize {
    const end_block = visibleEnd(s);
    var i = s.calls.items.len;
    while (i != 0) {
        i -= 1;
        if (s.calls.items[i] < end_block) return i;
    }
    return null;
}

pub fn scroll(s: *View, step: i64) void {
    const p = &s.ui.selection.port;
    if (p.height == 0) {
        // No viewport yet (initial layout or a fold change).
        s.ui.shift +|= step;
        return;
    }
    const bottom = p.total -| p.height;
    const limit = if (step < 0) @max(bottom, p.top) else bottom;
    p.top = @intCast(std.math.clamp(@as(i64, @intCast(p.top)) +| step, 0, @as(i64, @intCast(limit))));
    moveTo(s, p.top, bottom);
}

pub fn navigate(s: *View, cp: u21) void {
    if (@import("list_cursor.zig").delta(cp, s.ui.page_size)) |by| scroll(s, by);
    if (cp == v.Key.home) home(s);
    if (cp == v.Key.end) s.end();
}

pub fn home(s: *View) void {
    s.ui.selection.port.top = 0;
    s.ui.anchor = .{ .block = 0, .byte = null };
    s.ui.shift = 0;
}

pub fn atOffset(s: *const View, b: *const Block, p: Anchor) usize {
    const span = cells.anchorSpan(b, s.palette(), s.ui.fold, .{ .file = p.file orelse 0 });
    const rows = span.text;
    const first = span.start + span.header;
    const last = b.published.height -| 1;
    const off = p.byte orelse {
        const base = if (p.after_text) first + rows.len else span.start;
        return @min(base + p.subrow, last);
    };
    if (rows.len == 0) return @min(first -| 1, last);
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid].start < off) lo = mid + 1 else hi = mid;
    }
    var row = if (lo < rows.len and rows[lo].start == off) lo else lo -| 1;
    // A grid row or image can get shorter on resize. Keep the anchor inside it.
    while (row < lo + p.subrow and row + 1 < rows.len and rows[row + 1].start == off) row += 1;
    return @min(first + row, last);
}

pub fn rowAnchor(s: *const View, b: *const Block, i: usize, row: usize) Anchor {
    const span = cells.anchorSpan(b, s.palette(), s.ui.fold, .{ .row = row });
    const rows = span.text;
    const start = span.start + span.header;
    if (row < start or rows.len == 0) return .{ .block = i, .file = span.file, .subrow = row - span.start, .on_command = b.kind == .bash and row == 0 };
    const r = row - start;
    if (r >= rows.len) return .{ .block = i, .file = span.file, .after_text = true, .subrow = r - rows.len };
    var first = r;
    while (first > 0 and rows[first - 1].start == rows[r].start) first -= 1;
    return .{ .block = i, .file = span.file, .byte = rows[r].start, .subrow = r - first };
}

pub fn top(s: *View, total: usize, h: u16) usize {
    const bottom = total -| h;
    // A taller viewport shows the end rather than rows past it.
    const grew = s.ui.selection.port.height != 0 and h > s.ui.selection.port.height;
    var pos = bottom;
    if (s.ui.anchor) |p| {
        pos = 0;
        for (s.blocks.items, 0..) |*b, i| {
            if (i == p.block) {
                // Keep the byte/command stable even when everything now fits.
                pos += atOffset(s, b, p);
                if (total == 0) {
                    s.end();
                    return 0;
                }
                if (pos >= total) {
                    pos = total - 1;
                    moveTo(s, pos, bottom);
                }
                if (grew and pos > bottom) {
                    pos = bottom;
                    moveTo(s, pos, bottom);
                }
                if (s.ui.shift == 0) return pos;
                break;
            }
            pos += b.published.height;
        }
    }
    const offset: usize = @intCast(std.math.clamp(@as(i64, @intCast(pos)) +| s.ui.shift, 0, @as(i64, @intCast(bottom))));
    moveTo(s, offset, bottom);
    return offset;
}

fn moveTo(s: *View, offset: usize, bottom: usize) void {
    s.ui.shift = 0;
    if (offset == bottom) {
        s.ui.anchor = null;
    } else {
        var rem = offset;
        for (s.blocks.items, 0..) |*b, i| {
            const n = cellRows(s, i);
            if (rem < n) {
                s.ui.anchor = rowAnchor(s, b, i, rem);
                if (b.kind != .bash or s.ui.anchor.?.on_command or s.ui.anchor.?.byte != null) s.ui.anchor.?.serial = b.serial;
                break;
            }
            rem -= n;
        }
    }
}

pub fn mouse(s: *View, m_event: @import("decoder.zig").Mouse) !bool {
    const action = s.ui.selection.mouse(s, m_event, s.now(), true);
    // An event may also enter the dirty suffix before the next frame.
    if (try s.checkSelection()) return true;
    switch (action) {
        .none => return false,
        .paint => {},
        .copy => try s.copySelection(s, &s.ui.selection),
        .scroll => {
            const p = s.ui.selection.port;
            moveTo(s, p.top, p.total -| p.height);
        },
    }
    return true;
}

pub fn measure(s: *View, a: A, width: u16, tick: i64) !usize {
    var total: usize = 0;
    const c = s.cellCtx(a, tick);
    regroup(s, s.ui.fold);
    cells.Bash.foldQueued(s.blocks.items, s.ui.fold);
    for (s.blocks.items) |*b| {
        // A /resume preview laid out off the TTY thread stops here when replaced.
        try s.io.checkCancel();
        try cells.layout(b, c, width, s.cwd.items);
        total += try cells.rows(b, c);
    }
    return total -| 1;
}

fn cancelLayout(s: *View) !void {
    s.ui.selection.clear();
    try s.showFeedback("Selection cancelled: layout changed");
}

pub fn paint(s: *View, a: A, win: v.Window, tick: i64) !void {
    try s.syncUi();
    s.ui.page_size = @max(win.height -| 1, 1);
    var p: Selection.Viewport = .{ .width = win.width, .y = @intCast(win.y_off), .height = win.height };
    // Measure at the width an overflowing transcript is painted at, so a long
    // one is laid out once. One within two screens is measured at the full
    // width too, which decides whether it fits; one column less at most
    // doubles the rows of wrapped text, so a longer one overflows either way.
    p.total = try measure(s, a, win.width - @intFromBool(win.width >= 4), tick);
    if (p.total <= 2 * @as(usize, win.height)) p.total = try measure(s, a, win.width, tick);
    p.reserved = p.overflow(); // freeze the decision across table fallback
    const w = theme.strip(win, 0, p.cols());
    const blocks = s.blocks.items;
    const c = s.cellCtx(a, tick);
    var total: usize = 0;
    for (blocks) |*b| {
        const old_preview = try a.dupe(u8, b.preview.items);
        try cells.layout(b, c, w.width, s.cwd.items);
        const h = try cells.rows(b, c);
        const old = b.published;
        const metrics = cells.anchorMetrics(b, c);
        if (s.ui.selection.touches(b.first_row, b.first_row + old.height) and
            (b.first_row != total or !std.meta.eql(old.metrics, metrics) or old.height != h)) try cancelLayout(s);
        if (b.kind == .bash and s.ui.selection.touches(total, total + 1) and !std.mem.eql(u8, old_preview, b.preview.items)) try cancelLayout(s);
        b.published = .{ .height = h, .metrics = metrics };
        b.first_row = total;
        total += h;
    }
    s.ui.laid_blocks = blocks.len;
    total -|= 1;
    p.total = total;
    const first = top(s, total, w.height);
    p.top = first;
    if ((s.ui.selection.port.cols() != p.cols() or s.ui.selection.port.y != p.y or s.ui.selection.port.height != p.height) and (s.ui.selection.range != null or s.ui.selection.press != null)) try cancelLayout(s);
    s.ui.selection.place(p);
    s.ui.hidden_rows = total -| first -| w.height;
    for (blocks) |*b| {
        const index = b.first_row;
        const count = b.published.height;
        if (index + count <= first) continue;
        if (index >= first + w.height) break;
        const start = first -| index;
        const stop = @min(count, first + w.height - index);
        for (start..stop) |j| try cells.paint(b, c, w, @intCast(index + j - first), j);
    }
}

/// The Ctrl+O viewer: the whole session with every cell expanded, between a
/// title bar and a key line like the other full-window views.
pub fn viewer(s: *View, a: A, win: v.Window) !void {
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    win.hideCursor();
    if (win.height < 4 or win.width == 0) {
        s.ui.selection = .{};
        return;
    }
    kit.header(pal, win, 0, "Transcript", &.{});
    kit.rule(pal, win, 1, pal.border, &.{});
    // Expanded until the viewer closes: selection and scrolling between frames
    // must see the rows painted here.
    s.ui.fold = .expanded;
    const body = win.child(.{ .y_off = 2, .height = win.height - 3 });
    if (s.ui.viewer_from == .home) home(s);
    try paint(s, a, body, s.now());
    if (s.ui.viewer_from == .page_up) {
        scroll(s, -@as(i64, @intCast(s.ui.page_size)));
        pal.canvas(body);
        try paint(s, a, body, s.now());
    }
    s.ui.viewer_from = .end;
    s.ui.selection.paint(pal, win, s);
    const y = win.height - 1;
    const where = if (s.ui.hidden_rows == 0) null else kit.hintsRight(pal, win, y, &.{ try a.print("↑ {d}L", .{s.ui.hidden_rows}), "End ↓" }, 2, .default);
    const keys = theme.strip(win, 0, if (where) |right| right - 2 else win.width);
    if (s.feedback.items.len != 0)
        _ = pal.write(keys, y, 0, try @import("render_text.zig").single(a, s.feedback.items), .{ .fg = pal.subtle })
    else {
        const all = [_][]const u8{ "ctrl+t thinking", "y copy", "Esc/q close", "ctrl+p logs" };
        // A narrow footer drops the last hint whole rather than cut it.
        const fit = if (1 + kit.hintWidth(&all) <= keys.width) all.len else all.len - 1;
        _ = kit.hints(pal, keys, y, 1, all[0..fit], .default);
    }
}

/// Lay out the /resume preview for a window `width` wide before it is shown,
/// so its first paint finds the rows ready.
pub fn prepare(s: *View, width: u16) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    s.ui.fold = .expanded;
    _ = try measure(s, ar.allocator(), width - @intFromBool(width >= 4), s.now());
}

/// The /resume preview: the whole transcript expanded, read only, in `win`.
pub fn previewInto(s: *View, a: A, win: v.Window) !void {
    s.ui.fold = .expanded;
    try paint(s, a, win, s.now());
}

/// Progress follow for main: the end of the transcript, folded as in the main
/// view, repainted live. The caller restores the view as for the viewer.
pub fn followTail(s: *View, a: A, win: v.Window) !void {
    s.ui.fold = .committed;
    s.end();
    try paint(s, a, win, s.now());
}
