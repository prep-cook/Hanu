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
    pub const prompt = "❯";
    pub const assistant = "◆";
    pub const call = "●";
    pub const queued = "○";
    pub const elbow = "⎿";
    pub const task = "▸";
    pub const warn = "▲";
    /// Unfinished: a folded thought; the spinner breathes from it to `assistant`.
    pub const thought = "◇";
    pub const ok = "✓";
    /// A pending todo item.
    pub const pending = "·";
    /// One cell of a progress bar.
    pub const bar = "━";
    /// The thought rail and the queued inputs above the newest one.
    pub const gutter = "│";
    /// The newest queued input, the one Alt+Up edits.
    pub const newest = "›";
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
    pub const spinner = [_][]const u8{ thought, "◈", assistant, "◈" };
};

pub const frame_ms = 250;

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
    return wrapped(null, undefined, 0, x, items, width);
}

/// Key hints wrapped at whole pairs from row `y` down, each row starting at
/// column `x`. Returns the rows used.
pub fn wrapHints(pal: *const Palette, w: v.Window, y: u16, x: u16, items: []const []const u8) u16 {
    return wrapped(pal, w, y, x, items, w.width);
}

fn wrapped(pal: ?*const Palette, w: v.Window, y: u16, x: u16, items: []const []const u8, width: u16) u16 {
    if (items.len == 0) return 0;
    const sep = theme.width(glyph.sep);
    var rows: u16 = 1;
    var end = x;
    for (items, 0..) |item, i| {
        const n = theme.width(item);
        if (i != 0 and end +| sep +| n > width) {
            rows += 1;
            end = x;
        } else if (i != 0) {
            if (pal) |p| _ = p.write(w, y + rows - 1, end, glyph.sep, .{ .fg = p.subtle });
            end +|= sep;
        }
        if (pal) |p| _ = p.write(w, y + rows - 1, end, item, .{ .fg = p.subtle });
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
        end = g.start + g.bytes(text).len;
    }
    return std.mem.concat(a, u8, &.{ text[0..end], glyph.ellipsis });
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

/// A full-window panel's footer: key hints from the left margin and `last`
/// flush right at the right margin, when they fit.
pub fn footer(pal: *const Palette, w: v.Window, y: u16, items: []const []const u8, last: []const []const u8) void {
    const room = panel(w);
    const end = hints(pal, room, y, lead(w.width), items, .default);
    _ = hintsRight(pal, room, y, last, end + 2, .default);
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

/// A todo item's mark: done dim, current in focus, pending dim.
pub fn todoMark(pal: *const Palette, done: bool, current: bool) Mark {
    if (current) return .{ .glyph = glyph.task, .color = pal.focus };
    return .{ .glyph = if (done) glyph.ok else glyph.pending, .color = pal.muted };
}

/// A `cols`-wide bar, `done` of `total` filled in focus, the rest muted.
/// Returns the end column.
pub fn progress(pal: *const Palette, w: v.Window, y: u16, x: u16, done: usize, total: usize, cols: u16, bg: v.Color) u16 {
    const filled: u16 = if (total == 0) 0 else @intCast(@min(cols, (done * cols + total / 2) / total));
    pal.fill(w, y, x, x +| filled, glyph.bar, .{ .fg = pal.focus, .bg = bg });
    pal.fill(w, y, x +| filled, x +| cols, glyph.bar, .{ .fg = pal.muted, .bg = bg });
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
    const items = [_][]const u8{ "space to preview", "enter to resume", "esc to close" };
    try t.expectEqual(2, hintRows(&items, item_x, 34));
    try t.expectEqual(2, wrapHints(pal, tall, 0, item_x, &items));
    try t.expectEqualStrings("  space to preview", try rowText(a, tall, 0));
    try t.expectEqualStrings("  enter to resume · esc to close", try rowText(a, tall, 1));
    try t.expectEqual(1, hintRows(&items, item_x, 80));
    try t.expectEqualStrings(glyph.warn, mark(pal, .unknown).glyph);
    try t.expectEqual(pal.@"error", mark(pal, .unknown).color);
}

/// Whether `line` holds `needle`, not counting this module's own `kit.rule(`.
fn spelled(line: []const u8, needle: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, needle)) |at| : (from = at + 1) {
        if (!std.mem.endsWith(u8, line[0..at], "kit")) return true;
    }
    return false;
}

