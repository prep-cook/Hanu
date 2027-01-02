//! Ctrl+T: one controller for the full panel and the right pane. A task is
//! always addressed by full ID, never by its row or recyclable runtime slot.

const std = @import("std");
const report = @import("report.zig");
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
const TextViewer = @import("text_viewer.zig");
const Turn = @import("../turn_status.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Progress = @This();
const Id = m.task.Id;

pub const Line = struct {
    fn cancellable(line: Line, ui: *const View) bool {
        if (!ui.can_task or (line.live_state != .running and line.live_state != .staged)) return false;
        const id = line.task.?;
        if (ui.stopping.contains(id) or task_view.settled(ui, id) != null) return false;
        for (ui.asked.items) |ask| if (ask == .all or (ask == .cancel and std.meta.eql(ask.cancel, id))) return false;
        return true;
    }

    fn rank(line: Line) u8 {
        return if (line.live_state) |state| task_view.priority(state) else if (line.state == .done) 5 else 4;
    }

    fn name(line: Line) []const u8 {
        return line.label orelse line.id;
    }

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
    /// Never resolve a selected row by its recyclable slot.
    task: ?Id = null,
    live_state: ?@FieldType(@import("hanu_runtime").TaskView, "state") = null,
    result: ?*const cells.Block = null,
    facts: ?m.task.Progress = null,
};

pub const Lines = struct { list: []const Line, done: usize };

current: ?Id = null, // null selects main
selected: usize = 0,
show_done: bool = false,
confirm: ?Id = null,
/// The task whose confirmation prompt, with its full ID, the last frame showed.
prompted: ?Id = null,
follow: bool = false,
list: ListCursor = .{},
/// The first slot of the task window listed: PgDn past the end of a window
/// of 100 tasks moves to the next one, PgUp at the top back.
cursor: u32 = 0,
pages: [m.task.max_pending / 100 + 1]u32 = undefined,
depth: u16 = 0,
/// The last paint showed the end of the list.
at_end: bool = true,

fn lessThan(_: void, l: Line, r: Line) bool {
    return l.rank() < r.rank();
}

fn elapsed(now: i64, start: i64) u64 {
    return @intCast(@max(0, now - start));
}

/// The main row stays first; the owner supplies live rows in slot order. The
/// selected task keeps its row when it succeeds, until the selection moves.
pub fn lines(p: *const Progress, a: A, ui: *const View, now: i64) !Lines {
    const words = &i18n.of(ui.lang).viewer;
    var list: std.ArrayList(Line) = .empty;
    var done: usize = 0;
    const user = for (0..ui.blocks.items.len) |i| {
        const b = &ui.blocks.items[ui.blocks.items.len - 1 - i];
        if (b.kind == .user) break b.original_user orelse b.doc.text.items;
    } else "";
    const main_state: kit.Line, const main_word: []const u8 = switch (ui.status) {
        .working => .{ .running, words.running },
        .blocked => .{ .failed, words.blocked },
        .@"error" => .{ .failed, words.error_state },
        .idle, .done => .{ .idle, words.idle },
    };
    try list.append(a, .{
        .id = "main",
        .label = words.main,
        .title = try Doc.single(a, user),
        .state = main_state,
        .word = main_word,
        .elapsed = if (ui.status == .working) elapsed(now, ui.began) else null,
        .todo = if (ui.todo.items.items.len != 0) &ui.todo else null,
    });
    for (ui.window[0..ui.window_len]) |task| {
        const state: kit.Line, const word: []const u8 = switch (task.state) {
            .running => .{ .running, words.running },
            .cancel_requested => .{ .waiting, words.cancelling },
            .staged => .{ .waiting, words.staged },
            .unknown => .{ .failed, words.unknown },
            .ready => .{ .done, ui.words().ready },
        };
        const command = mem.sliceTo(&task.command, 0);
        const unknown = task.state == .unknown;
        try list.append(a, .{
            .id = try task.id.text(a),
            .title = if (unknown) "" else try Doc.single(a, if (command.len != 0) command else task_view.taskTitle(ui, task.id) orelse ""),
            .state = state,
            .word = word,
            .elapsed = if (unknown or task.state == .ready) null else if (task.start_ms) |start| elapsed(now, start) else null,
            .task = task.id,
            .live_state = task.state,
            .facts = if (task.archive_pending or unknown) null else task_view.visibleArchive(task.progress),
        });
    }
    for (ui.blocks.items) |*b| {
        if (b.kind != .background or b.id.len == 0) continue;
        const id = Id.parse(b.id) catch continue;
        if (task_view.findTask(ui, id) != null) continue;
        if (b.state == .ok) {
            done += 1;
            if (!p.show_done and (p.follow or !std.meta.eql(p.current, id))) continue;
        }
        try list.append(a, try settledLine(a, ui, id, b));
    }
    mem.sort(Line, list.items[1..], {}, lessThan);
    return .{ .list = list.items, .done = done };
}

fn settledLine(a: A, ui: *const View, id: Id, b: *const cells.Block) !Line {
    const words = &i18n.of(ui.lang).viewer;
    return .{
        .id = b.id,
        .title = if (b.cmd.len != 0) b.cmd else task_view.taskTitle(ui, id) orelse "",
        .state = if (b.state == .ok) .done else .failed,
        .word = switch (b.state) {
            .ok => words.done,
            .cancelled => ui.words().stopped,
            else => if (b.code) |code| try a.print("{s} {d}", .{ words.exit, code }) else words.failed,
        },
        .elapsed = b.ms,
        .task = id,
        .result = b,
        .facts = task_view.visibleArchive(b.bg),
    };
}

/// A followed task keeps its identity even when it folds into the done count.
fn locate(p: *Progress, list: []const Line) bool {
    for (list, 0..) |line, i| if (std.meta.eql(line.task, p.current)) {
        p.selected = i;
        return true;
    };
    p.selected = @min(p.selected, list.len - 1);
    if (!p.follow) p.current = list[p.selected].task;
    return false;
}

fn pick(p: *Progress, list: []const Line, i: usize) void {
    p.confirm = null;
    p.selected = i;
    p.current = list[i].task;
    p.list.reveal = true;
}

pub fn scroll(p: *Progress, by: i64) void {
    p.confirm = null;
    p.list.scroll(by);
}

/// Only the deadline hook calls this. Keys and paint use the last ID-bound
/// snapshot; a settled result already owns its verified tail.
pub fn refreshTail(p: *Progress, ui: *View, now: i64) !void {
    const id = p.current orelse return;
    const task = task_view.findTask(ui, id) orelse return;
    // Its row can outlast its result for a moment.
    if (task_view.settled(ui, id) != null) return;
    if (task.state == .unknown or task.state == .staged or task.archive_pending) return;
    var ar = std.heap.ArenaAllocator.init(ui.a);
    defer ar.deinit();
    _ = try task_view.followTask(ui, ar.allocator(), id, now);
}

pub fn resolve(p: *Progress, ui: *View, e: Hit.Entry) !bool {
    // Even a stale selected-row click must not act as a confirmation.
    if (e.cp == 'x' or (p.confirm != null and e.cp == v.Key.enter)) return false;
    const digit = e.cp >= '1' and e.cp <= '9';
    if (!digit and e.cp != 0 and e.cp != v.Key.enter and e.cp != 'o' and e.cp != 'p') return true;
    var ar = std.heap.ArenaAllocator.init(ui.a);
    defer ar.deinit();
    const all = try p.lines(ar.allocator(), ui, ui.now());
    for (all.list, 0..) |line, i| {
        if (!std.meta.eql(line.target(), e.target)) continue;
        if (digit) return e.cp - '1' == i;
        if (e.cp != 0) return std.meta.eql(p.current, line.task);
        p.pick(all.list, i);
        break;
    }
    return false;
}

pub const Action = union(enum) { none, close, pager: Id, cancel: Id };

fn turn(p: *Progress, cursor: u32) void {
    p.cursor = cursor;
    p.list = .{ .page = p.list.page };
    p.selected = 0;
    p.current = null;
}

fn validTarget(p: *const Progress, ui: *const View, line: Line) bool {
    return p.cursor == ui.window_cursor and line.cancellable(ui) and std.meta.eql(p.confirm, line.task);
}

pub fn key(p: *Progress, ui: *View, k: v.Key) !Action {
    if (k.matches('q', .{}) or k.matches('t', .{ .ctrl = true })) return .close;
    var ar = std.heap.ArenaAllocator.init(ui.a);
    defer ar.deinit();
    const list = (try p.lines(ar.allocator(), ui, ui.now())).list;
    const here = p.locate(list);
    const line = list[p.selected];
    defer ui.task_cursor = p.cursor;
    if (p.confirm) |id| {
        const valid = here and p.validTarget(ui, line);
        p.confirm = null;
        if (k.codepoint == v.Key.escape) return .none;
        if (k.codepoint == v.Key.enter) return if (valid and std.meta.eql(p.prompted, id) and k.matchExact(v.Key.enter, .{})) .{ .cancel = id } else .none;
    }
    if (p.follow) {
        if (k.codepoint == v.Key.escape) p.follow = false;
        if (k.matches('[', .{})) p.pick(list, ListCursor.cycle(p.selected, list.len, true));
        if (k.matches(']', .{})) p.pick(list, if (!here) p.selected else ListCursor.cycle(p.selected, list.len, false));
        if (k.matches('p', .{}) or k.codepoint == v.Key.enter) if (p.current) |id| return .{ .pager = id };
        return .none;
    }
    if (k.codepoint == v.Key.escape) return .close;
    if (k.codepoint >= '1' and k.codepoint <= '9' and !k.mods.ctrl and !k.mods.alt) {
        const n: usize = @intCast(k.codepoint - '1');
        if (n < list.len) p.pick(list, n);
        return .none;
    }
    if (k.matches('d', .{})) {
        p.show_done = !p.show_done;
    } else if (k.matches('o', .{})) {
        p.follow = true;
    } else if (k.matches('x', .{})) {
        if (here and p.cursor == ui.window_cursor and line.cancellable(ui)) {
            p.confirm = line.task;
            p.prompted = null; // an earlier prompt does not count
        }
    } else if (k.matches('p', .{}) or k.codepoint == v.Key.enter) {
        if (!here) return .none;
        if (line.task) |id| return .{ .pager = id };
        if (line.todo != null and k.codepoint == v.Key.enter) {
            ui.todo.collapsed = !ui.todo.collapsed;
            p.list.reveal = true;
        }
    } else switch (k.codepoint) {
        v.Key.up => p.pick(list, p.selected -| 1),
        v.Key.down => p.pick(list, @min(p.selected + 1, list.len - 1)),
        v.Key.page_up => if (p.list.top == 0 and p.depth != 0) {
            p.depth -= 1;
            p.turn(p.pages[p.depth]);
        } else p.scroll(-@as(i64, @intCast(p.list.page))),
        v.Key.page_down => if (p.cursor == ui.window_cursor) {
            if (p.at_end and ui.window_next != null and p.depth < p.pages.len) {
                p.pages[p.depth] = p.cursor;
                p.depth += 1;
                p.turn(ui.window_next.?);
            } else p.scroll(@intCast(p.list.page));
        },
        else => {},
    }
    return .none;
}

/// Align status or elapsed time with the footer at the right margin.
const Cols = struct {
    num: u16 = kit.item_x,
    dot: u16 = kit.item_x + 3,
    id: u16 = kit.item_x + 6,
    title: u16,
    cell: u16,
    task_cell: u16,
    /// The right edge of the elapsed times.
    end: u16,
    narrow: bool,

    const bar = 12;
    const time = 6; // "59m59s"

    fn of(width: u16, list: []const Line) Cols {
        var id_w: u16 = 4;
        var bar_w: u16 = 0;
        var word_w: u16 = 0;
        for (list) |line| {
            id_w = @max(id_w, theme.width(line.name()));
            if (line.todo) |todo| {
                const fraction = 2 + std.math.log10_int(@max(@as(usize, 1), todo.done())) + std.math.log10_int(todo.items.items.len);
                bar_w = bar + 2 + @as(u16, @intCast(fraction));
            } else word_w = @max(word_w, theme.width(line.word));
        }
        const title = kit.item_x + 6 + @min(id_w, @max(8, width / 4)) + 2;
        const narrow = width < 72;
        // On narrow panes only the main row needs the full bar width.
        const cell = @max(title, width -| (time + 2 + @max(bar_w, word_w)));
        const task_cell = if (narrow) @max(cell, width -| (time + 2 + @max(word_w, 4))) else cell;
        return .{ .title = title, .cell = cell, .task_cell = task_cell, .end = width, .narrow = narrow };
    }

    /// An elapsed time, right-aligned.
    fn clock(c: Cols, pal: *const theme.Palette, w: v.Window, y: u16, text: []const u8, st: v.Style) void {
        _ = pal.write(w, y, c.end -| theme.width(text), text, st);
    }
};

/// One line's row: number, dot, ID, title, bar or word, elapsed.
fn row(pal: *const theme.Palette, a: A, w: v.Window, y: u16, c: Cols, line: Line, number: usize, bg: v.Color) !void {
    const base: v.Style = .{ .fg = pal.text, .bg = bg };
    if (number < 9) _ = pal.write(w, y, c.num, "123456789"[number..][0..1], .{ .fg = pal.muted, .bg = bg });
    const d = if (line.live_state) |state| kit.taskMark(pal, state) else kit.dot(pal, line.state);
    _ = pal.write(w, y, c.dot, d.glyph, .{ .fg = d.color, .bg = bg });
    _ = pal.write(theme.strip(w, 0, c.title - 2), y, c.id, line.name(), base);
    const cell = if (line.todo != null) c.cell else c.task_cell;
    _ = pal.write(theme.strip(w, 0, cell -| 2), y, c.title, line.title, base);
    if (line.todo) |todo| {
        const done = todo.done();
        const total = todo.items.items.len;
        const end = kit.progress(pal, w, y, c.cell, done, total, Cols.bar, bg);
        _ = pal.write(w, y, end +| 1, try a.print("{d}/{d}", .{ done, total }), .{ .fg = if (done == total) pal.success else pal.text, .bg = bg });
    } else {
        const color = switch (line.state) {
            .running => pal.subtle,
            .waiting => pal.warning,
            .failed => pal.@"error",
            .idle, .done => pal.muted,
        };
        _ = pal.write(w, y, cell, line.word, .{ .fg = color, .bg = bg });
    }
    if (line.elapsed) |ms| c.clock(pal, w, y, try cells.duration(a, ms), .{ .fg = pal.muted, .bg = bg });
}

/// Measure once in the frame arena using the same prose breaks as chat.
/// Continuations retain their indentation but not the mark or clocks.
const PlanRow = struct { item: usize, text: []const u8, first: bool };

fn planRows(a: A, todo: *const Todo, start: u16, end: u16) ![]const PlanRow {
    var rows: std.ArrayList(PlanRow) = .empty;
    for (todo.items.items, 0..) |it, i| {
        var doc: Doc = .{ .mode = .prose };
        try doc.replace(a, it.text);
        try doc.layout(a, end -| start -| @as(u16, if (it.child) 4 else 2));
        for (doc.rows.items, 0..) |r, n| try rows.append(a, .{ .item = i, .text = doc.text.items[r.start..r.end], .first = n == 0 });
    }
    return rows.items;
}

/// A task's archive facts on the row under its own, from column `x`; on a
/// narrow window a cut or failure keeps its labels and drops the counts.
fn detail(lang: m.Language, pal: *const theme.Palette, a: A, w: v.Window, y: u16, x: u16, end: u16, facts: m.task.Progress) !void {
    const full = try task_view.archiveText(a, lang, facts, false);
    const text = if (theme.width(full) <= end -| x or (facts.cut == null and facts.archive_error == null)) full else try task_view.archiveText(a, lang, facts, true);
    _ = pal.write(theme.strip(w, 0, end), y, x, text, .{ .fg = task_view.archiveColor(pal, facts) });
}

fn layoutRows(pal: *const theme.Palette, win: v.Window) struct { top: u16, footer: u16 } {
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    return .{ .top = if (win.height >= 4) 2 else @intFromBool(win.height >= 2), .footer = if (win.height >= 3) win.height - 1 else win.height };
}

fn startFooter(a: A, ui: *const View, win: v.Window, y: u16, close: []const u8) !?kit.Footer {
    var f = kit.Footer.init(ui.palette(), win, y, ui.ui.hits, 'q', close);
    if (ui.progressPane() and !ui.ui.pane.?.chat_focused) f.key(v.Key.tab, i18n.of(ui.lang).viewer.to_chat);
    if (ui.feedback.items.len != 0) {
        try TextViewer.message(a, &f, ui.feedback.items);
        return null;
    }
    return f;
}

pub fn render(p: *Progress, a: A, win: v.Window, ui: *View) !void {
    p.prompted = null;
    ui.palette().canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    const now = ui.now();
    return p.paint(a, win, ui, try p.lines(a, ui, now), now);
}

pub fn paint(p: *Progress, a: A, win: v.Window, ui: *View, all: Lines, now: i64) !void {
    const pal = ui.palette();
    const here = p.locate(all.list);
    const selected = all.list[p.selected];
    if (p.confirm != null and (!here or !p.validTarget(ui, selected))) p.confirm = null;
    if (p.follow) return renderFollow(a, win, ui, all.list.len > 1 or !here, if (here) selected else blk: {
        const id = p.current.?;
        break :blk if (task_view.settled(ui, id)) |b| try settledLine(a, ui, id, b) else .{
            .id = try id.text(a),
            .task = id,
            .title = "",
            .state = .failed,
            .word = i18n.of(ui.lang).viewer.unknown,
            .live_state = .unknown,
        };
    });
    const words = &i18n.of(ui.lang).viewer;
    if (win.height > 1) kit.panelHeader(pal, win, 0, words.progress_title, &.{try report.dollars(a, ui.budget.usage.cost_microusd, ui.budget.usage.cost_estimated)});
    const rows = layoutRows(pal, win);
    const preview: u16 = if (selected.task != null and win.height >= 14) @min(8, win.height / 3) else 0;
    p.list.page = @max(1, rows.footer - rows.top - preview);
    const body = kit.panel(win);
    const c = Cols.of(body.width, all.list);
    const start = if (c.narrow) c.id else c.title -| 2;
    const end = c.task_cell -| 2;
    const plan = if (!ui.todo.collapsed and all.list[0].todo != null) try planRows(a, &ui.todo, start, end) else &.{};
    const section = all.list.len > 1 or all.done != 0;
    var total: usize = 0;
    var first: usize = 0;
    var last: usize = 0;
    for (all.list, 0..) |line, i| {
        if (i == p.selected) first = total;
        total += @as(usize, 1) + @intFromBool(line.facts != null) + if (i == 0) plan.len else 0;
        if (i == p.selected) last = total;
        if (i == 0 and section) total += 1;
    }
    // Main reveals its current step, the row before it and as much after it as fits.
    if (p.selected == 0) if (ui.todo.focus()) |at| for (plan, 0..) |part, before| if (part.item == at) {
        first = if (p.list.page == 1) before + 1 else before;
        last = total;
        break;
    };
    p.list.fit(total, first, last);
    p.at_end = p.list.top + p.list.page >= total;
    const toggle = if (p.show_done) words.hide_done else words.show_done;
    var toggle_visible = false;
    var r: usize = 0;
    for (all.list, 0..) |line, i| {
        if (p.list.at(r, rows.top)) |y| {
            const bg = kit.listRow(pal, body, y, i == p.selected, .default);
            try row(pal, a, body, y, c, line, i, bg);
            if (ui.ui.hits) |hits| hits.item(body, y, i == p.selected, line.target());
        }
        r += 1;
        if (line.facts) |facts| {
            if (p.list.at(r, rows.top)) |y| try detail(ui.lang, pal, a, body, y, if (c.narrow) c.id else c.title, c.end, facts);
            r += 1;
        }
        if (i != 0) continue;
        for (plan) |part| {
            defer r += 1;
            const y = p.list.at(r, rows.top) orelse continue;
            const it = ui.todo.items.items[part.item];
            kit.todoItem(pal, theme.strip(body, 0, end), y, start, it, part.text, part.first);
            if (!part.first) continue;
            if (it.mark == .current) {
                _ = pal.write(body, y, c.task_cell, words.now, .{ .fg = pal.focus });
                if (ui.status == .working) c.clock(pal, body, y, try cells.duration(a, elapsed(now, it.started.?)), .{ .fg = pal.focus });
            } else if (ui.todo.took(part.item)) |ms| c.clock(pal, body, y, try cells.duration(a, ms), .{ .fg = pal.muted });
        }
        if (section) {
            if (p.list.at(r, rows.top)) |y| {
                const x = pal.write(body, y, kit.lead(body.width), ui.words().background, .{ .fg = pal.accent, .bold = true });
                if (all.done != 0) {
                    const count = try Turn.counted(a, words.done_count, all.done);
                    const at = kit.dim(pal, body, y, x + 2, count);
                    toggle_visible = kit.keysRight(pal, body, y, ui.ui.hits, &.{.{ .text = toggle, .key = .{ .codepoint = 'd' } }}, at + 1, .default) != null;
                }
            }
            r += 1;
        }
    }
    if (preview != 0) {
        const y = rows.footer - preview;
        kit.headerFacts(pal, win, y, words.output, selected.name(), selected.word, &.{});
        const out = body.child(.{ .y_off = y + 1, .height = preview - 1 });
        try taskTail(pal, a, out, ui, selected, selected.task.?);
    }
    if (rows.footer == win.height) return;
    if (p.confirm) |id| {
        const name = try id.text(a);
        const prompt = try Turn.substitute(a, words.confirm_task, name);
        const x = kit.lead(win.width);
        _ = pal.write(body, rows.footer, x, prompt, .{ .fg = pal.warning, .bold = true });
        // More text follows the ID, so a full row ends in an ellipsis.
        if (x + theme.width(prompt[0 .. mem.find(u8, prompt, name).? + name.len]) < body.width) p.prompted = id;
        return; // no clickable confirmation
    }
    var f = (try startFooter(a, ui, win, rows.footer, words.close)) orelse return;
    f.target = selected.target();
    if (selected.todo != null) f.key(v.Key.enter, words.todos);
    if (selected.cancellable(ui)) f.add(null, words.cancel_task);
    if (selected.task != null) f.key('p', words.open_task);
    if (selected.task != null or ui.blocks.items.len != 0) f.key('o', words.follow);
    if (all.done != 0 and !toggle_visible) f.key('d', toggle);
    const long = total > p.list.page;
    if (ui.window_next == null and p.depth == 0) {
        if (long) f.pages();
    } else {
        if (ui.window_next != null or long) f.key(v.Key.page_down, if (ui.window_next != null) words.next_page else "PgDn");
        if (p.depth != 0 or long) f.key(v.Key.page_up, if (p.depth != 0) words.previous_page else "PgUp");
    }
    if (all.list.len == 1) return;
    f.arrows();
    var targets: [9]Hit.Target = undefined;
    const digits = targets[0..@min(targets.len, all.list.len)];
    for (digits, all.list[0..digits.len]) |*target, line| target.* = line.target();
    f.jump(words.jump, digits);
}

/// Main followed in a pane. Read immutable snippets only: the chat owns the
/// shared layout, so it must never be reflowed here.
fn mainOutput(a: A, w: v.Window, ui: *const View, line: Line) !void {
    if (w.height == 0) return;
    const pal = ui.palette();
    const dot = kit.dot(pal, line.state);
    _ = pal.write(w, 0, 0, dot.glyph, .{ .fg = dot.color });
    _ = pal.write(w, 0, 2, line.word, .{ .fg = dot.color, .bold = true });
    if (w.height <= 1) return;
    var y: u16 = 1;
    if (ui.running) |idx| {
        const b = &ui.blocks.items[idx];
        _ = pal.write(w, y, 2, try Doc.single(a, if (b.description.len != 0) b.description else b.cmd), .{ .fg = pal.text });
        y += 1;
        if (y >= w.height) return;
    }
    var it = mem.reverseIterator(ui.blocks.items);
    while (it.nextPtr()) |b| {
        switch (b.kind) {
            .assistant, .bash, .summary, .user => if (b.dropped) continue,
            else => continue,
        }
        const text = b.doc.text.items;
        if (text.len == 0) continue;
        const tail = task_view.lastRows(try a.alloc([]const u8, w.height - y), text[text.len -| 4096..]);
        for (tail) |part| {
            _ = kit.dim(pal, w, y, 2, try Doc.single(a, part));
            y += 1;
        }
        if (tail.len != 0) break;
    }
}

/// Read only and live: main's recent cells, or a task's command and the end
/// of its output.
fn renderFollow(a: A, win: v.Window, ui: *View, others: bool, line: Line) !void {
    const pal = ui.palette();
    var facts: std.ArrayList(u8) = .empty;
    if (line.todo) |todo| try facts.print(a, "{d}/{d}", .{ todo.done(), todo.items.items.len });
    if (line.elapsed) |ms| try facts.print(a, "{s}{s}", .{ if (facts.items.len != 0) kit.glyph.sep else "", try cells.duration(a, ms) });
    if (win.height > 1) kit.headerFacts(pal, win, 0, line.name(), line.title, facts.items, &.{});
    const rows = layoutRows(pal, win);
    const body = kit.panel(win).child(.{ .y_off = rows.top, .height = rows.footer - rows.top });
    if (line.task) |id| {
        try taskTail(pal, a, body, ui, line, id);
    } else if (ui.progressPane()) {
        try mainOutput(a, body, ui, line);
    } else try history.followTail(ui, &ui.ui.progress, a, body);
    if (rows.footer == win.height) return;
    const words = &i18n.of(ui.lang).viewer;
    var f = (try startFooter(a, ui, win, rows.footer, words.quit)) orelse return;
    f.target = line.target();
    f.key(v.Key.escape, words.back);
    if (others) {
        f.key('[', words.previous_line);
        f.key(']', words.next_line);
    }
    f.add(null, words.live);
}

/// A background task as one Bash cell: its command, then its last output
/// lines, or its state word while it has none.
fn taskTail(pal: *const theme.Palette, a: A, w: v.Window, ui: *const View, line: Line, id: Id) !void {
    if (w.height == 0) return;
    const mk = if (line.live_state) |state| kit.taskMark(pal, state) else kit.mark(pal, switch (line.state) {
        .running => .running,
        .failed => .failed,
        .done => .done,
        .waiting, .idle => .pending,
    });
    _ = pal.write(w, 0, 0, mk.glyph, .{ .fg = mk.color });
    if (line.live_state == .unknown) {
        _ = kit.dim(pal, w, 0, 2, line.word);
        return;
    }
    const end = pal.write(w, 0, 2, "Bash(", .{ .fg = pal.text, .bold = true });
    const close = pal.write(theme.strip(w, 0, w.width -| 1), 0, end, if (line.title.len == 0) line.id else line.title, .{ .fg = pal.tool_cmd });
    _ = pal.write(w, 0, close, ")", .{ .fg = pal.text, .bold = true });
    if (w.height == 1) return;
    // The archive facts take the last row: after a cut the saved tail stays
    // put while the observed count and the state keep moving.
    const facts_row: u16 = @intFromBool(line.facts != null and w.height > 2);
    // Decode only the rows that fit.
    const f = &ui.ui.followed;
    const cached = if (line.result) |b| b.preview.items else if (f.id != null and std.meta.eql(f.id.?, id)) f.raw.items else task_view.taskTail(ui, id);
    const shown = task_view.lastRows(try a.alloc([]const u8, w.height - 1 - facts_row), cached);
    _ = kit.dim(pal, w, 1, 2, kit.glyph.elbow);
    if (shown.len == 0) {
        _ = pal.write(w, 1, 5, line.word, .{ .fg = if (line.state == .running) pal.focus else pal.subtle });
    } else for (shown, 1..) |raw, y| {
        _ = pal.write(w, @intCast(y), 5, try Doc.single(a, raw), .{ .fg = pal.text });
    }
    if (facts_row != 0) try detail(ui.lang, pal, a, w, @intCast(@max(shown.len, 1) + 1), 5, w.width, line.facts.?);
}

test "handover: page history covers the adopted overflow range" {
    const p: Progress = .{};
    try std.testing.expect(p.pages.len * 100 >= m.task.max_pending);
}
