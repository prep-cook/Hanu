const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const uf = m.user_feedback;
const ep = m.episode;

fn chainHex(byte: u8) [64]u8 {
    return @splat(byte);
}

fn boundEpisodeEntry(
    id: []const u8,
    source: uf.Source,
    rating: uf.Rating,
    acceptance: ?uf.Acceptance,
    ts_ms: i64,
) uf.FoldedEntry {
    const tgt: uf.Target = .{
        .type = .episode,
        .project_key = "p1",
        .session_id = "s1",
        .start_node = 1,
        .end_node = 5,
    };
    return .{
        .feedback = .{
            .id = id,
            .ts_ms = ts_ms,
            .source = source,
            .rating = rating,
            .acceptance = acceptance,
            .target = tgt,
            .binding = .bound,
        },
        .binding = .bound,
        .target = tgt,
    };
}

fn childEntry(
    id: []const u8,
    target_type: uf.TargetType,
    rating: uf.Rating,
    binding: uf.BindState,
    acceptance: ?uf.Acceptance,
) uf.FoldedEntry {
    const tgt: uf.Target = .{
        .type = target_type,
        .project_key = "p1",
        .session_id = "s1",
        .node_id = 3,
        .call_id = if (target_type == .tool_call) "call-1" else null,
    };
    return .{
        .feedback = .{
            .id = id,
            .ts_ms = 500,
            .source = .human,
            .rating = rating,
            .acceptance = acceptance,
            .target = tgt,
            .binding = binding,
        },
        .binding = binding,
        .target = tgt,
    };
}

test "versioning, SignalParams defaults, and strict named enum parsing" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    try t.expectEqual(@as(u8, 1), ep.schema_version);
    try t.expectEqual(@as(u32, 1), ep.signal_algo_version);

    const defaults: ep.SignalParams = .{};
    try t.expectEqual(@as(u32, 1), defaults.algo_version);
    try t.expectEqual(@as(u32, 2), defaults.failure_seq_min_len);
    try t.expectEqual(@as(u32, 3), defaults.repeated_prefix_min_count);
    try t.expectEqual(@as(u32, 64), defaults.repeated_prefix_max_bytes);
    try t.expectEqual(@as(u32, 8), defaults.high_churn_min_tool_calls);
    try t.expectEqual(@as(u32, 6), defaults.high_churn_min_model_turns);
    try t.expectEqual(@as(u32, 2), defaults.high_churn_min_steers);

    inline for (.{
        .{ ep.Boundary, "recorded", ep.Boundary.recorded },
        .{ ep.EpisodeOrigin, "auto", ep.EpisodeOrigin.auto },
        .{ ep.EpisodePurpose, "rsi", ep.EpisodePurpose.rsi },
        .{ ep.ResponseStatus, "interrupted", ep.ResponseStatus.interrupted },
        .{ ep.Verification, "unknown", ep.Verification.unknown },
        .{ ep.AcceptanceState, "mixed", ep.AcceptanceState.mixed },
        .{ ep.TurnFilesCoverage, "partial", ep.TurnFilesCoverage.partial },
    }) |case| {
        const T, const name, const want = case;
        const wire = try a.print("\"{s}\"", .{name});
        try t.expectEqual(want, try std.json.parseFromSliceLeaky(T, a, wire, .{}));
        try t.expectEqual(want, try std.json.parseFromValueLeaky(T, a, .{ .string = name }, .{}));
        for ([_][]const u8{ "0", "1", "\"0\"", "\"bogus\"", "true", "null" }) |bad| {
            try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(T, a, bad, .{}));
        }
        try t.expectError(error.InvalidEnumTag, std.json.parseFromValueLeaky(T, a, .{ .integer = 0 }, .{}));
    }
}

