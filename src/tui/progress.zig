//! Ctrl+T Progress: one row per line of work, the main conversation and each
//! background task, with its state, todo progress and elapsed time; one line
//! expands to its todo items, and `o` follows a line's recent output live.
//! Everything draws through ui.zig.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Doc = @import("render_text.zig");
const View = @import("view.zig");
const Todo = @import("todo.zig");
const cells = @import("cells.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Progress = @This();

pub const Line = struct {
    id: []const u8,
    title: []const u8,
    state: kit.Line,
    /// Shown instead of a bar when the line keeps no todo.
    word: []const u8,
    elapsed: ?u64 = null,
    todo: ?*const Todo = null,
    /// A background task's ID, for the follow view's archive tail.
    task: ?m.task.Id = null,
};

pub const Lines = struct { list: []const Line, done: usize };

const Key = struct {
    buf: [40]u8 = undefined,
    len: u8 = 0,

    fn of(id: []const u8) Key {
        var k: Key = .{ .len = @intCast(@min(id.len, 40)) };
        @memcpy(k.buf[0..k.len], id[0..k.len]);
        return k;
    }

    fn is(k: *const Key, id: []const u8) bool {
        return mem.eql(u8, k.buf[0..k.len], id);
    }
};

/// The selected line, by position among the top-level lines.
selected: usize = 0,
/// The one expanded line, by ID.
open: ?Key = null,
/// Following the selected line's output.
follow: bool = false,

fn rank(s: kit.Line) u8 {
    return switch (s) {
        .running => 0,
        .waiting, .failed => 1,
        .idle => 2,
    };
}

fn lessThan(_: void, l: Line, r: Line) bool {
    return rank(l.state) < rank(r.state);
}

/// The lines of work now: main, each task slot, and each finished task that
/// failed; finished tasks that succeeded only count toward `done`.
pub fn lines(a: A, ui: *const View, now: i64) !Lines {
    var list: std.ArrayList(Line) = .empty;
    var done: usize = 0;
    const user = for (0..ui.blocks.items.len) |i| {
        const b = &ui.blocks.items[ui.blocks.items.len - 1 - i];
        if (b.kind == .user) break b.original_user orelse b.doc.text.items;
    } else "";
    const working = ui.status == .working;
    const failed = ui.status == .@"error" or ui.status == .blocked;
    try list.append(a, .{
        .id = "main",
        .title = try Doc.single(a, user),
        .state = if (working) .running else if (failed) .failed else .idle,
        .word = if (working) "running" else if (failed) @tagName(ui.status) else "idle",
        .elapsed = if (working) @intCast(@max(0, now - ui.began)) else null,
        .todo = if (ui.todo.items.items.len != 0) &ui.todo else null,
    });
    for (ui.tasks) |entry| if (entry) |task| {
        const state: kit.Line, const word: []const u8 = switch (task.state) {
            .running => .{ .running, "running" },
            .cancel_requested => .{ .waiting, "cancelling" },
            .staged => .{ .waiting, "staged" },
            .unknown => .{ .failed, "unknown" },
            .ready => {
                done += 1;
                continue;
            },
        };
        const command = mem.sliceTo(&task.command, 0);
        try list.append(a, .{
            .id = try task.id.text(a),
            .title = try Doc.single(a, if (command.len != 0) command else ui.taskTitle(task.id) orelse ""),
            .state = state,
            .word = word,
            .elapsed = if (task.start_ms) |start| @intCast(@max(0, now - start)) else null,
            .task = task.id,
        });
    };
    for (ui.blocks.items) |*b| {
        if (b.kind != .background or b.id.len == 0) continue;
        const id = m.task.Id.parse(b.id) catch continue;
        const live = for (ui.tasks) |entry| {
            if (entry) |task| if (std.meta.eql(task.id, id)) break true;
        } else false;
        if (live) continue;
        if (b.state != .failed) {
            done += 1;
            continue;
        }
        try list.append(a, .{
            .id = b.id,
            .title = try Doc.single(a, ui.taskTitle(id) orelse ""),
            .state = .failed,
            .word = if (b.code) |code| try a.print("exit {d}", .{code}) else "failed",
            .elapsed = b.ms,
            .task = id,
        });
    }
    std.sort.insertion(Line, list.items, {}, lessThan);
    return .{ .list = list.items, .done = done };
}

pub const Action = enum { none, close };

pub fn key(p: *Progress, k: v.Key, count: usize, ids: []const []const u8) Action {
    if (p.follow) {
        if (k.codepoint == v.Key.escape) p.follow = false;
        if (k.matches('q', .{})) return .close;
        if (k.matches('[', .{})) p.selected = if (p.selected == 0) count -| 1 else p.selected - 1;
        if (k.matches(']', .{})) p.selected = if (p.selected + 1 >= count) 0 else p.selected + 1;
        return .none;
    }
    if (k.codepoint == v.Key.escape or k.matches('q', .{}) or k.matches('t', .{ .ctrl = true })) return .close;
    if (k.codepoint >= '1' and k.codepoint <= '9' and k.mods.ctrl == false and k.mods.alt == false) {
        const n: usize = @intCast(k.codepoint - '1');
        if (n < count) p.selected = n;
        return .none;
    }
    switch (k.codepoint) {
        v.Key.up => p.selected -|= 1,
        v.Key.down => p.selected = @min(p.selected + 1, count -| 1),
        v.Key.enter => if (p.selected < ids.len) {
            const id = ids[p.selected];
            p.open = if (p.open) |o| (if (o.is(id)) null else Key.of(id)) else Key.of(id);
        },
        else => if (k.matches('o', .{}) and count != 0) {
            p.follow = true;
        },
    }
    return .none;
}

/// Column positions shared by every row of the list: number, dot, ID and
/// title from the left; the bar or word and the elapsed time flush right,
/// the times ending where the footer's `esc` does.
const Cols = struct {
    num: u16 = kit.item_x,
    dot: u16 = kit.item_x + 3,
    id: u16 = kit.item_x + 6,
    title: u16,
    title_w: u16,
    cell: u16,
    /// The right edge of the elapsed times.
    end: u16,

    const bar = 8;
    const time = 6; // "59m59s"

    fn of(width: u16, list: []const Line) Cols {
        var id_w: u16 = 4;
        var cell_w: u16 = bar;
        for (list) |line| {
            id_w = @max(id_w, theme.width(line.id));
            if (line.todo == null) cell_w = @max(cell_w, theme.width(line.word));
        }
        const title = kit.item_x + 6 + id_w + 2;
        // The title gives way first.
        const cell = @max(title, width -| (time + 2 + cell_w));
        return .{ .title = title, .title_w = cell -| (title + 2), .cell = cell, .end = width };
    }

    /// An elapsed time, right-aligned.
    fn clock(c: Cols, pal: *const theme.Palette, w: v.Window, y: u16, text: []const u8, st: v.Style) void {
        _ = pal.write(w, y, c.end -| theme.width(text), text, st);
    }
};

fn short(a: A, ms: u64) ![]const u8 {
    return cells.duration(a, ms);
}

fn cost(a: A, ui: *const View) ![]const u8 {
    const micro = ui.budget.usage.cost_microusd orelse return "";
    return a.print("{s}${d}.{d:0>2}", .{ if (ui.budget.usage.cost_estimated) "~" else "", micro / 1_000_000, micro % 1_000_000 / 10_000 });
}

/// One line's row: number, dot, ID, title, bar or word, elapsed.
fn row(pal: *const theme.Palette, a: A, w: v.Window, y: u16, c: Cols, line: Line, number: usize, bg: v.Color) !void {
    const base: v.Style = .{ .fg = pal.text, .bg = bg };
    if (number < 9) _ = pal.write(w, y, c.num, try a.print("{d}", .{number + 1}), .{ .fg = pal.muted, .bg = bg });
    const d = kit.dot(pal, line.state);
    _ = pal.write(w, y, c.dot, d.glyph, .{ .fg = d.color, .bg = bg });
    _ = pal.write(w, y, c.id, line.id, base);
    _ = pal.write(theme.strip(w, 0, c.title + c.title_w), y, c.title, line.title, base);
    if (line.todo) |todo| {
        _ = kit.progress(pal, w, y, c.cell, todo.done(), todo.items.items.len, Cols.bar, bg);
    } else {
        const color = switch (line.state) {
            .running => pal.subtle,
            .waiting => pal.warning,
            .failed => pal.@"error",
            .idle => pal.muted,
        };
        _ = pal.write(w, y, c.cell, line.word, .{ .fg = color, .bg = bg });
    }
    if (line.elapsed) |ms| c.clock(pal, w, y, try short(a, ms), .{ .fg = pal.muted, .bg = bg });
}

/// One item of the expanded plan: done dim with the time it took, the
/// current one with `now` and its elapsed time, pending dim.
fn planItem(pal: *const theme.Palette, a: A, w: v.Window, y: u16, c: Cols, todo: *const Todo, i: usize, now: i64) !void {
    const it = todo.items.items[i];
    const current = it.mark == .current;
    const mk = kit.todoMark(pal, it.mark == .done, current);
    _ = pal.write(w, y, c.title -| 2, mk.glyph, .{ .fg = mk.color });
    const text = try Doc.single(a, it.text);
    _ = pal.write(theme.strip(w, 0, c.title + c.title_w), y, c.title, text, .{ .fg = if (current) pal.text else pal.muted, .bold = current });
    if (current) {
        _ = pal.write(w, y, c.cell, "now", .{ .fg = pal.focus });
        c.clock(pal, w, y, try short(a, @intCast(@max(0, now - it.started.?))), .{ .fg = pal.focus });
    } else if (todo.took(i)) |ms| c.clock(pal, w, y, try short(a, ms), .{ .fg = pal.muted });
}

fn expanded(p: *const Progress, line: Line) ?*const Todo {
    const o = p.open orelse return null;
    return if (o.is(line.id)) line.todo else null;
}

pub fn render(p: *Progress, a: A, win: v.Window, ui: *View) !void {
    const pal = ui.palette();
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    const now = ui.now();
    return p.paint(a, win, ui, try lines(a, ui, now), now);
}

/// Paint `all` as the list, or the selected line's follow view.
pub fn paint(p: *Progress, a: A, win: v.Window, ui: *View, all: Lines, now: i64) !void {
    const pal = ui.palette();
    p.selected = @min(p.selected, all.list.len -| 1);
    if (p.follow) return renderFollow(a, win, ui, all.list[p.selected], now);
    if (win.height > 1) kit.header(pal, win, 0, "Progress", &.{try cost(a, ui)});
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    const c = Cols.of(win.width, all.list);
    // Rows before the selected one scroll away when the list is taller than the window.
    var rows: usize = 0;
    var first: usize = 0;
    for (all.list, 0..) |line, i| {
        if (i == p.selected) {
            const room = footer -| top;
            if (rows + 1 > room) first = rows + 1 - room;
        }
        rows += 1 + if (p.expanded(line)) |todo| todo.items.items.len else 0;
    }
    var y: i64 = @as(i64, top) - @as(i64, @intCast(first));
    for (all.list, 0..) |line, i| {
        if (y >= footer) break;
        if (y >= top) {
            const yy: u16 = @intCast(y);
            const bg = kit.listRow(pal, win, yy, i == p.selected, .default);
            try row(pal, a, win, yy, c, line, i, bg);
        }
        y += 1;
        if (p.expanded(line)) |todo| for (0..todo.items.items.len) |n| {
            if (y >= top and y < footer) try planItem(pal, a, win, @intCast(y), c, todo, n, now);
            y += 1;
        };
    }
    if (all.done != 0 and y >= top and y < footer) _ = kit.dim(pal, win, @intCast(y), c.title, try a.print("{d} done", .{all.done}));
    if (footer == win.height) return;
    const end = kit.hints(pal, win, footer, 1, &.{ "1-9 jump", "enter open", "o follow" }, .default);
    _ = kit.hintsRight(pal, win, footer, &.{"esc"}, end + 2, .default);
}

/// Read only and live: main's recent cells, or a task's command and the end
/// of its output.
fn renderFollow(a: A, win: v.Window, ui: *View, line: Line, now: i64) !void {
    const pal = ui.palette();
    var facts: std.ArrayList(u8) = .empty;
    if (line.todo) |todo| try facts.print(a, "{d}/{d}", .{ todo.done(), todo.items.items.len });
    if (line.elapsed) |ms| try facts.print(a, "{s}{s}", .{ if (facts.items.len != 0) kit.glyph.sep else "", try short(a, ms) });
    if (win.height > 1) kit.headerFacts(pal, win, 0, line.id, line.title, facts.items, &.{ "[ ] prev/next", "esc back" });
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    const body = win.child(.{ .y_off = top, .height = footer - top });
    if (line.task) |id| try taskTail(pal, a, body, ui, line, id, now) else try ui.followTail(a, body);
    if (footer != win.height) _ = kit.dim(pal, win, footer, 1, "read-only" ++ kit.glyph.sep ++ "live");
}

/// A background task as one Bash cell: its command, then its last output
/// lines, or its state word while it has none.
fn taskTail(pal: *const theme.Palette, a: A, w: v.Window, ui: *View, line: Line, id: m.task.Id, now: i64) !void {
    if (w.height == 0) return;
    const mk = kit.mark(pal, switch (line.state) {
        .running => .running,
        .failed => .failed,
        .waiting, .idle => .pending,
    });
    _ = pal.write(w, 0, 0, mk.glyph, .{ .fg = mk.color });
    const end = pal.write(w, 0, 2, "Bash(", .{ .fg = pal.text, .bold = true });
    const close = pal.write(theme.strip(w, 0, w.width -| 1), 0, end, line.title, .{ .fg = pal.tool_cmd });
    _ = pal.write(w, 0, close, ")", .{ .fg = pal.text, .bold = true });
    // Decode only the rows that fit.
    const shown = View.lastRows(try a.alloc([]const u8, w.height - 1), try ui.followTask(a, id, now));
    if (shown.len == 0 and w.height > 1) {
        _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, 1, 5, line.word, .{ .fg = if (line.state == .running) pal.focus else pal.subtle });
        return;
    }
    for (shown, 1..) |raw, y| {
        if (y == 1) _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, @intCast(y), 5, try Doc.single(a, raw), .{ .fg = pal.text });
    }
}

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return mem.trimEnd(u8, text.items, " ");
}

