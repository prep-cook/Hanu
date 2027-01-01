const std = @import("std");
const SyncFault = @import("sync_fault.zig");
const t = std.testing;
const config = @import("config");
const schema = config.schema;
const Adapter = @import("settings.zig");
const Panel = @import("tui").Config;
const Text = []const u8;

test "project locks follow the schema, including collections; environment locks both scopes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_STORE", "true");
    try env.put("HANU_EXTRA_HEADERS", "{\"x-token\":\"not-for-the-panel\"}");
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const data = try service.apply(service.ctx, a, .{ .scope = .project });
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
        if (r.is("rsi.mode")) {
            try t.expectEqual(.tools, r.group);
            try t.expectEqualStrings("manual", r.value);
            try t.expectEqualDeep(@as([]const Text, &.{ "off", "manual" }), r.choices);
        }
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
            try t.expectError(error.InvalidConfig, service.apply(service.ctx, a, .{ .action = .save, .changes = &.{.{ .key = "store", .text = "false", .original = null }} }));
        }
    }
    try t.expectEqual(11, locks);
}

test "interactive validation and save keep project and flag overrides above user previews" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{ "--theme", "dawn" } }, .config_dir = null };
    const service = adapter.service();
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "language", .text = "zh-TW" }});
    try t.expectError(error.InvalidConfig, service.apply(service.ctx, a, .{ .action = .stage, .changes = &.{.{ .key = "retry.max_attempts", .text = "256", .original = null }} }));
    try t.expectError(error.InvalidTheme, service.apply(service.ctx, a, .{ .action = .stage, .changes = &.{.{ .key = "theme", .text = "missing", .original = null }} }));
    const changes = [_]Panel.Change{
        .{ .key = "theme", .text = "moon", .original = null },
        .{ .key = "language", .text = "zh-CN", .original = null },
    };
    for ([_]Panel.Action{ .stage, .save }) |action| {
        const data = try service.apply(service.ctx, a, .{ .action = action, .changes = &changes });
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const fields = [_]config.Edit.Change{
        .{ .name = "base_url", .text = "https://example.org/v1" },
        .{ .name = "api_key_env", .text = "MAIN_KEY" },
        .{ .name = "worker_api_key_env", .text = "WORKER_KEY" },
        .{ .name = "aa_api_key_env", .text = "AA_KEY" },
    };
    try config.set(a, t.io, tmp.dir, &env, .user, &fields);
    const data = try service.apply(service.ctx, a, .{});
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    var adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "store", .text = "false" }});
    const data = try service.apply(service.ctx, a, .{ .scope = .user });
    const req: Panel.Request = .{
        .action = .save,
        .scope = .user,
        .version = data.version,
        .changes = &.{.{ .key = "store", .text = "true", .original = "false" }},
    };
    var fault: SyncFault = .init(.@"config.json");
    defer fault.deinit();
    adapter.source.io = fault.io();
    var panel: Panel = .{ .mode = .review };
    defer panel.deinit();
    var saved = std.heap.ArenaAllocator.init(t.allocator);
    const result = service.apply(service.ctx, saved.allocator(), req) catch |err| {
        saved.deinit();
        return err;
    };
    panel.accept(saved, req, result);
    const bytes = try tmp.dir.readFileAlloc(t.io, ".config/hanu/config.json", a, .unlimited);
    try t.expect(std.meta.eql(config.version(bytes), panel.version));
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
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
        const result = try service.apply(service.ctx, a, .{ .scope = scope });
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
            try t.expectError(error.UserOnlyKey, service.apply(service.ctx, a, .{ .scope = scope, .action = .save, .changes = &.{change} }));
        };
        var req: Panel.Request = .{ .scope = scope, .version = result.version, .action = .stage, .changes = if (scope == .project) changes[0..1] else &changes };
        const staged = try service.apply(service.ctx, a, req);
        if (scope == .user) try t.expectEqualStrings(original, try tmp.dir.readFileAlloc(t.io, path, a, .unlimited));
        const draft: Panel = .{ .rows = staged.rows, .scope = scope, .version = staged.version };
        try t.expectEqual(req.changes.len, draft.count());
        req = try draft.request(a, .save);
        const saved = try service.apply(service.ctx, a, req);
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    for ([_]Text{ "HOME=MCP_HOME", "LD_PRELOAD=MCP_LIB", "X=OTHER", "X=MCP_", "X=MCP_A X=MCP_B" }) |bad| {
        try t.expectError(error.InvalidBinding, service.apply(service.ctx, a, .{ .action = .stage, .changes = &.{.{ .key = "mcp_servers", .entries = &.{.{ .name = "test", .command = "/offline", .bindings = bad }} }} }));
    }
    var bytes: [8192]u8 = @splat('v');
    var secret: Panel.Secret = .{ .bytes = bytes[0..1] };
    for ([_]Text{ "hOsT", "Authorization", "X-API-Key", "anthropic-version", "Sec-WebSocket-test" }) |reserved| {
        try t.expectError(error.ReservedHeader, service.apply(service.ctx, a, .{ .action = .stage, .changes = &.{.{ .key = "extra_headers", .entries = &.{.{ .name = reserved, .secret = &secret }} }} }));
    }
    const req: Panel.Request = .{ .action = .stage, .changes = &.{.{ .key = "extra_headers", .entries = &.{.{ .name = "XX", .secret = &secret }} }} };
    secret.bytes = bytes[0..8190];
    _ = try service.apply(service.ctx, a, req);
    secret.bytes = bytes[0..8191];
    try t.expectError(error.HeaderTooLong, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, ".config/hanu/config.json", .{}));
}

