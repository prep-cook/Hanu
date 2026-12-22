const std = @import("std");
const config = @import("config");
const Adapter = @import("settings.zig");
const Model = @import("tui").ModelChoice;
const rt = @import("hanu_runtime");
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
    selection: Adapter.Selection,

    fn init(f: *Fixture) !void {
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.arena = .init(t.allocator);
        errdefer f.arena.deinit();
        f.env = .init(f.a());
        try f.env.put("HOME", try f.tmp.dir.realPathFileAlloc(t.io, ".", f.a()));
        try f.tmp.dir.createDirPath(t.io, ".config/hanu");
        try f.tmp.dir.createDirPath(t.io, ".hanu");
        f.adapter = .{ .gpa = t.allocator, .io = t.io, .project = f.tmp.dir, .env = &f.env, .config_dir = null, .flags = &.{} };
        f.selection = .{ .settings = &f.adapter, .launch = &f.launch, .saved_key = false };
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn write(f: *Fixture, path: Text, data: Text) !void {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }
    fn start(f: *Fixture) !void {
        f.launch = try config.resolve(f.a(), t.io, f.tmp.dir, &f.env, f.adapter.flags, .run);
    }
    fn load(f: *Fixture) !Model.Catalog {
        const svc = f.selection.service();
        return svc.load(svc.ctx, f.a(), live);
    }
    fn choose(f: *Fixture, model: ?Text, effort: config.models.Effort, save: bool) !Model.Result {
        const svc = f.selection.service();
        return svc.confirm(svc.ctx, f.a(), live, .{ .versions = (try f.load()).versions, .model = model, .effort = effort, .save = save });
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
    f.adapter.flags = &.{ "--context-budget", "900", "--effort", "low" };
    try f.start();
    const rows = (try f.load()).rows;
    try t.expectEqual(4, rows.len);
    for (rows, [_]Text{ "A", "B", "C", "D" }) |r, id| try t.expectEqualStrings(id, r.model);
    try t.expectEqual(100, rows[0].context_window);
    try t.expectEqualStrings("base", rows[1].notes.?);
    try t.expectEqual(402, rows[1].context_window);
    try t.expectEqual(101, rows[1].context_budget);
    try t.expectEqual(0, rows[1].price.?.input);
    try t.expectEqual(.low, rows[1].effort.?);
    try t.expect(rows[2].price == null and rows[2].effort == .high);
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
    const rows = (try f.load()).rows;
    try t.expectEqual(2, rows[0].levels.count());
    try t.expect(rows[1].disabled == null and rows[1].levels.count() == 3);
    for (rows[2..]) |r| try t.expect(r.disabled == .restart);
    try t.expectError(error.RestartRequired, f.choose("E", .high, false));
    f.selection.saved_key = false;
    try t.expect((try f.load()).rows[4].disabled == null);
    f.selection.saved_key = true;
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"http://127.0.0.1:8317/v1/chat/completions/\"}");
    try t.expect((try f.load()).rows[1].disabled == null);
    try f.write(user, "{\"model\":\"A\",\"base_url\":\"http://127.0.0.1:8317/proxy/v1\"}");
    try t.expect((try f.load()).rows[1].disabled == .restart);
    try f.write(user, "{\"model\":\"A\"}");
    try f.tmp.dir.deleteFile(t.io, overlay);
    try f.tmp.dir.deleteFile(t.io, catalog);
    const missing = (try f.load()).rows;
    try t.expect(missing.len == 1 and missing[0].disabled == null and missing[0].effort == .low);
    try t.expectEqual(2, missing[0].levels.count());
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
    try file.setPermissions(t.io, .fromMode(0o666));
    try t.expectError(error.UnsafeFile, f.choose(null, .high, true));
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
    f.adapter.flags = &.{ "--model", "A", "--effort", "low" };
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
    config.files.fail_sync_at_for_test = .@"config.json";
    defer config.files.fail_sync_at_for_test = null;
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
        try t.expectError(error.RestartRequired, f.choose("B", .high, true));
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
    const edit = try config.Edit.prepare(f.a(), t.io, f.tmp.dir, &f.env, .user, &.{.{ .name = "reasoning_effort", .text = "high" }});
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
    try t.expectError(error.RestartRequired, f.choose("B", .high, false));
    try t.expectEqual(.high, (try f.choose(null, .high, false)).install.?.effort);
    try t.expectError(error.NotDefaultModel, f.choose(null, .high, true));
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
    f.adapter.flags = &.{ "--effort", "xhigh" };
    const flag = try f.choose("B", .low, true);
    try t.expect(flag.flag and flag.launch_error.? == error.UnsupportedEffort and flag.install.?.effort == .low);
    f.adapter.flags = &.{};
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
    const list = try svc.load(svc.ctx, f.a(), b);
    try t.expectEqual(2, list.rows.len);
    try t.expectEqualStrings("A", list.rows[0].model);
    try t.expectEqual(.low, list.rows[0].effort.?);
    const back = try svc.confirm(svc.ctx, f.a(), b, .{ .versions = list.versions, .model = "A", .effort = .low, .save = false });
    try t.expectEqualDeep(live, back.install.?);
    try f.tmp.dir.deleteFile(t.io, catalog);
    try t.expectEqual(2, (try svc.load(svc.ctx, f.a(), b)).rows.len);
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
        .flag => f.adapter.flags = &flags,
        .environment => try f.env.put(field.env, field.value),
        .project => try f.write(project, field.json),
        .none => {},
    }
    try f.start();
    const session = (try f.choose("B", .low, false)).install.?;
    try t.expectEqual(.low, session.effort);
    try t.expectEqual(200000, session.context_window);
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
    var req: Model.Choice = .{ .versions = (try svc.load(svc.ctx, f.a(), b)).versions, .model = "C", .effort = .low, .save = false };
    try t.expectError(error.RestartRequired, svc.confirm(svc.ctx, f.a(), b, req));
    req.model = "A";
    const back = try svc.confirm(svc.ctx, f.a(), b, req);
    try t.expectEqualStrings("A", back.install.?.model);
    const messages = try f.bytes(overlay);
    try f.write(overlay, "{\"version\":1,\"models\":{\"A\":{\"api\":\"responses\"}}}");
    req.versions = (try svc.load(svc.ctx, f.a(), b)).versions;
    try t.expectError(error.RestartRequired, svc.confirm(svc.ctx, f.a(), b, req));
    try f.write(overlay, messages);
    try f.write(user, "{\"model\":\"B\",\"base_url\":\"https://other.invalid\"}");
    req.versions = (try svc.load(svc.ctx, f.a(), b)).versions;
    try t.expectError(error.RestartRequired, svc.confirm(svc.ctx, f.a(), b, req));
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
    f.adapter.flags = &.{ "--effort", "high" };
    const flag = try f.choose(null, .low, true);
    try t.expect(flag.env == null and flag.flag and flag.install.?.effort == .low);
}

