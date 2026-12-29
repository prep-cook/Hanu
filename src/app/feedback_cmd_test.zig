//! End-to-end feedback object commands through the normal CLI parser and runtime.

const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const objects = @import("objects.zig");
const fb = runtime.feedback;
const sig = runtime.signals;
const inv = runtime.inventory;
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const t = std.testing;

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

fn serveResponsesSequence(listener: *Io.net.Server, replies: []const Text) !void {
    for (replies) |sse| {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in_buf: [8192]u8 = undefined;
        var out_buf: [2048]u8 = undefined;
        var reader = stream.reader(t.io, &in_buf);
        var writer = stream.writer(t.io, &out_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        const body = try request.readerExpectNone(&.{}).allocRemaining(t.allocator, .limited(64 * 1024));
        defer t.allocator.free(body);
        try request.respond(sse, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
    }
}

fn sseAnswer(a: A, served_model: Text, fp: Text, text: Text) !Text {
    return std.fmt.allocPrint(
        a,
        "data: {{\"type\":\"response.completed\",\"response\":{{\"model\":\"{s}\",\"system_fingerprint\":\"{s}\",\"status\":\"completed\",\"output\":[{{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}],\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n",
        .{ served_model, fp, text },
    );
}

test "feedback CLI add, list, show, resolve, missing_evidence and redacted export end-to-end" {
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

    // Empty data root returns empty list and empty export with export_meta.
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

    // Create a session with no published task first -> feedback add without --node must fail.
    const sess_root = (try config.sessionRoot(a, t.io, proj_dir, &env)).?;
    const empty_sess_dir = try createSession(a, sess_root, "empty-sid");
    defer empty_sess_dir.close(t.io);
    const data_root = (try config.dataRoot(a, &env)).?;
    const pkey_buf = try config.projectKey(a, t.io, proj_dir);
    var empty_rt = try runtime.init(t.allocator, t.io, empty_sess_dir, &env, proj_path, .{
        .link = .{ .url = "http://127.0.0.1:1/v1/responses", .key = "" },
        .model = "gpt-5.4",
        .session_id = "empty-sid",
        .data_root = data_root,
        .project_key = &pkey_buf,
        .base_url = "http://127.0.0.1:1/v1",
        .run_purpose = .normal,
    }, false, .{});
    empty_rt.deinit();

    const no_task = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "empty-sid", "--rating", "down" });
    try t.expectEqual(@as(u8, 1), no_task.code);
    try t.expect(std.mem.find(u8, no_task.err, "no published task") != null);

    // Explicit --node 0 targets the session and allows --acceptance.
    const sess_fb = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "empty-sid", "--node", "0", "--rating", "up", "--acceptance", "accepted", "-f", "json" });
    try t.expectEqual(@as(u8, 0), sess_fb.code);
    const sess_obj = try std.json.parseFromSliceLeaky(struct { id: Text, target: Text, acceptance: Text }, a, sess_fb.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("session:empty-sid", sess_obj.target);
    try t.expectEqualStrings("accepted", sess_obj.acceptance);

    // Create a session with a real published task: user prompt (1), model_turn (2), tool_exec (3), model_turn (4).
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base_url = try a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    const http_url = try a.print("{s}/responses", .{base_url});

    const task_sess_dir = try createSession(a, sess_root, "task-sid");
    defer task_sess_dir.close(t.io);
    const replies = [_]Text{
        "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5.4-served\",\"system_fingerprint\":\"fp_cli_test_01\",\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_cli_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}],\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n",
        "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-5.4-served\",\"system_fingerprint\":\"fp_cli_test_01\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}],\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}}\n\n",
    };
    var peer = try t.io.concurrent(serveResponsesSequence, .{ &listener, &replies });
    defer _ = peer.cancel(t.io) catch {};
    var task_rt = try runtime.init(t.allocator, t.io, task_sess_dir, &env, proj_path, .{
        .link = .{ .url = http_url, .key = api_secret, .mode = .sse },
        .model = "gpt-5.4",
        .session_id = "task-sid",
        .private_env = &.{"SESSION_PRIV_VAR"},
        .data_root = data_root,
        .project_key = &pkey_buf,
        .base_url = base_url,
        .prompt_overlay = .{ .base_prompt_version = 1, .role = .agent },
        .run_purpose = .eval,
    }, false, .{});
    var task_open = true;
    defer if (task_open) task_rt.deinit();
    try task_rt.run(.human, "check build rules");
    try peer.await(t.io);

    const human_end = @backingInt(task_rt.session.meta.head);
    const extra = try task_rt.session.commit(try task_rt.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "follow up", .source = .steer } },
        .{ .model_turn = .{ .assistant_text = "another response" } },
    }, 1);
    const steer = try a.print("{d}", .{@backingInt(extra.head) - 1});
    const bad_steer = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "add", "task-sid", "--node", steer, "--rating", "up" });
    try t.expectEqual(@as(u8, 2), bad_steer.code);
    try t.expect(std.mem.find(u8, bad_steer.err, "InvalidTarget") != null);

    // Inspect nodes to locate model_turn and tool_exec IDs.
    const sv = try inv.peek(a, t.io, task_sess_dir);
    var model_nid: ?u64 = null;
    var tool_nid: ?u64 = null;
    for (sv.lineage) |step| {
        switch (step.node.kind) {
            .model_turn => if (model_nid == null) {
                model_nid = @backingInt(step.node.id);
            },
            .tool_exec => tool_nid = @backingInt(step.node.id),
            else => {},
        }
    }
    try t.expect(model_nid != null and tool_nid != null);

    // 1. Default feedback add without --node targets latest published episode, with secrets embedded in note.
    const leaky_note = "leaked " ++ api_secret ++ " " ++ hdr_secret ++ " SESSION_PRIV_VAR=" ++ priv_secret;
    const ep_add = try runCli(a, proj_dir, &env, &.{
        "hanu",         "feedback", "add",    "task-sid", "--rating", "down", "--kind", "prompt",
        "--acceptance", "rejected", "--note", leaky_note, "-f",       "json",
    });
    try t.expectEqual(@as(u8, 0), ep_add.code);
    const ep_obj = try std.json.parseFromSliceLeaky(struct { id: Text, saved: bool, binding: Text, target: Text }, a, ep_add.out, .{ .ignore_unknown_fields = true });
    try t.expect(ep_obj.saved);
    try t.expectEqualStrings("bound", ep_obj.binding);
    try t.expectEqualStrings(try a.print("episode:1..{d}", .{human_end}), ep_obj.target);

    // 2. --node on model_turn and tool_call reject --acceptance, succeed without it.
    const model_nid_str = try a.print("{d}", .{model_nid.?});
    const tool_nid_str = try a.print("{d}", .{tool_nid.?});
    const bad_acc_model = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "down", "--acceptance", "rejected",
    });
    try t.expectEqual(@as(u8, 2), bad_acc_model.code);
    try t.expect(std.mem.find(u8, bad_acc_model.err, "AcceptanceRequiresTaskTarget") != null);

    const model_add = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "up", "--kind", "model", "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), model_add.code);
    const model_obj = try std.json.parseFromSliceLeaky(struct { id: Text, target: Text }, a, model_add.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings(try a.print("model_turn:{d}", .{model_nid.?}), model_obj.target);

    const bad_acc_tool = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", tool_nid_str, "--rating", "down", "--acceptance", "accepted",
    });
    try t.expectEqual(@as(u8, 2), bad_acc_tool.code);
    try t.expect(std.mem.find(u8, bad_acc_tool.err, "AcceptanceRequiresTaskTarget") != null);

    const tool_add = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", tool_nid_str, "--rating", "down", "--kind", "hanu_bug", "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), tool_add.code);
    const tool_obj = try std.json.parseFromSliceLeaky(struct { id: Text, target: Text }, a, tool_add.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings(try a.print("tool_call:{d}", .{tool_nid.?}), tool_obj.target);

    // Nonexistent node ID fails clearly.
    const missing_node = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", "999", "--rating", "up",
    });
    try t.expectEqual(@as(u8, 1), missing_node.code);
    try t.expect(std.mem.find(u8, missing_node.err, "not found") != null);

    // 3. Record > 4 KiB (1024 control chars escape to 6 KiB JSON) rejected cleanly with RecordTooLarge.
    const ctrl_note: [1024]u8 = @splat(0x01);
    const too_large = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "task-sid", "--node", model_nid_str, "--rating", "note", "--note", &ctrl_note,
    });
    try t.expectEqual(@as(u8, 2), too_large.code);
    try t.expect(std.mem.find(u8, too_large.err, "RecordTooLarge") != null);

    // 4. Add an older _global record to test cross-stem show/resolve/list and --since filtering.
    {
        const dr = try fb.openDataRoot(t.io, data_root, true);
        defer dr.close(t.io);
        _ = try fb.appendFeedback(t.allocator, t.io, dr, fb.global_stem, .{
            .id = "fb-global-1",
            .ts_ms = Io.Clock.real.now(t.io).toMilliseconds() - 10 * 86400 * 1000,
            .rating = .note,
            .kind = .hanu_bug,
            .note = "global note",
            .target = .{ .type = .host },
            .binding = .bound,
        });
    }

    // 5. Show displays provenance from target node (model, route_key, served_model, system_fingerprint, run_purpose, route).
    const shown_ep = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id, "-f", "json" });
    try t.expectEqual(@as(u8, 0), shown_ep.code);
    const ShowJson = struct {
        id: Text,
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
        resolutions: []const struct { status: Text, proposal_id: ?Text = null, ref: ?Text = null, note: ?Text = null },
    };
    const ep_show = try std.json.parseFromSliceLeaky(ShowJson, a, shown_ep.out, .{ .ignore_unknown_fields = true });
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

    // Table formats render cleanly for both list and show.
    const table_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list" });
    try t.expectEqual(@as(u8, 0), table_list.code);
    try t.expect(std.mem.find(u8, table_list.out, ep_obj.id) != null);
    const table_show = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id });
    try t.expectEqual(@as(u8, 0), table_show.code);
    try t.expect(std.mem.find(u8, table_show.out, "fp_cli_test_01") != null);

    // Unknown FB_ID fails with exit 1 on show and resolve.
    const missing_show = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", "fb-does-not-exist" });
    try t.expectEqual(@as(u8, 1), missing_show.code);
    const missing_res = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "resolve", "fb-does-not-exist", "--status", "wontfix" });
    try t.expectEqual(@as(u8, 1), missing_res.code);

    // Show finds _global from any project AND finds proj record from `other` directory.
    const show_global = try runCli(a, other_dir, &env, &.{ "hanu", "feedback", "show", "fb-global-1", "-f", "json" });
    try t.expectEqual(@as(u8, 0), show_global.code);
    try t.expect(std.mem.find(u8, show_global.out, "\"project\":\"_global\"") != null);
    const show_cross = try runCli(a, other_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id, "-f", "json" });
    try t.expectEqual(@as(u8, 0), show_cross.code);
    try t.expect(std.mem.find(u8, show_cross.out, ep_obj.id) != null);

    // --since 1d filters out the 10-day-old _global record while keeping fresh ones.
    const recent_all = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "--all", "--since", "1d", "-f", "json" });
    try t.expectEqual(@as(u8, 0), recent_all.code);
    try t.expect(std.mem.find(u8, recent_all.out, "fb-global-1") == null);
    try t.expect(std.mem.find(u8, recent_all.out, ep_obj.id) != null);

    // Resolve works on _global record from another directory.
    const res_global = try runCli(a, other_dir, &env, &.{
        "hanu", "feedback", "resolve", "fb-global-1", "--status", "wontfix", "--note", "dup", "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), res_global.code);
    try t.expect(std.mem.find(u8, res_global.out, "\"project\":\"_global\"") != null);
    try t.expect(std.mem.find(u8, res_global.out, "\"open\":false") != null);

    // 6. Resolve transitions open -> closed -> open and preserves original record.
    const res1 = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "resolve", ep_obj.id, "--status", "promoted", "--proposal", "prop-1", "--ref", "commit-1", "--note", "shipped", "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), res1.code);
    try t.expect(std.mem.find(u8, res1.out, "\"open\":false") != null);

    const open_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "--open", "-f", "json" });
    try t.expectEqual(@as(u8, 0), open_list.code);
    try t.expect(std.mem.find(u8, open_list.out, ep_obj.id) == null);
    try t.expect(std.mem.find(u8, open_list.out, tool_obj.id) != null);

    const all_list = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "list", "--all", "-f", "json" });
    try t.expectEqual(@as(u8, 0), all_list.code);
    try t.expect(std.mem.find(u8, all_list.out, "fb-global-1") != null);
    try t.expect(std.mem.find(u8, all_list.out, ep_obj.id) != null);

    const res2 = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "resolve", ep_obj.id, "--status", "reverted", "--note", "regression", "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), res2.code);
    try t.expect(std.mem.find(u8, res2.out, "\"open\":true") != null);

    const shown_after = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id, "-f", "json" });
    const after_obj = try std.json.parseFromSliceLeaky(ShowJson, a, shown_after.out, .{ .ignore_unknown_fields = true });
    try t.expect(after_obj.open);
    try t.expectEqualStrings("reverted", after_obj.status.?);
    try t.expectEqual(@as(usize, 2), after_obj.resolutions.len);

    // 7. Export (JSONL and Markdown) redacts API key, extra_headers, and session private_env, and reports export_meta.
    const exp_jsonl = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--all", "-f", "jsonl" });
    try t.expectEqual(@as(u8, 0), exp_jsonl.code);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, exp_jsonl.out, secret) == null);
    }
    try t.expect(std.mem.find(u8, exp_jsonl.out, fb.redaction_marker) != null);
    var exp_lines = std.mem.tokenizeScalar(u8, exp_jsonl.out, '\n');
    const first_meta = try std.json.parseFromSliceLeaky(struct {
        type: Text,
        scope: Text,
        included_segments: usize,
        included_records: usize,
        truncated: bool,
        coverage_start_ms: ?i64,
        coverage_end_ms: ?i64,
        omitted_segments: usize,
        omitted_records: usize,
        skipped_corrupt: usize,
    }, a, exp_lines.next().?, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("export_meta", first_meta.type);
    try t.expectEqualStrings("all", first_meta.scope);
    try t.expect(!first_meta.truncated);
    try t.expect(first_meta.included_records >= 4);
    try t.expect(first_meta.coverage_start_ms != null and first_meta.coverage_end_ms != null);

    const exp_md = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--all", "-f", "md" });
    try t.expectEqual(@as(u8, 0), exp_md.code);
    try t.expect(std.mem.startsWith(u8, exp_md.out, "# Feedback Export\n"));
    try t.expect(std.mem.find(u8, exp_md.out, try a.print("profile_hash=`{s}`", .{ep_show.profile_hash.?})) != null);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, exp_md.out, secret) == null);
    }

    // 8. Deleting the session causes `show` to report `missing_evidence`.
    task_rt.deinit();
    task_open = false;
    const rm = try runCli(a, proj_dir, &env, &.{ "hanu", "session", "rm", "task-sid" });
    try t.expectEqual(@as(u8, 0), rm.code);

    const shown_missing = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "show", ep_obj.id, "-f", "json" });
    try t.expectEqual(@as(u8, 0), shown_missing.code);
    const missing_obj = try std.json.parseFromSliceLeaky(ShowJson, a, shown_missing.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("missing_evidence", missing_obj.binding);
}

