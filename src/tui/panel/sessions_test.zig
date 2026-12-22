const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const Hit = @import("../hit.zig");
const i18n = @import("../i18n.zig");
const Mouse = @import("../decoder.zig").Mouse;
const projection = @import("../projection.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Sessions = @import("sessions.zig");
const Index = @import("sessions_scan.zig");
const Action = Sessions.Action;
const Mode = Sessions.Mode;
const Session = Index.Session;
const State = Index.State;
const Scope = Index.Scope;
const Filter = Index.Filter;
const Range = Index.Range;
const init = Sessions.init;
const load = Sessions.load;
const each = rt.inventory.each;
const ago = Index.ago;
const bytes = Index.bytes;
const testing = std.testing;

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return mem.trimEnd(u8, text.items, " ");
}

/// The row painted at `y` as one text, every row of the window joined by newlines.
fn screenText(a: A, w: v.Window) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..w.height) |y| {
        try out.appendSlice(a, try rowText(a, w, @intCast(y)));
        try out.append(a, '\n');
    }
    return out.items;
}

const hour = std.time.ms_per_hour;
/// 2026-12-16 12:00 UTC.
const noon: i64 = 1_797_422_400_000;

/// Seven sessions: the current one, one held by another Hanu, one from
/// another launch environment, one named, one without a turn, and two plain
/// ones, given oldest first.
fn sample() [7]Session {
    return .{
        .{ .id = "away0001", .first = "started in another shell", .role = .agent, .last_ms = noon - 4 * hour, .issue = .damaged },
        .{ .id = "0000old0", .first = "port the exporter", .role = .agent, .last_ms = noon - 3 * std.time.ms_per_day, .size = 21_400_000 },
        .{ .id = "busy1234aaaa", .first = "review PR 12", .role = .advisor, .last_ms = noon - 2 * hour, .busy = true },
        .{ .id = "named567", .name = "billing split", .first = "split the billing module", .role = .agent, .last_ms = noon - 5 * hour, .bg = true, .size = 683_213 },
        .{ .id = "fresh999", .first = "working draft", .role = .agent, .last_ms = noon - 30 * std.time.ms_per_min },
        .{ .id = "me000000", .first = "fix the \x1b[31mflaky\x1b[0m test\nsecond line", .role = .agent, .last_ms = noon, .size = 512, .launch = "/home/zakk/code/billing", .git_branch = "topic" },
        .{ .id = "plain222", .first = "write the README", .role = .advisor, .last_ms = noon - 10 * std.time.ms_per_min, .size = 2048 },
    };
}

const local: Scope = .{ .current = "me000000", .now_ms = noon };

fn ids(s: *const Sessions, a: A) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.index.visible.items) |i| {
        if (out.items.len != 0) try out.append(a, ' ');
        try out.appendSlice(a, s.index.entries[i].id);
    }
    return out.items;
}

fn press(s: *Sessions, cp: u21) !Action {
    return s.key(.{ .codepoint = cp }, false);
}

fn ctrl(s: *Sessions, c: u21) !Action {
    return s.key(.{ .codepoint = c, .mods = .{ .ctrl = true } }, false);
}

fn typeText(s: *Sessions, text: []const u8) !void {
    for (text) |c| _ = try s.key(.{ .codepoint = c, .text = &.{c} }, false);
}

test "resume picker: entries own the Git fields from the latest launch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", testing.environ.getPosix("PATH") orelse return error.NoPath);
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "topic" },
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-q", "--allow-empty", "-m", "initial" },
    }) |argv| {
        const result = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .environ_map = &env });
        try testing.expect(result.term.success());
    }
    const dir = try tmp.dir.createDirPathOpen(io, "here/saved", .{});
    defer dir.close(io);
    var run = try rt.init(testing.allocator, io, dir, &env, cwd, .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "m",
        .session_id = "saved",
    }, false, .{});
    _ = try run.session.commit(try run.session.begin(a, .human), &.{ .{ .user_message = .{ .text = "hi" } }, .{ .model_turn = .{} } }, 1);
    run.deinit();
    var s = try load(testing.allocator, io, tmp.dir, .{ .current = "cur", .here = "here", .now_ms = noon });
    defer s.deinit();
    const entry = s.index.chosen().?;
    try testing.expectEqualStrings("topic", entry.git_branch);
    try testing.expectEqualStrings(cwd, entry.git_worktree);
    try testing.expectEqualStrings(try a.print("{s}/.git", .{cwd}), entry.git_common_dir);
    try testing.expect(mem.find(u8, try s.previewFacts(a, entry, &.{}), "topic") == null);
}

test "resume picker: newest first, the current session marked, clean titles" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try testing.expectEqualStrings("me000000 plain222 fresh999 busy1234aaaa away0001 named567 0000old0", try ids(&s, a));
    try testing.expectEqual(State.current, s.index.entries[0].state);
    try testing.expectEqualStrings("fix the flaky test second line", s.index.entries[0].title());
    // The selection starts on the newest session that is not this one.
    try testing.expectEqualStrings("plain222", s.index.chosen().?.id);
    // Equal times order by id.
    const tied = [_]Session{ .{ .id = "b", .first = "b", .last_ms = 5 }, .{ .id = "a", .first = "a", .last_ms = 5 }, .{ .id = "c", .first = "c" } };
    var t2 = try init(testing.allocator, &tied, .{ .current = "x", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqualStrings("a b c", try ids(&t2, a));
}

test "resume picker: unavailable sessions cannot open; Enter opens the selection, Esc closes" {
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try testing.expectEqual(State.busy, s.index.entries[3].state);
    try testing.expectEqual(State.damaged, s.index.entries[4].state);
    _ = try press(&s, v.Key.down);
    try testing.expectEqualStrings("fresh999", s.index.chosen().?.id);
    // Every row is reachable. Enter on a disabled row explains the state.
    _ = try press(&s, v.Key.down);
    try testing.expectEqual(State.busy, s.index.chosen().?.state);
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    try testing.expect(s.refused);
    _ = try press(&s, v.Key.down);
    try testing.expectEqual(State.damaged, s.index.chosen().?.state);
    _ = try press(&s, v.Key.up);
    try testing.expectEqual(State.busy, s.index.chosen().?.state);

    _ = try press(&s, v.Key.end);
    try testing.expectEqualStrings("0000old0", s.index.chosen().?.id);
    _ = try press(&s, v.Key.home);
    try testing.expectEqual(State.current, s.index.chosen().?.state);
    _ = try press(&s, v.Key.down);
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("plain222", act.open.id);
    try testing.expectEqual(null, act.open.elsewhere);
    try testing.expectEqual(Action.close, try press(&s, v.Key.escape));
    // Only sessions that cannot be chosen: Enter, Space and Ctrl+R do nothing.
    const stuck = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = 9 }, .{ .id = "held", .first = "held", .last_ms = 5, .busy = true } };
    var t2 = try init(testing.allocator, &stuck, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqual(State.current, t2.index.chosen().?.state);
    _ = try press(&t2, v.Key.down);
    try testing.expectEqual(Action.none, try press(&t2, v.Key.enter));
    _ = try press(&t2, v.Key.space);
    _ = try ctrl(&t2, 'r');
    try testing.expectEqual(Mode.list, t2.mode);
}

