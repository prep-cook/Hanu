//! Publication primitives for the session store. Rename alone is not durable.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const m = @import("hanu_model");

pub const private = Io.File.Permissions.fromMode(0o600);

pub fn syncDir(dir: Io.Dir) !void {
    while (true) switch (posix.errno(posix.system.fsync(dir.handle))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.DirectorySyncFailed,
    };
}

pub fn atomic(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = private });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
    try syncDir(dir);
}

pub const Read = struct { bytes: []const u8, oversize: bool };

// Nonblocking/no-follow open before fstat: a replaced FIFO must never hang the store.
pub fn regular(io: Io, dir: Io.Dir, path: []const u8) !Io.File {
    const fd = posix.openat(dir.handle, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.SymLinkLoop => return error.NotRegular,
        error.FileNotFound, error.NameTooLong => return err,
        else => return error.OpenFailed,
    };
    const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.NotRegular;
    return f;
}

pub fn bounded(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, max: usize) !Read {
    const f = try regular(io, dir, path);
    defer f.close(io);
    const stat = try f.stat(io);
    const buf = try a.alloc(u8, @intCast(@min(max, stat.size)));
    errdefer a.free(buf);
    const n = try f.readPositionalAll(io, buf, 0);
    if (n != buf.len or (try f.length(io)) != stat.size) return error.FileChanged;
    return .{ .bytes = buf, .oversize = stat.size > max };
}

pub fn readBlob(a: std.mem.Allocator, io: Io, dir: Io.Dir, h: m.BlobHash, max: usize) ![]const u8 {
    const r = try bounded(a, io, dir, &h.hex(), max);
    errdefer a.free(r.bytes);
    if (r.oversize or !m.BlobHash.of(r.bytes).eql(h)) return error.BlobMismatch;
    return r.bytes;
}
