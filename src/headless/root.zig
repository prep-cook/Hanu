//! A renderer and input source for the same runtime that a TUI can drive.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");

const View = struct {
    a: std.mem.Allocator,
    out: *Io.Writer,
    tty: ?*Io.Writer,
    host: []const u8,
    json: bool,
    terminal_status: ?std.meta.Tag(m.ProgramStatus) = null,
    turn_usage: m.MeterSnapshot = .{},
    // Execution is serial. Only retain the most recent call, never borrowed
    // preview bytes: runtime repeats tool_call immediately before tool_started.
    call: std.ArrayList(u8) = .empty,
    id_len: usize = 0,

    fn line(v: *View, a: std.mem.Allocator, text: []const u8) !void {
        try v.out.writeAll(try proto.printable(a, text));
        try v.out.writeByte('\n');
    }

    fn plain(v: *View, a: std.mem.Allocator, e: rt.Report) !void {
        const text = switch (e) {
            .tool_call => |c| {
                v.call.clearRetainingCapacity();
                try v.call.appendSlice(v.a, c.call_id); // provider caps IDs at 256 bytes
                v.id_len = c.call_id.len;
                const cmd = c.args.command;
                if (cmd.len <= 4096) return v.call.appendSlice(v.a, cmd);
                var end: usize = 4096 - "…".len;
                while (end > 0 and cmd[end] & 0xc0 == 0x80) end -= 1;
                try v.call.appendSlice(v.a, cmd[0..end]);
                return v.call.appendSlice(v.a, "…");
            },
            .rollback => return v.call.clearRetainingCapacity(),
            .tool_summary => |r| blk: {
                defer v.call.clearRetainingCapacity();
                const bytes = v.call.items;
                const match = bytes.len >= v.id_len and std.mem.eql(u8, bytes[0..v.id_len], r.id);
                break :blk try m.feedback.toolLine(a, .{
                    .call_id = r.id,
                    .command = if (match) bytes[v.id_len..] else "",
                    .state = m.CallState.terminal(r.code, r.timed_out, r.cancelled),
                    .code = r.code,
                    .bytes = r.bytes,
                    .ms = r.ms,
                    .archive = r.archive,
                    .log_incomplete = r.log_incomplete,
                });
            },
            .answer => |answer| answer,
            .background_result => |result| try m.feedback.background(a, result),
            .effects_unknown => |lost| try m.feedback.unknownBackground(a, lost.bg_id),
            .turn_incomplete => |turn| {
                v.call.clearRetainingCapacity();
                if (turn.text.len != 0) try v.line(a, turn.text);
                try v.line(a, try a.print("[" ++ m.feedback.incomplete ++ " · {s}]", .{turn.reason}));
                for (turn.calls) |call| try v.line(a, try m.feedback.toolLine(a, .{
                    .call_id = call.call_id,
                    .command = call.args.command,
                    .state = .not_started,
                }));
                return;
            },
            .interrupted => |event| try m.feedback.interrupted(a, event),
            .reconciled => |nav| blk: {
                v.call.clearRetainingCapacity();
                break :blk try a.print("[/{t}] branch={s} head=#{d} · " ++ m.feedback.navigation, .{ nav.action, nav.branch, @backingInt(nav.head) });
            },
            .effects_resolved => |ack| try a.print("[effects acknowledged: {d}] branch={s} head=#{d} · " ++ m.feedback.workspace, .{ ack.cleared, ack.branch, @backingInt(ack.head) }),
            .status => |st| switch (st) {
                .done => |done| try a.print("[done] {s}", .{done.msg orelse return}),
                .blocked => |blocked| try a.print("[blocked: {t}] {s}", .{ blocked.kind, blocked.msg orelse "" }),
                .@"error" => |err| try a.print("[error] {s}", .{err.msg orelse ""}),
                .idle, .working => return,
            },
            .context_edited => |edit| if (m.feedback.editWarning(edit)) |warning|
                try a.print("[warning] {s} · {s} in TUI · execution facts remain in session.jsonl", .{ try m.feedback.editSummary(a, edit), warning })
            else
                try m.feedback.editSummary(a, edit),
            .budget => |b| try a.print("[budget] {s} · input share {s}", .{ try m.feedback.budgetSummary(a, b), try m.feedback.inputShare(a, b) }),
            .diagnostic => |msg| return std.log.warn("{s}", .{try proto.printable(a, msg)}),
            else => return,
        };
        try v.line(a, text);
    }

    fn emit(ptr: *anyopaque, e: rt.Report) !void {
        if (e == .published) return; // frontend bookkeeping, not part of the headless output
        const v: *View = @ptrCast(@alignCast(ptr));
        if (v.json and e == .status) switch (e.status) {
            .done, .blocked, .@"error" => v.terminal_status = std.meta.activeTag(e.status),
            .working => v.terminal_status = null, // a settlement pause can precede work
            .idle => {},
        };
        var ar = std.heap.ArenaAllocator.init(v.a);
        defer ar.deinit();
        const a = ar.allocator();
        if (v.json) try v.out.print("{f}\n", .{std.json.fmt(e, .{})}) else try v.plain(a, e);
        try v.out.flush();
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

    fn writeResult(v: *View, outcome: anyerror!void, duration_ms: u64, session_id: []const u8) !void {
        const status = if (outcome == error.Canceled) "cancelled" else if (v.terminal_status) |tag| @tagName(tag) else if (outcome) |_| "idle" else |_| "error";
        try v.out.print("{f}\n", .{std.json.fmt(.{ .result = .{
            .schema = 1,
            .status = status,
            .input_tokens = v.turn_usage.input,
            .output_tokens = v.turn_usage.output,
            .duration_ms = duration_ms,
            .session_id = session_id,
        } }, .{})});
        try v.out.flush();
    }
};

fn parse(line: []const u8) !rt.Command {
    return try rt.control(line) orelse .{ .steer = line };
}

fn input(r: *rt) error{TuiOnly}!void {
    var buf: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(r.gpa);
    var overflow = false;
    var refused = false;
    while (true) {
        const n = Io.File.stdin().readStreaming(r.io, &.{&buf}) catch break;
        if (n == 0) break;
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
                if (overflow or text.len == 0) continue;
                const command = parse(text) catch |err| switch (err) {
                    error.TuiOnly => {
                        // Reject the line, not the rest of stdin (notably a later /cancel).
                        refused = true;
                        continue;
                    },
                    else => .invalid_control,
                };
                r.post(command) catch |err| if (err != error.QueueFull) return;
            },
            else => {
                if (line.items.len >= 65536) overflow = true;
                if (!overflow) line.append(r.gpa, b) catch return;
            },
        };
    }
    if (refused) return error.TuiOnly;
}

