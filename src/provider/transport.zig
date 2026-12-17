//! One owner issues model requests. The link's reader and serialized writer outlive Bash calls.

const std = @import("std");
const m = @import("hanu_model");
const Io = std.Io;
const posix = std.posix;
const A = std.mem.Allocator;
const Client = std.http.Client;
const catalog = @import("catalog.zig");
const chat = @import("chat.zig");
const messages = @import("messages.zig");
const codec = @import("codec.zig");
const Producer = @import("common.zig").Producer;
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
    sent: ?*std.atomic.Value(bool) = null,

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

pub const Outcome = union(enum) { complete: codec.Complete, failed: struct { why: seg.Failure, partial: m.ModelTurn, usage: codec.FailedUsage = null } };

const Stream = union(enum) { responses: codec.Stream, chat_completions: chat.Stream, messages: messages.Stream };

const Exchange = struct {
    stream: Stream,
    obs: Observer,
    done: Io.Event = .unset,
    idle_timeout_ms: u32,
    deadline_ms: std.atomic.Value(i64) = .init(0),
    result: ?Outcome = null,

    fn fail(x: *Exchange, f: seg.Failure) void {
        // Preserve a decoded terminal response, not the receiver's teardown error.
        switch (x.stream) {
            inline else => |*stream| {
                if (stream.finished and x.result != null) return;
                var why = f;
                why.partial = stream.seen;
                x.result = .{ .failed = .{ .why = why, .partial = stream.partial(), .usage = stream.latest_usage } };
            },
        }
    }

    fn advance(x: *Exchange, io: Io) void {
        x.deadline_ms.store(Io.Clock.awake.now(io).toMilliseconds() + x.idle_timeout_ms, .release);
    }

    // Only the receiver advances the deadline. No wakeup per delta: on expiry
    // the owner rechecks progress, even if the receiver is blocked mid-frame.
    fn wait(x: *Exchange, io: Io) !void {
        while (!x.done.isSet()) {
            const deadline = x.deadline_ms.load(.acquire);
            const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(@as(i96, deadline) * std.time.ns_per_ms) };
            x.done.waitTimeout(io, .{ .deadline = until }) catch |err| {
                if (err == error.Timeout and x.deadline_ms.load(.acquire) > deadline) continue;
                return err;
            };
        }
    }

    fn feedResponses(x: *Exchange, io: Io, raw: []const u8) !void {
        x.apply(io, try x.stream.responses.feed(raw));
    }

    fn feedSse(x: *Exchange, io: Io, frame: sse.Frame) !void {
        switch (x.stream) {
            .responses => try x.feedResponses(io, codec.sseData(frame) catch return x.fail(.{ .kind = .drop })),
            .messages => |*stream| x.apply(io, try stream.feed(frame)),
            .chat_completions => |*stream| {
                x.apply(io, try stream.feed(frame));
                while (stream.nextReady()) |notice| x.obs.emit(notice);
            },
        }
    }

    fn apply(x: *Exchange, io: Io, update: codec.Update) void {
        switch (update) {
            .ignored => return,
            .none => {},
            .notice => |n| x.obs.emit(n),
            .completed => |v| x.result = .{ .complete = v },
            .failed => |c| x.fail(.{ .kind = if (c.incomplete) .incomplete else .remote, .code = c.code, .status = c.status, .excerpt = c.excerpt }),
        }
        x.advance(io);
    }

    fn receiveSse(x: *Exchange, io: Io, a: A, opened: *Opened) void {
        defer x.done.set(io);
        var resp: Client.Response = .{ .request = &opened.req, .head = opened.head };
        var buf: [8192]u8 = undefined;
        const r = resp.reader(&buf);
        var frames: sse.Frames = .{};
        defer frames.deinit(a);
        while (x.result == null) {
            const frame = frames.next(a, r) catch |err| return x.fail(classify(err, false));
            x.feedSse(io, frame) catch x.fail(.{ .kind = .protocol });
        }
    }
};

