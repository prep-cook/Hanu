//! L3 owns configuration. All returned strings live in the caller's startup arena.

const std = @import("std");
const Io = std.Io;
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const mem = std.mem;
pub const files = @import("files.zig");

pub const credentials = @import("credentials.zig");
pub const auth = @import("auth.zig");
pub const advisor = @import("advisor.zig");
pub const models = @import("models.zig");
pub const CatalogDiagnostic = models.CatalogDiagnostic;

pub const default_aa_env = "ARTIFICIAL_ANALYSIS_API_KEY";
pub const mcp = @import("mcp.zig");
pub const skills = @import("skills.zig");

const provider = @import("hanu_provider");
pub const Retry = provider.segment.Policy;

const task = @import("hanu_model").task;

fn unsignedDecimal(text: []const u8) !u64 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidConfig;
    return std.fmt.parseUnsigned(u64, text, 10) catch error.InvalidConfig;
}

fn sizeString(text: []const u8) !u64 {
    inline for (.{ "KiB", "MiB", "GiB" }, 1..) |unit, power| {
        if (mem.cutSuffix(u8, text, unit)) |n| {
            const count = try unsignedDecimal(mem.trimEnd(u8, n, " "));
            return std.math.mul(u64, count, 1 << (power * 10)) catch error.InvalidConfig;
        }
    }
    return error.InvalidConfig;
}

fn Leaf(comptime count: bool) type {
    return struct {
        value: ?u64 = null,

        pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const n = switch (try source.peekNextTokenType()) {
                .number => blk: {
                    const token = try source.next();
                    if (token != .number) return error.InvalidEnumTag;
                    break :blk unsignedDecimal(token.number) catch return error.InvalidEnumTag;
                },
                .string => if (count) return error.InvalidEnumTag else sizeString(try std.json.innerParse([]const u8, a, source, options)) catch return error.InvalidEnumTag,
                else => return error.InvalidEnumTag,
            };
            if (count and n > std.math.maxInt(u32)) return error.InvalidEnumTag;
            return .{ .value = n };
        }
    };
}

const BackgroundPatch = struct {
    max_tasks: Leaf(true) = .{},
    auto_limit: Leaf(true) = .{},
    archive_max: Leaf(false) = .{},
    archive_total: Leaf(false) = .{},
};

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
pub const Language = @import("hanu_model").Language;

