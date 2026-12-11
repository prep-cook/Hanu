//! One owner issues model requests. The link's reader and serialized writer outlive Bash calls.
const std = @import("std");
const m = @import("hanu_model");
const Io = std.Io;
const A = std.mem.Allocator;
const Client = std.http.Client;
const codec = @import("codec.zig");
const seg = @import("segment.zig");
const ws = @import("wire_ws.zig");
const sse = @import("wire_sse.zig");
pub const Fence = struct {
    serial: std.atomic.Value(u64) = .init(0),
    pub fn invalidate(f: *Fence) void {
        _ = f.serial.fetchAdd(1, .acq_rel);
    }
    pub fn issue(f: *Fence) Ticket {
        return .{ .source = f, .generation = f.serial.fetchAdd(1, .acq_rel) + 1 };
    }
};
pub const Ticket = struct {
    source: *Fence,
    generation: u64,
    pub fn check(t: Ticket) !void {
        if (t.source.serial.load(.acquire) != t.generation) return error.Canceled;
    }
    pub fn wait(t: Ticket, io: Io, ms: u32) !Ticket {
        try io.sleep(.fromMilliseconds(ms), .awake);
        return t;
    }
    pub fn create(t: Ticket, io: Io, w: *Io.Writer, body: []const u8) !void {
        try t.check();
        try ws.write(io, w, 1, body);
    }
};
pub const Observer = struct {
    ptr: ?*anyopaque = null,
    notify: ?*const fn (*anyopaque, codec.Notice) void = null,
    fn emit(o: Observer, n: codec.Notice) void {
        if (o.notify) |cb| cb(o.ptr.?, n);
    }
};
pub const Outcome = union(enum) { complete: codec.Complete, failed: struct { why: seg.Failure, partial: m.ModelTurn } };
const Exchange = struct {
    stream: codec.Stream,
    obs: Observer,
    done: Io.Event = .unset,
    result: ?Outcome = null,
    fn fail(x: *Exchange, f: seg.Failure) void {
        var why = f;
        why.partial = x.stream.seen;
        x.result = .{ .failed = .{ .why = why, .partial = x.stream.partial() } };
    }
    fn feed(x: *Exchange, raw: []const u8) !void {
        switch (try x.stream.feed(raw)) {
            .none => {},
            .notice => |n| x.obs.emit(n),
            .completed => |v| x.result = .{ .complete = v },
            .incomplete => x.fail(.{ .kind = .incomplete }),
            .failed => |c| x.fail(.{ .kind = .remote, .code = c }),
        }
    }
};
pub const Options = struct { url: []const u8, key: []const u8, headers: []const std.http.Header = &.{}, mode: seg.Mode = .auto, policy: seg.Policy = .{}, soft_s: u32 = 2700, idle_s: u32 = 480 };
pub fn validateHeader(h: std.http.Header) !void {
    if (h.name.len == 0) return error.InvalidHeader;
    for (h.name) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return error.InvalidHeader;
    for (h.value) |b| if (b < 32 or b == 127) return error.InvalidHeader;
    for ([_][]const u8{ "host", "authorization", "content-length", "transfer-encoding", "connection", "upgrade", "accept", "accept-encoding", "content-type" }) |k| if (std.ascii.eqlIgnoreCase(k, h.name)) return error.ReservedHeader;
    if (std.ascii.startsWithIgnoreCase(h.name, "sec-websocket-")) return error.ReservedHeader;
}
const Opened = struct {
    arena: std.heap.ArenaAllocator,
    req: Client.Request,
    head: Client.Response.Head,
    fn close(o: *Opened, a: A) void {
        o.req.connection.?.closing = true;
        o.req.deinit();
        o.arena.deinit();
        a.destroy(o);
    }
};
const OpenResult = union(enum) { ok: *Opened, failed: seg.Failure };
fn classify(err: anyerror, handshake: bool) seg.Failure {
    return .{ .kind = switch (err) {
        error.Canceled => .canceled,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .tls,
        error.EndOfStream, error.ReadFailed, error.WriteFailed, error.ConnectionResetByPeer, error.ConnectionRefused, error.ConnectionTimedOut, error.Timeout, error.HostLacksNetworkAddresses, error.NetworkUnreachable, error.UnknownHostName => .drop,
        else => .protocol,
    }, .handshake = handshake };
}
pub const Session = struct {
    client: Client,
    opts: Options,
    link: ?*Link = null,
    previous: ?[]u8 = null,
    clock: seg.Link,
    preferred: codec.Wire,
    pub fn init(a: A, io: Io, opts: Options) !Session {
        try opts.policy.validate();
        for (opts.headers) |h| try validateHeader(h);
        for (opts.key) |b| if (b < 33 or b >= 127) return error.InvalidCredential;
        return .{ .opts = opts, .client = .{ .io = io, .allocator = a }, .clock = .{ .soft_s = opts.soft_s, .idle_s = opts.idle_s }, .preferred = if (opts.mode == .sse) .sse else .ws };
    }
    pub fn reset(s: *Session) void {
        if (s.link) |l| l.close();
        s.link = null;
        if (s.previous) |id| s.client.allocator.free(id);
        s.previous = null;
        s.clock.opened_ms = null;
    }
    pub fn deinit(s: *Session) void {
        s.reset();
        s.client.deinit();
    }
    pub fn budget(s: *Session, user: bool) seg.Budget {
        if (s.clock.roll(Io.Clock.awake.now(s.client.io).toMilliseconds(), if (user) .user else .tools)) s.reset();
        var b = seg.Budget.init(s.opts.mode);
        b.wire = s.preferred;
        return b;
    }
    pub fn afterFailure(s: *Session, b: *seg.Budget, f: seg.Failure, effect: bool) seg.Decision {
        var rnd: [4]u8 = undefined;
        s.client.io.random(&rnd);
        const d = b.failed(s.opts.policy, f, effect, std.mem.readInt(u32, &rnd, .little));
        s.reset();
        s.preferred = b.wire;
        return d;
    }
    fn openOne(s: *Session, wire: codec.Wire, body: []const u8, t: Ticket) !OpenResult {
        const a = s.client.allocator;
        const io = s.client.io;
        const o = try a.create(Opened);
        var moved = false;
        defer if (!moved) a.destroy(o);
        o.arena = .init(a);
        defer if (!moved) o.arena.deinit();
        const tmp = o.arena.allocator();
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.appendSlice(tmp, s.opts.headers);
        var nonce: [16]u8 = undefined;
        var enc: [24]u8 = undefined;
        const is_ws = wire == .ws;
        const key = if (is_ws) k: {
            try io.randomSecure(&nonce);
            break :k try tmp.dupe(u8, std.base64.standard.Encoder.encode(&enc, &nonce));
        } else "";
        if (is_ws) try headers.appendSlice(tmp, &.{ .{ .name = "Upgrade", .value = "websocket" }, .{ .name = "Sec-WebSocket-Version", .value = "13" }, .{ .name = "Sec-WebSocket-Key", .value = key } }) else try headers.append(tmp, .{ .name = "Accept", .value = "text/event-stream" });
        o.req = try s.client.request(if (is_ws) .GET else .POST, try std.Uri.parse(s.opts.url), .{ .keep_alive = false, .redirect_behavior = .unhandled, .headers = .{ .authorization = .{ .override = try tmp.print("Bearer {s}", .{s.opts.key}) }, .connection = .{ .override = if (is_ws) "Upgrade" else "close" }, .content_type = if (is_ws) .omit else .{ .override = "application/json" }, .accept_encoding = .{ .override = "identity" } }, .extra_headers = headers.items });
        defer if (!moved) {
            o.req.connection.?.closing = true;
            o.req.deinit();
        };
        if (is_ws) try o.req.sendBodiless() else {
            try t.check();
            try o.req.sendBodyComplete(@constCast(body));
        }
        var resp = try o.req.receiveHead(&.{});
        o.head = resp.head;
        const expected: std.http.Status = if (is_ws) .switching_protocols else .ok;
        if (o.head.status != expected) {
            var why: seg.Failure = .{ .kind = .http, .status = @backingInt(o.head.status), .handshake = is_ws };
            var it = o.head.iterateHeaders();
            while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "Retry-After")) {
                why.retry_after = seg.retryAfter(h.value, @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000), s.opts.policy.max_delay_ms);
            };
            var buf: [2048]u8 = undefined;
            const error_body = resp.reader(&buf).allocRemaining(tmp, .limited(65536)) catch "";
            why.code = codec.httpError(tmp, error_body);
            return .{ .failed = why };
        }
        if (is_ws) try ws.checkUpgrade(o.head, key) else {
            var parts = std.mem.splitScalar(u8, o.head.content_type orelse return error.NotEventStream, ';');
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parts.first(), " \t"), "text/event-stream") or o.head.content_encoding != .identity) return error.NotEventStream;
        }
        moved = true;
        return .{ .ok = o };
    }
    fn open(s: *Session, wire: codec.Wire, body: []const u8, t: Ticket) !OpenResult {
        const io = s.client.io;
        const Race = union(enum) { open: anyerror!OpenResult, deadline: Io.Cancelable!void };
        var slots: [2]Race = undefined;
        var race = Io.Select(Race).init(io, &slots);
        defer while (race.cancel()) |loser| {
            if (loser == .open) {
                if (loser.open) |v| {
                    if (v == .ok) v.ok.close(s.client.allocator);
                } else |_| {}
            }
        };
        try race.concurrent(.open, openOne, .{ s, wire, body, t });
        try race.concurrent(.deadline, Io.sleep, .{ io, .fromSeconds(20), .awake });
        switch (try race.await()) {
            .open => |v| return v,
            .deadline => |v| {
                try v;
                return error.Timeout;
            },
        }
    }
    pub fn attempt(s: *Session, arena: A, wire: codec.Wire, in: codec.Input, t: Ticket, obs: Observer) !Outcome {
        var x: Exchange = .{ .stream = .{ .arena = arena, .store = in.store }, .obs = obs };
        const body = try codec.encode(arena, wire, in, if (wire == .ws) s.previous else null);
        const io = s.client.io;
        if (wire == .sse or s.link == null) {
            const res = s.open(wire, body, t) catch |err| {
                x.fail(classify(err, wire == .ws));
                return x.result.?;
            };
            switch (res) {
                .failed => |f| {
                    x.fail(f);
                    return x.result.?;
                },
                .ok => |opened| if (wire == .ws) {
                    s.link = try Link.start(opened, s.client.allocator, io);
                    s.clock.opened_ms = Io.Clock.awake.now(io).toMilliseconds();
                } else {
                    defer opened.close(s.client.allocator);
                    var resp: Client.Response = .{ .request = &opened.req, .head = opened.head };
                    var buf: [8192]u8 = undefined;
                    const r = resp.reader(&buf);
                    var frames: sse.Frames = .{};
                    defer frames.deinit(s.client.allocator);
                    while (x.result == null) {
                        const msg = frames.next(s.client.allocator, r) catch |err| {
                            x.fail(classify(if (err == error.IncompleteResponse) error.EndOfStream else err, false));
                            break;
                        };
                        x.feed(msg) catch {
                            x.fail(.{ .kind = .protocol });
                        };
                    }
                },
            }
        }
        if (wire == .ws) {
            s.link.?.exchange(&x, t, body) catch |err| {
                x.fail(classify(err, false));
            };
        }
        const result = x.result orelse return error.MissingTerminal;
        if (result == .complete) {
            s.clock.last_ms = Io.Clock.awake.now(io).toMilliseconds();
            const id = if (wire == .ws and x.stream.id != null) try s.client.allocator.dupe(u8, x.stream.id.?) else null;
            if (s.previous) |old| s.client.allocator.free(old);
            s.previous = id;
        }
        return result;
    }
};
const Link = struct {
    opened: *Opened,
    a: A,
    io: Io,
    group: Io.Group = .init,
    active: ?*Exchange = null,
    failed: ?seg.Failure = null,
    lock: Io.Mutex = .init,
    writer: Io.Mutex = .init,
    fn start(opened: *Opened, a: A, io: Io) !*Link {
        errdefer opened.close(a);
        const l = try a.create(Link);
        errdefer a.destroy(l);
        l.* = .{ .opened = opened, .a = a, .io = io };
        errdefer l.group.cancel(io);
        try l.group.concurrent(io, receive, .{l});
        try l.group.concurrent(io, heartbeat, .{l});
        return l;
    }
    fn close(l: *Link) void {
        l.group.cancel(l.io);
        l.opened.close(l.a);
        l.a.destroy(l);
    }
    fn exchange(l: *Link, x: *Exchange, t: Ticket, body: []const u8) !void {
        l.lock.lockUncancelable(l.io);
        if (l.failed) |why| {
            l.lock.unlock(l.io);
            x.fail(why);
            return;
        }
        std.debug.assert(l.active == null);
        l.active = x;
        l.lock.unlock(l.io);
        defer {
            l.lock.lockUncancelable(l.io);
            l.active = null;
            l.lock.unlock(l.io);
        }
        {
            try l.writer.lock(l.io);
            defer l.writer.unlock(l.io);
            try t.create(l.io, l.opened.req.connection.?.writer(), body);
        }
        try x.done.wait(l.io);
    }
    fn broken(l: *Link, why: seg.Failure) void {
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        l.failed = why;
        if (l.active) |x| if (x.result == null) {
            x.fail(why);
            x.done.set(l.io);
        };
    }
    fn control(l: *Link, op: u4, p: []const u8) !void {
        try l.writer.lock(l.io);
        defer l.writer.unlock(l.io);
        try ws.write(l.io, l.opened.req.connection.?.writer(), op, p);
    }
    fn heartbeat(l: *Link) Io.Cancelable!void {
        while (true) {
            try l.io.sleep(.fromSeconds(25), .awake);
            try l.lock.lock(l.io);
            const closed = l.failed != null;
            l.lock.unlock(l.io);
            if (closed) return;
            l.control(9, "") catch |err| {
                l.broken(classify(err, false));
                return;
            };
        }
    }
    fn receive(l: *Link) Io.Cancelable!void {
        var reader: ws.Frames = .{};
        defer reader.deinit(l.a);
        while (true) {
            const f = reader.next(l.a, l.opened.req.connection.?.reader()) catch |err| {
                l.broken(classify(err, false));
                return;
            };
            switch (f) {
                .pong => {},
                .ping => |p| l.control(10, p) catch |err| {
                    l.broken(classify(err, false));
                    return;
                },
                .close => |p| {
                    l.broken(.{ .kind = .closed, .close_code = if (p.len < 2) 1001 else std.mem.readInt(u16, p[0..2], .big) });
                    l.control(8, p) catch {};
                    return;
                },
                .text => |p| {
                    try l.lock.lock(l.io);
                    defer l.lock.unlock(l.io);
                    const x = l.active orelse {
                        l.failed = .{ .kind = .protocol };
                        return;
                    };
                    if (x.result != null) {
                        l.failed = .{ .kind = .protocol };
                        return;
                    }
                    x.feed(p) catch {
                        x.fail(.{ .kind = .protocol });
                    };
                    if (x.result != null) x.done.set(l.io);
                },
            }
        }
    }
};
