//! Validate the public Config projection and the destination as one snapshot.
//! All reads and prepared writes, including partial failures, live in wiping
//! scratch. The panel gets only public fields and its own pending replacement.
const std = @import("std");
const config = @import("config");
const files = config.files;
const schema = config.schema;
const models = config.models;
const tui = @import("tui");
const Panel = tui.Config;
const Net = Panel.Connection;
const Choice = tui.ModelChoice;
const Adapter = @import("settings.zig");
const provider = @import("hanu_provider");
const transport = provider.transport;
const A = std.mem.Allocator;
const Text = []const u8;
const eql = std.mem.eql;

fn api(p: Net.Provider) transport.Api {
    return switch (p) {
        .responses => .responses,
        .messages => .messages,
        inline else => |v| .{ .chat_completions = @field(transport.Profile, @tagName(v)) },
    };
}
fn kind(p: transport.Api) Net.Provider {
    return switch (p) {
        .responses => .responses,
        .messages => .messages,
        .chat_completions => |profile| switch (profile) {
            inline else => |v| @field(Net.Provider, @tagName(v)),
        },
    };
}

fn fields(a: A, id: Text, entry: models.Entry) !Net.Fields {
    var out = Net.Fields.initFill("");
    out.set(.id, id);
    if (entry.context_window) |v| out.set(.context_window, try a.print("{d}", .{v}));
    if (entry.max_tokens) |v| out.set(.max_tokens, try a.print("{d}", .{v}));
    if (entry.default_effort) |v| out.set(.default_effort, @tagName(v));
    if (entry.efforts) |levels| {
        var names: [7]Text = undefined;
        for (levels, 0..) |v, i| names[i] = @tagName(v);
        out.set(.efforts, try std.mem.join(a, ",", names[0..levels.len]));
    }
    if (entry.price) |price| {
        out.set(.input, try Panel.rate(a, price.input));
        out.set(.output, try Panel.rate(a, price.output));
        if (price.cached_input) |v| out.set(.cached_input, try Panel.rate(a, v));
        if (price.cache_write) |v| out.set(.cache_write, try Panel.rate(a, v));
    }
    return out;
}

fn catalogPatch(a: A, inputs: *const config.Inputs, target: files.Target, p: Net.Patch) !Text {
    const id = p.values.get(.id);
    const entry = inputs.directory.get(id);
    if (p.add and entry != null) return error.DuplicateEntry;
    const old = entry orelse models.Entry{};
    const before = try fields(a, id, old);
    const source = if (target == .user) inputs.trusted.user.?.get(id) orelse models.Entry{} else old;
    var patch: models.Patch = .{ .id = id, .add = p.add };
    if (entry == null or p.provider != kind(old.transportApi()) or (target == .user and source.api == null and old.api != null)) patch.api = api(p.provider);
    var rates = false;
    inline for (std.enums.values(models.Patch.Field)) |field| {
        const f = @field(Net.Field, @tagName(field));
        const value = p.values.get(f);
        if (!eql(u8, before.get(f), value)) {
            patch.fields.set(field, value);
            if (@backingInt(field) >= @backingInt(models.Patch.Field.input)) rates = true;
        }
    }
    // Price is a single field in the catalog overlay, not four independent
    // overrides. A new project price needs its unchanged siblings too.
    if (rates and source.field_sources.price != target) {
        inline for (.{ "input", "output", "cached_input", "cache_write" }) |name| patch.fields.set(@field(models.Patch.Field, name), p.values.get(@field(Net.Field, name)));
    }
    return patch.apply(a, inputs.trusted.catalogs.get(target));
}

fn less(_: void, l: Choice.Row, r: Choice.Row) bool {
    return std.mem.lessThan(u8, l.model, r.model);
}

