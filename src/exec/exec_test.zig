const std = @import("std");
const t = std.testing;
const Io = std.Io;
const posix = std.posix;
const m = @import("hanu_model");
const threadMask = @import("child.zig").threadMask;
const bash = @import("bash.zig");
const Sink = bash.Sink;
const mem = std.mem;

pub fn baseEnv(a: mem.Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    return env;
}

pub fn options(dir: Io.Dir, w: *Io.Writer, stop: *const bash.Cancellation) bash.Options {
    return .{ .scratch = dir, .call_id = "test", .spill = w, .spill_path = "artifact", .cancel = stop };
}

test "gitLaunch keeps the worktree paths but no branch on detached HEAD" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try baseEnv(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-q", "--allow-empty", "-m", "initial" },
        &.{ "git", "switch", "-q", "--detach" },
    }) |argv| {
        const result = try std.process.run(a, t.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .environ_map = &env });
        try t.expect(result.term.success());
    }
    const launch = try bash.gitLaunch(a, t.io, &env, cwd);
    try t.expectEqualStrings("", launch.git_branch);
    try t.expectEqualStrings(cwd, launch.git_worktree);
    try t.expectEqualStrings(try a.print("{s}/.git", .{cwd}), launch.git_common_dir);
}

test "a git that ignores SIGTERM and holds its output open is killed at the deadline" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "git", .data = "#!/bin/sh\ntrap '' TERM\n/bin/sleep 4\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", cwd);
    const start = Io.Clock.awake.now(t.io).toMilliseconds();
    const launch = try bash.gitLaunch(a, t.io, &env, cwd);
    const took = Io.Clock.awake.now(t.io).toMilliseconds() - start;
    try t.expectEqualStrings("", launch.git_branch);
    // The 2 s deadline, then SIGKILL and the reap; never the script's 4 s.
    try t.expect(took < 3500);
}

test "gitState distinguishes preexisting and new files in a real repository" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try baseEnv(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const init = try std.process.run(a, t.io, .{
        .argv = &.{ "git", "-C", cwd, "init", "-q" },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
    });
    try t.expect(init.term.success());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old", .data = "before" });
    const start = try bash.gitState(a, t.io, &env, cwd, null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new file", .data = "after" });
    const end = try bash.gitState(a, t.io, &env, cwd, start);
    try t.expect(end.dirty.get("old").?.preexisting);
    try t.expect(!end.dirty.get("new file").?.preexisting);
}

fn feed(s: *Sink, w: *Io.Writer, input: []const u8) void {
    var rest = input;
    while (rest.len > 0) {
        const slot = s.writable();
        const n = @min(slot.len, rest.len);
        @memcpy(slot[0..n], rest[0..n]);
        s.advance(w, n);
        rest = rest[n..];
    }
}

test "spill prefix SHA-256: first threshold, crossing chunk and rest exactly once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    var input: [92001]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @intCast('a' + i % 26);
    const file = try tmp.dir.createFile(t.io, "spill", .{});
    defer file.close(t.io);
    var w = file.writerStreaming(t.io, &.{});
    var s: Sink = .{};
    feed(&s, &w.interface, input[0..16384]);
    try t.expect(!s.spilled);
    try t.expectEqualSlices(u8, input[0..16384], try s.headTail(g));
    feed(&s, &w.interface, input[16384..25001]);
    feed(&s, &w.interface, input[25001..]);
    s.finish(&w.interface);
    const actual = try tmp.dir.readFileAlloc(t.io, "spill", g, .unlimited);
    try t.expectEqual(m.BlobHash.of(&input), m.BlobHash.of(actual));
    try t.expectEqualSlices(u8, &input, actual);
    try t.expect(s.spilled and !s.write_failed);
    try t.expectEqual(@as(usize, 48 * 1024), Sink.payload_capacity);
    const model = try s.headTail(g);
    try t.expectEqualSlices(u8, input[0..4096], model[0..4096]);
    const seam = "\n[... 75617 bytes omitted ...]\n";
    try t.expectEqualStrings(seam, model[4096..][0..seam.len]);
    try t.expectEqualSlices(u8, input[input.len - 12288 ..], model[4096 + seam.len ..]);
    const p = s.previewParts();
    const preview = try mem.concat(g, u8, &p);
    try t.expectEqualSlices(u8, input[input.len - 32768 ..], preview);
}

test "line threshold with unterminated last line; write failure still drains" {
    var lines: [200]u8 = @splat('\n');
    var output: [201]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var s: Sink = .{};
    feed(&s, &writer, &lines);
    try t.expect(!s.spilled);
    feed(&s, &writer, "x");
    s.finish(&writer);
    try t.expect(s.spilled and !s.write_failed);
    try t.expectEqualStrings(&lines, writer.buffered()[0..200]);
    const shown = try s.headTail(t.allocator);
    defer t.allocator.free(shown);
    try t.expectEqualStrings(writer.buffered(), shown);
    var fw = Io.Writer.failing;
    var failed: Sink = .{};
    for (0..400) |_| feed(&failed, &fw, &lines);
    failed.finish(&fw);
    try t.expect(failed.write_failed);
    try t.expectEqual(@as(u64, 80000), failed.total);
}

test "fuzz spill chunks around both hard thresholds" {
    try t.fuzz({}, sinkFuzz, .{});
}

fn sinkFuzz(_: void, smith: *t.Smith) !void {
    var data: [16385]u8 = undefined;
    const lf = smith.value(bool);
    const n: usize = (if (lf) @as(usize, 199) else 16383) + smith.valueRangeAtMost(u16, 0, 2);
    const bytes = data[0..n];
    @memset(bytes, if (lf) '\n' else 'x');
    var out: [16385]u8 = undefined;
    var w = Io.Writer.fixed(&out);
    var sink: Sink = .{};
    var at: usize = 0;
    while (at < n) {
        const end = @min(n, at + smith.valueRangeAtMost(u16, 1, 2048));
        feed(&sink, &w, bytes[at..end]);
        at = end;
    }
    sink.finish(&w);
    try t.expectEqual(if (lf) n > 200 else n > 16384, sink.spilled);
    try t.expectEqualSlices(u8, if (sink.spilled) bytes else "", w.buffered());
}

test "launch fingerprint ignores terminal and connection changes but compares PATH and HOME" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const terminal = [_][]const u8{ "TMUX_PANE", "SSH_TTY", "TERM", "WINDOWID", "MOSH_IP" };
    for (terminal) |key| try env.put(key, "old");
    try env.put("PATH", "/bin");
    try env.put("HOME", "/home/one");
    const hash = try bash.snapshot.fingerprint(t.allocator, &env);
    for (terminal) |key| try env.put(key, "new");
    try t.expect(hash.eql(try bash.snapshot.fingerprint(t.allocator, &env)));
    try env.put("PATH", "/usr/bin");
    try t.expect(!hash.eql(try bash.snapshot.fingerprint(t.allocator, &env)));
    try env.put("PATH", "/bin");
    try env.put("HOME", "/home/two");
    try t.expect(!hash.eql(try bash.snapshot.fingerprint(t.allocator, &env)));
}

test "capture grammar and bounded base-relative delta" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var b = std.process.Environ.Map.init(a);
    try b.put("DROP", "old");
    const s = try bash.snapshot.parse(a, &b, &.{}, null, "/dir\n\n\x00X=one\n=two\x00EMPTY=\x00SHLVL=8\x00HC_X=new\x00" ++ bash.snapshot.marker);
    try t.expectEqualStrings("/dir\n", s.cwd);
    try t.expectEqual(@as(usize, 3), s.env_delta.len);
    try t.expect(s.env_delta[0].value == null);
    try t.expectEqualStrings("", s.env_delta[1].value.?);
    try t.expectEqualStrings("one\n=two", s.env_delta[2].value.?);
    try t.expectError(error.InvalidCapture, bash.snapshot.parse(a, &b, &.{}, null, "/\n\x00" ++ bash.snapshot.marker));
    try t.expectError(error.IncompleteCapture, bash.snapshot.parse(a, &b, &.{}, null, "/\n\x00X=a\x00"));
    try t.expectError(error.InvalidCapture, bash.snapshot.parse(a, &b, &.{}, null, "/\n\x00X=a\x00X=b\x00" ++ bash.snapshot.marker));
    var large: std.ArrayList(u8) = .empty;
    try large.appendSlice(a, "/\n\x00");
    for (0..513) |i| try large.print(a, "K{d}=v\x00", .{i});
    try large.appendSlice(a, bash.snapshot.marker);
    try t.expectError(error.DeltaTooLarge, bash.snapshot.parse(a, &b, &.{}, null, large.items));
    const filtered = try bash.snapshot.parse(a, &b, &.{ "DROP", "K512" }, null, large.items);
    try t.expectEqual(512, filtered.env_delta.len);
    for (filtered.env_delta) |e| try t.expect(e.value != null and !mem.eql(u8, e.key, "K512"));
    large.clearRetainingCapacity();
    try large.appendSlice(a, "/\n\x00X=");
    try large.appendNTimes(a, 'x', 65536);
    try large.appendSlice(a, "\x00" ++ bash.snapshot.marker);
    try t.expectError(error.DeltaTooLarge, bash.snapshot.parse(a, &b, &.{}, null, large.items));
}

test "fuzz NUL environment capture" {
    try t.fuzz({}, envFuzz, .{});
}

fn envFuzz(_: void, s: *t.Smith) !void {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var b = std.process.Environ.Map.init(a);
    const n = s.valueRangeAtMost(u16, 0, 256);
    var buf: [256]u8 = undefined;
    s.bytes(buf[0..n]);
    _ = bash.snapshot.parse(a, &b, &.{}, null, buf[0..n]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
    for (buf[0..n]) |*ch| if (ch.* == 0) {
        ch.* = '=';
    };
    const framed = try mem.concat(a, u8, &.{ "/w\n\x00K=", buf[0..n], "\x00" ++ bash.snapshot.marker });
    const got = try bash.snapshot.parse(a, &b, &.{}, null, framed);
    try t.expectEqualStrings(buf[0..n], got.env_delta[0].value.?);
}

test "stripping launch credentials leaves the ordinary fingerprint and terminal exclusions intact" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    const before = try bash.snapshot.fingerprint(a, &env);
    try env.put("TERM", "xterm");
    try env.put("TMUX", "changed");
    const private = &[_][]const u8{ "PARENT", "AA", "DEFAULT_AA", "SOURCE" };
    const clean = try bash.snapshot.baseEnvironment(a, &env, private);
    try t.expectEqual(before, try bash.snapshot.fingerprint(a, &clean));
    const reserved = [_][]const u8{ "HANU_WORKER_KEY", "HANU_API_KEY_ENV", "HANU_CONTEXT_FILE", "HANU_NOTE_FILE", "HANU_TASK_OTHER", "HANU_AGENT_OTHER", "HANU_MAX_OTHER", "HANU_TIMEOUT", "HANU_HARD_LIMITS" };
    for (private.* ++ reserved) |name| try env.put(name, "fixture");
    const stripped = try bash.snapshot.baseEnvironment(a, &env, private);
    for (private.* ++ reserved) |name| try t.expect(!stripped.contains(name));
    try t.expectEqual(before, try bash.snapshot.fingerprint(a, &stripped));
}

test "foreground and background Bash get only the authorized worker credential" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    for ([_][]const u8{ "PARENT", "SOURCE", "HANU_WORKER_KEY", "HANU_API_KEY_ENV" }) |name| try env.put(name, "old");
    var sink = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    var opts = options(tmp.dir, &sink, &stop);
    opts.private_env = &.{ "PARENT", "SOURCE" };
    opts.worker_env = &.{ .{ .key = "HANU_API_KEY_ENV", .value = "HANU_WORKER_KEY" }, .{ .key = "HANU_WORKER_KEY", .value = "distinct" } };
    var bg: bash.Background = .{};
    for ([_]?*bash.Background{ null, &bg }) |mode| {
        opts.background = mode;
        const result = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{ .command = "[[ -z ${PARENT+x}${SOURCE+x} && $HANU_API_KEY_ENV == HANU_WORKER_KEY && $HANU_WORKER_KEY == distinct ]]", .timeout_s = 5 }, opts);
        try t.expectEqual(@as(?u8, 0), result.exit_code);
    }
}

