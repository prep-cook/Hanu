//! One TTY owner: drain input and worker notifications, then paint one vaxis frame.

const std = @import("std");
const builtin = @import("builtin");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const proto = @import("term_proto");
const media = @import("media.zig");
const theme = @import("theme.zig");
const View = @import("view.zig");
const overlays = @import("overlays.zig");
const Overlay = overlays.Overlay;
const Picker = @import("picker.zig");
const framing = @import("decoder.zig");
const Editor = @import("editor.zig").Editor;
const Region = @import("region.zig");
const slash = @import("slash.zig");
const Todo = @import("todo.zig");
const Index = @import("sessions_scan.zig");
const Sessions = @import("sessions.zig");
const i18n = @import("i18n.zig");
const Usage = @import("usage.zig");
const kit = @import("ui.zig");
const cells = @import("cells.zig");
/// The command line /resume continues with; src/app/cli.zig tests it against the parser.
pub const relaunch = @import("relaunch.zig");
pub const Notice = View.Notice;

/// Hand the terminal back after a panic, best effort: a panic in the middle
/// of a frame or of `release` may leave part of a sequence on screen. A
/// panic on another thread waits for a `release` or `acquire` in progress,
/// so the two never write at once; after `release` there is nothing to undo.
/// Unlike `v.recover`, it leaves the descriptor open: `serve` closes it, and
/// a `release` that comes later does nothing.
pub fn recover() void {
    const mine = Handback.owner.load(.acquire) == std.Thread.getCurrentId();
    if (!mine) Handback.lock();
    defer if (!mine) Handback.unlock();
    if (v.tty.global_tty) |*tty| {
        Handback.recovered = true;
        const w = tty.writer();
        w.writeAll(v.ctlseqs.csi_u_pop ++ v.ctlseqs.mouse_reset ++ v.ctlseqs.bp_reset ++ v.ctlseqs.rmcup) catch {};
        w.flush() catch {};
        if (comptime @hasField(v.Tty, "termios")) posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {};
    }
    v.tty.global_tty = null;
}
const Io = std.Io;
const A = std.mem.Allocator;
const posix = std.posix;
const App = @This();

/// Held by `release` and `acquire` while they change the terminal's modes,
/// and by `recover`. A thread id, or 0.
const Handback = struct {
    var owner: std.atomic.Value(std.Thread.Id) = .init(0);
    /// A panic handed the terminal back; `release` leaves it alone.
    var recovered = false;

    fn lock() void {
        const me = std.Thread.getCurrentId();
        while (owner.cmpxchgWeak(0, me, .acquire, .monotonic) != null) std.Thread.yield() catch {};
    }

    fn unlock() void {
        owner.store(0, .release);
    }
};

/// SIGTERM, SIGHUP and SIGWINCH. A handler only records a termination and
/// writes one byte to the wake pipe; both wake readers take the record
/// (`signaled`) before they join a worker, read the terminal or paint.
const Signals = struct {
    var exit: std.atomic.Value(bool) = .init(false);
    var hangup: std.atomic.Value(bool) = .init(false);
    var wake_fd: std.atomic.Value(posix.fd_t) = .init(-1);
    /// Handlers that may hold `wake_fd`; `disarm` waits until there are none.
    var writing: std.atomic.Value(u32) = .init(0);
    const caught = [_]posix.SIG{ .TERM, .HUP, .WINCH };

    saved: [caught.len]posix.Sigaction = undefined,

    fn handle(sig: posix.SIG) callconv(.c) void {
        // write(2) through libc may set errno under the interrupted code.
        const errno_was = if (builtin.link_libc) std.c._errno().* else 0;
        defer if (builtin.link_libc) {
            std.c._errno().* = errno_was;
        };
        if (sig == .HUP) hangup.store(true, .release);
        if (sig != .WINCH) exit.store(true, .release);
        _ = writing.fetchAdd(1, .seq_cst);
        defer _ = writing.fetchSub(1, .release);
        const fd = wake_fd.load(.seq_cst);
        if (fd >= 0) _ = posix.system.write(fd, "\x01", 1);
    }

    fn arm(pipe: posix.fd_t) Signals {
        wake_fd.store(pipe, .release);
        var s: Signals = .{};
        const act: posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        for (caught, &s.saved) |sig, *old| posix.sigaction(sig, &act, old);
        return s;
    }

    /// Before the wake pipe closes: a later signal acts as it did before Hanu,
    /// and a handler already running on another thread has finished its write.
    fn disarm(s: *const Signals) void {
        for (caught, &s.saved) |sig, *old| posix.sigaction(sig, old, null);
        wake_fd.store(-1, .seq_cst);
        while (writing.load(.seq_cst) != 0) std.Thread.yield() catch {};
    }
};

a: A,
io: Io,
engine: *rt,
view: View,
config_dir: ?[]const u8 = null,
cache_dir: ?Io.Dir = null,
skills: []const []const u8,
wake_fds: [2]posix.fd_t,
editor: Editor = .{},
// Under view.mutex the TTY can lend its empty, preallocated storage to
// exactly one recall. Only the TTY publishes the resulting editor length.
request: u64 = 0,
loan: ?[]u8 = null,
received: usize = 0,
decoder: framing.Decoder = .{},
worker: ?Io.Future(void) = null,
/// When Progress or a live pager next reads the task window while idle.
poll_at: i64 = 0,
/// The last frame's wait ends at `poll_at`.
poll_wait: bool = false,
/// Under view.mutex: the page posted to the owner and not yet delivered.
/// Only another cursor posts again.
window_asked: ?u32 = null,
/// Under view.mutex: the page a full queue refused. Only the `poll_at` tick
/// posts it again, and only while Progress still asks for it.
window_refused: ?u32 = null,
openers: Io.Group = .init,
/// /resume previews being read and laid out.
previews: Io.Group = .init,
/// The Git probe of the launch directory /resume made.
git_probe: Io.Group = .init,
/// Counts overlay changes: a Git probe applies only to the picker it was started for.
opened: std.atomic.Value(u64) = .init(0),
/// The directory this process was launched in.
launch_dir: []const u8 = "",
/// The /usage Stats tab being read.
usage_load: Io.Group = .init,
/// The /usage Agents tab being read.
agents_load: Io.Group = .init,
/// Guards usage_load and agents_load, which the observer also cancels when
/// it replaces the panel. Taken before view.mutex, never under it.
readers: Io.Mutex = .init,
opening: u8 = 0, // protected by view.mutex, like the corresponding feedback
pointer: ?framing.Mouse = null,
finished: std.atomic.Value(bool) = .init(false),
turn_ended: std.atomic.Value(bool) = .init(false), // the worker is only cleaning up before join
quitting: bool = false,
repaint: bool = true,
/// A frame reached the terminal, so the notices in it were seen.
drawn: bool = false,
overlay: ?Overlay = null,
esc_at: i64 = 0,
next_stream_frame: i64 = 0,
terminal: *v.Vaxis,
tty: *v.Tty,
/// The terminal is in raw mode with Hanu's modes on. `release` hands it back;
/// after Ctrl+Z the loop takes it again (`reacquire`) once this process group
/// owns it, and until then does no terminal I/O.
held: bool = false,
/// Ctrl+Z handed the region back and `fg` has not started a new one: where
/// its rows are now is unknown, so teardown paints none of it.
stale: bool = false,
/// SIGHUP: the terminal may be gone or not reading, so no write may block.
hung_up: bool = false,
// The inline region on the primary screen, and where vaxis left the cursor
// before an overlay took the alternate screen.
region: Region,
saved: @FieldType(@FieldType(v.Vaxis, "state"), "cursor") = .{},
caret: ?[2]u16 = null,
page_break: bool = false,
/// The session /resume switches to once this one has ended.
next: ?[]u8 = null,
/// Its launch directory, when it belongs to another project.
next_dir: ?[]u8 = null,
/// Its project directory, which the new process checks it still reaches.
next_project: ?[]u8 = null,

fn wake(s: *App) void {
    while (true) switch (posix.errno(posix.system.write(s.wake_fds[1], "\x01", 1))) {
        .SUCCESS, .AGAIN => return,
        .INTR => continue,
        else => return,
    };
}

fn drainWake(s: *App, events: i16) !void {
    if (events != posix.POLL.IN) return error.WakeClosed;
    var buf: [256]u8 = undefined;
    while (posix.read(s.wake_fds[0], &buf)) |n| {
        if (n == 0) return error.WakeClosed;
    } else |err| if (err != error.WouldBlock) return err;
}

fn resized(ptr: *anyopaque) void {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.wake();
}

fn observer(s: *App) rt.Observer {
    return .{ .ptr = s, .receive = observe, .files = observeFiles, .notifyIdle = resized, .tasks = observeTasks, .steering = observeSteering, .recall = transfer, .ended = observeEnded };
}

fn observeFiles(ptr: *anyopaque, value: m.TurnFiles) void {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.view.receiveFiles(value);
}

fn observeEnded(ptr: *anyopaque) void {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.turn_ended.store(true, .release);
}

fn observeTasks(ptr: *anyopaque, tasks: rt.TaskViews) void {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    if (s.window_asked == tasks.cursor) s.window_asked = null;
    // An unchanged version still brings the window Progress asked for.
    const asked = tasks.cursor == s.view.task_cursor and tasks.cursor != s.view.window_cursor;
    if (s.view.task_version == tasks.version and !asked) return;
    s.view.setTasks(tasks) catch {};
    // A refresh of another window also rereads the one Progress lists.
    if (tasks.cursor != s.view.task_cursor) s.ownWindow() catch {};
    s.wake();
}

fn observeSteering(ptr: *anyopaque, queued: rt.SteeringView, invalidate: bool) void {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    if (invalidate) s.loan = null;
    if (std.meta.eql(s.view.steering, queued)) return;
    s.view.steering = queued;
    s.view.queued = queued.len;
    s.wake();
}

fn transfer(ptr: *anyopaque, request: u64, raw: ?[]const u8) bool {
    const s: *App = @ptrCast(@alignCast(ptr));
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    if (s.request != request) return false;
    const buf = s.loan orelse return false;
    s.loan = null;
    const text = raw orelse return false;
    if (s.overlay != null or s.received != 0 or text.len == 0 or text.len > buf.len) return false;
    @memcpy(buf[0..text.len], text);
    s.received = text.len;
    return true;
}

fn receiveEdit(s: *App) void {
    if (s.received == 0) return;
    std.debug.assert(s.editor.bytes.items.len == 0 and s.editor.draft == null);
    s.editor.forget(s.a);
    s.editor.bytes.items.len = s.received;
    s.editor.cursor = s.editor.own(0, s.received);
    s.editor.armed = null;
    s.editor.goal = null;
    s.received = 0;
}

fn recall(s: *App) !void {
    const req: rt.Command = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (s.overlay != null or s.loan != null) return;
        if (s.editor.bytes.items.len != 0 or s.editor.draft != null) return s.view.note("Empty the editor to recall queued input");
        const tail = s.engine.mail().tail;
        if (tail == 0) return s.view.note("No queued input");
        try s.editor.bytes.ensureTotalCapacity(s.a, Editor.limit);
        s.request = try std.math.add(u64, s.request, 1);
        s.loan = s.editor.bytes.allocatedSlice();
        break :blk .{ .recall = .{ .tail = tail, .request = s.request } };
    };
    // Idle ctl drains synchronously, so never post while holding view.mutex.
    const accepted = s.ctl(req);
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    s.receiveEdit();
    _ = accepted catch |err| {
        s.loan = null;
        if (err == error.QueueFull) return s.view.note("Input queue full; not recalled");
        return err;
    };
}

fn observe(ptr: *anyopaque, e: rt.Report) !void {
    const s: *App = @ptrCast(@alignCast(ptr));
    // These replace the overlay: the /usage readers end first, before
    // view.mutex, which they take to deliver.
    const replaces = switch (e) {
        .inspect, .reconciled, .effects_resolved => true,
        else => false,
    };
    if (replaces) s.readers.lockUncancelable(s.io);
    defer if (replaces) s.readers.unlock(s.io);
    if (e == .inspect) {
        try s.inspect(e.inspect);
        return s.wake();
    }
    if (replaces) {
        s.usage_load.cancel(s.io);
        s.agents_load.cancel(s.io);
    }
    const should_wake = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        switch (e) {
            .inspect => unreachable,
            .reconciled, .effects_resolved => {
                s.closeOverlay();
                // The same head keeps the committed rows; another head starts a page.
                if (s.view.sameLineage(s.engine)) try s.view.restoreState(s.engine) else {
                    try s.view.restore(s.engine);
                    s.page_break = true;
                }
                if (e == .reconciled) switch (e.reconciled.action) {
                    .clear, .rewind, .branch => s.view.clearTodo(),
                    .cancel, .segment => {},
                };
                if (e == .effects_resolved) {
                    const ack = e.effects_resolved;
                    const receipt = try s.a.print("Unlocked {s} #{d} · acknowledged {d} · " ++ m.feedback.workspace, .{ ack.branch, @backingInt(ack.head), ack.cleared });
                    defer s.a.free(receipt);
                    try s.view.note(receipt);
                } else try s.view.note(m.feedback.workspace);
            },
            else => {
                const serial = if (s.overlay) |*o| o.focusedCall(&s.view) else null;
                if (e == .published) {
                    var walk = s.engine.published();
                    while (try walk.next()) |node| {
                        if (node.id == s.view.head) break;
                        try s.view.includeUsage(node);
                    }
                }
                try s.view.update(e);
                if (s.overlay) |*o| switch (e) {
                    .tool_call, .tool_started, .tool_preview, .tool_summary, .turn_incomplete, .rollback, .status => o.followCall(&s.view, serial),
                    else => {},
                };
            },
        }
        // Update the view on every report, but wake for passive streams at most once per
        // 1000 ms settle window. Keys, resize and phase changes do not wait for that window.
        switch (e) {
            .text, .reasoning, .tool_preview => {
                const ms = Io.Clock.awake.now(s.io).toMilliseconds();
                if (ms < s.next_stream_frame) break :blk false;
                s.next_stream_frame = ms + 1000;
            },
            .tool_started, .user => s.next_stream_frame = 0,
            else => {},
        }
        break :blk true;
    };
    if (e == .tool_summary) try s.readTodo();
    if (should_wake) s.wake();
}

/// Read the plan file outside `view.mutex`, then update `view.todo` under it.
fn readTodo(s: *App) !void {
    if (s.view.session_dir == null) return; // immutable after startup; null in engine-less tests
    const buf = try s.a.alloc(u8, Todo.max_bytes + 1);
    defer s.a.free(buf);
    const raw = s.engine.readTodo(buf);
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.view.setTodo(raw, s.view.now());
}

fn refusal(err: anyerror) []const u8 {
    return if (err == error.EffectsUnknown) "EffectsUnknown: verify before /ack-effects" else @errorName(err);
}

fn turn(s: *App, origin: rt.Origin, msg: ?[]const u8) void {
    defer {
        if (msg) |b| s.a.free(b);
        s.finished.store(true, .release);
        s.wake();
    }
    s.engine.run(origin, msg) catch |err| {
        if (err != error.Canceled and err != error.ProviderFailed and err != error.MissingCredential) {
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            s.view.note(refusal(err)) catch {};
        }
    };
}

fn startHuman(s: *App, msg: ?[]const u8) !void {
    const owned = if (msg) |b| try s.a.dupe(u8, b) else null;
    errdefer if (owned) |b| s.a.free(b);
    s.finished.store(false, .release);
    s.turn_ended.store(false, .release);
    s.worker = try s.io.concurrent(turn, .{ s, .human, owned });
}

fn startBackground(s: *App) !void {
    s.finished.store(false, .release);
    s.turn_ended.store(false, .release);
    s.worker = try s.io.concurrent(turn, .{ s, .background, null });
}

fn joinFinished(s: *App) !bool {
    if (s.worker == null or !s.finished.load(.acquire)) return true;
    s.worker.?.await(s.io);
    s.worker = null;
    // A poisoned store cannot publish a final status. Close the local clock
    // after the owner has returned, without writing to the store or Report.
    if (!s.engine.readiness().usable) {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (s.view.status == .working) {
            try s.view.update(.{ .status = .{ .@"error" = .{ .msg = "ReopenRequired" } } });
            s.repaint = true;
        }
    }
    const drained = try s.drain();
    try s.bgSettled();
    return drained;
}

fn endTurn(s: *App) !void {
    if (!try s.joinFinished() or s.worker != null) return;
    if (s.engine.mail().work and !try s.drain()) return;
    const ready = s.engine.readiness();
    if (!ready.usable or ready.unknown) return s.engine.clearInputs();
    if (s.quitting or s.engine.held) return;
    if (s.engine.steered != 0) return s.startHuman(null);
    if (s.engine.canAutoWake()) try s.startBackground();
}

/// The terminal goes back first: a slow worker or a Bash call being reaped
/// never holds it in raw mode or on the alternate screen. `serve` then stops
/// the background slots and calls `printLate`.
fn shutdown(s: *App) void {
    _ = s.signaled(); // a SIGHUP since the loop ended
    s.release();
    s.engine.exiting.store(true, .release);
    s.stop();
    s.engine.clearInputs();
}

/// Whether Hanu may still write to the terminal after `release`: no SIGHUP,
/// end of input or read error, and this process group in the foreground.
/// Asked right before each such write; a job-control change after it is not seen.
fn owns(s: *App) bool {
    _ = s.signaled();
    return !s.hung_up and s.foreground();
}

/// Stop the engine, whose `deinit` joins the last file snapshot, then ask
/// `owns` again: a hangup during that join still keeps the exit line and a
/// /resume relaunch off the terminal. False once the terminal is not Hanu's.
fn stopEngine(s: *App, engine: anytype, owned: bool) bool {
    engine.deinit();
    return owned and s.owns();
}

/// Cells the joins published, such as a cancellation's receipt, as plain
/// lines below the rows `release` left. The caller has checked `owns`.
fn printLate(s: *App) void {
    if (s.region.rows == 0) return;
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    const a = frame.allocator();
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    const w = s.tty.writer();
    const rows = sheet(a, @max(1, s.region.cols - 1), @max(1, s.region.rows)) catch return;
    while (s.view.committing()) {
        rows.clear();
        const n = s.view.commitInto(a, rows) catch break;
        if (n == 0) break;
        for (0..n) |y| {
            var line: Io.Writer.Allocating = .init(a);
            var x: u16 = 0;
            while (x < rows.width) {
                const cell = rows.readCell(x, @intCast(y)).?;
                line.writer.writeAll(if (cell.char.grapheme.len == 0) " " else cell.char.grapheme) catch return;
                x += @max(1, cell.char.width);
            }
            w.print("{s}\n", .{std.mem.trimEnd(u8, line.written(), " ")}) catch return;
        }
    }
    w.flush() catch {};
}

fn stop(s: *App) void {
    s.openers.cancel(s.io);
    s.previews.cancel(s.io);
    s.git_probe.cancel(s.io);
    s.stopReaders();
    if (s.worker) |*f| {
        s.engine.post(.cancel) catch unreachable; // coalesces even at capacity
        f.await(s.io);
    }
    s.closeOverlay();
    s.editor.deinit(s.a);
}

fn drain(s: *App) !bool {
    while (true) {
        s.engine.drainCommands() catch |err| switch (err) {
            error.NotCommittedBoundary, error.TaskUnavailable => {
                try s.note(refusal(err));
                // With the worker joined, only the TTY posts commands. A
                // refusal before the last command is not its admission result.
                if (s.engine.mail().commands) continue;
                return false;
            },
            error.EffectsUnknown, error.ReopenRequired => {
                try s.note(refusal(err));
                if (s.engine.mail().work) s.wake();
                return false;
            },
            else => return err,
        };
        return true;
    }
}

fn ctl(s: *App, c: rt.Command) !bool {
    if (c == .bg) {
        // Remembered before the worker can answer it, and only once accepted.
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        try s.view.askRoom();
        try s.engine.post(c);
        s.view.asking(c.bg);
    } else try s.engine.post(c);
    if (s.worker != null) return true;
    const accepted = try s.drain();
    try s.bgSettled();
    return accepted;
}

/// With the worker joined and the queue empty, every `/bg` command has its
/// answer: one still waiting was refused.
fn bgSettled(s: *App) !void {
    if (s.engine.mail().commands) return;
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.view.bgSettled();
}

/// Ask for the window Progress lists when it has not arrived and was not
/// already asked for. While idle it loads at once; during a turn the owner
/// delivers it, even within a silent Bash call. Requests coalesce at the
/// latest cursor. A key never repeats a refused post; `.retry` does.
fn askWindow(s: *App, why: enum { ask, retry }) !void {
    const cursor = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        const o = s.overlay orelse return;
        const at = s.view.task_cursor;
        switch (why) {
            .ask => if (s.window_refused == at) return,
            .retry => {
                const refused = s.window_refused orelse return;
                s.window_refused = null;
                if (refused != at) return;
            },
        }
        if (o != .progress or at == s.view.window_cursor or s.window_asked == at) return;
        s.window_asked = at;
        break :blk at;
    };
    // Idle ctl drains synchronously, so never post while holding view.mutex.
    _ = s.ctl(.{ .task_window = cursor }) catch |err| {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (s.window_asked == cursor) s.window_asked = null;
        if (err != error.QueueFull) return err;
        s.window_refused = cursor;
    };
}

fn note(s: *App, msg: []const u8) !void {
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.view.note(msg);
}

fn closeOverlay(s: *App) void {
    _ = s.opened.fetchAdd(1, .monotonic);
    if (s.overlay) |*o| {
        if (o.* == .transcript or o.* == .progress) {
            s.view.selection = .{};
            s.view.fold = .committed;
            s.view.end();
        }
        o.deinit(s.a);
    }
    s.overlay = null;
    s.view.task_cursor = 0;
}

// Caller holds view.mutex across selection, archive lookup and modal replacement.
fn openLog(s: *App, mode: enum { smart, logs, pager }) !bool {
    const count = s.view.calls.items.len;
    const call = if (s.overlay) |*o| o.call(&s.view) else null;
    const origin = if (call) |c| c.back else null;
    const selected = if (call) |c| (if (c.raw < count or s.overlay.? == .logs) c.raw else 0) else s.view.visibleCall() orelse count -| 1;
    if (count == 0 and origin == null) {
        s.closeOverlay();
        try s.view.note("No Bash card in this history");
        return false;
    }
    if (mode == .logs or (mode == .smart and count > 1)) {
        s.closeOverlay();
        s.overlay = .{ .logs = .init(@min(selected, count -| 1), origin) };
        return true;
    }
    const b = s.view.callAt(selected);
    var next = overlays.pager(s.a, s.engine, b.archive, &b.doc) catch |err| {
        try s.view.showFeedback(@errorName(err));
        return false;
    };
    s.closeOverlay();
    next.pager.source.call = .{ .raw = selected, .back = origin };
    s.overlay = next;
    return true;
}

/// Keys the open `/` popup takes before the editor. Enter falls through to
/// submit once the draft names a command that needs no argument.
fn slashKey(s: *App, k: v.Key) !bool {
    const p = &s.view.slash;
    const draft = s.editor.bytes.items;
    if (!p.active(draft, s.editor.search != null)) return false;
    if (k.matches(v.Key.up, .{}) or k.matches(v.Key.down, .{})) {
        p.move(draft, k.matches(v.Key.down, .{}));
        return true;
    }
    if (k.matches(v.Key.escape, .{}) or k.matches('c', .{ .ctrl = true })) {
        p.dismiss(draft);
        return true;
    }
    const tab = k.matches(v.Key.tab, .{});
    if (!tab and !k.matches(v.Key.enter, .{})) return false;
    const c = p.selection(draft) orelse return false;
    if (!tab and slash.find(draft) != null) return false;
    var buf: [64]u8 = undefined;
    try s.editor.set(s.a, slash.completion(c, draft, &buf));
    return tab or c.args == .required;
}

fn complete(s: *App) !void {
    const prefix = s.editor.bytes.items;
    if (!std.mem.startsWith(u8, prefix, "/")) return;
    var out: [64]u8 = undefined;
    if (std.mem.findScalar(u8, prefix, ' ')) |space| {
        const rest = prefix[space + 1 ..];
        if (slash.find(prefix[0..space])) |c| for (c.subs) |sub| if (std.mem.startsWith(u8, sub, rest) and sub.len > rest.len) {
            return s.editor.set(s.a, try std.fmt.bufPrint(&out, "{s} {s}", .{ c.name, sub }));
        };
    } else for (&slash.registry) |*c| if (std.mem.startsWith(u8, c.name, prefix)) {
        const text = slash.completion(c, prefix, &out);
        if (text.len > prefix.len) return s.editor.set(s.a, text);
    };
    if (std.mem.cutPrefix(u8, prefix, "/theme ")) |partial| {
        const names = theme.listNames(s.io, s.config_dir) catch return s.note("Cannot list themes");
        for (names.items[0..names.len]) |*name| {
            if (name.len <= partial.len or !std.mem.startsWith(u8, name.text(), partial)) continue;
            var buf: [64]u8 = undefined;
            return s.editor.set(s.a, try std.fmt.bufPrint(&buf, "/theme {s}", .{name.text()}));
        }
    }
    if (std.mem.cutPrefix(u8, prefix, "/skill ")) |name| {
        for (s.skills) |line| {
            const skill = std.mem.sliceTo(line, ' ');
            if (std.mem.startsWith(u8, skill, name)) {
                const text = try s.a.print("/skill {s}", .{skill});
                defer s.a.free(text);
                try s.editor.set(s.a, text);
                return;
            }
        }
    }
    try s.note("no completion");
}

fn skillPrompt(a: A, skills: []const []const u8, line: []const u8) !?[]const u8 {
    const arg = std.mem.cutPrefix(u8, line, "/skill ") orelse return null;
    const name = std.mem.trim(u8, arg, " ");
    for (skills) |skill| if (std.mem.eql(u8, std.mem.sliceTo(skill, ' '), name)) return try a.print("Use skill {s}", .{skill});
    return null;
}

/// `/compact [FOCUS]` is an ordinary user turn at the end of the history. The
/// model edits its own context; the host never summarizes or rewrites it.
fn compactPrompt(a: A, line: []const u8) !?[]const u8 {
    const focus = localArg(line, "/compact") orelse return null;
    const ask = "Compact your context now: rewrite $HANU_CONTEXT_FILE as a shorter history that keeps what you still need.";
    return if (focus.len == 0) ask else try a.print("{s} Keep what matters for: {s}", .{ ask, focus });
}

fn localArg(line: []const u8, name: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, line, name) orelse return null;
    if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
    return std.mem.trim(u8, rest, " \t\r\n");
}

fn copyBash(s: *App) !void {
    const ui = &s.view;
    const b = (try ui.copyBash()) orelse return;
    const total = b.total;
    const arc = @import("pager.zig").open(s.a, s.engine, b.archive.?, null) catch return ui.showFeedback("Cannot open Bash log");
    defer arc.close(s.a);
    var doc: @import("render_text.zig") = .{};
    defer doc.deinit(s.a);
    // Hold only an owned descriptor across the read, never a transcript pointer.
    ui.mutex.unlock(s.io);
    const result = arc.complete(s.a, total, &doc);
    ui.mutex.lockUncancelable(s.io);
    result catch |err| return ui.showFeedback(switch (err) {
        error.SizeMismatch => "Cannot copy: Bash log size mismatch",
        error.ClipboardTooLarge => View.too_large,
        error.EndOfStream => "Cannot copy: short read of Bash log",
        else => "Cannot read Bash log",
    });
    try ui.copyDoc(&doc, doc.text.items);
}

