//! Phase 1 & 2 `hanu feedback` CLI handlers (`add`, `list`, `show`, `resolve`, `export`, `mine`).
//! Accesses persistence strictly via `hanu_runtime` (never imports `hanu_store`).

const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");

const fb = runtime.feedback;
const sig = runtime.signals;
const uf = fb.uf;
const ep = sig.ep;
const inv = runtime.inventory;
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const Cell = output.Cell;
const Context = objects.Context;

pub fn rsiEnabled(cx: Context, args: cli.Args) !bool {
    if (try config.rsiMode(cx.arena, cx.io, cx.project, cx.env, args.flags) != .off) return true;
    try cx.err.writeAll("error: RsiDisabled: RSI is disabled (rsi.mode = off); set 'hanu config set rsi.mode manual' or HANU_RSI_MODE=manual to enable\n");
    return false;
}

pub fn run(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    if (!try rsiEnabled(cx, args)) return 1;
    return switch (c) {
        .feedback_add => add(cx, args),
        .feedback_list => list(cx, args),
        .feedback_show => show(cx, args),
        .feedback_resolve => resolve(cx, args),
        .feedback_export => if (args.include_implicit) exportFeedback(cx, args, true) else exportFeedback(cx, args, false),
        .feedback_mine => mine(cx, args),
        else => unreachable,
    };
}

fn genId(a: A, io: Io, prefix: Text) !Text {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    return std.fmt.allocPrint(a, "{s}-{s}", .{ prefix, &hex });
}