test "only Bash drops startup hooks from the launch environment" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const hooks = [_][]const u8{ "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "BASH_FUNC_example%%" };
    for (hooks) |name| try env.put(name, "fixture");
    const base = try bash.snapshot.baseEnvironment(a, &env, &.{});
    const child = try bash.snapshot.environment(a, &base, .{ .cwd = "/" }, &.{}, &.{}, &.{});
    for (hooks) |name| {
        try t.expectEqualStrings("fixture", base.get(name).?);
        try t.expect(!child.contains(name));
    }
}

test "Bash gets the agent sockets but no GPG_TTY, whatever the launch environment or an old snapshot says" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    try env.put("GPG_TTY", "/dev/launch");
    try env.put("SSH_AUTH_SOCK", "/agent");
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const old: m.ShellSnapshot = .{ .cwd = "/", .env_delta = &.{ .{ .key = "GPG_TTY", .value = "/dev/old" }, .{ .key = "KEPT", .value = "yes" } } };
    const r = try bash.run(a, t.io, &env, old, .{ .command = "echo \"${GPG_TTY-unset} $SSH_AUTH_SOCK $KEPT\"; export GPG_TTY=/dev/new" }, options(tmp.dir, &w, &stop));
    try t.expectEqualStrings("unset /agent yes\n", r.head_tail_output);
    try t.expectEqualDeep(old.env_delta[1..], r.next_shell.?.env_delta);
    const unset: m.ShellSnapshot = .{ .cwd = "/", .env_delta = &.{.{ .key = "GPG_TTY", .value = null }} };
    try t.expect(!(try bash.snapshot.environment(a, &env, unset, &.{}, &.{}, &.{})).contains("GPG_TTY"));
}

test "replay and capture discard reserved credentials without accepting arbitrary HANU_ deltas" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = std.process.Environ.Map.init(a);
    const private = &[_][]const u8{"PARENT"};
    const shell: m.ShellSnapshot = .{ .cwd = "/", .env_delta = &.{
        .{ .key = "HANU_WORKER_KEY", .value = "old" },
        .{ .key = "PARENT", .value = "old" },
        .{ .key = "KEPT", .value = "yes" },
    } };
    const replay = try bash.snapshot.environment(a, &base, shell, private, &.{}, &.{});
    try t.expect(!replay.contains("HANU_WORKER_KEY") and !replay.contains("PARENT"));
    try t.expectEqualStrings("yes", replay.get("KEPT").?);
    const parsed = try bash.snapshot.parse(a, &base, private, null, "/\n\x00HANU_WORKER_KEY=old\x00PARENT=old\x00KEPT=yes\x00" ++ bash.snapshot.marker);
    try t.expectEqualDeep(shell.env_delta[2..], parsed.env_delta);
    const invalid: m.ShellSnapshot = .{ .cwd = "/", .env_delta = &.{.{ .key = "HANU_OTHER", .value = "old" }} };
    try t.expectError(error.ReservedEnvironmentKey, bash.snapshot.environment(a, &base, invalid, private, &.{}, &.{}));
}

test "history cannot restore a worker key, its source or the parent; trusted host values survive" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    try env.put("HANU_AGENT_STALE", "stale");
    var sink = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    var opts = options(tmp.dir, &sink, &stop);
    opts.private_env = &.{ "SOURCE", "PARENT" };
    opts.host_env = &.{ .{ .key = "HANU_CONTEXT_FILE", .value = "draft" }, .{ .key = "HANU_TASK_STATE", .value = "state" }, .{ .key = "HANU_NOTE_FILE", .value = "note" } };
    const result = try bash.run(a, t.io, &env, .{ .cwd = "/", .env_delta = &.{
        .{ .key = "HANU_WORKER_KEY", .value = "old" },
        .{ .key = "SOURCE", .value = "old" },
        .{ .key = "PARENT", .value = "old" },
        .{ .key = "HANU_TASK_STATE", .value = "old" },
    } }, .{ .command = "[[ -z ${HANU_WORKER_KEY+x}${SOURCE+x}${PARENT+x}${HANU_AGENT_STALE+x} && $HANU_CONTEXT_FILE:$HANU_TASK_STATE:$HANU_NOTE_FILE == draft:state:note ]] || exit 1; export SOURCE=x PARENT=x", .timeout_s = 5 }, opts);
    try t.expectEqual(@as(?u8, 0), result.exit_code);
    for (result.next_shell.?.env_delta) |entry| try t.expect(!std.mem.eql(u8, entry.key, "SOURCE") and !std.mem.eql(u8, entry.key, "PARENT"));
}

const missing_capture = "[host: shell capture missing; working directory and environment changes were not saved]";

/// A session folder and a binary that is not called `hanu`, with no `hanu` in PATH.
const Renamed = struct {
    tmp: t.TmpDir,
    root: []const u8,
    base: std.process.Environ.Map,
    self_exe: []const u8,
    sink: Io.Writer = .fixed(&.{}),
    stop: bash.Cancellation = .init(false),

    fn init(a: mem.Allocator) !Renamed {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        for ([_][]const u8{ "session", "first/hanu", "last", "own" }) |dir| try tmp.dir.createDirPath(t.io, dir);
        try script(tmp.dir, "renamed.bin", "echo \"renamed $1\"");
        // Neither a folder nor a file without the execute bit is a command.
        try tmp.dir.writeFile(t.io, .{ .sub_path = "last/hanu", .data = "" });
        var path: std.ArrayList(u8) = .empty;
        try path.print(a, "{s}/first:", .{root});
        var it = mem.splitScalar(u8, t.environ.getPosix("PATH") orelse return error.NoPath, ':');
        while (it.next()) |dir| {
            Io.Dir.cwd().access(t.io, try a.print("{s}/hanu", .{dir}), .{}) catch try path.print(a, "{s}:", .{dir});
        }
        try path.print(a, "{s}/last", .{root});
        var base = std.process.Environ.Map.init(a);
        try base.put("PATH", path.items);
        return .{ .tmp = tmp, .root = root, .base = base, .self_exe = try a.print("{s}/renamed.bin", .{root}) };
    }

    fn deinit(r: *Renamed) void {
        r.tmp.cleanup();
    }

    fn script(dir: Io.Dir, name: []const u8, body: []const u8) !void {
        var buf: [256]u8 = undefined;
        const data = try std.fmt.bufPrint(&buf, "#!/bin/sh\n{s}\n", .{body});
        try dir.writeFile(t.io, .{ .sub_path = name, .data = data, .flags = .{ .permissions = .fromMode(0o755) } });
    }

    fn run(r: *Renamed, a: mem.Allocator, shell: m.ShellSnapshot, command: []const u8, background: ?*bash.Background) !m.ToolExec {
        const scratch = try r.tmp.dir.openDir(t.io, "session", .{});
        defer scratch.close(t.io);
        var opts = options(scratch, &r.sink, &r.stop);
        opts.background = background;
        opts.self_exe = r.self_exe;
        return bash.run(a, t.io, &r.base, shell, .{ .command = command, .timeout_s = 20 }, opts);
    }
};

fn storedPath(shell: m.ShellSnapshot) ?[]const u8 {
    for (shell.env_delta) |e| if (mem.eql(u8, e.key, "PATH")) return e.value;
    return null;
}

test "Bash, a child program and a background task find the running binary as hanu" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try Renamed.init(a);
    defer r.deinit();
    const at: m.ShellSnapshot = .{ .cwd = r.root };
    // macOS has no timeout.
    const both = "hanu one; command -v timeout >/dev/null || timeout() { shift; env \"$@\"; }; timeout 9 hanu two";
    const first = try r.run(a, at, both, null);
    try t.expectEqualStrings("renamed one\nrenamed two\n", first.head_tail_output);
    try t.expectEqual(null, storedPath(first.next_shell.?));
    var bg: bash.Background = .{};
    try t.expectEqual(@as(?u8, 0), (try r.run(a, at, "[[ $(hanu three) == 'renamed three' ]]", &bg)).exit_code);
}

test "a stale hanu link follows the binary that runs now" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try Renamed.init(a);
    defer r.deinit();
    const at: m.ShellSnapshot = .{ .cwd = r.root };
    try t.expectEqualStrings("renamed old\n", (try r.run(a, at, "hanu old", null)).head_tail_output);
    try r.tmp.dir.deleteFile(t.io, "renamed.bin");
    try Renamed.script(r.tmp.dir, "moved.bin", "echo \"moved $1\"");
    // Linux reports the path like this after an update.
    r.self_exe = try a.print("{s}/moved.bin (deleted)", .{r.root});
    try t.expectEqualStrings("moved new\n", (try r.run(a, at, "hanu new", null)).head_tail_output);
    // The link still runs, but it is not the user's `hanu`, even if its folder is in PATH.
    try Renamed.script(r.tmp.dir, "third.bin", "echo \"third $1\"");
    r.self_exe = try a.print("{s}/third.bin", .{r.root});
    const path = try a.print("{s}/session/bin:{s}", .{ r.root, r.base.get("PATH").? });
    const linked: m.ShellSnapshot = .{ .cwd = r.root, .env_delta = &.{.{ .key = "PATH", .value = path }} };
    try t.expectEqualStrings("third new\n", (try r.run(a, linked, "hanu new", null)).head_tail_output);
}

test "a hanu in PATH is used and that PATH is left alone" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try Renamed.init(a);
    defer r.deinit();
    try Renamed.script(r.tmp.dir, "own/hanu", "echo own");
    const command = "hanu; printf %s \"$PATH\"";
    for ([_][]const u8{ "own", try a.print("{s}/own", .{r.root}) }) |dir| {
        const path = try a.print("{s}:{s}", .{ r.base.get("PATH").?, dir });
        const shell: m.ShellSnapshot = .{ .cwd = r.root, .env_delta = &.{.{ .key = "PATH", .value = path }} };
        const got = try r.run(a, shell, command, null);
        try t.expectEqualStrings(try a.print("own\n{s}", .{path}), got.head_tail_output);
    }
}

test "a saved PATH put back while PATH has its own hanu is stored without the link folder" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try Renamed.init(a);
    defer r.deinit();
    try Renamed.script(r.tmp.dir, "own/hanu", "echo own");
    const saved = try r.run(a, .{ .cwd = r.root }, "export SAVED=$PATH", null);
    const own = try r.run(a, saved.next_shell.?, try a.print("export PATH={s}/own:$PATH", .{r.root}), null);
    const back = try r.run(a, own.next_shell.?, "hanu; [[ $SAVED == */session/bin:* ]] && export PATH=$SAVED", null);
    try t.expectEqualStrings("own\n", back.head_tail_output);
    try t.expectEqual(@as(?u8, 0), back.exit_code);
    try t.expectEqual(null, storedPath(back.next_shell.?));
    try t.expectEqualStrings("renamed again\n", (try r.run(a, back.next_shell.?, "hanu again", null)).head_tail_output);
}

test "the stored PATH is the user's edit without the link folder" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try Renamed.init(a);
    defer r.deinit();
    const path = r.base.get("PATH").?;
    for ([_]struct { []const u8, []const u8 }{
        .{ "${PATH%:*}", path[0..mem.findScalarLast(u8, path, ':').?] },
        .{ "${PATH#*:}", path[mem.findScalar(u8, path, ':').? + 1 ..] },
        .{ "/opt/x:$PATH", try a.print("/opt/x:{s}", .{path}) },
        .{ "$PATH:/opt/y", try a.print("{s}:/opt/y", .{path}) },
    }) |case| {
        const edited = try r.run(a, .{ .cwd = r.root }, try a.print("export PATH={s}", .{case[0]}), null);
        try t.expectEqualStrings(case[1], storedPath(edited.next_shell.?).?);
        const next = try r.run(a, edited.next_shell.?, "hanu again", null);
        try t.expectEqualStrings("renamed again\n", next.head_tail_output);
        try t.expectEqualStrings(case[1], storedPath(next.next_shell.?).?);
    }
    // Only PATH is cleaned. A copy under another name keeps the folder, and can be put back.
    const saved = try r.run(a, .{ .cwd = r.root }, "export SAVED=$PATH", null);
    const back = try r.run(a, saved.next_shell.?, "[[ $SAVED == */session/bin:* ]] && export PATH=$SAVED", null);
    try t.expectEqual(@as(?u8, 0), back.exit_code);
    try t.expectEqual(null, storedPath(back.next_shell.?));
}

