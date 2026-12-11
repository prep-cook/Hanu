//! One closed-history grammar, shared by editing, publication and replay.
const std = @import("std");
const m = @import("types.zig");
const A = std.mem.Allocator;
pub const max_bytes = 8 * 1024 * 1024;
pub const ResolvedBlob = struct { hash: m.BlobHash, bytes: []const u8 };
pub const WorkingSnapshot = struct { bytes: []const u8, shell: m.ShellSnapshot, closed: bool };
const Row = struct {
    kind: enum { user, assistant, tool_output, note },
    id: ?[]const u8 = null,
    tokens_est: ?u64 = null,
    text: ?[]const u8 = null,
    tool_calls: ?[]const m.Call = null,
    opaque_ref: ?[]const u8 = null,
    opaque_refs: ?[]const []const u8 = null,
    call_id: ?[]const u8 = null,
    output: ?[]const u8 = null,
    meter: ?[]const u8 = null,
};
fn authorize(ref: []const u8, allowed: []const m.BlobHash) !void {
    const h = m.BlobHash.parse(ref) catch return error.InvalidOpaqueRef;
    for (allowed) |ok| if (h.eql(ok)) return;
    return error.UnauthorizedBlob;
}

pub fn validateWorkingContext(gpa: A, bytes: []const u8, allowed: []const m.BlobHash) !void {
    if (bytes.len > max_bytes) return error.ContextTooLarge;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var seen = std.StringHashMap(void).init(a);
    var pending: []const m.Call = &.{};
    var user_open = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.index == null) break;
        const row = std.json.parseFromSliceLeaky(Row, a, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidJsonl,
        };
        if (row.kind != .tool_output and (pending.len != 0 or row.call_id != null or row.output != null or row.meter != null)) return error.UnclosedCalls;
        if (row.kind != .assistant and (row.opaque_ref != null or row.opaque_refs != null or row.tool_calls != null)) return error.InvalidRow;
        switch (row.kind) {
            .user, .note => {
                if (row.text == null) return error.InvalidRow;
                if (row.kind == .user) user_open = true;
            },
            .assistant => {
                pending = row.tool_calls orelse &.{};
                if (row.text == null and pending.len == 0 and row.opaque_ref == null and row.opaque_refs == null) return error.InvalidRow;
                for (pending) |call| {
                    if (call.call_id.len == 0 or !std.mem.eql(u8, call.name, "bash") or call.args.timeout_s == 0 or call.args.timeout_s > 86400) return error.InvalidCall;
                    if ((try seen.getOrPut(call.call_id)).found_existing) return error.DuplicateCall;
                }
                if (row.opaque_ref) |ref| try authorize(ref, allowed);
                if (row.opaque_refs) |refs| for (refs) |ref| try authorize(ref, allowed);
                user_open = false;
            },
            .tool_output => {
                if (row.text != null or row.output == null or pending.len == 0 or !std.mem.eql(u8, row.call_id orelse return error.InvalidRow, pending[0].call_id)) return error.UnmatchedOutput;
                pending = pending[1..];
            },
        }
    }
    if (pending.len != 0 or user_open) return error.OpenTurn;
}
fn appendRow(a: A, out: *std.ArrayList(u8), row: Row) !void {
    const line = try std.json.Stringify.valueAlloc(a, row, .{ .emit_null_optional_fields = false });
    defer a.free(line);
    const need_lf = out.items.len > 0 and out.items[out.items.len - 1] != '\n';
    if (line.len + 1 + @as(usize, @intFromBool(need_lf)) > max_bytes - out.items.len) return error.ContextTooLarge;
    if (need_lf) try out.append(a, '\n');
    try out.appendSlice(a, line);
    try out.append(a, '\n');
}
fn lookup(resolved: []const ResolvedBlob, h: m.BlobHash) ![]const u8 {
    for (resolved) |b| if (b.hash.eql(h)) {
        if (!m.BlobHash.of(b.bytes).eql(h)) return error.BlobMismatch;
        return b.bytes;
    };
    return error.MissingBlob;
}
pub fn materialize(a: A, tree: m.EventTree, head: m.NodeId, resolved: []const ResolvedBlob) !WorkingSnapshot {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var path: std.ArrayList(*const m.EventNode) = .empty;
    var cursor: ?m.NodeId = head;
    while (cursor) |id| {
        const n = try tree.get(id);
        try path.append(tmp, n);
        cursor = n.parent_id;
    }
    std.mem.reverse(*const m.EventNode, path.items);
    var allowed: std.ArrayList(m.BlobHash) = .empty;
    var start: usize = 0;
    var shell = path.items[0].kind.session_init.initial_shell;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (path.items, 0..) |n, i| switch (n.kind) {
        .context_edit => start = i,
        .model_turn => |turn| {
            if (turn.status == .completed) try allowed.appendSlice(tmp, turn.opaque_blobs);
        },
        else => {},
    };
    if (start != 0) {
        for (path.items[0..start]) |n| if (n.kind == .tool_exec) {
            if (n.kind.tool_exec.next_shell) |s| {
                shell = s;
            }
        };
        const baseline = try lookup(resolved, path.items[start].kind.context_edit.snapshot_blob);
        try validateWorkingContext(tmp, baseline, allowed.items);
        try out.appendSlice(a, baseline);
    }
    var committed = out.items.len;
    var staged_shell = shell;
    var pending: []const m.Call = &.{};
    var closed = true;
    for (path.items[start + 1 ..]) |n| switch (n.kind) {
        .session_init, .context_edit => unreachable,
        .user_message => |msg| {
            if (pending.len != 0) return error.UnclosedCalls;
            try appendRow(a, &out, .{ .kind = .user, .text = msg.text });
            closed = false;
        },
        .model_turn => |turn| {
            if (pending.len != 0) return error.UnclosedCalls;
            if (turn.status == .incomplete) {
                out.shrinkRetainingCapacity(committed);
                closed = true;
                continue;
            }
            const refs = try tmp.alloc([]const u8, turn.opaque_blobs.len);
            for (turn.opaque_blobs, refs) |hash, *ref| {
                ref.* = try tmp.dupe(u8, &hash.hex());
            }
            try appendRow(a, &out, .{ .kind = .assistant, .text = turn.assistant_text, .tool_calls = if (turn.tool_calls.len == 0) null else turn.tool_calls, .opaque_ref = if (refs.len == 1) refs[0] else null, .opaque_refs = if (refs.len > 1) refs else null });
            pending = turn.tool_calls;
            closed = pending.len == 0;
            if (closed) committed = out.items.len;
        },
        .tool_exec => |tool| {
            if (pending.len == 0 or !std.mem.eql(u8, pending[0].call_id, tool.call_id)) return error.UnmatchedOutput;
            try appendRow(a, &out, .{ .kind = .tool_output, .call_id = tool.call_id, .output = tool.head_tail_output });
            pending = pending[1..];
            if (tool.next_shell) |s| {
                if (tool.cancelled or tool.timed_out or tool.exit_code == null) return error.InvalidShellCommit;
                staged_shell = s;
            }
            if (pending.len == 0) {
                closed = true;
                committed = out.items.len;
                shell = staged_shell;
            }
        },
    };
    out.shrinkRetainingCapacity(committed);
    try validateWorkingContext(tmp, out.items, allowed.items);
    return .{ .bytes = try out.toOwnedSlice(a), .shell = shell, .closed = closed };
}
