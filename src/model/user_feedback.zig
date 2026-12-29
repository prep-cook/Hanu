//! Pure user-feedback, provenance, route-identity and turn-end domain types.
//! L0 stays pure `std` only: no `std.Io`, filesystem, config or provider imports.

const std = @import("std");
const m = @import("types.zig");
const A = std.mem.Allocator;

pub const schema_version = 1;
pub const max_id_bytes = 128;
pub const max_note_bytes = 1024;
pub const max_record_bytes = 4096;
pub const max_segment_bytes = 16 * 1024 * 1024;
pub const max_export_segments = 200;
pub const max_export_bytes = 1024 * 1024;

pub const Source = enum {
    human,
    advisor,
    eval,

    pub const jsonParse = m.ByName(Source).jsonParse;
    pub const jsonParseFromValue = m.ByName(Source).jsonParseFromValue;
};

pub const Rating = enum {
    up,
    down,
    note,

    pub const jsonParse = m.ByName(Rating).jsonParse;
    pub const jsonParseFromValue = m.ByName(Rating).jsonParseFromValue;
};

pub const Kind = enum {
    unknown,
    model,
    prompt,
    plugin,
    project,
    hanu_bug,
    other,

    pub const jsonParse = m.ByName(Kind).jsonParse;
    pub const jsonParseFromValue = m.ByName(Kind).jsonParseFromValue;
};

pub const Acceptance = enum {
    accepted,
    rejected,

    pub const jsonParse = m.ByName(Acceptance).jsonParse;
    pub const jsonParseFromValue = m.ByName(Acceptance).jsonParseFromValue;
};

pub const ResolutionStatus = enum {
    triaged,
    promoted,
    rejected,
    reverted,
    wontfix,

    pub const jsonParse = m.ByName(ResolutionStatus).jsonParse;
    pub const jsonParseFromValue = m.ByName(ResolutionStatus).jsonParseFromValue;

    /// `triaged` and `reverted` are open; `promoted`, `rejected` and `wontfix` are closed.
    pub fn isOpen(s: ResolutionStatus) bool {
        return s == .triaged or s == .reverted;
    }
};

pub const TargetType = enum {
    session,
    episode,
    model_turn,
    tool_call,
    host,

    pub const jsonParse = m.ByName(TargetType).jsonParse;
    pub const jsonParseFromValue = m.ByName(TargetType).jsonParseFromValue;

    pub fn allowsAcceptance(tt: TargetType) bool {
        return tt == .session or tt == .episode;
    }
};

pub const BindState = enum {
    bound,
    pending,
    unbound,
    missing_evidence,

    pub const jsonParse = m.ByName(BindState).jsonParse;
    pub const jsonParseFromValue = m.ByName(BindState).jsonParseFromValue;
};

pub const BindStatus = enum {
    bound,
    unbound,

    pub const jsonParse = m.ByName(BindStatus).jsonParse;
    pub const jsonParseFromValue = m.ByName(BindStatus).jsonParseFromValue;
};

pub const TurnOrigin = enum {
    human,
    auto,

    pub const jsonParse = m.ByName(TurnOrigin).jsonParse;
    pub const jsonParseFromValue = m.ByName(TurnOrigin).jsonParseFromValue;
};

/// Post-publication journal annotation marking the end of a foreground turn.
pub const TurnEnd = struct {
    head: m.NodeId,
    origin: TurnOrigin,
    stop_reason: m.StopReason,
};

fn writeNonNullFields(value: anytype, j: *std.json.Stringify) !void {
    const ptr = if (@typeInfo(@TypeOf(value)) == .pointer) value else &value;
    try j.beginObject();
    inline for (@typeInfo(@TypeOf(ptr.*)).@"struct".field_names) |name| {
        const field = @field(ptr.*, name);
        if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
            try j.objectField(name);
            try j.write(field);
        }
    }
    try j.endObject();
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

fn parseStrictValue(a: A, source: anytype, options: std.json.ParseOptions) !std.json.Value {
    var opts = options;
    if (opts.max_value_len == null) opts.max_value_len = std.json.default_max_value_len;
    return std.json.Value.jsonParse(a, source, opts);
}

