//! The handoff describes intentions only. No command, shell or output belongs in a result.

const std = @import("std");
const m = @import("types.zig");
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
pub const capacity = 4;
pub const max_saved = 64 * 1024 * 1024;
pub const max_batch = 64;
pub const max_call = 16;
pub const auto_limit = 6;
pub const paused = "Auto paused 6/6 · send a message";
pub const rapid = "rapid exits · /bg · send a message";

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
        if (it.next() != null or id.call > 1024 or id.op > max_call) return error.InvalidTask;
        return id;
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

pub const Result = struct {
    id: Text,
    origin_head: m.NodeId,
    branch_ref: Text,
    status: enum { exited, timeout, cancelled, signaled, spawn_failed },
    exit_code: ?u8,
    duration_ms: u64,
    observed_bytes: u64,
    saved_bytes: u64,
    archive: ?Text,
    log_incomplete: bool,

    pub fn validate(r: Result) !void {
        var buf: [128]u8 = undefined;
        const path = try archivePath(&buf, r.id);
        if (r.origin_head == .root or !validHex(r.branch_ref, 64) or (r.status == .exited) != (r.exit_code != null)) return error.InvalidBackground;
        if (r.saved_bytes > max_saved or r.saved_bytes > r.observed_bytes or (!r.log_incomplete and r.saved_bytes != r.observed_bytes)) return error.InvalidBackground;
        if (r.archive) |p| {
            if (!eq(u8, path, p)) return error.InvalidBackground;
        } else if (r.saved_bytes != 0) return error.InvalidBackground;
    }
};

pub const Slot = struct { slot: u8, id: Text, state: enum { running, cancel_requested, ready, staged } };

pub const State = struct {
    v: u8,
    tx: Text,
    epoch: u64,
    call: u16,
    capacity: u8,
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

pub fn request(args: []const Text, a: A, id: Id) !?Op {
    if (args.len == 1 and eq(u8, args[0], "ls")) return null;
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
    slots: [capacity]?Slot = @splat(null),

    pub fn list(t: Table, buf: *[capacity]Slot) []const Slot {
        var n: usize = 0;
        for (t.slots) |entry| if (entry) |s| {
            buf[n] = s;
            n += 1;
        };
        return buf[0..n];
    }

    pub fn find(t: Table, id: Text) ?usize {
        for (t.slots, 0..) |entry, i| if (entry) |s| {
            if (eq(u8, id, s.id)) return i;
        };
        return null;
    }

    pub fn cancel(t: *Table, id: Text) !void {
        const i = t.find(id) orelse return error.TaskNotFound;
        switch (t.slots[i].?.state) {
            .ready => return error.AlreadyFinished,
            .staged => t.slots[i] = null,
            .running, .cancel_requested => t.slots[i].?.state = .cancel_requested,
        }
    }

    fn apply(t: *Table, op: Op, id: Id) !void {
        switch (op.op) {
            .watch => {
                if (!std.meta.eql(try Id.parse(op.id), id) or t.find(op.id) != null) return error.InvalidTask;
                try validSpec(op.command orelse return error.InvalidTask, op.timeout_s orelse return error.InvalidTask);
                for (&t.slots, 0..) |*entry, i| if (entry.* == null) {
                    entry.* = .{ .slot = @intCast(i), .id = op.id, .state = .staged };
                    return;
                };
                return error.TaskLimit;
            },
            .cancel => {
                if (op.command != null or op.timeout_s != null) return error.InvalidTask;
                try t.cancel(op.id);
            },
        }
    }
};

pub fn fold(s: State, staged: Staging) !Table {
    if (s.v != 1 or staged.v != 1 or s.epoch == 0 or s.call == 0 or s.call > 1024 or s.capacity != capacity or s.remaining_ops > max_batch) return error.InvalidTask;
    if (!validHex(s.tx, 32) or !eq(u8, s.tx, staged.tx) or s.epoch != staged.epoch or s.call != staged.call) return error.InvalidTask;
    if (staged.ops.len > @min(max_call, s.remaining_ops)) return error.TaskLimit;
    var table: Table = .{};
    for (s.slots, 0..) |slot, i| {
        const id = try Id.parse(slot.id);
        if (slot.slot >= capacity or (i != 0 and s.slots[i - 1].slot >= slot.slot) or table.find(slot.id) != null) return error.InvalidTask;
        if (id.epoch > s.epoch or (id.epoch == s.epoch and id.call >= s.call) or (id.epoch == s.epoch) != (slot.state == .staged)) return error.InvalidTask;
        table.slots[slot.slot] = slot;
    }
    for (staged.ops, 1..) |op, i| try table.apply(op, .{ .epoch = s.epoch, .call = s.call, .op = @intCast(i) });
    return table;
}

/// Mailbox identities contain no borrowed pointers, even after Meta replacement.
pub const Token = struct {
    slot: u8,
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
    for ([_]Text{ "bg-0-2-1", "bg-3-1-00", "bg-2-1025-1", "bg-3-2-17", "bg-03-1-2", "bg-2-3-1-", "bg-+1-1-1", "bg-2-1-1_0" }) |bad| try t.expectError(error.InvalidTask, Id.parse(bad));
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
    try t.expectError(error.TaskLimit, fold(s, st));
    st.ops = ops[0..16];
    try t.expect((try fold(s, st)).slots[0].?.state == .cancel_requested);
    ops[15] = .{ .op = .watch, .id = "bg-2-1-16", .command = "true", .timeout_s = 120 };
    try t.expectError(error.TaskLimit, fold(s, st));
    ops[15].id = "bg-2-1-15";
    try t.expectError(error.InvalidTask, fold(s, st));
    ops[15] = .{ .op = .cancel, .id = "bg-1-1-3" };
    try t.expectError(error.AlreadyFinished, fold(s, st));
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
