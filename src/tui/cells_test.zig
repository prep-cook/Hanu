const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const i18n = @import("i18n.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const cells = @import("cells.zig");
const Bytes = std.ArrayList(u8);
const selectable = cells.selectable;
const Stop = cells.Stop;
const Block = cells.Block;
const Ctx = cells.Ctx;
const foldGroups = cells.Bash.foldGroups;
const counted = @import("turn_status.zig").counted;
const layout = cells.layout;
const rows = cells.rows;
const paint = cells.paint;

fn testWindow(a: A, cols: u16, rows_: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows_, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows_, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: Bytes = .empty;
    var x: u16 = 0;
    while (x < w.width) : (x += 1) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width) - 1;
    }
    return mem.trimEnd(u8, text.items, " ");
}

/// Paint every row of `b` into a fresh window and return the rows as text.
fn render(a: A, b: *Block, c: Ctx, width: u16) ![]const []const u8 {
    try layout(b, c, width, "");
    const n = try rows(b, c);
    const w = try testWindow(a, width, @intCast(n));
    for (0..n) |j| try paint(b, c, w, @intCast(j), j);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*line, j| line.* = try rowText(a, w, @intCast(j));
    return out;
}

fn testBash(a: A, cmd: []const u8, state: m.CallState, out_lines: usize) !Block {
    var b: Block = .{ .kind = .bash, .cmd = try a.dupe(u8, cmd), .state = state, .ms = 1200, .total = 0 };
    var text: Bytes = .empty;
    for (1..out_lines + 1) |i| try text.print(a, "row-{d}\n", .{i});
    try b.doc.replace(a, text.items);
    b.total = text.items.len;
    return b;
}

test "a finished call folds to five lines, archived output names its size, short and empty output stay whole" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    var b = try testBash(a, "zig build test", .ok, 30);
    const long = try render(a, &b, c, 60);
    try t.expectEqual(8, long.len);
    try t.expectEqualStrings("● Bash(zig build test)", long[0]);
    try t.expectEqualStrings("  ⎿  row-1", long[1]);
    try t.expectEqualStrings("     row-5", long[5]);
    try t.expectEqualStrings("     … +25 lines (Ctrl+O to expand)", long[6]);
    try t.expectEqualStrings("", long[7]);
    b.archive = try a.dupe(u8, "x.log");
    b.total = 90000;
    b.preview_cols = null;
    try t.expectEqualStrings("     … +25 lines · 87.9 KiB (Ctrl+O to expand)", (try render(a, &b, c, 60))[6]);
    try b.doc.replace(a, "short\n");
    try t.expectEqualStrings("     … 87.9 KiB (Ctrl+O to expand)", (try render(a, &b, c, 60))[2]);
    b.archive = null;
    var short = try testBash(a, "ls", .ok, 3);
    const whole = try render(a, &short, c, 60);
    try t.expectEqual(5, whole.len);
    try t.expectEqualStrings("     row-3", whole[3]);
    var empty = try testBash(a, "true", .ok, 0);
    empty.ms = 230;
    try t.expectEqualStrings("  ⎿  (no output) · 0.2s", (try render(a, &empty, c, 60))[1]);
    // The Ctrl+O view never folds.
    const all = try render(a, &b, .{ .gpa = a, .a = a, .pal = c.pal, .fold = .expanded }, 60);
    try t.expectEqual(3, all.len);
    var full = try testBash(a, "zig build test", .ok, 30);
    try t.expectEqual(32, (try render(a, &full, .{ .gpa = a, .a = a, .pal = c.pal, .fold = .expanded }, 60)).len);
}

