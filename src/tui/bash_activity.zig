//! Display-only activity for a completed group of Bash calls.
const std = @import("std");
const mem = std.mem;
const Block = @import("cells.zig").Block;
const Activity = @import("i18n.zig").Strings.Activity;
const A = mem.Allocator;

/// `N` in a table entry, the count, replaced by `n`.
pub fn counted(a: A, text: []const u8, n: usize) ![]const u8 {
    var from: usize = 0;
    while (mem.findPos(u8, text, from, "N")) |at| : (from = at + 1) {
        const before = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const after = at + 1 == text.len or !std.ascii.isAlphanumeric(text[at + 1]);
        if (before and after) return a.print("{s}{d}{s}", .{ text[0..at], n, text[at + 1 ..] });
    }
    return text;
}

const Str = []const u8;
const Action = union(enum) { pr: usize, read: []const Str, search, commit, push, tests, other };

fn oneOf(word: Str, choices: []const Str) bool {
    for (choices) |choice| if (mem.eql(u8, word, choice)) return true;
    return false;
}

/// Leave unsupported syntax in `rest` so a prefix never counts as a full command.
const Words = struct {
    rest: Str,
    const separators = " \t";

    fn next(w: *Words) Str {
        const s = mem.trimStart(u8, w.rest, separators);
        w.rest = s;
        if (s.len == 0 or s[0] == '#') return "";
        if (s[0] == '\'' or s[0] == '"') {
            const end = mem.findScalarPos(u8, s, 1, s[0]) orelse return "";
            if (end == 1) return "";
            if (end + 1 < s.len and mem.findScalar(u8, separators, s[end + 1]) == null) return "";
            if (s[0] == '"' and mem.findAny(u8, s[1..end], "\\`$") != null) return "";
            w.rest = s[end + 1 ..];
            return s[1..end];
        }
        const end = mem.findAny(u8, s, separators) orelse s.len;
        if (mem.findAny(u8, s[0..end], "\r\n;|&<>\\`$*?[{~'\"()") != null) return "";
        w.rest = s[end..];
        return s[0..end];
    }
};

fn readOption(verb: Str, flag: Str, words: *Words) bool {
    if (flag.len < 2) return false;
    if (mem.eql(u8, verb, "cat")) return mem.findNone(u8, flag[1..], "AbBenstTuv") == null;
    if (mem.eql(u8, verb, "less")) return mem.findNone(u8, flag[1..], "FINRSX") == null;
    if (!oneOf(verb, &.{ "head", "tail" })) return false;
    if (oneOf(flag, &.{ "-q", "-v", "-f", "-F" })) return true;
    if (oneOf(flag, &.{ "-n", "-c", "--lines", "--bytes" })) return words.next().len != 0;
    const n = mem.cutPrefix(u8, flag, "--lines=") orelse mem.cutPrefix(u8, flag, "--bytes=") orelse
        mem.cutPrefix(u8, flag, "-n") orelse mem.cutPrefix(u8, flag, "-c") orelse flag[1..];
    return n.len > 0 and mem.findNone(u8, n, "+-0123456789") == null;
}

fn readFiles(a: A, verb: Str, words: *Words) !Action {
    if (mem.eql(u8, verb, "sed")) {
        if (!mem.eql(u8, words.next(), "-n")) return .other;
        var script = words.next();
        if (mem.eql(u8, script, "-e")) script = words.next();
        if (script.len == 0 or script[0] == '-') return .other;
    }
    var paths: std.ArrayList(Str) = .empty;
    var options = true;
    while (true) {
        const word = words.next();
        if (word.len == 0) break;
        if (options and word[0] == '-') {
            if (mem.eql(u8, word, "--")) {
                options = false;
            } else if (!readOption(verb, word, words)) return .other;
            continue;
        }
        try paths.append(a, word);
    }
    if (paths.items.len == 0) return .other;
    return .{ .read = paths.items };
}

fn prNumber(output: Str) ?usize {
    var tokens = mem.tokenizeAny(u8, output, " \t\r\n<>\"'()");
    while (tokens.next()) |token| {
        const url = mem.cutPrefix(u8, token, "https://") orelse continue;
        var parts = mem.splitScalar(u8, url, '/');
        const host = parts.next() orelse continue;
        const owner = parts.next() orelse continue;
        const repo = parts.next() orelse continue;
        if (host.len == 0 or owner.len == 0 or repo.len == 0) continue;
        if (!mem.eql(u8, parts.next() orelse continue, "pull")) continue;
        const digits = mem.sliceTo(parts.next() orelse continue, '?');
        if (mem.findNone(u8, digits, "0123456789") != null) continue;
        const n = std.fmt.parseInt(usize, digits, 10) catch continue;
        if (n > 0) return n;
    }
    return null;
}

