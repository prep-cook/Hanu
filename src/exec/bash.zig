//! Single-owner process group and transaction. Only commit() publishes captured state.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const m = @import("hanu_model");
const linux = std.os.linux;
const posix = std.posix;
const A = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const memory = @import("memory.zig");
pub const descriptors = @import("descriptors.zig");
pub const snapshot = @import("snapshot.zig");
pub const TurnDiff = @import("turn_diff.zig");
pub const Archive = @import("archive.zig");
pub const Sink = @import("sink.zig");

pub const Cancellation = std.atomic.Value(bool);

/// These spans borrow the collector ring only during update. The runtime mailbox may
/// copy a bounded UTF-8 preview; that copy is outside the 48 KiB collector payload.
pub const Preview = struct { ptr: *anyopaque, update: *const fn (*anyopaque, [2][]const u8, u64) void };
pub const Background = struct {
    archive: Archive = .{},
    wake: Io.Event = .unset,
    probes: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
    spawned: bool = false,
    signal: ?u8 = null,
    startup: ?*Io.Mutex = null,
    on_spawn: ?struct { ptr: *anyopaque, notify: *const fn (*anyopaque) void } = null,

    pub fn endStartup(bg: *Background, io: Io) void {
        if (bg.startup) |lock| lock.unlock(io);
        bg.startup = null;
    }
};

pub const Options = struct {
    background: ?*Background = null,
    private_env: []const []const u8 = &.{},
    preview: ?Preview = null,
    scratch: Io.Dir,
    host_env: []const m.EnvEntry = &.{},
    worker_env: []const m.EnvEntry = &.{},
    spill: *Io.Writer,
    spill_path: []const u8,
    call_id: []const u8,
    cancel: *const Cancellation,
};

const wrapper =
    \\readonly __h_command=$1 __h_fd=$2 __h_env=$3
    \\shift 3
    \\(
    \\  set -o pipefail
    \\  "$__h_env" -0 -i HANU_PROBE=1 | {
    \\    IFS= read -r -d '' probe && [[ $probe == HANU_PROBE=1 ]] && ! IFS= read -r -d '' -n 1 extra
    \\  }
    \\) >/dev/null 2>&1 || { builtin printf 'NoExecutable: env -0 required\n' >&2; builtin exit 126; }
    \\builtin trap '
    \\  __h_rc=$?
    \\  builtin trap - EXIT
    \\  { builtin pwd -P && builtin printf "\0" && "$__h_env" -0 && builtin printf "\0HANU_END\0"; } 2>/dev/null >&"$__h_fd" || :
    \\  builtin exit "$__h_rc"
    \\' EXIT
    \\builtin eval -- "$__h_command"
    \\builtin exit "$?"
;

fn program(a: A, io: Io, base: *const Map, name: []const u8) ![]const u8 {
    var paths = std.mem.splitScalar(u8, base.get("PATH") orelse return error.NoExecutable, ':');
    while (paths.next()) |p| {
        if (!Io.Dir.path.isAbsolute(p)) continue;
        const path = try Io.Dir.path.join(a, &.{ p, name });
        Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
            else => return err,
        };
        return path;
    }
    return error.NoExecutable;
}

pub const GitOptions = struct {
    stdin: ?Io.File = null,
    stop: ?*const Io.Event = null,
    truncated: ?*bool = null,
    deadline: ?Io.Clock.Timestamp = null,
};

pub fn gitDeadline(io: Io) Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
}