// Configuration validates names only. The interactive frontend resolves them.
fn themeName(name: []const u8) ![]const u8 {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return error.InvalidTheme;
    for (name[1..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return error.InvalidTheme;
    return name;
}

// Keep the winning value in its original unit until the window is final.
pub const SoftBudget = union(enum) {
    off,
    tokens: u64,
    ratio: []const u8, // Fractional digits borrow the JSON arena, environment or argv through resolve.

    fn digits(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isDigit(c)) return false;
        return text.len != 0;
    }

    pub fn parse(text: []const u8) !SoftBudget {
        if (mem.eql(u8, text, "0")) return .off;
        if (mem.cutPrefix(u8, text, "0.")) |fraction| {
            if (!digits(fraction) or mem.allEqual(u8, fraction, '0')) return error.InvalidConfig;
            return .{ .ratio = fraction };
        }
        if (!digits(text) or text[0] == '0') return error.InvalidConfig;
        return .{ .tokens = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidConfig };
    }

    pub fn resolve(b: SoftBudget, window: u64) !u64 {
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

// Each assignment belongs to the effective model of its own layer, not an argv position.
const Layer = struct {
    id: []const u8 = "",
    window: ?u64 = null,
    budget: ?SoftBudget = null,
    effort: ?[]const u8 = null,
};

const Patch = struct {
    aa_api_key_env: ?[]const u8 = null,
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
    worker_api_key_env: ?[]const u8 = null,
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
    language: ?Language = null,
    reasoning_effort: ?[]const u8 = null,
    store: ?bool = null,
    handoff_note: ?bool = null,
    ws_soft_ttl_s: ?u32 = null,
    ws_idle_ttl_s: ?u32 = null,
    mcp_servers: ?std.json.Value = null,
    extra_headers: ?std.json.Value = null,
    skills_dirs: ?[]const []const u8 = null,
    background: BackgroundPatch = .{},
    retry: RetryPatch = .{},
};

/// `locale`: no layer set `language`, so the run read LC_ALL, LC_MESSAGES or LANG.
const Source = enum { default, @"models.json", user, project, env, flag, locale };

fn keyIndex(comptime name: []const u8) usize {
    for (keys, 0..) |key, i| if (mem.eql(u8, key.name, name)) return i;
    @compileError("unknown setting: " ++ name);
}

fn environment(env: *const Env, comptime name: []const u8) ?[]const u8 {
    return env.get(keys[comptime keyIndex(name)].env.?);
}

const Settings = struct {
    sources: [keys.len]Source = @splat(.default),
    theme: []const u8 = "main",
    /// Unset: a run takes it from the locale (`localeLanguage`).
    language: ?Language = null,
    base_url: []const u8 = "http://127.0.0.1:8317/v1",
    api_key_env: []const u8 = "HANU_API_KEY",
    worker_api_key_env: ?[]const u8 = null,
    aa_api_key_env: []const u8 = default_aa_env,
    model: []const u8 = "gpt-5.4",
    context_window: u64 = 0,
    context_budget: u64 = 0,
    transport: Transport = .auto,
    reasoning_effort: []const u8 = "medium",
    store: bool = false,
    handoff_note: bool = false,
    ws_soft_ttl_s: u32 = provider.segment.default_soft_s,
    ws_idle_ttl_s: u32 = provider.segment.default_idle_s,
    mcp_servers: []const mcp.Server = &.{},
    extra_headers: []const std.http.Header = &.{},
    skills_dirs: []const []const u8 = &.{ "~/.agents/skills", ".hanu/skills" },
    background: task.Policy = .{},
    retry: Retry = .{},

    fn assign(s: *Settings, comptime name: []const u8, source: Source, value: anytype) void {
        if (comptime mem.cutPrefix(u8, name, "retry.")) |sub| {
            @field(s.retry, sub) = value;
        } else if (comptime mem.cutPrefix(u8, name, "background.")) |sub| {
            @field(s.background, sub) = value;
        } else @field(s, name) = value;
        s.sources[comptime keyIndex(name)] = source;
    }

    fn subset(comptime names: anytype, arena: Allocator, bytes: []const u8) !Patch {
        const obj = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
        if (obj != .object) return error.InvalidConfig;
        var patch: Patch = .{};
        inline for (names) |name| if (obj.object.get(name)) |v| {
            @field(patch, name) = try std.json.parseFromValueLeaky(@FieldType(Patch, name), arena, v, .{});
        };
        return patch;
    }

    fn readFile(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8) !?[]const u8 {
        // Nonblocking open avoids hanging on a FIFO before stat checks the file kind,
        // while preserving symlinked dotfiles (e.g. NixOS or GNU Stow).
        const fd = std.posix.openat(dir.handle, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(io);
        const st = try file.stat(io);
        if (st.kind != .file) return error.UnsafeFile;
        if (st.size > max_file) return error.FileTooLarge;
        var reader = file.reader(io, &.{});
        return reader.interface.allocRemaining(arena, .limited(max_file + 1)) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            error.StreamTooLong => return error.FileTooLarge,
            error.OutOfMemory => |e| return e,
        };
    }

    fn read(s: *Settings, arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, layer: *Layer, target: Target, options: ResolveOptions) !void {
        const preview = if (options.preview != null and options.preview.?.options.target == target) options.preview else null;
        const staged = if (preview) |p| p.options.config_json else null;
        const bytes = staged orelse (try readFile(arena, io, dir, path)) orelse return;
        if (bytes.len > max_file) return error.InvalidConfig;
        if (preview) |p| p.raw = bytes;
        try s.apply(arena, bytes, layer, target == .user, options.purpose);
    }

    pub fn credentialNames(s: *const Settings) [3][]const u8 {
        return .{ default_aa_env, s.aa_api_key_env, s.api_key_env };
    }

    fn apply(s: *Settings, arena: Allocator, bytes: []const u8, layer: *Layer, user: bool, purpose: Purpose) !void {
        // Diagnostics parse only what they consume; a broken run budget or AA
        // configuration must not disable the local index or transport probe.
        const patch = switch (purpose) {
            .run => std.json.parseFromSliceLeaky(Patch, arena, bytes, .{}),
            .models => subset(.{ "base_url", "api_key_env", "aa_api_key_env", "extra_headers", "model" }, arena, bytes),
            .mcp => subset(.{"mcp_servers"}, arena, bytes),
            .skills => subset(.{"skills_dirs"}, arena, bytes),
            .probe => subset(.{ "base_url", "api_key_env", "extra_headers", "model", "transport", "reasoning_effort", "store" }, arena, bytes),
        } catch |err| switch (err) {
            error.InvalidEnumTag => return error.InvalidConfig,
            else => return err,
        };
        // Repo-controlled config must not choose the request destination, credentials or executable.
        if (!user) inline for (.{ "base_url", "api_key_env", "extra_headers", "aa_api_key_env", "worker_api_key_env", "mcp_servers" }) |k|
            if (@field(patch, k) != null) return error.InvalidConfig;
        const source: Source = if (user) .user else .project;
        if (patch.mcp_servers) |v| s.assign("mcp_servers", source, try mcp.parse(arena, v));
        if (patch.theme.value) |name| s.assign("theme", source, name);
        layer.* = .{
            .id = patch.model orelse s.model,
            .budget = patch.context_budget.value,
            .window = patch.context_window,
            .effort = patch.reasoning_effort,
        };
        inline for (.{ "base_url", "api_key_env", "worker_api_key_env", "aa_api_key_env", "model", "transport", "language", "skills_dirs", "store", "handoff_note", "ws_soft_ttl_s", "ws_idle_ttl_s" }) |k|
            if (@field(patch, k)) |v| s.assign(k, source, v);
        if (patch.extra_headers) |obj| try s.headers(arena, obj, source);
        inline for (@typeInfo(BackgroundPatch).@"struct".field_names) |k|
            if (@field(patch.background, k).value) |v| s.assign("background." ++ k, source, @as(@FieldType(task.Policy, k), @intCast(v)));
        inline for (@typeInfo(RetryPatch).@"struct".field_names) |k|
            if (@field(patch.retry, k)) |v| s.assign("retry." ++ k, source, v);
    }

    fn headers(s: *Settings, a: Allocator, obj: std.json.Value, source: Source) !void {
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
        s.assign("extra_headers", source, list.items);
    }
};

pub const Config = struct {
    settings: Settings,
    directory: models.Directory,
    cache_dir: ?files.Path,
    api: provider.transport.Api = .responses,
    trusted_api: ?provider.transport.Api = null,
    urls: provider.transport.Endpoints,
    config_dir: ?[]const u8,
    session_root: ?[]const u8, // No persistent sessions without an absolute data home.
    home: []const u8,

    /// Caller closes the private Hanu directory. Return null if it is unavailable.
    pub fn openCacheDir(cfg: *const Config, io: Io) Io.Cancelable!?Io.Dir {
        const path = cfg.cache_dir orelse return null;
        // The XDG root may not exist yet. Never create HOME itself.
        if (mem.eql(u8, path.relative, "hanu")) {
            _ = Io.Dir.cwd().createDirPathStatus(io, path.root, .fromMode(0o700)) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return null,
            };
        }
        return @import("cache.zig").open(io, path, true) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => null,
        };
    }
};

fn parseBool(v: []const u8) !bool {
    if (mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return error.InvalidBoolean;
}

pub const Limits = @import("hanu_model").Limits;

pub fn maxTurns(text: []const u8) !u32 {
    if (!SoftBudget.digits(text)) return error.InvalidConfig;
    const n = std.fmt.parseUnsigned(u32, text, 10) catch return error.InvalidConfig;
    if (n == 0 or n > 10000) return error.InvalidConfig;
    return n;
}

pub fn maxCost(text: []const u8) !u64 {
    const whole, const fraction = mem.cutScalar(u8, text, '.') orelse .{ text, "" };
    if (!SoftBudget.digits(whole) or fraction.len > 6 or (whole.len != text.len and !SoftBudget.digits(fraction))) return error.InvalidConfig;
    const dollars = std.fmt.parseUnsigned(u64, whole, 10) catch return error.InvalidConfig;
    const units = std.math.mul(u64, dollars, 1000000) catch return error.InvalidConfig;
    const part = if (fraction.len == 0) 0 else std.fmt.parseUnsigned(u64, fraction, 10) catch unreachable;
    const n = std.math.add(u64, units, part * std.math.pow(u64, 10, 6 - fraction.len)) catch return error.InvalidConfig;
    if (n == 0) return error.InvalidConfig;
    return n;
}

pub fn duration(text: []const u8) !u64 {
    if (text.len < 2 or text[0] == '0') return error.InvalidDuration;
    const unit: u64 = switch (text[text.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        'w' => 7 * 86400,
        else => return error.InvalidDuration,
    };
    const digits = text[0 .. text.len - 1];
    if (!SoftBudget.digits(digits)) return error.InvalidDuration;
    const n = std.fmt.parseUnsigned(u64, digits, 10) catch return error.InvalidDuration;
    return std.math.mul(u64, n, unit) catch error.InvalidDuration;
}

pub fn timeoutMs(text: []const u8) !u64 {
    return std.math.mul(u64, try duration(text), 1000) catch error.InvalidDuration;
}

pub fn runLimits(env: *const Env, cli: Limits) !Limits {
    var l = cli;
    if (l.max_turns == null) if (env.get("HANU_MAX_TURNS")) |v| {
        l.max_turns = if (mem.eql(u8, v, "0")) 0 else maxTurns(v) catch return error.HANU_MAX_TURNS;
    };
    if (l.max_cost_microusd == null) if (env.get("HANU_MAX_COST")) |v| {
        l.max_cost_microusd = if (mem.eql(u8, v, "0")) 0 else maxCost(v) catch return error.HANU_MAX_COST;
    };
    if (l.timeout_ms == null) if (env.get("HANU_TIMEOUT")) |v| {
        l.timeout_ms = if (mem.eql(u8, v, "0s")) 0 else timeoutMs(v) catch return error.HANU_TIMEOUT;
    };
    if (!l.hard) if (env.get("HANU_HARD_LIMITS")) |v| {
        l.hard = parseBool(v) catch return error.HANU_HARD_LIMITS;
    };
    if (l.hard and (l.max_turns == 0 or l.max_cost_microusd == 0 or l.timeout_ms == 0)) return error.BudgetExhausted;
    return l;
}

/// The interface language the locale asks for. The first nonempty of
/// `LC_ALL`, `LC_MESSAGES` and `LANG` decides: `zh_TW`, `zh_HK` and `zh_Hant`
/// give zh-TW, any other `zh` gives zh-CN, everything else English.
pub fn localeLanguage(env: *const Env) Language {
    const locale = for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        if (env.get(name)) |v| if (v.len != 0) break v;
    } else return .en;
    // Language, then script or territory: `zh`, `zh_TW.UTF-8`, `zh_Hant_HK`, `zh-Hant`.
    var parts = mem.tokenizeAny(u8, mem.sliceTo(mem.sliceTo(locale, '.'), '@'), "_-");
    if (!mem.eql(u8, parts.next() orelse return .en, "zh")) return .en;
    const next = parts.next() orelse return .@"zh-CN";
    for ([_][]const u8{ "TW", "HK", "Hant" }) |traditional| if (mem.eql(u8, next, traditional)) return .@"zh-TW";
    return .@"zh-CN";
}

fn parseTransport(v: []const u8) !Transport {
    return std.meta.stringToEnum(Transport, v) orelse error.InvalidTransport;
}

fn absolute(env: *const Env, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (Io.Dir.path.isAbsolute(v)) v else null;
}

const Purpose = enum { run, probe, skills, models, mcp };

const Preview = struct {
    options: ExplainOptions,
    raw: []const u8 = "{}",
};

pub const ResolveOptions = struct {
    preview: ?*Preview = null,
    purpose: Purpose,
    catalog_id: ?[]const u8 = null,
    /// On InvalidModelsCatalog, receives raw and escaped text owned by the resolve arena.
    diagnostic: ?*?CatalogDiagnostic = null,

    pub const run: ResolveOptions = .{ .purpose = .run };
    pub const probe: ResolveOptions = .{ .purpose = .probe };
    pub const skills: ResolveOptions = .{ .purpose = .skills };
    pub const models: ResolveOptions = .{ .purpose = .models };
    pub const mcp: ResolveOptions = .{ .purpose = .mcp };
};
const max_file = 64 * 1024;

fn location(env: *const Env, key: []const u8, home: []const u8, fallback: []const u8) ?files.Path {
    if (absolute(env, key)) |root| return .{ .root = root, .relative = "hanu" };
    return if (home.len != 0) .{ .root = home, .relative = fallback } else null;
}

pub fn resolve(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, options: ResolveOptions) !Config {
    const purpose = options.purpose;
    const home = absolute(env, "HOME") orelse "";
    var s: Settings = .{};
    var layers = std.EnumArray(Source, Layer).initFill(.{});
    const cli = layers.getPtr(.flag);
    const user = location(env, "XDG_CONFIG_HOME", home, ".config/hanu");
    const config_dir = if (user) |path| try Io.Dir.path.join(arena, &.{ path.root, path.relative }) else null;
    if (config_dir) |dir| try s.read(arena, io, project, try Io.Dir.path.join(arena, &.{ dir, "config.json" }), layers.getPtr(.user), .user, options);
    const user_model = s.model;
    try s.read(arena, io, project, ".hanu/config.json", layers.getPtr(.project), .project, options);
    if (purpose == .skills or purpose == .mcp) return .{
        .settings = s,
        .directory = .empty,
        .cache_dir = null,
        .urls = try provider.transport.endpoints(arena, s.base_url, .responses),
        .home = home,
        .config_dir = config_dir,
        .session_root = null,
    };
    const env_layer = layers.getPtr(.env);
    if (environment(env, "base_url")) |v| s.assign("base_url", .env, v);
    if (environment(env, "api_key_env")) |v| s.assign("api_key_env", .env, v);
    if (environment(env, "aa_api_key_env")) |v| s.assign("aa_api_key_env", .env, v);
    if (environment(env, "model")) |v| s.assign("model", .env, v);
    if (purpose == .run or purpose == .probe) {
        env_layer.id = s.model;
        env_layer.effort = environment(env, "reasoning_effort");
        if (environment(env, "store")) |v| s.assign("store", .env, try parseBool(v));
        if (environment(env, "transport")) |v| s.assign("transport", .env, try parseTransport(v));
    }
    if (purpose == .run) {
        if (environment(env, "worker_api_key_env")) |v| s.assign("worker_api_key_env", .env, v);
        if (environment(env, "context_window")) |v| env_layer.window = try std.fmt.parseUnsigned(u64, v, 10);
        if (environment(env, "context_budget")) |v| env_layer.budget = try SoftBudget.parse(v);
        if (environment(env, "theme")) |v| s.assign("theme", .env, try themeName(v));
        if (environment(env, "language")) |v| s.assign("language", .env, std.meta.stringToEnum(Language, v) orelse return error.InvalidLanguage);
        if (s.language == null) s.assign("language", .locale, localeLanguage(env));
        if (environment(env, "retry.enabled")) |v| s.assign("retry.enabled", .env, try parseBool(v));
        if (environment(env, "retry.max_attempts")) |v| s.assign("retry.max_attempts", .env, try std.fmt.parseUnsigned(u8, v, 10));
        if (environment(env, "retry.max_delay_ms")) |v| s.assign("retry.max_delay_ms", .env, try std.fmt.parseUnsigned(u32, v, 10));
        if (environment(env, "handoff_note")) |v| s.assign("handoff_note", .env, try parseBool(v));
        if (environment(env, "ws_soft_ttl_s")) |v| s.assign("ws_soft_ttl_s", .env, try std.fmt.parseUnsigned(u32, v, 10));
        if (environment(env, "ws_idle_ttl_s")) |v| s.assign("ws_idle_ttl_s", .env, try std.fmt.parseUnsigned(u32, v, 10));
    }
    if (environment(env, "extra_headers")) |v| try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}), .env);
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        const arg = flags[i];
        if (mem.eql(u8, arg, "--auto-retry") or mem.eql(u8, arg, "--no-auto-retry")) {
            s.assign("retry.enabled", .flag, mem.eql(u8, arg, "--auto-retry"));
            continue;
        }
        if (mem.eql(u8, arg, "--store") or mem.eql(u8, arg, "--no-store")) {
            s.assign("store", .flag, mem.eql(u8, arg, "--store"));
            continue;
        }
        if (mem.eql(u8, arg, "--handoff-note") or mem.eql(u8, arg, "--no-handoff-note")) {
            s.assign("handoff_note", .flag, mem.eql(u8, arg, "--handoff-note"));
            continue;
        }
        i += 1;
        if (i >= flags.len) return if (mem.eql(u8, arg, "--theme")) error.InvalidTheme else error.MissingOptionValue;
        const v = flags[i];
        if (mem.eql(u8, arg, "--retry-max")) {
            s.assign("retry.max_attempts", .flag, try std.fmt.parseUnsigned(u8, v, 10));
        } else if (mem.eql(u8, arg, "--retry-max-delay-ms")) {
            s.assign("retry.max_delay_ms", .flag, try std.fmt.parseUnsigned(u32, v, 10));
        } else if (mem.eql(u8, arg, "--base-url")) {
            s.assign("base_url", .flag, v);
        } else if (mem.eql(u8, arg, "--model")) {
            s.assign("model", .flag, v);
        } else if (mem.eql(u8, arg, "--context-window")) {
            cli.window = try std.fmt.parseUnsigned(u64, v, 10);
        } else if (mem.eql(u8, arg, "--context-budget")) {
            cli.budget = try SoftBudget.parse(v);
        } else if (mem.eql(u8, arg, "--api-key-env")) {
            s.assign("api_key_env", .flag, v);
        } else if (mem.eql(u8, arg, "--theme")) {
            s.assign("theme", .flag, try themeName(v));
        } else if (mem.eql(u8, arg, "--transport")) {
            s.assign("transport", .flag, try parseTransport(v));
        } else if (mem.eql(u8, arg, "--reasoning-effort") or mem.eql(u8, arg, "--effort")) {
            if (cli.effort != null) return error.DuplicateOption;
            cli.effort = v;
        } else if (mem.eql(u8, arg, "--ws-soft-ttl-s")) {
            s.assign("ws_soft_ttl_s", .flag, try std.fmt.parseUnsigned(u32, v, 10));
        } else if (mem.eql(u8, arg, "--ws-idle-ttl-s")) {
            s.assign("ws_idle_ttl_s", .flag, try std.fmt.parseUnsigned(u32, v, 10));
        } else if (mem.eql(u8, arg, "--extra-headers")) {
            try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}), .flag);
        } else return error.UnknownOption;
    }
    cli.id = s.model;
    const staged = if (options.preview) |p| p.options else ExplainOptions{};
    // Never let a project model override choose which saved credential to load.
    var trusted: models.Selection = .{
        .id = if (s.sources[comptime keyIndex("model")] == .project) user_model else s.model,
        .detail = options.catalog_id,
    };
    const dir = try models.loadDirectory(arena, io, project, user, home, options.diagnostic, if (staged.models_json) |bytes| .{
        .target = staged.target,
        .bytes = bytes,
    } else null, &trusted);
    // A detail query can name a different API. Unlisted IDs use the configured gateway.
    const target = if (options.catalog_id) |id| dir.get(id) else null;
    if (purpose == .models and target != null) s.model = options.catalog_id.?;
    const entry = target orelse dir.get(s.model) orelse models.Entry{};
    const api = entry.transportApi();
    if (purpose == .run or purpose == .probe) {
        layers.set(.@"models.json", .{ .id = s.model, .window = entry.context_window, .budget = entry.context_budget });
        var budget: SoftBudget = .off;
        var effort: ?[]const u8 = null;
        if (entry.default_effort != null) s.sources[comptime keyIndex("reasoning_effort")] = .@"models.json";
        for ([_]Source{ .@"models.json", .user, .project, .env, .flag }) |source| {
            const layer = layers.get(source);
            if (!mem.eql(u8, layer.id, s.model)) continue;
            if (layer.window) |v| s.assign("context_window", source, v);
            if (layer.budget) |v| {
                budget = v;
                s.sources[comptime keyIndex("context_budget")] = source;
            }
            if (layer.effort) |v| {
                effort = v;
                s.sources[comptime keyIndex("reasoning_effort")] = source;
            }
        }
        if (purpose == .run) s.context_budget = try budget.resolve(s.context_window);
        s.reasoning_effort = try entry.selectEffort(effort, purpose == .probe);
        s.transport = try api.mode(s.transport, s.store);
    }
    const urls = try validate(arena, s, purpose, api);
    const cache_dir = location(env, "XDG_CACHE_HOME", home, ".cache/hanu");
    return .{
        .settings = s,
        .directory = dir,
        .cache_dir = cache_dir,
        .api = api,
        .trusted_api = trusted.api,
        .urls = urls,
        .home = home,
        .config_dir = config_dir,
        .session_root = if (purpose == .run) try sessionRoot(arena, io, project, env) else null,
    };
}

