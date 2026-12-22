//! Decode a single config layer and bind its assignments to the selected model.
const std = @import("std");
const Io = std.Io;
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const files = @import("files.zig");
const local = @import("models.zig");

pub const default_aa_env = "ARTIFICIAL_ANALYSIS_API_KEY";
const mcp = @import("mcp.zig");

const provider = @import("hanu_provider");
pub const Retry = provider.segment.Policy;

const task = @import("hanu_model").task;

pub fn unsignedDecimal(text: []const u8) !u64 {
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidConfig;
    return std.fmt.parseUnsigned(u64, text, 10) catch error.InvalidConfig;
}

pub fn sizeString(text: []const u8) !u64 {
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
pub const Symbols = @import("hanu_model").Symbols;

// Configuration validates names only. The interactive frontend resolves them.
pub fn validNamePart(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return false;
    return true;
}

pub fn themeName(name: []const u8) ![]const u8 {
    if (!validNamePart(name)) return error.InvalidTheme;
    return name;
}

const Target = files.Target;
const SoftBudget = local.SoftBudget;

// Each assignment belongs to the effective model of its own layer, not an argv position.
pub const Layer = struct {
    raw: ?[]const u8 = null,
    id: []const u8 = "",
    window: ?u64 = null,
    budget: ?SoftBudget = null,
    effort: ?[]const u8 = null,
};

pub const Display = enum {
    default,
    fullscreen,

    pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !Display {
        if (try source.peekNextTokenType() != .string) return error.InvalidEnumTag;
        const name = try std.json.innerParse([]const u8, a, source, options);
        return std.meta.stringToEnum(Display, name) orelse error.InvalidEnumTag;
    }
};

const Patch = struct {
    providers: ?std.json.Value = null,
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
    tui: ?Display = null,
    symbols: ?Symbols = null,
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
pub const Source = enum { default, @"models.json", user, project, env, session, flag, locale };

pub fn keyIndex(comptime name: []const u8) usize {
    for (keys, 0..) |key, i| if (mem.eql(u8, key.name, name)) return i;
    @compileError("unknown setting: " ++ name);
}

pub fn environment(env: *const Env, comptime name: []const u8) ?[]const u8 {
    return env.get(keys[comptime keyIndex(name)].env.?);
}

const Text = []const u8;
pub const Provider = struct {
    base_url: Text,
    api_key_env: Text,
    extra_headers: []const std.http.Header = &.{},
    store: bool = false,
    transport: Transport = .auto,

    pub fn parse(a: Allocator, value: std.json.Value, flat_key: Text) !Providers {
        if (value != .object) return error.InvalidConfig;
        var result: Providers = .empty;
        var it = value.object.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            if (!validNamePart(name)) return error.InvalidConfig;
            const raw = try std.json.parseFromValueLeaky(struct {
                base_url: Text,
                api_key_env: Text,
                extra_headers: ?std.json.Value = null,
                store: bool = false,
                transport: Transport = .auto,
            }, a, kv.value_ptr.*, .{});
            const mcp_key = mem.startsWith(u8, raw.api_key_env, "MCP_");
            if (mcp_key or mem.eql(u8, raw.api_key_env, flat_key)) {
                std.log.warn("provider {s}: {f} is reserved for {s}; use a different api_key_env", .{ name, std.json.fmt(raw.api_key_env, .{}), if (mcp_key) "MCP" else "the flat gateway" });
                return error.InvalidConfig;
            }
            var s: Settings = .{ .base_url = raw.base_url, .api_key_env = raw.api_key_env };
            if (raw.extra_headers) |headers| try s.headers(a, headers, .user);
            _ = try validate(a, s, .run, .responses);
            if (@import("hanu_model").reservedEnv(raw.api_key_env, &.{ "HOME", "PATH", "HANU_MODEL", "HANU_BASE_URL" })) return error.InvalidConfig;
            try result.put(a, name, .{ .base_url = raw.base_url, .api_key_env = raw.api_key_env, .extra_headers = s.extra_headers, .store = raw.store, .transport = raw.transport });
        }
        return result;
    }
};

pub const Providers = std.StringArrayHashMapUnmanaged(Provider);

pub const Settings = struct {
    providers: Providers = .empty,
    worker_base: ?Text = null,
    // Retain the user, environment and flag names even when a prefix wins.
    flat_keys: [3]Text = @splat("HANU_API_KEY"),

    sources: [keys.len]Source = @splat(.default),
    theme: []const u8 = "main",
    tui: Display = .default,
    symbols: Symbols = .auto,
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

    pub fn providerOf(s: *const Settings, id: Text) ?Text {
        return local.providerOf(s.providers, id);
    }

    pub fn projectModel(s: *const Settings, a: Allocator, id: Text) !Text {
        const chosen = s.providerName();
        if (s.providerOf(id)) |name| {
            if (!mem.eql(u8, name, chosen orelse return error.InvalidConfig)) return error.InvalidConfig;
            return id;
        }
        return if (chosen) |name| try a.print("{s}/{s}", .{ name, id }) else id;
    }

    pub fn providerName(s: *const Settings) ?Text {
        return s.providerOf(s.model);
    }

    pub fn wireModel(s: *const Settings) Text {
        return @import("hanu_model").wireModel(s.model, s.providerName());
    }

    pub fn providerForVariable(s: *const Settings, name: Text) ?Text {
        for (s.providers.keys(), s.providers.values()) |id, p| if (mem.eql(u8, name, p.api_key_env)) return id;
        return null;
    }

    /// Replace the whole flat connection. Never overlay its headers onto a named gateway.
    fn selectProvider(s: *Settings) !void {
        const name = s.providerName() orelse return;
        if (!local.validId(s.wireModel())) return error.InvalidConfig;
        if (s.sources[comptime keyIndex("base_url")] == .flag) return error.ProviderBaseConflict;
        const p = s.providers.get(name).?;
        inline for (.{ "base_url", "api_key_env", "extra_headers", "transport", "store" }) |field| {
            const source = s.sources[comptime keyIndex(field)];
            const policy = comptime mem.eql(u8, field, "transport") or mem.eql(u8, field, "store");
            if (!policy or (source != .flag and source != .env)) s.assign(field, .user, @field(p, field));
        }
    }

    pub fn connection(s: *Settings, a: Allocator, purpose: Purpose, api: provider.transport.Api) !provider.transport.Endpoints {
        try s.selectProvider();
        if (purpose == .run or purpose == .probe) s.transport = try api.mode(s.transport, s.store);
        if (s.worker_base != null and s.providerName() == null) s.assign("api_key_env", .env, "HANU_WORKER_KEY");
        const urls = try validate(a, s.*, purpose, api);
        if (s.worker_base) |base| if (!mem.eql(u8, urls.base, base)) {
            if (s.providerName()) |name| {
                std.log.warn("worker key is for the parent's flat gateway, not provider {s}; drop the provider prefix from --model", .{name});
            } else std.log.warn("worker key is bound to the parent's gateway; drop --base-url", .{});
            return error.InvalidConfig;
        };
        return urls;
    }

    pub fn assign(s: *Settings, comptime name: []const u8, source: Source, value: anytype) void {
        if (comptime mem.cutScalar(u8, name, '.')) |parts| {
            @field(@field(s, parts[0]), parts[1]) = value;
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

    pub fn read(s: *Settings, arena: Allocator, io: Io, dir: Io.Dir, path: []const u8, layer: *Layer, target: Target, options: ResolveOptions) !void {
        const preview = if (options.preview != null and options.preview.?.options.target == target) options.preview else null;
        const staged = if (preview) |p| p.options.config_json else null;
        const bytes = staged orelse (try readFile(arena, io, dir, path)) orelse return;
        if (bytes.len > max_file) return error.InvalidConfig;
        if (preview) |p| p.raw = bytes;
        try s.apply(arena, bytes, layer, target == .user, options.purpose);
    }

    fn keyNames(s: *const Settings) [6]Text {
        return [_]Text{ default_aa_env, s.aa_api_key_env, s.api_key_env } ++ s.flat_keys;
    }

    pub fn privateVariable(s: *const Settings, name: Text) bool {
        if (s.worker_api_key_env) |worker| if (mem.eql(u8, worker, name)) return true;
        return s.providerForVariable(name) != null or @import("hanu_model").reservedEnv(name, &s.keyNames());
    }

    pub fn credentialNames(s: *const Settings, a: Allocator, prior: []const Text) ![]const Text {
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (prior) |name| try names.put(a, name, {});
        for (s.keyNames()) |key| try names.put(a, key, {});
        if (s.worker_api_key_env) |key| try names.put(a, key, {});
        if (s.providers.count() != 0) try names.put(a, "HANU_API_KEY", {});
        for (s.providers.values()) |p| try names.put(a, p.api_key_env, {});
        return names.keys();
    }

    pub fn apply(s: *Settings, arena: Allocator, bytes: []const u8, layer: *Layer, user: bool, purpose: Purpose) !void {
        // Diagnostics parse only what they consume; a broken run budget or AA
        // configuration must not disable the local index or transport probe.
        var patch = switch (purpose) {
            .run => std.json.parseFromSliceLeaky(Patch, arena, bytes, .{}),
            .models => subset(.{ "providers", "base_url", "api_key_env", "aa_api_key_env", "extra_headers", "model" }, arena, bytes),
            .mcp => subset(.{"mcp_servers"}, arena, bytes),
            .skills => subset(.{"skills_dirs"}, arena, bytes),
            .probe => subset(.{ "providers", "base_url", "api_key_env", "extra_headers", "model", "transport", "reasoning_effort", "store" }, arena, bytes),
        } catch |err| switch (err) {
            error.InvalidEnumTag => return error.InvalidConfig,
            else => return err,
        };
        // Repo-controlled config must not choose the request destination, credentials or executable.
        if (!user) inline for (keys) |k| {
            if (k.user_only and @field(patch, k.name) != null) return error.InvalidConfig;
        };
        if (!user) if (patch.model) |id| {
            patch.model = try s.projectModel(arena, id);
        };
        const source: Source = if (user) .user else .project;
        if (patch.providers) |v| s.assign("providers", source, Provider.parse(arena, v, patch.api_key_env orelse s.api_key_env) catch |err| return if (err == error.OutOfMemory) err else error.InvalidConfig);
        if (patch.mcp_servers) |v| s.assign("mcp_servers", source, try mcp.parse(arena, v));
        if (patch.theme.value) |name| s.assign("theme", source, name);
        layer.* = .{
            .raw = bytes,
            .id = patch.model orelse s.model,
            .budget = patch.context_budget.value,
            .window = patch.context_window,
            .effort = patch.reasoning_effort,
        };
        inline for (.{ "base_url", "api_key_env", "worker_api_key_env", "aa_api_key_env", "model", "transport", "language", "tui", "symbols", "skills_dirs", "store", "handoff_note", "ws_soft_ttl_s", "ws_idle_ttl_s" }) |k|
            if (@field(patch, k)) |v| s.assign(k, source, v);
        if (patch.extra_headers) |obj| try s.headers(arena, obj, source);
        inline for (@typeInfo(BackgroundPatch).@"struct".field_names) |k|
            if (@field(patch.background, k).value) |v| s.assign("background." ++ k, source, @as(@FieldType(task.Policy, k), @intCast(v)));
        inline for (@typeInfo(RetryPatch).@"struct".field_names) |k|
            if (@field(patch.retry, k)) |v| s.assign("retry." ++ k, source, v);
    }

    pub fn headers(s: *Settings, a: Allocator, obj: std.json.Value, source: Source) !void {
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
    directory: local.Directory,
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

pub fn parseBool(v: []const u8) !bool {
    if (mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return error.InvalidBoolean;
}

pub fn absolute(env: *const Env, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (Io.Dir.path.isAbsolute(v)) v else null;
}

pub const Purpose = enum { run, probe, skills, models, mcp };

pub const Preview = struct {
    options: ExplainOptions,
    raw: ?[]const u8 = null,
};

/// What the person chose with /model or /effort before a relaunch.
pub const Choice = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

pub const ResolveOptions = struct {
    last: ?@import("hanu_model").ModelTurn.Selection = null,
    interactive: bool = false,
    preview: ?*Preview = null,
    purpose: Purpose,
    catalog_id: ?[]const u8 = null,
    /// On InvalidModelsCatalog, receives raw and escaped text owned by the resolve arena.
    diagnostic: ?*?local.CatalogDiagnostic = null,

    pub const run: ResolveOptions = .{ .purpose = .run };
    pub const probe: ResolveOptions = .{ .purpose = .probe };
    pub const skills: ResolveOptions = .{ .purpose = .skills };
    pub const models: ResolveOptions = .{ .purpose = .models };
    pub const mcp: ResolveOptions = .{ .purpose = .mcp };
};
pub const max_file = 64 * 1024;

pub fn location(env: *const Env, key: []const u8, home: []const u8, fallback: []const u8) ?files.Path {
    if (absolute(env, key)) |root| return .{ .root = root, .relative = "hanu" };
    return if (home.len != 0) .{ .root = home, .relative = fallback } else null;
}

/// The checks every resolved configuration passes, ending with the endpoints.
pub fn validate(arena: Allocator, s: Settings, purpose: Purpose, api: provider.transport.Api) !provider.transport.Endpoints {
    try s.retry.validate();
    if (s.background.max_tasks > task.capacity or s.background.archive_max == 0 or s.background.archive_total == 0) return error.InvalidConfig;
    if (s.ws_soft_ttl_s == 0 or s.ws_idle_ttl_s == 0) return error.InvalidConfig;
    if (!local.validId(s.model) or s.api_key_env.len == 0 or mem.findAny(u8, s.api_key_env, "=\x00") != null) return error.InvalidConfig;
    if (mem.eql(u8, s.api_key_env, s.aa_api_key_env) or mem.eql(u8, s.api_key_env, default_aa_env)) return error.InvalidConfig;
    if (s.worker_api_key_env) |name| {
        if (name.len == 0 or mem.findAny(u8, name, "=\x00") != null or s.providerForVariable(name) != null or @import("hanu_model").reservedEnv(name, &s.keyNames())) return error.InvalidConfig;
    }
    if (s.providerForVariable(s.aa_api_key_env) != null) return error.InvalidConfig;
    if (purpose != .probe) {
        if (s.aa_api_key_env.len == 0 or s.aa_api_key_env.len > 128 or std.ascii.isDigit(s.aa_api_key_env[0])) return error.InvalidConfig;
        for (s.aa_api_key_env) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidConfig;
    }
    return provider.transport.endpoints(arena, s.base_url, api);
}

pub const Kind = enum { providers, string, integer, count, size, budget, float, boolean, list, headers, servers };

/// Every settable key, with its environment variable. Nested keys use a dot.
pub const Key = struct {
    name: []const u8,
    env: ?[]const u8 = null,
    kind: Kind,
    /// Only user config, the environment and flags may set it (the trust boundary).
    user_only: bool = false,
};

pub const keys = [_]Key{
    .{ .name = "providers", .kind = .providers, .user_only = true },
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
    .{ .name = "tui", .env = "HANU_TUI", .kind = .string, .user_only = true },
    .{ .name = "symbols", .env = "HANU_SYMBOLS", .kind = .string, .user_only = true },
    .{ .name = "transport", .env = "HANU_TRANSPORT", .kind = .string },
    .{ .name = "store", .env = "HANU_STORE", .kind = .boolean, .user_only = true },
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

pub const ExplainOptions = struct {
    /// The exact layer read by explain, for stale edit detection before prepare.
    target_bytes: ?*?[]const u8 = null,
    target: Target = .user,
    flags: []const []const u8 = &.{},
    diagnostic: ?*?local.CatalogDiagnostic = null,
    config_json: ?[]const u8 = null,
    models_json: ?[]const u8 = null,
};