fn submit(s: *App, raw: []const u8) !void {
    if (m.isBlank(raw)) return;
    const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (localArg(line, "/copy")) |arg| {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (std.mem.eql(u8, arg, "bash")) try s.copyBash() else s.view.copyCommand(arg) catch |err| switch (err) {
            error.InvalidCopyArgument => return s.view.showFeedback("Usage: /copy [code|bash]"),
            else => return err,
        };
    } else if (localArg(line, "/theme")) |arg| {
        // Only the TTY owner switches themes. Do file I/O outside the view lock,
        // including for the current name so that resubmitting reloads it.
        const names = if (arg.len == 0) theme.listNames(s.io, s.config_dir) catch return s.note("Cannot list themes") else null;
        const name = if (names) |*list| list.next(s.view.active.name.text()) else arg;
        const active = theme.load(s.a, s.io, s.config_dir, name) catch |err| switch (err) {
            error.InvalidTheme => return s.note("Invalid theme; check name or JSON"),
            else => return err,
        };
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.view.active = active;
        var buf: [64]u8 = undefined;
        try s.view.note(try std.fmt.bufPrint(&buf, "theme: {s}", .{name}));
    } else if (std.mem.eql(u8, line, "/exit")) {
        s.quitting = true; // as a second Ctrl+C on an empty draft
    } else if (std.mem.eql(u8, line, "/resume")) {
        try s.openSessions();
    } else if (std.mem.eql(u8, line, "/usage") or std.mem.eql(u8, line, "/cost")) {
        try s.openUsage();
    } else if (localArg(line, "/rename")) |arg| {
        try s.rename(arg);
    } else if (std.mem.eql(u8, line, "/help")) {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.closeOverlay();
        s.overlay = .{ .help = .{} };
    } else if (std.mem.eql(u8, line, "/image") or std.mem.startsWith(u8, line, "/image ")) {
        const path = std.mem.trim(u8, line[6..], " ");
        if (path.len == 0 or std.mem.findScalar(u8, path, '\n') != null) return s.note("Usage: /image PATH (local file)");
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        try s.view.previewImage(path);
    } else if (localArg(line, "/pager")) |id| {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (id.len == 0) {
            if (!try s.openLog(.pager)) return;
        } else {
            const task = m.task.Id.parse(id) catch return s.view.note("Usage: /pager bg-EPOCH-CALL-OP");
            // A settled result reads only its verified file; a live task its
            // own archive by full ID, never the slot's next occupant.
            var path: [128]u8 = undefined;
            const next = if (s.view.settled(task)) |b|
                overlays.backgroundPager(s.a, s.engine, b.archive, b.bg.?, null) catch |err| return s.view.note(@errorName(err))
            else if (s.view.findTask(task)) |row| blk: {
                const facts = row.progress orelse return s.view.note("No archive yet: the task has not started");
                break :blk overlays.backgroundPager(s.a, s.engine, try livePath(&path, task, facts), facts, task) catch |err| return s.view.note(@errorName(err));
            } else return s.view.note("No background task or result for that ID");
            s.closeOverlay();
            s.overlay = next;
        }
    } else if (std.mem.eql(u8, line, "/logs")) {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (!try s.openLog(.logs)) return;
    } else {
        var cmd: ?rt.Command = if (std.mem.eql(u8, line, "/rewind"))
            .{ .inspect = .tree }
        else if (std.mem.eql(u8, line, "/context"))
            .{ .inspect = .context }
        else
            rt.control(line) catch return s.note("Invalid control; see /help");
        var temp = std.heap.ArenaAllocator.init(s.a);
        defer temp.deinit();
        if (cmd == null) {
            const msg = if (std.mem.eql(u8, line, "/skill") or std.mem.startsWith(u8, line, "/skill "))
                (try skillPrompt(temp.allocator(), s.skills, line)) orelse return s.note("Type /skill and press Tab to complete a skill name")
            else
                (try compactPrompt(temp.allocator(), line)) orelse raw;
            if (msg.len > Editor.limit or raw.len > Editor.limit) return s.note("Message exceeds 64 KiB; not sent");
            if (s.worker != null or s.engine.steered != 0 or s.engine.mail().tail != 0) {
                cmd = .{ .enqueue = .{ .text = msg, .raw = if (msg.ptr == raw.ptr) null else raw } };
            } else try s.startHuman(msg);
        }
        if (cmd) |c| {
            const accepted = s.ctl(c) catch |err| switch (err) {
                error.QueueFull => return s.note("input queue full; not sent"),
                error.SteeringFull => return s.note("Steering queue full (16); not sent"),
                error.MessageTooLong => return s.note("Message exceeds 64 KiB; not sent"),
                else => return err,
            };
            if (!accepted) {
                if (c == .enqueue) return;
                return s.editor.clear(s.a);
            }
        }
    }
    try s.editor.remember(s.a, raw);
    s.editor.clear(s.a);
}

/// /resume: this directory's sessions, read outside the view lock. The
/// branch Ctrl+B keeps and the repository Ctrl+W shows are the launch
/// directory's now: one worker probes it, never this thread, and until it
/// finds a repository the list goes by this session's latest launch.
fn openSessions(s: *App) !void {
    var list = (try s.readSessions(false)) orelse return;
    errdefer list.deinit();
    const opening = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.closeOverlay();
        s.overlay = .{ .sessions = list };
        break :blk s.opened.fetchAdd(1, .monotonic) + 1;
    };
    // An earlier probe is not waited for: the 2 s bound ends it, and closing
    // its picker makes it drop what it finds.
    if (s.launch_dir.len != 0) s.git_probe.concurrent(s.io, probeGit, .{ s, opening }) catch {};
}

/// The launch directory's branch and repository now, for the picker opened as `opening`.
fn probeGit(s: *App, opening: u64) void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const git = rt.gitLaunch(ar.allocator(), s.io, s.engine.base, s.launch_dir) catch return;
    if (git.git_common_dir.len == 0) return;
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    if (s.opened.load(.monotonic) != opening) return;
    const list = s.sessionList() orelse return;
    list.index.live(list.arena.allocator(), git.git_branch, git.git_common_dir) catch {};
}

/// /usage and /cost: the panel opens on the Session tab at once; Stats reads
/// every session on one worker, never on this thread. Opening it again
/// cancels and joins the read before.
fn openUsage(s: *App) !void {
    // Held from install to spawn: no report replaces the panel in between.
    s.readers.lockUncancelable(s.io);
    defer s.readers.unlock(s.io);
    s.usage_load.cancel(s.io);
    s.agents_load.cancel(s.io);
    {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.closeOverlay();
        s.overlay = .{ .usage = .{} };
    }
    const now = Io.Clock.real.now(s.io).toMilliseconds();
    s.usage_load.concurrent(s.io, loadUsage, .{ s, now }) catch s.deliver(@as(?*rt.stats.Snapshot, null));
}

/// /tree or /context, built before it replaces the overlay: a failure
/// leaves the open panel and its reads as they were. Under `readers`; the
/// /usage readers end before view.mutex, which they take to deliver.
fn inspect(s: *App, kind: @FieldType(rt.Report, "inspect")) !void {
    var next = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        break :blk switch (kind) {
            .tree => Overlay{ .tree = try Picker.Tree.init(s.a, s.engine) },
            .context => try overlays.context(s.a, s.engine, &s.view),
        };
    };
    errdefer next.deinit(s.a);
    s.usage_load.cancel(s.io);
    s.agents_load.cancel(s.io);
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    s.loan = null;
    s.closeOverlay();
    s.overlay = next;
}

fn usageOpen(s: *App) bool {
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    return if (s.overlay) |*o| o.* == .usage else false;
}

/// Cancel and join the /usage readers. Never under view.mutex: a reader
/// takes it to deliver.
fn stopReaders(s: *App) void {
    s.readers.lockUncancelable(s.io);
    defer s.readers.unlock(s.io);
    s.usage_load.cancel(s.io);
    s.agents_load.cancel(s.io);
}

/// Hand a reader's result, Stats or Agents, to the open /usage panel, which
/// takes it; dropped when the panel closed.
fn deliver(s: *App, result: anytype) void {
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    const o = if (s.overlay) |*o| o else null;
    if (o == null or o.?.* != .usage) {
        if (result) |done| done.destroy();
        return;
    }
    const u = &o.?.usage;
    if (@TypeOf(result) == ?*rt.stats.Snapshot) u.loaded(result) else u.agentsLoaded(result);
}

fn loadUsage(s: *App, now: i64) void {
    const st = blk: {
        const root = s.sessionsRoot() catch |err| switch (err) {
            error.Canceled => return,
            else => break :blk null,
        };
        defer root.close(s.io);
        break :blk rt.stats.load(s.a, s.io, root, s.cache_dir, now) catch |err| switch (err) {
            error.Canceled => return,
            else => null,
        };
    };
    s.deliver(st);
    s.wake();
}

/// The Agents tab, on opening it and on `r`: this session's agent ledger on
/// one worker, as `hanu usage --agents` reads it. A read before is cancelled
/// and joined; outside view.mutex, which the worker takes.
fn readAgents(s: *App) void {
    s.readers.lockUncancelable(s.io);
    defer s.readers.unlock(s.io);
    // A report may have replaced the panel since the key asked.
    if (!s.usageOpen()) return;
    s.agents_load.cancel(s.io);
    s.agents_load.concurrent(s.io, loadAgents, .{s}) catch s.deliver(@as(?*Usage.Agents, null));
}

fn loadAgents(s: *App) void {
    const ag = Usage.Agents.load(s.a, s.io, s.engine.sessionDir()) catch |err| switch (err) {
        error.Canceled => return,
        else => null,
    };
    s.deliver(ag);
    s.wake();
}

/// The open /resume list; under view.mutex.
fn sessionList(s: *App) ?*Sessions {
    const o = if (s.overlay) |*o| o else return null;
    return if (o.* == .sessions) &o.sessions else null;
}

/// The sessions root, which holds one directory per project.
fn sessionsRoot(s: *App) !Io.Dir {
    return s.engine.sessionDir().openDir(s.io, "../..", .{ .iterate = true });
}

/// This directory's sessions, or every project's, or null once a note says
/// they cannot be read.
fn readSessions(s: *App, all: bool) !?Sessions {
    const unreadable = "Cannot read the sessions";
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const project = s.engine.sessionDir().realPathFileAlloc(s.io, "..", ar.allocator()) catch {
        try s.note(unreadable);
        return null;
    };
    const root = s.sessionsRoot() catch {
        try s.note(unreadable);
        return null;
    };
    defer root.close(s.io);
    const now = Io.Clock.real.now(s.io).toMilliseconds();
    // `--resume` refuses a session launched in another stable environment.
    const env = try rt.fingerprint(s.a, s.engine.base);
    return Sessions.load(s.a, s.io, root, env, .{
        .current = s.engine.opts.session_id,
        .now_ms = now,
        .here = Io.Dir.path.basename(project),
        .home = s.view.home_dir,
        .all = all,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try s.note(unreadable);
            return null;
        },
    };
}

/// What /resume asked for, outside the view lock.
fn sessionAction(s: *App, act: Sessions.Action) !void {
    switch (act) {
        .none, .close => {},
        .open => |p| try s.choose(p),
        .rename => |r| try s.renameSession(r.pick, r.name),
        .scope => |f| try s.rescope(f),
        .preview => |p| try s.startPreview(p),
    }
}

/// Space in /resume: read and lay out the selected session's transcript on
/// one worker, never on this thread, which a long journal would stall. A
/// newer request cancels and joins the one before it, so only the latest
/// result reaches the list.
fn startPreview(s: *App, p: Sessions.Pick) !void {
    s.previews.cancel(s.io);
    const width = s.terminal.screen.width;
    const tv = try s.previewView();
    errdefer {
        tv.deinit();
        s.a.destroy(tv);
    }
    const ar = try s.a.create(std.heap.ArenaAllocator);
    ar.* = .init(s.a);
    errdefer {
        ar.deinit();
        s.a.destroy(ar);
    }
    const pick = try p.copy(ar.allocator());
    s.previews.concurrent(s.io, loadPreview, .{ s, tv, ar, pick, width }) catch |err| {
        // The preview says why it is empty.
        var buf: [64]u8 = undefined;
        try s.showPreview(p, tv, width, &.{}, try std.fmt.bufPrint(&buf, "Cannot read the transcript: {t}", .{err}));
        ar.deinit();
        s.a.destroy(ar);
    };
}

fn loadPreview(s: *App, tv: *View, ar: *std.heap.ArenaAllocator, p: Sessions.Pick, width: u16) void {
    defer {
        ar.deinit();
        s.a.destroy(ar);
    }
    s.previewSession(tv, p, width) catch {};
    s.wake();
}

/// Fill `tv`, which this takes, with the transcript of `p` up to the head the
/// list saw, read from its journal only now and laid out `width` wide, and
/// show it; empty when it cannot be read. A newer preview cancels it between
/// records and between cells.
fn previewSession(s: *App, tv: *View, p: Sessions.Pick, width: u16) !void {
    errdefer {
        tv.deinit();
        s.a.destroy(tv);
    }
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var nodes: std.ArrayList(*const m.EventNode) = .empty;
    if (p.head) |head| if (s.readPreview(a, p, head)) |sv| {
        for (sv.lineage) |step| if (sv.batches[step.batch].verified) try nodes.append(a, step.node);
    } else |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {},
    };
    try tv.replay(nodes.items);
    try tv.prepare(width);
    try s.showPreview(p, tv, width, nodes.items, null);
}

fn readPreview(s: *App, a: A, p: Sessions.Pick, head: u64) !rt.inventory.Salvage {
    const root = try s.sessionsRoot();
    defer root.close(s.io);
    const project = try root.openDir(s.io, p.project, .{ .follow_symlinks = false });
    defer project.close(s.io);
    const dir = try project.openDir(s.io, p.id, .{ .follow_symlinks = false });
    defer dir.close(s.io);
    return rt.inventory.peekUpTo(a, s.io, dir, head);
}

/// Hand `tv`, read from `nodes`, to the list, which drops it unless `p` is
/// still being previewed; `why` replaces its facts when it could not be read.
fn showPreview(s: *App, p: Sessions.Pick, tv: *View, width: u16, nodes: []const *const m.EventNode, why: ?[]const u8) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    const list = s.sessionList() orelse {
        tv.deinit();
        s.a.destroy(tv);
        return;
    };
    const e = list.index.chosen() orelse {
        tv.deinit();
        s.a.destroy(tv);
        return;
    };
    try list.showTranscript(p.project, p.id, tv, width, why orelse try Sessions.previewFacts(ar.allocator(), e, nodes));
}

/// A preview laid out for another width is read again at this one, on the worker.
fn refreshPreview(s: *App) !void {
    var kept = std.heap.ArenaAllocator.init(s.a);
    defer kept.deinit();
    const p = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        const list = s.sessionList() orelse return;
        break :blk try (list.restale() orelse return).copy(kept.allocator());
    };
    try s.startPreview(p);
}

/// A view for the /resume preview. Its links live in the main view's pool,
/// which outlives the cells a closed preview leaves on screen until the next
/// frame; its images are named, never read.
fn previewView(s: *App) !*View {
    const tv = try s.a.create(View);
    tv.* = .{ .a = s.a, .io = s.io, .host = s.view.host, .model = "", .effort = "", .active = s.view.active, .home_dir = s.view.home_dir, .borrowed_links = &s.view.link_pool, .read_images = false };
    return tv;
}

/// Ctrl+A or Ctrl+W in /resume: read the sessions again for `f`, keeping the search.
fn rescope(s: *App, f: Index.Filter) !void {
    var fresh = (try s.readSessions(f.range != .directory)) orelse return;
    var owned = true;
    defer if (owned) fresh.deinit();
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    const old = s.sessionList() orelse return;
    fresh.index.filter = f;
    try fresh.index.keep(fresh.arena.allocator(), &old.index);
    try fresh.search(old.query.text());
    old.deinit();
    old.* = fresh;
    owned = false;
}

/// Enter in /resume on `p`. The list is a snapshot, so first ask again
/// whether it can be resumed, and for another project's session whether its
/// launch directory still leads to it: if so, end this session as /exit does
/// and let `run` start the other; if not, stay here and show the list as it
/// is now, with why.
fn choose(s: *App, p: Sessions.Pick) !void {
    const why = check: {
        const root = s.sessionsRoot() catch break :check Index.State.gone;
        defer root.close(s.io);
        const project = root.openDir(s.io, p.project, .{ .follow_symlinks = false }) catch break :check .gone;
        defer project.close(s.io);
        if (p.elsewhere) |dir| if (!Index.placed(s.a, s.io, dir, p.project)) break :check .moved;
        break :check Index.recheck(s.a, s.io, project, p.id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break :check .incomplete,
        };
    } orelse {
        const id = try s.a.dupe(u8, p.id);
        errdefer s.a.free(id);
        const dir = if (p.elsewhere) |d| try s.a.dupe(u8, d) else null;
        errdefer if (dir) |d| s.a.free(d);
        const project = try s.a.dupe(u8, p.project);
        errdefer s.a.free(project);
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.closeOverlay();
        s.next = id;
        s.next_dir = dir;
        s.next_project = project;
        s.quitting = true;
        return;
    };
    const every = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        break :blk (s.sessionList() orelse return).index.every;
    };
    var fresh = (try s.readSessions(every)) orelse return;
    var owned = true;
    defer if (owned) fresh.deinit();
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    const old = s.sessionList() orelse return;
    fresh.index.filter = old.index.filter;
    try fresh.index.keep(fresh.arena.allocator(), &old.index);
    try fresh.refresh(old.query.text(), p.project, p.id, why);
    old.deinit();
    old.* = fresh;
    owned = false;
    var buf: [96]u8 = undefined;
    try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s} {s}", .{ p.id[0..@min(p.id.len, 8)], switch (why) {
        .busy => "is now in use by another Hanu",
        .incomplete => "cannot be resumed: its journal is incomplete or unreadable",
        .moved => "cannot be resumed: its launch directory is gone or moved",
        else => "no longer exists",
    } }));
}

/// Ctrl+R in /resume: name `p` under its journal lock, so a session another
/// Hanu holds is refused and marked in use.
fn renameSession(s: *App, p: Sessions.Pick, name: []const u8) !void {
    const Outcome = union(enum) { done, held, failed: anyerror };
    const outcome: Outcome = blk: {
        const root = s.sessionsRoot() catch |err| break :blk .{ .failed = err };
        defer root.close(s.io);
        const project = root.openDir(s.io, p.project, .{ .follow_symlinks = false }) catch |err| break :blk .{ .failed = err };
        defer project.close(s.io);
        rt.inventory.renameIdle(s.io, project, p.id, name) catch |err| break :blk switch (err) {
            error.SessionRunning => .held,
            else => .{ .failed = err },
        };
        break :blk .done;
    };
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    const list = s.sessionList() orelse return;
    var buf: [160]u8 = undefined;
    const short = p.id[0..@min(p.id.len, 8)];
    switch (outcome) {
        .done => {
            try list.renamed(p.id, p.project, name);
            try s.view.showFeedback(try std.fmt.bufPrint(&buf, "renamed {s}: {s}", .{ short, name }));
        },
        .held => {
            try list.refresh(list.query.text(), p.project, p.id, .busy);
            try s.view.showFeedback(try std.fmt.bufPrint(&buf, "{s} is in use by another Hanu: not renamed", .{short}));
        },
        .failed => |err| try s.view.showFeedback(try std.fmt.bufPrint(&buf, "Cannot rename {s}: {t}", .{ short, err })),
    }
}

/// /rename NAME names this session as `hanu -n` does; alone it shows the name.
fn rename(s: *App, arg: []const u8) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = s.engine.sessionDir();
    if (arg.len == 0) {
        const name = rt.inventory.readName(a, s.io, dir) catch return s.note("Cannot read the session name");
        return s.note(if (name) |n| try a.print("name: {s}", .{n}) else "No name · /rename NAME sets one");
    }
    if (!rt.inventory.validName(arg)) return s.note("Invalid name: use " ++ rt.inventory.name_rule);
    rt.inventory.writeName(s.io, dir, arg) catch |err| return s.note(try a.print("Cannot rename: {t}", .{err}));
    try s.note(try a.print("renamed: {s}", .{arg}));
}

const desktop = switch (builtin.os.tag) {
    .macos => .{ .opener = "open", .linux = false },
    .linux => .{ .opener = "xdg-open", .linux = true },
    else => @compileError("unsupported Hanu host"),
};

fn nonempty(env: *const std.process.Environ.Map, name: []const u8) bool {
    const value = env.get(name) orelse return false;
    return value.len != 0;
}

fn copyOnly(env: *const std.process.Environ.Map) bool {
    return nonempty(env, "SSH_CONNECTION") or nonempty(env, "SSH_TTY") or
        (desktop.linux and !nonempty(env, "DISPLAY") and !nonempty(env, "WAYLAND_DISPLAY"));
}

fn copyLink(s: *App, uri: []const u8, remote: bool) !void {
    try s.view.enqueueCopy(uri);
    try s.view.showFeedback(if (remote) "copied link (remote/no display)" else "copied link (opener unavailable)");
}

fn spawnOpener(s: *App, uri: []const u8) !std.process.Child {
    // Never search the (possibly tool-changed) cwd, or pass the provider key.
    var paths = std.mem.splitScalar(u8, s.engine.base.get("PATH") orelse "", ':');
    while (paths.next()) |dir| {
        if (!Io.Dir.path.isAbsolute(dir)) continue;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const exe = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, desktop.opener }) catch continue;
        Io.Dir.accessAbsolute(s.io, exe, .{ .execute = true }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        return std.process.spawn(s.io, .{
            .argv = &.{ exe, uri },
            .environ_map = s.engine.base,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            // Zig 0.17 on Linux returns exec failure without the forked PID.
            // Reap only this opener task's child, never a runtime worker's Bash.
            if (desktop.linux) {
                const linux = std.os.linux;
                const nothread = 0x20000000; // __WNOTHREAD
                var status: i32 = undefined;
                while (linux.errno(linux.wait4(0, &status, nothread, null)) == .INTR) {}
            }
            return err;
        };
    }
    return error.FileNotFound;
}

/// The URI is interned until after stop joins this group. Only the TTY owner
/// writes the queued OSC. Neither PATH lookup nor waiting holds the view lock.
fn launch(s: *App, uri: []const u8, id: usize) void {
    var result: ?bool = null;
    defer {
        s.view.mutex.lockUncancelable(s.io);
        defer s.view.mutex.unlock(s.io);
        s.opening -= 1;
        if (id == s.view.feedback_id) {
            if (result) |ok| {
                s.view.clearFeedback();
                s.view.feedback.print(s.a, "{s} {s}", .{ if (ok) "opened" else "open failed", uri }) catch {};
            } else s.copyLink(uri, false) catch {};
            s.wake();
        }
    }
    var child = s.spawnOpener(uri) catch return;
    result = false;
    // Threaded.wait invalidates its handle even on cancellation. Retain the
    // original for uncancelable cleanup if shutdown interrupted the wait.
    var waiter = child;
    const term = waiter.wait(s.io) catch {
        posix.kill(child.id.?, .KILL) catch {};
        child.kill(s.io);
        return;
    };
    result = term == .exited and term.exited == 0;
}

fn syncPointer(s: *App) bool {
    const mouse = s.pointer orelse return false;
    const uri = if (s.terminal.window().readCell(mouse.col, mouse.row)) |cell| cell.link.uri else "";
    const shape: v.Mouse.Shape = if (uri.len != 0) .pointer else .default;
    if (s.terminal.screen.mouse_shape == shape) return false;
    s.terminal.setMouseShape(shape);
    return true;
}

fn mouseEvent(s: *App, mouse: framing.Mouse) !void {
    // Mouse reporting is on only while an overlay holds the alternate screen.
    if (s.overlay == null) return;
    s.pointer = mouse;
    switch (mouse.kind) {
        .release, .drag, .press => {
            if (mouse.button != .left) return;
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (mouse.kind == .press and s.view.feedback.items.len > 0) {
                s.view.clearFeedback();
                s.repaint = true;
            }
            const changed = if (s.overlay) |*o| try o.mouse(&s.view, mouse) else false;
            if (changed) s.repaint = true;
            if (!mouse.ctrl or mouse.kind != .press) return;
            const uri = if (s.terminal.window().readCell(mouse.col, mouse.row)) |cell| cell.link.uri else return;
            if (!proto.isUrl(uri)) return;
            s.repaint = true;
            if (copyOnly(s.engine.base)) return s.copyLink(uri, true);
            if (s.opening >= 4) return s.view.showFeedback("Link opener busy");
            try s.view.feedback.print(s.a, "opening {s}", .{uri});
            s.openers.concurrent(s.io, launch, .{ s, uri, s.view.feedback_id }) catch return s.copyLink(uri, false);
            s.opening += 1;
        },
        .wheel_up, .wheel_down => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const by: i64 = if (mouse.kind == .wheel_up) -3 else 3;
            if (s.overlay) |*o| {
                o.scroll(&s.view, by) catch |err| {
                    s.closeOverlay();
                    try s.view.note(@errorName(err));
                };
            }
        },
        .move => if (!s.syncPointer()) return,
    }
    s.repaint = true;
}

pub fn event(s: *App, e: framing.Event) !void {
    // Input read together with the Enter that switched sessions belongs to
    // neither: this session has ended, and the next one has not started.
    if (s.next != null) return;
    if (e == .mouse) return s.mouseEvent(e.mouse);
    if (e == .unbound) return s.editor.interrupt();
    // Placement ACKs are APCs too. Repainting in response to each one would
    // continuously resend placements and defeat the idle poll.
    if (e == .graphics and s.terminal.caps.kitty_graphics) return;
    s.repaint = true;
    switch (e) {
        .paste_start => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            s.loan = null;
            s.receiveEdit();
            s.editor.startPaste();
        },
        .paste_end => try s.editor.endPaste(s.a),
        .graphics => s.terminal.caps.kitty_graphics = true,
        .cursor_position => |p| s.caret = .{ p.row, p.col },
        .query => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try s.view.emitStatus();
        },
        .keyboard => {
            if (!s.terminal.caps.kitty_keyboard) {
                s.terminal.caps.kitty_keyboard = true;
                try s.terminal.enableDetectedFeatures(s.tty.writer());
            }
        },
        .mouse, .unbound => unreachable,
        .key => |k| {
            // A key that never reaches the editor still ends its edit chains.
            var pressed = false;
            defer if (!pressed) s.editor.interrupt();
            // Before any overlay: Ctrl+Z suspends from every view.
            if (!k.pasted and k.k.matches('z', .{ .ctrl = true })) return s.pause();
            var picked: ?Sessions.Action = null;
            var kept = std.heap.ArenaAllocator.init(s.a);
            defer kept.deinit();
            const modal: ?overlays.Action = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.receiveEdit();
                if (s.loan != null and !k.pasted and k.k.matchExact(v.Key.up, .{ .alt = true })) return;
                s.loan = null; // claim won, or this key revokes it before touching the editor
                s.view.clearFeedback();
                // The viewer's selection lives in the view and `y` copies it.
                if (s.overlay == null or s.overlay.? != .transcript) s.view.selection.clear();
                // Dismiss transient hints with the next input, without an idle timer.
                s.view.hint.clearRetainingCapacity();
                const o = if (s.overlay) |*o| o else {
                    if (!k.pasted and k.k.matches('p', .{ .ctrl = true })) {
                        _ = try s.openLog(.smart);
                        return;
                    }
                    break :blk null;
                };
                const act: overlays.Action = o.key(&s.view, k.k, k.pasted) catch |err| close: {
                    try s.view.note(@errorName(err));
                    break :close .close;
                };
                switch (act) {
                    .none, .agents => {},
                    // The overlay owns the text; keep a copy past the lock.
                    .session => |asked| picked = try asked.copy(kept.allocator()),
                    .close, .rewind => s.closeOverlay(),
                    .logs => _ = try s.openLog(.logs),
                    .pager => _ = try s.openLog(.pager),
                }
                break :blk act;
            };
            if (modal) |action| {
                // A closed /usage panel leaves no read behind; joined outside the lock they take.
                if (action == .close) s.stopReaders();
                if (action == .agents) s.readAgents();
                if (action == .rewind) _ = try s.ctl(.{ .rewind = action.rewind });
                if (picked) |act| try s.sessionAction(act);
                try s.askWindow(.ask);
                return; // never forward modal keys (including Esc) to the editor/runtime
            }
            if (!k.pasted and try s.slashKey(k.k)) return;
            const now = Io.Clock.awake.now(s.io).toMilliseconds();
            pressed = true;
            const browsing = s.editor.search != null or k.k.matches(v.Key.up, .{}) or k.k.matches(v.Key.down, .{});
            const action = try s.editor.press(s.a, k.k, k.pasted, s.worker != null and !s.turn_ended.load(.acquire), now);
            // A draft recalled from history or search does not open the popup.
            if (browsing or action == .recall) s.view.slash.dismiss(s.editor.bytes.items);
            switch (action) {
                .none => {},
                .submit => {
                    const full = try s.editor.expand(s.a);
                    defer if (full) |text| s.a.free(text);
                    try s.submit(full orelse s.editor.bytes.items);
                },
                .recall => try s.recall(),
                .exit => s.quitting = true,
                .hint => try s.note("Ctrl-C again within 1.5s to exit"),
                .cancel => _ = try s.ctl(.cancel),
                .complete => try s.complete(),
                .too_long => try s.note("editor limit: 64 KiB"),
                else => {
                    try s.view.mutex.lock(s.io);
                    defer s.view.mutex.unlock(s.io);
                    switch (action) {
                        // Scrollback is the terminal's. PgUp and Home open the viewer.
                        .page_up, .home => {
                            s.overlay = overlays.transcript(&s.view);
                            s.view.viewer_from = if (action == .home) .home else .page_up;
                        },
                        .page_down, .end => {},
                        .thinking => s.overlay = overlays.progressView(&s.view),
                        .card => s.overlay = overlays.transcript(&s.view),
                        else => unreachable,
                    }
                },
            }
            // Progress may open on the window of an earlier page.
            if (action == .thinking) try s.askWindow(.ask);
        },
    }
}

