//! The handoff describes intentions only. No command, shell or output belongs in a result.

const std = @import("std");
const m = @import("types.zig");
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
pub const capacity = 65_536; // ordinary watch admission
// No projection can reserve more terminal rows. Settlement stays within one 64 MiB record.
pub const max_pending = m.context.max_bytes / 82;
pub const settlement_batch = 65_536;
pub const handover_op = max_call + 1;
pub const Policy = struct {
    max_tasks: u32 = 0,
    auto_limit: u32 = 0,
    archive_max: u64 = 5 * 1024 * 1024 * 1024,
    archive_total: u64 = 20 * 1024 * 1024 * 1024,

    pub fn limit(p: Policy) u32 {
        return if (p.max_tasks == 0) capacity else p.max_tasks;
    }
};

pub const max_batch = 64;
pub const max_call = 16;
pub const paused_prefix = "Auto paused ";
pub const paused_suffix = " · send a message";

pub fn pausedMessage(buf: *[64]u8, used: u32, limit: u32) Text {
    return std.fmt.bufPrint(buf, "{s}{d}/{d}{s}", .{ paused_prefix, used, limit, paused_suffix }) catch unreachable;
}

pub fn pausedPrefix(msg: Text) ?Text {
    const rest = std.mem.cutPrefix(u8, msg, paused_prefix) orelse return null;
    const counts = std.mem.sliceTo(rest, ' ');
    const slash = std.mem.findScalar(u8, counts, '/') orelse return null;
    _ = std.fmt.parseUnsigned(u32, counts[0..slash], 10) catch return null;
    const limit = std.fmt.parseUnsigned(u32, counts[slash + 1 ..], 10) catch return null;
    if (limit == 0 or !std.mem.startsWith(u8, rest[counts.len..], paused_suffix)) return null;
    return msg[0 .. paused_prefix.len + counts.len + paused_suffix.len];
}

fn decimal(comptime T: type, s: Text) !T {
    if (s.len == 0 or s[0] == '0') return error.InvalidTask;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidTask;
    return std.fmt.parseUnsigned(T, s, 10) catch error.InvalidTask;
}

pub const Id = struct {
    epoch: u64,
    call: u16,
    op: u8,

    pub fn parse(s: Text) !Id {
        var it = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, s, "bg-") orelse return error.InvalidTask, '-');
        const id: Id = .{
            .epoch = try decimal(u64, it.next().?),
            .call = try decimal(u16, it.next() orelse return error.InvalidTask),
            .op = try decimal(u8, it.next() orelse return error.InvalidTask),
        };
        if (it.next() != null or id.call > 1024 or id.op > handover_op) return error.InvalidTask;
        return id;
    }

    pub fn validSlot(id: Id, slot: u32) bool {
        return slot < (if (id.op == handover_op) @as(u32, max_pending) else capacity);
    }

    pub fn text(id: Id, a: A) !Text {
        return a.print("bg-{d}-{d}-{d}", .{ id.epoch, id.call, id.op });
    }
};