pub fn git(a: A, io: Io, base: *const Map, argv: []const []const u8, opts: GitOptions) ![]const u8 {
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = base, .stdin = if (opts.stdin) |file| .{ .file = file } else .ignore, .stdout = .pipe, .stderr = .ignore });
    defer {
        if (child.id) |pid| posix.kill(pid, .KILL) catch {};
        child.kill(io);
    }
    var storage: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(a, io, storage.toStreams(), &.{child.stdout.?});
    defer reader.deinit();
    const deadline = opts.deadline orelse gitDeadline(io);
    while (true) {
        // Future.cancel joins. Instead the turn owner signals a stop and this
        // worker checks it even when Git has not written anything to stdout.
        var until = deadline;
        if (opts.stop) |stop| {
            if (stop.isSet()) return error.Canceled;
            const poll = Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(20) });
            if (poll.compare(.lt, deadline)) until = poll;
        }
        reader.fill(4096, .{ .deadline = until }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => if (until.compare(.lt, deadline)) continue else return err,
            else => return err,
        };
        const bytes = reader.reader(0).buffered();
        if (bytes.len <= 65536) continue;
        const flag = opts.truncated orelse return error.GitOutputTooLong;
        const end = std.mem.findScalarLast(u8, bytes[0..65536], 0) orelse return error.InvalidGitOutput;
        flag.* = true;
        if (!std.unicode.utf8ValidateSlice(bytes[0..end])) return error.InvalidGitOutput;
        return a.dupe(u8, bytes[0..end]);
    }
    try reader.checkAnyError();
    // EOF can precede exit. Keep the same deadline until wait cannot block.
    while (!try exited(child.id.?)) {
        if (opts.stop) |stop| if (stop.isSet()) return error.Canceled;
        if (deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return error.Timeout;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    if (!(try child.wait(io)).success()) return error.GitProbeFailed;
    const bytes = try reader.toOwnedSlice(0);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidGitOutput;
    return bytes;
}

pub fn gitPrefix(a: A, io: Io, base: *const Map, cwd: []const u8) ![6][]const u8 {
    return .{ try program(a, io, base, "git"), "--no-optional-locks", "-C", cwd, "-c", "core.fsmonitor=false" };
}

pub fn gitLaunch(a: A, io: Io, base: *const Map, cwd: []const u8) !m.GitLaunch {
    const prefix = try gitPrefix(a, io, base, cwd);
    const opts: GitOptions = .{ .deadline = gitDeadline(io) };
    const branch = git(a, io, base, &(prefix ++ .{ "symbolic-ref", "-q", "--short", "HEAD" }), opts) catch "";
    var launch: m.GitLaunch = .{ .git_branch = std.mem.trimEnd(u8, branch, "\n") };
    // --short returns heads/main for a tag clash, but heads/main can itself be a branch.
    if (std.mem.startsWith(u8, launch.git_branch, "heads/")) {
        const full = git(a, io, base, &(prefix ++ .{ "symbolic-ref", "-q", "HEAD" }), opts) catch "";
        launch.git_branch = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, full, "\n"), "refs/heads/") orelse "";
    }
    const paths = git(a, io, base, &(prefix ++ .{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" }), opts) catch return launch;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, paths, "\n"), '\n');
    const worktree = lines.first();
    const common = lines.next() orelse "";
    if (lines.next() != null) return launch;
    launch.git_worktree = worktree;
    launch.git_common_dir = common;
    return launch;
}

pub const GitState = struct {
    head: ?[]const u8 = null,
    truncated: bool = false,
    dirty: std.StringArrayHashMapUnmanaged(m.ChangedFiles.Path) = .empty,
};

pub fn gitState(a: A, io: Io, base: *const Map, cwd: []const u8, start: ?GitState) anyerror!GitState {
    const prefix = try gitPrefix(a, io, base, cwd);
    var state: GitState = .{};
    const status = try git(a, io, base, &(prefix ++ .{ "status", "--porcelain=v1", "-z", "--untracked-files=all" }), .{ .truncated = &state.truncated });
    const rev = git(a, io, base, &(prefix ++ .{ "rev-parse", "--verify", "-q", "HEAD" }), .{}) catch |err| switch (err) {
        error.GitProbeFailed => "", // unborn branch
        else => return err,
    };
    if (rev.len != 0) state.head = std.mem.trimEnd(u8, rev, "\n");
    var rows = std.mem.tokenizeScalar(u8, status, 0);
    while (rows.next()) |row| {
        if (row.len < 4 or row[2] != ' ') return error.InvalidGitOutput;
        const path = row[3..];
        const code = std.mem.trim(u8, row[0..2], " ");
        try state.dirty.put(a, path, .{ .path = path, .status = code, .preexisting = if (start) |s| s.dirty.contains(path) else false });
        if (std.mem.findAny(u8, code, "RC") != null) _ = rows.next();
    }
    if (start) |s| if (state.head) |end| {
        if (s.head == null or !std.mem.eql(u8, s.head.?, end)) {
            const paths = if (s.head) |old|
                try git(a, io, base, &(prefix ++ .{ "diff", "--name-only", "-z", try a.print("{s}..{s}", .{ old, end }), "--" }), .{ .truncated = &state.truncated })
            else
                try git(a, io, base, &(prefix ++ .{ "ls-tree", "-r", "--name-only", "-z", end }), .{ .truncated = &state.truncated });
            var names = std.mem.tokenizeScalar(u8, paths, 0);
            while (names.next()) |path| {
                if (!state.dirty.contains(path)) try state.dirty.put(a, path, .{ .path = path, .status = "committed", .preexisting = s.dirty.contains(path) });
            }
        }
    };
    return state;
}

fn captureFile(io: Io, dir: Io.Dir) !Io.File {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const f = try dir.createFile(io, &name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer f.close(io);
    try dir.deleteFile(io, &name);
    return f;
}

/// Changes the calling thread's mask only. Darwin's sigprocmask changes every thread's.
pub fn threadMask(comptime how: comptime_int, set: *const posix.sigset_t) posix.sigset_t {
    var old: posix.sigset_t = undefined;
    if (builtin.os.tag == .macos) {
        if (std.c.pthread_sigmask(how, set, &old) != 0) unreachable;
    } else posix.sigprocmask(how, set, &old);
    return old;
}

fn signalGroup(pid: posix.pid_t, sig: posix.SIG, leader_exited: bool) !void {
    std.debug.assert(pid > 1);
    posix.kill(-pid, sig) catch |err| switch (err) {
        error.ProcessNotFound => {},
        // Darwin may report EPERM when only the unreaped anchor remains (foreground or background).
        error.PermissionDenied => if (builtin.os.tag != .macos or !(leader_exited or (exited(pid) catch false))) return err,
        else => return err,
    };
}

fn exited(pid: posix.pid_t) !bool {
    if (builtin.os.tag == .macos) {
        // Darwin sys/wait.h: observe the leader without releasing the PGID anchor.
        const Darwin = struct {
            const P_PID = 1;
            const WEXITED = 0x04;
            const WNOWAIT = 0x20;
            const WNOHANG = 1;

            extern "c" fn waitid(c_int, u32, *std.c.siginfo_t, c_int) c_int;
        };
        while (true) {
            var info: std.c.siginfo_t = std.mem.zeroes(std.c.siginfo_t);
            const rc = Darwin.waitid(Darwin.P_PID, @intCast(pid), &info, Darwin.WEXITED | Darwin.WNOWAIT | Darwin.WNOHANG);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (info.pid == 0) return false;
                    if (info.pid == pid) return true;
                    return error.WaitObservationFailed;
                },
                .INTR => continue,
                else => return error.WaitObservationFailed,
            }
        }
    }
    var info: linux.siginfo_t = undefined;
    while (true) {
        info.fields.common.first.piduid.pid = 0;
        switch (linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT | linux.W.NOHANG, null))) {
            .SUCCESS => return info.fields.common.first.piduid.pid != 0,
            .INTR => continue,
            else => return error.WaitObservationFailed,
        }
    }
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

