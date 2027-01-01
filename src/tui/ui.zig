//! The one style and component set of the TUI. Every status or structure
//! glyph is defined here once, and every surface draws its rules, hints,
//! headers, selected rows and columns through these pieces in the palette's
//! own roles. Markdown and media keep their content characters (table
//! borders, bullets, half blocks); theme.zig keeps the palette primitives.

const std = @import("std");
const v = @import("vaxis");
const theme = @import("theme.zig");
const Palette = theme.Palette;

pub const glyph = struct {
    pub const back = "←";
    pub const prompt = "❯";
    pub const effort = "◐";
    pub const assistant = "◆";
    pub const call = "●";
    pub const queued = "○";
    pub const elbow = "⎿";
    pub const task = "▸";
    pub const warn = "▲";
    /// Unfinished: a folded thought.
    pub const thought = "◇";
    pub const ok = "✓";
    /// The empty heat-map cell and separator dot.
    pub const pending = "·";
    pub const axis = "┼";
    pub const tick = "┤";
    pub const bottom_right = "╯";
    pub const top_left = "╭";
    pub const top_right = "╮";
    pub const bottom_left = "╰";
    pub const heat = [_][]const u8{ pending, "░", "▒", "▓", "█" };
    /// One cell of a progress bar.
    pub const bar = "━";
    /// The thought rail and the queued inputs above the newest one.
    pub const gutter = "│";
    /// The newest queued input, the one Alt+Up edits.
    pub const newest = "›";
    pub const previous = "‹";
    /// The composer scrolled past its first row.
    pub const more = "⋮";
    pub const ellipsis = theme.ellipsis;
    /// Deleted lines in a file's `+3 −1` counts.
    pub const minus = "−";
    pub const sep = " · ";
    pub const rule = "─";
    /// The top edge of a bottom panel on the primary screen, as /resume.
    pub const edge = "▔";
    pub const scrollbar = "▕";
    /// The search line of a picker.
    pub const search = "⌕";
    /// The selected row of every list: pickers, the `/` popup, Ctrl+R matches.
    pub const select = prompt;
    /// A full bowl: the turn has ended.
    pub const served = "◒";
    /// The working mark without motion.
    pub const still = "≋";
    /// Rising steam.
    pub const spinner = [_][]const u8{ "∼", "≈", "≋", "≈" };
};

pub const frame_ms = 150;

/// The working spinner frame at `ms`.
pub fn spin(ms: i64) []const u8 {
    return glyph.spinner[@intCast(@mod(@divFloor(ms, frame_ms), glyph.spinner.len))];
}

/// Outcome of a unit of work, for calls now and a progress list later.
pub const Status = enum { pending, running, done, failed, cancelled, unknown };

pub const Mark = struct { glyph: []const u8, color: v.Color };

pub fn mark(pal: *const Palette, s: Status) Mark {
    return switch (s) {
        .pending => .{ .glyph = glyph.queued, .color = pal.muted },
        .running => .{ .glyph = glyph.call, .color = pal.warning },
        .done => .{ .glyph = glyph.call, .color = pal.success },
        .failed => .{ .glyph = glyph.call, .color = pal.@"error" },
        .cancelled => .{ .glyph = glyph.call, .color = pal.muted },
        .unknown => .{ .glyph = glyph.warn, .color = pal.@"error" },
    };
}

/// Secondary text in muted. Returns the end column.
pub fn dim(pal: *const Palette, w: v.Window, y: u16, x: u16, text: []const u8) u16 {
    return pal.write(w, y, x, text, .{ .fg = pal.muted });
}

/// The separator between parts of one line, in muted.
pub fn separator(pal: *const Palette, w: v.Window, y: u16, x: u16, bg: v.Color) u16 {
    return pal.write(w, y, x, glyph.sep, .{ .fg = pal.muted, .bg = bg });
}

pub fn paneDivider(pal: *const Palette, gap: v.Window) void {
    pal.canvas(gap);
    for (0..gap.height) |y| _ = pal.write(gap, @intCast(y), 0, glyph.gutter, .{ .fg = pal.border });
}

/// A full-width rule, with an optional key hint flush right on it.
pub fn rule(pal: *const Palette, w: v.Window, y: u16, color: v.Color, hint: []const []const u8) void {
    pal.fill(w, y, 0, w.width, glyph.rule, .{ .fg = color });
    if (hintsRight(pal, w, y, hint, 4, .default)) |x| _ = pal.write(w, y, x - 1, " ", .{});
}

