//! Lock-free read-only episode mining, stratified reporting, fingerprint drift
//! detection, and combined explicit + implicit bundle export (RFC v2 §3.3, §3.4, §4.1, §8).
//!
//! Boundary: L1 `hanu_store` (`std`, `hanu_model`, `hanu_ownership`, sibling store modules).
//! Never takes the `session.jsonl` writer lock, never opens `blobs/` or `credentials`,
//! and never follows symlinks when walking sessions or reading retained host reports.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");

const fb = @import("feedback.zig");
const fs = @import("files.zig");
const journal = @import("journal.zig");
const metadata = @import("metadata.zig");
const scan = @import("scan.zig");

pub const ep = m.episode;
pub const uf = m.user_feedback;
pub const Scope = fb.Scope;
pub const RedactSecrets = fb.RedactSecrets;
pub const max_segments = uf.max_export_segments;
pub const max_export_bytes = uf.max_export_bytes;

const hash_len = 64;
const max_handoff_files: usize = 64;
const max_handoff_bytes: usize = 1024 * 1024;
const max_ancestor_depth: usize = 256;

pub const MineOptions = struct {
    scope: Scope,
    since_ms: ?i64 = null,
    /// Matches requested `model`, `route.json` `wire_model`, or exact 64-hex `route_key`.
    model: ?[]const u8 = null,
    params: ep.SignalParams = .{},
    secrets: RedactSecrets = .{},
};

pub const FrictionSummary = struct {
    low_friction_episodes: u64 = 0,
    timed_out_tools: u64 = 0,
    failed_tools: u64 = 0,
    cancelled_tools: u64 = 0,
    interrupted_turns: u64 = 0,
    incomplete_turns: u64 = 0,
    steer_messages: u64 = 0,
    context_edits: u64 = 0,
    background_spawned: u64 = 0,
    bg_failed: u64 = 0,
    bg_timed_out: u64 = 0,
    bg_cancelled: u64 = 0,
    bg_spawn_failed: u64 = 0,
    stream_dropped_after_tool: u64 = 0,
    effects_unknown_reported: u64 = 0,
    off_lineage_episodes: u64 = 0,
    failure_sequence_episodes: u64 = 0,
    repeated_prefix_episodes: u64 = 0,
    high_churn_episodes: u64 = 0,
    context_edit_rejected_hint_episodes: u64 = 0,

    pub fn includeEpisode(f: *FrictionSummary, e: ep.Episode) void {
        if (e.derived.low_friction_episode) f.low_friction_episodes +|= 1;
        f.timed_out_tools +|= e.friction.timed_out_tools;
        f.failed_tools +|= e.friction.failed_tools;
        f.cancelled_tools +|= e.friction.cancelled_tools;
        f.interrupted_turns +|= e.friction.interrupted_turns;
        f.incomplete_turns +|= e.friction.incomplete_turns;
        f.steer_messages +|= e.friction.steer_messages;
        f.context_edits +|= e.friction.context_edits;
        f.background_spawned +|= e.friction.background_spawned;
        f.bg_failed +|= e.friction.bg_failed;
        f.bg_timed_out +|= e.friction.bg_timed_out;
        f.bg_cancelled +|= e.friction.bg_cancelled;
        f.bg_spawn_failed +|= e.friction.bg_spawn_failed;
        if (e.friction.stream_dropped_after_tool) f.stream_dropped_after_tool +|= 1;
        if (e.friction.effects_unknown_reported) f.effects_unknown_reported +|= 1;
        if (e.derived.off_lineage) f.off_lineage_episodes +|= 1;
        if (e.derived.failure_sequence) f.failure_sequence_episodes +|= 1;
        if (e.derived.repeated_prefix) f.repeated_prefix_episodes +|= 1;
        if (e.derived.high_churn) f.high_churn_episodes +|= 1;
        if (e.derived.context_edit_rejected_hint) f.context_edit_rejected_hint_episodes +|= 1;
    }

    pub fn merge(a: FrictionSummary, b: FrictionSummary) FrictionSummary {
        var out: FrictionSummary = .{};
        inline for (@typeInfo(FrictionSummary).@"struct".field_names) |name| {
            @field(out, name) = @field(a, name) +| @field(b, name);
        }
        return out;
    }
};

pub const AggregateSummary = struct {
    outcome: ep.OutcomeSummary = .{},
    friction: FrictionSummary = .{},
    cost: ep.EpisodeCost = .{},
};

pub const StratumRow = struct {
    route_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    project_key: []const u8,
    effort: ?m.Effort = null,
    run_purpose: ep.EpisodePurpose = .unknown,
    mixed_models: bool = false,
    route: ?uf.RouteDescriptor = null,
    outcome: ep.OutcomeSummary = .{},
    friction: FrictionSummary = .{},
    cost: ep.EpisodeCost = .{},
    drift_hint: bool = false,
};

pub const Exclusions = struct {
    eval_episodes: usize = 0,
    rsi_episodes: usize = 0,
    auto_episodes: usize = 0,
    unknown_origin_episodes: usize = 0,
    deduped_fork_episodes: usize = 0,
    mixed_model_episodes_excluded: usize = 0,
    ambiguous_nodes: usize = 0,
    unbound_feedback: usize = 0,
    pending_feedback: usize = 0,
    missing_evidence_feedback: usize = 0,
    non_episode_feedback: usize = 0,

    pub fn isEmpty(e: Exclusions) bool {
        return e.eval_episodes == 0 and
            e.rsi_episodes == 0 and
            e.auto_episodes == 0 and
            e.unknown_origin_episodes == 0 and
            e.deduped_fork_episodes == 0 and
            e.mixed_model_episodes_excluded == 0 and
            e.ambiguous_nodes == 0 and
            e.unbound_feedback == 0 and
            e.pending_feedback == 0 and
            e.missing_evidence_feedback == 0 and
            e.non_episode_feedback == 0;
    }
};

pub const LegacyCoverage = struct {
    missing_turn_end_episodes: usize = 0,
    unknown_origin_episodes: usize = 0,
    unknown_run_purpose_episodes: usize = 0,
    missing_route_key_turns: usize = 0,
    missing_turn_files_episodes: usize = 0,
    partial_turn_files_episodes: usize = 0,
};

pub const MineReport = struct {
    v: u8 = ep.schema_version,
    signal_algo_version: u32 = ep.signal_algo_version,
    params: ep.SignalParams = .{},
    scope: []const u8,
    model_filter: ?[]const u8 = null,
    since_ms: ?i64 = null,
    included_segments: usize = 0,
    omitted_segments: usize = 0,
    truncated: bool = false,
    coverage_start_ms: ?i64 = null,
    coverage_end_ms: ?i64 = null,
    skipped_corrupt: usize = 0,
    skipped_unpublished: usize = 0,
    everyday: AggregateSummary = .{},
    strata: []const StratumRow = &.{},
    excluded_strata: []const StratumRow = &.{},
    exclusions: Exclusions = .{},
    legacy_coverage: LegacyCoverage = .{},
    drift: []const ep.DriftSummary = &.{},
    episodes: []const ep.Episode = &.{},
};

pub const BundleExportOptions = struct {
    scope: Scope,
    since_ms: ?i64 = null,
    open_only: bool = false,
    params: ep.SignalParams = .{},
    secrets: RedactSecrets = .{},
};

pub const ImplicitEpisodeRecord = struct {
    v: u8 = ep.schema_version,
    type: []const u8 = "episode",
    signal_algo_version: u32 = ep.signal_algo_version,
    episode: ep.Episode,
};

pub const DriftSummaryRecord = struct {
    v: u8 = ep.schema_version,
    type: []const u8 = "drift_summary",
    signal_algo_version: u32 = ep.signal_algo_version,
    drift: ep.DriftSummary,
};

pub const BundleExportResult = struct {
    jsonl: []const u8,
    explicit_records: []const fb.ExportRecord,
    episodes: []const ep.Episode,
    drift: []const ep.DriftSummary,
    included_segments: usize = 0,
    included_records: usize = 0,
    included_explicit_records: usize = 0,
    included_implicit_records: usize = 0,
    truncated: bool = false,
    coverage_start_ms: ?i64 = null,
    coverage_end_ms: ?i64 = null,
    omitted_segments: usize = 0,
    /// Count of omitted records from rendered segments (and any drift lines) dropped by budget caps.
    omitted_records: usize = 0,
    skipped_corrupt: usize = 0,
    skipped_unpublished: usize = 0,
};

// ---------------------------------------------------------------------------
// Internal session discovery, batch-chain validation, and episode extraction
// ---------------------------------------------------------------------------

const SessionCandidate = struct {
    project_key: []const u8,
    sid: []const u8,
    key: []const u8,
    mtime_ns: i96,

    fn newestFirst(_: void, x: SessionCandidate, y: SessionCandidate) bool {
        if (x.mtime_ns != y.mtime_ns) return x.mtime_ns > y.mtime_ns;
        if (!mem.eql(u8, x.project_key, y.project_key)) return mem.lessThan(u8, x.project_key, y.project_key);
        return mem.lessThan(u8, x.sid, y.sid);
    }

    fn keyOrder(_: void, x: SessionCandidate, y: SessionCandidate) bool {
        if (!mem.eql(u8, x.project_key, y.project_key)) return mem.lessThan(u8, x.project_key, y.project_key);
        return mem.lessThan(u8, x.sid, y.sid);
    }
};

const Discovery = struct {
    selected: []SessionCandidate,
    omitted_segments: usize,
    skipped_corrupt: usize,
};

fn discoverSessions(tmp: A, io: Io, sessions_dir: Io.Dir, scope: Scope) !Discovery {
    const Collector = struct {
        a: A,
        list: std.ArrayList(SessionCandidate) = .empty,
        skipped_corrupt: usize = 0,

        pub fn visit(self: *@This(), io_: Io, project: []const u8, id: []const u8, dir: Io.Dir) !void {
            try io_.checkCancel();
            const j_stamp = fs.Stamp.read(dir, "session.jsonl", .file) catch |err| switch (err) {
                error.FileNotFound => {
                    if (fs.Stamp.read(dir, "meta.json", .file)) |_| {
                        self.skipped_corrupt += 1;
                    } else |merr| switch (merr) {
                        error.FileNotFound => {},
                        else => self.skipped_corrupt += 1,
                    }
                    return;
                },
                else => {
                    self.skipped_corrupt += 1;
                    return;
                },
            };
            if (j_stamp.size == 0) {
                if (fs.Stamp.read(dir, "meta.json", .file)) |_| {
                    // Truncated publication: meta exists with zero-byte journal.
                } else |merr| switch (merr) {
                    error.FileNotFound => return, // Unstarted session; not corrupt.
                    else => {},
                }
            }
            const proj = try self.a.dupe(u8, project);
            const sid = try self.a.dupe(u8, id);
            const key = try std.fmt.allocPrint(self.a, "{s}/{s}", .{ proj, sid });
            try self.list.append(self.a, .{
                .project_key = proj,
                .sid = sid,
                .key = key,
                .mtime_ns = j_stamp.mtime_ns,
            });
        }
    };

    var col: Collector = .{ .a = tmp };
    switch (scope) {
        .all => try scan.each(io, sessions_dir, &col),
        .stem => |s| {
            if (fb.validProjectKey(s)) {
                if (try scan.child(io, sessions_dir, s, true)) |pdir| {
                    defer pdir.close(io);
                    try scan.eachIn(io, pdir, s, &col);
                }
            }
        },
    }

    mem.sort(SessionCandidate, col.list.items, {}, SessionCandidate.newestFirst);
    const keep = @min(col.list.items.len, max_segments);
    const omitted = col.list.items.len - keep;
    return .{
        .selected = col.list.items[0..keep],
        .omitted_segments = omitted,
        .skipped_corrupt = col.skipped_corrupt,
    };
}

fn openSessionDir(io: Io, sessions_dir: Io.Dir, project_key: []const u8, sid: []const u8) !?Io.Dir {
    const pdir = try scan.child(io, sessions_dir, project_key, false) orelse return null;
    defer pdir.close(io);
    return try scan.child(io, pdir, sid, false);
}

