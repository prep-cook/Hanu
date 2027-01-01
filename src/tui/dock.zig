//! Geometry and paint for the plan and background rows under the status line.
//! Layout is independent of command lengths, output arrivals and clocks.
const std = @import("std");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const View = @import("view.zig");
const Todo = @import("todo.zig");
const tasks = @import("tasks_view.zig");
const cells = @import("cells.zig");
const kit = @import("ui.zig");
const theme = @import("theme.zig");
const Doc = @import("render_text.zig");
const i18n = @import("i18n.zig");
const counted = @import("turn_status.zig").counted;
const A = std.mem.Allocator;
const Text = []const u8;
const Dock = @This();

top: u16 = 0,
rows: u16 = 0,
inputs: u16 = 0,
commands: bool = true,
count: usize = 0,
unknown: usize = 0,
plan: u16 = 0,
bg: u16 = 0,
split: bool = false,
items: [3]usize = undefined,
more: usize = 0,

/// Above `edge`, keep the last transcript row, then status if present. The
/// editable queue tail takes precedence but leaves room for a header.
pub fn layout(edge: u16, s: *const View, width: u16, keep: u16) Dock {
    var d: Dock = .{ .top = edge, .count = s.hidden_tasks, .unknown = s.hidden_states.get(.unknown) };
    for (s.tasks) |entry| if (entry) |task| {
        d.count += 1;
        d.unknown += @intFromBool(task.state == .unknown);
    };
    const busy = s.status == .working;
    const pane = s.progressShown();
    const open = s.todo.focus() != null;
    const plan = !pane and s.todo.active() and (busy or open);
    const both = plan and d.count != 0;
    d.split = both and width >= 100;
    const room = edge -| keep;
    const reserve: u16 = @intFromBool(room >= 2 and !pane and (plan or d.count != 0));
    d.inputs = @intCast(@min(s.steering.len, 3, room - reserve));
    const free = room - d.inputs;
    if (plan and free != 0) {
        d.plan = 1;
        if (busy and open) d.window(&s.todo, if (both and !d.split) @min(1, free -| 3) else @min(3, free - 1));
    }
    if (!pane and d.count != 0) {
        const space = if (d.split) @min(4, free) else if (both) @min(5, free) - d.plan else free;
        d.bg = @intCast(@min(space, s.tasks.len + 1, d.count + 1));
        // A cut heading would hide the count: status shows `bg N` instead.
        const words = s.words();
        const hidden = d.count + 1 - d.bg;
        const more = if (hidden == 0) 0 else 2 + theme.width(words.more) - 1 + std.fmt.count("{d}", .{hidden});
        if (theme.width(words.background) + more > width) d.bg = 0;
    }
    d.rows = if (d.split) @max(d.plan, d.bg) else d.plan + d.bg;
    d.top -= d.rows + d.inputs;
    return d;
}

/// When the list won't fit, keep the boundary, not the first three items.
/// Omitted completed work is already counted in D/T. Only open items add +N.
fn window(d: *Dock, todo: *const Todo, room: u16) void {
    if (room == 0) return;
    const list = todo.items.items;
    if (list.len <= room) {
        for (0..list.len) |i| d.items[i] = i;
        d.plan += @intCast(list.len);
        return;
    }
    const focus = todo.focus().?;
    var last: ?usize = null;
    for (list, 0..) |it, i| {
        if (it.mark != .done) d.more += 1 else if (i < focus) last = i;
    }
    var n: u16 = 0;
    if (room >= 2) if (last) |i| {
        d.items[n] = i;
        n += 1;
    };
    for (list[focus..], focus..) |it, i| {
        if (n == room) break;
        if (it.mark == .done) continue;
        d.items[n] = i;
        n += 1;
        d.more -= 1;
    }
    d.plan += n;
}

pub fn paint(d: Dock, s: *const View, a: A, w: v.Window, tick: i64) !void {
    const left: u16 = if (w.width < 24) 0 else 2;
    const body = w.child(.{ .x_off = left, .y_off = d.top, .height = d.rows });
    const mid: u16 = @intCast(@as(u32, body.width) * 46 / 100);
    if (d.split) kit.paneDivider(s.palette(), theme.strip(body, mid, 1));
    if (d.plan != 0) try d.paintPlan(s, a, if (d.split) theme.strip(body, 0, mid - 1) else body, tick);
    if (d.bg != 0) {
        const bg = if (d.split) theme.strip(body, mid + 2, body.width) else body.child(.{ .y_off = d.plan });
        try d.paintTasks(s, a, bg, tick);
    }
}

