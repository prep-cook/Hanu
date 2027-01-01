const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const uf = m.user_feedback;
const ep = m.episode;

fn chainHex(byte: u8) [64]u8 {
    return @splat(byte);
}

const EntrySpec = struct {
    target_type: uf.TargetType = .episode,
    source: uf.Source = .human,
    rating: uf.Rating,
    acceptance: ?uf.Acceptance = null,
    binding: uf.BindState = .bound,
    ts_ms: i64 = 500,
};

fn fbEntry(id: []const u8, spec: EntrySpec) uf.FoldedEntry {
    const tgt: uf.Target = switch (spec.target_type) {
        .episode => .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 5 },
        else => .{
            .type = spec.target_type,
            .project_key = "p1",
            .session_id = "s1",
            .node_id = 3,
            .call_id = if (spec.target_type == .tool_call) "call-1" else null,
        },
    };
    return .{
        .feedback = .{
            .id = id,
            .ts_ms = spec.ts_ms,
            .source = spec.source,
            .rating = spec.rating,
            .acceptance = spec.acceptance,
            .target = tgt,
            .binding = spec.binding,
        },
        .binding = spec.binding,
        .target = tgt,
    };
}

test "EpisodePurpose merge priority, mixed turn/response provenance, and isEveryday" {
    const normal: m.ModelTurn = .{ .model = "m", .run_purpose = .normal };
    const legacy: m.ModelTurn = .{ .model = "m" };
    const rsi: m.ModelTurn = .{ .model = "m", .run_purpose = .rsi };
    const eval: m.ModelTurn = .{ .model = "m", .run_purpose = .eval };
    for ([_]struct { turns: []const m.ModelTurn, purpose: ep.EpisodePurpose, mixed: bool }{
        .{ .turns = &.{}, .purpose = .unknown, .mixed = false },
        .{ .turns = &.{ normal, normal }, .purpose = .normal, .mixed = false },
        .{ .turns = &.{ legacy, normal }, .purpose = .normal, .mixed = true },
        .{ .turns = &.{ normal, rsi }, .purpose = .rsi, .mixed = true },
        .{ .turns = &.{ rsi, eval, normal }, .purpose = .eval, .mixed = true },
    }) |case| {
        const cfg = ep.summarizeTurns(case.turns);
        try t.expectEqual(case.purpose, cfg.run_purpose);
        try t.expectEqual(case.mixed, cfg.mixed_run_purpose);
    }

    // summarizeResponses preserves single config and clears episode-level fields when mixed.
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
    try t.expect(!single.mixed_run_purpose and !single.mixed_models and !single.mixed_efforts and !single.mixed_prompts);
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
    try t.expect(mixed.mixed_run_purpose and mixed.mixed_models and mixed.mixed_efforts and mixed.mixed_prompts);
    try t.expect(mixed.route_key == null and mixed.model == null and mixed.effort == null);

    // Same model alias with different route_key still marks mixed_models and clears model/route_key.
    var r2_route = r1;
    r2_route.route_key = "rk-other";
    const mixed_route = ep.summarizeResponses(&.{ r1, r2_route });
    try t.expect(mixed_route.mixed_models and mixed_route.route_key == null and mixed_route.model == null);

    // summarizeTurns and summarizeResponses agree for mixed profiles, null fields, and route absence.
    const base_mt: m.ModelTurn = .{
        .model = "m",
        .route_key = "rk",
        .profile_hash = "profile-a",
        .effective_prompt_hash = "prompt",
        .system_fingerprint = "fp",
        .served_model = "served",
        .effort = .high,
    };
    var other_mt = base_mt;
    other_mt.profile_hash = null;
    other_mt.effort = null;
    other_mt.system_fingerprint = null;
    const turns = [_]m.ModelTurn{ base_mt, other_mt, base_mt };
    var responses: [turns.len]ep.ResponseRecord = undefined;
    for (turns, &responses, 0..) |mt, *dst, i| dst.* = .fromModelTurn(i, chainHex('1'), 0, mt, false, false);
    const agreed = ep.summarizeTurns(&turns);
    try t.expectEqualDeep(agreed, ep.summarizeResponses(&responses));
    try t.expect(agreed.mixed_profiles and agreed.profile_hash == null);
    try t.expect(!agreed.mixed_models and !agreed.mixed_prompts);
    try t.expect(agreed.mixed_efforts and agreed.effort == null and agreed.system_fingerprint == null);
    try t.expectEqualStrings("served", agreed.served_model.?);

    other_mt.route_key = null;
    other_mt.profile_hash = "profile-b";
    const mixed_null_rk = ep.summarizeTurns(&.{ base_mt, other_mt });
    try t.expect(mixed_null_rk.mixed_models and mixed_null_rk.model == null and mixed_null_rk.route_key == null and mixed_null_rk.served_model == null);
    try t.expect(mixed_null_rk.mixed_profiles and mixed_null_rk.profile_hash == null);

    // isEveryday requires run_purpose == .normal AND origin == .human.
    const base_id: ep.EpisodeId = .{ .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 2 };
    for ([_]struct { origin: ep.EpisodeOrigin, purpose: ep.EpisodePurpose, want: bool }{
        .{ .origin = .human, .purpose = .normal, .want = true },
        .{ .origin = .auto, .purpose = .normal, .want = false },
        .{ .origin = .unknown, .purpose = .normal, .want = false },
        .{ .origin = .human, .purpose = .eval, .want = false },
        .{ .origin = .human, .purpose = .rsi, .want = false },
        .{ .origin = .human, .purpose = .unknown, .want = false },
    }) |case| {
        try t.expectEqual(case.want, (ep.Episode{ .id = base_id, .boundary = .recorded, .origin = case.origin, .run_purpose = case.purpose }).isEveryday());
    }
}

