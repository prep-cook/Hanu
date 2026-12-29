//! Shared HTTP primitives for model requests and one-shot catalog GETs.
const std = @import("std");
const A = std.mem.Allocator;
const Client = std.http.Client;
const seg = @import("segment.zig");

pub const Api = union(enum) {
    responses,
    chat_completions: @import("common.zig").Profile,
    messages,

    pub fn billsWrites(api: Api) bool {
        return api == .messages or (api == .chat_completions and api.chat_completions == .kimi);
    }

    /// User-Agent overrides must occupy the standard header slot, not an extra header.
    pub fn appendHeaders(api: Api, a: A, headers: *std.ArrayList(std.http.Header), key: []const u8, extra: []const std.http.Header, default_agent: []const u8) ![]const u8 {
        var agent = default_agent;
        for (extra) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "User-Agent")) agent = h.value else try headers.append(a, h);
        }
        if (api == .messages) {
            try headers.appendSlice(a, &.{
                .{ .name = "x-api-key", .value = key },
                .{ .name = "anthropic-version", .value = "2023-06-01" },
            });
        } else try headers.append(a, .{ .name = "Authorization", .value = try a.print("Bearer {s}", .{key}) });
        return agent;
    }

    pub fn mode(api: Api, requested: seg.Mode, store: bool) !seg.Mode {
        return switch (api) {
            .responses => requested,
            .chat_completions, .messages => if (requested == .ws or store) error.InvalidConfig else .sse,
        };
    }

    pub fn routeParts(api: Api) struct { api: []const u8, profile: ?[]const u8 } {
        return switch (api) {
            .responses => .{ .api = "responses", .profile = null },
            .chat_completions => |profile| .{ .api = "chat_completions", .profile = @tagName(profile) },
            .messages => .{ .api = "messages", .profile = null },
        };
    }
};

pub const Endpoints = struct { base: []const u8, http: []const u8 };

const responses_path = "/responses";
const completions_path = "/chat/completions";
const messages_path = "/messages";

fn stripApiSuffixes(raw: []const u8) []const u8 {
    var path = std.mem.trimEnd(u8, raw, "/");
    while (std.mem.cutSuffix(u8, path, responses_path) orelse
        std.mem.cutSuffix(u8, path, completions_path) orelse
        std.mem.cutSuffix(u8, path, messages_path)) |prefix|
    {
        path = std.mem.trimEnd(u8, prefix, "/");
    }
    return path;
}

/// Strip trailing endpoint suffixes (`/responses`, `/chat/completions`, `/messages`) and
/// slashes from the path portion of `url`, matching `endpoints()`.
pub fn baseUrl(url: []const u8) []const u8 {
    if (std.mem.find(u8, url, "://")) |scheme_end| {
        const auth_start = scheme_end + 3;
        const rel = std.mem.findScalar(u8, url[auth_start..], '/') orelse return url;
        const path_start = auth_start + rel;
        return url[0 .. path_start + stripApiSuffixes(url[path_start..]).len];
    }
    return stripApiSuffixes(url);
}

pub fn endpoints(arena: A, url: []const u8, api: Api) !Endpoints {
    if (url.len > 4096) return error.InvalidBaseUrl;
    for (url) |b| if (b <= 0x20 or b == 0x7f or b == '\\') return error.InvalidBaseUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if ((!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    // Preserve encoded proxy paths, even when the trusted URL includes an API suffix.
    var path = stripApiSuffixes(uri.path.percent_encoded);
    if (api == .messages and !std.mem.endsWith(u8, path, "/v1")) path = try arena.print("{s}/v1", .{path});
    const suffix: []const u8 = switch (api) {
        .responses => responses_path,
        .chat_completions => completions_path,
        .messages => messages_path,
    };
    uri.path = .{ .percent_encoded = try arena.print("{s}{s}", .{ path, suffix }) };
    uri.scheme = if (tls) "https" else "http";
    const http = try arena.print("{f}", .{uri});
    if (http.len > 4096) return error.InvalidBaseUrl;
    return .{ .base = http[0 .. http.len - suffix.len], .http = http };
}

pub fn validateKey(key: []const u8) error{InvalidCredential}!void {
    if (key.len == 0 or key.len > 8192) return error.InvalidCredential;
    for (key) |b| if (b < 33 or b >= 127) return error.InvalidCredential;
}

pub fn validateHeader(h: std.http.Header) !void {
    if (h.name.len == 0) return error.InvalidHeader;
    for (h.name) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return error.InvalidHeader;
    for (h.value) |b| if (b < 32 or b == 127) return error.InvalidHeader;
    for ([_][]const u8{ "host", "authorization", "x-api-key", "anthropic-version", "content-length", "transfer-encoding", "connection", "upgrade", "accept", "accept-encoding", "content-type" }) |k| if (std.ascii.eqlIgnoreCase(k, h.name)) return error.ReservedHeader;
    if (std.ascii.startsWithIgnoreCase(h.name, "sec-websocket-")) return error.ReservedHeader;
}

pub const Opened = struct {
    arena: std.heap.ArenaAllocator,
    req: Client.Request,
    head: Client.Response.Head,

    pub fn close(o: *Opened, a: A) void {
        o.req.connection.?.closing = true;
        o.req.deinit();
        o.arena.deinit();
        a.destroy(o);
    }
};

pub fn isContentType(head: Client.Response.Head, expected: []const u8) bool {
    var mime = std.mem.splitScalar(u8, head.content_type orelse return false, ';');
    return head.content_encoding == .identity and std.ascii.eqlIgnoreCase(std.mem.trim(u8, mime.first(), " \t"), expected);
}

/// Preserve duplicate headers: transport takes the last, catalog the last valid one.
pub fn nextRetryAfter(it: *std.http.HeaderIterator, io: std.Io, cap: u32) ?struct { now: i64, ms: ?u32 } {
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "Retry-After")) {
        const now = @divFloor(std.Io.Clock.real.now(io).toMilliseconds(), 1000);
        return .{ .now = now, .ms = retryAfter(h.value, now, cap) };
    };
    return null;
}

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
    if (v.len != 29 or !weekday(v[0..3]) or !std.mem.eql(u8, v[3..5], ", ") or
        v[7] != ' ' or v[11] != ' ' or v[16] != ' ' or !std.mem.eql(u8, v[25..], " GMT")) return null;
    const stamp = date(num(v[12..16]) orelse return null, v[8..11], num(v[5..7]) orelse return null, v[17..25]) orelse return null;
    return @intCast(@min(@as(i64, cap), @max(0, stamp -| wall_s) *| 1000));
}

fn weekday(v: []const u8) bool {
    for ([_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }) |d| if (std.mem.eql(u8, v, d)) return true;
    return false;
}