test "feedback export redacts active saved credential without leaking credentials file" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);

    const saved_secret = "sk-saved-cred-secret-777";
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    var writes = config.files.Writes.initFill(null);
    writes.set(.credentials, try config.credentials.prepare(a, t.io, cfg.home, cfg.settings.providerName(), cfg.api, cfg.urls.base, saved_secret, null));
    var done: config.files.Completed = .empty;
    try config.files.publish(a, t.io, tmp.dir, writes, &done, null);

    const data_root = (try config.dataRoot(a, &env)).?;
    const dr = try fb.openDataRoot(t.io, data_root, true);
    defer dr.close(t.io);
    const pkey = try config.projectKey(a, t.io, tmp.dir);
    _ = try fb.appendFeedback(t.allocator, t.io, dr, &pkey, .{
        .id = "fb-saved-secret",
        .ts_ms = Io.Clock.real.now(t.io).toMilliseconds(),
        .rating = .down,
        .note = "oops pasted " ++ saved_secret ++ " here",
        .target = .{ .type = .host },
        .binding = .bound,
    });

    const exp = try runCli(a, tmp.dir, &env, &.{ "hanu", "feedback", "export" });
    try t.expectEqual(@as(u8, 0), exp.code);
    try t.expect(std.mem.find(u8, exp.out, saved_secret) == null);
    try t.expect(std.mem.find(u8, exp.out, fb.redaction_marker) != null);
}

