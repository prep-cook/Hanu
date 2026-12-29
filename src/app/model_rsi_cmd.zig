//! Offline inspection and explicit edits. Only runtime.profiles owns on-disk state.
const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");
const Context = objects.Context;
const profiles = runtime.profiles;
const schema = profiles.schema;
const uf = runtime.feedback.uf;
const Overlay = config.prompt_overlay.Overlay;
const Io = std.Io;
const Text = []const u8;
const eql = std.mem.eql;

/// Catalog resolution selects the provider and API; an unlisted flat ID
/// inherits the configured API, not the configured model name.
fn routeKey(cx: Context, args: cli.Args) !Text {
    const id = args.targets[0];
    if (schema.validHash(id)) return id;
    const cfg = try config.resolve(cx.arena, cx.io, cx.project, cx.env, args.flags, .{
        .purpose = .models,
        .catalog_id = id,
        .diagnostic = cx.config_diagnostic,
    });
    const route = runtime.routeIdentity(.{
        .model = id,
        .provider_name = cfg.settings.providerName(),
        .base_url = cfg.urls.base,
        .link = .{ .api = cfg.api, .url = cfg.urls.http, .key = "" },
        .session_id = "",
    });
    return cx.arena.dupe(u8, &try uf.routeKey(cx.arena, route));
}

pub fn run(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    if (!try objects.rsiEnabled(cx, args)) return 1;
    const a = cx.arena;
    const io = cx.io;
    const project = try config.projectKey(a, io, cx.project);
    const scope: Text = if (args.global) schema.global_scope else &project;
    const role = args.role orelse .agent;
    const json = args.format == .json;
    const route = if (c == .model_list) "" else try routeKey(cx, args);
    // Inspection of a fresh installation must not create the data root.
    const root = switch (c) {
        .model_list, .model_memory_show, .model_prompt_show, .model_prompt_diff => try objects.openDataRootOptional(cx),
        else => try runtime.feedback.openDataRoot(io, try config.dataRoot(a, cx.env) orelse return error.MissingDataHome, true),
    };
    defer if (root) |dir| dir.close(io);
    switch (c) {
        .model_list => try list(cx, root, &project, json),
        .model_memory_show => try showMemory(cx, root, route, json),
        .model_memory_add, .model_memory_obsolete => {
            const id = args.memory_id.?;
            const memory = if (c == .model_memory_obsolete)
                try profiles.obsoleteMemoryEntry(cx.gpa, a, io, root.?, route, id)
            else
                try profiles.upsertMemoryEntry(cx.gpa, a, io, root.?, route, .{
                    .id = id,
                    .scope = scope,
                    .task_family = args.family.?,
                    .hypothesis = args.hypothesis.?,
                    .confidence_rationale = args.rationale.?,
                    .sample_count = args.samples,
                    .supporting_refs = if (args.refs.len == 0) &.{"manual"} else args.refs,
                    .contrary_refs = args.contrary,
                    .supporting_projects = args.project_refs,
                    .last_reviewed_ts_ms = Io.Clock.real.now(io).toMilliseconds(),
                });
            try cx.out.print("{s}: {s} ({d} entries)\n", .{ id, if (c == .model_memory_obsolete) "obsolete" else "active", memory.entries.len });
        },
        .model_memory_rebuild => {
            const obs = try profiles.rebuildObservations(cx.gpa, a, io, root.?, route, try objects.collectRedactSecrets(cx));
            try writeJson(cx, obs);
        },
        .model_prompt_show => {
            const active: profiles.ResolvedProfile = if (root) |dir| try profiles.resolveActive(cx.gpa, a, io, dir, route, &project, role) else .{};
            if (json) {
                try writeJson(cx, .{ .route_key = route, .role = role, .binding = active.binding, .overlay = active.overlay, .warning = active.warning });
            } else {
                try cx.out.print("route_key     {s}\nrole          {t}\nbinding       {s}\n", .{ route, role, try describe(cx, active) });
                if (active.binding) |b| {
                    if (b.profile_hash) |hash| try cx.out.print("profile_hash  {s}\n", .{hash});
                    if (b.receipt_id) |id| try cx.out.print("receipt_id    {s}\n", .{id});
                    if (b.note) |note| try cx.out.print("note          {f}\n", .{output.safe(note)});
                }
                if (active.warning) |warning| try cx.err.print("warning: {f}\n", .{output.safe(warning)});
                if (active.overlay) |ov| for (ov.rules) |r| try printRule(cx, " ", r);
            }
        },
        .model_prompt_diff => {
            const before = try revision(cx, root, route, scope, role, args.revisions[0]);
            const after = try revision(cx, root, route, scope, role, args.revisions[1]);
            const diff = try schema.diffOverlays(a, before, after);
            if (json) {
                try writeJson(cx, diff);
            } else {
                try cx.out.print("Rule text delta: {d} bytes\n", .{diff.byte_delta});
                for (diff.removed) |r| try printRule(cx, "-", r);
                for (diff.added) |r| try printRule(cx, "+", r);
                for (diff.changed) |change| {
                    try cx.out.print("position {d} -> {d}\n", .{ change.from + 1, change.to + 1 });
                    try printRule(cx, "-", change.before);
                    try printRule(cx, "+", change.after);
                }
            }
        },
        .model_prompt_promote, .model_prompt_pin_base, .model_prompt_revert => {
            const binding = try mutatePrompt(cx, root.?, args, .{ .route_key = route, .scope = scope, .role = role, .note = args.fb_note });
            try writeJson(cx, binding);
        },
        else => unreachable,
    }
    return 0;
}