fn readForkParent(tmp: A, io: Io, sessions_dir: Io.Dir, project_key: []const u8, sid: []const u8) !?[]const u8 {
    const sdir = try openSessionDir(io, sessions_dir, project_key, sid) orelse return null;
    defer sdir.close(io);
    const md = metadata.readMeta(tmp, io, sdir) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    };
    const f = md.fork orelse return null;
    if (!scan.validId(f.session)) return null;
    return f.session;
}

const ValidBatch = struct {
    nodes: []const m.EventNode,
    hash: []const u8,
    chain_digest: m.BlobHash,
    chain_hex: [hash_len]u8,
    turn_files: ?journal.TurnFiles = null,
    turn_end: ?uf.TurnEnd = null,
    inherited: bool = false,
};

const NodeEntry = struct {
    node: *const m.EventNode,
    batch_idx: usize,
    has_children: bool = false,
};

const ValidTree = struct {
    meta: metadata.Meta,
    root: m.SessionInit,
    batches: []ValidBatch,
    nodes: std.AutoHashMapUnmanaged(u64, NodeEntry),
    corrupt_lines: usize,
    unpublished_batches: usize,
};

const TreeLoadResult = union(enum) {
    ok: ValidTree,
    corrupt: struct { corrupt: usize, unpublished: usize },
    unstarted,
};

fn loadValidTree(
    tmp: A,
    io: Io,
    sdir: Io.Dir,
    project_key: []const u8,
    seen_batch_chains: *const std.StringHashMapUnmanaged(void),
    redactor: ?*fb.Redactor,
    env: ?*const std.process.Environ.Map,
) !TreeLoadResult {
    const md = metadata.readMeta(tmp, io, sdir) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.FileNotFound => {
            const st = fs.Stamp.read(sdir, "session.jsonl", .file) catch return .{ .corrupt = .{ .corrupt = 1, .unpublished = 0 } };
            if (st.size == 0) return .unstarted;
            return .{ .corrupt = .{ .corrupt = 1, .unpublished = 0 } };
        },
        else => return .{ .corrupt = .{ .corrupt = 1, .unpublished = 0 } },
    };

    if (redactor) |r| {
        for (md.private_env) |name| try r.addKey(name, env);
    }

    const sv = try scan.peek(tmp, io, sdir);
    if (sv.meta == null or sv.read_error != null) {
        return .{ .corrupt = .{ .corrupt = 1, .unpublished = 0 } };
    }

    var corrupt_lines: usize = 0;
    for (sv.bad) |b| {
        if (mem.eql(u8, b.reason, "Truncated")) continue;
        corrupt_lines += 1;
    }

    const project_digest = m.BlobHash.of(project_key);
    var valid_batches: std.ArrayList(ValidBatch) = .empty;
    var node_to_batch: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    var node_map: std.AutoHashMapUnmanaged(u64, NodeEntry) = .empty;
    var unpublished_batches: usize = 0;

    for (sv.batches) |b| {
        try io.checkCancel();
        if (!b.verified) continue; // Already counted in `sv.bad` / `corrupt_lines`.
        if (!b.published) {
            unpublished_batches += 1;
            continue;
        }
        if (b.nodes.len == 0 or b.hash.len != hash_len) continue;

        const first = b.nodes[0];
        const first_id = @backingInt(first.id);
        var chain_digest: m.BlobHash = undefined;

        if (first.id == .root) {
            if (first.parent_id != null or first.kind != .session_init or b.nodes.len != 1) continue;
            if (node_map.contains(first_id)) continue;
            chain_digest = m.BlobHash.of(&(project_digest.digest ++ b.hash[0..hash_len].*));
        } else {
            const pid = first.parent_id orelse continue;
            const pid_u64 = @backingInt(pid);
            if (pid_u64 >= first_id) continue;
            const parent_batch_idx = node_to_batch.get(pid_u64) orelse continue;
            if (node_map.contains(first_id)) continue;

            var ok_chain = true;
            for (b.nodes[1..], 1..) |n, i| {
                const nid = @backingInt(n.id);
                const prev_id = @backingInt(b.nodes[i - 1].id);
                if (n.parent_id != b.nodes[i - 1].id or nid <= prev_id or node_map.contains(nid)) {
                    ok_chain = false;
                    break;
                }
            }
            if (!ok_chain) continue;

            chain_digest = m.BlobHash.of(&(valid_batches.items[parent_batch_idx].chain_digest.digest ++ b.hash[0..hash_len].*));
        }

        const chain_hex = chain_digest.hex();
        const inherited = (md.fork != null) and seen_batch_chains.contains(&chain_hex);
        const b_idx = valid_batches.items.len;
        try valid_batches.append(tmp, .{
            .nodes = b.nodes,
            .hash = b.hash,
            .chain_digest = chain_digest,
            .chain_hex = chain_hex,
            .turn_files = b.turn_files,
            .turn_end = b.turn_end,
            .inherited = inherited,
        });

        for (b.nodes) |*n| {
            const nid = @backingInt(n.id);
            try node_to_batch.put(tmp, nid, b_idx);
            try node_map.put(tmp, nid, .{ .node = n, .batch_idx = b_idx });
            if (n.parent_id) |pid| {
                if (node_map.getPtr(@backingInt(pid))) |pentry| {
                    pentry.has_children = true;
                }
            }
        }
    }

    const root_entry = node_map.get(0) orelse {
        return .{ .corrupt = .{
            .corrupt = if (corrupt_lines != 0) corrupt_lines else 1,
            .unpublished = unpublished_batches,
        } };
    };
    if (root_entry.node.kind != .session_init) {
        return .{ .corrupt = .{
            .corrupt = if (corrupt_lines != 0) corrupt_lines else 1,
            .unpublished = unpublished_batches,
        } };
    }
    const root_init = root_entry.node.kind.session_init;
    if (redactor) |r| {
        for (root_init.key_names) |name| try r.addKey(name, env);
    }

    return .{ .ok = .{
        .meta = md,
        .root = root_init,
        .batches = valid_batches.items,
        .nodes = node_map,
        .corrupt_lines = corrupt_lines,
        .unpublished_batches = unpublished_batches,
    } };
}

fn seedAncestorBatchChains(
    tmp: A,
    io: Io,
    sessions_dir: Io.Dir,
    project_key: []const u8,
    sid: []const u8,
    seen_batch_chains: *std.StringHashMapUnmanaged(void),
) !void {
    const sdir = try openSessionDir(io, sessions_dir, project_key, sid) orelse return;
    defer sdir.close(io);
    const loaded = try loadValidTree(tmp, io, sdir, project_key, seen_batch_chains, null, null);
    switch (loaded) {
        .ok => |tree| {
            for (tree.batches) |b| {
                if (!seen_batch_chains.contains(&b.chain_hex)) {
                    const owned = try tmp.dupe(u8, &b.chain_hex);
                    try seen_batch_chains.put(tmp, owned, {});
                }
            }
        },
        .corrupt, .unstarted => {},
    }
}

const RetainedHandoff = struct {
    head: u64,
    start_head: ?u64,
    stop_reason: ?m.StopReason,
    effects_unknown: bool,
};

fn readHandoffReports(tmp: A, io: Io, sdir: Io.Dir, sid: []const u8) ![]const RetainedHandoff {
    const hdir = sdir.openDir(io, "handoff", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return &.{},
    };
    defer hdir.close(io);

    const Wire = struct {
        schema: u8 = 0,
        session_id: []const u8 = "",
        head: ?u64 = null,
        start_head: ?u64 = null,
        stop_reason: ?m.StopReason = null,
        effects_unknown: bool = false,
    };

    var out: std.ArrayList(RetainedHandoff) = .empty;
    var it = hdir.iterate();
    var scanned: usize = 0;
    while (try it.next(io)) |entry| {
        try io.checkCancel();
        if (!mem.endsWith(u8, entry.name, ".json")) continue;
        if (scanned >= max_handoff_files) break;
        scanned += 1;

        const r = fs.bounded(tmp, io, hdir, entry.name, max_handoff_bytes) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => continue,
        };
        if (r.oversize or r.bytes.len == 0) continue;

        const parsed = std.json.parseFromSliceLeaky(Wire, tmp, r.bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (parsed.schema != 1 or !mem.eql(u8, parsed.session_id, sid)) continue;
        const head = parsed.head orelse continue;
        try out.append(tmp, .{
            .head = head,
            .start_head = parsed.start_head,
            .stop_reason = parsed.stop_reason,
            .effects_unknown = parsed.effects_unknown,
        });
    }
    return out.items;
}

const TurnFilesTracker = struct {
    seen_any: bool = false,
    unavailable: bool = false,
    partial: bool = false,
    paths: std.StringHashMapUnmanaged(void) = .empty,

    fn add(tf: *TurnFilesTracker, a: A, rec: journal.TurnFiles) !void {
        tf.seen_any = true;
        switch (rec.state) {
            .ok => {
                if (rec.truncated) {
                    tf.partial = true;
                } else {
                    for (rec.files) |f| {
                        try tf.paths.put(a, f.path, {});
                    }
                }
            },
            .unavailable, .not_git => tf.unavailable = true,
        }
    }

    fn finish(tf: *const TurnFilesTracker) ep.TurnFilesCoverage.Measurement {
        if (!tf.seen_any) return .{ .state = .missing, .changed_files_count = null };
        if (tf.unavailable) return .{ .state = .unavailable, .changed_files_count = null };
        if (tf.partial) return .{ .state = .partial, .changed_files_count = null };
        return .{
            .state = .complete,
            .changed_files_count = std.math.cast(u32, tf.paths.count()) orelse std.math.maxInt(u32),
        };
    }
};

const RawResponse = struct {
    node_id: u64,
    batch_chain: [hash_len]u8,
    ts_ms: i64,
    mt: m.ModelTurn,
    inherited: bool,
};

const PendingHandover = struct {
    node_id: u64,
    task_id: []const u8,
    inherited: bool,
};

const RawIntervention = struct {
    node_id: u64,
    batch_chain: [hash_len]u8,
    inherited: bool,
};

const OpenEpisode = struct {
    start_node: u64,
    end_node: u64,
    start_ts_ms: i64,
    end_ts_ms: i64,
    initial_origin: ep.EpisodeOrigin,
    all_inherited: bool,
    any_inherited: bool,
    human_interventions: u64 = 0,
    interventions: std.ArrayList(RawIntervention) = .empty,
    node_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    origin_ids: std.AutoHashMapUnmanaged(u64, void) = .empty,
    spawned_tasks: std.StringHashMapUnmanaged(void) = .empty,
    bg_seen: std.StringHashMapUnmanaged(void) = .empty,
    raw_responses: std.ArrayList(RawResponse) = .empty,
    model_tools: std.ArrayList(m.ToolExec) = .empty,
    friction: ep.NodeFrictionFacts = .{},
    tf_tracker: TurnFilesTracker = .{},

    fn init(a: A, node: *const m.EventNode, origin: ep.EpisodeOrigin, inherited: bool) !OpenEpisode {
        const nid = @backingInt(node.id);
        var oe: OpenEpisode = .{
            .start_node = nid,
            .end_node = nid,
            .start_ts_ms = node.ts_ms,
            .end_ts_ms = node.ts_ms,
            .initial_origin = origin,
            .all_inherited = inherited,
            .any_inherited = inherited,
        };
        try oe.node_ids.put(a, nid, {});
        try oe.origin_ids.put(a, nid, {});
        return oe;
    }

    fn extend(oe: *OpenEpisode, a: A, node: *const m.EventNode, inherited: bool) !void {
        const nid = @backingInt(node.id);
        oe.end_node = nid;
        if (node.ts_ms != 0) oe.end_ts_ms = node.ts_ms;
        oe.all_inherited = oe.all_inherited and inherited;
        oe.any_inherited = oe.any_inherited or inherited;
        try oe.node_ids.put(a, nid, {});
        try oe.origin_ids.put(a, nid, {});
    }

    fn recordSpawnedTask(oe: *OpenEpisode, a: A, task_id: []const u8) !void {
        const gop = try oe.spawned_tasks.getOrPut(a, task_id);
        if (!gop.found_existing) oe.friction.background_spawned +|= 1;
    }

    fn recordBg(oe: *OpenEpisode, a: A, bg: m.BackgroundResult) !void {
        const gop = try oe.bg_seen.getOrPut(a, bg.id);
        if (gop.found_existing) return;
        try oe.recordSpawnedTask(a, bg.id);
        oe.friction.recordBackgroundResult(bg);
    }
};

