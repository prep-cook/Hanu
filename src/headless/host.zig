const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Heartbeat = @import("heartbeat.zig");
const HeadlessHost = @This();
const Status = std.meta.Tag(m.ProgramStatus);
pub const schema = 2;

pub fn writeJson(out: *Io.Writer, event: anytype) !void {
    try out.print("{f}\n", .{std.json.fmt(event, .{})});
    try out.flush();
}

pub const Outcome = struct {
    code: u8,
    status: []const u8,
    reason: m.StopReason,
    failure: ?anyerror = null,
    handoff: ?rt.HandoffPaths = null,
    note_file: ?[]const u8 = null,
    handoff_error: ?[]const u8 = null,

    fn detail(o: Outcome, a: std.mem.Allocator, r: *const rt) ?[]const u8 {
        return switch (o.failure orelse return null) {
            error.EmptyAnswer => "the last response has no answer text",
            error.ProviderFailed => r.provider_error,
            // Every write that can fail a turn goes to the session directory.
            error.NoSpaceLeft => r.sessionDir().realPathFileAlloc(r.io, ".", a) catch null,
            else => null,
        };
    }

    pub fn unknown(o: Outcome) bool {
        return if (o.failure) |err| err == error.EffectsUnknown else false;
    }

    pub fn limited(result: anyerror!void, terminal: ?Status, hit: ?m.LimitKind, hard: bool, deadline: bool) Outcome {
        var out = of(result, terminal);
        if (out.failure) |err| if (err != error.LimitReached) return out;
        if (deadline or (hard and hit == .time)) return .{ .code = 124, .status = "cancelled", .reason = .timeout };
        if (out.reason == .cancelled) return out;
        const kind = hit orelse return out;
        if (hard) out = .{ .code = 3, .status = "blocked", .reason = .done };
        out.reason = switch (kind) {
            .time => .timeout,
            .cost => .cost_limit,
            .turns => .turn_limit,
        };
        return out;
    }

    pub fn of(result: anyerror!void, terminal: ?Status) Outcome {
        if (result) |_| return .{ .code = 0, .status = if (terminal) |tag| @tagName(tag) else "done", .reason = .done } else |err| return switch (err) {
            error.Canceled => .{ .code = 130, .status = "cancelled", .reason = .cancelled },
            error.EffectsUnknown => .{ .code = 4, .status = "error", .reason = .@"error", .failure = err },
            else => .{ .code = 1, .status = if (terminal == .blocked) "blocked" else "error", .reason = .@"error", .failure = err },
        };
    }
};

/// Running a turn again repeats its commands, so a failure after one has its own code.
pub fn failureCode(code: u8, commanded: bool) u8 {
    return if (code == 1 and commanded) 5 else code;
}

pub const Limits = struct {
    max_turns: ?u32,
    max_cost_microusd: ?u64,
    timeout_ms: ?u64,
    hard: bool,
    cost_enforced: ?bool,

    pub fn of(l: m.Limits, priced: bool) ?Limits {
        if (l.max_turns == null and l.max_cost_microusd == null and l.timeout_ms == null and !l.hard) return null;
        return .{ .max_turns = l.max_turns, .max_cost_microusd = l.max_cost_microusd, .timeout_ms = l.timeout_ms, .hard = l.hard, .cost_enforced = if (l.max_cost_microusd != null) priced else null };
    }
};

a: std.mem.Allocator,
io: Io,
out: *Io.Writer,
err: *Io.Writer,
tty: ?*Io.Writer,
host: []const u8,
json: bool,
// Never nest these locks. A blocked stream must not prevent cancellation.
turn_lock: Io.Mutex = .init,
changed: Io.Condition = .init,
stream_lock: Io.Mutex = .init,
heartbeat: Heartbeat = .{},
terminal_status: ?Status = null,
dropped_after_tool: bool = false,
/// The last response finished without text to print.
unanswered: bool = false,
window_warned: bool = false,
/// Input of the last response that completed in this process.
measured: ?u64 = null,
limits: ?Limits = null,
turn_usage: m.Spend = .{},
models: Models = .{},
calls_in_batch: usize = 0,
answer: std.ArrayList(u8) = .empty,
// Execution is serial. Only retain the most recent call, never borrowed
// preview bytes: runtime repeats tool_call immediately before tool_started.
call: std.ArrayList(u8) = .empty,
id_len: usize = 0,