/// The checks every resolved configuration passes, ending with the endpoints.
fn validate(arena: Allocator, s: Settings, purpose: Purpose, api: provider.transport.Api) !provider.transport.Endpoints {
    try s.retry.validate();
    if (s.background.max_tasks > task.capacity or s.background.archive_max == 0 or s.background.archive_total == 0) return error.InvalidConfig;
    if (s.ws_soft_ttl_s == 0 or s.ws_idle_ttl_s == 0) return error.InvalidConfig;
    if (!models.validId(s.model) or s.api_key_env.len == 0 or mem.findAny(u8, s.api_key_env, "=\x00") != null) return error.InvalidConfig;
    if (mem.eql(u8, s.api_key_env, s.aa_api_key_env) or mem.eql(u8, s.api_key_env, default_aa_env)) return error.InvalidConfig;
    if (s.worker_api_key_env) |name| {
        if (name.len == 0 or mem.findAny(u8, name, "=\x00") != null or @import("hanu_model").reservedEnv(name, &s.credentialNames())) return error.InvalidConfig;
    }
    if (purpose != .probe) {
        if (s.aa_api_key_env.len == 0 or s.aa_api_key_env.len > 128 or std.ascii.isDigit(s.aa_api_key_env[0])) return error.InvalidConfig;
        for (s.aa_api_key_env) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidConfig;
    }
    return provider.transport.endpoints(arena, s.base_url, api);
}

