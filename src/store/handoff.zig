//! One generation, one immutable lock inode. No session discovery or journal access.

const std = @import("std");
const m = @import("hanu_model");
const task = m.task;
const owner = @import("hanu_ownership");
const fs = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const path = Io.Dir.path;
const state_name = "state.json";
const staging_name = "staging.json";
const max_staging = 64 * 1024;
const max_state = 256 + task.max_pending * 320;
const Handoff = @This();

io: Io,
parent: Io.Dir,
dir: Io.Dir,
lock: Io.File,
index: Io.File,
index_ctime: i96,
name: Text,
absolute: Text,
original: Text,
state_path: Text,
staging_path: Text,

fn directory(io: Io, dir: Io.Dir, absolute: Text) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (!eq(u8, absolute, buf[0..try dir.realPath(io, &buf)]) or (try dir.stat(io)).permissions.toMode() & 0o5777 != owner.private_dir.toMode()) return error.TaskUnavailable;
    if (!owner.owned(dir.handle)) return error.TaskUnavailable;
}

fn read(a: A, io: Io, file: Io.File, max: usize) !Text {
    if (!owner.owned(file.handle)) return error.TaskUnavailable;
    const buf = fs.readPrivate(a, io, file, 0, max) catch |err| return if (err == error.UnsafeFile) error.TaskUnavailable else err;
    if (try file.length(io) != buf.len) return error.FileChanged;
    return buf;
}

fn acquire(io: Io, dir: Io.Dir, absolute: Text, lock: Io.File) !void {
    const start = Io.Clock.awake.now(io);
    while (!try lock.tryLock(io, .exclusive)) {
        if (start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() >= 1000) return error.TaskBusy;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    errdefer lock.unlock(io);
    try directory(io, dir, absolute);
    const current = try fs.regular(io, dir, state_name);
    defer current.close(io);
    if ((try current.stat(io)).inode != (try lock.stat(io)).inode) return error.TaskUnavailable;
}

fn staging(a: A, io: Io, dir: Io.Dir) !Text {
    const f = try fs.regular(io, dir, staging_name);
    defer f.close(io);
    return read(a, io, f, max_staging);
}

fn checkName(a: A, s: task.State, absolute: Text) !void {
    if (!eq(u8, path.basename(absolute), try a.print("task-{d}-{d}-{s}", .{ s.epoch, s.call, s.tx })) or !eq(u8, path.basename(path.dirname(absolute) orelse return error.TaskUnavailable), "working")) return error.TaskUnavailable;
}

fn write(a: A, io: Io, dir: Io.Dir, ops: task.Staging) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, ops, .{ .emit_null_optional_fields = false });
    if (bytes.len > max_staging) return error.TaskLimit;
    try fs.atomic(io, dir, staging_name, bytes);
}

const index_name = "notices.idx";
const page_size = 100;
const Options = struct {
    policy: task.Policy = .{},
    results: []const m.BackgroundResult = &.{},
    starts: []const task.Start = &.{},
};