pub fn openDataRootOptional(cx: Context) !?Io.Dir {
    const path = try config.dataRoot(cx.arena, cx.env) orelse return error.MissingDataHome;
    return fb.openDataRoot(cx.io, path, false) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn feedbackScope(a: A, cx: Context, args: cli.Args) !fb.Scope {
    if (args.all) return .all;
    const key = try config.projectKey(a, cx.io, cx.project);
    return .{ .stem = try a.dupe(u8, &key) };
}

fn sinceMs(io: Io, since_s: ?u64) ?i64 {
    const sec = since_s orelse return null;
    const now = Io.Clock.real.now(io).toMilliseconds();
    return now - @as(i64, @intCast(@min(sec, std.math.maxInt(i64) / 1000))) * 1000;
}

fn reportStoreError(cx: Context, err: anyerror) !u8 {
    switch (err) {
        error.AcceptanceRequiresTaskTarget => {
            try cx.err.writeAll("error: AcceptanceRequiresTaskTarget: --acceptance applies only to task or session targets\n");
            return 2;
        },
        error.NoteTooLarge => {
            try cx.err.writeAll("error: NoteTooLarge: feedback note exceeds 1024 bytes\n");
            return 2;
        },
        error.InvalidNote => {
            try cx.err.writeAll("error: InvalidNote: note must be valid UTF-8 without NUL bytes\n");
            return 2;
        },
        error.RecordTooLarge => {
            try cx.err.writeAll("error: RecordTooLarge: feedback record exceeds 4096 bytes\n");
            return 2;
        },
        error.InvalidFeedbackId => {
            try cx.err.writeAll("error: InvalidFeedbackId: invalid feedback identifier\n");
            return 2;
        },
        error.ConflictingSubmissionId => {
            try cx.err.writeAll("error: ConflictingSubmissionId: submission ID already exists with a different payload\n");
            return 1;
        },
        error.CorruptFeedbackLog => {
            try cx.err.writeAll("error: CorruptFeedbackLog: feedback log contains interior corruption\n");
            return 1;
        },
        error.UnsafeFile, error.UnsafeDirectory => {
            try cx.err.print("error: {t}: feedback storage failed ownership or permission check\n", .{err});
            return 1;
        },
        else => return err,
    }
}

fn formatTarget(a: A, target: uf.Target) !Text {
    return switch (target.type) {
        .host => "host",
        .session => if (target.session_id) |sid| a.print("session:{s}", .{sid}) else "session",
        .episode => if (target.start_node != null and target.end_node != null)
            a.print("episode:{d}..{d}", .{ target.start_node.?, target.end_node.? })
        else if (target.start_node) |s|
            a.print("episode:{d}", .{s})
        else if (target.turn_seq) |seq|
            a.print("episode:turn#{d}", .{seq})
        else
            "episode",
        .model_turn => if (target.node_id) |nid|
            a.print("model_turn:{d}", .{nid})
        else
            "model_turn",
        .tool_call => if (target.node_id) |nid|
            a.print("tool_call:{d}", .{nid})
        else if (target.call_id) |cid|
            a.print("tool_call:{s}", .{cid})
        else
            "tool_call",
    };
}

fn add(cx: Context, args: cli.Args) !u8 {
    const a = cx.arena;
    const sid = args.targets[0];
    const rating = args.fb_rating.?;

    const session_root_path = try config.sessionRoot(a, cx.io, cx.project, cx.env) orelse return error.MissingDataHome;
    const sess_path = try Io.Dir.path.join(a, &.{ session_root_path, sid });
    const sess_dir = Io.Dir.openDirAbsolute(cx.io, sess_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            try cx.err.print("error: no session '{s}' in this directory; 'hanu session list' shows them\n", .{sid});
            return 1;
        },
        else => return err,
    };
    defer sess_dir.close(cx.io);

    const sv = try inv.peek(a, cx.io, sess_dir);
    const md = sv.meta orelse {
        try cx.err.print("error: session '{s}' has no readable metadata\n", .{sid});
        return 1;
    };

    const pkey_buf = try config.projectKey(a, cx.io, cx.project);
    const pkey = try a.dupe(u8, &pkey_buf);

    const target = fb.resolvePublishedTarget(a, &sv, pkey, sid, args.fb_node) catch |err| switch (err) {
        error.TargetNotFound => {
            try cx.err.print("error: node {d} not found in published history of session '{s}'\n", .{ args.fb_node.?, sid });
            return 1;
        },
        error.InvalidTarget => {
            try cx.err.print("error: InvalidTarget: node {d} cannot be targeted by feedback\n", .{args.fb_node.?});
            return 2;
        },
        error.NoPublishedTask => {
            try cx.err.print("error: session '{s}' has no published task; pass --node ID (or --node 0 for the session)\n", .{sid});
            return 1;
        },
        else => return err,
    };

    if (args.fb_acceptance != null and !target.type.allowsAcceptance()) {
        try cx.err.print("error: AcceptanceRequiresTaskTarget: --acceptance applies only to task or session targets (got {t})\n", .{target.type});
        return 2;
    }

    const data_root_path = try config.dataRoot(a, cx.env) orelse return error.MissingDataHome;
    const data_root = fb.openDataRoot(cx.io, data_root_path, true) catch |err| return reportStoreError(cx, err);
    defer data_root.close(cx.io);

    const fb_id = try genId(a, cx.io, "fb");
    const rec: uf.FeedbackRecord = .{
        .id = fb_id,
        .ts_ms = Io.Clock.real.now(cx.io).toMilliseconds(),
        .source = .human,
        .rating = rating,
        .kind = args.fb_kind,
        .note = args.fb_note,
        .acceptance = args.fb_acceptance,
        .target = target,
        .observed = .{
            .head = @backingInt(md.head),
            .branch = md.branch,
        },
        .binding = .bound,
    };

    const receipt = fb.appendFeedback(cx.gpa, cx.io, data_root, pkey, rec) catch |err| return reportStoreError(cx, err);

    const row = try a.dupe(Cell, &.{
        .{ .text = fb_id },
        .{ .flag = receipt.saved },
        .{ .text = @tagName(receipt.binding orelse .bound) },
        .{ .text = try formatTarget(a, target) },
        .{ .text = @tagName(rating) },
        .{ .text = @tagName(args.fb_kind) },
        objects.text(if (args.fb_acceptance) |acc| @tagName(acc) else null),
        objects.text(args.fb_note),
    });
    try objects.emit(cx, args, .feedback_add, &.{row});
    return 0;
}