test "failures keep the last six lines in red under the exit code; hard outcomes keep four" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var b = try testBash(a, "zig build test", .failed, 44);
    b.code = 1;
    const rows_ = try render(a, &b, c, 60);
    try t.expectEqual(10, rows_.len);
    try t.expectEqualStrings("● Bash(zig build test) (Ctrl+P logs)", rows_[0]);
    try t.expectEqualStrings("  ⎿  exit 1", rows_[1]);
    try t.expectEqualStrings("     … +38 earlier lines (Ctrl+O to expand)", rows_[2]);
    try t.expectEqualStrings("     row-39", rows_[3]);
    try t.expectEqualStrings("     row-44", rows_[8]);
    const w = try testWindow(a, 60, 10);
    for (0..10) |j| try paint(&b, c, w, @intCast(j), j);
    try t.expectEqual(pal.@"error", w.readCell(0, 0).?.style.fg);
    try t.expect(w.readCell(5, 1).?.style.bold and std.meta.eql(pal.@"error", w.readCell(5, 1).?.style.fg));
    try t.expectEqual(pal.@"error", w.readCell(5, 3).?.style.fg);
    try t.expectEqual(pal.muted, w.readCell(5, 2).?.style.fg);
    const cases = [_]struct { m.CallState, ?u8, bool, []const u8 }{
        .{ .timed_out, null, false, "timed out after 30s" },
        .{ .failed, null, false, "no exit code" },
        .{ .unknown, null, false, "outcome unknown" },
        .{ .ok, 0, true, "output incomplete" },
        .{ .failed, 2, true, "exit 2 · output incomplete" },
    };
    for (cases) |case| {
        var hard = try testBash(a, "make", case[0], 10);
        hard.code = case[1];
        hard.log_incomplete = case[2];
        hard.timeout = 30;
        const lines_ = try render(a, &hard, c, 60);
        try t.expectEqual(1 + 1 + 1 + 4 + 1, lines_.len);
        try t.expectEqualStrings(case[3], lines_[1]["  ⎿  ".len..]);
        try t.expectEqualStrings("     … +6 earlier lines (Ctrl+O to expand)", lines_[2]);
        try t.expectEqualStrings("     row-7", lines_[3]);
    }
}

test "a cancelled call is muted with three lines; running hides output; queued and not started" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var cancelled = try testBash(a, "sleep 9", .cancelled, 5);
    const stopped = try render(a, &cancelled, c, 80);
    try t.expectEqualStrings("  ⎿  Cancelled while running; partial side effects possible · 1.2s", stopped[1]);
    try t.expectEqualStrings("     … +2 earlier lines (Ctrl+O to expand)", stopped[2]);
    try t.expectEqualStrings("     row-5", stopped[5]);
    try t.expectEqual(7, stopped.len);
    var running = try testBash(a, "make e2e", .running, 10);
    const live = try render(a, &running, c, 60);
    try t.expectEqual(2, live.len);
    try t.expectEqualStrings("● Bash(make e2e)", live[0]);
    try t.expectEqualStrings("", live[1]);
    var queued = try testBash(a, "next step", .queued, 0);
    const wait = try render(a, &queued, c, 60);
    try t.expectEqual(1, wait.len);
    try t.expectEqualStrings("○ Bash(next step)", wait[0]);
    var skipped = try testBash(a, "never", .not_started, 0);
    const never = try render(a, &skipped, c, 60);
    try t.expectEqualStrings("○ Bash(never)", never[0]);
    try t.expectEqualStrings("  ⎿  not started", never[1]);
    // A closed single call looks the same before and after publication.
    var done = try testBash(a, "ls", .ok, 3);
    done.ms = 1234;
    const lc: Ctx = .{ .gpa = a, .a = a, .pal = pal, .fold = .live };
    const one = try render(a, &done, lc, 60);
    try t.expectEqualDeep(try render(a, &done, c, 60), one);
}

