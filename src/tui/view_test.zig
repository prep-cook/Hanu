const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Editor = @import("editor.zig").Editor;
const cells = @import("cells.zig");
const Block = cells.Block;
const Kind = cells.Kind;
const A = std.mem.Allocator;
const mem = std.mem;
const View = @import("view.zig");
const Bytes = std.ArrayList(u8);
const put = View.put;
const DockTasks = View.DockTasks;
const frame_ms = View.frame_ms;
const Dock = @import("dock.zig");
const projection = @import("projection.zig");
const transcript = @import("transcript.zig");
const task_view = @import("tasks_view.zig");
const chrome = @import("chrome.zig");

fn visibleBlock(s: *View, k: Kind) ?*Block {
    var i = transcript.visibleEnd(s, &s.ui.chat);
    while (i != 0) {
        i -= 1;
        if (s.blocks.items[i].kind == k) {
            return &s.blocks.items[i];
        }
    }
    return null;
}

fn testFiles(ptr: *anyopaque, value: m.TurnFiles) void {
    const view: *View = @ptrCast(@alignCast(ptr));
    projection.receiveFiles(view, value);
}

test "a single Bash call hides output until done, then shows five lines and a fold row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer view.deinit();
    var lines: Bytes = .empty;
    for (1..31) |i| try lines.print(a, "row-{d}\n", .{i});
    try projection.update(&view, .{ .tool_call = .{ .call_id = "k", .args = .{ .command = "test" } } });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "j", .args = .{ .command = "true" } } });
    try projection.update(&view, .{ .tool_ready = "j" });
    try projection.update(&view, .{ .tool_started = "k" });
    try projection.update(&view, .{ .tool_preview = .{ .id = "k", .text = lines.items, .total = lines.items.len } });
    const w = try testWindow(a, 60, 24);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    const running = [_][]const u8{ "● Running 1 shell command… (Ctrl+O to expand)", "  ⎿  $ test", "", "○ Bash(true)" };
    for (running, 0..) |want, y| try t.expectEqualStrings(want, try rowText(a, w, @intCast(y)));
    try projection.update(&view, .{ .tool_summary = .{ .id = "k", .output = lines.items, .code = 0, .failed = false, .bytes = lines.items.len, .ms = 180 } });
    view.palette().canvas(w);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    const done = [_][]const u8{ "● Bash(test)", "  ⎿  row-1", "     row-2", "     row-3", "     row-4", "     row-5", "     … +25 lines (Ctrl+O to expand)", "", "○ Bash(true)" };
    for (done, 0..) |want, y| try t.expectEqualStrings(want, try rowText(a, w, @intCast(y)));
    // An expanded call shows all of its lines.
    view.ui.chat.fold = .expanded;
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    try t.expectEqual(32, view.callAt(0).published.height);
}

test "queued calls show the next two and fold the rest into one row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer view.deinit();
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |id| {
        try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try projection.update(&view, .{ .tool_ready = id });
    }
    try projection.update(&view, .{ .tool_started = "a" });
    const w = try testWindow(a, 40, 16);
    try chrome.render(&view, a, w, &.{});
    const want = [_][]const u8{ "● Running 1 shell command…", "  ⎿  $ a", "", "○ Bash(b)", "○ Bash(c)", "  +3 queued (Ctrl+O to expand)" };
    for (want, 0..) |line, y| try t.expectEqualStrings(line, try rowText(a, w, @intCast(y)));
    try t.expectEqual(want.len, view.ui.live_rows);
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: Bytes = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width); // a terminal never shows the cell under a wide glyph's right half
    }
    return mem.trimEnd(u8, text.items, " ");
}

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{
        .screen = screen,
        .width = cols,
        .height = rows,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
}

test "fullscreen chat follows the tail after resizing through one row" {
    try checkFollowAfterResize(true);
}

test "Ctrl+O follows the tail after resizing through one row" {
    try checkFollowAfterResize(false);
}

fn checkFollowAfterResize(chat: bool) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer view.deinit();
    view.ui.fullscreen = chat;
    const vp = if (chat) &view.ui.chat else &view.ui.transcript;
    var lines: Bytes = .empty;
    for (0..100) |i| try lines.print(a, "row {d}\n", .{i});
    try projection.update(&view, .{ .user = lines.items });
    for ([_]u16{ 40, 1, 90 }) |rows| {
        const w = try testWindow(a, 80, rows);
        if (chat) try chrome.render(&view, a, w, &.{}) else try transcript.viewer(&view, vp, a, w);
        if (rows == 40) {
            transcript.navigate(&view, vp, v.Key.page_up);
            try t.expect(vp.anchor != null);
        }
    }
    try t.expect(vp.anchor == null);
    const p = vp.selection.port;
    try t.expectEqual(p.total, p.top + p.height);
}

test "Home on a fitting transcript keeps following new output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer view.deinit();
    const w = try testWindow(a, 80, 10);
    try projection.update(&view, .{ .user = "short" });
    try transcript.chat(&view, a, w, 0);
    transcript.navigate(&view, &view.ui.chat, v.Key.home);
    try projection.update(&view, .{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\nLAST" });
    try transcript.chat(&view, a, w, 0);
    try t.expect(mem.find(u8, try rowText(a, w, 9), "LAST") != null);
    try t.expect(view.ui.chat.anchor == null);
}

/// A hard line after soft wraps must stay at the top of the actual Ctrl+O
/// viewport, not just at the same row index within the previous layout.
fn checkViewerAnchor(kind: Kind) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    view.ui.transcript.home();
    defer view.deinit();
    const wrap = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    _ = try view.block(.user, wrap, false);
    switch (kind) {
        .thought => _ = try view.block(.thought, wrap ++ "\nTARGET", false),
        .stop => {
            const i = try view.block(.stop, "", false);
            view.blocks.items[i].cmd = try view.a.dupe(u8, "sleep 1");
        },
        .summary => try projection.appendFiles(&view, .{ .head = @fromBackingInt(2), .files = &.{
            .{ .path = "first", .status = .M, .added = 1, .deleted = 0, .hunks = "@@\n+" ++ wrap },
            .{ .path = "second", .status = .M, .added = 2, .deleted = 0, .hunks = "@@\n+" ++ wrap ++ "\n+TARGET" },
        } }),
        .assistant => try projection.final(&view, .assistant, wrap ++ "\nTARGET", .@"error"),
        else => unreachable,
    }
    _ = try view.block(.effects, "tail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\n", false);
    const b = &view.blocks.items[1];
    try transcript.viewer(&view, &view.ui.transcript, a, try testWindow(a, 96, 8));
    const marker = kind == .assistant;
    const offset = b.first_row + b.published.height - 2 - @as(usize, @intFromBool(marker));
    transcript.scroll(&view, &view.ui.transcript, @intCast(offset));
    try t.expectEqual(1, view.ui.transcript.anchor.?.block);
    if (kind == .stop) {
        try t.expect(view.ui.transcript.anchor.?.byte == null);
    } else {
        const prefix = if (kind == .summary) "@@\n+" ++ wrap ++ "\n" else wrap ++ "\n";
        try t.expectEqual(prefix.len, view.ui.transcript.anchor.?.byte);
        if (kind == .summary) try t.expectEqual(1, view.ui.transcript.anchor.?.file);
    }
    for ([_]u16{ 24, 96, 30, 96 }) |cols| {
        const w = try testWindow(a, cols, 8);
        // Progress overwrites file hunk and thought wraps, not the viewer anchor.
        const saved = view.ui.transcript.anchor;
        try transcript.followTail(&view, &view.ui.progress, a, try testWindow(a, 25, 6));
        try t.expectEqualDeep(saved, view.ui.transcript.anchor);
        try transcript.viewer(&view, &view.ui.transcript, a, w);
        const c = view.cellCtx(&view.ui.transcript, a, 0);
        const first = try cells.rows(&view.blocks.items[0], c);
        const height = try cells.rows(b, c);
        try t.expectEqual(first, b.first_row);
        try t.expectEqual(height, b.published.height);
        try t.expectEqual(first + height - 2 - @as(usize, @intFromBool(marker)), view.ui.transcript.selection.port.top);
        try t.expect(mem.find(u8, try rowText(a, w, 2), if (kind == .stop) "stopped" else "TARGET") != null);
        for (0..height) |j| try t.expectEqual(j, transcript.atOffset(&view, &view.ui.transcript, b, transcript.rowAnchor(&view, &view.ui.transcript, b, 1, j)));
        if (kind == .stop) {
            try t.expectEqual(3, height);
            try t.expect(view.rows(&view.ui.transcript).selectionRow(first + 1) == null);
        }
    }
    if (kind == .thought) {
        try t.expect(view.ui.transcript.fold == .expanded and view.ui.transcript.thinking);
        view.ui.transcript.thinking = false;
        const w = try testWindow(a, 24, 8);
        try transcript.viewer(&view, &view.ui.transcript, a, w);
        try t.expectEqual(2, b.published.height);
        try t.expectEqual(b.first_row, view.ui.transcript.selection.port.top);
        try t.expect(view.rows(&view.ui.transcript).selectionRow(b.first_row + 1) == null);
        try t.expect(mem.find(u8, try rowText(a, w, 2), "Thought") != null);
        view.ui.transcript.thinking = true;
        try transcript.viewer(&view, &view.ui.transcript, a, w);
        try t.expect(mem.find(u8, try rowText(a, w, 2), "TARGET") != null);
    } else if (marker) {
        transcript.scroll(&view, &view.ui.transcript, 1);
        try t.expect(view.ui.transcript.anchor.?.byte == null);
        for ([_]u16{ 24, 96 }) |cols| {
            const w = try testWindow(a, cols, 8);
            try transcript.viewer(&view, &view.ui.transcript, a, w);
            try t.expectEqual(b.first_row + b.lines(), view.ui.transcript.selection.port.top);
            try t.expect(view.rows(&view.ui.transcript).selectionRow(view.ui.transcript.selection.port.top) == null);
            try t.expect(mem.find(u8, try rowText(a, w, 2), "incomplete") != null);
        }
    }
}

test "Ctrl+O resize anchor: expanded thought tracks bytes across the thinking toggle" {
    try checkViewerAnchor(.thought);
}

test "Ctrl+O resize anchor: stop outcome is a synthetic row" {
    try checkViewerAnchor(.stop);
}

test "Ctrl+O resize anchor: summary tracks the second file's hunk bytes" {
    try checkViewerAnchor(.summary);
}

test "Ctrl+O resize anchor: incomplete assistant keeps both text and marker" {
    try checkViewerAnchor(.assistant);
}

fn expectBlank(w: v.Window, y: u16) !void {
    for (0..w.width) |x| {
        const cell = w.readCell(@intCast(x), y).?;
        try std.testing.expectEqual(v.Color.default, cell.style.bg);
        try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        try std.testing.expectEqualStrings("", cell.link.uri);
    }
}

fn expectRule(w: v.Window, y: u16) !void {
    for (0..w.width) |x| try std.testing.expectEqualStrings(kit.glyph.rule, w.readCell(@intCast(x), y).?.char.grapheme);
}

test "user and Bash have independent rails, text and fills; composer can opt into a solid background" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .user = "request" });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo ok" } } });
    try projection.update(&view, .{ .tool_summary = .{
        .id = "x",
        .output = "ok",
        .code = 0,
        .failed = false,
        .bytes = 2,
        .ms = 1,
    } });
    const w = try testWindow(a, 48, 16);
    var editor: Editor = .{};
    try editor.set(a, "first\nsecond");
    for ([_]theme.Palette{
        theme.palette(.mist).*,
        try theme.parseJson(a,
            \\{"base":"main","colors":{"user_bg":"","user_border":"#986712","user_fg":"","composer_bg":"#123456"}}
        ),
    }) |pal| {
        view.ui.active.colors = pal;
        view.palette().canvas(w);
        try transcript.paint(&view, &view.ui.chat, a, w, 0);
        try t.expectEqualStrings("❯ request", try rowText(a, w, 0));
        try t.expectEqual(pal.user_border, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(pal.user_fg, w.readCell(2, 0).?.style.fg);
        try t.expectEqualStrings("o", w.readCell(5, 3).?.char.grapheme);
        try t.expectEqual(pal.subtle, w.readCell(5, 3).?.style.fg);
        for (0..w.width) |i| {
            const x: u16 = @intCast(i);
            try t.expectEqual(pal.user_bg, w.readCell(x, 0).?.style.bg);
            try t.expectEqual(v.Color.default, w.readCell(x, 3).?.style.bg);
        }
        try chrome.render(&view, a, w, &editor);
        for (0..w.width) |i| {
            for ([_]u16{ 12, 13 }) |y| try t.expectEqual(pal.composer_bg, w.readCell(@intCast(i), y).?.style.bg);
        }
        try t.expectEqual(pal.text, w.readCell(2, 12).?.style.fg);
        try t.expectEqual(v.Color.default, w.readCell(0, 14).?.style.bg);
        try chrome.render(&view, a, w, &.{});
        try t.expectEqual(pal.composer_bg, w.readCell(2, 13).?.style.bg);
    }
}

test "composer shows continuation only with rows above the visible four" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 40, 12);
    var editor: Editor = .{};
    try editor.set(a, "one\ntwo\nthree\nfour\nfive");
    try chrome.render(&view, a, w, &editor);
    try t.expectEqualStrings("⋮ two", try rowText(a, w, 6));
    try t.expectEqualStrings("  five", try rowText(a, w, 9));
    _ = try editor.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expectEqualStrings("❯ one", try rowText(a, w, 6));
}

test "composer draws a paste placeholder as its label" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 40, 12);
    var editor: Editor = .{};
    try editor.set(a, "why? ");
    editor.startPaste();
    for (0..120) |_| {
        _ = try editor.press(a, .{ .codepoint = 'x', .text = "log 界" }, true, false, 0);
        _ = try editor.press(a, .{ .codepoint = v.Key.enter }, true, false, 0);
    }
    _ = try editor.endPaste(a);
    _ = try editor.press(a, .{ .codepoint = '!' }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expectEqualStrings("❯ why? [pasted 120 lines]!", try rowText(a, w, 9));
    try t.expectEqual(view.palette().overlay_bg, w.readCell(7, 9).?.style.bg);
    try t.expectEqual(v.Color.default, w.readCell(25, 9).?.style.bg);
    try t.expect(w.screen.cursor.row == 9 and w.screen.cursor.col == 26);
    _ = try editor.press(a, .{ .codepoint = v.Key.left }, false, false, 0);
    _ = try editor.press(a, .{ .codepoint = v.Key.left }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expectEqual(7, w.screen.cursor.col);
}

test "a tab in the draft takes four columns; the caret and a search match line up with it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 40, 12);
    var editor: Editor = .{};
    try editor.set(a, "a\tb");
    try chrome.render(&view, a, w, &editor);
    try t.expectEqualStrings("❯ a    b", try rowText(a, w, 9));
    try t.expectEqual(8, w.screen.cursor.col);
    _ = try editor.press(a, .{ .codepoint = v.Key.left }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expectEqual(7, w.screen.cursor.col);
    try editor.remember(a, "a\tbc");
    _ = try editor.press(a, .{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false, false, 0);
    _ = try editor.press(a, .{ .codepoint = ' ', .text = "\tb" }, true, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expectEqualStrings("❯ a    bc", try rowText(a, w, 7));
    try t.expectEqual(view.palette().warning, w.readCell(7, 7).?.style.fg);
    try t.expect(!std.meta.eql(view.palette().warning, w.readCell(8, 7).?.style.fg));
}

test "Ctrl+R panel shows the query, the count and the newest matches above the status line" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    for ([_][]const u8{ "zig build test --summary all", "fix the failing test\nin headless/root.zig", "deploy", "add a regression TEST for the queue edge case" }) |text| try editor.remember(a, text);
    try editor.set(a, "draft");
    const ctrl_r: v.Key = .{ .codepoint = 'r', .mods = .{ .ctrl = true } };
    _ = try editor.press(a, ctrl_r, false, false, 0);
    for ("test") |c| _ = try editor.press(a, .{ .codepoint = c, .text = &.{c} }, false, false, 0);
    _ = try editor.press(a, ctrl_r, false, false, 0);
    const w = try testWindow(a, 56, 16);
    try chrome.render(&view, a, w, &editor);
    const rows = [_][]const u8{
        "History search      Ctrl+R older · ↓ newer · Enter edit",
        kit.glyph.select ++ " fix the failing test",
        "zig build test --summary all",
    };
    // Idle with no feedback has no status row: the panel sits on the rule.
    for (rows, 9..) |want, y| try t.expectEqualStrings(want, mem.trimStart(u8, try rowText(a, w, @intCast(y)), " "));
    const line = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, line, "❯ search: test ") and mem.endsWith(u8, line, " 2/3") and theme.width(line) == 56);
    try t.expect(w.screen.cursor.row == 13 and w.screen.cursor.col == 14);
    try t.expectEqual(view.palette().selection_bg, w.readCell(55, 10).?.style.bg);
    try t.expectEqual(view.palette().warning, w.readCell(19, 10).?.style.fg);
    // A long entry scrolls so the match stays in view; no match keeps the draft.
    try editor.remember(a, @as([120]u8, @splat('x')) ++ " test");
    editor.clear(a);
    _ = try editor.press(a, ctrl_r, false, false, 0);
    for ("test") |c| _ = try editor.press(a, .{ .codepoint = c, .text = &.{c} }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 8), "x test"));
    _ = try editor.press(a, .{ .codepoint = 'q', .text = "q" }, false, false, 0);
    try chrome.render(&view, a, w, &editor);
    const none = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, none, "❯ search: testq ") and mem.endsWith(u8, none, " no match"));
    try t.expect(mem.startsWith(u8, mem.trimStart(u8, try rowText(a, w, 11), " "), "History search"));
    for (1..9) |height| {
        const short = w.child(.{ .height = @intCast(height) });
        try chrome.render(&view, a, short, &editor);
        try t.expect(short.screen.cursor_vis);
    }
}

test "Ctrl+R query, count and no-match state stay visible on short and narrow screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.remember(a, "deploy");
    try editor.set(a, "draft");
    _ = try editor.press(a, .{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false, false, 0);
    _ = try editor.press(a, .{ .codepoint = 'd', .text = "d" }, false, false, 0);
    const screen = try testWindow(a, 80, 5);
    for ([_]u16{ 80, 12 }) |cols| for (1..6) |rows| {
        const w = theme.strip(screen, 0, cols).child(.{ .height = @intCast(rows) });
        try chrome.render(&view, a, w, &editor);
        const row = try rowText(a, w, w.screen.cursor.row);
        try t.expect(mem.find(u8, row, "d") != null and mem.find(u8, row, "1/1") != null);
        try t.expect(mem.find(u8, row, "draft") == null);
    };
    _ = try editor.press(a, .{ .codepoint = 'q', .text = "q" }, false, false, 0);
    for ([_]u16{ 80, 12, 10 }) |cols| for (1..6) |rows| {
        const w = theme.strip(screen, 0, cols).child(.{ .height = @intCast(rows) });
        try chrome.render(&view, a, w, &editor);
        const row = try rowText(a, w, w.screen.cursor.row);
        try t.expect(mem.find(u8, row, "no match") != null and (cols < 20 or mem.find(u8, row, "dq") != null));
    };
}

test "tiny chrome keeps the input and cursor clear of the footer and the live cells" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try projection.update(&view, .{ .text = "a\nb\nc\nd\ne\nf\ng" });

    const screen = try testWindow(a, 32, 9);
    for (0..32) |i| {
        const cols: u16 = @intCast(32 - i);
        const narrow = theme.strip(screen, 0, cols);
        try chrome.render(&view, a, narrow, &editor);
        // A streaming answer taller than its room shows its newest rows under a marker.
        if (cols >= 20) try t.expect(mem.startsWith(u8, mem.trimStart(u8, try rowText(a, narrow, 0), " "), "… "));
        try projection.update(&view, .{ .text = "!" });
        for ([_]u16{ 4, 1, 2, 3, 5, 6, 7, 8, 9 }) |rows| {
            const w = narrow.child(.{ .height = rows });
            try chrome.render(&view, a, w, &editor);
            if (rows >= 6) try expectBlank(w, view.ui.live_top - 1);
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            const y: u16 = if (rows < 4) @min(1, rows - 1) else rows - 3;
            const x: u16 = if (cols > 2) 2 else 0;
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis);
            try t.expectEqual(y, w.screen.cursor.row);
            try t.expectEqual(@min(x + 1, cols - 1), w.screen.cursor.col);
            if (cols > 2) try t.expectEqualStrings("❯", w.readCell(0, y).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 2);
            if (rows >= 5) try expectRule(w, y - 1);
        }
    }
}

test "under six rows the status row takes a rule's place, then the footer's" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    const screen = try testWindow(a, 40, 5);
    for ([_]u16{ 3, 4, 5 }) |rows| {
        const w = screen.child(.{ .height = rows });
        try chrome.render(&view, a, w, &editor);
        const y: u16 = if (rows < 4) 1 else rows - 3;
        try t.expectEqual(y, w.screen.cursor.row);
        try t.expectEqualStrings("X", w.readCell(2, y).?.char.grapheme);
        const status: u16 = if (rows == 5) 1 else 2;
        try t.expect(mem.find(u8, try rowText(a, w, status), " · Esc to interrupt") != null);
        if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
        if (rows == 5) try expectRule(w, rows - 2);
    }
}

test "restore marks incomplete answers even when only reasoning survived" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.restoreNode(&s, a, .{ .model_turn = .{ .assistant_text = "draft", .status = .incomplete } });
    try t.expect(visibleBlock(&s, .assistant).?.incomplete != null);
    try t.expectEqualStrings("draft", visibleBlock(&s, .assistant).?.doc.text.items);
    try projection.restoreNode(&s, a, .{ .model_turn = .{ .reasoning_summary = "thinking", .status = .incomplete } });
    try t.expect(visibleBlock(&s, .assistant).?.incomplete != null);
    try t.expectEqualStrings("", visibleBlock(&s, .assistant).?.doc.text.items);
    try projection.restoreNode(&s, a, .{ .model_turn = .{ .assistant_text = "answer" } });
    try t.expect(visibleBlock(&s, .assistant).?.incomplete == null);
    try t.expectEqualStrings("answer", visibleBlock(&s, .assistant).?.doc.text.items);
}

test "restored Bash strips one meter line, retaining output and context rejection" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const output = "before\n[meter printed by Bash]\nafter\n[meter reading]";
    const receipt = "\n[meter ctx=1/? result=exit:0]";
    const old = "\n[meter last_in=10/? file=0/8388608 total_in=10 cached=4 total_out=3 cost=? turn=1 elapsed=0s result=exit:0]";
    try t.expectEqualStrings(output, try projection.withoutMeter(a, output ++ old));
    const diagnostic = "\n[context edit rejected: UnclosedCalls at line 10; assistant@9 expects tool_output #1]";
    const fresh = try m.feedback.formatForModel(a, .{}, .{
        .call_id = "x",
        .head_tail_output = output,
        .exit_code = 0,
    }, "/a\"\n]", .{});
    try projection.restoreNode(&s, a, .{ .tool_exec = .{
        .call_id = "x",
        .exit_code = 0,
        .head_tail_output = try mem.concat(a, u8, &.{ fresh, diagnostic }),
    } });
    try t.expectEqualStrings(output ++ diagnostic, visibleBlock(&s, .bash).?.doc.text.items);
    try t.expect(try s.copyBash() == null);
    try t.expectEqualStrings(try proto.clipboard(a, output ++ diagnostic), s.pending.items);
    s.pending.clearRetainingCapacity();
    try projection.restoreNode(&s, a, .{ .tool_exec = .{
        .call_id = "y",
        .exit_code = 0,
        .head_tail_output = output ++ receipt,
    } });
    try t.expectEqualStrings(output, try projection.withoutMeter(a, output ++ receipt));
    try t.expect(try s.copyBash() == null);
    try t.expectEqualStrings(try proto.clipboard(a, output), s.pending.items);
}

