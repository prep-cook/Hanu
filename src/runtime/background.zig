//! Bounded worker storage. Only the owner changes phase; a worker can only fill
//! its own receipt and ring the mailbox. Its arena never borrows a foreground batch.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const exec = @import("hanu_exec");
const Mail = @import("queue.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const task = m.task;

/// A bounded owner snapshot, independent of the slot arena and the current Meta.
pub const TaskView = struct {
    slot: u32 = 0,
    id: task.Id,
    state: enum { staged, running, ready, cancel_requested, unknown },
    cancel_staged: bool = false,
    progress: ?task.Progress = null,
    archive_pending: bool = false,
    timeout_s: u32,
    start_ms: ?i64 = null,
    command: [160]u8 = @splat(0),

    pub fn init(id: Text, timeout_s: u32) TaskView {
        // Both the handoff and recovered Meta require canonical task IDs.
        return .{ .id = task.Id.parse(id) catch unreachable, .timeout_s = timeout_s, .state = .unknown };
    }

    pub fn preview(v: *TaskView, cmd: Text) void {
        singleLine(&v.command, cmd);
    }
};

/// Copy into a zero-filled value buffer without splitting UTF-8 or retaining controls.
pub fn singleLine(dest: []u8, cmd: Text) void {
    if (!std.unicode.utf8ValidateSlice(cmd)) return;
    var it = std.unicode.Utf8View.initUnchecked(cmd).iterator();
    var n: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        const cp = std.unicode.utf8Decode(bytes) catch unreachable;
        const part = if (m.isControlOrLineBreak(cp)) " " else bytes;
        if (n + part.len > dest.len - "…".len) {
            @memcpy(dest[n..][0.."…".len], "…");
            break;
        }
        @memcpy(dest[n..][0..part.len], part);
        n += part.len;
    }
}

fn compare(x: u32, y: u32) std.math.Order {
    return std.math.order(x, y);
}