/// The display column where `needle` starts in a painted row.
fn column(row_text: []const u8, needle: []const u8) usize {
    return theme.width(row_text[0..mem.find(u8, row_text, needle).?]);
}

fn screenRows(a: A, w: v.Window) ![]const []const u8 {
    const rows = try a.alloc([]const u8, w.height);
    for (rows, 0..) |*r, y| r.* = try rowText(a, w, @intCast(y));
    return rows;
}

const rt = @import("hanu_runtime");

fn testTasks() rt.TaskViews {
    var tasks: rt.TaskViews = @splat(null);
    const commands = [_][]const u8{ "update the docs", "zig build", "", "true" };
    for (&tasks, commands, 0..) |*item, cmd, i| {
        item.* = .{ .id = .{ .epoch = 4, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 600, .start_ms = 1000 };
        item.*.?.state = switch (i) {
            0 => .staged,
            1 => .running,
            2 => .unknown,
            else => .ready,
        };
        item.*.?.preview(cmd);
    }
    return tasks;
}

fn testView(a: A) !View {
    var ui: View = .{ .a = a, .io = std.testing.io, .host = "h", .model = "m", .effort = "low", .tasks = testTasks() };
    try ui.update(.{ .user = "split the billing module" });
    try ui.update(.{ .status = .{ .working = .{} } });
    ui.began = 0;
    ui.budget.usage.cost_microusd = 1_420_000;
    try ui.setTodo("- [>] read the old exporter\n- [ ] write exporter tests\n- [ ] implement\n", 0);
    try ui.setTodo("- [x] read the old exporter\n- [>] write exporter tests\n- [ ] implement\n", 50_000);
    // Finished tasks: one failed, two fine.
    for ([_]struct { []const u8, ?u8 }{ .{ "bg-3-1-1", 0 }, .{ "bg-3-1-2", 1 }, .{ "bg-3-1-3", 0 } }) |r| try ui.update(.{ .background_result = .{
        .id = r[0],
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = r[1],
        .duration_ms = 9000,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    } });
    return ui;
}

test "progress: running first, then waiting and failed; finished lines fold into one done row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const all = try lines(a, &ui, 110_000);
    var ids: [8][]const u8 = undefined;
    for (all.list, 0..) |line, i| ids[i] = line.id;
    try t.expectEqual(5, all.list.len);
    for ([_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" }, ids[0..5]) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqual(3, all.done); // one ready slot and two clean results
    try t.expectEqual(kit.Line.failed, all.list[4].state);
    try t.expectEqualStrings("exit 1", all.list[4].word);

    const w = try testWindow(a, 100, 14);
    var p: Progress = .{};
    try p.paint(a, w, &ui, all, 110_000);
    const rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], " Progress") and mem.endsWith(u8, rows[0], "$1.42"));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    try t.expect(mem.startsWith(u8, rows[2], kit.glyph.select ++ " 1  " ++ kit.glyph.call ++ "  main      split the billing module"));
    try t.expect(mem.endsWith(u8, rows[2], "1m50s"));
    try t.expect(mem.startsWith(u8, rows[3], "  2  " ++ kit.glyph.call ++ "  bg-4-1-2  zig build"));
    try t.expectEqualStrings("3 done", mem.trim(u8, rows[7], " "));
    // Every row puts its title, cell and time in the same columns.
    const title = column(rows[3], "zig build");
    try t.expectEqual(title, column(rows[2], "split"));
    try t.expectEqual(title, column(rows[4], "update the docs"));
    try t.expectEqual(title, column(rows[7], "3 done"));
    const cell = column(rows[4], "staged");
    try t.expectEqual(cell, column(rows[5], "unknown"));
    try t.expectEqual(cell, column(rows[6], "exit 1"));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(@intCast(cell), 2).?.char.grapheme);
    try t.expectEqual(ui.palette().focus, w.readCell(@intCast(cell), 2).?.style.fg);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(@intCast(cell), 2).?.style.bg);
    try t.expectEqual(ui.palette().muted, w.readCell(@intCast(cell + 7), 2).?.style.fg);
    // Times end flush right, with the footer's esc, and the highlight spans the row.
    for ([_]usize{ 2, 6, 13 }) |y| try t.expectEqual(100, theme.width(rows[y]));
    try t.expect(mem.endsWith(u8, rows[6], "  9s"));
    try t.expectEqual(ui.palette().selection_bg, w.readCell(99, 2).?.style.bg);
    try t.expectEqual(ui.palette().warning, w.readCell(5, 4).?.style.fg);
    try t.expectEqual(ui.palette().@"error", w.readCell(5, 5).?.style.fg);
    // Footer: key hints left, esc flush right.
    try t.expect(mem.startsWith(u8, rows[13], " 1-9 jump · enter open · o follow") and mem.endsWith(u8, rows[13], " esc"));
    try t.expectEqualStrings("c", w.readCell(99, 13).?.char.grapheme);
}

