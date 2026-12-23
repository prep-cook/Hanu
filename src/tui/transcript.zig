//! Commit inline cells once; measure, anchor and paint transcript viewports.

const std = @import("std");
const v = @import("vaxis");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const cells = @import("cells.zig");
const Block = cells.Block;
const A = std.mem.Allocator;
const View = @import("view.zig");
const Viewport = @import("viewport.zig");
const Anchor = Viewport.Anchor;
const Find = @import("panel/find.zig");
const text_viewer = @import("panel/text_viewer.zig");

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
        // Publication precedes the answer, which can replace a partial stream.
        .assistant => !b.staged and (s.status != .working or s.streams.sealed_assistant != i),
        .thought => !b.staged,
        .bash => (b.finished() or b.state == .not_started) and !b.group.open,
        else => true,
    };
}

/// Paint the next rows ready to commit into `win`, from its top and at most
/// its height, and move the commit cursor past them. Returns the row count.
pub fn commitInto(s: *View, a: A, win: v.Window) !u16 {
    try s.syncUi();
    var c = s.cellCtx(&s.ui.chat, a, s.now());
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
    // A commit during Ctrl+Z borrows the row scratch, not the selection.
    if (s.ui.layout) |*old| old.wraps_valid = false;
    cells.Bash.foldGroups(s.blocks.items, s.status == .working, fold);
}

/// Keep the previous command only while it still belongs to this group.
fn holdHint(s: *View, tick: i64) ?i64 {
    const blocks = s.blocks.items;
    const held = &s.ui.hint_call;
    for (blocks) |*head| {
        const latest = head.group.hint orelse continue;
        if (held.serial == blocks[latest].serial) return null;
        if (tick - held.at < hint_ms) {
            for (head.group.start..latest) |i| {
                if (blocks[i].serial == held.serial and !blocks[i].dropped) {
                    head.group.hint = i;
                    return held.at + hint_ms;
                }
            }
        }
        held.* = .{ .serial = blocks[latest].serial, .at = tick };
        break;
    }
    return null;
}

/// Paint the newest uncommitted rows from the top, at the committed width.
pub fn liveCells(s: *View, a: A, win: v.Window, tick: i64) !u16 {
    if (win.height == 0 or win.width == 0) return 0;
    var c = s.cellCtx(&s.ui.chat, a, tick);
    c.fold = .live;
    regroup(s, .live);
    _ = holdHint(s, tick);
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
    var y: u16 = 0;
    if (above != 0) {
        const marker = try @import("turn_status.zig").counted(a, @import("i18n.zig").of(s.lang).chat.above, above);
        _ = kit.dim(s.palette(), w, y, 2, try a.print(kit.glyph.ellipsis ++ " {s}", .{marker}));
        y += 1;
    }
    var r: usize = 0;
    for (blocks, 0..) |*b, bi| {
        const n = try cells.rows(b, c);
        for (if (bi == 0) @min(s.ui.commit.row, n) else 0..n) |j| {
            defer r += 1;
            if (r < above) continue;
            if (j == 1 and b.group.hint != null) s.ui.command_visible = true;
            try cells.paint(b, c, w, y, j);
            y += 1;
        }
    }
    return shown;
}

pub fn visibleEnd(s: *const View, vp: *const Viewport) usize {
    const anchor = vp.anchor orelse return s.blocks.items.len;
    const p = vp.selection.port;
    if (!s.current(vp)) return @min(s.blocks.items.len, anchor.block + 1);
    return (s.blockAt(vp, @min(p.top + p.height, p.total) -| 1) orelse return 0) + 1;
}

pub fn visibleCall(s: *const View, vp: *const Viewport) ?usize {
    const end_block = visibleEnd(s, vp);
    var i = s.calls.items.len;
    while (i != 0) {
        i -= 1;
        if (s.calls.items[i] < end_block) return i;
    }
    return null;
}

pub fn scroll(s: *View, vp: *Viewport, step: i64) void {
    if (vp.find) |*f| f.moved();
    const p = &vp.selection.port;
    if (!ready(s, vp)) return;
    const bottom = p.total -| p.height;
    const limit = if (step < 0) @max(bottom, p.top) else bottom;
    p.top = @intCast(std.math.clamp(@as(i64, @intCast(p.top)) +| step, 0, @as(i64, @intCast(limit))));
    moveTo(s, vp, p.top, bottom);
}

