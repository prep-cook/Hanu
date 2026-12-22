const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const Signals = @This();

const watched = [_]posix.SIG{ .INT, .TERM, .QUIT, .HUP };
const Actions = [watched.len]?posix.Sigaction;

mask: posix.sigset_t,
saved_mask: posix.sigset_t,
saved_actions: Actions,
source: Source,

pub fn init() !Signals {
    var mask = posix.sigemptyset();
    var hup: posix.Sigaction = undefined;
    posix.sigaction(.HUP, null, &hup);
    for (watched) |sig| {
        if (sig == .HUP and hup.handler.handler == posix.SIG.IGN) continue;
        posix.sigaddset(&mask, sig);
    }
    const old = try changeMask(posix.SIG.BLOCK, &mask);
    errdefer restoreMask(&old);
    var previous: Actions = @splat(null);
    errdefer restoreActions(&previous);
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Source.handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    for (watched, 0..) |sig, i| {
        if (!posix.sigismember(&mask, sig)) continue;
        var saved: posix.Sigaction = undefined;
        if (posix.errno(posix.system.sigaction(sig, &action, &saved)) != .SUCCESS) return error.SignalActionFailed;
        previous[i] = saved;
    }
    return .{ .mask = mask, .saved_mask = old, .saved_actions = previous, .source = try Source.open(&mask) };
}

fn restoreActions(actions: *const Actions) void {
    for (watched, actions) |sig, saved| {
        if (saved) |*action| posix.sigaction(sig, action, null);
    }
}