test "switching palettes repaints the canvas and cached Markdown without a resize" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 16, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&s, .{ .answer = "Text `code`\n```diff\n+add\n-del\n```" });
    const win = vx.window();
    const RGB = [3]u8;
    const cases = [_]struct { theme.Builtin, RGB }{
        .{ .main, .{ 0xe0, 0xde, 0xf4 } },
        .{ .moon, .{ 0xe0, 0xde, 0xf4 } },
        .{ .dawn, .{ 0x57, 0x52, 0x79 } },
        .{ .mist, .{ 0x33, 0x41, 0x55 } },
    };
    for (cases) |case| {
        const name, const fg = case;
        s.ui.active = try theme.load(a, t.io, null, @tagName(name), null);
        s.palette().canvas(win);
        try transcript.paint(&s, &s.ui.chat, a, win, 0);
        const pal = s.palette();
        try t.expectEqualStrings("T", win.readCell(2, 0).?.char.grapheme);
        for ([_]u16{ 2, 4, 63 }) |x| {
            const style = win.readCell(x, 0).?.style;
            try t.expectEqual(v.Color.default, style.bg);
            try t.expectEqual(fg, style.fg.rgb);
        }
        try t.expectEqual(pal.overlay_bg, win.readCell(7, 0).?.style.bg);
        try t.expectEqual(pal.code, win.readCell(7, 0).?.style.fg);
        try t.expectEqual(pal.success, win.readCell(4, 2).?.style.fg);
        try t.expectEqual(pal.@"error", win.readCell(4, 3).?.style.fg);
        try t.expectEqual(pal.diff_add_bg, win.readCell(4, 2).?.style.bg);
        try t.expectEqual(pal.diff_del_bg, win.readCell(4, 3).?.style.bg);
        try t.expectEqual(pal.border, win.readCell(2, 1).?.style.fg);
        try t.expectEqual(v.Color.default, win.readCell(2, 1).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 12).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 14).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 15).?.style.bg);
        for (vx.screen.buf) |cell| try t.expect(cell.style.fg == .rgb);
    }
    s.ui.active.colors = try theme.parseJson(a,
        \\{"base":"mist","colors":{"code":"#112233","overlay_bg":"","error":"#654321"}}
    );
    try transcript.paint(&s, &s.ui.chat, a, win, 0);
    try t.expectEqual(RGB{ 0x11, 0x22, 0x33 }, win.readCell(7, 0).?.style.fg.rgb);
    try t.expectEqual(v.Color.default, win.readCell(7, 0).?.style.bg);
    try t.expectEqual(RGB{ 0x65, 0x43, 0x21 }, win.readCell(4, 3).?.style.fg.rgb);
}

test "sealed cards and both partial captions survive live rollback and replay" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "x", .args = .{ .command = "never" } }, .{ .call_id = "y", .args = .{ .command = "also never" } } };
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    for ([_]bool{ false, true }) |resumed| {
        view.clearHistory();
        if (resumed) {
            try projection.restoreNode(&view, a, .{ .model_turn = .{
                .status = .incomplete,
                .assistant_text = "draft",
                .reasoning_summary = "why",
                .tool_calls = &calls,
            } });
        } else {
            try projection.update(&view, .{ .status = .{ .working = .{} } });
            try projection.update(&view, .{ .tool_call = calls[1] }); // first preview missing
            try projection.update(&view, .{ .text = "dr" });
            try projection.update(&view, .{ .reasoning = "wh" });
            try projection.update(&view, .{ .turn_incomplete = .{
                .text = "draft",
                .reasoning = "why",
                .calls = &calls,
                .reason = "drop",
            } });
            try projection.update(&view, .{ .status = .{ .@"error" = .{ .msg = "drop" } } });
        }
        try t.expectEqual(4, view.blocks.items.len);
        const thought = visibleBlock(&view, .thought).?;
        const answer = visibleBlock(&view, .assistant).?;
        try t.expect(thought.incomplete != null and answer.incomplete != null and !thought.staged and !answer.staged);
        try t.expectEqualStrings("why", thought.doc.text.items);
        try t.expectEqualStrings("draft", answer.doc.text.items);
        try t.expectEqual(2, view.calls.items.len);
        for (calls, 0..) |call, i| {
            const b = view.callAt(i);
            try t.expectEqualStrings(call.call_id, b.id);
            try t.expect(b.state == .not_started and !b.staged and view.ui.chat.fold == .committed);
        }
        const w = try testWindow(a, 80, 12);
        try transcript.paint(&view, &view.ui.chat, a, w, 0);
        for ([_]u16{ 0, 3 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), m.feedback.incomplete(.@"error")) != null);
        try t.expectEqualStrings("○ Bash(never)", try rowText(a, w, 5));
        try t.expectEqualStrings("  ⎿  not started", try rowText(a, w, 6));
        try t.expectEqualStrings("○ Bash(also never)", try rowText(a, w, 8));
        try t.expectEqual(10, view.ui.chat.selection.port.total);
        try t.expectEqual(view.palette().muted, w.readCell(0, 5).?.style.fg);
        try @import("panel/picker.zig").logRow(&view, a, w, 10, 0, .{}, .{});
        const row = try rowText(a, w, 10);
        try t.expect(mem.find(u8, row, "NOT STARTED") != null);
        try t.expect(mem.find(u8, row, "0.0s") == null and mem.find(u8, row, "0 B") == null);
        // Neither a second partial nor a later real execution owns the original card.
        try projection.update(&view, .{ .tool_call = calls[0] });
        try t.expectEqual(3, view.calls.items.len);
        try t.expectEqual(m.CallState.not_started, view.callAt(0).state);
    }
}

test "an invalid call shows its label instead of an empty command, live, open and restored" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = m.ToolExec.invalid_call ++ "\"command\" is missing. No command ran.";
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "invalid tool call; not run", "無效的工具呼叫，未執行", "无效的工具调用，未执行" }) |lang, label| {
        for ([_]bool{ false, true }) |restored| {
            var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
            for ([_][]const u8{ "true", "" }, [_][]const u8{ "x", "y" }) |cmd, id| {
                var tool: m.ToolExec = .{ .call_id = id, .command = cmd, .effective_cwd = "/", .head_tail_output = text };
                if (cmd.len != 0) tool.exit_code = 0;
                try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
                if (restored) {
                    tool.head_tail_output = try m.feedback.formatForModel(a, .{}, tool, null, .{});
                    try projection.restoreNode(&view, a, .{ .tool_exec = tool });
                } else try projection.update(&view, rt.Report.tool(tool, text));
            }
            const line = try a.print("  ⎿  {s} (Ctrl+P", .{label});
            for ([_]bool{ true, false }) |working| {
                if (working) view.status = .working else view.status = .idle;
                const w = try testWindow(a, 80, 6);
                try transcript.paint(&view, &view.ui.chat, a, w, 0);
                try t.expect(mem.startsWith(u8, try rowText(a, w, 1), line));
                try t.expectEqualStrings("     " ++ text, try rowText(a, w, 2));
            }
            const w = try testWindow(a, 80, 8);
            try transcript.previewInto(&view, &view.ui.transcript, a, w);
            var row: u16 = 0;
            while (!mem.eql(u8, "● Bash()", try rowText(a, w, row))) row += 1;
            try t.expectEqualStrings(try a.print("  ⎿  {s}", .{label}), try rowText(a, w, row + 1));
        }
    }
}

test "a call cancelled before it started reads the same live and restored" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call: m.Call = .{ .call_id = "x", .args = .{ .command = "touch never" } };
    for ([_]bool{ true, false }) |skipped| {
        var tool: m.ToolExec = .{ .call_id = "x", .command = call.args.command, .effective_cwd = "/", .cancelled = true, .head_tail_output = m.ToolExec.never_started };
        // A command that prints the same text did start.
        if (!skipped) tool.total_bytes = tool.head_tail_output.len;
        for ([_]bool{ false, true }) |restored| {
            var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
            try projection.update(&view, .{ .tool_call = call });
            if (restored) {
                var sealed = tool;
                sealed.head_tail_output = try m.feedback.formatForModel(a, .{}, tool, null, .{});
                try projection.restoreNode(&view, a, .{ .tool_exec = sealed });
            } else try projection.update(&view, rt.Report.tool(tool, tool.head_tail_output));
            const w = try testWindow(a, 80, 4);
            try transcript.paint(&view, &view.ui.chat, a, w, 0);
            try t.expectEqual(if (skipped) m.CallState.not_started else .cancelled, view.callAt(0).state);
            if (skipped) {
                try t.expectEqualStrings("○ Bash(touch never)", try rowText(a, w, 0));
                try t.expectEqualStrings("  ⎿  not started", try rowText(a, w, 1));
                try t.expectEqualStrings("", try rowText(a, w, 2));
            } else try t.expect(mem.find(u8, try rowText(a, w, 1), "Cancelled while running") != null);
        }
    }
}

test "incomplete output stays visible on the command and in logs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo" } } });
    try projection.restoreNode(&view, a, .{ .tool_exec = .{
        .call_id = "x",
        .exit_code = 0,
        .log_incomplete = true,
        .spill_path = "out.log",
    } });
    for ([_]u16{ 80, 36 }) |width| {
        const w = try testWindow(a, width, 6);
        try transcript.paint(&view, &view.ui.chat, a, w, 0);
        try @import("panel/picker.zig").logRow(&view, a, w, 5, 0, .{}, .{});
        for ([_]u16{ 1, 5 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), "incomplete") != null);
    }
}

test "a cancelled turn names its calls once: on their cards, or in the notice without cards" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const stopped: m.ToolExec = .{ .call_id = "one", .command = "sleep 30", .effective_cwd = "/", .cancelled = true, .duration_ms = 1200, .total_bytes = 5, .head_tail_output = "busy\n\n" ++ m.ToolExec.stopped };
    const Case = struct { lang: m.Language, label: []const u8, cancel: []const u8, rewind: []const u8, fact: []const u8 };
    for ([_]Case{
        .{ .lang = .en, .label = "  ⎿  Cancelled while running; partial side effects possible · 1.2s", .cancel = "Interrupted\nWorkspace files and Git are not reverted.", .rewind = "\nRewinds the conversation only. Workspace files and Git are not reverted.", .fact = "Cancelled while running; partial side effects possible: Bash \"one\"" },
        .{ .lang = .@"zh-TW", .label = "  ⎿  執行中取消，可能已造成變更 · 1.2s", .cancel = "回合已中斷\n工作區檔案和 Git 未還原", .rewind = "\n只回溯對話 · 工作區檔案和 Git 不會還原", .fact = "執行中取消，可能已造成變更：Bash \"one\"" },
    }) |case| {
        for ([_]bool{ false, true }) |restored| {
            var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = case.lang };
            try projection.update(&view, .{ .tool_call = .{ .call_id = "one", .args = .{ .command = "sleep 30" } } });
            if (restored) {
                var sealed = stopped;
                sealed.head_tail_output = try a.print("{s}\n[cancelled: context edits and staged background tasks from this batch were not applied]", .{try m.feedback.formatForModel(a, .{}, stopped, null, .{})});
                try projection.restoreNode(&view, a, .{ .tool_exec = sealed });
            } else try projection.update(&view, rt.Report.tool(stopped, stopped.head_tail_output));
            const w = try testWindow(a, 80, 10);
            try transcript.paint(&view, &view.ui.chat, a, w, 0);
            try t.expectEqualStrings(case.label, try rowText(a, w, 1));
            try t.expectEqualStrings("     busy", try rowText(a, w, 2));
            for (3..10) |y| try t.expectEqualStrings("", try rowText(a, w, @intCast(y)));
            try t.expect(mem.find(u8, view.callAt(0).doc.text.items, "[cancelled") == null);
            try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .calls = &.{.finished(stopped)} } });
            try t.expectEqualStrings(case.cancel, view.blocks.getLast().doc.text.items);
        }
        // A rewind drops the turn, and a cancel whose turn was rolled back has no cards.
        for ([_]m.Action{ .cancel, .rewind }) |action| {
            var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = case.lang };
            try projection.update(&view, .{ .interrupted = .{ .action = action, .calls = &.{.finished(stopped)} } });
            const text = view.blocks.getLast().doc.text.items;
            try t.expect(mem.find(u8, text, case.fact) != null);
            try t.expectEqual(action == .rewind, mem.endsWith(u8, text, case.rewind));
        }
    }
}

test "a cancelled ! command that prints the marker keeps its whole output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = "before\n" ++ m.ToolExec.stopped ++ "\nafter\n";
    const tool: m.ToolExec = .{ .call_id = "x", .command = "make", .effective_cwd = "/", .cancelled = true, .total_bytes = text.len, .head_tail_output = text };
    for ([_]bool{ false, true }) |restored| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
        if (restored) {
            try projection.restoreNode(&view, a, .{ .user_message = .{ .text = "", .shell = tool } });
        } else {
            try projection.update(&view, .{ .user_command = .{ .call_id = "x", .args = .{ .command = "make" } } });
            try projection.update(&view, rt.Report.tool(tool, tool.head_tail_output));
        }
        try t.expectEqual(m.CallState.cancelled, view.callAt(0).state);
        try t.expectEqualStrings(text, view.callAt(0).doc.text.items);
    }
}

test "warning rails wrap the entire narrow body and idle preserves the interruption" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = view.palette();
    for ([_]Kind{ .effects, .interruption }) |kind| {
        view.clearHistory();
        const text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        _ = try view.block(kind, text, false);
        // Effects: ▲ then text at column 2. Interruption: ⎿ then text at column 5.
        const glyph: []const u8, const gx: u16, const tx: u16, const fg = if (kind == .effects)
            .{ "▲", 0, 2, pal.@"error" }
        else
            .{ "⎿", 2, 5, pal.muted };
        for ([_]u16{ 7, 11, 20 }) |width| {
            const w = try testWindow(a, width, 40);
            try transcript.paint(&view, &view.ui.chat, a, w, 0);
            try t.expectEqual(.prose, view.blocks.items[0].doc.mode);
            var visible: Bytes = .empty;
            for (0..view.blocks.items[0].lines()) |i| {
                const y: u16 = @intCast(i);
                try t.expectEqualStrings(if (i == 0) glyph else " ", w.readCell(gx, y).?.char.grapheme);
                try t.expectEqual(fg, w.readCell(tx, y).?.style.fg);
                try t.expectEqual(v.Color.default, w.readCell(width - 1, y).?.style.bg);
                try visible.appendSlice(a, try rowText(a, theme.strip(w, tx, width - tx), y));
            }

            try t.expectEqualStrings(text, visible.items);
        }
    }
    view.clearHistory();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .calls = &.{} } });
    try projection.update(&view, .{ .status = .idle });
    try t.expectEqual(.interruption, view.blocks.items[0].kind);
    // The card has the reminder; the status line does not repeat it.
    try t.expect(mem.endsWith(u8, view.blocks.items[0].doc.text.items, m.feedback.workspace));
    try t.expectEqualStrings("", view.hint.items);
}

test "done projects exit counts into the turn summary without rewriting the wire status" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    const w = try testWindow(a, 80, 12);
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .tool_summary = .{
        .id = "x",
        .output = "",
        .code = 1,
        .failed = true,
        .bytes = 0,
        .ms = 7,
    } });
    var msg = "Bash: 1 call · 1 failed · 0 timed out · 0 cancelled".*;
    try projection.update(&view, .{ .status = .{ .done = .{ .msg = &msg } } });
    try t.expectEqualStrings(try proto.status(a, .{ .done = .{ .msg = &msg } }), view.state_record.items);
    @memset(&msg, 'x');
    try chrome.render(&view, a, w, &.{});
    const last = struct {
        fn text(s: *const View) []const u8 {
            const b = &s.blocks.items[s.blocks.items.len - 1];
            return if (b.kind == .summary) b.doc.text.items else "";
        }
    }.text;
    try t.expect(mem.endsWith(u8, last(&view), " · 1 call · 1 exit≠0"));
    try t.expect(mem.find(u8, try rowText(a, w, 3), "1 exit≠0") != null);
    try t.expectEqual(view.palette().muted, w.readCell(2, 3).?.style.fg);
    try projection.update(&view, .{ .user = "new" });
    try t.expectEqual(0, view.done_msg.items.len);
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expect(mem.find(u8, last(&view), "exit") == null);

    try projection.update(&view, .{ .status = .{ .done = .{ .msg = "bad" } } });
    try projection.update(&view, .{ .status = .idle });
    try t.expectEqual(0, view.done_msg.items.len);
    try projection.update(&view, .{ .status = .{ .done = .{ .msg = "bad" } } });
    view.clearHistory();
    try t.expectEqual(0, view.done_msg.items.len);
}

test "clock boundaries and steering fallback stay on the status row without input rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{
        .a = a,
        .io = t.io,
        .host = "local",
        .model = "m",
        .effort = "low",
        .queued = 2,
        .status = .working,
    };
    const w = try testWindow(a, 108, 9);
    for ([_]u64{ 4999, 5000, 59000, 60000, 65000, 1408000 }, [_][]const u8{ "", "5s · ", "59s · ", "1m 0s · ", "1m 5s · ", "23m 28s · " }) |tick, expected| {
        view.palette().canvas(w);
        try chrome.statusLine(&view, a, w, 4, @intCast(tick), .{}, .{});
        try t.expect(mem.find(u8, try rowText(a, w, 4), try a.print("… ({s}↓ 0 tokens) · Esc to interrupt · steer 2", .{expected})) != null);
    }
}

test "footer: model, effort, place and context; narrow widths drop the place, effort, model, then the count" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high" };
    try projection.update(&view, .{ .cwd = "/repo" });
    try put(a, &view.branch, "topic");
    const screen = try testWindow(a, 120, 9);
    try projection.update(&view, .{ .budget = .{ .capacity = 922000, .last_in = 150200 } });
    const cases = [_]struct { u16, []const u8 }{
        .{ 120, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16% · 150.2k/922k" },
        .{ 100, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16% · 150.2k/922k" },
        .{ 99, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16%" },
        .{ 40, "◆ Hanu  fixture · high · ctx ~16%" },
        .{ 31, "◆ Hanu  fixture · ctx ~16%" },
        .{ 25, "◆ Hanu  ctx ~16%" },
        .{ 20, "◆ Hanu  ctx ~16%" },
        .{ 12, "◆ ctx ~16%" },
    };
    for (cases) |case| {
        const cols, const want = case;
        const w = theme.strip(screen, 0, cols);
        try chrome.render(&view, a, w, &.{});
        const footer = try rowText(a, w, 8);
        const end = mem.find(u8, footer, "/context") orelse footer.len;
        try t.expectEqualStrings(want, mem.trimEnd(u8, footer[0..end], " "));
        if (cols >= 99) try t.expect(mem.endsWith(u8, footer, "/context"));
        try t.expectEqual(view.palette().accent, w.readCell(0, 8).?.style.fg);
        for ([_][]const u8{ "━", "─", "cache", "Σ", "^P", "^O" }) |bad| try t.expect(mem.find(u8, try rowText(a, w, 8), bad) == null);
    }
    // Unknown capacity keeps the token count; no count at all is a dash.
    try projection.update(&view, .{ .budget = .{ .last_in = 150200 } });
    try chrome.render(&view, a, screen, &.{});
    try t.expect(mem.find(u8, try rowText(a, screen, 8), " · ctx 150.2k/?") != null);
    try projection.update(&view, .{ .budget = .{} });
    try chrome.render(&view, a, screen, &.{});
    try t.expect(mem.find(u8, try rowText(a, screen, 8), " · ctx —/?") != null);
    try projection.update(&view, .{ .budget = .{ .capacity = 922000 } });
    try chrome.render(&view, a, screen, &.{});
    try t.expect(mem.find(u8, try rowText(a, screen, 8), " · ctx —/922k") != null);
    view.role = .advisor;
    try chrome.render(&view, a, screen, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, screen, 8), "◆ Hanu Advisor  fixture"));
}

test "footer: the soft budget and a large file tint only the context, never the rest" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high" };
    const w = try testWindow(a, 120, 9);
    const pal = view.palette();
    for ([_]u64{ 0, 44, 43, 30 }, [_]bool{ false, false, true, true }) |soft, warn| {
        try projection.update(&view, .{ .budget = .{ .capacity = 100, .last_in = 43, .soft_budget = soft } });
        try chrome.render(&view, a, w, &.{});
        const line = try rowText(a, w, 8);
        const at = theme.width(line[0..mem.find(u8, line, "ctx ~43% · 43/100").?]);
        try t.expectEqual(if (warn) pal.warning else pal.subtle, w.readCell(at, 8).?.style.fg);
        try t.expectEqual(pal.subtle, w.readCell(8, 8).?.style.fg); // the model
    }
    const threshold = 6 * 1024 * 1024;
    var b = (m.Budget{ .capacity = 100, .soft_budget = 43 }).measured(.{ .input = 43, .output = 6 });
    for ([_]bool{ false, true }) |stale| {
        b.last_stale = stale;
        for ([_]usize{ 123, threshold - 1, threshold }) |size| {
            b.file.bytes = size;
            try projection.update(&view, .{ .budget = b });
            try chrome.render(&view, a, w, &.{});
            const line = try rowText(a, w, 8);
            try t.expectEqual(!stale and size < threshold, mem.find(u8, line, "ctx ~43% · 43/100") != null);
            try t.expectEqual(stale, mem.find(u8, line, "edited · file ") != null);
            if (stale and size == 123) try t.expect(mem.find(u8, line, " · edited · file 123 B/8 MiB") != null);
            if (size == threshold) try t.expect(mem.find(u8, line, "file 6.0/8 MiB") != null);
            if (mem.find(u8, line, "file ")) |at| {
                try t.expectEqual(if (size == threshold) pal.warning else pal.subtle, w.readCell(theme.width(line[0..at]), 8).?.style.fg);
            }
        }
    }
}

test "header cell: the chick and three lines, one line when narrow" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high", .version = "1d1fc56" };
    try projection.update(&view, .{ .cwd = "/repo" });
    try put(a, &view.branch, "topic");
    _ = try view.block(.header, "", false);
    const pal = view.palette();
    const w = try testWindow(a, 108, 8);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    for ([_][]const u8{ "Hanu 1d1fc56", "fixture · high effort", "/repo (topic)" }, 0..) |want, y| {
        try t.expectEqualStrings(want, try rowText(a, theme.strip(w, 13, 95), @intCast(y)));
    }
    try t.expect(w.readCell(13, 0).?.style.bold);
    try t.expectEqual(pal.muted, w.readCell(18, 0).?.style.fg);
    // The chick keeps a two-column margin from the left edge.
    for (0..3) |y| for (0..2) |x| {
        const g = w.readCell(@intCast(x), @intCast(y)).?.char.grapheme;
        try t.expect(g.len == 0 or mem.eql(u8, g, " "));
    };
    // Every chick pixel uses a palette role; nothing paints a background of its own.
    var painted: usize = 0;
    for (0..3) |y| for (2..10) |x| {
        const cell = w.readCell(@intCast(x), @intCast(y)).?;
        if (mem.eql(u8, cell.char.grapheme, " ") or cell.char.grapheme.len == 0) continue;
        painted += 1;
        for ([_]v.Color{ cell.style.fg, cell.style.bg }) |c| {
            try t.expect(c == .default or std.meta.eql(c, pal.accent) or std.meta.eql(c, pal.warning) or std.meta.eql(c, pal.focus));
        }
    };
    try t.expect(painted >= 16);
    try t.expectEqualStrings("", try rowText(a, w, 3));
    const narrow = try testWindow(a, 39, 4);
    try transcript.paint(&view, &view.ui.chat, a, narrow, 0);
    try t.expectEqualStrings("◆ Hanu  fixture · high · /repo (topic)", try rowText(a, narrow, 0));
    try t.expectEqualStrings("", try rowText(a, narrow, 1));
    view.role = .advisor;
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    try t.expect(mem.startsWith(u8, try rowText(a, theme.strip(w, 13, 95), 0), "Hanu Advisor 1d1fc56"));
}

test "cells: ❯ user bar, ◆ answer without a caption, ◇ folded thought and a dim turn summary" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = view.palette();
    try projection.update(&view, .{ .user = "list the files" });
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .reasoning_done = "why" });
    try projection.update(&view, .{ .answer = "done." });
    try projection.update(&view, .{ .budget = .{ .last_in = 1800, .last_out = 126, .usage = .{ .output = 126, .turn = 1 } } });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    const w = try testWindow(a, 60, 12);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    try t.expectEqualStrings("❯ list the files", try rowText(a, w, 0));
    try t.expectEqual(pal.user_bg, w.readCell(59, 0).?.style.bg);
    try t.expectEqualStrings("◇ Thought · 3 B (Ctrl+O to expand)", try rowText(a, w, 2));
    try t.expectEqual(pal.muted, w.readCell(0, 2).?.style.fg);
    try t.expectEqualStrings("◆ done.", try rowText(a, w, 4));
    try t.expectEqual(pal.accent, w.readCell(0, 4).?.style.fg);
    const summary = try rowText(a, w, 6);
    try t.expect(mem.startsWith(u8, summary, "◒ ") and mem.endsWith(u8, summary, " · 126 tokens"));
    try t.expectEqual(pal.warning, w.readCell(0, 6).?.style.fg);
    try t.expectEqual(pal.muted, w.readCell(2, 6).?.style.fg);
    view.ui.chat.fold = .expanded;
    pal.canvas(w);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);

    try t.expectEqualStrings("◇ Thought", try rowText(a, w, 2));
    try t.expectEqualStrings("  │ why", try rowText(a, w, 3));
}

