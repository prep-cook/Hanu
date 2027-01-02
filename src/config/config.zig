//! L3 owns configuration. All returned strings live in the caller's startup arena.

const std = @import("std");
const provider = @import("hanu_provider");
const Io = std.Io;
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const mem = std.mem;
pub const files = @import("files.zig");
pub const escape = @import("escape.zig");

pub const credentials = @import("credentials.zig");
pub const auth = @import("auth.zig");
pub const advisor = @import("advisor.zig");
pub const models = @import("models.zig");
pub const catalog = @import("catalog.zig");
pub const schema = @import("settings.zig");
const SoftBudget = models.SoftBudget;
const keyIndex = schema.keyIndex;
const environment = schema.environment;
const parseBool = schema.parseBool;
pub const keys = schema.keys;
pub const Config = schema.Config;
pub const ExplainOptions = schema.ExplainOptions;
pub const Edit = @import("edit.zig").Edit(@This());
pub const mcp = @import("mcp.zig");
pub const prompt_overlay = @import("prompt_overlay.zig");
pub const skills = @import("skills.zig");
const m = @import("hanu_model");
pub const Limits = m.Limits;
pub const RsiMode = m.RsiMode;
pub const RunPurpose = m.RunPurpose;
pub const Choice = schema.Choice;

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

pub fn parseRsiMode(text: []const u8) !RsiMode {
    return std.meta.stringToEnum(RsiMode, text) orelse error.InvalidConfig;
}

/// Offline inspection needs neither a usable gateway nor a model catalog.
pub fn rsiMode(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, diagnostic: ?*?models.CatalogDiagnostic) !RsiMode {
    return (try inputs(arena, io, project, env, flags, .{ .purpose = .rsi, .diagnostic = diagnostic }, false)).settings.rsi.mode;
}

pub fn parseRunPurpose(text: []const u8) !m.RunPurpose {
    return std.meta.stringToEnum(m.RunPurpose, text) orelse error.InvalidRunPurpose;
}

/// Resolve run purpose from CLI flag > `HANU_RUN_PURPOSE` > `.normal`.
/// Never read from `config.json`.
pub fn runPurpose(env: *const Env, cli: ?m.RunPurpose) !m.RunPurpose {
    if (cli) |p| return p;
    if (env.get("HANU_RUN_PURPOSE")) |v| return parseRunPurpose(v);
    return .normal;
}

