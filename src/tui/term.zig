//! Process signals, job control and exclusive ownership of the terminal modes.

const std = @import("std");
const builtin = @import("builtin");
const v = @import("vaxis");
const Io = std.Io;
const A = std.mem.Allocator;
const posix = std.posix;
const decoder = @import("decoder.zig");
const theme = @import("theme.zig");
const rt = @import("hanu_runtime");

/// Focus reports alone; vaxis has them only together with the mouse.
pub const focus_set = "\x1b[?1004h";
const focus_reset = "\x1b[?1004l";

/// Best-effort panic reset. Wait out a handback on another thread, never
/// ourselves. Leave the descriptor for serve; later releases do nothing.
pub fn recover() void {
    const mine = Handback.owner.load(.acquire) == std.Thread.getCurrentId();
    if (!mine) Handback.lock();
    defer if (!mine) Handback.unlock();
    if (v.tty.global_tty) |*tty| {
        Handback.recovered = true;
        const w = tty.writer();
        w.writeAll(v.ctlseqs.csi_u_pop ++ v.ctlseqs.mouse_reset ++ v.ctlseqs.bp_reset) catch {};
        if (Handback.fullscreen) w.writeAll(v.ctlseqs.sync_reset ++ v.ctlseqs.sgr_reset) catch {};
        // Inline reprints also hide the cursor before painting.
        w.writeAll("\x1b]22;default\x1b\\" ++ v.ctlseqs.rmcup ++ v.ctlseqs.show_cursor) catch {};
        w.flush() catch {};
        if (comptime @hasField(v.Tty, "termios")) posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {};
    }
    v.tty.global_tty = null;
}

/// Held by `release` and `acquire` while they change the terminal's modes,
/// and by `recover`. A thread id, or 0.
pub const Handback = struct {
    var owner: std.atomic.Value(std.Thread.Id) = .init(0);
    /// A panic handed the terminal back; `release` leaves it alone.
    pub var recovered = false;
    var fullscreen = false;

    pub fn lock() void {
        const me = std.Thread.getCurrentId();
        while (owner.cmpxchgWeak(0, me, .acquire, .monotonic) != null) std.Thread.yield() catch {};
    }

    pub fn unlock() void {
        owner.store(0, .release);
    }
};

/// Handlers only record termination and wake both wait loops via the same pipe.
pub const Signals = struct {
    pub var exit: std.atomic.Value(bool) = .init(false);
    pub var hangup: std.atomic.Value(bool) = .init(false);
    /// The last signal that asked Hanu to exit.
    pub var last: std.atomic.Value(u8) = .init(0);
    pub var wake_fd: std.atomic.Value(posix.fd_t) = .init(-1);
    /// Handlers that may hold `wake_fd`; `disarm` waits until there are none.
    pub var writing: std.atomic.Value(u32) = .init(0);
    const caught = [_]posix.SIG{ .TERM, .HUP, .INT, .WINCH };

    saved: [caught.len]posix.Sigaction = undefined,

    fn handle(sig: posix.SIG) callconv(.c) void {
        // write(2) through libc may set errno under the interrupted code.
        const errno_was = if (builtin.link_libc) std.c._errno().* else 0;
        defer if (builtin.link_libc) {
            std.c._errno().* = errno_was;
        };
        if (sig == .HUP) hangup.store(true, .release);
        if (sig != .WINCH) {
            last.store(@intCast(@backingInt(sig)), .release);
            exit.store(true, .release);
        }
        _ = writing.fetchAdd(1, .seq_cst);
        defer _ = writing.fetchSub(1, .release);
        const fd = wake_fd.load(.seq_cst);
        if (fd >= 0) _ = posix.system.write(fd, "\x01", 1);
    }

    pub fn arm(pipe: posix.fd_t) Signals {
        wake_fd.store(pipe, .release);
        var s: Signals = .{};
        const act: posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        for (caught, &s.saved) |sig, *old| posix.sigaction(sig, &act, old);
        return s;
    }

    /// Before the wake pipe closes: a later signal acts as it did before Hanu,
    /// and a handler already running on another thread has finished its write.
    pub fn disarm(s: *const Signals) void {
        for (caught, &s.saved) |sig, *old| posix.sigaction(sig, old, null);
        wake_fd.store(-1, .seq_cst);
        while (writing.load(.seq_cst) != 0) std.Thread.yield() catch {};
    }
};

