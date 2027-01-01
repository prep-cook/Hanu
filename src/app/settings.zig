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
const eql = std.mem.eql;

gpa: A,
source: connection.Context,
config_dir: ?Text,

pub fn service(self: *const Adapter) Panel.Service {
    return .{ .ctx = self, .apply = apply };
}

fn group(key: Text) Panel.Group {
    if (std.mem.startsWith(u8, key, "retry.")) return .retry;
    if (std.mem.startsWith(u8, key, "background.") or std.mem.startsWith(u8, key, "rsi.")) return .tools;
    for ([_]Text{ "handoff_note", "skills_dirs", "mcp_servers" }) |name| if (std.mem.eql(u8, key, name)) return .tools;
    for ([_]Text{ "theme", "symbols", "language", "tui", "notify" }) |name| if (std.mem.eql(u8, key, name)) return .appearance;
    for ([_]Text{ "model", "context_window", "context_budget", "reasoning_effort" }) |name| if (std.mem.eql(u8, key, name)) return .model;
    return .connection;
}

fn choices(self: *const Adapter, a: A, key: schema.Key) ![]const Text {
    if (key.kind == .boolean) return &.{ "false", "true" };
    if (std.mem.eql(u8, key.name, "theme")) {
        const names = try tui.theme.listNames(self.source.io, self.config_dir);
        const list = try a.alloc(Text, names.len);
        for (list, names.items[0..names.len]) |*dst, *name| dst.* = try a.dupe(u8, name.text());
        return list;
    }
    inline for (.{ .{ "rsi.mode", config.RsiMode }, .{ "language", schema.Language }, .{ "tui", schema.Display }, .{ "symbols", schema.Symbols }, .{ "notify", schema.Notify }, .{ "transport", schema.Transport }, .{ "reasoning_effort", config.models.Effort } }) |pair| {
        if (std.mem.eql(u8, key.name, pair[0])) return std.meta.fieldNames(pair[1]);
    }
    return &.{};
}

fn scalar(a: A, encoded: Text) !Text {
    if (encoded.len != 0 and encoded[0] == '"') return std.json.parseFromSliceLeaky(Text, a, encoded, .{ .allocate = .alloc_always });
    return a.dupe(u8, encoded);
}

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

fn readOriginal(ctx: *const connection.Context, tmp: A, options: config.ExplainOptions, expected: ?[32]u8) !Value {
    _ = try config.explain(tmp, ctx.io, ctx.project, ctx.env, options);
    const raw = options.target_bytes.?.*;
    if (!std.meta.eql(expected, config.version(raw))) return error.FileChanged;
    return json(tmp, raw orelse "{}");
}

fn apply(ptr: *const anyopaque, a: A, req: Panel.Request) !Panel.Result {
    const self: *const Adapter = @ptrCast(@alignCast(ptr));
    const ctx = &self.source;
    var scratch = std.heap.ArenaAllocator.init(Panel.Hidden.wiping(&self.gpa));
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const target: config.files.Target = if (req.scope == .user) .user else .project;
    var raw: ?Text = null;
    var options: config.ExplainOptions = .{ .target = target, .flags = ctx.flags, .target_bytes = &raw, .hint = req.hint };
    var edit: ?config.Edit = null;
    var changed: [config.keys.len]bool = @splat(false);
    var old_variable: ?Text = null;
    var net = req.connection;
    if (req.changes.len != 0 or net.edit != null) {
        if (target == .project and net.edit != null) return error.UserOnlyKey;
        var changes = try tmp.alloc(config.Edit.Change, req.changes.len + @intFromBool(net.edit != null));
        var original: ?Value = null;
        if (net.edit) |staged| {
            original = try readOriginal(ctx, tmp, options, req.version);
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
                if (original == null) original = try readOriginal(ctx, tmp, options, req.version);
                const before = try std.json.Stringify.valueAlloc(tmp, original.?.object.get(change.key), .{});
                dst.text = try collection(tmp, original.?, change.key, entries, req.action == .save);
                for (config.keys, 0..) |k, i| if (std.mem.eql(u8, k.name, change.key)) {
                    changed[i] = !std.mem.eql(u8, before, dst.text.?);
                    break;
                };
            }
        }
        if (changes.len != 0) {
            edit = try config.Edit.prepare(tmp, ctx.io, ctx.project, ctx.env, target, changes, req.hint);
            // files.publish also checks under lock. This check extends that protection
            // back to the first displayed snapshot, across staging and review.
            if (!std.meta.eql(req.version, config.version(edit.?.write.original))) return error.FileChanged;
            options.config_json = edit.?.write.bytes;
        }
    }
    var staged = req;
    staged.connection = net;
    var batch = try connection.prepare(ctx, tmp, staged, options, edit);
    batch.old_variable = old_variable;
    raw = batch.raw;
    const items = try config.describe(tmp, batch.cfg.settings, raw);
    const saving = req.action == .save;
    const root = try json(tmp, raw orelse "{}");
    const state = try connection.project(ctx, tmp, a, staged, &batch);
    // Provider, API key, one row per named provider and Add provider replace the raw map.
    const rows = try a.alloc(Panel.Row, items.len + 2 + state.gateways.len);
    var result: Panel.Result = .{
        .rows = rows,
        .version = if (edit != null and !saving) req.version else config.version(raw),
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
                if (row.is("notify")) result.notify = std.meta.stringToEnum(schema.Notify, row.value).?;
                if (row.is("theme")) {
                    if (field) |name| {
                        if (!std.mem.eql(u8, name, row.value)) _ = try tui.theme.load(tmp, self.source.io, self.config_dir, name, req.background);
                    }
                    result.palette = try tui.theme.load(tmp, self.source.io, self.config_dir, row.value, req.background);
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
        try connection.publish(ctx, tmp, &batch, &result, req.hint);
    }
    return result;
}

test {
    _ = @import("settings_test.zig");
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
        f.adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = f.tmp.dir, .env = &f.env, .flags = &.{} }, .config_dir = null };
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
