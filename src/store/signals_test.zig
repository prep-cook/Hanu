//! Fixture tests for L1 `hanu_store.signals` (Phase 2 read-only episode mining,
//! fork deduplication, mixed-model stratification, legacy/corrupt handling,
//! lock-free reads, drift detection, and redacted combined bundle export).

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const ep = m.episode;
const uf = m.user_feedback;
const S = @import("session.zig");
const fb = S.feedback;
const sig = S.signals;
const fs = S.fs;
const journal = @import("journal.zig");

const proj_a = "1111111111111111111111111111111111111111111111111111111111111111".*;
const proj_b = "2222222222222222222222222222222222222222222222222222222222222222".*;

fn makeRoute(a: A, io: Io, data_root: Io.Dir, base_url: []const u8, wire_model: []const u8) ![64]u8 {
    const id: uf.RouteIdentity = .{
        .normalized_base_url = base_url,
        .api = "responses",
        .profile = null,
        .wire_model = wire_model,
    };
    const rk = try uf.routeKey(a, id);
    try fb.ensureRoute(t.allocator, io, data_root, id.descriptor(&rk));
    return rk;
}

fn rootNode(model: []const u8, key_names: []const []const u8) m.EventNode {
    return .{
        .id = .root,
        .parent_id = null,
        .ts_ms = 100,
        .kind = .{ .session_init = .{
            .initial_shell = .{ .cwd = "/workspace/p" },
            .base_env_hash = m.BlobHash.of("env"),
            .model = model,
            .prompt_hash = m.BlobHash.of("prompt"),
            .key_names = key_names,
        } },
    };
}

fn promptNode(id: u64, parent: u64, ts_ms: i64, text: []const u8) m.EventNode {
    return .{ .id = @fromBackingInt(id), .parent_id = @fromBackingInt(parent), .ts_ms = ts_ms, .kind = .{ .user_message = .{ .text = text, .source = .prompt } } };
}

fn steerNode(id: u64, parent: u64, ts_ms: i64, text: []const u8) m.EventNode {
    return .{ .id = @fromBackingInt(id), .parent_id = @fromBackingInt(parent), .ts_ms = ts_ms, .kind = .{ .user_message = .{ .text = text, .source = .steer } } };
}

fn shellReceiptNode(id: u64, parent: u64, ts_ms: i64, cmd: []const u8, exit_code: u8) m.EventNode {
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .user_message = .{ .text = "", .source = .prompt, .shell = .{ .call_id = "user-shell-1", .command = cmd, .exit_code = exit_code } } },
    };
}

const TurnSpec = struct {
    model: []const u8 = "openai/gpt-5.4",
    provider: ?[]const u8 = "openai",
    effort: ?m.Effort = .medium,
    status: @FieldType(m.ModelTurn, "status") = .completed,
    route_key: ?[]const u8 = null,
    prompt_hash: ?[]const u8 = null,
    profile_hash: ?[]const u8 = null,
    run_purpose: ?m.RunPurpose = .normal,
    served_model: ?[]const u8 = null,
    fingerprint: ?[]const u8 = null,
    input: u64 = 100,
    cached: u64 = 10,
    output: u64 = 40,
    cost_microusd: ?u64 = 500,
    cost_estimated: bool = false,
    elapsed_s: u64 = 2,
    tool_calls: []const m.Call = &.{},
};

fn modelTurnNode(id: u64, parent: u64, ts_ms: i64, spec: TurnSpec) m.EventNode {
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .model_turn = .{
            .model = spec.model,
            .provider = spec.provider,
            .effort = spec.effort,
            .assistant_text = "ok",
            .tool_calls = spec.tool_calls,
            .usage = .{
                .input = spec.input,
                .cached = spec.cached,
                .output = spec.output,
                .cost_microusd = spec.cost_microusd,
                .cost_estimated = spec.cost_estimated,
                .elapsed_s = spec.elapsed_s,
            },
            .status = spec.status,
            .route_key = spec.route_key,
            .effective_prompt_hash = spec.prompt_hash,
            .profile_hash = spec.profile_hash,
            .run_purpose = spec.run_purpose,
            .served_model = spec.served_model,
            .system_fingerprint = spec.fingerprint,
        } },
    };
}

fn toolExecNode(id: u64, parent: u64, ts_ms: i64, tool: m.ToolExec) m.EventNode {
    return .{ .id = @fromBackingInt(id), .parent_id = @fromBackingInt(parent), .ts_ms = ts_ms, .kind = .{ .tool_exec = tool } };
}

fn bgResultNode(
    id: u64,
    parent: u64,
    ts_ms: i64,
    task_id: []const u8,
    origin_head: u64,
    branch_ref: []const u8,
    status: @FieldType(m.BackgroundResult, "status"),
    exit_code: ?u8,
) m.EventNode {
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .background_result = .{
            .id = task_id,
            .origin_head = @fromBackingInt(origin_head),
            .branch_ref = branch_ref,
            .status = status,
            .exit_code = exit_code,
            .duration_ms = 200,
            .observed_bytes = 0,
            .saved_bytes = 0,
            .archive = null,
            .log_incomplete = false,
        } },
    };
}

const JournalBuilder = struct {
    a: A,
    buf: std.ArrayList(u8) = .empty,

    fn appendBatch(jb: *JournalBuilder, nodes: []const m.EventNode) !void {
        const h = try journal.digestOf(jb.a, nodes);
        const line = try std.json.Stringify.valueAlloc(jb.a, .{ .hash = &h.hex(), .nodes = nodes }, .{});
        try jb.buf.appendSlice(jb.a, line);
        try jb.buf.append(jb.a, '\n');
    }

    fn addEpisode(jb: *JournalBuilder, start: u64, parent: u64, ts_ms: i64, text: []const u8, spec: TurnSpec, end: bool) !void {
        try jb.appendBatch(&.{ promptNode(start, parent, ts_ms, text), modelTurnNode(start + 1, start, ts_ms, spec) });
        if (end) try jb.appendTurnEnd(start + 1, .human, .done);
    }

    fn appendTurnEnd(jb: *JournalBuilder, head: u64, origin: uf.TurnOrigin, stop_reason: m.StopReason) !void {
        const line = try journal.encodeTurnEnd(jb.a, .{ .head = @fromBackingInt(head), .origin = origin, .stop_reason = stop_reason });
        try jb.buf.appendSlice(jb.a, line);
        try jb.buf.append(jb.a, '\n');
    }

    fn appendTurnFiles(jb: *JournalBuilder, tf: m.TurnFiles) !void {
        const line = try journal.TurnFiles.encode(jb.a, tf);
        try jb.buf.appendSlice(jb.a, line);
        try jb.buf.append(jb.a, '\n');
    }

    fn appendRawLine(jb: *JournalBuilder, raw: []const u8) !void {
        try jb.buf.appendSlice(jb.a, raw);
        try jb.buf.append(jb.a, '\n');
    }

    fn appendRawTail(jb: *JournalBuilder, raw: []const u8) !void {
        try jb.buf.appendSlice(jb.a, raw);
    }
};

const MetaSpec = struct {
    head: u64,
    record_tip: ?u64 = null,
    unpublished: []const m.NodeId = &.{},
    fork_session: ?[]const u8 = null,
    private_env: []const []const u8 = &.{},
    intents: []const []const u8 = &.{},
    role: m.Role = .agent,
};

