//! A renderer and input source for the same runtime that a TUI can drive.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");

const schema = 2;
const Status = std.meta.Tag(m.ProgramStatus);

pub const Launch = struct {
    version: []const u8,
    heartbeat_ms: ?u64 = null,
    heartbeat_fd: ?posix.fd_t = null,
    handoff: bool = true,
    handoff_dir: ?[]const u8 = null,
    handoff_note: bool = false,
    resumed: bool = false,
    forked_from: ?[]const u8 = null,
    started: ?*bool = null,
    prompt: ?[]const u8 = null,
    json: bool = false,
    in: Io.File = Io.File.stdin(),
    out: *Io.Writer,
    err: *Io.Writer,
};

pub fn startCode(err: anyerror) u8 {
    return switch (err) {
        error.MissingCredential => 77,
        error.BudgetExhausted => 3,
        error.InvalidCommand, error.TuiOnly, error.CostUnenforceable, error.InvalidRunLimit, error.CrossWorktree => 2,
        else => 1,
    };
}

pub fn writeStartError(out: *Io.Writer, err: anyerror) !void {
    try writeStartMessage(out, err, if (err == error.MissingCredential) "missing credential; no request sent" else @errorName(err));
}

pub fn writeStartMessage(out: *Io.Writer, err: anyerror, message: []const u8) !void {
    try out.print("{f}\n", .{std.json.fmt(.{ .start_error = .{
        .schema = schema,
        .code = @errorName(err),
        .message = message,
    } }, .{})});
    try out.flush();
}

