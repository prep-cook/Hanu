//! Pure L0 episode, outcome/friction/cost, derived-signal, and fingerprint-drift
//! domain types and reducers for Phase 2 read-only analysis (RFC v2 §3.3, §3.4, §4.1, §8).
//!
//! Boundary: imports ONLY `std`, `types.zig`, and `user_feedback.zig` (zero `std.Io`,
//! zero filesystem, config, store, provider, or runtime imports).
//! Domain values borrow immutable bytes; callers own their lifetime.

const std = @import("std");
const m = @import("types.zig");
const uf = @import("user_feedback.zig");
const A = std.mem.Allocator;

pub const schema_version: u8 = 1;
pub const signal_algo_version: u32 = 1;
pub const context_edit_rejected_marker = "[context edit rejected:";

/// Versioned algorithm thresholds serialized in every `DerivedSignals` and `MineReport`.
pub const SignalParams = struct {
    algo_version: u32 = signal_algo_version,
    failure_seq_min_len: u32 = 2,
    repeated_prefix_min_count: u32 = 3,
    repeated_prefix_max_bytes: u32 = 64,
    high_churn_min_tool_calls: u32 = 8,
    high_churn_min_model_turns: u32 = 6,
    high_churn_min_steers: u32 = 2,
};

/// Observation cutoff for `.open` episodes (must be `null` for `.recorded` and `.inferred`).
pub const Cutoff = struct {
    head: u64,
    ts_ms: ?i64 = null,

    pub fn eql(a: Cutoff, b: Cutoff) bool {
        return a.head == b.head and a.ts_ms == b.ts_ms;
    }
};

/// Rebuildable episode identity locating one task path within a session.
pub const EpisodeId = struct {
    project_key: []const u8,
    session_id: []const u8,
    start_node: u64,
    end_node: u64,
    cutoff: ?Cutoff = null,

    pub fn eql(a: EpisodeId, b: EpisodeId) bool {
        const cutoff_eql = if (a.cutoff) |ac| (if (b.cutoff) |bc| ac.eql(bc) else false) else b.cutoff == null;
        return std.mem.eql(u8, a.project_key, b.project_key) and
            std.mem.eql(u8, a.session_id, b.session_id) and
            a.start_node == b.start_node and
            a.end_node == b.end_node and
            cutoff_eql;
    }

    pub fn eqlRange(a: EpisodeId, b: EpisodeId) bool {
        return std.mem.eql(u8, a.project_key, b.project_key) and
            std.mem.eql(u8, a.session_id, b.session_id) and
            a.start_node == b.start_node and
            a.end_node == b.end_node;
    }
};

/// Only foreground nodes advance the episode. An annotation belongs to the
/// verified batch head, never to a branch that forks earlier in that batch.
pub const PathStep = enum {
    skip,
    start,
    extend,
    recorded,

    pub fn classify(node: *const m.EventNode, turn_end: ?uf.TurnEnd) PathStep {
        if (node.isTaskStart()) return .start;
        switch (node.kind) {
            .session_init, .background_result => return .skip,
            .user_message => |msg| if (msg.shell != null) return .skip,
            else => {},
        }
        if (turn_end) |te| if (te.head == node.id) return .recorded;
        return .extend;
    }
};

/// Walk a published path newest-first. The first recorded end after a prompt
/// wins over any later autonomous work; legacy tasks use the last foreground node.
pub const TaskCursor = struct {
    end: ?u64 = null,

    pub fn visit(cursor: *TaskCursor, node: *const m.EventNode, turn_end: ?uf.TurnEnd) ?u64 {
        const id = @backingInt(node.id);
        switch (PathStep.classify(node, turn_end)) {
            .skip => {},
            .start => {
                const end = cursor.end orelse id;
                cursor.end = null;
                return end;
            },
            .extend => if (cursor.end == null) {
                cursor.end = id;
            },
            .recorded => cursor.end = id,
        }
        return null;
    }
};

/// How an episode's end boundary was established (RFC v2 §3.3).
pub const Boundary = enum {
    /// Verified host-recorded `turn_end` journal annotation.
    recorded,
    /// Cut before the next independent prompt when `turn_end` was absent.
    inferred,
    /// Cut at the branch tip or observation cutoff.
    open,

    pub const jsonParse = m.ByName(Boundary).jsonParse;
    pub const jsonParseFromValue = m.ByName(Boundary).jsonParseFromValue;
};

/// Origin of the foreground turn(s) in an episode.
pub const EpisodeOrigin = enum {
    human,
    auto,
    unknown,

    pub const jsonParse = m.ByName(EpisodeOrigin).jsonParse;
    pub const jsonParseFromValue = m.ByName(EpisodeOrigin).jsonParseFromValue;

    pub fn fromTurnOrigin(origin: uf.TurnOrigin) EpisodeOrigin {
        return switch (origin) {
            .human => .human,
            .auto => .auto,
        };
    }
};

/// Run classification for an episode, preserving `.unknown` for legacy turns without `run_purpose`.
pub const EpisodePurpose = enum {
    normal,
    eval,
    rsi,
    unknown,

    pub const jsonParse = m.ByName(EpisodePurpose).jsonParse;
    pub const jsonParseFromValue = m.ByName(EpisodePurpose).jsonParseFromValue;

    pub fn fromRunPurpose(purpose: ?m.RunPurpose) EpisodePurpose {
        return switch (purpose orelse return .unknown) {
            .normal => .normal,
            .eval => .eval,
            .rsi => .rsi,
        };
    }

    /// Conservative merge priority: `eval > rsi > normal > unknown`.
    pub fn rank(p: EpisodePurpose) u8 {
        return switch (p) {
            .unknown => 0,
            .normal => 1,
            .rsi => 2,
            .eval => 3,
        };
    }

    pub fn merge(a: EpisodePurpose, b: EpisodePurpose) EpisodePurpose {
        return if (b.rank() > a.rank()) b else a;
    }

    pub fn isExcludedFromEveryday(p: EpisodePurpose) bool {
        return p == .eval or p == .rsi;
    }
};