fn writeSessionOpen(a: A, data_root: Io.Dir, project_key: []const u8, sid: []const u8, journal_bytes: []const u8, spec: ?MetaSpec) !Io.Dir {
    const rel = try std.fmt.allocPrint(a, "sessions/{s}/{s}", .{ project_key, sid });
    const dir = try data_root.createDirPathOpen(t.io, rel, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    errdefer dir.close(t.io);
    try fs.atomic(t.io, dir, "session.jsonl", journal_bytes);
    if (spec) |ms| {
        const md: S.Meta = .{
            .role = ms.role,
            .env_hash_version = 2,
            .private_env = ms.private_env,
            .fork = if (ms.fork_session) |parent| .{ .session = parent } else null,
            .head = @fromBackingInt(ms.head),
            .branch = "main",
            .branches = &.{.{ .name = "main", .head = @fromBackingInt(ms.head) }},
            .epoch = .initial,
            .context_hash = m.BlobHash.of("ctx"),
            .intents = ms.intents,
            .record_tip = if (ms.record_tip) |tip| @fromBackingInt(tip) else @fromBackingInt(ms.head),
            .unpublished = ms.unpublished,
        };
        try fs.atomic(t.io, dir, "meta.json", try std.json.Stringify.valueAlloc(a, md, .{}));
    }
    return dir;
}

fn writeSessionFiles(a: A, data_root: Io.Dir, project_key: []const u8, sid: []const u8, journal_bytes: []const u8, spec: ?MetaSpec) !void {
    const dir = try writeSessionOpen(a, data_root, project_key, sid, journal_bytes, spec);
    dir.close(t.io);
}

fn setJournalMtimeMs(dir: Io.Dir, ms: i64) !void {
    const f = try dir.openFile(t.io, "session.jsonl", .{ .mode = .read_write });
    defer f.close(t.io);
    try f.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms) } });
}

fn findEpisode(eps: []const ep.Episode, sid: []const u8, start: u64, end: ?u64) !ep.Episode {
    for (eps) |e| {
        if (mem.eql(u8, e.id.session_id, sid) and e.id.start_node == start and (end == null or e.id.end_node == end.?)) return e;
    }
    return error.EpisodeNotFound;
}

fn appendFb(data_root: Io.Dir, stem: []const u8, rec: uf.FeedbackRecord) !void {
    _ = try fb.appendFeedback(t.allocator, t.io, data_root, stem, rec);
}

test "signals: branch fixture dedups shared pre-branch episode, marks off-lineage, and avoids mid-episode double counting" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const call1 = [_]m.Call{.{ .call_id = "c1", .args = .{ .command = "ls" } }};

    // Session 1: shared pre-branch episode (1..2), selected branch A (3..4), off-lineage branch B (5..6).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, 1000, "shared task", .{ .route_key = &rk, .input = 100, .output = 20, .cost_microusd = 300 }, true);
        try jb.addEpisode(3, 2, 2000, "branch A task", .{ .route_key = &rk, .input = 200, .output = 40, .cost_microusd = 600 }, true);
        try jb.addEpisode(5, 2, 3000, "branch B task", .{ .route_key = &rk, .input = 150, .output = 30, .cost_microusd = 450 }, true);
        try writeSessionFiles(a, tmp.dir, &proj_a, "sess-branch", jb.buf.items, .{ .head = 4, .record_tip = 6 });
    }

    // Session 2: mid-episode rewind sharing prefix (1..3): path A (1..4 selected), path B (1..5 off-lineage).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.appendBatch(&.{
            promptNode(1, 0, 4000, "mid-episode task"),
            modelTurnNode(2, 1, 4100, .{ .route_key = &rk, .input = 1000, .output = 100, .cost_microusd = 5000, .tool_calls = &call1 }),
            toolExecNode(3, 2, 4200, .{ .call_id = "c1", .command = "ls", .exit_code = 0 }),
        });
        try jb.appendBatch(&.{modelTurnNode(4, 3, 4300, .{ .route_key = &rk, .input = 300, .output = 50, .cost_microusd = 1000 })});
        try jb.appendTurnEnd(4, .human, .done);
        try jb.appendBatch(&.{modelTurnNode(5, 3, 4400, .{ .route_key = &rk, .input = 400, .output = 60, .cost_microusd = 1200 })});
        try jb.appendTurnEnd(5, .human, .done);
        try writeSessionFiles(a, tmp.dir, &proj_a, "sess-midbranch", jb.buf.items, .{ .head = 4, .record_tip = 5 });
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 2), rep.included_segments);
    try t.expectEqual(@as(usize, 0), rep.skipped_corrupt);
    try t.expectEqual(@as(usize, 5), rep.episodes.len);

    const shared = try findEpisode(rep.episodes, "sess-branch", 1, 2);
    try t.expect(!shared.derived.off_lineage and shared.derived.low_friction_episode);
    const sel_a = try findEpisode(rep.episodes, "sess-branch", 3, 4);
    try t.expect(!sel_a.derived.off_lineage and sel_a.derived.low_friction_episode);
    const off_b = try findEpisode(rep.episodes, "sess-branch", 5, 6);
    try t.expect(off_b.derived.off_lineage and !off_b.derived.low_friction_episode);

    const mid_sel = try findEpisode(rep.episodes, "sess-midbranch", 1, 4);
    try t.expect(!mid_sel.derived.off_lineage and mid_sel.responses.len == 2);
    try t.expect(!mid_sel.responses[0].shared_prefix and !mid_sel.responses[1].shared_prefix);
    const mid_off = try findEpisode(rep.episodes, "sess-midbranch", 1, 5);
    try t.expect(mid_off.derived.off_lineage and mid_off.responses.len == 2);
    try t.expect(mid_off.responses[0].shared_prefix and !mid_off.responses[1].shared_prefix);

    // Aggregate tokens/cost count shared prefix (node 2: 1000 in, 100 out, 5000 microusd) EXACTLY ONCE.
    try t.expectEqual(@as(u64, 5), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 2), rep.everyday.friction.off_lineage_episodes);
    try t.expectEqual(@as(u64, 6), rep.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 2150), rep.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 300), rep.everyday.cost.known_output_tokens);
    try t.expectEqual(@as(u64, 8550), rep.everyday.cost.known_cost_microusd);
    try t.expectEqual(@as(u64, 4), rep.everyday.cost.human_interventions);
}

