//! Publication metadata, including bounded pending-task rows and their slot plan.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const c = m.context;
const fs = @import("files.zig");

pub const Branch = struct { name: []const u8, head: m.NodeId };
pub const Identity = struct { role: m.Role = .agent, env_hash_version: u8 = 2 };

pub const PendingBg = struct {
    slot: u32,
    id: []const u8,
    origin_epoch: u64,
    origin_head: m.NodeId,
    branch: []const u8,
    timeout_s: u32,
    command_sha256: []const u8,
    cancel_requested: bool,

    pub fn matches(p: PendingBg, t: m.task.Token) bool {
        return p.slot == t.slot and p.origin_head == t.origin_head and t.id.eql(m.BlobHash.of(p.id)) and t.branch.eql(m.BlobHash.of(p.branch));
    }
};

pub const Registration = struct { slot: u32, id: []const u8, timeout_s: u32, command_hash: m.BlobHash };
pub const Delta = struct { limit: u32 = m.task.capacity, new: []const Registration = &.{}, cancel: []const u32 = &.{} };
pub const Settlement = struct { token: m.task.Token, result: m.BackgroundResult };

pub const Fork = struct { session: []const u8 };

pub const Meta = struct {
    role: ?m.Role = null,
    env_hash_version: u8 = 1,
    launch_hash: ?m.BlobHash = null,
    private_env: []const []const u8 = &.{},
    environment_notice: bool = false,
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",
    fork: ?Fork = null,

    head: m.NodeId,
    branch: []const u8,
    branches: []const Branch,
    epoch: m.Epoch,
    context_hash: m.BlobHash,
    intents: []const []const u8,
    // No journal result can guard these IDs after acknowledgment or live rollback.
    retired_call_ids: []const []const u8 = &.{},
    pending_bg: []const PendingBg = &.{},
    // Session policy, not lineage telemetry. Moving the head never replenishes it.
    auto_used: u32 = 0,
    intent_details: []const m.Intent = &.{},
    // A synced journal line can precede its meta publication. Remember its physical
    // extent, not just the active branch tip (which can legitimately move backward).
    record_tip: ?m.NodeId = null,
    unpublished: []const m.NodeId = &.{},
    // Optional on read for pre-telemetry sessions. Rebuild from the selected lineage on recovery.
    status: std.meta.Tag(m.ProgramStatus) = .idle,
    turn_count: u64 = 0,
    usage: m.MeterSnapshot = .{},
    context_edits: u64 = 0,
    cwd: []const u8 = "",

    pub fn published(meta: *const Meta, id: m.NodeId) bool {
        if (meta.record_tip) |tip| if (@backingInt(id) > @backingInt(tip)) return false;
        return std.sort.binarySearch(m.NodeId, meta.unpublished, id, orderId) == null;
    }

    pub fn setGit(meta: *Meta, git: m.GitLaunch) void {
        inline for (@typeInfo(m.GitLaunch).@"struct".field_names) |key| @field(meta, key) = @field(git, key);
    }

    pub fn identity(meta: *const Meta) !Identity {
        return switch (meta.env_hash_version) {
            1 => if (meta.role == null) .{ .env_hash_version = 1 } else error.InvalidMeta,
            2 => .{ .role = meta.role orelse return error.InvalidMeta },
            else => error.InvalidMeta,
        };
    }

    pub fn clearIntents(meta: *Meta) void {
        meta.intents = &.{};
        meta.intent_details = &.{};
    }

    pub fn project(meta: *Meta, snap: c.WorkingSnapshot) void {
        meta.cwd = snap.shell.cwd;
        meta.usage = snap.budget.usage;
        meta.turn_count = meta.usage.turn;
        meta.context_edits = snap.budget.context_edits;
    }
};

// Validate one native object at a time without retaining a second metadata tree.
const PendingWire = struct {
    bytes: usize = 0,

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !PendingWire {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const start = source.cursor;
        var count: usize = 0;
        var last = start;
        while (try source.peekNextTokenType() != .array_end) {
            if (count == m.task.max_pending) return error.UnexpectedToken;
            const item = try std.json.innerParse(std.json.Value, scratch.allocator(), source, options);
            if (source.cursor - last + @as(usize, @intFromBool(count == 0)) > 512) return error.UnexpectedToken;
            m.task.strict(PendingBg, item) catch return error.UnexpectedToken;
            _ = scratch.reset(.retain_capacity);
            count += 1;
            last = source.cursor;
        }
        _ = try source.next();
        return .{ .bytes = last - start };
    }
};