/// The top edge of a bottom panel on the primary screen: `▔` across the width.
pub fn panelEdge(pal: *const Palette, w: v.Window, y: u16, color: v.Color) void {
    pal.fill(w, y, 0, w.width, glyph.edge, .{ .fg = color });
}

/// A rule with `label` centred on it.
pub fn divider(pal: *const Palette, w: v.Window, y: u16, label: []const u8, line: v.Color, text: v.Color) void {
    const x = (w.width -| theme.width(label)) / 2;
    pal.fill(w, y, 0, x -| 1, glyph.rule, .{ .fg = line });
    const edge = pal.write(w, y, x, label, .{ .fg = text });
    pal.fill(w, y, edge +| 1, w.width, glyph.rule, .{ .fg = line });
}

/// Right-aligned text that ends on the window's last column. Returns its
/// first column, or null and paints nothing when it would start before `min_x`.
pub fn flushRight(pal: *const Palette, w: v.Window, y: u16, text: []const u8, st: v.Style, min_x: u16) ?u16 {
    const n = theme.width(text);
    if (text.len == 0 or n > w.width or w.width - n < min_x) return null;
    _ = pal.write(w, y, w.width - n, text, st);
    return w.width - n;
}

/// Columns `items` take as one hint line.
pub fn hintWidth(items: []const []const u8) u16 {
    var n: u16 = 0;
    for (items, 0..) |item, i| n +|= theme.width(item) +| if (i == 0) 0 else theme.width(glyph.sep);
    return n;
}

/// A key-hint line: "key action" pairs joined by the separator, in subtle.
pub fn hints(pal: *const Palette, w: v.Window, y: u16, x: u16, items: []const []const u8, bg: v.Color) u16 {
    const st: v.Style = .{ .fg = pal.subtle, .bg = bg };
    var end = x;
    for (items, 0..) |item, i| {
        if (i != 0) end = pal.write(w, y, end, glyph.sep, st);
        end = pal.write(w, y, end, item, st);
    }
    return end;
}

/// Key hints flush right, dropping trailing pairs until they fit after
/// `min_x`. Returns the first column, or null when not even one fits.
pub fn hintsRight(pal: *const Palette, w: v.Window, y: u16, items: []const []const u8, min_x: u16, bg: v.Color) ?u16 {
    var n = items.len;
    while (n > 0) : (n -= 1) {
        const size = hintWidth(items[0..n]);
        if (size > w.width or w.width - size < min_x) continue;
        _ = hints(pal, w, y, w.width - size, items[0..n], bg);
        return w.width - size;
    }
    return null;
}

/// The rows `items` take as wrapped hints from column `x` in `width` columns.
pub fn hintRows(items: []const []const u8, x: u16, width: u16) u16 {
    return wrapped(null, undefined, 0, x, items, width, null);
}

/// Wrap whole hint pairs, recording each position for hit testing.
pub fn wrapHintsAt(pal: *const Palette, w: v.Window, y: u16, x: u16, items: []const []const u8, width: u16, at: [][2]u16) u16 {
    return wrapped(pal, w, y, x, items, width, at);
}

fn wrapped(pal: ?*const Palette, w: v.Window, y: u16, x: u16, items: []const []const u8, width: u16, at: ?[][2]u16) u16 {
    if (items.len == 0) return 0;
    const sep = theme.width(glyph.sep);
    var rows: u16 = 1;
    var end = x;
    for (items, 0..) |item, i| {
        const n = theme.width(item);
        if (i != 0) {
            if (end +| sep +| n > width) {
                rows += 1;
                end = x;
            } else {
                if (pal) |p| _ = p.write(w, y + rows - 1, end, glyph.sep, .{ .fg = p.subtle });
                end +|= sep;
            }
        }
        const row_y = y + rows - 1;
        if (at) |a| a[i] = .{ end, row_y };
        if (pal) |p| _ = p.write(w, row_y, end, item, .{ .fg = p.subtle });
        end +|= n;
    }
    return rows;
}