test "signals: fork, 2-level fork, deleted-source fork, and cyclic fork metadata deduplicate via batch hash chain" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const b0 = [_]m.EventNode{rootNode("openai/gpt-5.4", &.{})};
    const b1 = [_]m.EventNode{ promptNode(1, 0, 1000, "ep1"), modelTurnNode(2, 1, 1100, .{ .route_key = &rk, .input = 100, .output = 10, .cost_microusd = 1000, .fingerprint = "fp-A" }) };
    const b2 = [_]m.EventNode{ promptNode(3, 2, 2000, "ep2"), modelTurnNode(4, 3, 2100, .{ .route_key = &rk, .input = 200, .output = 20, .cost_microusd = 2000, .fingerprint = "fp-B" }) };
    const b3 = [_]m.EventNode{ promptNode(5, 4, 3000, "ep3"), modelTurnNode(6, 5, 3100, .{ .route_key = &rk, .input = 300, .output = 30, .cost_microusd = 3000, .fingerprint = "fp-A" }) };

    // Name fork2 lexicographically BEFORE source to verify topological source-before-fork order.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        try jb.appendRawLine("{\"hash\":\"bad\",\"nodes\":[]}"); // unrelated corrupt tail still lets chain match fork
        try writeSessionFiles(a, tmp.dir, &proj_a, "z-source", jb.buf.items, .{ .head = 2 });
    }
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        try jb.appendBatch(&b2);
        try jb.appendTurnEnd(4, .human, .done);
        try writeSessionFiles(a, tmp.dir, &proj_a, "m-fork1", jb.buf.items, .{ .head = 4, .fork_session = "z-source" });
    }
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        try jb.appendBatch(&b2);
        try jb.appendTurnEnd(4, .human, .done);
        try jb.appendBatch(&b3);
        try jb.appendTurnEnd(6, .human, .done);
        try writeSessionFiles(a, tmp.dir, &proj_a, "a-fork2", jb.buf.items, .{ .head = 6, .fork_session = "m-fork1" });
    }

    // Part 1: all 3 present -> 3 episodes, 3 deduped fork episodes, and 3 deduplicated drift responses (A->B->A).
    const r1 = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), r1.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), r1.episodes.len);
    try t.expectEqual(@as(usize, 3), r1.exclusions.deduped_fork_episodes);
    try t.expectEqual(@as(u64, 3), r1.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 3), r1.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 600), r1.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 60), r1.everyday.cost.known_output_tokens);
    try t.expectEqual(@as(u64, 6000), r1.everyday.cost.known_cost_microusd);
    try t.expectEqual(@as(usize, 1), r1.drift.len);
    try t.expectEqual(@as(u64, 3), r1.drift[0].total_responses);
    try t.expect(r1.drift[0].oscillation_detected and r1.drift[0].drift_hint and r1.drift[0].drift_hint_count == 1 and r1.strata[0].drift_hint);

    // Part 2: delete z-source -> m-fork1 owns ep1+ep2 once, a-fork2 still dedups both and owns ep3 once.
    try tmp.dir.deleteTree(t.io, try std.fmt.allocPrint(a, "sessions/{s}/z-source", .{&proj_a}));
    const r2 = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 0), r2.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), r2.episodes.len);
    try t.expectEqual(@as(usize, 2), r2.exclusions.deduped_fork_episodes);
    try t.expectEqual(@as(u64, 3), r2.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 600), r2.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 6000), r2.everyday.cost.known_cost_microusd);

    // Part 3: cyclic fork metadata (cyc-a <-> cyc-b) terminates cleanly.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        try writeSessionFiles(a, tmp.dir, &proj_b, "cyc-a", jb.buf.items, .{ .head = 2, .fork_session = "cyc-b" });
        try writeSessionFiles(a, tmp.dir, &proj_b, "cyc-b", jb.buf.items, .{ .head = 2, .fork_session = "cyc-a" });
    }
    const r_cyc = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_b } });
    try t.expectEqual(@as(usize, 1), r_cyc.episodes.len);
    try t.expectEqual(@as(usize, 1), r_cyc.exclusions.deduped_fork_episodes);
}

test "signals: mixed-model fixture splits per-response spend, isolates mixed outcome, and honors --model filters" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk_a = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "wire-model-a");
    const rk_b = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "wire-model-b");
    const call1 = [_]m.Call{.{ .call_id = "c1", .args = .{ .command = "echo hi" } }};

    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("prov/model-a", &.{})});
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "mixed task"),
            modelTurnNode(2, 1, 1100, .{ .model = "prov/model-a", .route_key = &rk_a, .input = 100, .output = 50, .cost_microusd = 1000, .tool_calls = &call1, .fingerprint = "fp-a1" }),
            toolExecNode(3, 2, 1200, .{ .call_id = "c1", .command = "echo hi", .exit_code = 0 }),
        });
        try jb.appendBatch(&.{modelTurnNode(4, 3, 1300, .{ .model = "prov/model-b", .route_key = &rk_b, .input = 200, .output = 80, .cost_microusd = 2000, .fingerprint = "fp-b1" })});
        try jb.appendTurnEnd(4, .human, .done);
        try writeSessionFiles(a, tmp.dir, &proj_a, "sid-mixed", jb.buf.items, .{ .head = 4 });
    }

    try appendFb(tmp.dir, &proj_a, .{
        .id = "fb-mixed-acc",
        .ts_ms = 1400,
        .rating = .up,
        .acceptance = .accepted,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-mixed", .start_node = 1, .end_node = 4 },
        .binding = .bound,
    });

    // Unfiltered mine: 3 strata sorted deterministically (non-mixed desc cost: model-b, model-a; then mixed).
    const all = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), all.episodes.len);
    try t.expect(all.episodes[0].mixed_models and all.episodes[0].model == null and all.episodes[0].route_key == null);
    try t.expectEqual(ep.AcceptanceState.accepted, all.episodes[0].outcome.acceptance);
    try t.expectEqual(ep.Verification.unknown, all.episodes[0].outcome.verification);

    try t.expectEqual(@as(usize, 3), all.strata.len);
    const row_b, const row_a, const row_mixed = all.strata[0..3].*;
    try t.expect(!row_b.mixed_models and mem.eql(u8, row_b.route_key.?, &rk_b));
    try t.expectEqual(@as(u64, 0), row_b.outcome.episodes);
    try t.expectEqual(@as(u64, 1), row_b.cost.responses_total);
    try t.expectEqual(@as(u64, 200), row_b.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 2000), row_b.cost.known_cost_microusd);

    try t.expect(!row_a.mixed_models and mem.eql(u8, row_a.route_key.?, &rk_a));
    try t.expectEqual(@as(u64, 0), row_a.outcome.episodes);
    try t.expectEqual(@as(u64, 1), row_a.cost.responses_total);
    try t.expectEqual(@as(u64, 100), row_a.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 1000), row_a.cost.known_cost_microusd);

    try t.expect(row_mixed.mixed_models and mem.eql(u8, row_mixed.route_key.?, "mixed") and mem.eql(u8, row_mixed.model.?, "mixed"));
    try t.expectEqual(@as(u64, 1), row_mixed.outcome.episodes);
    try t.expectEqual(@as(u64, 1), row_mixed.outcome.accepted);
    try t.expectEqual(@as(u64, 0), row_mixed.cost.responses_total);
    try t.expectEqual(@as(u64, 0), row_mixed.cost.known_cost_microusd);

    // Filter by requested model, wire_model (via route.json), and 64-hex route_key:
    // excludes mixed outcome while keeping Model B's per-response spend.
    for ([_][]const u8{ "prov/model-b", "wire-model-b", &rk_b }) |filter| {
        const filtered = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .model = filter });
        try t.expectEqual(@as(usize, 0), filtered.episodes.len);
        try t.expectEqual(@as(usize, 1), filtered.exclusions.mixed_model_episodes_excluded);
        try t.expectEqual(@as(u64, 0), filtered.everyday.outcome.episodes);
        try t.expectEqual(@as(u64, 0), filtered.everyday.outcome.accepted);
        try t.expectEqual(@as(u64, 1), filtered.everyday.cost.responses_total);
        try t.expectEqual(@as(u64, 200), filtered.everyday.cost.known_input_tokens);
        try t.expectEqual(@as(u64, 2000), filtered.everyday.cost.known_cost_microusd);
        try t.expectEqual(@as(usize, 1), filtered.strata.len);
        try t.expect(!filtered.strata[0].mixed_models and filtered.strata[0].outcome.episodes == 0);
        try t.expectEqual(@as(u64, 2000), filtered.strata[0].cost.known_cost_microusd);
    }
}

