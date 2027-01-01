const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const Heartbeat = @This();

ms: ?u64 = null,
fd: ?posix.fd_t = null,
last_write_ms: std.atomic.Value(i64) = .init(0),
phase: enum { model, tool, retry_wait, settling } = .model,
phase_ms: i64 = 0,
tool_id: [64]u8 = undefined,
tool_len: usize = 0,

pub fn wrote(h: *Heartbeat, io: Io) void {
    if (h.ms != null) h.last_write_ms.store(Io.Clock.awake.now(io).toMilliseconds(), .monotonic);
}

/// Write a line of at most PIPE_BUF bytes past the buffer of `w`, once and only
/// if `fd` is writable now. The caller holds the stream lock.
pub fn writeNow(fd: posix.fd_t, w: *const Io.Writer, line: []const u8) bool {
    if (w.end != 0) return false;
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT }};
    if ((posix.poll(&fds, 0) catch return false) == 0 or fds[0].revents != posix.POLL.OUT) return false;
    return posix.system.write(fd, line.ptr, line.len) == line.len;
}

pub fn observe(h: *Heartbeat, io: Io, e: rt.Report) void {
    if (h.ms == null) return;
    const phase: @TypeOf(h.phase) = switch (e) {
        .connecting => .model,
        .tool_started => |id| blk: {
            h.tool_len = m.utf8PrefixEnd(id, h.tool_id.len);
            @memcpy(h.tool_id[0..h.tool_len], id[0..h.tool_len]);
            break :blk .tool;
        },
        .retrying => .retry_wait,
        .tool_finished, .answer, .interrupted, .turn_incomplete => .settling,
        else => h.phase,
    };
    if (phase != h.phase or e == .tool_started) h.phase_ms = Io.Clock.awake.now(io).toMilliseconds();
    h.phase = phase;
}

// Bind the worker to its turn owner without importing the controller here.
pub fn Ticker(comptime Controller: type) type {
    return struct {
        pub fn start(c: *Controller, started: i64) ?Io.Future(void) {
            const v = c.v;
            const h = &v.heartbeat;
            const ms = h.ms orelse return null;
            const fd = h.fd orelse return null;
            v.stream_lock.lockUncancelable(v.io);
            h.phase = .model;
            h.phase_ms = started;
            h.wrote(v.io);
            v.stream_lock.unlock(v.io);
            return v.io.concurrent(run, .{ c, fd, c.turn_id + 1, ms, started }) catch null;
        }

        fn run(c: *Controller, fd: posix.fd_t, id: u64, ms: u64, started: i64) void {
            const v = c.v;
            const h = &v.heartbeat;
            var last = h.last_write_ms.load(.monotonic);
            while (true) {
                const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds((@as(i96, last) + ms) * std.time.ns_per_ms) };
                until.wait(v.io) catch return;
                const now = Io.Clock.awake.now(v.io).toMilliseconds();
                _ = beat(c, fd, id, ms, now, started);
                last = h.last_write_ms.load(.monotonic);
                if (now - last >= ms) last = now;
            }
        }

        pub fn beat(c: *Controller, fd: posix.fd_t, id: u64, ms: u64, now: i64, started: i64) bool {
            const v = c.v;
            {
                if (!v.turn_lock.tryLock()) return false;
                defer v.turn_lock.unlock(v.io);
                if (!c.active or c.finishing or c.turn_id + 1 != id) return false;
            }
            if (!v.stream_lock.tryLock()) return false;
            defer v.stream_lock.unlock(v.io);
            const h = &v.heartbeat;
            const quiet = now - h.last_write_ms.load(.monotonic);
            if (quiet < ms) return false;
            // Stay below PIPE_BUF without changing the shared descriptor's flags.
            var buf: [256]u8 = undefined;
            var phase: [24]u8 = undefined;
            var silence: [24]u8 = undefined;
            const age = now - h.phase_ms;
            if (age < 0) return false; // a report arrived between wake and tryLock
            const line = if (v.json) std.fmt.bufPrint(&buf, "{f}\n", .{std.json.fmt(.{ .heartbeat = .{
                .turn = id,
                .phase = h.phase,
                .call_id = if (h.phase == .tool) h.tool_id[0..h.tool_len] else null,
                .phase_ms = age,
                .quiet_ms = quiet,
                .elapsed_ms = now - started,
            } }, .{})}) catch return false else std.fmt.bufPrint(&buf, "[heartbeat] {t} {s} · quiet {s} · turn {d}\n", .{
                h.phase, m.feedback.duration(&phase, @intCast(age)), m.feedback.duration(&silence, @intCast(quiet)), id,
            }) catch return false;
            if (!writeNow(fd, if (v.json) v.out else v.err, line)) return false;
            h.last_write_ms.store(now, .monotonic);
            return true;
        }
    };
}