/// `text` within `cols`, ending in `…` when cut, never inside a grapheme.
pub fn cut(a: std.mem.Allocator, text: []const u8, cols: u16) ![]const u8 {
    if (theme.width(text) <= cols) return text;
    if (cols == 0) return "";
    var used: u16 = 0;
    var end: usize = 0;
    var it = v.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const n = v.gwidth.gwidth(g.bytes(text), .unicode);
        if (used +| n > cols - 1) break;
        used += n;
        end = g.start + g.len;
    }
    return std.mem.concat(a, u8, &.{ text[0..end], glyph.ellipsis });
}

/// The end of `text` that fits `cols` columns, an ellipsis first when cut.
pub fn tail(a: std.mem.Allocator, text: []const u8, cols: u16) ![]const u8 {
    var total = theme.width(text);
    if (total <= cols) return text;
    var it = v.unicode.graphemeIterator(text);
    var from: usize = text.len;
    while (it.next()) |g| {
        if (total + 1 <= cols) {
            from = g.start;
            break;
        }
        total -|= v.gwidth.gwidth(g.bytes(text), .unicode);
    }
    return a.print("{s}{s}", .{ glyph.ellipsis, text[from..] });
}

/// The one header bar: an overlay_bg bar, the title in accent bold from
/// column 1, and an optional key hint flush right. The Ctrl+O viewer and the
/// Ctrl+R panel; full-window panels use `panelHeader`.
pub fn header(pal: *const Palette, w: v.Window, y: u16, title: []const u8, hint: []const []const u8) void {
    pal.bar(w, y, pal.overlay_bg);
    const end = pal.write(w, y, 1, title, .{ .fg = pal.accent, .bg = pal.overlay_bg, .bold = true });
    _ = hintsRight(pal, w, y, hint, end + 2, pal.overlay_bg);
}

/// `header` for a full-window panel: the bar spans the window, the title
/// starts and the hint ends at the panel's margins.
pub fn panelHeader(pal: *const Palette, w: v.Window, y: u16, title: []const u8, hint: []const []const u8) void {
    pal.bar(w, y, pal.overlay_bg);
    const end = pal.write(w, y, lead(w.width), title, .{ .fg = pal.accent, .bg = pal.overlay_bg, .bold = true });
    _ = hintsRight(pal, panel(w), y, hint, end + 2, pal.overlay_bg);
}

/// A panel header whose title is followed by a name in text and facts in subtle.
pub fn headerFacts(pal: *const Palette, w: v.Window, y: u16, title: []const u8, name: []const u8, facts: []const u8, hint: []const []const u8) void {
    pal.bar(w, y, pal.overlay_bg);
    const inner = panel(w);
    var end = pal.write(w, y, lead(w.width), title, .{ .fg = pal.accent, .bg = pal.overlay_bg, .bold = true });
    const right = hintsRight(pal, inner, y, hint, end + 2, pal.overlay_bg) orelse inner.width + 2;
    const room = w.child(.{ .width = right -| 2 });
    if (name.len != 0) end = pal.write(room, y, end + 2, name, .{ .fg = pal.text, .bg = pal.overlay_bg });
    if (facts.len != 0) _ = pal.write(room, y, end + 2, facts, .{ .fg = pal.subtle, .bg = pal.overlay_bg });
}

/// Where list items start, right of the selection marker in column 0.
pub const item_x = 2;

/// Full-window panels keep their text this many columns from both window
/// edges: a list's selection marker sits in the left margin, the scrollbar
/// in the right one. Text starts at `item_x` in a list and at the margin
/// elsewhere, so both start in the same column.
pub const margin = item_x;

/// The margin a panel `width` columns wide keeps: none below 20 columns.
pub fn marginAt(width: u16) u16 {
    return if (width >= 20) margin else 0;
}

/// Where a panel's footer and other lines of plain text start.
pub fn lead(width: u16) u16 {
    return @max(1, marginAt(width));
}

/// A full-window panel up to its right margin. Rows, selection bars and
/// right-aligned columns end at its last column.
pub fn panel(w: v.Window) v.Window {
    return w.child(.{ .width = w.width - marginAt(w.width) });
}

/// `panel` for a bottom panel on the primary screen, such as /resume. It
/// also keeps off the last column when narrow, so no row autowraps.
pub fn bottomPanel(w: v.Window) v.Window {
    return w.child(.{ .width = w.width -| @max(1, marginAt(w.width)) });
}

const Hit = @import("hit.zig");

/// A key hint and what a click on it runs. Without a key or a target it is only text.
pub const Hint = struct { text: []const u8, key: v.Key = .{ .codepoint = 0 }, target: Hit.Target = .{} };