test "signals: mixed-purpose spend stays excluded including normal and legacy responses" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var jb: JournalBuilder = .{ .a = a };
    try jb.appendBatch(&.{rootNode("m", &.{})});
    try jb.appendBatch(&.{ promptNode(1, 0, 100, "p"), modelTurnNode(2, 1, 200, .{ .cost_microusd = 10 }) });
    try jb.appendBatch(&.{modelTurnNode(3, 2, 300, .{ .run_purpose = null, .cost_microusd = 20 })});
    try jb.appendBatch(&.{modelTurnNode(4, 3, 400, .{ .run_purpose = .eval, .cost_microusd = 30 })});
    try jb.appendTurnEnd(4, .human, .done);
    try writeSessionFiles(a, tmp.dir, &proj_a, "mixed-purpose", jb.buf.items, .{ .head = 4 });

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .all });
    try t.expectEqual(0, rep.strata.len);
    try t.expectEqual(0, rep.everyday.cost.responses_total);
    try t.expectEqual(2, rep.excluded_strata.len);
    const normal, const eval = rep.excluded_strata[0..2].*;
    try t.expectEqual(ep.EpisodePurpose.normal, normal.run_purpose);
    try t.expectEqual(10, normal.cost.known_cost_microusd);
    try t.expectEqual(@as(?u64, null), normal.cost.duration_wall_ms);
    try t.expectEqual(ep.EpisodePurpose.eval, eval.run_purpose);
    try t.expectEqual(50, eval.cost.known_cost_microusd);
    try t.expectEqual(@as(?u64, 300), eval.cost.duration_wall_ms);
}

test "signals: missing annotations, legacy turns, turn_files coverage, and retained handoff host reports" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

    // Session 1 (legacy): no turn_end/run_purpose/route_key; partial turn_files on ep1; incomplete turn + live intents on ep2.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("legacy-model", &.{})});
        try jb.addEpisode(1, 0, 1000, "legacy first", .{ .model = "legacy-model", .route_key = null, .run_purpose = null, .cost_microusd = null }, false);
        try jb.appendTurnFiles(.{ .head = @fromBackingInt(2), .state = .ok, .truncated = true, .files = &.{.{ .path = "a.zig", .status = .M }} });
        try jb.addEpisode(3, 2, 2000, "legacy second", .{ .model = "legacy-model", .route_key = null, .run_purpose = null, .status = .incomplete }, false);
        try writeSessionFiles(a, tmp.dir, &proj_a, "sess-legacy", jb.buf.items, .{ .head = 4, .intents = &.{"call-live-intent"} });
    }

    // Session 2 (retained host reports): stream_dropped_after_tool + complete turn_files; handoff effects_unknown (ignoring corrupt/other/symlink).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, 3000, "drop after tool", .{ .route_key = &rk, .status = .incomplete, .fingerprint = "fp-1" }, false);
        try jb.appendTurnFiles(.{
            .head = @fromBackingInt(2),
            .state = .ok,
            .truncated = false,
            .files = &.{ .{ .path = "a.zig", .status = .M }, .{ .path = "b.zig", .status = .A } },
        });
        try jb.appendTurnEnd(2, .human, .stream_dropped_after_tool);
        try jb.addEpisode(3, 2, 4000, "handoff effects unknown", .{ .route_key = &rk }, false);
        try jb.appendTurnEnd(4, .human, .@"error");

        const dir = try writeSessionOpen(a, tmp.dir, &proj_a, "sess-reports", jb.buf.items, .{ .head = 4 });
        defer dir.close(t.io);
        const hdir = try dir.createDirPathOpen(t.io, "handoff", .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer hdir.close(t.io);
        try fs.atomic(t.io, hdir, "run1-t2.json", "{\"schema\":1,\"session_id\":\"sess-reports\",\"start_head\":2,\"head\":4,\"stop_reason\":\"error\",\"effects_unknown\":true}");
        try fs.atomic(t.io, hdir, "corrupt.json", "{not valid json");
        try fs.atomic(t.io, hdir, "other.json", "{\"schema\":1,\"session_id\":\"other-sid\",\"start_head\":0,\"head\":2,\"stop_reason\":\"stream_dropped_after_tool\",\"effects_unknown\":true}");
        try hdir.symLink(t.io, "run1-t2.json", "link.json", .{});
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 0), rep.skipped_corrupt);
    try t.expectEqual(@as(usize, 4), rep.episodes.len);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.missing_turn_end_episodes);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.unknown_run_purpose_episodes);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.missing_route_key_turns);
    try t.expectEqual(@as(usize, 1), rep.legacy_coverage.partial_turn_files_episodes);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.missing_turn_files_episodes);
    try t.expectEqual(@as(u64, 2), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(usize, 2), rep.strata.len);
    try t.expectEqual(ep.EpisodePurpose.normal, rep.strata[0].run_purpose);
    try t.expectEqual(ep.EpisodePurpose.unknown, rep.strata[1].run_purpose);

    const leg1 = try findEpisode(rep.episodes, "sess-legacy", 1, null);
    try t.expect(leg1.boundary == .inferred and leg1.id.cutoff == null and leg1.friction.turn_files_state == .partial and leg1.friction.changed_files_count == null and !leg1.derived.low_friction_episode);

    const leg2 = try findEpisode(rep.episodes, "sess-legacy", 3, null);
    try t.expect(leg2.boundary == .open and leg2.id.cutoff != null and leg2.id.cutoff.?.head == 4);
    try t.expect(leg2.friction.turn_files_state == .missing and leg2.friction.changed_files_count == null);
    try t.expect(!leg2.friction.stream_dropped_after_tool and !leg2.friction.effects_unknown_reported);
    try t.expect(leg2.responses[0].input_tokens == null and leg2.responses[0].cost_microusd == null and leg2.cost.completeTokens() == null and leg2.cost.completeCostMicrousd() == null);

    const rep1 = try findEpisode(rep.episodes, "sess-reports", 1, null);
    try t.expect(rep1.friction.stream_dropped_after_tool and !rep1.friction.effects_unknown_reported);
    try t.expectEqual(ep.TurnFilesCoverage.complete, rep1.friction.turn_files_state);
    try t.expectEqual(@as(?u32, 2), rep1.friction.changed_files_count);

    const rep2 = try findEpisode(rep.episodes, "sess-reports", 3, null);
    try t.expect(!rep2.friction.stream_dropped_after_tool and rep2.friction.effects_unknown_reported);
}