/// The interface language the locale asks for. The first nonempty of
/// `LC_ALL`, `LC_MESSAGES` and `LANG` decides: `zh_TW`, `zh_HK` and `zh_Hant`
/// give zh-TW, any other `zh` gives zh-CN, everything else English. The Linux
/// console has no Chinese font, so it is always English.
pub fn localeLanguage(env: *const Env) schema.Language {
    if (mem.eql(u8, env.get("TERM") orelse "", "linux")) return .en;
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

fn parseTransport(v: []const u8) !schema.Transport {
    return std.meta.stringToEnum(schema.Transport, v) orelse error.InvalidTransport;
}

pub const Layers = std.EnumArray(schema.Source, schema.Layer);

/// Model-bound assignments retain the ID in effect when each layer was read.
pub fn bind(s: *schema.Settings, layers: Layers, entry: models.Entry, probe: bool) !?[]const u8 {
    var budget = entry.context_budget orelse .off;
    if (entry.context_window) |v| s.assign("context_window", .@"models.json", v);
    if (entry.context_budget != null) s.sources[comptime keyIndex("context_budget")] = .@"models.json";
    var effort: ?[]const u8 = null;
    if (entry.default_effort != null) s.sources[comptime keyIndex("reasoning_effort")] = .@"models.json";
    for ([_]schema.Source{ .user, .project, .env, .session, .flag }) |source| {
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
    if (!probe) s.context_budget = try budget.resolve(s.context_window);
    return effort;
}

pub fn version(raw: ?[]const u8) ?[32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw orelse return null, &hash, .{});
    return hash;
}

pub const Inputs = struct {
    settings: schema.Settings,
    layers: Layers,
    home: []const u8,
    config_dir: ?[]const u8,
    directory: models.Directory = .empty,
    trusted: models.Selection,

    /// User and Project config, followed by User and Project catalogs.
    pub fn versions(s: *const Inputs) [4]?[32]u8 {
        return .{
            version(s.layers.get(.user).raw),
            version(s.layers.get(.project).raw),
            version(s.trusted.catalogs.get(.user)),
            version(s.trusted.catalogs.get(.project)),
        };
    }
};

/// Read a variable whose value may be refused, and note its name.
fn variable(env: *const Env, comptime name: []const u8, at: *[]const u8) ?[]const u8 {
    at.* = schema.keys[comptime keyIndex(name)].env.?;
    return environment(env, name);
}

pub fn inputs(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, options: schema.ResolveOptions, capture_user: bool) !Inputs {
    const purpose = options.purpose;
    const home = schema.absolute(env, "HOME") orelse "";
    var s: schema.Settings = .{ .diagnostic = options.diagnostic };
    // The variable or flag being parsed.
    var at: []const u8 = "";
    errdefer s.refuse(arena, at);
    var layers = Layers.initFill(.{});
    const cli = layers.getPtr(.flag);
    const user = schema.location(env, "XDG_CONFIG_HOME", home, ".config/hanu");
    s.user_dir = user;
    const config_dir = if (user) |path| try Io.Dir.path.join(arena, &.{ path.root, path.relative }) else null;
    if (user != null) {
        var found: ?files.Refusal = null;
        const hint = options.hint orelse &found;
        s.read(arena, io, project, user, layers.getPtr(.user), options, hint) catch |err| {
            if (hint.*) |refusal| if (options.diagnostic) |out| {
                const text = try arena.print("{f}", .{refusal});
                out.* = .{ .raw = text, .escaped = text };
            };
            return err;
        };
    }
    const user_key_env = s.api_key_env;
    const user_model = s.model;
    if (options.project) try s.read(arena, io, project, null, layers.getPtr(.project), options, null);
    if (purpose == .run or purpose == .rsi) {
        if (variable(env, "rsi.mode", &at)) |v| s.assign("rsi.mode", .env, try parseRsiMode(v));
        if (purpose == .rsi) for (flags, 0..) |arg, i| {
            if (!mem.eql(u8, arg, "--rsi-mode")) continue;
            if (i + 1 == flags.len) return error.MissingOptionValue;
            at = arg;
            s.assign("rsi.mode", .flag, try parseRsiMode(flags[i + 1]));
        };
    }
    if (purpose == .skills or purpose == .mcp or purpose == .rsi) return .{
        .settings = s,
        .home = home,
        .config_dir = config_dir,
        .layers = layers,
        .trusted = .{ .id = user_model },
    };
    const env_layer = layers.getPtr(.env);
    inline for (.{ "base_url", "api_key_env", "aa_api_key_env", "model" }) |name|
        if (environment(env, name)) |v| s.assign(name, .env, v);
    if (purpose == .run or purpose == .probe) {
        env_layer.id = s.model;
        env_layer.effort = environment(env, "reasoning_effort");
        if (variable(env, "store", &at)) |v| s.assign("store", .env, try parseBool(v));
        if (variable(env, "transport", &at)) |v| s.assign("transport", .env, try parseTransport(v));
    }
    if (purpose == .run) {
        if (environment(env, "worker_api_key_env")) |v| s.assign("worker_api_key_env", .env, v);
        if (variable(env, "context_window", &at)) |v| env_layer.window = try std.fmt.parseUnsigned(u64, v, 10);
        if (variable(env, "context_budget", &at)) |v| env_layer.budget = try SoftBudget.parse(v);
        if (variable(env, "theme", &at)) |v| s.assign("theme", .env, try schema.themeName(v));
        if (variable(env, "tui", &at)) |v| s.assign("tui", .env, std.meta.stringToEnum(schema.Display, v) orelse return error.InvalidConfig);
        if (variable(env, "symbols", &at)) |v| s.assign("symbols", .env, std.meta.stringToEnum(schema.Symbols, v) orelse return error.InvalidConfig);
        if (variable(env, "language", &at)) |v| s.assign("language", .env, std.meta.stringToEnum(schema.Language, v) orelse return error.InvalidLanguage);
        if (s.language == null) s.assign("language", .locale, localeLanguage(env));
        if (variable(env, "retry.enabled", &at)) |v| s.assign("retry.enabled", .env, try parseBool(v));
        if (variable(env, "retry.max_attempts", &at)) |v| s.assign("retry.max_attempts", .env, try std.fmt.parseUnsigned(u8, v, 10));
        if (variable(env, "retry.max_delay_ms", &at)) |v| s.assign("retry.max_delay_ms", .env, try std.fmt.parseUnsigned(u32, v, 10));
        if (variable(env, "handoff_note", &at)) |v| s.assign("handoff_note", .env, try parseBool(v));
        if (variable(env, "ws_soft_ttl_s", &at)) |v| s.assign("ws_soft_ttl_s", .env, try std.fmt.parseUnsigned(u32, v, 10));
        if (variable(env, "ws_idle_ttl_s", &at)) |v| s.assign("ws_idle_ttl_s", .env, try std.fmt.parseUnsigned(u32, v, 10));
    }
    if (variable(env, "extra_headers", &at)) |v| try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}), .env);
    var i: usize = 0;
    flags_loop: while (i < flags.len) : (i += 1) {
        const arg = flags[i];
        inline for (.{ .{ "auto-retry", "retry.enabled" }, .{ "store", "store" }, .{ "handoff-note", "handoff_note" } }) |pair| {
            const on = mem.eql(u8, arg, "--" ++ pair[0]);
            if (on or mem.eql(u8, arg, "--no-" ++ pair[0])) {
                s.assign(pair[1], .flag, on);
                continue :flags_loop;
            }
        }
        i += 1;
        if (i >= flags.len) return if (mem.eql(u8, arg, "--theme")) error.InvalidTheme else error.MissingOptionValue;
        const v = flags[i];
        at = arg;
        inline for (.{
            .{ "--base-url", "base_url", []const u8 },    .{ "--model", "model", []const u8 },                    .{ "--api-key-env", "api_key_env", []const u8 },
            .{ "--retry-max", "retry.max_attempts", u8 }, .{ "--retry-max-delay-ms", "retry.max_delay_ms", u32 }, .{ "--ws-soft-ttl-s", "ws_soft_ttl_s", u32 },
            .{ "--ws-idle-ttl-s", "ws_idle_ttl_s", u32 },
        }) |field| {
            const flag, const name, const T = field;
            if (mem.eql(u8, arg, flag)) {
                s.assign(name, .flag, if (T == []const u8) v else try std.fmt.parseUnsigned(T, v, 10));
                continue :flags_loop;
            }
        }
        if (mem.eql(u8, arg, "--context-window")) {
            cli.window = try std.fmt.parseUnsigned(u64, v, 10);
        } else if (mem.eql(u8, arg, "--context-budget")) {
            cli.budget = try SoftBudget.parse(v);
        } else if (mem.eql(u8, arg, "--rsi-mode")) {
            s.assign("rsi.mode", .flag, try parseRsiMode(v));
        } else if (mem.eql(u8, arg, "--theme")) {
            s.assign("theme", .flag, try schema.themeName(v));
        } else if (mem.eql(u8, arg, "--transport")) {
            s.assign("transport", .flag, try parseTransport(v));
        } else if (mem.eql(u8, arg, "--reasoning-effort") or mem.eql(u8, arg, "--effort")) {
            if (cli.effort != null) return error.DuplicateOption;
            cli.effort = v;
        } else if (mem.eql(u8, arg, "--extra-headers")) {
            try s.headers(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, v, .{}), .flag);
        } else return error.UnknownOption;
    }
    at = "";
    s.flat_keys = .{ user_key_env, environment(env, "api_key_env") orelse user_key_env, s.api_key_env };
    if (auth.nested(env) and env.contains("HANU_WORKER_KEY"))
        s.worker_base = env.get("HANU_BASE_URL") orelse return error.InvalidConfig;
    if (options.last) |last| {
        const explicit = s.sources[comptime keyIndex("model")] == .flag;
        const prefix = s.providers.prefix(last.model);
        if (!mem.eql(u8, prefix orelse "", last.provider orelse "")) {
            if (!explicit) {
                if (!options.interactive) return error.ProviderRemoved;
                if (!models.validId(last.model) or !models.validId(s.model)) return error.InvalidConfig;
                std.log.warn("provider for {s} changed or was removed; using default model {s}", .{ last.model, s.model });
            }
        } else if (!explicit or mem.eql(u8, s.model, last.model)) {
            if (!explicit) s.assign("model", .session, last.model);
            layers.set(.session, .{ .id = last.model, .effort = @tagName(last.effort) });
        }
    }
    // Never let a project model override choose which saved credential to load.
    const trusted_id = if (s.sources[comptime keyIndex("model")] == .project) user_model else s.model;
    cli.id = s.model;
    const staged = if (options.preview) |p| p.options else ExplainOptions{};
    const selected = options.catalog_id orelse s.model;
    const flat_detail = options.catalog_id != null and s.providers.prefix(selected) == null and s.providerName() == null;
    var trusted: models.Selection = .{
        .id = options.catalog_id orelse trusted_id,
        .flat_fallback = if (flat_detail and s.providers.prefix(trusted_id) == null) trusted_id else null,
        .providers = s.providers,
        .selected = selected,
        .user = if (capture_user) .empty else null,
        .project = options.project,
    };
    const dir = try models.loadDirectory(arena, io, project, user, home, options.diagnostic, options.hint, if (staged.models_json) |bytes| .{
        .target = staged.target,
        .bytes = bytes,
    } else null, &trusted);
    return .{ .settings = s, .layers = layers, .directory = dir, .trusted = trusted, .home = home, .config_dir = config_dir };
}