const Outcome = struct {
    code: u8,
    status: []const u8,
    reason: m.StopReason,
    failure: ?anyerror = null,
    handoff: ?rt.HandoffPaths = null,
    note_file: ?[]const u8 = null,
    handoff_error: ?[]const u8 = null,

    fn detail(o: Outcome, r: *const rt) ?[]const u8 {
        const err = o.failure orelse return null;
        return if (err == error.ProviderFailed) r.provider_error else null;
    }

    fn unknown(o: Outcome) bool {
        return if (o.failure) |err| err == error.EffectsUnknown else false;
    }

    fn limited(result: anyerror!void, terminal: ?Status, hit: ?m.LimitKind, hard: bool, deadline: bool) Outcome {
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

    fn of(result: anyerror!void, terminal: ?Status) Outcome {
        if (result) |_| return .{ .code = 0, .status = if (terminal) |tag| @tagName(tag) else "done", .reason = .done } else |err| return switch (err) {
            error.Canceled => .{ .code = 130, .status = "cancelled", .reason = .cancelled },
            error.EffectsUnknown => .{ .code = 4, .status = "error", .reason = .@"error", .failure = err },
            else => .{ .code = 1, .status = if (terminal == .blocked) "blocked" else "error", .reason = .@"error", .failure = err },
        };
    }
};

const Limits = struct {
    max_turns: ?u32,
    max_cost_microusd: ?u64,
    timeout_ms: ?u64,
    hard: bool,
    cost_enforced: ?bool,

    fn of(l: m.Limits, priced: bool) ?Limits {
        if (l.max_turns == null and l.max_cost_microusd == null and l.timeout_ms == null and !l.hard) return null;
        return .{ .max_turns = l.max_turns, .max_cost_microusd = l.max_cost_microusd, .timeout_ms = l.timeout_ms, .hard = l.hard, .cost_enforced = if (l.max_cost_microusd != null) priced else null };
    }
};

const HeadlessHost = struct {
    a: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    tty: ?*Io.Writer,
    host: []const u8,
    json: bool,
    turn_lock: Io.Mutex = .init,
    changed: Io.Condition = .init,
    stream_lock: Io.Mutex = .init,
    heartbeat_ms: ?u64 = null,
    heartbeat_fd: ?posix.fd_t = null,
    last_write_ms: std.atomic.Value(i64) = .init(0),
    phase: enum { model, tool, retry_wait, settling } = .model,
    phase_ms: i64 = 0,
    tool_id: [64]u8 = undefined,
    tool_len: usize = 0,
    terminal_status: ?Status = null,
    dropped_after_tool: bool = false,
    limits: ?Limits = null,
    turn_usage: m.Spend = .{},
    calls_in_batch: usize = 0,
    answer: std.ArrayList(u8) = .empty,
    // Execution is serial. Only retain the most recent call, never borrowed
    // preview bytes: runtime repeats tool_call immediately before tool_started.
    call: std.ArrayList(u8) = .empty,
    id_len: usize = 0,

    fn observer(v: *HeadlessHost) rt.Observer {
        return .{ .ptr = v, .receive = emit, .charged = if (v.json) charge else null, .notifyIdle = notifyIdle };
    }

    fn charge(ptr: *anyopaque, usage: m.MeterSnapshot, complete: bool) void {
        const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
        v.turn_usage.include(usage, complete);
    }

    // The producer released the mailbox. Serialize with the predicate check
    // and changed.wait, never with stream writes or a worker join.
    fn notifyIdle(ptr: *anyopaque) void {
        const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
        v.turn_lock.lockUncancelable(v.io);
        defer v.turn_lock.unlock(v.io);
        v.changed.broadcast(v.io);
    }

    fn wrote(v: *HeadlessHost) void {
        if (v.heartbeat_ms != null) v.last_write_ms.store(Io.Clock.awake.now(v.io).toMilliseconds(), .monotonic);
    }

    fn line(v: *HeadlessHost, a: std.mem.Allocator, text: []const u8) !void {
        try v.err.writeAll(try proto.printable(a, text));
        try v.err.writeByte('\n');
        v.wrote();
    }

    fn finishAnswer(v: *HeadlessHost, w: *Io.Writer) !void {
        if (v.answer.items.len == 0) return;
        try w.writeAll(v.answer.items);
        try w.writeByte('\n');
        try w.flush();
        v.answer.clearRetainingCapacity();
        v.wrote();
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
                var end: usize = 4096 - "…".len;
                while (end > 0 and cmd[end] & 0xc0 == 0x80) end -= 1;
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
                    .state = m.CallState.terminal(r.code, r.timed_out, r.cancelled),
                    .code = r.code,
                    .bytes = r.bytes,
                    .ms = r.ms,
                    .archive = r.archive,
                    .log_incomplete = r.log_incomplete,
                });
            },
            .answer => |text| blk: {
                if (v.calls_in_batch != 0) break :blk text;
                return v.answer.appendSlice(v.a, try proto.printable(a, text));
            },
            .background_result => |result| try m.feedback.background(a, result),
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
            .interrupted => |event| try m.feedback.interrupted(a, event),
            .reconciled => |nav| blk: {
                v.call.clearRetainingCapacity();
                break :blk try a.print("[/{t}] branch={s} head=#{d} · " ++ m.feedback.navigation, .{ nav.action, nav.branch, @backingInt(nav.head) });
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
            .budget => |b| try a.print("[budget] {s} · input share {s}", .{ try m.feedback.budgetSummary(a, b), try m.feedback.inputShare(a, b) }),
            .limit => |l| if (l.kind == .cost and !l.known) "[limit] cost unknown" else try a.print("[limit] {t} reached", .{l.kind}),
            .diagnostic => |msg| {
                std.log.warn("{s}", .{try proto.printable(a, msg)});
                return v.wrote();
            },
            else => return,
        };
        try v.line(a, text);
    }

    fn emit(ptr: *anyopaque, e: rt.Report) !void {
        if (e == .published) return; // frontend bookkeeping, not part of the headless output
        const v: *HeadlessHost = @ptrCast(@alignCast(ptr));
        v.stream_lock.lockUncancelable(v.io);
        defer v.stream_lock.unlock(v.io);
        if (v.heartbeat_ms != null) {
            const phase: @TypeOf(v.phase) = switch (e) {
                .connecting => .model,
                .tool_started => |id| blk: {
                    v.tool_len = @min(id.len, v.tool_id.len);
                    while (v.tool_len > 0 and v.tool_len < id.len and id[v.tool_len] & 0xc0 == 0x80) v.tool_len -= 1;
                    @memcpy(v.tool_id[0..v.tool_len], id[0..v.tool_len]);
                    break :blk .tool;
                },
                .retrying => .retry_wait,
                .tool_finished, .answer, .interrupted, .turn_incomplete => .settling,
                else => v.phase,
            };
            if (phase != v.phase or e == .tool_started) v.phase_ms = Io.Clock.awake.now(v.io).toMilliseconds();
            v.phase = phase;
        }
        if (e == .turn_incomplete) v.dropped_after_tool = e.turn_incomplete.stop_reason == .stream_dropped_after_tool;
        if (e == .status) switch (e.status) {
            .done, .blocked, .@"error" => v.terminal_status = std.meta.activeTag(e.status),
            .working => v.terminal_status = null, // a settlement pause can precede work
            .idle => {},
        };
        var ar = std.heap.ArenaAllocator.init(v.a);
        defer ar.deinit();
        const a = ar.allocator();
        if (v.json) {
            try v.out.print("{f}\n", .{std.json.fmt(e, .{})});
            try v.out.flush();
            v.wrote();
        } else {
            try v.plain(a, e);
            try v.err.flush();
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

    fn writeResult(v: *HeadlessHost, outcome: Outcome, duration_ms: u64, turn: u64, r: *const rt, crossed: []const m.LimitKind) !void {
        const cost = r.costs();
        v.stream_lock.lockUncancelable(v.io);
        defer v.stream_lock.unlock(v.io);
        try v.out.print("{f}\n", .{std.json.fmt(.{ .result = .{
            .schema = schema,
            .turn = turn,
            .status = outcome.status,
            .stop_reason = outcome.reason,
            .effects_unknown = outcome.unknown(),
            .@"error" = if (outcome.failure) |err| @errorName(err) else null,
            .error_detail = outcome.detail(r),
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
        } }, .{})});
        try v.out.flush();
    }

    fn finishPlain(v: *HeadlessHost, outcome: Outcome, r: *const rt) !void {
        v.stream_lock.lockUncancelable(v.io);
        defer v.stream_lock.unlock(v.io);
        try v.finishAnswer(if (outcome.code == 0) v.out else v.err);
        if (outcome.failure) |err| {
            try v.err.print("error: {t}", .{err});
            if (outcome.detail(r)) |detail| try v.err.print(": {s}", .{detail});
            try v.err.writeByte('\n');
            try v.err.flush();
            v.wrote();
        }
    }
};

const Pending = struct {
    command: rt.Command,
    text: ?[]const u8 = null,
    for_start: bool = false,

    fn copy(a: std.mem.Allocator, cmd: rt.Command) !Pending {
        return switch (cmd) {
            .steer => |text| blk: {
                const owned = try a.dupe(u8, text);
                break :blk .{ .command = .{ .steer = owned }, .text = owned };
            },
            .branch => |branch| blk: {
                const owned = try a.dupe(u8, branch.name);
                break :blk .{ .command = .{ .branch = .{ .name = owned, .head = branch.head } }, .text = owned };
            },
            else => .{ .command = cmd },
        };
    }

    fn free(p: Pending, a: std.mem.Allocator) void {
        if (p.text) |text| a.free(text);
    }
};

const Controller = struct {
    r: *rt,
    v: *HeadlessHost,
    pending: [rt.steering_bound]Pending = undefined,
    first: usize = 0,
    len: usize = 0,
    active: bool = false,
    starting: bool = false,
    finishing: bool = false,
    cancel_posted: bool = false,
    eof: bool = false,
    interrupted: bool = false,
    turn_id: u64 = 0,
    expired: bool = false,
    deadline_hit: ?u64 = null,
    handoff: ?*rt.HandoffRun = null,
    handoff_error: ?[]const u8 = null,

    fn beat(c: *Controller, fd: posix.fd_t, id: u64, ms: u64, now: i64, started: i64) bool {
        const v = c.v;
        {
            if (!c.v.turn_lock.tryLock()) return false;
            defer c.v.turn_lock.unlock(v.io);
            if (!c.active or c.finishing or c.turn_id + 1 != id) return false;
        }
        if (!v.stream_lock.tryLock()) return false;
        defer v.stream_lock.unlock(v.io);
        const quiet = now - v.last_write_ms.load(.monotonic);
        if (quiet < ms or (if (v.json) v.out else v.err).end != 0) return false;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT }};
        if ((posix.poll(&fds, 0) catch return false) == 0 or fds[0].revents != posix.POLL.OUT) return false;
        // Stay below PIPE_BUF without changing the shared descriptor's flags.
        var buf: [256]u8 = undefined;
        var phase: [24]u8 = undefined;
        var silence: [24]u8 = undefined;
        const age = now - v.phase_ms;
        if (age < 0) return false; // a report arrived between wake and tryLock
        const line = if (v.json) std.fmt.bufPrint(&buf, "{f}\n", .{std.json.fmt(.{ .heartbeat = .{
            .turn = id,
            .phase = v.phase,
            .call_id = if (v.phase == .tool) v.tool_id[0..v.tool_len] else null,
            .phase_ms = age,
            .quiet_ms = quiet,
            .elapsed_ms = now - started,
        } }, .{})}) catch return false else std.fmt.bufPrint(&buf, "[heartbeat] {t} {s} · quiet {s} · turn {d}\n", .{ v.phase, m.feedback.duration(&phase, @intCast(age)), m.feedback.duration(&silence, @intCast(quiet)), id }) catch return false;
        if (posix.system.write(fd, line.ptr, line.len) != line.len) return false;
        v.last_write_ms.store(now, .monotonic);
        return true;
    }

    fn heartbeat(c: *Controller, fd: posix.fd_t, id: u64, ms: u64, started: i64) void {
        const v = c.v;
        var last = v.last_write_ms.load(.monotonic);
        while (true) {
            const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds((@as(i96, last) + ms) * std.time.ns_per_ms) };
            until.wait(v.io) catch return;
            const now = Io.Clock.awake.now(v.io).toMilliseconds();
            _ = c.beat(fd, id, ms, now, started);
            last = v.last_write_ms.load(.monotonic);
            if (now - last >= ms) last = now;
        }
    }

    fn deadline(c: *Controller, ms: u64) void {
        const io = c.r.io;
        const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds((@as(i96, c.r.started_ms) + ms) * std.time.ns_per_ms) };
        until.wait(io) catch return;
        c.v.turn_lock.lock(io) catch return;
        defer c.v.turn_lock.unlock(io);
        c.expired = true;
        if (c.active and !c.finishing and c.r.opts.limits.hard and !c.cancel_posted) {
            c.deadline_hit = c.turn_id + 1;
            c.requestCancel() catch unreachable; // Cancel always has a reserved mailbox slot.
        }
        c.v.changed.broadcast(io);
    }

    fn deinit(c: *Controller) void {
        c.r.shutdownFiles();
        while (c.len != 0) c.pop().free(c.r.gpa);
    }

    fn pop(c: *Controller) Pending {
        const line = c.pending[c.first];
        c.first = (c.first + 1) % c.pending.len;
        c.len -= 1;
        return line;
    }

    fn submit(c: *Controller, cmd: rt.Command) !void {
        const io = c.r.io;
        const no_active = blk: {
            try c.v.turn_lock.lock(io);
            defer c.v.turn_lock.unlock(io);
            if (cmd == .cancel) {
                if (!c.active or c.finishing) break :blk true;
                try c.requestCancel();
                return;
            }
            while (c.len == c.pending.len) try c.v.changed.wait(io, &c.v.turn_lock);
            // New input must not overtake rows already waiting for their own turn.
            if (c.active and !c.starting and !c.finishing and !c.cancel_posted and c.len == 0) {
                if (c.post(cmd)) |_| return else |err| switch (err) {
                    error.QueueFull, error.SteeringFull => {},
                    else => return err,
                }
            }
            var p = try Pending.copy(c.r.gpa, cmd);
            if (cmd == .steer and !c.active and !c.hasPendingUser() and !c.r.mail().steering) {
                c.active = true;
                c.starting = true;
            }
            p.for_start = c.starting and !c.cancel_posted;
            c.pending[(c.first + c.len) % c.pending.len] = p;
            c.len += 1;
            c.v.changed.broadcast(io);
            break :blk false;
        };
        if (no_active) try HeadlessHost.emit(c.v, .{ .diagnostic = "NoActiveTurn" });
    }

    fn post(c: *Controller, cmd: rt.Command) !void {
        // Reserve the same capacity in flight and in runtime steering.
        try c.r.post(if (cmd == .steer) .{ .enqueue = .{ .text = cmd.steer } } else cmd);
    }

    fn hasPendingUser(c: *const Controller) bool {
        for (0..c.len) |i| {
            if (c.pending[(c.first + i) % c.pending.len].command == .steer) return true;
        }
        return false;
    }

    fn requestCancel(c: *Controller) !void {
        if (c.cancel_posted) return;
        // Earlier idle controls still own the mailbox until the start is claimed.
        if (!c.starting) try c.r.post(.cancel);
        c.cancel_posted = true;
    }

    fn finishInput(c: *Controller) void {
        const io = c.r.io;
        c.v.turn_lock.lockUncancelable(io);
        defer c.v.turn_lock.unlock(io);
        c.eof = true;
        c.v.changed.broadcast(io);
    }

    fn interrupt(c: *Controller) !void {
        const io = c.r.io;
        c.v.turn_lock.lockUncancelable(io);
        defer c.v.turn_lock.unlock(io);
        c.interrupted = true;
        c.v.changed.broadcast(io);
        if (c.active and !c.finishing) try c.requestCancel();
    }

    fn turn(c: *Controller, initial: ?[]const u8) !u8 {
        const r = c.r;
        const v = c.v;
        defer {
            c.v.turn_lock.lockUncancelable(r.io);
            c.finishing = false;
            c.active = false;
            c.cancel_posted = false;
            c.v.turn_lock.unlock(r.io);
        }
        const start = Io.Clock.awake.now(r.io);
        const note_since = if (r.note_file != null) Io.Clock.real.now(r.io).toNanoseconds() else 0;
        errdefer r.closeFiles();
        r.beginLimits();
        v.turn_usage = .{};
        v.terminal_status = null;
        v.dropped_after_tool = false;
        var ticker = if (v.heartbeat_ms) |ms| if (v.heartbeat_fd) |fd| blk: {
            v.stream_lock.lockUncancelable(r.io);
            v.phase = .model;
            v.phase_ms = start.toMilliseconds();
            v.wrote();
            v.stream_lock.unlock(r.io);
            break :blk r.io.concurrent(heartbeat, .{ c, fd, c.turn_id + 1, ms, start.toMilliseconds() }) catch null;
        } else null else null;
        defer if (ticker) |*f| f.cancel(r.io);
        var prompt = initial;
        while (true) {
            const ran = r.run(.human, prompt);
            prompt = null;
            const succeeded = if (ran) |_| true else |_| false;
            const Frozen = struct { turn_id: u64, canceled: bool, deadline_hit: bool };
            const frozen: Frozen = (while (true) {
                const state: ?Frozen = blk: {
                    c.v.turn_lock.lockUncancelable(r.io);
                    defer c.v.turn_lock.unlock(r.io);
                    if (succeeded and !c.cancel_posted and r.hasNextSteering()) break :blk null;
                    // A late cancel can sit behind steering in the mailbox. Remove
                    // that turn's input so drain cannot stop before the cancel.
                    if (c.cancel_posted) r.clearInputs();
                    c.turn_id += 1;
                    // Freeze the outcome. Input during export belongs to the next turn.
                    c.finishing = true;
                    break :blk .{
                        .turn_id = c.turn_id,
                        .canceled = c.cancel_posted,
                        .deadline_hit = c.deadline_hit == c.turn_id,
                    };
                };
                if (state) |s| break @as(?Frozen, s);
                if (try r.takeSteering()) {
                    const canceled = blk: {
                        c.v.turn_lock.lockUncancelable(r.io);
                        defer c.v.turn_lock.unlock(r.io);
                        break :blk c.cancel_posted;
                    };
                    if (!canceled) break @as(?Frozen, null);
                }
            }) orelse continue;
            if (ticker) |*f| {
                f.cancel(r.io);
                ticker = null;
            }
            try r.observeLimits(false);
            const blocked = r.opts.limits.hard and r.limit_hit != null;
            var outcome = Outcome.limited(if (frozen.canceled and (succeeded or blocked)) error.Canceled else ran, v.terminal_status, r.limit_hit, r.opts.limits.hard, frozen.deadline_hit);
            if (v.dropped_after_tool and outcome.reason == .@"error") outcome.reason = .stream_dropped_after_tool;
            r.closeFiles();
            const elapsed = start.durationTo(Io.Clock.awake.now(r.io)).toMilliseconds();
            var kinds: [3]m.LimitKind = undefined;
            var n: usize = 0;
            for (std.enums.values(m.LimitKind)) |kind| {
                if (!r.limit_state.get(kind).crossed) continue;
                kinds[n] = kind;
                n += 1;
            }
            var ar = std.heap.ArenaAllocator.init(r.gpa);
            defer ar.deinit();
            const note = r.turnNote(ar.allocator(), note_since);
            if (note != null) outcome.note_file = r.note_file;
            if (outcome.reason != .done) {
                outcome.handoff_error = c.handoff_error;
                if (c.handoff) |run_info| {
                    if (r.writeHandoff(ar.allocator(), run_info, frozen.turn_id, outcome.status, outcome.reason, outcome.unknown(), kinds[0..n], note)) |paths| {
                        outcome.handoff = paths;
                    } else |err| outcome.handoff_error = @errorName(err);
                }
                if (outcome.handoff_error) |err| std.log.warn("handoff: {s}", .{err});
            }
            if (v.json) {
                try v.writeResult(outcome, @intCast(elapsed), frozen.turn_id, r, kinds[0..n]);
            } else {
                try v.finishPlain(outcome, r);
            }
            return outcome.code;
        }
    }

    const Work = union(enum) { steering, line: Pending };

    fn next(c: *Controller) !?Work {
        const r = c.r;
        var observed_expired = false;
        while (true) {
            r.drainFiles();
            const step: union(enum) {
                done,
                observe_and_stop,
                observe_idle,
                drain_files,
                take_steering,
                line: Pending,
            } = blk: {
                try c.v.turn_lock.lock(r.io);
                defer c.v.turn_lock.unlock(r.io);
                if (c.interrupted or (c.expired and r.opts.limits.hard)) {
                    break :blk if (c.expired and !observed_expired) .observe_and_stop else .done;
                }
                if (!c.starting and r.hasNextSteering()) {
                    c.active = true;
                    break :blk .take_steering;
                }
                while (c.len == 0 and !c.eof and !c.interrupted) {
                    if (c.expired and !observed_expired) break :blk .observe_idle;
                    if (r.mail().files) break :blk .drain_files;
                    try c.v.changed.wait(r.io, &c.v.turn_lock);
                }
                if (c.interrupted or c.len == 0) break :blk .done;
                const p = c.pop();
                errdefer p.free(r.gpa);
                if (p.command == .steer) {
                    c.active = true;
                    if (p.for_start) {
                        while (c.len != 0 and c.pending[c.first].for_start) {
                            const follow = c.pop();
                            defer follow.free(r.gpa);
                            try c.post(follow.command);
                        }
                        c.starting = false;
                        if (c.cancel_posted) try r.post(.cancel);
                    }
                }
                c.v.changed.broadcast(r.io);
                break :blk .{ .line = p };
            };
            switch (step) {
                .done => return null,
                .observe_and_stop => {
                    observed_expired = true;
                    try r.observeLimits(true);
                    return null;
                },
                .observe_idle => {
                    observed_expired = true;
                    try r.observeLimits(true);
                    if (r.opts.limits.hard) return null;
                },
                .drain_files => {},
                .take_steering => {
                    const took = r.takeSteering() catch |err| {
                        c.v.turn_lock.lockUncancelable(r.io);
                        c.active = false;
                        c.cancel_posted = false;
                        c.v.turn_lock.unlock(r.io);
                        return err;
                    };
                    if (took) return .steering;
                    c.v.turn_lock.lockUncancelable(r.io);
                    c.active = false;
                    c.cancel_posted = false;
                    c.v.turn_lock.unlock(r.io);
                },
                .line => |p| return .{ .line = p },
            }
        }
    }

    fn drain(c: *Controller) !void {
        while (true) {
            c.r.drainCommands() catch |err| switch (err) {
                error.NotCommittedBoundary, error.TaskUnavailable, error.EffectsUnknown => {
                    try HeadlessHost.emit(c.v, .{ .diagnostic = @errorName(err) });
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    fn driveJson(c: *Controller, initial: ?[]const u8) !u8 {
        var code: u8 = 0;
        if (initial) |prompt| {
            code = try c.turn(prompt);
            try c.drain();
        }
        while (try c.next()) |work| switch (work) {
            .steering => {
                code = try c.turn(null);
                try c.drain();
            },
            .line => |p| {
                defer p.free(c.r.gpa);
                switch (p.command) {
                    .steer => |text| code = try c.turn(text),
                    else => try c.r.post(p.command),
                }
                try c.drain();
            },
        };
        return code;
    }
};

const json_line_max = 256 * 1024;
const user_max = 64 * 1024;

fn jsonString(token: std.json.Token) ?[]const u8 {
    return switch (token) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
}

fn jsonCommand(a: std.mem.Allocator, line: []const u8) !rt.Command {
    var scan = std.json.Scanner.initCompleteInput(a, line);
    defer scan.deinit();
    if (try scan.next() != .object_begin) return error.ExpectedOneKey;
    const key = jsonString(try scan.nextAlloc(a, .alloc_if_needed)) orelse return error.ExpectedOneKey;
    const value = try scan.nextAlloc(a, .alloc_if_needed);
    const cmd: rt.Command = if (std.mem.eql(u8, key, "user")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        if (text.len > user_max) return error.UserTooLong;
        if (m.isBlank(text)) return error.EmptyUser;
        break :blk .{ .steer = text };
    } else if (std.mem.eql(u8, key, "cancel")) blk: {
        if (value != .true) return error.ExpectedTrue;
        break :blk .cancel;
    } else if (std.mem.eql(u8, key, "control")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        break :blk (rt.control(text) catch return error.InvalidControl) orelse return error.InvalidControl;
    } else return error.UnknownKey;
    if (try scan.next() != .object_end or try scan.next() != .end_of_document) return error.ExpectedOneKey;
    return cmd;
}

fn jsonInputLine(c: *Controller, bytes: []const u8, number: usize, overflow: bool) !void {
    var arena = std.heap.ArenaAllocator.init(c.r.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const reason = if (overflow) "line too long" else blk: {
        const cmd = jsonCommand(a, bytes) catch |err| break :blk switch (err) {
            error.OutOfMemory => return err,
            error.UnknownKey => "unknown key",
            error.ExpectedOneKey => "expected exactly one key",
            error.ExpectedString => "expected string",
            error.ExpectedTrue => "expected true",
            error.UserTooLong => "user text too long",
            error.EmptyUser => "empty user text",
            error.InvalidControl => "invalid control",
            else => "invalid JSON",
        };
        return c.submit(cmd);
    };
    try HeadlessHost.emit(c.v, .{ .diagnostic = try a.print("InvalidInput at line {d}: {s}", .{ number, reason }) });
}

fn inputJson(c: *Controller, in: Io.File) !void {
    defer c.finishInput();
    const a = c.r.gpa;
    var bytes: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    var number: usize = 1;
    var overflow = false;
    while (true) {
        // Read through the next line even if the FIFO is full. A non-cancel
        // line waits in submit; a cancel must reach the active turn first.
        const n = in.readStreaming(c.r.io, &.{&bytes}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var chunk = bytes[0..n];
        while (chunk.len != 0) {
            const end = std.mem.findScalar(u8, chunk, '\n') orelse chunk.len;
            if (end > json_line_max - line.items.len) overflow = true;
            if (!overflow) try line.appendSlice(a, chunk[0..end]);
            if (end == chunk.len) break;
            try jsonInputLine(c, line.items, number, overflow);
            line.clearRetainingCapacity();
            overflow = false;
            number += 1;
            chunk = chunk[end + 1 ..];
        }
    }
    if (line.items.len != 0 or overflow) try jsonInputLine(c, line.items, number, overflow);
}

// The source is owned by this run. Neither handler borrows a descriptor or a Runtime.
const Interrupt = switch (builtin.os.tag) {
    .linux => struct {
        fds: [2]posix.pollfd,

        // Relay process-directed INT delivered on an unblocked worker to the
        // process leader waiting on signalfd. execve resets this handler.
        fn handler(_: posix.SIG) callconv(.c) void {
            const pid = linux.getpid();
            if (linux.gettid() != pid) _ = linux.tgkill(pid, pid, .INT);
        }

        fn changeMask(how: u32, set: *const posix.sigset_t) !posix.sigset_t {
            var old: posix.sigset_t = undefined;
            posix.sigprocmask(how, set, &old);
            return old;
        }

        fn open(mask: *const posix.sigset_t) !@This() {
            const fd = try posix.signalfd(-1, mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
            return .{ .fds = .{ .{ .fd = fd, .events = posix.POLL.IN }, undefined } };
        }

        fn watch(s: *@This(), done: posix.fd_t, _: *const posix.sigset_t) !void {
            s.fds[1] = .{ .fd = done, .events = posix.POLL.IN };
        }

        fn interrupted(s: *@This()) !bool {
            var info: linux.signalfd_siginfo = undefined;
            while (try posix.poll(&s.fds, -1) != 0 and s.fds[0].revents != 0) {
                const done = s.fds[1].revents != 0;
                // Completion wins, but a pending INT must not escape into the restored action.
                while (posix.read(s.fds[0].fd, std.mem.asBytes(&info))) |n| {
                    if (n != @sizeOf(linux.signalfd_siginfo)) return error.InterruptWaitFailed;
                    if (!done) return true;
                } else |err| if (err != error.WouldBlock) return err;
                if (done) return false;
            }
            return false;
        }

        fn close(s: @This(), _: *const posix.sigset_t) void {
            _ = linux.close(s.fds[0].fd);
        }

        test "completion wins over a simultaneous SIGINT and leaves no pending record" {
            var mask = posix.sigemptyset();
            posix.sigaddset(&mask, .INT);
            const old = try changeMask(posix.SIG.BLOCK, &mask);
            defer restoreMask(&old);
            var source = try open(&mask);
            defer source.close(&mask);
            const ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
            defer Io.Threaded.closeFd(ends[0]);
            Io.Threaded.closeFd(ends[1]);
            try source.watch(ends[0], &mask);
            try posix.raise(.INT);
            try std.testing.expect(!try source.interrupted());
            var info: linux.signalfd_siginfo = undefined;
            try std.testing.expectError(error.WouldBlock, posix.read(source.fds[0].fd, std.mem.asBytes(&info)));
        }
    },
    .macos => struct {
        const c = std.c;

        fd: posix.fd_t,

        // Catch, don't ignore: execve must restore SIG_DFL in Bash.
        fn handler(_: posix.SIG) callconv(.c) void {}

        fn changeMask(how: c_int, set: *const posix.sigset_t) !posix.sigset_t {
            var old: posix.sigset_t = undefined;
            if (c.pthread_sigmask(how, set, &old) != 0) return error.SignalMaskFailed;
            return old;
        }

        fn open(_: *const posix.sigset_t) !@This() {
            const fd = c.kqueue();
            if (fd < 0) return error.NoWakeDescriptor;
            errdefer Io.Threaded.closeFd(fd);
            while (true) switch (posix.errno(c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.NoWakeDescriptor,
            };
            // Subscribe before session recovery and the first flush, not just before the worker.
            const source: @This() = .{ .fd = fd };
            _ = try source.kevent(&.{.{
                .ident = @backingInt(posix.SIG.INT),
                .filter = c.EVFILT.SIGNAL,
                .flags = c.EV.ADD | c.EV.CLEAR,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }}, &.{});
            return source;
        }

        fn kevent(s: @This(), changes: []const posix.Kevent, events: []posix.Kevent) !usize {
            while (true) {
                const n = c.kevent(s.fd, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), null);
                switch (posix.errno(n)) {
                    .SUCCESS => return @intCast(n),
                    .INTR => continue,
                    else => return error.InterruptWaitFailed,
                }
            }
        }

        fn watch(s: @This(), done: posix.fd_t, mask: *const posix.sigset_t) !void {
            _ = try s.kevent(&.{.{
                .ident = @intCast(done),
                .filter = c.EVFILT.READ,
                .flags = c.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }}, &.{});
            _ = try changeMask(posix.SIG.UNBLOCK, mask);
        }

        fn interrupted(s: @This()) !bool {
            var events: [2]posix.Kevent = undefined;
            while (true) {
                // A pipe EOF wins even if INT was first in the batch.
                const n = try s.kevent(&.{}, &events);
                var failed = false;
                var signal = false;
                for (events[0..n]) |event| {
                    if (event.flags & c.EV.ERROR != 0) {
                        failed = true;
                    } else switch (event.filter) {
                        c.EVFILT.READ => return false,
                        c.EVFILT.SIGNAL => signal = true,
                        else => unreachable,
                    }
                }
                if (failed) return error.InterruptWaitFailed;
                if (signal) return true;
            }
        }

        fn close(s: @This(), mask: *const posix.sigset_t) void {
            // Block across teardown and restoration of the saved disposition.
            _ = changeMask(posix.SIG.BLOCK, mask) catch |err| std.log.err("blocking SIGINT: {t}", .{err});
            Io.Threaded.closeFd(s.fd); // removes all filters, even after a partial add
        }
    },
    else => @compileError("unsupported headless signal source"),
};

fn restoreMask(old: *const posix.sigset_t) void {
    _ = Interrupt.changeMask(posix.SIG.SETMASK, old) catch |err| std.log.err("restoring signal mask: {t}", .{err});
}

fn drive(c: *Controller, launch: Launch, control: ?rt.Command, mask: *const posix.sigset_t, done: posix.fd_t) !u8 {
    defer Io.Threaded.closeFd(done); // pollable completion, including errors
    const old = try Interrupt.changeMask(posix.SIG.UNBLOCK, mask);
    defer restoreMask(&old);
    const r = c.r;
    var timer = if (r.opts.limits.timeout_ms) |ms| try r.io.concurrent(Controller.deadline, .{ c, ms }) else null;
    defer if (timer) |*f| f.cancel(r.io);
    var initial_code: u8 = 0;
    if (control) |cmd| {
        try r.post(cmd);
        r.drainCommands() catch |err| {
            try HeadlessHost.emit(c.v, .{ .diagnostic = @errorName(err) });
            std.log.warn("{t}", .{err});
            initial_code = Outcome.of(err, null).code;
        };
    }
    if (launch.json) {
        const prompt = if (control == null) launch.prompt else null;
        const code = if (try launch.in.isTty(r.io)) blk: {
            c.finishInput();
            break :blk try c.driveJson(prompt);
        } else blk: {
            var reader = try r.io.concurrent(inputJson, .{ c, launch.in });
            errdefer reader.cancel(r.io) catch {};
            const code = try c.driveJson(prompt);
            reader.cancel(r.io) catch |err| if (err != error.Canceled) return err;
            break :blk code;
        };
        c.v.turn_lock.lockUncancelable(r.io);
        defer c.v.turn_lock.unlock(r.io);
        if (c.expired and r.opts.limits.hard) return 124;
        return if (c.turn_id == 0) initial_code else code;
    }
    if (control != null) return initial_code;
    const prompt = launch.prompt orelse return 0;
    const code = try c.turn(prompt);
    r.drainCommands() catch |err| if (code == 0) return err;
    return code;
}

pub fn run(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, launch: Launch) !u8 {
    var local = false;
    const started = launch.started orelse &local;
    return runSession(gpa, io, dir, env, cwd, opts, launch, started) catch |err| {
        if (!started.* and launch.forked_from != null) return err;
        if (err == error.WriteFailed or err == error.BaseEnvironmentMismatch or
            (!started.* and launch.resumed and err == error.RecordHashMismatch)) return err;
        std.log.warn("{t}", .{err});
        if (!started.* and launch.json) {
            try writeStartError(launch.out, err);
            return startCode(err);
        }
        return Outcome.of(err, null).code;
    };
}

fn runSession(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, launch: Launch, started: *bool) !u8 {
    if (opts.limits.max_cost_microusd != null and opts.price == null) {
        try launch.err.writeAll("warning: model price unknown; cost limit cannot be enforced\n");
        try launch.err.flush();
    }
    const control = if (launch.prompt) |prompt| try rt.control(prompt) else null;
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const old = try Interrupt.changeMask(posix.SIG.BLOCK, &mask);
    defer restoreMask(&old);
    var previous: posix.Sigaction = undefined;
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Interrupt.handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    if (posix.errno(posix.system.sigaction(.INT, &action, &previous)) != .SUCCESS) return error.SignalActionFailed;
    defer posix.sigaction(.INT, &previous, null);
    var source = try Interrupt.open(&mask);
    defer source.close(&mask);
    const tty: ?Io.File = if (!launch.json and try Io.File.stdout().isTty(io)) Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .write_only }) catch null else null;
    var tty_buf: [4096]u8 = undefined;
    var tw: Io.File.Writer = undefined;
    if (tty) |f| tw = f.writerStreaming(io, &tty_buf);
    defer if (tty) |f| {
        tw.interface.writeAll(proto.clear) catch {};
        tw.interface.flush() catch {};
        f.close(io);
    };
    const uts = posix.uname();
    const host = proto.host(std.mem.sliceTo(&uts.nodename, 0));
    var view: HeadlessHost = .{
        .a = gpa,
        .io = io,
        .out = launch.out,
        .err = launch.err,
        .tty = if (tty != null) &tw.interface else null,
        .host = host,
        .json = launch.json,
        .limits = Limits.of(opts.limits, opts.price != null),
        .heartbeat_ms = launch.heartbeat_ms,
        .heartbeat_fd = launch.heartbeat_fd,
    };
    defer view.call.deinit(gpa);
    defer view.answer.deinit(gpa);
    var noninteractive = opts;
    noninteractive.interactive = false;
    noninteractive.defer_navigation = launch.json;
    var engine = try rt.init(gpa, io, dir, env, cwd, noninteractive, launch.resumed, view.observer());
    defer engine.deinit();
    var run_arena = std.heap.ArenaAllocator.init(gpa);
    defer run_arena.deinit();
    var c: Controller = .{ .r = &engine, .v = &view, .active = launch.prompt != null and control == null };
    defer c.deinit();
    var export_run: rt.HandoffRun = undefined;
    const note = launch.handoff_note and !opts.limits.hard;
    if (launch.handoff or note) {
        const a = run_arena.allocator();
        if (rt.HandoffRun.init(a, &engine, cwd, launch.handoff_dir)) |info| {
            export_run = info;
            if (launch.handoff) c.handoff = &export_run;
            if (note) engine.note_file = info.prepareNote(a, io) catch |err| blk: {
                std.log.warn("handoff note: {t}", .{err});
                break :blk null;
            };
        } else |err| c.handoff_error = @errorName(err);
    }
    {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const meta = engine.position();
        const effects = try engine.effects(a);
        const recent = try engine.recent(a);
        const restored = if (engine.budget.context_edits == 0) &.{} else (try engine.replay(a)).edits;
        if (launch.json) {
            try launch.out.print("{f}\n", .{std.json.fmt(.{ .start = .{
                .schema = schema,
                .version = launch.version,
                .model = opts.model,
                .effort = opts.reasoning_effort,
                .session_id = opts.session_id,
                .cwd = cwd,
                .role = opts.identity.role,
                .resumed = launch.resumed,
                .forked_from = launch.forked_from,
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
                .limits = view.limits,
                .handoff_dir = if (c.handoff) |info| info.dir else null,
                .handoff_note = engine.note_file != null,
                .note_file = engine.note_file,
            } }, .{})});
            try launch.out.flush();
        } else {
            try view.line(a, try a.print("[session {s}] branch={s} head=#{d}", .{ opts.session_id, meta.branch, @backingInt(meta.head) }));
            if (effects.intents.len != 0) try view.line(a, try m.feedback.pendingEffects(a, effects.intents));
            for (effects.missing) |p| try view.line(a, try m.feedback.unknownBackground(a, p.id));
            for (recent) |result| try view.plain(a, .{ .background_result = result });
            for (restored) |edit| {
                try launch.err.print("[restored #{d}] ", .{@backingInt(edit.node)});
                try view.plain(a, .{ .context_edited = edit.summary });
            }
            try view.plain(a, .{ .budget = engine.budget });
            try launch.err.flush();
        }
    }
    started.* = true;
    if (opts.limits.max_turns == 0 or opts.limits.max_cost_microusd == 0 or opts.limits.timeout_ms == 0) try engine.observeLimits(!c.active);
    try HeadlessHost.emit(&view, .{ .cwd = engine.position().cwd });
    try HeadlessHost.emit(&view, .{ .status = .idle });
    if (!launch.json and launch.prompt == null) return 0;
    if (c.handoff) |info| info.probe(run_arena.allocator(), &engine);
    defer if (c.handoff) |info| info.cancel(io);
    const ends = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return error.NoWakeDescriptor;
    defer Io.Threaded.closeFd(ends[0]);
    var worker = blk: {
        errdefer Io.Threaded.closeFd(ends[1]);
        try source.watch(ends[0], &mask);
        break :blk try io.concurrent(drive, .{ &c, launch, control, &mask, ends[1] });
    };
    defer _ = worker.cancel(io) catch {};
    var interrupted = false;
    while (try source.interrupted()) {
        interrupted = true;
        try c.interrupt();
    }
    const code = worker.await(io);
    if (interrupted) return 130;
    return code;
}

test "idle, startup error and local command restore the prior SIGINT action and thread mask" {
    const t = std.testing;
    const Prior = struct {
        fn handler(_: posix.SIG) callconv(.c) void {}
    };
    var action_mask = posix.sigemptyset();
    posix.sigaddset(&action_mask, .HUP);
    var saved: posix.Sigaction = undefined;
    posix.sigaction(.INT, &.{
        .handler = .{ .handler = Prior.handler },
        .mask = action_mask,
        .flags = posix.SA.NODEFER,
    }, &saved);
    defer posix.sigaction(.INT, &saved, null);
    var before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before); // Include any kernel-added flags.
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .WINCH);
    const original = try Interrupt.changeMask(posix.SIG.SETMASK, &mask);
    defer restoreMask(&original);
    const opts: rt.Options = .{
        .model = "local",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    const env = std.process.Environ.Map.init(t.allocator);
    for ([_]enum { idle, fail, control }{ .idle, .fail, .control }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var failing = Io.Writer.failing;
        if (case == .control) {
            posix.sigaddset(&mask, .INT);
            _ = try Interrupt.changeMask(posix.SIG.SETMASK, &mask);
        }
        const result = testRun(tmp.dir, &env, "/", opts, false, if (case == .control) "/retry off" else null, if (case == .fail) &failing else &out.writer);
        if (case == .fail) try t.expectError(error.WriteFailed, result) else try t.expectEqual(0, try result);
        if (case == .control) try t.expect(std.mem.find(u8, out.written(), "\"retry_enabled\":false") != null);
        var after: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &after);
        try t.expectEqual(before.handler.handler, after.handler.handler);
        try t.expectEqual(before.flags, after.flags);
        try t.expectEqual(before.mask, after.mask);
        try t.expectEqual(mask, try Interrupt.changeMask(posix.SIG.BLOCK, &posix.sigemptyset()));
    }
}

test "Git probe is not scheduled until start has flushed" {
    const t = std.testing;
    const Trap = struct {
        var scheduled = false;

        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            scheduled = true;
            return error.ConcurrencyUnavailable;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var io = t.io;
    var vtable = io.vtable.*;
    vtable.concurrent = Trap.concurrent;
    io.vtable = &vtable;
    var buf: [8192]u8 = undefined;
    var out = Io.Writer.failing;
    out.buffer = &buf;
    try t.expectError(error.WriteFailed, run(t.allocator, io, tmp.dir, &env, "/", test_effects_opts, .{
        .version = "test",
        .json = true,
        .out = &out,
        .err = &out,
    }));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "{\"start\":") and std.mem.endsWith(u8, out.buffered(), "\n"));
    try t.expect(!Trap.scheduled);
}

test "headless slash grammar leaves unknown text literal and refuses TUI controls" {
    try std.testing.expect((try rt.control("/retry off")).?.retry.? == false);
    try std.testing.expect((try rt.control("/cancel")).? == .cancel);
    try std.testing.expect((try rt.control("next")) == null);
    for ([_][]const u8{ "/context", "/theme moon", "/copy bash", "/pager id", "/logs", "/help", "/image file", "/rewind" }) |s|
        try std.testing.expectError(error.TuiOnly, rt.control(s));
    try std.testing.expect((try rt.control("/contextual")) == null);
}

test "heartbeat requires quiet, the same turn, an empty unlocked stream and a writable pipe" {
    const t = std.testing;
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer Io.Threaded.closeFd(pipe[0]);
    defer Io.Threaded.closeFd(pipe[1]);
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &w, .err = &w, .tty = null, .host = "", .json = true };
    var c: Controller = .{ .v = &v, .r = undefined, .active = true, .turn_id = 2 };
    v.last_write_ms.store(1000, .monotonic);
    try t.expect(!c.beat(pipe[1], 3, 1000, 1999, 0));
    try t.expect(!c.beat(pipe[1], 2, 1000, 2000, 0));
    v.stream_lock.lockUncancelable(t.io);
    const locked = c.beat(pipe[1], 3, 1000, 2000, 0);
    v.stream_lock.unlock(t.io);
    try t.expect(!locked);
    try w.writeByte('x');
    try t.expect(!c.beat(pipe[1], 3, 1000, 2000, 0));
    w.end = 0;
    try t.expect(c.beat(pipe[1], 3, 1000, 2000, 0));
    const n = try posix.read(pipe[0], &buf);
    try t.expectEqualStrings("{\"heartbeat\":{\"turn\":3,\"phase\":\"model\",\"call_id\":null,\"phase_ms\":2000,\"quiet_ms\":1000,\"elapsed_ms\":2000}}\n", buf[0..n]);
    for (0..4096) |_| {
        const rc = posix.system.write(pipe[1], &buf, buf.len);
        if (posix.errno(rc) == .AGAIN) break;
        try t.expect(posix.errno(rc) == .SUCCESS);
    } else return error.PipeNotFull;
    try t.expect(!c.beat(pipe[1], 3, 1000, 3000, 0));
}