pub fn validHex(s: Text, n: usize) bool {
    if (s.len != n) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn validBranch(s: Text) bool {
    if (s.len == 0 or s.len > 96) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._/", c) == null) return false;
    return true;
}

pub fn archivePath(buf: *[128]u8, id: Text) !Text {
    const parsed = try Id.parse(id);
    return std.fmt.bufPrint(buf, "artifacts/bg/{d}-{s}.log", .{ parsed.epoch, m.BlobHash.of(id).hex() });
}

pub const Memory = struct { available: ?u64 = null, total: ?u64 = null, host: bool = false };

pub const Facts = struct {
    running: u32,
    memory: Memory,
};

pub const Headroom = struct {
    pub const reserve = 64;
    limit: ?u64 = null,
    use: ?u64 = null,
    need: u8,
};

pub const Start = struct {
    id: Text,
    cause: ?Text = null,
    headroom: ?Headroom = null,
    facts: ?Facts = null,
};

pub const Cut = enum { archive_max, archive_total };
pub const ArchiveError = enum { open, read, write, flush, sync, size, identity, drain };

/// Byte offsets and counters describe this archive, not the current policy.
pub const Progress = struct {
    observed_bytes: u64 = 0,
    saved_bytes: u64 = 0,
    cut: ?Cut = null,
    cut_offset: ?u64 = null,
    archive_error: ?ArchiveError = null,
    log_incomplete: bool = false,

    pub fn hasArchive(p: Progress) bool {
        return switch (p.archive_error orelse return true) {
            .open, .size, .identity => false,
            else => true,
        };
    }

    pub fn validate(p: Progress) !void {
        if (p.archive_error == .open and (p.cut != null or p.saved_bytes != 0)) return error.InvalidBackground;
        if (p.saved_bytes > p.observed_bytes) return error.InvalidBackground;
        if ((p.cut != null) != (p.cut_offset != null)) return error.InvalidBackground;
        if (p.cut_offset) |offset| {
            if (offset != p.saved_bytes or offset >= p.observed_bytes) return error.InvalidBackground;
        }
        if (!p.log_incomplete and (p.cut != null or p.archive_error != null or p.saved_bytes != p.observed_bytes)) return error.InvalidBackground;
    }
};

pub const LiveNotice = struct { id: Text, progress: Progress };

pub const Result = struct {
    id: Text,
    origin_head: m.NodeId,
    branch_ref: Text,
    status: enum { exited, timeout, cancelled, signaled, spawn_failed },
    cause: ?Text = null,
    exit_code: ?u8,
    duration_ms: u64,
    observed_bytes: u64,
    saved_bytes: u64,
    archive: ?Text,
    log_incomplete: bool,
    signal: ?u8 = null,
    headroom: ?Headroom = null,
    start: ?Facts = null,
    finish: ?Facts = null,
    cut: ?Cut = null,
    cut_offset: ?u64 = null,
    archive_error: ?ArchiveError = null,

    pub fn progress(r: Result) Progress {
        return .{ .observed_bytes = r.observed_bytes, .saved_bytes = r.saved_bytes, .cut = r.cut, .cut_offset = r.cut_offset, .archive_error = r.archive_error, .log_incomplete = r.log_incomplete };
    }

    // Omit absent additions: the canonical encoding is also the journal hash.
    pub fn jsonStringify(r: *const Result, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(Result).@"struct".field_names, 0..) |name, i| {
            const value = @field(r, name);
            if (@typeInfo(@TypeOf(value)) != .optional or value != null or (i < std.meta.fieldIndex(Result, "signal").? and j.options.emit_null_optional_fields)) {
                try j.objectField(name);
                try j.write(value);
            }
        }
        try j.endObject();
    }

    pub fn validate(r: Result) !void {
        var buf: [128]u8 = undefined;
        const path = try archivePath(&buf, r.id);
        if (r.origin_head == .root or !validHex(r.branch_ref, 64) or (r.status == .exited) != (r.exit_code != null)) return error.InvalidBackground;
        if ((r.status == .spawn_failed) != (r.cause != null)) return error.InvalidBackground;
        if (r.signal != null and r.status != .signaled) return error.InvalidBackground;
        if ((r.headroom != null) != eq(u8, r.cause orelse "", "fd_headroom")) return error.InvalidBackground;
        if (r.headroom != null and (r.archive != null or r.duration_ms != 0 or r.observed_bytes != 0)) return error.InvalidBackground;
        for ([_]?Facts{ r.start, r.finish }) |sample| if (sample) |f| {
            if (f.running > max_pending) return error.InvalidBackground;
        };
        if (r.cause) |name| {
            if (name.len == 0 or name.len > 48) return error.InvalidBackground;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidBackground;
        }
        try r.progress().validate();
        if (r.cut != null and r.status == .spawn_failed) return error.InvalidBackground;
        if (r.archive) |p| {
            if (!r.progress().hasArchive()) return error.InvalidBackground;
            if (!eq(u8, path, p)) return error.InvalidBackground;
        } else if ((r.saved_bytes != 0 or r.cut != null) and r.archive_error != .identity and r.archive_error != .size) return error.InvalidBackground;
    }
};

