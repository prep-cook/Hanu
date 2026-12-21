//! Resolve the launch layers outside the view lock. Saved secrets stay in
//! scratch. Draft replacements return only in wipeable, non-display fields.
const std = @import("std");
const config = @import("config");
const tui = @import("tui");
const Panel = tui.Config;
const schema = config.schema;
const Adapter = @This();
const A = std.mem.Allocator;
const Text = []const u8;

gpa: A,
io: std.Io,
project: std.Io.Dir,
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
    for ([_]Text{ "theme", "language", "tui" }) |name| if (std.mem.eql(u8, key, name)) return .appearance;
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
    inline for (.{ .{ "language", schema.Language }, .{ "tui", schema.Display }, .{ "transport", schema.Transport }, .{ "reasoning_effort", config.models.Effort } }) |pair| {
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

/// A failed directory sync after replacement is a warning, not a retry.
fn save(self: *const Adapter, tmp: A, edit: config.Edit) !bool {
    var completed: config.files.Completed = undefined;
    edit.save(tmp, self.io, self.project, self.env, self.flags, .initFill(null), &completed) catch |err| {
        if (err == error.DirectorySyncFailed and completed.contains(.@"config.json")) return true;
        return err;
    };
    return false;
}

fn apply(ctx: *const anyopaque, a: A, req: Panel.Request) !Panel.Result {
    const self: *const Adapter = @ptrCast(@alignCast(ctx));
    var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&self.gpa));
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const target: config.files.Target = if (req.scope == .user) .user else .project;
    var raw: ?Text = null;
    var options: config.ExplainOptions = .{ .target = target, .flags = self.flags, .target_bytes = &raw };
    var edit: ?config.Edit = null;
    var changed: [config.keys.len]bool = @splat(false);
    if (req.changes.len != 0) {
        const changes = try tmp.alloc(config.Edit.Change, req.changes.len);
        var original: ?Value = null;
        for (changes, req.changes) |*dst, change| {
            const key = schema.findKey(change.key) orelse return error.UnknownKey;
            if (target == .project and key.user_only) return error.UserOnlyKey;
            dst.* = .{
                .name = change.key,
                .text = change.text,
                .preserve_entries = key.kind == .list or key.kind == .headers or key.kind == .servers,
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
        edit = try config.Edit.prepare(tmp, self.io, self.project, self.env, target, changes);
        // Edit.save also checks under lock. This check extends that protection
        // back to the first displayed snapshot, across staging and review.
        if (!std.meta.eql(req.version, version(edit.?.write.original))) return error.FileChanged;
        options.config_json = edit.?.write.bytes;
    }
    const items = try config.explain(tmp, self.io, self.project, self.env, options);
    const saving = req.action == .save;
    if (saving and edit == null) return error.InvalidConfig;
    const root = try json(tmp, raw orelse "{}");
    const rows = try a.alloc(Panel.Row, items.len);
    var result: Panel.Result = .{ .rows = rows, .version = if (edit != null and !saving) req.version else version(raw) };
    var index: usize = 0;
    for (std.enums.values(Panel.Group)) |section| {
        for (items, config.keys, 0..) |item, key, key_index| {
            if (group(item.key) != section) continue;
            const row = &rows[index];
            index += 1;
            const field = if (item.target) |s| try scalar(a, s) else null;
            row.* = .{
                .group = section,
                .key = key.name,
                .source = item.source,
                .value = try scalar(a, item.value),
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
    if (saving) result.dir_sync_failed = try self.save(tmp, edit.?);
    return result;
}

const rt = @import("hanu_runtime");
const transport = @import("hanu_provider").transport;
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

    fn read(self: *const Selection, a: A) !Snapshot {
        const ctx = self.settings;
        const inputs = try config.inputs(a, ctx.io, ctx.project, ctx.env, ctx.flags, .run, true);
        const disk = inputs.settings;
        const fixed = self.launch.settings;
        const api = self.launch.api;
        const urls = transport.endpoints(a, disk.base_url, api) catch |err| switch (err) {
            error.InvalidBaseUrl => return .{ .inputs = inputs, .compatible = false },
            else => return err,
        };
        const compatible = eql(u8, urls.base, self.launch.urls.base) and eql(u8, disk.api_key_env, fixed.api_key_env) and
            disk.store == fixed.store and (api.mode(disk.transport, disk.store) catch null) == fixed.transport and
            sameHeaders(disk.extra_headers, fixed.extra_headers);
        return .{ .inputs = inputs, .compatible = compatible };
    }

    fn row(self: *const Selection, snap: *const Snapshot, live: rt.Selection, id: Text) Model.Row {
        const current = eql(u8, id, live.model);
        const found = snap.inputs.directory.get(id);
        var entry = found orelse self.launch.directory.get(id) orelse Entry{};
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
        const trusted = (snap.inputs.trusted.user.?.get(id) orelse Entry{}).trustedApi();
        var s: schema.Settings = .{ .model = id };
        var invalid = false;
        // The only other unlisted ID is the launch model. Saving a new
        // default may already have rebound its original settings on disk.
        const level = if (found == null) launch: {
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
            .disabled = if (!compatible) .restart else if (invalid) .budget else null,
        };
    }

    fn less(_: void, l: Model.Row, r: Model.Row) bool {
        return std.mem.lessThan(u8, l.model, r.model);
    }

    fn load(ctx: *const anyopaque, a: A, live: rt.Selection) !Model.Catalog {
        const self: *const Selection = @ptrCast(@alignCast(ctx));
        var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&self.settings.gpa));
        defer scratch.deinit();
        const snap = try self.read(scratch.allocator());
        const dir = snap.inputs.directory;
        const initial = self.launch.settings.model;
        var extra: [2]Text = undefined;
        var missing = std.ArrayList(Text).initBuffer(&extra);
        if (!dir.contains(live.model)) missing.appendAssumeCapacity(live.model);
        if (!eql(u8, initial, live.model) and !dir.contains(initial)) missing.appendAssumeCapacity(initial);
        const rows = try a.alloc(Model.Row, dir.count() + missing.items.len);
        var ids = dir.keyIterator();
        for (rows) |*r| {
            const id = if (ids.next()) |key| key.* else missing.pop().?;
            r.* = self.row(&snap, live, try a.dupe(u8, id));
            if (r.notes) |notes| r.notes = try a.dupe(u8, notes);
        }
        std.mem.sort(Model.Row, rows, {}, less);
        return .{ .rows = rows, .versions = snap.inputs.versions() };
    }

    fn confirm(ctx: *const anyopaque, a: A, live: rt.Selection, choice: Model.Choice) !Model.Result {
        const self: *const Selection = @ptrCast(@alignCast(ctx));
        const adapter = self.settings;
        var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&adapter.gpa));
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const snap = try self.read(tmp);
        if (!std.meta.eql(choice.versions, snap.inputs.versions())) return error.FileChanged;
        const id = choice.model orelse live.model;
        if (!eql(u8, id, live.model) and !eql(u8, id, self.launch.settings.model) and !snap.inputs.directory.contains(id)) return error.UnknownModel;
        const candidate = self.row(&snap, live, id);
        if (candidate.disabled) |reason| return switch (reason) {
            .restart => error.RestartRequired,
            .budget => error.InvalidConfig,
        };
        if (!candidate.levels.contains(choice.effort)) return error.UnsupportedEffort;
        var result: Model.Result = .{ .install = .{
            .model = try a.dupe(u8, id),
            .effort = choice.effort,
            .levels = candidate.levels,
            .price = candidate.price,
            .context_window = candidate.context_window,
            .context_budget = candidate.context_budget,
            .max_tokens = candidate.max_tokens,
        } };
        if (!choice.save) return result;

        const model_key = comptime schema.keyIndex("model");
        const effort_key = comptime schema.keyIndex("reasoning_effort");
        if (choice.model != null and snap.inputs.settings.sources[model_key] == .env) return error.ModelLocked;
        const effort = @tagName(choice.effort);
        const changes = [_]config.Edit.Change{
            .{ .name = "model", .text = id },
            .{ .name = "reasoning_effort", .text = effort },
        };
        var edit = try config.Edit.prepare(tmp, adapter.io, adapter.project, adapter.env, .user, if (choice.model == null) changes[1..] else &changes);
        if (!std.meta.eql(choice.versions[0], version(edit.write.original))) return error.FileChanged;

        // Project and flags can hide an invalid User default. Check that layer
        // with its own model and catalog before resolving the next launch.
        var user: schema.Settings = .{};
        var layers = config.Layers.initFill(.{});
        try user.apply(tmp, edit.write.bytes, layers.getPtr(.user), true, .run);
        const entry = snap.inputs.trusted.user.?.get(user.model) orelse Entry{};
        _ = try entry.selectEffort(effort, false);
        if (choice.model != null) _ = try config.bind(&user, layers, entry, false);

        var staged = choice.versions;
        staged[0] = version(edit.write.bytes);
        edit.selection_versions = staged;
        var resolved: ?schema.Settings = undefined;
        _ = try config.explain(tmp, adapter.io, adapter.project, adapter.env, .{
            .flags = adapter.flags,
            .config_json = edit.write.bytes,
            .selection_versions = staged,
            .resolved = &resolved,
        });
        const next = resolved orelse return .{
            .project = true,
            .install = null,
            .dir_sync_failed = try adapter.save(tmp, edit),
        };
        const model_source = next.sources[model_key];
        const effort_source = next.sources[effort_key];
        if (effort_source == .env) return error.EffortLocked;
        result.project = model_source == .project or effort_source == .project;
        result.flag = model_source == .flag or effort_source == .flag;
        result.next = .{ .model = try a.dupe(u8, next.model), .effort = std.meta.stringToEnum(Effort, next.reasoning_effort).? };
        if (choice.model != null and !eql(u8, id, live.model)) {
            if (model_source != .user) {
                result.install = null;
            } else {
                // The staged window and budget are for the next launch only.
                result.install.?.effort = result.next.?.effort;
            }
        } else if (effort_source != .user) result.install = null;
        result.dir_sync_failed = try adapter.save(tmp, edit);
        return result;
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
    try t.expectEqual(config.keys.len, data.rows.len);
    var locks: usize = 0;
    var seen: [config.keys.len]bool = @splat(false);
    for (data.rows, 0..) |r, i| {
        for (config.keys, 0..) |key, j| {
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
        if (!r.user_only and !r.is("store")) continue;
        var panel: Panel = .{ .scope = .project, .rows = data.rows, .selected = i };
        try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = '\r' }, false));
        try t.expectEqual(Panel.Mode.list, panel.mode);
        try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = 'r' }, false));
        if (r.user_only) {
            try t.expectError(error.UserOnlyKey, config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = r.key, .text = null }}));
        } else {
            try t.expectEqualStrings("true", r.value);
            try t.expectEqualStrings("HANU_STORE", r.env.?);
            try t.expect(r.locked(.user));
            try t.expectError(error.InvalidConfig, apply(&adapter, a, .{ .action = .save, .changes = &.{.{ .key = "store", .text = "false", .original = null }} }));
        }
    }
    try t.expectEqual(7, locks);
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

