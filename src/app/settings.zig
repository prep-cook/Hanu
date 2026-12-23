//! Resolve the launch layers outside the view lock. Saved secrets stay in
//! scratch. Draft replacements return only in wipeable, non-display fields.
const std = @import("std");
const config = @import("config");
const tui = @import("tui");
const Panel = tui.Config;
const schema = config.schema;
const Adapter = @This();
const connection = @import("connection.zig");
const A = std.mem.Allocator;
const Text = []const u8;

gpa: A,
io: std.Io,
project: std.Io.Dir,
/// False: requests see the user files alone.
in_project: bool = true,
env: *const std.process.Environ.Map,
flags: []const Text,
config_dir: ?Text,

pub fn service(self: *const Adapter) Panel.Service {
    return .{ .ctx = self, .apply = apply };
}

fn group(key: Text) Panel.Group {
    if (std.mem.startsWith(u8, key, "retry.")) return .retry;
    if (std.mem.startsWith(u8, key, "background.")) return .tools;
    for ([_]Text{ "handoff_note", "skills_dirs", "mcp_servers" }) |name| if (std.mem.eql(u8, key, name)) return .tools;
    for ([_]Text{ "theme", "symbols", "language", "tui" }) |name| if (std.mem.eql(u8, key, name)) return .appearance;
    for ([_]Text{ "model", "context_window", "context_budget", "reasoning_effort" }) |name| if (std.mem.eql(u8, key, name)) return .model;
    return .connection;
}

fn choices(self: *const Adapter, a: A, key: schema.Key) ![]const Text {
    if (key.kind == .boolean) return &.{ "false", "true" };
    if (std.mem.eql(u8, key.name, "theme")) {
        const names = try tui.theme.listNames(self.io, self.config_dir);
        const list = try a.alloc(Text, names.len);
        for (list, names.items[0..names.len]) |*dst, *name| dst.* = try a.dupe(u8, name.text());
        return list;
    }
    inline for (.{ .{ "language", schema.Language }, .{ "tui", schema.Display }, .{ "symbols", schema.Symbols }, .{ "transport", schema.Transport }, .{ "reasoning_effort", config.models.Effort } }) |pair| {
        if (std.mem.eql(u8, key.name, pair[0])) return std.meta.fieldNames(pair[1]);
    }
    return &.{};
}

fn scalar(a: A, encoded: Text) !Text {
    if (encoded.len != 0 and encoded[0] == '"') return std.json.parseFromSliceLeaky(Text, a, encoded, .{ .allocate = .alloc_always });
    return a.dupe(u8, encoded);
}

const version = config.version;

const Value = std.json.Value;

fn json(a: A, text: Text) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{ .parse_numbers = false });
}

fn map(root: Value, key: Text) std.json.ObjectMap {
    const field = root.object.get(key) orelse return .empty;
    return if (field == .object) field.object else .empty;
}

/// Project only names, paths and binding names, never saved values or argv.
fn projectEntries(a: A, tmp: A, r: Panel.Row, root: Value) ![]const Panel.Entry {
    var entries: std.ArrayList(Panel.Entry) = .empty;
    if (r.is("skills_dirs")) {
        const paths = try json(tmp, r.target orelse r.value);
        for (paths.array.items, 0..) |path, i| try entries.append(a, .{
            .name = try a.dupe(u8, path.string),
            .saved_index = if (r.target != null) i else null,
        });
    } else if (r.target != null) {
        if (r.is("extra_headers")) {
            // The effective projection folds case variants. Edit the actual
            // layer so a different entry's edit never drops a shadowed header.
            for (map(root, r.key).keys()) |key| {
                const name = try a.dupe(u8, key);
                try entries.append(a, .{ .name = name, .saved = name });
            }
        } else {
            const servers = map(root, r.key);
            for (servers.keys(), servers.values()) |key, server| {
                const name = try a.dupe(u8, key);
                const env = map(server, "env");
                var bindings: std.Io.Writer.Allocating = .init(a);
                for (env.keys(), env.values(), 0..) |target, source, i| {
                    if (i > 0) try bindings.writer.writeByte(' ');
                    try bindings.writer.print("{s}={s}", .{ target, source.string });
                }
                try entries.append(a, .{ .name = name, .saved = name, .command = try a.dupe(u8, server.object.get("command").?.string), .bindings = bindings.written(), .args = if (server.object.get("args")) |args| args.array.items.len != 0 else false });
            }
        }
    }
    return entries.items;
}

fn serverValue(a: A, entry: Panel.Entry, old: ?Value, secret: ?Text) !Value {
    var server = old orelse Value{ .object = .empty };
    try server.object.put(a, "transport", .{ .string = "stdio" });
    try server.object.put(a, "command", .{ .string = entry.command });
    if (secret) |bytes| {
        const args = json(a, bytes) catch return error.InvalidArguments;
        if (args != .array) return error.InvalidArguments;
        for (args.array.items) |arg| if (arg != .string) return error.InvalidArguments;
        try server.object.put(a, "args", args);
    }
    var env: Value = .{ .object = .empty };
    var it = std.mem.tokenizeScalar(u8, entry.bindings, ' ');
    while (it.next()) |pair| {
        const target, const source = std.mem.cutScalar(u8, pair, '=') orelse return error.InvalidBinding;
        if (env.object.contains(target)) return error.InvalidBinding;
        try env.object.put(a, target, .{ .string = source });
    }
    if (env.object.count() != 0 or server.object.contains("env")) try server.object.put(a, "env", env);
    return server;
}

fn collection(a: A, root: Value, key: Text, entries: []const Panel.Entry, saving: bool) !Text {
    const kind = (schema.findKey(key) orelse return error.UnknownKey).kind;
    if (kind == .list) {
        const paths = try a.alloc(Text, entries.len);
        for (entries, paths) |e, *path| path.* = e.name;
        return std.json.Stringify.valueAlloc(a, paths, .{});
    }
    const saved = map(root, key);
    var obj: Value = .{ .object = .empty };
    for (entries, 0..) |e, i| {
        if (e.missing() and saving) return error.MissingSecret;
        const old = if (e.saved) |name| saved.get(name) orelse return error.InvalidConfig else null;
        const secret: ?Text = if (e.secret) |s| if (s.missing) null else s.bytes else null;
        const value: Value = switch (kind) {
            .headers => blk: {
                const value = secret orelse if (old) |v| v.string else if (e.missing()) "" else return error.MissingSecret;
                try @import("hanu_provider").transport.validateHeader(.{ .name = e.name, .value = value });
                if (e.name.len + value.len > 8192) return error.HeaderTooLong;
                for (entries[0..i]) |prior| {
                    if (!std.ascii.eqlIgnoreCase(prior.name, e.name)) continue;
                    // Retain existing variants, but never introduce a collision.
                    if (!std.mem.eql(u8, prior.saved orelse "", prior.name) or
                        !std.mem.eql(u8, e.saved orelse "", e.name)) return error.DuplicateEntry;
                }
                break :blk .{ .string = value };
            },
            .servers => try serverValue(a, e, old, secret),
            else => return error.InvalidConfig,
        };
        if (obj.object.contains(e.name)) return error.DuplicateEntry;
        try obj.object.put(a, e.name, value);
    }
    if (kind == .servers) _ = config.mcp.parse(a, obj) catch |err| {
        // Distinguish invalid bindings without duplicating MCP variable rules.
        for (obj.object.values()) |*v| _ = v.object.orderedRemove("env");
        _ = try config.mcp.parse(a, obj);
        return if (err == error.InvalidConfig) error.InvalidBinding else err;
    };
    return std.json.Stringify.valueAlloc(a, obj, .{});
}