fn parseStrictField(comptime Field: type, a: A, v: std.json.Value, options: std.json.ParseOptions) !Field {
    switch (@typeInfo(Field)) {
        .optional => |opt| {
            if (v == .null) return null;
            return try parseStrictField(opt.child, a, v, options);
        },
        .pointer => {
            if (Field == []const u8) {
                if (v != .string) return error.UnexpectedToken;
                return v.string;
            }
            @compileError("unsupported pointer field type: " ++ @typeName(Field));
        },
        .@"enum" => {
            if (v != .string) return error.InvalidEnumTag;
            return std.meta.stringToEnum(Field, v.string) orelse error.InvalidEnumTag;
        },
        .int => {
            if (Field == i64) {
                if (v != .integer) return error.UnexpectedToken;
                return v.integer;
            }
            if (Field == u64) {
                return switch (v) {
                    .integer => |n| if (n < 0) error.Overflow else @intCast(n),
                    .number_string => |s| blk: {
                        if (s.len == 0) return error.UnexpectedToken;
                        for (s) |ch| if (!std.ascii.isDigit(ch)) return error.UnexpectedToken;
                        break :blk std.fmt.parseUnsigned(u64, s, 10) catch error.Overflow;
                    },
                    else => error.UnexpectedToken,
                };
            }
            if (Field == u8) {
                if (v != .integer) return error.UnexpectedToken;
                return std.math.cast(u8, v.integer) orelse error.Overflow;
            }
            @compileError("unsupported int field type: " ++ @typeName(Field));
        },
        .@"struct" => {
            if (v != .object) return error.UnexpectedToken;
            return try parseStructFromObject(Field, a, v.object, options, false);
        },
        .@"union" => {
            if (Field == Payload) return try Payload.jsonParseFromValue(a, v, options);
            @compileError("unsupported union field type: " ++ @typeName(Field));
        },
        else => @compileError("unsupported field type: " ++ @typeName(Field)),
    }
}

fn hasField(comptime T: type, key: []const u8) bool {
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn parseStructFromObject(
    comptime T: type,
    a: A,
    obj: std.json.ObjectMap,
    options: std.json.ParseOptions,
    comptime skip_type: bool,
) !T {
    if (!options.ignore_unknown_fields) {
        var it = obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (skip_type and std.mem.eql(u8, key, "type")) continue;
            if (!hasField(T, key)) return error.UnknownField;
        }
    }
    var out: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (obj.get(name)) |val| {
            @field(out, name) = try parseStrictField(Field, a, val, options);
        } else if (@typeInfo(Field) == .optional) {
            @field(out, name) = null;
        } else {
            return error.MissingField;
        }
    }
    return out;
}

pub const Target = struct {
    type: TargetType,
    project_key: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    node_id: ?u64 = null,
    start_node: ?u64 = null,
    end_node: ?u64 = null,
    call_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    turn_seq: ?u64 = null,

    pub const jsonStringify = writeNonNullFields;

    pub fn jsonParseFromValue(a: A, source: std.json.Value, options: std.json.ParseOptions) !Target {
        if (source != .object) return error.UnexpectedToken;
        return parseStructFromObject(Target, a, source.object, options, false);
    }

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !Target {
        return jsonParseFromValue(a, try parseStrictValue(a, source, options), options);
    }

    /// Classify one published node. A task's end must be resolved on its branch.
    pub fn fromNode(node: *const m.EventNode, project_key: []const u8, session_id: []const u8) !Target {
        var target: Target = .{ .type = .session, .project_key = project_key, .session_id = session_id };
        if (node.kind == .session_init) return target;
        const id = @backingInt(node.id);
        if (node.isTaskStart()) {
            target.type = .episode;
            target.start_node = id;
            target.end_node = id;
        } else if (node.kind.ran()) |tool| {
            if (!validCleanString(tool.call_id)) return error.InvalidTarget;
            target.type = .tool_call;
            target.node_id = id;
            target.call_id = tool.call_id;
        } else if (node.kind == .model_turn) {
            target.type = .model_turn;
            target.node_id = id;
        } else return error.InvalidTarget;
        return target;
    }

    /// Copy borrowed identifiers into the destination arena.
    pub fn clone(target: Target, a: A) !Target {
        var copy = target;
        inline for (.{ "project_key", "session_id", "call_id", "run_id" }) |name| {
            if (@field(target, name)) |value| @field(copy, name) = try a.dupe(u8, value);
        }
        return copy;
    }

    pub fn eql(a: Target, b: Target) bool {
        return a.type == b.type and
            optStrEql(a.project_key, b.project_key) and
            optStrEql(a.session_id, b.session_id) and
            a.node_id == b.node_id and
            a.start_node == b.start_node and
            a.end_node == b.end_node and
            optStrEql(a.call_id, b.call_id) and
            optStrEql(a.run_id, b.run_id) and
            a.turn_seq == b.turn_seq;
    }
};

