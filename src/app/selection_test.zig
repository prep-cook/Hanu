const std = @import("std");
const config = @import("config");
const Adapter = @import("settings.zig");
const Model = @import("tui").ModelChoice;
const Panel = @import("tui").Config;
const rt = @import("hanu_runtime");
const SyncFault = @import("sync_fault.zig");
const t = std.testing;
const Text = []const u8;
const user = ".config/hanu/config.json";
const project = ".hanu/config.json";
const catalog = ".config/hanu/models.json";
const overlay = ".hanu/models.json";
const live: rt.Selection = .{ .model = "A", .effort = .low, .context_window = 100, .context_budget = 20 };

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    adapter: Adapter,
    launch: config.Config = undefined,
    selection: @import("selection.zig"),
    running: rt.Selection,

    fn init(f: *Fixture) !void {
        f.running = live;
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.arena = .init(t.allocator);
        errdefer f.arena.deinit();
        f.env = .init(f.a());
        try f.env.put("HOME", try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a()));
        try f.tmp.dir.createDirPath(t.io, ".config/hanu");
        try f.tmp.dir.createDirPath(t.io, ".hanu");
        f.adapter = .{ .gpa = t.allocator, .source = .{ .io = t.io, .project = f.tmp.dir, .env = &f.env, .flags = &.{} }, .config_dir = null };
        f.selection = .{ .settings = &f.adapter, .launch = &f.launch, .saved_key = false };
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn write(f: *Fixture, path: Text, data: Text) !void {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }
    fn start(f: *Fixture) !void {
        f.launch = try config.resolve(f.a(), t.io, f.tmp.dir, &f.env, f.adapter.source.flags, .run);
    }
    fn load(f: *Fixture) !Model.Catalog {
        const svc = f.selection.service();
        return svc.load(svc.ctx, f.a(), f.running, null, null);
    }
    fn choose(f: *Fixture, model: ?Text, effort: config.models.Effort, save: bool) !Model.Result {
        const svc = f.selection.service();
        return svc.confirm(svc.ctx, f.a(), f.running, .{ .versions = (try f.load()).versions, .model = model, .effort = effort, .save = save });
    }
    fn bytes(f: *Fixture, path: Text) !Text {
        return f.tmp.dir.readFileAlloc(t.io, path, f.a(), .unlimited);
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
};

test "selection layers: sorted union, bound budgets, explicit effort, zero versus unknown" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"B\",\"context_budget\":0.25,\"reasoning_effort\":\"low\"}");
    try f.write(catalog,
        \\{"version":1,"models":{"D":{"efforts":["high"]},"B":{"context_window":200,"notes":"base","price":{"input":0,"output":0}}}}
    );
    try f.write(overlay,
        \\{"version":1,"models":{"C":{"default_effort":"high"},"B":{"context_window":402}}}
    );
    try f.write(project, "{\"model\":\"A\"}");
    try f.env.put("HANU_CONTEXT_WINDOW", "990");
    f.adapter.source.flags = &.{ "--context-budget", "0.5", "--effort", "low" };
    try f.start();
    const rows = (try f.load()).rows;
    try t.expectEqual(4, rows.len);
    for (rows, [_]Text{ "A", "B", "C", "D" }) |r, id| try t.expectEqualStrings(id, r.model);
    // The flags go with every choice, as with --model. The environment stays with its own model.
    try t.expect(rows[0].context_window == 990 and rows[0].context_budget == 495);
    try t.expectEqualStrings("base", rows[1].notes.?);
    try t.expectEqual(402, rows[1].context_window);
    try t.expectEqual(201, rows[1].context_budget);
    try t.expectEqual(0, rows[1].price.?.input);
    try t.expectEqual(.low, rows[1].effort.?);
    // Half of an unknown window stops a launch of C too.
    try t.expect(rows[2].price == null and rows[2].disabled == .budget);
    try t.expect(rows[3].effort == null and rows[3].levels.count() == 1 and rows[3].levels.contains(.high));
}

test "selection trust: match API, profile, base and saved provider before project merge" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"api":"chat_completions","profile":"glm","efforts":["low","high"]},"B":{"api":"chat_completions","profile":"glm"},"C":{"api":"chat_completions","profile":"kimi"},"D":{"api":"messages"},"E":{"api":"chat_completions","profile":"deepseek"}}}
    );
    try f.write(overlay, "{\"version\":1,\"models\":{\"E\":{\"profile\":\"glm\"}}}");
    try f.start();
    f.selection.saved_key = true;
    f.running.levels = .initMany(&.{ .low, .high });
    const rows = (try f.load()).rows;
    try t.expectEqual(2, rows[0].levels.count());
    try t.expect(rows[1].disabled == null and rows[1].levels.count() == 3);
    // Another API or profile restarts, and so does a model the saved key does not cover.
    for (rows[2..5]) |r| try t.expect(r.disabled == null and r.gateway.?.len == 0 and !r.background);
    try t.expect((try f.choose("C", .high, true)).no_key != null);
    try t.expect((try f.choose("E", .high, false)).no_key != null);
    f.selection.saved_key = false;
    try t.expect((try f.load()).rows[4].gateway == null);
    f.selection.saved_key = true;
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"http://127.0.0.1:8317/v1/chat/completions/\"}");
    try t.expect((try f.load()).rows[1].gateway == null);
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"http://127.0.0.1:8317/proxy/v1\"}");
    try t.expect((try f.load()).rows[1].gateway != null);
    try f.write(user, "{\"model\":\"A\"}");
    try f.tmp.dir.deleteFile(t.io, overlay);
    try f.tmp.dir.deleteFile(t.io, catalog);
    const missing = (try f.load()).rows;
    // Choosing A again starts a Responses model. Changing its effort stays on the live connection.
    try t.expect(missing.len == 1 and missing[0].disabled == null and missing[0].gateway.?.len == 0 and missing[0].background);
    try t.expect((try f.choose("A", .high, false)).no_key != null);
    try t.expectError(error.UnsupportedEffort, f.choose(null, .max, false));
    _ = try f.choose(null, .high, false);
}

test "selection Messages: cache writes, API efforts and output limit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"api":"messages"},"B":{"api":"messages","max_tokens":456,"price":{"input":1,"output":2}},"C":{"api":"messages","price":{"input":1,"output":2,"cache_write":0}}}}
    );
    try f.start();
    const rows = (try f.load()).rows;
    try t.expect(!rows[1].levels.contains(.none) and !rows[1].levels.contains(.minimal));
    try t.expectEqual(456, (try f.choose("B", .low, false)).install.?.max_tokens.?);
    try t.expectError(error.UnsupportedEffort, f.choose("B", .minimal, false));
    try t.expect(rows[1].price == null);
    try t.expectEqual(0, rows[2].price.?.cache_write.?);
}