test "the command is cut to one line and the elbow keeps wide and combining glyphs whole at the edge" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    var multi = try testBash(a, "echo one\necho two", .ok, 1);
    try t.expectEqualStrings("● Bash(echo one…) (Ctrl+O to expand)", (try render(a, &multi, c, 40))[0]);
    var long = try testBash(a, "printf '%s\\n' alpha beta gamma delta epsilon zeta eta theta", .ok, 1);
    const head = (try render(a, &long, c, 30))[0];
    try t.expectEqual(30, theme.width(head));
    try t.expect(mem.endsWith(u8, head, "…)"));
    const cmd = (try selectable(&long, c, 30, 0)).?;
    try t.expect(cmd.x == 7 and mem.endsWith(u8, cmd.text, "…") and theme.width(cmd.text) == 22);
    for ([_][]const u8{ "界", "👍🏽", "é" }) |glyph| {
        var b: Block = .{ .kind = .bash, .cmd = try a.dupe(u8, "cat"), .state = .ok };
        // Output starts at column 5: the first glyph ends exactly at the right edge,
        // the second, one column later, moves whole to the next row.
        const fill = 40 - 5 - theme.width(glyph);
        try b.doc.replace(a, try a.print("{s}{s}\n{s}{s}\n", .{ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"[0..fill], glyph, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"[0 .. fill + 1], glyph }));
        try layout(&b, c, 40, "");
        const n = try rows(&b, c);
        try t.expectEqual(5, n);
        const w = try testWindow(a, 40, @intCast(n));
        for (0..n) |j| try paint(&b, c, w, @intCast(j), j);
        try t.expectEqualStrings(glyph, w.readCell(40 - theme.width(glyph), 1).?.char.grapheme);
        try t.expectEqualStrings(glyph, w.readCell(5, 3).?.char.grapheme);
    }
}

test "a command the user typed stands alone, shows its last lines live, and says when it asked for a password" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main), .fold = .live };
    const words = &i18n.of(.en).shell;
    var b = try testBash(a, "gh auth login --web", .running, 9);
    b.typed = .unsent;
    const live = try render(a, &b, c, 60);
    try t.expectEqualStrings("● ! gh auth login --web", live[0]);
    try t.expectEqualStrings("  ⎿  row-5", live[1]);
    try t.expectEqualStrings("     row-9", live[5]);
    try t.expectEqual(7, live.len);
    const w = try testWindow(a, 60, 1);
    try paint(&b, c, w, 0, 0);
    try t.expectEqualDeep(c.pal.warning, w.readCell(2, 0).?.style.fg);
    b.state = .ok;
    try t.expectEqual(null, mem.find(u8, try mem.join(a, "\n", try render(a, &b, c, 60)), words.password));
    b.state = .failed;
    b.code = 1;
    try t.expectEqual(null, mem.find(u8, try mem.join(a, "\n", try render(a, &b, c, 60)), words.password));
    // Only the rows on screen count: a password line, then the same one folded away.
    for ([_][]const u8{ "sudo: a Password is required\n", "sudo: a Password is required\n" ++ "x\nx\nx\nx\nx\nx\n", "pretty terminal\n" }, [_]bool{ true, false, false }) |text, shown| {
        var asked = try testBash(a, "sudo true", .failed, 0);
        asked.typed = .unsent;
        asked.code = 1;
        try asked.doc.replace(a, text);
        const cell = try render(a, &asked, c, 60);
        try t.expectEqual(shown, mem.eql(u8, words.password, mem.trimStart(u8, cell[cell.len - 2], " ")));
    }
    // Never folded into a group with the model's calls.
    var list = [_]Block{ try testBash(a, "one", .ok, 1), try testBash(a, "two", .ok, 1), b, try testBash(a, "three", .ok, 1), try testBash(a, "four", .ok, 1) };
    foldGroups(&list, false, .committed);
    try t.expect(list[2].group.role == .none);
    for ([_]usize{ 0, 3 }) |i| try t.expectEqual(2, list[i].group.calls);
}