const RangeKey = struct { start: u64, end: u64 };

const BuiltEpisode = struct {
    episode: ep.Episode,
    own_human_interventions: u64 = 0,
    node_ids: std.AutoHashMapUnmanaged(u64, void),
    origin_ids: std.AutoHashMapUnmanaged(u64, void),
    spawned_tasks: std.StringHashMapUnmanaged(void),
    bg_seen: std.StringHashMapUnmanaged(void),
    model_tools: []const m.ToolExec,
    feedback: std.ArrayList(uf.FoldedEntry) = .empty,

    fn recordBg(be: *BuiltEpisode, a: A, bg: m.BackgroundResult) !void {
        const gop = try be.bg_seen.getOrPut(a, bg.id);
        if (gop.found_existing) return;
        const sgop = try be.spawned_tasks.getOrPut(a, bg.id);
        if (!sgop.found_existing) be.episode.friction.background_spawned +|= 1;
        be.episode.friction.recordBackgroundResult(bg);
    }
};

const PathEpRef = struct {
    ep_idx: ?usize, // null for wholly inherited fork episodes
    origin_ids: std.AutoHashMapUnmanaged(u64, void),
};

const MinedEpisode = struct {
    episode: ep.Episode,
    own_human_interventions: u64 = 0,
};

const SessionMineResult = struct {
    project_key: []const u8,
    sid: []const u8,
    mtime_ns: i96,
    valid_session: bool = true,
    episodes: []MinedEpisode,
    corrupt_lines: usize,
    unpublished_batches: usize,
    deduped_fork_episodes: usize,
    ambiguous_nodes: usize,
};

fn isPromptStart(node: *const m.EventNode) bool {
    return node.kind == .user_message and
        node.kind.user_message.source == .prompt and
        node.kind.user_message.shell == null;
}

fn isPureShellBatch(nodes: []const *const m.EventNode) bool {
    if (nodes.len == 0) return false;
    for (nodes) |n| {
        if (n.kind != .user_message or n.kind.user_message.shell == null) return false;
    }
    return true;
}

fn batchHasPromptStart(nodes: []const *const m.EventNode) bool {
    for (nodes) |n| {
        if (isPromptStart(n)) return true;
    }
    return false;
}

fn batchHasTaskId(nodes: []const *const m.EventNode, task_id: []const u8) bool {
    for (nodes) |n| {
        if (n.kind == .tool_exec) {
            if (n.kind.tool_exec.task_id) |tid| {
                if (mem.eql(u8, tid, task_id)) return true;
            }
        }
    }
    return false;
}

fn closeOpenEpisode(
    tmp: A,
    project_key: []const u8,
    sid: []const u8,
    open: *OpenEpisode,
    boundary: ep.Boundary,
    origin: ep.EpisodeOrigin,
    stop_reason: ?m.StopReason,
    cutoff: ?ep.Cutoff,
    on_selected: *const std.AutoHashMapUnmanaged(u64, void),
    handoffs: []const RetainedHandoff,
    emitted_ranges: *std.AutoHashMapUnmanaged(RangeKey, usize),
    skipped_inherited_ranges: *std.AutoHashMapUnmanaged(RangeKey, void),
    inherited_origin_nodes: *std.AutoHashMapUnmanaged(u64, void),
    session_seen_response_chains: *std.StringHashMapUnmanaged(void),
    session_seen_interventions: *std.AutoHashMapUnmanaged(ResponseDedupKey, void),
    built_eps: *std.ArrayList(BuiltEpisode),
    path_episodes: *std.ArrayList(PathEpRef),
    deduped_fork_episodes: *usize,
) !void {
    const rkey: RangeKey = .{ .start = open.start_node, .end = open.end_node };

    if (open.all_inherited) {
        var oit = open.origin_ids.keyIterator();
        while (oit.next()) |k| try inherited_origin_nodes.put(tmp, k.*, {});
        try path_episodes.append(tmp, .{ .ep_idx = null, .origin_ids = open.origin_ids });
        const sgop = try skipped_inherited_ranges.getOrPut(tmp, rkey);
        if (!sgop.found_existing) deduped_fork_episodes.* += 1;
        return;
    }

    if (emitted_ranges.get(rkey)) |existing_idx| {
        try path_episodes.append(tmp, .{ .ep_idx = existing_idx, .origin_ids = built_eps.items[existing_idx].origin_ids });
        return;
    }

    // Build per-response records, marking mid-episode shared prefixes within this session.
    const responses = try tmp.alloc(ep.ResponseRecord, open.raw_responses.items.len);
    for (open.raw_responses.items, responses) |rr, *dst| {
        const shared_prefix = !rr.inherited and session_seen_response_chains.contains(&rr.batch_chain);
        dst.* = ep.ResponseRecord.fromModelTurn(rr.node_id, rr.batch_chain, rr.ts_ms, rr.mt, rr.inherited, shared_prefix);
        if (!session_seen_response_chains.contains(&rr.batch_chain)) {
            const owned = try tmp.dupe(u8, &rr.batch_chain);
            try session_seen_response_chains.put(tmp, owned, {});
        }
    }

    var friction = open.friction;
    const tf_meas = open.tf_tracker.finish();
    friction.turn_files_state = tf_meas.state;
    friction.changed_files_count = tf_meas.changed_files_count;

    if (stop_reason == .stream_dropped_after_tool) {
        friction.stream_dropped_after_tool = true;
    }

    // Apply retained handoff/*.json host reports matching this episode.
    for (handoffs) |h| {
        const head_match = h.head == open.end_node or
            (open.node_ids.contains(h.head) and (h.start_head == null or h.start_head.? <= open.start_node));
        if (!head_match) continue;
        if (h.stop_reason == .stream_dropped_after_tool) friction.stream_dropped_after_tool = true;
        if (h.effects_unknown) friction.effects_unknown_reported = true;
    }

    // Deduplicate human interventions across mid-episode shared prefixes and forks for aggregates.
    var own_interventions: u64 = 0;
    for (open.interventions.items) |iv| {
        if (iv.inherited) continue;
        const dkey: ResponseDedupKey = .{ .chain = iv.batch_chain, .node_id = iv.node_id };
        if (!(try session_seen_interventions.getOrPut(tmp, dkey)).found_existing) {
            own_interventions +|= 1;
        }
    }

    const cfg = ep.summarizeResponses(responses);
    const wall_ms: ?u64 = if ((open.start_ts_ms != 0 or open.end_ts_ms != 0) and open.end_ts_ms >= open.start_ts_ms)
        @intCast(open.end_ts_ms - open.start_ts_ms)
    else
        null;
    const cost = ep.EpisodeCost.fromResponses(responses, open.human_interventions, wall_ms);
    const off_lineage = !on_selected.contains(open.end_node);

    const new_idx = built_eps.items.len;
    try built_eps.append(tmp, .{
        .episode = .{
            .id = .{
                .project_key = project_key,
                .session_id = sid,
                .start_node = open.start_node,
                .end_node = open.end_node,
                .cutoff = cutoff,
            },
            .boundary = boundary,
            .origin = origin,
            .run_purpose = cfg.run_purpose,
            .mixed_run_purpose = cfg.mixed_run_purpose,
            .stop_reason = stop_reason,
            .mixed_models = cfg.mixed_models,
            .mixed_efforts = cfg.mixed_efforts,
            .mixed_prompts = cfg.mixed_prompts,
            .route_key = cfg.route_key,
            .model = cfg.model,
            .effort = cfg.effort,
            .start_ts_ms = open.start_ts_ms,
            .end_ts_ms = open.end_ts_ms,
            .inherited_prefix = open.any_inherited,
            .responses = responses,
            .outcome = .{},
            .friction = friction,
            .derived = .{ .off_lineage = off_lineage },
            .cost = cost,
        },
        .own_human_interventions = own_interventions,
        .node_ids = open.node_ids,
        .origin_ids = open.origin_ids,
        .spawned_tasks = open.spawned_tasks,
        .bg_seen = open.bg_seen,
        .model_tools = open.model_tools.items,
    });
    try emitted_ranges.put(tmp, rkey, new_idx);
    try path_episodes.append(tmp, .{ .ep_idx = new_idx, .origin_ids = built_eps.items[new_idx].origin_ids });
}

