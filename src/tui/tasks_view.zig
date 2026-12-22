//! Copied task windows, cancellation receipts and the live archive dock.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const i18n = @import("i18n.zig");
const Doc = @import("render_text.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const cells = @import("cells.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const View = @import("view.zig");
const Asked = View.Asked;

/// Copy the runtime's borrowed rows: the window Progress asked for, and from
/// the first slot also the dock's first rows and hidden counts.
pub fn setTasks(s: *View, tasks: rt.TaskViews) !void {
    if (tasks.cursor == s.task_cursor) {
        s.window_len = @min(tasks.rows.len, s.window.len);
        @memcpy(s.window[0..s.window_len], tasks.rows[0..s.window_len]);
        s.window_cursor = tasks.cursor;
        s.window_next = tasks.next;
        for (s.window[0..s.window_len]) |task| try remember(s, task);
    }
    if (tasks.cursor != 0) return;
    s.tasks = @splat(null);
    s.task_version = tasks.version;
    const n = @min(tasks.rows.len, s.tasks.len);
    s.hidden_tasks = tasks.total - n;
    s.hidden_unknown = tasks.unknown;
    for (tasks.rows[0..n], 0..) |task, i| {
        s.tasks[i] = task;
        if (task.state == .unknown) s.hidden_unknown -= 1;
        try remember(s, task);
    }
}

/// Keep a task's command for after its slot settles, evicting the oldest.
fn remember(s: *View, task: rt.TaskView) !void {
    if (mem.sliceTo(&task.command, 0).len == 0 or taskTitle(s, task.id) != null) return;
    if (s.titles.items.len == 128) _ = s.titles.orderedRemove(0);
    try s.titles.append(s.a, .{ .id = task.id, .command = task.command });
}

/// A live task's newest row by full ID: the Progress window, then the dock.
pub fn findTask(s: *const View, id: m.task.Id) ?rt.TaskView {
    for (s.window[0..s.window_len]) |task| if (std.meta.eql(task.id, id)) return task;
    for (s.tasks) |entry| if (entry) |task| if (std.meta.eql(task.id, id)) return task;
    return null;
}

/// A task's settled result cell, which replaces its live row for good.
pub fn settled(s: *const View, id: m.task.Id) ?*const cells.Block {
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const b = &s.blocks.items[i];
        if (b.kind != .background or b.bg == null) continue;
        if (std.meta.eql(m.task.Id.parse(b.id) catch continue, id)) return b;
    }
    return null;
}

/// The dock and Progress need no archive column or row for a silent task.
pub fn visibleArchive(progress: ?m.task.Progress) ?m.task.Progress {
    const p = progress orelse return null;
    return if (p.observed_bytes != 0 or p.log_incomplete or p.cut != null or p.archive_error != null) p else null;
}

/// Narrow rows keep cuts and I/O failures ahead of byte counts.
pub fn archiveText(a: A, lang: m.Language, p: m.task.Progress, brief: bool) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    if (!brief or (p.cut == null and p.archive_error == null)) {
        try @import("panel/pager.zig").writeStatus(w, lang, p);
    } else {
        const words = &i18n.of(lang).viewer;
        if (p.cut) |cause| try w.print("{s} {t}@{d}", .{ words.cut, cause, p.cut_offset.? });
        if (p.archive_error) |err| try w.print("{s}{s}: {t}", .{ if (p.cut != null) kit.glyph.sep else "", i18n.of(lang).chat.io_failure, err });
    }
    return text.written();
}

/// Archive facts in muted, a cut or incomplete log in warning, an I/O failure in error.
pub fn archiveColor(pal: *const theme.Palette, p: m.task.Progress) v.Color {
    if (p.archive_error != null) return pal.@"error";
    return if (p.cut != null or p.log_incomplete) pal.warning else pal.muted;
}

