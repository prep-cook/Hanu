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
    /// A background task's archive facts, shown on a row under its own.
    facts: ?m.task.Progress = null,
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

/// The selected line, by ID: a line that finishes or moves never hands the
/// selection or the follow view to another one.
current: ?Key = null,
/// The selected line's position in the last list.
selected: usize = 0,
/// The one expanded line, by ID.
open: ?Key = null,
/// Following the selected line's output.
follow: bool = false,
/// The first list row painted, and the rows the last paint had room for.
top: usize = 0,
page: usize = 1,
/// Keep the selected line, and as much of its plan as fits, in view; a
/// scroll lets the list move on its own until the selection moves again.
reveal: bool = true,
/// The first slot of the task window listed: PgDn past the end of a window
/// of 100 tasks moves to the next one, PgUp at the top back.
cursor: u32 = 0,
pages: [m.task.capacity / 100 + 1]u32 = undefined,
depth: u16 = 0,
/// The last paint showed the end of the list.
at_end: bool = true,

fn rank(s: kit.Line) u8 {
    return switch (s) {
        .running => 0,
        .waiting, .failed => 1,
        .idle, .done => 2,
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
    for (ui.window[0..ui.window_len]) |task| {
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
            .facts = if (task.archive_pending) null else task.progress,
        });
    }
    for (ui.blocks.items) |*b| {
        if (b.kind != .background or b.id.len == 0) continue;
        const id = m.task.Id.parse(b.id) catch continue;
        if (ui.findTask(id) != null) continue;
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
            .facts = b.bg,
        });
    }
    std.sort.insertion(Line, list.items, {}, lessThan);
    return .{ .list = list.items, .done = done };
}

/// A followed line gone from the list: its task finished and folded into
/// `done`, or left this window. The follow view keeps it, with its settled
/// result's facts once there is one, never the slot's next occupant.
fn finished(a: A, ui: *const View, id: []const u8) !Line {
    const task = m.task.Id.parse(id) catch null;
    const title = if (task) |t| ui.taskTitle(t) orelse "" else "";
    const result = if (task) |t| ui.settled(t) else null;
    return .{ .id = try a.dupe(u8, id), .title = try Doc.single(a, title), .state = .done, .word = "done", .task = task, .facts = if (result) |b| b.bg else null };
}

/// Find the selected line by ID. Outside the follow view a line that is gone
/// hands its place to the line now there; the follow view keeps it and
/// returns false.
fn locate(p: *Progress, ids: []const []const u8) bool {
    if (p.current) |c| {
        for (ids, 0..) |id, i| if (c.is(id)) {
            p.selected = i;
            return true;
        };
    }
    p.selected = @min(p.selected, ids.len -| 1);
    if (p.follow and p.current != null) return false;
    p.current = if (ids.len != 0) Key.of(ids[p.selected]) else null;
    return true;
}

fn pick(p: *Progress, ids: []const []const u8, i: usize) void {
    p.selected = i;
    p.current = if (i < ids.len) Key.of(ids[i]) else null;
    p.reveal = true;
}

/// Move the list by `by` rows: PgUp/PgDn and the wheel.
pub fn scroll(p: *Progress, by: i64) void {
    p.reveal = false;
    const n: usize = @intCast(@abs(by));
    p.top = if (by < 0) p.top -| n else p.top +| n;
}

pub const Action = enum { none, close };

/// List the window starting at `cursor`, from its first line.
fn turn(p: *Progress, cursor: u32) void {
    p.cursor = cursor;
    p.top = 0;
    p.selected = 0;
    p.current = null;
    p.reveal = true;
}