pub const PurposeSummary = struct {
    purpose: EpisodePurpose = .unknown,
    mixed: bool = false,
};

/// Fold episode purposes conservatively (`eval > rsi > normal > unknown`), flagging any mix.
pub fn mergePurposes(purposes: []const EpisodePurpose) PurposeSummary {
    if (purposes.len == 0) return .{};
    var best = purposes[0];
    var mixed = false;
    for (purposes[1..]) |p| {
        if (p != purposes[0]) mixed = true;
        best = best.merge(p);
    }
    return .{ .purpose = best, .mixed = mixed };
}

pub const ResponseStatus = enum {
    completed,
    incomplete,
    interrupted,

    pub const jsonParse = m.ByName(ResponseStatus).jsonParse;
    pub const jsonParseFromValue = m.ByName(ResponseStatus).jsonParseFromValue;

    pub fn fromModelTurn(s: @FieldType(m.ModelTurn, "status")) ResponseStatus {
        return switch (s) {
            .completed => .completed,
            .incomplete => .incomplete,
            .interrupted => .interrupted,
        };
    }
};

/// Per-`model_turn` provenance and spend record.
/// Missing token, cost, or duration measurements MUST remain `null` (never zero-filled).
pub const ResponseRecord = struct {
    node_id: u64,
    batch_chain: [64]u8,
    ts_ms: i64,
    model: []const u8,
    provider: ?[]const u8 = null,
    effort: ?m.Effort = null,
    status: ResponseStatus = .completed,
    route_key: ?[]const u8 = null,
    effective_prompt_hash: ?[]const u8 = null,
    profile_hash: ?[]const u8 = null,
    run_purpose: ?m.RunPurpose = null,
    served_model: ?[]const u8 = null,
    system_fingerprint: ?[]const u8 = null,
    input_tokens: ?u64 = null,
    cached_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cost_microusd: ?u64 = null,
    cost_estimated: bool = false,
    elapsed_s: ?u64 = null,
    tool_calls_count: u32 = 0,
    inherited_from_fork: bool = false,
    shared_prefix: bool = false,

    /// Convert a published `ModelTurn` into a `ResponseRecord`.
    /// For `.incomplete` and `.interrupted` turns (where `runtime/turn.zig` never populates
    /// usage or elapsed time), token and duration fields remain `null` rather than zero-filled.
    pub fn fromModelTurn(
        node_id: u64,
        batch_chain: [64]u8,
        ts_ms: i64,
        mt: m.ModelTurn,
        inherited_from_fork: bool,
        shared_prefix: bool,
    ) ResponseRecord {
        const status = ResponseStatus.fromModelTurn(mt.status);
        const has_usage = status == .completed;
        const cost_micro = if (has_usage) mt.usage.cost_microusd else null;
        return .{
            .node_id = node_id,
            .batch_chain = batch_chain,
            .ts_ms = ts_ms,
            .model = mt.model,
            .provider = mt.provider,
            .effort = mt.effort,
            .status = status,
            .route_key = mt.route_key,
            .effective_prompt_hash = mt.effective_prompt_hash,
            .profile_hash = mt.profile_hash,
            .run_purpose = mt.run_purpose,
            .served_model = mt.served_model,
            .system_fingerprint = mt.system_fingerprint,
            .input_tokens = if (has_usage) mt.usage.input else null,
            .cached_tokens = if (has_usage) mt.usage.cached else null,
            .output_tokens = if (has_usage) mt.usage.output else null,
            .cost_microusd = cost_micro,
            .cost_estimated = cost_micro != null and mt.usage.cost_estimated,
            .elapsed_s = if (has_usage) mt.usage.elapsed_s else null,
            .tool_calls_count = std.math.cast(u32, mt.tool_calls.len) orelse std.math.maxInt(u32),
            .inherited_from_fork = inherited_from_fork,
            .shared_prefix = shared_prefix,
        };
    }
};

pub const ResponseConfigSummary = struct {
    run_purpose: EpisodePurpose = .unknown,
    mixed_run_purpose: bool = false,
    mixed_models: bool = false,
    mixed_efforts: bool = false,
    mixed_prompts: bool = false,
    mixed_profiles: bool = false,
    profile_hash: ?[]const u8 = null,
    served_model: ?[]const u8 = null,
    system_fingerprint: ?[]const u8 = null,
    effective_prompt_hash: ?[]const u8 = null,
    route_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?m.Effort = null,
};

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

/// Compare the same fields on raw journal turns and derived response records.
/// Absence is significant (e.g. a baseline turn followed by an overlay). Never
/// credit mixed routes/models to the last response. Purpose also retains its
/// conservative classification for excluding eval/rsi episodes from aggregates.
fn summarizeConfig(records: anytype) ResponseConfigSummary {
    if (records.len == 0) return .{};
    const first = records[0];
    var cfg: ResponseConfigSummary = .{
        .run_purpose = .fromRunPurpose(first.run_purpose),
        .model = if (first.model.len != 0) first.model else null,
        .route_key = first.route_key,
        .served_model = first.served_model,
        .system_fingerprint = first.system_fingerprint,
        .effective_prompt_hash = first.effective_prompt_hash,
        .profile_hash = first.profile_hash,
        .effort = first.effort,
    };
    for (records[1..]) |r| {
        if (r.run_purpose != first.run_purpose) cfg.mixed_run_purpose = true;
        cfg.run_purpose = cfg.run_purpose.merge(.fromRunPurpose(r.run_purpose));
        if (!std.mem.eql(u8, r.model, first.model) or !optStrEql(r.route_key, first.route_key)) {
            cfg.mixed_models = true;
            cfg.model = null;
            cfg.route_key = null;
        }
        if (cfg.mixed_models or !optStrEql(r.served_model, first.served_model)) cfg.served_model = null;
        if (cfg.mixed_models or !optStrEql(r.system_fingerprint, first.system_fingerprint)) cfg.system_fingerprint = null;
        if (r.effort != first.effort) {
            cfg.mixed_efforts = true;
            cfg.effort = null;
        }
        if (!optStrEql(r.effective_prompt_hash, first.effective_prompt_hash)) {
            cfg.mixed_prompts = true;
            cfg.effective_prompt_hash = null;
        }
        if (!optStrEql(r.profile_hash, first.profile_hash)) {
            cfg.mixed_profiles = true;
            cfg.profile_hash = null;
        }
    }
    return cfg;
}