test "JSONL tool_call includes the optional description alongside the command" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "pwd", .description = "Show the current directory" } } });
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "y", .args = .{ .command = "true" } } });
    try t.expectEqualStrings(
        \\{"tool_call":{"call_id":"x","name":"bash","args":{"command":"pwd","timeout_s":120,"cwd":null,"description":"Show the current directory"}}}
        \\{"tool_call":{"call_id":"y","name":"bash","args":{"command":"true","timeout_s":120,"cwd":null}}}
        \\
    , out.written());
}

test "compact plain output owns one bounded command and quotes every terminal fact" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    defer v.call.deinit(t.allocator);
    const long: [1400][3]u8 = @splat("界".*);
    try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = std.mem.asBytes(&long) } } });
    try t.expect(v.call.items.len <= 4097 and std.unicode.utf8ValidateSlice(v.call.items));
    try t.expect(std.mem.endsWith(u8, v.call.items, "…"));
    try HeadlessHost.emit(&v, .rollback);
    try t.expectEqual(0, v.call.items.len);
    for ([_][]const u8{ "ok exit=0", "failed exit=3", "failed no exit code", "timed_out", "cancelled" }, 0..) |label, i| {
        var command = "echo \x1b\n".*;
        try HeadlessHost.emit(&v, .{ .tool_call = .{ .call_id = "id", .args = .{ .command = &command } } });
        @memset(&command, 'z');
        const at = out.written().len;
        try HeadlessHost.emit(&v, .{ .tool_summary = .{
            .id = "id",
            .code = if (i == 0) 0 else if (i == 2) null else 3,
            .failed = i != 0,
            .timed_out = i >= 3,
            .cancelled = i == 4,
            .output = "never echo the tool body",
            .bytes = 99,
            .ms = 3,
            .archive = "out.log",
            .log_incomplete = true,
        } });
        const line = out.written()[at..];
        try t.expectEqual(1, std.mem.countScalar(u8, line, '\n'));
        for ([_][]const u8{ label, "echo", "archive=\"out.log\"", "output incomplete" }) |fact| try t.expect(std.mem.find(u8, line, fact) != null);
        try t.expect(std.mem.find(u8, line, "tool body") == null and v.call.items.len == 0);
    }
    const at = out.written().len;
    try HeadlessHost.emit(&v, .{ .status = .{ .done = .{} } });
    try t.expectEqual(at, out.written().len);
    try HeadlessHost.emit(&v, .{ .context_edited = .{} });
    try HeadlessHost.emit(&v, .{ .answer = "answer\x1b" });
    try HeadlessHost.emit(&v, .{ .status = .{ .blocked = .{ .kind = .auth, .msg = "missing" } } });
    try HeadlessHost.emit(&v, .{ .status = .{ .@"error" = .{ .msg = "drop\x07" } } });
    try t.expectEqualStrings("context edited · bytes 0 → 0 · rows 0 → 0 · notes 0 · users removed 0, added 0 · tools altered 0\nanswer\n[blocked: auth] missing\n[error] drop\n", out.written()[at..]);
    try t.expect(std.mem.findScalar(u8, out.written(), 27) == null);
}