fn catalog(state: *Net.State, a: A, inputs: *const config.Inputs, s: schema.Settings) !void {
    const dir = inputs.directory;
    const rows = try a.alloc(Choice.Row, dir.count() + @as(usize, @intFromBool(!dir.contains(s.model))));
    var keys = dir.keyIterator();
    for (rows) |*row| {
        const id = try a.dupe(u8, if (keys.next()) |k| k.* else s.model);
        const e = dir.get(id) orelse models.Entry{};
        var levels: std.EnumSet(models.Effort) = .empty;
        for (std.enums.values(models.Effort)) |level| if (e.supports(level) orelse true) {
            levels.insert(level);
        };
        const effort = if (eql(u8, id, s.model)) s.reasoning_effort else e.selectEffort(null, false) catch "";
        row.* = .{
            .model = id,
            .provider = kind(e.transportApi()),
            .fields = try fields(a, id, e),
            .notes = if (e.notes) |text| try a.dupe(u8, text) else null,
            .levels = levels,
            .effort = std.meta.stringToEnum(models.Effort, effort),
            .price = e.price,
            .context_window = e.context_window orelse 0,
            .context_budget = 0,
            .max_tokens = e.max_tokens,
        };
    }
    std.mem.sort(Choice.Row, rows, {}, less);
    state.models = rows;
    for (std.enums.values(Net.Provider)) |p| {
        var list: std.ArrayList(Choice.Row) = .empty;
        for (rows) |row| if (row.provider == p) {
            try list.append(a, row);
        };
        state.by_provider.set(p, list.items);
    }
}

pub const Batch = struct {
    inputs: config.Inputs,
    writes: files.Writes = .initFill(null),
    versions: [4]?[32]u8,
    raw: ?Text,
    edited: Text = "",
    cfg: config.Config,
};

fn preview(ctx: *const Adapter, a: A, opts: config.ExplainOptions) !config.Inputs {
    var staged: schema.Preview = .{ .options = opts };
    return config.inputs(a, ctx.io, ctx.project, ctx.env, ctx.flags, .{ .purpose = .run, .preview = &staged }, true);
}

// Compare decoded entries, not whitespace. Keep number strings exact.
fn editedIds(a: A, original: ?Text, bytes: Text) !Text {
    const options: std.json.ParseOptions = .{ .parse_numbers = false };
    const before = if (original) |raw| (try std.json.parseFromSliceLeaky(std.json.Value, a, raw, options)).object.get("models").?.object else std.json.ObjectMap.empty;
    const after = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, options)).object.get("models").?.object;
    var ids: std.ArrayList(Text) = .empty;
    for (after.keys(), after.values()) |id, value| {
        if (before.get(id)) |old| {
            const left = try std.json.Stringify.valueAlloc(a, old, .{});
            const right = try std.json.Stringify.valueAlloc(a, value, .{});
            if (eql(u8, left, right)) continue;
        }
        try ids.append(a, id);
    }
    return std.mem.join(a, ", ", ids.items);
}

pub fn prepare(ctx: *const Adapter, tmp: A, req: Panel.Request, options: config.ExplainOptions, edit: ?config.Edit) !Batch {
    const target = options.target;
    const net = req.connection;
    if (target == .project and net.binding != null) return error.UserOnlyKey;
    var opts = options;
    var inputs = try preview(ctx, tmp, opts);
    const original = inputs.trusted.catalogs.get(target);
    var versions = inputs.versions();
    const index: usize = if (target == .user) 0 else 1;
    if (edit) |e| versions[index] = config.version(e.write.original);
    if (net.revision) |rev| if (!std.meta.eql(rev.files, versions)) return error.FileChanged;
    if (net.catalog) |bytes| {
        opts.models_json = bytes;
        inputs = try preview(ctx, tmp, opts);
    }
    if (net.patch) |p| {
        opts.models_json = try catalogPatch(tmp, &inputs, target, p);
        inputs = try preview(ctx, tmp, opts);
    }
    if (opts.models_json != null) {
        try models.validateUser(tmp, inputs.trusted.user.?);
        if (net.patch) |patch| {
            const id = patch.values.get(.id);
            var candidate = schema.Settings{ .model = id };
            _ = try config.bind(&candidate, inputs.layers, inputs.directory.get(id) orelse return error.InvalidModelsCatalog, false);
        }
        var expected = versions;
        expected[index + 2] = config.version(opts.models_json);
        if (edit) |e| expected[index] = config.version(e.write.bytes);
        if (!std.meta.eql(expected, inputs.versions())) return error.FileChanged;
    }
    var s = inputs.settings;
    const entry = inputs.directory.get(s.model) orelse models.Entry{};
    const urls = try config.resolveModel(tmp, &s, inputs.layers, entry, .run);
    const raw = inputs.layers.get(if (target == .user) .user else .project).raw;
    var batch: Batch = .{
        .inputs = inputs,
        .versions = versions,
        .raw = raw,
        .cfg = .{
            .settings = s,
            .api = entry.transportApi(),
            .trusted_api = inputs.trusted.api,
            .urls = urls,
            .home = inputs.home,
            .config_dir = inputs.config_dir,
            .directory = inputs.directory,
            .cache_dir = null,
            .session_root = null,
        },
    };
    if (edit) |e| batch.writes.set(.@"config.json", e.write);
    if (opts.models_json) |bytes| {
        batch.edited = try editedIds(tmp, original, bytes);
        if (batch.edited.len == 0) return batch;
        const path: files.Path = if (target == .user) schema.location(ctx.env, "XDG_CONFIG_HOME", inputs.home, ".config/hanu") orelse return error.MissingConfigHome else .{ .relative = ".hanu" };
        batch.writes.set(.@"models.json", .{ .path = path, .access = if (target == .user) .user else .project, .limit = models.file_limit, .original = original, .bytes = bytes });
    }
    return batch;
}

