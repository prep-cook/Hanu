const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const projection = @import("../projection.zig");
const task_view = @import("../tasks_view.zig");
const View = @import("../view.zig");
const cells = @import("../cells.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Progress = @import("progress.zig");
const lines = Progress.lines;
const Action = Progress.Action;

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

/// The display column where `needle` starts in a painted row.
fn column(row_text: []const u8, needle: []const u8) usize {
    return theme.width(row_text[0..mem.find(u8, row_text, needle).?]);
}

fn screenRows(a: A, w: v.Window) ![]const []const u8 {
    const rows = try a.alloc([]const u8, w.height);
    for (rows, 0..) |*r, y| r.* = try rowText(a, w, @intCast(y));
    return rows;
}

const rt = @import("hanu_runtime");

fn testTasks() [4]rt.TaskView {
    var tasks: [4]rt.TaskView = undefined;
    const commands = [_][]const u8{ "update the docs", "zig build", "", "true" };
    for (&tasks, commands, 0..) |*item, cmd, i| {
        item.* = .{ .id = .{ .epoch = 4, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 600, .start_ms = 1000 };
        item.state = switch (i) {
            0 => .staged,
            1 => .running,
            2 => .unknown,
            else => .ready,
        };
        item.preview(cmd);
    }
    return tasks;
}

fn testView(a: A) !View {
    var ui: View = .{ .a = a, .io = std.testing.io, .host = "h", .model = "m", .effort = "low" };
    const tasks = testTasks();
    try task_view.setTasks(&ui, .{ .rows = &tasks, .total = 4, .unknown = 1 });
    try projection.update(&ui, .{ .user = "split the billing module" });
    try projection.update(&ui, .{ .status = .{ .working = .{} } });
    ui.began = 0;
    ui.budget.usage.cost_microusd = 1_420_000;
    try ui.todo.update(ui.a, "- [>] read the old exporter\n- [ ] write exporter tests\n- [ ] implement\n", 0);
    try ui.todo.update(ui.a, "- [x] read the old exporter\n- [>] write exporter tests\n- [ ] implement\n", 50_000);
    // Finished tasks: one failed, two fine.
    for ([_]struct { []const u8, ?u8 }{ .{ "bg-3-1-1", 0 }, .{ "bg-3-1-2", 1 }, .{ "bg-3-1-3", 0 } }) |r| try projection.update(&ui, .{ .background_result = .{
        .id = r[0],
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = r[1],
        .duration_ms = 9000,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    } });
    return ui;
}

test "progress: running first, then waiting and failed; finished lines fold into one done row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const all = try lines(a, &ui, 110_000);
    var ids: [8][]const u8 = undefined;
    for (all.list, 0..) |line, i| ids[i] = line.id;
    try t.expectEqual(5, all.list.len);
    for ([_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" }, ids[0..5]) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqual(3, all.done); // one ready slot and two clean results
    try t.expectEqual(kit.Line.failed, all.list[4].state);
    try t.expectEqualStrings("exit 1", all.list[4].word);

    const w = try testWindow(a, 100, 14);
    var p: Progress = .{};
    try p.paint(a, w, &ui, all, 110_000);
    const rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], "  Progress") and mem.endsWith(u8, rows[0], "$1.42"));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    try t.expect(mem.startsWith(u8, rows[2], kit.glyph.select ++ " 1  " ++ kit.glyph.call ++ "  main      split the billing module"));
    try t.expect(mem.endsWith(u8, rows[2], "1m50s"));
    try t.expect(mem.startsWith(u8, rows[3], "  2  " ++ kit.glyph.call ++ "  bg-4-1-2  zig build"));
    // A settled result keeps its archive facts on the row under its own.
    try t.expectEqualStrings("saved 0/0 B", mem.trim(u8, rows[7], " "));
    try t.expectEqualStrings("3 done", mem.trim(u8, rows[8], " "));
    // Every row puts its title, cell and time in the same columns.
    const title = column(rows[3], "zig build");
    try t.expectEqual(title, column(rows[2], "split"));
    try t.expectEqual(title, column(rows[4], "update the docs"));
    try t.expectEqual(title, column(rows[7], "saved"));
    try t.expectEqual(title, column(rows[8], "3 done"));
    const cell = column(rows[4], "staged");
    try t.expectEqual(cell, column(rows[5], "unknown"));
    try t.expectEqual(cell, column(rows[6], "exit 1"));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(@intCast(cell), 2).?.char.grapheme);
    try t.expectEqual(ui.palette().focus, w.readCell(@intCast(cell), 2).?.style.fg);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(@intCast(cell), 2).?.style.bg);
    try t.expectEqual(ui.palette().muted, w.readCell(@intCast(cell + 7), 2).?.style.fg);
    // Times end at the right margin, two columns from the edge, with the
    // footer's esc; the highlight spans the row up to the margin.
    for ([_]usize{ 2, 6, 13 }) |y| try t.expectEqual(98, theme.width(rows[y]));
    try t.expect(mem.endsWith(u8, rows[6], "  9s"));
    try t.expectEqual(ui.palette().selection_bg, w.readCell(97, 2).?.style.bg);
    try t.expect(!v.Color.eql(ui.palette().selection_bg, w.readCell(98, 2).?.style.bg));
    try t.expectEqual(ui.palette().warning, w.readCell(5, 4).?.style.fg);
    try t.expectEqual(ui.palette().@"error", w.readCell(5, 5).?.style.fg);
    // Footer: key hints left, esc flush right.
    try t.expect(mem.startsWith(u8, rows[13], "  Enter todos · o follow") and mem.endsWith(u8, rows[13], " Esc/q close"));
    try t.expectEqualStrings("e", w.readCell(97, 13).?.char.grapheme);
}

