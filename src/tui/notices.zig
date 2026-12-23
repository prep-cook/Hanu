//! Chat-only host notices. Keep the model's receipts and user data verbatim.
const std = @import("std");
const m = @import("hanu_model");
const i18n = @import("i18n.zig");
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
        const label = switch (call.state) {
            .cancelled => w.cancel_warning,
            .not_started => w.never_started,
            .ok, .failed, .timed_out, .handed_to_background => w.result_available,
            .queued, .running, .unknown => unreachable,
        };
        const state = switch (call.state) {
            .cancelled => w.stopped,
            .not_started => w.not_started,
            .ok => w.call_ok,
            .failed => viewer.failed,
            .timed_out => w.timeout,
            .handed_to_background => w.call_bg,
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
    try out.print(s.a, "\n{s}", .{viewer.navigation});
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

/// Allocated in the projection's temporary arena, not in the task ledger.
pub fn background(a: A, lang: m.Language, r: m.BackgroundResult) !Text {
    if (lang == .en) return m.feedback.background(a, r);
    const w = &i18n.of(lang).chat;
    const viewer = &i18n.of(lang).viewer;
    const state = switch (r.status) {
        .exited => w.exited,
        .timeout => w.timeout,
        .signaled => w.signaled,
        .cancelled => w.stopped,
        .spawn_failed => w.spawn_failed,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} {s} · {s} #{d} · {s}", .{ w.bg, r.id, w.origin, @backingInt(r.origin_head), state });
    if (r.exit_code) |code| try out.print(a, "：{d}", .{code}) else if (r.signal) |sig| try out.print(a, "：{s} {d}", .{ w.signal, sig }) else if (r.cause) |cause| try out.print(a, "：{s}", .{cause});
    const archive = try @import("tasks_view.zig").archiveText(a, lang, r.progress(), false);
    try out.print(a, " · {d}ms · {s} · {s}", .{ r.duration_ms, archive, r.archive orelse w.no_archive });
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
    for (list.rows) |row| {
        const id = try row.id.text(a);
        const state = switch (row.state) {
            .unknown => {
                try out.print(a, "\n{s}", .{try turn.substitute(a, w.lost, id)});
                continue;
            },
            .staged => viewer.staged,
            .running => viewer.running,
            .ready => w.ready,
            .cancel_requested => if (lang == .en) @tagName(row.state) else w.requested,
        };
        try out.print(a, "\n{s} {d} {s} {s} · {s} #{d} · {d}ms · ", .{ w.slot, row.slot, id, state, w.origin, @backingInt(row.origin), row.elapsed_ms });
        if (row.progress) |p| {
            try out.print(a, "{s} · {s}", .{ try @import("tasks_view.zig").archiveText(a, lang, p, false), row.archive orelse w.no_archive });
        } else try out.appendSlice(a, w.archive_pending);
    }
    if (list.total > list.rows.len) try out.print(a, "\n+{d}", .{list.total - list.rows.len});
    for (list.recent) |result| try out.print(a, "\n{s}", .{try background(a, lang, result)});
    return out.items;
}

/// A refused command's error name in plain words; other diagnostics unchanged.
pub fn plain(s: *const View, text: []const u8) []const u8 {
    if (std.mem.eql(u8, text, "NotCommittedBoundary")) return s.words().no_rewind_point;
    if (std.mem.eql(u8, text, "TaskUnavailable")) return s.words().bg_unavailable;
    if (std.mem.eql(u8, text, "Turn active; /ack-effects refused")) return s.words().ack_busy;
    if (std.mem.eql(u8, text, "No pending effects to acknowledge")) return s.words().ack_none;
    if (std.mem.eql(u8, text, "Unsettled background receipts; reopen before /ack-effects")) return s.words().ack_receipts;
    return text;
}
