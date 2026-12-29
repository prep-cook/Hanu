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
    const rk = try id.key(a);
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
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .user_message = .{ .text = text, .source = .prompt } },
    };
}

fn steerNode(id: u64, parent: u64, ts_ms: i64, text: []const u8) m.EventNode {
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .user_message = .{ .text = text, .source = .steer } },
    };
}

fn shellReceiptNode(id: u64, parent: u64, ts_ms: i64, cmd: []const u8, exit_code: u8) m.EventNode {
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .user_message = .{
            .text = "",
            .source = .prompt,
            .shell = .{
                .call_id = "user-shell-1",
                .command = cmd,
                .exit_code = exit_code,
            },
        } },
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
    return .{
        .id = @fromBackingInt(id),
        .parent_id = @fromBackingInt(parent),
        .ts_ms = ts_ms,
        .kind = .{ .tool_exec = tool },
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

    fn appendTurnEnd(jb: *JournalBuilder, head: u64, origin: uf.TurnOrigin, stop_reason: m.StopReason) !void {
        const line = try journal.encodeTurnEnd(jb.a, .{
            .head = @fromBackingInt(head),
            .origin = origin,
            .stop_reason = stop_reason,
        });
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

fn writeSessionFiles(
    a: A,
    data_root: Io.Dir,
    project_key: []const u8,
    sid: []const u8,
    journal_bytes: []const u8,
    spec: ?MetaSpec,
) !Io.Dir {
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
        const mbytes = try std.json.Stringify.valueAlloc(a, md, .{});
        try fs.atomic(t.io, dir, "meta.json", mbytes);
    }
    return dir;
}

fn setJournalMtimeMs(dir: Io.Dir, ms: i64) !void {
    const f = try dir.openFile(t.io, "session.jsonl", .{ .mode = .read_write });
    defer f.close(t.io);
    try f.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms) } });
}

test "signals: branch fixture dedups shared pre-branch episode, marks off-lineage, and avoids mid-episode double counting" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const call1 = [_]m.Call{.{ .call_id = "c1", .args = .{ .command = "ls" } }};

    // Session 1: shared pre-branch episode (1..2), then branch A (selected: 3..4) vs off-lineage branch B (5..6).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        // Shared pre-branch episode: 1..2
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "shared task"),
            modelTurnNode(2, 1, 1100, .{ .route_key = &rk, .input = 100, .output = 20, .cost_microusd = 300 }),
        });
        try jb.appendTurnEnd(2, .human, .done);
        // Selected branch A: 3..4 (parent 2)
        try jb.appendBatch(&.{
            promptNode(3, 2, 2000, "branch A task"),
            modelTurnNode(4, 3, 2100, .{ .route_key = &rk, .input = 200, .output = 40, .cost_microusd = 600 }),
        });
        try jb.appendTurnEnd(4, .human, .done);
        // Off-lineage branch B: 5..6 (parent 2)
        try jb.appendBatch(&.{
            promptNode(5, 2, 3000, "branch B task"),
            modelTurnNode(6, 5, 3100, .{ .route_key = &rk, .input = 150, .output = 30, .cost_microusd = 450 }),
        });
        try jb.appendTurnEnd(6, .human, .done);

        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-branch", jb.buf.items, .{ .head = 4, .record_tip = 6 });
        dir.close(t.io);
    }

    // Session 2: mid-episode rewind/branch sharing prefix (1..3): path A (1..4 selected), path B (1..5 off-lineage).
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        // Shared mid-episode prefix: prompt(1) -> model_turn(2, tool_call) -> tool_exec(3)
        try jb.appendBatch(&.{
            promptNode(1, 0, 4000, "mid-episode task"),
            modelTurnNode(2, 1, 4100, .{ .route_key = &rk, .input = 1000, .output = 100, .cost_microusd = 5000, .tool_calls = &call1 }),
            toolExecNode(3, 2, 4200, .{ .call_id = "c1", .command = "ls", .exit_code = 0 }),
        });
        // Selected continuation: node 4 (parent 3)
        try jb.appendBatch(&.{
            modelTurnNode(4, 3, 4300, .{ .route_key = &rk, .input = 300, .output = 50, .cost_microusd = 1000 }),
        });
        try jb.appendTurnEnd(4, .human, .done);
        // Rewound off-lineage continuation: node 5 (parent 3)
        try jb.appendBatch(&.{
            modelTurnNode(5, 3, 4400, .{ .route_key = &rk, .input = 400, .output = 60, .cost_microusd = 1200 }),
        });
        try jb.appendTurnEnd(5, .human, .done);

        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-midbranch", jb.buf.items, .{ .head = 4, .record_tip = 5 });
        dir.close(t.io);
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 2), rep.included_segments);
    try t.expectEqual(@as(usize, 0), rep.skipped_corrupt);
    // Session 1: 3 episodes (1..2 once, 3..4 selected, 5..6 off-lineage).
    // Session 2: 2 diverged episodes (1..4 selected, 1..5 off-lineage).
    try t.expectEqual(@as(usize, 5), rep.episodes.len);

    var found_shared = false;
    var found_sel_a = false;
    var found_off_b = false;
    var found_mid_sel = false;
    var found_mid_off = false;
    for (rep.episodes) |e| {
        if (mem.eql(u8, e.id.session_id, "sess-branch")) {
            if (e.id.start_node == 1 and e.id.end_node == 2) {
                try t.expect(!found_shared);
                found_shared = true;
                try t.expect(!e.derived.off_lineage);
                try t.expect(e.derived.low_friction_episode);
            } else if (e.id.start_node == 3 and e.id.end_node == 4) {
                found_sel_a = true;
                try t.expect(!e.derived.off_lineage);
                try t.expect(e.derived.low_friction_episode);
            } else if (e.id.start_node == 5 and e.id.end_node == 6) {
                found_off_b = true;
                try t.expect(e.derived.off_lineage);
                try t.expect(!e.derived.low_friction_episode);
            }
        } else if (mem.eql(u8, e.id.session_id, "sess-midbranch")) {
            if (e.id.start_node == 1 and e.id.end_node == 4) {
                found_mid_sel = true;
                try t.expect(!e.derived.off_lineage);
                try t.expectEqual(@as(usize, 2), e.responses.len);
                try t.expect(!e.responses[0].shared_prefix);
                try t.expect(!e.responses[1].shared_prefix);
            } else if (e.id.start_node == 1 and e.id.end_node == 5) {
                found_mid_off = true;
                try t.expect(e.derived.off_lineage);
                try t.expectEqual(@as(usize, 2), e.responses.len);
                try t.expect(e.responses[0].shared_prefix);
                try t.expect(!e.responses[1].shared_prefix);
            }
        }
    }
    try t.expect(found_shared and found_sel_a and found_off_b and found_mid_sel and found_mid_off);

    // Aggregate tokens/cost count shared prefix (node 2: 1000 in, 100 out, 5000 microusd) EXACTLY ONCE!
    // Expected totals:
    //   sess-branch: (100+200+150)=450 in, (20+40+30)=90 out, (300+600+450)=1350 cost, 3 responses, 3 prompts
    //   sess-midbranch: (1000+300+400)=1700 in, (100+50+60)=210 out, (5000+1000+1200)=7200 cost, 3 responses, 1 prompt
    //   total: 2150 in, 300 out, 8550 cost, 6 responses, 4 human interventions!
    try t.expectEqual(@as(u64, 5), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 2), rep.everyday.friction.off_lineage_episodes);
    try t.expectEqual(@as(u64, 6), rep.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 2150), rep.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 300), rep.everyday.cost.known_output_tokens);
    try t.expectEqual(@as(u64, 8550), rep.everyday.cost.known_cost_microusd);
    try t.expectEqual(@as(u64, 4), rep.everyday.cost.human_interventions);

    // Ensure full MineReport serializes to valid JSON with batch_chain encoded as 64-char hex string.
    const json = try std.json.Stringify.valueAlloc(a, rep, .{});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const first_ep = parsed.object.get("episodes").?.array.items[0];
    const first_resp = first_ep.object.get("responses").?.array.items[0];
    try t.expectEqual(@as(usize, 64), first_resp.object.get("batch_chain").?.string.len);
}