fn apply(ctx: *const anyopaque, a: A, req: Panel.Request) !Panel.Result {
    const self: *const Adapter = @ptrCast(@alignCast(ctx));
    var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&self.gpa));
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const target: config.files.Target = if (req.scope == .user) .user else .project;
    var raw: ?Text = null;
    var options: config.ExplainOptions = .{ .target = target, .flags = self.flags, .target_bytes = &raw, .hint = req.hint };
    var edit: ?config.Edit = null;
    var changed: [config.keys.len]bool = @splat(false);
    var old_variable: ?Text = null;
    var net = req.connection;
    if (req.changes.len != 0 or net.edit != null) {
        if (target == .project and net.edit != null) return error.UserOnlyKey;
        var changes = try tmp.alloc(config.Edit.Change, req.changes.len + @intFromBool(net.edit != null));
        var original: ?Value = null;
        if (net.edit) |staged| {
            _ = try config.explain(tmp, self.io, self.project, self.env, options);
            if (!std.meta.eql(req.version, version(raw))) return error.FileChanged;
            original = try json(tmp, raw orelse "{}");
            const before = try std.json.Stringify.valueAlloc(tmp, original.?.object.get("providers"), .{});
            const after = try connection.providers(tmp, raw orelse "{}", original.?, staged);
            changes[req.changes.len] = .{ .name = "providers", .text = after.text };
            old_variable = after.old_variable;
            // Changing only the key leaves the file alone.
            if (eql(u8, before, after.text)) {
                net.edit = null;
                changes = changes[0..req.changes.len];
            }
        }
        for (changes[0..req.changes.len], req.changes) |*dst, change| {
            const key = schema.findKey(change.key) orelse return error.UnknownKey;
            if (target == .project and key.user_only) return error.UserOnlyKey;
            dst.* = .{
                .name = change.key,
                .text = change.text,
                .preserve_entries = true,
            };
            if (change.entries) |entries| {
                if (key.kind == .list) {
                    const indices = try tmp.alloc(?usize, entries.len);
                    for (entries, indices) |e, *index| index.* = e.saved_index;
                    dst.path_indices = indices;
                }
                if (original == null) {
                    _ = try config.explain(tmp, self.io, self.project, self.env, options);
                    if (!std.meta.eql(req.version, version(raw))) return error.FileChanged;
                    original = try json(tmp, raw orelse "{}");
                }
                const before = try std.json.Stringify.valueAlloc(tmp, original.?.object.get(change.key), .{});
                dst.text = try collection(tmp, original.?, change.key, entries, req.action == .save);
                for (config.keys, 0..) |k, i| if (std.mem.eql(u8, k.name, change.key)) {
                    changed[i] = !std.mem.eql(u8, before, dst.text.?);
                    break;
                };
            }
        }
        if (changes.len != 0) {
            edit = try config.Edit.prepare(tmp, self.io, self.project, self.env, target, changes, req.hint);
            // files.publish also checks under lock. This check extends that protection
            // back to the first displayed snapshot, across staging and review.
            if (!std.meta.eql(req.version, version(edit.?.write.original))) return error.FileChanged;
            options.config_json = edit.?.write.bytes;
        }
    }
    var staged = req;
    staged.connection = net;
    var batch = try connection.prepare(self, tmp, staged, options, edit);
    batch.old_variable = old_variable;
    raw = batch.raw;
    const items = try config.describe(tmp, batch.cfg.settings, raw);
    const saving = req.action == .save;
    const root = try json(tmp, raw orelse "{}");
    const state = try connection.project(self, tmp, a, staged, &batch);
    // Provider, API key, one row per named provider and Add provider replace the raw map.
    const rows = try a.alloc(Panel.Row, items.len + 2 + state.gateways.len);
    var result: Panel.Result = .{
        .rows = rows,
        .version = if (edit != null and !saving) req.version else version(raw),
        .state = state,
        .config = if (saving) null else if (edit) |e| try a.dupe(u8, e.write.bytes) else null,
    };
    const local = batch.inputs.directory.get(result.state.model) orelse config.models.Entry{};
    const named = result.state.name.len != 0;
    const provider_label = if (named) result.state.name else result.state.provider.label();
    rows[0] = .{ .key = "provider", .source = if (named) "user" else if (local.api == null) "default" else "models.json", .value = provider_label, .user_only = true };
    var index: usize = 1;
    for (std.enums.values(Panel.Group)) |section| {
        for (items, config.keys, 0..) |item, key, key_index| {
            if (key.kind == .providers or group(item.key) != section) continue;
            if (std.mem.eql(u8, item.key, "worker_api_key_env")) {
                const live = state.source_kind == .env;
                const saved = state.source_kind == .saved;
                rows[index] = .{
                    .key = "api_key",
                    .source = if (live) "env" else if (saved) "saved" else "",
                    .value = if (live) state.variable else if (saved) provider_label else "none",
                    .user_only = true,
                    .changed = state.other == null and state.op().writes(),
                };
                index += 1;
                for (state.gateways, 0..) |g, i| {
                    const edited = if (state.edit) |e| eql(u8, e.name, g.name) else false;
                    rows[index] = .{
                        .key = try a.print("{s}/", .{g.name}),
                        .source = "user",
                        .value = if (g.mask_url) "*****" else g.url,
                        .user_only = true,
                        .changed = edited or (state.other == i and state.op().writes()),
                    };
                    index += 1;
                }
                rows[index] = .{ .key = Panel.Connection.add_row, .source = "", .value = "", .user_only = true };
                index += 1;
            }
            const row = &rows[index];
            index += 1;
            const masked = result.state.mask_url and std.mem.eql(u8, item.key, "base_url");
            // These rows show the named provider's values. Its own form edits them.
            const flat = !named or !Panel.Connection.connectionRow(.{ .key = key.name, .source = "", .value = "" });
            const field = if (!flat) null else if (item.target) |s| if (masked) "*****" else try scalar(a, s) else null;
            row.* = .{
                .group = section,
                .key = key.name,
                .source = item.source,
                .value = if (masked) "*****" else try scalar(a, item.value),
                .target = field,
                .original = field,
                .choices = try self.choices(a, key),
                .user_only = key.user_only,
                .collection = key.kind == .list or key.kind == .headers or key.kind == .servers,
                .env = if (std.mem.eql(u8, item.source, "env")) key.env else null,
            };

            // Count the effective layer, not the editable target. Overrides and
            // case folding can make the two collections different sizes.
            if (row.collection) row.effective_count = switch (try json(tmp, item.value)) {
                .array => |list| list.items.len,
                .object => |obj| obj.count(),
                else => return error.InvalidConfig,
            };
            if (row.is("tui")) result.display = .{ .requested = @tagName(std.meta.stringToEnum(schema.Display, row.value).?), .source = row.source };
            for (req.changes) |change| {
                if (!row.is(change.key)) continue;
                if (masked) return error.ReflectedSecret;
                if ((row.is("base_url") or row.is("api_key_env")) and std.mem.eql(u8, row.source, "flag")) return error.BindingConflict;
                if (row.locked(req.scope)) return error.InvalidConfig;
                if (!saving) row.original = if (change.original) |s| try a.dupe(u8, s) else null;
                if (!saving) if (change.entries) |entries| {
                    const draft = try a.alloc(Panel.Entry, entries.len);
                    for (entries, draft) |e, *out| out.* = try e.clone(a);
                    row.entries = draft;
                    row.changed = changed[key_index];
                    for (draft) |e| if (e.missing()) {
                        row.changed = true;
                        break;
                    };
                };
                if (!saving and !row.pending()) continue;
                if (row.is("language")) result.language = std.meta.stringToEnum(schema.Language, row.value).?;
                if (row.is("theme")) {
                    if (field) |name| {
                        if (!std.mem.eql(u8, name, row.value)) _ = try tui.theme.load(tmp, self.io, self.config_dir, name);
                    }
                    result.palette = try tui.theme.load(tmp, self.io, self.config_dir, row.value);
                }
            }
            if (row.collection and row.entries.len == 0) row.entries = try projectEntries(a, tmp, row.*, root);
        }
    }
    if (saving) {
        result.restart = net.edit != null or batch.writes.get(.@"models.json") != null or batch.writes.get(.credentials) != null;
        for (req.changes) |change| {
            if (group(change.key) == .connection or std.mem.eql(u8, change.key, "model")) result.restart = true;
        }
        const reviewed = state.reviewed();
        if (reviewed.mask_url and result.restart) return error.ReflectedSecret;
        if (reviewed.remote and result.restart and !std.mem.eql(u8, req.connection.confirmed_base orelse return error.InsecureHttp, reviewed.base)) return error.InsecureHttp;
        try connection.publish(self, tmp, &batch, &result, req.hint);
    }
    return result;
}

