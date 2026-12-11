//! One logical request owns one budget across reconnect, replay and fallback.
const std = @import("std");
const codec = @import("codec.zig");
const Wire = codec.Wire;
pub const Mode = enum { auto, ws, sse };
pub const Policy = struct {
    enabled: bool = true,
    max_attempts: u8 = 8,
    initial_delay_ms: u32 = 1000,
    max_delay_ms: u32 = 30000,
    backoff_factor: f64 = 2,
    jitter: bool = true,
    respect_retry_after: bool = true,
    retry_on_midstream_drop: bool = false,
    pub fn validate(p: Policy) !void {
        if (p.max_attempts == 0 or p.max_attempts > 64 or p.max_delay_ms > 300000 or !std.math.isFinite(p.backoff_factor) or p.backoff_factor < 1) return error.InvalidRetry;
    }
};
pub const Failure = struct { kind: enum { http, remote, drop, closed, tls, protocol, incomplete, canceled }, handshake: bool = false, status: u16 = 0, code: codec.FailureCode = .unknown, retry_after: ?u32 = null, close_code: u16 = 1006, partial: bool = false };
pub const Decision = union(enum) { stop, incomplete, canceled, retry: u32 };
pub const Link = struct {
    opened_ms: ?i64 = null,
    last_ms: i64 = 0,
    soft_s: u32 = 2700,
    idle_s: u32 = 480,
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
        if (f.kind == .incomplete or (f.partial and (!p.retry_on_midstream_drop or effect))) return .incomplete;
        if (effect or !p.enabled or b.used >= p.max_attempts) return .stop;
        const fallback = f.kind == .http and f.handshake and b.mode == .auto and b.wire == .ws and switch (f.status) {
            400, 404, 426, 501 => true,
            else => false,
        };
        const reset = f.code == .websocket_connection_limit_reached or f.code == .previous_response_not_found;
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
                else => f.code != .unknown,
            },
            else => false,
        };
        if (!transient and !fallback) return .stop;
        if (f.handshake) b.handshake_failures += 1 else b.handshake_failures = 0;
        if (fallback or (b.mode == .auto and b.handshake_failures >= 3)) b.wire = .sse;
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
    var it = std.mem.tokenizeAny(u8, v, " ,-");
    var a: [7][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |tok| {
        if (n == a.len) return null;
        a[n] = tok;
        n += 1;
    }
    if (n < 5) return null;
    const valid_day = for ([_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }) |d| {
        if (std.mem.eql(u8, a[0], d)) break true;
    } else false;
    if (!valid_day) return null;
    const stamp = if (n == 6 and std.mem.eql(u8, a[5], "GMT")) blk: {
        var y = num(a[3]) orelse return null;
        if (a[3].len == 2) {
            const approx = 1970 + @divFloor(@divFloor(@max(wall_s, 0), 86400) * 400, 146097);
            y += @divFloor(approx, 100) * 100;
            if (y > approx + 50) y -= 100;
        } else if (a[3].len != 4) return null;
        break :blk date(y, a[2], num(a[1]) orelse return null, a[4]) orelse return null;
    } else if (n == 5) date(num(a[4]) orelse return null, a[1], num(a[2]) orelse return null, a[3]) orelse return null else return null;
    return @intCast(@min(@as(i64, cap), @max(0, stamp -| wall_s) *| 1000));
}