pub fn ctrl(cp: u21) v.Key {
    return .{ .codepoint = cp, .mods = .{ .ctrl = true } };
}

/// `hintsRight`, recording each hint it paints.
pub fn keysRight(pal: *const Palette, w: v.Window, y: u16, hits: ?*Hit.Map, items: []const Hint, min_x: u16, bg: v.Color) ?u16 {
    var storage: [4][]const u8 = undefined;
    for (items, storage[0..items.len]) |item, *text| text.* = item.text;
    const left = hintsRight(pal, w, y, storage[0..items.len], min_x, bg) orelse return null;
    var x = left;
    for (items) |item| {
        if (x >= w.width) break;
        const end = x + theme.width(item.text);
        if (item.key.codepoint != 0 or item.target.control != .key) if (hits) |map| map.add(w, y, x, end, item.key, item.target);
        x = end + theme.width(glyph.sep);
    }
    return left;
}

/// Reserve the exit first. Callers add the remaining labels in priority order.
pub const Footer = struct {
    pal: *const Palette,
    room: v.Window,
    y: u16,
    x: u16,
    end: u16,
    hits: ?*Hit.Map,
    started: bool = false,
    target: Hit.Target = .{},

    pub fn init(pal: *const Palette, w: v.Window, y: u16, hits: ?*Hit.Map, cp: u21, label: []const u8) Footer {
        return initTarget(pal, w, y, hits, .{}, cp, label);
    }

    pub fn line(pal: *const Palette, w: v.Window, y: u16, hits: ?*Hit.Map, target: Hit.Target) Footer {
        const room = panel(w);
        return .{ .pal = pal, .room = room, .y = y, .x = lead(w.width), .end = room.width, .hits = hits, .target = target };
    }

    pub fn initTarget(pal: *const Palette, w: v.Window, y: u16, hits: ?*Hit.Map, target: Hit.Target, cp: u21, label: []const u8) Footer {
        var f = line(pal, w, y, hits, target);
        const room = f.room;
        const text = if (theme.width(label) <= room.width) label else if (cp == 'q') "q" else "Esc";
        const n = theme.width(text);
        if (n <= room.width) {
            const left = room.width - n;
            f.write(left, text, .{ .codepoint = cp });
            f.end = left -| 2;
        }
        return f;
    }

    fn sepWidth(f: *const Footer) u16 {
        return if (f.started) theme.width(glyph.sep) else 0;
    }

    fn write(f: *Footer, x: u16, text: []const u8, binding: ?v.Key) void {
        const right = f.pal.write(f.room, f.y, x, text, .{ .fg = f.pal.subtle });
        if (binding) |k| if (f.hits) |hits| hits.add(f.room, f.y, x, right, k, f.target);
    }

    pub fn add(f: *Footer, binding: ?v.Key, text: []const u8) void {
        const start = f.x +| f.sepWidth();
        const width = theme.width(text);
        if (width == 0 or width > f.end -| start) return;
        if (f.started) f.write(f.x, glyph.sep, null);
        f.write(start, text, binding);
        f.x = start + width;
        f.started = true;
    }

    pub fn key(f: *Footer, cp: u21, text: []const u8) void {
        f.add(.{ .codepoint = cp }, text);
    }

    pub const Span = struct { start: u16, end: ?u16 = null, cp: u21, ctrl: bool = false };

    /// The caller supplies the cell ranges of the keycaps. Fit the whole
    /// translated hint first. Delimiters between actions stay inert.
    pub fn group(f: *Footer, label: []const u8, spans: []const Span) void {
        const before = f.x;
        f.add(null, label);
        if (f.x == before) return;
        const start = f.x - theme.width(label);
        if (f.hits) |hits| for (spans) |span| {
            hits.add(f.room, f.y, start + span.start, if (span.end) |end| start + end else f.x, .{ .codepoint = span.cp, .mods = .{ .ctrl = span.ctrl } }, f.target);
        };
    }

    // All locales share these key prefixes: Tab/←/→, [ ] and ↑/↓.
    pub fn tabHint(f: *Footer, text: []const u8) void {
        f.group(text, &.{ .{ .start = 0, .end = 3, .cp = v.Key.tab }, .{ .start = 4, .end = 5, .cp = v.Key.left }, .{ .start = 6, .cp = v.Key.right } });
    }

    pub fn brackets(f: *Footer, text: []const u8) void {
        f.group(text, &.{ .{ .start = 0, .end = 1, .cp = '[' }, .{ .start = 2, .cp = ']' } });
    }

    pub fn vertical(f: *Footer, text: []const u8) void {
        f.group(text, &.{ .{ .start = 0, .end = 1, .cp = v.Key.up }, .{ .start = 2, .cp = v.Key.down } });
    }

    /// Fit the label with the first digit. Only the digits are targets.
    pub fn jump(f: *Footer, label: []const u8, targets: []const Hit.Target) void {
        if (targets.len == 0 or f.sepWidth() + theme.width(label) + 2 > f.end -| f.x) return;
        f.add(null, label);
        for (targets, 0..) |target, i| {
            if (f.end -| f.x < 2) break;
            f.target = target;
            const digit = "123456789"[i..][0..1];
            f.write(f.x + 1, digit, .{ .codepoint = digit[0] });
            f.x += 2;
        }
    }

    /// Opposite directions fit as a pair but the slash is not a target.
    fn pair(f: *Footer, first: u21, a: []const u8, second: u21, b: []const u8) void {
        const n = theme.width(a) + 1 + theme.width(b);
        if (n + f.sepWidth() > f.end -| f.x) return;
        f.key(first, a);
        f.write(f.x, "/", null);
        f.x += 1;
        f.write(f.x, b, .{ .codepoint = second });
        f.x += theme.width(b);
    }

    pub fn arrows(f: *Footer) void {
        f.pair(v.Key.up, "↑", v.Key.down, "↓");
    }

    pub fn pages(f: *Footer) void {
        f.pair(v.Key.page_up, "PgUp", v.Key.page_down, "PgDn");
    }

    pub fn navigation(f: *Footer) void {
        f.arrows();
        f.pages();
        f.pair(v.Key.home, "Home", v.Key.end, "End");
    }
};