pub fn summarizeResponses(responses: []const ResponseRecord) ResponseConfigSummary {
    return summarizeConfig(responses);
}

pub fn summarizeTurns(turns: []const m.ModelTurn) ResponseConfigSummary {
    return summarizeConfig(turns);
}

/// Independent task verification state. Phase 2 never infers `pass` or `fail`
/// from exit 0, completion, low friction, or thumbs-up ratings.
pub const Verification = enum {
    pass,
    fail,
    unknown,

    pub const jsonParse = m.ByName(Verification).jsonParse;
    pub const jsonParseFromValue = m.ByName(Verification).jsonParseFromValue;
};

/// Task-level acceptance folded only from bound `episode` feedback carrying explicit `acceptance`.
pub const AcceptanceState = enum {
    accepted,
    rejected,
    unknown,
    mixed,

    pub const jsonParse = m.ByName(AcceptanceState).jsonParse;
    pub const jsonParseFromValue = m.ByName(AcceptanceState).jsonParseFromValue;
};

pub const AcceptanceEvidence = struct {
    fb_id: []const u8,
    source: uf.Source,
    value: uf.Acceptance,
    ts_ms: i64,
};

/// Ordinary thumbs/note ratings kept strictly separate from verification and acceptance.
pub const RatingCounts = struct {
    up: u64 = 0,
    down: u64 = 0,
    note: u64 = 0,
    child_up: u64 = 0,
    child_down: u64 = 0,
    child_note: u64 = 0,

    pub fn addTaskRating(r: *RatingCounts, rating: uf.Rating) void {
        switch (rating) {
            .up => r.up +|= 1,
            .down => r.down +|= 1,
            .note => r.note +|= 1,
        }
    }

    pub fn addChildRating(r: *RatingCounts, rating: uf.Rating) void {
        switch (rating) {
            .up => r.child_up +|= 1,
            .down => r.child_down +|= 1,
            .note => r.child_note +|= 1,
        }
    }

    pub fn hasNegative(r: RatingCounts) bool {
        return r.down != 0 or r.child_down != 0;
    }

    pub fn merge(a: RatingCounts, b: RatingCounts) RatingCounts {
        return .{
            .up = a.up +| b.up,
            .down = a.down +| b.down,
            .note = a.note +| b.note,
            .child_up = a.child_up +| b.child_up,
            .child_down = a.child_down +| b.child_down,
            .child_note = a.child_note +| b.child_note,
        };
    }
};

/// Task outcome separated strictly from friction and ordinary ratings (RFC v2 §3.4).
pub const EpisodeOutcome = struct {
    verification: Verification = .unknown,
    acceptance: AcceptanceState = .unknown,
    acceptance_evidence: []const AcceptanceEvidence = &.{},
    ratings: RatingCounts = .{},
    feedback_ids: []const []const u8 = &.{},

    pub fn hasNegativeFeedback(o: EpisodeOutcome) bool {
        return o.acceptance == .rejected or o.acceptance == .mixed or o.ratings.hasNegative();
    }

    pub fn deinit(o: EpisodeOutcome, a: A) void {
        if (o.acceptance_evidence.len != 0) a.free(o.acceptance_evidence);
        if (o.feedback_ids.len != 0) a.free(o.feedback_ids);
    }
};

pub const FoldedAcceptance = struct {
    state: AcceptanceState = .unknown,
    evidence: []const AcceptanceEvidence = &.{},

    pub fn deinit(f: FoldedAcceptance, a: A) void {
        if (f.evidence.len != 0) a.free(f.evidence);
    }
};

/// Compute acceptance state from collected explicit acceptance evidence.
pub fn acceptanceState(evidence: []const AcceptanceEvidence) AcceptanceState {
    var has_accepted = false;
    var has_rejected = false;
    for (evidence) |ev| {
        switch (ev.value) {
            .accepted => has_accepted = true,
            .rejected => has_rejected = true,
        }
    }
    if (has_accepted and has_rejected) return .mixed;
    if (has_accepted) return .accepted;
    if (has_rejected) return .rejected;
    return .unknown;
}

/// Fold explicit task-level acceptance ONLY from bound `episode`-targeted feedback records.
/// Preserves all sources and conflicts (`accepted` + `rejected` -> `.mixed`).
pub fn foldAcceptance(a: A, entries: []const uf.FoldedEntry) !FoldedAcceptance {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var evs: std.ArrayList(AcceptanceEvidence) = .empty;
    errdefer evs.deinit(a);

    for (entries) |entry| {
        if (entry.binding != .bound) continue;
        if (entry.target.type != .episode) continue;
        const acc = entry.feedback.acceptance orelse continue;
        const gop = try seen.getOrPut(a, entry.feedback.id);
        if (gop.found_existing) continue;
        try evs.append(a, .{
            .fb_id = entry.feedback.id,
            .source = entry.feedback.source,
            .value = acc,
            .ts_ms = entry.feedback.ts_ms,
        });
    }

    const slice = try evs.toOwnedSlice(a);
    return .{
        .state = acceptanceState(slice),
        .evidence = slice,
    };
}

