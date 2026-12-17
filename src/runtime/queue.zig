//! One mailbox. Previews are advisory; the terminal result carries complete, lossless semantics.

const std = @import("std");
const m = @import("hanu_model");
const p = @import("hanu_provider");
const Io = std.Io;
const Q = @This();

pub const steering_bound = 16;
pub const CommandMode = enum { all, live, steering, controls };

pub const Inspect = enum { tree, context };
pub const Background = union(enum) { list, all, cancel: m.task.Id };

pub const Input = struct {
    id: u64 = 0, // stamped under the mailbox lock for queued submissions
    text: []const u8,
    raw: ?[]const u8 = null,
};

pub const Command = union(enum) {
    bg: Background,
    task_window: u32,
    cancel,
    clear,
    segment,
    ack_effects,
    inspect: Inspect,
    rewind: m.NodeId,
    branch: struct { name: []const u8, head: ?m.NodeId = null },
    steer: []const u8,
    enqueue: Input,
    recall: struct { tail: u64, request: u64 },
    retry: ?bool,
};

pub const Kind = enum { model, exec, timer };
pub const Key = struct { epoch: m.Epoch, attempt: u64 };

pub const Event = struct {
    key: Key,
    data: union(enum) {
        command: Command,
        preview: p.codec.Notice,
        output: struct {
            id: []const u8,
            text: []const u8,
            total: u64,
        },
        background_ready, // synthesized only by take; never occupies a slot
        ended: Kind,
        wake: ?p.transport.Ticket,
    },
    owned: ?*std.heap.ArenaAllocator = null,

    fn arena(e: *Event, a: std.mem.Allocator) !std.mem.Allocator {
        const ar = try a.create(std.heap.ArenaAllocator);
        ar.* = .init(a);
        e.owned = ar;
        return ar.allocator();
    }

    pub fn release(e: Event, a: std.mem.Allocator) void {
        if (e.owned) |ar| {
            ar.deinit();
            a.destroy(ar);
        }
    }
};

pub const FileResult = struct {
    arena: std.heap.ArenaAllocator,
    value: m.TurnFiles,
};

items: [256]Event = undefined,
// Like background completion, this single receipt never consumes a control slot.
files: ?FileResult = null,
len: usize = 0,
mutex: Io.Mutex = .init,
ready: Io.Condition = .init,
cancel_pending: bool = false,
// Reservations span in-flight mail and owner entries, not a second text queue.
input_seq: u64 = 0,
input_tail: u64 = 0,
input_count: usize = 0,
cancel_through: u64 = 0,
completion_seq: u64 = 0,
observed_seq: u64 = 0,
cancelling: usize = 0,
completed: std.AutoHashMapUnmanaged(TaskKey, Completion) = .empty,
expected: std.AutoHashMapUnmanaged(TaskKey, Expected) = .empty,
defer_navigation: bool = false,

const TaskKey = struct { slot: u32, generation: u64 };
const Expected = struct { token: m.task.Token, started: bool = false, cancelling: bool = false };
fn identity(t: m.task.Token) TaskKey {
    return .{ .slot = t.slot, .generation = t.generation };
}

fn urgent(e: Event) bool {
    return e.data == .command and switch (e.data.command) {
        .bg => |bg| bg != .list,
        .cancel, .clear, .segment, .rewind, .branch => true,
        else => false,
    };
}

fn remove(q: *Q, i: usize) Event {
    const e = q.items[i];
    std.mem.copyForwards(Event, q.items[i .. q.len - 1], q.items[i + 1 .. q.len]);
    q.len -= 1;
    return e;
}

fn windowIndex(q: *const Q) ?usize {
    for (q.items[0..q.len], 0..) |e, i| {
        if (e.data == .command and e.data.command == .task_window) return i;
    }
    return null;
}