test "progress keys: 1-9 jump, arrows select, enter opens one line at a time with its items" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const all = try lines(a, &ui, 110_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    try t.expectEqual(Action.none, p.key(.{ .codepoint = '3' }, &ids, null));
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = '9' }, &ids, null);
    try t.expectEqual(2, p.selected);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.down }, &ids, null);
    try t.expectEqual(4, p.selected);
    _ = p.key(.{ .codepoint = '1' }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.up }, &ids, null);
    try t.expectEqual(0, p.selected);
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    try t.expect(p.open.?.is("main"));
    const w = try testWindow(a, 100, 14);
    try p.paint(a, w, &ui, all, 110_000);
    const rows = try screenRows(a, w);
    const title = column(rows[2], "split");
    try t.expectEqualStrings(kit.glyph.ok ++ " read the old exporter", mem.trim(u8, rows[3], " ")[0 .. kit.glyph.ok.len + 22]);
    try t.expect(mem.endsWith(u8, rows[3], "50s"));
    try t.expect(mem.find(u8, rows[4], kit.glyph.task ++ " write exporter tests") != null and mem.endsWith(u8, rows[4], "now        1m00s"));
    try t.expectEqualStrings(kit.glyph.pending ++ " implement", mem.trim(u8, rows[5], " "));
    try t.expectEqual(title, column(rows[5], "implement"));
    try t.expectEqual(theme.width(rows[2]), theme.width(rows[4]));
    try t.expectEqual(column(rows[4], "now"), column(rows[6], "running"));
    try t.expectEqual(ui.palette().muted, w.readCell(@intCast(title), 3).?.style.fg);
    try t.expect(w.readCell(@intCast(title), 4).?.style.bold);
    try t.expect(mem.find(u8, rows[6], "bg-4-1-2") != null);
    try t.expect(mem.find(u8, rows[13], "Jump to 1 2 3 4 5 ") != null);
    // A background task has no todo list.
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    const task_win = try testWindow(a, 100, 14);
    try p.paint(a, task_win, &ui, all, 110_000);
    try t.expect(mem.find(u8, (try screenRows(a, task_win))[13], "Enter") == null);
    // Opening another line closes the first.
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    try t.expect(p.open.?.is("bg-4-1-2"));
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    try t.expectEqual(null, p.open);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
}

test "progress follow keeps its line by ID when the task finishes and the list shifts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    const w = try testWindow(a, 100, 12);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    try t.expect(mem.startsWith(u8, (try screenRows(a, w))[0], "  bg-4-1-2  zig build"));
    // The followed task settles and folds into `done`; another line takes its place in the list.
    ui.window[1].state = .ready;
    try p.paint(a, w, &ui, try lines(a, &ui, 111_000), 111_000);
    try t.expect(mem.startsWith(u8, (try screenRows(a, w))[0], "  bg-4-1-2  zig build"));
}

test "progress follow paints a task archive's last rows, a carriage return redrawing its line" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui = try testView(a);
    ui.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, "bg-4-1-2");
    try tmp.dir.createDirPath(t.io, std.fs.path.dirname(name).?);
    var log: std.ArrayList(u8) = .empty;
    for (1..40) |i| try log.print(a, "line {d}\n", .{i});
    try log.appendSlice(a, "Compiling 1/9\rCompiling 9/9\n\n");
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = log.items });
    ui.window[1].progress = .{ .observed_bytes = log.items.len, .saved_bytes = log.items.len };
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = '2' }, &ids, null);
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    const w = try testWindow(a, 60, 8);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    const rows = try screenRows(a, w);
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  line 38", mem.trim(u8, rows[3], " "));
    for ([_][]const u8{ "line 39", "Compiling 9/9" }, rows[4..6]) |want, got| try t.expectEqualStrings(want, mem.trim(u8, got, " "));
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "saved {d}/{d} B", .{ log.items.len, log.items.len }), mem.trim(u8, rows[6], " "));
}