pub fn sessionRoot(arena: Allocator, io: Io, project: Io.Dir, env: *const Env) !?[]const u8 {
    const dir = absolute(env, "XDG_DATA_HOME") orelse try Io.Dir.path.join(arena, &.{ absolute(env, "HOME") orelse return null, ".local/share" });
    const canon = try project.realPathFileAlloc(io, ".", arena);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon, &digest, .{});
    return try Io.Dir.path.join(arena, &.{ dir, "hanu/sessions", &std.fmt.bytesToHex(digest, .lower) });
}

pub const Kind = enum { string, integer, count, size, budget, float, boolean, list, headers, servers };

/// Every settable key, with its environment variable. Nested keys use a dot.
pub const Key = struct {
    name: []const u8,
    env: ?[]const u8 = null,
    kind: Kind,
    /// Only user config, the environment and flags may set it (the trust boundary).
    user_only: bool = false,
};

pub const keys = [_]Key{
    .{ .name = "base_url", .env = "HANU_BASE_URL", .kind = .string, .user_only = true },
    .{ .name = "api_key_env", .env = "HANU_API_KEY_ENV", .kind = .string, .user_only = true },
    .{ .name = "worker_api_key_env", .env = "HANU_WORKER_API_KEY_ENV", .kind = .string, .user_only = true },
    .{ .name = "aa_api_key_env", .env = "HANU_AA_API_KEY_ENV", .kind = .string, .user_only = true },
    .{ .name = "mcp_servers", .kind = .servers, .user_only = true },
    .{ .name = "extra_headers", .env = "HANU_EXTRA_HEADERS", .kind = .headers, .user_only = true },
    .{ .name = "model", .env = "HANU_MODEL", .kind = .string },
    .{ .name = "reasoning_effort", .env = "HANU_REASONING_EFFORT", .kind = .string },
    .{ .name = "context_window", .env = "HANU_CONTEXT_WINDOW", .kind = .integer },
    .{ .name = "context_budget", .env = "HANU_CONTEXT_BUDGET", .kind = .budget },
    .{ .name = "theme", .env = "HANU_THEME", .kind = .string },
    .{ .name = "language", .env = "HANU_LANGUAGE", .kind = .string },
    .{ .name = "transport", .env = "HANU_TRANSPORT", .kind = .string },
    .{ .name = "store", .env = "HANU_STORE", .kind = .boolean },
    .{ .name = "handoff_note", .env = "HANU_HANDOFF_NOTE", .kind = .boolean },
    .{ .name = "ws_soft_ttl_s", .env = "HANU_WS_SOFT_TTL_S", .kind = .integer },
    .{ .name = "ws_idle_ttl_s", .env = "HANU_WS_IDLE_TTL_S", .kind = .integer },
    .{ .name = "skills_dirs", .kind = .list },
    .{ .name = "background.max_tasks", .kind = .count },
    .{ .name = "background.auto_limit", .kind = .count },
    .{ .name = "background.archive_max", .kind = .size },
    .{ .name = "background.archive_total", .kind = .size },
    .{ .name = "retry.enabled", .env = "HANU_AUTO_RETRY", .kind = .boolean },
    .{ .name = "retry.max_attempts", .env = "HANU_RETRY_MAX", .kind = .integer },
    .{ .name = "retry.initial_delay_ms", .kind = .integer },
    .{ .name = "retry.max_delay_ms", .env = "HANU_RETRY_MAX_DELAY_MS", .kind = .integer },
    .{ .name = "retry.backoff_factor", .kind = .float },
    .{ .name = "retry.jitter", .kind = .boolean },
    .{ .name = "retry.respect_retry_after", .kind = .boolean },
    .{ .name = "retry.retry_on_midstream_drop", .kind = .boolean },
};

