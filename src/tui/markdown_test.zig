const std = @import("std");
const units = @import("text_units.zig");
const t = @import("theme.zig");
const mem = std.mem;
const Role = std.meta.FieldEnum(t.Palette);
const md = @import("markdown.zig");
const Part = md.Part;
const lastCode = md.lastCode;

fn rowParts(d: anytype, i: usize) []const Part {
    const r = d.rows.items[i];
    return d.parts.items[r.first..][0..r.count];
}

test "streaming Markdown: bullets are not deletions; only patches and hunks color code" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const cases = [_]struct { []const u8, []const u8, Role }{
        .{ "- item", "item", .text },               .{ "+ list", "+ list", .text },               .{ "```zig", "zig", .code },
        .{ "- item", "- item", .text },             .{ "@@ not a hunk", "@@ not a hunk", .text },
        .{ "```", "╰", .border },
        .{ "```diff", "diff", .code },              .{ "- removed", "- removed", .@"error" },     .{ "+ added", "+ added", .success },
        .{ "```", "╰", .border },
        .{ "- item", "item", .text },               .{ "~~~patch", "patch", .code },              .{ "+ added", "+ added", .success },
        .{ "~~~", "╰", .border },
        .{ "--- a/file", "--- a/file", .@"error" }, .{ "+++ b/file", "+++ b/file", .success },    .{ "@@ -1 +1 @@", "@@ -1 +1 @@", .focus },
        .{ "-old", "-old", .@"error" },             .{ "+new", "+new", .success },                .{ "", "", .text },
        .{ "- item", "item", .text },
    };
    for (cases, 0..) |case, i| {
        try d.append(a, case[0]);
        try d.layout(a, 80);
        const parts = rowParts(&d, i);
        if (case[0].len == 0) {
            try test_.expectEqual(0, parts.len);
        } else for (parts) |part| {
            if (!mem.eql(u8, part.text, case[1])) continue;
            try test_.expectEqual(case[2], part.style.fg);
            if (case[2] == .@"error") try test_.expectEqual(.diff_del_bg, part.style.bg);
            if (case[2] == .success) try test_.expectEqual(.diff_add_bg, part.style.bg);
            if (case[2] == .focus) try test_.expect(part.style.bold);
            break;
        } else return error.MissingPart;
        try d.append(a, "\n");
    }
    try test_.expectEqual(.tool_bg, rowParts(&d, 3)[0].style.bg);
    try test_.expectEqualStrings("│", rowParts(&d, 3)[1].text);
    try test_.expectEqualStrings("•", rowParts(&d, 20)[0].text);
}

test "headings, hanging markers, rules, balanced spans and cards are Markdown-only" {
    const test_ = std.testing;
    const a = test_.allocator;
    const input = "# A\n## B\n### C\n  * nested\n12. order\n> quote\n---\n***\n___\n**bold** `x` [go](here) **open\n" ++
        "before ![alt](missing) after\n```\n![literal](ignored) **x**\n```";
    var d: @import("render_text.zig") = .{};
    defer d.deinit(a);
    try d.replace(a, input);
    try d.layout(a, 120);
    try test_.expectEqualStrings(input, d.text.items);
    try test_.expect(d.parts.items.len == 0 and d.media_cache.head == null);
    d.mode = .markdown;
    try d.replace(a, input);
    try d.layout(a, 120);
    for ([_]Role{ .accent, .focus, .text }, 0..) |color, i| {
        const h = rowParts(&d, i)[0];
        try test_.expect(h.style.bold and h.text.len == 1);
        try test_.expectEqual(color, h.style.fg);
    }
    const bullet = rowParts(&d, 3)[0];
    try test_.expectEqualStrings("•", bullet.text);
    try test_.expectEqual(2, bullet.x);
    try test_.expectEqual(.accent, bullet.style.fg);
    try test_.expectEqualStrings("12.", rowParts(&d, 4)[0].text);
    try test_.expectEqualStrings("▎", rowParts(&d, 5)[0].text);
    try test_.expect(rowParts(&d, 5)[1].style.italic);
    for (6..9) |i| try test_.expectEqual(120, rowParts(&d, i)[0].repeat);
    const inline_parts = rowParts(&d, 9);
    try test_.expect(inline_parts[0].style.bold);
    try test_.expectEqualStrings("bold", inline_parts[0].text);
    try test_.expectEqual(.overlay_bg, inline_parts[2].style.bg);
    try test_.expectEqual(.code, inline_parts[2].style.fg);
    try test_.expectEqualStrings("go", inline_parts[4].text);
    try test_.expectEqual(.text, inline_parts[4].style.fg);
    try test_.expectEqualStrings("here", inline_parts[4].link.?);
    try test_.expectEqualStrings(" **open", inline_parts[5].text);
    try test_.expectEqualStrings("before", rowParts(&d, 10)[0].text);
    try test_.expectEqualStrings("alt", rowParts(&d, 11)[0].card.?.alt);
    try test_.expectEqualStrings("after", rowParts(&d, 12)[0].text);
    try test_.expectEqualStrings("![literal](ignored) **x**", rowParts(&d, 14)[2].text);
    try test_.expect(d.media_cache.head.?.next == null);
}

