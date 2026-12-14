//! Domain values borrow immutable bytes; the caller owns their lifetime.

const std = @import("std");

pub const context = @import("context.zig");
pub const feedback = @import("feedback.zig");
pub const prompt = @import("prompt.zig");
pub const task = @import("task.zig");

pub const BackgroundResult = task.Result;
pub const Role = enum { agent, advisor };

/// Unicode White_Space. Decide admission without normalizing the user's bytes.
pub fn isBlank(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
        else => return false,
    };
    return true;
}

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
};

/// A projection, never part of a journal node. Preserve usage verbatim for
/// meta; neither its historical context nor its capacity drives this view.
pub const Budget = struct {
    usage: MeterSnapshot = .{},
    capacity: u64 = 0,
    soft_budget: u64 = 0,
    last_in: ?u64 = null,
    last_cached: ?u64 = null,
    last_out: ?u64 = null,
    last_stale: bool = false,
    file: context.FileStats = .{},
    lineage_users: usize = 0,
    context_edits: u64 = 0,

    pub fn configured(b: Budget, window: u64, soft: u64) Budget {
        var view = b;
        view.capacity = window;
        view.soft_budget = soft;
        return view;
    }

    pub fn measured(b: Budget, u: MeterSnapshot) Budget {
        var next = b;
        next.usage.include(u);
        next.last_in = u.input;
        next.last_cached = u.cached;
        next.last_out = u.output;
        next.last_stale = false;
        return next;
    }

    /// An edit precedes the turn whose tools made it in the journal. Only the
    /// second completed turn after that node has measured the changed input.
    pub fn projected(b: Budget, file: context.FileStats, last_edit: ?u64) Budget {
        var view = b;
        view.file = file;
        if (last_edit) |at| view.last_stale = view.usage.turn - at <= 1;
        return view;
    }

    fn percent(used: ?u64, limit: u64) ?u8 {
        if (limit == 0) return null;
        return @intCast(@min(100, @as(u128, used orelse return null) * 100 / limit));
    }

    pub fn inputPercent(b: Budget) ?u8 {
        return if (b.last_stale) null else percent(b.last_in, b.capacity);
    }

    /// Unlike the capacity bar, a soft budget reports the full overrun.
    pub fn softPercent(b: Budget) ?u128 {
        if (b.soft_budget == 0 or b.last_stale) return null;
        const used = b.last_in orelse return null;
        return @as(u128, used) * 100 / b.soft_budget;
    }

    pub fn softExceeded(b: Budget) bool {
        return !b.last_stale and b.soft_budget != 0 and (b.last_in orelse 0) >= b.soft_budget;
    }

    pub fn cachePercent(b: Budget) ?u8 {
        return percent(b.usage.cached, b.usage.input);
    }
};

pub const EditSummary = struct {
    before_bytes: usize = 0,
    after_bytes: usize = 0,
    before_rows: usize = 0,
    after_rows: usize = 0,
    after_notes: usize = 0,
    users_removed: usize = 0,
    users_added: usize = 0,
    tools_altered: usize = 0,
};

pub const CommandSpec = struct { command: []const u8, timeout_s: u32 = 120, cwd: ?[]const u8 = null };
pub const Call = struct { call_id: []const u8, name: []const u8 = "bash", args: CommandSpec };

pub const Intent = struct {
    call_id: []const u8,
    command: []const u8 = "",
    cwd: []const u8 = "",

    /// IDs are authoritative. A legacy or partially detailed list is still locked.
    pub fn join(a: std.mem.Allocator, ids: []const []const u8, details: []const Intent) ![]const Intent {
        var positions = std.StringHashMap(usize).init(a);
        defer positions.deinit();
        const out = try a.alloc(Intent, ids.len);
        errdefer a.free(out);
        for (ids, 0..) |id, i| {
            const entry = try positions.getOrPut(id);
            if (id.len == 0 or entry.found_existing) return error.InvalidIntent;
            entry.value_ptr.* = i;
            out[i] = .{ .call_id = id };
        }
        for (details) |detail| {
            const entry = positions.fetchRemove(detail.call_id) orelse return error.InvalidIntent;
            out[entry.value] = detail;
        }
        return out;
    }
};

pub const Action = enum { cancel, rewind, branch, clear, segment };

pub const CallState = enum {
    queued,
    not_started,
    running,
    ok,
    failed,
    timed_out,
    cancelled,
    unknown,

    /// A returned tool with no exit code failed; an unreaped intent is unknown.
    pub fn terminal(code: ?u8, timed_out: bool, cancelled: bool) CallState {
        if (cancelled) return .cancelled;
        if (timed_out) return .timed_out;
        return if (code != 0) .failed else .ok;
    }
};

pub const CallFact = struct {
    call_id: []const u8,
    command: []const u8,
    state: CallState,
    code: ?u8 = null,
    bytes: u64 = 0,
    ms: u64 = 0,
    archive: ?[]const u8 = null,
    log_incomplete: bool = false,

    pub fn finished(tool: ToolExec) CallFact {
        return .{
            .call_id = tool.call_id,
            .command = tool.command,
            .state = tool.state(),
            .code = tool.exit_code,
            .bytes = tool.total_bytes,
            .ms = tool.duration_ms,
            .archive = tool.spill_path,
            .log_incomplete = tool.log_incomplete,
        };
    }
};

pub const Interruption = struct { action: Action, calls: []const CallFact };

pub const TurnSummary = struct {
    total: usize = 0,
    failed: usize = 0,
    timed_out: usize = 0,
    cancelled: usize = 0,

    pub fn include(s: *TurnSummary, tool: ToolExec) void {
        s.total += 1;
        switch (tool.state()) {
            .ok => {},
            .failed => s.failed += 1,
            .timed_out => s.timed_out += 1,
            .cancelled => s.cancelled += 1,
            .queued, .running, .not_started, .unknown => unreachable,
        }
    }
};

pub const SessionInit = struct {
    initial_shell: ShellSnapshot,
    base_env_hash: BlobHash,
    model: []const u8,
    prompt_hash: BlobHash,
};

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

    pub fn state(tool: ToolExec) CallState {
        return CallState.terminal(tool.exit_code, tool.timed_out, tool.cancelled);
    }
};

pub const NodeKind = union(enum) {
    session_init: SessionInit,
    user_message: struct { text: []const u8, source: enum { prompt, steer } = .prompt },
    model_turn: ModelTurn,
    tool_exec: ToolExec,
    context_edit: struct { prev_hash: BlobHash, snapshot_blob: BlobHash }, // snapshot_blob is also the post hash
    background_result: BackgroundResult,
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
    _ = task;
    _ = prompt;
    _ = @import("model_test.zig");
}

test "human input rejects only Unicode White_Space" {
    try std.testing.expect(isBlank("\t\n\x0b\x0c\r \u{85}\u{a0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}"));
    for ([_][]const u8{ " \xff", "hi\u{3000}there", "\u{200b}", "\u{feff}" }) |s| try std.testing.expect(!isBlank(s));
}
