//! What setup starts from, one request for the models, and one save through
//! the Config adapter. Setup sets the user's own configuration, so all of it
//! sees what a launch outside any project would.
const std = @import("std");
const config = @import("config");
const provider = @import("hanu_provider");
const tui = @import("tui");
const cli = @import("cli.zig");
const connection = @import("connection.zig");
const Adapter = @import("settings.zig");
const Setup = tui.Setup;
const Panel = tui.Config;
const Net = Panel.Connection;
const schema = config.schema;
const A = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Text = []const u8;
const eql = std.mem.eql;
const Self = @This();

const alone: schema.ResolveOptions = .{ .purpose = .run, .interactive = true, .project = false };

fn hinted(hint: config.files.Hint) schema.ResolveOptions {
    var options = alone;
    options.hint = hint;
    return options;
}

const default_variable = (schema.Settings{}).api_key_env;
const services = std.EnumArray(Setup.Service, struct { tui.ModelChoice.Provider, Text, Text }).init(.{
    .openai = .{ .responses, "https://api.openai.com/v1", "OPENAI_API_KEY" },
    .anthropic = .{ .messages, "https://api.anthropic.com", "ANTHROPIC_API_KEY" },
    .deepseek = .{ .deepseek, "https://api.deepseek.com", "DEEPSEEK_API_KEY" },
    .glm = .{ .glm, "https://api.z.ai/api/paas/v4", "ZAI_API_KEY" },
    .kimi = .{ .kimi, "https://api.moonshot.ai/v1", "MOONSHOT_API_KEY" },
    .compatible = .{ .responses, "", default_variable },
});

gpa: A,
io: std.Io,
env: *const Env,
flags: []const Text,
/// Saves see the user files alone. `route` adds the environment and flags.
files: Adapter,
/// The user files as they were when setup opened.
inputs: config.Inputs,
store: config.credentials.Store,
current: config.Config,
offers: std.EnumArray(Setup.Service, Setup.Offer) = undefined,
/// Why setup did not start from the current settings.
start: ?Setup.Trouble = null,
/// What overrides the choice, with `error.Overridden`.
culprit: Text = "",

/// Whether a plain `hanu` starts with setup: a chat, no user config, no saved key.
pub fn opens(a: A, io: std.Io, project: std.Io.Dir, env: *const Env, parsed: cli.Args) bool {
    if (parsed.session != null or parsed.cont or parsed.fork or parsed.pick) return false;
    if (config.auth.nested(env) or schema.absolute(env, "HOME") == null) return false;
    // A file that does not read is there: the usual start reports it.
    const inputs = config.inputs(a, io, project, env, parsed.flags, alone, false) catch return false;
    if (inputs.layers.get(.user).raw != null) return false;
    const store = config.credentials.read(a, io, inputs.home, null) catch return false;
    if (store.original != null) return false;
    const s = &inputs.settings;
    return s.sources[comptime schema.keyIndex("base_url")] == .default or !has(env, s.api_key_env);
}

/// `.saved` when the chat goes on.
pub fn run(gpa: A, io: std.Io, project: std.Io.Dir, env: *Env, flags: []const Text, first: bool, out: *std.Io.Writer) !Setup.Outcome {
    var memory = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&gpa));
    defer memory.deinit();
    var s: Self = undefined;
    const service = try s.init(memory.allocator(), gpa, io, project, env, flags);
    const settings = &s.current.settings;
    const outcome = try Setup.run(gpa, io, env, .{
        .language = settings.language.?,
        .version = @import("features").version,
        .config_dir = s.current.config_dir,
        .theme = settings.theme,
        .symbols = settings.symbols,
        .service = service,
        .offers = s.offers,
        .start = s.start,
        .first = first,
    }, s.hooks());
    if (first or outcome == .quit) return outcome;
    try out.print("{s}\n", .{Setup.done(settings.language.?)});
    try out.flush();
    return .{ .quit = 0 };
}