// A state digest binds the index to the invocation. Fixed strides allow a
// positional read of just the requested range, including on the last page.
const Index = struct {
    results: u32,
    starts: u32,

    const header_size = 40;
    const result_size = 1024;
    const start_size = 384;
    const min_ref = "{\"kind\":\"background_result\",\"id\":\"bg-1-1-1\"}".len;
    const max_results = m.context.max_bytes / min_ref;

    fn offset(idx: Index, n: u32) u32 {
        return header_size + @min(n, idx.results) * result_size + (n -| idx.results) * start_size;
    }

    fn publish(io: Io, dir: Io.Dir, state: Text, opts: Options) !Io.File {
        if (opts.results.len > max_results or opts.starts.len > task.capacity) return error.TaskLimit;
        const f = try dir.createFile(io, index_name, .{ .exclusive = true, .permissions = owner.private_file });
        defer f.close(io);
        errdefer dir.deleteFile(io, index_name) catch {};
        var buffer: [8192]u8 = undefined;
        var writer = f.writerStreaming(io, &buffer);
        const w = &writer.interface;
        try w.writeAll(&m.BlobHash.of(state).digest);
        try w.writeInt(u32, @intCast(opts.results.len), .little);
        try w.writeInt(u32, @intCast(opts.starts.len), .little);
        for (opts.results) |result| {
            try result.validate();
            var row: [result_size]u8 = @splat(' ');
            _ = try std.fmt.bufPrint(&row, "{f}", .{std.json.fmt(result, .{})});
            try w.writeAll(&row);
        }
        for (opts.starts) |start| {
            _ = try task.Id.parse(start.id);
            var row: [start_size]u8 = @splat(' ');
            _ = try std.fmt.bufPrint(&row, "{f}", .{std.json.fmt(start, .{})});
            try w.writeAll(&row);
        }
        try w.flush();
        try f.setPermissions(io, .fromMode(0o400));
        try f.sync(io);
        return fs.regular(io, dir, index_name);
    }

    fn open(io: Io, f: Io.File, state: Text) !Index {
        if (!owner.owned(f.handle)) return error.TaskUnavailable;
        const stat = try f.stat(io);
        if (stat.nlink != 1 or stat.permissions.toMode() & 0o7777 != 0o400) return error.TaskUnavailable;
        var header: [header_size]u8 = undefined;
        if (try f.readPositionalAll(io, &header, 0) != header.len or !eq(u8, header[0..32], &m.BlobHash.of(state).digest)) return error.TaskUnavailable;
        const idx: Index = .{ .results = std.mem.readInt(u32, header[32..36], .little), .starts = std.mem.readInt(u32, header[36..40], .little) };
        if (idx.results > max_results or idx.starts > task.capacity or stat.size != idx.offset(idx.results + idx.starts)) return error.TaskUnavailable;
        return idx;
    }

    const Notice = union(enum) {
        result: m.BackgroundResult,
        start: task.Start,

        pub fn jsonStringify(notice: Notice, j: *std.json.Stringify) !void {
            switch (notice) {
                .result => |result| try j.write(result),
                .start => |v| try j.write(.{ .kind = "start", .id = v.id, .cause = v.cause, .headroom = v.headroom, .facts = v.facts }),
            }
        }
    };

    fn page(idx: Index, a: A, io: Io, f: Io.File, from: u32, to: u32) ![]const Notice {
        const notices = try a.alloc(Notice, to - from);
        if (from == to) return notices;
        const begin = idx.offset(from);
        const bytes = try a.alloc(u8, idx.offset(to) - begin);
        if (try f.readPositionalAll(io, bytes, begin) != bytes.len) return error.TaskUnavailable;
        for (notices, from..) |*notice, i| {
            const n: u32 = @intCast(i);
            const row = bytes[idx.offset(n) - begin .. idx.offset(n + 1) - begin];
            if (n < idx.results) {
                const result = try std.json.parseFromSliceLeaky(m.BackgroundResult, a, row, .{});
                try result.validate();
                notice.* = .{ .result = result };
            } else {
                const start = try std.json.parseFromSliceLeaky(task.Start, a, row, .{});
                _ = try task.Id.parse(start.id);
                notice.* = .{ .start = start };
            }
        }
        return notices;
    }
};