/// Bind before validation so a failed launch still identifies the winning layers.
pub fn resolveModel(arena: Allocator, s: *schema.Settings, layers: Layers, entry: models.Entry, purpose: schema.Purpose) !provider.transport.Endpoints {
    if (purpose == .run or purpose == .probe) {
        const effort = try bind(s, layers, entry, purpose == .probe);
        s.reasoning_effort = entry.selectEffort(effort, purpose == .probe) catch |err| switch (err) {
            error.InvalidConfig => return s.invalid(arena, "reasoning_effort", err),
            error.UnsupportedEffort => {
                s.unsupportedEffort(arena, entry);
                return err;
            },
            else => return err,
        };
    }
    return s.connection(arena, purpose, entry.transportApi());
}

/// The config file, or the two together, that make every launch here fail with `err`.
pub fn faultyFile(a: Allocator, io: Io, project: Io.Dir, env: *const Env, err: anyerror) ?[]const u8 {
    const path = schema.location(env, "XDG_CONFIG_HOME", schema.absolute(env, "HOME") orelse "", ".config/hanu") orelse return null;
    const user = Io.Dir.path.join(a, &.{ path.root, path.relative, "config.json" }) catch return null;
    const shared = ".hanu/config.json";
    var files_env: Env = .init(a);
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME" }) |name| if (env.get(name)) |v| files_env.put(name, v) catch return null;
    for ([_]bool{ false, true }) |both| {
        var in = inputs(a, io, project, &files_env, &.{}, .{ .purpose = .run, .project = both }, false) catch |e| return if (e != err) null else if (both) shared else user;
        _ = resolveModel(a, &in.settings, in.layers, in.directory.get(in.settings.model) orelse .{}, .run) catch |e| {
            if (e != err) return null;
            if (!both) return user;
            return if (in.layers.get(.user).raw == null) shared else a.print("{s} with {s}", .{ user, shared }) catch null;
        };
    }
    return null;
}