fn list(cx: Context, args: cli.Args) !u8 {
    const a = cx.arena;
    const data_root = (try openDataRootOptional(cx)) orelse {
        try objects.emit(cx, args, .feedback_list, &.{});
        return 0;
    };
    defer data_root.close(cx.io);

    const scope = try feedbackScope(a, cx, args);

    const res = fb.query(cx.gpa, a, cx.io, data_root, .{
        .scope = scope,
        .since_ms = sinceMs(cx.io, args.since_s),
        .open_only = args.open_only,
    }) catch |err| return reportStoreError(cx, err);

    if (res.skipped_corrupt != 0) {
        try cx.err.print("warning: skipped {d} corrupt feedback log line(s)\n", .{res.skipped_corrupt});
    }

    const rows = try a.alloc([]const Cell, res.entries.len);
    for (res.entries, rows) |entry, *row| {
        const rec = entry.folded.feedback;
        const model_text: ?Text = if (entry.provenance.mixed_models) "mixed" else entry.provenance.model;
        row.* = try a.dupe(Cell, &.{
            .{ .text = rec.id },
            .{ .time_ms = rec.ts_ms },
            .{ .text = @tagName(rec.rating) },
            .{ .text = @tagName(rec.kind) },
            .{ .text = @tagName(rec.source) },
            objects.text(if (rec.acceptance) |acc| @tagName(acc) else null),
            .{ .text = @tagName(entry.binding) },
            objects.text(if (entry.folded.status()) |st| @tagName(st) else null),
            .{ .flag = entry.folded.isOpen() },
            .{ .text = entry.stem },
            objects.text(entry.folded.target.session_id),
            .{ .text = try formatTarget(a, entry.folded.target) },
            objects.text(model_text),
            objects.text(entry.provenance.route_key),
            objects.text(if (entry.provenance.run_purpose) |rp| @tagName(rp) else null),
            objects.text(rec.note),
        });
    }
    try objects.emit(cx, args, .feedback_list, rows);
    return 0;
}

fn show(cx: Context, args: cli.Args) !u8 {
    const a = cx.arena;
    const fb_id = args.targets[0];
    const data_root = (try openDataRootOptional(cx)) orelse {
        try cx.err.print("error: no feedback record '{f}' found\n", .{output.safe(fb_id)});
        return 1;
    };
    defer data_root.close(cx.io);

    const pkey_buf = try config.projectKey(a, cx.io, cx.project);
    const shown = (fb.show(cx.gpa, a, cx.io, data_root, &pkey_buf, fb_id) catch |err| return reportStoreError(cx, err)) orelse {
        try cx.err.print("error: no feedback record '{f}' found\n", .{output.safe(fb_id)});
        return 1;
    };
    if (shown.skipped_corrupt != 0) {
        try cx.err.print("warning: skipped {d} corrupt feedback log line(s)\n", .{shown.skipped_corrupt});
    }

    const entry = shown.entry;
    const rec = entry.folded.feedback;
    const prov = entry.provenance;
    const row = try a.dupe(Cell, &.{
        .{ .text = rec.id },
        .{ .text = shown.stem },
        .{ .time_ms = rec.ts_ms },
        .{ .text = @tagName(rec.source) },
        .{ .text = @tagName(rec.rating) },
        .{ .text = @tagName(rec.kind) },
        objects.text(if (rec.acceptance) |acc| @tagName(acc) else null),
        objects.text(rec.note),
        .{ .text = @tagName(entry.binding) },
        objects.text(if (entry.folded.status()) |st| @tagName(st) else null),
        .{ .flag = entry.folded.isOpen() },
        .{ .raw = try std.json.Stringify.valueAlloc(a, entry.folded.target, .{}) },
        if (rec.observed) |obs| .{ .raw = try std.json.Stringify.valueAlloc(a, obs, .{}) } else .none,
        if (entry.folded.latest_bind) |b| .{ .raw = try std.json.Stringify.valueAlloc(a, b, .{}) } else .none,
        objects.text(prov.model),
        objects.text(prov.route_key),
        objects.text(prov.served_model),
        objects.text(prov.system_fingerprint),
        objects.text(prov.effective_prompt_hash),
        objects.text(prov.profile_hash),
        objects.text(if (prov.run_purpose) |rp| @tagName(rp) else null),
        objects.text(if (prov.effort) |ef| @tagName(ef) else null),
        .{ .flag = prov.mixed_models },
        if (prov.route) |rt| .{ .raw = try std.json.Stringify.valueAlloc(a, rt, .{}) } else .none,
        .{ .raw = try std.json.Stringify.valueAlloc(a, entry.folded.resolutions, .{}) },
    });
    try objects.emit(cx, args, .feedback_show, &.{row});
    return 0;
}

