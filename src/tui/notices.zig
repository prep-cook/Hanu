//! Chat-only host notices. Keep the model's receipts and user data verbatim.
const std = @import("std");
const m = @import("hanu_model");
const i18n = @import("i18n.zig");
const tasks = @import("tasks_view.zig");
const cells = @import("cells.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const View = @import("view.zig");
const A = std.mem.Allocator;
const Text = []const u8;

pub fn interrupted(s: *const View, event: m.Interruption) !Text {
    if (s.lang == .en) return m.feedback.interrupted(s.a, event);
    const w = s.words();
    const viewer = &i18n.of(s.lang).viewer;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(s.a);
    try out.print(s.a, "{s} (/{t})", .{ w.interrupted, event.action });
    for (event.calls) |call| {
        const label: Text, const state: Text = switch (call.state) {
            .cancelled => .{ w.cancel_warning, w.stopped },
            .not_started => .{ w.never_started, w.not_started },
            .ok => .{ w.result_available, w.call_ok },
            .failed => .{ w.result_available, viewer.failed },
            .timed_out => .{ w.result_available, w.timeout },
            .handed_to_background => .{ w.result_available, w.call_bg },
            .queued, .running, .unknown => unreachable,
        };
        try out.print(s.a, "\n  {s}：Bash {f} · {s}", .{ label, std.json.fmt(call.call_id, .{}), state });
        if (call.state == .handed_to_background) {
            try out.print(s.a, " · {s}", .{call.task_id.?});
        } else if (call.state != .not_started) {
            if (call.code) |code| try out.print(s.a, " · {s} {d}", .{ viewer.exit, code }) else try out.print(s.a, " · {s}", .{w.no_exit});
            try out.print(s.a, " · {d}ms · {d} B", .{ call.ms, call.bytes });
            if (call.archive) |path| try out.print(s.a, " · {s} {f}", .{ viewer.archive, std.json.fmt(path, .{}) });
            if (call.log_incomplete) try out.print(s.a, " · {s}", .{w.incomplete_output});
        }
        try out.print(s.a, " · {f}", .{std.json.fmt(call.command, .{})});
    }
    try out.print(s.a, "\n{s}", .{if (event.action == .rewind or event.action == .clear) viewer.navigation else w.workspace});
    return out.toOwnedSlice(s.a);
}

pub fn pending(a: A, lang: m.Language, intents: []const m.Intent) !Text {
    const w = &i18n.of(lang).chat;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, w.pending);
    for (intents) |v| {
        try out.print(a, "\n  call_id={f}", .{std.json.fmt(v.call_id, .{})});
        if (v.cwd.len != 0) try out.print(a, " cwd={f}", .{std.json.fmt(v.cwd, .{})});
        if (v.command.len != 0) try out.print(a, " command={f}", .{std.json.fmt(v.command, .{})});
    }
    try out.print(a, "\n{s}", .{w.check_effects});
    return out.items;
}

pub fn edit(s: *const View, e: m.EditSummary) !Text {
    const w = s.words();
    const viewer = &i18n.of(s.lang).viewer;
    return s.a.print("{s} · {s} {d} → {d} · {s} {d} → {d} · {s} {d} · {s} {d}, {s} {d} · {s} {d}", .{
        w.context_edited, viewer.byte_unit, e.before_bytes, e.after_bytes, w.rows, e.before_rows, e.after_rows, w.notes, e.after_notes, w.removed, e.users_removed, w.added, e.users_added, w.altered, e.tools_altered,
    });
}

fn resultState(a: A, lang: m.Language, r: m.BackgroundResult) !Text {
    const w = &i18n.of(lang).chat;
    const state = switch (r.status) {
        .exited => w.exited,
        .timeout => w.timeout,
        .signaled => w.signaled,
        .cancelled => w.stopped,
        .spawn_failed => w.spawn_failed,
    };
    if (r.exit_code) |code| return a.print("{s} {d}", .{ state, code });
    if (r.signal) |sig| return a.print("{s}: {s} {d}", .{ state, w.signal, sig });
    if (r.cause) |cause| return a.print("{s}: {s}", .{ state, cause });
    return state;
}

fn elapsed(a: A, ms: u64) !Text {
    return if (ms < 1000) a.print("{d}ms", .{ms}) else cells.duration(a, ms);
}

pub fn resultLabel(a: A, lang: m.Language, r: m.BackgroundResult) !Text {
    const p = r.progress();
    const size = if (tasks.damaged(p)) try tasks.archiveText(a, lang, p, false) else if (p.observed_bytes != 0) try cells.bytes(a, p.observed_bytes) else "";
    return a.print("{s} · {s} · {s}{s}{s}", .{ r.id, try resultState(a, lang, r), try elapsed(a, r.duration_ms), if (size.len == 0) "" else kit.glyph.sep, size });
}