fn draw(s: *App, frame: *std.heap.ArenaAllocator) !i32 {
    _ = frame.reset(.retain_capacity);
    var size = try s.tty.getWinsize();
    if (size.cols == 0) size.cols = 80;
    if (size.rows == 0) size.rows = 24;
    // A taller primary screen holds the frame up to 200 ms for the caret.
    const moved = size.rows != s.region.rows or size.cols != s.region.cols;
    // The picker's state is read only under the lock.
    const full = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        break :blk s.fullWindow();
    };
    // Ask for the caret on the primary screen, not the alternate one.
    if (moved and !full and s.terminal.state.alt_screen) try s.leaveOverlay(s.tty.writer(), size.rows, size.cols);
    var caret: ?[2]u16 = null;
    if (!full and s.region.change(size.rows, size.cols) == .taller) {
        caret = try s.awaitCaret(200);
        // A signal or a Ctrl+Z read while waiting: paint nothing.
        if (s.quitting or !s.held) return -1;
        // The wait may have taken the wake of another resize. A caret from
        // before it says nothing about the new size, which then reprints.
        const now = try s.tty.getWinsize();
        if (now.rows != 0 and now.cols != 0 and (now.rows != size.rows or now.cols != size.cols)) {
            size = now;
            caret = null;
        }
    }
    try s.pollTasks(Io.Clock.awake.now(s.io).toMilliseconds());
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    s.receiveEdit();
    const w = s.tty.writer();
    if (s.view.graphics) |g| g.drain(s.a);
    // hc 0.1.17 reports its immutable launch directory and separately samples the
    // foreground process cwd. Mirror only committed cwd, never an in-flight Bash cd.
    if (s.view.cwd_dirty) {
        s.view.cwd_dirty = false;
        std.process.setCurrentPath(s.io, s.view.cwd.items) catch |err| try s.view.note(@errorName(err));
    }
    if (s.view.pending.items.len != 0) {
        try w.writeAll(s.view.pending.items);
        try w.flush();
        s.view.pending.clearRetainingCapacity();
    }
    try s.paint(frame.allocator(), w, size.rows, size.cols, caret);
    if (!s.view.ready) {
        s.view.ready = true;
        try s.view.emitStatus();
        try w.writeAll(s.view.pending.items);
        try w.flush();
        s.view.pending.clearRetainingCapacity();
    } // first idle only after the first rendered, input-ready frame
    s.repaint = false;
    // A purely decorative repaint must leave a quiet interval for hc's input-settle gate.
    // Keyboard, resize and phase changes wake poll without waiting for this timeout.
    s.poll_wait = false;
    if (s.view.status == .working) return View.frame_ms;
    // Progress and a running task's pager keep their clocks, facts and
    // followed output live while idle too.
    s.poll_wait = s.watching();
    return s.pollWait(-1);
}

/// How long the loop may wait after a frame. While idle under Progress or a
/// live pager, until the absolute deadline: a slow paint must not push the
/// next read back.
fn pollWait(s: *const App, interval: i32) i32 {
    if (!s.poll_wait) return interval;
    const left = s.poll_at - Io.Clock.awake.now(s.io).toMilliseconds();
    return @intCast(std.math.clamp(left, 1, 1000));
}

/// Progress, or the pager on a running background task.
fn watching(s: *const App) bool {
    const o = s.overlay orelse return false;
    return o == .progress or o.task() != null;
}

/// While no turn runs the UI thread owns the runtime: read the task window
/// that Progress or a live pager shows once a second. Workers publish no
/// event per archive read, so this is how observed bytes and states keep
/// moving after an archive stops growing. A new page comes from askWindow.
/// During a turn the owner delivers the window, and the deadline posts again
/// a page the full queue refused. Either way the pager follows the copied
/// rows at the same deadline; a redraw before it touches no file.
fn pollTasks(s: *App, now: i64) !void {
    const cursor = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (!s.watching()) return;
        // A key's redraw before the deadline reads neither the window nor the pager's file.
        if (now < s.poll_at) return;
        s.poll_at = now + 1000;
        if (s.worker != null or s.view.owner == null) break :blk null;
        break :blk s.view.task_cursor;
    };
    if (cursor == null and s.worker != null) try s.askWindow(.retry);
    // Borrowed until the next call; copied under the view lock.
    const tasks = if (cursor) |at| s.engine.taskWindow(at) else null;
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    if (tasks) |rows| try s.view.setTasks(rows);
    const o = if (s.overlay) |*o| o else return;
    const id = o.task() orelse return;
    if (s.view.settled(id)) |b| return o.pager.backgroundFacts(s.a, s.engine, b.archive, b.bg.?, false);
    const facts = (s.view.findTask(id) orelse return).progress orelse return;
    var buf: [128]u8 = undefined;
    try o.pager.backgroundFacts(s.a, s.engine, try livePath(&buf, id, facts), facts, true);
}

/// A running task's own archive by full ID, once it has one.
fn livePath(buf: *[128]u8, id: m.task.Id, facts: m.task.Progress) !?[]const u8 {
    if (!facts.hasArchive()) return null;
    var name: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&name);
    return try m.task.archivePath(buf, try id.text(fixed.allocator()));
}

/// On the owner's thread: the window Progress asked for. Caller holds view.mutex.
fn ownWindow(s: *App) !void {
    try s.view.setTasks(s.engine.taskWindow(s.view.task_cursor));
}

fn winsize(rows: u16, cols: u16) v.Winsize {
    return .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 };
}

fn sheet(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, winsize(rows, cols));
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

/// Send `CSI 6n` and read input until the reply or the deadline. Keys that
/// arrive meanwhile are handled as usual.
fn awaitCaret(s: *App, ms: i64) !?[2]u16 {
    // vaxis's test tty has no descriptor outside Linux; there is no terminal to ask.
    if (comptime !@hasField(v.Tty, "fd")) return null;
    s.caret = null;
    s.decoder.cpr_pending +|= 1;
    try s.tty.writer().writeAll(v.ctlseqs.cursor_position_request);
    try s.tty.writer().flush();
    const deadline = Io.Clock.awake.now(s.io).toMilliseconds() + ms;
    // A Ctrl+Z read meanwhile releases the terminal: stop reading it.
    while (s.caret == null and !s.quitting and s.held) {
        const left = deadline - Io.Clock.awake.now(s.io).toMilliseconds();
        if (left <= 0) break;
        const ready = try waitReady(s.io, s.ttyFd(), s.wake_fds[0], @intCast(left));
        if (ready.count == 0) break;
        if (ready.wake_events != 0) {
            try s.drainWake(ready.wake_events);
            if (s.signaled()) break;
            _ = try s.joinFinished();
        }
        if (ready.tty and !try s.readInput()) break;
    }
    if (s.caret == null) s.decoder.cpr_pending = 0;
    s.repaint = true;
    return s.caret;
}

/// The /resume list and /usage, drawn as a bottom panel on the primary
/// screen; the /resume preview takes the alternate screen like the other overlays.
fn panel(s: *App) ?*Overlay {
    if (s.overlay) |*o| if (o.* == .usage) return o;
    const list = s.sessionList() orelse return null;
    return if (list.mode == .preview) null else &s.overlay.?;
}

/// An overlay that holds the alternate screen.
fn fullWindow(s: *App) bool {
    return s.overlay != null and s.panel() == null;
}

/// Rows the panel leaves to the transcript above it: the session header and
/// its gap as committed at `cols`, or none when the rest would be too short
/// for the picker's full layout.
fn panelKeep(rows: u16, cols: u16) u16 {
    const keep = cells.headerRows(cols -| 1) + 1;
    return if (rows >= keep + Sessions.full_rows) keep else 0;
}

/// One frame. Overlays use the alternate screen; the main view and the
/// /resume panel are the inline region on the primary screen. Caller holds
/// view.mutex.
fn paint(s: *App, a: A, w: *Io.Writer, rows: u16, cols: u16, caret: ?[2]u16) !void {
    const vx = s.terminal;
    if (s.fullWindow() and !vx.state.alt_screen) {
        s.saved = vx.state.cursor;
        try vx.enterAltScreen(w);
        try vx.setMouseMode(w, true);
        try vx.resize(s.a, w, winsize(rows, cols));
    } else if (!s.fullWindow() and vx.state.alt_screen) try s.leaveOverlay(w, rows, cols);
    if (s.fullWindow()) {
        const o = &s.overlay.?;
        if (vx.screen.width != cols or vx.screen.height != rows) {
            // Resize replaces both screens, not the terminal's actual OSC 22 shape.
            const sent = vx.screen_last.mouse_shape;
            try vx.resize(s.a, w, winsize(rows, cols));
            vx.screen_last.mouse_shape = sent;
        }
        try o.render(&s.view, a, vx.window(), s.view.palette());
        _ = s.syncPointer();
        return vx.render(w);
    }
    const r = &s.region;
    const reprint = switch (r.change(rows, cols)) {
        .none => false,
        .taller => !try r.taller(vx, w, rows, if (caret) |c| c[0] else null),
        .reprint => true,
    };
    // A reprint goes out in one write: until then the old screen stays.
    var whole: Io.Writer.Allocating = .init(s.a);
    defer whole.deinit();
    const out = if (reprint) &whole.writer else w;
    try out.writeAll(v.ctlseqs.sync_set);
    if (reprint) {
        // Clear the screen and the scrollback, then commit every cell again
        // at the new size.
        try r.reprint(vx, out, rows, cols);
        s.view.commit = .{};
    }
    if (s.page_break) {
        s.page_break = false;
        try r.pageBreak(vx, out);
    }
    try s.commit(a, out);
    // The live area is laid out against the whole screen, then placed on the
    // region's last rows, over the pad; only the popup and the /resume panel
    // cover tail rows. The panel leaves the oldest rows on screen above it,
    // the session header in a short session.
    const live = try sheet(a, r.cols, r.rows);
    var top: u16 = undefined;
    var cover: usize = undefined;
    if (s.panel()) |o| {
        const keep = panelKeep(r.rows, r.cols);
        top = keep;
        cover = r.tail.items.len -| keep;
        try o.render(&s.view, a, live.child(.{ .y_off = top }), s.view.palette());
    } else {
        try s.view.render(a, live, &s.editor);
        top = s.view.live_top;
        cover = s.view.popup_rows;
    }
    const live_h = r.rows - top;
    try r.settle(vx, out, live_h, @intCast(@min(cover, live_h)));
    const win = vx.window();
    win.clear();
    const h = r.height();
    const at = h -| live_h;
    r.paintTail(win, at);
    for (top..r.rows) |y| {
        const to = at + (y - top);
        if (to >= h) break;
        for (0..r.cols) |x| win.writeCell(@intCast(x), @intCast(to), live.readCell(@intCast(x), @intCast(y)).?);
    }
    const cursor = live.screen.cursor;
    if (live.screen.cursor_vis and cursor.row >= top and at + cursor.row - top < h) {
        win.showCursor(cursor.col, at + cursor.row - top);
    } else win.hideCursor();
    try vx.render(out);
    if (reprint) {
        try w.writeAll(whole.written());
        try w.flush();
    }
}

/// Commit finished cells a screen of rows at a time, each painted before it
/// can scroll away.
fn commit(s: *App, a: A, w: *Io.Writer) !void {
    const vx = s.terminal;
    const r = &s.region;
    if (!s.view.committing()) return;
    // One sheet for every chunk: a reprint commits the whole transcript.
    const rows_ = try sheet(a, @max(1, r.cols - 1), r.rows);
    while (s.view.committing()) {
        rows_.clear();
        const n = try s.view.commitInto(a, rows_);
        if (n == 0) break;
        // Settle between chunks only. The caller fits the last chunk and
        // the live area together so they scroll just once.
        if (r.tail.items.len > r.height()) try r.settle(vx, w, 0, 0);
        for (0..n) |y| {
            const row = try Region.capture(r.a, rows_, @intCast(y));
            errdefer row.deinit(r.a);
            try r.tail.append(r.a, row);
        }
    }
}

/// Back to the primary screen: mouse reporting off, the default pointer,
/// the cursor where vaxis left it, then a full repaint of the region.
fn leaveOverlay(s: *App, w: *Io.Writer, rows: u16, cols: u16) !void {
    const vx = s.terminal;
    try vx.setMouseMode(w, false);
    vx.state.mouse = false; // vaxis leaves the flag set when it turns reporting off
    if (vx.screen_last.mouse_shape != .default) try w.print(v.ctlseqs.osc22_mouse_shape, .{"default"});
    vx.screen.mouse_shape = .default;
    vx.screen_last.mouse_shape = .default;
    s.pointer = null;
    try vx.exitAltScreen(w);
    vx.state.cursor = s.saved;
    // Resized meanwhile: paint reprints, or finds a taller region from the
    // caret. Moving up by the saved row could pass the region's top.
    if (rows == s.region.rows and cols == s.region.cols) try s.region.regrid(vx, w);
}

/// Leave only the committed rows on screen at exit.
fn finishScreen(s: *App) void {
    const w = s.tty.writer();
    const size = s.tty.getWinsize() catch winsize(s.region.rows, s.region.cols);
    s.finishTo(w, size.rows, size.cols) catch {};
    w.flush() catch {};
}

/// The terminal may have changed size behind an overlay: leave it at the
/// current size and reprint, as a frame would.
fn finishTo(s: *App, w: *Io.Writer, rows: u16, cols: u16) !void {
    // A start that failed before the region began left nothing on screen.
    if (s.region.rows == 0 or s.stale) return;
    if (s.terminal.state.alt_screen) s.leaveOverlay(w, rows, cols) catch {};
    if (rows != 0 and cols != 0 and s.region.change(rows, cols) != .none) {
        try s.region.reprint(s.terminal, w, rows, cols);
        s.view.commit = .{};
    }
    // Cells published while an overlay was open have not committed yet.
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    try s.commit(frame.allocator(), w);
    try s.region.settle(s.terminal, w, 0, 0);
    try s.region.finish(s.terminal, w);
}

/// SIGTERM or SIGHUP arrived: quit through the normal exit path. Each wake
/// reader asks right after draining the pipe, and the loop before it joins a
/// worker or takes the terminal back.
fn signaled(s: *App) bool {
    if (Signals.exit.swap(false, .acq_rel)) {
        s.quitting = true;
        if (Signals.hangup.swap(false, .acq_rel)) s.hung_up = true;
    }
    return s.quitting;
}

/// Hand the terminal back, for exit, a signal, Ctrl+Z or a /resume
/// relaunch: the committed rows stay on the primary screen, then the
/// alternate screen, mouse reporting, the pointer shape, bracketed paste and
/// the kitty keyboard go off, hc hears `clear`, and the line discipline is
/// cooked again. This is the last change to the terminal's modes until
/// `acquire`. Write errors are ignored, as on a hung-up terminal; after
/// SIGHUP a write that would block is dropped. A second call does nothing.
fn release(s: *App) void {
    if (!s.held) return;
    s.held = false;
    // At exit the worker may still publish until shutdown joins it.
    s.view.mutex.lockUncancelable(s.io);
    defer s.view.mutex.unlock(s.io);
    Handback.lock();
    defer Handback.unlock();
    if (Handback.recovered) return;
    // Hanu's own descriptor of /dev/tty: the shell's stays blocking.
    if (comptime @hasField(v.Tty, "termios")) if (s.hung_up) {
        const fd = s.tty.fd.handle;
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(u32, 0));
        if (posix.errno(rc) == .SUCCESS) {
            const flags: usize = @intCast(rc);
            _ = posix.system.fcntl(fd, posix.F.SETFL, flags | @as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK")));
        }
    };
    s.finishScreen();
    const vx = s.terminal;
    const w = s.tty.writer();
    if (vx.screen_last.mouse_shape != .default) w.print(v.ctlseqs.osc22_mouse_shape, .{"default"}) catch {};
    vx.screen.mouse_shape = .default;
    vx.screen_last.mouse_shape = .default;
    s.pointer = null;
    const unicode = vx.caps.unicode == .unicode and !vx.caps.explicit_width;
    vx.resetState(w) catch {};
    if (unicode) w.writeAll(v.ctlseqs.unicode_reset) catch {};
    w.writeAll(proto.clear) catch {};
    w.flush() catch {};
    // After a hangup, do not wait for output nobody may read.
    if (comptime @hasField(v.Tty, "termios")) posix.tcsetattr(s.tty.fd.handle, if (s.hung_up) .NOW else .FLUSH, s.tty.termios) catch {};
    // A panic from here on finds nothing to undo; its reset would only move the cursor.
    v.tty.global_tty = null;
}

/// Take the terminal back after `release`: raw mode, then the modes Hanu
/// starts with. The terminal state the shell left becomes the one restored.
fn acquire(s: *App) !void {
    if (s.held) return;
    Handback.lock();
    defer Handback.unlock();
    if (comptime @hasField(v.Tty, "termios")) s.tty.termios = try v.tty.PosixTty.makeRaw(s.tty.fd.handle);
    s.held = true;
    v.tty.global_tty = s.tty.*;
    const w = s.tty.writer();
    try s.terminal.enableDetectedFeatures(w);
    try s.terminal.setBracketedPaste(w, true);
}

/// Ctrl+Z, which raw mode delivers as a key: hand the terminal back and stop
/// as the shell's job. Execution continues here after SIGCONT; the decoder
/// drops the rest of what it read, and the loop takes the terminal again
/// once this process group owns it.
fn pause(s: *App) void {
    s.release();
    s.stale = true;
    posix.raise(.TSTP) catch {};
    s.repaint = true;
}

/// After Ctrl+Z: once in the foreground, take the terminal, then start a new
/// region at the caret below what the shell printed, without erasing
/// anything. The old region's rows stay where they are. A pending SIGTERM or
/// SIGHUP wins over all of it.
fn reacquire(s: *App) !void {
    if (s.signaled() or !s.foreground()) return;
    try s.acquire();
    const caret = try s.awaitCaret(500);
    // A Ctrl+Z or a signal read while waiting wins.
    if (!s.held or s.quitting) return;
    var size = try s.tty.getWinsize();
    if (size.cols == 0) size.cols = 80;
    if (size.rows == 0) size.rows = 24;
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.region.start(s.terminal, s.tty.writer(), size.rows, size.cols, if (caret) |c| c[0] else null);
    s.stale = false;
    // release told hc `clear`; the next frame repeats the current state.
    try s.view.emitStatus();
    s.repaint = true;
}

/// Whether this process group owns the terminal, as after `fg` but not `bg`.
fn foreground(s: *App) bool {
    if (comptime !@hasField(v.Tty, "termios")) return true;
    const fd = s.tty.fd.handle;
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var owner: posix.pid_t = 0;
        if (linux.errno(linux.tcgetpgrp(fd, &owner)) != .SUCCESS) return false;
        return owner == @as(posix.pid_t, @intCast(linux.getpgid(0)));
    }
    const C = struct {
        extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
        extern "c" fn getpgrp() posix.pid_t;
    };
    return C.tcgetpgrp(fd) == C.getpgrp();
}

/// Without the terminal at exit: point standard output and error at
/// /dev/null when they are terminals, so held log lines and an error `main`
/// reports neither stop Hanu with SIGTTOU from the background nor block on a
/// terminal that hung up.
fn disown(io: Io) void {
    const sink = Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only }) catch return;
    defer sink.close(io);
    for ([_]Io.File{ .stdout(), .stderr() }) |f| {
        if (f.isTty(io) catch false) _ = posix.system.dup2(sink.handle, f.handle);
    }
}

const Ready = struct { count: usize, tty: bool, wake_events: i16 };