// The source is owned by this run. Neither handler borrows a descriptor or a Runtime.
const Interrupt = switch (builtin.os.tag) {
    .linux => struct {
        fds: [2]posix.pollfd,

        // Relay process-directed INT delivered on an unblocked worker to the
        // process leader waiting on signalfd. execve resets this handler.
        fn handler(_: posix.SIG) callconv(.c) void {
            const pid = linux.getpid();
            if (linux.gettid() != pid) _ = linux.tgkill(pid, pid, .INT);
        }

        fn changeMask(how: u32, set: *const posix.sigset_t) !posix.sigset_t {
            var old: posix.sigset_t = undefined;
            posix.sigprocmask(how, set, &old);
            return old;
        }

        fn open(mask: *const posix.sigset_t) !@This() {
            const fd = try posix.signalfd(-1, mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
            return .{ .fds = .{ .{ .fd = fd, .events = posix.POLL.IN }, undefined } };
        }

        fn watch(s: *@This(), done: posix.fd_t, _: *const posix.sigset_t) !void {
            s.fds[1] = .{ .fd = done, .events = posix.POLL.IN };
        }

        fn interrupted(s: *@This()) !bool {
            var info: linux.signalfd_siginfo = undefined;
            while (try posix.poll(&s.fds, -1) != 0 and s.fds[0].revents != 0) {
                const done = s.fds[1].revents != 0;
                // Completion wins, but a pending INT must not escape into the restored action.
                while (posix.read(s.fds[0].fd, std.mem.asBytes(&info))) |n| {
                    if (n != @sizeOf(linux.signalfd_siginfo)) return error.InterruptWaitFailed;
                    if (!done) return true;
                } else |err| if (err != error.WouldBlock) return err;
                if (done) return false;
            }
            return false;
        }

        fn close(s: @This(), _: *const posix.sigset_t) void {
            _ = linux.close(s.fds[0].fd);
        }

        test "completion wins over a simultaneous SIGINT and leaves no pending record" {
            var mask = posix.sigemptyset();
            posix.sigaddset(&mask, .INT);
            const old = try changeMask(posix.SIG.BLOCK, &mask);
            defer restoreMask(&old);
            var source = try open(&mask);
            defer source.close(&mask);
            const ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
            defer Io.Threaded.closeFd(ends[0]);
            Io.Threaded.closeFd(ends[1]);
            try source.watch(ends[0], &mask);
            try posix.raise(.INT);
            try std.testing.expect(!try source.interrupted());
            var info: linux.signalfd_siginfo = undefined;
            try std.testing.expectError(error.WouldBlock, posix.read(source.fds[0].fd, std.mem.asBytes(&info)));
        }
    },
    .macos => struct {
        const c = std.c;

        fd: posix.fd_t,

        // Catch, don't ignore: execve must restore SIG_DFL in Bash.
        fn handler(_: posix.SIG) callconv(.c) void {}

        fn changeMask(how: c_int, set: *const posix.sigset_t) !posix.sigset_t {
            var old: posix.sigset_t = undefined;
            if (c.pthread_sigmask(how, set, &old) != 0) return error.SignalMaskFailed;
            return old;
        }

        fn open(_: *const posix.sigset_t) !@This() {
            const fd = c.kqueue();
            if (fd < 0) return error.NoWakeDescriptor;
            errdefer Io.Threaded.closeFd(fd);
            while (true) switch (posix.errno(c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)))) {
                .SUCCESS => break,
                .INTR => continue,
                else => return error.NoWakeDescriptor,
            };
            // Subscribe before session recovery and the first flush, not just before the worker.
            const source: @This() = .{ .fd = fd };
            _ = try source.kevent(&.{.{
                .ident = @backingInt(posix.SIG.INT),
                .filter = c.EVFILT.SIGNAL,
                .flags = c.EV.ADD | c.EV.CLEAR,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }}, &.{});
            return source;
        }

        fn kevent(s: @This(), changes: []const posix.Kevent, events: []posix.Kevent) !usize {
            while (true) {
                const n = c.kevent(s.fd, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), null);
                switch (posix.errno(n)) {
                    .SUCCESS => return @intCast(n),
                    .INTR => continue,
                    else => return error.InterruptWaitFailed,
                }
            }
        }

        fn watch(s: @This(), done: posix.fd_t, mask: *const posix.sigset_t) !void {
            _ = try s.kevent(&.{.{
                .ident = @intCast(done),
                .filter = c.EVFILT.READ,
                .flags = c.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }}, &.{});
            _ = try changeMask(posix.SIG.UNBLOCK, mask);
        }

        fn interrupted(s: @This()) !bool {
            var events: [2]posix.Kevent = undefined;
            while (true) {
                // A pipe EOF wins even if INT was first in the batch.
                const n = try s.kevent(&.{}, &events);
                var failed = false;
                var signal = false;
                for (events[0..n]) |event| {
                    if (event.flags & c.EV.ERROR != 0) {
                        failed = true;
                    } else switch (event.filter) {
                        c.EVFILT.READ => return false,
                        c.EVFILT.SIGNAL => signal = true,
                        else => unreachable,
                    }
                }
                if (failed) return error.InterruptWaitFailed;
                if (signal) return true;
            }
        }

        fn close(s: @This(), mask: *const posix.sigset_t) void {
            // Block across teardown and restoration of the saved disposition.
            _ = changeMask(posix.SIG.BLOCK, mask) catch |err| std.log.err("blocking SIGINT: {t}", .{err});
            Io.Threaded.closeFd(s.fd); // removes all filters, even after a partial add
        }
    },
    else => @compileError("unsupported headless signal source"),
};