fn resolve(cx: Context, args: cli.Args) !u8 {
    const a = cx.arena;
    const fb_id = args.targets[0];
    const status = args.fb_status.?;

    const data_root = (try openDataRootOptional(cx)) orelse {
        try cx.err.print("error: no feedback record '{f}' found\n", .{output.safe(fb_id)});
        return 1;
    };
    defer data_root.close(cx.io);

    const pkey_buf = try config.projectKey(a, cx.io, cx.project);
    const stem = (fb.findStem(cx.gpa, a, cx.io, data_root, &pkey_buf, fb_id) catch |err| return reportStoreError(cx, err)) orelse {
        try cx.err.print("error: no feedback record '{f}' found\n", .{output.safe(fb_id)});
        return 1;
    };

    var res_id = try genId(a, cx.io, "res");
    while (std.mem.eql(u8, res_id, fb_id)) res_id = try genId(a, cx.io, "res");

    const rec: uf.ResolutionRecord = .{
        .id = res_id,
        .fb_id = fb_id,
        .ts_ms = Io.Clock.real.now(cx.io).toMilliseconds(),
        .status = status,
        .proposal_id = args.fb_proposal,
        .ref = args.fb_ref,
        .note = args.fb_note,
    };
    const receipt = fb.appendResolution(cx.gpa, cx.io, data_root, stem, rec) catch |err| return reportStoreError(cx, err);

    const row = try a.dupe(Cell, &.{
        .{ .text = res_id },
        .{ .text = fb_id },
        .{ .text = stem },
        .{ .text = @tagName(status) },
        .{ .flag = status.isOpen() },
        .{ .flag = receipt.saved },
        objects.text(args.fb_proposal),
        objects.text(args.fb_ref),
        objects.text(args.fb_note),
    });
    try objects.emit(cx, args, .feedback_resolve, &.{row});
    return 0;
}

fn collectSettingsSecrets(a: A, settings: *const config.schema.Settings, secrets: *fb.RedactSecrets) !void {
    var headers: std.ArrayList(Text) = .empty;
    for (settings.extra_headers) |h| {
        if (h.value.len != 0) try headers.append(a, h.value);
    }
    for (settings.providers.entries.values()) |provider| {
        for (provider.extra_headers) |h| {
            if (h.value.len != 0) try headers.append(a, h.value);
        }
    }
    secrets.extra_header_values = headers.items;
    // Includes every provider's api_key_env; the redactor resolves values via secrets.env.
    secrets.private_env_names = try settings.credentialNames(a, secrets.private_env_names);
}

pub fn collectRedactSecrets(a: A, cx: Context) !fb.RedactSecrets {
    var names: std.ArrayList(Text) = .empty;
    try names.appendSlice(a, &.{ "HANU_API_KEY", "HANU_WORKER_KEY", "HANU_EXTRA_HEADERS", config.schema.default_aa_env });
    for ([_]Text{ "HANU_API_KEY_ENV", "HANU_WORKER_API_KEY_ENV", "HANU_AA_API_KEY_ENV" }) |indirect| {
        if (cx.env.get(indirect)) |name| if (name.len != 0) try names.append(a, name);
    }
    var secrets: fb.RedactSecrets = .{ .private_env_names = names.items, .env = cx.env };

    // Resolve offline. A missing credential or unrelated invalid setting must not prevent export.
    const resolved_gw = config.gateway(a, cx.io, cx.project, cx.env, &.{}, .{ .purpose = .run }, true) catch
        config.gateway(a, cx.io, cx.project, cx.env, &.{}, .{ .purpose = .models }, true) catch null;
    if (resolved_gw) |*gw| {
        var values: std.ArrayList(Text) = .empty;
        if (gw.credential.key.len != 0) try values.append(a, gw.credential.key);
        if (gw.aa_key.len != 0) try values.append(a, gw.aa_key);
        if (gw.worker) |w| switch (w) {
            .delegated => |k| if (k.len != 0) try values.append(a, k),
            else => {},
        } else |_| {}
        secrets.secret_values = values.items;
        try collectSettingsSecrets(a, &gw.cfg.settings, &secrets);
    } else if (config.resolve(a, cx.io, cx.project, cx.env, &.{}, .{ .purpose = .models }) catch null) |cfg| {
        try collectSettingsSecrets(a, &cfg.settings, &secrets);
    }
    return secrets;
}