test "drop and cancellation retain only the latest valid stream usage" {
    const t = std.testing;
    const latest: codec.Usage = .{ .input_tokens = 5, .output_tokens = 2, .reads = 3 };
    for ([_]seg.Failure{ .{ .kind = .drop }, .{ .kind = .canceled } }) |why| {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = t.allocator } }, .obs = .{}, .idle_timeout_ms = 1000 };
        x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 0 });
        x.stream.responses.recordUsage(latest);
        x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 3, .total_tokens = 6 });
        x.fail(why);
        const f = x.result.?.failed;
        try t.expectEqualDeep(why, f.why);
        try t.expectEqualDeep(@as(?codec.Usage, latest), try f.usage);
        try t.expectEqualDeep(m.MeterSnapshot{}, f.partial.usage);
    }
}

test "invalid stream usage alone leaves usage unknown on drop" {
    const t = std.testing;
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = t.allocator } }, .obs = .{}, .idle_timeout_ms = 1000 };
    x.stream.responses.recordUsage(.{ .input_tokens = std.math.maxInt(u64), .output_tokens = 1 });
    x.fail(.{ .kind = .drop });
    try t.expect(try x.result.?.failed.usage == null);
}

test "terminal failure usage replaces partial usage and survives teardown" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .idle_timeout_ms = 1000 };
    x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 1 });
    try x.feedResponses(t.io,
        \\{"type":"response.failed","response":{"usage":{"input_tokens":5,"output_tokens":4}}}
    );
    x.fail(.{ .kind = .canceled });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(4, (try f.usage).?.output_tokens);
}

test "invalid failed usage keeps the remote retry decision" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .idle_timeout_ms = 1000 };
    x.feedResponses(t.io,
        \\{"type":"response.failed","status":429,"response":{"error":{"code":"rate_limit_exceeded"},"usage":{"input_tokens":2,"output_tokens":1,"total_tokens":5}}}
    ) catch x.fail(.{ .kind = .protocol });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.rate_limit_exceeded, f.why.code);
    try t.expectEqual(429, f.why.status);
    var budget = seg.Budget.init(.sse);
    try budget.issue(.{});
    try t.expect(budget.failed(.{}, f.why, false, 0) == .retry);
    try t.expectError(error.InvalidUsage, f.usage);
}

test "terminal completion survives a retryable teardown error" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .idle_timeout_ms = 1000 };
    x.stream.responses.recordUsage(.{ .input_tokens = 1, .output_tokens = 0 });
    try x.feedResponses(t.io,
        \\{"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":2,"output_tokens":1}}}
    );
    x.fail(.{ .kind = .drop });
    try t.expect(x.result.? == .complete);
    try t.expectEqual(2, x.result.?.complete.usage.?.input_tokens);
    try t.expectEqualDeep(x.result.?.complete.usage, try x.stream.responses.latest_usage);
}

pub const Secrets = @import("common.zig").Secrets;
pub const Profile = chat.Profile;
pub const Api = union(enum) {
    responses,
    chat_completions: Profile,
    messages,

    pub fn billsWrites(api: Api) bool {
        return api == .messages or (api == .chat_completions and api.chat_completions == .kimi);
    }

    pub fn appendAuth(api: Api, a: A, headers: *std.ArrayList(std.http.Header), key: []const u8) !void {
        if (api == .messages) {
            try headers.appendSlice(a, &.{
                .{ .name = "x-api-key", .value = key },
                .{ .name = "anthropic-version", .value = "2023-06-01" },
            });
        } else try headers.append(a, .{ .name = "Authorization", .value = try a.print("Bearer {s}", .{key}) });
    }

    pub fn mode(api: Api, requested: seg.Mode, store: bool) !seg.Mode {
        return switch (api) {
            .responses => requested,
            .chat_completions, .messages => if (requested == .ws or store) error.InvalidConfig else .sse,
        };
    }
};

pub const Endpoints = struct { base: []const u8, http: []const u8 };