test "signals: corrupt meta, corrupt interior line, corrupt turn_end, torn EOF tail, and unpublished batches" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

    // 1. Corrupt meta.json -> skipped_corrupt += 1
    {
        const d = try tmp.dir.createDirPathOpen(t.io, try std.fmt.allocPrint(a, "sessions/{s}/bad-meta", .{&proj_a}), .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer d.close(t.io);
        try fs.atomic(t.io, d, "session.jsonl", "{\"hash\":\"x\",\"nodes\":[]}\n");
        try fs.atomic(t.io, d, "meta.json", "{corrupt");
    }

    // 2. Missing session_init -> skipped_corrupt += 1
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{promptNode(1, 0, 1000, "no root")});
        try writeSessionFiles(a, tmp.dir, &proj_a, "no-root", jb.buf.items, .{ .head = 1 });
    }

    // 3. Valid prefix + corrupt turn_end + corrupt interior batch + dependent batch + valid sibling + unpublished hole + past tip + torn tail.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, 1000, "valid prefix", .{ .route_key = &rk }, false);
        try jb.appendRawLine("{\"hash\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"nodes\":[],\"turn_end\":{\"head\":2,\"origin\":\"human\",\"stop_reason\":\"done\"}}");

        const bad_nodes = [_]m.EventNode{ promptNode(3, 2, 2000, "corrupt batch"), modelTurnNode(4, 3, 2100, .{ .route_key = &rk }) };
        try jb.appendRawLine(try std.json.Stringify.valueAlloc(a, .{
            .hash = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
            .nodes = &bad_nodes,
        }, .{}));
        try jb.addEpisode(5, 4, 2500, "depends on corrupt", .{ .route_key = &rk }, false);
        try jb.addEpisode(7, 2, 3000, "valid sibling", .{ .route_key = &rk }, true);
        try jb.addEpisode(9, 8, 3500, "unpublished hole", .{ .route_key = &rk }, false);
        try jb.addEpisode(11, 8, 4000, "past tip", .{ .route_key = &rk }, false);
        try jb.appendRawTail("{\"hash\":\"partial_torn_tail");

        try writeSessionFiles(a, tmp.dir, &proj_a, "mixed-health", jb.buf.items, .{
            .head = 8,
            .record_tip = 10,
            .unpublished = &.{@fromBackingInt(10)},
        });
    }

    // 4. Clean sibling session still mined.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, 5000, "clean sibling", .{ .route_key = &rk }, true);
        try writeSessionFiles(a, tmp.dir, &proj_a, "clean-sibling", jb.buf.items, .{ .head = 2 });
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 4), rep.skipped_corrupt);
    try t.expectEqual(@as(usize, 2), rep.skipped_unpublished);
    try t.expectEqual(@as(usize, 2), rep.included_segments);
    try t.expectEqual(@as(usize, 3), rep.episodes.len);
    try t.expectEqual(ep.Boundary.inferred, (try findEpisode(rep.episodes, "mixed-health", 1, 2)).boundary);
    try t.expectEqual(ep.Boundary.recorded, (try findEpisode(rep.episodes, "mixed-health", 7, 8)).boundary);
    try t.expectEqual(ep.Boundary.recorded, (try findEpisode(rep.episodes, "clean-sibling", 1, 2)).boundary);
}

test "signals: bundle reads each feedback log once and counts corruption once" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "feedback", .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    defer dir.close(t.io);
    const line = try uf.Envelope.encode(a, .{ .feedback = .{ .id = "fb-only", .ts_ms = 42, .rating = .up, .target = .{ .type = .host } } });
    try fs.atomic(t.io, dir, "_global.jsonl", try a.print("corrupt\n{s}\ntorn", .{line}));

    // With no sessions or routes, the only regular file is the feedback log.
    const Probe = struct {
        threaded: Io.Threaded,
        starts: usize = 0,

        fn read(ctx: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
            const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx));
            const self: *@This() = @fieldParentPtr("threaded", threaded);
            if (offset == 0) self.starts += 1;
            return file.readPositional(t.io, data, offset);
        }
    };
    var probe: Probe = .{ .threaded = .init(t.allocator, .{}) };
    defer probe.threaded.deinit();
    var io = probe.threaded.io();
    var ops = io.vtable.*;
    ops.fileReadPositional = Probe.read;
    io.vtable = &ops;
    const bundle = try sig.exportBundle(t.allocator, a, io, tmp.dir, .{ .scope = .all });
    try t.expectEqual(1, probe.starts);
    try t.expectEqual(1, bundle.skipped_corrupt);
    try t.expectEqual(1, bundle.explicit_records.len);
    try t.expectEqualStrings("fb-only", bundle.explicit_records[0].payload.id());
}

test "signals: lock-free mine and exportBundle succeed while live Store.create holds exclusive session.jsonl lock" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const sdir = try tmp.dir.createDirPathOpen(t.io, try std.fmt.allocPrint(a, "sessions/{s}/live-locked", .{&proj_a}), .{
        .open_options = .{ .iterate = true },
        .permissions = .fromMode(0o700),
    });
    defer sdir.close(t.io);

    var live = try S.create(t.allocator, t.io, sdir, .{}, rootNode("openai/gpt-5.4", &.{}).kind.session_init, .agent);
    defer live.close();
    const c = try live.commit(try live.begin(a, .human), &.{
        .{ .user_message = .{ .text = "live prompt" } },
        .{ .model_turn = .{
            .model = "openai/gpt-5.4",
            .effort = .high,
            .assistant_text = "live answer",
            .route_key = &rk,
            .run_purpose = .normal,
            .usage = .{ .input = 50, .output = 25, .cost_microusd = 250, .elapsed_s = 1 },
        } },
    }, 1000);
    try live.appendTurnEnd(.{ .head = c.head, .origin = .human, .stop_reason = .done });
    try t.expect(try S.inventory.running(t.io, sdir));

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), rep.included_segments);
    try t.expectEqual(@as(usize, 1), rep.episodes.len);
    try t.expectEqual(@as(u64, 250), rep.everyday.cost.known_cost_microusd);

    const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), bundle.included_segments);
    try t.expectEqual(@as(usize, 1), bundle.episodes.len);
    try t.expectEqual(@as(usize, 1), bundle.drift.len);
    try t.expect(!bundle.truncated);
}