pub fn post(q: *Q, io: Io, a: std.mem.Allocator, in: Event) !void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    var e = in;
    if (e.data == .preview and q.len >= 248) return;
    if (e.data == .command and e.data.command == .task_window) {
        if (q.windowIndex()) |i| {
            q.items[i].data.command = e.data.command;
            return;
        }
    }
    if (e.data == .command and !urgent(e) and q.len >= 252) return error.QueueFull;
    // Reserve two slots for joined workers. Keep distinct commands in arrival order:
    // e.g. a branch followed by a rewind must create the branch before moving it.
    if (e.data == .command and e.data.command == .cancel) q.cancel_through = q.input_seq;
    if (urgent(e) and q.len >= 254) {
        if (e.data.command != .cancel) return error.QueueFull;
        q.cancel_pending = true;
        q.ready.signal(io);
        return;
    }
    if (q.len == 256) return error.QueueFull; // At most two joined workers may own a terminal slot.
    if (e.data == .preview or (e.data == .command and (e.data.command == .steer or e.data.command == .enqueue or e.data.command == .branch))) {
        const g = try e.arena(a);
        errdefer e.release(a);
        switch (e.data) {
            .command => |*cmd| switch (cmd.*) {
                .enqueue => |*v| {
                    if (v.text.len > 65536 or (v.raw != null and v.raw.?.len > 65536)) return error.MessageTooLong;
                    if (q.input_count == steering_bound) return error.SteeringFull;
                    v.text = try g.dupe(u8, v.text);
                    if (v.raw) |raw| v.raw = try g.dupe(u8, raw);
                    q.input_seq = try std.math.add(u64, q.input_seq, 1);
                    v.id = q.input_seq;
                    q.input_tail = v.id;
                    q.input_count += 1;
                },
                .steer => |v| {
                    if (v.len > 65536) return error.MessageTooLong;
                    cmd.* = .{ .steer = try g.dupe(u8, v) };
                },
                .branch => |v| cmd.* = .{ .branch = .{ .head = v.head, .name = try g.dupe(u8, v.name) } },
                else => {},
            },
            .preview => |*n| switch (n.*) {
                .text, .reasoning => |v| {
                    if (v.len > 8192) {
                        e.release(a);
                        return;
                    }
                    const copy = try g.dupe(u8, v);
                    n.* = if (n.* == .text) .{ .text = copy } else .{ .reasoning = copy };
                },
                .ready => |v| {
                    const cwd = v.args.cwd orelse "";
                    const description = v.args.description orelse "";
                    if (v.args.command.len + cwd.len + description.len > 8192) {
                        e.release(a);
                        return;
                    }
                    n.* = .{ .ready = .{ .call_id = try g.dupe(u8, v.call_id), .args = .{
                        .command = try g.dupe(u8, v.args.command),
                        .description = if (v.args.description) |s| try g.dupe(u8, s) else null,
                        .timeout_s = v.args.timeout_s,
                        .cwd = if (v.args.cwd) |s| try g.dupe(u8, s) else null,
                    } } };
                },
            },
            else => unreachable,
        }
    }
    q.items[q.len] = e;
    q.len += 1;
    q.ready.signal(io);
}

// Advisory tail snapshot. Never wait for a full mailbox or for the renderer; replace an
// older snapshot of the same call. The worker continues to drain both pipes on all paths.
pub fn output(q: *Q, io: Io, a: std.mem.Allocator, key: Key, id: []const u8, parts: [2][]const u8, total: u64) void {
    if (!q.mutex.tryLock()) return;
    defer q.mutex.unlock(io);
    for (q.items[0..q.len], 0..) |e, i| if (e.data == .output and std.meta.eql(e.key, key) and std.mem.eql(u8, e.data.output.id, id)) {
        q.remove(i).release(a);
        break;
    };
    if (q.len >= 248) return;
    var e: Event = .{ .key = key, .data = undefined };
    const g = e.arena(a) catch return;
    defer e.release(a);
    const last = parts[1][parts[1].len - @min(parts[1].len, 4096) ..];
    const first = parts[0][parts[0].len - @min(parts[0].len, 4096 - last.len) ..];
    var tail = @import("hanu_exec").Sink.text(g, &.{ first, last }) catch return;
    while (tail.len > 4096) tail = tail[(std.unicode.utf8ByteSequenceLength(tail[0]) catch unreachable)..];
    e.data = .{ .output = .{ .id = g.dupe(u8, id) catch return, .text = tail, .total = total } };
    q.items[q.len] = e;
    e.owned = null;
    q.len += 1;
    q.ready.signal(io);
}