pub fn create(a: A, io: Io, parent: Io.Dir, epoch: m.Epoch, call: u16, remaining: u8, slots: []const task.Slot, opts: Options) !Handoff {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const tx = std.fmt.bytesToHex(random, .lower);
    const s: task.State = .{
        .v = 1,
        .tx = &tx,
        .epoch = @backingInt(epoch),
        .call = call,
        .capacity = opts.policy.limit(),
        .configured = opts.policy.max_tasks != 0,
        .remaining_ops = remaining,
        .slots = slots,
    };
    {
        var table = try task.fold(a, s, task.empty(s));
        table.deinit(a);
    }
    const name = try a.print("task-{d}-{d}-{s}", .{ s.epoch, call, tx });
    const bytes = try std.json.Stringify.valueAlloc(a, s, .{ .emit_null_optional_fields = false });
    if (bytes.len > max_state) return error.TaskLimit;
    try parent.createDir(io, name, owner.private_dir);
    errdefer parent.deleteDir(io, name) catch {};
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    const absolute = try dir.realPathFileAlloc(io, ".", a);
    try directory(io, dir, absolute);
    const lock = try dir.createFile(io, state_name, .{
        .read = true,
        .exclusive = true,
        .permissions = owner.private_file,
    });
    errdefer lock.close(io);
    errdefer dir.deleteFile(io, state_name) catch {};
    try lock.writeStreamingAll(io, bytes);
    try lock.sync(io);
    const index = try Index.publish(io, dir, bytes, opts);
    errdefer dir.deleteFile(io, index_name) catch {};
    errdefer index.close(io);
    errdefer dir.deleteFile(io, staging_name) catch {};
    try write(a, io, dir, task.empty(s));
    return .{
        .io = io,
        .parent = parent,
        .dir = dir,
        .lock = lock,
        .index = index,
        .index_ctime = (try index.stat(io)).ctime.toNanoseconds(),
        .absolute = absolute,
        .name = name,
        .original = bytes,
        .state_path = try path.join(a, &.{ absolute, state_name }),
        .staging_path = try path.join(a, &.{ absolute, staging_name }),
    };
}

pub fn close(h: Handoff) void {
    h.lock.close(h.io);
    h.index.close(h.io);
    h.dir.deleteFile(h.io, index_name) catch {};
    h.dir.deleteFile(h.io, state_name) catch {};
    h.dir.deleteFile(h.io, staging_name) catch {};
    h.dir.close(h.io);
    h.parent.deleteDir(h.io, h.name) catch {};
}

pub const Accepted = struct { table: task.Table, ops: []const task.Op };

pub fn seal(h: Handoff, a: A) !Accepted {
    try acquire(h.io, h.dir, h.absolute, h.lock);
    defer h.lock.unlock(h.io);
    const bytes = try read(a, h.io, h.lock, max_state);
    if (!eq(u8, bytes, h.original)) return error.InvalidTask;
    const current = try fs.regular(h.io, h.dir, index_name);
    defer current.close(h.io);
    const stat = try current.stat(h.io);
    if (stat.inode != (try h.index.stat(h.io)).inode or stat.ctime.toNanoseconds() != h.index_ctime) return error.InvalidTask;
    // Waiters on the old descriptor must recheck the name under that same lock.
    try h.dir.deleteFile(h.io, state_name);
    // The byte comparison above already authenticated the host encoding.
    const s = try std.json.parseFromSliceLeaky(task.State, a, bytes, .{});
    const ops = try task.decode(task.Staging, a, try staging(a, h.io, h.dir));
    return .{ .table = try task.fold(a, s, ops), .ops = ops.ops };
}