const rt = @import("hanu_runtime");
const Effort = config.models.Effort;
const Entry = config.models.Entry;
const Model = tui.ModelChoice;
const eql = std.mem.eql;

pub const Selection = struct {
    settings: *const Adapter,
    launch: *const config.Config,
    saved_key: bool,

    pub fn service(self: *const Selection) Model.Service {
        return .{ .ctx = self, .load = load, .confirm = confirm };
    }

    const Snapshot = struct {
        inputs: config.Inputs,
        compatible: bool,
    };

    fn sameHeaders(lhs: []const std.http.Header, rhs: []const std.http.Header) bool {
        if (lhs.len != rhs.len) return false;
        for (lhs, rhs) |l, r| if (!std.ascii.eqlIgnoreCase(l.name, r.name) or !eql(u8, l.value, r.value)) return false;
        return true;
    }

    fn read(self: *const Selection, a: A, hint: config.files.Hint) !Snapshot {
        const ctx = self.settings;
        const inputs = try config.inputs(a, ctx.io, ctx.project, ctx.env, ctx.flags, .{ .purpose = .run, .hint = hint }, true);
        var disk = inputs.settings;
        const fixed = self.launch.settings;
        // Compare the running gateway, not a new default from disk or a prefix it has since gained.
        disk.model = if (fixed.providerName() != null) fixed.model else "any";
        if (!eql(u8, disk.providerName() orelse "", fixed.providerName() orelse "")) return .{ .inputs = inputs, .compatible = false };
        const urls = disk.connection(a, .run, self.launch.api) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{ .inputs = inputs, .compatible = false },
        };
        const compatible = eql(u8, urls.base, self.launch.urls.base) and eql(u8, disk.api_key_env, fixed.api_key_env) and
            disk.store == fixed.store and disk.transport == fixed.transport and
            sameHeaders(disk.extra_headers, fixed.extra_headers);
        return .{ .inputs = inputs, .compatible = compatible };
    }

    /// Without a choice of model, `id` keeps the live connection whatever its prefix now names.
    fn row(self: *const Selection, snap: *const Snapshot, live: rt.Selection, id: Text, chosen: bool) Model.Row {
        const settings = &snap.inputs.settings;
        const gateway = settings.providerOf(id) orelse "";
        const elsewhere = !eql(u8, gateway, self.launch.settings.providerName() orelse "");
        const reopens = chosen and elsewhere;
        const current = eql(u8, id, live.model) and !reopens;
        const found = config.models.capabilities(snap.inputs.directory, id, settings.providerOf(id));
        var entry = found orelse (if (reopens) null else self.launch.directory.get(id)) orelse Entry{};
        // Effort changes keep the live API and its already-authorized key.
        if (current) entry.api = switch (self.launch.api) {
            .messages => .messages,
            .chat_completions => .chat_completions,
            .responses => .responses,
        };
        var levels: std.EnumSet(Effort) = .empty;
        for (std.enums.values(Effort)) |level| {
            if (entry.supports(level) orelse true) levels.insert(level);
        }
        if (current) return .{
            .model = id,
            .notes = entry.notes,
            .levels = if (found == null) levels.intersectWith(live.levels) else levels,
            .effort = live.effort,
            .price = live.price,
            .context_window = live.context_window,
            .context_budget = live.context_budget,
            .max_tokens = live.max_tokens,
        };

        const api = entry.transportApi();
        const trusted = (config.models.capabilities(snap.inputs.trusted.user.?, id, settings.providerOf(id)) orelse Entry{}).trustedApi();
        var s: schema.Settings = .{ .model = id };
        var invalid = false;
        // Saving a new default may already have rebound the unlisted
        // launch model's original settings on disk.
        const level = if (!reopens and found == null and eql(u8, id, self.launch.settings.model)) launch: {
            s = self.launch.settings;
            break :launch s.reasoning_effort;
        } else config.bind(&s, snap.inputs.layers, entry, false) catch blk: {
            invalid = true;
            break :blk null;
        };
        const effort = if (entry.selectEffort(level, false)) |name|
            std.meta.stringToEnum(Effort, name)
        else |_|
            null;
        const compatible = snap.compatible and std.meta.eql(api, self.launch.api) and
            (!self.saved_key or eql(u8, id, self.launch.settings.model) or (trusted != null and std.meta.eql(trusted.?, api)));
        return .{
            .model = id,
            .notes = entry.notes,
            .levels = levels,
            .effort = effort,
            .price = @import("launch.zig").startupPrice(api, entry.price, .{}) catch unreachable,
            .context_window = s.context_window,
            .context_budget = s.context_budget,
            .max_tokens = entry.max_tokens,
            .gateway = if (reopens) gateway else null,
            // The launch that reopens the session decides by itself.
            .disabled = if (reopens) null else if (!compatible) .restart else if (invalid) .budget else null,
        };
    }

    /// The flat gateway first, then the named providers in config order.
    fn rank(settings: *const schema.Settings, id: Text) usize {
        return if (settings.providerOf(id)) |name| settings.providers.getIndex(name).? + 1 else 0;
    }

    fn less(settings: *const schema.Settings, l: Model.Row, r: Model.Row) bool {
        const at, const other = .{ rank(settings, l.model), rank(settings, r.model) };
        return if (at == other) std.mem.lessThan(u8, l.model, r.model) else at < other;
    }

    /// `rows` in the order of `less`. The flat gateway counts once it lists a model or its URL is set.
    fn tabs(a: A, settings: *const schema.Settings, rows: []const Model.Row, live: Text, default: Text) ![]const Model.Tab {
        const names = settings.providers.keys();
        var list: std.ArrayList(Model.Tab) = try .initCapacity(a, names.len + 1);
        var rest = rows;
        for (0..names.len + 1) |i| {
            var n: usize = 0;
            while (n < rest.len and rank(settings, rest[n].model) == i) n += 1;
            defer rest = rest[n..];
            if (i == 0 and n == 0 and settings.sources[comptime schema.keyIndex("base_url")] == .default) continue;
            const host = @import("setup.zig").serviceName(settings.base_url);
            // Two tabs never share a name.
            const label = if (i != 0) names[i - 1] else if (settings.providers.contains(host)) settings.base_url else host;
            var tab: Model.Tab = .{ .prefix = if (i == 0) "" else try a.print("{s}/", .{label}), .label = try a.dupe(u8, label), .rows = rest[0..n] };
            for ([_]Text{ default, live }) |id| for (tab.rows, 0..) |r, at| if (eql(u8, r.model, id)) {
                tab.start = at;
            };
            list.appendAssumeCapacity(tab);
        }
        return if (list.items.len > 1) list.items else &.{};
    }

    fn userDefault(snap: *const Snapshot) Text {
        const user = snap.inputs.layers.get(.user);
        return if (user.raw == null) (schema.Settings{}).model else user.id;
    }

    fn validId(settings: *const schema.Settings, id: Text) bool {
        var s = settings.*;
        s.model = id;
        return config.models.validId(id) and config.models.validId(s.wireModel());
    }

    /// `typed` is listed even when no catalog has it, as `--model` accepts it.
    fn load(ctx: *const anyopaque, a: A, live: rt.Selection, typed: ?Text, hint: config.files.Hint) !Model.Catalog {
        const self: *const Selection = @ptrCast(@alignCast(ctx));
        var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&self.settings.gpa));
        defer scratch.deinit();
        const snap = try self.read(scratch.allocator(), hint);
        const dir = snap.inputs.directory;
        const initial = self.launch.settings.model;
        var extra: [3]Text = undefined;
        var missing = std.ArrayList(Text).initBuffer(&extra);
        if (!dir.contains(live.model)) missing.appendAssumeCapacity(live.model);
        if (!eql(u8, initial, live.model) and !dir.contains(initial)) missing.appendAssumeCapacity(initial);
        if (typed) |id| {
            if (!validId(&snap.inputs.settings, id)) return error.UnknownModel;
            if (!dir.contains(id) and !eql(u8, id, live.model) and !eql(u8, id, initial)) missing.appendAssumeCapacity(id);
        }
        const rows = try a.alloc(Model.Row, dir.count() + missing.items.len);
        var ids = dir.keyIterator();
        for (rows) |*r| {
            const id = if (ids.next()) |key| key.* else missing.pop().?;
            r.* = self.row(&snap, live, try a.dupe(u8, id), true);
            if (r.notes) |notes| r.notes = try a.dupe(u8, notes);
            if (r.gateway) |name| r.gateway = try a.dupe(u8, name);
        }
        const settings = &snap.inputs.settings;
        std.mem.sort(Model.Row, rows, settings, less);
        return .{ .rows = rows, .versions = snap.inputs.versions(), .tabs = try tabs(a, settings, rows, live.model, userDefault(&snap)) };
    }

    /// Resolve the launch that reopens this session with `choice` typed, over the staged User
    /// file if any. Without a key the result names the variable; null means it can start.
    fn refusal(self: *const Selection, tmp: A, a: A, choice: config.Choice, staged: ?Text) !?Model.Result {
        const ctx = self.settings;
        const flags = try @import("parse.zig").choose(tmp, ctx.flags, choice);
        var preview: schema.Preview = .{ .options = .{ .config_json = staged } };
        const next = try config.gateway(tmp, ctx.io, ctx.project, ctx.env, flags, .{ .purpose = .run, .interactive = true, .preview = &preview }, true);
        if (next.credential.key.len == 0) return .{ .install = null, .no_key = .{
            .provider = try a.dupe(u8, @import("launch.zig").providerName(next.cfg)),
            .variable = try a.dupe(u8, next.cfg.settings.api_key_env),
        } };
        _ = next.worker catch return error.WorkerKey;
        return null;
    }

    fn confirm(ctx: *const anyopaque, a: A, live: rt.Selection, choice: Model.Choice) !Model.Result {
        const self: *const Selection = @ptrCast(@alignCast(ctx));
        const adapter = self.settings;
        var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&adapter.gpa));
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const snap = try self.read(tmp, choice.hint);
        if (!std.meta.eql(choice.versions, snap.inputs.versions())) return error.FileChanged;
        const id = choice.model orelse live.model;
        if (!validId(&snap.inputs.settings, id)) return error.UnknownModel;
        const candidate = self.row(&snap, live, id, choice.model != null);
        if (candidate.disabled) |reason| return switch (reason) {
            .restart => error.RestartRequired,
            .budget => error.InvalidConfig,
        };
        const reopens = candidate.gateway != null;
        if (!reopens and !candidate.levels.contains(choice.effort)) return error.UnsupportedEffort;
        const typed: config.Choice = .{ .model = id, .effort = @tagName(choice.effort) };
        const selected: rt.Selection = .{
            .model = try a.dupe(u8, id),
            .effort = choice.effort,
            .levels = candidate.levels,
            .price = candidate.price,
            .context_window = candidate.context_window,
            .context_budget = candidate.context_budget,
            .max_tokens = candidate.max_tokens,
        };
        if (!choice.save) {
            if (reopens) if (try self.refusal(tmp, a, typed, null)) |refused| return refused;
            return .{ .install = selected };
        }

        // Match Config's locks on the effective settings before staging.
        var disk = snap.inputs.settings;
        _ = config.bind(&disk, snap.inputs.layers, snap.inputs.directory.get(disk.model) orelse .{}, false) catch null;
        const model_key = comptime schema.keyIndex("model");
        const effort_key = comptime schema.keyIndex("reasoning_effort");
        const needs_model = choice.model == null and !eql(u8, live.model, userDefault(&snap));
        if ((choice.model != null or needs_model) and disk.sources[model_key] == .env) return .{ .install = null, .env = schema.keys[model_key].env };
        if (disk.sources[effort_key] == .env) return .{ .install = null, .env = schema.keys[effort_key].env };
        if (needs_model) return error.NotDefaultModel;
        const changes = [_]config.Edit.Change{
            .{ .name = "model", .text = choice.model },
            .{ .name = "reasoning_effort", .text = @tagName(choice.effort) },
        };
        const edit = try config.Edit.prepare(tmp, adapter.io, adapter.project, adapter.env, .user, if (choice.model == null) changes[1..] else &changes, choice.hint);
        if (reopens) if (try self.refusal(tmp, a, typed, edit.write.bytes)) |refused| return refused;
        const saved = try edit.saveSelection(tmp, adapter.io, adapter.project, adapter.env, adapter.flags, choice.versions, choice.model != null);
        return .{
            .install = if (saved.project) null else selected,
            .project = saved.project,
            .flag = saved.flag,
            .effort_flag = saved.effort_flag,
            .launch_error = saved.launch_error,
            .dir_sync_failed = saved.dir_sync_failed,
        };
    }
};