pub fn inputTail(q: *Q, io: Io) u64 {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.input_tail;
}

pub fn cancelThrough(q: *Q, io: Io) u64 {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.cancel_through;
}

/// Never roll back a newer submission while the owner releases an older one.
pub fn releaseInput(q: *Q, io: Io, id: u64, previous: u64) void {
    if (id == 0) return;
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    if (id == q.input_tail) q.input_tail = previous;
    q.input_count -= 1;
}

/// Only for hard failure/exit, after releasing the owner's entries. Navigation
/// instead preserves mail posted after the control in FIFO order.
pub fn discardInputs(q: *Q, io: Io, a: std.mem.Allocator) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    var i = q.len;
    while (i > 0) {
        i -= 1;
        const data = q.items[i].data;
        if (data == .command and (data.command == .steer or data.command == .enqueue or data.command == .recall)) q.remove(i).release(a);
    }
    q.input_tail = 0;
    q.input_count = 0;
}

pub fn postFiles(q: *Q, io: Io, result: FileResult) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    std.debug.assert(q.files == null);
    q.files = result;
    q.ready.signal(io);
}

pub fn takeFiles(q: *Q, io: Io) ?FileResult {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    defer q.files = null;
    return q.files;
}

/// The empty observation is the admission point for the next guard.
pub fn hasPendingWork(q: *Q, io: Io) bool {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.files != null or q.completed.count() != 0 or q.cancel_pending or q.commandIndex(.live) != null;
}

pub fn hasCommands(q: *Q, io: Io) bool {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.cancel_pending or q.commandIndex(.all) != null;
}

pub fn hasSteering(q: *Q, io: Io) bool {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    for (q.items[0..q.len]) |e| {
        if (e.data == .command and (e.data.command == .steer or e.data.command == .enqueue)) return true;
    }
    return false;
}

pub fn popCommand(q: *Q, io: Io) ?Event {
    return q.popCommandMatching(io, .all);
}

pub fn popCommandMatching(q: *Q, io: Io, mode: CommandMode) ?Event {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.commandLocked(mode);
}

fn commandIndex(q: *Q, mode: CommandMode) ?usize {
    var deferred = false;
    for (q.items[0..q.len], 0..) |e, i| {
        if (e.data != .command) continue;
        const cmd = e.data.command;
        switch (mode) {
            .all => return i,
            .steering => switch (cmd) {
                .task_window => continue,
                .steer, .enqueue => return i,
                else => return null,
            },
            .controls => return if (cmd == .steer or cmd == .enqueue) null else i,
            .live => {
                if (q.defer_navigation and switch (cmd) {
                    .rewind, .branch, .clear, .segment => true,
                    else => false,
                }) deferred = true;
                // Navigation and its successors wait for the result. Cancel can
                // still stop the current worker without moving the selected head.
                if (!deferred or cmd == .cancel) return i;
            },
        }
    }
    return null;
}

fn commandLocked(q: *Q, mode: CommandMode) ?Event {
    if (q.cancel_pending) {
        if (mode == .steering) return null;
        q.cancel_pending = false;
        return .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = .cancel } };
    }
    return if (q.commandIndex(mode)) |i| q.remove(i) else null;
}

// A notification is not a receipt: leave the level intact for collect.
fn edgeLocked(q: *Q) ?Event {
    if (q.completed.count() == 0 or q.observed_seq == q.completion_seq) return null;
    q.observed_seq = q.completion_seq;
    return .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .background_ready };
}

