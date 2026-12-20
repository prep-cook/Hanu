//! Resolve the launch layers outside the view lock. Only public values enter
//! the panel arena; the raw files and parsed headers die with the scratch arena.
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

fn scalar(a: A, json: Text) !Text {
    if (json.len != 0 and json[0] == '"') return std.json.parseFromSliceLeaky(Text, a, json, .{ .allocate = .alloc_always });
    return a.dupe(u8, json);
}

fn version(raw: ?Text) ?[32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw orelse return null, &hash, .{});
    return hash;
}

fn apply(ctx: *const anyopaque, a: A, req: Panel.Request) !Panel.Result {
    const self: *const Adapter = @ptrCast(@alignCast(ctx));
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const target: config.files.Target = if (req.scope == .user) .user else .project;
    var raw: ?Text = null;
    var options: config.ExplainOptions = .{ .target = target, .flags = self.flags, .target_bytes = &raw };
    var edit: ?config.Edit = null;
    if (req.changes.len != 0) {
        const changes = try tmp.alloc(config.Edit.Change, req.changes.len);
        for (changes, req.changes) |*dst, change| dst.* = .{ .name = change.key, .text = change.text };
        edit = try config.Edit.prepare(tmp, self.io, self.project, self.env, target, changes);
        // Edit.save also checks under lock. This check extends that protection
        // back to the first displayed snapshot, across staging and review.
        if (!std.meta.eql(req.version, version(edit.?.write.original))) return error.FileChanged;
        options.config_json = edit.?.write.bytes;
    }
    const items = try config.explain(tmp, self.io, self.project, self.env, options);
    const saving = req.action == .save;
    if (saving and edit == null) return error.InvalidConfig;
    const rows = try a.alloc(Panel.Row, items.len);
    var result: Panel.Result = .{ .rows = rows, .version = if (edit != null and !saving) req.version else version(raw) };
    var index: usize = 0;
    for (std.enums.values(Panel.Group)) |section| {
        for (items, config.keys) |item, key| {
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
            if (row.is("tui")) result.display = .{ .requested = @tagName(std.meta.stringToEnum(schema.Display, row.value).?), .source = row.source };
            for (req.changes) |change| {
                if (!row.is(change.key)) continue;
                if (row.locked(req.scope)) return error.InvalidConfig;
                if (!saving) row.original = if (change.original) |s| try a.dupe(u8, s) else null;
                if (!saving and !row.pending()) continue;
                if (row.is("language")) result.language = std.meta.stringToEnum(schema.Language, row.value).?;
                if (row.is("theme")) {
                    if (field) |name| {
                        if (!std.mem.eql(u8, name, row.value)) _ = try tui.theme.load(tmp, self.io, self.config_dir, name);
                    }
                    result.palette = try tui.theme.load(tmp, self.io, self.config_dir, row.value);
                }
            }
        }
    }
    if (saving) {
        var completed: config.files.Completed = undefined;
        edit.?.save(tmp, self.io, self.project, self.env, self.flags, .initFill(null), &completed) catch |err| {
            if (err != error.DirectorySyncFailed or !completed.contains(.@"config.json")) return err;
            result.dir_sync_failed = true;
        };
    }
    return result;
}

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
        if (r.is("extra_headers")) try t.expect(std.mem.find(u8, r.value, "not-for-the-panel") == null);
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