/// Return true only for a staged watch. Stdout is part of the locked transaction.
pub fn cli(a: A, io: Io, env: *const std.process.Environ.Map, args: []const Text, out: *Io.Writer, cap: ?*u32) !bool {
    const state_path = env.get("HANU_TASK_STATE") orelse return error.TaskUnavailable;
    const staging_path = env.get("HANU_TASK_STAGING") orelse return error.TaskUnavailable;
    const absolute = std.mem.cutSuffix(u8, state_path, "/" ++ state_name) orelse return error.TaskUnavailable;
    if (!path.isAbsolute(absolute) or !eq(u8, absolute, std.mem.cutSuffix(u8, staging_path, "/" ++ staging_name) orelse return error.TaskUnavailable)) return error.TaskUnavailable;
    const dir = Io.Dir.openDirAbsolute(io, absolute, .{ .follow_symlinks = false, .iterate = true }) catch return error.TaskUnavailable;
    defer dir.close(io);
    const lock = fs.regular(io, dir, state_name) catch return error.TaskUnavailable;
    defer lock.close(io);
    acquire(io, dir, absolute, lock) catch |e| return if (e == error.TaskBusy) e else error.TaskUnavailable;
    defer lock.unlock(io);
    const bytes = read(a, io, lock, max_state) catch return error.TaskUnavailable;
    // State is always host-encoded. Comparing canonical bytes rejects coerced
    // tokens without materializing a second JSON tree for the whole occupied slot range.
    const s = std.json.parseFromSliceLeaky(task.State, a, bytes, .{}) catch return error.TaskUnavailable;
    if (!eq(u8, bytes, try std.json.Stringify.valueAlloc(a, s, .{ .emit_null_optional_fields = false }))) return error.TaskUnavailable;
    try checkName(a, s, absolute);
    const before = staging(a, io, dir) catch return error.TaskUnavailable;
    var ops = task.decode(task.Staging, a, before) catch return error.TaskUnavailable;
    var t = task.fold(a, s, ops) catch return error.TaskUnavailable;
    defer t.deinit(a);
    const op = try task.request(args, a, .{
        .epoch = s.epoch,
        .call = s.call,
        .op = @intCast(1 + ops.ops.len),
    }) orelse {
        const index = fs.regular(io, dir, index_name) catch return error.TaskUnavailable;
        defer index.close(io);
        const idx = Index.open(io, index, bytes) catch return error.TaskUnavailable;
        const occupied = t.slots.count();
        const total = occupied + idx.results + idx.starts;
        const from = try task.cursor(args);
        if (from > total) return error.InvalidTask;
        const to = @min(total, from + page_size);
        const Row = struct { slot: u32, id: Text, state: @FieldType(task.Slot, "state"), progress: ?task.Progress, archive: ?Text };
        const slots = try a.alloc(Row, @min(to, occupied) -| from);
        var skip = from;
        var filled: usize = 0;
        var i: u32 = 0;
        while (filled < slots.len) : (i += 1) {
            if (i >= task.max_pending) return error.InvalidTask;
            const slot = t.get(i) orelse continue;
            if (skip != 0) {
                skip -= 1;
                continue;
            }
            var buf: [128]u8 = undefined;
            const available = if (slot.progress) |p| p.hasArchive() else false;
            slots[filled] = .{
                .slot = slot.slot,
                .id = slot.id,
                .state = slot.state,
                .progress = slot.progress,
                .archive = if (available) try a.dupe(u8, try task.archivePath(&buf, slot.id)) else null,
            };
            filled += 1;
        }
        const notices = idx.page(a, io, index, from -| occupied, to -| occupied) catch return error.TaskUnavailable;
        try out.print("{f}\n", .{std.json.fmt(.{
            .v = s.v,
            .tx = s.tx,
            .epoch = s.epoch,
            .call = s.call,
            .capacity = s.capacity,
            .remaining_ops = s.remaining_ops - ops.ops.len,
            .slots = slots,
            .running = t.running,
            .occupied = occupied,
            .notices = notices,
            .next_cursor = if (to < total) to else @as(?u32, null),
        }, .{})});
        try out.flush();
        return false;
    };
    if (op.op == .watch and t.slots.count() >= s.capacity) {
        if (cap) |value| value.* = if (s.configured) s.capacity else 0;
        return error.MaxTasks;
    }
    ops.ops = try std.mem.concat(a, task.Op, &.{ ops.ops, &.{op} });
    var after = try task.fold(a, s, ops);
    defer after.deinit(a);
    // fs.atomic can still fail at directory sync after rename. Invalidate the
    // handoff if the exact preimage cannot be restored under this same lock.
    var replaced = false;
    errdefer if (replaced) {
        fs.atomic(io, dir, staging_name, before) catch {
            dir.deleteFile(io, state_name) catch lock.setPermissions(io, .fromMode(0o400)) catch {};
        };
    };
    write(a, io, dir, ops) catch |err| {
        replaced = err == error.DirectorySyncFailed;
        return err;
    };
    replaced = true;
    switch (op.op) {
        .watch => try out.print("{s}\n", .{op.id}),
        .cancel => try out.print("{f}\n", .{std.json.fmt(.{ .id = op.id, .status = "staged" }, .{})}),
    }
    try out.flush();
    return op.op == .watch;
}