test "selection session: read-only User, no writes, current effort keeps live terms" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"A\",\"context_window\":567}";
    try f.write(user, original);
    try f.start();
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"price":{"input":3,"output":4}},"B":{"context_window":222,"context_budget":0.5,"price":{"input":1,"output":2}}}}
    );
    const file = try f.tmp.dir.openFile(t.io, user, .{});
    defer file.close(t.io);
    try file.setPermissions(t.io, .fromMode(0o400));
    const result = try f.choose(null, .high, false);
    try t.expect(result.install.?.effort == .high);
    try t.expectEqual(100, result.install.?.context_window);
    try t.expectEqual(20, result.install.?.context_budget);
    try t.expect(result.install.?.price == null);
    const b = (try f.choose("B", .low, false)).install.?;
    try t.expectEqual(111, b.context_budget);
    try t.expectEqual(@TypeOf(b.price.?).scale, b.price.?.input);
    try t.expectEqualStrings(original, try f.bytes(user));
    try t.expectError(error.FileNotFound, f.bytes(user ++ ".lock"));
    // A file the interactive writer cannot even stage still permits a session change.
    try file.setPermissions(t.io, .fromMode(0o600));
    try f.tmp.dir.hardLink(user, f.tmp.dir, "second", t.io, .{});
    var hint: ?config.files.Refusal = null;
    const svc = f.selection.service();
    try t.expectError(error.UnsafeFile, svc.confirm(svc.ctx, f.a(), live, .{ .versions = (try f.load()).versions, .effort = .high, .save = true, .hint = &hint }));
    try t.expectEqualDeep(config.files.Refusal{ .cause = .hard_links, .path = "~/.config/hanu/config.json" }, hint.?);
    _ = try f.choose(null, .high, false);
}

test "selection stale: reject any changed catalog or config before saving or applying" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    const svc = f.selection.service();
    const opened = try f.load();
    for ([_]Text{ user, project, catalog, overlay }, 0..) |path, i| {
        const changed = if (i < 2) "{}" else "{\"version\":1,\"models\":{}}";
        try f.write(path, changed);
        for ([_]bool{ true, false }) |save| {
            try t.expectError(error.FileChanged, svc.confirm(svc.ctx, f.a(), live, .{ .versions = opened.versions, .effort = .high, .save = save }));
        }
        try t.expectEqualStrings(changed, try f.bytes(path));
        try f.tmp.dir.deleteFile(t.io, path);
    }
}

test "selection masks: User pair survives Project model, Project effort and flags" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const models = "{\"version\":1,\"models\":{\"B\":{}}}";
    try f.write(catalog, models);
    const local = "{\"model\":\"A\"}";
    try f.write(project, local);
    try f.write(user, "{\"retry\":{\"max_attempts\":3}}");
    try f.start();
    const saved = try f.choose("B", .high, true);
    try t.expect(saved.project and !saved.flag and saved.install == null);
    try f.start();
    try t.expectEqualStrings("A", f.launch.settings.model);
    try t.expectEqualStrings(local, try f.bytes(project));
    const data = (try std.json.parseFromSliceLeaky(std.json.Value, f.a(), try f.bytes(user), .{})).object;
    try t.expectEqual(3, data.count());
    try t.expectEqualStrings("B", data.get("model").?.string);
    try t.expectEqualStrings("high", data.get("reasoning_effort").?.string);
    try t.expectEqual(3, data.get("retry").?.object.get("max_attempts").?.integer);
    const temporary = try f.choose("B", .low, false);
    try t.expectEqualStrings("B", temporary.install.?.model);
    try f.write(user, "{\"model\":\"A\"}");
    const override = "{\"reasoning_effort\":\"low\"}";
    try f.write(project, override);
    const masked = try f.choose(null, .high, true);
    try t.expect(masked.project and masked.install == null);
    const partial = try f.choose("B", .high, true);
    try t.expect(partial.project and partial.install == null);
    try t.expectEqualStrings(override, try f.bytes(project));
    try f.tmp.dir.deleteFile(t.io, project);
    try f.start();
    try t.expectEqualStrings("high", f.launch.settings.reasoning_effort);
    f.adapter.source.flags = &.{ "--model", "A", "--effort", "low" };
    const flag = try f.choose("B", .high, true);
    try t.expect(flag.flag and !flag.project);
    try t.expectEqualStrings("B", flag.install.?.model);
    try t.expectEqual(.high, flag.install.?.effort);
    try f.start();
    try t.expectEqualStrings("A", f.launch.settings.model);
    try t.expectEqualStrings(models, try f.bytes(catalog));
}

test "selection binding: effort saves only for the User model, including its built-in default" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"B\"}";
    try f.write(user, original);
    try f.start();
    try t.expectError(error.NotDefaultModel, f.choose(null, .high, true));
    try t.expectEqualStrings(original, try f.bytes(user));
    try t.expectEqual(.high, (try f.choose(null, .high, false)).install.?.effort);
    try f.tmp.dir.deleteFile(t.io, user);
    try f.start();
    try t.expectError(error.NotDefaultModel, f.choose(null, .high, true));
    try t.expectError(error.FileNotFound, f.bytes(user));
    const svc = f.selection.service();
    var current = live;
    current.model = f.launch.settings.model;
    const saved = try svc.confirm(svc.ctx, f.a(), current, .{ .versions = (try f.load()).versions, .effort = .high, .save = true });
    try t.expectEqual(.high, saved.install.?.effort);
    const obj = (try std.json.parseFromSliceLeaky(std.json.Value, f.a(), try f.bytes(user), .{})).object;
    try t.expect(!obj.contains("model"));
    try t.expectEqualStrings("high", obj.get("reasoning_effort").?.string);
}

test "selection rebound: validate masked User budget without rebinding live capacity" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"A\",\"context_budget\":150}";
    try f.write(user, original);
    try f.write(project, "{\"model\":\"A\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{\"context_window\":300},\"B\":{\"context_window\":100}}}");
    try f.start();
    try t.expectError(error.InvalidConfig, f.choose("B", .low, true));
    try t.expectEqualStrings(original, try f.bytes(user));
    try f.write(user, "{\"model\":\"A\",\"context_budget\":0.5}");
    try f.write(project, "{\"context_window\":500}");
    const session = (try f.choose("B", .high, false)).install.?;
    try t.expectEqual(100, session.context_window);
    try t.expectEqual(0, session.context_budget);
    const saved = (try f.choose("B", .high, true)).install.?;
    try t.expectEqualDeep(session, saved);
    try f.start();
    try t.expectEqualStrings("B", f.launch.settings.model);
    try t.expectEqual(500, f.launch.settings.context_window);
    try t.expectEqual(250, f.launch.settings.context_budget);
}