/// Fold bound feedback attached to one episode into `EpisodeOutcome`.
/// - `verification` always stays `.unknown` (never inferred from ratings or acceptance).
/// - `acceptance` derives ONLY from bound `.episode` entries carrying explicit `acceptance`.
/// - Ordinary `.episode` ratings and child `.model_turn`/`.tool_call` complaints stay in `ratings`.
/// - Unbound, pending, `missing_evidence`, `.session`, and `.host` records are ignored.
pub fn foldEpisodeOutcome(a: A, entries: []const uf.FoldedEntry) !EpisodeOutcome {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var evs: std.ArrayList(AcceptanceEvidence) = .empty;
    errdefer evs.deinit(a);
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(a);

    var ratings: RatingCounts = .{};

    for (entries) |entry| {
        if (entry.binding != .bound) continue;
        switch (entry.target.type) {
            .episode => {
                const gop = try seen.getOrPut(a, entry.feedback.id);
                if (gop.found_existing) continue;
                ratings.addTaskRating(entry.feedback.rating);
                try ids.append(a, entry.feedback.id);
                if (entry.feedback.acceptance) |acc| {
                    try evs.append(a, .{
                        .fb_id = entry.feedback.id,
                        .source = entry.feedback.source,
                        .value = acc,
                        .ts_ms = entry.feedback.ts_ms,
                    });
                }
            },
            .model_turn, .tool_call => {
                const gop = try seen.getOrPut(a, entry.feedback.id);
                if (gop.found_existing) continue;
                ratings.addChildRating(entry.feedback.rating);
                try ids.append(a, entry.feedback.id);
            },
            .session, .host => {},
        }
    }

    const ev_slice = try evs.toOwnedSlice(a);
    errdefer a.free(ev_slice);
    const id_slice = try ids.toOwnedSlice(a);
    return .{
        .verification = .unknown,
        .acceptance = acceptanceState(ev_slice),
        .acceptance_evidence = ev_slice,
        .ratings = ratings,
        .feedback_ids = id_slice,
    };
}

/// Aggregated outcome summary across episodes with honest verification denominator.
pub const OutcomeSummary = struct {
    episodes: u64 = 0,
    verified_pass: u64 = 0,
    verified_fail: u64 = 0,
    verified_unknown: u64 = 0,
    accepted: u64 = 0,
    rejected: u64 = 0,
    acceptance_unknown: u64 = 0,
    acceptance_mixed: u64 = 0,
    ratings: RatingCounts = .{},

    pub fn fromEpisode(o: EpisodeOutcome) OutcomeSummary {
        var s: OutcomeSummary = .{
            .episodes = 1,
            .ratings = o.ratings,
        };
        switch (o.verification) {
            .pass => s.verified_pass = 1,
            .fail => s.verified_fail = 1,
            .unknown => s.verified_unknown = 1,
        }
        switch (o.acceptance) {
            .accepted => s.accepted = 1,
            .rejected => s.rejected = 1,
            .unknown => s.acceptance_unknown = 1,
            .mixed => s.acceptance_mixed = 1,
        }
        return s;
    }

    pub fn include(s: *OutcomeSummary, o: EpisodeOutcome) void {
        s.* = mergeOutcome(s.*, fromEpisode(o));
    }

    /// `pass + fail`, explicitly excluding `unknown`.
    pub fn verifiedCount(s: OutcomeSummary) u64 {
        return s.verified_pass +| s.verified_fail;
    }

    /// `pass / (pass + fail)`, or `null` whenever `verifiedCount() == 0`.
    pub fn verifiedPassRate(s: OutcomeSummary) ?f64 {
        const denom = s.verifiedCount();
        if (denom == 0) return null;
        return @as(f64, @floatFromInt(s.verified_pass)) / @as(f64, @floatFromInt(denom));
    }
};

pub fn mergeOutcome(a: OutcomeSummary, b: OutcomeSummary) OutcomeSummary {
    return .{
        .episodes = a.episodes +| b.episodes,
        .verified_pass = a.verified_pass +| b.verified_pass,
        .verified_fail = a.verified_fail +| b.verified_fail,
        .verified_unknown = a.verified_unknown +| b.verified_unknown,
        .accepted = a.accepted +| b.accepted,
        .rejected = a.rejected +| b.rejected,
        .acceptance_unknown = a.acceptance_unknown +| b.acceptance_unknown,
        .acceptance_mixed = a.acceptance_mixed +| b.acceptance_mixed,
        .ratings = a.ratings.merge(b.ratings),
    };
}

/// Coverage of workspace file-change recording (`turn_files` annotation).
/// Only `.complete` may report a non-null `changed_files_count`.
pub const TurnFilesCoverage = enum {
    complete,
    partial,
    unavailable,
    missing,

    pub const jsonParse = m.ByName(TurnFilesCoverage).jsonParse;
    pub const jsonParseFromValue = m.ByName(TurnFilesCoverage).jsonParseFromValue;

    pub const Measurement = struct {
        state: TurnFilesCoverage,
        changed_files_count: ?u32,
    };

    /// Derive coverage and optional changed-file count from a `TurnFiles` annotation.
    /// `.partial`, `.unavailable`, and `.missing` ALWAYS keep `changed_files_count = null`
    /// so incomplete or absent annotations never prove zero workspace changes.
    pub fn fromTurnFiles(tf: ?m.TurnFiles) Measurement {
        const files = tf orelse return .{ .state = .missing, .changed_files_count = null };
        return switch (files.state) {
            .ok => if (files.truncated)
                .{ .state = .partial, .changed_files_count = null }
            else
                .{
                    .state = .complete,
                    .changed_files_count = std.math.cast(u32, files.files.len) orelse std.math.maxInt(u32),
                },
            .unavailable, .not_git => .{ .state = .unavailable, .changed_files_count = null },
        };
    }
};