pub fn endpoints(arena: A, url: []const u8, api: Api) !Endpoints {
    if (url.len > 4096) return error.InvalidBaseUrl;
    for (url) |b| if (b <= 0x20 or b == 0x7f or b == '\\') return error.InvalidBaseUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if ((!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    // Preserve encoded proxy paths, even when the trusted URL includes an API suffix.
    const responses = "/responses";
    const completions = "/chat/completions";
    const message_path = "/messages";
    var path = std.mem.trimEnd(u8, uri.path.percent_encoded, "/");
    while (std.mem.cutSuffix(u8, path, responses) orelse std.mem.cutSuffix(u8, path, completions) orelse std.mem.cutSuffix(u8, path, message_path)) |prefix|
        path = std.mem.trimEnd(u8, prefix, "/");
    if (api == .messages and !std.mem.endsWith(u8, path, "/v1")) path = try arena.print("{s}/v1", .{path});
    const suffix: []const u8 = switch (api) {
        .responses => responses,
        .chat_completions => completions,
        .messages => message_path,
    };
    uri.path = .{ .percent_encoded = try arena.print("{s}{s}", .{ path, suffix }) };
    uri.scheme = if (tls) "https" else "http";
    const http = try arena.print("{f}", .{uri});
    if (http.len > 4096) return error.InvalidBaseUrl;
    return .{ .base = http[0 .. http.len - suffix.len], .http = http };
}

pub const Options = struct {
    api: Api = .responses,
    session_id: ?[]const u8 = null,
    url: []const u8,
    key: []const u8,
    user_agent: []const u8 = "hanu/unknown",
    headers: []const std.http.Header = &.{},
    /// Resolve with Api.mode before creating the session.
    mode: seg.Mode = .auto,
    policy: seg.Policy = .{},
    soft_s: u32 = seg.default_soft_s,
    idle_s: u32 = seg.default_idle_s,
    open_timeout_ms: u32 = 20_000,
    idle_timeout_ms: u32 = seg.default_idle_timeout_ms,

    fn secrets(o: Options) Secrets {
        return .{ .key = o.key, .headers = o.headers };
    }

    pub fn supportsBackground(o: Options) bool {
        return o.api == .responses;
    }
};

/// Keep User-Agent in the standard header slot, including when the caller overrides it.
pub fn appendExtraHeaders(a: A, dest: *std.ArrayList(std.http.Header), extra: []const std.http.Header, default_agent: []const u8) ![]const u8 {
    var agent = default_agent;
    for (extra) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "User-Agent")) agent = h.value else try dest.append(a, h);
    }
    return agent;
}