test "two real shells: cwd, venv, env-0, unset, no startup hook, nonzero normal exit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    try env.put("DROP", "base");
    try env.put("HC_TEST", "hc");
    try env.put("REX_TEST", "rex");
    try env.put("HANU_OVERRIDE", "wrong");
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.createDirPath(t.io, "sub\n/.venv/bin");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "hook", .data = "echo bad-hook; export HOOK_RAN=1" });
    try env.put("BASH_ENV", try tmp.dir.realPathFileAlloc(t.io, "hook", a));
    var sink = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    var opts = options(tmp.dir, &sink, &stop);
    opts.host_env = &.{.{ .key = "HANU_OVERRIDE", .value = "host" }};
    const first = try bash.run(a, t.io, &env, .{ .cwd = cwd }, .{ .command = "cd $'sub\\n'; export PATH=\"$PWD/.venv/bin:$PATH\" X=$'one\\ntwo=three' EMPTY=; unset DROP; printf first; exit 7" }, opts);
    try t.expectEqual(@as(?u8, 7), first.exit_code);
    try t.expectEqualStrings("first", first.head_tail_output);
    const shell = first.next_shell orelse return error.MissingSnapshot;
    try t.expectEqualStrings(try a.print("{s}/sub\n", .{cwd}), shell.cwd);
    const second = try bash.run(a, t.io, &env, shell, .{ .command = "[[ $PATH == \"$PWD/.venv/bin:\"* && $X == $'one\\ntwo=three' && ${EMPTY+x} == x && -z $EMPTY && -z ${DROP+x} && -z ${HOOK_RAN+x} && $HC_TEST == hc && $REX_TEST == rex && $HANU_OVERRIDE == host ]] && printf OK" }, opts);
    try t.expectEqual(@as(?u8, 0), second.exit_code);
    try t.expectEqualStrings("OK", second.head_tail_output);
    try t.expect(env.contains("DROP"));
    const local = try bash.run(a, t.io, &env, shell, .{ .command = "cd /; export SAVED=y", .cwd = cwd }, opts);
    try t.expectEqualStrings(shell.cwd, local.next_shell.?.cwd);
    for ([_][]const u8{ "export DIRTY=1; exec true", "trap ':' EXIT; export DIRTY=1; exit 9", "trap ':' EXIT; export DIRTY=1" }) |cmd| {
        const r = try bash.run(a, t.io, &env, shell, .{ .command = cmd }, opts);
        try t.expect(r.next_shell == null);
        try t.expectEqualStrings(missing_capture, r.head_tail_output);
    }
    const own = try bash.run(a, t.io, &env, shell, .{ .command = "trap 'printf cleanup' EXIT; cd /usr; export HX=1" }, opts);
    try t.expectEqual(@as(?u8, 0), own.exit_code);
    try t.expect(own.next_shell == null);
    try t.expectEqualStrings("cleanup\n" ++ missing_capture, own.head_tail_output);
    try t.expectEqual(7, own.total_bytes);
    const errexit = try bash.run(a, t.io, &env, shell, .{ .command = "set -e; export SAVED=yes; false; echo never" }, opts);
    try t.expectEqual(@as(?u8, 1), errexit.exit_code);
    try t.expect(errexit.next_shell != null);
    try t.expectEqualStrings("", errexit.head_tail_output);
    try t.expectError(error.FileNotFound, bash.run(a, t.io, &env, shell, .{ .command = "true", .cwd = "missing" }, opts));
}

test "env lacking -0 fails explicitly before eval, without forwarding probe output" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try env.put("PATH", try a.print("{s}:{s}", .{ cwd, env.get("PATH").? }));
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    for ([_][]const u8{ "printf 'HANU_PROBE=1\\0'; exit 1", "exit 0", "echo HANU_PROBE=1" }) |script| {
        try tmp.dir.writeFile(t.io, .{
            .sub_path = "env",
            .flags = .{ .permissions = .fromMode(0o700) },
            .data = try a.print("#!/bin/sh\necho probe-error >&2\n{s}\n", .{script}),
        });
        const r = try bash.run(a, t.io, &env, .{ .cwd = cwd }, .{ .command = "echo ran > marker" }, options(tmp.dir, &w, &stop));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "marker", .{}));
        try t.expectEqual(.failed, r.state());
        try t.expectEqual(@as(?u8, 126), r.exit_code);
        try t.expectEqualStrings("NoExecutable: env -0 required\n", r.head_tail_output);
        try t.expect(r.next_shell == null);
    }
}

test "Git children receive HUP, INT, QUIT and TERM even on a blocked worker" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const git = @import("git.zig");
    var mask = posix.sigemptyset();
    const signals = [_]posix.SIG{ .HUP, .INT, .QUIT, .TERM };
    for (signals) |sig| posix.sigaddset(&mask, sig);
    const old = threadMask(posix.SIG.BLOCK, &mask);
    defer _ = threadMask(posix.SIG.SETMASK, &old);
    for (signals) |sig| {
        var prior: posix.Sigaction = undefined;
        posix.sigaction(sig, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, &prior);
        defer posix.sigaction(sig, &prior, null);
        const script = try a.print("trap 'printf caught; exit' {0t}; kill -s {0t} $$; :", .{sig});
        const out = try git.run(a, t.io, &env, &.{ "/bin/sh", "-c", script }, .{});
        try t.expectEqualStrings("caught", out);
        var current: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &current);
        try t.expectEqual(posix.SIG.IGN, current.handler.handler);
        const now = threadMask(posix.SIG.BLOCK, &posix.sigemptyset());
        try t.expect(posix.sigismember(&now, sig));
    }
}

test "spawn unblocks SIGINT in Bash and restores a blocked caller on success and error" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const opts = options(tmp.dir, &w, &stop);
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const old = threadMask(posix.SIG.BLOCK, &mask);
    defer _ = threadMask(posix.SIG.SETMASK, &old);
    // Bash cannot trap INT if it was ignored on entry, even when unblocked.
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.INT, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, &previous);
    defer posix.sigaction(.INT, &previous, null);
    const r = try bash.run(a, t.io, &env, shell, .{ .command = "trap 'printf unblocked; exit 0' INT; kill -s INT \"$$\"; exit 1" }, opts);
    try t.expectEqualStrings("unblocked", r.head_tail_output);
    try t.expectEqual(@as(?u8, 0), r.exit_code);
    var current: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &current);
    try t.expect(posix.sigismember(&current, .INT));
    try t.expectError(error.FileNotFound, bash.run(a, t.io, &env, shell, .{ .command = "true", .cwd = "missing" }, opts));
    posix.sigprocmask(posix.SIG.BLOCK, null, &current);
    try t.expect(posix.sigismember(&current, .INT));
}

test "spawn from a thread with SIGINT blocked leaves other threads' masks alone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    // Headless waits for INT on this thread while a pool thread, created with INT blocked, runs Bash.
    const old = threadMask(posix.SIG.UNBLOCK, &mask);
    defer _ = threadMask(posix.SIG.SETMASK, &old);
    const Pool = struct {
        fn run(ar_: std.mem.Allocator, env_: *const std.process.Environ.Map, shell_: m.ShellSnapshot, opts: bash.Options, mask_: *const posix.sigset_t, out: *anyerror!m.ToolExec) void {
            _ = threadMask(posix.SIG.BLOCK, mask_);
            out.* = bash.run(ar_, t.io, env_, shell_, .{ .command = "true" }, opts);
        }
    };
    var result: anyerror!m.ToolExec = error.NotRun;
    const thread = try std.Thread.spawn(.{}, Pool.run, .{ a, &env, shell, options(tmp.dir, &w, &stop), &mask, &result });
    thread.join();
    try t.expectEqual(@as(?u8, 0), (try result).exit_code);
    const current = threadMask(posix.SIG.BLOCK, &posix.sigemptyset());
    try t.expect(!posix.sigismember(&current, .INT));
}

test "EXIT alone captures normal failure with set -au; trap removal and closed FD never publish" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const opts = options(tmp.dir, &w, &stop);
    const explicit = try bash.run(a, t.io, &env, shell, .{ .command = "set -euo pipefail; export USER_EXIT=yes; exit 126" }, opts);
    try t.expectEqual(@as(?u8, 126), explicit.exit_code);
    try t.expectEqualStrings("", explicit.head_tail_output);
    const check = try bash.run(a, t.io, &env, explicit.next_shell.?, .{ .command = "printf %s \"$USER_EXIT\"" }, opts);
    try t.expectEqualStrings("yes", check.head_tail_output);
    const overridden = try bash.run(a, t.io, &env, shell, .{ .command = "trap - EXIT; exit 126" }, opts);
    try t.expectEqualStrings(missing_capture, overridden.head_tail_output);
    const first = try bash.run(a, t.io, &env, shell, .{ .command = "set -au; KEEP=$'a=1\\nb'; false" }, opts);
    try t.expectEqual(@as(?u8, 1), first.exit_code);
    try t.expectEqualStrings("", first.head_tail_output);
    const next = try bash.run(a, t.io, &env, first.next_shell.?, .{ .command = "printf %s \"$KEEP\"" }, opts);
    try t.expectEqualStrings("a=1\nb", next.head_tail_output);
    for ([_][]const u8{ "trap - EXIT; export DIRTY=x; false", "eval \"exec $__h_fd>&-\"; export DIRTY=x; false" }) |cmd| {
        const result = try bash.run(a, t.io, &env, shell, .{ .command = cmd }, opts);
        try t.expect(result.next_shell == null);
        try t.expectEqual(@as(?u8, 1), result.exit_code);
        try t.expectEqualStrings(missing_capture, result.head_tail_output);
    }
}

fn parsePid(text: []const u8) !posix.pid_t {
    const pid = try std.fmt.parseUnsigned(posix.pid_t, mem.trimEnd(u8, text, "\n"), 10);
    try t.expect(pid > 1);
    return pid;
}

/// A subreaper may collect an orphan late or never, so a zombie counts as gone.
fn running(id: posix.pid_t) !bool {
    var proc = try Io.Dir.openDirAbsolute(t.io, "/proc", .{ .iterate = true });
    defer proc.close(t.io);
    var it = proc.iterate();
    while (try it.next(t.io)) |entry| {
        const pid = std.fmt.parseInt(posix.pid_t, entry.name, 10) catch continue;
        var path: [32]u8 = undefined;
        var buf: [1024]u8 = undefined;
        const stat = proc.readFile(t.io, try std.fmt.bufPrint(&path, "{d}/stat", .{pid}), &buf) catch continue;
        // The name may hold spaces and parentheses: state, parent and group follow the last one.
        var fields = mem.tokenizeScalar(u8, stat[(mem.findScalarLast(u8, stat, ')') orelse continue) + 1 ..], ' ');
        const state = fields.next().?;
        _ = fields.next();
        const group = try std.fmt.parseInt(posix.pid_t, fields.next().?, 10);
        if ((pid == id or group == -id) and state[0] != 'Z' and state[0] != 'X') return true;
    }
    return false;
}

fn expectGone(id: posix.pid_t) !void {
    for (0..100) |_| {
        posix.kill(id, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        if (posix.SIG == std.os.linux.SIG and !try running(id)) return;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillAlive;
}

test "timeout escalates TERM-resistant leader to group KILL and reaps it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var w = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    const r = try bash.run(a, t.io, &env, .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) }, .{ .command = "trap '' TERM; sleep 30 & echo \"$$ $!\" > pids; exec sleep 30", .timeout_s = 1 }, options(tmp.dir, &w, &stop));
    try t.expect(r.timed_out and !r.cancelled and r.next_shell == null and r.exit_code == null);
    try t.expect(r.duration_ms >= 2950 and r.duration_ms < 10000);
    const pids = mem.cutScalar(u8, try tmp.dir.readFileAlloc(t.io, "pids", a, .limited(128)), ' ') orelse return error.MissingPid;
    const pid = try parsePid(pids[0]);
    try expectGone(pid);
    try expectGone(try parsePid(pids[1]));
    try expectGone(-pid);
}

fn sessionOf(pid: posix.pid_t) posix.pid_t {
    const linux = std.os.linux;
    const Darwin = struct {
        extern "c" fn getsid(posix.pid_t) posix.pid_t;
    };
    return if (posix.SIG == linux.SIG) @intCast(linux.getsid(pid)) else Darwin.getsid(pid);
}