fn restoreMask(old: *const posix.sigset_t) void {
    _ = Interrupt.changeMask(posix.SIG.SETMASK, old) catch |err| std.log.err("restoring signal mask: {t}", .{err});
}

fn drive(r: *rt, v: *View, msg: []const u8, mask: *const posix.sigset_t, done: posix.fd_t) anyerror!void {
    defer Io.Threaded.closeFd(done); // pollable completion, including errors
    const old = try Interrupt.changeMask(posix.SIG.UNBLOCK, mask);
    defer restoreMask(&old);
    const control = try rt.control(msg);
    var reader = try r.io.concurrent(input, .{r});
    const result = if (control) |cmd| r.post(cmd) else blk: {
        const start = if (v.json) Io.Clock.awake.now(r.io) else null;
        const outcome = r.run(.human, msg);
        if (start) |at| {
            const ms = at.durationTo(Io.Clock.awake.now(r.io)).toMilliseconds();
            v.writeResult(outcome, @intCast(ms), r.opts.session_id) catch |err| std.log.warn("writing result: {t}", .{err});
        }
        break :blk outcome;
    };
    const read = reader.cancel(r.io);
    try r.drainCommands();
    try result;
    return read;
}

pub fn run(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, env: *const std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, prompt: ?[]const u8, json: bool, out: *Io.Writer) !void {
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const old = try Interrupt.changeMask(posix.SIG.BLOCK, &mask);
    defer restoreMask(&old);
    var previous: posix.Sigaction = undefined;
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Interrupt.handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    if (posix.errno(posix.system.sigaction(.INT, &action, &previous)) != .SUCCESS) return error.SignalActionFailed;
    defer posix.sigaction(.INT, &previous, null);
    var source = try Interrupt.open(&mask);
    defer source.close(&mask);
    const tty: ?Io.File = if (!json and try Io.File.stdout().isTty(io)) Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .write_only }) catch null else null;
    var tty_buf: [4096]u8 = undefined;
    var tw: Io.File.Writer = undefined;
    if (tty) |f| tw = f.writerStreaming(io, &tty_buf);
    defer if (tty) |f| {
        tw.interface.writeAll(proto.clear) catch {};
        tw.interface.flush() catch {};
        f.close(io);
    };
    const uts = posix.uname();
    const host = proto.host(std.mem.sliceTo(&uts.nodename, 0));
    var view: View = .{
        .a = gpa,
        .out = out,
        .tty = if (tty != null) &tw.interface else null,
        .host = host,
        .json = json,
    };
    defer view.call.deinit(gpa);
    var noninteractive = opts;
    noninteractive.interactive = false;
    var engine = try rt.init(gpa, io, dir, env, cwd, noninteractive, resuming, .{
        .ptr = &view,
        .receive = View.emit,
        .turn_meter = if (json) &view.turn_usage else null,
    });
    defer engine.deinit();
    {
        var ar = std.heap.ArenaAllocator.init(gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const meta = engine.session.meta;
        const unknown = try engine.session.pendingIntents(a);
        const recent = try engine.recent(a);
        // Keep historical edits separate from new events and follow the selected
        // lineage only. A later compression does not erase a prior warning.
        var restored: std.ArrayList(struct { node: m.NodeId, summary: m.EditSummary }) = .empty;
        if (engine.budget.context_edits != 0) {
            for (try engine.session.tree().lineage(a, meta.head)) |node| {
                if (node.kind == .context_edit) try restored.append(a, .{ .node = node.id, .summary = try engine.session.editSummary(node.id) });
            }
        }
        if (json) {
            try out.print("{f}\n", .{std.json.fmt(.{
                .session = opts.session_id,
                .role = opts.identity.role,
                .head = @backingInt(meta.head),
                .branch = meta.branch,
                .branches = meta.branches,
                .meter = meta.usage,
                .budget = engine.budget,
                .restored_edits = restored.items,
                .unknown_effects = unknown,
                .unknown_bg = meta.pending_bg,
                .recent_bg = recent,
                .auto_rerun = false,
            }, .{})});
        } else {
            try view.line(a, try a.print("[session {s}] branch={s} head=#{d}", .{ opts.session_id, meta.branch, @backingInt(meta.head) }));
            if (unknown.len != 0) try view.line(a, try m.feedback.pendingEffects(a, unknown));
            for (meta.pending_bg) |p| try view.line(a, try m.feedback.unknownBackground(a, p.id));
            for (recent) |result| try view.plain(a, .{ .background_result = result });
            for (restored.items) |edit| {
                try out.print("[restored #{d}] ", .{@backingInt(edit.node)});
                try view.plain(a, .{ .context_edited = edit.summary });
            }
            try view.plain(a, .{ .budget = engine.budget });
        }
    }
    try out.flush();
    try View.emit(&view, .{ .cwd = engine.session.meta.cwd });
    const msg = prompt orelse return View.emit(&view, .{ .status = .idle });
    try View.emit(&view, .{ .status = .idle });
    const ends = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return error.NoWakeDescriptor;
    defer Io.Threaded.closeFd(ends[0]);
    var worker = blk: {
        errdefer Io.Threaded.closeFd(ends[1]);
        try source.watch(ends[0], &mask);
        break :blk try io.concurrent(drive, .{ &engine, &view, msg, &mask, ends[1] });
    };
    defer _ = worker.cancel(io) catch {};
    while (try source.interrupted()) try engine.post(.cancel);
    try worker.await(io);
}