/// Wait for input on the terminal or the wake pipe. A negative `tty_fd`
/// waits on the pipe alone, as while another job owns the terminal.
fn waitReady(io: Io, tty_fd: posix.fd_t, wake_fd: posix.fd_t, timeout_ms: i32) !Ready {
    if (!builtin.os.tag.isDarwin()) {
        var fds = [_]posix.pollfd{ .{ .fd = tty_fd, .events = posix.POLL.IN }, .{ .fd = wake_fd, .events = posix.POLL.IN } };
        const n = try posix.poll(&fds, timeout_ms);
        return .{ .count = n, .tty = fds[0].revents != 0, .wake_events = fds[1].revents };
    }
    // On macOS/XNU, poll(2) on /dev/tty always returns POLLNVAL; select(2) supports /dev/tty.
    const DarwinSelect = struct {
        const FdSet = extern struct { bits: [32]u32 = @splat(0) };

        extern "c" fn select(nfds: c_int, readfds: ?*FdSet, writefds: ?*FdSet, errorfds: ?*FdSet, timeout: ?*std.c.timeval) c_int;

        fn set(s: *FdSet, fd: posix.fd_t) !void {
            if (fd < 0 or fd >= 1024) return error.SystemResources;
            const u: usize = @intCast(fd);
            s.bits[u >> 5] |= @as(u32, 1) << @as(u5, @intCast(u & 31));
        }

        fn isSet(s: *const FdSet, fd: posix.fd_t) bool {
            if (fd < 0 or fd >= 1024) return false;
            const u: usize = @intCast(fd);
            return (s.bits[u >> 5] & (@as(u32, 1) << @as(u5, @intCast(u & 31)))) != 0;
        }
    };
    const deadline: ?i64 = if (timeout_ms > 0) Io.Clock.awake.now(io).toMilliseconds() + timeout_ms else null;
    const nfds: c_int = @max(tty_fd, wake_fd) + 1;
    while (true) {
        var rfds: DarwinSelect.FdSet = .{};
        if (tty_fd >= 0) try DarwinSelect.set(&rfds, tty_fd);
        try DarwinSelect.set(&rfds, wake_fd);
        var tv: std.c.timeval = undefined;
        const tv_ptr: ?*std.c.timeval = if (timeout_ms < 0) null else blk: {
            const rem: i64 = if (deadline) |dl| @max(@as(i64, 0), dl - Io.Clock.awake.now(io).toMilliseconds()) else 0;
            tv = .{ .sec = @intCast(@divTrunc(rem, 1000)), .usec = @intCast(@rem(rem, 1000) * 1000) };
            break :blk &tv;
        };
        const rc = DarwinSelect.select(nfds, &rfds, null, null, tv_ptr);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{
                .count = @intCast(rc),
                .tty = DarwinSelect.isSet(&rfds, tty_fd),
                .wake_events = if (DarwinSelect.isSet(&rfds, wake_fd)) posix.POLL.IN else 0,
            },
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// Read and decode the keys waiting on the terminal, and restart the wait
/// for the rest of an escape sequence. False at end of input: raw mode
/// reads none until the terminal hangs up, so exit as SIGHUP does, from a
/// caret wait too.
fn readInput(s: *App) !bool {
    var buf: [8192]u8 = undefined;
    const got = s.tty.read(&buf) catch |err| switch (@as(anyerror, err)) {
        error.EndOfStream, error.InputOutput => 0,
        else => return err,
    };
    if (got == 0) {
        s.hung_up = true;
        s.quitting = true;
        return false;
    }
    try s.decoder.feed(s, buf[0..got]);
    s.esc_at = Io.Clock.awake.now(s.io).toMilliseconds() + @as(i64, if (s.decoder.len == 1 and s.decoder.buf[0] == 27) 25 else 500);
    return true;
}

/// The terminal to wait on, or none while another job owns it.
fn ttyFd(s: *App) posix.fd_t {
    if (comptime !@hasField(v.Tty, "fd")) return -1;
    if (!s.held) return -1;
    return if (@TypeOf(s.tty.fd) == posix.fd_t) s.tty.fd else s.tty.fd.handle; // vaxis tests use a bare fd
}

fn loop(s: *App, initial: ?[]const u8) !void {
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    var first = initial;
    var interval: i32 = -1;
    while (!s.quitting) {
        // A signal that arrived while the job was stopped, or between waits.
        if (s.signaled()) break;
        try s.endTurn();
        // After Ctrl+Z nothing touches the terminal until this job owns it.
        if (!s.held) try s.reacquire();
        if (s.quitting) break;
        if (s.repaint and s.held) {
            interval = try s.draw(&frame);
            s.drawn = true;
        }
        try s.refreshPreview();
        // Keys read while the frame waited for the caret may have quit.
        if (s.quitting) break;
        var timeout = s.pollWait(interval);
        if (first) |msg| {
            first = null;
            // The first submitted line uses exactly the editor grammar, after
            // the initial idle frame. Local controls may not wake a worker.
            try s.submit(msg);
            if (s.worker == null) {
                s.repaint = true;
                continue;
            }
        }
        if (s.decoder.len != 0 and !s.decoder.pasting) {
            const left: i32 = @intCast(std.math.clamp(s.esc_at - Io.Clock.awake.now(s.io).toMilliseconds(), 0, 1000));
            timeout = if (timeout < 0) left else @min(left, timeout);
        }
        // In the background, check for `fg` on each wake and every second.
        if (!s.held) timeout = 1000;
        var ready = try waitReady(s.io, s.ttyFd(), s.wake_fds[0], timeout);
        if (ready.count == 0) s.repaint = true;
        if (ready.count == 0 and s.decoder.len != 0 and !s.decoder.pasting and Io.Clock.awake.now(s.io).toMilliseconds() >= s.esc_at) try s.decoder.expire(s);
        while (ready.count > 0 and !s.quitting) {
            if (ready.wake_events != 0) {
                try s.drainWake(ready.wake_events);
                if (s.signaled()) break;
                _ = try s.joinFinished();
                s.repaint = true;
            }
            if (ready.tty and !try s.readInput()) return;
            ready = try waitReady(s.io, s.ttyFd(), s.wake_fds[0], 0);
        }
    }
}

pub const Preferences = struct {
    started: ?*bool = null,
    theme: []const u8,
    language: m.Language,
    config_dir: ?[]const u8,
    /// Borrowed until run returns; null without a private cache.
    cache_dir: ?Io.Dir = null,
    home: []const u8,
    /// `hanu --resume` without an id: open /resume under the header.
    pick: bool = false,
    /// The log lines held so far, which leave the store; holding goes on.
    take_log: *const fn (A) error{OutOfMemory}![]const Notice = nothing,
    /// Writes log lines held during the run to stderr before a /resume relaunch replaces this process.
    flush_log: *const fn () void = noop,
};

fn nothing(_: A) error{OutOfMemory}![]const Notice {
    return &.{};
}

fn noop() void {}

/// What /resume continues with once this session has ended.
const Next = struct {
    id: ?[]u8 = null,
    dir: ?[]u8 = null,
    project: ?[]u8 = null,

    fn free(n: Next, gpa: A) void {
        for ([_]?[]u8{ n.id, n.dir, n.project }) |b| if (b) |bytes| gpa.free(bytes);
    }
};

/// The exit status: 1 when a /resume relaunch failed, which stderr has said.
pub fn run(gpa: A, io: Io, dir: Io.Dir, base: *std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, initial: ?[]const u8, prefs: Preferences, out: *Io.Writer, carry: relaunch.Carry) !u8 {
    var next: Next = .{};
    defer next.free(gpa);
    try serve(gpa, io, dir, base, cwd, opts, resuming, initial, prefs, out, &next);
    if (next.id == null) return 0;
    prefs.flush_log();
    var buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    return relaunchOrSay(gpa, io, cwd, carry, next, &stderr.interface);
}

/// Replace this process with the session /resume picked. Every failure is
/// reported here, once, with the command that resumes that session by hand.
fn relaunchOrSay(gpa: A, io: Io, cwd: []const u8, carry: relaunch.Carry, next: Next, stderr: *Io.Writer) u8 {
    const id = next.id.?;
    relaunch.exec(gpa, io, cwd, carry, id, next.dir, next.project) catch |err| {
        stderr.print("could not relaunch: {t} · hanu --resume {s}\n", .{ err, id }) catch {};
        stderr.flush() catch {};
    };
    return 1;
}

fn serve(gpa: A, io: Io, dir: Io.Dir, base: *std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, initial: ?[]const u8, prefs: Preferences, out: *Io.Writer, next: *Next) !void {
    var started = false;
    // Log lines taken for the screen that no frame showed still reach stderr.
    var logs = std.heap.ArenaAllocator.init(gpa);
    defer logs.deinit();
    var taken: std.ArrayList(Notice) = .empty;
    var shown = false;
    defer if (!shown) {
        var buffer: [64]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        for (taken.items) |n| stderr.file_writer.interface.print("{s}\n", .{n.text}) catch {};
    };
    const active = try theme.load(gpa, io, prefs.config_dir, prefs.theme);
    const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch return error.NoWakeDescriptor;
    defer for (fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(fds[1]);
    defer signals.disarm();
    const uts = posix.uname();
    const host = proto.host(std.mem.sliceTo(&uts.nodename, 0));
    const launch_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer launch_dir.close(io);
    defer std.process.setCurrentDir(io, launch_dir) catch {};
    var ttybuf: [16384]u8 = undefined;
    // Not PosixTty.init: its SIGWINCH thread stops only in deinit, which sets
    // the line discipline again after `release`, from the background too.
    // Signals carries SIGWINCH to the wake pipe instead.
    var tty: v.tty.PosixTty = tty: {
        const f = try Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write });
        errdefer f.close(io);
        break :tty .{ .io = io, .fd = f, .termios = try v.tty.PosixTty.makeRaw(f.handle), .tty_writer = f.writerStreaming(io, &ttybuf) };
    };
    v.tty.global_tty = tty;
    // Whether Hanu still owned the terminal once shutdown had joined everything.
    var owned = false;
    defer {
        // Still raw only when the start failed before `release` could run.
        if (v.tty.global_tty != null) posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {};
        v.tty.global_tty = null; // a later panic has no terminal to recover
        if (builtin.os.tag != .macos) tty.fd.close(io); // closing /dev/tty may block on macOS
        if (started and owned) {
            out.print("Hanu session {s} · hanu --resume {s} · hanu session log {s}\n", .{ opts.session_id, opts.session_id, opts.session_id }) catch {};
            out.flush() catch {};
        }
    }
    var vx = try v.init(io, gpa, base, .{ .kitty_keyboard_flags = .{ .report_all_as_ctl_seqs = false, .report_text = false } });
    vx.sgr = .legacy; // Semicolon truecolor works on terminals that ignore vaxis's colon form.
    defer {
        // `release` already reset the terminal; this only frees the grids.
        var gone = Io.Writer.Discarding.init(&.{});
        vx.deinit(gpa, &gone.writer);
    }
    var app: App = .{
        .a = gpa,
        .io = io,
        .engine = undefined,
        .view = .{
            .a = gpa,
            .io = io,
            .host = host,
            .active = active,
            .lang = prefs.language,
            .home_dir = prefs.home,
            .role = opts.identity.role,
            .version = @import("features").version,
            .model = opts.model,
            .effort = opts.reasoning_effort,
        },
        .config_dir = prefs.config_dir,
        .cache_dir = prefs.cache_dir,
        .skills = opts.skills,
        .wake_fds = fds,
        .terminal = &vx,
        .tty = &tty,
        .held = true, // raw since PosixTty.init
        .region = .{ .a = gpa },
    };
    defer app.view.deinit();
    defer shown = app.drawn;
    defer app.region.deinit();
    // Every way out, an early error included; shutdown has usually done it.
    defer app.release();
    var engine = rt.init(gpa, io, dir, base, cwd, opts, resuming, app.observer()) catch |err| {
        // Another Hanu took the session, as after a /resume that raced it.
        if (resuming and (rt.inventory.running(io, dir) catch false)) return error.SessionRunning;
        return err;
    };
    defer {
        owned = app.stopEngine(&engine, owned);
        // No /resume relaunch starts a TUI without the terminal.
        if (!owned) {
            disown(io);
            next.free(gpa);
            next.* = .{};
        }
    }
    app.engine = &engine;
    app.launch_dir = cwd;
    defer {
        app.shutdown();
        engine.shutdownBackground() catch |err| std.log.err("background shutdown: {t}", .{err});
        // The receipts of stopped background slots too, unless the terminal
        // is not Hanu's any more: then nothing is written.
        owned = app.owns();
        if (owned) app.printLate() else disown(io);
    }
    // Startup lines sit under the header.
    app.view.notices = try prefs.take_log(logs.allocator());
    try taken.appendSlice(logs.allocator(), app.view.notices);
    try app.view.restore(&engine);
    app.view.session_dir = dir;
    try app.readTodo();
    // Seed once from the selected lineage, never on a later branch switch or rewind.
    for (app.view.blocks.items) |*b| if (b.kind == .user) try app.editor.remember(gpa, b.original_user orelse b.doc.text.items);
    try app.view.update(.{ .cwd = engine.position().cwd });
    try app.view.update(.{ .status = .idle });
    // Layout supplies measured grapheme widths. Do not force an unqueried global terminal mode.
    try vx.enableDetectedFeatures(tty.writer());
    try vx.setBracketedPaste(tty.writer(), true);
    try tty.writer().writeAll("\x1b[?u\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\");
    try tty.writer().flush();
    // Start the region at the shell's cursor, bottom-anchored.
    const caret = try app.awaitCaret(500);
    // SIGTERM or SIGHUP while waiting: nothing was drawn, nothing to resume.
    if (app.quitting) return;
    // After a Ctrl+Z read while waiting, the loop starts the region on `fg`.
    if (app.held) {
        var size = try tty.getWinsize();
        if (size.cols == 0) size.cols = 80;
        if (size.rows == 0) size.rows = 24;
        try app.region.start(&vx, tty.writer(), size.rows, size.cols, if (caret) |c| c[0] else null);
    }
    started = true;
    if (prefs.started) |ready| ready.* = true;
    // Lines logged since, as during the caret wait, follow the restored history.
    const late = try prefs.take_log(logs.allocator());
    try taken.appendSlice(logs.allocator(), late);
    for (late) |n| try app.view.logLine(n);
    defer next.* = .{ .id = app.next, .dir = app.next_dir, .project = app.next_project };
    if (prefs.pick) try app.openSessions();
    try app.loop(initial);
}

test {
    _ = @import("overlays_test.zig");
    _ = @import("cells_test.zig");
    _ = @import("region.zig");
    _ = @import("slash.zig");
    _ = @import("ui.zig");
    _ = @import("render_text.zig");
    _ = @import("todo.zig");
    _ = @import("progress_test.zig");
    _ = @import("context.zig");
    _ = @import("sessions_test.zig");
    _ = Usage;
    _ = relaunch;
    _ = media;
    _ = @import("input_test.zig");
    _ = i18n;
}

test "a completed /skill command resolves to its advertised absolute path" {
    const t = std.testing;
    const skills = [_][]const u8{"sample (/mnt/project/sample/SKILL.md): verify"};
    const selected = (try skillPrompt(t.allocator, &skills, "/skill sample")).?;
    defer t.allocator.free(selected);
    try t.expectEqualStrings("Use skill sample (/mnt/project/sample/SKILL.md): verify", selected);
    try t.expect(try skillPrompt(t.allocator, &skills, "/skill missing") == null);
}

fn testApp(engine: *rt) App {
    const t = std.testing;
    return .{
        .a = t.allocator,
        .io = t.io,
        .engine = engine,
        .view = .{
            .a = t.allocator,
            .io = t.io,
            .host = "local",
            .model = "m",
            .effort = "low",
        },
        .skills = &.{"sample (/tmp/SKILL.md): test"},
        .wake_fds = .{ -1, -1 },
        .terminal = undefined,
        .tty = undefined,
        .region = .{ .a = t.allocator },
    };
}

test "wake hints coalesce on a full pipe, drain to WouldBlock, and distinguish closure" {
    const t = std.testing;
    var s = testApp(undefined);
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    const rd = s.wake_fds[0];
    defer Io.Threaded.closeFd(rd);
    var poll = [_]posix.pollfd{.{ .fd = rd, .events = posix.POLL.IN }};
    {
        defer Io.Threaded.closeFd(s.wake_fds[1]);
        s.wake();
        try t.expectEqual(1, try posix.poll(&poll, 0));
        while (true) switch (posix.errno(posix.system.write(s.wake_fds[1], "x", 1))) {
            .SUCCESS, .INTR => continue,
            .AGAIN => break,
            else => return error.WriteFailed,
        };
        s.wake();
        try s.drainWake(poll[0].revents);
        try t.expectEqual(0, try posix.poll(&poll, 0));
        s.wake();
        try t.expectEqual(1, try posix.poll(&poll, 0));
        try s.drainWake(poll[0].revents);
    }
    try t.expectEqual(1, try posix.poll(&poll, 0));
    try t.expectError(error.WakeClosed, s.drainWake(poll[0].revents));
    try t.expectError(error.WakeClosed, s.drainWake(posix.POLL.IN)); // read EOF
}

test "/compact [focus] sends one user turn asking for a context edit, or queues it like a typed message while busy" {
    const t = std.testing;
    const ask = "Compact your context now: rewrite $HANU_CONTEXT_FILE as a shorter history that keeps what you still need.";
    const Trace = struct {
        users: usize = 0,
        text: std.ArrayList(u8) = .empty,

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                self.users += 1;
                self.text.clearRetainingCapacity();
                try self.text.appendSlice(t.allocator, e.user);
            }
            if (e == .connecting) return error.StopBeforeTransport;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var trace: Trace = .{};
    defer trace.text.deinit(t.allocator);
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &trace, .receive = Trace.receive });
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    const cases = [_][2][]const u8{
        .{ "/compact", ask },
        .{ "  /compact keep the test plan \n", ask ++ " Keep what matters for: keep the test plan" },
        .{ "/compacted", "/compacted" }, // not the command
    };
    for (cases, 1..) |c, n| {
        try s.submit(c[0]);
        s.worker.?.await(t.io);
        try t.expect(try s.joinFinished());
        try t.expectEqual(n, trace.users);
        try t.expectEqualStrings(c[1], trace.text.items);
    }
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    try s.submit("/compact keep the test plan");
    try t.expectEqual(3, trace.users);
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings(ask ++ " Keep what matters for: keep the test plan", queued.data.command.enqueue.text);
    try t.expectEqualStrings("/compact keep the test plan", queued.data.command.enqueue.raw.?);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
}

test "submit keeps draft bytes and cursor on rejection, clears only after acceptance" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    for ([_][]const u8{ "/retry 界\n未完", "/skill 界\n未完" }) |draft| {
        try s.editor.set(s.a, draft);
        const pos = draft.len - "未完".len;
        s.editor.cursor = pos;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(pos, s.editor.cursor);
    }
    try s.decoder.feed(&s, "\x03/rewind 999\r");
    try t.expectEqualStrings("NotCommittedBoundary", s.view.hint.items);
    try t.expectEqual(0, s.editor.history.items.len);
    try s.editor.set(s.a, "/skill sam");
    s.editor.cursor = 8;
    try s.decoder.feed(&s, "\r\t");
    try t.expectEqualStrings("/skill sample", s.editor.bytes.items);
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(@as(usize, 0), s.editor.bytes.items.len);
    try t.expectEqual(@as(usize, 0), s.editor.cursor);
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings("Use skill sample (/tmp/SKILL.md): test", queued.data.command.enqueue.text);
    try t.expectEqualStrings("/skill sample", queued.data.command.enqueue.raw.?);
    while (true) engine.post(.{ .retry = null }) catch |err| switch (err) {
        error.QueueFull => break,
        else => return err,
    };
    const draft = "排队\n👩‍🚀!";
    try s.editor.set(s.a, draft);
    s.editor.cursor = "排队".len;
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings(draft, s.editor.bytes.items);
    try t.expectEqual(@as(usize, "排队".len), s.editor.cursor);
    try t.expectEqualStrings("input queue full; not sent", s.view.hint.items);
    try t.expectEqual(1, s.editor.history.items.len);
    try t.expectEqualStrings("/skill sample", s.editor.history.items[0]);
    try s.editor.set(s.a, "/help");
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(@as(usize, 0), s.editor.bytes.items.len);
    try t.expectEqual(@as(usize, 0), s.editor.cursor);
    try t.expectEqual(.help, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "q\x1b[A");
    try t.expectEqualStrings("/help", s.editor.bytes.items);
}

fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        @setEvalBranchQuota(100_000);
        var buf: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &out;
}

test "pasted placeholders are sent, queued and remembered as the full text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const log = comptime rep("日志 line\n", 20);
    const wide = @as([2048]u8, @splat('x'));
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "see \x1b[200~" ++ log ++ "\x1b[201~ and \x1b[200~" ++ wide ++ "\x1b[201~");
    try t.expectEqualStrings("see \u{100000} and \u{100001}", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqual(0, s.editor.bytes.items.len);
    const full = "see " ++ log ++ " and " ++ wide;
    const queued = engine.queue.popCommandMatching(s.io, .all).?;
    defer queued.release(s.a);
    try t.expectEqualStrings(full, queued.data.command.enqueue.text);
    try t.expect(queued.data.command.enqueue.raw == null);
    try t.expectEqualStrings(full, s.editor.history.items[0]);
}

test "keys the editor never sees end a yank chain; each paste is its own undo step" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.decoder.feed(&s, "one two\x17\x17\x19\x10\x1by");
    try t.expectEqualStrings("one ", s.editor.bytes.items);
    try s.decoder.feed(&s, "\x19\x1by");
    try t.expectEqualStrings("one two", s.editor.bytes.items);
    try s.editor.set(s.a, "");
    try s.decoder.feed(&s, "\x1b[200~a\x1b[201~\x1b[200~b\x1b[201~\x1f");
    try t.expectEqualStrings("a", s.editor.bytes.items);
}

test "Tab completion of recalled input discards the stashed draft" {
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    try s.editor.remember(s.a, "/the");
    try s.decoder.feed(&s, "draft\x1b[A\t\x1b[B");
    try std.testing.expectEqualStrings("/theme", s.editor.bytes.items);
    try std.testing.expect(s.editor.draft == null);
}

test "Home and PgUp with an empty draft open the viewer; with a draft Home and End move in the line" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    defer s.closeOverlay();
    try s.decoder.feed(&s, "\x01\x1b[F\x1b[6~");
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "\x1b[H");
    try t.expect(s.overlay.? == .transcript and s.view.viewer_from == .home);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "\x1b[5~");
    try t.expect(s.overlay.? == .transcript and s.view.viewer_from == .page_up);
    s.closeOverlay();
    try s.editor.set(s.a, "one\n界abc\nthree");
    s.editor.cursor = "one\n界".len;
    try s.decoder.feed(&s, "\x1b[F");
    try t.expect(s.overlay == null and s.editor.cursor == "one\n界abc".len);
    try s.decoder.feed(&s, "\x1b[H");
    try t.expectEqual(@as(usize, "one\n".len), s.editor.cursor);
}

test "theme completion, selection and cycling stay local even with a busy worker" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const head = engine.session.meta.head;
    try t.expectEqualStrings("main", s.view.active.name.text());
    const prefixes = [_][]const u8{ "/th", "/theme ma", "/theme mo", "/theme da", "/theme mi" };
    const completions = [_][]const u8{ "/theme", "/theme main", "/theme moon", "/theme dawn", "/theme mist" };
    for (prefixes, completions) |prefix, completed| {
        try s.editor.set(s.a, prefix);
        try s.decoder.feed(&s, "\t");
        try t.expectEqualStrings(completed, s.editor.bytes.items);
        try t.expectEqual(completed.len, s.editor.cursor);
    }
    s.repaint = false;
    try s.decoder.feed(&s, "\r");
    try t.expect(s.repaint and s.worker == null);
    try t.expectEqualStrings("mist", s.view.active.name.text());
    try t.expectEqualStrings("theme: mist", s.view.hint.items);
    s.view.status = .done;
    try s.decoder.feed(&s, "/theme moon\r");
    try t.expectEqualStrings("moon", s.view.active.name.text());
    try t.expectEqualStrings("theme: moon", s.view.hint.items);
    s.worker = .{ .any_future = null, .result = {} };
    s.view.status = .working;
    for ([_]theme.Builtin{ .dawn, .mist, .main, .moon }) |name| {
        try s.decoder.feed(&s, "/theme\r");
        try t.expectEqualStrings(@tagName(name), s.view.active.name.text());
        try t.expectEqual(0, s.editor.bytes.items.len);
        try t.expectEqual(0, s.editor.cursor);
    }
    for ([_][]const u8{ "/theme bad", "/theme Mist", "/theme 3", "/theme main dawn", "/theme dawn\nmore" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 8;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("moon", s.view.active.name.text());
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(8, s.editor.cursor);
        try t.expectEqualStrings("Invalid theme; check name or JSON", s.view.hint.items);
    }
    try s.editor.set(s.a, "/theme main");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("main", s.view.active.name.text());
    try t.expectEqual(.working, s.view.status);
    try t.expectEqual(head, engine.session.meta.head);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
    try t.expectEqual(0, s.view.blocks.items.len);
}

test "user themes are discovered on demand, same-name reload is atomic and failed drafts survive" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", s.a);
    defer s.a.free(dir);
    s.config_dir = dir;
    try s.decoder.feed(&s, "/theme mist\r");
    const path = "themes/local-blue.json";
    try tmp.dir.createDir(t.io, "themes", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"base":"dawn","colors":{}}
    });
    try s.decoder.feed(&s, "/theme\r");
    try t.expectEqualStrings("local-blue", s.view.active.name.text());
    try t.expectEqualDeep(theme.palette(.dawn).*, s.view.active.colors);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"base":"moon","colors":{"user_bg":""}}
    });
    try s.decoder.feed(&s, "/theme lo\t");
    try t.expectEqualStrings("/theme local-blue", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("theme: local-blue", s.view.hint.items);
    try t.expectEqual(v.Color.default, s.view.active.colors.user_bg);
    try t.expectEqual(theme.palette(.moon).tool_bg, s.view.active.colors.tool_bg);
    const before = s.view.active.colors;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{" });
    try s.editor.set(s.a, "/theme local-blue");
    s.editor.cursor = 9;
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("Invalid theme; check name or JSON", s.view.hint.items);
    try t.expectEqualStrings("/theme local-blue", s.editor.bytes.items);
    try t.expectEqual(9, s.editor.cursor);
    try t.expectEqualStrings("local-blue", s.view.active.name.text());
    try t.expectEqualDeep(before, s.view.active.colors);
    try tmp.dir.deleteFile(t.io, path);
    try s.editor.set(s.a, "/theme");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("main", s.view.active.name.text());
}

test "Ctrl+P in the Ctrl+O viewer opens the logs on the last call it shows" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    for ([_][]const u8{ "first", "last" }) |id| {
        try s.view.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "echo" } } });
        try s.view.update(.{ .tool_summary = .{ .id = id, .output = "out\n", .code = 0, .failed = false, .bytes = 4, .ms = 1 } });
    }
    s.overlay = overlays.transcript(&s.view);
    try s.decoder.feed(&s, "\x10");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try t.expectEqual(1, s.overlay.?.logs.picker.selected);
}

test "smart Ctrl+P, /logs and /pager open the selected archive or inline output without editing" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    try s.decoder.feed(&s, "/lo\t");
    try t.expectEqualStrings("/logs", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("No Bash card in this history", s.view.hint.items);
    s.editor.clear(s.a);

    try tmp.dir.createDirPath(t.io, "artifacts");
    const path = "artifacts/1-" ++ @as([64]u8, @splat('b')) ++ ".log";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "first full output\n" });
    try s.view.update(.{ .tool_call = .{ .call_id = "first", .args = .{ .command = "echo first" } } });
    try s.view.update(.{ .tool_summary = .{
        .id = "first",
        .output = "preview",
        .archive = path,
        .code = 0,
        .failed = false,
        .bytes = 18,
        .ms = 7,
    } });
    try s.decoder.feed(&s, "\x10b");
    try t.expectEqual(.pager, std.meta.activeTag(s.overlay.?));
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "q/logs\r");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "\rb");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);

    try s.view.update(.{ .answer = "between calls" });
    try s.view.update(.{ .tool_call = .{ .call_id = "last", .args = .{ .command = "echo last" } } });
    try s.view.update(.{ .tool_summary = .{
        .id = "last",
        .output = "last inline\n",
        .code = 0,
        .failed = false,
        .bytes = 12,
        .ms = 5,
    } });
    try s.decoder.feed(&s, "draft\x10");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try t.expectEqual(1, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("last inline\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "\x1bb\x1b\x7f");
    try t.expectEqual(.pager, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "\x7f\x1b[A\r");
    try t.expectEqual(.pager, std.meta.activeTag(s.overlay.?));
    try t.expect(s.overlay.?.pager.archive != null);
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "\r\x1b");
    try s.decoder.expire(&s);
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/pager\r");
    try t.expectEqual(.pager, std.meta.activeTag(s.overlay.?));
    try t.expectEqualStrings("last inline\n", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "\rq");
    try t.expect(s.overlay == null and s.editor.bytes.items.len == 0);
    s.view.home();
    try s.decoder.feed(&s, "\x10");
    try t.expectEqual(0, s.overlay.?.logs.picker.selected);
    try s.decoder.feed(&s, "q/pager\r");
    try t.expectEqualStrings("first full output\n", s.overlay.?.pager.text.body.text.items);
    try t.expect(engine.queue.popCommandMatching(s.io, .all) == null);
}

test "search owns q b Esc and bounded single-line pasted text without touching the draft" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    try s.editor.set(s.a, "keep");
    s.overlay = .{ .pager = .{ .source = .{ .call = .{ .back = .{} } } } };
    try s.overlay.?.pager.text.body.replace(s.a, "a match: 问题");
    try s.decoder.feed(&s, "\x1b[200~/qb\r\x1b[201~");
    try t.expect(s.overlay != null and s.overlay.?.pager.text.find.prompt.input == null);
    try s.decoder.feed(&s, "/qb");
    try t.expect(s.overlay != null and s.overlay.? == .pager);
    try t.expectEqual(2, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try s.decoder.feed(&s, "\x7f\x1b");
    try t.expectEqual(1, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try s.decoder.expire(&s);
    try t.expect(s.overlay != null and s.overlay.?.pager.text.find.prompt.input == null);
    try s.decoder.feed(&s, "/\x1b[200~问\n\x07题\r\x1b[201~");
    try t.expectEqual("问题".len, s.overlay.?.pager.text.find.prompt.input.?.line.len);
    try t.expect(s.overlay.?.pager.text.find.hit == null);
    try s.decoder.feed(&s, "\r");
    try t.expectEqual("a match: ".len, s.overlay.?.pager.text.find.hit.?);
    const long: [256]u8 = @splat('a');
    try s.decoder.feed(&s, "/\x1b[200~" ++ long[0..255] ++ "界aa\x1b[201~");
    const q = &s.overlay.?.pager.text.find.prompt.input.?.line;
    try t.expectEqualStrings(&long, q.buf[0..q.len]);
    try t.expectEqualStrings("keep", s.editor.bytes.items);
}

test "wheel and keyboard close the pager on a short archive read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    for ([_][]const u8{ "\x1b[<65;3;4M", "\x1b[B" }) |keys| {
        const file = try tmp.dir.createFile(t.io, "log", .{ .read = true });
        try file.setLength(t.io, 1024 * 1024);
        s.overlay = .{ .pager = .{
            .archive = .{
                .io = t.io,
                .file = file,
                .name = try s.a.dupe(u8, "log"),
                .size = try file.length(t.io),
            },
        } };
        const o = &s.overlay.?.pager;
        _ = try o.archive.?.window(s.a, &o.text.body, &o.text.info, .{ .raw = 0 });
        try file.setLength(t.io, 0);
        try s.decoder.feed(&s, keys);
        try t.expect(s.overlay == null);
        try t.expectEqualStrings("EndOfStream", s.view.hint.items);
    }
}

test "draw schedules a poll timeout only while working" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    // TestTty normally discards bytes on Darwin. Capture the actual writer
    // across flushes and put it back before the platform-specific deinit.
    const output = try t.allocator.alloc(u8, 128 * 1024);
    defer t.allocator.free(output);
    const saved = tty.writer().*;
    tty.writer().* = .fixed(output);
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.tty = &tty;
    app.terminal = &vx;
    app.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (app.wake_fds) |fd| Io.Threaded.closeFd(fd);
    var poll = [_]posix.pollfd{.{ .fd = app.wake_fds[0], .events = posix.POLL.IN }};
    try t.expect(View.frame_ms >= 200 and View.frame_ms <= 250);
    for (0..2) |pass| {
        if (pass != 0) {
            const row: rt.TaskView = .{ .id = .{ .epoch = 1, .call = 1, .op = 1 }, .state = .running, .start_ms = 1, .timeout_s = 42 };
            const tasks: rt.TaskViews = .{ .version = 1, .rows = &.{row}, .total = 1 };
            observeTasks(&app, tasks);
            try t.expect(app.view.tasks[0].?.state == .running);
            try t.expectEqual(1, try posix.poll(&poll, 0));
            try app.drainWake(poll[0].revents);
            observeTasks(&app, tasks); // unchanged projection must not schedule another frame
        }
        for ([_]m.ProgramStatus{ .idle, .{ .working = .{} }, .{ .done = .{} }, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} }, .idle }) |state| {
            const before = tty.writer().end;
            try app.view.update(.{ .status = state });
            try t.expectEqual(@as(i32, if (state == .working) View.frame_ms else -1), try app.draw(&frame));
            const osc = "\x1b]7501;";
            try t.expectEqual(1, std.mem.count(u8, tty.writer().buffered()[before..], osc));
            if (pass != 0 and state != .working) {
                const flushed = tty.writer().end;
                for (0..3) |_| try t.expectEqual(@as(i32, -1), try app.draw(&frame));
                var changed = app.view.tasks[0].?;
                changed.timeout_s += 1;
                observeTasks(&app, .{ .rows = &.{changed}, .total = 1, .version = app.view.task_version + 1 });
                try t.expectEqual(1, try posix.poll(&poll, 0));
                try app.drainWake(poll[0].revents);
                try t.expectEqual(@as(i32, -1), try app.draw(&frame));
                const delta = tty.writer().buffered()[flushed..];
                try t.expect(delta.len != 0 and std.mem.find(u8, delta, osc) == null);
            }
        }
        try t.expect(app.view.pending.items.len == 0);
        try t.expectEqual(0, try posix.poll(&poll, 0));
    }
    // Ctrl+T Progress keeps a slow clock while idle, for its elapsed times and follow view.
    app.overlay = overlays.progressView(&app.view);
    const slow = try app.draw(&frame);
    try t.expect(slow > 0 and slow <= 1000);
    app.closeOverlay();
    try t.expectEqual(@as(i32, -1), try app.draw(&frame));
}