test "EpisodePurpose conservative merge priority and mixed response configuration summary" {
    try t.expectEqual(ep.EpisodePurpose.unknown, ep.EpisodePurpose.fromRunPurpose(null));
    try t.expectEqual(ep.EpisodePurpose.normal, ep.EpisodePurpose.fromRunPurpose(.normal));
    try t.expectEqual(ep.EpisodePurpose.eval, ep.EpisodePurpose.fromRunPurpose(.eval));
    try t.expectEqual(ep.EpisodePurpose.rsi, ep.EpisodePurpose.fromRunPurpose(.rsi));

    // Conservative priority: eval > rsi > normal > unknown.
    const m_empty = ep.mergePurposes(&.{});
    try t.expectEqual(ep.EpisodePurpose.unknown, m_empty.purpose);
    try t.expect(!m_empty.mixed);

    const m_same = ep.mergePurposes(&.{ .normal, .normal });
    try t.expectEqual(ep.EpisodePurpose.normal, m_same.purpose);
    try t.expect(!m_same.mixed);

    const m_legacy_normal = ep.mergePurposes(&.{ .unknown, .normal });
    try t.expectEqual(ep.EpisodePurpose.normal, m_legacy_normal.purpose);
    try t.expect(m_legacy_normal.mixed);

    const m_normal_rsi = ep.mergePurposes(&.{ .normal, .rsi });
    try t.expectEqual(ep.EpisodePurpose.rsi, m_normal_rsi.purpose);
    try t.expect(m_normal_rsi.mixed);

    const m_rsi_eval = ep.mergePurposes(&.{ .rsi, .eval, .normal });
    try t.expectEqual(ep.EpisodePurpose.eval, m_rsi_eval.purpose);
    try t.expect(m_rsi_eval.mixed);

    // summarizeResponses preserves single config and clears episode-level model/route/effort when mixed.
    const r1: ep.ResponseRecord = .{
        .node_id = 2,
        .batch_chain = chainHex('a'),
        .ts_ms = 100,
        .model = "openai/gpt-5.4",
        .effort = .high,
        .route_key = "rk-1",
        .effective_prompt_hash = "ph-1",
        .run_purpose = .normal,
    };
    const single = ep.summarizeResponses(&.{r1});
    try t.expectEqual(ep.EpisodePurpose.normal, single.run_purpose);
    try t.expect(!single.mixed_run_purpose);
    try t.expect(!single.mixed_models);
    try t.expect(!single.mixed_efforts);
    try t.expect(!single.mixed_prompts);
    try t.expectEqualStrings("rk-1", single.route_key.?);
    try t.expectEqualStrings("openai/gpt-5.4", single.model.?);
    try t.expectEqual(@as(?m.Effort, .high), single.effort);

    const r2_mixed: ep.ResponseRecord = .{
        .node_id = 5,
        .batch_chain = chainHex('b'),
        .ts_ms = 200,
        .model = "anthropic/claude-opus",
        .effort = .medium,
        .route_key = "rk-2",
        .effective_prompt_hash = "ph-2",
        .run_purpose = .eval,
    };
    const mixed = ep.summarizeResponses(&.{ r1, r2_mixed });
    try t.expectEqual(ep.EpisodePurpose.eval, mixed.run_purpose);
    try t.expect(mixed.mixed_run_purpose);
    try t.expect(mixed.mixed_models);
    try t.expect(mixed.mixed_efforts);
    try t.expect(mixed.mixed_prompts);
    try t.expectEqual(@as(?[]const u8, null), mixed.route_key);
    try t.expectEqual(@as(?[]const u8, null), mixed.model);
    try t.expectEqual(@as(?m.Effort, null), mixed.effort);

    // Same model alias with different route_key still marks mixed_models and clears model/route_key.
    var r2_route = r1;
    r2_route.route_key = "rk-other";
    const mixed_route = ep.summarizeResponses(&.{ r1, r2_route });
    try t.expect(mixed_route.mixed_models);
    try t.expectEqual(@as(?[]const u8, null), mixed_route.route_key);
    try t.expectEqual(@as(?[]const u8, null), mixed_route.model);

    // isEveryday requires run_purpose == .normal AND origin == .human.
    const base_id: ep.EpisodeId = .{ .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 2 };
    try t.expect((ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .human, .run_purpose = .normal }).isEveryday());
    try t.expect(!(ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .auto, .run_purpose = .normal }).isEveryday());
    try t.expect(!(ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .unknown, .run_purpose = .normal }).isEveryday());
    try t.expect(!(ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .human, .run_purpose = .eval }).isEveryday());
    try t.expect(!(ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .human, .run_purpose = .rsi }).isEveryday());
    try t.expect(!(ep.Episode{ .id = base_id, .boundary = .recorded, .origin = .human, .run_purpose = .unknown }).isEveryday());
}