test "words wrap across inline styles and align under markers and in table cells" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    try d.replace(a, "alpha **ch**ange\n- alpha   change\n> alpha change\n1. hello change\n```\nalpha change\n```\n@@ a change");
    try d.layout(a, 9);
    try test_.expectEqualStrings("alpha", rowParts(&d, 0)[0].text);
    const styled = rowParts(&d, 1);
    try test_.expectEqualStrings("ch", styled[0].text);
    try test_.expect(styled[0].style.bold);
    try test_.expectEqualStrings("ange", styled[1].text);
    for ([_]usize{ 3, 5, 7 }, [_]u16{ 2, 2, 3 }) |i, indent| {
        const continuation = rowParts(&d, i);
        const word = continuation[continuation.len - 1];
        try test_.expectEqual(indent, word.x);
        try test_.expectEqualStrings("change", word.text);
    }
    try test_.expectEqualStrings("▎", rowParts(&d, 5)[0].text);
    try test_.expectEqualStrings("alpha c", rowParts(&d, 9)[2].text);
    try test_.expectEqualStrings("hange", rowParts(&d, 10)[2].text);
    try test_.expectEqualStrings("@@ a ch", rowParts(&d, 12)[2].text);

    try d.replace(a, "界  x");
    try d.layout(a, 1);
    try test_.expectEqual(2, d.rows.items.len);
    try test_.expectEqualStrings("…", rowParts(&d, 0)[0].text);
    try test_.expectEqualStrings("x", rowParts(&d, 1)[0].text);

    try d.replace(a, "| Value |\n| --- |\n| alpha change |");
    try d.layout(a, 11);
    for ([_][]const u8{ "alpha", "change" }, 3..) |word, i| {
        const cell = rowParts(&d, i);
        try test_.expectEqualStrings(word, cell[1].text);
        try test_.expectEqual(2, cell[1].x);
        try test_.expectEqual(10, cell[cell.len - 1].x);
    }
}

test "a row breaks beside CJK text at a style boundary; code keeps its own breaks" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const Case = struct { u16, []const u8, []const []const u8, []const usize };
    for ([_]Case{
        .{ 6, "ab一**二三**", &.{ "ab一二", "三" }, &.{ 0, "ab一**二".len } },
        .{ 5, "ab一**二三**", &.{ "ab一", "二三" }, &.{ 0, "ab一**".len } },
        .{ 6, "一二**，三**", &.{ "一二，", "三" }, &.{ 0, "一二**，".len } },
        .{ 4, "一二**，三**", &.{ "一", "二，", "三" }, &.{ 0, "一".len, "一二**，".len } },
        .{ 8, "一二`stats`", &.{ "一二", "stats" }, &.{ 0, "一二`".len } },
        .{ 8, "ab `一二三`", &.{ "ab", "一二三" }, &.{ 0, "ab `".len } },
        .{ 6, "一二（ **三**", &.{ "一二", "（ 三" }, &.{ 0, "一二".len } },
        .{ 6, "ab`（ 三`", &.{ "ab（", "三" }, &.{ 0, "ab`（ ".len } },
        .{ 10, "- ab 一二三四", &.{ "•ab 一二", "三四" }, &.{ 0, "- ab 一二".len } },
    }) |case| {
        const width, const text, const want, const starts = case;
        errdefer std.debug.print("{d} {s}\n", .{ width, text });
        try d.replace(a, text);
        try d.layout(a, width);
        try test_.expectEqual(want.len, d.rows.items.len);
        for (d.rows.items, want, starts, 0..) |row, line, start, i| {
            var shown: std.ArrayList(u8) = .empty;
            defer shown.deinit(a);
            for (rowParts(&d, i)) |part| if (part.kind != .gap) try shown.appendSlice(a, part.text);
            try test_.expectEqualStrings(line, shown.items);
            try test_.expectEqual(start, row.start);
            try test_.expectEqual(if (i + 1 < starts.len) starts[i + 1] else text.len, row.end);
        }
    }
    // A fence cuts at the last column, punctuation or not.
    try d.replace(a, "```\nab 一二，三\n```");
    try d.layout(a, 9);
    try test_.expectEqualStrings("ab 一二", rowParts(&d, 1)[2].text);
    try test_.expectEqualStrings("，三", rowParts(&d, 2)[2].text);
}

