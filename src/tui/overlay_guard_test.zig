//! Catch accidental stack copies of the union containing Config.hidden.
const std = @import("std");
const t = std.testing;

test "allow only borrowing, tag checks, member access and replacement" {
    for ([_][:0]const u8{
        "const o = s.overlay.?;",
        "const st = s.overlay.?.settings;",
        "return app.overlay.?.settings.config;",
        "consume(o.settings.config.hidden);",
        "if (s.overlay) |*o| consume(o.settings);",
        "const o = app.overlay orelse return;",
        "const copy = state . overlay;",
        "if (s.overlay) |value| consume(value);",
        "consume(self.panel.overlay.?);",
        "return state.overlay.?;",
        "copy = (s.overlay.?);",
    }) |bad| {
        const source = try t.allocator.printSentinel("fn f() void {{ {s} }}", .{bad}, 0);
        defer t.allocator.free(source);
        try t.expect(try copyOffset(source) != null);
    }
    try t.expect(try copyOffset(
        \\fn f() void {
        \\    if (app.overlay) |*o| use(o);
        \\    if (s.overlay != null and s.overlay.? == .settings) use(&s.overlay.?);
        \\    s.overlay = null;
        \\}
    ) == null);
}

// Inspect expression parents instead of matching source text. Any use not
// explicitly borrowing the optional or its payload must get a review.
fn copyOffset(source: [:0]const u8) !?usize {
    var tree = try std.zig.Ast.parse(t.allocator, source, .{});
    defer tree.deinit(t.allocator);
    try t.expectEqual(0, tree.errors.len);
    const borrowed = try t.allocator.alloc(bool, tree.nodes.len);
    defer t.allocator.free(borrowed);
    @memset(borrowed, false);
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const data = tree.nodeData(node);
        const child = switch (tree.nodeTag(node)) {
            .assign, .equal_equal, .bang_equal => data.node_and_node[0],
            .address_of => data.node,
            .field_access => data.node_and_token[0],
            .if_simple, .@"if" => blk: {
                const cond = tree.fullIf(node).?;
                if (tree.tokenTag(cond.payload_token orelse continue) != .asterisk) continue;
                break :blk cond.ast.cond_expr;
            },
            else => continue,
        };
        // Check the parent of the payload, not just the optional itself.
        const target = if (tree.nodeTag(child) == .unwrap_optional) tree.nodeData(child).node_and_token[0] else child;
        borrowed[@backingInt(target)] = true;
    }
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .field_access) continue;
        const field = tree.nodeData(node).node_and_token[1];
        const name = tree.tokenSlice(field);
        const base = tree.nodeData(node).node_and_token[0];
        // Borrowing the union is not enough: the selected payload may
        // itself contain the secret. Check each link up to Hidden.
        const parent = if (tree.nodeTag(base) == .field_access) tree.tokenSlice(tree.nodeData(base).node_and_token[1]) else "";
        const protected = std.mem.eql(u8, name, "overlay") or std.mem.eql(u8, name, "settings") or
            (std.mem.eql(u8, name, "config") and std.mem.eql(u8, parent, "settings")) or
            (std.mem.eql(u8, name, "hidden") and std.mem.eql(u8, parent, "config"));
        if (!protected) continue;
        if (borrowed[i]) continue;
        return tree.tokenStart(field);
    }
    return null;
}

test "all TUI sources borrow the overlay" {
    const dir = try std.Io.Dir.cwd().openDir(t.io, "src/tui", .{ .iterate = true });
    defer dir.close(t.io);
    var walker = try dir.walk(t.allocator);
    defer walker.deinit();
    while (try walker.next(t.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try dir.readFileAllocOptions(t.io, entry.path, t.allocator, .unlimited, .of(u8), 0);
        defer t.allocator.free(source);
        if (try copyOffset(source)) |offset| {
            std.debug.print("src/tui/{s}:{d}: borrow the overlay instead of copying it\n", .{ entry.path, 1 + std.mem.countScalar(u8, source[0..offset], '\n') });
            return error.OverlayCopy;
        }
    }
}
