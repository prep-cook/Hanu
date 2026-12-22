//! The command line that continues a session in this process: another one from
//! /resume, or the same one from Restart now and /tui.
//! The new process gets the options the parser kept from this launch, so the
//! gateway, key variable and every other flag survive the switch; what chose
//! or started the session gives way to `--resume ID`, with the project /resume
//! checked in `--resume-project` and the /model or /effort choice of a
//! reopened session in `--resume-choice`, options only this command line carries.

const std = @import("std");
const A = std.mem.Allocator;
const Io = std.Io;

/// What this launch's command line carries into the next process.
pub const Carry = struct {
    /// `-C` or `--cwd` was given.
    moved: bool = false,
    /// The options the parser kept for config, as they were spelled. It
    /// leaves out `-C`, the role, the initial prompt and every option that
    /// chose or started the session: `-c`, `--fork`, `--resume` and its id,
    /// `--resume-project`, `-n` and `--session-id`.
    flags: []const []const u8 = &.{},
};

/// What the person chose in this session with /model or /effort.
pub const Chosen = struct { model: bool = false, effort: bool = false };

/// What a relaunch continues with once this session has ended.
pub const Next = struct {
    id: []const u8,
    /// Its launch directory, when it belongs to another project.
    dir: ?[]const u8 = null,
    /// Its project directory, which the new process checks it still reaches.
    project: ?[]const u8 = null,
    /// A /model or /effort choice, as JSON. Only for the same session.
    choice: ?[]const u8 = null,

    /// Whether this is session `id` of this project: another project's can have the same id.
    pub fn reopens(n: Next, id: []const u8) bool {
        return n.dir == null and std.mem.eql(u8, n.id, id);
    }

    pub fn free(n: Next, gpa: A) void {
        for ([_]?[]const u8{ n.id, n.dir, n.project, n.choice }) |b| if (b) |bytes| gpa.free(bytes);
    }
};

/// `exe ... --resume ID` from what this launch `carry`s. `-C` is made
/// absolute, since the process already runs in `cwd`; a session of another
/// project, launched in `elsewhere`, gets `-C` to that directory instead. The
/// role is dropped: `--resume` restores it, and naming another one would fail
/// with a role mismatch. `project`, the project directory /resume checked, is
/// one the new process refuses to resume outside of.
pub fn argv(a: A, exe: []const u8, cwd: []const u8, carry: Carry, next: Next) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, exe);
    if (carry.moved or next.dir != null) try out.appendSlice(a, &.{ "-C", next.dir orelse cwd });
    try out.appendSlice(a, carry.flags);
    try out.appendSlice(a, &.{ "--resume", next.id });
    if (next.project) |p| try out.appendSlice(a, &.{ "--resume-project", p });
    if (next.choice) |c| try out.appendSlice(a, &.{ "--resume-choice", c });
    return out.items;
}

/// Replace this process with `hanu ... --resume ID`, once the session has
/// ended as /exit ends it: the runtime shut down, the terminal restored and
/// the exit line printed. The environment, the API key included, carries over.
/// Returns only on failure, which the caller reports.
pub fn exec(gpa: A, io: Io, cwd: []const u8, carry: Carry, next: Next) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const exe = try std.process.executablePathAlloc(io, ar.allocator());
    // Io opened this for the null streams of children, without CLOEXEC: the
    // new process would inherit one more on every relaunch.
    const shared: *Io.Threaded = @ptrCast(@alignCast(io.userdata));
    if (shared.null_file.fd >= 0) _ = std.posix.system.fcntl(shared.null_file.fd, std.posix.F.SETFD, @as(u32, std.posix.FD_CLOEXEC));
    return execAs(ar.allocator(), io, exe, cwd, carry, next);
}

fn execAs(a: A, io: Io, exe: []const u8, cwd: []const u8, carry: Carry, next: Next) !void {
    return std.process.replace(io, .{ .argv = try argv(a, exe, cwd, carry, next) });
}

const testing = std.testing;

test "relaunch passes the kept flags in order, -C made absolute, and the session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const flags: []const []const u8 = &.{ "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "--store", "--model", "gpt-6.2-sol" };
    const Case = struct { Carry, ?[]const u8, []const []const u8 };
    const cases = [_]Case{
        .{ .{ .moved = true, .flags = flags }, null, &.{ "/opt/hanu", "-C", "/work/proj", "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "--store", "--model", "gpt-6.2-sol", "--resume", "next" } },
        .{ .{ .flags = flags }, null, &.{ "/opt/hanu", "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "--store", "--model", "gpt-6.2-sol", "--resume", "next" } },
        .{ .{}, null, &.{ "/opt/hanu", "--resume", "next" } },
        // A session of another project resumes in its own launch directory.
        .{ .{ .flags = &.{ "--theme", "light" } }, "/other/repo", &.{ "/opt/hanu", "-C", "/other/repo", "--theme", "light", "--resume", "next" } },
        .{ .{ .moved = true }, "/other/repo", &.{ "/opt/hanu", "-C", "/other/repo", "--resume", "next" } },
    };
    for (cases) |c| try testing.expectEqualDeep(c[2], try argv(a, "/opt/hanu", "/work/proj", c[0], .{ .id = "next", .dir = c[1] }));
}

test "a relaunch that cannot start or allocate returns the error" {
    const carry: Carry = .{ .flags = &.{ "--theme", "light" } };
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    try testing.expectError(error.FileNotFound, execAs(ar.allocator(), testing.io, "/nonexistent/hanu", "/", carry, .{ .id = "next" }));
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, execAs(failing.allocator(), testing.io, "/nonexistent/hanu", "/", carry, .{ .id = "next" }));
}

test "relaunch names the checked project and the choice on the command line, after the session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const words = try argv(ar.allocator(), "/opt/hanu", "/work", .{ .flags = &.{ "--theme", "light" } }, .{ .id = "next", .project = "bbbb", .choice = "{}" });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/opt/hanu", "--theme", "light", "--resume", "next", "--resume-project", "bbbb", "--resume-choice", "{}" }), words);
}