pub const Observed = struct {
    head: ?u64 = null,
    branch: ?[]const u8 = null,

    pub const jsonStringify = writeNonNullFields;

    pub fn jsonParseFromValue(a: A, source: std.json.Value, options: std.json.ParseOptions) !Observed {
        if (source != .object) return error.UnexpectedToken;
        return parseStructFromObject(Observed, a, source.object, options, false);
    }

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !Observed {
        return jsonParseFromValue(a, try parseStrictValue(a, source, options), options);
    }

    pub fn eql(a: Observed, b: Observed) bool {
        return a.head == b.head and optStrEql(a.branch, b.branch);
    }
};

pub const FeedbackRecord = struct {
    id: []const u8,
    ts_ms: i64,
    source: Source = .human,
    rating: Rating,
    kind: Kind = .unknown,
    note: ?[]const u8 = null,
    acceptance: ?Acceptance = null,
    target: Target,
    observed: ?Observed = null,
    binding: BindState = .bound,

    pub const jsonStringify = writeNonNullFields;
};

pub const BindRecord = struct {
    id: []const u8,
    fb_id: []const u8,
    ts_ms: i64,
    status: BindStatus,
    target: ?Target = null,
    reason: ?[]const u8 = null,

    pub const jsonStringify = writeNonNullFields;
};

pub const ResolutionRecord = struct {
    id: []const u8,
    fb_id: []const u8,
    ts_ms: i64,
    status: ResolutionStatus,
    proposal_id: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    note: ?[]const u8 = null,

    pub const jsonStringify = writeNonNullFields;
};

/// `"type"`-discriminated payload union stored inside `Envelope`.
pub const Payload = union(enum) {
    feedback: FeedbackRecord,
    bind: BindRecord,
    resolution: ResolutionRecord,

    pub fn id(p: Payload) []const u8 {
        return switch (p) {
            inline else => |rec| rec.id,
        };
    }

    pub fn tsMs(p: Payload) i64 {
        return switch (p) {
            inline else => |rec| rec.ts_ms,
        };
    }

    pub fn jsonStringify(payload: Payload, j: *std.json.Stringify) !void {
        try j.beginObject();
        try j.objectField("type");
        try j.write(@tagName(payload));
        switch (payload) {
            inline else => |rec| {
                inline for (@typeInfo(@TypeOf(rec)).@"struct".field_names) |name| {
                    const field = @field(rec, name);
                    if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
                        try j.objectField(name);
                        try j.write(field);
                    }
                }
            },
        }
        try j.endObject();
    }

    pub fn jsonParseFromValue(a: A, source: std.json.Value, options: std.json.ParseOptions) !Payload {
        if (source != .object) return error.UnexpectedToken;
        const type_val = source.object.get("type") orelse return error.MissingField;
        if (type_val != .string) return error.InvalidEnumTag;
        const tag = std.meta.stringToEnum(std.meta.Tag(Payload), type_val.string) orelse return error.InvalidEnumTag;
        return switch (tag) {
            .feedback => .{ .feedback = try parseStructFromObject(FeedbackRecord, a, source.object, options, true) },
            .bind => .{ .bind = try parseStructFromObject(BindRecord, a, source.object, options, true) },
            .resolution => .{ .resolution = try parseStructFromObject(ResolutionRecord, a, source.object, options, true) },
        };
    }

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !Payload {
        return jsonParseFromValue(a, try parseStrictValue(a, source, options), options);
    }
};