fn checkReflection(store: config.credentials.Store, secrets: transport.Secrets, live: Text, text: Text) !void {
    if (!Net.publicText(text) or store.reflected(text) or secrets.reflected(text) or (live.len != 0 and std.mem.find(u8, text, live) != null)) return error.ReflectedSecret;
}

pub fn project(ctx: *const Adapter, tmp: A, a: A, req: Panel.Request, batch: *Batch) !Net.State {
    const cfg = batch.cfg;
    const s = cfg.settings;
    const net = req.connection;
    const saving = req.action == .save;
    const p = kind(cfg.api);
    const nested = config.auth.nested(ctx.env) or eql(u8, s.api_key_env, "HANU_WORKER_KEY");
    const environment = try config.auth.environment(cfg, ctx.env);
    const live = if (environment) |cred| cred.key else "";
    const store = if (nested) config.credentials.Store{} else config.credentials.read(tmp, ctx.io, cfg.home) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (net.binding) |b| if (b.op.writes()) return error.UnsafeCredentials;
        break :blk config.credentials.Store{};
    };
    const old = config.version(store.original);
    if (net.revision) |rev| if (!std.meta.eql(rev.credentials, old)) return error.FileChanged;
    const revision = Net.Revision{ .files = if (saving) batch.inputs.versions() else batch.versions, .credentials = old };
    var state: Net.State = .{ .revision = revision, .provider = p };
    for (std.enums.values(Net.Provider)) |k| if (store.has(api(k))) {
        state.saved.insert(k);
    };
    var matching = if (environment == null) store.matchingKey(cfg) else null;
    var paste: Text = "";
    if (net.binding) |b| {
        if (b.provider != p or !eql(u8, b.url, s.base_url) or !eql(u8, b.variable, s.api_key_env)) return error.BindingConflict;
        if (b.op == .environment and live.len == 0) return error.MissingEnvironment;
        if (b.op.writes()) {
            if (nested or !std.meta.eql(cfg.trusted_api orelse return error.BindingConflict, cfg.api)) return error.BindingConflict;
            if (net.revision == null or store.has(cfg.api) != (b.op != .save)) return error.FileChanged;
            if (b.op.paste()) {
                const secret = b.secret orelse return error.MissingSecret;
                if (secret.missing) {
                    if (saving) return error.MissingSecret;
                } else {
                    paste = secret.bytes;
                    try provider.catalog.validateKey(paste);
                }
            }
            if (saving) {
                const write = try config.credentials.prepare(tmp, ctx.io, cfg.home, cfg.api, cfg.urls.base, if (b.op == .remove) null else paste, net.confirmed_base);
                if (!std.meta.eql(config.version(write.original), old)) return error.FileChanged;
                batch.writes.set(.credentials, write);
                state.revision.?.credentials = config.version(write.bytes);
                if (b.op == .remove) state.saved.remove(p) else state.saved.insert(p);
            }
            matching = if (b.op.paste()) paste else null;
        }
        if (!saving) state.binding = try b.clone(a);
    }
    if (saving and s.worker_api_key_env != null) {
        const parent = if (live.len != 0) live else matching orelse "";
        _ = try @import("launch.zig").workerKey(ctx.env, s.api_key_env, parent, s.worker_api_key_env);
    }
    if (!saving) if (batch.writes.get(.@"models.json")) |w| {
        state.catalog = try a.dupe(u8, w.bytes);
        state.edited = try a.dupe(u8, batch.edited);
    };
    // Never render a credential as part of the reviewed route. Reject a
    // misleading review instead of allowing a masked destination to be saved.
    const secrets = transport.Secrets{ .key = paste, .headers = s.extra_headers };
    // Compare the original file (or inherited default) with the entire
    // draft. A name still used by another credential stays private.
    var exposed: std.ArrayList(Text) = .empty;
    if (!saving) for (req.changes) |change| {
        const name = if (eql(u8, change.key, "api_key_env"))
            change.original orelse (schema.Settings{}).api_key_env
        else if (eql(u8, change.key, "worker_api_key_env") or eql(u8, change.key, "aa_api_key_env"))
            change.original orelse continue
        else
            continue;
        if (s.privateVariable(name) or !ctx.env.contains(name)) continue;
        try checkReflection(store, secrets, live, name);
        try exposed.append(a, try a.dupe(u8, name));
    };
    state.exposed = exposed.items;
    const url_masked = secrets.reflected(cfg.urls.http) or secrets.reflected(s.base_url);
    if (url_masked and net.binding != null) return error.ReflectedSecret;
    state.mask_url = url_masked;
    const keys_only = transport.Secrets{ .key = paste, .headers = &.{} };
    try checkReflection(store, keys_only, live, batch.edited);
    for ([_]Text{ cfg.urls.http, s.base_url, s.api_key_env, s.model }) |text| try checkReflection(store, if (net.binding != null) secrets else keys_only, live, text);
    var names: std.ArrayList(Text) = .empty;
    for (s.extra_headers) |h| {
        try checkReflection(store, if (net.binding != null) secrets else keys_only, live, h.name);
        try names.append(tmp, try tmp.print("{s}: *****", .{h.name}));
    }
    state.headers = try std.mem.join(a, ", ", names.items);
    if (!url_masked) {
        state.url = try a.dupe(u8, s.base_url);
        state.base = try a.dupe(u8, cfg.urls.base);
        state.destination = try a.dupe(u8, cfg.urls.http);
    }
    state.variable = try a.dupe(u8, s.api_key_env);
    state.model = try a.dupe(u8, s.model);
    const source: config.auth.Source = if (live.len != 0) .{ .env = s.api_key_env } else if (matching != null) .saved else .none;
    state.source_kind = switch (source) {
        .none => .none,
        .env => .env,
        .saved => .saved,
    };
    state.source = (try @import("launch.zig").selection(a, cfg, source)).key_source;
    state.remote = (source != .none or s.extra_headers.len != 0) and config.credentials.insecureHttp(cfg.urls.base);
    try catalog(&state, a, &batch.inputs, s);
    return state;
}

/// Never allocate or re-read a file after publication. Even an allocation
/// failure at that point must report the complete set of visible renames.
pub fn publish(ctx: *const Adapter, tmp: A, batch: *const Batch, result: *Panel.Result) !void {
    var completed: files.Completed = .empty;
    files.publish(tmp, ctx.io, ctx.project, batch.writes, &completed) catch |err| {
        if (completed.count() == 0) return err;
        var all = true;
        for (std.enums.values(files.Destination)) |dest| if (batch.writes.get(dest) != null and !completed.contains(dest)) {
            all = false;
        };
        if (all) {
            result.dir_sync_failed = true;
            return;
        }
        result.partial = if (completed.contains(.@"models.json")) (if (completed.contains(.credentials)) "models.json, credentials" else "models.json") else "credentials";
        result.restart = false;
    };
}
