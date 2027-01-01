//! Single-owner process group and transaction. Only commit() publishes captured state.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const m = @import("hanu_model");
const git = @import("git.zig");
const child_process = @import("child.zig");
const posix = std.posix;
const A = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const memory = @import("memory.zig");
pub const descriptors = @import("descriptors.zig");
pub const snapshot = @import("snapshot.zig");
pub const threadMask = child_process.threadMask;
pub const gitLaunch = git.launch;
pub const GitState = git.State;
pub const gitState = git.state;
pub const listPaths = @import("paths.zig").list;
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
    long_wait: if (builtin.is_test) Io.Event else void = if (builtin.is_test) .unset else {},
    cancel_ms: if (builtin.is_test) i64 else void = if (builtin.is_test) 0 else {},
    max_wait_ms: if (builtin.is_test) i64 else void = if (builtin.is_test) 0 else {},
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

pub const Boundary = struct {
    pid: posix.pid_t,
    deadline: i64,
    sink: *Sink,

    pub fn exited(b: Boundary) !bool {
        return git.exited(b.pid);
    }
};

/// The foreground supervisor lends the owner its sink and the right to probe
/// the still-pinned leader. Only the supervisor can reap, even after adoption.
pub const Transfer = struct {
    ptr: *anyopaque,
    spawned: *const fn (*anyopaque, i64) void,
    spawning: if (builtin.is_test) ?*const fn (*anyopaque) anyerror!void else void = if (builtin.is_test) null else {},
    requested: Cancellation = .init(false),
    paused: Io.Event = .unset,
    release: Io.Event = .unset,
    boundary: ?Boundary = null,
    destination: ?struct { bg: *Background, stop: *const Cancellation } = null,

    fn drain(move: *Transfer, io: Io, fd: posix.fd_t, spill: *Io.Writer) void {
        move.release.waitUncancelable(io);
        const dest = move.destination orelse return;
        dest.bg.archive.drain(io, fd, spill, &dest.bg.wake);
    }
};

pub const Options = struct {
    transfer: ?*Transfer = null,
    background: ?*Background = null,
    activity: ?*TurnDiff.Activity = null,
    /// Set once a child exists. An error while this is false proves that nothing ran.
    spawned: ?*bool = null,
    private_env: []const []const u8 = &.{},
    preview: ?Preview = null,
    scratch: Io.Dir,
    host_env: []const m.EnvEntry = &.{},
    worker_env: []const m.EnvEntry = &.{},
    /// The running program, for a PATH without `hanu`. Null links nothing.
    self_exe: ?[]const u8 = null,
    archive_max: u64 = (m.task.Policy{}).archive_max,
    spill: *Io.Writer,
    spill_path: []const u8,
    call_id: []const u8,
    cancel: *const Cancellation,

    fn task(opts: Options) ?*Background {
        if (opts.transfer) |move| if (move.destination) |dest| return dest.bg;
        return opts.background;
    }
};

// With an EXIT trap, Bash 3.2 can report zero on a fatal expansion error.
// Read BASH_COMMAND before capture. A completed eval takes the builtin exit path.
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
    \\  builtin declare +i __h_rc="$?" __h_last="$BASH_COMMAND"
    \\  builtin trap - EXIT
    \\  if [[ $__h_rc == 0 && $- == *e* ]] && (( BASH_VERSINFO[0] < 4 )); then
    \\    case $__h_last in
    \\      exit|exit\ *|\\exit|\\exit\ *|"builtin exit"*|"command exit"*) ;;
    \\      *) __h_rc=1 ;;
    \\    esac
    \\  fi
    \\  builtin export -n __h_rc __h_last
    \\  { builtin pwd -P && builtin printf "\0" && "$__h_env" -0 && builtin printf "\0HANU_END\0"; } 2>/dev/null >&"$__h_fd" || :
    \\  builtin exit "$__h_rc"
    \\' EXIT
    \\builtin eval -- "$__h_command"
    \\builtin exit "$?"
;