// (a) Only ui.zig and theme.zig spell glyphs or build rules and fills.
// Test blocks and comment lines are skipped. The separator and the ellipsis
// stay allowed inside prose and format strings ("exit 1 · 0.2s",
// "Message Hanu…" is spelled with the glyph): only a literal that is the glyph
// alone, a piece being drawn, is flagged.
test "no surface spells a glyph or hand-builds a rule outside ui.zig" {
    const marks = [_][]const u8{
        glyph.prompt, glyph.assistant, glyph.call,    glyph.queued,    glyph.elbow,
        glyph.task,   glyph.warn,      glyph.thought, glyph.ok,        glyph.gutter,
        glyph.newest, glyph.more,      glyph.rule,    glyph.scrollbar, glyph.select,
        glyph.bar,    glyph.edge,      glyph.minus,
    } ++ glyph.spinner;
    const pieces = [_][]const u8{ "\"" ++ glyph.ellipsis ++ "\"", "\"·\"", "\"" ++ glyph.sep ++ "\"", "\" ·\"", "\"· \"", ".rule(", ".fill(" };
    const files = .{
        .{ "selection.zig", @embedFile("selection.zig") },
        .{ "i18n/strings.zig", @embedFile("i18n/strings.zig") },
        .{ "text_units.zig", @embedFile("text_units.zig") },
        .{ "bash_cell.zig", @embedFile("bash_cell.zig") },
        .{ "turn_files.zig", @embedFile("turn_files.zig") },
        .{ "sessions_scan.zig", @embedFile("sessions_scan.zig") },
        .{ "text_viewer.zig", @embedFile("text_viewer.zig") },
        .{ "picker.zig", @embedFile("picker.zig") },
        .{ "decoder.zig", @embedFile("decoder.zig") },
        .{ "editor.zig", @embedFile("editor.zig") },
        .{ "line_input.zig", @embedFile("line_input.zig") },
        .{ "list_cursor.zig", @embedFile("list_cursor.zig") },
        .{ "find.zig", @embedFile("find.zig") },
        .{ "help.zig", @embedFile("help.zig") },
        .{ "usage.zig", @embedFile("usage.zig") },
        .{ "pager.zig", @embedFile("pager.zig") },
        .{ "cells.zig", @embedFile("cells.zig") },
        .{ "view.zig", @embedFile("view.zig") },
        .{ "overlays.zig", @embedFile("overlays.zig") },
        .{ "slash.zig", @embedFile("slash.zig") },
        .{ "app.zig", @embedFile("app.zig") },
        .{ "progress.zig", @embedFile("progress.zig") },
        .{ "context.zig", @embedFile("context.zig") },
        .{ "sessions.zig", @embedFile("sessions.zig") },
    };
    // Unavoidable exceptions, by file and line content: none.
    const allowed = [_]struct { []const u8, []const u8 }{};
    var bad: usize = 0;
    inline for (files) |file| {
        var lines = std.mem.splitScalar(u8, file[1], '\n');
        var in_test = false;
        var n: usize = 0;
        next: while (lines.next()) |line| {
            n += 1;
            if (in_test) {
                if (std.mem.startsWith(u8, line, "}")) in_test = false;
                continue;
            }
            if (std.mem.startsWith(u8, line, "test \"")) {
                in_test = !std.mem.endsWith(u8, line, "}");
                continue;
            }
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
            for (allowed) |ok| if (std.mem.eql(u8, ok[0], file[0]) and std.mem.find(u8, line, ok[1]) != null) continue :next;
            for (marks ++ pieces) |needle| if (spelled(line, needle)) {
                std.debug.print("{s}:{d}: {s} in: {s}\n", .{ file[0], n, needle, line });
                bad += 1;
                break;
            };
        }
    }
    try std.testing.expectEqual(0, bad);
}