pub fn resolve(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, options: schema.ResolveOptions) !Config {
    const loaded = try inputs(arena, io, project, env, flags, options, false);
    var s = loaded.settings;
    const purpose = options.purpose;
    const home = loaded.home;
    const config_dir = loaded.config_dir;
    const dir = loaded.directory;
    if (purpose == .skills or purpose == .mcp or purpose == .rsi) return .{
        .settings = s,
        .directory = .empty,
        .cache_dir = null,
        .urls = try provider.transport.endpoints(arena, s.base_url, .responses),
        .home = home,
        .config_dir = config_dir,
        .session_root = null,
    };
    // Unlisted flat IDs keep the configured flat API. Never borrow it across providers.
    if (options.catalog_id) |id| {
        if (dir.contains(id) or s.providerName() != null or s.providers.prefix(id) != null) s.model = id;
    }
    const entry = dir.get(s.model) orelse models.Entry{};
    const api = entry.transportApi();
    const urls = resolveModel(arena, &s, loaded.layers, entry, purpose) catch |err| {
        if (err == error.EffortRequired) std.log.warn("EffortRequired: choose --effort from {f}", .{std.json.fmt(entry.efforts.?, .{})});
        return err;
    };
    s.diagnostic = null; // Only this resolve reports through it.
    const cache_dir = schema.location(env, "XDG_CACHE_HOME", home, ".cache/hanu");
    if (purpose == .run and s.sources[comptime keyIndex("context_window")] == .default) {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const seen = try catalog.cached(scratch.allocator(), io, cache_dir, urls.base);
        if (catalog.reported(io, seen, s.wireModel()).max_input_tokens) |v| s.assign("context_window", .cache, v);
    }
    return .{
        .settings = s,
        .directory = dir,
        .cache_dir = cache_dir,
        .api = api,
        .trusted_api = loaded.trusted.api,
        .urls = urls,
        .home = home,
        .config_dir = config_dir,
        .session_root = if (purpose == .run) try sessionRoot(arena, io, project, env) else null,
    };
}

