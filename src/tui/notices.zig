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
    try out.appendSlice(s.a, w.interrupted);
    if (event.action != .cancel) try out.print(s.a, " (/{t})", .{event.action});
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

/// Full diagnostics in the transcript.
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

/// A `/bg` list has one row per task and a second one only for a damaged log.
pub fn bgAnswer(a: A, s: *const View, answer: @import("hanu_runtime").BgAnswer) !Text {
    const w = s.words();
    const viewer = &i18n.of(s.lang).viewer;
    const list = switch (answer.kind) {
        .requested => return w.bg_requested,
        .finished => return w.bg_finished,
        .not_found => return w.bg_not_found,
        .discarded => return w.bg_discarded,
        .list => answer.list,
    };
    const turn = @import("turn_status.zig");
    const Row = struct { cols: [3]Text, command: Text, progress: ?m.task.Progress };
    const rows = try a.alloc(Row, list.rows.len + list.recent.len);
    for (list.rows, rows[0..list.rows.len]) |*task, *row| row.* = .{
        .cols = .{
            try task.id.text(a),
            switch (task.state) {
                .unknown => viewer.unknown,
                .staged => viewer.staged,
                .running => viewer.running,
                .ready => w.ready,
                .cancel_requested => w.requested,
            },
            if (task.start_ms) |start| try elapsed(a, @intCast(@max(0, s.now() - start))) else "",
        },
        .command = std.mem.sliceTo(&task.command, 0),
        .progress = task.progress,
    };
    for (list.recent, rows[list.rows.len..]) |result, *row| row.* = .{
        // A long cause is whole on the settlement card; here it would push out every row's command.
        .cols = .{ result.id, try kit.cut(a, try resultState(a, s.lang, result), 20), try elapsed(a, result.duration_ms) },
        .command = if (m.task.Id.parse(result.id) catch null) |id| tasks.taskTitle(s, id) orelse "" else "",
        .progress = result.progress(),
    };
    // Measure display columns, not UTF-8 bytes, once across the bounded page.
    var widths: [3]u16 = @splat(0);
    for (rows) |row| for (&widths, row.cols) |*width, col| {
        width.* = @max(width.*, theme.width(col));
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try turn.counted(a, if (list.running == 1) w.bg_running_one else w.bg_running, list.running));
    for (rows, 0..) |row, n| {
        try out.append(a, '\n');
        for (widths, row.cols, 0..) |width, col, i| {
            const pad = width - theme.width(col);
            if (i == 2) try out.appendNTimes(a, ' ', pad);
            try out.appendSlice(a, col);
            try out.appendNTimes(a, ' ', if (i == 2) 2 else pad + 2);
        }
        try out.appendSlice(a, row.command);
        if (row.progress) |p| if (tasks.damaged(p)) try out.print(a, "\n  {s}", .{try tasks.archiveText(a, s.lang, p, false)});
        if (n + 1 == list.rows.len and list.total > n + 1) try out.print(a, "\n{s}", .{try turn.counted(a, w.more, list.total - n - 1)});
    }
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