test "while idle, Progress reads the task window once a second, at once on a page change, and not on every redraw" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const output = try t.allocator.alloc(u8, 128 * 1024);
    defer t.allocator.free(output);
    const saved = tty.writer().*;
    tty.writer().* = .fixed(output);
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.tty = &tty;
    app.terminal = &vx;
    app.view.owner = &engine;
    app.overlay = overlays.progressView(&app.view);
    // Archive activity without new file bytes still reaches Progress.
    _ = engine.archive_version.fetchAdd(1, .release);
    const wait = try app.draw(&frame);
    try t.expect(wait > 0 and wait <= 1000);
    const first = engine.taskWindow(0).version;
    try t.expectEqual(first, app.view.task_version);
    // A key's redraw before the deadline reads nothing and keeps the deadline.
    _ = engine.archive_version.fetchAdd(1, .release);
    const left = try app.draw(&frame);
    try t.expect(left > 0 and left <= 1000);
    try t.expectEqual(first, app.view.task_version);
    // At the deadline the next redraw reads again.
    app.poll_at = 0;
    _ = try app.draw(&frame);
    try t.expectEqual(first + 1, app.view.task_version);
    // A page change loads at once, through the runtime, not the redraw.
    engine.observer = app.observer();
    defer engine.observer = .{};
    app.view.task_cursor = 100;
    try app.askWindow(.ask);
    try t.expectEqual(100, app.view.window_cursor);
    // The wait runs to the deadline: time spent painting and after it counts.
    app.poll_at = 0;
    const interval = try app.draw(&frame);
    try app.io.sleep(.fromMilliseconds(50), .awake);
    try t.expect(app.pollWait(interval) <= 950);
}

test "during a turn the owner delivers the window Progress asked for, and a live pager follows the copied rows at the deadline" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    s.view.owner = &engine;
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    // Progress asked for the window at slot 100; the owner's refresh of the
    // first window reads that one too, on the owner's thread.
    s.view.task_cursor = 100;
    observeTasks(&s, .{ .version = 1 });
    try t.expectEqual(100, s.view.window_cursor);
    // During a silent Bash call the version stays put: a page asked for
    // with PgUp or PgDn still lands, and a stale one does not.
    s.view.task_cursor = 0;
    observeTasks(&s, .{ .version = 1 });
    try t.expectEqual(0, s.view.window_cursor);
    observeTasks(&s, .{ .version = 1, .cursor = 100 });
    try t.expectEqual(0, s.view.window_cursor);
    s.view.task_cursor = 100;
    observeTasks(&s, .{ .version = 1, .cursor = 100 });
    try t.expectEqual(100, s.view.window_cursor);
    // A pager on a running task takes its facts from the rows the owner delivered.
    s.view.task_cursor = 0;
    const id: m.task.Id = .{ .epoch = 2, .call = 1, .op = 1 };
    var row: rt.TaskView = .{ .id = id, .state = .running, .start_ms = 1, .timeout_s = 60, .progress = .{ .observed_bytes = 4, .saved_bytes = 4 } };
    s.overlay = try overlays.backgroundPager(t.allocator, &engine, null, row.progress.?, id);
    row.progress.?.observed_bytes = 40;
    observeTasks(&s, .{ .version = 2, .rows = &.{row}, .total = 1 });
    const now = s.view.now();
    try s.pollTasks(now);
    try t.expectEqual(40, s.overlay.?.pager.source.background.facts.observed_bytes);
    // A key's redraw before the deadline leaves the pager and its file alone;
    // the deadline brings the newer rows.
    row.progress.?.observed_bytes = 80;
    observeTasks(&s, .{ .version = 3, .rows = &.{row}, .total = 1 });
    try s.pollTasks(now + 10);
    try t.expectEqual(40, s.overlay.?.pager.source.background.facts.observed_bytes);
    try s.pollTasks(now + 1000);
    try t.expectEqual(80, s.overlay.?.pager.source.background.facts.observed_bytes);
}

test "during a turn Progress posts a page once, and retries a post the full queue refused at the deadline" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    s.view.owner = &engine;
    s.worker = .{ .any_future = null, .result = {} };
    defer s.worker = null;
    s.overlay = overlays.progressView(&s.view);
    // PgDn asked for slot 100 and the owner took the request.
    s.overlay.?.progress.cursor = 100;
    s.view.task_cursor = 100;
    try s.askWindow(.ask);
    (engine.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult).release(engine.gpa);
    // While that delivery is pending an arrow key posts nothing.
    try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.down }, .pasted = false } });
    try t.expectEqual(0, engine.queue.len);
    observeTasks(&s, engine.taskWindow(100));
    try t.expectEqual(100, s.view.window_cursor);
    // A full queue refuses the next page. Keys before the deadline post
    // nothing even once there is room; the deadline posts it again.
    while (true) engine.post(.ack_effects) catch |err| switch (err) {
        error.QueueFull => break,
        else => return err,
    };
    s.overlay.?.progress.cursor = 200;
    s.view.task_cursor = 200;
    try s.askWindow(.ask);
    engine.queue.clear(t.io, engine.gpa);
    for (0..3) |_| try s.event(.{ .key = .{ .k = .{ .codepoint = v.Key.down }, .pasted = false } });
    try t.expectEqual(0, engine.queue.len);
    s.poll_at = 0;
    try s.pollTasks(s.view.now());
    const ev = engine.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
    defer ev.release(engine.gpa);
    try t.expectEqual(200, ev.data.command.task_window);
    observeTasks(&s, engine.taskWindow(200));
    try t.expectEqual(200, s.view.window_cursor);
}

test "Ctrl-click reads stable painted links across view, overlay, frame reset and diff; motion is quiet" {
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try t.expectEqual(desktop.linux, copyOnly(&env));
    try env.put("DISPLAY", ":1");
    try env.put("SSH_CONNECTION", "");
    try t.expect(!copyOnly(&env));
    try env.put("SSH_CONNECTION", "remote");
    try t.expect(copyOnly(&env));
    var engine: rt = undefined;
    engine.base = &env;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.stop();
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, &out.writer);
    app.terminal = &vx;
    try vx.enterAltScreen(&out.writer);
    try vx.resize(a, &out.writer, .{ .rows = 12, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    try app.view.update(.{ .cwd = "/tmp" });
    app.view.pending.clearRetainingCapacity();
    try app.view.update(.{ .answer = "[界](foo bar#L5) [no](javascript:alert(1))" });
    const file = "file://local/tmp/foo%20bar#L5";
    // The main view leaves links to the terminal; the viewer opens them itself.
    app.overlay = overlays.transcript(&app.view);
    for (0..3) |_| {
        try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
        try vx.render(&out.writer);
        _ = frame.reset(.free_all);
        try t.expectEqualStrings(file, w.readCell(3, 2).?.link.uri);
        try t.expectEqualStrings("", w.readCell(5, 2).?.link.uri);
        try t.expectEqualStrings("", w.readCell(19, 11).?.link.uri);
    }
    try t.expect(std.mem.find(u8, out.written(), "\x1b]8;id=hanu-1;" ++ file ++ "\x1b\\") != null);
    app.repaint = false;
    try app.decoder.feed(&app, "\x1b[<35;11;3M\x1b[<0;4;3M\x1b[<16;4;3m\x1b[<18;4;3M\x1b[<16;91;91M");
    try t.expect(!app.repaint and app.view.pending.items.len == 0);
    try app.decoder.feed(&app, "\x1b[<35;4;3M");
    try t.expect(app.repaint and vx.screen.mouse_shape == .pointer);
    app.repaint = false;
    try app.decoder.feed(&app, "\x1b[<35;3;3M");
    try t.expect(!app.repaint);
    try app.decoder.feed(&app, "\x1b[<35;6;3M");
    try t.expect(app.repaint and vx.screen.mouse_shape == .default);
    app.view.clearHistory(); // no document left when a late click arrives
    try app.decoder.feed(&app, "\x1b[<16;4;3M");

    const record = try proto.clipboard(a, file);
    defer a.free(record);
    try t.expectEqualStrings(record, app.view.pending.items);
    try t.expectEqualStrings("copied link (remote/no display)", app.view.feedback.items);
    app.view.pending.clearRetainingCapacity();
    app.closeOverlay();
    app.overlay = .{ .pager = .{} };
    const url = "https://example.test";
    try app.overlay.?.pager.text.body.replace(a, "http://a.test/\x1b[31mlong/wrapped\x1b[0m.\n\n\n\n\n\n\n" ++ url);
    out.clearRetainingCapacity();
    try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
    try vx.render(&out.writer);
    _ = frame.reset(.free_all);
    // The text starts in the margin's next column.
    const left = w.readCell(2, 2).?;
    try t.expectEqualStrings("http://a.test/long/wrapped", left.link.uri);
    try t.expectEqualStrings(left.link.params, w.readCell(3, 3).?.link.params);
    try t.expectEqual(app.view.palette().link, left.style.fg);
    try t.expectEqual(.single, left.style.ul_style);
    try t.expectEqualStrings(url, w.readCell(10, 10).?.link.uri);
    try t.expectEqualStrings("", w.readCell(10, 11).?.link.uri);
    const last = std.mem.findLast(u8, out.written(), "\x1b]8;").?;
    try t.expect(std.mem.startsWith(u8, out.written()[last..], v.ctlseqs.osc8_clear));
    try app.decoder.feed(&app, "\x1b[<16;11;11M");
    const copied = try proto.clipboard(a, url);
    defer a.free(copied);
    try t.expectEqualStrings(copied, app.view.pending.items);
    app.closeOverlay();
    try t.expectEqualStrings(url, w.readCell(10, 10).?.link.uri);
    try app.view.render(frame.allocator(), w, &.{});
    try vx.render(&out.writer);
    try t.expectEqualStrings("", w.readCell(10, 10).?.link.uri);
}

test "local copy completes, chooses last complete fence or raw Bash, rejects oversize and misses" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    try s.decoder.feed(&s, "/cop\t");
    try t.expectEqualStrings("/copy", s.editor.bytes.items);
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("No assistant answer to copy", s.view.feedback.items);
    const history = s.editor.history.items.len;
    for ([_][]const u8{ "/copy bad", "/copy code\nnotes" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 4;
        try s.decoder.feed(&s, "\r");
        try t.expectEqualStrings("Usage: /copy [code|bash]", s.view.feedback.items);
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expectEqual(4, s.editor.cursor);
        try t.expectEqual(history, s.editor.history.items.len);
        try s.decoder.feed(&s, "\x03");
    }
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expectEqualStrings("No Bash output to copy", s.view.feedback.items);
    try t.expectEqual(0, s.view.pending.items.len);
    const answer = "```\nignored\n```\n~~~~lang\n  code\n~~~\n~~~~\n```open";
    try s.view.update(.{ .answer = answer });
    try s.view.update(.{ .answer = " " });
    const raw = "hello\n[meter reading]\n";
    try s.view.update(.{ .tool_summary = .{
        .id = "a",
        .output = raw,
        .code = 0,
        .failed = false,
        .bytes = raw.len,
        .ms = 1,
    } });
    for ([_][]const u8{ "/copy\r", "/copy c\t\r", "/copy b\t\r" }, [_][]const u8{ answer, "  code\n~~~\n", raw }) |keys, text| {
        try s.decoder.feed(&s, keys);
        const record = try proto.clipboard(t.allocator, text);
        defer t.allocator.free(record);
        try t.expectEqualStrings(record, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
    try s.view.update(.{ .answer = "no fence here" });
    try s.decoder.feed(&s, "/copy code\r");
    try t.expectEqualStrings("No fenced code in last answer", s.view.feedback.items);
    const huge = try s.a.alloc(u8, proto.max_clipboard + 1);
    defer s.a.free(huge);
    @memset(huge, 'x');
    try s.view.copy(huge);
    try t.expect(std.mem.find(u8, s.view.feedback.items, "1 MiB") != null);
    try t.expect(s.worker == null and s.view.pending.items.len == 0);
}

test "overlay y copies selection or loaded body, never steals a search or paste" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    inline for (.{ .context, .help, .pager }) |kind| {
        s.overlay = switch (kind) {
            .context => .{ .context = .{ .ledger = .{ .arena = .init(s.a), .open = .raw } } },
            .help => .{ .help = .{} },
            .pager => .{ .pager = .{} },
            else => unreachable,
        };
        const o = &@field(s.overlay.?, @tagName(kind)).text;
        const text = "abc xyz\ntail\n\treal    spaces\n";
        try o.body.replace(s.a, text);
        try o.body.layout(s.a, 4);
        o.selection.range = .{ .anchor = .{ .row = 1, .col = 0 }, .focus = .{ .row = 1, .col = 2 } };
        for ([_][]const u8{ "xyz", text }) |expected| {
            try s.decoder.feed(&s, "y");
            const record = try proto.clipboard(t.allocator, expected);
            defer t.allocator.free(record);
            try t.expectEqualStrings(record, s.view.pending.items);
            s.view.pending.clearRetainingCapacity();
            o.selection.clear();
        }
        o.selection.range = .{ .anchor = .{ .row = 1, .col = 3 }, .focus = .{ .row = 1, .col = 6 } };
        try s.decoder.feed(&s, "y");
        try t.expect(o.selection.range == null and s.view.pending.items.len == 0);
        try s.decoder.feed(&s, "\x1b[200~y\x1b[201~/y");
        try t.expectEqual(1, o.find.prompt.input.?.line.len);
        try t.expectEqual('y', o.find.prompt.input.?.line.buf[0]);
        try t.expectEqual(0, s.view.pending.items.len);
        s.closeOverlay();
    }
}

test "real TAB and four spaces stay distinct in OSC 52 for answer, code, Bash and inline pager" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    const body = "all:\n\techo a\n    echo b\n";
    const answer = "\tbefore\n  ```make\n" ++ body ++ "  ```";
    try s.view.update(.{ .answer = "\tbefore\r\n  ```make\r\nall:\r\n\t\x1b[31mecho a\x1b[0m\r\n    echo b\r\n  ```" });
    try s.view.update(.{ .tool_summary = .{
        .id = "x",
        .output = body,
        .code = 0,
        .failed = false,
        .bytes = body.len,
        .ms = 1,
    } });
    try t.expectEqualStrings("all:\n    echo a\n    echo b\n", s.view.callAt(0).doc.text.items);
    for ([_][]const u8{ "/copy\r", "/copy code\r", "/copy bash\r", "/pager\ry" }, [_][]const u8{ answer, body, body, body }) |keys, expected| {
        try s.decoder.feed(&s, keys);
        const record = try proto.clipboard(s.a, expected);
        defer s.a.free(record);
        try t.expectEqualStrings(record, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
}

test "Ctrl-C resynchronizes partial and overlong SGR reports outside paste" {
    const t = std.testing;
    const long: [600]u8 = @splat('1');
    for ([_][]const u8{ "\x1b[<0;1;", "\x1b[<32;" ++ long }) |prefix| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer s.stop();
        try s.decoder.feed(&s, "draft");
        try s.decoder.feed(&s, prefix);
        try s.decoder.feed(&s, "\x03");
        try t.expectEqual(0, s.editor.bytes.items.len);
        try t.expect(!s.quitting and s.editor.armed == null);
        try s.decoder.feed(&s, "\x1b[200~\x03\x1b[201~");
        try t.expect(s.editor.armed == null);
        for ([_]bool{ false, true }) |quit| {
            try s.decoder.feed(&s, prefix);
            try s.decoder.feed(&s, "\x03");
            try t.expectEqual(quit, s.quitting);
        }
    }
}

test "double Ctrl-C exits once the turn ends while the worker is still joining" {
    const t = std.testing;
    for ([_]bool{ true, false }) |turn_ended| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer s.stop();
        r.observer = s.observer();
        s.worker = .{ .any_future = null, .result = {} }; // not yet joined
        try observe(&s, .{ .status = .{ .done = .{} } });
        if (turn_ended) r.observer.ended.?(r.observer.ptr.?);
        try s.decoder.feed(&s, "\x03\x03");
        try t.expectEqual(turn_ended, s.quitting);
    }
}

test "a settlement pause keeps Esc and Ctrl-C on cancel until the turn ends" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.worker = .{ .any_future = null, .result = {} };
    // A human turn can drain a paused settlement before reporting working.
    try observe(&s, .{ .status = .{ .blocked = .{ .kind = .question, .msg = "paused" } } });
    for ([_][]const u8{ "\x1b", "draft\x03" }) |keys| {
        try s.decoder.feed(&s, keys);
        try s.decoder.expire(&s);
        const ev = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
        defer ev.release(t.allocator);
        try t.expect(ev.data.command == .cancel and r.queue.popCommandMatching(t.io, .all) == null);
    }
    try t.expect(!s.quitting and s.editor.armed == null);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try observe(&s, .{ .status = .{ .working = .{} } });
    r.observer.ended.?(r.observer.ptr.?);
    try s.decoder.feed(&s, "\x03");
    try t.expect(!s.quitting and s.editor.bytes.items.len == 0);
    try s.decoder.feed(&s, "\x03\x03");
    try t.expect(s.quitting);
}

test "ordered starts repair missing or out-of-order ready calls, anchors and open log selection" {
    const t = std.testing;
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "first" } }, .{ .call_id = "b", .args = .{ .command = "second\nline" } } };
    for ([_][]const usize{ &.{1}, &.{ 1, 0 }, &.{}, &.{ 0, 1 } }, 0..) |previews, case| {
        var s = testApp(undefined);
        defer s.view.deinit();
        defer s.stop();
        for (previews) |i| try observe(&s, .{ .tool_call = calls[i] });
        if (case < 2) {
            try s.decoder.feed(&s, "/logs\r\x1b[H");
            s.view.anchor = .{ .block = 0, .on_command = true, .byte = null };
        }
        for (calls, 0..) |call, i| {
            if (case != 3) {
                try observe(&s, .{ .tool_call = call });
                try observe(&s, .{ .tool_started = call.call_id });
            }
            try observe(&s, .{ .tool_summary = .{
                .id = call.call_id,
                .output = if (i == 0) "A" else "B",
                .code = if (i == 0) 0 else 7,
                .failed = i != 0,
                .bytes = 1,
                .ms = 3,
            } });
            try t.expectEqual(i + 1, s.view.callAt(i).ordinal);
            try t.expectEqualStrings(call.args.command, s.view.callAt(i).cmd);
        }
        if (case < 2) {
            try t.expectEqual(1, s.overlay.?.logs.picker.selected);
            try t.expectEqual(1, s.view.anchor.?.block);
            s.view.end();
        } else try s.decoder.feed(&s, "\x10");
        try s.decoder.feed(&s, "cy");
        try t.expectEqual(.command, std.meta.activeTag(s.overlay.?));
        const raw = try proto.clipboard(s.a, calls[1].args.command);
        defer s.a.free(raw);
        try t.expectEqualStrings(raw, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
        try s.decoder.feed(&s, "b\ry");
        const result = try proto.clipboard(s.a, "B");
        defer s.a.free(result);
        try t.expectEqualStrings(result, s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
        try s.decoder.feed(&s, "q/copy bash\r");
        try t.expectEqualStrings(result, s.view.pending.items);
    }
}

test "whole-output copy refuses a live tail, incomplete log and length mismatch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    const path = "artifacts/1-" ++ @as([64]u8, @splat('d')) ++ ".log";
    try tmp.dir.createDirPath(t.io, "artifacts");
    const file = try tmp.dir.createFile(t.io, path, .{});
    defer file.close(t.io);
    try file.writePositionalAll(t.io, "A\tB\n", 0);
    try s.view.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "demo" } } });
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expect(s.view.pending.items.len == 0);
    try s.view.update(.{ .tool_started = "x" });
    try s.view.update(.{ .tool_preview = .{ .id = "x", .text = "tail", .total = 6000 } });
    try s.decoder.feed(&s, "/copy bash\r");
    try t.expect(s.view.pending.items.len == 0);
    const max = proto.max_clipboard;
    for ([_]u64{ 4, 999, max + 1, max, max - 1 }, 0..) |total, i| {
        if (i >= 2) try file.setLength(t.io, total);
        try s.view.update(.{ .tool_summary = .{
            .id = "x",
            .output = "omitted",
            .archive = path,
            .log_incomplete = i == 0,
            .code = 0,
            .failed = false,
            .bytes = total,
            .ms = 0,
        } });
        try s.decoder.feed(&s, "/copy bash\r");
        if (i < 3) {
            try t.expect(s.view.pending.items.len == 0);
            try t.expect(std.mem.find(u8, s.view.feedback.items, ([_][]const u8{ "incomplete", "size mismatch", "1 MiB" })[i]) != null);
        } else {
            const record = try proto.clipboard(s.a, "A\tB\n");
            defer s.a.free(record);
            try t.expectEqualStrings(record, s.view.pending.items);
            s.view.pending.clearRetainingCapacity();
        }
    }
    const arc = try @import("pager.zig").open(s.a, &engine, path, null);
    defer arc.close(s.a);
    try file.setLength(t.io, 2);
    var doc: @import("render_text.zig") = .{};
    defer doc.deinit(s.a);
    try t.expectError(error.EndOfStream, arc.complete(s.a, arc.size, &doc));
}

test "log filters restore original ordinal, query, issues and scroll position from both pages" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 80, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 80,
        .height = 7,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const pal = s.view.palette();
    for (1..21) |n| {
        const id = try a.print("id{d}", .{n});
        try observe(&s, .{ .tool_call = .{ .call_id = id, .args = .{ .command = try a.print("command\nbody-{d}", .{n}) } } });
        try observe(&s, .{ .tool_summary = .{
            .id = id,
            .output = try a.print("\x1b[31mApple {d}\x1b[0m", .{n}),
            .code = if (n % 2 == 0) 5 else 0,
            .failed = n % 2 == 0,
            .log_incomplete = n == 1,
            .bytes = 12,
            .ms = 10,
        } });
    }
    try s.decoder.feed(&s, "draft\x10f/apple");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(11, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\r\x1b[A\x1b[A");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(7, s.overlay.?.logs.picker.list.top);
    try t.expectEqual(15, s.overlay.?.call(&s.view).?.raw);
    for ([_][]const u8{ "c", "\r", "\rc" }, 0..) |keys, i| {
        try s.decoder.feed(&s, keys);
        try t.expectEqualStrings(if (i == 1) "Apple 16" else "command\nbody-16", if (i == 1) s.overlay.?.pager.text.body.text.items else s.overlay.?.command.text.body.text.items);
        try s.decoder.feed(&s, "/bqcfynN/\x1b");
        try s.decoder.expire(&s);
        try t.expect(s.overlay.? != .logs and (if (i == 1) s.overlay.?.pager.text.find.prompt.input else s.overlay.?.command.text.find.prompt.input) == null);
        try s.decoder.feed(&s, if (i == 0) "b" else "\x1b");
        try s.decoder.expire(&s);
        try s.overlay.?.render(&s.view, a, w, pal);
        try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
        try t.expectEqualStrings("apple", s.overlay.?.logs.filter.query.line.text());
        try t.expect(s.overlay.?.logs.only);
        try t.expectEqual(7, s.overlay.?.logs.picker.list.top);
        try t.expectEqual(15, s.overlay.?.call(&s.view).?.raw);
    }
    try s.decoder.feed(&s, "/aP");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(0, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\x7fp");
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(11, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "\x1b[200~cbfqynN/\x1b[201~");
    try t.expectEqualStrings("apcbfqynN/", s.overlay.?.logs.filter.input.?.line.text());
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    try t.expectEqualStrings("apple", s.overlay.?.logs.filter.query.line.text());
    try s.decoder.feed(&s, "/no-match\r\rc\x1b[F");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try s.overlay.?.render(&s.view, a, w, pal);
    try t.expectEqual(0, s.overlay.?.logs.picker.selection.port.total);
    try s.decoder.feed(&s, "/#12\rc");
    try t.expectEqualStrings("command\nbody-12", s.overlay.?.command.text.body.text.items);
    try s.decoder.feed(&s, "b/body-18\r\r");
    try t.expectEqualStrings("Apple 18", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null and s.view.pending.items.len == 0);
    try t.expectEqualStrings("draft", s.editor.bytes.items);
}

test "a filtered log list follows reordered starts and changes membership on rollback and output" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    const a = m.Call{ .call_id = "a", .args = .{ .command = "job A" } };
    const b = m.Call{ .call_id = "b", .args = .{ .command = "job B" } };
    try observe(&s, .{ .tool_call = b });
    try s.decoder.feed(&s, "/logs\r/job\r\x1b[H");
    try observe(&s, .{ .tool_call = a });
    try observe(&s, .{ .tool_started = "a" });
    try s.decoder.feed(&s, "c");
    try t.expectEqual(1, s.overlay.?.command.call.raw);
    try t.expectEqualStrings("job B", s.overlay.?.command.text.body.text.items);
    try s.decoder.feed(&s, "b/live\r\r");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try observe(&s, .{ .tool_preview = .{ .id = "a", .text = "live", .total = 4 } });
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("live", s.overlay.?.pager.text.body.text.items);
    try s.decoder.feed(&s, "b/job B\r\x1b[H");
    try observe(&s, .rollback);
    try s.decoder.feed(&s, "\rc");
    try t.expectEqual(.logs, std.meta.activeTag(s.overlay.?));
    try s.decoder.feed(&s, "/\rfc");
    try t.expectEqualStrings("job A", s.overlay.?.command.text.body.text.items);
}

test "unknown effects block steering restart before and after acknowledgement" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    engine.armed = true;
    try rt.testWatches(&engine, &.{"true"});
    engine.slots.get(0).?.awaitWorker();
    try t.expect(try engine.drainBackground());
    try t.expect(engine.canAutoWake());
    try t.expect(try s.ctl(.{ .steer = "never replay" }));
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const g = try engine.session.begin(ar.allocator(), .human);
    try engine.session.markIntent(g, .{ .call_id = "lost" });
    engine.session.releaseGuard(g);
    try t.expect(engine.steered == 1 and engine.session.unknown());
    try s.endTurn();
    try t.expect(s.worker == null);
    try t.expect(try s.ctl(.ack_effects));
    try s.endTurn();
    try t.expect(s.worker == null and engine.steered == 0 and !engine.session.unknown());
}

test "background pager shares copy and mouse selection but never binds a Bash call" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 96, .rows = 14, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{
        .screen = &screen,
        .width = 96,
        .height = 14,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    for ([_][]const u8{ "a", "b" }) |id| try s.view.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "other" } } });
    const text = "data from archive";
    const task_id = "bg-2-1-1";
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
    try s.view.update(.{ .background_result = .{
        .id = task_id,
        .archive = path,
        .branch_ref = &m.BlobHash.of("main").hex(),
        .origin_head = @fromBackingInt(1),
        .observed_bytes = text.len,
        .saved_bytes = text.len,
        .duration_ms = 1,
        .log_incomplete = false,
        .status = .exited,
        .exit_code = 0,
    } });
    try s.submit(" /pager\t" ++ task_id ++ " ");
    const o = &s.overlay.?;
    try t.expect(o.pager.source == .background and o.focusedCall(&s.view) == null);
    try o.render(&s.view, a, win, s.view.palette());
    try s.decoder.feed(&s, "cby");
    try t.expect(o.* == .pager and o.pager.source == .background);
    try t.expectEqualStrings(try proto.clipboard(a, text), s.view.pending.items);
    s.view.pending.clearRetainingCapacity();
    const y = o.pager.text.selection.port.y;
    // From the margin to the fourth text column, two columns in.
    _ = try o.mouse(&s.view, .{ .row = y, .col = 0, .kind = .press, .button = .left });
    _ = try o.mouse(&s.view, .{ .row = y, .col = 5, .kind = .drag, .button = .left });
    _ = try o.mouse(&s.view, .{ .row = y, .col = 5, .kind = .release, .button = .left });
    try t.expectEqualStrings(try proto.clipboard(a, "data"), s.view.pending.items);
    try s.decoder.feed(&s, "q");
    try s.submit("/pager\t ");
    try t.expect(s.overlay.? == .pager and s.overlay.?.pager.source == .call);
}

test "endTurn prioritizes steering over wake and never steals a live editor draft" {
    const t = std.testing;
    const Trace = struct {
        users: usize = 0,

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                try t.expectEqualStrings("steering", e.user);
                self.users += 1;
            }
            if (e == .connecting) return error.StopBeforeTransport;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var trace: Trace = .{};
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &trace, .receive = Trace.receive });
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    try s.editor.remember(s.a, "previous");
    try s.editor.set(s.a, "draft 保留");
    const cursor = s.editor.cursor;
    for ([_]bool{ true, false }) |steering| {
        engine.armed = true;
        try rt.testWatches(&engine, &.{"true"});
        engine.slots.get(0).?.awaitWorker();
        try t.expect(try engine.drainBackground());
        try t.expect(engine.canAutoWake());
        if (steering) try t.expect(try s.ctl(.{ .steer = "steering" }));
        s.quitting = true;
        try s.endTurn();
        try t.expect(s.worker == null);
        s.quitting = false;
        try s.endTurn();
        try t.expect(s.worker != null);
        s.worker.?.await(t.io);
        try t.expect(try s.joinFinished());
        try t.expectEqual(1, trace.users);
        try t.expectEqual(@as(u32, @intFromBool(!steering)), engine.session.meta.auto_used);
        try t.expectEqualStrings("draft 保留", s.editor.bytes.items);
        try t.expectEqual(cursor, s.editor.cursor);
        try t.expectEqual(1, s.editor.history.items.len);
        try t.expectEqualStrings("previous", s.editor.history.items[0]);
    }
}