test "outcome, friction, and ratings stay strictly separated with conflict preservation" {
    // Thumbs-up on episode never sets verification = pass or acceptance = accepted.
    const up_outcome = try ep.foldEpisodeOutcome(t.allocator, &.{
        fbEntry("fb-up", .{ .rating = .up, .ts_ms = 100 }),
    });
    defer up_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, up_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.unknown, up_outcome.acceptance);
    try t.expectEqual(@as(usize, 0), up_outcome.acceptance_evidence.len);
    try t.expectEqual(@as(u64, 1), up_outcome.ratings.up);
    try t.expectEqual(@as(usize, 1), up_outcome.feedback_ids.len);

    // Child tool_call / model_turn complaints and non-bound/non-episode targets never set fail/rejected.
    const comp_outcome = try ep.foldEpisodeOutcome(t.allocator, &.{
        fbEntry("fb-tool-down", .{ .target_type = .tool_call, .rating = .down, .acceptance = .rejected }),
        fbEntry("fb-turn-down", .{ .target_type = .model_turn, .rating = .down, .acceptance = .rejected }),
        fbEntry("fb-turn-note", .{ .target_type = .model_turn, .rating = .note }),
        fbEntry("fb-unbound", .{ .rating = .down, .binding = .unbound, .acceptance = .rejected }),
        fbEntry("fb-pending", .{ .rating = .down, .binding = .pending, .acceptance = .rejected }),
        fbEntry("fb-missing", .{ .rating = .down, .binding = .missing_evidence, .acceptance = .rejected }),
        fbEntry("fb-session", .{ .target_type = .session, .rating = .up, .acceptance = .accepted }),
        fbEntry("fb-host", .{ .target_type = .host, .rating = .down }),
    });
    defer comp_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, comp_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.unknown, comp_outcome.acceptance);
    try t.expectEqual(@as(usize, 0), comp_outcome.acceptance_evidence.len);
    try t.expectEqual(@as(u64, 0), comp_outcome.ratings.down);
    try t.expectEqual(@as(u64, 2), comp_outcome.ratings.child_down);
    try t.expectEqual(@as(u64, 1), comp_outcome.ratings.child_note);
    try t.expectEqual(@as(usize, 3), comp_outcome.feedback_ids.len);

    // Conflicting accepted + rejected -> .mixed preserving all sources; duplicate IDs ignored.
    const conflict_outcome = try ep.foldEpisodeOutcome(t.allocator, &.{
        fbEntry("fb-1", .{ .source = .human, .rating = .up, .acceptance = .accepted, .ts_ms = 1000 }),
        fbEntry("fb-1", .{ .source = .human, .rating = .up, .acceptance = .accepted, .ts_ms = 1000 }),
        fbEntry("fb-2", .{ .source = .eval, .rating = .down, .acceptance = .rejected, .ts_ms = 2000 }),
        fbEntry("fb-3", .{ .source = .advisor, .rating = .note, .acceptance = .accepted, .ts_ms = 3000 }),
    });
    defer conflict_outcome.deinit(t.allocator);
    try t.expectEqual(ep.Verification.unknown, conflict_outcome.verification);
    try t.expectEqual(ep.AcceptanceState.mixed, conflict_outcome.acceptance);
    try t.expectEqual(@as(usize, 3), conflict_outcome.feedback_ids.len);
    try t.expectEqualDeep(@as([]const ep.AcceptanceEvidence, &.{
        .{ .fb_id = "fb-1", .source = .human, .value = .accepted, .ts_ms = 1000 },
        .{ .fb_id = "fb-2", .source = .eval, .value = .rejected, .ts_ms = 2000 },
        .{ .fb_id = "fb-3", .source = .advisor, .value = .accepted, .ts_ms = 3000 },
    }), conflict_outcome.acceptance_evidence);
    try t.expectEqualDeep(ep.RatingCounts{ .up = 1, .down = 1, .note = 1 }, conflict_outcome.ratings);

    // OutcomeSummary / mergeOutcome: verifiedCount excludes unknown; verifiedPassRate is null when verified == 0.
    var summary: ep.OutcomeSummary = .{};
    summary.include(up_outcome);
    summary.include(conflict_outcome);
    try t.expectEqual(@as(u64, 2), summary.episodes);
    try t.expectEqual(@as(u64, 0), summary.verifiedCount());
    try t.expectEqual(@as(?f64, null), summary.verifiedPassRate());
    try t.expectEqual(@as(u64, 1), summary.acceptance_unknown);
    try t.expectEqual(@as(u64, 1), summary.acceptance_mixed);

    const combined = ep.mergeOutcome(summary, ep.mergeOutcome(
        ep.OutcomeSummary.fromEpisode(.{ .verification = .pass, .acceptance = .accepted }),
        ep.mergeOutcome(
            ep.OutcomeSummary.fromEpisode(.{ .verification = .pass }),
            ep.OutcomeSummary.fromEpisode(.{ .verification = .fail, .acceptance = .rejected }),
        ),
    ));
    try t.expectEqual(@as(u64, 5), combined.episodes);
    try t.expectEqual(@as(u64, 3), combined.verifiedCount());
    try t.expectEqual(@as(u64, 2), combined.verified_unknown);
    try t.expectApproxEqAbs(@as(f64, 2.0 / 3.0), combined.verifiedPassRate().?, 1e-12);
}

