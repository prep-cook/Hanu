//! One skip link per journal batch keeps ancestor checks independent of batch size.
const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const History = @This();

const Batch = struct {
    parent: m.NodeId,
    jump: m.NodeId,
    depth: usize,
    move: ?m.task.Id,
    first: usize,
    end: usize,
};

batches: std.AutoHashMapUnmanaged(m.NodeId, Batch) = .empty,
calls: std.ArrayList(bool) = .empty,
settled: std.StringHashMapUnmanaged(m.NodeId) = .empty,

pub fn deinit(h: *History, a: A) void {
    h.batches.deinit(a);
    h.calls.deinit(a);
    h.settled.deinit(a);
}

fn ancestor(h: *const History, head: m.NodeId, depth: usize) m.NodeId {
    var id = head;
    while (true) {
        const b = h.batches.get(id).?;
        if (b.depth <= depth) return id;
        id = if (h.batches.get(b.jump).?.depth >= depth) b.jump else b.parent;
    }
}

pub fn add(h: *History, a: A, nodes: []const m.EventNode) !void {
    const parent = nodes[0].parent_id orelse .root;
    const depth = if (nodes[0].parent_id == null) 0 else h.batches.get(parent).?.depth + 1;
    const first = h.calls.items.len;
    for (nodes) |n| if (n.kind == .tool_exec) {
        try h.calls.append(a, n.kind.tool_exec.state() == .ok);
    };
    try h.batches.putNoClobber(a, nodes[nodes.len - 1].id, .{
        .parent = parent,
        .jump = if (depth == 0) .root else h.ancestor(parent, depth & (depth - 1)),
        .depth = depth,
        .move = if (nodes[0].kind == .bash_handover) try m.task.Id.parse(nodes[0].kind.bash_handover.task_id) else null,
        .first = first,
        .end = h.calls.items.len,
    });
}

pub fn validOrigin(h: *const History, head: m.NodeId, origin: m.NodeId, id: m.task.Id) bool {
    const batch = h.batches.get(origin) orelse return false;
    if (id.op == m.task.handover_op) {
        if (!std.meta.eql(batch.move orelse return false, id)) return false;
    } else if (id.call > batch.end - batch.first or !h.calls.items[batch.first + id.call - 1]) return false;
    return h.ancestor(head, batch.depth) == origin;
}
