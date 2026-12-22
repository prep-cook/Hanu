const std = @import("std");
const posix = std.posix;
const signals = [_]posix.SIG{ .HUP, .INT, .QUIT, .TERM };

/// Darwin's sigprocmask changes every thread's mask. Change only the caller's.
pub fn threadMask(comptime how: comptime_int, set: *const posix.sigset_t) posix.sigset_t {
    var old: posix.sigset_t = undefined;
    if (@import("builtin").os.tag == .macos) {
        if (std.c.pthread_sigmask(how, set, &old) != 0) unreachable;
    } else posix.sigprocmask(how, set, &old);
    return old;
}

// exec resets caught signals, but preserves SIG_IGN. Keep ignoring them in
// Hanu with a no-op handler across spawn. Dispositions are process-wide.
fn ignore(_: posix.SIG) callconv(.c) void {}
var spawning: std.Io.Mutex = .init;

pub fn spawn(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    try spawning.lock(io);
    defer spawning.unlock(io);
    var saved: [signals.len]?posix.Sigaction = @splat(null);
    defer for (signals, &saved) |sig, *prev| {
        if (prev.*) |*act| posix.sigaction(sig, act, null);
    };
    var mask = posix.sigemptyset();
    for (signals, &saved) |sig, *prev| {
        posix.sigaddset(&mask, sig);
        var act: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &act);
        if (act.handler.handler == posix.SIG.IGN) {
            prev.* = act;
            posix.sigaction(sig, &.{ .handler = .{ .handler = ignore }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, null);
        }
    }
    const old = threadMask(posix.SIG.UNBLOCK, &mask);
    defer _ = threadMask(posix.SIG.SETMASK, &old);
    return std.process.spawn(io, options);
}