test "selection publication: locked target fails before rename, failed sync accepts once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var dir = try f.tmp.dir.openDir(t.io, ".config/hanu", .{});
    defer dir.close(t.io);
    const guard = try config.files.lock(t.io, dir, "config.json.lock");
    {
        defer guard.close(t.io);
        try t.expectError(error.WouldBlock, f.choose("A", .high, true));
        try t.expectError(error.FileNotFound, f.bytes(user));
    }
    var fault: SyncFault = .init(.@"config.json");
    defer fault.deinit();
    f.adapter.source.io = fault.io();
    const result = try f.choose("A", .high, true);
    try t.expect(result.dir_sync_failed and result.install.?.effort == .high);
    try f.start();
    try t.expectEqualStrings("high", f.launch.settings.reasoning_effort);
}

test "selection connection: no rebinding of key, headers, store or transport" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\"}");
    try f.start();
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{}}}");
    for ([_]Text{
        "{\"model\":\"A\",\"api_key_env\":\"OTHER_KEY\"}",
        "{\"model\":\"A\",\"extra_headers\":{\"X-Gateway\":\"changed\"}}",
        "{\"model\":\"A\",\"store\":true}",
        "{\"model\":\"A\",\"transport\":\"ws\"}",
    }) |changed| {
        try f.write(user, changed);
        try t.expect((try f.choose("B", .high, true)).no_key != null);
        try t.expectEqualStrings(changed, try f.bytes(user));
        for ([_]bool{ false, true }) |save| {
            const result = try f.choose(null, .high, save);
            try t.expectEqualStrings("A", result.install.?.model);
            try t.expectEqual(.high, result.install.?.effort);
        }
    }
}

test "selection stale: recheck other inputs after staging" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    const versions = (try f.load()).versions;
    const edit = try config.Edit.prepare(f.a(), t.io, f.tmp.dir, &f.env, .user, &.{.{ .name = "reasoning_effort", .text = "high" }}, null);
    try f.write(overlay, "{\"version\":1,\"models\":{}}");
    try t.expectError(error.FileChanged, edit.saveSelection(f.a(), t.io, f.tmp.dir, &f.env, &.{}, versions, false));
    try t.expectError(error.FileNotFound, f.bytes(user));
}

test "selection live trust: Project Messages uses the launch binding only for A" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"U\"}");
    try f.write(project, "{\"model\":\"A\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"U\":{\"api\":\"messages\"}}}");
    try f.write(overlay,
        \\{"version":1,"models":{"A":{"api":"messages"},"B":{"api":"messages"}}}
    );
    try f.start();
    try t.expect(f.launch.trusted_api.? == .messages and f.launch.api == .messages);
    f.selection.saved_key = true;
    try t.expect((try f.choose("B", .high, false)).no_key != null);
    try t.expectEqual(.high, (try f.choose(null, .high, false)).install.?.effort);
    try t.expectError(error.NotDefaultModel, f.choose(null, .high, true));
    f.running.levels.remove(.minimal);
    try f.write(overlay, "{\"version\":1,\"models\":{\"A\":{\"api\":\"responses\"}}}");
    try t.expectError(error.UnsupportedEffort, f.choose(null, .minimal, false));
}

test "selection unsupported override: save valid User pair without installing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const local = "{\"reasoning_effort\":\"xhigh\"}";
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(project, local);
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{\"efforts\":[\"low\"]}}}");
    try f.start();
    try t.expectError(error.UnsupportedEffort, config.explain(f.a(), t.io, f.tmp.dir, &f.env, .{ .config_json = "{\"model\":\"B\"}" }));
    const saved = try f.choose("B", .low, true);
    try t.expect(saved.project and saved.launch_error.? == error.UnsupportedEffort and saved.install == null);
    try t.expectEqualStrings(local, try f.bytes(project));
    try t.expectError(error.UnsupportedEffort, f.start());
    try f.tmp.dir.deleteFile(t.io, project);
    f.adapter.source.flags = &.{ "--effort", "xhigh" };
    const flag = try f.choose("B", .low, true);
    try t.expect(flag.flag and flag.launch_error.? == error.UnsupportedEffort and flag.install.?.effort == .low);
    f.adapter.source.flags = &.{};
    try f.start();
    try t.expectEqualStrings("B", f.launch.settings.model);
    try t.expectEqualStrings("low", f.launch.settings.reasoning_effort);
}

test "selection unlisted launch: restore A after saving B" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user,
        \\{"model":"A","reasoning_effort":"low","context_window":100,"context_budget":20}
    );
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{\"price\":{\"input\":1,\"output\":2}}}}");
    try f.start();
    const b = (try f.choose("B", .high, true)).install.?;
    const svc = f.selection.service();
    const list = try svc.load(svc.ctx, f.a(), b, null, null);
    try t.expectEqual(2, list.rows.len);
    try t.expectEqualStrings("A", list.rows[0].model);
    try t.expectEqual(.low, list.rows[0].effort.?);
    const back = try svc.confirm(svc.ctx, f.a(), b, .{ .versions = list.versions, .model = "A", .effort = .low, .save = false });
    try t.expectEqualDeep(live, back.install.?);
    try f.tmp.dir.deleteFile(t.io, catalog);
    try t.expectEqual(2, (try svc.load(svc.ctx, f.a(), b, null, null)).rows.len);
}

test "selection cache: unset windows follow the cache, an unlisted launch model keeps its own" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"https://gateway.test/v1\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{\"price\":{\"input\":1,\"output\":2}},\"C\":{\"context_window\":0}}}");
    for ([_]u64{ 1000, 3000 }) |n| {
        try observe(&f, "https://gateway.test/v1", try f.a().print(
            \\{{"id":"A","max_input_tokens":{d}}},{{"id":"B","max_input_tokens":{d}}},{{"id":"C","max_input_tokens":9}}
        , .{ n, n + 1 }));
        if (n == 1000) try f.start();
        const rows = (try f.load()).rows;
        for (rows, [_]Text{ "A", "B", "C" }, [_]u64{ 1000, n + 1, 0 }) |r, id, want| {
            try t.expectEqualStrings(id, r.model);
            try t.expectEqual(want, r.context_window);
            try t.expectEqual(want, (try f.choose(id, .medium, false)).install.?.context_window);
        }
    }
}

/// The models cache as `hanu model list` leaves it for `base`; `rows` is its JSON.
fn observe(f: *Fixture, base: Text, rows: Text) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try f.a().print("{f}", .{try std.Uri.parse(base)}), &digest, .{});
    _ = try f.tmp.dir.createDirPathStatus(t.io, ".cache/hanu", .fromMode(0o700));
    const file = try f.tmp.dir.createFile(t.io, ".cache/hanu/models-cache.json", .{ .permissions = .fromMode(0o600) });
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, try f.a().print(
        \\{{"version":2,"gateways":[{{"base_key":"{s}","list":{{"fetched_at":1,"rows":[{s}]}}}}]}}
    , .{ &std.fmt.bytesToHex(digest, .lower), rows }));
}