/// Direct node and retained host-annotation friction facts (not derived heuristics).
pub const NodeFrictionFacts = struct {
    timed_out_tools: u32 = 0,
    failed_tools: u32 = 0,
    cancelled_tools: u32 = 0,
    interrupted_turns: u32 = 0,
    incomplete_turns: u32 = 0,
    steer_messages: u32 = 0,
    context_edits: u32 = 0,
    background_spawned: u32 = 0,
    bg_failed: u32 = 0,
    bg_timed_out: u32 = 0,
    bg_cancelled: u32 = 0,
    bg_spawn_failed: u32 = 0,
    /// Only from retained host reports (e.g. `turn_end.stop_reason` or `handoff/*.json`).
    stream_dropped_after_tool: bool = false,
    /// Only from retained host reports (e.g. `handoff/*.json` `effects_unknown`).
    effects_unknown_reported: bool = false,
    turn_files_state: TurnFilesCoverage = .missing,
    changed_files_count: ?u32 = null,

    pub fn setTurnFiles(f: *NodeFrictionFacts, tf: ?m.TurnFiles) void {
        const res = TurnFilesCoverage.fromTurnFiles(tf);
        f.turn_files_state = res.state;
        f.changed_files_count = res.changed_files_count;
    }

    /// Enforce that non-`.complete` coverage never reports a `changed_files_count`.
    pub fn validTurnFilesInvariant(f: NodeFrictionFacts) bool {
        return f.turn_files_state == .complete or f.changed_files_count == null;
    }

    pub fn recordToolExec(f: *NodeFrictionFacts, tool: m.ToolExec) void {
        switch (tool.state()) {
            .ok, .handed_to_background => {},
            .failed => f.failed_tools +|= 1,
            .timed_out => f.timed_out_tools +|= 1,
            .cancelled => f.cancelled_tools +|= 1,
            .queued, .running, .not_started, .unknown => unreachable,
        }
    }

    pub fn recordBackgroundResult(f: *NodeFrictionFacts, res: m.BackgroundResult) void {
        switch (res.status) {
            .exited => if (res.exit_code != 0) {
                f.bg_failed +|= 1;
            },
            .signaled => f.bg_failed +|= 1,
            .timeout => f.bg_timed_out +|= 1,
            .cancelled => f.bg_cancelled +|= 1,
            .spawn_failed => f.bg_spawn_failed +|= 1,
        }
    }

    /// True if any direct node or retained-host friction occurred.
    /// Neutral workspace/context activity (`context_edits`, clean `background_spawned`,
    /// or `turn_files_state` coverage) does not count as friction.
    pub fn hasFriction(f: NodeFrictionFacts) bool {
        return f.timed_out_tools != 0 or
            f.failed_tools != 0 or
            f.cancelled_tools != 0 or
            f.interrupted_turns != 0 or
            f.incomplete_turns != 0 or
            f.steer_messages != 0 or
            f.bg_failed != 0 or
            f.bg_timed_out != 0 or
            f.bg_cancelled != 0 or
            f.bg_spawn_failed != 0 or
            f.stream_dropped_after_tool or
            f.effects_unknown_reported;
    }
};

/// Derived heuristic signals carrying explicit algorithm version and parameters (RFC v2 §3.4).
pub const DerivedSignals = struct {
    algo_version: u32 = signal_algo_version,
    params: SignalParams = .{},
    /// Descriptive only: episode end is not on the session's selected lineage (not undo intent).
    off_lineage: bool = false,
    max_failure_sequence: u32 = 0,
    failure_sequence: bool = false,
    max_repeated_prefix: u32 = 0,
    repeated_prefix: bool = false,
    high_churn: bool = false,
    /// Hint only: matched the final rejection line appended by the host.
    context_edit_rejected_hint: bool = false,
    context_edit_rejected_hint_count: u32 = 0,
    /// Descriptive only: NEVER sets `verification` or `acceptance`.
    low_friction_episode: bool = false,

    pub fn hasDerivedFriction(d: DerivedSignals) bool {
        return d.off_lineage or
            d.failure_sequence or
            d.repeated_prefix or
            d.high_churn or
            d.context_edit_rejected_hint;
    }
};