test "plain budget and edit reports are complete, one line each and never silently stale" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    try HeadlessHost.emit(&v, .{ .budget = .{} });
    const initial = out.written();
    try t.expect(std.mem.startsWith(u8, initial, "[budget] last_in=?/? last_cached=? last_out=?"));
    try t.expect(std.mem.find(u8, initial, "cost=?") != null and std.mem.find(u8, initial, "0%") == null);
    const root: m.Budget = .{ .capacity = 200 };
    const b = root.measured(.{ .input = 50, .cached = 5, .output = 3 }).measured(.{ .input = 80, .output = 2 });
    try HeadlessHost.emit(&v, .{ .budget = b });
    try HeadlessHost.emit(&v, .{ .budget = b.projected(.{ .bytes = 31 }, 1) });
    for ([_]m.EditSummary{ .{ .users_added = 1 }, .{ .users_removed = 1 }, .{ .tools_altered = 1 } }) |edit| {
        const offset = out.written().len;
        try HeadlessHost.emit(&v, .{ .context_edited = edit });
        const line = out.written()[offset..];
        try t.expect(std.mem.startsWith(u8, line, "[warning] context edited"));
        try t.expect(std.mem.find(u8, line, "check /context") != null and std.mem.find(u8, line, "session.jsonl") != null);
    }
    const text = out.written();
    try t.expectEqual(6, std.mem.countScalar(u8, text, '\n'));
    try t.expectEqual(3, std.mem.count(u8, text, "[budget] "));
    for ([_][]const u8{ "last_in=80/200(cfg) last_cached=0*", "last_in=80(pre-edit)/200(cfg) last_cached=?", "input share pre-edit (stale)", "total_in=130 cached=5 (3%) total_out=5", "users removed 1", "added 1", "tools altered 1" }) |fact| try t.expect(std.mem.find(u8, text, fact) != null);
    try t.expectEqual(1, std.mem.count(u8, text, "~40%"));
    try t.expect(std.mem.find(u8, text, "$0") == null and std.mem.findScalar(u8, text, 27) == null);
}