test "resume picker: typing filters by name, id or first message; Backspace and Ctrl+U widen it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try typeText(&s, "BILL");
    try testing.expectEqualStrings("named567", try ids(&s, a));
    try testing.expectEqualStrings("named567", s.index.chosen().?.id);
    _ = try press(&s, v.Key.backspace);
    _ = try ctrl(&s, 'u');
    try testing.expectEqualStrings("", s.query.text());
    try testing.expectEqual(7, s.index.visible.items.len);
    // By id, and by the first message of a named session.
    for ("fresh") |c| _ = try press(&s, c);
    try testing.expectEqualStrings("fresh999", try ids(&s, a));
    _ = try ctrl(&s, 'u');
    _ = try s.key(.{ .codepoint = 'x', .text = "split the" }, true);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    // No match: nothing to open; a pasted line break is not typed.
    _ = try press(&s, 'z');
    try testing.expectEqual(0, s.index.visible.items.len);
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    _ = try s.key(.{ .codepoint = 'x', .text = "a\nb" }, true);
    try testing.expectEqualStrings("split thez", s.query.text());
    // The selection stays on its session while the filter keeps it.
    // Esc clears the search first, then closes.
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqualStrings("", s.query.text());
    try testing.expectEqual(Action.close, try press(&s, v.Key.escape));
    _ = try press(&s, v.Key.end);
    _ = try press(&s, 'o');
    try testing.expectEqualStrings("0000old0", s.index.chosen().?.id);
}

test "resume picker: relative times, then the date; sizes" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("now", try ago(a, .en, noon - 59_000, noon));
    try testing.expectEqualStrings("now", try ago(a, .en, noon + 5_000, noon)); // a clock behind the journal
    try testing.expectEqualStrings("3m ago", try ago(a, .en, noon - 3 * std.time.ms_per_min - 1, noon));
    try testing.expectEqualStrings("59m ago", try ago(a, .en, noon - hour + 1, noon));
    try testing.expectEqualStrings("2h ago", try ago(a, .en, noon - 2 * hour, noon));
    try testing.expectEqualStrings("23h ago", try ago(a, .en, noon - 24 * hour + 1, noon));
    try testing.expectEqualStrings("Dec 14", try ago(a, .en, noon - 48 * hour, noon));
    try testing.expectEqualStrings("Jan 1", try ago(a, .en, 1_767_225_600_000, noon));
    try testing.expectEqualStrings("2025-12-14", try ago(a, .en, noon - 367 * std.time.ms_per_day, noon));
    try testing.expectEqualStrings("", try ago(a, .en, null, noon));
    try testing.expectEqualStrings("512B", try bytes(a, 512));
    try testing.expectEqualStrings("667.2KB", try bytes(a, 683_213));
    try testing.expectEqualStrings("21.4MB", try bytes(a, 22_439_526));
    try testing.expectEqualStrings("", try bytes(a, null));
}

test "resume picker: two-line entries, the title, the search and scope lines and key hints" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    const w = try testWindow(a, 120, 30);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings(kit.glyph.edge, w.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("  Resume session", try rowText(a, w, 1));
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " type to search", try rowText(a, w, 3));
    // The scope: this directory's name, from the current session's launch directory.
    try testing.expectEqualStrings("  This folder: billing · 7 sessions", try rowText(a, w, 2));
    try testing.expectEqual(pal.muted, w.readCell(4, 2).?.style.fg);
    // Entry rows: the title, then the facts, then a blank row.
    try testing.expectEqualStrings("    fix the flaky test second line", try rowText(a, w, 6));
    // Line 2: the time, the Git branch, then the size.
    try testing.expectEqualStrings("    now · topic · 512B · current", try rowText(a, w, 7));
    try testing.expectEqualStrings("", try rowText(a, w, 8));
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " write the README", try rowText(a, w, 9));
    try testing.expectEqualStrings("    10m ago · advisor · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqual(pal.focus, w.readCell(4, 9).?.style.fg);
    try testing.expectEqual(pal.muted, w.readCell(4, 10).?.style.fg);
    try testing.expectEqualStrings("    30m ago", try rowText(a, w, 13));
    try testing.expectEqualStrings("    review PR 12", try rowText(a, w, 15));
    try testing.expectEqualStrings("    2h ago · advisor · in use", try rowText(a, w, 16));
    try testing.expectEqual(pal.muted, w.readCell(4, 15).?.style.fg);
    try testing.expectEqualStrings("    4h ago · damaged", try rowText(a, w, 19));
    try testing.expectEqualStrings("    billing split", try rowText(a, w, 21));
    try testing.expectEqualStrings("    5h ago · 667.2KB · bg", try rowText(a, w, 22));
    try testing.expectEqualStrings("    Dec 13 · 20.4MB", try rowText(a, w, 25));
    try testing.expectEqualStrings("  ↑/↓ move · Space preview · Enter resume · Ctrl+R rename · Ctrl+B current branch · Ctrl+W all worktrees · Esc close", try rowText(a, w, 29));

    // At 80 columns the hints wrap at whole pairs.
    const narrow = try testWindow(a, 80, 30);
    try s.render(a, narrow, pal, "", null);
    try testing.expectEqualStrings("  ↑/↓ move · Space preview · Enter resume · Ctrl+R rename", try rowText(a, narrow, 28));
    try testing.expectEqualStrings("  Ctrl+B current branch · Ctrl+W all worktrees · Esc close", try rowText(a, narrow, 29));

    // A search shows on its line.
    _ = try s.key(.{ .codepoint = 'r', .text = "readme" }, true);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " readme", try rowText(a, w, 3));
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " write the README", try rowText(a, w, 6));
}

test "resume picker: a CJK title is cut on a whole character at 40, 80 and 120 columns" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const long = "訓練鬥地主模型，AI翻譯軟件固定API版，再把整個專案的測試全部跑一遍並且整理成報告給大家看看";
    const list = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon }, .{ .id = "cjk", .name = long, .first = "notes", .last_ms = noon - hour, .size = 1 << 20 } };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    for ([_]u16{ 40, 80, 120 }) |width| {
        // At 40 columns the key hints take five rows.
        const w = try testWindow(a, width, 20);
        try s.render(a, w, pal, "", null);
        const row = try rowText(a, w, 9);
        try testing.expect(mem.startsWith(u8, row, "  " ++ kit.glyph.select ++ " 訓練鬥地主模型"));
        // The title ends before the last column, on an ellipsis when cut, and no wide glyph is split.
        try testing.expect(theme.width(row) <= width - 1);
        try testing.expectEqual(width < 120, mem.endsWith(u8, row, kit.glyph.ellipsis));
        var x: u16 = 0;
        while (x < width) : (x += 1) {
            const cell = w.readCell(x, 9).?;
            if (cell.char.width == 2) try testing.expect(x + 1 < width - 1);
        }
        try testing.expectEqualStrings("    1h ago · 1.0MB", try rowText(a, w, 10));
    }
}