pub fn validateHeader(h: std.http.Header) !void {
    if (h.name.len == 0) return error.InvalidHeader;
    for (h.name) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return error.InvalidHeader;
    for (h.value) |b| if (b < 32 or b == 127) return error.InvalidHeader;
    for ([_][]const u8{ "host", "authorization", "x-api-key", "anthropic-version", "content-length", "transfer-encoding", "connection", "upgrade", "accept", "accept-encoding", "content-type" }) |k| if (std.ascii.eqlIgnoreCase(k, h.name)) return error.ReservedHeader;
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
        error.EndOfStream, error.HttpConnectionClosing, error.HttpRequestTruncated, error.HostUnreachable, error.ReadFailed, error.WriteFailed, error.ConnectionResetByPeer, error.ConnectionRefused, error.ConnectionTimedOut, error.Timeout, error.HostLacksNetworkAddresses, error.NetworkUnreachable, error.UnknownHostName => .drop,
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
    segment_seq: u64 = 0,
    last_wire: ?codec.Wire = null,
    last_model: ?[]u8 = null,

    pub fn init(a: A, io: Io, opts: Options) !Session {
        try opts.policy.validate();
        for (opts.headers) |h| try validateHeader(h);
        if (opts.key.len != 0) try catalog.validateKey(opts.key);
        return .{
            .opts = opts,
            .client = .{ .io = io, .allocator = a },
            .clock = .{ .soft_s = opts.soft_s, .idle_s = opts.idle_s },
            .preferred = if (opts.mode == .sse) .sse else .ws,
        };
    }

    pub fn reset(s: *Session) void {
        if (s.link) |l| l.close();
        s.link = null;
        if (s.previous) |id| s.client.allocator.free(id);
        s.previous = null;
        s.clock.opened_ms = null;
        s.last_wire = null;
    }

    pub fn deinit(s: *Session) void {
        s.reset();
        if (s.last_model) |v| s.client.allocator.free(v);
        s.client.deinit();
    }

    pub fn prefix(s: *const Session, b: seg.Budget) ?[]const u8 {
        return if (b.wire == .ws) s.previous else null;
    }

    pub fn budget(s: *Session, user: bool, model: []const u8) !seg.Budget {
        if (s.last_model == null or !std.mem.eql(u8, s.last_model.?, model)) {
            const name = try s.client.allocator.dupe(u8, model);
            s.reset();
            if (s.last_model) |v| s.client.allocator.free(v);
            s.last_model = name;
        }
        if (s.link) |l| {
            if (l.isBroken()) s.reset();
        }
        if (s.preferred == .ws and s.clock.roll(Io.Clock.awake.now(s.client.io).toMilliseconds(), if (user) .user else .tools)) s.reset();
        var b = seg.Budget.init(s.opts.mode);
        b.wire = s.preferred;
        return b;
    }

    pub fn afterFailure(s: *Session, b: *seg.Budget, f: seg.Failure, effect: bool) seg.Decision {
        var rnd: [4]u8 = undefined;
        s.client.io.random(&rnd);
        const d = b.failed(s.opts.policy, f, effect, std.mem.readInt(u32, &rnd, .little));
        s.reset();
        // Only handshake fallback persists. Empty sockets affect this request alone.
        if (f.handshake) s.preferred = b.wire;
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
        const agent = try appendExtraHeaders(tmp, &headers, s.opts.headers, s.opts.user_agent);
        try s.opts.api.appendAuth(tmp, &headers, s.opts.key);
        var nonce: [16]u8 = undefined;
        var enc: [24]u8 = undefined;
        const is_ws = wire == .ws;
        const key = if (is_ws) k: {
            try io.randomSecure(&nonce);
            break :k try tmp.dupe(u8, std.base64.standard.Encoder.encode(&enc, &nonce));
        } else "";
        if (is_ws) try headers.appendSlice(tmp, &.{ .{ .name = "Upgrade", .value = "websocket" }, .{ .name = "Sec-WebSocket-Version", .value = "13" }, .{ .name = "Sec-WebSocket-Key", .value = key } }) else try headers.append(tmp, .{ .name = "Accept", .value = "text/event-stream" });
        o.req = try s.client.request(if (is_ws) .GET else .POST, try std.Uri.parse(s.opts.url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = agent },
                .authorization = .omit,
                .connection = .{ .override = if (is_ws) "Upgrade" else "close" },
                .content_type = if (is_ws) .omit else .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = headers.items,
        });
        defer if (!moved) {
            o.req.connection.?.closing = true;
            o.req.deinit();
        };
        if (is_ws) try o.req.sendBodiless() else {
            try t.check();
            try o.req.sendBodyComplete(@constCast(body));
            if (t.sent) |sent| sent.store(true, .release);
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
            // Never wait for a body or reinterpret a code on a definitive rejection.
            const definitive = why.status == 401 or why.status == 403 or why.status == 404 or why.status == 422;
            if (definitive) {
                const len = o.head.content_length orelse return .{ .failed = why };
                if (o.head.transfer_encoding != .none or len > o.req.reader.in.bufferedLen()) return .{ .failed = why };
            }
            var buf: [2048]u8 = undefined;
            const error_body = resp.reader(&buf).allocRemaining(tmp, .limited(65536)) catch "";
            why.excerpt = .fromBody(tmp, error_body, s.opts.secrets());
            if (!definitive) why.code = switch (s.opts.api) {
                .responses => codec.httpError(tmp, error_body),
                .chat_completions => chat.httpError(tmp, error_body),
                .messages => messages.httpError(tmp, error_body),
            };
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
        try race.concurrent(.deadline, Io.sleep, .{ io, .fromMilliseconds(s.opts.open_timeout_ms), .awake });
        switch (try race.await()) {
            .open => |v| return v,
            .deadline => |v| {
                try v;
                // The deadline can interrupt the optional error body after a definitive head.
                if (race.cancel()) |loser| {
                    const res = loser.open catch return error.Timeout;
                    switch (res) {
                        .failed => |f| if (f.kind == .http) return res,
                        .ok => |o| o.close(s.client.allocator),
                    }
                }
                return error.Timeout;
            },
        }
    }

    pub const Request = struct { wire: codec.Wire, body: []const u8, stream: Stream };

    /// Build the entire request before the caller spends an attempt or reports a connection.
    pub fn prepare(s: *const Session, arena: A, b: seg.Budget, supplied: codec.Input) !Request {
        switch (s.opts.api) {
            .responses => {
                var in = supplied;
                in.cache_key = s.opts.session_id;
                in.producer = try Producer.init(arena, "responses", s.opts.url, in.model);
                return .{
                    .wire = b.wire,
                    .body = try codec.encode(arena, b.wire, in, s.prefix(b)),
                    .stream = .{ .responses = .{ .arena = arena, .store = in.store, .producer = in.producer, .secrets = s.opts.secrets() } },
                };
            },
            .messages => {
                var req = try messages.encode(arena, s.opts.url, supplied);
                req.stream.secrets = s.opts.secrets();
                return .{ .wire = .sse, .body = req.body, .stream = .{ .messages = req.stream } };
            },
            .chat_completions => |profile| {
                var req = try chat.encode(arena, profile, s.opts.url, supplied);
                req.stream.secrets = s.opts.secrets();
                return .{ .wire = .sse, .body = req.body, .stream = .{ .chat_completions = req.stream } };
            },
        }
    }

    pub fn attempt(s: *Session, request: Request, t: Ticket, obs: Observer) !Outcome {
        try t.check();
        const wire = request.wire;
        var x: Exchange = .{
            .stream = request.stream,
            .obs = obs,
            .idle_timeout_ms = s.opts.idle_timeout_ms,
        };
        const io = s.client.io;
        if (wire == .sse or s.link == null) {
            const res = s.open(wire, request.body, t) catch |err| {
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
                    s.last_wire = .ws;
                    s.segment_seq += 1;
                    s.clock.opened_ms = Io.Clock.awake.now(io).toMilliseconds();
                } else {
                    if (s.last_wire != .sse) s.segment_seq += 1;
                    s.last_wire = .sse;
                    defer opened.close(s.client.allocator);
                    x.advance(io);
                    var receiver = try io.concurrent(Exchange.receiveSse, .{ &x, io, s.client.allocator, opened });
                    if (x.wait(io)) receiver.await(io) else |err| {
                        receiver.cancel(io);
                        x.fail(classify(err, false));
                    }
                },
            }
        }
        if (wire == .ws) {
            s.link.?.exchange(&x, t, request.body) catch |err| {
                s.reset();
                x.fail(classify(err, false));
            };
        }
        const result = x.result orelse return error.MissingTerminal;
        if (result == .complete and wire == .ws) {
            s.clock.last_ms = Io.Clock.awake.now(io).toMilliseconds();
            const id = if (x.stream.responses.id) |value| try s.client.allocator.dupe(u8, value) else null;
            if (s.previous) |old| s.client.allocator.free(old);
            s.previous = id;
        }
        return result;
    }
};