test "status row: busy shows the running command or cooking verb, idle with no feedback takes no row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 80, 9);
    var editor: Editor = .{};
    try chrome.render(&view, a, w, &editor);
    try expectRule(w, 5); // the rule sits right under the transcript
    try t.expectEqualStrings("❯ Message Hanu… (/ for commands, /help for keys)", try rowText(a, w, 6));
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try chrome.render(&view, a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), "… (↓ 0 tokens) · Esc to interrupt"));
    try t.expectEqualStrings("❯ Queue another message…", try rowText(a, w, 6));
    try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "zig build test --summary all" } } });
    try projection.update(&view, .{ .tool_started = "x" });
    try chrome.render(&view, a, w, &editor);
    const row = try rowText(a, w, 4);
    try t.expect(mem.endsWith(u8, row, "… (↓ 0 tokens) · Esc to interrupt"));
    for ([_][]const u8{ "^O", "^P", "/context", "↑", "End" }) |bad| try t.expect(mem.find(u8, row, bad) == null);
    // A short inline window has room only for the lines-above marker.
    const short = try testWindow(a, 80, 7);
    try chrome.render(&view, a, short, &editor);
    try t.expect(mem.find(u8, try rowText(a, short, 0), "lines above") != null);
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| {
        view.lang = lang;
        try chrome.render(&view, a, short, &editor);
        const marker = try rowText(a, short, 0);
        try t.expect(mem.find(u8, marker, "上方") != null and mem.find(u8, marker, "lines above") == null);
    }
    view.lang = .en;
    try chrome.render(&view, a, short, &editor);
    try t.expect(mem.find(u8, try rowText(a, short, 2), " zig build test (↓ ") != null);
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try projection.update(&view, .{ .status = .idle });
    try chrome.render(&view, a, w, &editor);
    try expectRule(w, 5);
    try view.showFeedback("copied 3 chars");
    try chrome.render(&view, a, w, &editor);
    try t.expect(mem.find(u8, try rowText(a, w, 4), "copied 3 chars") != null);
}

test "status keeps the verb while the group shows a command, even during the hold" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 100, 10);
    for ([_]bool{ false, true }) |fullscreen| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .reduced_motion = true };
        view.ui.fullscreen = fullscreen;
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try chrome.render(&view, a, w, &.{});
        const verb = try rowText(a, w, 5);
        for ([_][]const u8{ "cargo test -p foo", "ls -la", "echo this command is longer than forty columns", "pwd" }, 0..) |cmd, i| {
            try projection.update(&view, .{ .tool_call = .{ .call_id = cmd, .args = .{ .command = cmd } } });
            try projection.update(&view, .{ .tool_started = cmd });
            // Keep the previous command for the last frame only.
            view.ui.hint_call.at = if (i == 3) view.now() else view.now() - transcript.hint_ms;
            try chrome.render(&view, a, w, &.{});
            const shown = if (i == 3) view.callAt(i - 1).cmd else cmd;
            try t.expectEqualStrings(try a.print("  ⎿  $ {s}", .{shown}), try rowText(a, w, 1));
            try t.expectEqualStrings(verb, try rowText(a, w, 5));
            try projection.update(&view, .{ .tool_summary = .{ .id = cmd, .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 5 } });
        }
    }
}

test "plan retires only at turn end; identical reads never resurrect it and Progress keeps its stamps" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (std.enums.values(m.Language)) |lang| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        const label = @import("i18n.zig").of(lang).turn.plan;
        const pending = "- [x] read\n  - [ ] next\n";
        try view.todo.update(a, pending, 0);
        try projection.update(&view, .{ .status = .idle });
        const idle = try chatText(a, &view, &.{}, 80);
        try t.expect(mem.find(u8, idle, "1/2 ·   ○ next") != null and mem.count(u8, idle, "Ctrl+T") == 1);
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try projection.update(&view, .{ .status = .{ .done = .{} } });
        try t.expectEqual(null, mem.find(u8, view.blocks.items[0].doc.text.items, label)); // the dock keeps an open plan
        try t.expectEqual(1, Dock.layout(12, &view, 100, 1).plan);
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        const finished = "- [x] read\n  - [x] next\n";
        try view.todo.update(a, finished, 50_000);
        const d = Dock.layout(12, &view, 100, 1);
        try t.expectEqual(1, d.rows);
        const w = try testWindow(a, 100, 12);
        try d.paint(&view, a, w, 51_000);
        try t.expectEqual(view.palette().success, w.readCell(9, d.top).?.style.fg);
        try projection.update(&view, .{ .status = .{ .done = .{} } });
        const summary = view.blocks.items[1].doc.text.items;
        try t.expect(mem.startsWith(u8, summary, "◒ ") and mem.endsWith(u8, summary, try a.print(" · {s} 2/2 ✓", .{label})));
        try t.expectEqual(0, Dock.layout(12, &view, 100, 1).rows);
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try view.todo.update(a, finished, 77_000);
        try t.expectEqual(0, Dock.layout(12, &view, 100, 1).rows);
        try t.expect(mem.find(u8, try chatText(a, &view, &.{}, 80), "todo 2/2") == null);
        const progress = try (@import("panel/progress.zig"){}).lines(a, &view, 78_000);
        try t.expectEqual(2, progress.list[0].todo.?.done());
        try t.expectEqual(50_000, view.todo.items.items[1].ended.?);
        try projection.update(&view, .{ .status = .{ .done = .{} } });
        try t.expect(mem.find(u8, view.blocks.items[2].doc.text.items, "2/2") == null);
        try view.todo.update(a, pending, 80_000);
        try t.expectEqual(1, Dock.layout(12, &view, 100, 1).rows);
    }
}

test "plan and background share four rows at 100 columns, stack at 99, and use full width alone" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low", .status = .working };
    const plan = "- [x] old\n- [x] latest\n  - [>] work\n\t- [ ] next\n- [ ] later";
    try view.todo.update(a, plan, 0);
    const w = try testWindow(a, 100, 16);
    const pal = view.palette();
    const alone = Dock.layout(12, &view, 100, 2);
    try t.expect(alone.rows == 4 and alone.bg == 0);
    try alone.paint(&view, a, w, 18_000);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 8), "Ctrl+T"));
    try t.expectEqualStrings("  ✓ latest", try rowText(a, w, 9));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 10), "    ▸ work") and mem.endsWith(u8, try rowText(a, w, 10), "18s"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 11), "    ○ next") and mem.endsWith(u8, try rowText(a, w, 11), "+1 more"));
    for ([_]struct { u16, u16, v.Color }{ .{ 2, 9, pal.success }, .{ 4, 9, pal.muted }, .{ 4, 10, pal.focus }, .{ 6, 10, pal.text }, .{ 99, 10, pal.focus }, .{ 4, 11, pal.muted }, .{ 6, 11, pal.subtle }, .{ 99, 11, pal.muted }, .{ 8, 8, pal.focus }, .{ 19, 8, pal.border } }) |c| try t.expectEqual(c[2], w.readCell(c[0], c[1]).?.style.fg);
    try t.expect(w.readCell(6, 10).?.style.bold);
    view.tasks = fourTasks();
    for ([_]u16{ 100, 99 }) |width| {
        const d = Dock.layout(12, &view, width, 2);
        try t.expectEqual(width == 100, d.split);
        try t.expectEqual(if (width == 100) @as(u16, 4) else 5, d.rows);
        const screen = theme.strip(w, 0, width);
        try chrome.render(&view, a, screen, &.{});
        const top = try rowText(a, screen, d.top);
        try t.expect(mem.startsWith(u8, top, "  Plan  "));
        try t.expect(mem.find(u8, try rowText(a, screen, d.top - 1), "todo") == null);
        const head = try rowText(a, screen, if (d.split) d.top else d.top + 2);
        try t.expect(mem.find(u8, head, "Background  4 running · +") != null and mem.endsWith(u8, head, "Ctrl+T"));
        if (d.split) {
            try t.expectEqual(2, mem.count(u8, top, "Ctrl+T"));
            for (8..12) |y| {
                const divider = w.readCell(47, @intCast(y)).?;
                try t.expectEqualStrings("│", divider.char.grapheme);
                try t.expectEqual(pal.border, divider.style.fg);
            }
        } else try t.expect(mem.find(u8, try rowText(a, screen, d.top + 1), "▸ work") != null);
        var rules: usize = 0;
        for (0..16) |y| rules += @intFromBool(mem.startsWith(u8, try rowText(a, screen, @intCast(y)), "────"));
        try t.expectEqual(2, rules);
    }
    try chrome.render(&view, a, w.child(.{ .height = 6 }), &.{});
    const status = try rowText(a, w, 1);
    try t.expect(mem.endsWith(u8, status, "bg 4 · todo 2/5") and mem.find(u8, status, "work") == null);
    try view.todo.update(a, "- [x] a\n- [>] b\n- [ ] c", 5000);
    view.tasks = @splat(null);
    const full = Dock.layout(12, &view, w.width, 2);
    pal.canvas(w);
    try full.paint(&view, a, w, 19_000);
    try t.expectEqualStrings("  ○ c", try rowText(a, w, 11));
    try view.todo.update(a, "", 6000);
    try t.expectEqual(0, Dock.layout(12, &view, w.width, 2).rows);
}

test "edit divider wraps facts and uses the warning color for each kind of changed history" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const screen = try testWindow(a, 120, 16);
    for ([_]m.EditSummary{ .{}, .{ .users_removed = 1 }, .{ .users_added = 1 }, .{ .tools_altered = 1 } }, 0..) |change, i| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
        var edit = change;
        edit.before_bytes = 456;
        edit.after_bytes = 87;
        edit.before_rows = 8;
        edit.after_rows = 3;
        edit.after_notes = 1;
        try projection.update(&view, .{ .context_edited = edit });
        for ([_]u16{ 120, 31 }) |width| {
            const w = theme.strip(screen, 0, width);
            view.palette().canvas(w);
            try transcript.paint(&view, &view.ui.chat, a, w, 0);
            var text: Bytes = .empty;
            for (0..view.blocks.items[0].lines()) |y| {
                const line = try rowText(a, w, @intCast(y));
                var it = v.unicode.graphemeIterator(line);
                while (it.next()) |g| {
                    if (mem.eql(u8, g.bytes(line), "─") or mem.eql(u8, g.bytes(line), " ")) continue;
                    try t.expectEqual(if (i == 0) view.palette().muted else view.palette().warning, w.readCell(theme.width(line[0..g.start]), @intCast(y)).?.style.fg);
                    try text.appendSlice(a, g.bytes(line));
                }
            }
            try t.expectEqual(i != 0, mem.find(u8, text.items, "check/context") != null);
            try t.expect(mem.find(u8, text.items, "contextedited·bytes456→87·rows8→3·notes1") != null);
            if (i != 0) try t.expect(mem.find(u8, text.items, ([_][]const u8{ "usersremoved1", "added1", "toolsaltered1" })[i - 1]) != null);
        }
    }
}

test "narrow status drops the timer then counters before hints" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "high" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .reasoning = &@as([4800]u8, @splat('a')) });
    const w = try testWindow(a, 120, 4);
    const tick = view.began + 12000;
    try chrome.statusLine(&view, a, w, 0, tick, .{}, .{});
    const wide = try rowText(a, w, 0);
    const tail = "↓ ~1.2k tokens · thinking with high effort) · Esc to interrupt";
    try t.expect(mem.endsWith(u8, wide, "… (12s · " ++ tail));
    const short = theme.strip(w, 0, theme.width(wide) - 1);
    try chrome.statusLine(&view, a, short, 1, tick, .{}, .{});
    try t.expect(mem.endsWith(u8, try rowText(a, short, 1), "… (" ++ tail));
    const narrow = theme.strip(w, 0, 60);
    try chrome.statusLine(&view, a, narrow, 2, tick, .{}, .{});
    const cut = try rowText(a, narrow, 2);
    try t.expect(mem.endsWith(u8, cut, "… · Esc to interrupt"));
    try projection.update(&view, .{ .text = "ok" });
    try chrome.statusLine(&view, a, w, 3, tick, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 3), "thought for ") != null);
}

test "live estimates yield to each measured response, without carrying usage into the next turn" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "high" };
    const w = try testWindow(a, 120, 4);
    try projection.update(&view, .{ .budget = .{ .usage = .{ .turn = 4, .output = 500 } } });
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    const verb = view.turn.verb;
    try projection.update(&view, .{ .reasoning = "abcdefgh" });
    view.turn.thinking_since = view.now() - 3100;
    try projection.update(&view, .{ .reasoning_done = "abcdefgh" });
    try chrome.statusLine(&view, a, w, 0, view.began + 4000, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 0), "(↓ ~2 tokens · thought for 3s)") != null);
    try projection.update(&view, .{ .budget = .{ .usage = .{ .turn = 5, .output = 600 } } });
    try projection.update(&view, .{ .text = "next" });
    try chrome.statusLine(&view, a, w, 1, view.began + 5000, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 1), "(5s · ↓ ~101 tokens · thought for 3s)") != null);
    try projection.update(&view, .{ .budget = .{ .usage = .{ .turn = 6, .output = 1700 } } });
    try projection.update(&view, .{ .bg_count = 2 });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    const summary = view.blocks.items[view.blocks.items.len - 1].doc.text.items;
    try t.expectEqual(verb, view.turn.verb);
    try t.expect(mem.endsWith(u8, summary, " · 1.2k tokens"));
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try chrome.statusLine(&view, a, w, 2, view.began, .{}, .{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 2), "… (↓ 0 tokens) · Esc to interrupt"));
}

test "a cancelled turn says so once, in the chat and without the command" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "nterrupted", "已中斷", "已中断" }) |lang, word| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        var editor: Editor = .{};
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .calls = &.{} } });
        try projection.update(&view, .{ .status = .idle });
        const shown = try mem.concat(a, u8, &.{ try mem.join(a, "\n", try committedRows(a, &view, 80)), try chatText(a, &view, &editor, 80) });
        try t.expectEqual(1, mem.count(u8, shown, word));
        try t.expectEqual(null, mem.find(u8, shown, "/cancel"));
    }
}

test "unmeasured Chat output stays estimated across commits, even with measured siblings" {
    const t = std.testing;
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "high" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .text = "abcdefgh" });
    try projection.update(&view, .{ .budget = view.budget.measured(.{}) });
    try projection.update(&view, .{ .answer = "abcdefgh" });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expect(mem.endsWith(u8, view.blocks.items[view.blocks.items.len - 1].doc.text.items, " · ~2 tokens"));
    try t.expectEqual(0, view.budget.usage.output);

    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .reasoning = "why" });
    try projection.update(&view, .{ .budget = view.budget.measured(.{}) });
    try projection.update(&view, .{ .text = "ok" });
    try projection.update(&view, .{ .budget = view.budget.measured(.{ .output = 9 }) });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expect(mem.endsWith(u8, view.blocks.items[view.blocks.items.len - 1].doc.text.items, " · ~10 tokens"));
}

test "turn summaries count every call even for repeated reads and pluralize timeouts" {
    const t = std.testing;
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "high" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    for ([_][]const u8{ "a", "b" }) |id| {
        try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = "cat same" } } });
        try projection.update(&view, .{ .tool_summary = .{ .id = id, .output = "", .code = null, .timed_out = true, .failed = true, .bytes = 0, .ms = 1 } });
    }
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expect(mem.endsWith(u8, view.blocks.items[view.blocks.items.len - 1].doc.text.items, " · 2 calls · 2 timeouts"));
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .tool_summary = .{ .id = "c", .output = "", .code = null, .timed_out = true, .failed = true, .bytes = 0, .ms = 1 } });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expect(mem.endsWith(u8, view.blocks.items[view.blocks.items.len - 1].doc.text.items, " · 1 call · 1 timeout"));
}

test "working and retry steam in one cell and static states do not animate" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 110, 8);
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const expected = [_][]const u8{ "∼", "≈", "≋", "≈", "∼" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    for ([_]bool{ false, true }) |retry| {
        if (retry) try projection.update(&view, .{ .retrying = .{
            .epoch = .initial,
            .attempt = 2,
            .max_attempts = 3,
            .wait_ms = 5000,
            .reason = "drop",
        } });
        for (expected, 0..) |glyph, i| {
            const elapsed: i64 = @intCast(i * frame_ms);
            view.palette().canvas(w);
            try chrome.statusLine(&view, a, w, 6, view.began + elapsed, .{}, .{});
            const icon = w.readCell(0, 6).?;
            try t.expectEqualStrings(glyph, icon.char.grapheme);
            try t.expectEqual(1, icon.char.width);
            try t.expectEqual(1, theme.width(glyph));
            try t.expectEqual(view.palette().warning, icon.style.fg);
            try t.expectEqualStrings(glyph, kit.spin(elapsed + frame_ms - 1));
            const label = if (retry) " retry 2/3 in " else try a.print(" {s}…", .{@import("i18n.zig").of(.en).turn.live[view.turn.verb]});
            try t.expect(mem.startsWith(u8, try rowText(a, w, 6), try a.print("{s}{s}", .{ glyph, label })));
        }
        view.reduced_motion = true;
        for ([_]i64{ 0, frame_ms, 5 * frame_ms }) |elapsed| {
            try chrome.statusLine(&view, a, w, 6, view.began + elapsed, .{}, .{});
            try t.expectEqualStrings("≋", w.readCell(0, 6).?.char.grapheme);
        }
        view.reduced_motion = false;
    }
    for ([_]m.ProgramStatus{ .idle, .{ .done = .{} }, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }, [_][]const u8{ "", "", "▲ blocked", "▲ error" }) |state, label| {
        try projection.update(&view, .{ .status = state });
        for ([_]i64{ 0, frame_ms, 1900 }) |tick| {
            view.palette().canvas(w);
            try chrome.statusLine(&view, a, w, 6, view.began + tick, .{}, .{});
            const row = try rowText(a, w, 6);
            try t.expect(if (label.len == 0) row.len == 0 else mem.startsWith(u8, row, label));
        }
    }
}

test "a retry wait counts whole seconds down to one" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 110, 8);
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .retrying = .{ .epoch = .initial, .attempt = 9, .max_attempts = 11, .wait_ms = 1, .reason = "drop" } });
    view.retry_at = 100_000;
    for ([_]i64{ 64_539, 64_000, 99_999, 100_000, 100_500, 35_000 }, [_][]const u8{ "36s", "36s", "1s", "1s", "1s", "1m 5s" }) |tick, left| {
        view.palette().canvas(w);
        try chrome.statusLine(&view, a, w, 6, tick, .{}, .{});
        try t.expect(mem.find(u8, try rowText(a, w, 6), try a.print(" retry 9/11 in {s} (", .{left})) != null);
    }
    view.lang = .@"zh-TW";
    view.palette().canvas(w);
    try chrome.statusLine(&view, a, w, 6, 64_539, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "重試 9/11 再過 36 秒 (") != null);
}

test "a new provider connection adds no line to the chat" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var view: View = .{ .a = ar.allocator(), .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .user = "hi" });
    const before = view.blocks.items.len;
    for (1..4) |seq| try projection.update(&view, .{ .link_state = .{ .name = "ws", .seq = seq } });
    try t.expectEqual(before, view.blocks.items.len);
    try t.expectEqualStrings("ws", view.wire); // `/context` still names the connection
    try t.expectEqual(3, view.seq);
}

test "selection restores soft wraps and hard breaks, never rails, Markdown markup or Bash frames" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const prompt = "one   two   three   four   five\n\nnext";
    const body = "http://example.test/a/very/long/path\n│ literal";
    try projection.update(&view, .{ .user = "Start" });
    try projection.update(&view, .{ .user = prompt });
    try projection.update(&view, .{ .reasoning = "thinking" });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "a", .args = .{ .command = "echo hi" } } });
    try projection.update(&view, .{ .tool_summary = .{
        .id = "a",
        .output = body,
        .code = 0,
        .failed = false,
        .bytes = body.len,
        .ms = 1,
    } });
    try projection.update(&view, .{ .answer = "## A heading\nalpha   **change** and [label](./foo) beta\n```zig\n  abcdefghijklmnopqrstuvwxyz\n```" });
    for ([_]u16{ 16, 20, 28, 45 }) |width| {
        const win = try testWindow(a, width, 80);
        try transcript.viewer(&view, &view.ui.transcript, a, win);
        const span: Selection.Range = .{ .focus = .{ .row = 0, .col = 0 }, .anchor = .{ .row = view.ui.transcript.selection.port.total - 1, .col = width - 1 } };
        const result = try span.extract(a, view.rows(&view.ui.transcript));
        try t.expectEqualStrings("Start\n" ++ prompt ++ "\nthinking\necho hi\n" ++ body ++ "\nA heading\nalpha   change and label beta\n  abcdefghijklmnopqrstuvwxyz", result.items);
    }
}

test "invalid links keep heading and quote colors; explicit Chinese punctuation stays in the URI" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 70, 10);
    const url = "https://example.test/docs";
    try projection.update(&view, .{ .answer = "# [x](unsupported:x)\n> [y](unsupported:y)\n[z](" ++ url ++ "。) " ++ url ++ "。，；：！？）】》」" });
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    const h = w.readCell(2, 0).?;
    const q = w.readCell(4, 1).?;
    try t.expect(h.style.bold and q.style.italic and h.style.ul_style == .off and q.style.ul_style == .off);
    try t.expectEqual(view.palette().accent, h.style.fg);
    try t.expectEqual(view.palette().subtle, q.style.fg);
    try t.expectEqualStrings(url ++ "%E3%80%82", w.readCell(2, 2).?.link.uri);
    try t.expectEqualStrings(url, w.readCell(4, 2).?.link.uri);
    try t.expectEqual(view.palette().link, w.readCell(2, 2).?.style.fg);
    try t.expectEqual(.single, w.readCell(2, 2).?.style.ul_style);
}

test "only intact hc envelopes get a label; projected paths and full URL stay aligned" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer view.deinit();
    const url = "https://example.org/very/long/absolute/path/with/many/segments/index.html";
    const body = "See /var/data/a/really/long/directory/name/and/even/more/segments/a1/brief.md\n" ++ url;
    const request = "<hc from=\"t86\">" ++ body ++ "</hc>";
    try projection.update(&view, .{ .user = request });
    try projection.update(&view, .{ .user = "literal " ++ request });
    try projection.update(&view, .{ .user = request ++ " trailing" });
    try projection.update(&view, .{ .user = "<hc from=\"a\">x</hc><hc from=\"b\">y</hc>" });
    const win = try testWindow(a, 108, 23);
    try transcript.paint(&view, &view.ui.chat, a, win, 0);
    try t.expectEqualStrings(request, view.blocks.items[0].original_user.?);
    for (view.blocks.items[1..]) |b| try t.expect(b.original_user == null);
    try t.expectEqualStrings("❯ hc:t86  See …/a1/brief.md", try rowText(a, win, 0));
    try t.expectEqualStrings(url, win.readCell(2, 1).?.link.uri);
    const span: Selection.Range = .{ .anchor = .{ .row = 0, .col = 14 }, .focus = .{ .row = 0, .col = 26 } };
    try t.expectEqualStrings("…/a1/brief.md", (try span.extract(a, view.rows(&view.ui.chat))).items);
}

test "tail edge drag copies identical cells across intermediate frames, hard and running" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ false, true }) |hard| for ([_]bool{ false, true }) |paint| {
        var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
        const vp = if (hard) &view.ui.chat else &view.ui.transcript;
        const win = try testWindow(a, 40, if (hard) 3 else 6);
        const text = if (hard) "1\n2\n3\n4\n5\n6\n7\n8" else "6\n7\n8";
        try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "cmd" } } });
        try projection.update(&view, .{ .tool_started = "x" });
        if (hard) try projection.update(&view, .{ .tool_summary = .{
            .id = "x",
            .output = text,
            .code = null,
            .timed_out = true,
            .failed = true,
            .ms = 1,
            .bytes = text.len,
        } }) else try projection.update(&view, .{ .tool_preview = .{
            .id = "x",
            .text = text,
            .total = text.len,
        } });
        if (hard) try transcript.paint(&view, vp, a, win, 0) else try transcript.viewer(&view, vp, a, win);
        const top = vp.selection.port.y;
        _ = try transcript.mouse(&view, vp, .{ .row = top + 1, .col = 5, .kind = .press, .button = .left });
        _ = try transcript.mouse(&view, vp, .{ .row = top, .col = 5, .kind = .drag, .button = .left });
        if (paint) {
            if (hard) try transcript.paint(&view, vp, a, win, 1000) else try transcript.viewer(&view, vp, a, win);
        }
        _ = try transcript.mouse(&view, vp, .{ .row = top, .col = 5, .kind = .release, .button = .left });
        // The top edge scrolls back one row, revealing the header in the viewer.
        try t.expectEqualStrings(try proto.clipboard(a, if (hard) "5\n6\n7" else "cmd\n6\n7"), view.pending.items);
    };
}

test "a long reason keeps the wait on an 80-column status row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 80, 1);
    try projection.update(&view, .{ .status = .{ .@"error" = .{ .msg = "http 429, retry after 46m18s: " ++ @as([80]u8, @splat('x')) } } });
    for ([_]m.Language{ .en, .@"zh-TW" }, [_][]const u8{ "error Too many requests, retry after 46m18s: xx", "請求過多，46m18s 後可重試：xx" }) |lang, want| {
        view.lang = lang;
        try chrome.statusLine(&view, a, w, 0, view.began, .{}, .{});
        try t.expect(mem.find(u8, try rowText(a, w, 0), want) != null);
    }
}