test "outcome, friction, and ratings stay strictly separated with conflict preservation" {
    // Zero-error completed episode with low_friction_episode == true keeps verification & acceptance unknown.
    const clean_cost: ep.EpisodeCost = .{ .responses_total = 1, .responses_completed = 1 };
    const clean_outcome: ep.EpisodeOutcome = .{};
    const clean_derived = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .cost = clean_cost,
        .outcome = clean_outcome,
    });
    try t.expect(clean_derived.low_friction_episode);
    try t.expectEqual(ep.Verification.unknown, clean_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.unknown, clean_outcome.acceptance);

    // Thumbs-up on episode never sets verification = pass or acceptance = accepted.
    const thumbs_up = [_]uf.FoldedEntry{
        boundEpisodeEntry("fb-up", .human, .up, null, 100),
    };
    const up_outcome = try ep.foldEpisodeOutcome(t.allocator, &thumbs_up);
    defer up_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, up_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.unknown, up_outcome.acceptance);
    try t.expectEqual(@as(usize, 0), up_outcome.acceptance_evidence.len);
    try t.expectEqual(@as(u64, 1), up_outcome.ratings.up);
    try t.expectEqual(@as(usize, 1), up_outcome.feedback_ids.len);

    // Child tool_call / model_turn complaints never set fail/rejected (even if an entry carried acceptance).
    const complaints = [_]uf.FoldedEntry{
        childEntry("fb-tool-down", .tool_call, .down, .bound, .rejected),
        childEntry("fb-turn-down", .model_turn, .down, .bound, .rejected),
        childEntry("fb-turn-note", .model_turn, .note, .bound, null),
        childEntry("fb-unbound", .episode, .down, .unbound, .rejected),
        childEntry("fb-pending", .episode, .down, .pending, .rejected),
        childEntry("fb-missing", .episode, .down, .missing_evidence, .rejected),
        childEntry("fb-session", .session, .up, .bound, .accepted),
        childEntry("fb-host", .host, .down, .bound, null),
    };
    const comp_outcome = try ep.foldEpisodeOutcome(t.allocator, &complaints);
    defer comp_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, comp_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.unknown, comp_outcome.acceptance);
    try t.expectEqual(@as(usize, 0), comp_outcome.acceptance_evidence.len);
    try t.expectEqual(@as(u64, 0), comp_outcome.ratings.down);
    try t.expectEqual(@as(u64, 2), comp_outcome.ratings.child_down);
    try t.expectEqual(@as(u64, 1), comp_outcome.ratings.child_note);
    try t.expectEqual(@as(usize, 3), comp_outcome.feedback_ids.len);

    // Conflicting accepted + rejected -> .mixed preserving all sources; duplicate IDs ignored.
    const conflict_entries = [_]uf.FoldedEntry{
        boundEpisodeEntry("fb-1", .human, .up, .accepted, 1000),
        boundEpisodeEntry("fb-1", .human, .up, .accepted, 1000),
        boundEpisodeEntry("fb-2", .eval, .down, .rejected, 2000),
        boundEpisodeEntry("fb-3", .advisor, .note, .accepted, 3000),
    };
    const folded_acc = try ep.foldAcceptance(t.allocator, &conflict_entries);
    defer folded_acc.deinit(t.allocator);
    try t.expectEqual(ep.AcceptanceState.mixed, folded_acc.state);
    try t.expectEqual(@as(usize, 3), folded_acc.evidence.len);
    try t.expectEqualStrings("fb-1", folded_acc.evidence[0].fb_id);
    try t.expectEqual(uf.Source.human, folded_acc.evidence[0].source);
    try t.expectEqual(uf.Acceptance.accepted, folded_acc.evidence[0].value);
    try t.expectEqualStrings("fb-2", folded_acc.evidence[1].fb_id);
    try t.expectEqual(uf.Source.eval, folded_acc.evidence[1].source);
    try t.expectEqual(uf.Acceptance.rejected, folded_acc.evidence[1].value);
    try t.expectEqualStrings("fb-3", folded_acc.evidence[2].fb_id);
    try t.expectEqual(uf.Source.advisor, folded_acc.evidence[2].source);

    const conflict_outcome = try ep.foldEpisodeOutcome(t.allocator, &conflict_entries);
    defer conflict_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, conflict_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.mixed, conflict_outcome.acceptance);
    try t.expectEqual(@as(usize, 3), conflict_outcome.acceptance_evidence.len);
    try t.expectEqual(@as(u64, 1), conflict_outcome.ratings.up);
    try t.expectEqual(@as(u64, 1), conflict_outcome.ratings.down);
    try t.expectEqual(@as(u64, 1), conflict_outcome.ratings.note);

    // mergeOutcome: verifiedCount excludes unknown; verifiedPassRate returns null when verified == 0.
    var summary: ep.OutcomeSummary = .{};
    summary.include(up_outcome);
    summary.include(conflict_outcome);
    try t.expectEqual(@as(u64, 2), summary.episodes);
    try t.expectEqual(@as(u64, 0), summary.verifiedCount());
    try t.expectEqual(@as(?f64, null), summary.verifiedPassRate());
    try t.expectEqual(@as(u64, 2), summary.verified_unknown);
    try t.expectEqual(@as(u64, 1), summary.acceptance_unknown);
    try t.expectEqual(@as(u64, 1), summary.acceptance_mixed);

    const verified_pair = ep.mergeOutcome(
        ep.OutcomeSummary.fromEpisode(.{ .verification = .pass, .acceptance = .accepted }),
        ep.mergeOutcome(
            ep.OutcomeSummary.fromEpisode(.{ .verification = .pass }),
            ep.OutcomeSummary.fromEpisode(.{ .verification = .fail, .acceptance = .rejected }),
        ),
    );
    const combined = ep.mergeOutcome(summary, verified_pair);
    try t.expectEqual(@as(u64, 5), combined.episodes);
    try t.expectEqual(@as(u64, 3), combined.verifiedCount());
    try t.expectEqual(@as(u64, 2), combined.verified_pass);
    try t.expectEqual(@as(u64, 1), combined.verified_fail);
    try t.expectEqual(@as(u64, 2), combined.verified_unknown);
    try t.expectApproxEqAbs(@as(f64, 2.0 / 3.0), combined.verifiedPassRate().?, 1e-12);
}

