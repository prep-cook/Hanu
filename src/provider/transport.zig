//! One owner issues model requests. A WS link can outlive a Bash call.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Client = std.http.Client;
const http = @import("http.zig");
const common = @import("common.zig");
const Exchange = @import("exchange.zig");
const Link = @import("ws_link.zig").Link;
const chat = @import("chat.zig");
const messages = @import("messages.zig");
const codec = @import("codec.zig");
const seg = @import("segment.zig");
const ws = @import("wire_ws.zig");

pub const Fence = Exchange.Fence;
pub const Ticket = Exchange.Ticket;
pub const Observer = Exchange.Observer;
pub const Outcome = Exchange.Outcome;
pub const ServedModel = common.ServedModel;
pub const SystemFingerprint = common.SystemFingerprint;
pub const Secrets = common.Secrets;
pub const Profile = common.Profile;
pub const Api = http.Api;
pub const Endpoints = http.Endpoints;
pub const endpoints = http.endpoints;
pub const baseUrl = http.baseUrl;
pub const validateHeader = http.validateHeader;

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
    open_timeout_ms: u32 = seg.default_open_timeout_ms,
    idle_timeout_ms: u32 = seg.default_idle_timeout_ms,
    silence_timeout_ms: u32 = seg.default_silence_timeout_ms,

    pub fn secrets(o: Options) Secrets {
        return .{ .key = o.key, .headers = o.headers };
    }

    pub fn supportsBackground(o: Options) bool {
        return o.api == .responses;
    }
};

const OpenResult = union(enum) { ok: *http.Opened, failed: seg.Failure };