const Drain = struct { timed_out: bool = false, cancelled: bool = false, cut_short: bool = false };

fn supervise(io: Io, pid: posix.pid_t, fd: posix.fd_t, deadline: i64, sink: ?*Sink, opts: Options) !Drain {
    var polls = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN }};
    var idle: i64 = 10;
    var state: Drain = .{};
    var term_at: ?i64 = null;
    var kill_at: ?i64 = null;
    var exit_at: ?i64 = null;
    var preview_at: i64 = -1;
    var previewed: u64 = 0;
    while (true) {
        // Reset before checking the stop flag and EOF, so a concurrent wake
        // either remains pending or is already reflected in the state below.
        if (opts.background) |bg| {
            bg.wake.reset();
            if (builtin.is_test) bg.probes += 1;
        }
        const ms = now(io);
        var next = ms + idle;
        if (exit_at == null and try exited(pid)) exit_at = ms;
        const task_cancel = if (io.checkCancel()) false else |_| true;
        // A dead background leader fixes its own status, not the lifetime of
        // siblings still in the PGID (even with output redirected).
        const post_exit = opts.background != null and exit_at != null;
        const cancel = task_cancel or opts.cancel.load(.acquire);
        if (term_at == null and (post_exit or cancel or ms >= deadline)) {
            if (!post_exit) {
                state.cancelled = cancel;
                state.timed_out = !cancel;
            }
            try signalGroup(pid, .TERM, exit_at != null);
            term_at = ms;
        }
        // Hold the unreaped anchor through escalation; keep the full grace
        // period for cancellation/timeout initiated against a live leader.
        if (term_at == null) next = @min(next, deadline);
        if (term_at) |at| {
            const grace_ms: i64 = if (state.cancelled or state.timed_out) 2000 else 50;
            if (kill_at == null) next = @min(next, at + grace_ms);
            if (kill_at == null and ms - at >= grace_ms) {
                try signalGroup(pid, .KILL, exit_at != null);
                kill_at = ms;
            }
        }
        if (exit_at != null and (term_at == null or kill_at != null)) {
            const done = if (opts.background) |bg| bg.archive.done.load(.acquire) else polls[0].fd == -1;
            if (done) break;
            next = @min(next, (kill_at orelse exit_at.?) + 150);
            if (ms - (kill_at orelse exit_at.?) >= 150) {
                state.cut_short = true;
                break;
            } // e.g. a detached holder of a write end
        }
        if (opts.background) |bg| {
            bg.wake.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@max(0, next - now(io))), .clock = .awake } }) catch |err| {
                if (err == error.Timeout) idle = @min(250, idle * 2);
                continue;
            };
            idle = 10;
        } else {
            const fg = sink.?;
            if (opts.preview) |p| if (previewed != fg.total) {
                if (ms >= preview_at) {
                    p.update(p.ptr, fg.previewParts(), fg.total);
                    preview_at = ms + 40;
                    previewed = fg.total;
                } else next = @min(next, preview_at);
            };
            if (try posix.poll(&polls, @intCast(@max(0, next - now(io)))) == 0) continue;
            const n = posix.read(fd, fg.writable()) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            if (n == 0) polls[0].fd = -1 else fg.advance(opts.spill, n);
        }
    }
    return state;
}