pub fn observer(v: *HeadlessHost) rt.Observer {
    return .{ .ptr = v, .receive = emit, .charged = charge, .notifyIdle = notifyIdle };
}

const Models = struct {
    requested: []const u8 = "",
    served: rt.ServedModel = .{},
    pending: bool = false,

    fn plain(models: *const Models, a: std.mem.Allocator) ![]const u8 {
        if (models.served.name()) |name| {
            if (std.mem.eql(u8, models.requested, name)) return a.print("model={s}", .{name});
        }
        return a.print("requested={s} served={s}", .{ models.requested, models.served.name() orelse "?" });
    }
};

// Only response budgets carry model metadata. Navigation and startup also emit budgets.
const ResponseBudget = struct {
    budget: m.Budget,
    models: *const Models,

    pub fn jsonStringify(b: ResponseBudget, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(m.Budget).@"struct".field_names) |field| {
            try j.objectField(field);
            try j.write(@field(b.budget, field));
        }
        try j.objectField("requested_model");
        try j.write(b.models.requested);
        try j.objectField("model");
        try j.write(b.models.served.name());
        try j.endObject();
    }
};

pub fn charge(ptr: *anyopaque, usage: m.MeterSnapshot, served: ?rt.ServedModel) void {
    const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
    v.turn_usage.include(usage, served != null);
    if (served) |model| {
        v.models.served = model;
        v.models.pending = true;
        v.measured = usage.input;
    }
}

// The producer released the mailbox. Serialize with the predicate check
// and changed.wait, never with stream writes or a worker join.
fn notifyIdle(ptr: *anyopaque) void {
    const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
    v.turn_lock.lockUncancelable(v.io);
    defer v.turn_lock.unlock(v.io);
    v.changed.broadcast(v.io);
}

pub fn start(v: *HeadlessHost, engine: *rt, version: []const u8, resumed: bool, forked_from: ?[]const u8, handoff: ?*rt.HandoffRun) !void {
    var ar = std.heap.ArenaAllocator.init(v.a);
    defer ar.deinit();
    const a = ar.allocator();
    const meta = engine.position();
    const effects = try engine.effects(a);
    const recent = try engine.recent(a);
    const restored = if (engine.budget.context_edits == 0) &.{} else (try engine.replay(a)).edits;
    if (v.json) {
        try writeJson(v.out, .{ .start = .{
            .schema = schema,
            .version = version,
            .model = engine.opts.model,
            .effort = engine.opts.reasoning_effort,
            .session_id = engine.opts.session_id,
            .cwd = engine.launch_path,
            .role = engine.opts.identity.role,
            .resumed = resumed,
            .forked_from = forked_from,
            .head = @backingInt(meta.head),
            .branch = meta.branch,
            .branches = meta.branches,
            .meter = meta.usage,
            .budget = engine.budget,
            .restored_edits = restored,
            .unknown_effects = effects.intents,
            .unknown_bg = effects.missing,
            .recent_bg = recent,
            .auto_rerun = false,
            .limits = v.limits,
            .handoff_dir = if (handoff) |info| info.dir else null,
            .handoff_note = engine.note_file != null,
            .note_file = engine.note_file,
        } });
    } else {
        try v.line(a, try a.print("[session {s}] branch={s} head=#{d}", .{ engine.opts.session_id, meta.branch, @backingInt(meta.head) }));
        if (effects.intents.len != 0) try v.line(a, try m.feedback.pendingEffects(a, effects.intents));
        for (effects.missing) |p| try v.line(a, try m.feedback.unknownBackground(a, p.id));
        for (recent) |result| try v.plain(a, .{ .background_result = .{ .result = result } });
        for (restored) |edit| {
            try v.err.print("[restored #{d}] ", .{@backingInt(edit.node)});
            try v.plain(a, .{ .context_edited = edit.summary });
        }
        try v.plain(a, .{ .budget = engine.budget });
        try v.err.flush();
    }
}