test "a completed turn without usable usage counts as missing tokens, not zero" {
    var usage: m.MeterSnapshot = .unreported;
    usage.elapsed_s = 4;
    const rec = ep.ResponseRecord.fromModelTurn(2, chainHex('1'), 1000, .{ .model = "m", .status = .completed, .usage = usage }, false, false);
    const cost = ep.EpisodeCost.fromResponses(&.{rec}, 1, null);
    try t.expectEqual(1, cost.missing_tokens_responses);
    try t.expectEqual(1, cost.missing_cost_responses);
    try t.expectEqual(null, cost.completeTokens());
    try t.expectEqual(4000, cost.completeDurationMs());
}

test "cost honesty preserves missing gaps as null, uses monotonic elapsed deltas, and never zero-fills incomplete turns" {
    const completed_mt: m.ModelTurn = .{
        .model = "openai/gpt-5.4",
        .status = .completed,
        .usage = .{ .input = 1000, .cached = 200, .output = 300, .cost_microusd = 4500, .cost_estimated = true, .elapsed_s = 4 },
        .tool_calls = &.{.{ .call_id = "c1", .args = .{ .command = "true" } }},
    };
    const r_ok = ep.ResponseRecord.fromModelTurn(2, chainHex('1'), 1000, completed_mt, false, false);
    try t.expect(r_ok.input_tokens == 1000 and r_ok.cached_tokens == 200 and r_ok.output_tokens == 300);
    try t.expect(r_ok.cost_microusd == 4500 and r_ok.cost_estimated and r_ok.elapsed_s == 4 and r_ok.tool_calls_count == 1);

    for ([_]@FieldType(m.ModelTurn, "status"){ .incomplete, .interrupted }) |st| {
        const rec = ep.ResponseRecord.fromModelTurn(3, chainHex('2'), 2000, .{ .model = "openai/gpt-5.4", .status = st }, false, false);
        try t.expect(rec.input_tokens == null and rec.cached_tokens == null and rec.output_tokens == null);
        try t.expect(rec.cost_microusd == null and !rec.cost_estimated and rec.elapsed_s == null);
    }

    const c_complete = ep.EpisodeCost.fromResponses(&.{r_ok}, 1, 5200);
    try t.expect(c_complete.completeCostMicrousd() == 4500 and c_complete.completeTokens() == 1300 and c_complete.completeDurationMs() == 4000 and c_complete.duration_wall_ms == 5200);

    // Unpriced completed response keeps tokens & duration complete while cost becomes null.
    var r_unpriced = r_ok;
    r_unpriced.cost_microusd = null;
    r_unpriced.cost_estimated = true; // ignored when cost_microusd == null
    const c_unpriced = ep.EpisodeCost.fromResponses(&.{r_unpriced}, 1, 2000);
    try t.expect(c_unpriced.completeCostMicrousd() == null and !c_unpriced.cost_estimated and c_unpriced.missing_cost_responses == 1);
    try t.expect(c_unpriced.completeTokens() == 1300 and c_unpriced.completeDurationMs() == 4000);

    // Partial tokens (input known, output missing) & missing duration keep complete totals null.
    var r_partial = r_ok;
    r_partial.output_tokens = null;
    r_partial.elapsed_s = null;
    const c_gap = ep.EpisodeCost.fromResponses(&.{ r_ok, r_partial }, 2, null);
    try t.expect(c_gap.known_input_tokens == 2000 and c_gap.known_output_tokens == 300 and c_gap.missing_tokens_responses == 1 and c_gap.missing_duration_responses == 1);
    try t.expect(c_gap.duration_wall_ms == null and c_gap.completeTokens() == null and c_gap.completeDurationMs() == null and c_gap.completeCostMicrousd() == 9000);

    // Incremental attribution starts empty and agrees with folding the full path.
    try t.expectEqualDeep(ep.EpisodeCost{}, ep.EpisodeCost.fromResponses(&.{}, 0, null));
    const pair = [_]ep.ResponseRecord{ r_ok, r_unpriced };
    var inc: ep.EpisodeCost = .{ .human_interventions = 2, .duration_wall_ms = 7200 };
    for (0..pair.len) |i| inc.includeResponse(&pair, i);
    try t.expectEqualDeep(ep.EpisodeCost.fromResponses(&pair, 2, 7200), inc);
    try t.expect(inc.cost_estimated and inc.completeCostMicrousd() == null);
    try t.expectEqual(@as(u64, 4500), inc.known_cost_microusd);
    try t.expectEqual(@as(?u64, 2600), inc.completeTokens());

    // Monotonic elapsed_s deltas reset on a new run and preserve missing samples.
    const elapsed = [_]?u64{ 3, 7, 7, 1, 4, null };
    var dur_recs: [elapsed.len]ep.ResponseRecord = undefined;
    for (&dur_recs, elapsed, 0..) |*r, sec, i| {
        r.* = .{ .node_id = i, .batch_chain = chainHex('a'), .ts_ms = 0, .model = "m", .elapsed_s = sec };
    }
    const dur_cost = ep.EpisodeCost.fromResponses(&dur_recs, 1, null);
    try t.expectEqual(@as(u64, 11000), dur_cost.known_duration_ms);
    try t.expectEqual(@as(u64, 1), dur_cost.missing_duration_responses);
    try t.expect(dur_cost.completeDurationMs() == null);
    try t.expectEqual(@as(?u64, 7000), ep.EpisodeCost.fromResponses(dur_recs[0..3], 1, null).completeDurationMs());
    for (dur_recs, elapsed) |r, sec| try t.expectEqual(sec, r.elapsed_s);
}