test "resume picker: a long list scrolls with the selection and keeps it in view" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "", null);
    // Rows 6 to 20 hold five entries of three rows.
    try testing.expectEqual(5, s.list.page);
    const selected = struct {
        fn row(al: A, win: v.Window, id: []const u8) !?u16 {
            for (0..win.height) |y| {
                const text = try rowText(al, win, @intCast(y));
                if (mem.startsWith(u8, text, "  " ++ kit.glyph.select ++ " task ") and mem.endsWith(u8, text, id[1..])) return @intCast(y);
            }
            return null;
        }
    };
    for ([_]u21{ v.Key.page_down, v.Key.page_down, v.Key.down, v.Key.end, v.Key.page_up, v.Key.home }) |c| {
        _ = try press(&s, c);
        try s.render(a, w, pal, "", null);
        const y = (try selected.row(a, w, s.index.chosen().?.id)) orelse return error.SelectionOffScreen;
        try testing.expect(y >= 6 and y < 21);
    }
    _ = try press(&s, v.Key.end);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("s29", s.index.chosen().?.id);
    try testing.expectEqual(25, s.list.top);
}

test "resume picker: Space previews the whole transcript in the main view's cells; Esc goes back, Enter resumes" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try typeText(&s, "bill");
    const act = try press(&s, v.Key.space);
    try testing.expectEqual(Mode.preview, s.mode);
    try testing.expectEqualStrings("named567", act.preview.id);
    try testing.expectEqualStrings("bill", s.query.text());
    const nodes = [_]m.EventNode{
        .{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .user_message = .{ .text = "split the billing module" } } },
        .{ .id = @fromBackingInt(@intCast(2)), .parent_id = @fromBackingInt(@intCast(1)), .kind = .{ .model_turn = .{ .assistant_text = "Done: invoices and payments are apart." } } },
        .{ .id = @fromBackingInt(@intCast(3)), .parent_id = @fromBackingInt(@intCast(2)), .kind = .{ .user_message = .{ .text = "now run the billing suite" } } },
        .{ .id = @fromBackingInt(@intCast(4)), .parent_id = @fromBackingInt(@intCast(3)), .kind = .{ .model_turn = .{ .assistant_text = "All 48 tests pass." } } },
    };
    const tv = try testing.allocator.create(View);
    tv.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    const refs = [_]*const m.EventNode{ &nodes[0], &nodes[1], &nodes[2], &nodes[3] };
    try projection.replay(tv, &refs);
    try s.showTranscript("", "named567", tv, 80, try s.previewFacts(a, s.index.chosen().?, &refs));
    const w = try testWindow(a, 80, 20);
    try s.render(a, w, pal, "", null);
    try testing.expect(tv.current(&tv.ui.transcript));
    try testing.expect(tv.ui.transcript.fold == .expanded and tv.ui.chat.laid_blocks == 0);
    _ = try press(&s, v.Key.home);
    try testing.expect(tv.ui.transcript.anchor == null and tv.ui.chat.anchor == null);
    const text = try screenText(a, w);
    try testing.expect(mem.find(u8, text, "split the billing module") != null);
    try testing.expect(mem.find(u8, text, "All 48 tests pass.") != null);
    try testing.expectEqualStrings(kit.glyph.rule, w.readCell(0, 17).?.char.grapheme);
    try testing.expectEqualStrings("  5h ago · 4 messages", try rowText(a, w, 18));
    try testing.expectEqualStrings("  ↑/↓ scroll · Enter resume · Esc back", try rowText(a, w, 19));
    // A refusal takes the hint row.
    try s.render(a, w, pal, "refused", null);
    try testing.expectEqualStrings("  refused", try rowText(a, w, 19));
    try s.render(a, try testWindow(a, 80, 6), pal, "", null);
    try testing.expect(tv.ui.transcript.selection.port.top > 0);
    _ = try press(&s, v.Key.home);
    try testing.expect(tv.ui.transcript.anchor != null and tv.ui.chat.anchor == null);
    // Typing does not reach the search; Esc returns to the list and drops the transcript.
    _ = try press(&s, 'x');
    try testing.expectEqualStrings("bill", s.query.text());
    _ = try press(&s, v.Key.up);
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqual(Mode.list, s.mode);
    try testing.expectEqual(null, s.shown);
    // A transcript read for a session no longer previewed is dropped.
    const late = try testing.allocator.create(View);
    late.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    try s.showTranscript("", "named567", late, 80, "");
    try testing.expectEqual(null, s.shown);
    _ = try press(&s, v.Key.space);
    try testing.expectEqualStrings("named567", (try press(&s, v.Key.enter)).open.id);
}

test "resume picker: Ctrl+R renames the selection in place; Enter saves a valid name, Esc cancels" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    // An unnamed session starts empty; Esc leaves it as it was.
    _ = try ctrl(&s, 'r');
    try testing.expectEqual(Mode.rename, s.mode);
    try testing.expectEqualStrings("", s.draft.text());
    try typeText(&s, "docs");
    try testing.expectEqualStrings("", s.query.text());
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqual(Mode.list, s.mode);
    try testing.expectEqualStrings("write the README", s.index.chosen().?.title());
    // A named one starts from its name; the editor takes line 1.
    try typeText(&s, "bill");
    _ = try ctrl(&s, 'r');
    try testing.expectEqualStrings("billing split", s.draft.text());
    for (0..6) |_| _ = try press(&s, v.Key.backspace);
    try typeText(&s, "v2");
    const w = try testWindow(a, 80, 20);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " billingv2", try rowText(a, w, 6));
    try testing.expectEqualStrings("  Enter save · Esc cancel", try rowText(a, w, 19));
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("named567", act.rename.pick.id);
    try testing.expectEqualStrings("billingv2", act.rename.name);
    try testing.expectEqual(Mode.list, s.mode);
    try s.renamed("named567", "", "billingv2");
    try testing.expectEqualStrings("billingv2", s.index.chosen().?.title());
    // A name the rule refuses stays in the editor with the rule in the footer.
    _ = try ctrl(&s, 'r');
    _ = try ctrl(&s, 'u');
    try typeText(&s, " padded");
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    try testing.expectEqual(Mode.rename, s.mode);
    try s.render(a, w, pal, "", null);
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 19), "  Invalid name: use 1 to 64 printable bytes"));
    // A session another Hanu took meanwhile: the app refuses and marks it.
    _ = try press(&s, v.Key.escape);
    try testing.expect(s.refuse("", "named567", .busy));
    try testing.expectEqual(State.busy, s.index.chosen().?.state);
}