/// The oldest command waiting, when it is of the kind an answer is for.
fn answered(s: *View, list: bool) ?Asked {
    if (s.asked.items.len == 0 or (s.asked.items[0] == .list) != list) return null;
    return s.asked.orderedRemove(0);
}

/// Every command posted has been processed. A cancel still waiting lost its
/// answer to an error, so its tasks still run; nothing waits for a later answer.
pub fn bgSettled(s: *View) !void {
    defer s.asked.clearRetainingCapacity();
    for (s.asked.items) |ask| try failAsk(s, ask);
}

/// Only revoked reservations stop immediately. Ready tasks still get results.
pub fn bgAnswer(s: *View, answer: rt.BgAnswer) !bool {
    const kind = answer.kind;
    if (kind != .discarded) {
        const ask = answered(s, kind == .list) orelse return false;
        if (kind == .finished or kind == .not_found) {
            if (ask != .cancel) return false;
            try stopRow(s, ask.cancel, if (kind == .finished) .already_finished else .cancel_failed);
            return true;
        }
        for (answer.waiting) |id| try s.stopping.put(s.a, id, {});
    }
    for (answer.revoked) |id| try stopRow(s, id, .stopped);
    return kind == .discarded and answer.revoked.len != 0;
}

/// Restore is owner-synchronous. A missing row on one page does not mean
/// the task is gone, and a new task can occupy the same slot.
pub fn dropGoneStops(s: *View, r: *const rt) void {
    var ids = s.stopping.keyIterator();
    while (ids.next()) |id| if (!r.hasTask(id.*)) s.stopping.removeByPtr(id);
}

pub fn bgRefused(s: *View) !void {
    if (s.asked.items.len != 0) try failAsk(s, s.asked.orderedRemove(0));
}

/// A refusal is delivered by the owner or after it joins. For `all` look
/// beyond the dock without changing the page Progress asked for.
fn failAsk(s: *View, ask: Asked) !void {
    switch (ask) {
        .list => {},
        .cancel => |id| try stopRow(s, id, .cancel_failed),
        .all => if (s.owner) |r| {
            var tasks = r.taskWindow(0);
            while (true) {
                for (tasks.rows) |task| try refusedTask(s, task);
                tasks = r.taskWindow(tasks.next orelse break);
            }
        } else for (s.tasks) |entry| if (entry) |task| try refusedTask(s, task),
    }
}

fn refusedTask(s: *View, task: rt.TaskView) !void {
    switch (task.state) {
        .staged, .running, .cancel_requested => try stopRow(s, task.id, .cancel_failed),
        .ready, .unknown => {},
    }
}

/// A background task ended: the cell for a cancel that was waiting on it.
pub fn stopEnded(s: *View, result: m.BackgroundResult) !void {
    const id = m.task.Id.parse(result.id) catch return;
    if (s.stopping.remove(id)) try stopRow(s, id, if (result.status == .cancelled) .stopped else .already_finished);
}

fn stopRow(s: *View, id: m.task.Id, outcome: cells.Stop) !void {
    const what = if (taskTitle(s, id)) |title| try s.a.dupe(u8, title) else try id.text(s.a);
    errdefer s.a.free(what);
    const i = try s.block(.stop, "", false);
    s.blocks.items[i].cmd = what;
    s.blocks.items[i].stop = outcome;
}

/// The remembered command of a background task.
pub fn taskTitle(s: *const View, id: m.task.Id) ?[]const u8 {
    for (s.titles.items) |*t| if (std.meta.eql(t.id, id)) return mem.sliceTo(&t.command, 0);
    return null;
}

/// The last output line of a running task, or "".
pub fn taskTail(s: *const View, id: m.task.Id) []const u8 {
    for (&s.ui.tails) |*t| if (t.id != null and std.meta.eql(t.id.?, id)) return mem.sliceTo(&t.line, 0);
    return "";
}

