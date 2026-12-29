//! Versioned model adaptations. Only an overlay contributes to the prompt digest;
//! evidence, assessments and activation revisions have separate identities.
const std = @import("std");
const m = @import("types.zig");
const overlay = @import("prompt_overlay.zig");
const uf = @import("user_feedback.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const eql = std.mem.eql;

pub const schema_version = 1;
pub const max_memory_bytes = 256 * 1024;
pub const max_memory_entries = 256;
pub const max_history_segment_bytes = 16 * 1024 * 1024;
pub const max_history_record_bytes = 8 * 1024;
pub const global_scope = "global";

pub fn validHash(s: Text) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

pub fn validScope(s: Text) bool {
    return eql(u8, s, global_scope) or validHash(s);
}

pub const ProfileManifest = struct {
    version: u32 = schema_version,
    profile_hash: Text,
    base_prompt_version: u32,
    role: m.Role,
    created_ts_ms: i64,
    note: ?Text = null,
    receipt_ref: ?Text = null,

    pub const jsonStringify = uf.writeNonNullFields;

    pub fn validate(self: ProfileManifest) !void {
        if (self.version != schema_version) return error.UnsupportedSchemaVersion;
        if (!validHash(self.profile_hash) or self.base_prompt_version == 0) return error.InvalidManifest;
        if (self.receipt_ref) |ref| if (!overlay.validEvidenceRef(ref)) return error.InvalidManifest;
        if (self.note) |note| try uf.validateNote(note);
    }
};

pub const BindingKind = enum { profile, base };

fn validContent(kind: BindingKind, hash: ?Text) bool {
    return switch (kind) {
        .profile => validHash(hash orelse return false),
        .base => hash == null,
    };
}

pub const BindingRecord = struct {
    version: u32 = schema_version,
    route_key: Text,
    scope: Text,
    role: m.Role,
    rev: u64,
    op_id: Text,
    kind: BindingKind,
    profile_hash: ?Text = null,
    updated_ts_ms: i64,
    receipt_id: ?Text = null,
    reverted_from_rev: ?u64 = null,
    note: ?Text = null,

    pub const jsonStringify = uf.writeNonNullFields;

    pub fn validate(self: BindingRecord) !void {
        if (self.version != schema_version) return error.UnsupportedSchemaVersion;
        if (!validHash(self.route_key) or !validScope(self.scope) or !uf.validId(self.op_id) or
            self.rev == 0 or !validContent(self.kind, self.profile_hash)) return error.InvalidBinding;
        if (self.reverted_from_rev) |rev| if (rev == 0 or rev >= self.rev) return error.InvalidBinding;
        if (self.receipt_id) |id| if (!uf.validId(id)) return error.InvalidBinding;
        if (self.note) |note| try uf.validateNote(note);
    }
};

pub const SwitchIntent = struct {
    version: u32 = schema_version,
    op_id: Text,
    action: enum { promote, revert, pin_base },
    route_key: Text,
    scope: Text,
    role: m.Role,
    rev: u64,
    prev_rev: u64,
    prev_kind: ?BindingKind = null,
    prev_profile_hash: ?Text = null,
    kind: BindingKind,
    profile_hash: ?Text = null,
    target_rev: ?u64 = null,
    receipt_id: ?Text = null,
    note: ?Text = null,
    ts_ms: i64,

    pub const jsonStringify = uf.writeNonNullFields;

    pub fn binding(self: SwitchIntent) BindingRecord {
        return .{
            .version = self.version,
            .route_key = self.route_key,
            .scope = self.scope,
            .role = self.role,
            .rev = self.rev,
            .op_id = self.op_id,
            .kind = self.kind,
            .profile_hash = self.profile_hash,
            .updated_ts_ms = self.ts_ms,
            .receipt_id = self.receipt_id,
            .reverted_from_rev = self.target_rev,
            .note = self.note,
        };
    }

    pub fn validate(self: SwitchIntent) !void {
        try self.binding().validate();
        if (self.prev_rev != self.rev - 1 or (self.prev_kind == null) != (self.prev_rev == 0)) return error.InvalidIntent;
        if (!validContent(self.prev_kind orelse .base, self.prev_profile_hash)) return error.InvalidIntent;
        if ((self.action == .revert) != (self.target_rev != null) or
            (self.action == .promote and self.kind != .profile) or
            (self.action == .pin_base and self.kind != .base)) return error.InvalidIntent;
    }

    pub fn event(self: SwitchIntent) HistoryPayload {
        return switch (self.action) {
            inline else => |action| @unionInit(HistoryPayload, @tagName(action), self),
        };
    }
};

pub const MemoryStatus = enum { active, obsolete };
pub const MemoryEntry = struct {
    id: Text,
    scope: Text,
    task_family: Text,
    hypothesis: Text,
    status: MemoryStatus = .active,
    supporting_refs: []const Text,
    contrary_refs: []const Text,
    supporting_projects: []const Text,
    sample_count: u64,
    confidence_rationale: Text,
    last_reviewed_ts_ms: i64,

    pub fn validate(self: MemoryEntry) !void {
        if (!uf.validId(self.id) or !validScope(self.scope) or !overlay.validRuleText(self.task_family) or
            !overlay.validRuleText(self.hypothesis) or !overlay.validRuleText(self.confidence_rationale) or
            self.supporting_refs.len == 0 or self.sample_count == 0) return error.InvalidMemoryEntry;
        for ([_][]const Text{ self.supporting_refs, self.contrary_refs }) |refs| {
            for (refs) |ref| if (!overlay.validEvidenceRef(ref)) return error.InvalidMemoryEntry;
        }
        var distinct = false;
        for (self.supporting_projects) |key| {
            if (!validHash(key)) return error.InvalidMemoryEntry;
            if (!eql(u8, self.supporting_projects[0], key)) distinct = true;
        }
        if (eql(u8, self.scope, global_scope) and !distinct) return error.InsufficientProjectSupport;
    }
};

pub const MemorySnapshot = struct {
    version: u32 = schema_version,
    route_key: Text,
    updated_ts_ms: i64,
    entries: []const MemoryEntry,
    routing_summary: ?Text = null,

    pub const jsonStringify = uf.writeNonNullFields;

    pub fn validate(self: MemorySnapshot) !void {
        if (self.version != schema_version) return error.UnsupportedSchemaVersion;
        if (!validHash(self.route_key)) return error.InvalidRouteKey;
        if (self.entries.len > max_memory_entries) return error.MemoryTooLarge;
        if (self.routing_summary) |summary| if (!overlay.validRuleText(summary)) return error.InvalidRoutingSummary;
        for (self.entries, 0..) |entry, i| {
            try entry.validate();
            if (i != 0 and !std.mem.lessThan(u8, self.entries[i - 1].id, entry.id)) return error.InvalidMemoryOrder;
        }
        // Count escaped JSON, including defaulted fields, without allocating
        // a potentially oversized snapshot just to discover it cannot fit.
        var buf: [512]u8 = undefined;
        var sink = std.Io.Writer.Discarding.init(&buf);
        std.json.Stringify.value(self, .{}, &sink.writer) catch unreachable;
        if (sink.fullCount() > max_memory_bytes) return error.MemoryTooLarge;
    }
};

pub const ObservationsSnapshot = struct {
    version: u32 = schema_version,
    route_key: Text,
    rebuilt_ts_ms: i64,
    signal_algo_version: u32,
    included_segments: usize,
    omitted_segments: usize,
    truncated: bool,
    coverage_start_ms: ?i64 = null,
    coverage_end_ms: ?i64 = null,
    everyday_episodes: u64 = 0,
    accepted: u64 = 0,
    rejected: u64 = 0,
    fb_up: u64 = 0,
    fb_down: u64 = 0,
    low_friction_episodes: u64 = 0,
    drift_hint: bool = false,
    distinct_fingerprints: usize = 0,

    pub const jsonStringify = uf.writeNonNullFields;

    pub fn validate(self: ObservationsSnapshot) !void {
        if (self.version != schema_version) return error.UnsupportedSchemaVersion;
        if (!validHash(self.route_key)) return error.InvalidRouteKey;
        if (self.signal_algo_version == 0 or self.accepted > self.everyday_episodes or
            self.rejected > self.everyday_episodes - self.accepted or self.low_friction_episodes > self.everyday_episodes or
            (self.coverage_start_ms != null and self.coverage_end_ms != null and self.coverage_start_ms.? > self.coverage_end_ms.?)) return error.InvalidObservations;
    }
};

pub const MemoryAction = enum { upsert, obsolete, routing_summary };
pub const MemoryUpdate = struct {
    op_id: Text,
    route_key: Text,
    ts_ms: i64,
    action: MemoryAction,
    entry_id: ?Text = null,
    snapshot_hash: Text,

    pub const jsonStringify = uf.writeNonNullFields;
};

pub const Experiment = struct {
    op_id: Text,
    route_key: Text,
    scope: Text,
    role: m.Role,
    ts_ms: i64,
    receipt_id: Text,
    verdict: enum { pass, fail, inconclusive, invalid, rejected },
    baseline_hash: ?Text = null,
    candidate_hash: ?Text = null,
    note: ?Text = null,

    pub const jsonStringify = uf.writeNonNullFields;
};

pub const HistoryPayload = union(enum) {
    promote: SwitchIntent,
    revert: SwitchIntent,
    pin_base: SwitchIntent,
    memory_update: MemoryUpdate,
    experiment: Experiment,

    pub fn opId(self: HistoryPayload) Text {
        return switch (self) {
            inline else => |r| r.op_id,
        };
    }

    pub fn routeKey(self: HistoryPayload) Text {
        return switch (self) {
            inline else => |r| r.route_key,
        };
    }

    pub fn activation(self: HistoryPayload) ?BindingRecord {
        return switch (self) {
            .promote, .revert, .pin_base => |s| s.binding(),
            else => null,
        };
    }

    pub fn validate(self: HistoryPayload) !void {
        if (!uf.validId(self.opId()) or !validHash(self.routeKey())) return error.InvalidHistory;
        switch (self) {
            .promote, .revert, .pin_base => |s| {
                if (std.meta.activeTag(self) != std.meta.activeTag(s.event())) return error.InvalidHistory;
                try s.validate();
            },
            .memory_update => |r| {
                if (!validHash(r.snapshot_hash) or (r.entry_id == null) != (r.action == .routing_summary)) return error.InvalidHistory;
                if (r.entry_id) |id| if (!uf.validId(id)) return error.InvalidHistory;
            },
            .experiment => |r| {
                if (!validScope(r.scope) or !uf.validId(r.receipt_id)) return error.InvalidHistory;
                if (r.baseline_hash) |hash| if (!validHash(hash)) return error.InvalidHistory;
                if (r.candidate_hash) |hash| if (!validHash(hash)) return error.InvalidHistory;
                if (r.note) |note| try uf.validateNote(note);
            },
        }
    }
};

pub const HistoryEnvelope = struct {
    v: u32 = schema_version,
    hash: Text,
    payload: HistoryPayload,

    pub fn computeHash(a: A, v: u32, payload: HistoryPayload) !m.BlobHash {
        const bytes = try std.json.Stringify.valueAlloc(a, .{ .v = v, .payload = payload }, .{});
        defer a.free(bytes);
        return m.BlobHash.of(bytes);
    }

    /// One checksummed record, excluding the JSONL newline.
    pub fn encode(a: A, payload: HistoryPayload) !Text {
        try payload.validate();
        const hash = (try computeHash(a, schema_version, payload)).hex();
        return boundedJson(a, HistoryEnvelope{ .hash = &hash, .payload = payload });
    }

    pub fn decode(a: A, line: Text) !HistoryEnvelope {
        const env = try parse(HistoryEnvelope, a, line);
        if (env.v != schema_version) return error.UnsupportedSchemaVersion;
        try env.payload.validate();
        const hash = (try computeHash(a, env.v, env.payload)).hex();
        if (!eql(u8, &hash, env.hash)) return error.RecordHashMismatch;
        return env;
    }
};

fn checkSize(comptime T: type, len: usize) !void {
    if (T == MemorySnapshot) {
        if (len > max_memory_bytes) return error.MemoryTooLarge;
    } else if (len > max_history_record_bytes) return error.RecordTooLarge;
}

fn boundedJson(a: A, value: anytype) !Text {
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
    errdefer a.free(bytes);
    try checkSize(@TypeOf(value), bytes.len);
    return bytes;
}

pub fn encode(a: A, value: anytype) !Text {
    try value.validate();
    return boundedJson(a, value);
}

/// Decode into an arena. Strictly distinguish names, integer lexemes, arrays
/// and strings: std.json's typed decoder alone accepts numeric enum tags,
/// quoted integers and byte arrays in place of strings.
pub fn decode(comptime T: type, a: A, bytes: Text) !T {
    const value = try parse(T, a, bytes);
    try value.validate();
    return value;
}

fn parse(comptime T: type, a: A, bytes: Text) !T {
    try checkSize(T, bytes.len);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .parse_numbers = false });
    return strict(T, a, root);
}