/// Resource and spend measurements with explicit missing-value counts (RFC v2 §3.4).
/// Missing values are NEVER zero-filled; published subtotals are never an invoice including retries.
pub const EpisodeCost = struct {
    responses_total: u64 = 0,
    responses_completed: u64 = 0,
    tool_calls_total: u64 = 0,
    /// `prompt` + `steer` messages (`0` for pure `auto` episodes).
    human_interventions: u64 = 0,
    known_input_tokens: u64 = 0,
    known_cached_tokens: u64 = 0,
    known_output_tokens: u64 = 0,
    known_cost_microusd: u64 = 0,
    cost_estimated: bool = false,
    known_duration_ms: u64 = 0,
    duration_wall_ms: ?u64 = null,
    missing_tokens_responses: u64 = 0,
    missing_cost_responses: u64 = 0,
    missing_duration_responses: u64 = 0,

    pub fn isEmpty(c: EpisodeCost) bool {
        return c.responses_total == 0 and
            c.responses_completed == 0 and
            c.tool_calls_total == 0 and
            c.human_interventions == 0 and
            c.known_input_tokens == 0 and
            c.known_cached_tokens == 0 and
            c.known_output_tokens == 0 and
            c.known_cost_microusd == 0 and
            !c.cost_estimated and
            c.known_duration_ms == 0 and
            c.duration_wall_ms == null and
            c.missing_tokens_responses == 0 and
            c.missing_cost_responses == 0 and
            c.missing_duration_responses == 0;
    }

    /// Index the unfiltered path: elapsed_s is cumulative within runWithImages,
    /// even when the previous response belongs to another stratum or fork.
    pub fn includeResponse(c: *EpisodeCost, responses: []const ResponseRecord, index: usize) void {
        const r = responses[index];
        c.responses_total +|= 1;
        if (r.status == .completed) c.responses_completed +|= 1;
        c.tool_calls_total +|= r.tool_calls_count;

        if (r.input_tokens) |n| c.known_input_tokens +|= n;
        if (r.cached_tokens) |n| c.known_cached_tokens +|= n;
        if (r.output_tokens) |n| c.known_output_tokens +|= n;
        if (r.input_tokens == null or r.output_tokens == null) {
            c.missing_tokens_responses +|= 1;
        }

        if (r.cost_microusd) |micro| {
            c.known_cost_microusd +|= micro;
            if (r.cost_estimated) c.cost_estimated = true;
        } else {
            c.missing_cost_responses +|= 1;
        }

        if (r.elapsed_s) |sec| {
            const prev = if (index == 0) null else responses[index - 1].elapsed_s;
            const delta = if (prev != null and sec >= prev.?) sec - prev.? else sec;
            c.known_duration_ms +|= delta *| 1000;
        } else {
            c.missing_duration_responses +|= 1;
        }
    }

    pub fn fromResponses(responses: []const ResponseRecord, human_interventions: u64, duration_wall_ms: ?u64) EpisodeCost {
        var c: EpisodeCost = .{
            .human_interventions = human_interventions,
            .duration_wall_ms = duration_wall_ms,
        };
        for (0..responses.len) |i| c.includeResponse(responses, i);
        return c;
    }

    /// Complete cost in micro-USD, or `null` if any response lacked cost.
    pub fn completeCostMicrousd(c: EpisodeCost) ?u64 {
        if (c.missing_cost_responses != 0) return null;
        return c.known_cost_microusd;
    }

    /// Complete `input + output` token total, or `null` if any response lacked token counts or on overflow.
    pub fn completeTokens(c: EpisodeCost) ?u64 {
        if (c.missing_tokens_responses != 0) return null;
        return std.math.add(u64, c.known_input_tokens, c.known_output_tokens) catch null;
    }

    /// Complete response duration total in ms, or `null` if any response lacked elapsed time.
    pub fn completeDurationMs(c: EpisodeCost) ?u64 {
        if (c.missing_duration_responses != 0) return null;
        return c.known_duration_ms;
    }
};

/// Combine two `EpisodeCost` records, propagating missing counts and `duration_wall_ms` gaps honestly.
/// An empty zero `EpisodeCost{}` acts as the monoid identity.
pub fn mergeCost(a: EpisodeCost, b: EpisodeCost) EpisodeCost {
    if (a.isEmpty()) return b;
    if (b.isEmpty()) return a;
    return .{
        .responses_total = a.responses_total +| b.responses_total,
        .responses_completed = a.responses_completed +| b.responses_completed,
        .tool_calls_total = a.tool_calls_total +| b.tool_calls_total,
        .human_interventions = a.human_interventions +| b.human_interventions,
        .known_input_tokens = a.known_input_tokens +| b.known_input_tokens,
        .known_cached_tokens = a.known_cached_tokens +| b.known_cached_tokens,
        .known_output_tokens = a.known_output_tokens +| b.known_output_tokens,
        .known_cost_microusd = a.known_cost_microusd +| b.known_cost_microusd,
        .cost_estimated = a.cost_estimated or b.cost_estimated,
        .known_duration_ms = a.known_duration_ms +| b.known_duration_ms,
        .duration_wall_ms = if (a.duration_wall_ms != null and b.duration_wall_ms != null)
            a.duration_wall_ms.? +| b.duration_wall_ms.?
        else
            null,
        .missing_tokens_responses = a.missing_tokens_responses +| b.missing_tokens_responses,
        .missing_cost_responses = a.missing_cost_responses +| b.missing_cost_responses,
        .missing_duration_responses = a.missing_duration_responses +| b.missing_duration_responses,
    };
}

/// Rebuildable view of one user task (or separated autonomous wake) segment (RFC v2 §3.3).
pub const Episode = struct {
    id: EpisodeId,
    boundary: Boundary,
    origin: EpisodeOrigin,
    run_purpose: EpisodePurpose = .unknown,
    mixed_run_purpose: bool = false,
    stop_reason: ?m.StopReason = null,
    mixed_models: bool = false,
    mixed_efforts: bool = false,
    mixed_prompts: bool = false,
    mixed_profiles: bool = false,
    profile_hash: ?[]const u8 = null,
    route_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?m.Effort = null,
    start_ts_ms: i64 = 0,
    end_ts_ms: i64 = 0,
    inherited_prefix: bool = false,
    responses: []const ResponseRecord = &.{},
    outcome: EpisodeOutcome = .{},
    friction: NodeFrictionFacts = .{},
    derived: DerivedSignals = .{},
    cost: EpisodeCost = .{},

    /// True only for everyday human work (`run_purpose == .normal` and `origin == .human`).
    pub fn isEveryday(e: Episode) bool {
        return e.run_purpose == .normal and e.origin == .human;
    }
};

fn isWhitespaceCp(cp: u21) bool {
    return switch (cp) {
        9...13, 0x85, 0x2028, 0x2029 => true,
        else => m.isSpaceSeparator(cp),
    };
}