test "progress keys: 1-9 jump, arrows select, enter opens one line at a time with its items" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const all = try lines(a, &ui, 110_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    try t.expectEqual(Action.none, p.key(.{ .codepoint = '3' }, 5, &ids));
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = '9' }, 5, &ids);
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = v.Key.down }, 5, &ids);
    _ = p.key(.{ .codepoint = v.Key.down }, 5, &ids);
    _ = p.key(.{ .codepoint = v.Key.down }, 5, &ids);
    try t.expectEqual(4, p.selected);
    _ = p.key(.{ .codepoint = '1' }, 5, &ids);
    _ = p.key(.{ .codepoint = v.Key.up }, 5, &ids);
    try t.expectEqual(0, p.selected);
    _ = p.key(.{ .codepoint = v.Key.enter }, 5, &ids);
    try t.expect(p.open.?.is("main"));
    const w = try testWindow(a, 100, 14);
    try p.paint(a, w, &ui, all, 110_000);
    const rows = try screenRows(a, w);
    const title = column(rows[2], "split");
    try t.expectEqualStrings(kit.glyph.ok ++ " read the old exporter", mem.trim(u8, rows[3], " ")[0 .. kit.glyph.ok.len + 22]);
    try t.expect(mem.endsWith(u8, rows[3], "50s"));
    try t.expect(mem.find(u8, rows[4], kit.glyph.task ++ " write exporter tests") != null and mem.endsWith(u8, rows[4], "now        1m00s"));
    try t.expectEqualStrings(kit.glyph.pending ++ " implement", mem.trim(u8, rows[5], " "));
    try t.expectEqual(title, column(rows[5], "implement"));
    try t.expectEqual(theme.width(rows[2]), theme.width(rows[4]));
    try t.expectEqual(column(rows[4], "now"), column(rows[6], "running"));
    try t.expectEqual(ui.palette().muted, w.readCell(@intCast(title), 3).?.style.fg);
    try t.expect(w.readCell(@intCast(title), 4).?.style.bold);
    try t.expect(mem.find(u8, rows[6], "bg-4-1-2") != null);
    // Opening another line closes the first.
    _ = p.key(.{ .codepoint = '2' }, 5, &ids);
    _ = p.key(.{ .codepoint = v.Key.enter }, 5, &ids);
    try t.expect(p.open.?.is("bg-4-1-2"));
    _ = p.key(.{ .codepoint = v.Key.enter }, 5, &ids);
    try t.expectEqual(null, p.open);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, 5, &ids));
}

