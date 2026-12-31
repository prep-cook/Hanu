//! Copied task windows, cancellation receipts and verified archive tails.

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
const TaskState = @FieldType(rt.TaskView, "state");

/// Copy the runtime's borrowed rows: the window Progress asked for, and from
/// the first slot also the dock's highest-priority rows and hidden counts.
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
    // The owner window is in slot order. Stable priority buckets keep that
    // order and, importantly, select before limiting the dock to four tasks.
    var n: usize = 0;
    s.hidden_states = .initFill(0);
    for (0..4) |rank| for (tasks.rows) |task| {
        if (priority(task.state) != rank) continue;
        if (n < s.tasks.len) {
            s.tasks[n] = task;
            n += 1;
            if (tasks.cursor != s.task_cursor) try remember(s, task);
        } else s.hidden_states.getPtr(task.state).* += 1;
    };
    s.hidden_tasks = tasks.total - n;
    // Owner totals include slots beyond the bounded window.
    if (tasks.total > tasks.rows.len) {
        inline for (std.enums.values(TaskState)) |state| {
            var count = @field(tasks, @tagName(state));
            for (s.tasks) |entry| if (entry) |task| {
                count -|= @intFromBool(task.state == state);
            };
            const hidden = s.hidden_states.getPtr(state);
            hidden.* = @max(hidden.*, count);
        }
    }
}

pub fn priority(state: TaskState) u8 {
    return switch (state) {
        .unknown => 0,
        .running, .cancel_requested => 1,
        .staged => 2,
        .ready => 3,
    };
}

/// Keep a task's command for after its slot settles, evicting the oldest.
fn remember(s: *View, task: rt.TaskView) !void {
    if (task.state == .unknown or mem.sliceTo(&task.command, 0).len == 0 or taskTitle(s, task.id) != null) return;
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
    var it = mem.reverseIterator(s.blocks.items);
    while (it.nextPtr()) |b| {
        if (b.kind != .background or b.bg == null) continue;
        if (std.meta.eql(m.task.Id.parse(b.id) catch continue, id)) return b;
    }
    return null;
}

pub fn damaged(p: m.task.Progress) bool {
    return p.log_incomplete or p.cut != null or p.archive_error != null;
}