test "pipe tables: bytewise streaming, rendered grapheme widths, alignment and wrapping" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const input = "| **Key** | Column | Count |\n|:---|:---:|---:|\n| **界** | `👩‍🚀` | 7 |";
    for (input) |byte| {
        try d.append(a, &.{byte});
        try d.layout(a, 80);
        for (d.rows.items) |row| try test_.expect(std.unicode.utf8ValidateSlice(d.text.items[row.start..row.end]));
    }
    try test_.expectEqual(5, d.rows.items.len);
    const header = rowParts(&d, 1)[2];
    try test_.expectEqualStrings("Key", header.text);
    try test_.expect(header.style.bold);
    try test_.expectEqual(.accent, header.style.fg);
    try test_.expectEqual(.tool_bg, header.style.bg);
    const row = rowParts(&d, 3);
    try test_.expectEqualStrings("界", row[1].text);
    try test_.expect(row[1].style.bold);
    try test_.expectEqual(2, row[1].x);
    try test_.expectEqualStrings("👩‍🚀", row[3].text);
    try test_.expectEqual(.overlay_bg, row[3].style.bg);
    try test_.expectEqual(10, row[3].x);
    try test_.expectEqual(21, row[5].x);
    try test_.expectEqual(23, row[6].x);
    try d.append(a, "\n| more | abcdefghij\\|**klmno** | 1234567890");
    for (1..25) |cols| {
        try d.layout(a, @intCast(cols));
        if (cols < 10) continue; // gracefully unboxed when even CJK cannot fit
        const top = rowParts(&d, 0);
        try test_.expectEqualStrings("╭", top[0].text);
        try test_.expectEqual(cols - 1, top[6].x);
        try test_.expect(d.rows.items.len > 6);
        for (d.rows.items, 0..) |_, i| {
            var edges: usize = 0;
            for (rowParts(&d, i)) |p| {
                if (p.kind == .gap) continue;
                if (p.repeat == 0 and p.style.fg == .border) {
                    try test_.expectEqual(top[2 * edges].x, p.x);
                    edges += 1;
                } else try test_.expect(p.x + @max(p.repeat, t.width(p.text)) <= top[2 * edges].x);
            }
            try test_.expectEqual(4, edges);
        }
    }
}

test "a table keeps short columns whole and breaks no word while a longer column can give way" {
    const test_ = std.testing;
    const a = test_.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    try d.replace(a, "| id | note | lines |\n|---|---|---|\n| 10482 | the invoice total was rounded twice and drifted by one cent the invoice total was rounded twice and drifted by one cent the invoice total was rounded twice and drifted by one cent | 7 |");
    for ([_]u16{ 40, 80 }) |width| {
        try d.layout(a, width);
        for ([_][]const u8{ "10482", "lines", "rounded" }) |word| {
            const found = for (d.parts.items) |part| {
                if (std.mem.find(u8, part.text, word) != null) break true;
            } else false;
            try test_.expect(found);
        }
    }
    // Brackets and punctuation make one word with the character they belong to.
    try d.replace(a, "| 「對」， | b |\n|---|---|\n| a | abcdefghijklmnop |");
    try d.layout(a, 28);
    try test_.expectEqualStrings("「對」，", rowParts(&d, 1)[2].text);
    // An emoji ends the word before it, as it always did without CJK text.
    try d.replace(a, "| launch🚀 | b |\n|---|---|\n| a | abcdefghijklmnop |");
    try d.layout(a, 29);
    try test_.expectEqualStrings("abcdefghijklmnop", rowParts(&d, d.rows.items.len - 2)[3].text);
}