test "resume picker: a name too long is refused whole and keeps its warning until edited down" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    _ = try ctrl(&s, 'r');
    try typeText(&s, "docs");
    const warned = struct {
        fn row(al: std.mem.Allocator, panel: *Sessions) !bool {
            const w = try testWindow(al, 80, 20);
            try panel.render(al, w, theme.palette(.main), "", null);
            return mem.startsWith(u8, try rowText(al, w, 19), "  Name is too long");
        }
    }.row;
    for (0..58) |_| _ = try s.key(.{ .codepoint = 'a', .text = "a" }, true);
    _ = try s.key(.{ .codepoint = '界', .text = "界" }, true);
    _ = try s.key(.{ .codepoint = 'z', .text = "z" }, true);
    try testing.expectEqualStrings("docs", s.draft.text());
    try testing.expect(try warned(a, &s));
    _ = try press(&s, v.Key.left);
    try testing.expect(try warned(a, &s));
    _ = try press(&s, v.Key.backspace);
    try testing.expect(!try warned(a, &s));
}

test "resume picker: Ctrl+A asks for every project; entries elsewhere show their directory, cut from the left" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    try testing.expectEqual(Action{ .scope = .{ .range = .projects } }, blk: {
        const one = sample();
        var s = try init(testing.allocator, &one, local);
        defer s.deinit();
        break :blk try ctrl(&s, 'a');
    });
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/home/zakk/code/Hanu", .last_ms = noon },
        .{ .id = "near", .first = "here too", .project = "aaaa", .launch = "/home/zakk/code/Hanu", .last_ms = noon - hour },
        .{ .id = "far", .first = "train the model", .project = "bbbb", .launch = "/home/zakk/work/a-very-long-project-directory-name/sub", .last_ms = noon - 2 * hour },
        .{ .id = "lost", .first = "no root", .project = "cccc", .last_ms = noon - 3 * hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .home = "/home/zakk", .all = true });
    defer s.deinit();
    try testing.expectEqual(State.current, s.index.entries[0].state);
    try testing.expectEqual(null, s.index.entries[1].elsewhere);
    try testing.expectEqualStrings("/home/zakk/work/a-very-long-project-directory-name/sub", s.index.entries[2].elsewhere.?);
    // Without a launch directory a session elsewhere cannot be resumed.
    try testing.expectEqual(State.damaged, s.index.entries[3].state);
    const w = try testWindow(a, 120, 20);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  Resume session", try rowText(a, w, 1));
    try testing.expectEqualStrings("  All projects · 4 sessions", try rowText(a, w, 2));
    try testing.expectEqualStrings("    1h ago · ~/code/Hanu", try rowText(a, w, 10));
    try testing.expectEqualStrings("    2h ago · ~/work/a-very-long-project-directory-name/sub", try rowText(a, w, 13));
    try testing.expect(mem.find(u8, try rowText(a, w, 18), "Ctrl+A this folder") != null);
    const narrow = try testWindow(a, 40, 20);
    try s.render(a, narrow, pal, "", null);
    const cut_row = try rowText(a, narrow, 13);
    try testing.expectEqualStrings("    2h ago · " ++ kit.glyph.ellipsis ++ "oject-directory-name/sub", cut_row);
    // It ends at the right margin.
    try testing.expectEqual(38, theme.width(cut_row));
    _ = try press(&s, v.Key.down);
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("far", act.open.id);
    try testing.expectEqualStrings("bbbb", act.open.project);
    try testing.expectEqualStrings("/home/zakk/work/a-very-long-project-directory-name/sub", act.open.elsewhere.?);
}

test "resume picker: an empty list, a search that matches nothing, and a tiny window" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var s = try init(testing.allocator, &.{}, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    for ([_]u21{ v.Key.down, v.Key.up, v.Key.page_down, v.Key.end, v.Key.backspace, v.Key.space }) |c| _ = try press(&s, c);
    _ = try ctrl(&s, 'r');
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    const w = try testWindow(a, 40, 14);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("    No sessions", try rowText(a, w, 6));
    const list = sample();
    var t2 = try init(testing.allocator, &list, local);
    defer t2.deinit();
    _ = try t2.key(.{ .codepoint = 'q', .text = "qqq" }, true);
    const wide = try testWindow(a, 80, 14);
    try t2.render(a, wide, pal, "", null);
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " qqq", try rowText(a, wide, 3));
    try testing.expectEqualStrings("", try rowText(a, wide, 4));
    try testing.expectEqualStrings("  No sessions match \"qqq\"", try rowText(a, wide, 5));
    try testing.expectEqualStrings("  Esc clear", try rowText(a, wide, 13));
    for ([_]u16{ 1, 2, 3, 5, 8 }) |rows| try t2.render(a, try testWindow(a, 20, rows), pal, "", null);
}

test "resume picker: a recheck marks only its own project's session when two share an id" {
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/w/a", .last_ms = noon },
        .{ .id = "dup", .first = "here", .project = "aaaa", .launch = "/w/a", .last_ms = noon - hour },
        .{ .id = "dup", .first = "there", .project = "bbbb", .launch = "/w/b", .last_ms = noon - 2 * hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer s.deinit();
    try testing.expect(s.refuse("bbbb", "dup", .busy));
    try testing.expectEqual(State.free, s.index.entries[1].state);
    try testing.expectEqual(State.busy, s.index.entries[2].state);
    try testing.expectEqualStrings("there", s.index.chosen().?.title());
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
}

test "resume picker: a renamed session the filter no longer matches leaves the list" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    // Pasted: a typed space would open the preview.
    _ = try s.key(.{ .codepoint = 'x', .text = "billing s" }, true);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    try s.renamed("named567", "", "ledger");
    try testing.expectEqualStrings("", try ids(&s, a));
    try testing.expectEqual(null, s.index.chosen());
}

test "resume picker: long launch directories cut in a narrow window each keep their own text" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/home/zakk/alpha-project-with-a-long-name/src", .last_ms = noon },
        .{ .id = "far", .first = "train", .project = "bbbb", .launch = "/srv/beta-service-with-another-long-name/api", .last_ms = noon - hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer s.deinit();
    const w = try testWindow(a, 40, 20);
    try s.render(a, w, pal, "", null);
    const one = try rowText(a, w, 7);
    const two = try rowText(a, w, 10);
    try testing.expect(mem.endsWith(u8, one, "long-name/src"));
    try testing.expect(mem.endsWith(u8, two, "long-name/api"));
}