test "a 50-column status row shows the whole wait, and the words when there is none" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 50, 1);
    for ([_][4][]const u8{
        .{ "http 429, retry after 2880m0s", "error Too many requests, retry after 2880m0s", "錯誤 請求過多，2880m0s 後可重試", "错误 请求过多，2880m0s 后可重试" },
        .{ "http 429", "error Too many requests (429)", "錯誤 請求過多（429）", "错误 请求过多（429）" },
    }) |case| {
        try projection.update(&view, .{ .status = .{ .@"error" = .{ .msg = case[0] } } });
        for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, case[1..]) |lang, want| {
            view.lang = lang;
            try chrome.statusLine(&view, a, w, 0, view.began, .{}, .{});
            const row = try rowText(a, w, 0);
            try t.expect(mem.find(u8, row, want) != null);
            try t.expect(mem.find(u8, row, "…") == null);
        }
    }
}

test "durable status survives feedback, narrow states, raw TAB cursor and core digits" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 90, 11);
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .retrying = .{
        .epoch = .initial,
        .attempt = 2,
        .max_attempts = 5,
        .wait_ms = 1000,
        .reason = "transient",
    } });
    try view.note("auto-retry on");
    view.queued = 4;
    try chrome.statusLine(&view, a, theme.strip(w, 0, 24), 6, view.began, .{}, .{});
    const row = try rowText(a, w, 6);
    try t.expect(mem.find(u8, row, "retry") != null and mem.endsWith(u8, row, "steer 4"));
    try view.showFeedback("copied 2 chars");
    try projection.update(&view, .{ .tool_summary = .{
        .id = "a",
        .output = "",
        .code = null,
        .failed = true,
        .bytes = 0,
        .ms = 0,
    } });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    try t.expectEqual(0, view.feedback.items.len);
    try view.showFeedback("copied 3 chars");
    try chrome.render(&view, a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "copied 3 chars") != null);
    try t.expect(mem.endsWith(u8, view.blocks.items[view.blocks.items.len - 1].doc.text.items, " · 1 no exit"));

    try projection.update(&view, .{ .status = .{ .@"error" = .{ .msg = "lost" } } });
    try view.note("theme: mist");
    try chrome.render(&view, a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "error lost") != null);
    // Beside an answer that does not fit, a long error keeps its first words.
    try projection.update(&view, .{ .status = .{ .@"error" = .{ .msg = "cannot reach the gateway at a long address" } } });
    try view.note("Unknown command: /cofnig · similar: /config");
    view.queued = 0;
    const slim = try testWindow(a, 60, 1);
    try chrome.statusLine(&view, a, slim, 0, view.began, .{}, .{});
    const both = try rowText(a, slim, 0);
    try t.expect(mem.find(u8, both, "error") != null and mem.endsWith(u8, both, "similar: /config"));
    try view.notify(.exit_again);
    try chrome.statusLine(&view, a, slim, 0, view.began, .{}, .{});
    try t.expect(mem.endsWith(u8, try rowText(a, slim, 0), view.words().exit_again));
    var ed: Editor = .{};
    try ed.remember(a, "a\tb");
    _ = try ed.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try chrome.render(&view, a, w, &ed);
    try t.expectEqual(8, w.screen.cursor.col);
    view.budget = .{ .last_in = 150200, .capacity = 922000 };
    const narrow = theme.strip(w, 0, 12);
    try chrome.render(&view, a, narrow, &.{});
    try t.expectEqualStrings("◆ ctx ~16%", try rowText(a, narrow, 10));

    view.budget.last_stale = true;
    view.budget.file.bytes = 123;
    try chrome.render(&view, a, theme.strip(w, 0, 16), &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 10), "123 B/8 MiB") != null);
}

test "sparse live starts and sealed replay agree on command, alert ordinal and last result" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "first" } }, .{ .call_id = "b", .args = .{ .command = "second" } } };
    const w = try testWindow(a, 80, 9);
    for ([_][]const usize{ &.{1}, &.{ 1, 0 }, &.{}, &.{} }, 0..) |ready, case| {
        // Each call its own cell, as the Ctrl+O view shows them.
        var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .ui = .{ .chat = .{ .surface = .chat, .fold = .expanded } } };
        if (case == 3) try projection.restoreNode(&view, a, .{ .model_turn = .{ .tool_calls = &calls } });
        for (ready) |i| try projection.update(&view, .{ .tool_call = calls[i] });
        for (calls, 0..) |call, i| {
            if (case != 3) {
                try projection.update(&view, .{ .tool_call = call });
                try projection.update(&view, .{ .tool_started = call.call_id });
            }
            try projection.restoreNode(&view, a, .{ .tool_exec = .{
                .call_id = call.call_id,
                .exit_code = if (i == 0) 0 else 7,
                .head_tail_output = if (i == 0) "A" else "B",
            } });
        }
        try transcript.paint(&view, &view.ui.chat, a, w, 0);
        try t.expectEqualStrings("● Bash(first)", try rowText(a, w, 0));
        try t.expectEqualStrings("● Bash(second)", try rowText(a, w, 3));
        try t.expectEqualStrings("  ⎿  exit 7", try rowText(a, w, 4));
        try t.expectEqualStrings("     B", try rowText(a, w, 5));
        try t.expect(try view.copyBash() == null);
        try t.expectEqualStrings(try proto.clipboard(a, "B"), view.pending.items);
    }
}

test "one visible row excludes a call below it and narrow labels keep their facts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .user = "request" });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "a", .args = .{ .command = "first" } } });
    try projection.update(&view, .{ .tool_ready = "a" });
    try projection.update(&view, .{ .user = "next" });
    const w = try testWindow(a, 16, 6);
    view.ui.chat.home();
    try transcript.paint(&view, &view.ui.chat, a, w.child(.{ .height = 1 }), 0);
    transcript.scroll(&view, &view.ui.chat, 1);
    try t.expect(transcript.visibleCall(&view, &view.ui.chat) == null);
    view.ui.chat.end();
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    try t.expectEqualStrings("○ Bash(first)", try rowText(a, w, 2));
    view.blocks.items[1].state = .not_started;
    view.palette().canvas(w);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    try t.expectEqualStrings("  ⎿  not started", try rowText(a, w, 3));
    view.blocks.items[1].state = .ok;
    view.blocks.items[1].log_incomplete = true;
    try @import("panel/picker.zig").logRow(&view, a, w, 5, 0, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 5), "!OK") != null);
}

test "a log line is painted by its level: warning, error, or muted" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = view.palette();
    const Case = struct { level: std.log.Level, text: []const u8, fg: v.Color };
    for ([_]Case{
        .{ .level = .warn, .text = "warning: API unconfirmed; assuming Responses", .fg = pal.warning },
        .{ .level = .err, .text = "error: background shutdown: Canceled", .fg = pal.@"error" },
        .{ .level = .info, .text = "info: fixture", .fg = pal.muted },
    }) |case| {
        view.clearHistory();
        try view.logLine(.{ .level = case.level, .text = case.text });
        const w = try testWindow(a, 80, 4);
        try transcript.paint(&view, &view.ui.chat, a, w, 0);
        try t.expectEqualStrings("▲", w.readCell(0, 0).?.char.grapheme);
        try t.expectEqual(case.fg, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(case.fg, w.readCell(2, 0).?.style.fg);
        try t.expectEqualStrings(case.text, mem.trimEnd(u8, try rowText(a, theme.strip(w, 2, 78), 0), " "));
    }
}

test "usage rows own their names until history is cleared or the view closes" {
    const t = std.testing;
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var name = "first".*;
    const node: m.EventNode = .{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .model_turn = .{ .model = &name } } };
    try projection.includeUsage(&view, &node);
    name = "other".*;
    try t.expectEqualStrings("first", view.usage_rows.items[0].model);
    view.clearHistory();
    try projection.includeUsage(&view, &node);
    try t.expectEqual(1, view.usage_rows.items.len);
    try t.expectEqualStrings("other", view.usage_rows.items[0].model);
}

test "startup notices sit under the header, indented like other cells, once" {
    const t = std.testing;
    const Observer = struct {
        fn tasks(_: *anyopaque, _: rt.TaskViews) void {}
        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const view: *View = @ptrCast(@alignCast(ptr));
            try projection.update(view, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const warning = "warning: API unconfirmed; assuming Responses";
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low", .ready = true, .notices = &.{.{ .level = .warn, .text = warning }} };
    defer view.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &view, .receive = Observer.receive, .tasks = Observer.tasks });
    defer r.deinit();
    try projection.restore(&view, &r);
    try t.expectEqual(.header, view.blocks.items[0].kind);
    try t.expectEqual(.effects, view.blocks.items[1].kind);
    try t.expectEqualStrings(warning, view.blocks.items[1].doc.text.items);
    const w = try testWindow(a, 120, 20);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    // The header and its gap, then the notice: the warning glyph, text at column 2.
    const y = cells.headerRows(120) + 1;
    try t.expectEqualStrings("▲", w.readCell(0, y).?.char.grapheme);
    try t.expectEqualStrings(warning, mem.trimEnd(u8, try rowText(a, theme.strip(w, 2, 118), y), " "));
    // A later restore rebuilds under a divider; the notice stays in scrollback only.
    // A cancel waiting on a task the restored session does not have waits no more.
    try view.stopping.put(t.allocator, .{ .epoch = 7, .call = 1, .op = 1 }, {});
    try projection.restore(&view, &r);
    for (view.blocks.items) |b| try t.expect(b.kind != .effects);
    try t.expectEqual(0, view.stopping.count());
}

test "lost live background receipt replaces working OSC and survives transient feedback until ack" {
    const t = std.testing;
    const Observer = struct {
        fn tasks(ptr: *anyopaque, rows: rt.TaskViews) void {
            const view: *View = @ptrCast(@alignCast(ptr));
            task_view.setTasks(view, rows) catch unreachable;
        }

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const view: *View = @ptrCast(@alignCast(ptr));
            try projection.update(view, e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var view: View = .{
        .a = t.allocator,
        .io = t.io,
        .host = "local",
        .model = "m",
        .effort = "low",
        .ready = true,
    };
    defer view.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &view, .receive = Observer.receive, .tasks = Observer.tasks });
    defer r.deinit();
    try rt.testWatches(&r, &.{"true"});
    try projection.restore(&view, &r);
    try t.expect(view.tasks[0].?.start_ms != null);
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    r.slots.get(0).?.awaitWorker();
    r.slots.get(0).?.result = null;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
    try t.expect(view.unknown_bg == 1 and view.status == .@"error");
    try t.expect(mem.find(u8, view.state_record.items, "state=error") != null and mem.endsWith(u8, view.pending.items, view.state_record.items));
    const receipt = view.blocks.items[view.blocks.items.len - 1];
    try t.expect(receipt.kind == .effects and mem.find(u8, receipt.doc.text.items, r.session.meta.pending_bg[0].id) != null);
    const unknown = view.tasks[0].?;
    try t.expect(unknown.state == .unknown and unknown.start_ms == null and unknown.timeout_s == 60 and unknown.command[0] == 0);
    view.tasks = @splat(null);
    try projection.restore(&view, &r);
    try t.expectEqualDeep(unknown, view.tasks[0].?);
    try view.note("theme: moon");
    const w = try testWindow(a, 90, 8);
    try chrome.statusLine(&view, a, w, 3, view.began, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 3), "effects unknown (0 + bg 1) · /ack-effects") != null);
    try r.post(.ack_effects);
    try r.drainCommands();
    try t.expect(view.tasks[0] == null);
    try projection.restore(&view, &r);
    try t.expect(view.tasks[0] == null);
    try t.expect(view.unknown_bg == 0 and view.status == .idle);
}

fn fourTasks() DockTasks {
    var tasks: DockTasks = @splat(null);
    for (&tasks, 0..) |*item, i| {
        item.* = .{
            .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) },
            .state = .running,
            .timeout_s = 300,
            .start_ms = 1000 + 1000 * @as(i64, @intCast(i)),
        };
        item.*.?.preview("echo 界");
    }
    return tasks;
}

test "dock ranks before clipping, keeps live slots stable, and never guesses unknown task data" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 108, 8);
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var list = archiveTasks();
    for (&list, [_]@FieldType(rt.TaskView, "state"){ .ready, .staged, .cancel_requested, .running, .unknown, .ready }, 0..) |*task, state, i| {
        task.slot = @intCast(i);
        task.state = state;
        task.progress = null;
        task.start_ms = @intCast((i + 1) * 1000);
    }
    list[4].preview("sensitive");
    try task_view.setTasks(&view, .{ .rows = &list, .total = list.len, .unknown = 1 });
    try t.expectEqual(.ready, view.window[0].state);
    try t.expect(task_view.taskTitle(&view, list[4].id) == null);
    const d = Dock.layout(6, &view, w.width, 1);
    try t.expectEqual(5, d.rows);
    const pal = view.palette();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    view.began = 9000;
    try d.paint(&view, a, w, 10_000);
    const head = try rowText(a, w, d.top);
    try t.expect(mem.startsWith(u8, head, "  Background  1 unknown") and mem.find(u8, head, "2 finished · +2 more") != null);
    for ([_]usize{ 4, 2, 3, 1 }, [_]v.Color{ pal.@"error", pal.warning, pal.focus, pal.subtle }, 2..) |i, color, row| {
        const y: u16 = @intCast(row);
        try t.expect(mem.find(u8, try rowText(a, w, y), try list[i].id.text(a)) != null);
        try t.expectEqual(color, w.readCell(2, y).?.style.fg);
    }
    const unknown = try rowText(a, w, 2);
    try t.expect(mem.startsWith(u8, unknown, "  ▲") and mem.endsWith(u8, unknown, "bg-12-3-5 unknown"));
    try t.expect(mem.find(u8, unknown, "sensitive") == null and mem.find(u8, unknown, "5s") == null);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 3), "cancel requested 7s/5m"));
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), "bg-12-3-4 6s/5m"));
    pal.canvas(w);
    try d.paint(&view, a, w, 11_000);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), "7s/5m"));
    view.tasks[1].?.cancel_staged = true;
    for ([_]m.ProgramStatus{ .{ .done = .{} }, .idle, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }) |status| {
        try projection.update(&view, .{ .status = status });
        pal.canvas(w);
        try d.paint(&view, a, w, 11_000);
        const running = try rowText(a, w, 4);
        try t.expect(mem.endsWith(u8, running, " running") and mem.find(u8, running, "waiting") == null);
        try t.expect(mem.endsWith(u8, try rowText(a, w, 3), "cancel staged"));
        pal.canvas(w);
        try d.paint(&view, a, w, 97_123);
        try t.expectEqualStrings(running, try rowText(a, w, 4));
        try t.expectEqualStrings(unknown, try rowText(a, w, 2));
    }
    try t.expect(view.pending.items.len == 0);
}

test "one row per task: output and compact size never move the clock or change height" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .status = .working, .tasks = fourTasks() };
    view.tasks[0].?.preview("zig build -Doptimize=ReleaseSafe with a very long command line to trim");
    view.tasks[1].?.state = .ready;
    view.tasks[2] = null;
    view.tasks[3] = null;
    const pal = view.palette();
    for ([_]u16{ 44, 80, 120 }) |cols| {
        const w = try testWindow(a, cols, 6);
        view.ui.tails[0] = .{};
        view.tasks[0].?.progress = .{};
        const d = Dock.layout(4, &view, cols, 1);
        try t.expectEqual(3, d.rows);
        try d.paint(&view, a, w, 10000);
        const before = try rowText(a, w, 2);
        try t.expect(mem.endsWith(u8, before, "bg-12-3-1 9s/5m") and mem.find(u8, before, "0 B") == null);
        try task_view.lastLine(a, &view.ui.tails[0].line, "\x1b[1mCompiling\x1b[0m a\r\x1b[1mCompiling\x1b[0m app (412/980)\n\n");
        view.ui.tails[0].id = view.tasks[0].?.id;
        view.tasks[0].?.progress = .{ .observed_bytes = 1_500_000, .saved_bytes = 1_500_000 };
        try t.expectEqual(d.rows, Dock.layout(4, &view, cols, 1).rows);
        pal.canvas(w);
        try d.paint(&view, a, w, 10000);
        const row = try rowText(a, w, 2);
        try t.expect(mem.startsWith(u8, row, "  ● zig") and mem.endsWith(u8, row, "bg-12-3-1 9s/5m"));
        try t.expectEqual(pal.text, w.readCell(4, 2).?.style.fg);
        try t.expectEqualStrings("●", w.readCell(2, 3).?.char.grapheme);
        try t.expectEqual(pal.muted, w.readCell(2, 3).?.style.fg);
        if (cols >= 80) {
            const at = mem.find(u8, row, "Compiling app").?;
            try t.expectEqual(pal.muted, w.readCell(theme.width(row[0..at]), 2).?.style.fg);
            try t.expect(mem.find(u8, row, "MiB") == null);
        }
    }
}

test "a task archive replaced by a FIFO without a writer never blocks the tail read" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    view.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, try view.tasks[0].?.id.text(a));
    try tmp.dir.createDirPath(t.io, std.fs.path.dirname(name).?);
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", name }, .cwd = .{ .dir = tmp.dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    task_view.refreshTails(&view, a, 5000);
    try t.expectEqualStrings("", task_view.taskTail(&view, view.tasks[0].?.id));
    try t.expectEqualStrings("", try task_view.followTask(&view, a, view.tasks[0].?.id, 5000));
}

test "task dock deduplicates visible counts and restores the status fallback without hiding steering or unknown effects" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .queued = 2 };
    const w = try testWindow(a, 108, 26);
    view.steering = queuedInputs();
    view.steering.len = 2;
    try chrome.render(&view, a, w, &.{});
    // Idle with every task and input in view: no status row repeats them.
    try t.expect(mem.startsWith(u8, try rowText(a, w, 15), "  Background  4 running"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 21), "› queued #2"));
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(16 + i)), try view.tasks[i].?.id.text(a)) != null);
    const short = w.child(.{ .height = 6 });
    try chrome.render(&view, a, short, &.{});
    try t.expect(mem.find(u8, try rowText(a, short, 1), "steer 2 · bg 4") != null);
    view.tasks[0].?.state = .unknown;
    try chrome.render(&view, a, short, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, short, 1), "▲ effects unknown (0 + bg 1)"));
    try chrome.render(&view, a, w, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 14), "▲ effects unknown (0 + bg 1)"));

    const narrow = theme.strip(short, 0, 24);
    try chrome.render(&view, a, narrow, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, narrow, 1), "▲ effects unknown"));
    try t.expect(mem.find(u8, try rowText(a, w, 14), "/ack-effects") == null);
    try t.expect(view.blocks.items.len == 0);
}

test "task dock collapses above the composer without covering a single transcript row on tiny screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try projection.update(&view, .{ .text = "Z" });
    const screen = try testWindow(a, 32, 9);
    for (1..33) |width| {
        const cols: u16 = @intCast(width);
        const strip = theme.strip(screen, 0, cols);
        for (1..10) |height| {
            const rows: u16 = @intCast(height);
            const w = strip.child(.{ .height = rows });
            try chrome.render(&view, a, w, &editor);
            const x: u16 = if (cols > 2) 2 else 0;
            const y = if (rows < 4) @min(1, rows - 1) else rows - 3;

            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis and w.screen.cursor.row == y and w.screen.cursor.col == @min(x + 1, cols - 1));
            if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 5) try expectRule(w, rows - 2);
            if (rows >= 6) try expectRule(w, y - 1);
            if (rows >= 7 and cols >= 16) {
                const heading = try rowText(a, w, if (cols < 19) y - 2 else 1);
                const want = if (cols < 19) "bg 4" else if (cols < 24) "Background  +" else "  Background";
                try t.expect(mem.startsWith(u8, heading, want));
            }
        }
    }
    try editor.set(a, "1\n2\n3\n4");
    try chrome.render(&view, a, screen, &editor);
    try t.expect(screen.screen.cursor.row == 6);
    try t.expect(mem.find(u8, try rowText(a, screen, 1), "+3 more") != null);
}

test "a title too wide for the dock leaves the task count on the status row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    view.tasks[0] = fourTasks()[0];
    for ([_]u16{ 9, 18 }) |cols| {
        const w = try testWindow(a, cols, 6);
        try chrome.render(&view, a, w, &.{});
        try t.expectEqualStrings("bg 1", try rowText(a, w, 1));
    }
    const w = try testWindow(a, 19, 6);
    try chrome.render(&view, a, w, &.{});
    try t.expectEqualStrings("Background  +1 more", try rowText(a, w, 1));
}

fn queuedInputs() rt.SteeringView {
    var q: rt.SteeringView = .{ .len = 16 };
    for (&q.items, 1..) |*item, id| {
        item.id = id;
        const sample = "https://example.invalid/queued";
        @memcpy(item.preview[0..sample.len], sample);
    }
    return q;
}

test "joint dock shows the editable tail only once and folds its two sections independently" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .steering = queuedInputs(), .queued = 16 };
    const w = try testWindow(a, 108, 26);
    try chrome.render(&view, a, w, &.{});
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(15 + i)), try view.tasks[i].?.id.text(a)) != null);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 19), "│ queued +13 #14"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 20), "│ queued #15"));
    const tail = try rowText(a, w, 21);
    try t.expect(mem.startsWith(u8, tail, "› queued #16  https://") and mem.endsWith(u8, tail, "Alt+↑ edit"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 14), "  Background  4 running"));
    try t.expectEqualStrings("", try rowText(a, w, 13)); // no status row
    for (19..22) |y| {
        for (0..108) |x| try t.expect(w.readCell(@intCast(x), @intCast(y)).?.link.uri.len == 0);
        _ = try transcript.mouse(&view, &view.ui.chat, .{ .row = @intCast(y), .col = 24, .kind = .press, .button = .left });
        _ = try transcript.mouse(&view, &view.ui.chat, .{ .row = @intCast(y), .col = 30, .kind = .release, .button = .left });
        try t.expect(view.ui.chat.selection.press == null and view.ui.chat.selection.range == null);
    }
    view.steering.held = true;
    try chrome.render(&view, a, w.child(.{ .height = 7 }), &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 2), "› paused +15 #16"));
    try t.expect(mem.find(u8, try rowText(a, w, 1), "steer 16") == null);

    const short = w.child(.{ .height = 6 });
    try chrome.render(&view, a, short, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 1), "steer 16 paused · bg 4") != null);
    for (&view.tasks) |*entry| entry.*.?.state = .unknown;
    try chrome.render(&view, a, short, &.{});
    const warn = try rowText(a, w, 1);
    try t.expect(mem.find(u8, warn, "effects unknown (0 + bg 4) · /ack-effects") != null and mem.count(u8, warn, "bg 4") == 1);
    view.tasks[1].?.state = .running;
    try chrome.render(&view, a, short, &.{});
    const mixed = try rowText(a, w, 1);
    try t.expect(mem.find(u8, mixed, "+ bg 3)") != null and mem.find(u8, mixed, " · bg 1") != null);
    try t.expect(view.blocks.items.len == 0 and view.pending.items.len == 0);
}

test "joint dock 1 to 9 rows by 1 to 32 columns preserves cursor and last transcript row with multiline editors" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .steering = queuedInputs(), .queued = 16 };
    const screen = try testWindow(a, 108, 26);
    try view.todo.update(a, "- [>] work\n- [ ] next", 1);
    try projection.update(&view, .{ .text = "Z" });
    var editor: Editor = .{};
    for ([_][]const u8{ "X", "a\nX", "a\nb\nX", "a\nb\nc\nX" }, 1..) |text, n| {
        try editor.set(a, text);
        try chrome.render(&view, a, screen, &editor);
        try t.expect(mem.startsWith(u8, try rowText(a, screen, @intCast(22 - n)), "› queued #16"));
        for (1..33) |width| for (1..10) |height| {
            _ = frame.reset(.retain_capacity);
            const cols: u16 = @intCast(width);
            const rows: u16 = @intCast(height);
            const w = theme.strip(screen, 0, cols).child(.{ .height = rows });
            try chrome.render(&view, frame.allocator(), w, &editor);
            if (height >= 2) try t.expect(view.ui.live_top >= 1);
            if (width == 32 and height == 6 and n == 1) {
                const status = try rowText(frame.allocator(), w, 1);
                try t.expectEqualStrings("steer 16 · bg 4 · todo 0/2", status);
            }
            const x: u16 = if (cols > 2) 2 else 0;
            const y = if (rows < 4) @min(1, rows - 1) else rows - 3;
            try t.expect(w.screen.cursor_vis and w.screen.cursor.row == y and w.screen.cursor.col == @min(x + 1, cols - 1));
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 5) try expectRule(w, rows - 2);
        };
    }
}

test "the short unknown warning fits at 22 to 24 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const screen = try testWindow(a, 24, 1);
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for ([_]bool{ false, true }) |bg| {
        view.unknown_effects = @intFromBool(!bg);
        for ([_]u16{ 22, 23, 24 }) |cols| {
            const w = theme.strip(screen, 0, cols);
            view.palette().canvas(w);
            try chrome.statusLine(&view, a, w, 0, 0, .{ .count = @intFromBool(bg), .unknown = @intFromBool(bg) }, .{});
            const text = try rowText(a, w, 0);
            try t.expect(mem.startsWith(u8, text, "▲ unknown /ack-effects"));
        }
    }
}

fn committedText(a: A, view: *View) ![]const u8 {
    const w = try testWindow(a, 40, 60);
    const n = try transcript.commitInto(view, a, w);
    var out: Bytes = .empty;
    for (0..n) |y| try out.print(a, "{s}\n", .{try rowText(a, w, @intCast(y))});
    return out.items;
}