test "signals: shell receipts, background_result origin attribution, auto origin, eval/rsi exclusion, and feedback join" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const call1 = [_]m.Call{.{ .call_id = "c-bg", .args = .{ .command = "hanu task watch sleep 1" } }};
    const branch_hash = m.BlobHash.of("main").hex();

    // Session 1: shell receipts, Ep1 (2..4 inferred before `!` at 5), Ep2 (6..7 recorded),
    // bg_result attributed to Ep1 (origin 4) + orphan bg_result (origin 0), auto turn (10), unknown-origin turn (11).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.appendBatch(&.{shellReceiptNode(1, 0, 900, "false", 1)});
        try jb.appendBatch(&.{
            promptNode(2, 1, 1000, "spawn bg"),
            modelTurnNode(3, 2, 1100, .{ .route_key = &rk, .tool_calls = &call1 }),
            toolExecNode(4, 3, 1200, .{ .call_id = "c-bg", .command = "hanu task watch sleep 1", .exit_code = 0 }),
        });
        try jb.appendBatch(&.{
            shellReceiptNode(5, 4, 1900, "bad-user-cmd", 2),
            promptNode(6, 5, 2000, "second task"),
            modelTurnNode(7, 6, 2100, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(7, .human, .done);
        try jb.appendBatch(&.{
            bgResultNode(8, 7, 2500, "bg-1-1-1", 4, &branch_hash, .timeout, null),
            bgResultNode(9, 8, 2600, "bg-1-1-2", 0, &branch_hash, .exited, 0),
        });
        try jb.appendBatch(&.{modelTurnNode(10, 9, 3000, .{ .route_key = &rk })});
        try jb.appendTurnEnd(10, .auto, .done);
        try jb.appendBatch(&.{modelTurnNode(11, 10, 3500, .{ .route_key = &rk })});

        const dir = try writeSessionOpen(a, tmp.dir, &proj_a, "sess-bounds", jb.buf.items, .{ .head = 11, .role = .advisor });
        defer dir.close(t.io);
        // resolvePublishedTarget skips shell receipts, background results, and auto/unknown turns.
        const snap = try S.inventory.peek(a, t.io, dir);
        try t.expectEqual(@as(?u64, 4), (try fb.resolvePublishedTarget(a, &snap, &proj_a, "sess-bounds", 2)).end_node);
        try t.expectEqual(@as(?u64, 7), (try fb.resolvePublishedTarget(a, &snap, &proj_a, "sess-bounds", null)).end_node);
    }

    // Eval and RSI sessions stay excluded from everyday, default strata, and drift.
    for ([_]struct { sid: []const u8, purpose: m.RunPurpose, fp: []const u8, ts: i64 }{
        .{ .sid = "sess-eval", .purpose = .eval, .fp = "fp-eval-must-not-drift", .ts = 4000 },
        .{ .sid = "sess-rsi", .purpose = .rsi, .fp = "fp-rsi-must-not-drift", .ts = 4500 },
    }) |s| {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, s.ts, s.sid, .{ .route_key = &rk, .run_purpose = s.purpose, .fingerprint = s.fp }, true);
        try writeSessionFiles(a, tmp.dir, &proj_a, s.sid, jb.buf.items, .{ .head = 2 });
    }

    // 1 episode feedback + 1 child tool feedback + unbound/pending/missing_evidence exclusions.
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-acc-1", .ts_ms = 2200, .rating = .up, .acceptance = .accepted, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .start_node = 6, .end_node = 7 } });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-child-tool", .ts_ms = 2400, .rating = .down, .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sess-bounds", .node_id = 4, .call_id = "c-bg" } });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-unbound", .ts_ms = 2500, .rating = .down, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .run_id = "r1", .turn_seq = 1 }, .binding = .unbound });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-pending", .ts_ms = 2600, .rating = .note, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .run_id = "r1", .turn_seq = 2 }, .binding = .pending });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-missing", .ts_ms = 2700, .rating = .down, .target = .{ .type = .session, .project_key = &proj_a, .session_id = "deleted-sid" } });

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(u64, 2), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.accepted);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.acceptance_unknown);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.ratings.up);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.ratings.child_down);
    try t.expectEqual(@as(u64, 0), rep.everyday.friction.failed_tools); // failed `!` receipts never count as model failed_tools
    try t.expectEqual(@as(u64, 1), rep.everyday.friction.bg_timed_out);
    try t.expectEqual(@as(u64, 1), rep.everyday.friction.background_spawned);

    try t.expectEqual(@as(usize, 1), rep.exclusions.eval_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.rsi_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.auto_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.unknown_origin_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.ambiguous_nodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.unbound_feedback);
    try t.expectEqual(@as(usize, 1), rep.exclusions.pending_feedback);
    try t.expectEqual(@as(usize, 1), rep.exclusions.missing_evidence_feedback);
    try t.expectEqual(@as(usize, 2), rep.excluded_strata.len);

    // Drift excludes eval/rsi fingerprints.
    try t.expectEqual(@as(usize, 1), rep.drift.len);
    try t.expectEqual(@as(u64, 2), rep.drift[0].total_responses);
    try t.expectEqual(@as(u64, 0), rep.drift[0].observed_fingerprint_count);
    try t.expect(!rep.drift[0].drift_hint);

    const ep1 = try findEpisode(rep.episodes, "sess-bounds", 2, 4);
    try t.expect(ep1.boundary == .inferred and ep1.friction.bg_timed_out == 1 and ep1.friction.failed_tools == 0 and ep1.outcome.ratings.child_down == 1);
    const ep2 = try findEpisode(rep.episodes, "sess-bounds", 6, 7);
    try t.expect(ep2.friction.bg_timed_out == 0 and ep2.friction.failed_tools == 0 and ep2.outcome.acceptance == .accepted);
    const ep_auto = try findEpisode(rep.episodes, "sess-bounds", 10, null);
    try t.expect(ep_auto.origin == .auto and ep_auto.cost.human_interventions == 0 and !ep_auto.derived.low_friction_episode);
    const ep_unk = try findEpisode(rep.episodes, "sess-bounds", 11, null);
    try t.expect(ep_unk.origin == .unknown and ep_unk.boundary == .open);
}

