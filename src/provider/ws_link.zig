//! The reader is also the only writer. TLS 1.3 KeyUpdate can mutate both
//! directions while reading. Do not run a second TLS writer concurrently with it.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const A = std.mem.Allocator;
const Opened = @import("http.zig").Opened;
const Exchange = @import("exchange.zig");
const Ticket = Exchange.Ticket;
const seg = @import("segment.zig");
const ws = @import("wire_ws.zig");

pub const Link = struct {
    opened: *Opened,
    a: A,
    io: Io,
    group: Io.Group = .init,
    lock: Io.Mutex = .init,
    failed: ?seg.Failure = null,
    active: ?*Exchange = null,
    pending: ?struct { t: Ticket, body: []const u8 } = null,
    stopping: std.atomic.Value(bool) = .init(false),
    wake_fds: [2]posix.fd_t,

    pub fn start(opened: *Opened, a: A, io: Io) !*Link {
        errdefer opened.close(a);
        const l = try a.create(Link);
        errdefer a.destroy(l);
        const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch return error.NoWakeDescriptor;
        errdefer for (fds) |fd| Io.Threaded.closeFd(fd);
        l.* = .{ .io = io, .a = a, .opened = opened, .wake_fds = fds };
        try l.group.concurrent(io, receive, .{l});
        return l;
    }

    fn signal(l: *Link) void {
        while (true) switch (posix.errno(posix.system.write(l.wake_fds[1], "\x01", 1))) {
            .SUCCESS, .AGAIN => return,
            .INTR => continue,
            else => unreachable,
        };
    }

    pub fn close(l: *Link) void {
        l.stopping.store(true, .release);
        l.signal();
        l.group.cancel(l.io);
        for (l.wake_fds) |fd| Io.Threaded.closeFd(fd);
        l.opened.close(l.a);
        l.a.destroy(l);
    }

    pub fn isBroken(l: *Link) bool {
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        return l.failed != null;
    }

    pub fn exchange(l: *Link, x: *Exchange, t: Ticket, body: []const u8) !void {
        l.lock.lockUncancelable(l.io);
        if (l.failed) |f| {
            l.lock.unlock(l.io);
            x.fail(f);
            return;
        }
        std.debug.assert(l.active == null);
        var ticket = t;
        ticket.exchange = x;
        x.uploading();
        l.active = x;
        l.pending = .{ .t = ticket, .body = body };
        l.lock.unlock(l.io);
        l.signal();
        defer {
            l.lock.lockUncancelable(l.io);
            l.active = null;
            l.pending = null;
            l.lock.unlock(l.io);
        }
        // On timeout/cancel, attempt resets the link (joining its sole owner)
        // before inspecting the partial stream or releasing the borrowed body.
        try x.deadline.wait();
    }

    fn broken(l: *Link, why: seg.Failure) void {
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        l.failed = why;
        // A response.created frame counts as data even before the first content delta.
        l.failed.?.empty_ws = if (l.active) |x| x.stream.responses.bytes == 0 else true;
        if (l.active) |x| if (x.result == null) {
            x.fail(l.failed.?);
            x.deadline.finish();
        };
    }

    fn control(l: *Link, op: u4, p: []const u8) !void {
        const conn = l.opened.req.connection.?;
        try ws.write(l.io, conn.writer(), op, p, null);
        try conn.flush();
    }

    const Duplex = struct {
        l: *Link,
        ping_at: i64,
        reader: Io.Reader,
        err: ?anyerror = null,

        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const d: *Duplex = @fieldParentPtr("reader", r);
            return d.pump(w, limit) catch |err| {
                d.err = err;
                return switch (err) {
                    error.EndOfStream => error.EndOfStream,
                    // A failed socket write is a failure of this duplex reader, not of w.
                    else => error.ReadFailed,
                };
            };
        }

        fn pump(d: *Duplex, w: *Io.Writer, limit: Io.Limit) !usize {
            const l = d.l;
            const conn = l.opened.req.connection.?;
            const src = conn.reader();
            while (!l.stopping.load(.acquire)) {
                l.lock.lockUncancelable(l.io);
                const pending = l.pending;
                l.pending = null;
                l.lock.unlock(l.io);
                if (pending) |req| {
                    try req.t.create(l.io, conn.writer(), req.body);
                    try conn.flush();
                    req.t.exchange.?.sent(req.t);
                }
                const now = Io.Clock.awake.now(l.io).toMilliseconds();
                if (now >= d.ping_at) {
                    try l.control(9, "");
                    d.ping_at = now + 25000;
                }
                if (src.bufferedLen() != 0 or conn.stream_reader.interface.bufferedLen() != 0) return src.stream(w, limit); // including header read-ahead
                var fds = [_]posix.pollfd{ .{ .fd = conn.stream_reader.stream.socket.handle, .events = posix.POLL.IN }, .{ .fd = l.wake_fds[0], .events = posix.POLL.IN } };
                _ = try posix.poll(&fds, @intCast(d.ping_at - now));
                if (fds[1].revents != 0) {
                    if (fds[1].revents != posix.POLL.IN) return error.WakeClosed;
                    var buf: [256]u8 = undefined;
                    while (posix.read(l.wake_fds[0], &buf)) |n| {
                        if (n == 0) return error.WakeClosed;
                    } else |err| if (err != error.WouldBlock) return err;
                    continue; // Recheck stopping and pending after draining coalesced wakes.
                }
                if (fds[0].revents != 0) return src.stream(w, limit);
            }
            return error.Canceled;
        }
    };

    fn receive(l: *Link) Io.Cancelable!void {
        var frames: ws.Frames = .{};
        defer frames.deinit(l.a);
        var buf: [8192]u8 = undefined;
        var d: Duplex = .{
            .l = l,
            .ping_at = Io.Clock.awake.now(l.io).toMilliseconds() + 25000,
            .reader = .{
                .buffer = &buf,
                .vtable = &.{ .stream = Duplex.stream },
                .seek = 0,
                .end = 0,
            },
        };
        while (!l.stopping.load(.acquire)) {
            d.err = null;
            const f = frames.next(l.a, &d.reader) catch |err| {
                l.broken(seg.readFailure(d.err orelse err, ws.limit));
                return;
            };
            switch (f) {
                .pong => {},
                .ping => |p| {
                    l.lock.lockUncancelable(l.io);
                    if (l.active) |x| {
                        if (x.result == null and x.phase == .sent) x.deadline.beat();
                    }
                    l.lock.unlock(l.io);
                    l.control(10, p) catch |err| {
                        l.broken(seg.classify(err, false));
                        return;
                    };
                },
                .close => |p| {
                    l.control(8, p) catch {};
                    l.broken(.{ .kind = .closed, .close_code = if (p.len < 2) 1001 else std.mem.readInt(u16, p[0..2], .big) });
                    return;
                },
                .text => |p| {
                    try l.lock.lock(l.io);
                    defer l.lock.unlock(l.io);
                    const x = l.active orelse {
                        // Unsolicited text on an idle socket retires this link as a retryable drop
                        // rather than poisoning the next turn before any byte is sent.
                        l.failed = .{ .kind = .drop, .empty_ws = true };
                        return;
                    };
                    if (x.result != null) {
                        l.failed = .{ .kind = .drop, .empty_ws = true };
                        return;
                    }
                    x.feedResponses(p) catch |err| {
                        x.fail(seg.protocolFailure("responses", err, Exchange.peekType(p), x.secrets(), ws.limit));
                    };
                    if (x.result != null) x.deadline.finish();
                },
            }
        }
    }
};