/// Reserve shortcuts before fitting the variable part of the heading.
fn heading(s: *const View, w: v.Window, title: Text, manage: bool, min: u16) v.Window {
    const pal = s.palette();
    const hints = [_]kit.Hint{ .{ .text = "Ctrl+T", .key = kit.ctrl('t') }, .{ .text = "/bg", .target = .command(.bg, null) } };
    const count: usize = if (manage and s.role == .advisor and w.width >= 70) 2 else 1;
    const x = kit.keysRight(pal, w, 0, s.ui.hits, hints[0..count], theme.width(title) + min + 3, .default);
    const line = if (x) |right| theme.strip(w, 0, right -| 1) else w;
    const end = pal.write(line, 0, 0, title, .{ .fg = pal.text, .bold = true });
    return theme.strip(line, @min(line.width, end +| 2), line.width);
}

fn rightCell(pal: *const theme.Palette, line: v.Window, y: u16, text: Text, st: v.Style, min_x: u16, gap: u16) v.Window {
    return if (kit.flushRight(pal, line, y, text, st, min_x)) |at| theme.strip(line, 0, at -| gap) else line;
}

fn paintPlan(d: Dock, s: *const View, a: A, w: v.Window, tick: i64) !void {
    const pal = s.palette();
    const words = s.words();
    const todo = &s.todo;
    const done = todo.done();
    const total = todo.items.items.len;
    const fraction = try a.print("{d}/{d}", .{ done, total });
    const header = heading(s, w, words.plan_title, false, theme.width(fraction));
    const compact = d.plan == 1 and done != total;
    const space = header.width -| theme.width(fraction);
    const bar = @min(12, space -| @as(u16, if (compact and space > 9) 9 else 1));
    var x = kit.progress(pal, header, 0, 0, done, total, bar, .default);
    x = pal.write(header, 0, x + @intFromBool(bar != 0), fraction, .{ .fg = if (done == total) pal.success else pal.text });
    if (compact) {
        const it = todo.items.items[todo.focus().?];
        x = kit.separator(pal, header, 0, x, .default);
        x = pal.write(header, 0, x, kit.glyph.task, .{ .fg = pal.focus });
        _ = pal.write(header, 0, x +| 1, try Doc.single(a, it.text), .{ .fg = pal.text, .bold = it.mark == .current });
    }
    for (d.items[0 .. d.plan - 1], 1..) |i, n| {
        const y: u16 = @intCast(n);
        const it = todo.items.items[i];
        var line = w;
        if (n + 1 == d.plan and d.more != 0)
            line = rightCell(pal, line, y, try counted(a, words.more, d.more), .{ .fg = pal.muted }, 6, 1);
        const current = it.mark == .current;
        const elapsed: ?u64 = if (current) @intCast(@max(0, tick - it.started.?)) else todo.took(i);
        if (elapsed) |ms|
            line = rightCell(pal, line, y, try cells.duration(a, ms), .{ .fg = if (current) pal.focus else pal.muted }, 6, 1);
        kit.todoItem(pal, line, y, 0, it, try Doc.single(a, it.text), true);
    }
}

fn paintTasks(d: Dock, s: *const View, a: A, w: v.Window, tick: i64) !void {
    const pal = s.palette();
    const viewer = &i18n.of(s.lang).viewer;
    const words = s.words();
    var counts = s.hidden_states;
    for (s.tasks) |entry| if (entry) |task| {
        counts.getPtr(task.state).* += 1;
    };
    // Fit whole state counts. A management shortcut must not force a
    // dangling separator or half a state name before the hidden count.
    var storage: [5]Text = undefined;
    var groups: std.ArrayList(Text) = .initBuffer(&storage);
    const State = @FieldType(rt.TaskView, "state");
    for ([_]State{ .unknown, .running, .cancel_requested, .staged, .ready }, [_]Text{ viewer.unknown, viewer.running, viewer.cancelling, viewer.staged, words.ready }) |state, label| {
        const n = counts.get(state);
        if (n != 0) groups.appendAssumeCapacity(try a.print("{d} {s}", .{ n, label }));
    }
    const shown = d.bg - 1;
    const hidden = d.count - shown;
    const suffix = if (hidden != 0) try counted(a, words.more, hidden) else "";
    const tail = if (hidden == 0) 0 else theme.width(suffix) + theme.width(kit.glyph.sep);
    const full = kit.hintWidth(groups.items);
    const manage = d.commands and theme.width(words.background) + 3 + full + tail + kit.hintWidth(&.{ "Ctrl+T", "/bg" }) <= w.width;
    const head = heading(s, w, words.background, manage, @max(theme.width(suffix), 4));
    const room = head.width -| tail;
    const sep: Text = if (full > room and full -| (groups.items.len -| 1) <= room) "  " else kit.glyph.sep;
    const sep_w = theme.width(sep);
    var x: u16 = 0;
    for (groups.items) |group| {
        const at = if (x == 0) 0 else x + sep_w;
        if (at + theme.width(group) > room) break;
        if (x != 0) _ = kit.dim(pal, head, 0, x, sep);
        x = kit.dim(pal, head, 0, at, group);
    }
    if (hidden != 0) {
        if (x != 0) x = kit.separator(pal, head, 0, x, .default);
        _ = kit.dim(pal, head, 0, x, suffix);
    }
    var y: u16 = 1;
    for (&s.tasks) |*entry| {
        if (y > shown) break;
        if (entry.*) |*task| {
            try taskRow(s, a, w, y, task, tick, d.commands);
            y += 1;
        }
    }
}