fn strict(comptime T: type, a: A, v: std.json.Value) !T {
    if (T == Text) return if (v == .string) v.string else error.UnexpectedToken;
    switch (@typeInfo(T)) {
        .optional => |opt| return if (v == .null) null else try strict(opt.child, a, v),
        .bool => return if (v == .bool) v.bool else error.UnexpectedToken,
        .int => return if (v == .number_string) std.fmt.parseInt(T, v.number_string, 10) else error.UnexpectedToken,
        .@"enum" => {
            if (v != .string) return error.InvalidEnumTag;
            return std.meta.stringToEnum(T, v.string) orelse error.InvalidEnumTag;
        },
        .pointer => |ptr| {
            if (v != .array) return error.UnexpectedToken;
            if (ptr.child == MemoryEntry and v.array.items.len > max_memory_entries) return error.MemoryTooLarge;
            const out = try a.alloc(ptr.child, v.array.items.len);
            for (out, v.array.items) |*item, raw| item.* = try strict(ptr.child, a, raw);
            return out;
        },
        .@"union" => |info| {
            if (v != .object or v.object.count() != 1) return error.UnexpectedToken;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (v.object.get(name)) |raw| return @unionInit(T, name, try strict(Field, a, raw));
            }
            return error.UnknownField;
        },
        .@"struct" => |info| {
            if (v != .object) return error.UnexpectedToken;
            var out: T = undefined;
            var seen: usize = 0;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (v.object.get(name)) |raw| {
                    @field(out, name) = try strict(Field, a, raw);
                    seen += 1;
                } else if (comptime eql(u8, name, "version") or eql(u8, name, "v")) {
                    return error.MissingField;
                } else @field(out, name) = attrs.defaultValue(Field) orelse return error.MissingField;
            }
            if (seen != v.object.count()) return error.UnknownField;
            return out;
        },
        else => @compileError("unsupported profile field " ++ @typeName(T)),
    }
}