// The reader is also the only writer. In particular TLS 1.3 KeyUpdate can mutate both
// directions while reading. Do not run a second TLS writer concurrently with it.
const Link = struct {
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

    fn start(opened: *Opened, a: A, io: Io) !*Link {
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

    fn close(l: *Link) void {
        l.stopping.store(true, .release);
        l.signal();
        l.group.cancel(l.io);
        for (l.wake_fds) |fd| Io.Threaded.closeFd(fd);
        l.opened.close(l.a);
        l.a.destroy(l);
    }

    fn isBroken(l: *Link) bool {
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        return l.failed != null;
    }

    fn exchange(l: *Link, x: *Exchange, t: Ticket, body: []const u8) !void {
        l.lock.lockUncancelable(l.io);
        if (l.failed) |f| {
            l.lock.unlock(l.io);
            x.fail(f);
            return;
        }
        std.debug.assert(l.active == null);
        x.advance(l.io);
        l.active = x;
        l.pending = .{ .t = t, .body = body };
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
        try x.wait(l.io);
    }

    fn broken(l: *Link, why: seg.Failure) void {
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        l.failed = why;
        // A response.created frame counts as data even before the first content delta.
        l.failed.?.empty_ws = if (l.active) |x| x.stream.responses.bytes == 0 else true;
        if (l.active) |x| if (x.result == null) {
            x.fail(l.failed.?);
            x.done.set(l.io);
        };
    }

    fn control(l: *Link, op: u4, p: []const u8) !void {
        const conn = l.opened.req.connection.?;
        try ws.write(l.io, conn.writer(), op, p);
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
                    error.WriteFailed => error.WriteFailed,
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
                    if (req.t.sent) |sent| sent.store(true, .release);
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
            const f = frames.next(l.a, &d.reader) catch |err| {
                l.broken(classify(d.err orelse err, false));
                return;
            };
            switch (f) {
                .pong => {},
                .ping => |p| l.control(10, p) catch |err| {
                    l.broken(classify(err, false));
                    return;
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
                        l.failed = .{ .kind = .protocol };
                        return;
                    };
                    if (x.result != null) {
                        l.failed = .{ .kind = .protocol };
                        return;
                    }
                    x.feedResponses(l.io, p) catch {
                        x.fail(.{ .kind = .protocol });
                    };
                    if (x.result != null) x.done.set(l.io);
                },
            }
        }
    }
};

