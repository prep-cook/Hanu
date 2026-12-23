//! Named connections and the exact model prefix shared by settings and local catalogs.
const std = @import("std");
const Text = []const u8;

entries: std.StringArrayHashMapUnmanaged(struct {
    base_url: Text,
    api_key_env: Text,
    extra_headers: []const std.http.Header = &.{},
    store: bool = false,
    transport: @import("hanu_provider").segment.Mode = .auto,
}) = .empty,

pub fn prefix(self: *const @This(), id: Text) ?Text {
    const name, _ = std.mem.cutScalar(u8, id, '/') orelse return null;
    return if (self.entries.contains(name)) name else null;
}
