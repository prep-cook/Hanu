//! Display-only command lines. Never substitute these for a call's command.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("render_text.zig");
const proto = @import("term_proto");
const theme = @import("theme.zig");
const mem = std.mem;
const A = mem.Allocator;

/// Prefer the complete repeated setup over a partial token in the next command.
/// This is a byte comparison, independent of shell syntax (including quoting).
pub fn common(left: []const u8, right: []const u8) usize {
    var space: usize = 0;
    var boundary: usize = 0;
    const n = @min(left.len, right.len);
    for (left[0..n], right[0..n], 1..) |l, r, end| {
        if (l != r or end == n) break;
        if (end < 24) continue;
        if (l == ' ') space = end;
        if (l == '\n' or mem.endsWith(u8, left[0..end], "; ") or mem.endsWith(u8, left[0..end], "&& ")) boundary = end;
    }
    return if (boundary != 0) boundary else space;
}

pub fn under(path: []const u8, root: []const u8) ?[]const u8 {
    const dir = mem.trimEnd(u8, root, "/");
    if (dir.len == 0 or !mem.startsWith(u8, path, dir)) return null;
    const rest = path[dir.len..];
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

/// Only whole, unquoted absolute words. In particular never edit a URL.
fn shortPath(a: A, path: []const u8, cwd: []const u8, home: []const u8, cols: u16) ![]const u8 {
    if (!mem.startsWith(u8, path, "/") or mem.find(u8, path, "//") != null) return path;
    const short = if (under(path, cwd)) |rest|
        (if (rest.len <= 1) "." else rest[1..])
    else if (under(path, home)) |rest| try a.print("~{s}", .{rest}) else path;
    if (theme.width(short) <= cols) return short;
    const last = mem.findScalarLast(u8, short, '/') orelse 0;
    if (mem.findScalarLast(u8, short[0..last], '/')) |parent| {
        if (theme.width(short[parent..]) < cols) return a.print("…{s}", .{short[parent..]});
    }
    // Preserve the basename (or its suffix) without splitting a glyph.
    const leaf = short[last..];
    var width = theme.width(leaf);
    var it = v.unicode.graphemeIterator(leaf);
    while (it.next()) |g| {
        if (width < cols) return a.print("…{s}", .{leaf[g.start..]});
        width -|= v.gwidth.gwidth(g.bytes(leaf), .unicode);
    }
    return "…";
}

fn printRange(word: []const u8) bool {
    const script = if (word.len > 1 and (word[0] == '\'' or word[0] == '"') and word[0] == word[word.len - 1]) word[1 .. word.len - 1] else word;
    var parts = mem.splitScalar(u8, mem.cutSuffix(u8, script, "p") orelse return false, ',');
    for (0..2) |_| {
        const n = parts.next() orelse return true;
        if (n.len == 0) return false;
        for (n) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return parts.next() == null;
}

/// A conservative gate, not a shell tokenizer. Uncertain input stays literal.
fn simple(line: []const u8) bool {
    if (mem.findAny(u8, line, "\n\r\t`\\") != null or mem.find(u8, line, "$(") != null) return false;
    var quote: u8 = 0;
    for (line) |c| {
        if (std.ascii.isControl(c)) return false;
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '\'', '"' => quote = c,
            '|', ';', '&', '>', '<', '(', ')', '{', '}', '#' => return false,
            else => {},
        }
    }
    return quote == 0;
}

fn describe(a: A, line: []const u8, cwd: []const u8, home: []const u8, cols: u16) ![]const u8 {
    var words = mem.tokenizeScalar(u8, line, ' ');
    const verb = words.next() orelse return line;
    var out: std.ArrayList(u8) = .empty;
    const git = mem.eql(u8, verb, "git");
    const search = mem.eql(u8, verb, "rg") or mem.eql(u8, verb, "grep");
    if (git) {
        var dir: ?[]const u8 = null;
        while (words.next()) |word| {
            if (mem.eql(u8, word, "--no-optional-locks")) continue;
            if (mem.eql(u8, word, "-C") and dir == null) {
                dir = words.next() orelse return line;
                if (mem.findAny(u8, dir.?, "\"'$") != null) return line;
                continue;
            }
            if (word[0] == '-' or mem.findAny(u8, word, "\"'$") != null) return line;
            try out.print(a, "git {s}", .{word});
            if (dir) |d| if (!mem.eql(u8, d, cwd)) {
                try out.print(a, " [-C {s}]", .{d});
            };
            break;
        } else return line;
    } else {
        const label = if (search) "search" else blk: {
            if (mem.eql(u8, verb, "sed")) {
                if (!mem.eql(u8, words.next() orelse return line, "-n")) return line;
                const script = words.next() orelse return line;
                if (!printRange(script)) return line;
                var files = words;
                while (files.next()) |file| {
                    if (file[0] == '-' or mem.findAny(u8, file, "\"'$*?[~") != null) return line;
                }
                try out.print(a, "read {s}", .{script});
                break :blk "";
            } else if (!mem.eql(u8, verb, "nl") and !mem.eql(u8, verb, "cat") and !mem.eql(u8, verb, "head") and !mem.eql(u8, verb, "tail")) return line;
            break :blk "read";
        };
        try out.appendSlice(a, label);
    }
    // Preserve quoted whitespace and patterns verbatim, even if path-like.
    var rest = words.rest();
    // In ambiguous option lists, even an absolute word can be a pattern.
    if (git or cwd.len == 0 or mem.startsWith(u8, rest, "-") or mem.find(u8, rest, " -") != null)
        return if (rest.len == 0) out.items else a.print("{s} {s}", .{ out.items, rest });
    var pattern = search;
    while (rest.len != 0) {
        try out.append(a, ' ');
        var quote: u8 = 0;
        var end: usize = 0;
        while (end < rest.len) : (end += 1) {
            const c = rest[end];
            if (quote == 0 and c == ' ') break;
            if (c == quote) quote = 0 else if (quote == 0 and (c == '\'' or c == '"')) quote = c;
        }
        const word = rest[0..end];
        try out.appendSlice(a, if (!pattern and mem.findAny(u8, word, "'\"$") == null and mem.startsWith(u8, word, "/")) try shortPath(a, word, cwd, home, cols -| theme.width(out.items)) else word);
        pattern = false;
        rest = mem.trimStart(u8, rest[end..], " ");
    }
    return out.items;
}

pub fn literal(a: A, cmd: []const u8) ![]const u8 {
    var n = @min(cmd.len, 1024);
    while (n > 0 and n < cmd.len and cmd[n] & 0xc0 == 0x80) n -= 1;
    var line = mem.sliceTo(cmd[0..n], '\n');
    for ([_][]const u8{ "\u{2028}", "\u{2029}" }) |sep| if (mem.find(u8, line, sep)) |i| {
        line = line[0..i];
    };
    const clean = mem.trimStart(u8, try Doc.single(a, line), " ");
    return if (line.len < cmd.len) try a.print("{s}…", .{clean}) else clean;
}

/// Store exactly what can be painted, including both kinds of ellipsis. This
/// is also the source of mouse events on measured but not yet painted rows.
pub fn preview(a: A, cmd: []const u8, skip: usize, cwd: []const u8, home: []const u8, cols: u16) ![]const u8 {
    if (cols == 0) return "";
    const raw = try literal(a, cmd[skip..]);
    const text = if (skip > 0)
        (if (mem.trim(u8, raw, " ").len == 0) try literal(a, cmd) else try a.print("… {s}", .{raw}))
    else if (cmd.len <= 1024 and simple(cmd) and mem.eql(u8, mem.trimStart(u8, cmd, " "), raw)) try describe(a, raw, cwd, home, cols) else raw;
    if (theme.width(text) <= cols) return text;
    var x: u16 = 0;
    var it = v.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        x += v.gwidth.gwidth(g.bytes(text), .unicode);
        if (x >= cols) return a.print("{s}…", .{text[0..g.start]});
    }
    return text;
}