pub fn findKey(name: []const u8) ?Key {
    for (keys) |k| if (mem.eql(u8, k.name, name)) return k;
    return null;
}

/// One effective value (encoded JSON) and the layer it came from.
pub const Item = struct {
    key: []const u8,
    /// JSON in the selected file, or null when the field inherits.
    target: ?[]const u8,
    value: []const u8,
    source: []const u8,
};

pub const ExplainOptions = struct {
    target: Target = .user,
    flags: []const []const u8 = &.{},
    diagnostic: ?*?CatalogDiagnostic = null,
    config_json: ?[]const u8 = null,
    models_json: ?[]const u8 = null,
};

/// Read target and effective values from one resolution, including staged files.
pub fn explain(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, options: ExplainOptions) ![]const Item {
    var preview: Preview = .{ .options = options };
    const cfg = try resolve(arena, io, project, env, options.flags, .{ .purpose = .run, .diagnostic = options.diagnostic, .preview = &preview });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, preview.raw, .{ .parse_numbers = false });
    const items = try arena.alloc(Item, keys.len);
    for (keys, cfg.settings.sources, items) |key, source, *item| {
        item.* = .{
            .key = key.name,
            .target = try targetText(arena, root.object, key),
            .value = try valueText(arena, cfg.settings, key.name),
            .source = @tagName(source),
        };
    }
    return items;
}