test "a described call shows its description, then `$ cmd` cut at three lines, then the output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var b = try testBash(a, "cd src\nls\nwc -l *.zig\nsort -n\nhead", .ok, 2);
    b.description = try a.dupe(u8, "Count the lines of each source file");
    const cell = try render(a, &b, c, 60);
    const want = [_][]const u8{ "● Count the lines of each source file (Ctrl+O to expand)", "  ⎿  $ cd src", "       ls", "       wc -l *.zig…", "     row-1", "     row-2", "" };
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    try t.expectEqualStrings("Count the lines of each source file", (try selectable(&b, c, 60, 0)).?.text);
    try t.expectEqualStrings("ls", (try selectable(&b, c, 60, 2)).?.text);
    // The Ctrl+O view shows the whole command, then the whole output.
    const all = try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded }, 60);
    try t.expectEqual(1 + 5 + 2 + 1, all.len);
    try t.expectEqualStrings("       head", all[5]);
    try t.expectEqualStrings("     row-1", all[6]);
    // A long line wraps; three rows and `…` show, the rest in Ctrl+O.
    var long = try testBash(a, "printf '%s\\n' alpha beta gamma delta epsilon zeta eta theta iota kappa", .ok, 0);
    long.description = try a.dupe(u8, "Print the Greek letters");
    const wrapped = try render(a, &long, c, 30);
    try t.expectEqual(1 + 3 + 1 + 1, wrapped.len);
    try t.expect(mem.endsWith(u8, wrapped[3], kit.glyph.ellipsis) and theme.width(wrapped[3]) <= 30);
    try t.expectEqualStrings("     (no output) · 1.2s", wrapped[4]);
    try t.expect((try render(a, &long, .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded }, 30)).len > wrapped.len);
    // A failure keeps its label and tail under the command.
    var fail = try testBash(a, "zig build test", .failed, 8);
    fail.code = 1;
    fail.description = try a.dupe(u8, "Run the tests");
    const failed = try render(a, &fail, c, 60);
    for ([_][]const u8{ "● Run the tests (Ctrl+P logs)", "  ⎿  $ zig build test", "     exit 1", "     … +2 earlier lines (Ctrl+O to expand)", "     row-3" }, failed[0..5]) |line, got| try t.expectEqualStrings(line, got);
    // Closed calls keep their description and body. Queued calls take one row.
    b.preview_cols = null;
    try t.expectEqualDeep(cell, try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .fold = .live }, 60));
    var queued = try testBash(a, "make", .queued, 0);
    queued.description = try a.dupe(u8, "Build");
    try t.expectEqualStrings("○ Build", (try render(a, &queued, c, 60))[0]);
    // No description, or an empty one, keeps `Bash(cmd)`.
    var plain = try testBash(a, "ls", .ok, 1);
    try t.expectEqualStrings("● Bash(ls)", (try render(a, &plain, c, 60))[0]);
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &plain, c, 60))[1]);
}

/// Calls in a row with no text between them, each with eight lines of output.
fn testRun(a: A, states: []const struct { m.CallState, ?u8 }) ![]Block {
    const blocks = try a.alloc(Block, states.len);
    for (blocks, states, 0..) |*b, s, i| {
        b.* = try testBash(a, try a.print("step {d}", .{i + 1}), s[0], 8);
        b.code = s[1];
        b.timeout = 30;
    }
    return blocks;
}

test "a group counts failed calls: a non-zero exit, no exit code, a timeout and an unknown outcome; not a cancel" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 1 }, .{ .failed, null }, .{ .timed_out, null }, .{ .unknown, null }, .{ .cancelled, null }, .{ .ok, 0 } });
    foldGroups(blocks, false, .committed);
    try t.expectEqual(7, blocks[0].group.calls);
    try t.expectEqual(4, blocks[0].group.failed);
    try t.expect(!blocks[0].group.open and blocks[6].group.last and blocks[6].sealed);
    var c: Ctx = .{ .blocks = blocks, .gpa = a, .a = a, .pal = theme.palette(.main) };
    try t.expectEqualStrings("● Ran 7 shell commands · 4 failed (Ctrl+O to expand)", (try render(a, &blocks[0], c, 60))[0]);
    // Each failure, and the cancel, keeps its tail under a label naming the call.
    const labels = [_]?[]const u8{ null, "$ step 2 · exit 1 (Ctrl+P logs)", "$ step 3 · no exit code (Ctrl+P logs)", "$ step 4 · timed out after 30s (Ctrl+P logs)", "$ step 5 · outcome unknown (Ctrl+P logs)", "$ step 6 · Cancelled while running; partial side effects possible · 1.2s", null };
    for (blocks, labels) |*b, label| {
        const cell = try render(a, b, c, 80);
        const first = if (b.group.role == .head) cell[1..] else cell;
        if (label) |text| try t.expectEqualStrings(text, first[0]["  ⎿  ".len..]) else try t.expect(first.len == @intFromBool(b.group.last) and (first.len == 0 or first[0].len == 0));
    }
    // A clean group is green with no count.
    const clean = try testRun(a, &.{ .{ .ok, 0 }, .{ .ok, 0 } });
    foldGroups(clean, false, .committed);
    c.blocks = clean;
    const lines = try render(a, &clean[0], c, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (Ctrl+O to expand)", lines[0]);
    try t.expectEqual(1, lines.len);
    try t.expectEqual(1, (try render(a, &clean[1], c, 60)).len);
}