test "feedback mine table/json, -c filtering, --model/--all/--since, and stderr notices" {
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
    const api_secret = "sk-mine-secret-123";
    try env.put("HANU_API_KEY", api_secret);

    // 1. Empty data root returns valid empty MineReport JSON and clean table.
    const empty_json = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine", "-f", "json" });
    try t.expectEqual(@as(u8, 0), empty_json.code);
    try t.expectEqualStrings("", empty_json.err);
    const empty_rep = try std.json.parseFromSliceLeaky(struct {
        v: u8,
        signal_algo_version: u32,
        truncated: bool,
        strata: []const std.json.Value,
    }, a, empty_json.out, .{ .ignore_unknown_fields = true });
    try t.expectEqual(@as(u8, 1), empty_rep.v);
    try t.expectEqual(@as(u32, 1), empty_rep.signal_algo_version);
    try t.expect(!empty_rep.truncated);
    try t.expectEqual(@as(usize, 0), empty_rep.strata.len);

    const empty_tbl = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine" });
    try t.expectEqual(@as(u8, 0), empty_tbl.code);
    try t.expectEqualStrings("", empty_tbl.err);
    try t.expect(std.mem.find(u8, empty_tbl.out, "MODEL") != null);

    // 2. Populate sessions in `proj` (A -> B -> A drift on gpt-5.4, eval run, gpt-5.4-mini run)
    //    and one session in `other`.
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base_url = try a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    const http_url = try a.print("{s}/responses", .{base_url});

    const replies = [_]Text{
        try sseAnswer(a, "gpt-5.4-srv", "fp-A", "turn 1"),
        try sseAnswer(a, "gpt-5.4-srv", "fp-B", "turn 2"),
        try sseAnswer(a, "gpt-5.4-srv", "fp-A", "turn 3"),
        try sseAnswer(a, "gpt-5.4-srv", "fp-eval", "eval turn"),
        try sseAnswer(a, "gpt-5.4-mini-srv", "fp-mini", "mini turn"),
        try sseAnswer(a, "gpt-5.4-srv", "fp-other", "other turn"),
    };
    var peer = try t.io.concurrent(serveResponsesSequence, .{ &listener, &replies });
    defer _ = peer.cancel(t.io) catch {};

    const data_root = (try config.dataRoot(a, &env)).?;
    const proj_sess_root = (try config.sessionRoot(a, t.io, proj_dir, &env)).?;
    const proj_pkey = try config.projectKey(a, t.io, proj_dir);
    const sessions = [_]struct {
        sid: Text,
        prompts: []const Text,
        model: Text = "gpt-5.4",
        eval: bool = false,
        other: bool = false,
    }{
        .{ .sid = "sid-drift", .prompts = &.{ "task one", "task two", "task three" } },
        .{ .sid = "sid-eval", .prompts = &.{"eval task"}, .eval = true },
        .{ .sid = "sid-mini", .prompts = &.{"mini task"}, .model = "gpt-5.4-mini" },
        .{ .sid = "sid-other", .prompts = &.{"other project task"}, .other = true },
    };
    for (sessions) |session| {
        const project = if (session.other) other_dir else proj_dir;
        const root = if (session.other) (try config.sessionRoot(a, t.io, project, &env)).? else proj_sess_root;
        const pkey = if (session.other) try config.projectKey(a, t.io, other_dir) else proj_pkey;
        const sdir = try createSession(a, root, session.sid);
        defer sdir.close(t.io);
        var rt = try runtime.init(t.allocator, t.io, sdir, &env, try project.realPathFileAlloc(t.io, ".", a), .{
            .link = .{ .url = http_url, .key = api_secret, .mode = .sse },
            .model = session.model,
            .session_id = session.sid,
            .data_root = data_root,
            .project_key = &pkey,
            .base_url = base_url,
            .run_purpose = if (session.eval) .eval else .normal,
        }, false, .{});
        defer rt.deinit();
        for (session.prompts) |prompt| try rt.run(.human, prompt);
    }
    try peer.await(t.io);

    // Inject a corrupt sibling session (corrupt meta.json) -> skipped_corrupt >= 1.
    {
        const bad_dir = try createSession(a, proj_sess_root, "sid-corrupt");
        defer bad_dir.close(t.io);
        try bad_dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = "{corrupt-json" });
        try bad_dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = "{}\n" });
    }
    // Inject a sibling session with an unpublished batch (copy sid-mini and roll back record_tip to 0).
    {
        const src_dir = try Io.Dir.openDirAbsolute(t.io, try Io.Dir.path.join(a, &.{ proj_sess_root, "sid-mini" }), .{});
        defer src_dir.close(t.io);
        const dst_dir = try createSession(a, proj_sess_root, "sid-unpub");
        defer dst_dir.close(t.io);
        const raw_j = try src_dir.readFileAlloc(t.io, "session.jsonl", a, .limited(1024 * 1024));
        const raw_m = try src_dir.readFileAlloc(t.io, "meta.json", a, .limited(64 * 1024));
        var meta_val = try std.json.parseFromSliceLeaky(std.json.Value, a, raw_m, .{});
        try meta_val.object.put(a, "record_tip", .{ .integer = 0 });
        try meta_val.object.put(a, "head", .{ .integer = 0 });
        const patched_meta = try std.json.Stringify.valueAlloc(a, meta_val, .{});
        try dst_dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = raw_j });
        try dst_dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = patched_meta });
    }

    // 3. `mine -f json` without `-c`: full versioned MineReport envelope.
    const full_json = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine", "-f", "json" });
    try t.expectEqual(@as(u8, 0), full_json.code);
    try t.expectEqualStrings("", full_json.err);
    const MineJson = struct {
        v: u8,
        signal_algo_version: u32,
        scope: Text,
        model_filter: ?Text,
        since_ms: ?i64,
        skipped_corrupt: usize,
        skipped_unpublished: usize,
        everyday: struct {
            outcome: struct { episodes: u64, verified_pass: u64, verified_unknown: u64 },
        },
        strata: []const struct {
            model: ?Text,
            run_purpose: Text,
            drift_hint: bool,
            outcome: struct { episodes: u64 },
        },
        excluded_strata: []const struct {
            run_purpose: Text,
            outcome: struct { episodes: u64 },
        },
        exclusions: struct { eval_episodes: usize },
        drift: []const struct {
            oscillation_detected: bool,
            drift_hint: bool,
            drift_hint_count: u8,
        },
    };
    const rep = try std.json.parseFromSliceLeaky(MineJson, a, full_json.out, .{ .ignore_unknown_fields = true });
    try t.expectEqual(@as(u8, 1), rep.v);
    try t.expectEqual(@as(u32, 1), rep.signal_algo_version);
    try t.expectEqualStrings(&proj_pkey, rep.scope);
    try t.expect(rep.skipped_corrupt >= 1);
    try t.expect(rep.skipped_unpublished >= 1);
    try t.expectEqual(@as(u64, 4), rep.everyday.outcome.episodes); // 3 gpt-5.4 + 1 gpt-5.4-mini; eval excluded
    try t.expectEqual(@as(u64, 0), rep.everyday.outcome.verified_pass);
    try t.expectEqual(@as(u64, 4), rep.everyday.outcome.verified_unknown);
    try t.expectEqual(@as(usize, 1), rep.exclusions.eval_episodes);
    try t.expectEqual(@as(usize, 1), rep.excluded_strata.len);
    try t.expectEqualStrings("eval", rep.excluded_strata[0].run_purpose);
    var saw_drift = false;
    for (rep.drift) |d| {
        if (d.drift_hint and d.oscillation_detected and d.drift_hint_count == 1) saw_drift = true;
    }
    try t.expect(saw_drift);

    // 4. `mine -f json -c ...`: filtered JSON rows via objects.emit.
    const cols_json = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "mine", "-f", "json", "-c", "model", "-c", "episodes", "-c", "drift_hint", "-c", "cost_microusd",
    });
    try t.expectEqual(@as(u8, 0), cols_json.code);
    const filtered_rows = try std.json.parseFromSliceLeaky(std.json.Value, a, cols_json.out, .{});
    try t.expect(filtered_rows == .array);
    try t.expectEqual(@as(usize, 2), filtered_rows.array.items.len);
    for (filtered_rows.array.items) |item| {
        try t.expect(item == .object);
        try t.expectEqual(@as(usize, 4), item.object.count());
        try t.expect(item.object.contains("model"));
        try t.expect(item.object.contains("episodes"));
        try t.expect(item.object.contains("drift_hint"));
        try t.expect(item.object.contains("cost_microusd"));
    }

    // 5. `mine` (default `-f table`): stratified table + concise stderr notices for corrupt, unpublished, exclusions, drift_hint.
    const tbl = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine" });
    try t.expectEqual(@as(u8, 0), tbl.code);
    try t.expect(std.mem.find(u8, tbl.out, "gpt-5.4") != null);
    try t.expect(std.mem.find(u8, tbl.out, "gpt-5.4-mini") != null);
    try t.expect(std.mem.find(u8, tbl.err, "corrupt") != null);
    try t.expect(std.mem.find(u8, tbl.err, "unpublished") != null);
    try t.expect(std.mem.find(u8, tbl.err, "eval=1") != null);
    try t.expect(std.mem.find(u8, tbl.err, "drift hint") != null);

    // 6. `--model` filters to gpt-5.4-mini only.
    const by_model = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine", "--model", "gpt-5.4-mini", "-f", "json" });
    try t.expectEqual(@as(u8, 0), by_model.code);
    const mini_rep = try std.json.parseFromSliceLeaky(MineJson, a, by_model.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("gpt-5.4-mini", mini_rep.model_filter.?);
    try t.expectEqual(@as(u64, 1), mini_rep.everyday.outcome.episodes);
    try t.expectEqual(@as(usize, 1), mini_rep.strata.len);
    try t.expectEqualStrings("gpt-5.4-mini", mini_rep.strata[0].model.?);

    // 7. `--all` includes both `proj` and `other` projects; `--since 1h` sets `since_ms`.
    const all_json = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine", "--all", "--since", "1h", "-f", "json" });
    try t.expectEqual(@as(u8, 0), all_json.code);
    const all_rep = try std.json.parseFromSliceLeaky(MineJson, a, all_json.out, .{ .ignore_unknown_fields = true });
    try t.expectEqualStrings("all", all_rep.scope);
    try t.expect(all_rep.since_ms != null);
    try t.expectEqual(@as(u64, 5), all_rep.everyday.outcome.episodes); // 4 in proj + 1 in other
    try t.expectEqual(@as(usize, 3), all_rep.strata.len); // gpt-5.4 in both projects, plus mini
}

