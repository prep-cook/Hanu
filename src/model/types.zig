//! Stable identity in the semantic event tree. Node zero is reserved for its root.
pub const NodeId = enum(u64) { root = 0, _ };

test "root is the reserved zero ID" {
    try @import("std").testing.expectEqual(@as(u64, 0), @backingInt(NodeId.root));
}