test "SSE and WebSocket errors redact gateway keys and headers" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]Api{ .responses, .{ .chat_completions = .glm }, .responses }, [_]seg.Mode{ .sse, .sse, .ws }) |api, mode| {
        var session = try Session.init(t.allocator, t.io, .{
            .url = if (api == .responses) "https://example.com/responses" else "https://example.com/chat/completions",
            .key = "test-secret",
            .headers = &.{.{ .name = "X-Proxy", .value = "proxy-value" }},
            .api = api,
            .mode = mode,
        });
        defer session.deinit();
        const req = try session.prepare(ar.allocator(), try session.budget(true, "alias"), .{ .model = "alias" });
        var x: Exchange = .{ .stream = req.stream, .obs = .{}, .idle_timeout_ms = 1000 };
        const data =
            \\{"type":"error","status":400,"error":{"message":"invalid test-secret proxy-value"}}
        ;
        if (mode == .ws) try x.feedResponses(t.io, data) else try x.feedSse(t.io, .{ .event = null, .data = data });
        var buf: [256]u8 = undefined;
        try t.expect(std.mem.eql(u8, "http 400: invalid [redacted] [redacted]", try x.result.?.failed.why.describe(&buf, false)));
    }
}

test "Chat drains all sealed calls before DONE over SSE" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{
        .url = "https://example.com/chat/completions",
        .key = "key",
        .api = .{ .chat_completions = .glm },
        .mode = .sse,
    };
    try t.expect(!opts.supportsBackground());
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const b = try session.budget(true, "alias");
    try t.expectEqual(.sse, b.mode);
    try t.expectEqual(.sse, b.wire);
    try t.expect(session.prefix(b) == null);
    const req = try session.prepare(ar.allocator(), b, .{ .model = "alias" });
    const Recorder = struct {
        calls: [2][]const u8 = undefined,
        count: usize = 0,
        fn notify(ptr: *anyopaque, n: codec.Notice) void {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            r.calls[r.count] = n.ready.call_id;
            r.count += 1;
        }
    };
    var recorder: Recorder = .{};
    var x: Exchange = .{ .stream = req.stream, .obs = .{ .ptr = &recorder, .notify = Recorder.notify }, .idle_timeout_ms = 1000 };
    try x.feedSse(t.io, .{ .event = "message", .data =
        \\{"id":"c","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"bash","arguments":"{\"command\":\"pwd\"}"}},{"index":0,"id":"a","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":1}}
    });
    try t.expectEqual(2, recorder.count);
    try t.expectEqualStrings("a", recorder.calls[0]);
    try t.expectEqualStrings("b", recorder.calls[1]);
    try t.expect(x.result == null);
    try x.feedSse(t.io, .{ .event = null, .data = "[DONE]" });
    try t.expectEqual(2, recorder.count);
    try t.expectEqual(2, x.result.?.complete.model.tool_calls.len);
}