fn line(v: *HeadlessHost, a: std.mem.Allocator, text: []const u8) !void {
    try v.err.writeAll(try proto.printable(a, text));
    try v.err.writeByte('\n');
    v.heartbeat.wrote(v.io);
}

// Best effort: an unwritten line never fails the turn.
fn retryLine(v: *HeadlessHost, a: std.mem.Allocator, r: @FieldType(rt.Report, "retrying")) void {
    var buf: [512]u8 = undefined;
    const text = proto.printable(a, r.reason) catch return;
    const row = std.fmt.bufPrint(&buf, "[retry {d}/{d}] in {d}ms · {s}\n", .{ r.attempt, r.max_attempts, r.wait_ms, text[0..m.utf8PrefixEnd(text, 400)] }) catch return;
    v.tryLine(row);
}

/// Write to stderr only if it takes the line now. The caller holds the stream lock.
pub fn tryLine(v: *HeadlessHost, row: []const u8) void {
    const fd = v.heartbeat.fd orelse return;
    if (Heartbeat.writeNow(fd, v.err, row)) v.heartbeat.wrote(v.io);
}

fn finishAnswer(v: *HeadlessHost, w: *Io.Writer) !void {
    if (v.answer.items.len == 0) return;
    try w.writeAll(v.answer.items);
    try w.writeByte('\n');
    try w.flush();
    v.answer.clearRetainingCapacity();
    v.heartbeat.wrote(v.io);
}

/// Say once per process that a measured input exceeds the context window.
/// A budget from history does not count.
fn windowWarning(v: *HeadlessHost, a: std.mem.Allocator, b: m.Budget) ?[]const u8 {
    const used = b.last_in orelse return null;
    if (v.window_warned or used != v.measured or b.last_stale or b.capacity == 0 or used <= b.capacity) return null;
    v.window_warned = true;
    return a.print("input {d} exceeds the context window {d}", .{ used, b.capacity }) catch null;
}

