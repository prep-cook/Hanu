//! The `@` list above the composer: its word, its paths and the scan that reads them.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const i18n = @import("i18n.zig");
const slash = @import("slash.zig");
const units = @import("text_units.zig");
const ListCursor = @import("list_cursor.zig");
const Editor = @import("editor.zig").Editor;
const Target = @import("hit.zig").Target;
const Io = std.Io;
const A = std.mem.Allocator;
const mem = std.mem;

pub const max_rows = 8;

/// An `@` word: `bytes[start..end]` of the draft numbered `draft`.
pub const Word = struct { draft: u32, start: usize, end: usize };

/// The word the caret is in or just after, if it starts with `@`. A chip ends it.
fn wordAt(e: *const Editor) ?Word {
    if (e.search != null or e.isCommand()) return null;
    const text = e.bytes.items;
    var start = e.cursor;
    while (true) {
        if (start == 0) return null;
        const g = before(text[0..start]);
        if (g[0] == 0xf4 or m.isBlank(g)) return null;
        start -= g.len;
        if (g[0] == '@' and (start == 0 or opens(before(text[0..start])))) break;
    }
    var end = e.cursor;
    var it = std.unicode.Utf8View.initUnchecked(text[end..]).iterator();
    while (it.nextCodepointSlice()) |g| {
        if (g[0] == 0xf4 or m.isBlank(g) or mem.find(u8, ")]}>）］｝」』】》〉", g) != null) break;
        end += g.len;
    }
    return .{ .draft = e.drafts, .start = start, .end = end };
}

fn before(text: []const u8) []const u8 {
    var i = text.len - 1;
    while (text[i] & 0xc0 == 0x80) i -= 1;
    return text[i..];
}

fn opens(g: []const u8) bool {
    return m.isBlank(g) or units.opens(std.unicode.utf8Decode(g) catch return false);
}

const Match = struct {
    path: []const u8,
    rank: u8,

    fn of(path: []const u8, query: []const u8) ?Match {
        if (!slash.inOrder(path, query)) return null;
        const whole = mem.trimEnd(u8, path, "/");
        const name = whole[if (mem.findScalarLast(u8, whole, '/')) |i| i + 1 else 0..];
        const rank: u8 = if (std.ascii.startsWithIgnoreCase(name, query))
            0
        else if (contains(name, query))
            1
        else if (contains(path, query))
            2
        else
            3;
        return .{ .path = path, .rank = rank };
    }

    fn contains(text: []const u8, query: []const u8) bool {
        var rest = text;
        while (slash.findLetter(rest, query[0])) |i| : (rest = rest[i + 1 ..]) if (std.ascii.startsWithIgnoreCase(rest[i..], query)) return true;
        return false;
    }

    /// Files come before folders, then the shorter path.
    fn lessThan(x: Match, y: Match) bool {
        if (x.rank != y.rank) return x.rank < y.rank;
        const folder = mem.endsWith(u8, x.path, "/");
        if (folder != mem.endsWith(u8, y.path, "/")) return !folder;
        if (x.path.len != y.path.len) return x.path.len < y.path.len;
        return mem.lessThan(u8, x.path, y.path);
    }
};