/// `ids` are the lines now, in list order; `next` starts the window after
/// the listed one.
pub fn key(p: *Progress, k: v.Key, ids: []const []const u8, next: ?u32) Action {
    const count = ids.len;
    const here = p.locate(ids);
    if (p.follow) {
        if (k.codepoint == v.Key.escape) p.follow = false;
        if (k.matches('q', .{})) return .close;
        // A finished line's place already holds the next one.
        if (k.matches('[', .{})) p.pick(ids, if (p.selected == 0) count -| 1 else p.selected - 1);
        if (k.matches(']', .{})) p.pick(ids, if (!here) p.selected else if (p.selected + 1 >= count) 0 else p.selected + 1);
        return .none;
    }
    if (k.codepoint == v.Key.escape or k.matches('q', .{}) or k.matches('t', .{ .ctrl = true })) return .close;
    if (k.codepoint >= '1' and k.codepoint <= '9' and k.mods.ctrl == false and k.mods.alt == false) {
        const n: usize = @intCast(k.codepoint - '1');
        if (n < count) p.pick(ids, n);
        return .none;
    }
    switch (k.codepoint) {
        v.Key.up => p.pick(ids, p.selected -| 1),
        v.Key.down => p.pick(ids, @min(p.selected + 1, count -| 1)),
        v.Key.page_up => if (p.top == 0 and p.depth != 0) {
            p.depth -= 1;
            p.turn(p.pages[p.depth]);
        } else p.scroll(-@as(i64, @intCast(p.page))),
        v.Key.page_down => if (p.at_end and next != null) {
            p.pages[p.depth] = p.cursor;
            p.depth += 1;
            p.turn(next.?);
        } else p.scroll(@intCast(p.page)),
        v.Key.enter => if (p.selected < count) {
            const id = ids[p.selected];
            p.open = if (p.open) |o| (if (o.is(id)) null else Key.of(id)) else Key.of(id);
            p.reveal = true;
        },
        else => if (k.matches('o', .{}) and count != 0) {
            p.follow = true;
        },
    }
    return .none;
}

/// Column positions shared by every row of the list: number, dot, ID and
/// title from the left; the bar or word and the elapsed time flush right at
/// the panel's right margin, where the footer's `esc` ends.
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
            .idle, .done => pal.muted,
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

/// A task's archive facts on the row under its own, from column `x`; on a
/// narrow window a cut or failure keeps its labels and drops the counts.
fn detail(pal: *const theme.Palette, a: A, w: v.Window, y: u16, x: u16, end: u16, facts: m.task.Progress) !void {
    const full = try View.archiveText(a, facts, false);
    const text = if (theme.width(full) > end -| x) try View.archiveText(a, facts, true) else full;
    _ = pal.write(theme.strip(w, 0, end), y, x, text, .{ .fg = View.archiveColor(pal, facts) });
}

fn expanded(p: *const Progress, line: Line) ?*const Todo {
    const o = p.open orelse return null;
    return if (o.is(line.id)) line.todo else null;
}

/// The window row of list row `r`, when it is in view.
fn at(p: *const Progress, r: usize, top: u16) ?u16 {
    if (r < p.top or r - p.top >= p.page) return null;
    return top + @as(u16, @intCast(r - p.top));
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
    const ids = try a.alloc([]const u8, all.list.len);
    for (all.list, ids) |line, *id| id.* = line.id;
    const here = p.locate(ids);
    if (p.follow) {
        const line = if (here) all.list[p.selected] else try finished(a, ui, p.current.?.buf[0..p.current.?.len]);
        return renderFollow(a, win, ui, line, now);
    }
    if (win.height > 1) kit.panelHeader(pal, win, 0, "Progress", &.{try cost(a, ui)});
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    p.page = @max(1, footer - top);
    const body = kit.panel(win);
    const c = Cols.of(body.width, all.list);
    // List rows: each line, its plan when expanded, then the done row.
    var total: usize = 0;
    var first: usize = 0;
    var last: usize = 0;
    for (all.list, 0..) |line, i| {
        if (i == p.selected) first = total;
        total += @as(usize, 1) + @intFromBool(line.facts != null) + if (p.expanded(line)) |todo| todo.items.items.len else 0;
        if (i == p.selected) last = total;
    }
    total += @intFromBool(all.done != 0);
    if (p.reveal) {
        if (last > p.top + p.page) p.top = last - p.page;
        p.top = @min(p.top, first);
    }
    p.top = @min(p.top, total -| p.page);
    p.at_end = p.top + p.page >= total;
    var r: usize = 0;
    for (all.list, 0..) |line, i| {
        if (p.at(r, top)) |y| {
            const bg = kit.listRow(pal, body, y, i == p.selected, .default);
            try row(pal, a, body, y, c, line, i, bg);
        }
        r += 1;
        if (line.facts) |facts| {
            if (p.at(r, top)) |y| try detail(pal, a, body, y, c.title, c.end, facts);
            r += 1;
        }
        if (p.expanded(line)) |todo| for (0..todo.items.items.len) |n| {
            if (p.at(r, top)) |y| try planItem(pal, a, body, y, c, todo, n, now);
            r += 1;
        };
    }
    if (all.done != 0) if (p.at(r, top)) |y| {
        _ = kit.dim(pal, body, y, c.title, try a.print("{d} done", .{all.done}));
    };
    if (footer == win.height) return;
    const more: []const u8 = if (ui.window_next != null) "pgdn next 100" else if (p.depth != 0) "pgup back 100" else "";
    const keys: []const []const u8 = &.{ "1-9 jump", "enter open", "o follow", more };
    kit.footer(pal, win, footer, keys[0 .. keys.len - @intFromBool(more.len == 0)], &.{"esc"});
}