test "plain soft share and JSON budget use the same measurement, never journal usage" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = false };
    const b: m.Budget = .{ .soft_budget = 40, .last_in = 52 };
    try HeadlessHost.emit(&v, .{ .budget = b });
    try t.expect(std.mem.find(u8, out.written(), " · soft 40 (130%) · ") != null);
    const offset = out.written().len;
    v.json = true;
    try HeadlessHost.emit(&v, .{ .budget = b });
    const row = try std.json.parseFromSlice(struct { budget: m.Budget }, t.allocator, out.written()[offset..], .{});
    defer row.deinit();
    try t.expectEqualDeep(b, row.value.budget);
    try t.expectEqual(1, std.mem.count(u8, out.written()[offset..], "\"soft_budget\""));
}

fn testRun(dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resumed: bool, prompt: ?[]const u8, out: *Io.Writer) !u8 {
    const t = std.testing;
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    return run(t.allocator, t.io, dir, env, cwd, opts, .{ .version = "test", .in = stdin, .out = out, .err = out, .resumed = resumed, .prompt = prompt, .json = true });
}

const test_effects_opts: rt.Options = .{
    .interactive = true,
    .identity = .{ .role = .advisor },
    .model = "local",
    .session_id = "s",
    .link = .{ .url = "http://fixture.invalid", .key = "" },
};

fn leaveUnknownEffects(dir: Io.Dir, env: *const std.process.Environ.Map) !void {
    const t = std.testing;
    var r = try rt.init(t.allocator, t.io, dir, env, "/", test_effects_opts, false, .{});
    defer r.deinit();
    try rt.testWatches(&r, &.{"never expose this command"});
    r.slots.get(0).?.awaitWorker();
    r.slots.get(0).?.result = null;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
}

test "JSON events retain the exact restore and ack sequence without a task projection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    try leaveUnknownEffects(tmp.dir, &env);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "/ack-effects", &out.writer));
    const bytes = out.written();
    try t.expect(std.mem.findScalar(u8, bytes, 27) == null and std.mem.find(u8, bytes, "never expose") == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const header = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
    defer header.deinit();
    try t.expectEqual(1, header.value.object.get("start").?.object.get("unknown_bg").?.array.items.len);
    for ([_][]const u8{ "cwd", "status", "effects_resolved", "status" }) |key| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
    }
    try t.expect(lines.next() == null);

    const at = bytes.len;
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "/rewind root", &out.writer));
    const rewind = out.written()[at..];
    try t.expect(std.mem.find(u8, rewind, "\"reconciled\":") != null);
    try t.expect(std.mem.find(u8, rewind, "\"result\":") == null);
}

test "headless result uses error for unknown effects and preserves a reported auth block" {
    const t = std.testing;
    for ([_]bool{ true, false }) |unknown| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const env = std.process.Environ.Map.init(a);
        if (unknown) try leaveUnknownEffects(tmp.dir, &env);
        var out: Io.Writer.Allocating = .init(a);
        try t.expectEqual(@as(u8, if (unknown) 4 else 1), try testRun(tmp.dir, &env, "/", test_effects_opts, unknown, "go", &out.writer));
        try expectResultRows(a, out.written(), 0, test_effects_opts.session_id, if (unknown) "error" else "blocked", 0, 0);
        try expectHandoff(a, out.written(), "error", 1);
    }
}

fn expectHandoff(a: std.mem.Allocator, bytes: []const u8, reason: []const u8, turn: usize) !void {
    const t = std.testing;
    var rows = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (rows.next()) |row| {
        if (!std.mem.startsWith(u8, row, "{\"result\":")) continue;
        const result = (try std.json.parseFromSliceLeaky(std.json.Value, a, row, .{})).object.get("result").?.object;
        if (result.get("turn").?.integer != turn) continue;
        try t.expectEqualStrings(reason, result.get("stop_reason").?.string);
        const paths = result.get("handoff").?;
        if (std.mem.eql(u8, reason, "done")) return t.expect(paths == .null);
        try t.expect(paths == .object);
        inline for (.{ "json", "md" }) |ext| {
            const path = paths.object.get(ext).?.string;
            try t.expect(std.mem.endsWith(u8, path, try a.print("-t{d}." ++ ext, .{turn})));
            const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(65536));
            try t.expect(std.mem.find(u8, text, reason) != null);
            if (comptime std.mem.eql(u8, ext, "json")) {
                const data = (try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})).object;
                try t.expectEqualStrings(reason, data.get("stop_reason").?.string);
                if (std.mem.eql(u8, reason, "error")) { // the effects fixture has no PATH
                    try t.expect(data.get("changed_files").? == .null);
                    try t.expectEqualStrings("NoExecutable", data.get("changed_files_error").?.string);
                }
            }
        }
        return;
    }
    return error.NoResult;
}

test "failed handoff cannot replace an unknown-effects result" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    try leaveUnknownEffects(tmp.dir, &env);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "handoff", .data = "occupied" });
    try t.expectEqual(4, try testRun(tmp.dir, &env, "/", test_effects_opts, true, "go", &out.writer));
    try t.expect(std.mem.find(u8, out.written(), "\"status\":\"error\",\"stop_reason\":\"error\",\"effects_unknown\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"handoff\":null,\"handoff_error\":\"") != null);
}

test "JSONL empty EOF exits cleanly, emits one start and no result" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    try t.expectEqual(0, try testRun(tmp.dir, &env, "/", test_effects_opts, false, null, &out.writer));
    try t.expect(std.mem.startsWith(u8, out.written(), "{\"start\":{\"schema\":2,"));
    try t.expectEqual(1, std.mem.count(u8, out.written(), "\"start\":"));
    try t.expectEqual(0, std.mem.count(u8, out.written(), "\"result\":"));
}

test "JSONL stdin stays literal and reports only input codes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = "input";
    const line_prefix = "{\"cancel\":true}\n{\"control\":\"/rewind root\"}\n{\"SECRET\":\"SECRET\"}\n{\"user\":\"one\",\"user\":\"two\"}\n\x03\x1b\n";
    const line_suffix = "\n{\"user\":\"\"}\n{\"user\":\" \\t\\u3000\"}\n{\"user\":\"/rewind 1\"}";
    const data = try t.allocator.alloc(u8, line_prefix.len + json_line_max + 1 + line_suffix.len);
    defer t.allocator.free(data);
    @memcpy(data[0..line_prefix.len], line_prefix);
    @memset(data[line_prefix.len .. data.len - line_suffix.len], 'x');
    @memcpy(data[data.len - line_suffix.len ..], line_suffix);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    const stdin = try tmp.dir.openFile(t.io, path, .{});
    defer stdin.close(t.io);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &out.writer, .version = "test", .json = true }, &.{TestPeer.complete("")}, 0);
    const text = out.written();
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"NoActiveTurn\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 3: unknown key\"") != null);
    try t.expectEqual(6, std.mem.count(u8, text, "\"diagnostic\":\"InvalidInput at line "));
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 6: line too long\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 7: empty user text\"") != null);
    try t.expect(std.mem.find(u8, text, "\"diagnostic\":\"InvalidInput at line 8: empty user text\"") != null);
    try t.expect(std.mem.find(u8, text, "SECRET") == null);
    try t.expect(std.mem.find(u8, text, "\"user\":\"/rewind 1\"") != null);
    try t.expectEqual(1, std.mem.count(u8, text, "\"reconciled\":"));
    try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
}

test "JSON user bound counts decoded bytes, not escape sequences" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "{\"user\":\"";
    const suffix = "\"}";
    const bytes = try a.alloc(u8, prefix.len + user_max + suffix.len + 2);
    @memcpy(bytes[0..prefix.len], prefix);
    @memset(bytes[prefix.len .. prefix.len + user_max - 1], 'x');
    @memcpy(bytes[prefix.len + user_max - 1 ..][0..2], "\\n");
    @memcpy(bytes[bytes.len - suffix.len - 1 ..][0..suffix.len], suffix);
    const command = try jsonCommand(a, bytes[0 .. bytes.len - 1]);
    try t.expectEqual(user_max, command.steer.len);
    try t.expectEqual('\n', command.steer[user_max - 1]);
    bytes[bytes.len - suffix.len - 1] = 'x';
    @memcpy(bytes[bytes.len - suffix.len ..], suffix);
    try t.expectError(error.UserTooLong, jsonCommand(a, bytes));
}

test "plain stdout is only the final answer and remains empty on failure" {
    const t = std.testing;
    const note = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"intermediate\"}]}";
    const final = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"final\"}]}";
    const call = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"command\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}";
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_]bool{ false, true }) |fail| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(t.allocator);
        defer err.deinit();
        try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go" }, &.{
            TestPeer.complete(note ++ "," ++ call),
            if (fail) .{ .body = "bad request", .status = .bad_request } else TestPeer.complete(final),
        }, if (fail) 1 else 0);
        try t.expectEqualStrings(if (fail) "" else "final\n", out.written());
        for ([_][]const u8{ "[session turn-session]", "[budget]", "intermediate\n", "Bash" }) |fact|
            try t.expect(std.mem.find(u8, err.written(), fact) != null);
    }
}

fn runFixture(dir: Io.Dir, launch: Launch, replies: []const TestPeer.Reply, code: u8) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
    defer peer.cancel(t.io) catch {};
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    try t.expectEqual(code, try run(t.allocator, t.io, dir, &env, try dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "turn-session",
        .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
    }, launch));
    try peer.await(t.io);
}

test "steering queued before a rewind extends the same turn" {
    const t = std.testing;
    const Hook = struct {
        ctl: *Controller,
        requests: usize = 0,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (e == .connecting) h.requests += 1;
            if (e == .status and e.status == .done and h.requests == 1) {
                try jsonInputLine(h.ctl, "{\"user\":\"A\"}", 1, false);
                try jsonInputLine(h.ctl, "{\"control\":\"/rewind root\"}", 2, false);
                try h.ctl.submit(.{ .branch = .{ .name = "chosen" } });
            }
        }
    };
    const replies = [_]TestPeer.Reply{ TestPeer.complete(""), TestPeer.complete("") };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var ctl: Controller = undefined;
    var hook: Hook = .{ .ctl = &ctl };
    var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
    defer rig.deinit();
    ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    // A extends the turn with a second request; check it before awaiting the
    // peer, which would otherwise wait forever for that request.
    try t.expectEqual(2, hook.requests);
    try peer.await(t.io);
    const text = out.written();
    try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
    try t.expect(std.mem.find(u8, text, "\"user\":\"A\"") != null);
    try t.expect(std.mem.find(u8, text, "\"input_tokens\":6,\"output_tokens\":4") != null);
    const result_at = std.mem.find(u8, text, "\"result\":").?;
    const branch_at = std.mem.find(u8, text, "\"action\":\"branch\"").?;
    const rewind_at = std.mem.find(u8, text, "\"action\":\"rewind\"").?;
    try t.expect(result_at < rewind_at and rewind_at < branch_at);
    try t.expectEqualStrings("chosen", rig.r.session.meta.branch);
    try t.expectEqual(m.NodeId.root, rig.r.position().head);
}

test "a full pending FIFO still admits the next cancel" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view };
    defer ctl.deinit();
    for (0..rt.steering_bound) |_| try ctl.submit(.{ .retry = false });
    ctl.active = true;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "{\"cancel\":true}\n" });
    const stdin = try tmp.dir.openFile(t.io, "input", .{});
    defer stdin.close(t.io);
    const Event = union(enum) { read: anyerror!void, timeout: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var race = Io.Select(Event).init(t.io, &storage);
    defer race.cancelDiscard();
    try race.concurrent(.read, inputJson, .{ &ctl, stdin });
    try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
    switch (try race.await()) {
        .read => |read| try read,
        .timeout => return error.CancelStarved,
    }
    try t.expectEqual(130, try ctl.driveJson("never sent"));
    try t.expectEqual(rt.steering_bound, std.mem.count(u8, out.written(), "\"retry_enabled\":false"));
}

test "duplicate cancel is silent and EOF drains the full FIFO in order" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
    defer ctl.deinit();
    try ctl.submit(.cancel);
    for (0..15) |i| try ctl.submit(.{ .steer = try a.print("message-{d}", .{i}) });
    try ctl.submit(.cancel);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "{\"user\":\"message-15\"}\n{\"user\":\"message-16\"}\n" });
    const stdin = try tmp.dir.openFile(t.io, "input", .{});
    defer stdin.close(t.io);
    var reader = try t.io.concurrent(inputJson, .{ &ctl, stdin });
    defer reader.cancel(t.io) catch {};
    const replies: [17]TestPeer.Reply = @splat(TestPeer.complete(""));
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("never sent"));
    try reader.await(t.io);
    try peer.await(t.io);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    var turns: usize = 0;
    var messages: usize = 0;
    while (lines.next()) |line| {
        const row = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        if (row.get("user")) |user| {
            try t.expectEqual(turns, messages + 1);
            try t.expectEqualStrings(try a.print("message-{d}", .{messages}), user.string);
            messages += 1;
        }
        if (row.get("result")) |result| {
            turns += 1;
            try t.expectEqual(@as(i64, @intCast(turns)), result.object.get("turn").?.integer);
            try t.expectEqualStrings(if (turns == 1) "cancelled" else "done", result.object.get("stop_reason").?.string);
        }
    }
    try t.expectEqual(18, turns);
    try t.expectEqual(17, messages);
    try t.expect(std.mem.indexOf(u8, out.written(), "NoActiveTurn") == null);
}

