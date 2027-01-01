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
const provider = @import("hanu_provider");
const transport = provider.transport;
const A = std.mem.Allocator;
const Text = []const u8;
const eql = std.mem.eql;

pub const Context = struct {
    io: std.Io,
    project: std.Io.Dir,
    /// False: requests see the user files alone.
    in_project: bool = true,
    env: *const std.process.Environ.Map,
    flags: []const Text,
};

pub fn api(p: Choice.Provider) transport.Api {
    return switch (p) {
        .responses => .responses,
        .messages => .messages,
        inline else => |v| .{ .chat_completions = @field(transport.Profile, @tagName(v)) },
    };
}
pub fn kind(p: transport.Api) Choice.Provider {
    return switch (p) {
        .responses => .responses,
        .messages => .messages,
        .chat_completions => |profile| switch (profile) {
            inline else => |v| @field(Choice.Provider, @tagName(v)),
        },
    };
}

pub fn fields(a: A, id: Text, entry: models.Entry) !Choice.Fields {
    var out = Choice.Fields.initFill("");
    out.set(.id, id);
    if (entry.context_window) |v| out.set(.context_window, try a.print("{d}", .{v}));
    if (entry.max_tokens) |v| out.set(.max_tokens, try a.print("{d}", .{v}));
    if (entry.default_effort) |v| out.set(.default_effort, @tagName(v));
    if (entry.efforts) |levels| {
        var names: [std.enums.values(models.Effort).len]Text = undefined;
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
    inline for (std.enums.values(models.Patch.Field)) |field| {
        const f = @field(Choice.Field, @tagName(field));
        const value = p.values.get(f);
        if (!eql(u8, before.get(f), value)) {
            patch.fields.set(field, value);
            if (target == .project and @backingInt(field) >= @backingInt(models.Patch.Field.input)) return error.UserOnlyKey;
        }
    }
    return patch.apply(a, inputs.trusted.catalogs.get(target));
}

fn catalog(state: *Net.State, a: A, inputs: *const config.Inputs, s: schema.Settings) !void {
    const dir = inputs.directory;
    const rows = try a.alloc(Choice.Row, dir.count() + @as(usize, @intFromBool(!dir.contains(s.model))));
    var keys = dir.keyIterator();
    for (rows) |*row| {
        const id = try a.dupe(u8, if (keys.next()) |k| k.* else s.model);
        const e = dir.get(id) orelse models.Entry{};
        const effort = if (eql(u8, id, s.model)) s.reasoning_effort else e.selectEffort(null, false) catch "";
        row.* = .{
            .model = id,
            .provider = kind(e.transportApi()),
            .fields = try fields(a, id, e),
            .notes = if (e.notes) |text| try a.dupe(u8, text) else null,
            .levels = e.allowedEfforts(),
            .effort = std.meta.stringToEnum(models.Effort, effort),
            .price = e.price,
            .context_window = e.context_window orelse 0,
            .context_budget = 0,
            .max_tokens = e.max_tokens,
        };
    }
    state.models = rows;
    inline for (std.enums.values(Choice.Provider)) |p| {
        const tag = comptime @tagName(api(p));
        state.allowed.set(p, (models.Entry{ .api = @field(models.Api, tag) }).allowedEfforts());
    }
}

/// The raw `providers` object with this edit applied. Fields the form does not show stay as they are.
pub fn providers(a: A, raw: Text, root: std.json.Value, e: Net.Edit) !struct { text: Text, old_variable: ?Text } {
    if (!schema.validNamePart(e.name)) return error.InvalidName;
    var user: schema.Settings = .{};
    var layer: schema.Layer = .{};
    try user.apply(a, raw, &layer, true, .models);
    if (eql(u8, e.variable, user.api_key_env) or std.mem.startsWith(u8, e.variable, "MCP_")) return error.ReservedVariable;
    var map: std.json.Value = root.object.get("providers") orelse .null;
    if (map == .null) map = .{ .object = .empty };
    const slot = try map.object.getOrPut(a, e.name);
    if (e.add and slot.found_existing) return error.DuplicateEntry;
    if (!e.add and !slot.found_existing) return error.FileChanged;
    if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
    const obj = &slot.value_ptr.object;
    try obj.put(a, "base_url", .{ .string = e.url });
    try obj.put(a, "api_key_env", .{ .string = e.variable });
    if (e.clear_headers) _ = obj.orderedRemove("extra_headers");
    return .{ .text = try std.json.Stringify.valueAlloc(a, map, .{}), .old_variable = if (user.providers.entries.get(e.name)) |p| p.api_key_env else null };
}

pub const Batch = struct {
    inputs: config.Inputs,
    writes: files.Writes = .initFill(null),
    versions: [4]?[32]u8,
    raw: ?Text,
    edited: Text = "",
    /// The key variable a staged provider edit replaces.
    old_variable: ?Text = null,
    cfg: config.Config,
};

/// The connection of one named provider, whichever model the next launch uses.
fn gateway(a: A, batch: *const Batch, name: Text, api_: transport.Api) !config.Config {
    var cfg = batch.cfg;
    var s = batch.inputs.settings;
    // Launch overrides and a parent's worker key belong to the flat gateway.
    s.sources[comptime schema.keyIndex("base_url")] = .default;
    s.worker_base = null;
    s.model = try a.print("{s}/any", .{name});
    cfg.urls = try s.connection(a, .models, api_);
    cfg.settings = s;
    cfg.api = api_;
    cfg.trusted_api = api_;
    return cfg;
}

/// The API of this provider's first model in the user catalog, else of its saved key.
fn apiOf(inputs: *const config.Inputs, store: config.credentials.Store, name: Text) transport.Api {
    var first: ?Text = null;
    var ids = inputs.trusted.user.?.keyIterator();
    while (ids.next()) |id| if (eql(u8, inputs.settings.providers.prefix(id.*) orelse "", name)) {
        if (first == null or std.mem.lessThan(u8, id.*, first.?)) first = id.*;
    };
    if (first) |id| if (inputs.trusted.user.?.get(id).?.trustedApi()) |found| return found;
    return store.savedApi(name) orelse .responses;
}

/// Where one gateway's key comes from.
const Key = struct { live: Text = "", matching: ?Text = null, paste: Text = "" };

fn keyFor(ctx: *const Context, cfg: config.Config, store: config.credentials.Store) !Key {
    const found = try config.auth.environment(cfg, ctx.env);
    return .{ .live = if (found) |cred| cred.key else "", .matching = if (found == null) store.matchingKey(cfg) else null };
}

fn preview(ctx: *const Context, a: A, opts: config.ExplainOptions) !config.Inputs {
    var staged: schema.Preview = .{ .options = opts };
    return config.inputs(a, ctx.io, ctx.project, ctx.env, ctx.flags, .{ .purpose = .run, .project = ctx.in_project, .hint = opts.hint, .preview = &staged }, true);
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

pub fn prepare(ctx: *const Context, tmp: A, req: Panel.Request, options: config.ExplainOptions, edit: ?config.Edit) !Batch {
    const target = options.target;
    const net = req.connection;
    if (target == .project and (net.binding != null or net.edit != null)) return error.UserOnlyKey;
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

/// One gateway's public half. `bound` is set while its key is being changed.
fn describe(tmp: A, a: A, cfg: config.Config, store: config.credentials.Store, key: Key, bound: bool) !Net.State {
    const s = cfg.settings;
    var state: Net.State = .{ .provider = kind(cfg.api), .name = try a.dupe(u8, s.providerName() orelse "") };
    for (std.enums.values(Choice.Provider)) |k| if (store.has(s.providerName(), api(k))) {
        state.saved.insert(k);
    };
    // Never render a credential as part of the reviewed route. Reject a
    // misleading review instead of allowing a masked destination to be saved.
    const secrets = transport.Secrets{ .key = key.paste, .headers = s.extra_headers };
    state.mask_url = secrets.reflected(cfg.urls.http) or secrets.reflected(s.base_url);
    if (state.mask_url and bound) return error.ReflectedSecret;
    const hidden = if (bound) secrets else transport.Secrets{ .key = key.paste, .headers = &.{} };
    for ([_]Text{ cfg.urls.http, s.base_url, s.api_key_env, s.model }) |text| try checkReflection(store, hidden, key.live, text);
    var names: std.ArrayList(Text) = .empty;
    for (s.extra_headers) |h| {
        try checkReflection(store, hidden, key.live, h.name);
        try names.append(tmp, try tmp.print("{s}: *****", .{h.name}));
    }
    state.headers = try std.mem.join(a, ", ", names.items);
    if (!state.mask_url) {
        state.url = try a.dupe(u8, s.base_url);
        state.base = try a.dupe(u8, cfg.urls.base);
        state.destination = try a.dupe(u8, cfg.urls.http);
    }
    state.variable = try a.dupe(u8, s.api_key_env);
    state.source_kind = if (key.live.len != 0) .env else if (key.matching != null) .saved else .none;
    state.remote = (state.source_kind != .none or s.extra_headers.len != 0) and config.credentials.insecureHttp(cfg.urls.base);
    return state;
}

pub fn project(ctx: *const Context, tmp: A, a: A, req: Panel.Request, batch: *Batch) !Net.State {
    const launch = batch.cfg;
    const net = req.connection;
    const saving = req.action == .save;
    const nested = config.auth.nested(ctx.env) or eql(u8, launch.settings.api_key_env, "HANU_WORKER_KEY");
    const writing_key = if (net.binding) |b| b.op.writes() else false;
    const store = if (nested) config.credentials.Store{} else config.credentials.read(tmp, ctx.io, launch.home, if (writing_key) req.hint else null) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (writing_key) return error.UnsafeCredentials;
        break :blk config.credentials.Store{};
    };
    const old = config.version(store.original);
    if (net.revision) |rev| if (!std.meta.eql(rev.credentials, old)) return error.FileChanged;
    const name = launch.settings.providerName() orelse "";
    const target = if (net.edit) |e| e.name else if (net.binding) |b| b.name else name;
    // One review covers one destination: the next launch's gateway or another provider.
    const other = !eql(u8, target, name);
    if (net.binding) |b| if (!eql(u8, b.name, target)) return error.Unsaved;
    if (other) for (req.changes) |change| for ([_]Text{ "model", "base_url", "api_key_env", "extra_headers" }) |key| {
        if (eql(u8, change.key, key)) return error.Unsaved;
    };
    const cfg = if (other) try gateway(tmp, batch, target, if (net.binding) |b| api(b.provider) else apiOf(&batch.inputs, store, target)) else launch;
    const s = cfg.settings;
    var key = try keyFor(ctx, cfg, store);
    var revision = Net.Revision{ .files = if (saving) batch.inputs.versions() else batch.versions, .credentials = old };
    if (net.binding) |b| {
        if (b.provider != kind(cfg.api) or !eql(u8, b.url, s.base_url) or !eql(u8, b.variable, s.api_key_env)) return error.BindingConflict;
        if (b.op == .environment and key.live.len == 0) return error.MissingEnvironment;
        if (b.op.writes()) {
            if (nested or !std.meta.eql(cfg.trusted_api orelse return error.BindingConflict, cfg.api)) return error.BindingConflict;
            // A new provider may take over a key left under its name.
            const leftover = net.edit != null and net.edit.?.add and b.op == .save;
            if (net.revision == null or (!leftover and store.has(s.providerName(), cfg.api) != (b.op != .save))) return error.FileChanged;
            if (b.op.paste()) {
                const secret = b.secret orelse return error.MissingSecret;
                if (secret.missing) {
                    if (saving) return error.MissingSecret;
                } else {
                    key.paste = secret.bytes;
                    try provider.catalog.validateKey(key.paste);
                }
            }
            if (saving) {
                const write = try config.credentials.prepare(tmp, ctx.io, cfg.home, s.providerName(), cfg.api, cfg.urls.base, if (b.op == .remove) null else key.paste, net.confirmed_base);
                if (!std.meta.eql(config.version(write.original), old)) return error.FileChanged;
                batch.writes.set(.credentials, write);
                revision.credentials = config.version(write.bytes);
            }
            key.matching = if (b.op.paste()) key.paste else null;
        }
    }
    var reviewed = try describe(tmp, a, cfg, store, key, net.binding != null);
    if (saving) if (net.binding) |b| if (b.op.writes()) {
        if (b.op == .remove) reviewed.saved.remove(b.provider) else reviewed.saved.insert(b.provider);
    };
    const launch_key = if (other) try keyFor(ctx, launch, store) else key;
    var state = if (other) try describe(tmp, a, launch, store, launch_key, false) else reviewed;
    if (saving and launch.settings.worker_api_key_env != null) {
        const parent = if (launch_key.live.len != 0) launch_key.live else launch_key.matching orelse "";
        _ = try config.auth.workerKey(ctx.env, &launch.settings, parent);
    }
    const names = launch.settings.providers.entries.keys();
    const gateways = try a.alloc(Net.State, names.len);
    for (names, gateways, 0..) |id, *out, i| {
        if (eql(u8, id, target)) {
            out.* = reviewed;
            if (other) state.other = i;
        } else if (eql(u8, id, name)) {
            out.* = state;
        } else {
            const named = gateway(tmp, batch, id, apiOf(&batch.inputs, store, id)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => try gateway(tmp, batch, id, .responses),
            };
            // A bad key in an unused variable must not close Config.
            out.* = try describe(tmp, a, named, store, keyFor(ctx, named, store) catch .{}, false);
        }
    }
    state.gateways = gateways;
    state.revision = revision;
    state.project = req.scope == .project;
    if (!saving) {
        if (net.binding) |b| state.binding = try b.clone(a);
        if (net.edit) |e| state.edit = try e.clone(a);
        if (batch.writes.get(.@"models.json")) |w| {
            state.catalog = try a.dupe(u8, w.bytes);
            state.edited = try a.dupe(u8, batch.edited);
        }
    }
    try checkReflection(store, .{ .key = key.paste, .headers = &.{} }, key.live, batch.edited);
    // Compare the original file (or inherited default) with the entire
    // draft. A name still used by another credential stays private.
    var exposed: std.ArrayList(Text) = .empty;
    var replaced: std.ArrayList(Text) = .empty;
    if (batch.old_variable) |old_name| try replaced.append(tmp, old_name);
    for (req.changes) |change| {
        if (eql(u8, change.key, "api_key_env")) {
            try replaced.append(tmp, change.original orelse (schema.Settings{}).api_key_env);
        } else if (eql(u8, change.key, "worker_api_key_env") or eql(u8, change.key, "aa_api_key_env")) {
            try replaced.append(tmp, change.original orelse continue);
        }
    }
    if (!saving) for (replaced.items) |variable| {
        if (launch.settings.privateVariable(variable) or !ctx.env.contains(variable)) continue;
        try checkReflection(store, .{ .key = key.paste, .headers = s.extra_headers }, key.live, variable);
        try exposed.append(a, try a.dupe(u8, variable));
    };
    state.exposed = exposed.items;
    state.model = try a.dupe(u8, launch.settings.model);
    try catalog(&state, a, &batch.inputs, launch.settings);
    return state;
}

/// Never allocate or re-read a file after publication. Even an allocation
/// failure at that point must report the complete set of visible renames.
pub fn publish(ctx: *const Context, tmp: A, batch: *const Batch, result: *Panel.Result, hint: files.Hint) !void {
    var completed: files.Completed = .empty;
    files.publish(tmp, ctx.io, ctx.project, batch.writes, &completed, hint) catch |err| {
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
