//! L3 owns configuration. All returned strings live in the caller's startup arena.
const std = @import("std");
const Io = std.Io;
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const mem = std.mem;
pub const skills = @import("skills.zig");

const provider = @import("hanu_provider");
pub const Retry = provider.segment.Policy;
const RetryPatch = struct {
    enabled: ?bool = null,
    max_attempts: ?u8 = null,
    initial_delay_ms: ?u32 = null,
    max_delay_ms: ?u32 = null,
    backoff_factor: ?f64 = null,
    jitter: ?bool = null,
    respect_retry_after: ?bool = null,
    retry_on_midstream_drop: ?bool = null,
};
pub const Transport = provider.segment.Mode;

// Configuration validates names only. The interactive frontend resolves them.
fn themeName(name: []const u8) ![]const u8 {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return error.InvalidTheme;
    for (name[1..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return error.InvalidTheme;
    return name;
}

// Keep the winning value in its original unit until the window is final.
const SoftBudget = union(enum) {
    off,
    tokens: u64,
    ratio: []const u8, // Fractional digits borrow the JSON arena, environment or argv through resolve.

    fn digits(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isDigit(c)) return false;
        return text.len != 0;
    }

    fn parse(text: []const u8) !SoftBudget {
        if (mem.eql(u8, text, "0")) return .off;
        if (mem.cutPrefix(u8, text, "0.")) |fraction| {
            if (!digits(fraction) or mem.allEqual(u8, fraction, '0')) return error.InvalidConfig;
            return .{ .ratio = fraction };
        }
        if (!digits(text) or text[0] == '0') return error.InvalidConfig;
        return .{ .tokens = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidConfig };
    }

    fn resolve(b: SoftBudget, window: u64) !u64 {
        return switch (b) {
            .off => 0,
            .tokens => |n| if (window != 0 and n > window) error.InvalidConfig else n,
            .ratio => |fraction| blk: {
                if (window == 0) return error.InvalidConfig;
                // Long multiplication keeps carry < window; only the last discarded digit rounds.
                var carry: u128 = 0;
                var tenth: u8 = 0;
                var it = mem.reverseIterator(fraction);
                while (it.next()) |c| {
                    const product = @as(u128, window) * (c - '0') + carry;
                    tenth = @intCast(product % 10);
                    carry = product / 10;
                }
                const n = @as(u64, @intCast(carry)) + @intFromBool(tenth >= 5);
                if (n == 0 or n >= window) return error.InvalidConfig;
                break :blk n;
            },
        };
    }
};

const Patch = struct {
    // An absent key inherits; explicit null and JSON byte arrays are not names.
    theme: struct {
        value: ?[]const u8 = null,

        pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            if (try source.peekNextTokenType() != .string) return error.InvalidEnumTag;
            const name = try std.json.innerParse([]const u8, a, source, options);
            return .{ .value = themeName(name) catch return error.InvalidEnumTag };
        }
    } = .{},
    base_url: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    model: ?[]const u8 = null,
    context_window: ?u64 = null,
    context_budget: struct {
        value: ?SoftBudget = null,

        // Parse the numeric lexeme, not a coerced string, exponent or null.
        pub fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) !@This() {
            const token = source.next() catch return error.InvalidEnumTag;
            if (token != .number) return error.InvalidEnumTag;
            return .{ .value = SoftBudget.parse(token.number) catch return error.InvalidEnumTag };
        }
    } = .{},
    transport: ?Transport = null,
    reasoning_effort: ?[]const u8 = null,
    store: ?bool = null,
    ws_soft_ttl_s: ?u32 = null,
    ws_idle_ttl_s: ?u32 = null,
    extra_headers: ?std.json.Value = null,
    skills_dirs: ?[]const []const u8 = null,
    retry: RetryPatch = .{},
};
const Settings = struct {
    theme: []const u8 = "main",
    base_url: []const u8 = "http://127.0.0.1:8317/v1",
    api_key_env: []const u8 = "HANU_API_KEY",
    model: []const u8 = "gpt-5.4",
    context_window: u64 = 0,
    context_budget: u64 = 0,
    transport: Transport = .auto,
    reasoning_effort: []const u8 = "medium",
    store: bool = false,
    ws_soft_ttl_s: u32 = provider.segment.default_soft_s,
    ws_idle_ttl_s: u32 = provider.segment.default_idle_s,
    extra_headers: []const std.http.Header = &.{},
    skills_dirs: []const []const u8 = &.{ "~/.agents/skills", ".hanu/skills" },
    retry: Retry = .{},

    fn read(s: *Settings, arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, budget: *SoftBudget) !void {
        const bytes = dir.readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const patch = std.json.parseFromSliceLeaky(Patch, arena, bytes, .{}) catch |err| switch (err) {
            error.InvalidEnumTag => return error.InvalidConfig,
            else => return err,
        };
        if (patch.theme.value) |name| s.theme = name;
        if (patch.context_budget.value) |v| budget.* = v;
        inline for (.{ "base_url", "api_key_env", "model", "context_window", "transport", "skills_dirs", "reasoning_effort", "store", "ws_soft_ttl_s", "ws_idle_ttl_s" }) |k|
            if (@field(patch, k)) |v| {
                @field(s, k) = v;
            };
        if (patch.extra_headers) |obj| try s.headers(arena, obj);
        inline for (@typeInfo(RetryPatch).@"struct".field_names) |k|
            if (@field(patch.retry, k)) |v| {
                @field(s.retry, k) = v;
            };
    }
    fn headers(s: *Settings, a: Allocator, obj: std.json.Value) !void {
        if (obj != .object) return error.InvalidHeader;
        var list: std.ArrayList(std.http.Header) = .empty;
        try list.appendSlice(a, s.extra_headers);
        var it = obj.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) return error.InvalidHeader;
            const h: std.http.Header = .{ .name = kv.key_ptr.*, .value = kv.value_ptr.string };
            try provider.transport.validateHeader(h);
            if (h.name.len + h.value.len > 8192) return error.InvalidHeader;
            for (list.items) |*prior| {
                if (std.ascii.eqlIgnoreCase(prior.name, h.name)) {
                    prior.* = h;
                    break;
                }
            } else {
                if (list.items.len >= 64) return error.TooManyHeaders;
                try list.append(a, h);
            }
        }
        s.extra_headers = list.items;
    }
};