/// Resolve a single destination and its secrets from one config/catalog snapshot.
pub fn gateway(a: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, options: schema.ResolveOptions, authenticate: bool) !auth.Gateway {
    const cfg = try resolve(a, io, project, env, flags, options);
    const credential: auth.Credential = if (authenticate) try auth.load(a, io, cfg, env) else .{};
    const s = cfg.settings;
    return .{
        .cfg = cfg,
        .credential = credential,
        .aa_key = if (authenticate and options.purpose == .models) env.get(s.aa_api_key_env) orelse "" else "",
        .worker = if (authenticate) auth.workerKey(env, &s, credential.key) else .none,
    };
}

/// Resolve `${XDG_DATA_HOME:-$HOME/.local/share}/hanu`, or null without an absolute root.
pub fn dataRoot(arena: Allocator, env: *const Env) !?[]const u8 {
    if (schema.absolute(env, "XDG_DATA_HOME")) |dir| return try Io.Dir.path.join(arena, &.{ dir, "hanu" });
    const home = schema.absolute(env, "HOME") orelse return null;
    return try Io.Dir.path.join(arena, &.{ home, ".local/share", "hanu" });
}

/// Lowercase SHA-256 hex digest of the launch directory's canonical absolute path.
pub fn projectKey(arena: Allocator, io: Io, project: Io.Dir) ![64]u8 {
    const canon = try project.realPathFileAlloc(io, ".", arena);
    defer arena.free(canon);
    return m.BlobHash.of(canon).hex();
}