test "selection cache: a model of another API shows the window its launch would use, another provider's does not" {
    const ids = [_]Text{ "A", "B", "C", "D", "E", "other/B" };
    const plain = "https://gateway.test";
    // Without /v1 in the setting, Messages has its own base, and the cache belongs to one of the two.
    for ([_]Text{ plain ++ "/v1", plain, plain }, [_]Text{ plain ++ "/v1", plain, plain ++ "/v1" }, [_]u64{ 1, 1, 0 }, [_]u64{ 1, 0, 1 }) |base, asked, others, messages| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write(user, try f.a().print(
            \\{{"model":"A","base_url":"{s}","providers":{{"other":{{"base_url":"{s}","api_key_env":"OTHER_KEY"}}}}}}
        , .{ base, base }));
        try f.write(catalog,
            \\{"version":1,"models":{"B":{"api":"messages"},"C":{"api":"chat_completions","profile":"glm"},"D":{"api":"messages","context_window":0},"E":{"api":"messages","context_window":70},"other/B":{"api":"messages"}}}
        );
        try observe(&f, asked,
            \\{"id":"A","max_input_tokens":1000},{"id":"B","max_input_tokens":2000},{"id":"C","max_input_tokens":3000},{"id":"D","max_input_tokens":4000},{"id":"E","max_input_tokens":5000}
        );
        try f.start();
        const rows = (try f.load()).rows;
        for (rows, ids, [_]u64{ 1000 * others, 2000 * messages, 3000 * others, 0, 70, 0 }) |r, id, want| {
            try t.expectEqualStrings(id, r.model);
            try t.expectEqual(want, r.context_window);
        }
        for (rows[0..5]) |r| {
            const next = try config.resolve(f.a(), t.io, f.tmp.dir, &f.env, &.{ "--model", r.model }, .run);
            try t.expectEqual(next.settings.context_window, r.context_window);
        }
    }
}

test "the pickers offer the levels a gateway lists and those in use; choices and launches accept the others" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Levels = std.EnumSet(config.models.Effort);
    const original =
        \\{"model":"A","base_url":"https://gateway.test/v1","reasoning_effort":"xhigh","providers":{"other":{"base_url":"https://gateway.test/v1","api_key_env":"OTHER_KEY"}}}
    ;
    const models =
        \\{"version":1,"models":{"B":{"api":"messages","default_effort":"xhigh"},"C":{"efforts":["low","xhigh"],"default_effort":"low"},"D":{},"E":{},"F":{"api":"chat_completions","profile":"glm"},"other/A":{"api":"responses"}}}
    ;
    try f.write(user, original);
    try f.write(catalog, models);
    const levels = "\"efforts\":[\"none\",\"low\",\"high\",\"max\"]";
    try observe(&f, "https://gateway.test/v1", try f.a().print(
        \\{{"id":"A",{s}}},{{"id":"B",{s}}},{{"id":"C",{s}}},{{"id":"D",{s}}},{{"id":"E"}},{{"id":"F","efforts":["medium"]}}
    , .{ levels, levels, levels, levels }));
    try f.start();
    f.running = .{ .model = "A", .effort = .minimal };
    const shown = try f.load();
    const used: Levels = .initMany(&.{ .none, .minimal, .low, .high, .xhigh, .max }); // Runs on minimal, configured as xhigh.
    try t.expectEqual(used, shown.levels);
    for (shown.rows, [_]Text{ "A", "B", "C", "D", "E", "F", "other/A" }, [_]Levels{
        used,
        .initMany(&.{ .low, .high, .xhigh, .max }), // Messages has no none.
        .initMany(&.{ .low, .xhigh }), // The user's list.
        .initMany(&.{ .none, .low, .medium, .high, .max }), // A launch would use medium.
        .full,
        .initMany(&.{ .low, .high, .max }), // Chat has no medium, so the report does not count.
        .full,
    }, [_]?config.models.Effort{ .minimal, .xhigh, .low, .medium, .medium, .high, .medium }) |r, id, want, effort| {
        try t.expectEqualStrings(id, r.model);
        try t.expectEqual(want, r.levels);
        try t.expectEqual(effort, r.effort);
    }
    // Only the pickers leave levels out.
    try t.expectEqual(Levels.full, (try f.choose("D", .ultra, false)).install.?.levels);
    try t.expectEqual(.ultra, (try f.choose(null, .ultra, false)).install.?.effort);
    const next = try config.resolve(f.a(), t.io, f.tmp.dir, &f.env, &.{ "--model", "D", "--effort", "ultra" }, .run);
    try t.expectEqualStrings("ultra", next.settings.reasoning_effort);
    try t.expectEqualStrings(original, try f.bytes(user));
    try t.expectEqualStrings(models, try f.bytes(catalog));

    // An effort that --effort passes on and Chat rejects leaves F without one, never without levels.
    f.adapter.source.flags = &.{ "--effort", "medium" };
    const row = (try f.load()).rows[5];
    try t.expectEqual(null, row.effort);
    try t.expectEqual(3, row.levels.count());
    f.adapter.source.flags = &.{};

    // The user's list wins, also one with every level that the API allows.
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"efforts":["none","minimal","low","medium","high","xhigh","max","ultra"]}}}
    );
    const own = try f.load();
    try t.expectEqual(Levels.full, own.levels);
    try t.expectEqual(Levels.full, own.rows[0].levels);

    // /effort keeps to the gateway it runs on.
    try f.write(catalog, models);
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"https://moved.test/v1\"}");
    try t.expectEqual(Levels.initMany(&.{ .none, .minimal, .low, .medium, .high, .max }), (try f.load()).levels);
    try observe(&f, "https://moved.test/v1", "{\"id\":\"A\",\"efforts\":[\"low\"]}");
    try t.expectEqual(Levels.full, (try f.load()).levels);
}

const Override = enum { flag, environment, project, none };
const Setting = struct { key: Text, flag: Text, env: Text, value: Text, json: Text };

test "selection matrix: saving never substitutes next-launch values" {
    const settings = [_]Setting{
        .{ .key = "reasoning_effort", .flag = "--effort", .env = "HANU_REASONING_EFFORT", .value = "high", .json = "{\"reasoning_effort\":\"high\"}" },
        .{ .key = "context_window", .flag = "--context-window", .env = "HANU_CONTEXT_WINDOW", .value = "1000000", .json = "{\"context_window\":1000000}" },
        .{ .key = "context_budget", .flag = "--context-budget", .env = "HANU_CONTEXT_BUDGET", .value = "500000", .json = "{\"context_budget\":500000}" },
    };
    var failed = false;
    for (std.enums.values(Override)) |source| {
        for (settings) |field| checkChoice(source, field) catch |err| {
            std.debug.print("{t}/{s}: {t}\n", .{ source, field.key, err });
            failed = true;
        };
    }
    try t.expect(!failed);
}