/// Read only and live: main's recent cells, or a task's command and the end
/// of its output.
fn renderFollow(a: A, win: v.Window, ui: *View, line: Line, now: i64) !void {
    const pal = ui.palette();
    var facts: std.ArrayList(u8) = .empty;
    if (line.todo) |todo| try facts.print(a, "{d}/{d}", .{ todo.done(), todo.items.items.len });
    if (line.elapsed) |ms| try facts.print(a, "{s}{s}", .{ if (facts.items.len != 0) kit.glyph.sep else "", try short(a, ms) });
    if (win.height > 1) kit.headerFacts(pal, win, 0, line.id, line.title, facts.items, &.{});
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    const body = kit.panel(win).child(.{ .y_off = top, .height = footer - top });
    if (line.task) |id| try taskTail(pal, a, body, ui, line, id, now) else try ui.followTail(a, body);
    if (footer == win.height) return;
    // The state, then the keys like the list's footer.
    const room = kit.panel(win);
    const end = kit.dim(pal, room, footer, kit.lead(win.width), "read-only" ++ kit.glyph.sep ++ "live");
    const keys = kit.hints(pal, room, footer, end + 2, &.{"[ ] prev/next"}, .default);
    _ = kit.hintsRight(pal, room, footer, &.{"esc back"}, keys + 2, .default);
}

/// A background task as one Bash cell: its command, then its last output
/// lines, or its state word while it has none.
fn taskTail(pal: *const theme.Palette, a: A, w: v.Window, ui: *View, line: Line, id: m.task.Id, now: i64) !void {
    if (w.height == 0) return;
    const mk = kit.mark(pal, switch (line.state) {
        .running => .running,
        .failed => .failed,
        .done => .done,
        .waiting, .idle => .pending,
    });
    _ = pal.write(w, 0, 0, mk.glyph, .{ .fg = mk.color });
    const end = pal.write(w, 0, 2, "Bash(", .{ .fg = pal.text, .bold = true });
    const close = pal.write(theme.strip(w, 0, w.width -| 1), 0, end, line.title, .{ .fg = pal.tool_cmd });
    _ = pal.write(w, 0, close, ")", .{ .fg = pal.text, .bold = true });
    // The archive facts take the last row: after a cut the saved tail stays
    // put while the observed count and the state keep moving.
    const facts_row: u16 = @intFromBool(line.facts != null and w.height > 2);
    // Decode only the rows that fit.
    const shown = View.lastRows(try a.alloc([]const u8, w.height - 1 - facts_row), try ui.followTask(a, id, now));
    if (shown.len == 0 and w.height > 1) {
        _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, 1, 5, line.word, .{ .fg = if (line.state == .running) pal.focus else pal.subtle });
    }
    for (shown, 1..) |raw, y| {
        if (y == 1) _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, @intCast(y), 5, try Doc.single(a, raw), .{ .fg = pal.text });
    }
    if (facts_row != 0) try detail(pal, a, w, @intCast(@max(shown.len, 1) + 1), 5, w.width, line.facts.?);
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