pub fn init(s: *Self, a: A, gpa: A, io: std.Io, project: std.Io.Dir, env: *const Env, flags: []const Text) !Setup.Service {
    const home = schema.absolute(env, "HOME") orelse return error.MissingConfigHome;
    const files_env = try a.create(Env);
    files_env.* = try env.clone(a);
    for (config.keys) |key| if (key.env) |name| {
        _ = files_env.swapRemove(name);
    };
    var start: ?Setup.Trouble = null;
    var hint: ?config.files.Refusal = null;
    const inputs = config.inputs(a, io, project, files_env, &.{}, hinted(&hint), false) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        start = .{ .why = .unusable, .refusal = hint };
        break :blk config.Inputs{ .settings = .{}, .layers = .initFill(.{}), .home = home, .config_dir = null, .trusted = .{ .id = "" } };
    };
    const launch = config.resolve(a, io, project, env, flags, alone) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        start = start orelse .{ .why = .defaults };
        var defaults: config.Config = .{ .settings = .{ .language = config.localeLanguage(env) }, .home = home, .config_dir = inputs.config_dir, .urls = undefined, .directory = .empty, .cache_dir = null, .session_root = null };
        defaults.urls = try provider.transport.endpoints(a, defaults.settings.base_url, .responses);
        break :blk defaults;
    };
    s.* = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .flags = flags,
        .files = .{ .gpa = gpa, .source = .{ .io = io, .project = project, .in_project = false, .env = files_env, .flags = &.{} }, .config_dir = inputs.config_dir },
        .inputs = inputs,
        .store = config.credentials.read(a, io, inputs.home, null) catch |err| if (err == error.OutOfMemory) return err else .{},
        .current = launch,
        .start = start,
    };
    const now = &s.current.settings;
    const set = now.providerName() == null and now.sources[comptime schema.keyIndex("base_url")] != .default;
    const current: ?Setup.Service = if (!set) null else switch (connection.kind(s.current.api)) {
        .messages => .anthropic,
        .responses => if (eql(u8, s.current.urls.base, services.get(.openai)[1])) .openai else .compatible,
        inline else => |kind| @field(Setup.Service, @tagName(kind)),
    };
    var live: ?Setup.Service = null;
    for (std.enums.values(Setup.Service)) |service| {
        const kind, const url, const variable = services.get(service);
        var offer: Setup.Offer = .{ .url = url, .variable = variable, .record = s.store.base(connection.api(kind)) };
        if (current == service) {
            offer.url = now.base_url;
            if (has(s.env, now.api_key_env)) offer.variable = now.api_key_env;
        }
        offer.live = has(s.env, offer.variable) and now.providerForVariable(offer.variable) == null;
        if (offer.live and live == null) live = service;
        s.offers.set(service, offer);
    }
    return current orelse live orelse .openai;
}

fn has(env: *const Env, variable: Text) bool {
    return if (env.get(variable)) |value| value.len != 0 else false;
}

fn apiOf(service: Setup.Service) provider.transport.Api {
    return connection.api(services.get(service)[0]);
}

fn hooks(s: *Self) Setup.Hooks {
    return .{ .ctx = s, .destination = destination, .connect = connect, .review = review, .save = save };
}

fn destination(_: *anyopaque, a: A, service: Setup.Service, url: Text) ?Setup.Destination {
    const base = (provider.transport.endpoints(a, url, apiOf(service)) catch return null).base;
    return .{ .url = base, .insecure = config.credentials.insecureHttp(base) };
}

fn baseOf(s: *Self, a: A, d: *const Setup.Draft) Text {
    return destination(s, a, d.service, d.url).?.url;
}

fn sameUrl(s: *Self, a: A, d: *const Setup.Draft, url: Text) bool {
    const old = destination(s, a, d.service, url) orelse return false;
    return eql(u8, old.url, s.baseOf(a, d));
}

pub fn review(ctx: *anyopaque, a: A, d: *const Setup.Draft) Setup.Review {
    const s: *Self = @ptrCast(@alignCast(ctx));
    const old = s.inputs.settings.api_key_env;
    var after = s.inputs.settings;
    after.api_key_env = s.variableOf(a, d);
    after.flat_keys = @splat(after.api_key_env);
    return .{
        .drops = std.mem.join(a, ", ", s.drops(a, d) catch &.{}) catch "",
        .exposed = if (has(s.env, old) and !after.privateVariable(old)) old else "",
    };
}

/// The user settings this choice cannot use.
fn drops(s: *Self, a: A, d: *const Setup.Draft) ![]const Text {
    var out: std.ArrayList(Text) = .empty;
    const user = &s.inputs.settings;
    const responses = apiOf(d.service) == .responses;
    const level = std.meta.stringToEnum(config.models.Effort, s.inputs.layers.get(.user).effort orelse "");
    for ([_]struct { Text, bool }{
        .{ "extra_headers", user.extra_headers.len != 0 and !s.sameUrl(a, d, user.base_url) },
        .{ "transport", user.transport == .ws and !responses },
        .{ "store", user.store and !responses },
        .{ "reasoning_effort", if (level) |l| s.entryOf(d).supports(l) == false else false },
    }) |setting| if (setting[1]) try out.append(a, setting[0]);
    return out.items;
}