/// Owned by the TTY.
pub const Picker = struct {
    word: ?Word = null,
    /// Only typing opens the list: not a paste, a recalled draft or a caret
    /// move. Esc closes it for the rest of the word.
    mode: enum { quiet, open, closed } = .quiet,
    cwd: u64 = 0,
    /// The paths this word waits for. A scan for an earlier number is stale.
    opening: u64 = 1,
    asked: u64 = 0,
    arena: ?std.heap.ArenaAllocator.State = null,
    paths: []const []const u8 = &.{},
    query: u64 = 0,
    found: [max_rows]Match = @splat(.{ .path = "", .rank = 0 }),
    len: usize = 0,
    selected: usize = 0,
    list: ListCursor = .{},

    fn drop(p: *Picker, a: A) void {
        if (p.arena) |state| state.promote(a).deinit();
        p.arena = null;
        p.paths = &.{};
        p.len = 0;
        p.opening += 1;
    }

    pub fn reset(p: *Picker, a: A) void {
        p.drop(a);
        p.word = null;
        p.mode = .quiet;
    }

    /// Follow the draft, the caret and the working directory.
    fn sync(p: *Picker, a: A, e: *const Editor, cwd: []const u8, typed: bool) void {
        const text = e.bytes.items;
        const word = wordAt(e) orelse {
            // The caret left the word. It is another one once its `@` is gone.
            if (p.word) |w| if (w.draft != e.drafts or w.start >= text.len or text[w.start] != '@') p.reset(a);
            return;
        };
        if (p.word) |w| if (w.draft != word.draft or w.start != word.start) p.reset(a);
        p.word = word;
        const here = std.hash.Wyhash.hash(0, cwd);
        if (p.cwd != here) p.drop(a);
        p.cwd = here;
        if (typed and p.mode == .quiet) p.mode = .open;
        const query = text[word.start + 1 .. word.end];
        const hash = std.hash.Wyhash.hash(0, query);
        if (hash != p.query) p.filter(query);
        p.query = hash;
    }

    fn filter(p: *Picker, query: []const u8) void {
        p.len = 0;
        p.selected = 0;
        p.list = .{};
        for (p.paths) |path| {
            const match = Match.of(path, query) orelse continue;
            var i = p.len;
            while (i != 0 and match.lessThan(p.found[i - 1])) i -= 1;
            if (i == max_rows) continue;
            p.len = @min(p.len + 1, max_rows);
            mem.copyBackwards(Match, p.found[i + 1 .. p.len], p.found[i .. p.len - 1]);
            p.found[i] = match;
        }
    }

    /// The word whose list shows for this draft.
    pub fn active(p: *const Picker, e: *const Editor) ?Word {
        if (p.mode != .open or p.len == 0) return null;
        const word = wordAt(e) orelse return null;
        return if (std.meta.eql(p.word, word)) word else null;
    }

    /// Select the path a click was painted for.
    pub fn choose(p: *Picker, target: Target) bool {
        for (p.found[0..p.len], 0..) |f, i| if (std.meta.eql(target, targetOf(f.path))) {
            p.selected = i;
            return true;
        };
        return false;
    }

    fn targetOf(path: []const u8) Target {
        return (Target{}).named(path).pick(.path, 0);
    }

    /// The matches and a row that keeps the key hints in view.
    pub fn rows(p: *const Picker) u16 {
        return @intCast(p.len + 1);
    }

    pub fn paint(p: *Picker, a: A, pal: *const theme.Palette, lang: i18n.Language, w: v.Window, y: u16, height: u16, hits: ?*@import("hit.zig").Map) !void {
        if (height == 0) return;
        const chosen = p.selected + 1;
        p.list.page = height;
        p.list.fit(p.len + 1, if (p.selected == 0 and height > 1) 0 else chosen, chosen + 1);
        var first: struct { end: u16 = 0, bg: v.Color = .default } = .{};
        for (p.found[0..p.len], 1..) |f, i| {
            const row = p.list.at(i, y) orelse continue;
            const bg = kit.listRow(pal, w, row, i == chosen, .default);
            const path = try kit.tail(a, try @import("turn_files.zig").escapePath(a, f.path), w.width -| kit.item_x);
            const name = if (mem.findScalarLast(u8, mem.trimEnd(u8, path, "/"), '/')) |at| at + 1 else 0;
            const end = pal.write(w, row, kit.item_x, path[0..name], .{ .fg = pal.subtle, .bg = bg });
            const last = pal.write(w, row, end, path[name..], .{ .fg = if (i == chosen) pal.focus else pal.text, .bg = bg, .bold = i == chosen });
            if (i == p.list.top) first = .{ .end = last, .bg = bg };
            if (hits) |map| map.add(w, row, 0, w.width, .{ .codepoint = v.Key.tab }, targetOf(f.path));
        }
        _ = kit.hintsRight(pal, w, y, i18n.of(lang).path_keys[@intFromBool(p.len == 1)..], first.end + 2, first.bg);
    }
};