fn plain(v: *HeadlessHost, a: std.mem.Allocator, e: rt.Report) !void {
    const text = switch (e) {
        .connecting => {
            v.calls_in_batch = 0;
            return v.finishAnswer(v.err);
        },
        .tool_call => |c| {
            v.calls_in_batch += 1;
            v.call.clearRetainingCapacity();
            try v.call.appendSlice(v.a, c.call_id); // provider caps IDs at 256 bytes
            v.id_len = c.call_id.len;
            const cmd = c.args.command;
            if (cmd.len <= 4096) return v.call.appendSlice(v.a, cmd);
            const end = m.utf8PrefixEnd(cmd, 4096 - "…".len);
            try v.call.appendSlice(v.a, cmd[0..end]);
            return v.call.appendSlice(v.a, "…");
        },
        .rollback => return v.call.clearRetainingCapacity(),
        .tool_summary => |r| blk: {
            defer v.call.clearRetainingCapacity();
            const bytes = v.call.items;
            const match = bytes.len >= v.id_len and std.mem.eql(u8, bytes[0..v.id_len], r.id);
            break :blk try m.feedback.toolLine(a, .{
                .call_id = r.id,
                .command = if (match) bytes[v.id_len..] else "",
                .state = if (r.task_id != null) .handed_to_background else m.CallState.terminal(r.code, r.timed_out, r.cancelled),
                .task_id = r.task_id,
                .code = r.code,
                .bytes = r.bytes,
                .ms = r.ms,
                .archive = r.archive,
                .log_incomplete = r.log_incomplete,
            });
        },
        // emit() has made the text printable.
        .answer => |text| {
            if (v.calls_in_batch == 0) return v.answer.appendSlice(v.a, text);
            try v.err.print("{s}\n", .{text});
            return v.heartbeat.wrote(v.io);
        },
        .background_result => |settled| try m.feedback.background(a, settled.result),
        .effects_unknown => |lost| try m.feedback.unknownBackground(a, lost.bg_id),
        .turn_incomplete => |turn| {
            v.call.clearRetainingCapacity();
            if (turn.text.len != 0) try v.line(a, turn.text);
            try v.line(a, try a.print("[{s} · {s}]", .{ m.feedback.incomplete(turn.stop_reason), turn.reason }));
            for (turn.calls) |call| try v.line(a, try m.feedback.toolLine(a, .{
                .call_id = call.call_id,
                .command = call.args.command,
                .state = .not_started,
            }));
            return;
        },
        .interrupted => |event| blk: {
            // The line before it, from .reconciled, names the action and its effect.
            var facts: std.ArrayList(u8) = .empty;
            try facts.appendSlice(a, "Interrupted");
            try m.feedback.appendInterrupted(&facts, a, event.calls);
            break :blk facts.items;
        },
        .reconciled => |nav| blk: {
            v.call.clearRetainingCapacity();
            // A signal or a time limit cancels too, so do not name a command nobody typed.
            break :blk try a.print("[{s}{t}] branch={s} head=#{d} · {s}", .{ if (nav.action == .cancel) "" else "/", nav.action, nav.branch, @backingInt(nav.head), m.feedback.scope(nav.action) });
        },
        .effects_resolved => |ack| try a.print("[effects acknowledged: {d}] branch={s} head=#{d} · " ++ m.feedback.workspace, .{ ack.cleared, ack.branch, @backingInt(ack.head) }),
        .status => |st| switch (st) {
            .done => |done| try a.print("[done] {s}", .{done.msg orelse return}),
            .blocked => |blocked| try a.print("[blocked: {t}] {s}", .{ blocked.kind, blocked.msg orelse "" }),
            .@"error" => |err| try a.print("[error] {s}", .{err.msg orelse ""}),
            .idle, .working => return,
        },
        .context_edited => |edit| if (m.feedback.editWarning(edit)) |warning|
            try a.print("[warning] {s} · {s} in TUI · execution facts remain in session.jsonl", .{ try m.feedback.editSummary(a, edit), warning })
        else
            try m.feedback.editSummary(a, edit),
        .budget => |b| try a.print("[budget] {s} · input share {s}{s}", .{
            try m.feedback.budgetSummary(a, b), try m.feedback.inputShare(a, b),
            if (v.models.pending) try a.print(" · {s}", .{try v.models.plain(a)}) else "",
        }),
        .limit => |l| if (l.kind == .cost and !l.known) "[limit] cost unknown" else try a.print("[limit] {t} reached", .{l.kind}),
        .feedback_ack => |ack| if (ack.saved) return else try a.print("[warning] feedback {s}: {s}", .{ ack.id, ack.@"error" orelse "failed" }),
        .diagnostic => |msg| {
            if (std.mem.eql(u8, msg, m.feedback.picture_omitted)) return v.tryLine("[warning] " ++ m.feedback.picture_omitted ++ "\n");
            const why = if (std.mem.eql(u8, msg, "NotCommittedBoundary")) ": no committed point has this ID" else "";
            std.log.warn("{s}{s}", .{ try proto.printable(a, msg), why });
            return v.heartbeat.wrote(v.io);
        },
        else => return,
    };
    try v.line(a, text);
}