/// Redirect terminal output after loss of ownership: diagnostics must neither
/// raise SIGTTOU in the background nor block on a hung-up terminal.
pub fn disown(io: Io) void {
    const sink = Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only }) catch return;
    defer sink.close(io);
    for ([_]Io.File{ .stdout(), .stderr() }) |f| {
        if (f.isTty(io) catch false) _ = posix.system.dup2(sink.handle, f.handle);
    }
}

pub const Ready = struct { count: usize, tty: bool, wake_events: i16 };

/// Wait for input on the terminal or the wake pipe. A negative `tty_fd`
/// waits on the pipe alone, as while another job owns the terminal.
pub fn waitReady(io: Io, tty_fd: posix.fd_t, wake_fd: posix.fd_t, timeout_ms: i32) !Ready {
    if (!builtin.os.tag.isDarwin()) {
        var fds = [_]posix.pollfd{ .{ .fd = tty_fd, .events = posix.POLL.IN }, .{ .fd = wake_fd, .events = posix.POLL.IN } };
        const n = try posix.poll(&fds, timeout_ms);
        return .{ .count = n, .tty = fds[0].revents != 0, .wake_events = fds[1].revents };
    }
    // On macOS/XNU, poll(2) on /dev/tty always returns POLLNVAL; select(2) supports /dev/tty.
    const DarwinSelect = struct {
        const FdSet = extern struct { bits: [32]u32 = @splat(0) };

        extern "c" fn select(nfds: c_int, readfds: ?*FdSet, writefds: ?*FdSet, errorfds: ?*FdSet, timeout: ?*std.c.timeval) c_int;

        fn set(s: *FdSet, fd: posix.fd_t) !void {
            if (fd < 0 or fd >= 1024) return error.SystemResources;
            const u: usize = @intCast(fd);
            s.bits[u >> 5] |= @as(u32, 1) << @as(u5, @intCast(u & 31));
        }

        fn isSet(s: *const FdSet, fd: posix.fd_t) bool {
            if (fd < 0 or fd >= 1024) return false;
            const u: usize = @intCast(fd);
            return (s.bits[u >> 5] & (@as(u32, 1) << @as(u5, @intCast(u & 31)))) != 0;
        }
    };
    const deadline: ?i64 = if (timeout_ms > 0) Io.Clock.awake.now(io).toMilliseconds() + timeout_ms else null;
    const nfds: c_int = @max(tty_fd, wake_fd) + 1;
    while (true) {
        var rfds: DarwinSelect.FdSet = .{};
        if (tty_fd >= 0) try DarwinSelect.set(&rfds, tty_fd);
        try DarwinSelect.set(&rfds, wake_fd);
        var tv: std.c.timeval = undefined;
        const tv_ptr: ?*std.c.timeval = if (timeout_ms < 0) null else blk: {
            const rem: i64 = if (deadline) |dl| @max(@as(i64, 0), dl - Io.Clock.awake.now(io).toMilliseconds()) else 0;
            tv = .{ .sec = @intCast(@divTrunc(rem, 1000)), .usec = @intCast(@rem(rem, 1000) * 1000) };
            break :blk &tv;
        };
        const rc = DarwinSelect.select(nfds, &rfds, null, null, tv_ptr);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{
                .count = @intCast(rc),
                .tty = DarwinSelect.isSet(&rfds, tty_fd),
                .wake_events = if (DarwinSelect.isSet(&rfds, wake_fd)) posix.POLL.IN else 0,
            },
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

pub fn open(io: Io, ttybuf: []u8, fullscreen: bool) !v.tty.PosixTty {
    // Bypass PosixTty.init: its SIGWINCH thread would reset the discipline
    // again after release, even from the background. Signals wakes us instead.
    const tty: v.tty.PosixTty = tty: {
        const f = try Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write });
        errdefer f.close(io);
        break :tty .{ .io = io, .fd = f, .termios = try v.tty.PosixTty.makeRaw(f.handle), .tty_writer = f.writerStreaming(io, ttybuf) };
    };
    Handback.fullscreen = fullscreen;
    v.tty.global_tty = tty;
    return tty;
}

