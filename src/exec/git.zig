const std = @import("std");
const m = @import("hanu_model");
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const A = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub fn program(a: A, io: Io, base: *const Map, name: []const u8) ![]const u8 {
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

/// Observe the leader without releasing the PGID anchor.
pub fn exited(pid: posix.pid_t) !bool {
    const darwin = @import("builtin").os.tag == .macos;
    const Darwin = struct {
        const P_PID = 1;
        const WEXITED = 0x04;
        const WNOWAIT = 0x20;
        extern "c" fn waitid(c_int, u32, *std.c.siginfo_t, c_int) c_int;
    };
    var info: posix.siginfo_t = undefined;
    while (true) {
        if (darwin) info = std.mem.zeroes(posix.siginfo_t) else info.fields.common.first.piduid.pid = 0;
        const err = if (darwin)
            posix.errno(Darwin.waitid(Darwin.P_PID, @intCast(pid), &info, Darwin.WEXITED | Darwin.WNOWAIT | posix.W.NOHANG))
        else
            linux.errno(linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT | linux.W.NOHANG, null));
        switch (err) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.WaitObservationFailed,
        }
        if (!darwin) return info.fields.common.first.piduid.pid != 0;
        if (info.pid != 0 and info.pid != pid) return error.WaitObservationFailed;
        return info.pid != 0;
    }
}

pub fn scanEnvironment(a: A, base: *const Map) !Map {
    var env = Map.init(a);
    var it = base.iterator();
    while (it.next()) |kv| {
        if (!std.mem.startsWith(u8, kv.key_ptr.*, "GIT_")) try env.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    try env.put("LC_ALL", "C");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    return env;
}

pub const Options = struct {
    stdin: ?Io.File = null,
    stop: ?*const Io.Event = null,
    truncated: ?*bool = null,
    deadline: ?Io.Clock.Timestamp = null,
    limit: usize = 65536,
    /// Leave invalid UTF-8 to the caller.
    any_bytes: bool = false,
};

pub fn deadlineFromNow(io: Io, timeout: ?Io.Duration) Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = timeout orelse .fromSeconds(2) });
}

pub fn run(a: A, io: Io, base: *const Map, argv: []const []const u8, opts: Options) ![]const u8 {
    var child = try @import("child.zig").spawn(io, .{ .argv = argv, .environ_map = base, .stdin = if (opts.stdin) |file| .{ .file = file } else .ignore, .stdout = .pipe, .stderr = .ignore });
    defer {
        if (child.id) |pid| posix.kill(pid, .KILL) catch {};
        child.kill(io);
    }
    var storage: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(a, io, storage.toStreams(), &.{child.stdout.?});
    defer reader.deinit();
    const deadline = opts.deadline orelse deadlineFromNow(io, null);
    while (true) {
        // Future.cancel joins. Instead the turn owner signals a stop and this
        // worker checks it even when Git has not written anything to stdout.
        var until = deadline;
        if (opts.stop) |stop| {
            if (stop.isSet()) return error.Canceled;
            const poll = deadlineFromNow(io, .fromMilliseconds(20));
            if (poll.compare(.lt, deadline)) until = poll;
        }
        reader.fill(4096, .{ .deadline = until }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => if (until.compare(.lt, deadline)) continue else return err,
            else => return err,
        };
        const bytes = reader.reader(0).buffered();
        if (bytes.len <= opts.limit) continue;
        const flag = opts.truncated orelse return error.GitOutputTooLong;
        const end = std.mem.findScalarLast(u8, bytes[0..opts.limit], 0) orelse return error.InvalidGitOutput;
        flag.* = true;
        if (!opts.any_bytes and !std.unicode.utf8ValidateSlice(bytes[0..end])) return error.InvalidGitOutput;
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
    if (!opts.any_bytes and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidGitOutput;
    return bytes;
}

pub fn argvPrefix(a: A, io: Io, base: *const Map, cwd: []const u8) ![6][]const u8 {
    return .{ try program(a, io, base, "git"), "--no-optional-locks", "-C", cwd, "-c", "core.fsmonitor=false" };
}

pub fn launch(a: A, io: Io, base: *const Map, cwd: []const u8) !m.GitLaunch {
    const prefix = try argvPrefix(a, io, base, cwd);
    const opts: Options = .{ .deadline = deadlineFromNow(io, null) };
    const branch = run(a, io, base, &(prefix ++ .{ "symbolic-ref", "-q", "--short", "HEAD" }), opts) catch "";
    var result: m.GitLaunch = .{ .git_branch = std.mem.trimEnd(u8, branch, "\n") };
    // --short returns heads/main for a tag clash, but heads/main can itself be a branch.
    if (std.mem.startsWith(u8, result.git_branch, "heads/")) {
        const full = run(a, io, base, &(prefix ++ .{ "symbolic-ref", "-q", "HEAD" }), opts) catch "";
        result.git_branch = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, full, "\n"), "refs/heads/") orelse "";
    }
    const paths = run(a, io, base, &(prefix ++ .{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" }), opts) catch return result;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, paths, "\n"), '\n');
    const worktree = lines.first();
    const common = lines.next() orelse "";
    if (lines.next() != null) return result;
    result.git_worktree = worktree;
    result.git_common_dir = common;
    return result;
}

pub const State = struct {
    head: ?[]const u8 = null,
    truncated: bool = false,
    dirty: std.StringArrayHashMapUnmanaged(m.ChangedFiles.Path) = .empty,
};

pub fn state(a: A, io: Io, base: *const Map, cwd: []const u8, start: ?State) anyerror!State {
    const prefix = try argvPrefix(a, io, base, cwd);
    var result: State = .{};
    const opts: Options = .{ .truncated = &result.truncated };
    const status = try run(a, io, base, &(prefix ++ .{ "status", "--porcelain=v1", "-z", "--untracked-files=all" }), opts);
    const rev = run(a, io, base, &(prefix ++ .{ "rev-parse", "--verify", "-q", "HEAD" }), .{}) catch |err| switch (err) {
        error.GitProbeFailed => "", // unborn branch
        else => return err,
    };
    if (rev.len != 0) result.head = std.mem.trimEnd(u8, rev, "\n");
    var rows = std.mem.tokenizeScalar(u8, status, 0);
    while (rows.next()) |row| {
        if (row.len < 4 or row[2] != ' ') return error.InvalidGitOutput;
        const path = row[3..];
        const code = std.mem.trim(u8, row[0..2], " ");
        try result.dirty.put(a, path, .{ .path = path, .status = code, .preexisting = if (start) |s| s.dirty.contains(path) else false });
        if (std.mem.findAny(u8, code, "RC") != null) _ = rows.next();
    }
    const before = start orelse return result;
    const end = result.head orelse return result;
    const paths = if (before.head) |old| blk: {
        if (std.mem.eql(u8, old, end)) return result;
        break :blk try run(a, io, base, &(prefix ++ .{ "diff", "--name-only", "-z", try a.print("{s}..{s}", .{ old, end }), "--" }), opts);
    } else try run(a, io, base, &(prefix ++ .{ "ls-tree", "-r", "--name-only", "-z", end }), opts);
    var names = std.mem.tokenizeScalar(u8, paths, 0);
    while (names.next()) |path| {
        if (!result.dirty.contains(path)) try result.dirty.put(a, path, .{ .path = path, .status = "committed", .preexisting = before.dirty.contains(path) });
    }
    return result;
}