test "resume picker: the wheel keeps the selection in view, the facts line, a missing journal cannot be chosen" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "", null);
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "", null);
    _ = try ctrl(&s, 'r');
    try s.render(a, w, pal, "", null);
    var editing = false;
    for (5..21) |y| editing = editing or mem.eql(u8, try rowText(a, w, @intCast(y)), "  " ++ kit.glyph.select ++ "");
    try testing.expect(editing);
    // The facts: time, state and directory.
    const long = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/w/a", .last_ms = noon },
        .{ .id = "x", .first = "x", .project = "aaaa", .launch = "/w/a", .busy = true, .last_ms = noon - hour },
    };
    var t2 = try init(testing.allocator, &long, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer t2.deinit();
    const narrow = try testWindow(a, 80, 16);
    try t2.render(a, narrow, pal, "", null);
    const facts = try rowText(a, narrow, 10);
    try testing.expectEqualStrings("    1h ago · in use · /w/a", facts);
    // No journal: listed, never selected.
    const gone = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon }, .{ .id = "nojournal", .first = "lost", .last_ms = 1, .issue = .damaged } };
    var t3 = try init(testing.allocator, &gone, .{ .current = "me", .now_ms = noon });
    defer t3.deinit();
    try testing.expectEqual(State.damaged, t3.index.entries[1].state);
    _ = try press(&t3, v.Key.down);
    try testing.expectEqual(State.damaged, t3.index.chosen().?.state);
    try testing.expectEqual(Action.none, try press(&t3, v.Key.enter));
}

test "resume picker: the wheel never moves a rename to another session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "", null);
    _ = try ctrl(&s, 'r');
    try typeText(&s, "kept");
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "", null);
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("s01", act.rename.pick.id);
    try testing.expectEqualStrings("kept", act.rename.name);
}

test "resume picker: the wheel can select an unavailable row but Enter cannot open it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    // Two free sessions on top, then only sessions another Hanu holds.
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour, .busy = i > 2 };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "", null);
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "", null);
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    try testing.expectEqual(State.busy, s.index.chosen().?.state);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  Cannot resume: session is running in another process", try rowText(a, w, 23));
}

test "resume picker: the scope line shows a clean directory name" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/home/zakk/bad\x1b[2Jname" }, .{ .id = "x", .first = "x", .last_ms = noon - hour } };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 16);
    try s.render(a, w, pal, "", null);
    try testing.expectEqual(null, mem.findScalar(u8, s.index.here_name, 0x1b));
    try testing.expectEqualStrings("  This folder: badname · 2 sessions", try rowText(a, w, 2));
}

test "resume picker: the preview ignores Ctrl+A and reads a transcript again for a new width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    _ = try press(&s, v.Key.space);
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Mode.preview, s.mode);
    const tv = try testing.allocator.create(View);
    tv.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    try s.showTranscript("", "plain222", tv, 80, "");
    try testing.expectEqual(null, s.restale());
    // Painted at another width: dropped, shown as loading and asked for once.
    const w = try testWindow(a, 100, 20);
    try s.render(a, w, pal, "", null);
    try testing.expectEqual(null, s.shown);
    try testing.expectEqualStrings("  Loading", try rowText(a, w, 1));
    try testing.expectEqualStrings("plain222", s.restale().?.id);
    try testing.expectEqual(null, s.restale());
}

test "resume picker: hide only unnamed, unbranched sessions without messages" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = [_]Session{
        .{ .id = "me", .last_ms = noon, .launch = "/home/zakk/code/billing" },
        .{ .id = "other", .first = "older work", .last_ms = noon - 1 },
        .{ .id = "blank", .last_ms = noon - 2 },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    try testing.expectEqualStrings("other", try ids(&s, a));
    try testing.expectEqualStrings("billing", s.index.here_name);
    var named = list;
    named[0].name = "kept";
    var t2 = try init(testing.allocator, &named, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqualStrings("me other", try ids(&t2, a));
}

/// One repository with two worktrees, newest first: in this one the current
/// session on `main`, another on `main`, one on `topic` and one without Git;
/// in the other worktree one on `main` and one on `topic`; and a session of
/// another repository on `main`.
fn repo() [7]Session {
    const common = "/r/app/.git";
    return .{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/r/app", .last_ms = noon, .size = 512, .git_branch = "main", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "mainA", .first = "main work", .project = "aaaa", .launch = "/r/app", .last_ms = noon - hour, .size = 2048, .git_branch = "main", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "topic1", .first = "topic work", .project = "aaaa", .launch = "/r/app", .last_ms = noon - 2 * hour, .size = 1024, .git_branch = "topic", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "wt1", .first = "fix in the worktree", .project = "bbbb", .launch = "/r/app-wt", .last_ms = noon - 3 * hour, .size = 1024, .git_branch = "main", .git_worktree = "/r/app-wt", .git_common_dir = common },
        .{ .id = "wt2", .first = "topic in the worktree", .project = "bbbb", .launch = "/r/app-wt", .last_ms = noon - 4 * hour, .size = 1024, .git_branch = "topic", .git_worktree = "/r/app-wt", .git_common_dir = common },
        .{ .id = "other", .first = "another repository", .project = "cccc", .launch = "/r/other", .last_ms = noon - 5 * hour, .size = 1024, .git_branch = "main", .git_worktree = "/r/other", .git_common_dir = "/r/other/.git" },
        .{ .id = "plain", .first = "before git init", .project = "aaaa", .launch = "/r/app", .last_ms = noon - 6 * hour, .size = 1024 },
    };
}

/// The footer offers exactly `ctrl_a` and `ctrl_w`, and not their other wording.
fn expectHints(a: A, w: v.Window, ctrl_a: []const u8, ctrl_w: []const u8) !void {
    const text = try screenText(a, w);
    for ([_][]const u8{ ctrl_a, ctrl_w }) |hint| try testing.expect(mem.find(u8, text, hint) != null);
    var other: u8 = 0;
    for ([_][]const u8{ "Ctrl+A this folder", "Ctrl+A all projects", "Ctrl+W this worktree", "Ctrl+W all worktrees" }) |hint| {
        if (mem.find(u8, text, hint) != null) other += 1;
    }
    try testing.expectEqual(2, other);
}

/// The list Ctrl+A or Ctrl+W asked for: every project, read again under `f`
/// with the search `q`, as the app does.
fn reread(list: []const Session, f: Filter, q: []const u8) !Sessions {
    var s = try init(testing.allocator, list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = f.range != .directory });
    errdefer s.deinit();
    // The values the key took on the list before, as `keep` hands them over.
    s.index.branch = s.index.known_branch;
    s.index.branch_name = s.index.known_branch;
    s.index.common_dir = s.index.known_common_dir;
    s.index.filter = f;
    try s.search(q);
    return s;
}

test "resume picker: Ctrl+B shows only the current branch and names it on the scope line" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var s = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer s.deinit();
    try testing.expectEqualStrings("me mainA topic1 plain", try ids(&s, a));
    _ = try press(&s, v.Key.down);
    try testing.expectEqualStrings("topic1", s.index.chosen().?.id);
    // A filter on the list itself: nothing to read again.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try testing.expectEqualStrings("mainA", s.index.chosen().?.id);
    const w = try testWindow(a, 160, 20);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  This folder: app · main · 2 sessions", try rowText(a, w, 2));
    try testing.expectEqualStrings("    1h ago · main · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqualStrings("  ↑/↓ move · Space preview · Enter resume · Ctrl+R rename · Ctrl+B all branches · Ctrl+W all worktrees · Esc close", try rowText(a, w, 19));

    // A search within the branch; no match reads as before.
    try typeText(&s, "topic");
    try testing.expectEqualStrings("", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  No sessions match \"topic\"", try rowText(a, w, 5));
    try testing.expectEqualStrings("  Esc clear", try rowText(a, w, 19));
    // Ctrl+B again shows every branch, keeping the search.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  This folder: app · 4 sessions", try rowText(a, w, 2));
}