/// Read the last line of each running task's archive, at most once a second.
pub fn refreshTails(s: *View, a: A, tick: i64) void {
    if (s.session_dir == null) return;
    for (s.tasks, &s.ui.tails) |entry, *t| {
        const task = entry orelse {
            t.* = .{};
            continue;
        };
        if (t.id != null and std.meta.eql(t.id.?, task.id) and tick - t.at < 1000) continue;
        t.* = .{ .id = task.id, .at = tick };
        if (task.state != .running and task.state != .cancel_requested) continue;
        var buf: [4096]u8 = undefined;
        lastLine(a, &t.line, readArchive(s, a, task.id, &buf)) catch continue;
    }
}

/// The end of a task's archive for the Progress follow view, read again at
/// most once a second like the dock's last lines.
pub fn followTask(s: *View, a: A, id: m.task.Id, tick: i64) ![]const u8 {
    const f = &s.ui.followed;
    if (f.id != null and std.meta.eql(f.id.?, id) and tick - f.at < 1000) return f.raw.items;
    f.* = .{ .id = id, .raw = f.raw, .at = tick };
    try f.raw.ensureTotalCapacity(s.a, 16 * 1024);
    f.raw.items.len = readArchive(s, a, id, f.raw.allocatedSlice()[0 .. 16 * 1024]).len;
    return f.raw.items;
}

/// Read only the verified saved prefix by full ID. Reject links and non-files;
/// a FIFO must never block the view mutex.
fn readArchive(s: *const View, a: A, id: m.task.Id, buf: []u8) []const u8 {
    const dir = s.session_dir orelse return "";
    var path: [128]u8 = undefined;
    const name: []const u8, const saved: u64 = if (settled(s, id)) |b|
        .{ b.archive orelse return "", b.bg.?.saved_bytes }
    else blk: {
        const facts = (findTask(s, id) orelse return "").progress orelse return "";
        if (!facts.hasArchive()) return "";
        break :blk .{ m.task.archivePath(&path, id.text(a) catch return "") catch return "", facts.saved_bytes };
    };
    const file = rt.openArchiveAt(s.io, dir, name) catch return "";
    defer file.close(s.io);
    const extent = @min(file.length(s.io) catch return "", saved);
    const n: usize = @intCast(@min(extent, buf.len));
    return buf[0 .. file.readPositionalAll(s.io, buf[0..n], extent - n) catch return ""];
}

/// Last non-blank tail, oldest first. A carriage return redraws the line.
pub fn lastRows(out: [][]const u8, raw: []const u8) [][]const u8 {
    var rest = mem.trimEnd(u8, raw, " \t\r\n");
    var n: usize = 0;
    while (n < out.len and rest.len != 0) : (n += 1) {
        const start = if (mem.findScalarLast(u8, rest, '\n')) |i| i + 1 else 0;
        const line = rest[start..];
        out[out.len - 1 - n] = if (mem.findScalarLast(u8, line, '\r')) |i| line[i + 1 ..] else line;
        rest = rest[0..start -| 1];
    }
    return out[out.len - n ..];
}

/// The last non-blank line of raw output, without SGR or controls, cut on a
/// UTF-8 boundary to fit `dest`.
pub fn lastLine(a: A, dest: []u8, raw: []const u8) !void {
    @memset(dest, 0);
    var one: [1][]const u8 = undefined;
    const rows = lastRows(&one, raw);
    if (rows.len == 0) return;
    const piece = rows[0];
    var d: Doc = .{};
    try d.replace(a, piece);
    const text = mem.trim(u8, mem.sliceTo(d.text.items, '\n'), " \t");
    var stop = @min(text.len, dest.len);
    while (stop > 0 and stop < text.len and text[stop] & 0xc0 == 0x80) stop -= 1;
    @memcpy(dest[0..stop], text[0..stop]);
}