test "signals: fork, 2-level fork, deleted-source fork, and cyclic fork metadata deduplicate via batch hash chain" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

    // Build shared prefix (episode 1: nodes 1..2) + fork1 suffix (episode 2: nodes 3..4) + fork2 suffix (episode 3: nodes 5..6).
    const b0 = [_]m.EventNode{rootNode("openai/gpt-5.4", &.{})};
    const b1 = [_]m.EventNode{
        promptNode(1, 0, 1000, "ep1"),
        modelTurnNode(2, 1, 1100, .{ .route_key = &rk, .input = 100, .output = 10, .cost_microusd = 1000, .fingerprint = "fp-A" }),
    };
    const b2 = [_]m.EventNode{
        promptNode(3, 2, 2000, "ep2"),
        modelTurnNode(4, 3, 2100, .{ .route_key = &rk, .input = 200, .output = 20, .cost_microusd = 2000, .fingerprint = "fp-B" }),
    };
    const b3 = [_]m.EventNode{
        promptNode(5, 4, 3000, "ep3"),
        modelTurnNode(6, 5, 3100, .{ .route_key = &rk, .input = 300, .output = 30, .cost_microusd = 3000, .fingerprint = "fp-A" }),
    };

    // Name fork2 lexicographically BEFORE source so directory/sort order tests true topological source-before-fork!
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        // Add an unrelated corrupt line after ep1 on source to prove tree-ancestry chain still matches fork!
        try jb.appendRawLine("{\"hash\":\"bad\",\"nodes\":[]}");
        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "z-source", jb.buf.items, .{ .head = 2 });
        d.close(t.io);
    }
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        try jb.appendBatch(&b2);
        try jb.appendTurnEnd(4, .human, .done);
        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "m-fork1", jb.buf.items, .{ .head = 4, .fork_session = "z-source" });
        d.close(t.io);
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
        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "a-fork2", jb.buf.items, .{ .head = 6, .fork_session = "m-fork1" });
        d.close(t.io);
    }

    // Part 1: all 3 present -> 3 total episodes (1 from z-source, 1 from m-fork1, 1 from a-fork2); 3 deduped fork episodes (1 in m-fork1 + 2 in a-fork2).
    const r1 = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), r1.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), r1.episodes.len);
    try t.expectEqual(@as(usize, 3), r1.exclusions.deduped_fork_episodes);
    try t.expectEqual(@as(u64, 3), r1.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 3), r1.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 600), r1.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 60), r1.everyday.cost.known_output_tokens);
    try t.expectEqual(@as(u64, 6000), r1.everyday.cost.known_cost_microusd);
    // Drift also saw exactly 3 deduplicated responses: fp-A -> fp-B -> fp-A (oscillation, 1 drift_hint).
    try t.expectEqual(@as(usize, 1), r1.drift.len);
    try t.expectEqual(@as(u64, 3), r1.drift[0].total_responses);
    try t.expect(r1.drift[0].oscillation_detected);
    try t.expect(r1.drift[0].drift_hint);
    try t.expectEqual(@as(u8, 1), r1.drift[0].drift_hint_count);
    try t.expect(r1.strata[0].drift_hint);

    // Part 2: delete z-source -> surviving m-fork1 counts ep1 + ep2 ONCE, a-fork2 still dedups both and counts ep3 ONCE!
    try tmp.dir.deleteTree(t.io, try std.fmt.allocPrint(a, "sessions/{s}/z-source", .{&proj_a}));
    const r2 = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 0), r2.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), r2.episodes.len);
    try t.expectEqual(@as(usize, 2), r2.exclusions.deduped_fork_episodes);
    try t.expectEqual(@as(u64, 3), r2.everyday.cost.responses_total);
    try t.expectEqual(@as(u64, 600), r2.everyday.cost.known_input_tokens);
    try t.expectEqual(@as(u64, 6000), r2.everyday.cost.known_cost_microusd);

    // Part 3: cyclic fork metadata (cyc-a <-> cyc-b) terminates cleanly without infinite loop or crash.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&b0);
        try jb.appendBatch(&b1);
        try jb.appendTurnEnd(2, .human, .done);
        const da = try writeSessionFiles(a, tmp.dir, &proj_b, "cyc-a", jb.buf.items, .{ .head = 2, .fork_session = "cyc-b" });
        da.close(t.io);
        const db = try writeSessionFiles(a, tmp.dir, &proj_b, "cyc-b", jb.buf.items, .{ .head = 2, .fork_session = "cyc-a" });
        db.close(t.io);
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
        // Single mixed-model episode (nodes 1..4): Turn 1 uses Model A, Turn 2 uses Model B.
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "mixed task"),
            modelTurnNode(2, 1, 1100, .{
                .model = "prov/model-a",
                .route_key = &rk_a,
                .effort = .medium,
                .input = 100,
                .output = 50,
                .cost_microusd = 1000,
                .tool_calls = &call1,
                .fingerprint = "fp-a1",
                .elapsed_s = 3,
                .profile_hash = "profile-one",
            }),
            toolExecNode(3, 2, 1200, .{ .call_id = "c1", .command = "echo hi", .exit_code = 0 }),
        });
        try jb.appendBatch(&.{
            modelTurnNode(4, 3, 1300, .{
                .model = "prov/model-b",
                .route_key = &rk_b,
                .effort = .medium,
                .input = 200,
                .output = 80,
                .cost_microusd = 2000,
                .fingerprint = "fp-b1",
                .elapsed_s = 8,
            }),
        });
        try jb.appendTurnEnd(4, .human, .done);
        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sid-mixed", jb.buf.items, .{ .head = 4 });
        dir.close(t.io);
    }

    // Bind explicit task-level acceptance to the mixed-model episode.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-mixed-acc",
        .ts_ms = 1400,
        .rating = .up,
        .acceptance = .accepted,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-mixed", .start_node = 1, .end_node = 4 },
        .binding = .bound,
    });

    // Unfiltered mine: 3 strata (model-a cost only, model-b cost only, mixed outcome+friction only).
    const all = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 1), all.episodes.len);
    try t.expect(all.episodes[0].mixed_models);
    try t.expect(all.episodes[0].mixed_profiles and all.episodes[0].profile_hash == null);
    try t.expectEqualStrings("profile-one", all.episodes[0].responses[0].profile_hash.?);
    try t.expectEqual(@as(?u64, 8), all.episodes[0].responses[1].elapsed_s);
    try t.expectEqual(@as(u64, 8000), all.episodes[0].cost.known_duration_ms);
    try t.expectEqual(@as(u64, 8000), all.everyday.cost.known_duration_ms);
    try t.expect(all.episodes[0].model == null);
    try t.expect(all.episodes[0].route_key == null);
    try t.expectEqual(ep.AcceptanceState.accepted, all.episodes[0].outcome.acceptance);
    try t.expectEqual(ep.Verification.unknown, all.episodes[0].outcome.verification);

    try t.expectEqual(@as(usize, 3), all.strata.len);
    var saw_a = false;
    var saw_b = false;
    var saw_mixed = false;
    for (all.strata) |row| {
        if (row.mixed_models) {
            saw_mixed = true;
            try t.expectEqualStrings("mixed", row.route_key.?);
            try t.expectEqualStrings("mixed", row.model.?);
            try t.expectEqual(@as(u64, 1), row.outcome.episodes);
            try t.expectEqual(@as(u64, 1), row.outcome.accepted);
            try t.expectEqual(@as(u64, 0), row.cost.responses_total);
            try t.expectEqual(@as(u64, 0), row.cost.known_cost_microusd);
        } else if (mem.eql(u8, row.route_key.?, &rk_a)) {
            saw_a = true;
            try t.expectEqual(@as(u64, 0), row.outcome.episodes);
            try t.expectEqual(@as(u64, 0), row.outcome.accepted);
            try t.expectEqual(@as(u64, 1), row.cost.responses_total);
            try t.expectEqual(@as(u64, 100), row.cost.known_input_tokens);
            try t.expectEqual(@as(u64, 1000), row.cost.known_cost_microusd);
        } else if (mem.eql(u8, row.route_key.?, &rk_b)) {
            saw_b = true;
            try t.expectEqual(@as(u64, 0), row.outcome.episodes);
            try t.expectEqual(@as(u64, 0), row.outcome.accepted);
            try t.expectEqual(@as(u64, 1), row.cost.responses_total);
            try t.expectEqual(@as(u64, 200), row.cost.known_input_tokens);
            try t.expectEqual(@as(u64, 2000), row.cost.known_cost_microusd);
        }
    }
    try t.expect(saw_a and saw_b and saw_mixed);

    // Filter by requested model, wire_model (from route.json), AND exact 64-hex route_key:
    // all 3 MUST exclude mixed episode outcome while keeping Model B's per-response spend!
    for ([_][]const u8{ "prov/model-b", "wire-model-b", &rk_b }) |filter| {
        const filtered = try sig.mine(t.allocator, a, t.io, tmp.dir, .{
            .scope = .{ .stem = &proj_a },
            .model = filter,
        });
        try t.expectEqual(@as(usize, 0), filtered.episodes.len);
        try t.expectEqual(@as(usize, 1), filtered.exclusions.mixed_model_episodes_excluded);
        try t.expectEqual(@as(u64, 0), filtered.everyday.outcome.episodes);
        try t.expectEqual(@as(u64, 0), filtered.everyday.outcome.accepted);
        try t.expectEqual(@as(u64, 1), filtered.everyday.cost.responses_total);
        try t.expectEqual(@as(u64, 200), filtered.everyday.cost.known_input_tokens);
        try t.expectEqual(@as(u64, 2000), filtered.everyday.cost.known_cost_microusd);
        try t.expectEqual(@as(usize, 1), filtered.strata.len);
        try t.expectEqual(@as(u64, 5000), filtered.strata[0].cost.known_duration_ms);
        try t.expectEqual(@as(u64, 5000), filtered.everyday.cost.known_duration_ms);
        try t.expect(!filtered.strata[0].mixed_models);
        try t.expectEqual(@as(u64, 0), filtered.strata[0].outcome.episodes);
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
    const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "mixed-purpose", jb.buf.items, .{ .head = 4 });
    dir.close(t.io);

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

    // Session 1 (legacy): NO turn_end, NO run_purpose, NO route_key; ep1 cut before ep2 (inferred), ep2 cut at tip (open).
    // Also includes partial (truncated) turn_files on ep1 and unavailable turn_files on ep2, plus incomplete turn + live meta.intents!
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("legacy-model", &.{})});
        // Ep1: nodes 1..2 (no turn_end, truncated turn_files -> partial, changed_files_count MUST be null)
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "legacy first"),
            modelTurnNode(2, 1, 1100, .{
                .model = "legacy-model",
                .route_key = null,
                .run_purpose = null,
                .cost_microusd = null,
                .fingerprint = null,
            }),
        });
        try jb.appendTurnFiles(.{
            .head = @fromBackingInt(2),
            .state = .ok,
            .truncated = true,
            .files = &.{.{ .path = "a.zig", .status = .M }},
        });
        // Ep2: nodes 3..4 (incomplete turn, no turn_end -> open with cutoff; MUST NOT infer stream_dropped_after_tool or effects_unknown!)
        try jb.appendBatch(&.{
            promptNode(3, 2, 2000, "legacy second"),
            modelTurnNode(4, 3, 2100, .{
                .model = "legacy-model",
                .route_key = null,
                .run_purpose = null,
                .status = .incomplete,
            }),
        });
        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-legacy", jb.buf.items, .{
            .head = 4,
            .intents = &.{"call-live-intent"},
        });
        dir.close(t.io);
    }

    // Session 2 (retained host reports):
    // Ep1 (1..2): turn_end(stream_dropped_after_tool) + complete turn_files (2 files)
    // Ep2 (3..4): retained handoff/*.json reports effects_unknown = true; symlink + corrupt handoff files safely ignored.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.appendBatch(&.{
            promptNode(1, 0, 3000, "drop after tool"),
            modelTurnNode(2, 1, 3100, .{ .route_key = &rk, .run_purpose = .normal, .status = .incomplete, .fingerprint = "fp-1" }),
        });
        try jb.appendTurnFiles(.{
            .head = @fromBackingInt(2),
            .state = .ok,
            .truncated = false,
            .files = &.{
                .{ .path = "a.zig", .status = .M },
                .{ .path = "b.zig", .status = .A },
            },
        });
        try jb.appendTurnEnd(2, .human, .stream_dropped_after_tool);

        try jb.appendBatch(&.{
            promptNode(3, 2, 4000, "handoff effects unknown"),
            modelTurnNode(4, 3, 4100, .{ .route_key = &rk, .run_purpose = .normal, .fingerprint = null }),
        });
        try jb.appendTurnEnd(4, .human, .@"error");

        // Ep3 (5..6): normal response with same fingerprint fp-1 -> A -> null -> A tests missing_fingerprint_count == 1, drift_hint == false!
        try jb.appendBatch(&.{
            promptNode(5, 4, 5000, "clean follow-up"),
            modelTurnNode(6, 5, 5100, .{ .route_key = &rk, .run_purpose = .normal, .fingerprint = "fp-1" }),
        });
        try jb.appendTurnEnd(6, .human, .done);

        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-reports", jb.buf.items, .{ .head = 6 });
        defer dir.close(t.io);

        const hdir = try dir.createDirPathOpen(t.io, "handoff", .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer hdir.close(t.io);
        try fs.atomic(t.io, hdir, "run1-t2.json", "{\"schema\":1,\"session_id\":\"sess-reports\",\"start_head\":2,\"head\":4,\"stop_reason\":\"error\",\"effects_unknown\":true}");
        // Corrupt & wrong-session & symlink handoff entries MUST be skipped without error.
        try fs.atomic(t.io, hdir, "corrupt.json", "{not valid json");
        try fs.atomic(t.io, hdir, "other.json", "{\"schema\":1,\"session_id\":\"other-sid\",\"start_head\":0,\"head\":2,\"stop_reason\":\"stream_dropped_after_tool\",\"effects_unknown\":true}");
        try hdir.symLink(t.io, "run1-t2.json", "link.json", .{});
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 0), rep.skipped_corrupt);
    try t.expectEqual(@as(usize, 5), rep.episodes.len);

    // Check legacy coverage counters:
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.missing_turn_end_episodes);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.unknown_run_purpose_episodes);
    try t.expectEqual(@as(usize, 2), rep.legacy_coverage.missing_route_key_turns);
    try t.expectEqual(@as(usize, 1), rep.legacy_coverage.partial_turn_files_episodes);
    try t.expectEqual(@as(usize, 3), rep.legacy_coverage.missing_turn_files_episodes);

    // Legacy episodes are excluded from `everyday` (only sess-reports 3 normal episodes are everyday),
    // and appear clearly labeled `run_purpose == .unknown` in `strata`!
    try t.expectEqual(@as(u64, 3), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(usize, 2), rep.strata.len);
    try t.expectEqual(ep.EpisodePurpose.normal, rep.strata[0].run_purpose);
    try t.expectEqual(ep.EpisodePurpose.unknown, rep.strata[1].run_purpose);

    // Verify individual episode invariants.
    for (rep.episodes) |e| {
        if (mem.eql(u8, e.id.session_id, "sess-legacy") and e.id.start_node == 1) {
            try t.expectEqual(ep.Boundary.inferred, e.boundary);
            try t.expect(e.id.cutoff == null);
            try t.expectEqual(ep.TurnFilesCoverage.partial, e.friction.turn_files_state);
            try t.expect(e.friction.changed_files_count == null);
            try t.expect(!e.derived.low_friction_episode); // false without turn_end!
        } else if (mem.eql(u8, e.id.session_id, "sess-legacy") and e.id.start_node == 3) {
            try t.expectEqual(ep.Boundary.open, e.boundary);
            try t.expect(e.id.cutoff != null and e.id.cutoff.?.head == 4);
            try t.expectEqual(ep.TurnFilesCoverage.missing, e.friction.turn_files_state);
            try t.expect(e.friction.changed_files_count == null);
            // Incomplete turn & live meta.intents MUST NOT infer stream_dropped_after_tool or effects_unknown!
            try t.expect(!e.friction.stream_dropped_after_tool);
            try t.expect(!e.friction.effects_unknown_reported);
            // Incomplete response kept tokens/cost/duration null (never zero-filled!).
            try t.expect(e.responses[0].input_tokens == null);
            try t.expect(e.responses[0].cost_microusd == null);
            try t.expect(e.cost.completeTokens() == null);
            try t.expect(e.cost.completeCostMicrousd() == null);
        } else if (mem.eql(u8, e.id.session_id, "sess-reports") and e.id.start_node == 1) {
            try t.expect(e.friction.stream_dropped_after_tool);
            try t.expect(!e.friction.effects_unknown_reported);
            try t.expectEqual(ep.TurnFilesCoverage.complete, e.friction.turn_files_state);
            try t.expectEqual(@as(?u32, 2), e.friction.changed_files_count);
        } else if (mem.eql(u8, e.id.session_id, "sess-reports") and e.id.start_node == 3) {
            try t.expect(!e.friction.stream_dropped_after_tool);
            try t.expect(e.friction.effects_unknown_reported);
        } else if (mem.eql(u8, e.id.session_id, "sess-reports") and e.id.start_node == 5) {
            try t.expect(e.derived.low_friction_episode);
            try t.expectEqual(ep.Verification.unknown, e.outcome.verification);
            try t.expectEqual(ep.AcceptanceState.unknown, e.outcome.acceptance);
        }
    }

    // Drift for rk: fp-1 -> null -> fp-1 -> missing_fingerprint_count == 1, drift_hint == false!
    try t.expectEqual(@as(usize, 1), rep.drift.len);
    try t.expectEqual(@as(u64, 1), rep.drift[0].missing_fingerprint_count);
    try t.expect(!rep.drift[0].drift_hint);
    try t.expectEqual(@as(u8, 0), rep.drift[0].drift_hint_count);
}