test "missing credential consumes queued steering once and leaves endTurn idle" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    var s = testApp(&engine);
    defer s.view.deinit();
    defer s.stop();
    engine.observer = .{ .ptr = &s, .receive = observe };
    for ([_][]const u8{ "\u{3000}", "\u{a0}", " \t\u{3000}\u{a0}" }) |blank| {
        try s.submit(blank);
        try s.editor.set(s.a, blank);
        try t.expectEqual(@import("editor.zig").Action.none, try s.editor.press(s.a, .{ .codepoint = v.Key.enter }, false, false, 0));
        try t.expect(s.worker == null and !engine.armed and s.editor.history.items.len == 0);
    }
    try t.expect(try s.ctl(.{ .steer = "waiting" }));
    try t.expectEqual(1, s.view.queued);
    try s.endTurn();
    s.worker.?.await(t.io);
    try t.expect(try s.joinFinished());
    try t.expectEqual(0, engine.steered);
    try t.expect(s.view.queued == 0 and s.view.status == .blocked);
    try s.endTurn();
    try t.expect(s.worker == null);
    try t.expect(try s.ctl(.{ .steer = "cannot start" }));
    engine.session.usable = false;
    try s.endTurn();
    try t.expect(s.worker == null);
    engine.opts.link.key = "fixture";
    try t.expectError(error.ReopenRequired, engine.run(.human, null));
    try t.expect(engine.steered == 0 and s.view.queued == 0);
}

const edit_opts: rt.Options = .{
    .interactive = true,
    .identity = .{ .role = .advisor },
    .link = .{ .url = "http://fixture.invalid", .key = "" },
    .session_id = "edit",
    .model = "m",
};
const alt_up = "\x1b[1;3A";

test "queued input recalled by Alt-Up never aliases a live placeholder" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "\x1b[200~" ++ comptime rep("row\n", 20) ++ "\x1b[201~\x7f");
    try t.expect(s.editor.bytes.items.len == 0 and s.editor.pastes.items.len == 1);
    try t.expect(try s.ctl(.{ .steer = "q\u{100000}" }));
    try s.decoder.feed(&s, alt_up);
    try t.expectEqualStrings("q\u{fffd}", s.editor.bytes.items);
    try t.expectEqual("q\u{fffd}".len, s.editor.cursor);
}

test "Alt-Up byte sequences recall only unsent input, never history or a live draft" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.editor.remember(s.a, "history");
    try s.decoder.feed(&s, alt_up);
    try t.expect(s.editor.bytes.items.len == 0 and s.editor.draft == null and s.view.hint.items.len > 0);
    for ([_][]const u8{ alt_up, "\x1b[1;3:1A", "\x1b[57352;3u" }) |seq| {
        const raw = "  retry\n界 👩‍🚀  ";
        try t.expect(try s.ctl(.{ .steer = raw }));
        try s.decoder.feed(&s, "\x1b[1;3:3A\x1b[57352;3:3u");
        try t.expect(r.steered == 1 and s.editor.bytes.items.len == 0);
        s.editor.armed = 1;
        s.editor.goal = 7;
        for (seq) |b| try s.decoder.feed(&s, &.{b});
        try t.expectEqualStrings(raw, s.editor.bytes.items);
        try t.expect(s.editor.cursor == raw.len and s.editor.armed == null and s.editor.goal == null);
        try t.expect(s.editor.history.items.len == 1 and r.steered == 0 and s.view.steering.len == 0);
        s.editor.clear(s.a);
    }
    try t.expect(try s.ctl(.{ .steer = "untouched" }));
    const serial = s.request;
    for ([_][]const u8{ " ", "abc", "line1\nline2" }) |draft| {
        try s.editor.set(s.a, draft);
        s.editor.cursor = 0;
        s.editor.goal = 9;
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings(draft, s.editor.bytes.items);
        try t.expect(s.editor.cursor == 0 and s.editor.goal == 9 and s.editor.draft == null);
    }
    for ([_][]const u8{ "\x1b[A", "\x1b[1;7A" }) |up| {
        try s.editor.set(s.a, "draft");
        try s.decoder.feed(&s, up);
        try t.expectEqualStrings("history", s.editor.bytes.items);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("draft", s.editor.draft.?.text);
        s.editor.bytes.clearRetainingCapacity();
        s.editor.cursor = 0;
        try s.decoder.feed(&s, alt_up);
        try t.expect(s.editor.draft != null and s.editor.bytes.items.len == 0);
        try s.decoder.feed(&s, "\x1b[B");
        try t.expectEqualStrings("draft", s.editor.bytes.items);
    }
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "\x1b[200~" ++ alt_up ++ "\x1b[201~");
    try t.expectEqualStrings("[1;3A", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.submit("/help");
    try s.decoder.feed(&s, alt_up);
    try t.expect(s.overlay != null and s.editor.bytes.items.len == 0);
    try s.decoder.feed(&s, "q");
    try t.expect(s.request == serial and r.steered == 1);
}

test "same packet Enter Alt-Up targets the submitted skill; a key paste or modal can revoke the loan" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.worker = .{ .any_future = null, .result = {} }; // explicitly step the owner between byte packets
    try s.decoder.feed(&s, "A\r  /skill sample  \r" ++ alt_up ++ "\x1b[1;3:2A");
    try t.expect(s.request == 1 and r.steered == 0 and r.queue.len == 3);
    try r.drainCommands();
    try t.expect(r.steered == 1 and s.view.steering.len == 1);
    try s.decoder.feed(&s, "!"); // acknowledgement won: publish the edit before this key
    try t.expectEqualStrings("  /skill sample  !", s.editor.bytes.items);
    try t.expect(s.editor.cursor == s.editor.bytes.items.len and s.editor.history.items.len == 2);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up ++ "X");
    try r.drainCommands();
    try t.expectEqualStrings("X", s.editor.bytes.items);
    try t.expect(r.steered == 1 and s.received == 0);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up ++ "\x1b[200~");
    try r.drainCommands();
    try s.decoder.feed(&s, "p\x1b[201~");
    try t.expectEqualStrings("p", s.editor.bytes.items);
    try t.expect(r.steered == 1 and s.received == 0);
    s.editor.clear(s.a);
    try r.post(.{ .inspect = .tree });
    try s.decoder.feed(&s, alt_up);
    try r.drainCommands();
    try t.expect(s.overlay != null and r.steered == 1 and s.received == 0);
    try s.decoder.feed(&s, "q" ++ alt_up ++ "z" ++ "\x7f" ++ alt_up);
    try r.drainCommands();
    try s.decoder.feed(&s, "!");
    try t.expectEqualStrings("A!", s.editor.bytes.items);
    try t.expect(r.steered == 0 and s.editor.history.items.len == 2);
    s.worker = null;
}

test "steering reservations protect full drafts and oversize skill expansion without moving the tail" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.worker = .{ .any_future = null, .result = {} };
    for (0..16) |_| try s.decoder.feed(&s, "x\r");
    const tail = r.mail().tail;
    try s.decoder.feed(&s, "draft\r");
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try t.expectEqual(16, r.queue.len);
    try r.post(.cancel);
    s.worker = null;
    try r.drainCommands();
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("draft", s.editor.bytes.items);
    try t.expect(r.held and r.steered == 16 and s.editor.cursor == 5);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, alt_up);
    try t.expectEqualStrings("x", s.editor.bytes.items);
    const last = r.mail().tail;
    try t.expect(last == tail - 1);
    const huge = try s.a.alloc(u8, 65537);
    defer s.a.free(huge);
    @memset(huge, 'a');
    @memcpy(huge[0..4], "big ");
    s.skills = &.{huge};
    try s.editor.set(s.a, "/skill big");
    try s.decoder.feed(&s, "\r");
    try t.expectEqualStrings("/skill big", s.editor.bytes.items);
    try t.expectError(error.MessageTooLong, r.post(.{ .steer = huge }));
    try t.expect(r.mail().tail == last and r.steered == 15 and r.held);
    try s.editor.set(s.a, huge[0..65536]);
    try s.decoder.feed(&s, "\r" ++ alt_up);
    try t.expectEqualStrings(huge[0..65536], s.editor.bytes.items);
    try t.expect(r.steered == 15 and !r.held);
}

test "/bg cancel all leaves one stop cell per task, including those beyond the dock" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    const jobs: [6][]const u8 = @splat("exec sleep 60");
    try rt.testWatches(&r, &jobs);
    try t.expectEqual(2, s.view.hidden_tasks);
    try t.expect(try s.ctl(.{ .bg = .all }));
    try r.shutdownBackground();
    var stops: usize = 0;
    for (s.view.blocks.items) |b| if (b.kind == .stop) {
        try t.expectEqual(.stopped, b.stop);
        stops += 1;
    };
    try t.expectEqual(jobs.len, stops);
    try t.expectEqual(0, s.view.stopping.count());
}

test "interactive cancellation parks drafts across endTurn resize and background completion until explicit input" {
    const t = std.testing;
    for ([_][]const u8{ "\x03", "\x1b" }) |cancel| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer s.stop();
        r.observer = s.observer();
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, "A\rB\rdraft");
        try s.decoder.feed(&s, cancel);
        try s.decoder.expire(&s);
        s.finished.store(true, .release);
        try s.endTurn();
        try t.expect(s.worker == null and r.held and s.view.steering.held and s.view.queued == 2);
        try t.expectEqualStrings("draft", s.editor.bytes.items);
        try t.expectEqual(5, s.editor.cursor);
        try rt.testWatches(&r, &.{"true"});
        r.slots.get(0).?.awaitWorker();
        resized(&s);
        try s.endTurn();
        try s.endTurn();
        try t.expect(r.session.meta.pending_bg.len == 0 and r.session.meta.auto_used == 0 and !r.armed);
        try t.expectEqualStrings("draft", s.editor.bytes.items);
        try s.submit(" \t");
        try s.submit("/retry off");
        try s.endTurn();
        try t.expect(s.worker == null and r.held and s.view.steering.held);
        try s.decoder.feed(&s, "C\r");
        try t.expect(r.steered == 3 and !r.held and !s.view.steering.held);
        for (r.steering[0..3], [_][]const u8{ "A", "B", "C" }) |item, want| try t.expectEqualStrings(want, item.text);
        try t.expect(try s.ctl(.cancel));
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("C", s.editor.bytes.items);
        s.editor.clear(s.a);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("B", s.editor.bytes.items);
        try t.expect(r.held and !r.armed);
        s.editor.clear(s.a);
        try s.decoder.feed(&s, alt_up);
        try t.expectEqualStrings("A", s.editor.bytes.items);
        try t.expect(!r.held and !r.armed and r.steered == 0 and s.view.steering.len == 0);
    }
}

test "hard input fences clear queued projection mail and outstanding recalls before ack or exit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    r.observer = s.observer();
    try t.expect(try s.ctl(.{ .steer = "unknown" }));
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const g = try r.session.begin(ar.allocator(), .human);
    try r.session.markIntent(g, .{ .call_id = "unsettled" });
    r.session.releaseGuard(g);
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, alt_up);
    try t.expectError(error.EffectsUnknown, r.run(.human, null));
    try t.expect(s.loan == null and s.view.queued == 0 and r.mail().tail == 0);
    s.worker = null;
    try t.expect(try s.ctl(.ack_effects));
    try t.expect(try s.ctl(.{ .steer = "missing credential" }));
    try t.expectError(error.MissingCredential, r.run(.human, null));
    try t.expect(s.view.queued == 0 and s.view.steering.len == 0 and r.steered == 0);
    try t.expect(try s.ctl(.{ .steer = "unusable" }));
    r.session.usable = false;
    try s.endTurn();
    try t.expect(r.steered == 0 and s.view.steering.len == 0);
    r.session.usable = true;
    try t.expect(try s.ctl(.{ .steer = "exit" }));
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "late\r" ++ alt_up);
    s.quitting = true;
    s.shutdown();
    try t.expect(r.steered == 0 and s.view.queued == 0 and s.loan == null and r.mail().tail == 0);
}

test "ordered controls preserve later Alt-Up loans but not superseded tail IDs" {
    const t = std.testing;
    for ([_][]const u8{ "old\r/segment\rC\r", "\x03C\r", "A\r\x03", "old\r/clear\rC\r", "old\r/rewind root\rC\r", "old\r/branch next\rC\r" }, 0..) |packet, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
        defer r.deinit();
        var s = testApp(&r);
        defer s.view.deinit();
        defer s.stop();
        r.observer = s.observer();
        // Hold the owner until the entire read (including the loan) is posted.
        s.worker = .{ .any_future = null, .result = {} };
        var buf: [96]u8 = undefined;
        try s.decoder.feed(&s, try std.fmt.bufPrint(&buf, "{s}" ++ alt_up, .{packet}));
        try t.expect(s.loan != null);
        s.finished.store(true, .release);
        try t.expect(try s.joinFinished());
        try t.expect(r.steered == 0 and !r.held and s.received == 1 and s.loan == null);
        try s.endTurn();
        try t.expect(s.worker == null and !r.mail().work);
        try s.decoder.feed(&s, "!");
        try t.expectEqualStrings(if (i == 2) "A!" else "C!", s.editor.bytes.items);
        try t.expectEqual(0, s.received);

        s.editor.clear(s.a);
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, "old\r/segment\r" ++ alt_up);
        try r.post(.{ .steer = "new" });
        try t.expect(try s.joinFinished());
        try t.expect(s.loan == null and s.received == 0 and r.steered == 1);
        try t.expectEqualStrings("new", r.steering[0].text);
    }
}

test "wake before tty drains rejected controls without ghost drafts or reversed FIFO" {
    const t = std.testing;
    const Trace = struct {
        users: [2]u8 = @splat(0),
        n: usize = 0,
        attempts: usize = 0,

        fn record(ptr: *anyopaque, e: rt.Report) !void {
            const trace: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .user) {
                if (trace.n < trace.users.len and e.user.len == 1) trace.users[trace.n] = e.user[0];
                trace.n += 1;
            }
            if (e == .connecting) {
                trace.attempts += 1;
                return error.StopBeforeTransport;
            }
        }
    };
    for ([_][]const u8{ "A\r\x03/rewind 999\r/rewind 998\r", "/rewind 999\rB\r", "/bg\rB\r" }, 0..) |packet, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const env = std.process.Environ.Map.init(t.allocator);
        var opts = edit_opts;
        opts.identity.role = .agent; // /bg is a recoverable TaskUnavailable
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        var trace: Trace = .{};
        var s = testApp(&r);
        defer s.view.deinit();
        defer s.stop();
        r.observer = s.observer();
        s.worker = .{ .any_future = null, .result = {} };
        try s.decoder.feed(&s, packet);
        s.finished.store(true, .release);
        if (i == 1) {
            // Exercise the direct-send guard independently of App.drain's retry:
            // the owner returned an error with B still only in the mailbox.
            s.worker.?.await(t.io);
            s.worker = null;
            try t.expectError(error.NotCommittedBoundary, r.drainCommands());
            try t.expect(r.steered == 0 and r.mail().tail != 0);
        } else {
            // Same order as loop when both descriptors are readable. No intervening endTurn.
            _ = try s.joinFinished();
        }
        try s.decoder.feed(&s, "C\r");
        try t.expect(s.worker == null and s.editor.bytes.items.len == 0 and s.editor.cursor == 0);
        try t.expectEqualStrings("C", s.editor.history.items[s.editor.history.items.len - 1]);
        try t.expect(r.steered == 2 and !r.held and !r.mail().work);
        try s.decoder.feed(&s, "\r"); // empty Enter must not duplicate C
        r.opts.link.key = "fixture";
        r.observer = .{ .ptr = &trace, .receive = Trace.record };
        try s.endTurn();
        s.worker.?.await(t.io);
        try t.expect(try s.joinFinished());
        try s.endTurn();
        try t.expect(s.worker == null and trace.attempts == 1 and trace.n == 2);
        try t.expectEqualStrings(if (i == 0) "AC" else "BC", &trace.users);
        try t.expectEqual(0, r.mail().tail);
    }
}

test "unusable worker without a terminal report stops the TUI frame clock on join" {
    const t = std.testing;
    const Fault = struct {
        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const app: *App = @ptrCast(@alignCast(ptr));
            if (e == .connecting) {
                app.engine.session.usable = false;
                return error.ReopenRequired;
            }
            try observe(ptr, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var opts = edit_opts;
    opts.link.key = "fixture";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    s.tty = &tty;
    s.terminal = &vx;
    r.observer = s.observer();
    r.observer.receive = Fault.receive;
    try s.startHuman("fail before transport");
    s.worker.?.await(t.io);
    try t.expect(!r.session.usable and s.view.status == .working);
    try s.endTurn();
    try t.expectEqual(@as(i32, -1), try s.draw(&frame));
    try t.expect(s.worker == null and s.view.status == .@"error");
}

test "overlays take the alternate screen in draw: a replaced overlay stays there; closing restores mouse, pointer and region" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var engine: rt = undefined;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 12, 40, 2);
    try app.view.update(.{ .user = "hi" });
    try app.paint(a, &out.writer, 12, 40, null);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse);
    const h = app.region.height();
    out.clearRetainingCapacity();
    app.overlay = overlays.transcript(&app.view);
    try app.paint(a, &out.writer, 12, 40, null);
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    try t.expect(std.mem.find(u8, out.written(), v.ctlseqs.smcup) != null);
    // Replacing the overlay inside one event (logs → pager) keeps the alternate screen.
    app.closeOverlay();
    app.overlay = overlays.transcript(&app.view);
    vx.setMouseShape(.pointer);
    out.clearRetainingCapacity();
    try app.paint(a, &out.writer, 12, 40, null);
    try t.expect(std.mem.find(u8, out.written(), v.ctlseqs.rmcup) == null);
    app.closeOverlay();
    out.clearRetainingCapacity();
    try app.paint(a, &out.writer, 12, 40, null);
    const bytes = out.written();
    const reset = std.mem.find(u8, bytes, v.ctlseqs.mouse_reset).?;
    const pointer = std.mem.find(u8, bytes, "\x1b]22;default\x1b\\").?;
    const leave = std.mem.find(u8, bytes, v.ctlseqs.rmcup).?;
    try t.expect(reset < leave and pointer < leave);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse and vx.screen_last.mouse_shape == .default);
    try t.expectEqual(h, vx.screen.height);
    try t.expect(vx.state.cursor.row < h);
}

test "viewer mouse: the wheel scrolls, double and triple clicks copy a word and a line, a drag copies on release" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 16, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 16, .height = 7, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try s.view.update(.{ .user = "first word\nb\nc\nd\ne\nf" });
    // The main view has no mouse: reporting is off and events are ignored.
    try s.decoder.feed(&s, "\x1b[<0;4;3M\x1b[<0;4;3m");
    try t.expect(s.view.pending.items.len == 0);
    s.overlay = overlays.transcript(&s.view);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("f", win.readCell(2, 5).?.char.grapheme);
    try s.decoder.feed(&s, "\x1b[<64;4;3M");
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    try t.expectEqualStrings("f", win.readCell(2, 2).?.char.grapheme); // "❯ first word"
    const click = "\x1b[<0;4;3M\x1b[<0;4;3m";
    try s.decoder.feed(&s, click);
    try t.expect(s.view.pending.items.len == 0);
    for ([_][]const u8{ "first", "first word" }) |text| {
        try s.decoder.feed(&s, click);
        try t.expectEqualStrings(try proto.clipboard(a, text), s.view.pending.items);
        s.view.pending.clearRetainingCapacity();
    }
    try s.decoder.feed(&s, "\x1b[<0;3;3M\x1b[<32;9;3M");
    try t.expect(s.view.pending.items.len == 0);
    try s.decoder.feed(&s, "\x1b[<0;9;3m");
    try t.expectEqualStrings(try proto.clipboard(a, "first w"), s.view.pending.items);
    try t.expectEqualStrings("copied 7 chars", s.view.feedback.items);
}

test "viewer drag copies every output row of a call the main view folds" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 30, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 30, .height = 16, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    const out = "o1\no2\no3\no4\no5\no6\no7\n";
    try s.view.update(.{ .user = "go" });
    try s.view.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "seq" } } });
    try s.view.update(.{ .tool_started = "x" });
    try s.view.update(.{ .tool_summary = .{ .id = "x", .output = out, .code = 0, .failed = false, .bytes = out.len, .ms = 1 } });
    // The main view first shows the call compact in the live area, then commits it folded.
    try s.view.render(a, try sheet(a, 30, 16), &s.editor);
    try s.view.update(.{ .published = @fromBackingInt(1) });
    _ = try s.view.commitInto(a, try sheet(a, 29, 16));
    try s.view.render(a, try sheet(a, 30, 16), &s.editor);
    s.overlay = overlays.transcript(&s.view);
    try s.overlay.?.render(&s.view, a, win, s.view.palette());
    var first: u16 = 0;
    var last: u16 = 0;
    for (0..16) |y| {
        const row = try screenRow(a, win, @intCast(y));
        if (std.mem.find(u8, row, "❯ go") != null) first = @intCast(y + 1);
        if (std.mem.find(u8, row, "o7") != null) last = @intCast(y + 1);
    }
    try t.expect(first != 0 and last != 0);
    try s.decoder.feed(&s, try std.fmt.allocPrint(a, "\x1b[<0;1;{d}M\x1b[<32;30;{d}M\x1b[<0;30;{d}m", .{ first, last, last }));
    try t.expectEqualStrings(try proto.clipboard(a, "go\nseq\no1\no2\no3\no4\no5\no6\no7"), s.view.pending.items);
}

fn screenRow(a: A, w: v.Window, y: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try out.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn tailText(a: A, r: *const Region) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.tail.items) |row| {
        var line: std.ArrayList(u8) = .empty;
        for (row.cells) |cell| try line.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        try out.print(a, "{s}\n", .{std.mem.trimEnd(u8, line.items, " ")});
    }
    return out.items;
}

test "real layout commits published cells once and paints the live chrome on the last rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try app.view.update(.{ .status = .{ .working = .{} } });
    try app.view.update(.{ .user = "request" });
    try app.view.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo hello" } } });
    try app.view.update(.{ .tool_started = "x" });
    try app.view.update(.{ .tool_preview = .{ .id = "x", .text = "live tail", .total = 9 } });
    try app.paint(a, &out.writer, 14, 60, null);
    try t.expectEqual(0, app.region.tail.items.len);
    const win = vx.window();
    try t.expectEqual(14, win.height);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 13), "◆ Hanu  m · low"));
    try t.expectEqualStrings("❯ Queue another message…", try screenRow(a, win, 11));
    const status = try screenRow(a, win, 9);
    try t.expect(std.mem.find(u8, status, " echo hello · ") != null and std.mem.endsWith(u8, status, " · esc to interrupt"));
    try t.expectEqualStrings("● Bash(echo hello)", try screenRow(a, win, 6));
    try t.expectEqualStrings("❯ request", try screenRow(a, win, 4));
    try app.view.update(.{ .tool_summary = .{ .id = "x", .output = "hello\n", .code = 0, .failed = false, .bytes = 6, .ms = 3 } });
    try app.view.update(.{ .published = @fromBackingInt(1) });
    try app.view.update(.{ .answer = "done." });
    try app.view.update(.{ .status = .{ .done = .{} } });
    try app.paint(a, &out.writer, 14, 60, null);
    const committed = try tailText(a, &app.region);
    try t.expect(std.mem.startsWith(u8, committed, "❯ request\n\n● Bash(echo hello)\n  ⎿  hello\n\n◆ done.\n\n"));
    try t.expectEqual(1, std.mem.count(u8, committed, "◆ done."));
    try app.paint(a, &out.writer, 14, 60, null);
    try t.expectEqualStrings(committed, try tailText(a, &app.region));
    // The notice overflows the screen even before reserving the live rows.
    // Each scroll starts with a style reset, carriage return and newline.
    _ = try app.view.block(.background, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight", false);
    out.clearRetainingCapacity();
    try app.paint(a, &out.writer, 14, 60, null);
    try t.expectEqual(1, std.mem.count(u8, out.written(), v.ctlseqs.sgr_reset ++ "\r\n"));
    try t.expectEqual(app.view.live_top, app.region.tail.items.len);
    // Narrow and short terminals keep the composer and never fail.
    for ([_]u16{ 1, 2, 3, 5, 9, 16, 31, 32, 80, 160 }) |cols| {
        try app.paint(a, &out.writer, @min(12, cols), cols, null);
        try t.expect(vx.state.cursor.row < app.region.height());
    }
}

test "a width change or a shorter screen reprints the transcript in one frame; a taller one does not" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try app.view.update(.{ .status = .{ .working = .{} } });
    try app.view.update(.{ .user = "request" });
    try app.view.update(.{ .published = @fromBackingInt(1) });
    try app.view.update(.{ .answer = "done and dusted, then laid out again at every width the terminal takes" });
    try app.view.update(.{ .status = .{ .done = .{} } });
    try app.paint(a, &out.writer, 14, 60, null);
    const wide = try tailText(a, &app.region);
    try t.expect(std.mem.find(u8, wide, "❯ request") != null);
    // The same size, or a taller screen with a caret: no erase.
    out.clearRetainingCapacity();
    try app.paint(a, &out.writer, 14, 60, null);
    const caret = app.region.origin + vx.state.cursor.row;
    try app.paint(a, &out.writer, 16, 60, .{ caret, 0 });
    try t.expect(std.mem.find(u8, out.written(), "\x1b[2J") == null and std.mem.find(u8, out.written(), "\x1b[3J") == null);
    for ([_][2]u16{ .{ 16, 40 }, .{ 10, 40 }, .{ 11, 40 } }) |size| {
        out.clearRetainingCapacity();
        // A taller screen without a caret cannot find the region either.
        try app.paint(a, &out.writer, size[0], size[1], null);
        const bytes = out.written();
        // Erase screen, erase scrollback, home, the rows, the live area.
        var at: usize = 0;
        for ([_][]const u8{ v.ctlseqs.sync_set, "\x1b[2J", "\x1b[3J", v.ctlseqs.home, "request", "dusted", "Message", v.ctlseqs.sync_reset }) |part| {
            at += std.mem.find(u8, bytes[at..], part) orelse return error.TestUnexpectedResult;
        }
        try t.expect(std.mem.startsWith(u8, bytes, v.ctlseqs.sync_set));
        try t.expectEqual(1, std.mem.count(u8, bytes, "\x1b[2J"));
        try t.expectEqual(1, std.mem.count(u8, bytes, "request"));
        try t.expectEqual(0, app.region.origin);
        try t.expect(!app.view.committing());
    }
}

test "exit after a resize behind an overlay reprints at the terminal's size" {
    const t = std.testing;
    if (comptime @hasField(v.Tty, "tty_writer")) {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        var tty = try v.Tty.init(t.io, &.{});
        defer tty.deinit();
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, tty.writer());
        var app = testApp(undefined);
        defer app.view.deinit();
        defer app.region.deinit();
        defer app.closeOverlay();
        app.terminal = &vx;
        app.tty = &tty;
        const w = tty.writer();
        try app.region.start(&vx, w, 14, 60, 0);
        try app.view.update(.{ .status = .{ .working = .{} } });
        try app.view.update(.{ .user = "request" });
        try app.view.update(.{ .published = @fromBackingInt(1) });
        try app.view.update(.{ .answer = "done." });
        try app.view.update(.{ .status = .{ .done = .{} } });
        try app.paint(a, w, 14, 60, null);
        app.overlay = overlays.transcript(&app.view);
        try app.paint(a, w, 14, 60, null);
        // The terminal takes the test tty's 40x80 while the viewer is open, which
        // closes; Hanu quits before another frame.
        try app.paint(a, w, 40, 80, null);
        app.closeOverlay();
        tty.tty_writer.clearRetainingCapacity();
        app.finishScreen();
        try t.expectEqual(80, app.region.cols);
        try t.expect(std.mem.find(u8, tty.tty_writer.written(), "\x1b[3J") != null);
        try t.expectEqual(1, std.mem.count(u8, try tailText(a, &app.region), "request"));
    } else return error.SkipZigTest;
}