test "progress follow: o follows the selected line, [ ] move between lines, esc goes back" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    try ui.update(.{ .tool_call = .{ .call_id = "c1", .args = .{ .command = "zig build test --test-filter export" } } });
    try ui.update(.{ .tool_started = "c1" });
    const all = try lines(a, &ui, 110_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = 'o' }, 5, &ids);
    try t.expect(p.follow);
    const w = try testWindow(a, 100, 12);
    try p.paint(a, w, &ui, all, 110_000);
    var rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], " main  split the billing module  1/3 · 1m50s"));
    try t.expect(mem.endsWith(u8, rows[0], "[ ] prev/next · esc back"));
    var found = false;
    for (rows[2..11]) |r| found = found or mem.find(u8, r, "Bash(zig build test --test-filter export)") != null;
    try t.expect(found);
    try t.expectEqualStrings(" read-only · live", rows[11]);
    _ = p.key(.{ .codepoint = ']' }, 5, &ids);
    try t.expectEqual(1, p.selected);
    try p.paint(a, w, &ui, all, 110_000);
    rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], " bg-4-1-2  zig build"));
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  running", mem.trim(u8, rows[3], " "));
    _ = p.key(.{ .codepoint = '[' }, 5, &ids);
    _ = p.key(.{ .codepoint = '[' }, 5, &ids);
    try t.expectEqual(4, p.selected);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.escape }, 5, &ids));
    try t.expect(!p.follow);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, 5, &ids));
}