test "feedback export --include-implicit jsonl/md with redaction and truncation metadata" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var env = try testEnv(a, tmp.dir);
    const proj_dir = try tmp.dir.openDir(t.io, "proj", .{ .iterate = true });
    defer proj_dir.close(t.io);
    const proj_path = try proj_dir.realPathFileAlloc(t.io, ".", a);

    const api_secret = "sk-bundle-api-secret-999";
    const hdr_secret = "hdr-bundle-secret-888";
    const priv_secret = "priv-bundle-secret-777";

    try tmp.dir.writeFile(t.io, .{
        .sub_path = "home/.config/hanu/config.json",
        .data = "{\"extra_headers\":{\"X-Audit\":\"" ++ hdr_secret ++ "\"},\"api_key_env\":\"BUNDLE_API_KEY\"}",
    });

    try env.put("BUNDLE_API_KEY", api_secret);
    try env.put("BUNDLE_PRIV_VAR", priv_secret);

    // 1. Empty data root with --include-implicit returns clean export_meta and Markdown.
    const empty_j = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--include-implicit" });
    try t.expectEqual(@as(u8, 0), empty_j.code);
    const BundleMetaJson = struct {
        v: u8,
        type: Text,
        include_implicit: bool,
        signal_algo_version: u32,
        scope: Text,
        included_segments: usize,
        included_records: usize,
        included_explicit_records: usize,
        included_implicit_records: usize,
        truncated: bool,
        coverage_start_ms: ?i64,
        coverage_end_ms: ?i64,
        omitted_segments: usize,
        omitted_records: usize,
        skipped_corrupt: usize,
        skipped_unpublished: usize,
    };
    const m0 = try std.json.parseFromSliceLeaky(BundleMetaJson, a, std.mem.trimEnd(u8, empty_j.out, "\n"), .{});
    try t.expectEqualStrings("export_meta", m0.type);
    try t.expect(m0.include_implicit);
    try t.expectEqual(@as(u32, 1), m0.signal_algo_version);
    try t.expectEqual(@as(usize, 0), m0.included_records);
    try t.expect(!m0.truncated);

    const empty_md = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--include-implicit", "-f", "md" });
    try t.expectEqual(@as(u8, 0), empty_md.code);
    try t.expect(std.mem.find(u8, empty_md.out, "- Include implicit: true\n") != null);

    // 2. Create one real session + explicit feedback carrying all three secrets.
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base_url = try a.print("http://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    const http_url = try a.print("{s}/responses", .{base_url});

    const replies = [_]Text{
        try sseAnswer(a, "gpt-5.4-srv", "fp-1", "done"),
    };
    var peer = try t.io.concurrent(serveResponsesSequence, .{ &listener, &replies });
    defer _ = peer.cancel(t.io) catch {};

    const data_root = (try config.dataRoot(a, &env)).?;
    const sess_root = (try config.sessionRoot(a, t.io, proj_dir, &env)).?;
    const pkey = try config.projectKey(a, t.io, proj_dir);
    const sdir = try createSession(a, sess_root, "sid-base");
    defer sdir.close(t.io);
    {
        var rt = try runtime.init(t.allocator, t.io, sdir, &env, proj_path, .{
            .link = .{ .url = http_url, .key = api_secret, .mode = .sse },
            .model = "gpt-5.4",
            .session_id = "sid-base",
            .private_env = &.{"BUNDLE_PRIV_VAR"},
            .data_root = data_root,
            .project_key = &pkey,
            .base_url = base_url,
            .run_purpose = .normal,
        }, false, .{});
        defer rt.deinit();
        try rt.run(.human, "run check");
    }
    try peer.await(t.io);

    const leaky_note = "leaked " ++ api_secret ++ " " ++ hdr_secret ++ " BUNDLE_PRIV_VAR=" ++ priv_secret;
    const added = try runCli(a, proj_dir, &env, &.{
        "hanu", "feedback", "add", "sid-base", "--rating", "down", "--note", leaky_note, "-f", "json",
    });
    try t.expectEqual(@as(u8, 0), added.code);

    // Phase 1 explicit-only export stays byte-clean without `include_implicit`.
    const explicit_only = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "-f", "jsonl" });
    try t.expectEqual(@as(u8, 0), explicit_only.code);
    try t.expect(std.mem.find(u8, explicit_only.out, "include_implicit") == null);

    // Phase 2 combined JSONL export includes explicit + implicit + drift and redacts all secrets.
    const bundle_j = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--include-implicit", "-f", "jsonl" });
    try t.expectEqual(@as(u8, 0), bundle_j.code);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, bundle_j.out, secret) == null);
    }
    try t.expect(std.mem.find(u8, bundle_j.out, fb.redaction_marker) != null);
    var lines = std.mem.tokenizeScalar(u8, bundle_j.out, '\n');
    const meta1 = try std.json.parseFromSliceLeaky(BundleMetaJson, a, lines.next().?, .{});
    try t.expect(meta1.include_implicit);
    try t.expectEqual(@as(u32, 1), meta1.signal_algo_version);
    try t.expectEqualStrings("project", meta1.scope);
    try t.expect(!meta1.truncated);
    try t.expectEqual(@as(usize, 1), meta1.included_explicit_records);
    try t.expectEqual(@as(usize, 2), meta1.included_implicit_records); // 1 episode + 1 drift_summary
    try t.expectEqual(@as(usize, 3), meta1.included_records);
    try t.expect(meta1.coverage_start_ms != null and meta1.coverage_end_ms != null);

    var saw_fb = false;
    var saw_ep = false;
    var saw_drift = false;
    while (lines.next()) |ln| {
        const val = try std.json.parseFromSliceLeaky(std.json.Value, a, ln, .{});
        if (val.object.get("payload")) |_| saw_fb = true;
        if (val.object.get("type")) |tv| {
            if (tv == .string and std.mem.eql(u8, tv.string, "episode")) saw_ep = true;
            if (tv == .string and std.mem.eql(u8, tv.string, "drift_summary")) saw_drift = true;
        }
    }
    try t.expect(saw_fb and saw_ep and saw_drift);

    // Phase 2 Markdown bundle export renders all sections and redacts all secrets.
    const bundle_md = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--include-implicit", "-f", "md" });
    try t.expectEqual(@as(u8, 0), bundle_md.code);
    try t.expect(std.mem.startsWith(u8, bundle_md.out, "# Feedback Export\n"));
    try t.expect(std.mem.find(u8, bundle_md.out, "## Records\n") != null);
    try t.expect(std.mem.find(u8, bundle_md.out, "## Implicit Episodes\n") != null);
    try t.expect(std.mem.find(u8, bundle_md.out, "## Fingerprint Drift\n") != null);
    for ([_]Text{ api_secret, hdr_secret, priv_secret }) |secret| {
        try t.expect(std.mem.find(u8, bundle_md.out, secret) == null);
    }

    // 3. Exceed the 200-segment cap -> verify truncation metadata on both `export --include-implicit` and `mine`.
    const base_j = try sdir.readFileAlloc(t.io, "session.jsonl", a, .limited(1024 * 1024));
    const base_m = try sdir.readFileAlloc(t.io, "meta.json", a, .limited(64 * 1024));
    for (0..202) |idx| {
        const sid_name = try a.print("sid-cap-{d:0>3}", .{idx});
        const copy_dir = try createSession(a, sess_root, sid_name);
        defer copy_dir.close(t.io);
        try copy_dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = base_j });
        try copy_dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = base_m });
    }

    const trunc_exp = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "export", "--include-implicit", "-f", "jsonl" });
    try t.expectEqual(@as(u8, 0), trunc_exp.code);
    try t.expect(std.mem.find(u8, trunc_exp.err, "truncated") != null);
    var trunc_lines = std.mem.tokenizeScalar(u8, trunc_exp.out, '\n');
    const trunc_meta = try std.json.parseFromSliceLeaky(BundleMetaJson, a, trunc_lines.next().?, .{});
    try t.expect(trunc_meta.truncated);
    try t.expectEqual(@as(usize, sig.max_segments), trunc_meta.included_segments);
    try t.expect(trunc_meta.omitted_segments >= 3);

    const trunc_mine = try runCli(a, proj_dir, &env, &.{ "hanu", "feedback", "mine" });
    try t.expectEqual(@as(u8, 0), trunc_mine.code);
    try t.expect(std.mem.find(u8, trunc_mine.err, "mine truncated") != null);
}