/// Stops the child of the next fork in `thread` before it runs, sends it TERM and lets both go.
fn termAfterFork(thread: posix.pid_t, ready: posix.fd_t) noreturn {
    const linux = std.os.linux;
    const P = linux.PTRACE;
    if (linux.errno(linux.ptrace(P.SEIZE, thread, 0, P.O.TRACEFORK, 0)) != .SUCCESS) linux.exit(1);
    _ = linux.write(ready, "!", 1);
    var left: u8 = 2;
    while (left != 0) {
        var status: i32 = undefined;
        const got = linux.wait4(-1, &status, 0x40000000, null); // __WALL
        if (linux.errno(got) != .SUCCESS) linux.exit(1);
        const pid: posix.pid_t = @intCast(got);
        if (pid == thread and status >> 16 != P.EVENT.FORK) {
            _ = linux.ptrace(P.CONT, pid, 0, @intCast(status >> 8 & 0xff), 0);
            continue;
        }
        if (pid != thread) _ = linux.kill(pid, .TERM);
        _ = linux.ptrace(P.DETACH, pid, 0, 0, 0);
        left -= 1;
    }
    linux.exit(0);
}

test "a signal between fork and exec ends the call before the command runs" {
    const linux = std.os.linux;
    if (posix.SIG != linux.SIG) return error.SkipZigTest;
    // Hanu catches TERM too. An inherited handler must not consume it in the child.
    const Handler = struct {
        fn caught(_: posix.SIG) callconv(.c) void {}
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.TERM, &.{ .handler = .{ .handler = Handler.caught }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, &previous);
    defer posix.sigaction(.TERM, &previous, null);
    // Yama lets a process be traced by its child only on request.
    _ = linux.prctl(@backingInt(linux.PR.SET_PTRACER), linux.PR.SET_PTRACER_ANY, 0, 0, 0);
    defer _ = linux.prctl(@backingInt(linux.PR.SET_PTRACER), 0, 0, 0, 0);
    const ready = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(ready[0]);
    const thread = linux.gettid();
    const forked = linux.fork();
    if (forked == 0) termAfterFork(thread, ready[1]);
    Io.Threaded.closeFd(ready[1]);
    try t.expectEqual(.SUCCESS, linux.errno(forked));
    const tracer: posix.pid_t = @intCast(forked);
    defer {
        _ = linux.kill(tracer, .KILL);
        var status: i32 = undefined;
        _ = linux.wait4(tracer, &status, 0, null);
    }
    var go: [1]u8 = undefined;
    if (try posix.read(ready[0], &go) == 0) return error.SkipZigTest; // ptrace is not allowed here

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const r = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{ .command = "echo ran" }, options(tmp.dir, &w, &stop));
    try t.expectEqualStrings("", r.head_tail_output);
    try t.expect(r.exit_code == null and !r.timed_out and !r.cancelled);
    // The caller has its own mask back.
    var mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &mask);
    try t.expect(!posix.sigismember(&mask, .TERM));
}

test "a launch error keeps its name and leaves no child" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const opts = options(tmp.dir, &w, &stop);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "" });
    const long: [300]u8 = @splat('n');
    const command = try a.alloc(u8, 2 << 20);
    @memset(command, ' ');
    try t.expectError(error.FileNotFound, bash.run(a, t.io, &env, shell, .{ .command = "true", .cwd = "missing" }, opts));
    try t.expectError(error.NotDir, bash.run(a, t.io, &env, shell, .{ .command = "true", .cwd = "file" }, opts));
    try t.expectError(error.CwdTooLong, bash.run(a, t.io, &env, shell, .{ .command = "true", .cwd = &long }, opts));
    try t.expectError(error.CommandTooLong, bash.run(a, t.io, &env, shell, .{ .command = command }, opts));
    // A directory passes the executable check, then exec refuses it.
    try tmp.dir.createDir(t.io, "bash", .default_dir);
    try env.put("PATH", try a.print("{s}:{s}", .{ shell.cwd, env.get("PATH").? }));
    try t.expectError(error.AccessDenied, bash.run(a, t.io, &env, shell, .{ .command = "true" }, opts));
    // Darwin reaps the failed child itself, but a moment later, so wait for it.
    var status: i32 = undefined;
    try t.expectEqual(.CHILD, posix.errno(posix.system.waitpid(-1, &status, 0)));
}

test "calls started together keep their own output and state, and inherit no other file" {
    // Without close_range only files opened with CLOEXEC stay out of the child.
    const linux = std.os.linux;
    const last = std.math.maxInt(i32);
    const closes = posix.SIG != linux.SIG or linux.errno(linux.close_range(last, last, .{ .UNSHARE = false, .CLOEXEC = true })) == .SUCCESS;
    const other = try posix.openat(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = !closes }, 0);
    defer Io.Threaded.closeFd(other);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var stop = bash.Cancellation.init(false);
    var ars: [8]std.heap.ArenaAllocator = @splat(.init(t.allocator));
    defer for (&ars) |*ar| ar.deinit();
    var ws: [8]Io.Writer = @splat(.fixed(&.{}));
    var envs: [8]std.process.Environ.Map = undefined;
    var calls: [8]Io.Future(@typeInfo(@TypeOf(bash.run)).@"fn".return_type.?) = undefined;
    var started: usize = 0;
    defer for (calls[0..started]) |*call| {
        _ = call.await(t.io) catch {};
    };
    for (&calls, &ars, &ws, &envs, 0..) |*call, *ar, *w, *env, i| {
        const a = ar.allocator();
        env.* = try baseEnv(a);
        const command = try a.print("export N={d}; [[ ! -e /dev/fd/{d} ]] && echo \"call $N\"", .{ i, other });
        call.* = try t.io.concurrent(bash.run, .{ a, t.io, env, m.ShellSnapshot{ .cwd = "/" }, m.CommandSpec{ .command = command }, options(tmp.dir, w, &stop) });
        started += 1;
    }
    for (&calls, &ars, 0..) |*call, *ar, i| {
        const r = try call.await(t.io);
        try t.expectEqualStrings(try ar.allocator().print("call {d}\n", .{i}), r.head_tail_output);
        try t.expectEqualStrings(try ar.allocator().print("{d}", .{i}), r.next_shell.?.env_delta[0].value.?);
    }
}

test "cancel busy group: both PIDs and the process group disappear" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var w = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const args = .{ a, t.io, &env, m.ShellSnapshot{ .cwd = cwd }, m.CommandSpec{ .command = "sleep 30 & p=$!; trap 'wait \"$p\"; exit 23' TERM; echo \"$$ $p\" > pids; wait \"$p\"", .timeout_s = 15 }, options(tmp.dir, &w, &stop) };
    var f = try t.io.concurrent(bash.run, args);
    defer {
        stop.store(true, .release);
        _ = f.await(t.io) catch {};
    }
    var buf: [128]u8 = undefined;
    var ids: []const u8 = "";
    for (0..500) |_| {
        ids = tmp.dir.readFile(t.io, "pids", &buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (mem.endsWith(u8, ids, "\n")) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NotReady;
    const pair = mem.cutScalar(u8, ids, ' ') orelse return error.MissingPid;
    const leader = try parsePid(pair[0]);
    const child = try parsePid(pair[1]);
    try posix.kill(-leader, @fromBackingInt(0));
    try posix.kill(child, @fromBackingInt(0));
    // A session of its own has no controlling terminal.
    try t.expectEqual(leader, sessionOf(leader));
    try t.expectEqual(leader, sessionOf(child));
    stop.store(true, .release);
    const r = try f.await(t.io);
    try t.expect(r.cancelled and !r.timed_out and r.next_shell == null);
    try expectGone(leader);
    try expectGone(child);
    try expectGone(-leader);
}

test "inherited output descriptors cannot keep a finished shell waiting for EOF" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var w = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    const r = try bash.run(a, t.io, &env, .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) }, .{ .command = "sleep 1 & printf ended" }, options(tmp.dir, &w, &stop));
    try t.expect(r.log_incomplete and !r.timed_out and r.duration_ms < 900);
    try t.expectEqualStrings("ended", r.head_tail_output);
}

test "the longest command Linux accepts runs; one more byte proves that nothing started" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = "/" };
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    var spawned = false;
    var opts = options(tmp.dir, &w, &stop);
    opts.spawned = &spawned;
    const command = try a.alloc(u8, 32 * std.heap.pageSize());
    @memset(command, 'x');
    command[0..2].* = ": ".*;
    try t.expectError(error.CommandTooLong, bash.run(a, t.io, &env, shell, .{ .command = command }, opts));
    try t.expect(!spawned);
    command[1..3].* = ": ".*;
    const r = try bash.run(a, t.io, &env, shell, .{ .command = command[1..] }, opts);
    try t.expect(spawned and r.exit_code == 0);
}

test "foreground archive_max keeps the prefix, drains to exit and reports only discarded bytes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    var stop = bash.Cancellation.init(false);
    for ([_]u64{ 3, 200003 }) |limit| {
        var writer = Io.Writer.Allocating.init(a);
        var opts = options(tmp.dir, &writer.writer, &stop);
        opts.archive_max = limit;
        const r = try bash.run(a, t.io, &env, shell, .{ .command = "printf 'abc%0199997d' 0; printf end >&2; exit 7" }, opts);
        try t.expectEqual(@as(?u8, 7), r.exit_code);
        try t.expectEqual(200003, r.total_bytes);
        try t.expectEqual(limit, writer.written().len);
        try t.expectEqualStrings("abc", writer.written()[0..3]);
        try t.expectEqual(limit == 3, r.log_incomplete);
        try t.expectEqual(@as(?u64, if (limit == 3) 3 else null), r.saved_bytes);
        if (limit == 3) {
            try t.expect(mem.endsWith(u8, r.head_tail_output, "end\n[archive: saved 3/200003 B · cut archive_max at byte 3 (incomplete)]"));
        } else {
            try t.expect(mem.endsWith(u8, r.head_tail_output, "end"));
        }
    }
}

test "handover prefix cut charges saved bytes once; write failure refunds the rest" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "spill", .{});
    defer file.close(t.io);
    const Archive = bash.Archive;
    var total = Archive.Budget.init(1);
    var sink: Sink = .{};
    var failed: Io.Writer = .failing;
    @memcpy(sink.writable()[0..5], "hello");
    sink.advance(&failed, 5);
    var bad: Archive = .{ .shared = &total };
    bad.seed(t.io, &sink, file, &failed);
    try t.expectEqual(.write, bad.progress.archive_error.?);
    try t.expectEqual(5, bad.progress.observed_bytes);
    try t.expectEqual(1, total.load(.acquire));
    for ([_]bool{ false, true }) |spilled| {
        var ok: Archive = .{ .shared = &total, .policy = .{ .archive_max = 3, .archive_total = 10 } };
        sink.spilled = spilled;
        if (spilled) {
            try file.writePositionalAll(t.io, "hello", 0);
            sink.saved = 5;
        }
        var writer = file.writerStreaming(t.io, &.{});
        ok.seed(t.io, &sink, file, &writer.interface);
        try t.expectEqual(.archive_max, ok.progress.cut.?);
        try t.expectEqual(3, ok.progress.cut_offset.?);
        try t.expectEqual(3, try file.length(t.io));
        try t.expectEqual(4, total.load(.acquire));
        ok.retire();
        try t.expectEqual(1, total.load(.acquire));
    }
}

test "real stdout and stderr continue draining after archive write failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    // A full disk accepts part of a write, then fails.
    const Full = struct {
        const capacity = 20_001;
        writer: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        used: usize = 0,

        fn drain(w: *Io.Writer, data: []const []const u8, _: usize) Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", w));
            const n = @min(data[0].len, capacity - self.used);
            if (n == 0) return error.WriteFailed;
            self.used += n;
            return n;
        }
    };
    var disk: Full = .{};
    var stop = bash.Cancellation.init(false);
    const r = try bash.run(a, t.io, &env, .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) }, .{ .command = "printf '%0200000d' 0; printf '%0200000d' 0 >&2", .timeout_s = 5 }, options(tmp.dir, &disk.writer, &stop));
    try t.expectEqual(@as(?u8, 0), r.exit_code);
    try t.expectEqual(Full.capacity, r.saved_bytes);
    try t.expect(r.log_incomplete and !r.timed_out and r.next_shell != null);
    try t.expectEqual(@as(u64, 400000), r.total_bytes);
}

const Diff = bash.TurnDiff;