/// Full diagnostics in the transcript and the recent-results section of /bg.
pub fn background(a: A, lang: m.Language, r: m.BackgroundResult) !Text {
    const w = &i18n.of(lang).chat;
    const viewer = &i18n.of(lang).viewer;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} · {s} #{d} · {s} · {s}", .{
        r.id, w.origin, @backingInt(r.origin_head), try resultState(a, lang, r), try elapsed(a, r.duration_ms),
    });
    if (r.duration_ms >= 1000) try out.print(a, " ({d}ms)", .{r.duration_ms});
    try out.print(a, " · {s}{s}{s}", .{ try tasks.archiveText(a, lang, r.progress(), false), if (r.archive != null) "\n" else kit.glyph.sep, r.archive orelse w.no_archive });
    if (lang == .en) {
        try out.print(a, "{s}\n{s}", .{ try m.feedback.headroom(a, r.headroom), try m.feedback.facts(a, r.finish) });
        return out.items;
    }
    if (r.headroom) |h| {
        const limit = if (h.limit) |n| try a.print("{d}", .{n}) else viewer.unknown;
        const use = if (h.use) |n| try a.print("{d}", .{n}) else viewer.unknown;
        try out.print(a, "\n{s}：limit={s}, use={s}, need={d}, reserve={d}", .{ w.fd, limit, use, h.need, m.task.Headroom.reserve });
    }
    if (r.finish) |f| {
        try out.print(a, "\n{s}：{d}\n{s}：{s} {s} / {s}", .{ viewer.running, f.running, w.memory, w.available, try m.feedback.gib(a, viewer.unknown, f.memory.available), try m.feedback.gib(a, viewer.unknown, f.memory.total) });
    } else try out.print(a, "\n{s}：{s}\n{s}：{s}", .{ viewer.running, viewer.unknown, w.memory, viewer.unknown });
    return out.items;
}

pub fn bgAnswer(a: A, lang: m.Language, answer: @import("hanu_runtime").BgAnswer) !Text {
    const w = &i18n.of(lang).chat;
    const viewer = &i18n.of(lang).viewer;
    const list = switch (answer.kind) {
        .requested => return w.bg_requested,
        .finished => return w.bg_finished,
        .not_found => return w.bg_not_found,
        .discarded => return w.bg_discarded,
        .list => answer.list,
    };
    const turn = @import("turn_status.zig");
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} · {s}", .{ try turn.counted(a, w.bg_count, list.total), list.branch });
    if (list.max_tasks != 0) try out.print(a, " · background.max_tasks={d}", .{list.max_tasks});
    try out.print(a, " · {s}: {d}", .{ viewer.running, list.running });
    // Measure display columns, not UTF-8 bytes, once across the bounded page.
    const columns = try a.alloc([5]Text, list.rows.len);
    var widths: [5]u16 = @splat(0);
    for (list.rows, columns) |row, *cols| {
        cols.* = .{
            try a.print("{s} {d}", .{ w.slot, row.slot }),
            try row.id.text(a),
            switch (row.state) {
                .unknown => viewer.unknown,
                .staged => viewer.staged,
                .running => viewer.running,
                .ready => w.ready,
                .cancel_requested => if (lang == .en) @tagName(row.state) else w.requested,
            },
            if (row.state == .unknown) "" else try a.print("{s} #{d}", .{ w.origin, @backingInt(row.origin) }),
            if (row.state == .unknown) "" else try elapsed(a, @intCast(@max(0, row.elapsed_ms))),
        };
        for (&widths, cols) |*width, col| width.* = @max(width.*, theme.width(col));
    }
    for (list.rows, columns) |row, cols| {
        try out.append(a, '\n');
        for (widths, cols, 0..) |width, col, i| {
            const pad = width - theme.width(col);
            if (i == 4) try out.appendNTimes(a, ' ', pad);
            try out.appendSlice(a, col);
            try out.appendNTimes(a, ' ', if (i == 4) 2 else pad + 2);
        }
        if (row.state == .unknown) {
            try out.appendSlice(a, try turn.substitute(a, w.lost, cols[1]));
        } else if (row.progress) |p| {
            try out.print(a, "{s} · {s}", .{ try tasks.archiveText(a, lang, p, false), row.archive orelse w.no_archive });
        } else try out.appendSlice(a, w.archive_pending);
    }
    if (list.total > list.rows.len) try out.print(a, "\n{s}", .{try turn.counted(a, w.more, list.total - list.rows.len)});
    for (list.recent) |result| try out.print(a, "\n\n{s}", .{try background(a, lang, result)});
    return out.items;
}

/// A refused command's error name in plain words; other diagnostics unchanged.
pub fn plain(s: *const View, text: []const u8) []const u8 {
    const w = s.words();
    for ([_][2]Text{
        .{ "NotCommittedBoundary", w.no_rewind_point },
        .{ "TaskUnavailable", w.bg_unavailable },
        .{ "Turn active; /ack-effects refused", w.ack_busy },
        .{ "No pending effects to acknowledge", w.ack_none },
        .{ "Unsettled background receipts; reopen before /ack-effects", w.ack_receipts },
    }) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
    return text;
}
