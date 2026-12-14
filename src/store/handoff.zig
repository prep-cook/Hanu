//! One generation, one immutable lock inode. No session discovery or journal access.

const std = @import("std");
const m = @import("hanu_model");
const task = m.task;
const fs = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const path = Io.Dir.path;
const state_name = "state.json";
const staging_name = "staging.json";
const max_staging = 64 * 1024;
const max_state = 8192;
const Handoff = @This();

io: Io,
parent: Io.Dir,
dir: Io.Dir,
lock: Io.File,
name: Text,
absolute: Text,
original: Text,
state_path: Text,
staging_path: Text,

fn owned(fd: std.posix.fd_t) !void {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &stat)) != .SUCCESS or !stat.mask.UID or stat.uid != linux.geteuid()) return error.TaskUnavailable;
    } else {
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(fd, &stat) != 0 or stat.uid != std.c.geteuid()) return error.TaskUnavailable;
    }
}

fn directory(io: Io, dir: Io.Dir, absolute: Text) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    if (!eq(u8, absolute, buf[0..try dir.realPath(io, &buf)]) or (try dir.stat(io)).permissions.toMode() & 0o5777 != 0o700) return error.TaskUnavailable;
    try owned(dir.handle);
}

fn read(a: A, io: Io, file: Io.File, max: usize) !Text {
    try owned(file.handle);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o7777 != 0o600 or stat.size > max) return error.TaskUnavailable;
    const buf = try a.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, buf, 0) != buf.len or try file.length(io) != buf.len) return error.FileChanged;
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

pub fn create(a: A, io: Io, parent: Io.Dir, epoch: m.Epoch, call: u16, remaining: u8, slots: []const task.Slot) !Handoff {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const tx = std.fmt.bytesToHex(random, .lower);
    const s: task.State = .{
        .v = 1,
        .tx = &tx,
        .epoch = @backingInt(epoch),
        .call = call,
        .capacity = 4,
        .remaining_ops = remaining,
        .slots = slots,
    };
    _ = try task.fold(s, task.empty(s));
    const name = try a.print("task-{d}-{d}-{s}", .{ s.epoch, call, tx });
    const bytes = try std.json.Stringify.valueAlloc(a, s, .{});
    if (bytes.len > max_state) return error.TaskLimit;
    try parent.createDir(io, name, .fromMode(0o700));
    errdefer parent.deleteDir(io, name) catch {};
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    errdefer dir.close(io);
    const absolute = try dir.realPathFileAlloc(io, ".", a);
    try directory(io, dir, absolute);
    const lock = try dir.createFile(io, state_name, .{
        .read = true,
        .exclusive = true,
        .permissions = fs.private,
    });
    errdefer lock.close(io);
    errdefer dir.deleteFile(io, state_name) catch {};
    try lock.writeStreamingAll(io, bytes);
    try lock.sync(io);
    errdefer dir.deleteFile(io, staging_name) catch {};
    try write(a, io, dir, task.empty(s));
    return .{
        .io = io,
        .parent = parent,
        .dir = dir,
        .lock = lock,
        .absolute = absolute,
        .name = name,
        .original = bytes,
        .state_path = try path.join(a, &.{ absolute, state_name }),
        .staging_path = try path.join(a, &.{ absolute, staging_name }),
    };
}

pub fn close(h: Handoff) void {
    h.lock.close(h.io);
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
    // Waiters on the old descriptor must recheck the name under that same lock.
    try h.dir.deleteFile(h.io, state_name);
    const s = try task.decode(task.State, a, bytes);
    const ops = try task.decode(task.Staging, a, try staging(a, h.io, h.dir));
    return .{ .table = try task.fold(s, ops), .ops = ops.ops };
}

/// Return true only for a staged watch. Stdout is part of the locked transaction.
pub fn cli(a: A, io: Io, env: *const std.process.Environ.Map, args: []const Text, out: *Io.Writer) !bool {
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
    var s = task.decode(task.State, a, read(a, io, lock, max_state) catch return error.TaskUnavailable) catch return error.TaskUnavailable;
    try checkName(a, s, absolute);
    const before = staging(a, io, dir) catch return error.TaskUnavailable;
    var ops = task.decode(task.Staging, a, before) catch return error.TaskUnavailable;
    const t = task.fold(s, ops) catch return error.TaskUnavailable;
    const op = try task.request(args, a, .{
        .epoch = s.epoch,
        .call = s.call,
        .op = @intCast(1 + ops.ops.len),
    }) orelse {
        var buf: [4]task.Slot = undefined;
        s.slots = t.list(&buf);
        s.remaining_ops -= @intCast(ops.ops.len);
        try out.print("{f}\n", .{std.json.fmt(s, .{})});
        try out.flush();
        return false;
    };
    ops.ops = try std.mem.concat(a, task.Op, &.{ ops.ops, &.{op} });
    _ = try task.fold(s, ops);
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
