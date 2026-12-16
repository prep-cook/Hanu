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

pub fn bit(i: usize) u4 {
    return @as(u4, 1) << @intCast(i);
}

/// A bounded owner snapshot, independent of the slot arena and the current Meta.
pub const TaskView = struct {
    id: task.Id,
    state: enum { staged, running, ready, cancel_requested, unknown },
    cancel_staged: bool = false,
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
        const part = if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) " " else bytes;
        if (n + part.len > dest.len - "…".len) {
            @memcpy(dest[n..][0.."…".len], "…");
            break;
        }
        @memcpy(dest[n..][0..part.len], part);
        n += part.len;
    }
}

pub const Plan = struct {
    reserved: u4 = 0,
    cancel: u4 = 0,
    remaining: u8 = task.max_batch,
    inhibit: bool = false,

    pub fn discard(p: *Plan, slots: *[4]Slot) void {
        for (slots, 0..) |*s, i| if (p.reserved & bit(i) != 0) s.free();
        p.reserved = 0;
        p.cancel = 0;
    }

    pub fn revoke(p: *Plan, s: *Slot, i: usize) void {
        std.debug.assert(s.phase == .reserved);
        s.free();
        p.reserved &= ~bit(i);
    }

    pub fn delta(p: Plan, slots: *[4]Slot, buf: *[4]Store.Registration) Store.Delta {
        var n: usize = 0;
        for (slots, 0..) |*s, i| if (p.reserved & bit(i) != 0) {
            buf[n] = .{
                .slot = @intCast(i),
                .id = s.id,
                .timeout_s = s.spec.timeout_s,
                .command_hash = m.BlobHash.of(s.spec.command),
            };
            n += 1;
        };
        return .{ .cancel = p.cancel, .new = buf[0..n] };
    }

    /// Replace only this call's net changes. An older staged slot removed by a
    /// human while Bash ran cannot be recreated from an old state snapshot.
    pub fn accept(p: *Plan, slots: *[4]Slot, store: *Store, accepted: Store.Handoff.Accepted, shell: m.ShellSnapshot, cwd: Text) !void {
        if (p.inhibit) return;
        p.remaining -= @intCast(accepted.ops.len);
        for (accepted.table.slots, slots, 0..) |entry, *s, i| {
            if (s.phase == .reserved and (entry == null or !std.mem.eql(u8, s.id, entry.?.id))) p.revoke(s, i);
            const item = entry orelse continue;
            if (item.state == .cancel_requested) p.cancel |= bit(i);
            if (item.state != .staged or s.phase != .free) continue;
            for (accepted.ops) |op| if (op.op == .watch and std.mem.eql(u8, op.id, item.id)) {
                try s.prepare(store, op, shell, cwd);
                p.reserved |= bit(i);
                break;
            };
        }
    }
};

pub const Wake = struct { ptr: ?*anyopaque = null, notifyIdle: ?*const fn (*anyopaque) void = null };

pub const Worker = struct {
    queue: *Mail,
    base: *const std.process.Environ.Map,
    private_env: []const Text,
    worker_env: []const m.EnvEntry,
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
    // Only the owner writes these, retaining the original stamp on publication failure.
    completed_ms: i64 = 0,
    completion_seq: u64 = 0,
    stop: exec.Cancellation = .init(false),
    future: ?Io.Future(void) = null,
    result: ?m.BackgroundResult = null,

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
        s.scratch = try store.dir.openDir(s.io, ".", .{});
        s.phase = .reserved;
    }

    pub fn free(s: *Slot) void {
        std.debug.assert(s.phase != .running and s.future == null);
        if (s.phase != .free) {
            s.scratch.close(s.io);
            s.mem.deinit();
            s.* = .{};
        }
    }

    pub fn awaitWorker(s: *Slot) void {
        if (s.future) |*f| f.await(s.io);
        s.future = null;
    }

    pub fn launch(s: *Slot, worker: Worker) void {
        std.debug.assert(s.phase == .reserved);
        s.phase = .running;
        s.start_ms = Io.Clock.awake.now(s.io).toMilliseconds();
        worker.queue.expect(s.io, s.token);
        s.future = s.io.concurrent(run, .{ s, worker }) catch {
            s.result = s.failure(false);
            s.notify(worker);
            return;
        };
    }

    fn notify(s: *Slot, w: Worker) void {
        if (w.queue.complete(s.io, s.token)) {
            if (w.wake.notifyIdle) |f| f(w.wake.ptr.?);
        }
    }

    fn failure(s: *Slot, cancelled: bool) m.BackgroundResult {
        return .{
            .id = s.id,
            .origin_head = s.token.origin_head,
            .branch_ref = s.branch_ref,
            .status = if (cancelled) .cancelled else .spawn_failed,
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
        const file = Store.createBackgroundArchive(s.io, s.scratch, s.id) catch null;
        defer if (file) |f| f.close(s.io);
        var writer: Io.File.Writer = undefined;
        var discard: Io.Writer = .failing;
        if (file) |f| writer = f.writerStreaming(s.io, &.{});
        var bg: exec.Background = .{};
        const tool = exec.run(s.mem.allocator(), s.io, w.base, s.shell, s.spec, .{
            .scratch = s.scratch,
            .private_env = w.private_env,
            .worker_env = w.worker_env,
            .host_env = w.host_env,
            .background = &bg,
            .spill = if (file == null) &discard else &writer.interface,
            .spill_path = s.path,
            .call_id = s.id,
            .cancel = &s.stop,
        }) catch |err| {
            // Missing evidence after spawn is not proof of a terminal status.
            if (!bg.spawned) {
                var receipt = s.failure(err == error.Canceled);
                if (file) |f| {
                    receipt.archive = s.path;
                    f.sync(s.io) catch {
                        receipt.log_incomplete = true;
                    };
                }
                s.result = receipt;
            }
            return;
        };
        var incomplete = tool.log_incomplete or file == null;
        var saved: u64 = 0;
        if (file) |f| {
            f.sync(s.io) catch {
                incomplete = true;
            };
            const size = f.length(s.io) catch blk: {
                incomplete = true;
                break :blk 0;
            };
            saved = @min(size, tool.total_bytes, task.max_saved);
            if (size != tool.total_bytes) incomplete = true;
        }
        const exited = !tool.timed_out and !tool.cancelled and tool.exit_code != null;
        s.result = .{
            .id = s.id,
            .origin_head = s.token.origin_head,
            .branch_ref = s.branch_ref,
            .status = if (exited) .exited else if (tool.timed_out) .timeout else if (tool.cancelled) .cancelled else .signaled,
            .exit_code = if (exited) tool.exit_code else null,
            .duration_ms = tool.duration_ms,
            .observed_bytes = tool.total_bytes,
            .saved_bytes = saved,
            .log_incomplete = incomplete,
            .archive = if (file != null) s.path else null,
        };
    }
};