/// The text for `path`: `./` keeps a draft from starting as a command, and
/// quotes hold a name with spaces together. A `/` command takes its path as it is.
fn inserted(a: A, path: []const u8, first: bool, argument: bool) ![]const u8 {
    const lead = if (first and mem.findScalar(u8, "!/", path[0]) != null) "./" else "";
    if (argument or mem.findScalar(u8, path, ' ') == null) return a.print("{s}{s} ", .{ lead, path });
    const quoted = try mem.replaceOwned(u8, a, path, "'", "'\\''");
    defer a.free(quoted);
    return a.print("'{s}{s}' ", .{ lead, quoted });
}

pub fn Input(comptime App: type) type {
    return struct {
        /// One scan off the TTY thread, which it wakes when done.
        pub const Job = struct {
            s: *App,
            cwd: []const u8,
            opening: u64,
            arena: std.heap.ArenaAllocator,
            paths: anyerror![]const []const u8 = error.Canceled,
            stop: Io.Event = .unset,
            done: Io.Event = .unset,
            task: Io.Future(void) = undefined,

            fn run(job: *Job) void {
                const s = job.s;
                var tmp = std.heap.ArenaAllocator.init(s.a);
                defer tmp.deinit();
                job.paths = rt.listPaths(job.arena.allocator(), tmp.allocator(), s.io, s.engine.base, job.cwd, &job.stop);
                job.done.set(s.io);
                s.wake();
            }

            fn deinit(job: *Job) void {
                job.arena.deinit();
                job.s.a.destroy(job);
            }
        };

        /// Keys the painted list takes before the editor.
        pub fn key(s: *App, k: v.Key) !bool {
            const word = shown(s) orelse return false;
            const p = &s.view.ui.files;
            const down = k.matches(v.Key.down, .{});
            if (down or k.matches(v.Key.up, .{})) {
                p.selected = ListCursor.cycle(p.selected, p.len, !down);
                return true;
            }
            if (k.matches(v.Key.escape, .{}) or k.matches('c', .{ .ctrl = true })) {
                p.drop(s.a);
                p.mode = .closed;
                return true;
            }
            if (!k.matches(v.Key.tab, .{}) and !k.matches(v.Key.enter, .{})) return false;
            {
                // The shell moved since the last frame: the next one lists again.
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (p.cwd != std.hash.Wyhash.hash(0, s.view.cwd.items)) return true;
            }
            const text = try inserted(s.a, p.found[p.selected].path, word.start == 0, s.editor.tabCompletes());
            defer s.a.free(text);
            const space = mem.startsWith(u8, s.editor.bytes.items[word.end..], " ");
            if (try s.editor.replace(s.a, word.start, word.end + @intFromBool(space), text) == .too_long) {
                try s.notify(.editor_limit);
            } else p.reset(s.a);
            return true;
        }

        /// The list takes no key before it has been painted.
        pub fn shown(s: *App) ?Word {
            return if (s.view.ui.popup_rows == 0) null else s.view.ui.files.active(&s.editor);
        }

        /// After each key and before each frame. Never waits for a scan.
        pub fn update(s: *App, typed: bool) !void {
            const p = &s.view.ui.files;
            if (s.scan) |job| if (job.done.isSet()) {
                s.scan = null;
                defer job.deinit();
                job.task.await(s.io);
                if (job.opening == p.opening) if (job.paths) |paths| {
                    p.arena = job.arena.state;
                    job.arena = .init(s.a);
                    p.paths = paths;
                    p.query = ~p.query;
                    s.repaint = true;
                } else |_| {};
            };
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            const cwd = s.view.cwd.items;
            p.sync(s.a, &s.editor, cwd, typed);
            if (s.scan) |job| {
                if (job.opening != p.opening) job.stop.set(s.io);
            } else if (p.mode == .open and p.asked != p.opening and cwd.len != 0) {
                p.asked = p.opening;
                try start(s, cwd);
            }
        }

        fn start(s: *App, cwd: []const u8) !void {
            const job = try s.a.create(Job);
            job.* = .{ .s = s, .cwd = "", .opening = s.view.ui.files.opening, .arena = .init(s.a) };
            errdefer job.deinit();
            job.cwd = try job.arena.allocator().dupe(u8, cwd);
            job.task = s.io.concurrent(Job.run, .{job}) catch return job.deinit();
            s.scan = job;
        }

        pub fn stop(s: *App) void {
            if (s.scan) |job| {
                s.scan = null;
                job.task.cancel(s.io);
                job.deinit();
            }
            s.view.ui.files.reset(s.a);
        }
    };
}