test "signals: mine, exportBundle and exportExplicit redact secrets, pseudonymize IDs across views, and never touch blobs or credentials" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const api_secret = "sk-bundle-secret-99999";
    const other_secret = "sk-other-secret-55555";
    const worker_secret = "wk-bundle-secret-88888";
    const hdr_secret = "hdr-bundle-secret-77777";
    const priv_val = "priv-env-secret-66666";
    const sid = "sess-" ++ api_secret;
    const fb_id = "fb-" ++ api_secret;
    const profile = m.BlobHash.of("example overlay").hex();
    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/" ++ hdr_secret, "wire-" ++ api_secret);

    var jb: JournalBuilder = .{ .a = a };
    try jb.appendBatch(&.{rootNode("model-" ++ api_secret, &.{"OPENAI_KEY_NAME"})});
    try jb.addEpisode(1, 0, 1000, "check secrets", .{
        .model = "model-OPENAI_KEY_NAME=" ++ priv_val,
        .route_key = &rk,
        .profile_hash = &profile,
        .served_model = "served-" ++ worker_secret,
        .fingerprint = "fp-" ++ hdr_secret,
    }, true);
    const sdir = try writeSessionOpen(a, tmp.dir, &proj_a, sid, jb.buf.items, .{ .head = 2, .private_env = &.{"SESSION_PRIV_KEY"} });
    defer sdir.close(t.io);

    // Unreadable blobs/ (000) and canary credentials file prove neither is ever opened.
    const blobs = try sdir.createDirPathOpen(t.io, "blobs", .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    try fs.atomic(t.io, blobs, "canary", "CANARY_BLOB_DO_NOT_OPEN");
    blobs.close(t.io);
    try sdir.setFilePermissions(t.io, "blobs", .fromMode(0o000), .{});
    defer sdir.setFilePermissions(t.io, "blobs", .fromMode(0o700), .{}) catch {};
    try fs.atomic(t.io, tmp.dir, "credentials", "CANARY_CREDENTIALS_DO_NOT_OPEN");

    const ep_target: uf.Target = .{ .type = .episode, .project_key = &proj_a, .session_id = sid, .start_node = 1, .end_node = 2, .run_id = "run-" ++ api_secret, .turn_seq = 1 };
    try appendFb(tmp.dir, &proj_a, .{
        .id = fb_id,
        .ts_ms = 1200,
        .rating = .down,
        .acceptance = .accepted,
        .note = "leak SESSION_PRIV_KEY=inline_priv_val " ++ api_secret ++ " " ++ worker_secret ++ " " ++ hdr_secret,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = sid, .run_id = "run-" ++ api_secret, .turn_seq = 1 },
        .binding = .pending,
    });
    _ = try fb.appendBind(t.allocator, t.io, tmp.dir, &proj_a, .{ .id = "bind-" ++ api_secret, .fb_id = fb_id, .ts_ms = 1201, .status = .bound, .target = ep_target });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{ .id = "res-" ++ api_secret, .fb_id = fb_id, .ts_ms = 1202, .status = .triaged, .proposal_id = "proposal-" ++ api_secret });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-" ++ other_secret, .ts_ms = 1203, .rating = .note, .target = ep_target });

    var env: std.process.Environ.Map = .init(a);
    try env.put("SESSION_PRIV_KEY", priv_val);
    try env.put("HANU_WORKER_KEY", worker_secret);
    try env.put("HANU_EXTRA_HEADERS", "{\"X-Secret\":\"" ++ hdr_secret ++ "\"}");

    const secrets: sig.RedactSecrets = .{ .extra_header_values = &.{ hdr_secret, api_secret, other_secret }, .env = &env };
    const scope: sig.Scope = .{ .stem = &proj_a };
    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });
    const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });
    const explicit = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });

    try t.expect(!bundle.truncated and bundle.included_segments == 2);
    try t.expectEqual(@as(usize, 4), bundle.included_explicit_records);
    try t.expectEqual(@as(usize, 2), bundle.included_implicit_records); // 1 episode + 1 drift_summary
    try t.expectEqual(@as(usize, 6), bundle.included_records);

    // Distinct pseudonymized IDs join across mine, exportBundle, exportExplicit, bind, resolution, and episodes.
    const records = bundle.explicit_records;
    const red = records[0].payload.feedback;
    try t.expect(!mem.eql(u8, red.id, records[3].payload.feedback.id));
    try t.expectEqualStrings(red.id, records[1].payload.bind.fb_id);
    try t.expectEqualStrings(red.id, records[2].payload.resolution.fb_id);
    try t.expectEqualStrings(red.id, explicit.records[0].payload.feedback.id);
    try t.expectEqualStrings(&profile, records[0].provenance.?.profile_hash.?);
    for ([_]ep.Episode{ rep.episodes[0], bundle.episodes[0] }) |episode| {
        try t.expectEqualStrings(red.target.session_id.?, episode.id.session_id);
        try t.expectEqualStrings(episode.id.session_id, records[1].payload.bind.target.?.session_id.?);
        try t.expectEqualStrings(red.id, episode.outcome.acceptance_evidence[0].fb_id);
        try t.expectEqual(@as(usize, 2), episode.outcome.feedback_ids.len);
        try t.expect(mem.eql(u8, red.id, episode.outcome.feedback_ids[0]) or mem.eql(u8, red.id, episode.outcome.feedback_ids[1]));
        try t.expectEqualStrings(&profile, episode.profile_hash.?);
        try t.expect(!episode.mixed_profiles);
    }

    var md: Io.Writer.Allocating = .init(a);
    try sig.renderBundleMarkdown(&md.writer, bundle);
    try t.expect(mem.find(u8, md.written(), "## Records") != null and mem.find(u8, md.written(), "## Implicit Episodes") != null and mem.find(u8, md.written(), "## Fingerprint Drift") != null);
    var explicit_md: Io.Writer.Allocating = .init(a);
    try fb.renderExportMarkdown(&explicit_md.writer, explicit);
    const rep_json = try std.json.Stringify.valueAlloc(a, rep, .{});

    for ([_][]const u8{ rep_json, bundle.jsonl, md.written(), explicit.jsonl, explicit_md.written() }) |out| {
        for ([_][]const u8{
            api_secret,
            other_secret,
            worker_secret,
            hdr_secret,
            priv_val,
            "OPENAI_KEY_NAME",
            "SESSION_PRIV_KEY",
            "inline_priv_val",
            "CANARY_BLOB_DO_NOT_OPEN",
            "CANARY_CREDENTIALS_DO_NOT_OPEN",
        }) |leak| {
            try t.expect(mem.find(u8, out, leak) == null);
        }
        try t.expect(mem.find(u8, out, fb.redaction_marker) != null);
        try t.expect(mem.find(u8, out, red.id) != null);
        try t.expect(mem.find(u8, out, &profile) != null);
    }

    var lines = mem.tokenizeScalar(u8, bundle.jsonl, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        count += 1;
    }
    try t.expectEqual(@as(usize, 6), count);
}

test "signals: 200-segment cap, out-of-window fork ancestor dedup, and 1 MiB whole-segment bundle truncation" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Part 1: 205 sessions (sid-001 oldest .. sid-205 newest) where sid-205 forks from out-of-window sid-001,
    // plus 3 explicit segments testing combined explicit+implicit >200 segment truncation.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
        const b0 = [_]m.EventNode{rootNode("openai/gpt-5.4", &.{})};
        const b1_src = [_]m.EventNode{ promptNode(1, 0, 1000, "old root source ep"), modelTurnNode(2, 1, 1000, .{ .route_key = &rk, .cost_microusd = 777 }) };

        {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.appendBatch(&b1_src);
            try jb.appendTurnEnd(2, .human, .done);
            const d = try writeSessionOpen(a, tmp.dir, &proj_a, "sid-001", jb.buf.items, .{ .head = 2 });
            defer d.close(t.io);
            try setJournalMtimeMs(d, 1000);
        }
        for (2..205) |i| {
            const ts: i64 = @intCast(i * 1000);
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.addEpisode(1, 0, ts, "ep", .{ .route_key = &rk, .cost_microusd = 10 }, true);
            const d = try writeSessionOpen(a, tmp.dir, &proj_a, try std.fmt.allocPrint(a, "sid-{d:0>3}", .{i}), jb.buf.items, .{ .head = 2 });
            defer d.close(t.io);
            try setJournalMtimeMs(d, ts);
        }
        {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.appendBatch(&b1_src);
            try jb.appendTurnEnd(2, .human, .done);
            try jb.addEpisode(3, 2, 205_000, "fork suffix", .{ .route_key = &rk, .cost_microusd = 10 }, true);
            const d = try writeSessionOpen(a, tmp.dir, &proj_a, "sid-205", jb.buf.items, .{ .head = 4, .fork_session = "sid-001" });
            defer d.close(t.io);
            try setJournalMtimeMs(d, 205_000);
        }

        const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
        try t.expect(rep.truncated);
        try t.expectEqual(@as(usize, sig.max_segments), rep.included_segments);
        try t.expectEqual(@as(usize, 5), rep.omitted_segments);
        try t.expectEqual(@as(usize, 1), rep.exclusions.deduped_fork_episodes);
        try t.expectEqual(@as(u64, 2000), rep.everyday.cost.known_cost_microusd);
        try t.expectEqual(@as(?i64, 6000), rep.coverage_start_ms);
        try t.expectEqual(@as(?i64, 205_000), rep.coverage_end_ms);

        try tmp.dir.createDir(t.io, "feedback", .fromMode(0o700));
        const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
        defer fb_dir.close(t.io);
        for (1..4) |k| {
            const name = if (k < 3) try std.fmt.allocPrint(a, "{s}.{d:0>6}.jsonl", .{ &proj_a, k }) else try std.fmt.allocPrint(a, "{s}.jsonl", .{&proj_a});
            const line = try uf.Envelope.encode(a, .{ .feedback = .{ .id = try std.fmt.allocPrint(a, "fb-cap-{d}", .{k}), .ts_ms = @intCast(205_000 + k * 1000), .rating = .up, .target = .{ .type = .host } } });
            try fs.atomic(t.io, fb_dir, name, try std.fmt.allocPrint(a, "{s}\n", .{line}));
        }

        const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
        try t.expect(bundle.truncated and bundle.jsonl.len + 512 <= sig.max_export_bytes);
        try t.expectEqual(@as(usize, sig.max_segments), bundle.included_segments);
        try t.expectEqual(@as(usize, 8), bundle.omitted_segments);
        try t.expectEqual(@as(usize, 3), bundle.omitted_records);
        try t.expectEqual(@as(usize, 3), bundle.included_explicit_records);
        try t.expectEqual(@as(usize, 197), bundle.episodes.len);
        try t.expectEqual(@as(?i64, 9000), bundle.coverage_start_ms);
        try t.expectEqual(@as(?i64, 208_000), bundle.coverage_end_ms);
    }

    // Part 2: 5 implicit sessions totaling > 1 MiB JSONL -> whole-segment truncation strictly under 1 MiB.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
        const eps_per_session: usize = 260;
        for (1..6) |s_idx| {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
            var parent: u64 = 0;
            var nid: u64 = 1;
            const base_ts: i64 = @intCast(s_idx * 100_000);
            for (0..eps_per_session) |j| {
                try jb.addEpisode(nid, parent, base_ts + @as(i64, @intCast(j)), "p", .{ .route_key = &rk, .fingerprint = "fp-1" }, true);
                parent = nid + 1;
                nid += 2;
            }
            const d = try writeSessionOpen(a, tmp.dir, &proj_b, try std.fmt.allocPrint(a, "big-{d}", .{s_idx}), jb.buf.items, .{ .head = parent });
            defer d.close(t.io);
            try setJournalMtimeMs(d, base_ts);
        }

        const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_b } });
        try t.expect(bundle.truncated and bundle.jsonl.len + 512 <= sig.max_export_bytes);
        try t.expect(bundle.included_segments >= 1 and bundle.included_segments < 5);
        try t.expectEqual(@as(usize, 5) - bundle.included_segments, bundle.omitted_segments);
        try t.expectEqual(bundle.included_segments * eps_per_session, bundle.episodes.len);
        try t.expectEqual(bundle.omitted_segments * eps_per_session, bundle.omitted_records);
        try t.expectEqual(@as(?i64, @as(i64, @intCast((6 - bundle.included_segments) * 100_000))), bundle.coverage_start_ms);
        try t.expectEqual(@as(?i64, 500_000 + @as(i64, @intCast(eps_per_session - 1))), bundle.coverage_end_ms);
        try t.expectEqual(@as(usize, 1), bundle.drift.len);
    }
}