fn testTasks() [4]rt.TaskView {
    var tasks: [4]rt.TaskView = undefined;
    const commands = [_][]const u8{ "update the docs", "zig build", "", "true" };
    for (&tasks, commands, 0..) |*item, cmd, i| {
        item.* = .{ .id = .{ .epoch = 4, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 600, .start_ms = 1000 };
        item.state = switch (i) {
            0 => .staged,
            1 => .running,
            2 => .unknown,
            else => .ready,
        };
        item.preview(cmd);
    }
    return tasks;
}

fn testView(a: A) !View {
    var ui: View = .{ .a = a, .io = std.testing.io, .host = "h", .model = "m", .effort = "low" };
    const tasks = testTasks();
    try ui.setTasks(.{ .rows = &tasks, .total = 4, .unknown = 1 });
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
    try t.expect(mem.startsWith(u8, rows[0], "  Progress") and mem.endsWith(u8, rows[0], "$1.42"));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    try t.expect(mem.startsWith(u8, rows[2], kit.glyph.select ++ " 1  " ++ kit.glyph.call ++ "  main      split the billing module"));
    try t.expect(mem.endsWith(u8, rows[2], "1m50s"));
    try t.expect(mem.startsWith(u8, rows[3], "  2  " ++ kit.glyph.call ++ "  bg-4-1-2  zig build"));
    // A settled result keeps its archive facts on the row under its own.
    try t.expectEqualStrings("saved 0/0 B", mem.trim(u8, rows[7], " "));
    try t.expectEqualStrings("3 done", mem.trim(u8, rows[8], " "));
    // Every row puts its title, cell and time in the same columns.
    const title = column(rows[3], "zig build");
    try t.expectEqual(title, column(rows[2], "split"));
    try t.expectEqual(title, column(rows[4], "update the docs"));
    try t.expectEqual(title, column(rows[7], "saved"));
    try t.expectEqual(title, column(rows[8], "3 done"));
    const cell = column(rows[4], "staged");
    try t.expectEqual(cell, column(rows[5], "unknown"));
    try t.expectEqual(cell, column(rows[6], "exit 1"));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(@intCast(cell), 2).?.char.grapheme);
    try t.expectEqual(ui.palette().focus, w.readCell(@intCast(cell), 2).?.style.fg);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(@intCast(cell), 2).?.style.bg);
    try t.expectEqual(ui.palette().muted, w.readCell(@intCast(cell + 7), 2).?.style.fg);
    // Times end at the right margin, two columns from the edge, with the
    // footer's esc; the highlight spans the row up to the margin.
    for ([_]usize{ 2, 6, 13 }) |y| try t.expectEqual(98, theme.width(rows[y]));
    try t.expect(mem.endsWith(u8, rows[6], "  9s"));
    try t.expectEqual(ui.palette().selection_bg, w.readCell(97, 2).?.style.bg);
    try t.expect(!v.Color.eql(ui.palette().selection_bg, w.readCell(98, 2).?.style.bg));
    try t.expectEqual(ui.palette().warning, w.readCell(5, 4).?.style.fg);
    try t.expectEqual(ui.palette().@"error", w.readCell(5, 5).?.style.fg);
    // Footer: key hints left, esc flush right.
    try t.expect(mem.startsWith(u8, rows[13], "  1-9 jump · enter open · o follow") and mem.endsWith(u8, rows[13], " esc"));
    try t.expectEqualStrings("c", w.readCell(97, 13).?.char.grapheme);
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
    try t.expectEqual(Action.none, p.key(.{ .codepoint = '3' }, &ids, null));
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = '9' }, &ids, null);
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    try t.expectEqual(4, p.selected);
    _ = p.key(.{ .codepoint = '1' }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.up }, &ids, null);
    try t.expectEqual(0, p.selected);
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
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
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    try t.expect(p.open.?.is("bg-4-1-2"));
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    try t.expectEqual(null, p.open);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
}

test "progress follow keeps its line by ID when the task finishes and the list shifts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    const w = try testWindow(a, 100, 12);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    try t.expect(mem.startsWith(u8, (try screenRows(a, w))[0], "  bg-4-1-2  zig build"));
    // The followed task settles and folds into `done`; another line takes its place in the list.
    ui.window[1].state = .ready;
    try p.paint(a, w, &ui, try lines(a, &ui, 111_000), 111_000);
    try t.expect(mem.startsWith(u8, (try screenRows(a, w))[0], "  bg-4-1-2  zig build"));
}