fn mutatePrompt(cx: Context, root: Io.Dir, args: cli.Args, target: profiles.PinBaseRequest) !profiles.SwitchReceipt {
    const a = cx.arena;
    const io = cx.io;
    switch (args.command.?) {
        .model_prompt_pin_base => return profiles.pinBase(cx.gpa, a, io, root, target),
        .model_prompt_revert => return profiles.revert(cx.gpa, a, io, root, .{
            .route_key = target.route_key,
            .scope = target.scope,
            .role = target.role,
            .note = target.note,
            .target_rev = args.revisions[0],
        }),
        .model_prompt_promote => {},
        else => unreachable,
    }

    // Freeze one effective baseline before opening either input. The store
    // rechecks all three coordinates under the target and source locks.
    const active = try profiles.resolveActive(cx.gpa, a, io, root, target.route_key, if (args.global) null else target.scope, target.role);
    if (active.warning != null) return error.InvalidBinding;
    const observed_rev = if (active.binding) |b| b.rev else 0;
    if (args.base_rev) |rev| if (rev != observed_rev) return error.StaleBaseline;
    const baseline_hash = if (active.binding) |b| b.profile_hash else null;
    const ov = try config.prompt_overlay.load(a, io, cx.project, args.targets[1], target.role);
    return profiles.promote(cx.gpa, a, io, root, .{
        .route_key = target.route_key,
        .scope = target.scope,
        .role = target.role,
        .note = target.note,
        .overlay = ov,
        .expected_rev = observed_rev,
        .expected_scope = if (active.binding) |b| b.scope else null,
        .expected_profile_hash = baseline_hash,
        .receipt_id = if (args.receipt) |path| try receiptId(cx, path, target.route_key, baseline_hash, ov) else null,
    });
}

fn writeJson(cx: Context, value: anytype) !void {
    try cx.out.print("{f}\n", .{std.json.fmt(value, .{})});
}

fn printRule(cx: Context, mark: Text, rule: config.prompt_overlay.Rule) !void {
    try cx.out.print("{s} {f}  {f}\n", .{ mark, output.safe(rule.id), output.safe(rule.text) });
}

fn revision(cx: Context, root: ?Io.Dir, route: Text, scope: Text, role: runtime.Role, rev: u64) !?Overlay {
    if (rev == 0) return null;
    const resolved = try profiles.loadRevision(cx.gpa, cx.arena, cx.io, root orelse return error.RevisionNotFound, route, scope, role, rev) orelse return error.RevisionNotFound;
    return resolved.overlay;
}