/// The chosen model with this API, without the effort levels the API refuses.
fn entryOf(s: *const Self, d: *const Setup.Draft) config.models.Entry {
    var entry: config.models.Entry = switch (apiOf(d.service)) {
        .chat_completions => |profile| .{ .api = .chat_completions, .profile = profile },
        inline else => |_, tag| .{ .api = @field(config.models.Api, @tagName(tag)) },
    };
    const old = s.inputs.directory.get(d.model) orelse return entry;
    for (old.efforts orelse &.{}) |level| if (entry.supports(level) == false) return entry;
    entry.efforts = old.efforts;
    if (old.default_effort) |level| if (entry.supports(level) != false) {
        entry.default_effort = level;
    };
    return entry;
}

fn patch(s: *const Self, a: A, d: *const Setup.Draft, layers: config.Layers) !Net.Patch {
    const kind = services.get(d.service)[0];
    const old = s.inputs.directory.get(d.model);
    var values = try connection.fields(a, d.model, old orelse .{});
    if (kind != .messages) {
        values.set(.max_tokens, "");
    } else if (d.max_tokens) |n| if (values.get(.max_tokens).len == 0 and n != 0 and n <= std.math.maxInt(u32)) values.set(.max_tokens, try a.print("{d}", .{n}));
    const output = std.fmt.parseUnsigned(u64, values.get(.max_tokens), 10) catch d.max_tokens orelse 1;
    if (d.context_window) |n| if (values.get(.context_window).len == 0 and n >= output and fits(n, s.inputs.directory, layers)) values.set(.context_window, try a.print("{d}", .{n}));
    const next = s.entryOf(d);
    if (next.efforts == null) values.set(.efforts, "");
    if (next.default_effort == null) values.set(.default_effort, "");
    return .{ .add = old == null, .provider = kind, .values = values };
}

/// Whether every user budget resolves with this window, whichever models inherit it.
fn fits(window: u64, models: config.models.Directory, layers: config.Layers) bool {
    const off: config.models.SoftBudget = .off;
    var entries = models.valueIterator();
    while (entries.next()) |entry| _ = (entry.context_budget orelse off).resolve(window) catch return false;
    for (layers.values) |layer| _ = (layer.budget orelse off).resolve(window) catch return false;
    return true;
}

fn variableOf(s: *Self, a: A, d: *const Setup.Draft) Text {
    return switch (d.key) {
        .environment => s.offers.get(d.service).variable,
        .saved => if (s.sameUrl(a, d, s.inputs.settings.base_url)) s.inputs.settings.api_key_env else default_variable,
        .typed => default_variable,
    };
}

fn request(s: *Self, a: A, d: *const Setup.Draft, layers: config.Layers) !Panel.Request {
    const variable = s.variableOf(a, d);
    var changes: std.ArrayList(Panel.Change) = .empty;
    try changes.appendSlice(a, &.{
        .{ .key = "base_url", .text = d.url },
        .{ .key = "api_key_env", .text = variable, .original = s.inputs.settings.api_key_env },
        .{ .key = "model", .text = d.model },
    });
    if (d.theme) |name| try changes.append(a, .{ .key = "theme", .text = name });
    if (d.symbols) |set| try changes.append(a, .{ .key = "symbols", .text = @tagName(set) });
    for (try s.drops(a, d)) |key| try changes.append(a, .{ .key = key });
    var binding: Net.Binding = .{ .provider = services.get(d.service)[0], .url = d.url, .variable = variable, .op = switch (d.key) {
        .environment => .environment,
        .saved => .keep,
        .typed => if (s.offers.get(d.service).record == null) .save else .replace,
    } };
    if (d.key == .typed) {
        const typed = try a.create(Panel.Secret);
        typed.* = .{ .bytes = try a.dupe(u8, d.key.typed) };
        binding.secret = typed;
    }
    return .{
        .action = .stage,
        .version = config.version(s.inputs.layers.get(.user).raw),
        .changes = changes.items,
        .connection = .{
            .revision = .{ .files = s.inputs.versions(), .credentials = config.version(s.store.original) },
            .patch = try s.patch(a, d, layers),
            .binding = binding,
            .confirmed_base = if (d.confirmed) s.baseOf(a, d) else null,
        },
    };
}