test "progress follow paints a task archive's last rows, a carriage return redrawing its line" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui = try testView(a);
    ui.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, "bg-4-1-2");
    try tmp.dir.createDirPath(t.io, std.fs.path.dirname(name).?);
    var log: std.ArrayList(u8) = .empty;
    for (1..40) |i| try log.print(a, "line {d}\n", .{i});
    try log.appendSlice(a, "Compiling 1/9\rCompiling 9/9\n\n");
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = log.items });
    ui.window[1].progress = .{ .observed_bytes = log.items.len, .saved_bytes = log.items.len };
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    const w = try testWindow(a, 60, 8);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    const rows = try screenRows(a, w);
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  line 38", mem.trim(u8, rows[3], " "));
    for ([_][]const u8{ "line 39", "Compiling 9/9" }, rows[4..6]) |want, got| try t.expectEqualStrings(want, mem.trim(u8, got, " "));
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "saved {d}/{d} B", .{ log.items.len, log.items.len }), mem.trim(u8, rows[6], " "));
}

test "progress scrolls an expanded plan longer than the window to its last item" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    var plan: std.ArrayList(u8) = .empty;
    for (0..20) |i| try plan.print(a, "- [{s}] step {d}\n", .{ if (i == 0) ">" else " ", i + 1 });
    try ui.setTodo(plan.items, 60_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    const w = try testWindow(a, 80, 10);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    for (0..3) |_| _ = p.key(.{ .codepoint = v.Key.page_down }, &ids, null);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    var found = false;
    for (try screenRows(a, w)) |r| found = found or mem.find(u8, r, "step 20") != null;
    try t.expect(found);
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
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    try t.expect(p.follow);
    const w = try testWindow(a, 100, 12);
    try p.paint(a, w, &ui, all, 110_000);
    var rows = try screenRows(a, w);
    // The header holds the line and its facts from the left margin; the keys
    // sit in the footer like every other panel's, `esc back` at the right margin.
    try t.expectEqualStrings("  main  split the billing module  1/3 · 1m50s", rows[0]);
    var found = false;
    for (rows[2..11]) |r| found = found or mem.find(u8, r, "Bash(zig build test --test-filter export)") != null;
    try t.expect(found);
    try t.expect(mem.startsWith(u8, rows[11], "  read-only · live  [ ] prev/next"));
    try t.expect(mem.endsWith(u8, rows[11], "esc back"));
    try t.expectEqualStrings("k", w.readCell(100 - kit.margin - 1, 11).?.char.grapheme);
    _ = p.key(.{ .codepoint = ']' }, &ids, null);
    try t.expectEqual(1, p.selected);
    ui.palette().canvas(w);
    try p.paint(a, w, &ui, all, 110_000);
    rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], "  bg-4-1-2  zig build"));
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  running", mem.trim(u8, rows[3], " "));
    _ = p.key(.{ .codepoint = '[' }, &ids, null);
    _ = p.key(.{ .codepoint = '[' }, &ids, null);
    try t.expectEqual(4, p.selected);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
    try t.expect(!p.follow);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
}

fn manyTasks(rows: []rt.TaskView) void {
    for (rows, 0..) |*task, i| {
        task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 5, .call = @intCast(i / 16 + 1), .op = @intCast(i % 16 + 1) }, .state = .running, .timeout_s = 60, .start_ms = 0, .progress = .{ .observed_bytes = i, .saved_bytes = i } };
        task.preview("make");
    }
}

/// The ids of the lines now, as the overlay hands them to `key`.
fn lineIds(a: A, ui: *const View) ![]const []const u8 {
    const all = try lines(a, ui, 1000);
    const ids = try a.alloc([]const u8, all.list.len);
    for (all.list, ids) |line, *id| id.* = line.id;
    return ids;
}

fn press(p: *Progress, a: A, ui: *View, code: u21) !void {
    _ = p.key(.{ .codepoint = code }, try lineIds(a, ui), ui.window_next);
    ui.task_cursor = p.cursor;
}