pub const Endpoints = struct { http: []const u8, ws: []const u8 };
pub fn endpoints(arena: Allocator, url: []const u8) !Endpoints {
    if (url.len > 4096) return error.InvalidBaseUrl;
    for (url) |b| if (b <= 0x20 or b == 0x7f or b == '\\') return error.InvalidBaseUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if ((!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    // Uri.parse preserves the encoded path; don't resolve '/responses' against the host root.
    var path = mem.trimEnd(u8, uri.path.percent_encoded, "/");
    while (mem.cutSuffix(u8, path, "/responses")) |prefix| path = mem.trimEnd(u8, prefix, "/");
    uri.path = .{ .percent_encoded = try arena.print("{s}/responses", .{path}) };
    uri.scheme = if (tls) "https" else "http";
    const http = try arena.print("{f}", .{uri});
    if (http.len > 4096) return error.InvalidBaseUrl;
    uri.scheme = if (tls) "wss" else "ws";
    return .{ .http = http, .ws = try arena.print("{f}", .{uri}) };
}

pub const Config = struct {
    settings: Settings,
    urls: Endpoints,
    config_dir: ?[]const u8,
    session_root: ?[]const u8, // No persistent sessions without an absolute data home.
    home: []const u8,
};

fn parseBool(v: []const u8) !bool {
    if (mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return error.InvalidBoolean;
}
fn parseTransport(v: []const u8) !Transport {
    return std.meta.stringToEnum(Transport, v) orelse error.InvalidTransport;
}
fn absolute(env: *const Env, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (Io.Dir.path.isAbsolute(v)) v else null;
}

pub fn load(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8) !Config {
    const home = absolute(env, "HOME") orelse "";
    var s: Settings = .{};
    var budget: SoftBudget = .off;
    const config_dir = if (absolute(env, "XDG_CONFIG_HOME")) |root|
        try Io.Dir.path.join(arena, &.{ root, "hanu" })
    else if (home.len != 0)
        try Io.Dir.path.join(arena, &.{ home, ".config/hanu" })
    else
        null;
    if (config_dir) |dir| try s.read(arena, io, project, try Io.Dir.path.join(arena, &.{ dir, "config.json" }), &budget);
    try s.read(arena, io, project, ".hanu/config.json", &budget);
    s.base_url = env.get("HANU_BASE_URL") orelse s.base_url;
    s.api_key_env = env.get("HANU_API_KEY_ENV") orelse s.api_key_env;
    s.model = env.get("HANU_MODEL") orelse s.model;
    if (env.get("HANU_CONTEXT_WINDOW")) |v| s.context_window = try std.fmt.parseUnsigned(u64, v, 10);
    if (env.get("HANU_CONTEXT_BUDGET")) |v| budget = try SoftBudget.parse(v);
    if (env.get("HANU_THEME")) |v| s.theme = try themeName(v);
    if (env.get("HANU_TRANSPORT")) |v| s.transport = try parseTransport(v);
    if (env.get("HANU_AUTO_RETRY")) |v| s.retry.enabled = try parseBool(v);
    if (env.get("HANU_RETRY_MAX")) |v| s.retry.max_attempts = try std.fmt.parseUnsigned(u8, v, 10);
    if (env.get("HANU_RETRY_MAX_DELAY_MS")) |v| s.retry.max_delay_ms = try std.fmt.parseUnsigned(u32, v, 10);

    s.reasoning_effort = env.get("HANU_REASONING_EFFORT") orelse s.reasoning_effort;
    if (env.get("HANU_STORE")) |v| s.store = try parseBool(v);
    if (env.get("HANU_WS_SOFT_TTL_S")) |v| s.ws_soft_ttl_s = try std.fmt.parseUnsigned(u32, v, 10);
    if (env.get("HANU_WS_IDLE_TTL_S")) |v| s.ws_idle_ttl_s = try std.fmt.parseUnsigned(u32, v, 10);
    if (env.get("HANU_EXTRA_HEADERS")) |v| try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}));
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        const arg = flags[i];
        if (mem.eql(u8, arg, "--auto-retry") or mem.eql(u8, arg, "--no-auto-retry")) {
            s.retry.enabled = mem.eql(u8, arg, "--auto-retry");
            continue;
        }
        if (mem.eql(u8, arg, "--store") or mem.eql(u8, arg, "--no-store")) {
            s.store = mem.eql(u8, arg, "--store");
            continue;
        }
        i += 1;
        if (i >= flags.len) return if (mem.eql(u8, arg, "--theme")) error.InvalidTheme else error.MissingOptionValue;
        const v = flags[i];
        if (mem.eql(u8, arg, "--retry-max")) {
            s.retry.max_attempts = try std.fmt.parseUnsigned(u8, v, 10);
        } else if (mem.eql(u8, arg, "--retry-max-delay-ms")) {
            s.retry.max_delay_ms = try std.fmt.parseUnsigned(u32, v, 10);
        } else if (mem.eql(u8, arg, "--base-url")) {
            s.base_url = v;
        } else if (mem.eql(u8, arg, "--model")) {
            s.model = v;
        } else if (mem.eql(u8, arg, "--context-window")) {
            s.context_window = try std.fmt.parseUnsigned(u64, v, 10);
        } else if (mem.eql(u8, arg, "--context-budget")) {
            budget = try SoftBudget.parse(v);
        } else if (mem.eql(u8, arg, "--api-key-env")) {
            s.api_key_env = v;
        } else if (mem.eql(u8, arg, "--theme")) {
            s.theme = try themeName(v);
        } else if (mem.eql(u8, arg, "--transport")) {
            s.transport = try parseTransport(v);
        } else if (mem.eql(u8, arg, "--reasoning-effort")) {
            s.reasoning_effort = v;
        } else if (mem.eql(u8, arg, "--ws-soft-ttl-s")) {
            s.ws_soft_ttl_s = try std.fmt.parseUnsigned(u32, v, 10);
        } else if (mem.eql(u8, arg, "--ws-idle-ttl-s")) {
            s.ws_idle_ttl_s = try std.fmt.parseUnsigned(u32, v, 10);
        } else if (mem.eql(u8, arg, "--extra-headers")) {
            try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}));
        } else return error.UnknownOption;
    }
    s.context_budget = try budget.resolve(s.context_window);
    try s.retry.validate();
    if (s.ws_soft_ttl_s == 0 or s.ws_idle_ttl_s == 0 or std.meta.stringToEnum(enum { none, minimal, low, medium, high, xhigh, max }, s.reasoning_effort) == null) return error.InvalidConfig;
    if (s.model.len == 0 or s.api_key_env.len == 0 or mem.findAny(u8, s.api_key_env, "=\x00") != null) return error.InvalidConfig;
    const urls = try endpoints(arena, s.base_url);
    return .{ .settings = s, .urls = urls, .home = home, .config_dir = config_dir, .session_root = try sessionRoot(arena, io, project, env) };
}
pub fn sessionRoot(arena: Allocator, io: Io, project: Io.Dir, env: *const Env) !?[]const u8 {
    const dir = absolute(env, "XDG_DATA_HOME") orelse try Io.Dir.path.join(arena, &.{ absolute(env, "HOME") orelse return null, ".local/share" });
    const canon = try project.realPathFileAlloc(io, ".", arena);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon, &digest, .{});
    return try Io.Dir.path.join(arena, &.{ dir, "hanu/sessions", &std.fmt.bytesToHex(digest, .lower) });
}

test {
    _ = skills;
    _ = @import("config_test.zig");
}