/// The dock and Progress need no archive column or row for a silent task.
pub fn visibleArchive(progress: ?m.task.Progress) ?m.task.Progress {
    const p = progress orelse return null;
    return if (p.observed_bytes != 0 or damaged(p)) p else null;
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

/// Try a short cut label before sacrificing counts or the incomplete flag.
/// Both the cause and the independent I/O stage survive on tighter rows.
pub fn faultText(a: A, lang: m.Language, p: m.task.Progress, room: u16) ![]const u8 {
    const full = try archiveText(a, lang, p, false);
    if (theme.width(full) <= room) return full;
    const words = &i18n.of(lang).viewer;
    // A long byte count alone must never hide the only evidence of loss.
    if (p.cut == null and p.archive_error == null) return a.print("({s})", .{words.incomplete});
    const brief = try archiveText(a, lang, p, true);
    const counts = try a.print("{s} {d}/{d} B" ++ kit.glyph.sep, .{ words.saved, p.saved_bytes, p.observed_bytes });
    const flag = if (p.log_incomplete) try a.print(" ({s})", .{words.incomplete}) else "";
    if (p.cut) |cause| if (p.archive_error) |err| {
        const compact = try a.print("{s}{s} {t}@{d}" ++ kit.glyph.sep ++ "{s}: {t}{s}", .{ counts, words.cut, cause, p.cut_offset.?, words.io_failure, err, flag });
        if (theme.width(compact) <= room) return compact;
    };
    const used = theme.width(brief);
    const counts_w = theme.width(counts);
    const flag_w = theme.width(flag);
    if (counts_w +| used <= room)
        return a.print("{s}{s}{s}", .{ counts, brief, if (counts_w +| used +| flag_w <= room) flag else "" });
    return if (used +| flag_w <= room) try a.print("{s}{s}", .{ brief, flag }) else brief;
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
    for (&s.ui.tails) |*t| if (t.id) |tid| if (std.meta.eql(tid, id)) return mem.sliceTo(&t.line, 0);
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
        if (t.id) |tid| if (std.meta.eql(tid, task.id) and tick - t.at < 1000) continue;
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
    if (f.id) |fid| if (std.meta.eql(fid, id) and tick - f.at < 1000) return f.raw.items;
    f.* = .{ .id = id, .raw = f.raw, .at = tick };
    try f.raw.ensureTotalCapacity(s.a, 16 * 1024);
    f.raw.items.len = readArchive(s, a, id, f.raw.allocatedSlice()[0 .. 16 * 1024]).len;
    return f.raw.items;
}

/// Read only the verified saved prefix by full ID. Reject links and non-files;
/// a FIFO must never block the view mutex.
fn readArchive(s: *const View, a: A, id: m.task.Id, buf: []u8) []const u8 {
    var path: [128]u8 = undefined;
    const name: []const u8, const saved: u64 = if (settled(s, id)) |b|
        .{ b.archive orelse return "", b.bg.?.saved_bytes }
    else blk: {
        const facts = (findTask(s, id) orelse return "").progress orelse return "";
        if (!facts.hasArchive()) return "";
        break :blk .{ m.task.archivePath(&path, id.text(a) catch return "") catch return "", facts.saved_bytes };
    };
    return readPrefix(s, name, saved, buf);
}

fn readPrefix(s: *const View, name: []const u8, saved: u64, buf: []u8) []const u8 {
    const dir = s.session_dir orelse return "";
    if (saved == 0) return "";
    const file = rt.openArchiveAt(s.io, dir, name) catch return "";
    defer file.close(s.io);
    const extent = @min(file.length(s.io) catch return "", saved);
    const n: usize = @intCast(@min(extent, buf.len));
    return buf[0 .. file.readPositionalAll(s.io, buf[0..n], extent - n) catch return ""];
}

/// A result owns a sanitized tail. Never look up the slot (it may already
/// have been reused), read beyond the verified prefix or reopen during paint.
pub fn hydrate(s: *View, b: *cells.Block) !void {
    const facts = b.bg orelse return;
    if (!facts.hasArchive()) return;
    const path = b.archive orelse return;
    var name: [128]u8 = undefined;
    if (!mem.eql(u8, path, m.task.archivePath(&name, b.id) catch return)) return;
    var buf: [4096]u8 = undefined;
    const raw = readPrefix(s, path, facts.saved_bytes, &buf);
    if (raw.len == 0) return;
    var scratch = std.heap.ArenaAllocator.init(s.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    // Decode before filtering: an SGR-only line is blank, not a tail row.
    var clean: Doc = .{};
    var input = mem.splitScalar(u8, raw, '\n');
    while (input.next()) |line| {
        try clean.append(a, visibleLine(line));
        try clean.append(a, "\n");
    }
    var lines: [5][]const u8 = undefined;
    const max: usize = if (b.state == .ok) 3 else 5;
    for (lastRows(lines[0..max], clean.text.items)) |row| {
        if (b.logical_lines != 0) try b.preview.append(s.a, '\n');
        try b.preview.appendSlice(s.a, row);
        b.logical_lines += 1;
    }
}

fn visibleLine(raw: []const u8) []const u8 {
    const line = mem.trimEnd(u8, raw, "\r");
    return if (mem.findScalarLast(u8, line, '\r')) |i| line[i + 1 ..] else line;
}

/// Last non-blank tail, oldest first. A carriage return redraws the line.
pub fn lastRows(out: [][]const u8, raw: []const u8) [][]const u8 {
    var lines = mem.splitBackwardsScalar(u8, raw, '\n');
    var n: usize = 0;
    while (n < out.len) {
        const visible = visibleLine(lines.next() orelse break);
        if (mem.trim(u8, visible, " \t").len == 0) continue;
        n += 1;
        out[out.len - n] = mem.trimEnd(u8, visible, " \t");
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
    const text = mem.trim(u8, try Doc.single(a, rows[0]), " \t");
    const stop = m.utf8PrefixEnd(text, dest.len);
    @memcpy(dest[0..stop], text[0..stop]);
}