fn classify(a: A, cmd: Str, output: Str, ok: bool) !Action {
    var words = Words{ .rest = mem.trim(u8, cmd, " \t\r\n") };
    const action = try simpleCommand(a, &words, output, ok);
    if (action == .other) return .other;
    // The exit status and output belong to the whole call, not its first command.
    while (words.next().len != 0) {}
    return if (words.rest.len == 0) action else .other;
}

fn simpleCommand(a: A, words: *Words, output: Str, ok: bool) !Action {
    const verb = words.next();
    if (oneOf(verb, &.{ "grep", "rg", "find", "ls" })) return .search;
    if (oneOf(verb, &.{ "cat", "head", "tail", "sed", "less" })) return readFiles(a, verb, words);
    if (mem.eql(u8, verb, "pytest")) return .tests;
    const sub = words.next();
    if (ok and mem.eql(u8, verb, "gh") and mem.eql(u8, sub, "pr") and mem.eql(u8, words.next(), "create")) {
        if (prNumber(output)) |n| return .{ .pr = n };
    }
    if (ok and mem.eql(u8, verb, "git") and oneOf(sub, &.{ "commit", "push" })) {
        while (true) {
            const arg = words.next();
            if (arg.len == 0) break;
            if (oneOf(arg, &.{ "--dry-run", "--help", "-h" }) or (mem.eql(u8, sub, "push") and mem.eql(u8, arg, "-n"))) return .other;
        }
        return if (mem.eql(u8, sub, "commit")) .commit else .push;
    }
    if (mem.eql(u8, sub, "test") and oneOf(verb, &.{ "zig", "go", "cargo", "make", "npm", "pnpm", "yarn", "bun", "deno" })) return .tests;
    if (mem.eql(u8, verb, "zig") and mem.eql(u8, sub, "build") and mem.eql(u8, words.next(), "test")) return .tests;
    if (oneOf(verb, &.{ "python", "python3" }) and mem.eql(u8, sub, "-m") and oneOf(words.next(), &.{ "pytest", "unittest" })) return .tests;
    return .other;
}

const Phrases = struct {
    a: A,
    join: Str,
    out: std.ArrayList(u8) = .empty,

    fn add(p: *Phrases, phrase: Str) !void {
        if (p.out.items.len != 0) try p.out.appendSlice(p.a, p.join);
        const start = p.out.items.len;
        try p.out.appendSlice(p.a, phrase);
        if (start != 0) p.out.items[start] = std.ascii.toLower(p.out.items[start]);
    }

    fn count(p: *Phrases, n: usize, one: Str, many: Str) !void {
        if (n != 0) try p.add(try counted(p.a, if (n == 1) one else many, n));
    }
};

/// The frame arena owns all scratch space. Only inspect a group when its line is painted.
pub fn summary(a: A, run: []const Block, text: Activity) !Str {
    var phrases: Phrases = .{ .a = a, .join = text.join };
    const Paths = std.StringHashMapUnmanaged(void);
    var directories: std.StringHashMapUnmanaged(Paths) = .empty;
    var absolute: Paths = .empty;
    var reads: usize = 0;
    var searches: usize = 0;
    var other: usize = 0;
    var committed = false;
    var pushed = false;
    var tests = false;
    for (run) |*b| {
        if (b.dropped or b.kind != .bash or b.state == .queued) continue;
        switch (try classify(a, b.cmd, b.doc.text.items, b.state == .ok)) {
            .pr => |n| try phrases.add(try counted(a, text.created_pr, n)),
            .read => |files| {
                const dir = try directories.getOrPut(a, b.base);
                if (!dir.found_existing) dir.value_ptr.* = .empty;
                for (files) |path| {
                    const paths = if (std.Io.Dir.path.isAbsolute(path)) &absolute else dir.value_ptr;
                    if (!(try paths.getOrPut(a, path)).found_existing) reads += 1;
                }
            },
            .search => searches += 1,
            .commit => committed = true,
            .push => pushed = true,
            .tests => tests = true,
            .other => other += 1,
        }
    }
    try phrases.count(reads, text.read_one, text.read_many);
    try phrases.count(searches, text.searched_one, text.searched_many);
    try phrases.count(run[run.len - 1].edited, text.edited_one, text.edited_many);
    if (committed) try phrases.add(text.committed);
    if (pushed) try phrases.add(text.pushed);
    if (tests) try phrases.add(text.ran_tests);
    try phrases.count(other, text.ran_one, text.ran_many);
    return phrases.out.items;
}