// The default enum/int decoders also accept ordinals and quoted numbers.
// Require native tokens for identity, pending tasks and automatic admission.
pub fn readMeta(a: A, io: Io, dir: Io.Dir) !Meta {
    const file = try fs.bounded(a, io, dir, "meta.json", c.max_bytes + m.task.max_pending * 512);
    if (file.oversize) return error.InvalidMeta;
    const Wire = struct {
        role: std.json.Value = .null,
        auto_used: std.json.Value = .{ .number_string = "0" },
        pending_bg: PendingWire = .{},
        env_hash_version: std.json.Value = .{ .number_string = "1" },
    };
    const wire = std.json.parseFromSliceLeaky(Wire, a, file.bytes, .{ .ignore_unknown_fields = true, .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidMeta;
    if (wire.role != .null and (wire.role != .string or std.meta.stringToEnum(m.Role, wire.role.string) == null)) return error.InvalidMeta;
    const version = wire.env_hash_version;
    if (version != .number_string or !(mem.eql(u8, version.number_string, "1") or mem.eql(u8, version.number_string, "2"))) return error.InvalidMeta;
    if (file.bytes.len - wire.pending_bg.bytes > c.max_bytes) return error.InvalidMeta;
    m.task.strict(u32, wire.auto_used) catch return error.InvalidMeta;
    const meta = std.json.parseFromSliceLeaky(Meta, a, file.bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => err,
        // Wire already checked the JSON syntax. Don't silently drop fields
        // from an incompatible schema when rewriting the publication.
        error.UnknownField => error.IncompatibleSession,
        else => error.InvalidMeta,
    };
    try checkMetaSize(meta);
    _ = try meta.identity();
    // Both log and recovery binary-search this exclusion set.
    var prev: m.NodeId = .root;
    for (meta.unpublished) |id| {
        if (@backingInt(id) <= @backingInt(prev) or meta.record_tip == null or @backingInt(id) > @backingInt(meta.record_tip.?)) return error.InvalidMeta;
        prev = id;
    }
    return meta;
}

/// Read-only preflight for selecting the prompt. Rechecked under the journal lock.
pub fn inspectIdentity(a: A, io: Io, dir: Io.Dir) !Identity {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    return (try readMeta(ar.allocator(), io, dir)).identity();
}

pub fn orderId(a: m.NodeId, b: m.NodeId) std.math.Order {
    return std.math.order(@backingInt(a), @backingInt(b));
}

fn checkMetaSize(meta: Meta) !void {
    if (meta.pending_bg.len > m.task.max_pending) return error.InvalidMeta;
    var base = meta;
    base.pending_bg = &.{};
    var count: Io.Writer.Discarding = .init(&.{});
    try std.json.Stringify.value(base, .{}, &count.writer);
    if (count.fullCount() > c.max_bytes) return error.InvalidMeta;
    for (meta.pending_bg) |p| {
        if (p.slot >= m.task.capacity and !(m.task.Id.parse(p.id) catch return error.InvalidMeta).validSlot(p.slot)) return error.InvalidMeta;
        var entry: Io.Writer.Discarding = .init(&.{});
        try std.json.Stringify.value(p, .{}, &entry.writer);
        if (entry.fullCount() >= 512) return error.InvalidMeta;
    }
}

fn sanitizeMeta(a: A, meta: *Meta) !void {
    inline for (.{ "git_branch", "git_worktree", "git_common_dir", "branch", "cwd" }) |key|
        @field(meta, key) = try m.sanitizeUtf8(a, @field(meta, key));
    if (meta.fork) |*f| f.session = try m.sanitizeUtf8(a, f.session);
    // Rows borrow the current publication. Copy a slice only on its first invalid field.
    inline for (.{ "branches", "intents", "intent_details" }) |key| {
        const rows = @field(meta, key);
        const Row = @TypeOf(rows[0]);
        var copy: ?[]Row = null;
        for (rows, 0..) |row, i| {
            var clean = row;
            switch (Row) {
                Branch => clean.name = try m.sanitizeUtf8(a, row.name),
                []const u8 => clean = try m.sanitizeUtf8(a, row),
                m.Intent => {
                    clean.call_id = try m.sanitizeUtf8(a, row.call_id);
                    clean.command = try m.sanitizeUtf8(a, row.command);
                    clean.cwd = try m.sanitizeUtf8(a, row.cwd);
                    if (row.description) |d| clean.description = try m.sanitizeUtf8(a, d);
                },
                else => unreachable,
            }
            if (std.meta.eql(clean, row)) continue;
            if (copy == null) copy = try a.dupe(Row, rows);
            copy.?[i] = clean;
        }
        if (copy) |out| @field(meta, key) = out;
    }
}

// Finish allocations before journal append, including the next resident metadata.
pub const PreparedMeta = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    owned: Meta,
    pending_rows: []const []const u8 = &.{},

    pub fn init(s: anytype, meta: Meta) !PreparedMeta {
        const pending = meta.pending_bg;
        if (pending.len > m.task.max_pending) return error.InvalidMeta;
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var base = meta;
        base.pending_bg = &.{};
        try sanitizeMeta(a, &base);
        try checkMetaSize(base);
        const bytes = try std.json.Stringify.valueAlloc(a, base, .{});
        var owned = try std.json.parseFromSliceLeaky(Meta, a, bytes, .{});
        if (pending.len == 0) return .{ .arena = arena, .bytes = bytes, .owned = owned };

        // Only the host encoder produces this empty array. The opening quote
        // cannot match inside a string, where it would be escaped.
        const key = ",\"pending_bg\":[";
        const at = (mem.find(u8, bytes, key) orelse unreachable) + key.len;
        var out = Io.Writer.fixed(try a.alloc(u8, bytes.len + 512 * pending.len));
        try out.writeAll(bytes[0..at]);
        const rows = try a.alloc([]const u8, pending.len);
        const copy = try a.dupe(PendingBg, pending);
        // Merge sorted slots. Only unchanged, already bounded rows can be
        // copied verbatim. No slice may outlive the arena replaced by install.
        var prev: usize = 0;
        for (copy, rows, 0..) |*entry, *row, i| {
            if (i != 0) try out.writeByte(',');
            const start = out.end;
            while (prev < s.pending_rows.len and s.meta.pending_bg[prev].slot < entry.slot) prev += 1;
            if (prev < s.pending_rows.len and std.meta.eql(s.meta.pending_bg[prev], entry.*)) {
                try out.writeAll(s.pending_rows[prev]);
            } else {
                if (!std.unicode.utf8ValidateSlice(entry.id) or !std.unicode.utf8ValidateSlice(entry.branch) or !std.unicode.utf8ValidateSlice(entry.command_sha256)) return error.InvalidMeta;
                std.json.Stringify.value(entry.*, .{}, &out) catch return error.InvalidMeta;
                if (out.end - start >= 512) return error.InvalidMeta;
            }
            row.* = out.buffered()[start..];
            inline for (.{ "id", "branch", "command_sha256" }) |field| @field(entry, field) = try a.dupe(u8, @field(entry, field));
        }
        try out.writeAll(bytes[at..]);
        owned.pending_bg = copy;
        return .{ .arena = arena, .bytes = out.buffered(), .owned = owned, .pending_rows = rows };
    }

    pub fn install(prepared: *PreparedMeta, s: anytype) !void {
        errdefer s.usable = false;
        try fs.atomic(s.io, s.dir, "meta.json", prepared.bytes);
        s.meta_mem.deinit();
        s.meta_mem = prepared.arena;
        prepared.arena.state = .init;
        s.meta = prepared.owned;
        s.pending_rows = prepared.pending_rows;
    }
};

fn successful(nodes: []const m.EventNode, call: u16) bool {
    var i: usize = 0;
    for (nodes) |n| if (n.kind == .tool_exec) {
        i += 1;
        if (i == call) return n.kind.tool_exec.state() == .ok;
    };
    return false;
}

pub fn validatePending(s: anytype, a: A) !void {
    const meta = s.meta;
    var ids = std.StringHashMap(void).init(a);
    var slots = std.AutoHashMap(u32, void).init(a);
    for (meta.pending_bg) |p| {
        const id = m.task.Id.parse(p.id) catch return error.InvalidMeta;
        if (meta.role != .advisor or !id.validSlot(p.slot) or p.origin_epoch != id.epoch or p.origin_epoch > @backingInt(meta.epoch)) return error.InvalidMeta;
        if (!m.task.validBranch(p.branch) or !mem.eql(u8, p.branch, meta.branch) or !m.task.validHex(p.command_sha256, 64)) return error.InvalidMeta;
        if (p.timeout_s == 0 or p.timeout_s > 86400 or !meta.published(p.origin_head) or !s.history.validOrigin(meta.head, p.origin_head, id)) return error.InvalidMeta;
        if (id.op == m.task.handover_op) {
            const h = (try s.tree().get(p.origin_head)).kind.bash_handover;
            if (h.slot != p.slot or h.timeout_s != p.timeout_s or !mem.eql(u8, h.branch, p.branch) or !mem.eql(u8, p.command_sha256, &h.command_hash.hex())) return error.InvalidMeta;
        }
        if ((try ids.getOrPut(p.id)).found_existing or (try slots.getOrPut(p.slot)).found_existing) return error.InvalidMeta;
        // A complete settlement past the watermark is still an unresolved effect.
        if (s.history.settled.get(p.id)) |end| if (meta.published(end)) return error.InvalidMeta;
    }
}

pub fn lessSlot(_: void, lhs: PendingBg, rhs: PendingBg) bool {
    return lhs.slot < rhs.slot;
}

pub fn findSlot(pending: []const PendingBg, slot: u32) ?usize {
    return std.sort.binarySearch(PendingBg, pending, slot, struct {
        fn order(key: u32, p: PendingBg) std.math.Order {
            return std.math.order(key, p.slot);
        }
    }.order);
}

pub fn cancelSlots(pending: []PendingBg, slots: []const u32) !void {
    for (slots) |slot| {
        const i = findSlot(pending, slot) orelse return error.InvalidTask;
        pending[i].cancel_requested = true;
    }
}

pub fn plan(s: anytype, a: A, delta: Delta, nodes: []const m.EventNode) ![]const PendingBg {
    if (delta.new.len == 0 and delta.cancel.len == 0) return s.meta.pending_bg;
    const old = s.meta.pending_bg;
    if (nodes[nodes.len - 1].kind != .tool_exec or s.meta.role != .advisor or !m.task.validBranch(s.meta.branch)) return error.InvalidTask;
    if (delta.new.len > m.task.max_batch or delta.cancel.len > m.task.max_batch - delta.new.len) return error.InvalidTask;
    // A later adoption cannot revoke a watch admitted earlier in this same response.
    for (delta.new, 0..) |reg, i| {
        if (reg.slot >= m.task.capacity) return error.InvalidTask;
        const watch = try m.task.Id.parse(reg.id);
        var occupied = old.len + i;
        for (old) |p| if (p.origin_epoch == watch.epoch) {
            const prior = try m.task.Id.parse(p.id);
            if (prior.op == m.task.handover_op and prior.call > watch.call) occupied -= 1;
        };
        if (occupied >= @min(m.task.capacity, delta.limit)) return error.InvalidTask;
    }
    const pending = try a.alloc(PendingBg, old.len + delta.new.len);
    @memcpy(pending[0..old.len], old);
    try cancelSlots(pending[0..old.len], delta.cancel);
    var ids = std.StringHashMap(void).init(a);
    try ids.ensureTotalCapacity(@intCast(pending.len));
    for (old) |p| try ids.putNoClobber(p.id, {});
    for (delta.new, pending[old.len..]) |r, *p| {
        const id = try m.task.Id.parse(r.id);
        if (id.op == m.task.handover_op or r.slot >= m.task.capacity or id.epoch != @backingInt(s.meta.epoch) or r.timeout_s < 1 or r.timeout_s > 86400 or !successful(nodes, id.call)) return error.InvalidTask;
        if ((try ids.getOrPut(r.id)).found_existing or s.history.settled.contains(r.id)) return error.InvalidTask;
        p.* = .{
            .slot = r.slot,
            .id = r.id,
            .origin_epoch = id.epoch,
            .origin_head = nodes[nodes.len - 1].id,
            .branch = s.meta.branch,
            .timeout_s = r.timeout_s,
            .command_sha256 = try a.dupe(u8, &r.command_hash.hex()),
            .cancel_requested = false,
        };
    }
    mem.sortUnstable(PendingBg, pending, {}, lessSlot);
    for (pending[1..], pending[0 .. pending.len - 1]) |p, prev| if (p.slot == prev.slot) return error.InvalidTask;
    try s.local.ensureTotalCapacity(s.gpa, @intCast(pending.len));
    return pending;
}