pub fn close(io: Io, tty: *v.tty.PosixTty) void {
    // Still raw only when the start failed before `release` could run.
    if (v.tty.global_tty != null) posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {};
    v.tty.global_tty = null; // a later panic has no terminal to recover
    if (builtin.os.tag != .macos) tty.fd.close(io); // closing /dev/tty may block on macOS
}

/// Discard what was typed and not read yet.
pub fn dropInput() void {
    const fd = Io.File.stdin().handle;
    posix.tcsetattr(fd, .FLUSH, posix.tcgetattr(fd) catch return) catch {};
}

pub fn init(io: Io, gpa: A, base: *std.process.Environ.Map) !v.Vaxis {
    var vx = try v.init(io, gpa, base, .{ .kitty_keyboard_flags = .{ .report_all_as_ctl_seqs = false, .report_text = false } });
    vx.sgr = .legacy; // Semicolon truecolor works on terminals that ignore vaxis's colon form.
    return vx;
}

pub fn deinit(vx: *v.Vaxis, gpa: A) void {
    // `release` already reset the terminal; this only frees the grids.
    var gone = Io.Writer.Discarding.init(&.{});
    vx.deinit(gpa, &gone.writer);
}

pub fn Terminal(comptime App: type) type {
    return struct {
        const Frame = @import("frame.zig").Frame(App);

        pub fn drainWake(s: *App, events: i16) !void {
            if (events != posix.POLL.IN) return error.WakeClosed;
            var buf: [256]u8 = undefined;
            while (posix.read(s.wake_fds[0], &buf)) |n| {
                if (n == 0) return error.WakeClosed;
            } else |err| if (err != error.WouldBlock) return err;
        }

        /// Check for hangup and foreground ownership immediately before late writes.
        pub fn owns(s: *App) bool {
            _ = signaled(s);
            return !s.hung_up and foreground(s);
        }

        /// Recheck after the last snapshot join, before printing or relaunching.
        pub fn stopEngine(s: *App, engine: anytype, owned: bool) bool {
            engine.deinit();
            return owned and owns(s);
        }

        /// Consume signals before joining, reading, painting or resuming.
        pub fn signaled(s: *App) bool {
            if (Signals.exit.swap(false, .acq_rel)) {
                s.quitting = true;
                s.stopped = true;
                if (Signals.hangup.swap(false, .acq_rel)) s.hung_up = true;
            }
            return s.quitting;
        }

        /// A reply still on its way is Hanu's, not that of whoever reads the
        /// terminal next. Keys read with it go, as in the flush after it.
        pub fn takeReply(s: *App) void {
            if (comptime !@hasField(v.Tty, "termios")) return;
            const Replies = struct {
                app: *App,
                pub fn event(r: *@This(), e: decoder.Event) !void {
                    if (e == .background) r.app.background = if (e.background) .light else .dark;
                }
            };
            var replies: Replies = .{ .app = s };
            var d: decoder.Decoder = .{ .cpr_pending = s.decoder.cpr_pending };
            var buf: [256]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            defer std.crypto.secureZero(u8, &d.buf);
            while (d.cpr_pending != 0 and !s.hung_up and !Handback.recovered) {
                const left = s.unanswered(App.answer_ms);
                if (left == 0) break;
                const ready = waitReady(s.io, ttyFd(s), ttyFd(s), left) catch break;
                if (ready.count == 0) break;
                const got = s.tty.read(&buf) catch break;
                if (got == 0) break;
                d.feed(&replies, buf[0..got]) catch break;
            }
            s.asked = null;
            s.decoder.cpr_pending = 0;
        }

        /// Idempotent until acquire. The TTY reaches this point on suspend and all
        /// shutdown paths, before output or worker joins can block. Signal
        /// handlers never touch App.
        pub fn release(s: *App) void {
            if (!s.held) return;
            takeReply(s);
            // At exit the worker may still publish until shutdown joins it.
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.overlay) |*o| if (o.* == .settings) o.settings.config.suspendSecrets();
            handBack(s, finishRows);
        }

        fn finishRows(s: *App, w: *Io.Writer) bool {
            if (s.view.tmux) {
                w.writeAll(s.view.pending.items) catch {}; // a copy tmux did not take
                s.view.pending.clearRetainingCapacity();
            }
            s.deletePicture(w);
            if (s.picture()) |p| p.reset(w);
            s.view.previews.clear(s.a, w, s.view.tmux);
            Frame.resetMouse(s, w) catch {};
            w.writeAll(focus_reset) catch {};
            if (!s.view.ui.fullscreen) Frame.finishScreen(s);
            // A failed fullscreen startup before entry enabled no modes.
            // resetState outside alternate would erase primary rows.
            return !s.view.ui.fullscreen or s.terminal.state.alt_screen;
        }

        /// Forget unread input, write the `last` rows, reset hc and, if `last` says
        /// so, vaxis, then restore the line discipline. After SIGHUP never wait for output.
        pub fn handBack(s: *App, comptime last: fn (*App, *Io.Writer) bool) void {
            if (!s.held) return;
            s.held = false;
            std.crypto.secureZero(u8, &s.read_buf);
            std.crypto.secureZero(u8, &s.decoder.buf);
            s.decoder.len = 0;
            Handback.lock();
            defer Handback.unlock();
            if (Handback.recovered) return;
            // Hanu's own descriptor of /dev/tty: the shell's stays blocking.
            if (comptime @hasField(v.Tty, "termios")) if (s.hung_up) {
                const fd = s.tty.fd.handle;
                const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
                if (posix.errno(rc) == .SUCCESS) {
                    const flags: usize = @intCast(rc);
                    _ = posix.system.fcntl(fd, posix.F.SETFL, flags | @as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK")));
                }
            };
            const vx = s.terminal;
            const w = s.tty.writer();
            const reset = last(s, w);
            const unicode = vx.caps.unicode == .unicode and !vx.caps.explicit_width;
            if (reset) vx.resetState(w) catch {};
            vx.state.mouse = false;
            if (unicode) w.writeAll(v.ctlseqs.unicode_reset) catch {};
            w.writeAll(@import("term_proto").clear) catch {};
            w.flush() catch {};
            // After a hangup, do not wait for output nobody may read.
            if (comptime @hasField(v.Tty, "termios")) posix.tcsetattr(s.tty.fd.handle, if (s.hung_up) .NOW else .FLUSH, s.tty.termios) catch {};
            // A panic from here on finds nothing to undo; its reset would only move the cursor.
            v.tty.global_tty = null;
        }

        /// Take the terminal back after `release`: raw mode, then the modes Hanu
        /// starts with. The terminal state the shell left becomes the one restored.
        pub fn acquire(s: *App) !void {
            return take(s, enter);
        }

        fn enter(s: *App, w: *Io.Writer) !void {
            if (s.view.ui.fullscreen) try Frame.enter(s, w, try @import("frame.zig").ttySize(s.tty));
            s.focused = null;
            try w.writeAll(focus_set);
        }

        pub fn take(s: *App, comptime first: fn (*App, *Io.Writer) anyerror!void) !void {
            if (s.held) return;
            Handback.lock();
            defer Handback.unlock();
            if (comptime @hasField(v.Tty, "termios")) s.tty.termios = try v.tty.PosixTty.makeRaw(s.tty.fd.handle);
            s.held = true;
            v.tty.global_tty = s.tty.*;
            const w = s.tty.writer();
            try first(s, w);
            try s.terminal.enableDetectedFeatures(w);
            try s.terminal.setBracketedPaste(w, true);
        }

        /// The decoder discards the rest of this read after release, even across SIGCONT.
        pub fn pause(s: *App) void {
            release(s);
            s.stale = true;
            posix.raise(.TSTP) catch {};
            s.repaint = true;
        }

        pub fn startRegion(s: *App, sz: v.Winsize, caret: ?[2]u16) !void {
            try s.region.start(s.terminal, s.tty.writer(), sz.rows, sz.cols, if (caret) |c| c[0] else null);
        }

        /// After fg, start below the shell output without erasing old rows.
        /// A pending SIGTERM or SIGHUP wins over reacquisition.
        pub fn reacquire(s: *App) !void {
            if (signaled(s) or !foreground(s)) return;
            try acquire(s);
            const caret = if (s.view.ui.fullscreen) null else try s.awaitCaret(500);
            // A Ctrl+Z or a signal read while waiting wins.
            if (!s.held or s.quitting) return;
            const sz = if (s.view.ui.fullscreen) null else try @import("frame.zig").ttySize(s.tty);
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (sz) |grid| try startRegion(s, grid, caret);
            s.stale = false;
            s.view.alert = null; // the user was elsewhere in this terminal, and is back
            // release told hc `clear`; the next frame repeats the current state.
            try s.view.emitStatus();
            s.repaint = true;
        }

        /// Whether this process group owns the terminal, as after `fg` but not `bg`.
        pub fn foreground(s: *App) bool {
            if (comptime !@hasField(v.Tty, "termios")) return true;
            const fd = s.tty.fd.handle;
            if (builtin.os.tag == .linux) {
                const linux = std.os.linux;
                var owner: posix.pid_t = 0;
                if (linux.errno(linux.tcgetpgrp(fd, &owner)) != .SUCCESS) return false;
                return owner == group();
            }
            return C.tcgetpgrp(fd) == group();
        }

        const C = struct {
            extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
            extern "c" fn tcsetpgrp(fd: posix.fd_t, pgrp: posix.pid_t) c_int;
            extern "c" fn getpgrp() posix.pid_t;
        };

        fn group() posix.pid_t {
            return if (builtin.os.tag == .linux) @intCast(std.os.linux.getpgid(0)) else C.getpgrp();
        }

        /// Make `pgrp` the terminal's foreground group. From the background, the
        /// call would stop Hanu with SIGTTOU unless this thread blocks it.
        pub fn give(s: *App, pgrp: posix.pid_t) void {
            if (comptime !@hasField(v.Tty, "termios")) return;
            var ttou = posix.sigemptyset();
            posix.sigaddset(&ttou, .TTOU);
            const old = rt.threadMask(posix.SIG.BLOCK, &ttou);
            defer _ = rt.threadMask(posix.SIG.SETMASK, &old);
            const fd = s.tty.fd.handle;
            _ = if (builtin.os.tag == .linux) std.os.linux.tcsetpgrp(fd, &pgrp) else C.tcsetpgrp(fd, pgrp);
        }

        /// Take the terminal back from the job `give` lent it to, drop its unread
        /// input and restore the line discipline and the modes it may have left on.
        pub fn reclaim(s: *App) void {
            if (comptime !@hasField(v.Tty, "termios")) return;
            give(s, group());
            if (!s.hung_up) {
                const w = s.tty.writer();
                // vaxis never sets, or resets, application keys and mouse mode 1000.
                w.writeAll("\x1b[?1;1000l\x1b>" ++ v.ctlseqs.mouse_reset ++ v.ctlseqs.bp_reset ++ v.ctlseqs.sgr_reset ++ v.ctlseqs.show_cursor) catch {};
                // On the primary screen rmcup alone would move the cursor to an older
                // place; smcup saves the present one there, and does nothing on the
                // alternate screen. Each screen has its own keyboard stack.
                w.writeAll(v.ctlseqs.smcup ++ v.ctlseqs.csi_u_pop ++ v.ctlseqs.rmcup ++ v.ctlseqs.csi_u_pop) catch {};
                w.flush() catch {};
            }
            posix.tcsetattr(s.tty.fd.handle, if (s.hung_up) .NOW else .FLUSH, s.tty.termios) catch {};
        }

        /// The terminal to wait on, or none while another job owns it.
        pub fn ttyFd(s: *App) posix.fd_t {
            if (comptime !@hasField(v.Tty, "fd")) return -1;
            if (!s.held) return -1;
            return if (@TypeOf(s.tty.fd) == posix.fd_t) s.tty.fd else s.tty.fd.handle; // vaxis tests use a bare fd
        }
    };
}