test "pipelined user reserves a turn before the owner pops it" {
    try expectPipelinedUser(false);
}

test "pipelined user reserves a turn for cancellation" {
    try expectPipelinedUser(true);
}

fn expectPipelinedUser(cancel: bool) !void {
    const t = std.testing;
    {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view };
        defer ctl.deinit();
        try rig.r.post(.{ .retry = true });
        try ctl.submit(.{ .retry = false });
        try ctl.submit(.{ .steer = "first" });
        try ctl.submit(if (cancel) .cancel else .{ .steer = "second" });
        ctl.finishInput();
        const replies: [2]TestPeer.Reply = @splat(TestPeer.complete(""));
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(@as(u8, if (cancel) 130 else 0), try ctl.driveJson(null));
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\"result\":"));
        try t.expect(std.mem.indexOf(u8, text, "NoActiveTurn") == null);
        const first_control = std.mem.indexOf(u8, text, "\"retry_enabled\":true").?;
        const second_control = std.mem.indexOf(u8, text, "\"retry_enabled\":false").?;
        const result_at = std.mem.indexOf(u8, text, "\"result\":").?;
        try t.expect(first_control < second_control and second_control < result_at);
        try t.expect(std.mem.indexOf(u8, text, "\"user\":\"second\"") != null or cancel);
        if (cancel) try t.expect(std.mem.indexOf(u8, text, "\"stop_reason\":\"cancelled\"") != null);
    }
}

test "active steering beyond sixteen is never dropped" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true };
    defer ctl.deinit();
    for (0..17) |i| try ctl.submit(.{ .steer = try a.print("burst-{d}", .{i}) });
    ctl.finishInput();
    const replies: [18]TestPeer.Reply = @splat(TestPeer.complete(""));
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    var user_at: usize = 0;
    for (0..17) |i| {
        const expected = try a.print("\"user\":\"burst-{d}\"", .{i});
        user_at = (std.mem.indexOfPos(u8, out.written(), user_at, expected) orelse return error.MissingSteering) + expected.len;
    }
}

test "cancel after final response does not cancel the next turn" {
    const t = std.testing;
    const Hook = struct {
        ctl: *Controller,
        sent: bool = false,

        fn report(ctx: *anyopaque, e: rt.Report) !void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            try HeadlessHost.emit(h.ctl.v, e);
            if (!h.sent and e == .status and e.status == .done) {
                h.sent = true;
                try h.ctl.submit(.{ .steer = "late first-turn steering" });
                try h.ctl.submit(.cancel);
                try h.ctl.submit(.{ .steer = "next" });
            }
        }
    };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var ctl: Controller = undefined;
    var hook: Hook = .{ .ctl = &ctl };
    var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
    defer rig.deinit();
    ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
    defer ctl.deinit();
    var export_run = try rt.HandoffRun.init(a, &rig.r, "/", null);
    ctl.handoff = &export_run;
    const replies: [2]TestPeer.Reply = @splat(TestPeer.complete(""));
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectEqual(0, try ctl.driveJson("first"));
    try t.expect(std.mem.indexOf(u8, out.written(), "\"turn\":1,\"status\":\"cancelled\"") != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "\"turn\":2,\"status\":\"done\"") != null);
    try t.expectEqual(2, std.mem.count(u8, out.written(), "\"result\":"));
    try t.expect(std.mem.indexOf(u8, out.written(), "\"user\":\"next\"") != null);
    try expectHandoff(a, out.written(), "cancelled", 1);
    try expectHandoff(a, out.written(), "done", 2);
}

test "headless exit table prioritizes unknown effects and cancellation" {
    const t = std.testing;
    try t.expectEqual(0, Outcome.of({}, .done).code);
    try t.expectEqual(130, Outcome.of(error.Canceled, .done).code);
    try t.expectEqual(1, Outcome.of(error.ProviderFailed, .@"error").code);
    try t.expectEqual(1, Outcome.of(error.MissingCredential, .blocked).code);
    try t.expectEqual(4, Outcome.of(error.EffectsUnknown, .blocked).code);
    try t.expectEqualStrings("error", Outcome.of(error.EffectsUnknown, .blocked).status);
    try t.expectEqual(77, startCode(error.MissingCredential));
    try t.expectEqual(2, startCode(error.InvalidCommand));
    try t.expectEqual(1, startCode(error.RoleMismatch));
}

const ControllerFixture = struct {
    r: rt,
    listener: Io.net.Server,

    fn hooked(hook: anytype) rt.Observer {
        const Hook = @TypeOf(hook.*);
        return .{ .ptr = hook, .receive = Hook.report, .charged = struct {
            fn charge(ptr: *anyopaque, usage: m.MeterSnapshot, complete: bool) void {
                const h: *Hook = @ptrCast(@alignCast(ptr));
                HeadlessHost.charge(h.ctl.v, usage, complete);
            }
        }.charge };
    }

    fn init(a: std.mem.Allocator, dir: Io.Dir, observer: rt.Observer) !ControllerFixture {
        const t = std.testing;
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        errdefer listener.deinit(t.io);
        const env = try a.create(std.process.Environ.Map);
        env.* = .init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        const r = try rt.init(t.allocator, t.io, dir, env, "/", .{
            .model = "fixture",
            .session_id = "turn-session",
            .defer_navigation = true,
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, false, observer);
        return .{ .r = r, .listener = listener };
    }

    fn deinit(f: *ControllerFixture) void {
        f.r.deinit();
        f.listener.deinit(std.testing.io);
    }
};

const TestPeer = struct {
    const Reply = struct { body: []const u8, status: std.http.Status = .ok };

    fn complete(comptime items: []const u8) Reply {
        return .{ .body = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ items ++ "],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n" };
    }

    fn reply(listener: *Io.net.Server, replies: []const Reply) !void {
        const t = std.testing;
        for (replies) |response| {
            var fds = [_]posix.pollfd{.{ .fd = listener.socket.handle, .events = posix.POLL.IN }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
            });
        }
    }
};

test "truncated worker ledger is marked in the limit event and handoff JSON" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    const r = &rig.r;
    r.opts.limits.max_cost_microusd = 1;
    const dir = try Io.Dir.openDirAbsolute(t.io, r.ledger_path, .{});
    defer dir.close(t.io);
    for (0..257) |i| {
        const id = try a.print("{x:0>32}", .{i});
        const data = try std.json.Stringify.valueAlloc(a, rt.ledger.Entry{ .schema = 1, .parent_run = &r.run_id, .child_run = id, .session_id = "child", .launch_path = "/", .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 0, .cost_microusd = 1, .estimated = false, .children_cost_microusd = 0 }, .{});
        try dir.writeFile(t.io, .{ .sub_path = try a.print("{s}.json", .{id}), .data = data });
    }
    try r.observeLimits(false);
    const Flag = struct { ledger_truncated: bool };
    const event = try std.json.parseFromSliceLeaky(struct { limit: Flag }, a, out.written(), .{ .ignore_unknown_fields = true });
    try t.expect(event.limit.ledger_truncated);
    var info = try rt.HandoffRun.init(a, r, "/", null);
    const paths = try r.writeHandoff(a, &info, 1, "done", .cost_limit, false, &.{.cost}, null);
    const bytes = try Io.Dir.cwd().readFileAlloc(t.io, paths.json, a, .unlimited);
    const handoff = try std.json.parseFromSliceLeaky(Flag, a, bytes, .{ .ignore_unknown_fields = true });
    try t.expect(handoff.ledger_truncated);
}

test "soft zero announces before input" {
    const t = std.testing;
    const env = std.process.Environ.Map.init(t.allocator);
    for ([_]m.Limits{ .{ .max_turns = 0 }, .{ .max_cost_microusd = 0 }, .{ .timeout_ms = 0 } }) |limits| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var opts = test_effects_opts;
        opts.interactive = false;
        opts.limits = limits;
        try t.expectEqual(0, try testRun(tmp.dir, &env, "/", opts, false, null, &out.writer));
        try t.expectEqual(1, std.mem.count(u8, out.written(), "\"limit\":{"));
    }
}

test "cost enforcement describes startup pricing, not later spend" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const replies = [_]TestPeer.Reply{ .{ .body = "" }, TestPeer.complete("") };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &replies });
    defer peer.cancel(t.io) catch {};
    for ([_]?u64{ 1, null }) |cap| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(a);
        _ = try testRun(tmp.dir, &env, "/", .{
            .model = "fixture",
            .session_id = "cost",
            .price = .{ .input = 1, .output = 1 },
            .limits = .{ .max_cost_microusd = cap, .max_turns = 2, .hard = true },
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .idle_timeout_ms = 2000, .policy = .{ .max_attempts = 1 } },
        }, false, "go", &out.writer);
        try t.expectEqual(2, std.mem.count(u8, out.written(), if (cap != null) "\"cost_enforced\":true" else "\"cost_enforced\":null"));
    }
    try peer.await(t.io);
}

test "a published notice cannot override error or cancellation" {
    for ([_]anyerror{ error.ProviderFailed, error.Canceled }) |err| {
        const result = Outcome.limited(err, null, .cost, false, false);
        try std.testing.expectEqual(if (err == error.Canceled) m.StopReason.cancelled else m.StopReason.@"error", result.reason);
    }
}

test "process deadline wakes idle JSON without creating a turn" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(pipe[0]);
    var opts = test_effects_opts;
    opts.limits = .{ .hard = true, .timeout_ms = 50 };
    const launch: Launch = .{ .version = "test", .json = true, .in = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .out = &out.writer, .err = &out.writer };
    const Race = union(enum) { done: anyerror!u8, timeout: Io.Cancelable!void };
    var storage: [2]Race = undefined;
    var race = Io.Select(Race).init(t.io, &storage);
    defer while (race.cancel()) |_| {};
    defer Io.Threaded.closeFd(pipe[1]);
    try race.concurrent(.done, run, .{ t.allocator, t.io, tmp.dir, &env, "/", opts, launch });
    try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(5), .awake });
    const result = try race.await();
    if (result == .timeout) return error.Timeout;
    try t.expectEqual(124, try result.done);
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"time\",\"hard\":true,\"idle\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"result\":") == null);
}

test "failed commit still charges and leaves the notice for the next tool batch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
    defer rig.deinit();
    const r = &rig.r;
    r.opts.limits = .{ .max_turns = 1 };
    r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    r.link.opts.idle_timeout_ms = 2000;
    const call = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"}
    );
    const replies = [_]TestPeer.Reply{ call, call, TestPeer.complete("") };
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    const huge = try a.alloc(u8, m.context.max_bytes);
    @memset(huge, 'a');
    try t.expectError(error.ContextTooLarge, r.run(.human, huge));
    for (r.limit_state.values) |state| try t.expect(!state.noticed);
    try t.expect(r.spend.cost_microusd == 5);
    try r.run(.human, "again");
    try peer.await(t.io);
    try t.expect(r.limit_state.get(.turns).noticed and r.spend.cost_microusd == 15);
    try t.expectEqual(1, std.mem.count(u8, (try r.session.snapshot(a)).bytes, "[host: turn limit 1 reached."));
}

test "wait failure after a sent preview cannot refund the attempt" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var observer = view.observer();
    observer.receive = struct {
        fn fail(_: *anyopaque, report: rt.Report) !void {
            if (report == .text) return error.PreviewFailed;
        }
    }.fail;
    var rig = try ControllerFixture.init(a, tmp.dir, observer);
    defer rig.deinit();
    rig.r.link.opts.idle_timeout_ms = 1000;
    const replies = [_]TestPeer.Reply{.{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n" }};
    var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
    defer peer.cancel(t.io) catch {};
    try t.expectError(error.PreviewFailed, rig.r.run(.human, "go"));
    try peer.await(t.io);
    try t.expect(rig.r.spend.cost_microusd == null and view.turn_usage.cost_microusd == null);
}

test "hard deadline cancels a live sleep process group and exits 124" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Io.Writer.Allocating = .init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const replies = [_]TestPeer.Reply{TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"sleep","arguments":"{\"command\":\"echo $$ > group; exec sleep 60\",\"timeout_s\":5}"}
    )};
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &replies });
    defer peer.cancel(t.io) catch {};
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const code = try testRun(tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "timeout",
        .limits = .{ .timeout_ms = 1000, .hard = true },
        .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .idle_timeout_ms = 2000, .policy = .{ .max_attempts = 1 } },
    }, false, "go", &out.writer);
    try peer.await(t.io);
    try t.expectEqual(124, code);
    try t.expect(std.mem.find(u8, out.written(), "\"status\":\"cancelled\",\"stop_reason\":\"timeout\"") != null);
    try expectHandoff(a, out.written(), "timeout", 1);
    const group = try tmp.dir.readFileAlloc(t.io, "group", a, .limited(32));
    const pid = try std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, group, "\n"), 10);
    try t.expectError(error.ProcessNotFound, posix.kill(-pid, @fromBackingInt(0)));
}