pub const Slot = struct { slot: u32, id: Text, progress: ?Progress = null, state: enum { running, cancel_requested, ready, staged } };

pub const State = struct {
    v: u8,
    tx: Text,
    epoch: u64,
    call: u16,
    capacity: u32,
    configured: bool = false,
    remaining_ops: u8,
    slots: []const Slot,
};

pub const Op = struct {
    op: enum { watch, cancel },
    id: Text,
    command: ?Text = null,
    timeout_s: ?u32 = null,
};

pub const Staging = struct { v: u8, tx: Text, epoch: u64, call: u16, ops: []const Op };

pub fn empty(s: State) Staging {
    return .{ .v = 1, .tx = s.tx, .epoch = s.epoch, .call = s.call, .ops = &.{} };
}

/// Typed std.json parsing checks required/duplicate/unknown keys. Also require native
/// wire tokens: no ordinal enums, quoted integers, null optionals or byte arrays.
pub fn strict(comptime T: type, v: std.json.Value) !void {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (v != .object) return error.InvalidTask;
            inline for (info.field_names, info.field_types) |name, Field| if (v.object.get(name)) |field| try strict(Field, field);
        },
        .optional => |info| try strict(info.child, v),
        .pointer => |p| if (p.child == u8) {
            if (v != .string) return error.InvalidTask;
        } else {
            if (v != .array) return error.InvalidTask;
            for (v.array.items) |item| try strict(p.child, item);
        },
        .@"enum" => if (T == m.NodeId) {
            try strict(u64, v);
        } else if (v != .string or std.meta.stringToEnum(T, v.string) == null) return error.InvalidTask,
        .int => {
            if (v != .number_string or v.number_string.len == 0) return error.InvalidTask;
            for (v.number_string) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidTask;
        },
        .bool => if (v != .bool) return error.InvalidTask,
        else => @compileError(@typeName(T)),
    }
}

pub fn decode(comptime T: type, a: A, bytes: Text) !T {
    const parsed = try std.json.parseFromSliceLeaky(T, a, bytes, .{});
    try strict(T, try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }));
    return parsed;
}

fn validSpec(cmd: Text, timeout: u32) !void {
    if (cmd.len == 0 or cmd.len > 4096 or std.mem.findScalar(u8, cmd, 0) != null or !std.unicode.utf8ValidateSlice(cmd) or timeout == 0 or timeout > 86400) return error.InvalidTask;
}

pub fn cursor(args: []const Text) !u32 {
    if (args.len == 1) return 0;
    if (args.len != 3 or !eq(u8, args[1], "--cursor")) return error.InvalidTask;
    return if (eq(u8, args[2], "0")) 0 else decimal(u32, args[2]);
}

pub fn request(args: []const Text, a: A, id: Id) !?Op {
    if (args.len != 0 and eq(u8, args[0], "ls")) {
        _ = try cursor(args);
        return null;
    }
    if (args.len == 2 and eq(u8, args[0], "cancel")) {
        _ = try Id.parse(args[1]);
        return .{ .op = .cancel, .id = args[1] };
    }
    if ((args.len != 3 and args.len != 5) or !eq(u8, args[0], "watch") or !eq(u8, args[args.len - 2], "--")) return error.InvalidTask;
    if (args.len == 3) return error.MissingTimeout;
    if (!eq(u8, args[1], "--timeout-s")) return error.InvalidTask;
    const timeout = try decimal(u32, args[2]);
    const cmd = args[args.len - 1];
    try validSpec(cmd, timeout);
    return .{ .op = .watch, .id = try id.text(a), .command = cmd, .timeout_s = timeout };
}