test "keys read while waiting for the caret keep their Escape deadline" {
    const t = std.testing;
    if (comptime @hasField(v.Tty, "pipe_write")) {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var env = std.process.Environ.Map.init(ar.allocator());
        var tty = try v.Tty.init(t.io, &.{});
        defer tty.deinit();
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, tty.writer());
        var app = testApp(undefined);
        defer app.view.deinit();
        defer app.region.deinit();
        app.terminal = &vx;
        app.tty = &tty;
        app.held = true;
        // The caret report, then the first byte of an arrow key.
        const bytes = "\x1b[5;1R\x1b";
        _ = std.os.linux.write(tty.pipe_write, bytes, bytes.len);
        const before = Io.Clock.awake.now(t.io).toMilliseconds();
        try t.expect(try app.awaitCaret(200) != null);
        try t.expectEqual(1, app.decoder.len);
        try t.expect(app.esc_at > before);
    } else return error.SkipZigTest;
}

test "exit commits the cells published while the viewer was open, once" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    try app.region.start(&vx, &out.writer, 14, 60, 0);
    try app.view.update(.{ .status = .{ .working = .{} } });
    try app.view.update(.{ .user = "request" });
    try app.paint(a, &out.writer, 14, 60, null);
    app.overlay = overlays.transcript(&app.view);
    try app.paint(a, &out.writer, 14, 60, null);
    // The turn ends behind the viewer; it closes and Hanu quits before another frame.
    try app.view.update(.{ .published = @fromBackingInt(1) });
    try app.view.update(.{ .answer = "done." });
    try app.view.update(.{ .status = .{ .done = .{} } });
    try app.paint(a, &out.writer, 14, 60, null);
    app.closeOverlay();
    try app.finishTo(&out.writer, 14, 60);
    const committed = try tailText(a, &app.region);
    try t.expectEqual(1, std.mem.count(u8, committed, "❯ request"));
    try t.expectEqual(1, std.mem.count(u8, committed, "◆ done."));
    try t.expect(!app.view.committing());
}

/// One finished turn, `hi` and `done.`, ready to commit.
fn publishTurn(view: *View) !void {
    try view.update(.{ .status = .{ .working = .{} } });
    try view.update(.{ .user = "hi" });
    try view.update(.{ .published = @fromBackingInt(1) });
    try view.update(.{ .answer = "done." });
    try view.update(.{ .status = .{ .done = .{} } });
}

/// A test terminal whose output stays readable on every platform: TestTty
/// discards it outside Linux. Put `saved` back before the TestTty goes.
fn capture(tty: *v.Tty, buffer: []u8) Io.Writer {
    const saved = tty.writer().*;
    tty.writer().* = .fixed(buffer);
    return saved;
}

test "release hands the terminal back once, from an overlay; acquire turns its modes on again" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var app = testApp(undefined);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.closeOverlay();
    app.terminal = &vx;
    app.tty = &tty;
    app.held = true;
    const w = tty.writer();
    try vx.setBracketedPaste(w, true);
    try app.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&app.view);
    app.overlay = overlays.transcript(&app.view);
    try app.paint(a, w, 40, 80, null);
    vx.screen_last.mouse_shape = .pointer; // as sent over a link
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    const from = w.end;
    app.release();
    const bytes = w.buffered()[from..];
    for ([_][]const u8{ v.ctlseqs.mouse_reset, "\x1b]22;default\x1b\\", v.ctlseqs.bp_reset, v.ctlseqs.rmcup, proto.clear }) |seq| {
        if (std.mem.find(u8, bytes, seq) == null) {
            std.debug.print("missing {f}\n", .{std.ascii.hexEscape(seq, .upper)});
            return error.TestExpectedEqual;
        }
    }
    try t.expect(!app.held and !vx.state.alt_screen and !vx.state.mouse and !vx.state.bracketed_paste);
    // The committed row stays on the primary screen; the overlay waits for `fg`.
    try t.expectEqual(1, std.mem.count(u8, try tailText(a, &app.region), "hi"));
    try t.expect(app.overlay != null);
    const end = w.end;
    app.release();
    try t.expectEqual(end, w.end);
    try app.acquire();
    try t.expect(app.held and vx.state.bracketed_paste);
    try t.expect(std.mem.find(u8, w.buffered()[end..], v.ctlseqs.bp_set) != null);
}

test "shutdown hands the terminal back before it joins the worker, then prints what the join published" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 64 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    try s.region.start(&vx, tty.writer(), 40, 80, 0);
    const Worker = struct {
        // A turn that ends only once shutdown has begun, as a Bash call being reaped.
        fn run(app: *App, held: *?bool) void {
            while (!app.engine.exiting.load(.acquire)) app.io.sleep(.fromMilliseconds(1), .awake) catch {};
            held.* = app.held;
            // The cancellation's receipt, published while shutdown joins.
            app.view.mutex.lockUncancelable(app.io);
            defer app.view.mutex.unlock(app.io);
            app.view.update(.{ .interrupted = .{ .action = .cancel, .calls = &.{} } }) catch {};
        }
    };
    var seen: ?bool = null;
    s.worker = try t.io.concurrent(Worker.run, .{ &s, &seen });
    s.shutdown();
    try t.expectEqual(@as(?bool, false), seen);
    // It follows the handback as plain lines, while Hanu owns the terminal.
    try t.expect(s.owns());
    s.printLate();
    const out = tty.writer().buffered();
    const back = std.mem.find(u8, out, proto.clear) orelse return error.TestExpectedEqual;
    const late = out[back..];
    try t.expect(std.mem.find(u8, late, "Interrupted (/cancel)\n") != null);
    try t.expect(std.mem.find(u8, late, "\x1b[") == null);
}

test "SIGTERM ends the caret wait and the main loop before any join or terminal read" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var env = std.process.Environ.Map.init(ar.allocator());
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    // A finished worker the wake would otherwise join.
    s.worker = .{ .any_future = null, .result = {} };
    s.finished.store(true, .release);
    try posix.raise(.TERM);
    const before = Io.Clock.awake.now(t.io).toMilliseconds();
    try t.expect(try s.awaitCaret(5000) == null);
    try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - before < 1000);
    try t.expect(s.quitting and s.worker != null and !Signals.exit.load(.acquire));
    // The main loop: the terminal is at end of input, so a loop that read it
    // first would return without quitting.
    s.quitting = false;
    s.finished.store(false, .release);
    s.repaint = false;
    _ = std.os.linux.close(tty.pipe_write);
    tty.pipe_write = -1;
    try posix.raise(.HUP);
    try s.loop(null);
    try t.expect(s.quitting and !Signals.exit.load(.acquire));
}

test "Ctrl+Z suspends from an open overlay, never from a paste; fg starts a new region at the caret" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    // The test process must not stop: the default action of SIGTSTP is ignored here.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    try s.region.start(&vx, tty.writer(), 40, 80, 0);
    try publishTurn(&s.view);
    try s.paint(a, tty.writer(), 40, 80, null);
    s.overlay = overlays.transcript(&s.view);
    try s.paint(a, tty.writer(), 40, 80, null);
    // The decoder drops control bytes inside a paste; a key marked pasted never suspends either.
    try s.decoder.feed(&s, "\x1b[200~\x1a\x1b[201~");
    try s.event(.{ .key = .{ .k = .{ .codepoint = 'z', .mods = .{ .ctrl = true } }, .pasted = true } });
    try t.expect(s.held and vx.state.alt_screen);
    try s.decoder.feed(&s, "\x1a");
    try t.expect(!s.held and !vx.state.alt_screen and s.overlay != null);
    try t.expect(s.region.tail.items.len != 0);
    if (comptime !@hasField(v.Tty, "pipe_write")) return;
    // fg: the caret is below what the shell printed; the region starts there with no old rows.
    const reply = "\x1b[9;1R";
    _ = std.os.linux.write(tty.pipe_write, reply, reply.len);
    try s.reacquire();
    try t.expect(s.held and s.repaint and s.region.origin == 8 and s.region.tail.items.len == 0);
}

test "Ctrl+Z ends decoding: a mode reply read in the same chunk changes nothing in the background" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    const from = w.end;
    // Ctrl+Z, then the kitty keyboard reply and a key, in one read.
    try s.decoder.feed(&s, "\x1a\x1b[?1ux");
    try t.expect(!s.held and !vx.caps.kitty_keyboard and !vx.state.kitty_keyboard);
    try t.expect(std.mem.find(u8, w.buffered()[from..], "\x1b[>") == null);
    try t.expectEqual(0, s.decoder.len);
    try t.expectEqualStrings("", s.editor.bytes.items);
}

test "SIGTERM pending when the job comes back wins over a join, the reacquisition and a frame" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try s.paint(a, w, 40, 80, null);
    s.release(); // as Ctrl+Z does, then `fg`
    // Pending before the loop runs: no join, no raw mode, no frame.
    s.worker = .{ .any_future = null, .result = {} };
    s.finished.store(true, .release);
    try posix.raise(.TERM);
    var from = w.end;
    try s.loop(null);
    try t.expect(s.quitting and s.worker != null and !s.held);
    try t.expectEqual(from, w.end);
    // Arriving during fg's caret query: the old region is not painted.
    s.quitting = false;
    s.worker = null;
    s.finished.store(false, .release);
    const Late = struct {
        fn run(io: Io) void {
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            posix.raise(.TERM) catch {};
        }
    };
    var late = try t.io.concurrent(Late.run, .{t.io});
    defer late.await(t.io);
    from = w.end;
    try s.loop(null);
    try t.expect(s.quitting);
    const bytes = w.buffered()[from..];
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.cursor_position_request) != null);
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.sync_set) == null);
}

test "resized while stopped, then SIGTERM during fg's caret query: teardown restores the modes and paints nothing of the old region" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(s.wake_fds[1]);
    defer signals.disarm();
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = if (builtin.os.tag.isDarwin()) 0 else posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.TSTP, &ignore, &old);
    defer posix.sigaction(.TSTP, &old, null);
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try s.paint(a, w, 40, 80, null);
    s.pause();
    // Resized while stopped. The test terminal always reports 40x80, so the
    // region records the other size.
    s.region.rows = 30;
    s.region.cols = 60;
    const Late = struct {
        fn run(io: Io) void {
            io.sleep(.fromMilliseconds(100), .awake) catch {};
            posix.raise(.TERM) catch {};
        }
    };
    var late = try t.io.concurrent(Late.run, .{t.io});
    defer late.await(t.io);
    // fg: the caret query gets no reply before SIGTERM.
    try s.loop(null);
    try t.expect(s.quitting and s.held);
    const from = w.end;
    s.release();
    const bytes = w.buffered()[from..];
    try t.expect(std.mem.find(u8, bytes, v.ctlseqs.bp_reset) != null);
    try t.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try t.expect(std.mem.find(u8, bytes, "done.") == null);
}

test "end of input during a frame's caret query quits as a hangup does and paints nothing" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    const w = tty.writer();
    // A 30-row region on the 40-row test terminal: taller, so the frame asks for the caret.
    try s.region.start(&vx, w, 30, 80, 0);
    _ = std.os.linux.close(tty.pipe_write);
    tty.pipe_write = -1;
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    const from = w.end;
    try t.expectEqual(-1, try s.draw(&frame));
    try t.expect(s.quitting and s.hung_up);
    try t.expect(std.mem.find(u8, w.buffered()[from..], v.ctlseqs.sync_set) == null);
}

test "a panic first: release afterwards touches neither the terminal nor its descriptor" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const saved = capture(&tty, try a.alloc(u8, 256 * 1024));
    defer tty.writer().* = saved;
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, tty.writer());
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    s.terminal = &vx;
    s.tty = &tty;
    s.held = true;
    const w = tty.writer();
    try s.region.start(&vx, w, 40, 80, 0);
    try publishTurn(&s.view);
    try s.paint(a, w, 40, 80, null);
    const was = v.tty.global_tty;
    defer v.tty.global_tty = was;
    v.tty.global_tty = tty;
    defer Handback.recovered = false;
    // A worker's panic takes the handback before the main thread's teardown.
    recover();
    const from = w.end;
    s.release();
    try t.expectEqual(from, w.end);
    // Still open: serve closes it, once.
    try t.expectEqual(.SUCCESS, posix.errno(posix.system.fcntl(tty.fd, posix.F.GETFD, @as(u32, 0))));
}

test "disarm waits for a handler that has taken the wake descriptor" {
    const t = std.testing;
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (fds) |fd| Io.Threaded.closeFd(fd);
    const signals = Signals.arm(fds[1]);
    // A handler on another thread, between its load of the descriptor and its write.
    _ = Signals.writing.fetchAdd(1, .seq_cst);
    const Disarm = struct {
        fn run(s: *const Signals, done: *std.atomic.Value(bool)) void {
            s.disarm();
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var f = try t.io.concurrent(Disarm.run, .{ &signals, &done });
    try t.io.sleep(.fromMilliseconds(50), .awake);
    const early = done.load(.acquire);
    _ = Signals.writing.fetchSub(1, .seq_cst);
    f.await(t.io);
    try t.expect(!early and done.load(.acquire));
}

test "a panic on another thread waits for release; on release's own thread it goes ahead" {
    const t = std.testing;
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    const was = v.tty.global_tty;
    defer v.tty.global_tty = was;
    // release on this thread, halfway: the terminal is still recorded for a panic.
    Handback.lock();
    v.tty.global_tty = tty;
    const Panic = struct {
        fn run(done: *std.atomic.Value(bool)) void {
            recover();
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var f = try t.io.concurrent(Panic.run, .{&done});
    try t.io.sleep(.fromMilliseconds(50), .awake);
    const early = done.load(.acquire);
    const wrote = tty.writer().end;
    // release ends: nothing is left to undo.
    v.tty.global_tty = null;
    Handback.unlock();
    f.await(t.io);
    try t.expect(!early and done.load(.acquire));
    try t.expectEqual(0, wrote);
    try t.expectEqual(0, tty.writer().end);
    // A panic inside release, on its own thread, does not wait for itself.
    Handback.lock();
    defer Handback.unlock();
    recover();
    try t.expect(v.tty.global_tty == null);
}

test "SIGHUP during the engine's last join keeps the exit line and the relaunch off" {
    const t = std.testing;
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.region.deinit();
    const Engine = struct {
        hangup: bool,
        fn deinit(e: *@This()) void {
            // What SIGHUP's handler leaves while the file snapshot is joined.
            if (!e.hangup) return;
            Signals.hangup.store(true, .release);
            Signals.exit.store(true, .release);
        }
    };
    var quiet: Engine = .{ .hangup = false };
    try t.expect(s.stopEngine(&quiet, true));
    try t.expect(!s.stopEngine(&quiet, false));
    var hup: Engine = .{ .hangup = true };
    defer {
        Signals.exit.store(false, .release);
        Signals.hangup.store(false, .release);
    }
    try t.expect(!s.stopEngine(&hup, true));
    try t.expect(s.hung_up and !Signals.exit.load(.acquire) and !Signals.hangup.load(.acquire));
}

test "a failed relaunch, an allocation included, is reported once with the session to resume" {
    const t = std.testing;
    var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var id = "next".*;
    try t.expectEqual(1, relaunchOrSay(failing.allocator(), t.io, "/", .{}, .{ .id = &id }, &out.writer));
    try t.expectEqualStrings("could not relaunch: OutOfMemory · hanu --resume next\n", out.written());
}

test "/resume lists this directory's sessions; Enter on another ends this one and names it for run" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const other = try tmp.dir.createDirPathOpen(t.io, "sessions/other", .{});
    defer other.close(t.io);
    const held = try tmp.dir.createDirPathOpen(t.io, "sessions/held", .{});
    defer held.close(t.io);
    const away = try tmp.dir.createDirPathOpen(t.io, "sessions/away", .{});
    defer away.close(t.io);
    var pane = std.process.Environ.Map.init(t.allocator);
    defer pane.deinit();
    try pane.put("PICKER_FIXTURE_FLAG", "other");
    var opts = edit_opts;
    opts.session_id = "other";
    var done = try rt.init(t.allocator, t.io, other, &env, "/", opts, false, .{});
    done.deinit();
    opts.session_id = "away";
    var elsewhere = try rt.init(t.allocator, t.io, away, &pane, "/", opts, false, .{});
    elsewhere.deinit();
    opts.session_id = "held";
    var busy = try rt.init(t.allocator, t.io, held, &env, "/", opts, false, .{});
    defer busy.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    // Named, so the picker lists it before its first message.
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    defer if (s.next) |id| s.a.free(id);
    defer if (s.next_project) |b| s.a.free(b);
    r.observer = s.observer();
    try s.decoder.feed(&s, "/resume\r");
    const list = &s.overlay.?.sessions;
    try t.expectEqual(4, list.index.entries.len);
    for (list.index.entries) |e| {
        const want: Index.State = if (std.mem.eql(u8, e.id, "cur")) .current else if (std.mem.eql(u8, e.id, "held")) .busy else if (std.mem.eql(u8, e.id, "away")) .foreign else .free;
        try t.expectEqual(want, e.state);
    }
    try t.expectEqualStrings("other", list.index.chosen().?.id);
    // Keys read together with Enter belong to no session: this one has ended.
    try s.decoder.feed(&s, "\r/rename departing\r");
    try t.expect(s.overlay == null and s.quitting);
    try t.expectEqualStrings("other", s.next.?);
    const kept = (try rt.inventory.readName(t.allocator, t.io, cur)).?;
    defer t.allocator.free(kept);
    try t.expectEqualStrings("here", kept);
}

test "/resume checks the target again on Enter: one taken or broken since the list opened stays put" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const other = try tmp.dir.createDirPathOpen(t.io, "sessions/other", .{});
    defer other.close(t.io);
    const broken = try tmp.dir.createDirPathOpen(t.io, "sessions/broken", .{});
    defer broken.close(t.io);
    var opts = edit_opts;
    for ([_]struct { []const u8, Io.Dir }{ .{ "other", other }, .{ "broken", broken } }) |one| {
        opts.session_id = one[0];
        var done = try rt.init(t.allocator, t.io, one[1], &env, "/", opts, false, .{});
        done.deinit();
    }
    // A repeated first line: recovery refuses the journal.
    const journal = try broken.readFileAlloc(t.io, "session.jsonl", t.allocator, .unlimited);
    defer t.allocator.free(journal);
    const first = journal[0 .. std.mem.findScalar(u8, journal, '\n').? + 1];
    const twice = try std.mem.concat(t.allocator, u8, &.{ first, journal });
    defer t.allocator.free(twice);
    try broken.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = twice });
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    // Named, so the picker lists it before its first message.
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    defer if (s.next) |id| s.a.free(id);
    defer if (s.next_project) |b| s.a.free(b);
    r.observer = s.observer();
    try s.decoder.feed(&s, "/resume\r");
    try t.expectEqual(3, s.overlay.?.sessions.index.entries.len);
    // Every project, then this directory again: the broad list stays for the picker's life.
    try s.decoder.feed(&s, "\x01\x01");
    try t.expect(s.overlay.?.sessions.index.every);
    // Another Hanu takes `other` after the list was read.
    const taken = try other.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
    defer taken.close(t.io);
    for ([_]struct { []const u8, Index.State, []const u8 }{ .{ "other", .busy, "in use" }, .{ "broken", .incomplete, "incomplete" } }) |c| {
        try s.decoder.feed(&s, "\x15");
        try s.decoder.feed(&s, c[0]);
        try t.expectEqualStrings(c[0], s.overlay.?.sessions.index.chosen().?.id);
        try s.decoder.feed(&s, "\r");
        // This session goes on, the list is read again and says why.
        try t.expect(!s.quitting and s.next == null);
        const list = &s.overlay.?.sessions;
        try t.expectEqualStrings(c[0], list.query.text());
        try t.expectEqual(null, list.index.chosen());
        for (list.index.entries) |e| if (std.mem.eql(u8, e.id, c[0])) try t.expectEqual(c[1], e.state);
        try t.expect(std.mem.find(u8, s.view.feedback.items, c[2]) != null);
        try t.expect(list.index.every);
    }
}

test "/resume: Ctrl+R renames under the journal lock; Ctrl+A lists every project and resumes one in its launch directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(t.allocator);
    (try tmp.dir.createDirPathOpen(t.io, "work", .{})).close(t.io);
    const work = try tmp.dir.realPathFileAlloc(t.io, "work", a);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(work, &digest, .{});
    const key = std.fmt.bytesToHex(digest, .lower);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    const near = try tmp.dir.createDirPathOpen(t.io, "sessions/near", .{});
    defer near.close(t.io);
    const far = try tmp.dir.createDirPathOpen(t.io, try a.print("{s}/far", .{&key}), .{});
    defer far.close(t.io);
    var opts = edit_opts;
    opts.session_id = "far";
    var other = try rt.init(t.allocator, t.io, far, &env, work, opts, false, .{});
    other.deinit();
    opts.session_id = "near";
    var done = try rt.init(t.allocator, t.io, near, &env, "/", opts, false, .{});
    done.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    // Named, so the picker lists it before its first message.
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    defer if (s.next) |id| s.a.free(id);
    defer if (s.next_project) |b| s.a.free(b);
    defer if (s.next_dir) |d| s.a.free(d);
    r.observer = s.observer();
    try s.decoder.feed(&s, "/resume\r");
    try t.expectEqual(2, s.overlay.?.sessions.index.entries.len);
    // Ctrl+R on `near`: written beside its journal, and shown in the list.
    try s.decoder.feed(&s, "\x12docs pass\r");
    try t.expectEqualStrings("docs pass", (try rt.inventory.readName(a, t.io, near)).?);
    try t.expectEqualStrings("docs pass", s.overlay.?.sessions.index.chosen().?.name.?);
    // Held by another Hanu since the list was read: refused and marked in use.
    {
        const taken = try near.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
        defer taken.close(t.io);
        try s.decoder.feed(&s, "\x12\x15x\r");
        try t.expect(std.mem.find(u8, s.view.feedback.items, "in use by another Hanu: not renamed") != null);
        try t.expectEqualStrings("docs pass", (try rt.inventory.readName(a, t.io, near)).?);
        try t.expectEqual(null, s.overlay.?.sessions.index.chosen());
    }
    // Ctrl+A: every project. The other project's session resumes in its own directory.
    try s.decoder.feed(&s, "\x01");
    const list = &s.overlay.?.sessions;
    try t.expectEqual(.projects, list.index.filter.range);
    try t.expectEqual(3, list.index.entries.len);
    try s.decoder.feed(&s, "far");
    try t.expectEqualStrings("far", list.index.chosen().?.id);
    try t.expectEqualStrings(work, list.index.chosen().?.elsewhere.?);
    try s.decoder.feed(&s, "\r");
    try t.expect(s.quitting);
    try t.expectEqualStrings("far", s.next.?);
    try t.expectEqualStrings(work, s.next_dir.?);
}

test "/rename names this session under the rule hanu -n applies; alone it shows the name" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.submit("/rename");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "No name"));
    try s.submit("/rename  billing split ");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("billing split", try tmp.dir.readFile(t.io, rt.inventory.name_file, &buf));
    try s.submit("/rename");
    try t.expectEqualStrings("name: billing split", s.view.hint.items);
    // A name never starts or ends with a space, as `hanu -n` requires.
    try s.submit("/rename \u{a0}padded");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Invalid name"));
    try s.submit("/rename tab\there");
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Invalid name"));
    try s.submit("/rename " ++ @as([65]u8, @splat('x')));
    try t.expect(std.mem.startsWith(u8, s.view.hint.items, "Invalid name"));
    try t.expectEqualStrings("billing split", try tmp.dir.readFile(t.io, rt.inventory.name_file, &buf));
}

test "slash popup: arrows select without history, Tab completes, Enter runs or accepts, Esc and /exit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", edit_opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    r.observer = s.observer();
    try s.editor.remember(s.a, "older");
    // ↑ wraps to the last command instead of recalling history; ↓ wraps back.
    try s.decoder.feed(&s, "/\x1b[A");
    try t.expectEqualStrings("/", s.editor.bytes.items);
    try t.expectEqualStrings("/exit", s.view.slash.selection("/").?.name);
    try s.decoder.feed(&s, "\x1b[B\x1b[B");
    try t.expectEqualStrings("/rewind", s.view.slash.selection("/").?.name);
    // Tab inserts the selection, and a space where an argument must follow.
    try s.decoder.feed(&s, "\t");
    try t.expectEqualStrings("/rewind", s.editor.bytes.items);
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/sk\t");
    try t.expectEqualStrings("/skill ", s.editor.bytes.items);
    try t.expect(!s.view.slash.active(s.editor.bytes.items, false));
    s.editor.clear(s.a);
    // Enter accepts a command that needs an argument and waits for it.
    try s.decoder.feed(&s, "/br\r");
    try t.expectEqualStrings("/branch ", s.editor.bytes.items);
    s.editor.clear(s.a);
    // Enter on a prefix runs the selected command; on an exact name it runs that.
    try s.decoder.feed(&s, "/he\r");
    try t.expect(s.overlay.? == .help and s.editor.bytes.items.len == 0);
    s.closeOverlay();
    try s.decoder.feed(&s, "/help\r");
    try t.expect(s.overlay.? == .help);
    s.closeOverlay();
    // While busy, Esc closes the popup and keeps the turn; the next Esc on the
    // unchanged draft reaches the editor and cancels.
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(&s, "/he\x1b");
    try s.decoder.expire(&s);
    try t.expect(r.queue.popCommandMatching(t.io, .all) == null);
    try t.expectEqualStrings("/he", s.editor.bytes.items);
    try t.expect(!s.view.slash.active("/he", false));
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    const ev = r.queue.popCommandMatching(t.io, .all) orelse return error.TestUnexpectedResult;
    defer ev.release(t.allocator);
    try t.expect(ev.data.command == .cancel);
    // Editing the draft opens it again; a command recalled from history does not.
    try s.decoder.feed(&s, "l");
    try t.expect(s.view.slash.active("/hel", false));
    s.worker = null;
    s.editor.clear(s.a);
    try s.editor.remember(s.a, "/pager");
    try s.decoder.feed(&s, "\x1b[A");
    try t.expectEqualStrings("/pager", s.editor.bytes.items);
    try t.expect(!s.view.slash.active("/pager", false));
    try s.decoder.feed(&s, "\x1b[A");
    try t.expect(!std.mem.eql(u8, "/pager", s.editor.bytes.items)); // ↑ kept browsing history
    s.editor.clear(s.a);
    try s.decoder.feed(&s, "/exit\r");
    try t.expect(s.quitting);
}

test "the slash popup opens upward on the composer rule, capped at rows - 6; the composer and footer stay put" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = testApp(undefined);
    defer s.view.deinit();
    defer s.editor.deinit(s.a);
    var screen = try v.Screen.init(a, .{ .cols = 72, .rows = 16, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = &screen, .width = 72, .height = 16, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try s.editor.set(s.a, "x");
    try s.view.render(a, win, &s.editor);
    const footer = try screenRow(a, win, 15);
    try s.editor.set(s.a, "/");
    try s.view.render(a, win, &s.editor);
    try t.expectEqualStrings(footer, try screenRow(a, win, 15));
    try t.expectEqualStrings("❯ /", try screenRow(a, win, 13));
    // Ten rows: the list fills rows 2..11 above the rule on row 12, starting at its first group.
    // The first row carries the keys flush right.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 2), "Session ") and std.mem.endsWith(u8, try screenRow(a, win, 2), "Esc close"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 3), "❯ /clear"));
    try t.expectEqual(s.view.palette().selection_bg, win.readCell(71, 3).?.style.bg);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 6), "  /resume"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "  /ack-effects"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 11), "Model & settings"));
    try t.expectEqual(2, s.view.live_top);
    // A narrower filter shrinks it to its rows.
    try s.editor.set(s.a, "/co");
    try s.view.render(a, win, &s.editor);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 7), "View "));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 8), "❯ /context"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 9), "  /compact"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "  /cost"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 11), "  /copy"));
    try t.expectEqual(7, s.view.live_top);
}