test "a group with a cancelled call or an incomplete log is not green; a receipt names its command" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    for ([_]m.CallState{ .ok, .cancelled, .ok }, [_]bool{ false, false, true }, [_]kit.Status{ .done, .cancelled, .failed }) |state, incomplete, want| {
        const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ state, 0 } });
        blocks[1].log_incomplete = incomplete;
        foldGroups(blocks, false, .committed);
        const w = try testWindow(a, 60, 1);
        const c: Ctx = .{ .blocks = blocks, .gpa = a, .a = a, .pal = pal };
        try layout(&blocks[0], c, 60, "");
        try paint(&blocks[0], c, w, 0, 0);
        const dot = w.readCell(0, 0).?;
        try t.expectEqualStrings(kit.mark(pal, want).glyph, dot.char.grapheme);
        try t.expectEqual(kit.mark(pal, want).color, dot.style.fg);
    }
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .handed_to_background, null } });
    foldGroups(blocks, false, .committed);
    const receipt = try render(a, &blocks[1], .{ .blocks = blocks, .gpa = a, .a = a, .pal = pal }, 60);
    try t.expectEqualStrings("  ⎿  $ step 2", receipt[0]);
}

test "reopening the Ctrl+O view keeps every call its own cell; one call folds only while open" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 1 } });
    foldGroups(blocks, false, .expanded);
    for (blocks) |*b| try t.expect(b.group.role == .none);
    foldGroups(blocks, false, .committed);
    try t.expect(blocks[0].group.role == .head);
    foldGroups(blocks, false, .expanded);
    for (blocks) |*b| try t.expect(b.group.role == .none);
    const one = try testRun(a, &.{.{ .failed, 1 }});
    foldGroups(one, true, .committed);
    try t.expect(one[0].group.role == .head and one[0].group.open);
    foldGroups(one, false, .committed);
    try t.expect(one[0].group.role == .none);
}

test "a stop-task cell names the task and what became of it, cut to fit at 60 and 120 columns in every language" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var b: Block = .{ .kind = .stop, .cmd = "sleep 600" };
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    for ([_]Stop{ .stopped, .cancel_failed, .already_finished }, [_][]const u8{ "stopped", "cancel failed", "already finished" }) |outcome, word| {
        b.stop = outcome;
        const cell = try render(a, &b, c, 60);
        try t.expectEqual(3, cell.len);
        try t.expectEqualStrings("● Stop task", cell[0]);
        try t.expectEqualStrings(try a.print("  ⎿  sleep 600 · {s}", .{word}), cell[1]);
    }
    b.stop = .cancel_failed;
    const w = try testWindow(a, 60, 3);
    for (0..3) |j| try paint(&b, c, w, @intCast(j), j);
    try t.expectEqual(pal.@"error", w.readCell(0, 0).?.style.fg);
    b.cmd = "while true; do printf 'a very long background command that will not fit\\n'; sleep 5; done";
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| {
        const text = i18n.of(lang).activity;
        const cell = try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .lang = lang }, cols);
        try t.expectEqualStrings(try a.print("● {s}", .{text.stop_task}), cell[0]);
        try t.expect(theme.width(cell[1]) <= cols and mem.endsWith(u8, cell[1], text.cancel_failed));
    };
}

test "the group line fits 60 and 120 columns in every language" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| for ([_]bool{ false, true }) |open| {
        const text = i18n.of(lang).activity;
        const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 2 }, .{ if (open) .running else .ok, 0 } });
        foldGroups(blocks, open, .live);
        const c: Ctx = .{ .blocks = blocks, .gpa = a, .a = a, .pal = theme.palette(.main), .lang = lang, .fold = .live };
        const line = (try render(a, &blocks[0], c, cols))[0];
        const words = try counted(a, if (open) text.running_many else text.ran_many, 3);
        try t.expect(mem.startsWith(u8, line, "● "));
        try t.expect(mem.find(u8, line, words) != null and mem.find(u8, line, try counted(a, text.failed, 1)) != null);
        try t.expect(theme.width(line) <= cols);
        const logs = i18n.of(lang).viewer.logs;
        try t.expect(mem.find(u8, line, logs) == null);
        try t.expect(mem.find(u8, (try render(a, &blocks[1], c, cols))[0], logs) != null);
        try t.expect(mem.find(u8, line, try a.print(" ({s})", .{text.expand})) != null);
    };
}

