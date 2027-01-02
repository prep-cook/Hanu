//! A renderer and input source for the same runtime that a TUI can drive.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Controller = @import("controller.zig");
const HeadlessHost = @import("host.zig");
const Signals = @import("signals.zig");
pub const input = @import("input.zig");

pub const Launch = struct {
    version: []const u8,
    heartbeat_ms: ?u64 = null,
    heartbeat_fd: ?posix.fd_t = null,
    handoff: bool = true,
    handoff_dir: ?[]const u8 = null,
    handoff_note: bool = false,
    resumed: bool = false,
    forked_from: ?[]const u8 = null,
    started: ?*bool = null,
    prompt: ?[]const u8 = null,
    images: []const []const u8 = &.{},
    json: bool = false,
    in: Io.File = Io.File.stdin(),
    out: *Io.Writer,
    err: *Io.Writer,
};

pub fn startCode(err: anyerror) u8 {
    return switch (err) {
        error.MissingCredential => 77,
        error.BudgetExhausted => 3,
        error.InvalidCommand, error.TuiOnly, error.CostUnenforceable, error.InvalidRunLimit, error.CrossWorktree => 2,
        else => 1,
    };
}

pub fn writeStartError(out: *Io.Writer, err: anyerror) !void {
    try writeStartMessage(out, err, @errorName(err));
}

pub fn writeStartMessage(out: *Io.Writer, err: anyerror, message: []const u8) !void {
    try HeadlessHost.writeJson(out, .{ .start_error = .{ .schema = HeadlessHost.schema, .code = @errorName(err), .message = message } });
}

fn drive(c: *Controller, launch: Launch, control: ?rt.Command, mask: *const posix.sigset_t, done: posix.fd_t, arena: std.mem.Allocator, started: *bool) !u8 {
    defer Io.Threaded.closeFd(done); // pollable completion, including errors
    const old = try Signals.changeMask(posix.SIG.UNBLOCK, mask);
    defer Signals.restoreMask(&old);
    const r = c.r;
    defer c.flushFeedback();
    defer c.shutdownFiles();
    defer if (c.handoff) |info| info.cancel(r.io);
    try c.v.start(r, launch.version, launch.resumed, launch.forked_from, c.handoff);
    started.* = true;
    if (r.session.environment_changed) {
        if (launch.json) {
            try r.report(.{ .diagnostic = rt.environment_notice });
        } else {
            try c.v.err.writeAll(rt.environment_notice ++ "\n");
            try c.v.err.flush();
        }
    }
    if (r.opts.limits.max_turns == 0 or r.opts.limits.max_cost_microusd == 0 or r.opts.limits.timeout_ms == 0) try r.observeLimits(!c.active);
    try HeadlessHost.emit(c.v, .{ .cwd = r.position().cwd });
    try HeadlessHost.emit(c.v, .{ .status = .idle });
    if (!launch.json and launch.prompt == null) return 0;
    if (c.handoff) |info| info.probe(arena, r);
    var timer = if (r.opts.limits.timeout_ms) |ms| try r.io.concurrent(Controller.deadline, .{ c, ms }) else null;
    defer if (timer) |*f| f.cancel(r.io);
    var initial_code: u8 = 0;
    if (control) |cmd| {
        try r.post(cmd);
        r.drainCommands() catch |err| {
            try HeadlessHost.emit(c.v, .{ .diagnostic = @errorName(err) });
            if (launch.json) std.log.warn("{t}", .{err}); // the plain diagnostic is on stderr already
            initial_code = HeadlessHost.Outcome.of(err, null).code;
        };
    }
    if (launch.json) {
        const prompt = if (control == null) launch.prompt else null;
        var reader = if (try launch.in.isTty(r.io)) blk: {
            c.finishInput();
            break :blk null;
        } else try r.io.concurrent(input.read, .{ c, launch.in });
        errdefer if (reader) |*f| f.cancel(r.io) catch {};
        const code = try c.driveJson(prompt);
        if (reader) |*f| f.cancel(r.io) catch |err| if (err != error.Canceled) return err;
        c.v.turn_lock.lockUncancelable(r.io);
        defer c.v.turn_lock.unlock(r.io);
        if (c.expired and r.opts.limits.hard) return 124;
        return if (c.turn_id == 0) initial_code else code;
    }
    if (control != null) return initial_code;
    const prompt = launch.prompt orelse return 0;
    const code = try c.turn(prompt);
    if (unread(r.io, launch.in) and c.v.stream_lock.tryLock()) {
        defer c.v.stream_lock.unlock(r.io);
        c.v.tryLine("warning: stdin was not read\n");
    }
    r.drainCommands() catch |err| if (code == 0) return err;
    return code;
}

/// Whether a pipe holds bytes nobody read. Asks the kernel; never reads or waits.
fn unread(io: Io, file: Io.File) bool {
    // std defines no FIONREAD for Darwin.
    const code = if (@import("builtin").os.tag.isDarwin()) 0x4004667f else posix.T.FIONREAD;
    var count: c_int = 0;
    const res = io.operate(.{ .device_io_control = .{ .file = file, .code = code, .arg = &count } }) catch return false;
    if (res.device_io_control < 0 or count <= 0) return false;
    return (file.stat(io) catch return false).kind == .named_pipe;
}