test "idle, startup error and local command restore the prior SIGINT action and thread mask" {
    const t = std.testing;
    const Prior = struct {
        fn handler(_: posix.SIG) callconv(.c) void {}
    };
    var action_mask = posix.sigemptyset();
    posix.sigaddset(&action_mask, .HUP);
    var saved: posix.Sigaction = undefined;
    posix.sigaction(.INT, &.{
        .handler = .{ .handler = Prior.handler },
        .mask = action_mask,
        .flags = posix.SA.NODEFER,
    }, &saved);
    defer posix.sigaction(.INT, &saved, null);
    var before: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before); // Include any kernel-added flags.
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .WINCH);
    const original = try Interrupt.changeMask(posix.SIG.SETMASK, &mask);
    defer restoreMask(&original);
    const opts: rt.Options = .{
        .model = "local",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    const env = std.process.Environ.Map.init(t.allocator);
    for ([_]enum { idle, fail, control }{ .idle, .fail, .control }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var failing = Io.Writer.failing;
        if (case == .control) {
            posix.sigaddset(&mask, .INT);
            _ = try Interrupt.changeMask(posix.SIG.SETMASK, &mask);
        }
        const result = run(t.allocator, t.io, tmp.dir, &env, "/", opts, false, if (case == .control) "/retry off" else null, true, if (case == .fail) &failing else &out.writer);
        if (case == .fail) try t.expectError(error.WriteFailed, result) else try result;
        if (case == .control) try t.expect(std.mem.find(u8, out.written(), "\"retry_enabled\":false") != null);
        var after: posix.Sigaction = undefined;
        posix.sigaction(.INT, null, &after);
        try t.expectEqual(before.handler.handler, after.handler.handler);
        try t.expectEqual(before.flags, after.flags);
        try t.expectEqual(before.mask, after.mask);
        try t.expectEqual(mask, try Interrupt.changeMask(posix.SIG.BLOCK, &posix.sigemptyset()));
    }
}