test {
    _ = Diff;
}
const Repo = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    cwd: []const u8,
    activity: Diff.Activity,
    scan_options: Diff.Options,

    fn init(r: *Repo) !void {
        // Exercise file and byte limits without racing the production deadline on slow runners.
        r.scan_options = .{ .activity = &r.activity, .scan_timeout = .fromSeconds(60) };
        r.tmp = t.tmpDir(.{});
        r.arena = .init(t.allocator);
        errdefer r.deinit();
        const a = r.arena.allocator();
        r.activity = .{ .a = a };
        r.cwd = try r.tmp.dir.realPathFileAlloc(t.io, ".", a);
        r.env = try baseEnv(a);
        try r.run("git init -q -b main; git config user.name Test; git config user.email test@example.org");
    }

    fn deinit(r: *Repo) void {
        r.arena.deinit();
        r.tmp.cleanup();
    }

    fn shell(r: *Repo, script: []const u8) ![]const u8 {
        const out = try std.process.run(r.arena.allocator(), t.io, .{ .argv = &.{ "bash", "-ec", script }, .cwd = .{ .dir = r.tmp.dir }, .environ_map = &r.env });
        if (!out.term.success()) std.debug.print("{s}\n{s}\n", .{ script, out.stderr });
        try t.expect(out.term.success());
        return out.stdout;
    }

    fn run(r: *Repo, script: []const u8) !void {
        _ = try r.shell(script);
    }

    fn start(r: *Repo) !Diff {
        return Diff.start(r.arena.allocator(), t.io, &r.env, r.cwd, r.scan_options);
    }

    fn change(r: *Repo, script: []const u8) !m.TurnFiles {
        try r.activity.enter(t.io);
        defer r.activity.leave(t.io, true);
        var d = try r.start();
        defer d.deinit();
        try r.run(script);
        return d.finish();
    }

    /// Run a script as Hanu would. `run` stands for any other program.
    fn command(r: *Repo, script: []const u8) !void {
        try r.activity.enter(t.io);
        defer r.activity.leave(t.io, true);
        try r.run("sleep .1");
        try r.run(script);
    }

    fn expectFailure(r: *Repo, reason: []const u8) !void {
        var d = r.start() catch |err| return t.expectEqualStrings(reason, Diff.failure(err).reason.?);
        defer d.deinit();
        return error.UnexpectedSuccess;
    }
};

test "turn diff captures worktree bytes, restore, staged recreation, delete/add renames, symlinks and odd names" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\for f in a b old restore staged; do echo initial > "$f"; done
        \\ln -s old link; git add .; git commit -qm initial
        \\echo dirty > restore; echo before > a; git add a
        \\echo ignored > .git/info/exclude; git config core.excludesFile "$PWD/.git/more"; echo other > .git/more
    );
    const result = try r.change(
        \\echo middle > a; git add a; echo after > a
        \\git rm -q b staged; echo back > staged; git mv old new; git restore restore
        \\ln -sfn new link; touch ignored other; echo odd > $':*\t\n'
        \\git init -q nested; echo nested > nested/skip
    );
    try t.expectEqual(.ok, result.state);
    try t.expectEqual(8, result.files.len);
    for (result.files, [_][]const u8{ ":*\t\n", "a", "b", "link", "new", "old", "restore", "staged" }, "AMDMADMM") |file, path, status| {
        try t.expectEqualStrings(path, file.path);
        try t.expectEqual(status, @tagName(file.status)[0]);
        try t.expectEqual(@as(?u64, @intFromBool(status != 'D')), file.added);
        try t.expectEqual(@as(?u64, @intFromBool(status != 'A')), file.deleted);
        try t.expect(mem.startsWith(u8, file.hunks, "@@"));
    }
    try t.expect(mem.find(u8, result.files[1].hunks, "-before\n+after") != null);
}

test "turn diff follows HEAD between scans, including unborn and already dirty commits" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("echo existing > a");
    const result = try r.change("echo added > b; git add .; git commit -qm initial");
    try t.expectEqual(1, result.files.len);
    try t.expectEqualStrings("b", result.files[0].path);
    const next = try r.change("echo changed > a; git commit -qam next");
    try t.expectEqual(.M, next.files[0].status);
    try r.run("echo more > b");
    try t.expectEqual(0, (try r.change("git commit -qam same")).files.len);
}

test "turn diff distinguishes binary, invalid UTF-8, mode-only and oversized committed or dirty files" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("echo x > mode; git add .; git commit -qm initial");
    const result = try r.change(
        \\printf '\0\1' > bin; printf '\xff' > invalid; chmod +x mode
        \\head -c 1048577 /dev/zero > large; git add large; git commit -qm big
        \\head -c 1048577 /dev/zero > oversized
    );
    try t.expectEqual(5, result.files.len);
    for (result.files[0..2]) |f| try t.expectEqualStrings("binary", f.reason.?);
    try t.expectEqualStrings("file too large", result.files[2].reason.?);
    try t.expectEqual(.A, result.files[2].status);
    try t.expectEqual(0, result.files[3].added.?);
    try t.expectEqual(0, result.files[3].deleted.?);
    try t.expectEqualStrings("file too large", result.files[4].reason.?);
    try t.expectEqual(.unknown, result.files[4].status);
}

test "turn diff omits preexisting oversized files unless their metadata changes" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo initial > tracked; git add .; git commit -qm initial
        \\for f in tracked untracked resize rewrite; do head -c 1048577 /dev/zero > "$f"; done
        \\touch -t 200001010000 tracked untracked resize rewrite
    );
    const files = (try r.change(
        \\echo small > edit; echo x >> resize; touch -t 200001010000 resize
        \\printf y | dd of=rewrite conv=notrunc 2>/dev/null
    )).files;
    try t.expectEqual(3, files.len);
    try t.expectEqualStrings("edit", files[0].path);
    try t.expectEqualStrings("resize", files[1].path);
    try t.expectEqualStrings("rewrite", files[2].path);
    for (files[1..]) |f| {
        try t.expectEqual(.unknown, f.status);
        try t.expectEqualStrings("file too large", f.reason.?);
    }
    try t.expectEqual(0, (try r.change("git add .; git commit -qm unchanged")).files.len);
}

fn expectPaths(files: []const m.TurnFiles.File, paths: []const []const u8) !void {
    for (files[0..@min(files.len, paths.len)], paths[0..@min(files.len, paths.len)]) |file, path| try t.expectEqualStrings(path, file.path);
    try t.expectEqual(paths.len, files.len);
}

test "turn diff lists only paths that last changed while a command ran" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\mkdir -p ours theirs gone from tree/cleared
        \\for f in edited foreign shared stamped source ours/x theirs/x gone/x from/x tree/cleared/x; do echo old > "$f"; done
        \\touch -t 200001010000 stamped source; git add .; git commit -qm initial
        \\echo dirty > dirty; echo dirty > removed; head -c 1048577 /dev/zero > big
    );
    var d = try r.start();
    defer d.deinit();
    // The pauses keep each change clear of the periods around it, however slow the host is.
    try r.run("echo new > foreign; echo new > before; echo new > dirty; echo 1 > shared; echo new > pulled; git add pulled; git commit -qm pulled; rm \"$PWD/theirs/x\"; sleep .1");
    try r.command("echo new > edited; echo 2 > shared; cp -p source copied; echo newer > stamped; touch -t 200001010000 stamped; rm \"$PWD/ours/x\"");
    try r.run("sleep .1; echo new > between; echo new >> big; head -c 1048577 /dev/zero > large; mv from to; rm -r \"$PWD/gone\"; sleep .1");
    try r.command("echo new > second; git add second; git commit -qm second; mv tree/cleared tree/renamed");
    try r.run("sleep .1; echo new > after; rm \"$PWD/removed\"");
    const files = (try d.finish()).files;
    try expectPaths(files, &.{ "copied", "edited", "ours/x", "second", "shared", "stamped", "tree/cleared/x", "tree/renamed/x" });
}

test "turn diff dates moved and deleted paths by the directories above them" {
    const Case = struct { foreign: []const u8, ours: []const u8, paths: []const []const u8 };
    for ([_]Case{
        .{ .foreign = "rm -r \"$PWD/a\"", .ours = "true", .paths = &.{} },
        // A directory has one ctime, so our change to it also claims an earlier deletion.
        .{ .foreign = "rm \"$PWD/a/file\"", .ours = "touch a/build", .paths = &.{ "a/build", "a/file" } },
        .{ .foreign = "rm \"$PWD/a/sub/file\"", .ours = "touch a/build", .paths = &.{"a/build"} },
        .{ .foreign = "echo new > a/sub/log", .ours = "mv a b", .paths = &.{ "a/file", "a/sub/file", "b/file", "b/sub/file" } },
        .{ .foreign = "rm -r \"$PWD/a/sub\"; echo new > a/sub", .ours = "echo ours > a/sub", .paths = &.{"a/sub"} },
        .{ .foreign = "rm \"$PWD/a/file\"; mkdir a/file", .ours = "touch a/file/new", .paths = &.{"a/file/new"} },
        .{ .foreign = "mv a b", .ours = "touch c", .paths = &.{ "a/file", "a/sub/file", "c" } },
    }) |case| {
        var r: Repo = undefined;
        try r.init();
        defer r.deinit();
        try r.run("mkdir -p a/sub; echo old > a/file; echo old > a/sub/file; git add .; git commit -qm initial");
        var d = try r.start();
        defer d.deinit();
        try r.run(try r.arena.allocator().print("{s}; sleep .1", .{case.foreign}));
        try r.command(case.ours);
        try expectPaths((try d.finish()).files, case.paths);
    }
}

test "turn diff keeps a command's change after the clock steps back" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    var d = try r.start();
    defer d.deinit();
    d.began = d.began.addDuration(.fromSeconds(5));
    try r.command("echo new > ours");
    try expectPaths((try d.finish()).files, &.{"ours"});
}

test "turn diff spends its limits on the command's own files" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("mkdir d; touch d/{1..1000}");
    var d = try r.start();
    defer d.deinit();
    try r.run("for i in {1..17}; do head -c 1048576 /dev/zero > $i; done; sleep .1");
    try r.command("echo new > ours");
    const result = try d.finish();
    try expectPaths(result.files, &.{"ours"});
    try t.expect(!result.truncated);
}

test "turn activity merges overlapping commands, forgets failed launches and allows one clock tick at the start" {
    var v: Diff.Activity = .{ .a = t.allocator };
    defer v.periods.deinit(t.allocator);
    try v.enter(t.io);
    v.leave(t.io, false);
    try t.expect(!v.ran(t.io));
    // A failed launch overlaps a background task that outlives it.
    try v.enter(t.io);
    try v.enter(t.io);
    v.leave(t.io, false);
    try t.expect(v.periods.items.len == 1 and v.periods.items[0].to == null);
    v.restart(t.io);
    try t.expect(v.ran(t.io));
    v.leave(t.io, true);
    try t.expect(v.periods.items.len == 1 and v.periods.items[0].to != null);
    v.restart(t.io);
    try t.expect(!v.ran(t.io));

    const ms = std.time.ns_per_ms;
    try v.periods.append(t.allocator, .{ .from = .fromNanoseconds(100 * ms), .to = .fromNanoseconds(200 * ms) });
    try v.periods.append(t.allocator, .{ .from = .fromNanoseconds(300 * ms) });
    for ([_]i96{ 89, 90, 200, 201, 289, 290, 9000 }, [_]bool{ false, true, true, false, false, true, true }) |at, inside| {
        try t.expectEqual(inside, v.covers(t.io, .fromNanoseconds(at * ms)));
    }
}

test "gitState uses direct status and preserves staged rename detection" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo before > old; git add old; git commit -qm initial; git mv old new
        \\printf '#!/bin/sh\ncase " $* " in *" init "*) exit 1;; esac\nexec "%s" "$@"\n' "$(command -v git)" > git
        \\chmod +x git
    );
    const a = r.arena.allocator();
    try r.env.put("PATH", try a.print("{s}:{s}", .{ r.cwd, r.env.get("PATH").? }));
    const state = try bash.gitState(a, t.io, &r.env, r.cwd, null);
    try t.expectEqualStrings("R", state.dirty.get("new").?.status);
    try t.expect(!state.dirty.contains("old"));
}