test "a clipped action has no cells, a whole CJK label includes its second cell" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var h: Hit = .{};
    const w = try testWindow(ar.allocator(), 32, 3);
    for (1..33) |cols| {
        const win = w.child(.{ .width = @intCast(cols) });
        const map = h.begin(win, 1);
        const pal = theme.palette(.main);
        pal.canvas(win);
        var footer_line = Footer.init(pal, win, 2, map, 'q', "q 關閉");
        footer_line.key('y', "y 複製");
        const text = try rowText(ar.allocator(), win, 2);
        const visible = std.mem.find(u8, text, "y 複製") != null;
        try t.expectEqual(visible, std.mem.find(u8, text, "y") != null);
        try t.expectEqual(@as(usize, if (visible) 2 else 1), map.len);
        try t.expectEqual('q', map.entries[0].cp);
        if (visible) try t.expectEqual(6, map.entries[1].right - map.entries[1].left);
    }
}

/// The one selected-row style: a selection_bg bar and the marker.
pub fn highlight(pal: *const Palette, w: v.Window, y: u16) void {
    pal.bar(w, y, pal.selection_bg);
    _ = pal.write(w, y, 0, glyph.select, .{ .fg = pal.focus, .bg = pal.selection_bg, .bold = true });
}

/// A list row, highlighted when selected. Returns the row's background.
pub fn listRow(pal: *const Palette, w: v.Window, y: u16, selected: bool, base: v.Color) v.Color {
    if (!selected) return base;
    highlight(pal, w, y);
    return pal.selection_bg;
}

/// The state of one Progress line: its dot colour.
pub const Line = enum { running, waiting, failed, idle, done };

pub fn dot(pal: *const Palette, s: Line) Mark {
    return .{ .glyph = glyph.call, .color = switch (s) {
        .running => pal.focus,
        .waiting => pal.warning,
        .failed => pal.@"error",
        .idle => pal.muted,
        .done => pal.success,
    } };
}

pub fn taskMark(pal: *const Palette, state: @FieldType(@import("hanu_runtime").TaskView, "state")) Mark {
    return switch (state) {
        .running => .{ .glyph = glyph.call, .color = pal.focus },
        .cancel_requested => .{ .glyph = glyph.call, .color = pal.warning },
        .staged => .{ .glyph = glyph.queued, .color = pal.subtle },
        // Finished, whatever the exit status.
        .ready => .{ .glyph = glyph.call, .color = pal.muted },
        .unknown => mark(pal, .unknown),
    };
}