/// Name the layer that keeps this field from being the user's choice, if one does.
fn outside(s: *Self, now: *const schema.Settings, comptime name: Text, comptime flag: Text) bool {
    const index = comptime schema.keyIndex(name);
    const source = now.sources[index];
    s.culprit = if (source == .flag) flag else schema.keys[index].env.?;
    return source == .flag or source == .env;
}

/// The next launch must use the URL, key and API on screen, whatever overrides the user file.
fn route(s: *Self, a: A, d: *const Setup.Draft, hint: config.files.Hint) !config.Inputs {
    if (s.start) |start| if (start.why == .unusable) return error.UnusableFile;
    const next = try config.inputs(a, s.io, s.files.source.project, s.env, s.flags, hinted(hint), false);
    if (!std.meta.eql(next.versions(), s.inputs.versions())) return error.FileChanged;
    const now = &next.settings;
    const entry = next.directory.get(now.model) orelse config.models.Entry{};
    if (s.outside(now, "model", "--model") and (now.providerName() != null or (d.model.len != 0 and !std.meta.eql(entry.transportApi(), apiOf(d.service))))) return error.Overridden;
    if (s.outside(now, "base_url", "--base-url") and !s.sameUrl(a, d, now.base_url)) return error.Overridden;
    const variable = s.variableOf(a, d);
    if (s.outside(now, "api_key_env", "--api-key-env") and !eql(u8, now.api_key_env, variable)) return error.Overridden;
    s.culprit = variable;
    if (d.key != .environment and has(s.env, variable)) return error.Overridden;
    return next;
}

pub fn connect(ctx: *anyopaque, a: A, d: *const Setup.Draft) Setup.Hooks.Reply {
    const s: *Self = @ptrCast(@alignCast(ctx));
    var failure: provider.catalog.Failure = .{};
    var hint: ?config.files.Refusal = null;
    const found = s.list(a, d, &failure, &hint) catch |err| return .{
        .trouble = s.trouble(a, d, err, failure.status, hint),
    };
    return .{ .found = found };
}

fn list(s: *Self, a: A, d: *const Setup.Draft, failure: *provider.catalog.Failure, hint: config.files.Hint) !Setup.Found {
    const next = try s.route(a, d, hint);
    if (d.key == .typed) _ = config.credentials.read(a, s.io, s.inputs.home, hint) catch return error.UnsafeCredentials;
    const api = apiOf(d.service);
    const base = s.baseOf(a, d);
    const key = try s.keyOf(a, d);
    const headers = if (s.sameUrl(a, d, next.settings.base_url)) next.settings.extra_headers else &.{};
    const rows = try a.dupe(provider.catalog.Model, try provider.catalog.gateway(Panel.Hidden.wiping(&s.gpa), a, s.io, base, null, .{ .api = api, .key = key, .headers = headers }, cli.user_agent, failure));
    for (rows) |row| {
        if (row.created == null) break;
    } else std.mem.sort(provider.catalog.Model, rows, {}, newer);
    const models = try a.alloc(Setup.Model, rows.len);
    var first: ?usize = null;
    var usual: ?usize = null;
    for (rows, models, 0..) |row, *model, i| {
        model.* = .{ .id = row.id, .context_window = row.max_input_tokens, .max_tokens = row.max_tokens };
        if (eql(u8, row.id, s.current.settings.model)) first = i;
        if (d.service == .openai and eql(u8, row.id, (schema.Settings{}).model)) usual = i;
    }
    return .{
        .host = host(base),
        .models = models,
        .first = first orelse usual orelse 0,
    };
}

fn keyOf(s: *Self, a: A, d: *const Setup.Draft) !Text {
    if (d.key == .typed) return d.key.typed;
    if (d.key == .environment) return s.env.get(s.variableOf(a, d)).?;
    var target = s.current;
    target.api = apiOf(d.service);
    target.trusted_api = target.api;
    target.urls = try provider.transport.endpoints(a, d.url, target.api);
    target.settings.model = "any";
    return s.store.matchingKey(target) orelse error.FileChanged;
}

fn newer(_: void, l: provider.catalog.Model, r: provider.catalog.Model) bool {
    return l.created.? > r.created.?;
}