test "cost honesty preserves missing gaps as null and never zero-fills incomplete or interrupted turns" {
    // Completed turn keeps recorded metrics (including measured zeros); incomplete/interrupted keep null.
    const completed_mt: m.ModelTurn = .{
        .model = "openai/gpt-5.4",
        .status = .completed,
        .usage = .{
            .input = 1000,
            .cached = 200,
            .output = 300,
            .cost_microusd = 4500,
            .cost_estimated = true,
            .elapsed_s = 4,
        },
        .tool_calls = &.{.{ .call_id = "c1", .args = .{ .command = "true" } }},
    };
    const incomplete_mt: m.ModelTurn = .{
        .model = "openai/gpt-5.4",
        .status = .incomplete,
    };
    const interrupted_mt: m.ModelTurn = .{
        .model = "openai/gpt-5.4",
        .status = .interrupted,
    };

    const r_ok = ep.ResponseRecord.fromModelTurn(2, chainHex('1'), 1000, completed_mt, false, false);
    try t.expectEqual(@as(?u64, 1000), r_ok.input_tokens);
    try t.expectEqual(@as(?u64, 200), r_ok.cached_tokens);
    try t.expectEqual(@as(?u64, 300), r_ok.output_tokens);
    try t.expectEqual(@as(?u64, 4500), r_ok.cost_microusd);
    try t.expect(r_ok.cost_estimated);
    try t.expectEqual(@as(?u64, 4), r_ok.elapsed_s);
    try t.expectEqual(@as(u32, 1), r_ok.tool_calls_count);

    for ([_]m.ModelTurn{ incomplete_mt, interrupted_mt }) |mt| {
        const rec = ep.ResponseRecord.fromModelTurn(3, chainHex('2'), 2000, mt, false, false);
        try t.expectEqual(@as(?u64, null), rec.input_tokens);
        try t.expectEqual(@as(?u64, null), rec.cached_tokens);
        try t.expectEqual(@as(?u64, null), rec.output_tokens);
        try t.expectEqual(@as(?u64, null), rec.cost_microusd);
        try t.expect(!rec.cost_estimated);
        try t.expectEqual(@as(?u64, null), rec.elapsed_s);
    }

    // Complete cost returns exact values.
    const c_complete = ep.EpisodeCost.fromResponses(&.{r_ok}, 1, 5200);
    try t.expectEqual(@as(?u64, 4500), c_complete.completeCostMicrousd());
    try t.expectEqual(@as(?u64, 1300), c_complete.completeTokens());
    try t.expectEqual(@as(?u64, 4000), c_complete.completeDurationMs());
    try t.expectEqual(@as(?u64, 5200), c_complete.duration_wall_ms);

    // Unpriced completed response keeps tokens & duration complete while cost becomes null.
    var r_unpriced = r_ok;
    r_unpriced.cost_microusd = null;
    r_unpriced.cost_estimated = true; // ignored when cost_microusd == null
    const c_unpriced = ep.EpisodeCost.fromResponses(&.{r_unpriced}, 1, 2000);
    try t.expectEqual(@as(?u64, null), c_unpriced.completeCostMicrousd());
    try t.expectEqual(@as(u64, 1), c_unpriced.missing_cost_responses);
    try t.expect(!c_unpriced.cost_estimated);
    try t.expectEqual(@as(?u64, 1300), c_unpriced.completeTokens());
    try t.expectEqual(@as(?u64, 4000), c_unpriced.completeDurationMs());

    // Partial tokens (input known, output missing) still count as missing tokens.
    var r_partial_tok = r_ok;
    r_partial_tok.output_tokens = null;
    r_partial_tok.elapsed_s = null;
    const c_gap = ep.EpisodeCost.fromResponses(&.{ r_ok, r_partial_tok }, 2, null);
    try t.expectEqual(@as(u64, 2000), c_gap.known_input_tokens);
    try t.expectEqual(@as(u64, 300), c_gap.known_output_tokens);
    try t.expectEqual(@as(u64, 1), c_gap.missing_tokens_responses);
    try t.expectEqual(@as(u64, 1), c_gap.missing_duration_responses);
    try t.expectEqual(@as(?u64, null), c_gap.completeTokens());
    try t.expectEqual(@as(?u64, null), c_gap.completeDurationMs());
    try t.expectEqual(@as(?u64, 9000), c_gap.completeCostMicrousd());

    // mergeCost preserves monoid identity with empty EpisodeCost and propagates gaps honestly.
    const id_left = ep.mergeCost(.{}, c_complete);
    try t.expectEqualDeep(c_complete, id_left);
    const id_right = ep.mergeCost(c_complete, .{});
    try t.expectEqualDeep(c_complete, id_right);

    const both_wall = ep.mergeCost(c_complete, c_unpriced);
    try t.expectEqual(@as(?u64, 7200), both_wall.duration_wall_ms);
    try t.expectEqual(@as(u64, 4500), both_wall.known_cost_microusd);
    try t.expectEqual(@as(u64, 1), both_wall.missing_cost_responses);
    try t.expectEqual(@as(?u64, null), both_wall.completeCostMicrousd());
    try t.expectEqual(@as(?u64, 2600), both_wall.completeTokens());

    const wall_gap = ep.mergeCost(c_complete, c_gap);
    try t.expectEqual(@as(?u64, null), wall_gap.duration_wall_ms);
    try t.expectEqual(@as(?u64, null), wall_gap.completeTokens());
    try t.expectEqual(@as(?u64, null), wall_gap.completeDurationMs());
    try t.expectEqual(@as(?u64, 13500), wall_gap.completeCostMicrousd());
}

test "TurnFilesCoverage and NodeFrictionFacts keep missing or partial turn_files null" {
    var facts: ep.NodeFrictionFacts = .{};
    try t.expectEqual(ep.TurnFilesCoverage.missing, facts.turn_files_state);
    try t.expectEqual(@as(?u32, null), facts.changed_files_count);
    try t.expect(facts.validTurnFilesInvariant());
    try t.expect(!facts.hasFriction());

    facts.setTurnFiles(.{ .state = .unavailable, .files = &.{.{ .path = "a", .status = .M }} });
    try t.expectEqual(ep.TurnFilesCoverage.unavailable, facts.turn_files_state);
    try t.expectEqual(@as(?u32, null), facts.changed_files_count);

    facts.setTurnFiles(.{ .state = .not_git });
    try t.expectEqual(ep.TurnFilesCoverage.unavailable, facts.turn_files_state);
    try t.expectEqual(@as(?u32, null), facts.changed_files_count);

    facts.setTurnFiles(.{ .state = .ok, .truncated = true, .files = &.{.{ .path = "a", .status = .M }} });
    try t.expectEqual(ep.TurnFilesCoverage.partial, facts.turn_files_state);
    try t.expectEqual(@as(?u32, null), facts.changed_files_count);

    // Only `.complete` reports a count, including verified 0 changes.
    facts.setTurnFiles(.{ .state = .ok, .truncated = false, .files = &.{} });
    try t.expectEqual(ep.TurnFilesCoverage.complete, facts.turn_files_state);
    try t.expectEqual(@as(?u32, 0), facts.changed_files_count);

    facts.setTurnFiles(.{ .state = .ok, .truncated = false, .files = &.{
        .{ .path = "a.zig", .status = .A },
        .{ .path = "b.zig", .status = .M },
    } });
    try t.expectEqual(ep.TurnFilesCoverage.complete, facts.turn_files_state);
    try t.expectEqual(@as(?u32, 2), facts.changed_files_count);

    // Neutral activity (context_edits, clean background_spawned) is not friction.
    facts.context_edits = 2;
    facts.background_spawned = 1;
    try t.expect(!facts.hasFriction());

    // Tool and background failures register accurately.
    facts.recordToolExec(.{ .call_id = "c0", .exit_code = 0 });
    facts.recordToolExec(.{ .call_id = "c1", .task_id = "bg-1-1-1" });
    try t.expect(!facts.hasFriction());

    facts.recordToolExec(.{ .call_id = "c2", .exit_code = 1 });
    facts.recordToolExec(.{ .call_id = "c3", .timed_out = true });
    facts.recordToolExec(.{ .call_id = "c4", .cancelled = true });
    try t.expectEqual(@as(u32, 1), facts.failed_tools);
    try t.expectEqual(@as(u32, 1), facts.timed_out_tools);
    try t.expectEqual(@as(u32, 1), facts.cancelled_tools);
    try t.expect(facts.hasFriction());

    var bg_facts: ep.NodeFrictionFacts = .{};
    const base_bg: m.BackgroundResult = .{
        .id = "bg-1-1-1",
        .origin_head = @fromBackingInt(2),
        .branch_ref = &chainHex('a'),
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 10,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    };
    bg_facts.recordBackgroundResult(base_bg);
    try t.expect(!bg_facts.hasFriction());

    var bg_fail = base_bg;
    bg_fail.exit_code = 2;
    bg_facts.recordBackgroundResult(bg_fail);
    var bg_sig = base_bg;
    bg_sig.status = .signaled;
    bg_sig.exit_code = null;
    bg_sig.signal = 9;
    bg_facts.recordBackgroundResult(bg_sig);
    var bg_to = base_bg;
    bg_to.status = .timeout;
    bg_to.exit_code = null;
    bg_facts.recordBackgroundResult(bg_to);
    var bg_cancel = base_bg;
    bg_cancel.status = .cancelled;
    bg_cancel.exit_code = null;
    bg_facts.recordBackgroundResult(bg_cancel);
    var bg_spawn = base_bg;
    bg_spawn.status = .spawn_failed;
    bg_spawn.exit_code = null;
    bg_spawn.cause = "enoent";
    bg_facts.recordBackgroundResult(bg_spawn);

    try t.expectEqual(@as(u32, 2), bg_facts.bg_failed);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_timed_out);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_cancelled);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_spawn_failed);
    try t.expect(bg_facts.hasFriction());
}