pub const Table = struct {
    slots: std.AutoHashMapUnmanaged(u32, Slot) = .empty,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    limit: u32,
    first_free: u32 = 0,
    running: u32 = 0,

    pub fn deinit(t: *Table, a: A) void {
        t.ids.deinit(a);
        t.slots.deinit(a);
    }

    pub fn get(t: *const Table, slot: u32) ?Slot {
        return t.slots.get(slot);
    }

    pub fn find(t: *const Table, id: Text) ?u32 {
        return t.ids.get(id);
    }

    fn insert(t: *Table, slot: Slot) void {
        t.slots.putAssumeCapacityNoClobber(slot.slot, slot);
        t.ids.putAssumeCapacityNoClobber(slot.id, slot.slot);
        if (slot.state == .running or slot.state == .cancel_requested) t.running += 1;
    }

    pub fn cancel(t: *Table, id: Text) !void {
        const i = t.find(id) orelse return error.TaskNotFound;
        const slot = t.slots.getPtr(i).?;
        switch (slot.state) {
            .ready => return error.AlreadyFinished,
            .staged => {
                _ = t.ids.remove(id);
                _ = t.slots.remove(i);
                t.first_free = @min(t.first_free, i);
            },
            .running, .cancel_requested => slot.state = .cancel_requested,
        }
    }

    fn apply(t: *Table, op: Op, id: Id) !void {
        switch (op.op) {
            .watch => {
                if (!std.meta.eql(try Id.parse(op.id), id) or t.find(op.id) != null) return error.InvalidTask;
                try validSpec(op.command orelse return error.InvalidTask, op.timeout_s orelse return error.InvalidTask);
                // Within a fold only staged cancellations can reopen an earlier hole.
                if (t.slots.count() >= t.limit) return error.TaskLimit;
                while (t.slots.contains(t.first_free)) t.first_free += 1;
                t.insert(.{ .slot = t.first_free, .id = op.id, .state = .staged });
            },
            .cancel => {
                if (op.command != null or op.timeout_s != null) return error.InvalidTask;
                try t.cancel(op.id);
            },
        }
    }
};

pub fn fold(a: A, s: State, staged: Staging) !Table {
    if (s.v != 1 or staged.v != 1 or s.epoch == 0 or s.call == 0 or s.call > 1024 or s.capacity > capacity or s.slots.len > max_pending or s.remaining_ops > max_batch) return error.InvalidTask;
    if (!validHex(s.tx, 32) or !eq(u8, s.tx, staged.tx) or s.epoch != staged.epoch or s.call != staged.call) return error.InvalidTask;
    if (staged.ops.len > @min(max_call, s.remaining_ops)) return error.TaskLimit;
    var table: Table = .{ .limit = s.capacity };
    errdefer table.deinit(a);
    const n: u32 = @intCast(@min(max_pending, s.slots.len + staged.ops.len));
    try table.slots.ensureTotalCapacity(a, n);
    try table.ids.ensureTotalCapacity(a, n);
    for (s.slots, 0..) |slot, i| {
        const id = try Id.parse(slot.id);
        if (!id.validSlot(slot.slot) or (i != 0 and s.slots[i - 1].slot >= slot.slot) or table.find(slot.id) != null) return error.InvalidTask;
        if (id.epoch > s.epoch or (id.epoch == s.epoch and id.call >= s.call) or (id.epoch == s.epoch and id.op != handover_op) != (slot.state == .staged)) return error.InvalidTask;
        if (slot.progress) |p| try p.validate();
        table.insert(slot);
    }
    for (staged.ops, 1..) |op, i| try table.apply(op, .{ .epoch = s.epoch, .call = s.call, .op = @intCast(i) });
    return table;
}

/// Mailbox identities contain no borrowed pointers, even after Meta replacement.
pub const Token = struct {
    slot: u32,
    generation: u64,
    control: u64,
    id: m.BlobHash,
    origin_head: m.NodeId,
    branch: m.BlobHash,
};