test "/resume: Ctrl+B takes the branch the launch directory is on now, not the one it was launched on" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    (try tmp.dir.createDirPathOpen(t.io, "work", .{})).close(t.io);
    const work = try tmp.dir.realPathFileAlloc(t.io, "work", a);
    const git = struct {
        fn run(al: A, dir: []const u8, e: *std.process.Environ.Map, argv: []const []const u8) !void {
            var full: std.ArrayList([]const u8) = .empty;
            try full.appendSlice(al, &.{ "git", "-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.org" });
            try full.appendSlice(al, argv);
            const result = try std.process.run(al, t.io, .{ .argv = full.items, .environ_map = e });
            try t.expect(result.term.success());
        }
    };
    try git.run(a, work, &env, &.{ "init", "-q", "-b", "main" });
    try git.run(a, work, &env, &.{ "commit", "-q", "--allow-empty", "-m", "initial" });
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, work, opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    // Launched on main; on topic now.
    try git.run(a, work, &env, &.{ "switch", "-q", "-c", "topic" });
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    s.launch_dir = work;
    r.observer = s.observer();
    try s.decoder.feed(&s, "/resume\r");
    try s.git_probe.await(t.io);
    try s.decoder.feed(&s, "\x02");
    const list = &s.overlay.?.sessions;
    try t.expectEqualStrings("topic", list.index.branch);
    try t.expect(list.index.filter.branch);
    // The recorded launch still says main.
    try t.expectEqualStrings("main", list.index.entries[0].git_branch);
    try t.expectEqual(0, list.index.visible.items.len);
}

test "/resume: closing the picker never waits for its Git probe, even one that ignores SIGTERM" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    (try tmp.dir.createDirPathOpen(t.io, "bin", .{})).close(t.io);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bin/git", .data = "#!/bin/sh\ntrap '' TERM\n/bin/sleep 4\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", try tmp.dir.realPathFileAlloc(t.io, "bin", a));
    const work = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, work, opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    s.launch_dir = work;
    r.observer = s.observer();
    const start = Io.Clock.awake.now(t.io).toMilliseconds();
    try s.decoder.feed(&s, "/resume\r");
    try s.decoder.feed(&s, "\x1b");
    try s.decoder.expire(&s);
    try t.expect(s.overlay == null);
    try s.decoder.feed(&s, "/resume\r");
    try t.expect(s.overlay.? == .sessions);
    try t.expect(Io.Clock.awake.now(t.io).toMilliseconds() - start < 1000);
}

test "/resume: a Ctrl-click that arrives after the preview closed copies a live link" {
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("SSH_CONNECTION", "remote");
    var engine: rt = undefined;
    engine.base = &env;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.stop();
    defer app.closeOverlay();
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, &out.writer);
    app.terminal = &vx;
    try vx.enterAltScreen(&out.writer);
    try vx.resize(a, &out.writer, .{ .rows = 12, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var frame = std.heap.ArenaAllocator.init(a);
    defer frame.deinit();
    const list = [_]Index.Session{ .{ .id = "me", .last_ms = 2 }, .{ .id = "other", .first = "links", .last_ms = 1 } };
    app.overlay = .{ .sessions = try Sessions.init(a, &list, .{ .current = "me", .now_ms = 2 }) };
    const picker = &app.overlay.?.sessions;
    _ = try picker.key(.{ .codepoint = v.Key.space }, false);
    const url = "https://example.test/docs";
    const tv = try app.previewView();
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = "see [docs](" ++ url ++ ")" } } }};
    try tv.replay(&.{&nodes[0]});
    try picker.showTranscript("", "other", tv, 40, "");
    try app.overlay.?.render(&app.view, frame.allocator(), w, app.view.palette());
    try vx.render(&out.writer);
    const at = for (0..w.height) |y| {
        const row: u16 = @intCast(y);
        const hit = for (0..w.width) |x| {
            if (std.mem.eql(u8, w.readCell(@intCast(x), row).?.link.uri, url)) break x;
        } else null;
        if (hit) |x| break .{ x, row };
    } else return error.LinkNotPainted;
    // Esc drops the preview; the click lands before the next frame.
    _ = try app.overlay.?.key(&app.view, .{ .codepoint = v.Key.escape }, false);
    var buf: [32]u8 = undefined;
    try app.decoder.feed(&app, try std.fmt.bufPrint(&buf, "\x1b[<16;{d};{d}M", .{ at[0] + 1, at[1] + 1 }));
    const record = try proto.clipboard(a, url);
    defer a.free(record);
    try t.expectEqualStrings(record, app.view.pending.items);
}

test "/resume: the preview names an image without reading it" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const path = try Io.Dir.path.join(a, &.{ dir, "pair.png" });
    defer a.free(path);
    var png = try v.zigimg.Image.create(a, 2, 2, .rgba32);
    defer png.deinit(a);
    var pixels: [8192]u8 = undefined;
    try png.writeToFilePath(a, t.io, path, &pixels, .{ .png = .{} });
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try app.previewView();
    defer {
        tv.deinit();
        a.destroy(tv);
    }
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const text = try ar.allocator().print("![shot]({s})", .{path});
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = text } } }};
    try tv.replay(&.{&nodes[0]});
    const screen = try ar.allocator().create(v.Screen);
    screen.* = try v.Screen.init(ar.allocator(), .{ .rows = 12, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = screen, .width = 60, .height = 12, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try tv.previewInto(ar.allocator(), win);
    var shown: std.ArrayList(u8) = .empty;
    for (screen.buf) |cell| try shown.appendSlice(ar.allocator(), cell.char.grapheme);
    try t.expect(std.mem.find(u8, shown.items, "shot") != null);
    try t.expect(std.mem.find(u8, shown.items, "2×2") == null);
}

test "/resume: a taller preview never leaves the scroll anchor past the new bottom" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try app.previewView();
    defer {
        tv.deinit();
        t.allocator.destroy(tv);
    }
    var text: std.ArrayList(u8) = .empty;
    for (0..40) |i| try text.print(a, "line {d}\n\n", .{i});
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = text.items } } }};
    try tv.replay(&.{&nodes[0]});
    var screens: [2]v.Window = undefined;
    for (&screens, [_]u16{ 10, 30 }) |*w, rows| {
        const screen = try a.create(v.Screen);
        screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = 40, .x_pixel = 0, .y_pixel = 0 });
        w.* = .{ .screen = screen, .width = 40, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    }
    try tv.previewInto(a, screens[0]);
    tv.scroll(-3);
    try tv.previewInto(a, screens[0]);
    const tall = screens[1];
    try tv.previewInto(a, tall);
    // The last line sits at the bottom, not above a run of blank rows.
    var last: ?usize = null;
    for (0..tall.height) |y| {
        var row: std.ArrayList(u8) = .empty;
        for (0..tall.width) |x| try row.appendSlice(a, tall.readCell(@intCast(x), @intCast(y)).?.char.grapheme);
        if (std.mem.find(u8, row.items, "line 39") != null) last = y;
    }
    try t.expect(last.? + 3 >= tall.height);
}

test "/resume: a transcript that fits the full width gets no scrollbar gutter" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var app = testApp(undefined);
    defer app.view.deinit();
    const tv = try app.previewView();
    defer {
        tv.deinit();
        t.allocator.destroy(tv);
    }
    // Each word fills a 20-column row and wraps one column narrower.
    const word = "aaaaaaaaaaaaaaaaaa";
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .model_turn = .{ .assistant_text = word ++ "\n\n" ++ word } } }};
    try tv.replay(&.{&nodes[0]});
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = 3, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    const win: v.Window = .{ .screen = screen, .width = 20, .height = 3, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    try tv.previewInto(a, win);
    var row: std.ArrayList(u8) = .empty;
    for (0..win.width) |x| try row.appendSlice(a, win.readCell(@intCast(x), 0).?.char.grapheme);
    try t.expect(std.mem.find(u8, row.items, word) != null);
}

/// Paint a frame of the main view under a session header, then one with
/// /resume open over two sessions.
fn panelFrame(a: A, vx: *v.Vaxis, out: *Io.Writer.Allocating, app: *App, rows: u16, cols: u16) !void {
    try app.region.start(vx, &out.writer, rows, cols, 0);
    try app.view.update(.{ .cwd = "/repo" });
    _ = try app.view.block(.header, "", false);
    try app.paint(a, &out.writer, rows, cols, null);
    const list = [_]Index.Session{ .{ .id = "me", .first = "this one", .last_ms = 2 }, .{ .id = "other", .first = "older work", .last_ms = 1 } };
    app.overlay = .{ .sessions = try Sessions.init(app.a, &list, .{ .current = "me", .now_ms = 2 }) };
    try app.paint(a, &out.writer, rows, cols, null);
}

test "/resume is a bottom panel on the primary screen: the header stays above its ▔ rule, closing gives the rows back" {
    const t = std.testing;
    for ([_]u16{ 120, 80, 40 }) |cols| for ([_]u16{ 24, 40 }) |rows| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        var out = Io.Writer.Allocating.init(a);
        var vx = try v.init(t.io, t.allocator, &env, .{});
        defer vx.deinit(t.allocator, &out.writer);
        var engine: rt = undefined;
        var app = testApp(&engine);
        defer app.view.deinit();
        defer app.region.deinit();
        defer app.closeOverlay();
        app.terminal = &vx;
        try panelFrame(a, &vx, &out, &app, rows, cols);
        const w = vx.window();
        try t.expect(!vx.state.alt_screen and !vx.state.mouse);
        try t.expectEqual(rows, w.height);
        // The header and its gap, then the panel to the bottom row. The
        // committed header is one line at 40 columns: rows are cols - 1 wide.
        const wide = cols > 40;
        const top: u16 = if (wide) 4 else 2;
        if (wide) {
            try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 0), "   Hanu"));
            try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 2), "/repo"));
        } else try t.expectEqualStrings(kit.glyph.assistant ++ " Hanu  m · low · /repo", try screenRow(a, w, 0));
        try t.expectEqualStrings("", try screenRow(a, w, top - 1));
        for (0..cols) |x| try t.expectEqualStrings(kit.glyph.edge, w.readCell(@intCast(x), top).?.char.grapheme);
        try t.expectEqualStrings("  Resume session", try screenRow(a, w, top + 1));
        try t.expectEqualStrings("  ⌕ type to search", try screenRow(a, w, top + 3));
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, rows - 1), "esc to close"));
        // As many entries as fit: both here.
        var found: usize = 0;
        for (0..rows) |y| {
            const row = try screenRow(a, w, @intCast(y));
            if (std.mem.endsWith(u8, row, "this one") or std.mem.endsWith(u8, row, "older work")) found += 1;
        }
        try t.expectEqual(2, found);
        try t.expect(w.screen.cursor_vis and w.screen.cursor.row == top + 3);
        // Esc: the composer and footer come back under the same header.
        const first = try screenRow(a, w, 0);
        app.closeOverlay();
        try app.paint(a, &out.writer, rows, cols, null);
        try t.expectEqualStrings(first, try screenRow(a, w, 0));
        try t.expect(std.mem.startsWith(u8, try screenRow(a, w, rows - 1), kit.glyph.assistant ++ " Hanu"));
    };
}

test "/resume on a short screen takes the whole screen; the preview still takes the alternate screen" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &env, .{});
    defer vx.deinit(t.allocator, &out.writer);
    var engine: rt = undefined;
    var app = testApp(&engine);
    defer app.view.deinit();
    defer app.region.deinit();
    defer app.stop();
    defer app.closeOverlay();
    app.terminal = &vx;
    try panelFrame(a, &vx, &out, &app, 14, 80);
    const w = vx.window();
    try t.expect(!vx.state.alt_screen);
    try t.expectEqualStrings(kit.glyph.edge, w.readCell(0, 0).?.char.grapheme);
    try t.expectEqualStrings("  Resume session", try screenRow(a, w, 1));
    _ = try app.overlay.?.sessions.key(.{ .codepoint = v.Key.space }, false);
    try app.paint(a, &out.writer, 14, 80, null);
    try t.expect(vx.state.alt_screen and vx.state.mouse);
    _ = try app.overlay.?.sessions.key(.{ .codepoint = v.Key.escape }, false);
    try app.paint(a, &out.writer, 14, 80, null);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse);
}

test "Session keeps separate usage rows for restored and newly published models" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var opts = edit_opts;
    opts.model = "first";
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        _ = try r.session.commit(try r.session.begin(a, .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 13 } } }}, 1);
    }
    opts.model = "second";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    s.view.model = opts.model;
    try s.view.restore(&r);
    const result = try r.session.commit(try r.session.begin(a, .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 26 } } }}, 2);
    try observe(&s, .{ .published = result.head });
    const rows = s.view.usage_rows.items;
    try t.expectEqual(2, rows.len);
    try t.expectEqualStrings("first", rows[0].model);
    try t.expectEqual(13, rows[0].cost);
    try t.expectEqualStrings("second", rows[1].model);
    try t.expectEqual(26, rows[1].cost);
}

test "/cost opens /usage as a bottom panel; Stats reads every project's sessions on a worker and counts a corrupt one" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(t.allocator);
    const now = Io.Clock.real.now(t.io).toMilliseconds();
    const Fixture = struct { path: []const u8, id: []const u8, model: []const u8, cost: ?u64 };
    for ([_]Fixture{
        .{ .path = "sessions/alpha/one", .id = "one", .model = "sol", .cost = 2_000_000 },
        .{ .path = "sessions/beta/two", .id = "two", .model = "sol", .cost = 1_000_000 },
        .{ .path = "sessions/beta/three", .id = "three", .model = "free", .cost = null },
    }) |f| {
        const dir = try tmp.dir.createDirPathOpen(t.io, f.path, .{});
        defer dir.close(t.io);
        var opts = edit_opts;
        opts.session_id = f.id;
        opts.model = f.model;
        var r = try rt.init(t.allocator, t.io, dir, &env, "/", opts, false, .{});
        defer r.deinit();
        _ = try r.session.commit(try r.session.begin(a, .human), &.{
            .{ .user_message = .{ .text = "go" } },
            .{ .model_turn = .{ .model = f.model, .assistant_text = "done", .usage = .{ .input = 1000, .cached = 400, .output = 100, .cost_microusd = f.cost } } },
        }, now - 1000);
    }
    const broken = try tmp.dir.createDirPathOpen(t.io, "sessions/beta/broken", .{});
    defer broken.close(t.io);
    try broken.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = "{not a record}\n" });
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.region.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.view.update(.{ .budget = (m.Budget{}).measured(.{ .input = 41_200, .cached = 30_500, .output = 3_100, .cost_microusd = 420_000 }) });
    try s.decoder.feed(&s, "/cost\r");
    try t.expect(s.overlay != null and s.overlay.? == .usage and s.panel() != null);
    try s.usage_load.await(t.io);
    const st = s.overlay.?.usage.stats.?;
    const all = st.summary(.all);
    try t.expectEqual(3, all.sessions);
    try t.expectEqual(1, st.unreadable);
    try t.expectEqual(3_000_000, all.totals.cost_microusd);
    try t.expectEqual(2, all.models.len);
    try t.expectEqual(2000, all.models[0].totals.input);

    var venv = std.process.Environ.Map.init(a);
    var out = Io.Writer.Allocating.init(a);
    var vx = try v.init(t.io, t.allocator, &venv, .{});
    defer vx.deinit(t.allocator, &out.writer);
    s.terminal = &vx;
    try s.region.start(&vx, &out.writer, 30, 120, 0);
    const Screen = struct {
        fn text(alloc: A, w: v.Window) ![]const u8 {
            var all_rows: std.ArrayList(u8) = .empty;
            for (0..w.height) |y| {
                try all_rows.appendSlice(alloc, try screenRow(alloc, w, @intCast(y)));
                try all_rows.append(alloc, '\n');
            }
            return all_rows.items;
        }
    };
    try s.paint(a, &out.writer, 30, 120, null);
    try t.expect(!vx.state.alt_screen and !vx.state.mouse);
    const session = try Screen.text(a, vx.window());
    try t.expect(std.mem.find(u8, session, kit.glyph.edge ++ kit.glyph.edge) != null);
    try t.expect(std.mem.find(u8, session, "  Session · Agents · Stats") != null);
    // The meter's own numbers.
    try t.expect(std.mem.find(u8, session, "cost $0.42 · cache hit 74% · 1 request") != null);
    try s.decoder.feed(&s, "\t\t");
    try s.agents_load.await(t.io);
    try s.paint(a, &out.writer, 30, 120, null);
    const stats = try Screen.text(a, vx.window());
    try t.expect(std.mem.find(u8, stats, "sessions 3 · active days 1 · total $3.00*") != null);
    try t.expect(std.mem.find(u8, stats, "* no price for free; set it in the model catalog") != null);
    try t.expect(std.mem.find(u8, stats, "1 session unreadable") != null);
    try t.expectEqual(overlays.Action.close, try s.overlay.?.key(&s.view, .{ .codepoint = v.Key.escape }, false));
}

test "/usage Stats counts a fork prefix once and reopens from the private disk cache" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const source = try tmp.dir.createDirPathOpen(t.io, "sessions/p/source", .{});
    defer source.close(t.io);
    const fork = try tmp.dir.createDirPathOpen(t.io, "sessions/p/fork", .{});
    defer fork.close(t.io);
    const cache = try tmp.dir.createDirPathOpen(t.io, "cache", .{ .permissions = .fromMode(0o700) });
    defer cache.close(t.io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.session_id = "source";
    {
        var parent = try rt.init(t.allocator, t.io, source, &env, "/", opts, false, .{});
        defer parent.deinit();
        _ = try parent.session.commit(try parent.session.begin(ar.allocator(), .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 13 } } }}, 1);
    }
    var failure: rt.ForkFailure = .{};
    try rt.fork(t.allocator, t.io, source, opts.session_id, fork, &failure);
    opts.session_id = "fork";
    var r = try rt.init(t.allocator, t.io, fork, &env, "/", opts, true, .{});
    defer r.deinit();
    _ = try r.session.commit(try r.session.begin(ar.allocator(), .human), &.{.{ .model_turn = .{ .model = opts.model, .usage = .{ .cost_microusd = 26 } } }}, 2);
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    s.cache_dir = cache;
    for ([_]usize{ 2, 0 }) |opens| {
        try s.decoder.feed(&s, "/usage\r");
        try s.usage_load.await(t.io);
        const st = s.overlay.?.usage.stats.?;
        const all = st.summary(.all);
        try t.expectEqual(0, st.unreadable);
        try t.expectEqual(2, all.sessions);
        try t.expectEqual(2, all.totals.requests);
        try t.expectEqual(39, all.totals.cost_microusd);
        try t.expectEqual(opens, st.reads.opens);
        try t.expectEqual(opens == 0, st.reads.bytes == 0);
        try s.decoder.feed(&s, "q");
    }
    try cache.access(t.io, "usage-stats-v1.json", .{});
}

test "closing /usage cancels and joins the Stats read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "/usage\r");
    // The read may already be done on a fast machine; closing must leave none running.
    try t.expect(s.overlay != null);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    // Joined: no read outlives the panel.
    try t.expect(s.usage_load.token.load(.acquire) == null);
}

test "/usage Agents reads this session's ledger on a worker; r reads again; closing cancels the read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    // A worker this run started, as its ledger report records it.
    try rt.ledger.write(t.io, r.ledger_path, .{ .schema = 1, .parent_run = &r.run_id, .child_run = "77c0a100000000000000000000000000", .session_id = "child", .launch_path = "/", .model = "gpt-6.2-sol", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 4, .input = 1, .cached = 0, .output = 1, .cost_microusd = 81_200, .estimated = false, .children_cost_microusd = 0 });
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "/usage\r");
    // The Session tab reads no ledger.
    try t.expect(s.agents_load.token.load(.acquire) == null);
    try s.decoder.feed(&s, "\t");
    try s.agents_load.await(t.io);
    const u = &s.overlay.?.usage;
    try t.expect(u.tab == .agents and u.agents != null);
    try t.expectEqual(1, u.agents.?.sum.entries.items.len);
    try t.expectEqual(@as(?u64, 81_200), u.agents.?.sum.own);
    // A second worker appears; `r` reads the ledger again. The read may finish
    // before the next line runs, so wait for it instead of checking the token.
    try rt.ledger.write(t.io, r.ledger_path, .{ .schema = 1, .parent_run = &r.run_id, .child_run = "77c0a200000000000000000000000000", .session_id = "child2", .launch_path = "/", .model = "gpt-6.2-sol", .effort = "high", .started_ms = 3, .updated_ms = 4, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 1, .cost_microusd = 1_000, .estimated = false, .children_cost_microusd = 0 });
    try s.decoder.feed(&s, "r");
    try s.agents_load.await(t.io);
    try t.expectEqual(2, s.overlay.?.usage.agents.?.sum.entries.items.len);
    try s.decoder.feed(&s, "q");
    try t.expect(s.overlay == null);
    // Joined: no read outlives the panel.
    try t.expect(s.agents_load.token.load(.acquire) == null);
}

test "an inspect report that replaces /usage cancels and joins its readers first" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "/usage\r\t");
    // The readers scan an empty sessions root and may already be done here, so
    // only the panel is a precondition; the replacement must leave none running.
    try t.expect(s.overlay != null and s.overlay.? == .usage);
    // /context submitted during a turn answers while the panel is open.
    try observe(&s, .{ .inspect = .context });
    try t.expect(s.overlay != null and s.overlay.? == .context);
    try t.expect(s.usage_load.token.load(.acquire) == null and s.agents_load.token.load(.acquire) == null);
}

test "an Agents refresh asked before an inspect report replaced /usage starts no reader" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "/usage\r");
    try observe(&s, .{ .inspect = .context });
    // The key that asked for the refresh was read before the report landed.
    s.readAgents();
    try t.expect(s.overlay.? == .context and s.agents_load.token.load(.acquire) == null);
}

test "an inspect report that fails to build leaves /usage and its reads running" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/alpha/cur", .{});
    defer cur.close(t.io);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    r.observer = s.observer();
    try s.decoder.feed(&s, "/usage\r");
    // /context cannot be built: the head names no node.
    const head = r.session.meta.head;
    r.session.meta.head = @fromBackingInt(999);
    const failed = observe(&s, .{ .inspect = .context });
    r.session.meta.head = head;
    try t.expectError(error.InvalidNode, failed);
    // The read may already be done; that it still delivers its stats shows nothing cancelled it.
    try t.expect(s.overlay.? == .usage);
    try s.usage_load.await(t.io);
    try t.expect(s.overlay.?.usage.stats != null);
}

test "an inspect report wakes the loop so the new overlay paints at once" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var s = testApp(&r);
    defer s.view.deinit();
    defer s.closeOverlay();
    s.wake_fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (s.wake_fds) |fd| Io.Threaded.closeFd(fd);
    var poll = [_]posix.pollfd{.{ .fd = s.wake_fds[0], .events = posix.POLL.IN }};
    for ([_]@FieldType(rt.Report, "inspect"){ .context, .tree }) |kind| {
        try observe(&s, .{ .inspect = kind });
        try t.expect(s.overlay != null);
        try t.expectEqual(1, try posix.poll(&poll, 0));
        try s.drainWake(poll[0].revents);
    }
}

test "todo resets on /clear at head == .root and on cross-lineage navigation, and readTodo reads outside view.mutex" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = edit_opts;
    opts.interactive = true;
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var app = testApp(&r);
    defer app.view.deinit();
    defer app.stop();
    defer app.closeOverlay();
    r.observer = app.observer();
    try app.view.restore(&r);
    app.view.session_dir = r.session.dir;

    // At head == .root (0 turns): write working/todo.md -> readTodo -> /clear removes disk file AND clears view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] step one\n- [ ] step two\n" });
    try app.readTodo();
    try t.expectEqual(@as(usize, 2), app.view.todo.items.items.len);
    try t.expect(app.view.sameLineage(&r));
    try app.submit("/clear");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // Same-lineage /rewind to current head also removes working/todo.md and clears view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] rewind root\n" });
    try app.readTodo();
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);
    try app.submit("/rewind root");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // /cancel preserves working/todo.md and view.todo.
    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [>] keep on cancel\n" });
    try app.readTodo();
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);
    try app.submit("/cancel");
    _ = try r.session.working.statFile(t.io, rt.todo_file, .{});
    try t.expectEqual(@as(usize, 1), app.view.todo.items.items.len);

    // Cross-lineage /branch and /rewind remove working/todo.md and clear view.todo.
    const g = try r.session.begin(ar.allocator(), .human);
    defer r.session.releaseGuard(g);
    const committed = try r.session.commit(g, &.{ .{ .user_message = .{ .text = "hi" } }, .{ .model_turn = .{} } }, 1);
    app.view.head = committed.head;
    try app.submit("/branch alt root");
    try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, rt.todo_file, .{}));
    try t.expectEqual(@as(usize, 0), app.view.todo.items.items.len);

    // observe(.tool_summary) runs readTodo() disk I/O outside view.mutex and updates view.todo.
    const LockProbe = struct {
        var target: *App = undefined;
        var saw_unlocked = false;
        var base_stat: @FieldType(Io.VTable, "fileStat") = undefined;

        fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            if (target.view.mutex.tryLock()) {
                saw_unlocked = true;
                target.view.mutex.unlock(t.io);
            }
            return base_stat(userdata, file);
        }
    };
    LockProbe.target = &app;
    LockProbe.saw_unlocked = false;
    LockProbe.base_stat = t.io.vtable.fileStat;
    var probe_vtable = t.io.vtable.*;
    probe_vtable.fileStat = LockProbe.fileStat;
    const saved_io = r.io;
    r.io.vtable = &probe_vtable;
    defer r.io = saved_io;

    try r.session.working.writeFile(t.io, .{ .sub_path = rt.todo_file, .data = "- [x] done\n- [>] next\n" });
    try observe(&app, .{ .tool_call = .{ .call_id = "c1", .args = .{ .command = "true" } } });
    try observe(&app, .{ .tool_summary = .{
        .id = "c1",
        .output = "",
        .code = 0,
        .failed = false,
        .bytes = 0,
        .ms = 1,
    } });
    try t.expect(LockProbe.saw_unlocked);
    try t.expectEqual(@as(usize, 2), app.view.todo.items.items.len);
}

test "/resume preview, choose and rename reject a symlinked project directory under sessions root" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const cur = try tmp.dir.createDirPathOpen(t.io, "sessions/projA/cur", .{});
    defer cur.close(t.io);
    const target_sess = try tmp.dir.createDirPathOpen(t.io, "outside/ext1", .{});
    defer target_sess.close(t.io);
    var opts = edit_opts;
    opts.session_id = "ext1";
    var ext_rt = try rt.init(t.allocator, t.io, target_sess, &env, "/", opts, false, .{});
    ext_rt.deinit();
    opts.session_id = "cur";
    var r = try rt.init(t.allocator, t.io, cur, &env, "/", opts, false, .{});
    defer r.deinit();
    try rt.inventory.writeName(t.io, cur, "here");
    const sessions_root = try tmp.dir.openDir(t.io, "sessions", .{ .iterate = true });
    defer sessions_root.close(t.io);
    const outside_abs = try tmp.dir.realPathFileAlloc(t.io, "outside", a);
    try sessions_root.symLink(t.io, outside_abs, "proj_link", .{ .is_directory = true });

    var s = testApp(&r);
    defer s.view.deinit();
    defer s.stop();
    defer s.closeOverlay();
    defer if (s.next) |id| s.a.free(id);
    defer if (s.next_project) |b| s.a.free(b);
    defer if (s.next_dir) |d| s.a.free(d);
    r.observer = s.observer();
    try s.decoder.feed(&s, "/resume\r");

    const link_pick: Sessions.Pick = .{ .id = "ext1", .project = "proj_link", .head = 0 };
    if (s.readPreview(a, link_pick, 0)) |_| return error.TestUnexpectedResult else |err| try t.expect(err == error.NotDir or err == error.SymLinkLoop);

    try s.choose(link_pick);
    try t.expect(!s.quitting and s.next == null);

    try s.renameSession(link_pick, "hijacked");
    try t.expectError(error.FileNotFound, target_sess.statFile(t.io, rt.inventory.name_file, .{}));
}