fn writeExportMeta(w: *Io.Writer, all: bool, res: anytype) !void {
    const bundle = @TypeOf(res) == sig.BundleExportResult;
    var j: std.json.Stringify = .{ .writer = w };
    try j.beginObject();
    try j.objectField("v");
    try j.write(uf.schema_version);
    try j.objectField("type");
    try j.write("export_meta");
    if (bundle) {
        try j.objectField("include_implicit");
        try j.write(true);
        try j.objectField("signal_algo_version");
        try j.write(ep.signal_algo_version);
    }
    try j.objectField("scope");
    try j.write(if (all) @as(Text, "all") else "project");
    // Keep null coverage bounds, but omit bundle-only counters from explicit exports.
    inline for (.{
        "included_segments", "included_records",  "included_explicit_records", "included_implicit_records",
        "truncated",         "coverage_start_ms", "coverage_end_ms",           "omitted_segments",
        "omitted_records",   "skipped_corrupt",   "skipped_unpublished",
    }) |field| {
        if (@hasField(@TypeOf(res), field)) {
            try j.objectField(field);
            try j.write(@field(res, field));
        }
    }
    try j.endObject();
    try w.writeByte('\n');
}

fn exportFeedback(cx: Context, args: cli.Args, comptime bundle: bool) !u8 {
    const a = cx.arena;
    const secrets = try collectRedactSecrets(a, cx);
    const Result = if (bundle) sig.BundleExportResult else fb.ExportResult;
    const exportRecords = if (bundle) sig.exportBundle else fb.exportExplicit;
    const res: Result = if (try openDataRootOptional(cx)) |data_root| blk: {
        defer data_root.close(cx.io);
        break :blk exportRecords(cx.gpa, a, cx.io, data_root, .{
            .scope = try feedbackScope(a, cx, args),
            .since_ms = sinceMs(cx.io, args.since_s),
            .open_only = args.open_only,
            .secrets = secrets,
        }) catch |err| return reportStoreError(cx, err);
    } else if (bundle) .{
        .jsonl = "",
        .explicit_records = &.{},
        .episodes = &.{},
        .drift = &.{},
    } else .{ .jsonl = "", .records = &.{} };

    if (res.truncated) {
        try cx.err.print("warning: feedback export truncated: omitted {d} segment(s) and {d} record(s)\n", .{ res.omitted_segments, res.omitted_records });
    }
    if (res.skipped_corrupt != 0) {
        const what = if (bundle) "feedback/session record(s)" else "feedback log line(s)";
        try cx.err.print("warning: skipped {d} corrupt {s}\n", .{ res.skipped_corrupt, what });
    }
    if (bundle and res.skipped_unpublished != 0) {
        try cx.err.print("warning: skipped {d} unpublished session batch(es)\n", .{res.skipped_unpublished});
    }

    switch (args.format orelse .jsonl) {
        .md => if (bundle) try sig.renderBundleMarkdown(cx.out, res) else try fb.renderExportMarkdown(cx.out, res),
        .jsonl => {
            try writeExportMeta(cx.out, args.all, res);
            try cx.out.writeAll(res.jsonl);
        },
        .table, .json => unreachable,
    }
    return 0;
}

fn mineCells(a: A, row: sig.StratumRow) ![]const Cell {
    const cost_cell: Cell = if (row.cost.responses_total == 0)
        .none
    else if (row.cost.completeCostMicrousd()) |c|
        .{ .int = c }
    else
        .none;
    const cells = [_]Cell{
        objects.text(row.route_key),
        objects.text(row.model),
        .{ .text = row.project_key },
        objects.text(if (row.effort) |ef| @tagName(ef) else null),
        .{ .text = @tagName(row.run_purpose) },
        .{ .flag = row.mixed_models },
        .{ .int = row.outcome.episodes },
        .{ .int = row.outcome.verified_pass },
        .{ .int = row.outcome.verified_fail },
        .{ .int = row.outcome.verified_unknown },
        .{ .int = row.outcome.accepted },
        .{ .int = row.outcome.rejected },
        .{ .int = row.outcome.acceptance_mixed },
        .{ .int = row.outcome.ratings.up },
        .{ .int = row.outcome.ratings.down },
        .{ .int = row.friction.low_friction_episodes },
        .{ .int = row.friction.timed_out_tools },
        .{ .int = row.friction.interrupted_turns },
        .{ .int = row.friction.incomplete_turns },
        .{ .int = row.friction.steer_messages },
        .{ .int = row.friction.off_lineage_episodes },
        cost_cell,
        .{ .int = row.cost.missing_cost_responses },
        .{ .flag = row.drift_hint },
    };
    comptime std.debug.assert(cells.len == cli.feedback_mine_columns.len);
    return a.dupe(Cell, &cells);
}