/// Only the owner mutates this index. Hash-table growth never moves a worker.
pub const Set = struct {
    const Entry = struct { run: ?*Slot, id: task.Id, timeout_s: u32 };
    a: A,
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    ids: std.AutoHashMapUnmanaged(task.Id, u32) = .empty,
    order: std.ArrayList(u32) = .empty,
    holes: std.PriorityQueue(u32, void, struct {
        fn order(_: void, x: u32, y: u32) std.math.Order {
            return compare(x, y);
        }
    }.order) = .empty,
    limit: u32 = task.capacity,
    high: u32 = 0,
    unknown: usize = 0,
    joined: usize = 0,
    version: u64 = 1,

    pub fn restore(a: A, pending: []const Store.PendingBg) !Set {
        var set: Set = .{ .a = a };
        errdefer set.deinit();
        for (pending) |p| {
            try set.entries.put(a, p.slot, .{ .run = null, .id = try task.Id.parse(p.id), .timeout_s = p.timeout_s });
            try set.order.append(a, p.slot);
        }
        std.mem.sort(u32, set.order.items, {}, std.sort.asc(u32));
        set.unknown = pending.len;
        return set;
    }

    pub fn deinit(set: *Set) void {
        var it = set.entries.valueIterator();
        while (it.next()) |e| if (e.run) |s| {
            s.free();
            set.a.destroy(s);
        };
        set.entries.deinit(set.a);
        set.ids.deinit(set.a);
        set.order.deinit(set.a);
        set.holes.deinit(set.a);
        set.* = .{ .a = set.a, .limit = set.limit, .version = set.version + 1 };
    }

    pub fn get(set: *const Set, i: u32) ?*Slot {
        return (set.entries.get(i) orelse return null).run;
    }

    pub fn lower(set: *const Set, i: u32) usize {
        return std.sort.lowerBound(u32, set.order.items, i, compare);
    }

    pub fn add(set: *Set, store: *Store, op: task.Op, shell: m.ShellSnapshot, cwd: Text) !u32 {
        if (set.entries.count() >= set.limit) return error.TaskLimit;
        return set.insert(store, op, shell, cwd, false);
    }

    /// No admission policy: this process already exists. Never add it to Plan.reserved.
    pub fn adopt(set: *Set, store: *Store, id: Text, spec: m.CommandSpec, shell: m.ShellSnapshot, cwd: Text) !u32 {
        return set.insert(store, .{ .op = .watch, .id = id, .command = spec.command, .timeout_s = spec.timeout_s }, shell, cwd, true);
    }

    fn insert(set: *Set, store: *Store, op: task.Op, shell: m.ShellSnapshot, cwd: Text, adopted: bool) !u32 {
        if (set.unknown != 0) return error.EffectsUnknown;
        const i = set.holes.peek() orelse set.high;
        const id = try task.Id.parse(op.id);
        if ((id.op == task.handover_op) != adopted) return error.InvalidTask;
        if (!id.validSlot(i)) return error.TaskLimit;
        if (set.ids.contains(id)) return error.InvalidTask;
        // Retirement, including rollback after a failed commit, cannot allocate.
        try set.holes.ensureTotalCapacity(set.a, i + 1);
        try set.order.ensureUnusedCapacity(set.a, 1);
        try set.entries.ensureUnusedCapacity(set.a, 1);
        try set.ids.ensureUnusedCapacity(set.a, 1);
        const s = try set.a.create(Slot);
        errdefer set.a.destroy(s);
        s.* = .{};
        try s.prepare(store, op, shell, cwd);
        if (set.holes.pop() == null) set.high += 1;
        set.entries.putAssumeCapacityNoClobber(i, .{ .run = s, .id = id, .timeout_s = s.spec.timeout_s });
        set.ids.putAssumeCapacityNoClobber(id, i);
        set.order.insertAssumeCapacity(set.lower(i), i);
        set.version += 1;
        return i;
    }

    pub fn release(set: *Set, i: u32, lost: bool) void {
        const e = set.entries.getPtr(i).?;
        const s = e.run.?;
        if (s.phase == .joined) set.joined -= 1;
        _ = set.ids.remove(e.id);
        s.free();
        set.a.destroy(s);
        set.version += 1;
        if (lost) {
            e.run = null;
            set.unknown += 1;
        } else {
            _ = set.entries.remove(i);
            set.holes.push(set.a, i) catch unreachable;
        }
    }

    /// Compact once per settlement, not once per worker.
    pub fn compact(set: *Set) void {
        if (set.entries.count() == 0) return set.deinit();
        var n: usize = 0;
        for (set.order.items) |i| if (set.entries.contains(i)) {
            set.order.items[n] = i;
            n += 1;
        };
        set.order.items.len = n;
    }
};

pub const Plan = struct {
    reserved: std.ArrayList(u32) = .empty,
    cancel: std.ArrayList(u32) = .empty,
    remaining: u8 = task.max_batch,
    inhibit: bool = false,

    pub fn discard(p: *Plan, set: *Set) void {
        for (p.reserved.items) |i| set.release(i, false);
        if (p.reserved.items.len != 0) set.compact();
        if (p.cancel.items.len != 0) set.version += 1;
        p.reserved.deinit(set.a);
        p.cancel.deinit(set.a);
        p.reserved = .empty;
        p.cancel = .empty;
    }

    pub fn revoke(p: *Plan, set: *Set, i: u32) void {
        const index = std.mem.findScalar(u32, p.reserved.items, i).?;
        _ = p.reserved.orderedRemove(index);
        set.release(i, false);
        _ = set.order.orderedRemove(set.lower(i));
        if (set.entries.count() == 0) set.deinit();
    }

    pub fn delta(p: *Plan, a: A, set: *Set) !Store.Delta {
        const buf = try a.alloc(Store.Registration, p.reserved.items.len);
        for (p.reserved.items, buf) |i, *dst| {
            const s = set.get(i).?;
            dst.* = .{ .slot = i, .id = s.id, .timeout_s = s.spec.timeout_s, .command_hash = m.BlobHash.of(s.spec.command) };
        }
        return .{ .limit = set.limit, .cancel = p.cancel.items, .new = buf };
    }

    /// Apply only operations issued in this call. Human revocations made while
    /// Bash ran take precedence over the stale state in its handoff.
    pub fn accept(p: *Plan, set: *Set, store: *Store, accepted: Store.Handoff.Accepted, shell: m.ShellSnapshot, cwd: Text) !void {
        if (p.inhibit) return;
        p.remaining -= @intCast(accepted.ops.len);
        try p.reserved.ensureUnusedCapacity(set.a, accepted.ops.len);
        try p.cancel.ensureUnusedCapacity(set.a, accepted.ops.len);
        for (accepted.ops) |op| switch (op.op) {
            .watch => {
                if (accepted.table.find(op.id) == null) continue;
                p.reserved.appendAssumeCapacity(try set.add(store, op, shell, cwd));
            },
            .cancel => {
                const i = set.ids.get(try task.Id.parse(op.id)) orelse continue;
                const s = set.get(i).?;
                if (s.phase == .reserved) {
                    p.revoke(set, i);
                } else if (std.mem.findScalar(u32, p.cancel.items, i) == null) {
                    p.cancel.appendAssumeCapacity(i);
                    set.version += 1;
                }
            },
        };
    }
};