fn checkSurvivor(key: Text, reset: bool, survivor: Text) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const path = ".config/hanu/config.json";
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data =
        \\{"skills_dirs":["abc","\u0061bc"],"extra_headers":{"Remove":"v","Foo" : "\u0041","foo" : "B"},"mcp_servers":{}}
    });
    const loaded = try service.apply(service.ctx, a, .{});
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
    const staged = try service.apply(service.ctx, a, try c.request(a, action));
    c.rows = staged.rows;
    _ = try service.apply(service.ctx, a, try c.request(a, .save));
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
    const adapter: Adapter = .{ .gpa = backing.allocator(), .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const result = try service.apply(service.ctx, a, .{});
    for (result.rows) |row| {
        if (row.is("extra_headers")) {
            try t.expectEqualStrings("X-Test", row.entries[0].name);
            break;
        }
    } else return error.MissingRow;
    try t.expect(std.mem.find(u8, storage, token) == null);
}

test "connection binds the paste after overrides, refuses reflections and wipes scratch even on error" {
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
    var adapter: Adapter = .{ .gpa = backing.allocator(), .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const loaded = try service.apply(service.ctx, a, .{});
    const token = "offlineExampleValue";
    var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, token) };
    const url = "https://gateway.invalid/v1";
    var changes = [_]Panel.Change{.{ .key = "base_url", .text = url }};
    var req: Panel.Request = .{ .action = .stage, .changes = &changes, .connection = .{ .revision = loaded.state.revision, .binding = .{ .provider = .responses, .url = url, .variable = "HANU_API_KEY", .op = .save, .secret = &secret } } };
    req.scope = .project;
    try t.expectError(error.UserOnlyKey, service.apply(service.ctx, a, req));
    req.scope = .user;
    adapter.source.flags = &.{ "--base-url", "https://elsewhere.invalid" };
    try t.expectError(error.BindingConflict, service.apply(service.ctx, a, req));
    adapter.source.flags = &.{ "--api-key-env", "OTHER" };
    try t.expectError(error.BindingConflict, service.apply(service.ctx, a, req));
    adapter.source.flags = &.{};
    changes[0].text = url ++ "/" ++ token;
    req.connection.binding.?.url = changes[0].text.?;
    try t.expectError(error.ReflectedSecret, service.apply(service.ctx, a, req));
    changes[0].text = url;
    req.connection.binding.?.url = url;
    req.action = .save;
    secret.bytes = secret.bytes[0..0];
    try t.expectError(error.InvalidCredential, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    secret.bytes = try a.dupe(u8, token);
    _ = try service.apply(service.ctx, a, req);
    try t.expect(std.mem.find(u8, storage, token) == null);
    try t.expectError(error.FileChanged, service.apply(service.ctx, a, req));
    try t.expect(std.mem.find(u8, storage, token) == null);
}

test "connection reports each prefix of a three-file publication and never retries a partial save" {
    const Net = Panel.Connection;
    for (std.enums.values(config.files.Destination), 0..) |at, i| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
        var adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
        const service = adapter.service();
        const loaded = try service.apply(service.ctx, a, .{});
        var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, "offlineTestKey") };
        var patch: Net.Patch = .{ .add = true, .provider = .messages, .values = .initFill("") };
        patch.values.set(.id, "orion");
        patch.values.set(.max_tokens, "2048");
        const url = "https://gateway.invalid";
        var req: Panel.Request = .{ .action = .stage, .changes = &.{ .{ .key = "base_url", .text = url }, .{ .key = "model", .text = "orion" } }, .connection = .{ .revision = loaded.state.revision, .patch = patch, .binding = .{ .provider = .messages, .url = url, .variable = "HANU_API_KEY", .op = .save, .secret = &secret } } };
        const staged = try service.apply(service.ctx, a, req);
        req.connection.patch = null;
        req.connection.catalog = staged.state.catalog;
        req.action = .save;
        var fault: SyncFault = .init(at);
        defer fault.deinit();
        adapter.source.io = fault.io();
        const result = try service.apply(service.ctx, a, req);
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
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"local":{"api":"messages","context_window":8192,"context_budget":4096,"max_tokens":64}}}
    });
    const loaded = try service.apply(service.ctx, a, .{ .scope = .project });
    var req: Panel.Request = .{ .action = .stage, .scope = .project, .connection = .{ .revision = loaded.state.revision, .patch = .{ .add = false, .provider = .messages, .values = .initFill("") } } };
    const values = &req.connection.patch.?.values;
    values.set(.id, "local");
    values.set(.max_tokens, "64");
    values.set(.context_window, "2048");
    try t.expectError(error.InvalidConfig, service.apply(service.ctx, a, req));
    values.set(.context_window, "8192");
    values.set(.max_tokens, "");
    req.connection.patch.?.provider = .kimi;
    try t.expectError(error.InvalidModelsCatalog, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".hanu/models.json", .{}));
}