/// Normalize a command string by trimming outer whitespace, collapsing internal
/// whitespace runs to a single ASCII space, sanitizing ill-formed UTF-8, and truncating
/// safely at a UTF-8 codepoint boundary of at most `max_bytes` bytes (no trailing space).
pub fn normalizeCommandPrefix(a: A, command: []const u8, max_bytes: usize) ![]u8 {
    if (max_bytes == 0 or command.len == 0) return a.alloc(u8, 0);
    const clean = try m.sanitizeUtf8(a, command);
    defer if (clean.ptr != command.ptr) a.free(clean);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, @min(clean.len, max_bytes));

    var it = std.unicode.Utf8View.initUnchecked(clean).iterator();
    var pending_space = false;
    var cp_buf: [4]u8 = undefined;

    while (it.nextCodepoint()) |cp| {
        if (isWhitespaceCp(cp)) {
            if (out.items.len != 0) pending_space = true;
            continue;
        }
        const cp_len = std.unicode.utf8Encode(cp, &cp_buf) catch unreachable;
        const need = cp_len + @intFromBool(pending_space);
        if (out.items.len + need > max_bytes) break;
        if (pending_space) {
            out.appendAssumeCapacity(' ');
            pending_space = false;
        }
        out.appendSliceAssumeCapacity(cp_buf[0..cp_len]);
    }
    return out.toOwnedSlice(a);
}

pub const DeriveInput = struct {
    boundary: Boundary = .open,
    origin: EpisodeOrigin = .unknown,
    stop_reason: ?m.StopReason = null,
    off_lineage: bool = false,
    /// Chronological model `tool_exec` nodes only (must exclude `!` user shell receipts).
    model_tools: []const m.ToolExec = &.{},
    friction: NodeFrictionFacts = .{},
    outcome: EpisodeOutcome = .{},
    cost: EpisodeCost = .{},
    params: SignalParams = .{},
};

/// Compute versioned `DerivedSignals` for one episode without mutating outcome/verification/acceptance.
/// All internal scratch allocations are released before returning; the returned value owns no memory.
pub fn deriveSignals(a: A, input: DeriveInput) !DerivedSignals {
    const params = input.params;
    var cur_fail_seq: u32 = 0;
    var max_fail_seq: u32 = 0;
    var max_rep_prefix: u32 = 0;
    var ctx_rej_count: u32 = 0;

    var prefix_counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer {
        var kit = prefix_counts.keyIterator();
        while (kit.next()) |k| a.free(k.*);
        prefix_counts.deinit(a);
    }

    for (input.model_tools) |tool| {
        switch (tool.state()) {
            .ok, .handed_to_background => cur_fail_seq = 0,
            .failed, .timed_out, .cancelled => {
                cur_fail_seq +|= 1;
                max_fail_seq = @max(max_fail_seq, cur_fail_seq);
            },
            .queued, .running, .not_started, .unknown => unreachable,
        }

        const output = tool.head_tail_output;
        const last_line = if (std.mem.findScalarLast(u8, output, '\n')) |nl| output[nl + 1 ..] else output;
        const prefix = context_edit_rejected_marker ++ " ";
        if (last_line.len > prefix.len + 1 and std.mem.startsWith(u8, last_line, prefix) and last_line[last_line.len - 1] == ']') {
            ctx_rej_count +|= 1;
        }

        if (params.repeated_prefix_max_bytes != 0 and tool.command.len != 0) {
            const norm = try normalizeCommandPrefix(a, tool.command, params.repeated_prefix_max_bytes);
            if (norm.len == 0) {
                a.free(norm);
            } else {
                const gop = try prefix_counts.getOrPut(a, norm);
                if (gop.found_existing) {
                    a.free(norm);
                    gop.value_ptr.* +|= 1;
                } else {
                    gop.value_ptr.* = 1;
                }
                max_rep_prefix = @max(max_rep_prefix, gop.value_ptr.*);
            }
        }
    }

    const failure_seq = params.failure_seq_min_len != 0 and max_fail_seq >= params.failure_seq_min_len;
    const repeated_pref = params.repeated_prefix_min_count != 0 and max_rep_prefix >= params.repeated_prefix_min_count;
    const tool_calls_total = @max(input.cost.tool_calls_total, @as(u64, input.model_tools.len));
    const high_churn =
        (params.high_churn_min_tool_calls != 0 and tool_calls_total >= params.high_churn_min_tool_calls) or
        (params.high_churn_min_model_turns != 0 and input.cost.responses_total >= params.high_churn_min_model_turns) or
        (params.high_churn_min_steers != 0 and input.friction.steer_messages >= params.high_churn_min_steers);
    const ctx_rej_hint = ctx_rej_count != 0;

    var derived: DerivedSignals = .{
        .algo_version = params.algo_version,
        .params = params,
        .off_lineage = input.off_lineage,
        .max_failure_sequence = max_fail_seq,
        .failure_sequence = failure_seq,
        .max_repeated_prefix = max_rep_prefix,
        .repeated_prefix = repeated_pref,
        .high_churn = high_churn,
        .context_edit_rejected_hint = ctx_rej_hint,
        .context_edit_rejected_hint_count = ctx_rej_count,
        .low_friction_episode = false,
    };

    derived.low_friction_episode =
        input.boundary == .recorded and
        input.origin == .human and
        input.stop_reason == .done and
        input.cost.responses_completed >= 1 and
        input.cost.responses_total <= input.cost.responses_completed and
        max_fail_seq == 0 and
        !input.friction.hasFriction() and
        !derived.hasDerivedFriction() and
        input.outcome.verification != .fail and
        !input.outcome.hasNegativeFeedback();

    return derived;
}