/// One level of indentation, shared by the dock and expanded Progress.
pub fn todoItem(pal: *const Palette, w: v.Window, y: u16, x: u16, it: @import("todo.zig").Item, text: []const u8, first: bool) void {
    const at = x + @as(u16, if (it.child) 2 else 0);
    const mk: Mark, const fg: v.Color = switch (it.mark) {
        .done => .{ .{ .glyph = glyph.ok, .color = pal.success }, pal.muted },
        .current => .{ .{ .glyph = glyph.task, .color = pal.focus }, pal.text },
        .pending => .{ mark(pal, .pending), pal.subtle },
    };
    if (first) _ = pal.write(w, y, at, mk.glyph, .{ .fg = mk.color });
    _ = pal.write(w, y, at + 2, text, .{ .fg = fg, .bold = it.mark == .current });
}

/// A completed non-empty bar turns green. Returns the end column.
pub fn progress(pal: *const Palette, w: v.Window, y: u16, x: u16, done: usize, total: usize, cols: u16, bg: v.Color) u16 {
    const filled: u16 = if (total == 0) 0 else @intCast(@min(cols, (done * cols + total / 2) / total));
    pal.fill(w, y, x, x +| filled, glyph.bar, .{ .fg = if (done == total and total != 0) pal.success else pal.focus, .bg = bg });
    pal.fill(w, y, x +| filled, x +| cols, glyph.bar, .{ .fg = pal.border, .bg = bg });
    return @min(w.width, x +| cols);
}

pub const Col = struct { x: u16, text: []const u8, style: v.Style = .{} };

/// Aligned columns on one row: each at its `x`, or two cells after the
/// previous one ends. Returns the end column.
pub fn columns(pal: *const Palette, w: v.Window, y: u16, cols: []const Col) u16 {
    var end: u16 = 0;
    for (cols, 0..) |c, i| end = pal.write(w, y, if (i == 0) c.x else @max(c.x, end + 2), c.text, c.style);
    return end;
}

fn testWindow(a: std.mem.Allocator, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: std.mem.Allocator, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return std.mem.trimEnd(u8, text.items, " ");
}

test "components: hints drop pairs to fit flush right, columns align, rules carry a hint" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const w = try testWindow(a, 30, 4);
    try t.expectEqual(17, hintsRight(pal, w, 0, &.{ "a one", "b two", "c three" }, 10, .default));
    try t.expectEqualStrings("a one · b two", std.mem.trimStart(u8, try rowText(a, w, 0), " "));
    try t.expectEqual(null, hintsRight(pal, w, 1, &.{"far too long for this row ok"}, 10, .default));
    try t.expectEqual(25, flushRight(pal, w, 1, "12/40", .{ .fg = pal.subtle }, 0));
    _ = columns(pal, w, 2, &.{ .{ .x = item_x, .text = "/x" }, .{ .x = 8, .text = "about" } });
    try t.expectEqualStrings("  /x    about", try rowText(a, w, 2));
    rule(pal, w, 3, pal.border, &.{"Esc close"});
    try t.expectEqualStrings(glyph.rule, w.readCell(0, 3).?.char.grapheme);
    try t.expectEqualStrings(glyph.rule, w.readCell(19, 3).?.char.grapheme);
    try t.expectEqualStrings(" ", w.readCell(20, 3).?.char.grapheme);
    try t.expect(std.mem.endsWith(u8, try rowText(a, w, 3), "─ Esc close"));
    // Wrapped hints break between pairs, never inside one.
    const tall = try testWindow(a, 34, 3);
    const items = [_][]const u8{ "Space to preview", "Enter to resume", "Esc to close" };
    try t.expectEqual(2, hintRows(&items, item_x, 34));
    var positions: [items.len][2]u16 = undefined;
    try t.expectEqual(2, wrapHintsAt(pal, tall, 0, item_x, &items, tall.width, &positions));
    try t.expectEqual([2]u16{ item_x, 1 }, positions[1]);
    try t.expectEqualStrings("  Space to preview", try rowText(a, tall, 0));
    try t.expectEqualStrings("  Enter to resume · Esc to close", try rowText(a, tall, 1));
    try t.expectEqual(1, hintRows(&items, item_x, 80));
    try t.expectEqualStrings(glyph.warn, mark(pal, .unknown).glyph);
    try t.expectEqual(pal.@"error", mark(pal, .unknown).color);
}
