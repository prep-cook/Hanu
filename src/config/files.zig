//! Config/cache are not session files. Walk by descriptor; never open a FIFO or follow a leaf link.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;

pub const private = Io.File.Permissions.fromMode(0o600);

/// The caller supplies the trusted root (including OS aliases). Only descendants
/// owned by Hanu are walked one component at a time with NOFOLLOW.
pub const Path = struct { root: []const u8 = ".", relative: []const u8 };

pub fn directory(io: Io, base: Io.Dir, path: Path, create: bool, reason: ?*?[]const u8) !Io.Dir {
    var dir = try base.openDir(io, path.root, .{ .iterate = true });
    errdefer dir.close(io);
    var it = std.mem.tokenizeScalar(u8, path.relative, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
        if (std.mem.eql(u8, part, ".")) continue;
        if (create) dir.createDir(io, part, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        const next = try dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false });
        dir.close(io);
        dir = next;
        if (it.peek() != null) try checkDir(io, dir, .user, reason);
    }
    return dir;
}

pub fn owned(fd: posix.fd_t) bool {
    if (@import("builtin").os.tag == .linux) {
        const l = std.os.linux;
        var st: l.Statx = undefined;
        return l.statx(fd, "", l.AT.EMPTY_PATH, .{ .UID = true }, &st) == 0 and st.mask.UID and st.uid == l.geteuid();
    }
    var st: std.c.Stat = undefined;
    return std.c.fstat(fd, &st) == 0 and st.uid == std.c.geteuid();
}

pub const Access = enum { project, user, cache };

fn reject(reason: ?*?[]const u8, text: []const u8, err: anytype) @TypeOf(err) {
    if (reason) |out| out.* = text;
    return err;
}

pub fn checkDir(io: Io, dir: Io.Dir, access: Access, reason: ?*?[]const u8) !void {
    const mode = (try dir.stat(io)).permissions.toMode();
    if (access != .project and !owned(dir.handle)) return reject(reason, "directory is not owned by the current user", error.UnsafeDirectory);
    if (mode & 0o022 != 0) return reject(reason, "directory is writable by other users", error.UnsafeDirectory);
    if (access == .cache and mode & 0o777 != 0o700) return error.UnsafeDirectory;
}

pub fn regular(io: Io, dir: Io.Dir, path: []const u8, access: Access, mode_flag: posix.ACCMODE, reason: ?*?[]const u8) !Io.File {
    const fd = try posix.openat(dir.handle, path, .{
        .ACCMODE = mode_flag,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    const st = try file.stat(io);
    const mode = st.permissions.toMode();
    if (st.kind != .file) return reject(reason, "not a regular file", error.UnsafeFile);
    if (mode & 0o022 != 0) return reject(reason, "file is writable by other users", error.UnsafeFile);
    if (access != .project and !owned(fd)) return reject(reason, "file is not owned by the current user", error.UnsafeFile);
    if (access != .project and st.nlink != 1) return reject(reason, "file has multiple hard links", error.UnsafeFile);
    if (access == .cache and mode & 0o777 != 0o600) return error.UnsafeFile;
    return file;
}

pub fn read(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, access: Access, limit: usize, reason: ?*?[]const u8) ![]const u8 {
    const file = try regular(io, dir, path, access, .RDONLY, reason);
    defer file.close(io);
    const st = try file.stat(io);
    if (st.size > limit) return error.FileTooLarge;
    const bytes = try a.alloc(u8, @intCast(st.size));
    const n = try file.readPositionalAll(io, bytes, 0);
    const end = try file.stat(io);
    if (n != bytes.len or end.size != st.size or !std.meta.eql(st.ctime, end.ctime)) return error.FileChanged;
    return bytes;
}