/// One response observation fed into per-route fingerprint drift analysis (RFC v2 §4.1).
pub const DriftObservation = struct {
    ts_ms: i64,
    system_fingerprint: ?[]const u8 = null,
    served_model: ?[]const u8 = null,
    /// Optional tie-breaker when timestamps match (e.g. `node_id`).
    order_key: u64 = 0,

    pub fn fromResponse(r: ResponseRecord) DriftObservation {
        return .{
            .ts_ms = r.ts_ms,
            .system_fingerprint = r.system_fingerprint,
            .served_model = r.served_model,
            .order_key = r.node_id,
        };
    }
};

pub const FingerprintCount = struct {
    fingerprint: []const u8,
    count: u64,
    first_ts_ms: i64,
    last_ts_ms: i64,
};

pub const FingerprintTransition = struct {
    from: []const u8,
    to: []const u8,
    ts_ms: i64,
};

/// Per-route fingerprint frequency, transition, and oscillation summary over one window (RFC v2 §4.1).
/// Missing (`null`) fingerprints are counted separately and NEVER trigger drift.
/// At most one drift hint is raised per route/window (`drift_hint_count` is `0` or `1`).
pub const DriftSummary = struct {
    route_key: []const u8 = "",
    total_responses: u64 = 0,
    observed_fingerprint_count: u64 = 0,
    missing_fingerprint_count: u64 = 0,
    distinct_fingerprints: []const FingerprintCount = &.{},
    transitions: []const FingerprintTransition = &.{},
    oscillation_detected: bool = false,
    drift_hint: bool = false,
    drift_hint_count: u8 = 0,
    window_start_ms: ?i64 = null,
    window_end_ms: ?i64 = null,

    pub fn deinit(d: DriftSummary, a: A) void {
        if (d.distinct_fingerprints.len != 0) a.free(d.distinct_fingerprints);
        if (d.transitions.len != 0) a.free(d.transitions);
    }
};

const IndexedObservation = struct {
    obs: DriftObservation,
    index: usize,

    fn chronological(_: void, x: IndexedObservation, y: IndexedObservation) bool {
        if (x.obs.ts_ms != y.obs.ts_ms) return x.obs.ts_ms < y.obs.ts_ms;
        if (x.obs.order_key != y.obs.order_key) return x.obs.order_key < y.obs.order_key;
        return x.index < y.index;
    }
};

fn fingerprintCountLess(_: void, x: FingerprintCount, y: FingerprintCount) bool {
    if (x.count != y.count) return x.count > y.count;
    if (x.first_ts_ms != y.first_ts_ms) return x.first_ts_ms < y.first_ts_ms;
    return std.mem.lessThan(u8, x.fingerprint, y.fingerprint);
}

/// Summarize chronological fingerprint frequencies, non-null transitions, missing counts,
/// oscillation (`A -> B -> A`), and at most one `drift_hint` per route/window.
/// Absence (`null` or empty fingerprint) never creates a transition or triggers drift.
pub fn computeDrift(a: A, route_key: []const u8, observations: []const DriftObservation) !DriftSummary {
    if (observations.len == 0) {
        return .{ .route_key = route_key };
    }

    const ordered = try a.alloc(IndexedObservation, observations.len);
    defer a.free(ordered);
    for (observations, 0..) |obs, i| ordered[i] = .{ .obs = obs, .index = i };
    std.mem.sort(IndexedObservation, ordered, {}, IndexedObservation.chronological);

    var counts: std.StringArrayHashMapUnmanaged(FingerprintCount) = .empty;
    defer counts.deinit(a);
    var transitions: std.ArrayList(FingerprintTransition) = .empty;
    errdefer transitions.deinit(a);

    var observed: u64 = 0;
    var missing: u64 = 0;
    var last_fp: ?[]const u8 = null;
    var oscillation = false;

    for (ordered) |item| {
        const obs = item.obs;
        const raw = obs.system_fingerprint orelse {
            missing +|= 1;
            continue;
        };
        if (raw.len == 0) {
            missing +|= 1;
            continue;
        }
        observed +|= 1;

        const gop = try counts.getOrPut(a, raw);
        const already_seen = gop.found_existing;
        if (already_seen) {
            gop.value_ptr.count +|= 1;
            if (obs.ts_ms < gop.value_ptr.first_ts_ms) gop.value_ptr.first_ts_ms = obs.ts_ms;
            if (obs.ts_ms > gop.value_ptr.last_ts_ms) gop.value_ptr.last_ts_ms = obs.ts_ms;
        } else {
            gop.value_ptr.* = .{
                .fingerprint = raw,
                .count = 1,
                .first_ts_ms = obs.ts_ms,
                .last_ts_ms = obs.ts_ms,
            };
        }

        if (last_fp) |prev| {
            if (!std.mem.eql(u8, prev, raw)) {
                try transitions.append(a, .{
                    .from = prev,
                    .to = raw,
                    .ts_ms = obs.ts_ms,
                });
                if (already_seen) oscillation = true;
                last_fp = raw;
            }
        } else {
            last_fp = raw;
        }
    }

    const distinct = try a.alloc(FingerprintCount, counts.count());
    errdefer a.free(distinct);
    @memcpy(distinct, counts.values());
    std.mem.sort(FingerprintCount, distinct, {}, fingerprintCountLess);

    const trans_slice = try transitions.toOwnedSlice(a);
    const has_drift = distinct.len >= 2;
    return .{
        .route_key = route_key,
        .total_responses = ordered.len,
        .observed_fingerprint_count = observed,
        .missing_fingerprint_count = missing,
        .distinct_fingerprints = distinct,
        .transitions = trans_slice,
        .oscillation_detected = oscillation,
        .drift_hint = has_drift,
        .drift_hint_count = @intFromBool(has_drift),
        .window_start_ms = ordered[0].obs.ts_ms,
        .window_end_ms = ordered[ordered.len - 1].obs.ts_ms,
    };
}