pub fn hc(a: A, text: []const u8) !?[]const u8 {
    const open = "<hc from=\"";
    const close = "</hc>";
    if (!mem.startsWith(u8, text, open) or !mem.endsWith(u8, text, close)) return null;
    const id, const body = mem.cut(u8, text[open.len .. text.len - close.len], "\">") orelse return null;
    if (id.len == 0 or mem.find(u8, body, close) != null or mem.find(u8, body, open) != null) return null;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and mem.findScalar(u8, "_.-", c) == null) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "hc:{s}  ", .{id});
    var it = (std.unicode.Utf8View.init(body) catch return null).iterator();
    var start: usize = 0;
    while (it.nextCodepointSlice()) |glyph| {
        if (!proto.urlSpace(std.unicode.utf8Decode(glyph) catch unreachable)) continue;
        try out.appendSlice(a, try shortPath(a, body[start .. it.i - glyph.len], "", "", 54));
        try out.appendSlice(a, glyph);
        start = it.i;
    }
    try out.appendSlice(a, try shortPath(a, body[start..], "", "", 54));
    return out.items;
}

test "literal compound commands; only simple reads, searches and git get labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "sed -n -i 's/x/y/p' file", "sed -n 'w copy' file", "sed -n 1p file -i", "cat a;echo b", "cat a && b", "rg p || b", "nl a | sed", "sed -n p > f", "head < f", "cat `cmd`", "cat \"$(cmd)\"", "g(){ cat a; }", "cat 'oops", "git -c x=y diff", "cat a\nb" }) |cmd| {
        try std.testing.expectEqualStrings(try literal(a, cmd), try preview(a, cmd, 0, "", "", 90));
    }
    for ([_][2][]const u8{
        .{ "rg 'a|b  c' /home/me/repo/src", "search 'a|b  c' src" },
        .{ "grep foo /home/me/file", "search foo ~/file" },
        .{ "sed -n '1,9p' /home/me/repository/x", "read '1,9p' ~/repository/x" },
        .{ "git -C /home/me/repo --no-optional-locks diff --stat", "git diff --stat" },
        .{ "git --no-optional-locks -C /else show", "git show [-C /else]" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], try preview(a, pair[0], 0, "/home/me/repo", "/home/me", 90));
    try std.testing.expectEqual(0, common("cat a", "cat b"));
    try std.testing.expectEqual(0, common("1234567890123456789012345a", "1234567890123456789012345b"));
    const init = "g(){ git --no-optional-locks -C /work; }; ";
    const n = common(init ++ "g show file-a", init ++ "g show file-b");
    try std.testing.expectEqual(init.len, n);
    try std.testing.expectEqualStrings("… g show 界…", try preview(a, init ++ "g show 界界", n, "", "", 12));
}