fn targetText(a: Allocator, root: std.json.ObjectMap, key: Key) !?[]const u8 {
    const v = if (mem.cutScalar(u8, key.name, '.')) |parts|
        (root.get(parts[0]) orelse return null).object.get(parts[1]) orelse return null
    else
        root.get(key.name) orelse return null;
    if (v == .null) return null;
    if (key.kind == .servers) return try mcp.summary(a, try mcp.parse(a, v));
    if (key.kind == .headers) {
        var s: Settings = .{};
        try s.headers(a, v, .user);
        return try valueText(a, s, key.name);
    }
    return try std.json.Stringify.valueAlloc(a, v, .{});
}

fn valueText(a: Allocator, s: Settings, name: []const u8) ![]const u8 {
    if (mem.cutPrefix(u8, name, "background.")) |sub| {
        inline for (@typeInfo(task.Policy).@"struct".field_names) |f| if (mem.eql(u8, f, sub)) return a.print("{d}", .{@field(s.background, f)});
        unreachable;
    }
    if (mem.cutPrefix(u8, name, "retry.")) |sub| {
        inline for (@typeInfo(RetryPatch).@"struct".field_names) |f| if (mem.eql(u8, f, sub)) return std.json.Stringify.valueAlloc(a, @field(s.retry, f), .{});
        unreachable;
    }
    if (mem.eql(u8, name, "mcp_servers")) return mcp.summary(a, s.mcp_servers);
    if (mem.eql(u8, name, "extra_headers")) {
        var hidden: std.json.ObjectMap = .empty;
        for (s.extra_headers) |h| try hidden.put(a, h.name, .{ .string = "<hidden>" });
        return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = hidden }, .{});
    }
    inline for (.{ "base_url", "api_key_env", "aa_api_key_env", "worker_api_key_env", "model", "reasoning_effort", "context_window", "context_budget", "theme", "language", "transport", "store", "handoff_note", "ws_soft_ttl_s", "ws_idle_ttl_s", "skills_dirs" }) |f|
        if (mem.eql(u8, f, name)) return std.json.Stringify.valueAlloc(a, @field(s, f), .{});
    unreachable;
}