test "read and search reject partial operands and unsupported shell syntax" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_]Str{ "cat a >out b", "cat a 2>log", "head a <in", "rg pattern >out", "grep x $(files)", "ls 'unfinished", "find . `args`" }) |cmd| {
        try std.testing.expect(try classify(ar.allocator(), cmd, "", true) == .other);
    }
}

test "completed Bash group classifies simple commands, not chains or descriptions" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = @import("i18n.zig").of(.en).activity;
    const pr = "Created pull request:\nhttps://github.com/org/repo/pull/60\n";
    const Case = struct { commands: []const []const u8, want: []const u8, output: []const u8 = "", ok: bool = true, edited: usize = 0 };
    for ([_]Case{
        .{ .commands = &.{"cat a b"}, .want = "Read 2 files" },
        .{ .commands = &.{"git push"}, .want = "Pushed" },
        .{ .commands = &.{"cat a\n"}, .want = "Read 1 file" },
        .{ .commands = &.{ "true", "cat README", "gh pr create --fill" }, .output = pr, .want = "Created PR #60, read 1 file, ran 1 shell command" },
        .{ .commands = &.{ "gh pr create", "gh pr view" }, .want = "Ran 2 shell commands", .output = "not a URL: /pull/60" },
        .{ .commands = &.{ "gh pr create", "git commit -m fail", "git push" }, .output = pr, .ok = false, .want = "Ran 3 shell commands" },
        .{ .commands = &.{ "git commit-tree", "git push --dry-run", "git commit --dry-run" }, .want = "Ran 3 shell commands" },
        .{ .commands = &.{ "  grep foo|wc -l", "rg foo && cat x", "find .", "ls -la" }, .want = "Searched 2 times, ran 2 shell commands" },
        .{ .commands = &.{ "cd src && rg foo", "echo cat foo", "true", "printf x | grep x", "lsblk" }, .want = "Ran 5 shell commands" },
        .{ .commands = &.{ "cat a b|other", "tail -n 5 b", "head -10 a", "sed -n '1,5p' 'a b'", "less \"a b\"" }, .want = "Read 3 files, ran 1 shell command" },
        .{ .commands = &.{ "head --lines=2 file 2>/dev/null", "sed -n -e '2p' file", "cat -n file && cat other" }, .want = "Read 1 file, ran 2 shell commands" },
        .{ .commands = &.{ "git commit -m msg; true", "git push | cat", "(pytest)", "npm test\ntrue", "zig build test $(opts)" }, .want = "Ran 5 shell commands" },
        .{ .commands = &.{ "git commit -m 'fix a | b'", "cat '甲>乙'", "rg 'a|b'", "pytest -k 'a && b'" }, .want = "Read 1 file, searched 1 time, committed, ran tests" },
        .{ .commands = &.{ "cat a 'unfinished", "sed -n -i '1p' file", "less -p query file" }, .want = "Ran 3 shell commands" },
        .{ .commands = &.{ "cat", "cat *.zig", "cat $file", "sed -i 's/a/b/' x", "cat <<EOF\nx\nEOF" }, .want = "Ran 5 shell commands" },
        .{ .commands = &.{ "zig build test", "pytest -q", "npm test", "cargo test", "go test ./...", "python -m pytest" }, .want = "Ran tests" },
        .{ .commands = &.{ "zig build testing", "pytest-x", "npm install", "npm test" }, .want = "Ran tests, ran 3 shell commands" },
        .{ .commands = &.{ "ls", "cat a", "git push", "git commit -m msg", "pytest", "other" }, .edited = 2, .want = "Read 1 file, searched 1 time, edited 2 files, committed, pushed, ran tests, ran 1 shell command" },
        .{ .commands = &.{ "touch x", "true" }, .edited = 1, .want = "Edited 1 file, ran 2 shell commands" },
    }) |case| {
        const run = try a.alloc(Block, case.commands.len);
        for (run, case.commands) |*b, cmd| {
            b.* = .{ .kind = .bash, .state = if (case.ok) .ok else .failed, .cmd = cmd, .description = "git push" };
            try b.doc.append(a, case.output);
        }
        run[run.len - 1].edited = case.edited;
        try t.expectEqualStrings(case.want, try summary(a, run, text));
    }
}