test "signals: corrupt meta, corrupt interior line, corrupt turn_end, torn EOF tail, and unpublished batches" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

    // 1. Session with corrupt meta.json -> skipped_corrupt += 1
    {
        const d = try tmp.dir.createDirPathOpen(t.io, try std.fmt.allocPrint(a, "sessions/{s}/bad-meta", .{&proj_a}), .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer d.close(t.io);
        try fs.atomic(t.io, d, "session.jsonl", "{\"hash\":\"x\",\"nodes\":[]}\n");
        try fs.atomic(t.io, d, "meta.json", "{corrupt");
    }

    // 2. Session missing session_init -> skipped_corrupt += 1
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{promptNode(1, 0, 1000, "no root")});
        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "no-root", jb.buf.items, .{ .head = 1 });
        d.close(t.io);
    }

    // 3. Session with valid prefix, corrupt turn_end, corrupt interior line + dependent batch,
    //    valid sibling branch, unpublished hole (in meta.unpublished), unpublished batch past record_tip,
    //    AND torn EOF tail (ignored)!
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        // Valid episode 1 (nodes 1..2), followed by CORRUPT turn_end -> skipped_corrupt += 1, falls back to inferred!
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "valid prefix"),
            modelTurnNode(2, 1, 1100, .{ .route_key = &rk }),
        });
        try jb.appendRawLine("{\"hash\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"nodes\":[],\"turn_end\":{\"head\":2,\"origin\":\"human\",\"stop_reason\":\"done\"}}");

        // Interior corrupt node batch (bad hash, nodes 3..4) -> skipped_corrupt += 1
        const bad_nodes = [_]m.EventNode{
            promptNode(3, 2, 2000, "corrupt batch"),
            modelTurnNode(4, 3, 2100, .{ .route_key = &rk }),
        };
        const bad_line = try std.json.Stringify.valueAlloc(a, .{
            .hash = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
            .nodes = &bad_nodes,
        }, .{});
        try jb.appendRawLine(bad_line);

        // Valid batch depending on corrupt node 4 (nodes 5..6) -> excluded because parent 4 is excluded!
        try jb.appendBatch(&.{
            promptNode(5, 4, 2500, "depends on corrupt"),
            modelTurnNode(6, 5, 2600, .{ .route_key = &rk }),
        });

        // Valid sibling branch off node 2 (nodes 7..8) -> MUST still be mined!
        try jb.appendBatch(&.{
            promptNode(7, 2, 3000, "valid sibling"),
            modelTurnNode(8, 7, 3100, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(8, .human, .done);

        // Unpublished hole in meta.unpublished (nodes 9..10) -> skipped_unpublished += 1
        try jb.appendBatch(&.{
            promptNode(9, 8, 3500, "unpublished hole"),
            modelTurnNode(10, 9, 3600, .{ .route_key = &rk }),
        });

        // Unpublished batch past meta.record_tip (nodes 11..12) -> skipped_unpublished += 1
        try jb.appendBatch(&.{
            promptNode(11, 8, 4000, "past tip"),
            modelTurnNode(12, 11, 4100, .{ .route_key = &rk }),
        });

        // Torn EOF tail (no newline) -> silently ignored (0 skipped_corrupt)!
        try jb.appendRawTail("{\"hash\":\"partial_torn_tail");

        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "mixed-health", jb.buf.items, .{
            .head = 8,
            .record_tip = 10,
            .unpublished = &.{@fromBackingInt(10)},
        });
        d.close(t.io);
    }

    // 4. Clean sibling session -> still mined!
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.appendBatch(&.{
            promptNode(1, 0, 5000, "clean sibling"),
            modelTurnNode(2, 1, 5100, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(2, .human, .done);
        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "clean-sibling", jb.buf.items, .{ .head = 2 });
        d.close(t.io);
    }

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    // Exact skipped_corrupt = 1 (bad-meta) + 1 (no-root) + 1 (corrupt turn_end) + 1 (corrupt interior batch) = 4!
    // Torn tail is NOT counted.
    try t.expectEqual(@as(usize, 4), rep.skipped_corrupt);
    // Exact skipped_unpublished = 1 (hole 10) + 1 (past record_tip 12) = 2!
    try t.expectEqual(@as(usize, 2), rep.skipped_unpublished);
    // 2 valid sessions mined (`mixed-health` and `clean-sibling`), producing 3 valid episodes:
    //   mixed-health (1..2 inferred), mixed-health (7..8 recorded), clean-sibling (1..2 recorded).
    try t.expectEqual(@as(usize, 2), rep.included_segments);
    try t.expectEqual(@as(usize, 3), rep.episodes.len);

    for (rep.episodes) |e| {
        if (mem.eql(u8, e.id.session_id, "mixed-health") and e.id.start_node == 1) {
            try t.expectEqual(@as(u64, 2), e.id.end_node);
            try t.expectEqual(ep.Boundary.inferred, e.boundary);
        } else if (mem.eql(u8, e.id.session_id, "mixed-health") and e.id.start_node == 7) {
            try t.expectEqual(@as(u64, 8), e.id.end_node);
            try t.expectEqual(ep.Boundary.recorded, e.boundary);
        } else if (mem.eql(u8, e.id.session_id, "clean-sibling")) {
            try t.expectEqual(@as(u64, 1), e.id.start_node);
            try t.expectEqual(@as(u64, 2), e.id.end_node);
            try t.expectEqual(ep.Boundary.recorded, e.boundary);
        } else {
            return error.UnexpectedEpisode;
        }
    }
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

    // Open live writer holding exclusive flock on session.jsonl for the whole test!
    var live = try S.create(t.allocator, t.io, sdir, .{}, rootNode("openai/gpt-5.4", &.{}).kind.session_init, .agent);
    defer live.close();

    const g = try live.begin(a, .human);
    const c = try live.commit(g, &.{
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

    // Confirm session.jsonl is genuinely locked right now.
    try t.expect(try S.inventory.running(t.io, sdir));

    // Concurrent lock-free mine AND exportBundle succeed without contention!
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

    // Session 1 (advisor):
    // - Standalone `!` receipt before any prompt (must NOT start task or count as model failure).
    // - Ep1 (nodes 2..4, NO turn_end): prompt -> model_turn -> tool_exec(ok, spawns bg-1-1-1).
    // - Next batch starts with `!` receipt (node 5, failed exit 1!) + prompt (node 6) -> model_turn(7) + turn_end(7):
    //   Ep1 MUST close BEFORE node 5 (`end_node == 4`), `!` receipt never leaks into Ep1 or Ep2 or failed_tools!
    // - `background_result` (node 8, origin_head=4, status=.timeout) settles AFTER Ep2:
    //   MUST attribute to Ep1 (NOT Ep2!) and NOT start a task.
    // - Orphaned `background_result` (node 9, origin_head=0): MUST increment `exclusions.ambiguous_nodes`.
    // - Standalone foreground `model_turn` (node 10) closed by `turn_end(origin=.auto)` -> `origin == .auto`, `human_interventions == 0`.
    // - Standalone foreground `model_turn` (node 11) WITHOUT `turn_end` -> `origin == .unknown`.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb.appendBatch(&.{shellReceiptNode(1, 0, 900, "false", 1)});
        try jb.appendBatch(&.{
            promptNode(2, 1, 1000, "spawn bg"),
            modelTurnNode(3, 2, 1100, .{ .route_key = &rk, .tool_calls = &call1 }),
            toolExecNode(4, 3, 1200, .{ .call_id = "c-bg", .command = "hanu task watch sleep 1", .exit_code = 0 }),
        });
        // Batch beginning with `!` receipt (failed!) followed by new prompt (turn.zig:547-555 pattern).
        try jb.appendBatch(&.{
            shellReceiptNode(5, 4, 1900, "bad-user-cmd", 2),
            promptNode(6, 5, 2000, "second task"),
            modelTurnNode(7, 6, 2100, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(7, .human, .done);
        // Background result attributed to Ep1 (origin_head = 4) + orphaned background result (origin_head = 0).
        const branch_hash = m.BlobHash.of("main").hex();
        try jb.appendBatch(&.{
            .{
                .id = @fromBackingInt(8),
                .parent_id = @fromBackingInt(7),
                .ts_ms = 2500,
                .kind = .{ .background_result = .{
                    .id = "bg-1-1-1",
                    .origin_head = @fromBackingInt(4),
                    .branch_ref = &branch_hash,
                    .status = .timeout,
                    .exit_code = null,
                    .duration_ms = 500,
                    .observed_bytes = 0,
                    .saved_bytes = 0,
                    .archive = null,
                    .log_incomplete = false,
                } },
            },
            .{
                .id = @fromBackingInt(9),
                .parent_id = @fromBackingInt(8),
                .ts_ms = 2600,
                .kind = .{ .background_result = .{
                    .id = "bg-1-1-2",
                    .origin_head = .root,
                    .branch_ref = &branch_hash,
                    .status = .exited,
                    .exit_code = 0,
                    .duration_ms = 10,
                    .observed_bytes = 0,
                    .saved_bytes = 0,
                    .archive = null,
                    .log_incomplete = false,
                } },
            },
        });
        // Autonomous wake (origin = .auto)
        try jb.appendBatch(&.{
            modelTurnNode(10, 9, 3000, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(10, .auto, .done);
        // Standalone unknown-origin foreground turn (no prompt, no turn_end)
        try jb.appendBatch(&.{
            modelTurnNode(11, 10, 3500, .{ .route_key = &rk }),
        });

        const dir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-bounds", jb.buf.items, .{ .head = 11, .role = .advisor });
        dir.close(t.io);
    }

    // Session 2 (eval) and Session 3 (rsi): MUST be excluded from everyday & default strata & drift,
    // and appear in `exclusions` & `excluded_strata`!
    {
        var jb_eval: JournalBuilder = .{ .a = a };
        try jb_eval.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb_eval.appendBatch(&.{
            promptNode(1, 0, 4000, "eval prompt"),
            modelTurnNode(2, 1, 4100, .{ .route_key = &rk, .run_purpose = .eval, .fingerprint = "fp-eval-must-not-drift" }),
        });
        try jb_eval.appendTurnEnd(2, .human, .done);
        const de = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-eval", jb_eval.buf.items, .{ .head = 2 });
        de.close(t.io);

        var jb_rsi: JournalBuilder = .{ .a = a };
        try jb_rsi.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        try jb_rsi.appendBatch(&.{
            promptNode(1, 0, 4500, "rsi prompt"),
            modelTurnNode(2, 1, 4600, .{ .route_key = &rk, .run_purpose = .rsi, .fingerprint = "fp-rsi-must-not-drift" }),
        });
        try jb_rsi.appendTurnEnd(2, .human, .done);
        const dr = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-rsi", jb_rsi.buf.items, .{ .head = 2 });
        dr.close(t.io);
    }

    // Explicit feedback:
    // - Conflicting accepted + rejected on Ep2 (6..7) -> acceptance == .mixed, low_friction_episode == false!
    // - Child tool complaint on Ep1 (node 4, call_id c-bg) -> ratings.child_down == 1, verification/acceptance stay unknown!
    // - Unbound, pending, and missing_evidence records -> excluded from outcomes, counted in exclusions!
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-acc-1",
        .ts_ms = 2200,
        .source = .human,
        .rating = .up,
        .acceptance = .accepted,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .start_node = 6, .end_node = 7 },
        .binding = .bound,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-rej-2",
        .ts_ms = 2300,
        .source = .eval,
        .rating = .down,
        .acceptance = .rejected,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .start_node = 6, .end_node = 7 },
        .binding = .bound,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-child-tool",
        .ts_ms = 2400,
        .rating = .down,
        .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sess-bounds", .node_id = 4, .call_id = "c-bg" },
        .binding = .bound,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-unbound",
        .ts_ms = 2500,
        .rating = .down,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .run_id = "r1", .turn_seq = 1 },
        .binding = .unbound,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-pending",
        .ts_ms = 2600,
        .rating = .note,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-bounds", .run_id = "r1", .turn_seq = 2 },
        .binding = .pending,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-missing",
        .ts_ms = 2700,
        .rating = .down,
        .target = .{ .type = .session, .project_key = &proj_a, .session_id = "deleted-sid" },
        .binding = .bound,
    });

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });

    // Everyday includes ONLY Ep1 (2..4) and Ep2 (6..7) (2 everyday human episodes!).
    try t.expectEqual(@as(u64, 2), rep.everyday.outcome.episodes);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.acceptance_mixed);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.acceptance_unknown);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.ratings.up);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.ratings.down);
    try t.expectEqual(@as(u64, 1), rep.everyday.outcome.ratings.child_down);
    // Failed `!` receipts MUST NOT count as model failed_tools!
    try t.expectEqual(@as(u64, 0), rep.everyday.friction.failed_tools);
    try t.expectEqual(@as(u64, 1), rep.everyday.friction.bg_timed_out);
    try t.expectEqual(@as(u64, 1), rep.everyday.friction.background_spawned);

    // Exclusions: eval=1, rsi=1, auto=1, unknown_origin=1, ambiguous_nodes=1, unbound=1, pending=1, missing_evidence=1.
    try t.expectEqual(@as(usize, 1), rep.exclusions.eval_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.rsi_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.auto_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.unknown_origin_episodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.ambiguous_nodes);
    try t.expectEqual(@as(usize, 1), rep.exclusions.unbound_feedback);
    try t.expectEqual(@as(usize, 1), rep.exclusions.pending_feedback);
    try t.expectEqual(@as(usize, 1), rep.exclusions.missing_evidence_feedback);
    try t.expectEqual(@as(usize, 2), rep.excluded_strata.len);

    // Drift excludes eval/rsi fingerprints -> 0 observed fingerprints, no drift hint!
    try t.expectEqual(@as(usize, 1), rep.drift.len);
    try t.expectEqual(@as(u64, 2), rep.drift[0].total_responses);
    try t.expectEqual(@as(u64, 0), rep.drift[0].observed_fingerprint_count);
    try t.expect(!rep.drift[0].drift_hint);

    // Verify episode details:
    for (rep.episodes) |e| {
        if (mem.eql(u8, e.id.session_id, "sess-bounds")) {
            if (e.id.start_node == 2) {
                try t.expectEqual(@as(u64, 4), e.id.end_node); // closed before `!` receipt at 5!
                try t.expectEqual(ep.Boundary.inferred, e.boundary);
                try t.expectEqual(@as(u32, 1), e.friction.bg_timed_out);
                try t.expectEqual(@as(u32, 0), e.friction.failed_tools);
                try t.expectEqual(@as(u64, 1), e.outcome.ratings.child_down);
                try t.expectEqual(ep.AcceptanceState.unknown, e.outcome.acceptance);
            } else if (e.id.start_node == 6) {
                try t.expectEqual(@as(u64, 7), e.id.end_node);
                try t.expectEqual(@as(u32, 0), e.friction.bg_timed_out); // bg NOT folded into Ep2!
                try t.expectEqual(@as(u32, 0), e.friction.failed_tools);
                try t.expectEqual(ep.AcceptanceState.mixed, e.outcome.acceptance);
                try t.expectEqual(@as(usize, 2), e.outcome.acceptance_evidence.len);
                try t.expect(!e.derived.low_friction_episode); // mixed acceptance blocks low_friction!
            } else if (e.id.start_node == 10) {
                try t.expectEqual(ep.EpisodeOrigin.auto, e.origin);
                try t.expectEqual(@as(u64, 0), e.cost.human_interventions);
                try t.expect(!e.derived.low_friction_episode);
            } else if (e.id.start_node == 11) {
                try t.expectEqual(ep.EpisodeOrigin.unknown, e.origin);
                try t.expectEqual(ep.Boundary.open, e.boundary);
            }
        }
    }
}

