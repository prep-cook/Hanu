//! /resume: the command line that continues another session in this process.
//! The new process gets this launch's own words, so the gateway, key
//! variable and every other flag survive the switch; only what chose or
//! started the session is replaced by `--resume ID`, with the project /resume
//! checked in `--resume-project`, an option only this command line carries.

const std = @import("std");
const A = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;

/// Options of an interactive run that take no value; every other option
/// takes one. A test in src/app/cli.zig keeps this in step with the parser.
pub const switches = [_][]const u8{ "-c", "--continue", "--fork", "--json-events", "--hard-limits", "--no-handoff", "--handoff-note", "--no-handoff-note", "--store", "--no-store", "--auto-retry", "--no-auto-retry" };

/// What chose or started the session being left.
const chosen = [_][]const u8{ "-c", "--continue", "--fork", "--resume", "--resume-project", "-n", "--name", "--session-id", "-p" };

/// Whether `word` after a bare `--resume` is its session id: never a word
/// that starts with a dash. src/app/cli.zig applies the same rule.
pub fn resumeId(word: []const u8) bool {
    return !std.mem.startsWith(u8, word, "-");
}

fn listed(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (eql(u8, w, word)) return true;
    return false;
}

/// `exe ... --resume ID` from this launch's `args`. `-C` is made absolute,
/// since the process already runs in `cwd`; a session of another project,
/// launched in `elsewhere`, gets `-C` to that directory instead. The role is
/// dropped: `--resume` restores it, and naming another one would fail with
/// a role mismatch. The initial prompt belonged to the session being left.
/// `project`, the project directory /resume checked, is one the new process
/// refuses to resume outside of.
pub fn argv(a: A, exe: []const u8, cwd: []const u8, args: []const []const u8, id: []const u8, elsewhere: ?[]const u8, project: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, exe);
    var i: usize = 1;
    const moved = i + 1 < args.len and (eql(u8, args[i], "-C") or eql(u8, args[i], "--cwd"));
    if (moved) i += 2;
    if (moved or elsewhere != null) try out.appendSlice(a, &.{ "-C", elsewhere orelse cwd });
    if (i < args.len and (eql(u8, args[i], "agent") or eql(u8, args[i], "advisor"))) i += 1;
    while (i < args.len) {
        const word = args[i];
        i += 1;
        // `--` and any word that is not an option carry the initial prompt.
        if (eql(u8, word, "--")) break;
        if (!std.mem.startsWith(u8, word, "-")) continue;
        // A bare --resume opened the picker: it took no id.
        const bare = eql(u8, word, "--resume") and (i >= args.len or !resumeId(args[i]));
        const end = if (bare or listed(&switches, word)) i else @min(i + 1, args.len);
        if (!listed(&chosen, word)) try out.appendSlice(a, args[i - 1 .. end]);
        i = end;
    }
    try out.appendSlice(a, &.{ "--resume", id });
    if (project) |p| try out.appendSlice(a, &.{ "--resume-project", p });
    return out.items;
}

/// Replace this process with `hanu ... --resume ID`, once the session has
/// ended as /exit ends it: the runtime shut down, the terminal restored and
/// the exit line printed. The environment, the API key included, carries over.
/// When that fails, `stderr` says how to resume by hand.
pub fn exec(gpa: A, io: Io, cwd: []const u8, args: []const [:0]const u8, id: []const u8, elsewhere: ?[]const u8, project: ?[]const u8, stderr: *Io.Writer) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const exe = std.process.executablePathAlloc(io, ar.allocator()) catch |err| return failed(stderr, err, id);
    return execAs(ar.allocator(), io, exe, cwd, args, id, elsewhere, project, stderr);
}

