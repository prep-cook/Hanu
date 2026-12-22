//! One logical request owns one budget across reconnect, replay and fallback.

const std = @import("std");
const common = @import("common.zig");

pub const Wire = enum { ws, sse };
pub const Mode = enum { auto, ws, sse };

pub const Policy = struct {
    enabled: bool = true,
    max_attempts: u8 = 11,
    initial_delay_ms: u32 = 1000,
    max_delay_ms: u32 = 60000,
    backoff_factor: f64 = 2,
    jitter: bool = true,
    respect_retry_after: bool = true,
    retry_on_midstream_drop: bool = true,

    pub fn validate(p: Policy) !void {
        if (p.max_attempts == 0 or p.max_attempts > 64 or p.max_delay_ms > 300000 or !std.math.isFinite(p.backoff_factor) or p.backoff_factor < 1) return error.InvalidRetry;
    }
};

pub fn protocolFailure(stage: []const u8, err: anyerror, event_type: ?[]const u8, secrets: common.Secrets) Failure {
    var buf: [common.Excerpt.limit]u8 = undefined;
    const text = if (event_type) |kind|
        std.fmt.bufPrint(&buf, "{s} {s} (type={s})", .{ stage, @errorName(err), kind }) catch
            std.fmt.bufPrint(&buf, "{s} {s}", .{ stage, @errorName(err) }) catch stage
    else
        std.fmt.bufPrint(&buf, "{s} {s}", .{ stage, @errorName(err) }) catch stage;
    return .{ .kind = .protocol, .excerpt = .fromText(text, secrets) };
}

pub fn classify(err: anyerror, handshake: bool) Failure {
    const kind: Failure.Kind = switch (err) {
        error.Silence => return .{ .kind = .incomplete, .excerpt = .fromText("30 minutes without content; the generation was running and has been billed; cost unknown; not retrying", .{}) },
        error.Canceled => .canceled,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .tls,
        error.EndOfStream,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HostUnreachable,
        error.ReadFailed,
        error.WriteFailed,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.SocketNotConnected,
        error.Timeout,
        error.HostLacksNetworkAddresses,
        error.NetworkUnreachable,
        error.NetworkDown,
        error.UnknownHostName,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        => .drop,
        else => .protocol,
    };
    return .{
        .kind = kind,
        .handshake = handshake,
        .excerpt = if (kind == .protocol) protocolFailure(if (handshake) "handshake" else "transport", err, null, .{}).excerpt else .{},
    };
}

pub const Failure = struct {
    pub const Kind = enum { http, remote, drop, closed, tls, protocol, incomplete, canceled };
    kind: Kind,
    handshake: bool = false,
    empty_ws: bool = false,
    status: u16 = 0,
    code: common.FailureCode = .unknown,
    retry_after: ?u32 = null,
    close_code: u16 = 1006,
    partial: bool = false,
    excerpt: common.Excerpt = .{},

    pub const description_limit = 80 + common.Excerpt.limit;

    pub fn describe(f: Failure, buf: []u8, background: bool) ![]const u8 {
        const label = if (f.code != .unknown) @tagName(f.code) else @tagName(f.kind);
        const billing = if (f.partial and f.kind != .remote and f.kind != .incomplete) "; attempt may have been billed; cost unknown" else "";
        if (f.kind == .closed) return std.fmt.bufPrint(buf, "{s} {d}{s}", .{ label, f.close_code, billing });
        const message = f.excerpt.bytes[0..f.excerpt.len];
        const sep = if (message.len == 0) "" else ": ";
        if (f.status != 0) {
            const developer = background and !f.handshake and (f.kind == .http or f.kind == .remote) and f.status == 400;
            return std.fmt.bufPrint(buf, "http {d}{s}{s}{s}", .{ f.status, sep, message, if (developer) " · developer replay" else "" });
        }
        return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{ label, sep, message, billing });
    }
};

pub const Decision = union(enum) { stop, incomplete, canceled, retry: u32 };
pub const default_soft_s = 2700;
pub const default_idle_s = 480;
pub const default_open_timeout_ms = 20_000;
pub const default_silence_timeout_ms = 30 * 60 * 1000;
pub const default_idle_timeout_ms = 300_000; // active request, independent of connection rollover

