//! Deterministic session export and bounded run handoffs from a salvaged lineage.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const fs = @import("files.zig");
const scan = @import("scan.zig");
const TurnFiles = @import("journal.zig").TurnFiles;

/// One entry per command in the lineage, or one marker per unverified batch on it.
pub const Command = struct {
    line: u64,
    node: ?u64 = null,
    command: ?[]const u8 = null,
    description: ?[]const u8 = null,
    task_id: ?[]const u8 = null,
    exit_code: ?u8 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    duration_ms: u64 = 0,
    log_incomplete: bool = false,
    incomplete: bool = false,
};

/// A deterministic record of what a session did, built without a model call.
pub const Export = struct {
    session_id: []const u8,
    status: ?[]const u8,
    meta_error: ?[]const u8,
    complete: bool,
    launch_path: ?[]const u8,
    git_branch: ?[]const u8,
    git_worktree: ?[]const u8,
    git_common_dir: ?[]const u8,
    forked_from: ?[]const u8,
    role: ?m.Role,
    model: ?[]const u8,
    branch: ?[]const u8,
    head: ?u64,
    usage: ?m.MeterSnapshot,
    usage_by_model: std.json.ArrayHashMap(m.Spend),
    commands: []const Command,
    background: []const m.BackgroundResult,
    changed_files: []const TurnFiles,
    last_answer: ?[]const u8,
    incomplete: []const scan.Bad,
};

pub fn exportOf(a: A, id: []const u8, sv: *const scan.Salvage) !Export {
    var usage_by_model: std.json.ArrayHashMap(m.Spend) = .{};
    var commands: std.ArrayList(Command) = .empty;
    var background: std.ArrayList(m.BackgroundResult) = .empty;
    var changed_files: std.ArrayList(TurnFiles) = .empty;
    var answer: ?[]const u8 = null;
    var marked: ?usize = null;
    for (sv.lineage) |step| {
        const b = sv.batches[step.batch];
        if (!b.verified) {
            if (marked != step.batch) try commands.append(a, .{ .line = b.line, .incomplete = true });
            marked = step.batch;
            continue;
        }
        if (b.turn_files) |f| if (step.node.id == f.head) try changed_files.append(a, f);
        switch (step.node.kind) {
            .background_result => |result| try background.append(a, result),
            .tool_exec => |tool| {
                var row: Command = .{ .line = b.line, .node = @backingInt(step.node.id) };
                inline for (.{ "command", "description", "task_id", "exit_code", "timed_out", "cancelled", "duration_ms", "log_incomplete" }) |key|
                    @field(row, key) = @field(tool, key);
                try commands.append(a, row);
            },
            .model_turn => |turn| {
                if (turn.assistant_text.len != 0) answer = try turn.projectedText(a);
                if (turn.status == .completed) {
                    const row = try usage_by_model.map.getOrPutValue(a, turn.model, .{});
                    row.value_ptr.include(turn.usage, true);
                }
            },
            else => {},
        }
    }
    const init = sv.root();
    const md = sv.meta;
    return .{
        .session_id = id,
        .status = if (md) |v| @tagName(v.status) else null,
        .meta_error = sv.meta_error,
        .complete = sv.complete,
        .launch_path = if (init) |v| v.initial_shell.cwd else null,
        .git_branch = if (md) |v| v.git_branch else null,
        .git_worktree = if (md) |v| v.git_worktree else null,
        .git_common_dir = if (md) |v| v.git_common_dir else null,
        .forked_from = sv.forkedFrom(),
        .role = if (md) |v| v.role orelse .agent else null,
        .model = if (init) |v| v.model else null,
        .branch = if (md) |v| v.branch else null,
        .head = if (md) |v| @backingInt(v.head) else null,
        .usage = if (md) |v| v.usage else null,
        .usage_by_model = usage_by_model,
        .commands = commands.items,
        .background = background.items,
        .changed_files = changed_files.items,
        .last_answer = answer,
        .incomplete = sv.bad,
    };
}

const Usage = struct { own: m.Spend, children_cost_microusd: ?u64, elapsed_ms: u64 };