pub fn take(q: *Q, io: Io, want: Kind, joining: bool) !Event {
    try q.mutex.lock(io);
    defer q.mutex.unlock(io);
    while (true) {
        if (!joining) {
            if (q.commandLocked(.live)) |e| return e;
            if (q.edgeLocked()) |e| return e;
        }
        for (q.items[0..q.len], 0..) |e, i| switch (e.data) {
            .background_ready => unreachable,
            .command => {},
            .preview => if (want == .model) return q.remove(i),
            .output => if (want == .exec) return q.remove(i),
            .ended => |k| if (k == want) return q.remove(i),
            .wake => if (want == .timer) return q.remove(i),
        };
        // During join, prefer terminal events and defer controls. A long
        // reap must still serve task pages and background readiness.
        if (joining) {
            if (q.edgeLocked()) |e| return e;
            if (q.windowIndex()) |i| return q.remove(i);
        }
        try q.ready.wait(io, &q.mutex);
    }
}

pub fn clear(q: *Q, io: Io, a: std.mem.Allocator) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    q.cancel_pending = false;
    while (q.len > 0) q.remove(q.len - 1).release(a);
}

/// Reserve both maps before publishing a foreground batch. Completion must not allocate.
pub fn reserve(q: *Q, io: Io, a: std.mem.Allocator, n: usize) !void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    const size: u32 = @intCast(q.expected.count() + n);
    try q.expected.ensureTotalCapacity(a, size);
    try q.completed.ensureTotalCapacity(a, size);
}

pub fn deinitTasks(q: *Q, a: std.mem.Allocator) void {
    q.expected.deinit(a);
    q.completed.deinit(a);
}

pub fn expect(q: *Q, io: Io, t: m.task.Token) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    q.expected.putAssumeCapacityNoClobber(identity(t), .{ .token = t });
}

/// Starts use the existing token latch, never a lossy preview. An early
/// completion without a successful spawn is itself the acknowledgment.
pub fn started(q: *Q, io: Io, token: m.task.Token) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    const entry = q.expected.getPtr(identity(token)) orelse return;
    if (!std.meta.eql(entry.token, token)) return;
    entry.started = true;
    q.ready.signal(io);
}

pub fn awaitStart(q: *Q, io: Io, token: m.task.Token, controls: bool) ?bool {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    while (true) {
        if (q.expected.get(identity(token)).?.started) return true;
        if (q.readyLocked(token)) return false;
        if (controls and (q.cancel_pending or q.commandIndex(.live) != null)) return null;
        q.ready.waitUncancelable(io, &q.mutex);
    }
}

pub fn complete(q: *Q, io: Io, t: m.task.Token) bool {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    const key = identity(t);
    const entry = q.expected.get(key) orelse return false;
    if (!std.meta.eql(entry.token, t) or q.completed.contains(key)) return false;
    if (entry.cancelling) q.cancelling -= 1;
    q.completion_seq += 1;
    q.completed.putAssumeCapacityNoClobber(key, .{ .token = t, .seq = q.completion_seq });
    q.ready.signal(io);
    return true;
}

pub fn cancellingTask(q: *Q, io: Io, t: m.task.Token, value: bool) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    const key = identity(t);
    const entry = q.expected.getPtr(key) orelse return;
    if (entry.cancelling == value or q.completed.contains(key)) return;
    entry.cancelling = value;
    if (value) q.cancelling += 1 else q.cancelling -= 1;
}

/// The owner holds the mailbox lock while copying a single window.
pub fn readyLocked(q: *Q, t: m.task.Token) bool {
    const stamp = q.completed.get(identity(t)) orelse return false;
    return std.meta.eql(stamp.token, t);
}

pub fn readyCount(q: *Q, io: Io) usize {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.completed.count();
}

pub fn runningCount(q: *Q, io: Io) usize {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.expected.count() - q.completed.count();
}

pub fn watermark(q: *Q, io: Io) u64 {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.completion_seq;
}

pub const Completion = struct { token: m.task.Token, seq: u64 };

pub fn collect(q: *Q, io: Io, a: std.mem.Allocator, buf: []Completion) []Completion {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    var it = q.completed.iterator();
    const n = q.completed.count();
    for (buf[0..n]) |*dest| {
        const e = it.next().?;
        dest.* = e.value_ptr.*;
        std.debug.assert(q.expected.remove(e.key_ptr.*));
    }
    q.completed.clearRetainingCapacity();
    if (q.expected.count() == 0) {
        q.expected.clearAndFree(a);
        q.completed.clearAndFree(a);
    }
    return buf[0..n];
}
