//! Tests only: an Io on which the directory of one file refuses to sync once
//! that file is in place, as a file system without directory fsync does.

const std = @import("std");
const config = @import("config");
const t = std.testing;
const Io = std.Io;
const SyncFault = @This();

threaded: Io.Threaded,
ops: Io.VTable,
target: config.files.Destination,

pub fn init(target: config.files.Destination) SyncFault {
    return .{ .threaded = .init(t.allocator, .{}), .ops = undefined, .target = target };
}

pub fn deinit(f: *SyncFault) void {
    f.threaded.deinit();
}

/// Borrows `f`, which must not move.
pub fn io(f: *SyncFault) Io {
    const plain = f.threaded.io();
    f.ops = plain.vtable.*;
    f.ops.dirRename = rename;
    f.ops.dirRenamePreserve = renamePreserve;
    return .{ .userdata = plain.userdata, .vtable = &f.ops };
}

fn rename(ctx: ?*anyopaque, old: Io.Dir, from: []const u8, new: Io.Dir, to: []const u8) Io.Dir.RenameError!void {
    try old.rename(from, new, to, t.io);
    refuse(ctx, new, to);
}

fn renamePreserve(ctx: ?*anyopaque, old: Io.Dir, from: []const u8, new: Io.Dir, to: []const u8) Io.Dir.RenamePreserveError!void {
    try old.renamePreserve(from, new, to, t.io);
    refuse(ctx, new, to);
}

/// Put a pipe in the directory's descriptor: fsync answers EINVAL.
fn refuse(ctx: ?*anyopaque, dir: Io.Dir, name: []const u8) void {
    const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx));
    const f: *SyncFault = @fieldParentPtr("threaded", threaded);
    if (!std.mem.eql(u8, name, @tagName(f.target))) return;
    const pipe = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch unreachable;
    defer for (pipe) |fd| Io.Threaded.closeFd(fd);
    std.debug.assert(std.posix.errno(std.posix.system.dup2(pipe[0], dir.handle)) == .SUCCESS);
}