/// Versioned, checksummed JSONL envelope for feedback, bind and resolution records.
pub const Envelope = struct {
    v: u8 = schema_version,
    hash: []const u8,
    payload: Payload,

    pub fn jsonParseFromValue(a: A, source: std.json.Value, options: std.json.ParseOptions) !Envelope {
        if (source != .object) return error.UnexpectedToken;
        return parseStructFromObject(Envelope, a, source.object, options, false);
    }

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !Envelope {
        return jsonParseFromValue(a, try parseStrictValue(a, source, options), options);
    }

    /// SHA-256 of canonical compact JSON `{"v":v,"payload":payload}`.
    pub fn computeHash(a: A, v: u8, payload: Payload) !m.BlobHash {
        const canon = try std.json.Stringify.valueAlloc(a, .{ .v = v, .payload = payload }, .{});
        defer a.free(canon);
        return m.BlobHash.of(canon);
    }

    /// Validate `payload`, compute its checksum, and encode one JSONL line (without `\n`).
    /// Fails with `error.RecordTooLarge` if the encoded envelope exceeds `max_record_bytes`.
    pub fn encode(a: A, payload: Payload) ![]const u8 {
        try validatePayload(payload);
        const digest = try computeHash(a, schema_version, payload);
        const hex = digest.hex();
        const line = try std.json.Stringify.valueAlloc(a, Envelope{
            .v = schema_version,
            .hash = &hex,
            .payload = payload,
        }, .{});
        errdefer a.free(line);
        if (line.len > max_record_bytes) return error.RecordTooLarge;
        return line;
    }

    /// Validate `payload`, check encoded size against `max_record_bytes`, and return
    /// a sealed `Envelope` whose `hash` is allocated in `a`.
    pub fn seal(a: A, payload: Payload) !Envelope {
        try validatePayload(payload);
        const digest = try computeHash(a, schema_version, payload);
        const hex = try a.dupe(u8, &digest.hex());
        errdefer a.free(hex);
        const env: Envelope = .{ .v = schema_version, .hash = hex, .payload = payload };
        const encoded = try std.json.Stringify.valueAlloc(a, env, .{});
        defer a.free(encoded);
        if (encoded.len > max_record_bytes) return error.RecordTooLarge;
        return env;
    }

    /// Parse one JSONL line (without trailing `\n`) into an `Envelope`.
    /// Callers should pass an arena allocator; decoded slices live in `a`.
    pub fn parse(a: A, line: []const u8) !Envelope {
        if (line.len > max_record_bytes) return error.RecordTooLarge;
        return std.json.parseFromSliceLeaky(Envelope, a, line, .{ .allocate = .alloc_always });
    }

    /// Verify schema version, payload invariants, canonical checksum, and encoded size limit.
    pub fn verify(env: Envelope, a: A) !void {
        if (env.v != schema_version) return error.UnsupportedSchemaVersion;
        try validatePayload(env.payload);
        const digest = try computeHash(a, env.v, env.payload);
        const hex = digest.hex();
        if (!std.mem.eql(u8, env.hash, &hex)) return error.RecordHashMismatch;
        const encoded = try std.json.Stringify.valueAlloc(a, env, .{});
        defer a.free(encoded);
        if (encoded.len > max_record_bytes) return error.RecordTooLarge;
    }

    /// Parse and verify one JSONL line in one step.
    pub fn decode(a: A, line: []const u8) !Envelope {
        const env = try parse(a, line);
        try env.verify(a);
        return env;
    }
};

/// Valid identifier: `1..128` bytes of `[A-Za-z0-9_.-]`, neither `"."` nor `".."`.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    }
    return true;
}

/// Valid free-text note: valid UTF-8, `<= 1024` bytes, no NUL byte.
pub fn validateNote(note: []const u8) !void {
    if (note.len > max_note_bytes) return error.NoteTooLarge;
    if (std.mem.findScalar(u8, note, 0) != null) return error.InvalidNote;
    if (!std.unicode.utf8ValidateSlice(note)) return error.InvalidNote;
}