test "S1 state bound and staged bytes" {
    try std.testing.expectEqual(@as(usize, 32736256), max_state);
    try std.testing.expectEqual(@as(usize, 65536), max_staging);
}

test "S1 ls pages occupied slots and notice facts without spending operations" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "working", .fromMode(0o700));
    const working = try tmp.dir.openDir(t.io, "working", .{});
    defer working.close(t.io);
    const slots = try a.alloc(task.Slot, 101);
    for (slots, 0..) |*slot, i| slot.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1-1", .{i + 1}), .state = .running };
    slots[0].state = .ready;
    slots[1].state = .cancel_requested;
    const h = try create(a, t.io, working, @fromBackingInt(200), 1, 64, slots, .{
        .starts = &.{.{ .id = slots[1].id }},
        .results = &.{.{ .id = "bg-150-1-1", .origin_head = @fromBackingInt(1), .branch_ref = &@as([64]u8, @splat('a')), .status = .exited, .exit_code = 0, .duration_ms = 2, .observed_bytes = 0, .saved_bytes = 0, .archive = null, .log_incomplete = false }},
    });
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    try t.expect(!try cli(a, t.io, &env, &.{"ls"}, &out.writer, null));
    const page = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{})).object;
    try t.expectEqual(100, page.get("slots").?.array.items.len);
    try t.expectEqual(100, page.get("running").?.integer);
    try t.expectEqual(101, page.get("occupied").?.integer);
    try t.expectEqual(100, page.get("next_cursor").?.integer);
    var last: Io.Writer.Allocating = .init(a);
    try t.expect(!try cli(a, t.io, &env, &.{ "ls", "--cursor", "100" }, &last.writer, null));
    const tail = (try std.json.parseFromSliceLeaky(std.json.Value, a, last.written(), .{})).object;
    try t.expectEqual(1, tail.get("slots").?.array.items.len);
    const notices = tail.get("notices").?.array.items;
    try t.expectEqual(2, notices.len);
    try t.expectEqualStrings("bg-150-1-1", notices[0].object.get("id").?.string);
    try t.expectEqualStrings("exited", notices[0].object.get("status").?.string);
    try t.expectEqualStrings(slots[1].id, notices[1].object.get("id").?.string);
    try t.expectEqualStrings("start", notices[1].object.get("kind").?.string);
    try t.expectEqual(64, tail.get("remaining_ops").?.integer);
    try t.expect(tail.get("next_cursor").? == .null);
    try t.expectError(error.InvalidTask, cli(a, t.io, &env, &.{ "ls", "--cursor", "104" }, &last.writer, null));
    var broken = Io.Writer.fixed(&.{});
    try t.expectError(error.WriteFailed, cli(a, t.io, &env, &.{ "watch", "--timeout-s", "1", "--", "true" }, &broken, null));
    try t.expectEqual(0, (try h.seal(a)).ops.len);
}

test "S1 read-only notice index cannot be replaced under the host" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const h = try create(a, t.io, tmp.dir, .initial, 1, 64, &.{}, .{});
    defer h.close();
    // Even an identical task list gets a fresh transaction. A stale writer may
    // still hold the old inode after close, so never update it in place.
    const next = try create(a, t.io, tmp.dir, .initial, 2, 64, &.{}, .{});
    defer next.close();
    try t.expectError(error.TaskUnavailable, Index.open(t.io, h.index, next.original));
    const file = try fs.regular(t.io, h.dir, "notices.idx");
    defer file.close(t.io);
    try t.expectEqual(0o400, (try file.stat(t.io)).permissions.toMode() & 0o7777);
    try fs.atomic(t.io, h.dir, "notices.idx", "wrong");
    if (h.seal(a)) |_| return error.AcceptedReplacement else |_| {}
}