pub fn navigate(s: *View, vp: *Viewport, cp: u21) void {
    if (vp.surface == .chat and cp == v.Key.end) return vp.end();
    if (!ready(s, vp)) return;
    if (cp == v.Key.home or cp == v.Key.end) if (vp.find) |*f| f.moved();
    const page = @max(vp.selection.port.height -| 1, 1);
    if (@import("list_cursor.zig").delta(cp, page)) |by| scroll(s, vp, by);
    if (cp == v.Key.home) vp.home();
    if (cp == v.Key.end) vp.end();
}

/// The match starting at `at`, else the nearest one in the same text.
fn nearest(b: *const Block, found: []const Find.Match, at: cells.Place) ?usize {
    var best: ?usize = null;
    var least: usize = std.math.maxInt(usize);
    for (found, 0..) |match, i| {
        const here = cells.placeOf(b, match.text);
        if (!cells.sameText(b, here, at)) continue;
        const gap = 2 * (@max(here.byte, at.byte) - @min(here.byte, at.byte)) + @intFromBool(here.part != at.part);
        if (gap < least) {
            least = gap;
            best = i;
        }
    }
    return best;
}

/// Bring a match on screen with some text above it, and all its rows if they
/// fit. An anchor, even at the end, holds it there while output arrives.
fn reveal(s: *View, vp: *Viewport, span: Selection.Range) void {
    const p = &vp.selection.port;
    const row = span.anchor.row;
    if (row < p.top or row >= p.top + p.height) p.top = @min(row -| p.height / 3, p.total -| p.height);
    p.top = @min(row, @max(p.top, span.focus.row + 1 -| p.height));
    moveTo(s, vp, p.top, p.total);
}

/// After a reflow, keep the current match current and on screen.
fn holdMatch(s: *View, vp: *Viewport) !void {
    const f = if (vp.find) |*f| f else return;
    const hit = if (f.hit) |*hit| hit else return;
    const b = for (s.blocks.items) |*b| {
        if (b.serial == hit.serial) break b;
    } else return;
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const found = try Find.matches(ar.allocator(), &f.prompt.query, s.rows(vp), b.first_row, b.first_row + b.published.height);
    const match = found[nearest(b, found, hit.at) orelse return];
    hit.at = cells.placeOf(b, match.text);
    reveal(s, vp, match.span);
}

/// Move to the next or previous match in reading order, past either end once.
pub fn seek(s: *View, vp: *Viewport, reverse: bool) !void {
    const f = &vp.find.?;
    const blocks = s.blocks.items;
    if (f.prompt.query.line.len == 0 or blocks.len == 0 or !ready(s, vp)) return;
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const p = vp.selection.port;
    var from = s.blockAt(vp, p.top) orelse 0;
    var hit: ?cells.Place = null;
    if (f.hit) |h| for (blocks, 0..) |*b, i| if (b.serial == h.serial) {
        from = i;
        hit = h.at;
        break;
    };
    // Visit the first cell again at the end, for the matches skipped there.
    for (0..blocks.len + 1) |step| {
        _ = ar.reset(.retain_capacity);
        const b = &blocks[(if (reverse) from + 2 * blocks.len - step else from + step) % blocks.len];
        const found = try Find.matches(ar.allocator(), &f.prompt.query, s.rows(vp), b.first_row, b.first_row + b.published.height);
        // The first match ahead going down, or one past it going up.
        var edge: usize = if (reverse) found.len else 0;
        if (step == 0) {
            edge = 0;
            if (if (hit) |at| nearest(b, found, at) else null) |nth| edge = nth + @intFromBool(!reverse) else {
                while (edge < found.len and found[edge].span.anchor.row < p.top) edge += 1;
            }
        }
        if (found.len == 0 or if (reverse) edge == 0 else edge >= found.len) continue;
        const match = found[if (reverse) @min(edge, found.len) - 1 else edge];
        f.hit = .{ .serial = b.serial, .at = cells.placeOf(b, match.text) };
        f.status = if (if (reverse) step > from else from + step >= blocks.len) .wrapped else .found;
        return reveal(s, vp, match.span);
    }
    f.moved();
    f.status = .missing;
}