test "retry charges, hard send boundaries, soft publication and final crossings" {
    const t = std.testing;
    const failed: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.failed\",\"status\":500,\"response\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" };
    const dropped: TestPeer.Reply = .{ .body = "" };
    const call = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"},{"type":"function_call","name":"bash","call_id":"b","arguments":"{\"command\":\"true\"}"}
    );
    const end = TestPeer.complete("");
    const Case = struct { replies: []const TestPeer.Reply, limits: m.Limits, code: u8, cost: ?u64, reason: []const u8, unknown_price: bool = false };
    for ([_]Case{
        .{ .replies = &.{ failed, call }, .limits = .{ .hard = true, .max_turns = 1 }, .code = 3, .cost = 7, .reason = "turn_limit" },
        .{ .replies = &.{failed}, .limits = .{ .hard = true, .max_cost_microusd = 2 }, .code = 3, .cost = 2, .reason = "cost_limit" },
        .{ .replies = &.{dropped}, .limits = .{ .hard = true, .max_cost_microusd = 10 }, .code = 3, .cost = null, .reason = "cost_limit" },
        .{ .replies = &.{ dropped, end }, .limits = .{ .max_cost_microusd = 10 }, .code = 0, .cost = null, .reason = "done" },
        .{ .replies = &.{ call, end }, .limits = .{ .max_cost_microusd = 1 }, .code = 0, .cost = null, .reason = "done", .unknown_price = true },
        .{ .replies = &.{end}, .limits = .{ .hard = true, .max_cost_microusd = 1 }, .code = 0, .cost = 5, .reason = "done" },
        .{ .replies = &.{ call, end }, .limits = .{ .max_cost_microusd = 5, .max_turns = 1 }, .code = 0, .cost = 10, .reason = "cost_limit" },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        const r = &rig.r;
        r.opts.limits = case.limits;
        var export_run = try rt.HandoffRun.init(a, r, "/", null);
        if (!case.unknown_price) r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
        r.link.opts.policy = .{ .max_attempts = 2, .initial_delay_ms = 0 };
        r.link.opts.idle_timeout_ms = 1000;
        var ctl: Controller = .{ .r = r, .v = &view, .active = true, .eof = true };
        ctl.handoff = &export_run;
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, case.replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(case.code, try ctl.driveJson("go"));
        try peer.await(t.io);
        try t.expectEqual(case.replies.len, std.mem.count(u8, out.written(), "\"connecting\":"));
        try t.expectEqual(case.cost, r.spend.cost_microusd);
        try t.expectEqualDeep(r.spend, view.turn_usage);
        try t.expect(std.mem.find(u8, out.written(), try a.print("\"stop_reason\":\"{s}\"", .{case.reason})) != null);
        try expectHandoff(a, out.written(), case.reason, 1);
        if (case.code == 3) try t.expect(r.session.meta.status == .blocked and std.mem.find(u8, out.written(), "\"kind\":\"limit\"") != null);
        if (case.cost == null) try t.expectEqual(1, std.mem.count(u8, out.written(), "\"known\":false"));
        if (case.cost == 5) try t.expect(std.mem.find(u8, out.written(), "\"limits_crossed\":[\"cost\"]") != null);
        if (case.cost == 10) {
            const bytes = (try r.session.snapshot(a)).bytes;
            try t.expectEqual(1, std.mem.count(u8, bytes, "[host: turn limit 1, cost limit $0.000005 reached."));
            try t.expect(std.mem.find(u8, bytes, "[host:").? > std.mem.findLast(u8, bytes, "\"call_id\":\"b\"").?);
        }
    }
}

test "final answer after tool rounds: retry, opt-out and exhaustion" {
    const t = std.testing;
    const first = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"a","arguments":"{\"command\":\"true\"}"}
    );
    const second = TestPeer.complete(
        \\{"type":"function_call","name":"bash","call_id":"b","arguments":"{\"command\":\"true\"}"}
    );
    const drop: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}\n\n" };
    const answer = TestPeer.complete(
        \\{"type":"message","content":[{"type":"output_text","text":"full answer"}]}
    );
    const Case = struct { replies: []const TestPeer.Reply, opt_out: bool = false, reason: m.StopReason };
    for ([_]Case{
        .{ .replies = &.{ first, second, drop }, .opt_out = true, .reason = .stream_dropped_after_tool },
        .{ .replies = &.{ first, second, drop, answer }, .reason = .done },
        .{ .replies = &.{ first, second, drop, drop }, .reason = .stream_dropped_after_tool },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var out: Io.Writer.Allocating = .init(a);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        rig.r.link.opts.policy = .{ .max_attempts = 2, .initial_delay_ms = 0 };
        if (case.opt_out) rig.r.link.opts.policy.retry_on_midstream_drop = false;
        var handoff = try rt.HandoffRun.init(a, &rig.r, "/", null);
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = true, .eof = true, .handoff = &handoff };
        defer ctl.deinit();
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, case.replies });
        defer peer.cancel(t.io) catch {};
        try t.expectEqual(@as(u8, @intFromBool(case.reason != .done)), try ctl.driveJson("go"));
        try peer.await(t.io);
        try t.expectEqual(2, std.mem.count(u8, out.written(), "\"tool_started\":"));
        try t.expectEqual(@intFromBool(!case.opt_out), std.mem.count(u8, out.written(), "\"retrying\":"));
        if (case.reason == .done) try t.expectEqual(1, std.mem.count(u8, out.written(), "\"answer\":\"full answer\""));
        try expectHandoff(a, out.written(), @tagName(case.reason), 1);
    }
}

test "headless result ends a successful turn" {
    try expectResult(&.{TestPeer.complete("")}, null, "done", 3, 2);
}

test "headless result ends a failed provider turn" {
    try expectResult(&.{.{ .body = "bad request", .status = .bad_request }}, error.ProviderFailed, "error", 0, 0);
}

test "headless result covers both requests of a tool continuation" {
    const call =
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    ;
    try expectResult(&.{ TestPeer.complete(call), TestPeer.complete("") }, null, "done", 6, 4);
    const incomplete: TestPeer.Reply = .{ .body = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}\n\n" ++
        "data: {\"type\":\"response.incomplete\"}\n\n" };
    try expectResult(&.{ TestPeer.complete(call), incomplete }, error.ProviderFailed, "error", 3, 2);
}

fn expectResult(replies: []const TestPeer.Reply, failure: ?anyerror, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var out: Io.Writer.Allocating = .init(a);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
    defer peer.cancel(t.io) catch {};
    const handoff = try tmp.dir.createDirPathOpen(t.io, "handoff", .{ .open_options = .{ .iterate = true } });
    defer handoff.close(t.io);
    const outcome = try testRun(tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "turn-session",
        .link = .{ .url = url, .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
    }, false, "go", &out.writer);
    try t.expectEqual(@as(u8, if (failure != null) 1 else 0), outcome);
    try expectResultRows(a, out.written(), replies.len, "turn-session", status, input_tokens, output_tokens);
    if (failure == null) {
        var files = handoff.iterate();
        try t.expect(try files.next(t.io) == null);
    }
    try peer.await(t.io);
}

fn expectResultRows(a: std.mem.Allocator, bytes: []const u8, request_count: usize, session_id: []const u8, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const first = try std.json.parseFromSliceLeaky(std.json.Value, a, lines.next().?, .{});
    try t.expect(first.object.count() == 1 and first.object.contains("start"));
    const start = first.object.get("start").?.object;
    try t.expectEqual(2, start.get("schema").?.integer);
    try t.expectEqualStrings(session_id, start.get("session_id").?.string);
    try t.expectEqualStrings("test", start.get("version").?.string);
    var requests: usize = 0;
    var results: usize = 0;
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (row.object.contains("connecting")) requests += 1;
        if (row.object.contains("result")) {
            results += 1;
            try t.expect(lines.peek() == null);
            const result = try std.json.parseFromSliceLeaky(struct {
                result: struct { schema: u32, status: []const u8, input_tokens: u64, output_tokens: u64, duration_ms: u64, session_id: []const u8 },
            }, a, line, .{ .ignore_unknown_fields = true });
            try t.expectEqual(2, result.result.schema);
            const fields = row.object.get("result").?.object;
            try t.expectEqual(1, fields.get("turn").?.integer);
            try t.expectEqualStrings(if (std.mem.eql(u8, status, "done")) "done" else "error", fields.get("stop_reason").?.string);
            if (std.mem.eql(u8, status, "done")) try t.expect((fields.get("handoff") orelse .null) == .null);
            try t.expectEqual(fields.get("error").? == .string and std.mem.eql(u8, fields.get("error").?.string, "EffectsUnknown"), fields.get("effects_unknown").?.bool);
            try t.expectEqual(0, fields.get("limits_crossed").?.array.items.len);
            try t.expectEqualStrings(status, result.result.status);
            try t.expectEqual(input_tokens, result.result.input_tokens);
            try t.expectEqual(output_tokens, result.result.output_tokens);
            try t.expectEqualStrings(session_id, result.result.session_id);
        }
    }
    try t.expectEqual(request_count, requests);
    try t.expectEqual(1, results);
}

test "headless JSON normal turn and steer cancel keep event order and never emit the unsent sentinel" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var view: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try t.allocator.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    defer t.allocator.free(url);
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "m",
        .session_id = "s",
        .link = .{ .url = url, .key = "fixture", .mode = .sse },
    }, false, .{ .ptr = &view, .receive = HeadlessHost.emit });
    defer r.deinit();
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &.{TestPeer.complete("")} });
    defer peer.cancel(t.io) catch {};
    try r.run(.human, "sent");
    try peer.await(t.io);
    try r.post(.{ .steer = "UNSENT-SENTINEL" });
    try r.post(.cancel);
    try r.drainCommands();
    try t.expect(r.steered == 0 and !r.held);
    const bytes = out.written();
    try t.expect(std.mem.find(u8, bytes, "UNSENT-SENTINEL") == null and std.mem.findScalar(u8, bytes, 27) == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ "status", "steering_count", "user", "connecting", "link_state", "budget", "status", "steering_count", "cwd", "budget", "steering_count", "reconciled", "status" }, 0..) |key, i| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
        if (std.mem.eql(u8, key, "steering_count")) try t.expectEqual(@as(i64, @intFromBool(i == 7)), row.value.object.get(key).?.integer);
    }
    try t.expect(lines.next() == null);
}

const badModel: TestPeer.Reply = .{ .status = .bad_request, .body =
    \\{"error":{"message":"unknown model\ntry another\u001b"},"input":"private"}
};
const badModelDetail = "http 400: unknown model\\ntry another\\x1b";

fn expectFailureDetail(reply: TestPeer.Reply, expected: []const u8, field: enum { status, result, plain }) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(t.allocator);
    defer err.deinit();
    try runFixture(tmp.dir, .{ .in = stdin, .out = &out.writer, .err = &err.writer, .version = "test", .prompt = "go", .json = field != .plain }, &.{reply}, 1);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    if (field == .plain) {
        try t.expectEqualStrings("", out.written());
        return t.expect(std.mem.endsWith(u8, err.written(), try a.print("error: ProviderFailed: {s}\n", .{expected})));
    }
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const value = row.object.get(@tagName(field)) orelse continue;
        if (field == .status) {
            const failure = value.object.get("error") orelse continue;
            return t.expectEqualStrings(expected, failure.object.get("msg").?.string);
        }
        try t.expectEqualStrings("ProviderFailed", value.object.get("error").?.string);
        const detail = value.object.get("error_detail") orelse return error.MissingErrorDetail;
        return t.expectEqualStrings(expected, detail.string);
    }
    return error.MissingEvent;
}

test "provider detail in status escapes controls and excludes other fields" {
    try expectFailureDetail(badModel, badModelDetail, .status);
}

test "provider detail in result accompanies the stable error name" {
    try expectFailureDetail(badModel, badModelDetail, .result);
}

test "provider detail in plain failure line goes to stderr" {
    try expectFailureDetail(badModel, badModelDetail, .plain);
}

test "provider detail keeps the first non-JSON line only" {
    try expectFailureDetail(.{ .body = "unknown model\r\nprivate", .status = .bad_request }, "http 400: unknown model", .result);
}

test "provider detail redacts the echoed Authorization header on HTTP 400" {
    const reply: TestPeer.Reply = .{ .status = .bad_request, .body = "Authorization: Bearer fixture\r\nprivate" };
    const expected = "http 400: Authorization: Bearer [redacted]";
    try expectFailureDetail(reply, expected, .result);
    try expectFailureDetail(reply, expected, .plain);
}

test "provider detail redacts every decoded key in a JSON error" {
    try expectFailureDetail(.{ .status = .bad_request, .body =
        \\{"error":{"message":"fixture and fi\u0078ture"}}
    }, "http 400: [redacted] and [redacted]", .status);
}

test "provider detail redacts a key across the excerpt boundary" {
    const prefix: [197]u8 = @splat('a');
    try expectFailureDetail(.{ .body = prefix ++ "fixture", .status = .bad_request }, "http 400: " ++ prefix, .result);
}