test "strict native task tokens and limits; cancellation does not free running capacity" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id: Id = .{ .epoch = 2, .call = 1, .op = 1 };
    for ([_]Text{ "bg-0-2-1", "bg-3-1-00", "bg-2-1025-1", "bg-3-2-18", "bg-03-1-2", "bg-2-3-1-", "bg-+1-1-1", "bg-2-1-1_0" }) |bad| try t.expectError(error.InvalidTask, Id.parse(bad));
    try t.expectError(error.MissingTimeout, request(&.{ "watch", "--", "true" }, a, id));
    for ([_]Text{ "1", "86400" }) |n| try t.expectEqual(try decimal(u32, n), (try request(&.{ "watch", "--timeout-s", n, "--", "true" }, a, id)).?.timeout_s.?);
    var long: [4097]u8 = @splat('x');
    for ([_]Text{ "", "\xff", "a\x00b", &long }) |cmd| try t.expectError(error.InvalidTask, request(&.{ "watch", "--timeout-s", "1", "--", cmd }, a, id));
    for ([_]Text{ "0", "86401", "3.5" }) |n| try t.expectError(error.InvalidTask, request(&.{ "watch", "--timeout-s", n, "--", "true" }, a, id));
    const prefix = "{\"op\":\"watch\",\"id\":\"bg-2-1-1\",";
    for ([_]Text{ "\"timeout_s\":\"10\"}", "\"command\":null}", "\"command\":[120]}", "\"timeout_s\":1.0}", "\"extra\":0}", "\"command\":\"a\",\"command\":\"b\"}", "\"command\":\"a\"}{}" }) |suffix| {
        if (decode(Op, a, try a.print("{s}{s}", .{ prefix, suffix }))) |_| return error.AcceptedInvalidWire else |_| {}
    }
    const s: State = .{
        .v = 1,
        .tx = "0123456789abcdef0123456789abcdef",
        .epoch = 2,
        .call = 1,
        .capacity = 4,
        .remaining_ops = 64,
        .slots = &.{ .{
            .slot = 0,
            .id = "bg-1-1-1",
            .state = .running,
        }, .{
            .slot = 1,
            .id = "bg-1-1-2",
            .state = .running,
        }, .{
            .slot = 2,
            .id = "bg-1-1-3",
            .state = .ready,
        }, .{
            .slot = 3,
            .id = "bg-1-1-4",
            .state = .cancel_requested,
        } },
    };
    var st = empty(s);
    var ops: [17]Op = @splat(.{ .op = .cancel, .id = "bg-1-1-1" });
    st.ops = &ops;
    try t.expectError(error.TaskLimit, fold(a, s, st));
    st.ops = ops[0..16];
    try t.expect((try fold(a, s, st)).get(0).?.state == .cancel_requested);
    ops[15] = .{ .op = .watch, .id = "bg-2-1-16", .command = "true", .timeout_s = 120 };
    try t.expectError(error.TaskLimit, fold(a, s, st));
    ops[15].id = "bg-2-1-15";
    try t.expectError(error.InvalidTask, fold(a, s, st));
    ops[15] = .{ .op = .cancel, .id = "bg-1-1-3" };
    try t.expectError(error.AlreadyFinished, fold(a, s, st));
}

test "handoff enums require names and origin heads require unsigned integer tokens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "\"0\"", "\"1\"", "0", "1" }) |tag| {
        const wire = try a.print("{{\"op\":{s},\"id\":\"bg-1-1-1\"}}", .{tag});
        try t.expectError(error.InvalidTask, decode(Op, a, wire));
    }
    try t.expect((try decode(Op, a, "{\"op\":\"cancel\",\"id\":\"bg-1-1-1\"}")).op == .cancel);
    for ([_]Text{ "", "-1", "1.0", "1e0" }) |token| try t.expectError(error.InvalidTask, strict(m.NodeId, .{ .number_string = token }));
    try t.expectError(error.InvalidTask, strict(m.NodeId, .{ .string = "1" }));
    try strict(m.NodeId, .{ .number_string = "42" });
}

test "S1 ls cursor uses native decimal u32" {
    const id: Id = .{ .epoch = 2, .call = 1, .op = 1 };
    for ([_]Text{ "0", "100", "65536" }) |n| try std.testing.expect(try request(&.{ "ls", "--cursor", n }, std.testing.allocator, id) == null);
    for ([_]Text{ "", "-1", "+2", "1_0", "4294967296" }) |n| try std.testing.expectError(error.InvalidTask, request(&.{ "ls", "--cursor", n }, std.testing.allocator, id));
}