test "a wrapped label or bare URL retains one borrowed target across word and grapheme breaks" {
    const T = std.testing;
    const a = T.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const url = "https://a.test/b(c)[d]{e}";
    const target = "./a b#L5";
    try d.replace(a, "see [long link 界面](" ++ target ++ ") and **here (" ++ url ++ ")).,;:!?**\n" ++
        "`https://inline` src/foo.zig:483\n```\nhttps://code\n```\n");
    for ([_]u16{ 3, 6, 11, 80 }) |width| {
        try d.layout(a, width);
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(a);
        var bare: std.ArrayList(u8) = .empty;
        defer bare.deinit(a);
        for (d.parts.items) |part| {
            const link = part.link orelse continue;
            try T.expectEqual(.text, part.style.fg); // resolved only at paint time
            if (mem.eql(u8, link, target)) {
                for (part.text) |b| if (b != ' ') try label.append(a, b);
            } else {
                try T.expectEqualStrings(url, link);
                try T.expect(part.style.bold);
                try bare.appendSlice(a, part.text);
            }
        }
        try T.expectEqualStrings("longlink界面", label.items);
        try T.expectEqualStrings(url, bare.items);
    }
    for ([_][]const u8{ " ", "\n", "\u{3000}", "\"", "<", ">", "\u{9c}", "\x9c", "\x1b" }) |sep| {
        const raw = try a.print("http://h/x(a))]}}.{s}tail", .{sep});
        defer a.free(raw);
        try T.expectEqualStrings("http://h/x(a)", units.bareUrl(raw).?);
    }
}

test "fence info and zero to three spaces agree in layout and lastCode" {
    const T = std.testing;
    const a = T.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const input = "```name```\n   ```zig\nvalid()\n    ```\n```\n    ```txt\nignored\n    ```";
    try d.replace(a, input);
    try d.layout(a, 50);
    try T.expectEqualStrings("valid()\n    ```\n", lastCode(input).?);
    try T.expectEqualStrings("╭", rowParts(&d, 1)[0].text);
    try T.expectEqualStrings("    ```", rowParts(&d, 3)[2].text);
    try T.expectEqualStrings("╰", rowParts(&d, 4)[0].text);
    try T.expectEqual(.text, rowParts(&d, 6)[0].style.fg);
}

test "reader recognizes only paths in prose and inline code, including wrapped names" {
    const check = std.testing;
    const a = check.allocator;
    var doc: @import("render_text.zig") = .{ .mode = .markdown };
    defer doc.deinit(a);
    const paths = [_][]const u8{ "lib/demo.zig:42", "./Makefile", "/opt/file.txt", "a/b-c.d", "~/dev/demo.c", "庫/來源.zig", "./第二" };
    try doc.replace(a,
        \\See (lib/demo.zig:42), `./Makefile`, /opt/file.txt. **a/b-c.d** ~/dev/demo.c 檔案：庫/來源.zig。另見 ./第二。
        \\and/or 20.04/22.04 v1/x. top.zig /dev/null ../x/y.c dir/../x.go ./../secret ./name:0 a/b.h:-1 a/b.h:3a a/b.h:1:2
        \\[a/link.py](src/label.py) https://example.org/src/a.zig `file:///a/b.c` ftp://foo/bar.c
        \\```zig
        \\src/fence.c
        \\```
        \\diff --git a/path.c b/path.c
        \\--- a/path.c
        \\+++ b/path.c
        \\@@ -1 +1 @@
        \\+ src/file.c
    );
    for ([_]u16{ 160, 6 }) |width| {
        try doc.layout(a, width);
        var i: usize = 0;
        var size: usize = 0;
        for (doc.parts.items) |p| if (p.file) |file| {
            try check.expect(i < paths.len);
            try check.expectEqualStrings(paths[i], file);
            try check.expectEqualStrings(file[size..][0..p.text.len], p.text);
            size += p.text.len;
            if (size == file.len) {
                size = 0;
                i += 1;
            }
        };
        try check.expectEqual(paths.len, i);
    }
}

test "single stars flank words and punctuation without consuming globs, products, code or bold" {
    const a = std.testing.allocator;
    var d: @import("render_text.zig") = .{ .mode = .markdown };
    defer d.deinit(a);
    const literal = "*.zig *.* src/*/x/*.h *test*.txt *.txt* 2*3*4";
    try d.replace(a, "*word*前*茶*後，*不會*取消 (*！*)\n" ++ literal ++
        "\n`*code*` **bold**\nnot* open* or *closed *\n甲*！*乙 *a！*字\n```\n*literal*\n```");
    try d.layout(a, 80);
    for ([_][]const u8{ "word", "茶", "不會", "！" }, 0..) |word, i| {
        const part = rowParts(&d, 0)[2 * i];
        try std.testing.expectEqualStrings(word, part.text);
        try std.testing.expect(part.style.italic);
    }
    try std.testing.expectEqualStrings(literal, rowParts(&d, 1)[0].text);
    const spans = rowParts(&d, 2);
    try std.testing.expectEqualStrings("*code*", spans[0].text);
    try std.testing.expect(spans[2].style.bold);
    for (d.rows.items[1..]) |row| for (d.parts.items[row.first..][0..row.count]) |part| try std.testing.expect(!part.style.italic);
}
