//! A renderer and input source for the same runtime that a TUI can drive.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const View = struct {
    a: std.mem.Allocator,
    out: *Io.Writer,
    tty: ?*Io.Writer,
    host: []const u8,
    json: bool,
    fn emit(ptr: *anyopaque, e: rt.Report) !void {
        const v: *View = @ptrCast(@alignCast(ptr));
        var ar = std.heap.ArenaAllocator.init(v.a);
        defer ar.deinit();
        const a = ar.allocator();
        if (v.json or e == .answer) {
            if (v.json) try v.out.print("{f}\n", .{std.json.fmt(e, .{})}) else try v.out.print("{s}\n", .{try proto.printable(a, e.answer)});
            try v.out.flush();
        } else if (e == .diagnostic) std.log.warn("{s}", .{e.diagnostic});
        if (v.tty) |w| {
            switch (e) {
                .status => |s| try w.writeAll(try proto.status(a, s)),
                .cwd => |cwd| {
                    try w.writeAll(try proto.cwd(a, v.host, cwd));
                    try w.writeAll(try proto.title(a, try a.print("hanu · {s}", .{cwd})));
                },
                else => return,
            }
            try w.flush();
        }
    }
};
fn parse(line: []const u8) !rt.Command {
    return try rt.control(line) orelse .{ .steer = line };
}
fn input(r: *rt) Io.Cancelable!void {
    var buf: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(r.gpa);
    var overflow = false;
    while (true) {
        const n = Io.File.stdin().readStreaming(r.io, &.{&buf}) catch return;
        if (n == 0) return;
        for (buf[0..n]) |b| switch (b) {
            0x1b, 3, '\n' => {
                defer {
                    line.clearRetainingCapacity();
                    overflow = false;
                }
                if (b != '\n') {
                    r.post(.cancel) catch return;
                    continue;
                }
                const text = std.mem.trimEnd(u8, line.items, "\r");
                if (!overflow and text.len != 0) r.post(parse(text) catch continue) catch |err| if (err != error.QueueFull) return;
            },
            else => {
                if (line.items.len >= 65536) overflow = true;
                if (!overflow) line.append(r.gpa, b) catch return;
            },
        };
    }
}
// Only the process leader waits on signalfd. Relay process-directed INT delivered on an
// unblocked worker to that thread; the handler has no shared state and execve resets it.
fn relay(_: posix.SIG) callconv(.c) void {
    const pid = linux.getpid();
    if (linux.gettid() != pid) _ = linux.tgkill(pid, pid, .INT);
}
fn drive(r: *rt, msg: []const u8, mask: *const posix.sigset_t, done: posix.fd_t) anyerror!void {
    defer _ = linux.close(done); // pollable completion, including errors
    var old: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.UNBLOCK, mask, &old);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old, null);
    var reader = try r.io.concurrent(input, .{r});
    defer reader.cancel(r.io) catch {};
    const result = if (try rt.control(msg)) |cmd| r.post(cmd) else r.run(msg);
    try r.drainCommands();
    return result;
}
pub fn run(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, prompt: ?[]const u8, json: bool, out: *Io.Writer) !void {
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    var old: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &mask, &old);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old, null);
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.INT, &.{ .handler = .{ .handler = relay }, .mask = posix.sigemptyset(), .flags = linux.SA.RESTART }, &previous);
    defer posix.sigaction(.INT, &previous, null);
    const fd = try posix.signalfd(-1, &mask, linux.SFD.CLOEXEC);
    defer _ = linux.close(fd);
    const tty: ?Io.File = if (!json and try Io.File.stdout().isTty(io)) Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .write_only }) catch null else null;
    var tty_buf: [4096]u8 = undefined;
    var tw: Io.File.Writer = undefined;
    if (tty) |f| tw = f.writerStreaming(io, &tty_buf);
    defer if (tty) |f| {
        tw.interface.writeAll(proto.clear) catch {};
        tw.interface.flush() catch {};
        f.close(io);
    };
    var hostbuf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&hostbuf) catch "localhost";
    var view: View = .{ .a = gpa, .out = out, .tty = if (tty != null) &tw.interface else null, .host = host, .json = json };
    var engine = try rt.init(gpa, io, dir, env, cwd, opts, resuming, .{ .ptr = &view, .receive = View.emit });
    defer engine.deinit();
    if (json) {
        try out.print("{f}\n", .{std.json.fmt(.{ .session = opts.session_id, .head = @backingInt(engine.session.meta.head), .branch = engine.session.meta.branch, .branches = engine.session.meta.branches, .meter = engine.meter }, .{})});
    } else try out.print("[session {s}]\n", .{opts.session_id});
    try out.flush();
    try View.emit(&view, .{ .cwd = engine.session.meta.cwd });
    const msg = prompt orelse return View.emit(&view, .{ .status = .idle });
    try View.emit(&view, .{ .status = .idle });
    var ends: [2]posix.fd_t = undefined;
    if (linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.NoWakeDescriptor;
    defer _ = linux.close(ends[0]);
    var worker = io.concurrent(drive, .{ &engine, msg, &mask, ends[1] }) catch |err| {
        _ = linux.close(ends[1]);
        return err;
    };
    defer _ = worker.cancel(io) catch {};
    var poll = [_]posix.pollfd{ .{ .fd = fd, .events = posix.POLL.IN }, .{ .fd = ends[0], .events = posix.POLL.IN } };
    while (try posix.poll(&poll, -1) != 0 and poll[1].revents == 0) {
        var info: linux.signalfd_siginfo = undefined;
        _ = try posix.read(fd, std.mem.asBytes(&info));
        try engine.post(.cancel);
    }
    try worker.await(io);
}
test "headless compiles with only domain, runtime and terminal protocol" {
    _ = @import("hanu_model").NodeId.root;
    _ = rt;
    _ = proto;
}
test "busy headless commands share one control input" {
    try std.testing.expect((try parse("/retry off")).retry.? == false);
    try std.testing.expect((try parse("/cancel")) == .cancel);
    try std.testing.expectEqualStrings("next", (try parse("next")).steer);
}