test "TurnFilesCoverage and NodeFrictionFacts keep missing or partial turn_files null" {
    var facts: ep.NodeFrictionFacts = .{};
    try t.expectEqual(ep.TurnFilesCoverage.missing, facts.turn_files_state);
    try t.expect(facts.changed_files_count == null and facts.validTurnFilesInvariant() and !facts.hasFriction());

    for ([_]struct { tf: m.TurnFiles, state: ep.TurnFilesCoverage, count: ?u32 }{
        .{ .tf = .{ .state = .unavailable, .files = &.{.{ .path = "a", .status = .M }} }, .state = .unavailable, .count = null },
        .{ .tf = .{ .state = .not_git }, .state = .unavailable, .count = null },
        .{ .tf = .{ .state = .ok, .truncated = true, .files = &.{.{ .path = "a", .status = .M }} }, .state = .partial, .count = null },
        .{ .tf = .{ .state = .ok, .truncated = false, .files = &.{} }, .state = .complete, .count = 0 },
        .{ .tf = .{ .state = .ok, .truncated = false, .files = &.{ .{ .path = "a.zig", .status = .A }, .{ .path = "b.zig", .status = .M } } }, .state = .complete, .count = 2 },
    }) |case| {
        facts.setTurnFiles(case.tf);
        try t.expectEqual(case.state, facts.turn_files_state);
        try t.expectEqual(case.count, facts.changed_files_count);
        try t.expect(facts.validTurnFilesInvariant());
    }

    // Neutral activity (context_edits, clean background_spawned, ok/handover tools) is not friction.
    facts.context_edits = 2;
    facts.background_spawned = 1;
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

    for ([_]struct { status: @FieldType(m.BackgroundResult, "status") = .exited, exit_code: ?u8 = null, signal: ?u8 = null, cause: ?[]const u8 = null }{
        .{ .status = .exited, .exit_code = 2 },
        .{ .status = .signaled, .signal = 9 },
        .{ .status = .timeout },
        .{ .status = .cancelled },
        .{ .status = .spawn_failed, .cause = "enoent" },
    }) |c| {
        var bg = base_bg;
        bg.status = c.status;
        bg.exit_code = c.exit_code;
        bg.signal = c.signal;
        bg.cause = c.cause;
        bg_facts.recordBackgroundResult(bg);
    }
    try t.expectEqual(@as(u32, 2), bg_facts.bg_failed);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_timed_out);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_cancelled);
    try t.expectEqual(@as(u32, 1), bg_facts.bg_spawn_failed);
    try t.expect(bg_facts.hasFriction());
}