pub fn emit(ptr: *anyopaque, e: rt.Report) !void {
    if (e == .published) return; // frontend bookkeeping, not part of the headless output
    const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
    v.stream_lock.lockUncancelable(v.io);
    defer v.stream_lock.unlock(v.io);
    v.heartbeat.observe(v.io, e);
    if (e == .turn_incomplete) v.dropped_after_tool = e.turn_incomplete.stop_reason == .stream_dropped_after_tool;
    if (e == .status) switch (e.status) {
        .done, .blocked, .@"error" => v.terminal_status = std.meta.activeTag(e.status),
        .working => v.terminal_status = null, // a settlement pause can precede work
        .idle => {},
    };
    var ar = std.heap.ArenaAllocator.init(v.a);
    defer ar.deinit();
    const a = ar.allocator();
    const answer = if (e == .answer) try proto.printable(a, e.answer) else "";
    switch (e) {
        .connecting => v.unanswered = true,
        .answer => v.unanswered = m.isBlank(answer),
        .retrying => |r| if (!v.json) v.retryLine(a, r),
        else => {},
    }
    if (e == .background_result) v.models.pending = false;
    defer if (e == .budget) {
        v.models.pending = false;
    };
    const over = if (e == .budget) v.windowWarning(a, e.budget) else null;
    if (v.json) {
        if (e == .budget and v.models.pending) {
            try writeJson(v.out, .{ .budget = ResponseBudget{ .budget = e.budget, .models = &v.models } });
        } else try writeJson(v.out, e);
        if (over) |text| try writeJson(v.out, rt.Report{ .diagnostic = text });
        v.heartbeat.wrote(v.io);
    } else {
        try v.plain(a, if (e == .answer) .{ .answer = answer } else e);
        try v.err.flush();
        if (over) |text| v.tryLine(a.print("[warning] {s}\n", .{text}) catch return);
    }
    if (v.tty) |w| {
        switch (e) {
            .status => |s| try w.writeAll(try proto.status(a, s)),
            .cwd => |cwd| {
                try w.writeAll(try proto.cwd(a, v.host, cwd));
                try w.writeAll(try proto.title(a, try a.print("hanu · {s}", .{cwd})));
            },
            else => return,
        }
        try w.flush();
    }
}

pub fn finish(v: *HeadlessHost, outcome: Outcome, duration_ms: u64, turn: u64, r: *const rt, crossed: []const m.LimitKind) !void {
    const costs = if (v.json) r.costs() else null; // Scan the ledger before taking the stream lock.
    v.stream_lock.lockUncancelable(v.io);
    defer v.stream_lock.unlock(v.io);
    v.models.pending = false;
    var ar = std.heap.ArenaAllocator.init(v.a);
    defer ar.deinit();
    const a = ar.allocator();
    const detail = outcome.detail(a, r);
    if (costs) |cost| return writeJson(v.out, .{ .result = .{
        .schema = schema,
        .turn = turn,
        .status = outcome.status,
        .stop_reason = outcome.reason,
        .effects_unknown = outcome.unknown(),
        .@"error" = if (outcome.failure) |err| @errorName(err) else null,
        .error_detail = detail,
        .limits_crossed = crossed,
        .cost_own = cost.own,
        .cost_children = cost.children,
        .cost_total = cost.total,
        .input_tokens = v.turn_usage.input,
        .output_tokens = v.turn_usage.output,
        .cached_tokens = v.turn_usage.cached,
        .cost_microusd = v.turn_usage.cost_microusd,
        .duration_ms = duration_ms,
        .session_id = r.opts.session_id,
        .head = @backingInt(r.position().head),
        .limits = v.limits,
        .handoff = outcome.handoff,
        .handoff_error = outcome.handoff_error,
        .note_file = outcome.note_file,
        .requested_model = v.models.requested,
        .model = v.models.served.name(),
    } });
    try v.finishAnswer(if (outcome.code == 0) v.out else v.err);
    try v.line(a, try a.print("[result] status={s} {s}", .{ outcome.status, try v.models.plain(a) }));
    try v.err.flush();
    if (outcome.failure) |err| {
        try v.err.print("error: {t}", .{err});
        if (detail) |text| try v.err.print(": {s}", .{try proto.printable(a, text)});
        try v.err.writeByte('\n');
        try v.err.flush();
        v.heartbeat.wrote(v.io);
    }
}