fn taskRow(s: *const View, a: A, w: v.Window, y: u16, task: *const rt.TaskView, tick: i64, commands: bool) !void {
    const pal = s.palette();
    const viewer = &i18n.of(s.lang).viewer;
    const words = s.words();
    const mark = kit.taskMark(pal, task.state);
    _ = pal.write(w, y, 0, mark.glyph, .{ .fg = mark.color });
    const live = task.state == .running or task.state == .cancel_requested;
    const label = switch (task.state) {
        .unknown => viewer.unknown,
        .running => viewer.running,
        .cancel_requested => if (task.cancel_staged) words.cancel_staged else words.requested,
        .staged => viewer.staged,
        .ready => words.ready,
    };
    const start_ms = if (live and s.status == .working) task.start_ms else null;
    const state: Text = if (start_ms) |start| blk: {
        const elapsed = try cells.duration(a, @intCast(@max(0, tick - start)));
        const limit = if (task.timeout_s % 60 == 0) try a.print("{d}m", .{task.timeout_s / 60}) else try a.print("{d}s", .{task.timeout_s});
        break :blk if (task.state == .running)
            try a.print("{s}/{s}", .{ elapsed, limit })
        else
            try a.print("{s} {s}/{s}", .{ label, elapsed, limit });
    } else label;
    const id = try task.id.text(a);
    const facts = if (task.state == .unknown) null else task.progress;
    if (commands and !task.archive_pending) if (facts) |p| if (p.hasArchive()) {
        if (s.ui.hits) |hits| hits.add(w, y, 0, w.width, .{ .codepoint = 0 }, .command(.pager, task.id));
    };
    var body = theme.strip(w, @min(2, w.width), w.width);
    const fault = if (facts) |p| if (tasks.damaged(p)) p else null else null;
    // Reserve the evidence first, even if both the clock and the ID must go.
    const detail = if (fault) |p| try tasks.faultText(a, s.lang, p, body.width) else "";
    const reserve = theme.width(detail);
    body = rightCell(pal, body, y, state, .{ .fg = mark.color }, reserve + @intFromBool(fault != null), 1);
    body = rightCell(pal, body, y, id, .{ .fg = pal.muted }, reserve + @as(u16, if (fault != null) 2 else 0), 2);
    if (task.state == .unknown) return;
    const cmd = try Doc.single(a, std.mem.sliceTo(&task.command, 0));
    const out = if (live and fault == null) tasks.taskTail(s, task.id) else "";
    if (fault == null and !task.archive_pending) if (facts) |p| if (p.observed_bytes > 0) {
        const min_x = @as(u16, @min(theme.width(cmd), 24)) + @min(theme.width(out), 12) + 4;
        body = rightCell(pal, body, y, try cells.bytes(a, p.observed_bytes), .{ .fg = pal.muted }, min_x, 2);
    };
    const end = body.width;
    const cmd_width = if (fault != null) end -| (reserve + 2) else if (out.len != 0) @min(40, end -| @min(end / 2, theme.width(out) + 2)) else end;
    // A lone ellipsis before the evidence reads like part of the warning.
    const x = if (fault != null and cmd_width < 4 and theme.width(cmd) > cmd_width) 0 else pal.write(theme.strip(body, 0, cmd_width), y, 0, cmd, .{ .fg = pal.text });
    _ = pal.write(body, y, if (x == 0) 0 else x +| 2, if (fault != null) detail else out, .{ .fg = if (fault) |p| tasks.archiveColor(pal, p) else pal.muted });
}