test "S1 dynamic table validates ordered slots, IDs and reuses the lowest hole" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 65536), capacity);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const slots = try a.alloc(Slot, capacity);
    for (slots, 0..) |*slot, i| slot.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1-1", .{i + 1}), .state = .running };
    var s: State = .{ .v = 1, .tx = "00000000000000000000000000000000", .epoch = 70000, .call = 2, .capacity = capacity, .remaining_ops = 64, .slots = slots };
    var st = empty(s);
    for ([_]usize{ 1, 5, 257, capacity }) |n| {
        s.slots = slots[0..n];
        const table = try fold(a, s, st);
        try t.expectEqual(n - 1, table.find(slots[n - 1].id).?);
    }
    st.ops = &.{.{ .op = .watch, .id = "bg-70000-2-1", .command = &@as([4096]u8, @splat('x')), .timeout_s = 1 }};
    try t.expectError(error.TaskLimit, fold(a, s, st));
    s.capacity = capacity + 1;
    try t.expectError(error.InvalidTask, fold(a, s, st));
    s.capacity = 2;
    s.slots = slots[capacity - 1 ..];
    try t.expectEqual(0, (try fold(a, s, st)).find(st.ops[0].id).?);
    s.slots = slots[capacity - 2 ..];
    try t.expectError(error.TaskLimit, fold(a, s, st));
    s.capacity = capacity;
    s.slots = slots[0..3];
    slots[1].id = "bg-70000-1-1";
    slots[1].state = .staged;
    st.ops = &.{ .{ .op = .cancel, .id = slots[1].id }, .{ .op = .watch, .id = "bg-70000-2-2", .command = "true", .timeout_s = 1 } };
    try t.expectEqual(1, (try fold(a, s, st)).find(st.ops[1].id).?);
    s.remaining_ops = 1;
    try t.expectError(error.TaskLimit, fold(a, s, st));
    s.remaining_ops = 65;
    try t.expectError(error.InvalidTask, fold(a, s, st));
    s.remaining_ops = 64;
    slots[2].slot = 1;
    try t.expectError(error.InvalidTask, fold(a, s, st));
    slots[2].slot = 2;
    slots[2].id = slots[0].id;
    try t.expectError(error.InvalidTask, fold(a, s, st));
}

test "S3 cuts require a discarded byte and exactly the saved offset" {
    const t = std.testing;
    var p: Progress = .{ .cut = .archive_max, .cut_offset = 4, .observed_bytes = 5, .saved_bytes = 4, .log_incomplete = true };
    try p.validate();
    p.log_incomplete = false;
    try t.expectError(error.InvalidBackground, p.validate());
    p.log_incomplete = true;
    p.observed_bytes = 4;
    try t.expectError(error.InvalidBackground, p.validate());
    p.observed_bytes = 10;
    p.cut_offset = 2;
    try t.expectError(error.InvalidBackground, p.validate());
    p.cut_offset = null;
    try t.expectError(error.InvalidBackground, p.validate());
    p.cut = null;
    p.archive_error = .write;
    try p.validate();
}

test "pausedMessage formats dynamic limits and pausedPrefix matches only valid prefixes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Auto paused 6/6 · send a message", pausedMessage(&buf, 6, 6));
    try t.expectEqualStrings("Auto paused 12800/12800 · send a message", pausedMessage(&buf, 12800, 12800));
    try t.expectEqualStrings("Auto paused 4294967295/4294967295 · send a message", pausedMessage(&buf, std.math.maxInt(u32), std.math.maxInt(u32)));
    try t.expectEqualStrings("Auto paused 12800/12800 · send a message", pausedPrefix("Auto paused 12800/12800 · send a message · 1 failed").?);
    try t.expectEqualStrings("Auto paused 10/6 · send a message", pausedPrefix("Auto paused 10/6 · send a message").?);
    for ([_]Text{ "", "1 failed", "Auto paused 0/0 · send a message", "Auto paused 6/6", "Auto paused a/6 · send a message" }) |bad|
        try t.expect(pausedPrefix(bad) == null);
}