pub fn run(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, launch: Launch) !u8 {
    var local = false;
    const started = launch.started orelse &local;
    var commanded = false;
    return runSession(gpa, io, dir, env, cwd, opts, launch, started, &commanded) catch |err| {
        if (!started.* and (launch.forked_from != null or (if (opts.storing) |at| at.* else false))) return err;
        if ((err == error.WriteFailed and !commanded) or
            (!started.* and launch.resumed and (err == error.SessionRunning or rt.inventory.Issue.from(err) != null))) return err;
        std.log.warn("session {s}: {t}", .{ opts.session_id, err });
        if (!started.* and launch.json) {
            try writeStartError(launch.out, err);
            return startCode(err);
        }
        return HeadlessHost.failureCode(HeadlessHost.Outcome.of(err, null).code, commanded);
    };
}

fn runSession(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, launch: Launch, started: *bool, commanded: *bool) !u8 {
    if (opts.limits.max_cost_microusd != null and opts.price == null) {
        try launch.err.writeAll("warning: model price unknown; cost limit cannot be enforced\n");
        try launch.err.flush();
    }
    const control = if (launch.prompt) |prompt| try rt.control(prompt) else null;
    var signals = try Signals.init();
    defer signals.deinit();
    const tty: ?Io.File = if (!launch.json and try Io.File.stdout().isTty(io)) Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .write_only }) catch null else null;
    var tty_buf: [4096]u8 = undefined;
    var tw: Io.File.Writer = undefined;
    if (tty) |f| tw = f.writerStreaming(io, &tty_buf);
    defer if (tty) |f| {
        tw.interface.writeAll(proto.clear) catch {};
        tw.interface.flush() catch {};
        f.close(io);
    };
    const uts = posix.uname();
    var progress: Signals.Progress = .{};
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Signals.Output.init(io, launch.out, &progress, &out_buf);
    var err_out = Signals.Output.init(io, launch.err, &progress, &err_buf);
    // The engine borrows this observer through shutdown.
    var view: HeadlessHost = .{
        .a = gpa,
        .io = io,
        .out = &out.writer,
        .err = &err_out.writer,
        .tty = if (tty != null) &tw.interface else null,
        .host = proto.host(std.mem.sliceTo(&uts.nodename, 0)),
        .json = launch.json,
        .limits = HeadlessHost.Limits.of(opts.limits, opts.price != null),
        .heartbeat = .{ .ms = launch.heartbeat_ms, .fd = launch.heartbeat_fd },
    };
    defer view.call.deinit(gpa);
    defer view.answer.deinit(gpa);
    var noninteractive = opts;
    noninteractive.interactive = false;
    noninteractive.defer_navigation = launch.json;
    // A JSON controller can send replies over a pipe or socket. Never probe for pending input.
    noninteractive.live_steering = launch.json and if (launch.in.stat(io)) |stat| switch (stat.kind) {
        .file, .character_device => false,
        else => true,
    } else |_| true;
    var engine = rt.init(gpa, io, dir, env, cwd, noninteractive, launch.resumed, view.observer()) catch |err| {
        if (launch.resumed and err == error.WouldBlock) return error.SessionRunning;
        return err;
    };
    defer engine.deinit();
    defer commanded.* = engine.commanded;
    var run_arena = std.heap.ArenaAllocator.init(gpa);
    defer run_arena.deinit();
    var c: Controller = .{ .r = &engine, .v = &view, .images = launch.images, .active = launch.prompt != null and control == null };
    defer c.deinit();
    var export_run: rt.HandoffRun = undefined;
    const note = launch.handoff_note and !opts.limits.hard;
    if (launch.handoff or note) {
        const a = run_arena.allocator();
        if (rt.HandoffRun.init(a, &engine, cwd, launch.handoff_dir)) |info| {
            export_run = info;
            if (launch.handoff) c.handoff = &export_run;
            if (note) engine.note_file = info.prepareNote(a, io) catch |err| blk: {
                std.log.warn("handoff note: {t}", .{err});
                break :blk null;
            };
        } else |err| c.handoff_error = @errorName(err);
    }
    const ends = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return error.NoWakeDescriptor;
    defer Io.Threaded.closeFd(ends[0]);
    var worker = blk: {
        errdefer Io.Threaded.closeFd(ends[1]);
        try signals.source.watch(ends[0], &signals.mask);
        break :blk try io.concurrent(drive, .{ &c, launch, control, &signals.mask, ends[1], run_arena.allocator(), started });
    };
    defer _ = worker.cancel(io) catch {};
    const first = try signals.source.interrupted(-1) orelse return worker.await(io);
    try c.interrupt();
    var shutdown: Signals.Shutdown = .{ .first = first };
    var next: ?posix.SIG = null;
    while (true) {
        const now = Io.Clock.awake.now(io).toMilliseconds();
        // A blocked write cannot be joined. Only bypass the worker after
        // closing admission and observing the supervisor's final reap.
        if (shutdown.exitCode(now, engine.stopCommands(), next, &progress)) |status| std.process.exit(status);
        if (shutdown.expired(now)) c.finish_timeout.set(io);
        next = signals.source.interrupted(shutdown.wait_ms) catch |err| switch (err) {
            error.Timeout => {
                next = null;
                continue;
            },
            else => return err,
        };
        if (next == null) break;
    }
    _ = worker.await(io) catch {};
    return Signals.code(first);
}

test {
    _ = @import("headless_test.zig");
}