test "turn diff runs no repository helpers and leaves .git byte-identical" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo before > f; echo 'f filter=hostile diff=hostile' > .gitattributes
        \\git add .; git commit -qm initial
        \\for key in filter.hostile.clean filter.hostile.smudge diff.hostile.textconv core.fsmonitor core.pager; do
        \\  git config "$key" "touch '$PWD/ran-$key'; cat"
        \\done
        \\echo dirty > f
    );
    const checksum =
        \\python3 - <<'PY'
        \\import hashlib, pathlib
        \\h = hashlib.sha256()
        \\for p in sorted(pathlib.Path('.git').rglob('*')):
        \\    h.update(str(p).encode() + b'\0')
        \\    if p.is_file(): h.update(hashlib.sha256(p.read_bytes()).digest())
        \\print(h.hexdigest())
        \\PY
    ;
    const before = try r.shell(checksum);
    try r.env.put("GIT_DIR", "/nonexistent");
    try r.env.put("GIT_INDEX_FILE", "/nonexistent/index");
    const files = (try r.change("echo later > f")).files;
    try t.expectEqual(1, files.len);
    try t.expect(mem.find(u8, files[0].hunks, "-dirty\n+later") != null);
    try r.run("! compgen -G 'ran-*'");
    try t.expectEqualStrings(before, try r.shell(checksum));
}

fn expectTextEdit(file: m.TurnFiles.File, path: []const u8) !void {
    try t.expectEqualStrings(path, file.path);
    try t.expectEqual(.M, file.status);
    try t.expectEqual(1, file.added);
    try t.expectEqual(1, file.deleted);
}

fn editWithAttributes(attrs: []const u8, filtered: bool) !void {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = ".gitattributes", .data = attrs });
    try r.run(
        \\echo before > edit.txt; echo before > other
        \\touch -t 200001010000 edit.txt other; git add .; git commit -qm initial
    );
    const result = try r.change("echo after > edit.txt; echo after > other");
    try t.expectEqual(.ok, result.state);
    try t.expectEqual(2, result.files.len);
    const edit = result.files[0];
    if (filtered and edit.reason != null) {
        try t.expectEqualStrings("edit.txt", edit.path);
        try t.expectEqual(.unknown, edit.status);
        try t.expectEqualStrings("Git conversion", edit.reason.?);
    } else try expectTextEdit(edit, "edit.txt");
    try expectTextEdit(result.files[1], "other");
}

fn expectCleanTurn(r: *Repo, script: []const u8) !void {
    const result = try r.change(script);
    try t.expectEqual(.ok, result.state);
    try t.expect(!result.truncated);
    try t.expectEqual(0, result.files.len);
}

test "turn diff ignores an index refresh with a clean filter in info/attributes" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\git config filter.strip.clean 'sed /output/d'
        \\echo '*.nb filter=strip' > .git/info/attributes
        \\printf 'cell\noutput1\noutput2\n' > a.nb
        \\touch -t 200001010000 a.nb; git add .; git commit -qm initial
        \\test "$(git show :a.nb)" = cell
        \\touch -t 200101010000 a.nb
    );
    try expectCleanTurn(&r, "git status");
    try r.run("touch -t 200201010000 a.nb");
    try expectCleanTurn(&r, "echo changed > a.nb; printf 'cell\\noutput1\\noutput2\\n' > a.nb; git status");
}

test "turn diff ignores an index refresh with autocrlf" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\git config core.autocrlf true
        \\printf 'line\r\n' > a.txt
        \\touch -t 200001010000 a.txt; git add .; git commit -qm initial
        \\test "$(git show :a.txt)" = line
        \\touch -t 200101010000 a.txt
    );
    try expectCleanTurn(&r, "git status");
}

test "turn diff ignores stale stats and reverted edits but detects branch, mode and same-stat replacements" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo main > branch; echo base > f; git add .; git commit -qm initial
        \\git switch -qc other; echo other > branch; git commit -qam other; git switch -q main
        \\touch -t 200001010000 f
    );
    try expectCleanTurn(&r, "git status");
    try expectCleanTurn(&r, "echo temp > f; echo base > f");
    const switched = (try r.change("git switch -q other")).files;
    try t.expectEqual(1, switched.len);
    try expectTextEdit(switched[0], "branch");
    try r.run("echo dirt > f; touch -t 200101010000 f");
    const replaced = (try r.change("echo next > replacement; touch -r f replacement; mv \"$PWD/replacement\" \"$PWD/f\"; git commit -qam replace")).files;
    try t.expectEqual(1, replaced.len);
    try expectTextEdit(replaced[0], "f");
    try t.expect(mem.find(u8, replaced[0].hunks, "-dirt\n+next") != null);
    try r.run("echo more > f");
    const mode = (try r.change("chmod +x f; git commit -qam mode")).files;
    try t.expectEqual(1, mode.len);
    try t.expectEqual(.M, mode[0].status);
    try t.expectEqual(0, mode[0].added);
    try t.expectEqual(0, mode[0].deleted);
}

test "turn diff does not delete untracked files when they become ignored" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\touch .gitignore; git add .; git commit -qm initial
        \\printf 'one\ntwo\n' > notes.local; ln -s notes.local link.local
    );
    const files = (try r.change("echo '*.local' >> .gitignore")).files;
    try t.expectEqual(1, files.len);
    try t.expectEqualStrings(".gitignore", files[0].path);
    try t.expectEqual(1, files[0].added);
}

test "turn diff compares edits and deletions even when Git stops listing the files" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo tracked > tracked.local; git add .; git commit -qm initial
        \\echo before > edited.local; echo gone > removed.local
    );
    const files = (try r.change(
        \\echo '*.local' > .git/info/exclude; git rm -q --cached tracked.local
        \\echo after > edited.local; rm "$PWD/removed.local"
    )).files;
    try t.expectEqual(2, files.len);
    try expectTextEdit(files[0], "edited.local");
    try t.expectEqualStrings("removed.local", files[1].path);
    try t.expectEqual(.D, files[1].status);
}

test "turn diff randomized read-only Git turns leave dirty worktrees unchanged" {
    var failures: usize = 0;
    for (0..20) |i| {
        var r: Repo = undefined;
        try r.init();
        defer r.deinit();
        try r.env.put("SEED", try r.arena.allocator().print("{d}", .{9173 + i}));
        try r.run(
            \\RANDOM=$SEED
            \\git config core.autocrlf true
            \\git config filter.strip.clean 'sed /output/d'
            \\echo '*.nb filter=strip' > .git/info/attributes
            \\echo '*.local' > .gitignore
            \\for ((i=0, n=2+RANDOM%6; i<n; i++)); do
            \\  printf '%s\noutput\n' "$RANDOM" > "$i.nb"
            \\  printf '%s\r\n' "$RANDOM" > "$i.txt"
            \\done
            \\touch -t 200001010000 *.nb *.txt; git add .; git commit -qm initial
            \\touch -t 200101010000 0.nb 0.txt
            \\for f in *.nb *.txt; do
            \\  case $((RANDOM%5)) in
            \\    0) echo "$RANDOM" >> "$f";;
            \\    1) touch -t 200201010000 "$f";;
            \\    2) echo "$RANDOM" >> "$f"; git add "$f";;
            \\  esac
            \\  echo "$RANDOM" > "$RANDOM.local"; echo "$RANDOM" > "$RANDOM.new"
            \\done
        );
        const result = try r.change("git diff --stat; git status --porcelain; git ls-files");
        if (result.state != .ok or result.truncated or result.files.len != 0) {
            std.debug.print("seed {s}: {t}, {d} files\n", .{ r.env.get("SEED").?, result.state, result.files.len });
            failures += 1;
        }
    }
    try t.expectEqual(0, failures);
}

test "turn diff counts ordinary edits with text=auto" {
    try editWithAttributes("* text=auto\n", false);
}

test "turn diff counts ordinary edits with text eol=lf" {
    try editWithAttributes("*.txt text eol=lf\n", false);
}

test "turn diff isolates a filter=lfs edit from other edits" {
    try editWithAttributes("*.txt filter=lfs\n", true);
}

test "turn diff autocrlf avoids a false edit for unchanged CRLF bytes without hiding LF edits" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\git config core.autocrlf true
        \\printf 'before\r\n' > crlf; echo before > lf
        \\touch -t 200001010000 crlf lf; git add .; git commit -qm initial
        \\test "$(git show :crlf)" = before
    );
    const files = (try r.change("touch crlf; echo after > lf")).files;
    try t.expectEqual(2, files.len);
    try t.expectEqualStrings("crlf", files[0].path);
    try t.expectEqual(.unknown, files[0].status);
    try t.expectEqualStrings("Git conversion", files[0].reason.?);
    try expectTextEdit(files[1], "lf");
}

test "turn diff skips conversion checks for mode-only changes and -text files" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\git config core.autocrlf true
        \\printf 'mode filter=ptr\nraw -text\n' > .gitattributes
        \\echo before > mode; printf 'before\r\n' > raw
        \\touch -t 200001010000 mode raw; git add .; git commit -qm initial
    );
    const files = (try r.change("chmod +x mode; printf 'after\\r\\n' > raw")).files;
    try t.expectEqual(2, files.len);
    try t.expectEqual(0, files[0].added);
    try t.expectEqual(0, files[0].deleted);
    try expectTextEdit(files[1], "raw");
}

test "turn diff never reports a clean pointer as an edit even if attributes change" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("git config filter.ptr.clean 'sed s/worktree/pointer/'; echo 'f filter=ptr' > .gitattributes; echo worktree > f; touch -t 200001010000 f; git add .; git commit -qm initial; git show :f | grep pointer");
    for ([_][]const u8{ "touch f", "git rm -q .gitattributes; touch f" }) |change| {
        // Restore the stat-cache hit before each baseline.
        try r.run("touch -t 200001010000 f; git add f");
        const result = try r.change(change);
        for (result.files) |file| {
            if (!mem.eql(u8, "f", file.path)) continue;
            try t.expectEqual(.unknown, file.status);
            try t.expectEqualStrings("Git conversion", file.reason.?);
            try t.expect(file.added == null and file.deleted == null and file.hunks.len == 0);
        }
    }
}

test "turn diff bounds dirty paths, status and aggregate dirty bytes" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("mkdir d; touch d/{1..1025}");
    try r.expectFailure("too many dirty paths");
    try r.run("git clean -qfd; mkdir d; for i in {1..400}; do printf -v f '%0180d' $i; : > d/$f; done");
    try r.expectFailure("too many dirty paths");
    try r.run("git clean -qfd; for i in {1..17}; do head -c 1048576 /dev/zero > $i; done");
    try r.expectFailure("dirty data over 16 MiB");
}

test "turn diff gives newly dirty paths their own limit after a commit" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("mkdir old; touch old/{1..1000}");
    const result = try r.change("git add old; git commit -qm old; touch new{1..30}");
    try t.expectEqual(30, result.files.len);
    for (result.files) |file| try t.expectEqual(.A, file.status);
}

test "turn diff gives newly dirty bytes their own limit after a commit" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("for i in {1..11}; do head -c 1048576 /dev/zero > old$i; done");
    const result = try r.change("git add .; git commit -qm old; for i in {1..7}; do head -c 1048576 /dev/zero > new$i; done");
    try t.expectEqual(7, result.files.len);
    for (result.files) |file| try t.expectEqual(.A, file.status);
}

test "turn diff keeps changed paths even when committed files outgrow the recheck budget" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("touch f{1..17}");
    const result = try r.change(
        \\for i in {1..17}; do head -c 1048576 /dev/zero > f$i; done
        \\git add .; git commit -qm grown
    );
    try t.expectEqual(17, result.files.len);
    var limited: usize = 0;
    for (result.files) |file| {
        if (file.status == .unknown) {
            try t.expectEqualStrings("size limit", file.reason.?);
            limited += 1;
        } else try t.expectEqual(.M, file.status);
    }
    try t.expectEqual(1, limited);
}

test "turn diff rechecks changed stats outside the newly dirty path limit" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("touch z{1..1023}; echo before > f; touch -t 200001010000 f");
    const result = try r.change(
        \\echo edited > f; touch -t 200001010000 f; git add .; git commit -qm changed
        \\touch z*; echo added > new
    );
    try t.expectEqual(2, result.files.len);
    try expectTextEdit(result.files[0], "f");
    try t.expectEqualStrings("new", result.files[1].path);
}

test "turn diff keeps counts beyond per-patch and total limits" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const result = try r.change("printf '%070000d\\n' 0 > a; for i in {1..5}; do printf '%060000d\\n' 0 > b$i; done");
    try t.expectEqual(6, result.files.len);
    for (result.files, 0..) |f, i| {
        try t.expectEqual(1, f.added.?);
        if (i == 0 or i == 5) try t.expectEqualStrings("size limit", f.reason.?) else try t.expect(f.hunks.len >= 60000);
    }
}