test "derived signals compute failure_sequence, UTF-8 safe repeated_prefix, high_churn, context_edit_rejected_hint, and low_friction_episode" {
    // 1. UTF-8 safe command prefix normalization (<= 64 B, whitespace collapsed, never splits codepoints or emits trailing space).
    const cjk_prefix = "   zig\tbuild\n  --note   ";
    var cjk_buf: [cjk_prefix.len + 3 * 30 + 3]u8 = undefined;
    @memcpy(cjk_buf[0..cjk_prefix.len], cjk_prefix);
    for (0..30) |i| @memcpy(cjk_buf[cjk_prefix.len + i * 3 ..][0..3], "界");
    @memcpy(cjk_buf[cjk_prefix.len + 90 ..], "   ");
    const norm_cjk = try ep.normalizeCommandPrefix(t.allocator, &cjk_buf, 64);
    defer t.allocator.free(norm_cjk);
    try t.expect(norm_cjk.len <= 64 and std.unicode.utf8ValidateSlice(norm_cjk));
    try t.expect(std.mem.startsWith(u8, norm_cjk, "zig build --note 界") and norm_cjk[norm_cjk.len - 1] != ' ');

    var emoji_buf: [62 + 4 + 4]u8 = undefined;
    @memset(emoji_buf[0..62], 'a');
    @memcpy(emoji_buf[62..66], "🌐");
    @memcpy(emoji_buf[66..70], "tail");
    const norm_emoji = try ep.normalizeCommandPrefix(t.allocator, &emoji_buf, 64);
    defer t.allocator.free(norm_emoji);
    try t.expectEqual(@as(usize, 62), norm_emoji.len);
    try t.expect(std.unicode.utf8ValidateSlice(norm_emoji));

    const bad_utf8 = try ep.normalizeCommandPrefix(t.allocator, "  cmd \xff\xfe arg  ", 64);
    defer t.allocator.free(bad_utf8);
    try t.expect(std.unicode.utf8ValidateSlice(bad_utf8) and bad_utf8.len <= 64);

    var trailing_sp: [65]u8 = undefined;
    @memset(trailing_sp[0..63], 'a');
    trailing_sp[63] = ' ';
    trailing_sp[64] = 'b';
    const norm_sp = try ep.normalizeCommandPrefix(t.allocator, &trailing_sp, 64);
    defer t.allocator.free(norm_sp);
    try t.expectEqual(@as(usize, 63), norm_sp.len);
    try t.expectEqual(@as(u8, 'a'), norm_sp[norm_sp.len - 1]);

    // Commands sharing the exact same first 64 normalized bytes collapse into one repeated prefix.
    const long_stem = "zig build test --filter=very_long_shared_prefix_for_episode_test";
    try t.expectEqual(@as(usize, 64), long_stem.len);
    const d_stem = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &.{
            .{ .call_id = "1", .command = long_stem ++ " --case=1", .exit_code = 0 },
            .{ .call_id = "2", .command = "  " ++ long_stem ++ "\t--case=2", .exit_code = 0 },
            .{ .call_id = "3", .command = long_stem ++ " --case=3", .exit_code = 0 },
        },
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 3), d_stem.max_repeated_prefix);
    try t.expect(d_stem.repeated_prefix and !d_stem.low_friction_episode);

    // 2. failure_sequence: interleaved ok or background handover resets streak; single fail still blocks low_friction.
    const d_non_consec = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &.{
            .{ .call_id = "1", .command = "zig test", .exit_code = 1 },
            .{ .call_id = "2", .command = "echo ok", .exit_code = 0 },
            .{ .call_id = "3", .command = "zig test", .timed_out = true },
            .{ .call_id = "4", .command = "sleep 9", .task_id = "bg-1-1-1" },
            .{ .call_id = "5", .command = "zig test", .cancelled = true },
        },
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 1), d_non_consec.max_failure_sequence);
    try t.expect(!d_non_consec.failure_sequence and !d_non_consec.low_friction_episode);
    try t.expectEqual(@as(u32, 3), d_non_consec.max_repeated_prefix);
    try t.expect(d_non_consec.repeated_prefix);

    // Consecutive failures + strict final-line context_edit_rejected_hint.
    const d_consec = try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .model_tools = &.{
            .{ .call_id = "1", .command = "  git\tstatus  ", .exit_code = 1, .head_tail_output = "err\n[context edit rejected: OpenTurn at EOF]" },
            .{ .call_id = "2", .command = "git   status\n", .timed_out = true, .head_tail_output = "timeout" },
            .{ .call_id = "3", .command = "git status", .cancelled = true, .head_tail_output = "[context edit rejected: InvalidJsonl]" },
        },
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
    });
    try t.expectEqual(@as(u32, 3), d_consec.max_failure_sequence);
    try t.expect(d_consec.failure_sequence and d_consec.repeated_prefix and !d_consec.low_friction_episode);
    try t.expect(d_consec.context_edit_rejected_hint);
    try t.expectEqual(@as(u32, 2), d_consec.context_edit_rejected_hint_count);

    for ([_][]const u8{
        "const marker = \"[context edit rejected: \";",
        "    [context edit rejected: InvalidJsonl]",
        "[context edit rejected: InvalidJsonl]\nmore output",
        "[context edit rejected: InvalidJsonl]\n",
        "[context edit rejected:InvalidJsonl]",
        "[context edit rejected: ]",
        "[context edit rejected: unfinished",
    }) |output| {
        const d = try ep.deriveSignals(t.allocator, .{ .model_tools = &.{.{ .call_id = "c", .exit_code = 0, .head_tail_output = output }} });
        try t.expect(!d.context_edit_rejected_hint and d.context_edit_rejected_hint_count == 0);
    }

    // 3. high_churn thresholds: 8 tool calls OR 6 model turns OR 2 steers.
    try t.expect(!(try ep.deriveSignals(t.allocator, .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .cost = .{ .responses_total = 5, .responses_completed = 5, .tool_calls_total = 7 },
        .friction = .{ .steer_messages = 1 },
    })).high_churn);
    for ([_]ep.DeriveInput{
        .{ .cost = .{ .responses_total = 1, .responses_completed = 1, .tool_calls_total = 8 } },
        .{ .cost = .{ .responses_total = 6, .responses_completed = 6 } },
        .{ .friction = .{ .steer_messages = 2 } },
    }) |inp| try t.expect((try ep.deriveSignals(t.allocator, inp)).high_churn);

    // 4. low_friction_episode strict gating: baseline true; flipping any single gate yields false.
    const base: ep.DeriveInput = .{
        .boundary = .recorded,
        .origin = .human,
        .stop_reason = .done,
        .cost = .{ .responses_total = 1, .responses_completed = 1 },
        .outcome = .{ .ratings = .{ .up = 1, .note = 1 } },
    };
    try t.expect((try ep.deriveSignals(t.allocator, base)).low_friction_episode);

    const gates = [_]ep.DeriveInput{
        .{ .boundary = .inferred, .origin = .human, .stop_reason = .done, .cost = base.cost },
        .{ .boundary = .open, .origin = .human, .stop_reason = .done, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .auto, .stop_reason = .done, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .unknown, .stop_reason = .done, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = null, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .cancelled, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .timeout, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .@"error", .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .stream_dropped_after_tool, .cost = base.cost },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = .{ .responses_total = 1, .responses_completed = 0 } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .off_lineage = true },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .outcome = .{ .ratings = .{ .down = 1 } } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .outcome = .{ .ratings = .{ .child_down = 1 } } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .outcome = .{ .acceptance = .rejected } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .outcome = .{ .acceptance = .mixed } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .outcome = .{ .verification = .fail } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .friction = .{ .stream_dropped_after_tool = true } },
        .{ .boundary = .recorded, .origin = .human, .stop_reason = .done, .cost = base.cost, .friction = .{ .effects_unknown_reported = true } },
    };
    for (gates) |inp| try t.expect(!(try ep.deriveSignals(t.allocator, inp)).low_friction_episode);
}