fn writeMineNotices(w: *Io.Writer, report: sig.MineReport) !void {
    if (report.truncated) {
        try w.print("notice: mine truncated to newest {d} session segment(s) ({d} omitted)\n", .{ report.included_segments, report.omitted_segments });
    }
    if (report.skipped_corrupt != 0) {
        try w.print("warning: skipped {d} corrupt session/feedback record(s)\n", .{report.skipped_corrupt});
    }
    if (report.skipped_unpublished != 0) {
        try w.print("notice: skipped {d} unpublished batch(es)\n", .{report.skipped_unpublished});
    }
    if (!report.exclusions.isEmpty()) {
        const ex = report.exclusions;
        try w.writeAll("notice: excluded from everyday aggregates:");
        const pairs = [_]struct { Text, usize }{
            .{ "eval", ex.eval_episodes },
            .{ "rsi", ex.rsi_episodes },
            .{ "auto", ex.auto_episodes },
            .{ "unknown_origin", ex.unknown_origin_episodes },
            .{ "deduped_fork", ex.deduped_fork_episodes },
            .{ "mixed_model", ex.mixed_model_episodes_excluded },
            .{ "ambiguous_nodes", ex.ambiguous_nodes },
            .{ "unbound_fb", ex.unbound_feedback },
            .{ "pending_fb", ex.pending_feedback },
            .{ "missing_evidence_fb", ex.missing_evidence_feedback },
            .{ "non_episode_fb", ex.non_episode_feedback },
        };
        var first = true;
        for (pairs) |pair| {
            if (pair[1] == 0) continue;
            try w.print("{s} {s}={d}", .{ if (first) "" else ",", pair[0], pair[1] });
            first = false;
        }
        try w.writeByte('\n');
    }
    var drift_routes: usize = 0;
    for (report.drift) |d| {
        if (d.drift_hint) drift_routes += 1;
    }
    if (drift_routes == 0) {
        for (report.strata) |row| {
            if (row.drift_hint) {
                drift_routes += 1;
                break;
            }
        }
    }
    if (drift_routes != 0) {
        try w.print("notice: fingerprint drift hint active on {d} route(s); run with -f json for details\n", .{drift_routes});
    }
}

fn mine(cx: Context, args: cli.Args) !u8 {
    const a = cx.arena;
    const scope = try feedbackScope(a, cx, args);
    const since_ms = sinceMs(cx.io, args.since_s);
    const secrets = try collectRedactSecrets(a, cx);

    const report: sig.MineReport = if (try openDataRootOptional(cx)) |data_root| blk: {
        defer data_root.close(cx.io);
        break :blk sig.mine(cx.gpa, a, cx.io, data_root, .{
            .scope = scope,
            .since_ms = since_ms,
            .model = args.fb_model,
            .secrets = secrets,
        }) catch |err| return reportStoreError(cx, err);
    } else .{
        .scope = switch (scope) {
            .all => "all",
            .stem => |s| s,
        },
        .model_filter = args.fb_model,
        .since_ms = since_ms,
    };

    const format = args.format orelse .table;
    if (format == .json and args.columns.len == 0) {
        try std.json.Stringify.value(report, .{}, cx.out);
        try cx.out.writeByte('\n');
        return 0;
    }

    const rows = try a.alloc([]const Cell, report.strata.len);
    for (report.strata, rows) |row, *dst| dst.* = try mineCells(a, row);
    if (format == .table) try writeMineNotices(cx.err, report);
    try objects.emit(cx, args, .feedback_mine, rows);
    return 0;
}