pub const Target = enum { user, project };

pub const Change = struct {
    name: []const u8,
    /// Null removes this field from the target, restoring inheritance.
    text: ?[]const u8,
};

pub const Edit = struct {
    target: Target,
    write: files.Write,

    /// Interactive Save checks the complete next launch. CLI set validates only its own layer.
    pub fn save(edit: Edit, a: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, additional: files.Writes, completed: *files.Completed) !void {
        completed.* = .empty;
        var writes = additional;
        writes.set(.@"config.json", edit.write);
        if (edit.target == .project and writes.get(.credentials) != null) return error.UserOnlyKey;
        const catalog = writes.get(.@"models.json");
        if (catalog) |c| {
            if (c.access != edit.write.access or !mem.eql(u8, c.path.root, edit.write.path.root) or
                !mem.eql(u8, c.path.relative, edit.write.path.relative)) return error.InvalidConfig;
        }
        _ = try explain(a, io, project, env, .{
            .target = edit.target,
            .flags = flags,
            .config_json = edit.write.bytes,
            .models_json = if (catalog) |c| c.bytes else null,
        });
        try files.publish(a, io, project, writes, completed);
    }

    pub fn publish(edit: Edit, a: Allocator, io: Io, project: Io.Dir) !void {
        var writes = files.Writes.initFill(null);
        writes.set(.@"config.json", edit.write);
        var completed: files.Completed = undefined;
        try files.publish(a, io, project, writes, &completed);
    }
};