test "S1 maximal state round trips and rejects one extra slot" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const slots = try a.alloc(task.Slot, task.capacity + 1);
    const epoch = std.math.maxInt(u64);
    for (slots, 0..) |*slot, i| slot.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1024-16", .{epoch - i - 1}), .progress = .{ .saved_bytes = epoch - 1, .observed_bytes = epoch, .cut = .archive_total, .cut_offset = epoch - 1, .archive_error = .identity, .log_incomplete = true }, .state = .cancel_requested };
    const h = try create(a, t.io, tmp.dir, @fromBackingInt(epoch), 1024, 64, slots[0..task.capacity], .{});
    defer h.close();
    try t.expect(h.original.len <= max_state);
    try t.expectEqualStrings(slots[65535].id, (try h.seal(a)).table.get(65535).?.id);
    try t.expectError(error.InvalidTask, create(a, t.io, tmp.dir, @fromBackingInt(epoch), 1024, 64, slots, .{}));
}

test "S1 staging accepts exactly 64 KiB and preserves it on overflow" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cmd = try a.alloc(u8, 4096);
    @memset(cmd, 'x');
    const ops = try a.alloc(task.Op, 16);
    for (ops, 1..) |*op, i| op.* = .{ .op = .watch, .id = try a.print("bg-1-1-{d}", .{i}), .command = cmd, .timeout_s = 1 };
    const st: task.Staging = .{ .v = 1, .tx = "0123456789abcdef0123456789abcdef", .epoch = 1, .call = 1, .ops = ops };
    const size = (try std.json.Stringify.valueAlloc(a, st, .{ .emit_null_optional_fields = false })).len;
    const n = cmd.len - (size - max_staging);
    ops[0].command = cmd[0..n];
    try write(a, t.io, tmp.dir, st);
    const before = try staging(a, t.io, tmp.dir);
    try t.expectEqual(max_staging, before.len);
    ops[0].command = cmd[0 .. n + 1];
    try t.expectError(error.TaskLimit, write(a, t.io, tmp.dir, st));
    try t.expectEqualStrings(before, try staging(a, t.io, tmp.dir));
}

test "configured max_tasks refuses another staged watch and names the cap" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "working", .fromMode(0o700));
    const working = try tmp.dir.openDir(t.io, "working", .{});
    defer working.close(t.io);
    const h = try create(a, t.io, working, @fromBackingInt(2), 1, 64, &.{}, .{ .policy = .{ .max_tasks = 1 } });
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    const args = &.{ "watch", "--timeout-s", "1", "--", "true" };
    var cap: u32 = 0;
    try t.expect(try cli(a, t.io, &env, args, &out.writer, &cap));
    try t.expectError(error.MaxTasks, cli(a, t.io, &env, args, &out.writer, &cap));
    try t.expectEqual(1, cap);
    try t.expectEqual(1, (try h.seal(a)).ops.len);
}

test "handover overflow slots page after ordinary capacity, never admit a watch there" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const slots = try a.alloc(task.Slot, 65537);
    for (slots, 0..) |*s, i| s.* = .{ .slot = @intCast(i), .state = .running, .id = if (i == 65536) "bg-70000-1-17" else try a.print("bg-{d}-1-1", .{i + 1}) };
    const working = try tmp.dir.createDirPathOpen(t.io, "working", fs.create_dirs);
    defer working.close(t.io);
    const h = try create(a, t.io, working, @fromBackingInt(70000), 2, 64, slots, .{});
    defer h.close();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_TASK_STATE", h.state_path);
    try env.put("HANU_TASK_STAGING", h.staging_path);
    var out: Io.Writer.Allocating = .init(a);
    try t.expect(!try cli(a, t.io, &env, &.{ "ls", "--cursor", "65536" }, &out.writer, null));
    try t.expect(std.mem.find(u8, out.written(), "bg-70000-1-17") != null);
    try t.expectError(error.MaxTasks, cli(a, t.io, &env, &.{ "watch", "--timeout-s", "1", "--", "true" }, &out.writer, null));
}