test "names that start with the text come first, then names, paths and letters in order; files before folders, then short" {
    const t = std.testing;
    var p: Picker = .{ .paths = &.{ "docs/syntax.md", "docs/taxes/", "src/tax_test.zig", "t/a/x.md", "data/tax-rates.json", "taxi/plan.md", "src/Tax.zig", "README.md" } };
    p.filter("tAx");
    for ([_][]const u8{ "src/Tax.zig", "src/tax_test.zig", "data/tax-rates.json", "docs/taxes/", "docs/syntax.md", "taxi/plan.md", "t/a/x.md" }, p.found[0..p.len]) |want, got| try t.expectEqualStrings(want, got.path);
    var many: [100][]const u8 = undefined;
    const long: [100]u8 = @splat('x');
    for (&many, 0..) |*name, i| name.* = long[0 .. 100 - i];
    p.paths = &many;
    p.filter("");
    try t.expectEqual(max_rows, p.len);
    for (p.found, 1..) |f, i| try t.expectEqual(i, f.path.len);
    p.filter("y");
    try t.expectEqual(0, p.len);
}

test "an @ word starts the draft or follows a space, a line start or an opening bracket" {
    const t = std.testing;
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    // `|` is the caret; the word found stands after the arrow.
    for ([_][2][]const u8{
        .{ "@|", "@" },
        .{ "see @src/a|", "@src/a" },
        .{ "one\n@a|b two", "@ab" },
        .{ "(@a|)", "@a" },
        .{ "看「@稅|」的", "@稅" },
        .{ "@f(1)|", "@f(1)" },
        .{ "me@example.org|", "" },
        .{ "看@a|", "" },
        .{ "|@a", "" },
        .{ "@a |", "" },
        .{ "!cat @a|", "" },
    }) |case| {
        const at = mem.findScalar(u8, case[0], '|').?;
        try e.set(t.allocator, case[0][0..at]);
        try e.bytes.appendSlice(t.allocator, case[0][at + 1 ..]);
        const word = wordAt(&e);
        try t.expectEqualStrings(case[1], if (word) |w| e.bytes.items[w.start..w.end] else "");
    }
}

test "an inserted path is plain, quoted if it has a space, and never starts a command" {
    const t = std.testing;
    for ([_][2][]const u8{ .{ "src/a.zig", "src/a.zig " }, .{ "!run", "./!run " }, .{ "/x", ".//x " }, .{ "a b", "'a b' " }, .{ "!it's a", "'./!it'\\''s a' " } }) |case| {
        const text = try inserted(t.allocator, case[0], true, false);
        defer t.allocator.free(text);
        try t.expectEqualStrings(case[1], text);
    }
    const later = try inserted(t.allocator, "!run", false, false);
    defer t.allocator.free(later);
    try t.expectEqualStrings("!run ", later);
}
