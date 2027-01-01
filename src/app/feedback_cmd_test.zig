//! Feedback object CLI handler tests (error paths, _global/--since, profile_hash, redaction).

const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const objects = @import("objects.zig");
const fb = runtime.feedback;
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const t = std.testing;

test {
    _ = @import("feedback_cmd.zig");
}

fn testEnv(a: A, dir: Io.Dir) !std.process.Environ.Map {
    for ([_]Text{ "proj", "other", "data", "home/.config/hanu" }) |path| try dir.createDirPath(t.io, path);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try dir.realPathFileAlloc(t.io, "home", a));
    try env.put("XDG_DATA_HOME", try dir.realPathFileAlloc(t.io, "data", a));
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    return env;
}

fn createSession(a: A, root: Text, sid: Text) !Io.Dir {
    const path = try Io.Dir.path.join(a, &.{ root, sid });
    return Io.Dir.cwd().createDirPathOpen(t.io, path, .{ .permissions = .fromMode(0o700) });
}

const TestRun = struct {
    code: u8,
    out: Text,
    err: Text,
};

fn runCli(a: A, project: Io.Dir, env: *const std.process.Environ.Map, argv: []const Text) !TestRun {
    var out: Io.Writer.Allocating = .init(a);
    var err: Io.Writer.Allocating = .init(a);
    const parsed = try @import("parse.zig").start(a, argv, false, &out.writer, &err.writer);
    const code = switch (parsed) {
        .exit => |status| status,
        .run => |args| try objects.run(.{
            .project = project,
            .gpa = t.allocator,
            .arena = a,
            .io = t.io,
            .env = env,
            .out = &out.writer,
            .err = &err.writer,
            .width = null,
        }, args),
    };
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

test "feedback CLI handlers cover empty root, add errors, _global/--since, profile_hash and custom api_key_env redaction" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var env = try testEnv(a, tmp.dir);
    const proj_dir = try tmp.dir.openDir(t.io, "proj", .{ .iterate = true });
    defer proj_dir.close(t.io);
    const other_dir = try tmp.dir.openDir(t.io, "other", .{ .iterate = true });
    defer other_dir.close(t.io);
    const proj_path = try proj_dir.realPathFileAlloc(t.io, ".", a);

    const api_secret = "sk-live-secret-987654";
    const hdr_secret = "hdr-secret-abcdef";
    const priv_secret = "priv-secret-zyxwv";

    try tmp.dir.writeFile(t.io, .{
        .sub_path = "home/.config/hanu/config.json",
        .data = "{\"extra_headers\":{\"X-Audit\":\"" ++ hdr_secret ++ "\"},\"api_key_env\":\"CUSTOM_FEEDBACK_KEY\"}",
    });
    try env.put("CUSTOM_FEEDBACK_KEY", api_secret);
    try env.put("SESSION_PRIV_VAR", priv_secret);

    // 1. Empty data root returns empty list and empty explicit export with export_meta.
    const empty_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "-f", "json" });
    try t.expectEqual(@as(u8, 0), empty_list.code);
    try t.expectEqualStrings("[]\n", empty_list.out);
    const empty_exp = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export" });
    try t.expectEqual(@as(u8, 0), empty_exp.code);
    const meta0 = try std.json.parseFromSliceLeaky(struct {
        type: Text,
        included_records: usize,
        truncated: bool,
    }, a, std.mem.trimEnd(u8, empty_exp.out, "\n"), .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("export_meta", meta0.type);
    try t.expectEqual(@as(usize, 0), meta0.included_records);
    try t.expect(!meta0.truncated);

    // 2. Session with no published task fails add without --node, allows --node 0 with --acceptance.
    const sess_root = (try config.sessionRoot(a, t.io, proj_dir, &env)).?;
    const data_root = (try config.dataRoot(a, &env)).?;
    const pkey_buf = try config.projectKey(a, t.io, proj_dir);
    const base_url = "http://127.0.0.1:1/v1";

    {
        const empty_sess_dir = try createSession(a, sess_root, "empty-sid");
        defer empty_sess_dir.close(t.io);
        var empty_rt = try runtime.init(t.allocator, t.io, empty_sess_dir, &env, proj_path, .{
            .link = .{ .url = base_url ++ "/responses", .key = "" },
            .model = "gpt-5.4",
            .session_id = "empty-sid",
            .data_root = data_root,
            .project_key = &pkey_buf,
            .base_url = base_url,
            .run_purpose = .normal,
        }, false, .{});
        empty_rt.deinit();
    }

    const no_task = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "empty-sid", "--rating", "down" });
    try t.expectEqual(@as(u8, 1), no_task.code);
    try t.expect(std.mem.find(u8, no_task.err, "no published task") != null);

    const sess_fb = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "empty-sid", "--node", "0", "--rating", "up", "--acceptance", "accepted", "-f", "json" });
    try t.expectEqual(@as(u8, 0), sess_fb.code);
    const sess_obj = try std.json.parseFromSliceLeaky(struct { id: Text, target: Text, acceptance: Text }, a, sess_fb.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("session:empty-sid", sess_obj.target);
    try t.expectEqualStrings("accepted", sess_obj.acceptance);

    // 3. Minimal session with one published task (prompt + model_turn + turn_end) and a follow-up steer batch.
    const task_sess_dir = try createSession(a, sess_root, "task-sid");
    defer task_sess_dir.close(t.io);
    var task_rt = try runtime.init(t.allocator, t.io, task_sess_dir, &env, proj_path, .{
        .link = .{ .url = base_url ++ "/responses", .key = api_secret, .mode = .sse },
        .model = "gpt-5.4",
        .session_id = "task-sid",
        .private_env = &.{"SESSION_PRIV_VAR"},
        .data_root = data_root,
        .project_key = &pkey_buf,
        .base_url = base_url,
        .prompt_overlay = .{ .base_prompt_version = 1, .role = .agent },
        .run_purpose = .eval,
    }, false, .{});
    defer task_rt.deinit();

    const now_ms = Io.Clock.real.now(t.io).toMilliseconds();
    const human = try task_rt.session.commit(try task_rt.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "check build rules", .source = .prompt } },
        .{ .model_turn = .{
            .model = "gpt-5.4",
            .assistant_text = "done",
            .route_key = task_rt.currentRouteKey(),
            .effective_prompt_hash = task_rt.currentPromptHash()[0..],
            .profile_hash = task_rt.currentProfileHash(),
            .run_purpose = .eval,
            .served_model = "gpt-5.4-served",
            .system_fingerprint = "fp_cli_test_01",
        } },
    }, now_ms);
    try task_rt.session.appendTurnEnd(.{ .head = human.head, .origin = .human, .stop_reason = .done });
    const human_end = @backingInt(human.head);
    const model_nid_str = try a.print("{d}", .{human_end});

    const extra = try task_rt.session.commit(try task_rt.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "follow up", .source = .steer } },
        .{ .model_turn = .{ .assistant_text = "another response" } },
    }, now_ms + 1);
    const steer = try a.print("{d}", .{@backingInt(extra.head) - 1});

    // Steer node -> InvalidTarget; nonexistent node -> TargetNotFound.
    const bad_steer = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", steer, "--rating", "up" });
    try t.expectEqual(@as(u8, 2), bad_steer.code);
    try t.expect(std.mem.find(u8, bad_steer.err, "InvalidTarget") != null);

    const missing_node = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", "999", "--rating", "up" });
    try t.expectEqual(@as(u8, 1), missing_node.code);
    try t.expect(std.mem.find(u8, missing_node.err, "not found") != null);

    // Default add targets latest published episode; note embeds all three secrets for redaction check.
    const leaky_note = "leaked " ++ api_secret ++ " " ++ hdr_secret ++ " SESSION_PRIV_VAR=" ++ priv_secret;
    const ep_add = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--rating", "down", "--kind", "prompt", "--acceptance", "rejected", "--note", leaky_note, "-f", "json" });
    try t.expectEqual(@as(u8, 0), ep_add.code);
    const ep_obj = try std.json.parseFromSliceLeaky(struct { id: Text, saved: bool, binding: Text, target: Text }, a, ep_add.out, .{ .ignore_unknown_fields = true });
    try t.expect(ep_obj.saved);
    try t.expectEqualStrings("bound", ep_obj.binding);
    try t.expectEqualStrings(try a.print("episode:1..{d}", .{human_end}), ep_obj.target);

    // Non-task model_turn target rejects --acceptance and succeeds without it.
    const bad_acc_model = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "down", "--acceptance", "rejected" });
    try t.expectEqual(@as(u8, 2), bad_acc_model.code);
    try t.expect(std.mem.find(u8, bad_acc_model.err, "AcceptanceRequiresTaskTarget") != null);

    const model_add = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "up", "--kind", "model", "-f", "json" });
    try t.expectEqual(@as(u8, 0), model_add.code);
    const model_obj = try std.json.parseFromSliceLeaky(struct { id: Text, target: Text }, a, model_add.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings(try a.print("model_turn:{d}", .{human_end}), model_obj.target);

    // 1024 control chars escape to > 4 KiB JSON -> rejected with RecordTooLarge.
    const ctrl_note: [1024]u8 = @splat(0x01);
    const too_large = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "note", "--note", &ctrl_note });
    try t.expectEqual(@as(u8, 2), too_large.code);
    try t.expect(std.mem.find(u8, too_large.err, "RecordTooLarge") != null);

    // 4. Older _global record tests cross-stem show/resolve and --since 1d filtering.
    {
        const dr = try fb.openDataRoot(t.io, data_root, true);
        defer dr.close(t.io);
        _ = try fb.appendFeedback(t.allocator, t.io, dr, fb.global_stem, .{
            .id = "fb-global-1",
            .ts_ms = now_ms - 10 * 86400 * 1000,
            .rating = .note,
            .kind = .hanu_bug,
            .note = "global note",
            .target = .{ .type = .host },
            .binding = .bound,
        });
    }

    // Unknown FB_ID exits 1 on show and resolve.
    try t.expectEqual(@as(u8, 1), (try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", "fb-does-not-exist" })).code);
    try t.expectEqual(@as(u8, 1), (try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "resolve", "fb-does-not-exist", "--status", "wontfix" })).code);

    const show_global = try runCli(a, other_dir, &env, &.{ "hanu", "feedback", "show", "fb-global-1", "-f", "json" });
    try t.expectEqual(@as(u8, 0), show_global.code);
    try t.expect(std.mem.find(u8, show_global.out, "\"project\":\"_global\"") != null);

    const recent_all = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "--all", "--since", "1d", "-f", "json" });
    try t.expectEqual(@as(u8, 0), recent_all.code);
    try t.expect(std.mem.find(u8, recent_all.out, "fb-global-1") == null);
    try t.expect(std.mem.find(u8, recent_all.out, ep_obj.id) != null);

    const all_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "--all", "-f", "json" });
    try t.expectEqual(@as(u8, 0), all_list.code);
    try t.expect(std.mem.find(u8, all_list.out, "fb-global-1") != null);

    const res_global = try runCli(a, other_dir, &env, &.{ "hanu", "feedback", "resolve", "fb-global-1", "--status", "wontfix", "--note", "dup", "-f", "json" });
    try t.expectEqual(@as(u8, 0), res_global.code);
    try t.expect(std.mem.find(u8, res_global.out, "\"project\":\"_global\"") != null);
    try t.expect(std.mem.find(u8, res_global.out, "\"open\":false") != null);

    // 5. Show JSON and table formats surface provenance including profile_hash and route.
    const shown_ep = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id, "-f", "json" });
    try t.expectEqual(@as(u8, 0), shown_ep.code);
    const ep_show = try std.json.parseFromSliceLeaky(struct {
        binding: Text,
        open: bool,
        status: ?Text,
        model: ?Text,
        route_key: ?Text,
        served_model: ?Text,
        system_fingerprint: ?Text,
        effective_prompt_hash: ?Text,
        profile_hash: ?Text,
        run_purpose: ?Text,
        route: ?struct { normalized_base_url: Text, api: Text, wire_model: Text },
    }, a, shown_ep.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("bound", ep_show.binding);
    try t.expect(ep_show.open and ep_show.status == null);
    try t.expectEqualStrings("gpt-5.4", ep_show.model.?);
    try t.expectEqualStrings("gpt-5.4-served", ep_show.served_model.?);
    try t.expectEqualStrings("fp_cli_test_01", ep_show.system_fingerprint.?);
    try t.expectEqualStrings("eval", ep_show.run_purpose.?);
    try t.expectEqual(@as(usize, 64), ep_show.route_key.?.len);
    try t.expectEqual(@as(usize, 64), ep_show.effective_prompt_hash.?.len);
    try t.expectEqualStrings(task_rt.currentProfileHash().?, ep_show.profile_hash.?);
    try t.expectEqualStrings(base_url, ep_show.route.?.normalized_base_url);
    try t.expectEqualStrings("responses", ep_show.route.?.api);

    const table_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list" });
    try t.expectEqual(@as(u8, 0), table_list.code);
    try t.expect(std.mem.find(u8, table_list.out, ep_obj.id) != null);
    const table_show = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id });
    try t.expectEqual(@as(u8, 0), table_show.code);
    try t.expect(std.mem.find(u8, table_show.out, "fp_cli_test_01") != null);
    try t.expect(std.mem.find(u8, table_show.out, ep_show.profile_hash.?) != null);

    // 6. Explicit-only export omits include_implicit, redacts custom api_key_env/headers/private_env, and renders profile_hash in MD.
    const exp_jsonl = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--all", "-f", "jsonl" });
    try t.expectEqual(@as(u8, 0), exp_jsonl.code);
    try t.expect(std.mem.find(u8, exp_jsonl.out, "include_implicit") == null);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, exp_jsonl.out, secret) == null);
    }
    try t.expect(std.mem.find(u8, exp_jsonl.out, fb.redaction_marker) != null);
    var exp_lines = std.mem.tokenizeScalar(u8, exp_jsonl.out, '\n');
    const first_meta = try std.json.parseFromSliceLeaky(struct {
        type: Text,
        scope: Text,
        included_records: usize,
        truncated: bool,
        coverage_start_ms: ?i64,
        coverage_end_ms: ?i64,
    }, a, exp_lines.next().?, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("export_meta", first_meta.type);
    try t.expectEqualStrings("all", first_meta.scope);
    try t.expect(!first_meta.truncated and first_meta.included_records >= 4);
    try t.expect(first_meta.coverage_start_ms != null and first_meta.coverage_end_ms != null);

    const exp_md = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--all", "-f", "md" });
    try t.expectEqual(@as(u8, 0), exp_md.code);
    try t.expect(std.mem.startsWith(u8, exp_md.out, "# Feedback Export\n"));
    try t.expect(std.mem.find(u8, exp_md.out, try a.print("profile_hash=`{s}`", .{ep_show.profile_hash.?})) != null);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, exp_md.out, secret) == null);
    }
}

