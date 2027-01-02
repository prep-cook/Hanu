const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const HeadlessHost = @import("host.zig");
const Controller = @This();
pub const Ticker = @import("heartbeat.zig").Ticker(Controller);

pub const feedback_flush_ms: u64 = 2000;

r: *rt,
v: *HeadlessHost,
pending: [rt.steering_bound]Pending = undefined,
first: usize = 0,
len: usize = 0,
active: bool = false,
starting: bool = false,
finishing: bool = false,
finish_timeout: Io.Event = .unset,
cancel_posted: bool = false,
eof: bool = false,
interrupted: bool = false,
feedback_flushed: bool = false,
turn_id: u64 = 0,
expired: bool = false,
deadline_hit: ?u64 = null,
handoff: ?*rt.HandoffRun = null,
handoff_error: ?[]const u8 = null,
/// Image files for the first prompt only.
images: []const []const u8 = &.{},

const Pending = struct {
    command: rt.Command,
    for_start: bool,

    fn dupe(a: std.mem.Allocator, cmd: rt.Command) !rt.Command {
        var owned = cmd;
        switch (owned) {
            .steer => |*text| text.* = try a.dupe(u8, text.*),
            .branch => |*branch| branch.name = try a.dupe(u8, branch.name),
            .feedback => |*fb| {
                const id = if (fb.id) |s| try a.dupe(u8, s) else null;
                errdefer if (id) |s| a.free(s);
                const note = if (fb.note) |s| try a.dupe(u8, s) else null;
                errdefer if (note) |s| a.free(s);
                const call_id = if (fb.call_id) |s| try a.dupe(u8, s) else null;
                fb.id = id;
                fb.note = note;
                fb.call_id = call_id;
            },
            else => {},
        }
        return owned;
    }

    fn free(p: Pending, a: std.mem.Allocator) void {
        switch (p.command) {
            .steer => |text| a.free(text),
            .branch => |branch| a.free(branch.name),
            .feedback => |fb| {
                if (fb.id) |s| a.free(s);
                if (fb.note) |s| a.free(s);
                if (fb.call_id) |s| a.free(s);
            },
            else => {},
        }
    }
};