fn describe(cx: Context, active: profiles.ResolvedProfile) !Text {
    if (active.warning != null) return "base (invalid binding)";
    const b = active.binding orelse return "base";
    const scope = if (eql(u8, b.scope, schema.global_scope)) "global" else "project";
    return cx.arena.print("{s} rev {d}: {t}", .{ scope, b.rev, b.kind });
}

fn list(cx: Context, root: ?Io.Dir, project: Text, json: bool) !void {
    const a = cx.arena;
    const summaries = if (root) |dir| try profiles.listModelSummaries(cx.gpa, a, cx.io, dir) else &.{};
    var scratch = std.heap.ArenaAllocator.init(cx.gpa);
    defer scratch.deinit();
    var stream: std.json.Stringify = .{ .writer = cx.out };
    if (json) try stream.beginArray();
    const cells = try a.alloc([]const output.Cell, if (json) 0 else summaries.len);
    for (summaries, 0..) |s, i| {
        _ = scratch.reset(.retain_capacity);
        const agent = try profiles.resolveActive(cx.gpa, scratch.allocator(), cx.io, root.?, s.route_key, project, .agent);
        const advisor = try profiles.resolveActive(cx.gpa, scratch.allocator(), cx.io, root.?, s.route_key, project, .advisor);
        if (json) {
            try stream.write(.{
                .route_key = s.route_key,
                .route = s.route,
                .active_entries = s.active_entries,
                .obsolete_entries = s.obsolete_entries,
                .observations = s.observations,
                .routing_summary = s.routing_summary,
                .agent = agent.binding,
                .advisor = advisor.binding,
                .agent_warning = agent.warning,
                .advisor_warning = advisor.warning,
            });
            continue;
        }
        cells[i] = try a.dupe(output.Cell, &.{
            .{ .text = if (s.route) |r| r.wire_model else "-" }, .{ .text = s.route_key },
            .{ .int = s.active_entries },                        .{ .int = s.obsolete_entries },
            .{ .text = try describe(cx, agent) },                .{ .text = try describe(cx, advisor) },
        });
    }
    if (json) {
        try stream.endArray();
        return cx.out.writeByte('\n');
    }
    try output.table(cx.out, a, &.{ "model", "route_key", "active", "obsolete", "agent", "advisor" }, cells, cx.width);
}

fn showMemory(cx: Context, root: ?Io.Dir, route: Text, json: bool) !void {
    const a = cx.arena;
    const memory = if (root) |dir| try profiles.readMemory(a, cx.io, dir, route) else null;
    const observations = if (root) |dir| try profiles.readObservations(a, cx.io, dir, route) else null;
    if (json) return writeJson(cx, .{ .route_key = route, .memory = memory, .observations = observations });
    try cx.out.print("route_key  {s}\n", .{route});
    if (observations) |obs| try cx.out.print("episodes   {d} ({d} accepted, {d} rejected)\n", .{ obs.everyday_episodes, obs.accepted, obs.rejected });
    if (memory) |m| {
        if (m.routing_summary) |summary| try cx.out.print("routing    {f}\n", .{output.safe(summary)});
        for (m.entries) |e| {
            try cx.out.writeByte('\n');
            try output.fields(cx.out, a, &.{ "id", "status", "scope", "family", "hypothesis", "rationale", "samples", "support", "contrary", "projects" }, &.{
                .{ .text = e.id },             .{ .text = @tagName(e.status) },     .{ .text = e.scope },       .{ .text = e.task_family },
                .{ .text = e.hypothesis },     .{ .text = e.confidence_rationale }, .{ .int = e.sample_count }, .{ .words = e.supporting_refs },
                .{ .words = e.contrary_refs }, .{ .words = e.supporting_projects },
            });
        }
    }
}

