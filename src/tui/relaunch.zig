//! /resume: the command line that continues another session in this process.
//! The new process gets this launch's own words, so the gateway, key
//! variable and every other flag survive the switch; only what chose or
//! started the session is replaced by `--resume ID`.

const std = @import("std");
const builtin = @import("builtin");
const A = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;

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
/// since the process already runs in `cwd`. The role is dropped: `--resume`
/// restores it, and naming another one would fail with a role mismatch.
/// The initial prompt belonged to the session being left.
pub fn argv(a: A, exe: []const u8, cwd: []const u8, args: []const []const u8, id: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, exe);
    var i: usize = 1;
    if (i + 1 < args.len and (eql(u8, args[i], "-C") or eql(u8, args[i], "--cwd"))) {
        try out.appendSlice(a, &.{ "-C", cwd });
        i += 2;
    }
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

/// Replace this process with `hanu ... --resume ID`, once the session has
/// ended as /exit ends it: the runtime shut down, the terminal restored and
/// the exit line printed. The environment, the API key included, carries over.
pub fn exec(gpa: A, io: Io, cwd: []const u8, id: []const u8) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const exe = try std.process.executablePathAlloc(io, a);
    return std.process.replace(io, .{ .argv = try argv(a, exe, cwd, try own(a, io), id) });
}

/// This process's command line, read back from the system: main does not
/// hand its arguments to the TUI.
pub fn own(a: A, io: Io) ![]const []const u8 {
    switch (builtin.os.tag) {
        .linux => {
            const raw = try Io.Dir.cwd().readFileAlloc(io, "/proc/self/cmdline", a, .unlimited);
            // Every word ends in a NUL, the last one included.
            const words = if (std.mem.endsWith(u8, raw, "\x00")) raw[0 .. raw.len - 1] else raw;
            var out: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, words, 0);
            while (it.next()) |w| try out.append(a, w);
            return out.items;
        },
        .macos => {
            const Darwin = struct {
                extern "c" fn _NSGetArgc() *c_int;
                extern "c" fn _NSGetArgv() *[*][*:0]u8;
            };
            const words = Darwin._NSGetArgv().*[0..@intCast(Darwin._NSGetArgc().*)];
            const out = try a.alloc([]const u8, words.len);
            for (out, words) |*o, w| o.* = std.mem.span(w);
            return out;
        },
        else => @compileError("unsupported Hanu host"),
    }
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
    for (cases) |c| try testing.expectEqualDeep(c[1], try argv(a, "/opt/hanu", "/work/proj", c[0], "next"));
}