test "inline: nothing commits before its batch is published, a same-head reconcile drops it, notices still commit" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .user = "first" });
    try projection.update(&view, .{ .reasoning_done = "why" });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo x" } } });
    try projection.update(&view, .{ .tool_started = "x" });
    try projection.update(&view, .{ .tool_summary = .{ .id = "x", .output = "x", .code = 0, .failed = false, .bytes = 1, .ms = 1 } });
    try t.expect(!transcript.committing(&view));
    try t.expectEqualStrings("", try committedText(a, &view));
    // Cancel: the runtime restores the same head. The blocks never commit.
    projection.dropUnpublished(&view);
    try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .calls = &.{} } });
    const notice = try committedText(a, &view);
    try t.expect(mem.find(u8, notice, "⎿") != null);
    for ([_][]const u8{ "first", "Bash(", "Thought" }) |gone| try t.expect(mem.find(u8, notice, gone) == null);
    // A published batch commits up to the report; a later answer is published too.
    try projection.update(&view, .{ .user = "second" });
    try projection.update(&view, .{ .text = "let me " });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "y", .args = .{ .command = "echo y" } } });
    try projection.update(&view, .{ .tool_started = "y" });
    try projection.update(&view, .{ .tool_summary = .{ .id = "y", .output = "y", .code = 0, .failed = false, .bytes = 1, .ms = 1 } });
    try t.expectEqualStrings("", try committedText(a, &view));
    try projection.update(&view, .{ .published = @fromBackingInt(2) });
    try projection.update(&view, .{ .answer = "let me " });
    const batch = try committedText(a, &view);
    for ([_][]const u8{ "❯ second", "◆ let me" }) |part| try t.expect(mem.find(u8, batch, part) != null);
    // The lone call waits: a call in the next batch could join it.
    try t.expect(mem.find(u8, batch, "Bash(") == null);
    try projection.update(&view, .{ .text = "do" });
    // The text closes it; the text itself still streams.
    try t.expectEqualStrings("● Bash(echo y)", (try committedRows(a, &view, 60))[0]);
    try t.expectEqualStrings("", try committedText(a, &view));
    try projection.update(&view, .{ .answer = "done." });
    try t.expect(mem.startsWith(u8, try committedText(a, &view), "◆ done."));
    try t.expect(!transcript.committing(&view));
    // The runtime reports `published` before the answer of the same batch:
    // the streamed cell is finished in place, not repeated.
    try projection.update(&view, .{ .user = "third" });
    try projection.update(&view, .{ .text = "once" });
    try projection.update(&view, .{ .published = @fromBackingInt(3) });
    // A paint between publication and the answer must not commit the preview.
    try t.expect(mem.find(u8, try committedText(a, &view), "◆ once") == null);
    try projection.update(&view, .{ .answer = "once, complete" });
    const answer = try committedText(a, &view);
    try t.expectEqual(1, mem.count(u8, answer, "◆ once"));
    try t.expect(mem.find(u8, answer, "◆ once, complete") != null);
    try projection.update(&view, .{ .user = "fourth" });
    try projection.update(&view, .{ .reasoning = "hm" });
    try projection.update(&view, .{ .text = "part" });
    try projection.update(&view, .{ .published = @fromBackingInt(4) });
    try projection.update(&view, .{ .turn_incomplete = .{ .text = "part", .reasoning = "hm", .calls = &.{}, .reason = "drop" } });
    const partial = try committedText(a, &view);
    try t.expectEqual(1, mem.count(u8, partial, "◆ part"));
    try t.expectEqual(1, mem.count(u8, partial, "Thought"));
}

test "a user's command commits inline when it ends, and replays as the same cell once a message carried it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    const tool: m.ToolExec = .{ .call_id = "user-1-1", .command = "ls", .exit_code = 0, .head_tail_output = "a.txt\n", .total_bytes = 6 };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .user_command = .{ .call_id = tool.call_id, .args = .{ .command = tool.command } } });
    try projection.update(&view, .{ .tool_started = tool.call_id });
    try t.expectEqualStrings("", try committedText(a, &view));
    try projection.update(&view, rt.Report.tool(tool, tool.head_tail_output));
    const live = try committedText(a, &view);
    for ([_][]const u8{ "● ! ls", "a.txt" }) |part| try t.expect(mem.find(u8, live, part) != null);
    try projection.update(&view, .{ .published = @fromBackingInt(1) });
    try t.expectEqual(.sent, view.blocks.items[0].typed.?);

    var replay: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer replay.deinit();
    try projection.restoreNode(&replay, a, .{ .user_message = .{ .text = "", .shell = tool } });
    try t.expectEqual(1, replay.blocks.items.len);
    const b = &replay.blocks.items[0];
    try t.expect(b.kind == .bash and b.typed == .sent and b.state == .ok);
    try t.expectEqualStrings("a.txt\n", b.doc.text.items);
}

test "a replayed user message names its images by type and size" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var view: View = .{ .a = std.testing.allocator, .io = std.testing.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    const a = ar.allocator();
    const images = [_]m.Image{ .{ .blob = "x", .type = .png, .bytes = 83_001 }, .{ .blob = "y", .type = .jpeg, .bytes = 1_250_000 } };
    try projection.restoreNode(&view, a, .{ .user_message = .{ .text = "[Image #1] or [图片 #2]?", .images = &images } });
    try projection.update(&view, .{ .user_images = .{ .text = "look", .images = images[0..1] } });
    view.published_upto = view.blocks.items.len;
    view.lang = .@"zh-TW";
    const w = try testWindow(a, 46, 20);
    _ = try transcript.commitInto(&view, a, w);
    const want = [_][]const u8{ "❯ [Image #1] or [图片 #2]?", "  ⎿  圖片 #1 · PNG · 84 KB", "  ⎿  圖片 #2 · JPEG · 1.3 MB", "", "❯ look", "  ⎿  圖片 #1 · PNG · 84 KB", "" };
    for (want, 0..) |row, y| try std.testing.expectEqualStrings(row, try rowText(a, w, @intCast(y)));
    for ([_]u16{ 2, 11, 13, 16, 24, 25 }, [_]bool{ true, true, false, true, true, false }) |x, bold| try std.testing.expectEqual(bold, w.readCell(x, 0).?.style.bold);
}

/// Commit everything ready into one tall window and return its rows.
fn committedRows(a: A, view: *View, cols: u16) ![]const []const u8 {
    const w = try testWindow(a, cols, 200);
    const n = try transcript.commitInto(view, a, w);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*line, y| line.* = try rowText(a, w, @intCast(y));
    return out;
}

fn rowOf(rows: []const []const u8, needle: []const u8) ?usize {
    for (rows, 0..) |row, i| if (mem.find(u8, row, needle) != null) return i;
    return null;
}

/// One hunk of `n` added lines after a context line, then a deletion.
fn testHunk(a: A, n: usize) ![]const u8 {
    var text: Bytes = .empty;
    try text.print(a, "@@ -1,2 +1,{d} @@\n keep\n", .{n + 1});
    for (0..n) |i| try text.print(a, "+line {d}\n", .{i});
    try text.appendSlice(a, "-gone\n");
    return text.items;
}

test "turn files follow the summary once: five files of five rows, then Ctrl+O shows every file and hunk" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .user = "edit six files" });
    for ([_][]const u8{ "one", "two", "three" }) |id| {
        try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = "sed -i s/a/b/ src/*.zig" } } });
        try projection.update(&view, .{ .tool_started = id });
        try projection.update(&view, .{ .tool_summary = .{ .id = id, .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 3 } });
    }
    try projection.update(&view, .{ .published = @fromBackingInt(4) });
    try projection.update(&view, .{ .answer = "Edited." });
    try projection.update(&view, .{ .status = .{ .done = .{} } });
    const hunk = try testHunk(a, 8);
    var files: [6]m.TurnFiles.File = undefined;
    for (&files, [_][]const u8{ "src/a.zig", "src/b.zig", "src/c.zig", "src/d.zig", "src/e.zig", "src/f.zig" }) |*f, path| {
        f.* = .{ .path = path, .status = .M, .added = 8, .deleted = 1, .hunks = hunk };
    }
    const value: m.TurnFiles = .{ .head = @fromBackingInt(4), .files = &files };
    try projection.appendFiles(&view, value);
    try projection.appendFiles(&view, value);
    const rows = try committedRows(a, &view, 80);
    const summary = rowOf(rows, " · done ").?;
    const first = rowOf(rows, "src/a.zig").?;
    try t.expect(summary < first);
    try t.expectEqualStrings("", rows[first - 1]);
    try t.expectEqualStrings("  src/a.zig  +8 −1", rows[first]);
    try t.expectEqualStrings("  ⎿  @@ -1,2 +1,9 @@", rows[first + 1]);
    try t.expectEqualStrings("      keep", rows[first + 2]);
    try t.expectEqualStrings("     +line 0", rows[first + 3]);
    try t.expectEqualStrings("     +line 2", rows[first + 5]);
    try t.expectEqualStrings("     … +6 lines (Ctrl+O to expand)", rows[first + 6]);
    try t.expectEqualStrings("  src/b.zig  +8 −1", rows[first + 7]);
    try t.expectEqualStrings("  +1 file (Ctrl+O to expand)", rows[first + 5 * 7]);
    try t.expectEqualStrings("", rows[first + 5 * 7 + 1]);
    try t.expectEqual(first + 5 * 7 + 2, rows.len);
    var count: usize = 0;
    for (rows) |row| count += @intFromBool(mem.eql(u8, row, "  src/a.zig  +8 −1"));
    try t.expectEqual(1, count);
    try t.expect(rowOf(rows, "src/f.zig") == null);

    // Header, @@ and signed rows take their roles.
    const pal = view.palette();
    const w = try testWindow(a, 80, 200);
    view.ui.commit = .{};
    _ = try transcript.commitInto(&view, a, w);
    const y: u16 = @intCast(first);
    try t.expectEqual(pal.text, w.readCell(2, y).?.style.fg);
    try t.expectEqual(pal.success, w.readCell(13, y).?.style.fg);
    try t.expectEqual(pal.@"error", w.readCell(16, y).?.style.fg);
    try t.expect(w.readCell(5, y + 1).?.style.bold and std.meta.eql(pal.focus, w.readCell(5, y + 1).?.style.fg));
    try t.expectEqual(pal.subtle, w.readCell(6, y + 2).?.style.fg);
    try t.expectEqual(pal.diff_add_bg, w.readCell(5, y + 3).?.style.bg);
    try t.expectEqual(pal.diff_add_bg, w.readCell(79, y + 3).?.style.bg);
    try t.expectEqual(pal.success, w.readCell(5, y + 3).?.style.fg);

    // Ctrl+O expands every retained file and hunk.
    const expanded = try testWindow(a, 80, 140);
    view.ui.transcript.home();
    try transcript.viewer(&view, &view.ui.transcript, a, expanded);
    var all: Bytes = .empty;
    for (0..140) |row| try all.print(a, "{s}\n", .{try rowText(a, expanded, @intCast(row))});
    try t.expect(mem.find(u8, all.items, "  src/f.zig  +8 −1") != null);
    try t.expectEqual(6, mem.count(u8, all.items, "     -gone\n"));
    try t.expectEqual(6, mem.count(u8, all.items, "     +line 7\n"));
    try t.expect(mem.find(u8, all.items, "+1 file") == null);
    try t.expect(mem.find(u8, all.items, "lines (Ctrl+O to expand)") == null);
}

test "turn files: unavailable scans and files, size limits, truncation, clean turns and directories outside Git" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    const before = view.blocks.items.len;
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(1), .state = .not_git, .reason = "not a Git work tree" });
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(2) });
    try t.expectEqual(before, view.blocks.items.len);
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(3), .state = .unavailable, .reason = "timeout" });
    const files = [_]m.TurnFiles.File{
        .{ .path = "big.json", .status = .M, .added = 3, .deleted = 1, .reason = "size limit" },
        .{ .path = "logo.png", .status = .A, .reason = "binary" },
        .{ .path = "mode.sh", .status = .M, .added = 0, .deleted = 0 },
    };
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(4), .truncated = true, .files = &files });
    const rows = try committedRows(a, &view, 60);
    const want = [_][]const u8{
        "  Diff unavailable (timeout)",
        "",
        "  big.json  +3 −1",
        "  ⎿  patch unavailable (size limit)",
        "  logo.png  unavailable (binary)",
        "  mode.sh  +0 −0",
        "  File list truncated",
        "",
    };
    try t.expectEqual(want.len, rows.len);
    for (want, rows) |line, row| try t.expectEqualStrings(line, row);
    const w = try testWindow(a, 60, 10);
    view.ui.commit = .{};
    _ = try transcript.commitInto(&view, a, w);
    const pal = view.palette();
    try t.expectEqual(pal.warning, w.readCell(2, 0).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(5, 3).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(12, 4).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(2, 6).?.style.fg);
}

test "turn files: escapes in paths and hunks stay literal; narrow CJK headers elide directories, then counts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    const hostile = [_]m.TurnFiles.File{
        .{ .path = "a\x1b]0;pwn\x07\nb\xc2\x9b\xff\\c", .status = .M, .added = 2, .deleted = 0, .hunks = "@@ -0,0 +1,2 @@\n+\x1b]2;title\n+\x1b[31mred\x1b[0m \x9b2J\xc2\x9b2J\r\n" },
    };
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(1), .files = &hostile });
    const rows = try committedRows(a, &view, 60);
    try t.expectEqualStrings("  a\\x1b]0;pwn\\x07\\nb\\xc2\\x9b\\xff\\\\c  +2 −0", rows[0]);
    try t.expectEqualStrings("     +", rows[2]);
    try t.expectEqualStrings("     +red �2J", rows[3]);
    const doc = &view.blocks.items[view.blocks.items.len - 1].files.?.list.items[0].doc;
    try t.expect(mem.findAny(u8, doc.text.items, "\x1b\x07\r") == null);
    try t.expectEqual(0, doc.runs.items.len);

    // 界 and the Japanese directories are two columns wide; nothing splits a grapheme.
    const deep = [_]m.TurnFiles.File{.{ .path = "深い/ディレクトリ/src/界👩‍🚀.zig", .status = .M, .added = 3, .deleted = 1, .hunks = "@@ -1 +1 @@\n-旧い行\n+新しい行で、とても長いので折り返される行です\n" }};
    for ([_]struct { u16, []const u8 }{
        .{ 60, "  深い/ディレクトリ/src/界👩‍🚀.zig  +3 −1" },
        .{ 34, "  …/src/界👩‍🚀.zig  +3 −1" },
        .{ 20, "  …/界👩‍🚀.zig  +3 −1" },
        .{ 16, "  …/界👩‍🚀.zig" },
        .{ 8, "  …/界…" },
    }) |case| {
        view.clearHistory();
        try projection.appendFiles(&view, .{ .head = @fromBackingInt(2), .files = &deep });
        const narrow = try committedRows(a, &view, case[0]);
        try t.expectEqualStrings(case[1], narrow[0]);
        for (narrow) |row| {
            try t.expect(std.unicode.utf8ValidateSlice(row));
            try t.expect(theme.width(row) <= case[0]);
        }
    }
    // A long added line wraps and keeps its background on the continuation.
    view.clearHistory();
    try projection.appendFiles(&view, .{ .head = @fromBackingInt(3), .files = &deep });
    const wrapped = try committedRows(a, &view, 24);
    try t.expectEqualStrings("     +新しい行で、とても", wrapped[3]);
    const w = try testWindow(a, 24, 10);
    view.ui.commit = .{};
    _ = try transcript.commitInto(&view, a, w);
    try t.expectEqual(view.palette().diff_add_bg, w.readCell(5, 4).?.style.bg);
    try t.expectEqual(view.palette().diff_del_bg, w.readCell(5, 2).?.style.bg);
}

test "turn files: a resumed session shows the journal's headers without hunks, and delivery needs the lineage on screen" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: rt.Options = .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    };
    const hunk = try testHunk(a, 2);
    var files: [6]m.TurnFiles.File = undefined;
    for (&files, 0..) |*f, i| f.* = .{ .path = try a.print("src/{d}.zig", .{i}), .status = .M, .added = 2, .deleted = 1, .hunks = hunk };
    var head: m.NodeId = undefined;
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        const turn = try r.session.commit(try r.session.begin(a, .human), &.{
            .{ .user_message = .{ .text = "edit" } },
            .{ .model_turn = .{ .model = "m", .assistant_text = "Edited." } },
        }, 1);
        head = turn.head;
        try r.session.appendTurnFiles(.{ .head = head, .files = &files });
    }
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{ .ptr = &view, .files = testFiles });
    defer r.deinit();
    try projection.restore(&view, &r);
    const rows = try committedRows(a, &view, 60);
    const answer = rowOf(rows, "Edited.").?;
    try t.expectEqualStrings("  src/0.zig  +2 −1", rows[answer + 2]);
    try t.expectEqualStrings("  src/1.zig  +2 −1", rows[answer + 3]);
    try t.expectEqualStrings("  +1 file (Ctrl+O to expand)", rows[answer + 7]);
    try t.expect(rowOf(rows, "⎿") == null and rowOf(rows, "@@") == null);

    // The owner's delivery reaches this view once, and only on its lineage.
    const notify = r.observer.files.?;
    try t.expect(r.observer.ptr.? == @as(*anyopaque, &view));
    const later: m.TurnFiles = .{ .head = head, .state = .unavailable, .reason = "scan incomplete" };
    const count = view.blocks.items.len;
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count, view.blocks.items.len);
    view.files_head = null;
    view.head = @fromBackingInt(@backingInt(head) + 7);
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count, view.blocks.items.len);
    view.head = head;
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count + 1, view.blocks.items.len);
    try t.expect(rowOf(try committedRows(a, &view, 60), "Diff unavailable (scan incomplete)") != null);
}

test "turn files: a path whose escapes saturate the width still fits its header" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    // A valid journal path: 16,384 DEL bytes escape to 65,536 columns, past u16.
    const path = try mem.concat(a, u8, &.{ "d/", &@as([16384]u8, @splat(0x7f)) });
    const files = [_]m.TurnFiles.File{.{ .path = path, .status = .A, .added = 1, .deleted = 0 }};
    for ([_]u16{ 60, 120 }) |cols| {
        view.clearHistory();
        try projection.appendFiles(&view, .{ .head = @fromBackingInt(1), .files = &files });
        const rows = try committedRows(a, &view, cols);
        try t.expect(mem.startsWith(u8, rows[0], "  …/\\x7f\\x7f"));
        try t.expect(mem.endsWith(u8, rows[0], "…"));
        try t.expect(theme.width(rows[0]) <= cols);
    }
}

test "turn files: a /rewind to the running batch's head shows the files after the interruption" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &view, .files = testFiles });
    defer r.deinit();
    try projection.restore(&view, &r);
    // A Bash batch publishes; the continuation stalls; /rewind targets that head.
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .user = "edit" });
    const batch = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "edit" } },
        .{ .model_turn = .{ .model = "m", .assistant_text = "Editing." } },
    }, 1);
    try projection.update(&view, .{ .answer = "Editing." });
    try projection.update(&view, .{ .published = batch.head });
    // reconcileTo retires the capture before it reports the interruption.
    const notify = r.observer.files.?;
    notify(r.observer.ptr.?, .{ .head = batch.head, .state = .unavailable, .reason = "scan incomplete" });
    try projection.restoreState(&view, &r);
    try projection.update(&view, .{ .interrupted = .{ .action = .rewind, .calls = &.{} } });
    try projection.update(&view, .{ .status = .idle });
    const rows = try committedRows(a, &view, 60);
    const stop = rowOf(rows, "Interrupted (/rewind)").?;
    const files = rowOf(rows, "Diff unavailable (scan incomplete)").?;
    try t.expect(rowOf(rows, "Editing.").? < stop and stop < files);
}

/// Tracks the live and peak bytes of a child allocator.
const Peak = struct {
    child: A,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(p: *Peak) A {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(p: *Peak, old: usize, new: usize) void {
        p.live = p.live - old + new;
        p.peak = @max(p.peak, p.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, al: mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawAlloc(len, al, ra) orelse return null;
        p.grow(0, len);
        return out;
    }
    fn resize(ctx: *anyopaque, buf: []u8, al: mem.Alignment, len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(buf, al, len, ra)) return false;
        p.grow(buf.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, buf: []u8, al: mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawRemap(buf, al, len, ra) orelse return null;
        p.grow(buf.len, len);
        return out;
    }
    fn free(ctx: *anyopaque, buf: []u8, al: mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(buf, al, ra);
        p.grow(buf.len, 0);
    }
};

test "turn files: a restore holds one journal record at a time" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: rt.Options = .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    };
    // Sixteen turns, each with a record of 150 long paths (about 40 KiB).
    var files: [150]m.TurnFiles.File = undefined;
    for (&files, 0..) |*f, i| f.* = .{ .path = try a.print("src/{d:0>200}.zig", .{i}), .status = .M, .added = 1, .deleted = 1 };
    var record: usize = 0;
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        for (0..16) |_| {
            const turn = try r.session.commit(try r.session.begin(a, .human), &.{
                .{ .user_message = .{ .text = "edit" } },
                .{ .model_turn = .{ .model = "m", .assistant_text = "Edited." } },
            }, 1);
            try r.session.appendTurnFiles(.{ .head = turn.head, .files = &files });
            record = r.session.turn_files.get(turn.head).?.len;
        }
    }
    var peak: Peak = .{ .child = t.allocator };
    var view: View = .{ .a = peak.allocator(), .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    try projection.restore(&view, &r);
    var shown: usize = 0;
    for (view.blocks.items) |b| shown += @intFromBool(b.files != null);
    try t.expectEqual(16, shown);
    // Beyond what the view keeps, a restore needs about one record, not sixteen.
    const transient = peak.peak - peak.live;
    try t.expect(transient < 4 * record);
}

/// One Bash call from plan to result.
fn runCall(view: *View, id: []const u8, cmd: []const u8, code: ?u8, out: []const u8) !void {
    try projection.update(view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
    try projection.update(view, .{ .tool_started = id });
    try projection.update(view, .{ .tool_summary = .{ .id = id, .output = out, .code = code, .failed = code != 0, .bytes = out.len, .ms = 5 } });
}

test "an unfinished OSC title cannot hide the Bash handover receipt" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "a", .args = .{ .command = "make" } } });
    try projection.update(&view, .{ .tool_started = "a" });
    const tool: m.ToolExec = .{
        .call_id = "a",
        .task_id = "bg-2-1-17",
        .head_tail_output = "started\x1b]0;building\nmoved to background by the user, task ID bg-2-1-17",
    };
    try projection.update(&view, rt.Report.tool(tool, tool.head_tail_output));
    const rows = try liveRows(a, &view, try testWindow(a, 60, 12), 3000);
    const row = rowOf(rows, "moved to background as task bg-2-1-17") orelse return error.MissingReceipt;
    try t.expectEqualStrings("  ⎿  started", rows[row - 1]);
}

test "a folded group keeps the hint and the last output with one handover ID on replay" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "pwd", 0, "/tmp");
    try projection.update(&view, .{ .tool_call = .{ .call_id = "b", .args = .{ .command = "make" } } });
    try projection.update(&view, .{ .tool_started = "b" });
    view.movable = .{ .token = .{ .key = .{ .epoch = .initial, .attempt = 1 }, .ordinal = 2 }, .start_ms = 0 };
    const w = try testWindow(a, 60, 12);
    try chrome.render(&view, a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 7), "Ctrl+B to run in background") != null);
    const tool: m.ToolExec = .{
        .call_id = "b",
        .task_id = "bg-2-2-17",
        .head_tail_output = "1\n2\n3\n4\n5\n6\nmoved to background by the user, task ID bg-2-2-17",
    };
    try projection.update(&view, rt.Report.tool(tool, tool.head_tail_output));
    try t.expect(view.movable == null);
    const live = try liveRows(a, &view, w, 4000);
    const moved = "moved to background as task bg-2-2-17";
    const row = rowOf(live, moved) orelse return error.MissingReceipt;
    try t.expectEqualStrings("     6", live[row - 1]);
    try t.expect(rowOf(live, "Ctrl+B") == null);
    var restored: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var sealed = tool;
    const notice = "\n[context edit rejected: UnclosedCalls]";
    sealed.head_tail_output = try mem.concat(a, u8, &.{ try m.feedback.formatForModel(a, .{}, tool, null, .{}), notice });
    try projection.restoreNode(&restored, a, .{ .tool_exec = sealed });
    const text = restored.callAt(0).doc.text.items;
    try t.expectEqualStrings(try mem.concat(a, u8, &.{ view.callAt(1).doc.text.items, notice }), text);
    try t.expectEqual(1, mem.count(u8, text, "bg-2-2-17"));
}

