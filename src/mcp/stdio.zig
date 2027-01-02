//! A single child and its three pipes. All deadlines use the awake clock.
const std = @import("std");
const mcp = @import("root.zig");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const c = std.c;
const Text = []const u8;
const limit = 1024 * 1024;
const Buffers = struct { rx: [limit + 1]u8, tx: [limit + 1]u8 };
const closeFd = Io.Threaded.closeFd;

fn validTarget(key: Text) bool {
    if (key.len == 0 or std.ascii.isDigit(key[0])) return false;
    for (key) |ch| if (ch != '_' and !std.ascii.isAlphanumeric(ch)) return false;
    for ([_]Text{ "PATH", "HOME" }) |name| if (std.mem.eql(u8, key, name)) return false;
    for ([_]Text{ "HANU_", "LD_", "DYLD_" }) |prefix| if (std.mem.startsWith(u8, key, prefix)) return false;
    return true;
}

fn spawn(opts: mcp.Options, exec_status: *?posix.fd_t) !std.process.Child {
    if (opts.argv.len == 0 or !std.Io.Dir.path.isAbsolute(opts.argv[0])) return error.InvalidCommand;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const argv = try a.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, argv) |arg, *out| {
        if (std.mem.findScalar(u8, arg, 0) != null or !std.unicode.utf8ValidateSlice(arg)) return error.InvalidCommand;
        out.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    }
    var env = std.process.Environ.Map.init(a);
    for ([_]Text{ "PATH", "HOME" }) |key| {
        if (opts.environ.get(key)) |value| try env.put(key, value);
    }
    for (opts.env) |binding| {
        if (!validTarget(binding.name) or env.contains(binding.name) or binding.value.len == 0 or
            std.mem.findScalar(u8, binding.value, 0) != null) return error.InvalidEnvironment;
        try env.put(binding.name, binding.value);
    }
    const envp = try env.createPosixBlock(a, .{});

    const in = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(in[0]);
    errdefer closeFd(in[1]);
    const out = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(out[1]);
    errdefer closeFd(out[0]);
    const log = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(log[1]);
    errdefer closeFd(log[0]);
    // A peer may stop reading even halfway through one tools/call.
    const flags: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    for ([_]posix.fd_t{ in[1], log[0] }) |fd| {
        if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags)) != .SUCCESS) return error.SpawnFailed;
    }
    const fds = [3]posix.fd_t{ in[0], out[1], log[1] };
    const pid = if (posix.SIG == linux.SIG)
        try spawnLinux(argv.ptr, envp.slice.ptr, fds, exec_status)
    else
        try spawnDarwin(argv.ptr, envp.slice.ptr, fds);
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = .{ .handle = in[1], .flags = .{ .nonblocking = true } },
        .stdout = .{ .handle = out[0], .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = log[0], .flags = .{ .nonblocking = true } },
        .request_resource_usage_statistics = false,
    };
}

const Strings = [*:null]const ?[*:0]const u8;

// std.process.spawn allows ambient non-CLOEXEC descriptors through. On Linux
// Zig 0.17.1 also drops the child handle on exec failure. Keep it for reaping
// and use a separate pipe to distinguish exec failure from a server exit.
fn spawnLinux(argv: Strings, env: Strings, fds: [3]posix.fd_t, exec_status: *?posix.fd_t) !posix.pid_t {
    const status = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(status[1]);
    errdefer closeFd(status[0]);
    // The inherited handlers of `hanu mcp` must not consume a signal in the child.
    var mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &linux.sigfillset(), &mask);
    const pid = linux.fork();
    if (pid != 0) _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
    if (linux.errno(pid) != .SUCCESS) return error.SpawnFailed;
    if (pid != 0) {
        exec_status.* = status[0];
        return @intCast(pid);
    }
    if (linux.errno(linux.setsid()) != .SUCCESS or linux.chdir("/") != 0) spawnFailed(status[1]);
    for (fds, 0..) |fd, i| {
        if (fd == i) {
            if (linux.fcntl(fd, posix.F.SETFD, 0) != 0) spawnFailed(status[1]);
        } else if (linux.dup2(fd, @intCast(i)) != i) spawnFailed(status[1]);
    }
    if (linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = true }) != 0) spawnFailed(status[1]);
    const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .INT, .TERM }) |sig| _ = linux.sigaction(sig, &default, null);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
    _ = linux.execve(argv[0].?, argv, env);
    spawnFailed(status[1]);
}

fn spawnFailed(fd: posix.fd_t) noreturn {
    while (linux.errno(linux.write(fd, "!", 1)) == .INTR) {}
    linux.exit(127);
}