test "turn diff finds a small dirty set among 20k tracked files" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\python3 -c 'for i in range(20000): open(str(i),"w").write("tracked\n")'
        \\git add .; git commit -qm initial; echo before > 1
    );
    const result = try r.change("echo after > 1; echo more > new; echo edit > 1234");
    try t.expectEqual(3, result.files.len);
    for (result.files, [_][]const u8{ "1", "1234", "new" }) |file, path| try t.expectEqualStrings(path, file.path);
}

test "a turn diff waits for another Hanu's sweep" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    var first = try r.start();
    defer first.deinit();
    // A second handle holds the lock that a starting Hanu takes to sweep.
    const parent = try first.parent.openDir(t.io, ".", .{ .iterate = true });
    defer parent.close(t.io);
    const file: Io.File = .{ .handle = parent.handle, .flags = .{ .nonblocking = false } };
    try file.lock(t.io, .exclusive);
    var release = try t.io.concurrent(struct {
        fn run(held: Io.File) void {
            t.io.sleep(.fromMilliseconds(100), .awake) catch {};
            held.unlock(t.io);
        }
    }.run, .{file});
    defer release.await(t.io);
    var d = try r.start();
    d.deinit();
}

test "turn diff sweep leaves live captures locked and removes crash debris" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    var d = try r.start();
    defer d.deinit();
    const abandoned = try r.start();
    const path = abandoned.path;
    try abandoned.dir.symLink(t.io, r.cwd, "link", .{ .is_directory = true });
    // A crashed process drops its descriptors without calling deinit.
    abandoned.dir.close(t.io);
    abandoned.parent.close(t.io);
    // A sweep skips its turn while another process scans or sweeps the shared directory.
    for (0..200) |_| {
        Diff.sweep(t.io);
        Io.Dir.accessAbsolute(t.io, path, .{}) catch break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectError(error.FileNotFound, Io.Dir.accessAbsolute(t.io, path, .{}));
    try Io.Dir.accessAbsolute(t.io, d.path, .{});
    try r.tmp.dir.access(t.io, ".git/HEAD", .{});
}

test "turn diff rejects a non-worktree and times out even when git closes stdout" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const cwd = r.cwd;
    r.cwd = "/tmp";
    try r.expectFailure("not a Git work tree");
    r.cwd = cwd;
    try r.run("printf '#!/bin/sh\ntrap \"\" TERM\nexec >&-\nexec sleep 5\n' > git; chmod +x git");
    try r.env.put("PATH", try r.arena.allocator().print("{s}:{s}", .{ cwd, r.env.get("PATH").? }));
    r.scan_options.scan_timeout = null; // Exercise the production Git deadline.
    const start = Io.Clock.awake.now(t.io);
    try r.expectFailure("timeout");
    try t.expect(start.durationTo(Io.Clock.awake.now(t.io)).toMilliseconds() < 3000);
}

test "turn diff rechecks HEAD after write-tree" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\git commit -qm initial --allow-empty
        \\printf '#!/bin/sh\ncase "$*" in *write-tree*) (unset GIT_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY; "%s" -C "%s" commit -qm race --allow-empty);; esac\nexec "%s" "$@"\n' "$(command -v git)" "$PWD" "$(command -v git)" > git
        \\chmod +x git
    );
    try r.env.put("PATH", try r.arena.allocator().print("{s}:{s}", .{ r.cwd, r.env.get("PATH").? }));
    try r.expectFailure("snapshot failed");
}

test "turn diff handles linked worktrees and ignores submodules" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\echo one > f; git add f; git commit -qm initial
        \\git update-index --add --cacheinfo 160000,$(git rev-parse HEAD),sub; git commit -qm gitlink
        \\git worktree add -q --detach linked HEAD
    );
    r.cwd = try r.arena.allocator().print("{s}/linked", .{r.cwd});
    const files = (try r.change("echo ignored > linked/sub/f; echo two > linked/f")).files;
    try t.expectEqual(1, files.len);
    try t.expectEqualStrings("f", files[0].path);
}

test "turn diff keeps at most 200 files and only complete raw pairs" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const result = try r.change(
        \\head -c 1048577 /dev/zero > big
        \\for i in {1..205}; do ln big "$i"; done
    );
    try t.expect(result.truncated);
    try t.expectEqual(200, result.files.len);
    try r.run("git clean -qfd");
    const raw = try r.change(
        \\for i in {1..199}; do printf -v f '%0240d' "$i"; echo file > "$f"; done
        \\git add .; git commit -qm long
    );
    try t.expect(raw.truncated);
    try t.expect(raw.files.len > 0 and raw.files.len < 199);
    for (raw.files) |file| try t.expectEqual(240, file.path.len);
}

test "turn diff handles a second hash batch and caps escaped metadata" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run("touch {1..513}");
    const changed = try r.change("echo edit > 513");
    try t.expectEqual(1, changed.files.len);
    try t.expectEqualStrings("513", changed.files[0].path);
    try r.run("git clean -qfd");
    const encoded = try r.change(
        \\head -c 1048577 /dev/zero > big
        \\printf -v ctrl '\001%.0s' {1..80}
        \\for i in {1..150}; do ln big "$ctrl$i"; done
    );
    try t.expect(encoded.truncated);
    try t.expect(encoded.files.len > 0 and encoded.files.len < 150);
}

test "turn diff cancels a stalled status, reaps git and removes its repository" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    try r.run(
        \\printf '#!/bin/sh\ncase "$*" in *status*) echo "$GIT_DIR" > "%s/marker"; exec sleep 20;; esac\nexec "%s" "$@"\n' "$PWD" "$(command -v git)" > git
        \\chmod +x git
    );
    const a = r.arena.allocator();
    try r.env.put("PATH", try a.print("{s}:{s}", .{ r.cwd, r.env.get("PATH").? }));
    var job = try t.io.concurrent(Repo.start, .{&r});
    defer if (job.cancel(t.io)) |capture| {
        var d = capture;
        d.deinit();
    } else |_| {};
    for (0..1000) |_| {
        r.tmp.dir.access(t.io, "marker", .{}) catch {
            try Io.sleep(t.io, .fromMilliseconds(1), .awake);
            continue;
        };
        break;
    } else return error.StatusNotStarted;
    try t.expectError(error.Canceled, job.cancel(t.io));
    const marker = try r.tmp.dir.readFileAlloc(t.io, "marker", a, .limited(512));
    const path = Io.Dir.path.dirname(std.mem.trimEnd(u8, marker, "\n")).?;
    try t.expectError(error.FileNotFound, Io.Dir.accessAbsolute(t.io, path, .{}));
}

test "turn diff treats Git pathspec magic literally" {
    var r: Repo = undefined;
    try r.init();
    defer r.deinit();
    const files = (try r.change("echo magic > ':(glob)plain'; printf 'a\\nb\\n' > plain")).files;
    try t.expectEqual(2, files.len);
    try t.expectEqualStrings(":(glob)plain", files[0].path);
    try t.expectEqual(1, files[0].added);
    try t.expect(mem.find(u8, files[0].hunks, "+magic") != null);
    try t.expectEqual(2, files[1].added);
}

test "background OOM preference reaches descendants but not the host" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var sink = Io.Writer.fixed(&.{});
    var stop = bash.Cancellation.init(false);
    var opts = options(tmp.dir, &sink, &stop);
    var bg: bash.Background = .{};
    opts.background = &bg;
    const path = "/proc/self/oom_score_adj";
    const file = try Io.Dir.cwd().openFile(t.io, path, .{});
    defer file.close(t.io);
    var buf: [64]u8 = undefined;
    var after: [64]u8 = undefined;
    const original = buf[0..try file.readPositionalAll(t.io, &buf, 0)];
    const score = try std.fmt.parseInt(i32, mem.trim(u8, original, "\n"), 10);
    const cmd = try a.print("bash -c 'read n </proc/self/oom_score_adj; test \"$n\" = {d}'", .{@max(score, 500)});
    const result = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{ .command = cmd, .timeout_s = 5 }, opts);
    try t.expectEqualStrings(original, after[0..try file.readPositionalAll(t.io, &after, 0)]);
    try t.expectEqual(@as(?u8, 0), result.exit_code);
}

test "S3 both Bash modes preserve kernel order and binary bytes without leaking the write end" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var bg: bash.Background = .{};
    for ([_]?*bash.Background{ null, &bg }) |mode| {
        var w: Io.Writer.Allocating = .init(a);
        var opts = options(tmp.dir, &w.writer, &stop);
        opts.background = mode;
        const result = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{
            .command = "[[ /dev/fd/1 -ef /dev/fd/2 ]] || exit 44; for i in {1..32}; do printf 'a\\0'; printf 'b' >&2; done; export MERGED=1",
            .timeout_s = 5,
        }, opts);
        try t.expectEqual(0, result.exit_code.?);
        const expected: [32][3]u8 = @splat("a\x00b".*);
        try t.expectEqualStrings(mem.asBytes(&expected), if (mode != null) w.written() else result.head_tail_output);
        try t.expectEqual(mode == null, result.next_shell != null);
        try t.expect(!result.log_incomplete);
    }
}

test "S3 short write followed by disk full refunds unused bytes and keeps draining" {
    const Disk = struct {
        total: *bash.Archive.Budget,
        count: usize = 0,
        w: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

        fn drain(w: *Io.Writer, data: []const []const u8, _: usize) Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("w", w);
            std.debug.assert(self.total.load(.monotonic) == 23);
            if (self.count >= 3) return error.WriteFailed;
            const n = @min(data[0].len, 3 - self.count);
            self.count += n;
            return n;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var budget = bash.Archive.Budget.init(7);
    var bg: bash.Background = .{ .archive = .{ .shared = &budget, .policy = .{ .archive_total = 23 } } };
    var disk = Disk{ .total = &budget };
    var opts = options(tmp.dir, &disk.w, &stop);
    opts.background = &bg;
    const result = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{ .command = "printf '%0200000d' 0; exit 12", .timeout_s = 4 }, opts);
    try t.expectEqual(12, result.exit_code.?);
    try t.expectEqual(200000, result.total_bytes);
    try t.expectEqual(3, bg.archive.progress.saved_bytes);
    try t.expectEqual(.write, bg.archive.progress.archive_error.?);
    try t.expect(bg.archive.progress.cut == null and result.log_incomplete);
    try t.expectEqual(16384, bg.archive.max_read);
    try t.expect(@sizeOf(bash.Background) < 1024);
    try t.expectEqual(10, budget.load(.monotonic));
    bg.archive.retire();
    try t.expectEqual(7, budget.load(.monotonic));
}

test "S3 quiet background backs off, bounds descendant drain and releases after reap" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var bg: bash.Background = .{};
    var w: Io.Writer.Allocating = .init(a);
    var opts = options(tmp.dir, &w.writer, &stop);
    opts.background = &bg;
    const result = try bash.run(a, t.io, &env, .{ .cwd = "/" }, .{ .command = "sleep 1; sleep 5 & exit 9", .timeout_s = 4 }, opts);
    try t.expectEqual(9, result.exit_code.?);
    try t.expect(result.duration_ms >= 950 and result.duration_ms < 3000);
    try t.expect(bg.probes >= 5 and bg.probes <= 20);
    try t.expect(bg.archive.done.load(.acquire));
}

test "silent adopted task increases the supervisor wait interval" {
    try silentAdoption(false);
}

test "cancellation wakes a silent adopted task during idle backoff" {
    try silentAdoption(true);
}

fn silentAdoption(cancel: bool) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var bg: bash.Background = .{};
    var w: Io.Writer.Allocating = .init(a);
    var opts = options(tmp.dir, &w.writer, &stop);
    var transfer: bash.Transfer = .{ .ptr = &bg, .spawned = ignoreSpawn, .requested = .init(true) };
    opts.transfer = &transfer;
    const cmd: m.CommandSpec = .{ .command = if (cancel) "sleep 10" else "sleep 0.5", .timeout_s = 4 };
    var job = try t.io.concurrent(bash.run, .{ a, t.io, &env, m.ShellSnapshot{ .cwd = "/" }, cmd, opts });
    defer {
        transfer.release.set(t.io);
        _ = job.await(t.io) catch {};
    }
    const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };
    try transfer.paused.waitTimeout(t.io, limit);
    try t.expect(transfer.boundary != null);
    var task_stop = bash.Cancellation.init(false);
    transfer.destination = .{ .bg = &bg, .stop = &task_stop };
    transfer.release.set(t.io);
    if (cancel) {
        // Signal after the stop check, just as the supervisor enters a long wait.
        try bg.long_wait.waitTimeout(t.io, limit);
        const start = Io.Clock.awake.now(t.io).toMilliseconds();
        task_stop.store(true, .release);
        bg.wake.set(t.io);
        const result = try job.await(t.io);
        try t.expect(result.cancelled);
        const elapsed = bg.cancel_ms - start;
        if (elapsed >= 50) std.debug.print("cancel observed after {d} ms\n", .{elapsed});
        try t.expect(elapsed >= 0 and elapsed < 50);
    } else {
        const result = try job.await(t.io);
        try t.expectEqual(0, result.exit_code.?);
    }
    try t.expect(bg.max_wait_ms > 10 and bg.max_wait_ms <= 250);
    try t.expect(bg.archive.done.load(.acquire));
}

