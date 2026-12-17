const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const Signals = @This();

mask: posix.sigset_t,
saved_mask: posix.sigset_t,
saved_action: posix.Sigaction,
source: Source,

pub fn init() !Signals {
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const old = try changeMask(posix.SIG.BLOCK, &mask);
    errdefer restoreMask(&old);
    var previous: posix.Sigaction = undefined;
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Source.handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    if (posix.errno(posix.system.sigaction(.INT, &action, &previous)) != .SUCCESS) return error.SignalActionFailed;
    errdefer posix.sigaction(.INT, &previous, null);
    return .{ .mask = mask, .saved_mask = old, .saved_action = previous, .source = try Source.open(&mask) };
}

pub fn deinit(s: *Signals) void {
    s.source.close(&s.mask);
    posix.sigaction(.INT, &s.saved_action, null);
    restoreMask(&s.saved_mask);
}

pub fn changeMask(comptime how: comptime_int, set: *const posix.sigset_t) !posix.sigset_t {
    var old: posix.sigset_t = undefined;
    if (builtin.os.tag == .linux) {
        posix.sigprocmask(how, set, &old);
    } else if (std.c.pthread_sigmask(how, set, &old) != 0) return error.SignalMaskFailed;
    return old;
}

pub fn restoreMask(old: *const posix.sigset_t) void {
    _ = changeMask(posix.SIG.SETMASK, old) catch |err| std.log.err("restoring signal mask: {t}", .{err});
}

// The source is owned by this run. Neither handler borrows a descriptor or a Runtime.
pub const Source = switch (builtin.os.tag) {
    .linux => struct {
        fds: [2]posix.pollfd,

        // Relay process-directed INT delivered on an unblocked worker to the
        // process leader waiting on signalfd. execve resets this handler.
        fn handler(_: posix.SIG) callconv(.c) void {
            const pid = linux.getpid();
            if (linux.gettid() != pid) _ = linux.tgkill(pid, pid, .INT);
        }

        pub fn open(mask: *const posix.sigset_t) !@This() {
            const fd = try posix.signalfd(-1, mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
            return .{ .fds = .{ .{ .fd = fd, .events = posix.POLL.IN }, undefined } };
        }

        pub fn watch(s: *@This(), done: posix.fd_t, _: *const posix.sigset_t) !void {
            s.fds[1] = .{ .fd = done, .events = posix.POLL.IN };
        }

        pub fn interrupted(s: *@This()) !bool {
            var info: linux.signalfd_siginfo = undefined;
            while (try posix.poll(&s.fds, -1) != 0 and s.fds[0].revents != 0) {
                const done = s.fds[1].revents != 0;
                // Completion wins, but a pending INT must not escape into the restored action.
                while (posix.read(s.fds[0].fd, std.mem.asBytes(&info))) |n| {
                    if (n != @sizeOf(linux.signalfd_siginfo)) return error.InterruptWaitFailed;
                    if (!done) return true;
                } else |err| if (err != error.WouldBlock) return err;
                if (done) return false;
            }
            return false;
        }

        pub fn close(s: @This(), _: *const posix.sigset_t) void {
            _ = linux.close(s.fds[0].fd);
        }
    },
    .macos => struct {
        const c = std.c;

        fd: posix.fd_t,

        // Catch, don't ignore: execve must restore SIG_DFL in Bash.
        fn handler(_: posix.SIG) callconv(.c) void {}

        pub fn open(_: *const posix.sigset_t) !@This() {
            const fd = c.kqueue();
            if (fd < 0) return error.NoWakeDescriptor;
            errdefer Io.Threaded.closeFd(fd);
            while (true) switch (posix.errno(c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.NoWakeDescriptor,
            };
            // Subscribe before session recovery and the first flush, not just before the worker.
            const source: @This() = .{ .fd = fd };
            try source.add(@backingInt(posix.SIG.INT), c.EVFILT.SIGNAL, c.EV.ADD | c.EV.CLEAR);
            return source;
        }

        fn add(s: @This(), ident: usize, filter: i16, flags: u16) !void {
            _ = try s.kevent(&.{.{ .ident = ident, .filter = filter, .flags = flags, .fflags = 0, .data = 0, .udata = 0 }}, &.{});
        }

        fn kevent(s: @This(), changes: []const posix.Kevent, events: []posix.Kevent) !usize {
            while (true) {
                const n = c.kevent(s.fd, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), null);
                switch (posix.errno(n)) {
                    .SUCCESS => return @intCast(n),
                    .INTR => continue,
                    else => return error.InterruptWaitFailed,
                }
            }
        }

        pub fn watch(s: @This(), done: posix.fd_t, mask: *const posix.sigset_t) !void {
            try s.add(@intCast(done), c.EVFILT.READ, c.EV.ADD);
            _ = try changeMask(posix.SIG.UNBLOCK, mask);
        }

        pub fn interrupted(s: @This()) !bool {
            var events: [2]posix.Kevent = undefined;
            while (true) {
                // A pipe EOF wins even if INT was first in the batch.
                const n = try s.kevent(&.{}, &events);
                var failed = false;
                var signal = false;
                for (events[0..n]) |event| {
                    if (event.flags & c.EV.ERROR != 0) {
                        failed = true;
                    } else switch (event.filter) {
                        c.EVFILT.READ => return false,
                        c.EVFILT.SIGNAL => signal = true,
                        else => unreachable,
                    }
                }
                if (failed) return error.InterruptWaitFailed;
                if (signal) return true;
            }
        }

        pub fn close(s: @This(), mask: *const posix.sigset_t) void {
            // Block across teardown and restoration of the saved disposition.
            _ = changeMask(posix.SIG.BLOCK, mask) catch |err| std.log.err("blocking SIGINT: {t}", .{err});
            Io.Threaded.closeFd(s.fd); // removes all filters, even after a partial add
        }
    },
    else => @compileError("unsupported headless signal source"),
};