test "provider detail stops at a UTF-8 boundary within 200 bytes" {
    const prefix: [197]u8 = @splat('a');
    try expectFailureDetail(.{ .body = prefix ++ "界more", .status = .bad_request }, "http 400: " ++ prefix ++ "界", .status);
    try expectFailureDetail(.{ .body = prefix ++ "a界more", .status = .bad_request }, "http 400: " ++ prefix ++ "a", .status);
}

test "provider detail includes the reason in a remote 400 event" {
    try expectFailureDetail(.{ .body = "data: {\"type\":\"error\",\"status\":400,\"error\":{\"message\":\"invalid input\"}}\n\n" }, "http 400: invalid input", .result);
}

test "tool_started with 65 continuation bytes does not underflow UTF-8 backtrack" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: HeadlessHost = .{
        .a = t.allocator,
        .io = t.io,
        .out = &out.writer,
        .err = &out.writer,
        .tty = null,
        .host = "local",
        .json = true,
        .heartbeat_ms = 1000,
    };
    const cont: [65]u8 = @splat(0x80);
    try HeadlessHost.emit(&v, .{ .tool_started = &cont });
    try t.expectEqual(0, v.tool_len);
    try t.expectEqual(.tool, v.phase);
    const boundary = @as([63]u8, @splat('a')) ++ "界";
    try HeadlessHost.emit(&v, .{ .tool_started = boundary });
    try t.expectEqual(63, v.tool_len);
    try t.expectEqualStrings(boundary[0..63], v.tool_id[0..v.tool_len]);
}

fn fillBlockingPipe(fd: posix.fd_t) !void {
    const fl = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
    if (posix.errno(fl) != .SUCCESS) return error.FcntlFailed;
    const saved: usize = @intCast(fl);
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, saved | nonblock)) != .SUCCESS) return error.FcntlFailed;
    defer _ = posix.system.fcntl(fd, posix.F.SETFL, saved);
    const chunk: [4096]u8 = @splat(' ');
    while (true) {
        const rc = posix.system.write(fd, &chunk, chunk.len);
        if (posix.errno(rc) == .AGAIN) break;
        if (posix.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
    var one: [1]u8 = .{' '};
    while (true) {
        const rc = posix.system.write(fd, &one, 1);
        if (posix.errno(rc) == .AGAIN) break;
        if (posix.errno(rc) != .SUCCESS) return error.WriteFailed;
    }
}

fn drainPipe(fd: posix.fd_t) void {
    var buf: [4096]u8 = undefined;
    while (posix.read(fd, &buf)) |n| {
        if (n == 0) return;
    } else |_| return;
}

fn waitStreamLocked(v: *HeadlessHost) !void {
    const deadline_ms = Io.Clock.awake.now(std.testing.io).toMilliseconds() + 2000;
    while (Io.Clock.awake.now(std.testing.io).toMilliseconds() < deadline_ms) {
        if (!v.stream_lock.tryLock()) return;
        v.stream_lock.unlock(std.testing.io);
        try Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.StreamNotLocked;
}

test "pipe backpressure never deadlocks SIGINT or submit(.cancel) on turn_lock/stream_lock" {
    const t = std.testing;
    // Case 1: stdout pipe fills just before turn finalization (writeResult).
    {
        const Hook = struct {
            ctl: *Controller,
            pipe_wr: posix.fd_t,
            filled: Io.Event = .unset,

            fn report(ctx: *anyopaque, e: rt.Report) !void {
                const h: *@This() = @ptrCast(@alignCast(ctx));
                try HeadlessHost.emit(h.ctl.v, e);
                if (e == .status and e.status == .done) {
                    try fillBlockingPipe(h.pipe_wr);
                    h.filled.set(t.io);
                }
            }
        };
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var ctl: Controller = undefined;
        var hook: Hook = .{ .ctl = &ctl, .pipe_wr = pipe[1] };
        var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
        defer rig.deinit();
        ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
        defer ctl.deinit();
        const replies = [_]TestPeer.Reply{TestPeer.complete("")};
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        var driver = try t.io.concurrent(Controller.driveJson, .{ &ctl, "go" });
        defer _ = driver.cancel(t.io) catch {};
        try hook.filled.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        try waitStreamLocked(&view);
        // While writeResult is blocked holding stream_lock on the full pipe,
        // interrupt() and submit(.steer) must acquire turn_lock immediately.
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, struct {
            fn act(c: *Controller) !void {
                try c.interrupt();
                try c.submit(.{ .steer = "queued" });
            }
        }.act, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        const code = try driver.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
        try peer.await(t.io);
    }

    // Case 2: stdout pipe fills during an active turn; submit(.cancel) + interrupt() cancel promptly.
    {
        const Hook = struct {
            ctl: *Controller,
            pipe_wr: posix.fd_t,
            filled: Io.Event = .unset,

            fn report(ctx: *anyopaque, e: rt.Report) !void {
                const h: *@This() = @ptrCast(@alignCast(ctx));
                try HeadlessHost.emit(h.ctl.v, e);
                if (e == .connecting) {
                    try fillBlockingPipe(h.pipe_wr);
                    h.filled.set(t.io);
                }
            }
        };
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var ctl: Controller = undefined;
        var hook: Hook = .{ .ctl = &ctl, .pipe_wr = pipe[1] };
        var rig = try ControllerFixture.init(a, tmp.dir, ControllerFixture.hooked(&hook));
        defer rig.deinit();
        ctl = .{ .r = &rig.r, .v = &view, .active = true, .eof = true };
        defer ctl.deinit();
        const call = TestPeer.complete(
            \\{"type":"function_call","name":"bash","call_id":"slow","arguments":"{\"command\":\"sleep 30\",\"timeout_s\":30}"}
        );
        const replies = [_]TestPeer.Reply{call};
        var peer = try t.io.concurrent(TestPeer.reply, .{ &rig.listener, &replies });
        defer peer.cancel(t.io) catch {};
        var driver = try t.io.concurrent(Controller.driveJson, .{ &ctl, "go" });
        defer _ = driver.cancel(t.io) catch {};
        try hook.filled.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        try waitStreamLocked(&view);
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, struct {
            fn act(c: *Controller) !void {
                try c.submit(.cancel);
                try c.interrupt();
            }
        }.act, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        const code = try driver.await(t.io);
        try t.expectEqual(@as(u8, 130), code);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
        try peer.await(t.io);
    }

    // Case 3: idle submit(.cancel) releases turn_lock before HeadlessHost.emit("NoActiveTurn").
    {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        var rd_open = true;
        var wr_open = true;
        defer if (rd_open) Io.Threaded.closeFd(pipe[0]);
        defer if (wr_open) Io.Threaded.closeFd(pipe[1]);
        try fillBlockingPipe(pipe[1]);
        const out_file: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
        var out_buf: [64]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var view: HeadlessHost = .{ .a = a, .io = t.io, .out = &out_w.interface, .err = &out_w.interface, .tty = null, .host = "local", .json = true };
        var rig = try ControllerFixture.init(a, tmp.dir, view.observer());
        defer rig.deinit();
        var ctl: Controller = .{ .r = &rig.r, .v = &view, .active = false };
        defer ctl.deinit();
        var sub = try t.io.concurrent(Controller.submit, .{ &ctl, .cancel });
        defer _ = sub.cancel(t.io) catch {};
        try waitStreamLocked(&view);
        const Race = union(enum) { done: anyerror!void, timeout: Io.Cancelable!void };
        var storage: [2]Race = undefined;
        var race = Io.Select(Race).init(t.io, &storage);
        defer race.cancelDiscard();
        try race.concurrent(.done, Controller.interrupt, .{&ctl});
        try race.concurrent(.timeout, Io.sleep, .{ t.io, .fromSeconds(2), .awake });
        switch (try race.await()) {
            .done => |res| try res,
            .timeout => return error.LockDeadlock,
        }
        var drainer = try t.io.concurrent(drainPipe, .{pipe[0]});
        try sub.await(t.io);
        Io.Threaded.closeFd(pipe[1]);
        wr_open = false;
        drainer.await(t.io);
        Io.Threaded.closeFd(pipe[0]);
        rd_open = false;
    }

    // Case 4: plain-mode finishPlain serializes under stream_lock without holding turn_lock.
    {
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(t.allocator);
        defer err_w.deinit();
        var view: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &err_w.writer, .tty = null, .host = "local", .json = false };
        defer view.answer.deinit(t.allocator);
        try view.answer.appendSlice(t.allocator, "final answer");
        view.stream_lock.lockUncancelable(t.io);
        var finished = try t.io.concurrent(HeadlessHost.finishPlain, .{ &view, Outcome{ .code = 0, .status = "done", .reason = .done }, undefined });
        defer _ = finished.cancel(t.io) catch {};
        try Io.sleep(t.io, .fromMilliseconds(20), .awake);
        // Must not have written while stream_lock is held by another caller.
        try t.expectEqual(@as(usize, 0), out.written().len);
        view.stream_lock.unlock(t.io);
        try finished.await(t.io);
        try t.expectEqualStrings("final answer\n", out.written());
    }
}

test "heartbeat writes to injected Launch.heartbeat_fd instead of hardcoded stdout/stderr" {
    const t = std.testing;
    const SlowPeer = struct {
        fn reply(listener: *Io.net.Server, delay_ms: i64, response: TestPeer.Reply) !void {
            var fds = [_]posix.pollfd{.{ .fd = listener.socket.handle, .events = posix.POLL.IN }};
            if (try posix.poll(&fds, 5000) == 0) return error.Timeout;
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            try Io.sleep(t.io, .fromMilliseconds(delay_ms), .awake);
            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
            });
        }
    };
    const stdin = try Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    defer stdin.close(t.io);
    for ([_]bool{ true, false }) |json| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const hb = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        defer Io.Threaded.closeFd(hb[0]);
        defer Io.Threaded.closeFd(hb[1]);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var peer = try t.io.concurrent(SlowPeer.reply, .{ &listener, 120, TestPeer.complete("") });
        defer peer.cancel(t.io) catch {};
        var env = std.process.Environ.Map.init(a);
        const out_file = try tmp.dir.createFile(t.io, "out.log", .{});
        defer out_file.close(t.io);
        const err_file = try tmp.dir.createFile(t.io, "err.log", .{});
        defer err_file.close(t.io);
        var out_buf: [4096]u8 = undefined;
        var err_buf: [4096]u8 = undefined;
        var out_w = out_file.writerStreaming(t.io, &out_buf);
        var err_w = err_file.writerStreaming(t.io, &err_buf);
        const code = try run(t.allocator, t.io, tmp.dir, &env, "/", .{
            .model = "fixture",
            .session_id = "hb",
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
        }, .{
            .version = "test",
            .json = json,
            .prompt = "go",
            .heartbeat_ms = 20,
            .heartbeat_fd = hb[1],
            .in = stdin,
            .out = &out_w.interface,
            .err = &err_w.interface,
        });
        try peer.await(t.io);
        try t.expectEqual(@as(u8, 0), code);
        var buf: [4096]u8 = undefined;
        const n = try posix.read(hb[0], &buf);
        const got = buf[0..n];
        if (json) {
            try t.expect(std.mem.find(u8, got, "\"heartbeat\":{\"turn\":1,\"phase\":\"model\"") != null);
        } else {
            try t.expect(std.mem.find(u8, got, "[heartbeat] model ") != null);
        }
        const out_text = try tmp.dir.readFileAlloc(t.io, "out.log", a, .unlimited);
        const err_text = try tmp.dir.readFileAlloc(t.io, "err.log", a, .unlimited);
        try t.expect(std.mem.find(u8, out_text, "heartbeat") == null);
        try t.expect(std.mem.find(u8, err_text, "heartbeat") == null);
    }
}

test "HeadlessHost notifyIdle closes the postFiles to changed.wait gap 1000 times" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    var host: HeadlessHost = .{ .a = t.allocator, .io = t.io, .out = &out.writer, .err = &out.writer, .tty = null, .host = "local", .json = true };
    var rig = try ControllerFixture.init(arena.allocator(), tmp.dir, host.observer());
    defer rig.deinit();
    const r = &rig.r;
    const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };
    for (0..1000) |i| {
        // The real worker's non-worktree path needs no provider or Git subprocess.
        r.capture = .{ .active = true };
        r.capture.worker = try t.io.concurrent(@TypeOf(r.capture).run, .{r});
        try r.capture.ready.waitTimeout(t.io, limit);
        {
            host.turn_lock.lockUncancelable(t.io);
            defer host.turn_lock.unlock(t.io);
            try t.expect(!r.mail().files);
            r.closeFiles();
            if (i % 2 == 0) {
                // Force publication in the gap after the negative predicate check,
                // before registering as a waiter. The other half race freely.
                const q = &r.queue;
                q.mutex.lockUncancelable(t.io);
                defer q.mutex.unlock(t.io);
                while (q.files == null) try q.ready.waitTimeout(t.io, &q.mutex, limit);
            }
            try host.changed.waitTimeout(t.io, &host.turn_lock, limit);
            try t.expect(r.mail().files);
        }
        r.drainFiles();
        try t.expect(!r.mail().files and r.capture.worker == null);
    }
}