pub const Wake = struct { ptr: ?*anyopaque = null, notifyIdle: ?*const fn (*anyopaque) void = null };

pub const Worker = struct {
    policy: task.Policy,
    budget: *exec.Archive.Budget,
    changed: *std.atomic.Value(u64),
    startup: *Io.Mutex,
    queue: *Mail,
    activity: *exec.TurnDiff.Activity,
    base: *const std.process.Environ.Map,
    private_env: []const Text,
    worker_env: []const m.EnvEntry,
    self_exe: ?[]const u8,
    host_env: []const m.EnvEntry,
    wake: Wake,
};

pub const ChildEnv = struct {
    entries: [6]m.EnvEntry,
    turns: [10]u8,
    cost: [24]u8,
    timeout: [21]u8,
};

pub const Slot = struct {
    phase: enum { free, reserved, running, joined } = .free,
    io: Io = undefined,
    mem: std.heap.ArenaAllocator = undefined,
    scratch: Io.Dir = undefined,
    id: Text = undefined,
    branch_ref: Text = undefined,
    path: Text = undefined,
    spec: m.CommandSpec = undefined,
    shell: m.ShellSnapshot = undefined,
    child_env: ChildEnv = undefined,
    token: task.Token = undefined,
    start_ms: i64 = 0,
    stop: exec.Cancellation = .init(false),
    bg: exec.Background = .{},
    monitor: exec.Archive.Monitor = .{ .changed = undefined },
    reported: bool = false,
    future: ?Io.Future(void) = null,
    adopted: ?*std.heap.ArenaAllocator = null,
    result: ?m.BackgroundResult = null,
    /// The end of the verified archive, for the settlement preview. Empty when it could not be read.
    tail: Text = "",
    start: ?task.Facts = null,

    fn prepare(s: *Slot, store: *Store, op: task.Op, shell: m.ShellSnapshot, cwd: Text) !void {
        std.debug.assert(s.phase == .free);
        s.mem = .init(store.gpa);
        errdefer s.mem.deinit();
        const a = s.mem.allocator();
        s.io = store.io;
        s.id = try a.dupe(u8, op.id);
        s.spec = .{ .command = try a.dupe(u8, op.command.?), .timeout_s = op.timeout_s.? };
        const delta = try a.alloc(m.EnvEntry, shell.env_delta.len);
        for (delta, shell.env_delta) |*dst, src| dst.* = .{ .key = try a.dupe(u8, src.key), .value = if (src.value) |v| try a.dupe(u8, v) else null };
        s.shell = .{ .cwd = try a.dupe(u8, cwd), .env_delta = delta };
        s.branch_ref = try a.dupe(u8, &m.BlobHash.of(store.meta.branch).hex());
        var buf: [128]u8 = undefined;
        s.path = try a.dupe(u8, try task.archivePath(&buf, s.id));
        // The owner joins every worker before closing the session.
        s.scratch = store.dir;
        s.phase = .reserved;
    }

    pub fn free(s: *Slot) void {
        std.debug.assert(s.phase != .running and s.future == null);
        if (s.phase != .free) {
            s.mem.deinit();
            s.* = .{};
        }
    }

    pub fn awaitWorker(s: *Slot) void {
        if (s.future) |*f| f.await(s.io);
        s.future = null;
        if (s.adopted) |mem| {
            const a = mem.child_allocator;
            mem.deinit();
            a.destroy(mem);
            s.adopted = null;
        }
    }

    pub fn launch(s: *Slot, worker: Worker) void {
        std.debug.assert(s.phase == .reserved);
        s.phase = .running;
        s.monitor.changed = worker.changed;
        s.bg.archive = .{ .policy = worker.policy, .shared = worker.budget, .monitor = &s.monitor };
        s.start_ms = Io.Clock.awake.now(s.io).toMilliseconds();
        worker.queue.expect(s.io, s.token);
        s.future = s.io.concurrent(run, .{ s, worker }) catch |err| {
            s.bg.archive.retire();
            s.result = s.failure(err);
            s.notify(worker);
            return;
        };
    }

    fn notify(s: *Slot, w: Worker) void {
        if (w.queue.complete(s.io, s.token)) {
            if (w.wake.notifyIdle) |f| f(w.wake.ptr.?);
        }
    }

    fn failure(s: *Slot, err: anyerror) m.BackgroundResult {
        return .{
            .id = s.id,
            .origin_head = s.token.origin_head,
            .branch_ref = s.branch_ref,
            .status = if (err == error.Canceled) .cancelled else .spawn_failed,
            .cause = if (err == error.Canceled) null else @errorName(err),
            .exit_code = null,
            .observed_bytes = 0,
            .saved_bytes = 0,
            .log_incomplete = false,
            .duration_ms = 0,
            .archive = null,
        };
    }

    fn run(s: *Slot, w: Worker) void {
        defer s.notify(w);
        const archive = &s.bg.archive;
        defer archive.retire();
        // Serialize only descriptor acquisition, never supervision or reaping.
        w.startup.lockUncancelable(s.io);
        const Ack = struct {
            q: *Mail,
            slot: *Slot,
            fn notify(ptr: *anyopaque) void {
                const ack: *@This() = @ptrCast(@alignCast(ptr));
                ack.q.started(ack.slot.io, ack.slot.token);
            }
        };
        var ack: Ack = .{ .q = w.queue, .slot = s };
        s.bg.startup = w.startup;
        s.bg.on_spawn = .{ .ptr = &ack, .notify = Ack.notify };
        defer s.bg.endStartup(s.io);
        if (exec.descriptors.denied()) |reason| {
            s.result = s.failure(error.fd_headroom);
            s.result.?.headroom = reason;
            return;
        }
        const file = Store.createBackgroundArchive(s.io, s.scratch, s.id) catch |err| switch (err) {
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                s.result = s.failure(err);
                return;
            },
            else => null,
        };
        if (file == null) {
            archive.fail(.open);
            archive.publish(s.io);
        }
        var writer: Io.File.Writer = undefined;
        var discard: Io.Writer = .failing;
        if (file) |f| writer = f.writerStreaming(s.io, &.{});
        const tool = exec.run(s.mem.allocator(), s.io, w.base, s.shell, s.spec, .{
            .scratch = s.scratch,
            .private_env = w.private_env,
            .worker_env = w.worker_env,
            .self_exe = w.self_exe,
            .host_env = w.host_env,
            .background = &s.bg,
            .activity = w.activity,
            .spawned = &s.bg.spawned,
            .spill = if (file == null) &discard else &writer.interface,
            .spill_path = s.path,
            .call_id = s.id,
            .cancel = &s.stop,
        }) catch |err| {
            // Missing evidence after spawn is not proof of a terminal status.
            const path = s.finishArchive(file);
            if (!s.bg.spawned) {
                var receipt = s.failure(err);
                receipt.archive = path;
                receipt.log_incomplete = archive.progress.log_incomplete;
                receipt.archive_error = archive.progress.archive_error;
                s.result = receipt;
            }
            return;
        };
        s.finish(file, tool);
    }

    pub fn finish(s: *Slot, file: ?Io.File, out: anyerror!m.ToolExec) void {
        const path = s.finishArchive(file);
        const tool = out catch return;
        const progress = s.bg.archive.progress;
        const exited = !tool.timed_out and !tool.cancelled and tool.exit_code != null;
        s.result = .{
            .id = s.id,
            .origin_head = s.token.origin_head,
            .branch_ref = s.branch_ref,
            .status = if (exited) .exited else if (tool.timed_out) .timeout else if (tool.cancelled) .cancelled else .signaled,
            .exit_code = if (exited) tool.exit_code else null,
            .signal = if (!tool.cancelled and !tool.timed_out) s.bg.signal else null,
            .duration_ms = tool.duration_ms,
            .observed_bytes = tool.total_bytes,
            .saved_bytes = progress.saved_bytes,
            .cut = progress.cut,
            .cut_offset = progress.cut_offset,
            .archive_error = progress.archive_error,
            .log_incomplete = tool.log_incomplete or progress.log_incomplete,
            .archive = path,
        };
    }

    // Keep the original descriptor pinned until the path, link count and size
    // have been checked. Never attest to a replacement or truncate a prefix.
    fn finishArchive(s: *Slot, file: ?Io.File) ?Text {
        const f = file orelse return null;
        const archive = &s.bg.archive;
        defer archive.publish(s.io);
        defer f.close(s.io);
        if (!archive.progress.hasArchive()) return null;
        f.sync(s.io) catch archive.fail(.sync);
        const current = Store.openArchiveAt(s.io, s.scratch, s.path) catch return s.unverified(.identity);
        defer current.close(s.io);
        const named = current.stat(s.io) catch return s.unverified(.identity);
        const pinned = f.stat(s.io) catch return s.unverified(.identity);
        if (named.inode != pinned.inode or pinned.nlink != 1 or pinned.permissions.toMode() & 0o7777 != 0o600) return s.unverified(.identity);
        if (pinned.size != archive.progress.saved_bytes) return s.unverified(.size);
        // This worker has just synced and checked the file, so the read adds no new kind of wait.
        s.tail = s.readTail(current, pinned.size) catch "";
        return s.path;
    }

    fn readTail(s: *Slot, file: Io.File, size: u64) !Text {
        const buf = try s.mem.allocator().alloc(u8, @intCast(@min(size, 4096)));
        return buf[0..try file.readPositionalAll(s.io, buf, size - buf.len)];
    }

    fn unverified(s: *Slot, reason: task.ArchiveError) ?Text {
        s.bg.archive.fail(reason);
        return null;
    }
};