fn execAs(a: A, io: Io, exe: []const u8, cwd: []const u8, args: []const [:0]const u8, id: []const u8, elsewhere: ?[]const u8, project: ?[]const u8, stderr: *Io.Writer) !void {
    const words = try a.alloc([]const u8, args.len);
    for (words, args) |*w, arg| w.* = arg;
    const err = std.process.replace(io, .{ .argv = try argv(a, exe, cwd, words, id, elsewhere, project) });
    return failed(stderr, err, id);
}

fn failed(stderr: *Io.Writer, err: anytype, id: []const u8) @TypeOf(err) {
    stderr.print("could not relaunch: {t} · hanu --resume {s}\n", .{ err, id }) catch {};
    stderr.flush() catch {};
    return err;
}

const testing = std.testing;

test "relaunch keeps every flag and replaces only what chose or started the session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { []const []const u8, []const []const u8 };
    const cases = [_]Case{
        // The gateway, key variable and limits survive; -C becomes this
        // directory, the role comes back from the session, and the name and
        // first prompt belong to the session being left.
        .{
            &.{ "hanu", "-C", "proj", "advisor", "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "-n", "old", "--hard-limits", "--model", "gpt-6.2-sol", "fix the test" },
            &.{ "/opt/hanu", "-C", "/work/proj", "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "--hard-limits", "--model", "gpt-6.2-sol", "--resume", "next" },
        },
        .{ &.{ "hanu", "-c", "--effort", "high", "--store" }, &.{ "/opt/hanu", "--effort", "high", "--store", "--resume", "next" } },
        .{ &.{ "hanu", "-c", "--fork", "--theme", "light" }, &.{ "/opt/hanu", "--theme", "light", "--resume", "next" } },
        .{ &.{ "hanu", "--resume", "prev", "--theme", "light", "--", "-starts with a dash" }, &.{ "/opt/hanu", "--theme", "light", "--resume", "next" } },
        .{ &.{ "hanu", "agent", "--session-id", "fixed", "hello", "--max-turns", "5" }, &.{ "/opt/hanu", "--max-turns", "5", "--resume", "next" } },
        .{ &.{"hanu"}, &.{ "/opt/hanu", "--resume", "next" } },
        // A bare --resume, which opened the picker, takes no word that starts with a dash.
        .{ &.{ "hanu", "--resume", "--base-url", "http://gw/v1" }, &.{ "/opt/hanu", "--base-url", "http://gw/v1", "--resume", "next" } },
        .{ &.{ "hanu", "--theme", "light", "--resume" }, &.{ "/opt/hanu", "--theme", "light", "--resume", "next" } },
    };
    for (cases) |c| try testing.expectEqualDeep(c[1], try argv(a, "/opt/hanu", "/work/proj", c[0], "next", null, null));
    // A session of another project resumes in its own launch directory.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "-C", "/other/repo", "--theme", "light", "--resume", "next" }), try argv(a, "/opt/hanu", "/work/proj", &.{ "hanu", "--theme", "light" }, "next", "/other/repo", null));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "-C", "/other/repo", "--resume", "next" }), try argv(a, "/opt/hanu", "/work/proj", &.{ "hanu", "-C", "proj", "advisor" }, "next", "/other/repo", null));
}

test "a relaunch that cannot start names the session to resume by hand" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var out = Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    const args = [_][:0]const u8{ "hanu", "--theme", "light" };
    try testing.expectError(error.FileNotFound, execAs(ar.allocator(), testing.io, "/nonexistent/hanu", "/", &args, "next", null, null, &out.writer));
    try testing.expectEqualStrings("could not relaunch: FileNotFound · hanu --resume next\n", out.written());
}

test "relaunch names the checked project on the command line, never twice" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    // A process a relaunch started relaunches again: the old project goes.
    const words = try argv(ar.allocator(), "/opt/hanu", "/work", &.{ "hanu", "--resume", "prev", "--resume-project", "aaaa", "--theme", "light" }, "next", null, "bbbb");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "--theme", "light", "--resume", "next", "--resume-project", "bbbb" }), words);
}