pub const RunFacts = struct {
    launch_path: []const u8,
    start_head: u64,
    stop_reason: m.StopReason,
    status: []const u8,
    effects_unknown: bool,
    limits_crossed: []const m.LimitKind,
    usage: Usage,
    ledger_truncated: bool = false,
    changed_files: ?m.ChangedFiles = null,
    changed_files_error: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

pub const Handoff = struct {
    schema: u8 = 1,
    session_id: []const u8,
    launch_path: []const u8,
    @"resume": []const u8,
    head: ?u64,
    start_head: u64,
    branch: ?[]const u8,
    status: []const u8,
    stop_reason: m.StopReason,
    effects_unknown: bool,
    limits_crossed: []const m.LimitKind,
    usage: Usage,
    ledger_truncated: bool = false,
    commands: []const Command,
    commands_omitted: usize,
    changed_files: ?m.ChangedFiles,
    changed_files_error: ?[]const u8,
    last_answer: ?[]const u8,
    note: ?[]const u8,
    complete: bool,
    incomplete: []const scan.Bad,
    meta_error: ?[]const u8,
};

pub fn handoffOf(a: A, id: []const u8, sv: *const scan.Salvage, run: RunFacts) !Handoff {
    const e = try exportOf(a, id, sv);
    const omitted = e.commands.len -| 200;
    const cwd = try mem.replaceOwned(u8, a, run.launch_path, "'", "'\\''");
    return .{
        .session_id = id,
        .launch_path = run.launch_path,
        .@"resume" = try a.print("hanu -C '{s}' --resume {s}", .{ cwd, id }),
        .head = e.head,
        .start_head = run.start_head,
        .branch = e.branch,
        .status = run.status,
        .stop_reason = run.stop_reason,
        .effects_unknown = run.effects_unknown,
        .limits_crossed = run.limits_crossed,
        .usage = run.usage,
        .ledger_truncated = run.ledger_truncated,
        .commands = e.commands[omitted..],
        .commands_omitted = omitted,
        .changed_files = run.changed_files,
        .changed_files_error = run.changed_files_error,
        .last_answer = e.last_answer,
        .note = run.note,
        .complete = e.complete,
        .incomplete = e.incomplete,
        .meta_error = e.meta_error,
    };
}

fn renderJson(w: *Io.Writer, e: anytype) !void {
    try std.json.Stringify.value(e, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

fn heading(w: *Io.Writer, e: anytype, status: []const u8) !void {
    try w.print("# Session {s}\n\n- Status: {s}\n- Complete: {s}\n", .{ e.session_id, status, if (e.complete) "yes" else "no" });
    if (e.meta_error) |err| try w.print("- Meta: unreadable ({s})\n", .{err});
    if (e.branch) |b| try w.print("- Branch: {s}, head {?d}\n", .{ b, e.head });
}

pub fn render(w: *Io.Writer, e: Export, markdown: bool) !void {
    if (!markdown) return renderJson(w, e);
    try heading(w, e, e.status orelse "unknown");
    try w.print("- Launch path: {s}\n- Role: {s}\n- Model: {s}\n", .{ e.launch_path orelse "unknown", if (e.role) |r| @tagName(r) else "unknown", e.model orelse "unknown" });
    if (e.usage) |u| try w.print("- Usage: {d} turns; tokens in {d}, cached {d}, out {d}\n", .{ u.turn, u.input, u.cached, u.output });
    var rows = e.usage_by_model.map.iterator();
    while (rows.next()) |row| {
        const u = row.value_ptr;
        var buf: [24]u8 = undefined;
        try w.writeAll("  - ");
        try escaped(w, row.key_ptr.*);
        try w.print(": {d} turns; tokens in {d}, cached {d}, out {d}; cost {s}{s}\n", .{ u.turns, u.input, u.cached, u.output, if (u.estimated) "~" else "", m.feedback.dollars(&buf, u.cost_microusd) });
    }
    if (e.background.len != 0) try w.writeAll("\n## Background tasks\n");
    for (e.background) |result| {
        if (result.validate()) |_| {
            try w.print("- {s} · {t} · {s} · ", .{ result.id, result.status, result.archive orelse "no archive" });
            try m.feedback.writeArchiveStatus(w, result.progress());
            try w.writeByte('\n');
        } else |_| try w.writeAll("- invalid background result\n");
    }
    try tail(w, e, 0);
}

fn handoffMarkdown(w: *Io.Writer, e: Handoff) !void {
    try heading(w, e, e.status);
    try w.print("- Stop reason: {t}\n- Effects unknown: {}\n- Launch path: ", .{ e.stop_reason, e.effects_unknown });
    try escaped(w, e.launch_path);
    try w.writeAll("\n- Resume: `");
    try escaped(w, e.@"resume");
    try w.print("`\n- Start head: {d}\n", .{e.start_head});
    for (e.limits_crossed) |kind| try w.print("- Limit crossed: {t}\n", .{kind});
    const u = e.usage.own;
    var buf: [24]u8 = undefined;
    try w.print("- Usage: {d} turns; tokens in {d}, cached {d}, out {d}; cost {s}{s}; elapsed {d} ms\n", .{ u.turns, u.input, u.cached, u.output, if (u.estimated) "~" else "", m.feedback.dollars(&buf, u.cost_microusd), e.usage.elapsed_ms });
    try w.print("- Children: {s}\n", .{m.feedback.dollars(&buf, e.usage.children_cost_microusd)});
    if (e.ledger_truncated) try w.writeAll("- Agent ledger truncated at 256 entries.\n");
    if (e.note) |note| try w.print("\n## Agent note\n\n{s}\n", .{note});
    try w.writeAll("\n## Changed files\n\n");
    if (e.changed_files) |files| {
        try w.print("HEAD: {s} to {s}\n", .{ files.git_head_start orelse "unborn", files.git_head_end orelse "unborn" });
        for (files.paths) |p| {
            try w.print("- {s} `", .{p.status});
            try escaped(w, p.path);
            try w.writeAll(if (p.preexisting) "` (preexisting)\n" else "`\n");
        }
        if (files.truncated) try w.writeAll("List truncated.\n");
    } else try w.print("Unavailable: {s}\n", .{e.changed_files_error orelse "unknown"});
    try tail(w, e, e.commands_omitted);
}

fn escaped(w: *Io.Writer, text: []const u8) !void {
    for (text) |b| switch (b) {
        '|' => try w.writeAll("\\|"),
        '`' => try w.writeByte('\''),
        '\n', '\r' => try w.writeByte(' '),
        else => try w.writeByte(b),
    };
}

fn tail(w: *Io.Writer, e: anytype, omitted: usize) !void {
    try w.writeAll("\n## Commands\n\n");
    if (omitted > 0) try w.print("{d} earlier commands omitted.\n\n", .{omitted});
    if (e.commands.len == 0) try w.writeAll("None.\n") else {
        try w.writeAll("| Line | Node | Result | Command |\n|---|---|---|---|\n");
        for (e.commands) |cmd| {
            if (cmd.incomplete) {
                try w.print("| {d} | - | incomplete | (this batch failed verification) |\n", .{cmd.line});
                continue;
            }
            try w.print("| {d} | {?d} | ", .{ cmd.line, cmd.node });
            if (cmd.task_id) |id| {
                try w.writeAll("handed to background · ");
                try escaped(w, id);
            } else if (cmd.cancelled) try w.writeAll("cancelled") else if (cmd.timed_out) try w.writeAll("timeout") else if (cmd.exit_code) |code| try w.print("exit {d}", .{code}) else try w.writeAll("no exit code");
            try w.writeAll(" | `");
            try escaped(w, cmd.command orelse "");
            try w.writeAll("` |\n");
        }
    }
    try w.print("\n## Last answer\n\n{s}\n", .{e.last_answer orelse "None."});
    if (e.incomplete.len != 0) {
        try w.writeAll("\n## Incomplete lines\n\n");
        for (e.incomplete) |bad| try w.print("- line {d}: {s}\n", .{ bad.line, bad.reason });
    }
}

pub fn writeHandoff(a: A, io: Io, dir: Io.Dir, stem: []const u8, h: Handoff) !void {
    var buffer: Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    const md = try a.print("{s}.md", .{stem});
    try handoffMarkdown(&buffer.writer, h);
    errdefer dir.deleteFile(io, md) catch {};
    try fs.atomic(io, dir, md, buffer.written());
    buffer.writer.end = 0;
    try renderJson(&buffer.writer, h);
    try fs.atomic(io, dir, try a.print("{s}.json", .{stem}), buffer.written());
}
