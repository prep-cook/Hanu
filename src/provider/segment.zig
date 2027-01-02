//! One logical request owns one budget across reconnect, replay and fallback.

const std = @import("std");
const common = @import("common.zig");
const m = @import("hanu_model");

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

    pub const most_attempts = 64;
    pub const longest_delay_ms = 300000;

    /// The first field out of range.
    pub fn fault(p: Policy) ?std.meta.FieldEnum(Policy) {
        if (p.max_attempts == 0 or p.max_attempts > most_attempts) return .max_attempts;
        if (p.max_delay_ms > longest_delay_ms) return .max_delay_ms;
        if (!std.math.isFinite(p.backoff_factor) or p.backoff_factor < 1) return .backoff_factor;
        return null;
    }

    pub fn validate(p: Policy) !void {
        if (p.fault() != null) return error.InvalidRetry;
    }
};

pub fn protocolFailure(stage: []const u8, err: anyerror, event_type: ?[]const u8, secrets: common.Secrets, event_limit: usize) Failure {
    var buf: [common.Excerpt.limit]u8 = undefined;
    var hint: [96]u8 = undefined;
    const mib = event_limit / (1024 * 1024);
    const limit = switch (err) {
        error.MessageTooLong => std.fmt.bufPrint(&hint, ": an event or SSE line is over {d} MiB", .{mib}) catch unreachable,
        error.StreamLimit => std.fmt.bufPrint(&hint, ": over {d} MiB per event, 16 MiB per response, 1,024 items or 128 nesting levels", .{mib}) catch unreachable,
        else => "",
    };
    const text = if (event_type) |kind|
        std.fmt.bufPrint(&buf, "{s} {s}{s} (type={s})", .{ stage, @errorName(err), limit, kind }) catch
            std.fmt.bufPrint(&buf, "{s} {s}{s}", .{ stage, @errorName(err), limit }) catch stage
    else
        std.fmt.bufPrint(&buf, "{s} {s}{s}", .{ stage, @errorName(err), limit }) catch stage;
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
        .excerpt = if (kind == .protocol) protocolFailure(if (handshake) "handshake" else "transport", err, null, .{}, common.event_limit).excerpt else .{},
    };
}

/// A failed read of a frame that may hold at most `event_limit` bytes.
pub fn readFailure(err: anyerror, event_limit: usize) Failure {
    return if (err == error.MessageTooLong) protocolFailure("transport", err, null, .{}, event_limit) else classify(err, false);
}

pub const Phase = enum { opening, upgrade, upload, sent };

pub fn openFailure(err: anyerror, handshake: bool, phase: Phase, url: []const u8, secrets: common.Secrets) Failure {
    var f = classify(err, handshake);
    if (phase == .upload or phase == .sent) {
        if (err == error.Timeout) f.excerpt = .fromText(if (phase == .sent) "response headers timed out" else "upload stalled", .{});
        return f;
    }
    f.connection = switch (err) {
        error.ConnectionTimedOut => "connection timed out; check base_url",
        // Client.request opens TCP and negotiates TLS in one cancelable operation.
        error.Timeout => if (phase == .upgrade)
            "WebSocket upgrade timed out; check base_url"
        else if (std.ascii.startsWithIgnoreCase(url, "https:"))
            "connection or TLS handshake timed out; check base_url"
        else
            "connection timed out; check base_url",
        error.ConnectionRefused => "connection refused; set base_url or run a gateway there",
        error.UnknownHostName,
        error.HostLacksNetworkAddresses,
        error.NoAddressReturned,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.ResolvConfParseFailed,
        error.DetectingNetworkConfigurationFailed,
        error.InvalidDnsARecord,
        error.InvalidDnsAAAARecord,
        error.InvalidDnsCnameRecord,
        => "DNS lookup failed; check the host in base_url",
        error.TlsInitializationFailed => "TLS handshake failed; check the certificate and the scheme in base_url",
        error.CertificateBundleLoadFailure => "TLS certificate bundle failed to load; check the system CA certificates",
        else => return f,
    };
    f.excerpt = .fromText(url, secrets);
    return f;
}