test "resume picker: Ctrl+W shows this repository's worktrees, Ctrl+A every project; each key leaves the other's range; both combine with Ctrl+B and the search" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var here = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer here.deinit();
    // This directory's list cannot show other worktrees: Ctrl+W asks for every project.
    const act = try ctrl(&here, 'w');
    try testing.expectEqual(Action{ .scope = .{ .range = .worktrees } }, act);
    var s = try reread(&list, act.scope, "");
    defer s.deinit();
    try testing.expectEqualStrings("me mainA topic1 wt1 wt2 plain", try ids(&s, a));
    try testing.expectEqualStrings("/r/app-wt", s.index.entries[3].elsewhere.?);
    const w = try testWindow(a, 160, 30);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  All worktrees · 6 sessions · Ctrl+A all projects", try rowText(a, w, 2));
    // Every entry ends with its launch directory, as under Ctrl+A.
    try testing.expectEqualStrings("    1h ago · main · 2.0KB · /r/app", try rowText(a, w, 10));
    try testing.expectEqualStrings("    3h ago · main · 1.0KB · /r/app-wt", try rowText(a, w, 16));
    try testing.expect(mem.find(u8, try screenText(a, w), "Ctrl+W this worktree") != null);
    // Ctrl+B and Ctrl+A act on the list already read.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqualStrings("me mainA wt1 other", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  All projects · main · 4 sessions", try rowText(a, w, 2));
    try expectHints(a, w, "Ctrl+A this folder", "Ctrl+W all worktrees");
    // Ctrl+W from every project shows the worktrees, and the footer says so.
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqual(Range.worktrees, s.index.filter.range);
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  All worktrees · main · 3 sessions · Ctrl+A all projects", try rowText(a, w, 2));
    try expectHints(a, w, "Ctrl+A all projects", "Ctrl+W this worktree");
    // Ctrl+A twice: every project, then this directory, from the list already read.
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Range.directory, s.index.filter.range);
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try expectHints(a, w, "Ctrl+A all projects", "Ctrl+W all worktrees");
    try testing.expectEqualStrings("    1h ago · main · 2.0KB", try rowText(a, w, 10));
    // Ctrl+W on again reads nothing: the list already holds every project.
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try typeText(&s, "worktree");
    try testing.expectEqualStrings("wt1", try ids(&s, a));
    try testing.expectEqualStrings("wt1", s.index.chosen().?.id);
}

test "resume picker: Ctrl+B and Ctrl+W do nothing outside a repository or on a detached HEAD, and say why" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const bare = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/r/plain" }, .{ .id = "x", .first = "older", .last_ms = noon - hour, .git_branch = "main", .git_common_dir = "/r/x/.git" } };
    var s = try init(testing.allocator, &bare, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 16);
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqual(Filter{}, s.index.filter);
    try testing.expectEqualStrings("me x", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  No current branch: not a Git repository", try rowText(a, w, 15));
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqual(Filter{}, s.index.filter);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  No other worktrees: not a Git repository", try rowText(a, w, 15));
    // The next key clears the reason.
    _ = try press(&s, v.Key.down);
    try s.render(a, w, pal, "", null);
    try testing.expect(mem.find(u8, try screenText(a, w), "Ctrl+B current branch") != null);
    // A detached HEAD has no branch, but its repository has worktrees.
    const detached = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .git_worktree = "/r/app", .git_common_dir = "/r/app/.git" }, .{ .id = "x", .first = "older", .last_ms = noon - hour } };
    var t2 = try init(testing.allocator, &detached, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqual(Action.none, try ctrl(&t2, 'b'));
    try t2.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  No current branch: HEAD is detached", try rowText(a, w, 15));
    try testing.expectEqual(Action{ .scope = .{ .range = .worktrees } }, try ctrl(&t2, 'w'));
}

test "resume picker: line 2 shows a clean branch, and none without one; the footer wraps at narrow widths" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/r/app", .git_branch = "ma\x1b[2Jin", .git_common_dir = "/r/app/.git" },
        .{ .id = "x", .first = "on a branch", .last_ms = noon - hour, .size = 2048, .git_branch = "fe\x1b[31mat/\nx", .git_common_dir = "/r/app/.git" },
        .{ .id = "y", .first = "detached", .last_ms = noon - 2 * hour, .size = 2048, .git_common_dir = "/r/app/.git" },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 40, 24);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("    1h ago · feat/ x · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqualStrings("    2h ago · 2.0KB", try rowText(a, w, 13));
    // Matching uses the raw branch; the scope line shows the clean one.
    _ = try ctrl(&s, 'b');
    try testing.expectEqualStrings("me", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  This folder: app · main · 1 session", try rowText(a, w, 2));
    try testing.expectEqualStrings("  Ctrl+B all branches", try rowText(a, w, 22));
    try testing.expectEqualStrings("  Ctrl+W all worktrees · Esc close", try rowText(a, w, 23));

    for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= 40);
}

test "resume picker: a probe result changes nothing on screen; the next Ctrl+B uses it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var s = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer s.deinit();
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    // Renaming `mainA` when the probe finds `topic`: the rename stays on `mainA`.
    _ = try ctrl(&s, 'r');
    try typeText(&s, "kept");
    try s.index.live(s.arena.allocator(), "topic", "/r/app/.git");
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try testing.expectEqual(Mode.rename, s.mode);
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.enter)).rename.pick.id);
    // Previewing `mainA` when the probe finds a detached HEAD: Enter resumes `mainA`.
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.space)).preview.id);
    try s.index.live(s.arena.allocator(), "", "/r/app/.git");
    try testing.expectEqual(Mode.preview, s.mode);
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.enter)).open.id);
    _ = try press(&s, v.Key.escape);
    try testing.expect(s.index.filter.branch);
    const w = try testWindow(a, 160, 20);
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  This folder: app · main · 2 sessions", try rowText(a, w, 2));
    // Ctrl+B off, then on: the probe's values now apply.
    try s.index.live(s.arena.allocator(), "topic", "/r/app/.git");
    _ = try ctrl(&s, 'b');
    _ = try ctrl(&s, 'b');
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    try s.render(a, w, pal, "", null);
    try testing.expectEqualStrings("  This folder: app · topic · 1 session", try rowText(a, w, 2));
    try s.index.live(s.arena.allocator(), "", "/r/app/.git");
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    _ = try ctrl(&s, 'b');
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("No current branch: HEAD is detached", s.note);
}