/// Mark the matches on screen. A current match that is no longer there is dropped.
fn highlight(s: *View, vp: *Viewport, a: A, win: v.Window) !void {
    const f = if (vp.find) |*f| f else return;
    const p = vp.selection.port;
    if (f.prompt.query.line.len == 0) return;
    const pal = s.palette();
    // Rows a match joins hold at least a byte each, so one that reaches the
    // viewport starts and ends within this many rows of it.
    const reach = f.prompt.query.line.len;
    var current: ?Selection.Range = null;
    for (s.blocks.items[s.blockAt(vp, p.top) orelse return ..]) |*b| {
        if (b.first_row >= p.top + p.height) break;
        const first = @max(b.first_row, p.top -| reach);
        const stop = @min(b.first_row + b.published.height, p.top + p.height + reach);
        for (try Find.matches(a, &f.prompt.query, s.rows(vp), first, stop)) |match| {
            const shown = match.span.focus.row >= p.top and match.span.anchor.row < p.top + p.height;
            if (f.hit) |h| if (shown and h.serial == b.serial and std.meta.eql(h.at, cells.placeOf(b, match.text))) {
                current = match.span;
            };
            p.mark(win, s.rows(vp), match.span, pal.tool_bg, pal.focus);
        }
    }
    if (current) |span| p.mark(win, s.rows(vp), span, pal.tool_bg, pal.warning) else if (f.hit != null) f.moved();
}

pub fn atOffset(s: *const View, vp: *const Viewport, b: *const Block, p: Anchor) usize {
    const span = cells.anchorSpan(b, s.palette(), vp.fold, .{ .file = p.file orelse 0 });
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

pub fn rowAnchor(s: *const View, vp: *const Viewport, b: *const Block, i: usize, row: usize) Anchor {
    const span = cells.anchorSpan(b, s.palette(), vp.fold, .{ .row = row });
    const rows = span.text;
    const start = span.start + span.header;
    if (row < start or rows.len == 0) return .{ .block = i, .file = span.file, .subrow = row - span.start, .on_command = b.kind == .bash and row == 0 };
    const r = row - start;
    if (r >= rows.len) return .{ .block = i, .file = span.file, .after_text = true, .subrow = r - rows.len };
    var first = r;
    while (first > 0 and rows[first - 1].start == rows[r].start) first -= 1;
    return .{ .block = i, .file = span.file, .byte = rows[r].start, .subrow = r - first };
}

fn top(s: *View, vp: *Viewport, total: usize, h: u16) usize {
    const bottom = total -| h;
    const anchor = vp.anchor orelse return bottom;
    if (total == 0 or anchor.block >= s.blocks.items.len) {
        vp.end();
        return bottom;
    }
    const b = &s.blocks.items[anchor.block];
    const pos = b.first_row + atOffset(s, vp, b, anchor);
    // A taller viewport shows the end rather than rows past it.
    const limit = if (vp.selection.port.height != 0 and h > vp.selection.port.height) bottom else total - 1;
    if (pos <= limit) return pos;
    moveTo(s, vp, limit, bottom);
    return limit;
}

pub fn pin(s: *View, vp: *Viewport) void {
    if (vp.anchor == null and s.matchesLayout(vp)) moveTo(s, vp, vp.selection.port.top, std.math.maxInt(usize));
}

fn moveTo(s: *View, vp: *Viewport, offset: usize, bottom: usize) void {
    if (offset == bottom) {
        vp.anchor = null;
        return;
    }
    const i = s.blockAt(vp, offset) orelse return;
    const b = &s.blocks.items[i];
    vp.anchor = rowAnchor(s, vp, b, i, offset - b.first_row);
    vp.anchor.?.serial = b.serial;
}

/// Open or close a group of the last measured rows in place: the one `serial`
/// heads, else the focused one, else the last on screen. False without one.
pub fn toggleGroup(s: *View, vp: *Viewport, serial: ?usize) bool {
    if (!ready(s, vp)) return false;
    const p = vp.selection.port;
    const blocks = s.blocks.items;
    var found: ?usize = null;
    for (blocks, 0..) |*b, i| {
        if (b.group.role != .head) continue;
        const last = &blocks[i + b.group.len - 1];
        if (b.first_row >= p.top + p.height or last.first_row + last.published.height <= p.top) continue;
        if (b.serial == serial orelse vp.focus) {
            found = i;
            break;
        }
        if (serial == null) found = i;
    }
    const i = found orelse return false;
    const b = &blocks[i];
    // Only rows below the header move, unless it is above the viewport.
    if (b.first_row < p.top) {
        vp.anchor = .{ .block = i, .serial = b.serial };
    } else moveTo(s, vp, p.top, p.total);
    vp.focus = b.serial;
    b.opened = !b.opened;
    s.invalidate(i);
    return true;
}

pub fn mouse(s: *View, vp: *Viewport, m_event: @import("decoder.zig").Mouse) !bool {
    if (!s.current(vp) or vp.selection.port.height == 0) return false;
    // Hit-test the last painted rows. Remeasuring a growing tail here would
    // move different text under the pointer before the next paint.
    const prior = vp.selection.port.top;
    if (m_event.kind == .press) {
        const i = s.blockAt(vp, prior + (m_event.row -| vp.selection.port.y));
        const serial = if (i) |n| s.blocks.items[n].serial else 0;
        // Another cell took the place of the one clicked last.
        if (serial != vp.clicked) vp.selection.click = null;
        vp.clicked = serial;
    }
    const action = vp.selection.mouse(s.rows(vp), m_event, s.now(), true);
    if (s.selectionChanged(vp)) {
        vp.selection.port.top = prior;
        vp.selection.clear();
        try s.showFeedback(s.words().selection_changed);
        return true;
    }
    switch (action) {
        .none => return false,
        .paint => {},
        .copy => try copy(s, vp),
        .scroll => {
            if (vp.find) |*f| f.moved();
            const p = vp.selection.port;
            moveTo(s, vp, p.top, p.total -| p.height);
        },
    }
    return true;
}

fn measure(s: *View, vp: *Viewport, a: A, width: u16, tick: i64) !usize {
    var total: usize = 0;
    const c = s.cellCtx(vp, a, tick);
    for (s.blocks.items) |*b| {
        // A /resume preview laid out off the TTY thread stops here when replaced.
        try s.io.checkCancel();
        try cells.layout(b, c, width, s.cwd.items);
        total += try cells.rows(b, c);
    }
    return total;
}

/// Normally the viewport omits the final separator. Keep it after an open
/// group so the first answer line can replace it without scrolling the count.
fn trailingGap(blocks: []const Block, vp: *const Viewport, height: u16) usize {
    if (vp.surface != .chat or height < 3) return 1;
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        const b = &blocks[i];
        if (b.hidden or b.dropped or b.group.role == .hidden) continue;
        if (b.group.last and blocks[b.group.start].group.open) return 0;
        break;
    }
    return 1;
}