pub fn deadline(c: *Controller, ms: u64) void {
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

pub fn deinit(c: *Controller) void {
    c.r.shutdownFiles();
    while (c.len != 0) c.pop().free(c.r.gpa);
}

fn pop(c: *Controller) Pending {
    const line = c.pending[c.first];
    c.first = (c.first + 1) % c.pending.len;
    c.len -= 1;
    return line;
}

pub fn submit(c: *Controller, cmd: rt.Command) !void {
    const io = c.r.io;
    no_active: {
        try c.v.turn_lock.lock(io);
        defer c.v.turn_lock.unlock(io);
        if (cmd == .cancel) {
            if (!c.active or c.finishing) break :no_active;
            return c.requestCancel();
        }
        while (c.len == c.pending.len) try c.v.changed.wait(io, &c.v.turn_lock);
        // New input must not overtake rows already waiting for their own turn.
        if (c.active and !c.starting and !c.finishing and !c.cancel_posted and c.len == 0) {
            if (c.postActive(cmd)) |_| return else |err| switch (err) {
                error.QueueFull, error.SteeringFull => {},
                else => return err,
            }
        }
        // The scanner's arena dies as soon as submit returns.
        const owned = try Pending.dupe(c.r.gpa, cmd);
        if (cmd == .steer and !c.active and !c.hasPendingUser() and !c.r.mail().steering) {
            c.active = true;
            c.starting = true;
        }
        c.pending[(c.first + c.len) % c.pending.len] = .{ .command = owned, .for_start = c.starting and !c.cancel_posted };
        c.len += 1;
        c.v.changed.broadcast(io);
        return;
    }
    try HeadlessHost.emit(c.v, .{ .diagnostic = "NoActiveTurn" });
}

fn postActive(c: *Controller, cmd: rt.Command) !void {
    // Reserve the same capacity in flight and in runtime steering.
    try c.r.post(if (cmd == .steer) .{ .enqueue = .{ .text = cmd.steer } } else cmd);
}

fn hasPendingUser(c: *const Controller) bool {
    for (0..c.len) |i|
        if (c.pending[(c.first + i) % c.pending.len].command == .steer) return true;
    return false;
}

fn requestCancel(c: *Controller) !void {
    if (c.cancel_posted) return;
    // Earlier idle controls still own the mailbox until the start is claimed.
    if (!c.starting) try c.r.post(.cancel);
    c.cancel_posted = true;
}

pub fn finishInput(c: *Controller) void {
    const io = c.r.io;
    c.v.turn_lock.lockUncancelable(io);
    defer c.v.turn_lock.unlock(io);
    c.eof = true;
    c.v.changed.broadcast(io);
}

pub fn interrupt(c: *Controller) !void {
    const io = c.r.io;
    c.v.turn_lock.lockUncancelable(io);
    defer c.v.turn_lock.unlock(io);
    c.interrupted = true;
    c.v.changed.broadcast(io);
    if (c.active and !c.finishing) try c.requestCancel();
}

fn endTurn(c: *Controller) void {
    c.v.turn_lock.lockUncancelable(c.r.io);
    defer c.v.turn_lock.unlock(c.r.io);
    c.finishing = false;
    c.active = false;
    c.cancel_posted = false;
}

const Frozen = struct { turn_id: u64, canceled: bool, deadline: bool };

// Freeze before export: new input now belongs to the next turn. Steering
// can emit reports, so take it unlocked and recheck for a concurrent cancel.
fn freeze(c: *Controller, succeeded: bool) !?Frozen {
    const r = c.r;
    var took = false;
    while (true) {
        {
            c.v.turn_lock.lockUncancelable(r.io);
            defer c.v.turn_lock.unlock(r.io);
            if (took and !c.cancel_posted) return null;
            if (!succeeded or c.cancel_posted or !r.hasNextSteering()) {
                // A late cancel can sit behind steering. Don't let drain stop before it.
                if (c.cancel_posted) r.clearInputs();
                c.turn_id += 1;
                c.finishing = true;
                return .{ .turn_id = c.turn_id, .canceled = c.cancel_posted, .deadline = c.deadline_hit == c.turn_id };
            }
        }
        took = try r.takeSteering();
    }
}

pub fn turn(c: *Controller, initial: ?[]const u8) !u8 {
    const r = c.r;
    const v = c.v;
    defer c.endTurn();
    const start = Io.Clock.awake.now(r.io);
    const note_since = if (r.note_file != null) Io.Clock.real.now(r.io).toNanoseconds() else 0;
    errdefer r.closeFiles();
    r.beginLimits();
    v.turn_usage = .{};
    v.models = .{ .requested = r.opts.model };
    v.terminal_status = null;
    v.dropped_after_tool = false;
    v.unanswered = false;
    r.commanded = false;
    const ran, const succeeded, const frozen = blk: {
        var ticker = Ticker.start(c, start.toMilliseconds());
        defer if (ticker) |*f| f.cancel(r.io);
        var prompt = initial;
        while (true) : (prompt = null) {
            const attempt = r.runWithImages(.human, prompt, c.images);
            c.images = &.{};
            const ok = if (attempt) |_| true else |_| false;
            const state = try c.freeze(ok) orelse continue;
            break :blk .{ attempt, ok, state };
        }
    };
    try r.observeLimits(false);
    const blocked = r.opts.limits.hard and r.limit_hit != null;
    const result = if (frozen.canceled and (succeeded or blocked)) error.Canceled else ran;
    var outcome = HeadlessHost.Outcome.limited(result, v.terminal_status, r.limit_hit, r.opts.limits.hard, frozen.deadline);
    if (outcome.failure) |err| if (r.retry_expired and err == error.ProviderFailed) {
        outcome.reason = .timeout;
    };
    if (v.dropped_after_tool and outcome.reason == .@"error") outcome.reason = .stream_dropped_after_tool;
    // Cancellation and hard limits have their own codes; a soft limit keeps its reason.
    if (outcome.code == 0 and v.unanswered) {
        outcome.code = 1;
        outcome.status = "error";
        outcome.failure = error.EmptyAnswer;
        if (outcome.reason == .done) outcome.reason = .@"error";
    }
    outcome.code = HeadlessHost.failureCode(outcome.code, r.commanded);
    r.closeFiles();
    const elapsed = start.durationTo(Io.Clock.awake.now(r.io)).toMilliseconds();
    var kinds: [std.enums.values(m.LimitKind).len]m.LimitKind = undefined;
    var crossed = std.ArrayList(m.LimitKind).initBuffer(&kinds);
    for (std.enums.values(m.LimitKind)) |kind| if (r.limit_state.get(kind).crossed) crossed.appendAssumeCapacity(kind);
    var ar = std.heap.ArenaAllocator.init(r.gpa);
    defer ar.deinit();
    const export_needed = outcome.reason != .done and c.handoff != null;
    if (outcome.reason != .done) outcome.handoff_error = c.handoff_error;
    if (r.note_file != null or export_needed) {
        c.optional(exportTurn, .{ c, ar.allocator(), note_since, frozen.turn_id, crossed.items, &outcome }) catch |err| {
            outcome.handoff = null;
            if (export_needed) outcome.handoff_error = @errorName(err);
        };
    }
    if (outcome.handoff_error) |err| std.log.warn("handoff: {s}", .{err});
    try v.finish(outcome, @intCast(elapsed), frozen.turn_id, r, crossed.items);
    return outcome.code;
}

// A signal can arrive in the middle of a probe. Cancel and join only the
// optional work, never the owner that still has to write the result.
fn optional(c: *Controller, comptime work: anytype, args: std.meta.ArgsTuple(@TypeOf(work))) !void {
    if (c.finish_timeout.isSet()) return error.Timeout;
    const Race = union(enum) { done: void, timeout: Io.Cancelable!void };
    var slots: [2]Race = undefined;
    var race = Io.Select(Race).init(c.r.io, &slots);
    defer race.cancelDiscard();
    try race.concurrent(.timeout, Io.Event.wait, .{ &c.finish_timeout, c.r.io });
    try race.concurrent(.done, work, args);
    switch (try race.await()) {
        .done => {},
        .timeout => return error.Timeout,
    }
}

pub fn shutdownFiles(c: *Controller) void {
    if (c.r.capture.worker == null) return;
    c.optional(rt.shutdownFiles, .{c.r}) catch {
        c.r.capture.stop.set(c.r.io);
        c.r.shutdownFiles();
    };
}

/// Drain pending async feedback writes and acks once before exit.
pub fn flushFeedback(c: *Controller) void {
    if (c.feedback_flushed) return;
    c.feedback_flushed = true;
    const timeout_ms: u64 = if (c.finish_timeout.isSet()) 0 else feedback_flush_ms;
    const summary = c.r.flushFeedback(timeout_ms);
    if (summary.unsaved == 0 and summary.failed == 0) return;
    c.v.stream_lock.lockUncancelable(c.r.io);
    defer c.v.stream_lock.unlock(c.r.io);
    if (summary.unsaved != 0 and summary.failed != 0) {
        c.v.err.print("warning: feedback shutdown: {d} unsaved, {d} failed\n", .{ summary.unsaved, summary.failed }) catch return;
    } else if (summary.unsaved != 0) {
        c.v.err.print("warning: feedback shutdown: {d} unsaved\n", .{summary.unsaved}) catch return;
    } else {
        c.v.err.print("warning: feedback shutdown: {d} failed\n", .{summary.failed}) catch return;
    }
    c.v.err.flush() catch {};
}

fn exportTurn(c: *Controller, a: std.mem.Allocator, note_since: i96, turn_id: u64, crossed: []const m.LimitKind, outcome: *HeadlessHost.Outcome) void {
    const r = c.r;
    const note = r.turnNote(a, note_since);
    if (note != null) outcome.note_file = r.note_file;
    if (outcome.reason == .done) return;
    const info = c.handoff orelse return;
    if (c.finish_timeout.isSet()) {
        outcome.handoff_error = @errorName(error.Timeout);
        return;
    }
    outcome.handoff = r.writeHandoff(a, info, turn_id, outcome.status, outcome.reason, outcome.unknown(), crossed, note) catch |err| {
        outcome.handoff_error = @errorName(err);
        return;
    };
}

const Work = union(enum) { steering, line: Pending };

fn next(c: *Controller) !?Work {
    const r = c.r;
    var observed_expired = false;
    poll: while (true) {
        r.drainFiles();
        try r.drainReceipts();
        // Only inspect predicates and claim work under turn_lock. Joining
        // a file worker or emitting a report here can block its producer.
        const step: enum { observe_idle, observe_and_stop, take_steering } = blk: {
            try c.v.turn_lock.lock(r.io);
            defer c.v.turn_lock.unlock(r.io);
            if (c.interrupted or (c.expired and r.opts.limits.hard)) {
                if (c.expired and !observed_expired) break :blk .observe_and_stop;
                return null;
            }
            if (!c.starting and r.hasNextSteering()) {
                c.active = true;
                break :blk .take_steering;
            }
            while (c.len == 0 and !c.eof and !c.interrupted) {
                if (c.expired and !observed_expired) break :blk .observe_idle;
                const mail = r.mail();
                if (mail.files or mail.receipts) continue :poll;
                try c.v.changed.wait(r.io, &c.v.turn_lock);
            }
            if (c.interrupted or c.len == 0) return null;
            const p = c.pop();
            errdefer p.free(r.gpa);
            if (p.command == .steer) {
                c.active = true;
                if (p.for_start) {
                    while (c.len != 0 and c.pending[c.first].for_start) {
                        const follow = c.pop();
                        defer follow.free(r.gpa);
                        try c.postActive(follow.command);
                    }
                    c.starting = false;
                    if (c.cancel_posted) try r.post(.cancel);
                }
            }
            c.v.changed.broadcast(r.io);
            return .{ .line = p };
        };
        switch (step) {
            .observe_and_stop, .observe_idle => {
                observed_expired = true;
                try r.observeLimits(true);
                if (step == .observe_and_stop or r.opts.limits.hard) return null;
            },
            .take_steering => {
                errdefer c.endTurn();
                if (try r.takeSteering()) return .steering;
                c.endTurn();
            },
        }
    }
}

fn drain(c: *Controller) !void {
    while (true) {
        if (c.r.drainCommands()) |_| return else |err| switch (err) {
            error.NotCommittedBoundary, error.TaskUnavailable, error.EffectsUnknown => try HeadlessHost.emit(c.v, .{ .diagnostic = @errorName(err) }),
            else => return err,
        }
    }
}

pub fn driveJson(c: *Controller, initial: ?[]const u8) !u8 {
    defer c.flushFeedback();
    var code: u8 = 0;
    if (initial) |prompt| {
        code = try c.turn(prompt);
        try c.drain();
    }
    while (try c.next()) |work| {
        defer if (work == .line) work.line.free(c.r.gpa);
        switch (work) {
            .steering => code = try c.turn(null),
            .line => |p| switch (p.command) {
                .steer => |text| code = try c.turn(text),
                else => try c.r.post(p.command),
            },
        }
        try c.drain();
    }
    return code;
}
