//! Display-only activity for a completed group of Bash calls.
const std = @import("std");
const mem = std.mem;
const Block = @import("cells.zig").Block;
const Activity = @import("i18n.zig").Strings.Activity;
const counted = @import("turn_status.zig").counted;
const A = mem.Allocator;

const Str = []const u8;
const Action = union(enum) { pr: usize, read: []const Str, search, commit, push, tests, plan, watch, cancel, other };

fn oneOf(word: Str, choices: []const Str) bool {
    for (choices) |choice| if (mem.eql(u8, word, choice)) return true;
    return false;
}

/// Leave unsupported syntax in `rest` so a prefix never counts as a full command.
const Words = struct {
    rest: Str,
    const separators = " \t";

    fn next(w: *Words) ?Str {
        const s = mem.trimStart(u8, w.rest, separators);
        w.rest = s;
        if (s.len == 0 or s[0] == '#') return null;
        if (s[0] == '\'' or s[0] == '"') {
            const end = mem.findScalarPos(u8, s, 1, s[0]) orelse return null;
            if (end == 1) return null;
            if (end + 1 < s.len and mem.findScalar(u8, separators, s[end + 1]) == null) return null;
            if (s[0] == '"' and mem.findAny(u8, s[1..end], "\\`$") != null) return null;
            w.rest = s[end + 1 ..];
            return s[1..end];
        }
        const end = mem.findAny(u8, s, separators) orelse s.len;
        if (mem.findAny(u8, s[0..end], "\r\n;|&<>\\`$*?[{~'\"()") != null) return null;
        w.rest = s[end..];
        return s[0..end];
    }

    fn drain(w: *Words) bool {
        while (w.next() != null) {}
        return w.rest.len == 0;
    }
};

fn readOption(verb: Str, flag: Str, words: *Words) bool {
    if (flag.len < 2) return false;
    if (mem.eql(u8, verb, "cat")) return mem.findNone(u8, flag[1..], "AbBenstTuv") == null;
    if (mem.eql(u8, verb, "less")) return mem.findNone(u8, flag[1..], "FINRSX") == null;
    if (!oneOf(verb, &.{ "head", "tail" })) return false;
    if (oneOf(flag, &.{ "-q", "-v", "-f", "-F" })) return true;
    if (oneOf(flag, &.{ "-n", "-c", "--lines", "--bytes" })) return words.next() != null;
    const n = mem.cutPrefix(u8, flag, "--lines=") orelse mem.cutPrefix(u8, flag, "--bytes=") orelse
        mem.cutPrefix(u8, flag, "-n") orelse mem.cutPrefix(u8, flag, "-c") orelse flag[1..];
    return n.len > 0 and mem.findNone(u8, n, "+-0123456789") == null;
}

