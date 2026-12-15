//! /resume: the command line that continues another session in this process.
//! The new process gets this launch's own words, so the gateway, key
//! variable and every other flag survive the switch; only what chose or
//! started the session is replaced by `--resume ID`.

const std = @import("std");
const A = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;
const rt = @import("hanu_runtime");

/// Options of an interactive run that take no value; every other option
/// takes one. A test in src/app/cli.zig keeps this in step with the parser.
pub const switches = [_][]const u8{ "-c", "--continue", "--json-events", "--hard-limits", "--store", "--no-store", "--auto-retry", "--no-auto-retry" };

/// What chose or started the session being left.
const chosen = [_][]const u8{ "-c", "--continue", "--resume", "-n", "--name", "--session-id", "-p" };

fn listed(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (eql(u8, w, word)) return true;
    return false;
}

/// `exe ... --resume ID` from this launch's `args`. `-C` is made absolute,
/// since the process already runs in `cwd`; a session of another project,
/// launched in `elsewhere`, gets `-C` to that directory instead. The role is
/// dropped: `--resume` restores it, and naming another one would fail with
/// a role mismatch. The initial prompt belonged to the session being left.
pub fn argv(a: A, exe: []const u8, cwd: []const u8, args: []const []const u8, id: []const u8, elsewhere: ?[]const u8) ![]const []const u8 {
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
        const end = if (listed(&switches, word)) i else @min(i + 1, args.len);
        if (!listed(&chosen, word)) try out.appendSlice(a, args[i - 1 .. end]);
        i = end;
    }
    try out.appendSlice(a, &.{ "--resume", id });
    return out.items;
}

/// The environment the new process gets, and the project directory /resume
/// checked, which that process refuses to resume outside of.
pub const Carry = struct { env: *const std.process.Environ.Map, project: []const u8 };

/// The process's environment with the checked project added.
pub fn environ(a: A, carry: Carry) !std.process.Environ.Map {
    var env = try carry.env.clone(a);
    try env.put(rt.inventory.resume_project_env, carry.project);
    return env;
}

/// Replace this process with `hanu ... --resume ID`, once the session has
/// ended as /exit ends it: the runtime shut down, the terminal restored and
/// the exit line printed. The environment, the API key included, carries over.
pub fn exec(gpa: A, io: Io, cwd: []const u8, args: []const [:0]const u8, id: []const u8, elsewhere: ?[]const u8, carry: ?Carry) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const exe = try std.process.executablePathAlloc(io, a);
    const words = try a.alloc([]const u8, args.len);
    for (words, args) |*w, arg| w.* = arg;
    const env = if (carry) |c| try environ(a, c) else null;
    return std.process.replace(io, .{ .argv = try argv(a, exe, cwd, words, id, elsewhere), .environ_map = if (env) |*e| e else null });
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
        .{ &.{ "hanu", "--resume", "prev", "--theme", "light", "--", "-starts with a dash" }, &.{ "/opt/hanu", "--theme", "light", "--resume", "next" } },
        .{ &.{ "hanu", "agent", "--session-id", "fixed", "hello", "--max-turns", "5" }, &.{ "/opt/hanu", "--max-turns", "5", "--resume", "next" } },
        .{ &.{"hanu"}, &.{ "/opt/hanu", "--resume", "next" } },
    };
    for (cases) |c| try testing.expectEqualDeep(c[1], try argv(a, "/opt/hanu", "/work/proj", c[0], "next", null));
    // A session of another project resumes in its own launch directory.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "-C", "/other/repo", "--theme", "light", "--resume", "next" }), try argv(a, "/opt/hanu", "/work/proj", &.{ "hanu", "--theme", "light" }, "next", "/other/repo"));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "-C", "/other/repo", "--resume", "next" }), try argv(a, "/opt/hanu", "/work/proj", &.{ "hanu", "-C", "proj", "advisor" }, "next", "/other/repo"));
}

test "relaunch passes the checked project in the environment" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var base = std.process.Environ.Map.init(ar.allocator());
    try base.put("HANU_API_KEY", "k");
    const env = try environ(ar.allocator(), .{ .env = &base, .project = "aaaa" });
    try testing.expectEqualStrings("aaaa", env.get(rt.inventory.resume_project_env).?);
    try testing.expectEqualStrings("k", env.get("HANU_API_KEY").?);
    try testing.expectEqual(null, base.get(rt.inventory.resume_project_env));
}
