//! Scan the source tree, not a list that silently misses new surfaces.
const std = @import("std");
const t = std.testing;
const glyph = @import("ui.zig").glyph;
const eq = std.mem.eql;
const Text = []const u8;
const forbidden = "\u{273b}";

fn spells(text: Text, mark: Text) bool {
    // Allow separators, ellipses and keycap arrows in prose, but not standalone drawing pieces.
    if (eq(u8, mark, glyph.pending) or eq(u8, mark, glyph.sep) or eq(u8, mark, glyph.ellipsis) or eq(u8, mark, glyph.back))
        return eq(u8, std.mem.trim(u8, text, " "), std.mem.trim(u8, mark, " "));
    return std.mem.find(u8, text, mark) != null;
}

fn literal(text: Text, owner: bool) bool {
    if (std.mem.find(u8, text, forbidden) != null) return true;
    if (owner) return false;
    inline for (comptime std.meta.declarations(glyph)) |name| {
        const value = @field(glyph, name);
        if (@typeInfo(@TypeOf(value)) == .array) {
            for (value) |mark| if (spells(text, mark)) return true;
        } else if (spells(text, value)) return true;
    }
    return false;
}

fn violation(path: Text, source: [:0]const u8) !?usize {
    // Independent of the UI glyph policy: even fixtures and comments must not contain this byte spelling.
    if (std.mem.find(u8, source, forbidden)) |at| return at;
    if (std.mem.endsWith(u8, path, "_test.zig")) return null;
    const owner = eq(u8, path, "ui.zig") or eq(u8, path, "theme.zig") or eq(u8, path, "symbols.zig") or eq(u8, path, "text_units.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try std.zig.Ast.parse(a, source, .{});
    try t.expectEqual(0, tree.errors.len);
    const testing = try a.alloc(bool, tree.tokens.len);
    @memset(testing, false);
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) == .test_decl) @memset(testing[tree.firstToken(node) .. tree.lastToken(node) + 1], true);
    }
    var i: u32 = 0;
    while (i < tree.tokens.len) : (i += 1) {
        if (testing[i]) continue;
        const tag = tree.tokenTag(i);
        const token = tree.tokenSlice(i);
        switch (tag) {
            .string_literal => if (literal(try std.zig.string_literal.parseAlloc(a, token), owner)) return tree.tokenStart(i),
            .multiline_string_literal_line => if (literal(std.mem.trimEnd(u8, token[2..], "\r\n"), owner)) return tree.tokenStart(i),
            .char_literal => {
                var bytes: [4]u8 = undefined;
                const cp = std.zig.string_literal.parseCharLiteral(token).success;
                if (literal(bytes[0..try std.unicode.utf8Encode(cp, &bytes)], owner)) return tree.tokenStart(i);
            },
            .identifier => {
                if (owner or i < 2 or tree.tokenTag(i - 1) != .period or tree.tokenTag(i + 1) != .l_paren) continue;
                const receiver = tree.tokenSlice(i - 2);
                if (eq(u8, token, "rule") and !eq(u8, receiver, "kit")) return tree.tokenStart(i);
                if (!eq(u8, token, "fill")) continue;
                // Layout repeats and raster backgrounds, not general panel decoration.
                if (eq(u8, path, "markdown.zig") and (eq(u8, receiver, "l") or eq(u8, receiver, "pal"))) continue;
                if (eq(u8, path, "media.zig") and eq(u8, receiver, "pal")) continue;
                return tree.tokenStart(i);
            },
            else => {},
        }
    }
    return null;
}

fn scan(dir: std.Io.Dir, report: bool) !usize {
    var walker = try dir.walk(t.allocator);
    defer walker.deinit();
    var bad: usize = 0;
    while (try walker.next(t.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try dir.readFileAllocOptions(t.io, entry.path, t.allocator, .unlimited, .of(u8), 0);
        defer t.allocator.free(source);
        if (try violation(entry.path, source)) |at| {
            if (report) std.debug.print("src/tui/{s}:{d}: use the shared glyphs and rule primitives\n", .{ entry.path, 1 + std.mem.countScalar(u8, source[0..at], '\n') });
            bad += 1;
        }
    }
    return bad;
}

test "no surface spells a glyph or hand-builds a rule outside ui.zig" {
    const dir = try std.Io.Dir.cwd().openDir(t.io, "src/tui", .{ .iterate = true });
    defer dir.close(t.io);
    try t.expectEqual(0, try scan(dir, true));
}

test "glyph guard walks newly nested surfaces and skips only test declarations" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "nested/new");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "nested/new/ui.zig", .data =
        \\test { const ok = "─"; }
        \\test "named" { if (ok) { draw("─"); } }
        \\const bad = "\u{2500}";
    });
    try t.expectEqual(1, try scan(tmp.dir, false));
    for ([_][:0]const u8{ "const x = \"⌕\";", "const x = '‹';", "const x = \"▓\";", "const x = \"…\";", "const x = \" ·\";", "fn f() void { otherkit.rule (); }", "fn f() void { pal . fill(); }" }) |s|
        try t.expect(try violation("panel/x.zig", s) != null);
    try t.expect(try violation("panel/x.zig", "test { draw(\"─\"); }\nfn f() void { kit.rule(); draw(\"text · more…\"); } // ─") == null);
    try t.expect(try violation("media.zig", "fn f() void { pal.fill(); }") == null);
    try t.expect(try violation("media.zig", "const x = \"─\";") != null);
    try t.expect(try violation("fixture_test.zig", "// \u{273b}") != null);
}

test "reserved glyph is forbidden after decoding string and character literals" {
    for ([_][:0]const u8{ "const x = \"\\u{273b}\";", "const x = '\\u{273b}';", "const x = \"a\\u{273B}b\";" }) |source| {
        try t.expect(std.mem.find(u8, source, forbidden) == null);
        try t.expect(try violation("panel/x.zig", source) != null);
        try t.expect(try violation("ui.zig", source) != null);
    }
    try t.expect(try violation("panel/x.zig", "const x = \"\\\\u{273b}\";") == null);
    try t.expect(try violation("theme.zig", "const x = \"\\u{2500}\";") == null);
}