fn mineSession(
    tmp: A,
    io: Io,
    sessions_dir: Io.Dir,
    cand: SessionCandidate,
    params: ep.SignalParams,
    since_ms: ?i64,
    bound_feedback: []const fb.EntryView,
    seen_batch_chains: *std.StringHashMapUnmanaged(void),
    redactor: *fb.Redactor,
    env: ?*const std.process.Environ.Map,
) !?SessionMineResult {
    const sdir = try openSessionDir(io, sessions_dir, cand.project_key, cand.sid) orelse return null;
    defer sdir.close(io);

    const loaded = try loadValidTree(tmp, io, sdir, cand.project_key, seen_batch_chains, redactor, env);
    const tree = switch (loaded) {
        .ok => |v| v,
        .corrupt => |c| return .{
            .project_key = cand.project_key,
            .sid = cand.sid,
            .mtime_ns = cand.mtime_ns,
            .valid_session = false,
            .episodes = &.{},
            .corrupt_lines = c.corrupt,
            .unpublished_batches = c.unpublished,
            .deduped_fork_episodes = 0,
            .ambiguous_nodes = 0,
        },
        .unstarted => return null,
    };

    // Mark selected lineage (`meta.head` and all ancestors).
    var on_selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
    {
        var cur: ?u64 = @backingInt(tree.meta.head);
        while (cur) |id| {
            const entry = tree.nodes.get(id) orelse break;
            try on_selected.put(tmp, id, {});
            const pid = entry.node.parent_id orelse break;
            if (@backingInt(pid) >= id) break;
            cur = @backingInt(pid);
        }
    }

    // Collect tips = { meta.head } U { all verified published tree leaves }, with meta.head first.
    var tips: std.ArrayList(u64) = .empty;
    const head_id = @backingInt(tree.meta.head);
    if (tree.nodes.contains(head_id)) {
        try tips.append(tmp, head_id);
    }
    var extra_leaves: std.ArrayList(u64) = .empty;
    {
        var nit = tree.nodes.iterator();
        while (nit.next()) |kv| {
            const nid = kv.key_ptr.*;
            if (!kv.value_ptr.has_children and nid != head_id) {
                try extra_leaves.append(tmp, nid);
            }
        }
    }
    mem.sort(u64, extra_leaves.items, {}, struct {
        fn less(_: void, x: u64, y: u64) bool {
            return x < y;
        }
    }.less);
    try tips.appendSlice(tmp, extra_leaves.items);

    const handoffs = try readHandoffReports(tmp, io, sdir, cand.sid);

    var emitted_ranges: std.AutoHashMapUnmanaged(RangeKey, usize) = .empty;
    var skipped_inherited_ranges: std.AutoHashMapUnmanaged(RangeKey, void) = .empty;
    var inherited_origin_nodes: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var session_seen_response_chains: std.StringHashMapUnmanaged(void) = .empty;
    var session_seen_interventions: std.AutoHashMapUnmanaged(ResponseDedupKey, void) = .empty;
    var counted_ambiguous_bg: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var built_eps: std.ArrayList(BuiltEpisode) = .empty;
    var deduped_fork_episodes: usize = 0;
    var ambiguous_nodes: usize = 0;

    for (tips.items) |tip_id| {
        try io.checkCancel();
        var path_entries: std.ArrayList(NodeEntry) = .empty;
        var cur: ?u64 = tip_id;
        while (cur) |id| {
            const entry = tree.nodes.get(id) orelse break;
            try path_entries.append(tmp, entry);
            const pid = entry.node.parent_id orelse break;
            if (@backingInt(pid) >= id) break;
            cur = @backingInt(pid);
        }
        mem.reverse(NodeEntry, path_entries.items);
        if (path_entries.items.len == 0) continue;

        var path_episodes: std.ArrayList(PathEpRef) = .empty;
        var open: ?OpenEpisode = null;
        var pending_handovers: std.ArrayList(PendingHandover) = .empty;

        var idx: usize = 0;
        while (idx < path_entries.items.len) {
            const b_idx = path_entries.items[idx].batch_idx;
            const vb = &tree.batches[b_idx];
            var batch_nodes: std.ArrayList(*const m.EventNode) = .empty;
            while (idx < path_entries.items.len and path_entries.items[idx].batch_idx == b_idx) : (idx += 1) {
                try batch_nodes.append(tmp, path_entries.items[idx].node);
            }
            const pnodes = batch_nodes.items;
            if (pnodes.len == 0) continue;

            if (pnodes[0].kind == .session_init) continue;

            if (pnodes[0].kind == .background_result) {
                for (pnodes) |n| {
                    const bg = n.kind.background_result;
                    const origin_id = @backingInt(bg.origin_head);
                    if (open) |*oe| {
                        if (oe.origin_ids.contains(origin_id)) {
                            try oe.recordBg(tmp, bg);
                            continue;
                        }
                    }
                    var matched = false;
                    var pi = path_episodes.items.len;
                    while (pi > 0) {
                        pi -= 1;
                        const pref = path_episodes.items[pi];
                        if (pref.origin_ids.contains(origin_id)) {
                            if (pref.ep_idx) |eidx| {
                                try built_eps.items[eidx].recordBg(tmp, bg);
                            }
                            matched = true;
                            break;
                        }
                    }
                    if (!matched and !vb.inherited and !inherited_origin_nodes.contains(origin_id)) {
                        const agop = try counted_ambiguous_bg.getOrPut(tmp, @backingInt(n.id));
                        if (!agop.found_existing) ambiguous_nodes += 1;
                    }
                }
                continue;
            }

            if (pnodes[0].kind == .bash_handover) {
                const h = pnodes[0].kind.bash_handover;
                if (open) |*oe| {
                    try oe.extend(tmp, pnodes[0], vb.inherited);
                    try oe.recordSpawnedTask(tmp, h.task_id);
                } else {
                    try pending_handovers.append(tmp, .{
                        .node_id = @backingInt(pnodes[0].id),
                        .task_id = h.task_id,
                        .inherited = vb.inherited,
                    });
                }
                continue;
            }

            if (isPureShellBatch(pnodes)) {
                // Standalone `!` receipts never start tasks or leak into prior open episodes.
                continue;
            }

            // If this batch introduces a new prompt (even after leading `!` receipts, see turn.zig:547-555),
            // close any prior open episode BEFORE this batch as `inferred`.
            if (batchHasPromptStart(pnodes)) {
                if (open) |*oe| {
                    try closeOpenEpisode(
                        tmp,
                        cand.project_key,
                        cand.sid,
                        oe,
                        .inferred,
                        oe.initial_origin,
                        null,
                        null,
                        &on_selected,
                        handoffs,
                        &emitted_ranges,
                        &skipped_inherited_ranges,
                        &inherited_origin_nodes,
                        &session_seen_response_chains,
                        &session_seen_interventions,
                        &built_eps,
                        &path_episodes,
                        &deduped_fork_episodes,
                    );
                    open = null;
                }
            }

            var attached_handovers = false;
            for (pnodes) |n| {
                switch (n.kind) {
                    .user_message => |msg| {
                        if (msg.shell != null) continue;
                        if (msg.source == .prompt) {
                            if (open) |*oe| {
                                try closeOpenEpisode(
                                    tmp,
                                    cand.project_key,
                                    cand.sid,
                                    oe,
                                    .inferred,
                                    oe.initial_origin,
                                    null,
                                    null,
                                    &on_selected,
                                    handoffs,
                                    &emitted_ranges,
                                    &skipped_inherited_ranges,
                                    &inherited_origin_nodes,
                                    &session_seen_response_chains,
                                    &session_seen_interventions,
                                    &built_eps,
                                    &path_episodes,
                                    &deduped_fork_episodes,
                                );
                            }
                            open = try OpenEpisode.init(tmp, n, .human, vb.inherited);
                            open.?.human_interventions +|= 1;
                            try open.?.interventions.append(tmp, .{ .node_id = @backingInt(n.id), .batch_chain = vb.chain_hex, .inherited = vb.inherited });
                            if (!attached_handovers and pending_handovers.items.len != 0) {
                                for (pending_handovers.items) |ph| {
                                    if (batchHasTaskId(pnodes, ph.task_id)) {
                                        try open.?.origin_ids.put(tmp, ph.node_id, {});
                                        try open.?.recordSpawnedTask(tmp, ph.task_id);
                                        open.?.all_inherited = open.?.all_inherited and ph.inherited;
                                        open.?.any_inherited = open.?.any_inherited or ph.inherited;
                                    }
                                }
                                attached_handovers = true;
                            }
                        } else {
                            if (open == null) {
                                open = try OpenEpisode.init(tmp, n, .unknown, vb.inherited);
                            } else {
                                try open.?.extend(tmp, n, vb.inherited);
                            }
                            open.?.friction.steer_messages +|= 1;
                            open.?.human_interventions +|= 1;
                            try open.?.interventions.append(tmp, .{ .node_id = @backingInt(n.id), .batch_chain = vb.chain_hex, .inherited = vb.inherited });
                        }
                    },
                    .context_edit => {
                        if (open == null) {
                            open = try OpenEpisode.init(tmp, n, .unknown, vb.inherited);
                        } else {
                            try open.?.extend(tmp, n, vb.inherited);
                        }
                        open.?.friction.context_edits +|= 1;
                    },
                    .model_turn => |mt| {
                        if (open == null) {
                            open = try OpenEpisode.init(tmp, n, .unknown, vb.inherited);
                            if (!attached_handovers and pending_handovers.items.len != 0) {
                                for (pending_handovers.items) |ph| {
                                    if (batchHasTaskId(pnodes, ph.task_id)) {
                                        try open.?.origin_ids.put(tmp, ph.node_id, {});
                                        try open.?.recordSpawnedTask(tmp, ph.task_id);
                                        open.?.all_inherited = open.?.all_inherited and ph.inherited;
                                        open.?.any_inherited = open.?.any_inherited or ph.inherited;
                                    }
                                }
                                attached_handovers = true;
                            }
                        } else {
                            try open.?.extend(tmp, n, vb.inherited);
                        }
                        try open.?.raw_responses.append(tmp, .{
                            .node_id = @backingInt(n.id),
                            .batch_chain = vb.chain_hex,
                            .ts_ms = n.ts_ms,
                            .mt = mt,
                            .inherited = vb.inherited,
                        });
                        switch (mt.status) {
                            .completed => {},
                            .interrupted => open.?.friction.interrupted_turns +|= 1,
                            .incomplete => open.?.friction.incomplete_turns +|= 1,
                        }
                    },
                    .tool_exec => |tool| {
                        if (open == null) {
                            open = try OpenEpisode.init(tmp, n, .unknown, vb.inherited);
                        } else {
                            try open.?.extend(tmp, n, vb.inherited);
                        }
                        open.?.friction.recordToolExec(tool);
                        try open.?.model_tools.append(tmp, tool);
                        if (tool.task_id) |tid| try open.?.recordSpawnedTask(tmp, tid);
                    },
                    .session_init, .bash_handover, .background_result => {},
                }
            }
            pending_handovers.clearRetainingCapacity();

            const reached_batch_end = pnodes[pnodes.len - 1].id == vb.nodes[vb.nodes.len - 1].id;
            if (open != null and reached_batch_end) {
                if (vb.turn_files) |tf| {
                    try open.?.tf_tracker.add(tmp, tf);
                }
                if (vb.turn_end) |te| {
                    try closeOpenEpisode(
                        tmp,
                        cand.project_key,
                        cand.sid,
                        &open.?,
                        .recorded,
                        ep.EpisodeOrigin.fromTurnOrigin(te.origin),
                        te.stop_reason,
                        null,
                        &on_selected,
                        handoffs,
                        &emitted_ranges,
                        &skipped_inherited_ranges,
                        &inherited_origin_nodes,
                        &session_seen_response_chains,
                        &session_seen_interventions,
                        &built_eps,
                        &path_episodes,
                        &deduped_fork_episodes,
                    );
                    open = null;
                }
            }
        }

        if (open) |*oe| {
            const tip_node = path_entries.items[path_entries.items.len - 1].node;
            try closeOpenEpisode(
                tmp,
                cand.project_key,
                cand.sid,
                oe,
                .open,
                oe.initial_origin,
                null,
                .{ .head = @backingInt(tip_node.id), .ts_ms = tip_node.ts_ms },
                &on_selected,
                handoffs,
                &emitted_ranges,
                &skipped_inherited_ranges,
                &inherited_origin_nodes,
                &session_seen_response_chains,
                &session_seen_interventions,
                &built_eps,
                &path_episodes,
                &deduped_fork_episodes,
            );
        }
    }

    // Populate `seen_batch_chains` with every valid published batch from this session
    // so downstream forks deduplicate all copied prefixes.
    for (tree.batches) |b| {
        if (!seen_batch_chains.contains(&b.chain_hex)) {
            const owned = try tmp.dupe(u8, &b.chain_hex);
            try seen_batch_chains.put(tmp, owned, {});
        }
    }

    // Match bound explicit feedback to reconstructed episodes of this session.
    for (bound_feedback) |ev| {
        const tgt = ev.folded.target;
        var matched_idx: ?usize = null;
        switch (tgt.type) {
            .episode => {
                if (tgt.start_node != null and tgt.end_node != null) {
                    const s_id = tgt.start_node.?;
                    const e_id = tgt.end_node.?;
                    // Prefer exact (start_node, end_node) match first.
                    for (built_eps.items, 0..) |*be, i| {
                        if (be.episode.id.start_node == s_id and be.episode.id.end_node == e_id) {
                            matched_idx = i;
                            break;
                        }
                    }
                    // Fall back to mid-turn Phase 1 target where end_node lies inside the full episode.
                    if (matched_idx == null) {
                        for (built_eps.items, 0..) |*be, i| {
                            if (be.episode.id.start_node == s_id and be.node_ids.contains(e_id)) {
                                matched_idx = i;
                                break;
                            }
                        }
                    }
                } else if (tgt.start_node) |s_id| {
                    for (built_eps.items, 0..) |*be, i| {
                        if (be.episode.id.start_node == s_id) {
                            matched_idx = i;
                            break;
                        }
                    }
                } else if (tgt.node_id) |nid| {
                    for (built_eps.items, 0..) |*be, i| {
                        if (be.node_ids.contains(nid)) {
                            matched_idx = i;
                            break;
                        }
                    }
                }
            },
            .model_turn, .tool_call => {
                if (tgt.node_id) |nid| {
                    for (built_eps.items, 0..) |*be, i| {
                        if (be.node_ids.contains(nid)) {
                            matched_idx = i;
                            break;
                        }
                    }
                }
            },
            .session, .host => {},
        }
        if (matched_idx) |i| {
            var folded = ev.folded;
            folded.binding = .bound;
            try built_eps.items[i].feedback.append(tmp, folded);
        }
    }

    // Finalize outcome & derived signals (derived runs AFTER background results and feedback!).
    var final_eps: std.ArrayList(MinedEpisode) = .empty;
    for (built_eps.items) |*be| {
        if (since_ms) |since| {
            if (be.episode.end_ts_ms < since and be.episode.start_ts_ms < since) continue;
        }
        be.episode.outcome = try ep.foldEpisodeOutcome(tmp, be.feedback.items);
        be.episode.derived = try ep.deriveSignals(tmp, .{
            .boundary = be.episode.boundary,
            .origin = be.episode.origin,
            .stop_reason = be.episode.stop_reason,
            .off_lineage = be.episode.derived.off_lineage,
            .model_tools = be.model_tools,
            .friction = be.episode.friction,
            .outcome = be.episode.outcome,
            .cost = be.episode.cost,
            .params = params,
        });
        try final_eps.append(tmp, .{
            .episode = be.episode,
            .own_human_interventions = be.own_human_interventions,
        });
    }

    return .{
        .project_key = cand.project_key,
        .sid = cand.sid,
        .mtime_ns = cand.mtime_ns,
        .valid_session = true,
        .episodes = final_eps.items,
        .corrupt_lines = tree.corrupt_lines,
        .unpublished_batches = tree.unpublished_batches,
        .deduped_fork_episodes = deduped_fork_episodes,
        .ambiguous_nodes = ambiguous_nodes,
    };
}