test "signals: empty data root, bash_handover origin attribution, derived signals, since_ms, and open_only bundle export" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // 1. Empty data root succeeds cleanly and rejects invalid stems.
    {
        const empty_rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .all });
        try t.expect(empty_rep.included_segments == 0 and empty_rep.episodes.len == 0 and !empty_rep.truncated);
        const empty_bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .all });
        try t.expect(empty_bundle.included_records == 0 and mem.eql(u8, "", empty_bundle.jsonl));
        var md: Io.Writer.Allocating = .init(a);
        try sig.renderBundleMarkdown(&md.writer, empty_bundle);
        try t.expect(mem.find(u8, md.written(), "## Implicit Episodes\n\nNone.\n") != null);
        try t.expectError(error.InvalidStem, sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = "../bad" } }));
        try t.expectError(error.InvalidStem, sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = "../bad" } }));
    }

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const branch_hash = m.BlobHash.of("main").hex();

    // 2. Old episode before since_ms + new episode with bash_handover, 1 failing tool, 1 steer, and bg_result referencing handover node 3.
    {
        const task_id = "bg-1-1-17";
        var marker_buf: [128]u8 = undefined;
        const receipt = try m.BashHandover.marker(&marker_buf, task_id);
        const h_cmd = "zig build test";
        const calls = [_]m.Call{
            .{ .call_id = "c-ho", .args = .{ .command = h_cmd } },
            .{ .call_id = "c-f1", .args = .{ .command = "zig test" } },
        };

        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.addEpisode(1, 0, 1000, "old task", .{ .route_key = &rk }, true);
        try jb.appendBatch(&.{.{
            .id = @fromBackingInt(3),
            .parent_id = @fromBackingInt(2),
            .ts_ms = 6000,
            .kind = .{ .bash_handover = .{
                .call_id = "c-ho",
                .task_id = task_id,
                .slot = 0,
                .branch = "main",
                .command_hash = m.BlobHash.of(h_cmd),
                .timeout_s = 60,
                .total_bytes = 0,
                .receipt = receipt,
                .outcome = .handed_to_background,
            } },
        }});
        try jb.appendBatch(&.{
            promptNode(4, 3, 6000, "run build"),
            modelTurnNode(5, 4, 6100, .{ .route_key = &rk, .tool_calls = &calls }),
            toolExecNode(6, 5, 6200, .{ .call_id = "c-ho", .command = h_cmd, .task_id = task_id, .head_tail_output = receipt }),
            toolExecNode(7, 6, 6300, .{ .call_id = "c-f1", .command = "zig test", .exit_code = 1 }),
        });
        try jb.appendBatch(&.{
            steerNode(8, 7, 6500, "fix it"),
            modelTurnNode(9, 8, 6600, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(9, .human, .done);
        try jb.appendBatch(&.{bgResultNode(10, 9, 6700, task_id, 3, &branch_hash, .exited, 1)});
        try writeSessionFiles(a, tmp.dir, &proj_a, "sess-ho", jb.buf.items, .{ .head = 10, .role = .advisor });
    }

    const ep_target: uf.Target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-ho", .start_node = 4, .end_node = 9 };
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-closed", .ts_ms = 6800, .rating = .up, .acceptance = .accepted, .target = ep_target });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{ .id = "res-closed", .fb_id = "fb-closed", .ts_ms = 6850, .status = .promoted });
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-open", .ts_ms = 6900, .rating = .note, .target = ep_target });

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .since_ms = 5000 });
    try t.expectEqual(@as(usize, 1), rep.episodes.len);
    const e = rep.episodes[0];
    try t.expect(e.id.start_node == 4 and e.id.end_node == 9);
    try t.expectEqual(@as(usize, 0), rep.exclusions.ambiguous_nodes);
    try t.expectEqual(@as(u32, 1), e.friction.background_spawned);
    try t.expectEqual(@as(u32, 1), e.friction.bg_failed);
    try t.expectEqual(@as(u32, 1), e.friction.failed_tools);
    try t.expectEqual(@as(u32, 1), e.friction.steer_messages);
    try t.expectEqual(@as(u64, 2), e.cost.human_interventions);
    try t.expectEqual(@as(u32, 1), e.derived.max_failure_sequence);
    try t.expect(!e.derived.low_friction_episode);

    // Pre-window open rating still contributes to episode outcome; open_only exports only fb-open while preserving closed acceptance.
    try appendFb(tmp.dir, &proj_a, .{ .id = "fb-old", .ts_ms = 4900, .rating = .down, .target = ep_target });
    const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .since_ms = 5000, .open_only = true });
    try t.expectEqual(@as(usize, 1), bundle.explicit_records.len);
    try t.expectEqualStrings("fb-open", bundle.explicit_records[0].payload.id());
    try t.expectEqual(@as(usize, 1), bundle.episodes.len);
    try t.expectEqual(ep.AcceptanceState.accepted, bundle.episodes[0].outcome.acceptance);
    try t.expectEqual(@as(u64, 1), bundle.episodes[0].outcome.ratings.down);
}