test "progress scrolls an expanded plan longer than the window to its last item" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    var plan: std.ArrayList(u8) = .empty;
    for (0..20) |i| try plan.print(a, "- [{s}] step {d}\n", .{ if (i == 0) ">" else " ", i + 1 });
    try ui.todo.update(ui.a, plan.items, 60_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = v.Key.enter }, &ids, null);
    const w = try testWindow(a, 80, 10);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    for (0..3) |_| _ = p.key(.{ .codepoint = v.Key.page_down }, &ids, null);
    try p.paint(a, w, &ui, try lines(a, &ui, 110_000), 110_000);
    var found = false;
    for (try screenRows(a, w)) |r| found = found or mem.find(u8, r, "step 20") != null;
    try t.expect(found);
}

test "progress follow: o follows the selected line, [ ] move between lines, esc goes back" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    try projection.update(&ui, .{ .tool_call = .{ .call_id = "c1", .args = .{ .command = "zig build test --test-filter export" } } });
    try projection.update(&ui, .{ .tool_started = "c1" });
    const all = try lines(a, &ui, 110_000);
    const ids = [_][]const u8{ "main", "bg-4-1-2", "bg-4-1-1", "bg-4-1-3", "bg-3-1-2" };
    var p: Progress = .{};
    _ = p.key(.{ .codepoint = 'o' }, &ids, null);
    try t.expect(p.follow);
    const w = try testWindow(a, 100, 12);
    ui.ui.chat.home();
    ui.ui.transcript.home();
    try p.paint(a, w, &ui, all, 110_000);
    try t.expect(ui.current(&ui.ui.progress));
    try t.expect(ui.ui.chat.anchor != null and ui.ui.transcript.anchor != null);
    try t.expect(ui.ui.progress.anchor == null and ui.ui.progress.fold == .committed);
    var rows = try screenRows(a, w);
    // The header holds the line and its facts from the left margin; the keys
    // sit in the footer like every other panel's, `q close` at the right margin.
    try t.expectEqualStrings("  main  split the billing module  1/3 · 1m50s", rows[0]);
    var found = false;
    for (rows[2..11], 2..) |r, y| {
        if (mem.find(u8, r, "$ zig build test --test-filter export") == null) continue;
        try t.expectEqualStrings("● Running 1 shell command…", mem.trim(u8, rows[y - 1], " "));
        found = true;
    }
    try t.expect(found);
    try t.expect(mem.startsWith(u8, rows[11], "  Esc back · [ prev · ] next · read-only · live"));
    try t.expect(mem.endsWith(u8, rows[11], "q close"));
    try t.expectEqualStrings("e", w.readCell(100 - kit.margin - 1, 11).?.char.grapheme);
    _ = p.key(.{ .codepoint = ']' }, &ids, null);
    try t.expectEqual(1, p.selected);
    ui.palette().canvas(w);
    try p.paint(a, w, &ui, all, 110_000);
    rows = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, rows[0], "  bg-4-1-2  zig build"));
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  running", mem.trim(u8, rows[3], " "));
    _ = p.key(.{ .codepoint = '[' }, &ids, null);
    _ = p.key(.{ .codepoint = '[' }, &ids, null);
    try t.expectEqual(4, p.selected);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
    try t.expect(!p.follow);
    try t.expectEqual(Action.close, p.key(.{ .codepoint = v.Key.escape }, &ids, null));
}

fn manyTasks(rows: []rt.TaskView) void {
    for (rows, 0..) |*task, i| {
        task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 5, .call = @intCast(i / 16 + 1), .op = @intCast(i % 16 + 1) }, .state = .running, .timeout_s = 60, .start_ms = 0, .progress = .{ .observed_bytes = i, .saved_bytes = i } };
        task.preview("make");
    }
}

/// The ids of the lines now, as the overlay hands them to `key`.
fn lineIds(a: A, ui: *const View) ![]const []const u8 {
    const all = try lines(a, ui, 1000);
    const ids = try a.alloc([]const u8, all.list.len);
    for (all.list, ids) |line, *id| id.* = line.id;
    return ids;
}

fn press(p: *Progress, a: A, ui: *View, code: u21) !void {
    _ = p.key(.{ .codepoint = code }, try lineIds(a, ui), ui.window_next);
    ui.task_cursor = p.cursor;
}