pub const RuleDiff = struct {
    added: []const overlay.Rule,
    removed: []const overlay.Rule,
    changed: []const Change,
    byte_delta: isize,

    pub const Change = struct { before: overlay.Rule, after: overlay.Rule, from: usize, to: usize };

    pub fn deinit(self: RuleDiff, a: A) void {
        a.free(self.added);
        a.free(self.removed);
        a.free(self.changed);
    }
};

fn find(rules: []const overlay.Rule, id: Text) ?usize {
    for (rules, 0..) |r, i| if (eql(u8, r.id, id)) return i;
    return null;
}

/// Compare active rule content, not evidence metadata. Report reorders among
/// surviving rules without counting index shifts caused by insertions/deletions.
pub fn diffOverlays(a: A, before: ?overlay.Overlay, after: ?overlay.Overlay) !RuleDiff {
    const old = if (before) |ov| ov.rules else &.{};
    const new = if (after) |ov| ov.rules else &.{};
    if (old.len > overlay.max_rules or new.len > overlay.max_rules) return error.InvalidOverlay;
    var added: std.ArrayList(overlay.Rule) = .empty;
    defer added.deinit(a);
    var removed: std.ArrayList(overlay.Rule) = .empty;
    defer removed.deinit(a);
    var changed: std.ArrayList(RuleDiff.Change) = .empty;
    defer changed.deinit(a);
    var ranks: [overlay.max_rules]usize = undefined;
    for (old, 0..) |rule, i| {
        ranks[i] = i - removed.items.len;
        if (find(new, rule.id) == null) try removed.append(a, rule);
    }
    for (new, 0..) |rule, i| {
        const j = find(old, rule.id) orelse {
            try added.append(a, rule);
            continue;
        };
        if (ranks[j] != i - added.items.len or !eql(u8, old[j].text, rule.text))
            try changed.append(a, .{ .before = old[j], .after = rule, .from = j, .to = i });
    }
    const old_bytes: isize = if (before) |ov| @intCast(ov.textBytes()) else 0;
    const new_bytes: isize = if (after) |ov| @intCast(ov.textBytes()) else 0;
    const additions = try added.toOwnedSlice(a);
    errdefer a.free(additions);
    const removals = try removed.toOwnedSlice(a);
    errdefer a.free(removals);
    return .{ .added = additions, .removed = removals, .changed = try changed.toOwnedSlice(a), .byte_delta = new_bytes - old_bytes };
}