test "signals: exportBundle redacts secrets across explicit+implicit JSONL and Markdown without touching blobs or credentials" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const api_secret = "sk-bundle-secret-99999";
    const worker_secret = "wk-bundle-secret-88888";
    const hdr_secret = "hdr-bundle-secret-77777";
    const priv_val = "priv-env-secret-66666";

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/" ++ hdr_secret, "wire-" ++ api_secret);

    // Session with key_names, meta.private_env, opaque blob in chmod 000 blobs/, and secret values in model/fingerprint.
    {
        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("model-" ++ api_secret, &.{"OPENAI_KEY_NAME"})});
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "check secrets"),
            modelTurnNode(2, 1, 1100, .{
                .model = "model-OPENAI_KEY_NAME=" ++ priv_val,
                .route_key = &rk,
                .served_model = "served-" ++ worker_secret,
                .fingerprint = "fp-" ++ hdr_secret,
            }),
        });
        try jb.appendTurnEnd(2, .human, .done);
        const sdir = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-red", jb.buf.items, .{
            .head = 2,
            .private_env = &.{"SESSION_PRIV_KEY"},
        });
        defer sdir.close(t.io);

        // Create unreadable blobs/ directory and canary credentials file under data_root.
        const blobs = try sdir.createDirPathOpen(t.io, "blobs", .{ .permissions = .fromMode(0o700) });
        try fs.atomic(t.io, blobs, "canary", "CANARY_BLOB_DO_NOT_OPEN");
        blobs.close(t.io);
        try sdir.setFilePermissions(t.io, "blobs", .fromMode(0o000), .{});
        defer sdir.setFilePermissions(t.io, "blobs", .fromMode(0o700), .{}) catch {};
        try fs.atomic(t.io, tmp.dir, "credentials", "CANARY_CREDENTIALS_DO_NOT_OPEN");

        _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
            .id = "fb-red-bundle",
            .ts_ms = 1200,
            .rating = .down,
            .note = "leak SESSION_PRIV_KEY=inline_priv_val " ++ api_secret ++ " " ++ worker_secret ++ " " ++ hdr_secret,
            .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-red", .start_node = 1, .end_node = 2 },
            .binding = .bound,
        });

        var env: std.process.Environ.Map = .init(a);
        try env.put("SESSION_PRIV_KEY", priv_val);
        try env.put("HANU_WORKER_KEY", worker_secret);
        try env.put("HANU_EXTRA_HEADERS", "{\"X-Secret\":\"" ++ hdr_secret ++ "\"}");

        const secrets: sig.RedactSecrets = .{
            .secret_values = &.{api_secret},
            .extra_header_values = &.{hdr_secret},
            .env = &env,
        };

        // Both mine and exportBundle succeed without touching blobs/ or credentials.
        const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .secrets = secrets });
        const rep_json = try std.json.Stringify.valueAlloc(a, rep, .{});

        const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .secrets = secrets });
        try t.expect(!bundle.truncated);
        try t.expectEqual(@as(usize, 2), bundle.included_segments);
        try t.expectEqual(@as(usize, 1), bundle.included_explicit_records);
        try t.expectEqual(@as(usize, 2), bundle.included_implicit_records); // 1 episode + 1 drift_summary
        try t.expectEqual(@as(usize, 3), bundle.included_records);

        var md: Io.Writer.Allocating = .init(a);
        try sig.renderBundleMarkdown(&md.writer, bundle);
        try t.expect(mem.find(u8, md.written(), "## Records") != null);
        try t.expect(mem.find(u8, md.written(), "## Implicit Episodes") != null);
        try t.expect(mem.find(u8, md.written(), "## Fingerprint Drift") != null);

        for ([_][]const u8{ rep_json, bundle.jsonl, md.written() }) |out| {
            for ([_][]const u8{
                api_secret,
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
        }

        // Every JSONL line parses cleanly as valid JSON.
        var lines = mem.tokenizeScalar(u8, bundle.jsonl, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            _ = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
            count += 1;
        }
        try t.expectEqual(@as(usize, 3), count);
    }
}