test "busy headless commands share one control input" {
    try std.testing.expect((try parse("/retry off")).retry.? == false);
    try std.testing.expect((try parse("/cancel")) == .cancel);
    try std.testing.expectEqualStrings("next", (try parse("next")).steer);
    for ([_][]const u8{ "/context", "/theme moon", "/copy bash", "/pager id", "/logs", "/help", "/image file", "/rewind" }) |s|
        try std.testing.expectError(error.TuiOnly, parse(s));
    try std.testing.expectEqualStrings("/contextual", (try parse("/contextual")).steer);
}

test "compact plain output owns one bounded command and quotes every terminal fact" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: View = .{ .a = t.allocator, .out = &out.writer, .tty = null, .host = "local", .json = false };
    defer v.call.deinit(t.allocator);
    const long: [1400][3]u8 = @splat("界".*);
    try View.emit(&v, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = std.mem.asBytes(&long) } } });
    try t.expect(v.call.items.len <= 4097 and std.unicode.utf8ValidateSlice(v.call.items));
    try t.expect(std.mem.endsWith(u8, v.call.items, "…"));
    try View.emit(&v, .rollback);
    try t.expectEqual(0, v.call.items.len);
    for ([_][]const u8{ "ok exit=0", "failed exit=3", "failed no exit code", "timed_out", "cancelled" }, 0..) |label, i| {
        var command = "echo \x1b\n".*;
        try View.emit(&v, .{ .tool_call = .{ .call_id = "id", .args = .{ .command = &command } } });
        @memset(&command, 'z');
        const at = out.written().len;
        try View.emit(&v, .{ .tool_summary = .{
            .id = "id",
            .code = if (i == 0) 0 else if (i == 2) null else 3,
            .failed = i != 0,
            .timed_out = i >= 3,
            .cancelled = i == 4,
            .output = "never echo the tool body",
            .bytes = 99,
            .ms = 3,
            .archive = "out.log",
            .log_incomplete = true,
        } });
        const line = out.written()[at..];
        try t.expectEqual(1, std.mem.countScalar(u8, line, '\n'));
        for ([_][]const u8{ label, "echo", "archive=\"out.log\"", "output incomplete" }) |fact| try t.expect(std.mem.find(u8, line, fact) != null);
        try t.expect(std.mem.find(u8, line, "tool body") == null and v.call.items.len == 0);
    }
    const at = out.written().len;
    try View.emit(&v, .{ .status = .{ .done = .{} } });
    try t.expectEqual(at, out.written().len);
    try View.emit(&v, .{ .context_edited = .{} });
    try View.emit(&v, .{ .answer = "answer\x1b" });
    try View.emit(&v, .{ .status = .{ .blocked = .{ .kind = .auth, .msg = "missing" } } });
    try View.emit(&v, .{ .status = .{ .@"error" = .{ .msg = "drop\x07" } } });
    try t.expectEqualStrings("context edited · bytes 0 → 0 · rows 0 → 0 · notes 0 · users removed 0, added 0 · tools altered 0\nanswer\n[blocked: auth] missing\n[error] drop\n", out.written()[at..]);
    try t.expect(std.mem.findScalar(u8, out.written(), 27) == null);
}