test "named selection never crosses providers, even at identical bases" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.write(user,
        \\{"model":"one/A","providers":{"one":{"base_url":"https://proxy.invalid","api_key_env":"KEY"},"two":{"base_url":"https://proxy.invalid","api_key_env":"KEY"}}}
    );
    try f.write(catalog,
        \\{"version":1,"models":{"A":{},"one/A":{},"one/B":{},"two/A":{}}}
    );
    try f.start();
    const svc = f.selection.service();
    const current: rt.Selection = .{ .model = "one/A", .effort = .low };
    const list = try svc.load(svc.ctx, f.a(), current);
    try t.expectEqual(4, list.rows.len);
    for (list.rows) |r| {
        const ok = std.mem.startsWith(u8, r.model, "one/");
        try t.expectEqual(ok, r.disabled == null);
        const choice: Model.Choice = .{ .versions = list.versions, .model = r.model, .effort = .high, .save = false };
        if (ok) {
            const result = try svc.confirm(svc.ctx, f.a(), current, choice);
            try t.expectEqualStrings(r.model, result.install.?.model);
        } else try t.expectError(error.RestartRequired, svc.confirm(svc.ctx, f.a(), current, choice));
    }
    try f.write(user, "{}");
    const changed = try svc.load(svc.ctx, f.a(), current);
    for (changed.rows) |r| if (!std.mem.eql(u8, r.model, current.model)) try t.expect(r.disabled != null);
}