test "Bash chains report only the whole call's exit status" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "git push || true", 0, "fatal: push rejected\n");
    try runCall(&view, "b", "gh pr create || echo https://github.com/o/r/pull/7", 0, "https://github.com/o/r/pull/7\n");
    try runCall(&view, "c", "pytest && false", 1, "");
    try projection.update(&view, .{ .published = @fromBackingInt(1) });
    try projection.update(&view, .{ .status = .idle });
    const rows = try committedRows(ar.allocator(), &view, 100);
    try t.expectEqualStrings("● Ran 3 shell commands · 1 failed (Ctrl+O to expand)", rows[0]);
    try t.expectEqualStrings("  ⎿  $ pytest && false · exit 1 (Ctrl+P logs)", rows[1]);
}

test "calls with no text between them fold into one line; thinking stays inside, text and a user message flush it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .user = "build it" });
    try projection.update(&view, .{ .reasoning_done = "look first" });
    try runCall(&view, "a", "ls", 0, "A\n");
    try projection.update(&view, .{ .reasoning_done = "then build" });
    try runCall(&view, "b", "make", 2, "e1\ne2\ne3\ne4\ne5\ne6\ne7\ne8\n");
    try projection.update(&view, .{ .text = "\n" }); // blank text does not end the group
    try runCall(&view, "c", "true", 0, "");
    try projection.update(&view, .{ .published = @fromBackingInt(1) });
    // Open while the turn works: only the thought before it commits.
    const before = try committedRows(a, &view, 60);
    try t.expect(rowOf(before, "Thought") != null and rowOf(before, "Bash") == null and rowOf(before, "Ran") == null);
    try t.expect(!transcript.committing(&view));
    try projection.update(&view, .{ .text = "Built with one error." });
    const rows = try committedRows(a, &view, 100);
    const want = [_][]const u8{
        "● Searched 1 time, ran 2 shell commands · 1 failed (Ctrl+O to expand)",
        "  ⎿  $ make · exit 2 (Ctrl+P logs)",
        "     … +2 earlier lines (Ctrl+O to expand)",
        "     e3",
        "     e4",
        "     e5",
        "     e6",
        "     e7",
        "     e8",
        "",
    };
    try t.expectEqual(want.len, rows.len);
    for (want, rows) |line, got| try t.expectEqualStrings(line, got);
    // The text ends the group: the next call is a cell of its own.
    try projection.update(&view, .{ .answer = "Built with one error." });
    try projection.update(&view, .{ .user = "and again" });
    try runCall(&view, "d", "make", 0, "ok\n");
    try projection.update(&view, .{ .user = "steer" });
    try runCall(&view, "e", "ls", 0, "A\n");
    try projection.update(&view, .{ .published = @fromBackingInt(2) });
    try projection.update(&view, .{ .status = .idle });
    const later = try committedRows(a, &view, 60);
    try t.expect(rowOf(later, "● Bash(make)") != null and rowOf(later, "● Bash(ls)") != null and rowOf(later, "Ran") == null);
    // The Ctrl+O view shows every call and both thoughts.
    view.ui.chat.fold = .expanded;
    const w = try testWindow(a, 60, 60);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    var calls: usize = 0;
    var thoughts: usize = 0;
    for (0..60) |y| {
        const text = try rowText(a, w, @intCast(y));
        calls += @intFromBool(mem.startsWith(u8, text, "● Bash("));
        thoughts += @intFromBool(mem.find(u8, text, "Thought") != null);
    }
    try t.expectEqual(5, calls);
    try t.expectEqual(2, thoughts);
}

test "the end of a turn closes its group; the next turn's calls start another" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    for (0..2) |turn| {
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try runCall(&view, if (turn == 0) "a" else "c", "true", 0, "");
        try runCall(&view, if (turn == 0) "b" else "d", "false", 1, "no\n");
        try projection.update(&view, .{ .published = @fromBackingInt(turn + 1) });
        try t.expectEqual(0, (try committedRows(a, &view, 60)).len);
        // An auto turn needs no user message: a background result passes through.
        try projection.update(&view, .{ .status = .idle });
        const rows = try committedRows(a, &view, 60);
        try t.expectEqualStrings("● Ran 2 shell commands · 1 failed (Ctrl+O to expand)", rows[0]);
        try t.expectEqualStrings("  ⎿  $ false · exit 1 (Ctrl+P logs)", rows[1]);
        try t.expectEqualStrings("     no", rows[2]);
        try t.expectEqual(4, rows.len);
    }
}

test "a notice closes the group before it, so both commit in order while the turn works" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "true", 0, "");
    try runCall(&view, "b", "true", 0, "");
    try projection.update(&view, .{ .published = @fromBackingInt(1) });
    try projection.update(&view, .{ .bg_list = .{ .list = .{ .total = 1 } } });
    const rows = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (Ctrl+O to expand)", rows[0]);
    try t.expectEqualStrings("▸ 0 background tasks running", rows[2]);
    // A call still running keeps its group open: the line is not final yet.
    try runCall(&view, "c", "true", 0, "");
    try projection.update(&view, .{ .tool_call = .{ .call_id = "d", .args = .{ .command = "sleep 1" } } });
    try projection.update(&view, .{ .tool_started = "d" });
    try projection.update(&view, .{ .published = @fromBackingInt(2) });
    try projection.update(&view, .{ .bg_list = .{ .list = .{ .total = 1 } } });
    try t.expectEqual(0, (try committedRows(a, &view, 60)).len);
    try projection.update(&view, .{ .tool_summary = .{ .id = "d", .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 5 } });
    const after = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (Ctrl+O to expand)", after[0]);
    try t.expectEqualStrings("▸ 0 background tasks running", after[2]);
}

test "an open group stays two rows from the first call through thinking, output and silence at 60x12" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    const w = try testWindow(a, 60, 12);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" }, 1..) |id, i| {
        const tick: i64 = @intCast(1000 * i);
        const cmd = if (i == 8) "sleep 3" else try a.print("echo {s}", .{id});
        const output = if (i == 8) "" else "one\ntwo\nthree\nfour\n";
        try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
        // Dispatch reports the call before its start. A paint here must not scroll the group.
        if (i > 1) try t.expectEqual(3, (try liveRows(a, &view, w, tick)).len);
        try projection.update(&view, .{ .tool_started = id });
        const want: []const []const u8 = &.{
            if (i == 1) "● Running 1 shell command… (Ctrl+O to expand)" else try a.print("● Running {d} shell commands… (Ctrl+O to expand)", .{i}),
            try a.print("  ⎿  $ {s}", .{cmd}),
            "",
        };
        for ([_]i64{ 0, 100, 300, 500, 700 }) |ms| {
            if (ms == 100 and output.len != 0) try projection.update(&view, .{ .tool_preview = .{ .id = id, .text = output, .total = output.len } });
            try t.expectEqualDeep(want, try liveRows(a, &view, w, tick + ms));
        }
        const elapsed: u64 = if (i == 8) 3000 else 750;
        const end = tick + @as(i64, @intCast(elapsed));
        try t.expectEqualDeep(want, try liveRows(a, &view, w, end));
        try projection.update(&view, .{ .tool_summary = .{ .id = id, .output = output, .code = 0, .failed = false, .bytes = output.len, .ms = elapsed } });
        try t.expectEqualDeep(want, try liveRows(a, &view, w, end));
        if (i != 8) {
            try projection.update(&view, .{ .reasoning = "thinking" });
            try t.expectEqualDeep(want, try liveRows(a, &view, w, end + 100));
            try projection.update(&view, .{ .reasoning_done = "thinking" });
        }
    }
    try projection.update(&view, .{ .text = "Done." });
    const closed = try liveRows(a, &view, w, 12000);
    try t.expectEqualStrings("● Ran 8 shell commands (Ctrl+O to expand)", closed[0]);
    try t.expectEqualStrings("◆ Done.", closed[2]);
}

test "an open group holds the latest command for 700 ms above a failure" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "zig fmt --check src", 0, "");
    try projection.update(&view, .{ .tool_call = .{ .call_id = "b", .args = .{ .command = "zig build test" } } });
    try projection.update(&view, .{ .tool_started = "b" });
    try projection.update(&view, .{ .tool_preview = .{ .id = "b", .text = "one\ntwo\nthree\nfour\n", .total = 19 } });
    const w = try testWindow(a, 60, 8);
    const first = try liveRows(a, &view, w, 1000);
    const want = [_][]const u8{ "● Running 2 shell commands… (Ctrl+O to expand)", "  ⎿  $ zig build test", "" };
    try t.expectEqual(want.len, first.len);
    for (want, first) |line, got| try t.expectEqualStrings(line, got);
    const narrow = try liveRows(a, &view, try testWindow(a, 45, 8), 1000);
    try t.expectEqualStrings("● Running 2 shell commands…", narrow[0]);
    // The call fails: the hint stays above its tail.
    try projection.update(&view, .{ .tool_summary = .{ .id = "b", .output = "", .code = 1, .failed = true, .bytes = 0, .ms = 5 } });
    const failed = try liveRows(a, &view, w, 1100);
    try t.expectEqualStrings("  ⎿  $ zig build test", failed[1]);
    try t.expectEqualStrings("  ⎿  $ zig build test · exit 1 (Ctrl+P logs)", failed[2]);
    // A quick call later the hint still holds `zig build test`, in the same place.
    try runCall(&view, "c", "git status", 0, "");
    const held = try liveRows(a, &view, w, 1500);
    try t.expectEqualStrings("● Running 3 shell commands… · 1 failed (Ctrl+O to expand)", held[0]);
    try t.expectEqualStrings(failed[1], held[1]);
    try t.expectEqualStrings(failed[2], held[2]);
    const moved = try liveRows(a, &view, w, 1700);
    try t.expectEqualStrings("  ⎿  $ zig build test · exit 1 (Ctrl+P logs)", moved[2]);
    try t.expectEqualStrings("  ⎿  $ git status", moved[1]);
    try t.expectEqual(4, moved.len);

    // Only the hint deadline invalidates fullscreen rows on a quiet tick.
    view.ui.hint_call = .{ .serial = view.callAt(1).serial, .at = 1000 };
    view.palette().canvas(w);
    try transcript.chat(&view, a, w, 1500);
    try t.expectEqualStrings(held[1], try rowText(a, w, 1));
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try transcript.prepareChat(&view, fail.allocator(), w.width, w.height, 1699);
    try t.expect(!fail.has_induced_failure);
    view.palette().canvas(w);
    try transcript.chat(&view, a, w, 1700);
    try t.expectEqualStrings(moved[1], try rowText(a, w, 1));
    try t.expectEqualStrings(moved[2], try rowText(a, w, 2));
}

test "stop-task cells: a staged task revoked, one already finished or not found, a refused cancel, and staged tasks an interruption discards" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var tasks: [2]rt.TaskView = undefined;
    const id: m.task.Id = .{ .epoch = 1, .call = 2, .op = 3 };
    const staged: m.task.Id = .{ .epoch = 1, .call = 2, .op = 4 };
    tasks[0] = .{ .id = id, .state = .ready, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    tasks[1] = .{ .id = staged, .state = .staged, .timeout_s = 600 };
    tasks[1].preview("make watch");
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    // The runtime says a task finished before the cancel.
    try view.asked.append(view.a, .{ .cancel = id });
    try projection.update(&view, .{ .bg_list = .{ .kind = .finished } });
    const finished = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Stop task", finished[0]);
    try t.expectEqualStrings("  ⎿  sleep 600 · already finished", finished[1]);
    // An ID with no slot: the cell names it.
    try view.asked.append(view.a, .{ .cancel = .{ .epoch = 9, .call = 9, .op = 9 } });
    try projection.update(&view, .{ .bg_list = .{ .kind = .not_found } });
    try t.expectEqualStrings("  ⎿  bg-9-9-9 · cancel failed", (try committedRows(a, &view, 60))[1]);
    // A refusal leaves every named task running.
    try view.asked.append(view.a, .all);
    try projection.update(&view, .{ .diagnostic = "TaskUnavailable" });
    const refused = try committedRows(a, &view, 60);
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", refused[1]);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", refused), "Stop task"));
    // So does an error that ends the command without an answer.
    try view.asked.append(view.a, .all);
    try task_view.bgSettled(&view);
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", (try committedRows(a, &view, 60))[1]);
    // A listing answers a listing, not a cancel.
    try view.asked.append(view.a, .list);
    try projection.update(&view, .{ .bg_list = .{ .list = .{ .total = 2 } } });
    try t.expect(mem.startsWith(u8, (try committedRows(a, &view, 60))[0], "▸ 0 background tasks running"));
    // An accepted cancel revokes the staged task: it leaves its slot, and that is its stop.
    try view.asked.append(view.a, .{ .cancel = staged });
    try task_view.setTasks(&view, .{ .rows = tasks[0..1], .total = 1 });
    try projection.update(&view, .{ .bg_list = .{ .kind = .requested, .revoked = &.{staged} } });
    const revoked = try committedRows(a, &view, 60);
    try t.expectEqualStrings("  ⎿  make watch · stopped", revoked[1]);
    try t.expect(rowOf(revoked, "bg cancellation requested") != null);
    // Esc discards a staged task: it leaves its slot, then the runtime says so.
    tasks[1] = .{ .id = .{ .epoch = 1, .call = 3, .op = 1 }, .state = .staged, .timeout_s = 600 };
    tasks[1].preview("make check");
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    try task_view.setTasks(&view, .{ .rows = tasks[0..1], .total = 1 });
    try projection.update(&view, .{ .bg_list = .{ .kind = .discarded, .revoked = &.{tasks[1].id} } });
    const discarded = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Stop task", discarded[0]);
    try t.expectEqualStrings("  ⎿  make check · stopped", discarded[1]);
    try t.expectEqual(3, discarded.len);
}

/// The live cells as painted at `tick`.
fn liveRows(a: A, view: *View, win: v.Window, tick: i64) ![]const []const u8 {
    view.palette().canvas(win);
    const n = try transcript.liveCells(view, a, win, tick);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*line, y| line.* = try rowText(a, win, @intCast(y));
    return out;
}

test "unpublished Bash group counts the same relative path in two explicit working directories" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .cwd = "/repo" });
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    const calls = [_]m.Call{
        .{ .call_id = "a", .args = .{ .command = "cat README", .cwd = "one" } },
        .{ .call_id = "b", .args = .{ .command = "cat README", .cwd = "/two" } },
    };
    try projection.update(&view, .{ .tool_call = calls[1] }); // Out-of-order preview.
    for (calls) |call| {
        try projection.update(&view, .{ .tool_call = call });
        try projection.update(&view, .{ .tool_started = call.call_id });
        try projection.update(&view, .{ .tool_summary = .{ .id = call.call_id, .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 5 } });
    }
    try projection.update(&view, .{ .text = "Done." });
    const rows = try liveRows(a, &view, try testWindow(a, 60, 8), 1000);
    try t.expectEqualStrings("● Read 2 files (Ctrl+O to expand)", rows[0]);
    try t.expectEqualStrings("/repo/one", view.callAt(0).base);
    try t.expectEqualStrings("/two", view.callAt(1).base);
}

test "a lone call waits for a boundary, so a call in the next batch joins its group after a repaint" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "true", 0, "");
    try projection.update(&view, .{ .published = @fromBackingInt(1) });
    // Painted between the batches: the live area shows the call, scrollback does not.
    try t.expectEqual(0, (try committedRows(a, &view, 60)).len);
    try t.expect(rowOf(try liveRows(a, &view, try testWindow(a, 60, 8), 1000), "  ⎿  $ true") != null);
    try runCall(&view, "b", "false", 1, "no\n");
    try projection.update(&view, .{ .published = @fromBackingInt(2) });
    try t.expectEqual(0, (try committedRows(a, &view, 60)).len);
    try projection.update(&view, .{ .text = "Done." });
    const rows = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Ran 2 shell commands · 1 failed (Ctrl+O to expand)", rows[0]);
    try t.expectEqualStrings("  ⎿  $ false · exit 1 (Ctrl+P logs)", rows[1]);
    try t.expectEqualStrings("     no", rows[2]);
    try t.expect(rowOf(rows, "Bash(") == null);
}

test "an open group keeps each failed call's label and tail while the next call runs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "make", 2, "e1\ne2\n");
    const w = try testWindow(a, 60, 12);
    const failed = try liveRows(a, &view, w, 300);
    try projection.update(&view, .{ .tool_call = .{ .call_id = "b", .args = .{ .command = "sleep 60" } } });
    try projection.update(&view, .{ .tool_started = "b" });
    try projection.update(&view, .{ .tool_preview = .{ .id = "b", .text = "tick\n", .total = 5 } });
    const got = try liveRows(a, &view, w, 1000);
    try t.expectEqualDeep(failed[2..], got[2..]);
    const want = [_][]const u8{ "● Running 2 shell commands… · 1 failed (Ctrl+O to expand)", "  ⎿  $ sleep 60", "  ⎿  $ make · exit 2 (Ctrl+P logs)", "     e1", "     e2", "" };
    try t.expectEqual(want.len, got.len);
    for (want, got) |line, row| try t.expectEqualStrings(line, row);
}

test "the Ctrl+O view shows every queued call" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try projection.update(&view, .{ .tool_call = .{ .call_id = "r", .args = .{ .command = "sleep 9" } } });
    try projection.update(&view, .{ .tool_started = "r" });
    for ([_][]const u8{ "q0", "q1", "q2", "q3" }) |id| try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = try a.print("true {s}", .{id}) } } });
    view.ui.chat.fold = .expanded;
    const w = try testWindow(a, 60, 30);
    try transcript.paint(&view, &view.ui.chat, a, w, 0);
    var queued: usize = 0;
    for (0..30) |y| {
        const text = try rowText(a, w, @intCast(y));
        queued += @intFromBool(mem.startsWith(u8, text, "○ Bash(true q"));
        try t.expect(mem.find(u8, text, "queued") == null);
    }
    try t.expectEqual(4, queued);
}

test "each /bg cancel gets its own answer; a request alone is no stop; an unrelated diagnostic answers nothing" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var tasks: [2]rt.TaskView = undefined;
    const first: m.task.Id = .{ .epoch = 1, .call = 2, .op = 3 };
    const second: m.task.Id = .{ .epoch = 1, .call = 2, .op = 4 };
    tasks[0] = .{ .id = first, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    tasks[1] = .{ .id = second, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[1].preview("make watch");
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    for ([_]m.task.Id{ first, second }) |id| {
        try view.asked.append(view.a, .{ .cancel = id });
    }
    try projection.update(&view, .{ .diagnostic = "NotCommittedBoundary" });
    try t.expect(rowOf(try committedRows(a, &view, 60), "Stop task") == null);
    // The first answer is the first request's, and only a request.
    try projection.update(&view, .{ .bg_list = .{ .kind = .requested, .waiting = &.{first} } });
    const requested = try committedRows(a, &view, 60);
    try t.expect(rowOf(requested, "Stop task") == null and rowOf(requested, "bg cancellation requested") != null);
    try projection.update(&view, .{ .bg_list = .{ .kind = .not_found } });
    const refused = try committedRows(a, &view, 60);
    try t.expectEqualStrings("● Stop task", refused[0]);
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", refused[1]);
    try t.expectEqual(3, refused.len);
    // The first task stops: now its cell says so.
    tasks[0].state = .cancel_requested;
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    try task_view.setTasks(&view, .{ .rows = tasks[1..], .total = 1 });
    try projection.update(&view, .{ .background_result = .{ .result = .{
        .id = "bg-1-2-3",
        .origin_head = @fromBackingInt(1),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 900,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    } } });
    const stopped = try committedRows(a, &view, 60);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", stopped), "Stop task"));
    try t.expect(rowOf(stopped, "  ⎿  sleep 600 · stopped") != null);
}

fn cancelledResult(id: []const u8) m.BackgroundResult {
    return .{
        .id = id,
        .origin_head = @fromBackingInt(1),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 900,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    };
}

test "two cancels of one task leave one stop-task cell and nothing waiting" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var tasks: [1]rt.TaskView = undefined;
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 2, .op = 3 }, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    for (0..2) |_| {
        try view.asked.append(view.a, .{ .cancel = tasks[0].id });
        try projection.update(&view, .{ .bg_list = .{ .kind = .requested, .waiting = &.{tasks[0].id} } });
    }
    try task_view.setTasks(&view, .{});
    try projection.update(&view, .{ .background_result = .{ .result = cancelledResult("bg-1-2-3") } });
    const rows = try committedRows(a, &view, 60);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", rows), "Stop task"));
    try t.expect(rowOf(rows, "  ⎿  sleep 600 · stopped") != null);
    try t.expectEqual(0, view.stopping.count());
}

test "a task ready before the cancel's answer still waits for its result" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    var tasks: [1]rt.TaskView = undefined;
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 2, .op = 3 }, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    try view.asked.append(view.a, .{ .cancel = tasks[0].id });
    // The worker saw the stop and finished before the runtime answered.
    tasks[0].state = .ready;
    try task_view.setTasks(&view, .{ .rows = &tasks, .total = tasks.len });
    try projection.update(&view, .{ .bg_list = .{ .kind = .requested, .waiting = &.{tasks[0].id} } });
    try t.expect(rowOf(try committedRows(a, &view, 60), "Stop task") == null);
    try task_view.setTasks(&view, .{});
    try projection.update(&view, .{ .background_result = .{ .result = cancelledResult("bg-1-2-3") } });
    const rows = try committedRows(a, &view, 60);
    try t.expect(rowOf(rows, "  ⎿  sleep 600 · stopped") != null);
    try t.expect(rowOf(rows, "already finished") == null);
    try t.expectEqual(0, view.stopping.count());
}

test "task dock counts hidden tasks in its heading when clipped by height or the four-row cap" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 108, 12);
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    view.palette().canvas(w);
    try Dock.layout(4, &view, w.width, 1).paint(&view, a, w, 10000);
    try t.expect(mem.find(u8, try rowText(a, w, 1), "4 running · +2 more") != null and mem.find(u8, try rowText(a, w, 3), "bg-12-3-2") != null);
    var tasks: [7]rt.TaskView = undefined;
    for (&tasks, 0..) |*task, i| task.* = .{ .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 300 };
    for ([_]usize{ 5, 7, 107 }) |total| {
        try task_view.setTasks(&view, .{ .rows = tasks[0..@min(tasks.len, total)], .total = total });
        const dock = Dock.layout(10, &view, w.width, 1);
        try t.expect(dock.count == total and dock.rows == 5);
        view.palette().canvas(w);
        try dock.paint(&view, a, w, 10000);
        for (tasks[0..4], 6..) |task, row| try t.expect(mem.find(u8, try rowText(a, w, @intCast(row)), try task.id.text(a)) != null);
        try t.expect(mem.find(u8, try rowText(a, w, 5), try a.print("+{d} more", .{total - 4})) != null);
    }
}

/// Six live tasks with the archive cases the dock must tell apart.
fn archiveTasks() [6]rt.TaskView {
    const cases = [_]m.task.Progress{
        // Exact fit at EOF: no cut.
        .{ .observed_bytes = 9, .saved_bytes = 9 },
        // One byte over the per-task limit.
        .{ .observed_bytes = 10, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .log_incomplete = true },
        // The live total was spent before this task's first byte.
        .{ .observed_bytes = 5, .saved_bytes = 0, .cut = .archive_total, .cut_offset = 0, .log_incomplete = true },
        .{ .observed_bytes = 4, .archive_error = .open, .log_incomplete = true },
        // A sync failure after a cut keeps both labels.
        .{ .observed_bytes = 20, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .archive_error = .sync, .log_incomplete = true },
        // Equal counts, still incomplete.
        .{ .observed_bytes = 4, .saved_bytes = 4, .archive_error = .sync, .log_incomplete = true },
    };
    var tasks: [6]rt.TaskView = undefined;
    for (&tasks, cases, 0..) |*task, p, i| {
        task.* = .{ .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 300, .start_ms = 1000, .progress = p };
        task.preview("make");
    }
    return tasks;
}

test "dock rows show bytes only for a damaged log, each cut with its offset and an I/O failure apart from it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const want = [_][]const u8{
        "saved 9/9 B",
        "saved 9/10 B · cut archive_max at byte 9 (incomplete)",
        "saved 0/5 B · cut archive_total at byte 0 (incomplete)",
        "saved 0/4 B · archive I/O failure: open (incomplete)",
        "saved 9/20 B · cut archive_max at byte 9 · archive I/O failure: sync (incomplete)",
        "saved 4/4 B · archive I/O failure: sync (incomplete)",
    };
    // On a narrow row a cut or failure keeps its labels and drops the counts.
    const brief = [_][]const u8{
        "",
        "cut archive_max@9",
        "cut archive_total@0",
        "I/O failure: open",
        "cut archive_max@9 · I/O failure: sync",
        "I/O failure: sync",
    };
    const all = archiveTasks();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for ([_]usize{ 0, 2 }) |from| {
        try task_view.setTasks(&view, .{ .rows = all[from..][0..4], .total = 4 });
        for ([_]u16{ 160, 60 }) |cols| {
            const w = try testWindow(a, cols, 6);
            view.palette().canvas(w);
            const d = Dock.layout(6, &view, cols, 1);
            try d.paint(&view, a, w, 10000);
            for (0..4) |i| {
                const y: u16 = @intCast(2 + i);
                const row = try rowText(a, w, y);
                const p = all[from + i].progress.?;
                const index = from + i;
                if (cols == 160) try t.expect(mem.endsWith(u8, row, "running") and mem.find(u8, row, "make") != null);
                if (index == 0) {
                    try t.expect(mem.find(u8, row, "9 B") == null);
                    continue;
                }
                const text = if (theme.width(want[index]) > cols - 4) brief[index] else want[index];
                errdefer std.debug.print("dock {d} expected {s}, got {s}\n", .{ cols, text, row });
                try t.expect(mem.find(u8, row, text) != null);
                const color = if (p.archive_error != null) view.palette().@"error" else view.palette().warning;
                try t.expectEqual(color, w.readCell(theme.width(row[0..mem.find(u8, row, text).?]), y).?.style.fg);
            }
        }
    }
    // Restored results replay their own facts, whatever the limits are now.
    for (all) |task| try projection.update(&view, .{ .background_result = .{ .result = .{
        .id = try task.id.text(a),
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 9,
        .observed_bytes = task.progress.?.observed_bytes,
        .saved_bytes = task.progress.?.saved_bytes,
        .cut = task.progress.?.cut,
        .cut_offset = task.progress.?.cut_offset,
        .archive_error = task.progress.?.archive_error,
        .archive = null,
        .log_incomplete = task.progress.?.log_incomplete,
    } } });
    for (all, want) |task, text| {
        const b = task_view.settled(&view, task.id).?;
        try t.expectEqualStrings(text, try task_view.archiveText(a, .en, b.bg.?, false));
        try t.expect(mem.find(u8, b.doc.text.items, text) != null);
    }
}