pub fn sessionRoot(arena: Allocator, io: Io, project: Io.Dir, env: *const Env) !?[]const u8 {
    const root = try dataRoot(arena, env) orelse return null;
    const key = try projectKey(arena, io, project);
    return try Io.Dir.path.join(arena, &.{ root, "sessions", &key });
}

/// One effective value (encoded JSON) and the layer it came from.
pub const Item = struct {
    key: []const u8,
    /// JSON in the selected file, or null when the field inherits.
    target: ?[]const u8,
    value: []const u8,
    source: []const u8,
};

/// Read target and effective values from one resolution, including staged files.
pub fn explain(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, options: ExplainOptions) ![]const Item {
    var preview: schema.Preview = .{ .options = options };
    const cfg = try resolve(arena, io, project, env, options.flags, .{ .purpose = .run, .diagnostic = options.diagnostic, .hint = options.hint, .preview = &preview });
    if (options.target_bytes) |out| out.* = preview.raw;
    return describe(arena, cfg.settings, preview.raw);
}

/// Describe the same snapshot that supplied the reviewed destination.
pub fn describe(arena: Allocator, settings: schema.Settings, raw: ?[]const u8) ![]const Item {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw orelse "{}", .{ .parse_numbers = false });
    const items = try arena.alloc(Item, keys.len);
    inline for (keys, 0..) |key, i| {
        items[i] = .{
            .key = key.name,
            .target = try targetText(arena, root.object, key),
            .value = try valueText(arena, settings, key.name),
            .source = @tagName(settings.sources[i]),
        };
    }
    return items;
}

fn targetText(a: Allocator, root: std.json.ObjectMap, key: schema.Key) !?[]const u8 {
    const v = if (mem.cutScalar(u8, key.name, '.')) |parts|
        (root.get(parts[0]) orelse return null).object.get(parts[1]) orelse return null
    else
        root.get(key.name) orelse return null;
    if (v == .null) return null;
    if (key.kind == .providers) return try std.json.Stringify.valueAlloc(a, v.object.keys(), .{});
    if (key.kind == .servers) return try mcp.summary(a, try mcp.parse(a, v));
    if (key.kind == .headers) {
        var s: schema.Settings = .{};
        try s.headers(a, v, .user);
        return try valueText(a, s, "extra_headers");
    }
    return try std.json.Stringify.valueAlloc(a, v, .{});
}

fn valueText(a: Allocator, s: schema.Settings, comptime name: []const u8) ![]const u8 {
    if (comptime mem.eql(u8, name, "providers")) return std.json.Stringify.valueAlloc(a, s.providers.entries.keys(), .{});
    if (comptime mem.eql(u8, name, "mcp_servers")) return mcp.summary(a, s.mcp_servers);
    if (comptime mem.eql(u8, name, "extra_headers")) {
        var hidden: std.json.ObjectMap = .empty;
        for (s.extra_headers) |h| try hidden.put(a, h.name, .{ .string = "<hidden>" });
        return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = hidden }, .{});
    }
    const value = if (comptime mem.cutScalar(u8, name, '.')) |parts|
        @field(@field(s, parts[0]), parts[1])
    else
        @field(s, name);
    return std.json.Stringify.valueAlloc(a, value, .{});
}

pub fn set(a: Allocator, io: Io, project: Io.Dir, env: *const Env, target: files.Target, changes: []const Edit.Change) !void {
    const edit = try Edit.prepare(a, io, project, env, target, changes, null);
    try edit.publish(a, io, project);
}

test {
    _ = files;
    _ = credentials;
    _ = prompt_overlay;
    _ = skills;
    _ = catalog;
    _ = @import("catalog_test.zig");
    _ = @import("config_test.zig");
}