test "localized activity keeps the failure count ahead of the expansion hint on narrow screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .ok, 0 }, .{ .failed, 2 } });
    blocks[0].cmd = "cat src/main.zig";
    blocks[1].cmd = "gh pr create";
    try blocks[1].doc.append(a, "https://github.com/org/repo/pull/60\n");
    blocks[2].cmd = "pytest";
    foldGroups(blocks, false, .committed);
    for ([_]struct { m.Language, []const u8 }{
        .{ .en, "● Created PR #60, read 1 file, ran tests · 1 failed" },
        .{ .@"zh-TW", "● 建立了 PR #60，讀取了 1 個檔案，執行了測試 · 1 個失敗" },
        .{ .@"zh-CN", "● 创建了 PR #60，读取了 1 个文件，执行了测试 · 1 条失败" },
    }) |case| {
        const c: Ctx = .{ .blocks = blocks, .gpa = a, .a = a, .pal = theme.palette(.main), .lang = case[0] };
        const text = i18n.of(c.lang).activity;
        const wide = (try render(a, &blocks[0], c, 120))[0];
        try t.expectEqualStrings(try a.print("{s} ({s})", .{ case[1], text.expand }), wide);
        try t.expectEqualStrings(case[1], (try render(a, &blocks[0], c, 60))[0]);
        const narrow = (try render(a, &blocks[0], c, 36))[0];
        try t.expect(theme.width(narrow) <= 36);
        try t.expect(mem.endsWith(u8, narrow, try a.print("… · {s}", .{try counted(a, text.failed, 1)})));
    }
}

test "the Ctrl+O view shows the literal command under a title that cuts or rewrites it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const expanded: Ctx = .{ .gpa = a, .a = a, .pal = pal, .home = "/home/me", .fold = .expanded };
    var b = try testBash(a, "sed -n '1,9p' /home/me/repository/x", .ok, 2);
    b.base = "/home/me/repo";
    const want = [_][]const u8{ "● Bash(read '1,9p' ~/repository/x)", "  ⎿  $ sed -n '1,9p' /home/me/repository/x", "     row-1", "     row-2", "" };
    const cell = try render(a, &b, expanded, 60);
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    // Outside the viewer the title alone stands for the command.
    b.preview_cols = null;
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .home = "/home/me" }, 60))[1]);
    // A command the title shows whole gets no second row.
    var plain = try testBash(a, "ls", .ok, 1);
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &plain, expanded, 60))[1]);
}

test "the Ctrl+O view shows archive size without repeating the footer shortcut" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const expanded: Ctx = .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded };
    var b = try testBash(a, "ls", .ok, 1);
    b.archive = try a.dupe(u8, "artifacts/1.log");
    b.total = 2048;
    const want = [_][]const u8{ "● Bash(ls)", "  ⎿  row-1", "     … full log · 2.0 KiB", "" };
    const cell = try render(a, &b, expanded, 60);
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    // A failure keeps its label first.
    var failed = try testBash(a, "ls", .failed, 1);
    failed.code = 2;
    failed.archive = try a.dupe(u8, "artifacts/2.log");
    failed.total = 2048;
    const fail = try render(a, &failed, expanded, 60);
    try t.expectEqualStrings("  ⎿  exit 2", fail[1]);
    try t.expectEqualStrings("     … full log · 2.0 KiB", fail[3]);
}

