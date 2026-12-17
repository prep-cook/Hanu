const std = @import("std");
const p = std.posix;
const task = @import("hanu_model").task;

// The startup mutex covers the check through acquisition. The session
// directory, any previous workers, viewer and wake handles are already open.
// Archive creation holds two directories and one file. The directories close
// before spawn, which uses /dev/null and two output pipes. Linux additionally
// needs an exec error pipe. dup2/dup3 targets existing descriptors 0..2.
const peak = @max(2 + 1, 1 + 1 + 4 + (if (@import("builtin").os.tag == .linux) 2 else 0));

pub fn denied() ?task.Headroom {
    var reason: task.Headroom = .{ .need = peak };
    const limit = p.getrlimit(.NOFILE) catch return reason;
    reason.limit = limit.cur;
    var fd: p.fd_t = @intCast(@min(limit.cur, std.math.maxInt(p.fd_t)));
    // Stop early on success. Exhausting the range gives exact usage on
    // refusal without opening a probe descriptor or assuming a dense table.
    var free: u32 = 0;
    while (fd > 0) {
        fd -= 1;
        switch (p.errno(p.system.fcntl(fd, p.F.GETFD, @as(usize, 0)))) {
            .SUCCESS => {},
            .BADF => free += 1,
            else => return reason,
        }
        if (free == peak + task.Headroom.reserve) return null;
    }
    reason.use = limit.cur - free;
    return reason;
}