test "S3 sync, replacement and size failures are not policy cuts" {
    const t = std.testing;
    for ([_]task.ArchiveError{ .sync, .identity, .size }) |fault| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const id = "bg-1-1-1";
        var buf: [128]u8 = undefined;
        var vt = t.io.vtable.*;
        if (fault == .sync) vt.fileSync = Io.failingFileSync;
        var slot: Slot = .{ .io = .{ .userdata = t.io.userdata, .vtable = &vt }, .path = try task.archivePath(&buf, id), .scratch = tmp.dir, .mem = .init(t.allocator) };
        defer slot.mem.deinit();
        const file = try Store.createBackgroundArchive(t.io, tmp.dir, id);
        try file.writeStreamingAll(t.io, "abc");
        slot.bg.archive.progress = .{ .saved_bytes = 3, .observed_bytes = 3 };
        if (fault == .identity) {
            try tmp.dir.deleteFile(t.io, slot.path);
            const replacement = try Store.createBackgroundArchive(t.io, tmp.dir, id);
            defer replacement.close(t.io);
            try replacement.writeStreamingAll(t.io, "xyz");
        }
        if (fault == .size) try file.writeStreamingAll(t.io, "d");
        const path = slot.finishArchive(file);
        const progress = slot.bg.archive.progress;
        try t.expectEqual(fault, progress.archive_error.?);
        try t.expectEqual(fault == .sync, path != null);
        try t.expect(progress.log_incomplete and progress.cut == null);
        try t.expectEqual(3, progress.saved_bytes);
        // Only a verified file gives the preview.
        try t.expectEqualStrings(if (fault == .sync) "abc" else "", slot.tail);
    }
}

test "handover: terminal verification cannot restore an unverified empty archive" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = "bg-1-1-17";
    var buf: [128]u8 = undefined;
    var slot: Slot = .{ .io = t.io, .path = try task.archivePath(&buf, id), .scratch = tmp.dir };
    const f = try Store.createBackgroundArchive(t.io, tmp.dir, id);
    slot.bg.archive.fail(.identity);
    try t.expect(slot.finishArchive(f) == null);
}