test "signals: 200-segment cap, out-of-window fork ancestor dedup, and 1 MiB whole-segment bundle truncation" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Part 1: 205 sessions (sid-001 oldest .. sid-205 newest) where sid-205 forks from out-of-window sid-001!
    // Plus 3 explicit rotated/active feedback segments -> tests BOTH 200-session mine cap, out-of-window fork dedup,
    // AND combined explicit+implicit >200 segment truncation!
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

        const b0 = [_]m.EventNode{rootNode("openai/gpt-5.4", &.{})};
        const b1_src = [_]m.EventNode{
            promptNode(1, 0, 1000, "old root source ep"),
            modelTurnNode(2, 1, 1000, .{ .route_key = &rk, .cost_microusd = 777 }),
        };

        // sid-001 (oldest, will fall OUTSIDE newest 200!)
        {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.appendBatch(&b1_src);
            try jb.appendTurnEnd(2, .human, .done);
            const d = try writeSessionFiles(a, tmp.dir, &proj_a, "sid-001", jb.buf.items, .{ .head = 2 });
            defer d.close(t.io);
            try setJournalMtimeMs(d, 1000);
        }

        // sid-002 .. sid-204 (ordinary sessions)
        for (2..205) |i| {
            const ts: i64 = @intCast(i * 1000);
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.appendBatch(&.{
                promptNode(1, 0, ts, "ep"),
                modelTurnNode(2, 1, ts, .{ .route_key = &rk, .cost_microusd = 10 }),
            });
            try jb.appendTurnEnd(2, .human, .done);
            const sid = try std.fmt.allocPrint(a, "sid-{d:0>3}", .{i});
            const d = try writeSessionFiles(a, tmp.dir, &proj_a, sid, jb.buf.items, .{ .head = 2 });
            defer d.close(t.io);
            try setJournalMtimeMs(d, ts);
        }

        // sid-205 (newest): forks from out-of-window sid-001 and adds its own suffix ep!
        {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&b0);
            try jb.appendBatch(&b1_src);
            try jb.appendTurnEnd(2, .human, .done);
            try jb.appendBatch(&.{
                promptNode(3, 2, 205_000, "fork suffix"),
                modelTurnNode(4, 3, 205_000, .{ .route_key = &rk, .cost_microusd = 10 }),
            });
            try jb.appendTurnEnd(4, .human, .done);
            const d = try writeSessionFiles(a, tmp.dir, &proj_a, "sid-205", jb.buf.items, .{
                .head = 4,
                .fork_session = "sid-001",
            });
            defer d.close(t.io);
            try setJournalMtimeMs(d, 205_000);
        }

        // Verify mine enforces <= 200 cap AND deduplicates sid-205's inherited prefix from out-of-window sid-001!
        const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
        try t.expect(rep.truncated);
        try t.expectEqual(@as(usize, sig.max_segments), rep.included_segments);
        try t.expectEqual(@as(usize, 5), rep.omitted_segments);
        try t.expectEqual(@as(usize, 1), rep.exclusions.deduped_fork_episodes);
        // 200 included sessions * 10 microusd each = 2000 (sid-001's 777 is NOT double-counted in sid-205!).
        try t.expectEqual(@as(u64, 2000), rep.everyday.cost.known_cost_microusd);
        try t.expectEqual(@as(?i64, 6000), rep.coverage_start_ms);
        try t.expectEqual(@as(?i64, 205_000), rep.coverage_end_ms);

        // Add 3 explicit segments (timestamps 206_000, 207_000, 208_000) and verify combined exportBundle truncation!
        try tmp.dir.createDir(t.io, "feedback", .fromMode(0o700));
        const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
        defer fb_dir.close(t.io);
        for (1..4) |k| {
            const name = if (k < 3)
                try std.fmt.allocPrint(a, "{s}.{d:0>6}.jsonl", .{ &proj_a, k })
            else
                try std.fmt.allocPrint(a, "{s}.jsonl", .{&proj_a});
            const line = try uf.Envelope.encode(a, .{ .feedback = .{
                .id = try std.fmt.allocPrint(a, "fb-cap-{d}", .{k}),
                .ts_ms = @intCast(205_000 + k * 1000),
                .rating = .up,
                .target = .{ .type = .host },
            } });
            try fs.atomic(t.io, fb_dir, name, try std.fmt.allocPrint(a, "{s}\n", .{line}));
        }

        const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
        try t.expect(bundle.truncated);
        try t.expectEqual(@as(usize, sig.max_segments), bundle.included_segments);
        // 5 omitted by session cap + 3 oldest rendered sessions dropped to fit 3 newer explicit segments = 8 omitted!
        try t.expectEqual(@as(usize, 8), bundle.omitted_segments);
        try t.expectEqual(@as(usize, 3), bundle.omitted_records); // 3 rendered omitted sessions * 1 episode each
        try t.expectEqual(@as(usize, 3), bundle.included_explicit_records);
        try t.expectEqual(@as(usize, 197), bundle.episodes.len);
        try t.expectEqual(@as(?i64, 9000), bundle.coverage_start_ms);
        try t.expectEqual(@as(?i64, 208_000), bundle.coverage_end_ms);
        try t.expect(bundle.jsonl.len + 512 <= sig.max_export_bytes);
    }

    // Part 2: 5 implicit sessions totaling > 1 MiB JSONL -> whole-segment truncation strictly under 1 MiB.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");

        // Each episode JSON line is ~1.1 KiB -> 260 episodes per session ≈ 290 KiB/session -> 3 fit (~870 KiB), 4th exceeds 1 MiB!
        const eps_per_session: usize = 260;
        for (1..6) |s_idx| {
            var jb: JournalBuilder = .{ .a = a };
            try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
            var parent: u64 = 0;
            var nid: u64 = 1;
            const base_ts: i64 = @intCast(s_idx * 100_000);
            for (0..eps_per_session) |j| {
                const ts = base_ts + @as(i64, @intCast(j));
                try jb.appendBatch(&.{
                    promptNode(nid, parent, ts, "p"),
                    modelTurnNode(nid + 1, nid, ts, .{ .route_key = &rk, .fingerprint = "fp-1" }),
                });
                try jb.appendTurnEnd(nid + 1, .human, .done);
                parent = nid + 1;
                nid += 2;
            }
            const sid = try std.fmt.allocPrint(a, "big-{d}", .{s_idx});
            const d = try writeSessionFiles(a, tmp.dir, &proj_b, sid, jb.buf.items, .{ .head = parent });
            defer d.close(t.io);
            try setJournalMtimeMs(d, base_ts);
        }

        const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_b } });
        try t.expect(bundle.truncated);
        try t.expect(bundle.jsonl.len + 512 <= sig.max_export_bytes);
        try t.expect(bundle.included_segments >= 1 and bundle.included_segments < 5);
        try t.expectEqual(@as(usize, 5) - bundle.included_segments, bundle.omitted_segments);
        try t.expectEqual(bundle.included_segments * eps_per_session, bundle.episodes.len);
        try t.expectEqual(bundle.omitted_segments * eps_per_session, bundle.omitted_records);
        const first_kept: i64 = @intCast((6 - bundle.included_segments) * 100_000);
        try t.expectEqual(@as(?i64, first_kept), bundle.coverage_start_ms);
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

    // 1. Empty data root succeeds cleanly for both mine and exportBundle.
    {
        const empty_rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .all });
        try t.expectEqual(@as(usize, 0), empty_rep.included_segments);
        try t.expectEqual(@as(usize, 0), empty_rep.episodes.len);
        try t.expect(!empty_rep.truncated);

        const empty_bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .all });
        try t.expectEqual(@as(usize, 0), empty_bundle.included_records);
        try t.expectEqualStrings("", empty_bundle.jsonl);
        var md: Io.Writer.Allocating = .init(a);
        try sig.renderBundleMarkdown(&md.writer, empty_bundle);
        try t.expect(mem.find(u8, md.written(), "## Implicit Episodes\n\nNone.\n") != null);

        try t.expectError(error.InvalidStem, sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = "../bad" } }));
        try t.expectError(error.InvalidStem, sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = "../bad" } }));
    }

    const rk = try makeRoute(a, t.io, tmp.dir, "https://api.example.test/v1", "gpt-5.4");
    const branch_hash = m.BlobHash.of("main").hex();

    // 2. Session with:
    //    - Old episode (ts=1000) before since_ms=5000
    //    - New episode (ts=6000) preceded by bash_handover (node 3 -> origin_head for bg-1-1-0!),
    //      with 3 repeated failing tool_exec commands and `[context edit rejected:` hint, plus 2 steers!
    {
        const task_id = "bg-1-1-17";
        var marker_buf: [128]u8 = undefined;
        const receipt = try m.BashHandover.marker(&marker_buf, task_id);
        const h_cmd = "zig build test";
        const calls = [_]m.Call{
            .{ .call_id = "c-ho", .args = .{ .command = h_cmd } },
            .{ .call_id = "c-f1", .args = .{ .command = "zig   build   test" } },
            .{ .call_id = "c-f2", .args = .{ .command = "  zig build test  " } },
        };

        var jb: JournalBuilder = .{ .a = a };
        try jb.appendBatch(&.{rootNode("openai/gpt-5.4", &.{})});
        // Old episode (ts=1000)
        try jb.appendBatch(&.{
            promptNode(1, 0, 1000, "old task"),
            modelTurnNode(2, 1, 1100, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(2, .human, .done);

        // bash_handover committed right before the prompt batch (exact session.zig:402-415 order!)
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

        // Prompt batch referencing task_id + 2 consecutive failed model tool_execs (3rd repetition of "zig build test") + context_edit_rejected hint
        try jb.appendBatch(&.{
            promptNode(4, 3, 6000, "run build"),
            modelTurnNode(5, 4, 6100, .{ .route_key = &rk, .tool_calls = &calls }),
            toolExecNode(6, 5, 6200, .{ .call_id = "c-ho", .command = h_cmd, .task_id = task_id, .head_tail_output = receipt }),
            toolExecNode(7, 6, 6300, .{ .call_id = "c-f1", .command = "zig   build   test", .exit_code = 1 }),
            toolExecNode(8, 7, 6400, .{ .call_id = "c-f2", .command = "  zig build test  ", .exit_code = 1, .head_tail_output = "err\n[context edit rejected: invalid json]" }),
        });
        // Steer continuation + turn_end
        try jb.appendBatch(&.{
            steerNode(9, 8, 6500, "fix it"),
            steerNode(10, 9, 6550, "really fix it"),
            modelTurnNode(11, 10, 6600, .{ .route_key = &rk }),
        });
        try jb.appendTurnEnd(11, .human, .done);

        // Background result whose origin_head is bash_handover node 3!
        try jb.appendBatch(&.{.{
            .id = @fromBackingInt(12),
            .parent_id = @fromBackingInt(11),
            .ts_ms = 6700,
            .kind = .{ .background_result = .{
                .id = task_id,
                .origin_head = @fromBackingInt(3),
                .branch_ref = &branch_hash,
                .status = .exited,
                .exit_code = 1,
                .duration_ms = 200,
                .observed_bytes = 0,
                .saved_bytes = 0,
                .archive = null,
                .log_incomplete = false,
            } },
        }});

        const d = try writeSessionFiles(a, tmp.dir, &proj_a, "sess-ho", jb.buf.items, .{ .head = 12, .role = .advisor });
        d.close(t.io);
    }

    // Add 1 closed (promoted) feedback and 1 open (triaged) feedback on the new episode (4..11).
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-closed",
        .ts_ms = 6800,
        .rating = .up,
        .acceptance = .accepted,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-ho", .start_node = 4, .end_node = 11 },
        .binding = .bound,
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-closed",
        .fb_id = "fb-closed",
        .ts_ms = 6850,
        .status = .promoted,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-open",
        .ts_ms = 6900,
        .rating = .note,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-ho", .start_node = 4, .end_node = 11 },
        .binding = .bound,
    });

    const rep = try sig.mine(t.allocator, a, t.io, tmp.dir, .{
        .scope = .{ .stem = &proj_a },
        .since_ms = 5000,
    });
    try t.expectEqual(@as(usize, 1), rep.episodes.len);
    const e = rep.episodes[0];
    try t.expectEqual(@as(u64, 4), e.id.start_node);
    try t.expectEqual(@as(u64, 11), e.id.end_node);
    // bash_handover origin_head = 3 attributed to episode 4..11 with ZERO double counting of background_spawned!
    try t.expectEqual(@as(usize, 0), rep.exclusions.ambiguous_nodes);
    try t.expectEqual(@as(u32, 1), e.friction.background_spawned);
    try t.expectEqual(@as(u32, 1), e.friction.bg_failed);
    try t.expectEqual(@as(u32, 2), e.friction.failed_tools);
    try t.expectEqual(@as(u32, 2), e.friction.steer_messages);
    try t.expectEqual(@as(u64, 3), e.cost.human_interventions); // 1 prompt + 2 steers
    try t.expect(e.derived.failure_sequence);
    try t.expect(e.derived.repeated_prefix);
    try t.expect(e.derived.high_churn);
    try t.expect(e.derived.context_edit_rejected_hint);
    try t.expectEqual(@as(u32, 1), e.derived.context_edit_rejected_hint_count);
    try t.expect(!e.derived.low_friction_episode);

    // An open rating before the export window still contributes to the episode.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-old",
        .ts_ms = 4900,
        .rating = .down,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sess-ho", .start_node = 4, .end_node = 11 },
    });

    // exportBundle with open_only = true exports only fb-open in explicit_records, while preserving closed fb-closed's acceptance on the episode!
    const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{
        .scope = .{ .stem = &proj_a },
        .since_ms = 5000,
        .open_only = true,
    });
    try t.expectEqual(@as(usize, 1), bundle.explicit_records.len);
    try t.expectEqualStrings("fb-open", bundle.explicit_records[0].payload.id());
    try t.expectEqual(@as(usize, 1), bundle.episodes.len);
    try t.expectEqual(ep.AcceptanceState.accepted, bundle.episodes[0].outcome.acceptance);
    try t.expectEqual(1, bundle.episodes[0].outcome.ratings.down);
}