fn ignoreSpawn(_: *anyopaque, _: i64) void {}

test "handover keeps foreground capture when the archive reader cannot start" {
    var limited = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .nothing });
    defer limited.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    var opts = options(tmp.dir, &w, &stop);
    var transfer: bash.Transfer = .{ .ptr = &stop, .spawned = ignoreSpawn, .requested = .init(true) };
    opts.transfer = &transfer;
    const result = try bash.run(a, limited.io(), &env, .{ .cwd = "/" }, .{ .command = "printf foreground" }, opts);
    try t.expect(transfer.paused.isSet() and transfer.boundary == null);
    try t.expectEqualStrings("foreground", result.head_tail_output);
}

test "Bash wrapper preserves exit status with the default Bash" {
    try wrapperStatuses(null);
}

test "real Bash 3.2: fatal expansions, errexit, explicit exits and allexport (/bin/bash on macOS or HANU_BASH32)" {
    const path = if (@import("builtin").os.tag == .macos) "/bin/bash" else t.environ.getPosix("HANU_BASH32") orelse return error.SkipZigTest;
    try wrapperStatuses(path);
}

fn wrapperStatuses(path: ?[]const u8) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try baseEnv(a);
    const shell: m.ShellSnapshot = .{ .cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    if (path) |exe| {
        try tmp.dir.symLink(t.io, exe, "bash", .{});
        try env.put("PATH", try a.print("{s}:{s}", .{ shell.cwd, env.get("PATH").? }));
    }
    var stop = bash.Cancellation.init(false);
    var w = Io.Writer.fixed(&.{});
    const opts = options(tmp.dir, &w, &stop);
    const version = try bash.run(a, t.io, &env, shell, .{ .command = "printf %s $BASH_VERSION" }, opts);
    const legacy = mem.startsWith(u8, version.head_tail_output, "3.2.");
    if (path != null) try t.expect(legacy);
    for ([_]struct { u8, []const u8 }{
        .{ 1, "set -euo pipefail; : \"$nope\"; echo after" },
        .{ 1, "set -e; : ${nope:?gone}" },
        .{ 1, "set -euo pipefail; f() { echo $nope; }; f" },
        .{ 1, "set -eu; x=$(echo $nope); echo after" },
        .{ 1, "set -eu; x=$nope; echo after" },
        .{ 1, "set -eu; for i in $nope; do :; done; echo after" },
        .{ 1, "set -eu; [ \"$nope\" = 1 ] && echo; echo after" },
        .{ 1, "set -eu; if [[ $nope ]]; then :; fi; echo after" },
        .{ 0, "exit 0" },
        .{ 0, "true; exit" },
        .{ 1, "false; exit" },
        .{ 7, "exit 7" },
        .{ 0, "f() { exit; }; true; f" },
        .{ 0, "set -e; exit 0" },
        .{ 0, "set -e; \\exit 0" },
        .{ 0, "set -e; true; \\exit" },
        .{ 1, "set -e; false" },
        .{ 0, "true" },
        .{ 1, "false" },
        .{ 5, "(exit 5)" },
        .{ 0, "(exit 0)" },
        .{ 0, "set -eu; (exit 0); echo ok" },
        .{ 0, "exec true" },
        .{ 1, "exec false" },
        .{ 0, "if true; then exit 0; fi" },
        .{ 3, "set -e; x=$(exit 3); echo no" },
        .{ 0, "trap \"echo mine\" EXIT; exit 0" },
        .{ 0, "set -e; cd /; export A=1" },
        .{ 1, "exit -- 1" },
        .{ 1, "false; exit --" },
        .{ 0, "builtin exit 0" },
        .{ 0, "command exit 0" },
        .{ 0, "set -e; builtin exit 0" },
        .{ 0, "set -e; command exit 0" },
        .{ 0, "set -o posix; exit 0" },
        .{ 0, "set -e; set -o posix; exit 0" },
        .{ 0, "unset -f exit; exit 0" },
        .{ 0, "exit() { builtin exit 0; }; exit 3" },
        .{ 0, "set -e; exit() { builtin exit 0; }; exit 3" },
        .{ 0, "set -e; f() { exit 0; }; f" },
        .{ 0, "set -e; { exit 0; }" },
        .{ 0, "set -e; true && exit 0" },
        .{ 0, "set -eu; echo a | cat" },
        .{ 0, "set -e; eval \"exit 0\"" },
        .{ 0, "set -e; . /dev/stdin <<< \"exit 0\"" },
        .{ 0, "set -e; exit $((1-1))" },
        .{ if (legacy) 1 else 0, "set -e; X=1 exit 0" },
        .{ 1, "set -e; ! true; exit" },
        .{ 0, "set -E; set -e; trap \":\" ERR; exit 0" },
        .{ 0, "set -e; case a in a) exit 0;; esac" },
        .{ 0, "set -e; echo hi; exit 0 >/dev/null" },
    }) |case| {
        const r = try bash.run(a, t.io, &env, shell, .{ .command = case[1] }, opts);
        errdefer std.debug.print("{s}: {s}\n", .{ case[1], r.head_tail_output });
        try t.expectEqual(@as(?u8, case[0]), r.exit_code);
    }
    const integer = try bash.run(a, t.io, &env, shell, .{ .command = "declare -i __h_last; true" }, opts);
    try t.expectEqual(@as(?u8, 0), integer.exit_code);
    try t.expect(integer.next_shell != null);
    const r = try bash.run(a, t.io, &env, shell, .{ .command = "set -a; declare -F exit; type -t exit; exit" }, opts);
    try t.expectEqualStrings("builtin\n", r.head_tail_output);
    for (r.next_shell.?.env_delta) |entry| {
        try t.expect(!mem.eql(u8, entry.key, "r") and !mem.eql(u8, entry.key, "c"));
    }
}

fn pathsOf(a: mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8, in_git: bool) ![]const u8 {
    var go: Io.Event = .unset;
    const paths = try bash.listPaths(a, a, t.io, env, cwd, in_git, &go);
    mem.sort([]const u8, @constCast(paths), {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return mem.join(a, "|", paths);
}

test "listPaths drops only the bad names, and never walks a repository Git cannot read" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const git = struct {
        fn run(gpa: mem.Allocator, map: *const std.process.Environ.Map, dir: []const u8, args: []const []const u8) !void {
            const argv = try mem.concat(gpa, []const u8, &.{ &.{ "git", "-C", dir }, args });
            const out = try std.process.run(gpa, t.io, .{ .argv = argv, .environ_map = map });
            try t.expect(out.term.success());
        }
    }.run;
    try git(a, &env, cwd, &.{ "init", "-q" });
    for ([_][]const u8{ "src/deep", ".github", "out" }) |dir| try tmp.dir.createDirPath(t.io, dir);
    for ([_][]const u8{ "src/deep/a b.zig", "src/one.zig", ".github/ci.yml", "out/built", "bad\nname", "税率.csv" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".gitignore", .data = "/out\n" });
    try git(a, &env, cwd, &.{ "add", "src/one.zig" });
    // Some file systems refuse this name; the index does not.
    try git(a, &env, cwd, &.{ "update-index", "--add", "--cacheinfo", "100644,e69de29bb2d1d6434b8b29ae775ad8c2e48c5391,bad\xff" });
    // Both sides of a conflict are one file.
    const sides = try a.print("for i in 2 3; do printf '100644 e69de29bb2d1d6434b8b29ae775ad8c2e48c5391 %s\\tsrc/two.zig\\n' $i; done | git -C '{s}' update-index --index-info", .{cwd});
    const conflict = try std.process.run(a, t.io, .{ .argv = &.{ "/bin/sh", "-c", sides }, .environ_map = &env });
    try t.expect(conflict.term.success());
    try t.expectEqualStrings(".github/|.github/ci.yml|.gitignore|src/|src/deep/|src/deep/a b.zig|src/one.zig|src/two.zig|税率.csv", try pathsOf(a, &env, cwd, true));
    // Relative to the directory asked for, not the repository.
    try t.expectEqualStrings("deep/|deep/a b.zig|one.zig|two.zig", try pathsOf(a, &env, try a.print("{s}/src", .{cwd}), true));

    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/config", .data = "[broken" });
    try t.expectError(error.GitProbeFailed, pathsOf(a, &env, cwd, true));
}

test "listPaths outside Git skips links and dot folders and stops at 20,000 entries" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_][]const u8{ "src/deep", ".cache", "empty" }) |dir| try tmp.dir.createDirPath(t.io, dir);
    for ([_][]const u8{ "src/deep/a", ".cache/x", ".env", "bad\nname" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    try tmp.dir.symLink(t.io, "src", "link", .{});
    try t.expectEqualStrings(".env|empty/|src/|src/deep/|src/deep/a", try pathsOf(a, &env, cwd, false));

    var stopped: Io.Event = .is_set;
    try t.expectError(error.Canceled, bash.listPaths(a, a, t.io, &env, cwd, false, &stopped));

    var buf: [16]u8 = undefined;
    for (0..20_010) |i| (try tmp.dir.createFile(t.io, try std.fmt.bufPrint(&buf, "f{d}", .{i}), .{})).close(t.io);
    var go: Io.Event = .unset;
    const many = try bash.listPaths(a, a, t.io, &env, cwd, false, &go);
    try t.expect(many.len > 19_000 and many.len <= 20_000);
}

test "listPaths in the home directory reads its first level only" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try baseEnv(a);
    try tmp.dir.createDirPath(t.io, "Documents/taxes");
    try tmp.dir.symLink(t.io, ".", "link", .{});
    for ([_][]const u8{ "notes.md", "Documents/a", "Documents/taxes/b" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    for ([_][]const u8{ "", "/", "/link" }) |end| {
        try env.put("HOME", try a.print("{s}{s}", .{ home, end }));
        try t.expectEqualStrings("Documents/|notes.md", try pathsOf(a, &env, home, false));
    }
    // A folder inside it is walked as usual.
    try t.expectEqualStrings("a|taxes/|taxes/b", try pathsOf(a, &env, try a.print("{s}/Documents", .{home}), false));
}

test "listPaths counts folders in both row limits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "git", .data = try a.print("#!/bin/sh\nexec /bin/cat '{s}/names'\n", .{cwd}), .flags = .{ .permissions = .executable_file } });
    var env = try baseEnv(a);
    try env.put("PATH", cwd);
    var go: Io.Event = .unset;
    var names: std.Io.Writer.Allocating = .init(a);
    for (0..199_999) |i| try names.writer.print("{d}\x00", .{i});
    try names.writer.writeAll("z/x\x00");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "names", .data = names.written() });
    try t.expectEqual(200_000, (try bash.listPaths(a, a, t.io, &env, cwd, true, &go)).len);
    // Few files, each with a long chain of folders.
    names.clearRetainingCapacity();
    for (0..100) |i| {
        try names.writer.print("{d}/", .{i});
        for (0..1998) |_| try names.writer.writeAll("a/");
        try names.writer.writeAll("x\x00");
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "names", .data = names.written() });
    var bytes: usize = 0;
    for (try bash.listPaths(a, a, t.io, &env, cwd, true, &go)) |path| bytes += path.len;
    try t.expect(bytes > 8_000_000 and bytes <= 8 * 1024 * 1024);
}

test "listPaths cuts a large repository at a whole name" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = try baseEnv(a);
    var truncated = false;
    const out = try @import("git.zig").run(a, t.io, &env, &.{ "/bin/sh", "-c", "i=0; while [ $i -lt 20000 ]; do printf 'dir/file-%05d\\0' $i; i=$((i+1)); done" }, .{ .limit = 100_000, .truncated = &truncated, .any_bytes = true });
    try t.expect(truncated and out.len < 100_000 and out.len > 99_900 and mem.endsWith(u8, out, try a.print("{d:0>5}", .{(out.len + 1) / 15 - 1})));
}