fn receiptId(cx: Context, path: Text, route: Text, expected_baseline_hash: ?Text, ov: Overlay) !Text {
    const limit = 1024 * 1024;
    const fd = try std.posix.openat(cx.project.handle, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(cx.io);
    const st = try file.stat(cx.io);
    if (st.kind != .file or st.size > limit) return error.InvalidReceipt;
    const bytes = try cx.arena.alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(cx.io, bytes, 0) != bytes.len) return error.InvalidReceipt;
    const end = try file.stat(cx.io);
    if (end.size != st.size or !std.meta.eql(end.ctime, st.ctime)) return error.InvalidReceipt;

    const doc = std.json.parseFromSliceLeaky(std.json.Value, cx.arena, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidReceipt,
    };
    if (!eql(u8, try receiptField(doc, &.{"verdict"}) orelse "", "pass") or
        !eql(u8, try receiptField(doc, &.{"role"}) orelse "", @tagName(ov.role))) return error.InvalidReceipt;
    if (try receiptField(doc, &.{ "plan", "role" })) |role| {
        if (!eql(u8, role, @tagName(ov.role))) return error.InvalidReceipt;
    }
    if (try receiptField(doc, &.{"route_key"})) |rk| {
        if (!eql(u8, rk, route)) return error.InvalidReceipt;
    }
    const hash = try config.prompt_overlay.profileHash(cx.arena, ov);
    var baseline: ReceiptHash = .{ .expected = expected_baseline_hash };
    var candidate: ReceiptHash = .{ .expected = &hash };
    try baseline.checkSummary(doc, "baseline");
    try candidate.checkSummary(doc, "candidate");
    if (try receiptValue(doc, &.{"pairs"})) |pairs| {
        if (pairs != .array) return error.InvalidReceipt;
        for (pairs.array.items) |pair| {
            try baseline.checkPair(pair, "baseline", route);
            try candidate.checkPair(pair, "candidate", route);
        }
    }
    if (!candidate.present) return error.InvalidReceipt;
    const receipt = try receiptField(doc, &.{"receipt_id"});
    const experiment = try receiptField(doc, &.{"experiment_id"});
    if (receipt) |id| if (!uf.validId(id)) return error.InvalidReceipt;
    if (experiment) |id| if (!uf.validId(id)) return error.InvalidReceipt;
    return receipt orelse experiment orelse error.InvalidReceipt;
}

// Compact receipts may omit copies. An explicit JSON null is a claim that
// the arm used base, not an absent key. Never stop at the first match.
const ReceiptHash = struct {
    expected: ?Text,
    present: bool = false,

    fn check(self: *ReceiptHash, doc: std.json.Value, keys: []const Text) !void {
        const value = try receiptValue(doc, keys) orelse return;
        if (self.expected) |hash| {
            if (value != .string or !eql(u8, value.string, hash)) return error.InvalidReceipt;
        } else if (value != .null) return error.InvalidReceipt;
        self.present = true;
    }

    fn checkSummary(self: *ReceiptHash, doc: std.json.Value, comptime arm: Text) !void {
        const key = arm ++ "_profile_hash";
        try self.check(doc, &.{ "digests", key });
        try self.check(doc, &.{ "plan", arm, "profile_hash" });
        try self.check(doc, &.{key});
        try self.check(doc, &.{ arm, "profile_hash" });
    }

    fn checkPair(self: *ReceiptHash, pair: std.json.Value, arm: Text, route: Text) !void {
        if (try receiptField(pair, &.{ arm, "route_key" })) |rk| {
            if (!eql(u8, rk, route)) return error.InvalidReceipt;
        }
        try self.check(pair, &.{ arm, "profile_hash" });
        try self.check(pair, &.{ arm, "expected_profile_hash" });
    }
};

fn receiptValue(doc: std.json.Value, keys: []const Text) !?std.json.Value {
    var value = doc;
    for (keys) |key| {
        if (value != .object) return error.InvalidReceipt;
        value = value.object.get(key) orelse return null;
    }
    return value;
}

fn receiptField(doc: std.json.Value, keys: []const Text) !?Text {
    const value = try receiptValue(doc, keys) orelse return null;
    return if (value == .string) value.string else error.InvalidReceipt;
}