test "project locks follow the schema, including collections; environment locks both scopes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_STORE", "true");
    try env.put("HANU_EXTRA_HEADERS", "{\"x-token\":\"not-for-the-panel\"}");
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const data = try apply(&adapter, a, .{ .scope = .project });
    try t.expectEqual(config.keys.len + 2, data.rows.len);
    var locks: usize = 0;
    var seen: [config.keys.len]bool = @splat(false);
    for (data.rows, 0..) |r, i| {
        if (!Panel.Connection.special(r)) for (config.keys, 0..) |key, j| {
            if (!r.is(key.name)) continue;
            try t.expect(!seen[j]);
            seen[j] = true;
            try t.expectEqual(key.user_only, r.user_only);
            if (key.user_only) locks += 1;
            break;
        } else return error.UnknownKey;
        if (r.is("extra_headers")) {
            try t.expect(std.mem.find(u8, r.value, "not-for-the-panel") == null);
            try t.expectEqual(0, r.entries.len);
            try t.expectEqual(1, r.effective_count);
        }
        if (!r.user_only) continue;
        var panel: Panel = .{ .scope = .project, .rows = data.rows, .selected = i };
        try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = '\r' }, false));
        try t.expectEqual(Panel.Mode.list, panel.mode);
        try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = 'r' }, false));
        if (Panel.Connection.special(r)) continue;
        try t.expectError(error.UserOnlyKey, config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = r.key, .text = null }}, null));
        if (r.is("store")) {
            try t.expectEqualStrings("true", r.value);
            try t.expectEqualStrings("HANU_STORE", r.env.?);
            try t.expect(r.locked(.user));
            try t.expectError(error.InvalidConfig, apply(&adapter, a, .{ .action = .save, .changes = &.{.{ .key = "store", .text = "false", .original = null }} }));
        }
    }
    try t.expectEqual(9, locks);
}