fn cancelLayout(s: *View, vp: *Viewport) !void {
    vp.selection.clear();
    try s.showFeedback(s.words().layout_changed);
}

/// Chat at its end follows output. Under a selection it stays put until output
/// arrives: the copy notice takes a row and must not move the text.
fn follow(vp: *const Viewport, p: *Selection.Viewport, prior: Selection.Viewport, tick: i64) void {
    if (vp.surface != .chat or vp.anchor != null) return;
    const bottom = p.total -| p.height;
    p.top = if (vp.selection.holds(tick) and prior.total == p.total) @min(prior.top, bottom) else bottom;
}

fn layout(s: *View, vp: *Viewport, a: A, width: u16, height: u16, y: u16, tick: i64) !void {
    const same = s.matchesLayout(vp);
    if (s.ui.layout) |old| {
        if (old.key.surface != vp.surface) {
            s.forgetLayout();
        } else if (!same) vp.selection.clear();
    }
    // Never expose a partial measurement on cancellation or allocation failure.
    s.ui.layout = null;
    var p: Selection.Viewport = .{ .width = width, .y = y, .height = height };
    regroup(s, vp.fold);
    if (vp.surface == .chat) cells.Bash.openGroups(s.blocks.items);
    cells.Bash.foldQueued(s.blocks.items, vp.fold);
    const until = if (vp.surface == .chat) holdHint(s, tick) else null;
    // Measure at the width an overflowing transcript is painted at, so a long
    // one is laid out once. One within two screens is measured at the full
    // width too, which decides whether it fits; one column less at most
    // doubles the rows of wrapped text, so a longer one overflows either way.
    const gap = trailingGap(s.blocks.items, vp, height);
    p.total = try measure(s, vp, a, width - @intFromBool(width >= 4), tick) -| gap;
    if (p.total <= 2 * @as(usize, height)) p.total = try measure(s, vp, a, width, tick) -| gap;
    p.reserved = p.overflow(); // freeze the decision across table fallback

    const blocks = s.blocks.items;
    const c = s.cellCtx(vp, a, tick);
    var total: usize = 0;
    for (blocks) |*b| {
        const command = same and b.kind == .bash and vp.selection.touches(total, total + 1);
        const old_preview = if (command) try a.dupe(u8, b.preview.items) else "";
        try cells.layout(b, c, p.cols(), s.cwd.items);
        const h = try cells.rows(b, c);
        const old = b.published;
        const metrics = cells.anchorMetrics(b, c);
        if (same and vp.selection.touches(b.first_row, b.first_row + old.height) and
            (b.first_row != total or !std.meta.eql(old.metrics, metrics) or old.height != h)) try cancelLayout(s, vp);
        if (command and !std.mem.eql(u8, old_preview, b.preview.items)) try cancelLayout(s, vp);
        b.published = .{ .height = h, .metrics = metrics };
        b.first_row = total;
        total += h;
    }
    vp.laid_blocks = blocks.len;
    total -|= gap;
    p.total = total;
    p.top = top(s, vp, total, height);
    follow(vp, &p, vp.selection.port, tick);
    // Row numbers survive a change of height, which chat sees with every notice.
    if (vp.surface == .chat) vp.selection.port.height = height;
    if ((vp.selection.port.cols() != p.cols() or vp.selection.port.y != p.y or vp.selection.port.height != p.height) and (vp.selection.range != null or vp.selection.press != null)) {
        // Copied text needs no notice when its highlight goes.
        if (vp.surface == .chat and vp.selection.press == null) vp.selection.clear() else try cancelLayout(s, vp);
    }
    const reflowed = !same or vp.selection.port.cols() != p.cols() or vp.selection.port.height != height;
    vp.selection.place(p);
    s.ui.layout = .{ .key = vp.key(p.cols()), .count = blocks.len, .hint_until = until };
    if (reflowed) try holdMatch(s, vp);
}