pub fn set(a: Allocator, io: Io, project: Io.Dir, env: *const Env, target: Target, changes: []const Change) !void {
    const edit = try prepare(a, io, project, env, target, changes);
    try edit.publish(a, io, project);
}

fn original(a: Allocator, io: Io, project: Io.Dir, path: files.Path, access: files.Access) !?[]const u8 {
    const dir = files.directory(io, project, path, false, null) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    try files.checkDir(io, dir, access, null);
    return files.snapshot(a, io, dir, "config.json", access, max_file);
}

/// Stage a single layer without creating any files or directories.
pub fn prepare(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, target: Target, changes: []const Change) !Edit {
    const home = absolute(env, "HOME") orelse "";
    const path: files.Path = switch (target) {
        .user => location(env, "XDG_CONFIG_HOME", home, ".config/hanu") orelse return error.MissingConfigHome,
        .project => .{ .relative = ".hanu" },
    };
    const access: files.Access = if (target == .user) .user else .project;
    const old = try original(arena, io, project, path, access);
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, old orelse "{}", .{ .parse_numbers = false });
    if (root != .object) return error.InvalidConfig;
    for (changes) |change| {
        const k = findKey(change.name) orelse return error.UnknownKey;
        if (k.user_only and target == .project) return error.UserOnlyKey;
        const section, const name = mem.cutScalar(u8, k.name, '.') orelse .{ "", k.name };
        const fields = if (section.len != 0) blk: {
            if (change.text == null and !root.object.contains(section)) continue;
            const slot = try root.object.getOrPut(arena, section);
            if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
            if (slot.value_ptr.* != .object) return error.InvalidConfig;
            break :blk &slot.value_ptr.object;
        } else &root.object;
        if (change.text) |text| {
            try fields.put(arena, name, try parseValue(arena, k, text));
        } else _ = fields.orderedRemove(name);
    }
    const bytes = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 });
    if (bytes.len >= max_file) return error.InvalidConfig;
    var s: Settings = .{};
    var layer: Layer = .{};
    s.apply(arena, bytes, &layer, target == .user, .run) catch |err| return if (err == error.OutOfMemory) err else error.InvalidConfig;
    _ = validate(arena, s, .run, .responses) catch |err| return if (err == error.OutOfMemory) err else error.InvalidConfig;
    if (layer.effort) |v| if (std.meta.stringToEnum(models.Effort, v) == null) return error.InvalidConfig;
    return .{ .target = target, .write = .{
        .path = path,
        .access = access,
        .limit = max_file,
        .original = old,
        .bytes = try mem.concat(arena, u8, &.{ bytes, "\n" }),
    } };
}

fn parseValue(a: Allocator, k: Key, text: []const u8) !std.json.Value {
    return switch (k.kind) {
        .string => .{ .string = text },
        .integer => blk: {
            const n = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidConfig;
            break :blk .{ .number_string = try a.print("{d}", .{n}) };
        },
        .count, .size => blk: {
            const n = unsignedDecimal(text) catch {
                if (k.kind != .size) return error.InvalidConfig;
                _ = try sizeString(text);
                break :blk .{ .string = text };
            };
            break :blk .{ .number_string = try a.print("{d}", .{n}) };
        },
        .budget => blk: {
            _ = try SoftBudget.parse(text);
            break :blk .{ .number_string = text };
        },
        .float => blk: {
            _ = std.fmt.parseFloat(f64, text) catch return error.InvalidConfig;
            break :blk .{ .number_string = text };
        },
        .boolean => .{ .bool = parseBool(text) catch return error.InvalidConfig },
        .list, .headers, .servers => blk: {
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.InvalidConfig;
            if (k.kind == .servers) _ = try mcp.parse(a, v);
            const want: std.meta.Tag(std.json.Value) = if (k.kind == .list) .array else .object;
            if (std.meta.activeTag(v) != want) return error.InvalidConfig;
            break :blk v;
        },
    };
}

test {
    _ = files;
    _ = credentials;
    _ = skills;
    _ = models;
    _ = @import("catalog_test.zig");
    _ = @import("config_test.zig");
}
