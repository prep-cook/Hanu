const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const c = std.c;
const closeFd = std.Io.Threaded.closeFd;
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
    return unignored(std.process.Child, io, std.process.spawn, .{ io, options });
}

/// A child without a controlling terminal: it leads a new session, so its PID
/// is also the group that receives its signals. It inherits only these files.
pub const Session = struct {
    argv: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    cwd: []const u8,
    output: posix.fd_t,
    inherit: ?posix.fd_t,

    // After fork the child may only make system calls, so prepare everything here.
    pub fn spawn(s: Session, a: std.mem.Allocator, io: std.Io) !std.process.Child {
        const argv = try a.allocSentinel(?[*:0]const u8, s.argv.len, null);
        for (s.argv, argv) |arg, *out| out.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
        const env = try s.environ_map.createPosixBlock(a, .{ .zig_progress_fd = -1 });
        const cwd = try a.dupeSentinel(u8, s.cwd, 0);
        const null_fd = try posix.openat(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        defer closeFd(null_fd);
        const start = if (posix.SIG == linux.SIG) startLinux else startDarwin;
        const pid = try unignored(posix.pid_t, io, start, .{ argv.ptr, env.slice.ptr, cwd.ptr, .{ null_fd, s.output, s.output }, s.inherit });
        return .{ .id = pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
    }
};

const Strings = [*:null]const ?[*:0]const u8;

fn startLinux(argv: Strings, env: Strings, cwd: [*:0]const u8, fds: [3]posix.fd_t, inherit: ?posix.fd_t) !posix.pid_t {
    const status = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(status[0]);
    // A signal must not reach the inherited handlers in the child, which would
    // consume it. It stays pending, then ends the child just before exec.
    var mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &linux.sigfillset(), &mask);
    const forked = linux.fork();
    if (forked == 0) {
        const failed = status[1];
        must(linux.setsid(), failed);
        must(linux.chdir(cwd), failed);
        for (fds, 0..) |fd, i| must(linux.dup2(fd, @intCast(i)), failed);
        // Linux before 5.11 or a container can refuse this. Hanu opens its own
        // files with CLOEXEC, so only files inherited by Hanu then remain.
        _ = linux.close_range(3, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = true });
        if (inherit) |fd| must(linux.fcntl(fd, posix.F.SETFD, 0), failed);
        const default: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        for (signals ++ .{.WINCH}) |sig| must(linux.sigaction(sig, &default, null), failed);
        must(linux.sigprocmask(linux.SIG.SETMASK, &mask, null), failed);
        must(linux.execve(argv[0].?, argv, env), failed);
        unreachable;
    }
    _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
    closeFd(status[1]);
    try check(linux.errno(forked));
    const pid: posix.pid_t = @intCast(forked);
    var code: u16 = 0;
    while (linux.errno(linux.read(status[0], std.mem.asBytes(&code), @sizeOf(u16))) == .INTR) {}
    if (code == 0) return pid; // exec closed the pipe
    var ended: i32 = undefined;
    while (linux.errno(linux.wait4(pid, &ended, 0, null)) == .INTR) {}
    try check(@fromBackingInt(code));
    unreachable;
}

fn must(rc: usize, status: posix.fd_t) void {
    const code: u16 = @intCast(@backingInt(linux.errno(rc)));
    if (code == 0) return;
    while (linux.errno(linux.write(status, std.mem.asBytes(&code), @sizeOf(u16))) == .INTR) {}
    linux.exit(127);
}

fn startDarwin(argv: Strings, env: Strings, cwd: [*:0]const u8, fds: [3]posix.fd_t, inherit: ?posix.fd_t) !posix.pid_t {
    var actions: c.posix_spawn_file_actions_t = undefined;
    try checkDarwin(c.posix_spawn_file_actions_init(&actions));
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    try checkDarwin(c.posix_spawn_file_actions_addchdir_np(&actions, cwd));
    for (fds, 0..) |fd, i| try checkDarwin(c.posix_spawn_file_actions_adddup2(&actions, fd, @intCast(i)));
    if (inherit) |fd| try checkDarwin(c.posix_spawn_file_actions_addinherit_np(&actions, fd));
    var attr: c.posix_spawnattr_t = undefined;
    try checkDarwin(c.posix_spawnattr_init(&attr));
    defer _ = c.posix_spawnattr_destroy(&attr);
    try checkDarwin(c.posix_spawnattr_setflags(&attr, .{ .SETSID = true, .CLOEXEC_DEFAULT = true }));
    var pid: posix.pid_t = undefined;
    try checkDarwin(c.posix_spawn(&pid, argv[0].?, &actions, &attr, argv, env));
    return pid;
}

fn checkDarwin(rc: c_int) !void {
    return check(@fromBackingInt(@intCast(rc)));
}

/// The names that std.process.spawn gives these errors.
fn check(err: posix.E) !void {
    return switch (err) {
        .SUCCESS => {},
        .AGAIN, .NOMEM, .@"2BIG" => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .INVAL, .NOEXEC => error.InvalidExe,
        .IO => error.FileSystem,
        .LOOP => error.SymLinkLoop,
        .ISDIR => error.IsDir,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ILSEQ => error.BadPathName,
        .TXTBSY => error.FileBusy,
        else => posix.unexpectedErrno(err),
    };
}

fn unignored(comptime T: type, io: std.Io, comptime start: anytype, args: anytype) !T {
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
    return @call(.auto, start, args);
}