pub fn deinit(s: *Signals) void {
    s.source.close(&s.mask);
    restoreMask(&s.saved_mask);
    restoreActions(&s.saved_actions);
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

pub fn code(sig: posix.SIG) u8 {
    return 128 + @as(u8, @intCast(@backingInt(sig)));
}

// The stream lock serializes writers. The signal loop must never take it.
pub const Progress = struct {
    writing_since: std.atomic.Value(i64) = .init(0),
    flushed: std.atomic.Value(i64) = .init(0),
};

// A single blocking write of a large answer can hide progress for seconds.
// Flush bounded chunks without changing the caller's descriptor flags.
pub const Output = struct {
    io: Io,
    sink: *Io.Writer,
    progress: *Progress,
    writer: Io.Writer,

    pub fn init(io: Io, sink: *Io.Writer, progress: *Progress, buffer: []u8) Output {
        return .{ .io = io, .sink = sink, .progress = progress, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const o: *Output = @fieldParentPtr("writer", w);
        const bytes = if (w.end != 0) w.buffered() else blk: {
            for (data, 0..) |part, i| {
                if (i == data.len - 1 and splat == 0) break;
                if (part.len != 0) break :blk part[0..@min(part.len, 4096)];
            }
            return 0;
        };
        o.progress.writing_since.store(Io.Clock.awake.now(o.io).toMilliseconds(), .release);
        defer o.progress.writing_since.store(0, .release);
        var n: usize = 0;
        while (n == 0) n = try o.sink.write(bytes);
        try o.sink.flush();
        o.progress.flushed.store(Io.Clock.awake.now(o.io).toMilliseconds(), .release);
        return w.consume(n);
    }
};

pub const Shutdown = struct {
    first: posix.SIG,
    finish_by: ?i64 = null,
    wait_ms: i32 = 20,

    const finish_ms = 5000;
    const stall_ms = 500;

    pub fn exitCode(s: *Shutdown, now: i64, reaped: bool, signal: ?posix.SIG, progress: *const Progress) ?u8 {
        if (!reaped) return null;
        if (signal) |sig| return code(sig);
        if (s.finish_by == null) s.finish_by = now + finish_ms;
        const end = s.finish_by.?;
        // A write already blocked at reap gets a fresh stall interval. Outside
        // writes, allow the full finishing budget before enforcing inactivity.
        const writing = progress.writing_since.load(.acquire);
        const since = if (writing == 0) end else @max(end - finish_ms, writing);
        const stall = @max(since, progress.flushed.load(.acquire)) + stall_ms;
        if (now >= stall) return code(s.first);
        const next = if (now < end) @min(end, stall) else stall;
        s.wait_ms = @intCast(@min(stall_ms, next - now));
        return null;
    }

    pub fn expired(s: Shutdown, now: i64) bool {
        return now >= (s.finish_by orelse return false);
    }
};

// The source is owned by this run. Neither handler borrows a descriptor or a Runtime.
pub const Source = switch (builtin.os.tag) {
    .linux => struct {
        fds: [2]posix.pollfd,

        // Relay process-directed signals delivered on an unblocked worker to the
        // process leader waiting on signalfd. execve resets this handler.
        fn handler(sig: posix.SIG) callconv(.c) void {
            const pid = linux.getpid();
            if (linux.gettid() != pid) _ = linux.tgkill(pid, pid, sig);
        }

        pub fn open(mask: *const posix.sigset_t) !@This() {
            const fd = try posix.signalfd(-1, mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
            return .{ .fds = .{ .{ .fd = fd, .events = posix.POLL.IN }, undefined } };
        }

        pub fn watch(s: *@This(), done: posix.fd_t, _: *const posix.sigset_t) !void {
            s.fds[1] = .{ .fd = done, .events = posix.POLL.IN };
        }

        pub fn interrupted(s: *@This(), timeout_ms: i32) !?posix.SIG {
            var info: linux.signalfd_siginfo = undefined;
            while (true) {
                if (try posix.poll(&s.fds, timeout_ms) == 0) return error.Timeout;
                if (s.fds[0].revents == 0) return null;
                const done = s.fds[1].revents != 0;
                // Completion wins, but a pending signal must not escape into the restored action.
                while (posix.read(s.fds[0].fd, std.mem.asBytes(&info))) |n| {
                    if (n != @sizeOf(linux.signalfd_siginfo)) return error.InterruptWaitFailed;
                    if (!done) return @fromBackingInt(@intCast(info.signo));
                } else |err| if (err != error.WouldBlock) return err;
                if (done) return null;
            }
        }

        pub fn close(s: @This(), _: *const posix.sigset_t) void {
            _ = linux.close(s.fds[0].fd);
        }
    },
    .macos => struct {
        const c = std.c;

        fd: posix.fd_t,
        pending: ?posix.SIG = null,

        // Catch, don't ignore: execve must restore SIG_DFL in Bash.
        fn handler(_: posix.SIG) callconv(.c) void {}

        pub fn open(mask: *const posix.sigset_t) !@This() {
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
            for (watched) |sig| {
                if (posix.sigismember(mask, sig)) try source.add(@backingInt(sig), c.EVFILT.SIGNAL, c.EV.ADD | c.EV.CLEAR);
            }
            return source;
        }

        fn add(s: @This(), ident: usize, filter: i16, flags: u16) !void {
            _ = try s.kevent(&.{.{ .ident = ident, .filter = filter, .flags = flags, .fflags = 0, .data = 0, .udata = 0 }}, &.{}, -1);
        }

        fn kevent(s: @This(), changes: []const posix.Kevent, events: []posix.Kevent, timeout_ms: i32) !usize {
            const timeout: c.timespec = .{ .sec = 0, .nsec = @as(i64, timeout_ms) * std.time.ns_per_ms };
            while (true) {
                const n = c.kevent(s.fd, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), if (timeout_ms < 0) null else &timeout);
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

        pub fn interrupted(s: *@This(), timeout_ms: i32) !?posix.SIG {
            if (s.pending) |sig| {
                s.pending = null;
                return sig;
            }
            var events: [watched.len + 1]posix.Kevent = undefined;
            while (true) {
                // A pipe EOF wins even if a signal was first in the batch.
                const n = try s.kevent(&.{}, &events, timeout_ms);
                if (n == 0) return error.Timeout;
                var failed = false;
                var signal: ?posix.SIG = null;
                for (events[0..n]) |event| {
                    if (event.flags & c.EV.ERROR != 0) {
                        failed = true;
                    } else switch (event.filter) {
                        c.EVFILT.READ => return null,
                        c.EVFILT.SIGNAL => {
                            const sig: posix.SIG = @fromBackingInt(@intCast(event.ident));
                            if (signal != null or event.data > 1) s.pending = sig;
                            if (signal == null) signal = sig;
                        },
                        else => unreachable,
                    }
                }
                if (failed) return error.InterruptWaitFailed;
                if (signal) |sig| return sig;
            }
        }

        pub fn close(s: @This(), mask: *const posix.sigset_t) void {
            // Block while removing the filters.
            _ = changeMask(posix.SIG.BLOCK, mask) catch |err| std.log.err("blocking termination signals: {t}", .{err});
            Io.Threaded.closeFd(s.fd); // removes all filters, even after a partial add
        }
    },
    else => @compileError("unsupported headless signal source"),
};