test "interactive validation and save keep project and flag overrides above user previews" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{ "--theme", "dawn" } };
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "language", .text = "zh-TW" }});
    try t.expectError(error.InvalidConfig, apply(&adapter, a, .{ .action = .stage, .changes = &.{.{ .key = "retry.max_attempts", .text = "256", .original = null }} }));
    try t.expectError(error.InvalidTheme, apply(&adapter, a, .{ .action = .stage, .changes = &.{.{ .key = "theme", .text = "missing", .original = null }} }));
    const changes = [_]Panel.Change{
        .{ .key = "theme", .text = "moon", .original = null },
        .{ .key = "language", .text = "zh-CN", .original = null },
    };
    for ([_]Panel.Action{ .stage, .save }) |action| {
        const data = try apply(&adapter, a, .{ .action = action, .changes = &changes });
        try t.expectEqualStrings("dawn", data.palette.?.name.text());
        try t.expectEqual(schema.Language.@"zh-TW", data.language.?);
        for (data.rows) |row| {
            if (row.is("theme")) {
                try t.expectEqualStrings("moon", row.target.?);
                try t.expectEqualStrings("flag", row.source);
            } else if (row.is("language")) {
                try t.expectEqualStrings("zh-CN", row.target.?);
                try t.expectEqualStrings("project", row.source);
            } else continue;
            try t.expectEqual(action == .stage, row.pending());
        }
    }
    const items = try config.explain(a, t.io, tmp.dir, &env, .{});
    try t.expectEqualStrings("\"moon\"", items[comptime schema.keyIndex("theme")].value);
}

test "user scope exposes the connection editor and credential variable fields" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const fields = [_]config.Edit.Change{
        .{ .name = "base_url", .text = "https://example.org/v1" },
        .{ .name = "api_key_env", .text = "MAIN_KEY" },
        .{ .name = "worker_api_key_env", .text = "WORKER_KEY" },
        .{ .name = "aa_api_key_env", .text = "AA_KEY" },
    };
    try config.set(a, t.io, tmp.dir, &env, .user, &fields);
    const data = try apply(&adapter, a, .{});
    for (fields) |field| {
        for (data.rows, 0..) |row, i| {
            if (!row.is(field.name)) continue;
            try t.expectEqualStrings("user", row.source);
            try t.expectEqualStrings(field.text.?, row.value);
            var panel: Panel = .{ .rows = data.rows, .selected = i };
            try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = '\r' }, false));
            try t.expectEqual(if (Panel.Connection.connectionRow(row)) Panel.Mode.connect else Panel.Mode.form, panel.mode);
            break;
        } else return error.MissingRow;
    }
}

test "directory sync failure after replace accepts the saved file without offering a retry" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "store", .text = "false" }});
    const data = try apply(&adapter, a, .{ .scope = .user });
    const req: Panel.Request = .{
        .action = .save,
        .scope = .user,
        .version = data.version,
        .changes = &.{.{ .key = "store", .text = "true", .original = "false" }},
    };
    config.files.fail_sync_at_for_test = .@"config.json";
    defer config.files.fail_sync_at_for_test = null;
    var panel: Panel = .{ .mode = .review };
    defer panel.deinit();
    var saved = std.heap.ArenaAllocator.init(t.allocator);
    const result = apply(&adapter, saved.allocator(), req) catch |err| {
        saved.deinit();
        return err;
    };
    panel.accept(saved, req, result);
    const bytes = try tmp.dir.readFileAlloc(t.io, ".config/hanu/config.json", a, .unlimited);
    try t.expect(std.meta.eql(version(bytes), panel.version));
    try t.expect(std.mem.find(u8, bytes, "true") != null);
    try t.expectEqual(Panel.Notice.saved_unsynced, panel.notice);
    try t.expectEqual(Panel.Mode.restart, panel.mode);
    _ = panel.key(.{ .codepoint = '\r' }, false);
    try t.expectEqual(Panel.Mode.list, panel.mode);
    try t.expectEqual(0, panel.count());
    try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, false));
    try t.expectEqual(Panel.Notice.empty, panel.notice);
}