test "computeDrift detects A -> B -> A oscillation with 1 hint and never triggers on null absence" {
    // Detailed check on out-of-order A -> B -> A oscillation (verifies sorting, windows, distinct counts, transitions).
    const aba = try ep.computeDrift(t.allocator, "rk-1", &.{
        .{ .ts_ms = 3000, .system_fingerprint = "fp-A", .order_key = 3 },
        .{ .ts_ms = 1000, .system_fingerprint = "fp-A", .order_key = 1 },
        .{ .ts_ms = 2000, .system_fingerprint = "fp-B", .order_key = 2 },
    });
    defer aba.deinit(t.allocator);

    try t.expectEqualStrings("rk-1", aba.route_key);
    try t.expect(aba.total_responses == 3 and aba.observed_fingerprint_count == 3 and aba.missing_fingerprint_count == 0);
    try t.expect(aba.window_start_ms == 1000 and aba.window_end_ms == 3000 and aba.distinct_fingerprints.len == 2);
    try t.expectEqualStrings("fp-A", aba.distinct_fingerprints[0].fingerprint);
    try t.expect(aba.distinct_fingerprints[0].count == 2 and aba.distinct_fingerprints[0].first_ts_ms == 1000 and aba.distinct_fingerprints[0].last_ts_ms == 3000);
    try t.expectEqualStrings("fp-B", aba.distinct_fingerprints[1].fingerprint);
    try t.expectEqual(@as(u64, 1), aba.distinct_fingerprints[1].count);
    try t.expectEqual(@as(usize, 2), aba.transitions.len);
    try t.expect(std.mem.eql(u8, aba.transitions[0].from, "fp-A") and std.mem.eql(u8, aba.transitions[0].to, "fp-B") and aba.transitions[0].ts_ms == 2000);
    try t.expect(std.mem.eql(u8, aba.transitions[1].from, "fp-B") and std.mem.eql(u8, aba.transitions[1].to, "fp-A") and aba.transitions[1].ts_ms == 3000);
    try t.expect(aba.oscillation_detected and aba.drift_hint and aba.drift_hint_count == 1);

    // Table-driven scenarios: repeated oscillation, monotone shift, null gap, all-null, empty, gapped A->null->B->null->A.
    const scenarios = [_]struct {
        rk: []const u8,
        obs: []const ep.DriftObservation,
        observed: u64,
        missing: u64,
        distinct: usize,
        transitions: usize,
        osc: bool,
        hint: bool,
        win_start: ?i64,
        win_end: ?i64,
    }{
        .{
            .rk = "rk-many",
            .obs = &.{ .{ .ts_ms = 10, .system_fingerprint = "A" }, .{ .ts_ms = 20, .system_fingerprint = "B" }, .{ .ts_ms = 30, .system_fingerprint = "A" }, .{ .ts_ms = 40, .system_fingerprint = "C" }, .{ .ts_ms = 50, .system_fingerprint = "B" } },
            .observed = 5,
            .missing = 0,
            .distinct = 3,
            .transitions = 4,
            .osc = true,
            .hint = true,
            .win_start = 10,
            .win_end = 50,
        },
        .{
            .rk = "rk-shift",
            .obs = &.{ .{ .ts_ms = 100, .system_fingerprint = "A" }, .{ .ts_ms = 200, .system_fingerprint = "B" }, .{ .ts_ms = 300, .system_fingerprint = "C" } },
            .observed = 3,
            .missing = 0,
            .distinct = 3,
            .transitions = 2,
            .osc = false,
            .hint = true,
            .win_start = 100,
            .win_end = 300,
        },
        .{
            .rk = "rk-null-gap",
            .obs = &.{ .{ .ts_ms = 100, .system_fingerprint = "fp-A" }, .{ .ts_ms = 200, .system_fingerprint = null }, .{ .ts_ms = 300, .system_fingerprint = "fp-A" } },
            .observed = 2,
            .missing = 1,
            .distinct = 1,
            .transitions = 0,
            .osc = false,
            .hint = false,
            .win_start = 100,
            .win_end = 300,
        },
        .{ .rk = "rk-all-null", .obs = &.{ .{ .ts_ms = 10, .system_fingerprint = null }, .{ .ts_ms = 20, .system_fingerprint = "" } }, .observed = 0, .missing = 2, .distinct = 0, .transitions = 0, .osc = false, .hint = false, .win_start = 10, .win_end = 20 },
        .{ .rk = "rk-empty", .obs = &.{}, .observed = 0, .missing = 0, .distinct = 0, .transitions = 0, .osc = false, .hint = false, .win_start = null, .win_end = null },
        .{
            .rk = "rk-gapped-aba",
            .obs = &.{ .{ .ts_ms = 10, .system_fingerprint = "A" }, .{ .ts_ms = 20, .system_fingerprint = null }, .{ .ts_ms = 30, .system_fingerprint = "B" }, .{ .ts_ms = 40, .system_fingerprint = null }, .{ .ts_ms = 50, .system_fingerprint = "A" } },
            .observed = 3,
            .missing = 2,
            .distinct = 2,
            .transitions = 2,
            .osc = true,
            .hint = true,
            .win_start = 10,
            .win_end = 50,
        },
    };
    for (scenarios) |sc| {
        const d = try ep.computeDrift(t.allocator, sc.rk, sc.obs);
        defer d.deinit(t.allocator);
        try t.expectEqual(@as(u64, @intCast(sc.obs.len)), d.total_responses);
        try t.expectEqual(sc.observed, d.observed_fingerprint_count);
        try t.expectEqual(sc.missing, d.missing_fingerprint_count);
        try t.expectEqual(sc.distinct, d.distinct_fingerprints.len);
        try t.expectEqual(sc.transitions, d.transitions.len);
        try t.expectEqual(sc.osc, d.oscillation_detected);
        try t.expectEqual(sc.hint, d.drift_hint);
        try t.expectEqual(@as(u8, @intFromBool(sc.hint)), d.drift_hint_count);
        try t.expectEqual(sc.win_start, d.window_start_ms);
        try t.expectEqual(sc.win_end, d.window_end_ms);
    }
}