// ---------------------------------------------------------------------------
// Route cache, model filtering, redaction & deep-duping into caller's arena
// ---------------------------------------------------------------------------

const RouteCache = struct {
    a: A,
    io: Io,
    data_root: Io.Dir,
    map: std.StringHashMapUnmanaged(?uf.RouteDescriptor) = .empty,

    fn get(rc: *RouteCache, route_key: []const u8) !?uf.RouteDescriptor {
        if (!fb.validRouteKey(route_key)) return null;
        if (rc.map.get(route_key)) |hit| return hit;
        const desc = fb.readRoute(rc.a, rc.io, rc.data_root, route_key) catch |err| switch (err) {
            error.InvalidRouteDescriptor, error.UnsupportedSchemaVersion => null,
            else => return err,
        };
        try rc.map.put(rc.a, try rc.a.dupe(u8, route_key), desc);
        return desc;
    }
};

fn matchesModelFilter(
    filter: []const u8,
    model: ?[]const u8,
    route_key: ?[]const u8,
    route: ?uf.RouteDescriptor,
) bool {
    if (route_key) |rk| {
        if (fb.validRouteKey(filter) and mem.eql(u8, rk, filter)) return true;
    }
    if (model) |mv| {
        if (mem.eql(u8, mv, filter)) return true;
    }
    if (route) |rt| {
        if (mem.eql(u8, rt.wire_model, filter)) return true;
    }
    return false;
}

fn redactEpisode(r: *const fb.Redactor, a: A, src: ep.Episode) !ep.Episode {
    var out = src;
    out.model = try r.redactOpt(a, src.model);
    if (src.responses.len != 0) {
        const resps = try a.alloc(ep.ResponseRecord, src.responses.len);
        for (src.responses, resps) |rr, *dst| {
            var copy = rr;
            copy.model = try r.redactText(a, rr.model);
            copy.provider = try r.redactOpt(a, rr.provider);
            copy.served_model = try r.redactOpt(a, rr.served_model);
            copy.system_fingerprint = try r.redactOpt(a, rr.system_fingerprint);
            dst.* = copy;
        }
        out.responses = resps;
    }
    return out;
}

fn dupeOptStr(a: A, s: ?[]const u8) !?[]const u8 {
    return if (s) |v| try a.dupe(u8, v) else null;
}

fn dupeEpisode(a: A, src: ep.Episode) !ep.Episode {
    const resps = try a.alloc(ep.ResponseRecord, src.responses.len);
    for (src.responses, resps) |r, *dst| {
        dst.* = .{
            .node_id = r.node_id,
            .batch_chain = r.batch_chain,
            .ts_ms = r.ts_ms,
            .model = try a.dupe(u8, r.model),
            .provider = try dupeOptStr(a, r.provider),
            .effort = r.effort,
            .status = r.status,
            .route_key = try dupeOptStr(a, r.route_key),
            .effective_prompt_hash = try dupeOptStr(a, r.effective_prompt_hash),
            .run_purpose = r.run_purpose,
            .served_model = try dupeOptStr(a, r.served_model),
            .system_fingerprint = try dupeOptStr(a, r.system_fingerprint),
            .input_tokens = r.input_tokens,
            .cached_tokens = r.cached_tokens,
            .output_tokens = r.output_tokens,
            .cost_microusd = r.cost_microusd,
            .cost_estimated = r.cost_estimated,
            .elapsed_s = r.elapsed_s,
            .tool_calls_count = r.tool_calls_count,
            .inherited_from_fork = r.inherited_from_fork,
            .shared_prefix = r.shared_prefix,
        };
    }

    const evs = try a.alloc(ep.AcceptanceEvidence, src.outcome.acceptance_evidence.len);
    for (src.outcome.acceptance_evidence, evs) |ev, *dst| {
        dst.* = .{
            .fb_id = try a.dupe(u8, ev.fb_id),
            .source = ev.source,
            .value = ev.value,
            .ts_ms = ev.ts_ms,
        };
    }

    const fb_ids = try a.alloc([]const u8, src.outcome.feedback_ids.len);
    for (src.outcome.feedback_ids, fb_ids) |id, *dst| dst.* = try a.dupe(u8, id);

    return .{
        .id = .{
            .project_key = try a.dupe(u8, src.id.project_key),
            .session_id = try a.dupe(u8, src.id.session_id),
            .start_node = src.id.start_node,
            .end_node = src.id.end_node,
            .cutoff = src.id.cutoff,
        },
        .boundary = src.boundary,
        .origin = src.origin,
        .run_purpose = src.run_purpose,
        .mixed_run_purpose = src.mixed_run_purpose,
        .stop_reason = src.stop_reason,
        .mixed_models = src.mixed_models,
        .mixed_efforts = src.mixed_efforts,
        .mixed_prompts = src.mixed_prompts,
        .route_key = try dupeOptStr(a, src.route_key),
        .model = try dupeOptStr(a, src.model),
        .effort = src.effort,
        .start_ts_ms = src.start_ts_ms,
        .end_ts_ms = src.end_ts_ms,
        .inherited_prefix = src.inherited_prefix,
        .responses = resps,
        .outcome = .{
            .verification = src.outcome.verification,
            .acceptance = src.outcome.acceptance,
            .acceptance_evidence = evs,
            .ratings = src.outcome.ratings,
            .feedback_ids = fb_ids,
        },
        .friction = src.friction,
        .derived = src.derived,
        .cost = src.cost,
    };
}

fn dupeDriftSummary(a: A, d: ep.DriftSummary) !ep.DriftSummary {
    const distinct = try a.alloc(ep.FingerprintCount, d.distinct_fingerprints.len);
    for (d.distinct_fingerprints, distinct) |fc, *dst| {
        dst.* = .{
            .fingerprint = try a.dupe(u8, fc.fingerprint),
            .count = fc.count,
            .first_ts_ms = fc.first_ts_ms,
            .last_ts_ms = fc.last_ts_ms,
        };
    }
    const transitions = try a.alloc(ep.FingerprintTransition, d.transitions.len);
    for (d.transitions, transitions) |tr, *dst| {
        dst.* = .{
            .from = try a.dupe(u8, tr.from),
            .to = try a.dupe(u8, tr.to),
            .ts_ms = tr.ts_ms,
        };
    }
    return .{
        .route_key = try a.dupe(u8, d.route_key),
        .total_responses = d.total_responses,
        .observed_fingerprint_count = d.observed_fingerprint_count,
        .missing_fingerprint_count = d.missing_fingerprint_count,
        .distinct_fingerprints = distinct,
        .transitions = transitions,
        .oscillation_detected = d.oscillation_detected,
        .drift_hint = d.drift_hint,
        .drift_hint_count = d.drift_hint_count,
        .window_start_ms = d.window_start_ms,
        .window_end_ms = d.window_end_ms,
    };
}

fn dupeStratumRow(a: A, row: StratumRow) !StratumRow {
    return .{
        .route_key = try dupeOptStr(a, row.route_key),
        .model = try dupeOptStr(a, row.model),
        .project_key = try a.dupe(u8, row.project_key),
        .effort = row.effort,
        .run_purpose = row.run_purpose,
        .mixed_models = row.mixed_models,
        .route = if (row.route) |rt| try fb.dupeRouteDescriptor(a, rt) else null,
        .outcome = row.outcome,
        .friction = row.friction,
        .cost = row.cost,
        .drift_hint = row.drift_hint,
    };
}

// ---------------------------------------------------------------------------
// Stratification, aggregation, and topological scan runner
// ---------------------------------------------------------------------------

const WallTracker = struct {
    has_ep: bool = false,
    missing: bool = false,
    sum: u64 = 0,

    fn add(w: *WallTracker, wall_ms: ?u64) void {
        w.has_ep = true;
        if (wall_ms) |ms| {
            w.sum +|= ms;
        } else {
            w.missing = true;
        }
    }

    fn value(w: WallTracker) ?u64 {
        return if (w.has_ep and !w.missing) w.sum else null;
    }
};

const StratumAccum = struct {
    row: StratumRow,
    wall: WallTracker = .{},
};

fn stratumMapKey(
    tmp: A,
    mixed_models: bool,
    route_key: ?[]const u8,
    model: ?[]const u8,
    project_key: []const u8,
    effort: ?m.Effort,
    purpose: ep.EpisodePurpose,
) ![]const u8 {
    const eff_name: []const u8 = if (effort) |e| @tagName(e) else "-";
    if (mixed_models) {
        return std.fmt.allocPrint(tmp, "M\x00{s}\x00{s}\x00{s}", .{ project_key, eff_name, @tagName(purpose) });
    }
    if (route_key) |rk| {
        return std.fmt.allocPrint(tmp, "R\x00{s}\x00{s}\x00{s}\x00{s}", .{ rk, project_key, eff_name, @tagName(purpose) });
    }
    return std.fmt.allocPrint(tmp, "L\x00{s}\x00{s}\x00{s}\x00{s}", .{ model orelse "", project_key, eff_name, @tagName(purpose) });
}

fn getOrPutStratum(
    tmp: A,
    map: *std.StringArrayHashMapUnmanaged(StratumAccum),
    mixed_models: bool,
    route_key: ?[]const u8,
    model: ?[]const u8,
    project_key: []const u8,
    effort: ?m.Effort,
    purpose: ep.EpisodePurpose,
    route: ?uf.RouteDescriptor,
) !*StratumAccum {
    const key = try stratumMapKey(tmp, mixed_models, route_key, model, project_key, effort, purpose);
    const gop = try map.getOrPut(tmp, key);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{
            .row = .{
                .route_key = if (mixed_models) "mixed" else route_key,
                .model = if (mixed_models) "mixed" else model,
                .project_key = project_key,
                .effort = effort,
                .run_purpose = purpose,
                .mixed_models = mixed_models,
                .route = route,
            },
        };
    } else {
        if (gop.value_ptr.row.model == null and model != null and !mixed_models) {
            gop.value_ptr.row.model = model;
        }
        if (gop.value_ptr.row.route == null and route != null) {
            gop.value_ptr.row.route = route;
        }
    }
    return gop.value_ptr;
}

fn purposeOrder(p: ep.EpisodePurpose) u8 {
    return switch (p) {
        .normal => 0,
        .unknown => 1,
        .eval => 2,
        .rsi => 3,
    };
}

fn effortOrder(e: ?m.Effort) u8 {
    return if (e) |v| @backingInt(v) else 255;
}

fn stratumRowLess(_: void, x: StratumRow, y: StratumRow) bool {
    if (purposeOrder(x.run_purpose) != purposeOrder(y.run_purpose)) {
        return purposeOrder(x.run_purpose) < purposeOrder(y.run_purpose);
    }
    if (x.mixed_models != y.mixed_models) return !x.mixed_models;
    if (x.outcome.episodes != y.outcome.episodes) return x.outcome.episodes > y.outcome.episodes;
    if (x.cost.known_cost_microusd != y.cost.known_cost_microusd) return x.cost.known_cost_microusd > y.cost.known_cost_microusd;
    if (!mem.eql(u8, x.project_key, y.project_key)) return mem.lessThan(u8, x.project_key, y.project_key);
    const xm = x.model orelse "";
    const ym = y.model orelse "";
    if (!mem.eql(u8, xm, ym)) return mem.lessThan(u8, xm, ym);
    const xr = x.route_key orelse "";
    const yr = y.route_key orelse "";
    if (!mem.eql(u8, xr, yr)) return mem.lessThan(u8, xr, yr);
    return effortOrder(x.effort) < effortOrder(y.effort);
}