const Pending = struct {
    tool: m.ToolExec,
    candidate: ?m.ShellSnapshot,

    fn commit(p: Pending, cancel: *const Cancellation) m.ToolExec {
        var result = p.tool;
        result.cancelled = result.cancelled or cancel.load(.acquire);
        if (!result.cancelled and !result.timed_out) result.next_shell = p.candidate;
        return result;
    }
};

/// Exactly the spelling passed to spawn; relative overrides follow this call's shell.
pub fn effectiveCwd(arena: A, shell: m.ShellSnapshot, spec: m.CommandSpec) ![]const u8 {
    if (!Io.Dir.path.isAbsolute(shell.cwd)) return error.InvalidCommand;
    const cwd = if (spec.cwd) |override| if (Io.Dir.path.isAbsolute(override)) override else try Io.Dir.path.join(arena, &.{ shell.cwd, override }) else shell.cwd;
    if (std.mem.findScalar(u8, cwd, 0) != null) return error.InvalidCommand;
    return cwd;
}

// Only the background shell changes its preference. The group redirection
// silences both open and write failures without hiding command diagnostics.
const background_prelude = if (builtin.os.tag == .linux)
    \\{ if read -r _hanu_adj </proc/self/oom_score_adj; then
    \\    printf '%d\n' "$((_hanu_adj > 500 ? _hanu_adj : 500))" >/proc/self/oom_score_adj
    \\  fi; unset _hanu_adj; } 2>/dev/null || :
    \\
else
    "";

pub fn run(arena: A, io: Io, base: *const Map, shell: m.ShellSnapshot, spec: m.CommandSpec, opts: Options) !m.ToolExec {
    const pending = try capture(arena, io, base, shell, spec, opts);
    // A cancellation racing an already exited background child cannot rewrite its status.
    return if (opts.background != null) pending.tool else pending.commit(opts.cancel);
}