// (b) The same pieces look the same on every surface.
test "popup, picker, Ctrl+O viewer and dock share hints, selection and header" {
    const t = std.testing;
    const View = @import("view.zig");
    const Overlay = @import("overlays.zig").Overlay;
    const Popup = @import("slash.zig").Popup;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const cols = 80;

    // The `/` popup: its key hint ends on the last column; the selection is the shared marker.
    const popup = try testWindow(a, cols, 6);
    var p: Popup = .{};
    _ = p.active("/", false);
    p.paint(pal, .en, popup, 0, 6, "/");
    try t.expect(std.mem.endsWith(u8, try rowText(a, popup, 0), "Esc close"));
    const popup_hint = popup.readCell(cols - 1, 0).?.style;
    const popup_marker = popup.readCell(0, 1).?;

    // The rewind picker: header hint flush right, the selected row like the popup's.
    const picker = try testWindow(a, cols, 10);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: Overlay = .{ .tree = .{} };
    try o.tree.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    o.tree.picker.selected = 1;
    try o.render(&ui, a, picker, pal);
    try t.expect(std.mem.endsWith(u8, try rowText(a, picker, 0), "2/2"));
    // A full-window panel's header keeps its margins: the title starts and
    // the badge ends two columns from the edges, on a bar that spans the row.
    try t.expectEqualStrings("Rewind", (try rowText(a, picker, 0))[margin..][0..6]);
    try t.expectEqualStrings("/", picker.readCell(cols - margin - 2, 0).?.char.grapheme);
    for ([_]u16{ 0, 1, cols - 2, cols - 1 }) |x| {
        try t.expectEqualStrings(" ", picker.readCell(x, 0).?.char.grapheme);
        try t.expectEqual(pal.overlay_bg, picker.readCell(x, 0).?.style.bg);
    }
    // Hints share the subtle role on whatever bar they sit.
    try t.expectEqual(pal.subtle, popup_hint.fg);
    try t.expectEqual(popup_hint.fg, picker.readCell(cols - margin - 1, 0).?.style.fg);
    try t.expectEqual(pal.overlay_bg, picker.readCell(cols - margin - 1, 0).?.style.bg);
    const picked = for (0..10) |y| {
        if (std.mem.eql(u8, picker.readCell(0, @intCast(y)).?.char.grapheme, glyph.select)) break @as(u16, @intCast(y));
    } else return error.TestUnexpectedResult;
    try t.expectEqualStrings(glyph.select, popup_marker.char.grapheme);
    try t.expectEqualDeep(popup_marker.style, picker.readCell(0, picked).?.style);
    try t.expectEqual(pal.selection_bg, popup.readCell(cols - 20, 1).?.style.bg);
    try t.expectEqual(pal.selection_bg, picker.readCell(cols - 20, picked).?.style.bg);

    // The Ctrl+O viewer: the same header as the picker, its position hint flush right.
    for (0..12) |_| try ui.update(.{ .user = "line" });
    const viewer = try testWindow(a, cols, 12);
    ui.home();
    try ui.viewer(a, viewer);
    try t.expect(std.mem.endsWith(u8, try rowText(a, viewer, 11), "End ↓"));
    try t.expectEqual(popup_hint.fg, viewer.readCell(cols - 1, 11).?.style.fg);
    try t.expect(!std.mem.eql(u8, " ", viewer.readCell(cols - 1, 11).?.char.grapheme));
    try t.expectEqualDeep(picker.readCell(margin, 0).?.style, viewer.readCell(1, 0).?.style);
    try t.expectEqualDeep(picker.readCell(cols / 2, 0).?.style.bg, viewer.readCell(cols / 2, 0).?.style.bg);
    try t.expectEqual(pal.accent, viewer.readCell(1, 0).?.style.fg);

    // The dock: the task hint and the queued-input hint both end on the last column.
    var tasks: View.DockTasks = @splat(null);
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 1, .op = 1 }, .state = .running, .timeout_s = 60, .start_ms = 0 };
    var dock: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .tasks = tasks, .queued = 1 };
    dock.steering.len = 1;
    dock.steering.items[0].id = 1;
    const screen = try testWindow(a, cols, 16);
    try dock.render(a, screen, &.{});
    var found: usize = 0;
    for (0..16) |y| {
        const text = try rowText(a, screen, @intCast(y));
        for ([_][]const u8{ "/bg to manage", "Alt+↑ edit" }) |hint| if (std.mem.endsWith(u8, text, hint)) {
            try t.expectEqual(popup_hint.fg, screen.readCell(cols - 1, @intCast(y)).?.style.fg);
            found += 1;
        };
    }
    try t.expectEqual(2, found);
}
