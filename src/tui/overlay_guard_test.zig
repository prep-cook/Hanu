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
        "s.overlay = other.overlay;",
        "const copy = s.@\"overlay\".?;",
        "consume((o.settings).config);",
        "consume((o.settings.config).hidden);",
        "consume(o.settings.config.hidden.line);",
        "const buf = o.settings.config.hidden.line.buf;",
        "const p = &(s.overlay.?); consume(p.*);",
        "const p = &s.overlay.?; const q = p; return q.*;",
        "if (s.overlay) |*p| consume((p.*).settings.config.hidden);",
        "const p = &s.overlay.?.settings.config; return p.hidden;",
        "if (s.overlay) |*o| consume(o.*);",
        "switch (s.overlay.?) { .settings => |u| take(u), else => {} }",
        "consume((&s.overlay.?).*);",
        "consume(@field(s, \"overlay\"));",
    }) |bad| {
        const source = try t.allocator.printSentinel("fn f() void {{ {s} }}", .{bad}, 0);
        defer t.allocator.free(source);
        try t.expect(try copyOffset(source) != null);
    }
    try t.expect(try copyOffset(
        \\fn f() void {
        \\    if (app.overlay) |*o| use(o);
        \\    if (s.overlay != null and s.overlay.? == .settings) use(&s.overlay.?);
        \\    const panel = &(s.overlay.?);
        \\    if (.settings == panel.*) use(&(panel.settings).config.hidden);
        \\    use(&@field(panel.*, @tagName(kind)).text);
        \\    if (null != (s.overlay)) use(&s.overlay.?);
        \\    switch (s.overlay.?) { .settings => |*st| use(st), else => {} }
        \\    check(o.settings.config.hidden.line.buf[3..5]);
        \\    check(o.settings.config.hidden.line.buf[2]);
        \\    s.overlay = null;
        \\}
    ) == null);
}

// The rejected expression must be the copy, not the legal borrow that precedes it.
fn expectCapturedCopy(body: []const u8) !void {
    const source = try t.allocator.printSentinel("fn f() void {{ {s} }}", .{body}, 0);
    defer t.allocator.free(source);
    const at = try copyOffset(source) orelse return error.MissedCopy;
    try t.expect(at > std.mem.find(u8, source, "consume(").?);
}

test "switch pointer captures protect the payload only in their own case" {
    try expectCapturedCopy("switch (s.overlay.?) { .settings => |*u| consume(u.*), else => {} }");
    try expectCapturedCopy("switch (s.overlay.?) { .settings => |*u| consume(u.config), else => {} }");
    try expectCapturedCopy("switch (s.overlay.?.settings.config) { else => |*c| consume(c.hidden) }");
    try t.expect(try copyOffset(
        \\fn f() void {
        \\    switch (s.overlay.?) {
        \\        .settings => |*u| use(&u.config),
        \\        else => { const u = other; use(u.*); },
        \\    }
        \\    switch (s.overlay.?.settings.config) { else => |*c| use(&c.hidden) }
        \\}
    ) == null);
}

test "local aliases follow pointer captures across nested blocks in source order" {
    try expectCapturedCopy("if (s.overlay) |*o| { const p = o; consume(p.*); }");
    try expectCapturedCopy("if (s.overlay) |*o| { const p = (o); { const q = p; consume(q.*); } }");
    try expectCapturedCopy("if (s.overlay) |*o| { const p = o; switch (p.*) { .settings => |*u| { const q = u; consume(q.config); }, else => {} } }");
    try t.expect(try copyOffset(
        \\fn f() void {
        \\    if (s.overlay) |*o| { const p = o; { const q = p; use(&q.settings.config); } }
        \\    else { const o = other; use(o.*); }
        \\    const p = other; use(p.*);
        \\}
    ) == null);
}

const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const eq = std.mem.eql;

fn peel(tree: *const Ast, expr: Node) Node {
    var n = expr;
    while (tree.nodeTag(n) == .unwrap_optional or tree.nodeTag(n) == .grouped_expression)
        n = tree.nodeData(n).node_and_token[0];
    return n;
}

fn field(tree: *const Ast, expr: Node) []const u8 {
    const n = peel(tree, expr);
    if (tree.nodeTag(n) != .field_access) return "";
    const token = tree.tokenSlice(tree.nodeData(n).node_and_token[1]);
    return if (std.mem.startsWith(u8, token, "@\"")) token[2 .. token.len - 1] else token;
}

// Track direct address bindings and pointer captures in their lexical range.
// This is a syntax guard, not general pointer or type analysis.
const Alias = struct { name: Ast.TokenIndex, end: Ast.TokenIndex };

fn alias(tree: *const Ast, expr: Node, aliases: []const Alias) bool {
    const n = peel(tree, expr);
    if (tree.nodeTag(n) != .identifier) return false;
    const token = tree.nodeMainToken(n);
    for (aliases) |a| if (token > a.name and token <= a.end and eq(u8, tree.tokenSlice(token), tree.tokenSlice(a.name))) return true;
    return false;
}

fn protected(tree: *const Ast, expr: Node, aliases: []const Alias) bool {
    const n = peel(tree, expr);
    const data = tree.nodeData(n);
    if (tree.nodeTag(n) == .deref) {
        const ptr = peel(tree, data.node);
        if (tree.nodeTag(ptr) == .address_of) return protected(tree, tree.nodeData(ptr).node, aliases);
        return alias(tree, ptr, aliases);
    }
    if (tree.nodeTag(n) != .field_access) return false;
    const name = field(tree, n);
    if (eq(u8, name, "overlay") or eq(u8, name, "settings")) return true;
    const base = data.node_and_token[0];
    const parent = field(tree, base);
    if (eq(u8, name, "config")) return eq(u8, parent, "settings") or alias(tree, base, aliases);
    if (eq(u8, name, "hidden")) return eq(u8, parent, "config") or alias(tree, base, aliases);
    if (eq(u8, name, "line")) return eq(u8, parent, "hidden");
    return eq(u8, name, "buf") and eq(u8, parent, "line") and protected(tree, base, aliases);
}