fn episodeOrder(_: void, x: ep.Episode, y: ep.Episode) bool {
    if (x.start_ts_ms != y.start_ts_ms) return x.start_ts_ms < y.start_ts_ms;
    if (!mem.eql(u8, x.id.project_key, y.id.project_key)) return mem.lessThan(u8, x.id.project_key, y.id.project_key);
    if (!mem.eql(u8, x.id.session_id, y.id.session_id)) return mem.lessThan(u8, x.id.session_id, y.id.session_id);
    if (x.id.start_node != y.id.start_node) return x.id.start_node < y.id.start_node;
    return x.id.end_node < y.id.end_node;
}

fn minedEpisodeOrder(_: void, x: MinedEpisode, y: MinedEpisode) bool {
    return episodeOrder({}, x.episode, y.episode);
}

const ResponseDedupKey = struct {
    chain: [hash_len]u8,
    node_id: u64,
};

const MinedCorpus = struct {
    sessions: []SessionMineResult,
    included_segments: usize,
    omitted_segments: usize,
    skipped_corrupt: usize,
    skipped_unpublished: usize,
    exclusions: Exclusions,
};

fn scanCorpus(
    gpa: A,
    tmp: A,
    io: Io,
    data_root: Io.Dir,
    scope: Scope,
    since_ms: ?i64,
    params: ep.SignalParams,
    redactor: *fb.Redactor,
    env: ?*const std.process.Environ.Map,
) !MinedCorpus {
    switch (scope) {
        .stem => |s| if (!fb.validStem(s)) return error.InvalidStem,
        .all => {},
    }

    // 1. Load explicit feedback lock-free for joining and exclusion accounting.
    const fb_res = try fb.query(gpa, tmp, io, data_root, .{
        .scope = scope,
        .since_ms = null,
        .open_only = false,
    });

    var exclusions: Exclusions = .{};
    var bound_by_session: std.StringHashMapUnmanaged(std.ArrayList(fb.EntryView)) = .empty;
    for (fb_res.entries) |ev| {
        const in_window = if (since_ms) |since| ev.folded.feedback.ts_ms >= since else true;
        switch (ev.binding) {
            .unbound => if (in_window) {
                exclusions.unbound_feedback += 1;
            },
            .pending => if (in_window) {
                exclusions.pending_feedback += 1;
            },
            .missing_evidence => if (in_window) {
                exclusions.missing_evidence_feedback += 1;
            },
            .bound => {
                const tgt = ev.folded.target;
                if (tgt.type == .session or tgt.type == .host) {
                    if (in_window) exclusions.non_episode_feedback += 1;
                    continue;
                }
                const sid = tgt.session_id orelse continue;
                const pkey = tgt.project_key orelse (if (fb.validProjectKey(ev.stem)) ev.stem else continue);
                const skey = try std.fmt.allocPrint(tmp, "{s}/{s}", .{ pkey, sid });
                const gop = try bound_by_session.getOrPut(tmp, skey);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(tmp, ev);
            },
        }
    }

    const sessions_dir = data_root.openDir(io, "sessions", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{
            .sessions = &.{},
            .included_segments = 0,
            .omitted_segments = 0,
            .skipped_corrupt = fb_res.skipped_corrupt,
            .skipped_unpublished = 0,
            .exclusions = exclusions,
        },
        else => return err,
    };
    defer sessions_dir.close(io);

    const disc = try discoverSessions(tmp, io, sessions_dir, scope);

    // Build lookup for selected sessions and deterministic topological traversal order.
    var selected_map: std.StringHashMapUnmanaged(usize) = .empty;
    for (disc.selected, 0..) |cand, i| {
        try selected_map.put(tmp, cand.key, i);
    }
    const order = try tmp.dupe(SessionCandidate, disc.selected);
    mem.sort(SessionCandidate, order, {}, SessionCandidate.keyOrder);

    var processed: std.StringHashMapUnmanaged(void) = .empty;
    var seen_batch_chains: std.StringHashMapUnmanaged(void) = .empty;
    var mined_sessions: std.ArrayList(SessionMineResult) = .empty;

    var included_segments: usize = 0;
    var skipped_corrupt: usize = fb_res.skipped_corrupt + disc.skipped_corrupt;
    var skipped_unpublished: usize = 0;

    for (order) |start_cand| {
        try io.checkCancel();
        if (processed.contains(start_cand.key)) continue;

        var chain: std.ArrayList([]const u8) = .empty;
        var in_chain: std.StringHashMapUnmanaged(void) = .empty;
        var cur_key = start_cand.key;
        const cur_proj = start_cand.project_key;
        var cur_sid = start_cand.sid;
        var depth: usize = 0;

        while (!processed.contains(cur_key) and !in_chain.contains(cur_key) and depth < max_ancestor_depth) {
            try in_chain.put(tmp, cur_key, {});
            try chain.append(tmp, cur_key);
            depth += 1;
            const parent_sid = try readForkParent(tmp, io, sessions_dir, cur_proj, cur_sid) orelse break;
            cur_sid = parent_sid;
            cur_key = try std.fmt.allocPrint(tmp, "{s}/{s}", .{ cur_proj, parent_sid });
        }

        // Pop ancestors first (source before fork).
        while (chain.pop()) |path_key| {
            if (processed.contains(path_key)) continue;
            try processed.put(tmp, path_key, {});

            if (selected_map.get(path_key)) |sel_idx| {
                const cand = disc.selected[sel_idx];
                const session_fb: []const fb.EntryView = if (bound_by_session.get(cand.key)) |list| list.items else &.{};
                if (try mineSession(
                    tmp,
                    io,
                    sessions_dir,
                    cand,
                    params,
                    since_ms,
                    session_fb,
                    &seen_batch_chains,
                    redactor,
                    env,
                )) |res| {
                    skipped_corrupt += res.corrupt_lines;
                    skipped_unpublished += res.unpublished_batches;
                    exclusions.deduped_fork_episodes += res.deduped_fork_episodes;
                    exclusions.ambiguous_nodes += res.ambiguous_nodes;
                    if (res.valid_session) {
                        included_segments += 1;
                    }
                    try mined_sessions.append(tmp, res);
                }
            } else {
                // Out-of-window fork ancestor: populate `seen_batch_chains` only.
                const proj, const sid = mem.cutScalar(u8, path_key, '/').?;
                try seedAncestorBatchChains(tmp, io, sessions_dir, proj, sid, &seen_batch_chains);
            }
        }
    }

    return .{
        .sessions = mined_sessions.items,
        .included_segments = included_segments,
        .omitted_segments = disc.omitted_segments,
        .skipped_corrupt = skipped_corrupt,
        .skipped_unpublished = skipped_unpublished,
        .exclusions = exclusions,
    };
}

fn computeRouteDrift(
    tmp: A,
    obs_by_route: *std.StringArrayHashMapUnmanaged(std.ArrayList(ep.DriftObservation)),
) ![]ep.DriftSummary {
    const keys = try tmp.dupe([]const u8, obs_by_route.keys());
    mem.sort([]const u8, keys, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return mem.lessThan(u8, x, y);
        }
    }.less);

    var out: std.ArrayList(ep.DriftSummary) = .empty;
    for (keys) |rk| {
        const list = obs_by_route.get(rk).?;
        const summary = try ep.computeDrift(tmp, rk, list.items);
        try out.append(tmp, summary);
    }
    return out.items;
}