test "a narrow busy dock row keeps a cut and an I/O failure whole before its clock" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const all = archiveTasks();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try task_view.setTasks(&view, .{ .rows = all[4..5], .total = 1 });
    view.tasks[0].?.preview("a command so long that no diagnostic could fit behind it if not reserved");
    view.ui.tails[0].id = all[4].id;
    try task_view.lastLine(a, &view.ui.tails[0].line, "last output must yield");
    for ([_]u16{ 44, 60, 80, 100, 160 }) |width| {
        const w = try testWindow(a, width, 3);
        const d = Dock.layout(3, &view, width, 1);
        try d.paint(&view, a, w, 300_000);
        const row = try rowText(a, w, 2);
        try t.expect(mem.find(u8, row, "last output") == null);
        const full = "saved 9/20 B · cut archive_max at byte 9 · archive I/O failure: sync (incomplete)";
        const facts: []const u8 = switch (width) {
            44, 60 => "cut archive_max@9 · I/O failure: sync",
            80 => "saved 9/20 B · cut archive_max@9 · archive I/O failure: sync (incomplete)",
            else => full,
        };
        errdefer std.debug.print("busy {d} expected {s}, got {s}\n", .{ width, facts, row });
        try t.expect(mem.find(u8, row, facts) != null);
        if (width >= 100) try t.expect(mem.endsWith(u8, row, "4m59s/5m"));
    }
    view.tasks[0].?.progress = .{ .saved_bytes = 100000001, .observed_bytes = 100000001, .log_incomplete = true };
    const tiny = try testWindow(a, 24, 3);
    try Dock.layout(3, &view, tiny.width, 1).paint(&view, a, tiny, 300_000);
    try t.expect(mem.find(u8, try rowText(a, tiny, 2), "(incomplete)") != null);
    // A fault gets the entire row instead of leaving a lone clipped command ellipsis.
    view.status = .idle;
    var task = fourTasks()[0].?;
    task.progress = .{ .saved_bytes = 4096, .observed_bytes = 8000, .cut = .archive_max, .cut_offset = 4096, .log_incomplete = true };
    try task_view.setTasks(&view, .{ .rows = &.{task}, .total = 1 });
    const mid = try testWindow(a, 60, 3);
    try Dock.layout(3, &view, 60, 1).paint(&view, a, mid, 4000);
    try t.expectEqualStrings("  ● saved 4096/8000 B · cut archive_max@4096 (incomplete)", try rowText(a, mid, 2));
    try t.expectEqual(view.palette().warning, mid.readCell(4, 2).?.style.fg);
}

test "a staged or unknown row without facts shows its state, not 0/0" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tasks = archiveTasks();
    tasks[0] = .{ .id = tasks[0].id, .state = .staged, .timeout_s = 300 };
    tasks[1] = .{ .id = tasks[1].id, .state = .unknown, .timeout_s = 300 };
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try task_view.setTasks(&view, .{ .rows = tasks[0..2], .total = 2, .unknown = 1 });
    const w = try testWindow(a, 100, 4);
    view.palette().canvas(w);
    const d = Dock.layout(4, &view, w.width, 1);
    try d.paint(&view, a, w, 10000);
    for ([_][]const u8{ "unknown", "staged" }, 1..) |state, i| {
        const row = try rowText(a, w, d.top + @as(u16, @intCast(i)));
        try t.expect(mem.find(u8, row, state) != null and mem.find(u8, row, "saved") == null and mem.find(u8, row, "0/0") == null);
    }
}

test "task rows read the saved prefix by full ID, never discarded bytes or another task's file" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var tasks = archiveTasks();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    view.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, try tasks[1].id.text(a));
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    // Nine saved bytes, then bytes a replaced file holds past the prefix.
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "ABCDEFGH\nDISCARDED\n" });
    try task_view.setTasks(&view, .{ .rows = tasks[0..2], .total = 2, .version = 1 });
    task_view.refreshTails(&view, a, 5000);
    try t.expectEqualStrings("ABCDEFGH", task_view.taskTail(&view, tasks[1].id));
    try t.expectEqualStrings("ABCDEFGH\n", try task_view.followTask(&view, a, tasks[1].id, 5000));
    // Only the observed count grows: the tail stays, the facts move.
    tasks[1].progress.?.observed_bytes = 90_000;
    try task_view.setTasks(&view, .{ .rows = tasks[0..2], .total = 2, .version = 2 });
    try t.expectEqualStrings("ABCDEFGH\n", try task_view.followTask(&view, a, tasks[1].id, 6000));
    try t.expectEqual(90_000, task_view.findTask(&view, tasks[1].id).?.progress.?.observed_bytes);
    // The slot's next occupant has another ID and never borrows this file.
    var reused = tasks[1];
    reused.id.op = 99;
    try task_view.setTasks(&view, .{ .rows = &.{ tasks[0], reused }, .total = 2, .version = 3 });
    task_view.refreshTails(&view, a, 7000);
    try t.expectEqualStrings("", task_view.taskTail(&view, reused.id));
    try t.expectEqualStrings("", try task_view.followTask(&view, a, tasks[1].id, 7000));
}

test "the task window is copied, not borrowed, and the dock comes only from the first slot" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var rows: [150]rt.TaskView = undefined;
    for (&rows, 0..) |*task, i| task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 1, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 60 };
    try task_view.setTasks(&view, .{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    try t.expect(view.window_len == 100 and view.window_next == 100 and view.hidden_tasks == 146);
    rows[0].id.op = 250; // the runtime reuses its buffer
    try t.expectEqual(1, view.window[0].id.op);
    try t.expectEqual(1, view.tasks[0].?.id.op);
    // Progress asks for the next window; the dock keeps the first rows.
    view.task_cursor = 100;
    try task_view.setTasks(&view, .{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 2 });
    try t.expect(view.window_len == 50 and view.window_cursor == 100 and view.window_next == null);
    try t.expectEqual(1, view.tasks[0].?.id.op);
    try t.expectEqual(1, view.task_version);
    // A refresh of the first window from the owner leaves Progress's window alone.
    try task_view.setTasks(&view, .{ .rows = rows[0..100], .total = 150, .next = 100, .version = 3 });
    try t.expect(view.window_cursor == 100 and view.window[0].id.op == 101 and view.task_version == 3);
}

test "popup, picker, Ctrl+O viewer and dock share hints, selection and header" {
    const t = std.testing;
    const margin = kit.margin;
    const Overlay = @import("panel/overlays.zig").Overlay;
    const Popup = @import("slash.zig").Popup;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const cols = 80;

    // The `/` popup: its key hint ends on the last column; the selection is the shared marker.
    const popup = try testWindow(a, cols, 6);
    var p: Popup = .{};
    _ = p.active("/", false);
    p.paint(pal, .en, popup, 0, 6, "/");
    try t.expect(std.mem.endsWith(u8, try rowText(a, popup, 0), "Esc close"));
    const popup_hint = popup.readCell(cols - 1, 0).?.style;
    const popup_marker = popup.readCell(0, 1).?;

    // The rewind picker: header hint flush right, the selected row like the popup's.
    const picker = try testWindow(a, cols, 10);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: Overlay = .{ .tree = .{} };
    try o.tree.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    o.tree.picker.selected = 1;
    try o.render(&ui, a, picker, pal);
    try t.expect(std.mem.endsWith(u8, try rowText(a, picker, 0), "2/2"));
    // A full-window panel's header keeps its margins: the title starts and
    // the badge ends two columns from the edges, on a bar that spans the row.
    try t.expectEqualStrings("Rewind", (try rowText(a, picker, 0))[margin..][0..6]);
    try t.expectEqualStrings("/", picker.readCell(cols - margin - 2, 0).?.char.grapheme);
    for ([_]u16{ 0, 1, cols - 2, cols - 1 }) |x| {
        try t.expectEqualStrings(" ", picker.readCell(x, 0).?.char.grapheme);
        try t.expectEqual(pal.overlay_bg, picker.readCell(x, 0).?.style.bg);
    }
    // Hints share the subtle role on whatever bar they sit.
    try t.expectEqual(pal.subtle, popup_hint.fg);
    try t.expectEqual(popup_hint.fg, picker.readCell(cols - margin - 1, 0).?.style.fg);
    try t.expectEqual(pal.overlay_bg, picker.readCell(cols - margin - 1, 0).?.style.bg);
    const picked = for (0..10) |y| {
        if (std.mem.eql(u8, picker.readCell(0, @intCast(y)).?.char.grapheme, kit.glyph.select)) break @as(u16, @intCast(y));
    } else return error.TestUnexpectedResult;
    try t.expectEqualStrings(kit.glyph.select, popup_marker.char.grapheme);
    try t.expectEqualDeep(popup_marker.style, picker.readCell(0, picked).?.style);
    try t.expectEqual(pal.selection_bg, popup.readCell(cols - 20, 1).?.style.bg);
    try t.expectEqual(pal.selection_bg, picker.readCell(cols - 20, picked).?.style.bg);

    // The Ctrl+O viewer: the same header as the picker, position on the left, close at the right margin.
    for (0..12) |_| try projection.update(&ui, .{ .user = "line" });
    const viewer = try testWindow(a, cols, 12);
    ui.ui.transcript.home();
    try transcript.viewer(&ui, &ui.ui.transcript, a, viewer);
    try t.expect(std.mem.find(u8, try rowText(a, viewer, 11), "L · End ↓") != null);
    try t.expectEqual(popup_hint.fg, viewer.readCell(cols - kit.margin - 1, 11).?.style.fg);
    try t.expect(!std.mem.eql(u8, " ", viewer.readCell(cols - kit.margin - 1, 11).?.char.grapheme));
    try t.expectEqualDeep(picker.readCell(margin, 0).?.style, viewer.readCell(1, 0).?.style);
    try t.expectEqualDeep(picker.readCell(cols / 2, 0).?.style.bg, viewer.readCell(cols / 2, 0).?.style.bg);
    try t.expectEqual(pal.accent, viewer.readCell(1, 0).?.style.fg);

    // The dock: the task hint and the queued-input hint both end on the last column.
    var tasks: View.DockTasks = @splat(null);
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 1, .op = 1 }, .state = .running, .timeout_s = 60, .start_ms = 0 };
    var dock: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .tasks = tasks, .queued = 1 };
    dock.steering.len = 1;
    dock.steering.items[0].id = 1;
    const screen = try testWindow(a, cols, 16);
    try chrome.render(&dock, a, screen, &.{});
    var found: usize = 0;
    for (0..16) |y| {
        const text = try rowText(a, screen, @intCast(y));
        for ([_][]const u8{ "Ctrl+T", "Alt+↑ edit" }) |hint| if (std.mem.endsWith(u8, text, hint)) {
            try t.expectEqual(popup_hint.fg, screen.readCell(cols - 1, @intCast(y)).?.style.fg);
            found += 1;
        };
    }
    try t.expectEqual(2, found);
}

test "only the final group reports edits from a complete turn files record" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer view.deinit();
    for ([_]bool{ false, true }, 1..) |truncated, n| {
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try runCall(&view, "a", "cat main", 0, "ok");
        try runCall(&view, "b", "head main", 0, "ok");
        try projection.update(&view, .{ .answer = "Changing it." });
        try runCall(&view, "c", "touch x y z", 0, "");
        try runCall(&view, "d", "npm test", 0, "ok");
        try projection.update(&view, .{ .answer = "Done." });
        try projection.update(&view, .{ .status = .{ .done = .{} } });
        try projection.appendFiles(&view, .{ .head = @fromBackingInt(n), .truncated = truncated, .files = &.{.{ .path = "main", .status = .M }} });
        const rows = try committedRows(a, &view, 100);
        try t.expectEqualStrings("● Read 1 file (Ctrl+O to expand)", rows[0]);
        const last = rowOf(rows, "ran 1 shell command") orelse return error.MissingGroup;
        try t.expectEqualStrings(if (truncated) "● Ran tests, ran 1 shell command (Ctrl+O to expand)" else "● Edited 1 file, ran tests, ran 1 shell command (Ctrl+O to expand)", rows[last]);
    }
}

test "retry keeps the viewer byte position but cancels a selection in replaced text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .read_images = false };
    const vp = &view.ui.transcript;
    const chat = &view.ui.chat;
    const wide = try testWindow(a, 70, 12);
    const narrow = try testWindow(a, 14, 6);
    _ = try view.block(.user, "alpha", false);
    _ = try view.block(.thought, "hidden", false);
    _ = try view.block(.assistant, "界界界界界界界界\n\n| Key | 名 |\n|---|---|\n| 1 | 界 |\n\n![image](x.png)", false);
    try projection.update(&view, .{ .text = "partial" });
    try transcript.viewer(&view, vp, a, wide);
    const row = view.blocks.items[3].first_row;
    try transcript.paint(&view, chat, a, narrow, 0);
    try t.expect(view.rows(vp).selectionRow(0) == null);
    try transcript.viewer(&view, vp, a, wide);
    try t.expectEqual(row, view.blocks.items[3].first_row);
    vp.selection.range = .{ .anchor = .{ .row = row, .col = 2 }, .focus = .{ .row = row, .col = 6 } };
    vp.anchor = .{ .block = 3, .serial = view.blocks.items[3].serial, .byte = 1 };
    try projection.update(&view, .rollback);
    try projection.update(&view, .{ .text = "replacement" });
    try view.syncUi();
    try transcript.copy(&view, vp);
    try t.expectEqual(view.blocks.items[3].serial, vp.anchor.?.serial);
    try t.expectEqual(1, vp.anchor.?.byte);
    try t.expect(vp.selection.range == null and view.pending.items.len == 0);
}

test "reordered command anchors survive on hidden surfaces; history replacement clears all" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for ([_][]const u8{ "a", "b" }) |id| try projection.update(&view, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    try view.syncUi();
    const serial = view.callAt(0).serial;
    const ports = [_]*@import("viewport.zig"){ &view.ui.chat, &view.ui.transcript, &view.ui.progress };
    for (ports) |vp| vp.anchor = .{ .serial = serial, .block = 0, .on_command = true };
    try projection.update(&view, .{ .tool_started = "b" });
    try view.syncUi();
    for (ports) |vp| try t.expect(vp.anchor.?.block == 1 and vp.anchor.?.on_command);
    view.ui.commit = .{ .block = 1, .row = 2 };
    view.changes.close = .progress;
    try view.syncUi();
    try t.expect(view.ui.chat.anchor != null and view.ui.transcript.anchor != null and view.ui.commit.row == 2);
    view.clearHistory();
    try view.syncUi();
    for (ports) |vp| try t.expect(vp.anchor == null and vp.laid_blocks == 0);
    try t.expect(view.ui.commit.block == 0 and view.ui.commit.row == 0);
}

test "a dirty Bash member invalidates the folded head but not its expanded sibling" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try projection.update(&view, .{ .status = .{ .working = .{} } });
    try runCall(&view, "a", "echo A", 0, "A");
    try projection.update(&view, .{ .tool_call = .{ .call_id = "b", .args = .{ .command = "echo B" } } });
    try projection.update(&view, .{ .tool_started = "b" });
    const w = try testWindow(a, 40, 10);
    try transcript.viewer(&view, &view.ui.transcript, a, w);
    try transcript.followTail(&view, &view.ui.progress, a, w);
    try projection.update(&view, .{ .tool_preview = .{ .id = "b", .text = "B", .total = 1 } });
    try view.syncUi();
    try t.expectEqual(0, view.ui.progress.laid_blocks);
    try t.expectEqual(1, view.ui.transcript.laid_blocks);
}

fn chatText(a: A, view: *View, editor: *const Editor, width: u16) ![]const u8 {
    const w = try testWindow(a, width, if (width == 120) 40 else 20);
    try chrome.render(view, a, w, editor);
    var text: Bytes = .empty;
    for (0..w.height) |y| {
        try text.appendSlice(a, try rowText(a, w, @intCast(y)));
        try text.append(a, '\n');
    }
    return text.items;
}

test "chat actions follow the draft, search, popup, queue and live turn" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]u16{ 60, 120 }) |width| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
        var ed: Editor = .{};
        const idle = try chatText(a, &view, &ed, width);
        try t.expect(mem.find(u8, idle, "Message Hanu… (/ for commands, /help for keys)") != null);
        try t.expect(mem.find(u8, try chatText(a, &view, &ed, 35), "(/ ") == null);
        for ([_][]const u8{ "Ctrl+T", "Ctrl+P", "Enter send", "Alt+↑", "Esc to interrupt" }) |key| try t.expect(mem.find(u8, idle, key) == null);
        try t.expect(mem.find(u8, idle, "/context") != null);
        for ([_][]const u8{ "/model", "/effort" }) |key| try t.expect(mem.find(u8, idle, key) == null);
        try ed.set(a, "Hello");
        const draft = try chatText(a, &view, &ed, width);
        try t.expect(mem.find(u8, draft, "Enter send") != null and mem.find(u8, draft, "/help") == null);
        const enter: v.Key = .{ .codepoint = v.Key.enter };
        try t.expectEqual(.submit, try ed.press(a, enter, false, false, 0));
        view.status = .working;
        try t.expect(mem.find(u8, try chatText(a, &view, &ed, width), "Enter queue") != null);
        try t.expectEqual(.submit, try ed.press(a, enter, false, true, 1));
        _ = try ed.press(a, .{ .codepoint = v.Key.enter, .mods = .{ .alt = true } }, false, true, 1);
        try t.expectEqualStrings("Hello\n", ed.bytes.items);
        view.steering = queuedInputs();
        view.queued = 16;
        const busy = try chatText(a, &view, &ed, width);
        try t.expect(mem.find(u8, busy, "Alt+↑") == null and mem.find(u8, busy, "Enter send") == null and mem.find(u8, busy, "Enter queue") == null);
        ed.clear(a);
        const empty = try chatText(a, &view, &ed, width);
        for ([_][]const u8{ "Ctrl+T", "Alt+↑ edit", "Esc to interrupt" }) |key| try t.expect(mem.find(u8, empty, key) != null);
        try t.expectEqual(.thinking, try ed.press(a, .{ .codepoint = 't', .mods = .{ .ctrl = true } }, false, true, 1));
        try t.expectEqual(.recall, try ed.press(a, .{ .codepoint = v.Key.up, .mods = .{ .alt = true } }, false, true, 1));
        try ed.set(a, "/br");
        const popup = try chatText(a, &view, &ed, width);
        try t.expect(mem.find(u8, popup, "Esc to interrupt") == null and mem.find(u8, popup, "Enter run") == null);
        ed.clear(a);
        _ = try ed.press(a, .{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false, true, 2);
        const search = try chatText(a, &view, &ed, width);
        for ([_][]const u8{ "Esc to interrupt", "Enter edit", "Alt+↑", "Ctrl+B" }) |key| try t.expect(mem.find(u8, search, key) == null);
        const esc: v.Key = .{ .codepoint = v.Key.escape };
        try t.expectEqual(.none, try ed.press(a, esc, false, true, 3));
        try t.expectEqual(.cancel, try ed.press(a, esc, false, true, 4));
        view.status = .idle;
        view.tasks = fourTasks();
        try t.expect(mem.find(u8, try chatText(a, &view, &ed, width), "Ctrl+T") != null);
    }
}

test "Chinese chat chrome includes no English actions at either width" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| for ([_]u16{ 60, 120 }) |width| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang, .tasks = fourTasks(), .steering = queuedInputs(), .queued = 16 };
        var ed: Editor = .{};
        const idle = try chatText(a, &view, &ed, width);
        try t.expect(mem.find(u8, idle, "/help") != null);
        view.status = .working;
        const busy = try chatText(a, &view, &ed, width);
        _ = try ed.press(a, .{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false, true, 1);
        const all = try mem.concat(a, u8, &.{ idle, busy, try chatText(a, &view, &ed, width) });
        for ([_][]const u8{ "Message Hanu", "Queue another", " edit", " queued ", "paused", " to manage", "running", "waiting", "timeout", "History", "search:", "no history", "progress", "interrupt", "ctx " }) |en| try t.expect(mem.find(u8, all, en) == null);
    };
}

test "dock headings fit whole groups, offer Advisor /bg without per-task commands, and tiny fallback keeps all three counts" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "low", .role = .advisor, .tasks = fourTasks() };
    var editor: Editor = .{};
    view.tasks[0].?.progress = .{ .observed_bytes = 15, .saved_bytes = 15 };
    for (view.tasks[1..4], [_]@FieldType(rt.TaskView, "state"){ .ready, .staged, .unknown }) |*entry, state| entry.*.?.state = state;
    const wide = try chatText(a, &view, &editor, 120);
    try t.expect(mem.find(u8, wide, "Ctrl+T · /bg") != null);
    for ([_][]const u8{ "/bg cancel", "/pager", "waiting" }) |cmd| try t.expect(mem.find(u8, wide, cmd) == null);
    const narrow = try chatText(a, &view, &editor, 60);
    try t.expect(mem.find(u8, narrow, "15 B") == null and mem.find(u8, narrow, "/bg") == null);
    try editor.set(a, "draft");
    const draft = try chatText(a, &view, &editor, 120);
    try t.expect(mem.find(u8, draft, "/bg") == null and mem.find(u8, draft, "/pager") == null);
    view.status = .working;
    view.reduced_motion = true;
    view.queued = 1;
    view.steering.len = 1;
    try view.todo.update(a, "- [x] inspect\n- [>] run\n- [ ] finish", 0);
    var tasks = archiveTasks();
    for (tasks[0..5], [_]@FieldType(rt.TaskView, "state"){ .running, .cancel_requested, .staged, .ready, .ready }) |*task, state| {
        task.state = state;
        task.progress = null;
    }
    try task_view.setTasks(&view, .{ .rows = tasks[0..5], .total = 5 });
    for (std.enums.values(m.Language)) |lang| {
        view.lang = lang;
        const words = @import("i18n.zig").of(lang);
        for ([_]u16{ 60, 80, 140, 150 }) |width| {
            const w = try testWindow(a, width, 18);
            try chrome.render(&view, a, w, &.{});
            const d = Dock.layout(14, &view, width, 2);
            const head = try rowText(a, w, d.top + (if (d.split) 0 else d.plan));
            try t.expect(mem.find(u8, head, "…") == null and mem.find(u8, head, "Ctrl+T") != null);
            try t.expect(mem.find(u8, head, words.viewer.running) != null and mem.find(u8, head, try @import("turn_status.zig").counted(a, words.chat.more, if (d.split) 2 else 3)) != null);
            // "finished" is the last count to drop: in English it needs more than 140 columns.
            if (width == 150 or (width == 140 and lang != .en)) try t.expect(mem.find(u8, head, words.chat.ready) != null);
        }
        const tiny = try testWindow(a, 32, 6);
        try chrome.render(&view, a, tiny, &.{});
        const status = try rowText(a, tiny, 1);
        for ([_][]const u8{ words.chat.steer, words.chat.bg, words.turn.todo, "1/3" }) |label| try t.expect(mem.find(u8, status, label) != null);
        try t.expect(mem.find(u8, status, "…") == null);
    }
}

test "movable commands keep whole short bindings beside Esc" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = .@"zh-TW", .status = .working };
    view.movable = .{ .token = .{ .key = .{ .epoch = .initial, .attempt = 1 }, .ordinal = 1 }, .start_ms = 0 };
    for ([_]bool{ false, true }) |tmux| {
        view.tmux = tmux;
        const w = try testWindow(a, if (tmux) 36 else 30, 2);
        try chrome.statusLine(&view, a, w, 0, 2001, .{}, .{});
        try t.expect(mem.endsWith(u8, try rowText(a, w, 0), if (tmux) " · Ctrl+B Ctrl+B · Esc 中斷" else " · Ctrl+B · Esc 中斷"));
        try chrome.statusLine(&view, a, theme.strip(w, 0, 20), 1, 2001, .{}, .{});
        try t.expect(mem.find(u8, try rowText(a, w, 1), "Ctrl") == null);
    }
}