fn spawnDarwin(argv: Strings, env: Strings, fds: [3]posix.fd_t) !posix.pid_t {
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    if (c.posix_spawn_file_actions_addchdir_np(&actions, "/") != 0) return error.SpawnFailed;
    for (fds, 0..) |fd, i| {
        if (c.posix_spawn_file_actions_adddup2(&actions, fd, @intCast(i)) != 0) return error.SpawnFailed;
    }
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    if (c.posix_spawnattr_setflags(&attr, .{ .SETSID = true, .CLOEXEC_DEFAULT = true }) != 0) return error.SpawnFailed;
    var pid: posix.pid_t = undefined;
    if (c.posix_spawn(&pid, argv[0].?, &actions, &attr, argv, env) != 0) return error.SpawnFailed;
    return pid;
}

pub const Connection = struct {
    cmd: *mcp.Command,
    deadline: i64,
    child: std.process.Child,
    buffers: *Buffers,
    start: usize = 0,
    end: usize = 0,
    partial_write: bool = false,

    pub fn open(cmd: *mcp.Command, opts: mcp.Options, duration_ms: i64) !Connection {
        const deadline = cmd.started_ms + duration_ms;
        _ = try check(cmd, deadline);
        if (cmd.remaining == 0) return error.OutputLimit;
        const buffers = try std.heap.page_allocator.create(Buffers);
        errdefer std.heap.page_allocator.destroy(buffers);
        var exec_status: ?posix.fd_t = null;
        var conn: Connection = .{
            .cmd = cmd,
            .deadline = deadline,
            .buffers = buffers,
            .child = try spawn(opts, &exec_status),
        };
        errdefer _ = conn.shutdown();
        if (exec_status) |fd| {
            defer closeFd(fd);
            if (!try conn.ready(fd, posix.POLL.IN, deadline)) return error.Timeout;
            var failure: [1]u8 = undefined;
            if (try posix.read(fd, &failure) != 0) return error.SpawnFailed;
        }
        return conn;
    }

    /// How the server ended, or null if Hanu had to stop it.
    pub fn close(self: *Connection) ?std.process.Child.Term {
        std.heap.page_allocator.destroy(self.buffers);
        return self.shutdown();
    }

    fn shutdown(self: *Connection) ?std.process.Child.Term {
        const io = self.cmd.io;
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        const pid = self.child.id.?;
        // Test servers log their exit. Give them time on a busy host.
        var exited = self.exitedWithin(if (@import("builtin").is_test) 1000 else 250) catch return null;
        const own = exited;
        if (!exited) {
            posix.kill(-pid, .TERM) catch {};
            exited = self.exitedWithin(500) catch return null;
        }
        // The unreaped leader pins the PGID even if only descendants are running.
        posix.kill(-pid, .KILL) catch {};
        // Shutdown can race setsid before exec on Linux.
        if (!exited) posix.kill(pid, .KILL) catch {};
        self.drain();
        const term = self.child.wait(io) catch return null;
        return if (own) term else null;
    }

    fn exitedWithin(self: *Connection, grace_ms: i64) error{NotChild}!bool {
        // Darwin sys/wait.h: Zig 0.17.1 exposes only the waitpid flags.
        const Darwin = struct {
            const P_PID = 1;
            const WEXITED = 0x04;
            const WNOWAIT = 0x20;
            extern "c" fn waitid(c_int, u32, *c.siginfo_t, c_int) c_int;
        };
        const pid = self.child.id.?;
        const end = self.now() + grace_ms;
        while (true) {
            var info = std.mem.zeroes(posix.siginfo_t);
            const err = if (posix.SIG == linux.SIG)
                linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null))
            else
                posix.errno(Darwin.waitid(Darwin.P_PID, @intCast(pid), &info, Darwin.WEXITED | posix.W.NOHANG | Darwin.WNOWAIT));
            switch (err) {
                .SUCCESS => {
                    const observed = if (posix.SIG == linux.SIG) info.fields.common.first.piduid.pid else info.pid;
                    if (observed == pid) return true;
                },
                .CHILD => {
                    // Without a waitable child neither the PID nor the PGID is safe to signal.
                    self.child.id = null;
                    self.child.stdout.?.close(self.cmd.io);
                    self.child.stdout = null;
                    if (self.child.stderr) |file| file.close(self.cmd.io);
                    self.child.stderr = null;
                    return error.NotChild;
                },
                .INTR => continue,
                else => return false,
            }
            const left = end - self.now();
            if (left <= 0) return false;
            const log = if (self.child.stderr) |file| file.handle else -1;
            var fds = [_]posix.pollfd{.{ .fd = log, .events = posix.POLL.IN }};
            if ((posix.poll(&fds, @intCast(@min(left, 10))) catch 0) != 0) self.drain();
        }
    }

    fn check(cmd: *mcp.Command, deadline: i64) !i64 {
        try cmd.io.checkCancel();
        if (cmd.cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
        const ms = Io.Clock.awake.now(cmd.io).toMilliseconds();
        if (ms >= deadline) return error.Timeout;
        return ms;
    }

    pub fn now(self: *Connection) i64 {
        return Io.Clock.awake.now(self.cmd.io).toMilliseconds();
    }

    /// Empty the stderr pipe without waiting or failing, but at most one pipe's
    /// worth at a time, so that a flood cannot hold up the protocol.
    fn drain(self: *Connection) void {
        const cmd = self.cmd;
        for (0..64) |_| {
            const file = self.child.stderr orelse return;
            if (cmd.stderr_len == cmd.stderr.len) {
                @memcpy(cmd.stderr[0..mcp.stderr_tail], cmd.stderr[mcp.stderr_tail..]);
                cmd.stderr_len = mcp.stderr_tail;
                cmd.diagnostic.stderr_cut = true;
            }
            const n = posix.read(file.handle, cmd.stderr[cmd.stderr_len..]) catch |err| if (err == error.WouldBlock) return else 0;
            cmd.stderr_len += n;
            if (n != 0) continue;
            file.close(cmd.io);
            self.child.stderr = null;
        }
    }

    fn ready(self: *Connection, fd: posix.fd_t, events: i16, until: i64) !bool {
        while (true) {
            const ms = try check(self.cmd, self.deadline);
            const left = @min(until, self.deadline) - ms;
            if (left <= 0) return false;
            const log = if (self.child.stderr) |file| file.handle else -1;
            var fds = [_]posix.pollfd{ .{ .fd = fd, .events = events }, .{ .fd = log, .events = posix.POLL.IN } };
            if (try posix.poll(&fds, @intCast(@min(20, left))) == 0) continue;
            if (fds[1].revents != 0) self.drain();
            if (fds[0].revents != 0) return true;
        }
    }

    /// The probe timer bounds waiting, not delivery of already buffered lines.
    pub fn readLine(self: *Connection, until: i64) !?Text {
        const fd = self.child.stdout.?.handle;
        const rx = &self.buffers.rx;
        var from = self.start;
        while (true) {
            _ = try check(self.cmd, self.deadline);
            if (std.mem.findScalarPos(u8, rx[0..self.end], from, '\n')) |nl| {
                const line = rx[self.start..nl];
                self.start = nl + 1;
                return line;
            }
            if (self.start != 0) {
                self.end -= self.start;
                std.mem.copyForwards(u8, rx[0..self.end], rx[self.start..][0..self.end]);
                self.start = 0;
            }
            if (self.end == rx.len) return error.OutputLimit;
            if (!try self.ready(fd, posix.POLL.IN, until)) return null;
            from = self.end;
            const available = self.cmd.remaining;
            const n = try posix.read(fd, rx[self.end..][0..@min(rx.len - self.end, available + 1)]);
            if (n == 0) return error.EndOfStream;
            self.cmd.remaining -|= n;
            if (n > available) return error.OutputLimit;
            self.end += n;
        }
    }

    pub fn send(self: *Connection, value: anytype) !void {
        var w = Io.Writer.fixed(&self.buffers.tx);
        std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &w) catch return error.OutputLimit;
        w.writeByte('\n') catch return error.OutputLimit;
        const fd = self.child.stdin.?.handle;
        var bytes = w.buffered();
        while (bytes.len != 0) {
            if (!try self.ready(fd, posix.POLL.OUT, self.deadline)) return error.Timeout;
            const n = posix.system.write(fd, bytes.ptr, bytes.len);
            switch (posix.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.BrokenPipe;
                    bytes = bytes[@intCast(n)..];
                    self.partial_write = bytes.len != 0;
                },
                .INTR, .AGAIN => continue,
                else => return error.BrokenPipe,
            }
        }
    }

    // A single best-effort, nonblocking write, even after the deadline. Never
    // append a cancellation to a partially written JSON message.
    pub fn cancel(self: *Connection, id: u32) void {
        if (self.partial_write) return;
        const line = std.fmt.bufPrint(&self.buffers.tx, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}\n", .{id}) catch unreachable;
        _ = posix.system.write(self.child.stdin.?.handle, line.ptr, line.len);
    }
};