/// Lock-free read-only episode mining, stratified aggregation, and drift analysis.
/// Returned slices and strings live in `arena`; scratch allocations use `gpa`.
pub fn mine(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: MineOptions) !MineReport {
    switch (opts.scope) {
        .stem => |s| if (!fb.validStem(s)) return error.InvalidStem,
        .all => {},
    }

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var redactor: fb.Redactor = .{ .a = tmp };
    try redactor.addSecrets(opts.secrets);

    var corpus = try scanCorpus(gpa, tmp, io, data_root, opts.scope, opts.since_ms, opts.params, &redactor, opts.secrets.env);
    redactor.finalize();

    var routes: RouteCache = .{ .a = tmp, .io = io, .data_root = data_root };

    var all_raw_eps: std.ArrayList(MinedEpisode) = .empty;
    for (corpus.sessions) |sess| {
        for (sess.episodes) |me| try all_raw_eps.append(tmp, me);
    }
    mem.sort(MinedEpisode, all_raw_eps.items, {}, minedEpisodeOrder);

    var everyday: AggregateSummary = .{};
    var everyday_wall: WallTracker = .{};
    var strata_map: std.StringArrayHashMapUnmanaged(StratumAccum) = .empty;
    var excluded_map: std.StringArrayHashMapUnmanaged(StratumAccum) = .empty;
    var drift_obs: std.StringArrayHashMapUnmanaged(std.ArrayList(ep.DriftObservation)) = .empty;
    var seen_agg_resps: std.AutoHashMapUnmanaged(ResponseDedupKey, void) = .empty;
    var seen_legacy_resps: std.AutoHashMapUnmanaged(ResponseDedupKey, void) = .empty;

    var legacy: LegacyCoverage = .{};
    var emitted_eps: std.ArrayList(ep.Episode) = .empty;
    var cov_start: ?i64 = null;
    var cov_end: ?i64 = null;

    for (all_raw_eps.items) |me| {
        const raw_ep = me.episode;
        const own_interventions = me.own_human_interventions;
        const red_ep = try redactEpisode(&redactor, tmp, raw_ep);

        // Pre-resolve episode route descriptor (raw for filtering, redacted for output).
        const ep_raw_route = if (raw_ep.route_key) |rk| try routes.get(rk) else null;
        const ep_red_route = if (ep_raw_route) |rt| try redactor.redactRoute(tmp, rt) else null;

        // Check if this episode (or any of its responses) matches `--model`.
        const ep_matches_model = if (opts.model) |mf|
            (!raw_ep.mixed_models and matchesModelFilter(mf, raw_ep.model, raw_ep.route_key, ep_raw_route))
        else
            true;

        var any_resp_matches_model = false;
        if (opts.model) |mf| {
            for (raw_ep.responses) |r| {
                const rr = if (r.route_key) |rk| try routes.get(rk) else null;
                if (matchesModelFilter(mf, r.model, r.route_key, rr)) {
                    any_resp_matches_model = true;
                    break;
                }
            }
        } else {
            any_resp_matches_model = true;
        }

        const relevant_to_filter = ep_matches_model or any_resp_matches_model;

        // Update coverage timestamps for relevant episodes.
        if (relevant_to_filter) {
            if (raw_ep.start_ts_ms != 0 or raw_ep.end_ts_ms != 0) {
                cov_start = if (cov_start) |cur| @min(cur, raw_ep.start_ts_ms) else raw_ep.start_ts_ms;
                cov_end = if (cov_end) |cur| @max(cur, raw_ep.end_ts_ms) else raw_ep.end_ts_ms;
            }
        }

        // Legacy coverage counters (over relevant non-inherited episodes).
        if (relevant_to_filter) {
            if (raw_ep.boundary != .recorded) legacy.missing_turn_end_episodes += 1;
            if (raw_ep.origin == .unknown) legacy.unknown_origin_episodes += 1;
            if (raw_ep.run_purpose == .unknown) legacy.unknown_run_purpose_episodes += 1;
            if (raw_ep.friction.turn_files_state == .missing) legacy.missing_turn_files_episodes += 1;
            if (raw_ep.friction.turn_files_state == .partial) legacy.partial_turn_files_episodes += 1;
            for (raw_ep.responses) |r| {
                if (r.inherited_from_fork or r.shared_prefix) continue;
                if (opts.model) |mf| {
                    const rr = if (r.route_key) |rk| try routes.get(rk) else null;
                    if (!matchesModelFilter(mf, r.model, r.route_key, rr)) continue;
                }
                const dkey: ResponseDedupKey = .{ .chain = r.batch_chain, .node_id = r.node_id };
                if (!(try seen_legacy_resps.getOrPut(tmp, dkey)).found_existing) {
                    if (r.route_key == null) legacy.missing_route_key_turns += 1;
                }
            }
        }

        // Emit episode in report when it matches the filter (mixed episodes excluded when --model is set).
        if (ep_matches_model) {
            try emitted_eps.append(tmp, red_ep);
        }

        // Classify eval / rsi vs auto / unknown-origin vs everyday / legacy human.
        if (raw_ep.run_purpose.isExcludedFromEveryday()) {
            if (relevant_to_filter) {
                if (raw_ep.run_purpose == .eval) corpus.exclusions.eval_episodes += 1 else corpus.exclusions.rsi_episodes += 1;
                if (raw_ep.origin == .auto) corpus.exclusions.auto_episodes += 1;
            }
            if (ep_matches_model) {
                const st = try getOrPutStratum(
                    tmp,
                    &excluded_map,
                    raw_ep.mixed_models,
                    red_ep.route_key,
                    red_ep.model,
                    red_ep.id.project_key,
                    red_ep.effort,
                    red_ep.run_purpose,
                    ep_red_route,
                );
                st.row.outcome.include(red_ep.outcome);
                st.row.friction.includeEpisode(red_ep);
                st.row.cost.human_interventions +|= own_interventions;
                st.wall.add(red_ep.cost.duration_wall_ms);
            } else if (raw_ep.mixed_models and any_resp_matches_model) {
                corpus.exclusions.mixed_model_episodes_excluded += 1;
            }
            // Attribute per-response spend into excluded_strata without double counting.
            for (raw_ep.responses, red_ep.responses) |r_raw, r_red| {
                if (r_raw.inherited_from_fork or r_raw.shared_prefix) continue;
                const rr_raw = if (r_raw.route_key) |rk| try routes.get(rk) else null;
                if (opts.model) |mf| {
                    if (!matchesModelFilter(mf, r_raw.model, r_raw.route_key, rr_raw)) continue;
                }
                const dkey: ResponseDedupKey = .{ .chain = r_raw.batch_chain, .node_id = r_raw.node_id };
                if ((try seen_agg_resps.getOrPut(tmp, dkey)).found_existing) continue;
                const rr_red = if (rr_raw) |rt| try redactor.redactRoute(tmp, rt) else null;
                const r_purpose = if (r_raw.run_purpose) |rp| ep.EpisodePurpose.fromRunPurpose(rp) else raw_ep.run_purpose;
                const st = try getOrPutStratum(
                    tmp,
                    &excluded_map,
                    false,
                    r_red.route_key,
                    r_red.model,
                    red_ep.id.project_key,
                    r_red.effort,
                    r_purpose,
                    rr_red,
                );
                st.row.cost.includeResponse(r_red);
            }
            continue;
        }

        if (raw_ep.origin == .auto) {
            if (relevant_to_filter) corpus.exclusions.auto_episodes += 1;
            continue;
        }
        if (raw_ep.origin == .unknown) {
            if (relevant_to_filter) corpus.exclusions.unknown_origin_episodes += 1;
            continue;
        }

        // Human episode with run_purpose == .normal (everyday) or .unknown (legacy).
        const is_everyday = raw_ep.isEveryday();

        if (ep_matches_model) {
            const st = try getOrPutStratum(
                tmp,
                &strata_map,
                raw_ep.mixed_models,
                red_ep.route_key,
                red_ep.model,
                red_ep.id.project_key,
                red_ep.effort,
                red_ep.run_purpose,
                ep_red_route,
            );
            st.row.outcome.include(red_ep.outcome);
            st.row.friction.includeEpisode(red_ep);
            st.row.cost.human_interventions +|= own_interventions;
            st.wall.add(red_ep.cost.duration_wall_ms);

            if (is_everyday) {
                everyday.outcome.include(red_ep.outcome);
                everyday.friction.includeEpisode(red_ep);
                everyday.cost.human_interventions +|= own_interventions;
                everyday_wall.add(red_ep.cost.duration_wall_ms);
            }
        } else if (raw_ep.mixed_models and any_resp_matches_model) {
            corpus.exclusions.mixed_model_episodes_excluded += 1;
        }

        // Route per-response spend/tokens/drift to each response's own stratum (deduped by batch_chain).
        for (raw_ep.responses, red_ep.responses) |r_raw, r_red| {
            if (r_raw.inherited_from_fork or r_raw.shared_prefix) continue;
            const rr_raw = if (r_raw.route_key) |rk| try routes.get(rk) else null;
            if (opts.model) |mf| {
                if (!matchesModelFilter(mf, r_raw.model, r_raw.route_key, rr_raw)) continue;
            }
            const dkey: ResponseDedupKey = .{ .chain = r_raw.batch_chain, .node_id = r_raw.node_id };
            if ((try seen_agg_resps.getOrPut(tmp, dkey)).found_existing) continue;

            const rr_red = if (rr_raw) |rt| try redactor.redactRoute(tmp, rt) else null;
            const r_purpose = ep.EpisodePurpose.fromRunPurpose(r_raw.run_purpose);
            const target_map = if (r_purpose.isExcludedFromEveryday()) &excluded_map else &strata_map;
            const st = try getOrPutStratum(
                tmp,
                target_map,
                false,
                r_red.route_key,
                r_red.model,
                red_ep.id.project_key,
                r_red.effort,
                r_purpose,
                rr_red,
            );
            st.row.cost.includeResponse(r_red);

            if (is_everyday) {
                everyday.cost.includeResponse(r_red);
                if (r_red.route_key) |rk| {
                    if (r_raw.run_purpose == .normal) {
                        const dgop = try drift_obs.getOrPut(tmp, rk);
                        if (!dgop.found_existing) dgop.value_ptr.* = .empty;
                        try dgop.value_ptr.append(tmp, ep.DriftObservation.fromResponse(r_red));
                    }
                }
            }
        }
    }

    everyday.cost.duration_wall_ms = everyday_wall.value();

    // Compute per-route drift over deduplicated everyday normal responses.
    const tmp_drift = try computeRouteDrift(tmp, &drift_obs);
    var drift_hint_map: std.StringHashMapUnmanaged(bool) = .empty;
    for (tmp_drift) |d| {
        try drift_hint_map.put(tmp, d.route_key, d.drift_hint);
    }

    // Finalize strata & excluded_strata.
    const tmp_strata = try tmp.alloc(StratumRow, strata_map.count());
    for (strata_map.values(), tmp_strata) |acc, *dst| {
        var row = acc.row;
        row.cost.duration_wall_ms = acc.wall.value();
        if (!row.mixed_models and row.run_purpose == .normal) {
            if (row.route_key) |rk| {
                row.drift_hint = drift_hint_map.get(rk) orelse false;
            }
        }
        dst.* = row;
    }
    mem.sort(StratumRow, tmp_strata, {}, stratumRowLess);

    const tmp_excluded = try tmp.alloc(StratumRow, excluded_map.count());
    for (excluded_map.values(), tmp_excluded) |acc, *dst| {
        var row = acc.row;
        row.cost.duration_wall_ms = acc.wall.value();
        dst.* = row;
    }
    mem.sort(StratumRow, tmp_excluded, {}, stratumRowLess);

    // Copy final report into caller's `arena`.
    const strata_out = try arena.alloc(StratumRow, tmp_strata.len);
    for (tmp_strata, strata_out) |row, *dst| dst.* = try dupeStratumRow(arena, row);

    const excluded_out = try arena.alloc(StratumRow, tmp_excluded.len);
    for (tmp_excluded, excluded_out) |row, *dst| dst.* = try dupeStratumRow(arena, row);

    const drift_out = try arena.alloc(ep.DriftSummary, tmp_drift.len);
    for (tmp_drift, drift_out) |d, *dst| dst.* = try dupeDriftSummary(arena, d);

    const eps_out = try arena.alloc(ep.Episode, emitted_eps.items.len);
    for (emitted_eps.items, eps_out) |e, *dst| dst.* = try dupeEpisode(arena, e);

    const scope_label = switch (opts.scope) {
        .all => "all",
        .stem => |s| try arena.dupe(u8, s),
    };
    const red_filter = if (opts.model) |mf| try arena.dupe(u8, try redactor.redactText(tmp, mf)) else null;

    return .{
        .v = ep.schema_version,
        .signal_algo_version = opts.params.algo_version,
        .params = opts.params,
        .scope = scope_label,
        .model_filter = red_filter,
        .since_ms = opts.since_ms,
        .included_segments = corpus.included_segments,
        .omitted_segments = corpus.omitted_segments,
        .truncated = corpus.omitted_segments > 0,
        .coverage_start_ms = cov_start,
        .coverage_end_ms = cov_end,
        .skipped_corrupt = corpus.skipped_corrupt,
        .skipped_unpublished = corpus.skipped_unpublished,
        .everyday = everyday,
        .strata = strata_out,
        .excluded_strata = excluded_out,
        .exclusions = corpus.exclusions,
        .legacy_coverage = legacy,
        .drift = drift_out,
        .episodes = eps_out,
    };
}

// ---------------------------------------------------------------------------
// Combined Explicit + Implicit Bundle Export (`--include-implicit`)
// ---------------------------------------------------------------------------

const BundleSegment = struct {
    kind: enum(u8) { explicit = 0, implicit_session = 1 },
    sort_key: []const u8,
    seq: ?u64,
    mtime_ns: i96,
    min_ts_ms: i64,
    max_ts_ms: i64,
    jsonl: []const u8,
    explicit_records: []const fb.ExportRecord = &.{},
    episodes: []const ep.Episode = &.{},

    fn recordCount(s: BundleSegment) usize {
        return switch (s.kind) {
            .explicit => s.explicit_records.len,
            .implicit_session => s.episodes.len,
        };
    }

    fn newestFirst(_: void, x: BundleSegment, y: BundleSegment) bool {
        if (x.max_ts_ms != y.max_ts_ms) return x.max_ts_ms > y.max_ts_ms;
        if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
        if (x.mtime_ns != y.mtime_ns) return x.mtime_ns > y.mtime_ns;
        if (!mem.eql(u8, x.sort_key, y.sort_key)) return mem.lessThan(u8, x.sort_key, y.sort_key);
        const xs = x.seq orelse std.math.maxInt(u64);
        const ys = y.seq orelse std.math.maxInt(u64);
        return xs > ys;
    }
};

