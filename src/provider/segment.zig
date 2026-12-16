//! One logical request owns one budget across reconnect, replay and fallback.

const std = @import("std");
const codec = @import("codec.zig");
const Wire = codec.Wire;
const Excerpt = @import("common.zig").Excerpt;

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

pub const Failure = struct {
    kind: enum { http, remote, drop, closed, tls, protocol, incomplete, canceled },
    handshake: bool = false,
    empty_ws: bool = false,
    status: u16 = 0,
    code: codec.FailureCode = .unknown,
    retry_after: ?u32 = null,
    close_code: u16 = 1006,
    partial: bool = false,
    excerpt: Excerpt = .{},

    pub const description_limit = 80 + Excerpt.limit;

    pub fn describe(f: Failure, buf: []u8, background: bool) ![]const u8 {
        const label = if (f.code != .unknown) @tagName(f.code) else @tagName(f.kind);
        if (f.kind == .closed) return std.fmt.bufPrint(buf, "{s} {d}", .{ label, f.close_code });
        const message = f.excerpt.bytes[0..f.excerpt.len];
        const sep = if (message.len == 0) "" else ": ";
        if (f.status != 0) {
            const developer = background and !f.handshake and (f.kind == .http or f.kind == .remote) and f.status == 400;
            return std.fmt.bufPrint(buf, "http {d}{s}{s}{s}", .{ f.status, sep, message, if (developer) " · developer replay" else "" });
        }
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ label, sep, message });
    }
};

pub const Decision = union(enum) { stop, incomplete, canceled, retry: u32 };
pub const default_soft_s = 2700;
pub const default_idle_s = 480;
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

fn num(s: []const u8) ?i64 {
    if (s.len == 0 or s.len > 4) return null;
    for (s) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn days(y: i64, month: i64, day: i64) i64 {
    const yr = y - @intFromBool(month <= 2);
    const era = @divFloor(yr, 400);
    const yy = yr - era * 400;
    const mm = month + @as(i64, if (month > 2) -3 else 9);
    return era * 146097 + yy * 365 + @divFloor(yy, 4) - @divFloor(yy, 100) + @divFloor(153 * mm + 2, 5) + day - 1 - 719468;
}

fn date(y: i64, mon: []const u8, day: i64, hms: []const u8) ?i64 {
    if (y < 1601 or y > 9999 or hms.len != 8 or hms[2] != ':' or hms[5] != ':') return null;
    const mo: i64 = for ([_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }, 1..) |s, i| {
        if (std.mem.eql(u8, s, mon)) break @intCast(i);
    } else return null;
    const h = num(hms[0..2]) orelse return null;
    const m = num(hms[3..5]) orelse return null;
    const s = num(hms[6..8]) orelse return null;
    const leap = @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
    if (day < 1 or day > switch (mo) {
        2 => @as(i64, 28) + @intFromBool(leap),
        4, 6, 9, 11 => @as(i64, 30),
        else => @as(i64, 31),
    } or h > 23 or m > 59 or s > 59) return null;
    return days(y, mo, day) * 86400 + h * 3600 + m * 60 + s;
}

pub fn retryAfter(raw: []const u8, wall_s: i64, cap: u32) ?u32 {
    const v = std.mem.trim(u8, raw, " \t");
    if (v.len == 0) return null;
    var seconds: u64 = 0;
    for (v) |b| {
        if (!std.ascii.isDigit(b)) break;
        seconds = seconds *| 10 +| (b - '0');
    } else return @intCast(@min(cap, seconds *| 1000));
    const stamp = stamp: {
        if (v.len == 29 and v[3] == ',' and v[4] == ' ' and v[7] == ' ' and v[11] == ' ' and v[16] == ' ' and std.mem.eql(u8, v[25..], " GMT") and weekday(v[0..3], false))
            break :stamp date(num(v[12..16]) orelse return null, v[8..11], num(v[5..7]) orelse return null, v[17..25]) orelse return null;
        if (std.mem.cut(u8, v, ", ")) |pair| {
            const d = pair[1];
            if (!weekday(pair[0], true) or d.len != 22 or d[2] != '-' or d[6] != '-' or d[9] != ' ' or !std.mem.eql(u8, d[18..], " GMT")) return null;
            const dayno = @divFloor(std.math.clamp(wall_s, days(1601, 1, 1) * 86400, days(9999, 12, 31) * 86400), 86400);
            var year = 1970 + @divFloor(dayno * 400, 146097);
            if (days(year + 1, 1, 1) <= dayno) year += 1;
            if (days(year, 1, 1) > dayno) year -= 1;
            var y = @divFloor(year, 100) * 100 + (num(d[7..9]) orelse return null);
            if (y > year + 50) y -= 100;
            break :stamp date(y, d[3..6], num(d[0..2]) orelse return null, d[10..18]) orelse return null;
        }
        if (v.len == 24 and weekday(v[0..3], false) and v[3] == ' ' and v[7] == ' ' and v[10] == ' ' and v[19] == ' ')
            break :stamp date(num(v[20..24]) orelse return null, v[4..7], num(std.mem.trimStart(u8, v[8..10], " ")) orelse return null, v[11..19]) orelse return null;
        return null;
    };
    return @intCast(@min(@as(i64, cap), @max(0, stamp -| wall_s) *| 1000));
}

fn weekday(v: []const u8, long: bool) bool {
    for ([_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }) |d| if (std.mem.eql(u8, v, if (long) d else d[0..3])) return true;
    return false;
}

test "HTTP 400 naming an expired WS segment retries WS before generic upgrade fallback" {
    const t = std.testing;
    for ([_]codec.FailureCode{ .websocket_connection_limit_reached, .previous_response_not_found }) |c| {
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