/// Allocate rows upwards from the status line, leaving the last transcript
/// row to the reader. Margins are a property of the remaining viewport.
pub const Dock = struct {
    top: u16 = 0,
    rows: u16 = 0,
    count: usize = 0,
    unknown: usize = 0,
    inputs: u16 = 0,
    commands: bool = true,

    /// Above `edge`, keeping `keep` rows for the transcript and the status row.
    pub fn layout(edge: u16, view: *const View, queued: usize, keep: u16) Dock {
        var d: Dock = .{ .top = edge, .count = view.hidden_tasks, .unknown = view.hidden_unknown };
        for (view.tasks) |entry| if (entry) |task| {
            d.count += 1;
            d.unknown += @intFromBool(task.state == .unknown);
        };
        const room = edge -| keep;
        // Prefer the editable tail, but keep a task row if both can fit.
        const reserve: u16 = @intFromBool(room >= 2 and d.count != 0);
        d.inputs = @intCast(@min(queued, 3, room - reserve));
        d.rows = @intCast(@min(d.count, view.tasks.len + 1, room - d.inputs));
        d.top -= d.rows + d.inputs;
        return d;
    }
};

pub fn taskRows(s: *View, a: A, w: v.Window, d: Dock, tick: i64) !void {
    const pal = s.palette();
    const words = &i18n.of(s.lang).chat;
    const Row = struct { task: m.task.Id, cancel: bool, mark: []const u8, id: []const u8, cmd: []const u8, state: []const u8, word: []const u8, label: []const u8, out: []const u8, facts: ?m.task.Progress, color: v.Color };
    const overflow = d.rows != 0 and d.count > @min(d.rows, s.tasks.len);
    const shown = d.rows - @as(u16, @intFromBool(overflow));
    if (overflow) _ = kit.dim(pal, w, d.top + shown, 0, try a.print("+{d}", .{d.count - shown}));
    const rows = try a.alloc(Row, shown);
    var n: u16 = 0;
    // Columns: mark, id, command, state with its clock, archive facts, last output line.
    var widths: [6]u16 = @splat(0);
    for (&s.tasks) |*entry| {
        if (n == shown) break;
        const task = if (entry.*) |*item| item else continue;
        const live = task.state == .running or task.state == .cancel_requested;
        const timed = live and s.status == .working;
        const elapsed = if (timed) @max(0, tick - task.start_ms.?) else 0;
        const viewer = &i18n.of(s.lang).viewer;
        const facts = if (task.archive_pending) null else visibleArchive(task.progress);
        const label: []const u8 = switch (task.state) {
            .staged => viewer.staged,
            .running => if (timed) viewer.running else words.waiting,
            .ready => words.ready,
            .cancel_requested => if (task.cancel_staged) words.cancel_staged else words.requested,
            .unknown => viewer.unknown,
        };
        const clock = if (task.state == .unknown) "" else if (timed) try a.print(" {s}/{d}s", .{ try cells.duration(a, @intCast(elapsed)), task.timeout_s }) else try a.print(" · {s} {d}s", .{ words.timeout, task.timeout_s });
        const row: Row = .{
            .task = task.id,
            .cancel = task.state == .running or task.state == .staged,
            .mark = if (task.state == .unknown) kit.glyph.warn else kit.glyph.task,
            .id = try task.id.text(a),
            .cmd = try Doc.single(a, mem.sliceTo(&task.command, 0)),
            .state = try a.print("{s}{s}", .{ label, clock }),
            .word = if (timed) try a.print("{s}{s}", .{ label, clock }) else label,
            .label = label,
            .out = if (live) try Doc.single(a, taskTail(s, task.id)) else "",
            .facts = facts,
            .color = switch (task.state) {
                .unknown => pal.@"error",
                .cancel_requested => pal.warning,
                .staged, .ready => pal.subtle,
                .running => pal.focus,
            },
        };
        for ([_][]const u8{ row.mark, row.id, row.cmd, row.state, row.word, row.label }, &widths) |text, *width| width.* = @max(width.*, theme.width(text));
        rows[n] = row;
        n += 1;
    }
    const id_x = widths[0] + 1;
    const cmd_x = id_x + widths[1] + 2;
    const min_cmd = @min(widths[2], 8);
    // Keep archive facts whole before shrinking commands below 8 columns.
    // Drop command and static timeout, abbreviate facts, then drop the live clock.
    var facts_w = try factsWidth(a, s.lang, rows[0..n], false);
    const narrow = facts_w != 0 and cmd_x + min_cmd + 2 + widths[3] + 2 + facts_w > w.width;
    if (narrow) facts_w = try factsWidth(a, s.lang, rows[0..n], true);
    const clocked = !narrow or cmd_x + widths[4] + 2 + facts_w <= w.width;
    const state_w = if (!narrow) widths[3] else if (clocked) widths[4] else widths[5];
    const tail_w: u16 = if (facts_w == 0) 0 else facts_w + 2;
    // One layout for every row: all of them stop short of the first row's
    // hint, which archive facts may displace.
    const reserve = cmd_x + min_cmd + 2 + state_w + tail_w + 2;
    const right = if (n != 0 and w.width >= 60 and w.width -| reserve >= theme.width(words.manage)) w.width - theme.width(words.manage) else w.width;
    if (d.commands and right < w.width) _ = kit.keysRight(pal, w, d.top, s.ui.hits, &.{.{ .text = words.manage, .target = .command(.bg, null) }}, right, .default);
    const line = theme.strip(w, 0, if (right == w.width) right else right - 2);
    // The command gives way first, down to 8 columns, to keep the state whole.
    const cmd_w = if (narrow) 0 else @max(@min(widths[2], 40, line.width -| (cmd_x + 2 + widths[3] + tail_w)), min_cmd);
    const state_x = if (cmd_w == 0) cmd_x else cmd_x + cmd_w + 2;
    const facts_x = state_x + state_w + 2;
    for (rows[0..n], 0..) |row, i| {
        const y = d.top + @as(u16, @intCast(i));
        _ = pal.write(line, y, 0, row.mark, .{ .fg = row.color });
        _ = pal.write(line, y, id_x, row.id, .{ .fg = pal.subtle });
        if (cmd_w != 0) _ = pal.write(theme.strip(line, 0, cmd_x + cmd_w), y, cmd_x, row.cmd, .{ .fg = pal.text });
        const edge = pal.write(line, y, state_x, if (!narrow) row.state else if (clocked) row.word else row.label, .{ .fg = row.color });
        if (row.facts) |p| _ = pal.write(line, y, facts_x, try archiveText(a, s.lang, p, narrow), .{ .fg = archiveColor(pal, p) });
        const out_x = @max(edge, state_x + state_w) + 2 + tail_w;
        var end = out_x;
        if (row.out.len != 0 and line.width > edge + 4 + tail_w) end = kit.dim(pal, line, y, out_x, row.out) +| 2;
        // Use only the blank space after the last output; never shrink a column.
        // A click on the row opens the task's log, read only.
        if (d.commands and row.facts != null) if (s.ui.hits) |hits| hits.add(line, y, 0, @min(end, line.width), .{ .codepoint = 0 }, .command(.pager, row.task));
        if (!d.commands or end >= line.width) continue;
        var hints: [2]kit.Hint = undefined;
        var count: usize = 0;
        if (row.cancel) {
            // Only typing it cancels a task.
            hints[count] = .{ .text = try a.print("/bg cancel {s}", .{row.id}) };
            count += 1;
        }
        if (row.facts != null) {
            hints[count] = .{ .text = try a.print("/pager {s}", .{row.id}), .target = .command(.pager, row.task) };
            count += 1;
        }
        _ = kit.keysRight(pal, line, y, s.ui.hits, hints[0..count], end, .default);
    }
}

fn factsWidth(a: A, lang: m.Language, rows: anytype, brief: bool) !u16 {
    var width: u16 = 0;
    for (rows) |row| if (row.facts) |p| {
        width = @max(width, theme.width(try archiveText(a, lang, p, brief)));
    };
    return width;
}