fn captureFile(io: Io, dir: Io.Dir) !Io.File {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    const f = try dir.createFile(io, &name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer f.close(io);
    try dir.deleteFile(io, &name);
    return f;
}

fn signalGroup(pid: posix.pid_t, sig: posix.SIG, leader_exited: bool) !void {
    std.debug.assert(pid > 1);
    posix.kill(-pid, sig) catch |err| switch (err) {
        error.ProcessNotFound => {},
        // Darwin may report EPERM when only the unreaped anchor remains (foreground or background).
        error.PermissionDenied => if (builtin.os.tag != .macos or !(leader_exited or (git.exited(pid) catch false))) return err,
        else => return err,
    };
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

const Drain = struct { timed_out: bool = false, cancelled: bool = false, cut_short: bool = false };

const initial_idle_ms = 10;

fn backoff(idle: i64) i64 {
    return @min(250, idle * 2);
}

fn supervise(io: Io, pid: posix.pid_t, fd: posix.fd_t, deadline: i64, sink: ?*Sink, opts: Options, writer: *?Io.Future(void)) !Drain {
    var polls = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN }};
    var idle: i64 = initial_idle_ms;
    var state: Drain = .{};
    var term_at: ?i64 = null;
    var kill_at: ?i64 = null;
    var exit_at: ?i64 = null;
    var preview_at: i64 = -1;
    var previewed: u64 = 0;
    var background = opts.background;
    var stop = opts.cancel;
    while (true) {
        // Even a continuously readable pipe and EOF pass through this check.
        if (opts.transfer) |move| if (!move.paused.isSet()) {
            if (exit_at != null or term_at != null) {
                // Never keep a requesting owner blocked through the signal grace period.
                move.paused.set(io);
            } else if (move.requested.load(.acquire)) {
                // Reserve the reader before publication. If unavailable, decline
                // the move without interrupting foreground capture.
                writer.* = io.concurrent(Transfer.drain, .{ move, io, fd, opts.spill }) catch {
                    move.paused.set(io);
                    continue;
                };
                move.boundary = .{ .pid = pid, .deadline = deadline, .sink = sink.? };
                move.paused.set(io);
                move.release.waitUncancelable(io);
                if (move.destination) |dest| {
                    background = dest.bg;
                    stop = dest.stop;
                }
            }
        };
        // Reset before checking the stop flag and EOF, so a concurrent wake
        // either remains pending or is already reflected in the state below.
        if (background) |bg| {
            bg.wake.reset();
            if (builtin.is_test) bg.probes += 1;
        }
        const ms = now(io);
        var next = ms + idle;
        if (exit_at == null and try git.exited(pid)) exit_at = ms;
        const task_cancel = if (io.checkCancel()) false else |_| true;
        // A dead background leader fixes its own status, not the lifetime of
        // siblings still in the PGID (even with output redirected).
        const post_exit = background != null and exit_at != null;
        const cancel = task_cancel or stop.load(.acquire);
        if (term_at == null and (post_exit or cancel or ms >= deadline)) {
            if (!post_exit) {
                state.cancelled = cancel;
                if (builtin.is_test and cancel) if (background) |bg| {
                    bg.cancel_ms = now(io);
                };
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
            const done = if (background) |bg| bg.archive.done.load(.acquire) else polls[0].fd == -1;
            if (done) break;
            next = @min(next, (kill_at orelse exit_at.?) + 150);
            if (ms - (kill_at orelse exit_at.?) >= 150) {
                state.cut_short = true;
                break;
            } // e.g. a detached holder of a write end
        }
        if (background) |bg| {
            const timeout = @max(0, next - now(io));
            if (builtin.is_test) {
                bg.max_wait_ms = @max(bg.max_wait_ms, timeout);
                if (timeout >= 200) bg.long_wait.set(io);
            }
            bg.wake.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(timeout), .clock = .awake } }) catch |err| {
                if (err == error.Timeout) idle = backoff(idle);
                continue;
            };
            idle = initial_idle_ms;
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

    fn commit(p: Pending, arena: A, cancel: *const Cancellation) !m.ToolExec {
        var result = p.tool;
        result.cancelled = result.cancelled or cancel.load(.acquire);
        if (result.cancelled or result.timed_out or result.exit_code == null) return result;
        result.next_shell = p.candidate;
        if (p.candidate == null) {
            const text = result.head_tail_output;
            // Only the wrapper's preflight failure predates eval. A command
            // can also exit 126 after replacing the trap.
            if (result.exit_code == 126 and std.mem.eql(u8, text, "NoExecutable: env -0 required\n")) return result;
            const newline = if (text.len == 0 or text[text.len - 1] == '\n') "" else "\n";
            result.head_tail_output = try arena.print("{s}{s}[host: shell capture missing; working directory and environment changes were not saved]", .{ text, newline });
        }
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

/// Linux limits each argument, macOS the arguments and environment together.
fn argumentLimit() usize {
    return if (builtin.os.tag == .linux) 32 * std.heap.pageSize() - 1 else 1024 * 1024;
}

/// Spawn reports E2BIG as SystemResources, like a shortage of processes or memory.
fn tooLong(argv: []const []const u8, env: *const Map) bool {
    const limit = argumentLimit();
    if (builtin.os.tag == .linux) {
        for (argv) |arg| if (arg.len > limit) return true;
        return false;
    }
    // Darwin also counts one pointer per string and the padded executable path.
    var total = argv[0].len + 2 * @sizeOf(usize);
    for (argv) |arg| total += arg.len + 1 + @sizeOf(usize);
    var it = env.iterator();
    while (it.next()) |entry| total += entry.key_ptr.len + entry.value_ptr.len + 2 + @sizeOf(usize);
    return total > limit;
}

/// Tell the model why a call has no output.
pub fn launchError(arena: A, err: anyerror, spec: m.CommandSpec) ![]const u8 {
    const scope = if (builtin.os.tag == .linux) "one argument" else "the command and environment together";
    return switch (err) {
        error.CommandTooLong => arena.print("CommandTooLong: the command is {d} bytes; this system allows {d} bytes for " ++ scope ++ ". The command did not run.", .{ spec.command.len, argumentLimit() }),
        error.CwdTooLong => "CwdTooLong: the working directory path, or a name in it, is too long. The command did not run.",
        else => @errorName(err),
    };
}

pub fn run(arena: A, io: Io, base: *const Map, shell: m.ShellSnapshot, spec: m.CommandSpec, opts: Options) !m.ToolExec {
    const pending = try capture(arena, io, base, shell, spec, opts);
    // A cancellation racing an already exited background child cannot rewrite its status.
    return if (opts.task() != null) pending.tool else pending.commit(arena, opts.cancel);
}

fn runs(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// The session's own folder for the `hanu` link, whether or not it exists yet.
fn linkDir(a: A, io: Io, scratch: Io.Dir) !?[]const u8 {
    const session = scratch.realPathFileAlloc(io, ".", a) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    };
    return try Io.Dir.path.join(a, &.{ session, "bin" });
}

/// The prompt tells the model to run `hanu`, which may not be in PATH. Then link `exe` under that
/// name in `dir`. False means PATH stays as it is.
fn linkSelf(a: A, io: Io, scratch: Io.Dir, exe: []const u8, dir: []const u8, env: *const Map, cwd: []const u8) !bool {
    const path = Io.Dir.path;
    var entries = std.mem.splitScalar(u8, env.get("PATH") orelse return false, ':');
    while (entries.next()) |e| {
        if (std.mem.eql(u8, e, dir)) continue; // Its link can be stale.
        if (runs(io, try path.join(a, &.{ if (path.isAbsolute(e)) "" else cwd, e, "hanu" }))) return false;
    }
    // Linux adds this once an update has replaced the file. The new binary has the old path.
    const target = std.mem.cutSuffix(u8, exe, " (deleted)") orelse exe;
    if (std.mem.findScalar(u8, dir, ':') != null or !runs(io, target)) return false;
    // Without the link Bash still runs, only without `hanu`.
    link(io, scratch, target) catch |err| return if (err == error.Canceled) error.Canceled else false;
    return true;
}

fn link(io: Io, scratch: Io.Dir, target: []const u8) !void {
    try scratch.createDirPath(io, "bin");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const old = if (scratch.readLink(io, "bin/hanu", &buf)) |n| buf[0..n] else |_| "";
    if (!std.mem.eql(u8, old, target)) try scratch.symLinkAtomic(io, target, "bin/hanu", .{});
}

fn capture(arena: A, io: Io, base: *const Map, shell: m.ShellSnapshot, spec: m.CommandSpec, opts: Options) !Pending {
    if (opts.cancel.load(.acquire)) return error.Canceled;
    if (spec.timeout_s < 1 or spec.timeout_s > 86400 or std.mem.findScalar(u8, spec.command, 0) != null) return error.InvalidCommand;
    var ar = std.heap.ArenaAllocator.init(arena);
    defer ar.deinit();
    const tmp = ar.allocator();
    const bash = try git.program(tmp, io, base, "bash");
    const background = opts.background != null;
    const cwd = try effectiveCwd(tmp, shell, spec);
    var env = try snapshot.environment(tmp, base, shell, opts.private_env, opts.host_env, opts.worker_env);
    defer env.deinit();
    const link_dir = try linkDir(tmp, io, opts.scratch);
    if (link_dir) |dir| if (opts.self_exe) |exe| if (try linkSelf(tmp, io, opts.scratch, exe, dir, &env, cwd)) {
        try env.put("PATH", try snapshot.addFolder(tmp, env.get("PATH").?, dir));
    };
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
    const session: child_process.Session = .{
        .argv = if (background) &.{ bash, "-c", try std.mem.concat(tmp, u8, &.{ background_prelude, spec.command }), "hanu-bg" } else &.{ bash, "-c", wrapper, "hanu-bash", spec.command, try tmp.print("{d}", .{state.?.handle}), try git.program(tmp, io, base, "env") },
        .environ_map = &env,
        .cwd = cwd,
        .output = pipe[1],
        .inherit = if (state) |f| f.handle else null,
    };
    // Never put the display ring on a background worker's stack or in its arena.
    const sink = if (opts.background) |bg| blk: {
        bg.archive.begin();
        writer = try io.concurrent(Archive.drain, .{ &bg.archive, io, pipe[0], opts.spill, &bg.wake });
        break :blk null;
    } else blk: {
        const fg = try tmp.create(Sink);
        fg.* = .{ .archive_max = opts.archive_max };
        break :blk fg;
    };
    const start = now(io);
    if (builtin.is_test) if (opts.transfer) |move| {
        if (move.spawning) |probe| try probe(move.ptr);
    };
    if (opts.activity) |v| try v.enter(io);
    var child = session.spawn(tmp, io) catch |err| {
        if (opts.activity) |v| v.leave(io, false);
        return switch (err) {
            error.SystemResources => if (tooLong(session.argv, &env)) error.CommandTooLong else err,
            error.NameTooLong => error.CwdTooLong, // bash was already found at its own path
            else => err,
        };
    };
    if (opts.spawned) |flag| flag.* = true;
    Io.Threaded.closeFd(pipe[1]);
    write_open = false;
    if (opts.transfer) |move| move.spawned(move.ptr, now(io));
    if (opts.background) |bg| {
        if (bg.on_spawn) |callback| callback.notify(callback.ptr);
        bg.endStartup(io);
    }
    // After spawn, all paths converge on exactly one wait. Don't let task cancellation interrupt the reap.
    const drained = supervise(io, child.id.?, pipe[0], start + @as(i64, spec.timeout_s) * 1000, sink, opts, &writer);
    if (std.meta.isError(drained)) signalGroup(child.id.?, .KILL, false) catch {};
    const protection = io.swapCancelProtection(.blocked);
    const term = child.wait(io);
    _ = io.swapCancelProtection(protection);
    if (opts.activity) |v| v.leave(io, true);
    const task = opts.task();
    if (task) |bg| {
        bg.archive.stop.store(true, .release);
        writer.?.await(io);
        writer = null;
    }
    const ended = try term;
    if (task) |bg| if (ended == .signal) {
        bg.signal = @intCast(@backingInt(ended.signal));
    };
    const flags = try drained;
    if (task == null) sink.?.finish(opts.spill);
    const log_incomplete = flags.cut_short or if (task) |bg| bg.archive.progress.log_incomplete else sink.?.write_failed or sink.?.cut();
    var next: ?m.ShellSnapshot = null;
    if (task == null and ended == .exited) {
        const len = try state.?.length(io);
        if (len != 0 and len <= 8 * 1024 * 1024) {
            const bytes = try tmp.alloc(u8, @intCast(len));
            if (try state.?.readPositionalAll(io, bytes, 0) == len) {
                next = snapshot.parse(arena, base, opts.private_env, link_dir, bytes) catch |err| switch (err) {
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
            .effective_cwd = if (task != null) shell.cwd else try arena.dupe(u8, cwd),
            .exit_code = if (ended == .exited) ended.exited else null,
            .timed_out = flags.timed_out,
            .cancelled = flags.cancelled,
            .head_tail_output = if (task != null) "" else try sink.?.headTail(arena),
            .total_bytes = if (task) |bg| bg.archive.progress.observed_bytes else sink.?.total,
            .spill_path = if (task != null or sink.?.spilled) opts.spill_path else null,
            .log_incomplete = log_incomplete,
            .saved_bytes = if (task == null and sink.?.spilled and log_incomplete) sink.?.saved else null,
            .duration_ms = @intCast(now(io) - start),
        },
        .candidate = next,
    };
}

test {
    _ = memory;
    _ = Archive;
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
    const cancelled = try staged.commit(a, &stop);
    try t.expect(cancelled.cancelled);
    var fresh = Cancellation.init(false);
    const next = try run(a, t.io, &env, cancelled.next_shell orelse old, .{ .command = "printf '%s:%s' \"$PWD\" \"$VALUE\"" }, fixture.options(tmp.dir, &w, &fresh));
    try t.expectEqualStrings(try a.print("{s}:old", .{old.cwd}), next.head_tail_output);
}