test "plain budget and edit reports are complete, one line each and never silently stale" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: View = .{ .a = t.allocator, .out = &out.writer, .tty = null, .host = "local", .json = false };
    try View.emit(&v, .{ .budget = .{} });
    const initial = out.written();
    try t.expect(std.mem.startsWith(u8, initial, "[budget] last_in=?/? last_cached=? last_out=?"));
    try t.expect(std.mem.find(u8, initial, "cost=?") != null and std.mem.find(u8, initial, "0%") == null);
    const root: m.Budget = .{ .capacity = 200 };
    const b = root.measured(.{ .input = 50, .cached = 5, .output = 3 }).measured(.{ .input = 80, .output = 2 });
    try View.emit(&v, .{ .budget = b });
    try View.emit(&v, .{ .budget = b.projected(.{ .bytes = 31 }, 1) });
    for ([_]m.EditSummary{ .{ .users_added = 1 }, .{ .users_removed = 1 }, .{ .tools_altered = 1 } }) |edit| {
        const offset = out.written().len;
        try View.emit(&v, .{ .context_edited = edit });
        const line = out.written()[offset..];
        try t.expect(std.mem.startsWith(u8, line, "[warning] context edited"));
        try t.expect(std.mem.find(u8, line, "check /context") != null and std.mem.find(u8, line, "session.jsonl") != null);
    }
    const text = out.written();
    try t.expectEqual(6, std.mem.countScalar(u8, text, '\n'));
    try t.expectEqual(3, std.mem.count(u8, text, "[budget] "));
    for ([_][]const u8{ "last_in=80/200(cfg) last_cached=0*", "last_in=80(pre-edit)/200(cfg) last_cached=?", "input share pre-edit (stale)", "total_in=130 cached=5 (3%) total_out=5", "users removed 1", "added 1", "tools altered 1" }) |fact| try t.expect(std.mem.find(u8, text, fact) != null);
    try t.expectEqual(1, std.mem.count(u8, text, "~40%"));
    try t.expect(std.mem.find(u8, text, "$0") == null and std.mem.findScalar(u8, text, 27) == null);
}