test "secret-bearing IDs stay distinct and join across explicit, implicit and mine exports" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const key = "secret-A";
    const other = "secret-B";
    const sid = "sess-" ++ key;
    const id = "fb-" ++ key;
    const profile = m.BlobHash.of("example overlay").hex();
    var jb: JournalBuilder = .{ .a = a };
    try jb.appendBatch(&.{rootNode("m", &.{})});
    try jb.appendBatch(&.{ promptNode(1, 0, 100, "task"), modelTurnNode(2, 1, 200, .{ .profile_hash = &profile, .run_purpose = .eval }) });
    try jb.appendBatch(&.{modelTurnNode(3, 2, 300, .{ .profile_hash = &profile, .run_purpose = .eval, .elapsed_s = 6 })});
    try jb.appendBatch(&.{shellReceiptNode(4, 3, 400, "pwd", 0)});
    const dir = try writeSessionFiles(a, tmp.dir, &proj_a, sid, jb.buf.items, .{ .head = 4 });
    defer dir.close(t.io);
    const snapshot = try S.inventory.peek(a, t.io, dir);
    const task = try fb.resolvePublishedTarget(a, &snapshot, &proj_a, sid, null);
    try t.expectEqual(@as(?u64, 3), task.end_node);
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = id,
        .ts_ms = 500,
        .rating = .up,
        .acceptance = .accepted,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = sid, .run_id = "run-" ++ key, .turn_seq = 1 },
        .binding = .pending,
    });
    _ = try fb.appendBind(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "bind-" ++ key,
        .fb_id = id,
        .ts_ms = 501,
        .status = .bound,
        .target = task,
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-" ++ key,
        .fb_id = id,
        .ts_ms = 502,
        .status = .triaged,
        .proposal_id = "proposal-" ++ key,
    });
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-" ++ other,
        .ts_ms = 503,
        .rating = .note,
        .target = task,
    });

    const secrets: sig.RedactSecrets = .{ .secret_values = &.{ key, other } };
    const scope: sig.Scope = .{ .stem = &proj_a };
    const report = try sig.mine(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });
    const bundle = try sig.exportBundle(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });
    const explicit = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = scope, .secrets = secrets });
    const records = bundle.explicit_records;
    try t.expectEqual(@as(usize, 4), records.len);
    const red = records[0].payload.feedback;
    try t.expect(!mem.eql(u8, red.id, records[3].payload.feedback.id));
    try t.expectEqualStrings(red.id, records[1].payload.bind.fb_id);
    try t.expectEqualStrings(red.id, records[2].payload.resolution.fb_id);
    try t.expectEqualStrings(red.id, explicit.records[0].payload.feedback.id);
    try t.expectEqualStrings(&profile, records[0].provenance.?.profile_hash.?);
    try t.expectEqual(@as(u64, 6000), report.excluded_strata[0].cost.known_duration_ms);
    for ([_]ep.Episode{ report.episodes[0], bundle.episodes[0] }) |episode| {
        try t.expectEqual(@as(u64, 3), episode.id.end_node);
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
    var explicit_md: Io.Writer.Allocating = .init(a);
    try fb.renderExportMarkdown(&explicit_md.writer, explicit);
    const report_json = try std.json.Stringify.valueAlloc(a, report, .{});
    for ([_][]const u8{ report_json, bundle.jsonl, md.written(), explicit.jsonl, explicit_md.written() }) |out| {
        try t.expect(mem.find(u8, out, key) == null and mem.find(u8, out, other) == null);
        try t.expect(mem.find(u8, out, red.id) != null);
        try t.expect(mem.find(u8, out, &profile) != null);
    }
}