test "Config opens a model that lists every effort level" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"model\":\"every\"}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"every":{"efforts":["none","minimal","low","medium","high","xhigh","max","ultra"]}}}
    });
    const loaded = try service.apply(service.ctx, a, .{});
    try t.expectEqual(1, loaded.state.models.len);
    try t.expectEqualStrings("none,minimal,low,medium,high,xhigh,max,ultra", loaded.state.models[0].fields.get(.efforts));
}

test "HTTP confirmation for one gateway cannot authorize another with an environment key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_API_KEY", "offline-fixture");
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    var changes = [_]Panel.Change{.{ .key = "base_url", .text = "http://one.invalid/v1" }};
    var req: Panel.Request = .{ .action = .stage, .changes = &changes };
    req.connection.confirmed_base = (try service.apply(service.ctx, a, req)).state.base;
    changes[0].text = "http://two.invalid/v1";
    req.action = .save;
    try t.expectError(error.InsecureHttp, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config/hanu/config.json", .{}));
    req.connection.confirmed_base = changes[0].text;
    try t.expect((try service.apply(service.ctx, a, req)).restart);
}

test "Config rows mask a base URL containing a header secret" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    try config.set(a, t.io, tmp.dir, &env, .user, &.{
        .{ .name = "base_url", .text = "https://gateway.invalid/header-fixture/v1" },
        .{ .name = "extra_headers", .text = "{\"X-Test\":\"header-fixture\"}" },
    });
    const data = try service.apply(service.ctx, a, .{});
    for (data.rows) |row| {
        if (!row.is("base_url")) continue;
        try t.expectEqualStrings("*****", row.value);
        try t.expectEqualStrings("*****", row.target.?);
        try t.expectEqualStrings("*****", row.original.?);
        return;
    }
    return error.MissingRow;
}

test "Config save checks the user catalog separately and validates the combined launch before publishing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"chat_completions","profile":"kimi"}}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":0.5}
    });
    var adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    var req: Panel.Request = .{ .action = .save, .changes = &.{.{ .key = "model", .text = "m" }}, .connection = .{ .catalog =
        \\{"version":1,"models":{"m":{"api":"chat_completions"}}}
    } };
    // The Project profile makes the merged catalog valid, but cannot authorize User.
    try t.expectError(error.InvalidModelsCatalog, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    req.connection.catalog =
        \\{"version":1,"models":{"m":{"api":"chat_completions","profile":"deepseek"}}}
    ;
    try t.expectError(error.InvalidConfig, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    try env.put("HANU_CONTEXT_WINDOW", "200");
    adapter.source.flags = &.{ "--effort", "medium" };
    try t.expectError(error.UnsupportedEffort, service.apply(service.ctx, a, req));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    adapter.source.flags = &.{ "--effort", "high" };
    const saved = try service.apply(service.ctx, a, req);
    try t.expect(saved.restart and saved.partial.len == 0 and !saved.dir_sync_failed);
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqualStrings("m", cfg.settings.model);
    try t.expectEqual(100, cfg.settings.context_budget);
    try t.expect(cfg.api.chat_completions == .kimi and cfg.trusted_api.?.chat_completions == .deepseek);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config/hanu/credentials", .{}));
}

test "a project save cannot attach credentials even with no user-only config change" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const adapter: Adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = tmp.dir, .env = &env, .flags = &.{} }, .config_dir = null };
    const service = adapter.service();
    const state = (try service.apply(service.ctx, a, .{ .scope = .project })).state;
    var secret: Panel.Secret = .{ .bytes = try a.dupe(u8, "offlineFixture") };
    const req: Panel.Request = .{
        .scope = .project,
        .action = .save,
        .changes = &.{.{ .key = "context_window", .text = "200" }},
        .connection = .{ .revision = state.revision, .binding = .{ .provider = state.provider, .url = state.url, .variable = state.variable, .op = .save, .secret = &secret } },
    };
    try t.expectError(error.UserOnlyKey, service.apply(service.ctx, a, req));
    for ([_]Text{ ".config", ".hanu" }) |path| try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, path, .{}));
}