test "plain soft share and JSON budget use the same measurement, never journal usage" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var v: View = .{ .a = t.allocator, .out = &out.writer, .tty = null, .host = "local", .json = false };
    const b: m.Budget = .{ .soft_budget = 40, .last_in = 52 };
    try View.emit(&v, .{ .budget = b });
    try t.expect(std.mem.find(u8, out.written(), " · soft 40 (130%) · ") != null);
    const offset = out.written().len;
    v.json = true;
    try View.emit(&v, .{ .budget = b });
    const row = try std.json.parseFromSlice(struct { budget: m.Budget }, t.allocator, out.written()[offset..], .{});
    defer row.deinit();
    try t.expectEqualDeep(b, row.value.budget);
    try t.expectEqual(1, std.mem.count(u8, out.written()[offset..], "\"soft_budget\""));
}

const test_effects_opts: rt.Options = .{
    .interactive = true,
    .identity = .{ .role = .advisor },
    .model = "local",
    .session_id = "s",
    .link = .{ .url = "http://fixture.invalid", .key = "" },
};

fn leaveUnknownEffects(dir: Io.Dir, env: *const std.process.Environ.Map) !void {
    const t = std.testing;
    var r = try rt.init(t.allocator, t.io, dir, env, "/", test_effects_opts, false, .{});
    defer r.deinit();
    try rt.testWatches(&r, &.{"never expose this command"});
    r.slots[0].awaitWorker();
    r.slots[0].result = null;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
}

test "JSON events retain the exact restore and ack sequence without a task projection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    try leaveUnknownEffects(tmp.dir, &env);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try run(t.allocator, t.io, tmp.dir, &env, "/", test_effects_opts, true, "/ack-effects", true, &out.writer);
    const bytes = out.written();
    try t.expect(std.mem.findScalar(u8, bytes, 27) == null and std.mem.find(u8, bytes, "never expose") == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const header = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
    defer header.deinit();
    try t.expectEqual(12, header.value.object.count());
    try t.expectEqual(1, header.value.object.get("unknown_bg").?.array.items.len);
    for ([_][]const u8{ "cwd", "status", "effects_resolved", "status" }) |key| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
    }
    try t.expect(lines.next() == null);

    const at = bytes.len;
    try run(t.allocator, t.io, tmp.dir, &env, "/", test_effects_opts, true, "/rewind root", true, &out.writer);
    const rewind = out.written()[at..];
    try t.expect(std.mem.find(u8, rewind, "\"reconciled\":") != null);
    try t.expect(std.mem.find(u8, rewind, "\"result\":") == null);
}

test "headless result uses error for unknown effects and preserves a reported auth block" {
    const t = std.testing;
    for ([_]bool{ true, false }) |unknown| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const env = std.process.Environ.Map.init(a);
        if (unknown) try leaveUnknownEffects(tmp.dir, &env);
        var out: Io.Writer.Allocating = .init(a);
        try t.expectError(if (unknown) error.EffectsUnknown else error.MissingCredential, run(t.allocator, t.io, tmp.dir, &env, "/", test_effects_opts, unknown, "go", true, &out.writer));
        try expectResultRows(a, out.written(), 0, test_effects_opts.session_id, if (unknown) "error" else "blocked", 0, 0);
    }
}

const TestPeer = struct {
    const Reply = struct { body: []const u8, status: std.http.Status = .ok };

    fn complete(comptime items: []const u8) Reply {
        return .{ .body = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ items ++ "],\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}}\n\n" };
    }

    fn reply(listener: *Io.net.Server, replies: []const Reply) !void {
        const t = std.testing;
        for (replies) |response| {
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            try request.respond(response.body, .{
                .status = response.status,
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
            });
        }
    }
};