test "Messages stream overload retains usage and only a redacted excerpt" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{ .url = "https://example.com/v1/messages", .key = "test-secret", .headers = &.{.{ .name = "X-Proxy", .value = "proxy-value" }}, .api = .messages, .mode = .sse };
    try t.expect(!opts.supportsBackground() and opts.api.billsWrites());
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const req = try session.prepare(ar.allocator(), try session.budget(true, "alias"), .{ .model = "alias" });
    var x: Exchange = .{ .stream = req.stream, .obs = .{}, .idle_timeout_ms = 1000 };
    try x.feedSse(t.io, .{ .event = "message_start", .data =
        \\{"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1,"cache_read_input_tokens":3,"cache_creation_input_tokens":2}}}
    });
    try x.feedSse(t.io, .{ .event = "error", .data =
        \\{"type":"error","error":{"type":"overloaded_error","message":"busy test-secret proxy-value"},"request_id":"private"}
    });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.overloaded, f.why.code);
    try t.expectEqual(10, (try f.usage).?.input_tokens);
    var buf: [256]u8 = undefined;
    try t.expect(std.mem.eql(u8, "http 529: busy [redacted] [redacted]", try f.why.describe(&buf, false)));
}

test "Session.init rejects keys over 8192 bytes and accepts empty key for offline use" {
    const t = std.testing;
    var offline = try Session.init(t.allocator, t.io, .{ .url = "http://fixture.invalid", .key = "" });
    defer offline.deinit();
    var max_key = try Session.init(t.allocator, t.io, .{ .url = "https://example.com/v1/responses", .key = &@as([8192]u8, @splat('x')) });
    defer max_key.deinit();
    try t.expectError(error.InvalidCredential, Session.init(t.allocator, t.io, .{
        .url = "https://example.com/v1/responses",
        .key = &@as([8193]u8, @splat('x')),
    }));
    try t.expectError(error.InvalidCredential, Session.init(t.allocator, t.io, .{
        .url = "https://example.com/v1/responses",
        .key = "bad key",
    }));
}

test "Messages Exchange keeps invalid usage null on unfinished drop and preserves InvalidUsage on SSE error" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{ .url = "https://example.com/v1/messages", .key = "key", .api = .messages, .mode = .sse };
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const bad_start =
        \\{"type":"message_start","message":{"usage":{"input_tokens":-1,"output_tokens":1}}}
    ;
    const req1 = try session.prepare(ar.allocator(), try session.budget(true, "alias"), .{ .model = "alias" });
    var dropped: Exchange = .{ .stream = req1.stream, .obs = .{}, .idle_timeout_ms = 1000 };
    try dropped.feedSse(t.io, .{ .event = "message_start", .data = bad_start });
    dropped.fail(.{ .kind = .drop });
    try t.expect(!dropped.stream.messages.finished);
    try t.expect(try dropped.result.?.failed.usage == null);

    const req2 = try session.prepare(ar.allocator(), try session.budget(true, "alias"), .{ .model = "alias" });
    var errored: Exchange = .{ .stream = req2.stream, .obs = .{}, .idle_timeout_ms = 1000 };
    try errored.feedSse(t.io, .{ .event = "message_start", .data = bad_start });
    try errored.feedSse(t.io, .{ .event = "error", .data =
        \\{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}
    });
    const f = errored.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.rate_limit_exceeded, f.why.code);
    try t.expectEqual(429, f.why.status);
    try t.expectError(error.InvalidUsage, f.usage);
}