test "feedback export does not load the saved key and redacts the keys in the environment" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try testEnv(a, tmp.dir);
    const project = try tmp.dir.openDir(t.io, "proj", .{ .iterate = true });
    defer project.close(t.io);

    // A word of the note planted as the saved key: an export that loads the file would mask it.
    const planted = "planted-word";
    const secrets = [_]Text{ "wk-env-secret-135791", "aa-env-secret-246802", "sk-env-secret-975310" };
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "home/.config/hanu/config.json",
        .data = "{\"base_url\":\"https://gateway.test/v1\",\"worker_api_key_env\":\"TEAM_WORKER\",\"aa_api_key_env\":\"TEAM_AA\",\"api_key_env\":\"TEAM_KEY\"}",
    });
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "home/.config/hanu/credentials",
        .data = "{\"version\":1,\"providers\":{\"responses\":{\"api\":\"responses\",\"base\":\"https://gateway.test/v1\",\"key\":\"" ++ planted ++ "\"}}}",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    const live = try config.gateway(a, t.io, project, &env, &.{}, .run, true);
    try t.expectEqualStrings(planted, live.credential.key);

    {
        const root = try fb.openDataRoot(t.io, try Io.Dir.path.join(a, &.{ env.get("XDG_DATA_HOME").?, "hanu" }), true);
        defer root.close(t.io);
        _ = try fb.appendFeedback(t.allocator, t.io, root, fb.global_stem, .{
            .id = "fb-env-keys",
            .ts_ms = 1,
            .source = .human,
            .rating = .down,
            .note = try a.print("{s} {s} {s} {s}", .{ planted, secrets[0], secrets[1], secrets[2] }),
            .target = .{ .type = .host },
        });
    }
    for ([_]Text{ "TEAM_WORKER", "TEAM_AA" }, secrets[0..2]) |name, value| try env.put(name, value);
    // The gateway key is absent in the first round, when the saved one would be looked up.
    for ([_]usize{ 2, 3 }) |known| {
        if (known == 3) try env.put("TEAM_KEY", secrets[2]);
        for ([_]Text{ "jsonl", "md" }) |format| {
            const run = try runCli(a, project, &env, &.{ "hanu", "feedback", "export", "--all", "-f", format });
            try t.expectEqual(0, run.code);
            try t.expect(std.mem.find(u8, run.out, planted ++ " " ++ fb.redaction_marker) != null);
            for (secrets[0..known]) |secret| try t.expect(std.mem.find(u8, run.out, secret) == null);
        }
    }
}

