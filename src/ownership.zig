//! Check the open descriptor, never a path that can be replaced.
const std = @import("std");

pub fn owned(fd: std.posix.fd_t) bool {
    if (@import("builtin").os.tag == .linux) {
        const l = std.os.linux;
        var st: l.Statx = undefined;
        return l.statx(fd, "", l.AT.EMPTY_PATH, .{ .UID = true }, &st) == 0 and st.mask.UID and st.uid == l.geteuid();
    }
    var st: std.c.Stat = undefined;
    return std.c.fstat(fd, &st) == 0 and st.uid == std.c.geteuid();
}