test "silent tasks reserve no archive row or pager hint but keep failures" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (std.enums.values(m.Language)) |lang| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        var task = fourTasks()[0].?;
        for ([_]bool{ false, true }) |failed| {
            task.progress = if (failed) .{ .log_incomplete = true, .archive_error = .open } else .{};
            try task_view.setTasks(&view, .{ .rows = &.{task}, .total = 1 });
            const dock = try chatText(a, &view, &.{}, 120);
            try t.expectEqual(failed, mem.find(u8, dock, "open") != null);
            if (!failed) try t.expect(mem.find(u8, dock, "0/0 B") == null and mem.find(u8, dock, "/pager") == null);
            const lines = try (@import("panel/progress.zig"){}).lines(a, &view, 3000);
            try t.expectEqual(failed, lines.list[1].facts != null);
        }
    }
}

test "Chinese host notices translate facts without touching identifiers or shell data" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| for ([_]u16{ 60, 120 }) |width| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        try view.logLine(.{ .level = .warn, .kind = .api_unconfirmed, .text = "new wording" });
        try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .calls = &.{.{ .call_id = "ab", .state = .cancelled, .command = "echo keep" }} } });
        try projection.update(&view, .{ .background_result = .{ .result = cancelledResult("bg-1-2-3") } });
        try projection.update(&view, .{ .effects_unknown = .{ .intents = 0, .bg_id = "bg-1-2-4" } });
        const all = try mem.join(a, "\n", try committedRows(a, &view, width));
        for ([_][]const u8{ "echo keep", "bg-1-2-3", "bg-1-2-4", "Responses", "/ack-effects" }) |kept| try t.expect(mem.find(u8, all, kept) != null);
        for ([_][]const u8{ "warning:", "assuming", "Interrupted", "while running", "not started", "cancelled", "no exit code", "running:", "origin #", "saved ", "no archive", "memory:", "may have run" }) |en| try t.expect(mem.find(u8, all, en) == null);
    };
}

test "a finished task names its exit code in the words Bash cells use" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var result = cancelledResult("bg-1-2-3");
    result.status = .exited;
    result.exit_code = 1;
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| {
        const want = try a.print("bg-1-2-3 · {s} 1 · ", .{@import("i18n.zig").of(lang).viewer.exit});
        try t.expect(mem.startsWith(u8, try @import("notices.zig").resultLabel(a, lang, result), want));
    }
}

test "keyed notices and status actions are never clipped or advertised late" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (std.enums.values(m.Language)) |lang| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        var editor: Editor = .{};
        const keys = view.words();
        _ = try chatText(a, &view, &editor, 120);
        const idle_top = view.ui.live_top;
        try view.notify(.exit_again);
        editor.armed = view.now();
        try t.expect(mem.find(u8, try chatText(a, &view, &editor, 60), keys.exit_again) != null);
        try t.expect(mem.find(u8, try chatText(a, &view, &editor, 16), "Ctrl+C") == null);
        editor.armed = view.now() - 1600;
        try t.expect(mem.find(u8, try chatText(a, &view, &editor, 120), "Ctrl+C") == null);
        try t.expectEqual(idle_top, view.ui.live_top);
        try view.notify(.exit_again);
        view.status = .blocked;
        const blocked = try chatText(a, &view, &editor, 120);
        try t.expect(mem.find(u8, blocked, @import("i18n.zig").of(lang).viewer.blocked) != null);
        try t.expectEqual(idle_top - 1, view.ui.live_top);
        const words = @import("i18n.zig").of(lang);
        view.status = .working;
        for (5..55) |width| {
            const row = try chatText(a, &view, &editor, @intCast(width));
            if (mem.find(u8, row, "Esc") != null) try t.expect(mem.find(u8, row, words.turn.interrupt) != null);
        }
    }
}

test "only tagged notices are translated, not arbitrary text with identical wording" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = .@"zh-TW" };
    const en = &@import("i18n.zig").of(.en).chat;
    try view.note(en.editor_limit);
    try t.expectEqualStrings(en.editor_limit, view.hint.items);
    try view.logLine(.{ .level = .warn, .text = en.api_warning });
    try t.expectEqualStrings(en.api_warning, view.blocks.items[0].doc.text.items);
}

test "Chinese /bg receipts use the answer kind and keep task data" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        for ([_]rt.BgAnswer{ .{ .kind = .requested }, .{ .kind = .not_found }, .{ .kind = .finished }, .{ .kind = .discarded } }) |answer| {
            try projection.update(&view, .{ .bg_list = answer });
            const message = view.blocks.items[view.blocks.items.len - 1].doc.text.items;
            view.lang = .en;
            const en = try @import("notices.zig").bgAnswer(a, &view, answer);
            view.lang = lang;
            try t.expect(message.len != 0 and !mem.eql(u8, message, en));
        }
        var task = fourTasks()[0].?;
        task.state = .running;
        task.progress = .{ .observed_bytes = 9, .saved_bytes = 7, .log_incomplete = true };
        try projection.update(&view, .{ .bg_list = .{ .list = .{ .running = 1, .total = 1, .rows = &.{task}, .recent = &.{cancelledResult("bg-2-1-4")} } } });
        const text = view.blocks.items[view.blocks.items.len - 1].doc.text.items;
        for ([_][]const u8{ "bg-12-3-1", "bg-2-1-4", "7/9 B", mem.sliceTo(&task.command, 0) }) |data| try t.expect(mem.find(u8, text, data) != null);
        for ([_][]const u8{ " tasks", " task ", "saved ", "incomplete", "cancelled" }) |english| try t.expect(mem.find(u8, text, english) == null);
    }
}

test "interrupted answer replaces previews and has one localized caption live and restored" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "interrupted", "已中斷", "已中断" }) |lang, caption| {
        for ([_]bool{ false, true }) |restored| {
            var view: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
            defer view.deinit();
            try projection.update(&view, .{ .user = "ask" });
            if (restored) {
                try projection.restoreNode(&view, a, .{ .model_turn = .{ .status = .interrupted, .assistant_text = "joined" } });
                try projection.update(&view, .{ .published = @fromBackingInt(2) });
            } else {
                try projection.update(&view, .{ .reasoning = "private" });
                try projection.update(&view, .{ .text = "preview" });
                _ = try view.block(.stop, "", false); // a local notice between previews
                try projection.update(&view, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "never" } } });
                try projection.update(&view, .rollback);
                try projection.update(&view, .{ .published = @fromBackingInt(2) });
                projection.dropUnpublished(&view);
                try projection.update(&view, .{ .interrupted = .{ .action = .cancel, .answer = "joined", .calls = &.{
                    .{ .call_id = "x", .command = "never", .state = .not_started },
                } } });
                try t.expectEqual(0, view.calls.items.len);
            }
            const rows = try committedRows(a, &view, 80);
            const text = try mem.join(a, "\n", rows);
            try t.expectEqual(1, mem.count(u8, text, caption));
            try t.expectEqual(1, mem.count(u8, text, "joined"));
            try t.expectEqual(rowOf(rows, "joined").? + 1, rowOf(rows, caption).?);
            for ([_][]const u8{ "private", "preview", "never" }) |gone| try t.expect(mem.find(u8, text, gone) == null);
        }
    }
}

test "feedback_ack updates localized feedback without masking errors, retries, pending effects or incomplete turns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    for (std.enums.values(m.Language)) |lang| {
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        const words = &@import("i18n.zig").of(lang).feedback;

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-1", .saved = true, .binding = .bound } });
        try t.expectEqualStrings(words.saved, view.feedback.items);

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-2", .saved = true, .binding = .pending } });
        try t.expectEqualStrings(words.saved_pending, view.feedback.items);

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-3", .saved = true, .deduplicated = true } });
        try t.expectEqualStrings(words.deduplicated, view.feedback.items);

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-4", .saved = false, .@"error" = "FeedbackQueueFull" } });
        try t.expectEqualStrings(words.queue_full, view.feedback.items);

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-5", .saved = false, .@"error" = "FeedbackUnavailable" } });
        try t.expectEqualStrings(words.unavailable, view.feedback.items);

        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-6", .saved = false, .@"error" = "DiskFull" } });
        const want_fail = try @import("turn_status.zig").substitute(a, words.failed, "DiskFull");
        try t.expectEqualStrings(want_fail, view.feedback.items);

        // Status line must never let feedback_ack mask errors, retry waits, or unknown effects.
        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-7", .saved = true, .binding = .bound } });

        // 1. Error status stays visible ahead of feedback.
        view.status = .@"error";
        view.problem.clearRetainingCapacity();
        try view.problem.appendSlice(a, "ProviderDown");
        const w = try testWindow(a, 80, 4);
        try chrome.statusLine(&view, a, w, 0, 1000, .{}, .{});
        const err_row = try rowText(a, w, 0);
        try t.expect(mem.find(u8, err_row, "ProviderDown") != null);

        // 2. Retry wait stays visible ahead of feedback.
        view.status = .working;
        view.retry_at = 6000;
        view.retry_n = 1;
        view.retry_max = 3;
        view.retry_reason.clearRetainingCapacity();
        try view.retry_reason.appendSlice(a, "RateLimit");
        try chrome.statusLine(&view, a, w, 1, 1000, .{}, .{});
        const retry_row = try rowText(a, w, 1);
        try t.expect(mem.find(u8, retry_row, "1/3") != null);
        try t.expect(mem.find(u8, retry_row, "RateLimit") != null);

        // 3. Pending effects warning stays visible ahead of feedback.
        view.retry_at = 0;
        view.status = .idle;
        view.unknown_effects = 2;
        try chrome.statusLine(&view, a, w, 2, 1000, .{}, .{});
        const eff_row = try rowText(a, w, 2);
        try t.expect(mem.find(u8, eff_row, "/ack-effects") != null);

        // 4. Incomplete turn marker in the transcript stays intact after feedback_ack.
        try projection.restoreNode(&view, a, .{ .model_turn = .{ .status = .incomplete, .assistant_text = "partial answer" } });
        try projection.update(&view, .{ .published = @fromBackingInt(2) });
        try projection.update(&view, .{ .feedback_ack = .{ .id = "fb-8", .saved = true, .binding = .bound } });
        const committed = try mem.join(a, "\n", try committedRows(a, &view, 80));
        try t.expect(mem.find(u8, committed, "partial answer") != null);
        try t.expect(mem.find(u8, committed, @import("i18n.zig").of(lang).chat.incomplete) != null);
    }
}

fn chatRows(a: A, view: *View, w: v.Window) ![]const []const u8 {
    view.palette().canvas(w);
    try transcript.paint(view, &view.ui.chat, a, w, 0);
    const rows = try a.alloc([]const u8, w.height);
    for (rows, 0..) |*row, i| row.* = try rowText(a, w, @intCast(i));
    return rows;
}

fn writeBgArchive(a: A, dir: std.Io.Dir, id: []const u8, data: []const u8) ![]const u8 {
    var buf: [128]u8 = undefined;
    const path = try a.dupe(u8, try m.task.archivePath(&buf, id));
    try dir.createDirPath(std.testing.io, "artifacts/bg");
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    return path;
}

fn exitedResult(id: []const u8, code: u8, path: ?[]const u8, bytes: usize) m.BackgroundResult {
    var r = cancelledResult(id);
    r.status = .exited;
    r.exit_code = code;
    r.archive = path;
    r.observed_bytes = bytes;
    r.saved_bytes = bytes;
    return r;
}

test "settlement owns the verified last three or five nonempty lines without opening its archive, even after unlink, with complete expanded facts" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const data = "line1\nline2\nline3\nline4\n\nold\rline5\r\n  \n\x1b[1mline6\x1b[0m\n\x1b[0m\n";
    // Bytes beyond `saved_bytes`, and a slow or replaced file, must not matter: the report brings the tail.
    for ([_]u8{ 0, 1 }, [_][]const u8{ data ++ "discarded\n", "discarded\n" }) |code, file| {
        var view: View = .{ .a = t.allocator, .io = t.io, .host = "h", .model = "m", .effort = "low", .session_dir = tmp.dir };
        defer view.deinit();
        var task: rt.TaskView = .init("bg-3-1-2", 90);
        task.state = .running;
        task.preview("make check");
        try task_view.setTasks(&view, .{ .rows = &.{task}, .total = 1 });
        try task_view.setTasks(&view, .{});
        const path = try writeBgArchive(a, tmp.dir, "bg-3-1-2", file);
        var result = exitedResult("bg-3-1-2", code, path, data.len);
        result.duration_ms = 61_000;
        result.finish = .{ .running = 2, .memory = .{ .available = 1 << 30, .total = 8 << 30 } };
        try projection.update(&view, .{ .background_result = .{ .result = result, .tail = data } });
        try tmp.dir.deleteFile(t.io, path);
        const pal = view.palette();
        const w = try testWindow(a, 140, 24);
        const rows = try chatRows(a, &view, w);
        const expected: usize = if (code == 0) 3 else 5;
        try t.expectEqualStrings("● Background(make check) (Ctrl+O to expand)", rows[0]);
        try t.expectEqual(if (code == 0) pal.success else pal.@"error", w.readCell(0, 0).?.style.fg);
        try t.expect(w.readCell(2, 0).?.style.bold);
        try t.expectEqual(if (code == 0) pal.muted else pal.@"error", w.readCell(5, 1).?.style.fg);
        try t.expect(mem.startsWith(u8, rows[1], try a.print("  ⎿  bg-3-1-2 · exited {d} · 1m01s", .{code})) and mem.endsWith(u8, rows[1], "/pager bg-3-1-2"));
        for (0..expected) |n| try t.expectEqualStrings(try a.print("     line{d}", .{7 - expected + n}), rows[n + 2]);
        try t.expectEqualStrings("", rows[expected + 2]);
        view.ui.chat.fold = .expanded;
        const expanded = try chatRows(a, &view, w);
        const text = try mem.join(a, "\n", expanded);
        for ([_][]const u8{ "origin #1", try a.print("saved {d}/{d} B", .{ data.len, data.len }), path, "running: 2", "memory: 1.00 GiB available of 8.00 GiB", "line6" }) |fact| try t.expect(mem.find(u8, text, fact) != null);
        try t.expect(mem.find(u8, text, "bg bg-") == null);
        try t.expectEqualStrings(path, mem.trim(u8, expanded[rowOf(expanded, path).?], " "));
        for ([_][]const u8{ "line1", "discarded", "old", "Ctrl+O" }) |absent| try t.expect(mem.find(u8, text, absent) == null);
    }
}

test "settlements: archive faults override exit zero, cancellation is muted and a launch failure keeps fd_headroom" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var bad = exitedResult("bg-3-1-1", 0, null, 0);
    bad.log_incomplete = true;
    bad.archive_error = .open;
    var failed = cancelledResult("bg-3-1-3");
    failed.status = .spawn_failed;
    failed.cause = "fd_headroom";
    failed.headroom = .{ .limit = 120, .use = 80, .need = 10 };
    for ([_]m.BackgroundResult{ bad, cancelledResult("bg-3-1-2"), failed }) |res|
        try projection.update(&view, .{ .background_result = .{ .result = res } });
    const w = try testWindow(a, 128, 24);
    const rows = try chatRows(a, &view, w);
    const pal = view.palette();
    for ([_]v.Color{ pal.@"error", pal.muted, pal.@"error" }, 0..) |color, i| try t.expectEqual(color, w.readCell(0, @intCast(i * 3)).?.style.fg);
    try t.expect(mem.find(u8, rows[1], "archive I/O failure: open (incomplete)") != null and mem.find(u8, rows[6], "Background(bg-3-1-3)") != null);
    view.ui.chat.fold = .expanded;
    const expanded = try chatRows(a, &view, w);
    try t.expect(rowOf(expanded, "fd_headroom") != null and rowOf(expanded, "limit=120, use=80, need=10, reserve=64") != null);
}

test "replay hydrates only the latest sixteen settlements and never looks past a four KiB tail" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .session_dir = tmp.dir };
    var history: [18]*const m.EventNode = undefined;
    const data = "outside\n" ++ @as([4096]u8, @splat(' ')) ++ "\ninside\n";
    for (&history, 1..) |*dst, i| {
        const id = try a.print("bg-{d}-1-1", .{i});
        var r = cancelledResult(id);
        // Bytes beyond `saved_bytes` are not part of the result.
        r.archive = try writeBgArchive(a, tmp.dir, id, data ++ "discarded\n");
        r.saved_bytes = data.len;
        r.observed_bytes = data.len;
        const node = try a.create(m.EventNode);
        node.* = .{ .id = @fromBackingInt(@intCast(i)), .parent_id = @fromBackingInt(@intCast(i - 1)), .kind = .{ .background_result = r } };
        dst.* = node;
    }
    try projection.replay(&view, &history);
    try t.expectEqual(18, view.blocks.items.len);
    for (view.blocks.items, 0..) |*b, i| try t.expectEqualStrings(if (i < 2) "" else "inside", b.preview.items);
}

test "/bg gives each task one row with its command, and a second one only for a damaged log" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Frozen = struct {
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(1_000_000 * std.time.ns_per_ms);
        }
    };
    var vtable = t.io.vtable.*;
    vtable.now = Frozen.now;
    const io: std.Io = .{ .userdata = t.io.userdata, .vtable = &vtable };
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][6][]const u8{
        .{ "2 background tasks running", "running", "unknown", "exited 1", "exited 0", "finished" },
        .{ "2 項背景工作執行中", "執行中", "未知", "結束代碼 1", "結束代碼 0", "已結束" },
        .{ "2 个后台任务运行中", "运行中", "未知", "退出码 1", "退出码 0", "已结束" },
    }) |lang, words| {
        var view: View = .{ .a = a, .io = io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        const now = view.now();
        var rows = [_]rt.TaskView{
            .{ .slot = 2, .id = try m.task.Id.parse("bg-2-1-1"), .state = .running, .timeout_s = 600, .start_ms = now - 72_500, .progress = .{ .saved_bytes = 7, .observed_bytes = 7 } },
            .{ .slot = 105, .id = try m.task.Id.parse("bg-123-1-2"), .state = .running, .timeout_s = 600, .start_ms = now - 8_500, .progress = .{ .saved_bytes = 4, .observed_bytes = 9, .cut = .archive_max, .cut_offset = 4, .log_incomplete = true } },
            .{ .slot = 106, .id = try m.task.Id.parse("bg-123-1-3"), .state = .unknown, .timeout_s = 600 },
            .{ .slot = 107, .id = try m.task.Id.parse("bg-123-1-4"), .state = .ready, .timeout_s = 600 },
        };
        rows[0].preview("zig build test --summary all");
        rows[1].preview("make 檢查全部翻譯與文件");
        // A settled task keeps the command seen while it ran.
        var done: rt.TaskView = .{ .id = try m.task.Id.parse("bg-1-1-1"), .state = .running, .timeout_s = 600 };
        done.preview("echo failed; exit 1");
        try view.titles.append(a, .{ .id = done.id, .command = done.command });
        var recent: [16]m.BackgroundResult = undefined;
        recent[0] = exitedResult("bg-1-1-1", 1, "kept", 53);
        recent[1] = exitedResult("bg-1-1-2", 0, null, 53);
        for (recent[2..], 3..) |*result, i| result.* = cancelledResult(try a.print("bg-1-1-{d}", .{i}));
        recent[15].status = .spawn_failed;
        recent[15].cause = "ProcessFdQuotaExceeded";
        const report: rt.Report = .{ .bg_list = .{ .list = .{ .total = rows.len + 2, .running = 2, .rows = &rows, .recent = &recent } } };
        try projection.update(&view, report);
        const text = view.blocks.items[view.blocks.items.len - 1].doc.text.items;
        for ([_][]const u8{ "origin", "slot", "kept", "max_tasks", "7/7", "GiB", "need=" }) |gone| try t.expect(mem.find(u8, text, gone) == null);
        var lines = mem.splitScalar(u8, text, '\n');
        try t.expectEqualStrings(words[0], lines.next().?);
        const first = lines.next().?;
        const second = lines.next().?;
        try t.expect(mem.startsWith(u8, first, "bg-2-1-1    ") and mem.find(u8, first, words[1]) != null and mem.endsWith(u8, first, "  1m12s  zig build test --summary all"));
        try t.expect(mem.startsWith(u8, second, "bg-123-1-2  ") and mem.endsWith(u8, second, "     8s  make 檢查全部翻譯與文件"));
        const fault = lines.next().?;
        try t.expect(mem.startsWith(u8, fault, "  ") and mem.find(u8, fault, "4/9 B") != null and mem.find(u8, fault, "archive_max") != null);
        try t.expectEqualStrings(words[2], mem.trim(u8, lines.next().?["bg-123-1-3".len..], " "));
        // Its exit status is not settled yet, but it no longer runs.
        try t.expectEqualStrings(words[5], mem.trim(u8, lines.next().?["bg-123-1-4".len..], " "));
        try t.expect(mem.find(u8, lines.next().?, "2") != null); // two tasks beyond the page
        const failed = lines.next().?;
        try t.expect(mem.find(u8, failed, words[3]) != null and mem.endsWith(u8, failed, "  echo failed; exit 1"));
        try t.expect(mem.find(u8, lines.next().?, words[4]) != null);
        try t.expectEqual(14, mem.count(u8, lines.rest(), "\n") + 1);
        // Every line keeps one row at every width, except the facts of the damaged log.
        for ([_]u16{ 30, 50, 120 }) |width| {
            var page: View = .{ .a = a, .io = io, .host = "local", .model = "m", .effort = "low", .lang = lang };
            try projection.update(&page, report);
            const shown = try committedRows(a, &page, width);
            var filled: usize = 0;
            for (shown) |row| filled += @intFromBool(row.len != 0);
            const facts = rowOf(shown, "bg-123-1-3").? - rowOf(shown, "4/9 B").?;
            try t.expect(rowOf(shown, "archive_max") != null and (facts == 1 or width < 120));
            try t.expectEqual(1 + rows.len + facts + 1 + recent.len, filled);
            // The long cause of one result leaves the others their time and the start of their command.
            const first_row = shown[rowOf(shown, "bg-2-1-1").?];
            try t.expectEqual(width < 120, mem.endsWith(u8, first_row, "…"));
            if (width >= 50) try t.expect(mem.find(u8, first_row, "1m12s  zig b") != null);
        }
    }
}

test "a settlement preview that cannot be allocated is dropped and the card stays" {
    const t = std.testing;
    const report: rt.Report = .{ .background_result = .{ .result = exitedResult("bg-3-1-2", 0, null, 5), .tail = "done\n" } };
    var card: usize = 0;
    for ([_]bool{ false, true }) |tail| {
        var counted = t.FailingAllocator.init(t.allocator, .{ .fail_index = if (tail) card else std.math.maxInt(usize) });
        var view: View = .{ .a = counted.allocator(), .io = t.io, .host = "h", .model = "m", .effort = "low" };
        defer view.deinit();
        var r = report;
        if (!tail) r.background_result.tail = "";
        try projection.update(&view, r);
        card = counted.alloc_index;
        try t.expectEqual(tail, counted.has_induced_failure);
        try t.expectEqual(1, view.blocks.items.len);
        try t.expectEqualStrings("", view.blocks.items[0].preview.items);
    }
}

test "clipped settlement preview selection stops before the ellipsis for ASCII and wide graphemes" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const data = "abcdef\nabcd界f\nfit\n";
    const path = try m.task.archivePath(try a.create([128]u8), "bg-4-1-1");
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    try projection.update(&ui, .{ .background_result = .{ .result = exitedResult("bg-4-1-1", 0, path, data.len), .tail = data } });
    const c = ui.cellCtx(&ui.ui.chat, a, 0);
    for ([_]struct { u16, usize, []const u8 }{ .{ 10, 2, "abcd" }, .{ 11, 3, "abcd" }, .{ 10, 4, "fit" } }) |case| {
        const sel = (try cells.selectable(&ui.blocks.items[0], c, case[0], case[1])).?;
        var out: Bytes = .empty;
        var it = sel.glyphs();
        while (it.next()) |g| try out.appendSlice(a, g.text);
        try t.expectEqualStrings(case[2], out.items);
    }
}

test "the line about a left-out picture stays in the transcript after the turn, in each language" {
    const t = std.testing;
    for ([_]m.Language{ .en, .@"zh-CN", .@"zh-TW" }, [_][]const u8{
        "▲ The answer included a picture, which was not saved",
        "▲ 回答含有图片，未保存",
        "▲ 回答含有圖片，未保存",
    }) |lang, line| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var view: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .lang = lang };
        try projection.update(&view, .{ .status = .{ .working = .{} } });
        try projection.update(&view, .{ .answer = "here" });
        try projection.update(&view, .{ .diagnostic = m.feedback.picture_omitted });
        try projection.update(&view, .{ .status = .{ .done = .{} } });
        const rows = try committedRows(a, &view, 80);
        const at = rowOf(rows, line) orelse return error.MissingLine;
        try t.expect(rowOf(rows, "here").? < at);
        try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", rows), "▲"));
    }
}