fn validCleanString(s: []const u8) bool {
    return s.len != 0 and std.mem.findScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

pub fn validateTarget(target: Target) !void {
    inline for (.{ target.project_key, target.session_id, target.call_id, target.run_id }) |opt| {
        if (opt) |s| if (!validCleanString(s)) return error.InvalidTarget;
    }
    if (target.start_node != null and target.end_node != null and target.start_node.? > target.end_node.?) {
        return error.InvalidTarget;
    }
}

pub fn validateObserved(obs: Observed) !void {
    if (obs.branch) |br| {
        if (std.mem.findScalar(u8, br, 0) != null or !std.unicode.utf8ValidateSlice(br)) return error.InvalidObserved;
    }
}

pub fn validatePayload(payload: Payload) !void {
    switch (payload) {
        .feedback => |fb| {
            if (!validId(fb.id)) return error.InvalidFeedbackId;
            if (fb.note) |note| try validateNote(note);
            if (fb.acceptance != null and !fb.target.type.allowsAcceptance()) return error.AcceptanceRequiresTaskTarget;
            try validateTarget(fb.target);
            if (fb.observed) |obs| try validateObserved(obs);
        },
        .bind => |b| {
            if (!validId(b.id) or !validId(b.fb_id) or std.mem.eql(u8, b.id, b.fb_id)) return error.InvalidFeedbackId;
            if (b.target) |tgt| try validateTarget(tgt);
            if (b.reason) |reason| try validateNote(reason);
        },
        .resolution => |r| {
            if (!validId(r.id) or !validId(r.fb_id) or std.mem.eql(u8, r.id, r.fb_id)) return error.InvalidFeedbackId;
            if (r.proposal_id) |pid| if (!validId(pid)) return error.InvalidFeedbackId;
            if (r.ref) |ref| try validateNote(ref);
            if (r.note) |note| try validateNote(note);
        },
    }
}

/// Semantic submission equality for idempotent retries: compares
/// `(source, rating, kind, note, acceptance, target)` and ignores `ts_ms` and `observed`.
pub fn eqlSubmission(a: FeedbackRecord, b: FeedbackRecord) bool {
    return a.source == b.source and
        a.rating == b.rating and
        a.kind == b.kind and
        optStrEql(a.note, b.note) and
        a.acceptance == b.acceptance and
        a.target.eql(b.target);
}

pub fn eqlBind(a: BindRecord, b: BindRecord) bool {
    const tgt_eq = if (a.target) |at| (if (b.target) |bt| at.eql(bt) else false) else b.target == null;
    return std.mem.eql(u8, a.fb_id, b.fb_id) and
        a.status == b.status and
        tgt_eq and
        optStrEql(a.reason, b.reason);
}

pub fn eqlResolution(a: ResolutionRecord, b: ResolutionRecord) bool {
    return std.mem.eql(u8, a.fb_id, b.fb_id) and
        a.status == b.status and
        optStrEql(a.proposal_id, b.proposal_id) and
        optStrEql(a.ref, b.ref) and
        optStrEql(a.note, b.note);
}

pub fn eqlPayload(a: Payload, b: Payload) bool {
    return switch (a) {
        .feedback => |x| switch (b) {
            .feedback => |y| eqlSubmission(x, y),
            else => false,
        },
        .bind => |x| switch (b) {
            .bind => |y| eqlBind(x, y),
            else => false,
        },
        .resolution => |x| switch (b) {
            .resolution => |y| eqlResolution(x, y),
            else => false,
        },
    };
}

/// Folded view of one feedback record after applying all subsequent bind and resolution records.
pub const FoldedEntry = struct {
    feedback: FeedbackRecord,
    binding: BindState,
    target: Target,
    latest_bind: ?BindRecord = null,
    resolutions: []const ResolutionRecord = &.{},

    /// Most recent resolution status, or null when unresolved.
    pub fn status(e: FoldedEntry) ?ResolutionStatus {
        if (e.resolutions.len == 0) return null;
        return e.resolutions[e.resolutions.len - 1].status;
    }

    /// True if unresolved or if the latest resolution status is open (`triaged` or `reverted`).
    pub fn isOpen(e: FoldedEntry) bool {
        const s = e.status() orelse return true;
        return s.isOpen();
    }
};

/// Incremental pure reducer that folds verified feedback, bind and resolution records in append order.
pub const Folder = struct {
    const State = struct {
        feedback: FeedbackRecord,
        binding: BindState,
        target: Target,
        latest_bind: ?BindRecord = null,
        resolutions: std.ArrayList(ResolutionRecord) = .empty,
    };

    entries: std.StringArrayHashMapUnmanaged(State) = .empty,

    pub fn deinit(f: *Folder, a: A) void {
        for (f.entries.values()) |*st| st.resolutions.deinit(a);
        f.entries.deinit(a);
    }

    pub fn apply(f: *Folder, a: A, payload: Payload) !void {
        switch (payload) {
            .feedback => |fb| {
                const gop = try f.entries.getOrPut(a, fb.id);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{
                        .feedback = fb,
                        .binding = fb.binding,
                        .target = fb.target,
                    };
                }
            },
            .bind => |b| {
                const st = f.entries.getPtr(b.fb_id) orelse return;
                st.binding = switch (b.status) {
                    .bound => .bound,
                    .unbound => .unbound,
                };
                if (b.target) |tgt| st.target = tgt;
                st.latest_bind = b;
            },
            .resolution => |r| {
                const st = f.entries.getPtr(r.fb_id) orelse return;
                for (st.resolutions.items) |existing| {
                    if (std.mem.eql(u8, existing.id, r.id)) return;
                }
                try st.resolutions.append(a, r);
            },
        }
    }

    pub fn finish(f: *Folder, a: A) ![]FoldedEntry {
        const vals = f.entries.values();
        const out = try a.alloc(FoldedEntry, vals.len);
        errdefer {
            for (out) |e| {
                if (e.resolutions.len != 0) a.free(e.resolutions);
            }
            a.free(out);
        }
        for (out) |*e| e.* = .{
            .feedback = undefined,
            .binding = .unbound,
            .target = .{ .type = .host },
            .resolutions = &.{},
        };
        for (vals, out) |*st, *dst| {
            dst.* = .{
                .feedback = st.feedback,
                .binding = st.binding,
                .target = st.target,
                .latest_bind = st.latest_bind,
                .resolutions = try st.resolutions.toOwnedSlice(a),
            };
        }
        f.entries.deinit(a);
        f.entries = .empty;
        return out;
    }
};

