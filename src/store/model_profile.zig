//! Private per-route storage. The binding rename is the activation point.
//! Readers never lock, create, repair or consult pending intents.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const eql = std.mem.eql;
const m = @import("hanu_model");
const ov = m.prompt_overlay;
const fs = @import("files.zig");
const private = @import("private.zig");
const signals = @import("signals.zig");
const journal = @import("journal.zig");
pub const schema = m.model_profile;
const Binding = schema.BindingRecord;
const Intent = schema.SwitchIntent;
const Event = schema.HistoryPayload;
const Envelope = schema.HistoryEnvelope;
const Memory = schema.MemorySnapshot;
const Observations = schema.ObservationsSnapshot;
const global = schema.global_scope;

fn readJson(comptime T: type, a: A, io: Io, dir: Io.Dir, name: Text) !T {
    const limit = if (T == Memory) schema.max_memory_bytes else schema.max_history_record_bytes;
    const bytes = try private.readBytes(a, io, dir, name, limit);
    defer a.free(bytes);
    return schema.decode(T, a, bytes);
}

fn readOptionalJson(comptime T: type, a: A, io: Io, dir: Io.Dir, name: Text) !?T {
    return readJson(T, a, io, dir, name) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn newId(a: A, io: Io) !Text {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    return a.dupe(u8, &std.fmt.bytesToHex(nonce, .lower));
}

const Target = struct {
    route_key: Text,
    scope: Text,
    role: m.Role,
    note: ?Text = null,

    fn from(req: anytype) Target {
        return .{ .route_key = req.route_key, .scope = req.scope, .role = req.role, .note = req.note };
    }

    fn matches(self: Target, b: Binding) bool {
        return self.role == b.role and eql(u8, self.route_key, b.route_key) and eql(u8, self.scope, b.scope);
    }

    fn dir(self: Target, io: Io, model: Io.Dir, create: bool) !Io.Dir {
        if (!schema.validScope(self.scope)) return error.InvalidScope;
        const bindings = try private.subdir(io, model, "bindings", create);
        defer bindings.close(io);
        return private.subdir(io, bindings, self.scope, create);
    }

    fn name(self: Target, comptime suffix: Text) Text {
        return switch (self.role) {
            inline else => |role| @tagName(role) ++ suffix,
        };
    }

    fn current(self: Target, a: A, io: Io, dir_fd: Io.Dir) !?Binding {
        const b = try readOptionalJson(Binding, a, io, dir_fd, self.name(".json")) orelse return null;
        if (!self.matches(b)) return error.InvalidBinding;
        return b;
    }
};

pub fn readBinding(a: A, io: Io, root: Io.Dir, route: Text, scope: Text, role: m.Role) !?Binding {
    if (!schema.validScope(scope)) return error.InvalidScope;
    const target: Target = .{ .route_key = route, .scope = scope, .role = role };
    const model = private.modelDir(io, root, route, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer model.close(io);
    const dir = target.dir(io, model, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    return target.current(a, io, dir);
}

pub const ResolvedProfile = struct {
    overlay: ?ov.Overlay = null,
    binding: ?Binding = null,
    warning: ?Text = null,
};

fn loadProfile(gpa: A, a: A, io: Io, model: Io.Dir, hash: Text, role: m.Role) !ov.Overlay {
    if (!schema.validHash(hash)) return error.InvalidHash;
    const profiles = try private.openDir(io, model, "profiles");
    defer profiles.close(io);
    const dir = try private.openDir(io, profiles, hash);
    defer dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const manifest = try readJson(schema.ProfileManifest, tmp, io, dir, "manifest.json");
    const bytes = try private.readBytes(tmp, io, dir, "profile.json", ov.max_bytes);
    const profile = try ov.parse(a, bytes);
    errdefer profile.deinit(a);
    if (!eql(u8, manifest.profile_hash, hash) or !eql(u8, &try ov.profileHash(tmp, profile), hash)) return error.ProfileHashMismatch;
    if (manifest.role != profile.role or manifest.base_prompt_version != profile.base_prompt_version) return error.InvalidManifest;
    try ov.checkCompatibility(profile, role);
    return profile;
}

fn resolveBinding(gpa: A, a: A, io: Io, root: Io.Dir, b: Binding) !ResolvedProfile {
    const hash = b.profile_hash orelse return .{ .binding = b };
    const model = try private.modelDir(io, root, b.route_key, false);
    defer model.close(io);
    return .{ .binding = b, .overlay = try loadProfile(gpa, a, io, model, hash, b.role) };
}

fn fallback(a: A, err: anyerror) !ResolvedProfile {
    return switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => .{ .warning = try a.print("Invalid active model profile ({s}); using base prompt", .{@errorName(err)}) },
    };
}

/// Absence alone permits inheritance. An explicit pin or a broken project
/// binding must never silently activate the global profile.
pub fn resolveActive(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, project: ?Text, role: m.Role) !ResolvedProfile {
    if (!schema.validHash(route)) return error.InvalidRouteKey;
    if (project) |key| if (!schema.validHash(key)) return error.InvalidProjectKey;
    for (0..4) |_| {
        if (project) |key| {
            const local = readBinding(a, io, root, route, key, role) catch |err| return fallback(a, err);
            if (local) |b| return resolveBinding(gpa, a, io, root, b) catch |err| return fallback(a, err);
        }
        const inherited = readBinding(a, io, root, route, global, role) catch |err| return fallback(a, err);
        const active = resolveBinding(gpa, a, io, root, inherited orelse return .{}) catch |err| return fallback(a, err);
        // A pin can precede a concurrent global promotion. Inheritance is
        // safe only if the project is still unbound after the global load.
        if (project) |key| {
            const local = readBinding(a, io, root, route, key, role) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => continue,
            };
            if (local != null) continue;
        }
        return active;
    }
    return fallback(a, error.BindingChanged);
}

/// Publish the pair as a unit. A concurrent writer may have won with other
/// evidence for the same content. Never replace that winner; verify it below.
fn saveProfile(gpa: A, a: A, io: Io, model: Io.Dir, req: PromoteRequest, op_id: Text, now: i64) !Text {
    const bytes = try std.json.Stringify.valueAlloc(a, req.overlay, .{});
    const profile = try ov.parse(a, bytes);
    try ov.checkCompatibility(profile, req.role);
    const hash = try a.dupe(u8, &try ov.profileHash(gpa, profile));
    const manifest = try schema.encode(a, schema.ProfileManifest{
        .profile_hash = hash,
        .base_prompt_version = profile.base_prompt_version,
        .role = req.role,
        .created_ts_ms = now,
        .note = req.note,
        .receipt_ref = req.receipt_id,
    });
    const profiles = try private.createDirIfMissing(io, model, "profiles");
    defer profiles.close(io);
    const staging = try a.print(".tmp-{s}", .{op_id});
    try profiles.createDir(io, staging, @import("hanu_ownership").private_dir);
    defer profiles.deleteTree(io, staging) catch {};
    const dir = try private.openDir(io, profiles, staging);
    defer dir.close(io);
    try fs.create(io, dir, "profile.json", bytes);
    try fs.create(io, dir, "manifest.json", manifest);
    profiles.renamePreserve(staging, profiles, hash, io) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try fs.syncDir(profiles);
    _ = try loadProfile(gpa, a, io, model, hash, req.role);
    return hash;
}

// A single streaming reader serves append-time deduplication, revision lookup
// and inspection. Only selected records survive the per-line scratch arena.
const HistoryScan = struct {
    route: Text,
    candidate: ?Event = null,
    duplicate: ?void = null,
    target: ?Target = null,
    rev: u64 = 0,
    arena: ?A = null,
    events: std.ArrayList(Event) = .empty,

    pub fn scanFile(self: *HistoryScan, gpa: A, io: Io, file: Io.File, active: bool) !u64 {
        const size = try file.length(io);
        if (size > schema.max_history_segment_bytes) return error.CorruptHistory;
        var lines: journal.Lines = .{ .file = file, .limit = size };
        defer lines.scratch.deinit(gpa);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        var good: u64 = 0;
        while (try lines.next(gpa, io)) |line| {
            _ = scratch.reset(.retain_capacity);
            const tmp = scratch.allocator();
            const env = try Envelope.decode(if (self.target == null) self.arena orelse tmp else tmp, line);
            const event = env.payload;
            if (!eql(u8, self.route, event.routeKey())) return error.CorruptHistory;
            good += line.len + 1;
            if (self.candidate) |candidate| {
                if (!eql(u8, candidate.opId(), event.opId())) continue;
                const hash = (try Envelope.computeHash(tmp, env.v, candidate)).hex();
                if (!eql(u8, env.hash, &hash)) return error.ConflictingOperation;
                // Recovery may have found a complete line written just before a crash.
                if (active) try file.sync(io);
                self.duplicate = {};
                continue;
            }
            if (self.target) |target| {
                const b = event.activation() orelse continue;
                if (!target.matches(b) or self.rev != b.rev) continue;
                if (self.events.items.len != 0) return error.CorruptHistory;
            }
            const a = self.arena.?;
            try self.events.append(a, if (self.target == null) event else (try Envelope.decode(a, line)).payload);
        }
        if (!active and good != size) return error.CorruptHistory;
        return good;
    }

    // Segments are sorted with the optional active log last. Its creation
    // alone isn't a rotation; compare the count and high-water mark of sealed logs.
    fn rotation(segments: []const private.SegmentInfo) struct { count: usize, max_seq: u64 } {
        var count = segments.len;
        if (count != 0 and segments[count - 1].seq == null) count -= 1;
        return .{ .count = count, .max_seq = if (count == 0) 0 else segments[count - 1].seq.? };
    }

    fn read(self: *HistoryScan, gpa: A, io: Io, root: Io.Dir) ![]const Event {
        const model = private.modelDir(io, root, self.route, false) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer model.close(io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        attempt: for (0..4) |_| {
            _ = scratch.reset(.retain_capacity);
            self.events.clearRetainingCapacity();
            const before = try private.listSegments(tmp, io, model, "history");
            for (before) |seg| {
                const file = private.openFd(io, model, seg.name, .read) catch |err| {
                    // Between rename and recreation the active name can be absent.
                    if (seg.seq == null and err == error.FileNotFound) continue :attempt;
                    return err;
                };
                defer file.close(io);
                _ = try self.scanFile(gpa, io, file, seg.seq == null);
            }
            const after = try private.listSegments(tmp, io, model, "history");
            if (std.meta.eql(rotation(before), rotation(after))) return self.events.items;
        }
        return error.HistoryChanged;
    }
};

fn appendHistory(gpa: A, io: Io, model: Io.Dir, event: Event) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const line = try Envelope.encode(tmp, event);
    var check: HistoryScan = .{ .route = event.routeKey(), .candidate = event };
    try private.appendSegmented(gpa, tmp, io, model, "history", line, schema.max_history_segment_bytes, &check);
}

pub fn readHistory(gpa: A, a: A, io: Io, root: Io.Dir, route: Text) ![]const Event {
    var scan: HistoryScan = .{ .route = route, .arena = a };
    return scan.read(gpa, io, root);
}

pub fn loadRevision(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, scope: Text, role: m.Role, rev: u64) !?ResolvedProfile {
    if (!schema.validScope(scope)) return error.InvalidScope;
    var scan: HistoryScan = .{ .route = route, .arena = a, .target = .{ .route_key = route, .scope = scope, .role = role }, .rev = rev };
    const events = try scan.read(gpa, io, root);
    if (events.len == 0) return null;
    return try resolveBinding(gpa, a, io, root, events[0].activation().?);
}

pub const PromoteRequest = struct {
    route_key: Text,
    scope: Text,
    role: m.Role,
    overlay: ov.Overlay,
    /// Compare against the effective binding, including inheritance. Revision
    /// zero denotes unbound base. New revisions always count locally.
    expected_rev: u64 = 0,
    expected_profile_hash: ?Text = null,
    expected_scope: ?Text = null,
    receipt_id: ?Text = null,
    note: ?Text = null,
};

pub const PinBaseRequest = Target;

pub const RevertRequest = struct {
    route_key: Text,
    scope: Text,
    role: m.Role,
    target_rev: u64,
    note: ?Text = null,
};

pub const SwitchReceipt = Binding;

pub fn promote(gpa: A, a: A, io: Io, root: Io.Dir, req: PromoteRequest) !SwitchReceipt {
    return switchProfile(gpa, a, io, root, req, null);
}

pub fn pinBase(gpa: A, a: A, io: Io, root: Io.Dir, req: PinBaseRequest) !SwitchReceipt {
    return switchProfile(gpa, a, io, root, req, null);
}

pub fn revert(gpa: A, a: A, io: Io, root: Io.Dir, req: RevertRequest) !SwitchReceipt {
    return switchProfile(gpa, a, io, root, req, null);
}

fn clearIntent(io: Io, dir: Io.Dir, name: Text) !void {
    try dir.deleteFile(io, name);
    try fs.syncDir(dir);
}

/// Never replay a rename. The operation ID in the binding tells us whether
/// to finish bookkeeping or discard a prepared but uncommitted intent.
fn recoverIntentLocked(gpa: A, a: A, io: Io, model: Io.Dir, dir: Io.Dir, target: Target) !?Binding {
    const current = try target.current(a, io, dir);
    const intent = try readOptionalJson(Intent, a, io, dir, target.name(".intent.json")) orelse return current;
    if (!target.matches(intent.binding())) return error.InvalidIntent;
    if (current) |b| if (eql(u8, b.op_id, intent.op_id)) {
        if (!eql(u8, try schema.encode(a, b), try schema.encode(a, intent.binding()))) return error.InvalidIntent;
        try appendHistory(gpa, io, model, intent.event());
    };
    try clearIntent(io, dir, target.name(".intent.json"));
    return current;
}

fn checkBaseline(gpa: A, a: A, io: Io, model: Io.Dir, req: PromoteRequest, baseline: ?Binding) !void {
    const b = baseline orelse {
        if (req.expected_rev != 0 or req.expected_profile_hash != null or req.expected_scope != null) return error.StaleBaseline;
        return;
    };
    if (req.expected_rev != b.rev or (req.expected_profile_hash == null) != (b.profile_hash == null)) return error.StaleBaseline;
    if (req.expected_profile_hash) |hash| if (!eql(u8, hash, b.profile_hash.?)) return error.StaleBaseline;
    if (req.expected_scope) |scope| if (!eql(u8, scope, b.scope)) return error.StaleBaseline;
    if (b.profile_hash) |hash| _ = try loadProfile(gpa, a, io, model, hash, b.role);
}

const CrashPoint = enum { intent, binding, history };

fn switchProfile(gpa: A, a: A, io: Io, root: Io.Dir, req: anytype, comptime stop: ?CrashPoint) !SwitchReceipt {
    const target = Target.from(req);
    if (!schema.validScope(target.scope)) return error.InvalidScope;
    const model = try private.modelDir(io, root, target.route_key, true);
    defer model.close(io);
    const dir = try target.dir(io, model, true);
    defer dir.close(io);
    const lock = try private.lock(io, dir, target.name(".lock"));
    defer lock.close(io);
    defer lock.unlock(io);
    const current = try recoverIntentLocked(gpa, a, io, model, dir, target);
    const prev_rev = if (current) |b| b.rev else 0;
    var intent: Intent = .{
        .op_id = try newId(a, io),
        .action = .pin_base,
        .route_key = target.route_key,
        .scope = target.scope,
        .role = target.role,
        .rev = try std.math.add(u64, prev_rev, 1),
        .prev_rev = prev_rev,
        .prev_kind = if (current) |b| b.kind else null,
        .prev_profile_hash = if (current) |b| b.profile_hash else null,
        .kind = .base,
        .note = target.note,
        .ts_ms = Io.Clock.real.now(io).toMilliseconds(),
    };
    // Only project -> global -> history lock nesting is permitted. Keep an
    // inherited source locked until publication so it cannot race approval.
    var source_lock: ?Io.File = null;
    defer if (source_lock) |file| {
        file.unlock(io);
        file.close(io);
    };
    if (@TypeOf(req) == PromoteRequest) {
        var baseline = current;
        if (current == null and !eql(u8, target.scope, global)) {
            var source = target;
            source.scope = global;
            const src = try source.dir(io, model, true);
            defer src.close(io);
            source_lock = try private.lock(io, src, source.name(".lock"));
            baseline = try recoverIntentLocked(gpa, a, io, model, src, source);
        }
        try checkBaseline(gpa, a, io, model, req, baseline);
        intent.action = .promote;
        intent.kind = .profile;
        intent.receipt_id = req.receipt_id;
        intent.profile_hash = try saveProfile(gpa, a, io, model, req, intent.op_id, intent.ts_ms);
    } else if (@TypeOf(req) == RevertRequest) {
        if (req.target_rev == 0 or req.target_rev > prev_rev) return error.RevisionNotFound;
        const old = try loadRevision(gpa, a, io, root, target.route_key, target.scope, target.role, req.target_rev) orelse return error.RevisionNotFound;
        intent.action = .revert;
        intent.target_rev = req.target_rev;
        intent.kind = old.binding.?.kind;
        intent.profile_hash = old.binding.?.profile_hash;
    }
    const next = intent.binding();
    const bytes = try schema.encode(a, next);
    // Even escaped notes must fit the eventual checksummed event before activation.
    a.free(try Envelope.encode(a, intent.event()));
    try fs.atomic(io, dir, target.name(".intent.json"), try schema.encode(a, intent));
    if (stop == .intent) return error.SimulatedCrash;
    try fs.atomic(io, dir, target.name(".json"), bytes);
    if (stop == .binding) return error.SimulatedCrash;
    try appendHistory(gpa, io, model, intent.event());
    if (stop == .history) return error.SimulatedCrash;
    try clearIntent(io, dir, target.name(".intent.json"));
    return next;
}

fn readSnapshot(comptime T: type, a: A, io: Io, model: Io.Dir, route: Text) !?T {
    const name = if (T == Memory) "memory.json" else "observations.json";
    const result = try readOptionalJson(T, a, io, model, name) orelse return null;
    if (!eql(u8, result.route_key, route)) return error.RouteMismatch;
    return result;
}

fn inspectSnapshot(comptime T: type, a: A, io: Io, root: Io.Dir, route: Text) !?T {
    const model = private.modelDir(io, root, route, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer model.close(io);
    return readSnapshot(T, a, io, model, route);
}

/// Readers see either the old or new complete snapshot without creating a lock.
pub fn readMemory(a: A, io: Io, root: Io.Dir, route: Text) !?Memory {
    return inspectSnapshot(Memory, a, io, root, route);
}

pub fn upsertMemoryEntry(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, entry: schema.MemoryEntry) !Memory {
    try entry.validate();
    return editMemory(gpa, a, io, root, route, .{ .upsert = entry });
}

pub fn obsoleteMemoryEntry(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, id: Text) !Memory {
    return editMemory(gpa, a, io, root, route, .{ .obsolete = id });
}

pub fn setRoutingSummary(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, summary: ?Text) !Memory {
    return editMemory(gpa, a, io, root, route, .{ .routing_summary = summary });
}

const MemoryEdit = union(schema.MemoryAction) { upsert: schema.MemoryEntry, obsolete: Text, routing_summary: ?Text };

const memory_intent = "memory.intent.json";

// The snapshot rename commits the edit. Never replay a prepared snapshot:
// only finish its history entry if the bytes on disk match the intent.
fn recoverMemoryLocked(gpa: A, a: A, io: Io, model: Io.Dir, route: Text) !void {
    const intent = try readOptionalJson(schema.MemoryUpdate, a, io, model, memory_intent) orelse return;
    if (!eql(u8, intent.route_key, route)) return error.InvalidIntent;
    const bytes = private.readBytes(a, io, model, "memory.json", schema.max_memory_bytes) catch |err| switch (err) {
        error.FileNotFound => return clearIntent(io, model, memory_intent),
        else => return err,
    };
    defer a.free(bytes);
    if (eql(u8, &m.BlobHash.of(bytes).hex(), intent.snapshot_hash)) {
        try appendHistory(gpa, io, model, .{ .memory_update = intent });
    }
    try clearIntent(io, model, memory_intent);
}

fn editMemory(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, edit: MemoryEdit) !Memory {
    const model = try private.modelDir(io, root, route, true);
    defer model.close(io);
    const lock = try private.lock(io, model, "memory.lock");
    defer lock.close(io);
    defer lock.unlock(io);
    try recoverMemoryLocked(gpa, a, io, model, route);
    var snapshot = try readSnapshot(Memory, a, io, model, route) orelse Memory{ .route_key = route, .updated_ts_ms = 0, .entries = &.{} };
    // Even identical edits in one millisecond must have different commit hashes.
    snapshot.updated_ts_ms = @max(Io.Clock.real.now(io).toMilliseconds(), try std.math.add(i64, snapshot.updated_ts_ms, 1));
    const id = switch (edit) {
        .upsert => |entry| entry.id,
        .obsolete => |key| key,
        .routing_summary => null,
    };
    if (id) |key| {
        var i: usize = 0;
        while (i < snapshot.entries.len and std.mem.lessThan(u8, snapshot.entries[i].id, key)) i += 1;
        const found = i < snapshot.entries.len and eql(u8, snapshot.entries[i].id, key);
        if (!found and edit == .obsolete) return error.MemoryEntryNotFound;
        var entries: std.ArrayList(schema.MemoryEntry) = .empty;
        try entries.appendSlice(a, snapshot.entries);
        if (edit == .obsolete) {
            entries.items[i].status = .obsolete;
            entries.items[i].last_reviewed_ts_ms = snapshot.updated_ts_ms;
        } else if (found) {
            entries.items[i] = edit.upsert;
        } else try entries.insert(a, i, edit.upsert);
        snapshot.entries = entries.items;
    } else snapshot.routing_summary = edit.routing_summary;
    const bytes = try schema.encode(a, snapshot);
    const digest = m.BlobHash.of(bytes).hex();
    const event: Event = .{ .memory_update = .{
        .route_key = route,
        .op_id = try newId(a, io),
        .ts_ms = snapshot.updated_ts_ms,
        .action = std.meta.activeTag(edit),
        .entry_id = id,
        .snapshot_hash = &digest,
    } };
    a.free(try Envelope.encode(a, event));
    try fs.atomic(io, model, memory_intent, try schema.encode(a, event.memory_update));
    try fs.atomic(io, model, "memory.json", bytes);
    try appendHistory(gpa, io, model, event);
    try clearIntent(io, model, memory_intent);
    return snapshot;
}

pub fn readObservations(a: A, io: Io, root: Io.Dir, route: Text) !?Observations {
    return inspectSnapshot(Observations, a, io, root, route);
}

pub fn rebuildObservations(gpa: A, a: A, io: Io, root: Io.Dir, route: Text, secrets: signals.RedactSecrets) !Observations {
    if (!schema.validHash(route)) return error.InvalidRouteKey;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const report = try signals.mine(gpa, tmp, io, root, .{ .scope = .all, .model = route, .secrets = secrets });
    var snapshot: Observations = .{
        .route_key = try a.dupe(u8, route),
        .rebuilt_ts_ms = Io.Clock.real.now(io).toMilliseconds(),
        .signal_algo_version = report.signal_algo_version,
        .included_segments = report.included_segments,
        .omitted_segments = report.omitted_segments,
        .truncated = report.truncated,
        .coverage_start_ms = report.coverage_start_ms,
        .coverage_end_ms = report.coverage_end_ms,
    };
    // A model filter can also match an alias. Only count this exact route.
    for (report.strata) |row| {
        if (row.run_purpose != .normal or !eql(u8, row.route_key orelse continue, route)) continue;
        snapshot.everyday_episodes += row.outcome.episodes;
        snapshot.accepted += row.outcome.accepted;
        snapshot.rejected += row.outcome.rejected;
        snapshot.fb_up += row.outcome.ratings.up;
        snapshot.fb_down += row.outcome.ratings.down;
        snapshot.low_friction_episodes += row.friction.low_friction_episodes;
    }
    for (report.drift) |d| if (eql(u8, d.route_key, route)) {
        snapshot.drift_hint = d.drift_hint;
        snapshot.distinct_fingerprints = d.distinct_fingerprints.len;
        break;
    };
    const model = try private.modelDir(io, root, route, true);
    defer model.close(io);
    try fs.atomic(io, model, "observations.json", try schema.encode(tmp, snapshot));
    return snapshot;
}

pub const ModelSummary = struct {
    route_key: Text,
    route: ?m.user_feedback.RouteDescriptor,
    observations: ?Observations,
    active_entries: usize = 0,
    obsolete_entries: usize = 0,
    routing_summary: ?Text = null,

    fn less(_: void, lhs: ModelSummary, rhs: ModelSummary) bool {
        return std.mem.lessThan(u8, lhs.route_key, rhs.route_key);
    }
};

pub fn listModelSummaries(gpa: A, a: A, io: Io, root: Io.Dir) ![]const ModelSummary {
    const models = private.openDir(io, root, "models") catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer models.close(io);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var result: std.ArrayList(ModelSummary) = .empty;
    var it = models.iterate();
    while (try it.next(io)) |entry| {
        if (!schema.validHash(entry.name)) continue;
        _ = scratch.reset(.retain_capacity);
        const key = try a.dupe(u8, entry.name);
        var summary: ModelSummary = .{
            .route_key = key,
            .route = try private.readRoute(a, io, root, key),
            .observations = try readObservations(a, io, root, key),
        };
        if (try readMemory(scratch.allocator(), io, root, key)) |memory| {
            if (memory.routing_summary) |text| summary.routing_summary = try a.dupe(u8, text);
            for (memory.entries) |item| switch (item.status) {
                .active => summary.active_entries += 1,
                .obsolete => summary.obsolete_entries += 1,
            };
        }
        try result.append(a, summary);
    }
    std.mem.sort(ModelSummary, result.items, {}, ModelSummary.less);
    return result.items;
}

test "intent recovery aborts before rename and commits history exactly once after rename" {
    const t = std.testing;
    const route = &@as([64]u8, @splat('a'));
    const req: PromoteRequest = .{
        .route_key = route,
        .scope = global,
        .role = .agent,
        .overlay = .{ .role = .agent, .base_prompt_version = m.prompt.base_prompt_version },
    };
    inline for (.{ CrashPoint.intent, CrashPoint.binding, CrashPoint.history }) |point| {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try t.expectError(error.SimulatedCrash, switchProfile(t.allocator, a, t.io, tmp.dir, req, point));
        const model = try private.modelDir(t.io, tmp.dir, route, false);
        defer model.close(t.io);
        const path = "bindings/global/agent.intent.json";
        const active = try resolveActive(t.allocator, a, t.io, tmp.dir, route, null, .agent);
        try t.expectEqual(point != .intent, active.overlay != null);
        _ = try model.statFile(t.io, path, .{});
        try t.expectEqual(@as(usize, @intFromBool(point == .history)), (try readHistory(t.allocator, a, t.io, tmp.dir, route)).len);
        if (point == .intent) {
            const pin = try pinBase(t.allocator, a, t.io, tmp.dir, .{ .route_key = route, .scope = global, .role = .agent });
            try t.expectEqual(1, pin.rev);
        } else {
            // Recovery precedes the new operation's baseline comparison.
            try t.expectError(error.StaleBaseline, promote(t.allocator, a, t.io, tmp.dir, req));
        }
        const history = try readHistory(t.allocator, a, t.io, tmp.dir, route);
        try t.expectEqual(1, history.len);
        if (point == .intent) try t.expect(history[0] == .pin_base) else try t.expectEqualStrings(active.binding.?.op_id, history[0].promote.op_id);
        try t.expectError(error.FileNotFound, model.statFile(t.io, path, .{}));
    }
}

test "history repairs only torn active tails and deduplicates across rotation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const route = &@as([64]u8, @splat('b'));
    const model = try private.modelDir(t.io, tmp.dir, route, true);
    defer model.close(t.io);
    const event: Event = .{ .experiment = .{
        .op_id = "e1",
        .ts_ms = 1,
        .route_key = route,
        .scope = global,
        .role = .agent,
        .receipt_id = "r1",
        .verdict = .fail,
    } };
    const line = try Envelope.encode(a, event);
    try fs.create(t.io, model, "history.jsonl", try a.print("{s}\n{{", .{line}));
    var second = event;
    second.experiment.op_id = "e2";
    var check: HistoryScan = .{ .route = route, .candidate = second };
    try private.appendSegmented(t.allocator, a, t.io, model, "history", try Envelope.encode(a, second), line.len + 1, &check);
    try t.expectEqual(line.len + 1, (try model.statFile(t.io, "history.000001.jsonl", .{})).size);
    try appendHistory(t.allocator, t.io, model, event);
    const history = try readHistory(t.allocator, a, t.io, tmp.dir, route);
    try t.expectEqual(2, history.len);
    try t.expectEqualDeep(event, history[0]);
    try t.expectEqualDeep(second, history[1]);
}
