//! Ctrl+T Progress: one row per line of work, the main conversation and each
//! background task, with its state, todo progress and elapsed time; one line
//! expands to its todo items, and `o` follows a line's recent output live.
//! Everything draws through ui.zig.

const std = @import("std");
const ListCursor = @import("../list_cursor.zig");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("../theme.zig");
const Hit = @import("../hit.zig");
const i18n = @import("../i18n.zig");
const kit = @import("../ui.zig");
const Doc = @import("../render_text.zig");
const history = @import("../transcript.zig");
const task_view = @import("../tasks_view.zig");
const View = @import("../view.zig");
const Todo = @import("../todo.zig");
const cells = @import("../cells.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Progress = @This();

pub const Line = struct {
    fn target(line: Line) Hit.Target {
        const id = line.task orelse return .{};
        return .{ .id = id.epoch, .call = id.call, .op = id.op };
    }

    id: []const u8,
    label: ?[]const u8 = null,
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

    pub fn is(k: *const Key, id: []const u8) bool {
        return mem.eql(u8, k.buf[0..k.len], id);
    }
};

/// Keep the ID across reorders and completion; the position is a fallback.
current: ?Key = null,
selected: usize = 0,
open: ?Key = null,
follow: bool = false,
list: ListCursor = .{},
/// The first slot of the task window listed: PgDn past the end of a window
/// of 100 tasks moves to the next one, PgUp at the top back.
cursor: u32 = 0,
pages: [m.task.max_pending / 100 + 1]u32 = undefined,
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
    const words = &i18n.of(ui.lang).viewer;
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
        .label = words.main,
        .title = try Doc.single(a, user),
        .state = if (working) .running else if (failed) .failed else .idle,
        .word = if (working) words.running else if (ui.status == .blocked) words.blocked else if (failed) words.error_state else words.idle,
        .elapsed = if (working) @intCast(@max(0, now - ui.began)) else null,
        .todo = if (ui.todo.items.items.len != 0) &ui.todo else null,
    });
    for (ui.window[0..ui.window_len]) |task| {
        const state: kit.Line, const word: []const u8 = switch (task.state) {
            .running => .{ .running, words.running },
            .cancel_requested => .{ .waiting, words.cancelling },
            .staged => .{ .waiting, words.staged },
            .unknown => .{ .failed, words.unknown },
            .ready => {
                done += 1;
                continue;
            },
        };
        const command = mem.sliceTo(&task.command, 0);
        try list.append(a, .{
            .id = try task.id.text(a),
            .title = try Doc.single(a, if (command.len != 0) command else task_view.taskTitle(ui, task.id) orelse ""),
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
        if (task_view.findTask(ui, id) != null) continue;
        if (b.state != .failed) {
            done += 1;
            continue;
        }
        try list.append(a, .{
            .id = b.id,
            .title = try Doc.single(a, task_view.taskTitle(ui, id) orelse ""),
            .state = .failed,
            .word = if (b.code) |code| try a.print("{s} {d}", .{ words.exit, code }) else words.failed,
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
    const title = if (task) |t| task_view.taskTitle(ui, t) orelse "" else "";
    const result = if (task) |t| task_view.settled(ui, t) else null;
    return .{ .id = try a.dupe(u8, id), .title = try Doc.single(a, title), .state = .done, .word = i18n.of(ui.lang).viewer.done, .task = task, .facts = if (result) |b| b.bg else null };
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
    p.list.reveal = true;
}

pub fn resolve(p: *Progress, ui: *View, e: Hit.Entry) !bool {
    const digit = e.cp >= '1' and e.cp <= '9';
    if (!digit and e.cp != 0 and e.cp != v.Key.enter and e.cp != 'o') return true;
    var ar = std.heap.ArenaAllocator.init(ui.a);
    defer ar.deinit();
    const all = try lines(ar.allocator(), ui, ui.now());
    for (all.list, 0..) |line, i| {
        if (!std.meta.eql(line.target(), e.target)) continue;
        if (digit) return e.cp - '1' == i;
        if (e.cp != 0) return p.current != null and p.current.?.is(line.id);
        p.current = Key.of(line.id);
        p.selected = i;
        p.list.reveal = true;
        break;
    }
    return false;
}

pub const Action = enum { none, close };

/// List the window starting at `cursor`, from its first line.
fn turn(p: *Progress, cursor: u32) void {
    p.cursor = cursor;
    p.list = .{ .page = p.list.page };
    p.selected = 0;
    p.current = null;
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
        v.Key.page_up => if (p.list.top == 0 and p.depth != 0) {
            p.depth -= 1;
            p.turn(p.pages[p.depth]);
        } else p.list.scroll(-@as(i64, @intCast(p.list.page))),
        v.Key.page_down => if (p.at_end and next != null) {
            p.pages[p.depth] = p.cursor;
            p.depth += 1;
            p.turn(next.?);
        } else p.list.scroll(@intCast(p.list.page)),
        v.Key.enter => if (p.selected < count) {
            const id = ids[p.selected];
            p.open = if (p.open != null and p.open.?.is(id)) null else Key.of(id);
            p.list.reveal = true;
        },
        else => if (k.matches('o', .{}) and count != 0) {
            p.follow = true;
        },
    }
    return .none;
}

/// Align status or elapsed time with the footer at the right margin.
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
            id_w = @max(id_w, theme.width(line.label orelse line.id));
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
    _ = pal.write(w, y, c.id, line.label orelse line.id, base);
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
fn planItem(pal: *const theme.Palette, a: A, w: v.Window, y: u16, c: Cols, todo: *const Todo, i: usize, now: i64, current_label: []const u8) !void {
    const it = todo.items.items[i];
    const current = it.mark == .current;
    const mk = kit.todoMark(pal, it.mark == .done, current);
    _ = pal.write(w, y, c.title -| 2, mk.glyph, .{ .fg = mk.color });
    const text = try Doc.single(a, it.text);
    _ = pal.write(theme.strip(w, 0, c.title + c.title_w), y, c.title, text, .{ .fg = if (current) pal.text else pal.muted, .bold = current });
    if (current) {
        _ = pal.write(w, y, c.cell, current_label, .{ .fg = pal.focus });
        c.clock(pal, w, y, try short(a, @intCast(@max(0, now - it.started.?))), .{ .fg = pal.focus });
    } else if (todo.took(i)) |ms| c.clock(pal, w, y, try short(a, ms), .{ .fg = pal.muted });
}

/// A task's archive facts on the row under its own, from column `x`; on a
/// narrow window a cut or failure keeps its labels and drops the counts.
fn detail(lang: m.Language, pal: *const theme.Palette, a: A, w: v.Window, y: u16, x: u16, end: u16, facts: m.task.Progress) !void {
    var buf: std.Io.Writer.Allocating = .init(a);
    try @import("pager.zig").writeStatus(&buf.writer, lang, facts);
    const full = buf.written();
    const text = if (theme.width(full) <= end -| x or (facts.cut == null and facts.archive_error == null)) full else if (lang == .en) try task_view.archiveText(a, facts, true) else blk: {
        const words = &i18n.of(lang).viewer;
        if (facts.archive_error) |err| break :blk try a.print("{s}：{t}", .{ words.io_failure, err });
        break :blk try a.print("{s} {t}@{d}", .{ words.cut, facts.cut.?, facts.cut_offset.? });
    };
    _ = pal.write(theme.strip(w, 0, end), y, x, text, .{ .fg = task_view.archiveColor(pal, facts) });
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
    const ids = try a.alloc([]const u8, all.list.len);
    for (all.list, ids) |line, *id| id.* = line.id;
    const here = p.locate(ids);
    if (p.follow) {
        const line = if (here) all.list[p.selected] else try finished(a, ui, p.current.?.buf[0..p.current.?.len]);
        return renderFollow(a, win, ui, line, now);
    }
    const words = &i18n.of(ui.lang).viewer;
    if (win.height > 1) kit.panelHeader(pal, win, 0, words.progress_title, &.{try cost(a, ui)});
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    p.list.page = @max(1, footer - top);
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
    p.list.fit(total, first, last);
    p.at_end = p.list.top + p.list.page >= total;
    var r: usize = 0;
    for (all.list, 0..) |line, i| {
        if (p.list.at(r, top)) |y| {
            const bg = kit.listRow(pal, body, y, i == p.selected, .default);
            try row(pal, a, body, y, c, line, i, bg);
            if (ui.ui.hits) |hits| hits.item(body, y, i == p.selected, line.target());
        }
        r += 1;
        if (line.facts) |facts| {
            if (p.list.at(r, top)) |y| try detail(ui.lang, pal, a, body, y, c.title, c.end, facts);
            r += 1;
        }
        if (p.expanded(line)) |todo| for (0..todo.items.items.len) |n| {
            if (p.list.at(r, top)) |y| try planItem(pal, a, body, y, c, todo, n, now, words.now);
            r += 1;
        };
    }
    if (all.done != 0) if (p.list.at(r, top)) |y| {
        _ = kit.dim(pal, body, y, c.title, try @import("../turn_status.zig").counted(a, words.done_count, all.done));
    };
    if (footer == win.height) return;
    var f = kit.Footer.init(pal, win, footer, ui.ui.hits, 'q', words.close);
    if (p.selected < all.list.len) {
        f.target = all.list[p.selected].target();
        if (all.list[p.selected].todo != null) f.key(v.Key.enter, words.todos);
        f.key('o', words.follow);
    }
    if (ui.window_next == null and p.depth == 0) f.pages() else {
        f.key(v.Key.page_down, if (ui.window_next != null) words.next_page else "PgDn");
        f.key(v.Key.page_up, if (p.depth != 0) words.previous_page else "PgUp");
    }
    f.arrows();
    var targets: [9]Hit.Target = undefined;
    const digits = targets[0..@min(targets.len, all.list.len)];
    for (digits, all.list[0..digits.len]) |*target, line| target.* = line.target();
    f.jump(words.jump, digits);
}

/// Read only and live: main's recent cells, or a task's command and the end
/// of its output.
fn renderFollow(a: A, win: v.Window, ui: *View, line: Line, now: i64) !void {
    const pal = ui.palette();
    var facts: std.ArrayList(u8) = .empty;
    if (line.todo) |todo| try facts.print(a, "{d}/{d}", .{ todo.done(), todo.items.items.len });
    if (line.elapsed) |ms| try facts.print(a, "{s}{s}", .{ if (facts.items.len != 0) kit.glyph.sep else "", try short(a, ms) });
    if (win.height > 1) kit.headerFacts(pal, win, 0, line.label orelse line.id, line.title, facts.items, &.{});
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(2, footer);
    const body = kit.panel(win).child(.{ .y_off = top, .height = footer - top });
    if (line.task) |id| try taskTail(pal, a, body, ui, line, id, now) else try history.followTail(ui, &ui.ui.progress, a, body);
    if (footer == win.height) return;
    const words = &i18n.of(ui.lang).viewer;
    var f = kit.Footer.init(pal, win, footer, ui.ui.hits, 'q', words.quit);
    f.target = line.target();
    f.key(v.Key.escape, words.back);
    f.key('[', words.previous_line);
    f.key(']', words.next_line);
    f.add(null, words.live);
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
    const shown = task_view.lastRows(try a.alloc([]const u8, w.height - 1 - facts_row), try task_view.followTask(ui, a, id, now));
    if (shown.len == 0 and w.height > 1) {
        _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, 1, 5, line.word, .{ .fg = if (line.state == .running) pal.focus else pal.subtle });
    }
    for (shown, 1..) |raw, y| {
        if (y == 1) _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
        _ = pal.write(w, @intCast(y), 5, try Doc.single(a, raw), .{ .fg = pal.text });
    }
    if (facts_row != 0) try detail(ui.lang, pal, a, w, @intCast(@max(shown.len, 1) + 1), 5, w.width, line.facts.?);
}

test "handover: page history covers the adopted overflow range" {
    const p: Progress = .{};
    try std.testing.expect(p.pages.len * 100 >= m.task.max_pending);
}