fn checkChoice(source: Override, field: Setting) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"context_window":1000000},"B":{"context_window":200000,"price":{"input":2,"output":8}}}}
    );
    const flags = [_]Text{ field.flag, field.value };
    switch (source) {
        .flag => f.adapter.source.flags = &flags,
        .environment => try f.env.put(field.env, field.value),
        .project => try f.write(project, field.json),
        .none => {},
    }
    try f.start();
    if (source == .flag and std.mem.eql(u8, field.key, "context_budget")) {
        // The flag goes with B, whose window is smaller.
        for ([_]bool{ false, true }) |save| try t.expectError(error.InvalidConfig, f.choose("B", .low, save));
        return t.expectEqualStrings("{\"model\":\"A\"}", try f.bytes(user));
    }
    const session = (try f.choose("B", .low, false)).install.?;
    try t.expectEqual(.low, session.effort);
    try t.expectEqual(@as(u64, if (source == .flag and std.mem.eql(u8, field.key, "context_window")) 1000000 else 200000), session.context_window);
    try t.expectEqual(0, session.context_budget);
    const saved = try f.choose("B", .low, true);
    const effort = std.mem.eql(u8, field.key, "reasoning_effort");
    if (source == .environment and effort) {
        try t.expect(saved.install == null);
        try t.expectEqualStrings(field.env, saved.env.?);
        try t.expectEqualStrings("{\"model\":\"A\"}", try f.bytes(user));
        return;
    }
    const data = (try std.json.parseFromSliceLeaky(std.json.Value, f.a(), try f.bytes(user), .{})).object;
    try t.expectEqualStrings("B", data.get("model").?.string);
    try t.expectEqualStrings("low", data.get("reasoning_effort").?.string);
    try t.expectEqual(source == .flag and effort, saved.flag);
    if (source != .none and std.mem.eql(u8, field.key, "context_budget")) {
        try t.expect(saved.launch_error.? == error.InvalidConfig);
        try t.expectError(error.InvalidConfig, f.start());
    } else try t.expect(saved.launch_error == null);
    if (source == .project and effort) {
        try t.expect(saved.project and saved.install == null);
    } else try t.expectEqualDeep(session, saved.install.?);
}

test "selection launch trust: return to Project-only Messages over the original connection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"B\"}");
    try f.write(project, "{\"model\":\"A\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{\"api\":\"messages\"}}}");
    try f.write(overlay,
        \\{"version":1,"models":{"A":{"api":"messages"},"C":{"api":"messages"}}}
    );
    try f.start();
    f.selection.saved_key = true;
    const b = (try f.choose("B", .high, false)).install.?;
    const svc = f.selection.service();
    var req: Model.Choice = .{ .versions = (try svc.load(svc.ctx, f.a(), b, null, null)).versions, .model = "C", .effort = .low, .save = false };
    try t.expect((try svc.confirm(svc.ctx, f.a(), b, req)).no_key != null);
    req.model = "A";
    const back = try svc.confirm(svc.ctx, f.a(), b, req);
    try t.expectEqualStrings("A", back.install.?.model);
    const messages = try f.bytes(overlay);
    try f.write(overlay, "{\"version\":1,\"models\":{\"A\":{\"api\":\"responses\"}}}");
    req.versions = (try svc.load(svc.ctx, f.a(), b, null, null)).versions;
    try t.expect((try svc.confirm(svc.ctx, f.a(), b, req)).no_key != null);
    try f.write(overlay, messages);
    try f.write(user, "{\"model\":\"B\",\"base_url\":\"https://other.invalid\"}");
    req.versions = (try svc.load(svc.ctx, f.a(), b, null, null)).versions;
    try t.expect((try svc.confirm(svc.ctx, f.a(), b, req)).no_key != null);
}

test "selection does not loosen ordinary Config save for invalid merged budgets" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"A\"}";
    try f.write(user, original);
    try f.write(project, "{\"context_budget\":500000}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{\"context_window\":200000}}}");
    const panel = f.adapter.service();
    try t.expectError(error.InvalidConfig, panel.apply(panel.ctx, f.a(), .{
        .action = .save,
        .version = config.version(original),
        .changes = &.{.{ .key = "model", .text = "B" }},
    }));
    try t.expectEqualStrings(original, try f.bytes(user));
}

test "selection validates User alone even when the merged launch works" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"A\",\"context_window\":100,\"context_budget\":200}";
    try f.write(user, original);
    try f.env.put("HANU_CONTEXT_WINDOW", "500");
    try f.start();
    try t.expectError(error.InvalidConfig, f.choose(null, .low, true));
    try t.expectEqualStrings(original, try f.bytes(user));
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{\"api\":\"chat_completions\"}}}");
    try f.write(overlay, "{\"version\":1,\"models\":{\"A\":{\"profile\":\"glm\"}}}");
    try f.start();
    try t.expectError(error.InvalidModelsCatalog, f.choose(null, .high, true));
}

test "selection masks only the keys the choice changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{}}}");
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(project, "{\"model\":\"A\"}");
    try f.start();
    const effort = try f.choose(null, .high, true);
    try t.expect(!effort.project and effort.install != null);
    try t.expectEqual(.high, effort.install.?.effort);
    const data = (try std.json.parseFromSliceLeaky(std.json.Value, f.a(), try f.bytes(user), .{})).object;
    try t.expectEqualStrings("A", data.get("model").?.string);
    try t.expectEqualStrings("high", data.get("reasoning_effort").?.string);

    try f.write(project, "{\"reasoning_effort\":\"low\"}");
    const model = try f.choose("B", .low, true);
    try t.expect(!model.project and model.install != null);
    try t.expectEqualStrings("B", model.install.?.model);
    try t.expectEqual(.low, model.install.?.effort);
    try f.start();
    try t.expectEqualStrings("B", f.launch.settings.model);
}

test "selection environment locks only the affected keys" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(catalog, "{\"version\":1,\"models\":{\"B\":{}}}");
    try f.env.put("HANU_MODEL", "A");
    try f.start();
    const locked = try f.choose("B", .low, true);
    try t.expectEqualStrings("HANU_MODEL", (try f.choose(null, .high, true)).env.?);
    try t.expect(locked.install == null);
    try t.expectEqualStrings("HANU_MODEL", locked.env.?);
    try t.expectError(error.FileNotFound, f.bytes(user));
    try t.expectEqualStrings("B", (try f.choose("B", .low, false)).install.?.model);
    try f.write(user, "{\"model\":\"A\"}");
    const effort = try f.choose(null, .high, true);
    try t.expectEqual(.high, effort.install.?.effort);
    const original = try f.bytes(user);
    try f.env.put("HANU_REASONING_EFFORT", "high");
    const blocked = try f.choose(null, .low, true);
    try t.expect(blocked.install == null);
    try t.expectEqualStrings("HANU_REASONING_EFFORT", blocked.env.?);
    try t.expectEqualStrings(original, try f.bytes(user));
    try t.expectEqual(.low, (try f.choose(null, .low, false)).install.?.effort);
    f.adapter.source.flags = &.{ "--effort", "high" };
    const flag = try f.choose(null, .low, true);
    try t.expect(flag.env == null and flag.flag and flag.install.?.effort == .low);
}