pub const Link = struct {
    opened_ms: ?i64 = null,
    last_ms: i64 = 0,
    soft_s: u32 = default_soft_s,
    idle_s: u32 = default_idle_s,

    pub fn roll(l: Link, now: i64, boundary: enum { user, tools, prefix }) bool {
        if (boundary == .prefix) return true;
        const start = l.opened_ms orelse return false;
        const age = now - start;
        return switch (boundary) {
            .user => age >= @as(i64, l.soft_s) * 1000 or now - l.last_ms >= @as(i64, l.idle_s) * 1000,
            .tools => age >= @as(i64, @min(l.soft_s +| 480, 3300)) * 1000,
            .prefix => unreachable,
        };
    }
};

pub const Budget = struct {
    mode: Mode,
    wire: Wire,
    used: u8 = 0,
    handshake_failures: u8 = 0,
    empty_closes: u8 = 0,

    pub fn init(mode: Mode) Budget {
        return .{ .mode = mode, .wire = if (mode == .sse) .sse else .ws };
    }

    pub fn issue(b: *Budget, p: Policy) !void {
        try p.validate();
        if (b.used >= p.max_attempts) return error.Exhausted;
        b.used += 1;
    }

    pub fn failed(b: *Budget, p: Policy, f: Failure, effect: bool, random: u32) Decision {
        if (f.kind == .canceled) return .canceled;
        if (f.kind == .incomplete or (f.partial and (!p.retry_on_midstream_drop or effect or (f.kind != .drop and f.kind != .closed)))) return .incomplete;
        if (effect or !p.enabled or b.used >= p.max_attempts) return .stop;
        const reset = f.code == .websocket_connection_limit_reached or f.code == .previous_response_not_found;
        const fallback = !reset and f.kind == .http and f.handshake and b.mode == .auto and b.wire == .ws and switch (f.status) {
            400, 404, 426, 501 => true,
            else => false,
        };
        const transient = switch (f.kind) {
            .tls, .protocol => false,
            .drop => true,
            .closed => switch (f.close_code) {
                1001, 1006, 1011, 1012, 1013 => true,
                else => false,
            },
            .http, .remote => switch (f.status) {
                401, 403, 404, 422 => false,
                400 => reset,
                408, 429, 500, 502, 503, 504, 529 => true,
                // A transient code does not turn a permanent status (e.g. 402) into a retry.
                0 => f.code != .unknown,
                else => reset,
            },
            else => false,
        };
        if (!transient and !fallback) return .stop;
        if (f.handshake) b.handshake_failures += 1 else b.handshake_failures = 0;
        if (f.empty_ws) b.empty_closes += 1;
        if (fallback or (b.mode == .auto and (b.handshake_failures >= 3 or b.empty_closes >= 2))) b.wire = .sse;
        var delay: f64 = @floatFromInt(@min(p.initial_delay_ms, p.max_delay_ms));
        const limit: f64 = @floatFromInt(p.max_delay_ms);
        for (1..@max(b.used, 1)) |_| delay = @min(limit, delay * p.backoff_factor);
        var ms: u32 = @intFromFloat(delay);
        if (p.jitter) ms = @intCast((@as(u64, random) * (@as(u64, ms) + 1)) >> 32);
        if (p.respect_retry_after) if (f.retry_after) |v| {
            ms = @max(ms, @min(v, p.max_delay_ms));
        };
        return .{ .retry = ms };
    }
};

test "HTTP 400 naming an expired WS segment retries WS before generic upgrade fallback" {
    const t = std.testing;
    for ([_]common.FailureCode{ .websocket_connection_limit_reached, .previous_response_not_found }) |c| {
        var b = Budget.init(.auto);
        try b.issue(.{});
        try t.expect(b.failed(.{}, .{
            .kind = .http,
            .handshake = true,
            .status = 400,
            .code = c,
        }, false, 0) == .retry);
        try t.expectEqual(Wire.ws, b.wire);
        try t.expectEqual(@as(u8, 1), b.used);
    }
}
