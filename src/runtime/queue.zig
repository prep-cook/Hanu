//! One mailbox. Previews are advisory; the terminal result carries complete, lossless semantics.

const std = @import("std");
const m = @import("hanu_model");
const p = @import("hanu_provider");
const fb = @import("feedback.zig");
const Io = std.Io;
const Q = @This();

pub const FeedbackInput = fb.FeedbackInput;

pub const steering_bound = 16;
pub const CommandMode = enum { all, live, steering, controls, window, any_input, feedback };

pub const Inspect = enum { tree, context };
pub const Background = union(enum) { list, all, cancel: m.task.Id };

pub const Input = struct {
    id: u64 = 0, // stamped under the mailbox lock for queued submissions
    text: []const u8,
    raw: ?[]const u8 = null,
};

pub const MoveToken = struct { key: Key, ordinal: u16 };
pub const Movable = struct { token: MoveToken, start_ms: i64 };

pub const Command = union(enum) {
    move_to_background: MoveToken,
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
    feedback: FeedbackInput,
    feedback_targets,
};

pub const Kind = enum { model, exec, timer };
pub const Key = struct { epoch: m.Epoch, attempt: u64 };

pub const Event = struct {
    key: Key,
    data: union(enum) {
        command: Command,
        preview: p.codec.Notice,
        output: struct { id: []const u8, text: []const u8, total: u64 },
        background_ready, // synthesized only by take; never occupies a slot
        receipts_ready, // likewise
        spawned: Movable,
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
// Feedback receipts are linked through their own jobs and take no slot either.
receipts: std.DoublyLinkedList = .{},
len: usize = 0,
mutex: Io.Mutex = .init,
ready: Io.Condition = .init,
cancel_pending: bool = false,
movable: ?MoveToken = null,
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

pub fn post(q: *Q, io: Io, a: std.mem.Allocator, in: Event) !void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    var e = in;
    if (e.data == .spawned) q.movable = e.data.spawned.token;
    if (e.data == .command and e.data.command == .move_to_background) {
        if (!std.meta.eql(q.movable orelse return, e.data.command.move_to_background)) return;
        if (q.len >= 252) return error.QueueFull;
        q.movable = null; // one key per spawn, never a request for the next sibling
    }
    if (e.data == .preview and q.len >= 248) return;
    if (e.data == .command and e.data.command == .task_window) if (q.commandIndex(.window)) |i| {
        q.items[i].data.command = e.data.command;
        return;
    };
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
    errdefer e.release(a);
    switch (e.data) {
        .command => |*cmd| switch (cmd.*) {
            .enqueue => |*v| {
                if (v.text.len > 65536 or (v.raw orelse @as([]const u8, "")).len > 65536) return error.MessageTooLong;
                if (q.input_count == steering_bound) return error.SteeringFull;
                const g = try e.arena(a);
                v.text = try g.dupe(u8, v.text);
                if (v.raw) |raw| v.raw = try g.dupe(u8, raw);
                q.input_seq = try std.math.add(u64, q.input_seq, 1);
                v.id = q.input_seq;
                q.input_tail = v.id;
                q.input_count += 1;
            },
            .steer => |*v| {
                if (v.len > 65536) return error.MessageTooLong;
                v.* = try (try e.arena(a)).dupe(u8, v.*);
            },
            .branch => |*v| v.name = try (try e.arena(a)).dupe(u8, v.name),
            .feedback => |*v| {
                if ((v.id orelse @as([]const u8, "")).len > fb.max_mailbox_bytes or
                    (v.note orelse @as([]const u8, "")).len > fb.max_mailbox_bytes or
                    (v.call_id orelse @as([]const u8, "")).len > fb.max_mailbox_bytes) return error.MessageTooLong;
                if (v.id != null or v.note != null or v.call_id != null) {
                    const g = try e.arena(a);
                    if (v.id) |s| v.id = try g.dupe(u8, s);
                    if (v.note) |s| v.note = try g.dupe(u8, s);
                    if (v.call_id) |s| v.call_id = try g.dupe(u8, s);
                }
            },
            else => {},
        },
        .preview => |*notice| switch (notice.*) {
            .text, .reasoning => |*v| {
                if (v.len > 8192) return;
                v.* = try (try e.arena(a)).dupe(u8, v.*);
            },
            .ready => |*v| {
                const args = &v.args;
                if (args.command.len + (args.cwd orelse @as([]const u8, "")).len + (args.description orelse @as([]const u8, "")).len > 8192) return;
                const g = try e.arena(a);
                v.call_id = try g.dupe(u8, v.call_id);
                args.command = try g.dupe(u8, args.command);
                if (args.description) |text| args.description = try g.dupe(u8, text);
                if (args.cwd) |cwd| args.cwd = try g.dupe(u8, cwd);
                v.invalid = null; // a preview can outlive the attempt
            },
        },
        else => {},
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

pub fn postReceipt(q: *Q, io: Io, receipt: *fb.Receipt) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    q.receipts.append(&receipt.node);
    q.ready.signal(io);
}

pub fn takeReceipt(q: *Q, io: Io) ?*fb.Receipt {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return @fieldParentPtr("node", q.receipts.popFirst() orelse return null);
}

pub fn popCommandMatching(q: *Q, io: Io, mode: CommandMode) ?Event {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    return q.commandLocked(mode);
}

pub fn commandIndex(q: *Q, mode: CommandMode) ?usize {
    var deferred = false;
    for (q.items[0..q.len], 0..) |e, i| {
        if (e.data != .command) continue;
        const cmd = e.data.command;
        switch (mode) {
            .all => return i,
            .window => if (cmd == .task_window) return i,
            .any_input => if (cmd == .steer or cmd == .enqueue) return i,
            .feedback => if (cmd == .feedback) return i,
            .steering => switch (cmd) {
                .task_window, .feedback, .feedback_targets => continue,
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
        if (mode == .steering or mode == .feedback) return null;
        q.cancel_pending = false;
        return .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = .cancel } };
    }
    return if (q.commandIndex(mode)) |i| q.remove(i) else null;
}

pub fn countFeedback(q: *Q, io: Io) usize {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    var n: usize = 0;
    for (q.items[0..q.len]) |e| {
        if (e.data == .command and e.data.command == .feedback) n += 1;
    }
    return n;
}

// A notification is not a receipt: leave the level intact for collect.
fn edgeLocked(q: *Q) ?Event {
    if (q.receipts.first != null) return .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .receipts_ready };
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
            .background_ready, .receipts_ready => unreachable,
            .command => {},
            .preview => if (want == .model) return q.remove(i),
            .spawned, .output => if (want == .exec) return q.remove(i),
            .ended => |k| if (k == want) return q.remove(i),
            .wake => if (want == .timer) return q.remove(i),
        };
        // During join, prefer terminal events and defer controls. A long
        // reap must still serve task pages and background readiness.
        if (joining) {
            if (q.edgeLocked()) |e| return e;
            if (q.commandIndex(.window)) |i| return q.remove(i);
        }
        try q.ready.wait(io, &q.mutex);
    }
}

pub fn closeMove(q: *Q, io: Io, a: std.mem.Allocator, token: MoveToken, id: []const u8) void {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    q.movable = null;
    var i = q.len;
    while (i > 0) {
        i -= 1;
        const e = q.items[i];
        if (!std.meta.eql(token.key, e.key)) continue;
        if (e.data == .spawned or (e.data == .output and std.mem.eql(u8, id, e.data.output.id))) q.remove(i).release(a);
    }
}

/// Called under the same lock as post, immediately before the non-reaping exit probe.
pub fn stoppingLocked(q: *const Q) bool {
    if (q.cancel_pending) return true;
    for (q.items[0..q.len]) |e| if (urgent(e) and e.data.command != .bg) return true;
    return false;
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

pub fn completions(q: *Q, io: Io) struct { ready: usize, running: usize, watermark: u64 } {
    q.mutex.lockUncancelable(io);
    defer q.mutex.unlock(io);
    const ready = q.completed.count();
    return .{ .ready = ready, .running = q.expected.count() - ready, .watermark = q.completion_seq };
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