test "each key in both scopes; staged collections preserve order, spelling and untouched bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const keep =
        \\"keep" : {"transport":"stdio", "command":"/offline","args":["\u0041"]}
    ;
    const header =
        \\"X-Keep" : "a\u0031"
    ;
    const original = "{\"extra_headers\":{" ++ header ++ ",\"Demo\":\"old\"},\"mcp_servers\":{" ++ keep ++ "},\"skills_dirs\":[\"z\",\"\\u0061\"]}";
    const path = ".config/hanu/config.json";
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = original });
    for (std.enums.values(Panel.Scope)) |scope| {
        const result = try apply(&adapter, a, .{ .scope = scope });
        for (config.keys) |k| {
            if (k.kind == .providers) continue;
            for (result.rows) |r| {
                if (!r.is(k.name)) continue;
                const locked = scope == .project and k.user_only;
                try t.expectEqual(locked, r.locked(scope));
                if (r.is("skills_dirs")) try t.expectEqualStrings(if (scope == .user) "z" else "b", r.entries[0].name);
                if (r.is("extra_headers") and scope == .user) try t.expect(r.entries[0].secret == null);
                break;
            } else return error.MissingRow;
        }
        const skills: Panel.Change = .{ .key = "skills_dirs", .entries = &.{ .{ .name = "b" }, .{ .name = "a", .saved_index = 1 }, .{ .name = "z", .saved_index = 0 } } };
        var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, "updated") };
        const changes = [_]Panel.Change{ skills, .{ .key = "extra_headers", .entries = &.{ .{ .name = "X-Keep", .saved = "X-Keep" }, .{ .name = "dEmO", .saved = "Demo", .secret = &secret } } }, .{ .key = "mcp_servers", .entries = &.{ .{ .name = "keep", .saved = "keep", .command = "/offline", .args = true }, .{ .name = "new", .command = "/new", .bindings = "TEST=MCP_TEST" } } } };
        if (scope == .project) for (changes[1..]) |change| {
            try t.expectError(error.UserOnlyKey, apply(&adapter, a, .{ .scope = scope, .action = .save, .changes = &.{change} }));
        };
        var req: Panel.Request = .{ .scope = scope, .version = result.version, .action = .stage, .changes = if (scope == .project) changes[0..1] else &changes };
        const staged = try apply(&adapter, a, req);
        if (scope == .user) try t.expectEqualStrings(original, try tmp.dir.readFileAlloc(t.io, path, a, .unlimited));
        const draft: Panel = .{ .rows = staged.rows, .scope = scope, .version = staged.version };
        try t.expectEqual(req.changes.len, draft.count());
        req = try draft.request(a, .save);
        const saved = try apply(&adapter, a, req);
        for (saved.rows) |r| {
            try t.expect(!r.pending());
            if (r.is("skills_dirs")) try t.expectEqualStrings("[\"b\",\"a\",\"z\"]", r.target.?);
            if (r.is("extra_headers") and scope == .user) try t.expect(r.entries[1].secret == null);
        }
        const bytes = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
        for ([_]Text{ header, keep, "\\u0061", "updated", "dEmO" }) |part| try t.expect(std.mem.find(u8, bytes, part) != null);
        try t.expect(std.mem.find(u8, bytes, "Demo") == null);
    }
}

test "offline header and binding errors reject stages without writing" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    for ([_]Text{ "HOME=MCP_HOME", "LD_PRELOAD=MCP_LIB", "X=OTHER", "X=MCP_", "X=MCP_A X=MCP_B" }) |bad| {
        try t.expectError(error.InvalidBinding, apply(&adapter, a, .{ .action = .stage, .changes = &.{.{ .key = "mcp_servers", .entries = &.{.{ .name = "test", .command = "/offline", .bindings = bad }} }} }));
    }
    var bytes: [8192]u8 = @splat('v');
    var secret: Panel.Secret = .{ .bytes = bytes[0..1] };
    for ([_]Text{ "hOsT", "Authorization", "X-API-Key", "anthropic-version", "Sec-WebSocket-test" }) |reserved| {
        try t.expectError(error.ReservedHeader, apply(&adapter, a, .{ .action = .stage, .changes = &.{.{ .key = "extra_headers", .entries = &.{.{ .name = reserved, .secret = &secret }} }} }));
    }
    const req: Panel.Request = .{ .action = .stage, .changes = &.{.{ .key = "extra_headers", .entries = &.{.{ .name = "XX", .secret = &secret }} }} };
    secret.bytes = bytes[0..8190];
    _ = try apply(&adapter, a, req);
    secret.bytes = bytes[0..8191];
    try t.expectError(error.HeaderTooLong, apply(&adapter, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, ".config/hanu/config.json", .{}));
}

fn checkSurvivor(key: Text, reset: bool, survivor: Text) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const path = ".config/hanu/config.json";
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"skills_dirs":["abc","\u0061bc"],"extra_headers":{"Remove":"v","Foo" : "\u0041","foo" : "B"},"mcp_servers":{}}
    });
    const loaded = try apply(&adapter, a, .{});
    var c: Panel = .{ .rows = loaded.rows, .version = loaded.version };
    for (c.rows, 0..) |row, i| if (row.is(key)) {
        c.selected = i;
        break;
    };
    try t.expect(c.current().is(key));
    const action = if (reset) c.key(.{ .codepoint = 'r' }, false) else blk: {
        _ = c.key(.{ .codepoint = '\r' }, false);
        break :blk c.key(.{ .codepoint = 'd' }, false);
    };
    const staged = try apply(&adapter, a, try c.request(a, action));
    c.rows = staged.rows;
    _ = try apply(&adapter, a, try c.request(a, .save));
    const bytes = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
    try t.expect(std.mem.find(u8, bytes, survivor) != null);
    if (reset) try t.expect(std.mem.find(u8, bytes, key) == null);
    if (std.mem.eql(u8, key, "extra_headers")) {
        try t.expect(std.mem.find(u8, bytes, "\"foo\" : \"B\"") != null);
        try t.expect(std.mem.find(u8, bytes, "Remove") == null);
    }
}

test "deleting another header preserves shadowed case variants" {
    try checkSurvivor("extra_headers", false, "\"Foo\" : \"\\u0041\"");
}

test "deleting the first of two equal paths retains the second spelling" {
    try checkSurvivor("skills_dirs", false, "\"\\u0061bc\"");
}

test "collection reset preserves members of the other collections" {
    try checkSurvivor("mcp_servers", true, "\"Foo\" : \"\\u0041\"");
}

test "adapter wipes the raw config and all parsed secret copies in scratch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const token = "m5TqvPD7rZ";
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "extra_headers", .text = "{\"X-Test\":\"" ++ token ++ "\"}" }});
    const storage = try a.alloc(u8, 1024 * 1024);
    @memset(storage, 0);
    var backing = std.heap.FixedBufferAllocator.init(storage);
    const adapter: Adapter = .{ .gpa = backing.allocator(), .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const result = try apply(&adapter, a, .{});
    for (result.rows) |row| {
        if (row.is("extra_headers")) {
            try t.expectEqualStrings("X-Test", row.entries[0].name);
            break;
        }
    } else return error.MissingRow;
    try t.expect(std.mem.find(u8, storage, token) == null);
}