test "derived signals compute failure_sequence, UTF-8 safe repeated_prefix, high_churn, context_edit_rejected_hint, and low_friction_episode" {
    // 1. UTF-8 safe command prefix normalization (<= 64 B, whitespace trimmed/collapsed, never splits codepoint).
    const cjk_prefix = "   zig\tbuild\n  --note   ";
    var cjk_buf: [cjk_prefix.len + 3 * 30 + 3]u8 = undefined;
    @memcpy(cjk_buf[0..cjk_prefix.len], cjk_prefix);
    for (0..30) |i| @memcpy(cjk_buf[cjk_prefix.len + i * 3 ..][0..3], "界");
    @memcpy(cjk_buf[cjk_prefix.len + 90 ..], "   ");
    const norm_cjk = try ep.normalizeCommandPrefix(t.allocator, &cjk_buf, 64);
    defer t.allocator.free(norm_cjk);
    try t.expect(norm_cjk.len <= 64);
    try t.expect(std.unicode.utf8ValidateSlice(norm_cjk));
    try t.expect(std.mem.startsWith(u8, norm_cjk, "zig build --note 界"));
    try t.expect(norm_cjk[norm_cjk.len - 1] != ' ');

    // 4-byte emoji straddling the 64-byte boundary.
    var emoji_buf: [62 + 4 + 4]u8 = undefined;
    @memset(emoji_buf[0..62], 'a');
    @memcpy(emoji_buf[62..66], "🌐");
    @memcpy(emoji_buf[66..70], "tail");
    const norm_emoji = try ep.normalizeCommandPrefix(t.allocator, &emoji_buf, 64);
    defer t.allocator.free(norm_emoji);
    try t.expectEqual(@as(usize, 62), norm_emoji.len);
    try t.expect(std.unicode.utf8ValidateSlice(norm_emoji));

    // Ill-formed UTF-8 bytes are sanitized rather than producing invalid UTF-8.
    const bad_utf8 = try ep.normalizeCommandPrefix(t.allocator, "  cmd \xff\xfe arg  ", 64);
    defer t.allocator.free(bad_utf8);
    try t.expect(std.unicode.utf8ValidateSlice(bad_utf8));
    try t.expect(bad_utf8.len <= 64);

    // Space right at byte 64 is never emitted as a trailing space.
    var trailing_sp: [65]u8 = undefined;
    @memset(trailing_sp[0..63], 'a');
    trailing_sp[63] = ' ';
    trailing_sp[64] = 'b';
    const norm_sp = try ep.normalizeCommandPrefix(t.allocator, &trailing_sp, 64);
    defer t.allocator.free(norm_sp);
    try t.expectEqual(@as(usize, 63), norm_sp.len);
    try t.expect(norm_sp[norm_sp.len - 1] == 'a');

    // Commands sharing the exact same first 64 normalized bytes collapse into one repeated prefix,
    // while commands differing before byte 64 stay distinct.
    const long_stem = "zig build test --filter=very_long_shared_prefix_for_episode_test";
    try t.expectEqual(@as(usize, 64), long_stem.len);
    const same_stem_tools = [_]m.ToolExec{
        .{ .call_id = "1", .command = long_stem ++ " --case=1", .exit_code = 0 },
        .{ .call_id = "2", .command = "  " ++ long_stem ++ "\t--case=2", .exit_code = 0 },
        .{ .call_id = "3", .command = long_stem ++ " --case=3", .exit_code = 0 },
    };
    const d_stem = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &same_stem_tools,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 3), d_stem.max_repeated_prefix);
    try t.expect(d_stem.repeated_prefix);
    try t.expect(!d_stem.low_friction_episode);

    // Single failed tool call prevents low_friction_episode even when below failure_seq_min_len.
    const one_fail = [_]m.ToolExec{.{ .call_id = "1", .command = "false", .exit_code = 1 }};
    const d_one_fail = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &one_fail,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 1), d_one_fail.max_failure_sequence);
    try t.expect(!d_one_fail.failure_sequence);
    try t.expect(!d_one_fail.low_friction_episode);

    // 2. failure_sequence: consecutive non-ok only (interleaved ok or background handover resets streak).
    const non_consec = [_]m.ToolExec{
        .{ .call_id = "1", .command = "zig test", .exit_code = 1 },
        .{ .call_id = "2", .command = "echo ok", .exit_code = 0 },
        .{ .call_id = "3", .command = "zig test", .timed_out = true },
        .{ .call_id = "4", .command = "sleep 9", .task_id = "bg-1-1-1" },
        .{ .call_id = "5", .command = "zig test", .cancelled = true },
    };
    const d_non_consec = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &non_consec,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 1), d_non_consec.max_failure_sequence);
    try t.expect(!d_non_consec.failure_sequence);
    // All three "zig test" calls trigger repeated_prefix (count == 3 >= 3).
    try t.expectEqual(@as(u32, 3), d_non_consec.max_repeated_prefix);
    try t.expect(d_non_consec.repeated_prefix);
    try t.expect(!d_non_consec.low_friction_episode);

    // Consecutive failures + context_edit_rejected_hint.
    const consec = [_]m.ToolExec{
        .{ .call_id = "1", .command = "  git\tstatus  ", .exit_code = 1, .head_tail_output = "err\n[context edit rejected: OpenTurn at EOF]" },
        .{ .call_id = "2", .command = "git   status\n", .timed_out = true, .head_tail_output = "timeout" },
        .{ .call_id = "3", .command = "git status", .cancelled = true, .head_tail_output = "[context edit rejected: InvalidJsonl]" },
    };
    const d_consec = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &consec,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 3), d_consec.max_failure_sequence);
    try t.expect(d_consec.failure_sequence);
    try t.expectEqual(@as(u32, 3), d_consec.max_repeated_prefix);
    try t.expect(d_consec.repeated_prefix);
    try t.expect(d_consec.context_edit_rejected_hint);
    try t.expectEqual(@as(u32, 2), d_consec.context_edit_rejected_hint_count);
    try t.expect(!d_consec.low_friction_episode);

    // 3. high_churn thresholds: 8 tool calls OR 6 model turns OR 2 steers.
    const just_below = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .cost = .{ .responses_total = 5, .responses_completed = 5, .tool_calls_total = 7 },
        .friction = .{ .steer_messages = 1 },
    });
    try t.expect(!just_below.high_churn);

    try t.expect((try ep.deriveSignals(t.allocator, .{
        .cost = .{ .responses_total = 1, .responses_completed = 1, .tool_calls_total = 8 },
    })).high_churn);
    try t.expect((try ep.deriveSignals(t.allocator, .{
        .cost = .{ .responses_total = 6, .responses_completed = 6 },
    })).high_churn);
    try t.expect((try ep.deriveSignals(t.allocator, .{
        .friction = .{ .steer_messages = 2 },
    })).high_churn);

    // 4. low_friction_episode strict gating: flip each single requirement and confirm false.
    const baseline_input: ep.DeriveInput = .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .off_lineage = false,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
        .friction = .{},
        .outcome = .{ .ratings = .{ .up = 1, .note = 1 } },
    };
    const base_sig = try ep.deriveSignals(t.allocator, baseline_input);
    try t.expect(base_sig.low_friction_episode);

    // Non-recorded boundaries -> false.
    for ([_]ep.Boundary{ .inferred, .open }) |b| {
        var inp = baseline_input;
        inp.boundary = b;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // Non-human origin -> false.
    for ([_]ep.EpisodeOrigin{ .auto, .unknown }) |orig| {
        var inp = baseline_input;
        inp.origin = orig;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // Non-done stop reason or null -> false.
    for ([_]?m.StopReason{ null, .cancelled, .timeout, .@"error", .stream_dropped_after_tool }) |sr| {
        var inp = baseline_input;
        inp.stop_reason = sr;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // Zero completed responses -> false.
    {
        var inp = baseline_input;
        inp.cost.responses_completed = 0;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // off_lineage -> false.
    {
        var inp = baseline_input;
        inp.off_lineage = true;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // Negative feedback (task down, child down, rejected, mixed) -> false.
    for ([_]ep.EpisodeOutcome{
        .{ .ratings = .{ .down = 1 } },
        .{ .ratings = .{ .child_down = 1 } },
        .{ .acceptance = .rejected },
        .{ .acceptance = .mixed },
        .{ .verification = .fail },
    }) |neg| {
        var inp = baseline_input;
        inp.outcome = neg;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    // Direct node friction -> false.
    {
        var inp = baseline_input;
        inp.friction.stream_dropped_after_tool = true;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }
    {
        var inp = baseline_input;
        inp.friction.effects_unknown_reported = true;
        try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
    }

    // 5. algo_version + params are serialized in DerivedSignals and full Episode JSON round-trips.
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const sig_json = try std.json.Stringify.valueAlloc(a, base_sig, .{});
    try t.expect(std.mem.find(u8, sig_json, "\"algo_version\":1") != null);
    try t.expect(std.mem.find(u8, sig_json, "\"params\":{") != null);
    try t.expect(std.mem.find(u8, sig_json, "\"repeated_prefix_max_bytes\":64") != null);
    try t.expectEqualDeep(base_sig, try std.json.parseFromSliceLeaky(ep.DerivedSignals, a, sig_json, .{}));

    const resp = ep.ResponseRecord.fromModelTurn(2, chainHex('c'), 1000, .{
        .model = "openai/gpt-5.4",
        .status = .completed,
        .usage = .{ .input = 10, .cached = 2, .output = 5, .cost_microusd = 99, .elapsed_s = 1 },
    }, false, false);
    const full_ep: ep.Episode = .{
        .id = .{ .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 2, .cutoff = .{ .head = 2, .ts_ms = 1000 } },
        .boundary = .open,
        .origin = .human,
        .run_purpose = .normal,
        .model = "openai/gpt-5.4",
        .start_ts_ms = 900,
        .end_ts_ms = 1000,
        .responses = &.{resp},
        .derived = base_sig,
        .cost = ep.EpisodeCost.fromResponses(&.{resp}, 1, 100),
    };
    const ep_json = try std.json.Stringify.valueAlloc(a, full_ep, .{});
    const want_chain = try a.print("\"batch_chain\":\"{s}\"", .{&chainHex('c')});
    try t.expect(std.mem.find(u8, ep_json, want_chain) != null);
    const parsed_ep = try std.json.parseFromSliceLeaky(ep.Episode, a, ep_json, .{});
    try t.expectEqualDeep(full_ep, parsed_ep);
}

test "computeDrift detects A -> B -> A oscillation with 1 hint and never triggers on null absence" {
    // A -> B -> A (supplied out of chronological order to verify sorting).
    const aba = try ep.computeDrift(t.allocator, "rk-1", &.{
        .{ .ts_ms = 3000, .system_fingerprint = "fp-A", .order_key = 3 },
        .{ .ts_ms = 1000, .system_fingerprint = "fp-A", .order_key = 1 },
        .{ .ts_ms = 2000, .system_fingerprint = "fp-B", .order_key = 2 },
    });
    defer aba.deinit(t.allocator);

    try t.expectEqualStrings("rk-1", aba.route_key);
    try t.expectEqual(@as(u64, 3), aba.total_responses);
    try t.expectEqual(@as(u64, 3), aba.observed_fingerprint_count);
    try t.expectEqual(@as(u64, 0), aba.missing_fingerprint_count);
    try t.expectEqual(@as(?i64, 1000), aba.window_start_ms);
    try t.expectEqual(@as(?i64, 3000), aba.window_end_ms);
    try t.expectEqual(@as(usize, 2), aba.distinct_fingerprints.len);
    try t.expectEqualStrings("fp-A", aba.distinct_fingerprints[0].fingerprint);
    try t.expectEqual(@as(u64, 2), aba.distinct_fingerprints[0].count);
    try t.expectEqual(@as(i64, 1000), aba.distinct_fingerprints[0].first_ts_ms);
    try t.expectEqual(@as(i64, 3000), aba.distinct_fingerprints[0].last_ts_ms);
    try t.expectEqualStrings("fp-B", aba.distinct_fingerprints[1].fingerprint);
    try t.expectEqual(@as(u64, 1), aba.distinct_fingerprints[1].count);

    try t.expectEqual(@as(usize, 2), aba.transitions.len);
    try t.expectEqualStrings("fp-A", aba.transitions[0].from);
    try t.expectEqualStrings("fp-B", aba.transitions[0].to);
    try t.expectEqual(@as(i64, 2000), aba.transitions[0].ts_ms);
    try t.expectEqualStrings("fp-B", aba.transitions[1].from);
    try t.expectEqualStrings("fp-A", aba.transitions[1].to);
    try t.expectEqual(@as(i64, 3000), aba.transitions[1].ts_ms);

    try t.expect(aba.oscillation_detected);
    try t.expect(aba.drift_hint);
    try t.expectEqual(@as(u8, 1), aba.drift_hint_count);

    // Repeated oscillations still raise at most ONE drift hint per route/window.
    const many = try ep.computeDrift(t.allocator, "rk-1", &.{
        .{ .ts_ms = 10, .system_fingerprint = "A" },
        .{ .ts_ms = 20, .system_fingerprint = "B" },
        .{ .ts_ms = 30, .system_fingerprint = "A" },
        .{ .ts_ms = 40, .system_fingerprint = "C" },
        .{ .ts_ms = 50, .system_fingerprint = "B" },
    });
    defer many.deinit(t.allocator);
    try t.expectEqual(@as(usize, 4), many.transitions.len);
    try t.expect(many.oscillation_detected);
    try t.expect(many.drift_hint);
    try t.expectEqual(@as(u8, 1), many.drift_hint_count);

    // Monotone shift A -> B -> C triggers drift_hint without oscillation.
    const shift = try ep.computeDrift(t.allocator, "rk-2", &.{
        .{ .ts_ms = 100, .system_fingerprint = "A" },
        .{ .ts_ms = 200, .system_fingerprint = "B" },
        .{ .ts_ms = 300, .system_fingerprint = "C" },
    });
    defer shift.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), shift.transitions.len);
    try t.expect(!shift.oscillation_detected);
    try t.expect(shift.drift_hint);
    try t.expectEqual(@as(u8, 1), shift.drift_hint_count);

    // A -> null -> A records missing_fingerprint_count == 1 and NEVER triggers drift!
    const null_gap = try ep.computeDrift(t.allocator, "rk-3", &.{
        .{ .ts_ms = 100, .system_fingerprint = "fp-A" },
        .{ .ts_ms = 200, .system_fingerprint = null },
        .{ .ts_ms = 300, .system_fingerprint = "fp-A" },
    });
    defer null_gap.deinit(t.allocator);
    try t.expectEqual(@as(u64, 3), null_gap.total_responses);
    try t.expectEqual(@as(u64, 2), null_gap.observed_fingerprint_count);
    try t.expectEqual(@as(u64, 1), null_gap.missing_fingerprint_count);
    try t.expectEqual(@as(usize, 1), null_gap.distinct_fingerprints.len);
    try t.expectEqual(@as(u64, 2), null_gap.distinct_fingerprints[0].count);
    try t.expectEqual(@as(usize, 0), null_gap.transitions.len);
    try t.expect(!null_gap.oscillation_detected);
    try t.expect(!null_gap.drift_hint);
    try t.expectEqual(@as(u8, 0), null_gap.drift_hint_count);

    // All-null and empty windows never trigger drift.
    const all_null = try ep.computeDrift(t.allocator, "rk-4", &.{
        .{ .ts_ms = 10, .system_fingerprint = null },
        .{ .ts_ms = 20, .system_fingerprint = "" },
    });
    defer all_null.deinit(t.allocator);
    try t.expectEqual(@as(u64, 2), all_null.missing_fingerprint_count);
    try t.expect(!all_null.drift_hint);
    try t.expectEqual(@as(u8, 0), all_null.drift_hint_count);

    const empty = try ep.computeDrift(t.allocator, "rk-5", &.{});
    defer empty.deinit(t.allocator);
    try t.expectEqual(@as(u64, 0), empty.total_responses);
    try t.expectEqual(@as(?i64, null), empty.window_start_ms);
    try t.expectEqual(@as(?i64, null), empty.window_end_ms);
    try t.expect(!empty.drift_hint);

    // A -> null -> B -> null -> A tracks missing gaps while still detecting oscillation with 1 hint,
    // and DriftSummary JSON round-trips cleanly.
    const gapped_aba = try ep.computeDrift(t.allocator, "rk-6", &.{
        .{ .ts_ms = 10, .system_fingerprint = "A" },
        .{ .ts_ms = 20, .system_fingerprint = null },
        .{ .ts_ms = 30, .system_fingerprint = "B" },
        .{ .ts_ms = 40, .system_fingerprint = null },
        .{ .ts_ms = 50, .system_fingerprint = "A" },
    });
    defer gapped_aba.deinit(t.allocator);
    try t.expectEqual(@as(u64, 2), gapped_aba.missing_fingerprint_count);
    try t.expectEqual(@as(u64, 3), gapped_aba.observed_fingerprint_count);
    try t.expectEqual(@as(usize, 2), gapped_aba.transitions.len);
    try t.expect(gapped_aba.oscillation_detected);
    try t.expect(gapped_aba.drift_hint);
    try t.expectEqual(@as(u8, 1), gapped_aba.drift_hint_count);

    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const drift_json = try std.json.Stringify.valueAlloc(a, gapped_aba, .{});
    const parsed_drift = try std.json.parseFromSliceLeaky(ep.DriftSummary, a, drift_json, .{});
    try t.expectEqualDeep(gapped_aba, parsed_drift);
}

test "response durations use monotonic deltas, preserve missing samples and reset on a new run" {
    const elapsed = [_]?u64{ 3, 7, 7, 1, 4, null };
    var records: [elapsed.len]ep.ResponseRecord = undefined;
    for (&records, elapsed, 0..) |*r, sec, i| {
        r.* = .{ .node_id = i, .batch_chain = chainHex('a'), .ts_ms = 0, .model = "m", .elapsed_s = sec };
    }
    const cost = ep.EpisodeCost.fromResponses(&records, 1, null);
    try t.expectEqual(@as(u64, 11000), cost.known_duration_ms);
    try t.expectEqual(@as(u64, 1), cost.missing_duration_responses);
    try t.expect(cost.completeDurationMs() == null);
    try t.expectEqual(@as(?u64, 7000), ep.EpisodeCost.fromResponses(records[0..3], 1, null).completeDurationMs());
    for (records, elapsed) |r, sec| try t.expectEqual(sec, r.elapsed_s);
}

test "a context rejection hint requires a complete final host diagnostic line" {
    for ([_][]const u8{
        "const marker = \"[context edit rejected: \";",
        "    [context edit rejected: InvalidJsonl]",
        "[context edit rejected: InvalidJsonl]\nmore output",
        "[context edit rejected: InvalidJsonl]\n",
        "[context edit rejected:InvalidJsonl]",
        "[context edit rejected: ]",
        "[context edit rejected: unfinished",
    }) |output| {
        const derived = try ep.deriveSignals(t.allocator, .{ .model_tools = &.{.{
            .call_id = "c",
            .exit_code = 0,
            .head_tail_output = output,
        }} });
        try t.expect(!derived.context_edit_rejected_hint);
        try t.expectEqual(@as(u32, 0), derived.context_edit_rejected_hint_count);
    }
}

test "turn and response provenance agree for mixed profiles, null fields and routes" {
    const base: m.ModelTurn = .{
        .model = "m",
        .route_key = "rk",
        .profile_hash = "profile-a",
        .effective_prompt_hash = "prompt",
        .system_fingerprint = "fp",
        .served_model = "served",
        .effort = .high,
    };
    var other = base;
    other.profile_hash = null;
    other.effort = null;
    other.system_fingerprint = null;
    const turns = [_]m.ModelTurn{ base, other, base };
    var responses: [turns.len]ep.ResponseRecord = undefined;
    for (turns, &responses, 0..) |mt, *dst, i| dst.* = .fromModelTurn(i, chainHex('1'), 0, mt, false, false);
    const cfg = ep.summarizeTurns(&turns);
    try t.expectEqualDeep(cfg, ep.summarizeResponses(&responses));
    try t.expect(cfg.mixed_profiles and cfg.profile_hash == null);
    try t.expect(!cfg.mixed_models and !cfg.mixed_prompts);
    try t.expect(cfg.mixed_efforts and cfg.effort == null and cfg.system_fingerprint == null);
    try t.expectEqualStrings("served", cfg.served_model.?);
    other.route_key = null;
    other.profile_hash = "profile-b";
    const mixed = ep.summarizeTurns(&.{ base, other });
    try t.expect(mixed.mixed_models and mixed.model == null and mixed.route_key == null and mixed.served_model == null);
    try t.expect(mixed.mixed_profiles and mixed.profile_hash == null);
}