const two_gateways =
    \\{"model":"one/A","api_key_env":"FLAT","providers":{"one":{"base_url":"https://proxy.invalid","api_key_env":"KEY"},"two":{"base_url":"https://proxy.invalid","api_key_env":"KEY"},"bare":{"base_url":"https://bare.invalid/v1","api_key_env":"BARE"}}}
;

test "a model of another provider asks for a restart, even at identical bases, and names a missing key" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("KEY", "fixture-key");
    try f.write(user, two_gateways);
    try f.write(catalog,
        \\{"version":1,"models":{"A":{},"one/A":{},"one/B":{},"two/A":{}}}
    );
    f.adapter.source.flags = &.{ "--effort", "low", "--model", "one/A" };
    try f.start();
    const svc = f.selection.service();
    const current: rt.Selection = .{ .model = "one/A", .effort = .low };
    const list = try svc.load(svc.ctx, f.a(), current, null, null);
    try t.expectEqual(4, list.rows.len);
    for (list.tabs, [_]Text{ "", "one/", "two/", "bare/" }, [_]Text{ "127.0.0.1", "one", "two", "bare" }, [_]usize{ 1, 2, 1, 0 }) |tab, prefix, label, n| {
        try t.expectEqualStrings(prefix, tab.prefix);
        try t.expectEqualStrings(label, tab.label);
        try t.expectEqual(n, tab.rows.len);
        for (tab.rows) |r| try t.expect(std.mem.startsWith(u8, r.model, prefix));
    }
    for (list.rows, [_]?Text{ "", null, null, "two" }) |r, gateway| {
        try t.expect(r.disabled == null);
        try t.expectEqualDeep(gateway, r.gateway);
        const choice: Model.Choice = .{ .versions = list.versions, .model = r.model, .effort = .high, .save = r.gateway != null };
        const result = try svc.confirm(svc.ctx, f.a(), current, choice);
        if (std.mem.eql(u8, r.model, "A")) {
            try t.expect(result.install == null);
            try t.expectEqualStrings("Responses", result.no_key.?.provider);
            try t.expectEqualStrings("FLAT", result.no_key.?.variable);
            try t.expectEqualStrings(two_gateways, try f.bytes(user));
        } else try t.expectEqualStrings(r.model, result.install.?.model);
    }
    try t.expect(std.mem.find(u8, try f.bytes(user), "\"model\": \"two/A\"") != null);
    // Without the provider on disk its prefix is part of a flat ID, as with --model.
    try f.write(user, "{}");
    const changed = try svc.load(svc.ctx, f.a(), current, null, null);
    for (changed.rows) |r| try t.expectEqualStrings("", r.gateway.?);
}

test "each provider starts on its running or default model; one provider has no tabs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Case = struct { flat: Text = "", model: Text, on: Text = "A", tabs: []const struct { Text, usize } };
    for ([_]Case{
        .{ .flat = "\"base_url\":\"https://flat.invalid:8443/v1\",", .model = "one/B", .tabs = &.{ .{ "flat.invalid", 0 }, .{ "one", 1 } } },
        .{ .flat = "\"base_url\":\"https://API.DeepSeek.com/v1\",", .model = "one/B", .on = "one/C", .tabs = &.{ .{ "DeepSeek", 0 }, .{ "one", 2 } } },
        .{ .flat = "\"base_url\":\"https://one/v1\",", .model = "one/B", .tabs = &.{ .{ "https://one/v1", 0 }, .{ "one", 1 } } },
        .{ .model = "one/A", .on = "one/C", .tabs = &.{} },
    }) |c| {
        try f.write(user, try f.a().print("{{{s}\"model\":\"{s}\",\"providers\":{{\"one\":{{\"base_url\":\"https://one.invalid\",\"api_key_env\":\"KEY\"}}}}}}", .{ c.flat, c.model }));
        try f.write(catalog, "{\"version\":1,\"models\":{\"one/C\":{},\"one/B\":{},\"one/A\":{}}}");
        f.adapter.source.flags = &.{ "--model", c.on };
        try f.start();
        const svc = f.selection.service();
        const list = try svc.load(svc.ctx, f.a(), .{ .model = c.on, .effort = .low }, null, null);
        try t.expectEqual(c.tabs.len, list.tabs.len);
        for (list.tabs, c.tabs) |tab, want| {
            try t.expectEqualStrings(want[0], tab.label);
            try t.expectEqual(want[1], tab.start);
        }
    }
}

test "a typed model needs no catalog entry; an ID --model would refuse is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("KEY", "fixture-key");
    try f.env.put("BARE", "fixture-bare");
    try f.write(user, two_gateways);
    try f.write(catalog,
        \\{"version":1,"models":{"A":{"api":"messages","context_window":700}}}
    );
    try f.start();
    const svc = f.selection.service();
    const current: rt.Selection = .{ .model = "one/A", .effort = .low };
    for ([_]struct { Text, ?Text, u64 }{ .{ "bare/A", "bare", 700 }, .{ "bare/v/x", "bare", 0 }, .{ "one/new", "one", 0 }, .{ "v/x", "", 0 } }) |c| {
        const list = try svc.load(svc.ctx, f.a(), current, c[0], null);
        const row = for (list.rows) |r| {
            if (std.mem.eql(u8, r.model, c[0])) break r;
        } else return error.MissingRow;
        try t.expectEqualDeep(c[1], row.gateway);
        try t.expectEqual(c[2], row.context_window);
    }
    const picked = try svc.confirm(svc.ctx, f.a(), current, .{ .versions = (try svc.load(svc.ctx, f.a(), current, null, null)).versions, .model = "bare/v/x", .effort = .high, .save = false });
    try t.expectEqualStrings("bare/v/x", picked.install.?.model);
    for ([_]Text{ "bare/", "a b", "" }) |bad| try t.expectError(error.UnknownModel, svc.load(svc.ctx, f.a(), current, bad, null));
}

test "another gateway passes the launch rules: base override, project prefix and saved key" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("KEY", "fixture-key");
    try f.write(user, two_gateways);
    try f.start();
    const svc = f.selection.service();
    const current: rt.Selection = .{ .model = "one/A", .effort = .low };
    const pick = struct {
        fn go(service: Model.Service, a: std.mem.Allocator, from: rt.Selection, id: Text) !Model.Result {
            return service.confirm(service.ctx, a, from, .{ .versions = (try service.load(service.ctx, a, from, null, null)).versions, .model = id, .effort = .high, .save = true });
        }
    }.go;
    // The saved key works at the base it was saved for, and nowhere else.
    for ([_]struct { Text, bool }{ .{ "https://bare.invalid/v1", true }, .{ "https://other.invalid/v1", false } }) |c| {
        try f.write(".config/hanu/credentials", try f.a().print("{{\"version\":1,\"providers\":{{\"bare/\":{{\"api\":\"responses\",\"base\":\"{s}\",\"key\":\"fixture-saved\"}}}}}}", .{c[0]}));
        const file = try f.tmp.dir.openFile(t.io, ".config/hanu/credentials", .{});
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o600));
        const result = try pick(svc, f.a(), current, "bare/x");
        try t.expectEqual(c[1], result.install != null);
        if (!c[1]) try t.expectEqualStrings("BARE", result.no_key.?.variable);
        try f.write(user, two_gateways);
    }
    f.adapter.source.flags = &.{ "--base-url", "https://flat.invalid" };
    try t.expectError(error.ProviderBaseConflict, pick(svc, f.a(), current, "two/A"));
    f.adapter.source.flags = &.{};
    // A project tied to the current gateway keeps its default there.
    try f.write(project, "{\"model\":\"one/B\"}");
    try t.expectError(error.InvalidConfig, pick(svc, f.a(), current, "two/A"));
    try t.expectEqualStrings(two_gateways, try f.bytes(user));
}