test "resume picker: keep the count even when the directory does not fit" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = repo();
    var s = try reread(&list, .{ .range = .directory, .branch = true }, "");
    defer s.deinit();
    for ([_]u16{ 13, 12 }) |cols| {
        const w = try testWindow(a, cols, 24);
        try s.render(a, w, theme.palette(.main), "", null);
        try testing.expect(mem.startsWith(u8, try rowText(a, w, 2), "  2 sess"));
    }
}

test "resume picker: at 40 and 60 columns a long branch gives way first, then the directory; time, size and state stay whole" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const wide = "界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界";
    const common = "/r/app/.git";
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/r/a-very-long-directory-name-for-the-scope-line", .last_ms = noon, .git_branch = "main", .git_common_dir = common },
        .{ .id = "x", .first = "held", .project = "bbbb", .launch = "/r/a-long-worktree-directory-name", .last_ms = noon - hour, .size = 2048, .busy = true, .git_branch = wide, .git_common_dir = common },
    };
    var s = try reread(&list, .{ .range = .worktrees, .branch = false }, "");
    defer s.deinit();
    for ([_]u16{ 40, 60 }) |cols| {
        const w = try testWindow(a, cols, 24);
        try s.render(a, w, pal, "", null);
        const row = try rowText(a, w, 10);
        try testing.expect(mem.startsWith(u8, row, "    1h ago · 界"));
        try testing.expect(mem.find(u8, row, kit.glyph.ellipsis ++ " · 2.0KB · in use") != null);
        try testing.expect(theme.width(row) <= cols - 1);
        // At 60 the directory keeps its end; at 40 it goes, and the branch keeps the room.
        try testing.expectEqual(cols == 60, mem.endsWith(u8, row, "directory-name"));
        if (cols == 40) try testing.expect(mem.endsWith(u8, row, "in use"));
    }
    // The scope line: a long directory name gives way to the branch.
    _ = try ctrl(&s, 'b');
    for ([_]u16{ 40, 60 }) |cols| {
        const w = try testWindow(a, cols, 24);
        try s.render(a, w, pal, "", null);
        const row = try rowText(a, w, 2);
        try testing.expect(mem.find(u8, row, "1 session") != null);
        try testing.expect(theme.width(row) <= cols - 1);
    }
}

test "sessions scan propagates error.Canceled and rejects symlinked project directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const root = try tmp.dir.createDirPathOpen(testing.io, "sessions", .{ .open_options = .{ .iterate = true } });
    defer root.close(testing.io);
    const real_sess = try tmp.dir.createDirPathOpen(testing.io, "sessions/projA/sess1", .{});
    defer real_sess.close(testing.io);
    const outside_sess = try tmp.dir.createDirPathOpen(testing.io, "outside/ext1", .{});
    defer outside_sess.close(testing.io);
    var opts: rt.Options = .{
        .model = "local",
        .session_id = "ext1",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    var ext_rt = try rt.init(testing.allocator, testing.io, outside_sess, &env, "/", opts, false, .{});
    ext_rt.deinit();
    opts.session_id = "sess1";
    var real_rt = try rt.init(testing.allocator, testing.io, real_sess, &env, "/", opts, false, .{});
    _ = try real_rt.session.commit(try real_rt.session.begin(a, .human), &.{ .{ .user_message = .{ .text = "hi" } }, .{ .model_turn = .{} } }, 1);
    real_rt.deinit();
    const outside_abs = try tmp.dir.realPathFileAlloc(testing.io, "outside", a);
    try root.symLink(testing.io, outside_abs, "proj_link", .{ .is_directory = true });

    // Symlinked project directory under sessions root is rejected for direct load and skipped for all-projects scan.
    if (load(testing.allocator, testing.io, root, .{
        .current = "other",
        .now_ms = 0,
        .here = "proj_link",
        .all = false,
    })) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.NotDir or err == error.SymLinkLoop);
    var all = try load(testing.allocator, testing.io, root, .{
        .current = "other",
        .now_ms = 0,
        .here = "projA",
        .all = true,
    });
    defer all.deinit();
    try testing.expectEqual(@as(usize, 1), all.index.entries.len);
    try testing.expectEqualStrings("sess1", all.index.entries[0].id);

    // Cancellation during project or session dir open propagates error.Canceled instead of being swallowed.
    const CancelOpen = struct {
        var fail_on: usize = 0;
        var calls: usize = 0;
        var base_open: @FieldType(Io.VTable, "dirOpenDir") = undefined;

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            calls += 1;
            if (calls == fail_on) return error.Canceled;
            return base_open(userdata, dir, sub_path, options);
        }
    };
    const Noop = struct {
        pub fn visit(_: *@This(), _: Io, _: []const u8, _: []const u8, _: Io.Dir) !void {}
    };
    CancelOpen.base_open = testing.io.vtable.dirOpenDir;
    var vtable = testing.io.vtable.*;
    vtable.dirOpenDir = CancelOpen.openDir;
    var io = testing.io;
    io.vtable = &vtable;
    for ([_]usize{ 1, 2 }) |which| {
        CancelOpen.fail_on = which;
        CancelOpen.calls = 0;
        var noop: Noop = .{};
        try testing.expectError(error.Canceled, each(io, root, &noop));
        CancelOpen.calls = 0;
        try testing.expectError(error.Canceled, load(testing.allocator, io, root, .{
            .current = "other",
            .now_ms = 0,
            .here = "projA",
            .all = true,
        }));
    }
}

test "resume picker: CJK names and a filtered all-project list at 60 by 20" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = [_]Session{
        .{ .id = "local", .name = "地图编辑器", .project = "a", .launch = "/项目" },
        .{ .id = "other", .name = "渡輪時刻表", .project = "b", .launch = "/港口" },
        .{ .id = "blank", .project = "a" },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "a", .all = true });
    defer s.deinit();
    try s.search("渡輪");
    const w = try testWindow(a, 60, 20);
    try s.render(a, w, theme.palette(.main), "", null);
    try testing.expectEqualStrings("  All projects · 2 sessions", try rowText(a, w, 2));
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " 渡輪", try rowText(a, w, 3));
    const text = try screenText(a, w);
    for ([_][]const u8{ "❯ 渡輪時刻表", "/港口", "Ctrl+A this folder", "Esc clear" }) |part| try testing.expect(mem.find(u8, text, part) != null);
    try testing.expect(mem.find(u8, text, "地图编辑器") == null);
    try testing.expectEqualStrings("other", (try press(&s, v.Key.enter)).open.id);
}

/// The painted cell `offset` columns into the first `label` on screen.
fn cellOf(a: A, w: v.Window, label: []const u8, offset: u16) !Mouse {
    for (0..w.height) |y| {
        const line = try rowText(a, w, @intCast(y));
        const i = mem.find(u8, line, label) orelse continue;
        return .{ .row = @intCast(y), .col = theme.width(line[0..i]) + offset, .button = .left, .kind = .press };
    }
    std.debug.print("Missing painted label: {s}\n{s}", .{ label, try screenText(a, w) });
    return error.MissingControl;
}

