//! Check the open descriptor, never a path that can be replaced.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const private_file = Io.File.Permissions.fromMode(0o600);
pub const private_dir = Io.File.Permissions.fromMode(0o700);

pub fn syncDir(dir: Io.Dir) !void {
    while (true) switch (posix.errno(posix.system.fsync(dir.handle))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.DirectorySyncFailed,
    };
}

pub fn euid() u32 {
    return if (builtin.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
}

pub const Stat = struct { uid: u32, gid: u32, mode: u32 };

pub fn stat(fd: std.posix.fd_t) ?Stat {
    if (builtin.os.tag == .linux) {
        const l = std.os.linux;
        var st: l.Statx = undefined;
        if (l.statx(fd, "", l.AT.EMPTY_PATH, .{ .UID = true, .GID = true, .MODE = true }, &st) != 0) return null;
        return if (st.mask.UID and st.mask.GID and st.mask.MODE) .{ .uid = st.uid, .gid = st.gid, .mode = st.mode } else null;
    }
    var st: std.c.Stat = undefined;
    return if (std.c.fstat(fd, &st) == 0) .{ .uid = st.uid, .gid = st.gid, .mode = st.mode } else null;
}

pub fn owned(fd: std.posix.fd_t) bool {
    return (stat(fd) orelse return false).uid == euid();
}

test "owned accepts current user descriptors and rejects foreign or invalid descriptors" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "self", .{});
    defer file.close(t.io);
    try t.expect(owned(tmp.dir.handle));
    try t.expect(owned(file.handle));
    try t.expect(!owned(-1));
    if (euid() == 0) {
        const foreign = try tmp.dir.createDirPathOpen(t.io, "foreign", .{ .open_options = .{ .iterate = true } });
        defer foreign.close(t.io);
        try foreign.setOwner(t.io, 65534, null);
        try t.expect(!owned(foreign.handle));
    } else {
        const root = try std.Io.Dir.openDirAbsolute(t.io, "/", .{});
        defer root.close(t.io);
        try t.expect(!owned(root.handle));
    }
}