test "only the launch it proposes decides about a model on another gateway" {
    const original = "{\"model\":\"A\",\"providers\":{\"gw\":{\"base_url\":\"https://gw.invalid\",\"api_key_env\":\"KEY\"}}}";
    const Case = struct { project: Text = "{}", flags: []const Text, window: Text = "", session: bool, default: bool };
    for ([_]Case{
        // Project and environment values follow the default model, so only the save binds them to B.
        .{ .project = "{\"context_budget\":10000}", .flags = &.{}, .session = true, .default = false },
        .{ .project = "{\"context_window\":16000}", .flags = &.{ "--context-budget", "10000" }, .session = false, .default = true },
        .{ .window = "16000", .flags = &.{ "--context-budget", "10000" }, .session = false, .default = true },
        // The launch flags follow the typed model.
        .{ .flags = &.{ "--model", "A", "--context-budget", "10000", "--context-window", "32000" }, .session = true, .default = true },
    }) |c| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.env.put("KEY", "fixture-key");
        if (c.window.len != 0) try f.env.put("HANU_CONTEXT_WINDOW", c.window);
        try f.write(user, original);
        try f.write(catalog,
            \\{"version":1,"models":{"A":{"context_window":16000},"gw/B":{"context_window":8000}}}
        );
        try f.write(project, c.project);
        f.adapter.source.flags = c.flags;
        try f.start();
        try t.expect((try f.load()).rows[1].disabled == null);
        for ([_]bool{ false, true }, [_]bool{ c.session, c.default }) |save, starts| {
            if (starts) {
                try t.expectEqualStrings("gw/B", (try f.choose("gw/B", .low, save)).install.?.model);
            } else try t.expectError(error.InvalidConfig, f.choose("gw/B", .low, save));
            if (!save or !starts) try t.expectEqualStrings(original, try f.bytes(user));
        }
    }
}

test "a model of another API restarts on the same gateway; a refusal writes nothing" {
    const models =
        \\{"version":1,"models":{"A":{},"A2":{},"B":{"api":"messages","efforts":["low","high"],"default_effort":"low","context_window":8000},"C":{"api":"chat_completions","profile":"glm"}}}
    ;
    for ([_]Text{ "A", "B" }, [_]Text{ "B", "A" }, [_]bool{ false, true }) |from, to, background| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.env.put("KEY", "fixture-key");
        const original = try f.a().print("{{\"model\":\"{s}\",\"api_key_env\":\"KEY\"}}", .{from});
        try f.write(user, original);
        try f.write(catalog, models);
        try f.start();
        const svc = f.selection.service();
        const running: rt.Selection = .{ .model = from, .effort = .low };
        const Pick = struct {
            fn go(s: Model.Service, a: std.mem.Allocator, now: rt.Selection, id: Text, effort: config.models.Effort, save: bool) !Model.Result {
                return s.confirm(s.ctx, a, now, .{ .versions = (try s.load(s.ctx, a, now, null, null)).versions, .model = id, .effort = effort, .save = save });
            }
        };
        for ((try svc.load(svc.ctx, f.a(), running, null, null)).rows) |r| {
            try t.expect(r.disabled == null);
            const same = std.meta.eql(r.model[0], from[0]);
            try t.expectEqualDeep(if (same) null else @as(?Text, ""), r.gateway);
            if (std.mem.eql(u8, r.model, to)) try t.expectEqual(background, r.background);
        }
        // What the new launch would refuse is refused here, before any write.
        try t.expectError(error.UnsupportedEffort, Pick.go(svc, f.a(), running, "B", .max, false));
        if (to[0] == 'B') for ([_]bool{ false, true }) |save| try t.expectError(error.UnsupportedEffort, Pick.go(svc, f.a(), running, "B", .max, save));
        f.adapter.source.flags = &.{ "--context-window", "5000", "--context-budget", "9000" };
        try t.expectError(error.InvalidConfig, Pick.go(svc, f.a(), running, to, .low, true));
        f.adapter.source.flags = &.{};
        _ = f.env.swapRemove("KEY");
        for ([_]bool{ false, true }) |save| {
            const missing = (try Pick.go(svc, f.a(), running, to, .low, save)).no_key.?;
            try t.expectEqualStrings("KEY", missing.variable);
        }
        try f.env.put("KEY", "fixture-key");
        try t.expectEqualStrings(to, (try Pick.go(svc, f.a(), running, to, .low, false)).install.?.model);
        try t.expectEqualStrings(original, try f.bytes(user));
        try t.expectEqualStrings(to, (try Pick.go(svc, f.a(), running, to, .low, true)).install.?.model);
        try f.start();
        try t.expectEqualStrings(to, f.launch.settings.model);
        try t.expectEqual(background, f.launch.api == .responses);
    }
}

test "the files of the next launch decide the API of a model; a changed connection restarts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("KEY", "fixture-key");
    try f.write(user, "{\"model\":\"A\",\"api_key_env\":\"KEY\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{},\"A2\":{},\"B\":{\"api\":\"messages\",\"efforts\":[\"low\"]}}}");
    try f.start();
    const svc = f.selection.service();
    // Without its entry B is a Responses model, as `--model B` would start it.
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{},\"A2\":{}}}");
    const typed = (try svc.load(svc.ctx, f.a(), live, "B", null)).rows[2];
    try t.expectEqualStrings("B", typed.model);
    try t.expect(typed.gateway == null and typed.disabled == null and typed.background and typed.levels.contains(.high));
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{},\"A2\":{},\"B\":{\"api\":\"messages\"}}}");
    try f.write(user, "{\"model\":\"A\",\"api_key_env\":\"KEY\",\"extra_headers\":{\"X-Gateway\":\"changed\"}}");
    const rows = (try f.load()).rows;
    for (rows) |r| try t.expect(r.disabled == null and r.gateway != null);
}