fn readFiles(a: A, verb: Str, words: *Words) !Action {
    if (mem.eql(u8, verb, "sed")) {
        if (!mem.eql(u8, words.next() orelse return .other, "-n")) return .other;
        var script = words.next() orelse return .other;
        if (mem.eql(u8, script, "-e")) script = words.next() orelse return .other;
        if (script[0] == '-') return .other;
    }
    var paths: std.ArrayList(Str) = .empty;
    var options = true;
    while (words.next()) |word| {
        if (options and word[0] == '-') {
            if (mem.eql(u8, word, "--")) {
                options = false;
            } else if (!readOption(verb, word, words)) return .other;
            continue;
        }
        try paths.append(a, word);
    }
    return if (paths.items.len == 0) .other else .{ .read = paths.items };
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

/// Only a single stdout redirection to the literal plan path. Parse the
/// producer with the same conservative word grammar as every other action.
fn writesPlan(cmd: Str) bool {
    const at = mem.findScalarLast(u8, cmd, '>') orelse return false;
    const target = mem.trimStart(u8, cmd[at + 1 ..], Words.separators);
    if (!oneOf(target, &.{ "\"$HANU_TODO_FILE\"", "$HANU_TODO_FILE", "working/todo.md", "\"working/todo.md\"", "'working/todo.md'" })) return false;
    const before = cmd[0 .. at - @intFromBool(at > 0 and cmd[at - 1] == '>')];
    var words: Words = .{ .rest = before };
    if (words.next() == null or !words.drain()) return false;
    // A bare number touching '>' would redirect a different descriptor.
    const last = if (mem.findLastAny(u8, before, Words.separators)) |i| before[i + 1 ..] else before;
    return last.len == 0 or mem.findNone(u8, last, "0123456789") != null;
}

/// `cat > PLAN <<'X'`, the redirections in either order, when the command ends
/// with the heredoc. An unquoted delimiter leaves `$` and backticks to the shell.
/// `<<-` ends at other lines and is not read.
fn heredocPlan(a: A, cmd: Str) !bool {
    const line, const body = mem.cutScalar(u8, cmd, '\n') orelse return false;
    const at = mem.find(u8, line, "<<") orelse return false;
    if (mem.startsWith(u8, line[at + 2 ..], "-")) return false;
    var words: Words = .{ .rest = line[at + 2 ..] };
    const end = words.next() orelse return false;
    const quoted = oneOf((end.ptr - 1)[0..1], &.{ "'", "\"" });
    if (!quoted and mem.findAny(u8, body, "$`") != null) return false;
    var lines = mem.splitScalar(u8, body, '\n');
    while (lines.next()) |text| {
        if (mem.eql(u8, text, end)) break;
    } else return false;
    const command = try mem.concat(a, u8, &.{ line[0..at], words.rest });
    return lines.index == null and mem.startsWith(u8, line, "cat ") and writesPlan(mem.trimEnd(u8, command, Words.separators));
}

fn classify(a: A, cmd: Str, output: Str, ok: bool) !Action {
    var words = Words{ .rest = mem.trim(u8, cmd, " \t\r\n") };
    if (ok and (writesPlan(words.rest) or try heredocPlan(a, words.rest))) return .plan;
    const action = try simpleCommand(a, &words, output, ok);
    if (action == .other) return .other;
    // The exit status and output belong to the whole call, not its first command.
    return if (words.drain()) action else .other;
}

fn simpleCommand(a: A, words: *Words, output: Str, ok: bool) !Action {
    const verb = words.next() orelse return .other;
    if (oneOf(verb, &.{ "grep", "rg", "find", "ls" })) return .search;
    if (oneOf(verb, &.{ "cat", "head", "tail", "sed", "less" })) return readFiles(a, verb, words);
    if (mem.eql(u8, verb, "pytest")) return .tests;
    const sub = words.next() orelse return .other;
    if (ok and mem.eql(u8, verb, "hanu") and mem.eql(u8, sub, "task")) {
        const op = words.next() orelse return .other;
        const arg = words.next() orelse return .other;
        if (oneOf(arg, &.{ "--help", "-h" }) or mem.find(u8, output, "[host: task operations discarded: ") != null) return .other;
        if (mem.eql(u8, op, "watch")) return .watch;
        if (mem.eql(u8, op, "cancel") and mem.trim(u8, words.rest, Words.separators).len == 0) return .cancel;
        return .other;
    }
    if (ok and mem.eql(u8, verb, "gh") and mem.eql(u8, sub, "pr") and mem.eql(u8, words.next() orelse return .other, "create")) {
        if (prNumber(output)) |n| return .{ .pr = n };
    }
    if (ok and mem.eql(u8, verb, "git") and oneOf(sub, &.{ "commit", "push" })) {
        while (words.next()) |arg| {
            if (oneOf(arg, &.{ "--dry-run", "--help", "-h" }) or (mem.eql(u8, sub, "push") and mem.eql(u8, arg, "-n"))) return .other;
        }
        return if (mem.eql(u8, sub, "commit")) .commit else .push;
    }
    if (mem.eql(u8, sub, "test") and oneOf(verb, &.{ "zig", "go", "cargo", "make", "npm", "pnpm", "yarn", "bun", "deno" })) return .tests;
    if (mem.eql(u8, verb, "zig") and mem.eql(u8, sub, "build") and mem.eql(u8, words.next() orelse return .other, "test")) return .tests;
    if (oneOf(verb, &.{ "python", "python3" }) and mem.eql(u8, sub, "-m") and oneOf(words.next() orelse return .other, &.{ "pytest", "unittest" })) return .tests;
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
    var plan = false;
    var started: usize = 0;
    var cancelled: usize = 0;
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
            .plan => plan = true,
            .watch => started += 1,
            .cancel => cancelled += 1,
            .other => other += 1,
        }
    }
    try phrases.count(reads, text.read_one, text.read_many);
    try phrases.count(searches, text.searched_one, text.searched_many);
    try phrases.count(run[run.len - 1].edited, text.edited_one, text.edited_many);
    if (committed) try phrases.add(text.committed);
    if (pushed) try phrases.add(text.pushed);
    if (tests) try phrases.add(text.ran_tests);
    if (plan) try phrases.add(text.updated_plan);
    try phrases.count(started, text.started_one, text.started_many);
    try phrases.count(cancelled, text.cancelled_one, text.cancelled_many);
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
        .{ .commands = &.{ "printf '%s\\n' '- [>] build' > \"$HANU_TODO_FILE\"", "echo done >>working/todo.md" }, .want = "Updated plan" },
        .{ .commands = &.{ "cat > \"$HANU_TODO_FILE\" <<'EOF'\n- [x] read `a`\n- [>] fix $b\nEOF\n", "cat <<EOF > working/todo.md\n- [ ] build\nEOF", "cat >>$HANU_TODO_FILE << \"X\"\nX" }, .want = "Updated plan" },
        .{ .commands = &.{
            "cat > working/todo.md <<'X'\na\nX\nmake",                          "cat > working/todo.md <<'X' && make\na\nX",  "cat > working/todo.md <<X\n$(make)\nX",
            "cat > working/todo.md <<X\n`make`\nX",                             "cat > notes.md <<'X'\na\nX",                 "bash > working/todo.md <<'X'\nmake\nX",
            "cd src\ncat > working/todo.md <<'X'\na\nX",                        "cat > working/todo.md <<'X'\na\nX\nmake\nX", "cat > working/todo.md 3<<'X'\na\nX",
            "cat > working/todo.md <<'X' > other\na\nX",                        "cat > working/todo.md <<'X'\na\n  X",        "cat > working/todo.md <<< 'X'\na\nX",
            "cat >working/todo.md <<-X\nplan\nX\ncat >other <<'-X'\nother\n-X", "cat > working/todo.md <<-X\na\nX",
        }, .want = "Ran 14 shell commands" },
        .{ .commands = &.{"cat > working/todo.md <<'X'\na\nX"}, .ok = false, .want = "Ran 1 shell command" },
        .{ .commands = &.{ "hanu task watch --timeout-s 30 -- 'make test'", "hanu task watch --timeout-s 5 -- 'echo one | cat'", "hanu task cancel bg-1-2-1" }, .want = "Started 2 background tasks, requested cancellation of 1 background task" },
        .{ .commands = &.{ "hanu task cancel bg-1-2-1", "hanu task watch -- make", "hanu task cancel bg-1-2-2" }, .output = "\n[host: task operations discarded: /bg cancel all]", .want = "Ran 3 shell commands" },
        .{ .commands = &.{ "hanu task watch job | cat", "echo a && echo b > working/todo.md", "hanu task cancel bg-2-1-1; ls", "echo x 2>working/todo.md", "cat working/todo.md | tee working/todo.md", "hanu task watch $(cmd)", "echo x > '$HANU_TODO_FILE'" }, .want = "Ran 7 shell commands" },
        .{ .commands = &.{ "echo x > working/todo.md", "hanu task cancel bg-1-2-1" }, .ok = false, .want = "Ran 2 shell commands" },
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