test "paths never rewrite search patterns, Git arguments, links, or ambiguous bases" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "rg /repo/key /repo/file", "search /repo/key file" },
        .{ "grep -e /repo/key /repo/file", "search -e /repo/key /repo/file" },
        .{ "cat /repo//a", "read /repo//a" },
        .{ "git -C /repo/sub show /repo/key", "git show [-C /repo/sub] /repo/key" },
        .{ "cat a\u{2028}b", "cat a…" },
    }) |pair| try t.expectEqualStrings(pair[1], try preview(a, pair[0], 0, "/repo", "", 80));
    try t.expectEqualStrings("read …/target.zig", try preview(a, "cat /repo/" ++ "界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界" ++ "/target.zig", 0, "/repo", "", 23));
    try t.expectEqualStrings(@as([1023]u8, @splat('a')) ++ "…", try literal(a, @as([1023]u8, @splat('a')) ++ "界"));
    const cmd = "xxxxxxxxxxxxxxxxxxxxxxxx" ++ "  ";
    try t.expectEqualStrings(cmd, try preview(a, cmd, common(cmd, cmd), "", "", 80));
    const url = "https://example.org/abc";
    try t.expect(mem.endsWith(u8, (try hc(a, "<hc from=\"a\">/" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ "　" ++ url ++ "</hc>")).?, "　" ++ url));
}