pub fn ready(s: *const View, vp: *const Viewport) bool {
    return vp.selection.port.height != 0 and s.current(vp) and vp.laid_blocks == s.blocks.items.len and s.ui.layout.?.count == vp.laid_blocks;
}

pub fn copy(s: *View, vp: *Viewport) !void {
    if (!s.current(vp)) return;
    try s.copySelection(s.rows(vp), &vp.selection);
}

pub fn paint(s: *View, vp: *Viewport, a: A, win: v.Window, tick: i64) !void {
    try s.syncUi();
    try layout(s, vp, a, win.width, win.height, @intCast(win.y_off), tick);
    try visible(s, vp, a, win, tick);
}

/// A held command can expire between reports. Ctrl+B only changes the status row.
pub fn prepareChat(s: *View, a: A, width: u16, height: u16, tick: i64) !void {
    try s.syncUi();
    const vp = &s.ui.chat;
    const p = &vp.selection.port;
    // Invalidate hidden rows but keep the last visible height for top().
    if (height == 0) return s.forgetLayout();
    if (ready(s, vp) and p.width == width and p.height == height) {
        const last = s.ui.layout.?;
        if (last.hint_until == null or tick < last.hint_until.?) return follow(vp, p, p.*, tick);
    }
    try layout(s, vp, a, width, height, 0, tick);
}

pub fn chat(s: *View, a: A, win: v.Window, tick: i64) !void {
    const vp = &s.ui.chat;
    try prepareChat(s, a, win.width, win.height, tick);
    if (win.height == 0) return;
    try visible(s, vp, a, win, tick);
    vp.selection.paint(s.palette(), win, s.rows(vp));
}