/// The service setup knows at the host of `url`, else that host.
pub fn serviceName(url: Text) Text {
    const uri = std.Uri.parse(url) catch return "?";
    const name = (uri.host orelse return "?").percent_encoded;
    for (std.enums.values(Setup.Service)) |service| {
        if (service != .compatible and std.ascii.eqlIgnoreCase(name, host(services.get(service)[1]))) return service.label();
    }
    return name;
}

fn host(base: Text) Text {
    const start = std.mem.find(u8, base, "://").? + 3;
    return base[start .. std.mem.findScalarPos(u8, base, start, '/') orelse base.len];
}

pub fn save(ctx: *anyopaque, a: A, d: *const Setup.Draft) ?Setup.Trouble {
    const s: *Self = @ptrCast(@alignCast(ctx));
    var hint: ?config.files.Refusal = null;
    const result = s.write(a, d, &hint) catch |err| return s.trouble(a, d, err, 0, hint);
    if (result.partial.len != 0) return .{ .why = .partial, .detail = result.partial };
    if (result.dir_sync_failed) std.log.warn("settings saved, but the directory could not be synced to disk", .{});
    return null;
}

fn write(s: *Self, a: A, d: *const Setup.Draft, hint: config.files.Hint) !Panel.Result {
    if (!config.models.validId(d.model)) return error.InvalidModelsCatalog;
    const launch = try s.route(a, d, hint);
    var req = try s.request(a, d, launch.layers);
    req.hint = hint;
    const service = s.files.service();
    const staged = try service.apply(service.ctx, a, req);
    // The adapter saw the files. The next launch adds the environment and flags.
    var preview: schema.Preview = .{ .options = .{ .config_json = staged.config, .models_json = staged.state.catalog } };
    var options = alone;
    options.preview = &preview;
    const next = try config.resolve(a, s.io, s.files.source.project, s.env, s.flags, options);
    const now = &next.settings;
    _ = try config.auth.environment(next, s.env);
    _ = config.auth.workerKey(s.env, now, try s.keyOf(a, d)) catch return error.BadWorkerKey;
    _ = tui.theme.load(a, s.io, next.config_dir, now.theme, d.background) catch |err| return if (s.outside(now, "theme", "--theme")) error.Overridden else err;
    req.action = .save;
    req.connection.patch = null;
    req.connection.catalog = staged.state.catalog;
    return service.apply(service.ctx, a, req);
}

/// Never the response, and an error's name only when nothing better is known.
fn trouble(s: *Self, a: A, d: *const Setup.Draft, err: anyerror, status: u16, hint: ?config.files.Refusal) Setup.Trouble {
    if (hint) |refusal| return .{ .why = .failed, .refusal = refusal };
    const at = host(s.baseOf(a, d));
    return switch (err) {
        error.HttpStatus => switch (status) {
            401 => .{ .why = .rejected },
            403 => .{ .why = .refused },
            300...399, 404 => .{ .why = .no_list },
            else => .{ .why = .status, .detail = a.print("{d}", .{status}) catch "" },
        },
        error.InvalidResponse => .{ .why = .no_list },
        error.Timeout => .{ .why = .timeout },
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .{ .why = .tls, .detail = at },
        error.InvalidList, error.MissingId, error.InvalidId, error.InvalidField, error.DuplicateModel, error.SyntaxError, error.UnexpectedEndOfInput, error.TruncatedResponse, error.ResponseTooLarge => .{ .why = .unreadable },
        error.Overridden => .{ .why = .overridden, .detail = s.culprit },
        error.BadWorkerKey => .{ .why = .failed, .detail = "worker_api_key_env" },
        error.FileChanged => .{ .why = .changed },
        error.UnsafeCredentials => .{ .why = .unsafe },
        error.InvalidCredential => .{ .why = .bad_key },
        error.ReflectedSecret => .{ .why = .reflected },
        error.Unsaved => .{ .why = .collision },
        error.UnusableFile => s.start.?,
        error.EffortRequired => .{ .why = .effort },
        error.InvalidModelsCatalog => .{ .why = .bad_model },
        error.UnknownHostName, error.NameServerFailure, error.ConnectionRefused, error.NetworkUnreachable, error.HostUnreachable, error.ConnectionResetByPeer, error.ConnectionTimedOut, error.HttpConnectionClosing => .{ .why = .unreachable_host, .detail = at },
        else => .{ .why = .failed, .detail = @errorName(err) },
    };
}