test "progress pages past 100 tasks and keeps its selection by full ID while output, cancellation, settlement and slot reuse change the window" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [150]rt.TaskView = undefined;
    manyTasks(&rows);
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    try task_view.setTasks(&ui, .{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    const w = try testWindow(a, 80, 24);
    var p: Progress = .{};
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const footer = (try screenRows(a, w))[23];
    try t.expect(mem.startsWith(u8, footer, "  o follow · PgDn next 100"));
    try t.expect(mem.endsWith(u8, footer, " Esc/q close"));
    try t.expectEqual(w.width - kit.margin, theme.width(footer));
    // PgDn to the end of the window, then once more for the next 100.
    while (!p.at_end) {
        try press(&p, a, &ui, v.Key.page_down);
        try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    }
    try press(&p, a, &ui, v.Key.page_down);
    try t.expectEqual(100, ui.task_cursor);
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 1 });
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const back = (try screenRows(a, w))[23];
    try t.expect(mem.find(u8, back, "PgUp back 100") != null);
    try t.expectEqual(w.width - kit.margin, theme.width(back));
    // Running tasks list before an idle main line.
    try t.expectEqualStrings(try rows[100].id.text(a), (try lines(a, &ui, 1000)).list[0].id);
    try t.expect(p.current.?.is(try rows[100].id.text(a)));
    for (0..19) |_| try press(&p, a, &ui, v.Key.down);
    const selected = rows[119].id;
    const name = try selected.text(a);
    try t.expect(p.current.?.is(name));
    // Output changes, a task before it is cancelled and another settles.
    rows[119].progress.?.observed_bytes += 4096;
    rows[105].state = .cancel_requested;
    var window: [49]rt.TaskView = undefined;
    @memcpy(window[0..10], rows[100..110]);
    @memcpy(window[10..], rows[111..150]);
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = &window, .total = 149, .version = 2 });
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    try t.expect(p.current.?.is(name));
    try t.expectEqualStrings(name, (try lines(a, &ui, 1000)).list[p.selected].id);
    // Follow it; its slot settles and a new task takes the slot: the
    // follow view stays on the settled ID with its own facts.
    _ = p.key(.{ .codepoint = 'o' }, try lineIds(a, &ui), ui.window_next);
    window[18] = rows[119];
    window[18].id = .{ .epoch = 5, .call = 9, .op = 1 };
    window[18].progress = .{};
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = &window, .total = 149, .version = 3 });
    try projection.update(&ui, .{ .background_result = .{
        .id = try selected.text(a),
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 9,
        .observed_bytes = 8000,
        .saved_bytes = 119,
        .cut = .archive_total,
        .cut_offset = 119,
        .archive = null,
        .log_incomplete = true,
    } });
    ui.palette().canvas(w);
    try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
    const shot = try screenRows(a, w);
    try t.expect(mem.startsWith(u8, shot[0], try a.print("  {s}  make", .{try selected.text(a)})));
    var facts = false;
    for (shot) |r| facts = facts or mem.find(u8, r, "saved 119/8000 B · cut archive_total at byte 119 (incomplete)") != null;
    try t.expect(facts);
    // Back in the list and to the first window.
    _ = p.key(.{ .codepoint = v.Key.escape }, try lineIds(a, &ui), ui.window_next);
    p.list.top = 0;
    try press(&p, a, &ui, v.Key.page_up);
    try t.expectEqual(0, ui.task_cursor);
}

test "progress shows each task's archive facts under its row, briefly on a narrow window" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [2]rt.TaskView = undefined;
    manyTasks(&rows);
    rows[0].progress = .{ .observed_bytes = 20, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .archive_error = .sync, .log_incomplete = true };
    rows[1].progress = .{ .observed_bytes = 4, .saved_bytes = 4, .archive_error = .sync, .log_incomplete = true };
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    try task_view.setTasks(&ui, .{ .rows = &rows, .total = 2, .version = 1 });
    for ([_]u16{ 120, 60 }, [2][2][]const u8{
        .{ "saved 9/20 B · cut archive_max at byte 9 · archive I/O failure: sync (incomplete)", "saved 4/4 B · archive I/O failure: sync (incomplete)" },
        .{ "cut archive_max@9 · I/O failure: sync", "I/O failure: sync" },
    }) |cols, want| {
        const w = try testWindow(a, cols, 10);
        var p: Progress = .{};
        try p.paint(a, w, &ui, try lines(a, &ui, 1000), 1000);
        const shot = try screenRows(a, w);
        try t.expect(mem.find(u8, shot[2], try rows[0].id.text(a)) != null);
        try t.expectEqualStrings(want[0], mem.trim(u8, shot[3], " "));
        try t.expectEqualStrings(want[1], mem.trim(u8, shot[5], " "));
        try t.expectEqual(column(shot[2], "make"), column(shot[3], want[0][0..4]));
        try t.expectEqual(ui.palette().@"error", w.readCell(@intCast(column(shot[3], want[0][0..4])), 3).?.style.fg);
    }
}