fn scopeEnd(tree: *const Ast, start: Ast.TokenIndex) Ast.TokenIndex {
    var depth: usize = 0;
    var i = start;
    while (i < tree.tokens.len) : (i += 1) switch (tree.tokenTag(i)) {
        .l_brace => depth += 1,
        .r_brace => if (depth == 0) return i else {
            depth -= 1;
        },
        else => {},
    };
    return i;
}

// The AST may place declarations before their enclosing capture. Each local
// depends only on earlier bindings, so resolve them once in lexical order.
const Binding = struct {
    name: Ast.TokenIndex,
    source: Node,
    capture_end: ?Ast.TokenIndex = null,

    fn earlier(_: void, lhs: Binding, rhs: Binding) bool {
        return lhs.name < rhs.name;
    }
};

fn copyOffset(source: [:0]const u8) !?usize {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, source, .{});
    try t.expectEqual(0, tree.errors.len);
    const borrowed = try a.alloc(bool, tree.nodes.len);
    @memset(borrowed, false);
    var bindings: std.ArrayList(Binding) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node = @fromBackingInt(@intCast(i));
        const data = tree.nodeData(node);
        if (tree.fullVarDecl(node)) |decl| {
            const value = peel(&tree, decl.ast.init_node.unwrap() orelse continue);
            if (tree.nodeTag(value) == .identifier or tree.nodeTag(value) == .address_of)
                try bindings.append(a, .{ .name = decl.ast.mut_token + 1, .source = value });
        }
        const child = switch (tree.nodeTag(node)) {
            .assign => data.node_and_node[0], // never the RHS
            .equal_equal, .bang_equal => blk: {
                const lhs, const rhs = data.node_and_node;
                for ([_]Node{ lhs, rhs }, [_]Node{ rhs, lhs }) |check, other| {
                    const v = peel(&tree, check);
                    if (tree.nodeTag(v) == .enum_literal or (tree.nodeTag(v) == .identifier and eq(u8, tree.tokenSlice(tree.nodeMainToken(v)), "null"))) break :blk other;
                }
                continue;
            },
            .address_of => data.node,
            .field_access => data.node_and_token[0],
            .array_access, .slice_open => data.node_and_node[0],
            .slice, .slice_sentinel => data.node_and_extra[0],
            .if_simple, .@"if" => blk: {
                const cond = tree.fullIf(node).?;
                const token = cond.payload_token orelse continue;
                if (tree.tokenTag(token) != .asterisk) continue;
                try bindings.append(a, .{ .name = token + 1, .source = cond.ast.cond_expr, .capture_end = tree.lastToken(cond.ast.then_expr) });
                break :blk cond.ast.cond_expr;
            },
            .@"switch", .switch_comma => blk: {
                const sw = tree.fullSwitch(node).?.ast;
                for (sw.cases) |case| {
                    const branch = tree.fullSwitchCase(case).?;
                    const capture = branch.payload_token orelse continue;
                    if (tree.tokenTag(capture) != .asterisk) break;
                    try bindings.append(a, .{ .name = capture + 1, .source = sw.condition, .capture_end = tree.lastToken(branch.ast.target_expr) });
                } else break :blk sw.condition;
                continue;
            },
            else => continue,
        };
        borrowed[@backingInt(peel(&tree, child))] = true;
    }
    std.mem.sortUnstable(Binding, bindings.items, {}, Binding.earlier);
    var aliases: std.ArrayList(Alias) = .empty;
    for (bindings.items) |binding| {
        const value = binding.source;
        if (binding.capture_end) |end| {
            if (protected(&tree, value, aliases.items)) try aliases.append(a, .{ .name = binding.name, .end = end });
        } else if (alias(&tree, value, aliases.items) or
            (tree.nodeTag(value) == .address_of and protected(&tree, tree.nodeData(value).node, aliases.items)))
        {
            try aliases.append(a, .{ .name = binding.name, .end = scopeEnd(&tree, tree.lastToken(value) + 1) });
        }
    }
    // Reflection can borrow a member just as direct field access can.
    for (borrowed, 0..) |ok, i| {
        if (!ok) continue;
        const node: Node = @fromBackingInt(@intCast(i));
        var buf: [2]Node = undefined;
        const args = tree.builtinCallParams(&buf, node) orelse continue;
        if (args.len == 2 and eq(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) borrowed[@backingInt(peel(&tree, args[0]))] = true;
    }
    for (0..tree.nodes.len) |i| {
        const node: Node = @fromBackingInt(@intCast(i));
        if (borrowed[i] or peel(&tree, node) != node) continue;
        if (protected(&tree, node, aliases.items)) return tree.tokenStart(tree.nodeMainToken(node));
        var buf: [2]Node = undefined;
        const args = tree.builtinCallParams(&buf, node) orelse continue;
        if (args.len == 2 and eq(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) {
            const name = tree.tokenSlice(tree.nodeMainToken(args[1]));
            for ([_][]const u8{ "\"overlay\"", "\"settings\"", "\"config\"", "\"hidden\"" }) |key|
                if (eq(u8, name, key)) return tree.tokenStart(tree.nodeMainToken(node));
        }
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
