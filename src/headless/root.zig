//! A renderer and input source for the same runtime that a TUI can drive.
const std = @import("std");
const Io = std.Io;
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
        if (v.json) {
            try std.json.Stringify.value(e, .{}, v.out);
            try v.out.writeByte('\n');
            try v.out.flush();
        } else if (e == .answer) {
            var ar = std.heap.ArenaAllocator.init(v.a);
            defer ar.deinit();
            try v.out.writeAll(try proto.printable(ar.allocator(), e.answer));
            try v.out.writeByte('\n');
            try v.out.flush();
        }
        if (v.tty) |w| {
            var ar = std.heap.ArenaAllocator.init(v.a);
            defer ar.deinit();
            const a = ar.allocator();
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
    if (std.mem.eql(u8, line, "/clear")) return .clear;
    if (std.mem.eql(u8, line, "/cancel")) return .cancel;
    if (std.mem.eql(u8, line, "/retry") or std.mem.eql(u8, line, "/retry status")) return .{ .retry = null };
    if (std.mem.cutPrefix(u8, line, "/retry ")) |v| return .{ .retry = if (std.mem.eql(u8, v, "on")) true else if (std.mem.eql(u8, v, "off")) false else return error.InvalidCommand };
    if (std.mem.cutPrefix(u8, line, "/rewind ")) |v| return .{ .rewind = @fromBackingInt(try std.fmt.parseUnsigned(u64, v, 10)) };
    if (std.mem.cutPrefix(u8, line, "/branch ")) |v| {
        const args = std.mem.cutScalar(u8, v, ' ') orelse return error.InvalidCommand;
        return .{ .branch = .{ .name = args[0], .head = @fromBackingInt(try std.fmt.parseUnsigned(u64, args[1], 10)) } };
    }
    return .{ .steer = line };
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
            0x1b, 3 => {
                r.post(.cancel) catch return;
                line.clearRetainingCapacity();
                overflow = false;
            },
            '\n' => {
                const text = std.mem.trimEnd(u8, line.items, "\r");
                if (!overflow and text.len != 0) {
                    const cmd = parse(text) catch {
                        line.clearRetainingCapacity();
                        continue;
                    };
                    r.post(cmd) catch |err| if (err != error.QueueFull) return;
                }
                line.clearRetainingCapacity();
                overflow = false;
            },
            else => {
                if (line.items.len >= 65536) overflow = true;
                if (!overflow) line.append(r.gpa, b) catch return;
            },
        };
    }
}
fn interrupt(r: *rt, file: Io.File) Io.Cancelable!void {
    var buf: [128]u8 = undefined;
    while (true) {
        const n = file.readStreaming(r.io, &.{&buf}) catch return;
        if (n != buf.len) return;
        r.post(.cancel) catch return;
    }
}
/// Handle OS interrupt via an owned descriptor rather than a process-global signal callback.
pub fn run(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, prompt: ?[]const u8, json: bool, out: *Io.Writer) !void {
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, .INT);
    var old: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, &old);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &old, null);
    const fd = try std.posix.signalfd(-1, &mask, std.os.linux.SFD.CLOEXEC);
    const sig: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer sig.close(io);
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
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const snap = try engine.session.snapshot(ar.allocator());
    if (json) {
        try std.json.Stringify.value(.{ .session = opts.session_id, .head = @backingInt(engine.session.meta.head) }, .{}, out);
        try out.writeByte('\n');
    } else try out.print("[session {s}]\n", .{opts.session_id});
    try out.flush();
    try View.emit(&view, .{ .cwd = snap.shell.cwd });
    var group: Io.Group = .init;
    defer group.cancel(io);
    if (prompt != null) {
        try group.concurrent(io, interrupt, .{ &engine, sig });
        try group.concurrent(io, input, .{&engine});
    }
    try View.emit(&view, .{ .status = .idle });
    if (prompt) |msg| try engine.run(msg);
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