test "headless result ends a successful turn" {
    try expectResult(&.{TestPeer.complete("")}, null, "done", 3, 2);
}

test "headless result ends a failed provider turn" {
    try expectResult(&.{.{ .body = "bad request", .status = .bad_request }}, error.ProviderFailed, "error", 0, 0);
}

test "headless result covers both requests of a tool continuation" {
    const call =
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    ;
    try expectResult(&.{ TestPeer.complete(call), TestPeer.complete("") }, null, "done", 6, 4);
}

fn expectResult(replies: []const TestPeer.Reply, failure: ?anyerror, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var out: Io.Writer.Allocating = .init(a);
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, replies });
    defer peer.cancel(t.io) catch {};
    const outcome = run(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
        .model = "fixture",
        .session_id = "turn-session",
        .link = .{ .url = url, .key = "fixture", .mode = .sse, .policy = .{ .max_attempts = 1 } },
    }, false, "go", true, &out.writer);
    if (failure) |err| try t.expectError(err, outcome) else try outcome;
    try expectResultRows(a, out.written(), replies.len, "turn-session", status, input_tokens, output_tokens);
    try peer.await(t.io);
}

fn expectResultRows(a: std.mem.Allocator, bytes: []const u8, request_count: usize, session_id: []const u8, status: []const u8, input_tokens: u64, output_tokens: u64) !void {
    const t = std.testing;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var requests: usize = 0;
    var results: usize = 0;
    while (lines.next()) |line| {
        const row = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (row.object.contains("connecting")) requests += 1;
        if (row.object.contains("result")) {
            results += 1;
            try t.expect(lines.peek() == null);
            const result = try std.json.parseFromSliceLeaky(struct {
                result: struct { schema: u32, status: []const u8, input_tokens: u64, output_tokens: u64, duration_ms: u64, session_id: []const u8 },
            }, a, line, .{});
            try t.expectEqual(1, result.result.schema);
            try t.expectEqualStrings(status, result.result.status);
            try t.expectEqual(input_tokens, result.result.input_tokens);
            try t.expectEqual(output_tokens, result.result.output_tokens);
            try t.expectEqualStrings(session_id, result.result.session_id);
        }
    }
    try t.expectEqual(request_count, requests);
    try t.expectEqual(1, results);
}

test "headless JSON normal turn and steer cancel keep event order and never emit the unsent sentinel" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var view: View = .{ .a = t.allocator, .out = &out.writer, .tty = null, .host = "local", .json = true };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try t.allocator.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    defer t.allocator.free(url);
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "m",
        .session_id = "s",
        .link = .{ .url = url, .key = "fixture", .mode = .sse },
    }, false, .{ .ptr = &view, .receive = View.emit });
    defer r.deinit();
    var peer = try t.io.concurrent(TestPeer.reply, .{ &listener, &.{TestPeer.complete("")} });
    defer peer.cancel(t.io) catch {};
    try r.run(.human, "sent");
    try peer.await(t.io);
    try r.post(try parse("UNSENT-SENTINEL"));
    try r.post(try parse("/cancel"));
    try r.drainCommands();
    try t.expect(r.steered == 0 and !r.held);
    const bytes = out.written();
    try t.expect(std.mem.find(u8, bytes, "UNSENT-SENTINEL") == null and std.mem.findScalar(u8, bytes, 27) == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ "status", "steering_count", "user", "connecting", "link_state", "budget", "status", "steering_count", "cwd", "budget", "steering_count", "reconciled", "status" }, 0..) |key, i| {
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, lines.next().?, .{});
        defer row.deinit();
        try t.expect(row.value.object.count() == 1 and row.value.object.contains(key));
        if (std.mem.eql(u8, key, "steering_count")) try t.expectEqual(@as(i64, @intFromBool(i == 7)), row.value.object.get(key).?.integer);
    }
    try t.expect(lines.next() == null);
}