test "a choice resolves as the next launch would, also for the running model and a removed entry" {
    const messages = "{\"version\":1,\"models\":{\"A\":{\"api\":\"messages\"},\"B\":{\"api\":\"messages\",\"context_window\":8000}}}";
    const original = "{\"model\":\"A\",\"api_key_env\":\"KEY\"}";
    const glm = "{\"version\":1,\"models\":{\"A\":{\"api\":\"chat_completions\",\"profile\":\"glm\"}}}";
    for ([_][3]Text{
        .{ "{\"version\":1,\"models\":{\"A\":{}}}", messages, "A" },
        .{ glm, messages, "A" },
        .{ messages, "{\"version\":1,\"models\":{\"A\":{\"api\":\"messages\"}}}", "B" },
    }, [_]bool{ false, false, true }) |c, background| {
        const before, const after, const id = c;
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write(user, original);
        try f.write(catalog, before);
        try f.start();
        try f.write(catalog, after);
        const svc = f.selection.service();
        const row = (try svc.load(svc.ctx, f.a(), live, id, null)).rows[id[0] - 'A'];
        try t.expectEqualStrings(id, row.model);
        try t.expect(row.gateway != null and row.disabled == null and row.background == background);
        for ([_]bool{ false, true }) |save| try t.expectEqualStrings("KEY", (try f.choose(id, .high, save)).no_key.?.variable);
        try t.expect((try f.choose(null, .high, false)).install != null);
        try t.expectEqualStrings(original, try f.bytes(user));
        try f.env.put("KEY", "fixture-key");
        try t.expectEqualStrings(id, (try f.choose(id, .high, true)).install.?.model);
        try f.start();
        try t.expectEqual(background, f.launch.api == .responses);
    }
}

test "choosing the running model takes nothing from a removed entry; its effort does" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user, "{\"model\":\"A\"}");
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{\"efforts\":[\"low\"],\"default_effort\":\"low\",\"context_window\":8000,\"price\":{\"input\":1,\"output\":2}}}}");
    try f.start();
    const entry = f.launch.directory.get("A").?;
    f.running = .{ .model = "A", .effort = .low, .levels = entry.allowedEfforts(), .price = entry.price, .context_window = 8000 };
    try f.write(catalog, "{\"version\":1,\"models\":{}}");
    try t.expectEqual(.low, (try f.load()).rows[0].effort.?);
    try t.expectError(error.UnsupportedEffort, f.choose(null, .high, false));
    try t.expectEqualDeep(f.running, (try f.choose(null, .low, false)).install.?);
    const fresh = try config.resolve(f.a(), t.io, f.tmp.dir, &f.env, &.{ "--model", "A", "--effort", "high" }, .run);
    try t.expectEqualDeep(rt.Selection{
        .model = "A",
        .effort = .high,
        .context_window = fresh.settings.context_window,
        .context_budget = fresh.settings.context_budget,
    }, (try f.choose("A", .high, false)).install.?);
}

test "a choice takes the limits of its launch and names an unsupported transport" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const original = "{\"model\":\"A\",\"api_key_env\":\"KEY\"}";
    try f.env.put("KEY", "fixture-key");
    try f.write(user, original);
    try f.write(catalog, "{\"version\":1,\"models\":{\"A\":{},\"A2\":{\"context_window\":7000},\"B\":{\"api\":\"messages\",\"context_window\":8000}}}");
    f.adapter.source.flags = &.{ "--context-window", "32000", "--context-budget", "0.5", "--effort", "max" };
    try f.start();
    const rows = (try f.load()).rows;
    try t.expect(rows[1].gateway == null and rows[2].gateway != null);
    for (rows[1..]) |r| try t.expect(r.context_window == 32000 and r.context_budget == 16000 and r.effort == .max);
    for ([_][]const Text{ &.{ "--transport", "ws" }, &.{"--store"} }) |flags| {
        f.adapter.source.flags = flags;
        try f.start();
        for ([_]bool{ false, true }) |save| try t.expectError(error.UnsupportedTransport, f.choose("B", .high, save));
        try t.expectEqualStrings(original, try f.bytes(user));
    }
}

test "the running model restarts once its prefix names another gateway" {
    const flat = "{\"model\":\"d/x\",\"base_url\":\"https://flat.invalid\"}";
    const named = "{\"model\":\"d/x\",\"base_url\":\"https://flat.invalid\",\"providers\":{\"d\":{\"base_url\":\"https://d.invalid\",\"api_key_env\":\"D_KEY\"}}}";
    for ([_][4]Text{ .{ flat, named, "d", "y" }, .{ named, flat, "", "d/y" } }) |c| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write(catalog,
            \\{"version":1,"models":{"x":{"api":"chat_completions","profile":"deepseek"},"d/y":{},"y":{}}}
        );
        try f.write(user, c[0]);
        try f.start();
        const svc = f.selection.service();
        const running: rt.Selection = .{ .model = "d/x", .effort = .low };
        try f.write(user, c[1]);
        const list = try svc.load(svc.ctx, f.a(), running, null, null);
        const row = for (list.rows) |r| {
            if (std.mem.eql(u8, r.model, "d/x")) break r;
        } else return error.MissingRow;
        try t.expectEqualStrings(c[2], row.gateway.?);
        // On d it inherits Chat from x. The flat gateway knows nothing about it.
        try t.expectEqual(c[2].len == 0, row.levels.contains(.medium));
        var choice: Model.Choice = .{ .versions = list.versions, .model = "d/x", .effort = .high, .save = false };
        try t.expect((try svc.confirm(svc.ctx, f.a(), running, choice)).no_key != null);
        // Effort alone stays on the live connection.
        choice.model = null;
        try t.expect((try svc.confirm(svc.ctx, f.a(), running, choice)).install.?.effort == .high);
        // The flat gateway itself did not change.
        for (list.rows) |r| if (std.mem.eql(u8, r.model, "y")) {
            try t.expect(r.disabled == null and (r.gateway == null) == std.mem.eql(u8, c[3], "y"));
        };
    }
}

test "a user file others can change is named when the model list or settings load" {
    for ([_]Text{ user, catalog }) |path| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.write(path, if (path.ptr == user.ptr) "{}" else "{\"version\":1,\"models\":{}}");
        try f.start();
        const file = try f.tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o666));
        const want: config.files.Refusal = .{ .cause = .file_writable, .path = if (path.ptr == user.ptr) "~/.config/hanu/config.json" else "~/.config/hanu/models.json" };
        const svc = f.selection.service();
        const settings = f.adapter.service();
        var hint: ?config.files.Refusal = null;
        try t.expect(std.meta.isError(svc.load(svc.ctx, f.a(), live, null, &hint)));
        try t.expectEqualDeep(want, hint.?);
        const list = [_]Panel.Change{.{ .key = "skills_dirs", .entries = &.{} }};
        for ([_]Panel.Request{
            .{},
            .{ .action = .stage, .changes = &list },
            .{ .action = .stage, .connection = .{ .edit = .{ .add = true, .name = "new", .url = "https://new.invalid", .variable = "NEW_KEY" } } },
        }) |request| {
            hint = null;
            var req = request;
            req.hint = &hint;
            try t.expect(std.meta.isError(settings.apply(settings.ctx, f.a(), req)));
            try t.expectEqualDeep(want, hint.?);
        }
    }
}