test "progress pages past 100 tasks and keeps its selection by full ID while output, cancellation, settlement and slot reuse change the window" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [150]rt.TaskView = undefined;
    manyTasks(&rows);
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    try ui.setTasks(.{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    const w = try testWindow(a, 80, 24);
    var p: Progress = .{};
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const footer = (try screenRows(a, w))[23];
    try t.expect(mem.startsWith(u8, footer, "  1-9 jump · enter open · o follow · pgdn next 100"));
    try t.expect(mem.endsWith(u8, footer, " esc"));
    try t.expectEqual(w.width - kit.margin, theme.width(footer));
    // PgDn to the end of the window, then once more for the next 100.
    while (!p.at_end) {
        try press(&p, a, &ui, v.Key.page_down);
        try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    }
    try press(&p, a, &ui, v.Key.page_down);
    try t.expectEqual(100, ui.task_cursor);
    try ui.setTasks(.{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 1 });
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const back = (try screenRows(a, w))[23];
    try t.expect(mem.find(u8, back, "pgup back 100") != null);
    try t.expectEqual(w.width - kit.margin, theme.width(back));
    // Running tasks list before an idle main line.
    try t.expectEqualStrings(try rows[100].id.text(a), (try lines(a, &ui, 1000)).list[0].id);
    try t.expect(p.current.?.is(try rows[100].id.text(a)));
    for (0..19) |_| try press(&p, a, &ui, v.Key.down);
    const selected = rows[119].id;
    const name = try selected.text(a);
    try t.expect(p.current.?.is(name));
    // Output changes, a task before it is cancelled and another settles.
    rows[119].progress.?.observed_bytes += 4096;
    rows[105].state = .cancel_requested;
    var window: [49]rt.TaskView = undefined;
    @memcpy(window[0..10], rows[100..110]);
    @memcpy(window[10..], rows[111..150]);
    try ui.setTasks(.{ .cursor = 100, .rows = &window, .total = 149, .version = 2 });
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    try t.expect(p.current.?.is(name));
    try t.expectEqualStrings(name, (try lines(a, &ui, 1000)).list[p.selected].id);
    // Follow it; its slot settles and a new task takes the slot: the
    // follow view stays on the settled ID with its own facts.
    _ = p.key(.{ .codepoint = 'o' }, try lineIds(a, &ui), ui.window_next);
    window[18] = rows[119];
    window[18].id = .{ .epoch = 5, .call = 9, .op = 1 };
    window[18].progress = .{};
    try ui.setTasks(.{ .cursor = 100, .rows = &window, .total = 149, .version = 3 });
    try ui.update(.{ .background_result = .{
        .id = try selected.text(a),
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 9,
        .observed_bytes = 8000,
        .saved_bytes = 119,
        .cut = .archive_total,
        .cut_offset = 119,
        .archive = null,
        .log_incomplete = true,
    } });
    ui.palette().canvas(w);
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const shot = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, shot[0], try a.print("  {s}  make", .{try selected.text(a)})));
    var facts = false;
    for (shot) |r| facts = facts or mem.find(u8, r, "saved 119/8000 B · cut archive_total at byte 119 (incomplete)") != null;
    try t.expect(facts);
    // Back in the list and to the first window.
    _ = p.key(.{ .codepoint = v.Key.escape }, try lineIds(a, &ui), ui.window_next);
    p.top = 0;
    try press(&p, a, &ui, v.Key.page_up);
    try t.expectEqual(0, ui.task_cursor);
}

test "progress shows each task's archive facts under its row, briefly on a narrow window" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [2]rt.TaskView = undefined;
    manyTasks(&rows);
    rows[0].progress = .{ .observed_bytes = 20, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .archive_error = .sync, .log_incomplete = true };
    rows[1].progress = .{ .observed_bytes = 4, .saved_bytes = 4, .archive_error = .sync, .log_incomplete = true };
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    try ui.setTasks(.{ .rows = &rows, .total = 2, .version = 1 });
    for ([_]u16{ 120, 60 }, [2][2][]const u8{
        .{ "saved 9/20 B · cut archive_max at byte 9 · archive I/O failure: sync (incomplete)", "saved 4/4 B · archive I/O failure: sync (incomplete)" },
        .{ "cut archive_max@9 · I/O failure: sync", "I/O failure: sync" },
    }) |cols, want| {
        const w = try testWindow(a, cols, 10);
        var p: Progress = .{};
        try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
        const shot = try screenRows(a, w);
        try t.expect(mem.find(u8, shot[2], try rows[0].id.text(a)) != null);
        try t.expectEqualStrings(want[0], mem.trim(u8, shot[3], " "));
        try t.expectEqualStrings(want[1], mem.trim(u8, shot[5], " "));
        try t.expectEqual(column(shot[2], "make"), column(shot[3], want[0][0..4]));
        try t.expectEqual(ui.palette().@"error", w.readCell(@intCast(column(shot[3], want[0][0..4])), 3).?.style.fg);
    }
}