pub const Session = struct {
    client: Client,
    opts: Options,
    link: ?*Link = null,
    previous: ?[]u8 = null,
    clock: seg.Link,
    preferred: seg.Wire,
    segment_seq: u64 = 0,
    last_wire: ?seg.Wire = null,
    last_model: ?[]u8 = null,
    last_prompt_hash: ?[64]u8 = null,

    pub fn init(a: A, io: Io, opts: Options) !Session {
        try opts.policy.validate();
        for (opts.headers) |h| try validateHeader(h);
        if (opts.key.len != 0) try http.validateKey(opts.key);
        return .{
            .opts = opts,
            .client = .{ .io = io, .allocator = a },
            .clock = .{ .soft_s = opts.soft_s, .idle_s = opts.idle_s },
            .preferred = seg.Budget.init(opts.mode).wire,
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

    /// Compare only at the request boundary, never on an idle selection change.
    pub fn budget(s: *Session, user: bool, model: []const u8, prompt_hash: ?*const [64]u8) !seg.Budget {
        const changed_model = s.last_model == null or !std.mem.eql(u8, s.last_model.?, model);
        const changed_prompt = if (prompt_hash) |hash| s.last_prompt_hash == null or !std.mem.eql(u8, &s.last_prompt_hash.?, hash) else false;
        if (changed_model or changed_prompt) {
            if (changed_model) {
                const name = try s.client.allocator.dupe(u8, model);
                if (s.last_model) |v| s.client.allocator.free(v);
                s.last_model = name;
            }
            s.reset();
            s.last_prompt_hash = if (prompt_hash) |hash| hash.* else null;
        }
        if (s.link) |l| if (l.isBroken()) s.reset();
        if (s.preferred == .ws and s.clock.roll(Io.Clock.boot.now(s.client.io).toMilliseconds(), if (user) .user else .tools)) s.reset();
        return .{ .mode = s.opts.mode, .wire = s.preferred };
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

    fn openOne(s: *Session, wire: seg.Wire, body: []const u8, t: Ticket, x: *Exchange) !OpenResult {
        defer x.deadline.finish();
        const a = s.client.allocator;
        const io = s.client.io;
        const o = try a.create(http.Opened);
        var moved = false;
        defer if (!moved) a.destroy(o);
        o.arena = .init(a);
        defer if (!moved) o.arena.deinit();
        const tmp = o.arena.allocator();
        var headers: std.ArrayList(std.http.Header) = .empty;
        const agent = try s.opts.api.appendHeaders(tmp, &headers, s.opts.key, s.opts.headers, s.opts.user_agent);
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
        if (is_ws) {
            x.phase = .upgrade;
            try o.req.sendBodiless();
        } else {
            try t.check();
            x.uploading();
            o.req.transfer_encoding = .{ .content_length = body.len };
            var bw = try o.req.sendBodyUnflushed(&.{});
            var rest = body;
            while (rest.len != 0) {
                const n = try bw.writer.write(rest[0..@min(rest.len, 16384)]);
                rest = rest[n..];
                if (n != 0) x.deadline.beat();
            }
            try bw.end();
            try o.req.connection.?.flush();
            x.sent(t);
        }
        var resp = try o.req.receiveHead(&.{});
        o.head = resp.head;
        const expected: std.http.Status = if (is_ws) .switching_protocols else .ok;
        if (o.head.status != expected) {
            var why: seg.Failure = .{ .kind = .http, .status = @backingInt(o.head.status), .handshake = is_ws };
            var it = o.head.iterateHeaders();
            while (http.nextRetryAfter(&it, io, s.opts.policy.max_delay_ms)) |hint| why.retry_after = hint.ms;
            // Wait briefly for the reason, and never reinterpret a code on a definitive rejection.
            const definitive = seg.definitive(why.status);
            if (definitive) x.deadline.after(1000) else if (!is_ws) x.deadline.beat();
            var buf: [2048]u8 = undefined;
            var received: std.ArrayList(u8) = .empty;
            // The byte over the limit only tells that the body was longer.
            const limit = 65536;
            const ended = if (resp.reader(&buf).appendRemaining(tmp, &received, .limited(limit + 1))) true else |_| false;
            const error_body = received.items[0..@min(received.items.len, limit)];
            // std reports a peer that closes before Content-Length as a normal end.
            const complete = ended and (o.head.transfer_encoding != .none or received.items.len >= o.head.content_length orelse 0);
            why.excerpt = .fromBody(tmp, error_body, complete, s.opts.secrets());
            if (!definitive) why.code = switch (s.opts.api) {
                .responses => codec.httpError(tmp, error_body),
                .chat_completions => chat.httpError(tmp, error_body),
                .messages => messages.httpError(tmp, error_body),
            };
            return .{ .failed = why };
        }
        if (is_ws) try ws.checkUpgrade(o.head, key) else if (!http.isContentType(o.head, "text/event-stream")) return error.NotEventStream;
        moved = true;
        return .{ .ok = o };
    }

    fn open(s: *Session, wire: seg.Wire, body: []const u8, t: Ticket, x: *Exchange, timeouts: u8) !OpenResult {
        const io = s.client.io;
        x.deadline.after(s.opts.open_timeout_ms);
        var task = try io.concurrent(openOne, .{ s, wire, body, t, x });
        x.deadline.wait() catch |err| {
            // A received status wins over a stalled body or a cancellation: its cost is known.
            if (task.cancel(io)) |res| switch (res) {
                .failed => |f| return .{ .failed = x.idled(err, f, timeouts) },
                .ok => |o| o.close(s.client.allocator),
            } else |_| {}
            return err;
        };
        return task.await(io);
    }

    /// `timeouts` counts the earlier attempts of this request that ended at the idle timeout.
    pub const Request = struct { wire: seg.Wire, body: []const u8, stream: Exchange.Stream, timeouts: u8 };

    /// Build the entire request before the caller spends an attempt or reports a connection.
    pub fn prepare(s: *const Session, arena: A, b: seg.Budget, supplied: common.Input) !Request {
        switch (s.opts.api) {
            .responses => {
                var in = supplied;
                in.cache_key = s.opts.session_id;
                in.producer = try common.Producer.init(arena, "responses", s.opts.url, in.model);
                return .{
                    .wire = b.wire,
                    .body = try codec.encode(arena, b.wire, in, s.prefix(b)),
                    .stream = .{ .responses = .{ .arena = arena, .store = in.store, .continued = s.prefix(b) != null, .producer = in.producer, .secrets = s.opts.secrets() } },
                    .timeouts = b.timeouts,
                };
            },
            .messages => {
                var req = try messages.encode(arena, s.opts.url, supplied);
                req.stream.secrets = s.opts.secrets();
                return .{ .wire = .sse, .body = req.body, .stream = .{ .messages = req.stream }, .timeouts = b.timeouts };
            },
            .chat_completions => |profile| {
                var req = try chat.encode(arena, profile, s.opts.url, supplied);
                req.stream.secrets = s.opts.secrets();
                return .{ .wire = .sse, .body = req.body, .stream = .{ .chat_completions = req.stream }, .timeouts = b.timeouts };
            },
        }
    }

    pub fn attempt(s: *Session, request: Request, t: Ticket, obs: Observer) !Outcome {
        try t.check();
        const wire = request.wire;
        const io = s.client.io;
        var x: Exchange = .{
            .stream = request.stream,
            .obs = obs,
            .deadline = .{ .io = io, .idle_ms = s.opts.idle_timeout_ms, .silence_ms = s.opts.silence_timeout_ms },
        };
        if (wire == .sse or s.link == null) {
            const res: OpenResult = s.open(wire, request.body, t, &x, request.timeouts) catch |err| .{ .failed = x.idled(err, seg.openFailure(err, wire == .ws, x.phase, s.opts.url, s.opts.secrets()), request.timeouts) };
            switch (res) {
                .failed => |f| {
                    x.fail(f);
                    return x.result.?;
                },
                .ok => |opened| if (wire == .ws) {
                    s.link = try Link.start(opened, s.client.allocator, io);
                    s.last_wire = .ws;
                    s.segment_seq += 1;
                    s.clock.opened_ms = Io.Clock.boot.now(io).toMilliseconds();
                } else {
                    if (s.last_wire != .sse) s.segment_seq += 1;
                    s.last_wire = .sse;
                    defer opened.close(s.client.allocator);
                    x.deadline.beat();
                    var receiver = try io.concurrent(Exchange.receiveSse, .{ &x, s.client.allocator, opened });
                    if (x.deadline.wait()) receiver.await(io) else |err| {
                        receiver.cancel(io);
                        x.fail(x.idled(err, seg.classify(err, false), request.timeouts));
                    }
                },
            }
        }
        if (wire == .ws) {
            s.link.?.exchange(&x, t, request.body) catch |err| {
                s.reset();
                x.fail(x.idled(err, seg.classify(err, false), request.timeouts));
            };
        }
        const result = x.result orelse return error.MissingTerminal;
        if (result == .complete and wire == .ws) {
            s.clock.last_ms = Io.Clock.boot.now(io).toMilliseconds();
            const id = if (x.stream.responses.id) |value| try s.client.allocator.dupe(u8, value) else null;
            if (s.previous) |old| s.client.allocator.free(old);
            s.previous = id;
        }
        return result;
    }
};