pub fn freeFolded(a: A, entries: []FoldedEntry) void {
    for (entries) |e| {
        if (e.resolutions.len != 0) a.free(e.resolutions);
    }
    a.free(entries);
}

/// Fold verified payloads in append order into one `FoldedEntry` per feedback ID.
pub fn fold(a: A, records: []const Payload) ![]FoldedEntry {
    var folder: Folder = .{};
    defer folder.deinit(a);
    for (records) |rec| try folder.apply(a, rec);
    return folder.finish(a);
}

/// Fold verified envelopes in append order into one `FoldedEntry` per feedback ID.
pub fn foldEnvelopes(a: A, envelopes: []const Envelope) ![]FoldedEntry {
    var folder: Folder = .{};
    defer folder.deinit(a);
    for (envelopes) |env| try folder.apply(a, env.payload);
    return folder.finish(a);
}

/// Canonical pre-send request route tuple hashed to produce `route_key`.
pub const RouteIdentity = struct {
    version: u8 = schema_version,
    normalized_base_url: []const u8,
    api: []const u8,
    profile: ?[]const u8 = null,
    wire_model: []const u8,

    pub fn key(id: RouteIdentity, a: A) ![64]u8 {
        return routeKey(a, id);
    }

    pub fn descriptor(id: RouteIdentity, route_key: []const u8) RouteDescriptor {
        return .{
            .version = id.version,
            .route_key = route_key,
            .normalized_base_url = id.normalized_base_url,
            .api = id.api,
            .profile = id.profile,
            .wire_model = id.wire_model,
        };
    }
};

/// Lowercase 64-hex SHA-256 of canonical JSON array `[version, normalized_base_url, api, profile, wire_model]`.
pub fn routeKey(a: A, id: RouteIdentity) ![64]u8 {
    const canon = try std.json.Stringify.valueAlloc(a, .{
        id.version,
        id.normalized_base_url,
        id.api,
        id.profile,
        id.wire_model,
    }, .{});
    defer a.free(canon);
    return m.BlobHash.of(canon).hex();
}

/// Readable reverse map persisted at `models/<route_key>/route.json` (no credentials or headers).
pub const RouteDescriptor = struct {
    version: u8 = schema_version,
    route_key: []const u8,
    normalized_base_url: []const u8,
    api: []const u8,
    profile: ?[]const u8 = null,
    wire_model: []const u8,

    pub const jsonStringify = writeNonNullFields;

    pub fn jsonParseFromValue(a: A, source: std.json.Value, options: std.json.ParseOptions) !RouteDescriptor {
        if (source != .object) return error.UnexpectedToken;
        return parseStructFromObject(RouteDescriptor, a, source.object, options, false);
    }

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !RouteDescriptor {
        return jsonParseFromValue(a, try parseStrictValue(a, source, options), options);
    }

    pub fn identity(d: RouteDescriptor) RouteIdentity {
        return .{
            .version = d.version,
            .normalized_base_url = d.normalized_base_url,
            .api = d.api,
            .profile = d.profile,
            .wire_model = d.wire_model,
        };
    }

    pub fn verify(d: RouteDescriptor, a: A) !void {
        if (d.version != schema_version) return error.UnsupportedSchemaVersion;
        const expected = try routeKey(a, d.identity());
        if (!std.mem.eql(u8, d.route_key, &expected)) return error.InvalidRouteDescriptor;
    }
};