/// Lock-free combined export merging explicit feedback segments with implicit
/// session episode segments and per-route drift summaries under unified redaction
/// and whole-segment truncation (`<= 200` segments, `<= 1 MiB` JSONL).
pub fn exportBundle(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: BundleExportOptions) !BundleExportResult {
    switch (opts.scope) {
        .stem => |s| if (!fb.validStem(s)) return error.InvalidStem,
        .all => {},
    }

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var redactor: fb.Redactor = .{ .a = tmp };
    try redactor.addSecrets(opts.secrets);

    // 1. Scan implicit sessions first so every session's `key_names` and `private_env`
    // enter `redactor` before explicit segments are rendered.
    const corpus = try scanCorpus(gpa, tmp, io, data_root, opts.scope, opts.since_ms, opts.params, &redactor, opts.secrets.env);

    // 2. Collect explicit segments (augments `redactor` with any extra peeked sessions and finalizes it).
    const explicit = try fb.collectExplicitSegments(tmp, io, data_root, .{
        .scope = opts.scope,
        .since_ms = opts.since_ms,
        .open_only = opts.open_only,
        .secrets = opts.secrets,
    }, &redactor);

    // 3. Build unified candidate segment list (explicit segments + 1 implicit segment per non-empty session).
    var segs: std.ArrayList(BundleSegment) = .empty;
    for (explicit.segments) |es| {
        try segs.append(tmp, .{
            .kind = .explicit,
            .sort_key = es.stem,
            .seq = es.seq,
            .mtime_ns = es.mtime_ns,
            .min_ts_ms = es.min_ts_ms,
            .max_ts_ms = es.max_ts_ms,
            .jsonl = es.jsonl,
            .explicit_records = es.records,
        });
    }

    for (corpus.sessions) |sess| {
        if (sess.episodes.len == 0) continue;
        const red_eps = try tmp.alloc(ep.Episode, sess.episodes.len);
        var buf: Io.Writer.Allocating = .init(tmp);
        var min_ts: i64 = std.math.maxInt(i64);
        var max_ts: i64 = std.math.minInt(i64);

        for (sess.episodes, red_eps) |me, *dst| {
            const red_e = try redactEpisode(&redactor, tmp, me.episode);
            dst.* = red_e;
            const rec: ImplicitEpisodeRecord = .{
                .v = ep.schema_version,
                .type = "episode",
                .signal_algo_version = opts.params.algo_version,
                .episode = red_e,
            };
            try std.json.Stringify.value(rec, .{}, &buf.writer);
            try buf.writer.writeByte('\n');
            min_ts = @min(min_ts, red_e.start_ts_ms);
            max_ts = @max(max_ts, red_e.end_ts_ms);
        }

        const skey = try std.fmt.allocPrint(tmp, "{s}/{s}", .{ sess.project_key, sess.sid });
        try segs.append(tmp, .{
            .kind = .implicit_session,
            .sort_key = skey,
            .seq = null,
            .mtime_ns = sess.mtime_ns,
            .min_ts_ms = min_ts,
            .max_ts_ms = max_ts,
            .jsonl = buf.written(),
            .episodes = red_eps,
        });
    }

    mem.sort(BundleSegment, segs.items, {}, BundleSegment.newestFirst);

    // 4. Whole-segment truncation: newest prefix fitting <= 200 segments and <= 1 MiB JSONL.
    var take: usize = 0;
    var total_bytes: usize = 0;
    var explicit_count: usize = 0;
    var episode_count: usize = 0;
    for (segs.items) |seg| {
        if (take >= max_segments or total_bytes + seg.jsonl.len > max_export_bytes) break;
        take += 1;
        total_bytes += seg.jsonl.len;
        switch (seg.kind) {
            .explicit => explicit_count += seg.explicit_records.len,
            .implicit_session => episode_count += seg.episodes.len,
        }
    }

    const dropped_rendered_segments = segs.items.len - take;
    var omitted_segments = dropped_rendered_segments + corpus.omitted_segments;
    var omitted_records: usize = 0;
    for (segs.items[take..]) |seg| omitted_records += seg.recordCount();
    var truncated = omitted_segments > 0;

    // 5. Compute per-route drift over INCLUDED everyday normal responses (deduped by batch_chain).
    var drift_obs: std.StringArrayHashMapUnmanaged(std.ArrayList(ep.DriftObservation)) = .empty;
    var seen_drift_resps: std.AutoHashMapUnmanaged(ResponseDedupKey, void) = .empty;
    {
        var idx = take;
        while (idx > 0) {
            idx -= 1;
            const seg = segs.items[idx];
            if (seg.kind != .implicit_session) continue;
            for (seg.episodes) |e| {
                if (!e.isEveryday()) continue;
                for (e.responses) |r| {
                    if (r.inherited_from_fork or r.shared_prefix) continue;
                    if (r.run_purpose != .normal) continue;
                    const rk = r.route_key orelse continue;
                    const dkey: ResponseDedupKey = .{ .chain = r.batch_chain, .node_id = r.node_id };
                    if ((try seen_drift_resps.getOrPut(tmp, dkey)).found_existing) continue;
                    const dgop = try drift_obs.getOrPut(tmp, rk);
                    if (!dgop.found_existing) dgop.value_ptr.* = .empty;
                    try dgop.value_ptr.append(tmp, ep.DriftObservation.fromResponse(r));
                }
            }
        }
    }

    const candidate_drift = try computeRouteDrift(tmp, &drift_obs);
    var included_drift: std.ArrayList(ep.DriftSummary) = .empty;
    var drift_jsonl_lines: std.ArrayList([]const u8) = .empty;
    var drift_bytes: usize = 0;

    for (candidate_drift) |d| {
        var line_buf: Io.Writer.Allocating = .init(tmp);
        const rec: DriftSummaryRecord = .{
            .v = ep.schema_version,
            .type = "drift_summary",
            .signal_algo_version = opts.params.algo_version,
            .drift = d,
        };
        try std.json.Stringify.value(rec, .{}, &line_buf.writer);
        try line_buf.writer.writeByte('\n');
        const line = line_buf.written();
        if (total_bytes + drift_bytes + line.len <= max_export_bytes) {
            try included_drift.append(tmp, d);
            try drift_jsonl_lines.append(tmp, line);
            drift_bytes += line.len;
        } else {
            truncated = true;
            omitted_records += 1;
        }
    }

    // 6. Emit oldest-included to newest-included into caller's `arena`, then append drift summaries.
    const jsonl_out = try arena.alloc(u8, total_bytes + drift_bytes);
    const explicit_out = try arena.alloc(fb.ExportRecord, explicit_count);
    const episodes_out = try arena.alloc(ep.Episode, episode_count);
    const drift_out = try arena.alloc(ep.DriftSummary, included_drift.items.len);

    var jsonl_pos: usize = 0;
    var exp_pos: usize = 0;
    var ep_pos: usize = 0;
    var cov_start: ?i64 = null;
    var cov_end: ?i64 = null;

    var idx = take;
    while (idx > 0) {
        idx -= 1;
        const seg = segs.items[idx];
        @memcpy(jsonl_out[jsonl_pos..][0..seg.jsonl.len], seg.jsonl);
        jsonl_pos += seg.jsonl.len;
        switch (seg.kind) {
            .explicit => {
                for (seg.explicit_records) |r| {
                    explicit_out[exp_pos] = try fb.dupeExportRecord(arena, r);
                    exp_pos += 1;
                }
            },
            .implicit_session => {
                for (seg.episodes) |e| {
                    episodes_out[ep_pos] = try dupeEpisode(arena, e);
                    ep_pos += 1;
                }
            },
        }
        cov_start = if (cov_start) |cur| @min(cur, seg.min_ts_ms) else seg.min_ts_ms;
        cov_end = if (cov_end) |cur| @max(cur, seg.max_ts_ms) else seg.max_ts_ms;
    }

    for (drift_jsonl_lines.items, included_drift.items, drift_out) |line, d, *dst| {
        @memcpy(jsonl_out[jsonl_pos..][0..line.len], line);
        jsonl_pos += line.len;
        dst.* = try dupeDriftSummary(arena, d);
    }

    // Notice: `corpus.skipped_corrupt` already includes explicit `fb.query` skipped corrupt lines
    // once; use `explicit.skipped_corrupt` (identical log scan) only once by subtracting duplicate.
    const implicit_corrupt = corpus.skipped_corrupt -| explicit.skipped_corrupt;
    const total_skipped_corrupt = explicit.skipped_corrupt + implicit_corrupt;
    const implicit_records = episodes_out.len + drift_out.len;
    _ = &omitted_segments;

    return .{
        .jsonl = jsonl_out,
        .explicit_records = explicit_out,
        .episodes = episodes_out,
        .drift = drift_out,
        .included_segments = take,
        .included_records = explicit_out.len + implicit_records,
        .included_explicit_records = explicit_out.len,
        .included_implicit_records = implicit_records,
        .truncated = truncated,
        .coverage_start_ms = cov_start,
        .coverage_end_ms = cov_end,
        .omitted_segments = omitted_segments,
        .omitted_records = omitted_records,
        .skipped_corrupt = total_skipped_corrupt,
        .skipped_unpublished = corpus.skipped_unpublished,
    };
}

/// Render a combined explicit + implicit bundle export as redacted Markdown.
pub fn renderBundleMarkdown(w: *Io.Writer, res: BundleExportResult) !void {
    try w.writeAll("# Feedback Export\n\n");
    try w.writeAll("- Include implicit: true\n");
    try w.print("- Signal algorithm version: {d}\n", .{ep.signal_algo_version});
    try w.print("- Included segments: {d}\n", .{res.included_segments});
    try w.print("- Included records: {d} (explicit: {d}, implicit: {d})\n", .{
        res.included_records,
        res.included_explicit_records,
        res.included_implicit_records,
    });
    try w.print("- Truncated: {}\n", .{res.truncated});
    if (res.coverage_start_ms) |s| try w.print("- Coverage start (ms): {d}\n", .{s});
    if (res.coverage_end_ms) |e| try w.print("- Coverage end (ms): {d}\n", .{e});
    if (res.omitted_segments != 0) try w.print("- Omitted segments: {d}\n", .{res.omitted_segments});
    if (res.omitted_records != 0) try w.print("- Omitted records: {d}\n", .{res.omitted_records});
    if (res.skipped_corrupt != 0) try w.print("- Skipped corrupt lines: {d}\n", .{res.skipped_corrupt});
    if (res.skipped_unpublished != 0) try w.print("- Skipped unpublished batches: {d}\n", .{res.skipped_unpublished});

    try w.writeAll("\n## Records\n\n");
    if (res.explicit_records.len == 0) {
        try w.writeAll("None.\n");
    } else {
        for (res.explicit_records) |rec| try fb.renderExportRecordMarkdown(w, rec);
    }

    try w.writeAll("\n## Implicit Episodes\n\n");
    if (res.episodes.len == 0) {
        try w.writeAll("None.\n");
    } else {
        for (res.episodes) |e| {
            try w.print("- `{s}/{s}` nodes={d}..{d}", .{
                e.id.project_key,
                e.id.session_id,
                e.id.start_node,
                e.id.end_node,
            });
            if (e.id.cutoff) |c| try w.print(" cutoff={d}", .{c.head});
            try w.print(" boundary={t} origin={t} purpose={t}", .{
                e.boundary,
                e.origin,
                e.run_purpose,
            });
            if (e.mixed_models) {
                try w.writeAll(" model=mixed");
            } else if (e.model) |model| {
                try w.print(" model=`{s}`", .{model});
            }
            if (e.route_key) |rk| try w.print(" route=`{s}`", .{rk});
            if (e.effort) |ef| try w.print(" effort={t}", .{ef});
            try w.print(" verification={t} acceptance={t} ratings=+{d}/-{d} low_friction={}", .{
                e.outcome.verification,
                e.outcome.acceptance,
                e.outcome.ratings.up,
                e.outcome.ratings.down,
                e.derived.low_friction_episode,
            });
            if (e.derived.off_lineage) try w.writeAll(" off_lineage=true");
            if (e.friction.timed_out_tools != 0) try w.print(" timed_out={d}", .{e.friction.timed_out_tools});
            if (e.friction.failed_tools != 0) try w.print(" failed_tools={d}", .{e.friction.failed_tools});
            if (e.friction.interrupted_turns != 0) try w.print(" interrupted={d}", .{e.friction.interrupted_turns});
            if (e.friction.incomplete_turns != 0) try w.print(" incomplete={d}", .{e.friction.incomplete_turns});
            if (e.friction.steer_messages != 0) try w.print(" steers={d}", .{e.friction.steer_messages});
            if (e.friction.stream_dropped_after_tool) try w.writeAll(" stream_dropped_after_tool=true");
            if (e.friction.effects_unknown_reported) try w.writeAll(" effects_unknown_reported=true");
            try w.print(" responses={d}/{d}", .{ e.cost.responses_completed, e.cost.responses_total });
            if (e.cost.completeCostMicrousd()) |c| {
                try w.print(" cost_microusd={d}", .{c});
            } else {
                try w.print(" known_cost_microusd={d} missing_cost={d}", .{ e.cost.known_cost_microusd, e.cost.missing_cost_responses });
            }
            try w.writeByte('\n');
        }
    }

    try w.writeAll("\n## Fingerprint Drift\n\n");
    if (res.drift.len == 0) {
        try w.writeAll("None.\n");
    } else {
        for (res.drift) |d| {
            try w.print("- route=`{s}` responses={d} observed={d} missing={d} transitions={d} oscillation={} drift_hint={}", .{
                d.route_key,
                d.total_responses,
                d.observed_fingerprint_count,
                d.missing_fingerprint_count,
                d.transitions.len,
                d.oscillation_detected,
                d.drift_hint,
            });
            if (d.distinct_fingerprints.len != 0) {
                try w.writeAll(" fingerprints=[");
                for (d.distinct_fingerprints, 0..) |fc, i| {
                    if (i != 0) try w.writeAll(", ");
                    try w.print("`{s}`:{d}", .{ fc.fingerprint, fc.count });
                }
                try w.writeByte(']');
            }
            try w.writeByte('\n');
        }
    }
}