test "user scope shows the endpoint and credential variable sources but rejects edits and resets" {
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
            try t.expectEqual(Panel.Mode.list, panel.mode);
            try t.expectEqual(Panel.Action.none, panel.key(.{ .codepoint = 'r' }, false));
            try t.expectError(error.InvalidConfig, apply(&adapter, a, .{
                .action = .save,
                .version = data.version,
                .changes = &.{.{ .key = row.key, .text = null, .original = row.target }},
            }));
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
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "store", .text = "false" }});
    const data = try apply(&adapter, a, .{ .scope = .project });
    const req: Panel.Request = .{
        .action = .save,
        .scope = .project,
        .version = data.version,
        .changes = &.{.{ .key = "store", .text = "true", .original = "false" }},
    };
    config.files.fail_dir_sync_for_test = true;
    defer config.files.fail_dir_sync_for_test = false;
    var panel: Panel = .{ .mode = .review };
    defer panel.deinit();
    var saved = std.heap.ArenaAllocator.init(t.allocator);
    const result = apply(&adapter, saved.allocator(), req) catch |err| {
        saved.deinit();
        return err;
    };
    panel.accept(saved, req, result);
    const bytes = try tmp.dir.readFileAlloc(t.io, ".hanu/config.json", a, .unlimited);
    try t.expect(std.meta.eql(version(bytes), panel.version));
    try t.expect(std.mem.find(u8, bytes, "true") != null);
    try t.expectEqual(Panel.Notice.saved_unsynced, panel.notice);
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
            for (result.rows) |r| {
                if (!r.is(k.name)) continue;
                const locked = (scope == .project and k.user_only) or r.is("base_url") or std.mem.endsWith(u8, k.name, "api_key_env");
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
}