fn capture(arena: A, io: Io, base: *const Map, shell: m.ShellSnapshot, spec: m.CommandSpec, opts: Options) !Pending {
    if (opts.cancel.load(.acquire)) return error.Canceled;
    if (spec.timeout_s < 1 or spec.timeout_s > 86400 or std.mem.findScalar(u8, spec.command, 0) != null) return error.InvalidCommand;
    var ar = std.heap.ArenaAllocator.init(arena);
    defer ar.deinit();
    const tmp = ar.allocator();
    const bash = try program(tmp, io, base, "bash");
    const background = opts.background != null;
    const cwd = try effectiveCwd(tmp, shell, spec);
    var env = try snapshot.environment(tmp, base, shell, opts.private_env, opts.host_env, opts.worker_env);
    defer env.deinit();
    const state = if (background) null else try captureFile(io, opts.scratch);
    defer if (state) |f| f.close(io);
    if (state != null and state.?.handle <= 2) return error.InvalidCaptureDescriptor;
    try io.checkCancel();
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(pipe[0]);
    var writer: ?Io.Future(void) = null;
    defer if (writer) |*future| future.await(io);
    var write_open = true;
    defer if (write_open) Io.Threaded.closeFd(pipe[1]);
    if (pipe[0] <= 2 or pipe[1] <= 2) return error.InvalidCaptureDescriptor;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(posix.system.fcntl(pipe[0], posix.F.SETFL, nonblock)) != .SUCCESS) return error.SpawnFailed;
    const output: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    const spawn: std.process.SpawnOptions = .{
        .argv = if (background) &.{ bash, "-c", try std.mem.concat(tmp, u8, &.{ background_prelude, spec.command }), "hanu-bg" } else &.{ bash, "-c", wrapper, "hanu-bash", spec.command, try tmp.print("{d}", .{state.?.handle}), try program(tmp, io, base, "env") },
        .environ_map = &env,
        .cwd = .{ .path = cwd },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
        .inherit_files = if (background) &.{} else &.{state.?},
    };
    // Never put the display ring on a background worker's stack or in its arena.
    const sink = if (opts.background) |bg| blk: {
        bg.archive.begin();
        writer = try io.concurrent(Archive.drain, .{ &bg.archive, io, pipe[0], opts.spill, &bg.wake });
        break :blk null;
    } else blk: {
        const fg = try tmp.create(Sink);
        fg.* = .{};
        break :blk fg;
    };
    const start = now(io);
    // A pooled execution thread may have inherited a blocked SIGINT.
    var child = blk: {
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .INT);
        const old = threadMask(posix.SIG.UNBLOCK, &mask);
        defer _ = threadMask(posix.SIG.SETMASK, &old);
        break :blk try std.process.spawn(io, spawn);
    };
    Io.Threaded.closeFd(pipe[1]);
    write_open = false;
    if (opts.background) |bg| {
        bg.spawned = true;
        if (bg.on_spawn) |callback| callback.notify(callback.ptr);
        bg.endStartup(io);
    }
    // After spawn, all paths converge on exactly one wait. Don't let task cancellation interrupt the reap.
    const drained = supervise(io, child.id.?, pipe[0], start + @as(i64, spec.timeout_s) * 1000, sink, opts);
    if (std.meta.isError(drained)) signalGroup(child.id.?, .KILL, false) catch {};
    const protection = io.swapCancelProtection(.blocked);
    const term = child.wait(io);
    _ = io.swapCancelProtection(protection);
    if (opts.background) |bg| {
        bg.archive.stop.store(true, .release);
        writer.?.await(io);
        writer = null;
    }
    const ended = try term;
    if (opts.background) |bg| if (ended == .signal) {
        bg.signal = @intCast(@backingInt(ended.signal));
    };
    const flags = try drained;
    if (sink) |fg| fg.finish(opts.spill);
    var next: ?m.ShellSnapshot = null;
    if (!background and ended == .exited) {
        const len = try state.?.length(io);
        if (len != 0 and len <= 8 * 1024 * 1024) {
            const bytes = try tmp.alloc(u8, @intCast(len));
            if (try state.?.readPositionalAll(io, bytes, 0) == len) {
                next = snapshot.parse(arena, base, opts.private_env, bytes) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => null,
                };
            }
        }
    }
    // An explicit cwd is invocation-local; exports still propagate, its cwd never does.
    if (spec.cwd != null) if (next) |*s| {
        s.cwd = try arena.dupe(u8, shell.cwd);
    };
    return .{
        .tool = .{
            .call_id = opts.call_id,
            .command = spec.command,
            .description = spec.description,
            .effective_cwd = if (background) shell.cwd else try arena.dupe(u8, cwd),
            .exit_code = if (ended == .exited) ended.exited else null,
            .timed_out = flags.timed_out,
            .cancelled = flags.cancelled,
            .head_tail_output = if (background) "" else try sink.?.headTail(arena),
            .total_bytes = if (opts.background) |bg| bg.archive.progress.observed_bytes else sink.?.total,
            .spill_path = if (background or sink.?.spilled) opts.spill_path else null,
            .log_incomplete = flags.cut_short or if (opts.background) |bg| bg.archive.progress.log_incomplete else sink.?.incomplete,
            .duration_ms = @intCast(now(io) - start),
        },
        .candidate = next,
    };
}

test {
    _ = memory;
    _ = @import("exec_test.zig");
}

test "cancel after real capture: next real shell must observe old cwd and env" {
    const t = std.testing;
    const fixture = @import("exec_test.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try fixture.baseEnv(a);
    try env.put("VALUE", "old");
    var stop = Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const opts = fixture.options(tmp.dir, &w, &stop);
    const old: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    try tmp.dir.createDir(t.io, "changed", .default_dir);
    const staged = try capture(a, t.io, &env, old, .{ .command = "cd changed; export VALUE=dirty" }, opts);
    try t.expect(staged.candidate != null);
    stop.store(true, .release);
    const cancelled = staged.commit(&stop);
    try t.expect(cancelled.cancelled);
    var fresh = Cancellation.init(false);
    const next = try run(a, t.io, &env, cancelled.next_shell orelse old, .{ .command = "printf '%s:%s' \"$PWD\" \"$VALUE\"" }, fixture.options(tmp.dir, &w, &fresh));
    try t.expectEqualStrings(try a.print("{s}:old", .{old.cwd}), next.head_tail_output);
}
