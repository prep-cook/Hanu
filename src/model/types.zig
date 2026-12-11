//! Domain values borrow immutable bytes; the caller owns their lifetime.
const std = @import("std");
pub const context = @import("context.zig");
pub const prompt = @import("prompt.zig");
pub const NodeId = enum(u64) { root = 0, _ };
pub const Epoch = enum(u64) { initial = 1, _ };
pub const BlobHash = struct {
    digest: [32]u8,
    pub fn of(bytes: []const u8) BlobHash {
        var h: BlobHash = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h.digest, .{});
        return h;
    }
    pub fn hex(h: BlobHash) [64]u8 {
        return std.fmt.bytesToHex(h.digest, .lower);
    }
    pub fn parse(text: []const u8) !BlobHash {
        var h: BlobHash = undefined;
        if (text.len != 64) return error.InvalidHash;
        _ = std.fmt.hexToBytes(&h.digest, text) catch return error.InvalidHash;
        return h;
    }
    pub fn eql(a: BlobHash, b: BlobHash) bool {
        return std.mem.eql(u8, &a.digest, &b.digest);
    }
};
pub const EnvEntry = struct { key: []const u8, value: ?[]const u8 }; // null means unset, not empty
pub const ShellSnapshot = struct { cwd: []const u8, env_delta: []const EnvEntry = &.{} };
pub const ProgramStatus = union(enum) {
    idle,
    working: struct { msg: ?[]const u8 = null, progress: ?u8 = null },
    done: struct { msg: ?[]const u8 = null },
    blocked: struct { kind: enum { permission, question, auth }, msg: ?[]const u8 = null },
    @"error": struct { msg: ?[]const u8 = null },
};
pub const MeterSnapshot = struct {
    context: u64 = 0,
    capacity: u64 = 0,
    input: u64 = 0,
    cached: u64 = 0,
    output: u64 = 0,
    cost_microusd: u64 = 0,
    turn: u64 = 0,
    elapsed_s: u64 = 0,
    pub fn include(m: *MeterSnapshot, turn_usage: MeterSnapshot) void {
        m.input +|= turn_usage.input;
        m.cached +|= turn_usage.cached;
        m.output +|= turn_usage.output;
        m.turn += 1;
        m.context = turn_usage.context;
        m.capacity = turn_usage.capacity;
        m.cost_microusd +|= turn_usage.cost_microusd;
        m.elapsed_s = turn_usage.elapsed_s;
    }
    pub fn formatForModel(m: MeterSnapshot, a: std.mem.Allocator) ![]const u8 {
        return a.print("[meter ctx={d}/{d} in={d} cached={d} out={d} cost=${d}.{d:0>6} turn={d} elapsed={d}s]", .{ m.context, m.capacity, m.input, m.cached, m.output, m.cost_microusd / 1_000_000, m.cost_microusd % 1_000_000, m.turn, m.elapsed_s });
    }
};
pub const CommandSpec = struct { command: []const u8, timeout_s: u32 = 120, cwd: ?[]const u8 = null };
pub const Call = struct { call_id: []const u8, name: []const u8 = "bash", args: CommandSpec };
pub const SessionInit = struct { initial_shell: ShellSnapshot, base_env_hash: BlobHash, model: []const u8, prompt_hash: BlobHash };
pub const ModelTurn = struct {
    assistant_text: []const u8 = "",
    reasoning_summary: []const u8 = "",
    tool_calls: []const Call = &.{},
    opaque_blobs: []const BlobHash = &.{},
    usage: MeterSnapshot = .{},
    status: enum { completed, incomplete } = .completed,
};
pub const ToolExec = struct {
    call_id: []const u8,
    command: []const u8 = "",
    effective_cwd: []const u8 = "",
    exit_code: ?u8 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    head_tail_output: []const u8 = "",
    total_bytes: u64 = 0,
    spill_path: ?[]const u8 = null,
    log_incomplete: bool = false,
    duration_ms: u64 = 0,
    next_shell: ?ShellSnapshot = null,
};
pub const NodeKind = union(enum) {
    session_init: SessionInit,
    user_message: struct { text: []const u8, source: enum { prompt, steer } = .prompt },
    model_turn: ModelTurn,
    tool_exec: ToolExec,
    context_edit: struct { prev_hash: BlobHash, snapshot_blob: BlobHash }, // snapshot_blob is also the post hash
};
pub const EventNode = struct { id: NodeId, parent_id: ?NodeId, kind: NodeKind, ts_ms: i64 = 0 };
pub const EventTree = struct {
    nodes: []const EventNode,
    pending: []const EventNode = &.{}, // read-only candidate suffix; never published by a projection
    pub const Walk = struct {
        tree: EventTree,
        id: ?NodeId,
        pub fn next(w: *Walk) !?*const EventNode {
            const n = try w.tree.get(w.id orelse return null);
            w.id = n.parent_id;
            return n;
        }
    };
    pub fn ancestors(tree: EventTree, head: NodeId) Walk {
        return .{ .tree = tree, .id = head };
    }
    pub fn lineage(tree: EventTree, arena: std.mem.Allocator, head: NodeId) ![]const *const EventNode {
        var path: std.ArrayList(*const EventNode) = .empty;
        var walk = tree.ancestors(head);
        while (try walk.next()) |n| try path.append(arena, n);
        std.mem.reverse(*const EventNode, path.items);
        return path.items;
    }
    pub fn get(tree: EventTree, id: NodeId) !*const EventNode {
        const i = @backingInt(id);
        const n = if (i < tree.nodes.len) &tree.nodes[i] else if (i - tree.nodes.len < tree.pending.len) &tree.pending[i - tree.nodes.len] else return error.InvalidNode;
        if (n.id != id or (i == 0) != (n.kind == .session_init) or (i == 0) != (n.parent_id == null)) return error.InvalidNode;
        if (n.parent_id) |p| if (@backingInt(p) >= i) return error.InvalidParent;
        return n;
    }
};

test {
    _ = context;
    _ = prompt;
    _ = @import("model_test.zig");
}