fn visible(s: *View, vp: *Viewport, a: A, win: v.Window, tick: i64) !void {
    const first = vp.selection.port.top;
    const w = theme.strip(win, 0, vp.selection.port.cols());
    const blocks = s.blocks.items;
    const c = s.cellCtx(vp, a, tick);
    const start_block = s.blockAt(vp, first) orelse return;
    for (blocks[start_block..]) |*b| {
        const index = b.first_row;
        const count = b.published.height;
        if (index + count <= first) continue;
        if (index >= first + w.height) break;
        const start = first -| index;
        const stop = @min(count, first + w.height - index);
        if (vp.surface == .chat and b.group.hint != null and start <= 1 and stop > 1) s.ui.command_visible = true;
        for (start..stop) |j| try cells.paint(b, c, w, @intCast(index + j - first), j);
    }
}

/// Both the viewer and the session preview use three rows outside the body.
pub fn bodyHeight(rows: u16) u16 {
    return rows -| 3;
}

/// The Ctrl+O viewer: the whole session with every cell expanded, between a
/// title bar and a key line like the other full-window views.
pub fn viewer(s: *View, vp: *Viewport, a: A, win: v.Window) !void {
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    win.hideCursor();
    if (win.height < 4 or win.width == 0) return s.forgetLayout();
    const words = &@import("i18n.zig").of(s.lang).viewer;
    kit.header(pal, win, 0, words.transcript_title, &.{});
    kit.rule(pal, win, 1, pal.border, &.{});
    // Expanded until the viewer closes: selection and scrolling between frames
    // must see the rows painted here.
    vp.fold = .expanded;
    const body = win.child(.{ .y_off = 2, .height = bodyHeight(win.height) });
    try paint(s, vp, a, body, s.now());
    try highlight(s, vp, a, win);
    vp.selection.paint(pal, win, s.rows(vp));
    const y = win.height - 1;
    const p = vp.selection.port;
    const hidden = p.total -| p.top -| p.height;
    if (vp.find) |*find| if (find.prompt.input) |*q| {
        var f = kit.Footer.init(pal, win, y, s.ui.hits, v.Key.escape, words.cancel);
        return text_viewer.prompt(a, &f, words, q.line.text(), words.enter_find);
    };
    var f = kit.Footer.init(pal, win, y, s.ui.hits, 'q', words.close);
    if (s.feedback.items.len != 0) return text_viewer.message(a, &f, s.feedback.items);
    if (vp.find) |*find| {
        if (find.status.text(words)) |state| {
            f.add(null, state);
            f.add(null, try kit.cut(a, try a.print("/{s}", .{try @import("render_text.zig").single(a, find.prompt.query.line.text())}), @min(24, win.width / 4)));
        }
        if (find.prompt.query.line.len != 0) {
            f.key('n', words.next);
            f.key('N', words.prev);
        }
        f.key('/', words.find);
        return f.navigation();
    }
    if (hidden != 0) {
        const count = try a.print("↑ {d}L", .{hidden});
        if (kit.hintWidth(&.{ count, "End ↓" }) <= f.end -| f.x) f.key(v.Key.end, count);
        f.key(v.Key.end, "End ↓");
    }
    f.add(.{ .codepoint = 't', .mods = .{ .ctrl = true } }, words.thinking);
    f.key('y', words.copy);
    f.add(.{ .codepoint = 'p', .mods = .{ .ctrl = true } }, words.logs);
    if (hidden == 0) return f.navigation();
    f.arrows();
    f.pages();
    f.key(v.Key.home, "Home");
}

/// Lay out the /resume preview for a window `width` wide before it is shown,
/// so its first paint finds the rows ready.
pub fn prepare(s: *View, vp: *Viewport, width: u16) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    s.forgetLayout();
    vp.fold = .expanded;
    regroup(s, vp.fold);
    cells.Bash.foldQueued(s.blocks.items, vp.fold);
    _ = try measure(s, vp, ar.allocator(), width - @intFromBool(width >= 4), s.now());
}

/// The /resume preview: the whole transcript expanded, read only, in `win`.
pub fn previewInto(s: *View, vp: *Viewport, a: A, win: v.Window) !void {
    vp.fold = .expanded;
    try paint(s, vp, a, win, s.now());
}

/// Progress follow for main: the end of the transcript, folded as in the main
/// view, repainted live without moving the other viewports.
pub fn followTail(s: *View, vp: *Viewport, a: A, win: v.Window) !void {
    vp.fold = .committed;
    vp.end();
    try paint(s, vp, a, win, s.now());
}