fn paintTargets(s: *Sessions, hits: *Hit, a: A, w: v.Window) !void {
    w.clear();
    const map = hits.begin(w, 1);
    try s.render(a, w, theme.palette(.main), "", map);
    hits.publish();
}

/// Each label's first cell, and the last one, send `cp`.
fn expectKey(hits: *const Hit, a: A, w: v.Window, label: []const u8, cp: u21, ctrl_key: bool) !void {
    for ([_]u16{ 0, theme.width(label) - 1 }) |offset| {
        const e = hits.current().at(try cellOf(a, w, label, offset)) orelse {
            std.debug.print("No target on: {s}\n", .{label});
            return error.MissingTarget;
        };
        try testing.expectEqual(cp, e.cp);
        try testing.expectEqual(ctrl_key, e.ctrl);
    }
}

test "resume picker clicks: every target kind in each language at 60 and 120 columns" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = [_]Session{
        .{ .id = "me", .first = "目前的工作", .last_ms = noon },
        .{ .id = "first", .name = "訓練鬥地主模型並整理報告給大家看看", .last_ms = noon - hour },
        .{ .id = "second", .name = "翻譯軟體的測試", .last_ms = noon - 2 * hour },
        .{ .id = "other", .first = "別的專案", .project = "far", .launch = "/w/far", .last_ms = noon - 3 * hour },
    };
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }) |lang| {
        const words = &i18n.of(lang).sessions;
        for ([_][2]u16{ .{ 60, 30 }, .{ 120, 30 }, .{ 60, 20 } }) |size| {
            var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .lang = lang });
            defer s.deinit();
            s.index.others = true;
            const w = try testWindow(a, size[0], size[1]);
            var hits: Hit = .{};
            try paintTargets(&s, &hits, a, w);
            // Both lines of a row select it; only the selected row carries Enter.
            const title = try cellOf(a, w, "翻譯軟體的測試", 0);
            const picked = hits.current().at(title).?;
            try testing.expectEqual(0, picked.cp);
            var facts = title;
            facts.row += 1;
            facts.col = kit.item_x;
            try testing.expectEqual(picked.target, hits.current().at(facts).?.target);
            facts.row += 1;
            try testing.expect(hits.current().at(facts) == null);
            try testing.expectEqual(v.Key.enter, hits.current().at(try cellOf(a, w, "訓練", 0)).?.cp);
            try testing.expect(hits.current().at(try cellOf(a, w, words.search, 0)) == null);
            try testing.expect(hits.current().at(try cellOf(a, w, words.title, 0)) == null);

            try expectKey(&hits, a, w, words.all, 'a', true);
            try testing.expectEqual(v.Key.up, hits.current().at(try cellOf(a, w, words.move, 0)).?.cp);
            try testing.expectEqual(v.Key.down, hits.current().at(try cellOf(a, w, words.move, 2)).?.cp);
            try expectKey(&hits, a, w, words.preview, v.Key.space, false);
            try expectKey(&hits, a, w, words.open, v.Key.enter, false);
            try expectKey(&hits, a, w, words.rename, 'r', true);
            try expectKey(&hits, a, w, words.branch, 'b', true);
            try expectKey(&hits, a, w, words.trees, 'w', true);
            try expectKey(&hits, a, w, words.close, v.Key.escape, false);

            s.index.filter = .{ .range = .projects, .branch = false };
            try paintTargets(&s, &hits, a, w);
            try expectKey(&hits, a, w, words.here, 'a', true);
            try s.search("zzzz");
            try paintTargets(&s, &hits, a, w);
            try expectKey(&hits, a, w, words.clear, v.Key.escape, false);
            try s.search("");

            // Renaming: only its own two keys act.
            _ = try ctrl(&s, 'r');
            try testing.expectEqual(Mode.rename, s.mode);
            try paintTargets(&s, &hits, a, w);
            try expectKey(&hits, a, w, words.save, v.Key.enter, false);
            try expectKey(&hits, a, w, words.cancel, v.Key.escape, false);
            try testing.expectEqual(2, hits.current().len);

            s.mode = .preview;
            try paintTargets(&s, &hits, a, w);
            try testing.expectEqual(v.Key.up, hits.current().at(try cellOf(a, w, words.scroll, 0)).?.cp);
            try testing.expectEqual(v.Key.down, hits.current().at(try cellOf(a, w, words.scroll, 2)).?.cp);
            try expectKey(&hits, a, w, words.open, v.Key.enter, false);
            try expectKey(&hits, a, w, words.back, v.Key.escape, false);
            try testing.expect(hits.current().at(try cellOf(a, w, words.loading, 0)) == null);
        }
    }
}

test "resume picker clicks: a reload never turns a click onto another session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    const w = try testWindow(a, 80, 30);
    var hits: Hit = .{};
    try paintTargets(&s, &hits, a, w);

    var m_ = try cellOf(a, w, "working draft", 0);
    const other = hits.current().at(m_).?;
    try testing.expect(s.resolve(other));
    try testing.expectEqualStrings("fresh999", s.index.chosen().?.id);
    try paintTargets(&s, &hits, a, w);
    const selected = hits.current().at(m_).?;
    try testing.expectEqual(v.Key.enter, selected.cp);
    try testing.expect(s.resolve(selected));
    try testing.expectEqualStrings("fresh999", (try s.key(selected.key(), false)).open.id);

    // The list is read again between press and release: the row under the pointer changed.
    try testing.expect(hits.mouse(m_, 0) == .consume);
    var fewer = try init(testing.allocator, list[1..], local);
    defer fewer.deinit();
    try paintTargets(&fewer, &hits, a, w);
    m_.kind = .release;
    try testing.expect(hits.mouse(m_, 0) != .click);
    // A target painted for one session does nothing to a list without it.
    var none = try init(testing.allocator, &.{}, local);
    defer none.deinit();
    try testing.expect(!none.resolve(selected) and !none.resolve(other));
    _ = try press(&s, v.Key.down);
    try testing.expect(!s.resolve(selected));
}

test "resume picker clicks: after a wheel scroll the footer addresses the selection the frame shows" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var list: [8]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d}", .{i}), .first = try a.print("session {d}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    // The first row the wheel brings into view cannot be resumed: its footer is shorter.
    list[3].busy = true;
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 60, 20);
    var hits: Hit = .{};
    try paintTargets(&s, &hits, a, w);
    const words = &i18n.of(.en).sessions;
    for (0..6) |_| {
        s.scroll(1);
        try paintTargets(&s, &hits, a, w);
        const close = hits.current().at(try cellOf(a, w, words.close, 0)).?;
        try testing.expect(s.resolve(close));
        const free = s.index.chosen().?.state == .free;
        try testing.expectEqual(free, mem.find(u8, try screenText(a, w), words.open) != null);
        if (free) try testing.expect(s.resolve(hits.current().at(try cellOf(a, w, words.open, 0)).?));
    }
}