test "feedback export redacts every configured header and key name, or refuses without the settings" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = try testEnv(a, tmp.dir);
    const project = try tmp.dir.openDir(t.io, "proj", .{ .iterate = true });
    defer project.close(t.io);

    // The selected provider replaces the flat header; the variables replace the names in the file.
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "home/.config/hanu/config.json",
        .data =
        \\{"base_url":"https://flat.test/v1","model":"team/m1","extra_headers":{"X-Flat":"flat-header-secret"},
        \\ "worker_api_key_env":"TEAM_WORKER","aa_api_key_env":"TEAM_AA","api_key_env":"FLAT_KEY","providers":{
        \\ "team":{"base_url":"https://team.test/v1","api_key_env":"TEAM_KEY","extra_headers":{"X-Team":"team-header-secret"}},
        \\ "other":{"base_url":"https://other.test/v1","api_key_env":"OTHER_KEY","extra_headers":{"X-Other":"other-header-secret"}}}}
        ,
    });
    const keys = [_]Text{ "TEAM_WORKER", "TEAM_AA", "FLAT_KEY", "TEAM_KEY", "OTHER_KEY", "NEW_WORKER", "NEW_AA", "NEW_KEY" };
    var secrets: std.ArrayList(Text) = .empty;
    try secrets.appendSlice(a, &.{ "flat-header-secret", "team-header-secret", "other-header-secret", "env-header-secret" });
    for (keys) |name| {
        const value = try a.print("value-of-{s}", .{name});
        try env.put(name, value);
        try secrets.append(a, value);
    }
    {
        const root = try fb.openDataRoot(t.io, try Io.Dir.path.join(a, &.{ env.get("XDG_DATA_HOME").?, "hanu" }), true);
        defer root.close(t.io);
        _ = try fb.appendFeedback(t.allocator, t.io, root, fb.global_stem, .{
            .id = "fb-configured",
            .ts_ms = 1,
            .source = .human,
            .rating = .down,
            .note = try std.mem.join(a, " ", secrets.items),
            .target = .{ .type = .host },
        });
    }
    const exported: []const Text = &.{ "hanu", "feedback", "export", "--all" };
    for ([_]bool{ false, true }) |replaced| {
        if (replaced) {
            try env.put("HANU_EXTRA_HEADERS", "{\"X-Env\":\"env-header-secret\"}");
            try env.put("HANU_WORKER_API_KEY_ENV", "NEW_WORKER");
            try env.put("HANU_AA_API_KEY_ENV", "NEW_AA");
            try env.put("HANU_API_KEY_ENV", "NEW_KEY");
        }
        const run = try runCli(a, project, &env, exported);
        try t.expectEqual(0, run.code);
        for (secrets.items) |secret| {
            // Before the variables are set, nothing names these as secret.
            if (!replaced and (std.mem.find(u8, secret, "NEW_") != null or std.mem.startsWith(u8, secret, "env-"))) continue;
            try t.expect(std.mem.find(u8, run.out, secret) == null);
        }
    }
    try env.put("HANU_TUI", "invalid");
    for ([_][]const Text{
        exported,
        &.{ "hanu", "feedback", "export", "--all", "--include-implicit" },
        &.{ "hanu", "feedback", "mine", "--all" },
        &.{ "hanu", "model", "memory", "rebuild", &@as([64]u8, @splat('a')) },
    }) |argv| try t.expectError(error.InvalidConfig, runCli(a, project, &env, argv));
}
