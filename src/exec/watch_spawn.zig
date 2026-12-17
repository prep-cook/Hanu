//! Watch-only spawn. Threaded maps both fork EAGAIN and ENOMEM to
//! SystemResources. Preserve the syscall result before that mapping.
const std = @import("std");
const p = std.posix;
const linux = std.os.linux;
const c = std.c;
const Fd = p.fd_t;
const close = std.Io.Threaded.closeFd;
const Vector = [*:null]const ?[*:0]const u8;

fn check(e: p.E) !void {
    switch (e) {
        .SUCCESS => {},
        .AGAIN => return error.EAGAIN,
        .NOMEM => return error.ENOMEM,
        .MFILE => return error.EMFILE,
        .NFILE => return error.ENFILE,
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        .NOTDIR => return error.NotDir,
        .NOEXEC => return error.InvalidExe,
        .@"2BIG" => return error.ArgumentListTooLong,
        else => return error.SpawnFailed,
    }
}

test "watch spawn distinguishes process and descriptor exhaustion" {
    try std.testing.expectError(error.EAGAIN, check(.AGAIN));
    try std.testing.expectError(error.ENOMEM, check(.NOMEM));
    try std.testing.expectError(error.EMFILE, check(.MFILE));
    try std.testing.expectError(error.ENFILE, check(.NFILE));
}

const Launch = struct {
    argv: Vector,
    env: Vector,
    cwd: [*:0]const u8,
    sources: [3]Fd,
};

pub fn spawn(a: std.mem.Allocator, io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    const argv = try a.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, argv) |arg, *dst| dst.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    const env = try options.environ_map.?.createPosixBlock(a, .{ .zig_progress_fd = -1 });
    const input = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{});
    defer input.close(io);
    if (input.handle < 3) return error.InvalidStandardDescriptors;
    const out = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer close(out[1]);
    errdefer close(out[0]);
    const err = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer close(err[1]);
    errdefer close(err[0]);
    const launch: Launch = .{
        .argv = argv.ptr,
        .env = env.slice.ptr,
        .cwd = (try a.dupeSentinel(u8, options.cwd.path, 0)).ptr,
        .sources = .{ input.handle, out[1], err[1] },
    };
    const pid = switch (@import("builtin").os.tag) {
        .linux => try spawnLinux(launch),
        .macos => try spawnDarwin(launch),
        else => return error.UnsupportedPlatform,
    };
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = .{ .handle = out[0], .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = err[0], .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

// No allocation, logging or library locks in the child. On successful exec
// CLOEXEC closes the error channel; on failure the parent reaps here.
fn childCheck(fd: Fd, rc: usize) void {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return;
    const code: u8 = @intCast(@intFromEnum(e));
    while (linux.errno(linux.write(fd, @ptrCast(&code), 1)) == .INTR) {}
    linux.exit(127);
}

fn spawnLinux(l: Launch) !p.pid_t {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer close(pipe[0]);
    const rc = linux.fork();
    if (rc == 0) {
        childCheck(pipe[1], linux.setpgid(0, 0));
        childCheck(pipe[1], linux.chdir(l.cwd));
        for (l.sources, 0..) |src, dst| childCheck(pipe[1], linux.dup3(src, @intCast(dst), 0));
        childCheck(pipe[1], linux.execve(l.argv[0].?, l.argv, l.env));
        linux.exit(127);
    }
    close(pipe[1]);
    try check(linux.errno(rc));
    const pid: p.pid_t = @intCast(rc);
    var code: [1]u8 = undefined;
    while (true) {
        const n = linux.read(pipe[0], &code, 1);
        if (n == 0) return pid;
        if (linux.errno(n) == .INTR) continue;
        if (n != 1) return pid; // No proof of failure: supervise the child.
        var status: i32 = undefined;
        while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
        try check(@fromBackingInt(code[0]));
        unreachable;
    }
}

fn darwinCheck(rc: c_int) !void {
    try check(@fromBackingInt(@intCast(rc)));
}

fn spawnDarwin(l: Launch) !p.pid_t {
    var actions: c.posix_spawn_file_actions_t = undefined;
    try darwinCheck(c.posix_spawn_file_actions_init(&actions));
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    var attr: c.posix_spawnattr_t = undefined;
    try darwinCheck(c.posix_spawnattr_init(&attr));
    defer _ = c.posix_spawnattr_destroy(&attr);
    try darwinCheck(c.posix_spawn_file_actions_addchdir_np(&actions, l.cwd));
    for (l.sources, 0..) |src, dst| try darwinCheck(c.posix_spawn_file_actions_adddup2(&actions, src, @intCast(dst)));
    try darwinCheck(c.posix_spawnattr_setpgroup(&attr, 0));
    try darwinCheck(c.posix_spawnattr_setflags(&attr, .{ .SETPGROUP = true, .CLOEXEC_DEFAULT = true }));
    var pid: p.pid_t = undefined;
    try darwinCheck(c.posix_spawn(&pid, l.argv[0].?, &actions, &attr, l.argv, l.env));
    return pid;
}