test "chat cell actions never leak to Progress or lose part of a key" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    var b = try testBash(a, "make", .failed, 30);
    for ([_]u16{ 60, 120 }) |width| {
        c.surface = .chat;
        const chat = try mem.join(a, "\n", try render(a, &b, c, width));
        try t.expect(mem.find(u8, chat, "Ctrl+P logs") != null and mem.find(u8, chat, "Ctrl+O to expand") != null);
        c.surface = .progress;
        try t.expect(mem.find(u8, try mem.join(a, "\n", try render(a, &b, c, width)), "Ctrl+") == null);
    }
    c.surface = .chat;
    for (12..60) |cols| for (try render(a, &b, c, @intCast(cols))) |line| {
        if (mem.find(u8, line, " (C")) |_| try t.expect(mem.endsWith(u8, line, "(Ctrl+O to expand)") or mem.endsWith(u8, line, "(Ctrl+P logs)"));
    };
}

test "every chat cell kind uses the Chinese interface without translating data" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| for ([_]u16{ 60, 120 }) |width| {
        var c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main), .lang = lang };
        var text: Bytes = .empty;
        for (std.enums.values(cells.Kind)) |kind| {
            var b: Block = .{ .kind = kind, .cmd = "printf ORIGINAL" };
            try b.doc.replace(a, "ORIGINAL");
            for (try render(a, &b, c, width)) |row| try text.appendSlice(a, row);
        }
        var files: Block = .{ .kind = .summary, .files = try cells.Files.copy(a, .{ .head = @fromBackingInt(1), .truncated = true, .files = &(@as([6]m.TurnFiles.File, @splat(.{ .path = "ORIGINAL.txt", .status = .M, .reason = "binary" }))) }) };
        for (try render(a, &files, c, width)) |row| try text.appendSlice(a, row);
        try t.expect(mem.find(u8, text.items, "ORIGINAL.txt") != null);
        try t.expect(mem.find(u8, text.items, i18n.of(lang).activity.expand) != null);
        for (std.enums.values(m.CallState)) |state| {
            var b = try testBash(a, "make ORIGINAL", state, 30);
            b.archive = "log";
            for ([_]cells.Fold{ .committed, .expanded }) |fold| {
                c.fold = fold;
                for (try render(a, &b, c, width)) |row| try text.appendSlice(a, row);
            }
        }
        try t.expect(mem.find(u8, text.items, "make ORIGINAL") != null);
        for ([_][]const u8{ "Thought", " to expand", " for logs", "earlier", "lines", "full log", "no output", "not started", "no exit", "timed out", "cancelled", "partial output", "outcome unknown", "effort", " file", "File list truncated", "unavailable", "binary" }) |en| try t.expect(mem.find(u8, text.items, en) == null);
    };
}

test "an exported path is code with a click on each of its rows; the word before it is not" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var paths: @import("hit.zig").Map = .{ .width = 30, .height = 24 };
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal, .lang = .@"zh-TW", .paths = &paths };
    var b: Block = .{ .kind = .exported, .serial = 7 };
    b.doc.mode = .prose;
    try b.doc.append(a, "已匯出 ./hanu-billing-20261224-1820.md");
    try layout(&b, c, 30, "");
    const n: u16 = @intCast(try rows(&b, c));
    try t.expect(n > 1);
    const w = try testWindow(a, 30, n);
    var shown: Bytes = .empty;
    for (0..n) |y| {
        try paint(&b, c, w, @intCast(y), y);
        for (2..30) |x| {
            const cell = w.readCell(@intCast(x), @intCast(y)).?;
            const target = for (paths.entries[0..paths.len]) |e| {
                if (e.row == y and x >= e.left and x < e.right) break e.target;
            } else null;
            if (target) |hit| {
                try t.expectEqual(7, hit.id);
                try t.expectEqualStrings("./hanu-billing-20261224-1820.md", b.doc.text.items[hit.arg..][0..hit.call]);
                try t.expectEqual(pal.code, cell.style.fg);
                try t.expectEqual(.single, cell.style.ul_style);
                try shown.appendSlice(a, cell.char.grapheme);
            } else try t.expect(!std.meta.eql(pal.code, cell.style.fg));
        }
    }
    try t.expectEqualStrings("./hanu-billing-20261224-1820.md", shown.items);
    try t.expectEqualStrings("●", w.readCell(0, 0).?.char.grapheme);
    try t.expectEqual(pal.success, w.readCell(0, 0).?.style.fg);
}