test {
    _ = @import("selection_test.zig");
    _ = @import("setup_test.zig");
}

test "connection binds the paste after overrides, refuses reflections and wipes scratch even on error" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const storage = try a.alloc(u8, 2 * 1024 * 1024);
    @memset(storage, 0);
    var backing = std.heap.FixedBufferAllocator.init(storage);
    var adapter: Adapter = .{ .gpa = backing.allocator(), .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    const loaded = try apply(&adapter, a, .{});
    const token = "offlineExampleValue";
    var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, token) };
    const url = "https://gateway.invalid/v1";
    var changes = [_]Panel.Change{.{ .key = "base_url", .text = url }};
    var req: Panel.Request = .{ .action = .stage, .changes = &changes, .connection = .{ .revision = loaded.state.revision, .binding = .{ .provider = .responses, .url = url, .variable = "HANU_API_KEY", .op = .save, .secret = &secret } } };
    req.scope = .project;
    try t.expectError(error.UserOnlyKey, apply(&adapter, a, req));
    req.scope = .user;
    adapter.flags = &.{ "--base-url", "https://elsewhere.invalid" };
    try t.expectError(error.BindingConflict, apply(&adapter, a, req));
    adapter.flags = &.{ "--api-key-env", "OTHER" };
    try t.expectError(error.BindingConflict, apply(&adapter, a, req));
    adapter.flags = &.{};
    changes[0].text = url ++ "/" ++ token;
    req.connection.binding.?.url = changes[0].text.?;
    try t.expectError(error.ReflectedSecret, apply(&adapter, a, req));
    changes[0].text = url;
    req.connection.binding.?.url = url;
    req.action = .save;
    secret.bytes = secret.bytes[0..0];
    try t.expectError(error.InvalidCredential, apply(&adapter, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    secret.bytes = try a.dupe(u8, token);
    _ = try apply(&adapter, a, req);
    try t.expect(std.mem.find(u8, storage, token) == null);
    try t.expectError(error.FileChanged, apply(&adapter, a, req));
    try t.expect(std.mem.find(u8, storage, token) == null);
}

test "connection reports each prefix of a three-file publication and never retries a partial save" {
    const t = std.testing;
    const Net = Panel.Connection;
    for (std.enums.values(config.files.Destination), 0..) |at, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
        const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
        const loaded = try apply(&adapter, a, .{});
        var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, "offlineTestKey") };
        var patch: Net.Patch = .{ .add = true, .provider = .messages, .values = .initFill("") };
        patch.values.set(.id, "orion");
        patch.values.set(.max_tokens, "2048");
        const url = "https://gateway.invalid";
        var req: Panel.Request = .{ .action = .stage, .changes = &.{ .{ .key = "base_url", .text = url }, .{ .key = "model", .text = "orion" } }, .connection = .{ .revision = loaded.state.revision, .patch = patch, .binding = .{ .provider = .messages, .url = url, .variable = "HANU_API_KEY", .op = .save, .secret = &secret } } };
        const staged = try apply(&adapter, a, req);
        req.connection.patch = null;
        req.connection.catalog = staged.state.catalog;
        req.action = .save;
        config.files.fail_sync_at_for_test = at;
        defer config.files.fail_sync_at_for_test = null;
        const result = try apply(&adapter, a, req);
        try t.expectEqualStrings(([_]Text{ "models.json", "models.json, credentials", "" })[i], result.partial);
        try t.expectEqual(i == 2, result.restart);
        try t.expectEqual(i == 2, result.dir_sync_failed);
        for (std.enums.values(config.files.Destination), 0..) |file, j| {
            const path = try a.print(".config/hanu/{s}", .{@tagName(file)});
            if (j <= i) _ = try tmp.dir.statFile(t.io, path, .{}) else try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, path, .{}));
        }
    }
}

test "catalog previews reject budgets broken by a non-selected window and provider overrides" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"local":{"api":"messages","context_window":8192,"context_budget":4096,"max_tokens":64}}}
    });
    const loaded = try apply(&adapter, a, .{ .scope = .project });
    var req: Panel.Request = .{ .action = .stage, .scope = .project, .connection = .{ .revision = loaded.state.revision, .patch = .{ .add = false, .provider = .messages, .values = .initFill("") } } };
    const values = &req.connection.patch.?.values;
    values.set(.id, "local");
    values.set(.max_tokens, "64");
    values.set(.context_window, "2048");
    try t.expectError(error.InvalidConfig, apply(&adapter, a, req));
    values.set(.context_window, "8192");
    values.set(.max_tokens, "");
    req.connection.patch.?.provider = .kimi;
    try t.expectError(error.InvalidModelsCatalog, apply(&adapter, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".hanu/models.json", .{}));
}

test "HTTP confirmation for one gateway cannot authorize another with an environment key" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_API_KEY", "offline-fixture");
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    var changes = [_]Panel.Change{.{ .key = "base_url", .text = "http://one.invalid/v1" }};
    var req: Panel.Request = .{ .action = .stage, .changes = &changes };
    req.connection.confirmed_base = (try apply(&adapter, a, req)).state.base;
    changes[0].text = "http://two.invalid/v1";
    req.action = .save;
    try t.expectError(error.InsecureHttp, apply(&adapter, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config/hanu/config.json", .{}));
    req.connection.confirmed_base = changes[0].text;
    try t.expect((try apply(&adapter, a, req)).restart);
}

const Providers = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    adapter: Adapter,

    const path = ".config/hanu/config.json";
    const keys = ".config/hanu/credentials";

    fn init(f: *Providers, data: Text) !void {
        const t = std.testing;
        f.tmp = t.tmpDir(.{});
        f.arena = .init(t.allocator);
        const a = f.arena.allocator();
        f.env = .init(a);
        try f.env.put("HOME", try f.tmp.dir.realPathFileAlloc(t.io, ".", a));
        f.adapter = .{ .gpa = t.allocator, .io = t.io, .project = f.tmp.dir, .env = &f.env, .config_dir = null, .flags = &.{} };
        try f.tmp.dir.createDirPath(t.io, ".config/hanu");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }
    fn deinit(f: *Providers) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
    fn bytes(f: *Providers, name: Text) !Text {
        return f.tmp.dir.readFileAlloc(std.testing.io, name, f.arena.allocator(), .unlimited);
    }
    /// Stage this form as the panel does, then save what the review holds.
    fn run(f: *Providers, edit: Panel.Connection.Edit, op: Panel.Connection.Operation, paste: Text) !Panel.Result {
        const a = f.arena.allocator();
        const loaded = try apply(&f.adapter, a, .{});
        var typed: Panel.Secret = .{ .bytes = try a.dupe(u8, paste) };
        var req: Panel.Request = .{ .action = .stage, .version = loaded.version, .connection = .{
            .revision = loaded.state.revision,
            .edit = edit,
            .binding = .{ .name = edit.name, .provider = .responses, .url = edit.url, .variable = edit.variable, .op = op, .secret = if (op.paste()) &typed else null },
        } };
        const staged = try apply(&f.adapter, a, req);
        req.action = .save;
        req.connection.edit = staged.state.edit;
        return apply(&f.adapter, a, req);
    }
};