pub const Failure = struct {
    pub const Kind = enum { http, remote, drop, closed, tls, protocol, incomplete, canceled };
    kind: Kind,
    connection: ?[]const u8 = null,
    handshake: bool = false,
    empty_ws: bool = false,
    status: u16 = 0,
    code: common.FailureCode = .unknown,
    retry_after: ?u32 = null,
    /// The request ended because of `retry_after`, so the description names it.
    too_long: bool = false,
    close_code: u16 = 1006,
    partial: bool = false,
    /// Attempts of this request so far that ended at the idle timeout, if this one did.
    timeouts: u8 = 0,
    excerpt: common.Excerpt = .{},

    const recovery = "; use /rewind or /branch from an earlier turn; /compact also needs the full history";
    pub const description_limit = 80 + common.Excerpt.limit + recovery.len;

    fn contextOverflow(f: Failure, message: []const u8) bool {
        if (f.code == .context_length_exceeded) return true;
        // Providers such as Anthropic can return a generic invalid_request_error.
        // Use its text only for the hint, never for retry decisions.
        if (f.kind != .http and f.kind != .remote and f.kind != .incomplete) return false;
        for ([_][]const u8{ "prompt is too long", "maximum context length", "context length exceeded", "context window exceeded", "exceeds the context window", "context_length_exceeded" }) |phrase| {
            if (std.ascii.findIgnoreCase(message, phrase) != null) return true;
        }
        return false;
    }

    pub fn describe(f: Failure, buf: []u8, background: bool) ![]const u8 {
        const label = if (f.code == .context_length_exceeded) "context window exceeded" else if (f.code != .unknown) @tagName(f.code) else @tagName(f.kind);
        const billing = if (f.partial and f.kind != .remote and f.kind != .incomplete) "; attempt may have been billed; cost unknown" else "";
        if (f.kind == .closed) return std.fmt.bufPrint(buf, "{s} {d}{s}", .{ label, f.close_code, billing });
        const message = if (f.status != 0 and f.code == .context_length_exceeded and f.excerpt.len == 0) label else f.excerpt.bytes[0..f.excerpt.len];
        if (f.connection) |hint| {
            const base = std.mem.cutSuffix(u8, message, "/responses") orelse std.mem.cutSuffix(u8, message, "/chat/completions") orelse std.mem.cutSuffix(u8, message, "/messages") orelse message;
            return std.fmt.bufPrint(buf, "cannot connect to {s}: {s}", .{ base, hint });
        }
        const hint = if (f.contextOverflow(message)) recovery else billing;
        var count: [48]u8 = undefined;
        var wait: [24]u8 = undefined;
        const sep = if (f.timeouts > 1) try std.fmt.bufPrint(&count, ": {d} attempts timed out: ", .{f.timeouts}) else if (f.too_long) try std.fmt.bufPrint(&count, ", retry after {s}{s}", .{ m.feedback.duration(&wait, f.retry_after.?), if (message.len == 0) "" else ": " }) else if (message.len == 0) "" else ": ";
        if (f.status != 0) {
            const developer = background and !f.handshake and (f.kind == .http or f.kind == .remote) and f.status == 400;
            return std.fmt.bufPrint(buf, "http {d}{s}{s}{s}{s}", .{ f.status, sep, message, if (developer) " · developer replay" else "", hint });
        }
        return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{ label, sep, message, hint });
    }
};

pub const Decision = union(enum) { stop, incomplete, canceled, too_long, retry: u32 };
pub const default_soft_s = 2700;
pub const default_idle_s = 480;
pub const default_open_timeout_ms = 20_000;
pub const default_silence_timeout_ms = 30 * 60 * 1000;
pub const default_idle_timeout_ms = 300_000; // active request, independent of connection rollover

const timeout_limit = 2;

/// A rejection that no retry or fallback code can change.
pub fn definitive(status: u16) bool {
    return status == 401 or status == 403 or status == 404 or status == 422;
}

pub const Link = struct {
    // On the boot clock: a link also ages while the machine sleeps.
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
    timeouts: u8 = 0,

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
        if (f.timeouts != 0) b.timeouts = f.timeouts;
        // Each of them costs the full idle timeout and may be billed.
        if (effect or !p.enabled or b.used >= p.max_attempts or f.timeouts >= timeout_limit) return .stop;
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
                0 => f.code != .unknown and f.code != .context_length_exceeded,
                else => reset,
            },
            else => false,
        };
        if (!transient and !fallback) return .stop;
        const wire = b.wire;
        if (f.handshake) b.handshake_failures += 1 else b.handshake_failures = 0;
        if (f.empty_ws) b.empty_closes += 1;
        if (fallback or (b.mode == .auto and (b.handshake_failures >= 3 or b.empty_closes >= 2))) b.wire = .sse;
        const asked = if (p.respect_retry_after) f.retry_after else null;
        // Another wire or a full resend does not repeat the refused request.
        if (asked) |v| if (!reset and b.wire == wire and v > @as(u32, p.max_attempts - b.used) *| p.max_delay_ms) return .too_long;
        var delay: f64 = @floatFromInt(@min(p.initial_delay_ms, p.max_delay_ms));
        const limit: f64 = @floatFromInt(p.max_delay_ms);
        for (1..@max(b.used, 1)) |_| delay = @min(limit, delay * p.backoff_factor);
        var ms: u32 = @intFromFloat(delay);
        if (p.jitter) ms = @intCast((@as(u64, random) * (@as(u64, ms) + 1)) >> 32);
        if (asked) |v| ms = @max(ms, @min(v, p.max_delay_ms));
        return .{ .retry = ms };
    }
};