test "a provider is added and edited in place; its hidden fields, the flat gateway and other keys stay" {
    const t = std.testing;
    var f: Providers = undefined;
    try f.init(
        \\{"base_url":"https://flat.invalid/v1","model":"x","providers":{"one":{"base_url":"https://one.invalid","api_key_env":"ONE","store":true,"extra_headers":{"X-Route":"header-fixture"}}}}
    );
    defer f.deinit();
    const a = f.arena.allocator();
    const loaded = try apply(&f.adapter, a, .{});
    for (loaded.rows) |row| {
        if (row.is("one/")) break try t.expectEqualStrings("https://one.invalid", row.value);
    } else return error.MissingRow;

    const saved = try f.run(.{ .add = true, .name = "local", .url = "http://127.0.0.1:1/v1", .variable = "LOCAL" }, .save, "fixture-local");
    try t.expect(saved.restart and saved.state.other == 1);
    try t.expect(saved.state.gateways[1].source_kind == .saved);
    try t.expectEqualStrings("https://flat.invalid/v1", saved.state.url);
    _ = try f.run(.{ .add = false, .name = "one", .url = "https://two.invalid", .variable = "TWO" }, .keep, "");
    const all = (try json(a, try f.bytes(Providers.path))).object.get("providers").?.object;
    const one = all.get("one").?.object;
    try t.expectEqualStrings("https://two.invalid", one.get("base_url").?.string);
    try t.expectEqualStrings("header-fixture", one.get("extra_headers").?.object.get("X-Route").?.string);
    try t.expect(one.get("store").?.bool);
    try t.expectEqualStrings("LOCAL", all.get("local").?.object.get("api_key_env").?.string);
    try t.expect(std.mem.find(u8, try f.bytes(Providers.keys), "local/") != null);

    const before = try f.bytes(Providers.path);
    const Case = struct { Panel.Connection.Edit, anyerror };
    for ([_]Case{
        .{ .{ .add = true, .name = "one", .url = "https://x.invalid", .variable = "X" }, error.DuplicateEntry },
        .{ .{ .add = false, .name = "gone", .url = "https://x.invalid", .variable = "X" }, error.FileChanged },
        .{ .{ .add = true, .name = "Bad/name", .url = "https://x.invalid", .variable = "X" }, error.InvalidName },
        .{ .{ .add = true, .name = "new", .url = "https://x.invalid", .variable = "HANU_API_KEY" }, error.ReservedVariable },
        .{ .{ .add = true, .name = "new", .url = "https://x.invalid", .variable = "MCP_X" }, error.ReservedVariable },
        .{ .{ .add = true, .name = "new", .url = "nowhere", .variable = "X" }, error.InvalidConfig },
    }) |case| try t.expectError(case[1], f.run(case[0], .keep, ""));
    const edit: Panel.Connection.Edit = .{ .add = false, .name = "one", .url = "https://x.invalid", .variable = "X" };
    try t.expectError(error.UserOnlyKey, apply(&f.adapter, a, .{ .action = .stage, .scope = .project, .connection = .{ .edit = edit } }));
    // One review never covers two destinations.
    try t.expectError(error.Unsaved, apply(&f.adapter, a, .{ .action = .stage, .version = config.version(before), .changes = &.{.{ .key = "model", .text = "local/x", .original = "x" }}, .connection = .{ .edit = edit } }));
    try t.expectEqualStrings(before, try f.bytes(Providers.path));
}

test "the default model's provider is edited, not the flat gateway; a new URL leaves its saved key behind" {
    const t = std.testing;
    var f: Providers = undefined;
    try f.init(
        \\{"base_url":"https://flat.invalid/v1","model":"one/x","providers":{"one":{"base_url":"https://one.invalid/v1","api_key_env":"ONE"}}}
    );
    defer f.deinit();
    const edit: Panel.Connection.Edit = .{ .add = false, .name = "one", .url = "https://one.invalid/v1", .variable = "ONE" };
    // Only the key changes: config.json stays byte for byte.
    const original = try f.bytes(Providers.path);
    try t.expect((try f.run(edit, .save, "fixture-one")).state.source_kind == .saved);
    try t.expectEqualStrings(original, try f.bytes(Providers.path));
    const record = try f.bytes(Providers.keys);

    var moved = edit;
    moved.url = "https://moved.invalid/v1";
    const kept = try f.run(moved, .keep, "");
    try t.expect(kept.state.other == null and kept.state.source_kind == .none);
    try t.expectEqualStrings("https://moved.invalid/v1", kept.state.url);
    try t.expectEqualStrings(record, try f.bytes(Providers.keys));
    try t.expect(std.mem.find(u8, try f.bytes(Providers.path), "https://flat.invalid/v1") != null);
    _ = try f.run(moved, .replace, "fixture-two");
    try t.expect(std.mem.find(u8, try f.bytes(Providers.keys), "https://moved.invalid/v1") != null);

    // Plain HTTP asks for its own approval.
    moved.url = "http://moved.invalid/v1";
    try f.env.put("ONE", "fixture-env");
    try t.expectError(error.InsecureHttp, f.run(moved, .keep, ""));
}

test "a provider is edited beside null settings, which mean the defaults" {
    const t = std.testing;
    for ([_][2]Text{
        .{ "{\"model\":\"one/x\",\"api_key_env\":null,\"providers\":{\"one\":{\"base_url\":\"https://one.invalid\",\"api_key_env\":\"ONE\",\"extra_headers\":null}}}", "one" },
        .{ "{\"api_key_env\":null,\"providers\":null}", "new" },
    }) |c| {
        var f: Providers = undefined;
        try f.init(c[0]);
        defer f.deinit();
        const add = eql(u8, c[1], "new");
        var edit: Panel.Connection.Edit = .{ .add = add, .name = c[1], .url = "https://moved.invalid", .variable = "HANU_API_KEY" };
        try t.expectError(error.ReservedVariable, f.run(edit, .keep, ""));
        edit.variable = "MOVED";
        const saved = try f.run(edit, .keep, "");
        try t.expectEqualStrings("https://moved.invalid", saved.state.gateways[0].url);
    }
}

test "Config rows mask a base URL containing a header secret" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .io = t.io, .project = tmp.dir, .env = &env, .config_dir = null, .flags = &.{} };
    try config.set(a, t.io, tmp.dir, &env, .user, &.{
        .{ .name = "base_url", .text = "https://gateway.invalid/header-fixture/v1" },
        .{ .name = "extra_headers", .text = "{\"X-Test\":\"header-fixture\"}" },
    });
    const data = try apply(&adapter, a, .{});
    for (data.rows) |row| {
        if (!row.is("base_url")) continue;
        try t.expectEqualStrings("*****", row.value);
        try t.expectEqualStrings("*****", row.target.?);
        try t.expectEqualStrings("*****", row.original.?);
        return;
    }
    return error.MissingRow;
}
