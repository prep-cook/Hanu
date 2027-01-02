const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const projection = @import("../projection.zig");
const task_view = @import("../tasks_view.zig");
const View = @import("../view.zig");
const Hit = @import("../hit.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Progress = @import("progress.zig");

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

fn hasText(rows: []const []const u8, needle: []const u8) bool {
    for (rows) |r| if (mem.find(u8, r, needle) != null) return true;
    return false;
}

fn press(p: *Progress, ui: *View, keys: []const u21) !Progress.Action {
    var act: Progress.Action = .none;
    for (keys) |code| act = try p.key(ui, .{ .codepoint = code });
    return act;
}

fn paintAt(p: *Progress, a: A, w: v.Window, ui: *View, now: i64) ![]const []const u8 {
    ui.palette().canvas(w);
    try p.paint(a, w, ui, try p.lines(a, ui, now), now);
    return screenRows(a, w);
}

const rt = @import("hanu_runtime");

fn testTasks() [4]rt.TaskView {
    var tasks: [4]rt.TaskView = undefined;
    for (
        &tasks,
        [_][]const u8{ "update the docs", "zig build", "", "true" },
        [_]@FieldType(rt.TaskView, "state"){ .staged, .running, .unknown, .ready },
        0..,
    ) |*item, cmd, state, i| {
        item.* = .{ .id = .{ .epoch = 4, .call = 1, .op = @intCast(i + 1) }, .state = state, .timeout_s = 600, .start_ms = 1000 };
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
    for ([_]struct { []const u8, ?u8 }{ .{ "bg-3-1-1", 0 }, .{ "bg-3-1-2", 1 }, .{ "bg-3-1-3", 0 } }) |r| try projection.update(&ui, .{ .background_result = .{ .result = .{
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
    } } });
    return ui;
}

test "Progress separates main from stable priority groups and folds only successful settlements" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    var p: Progress = .{};
    const all = try p.lines(a, &ui, 110_000);
    const want = [_][]const u8{ "main", "bg-4-1-3", "bg-4-1-2", "bg-4-1-1", "bg-4-1-4", "bg-3-1-2" };
    try t.expectEqual(want.len, all.list.len);
    for (all.list, want) |line, id| try t.expectEqualStrings(id, line.id);
    try t.expectEqual(2, all.done);
    try t.expectEqualStrings("exit 1", all.list[5].word);
    const w = try testWindow(a, 100, 22);
    const rows = try paintAt(&p, a, w, &ui, 110_000);
    const pal = ui.palette();
    try t.expect(mem.startsWith(u8, rows[0], "  Progress") and mem.endsWith(u8, rows[0], "$1.42"));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    try t.expect(mem.startsWith(u8, rows[2], kit.glyph.select ++ " 1  " ++ kit.glyph.call ++ "  main") and mem.endsWith(u8, rows[2], "1m50s"));
    try t.expect(mem.find(u8, rows[2], "1/3") != null and mem.count(u8, rows[2], kit.glyph.bar) == 12);
    try t.expect(mem.find(u8, rows[6], "Background  2 done") != null and mem.endsWith(u8, rows[6], "d show done"));
    const title = column(rows[2], "split");
    try t.expectEqual(title, column(rows[8], "zig build"));
    try t.expectEqual(title, column(rows[9], "update the docs"));
    const cell = column(rows[9], "staged");
    try t.expectEqual(cell, column(rows[7], "unknown"));
    try t.expectEqual(cell, column(rows[11], "exit 1"));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(@intCast(cell), 2).?.char.grapheme);
    try t.expectEqual(pal.selection_bg, w.readCell(@intCast(cell), 2).?.style.bg);
    for ([_]struct { u16, u16, v.Color }{
        .{ @intCast(cell), 2, pal.focus },
        .{ @intCast(cell + 11), 2, pal.border },
        .{ 5, 9, pal.subtle },
        .{ 5, 7, pal.@"error" },
    }) |c| try t.expectEqual(c[2], w.readCell(c[0], c[1]).?.style.fg);
    for ([_]usize{ 2, 11, 21 }) |y| try t.expectEqual(98, theme.width(rows[y]));
    try t.expect(mem.endsWith(u8, rows[11], "  9s"));
    for (rows[12..21]) |r| try t.expectEqualStrings("", r);
    try t.expect(mem.find(u8, rows[21], "d show done") == null);
    try t.expect(mem.startsWith(u8, rows[21], "  Enter todos · o follow") and mem.endsWith(u8, rows[21], " Esc/q close"));
    _ = try press(&p, &ui, &.{'d'});
    try t.expect(p.show_done);
    const expanded = try p.lines(a, &ui, 110_000);
    try t.expectEqual(8, expanded.list.len);
    for ([_][]const u8{ "bg-3-1-1", "bg-3-1-3" }, expanded.list[6..8]) |id, line| try t.expectEqualStrings(id, line.id);
    _ = try press(&p, &ui, &.{'7'});
    const id = try m.task.Id.parse("bg-3-1-1");
    for ([_]u21{ v.Key.enter, 'p' }) |code| try t.expectEqualDeep(id, (try press(&p, &ui, &.{code})).pager);
    _ = try press(&p, &ui, &.{'d'});
    try t.expect(!p.show_done);
}

test "a selected task that succeeds keeps the selection and shows its result until the selection moves" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    var p: Progress = .{};
    const w = try testWindow(a, 100, 24);
    _ = try paintAt(&p, a, w, &ui, 110_000);
    _ = try press(&p, &ui, &.{'3'});
    const id = try m.task.Id.parse("bg-4-1-2");
    try t.expectEqualDeep(id, p.current.?);
    const tasks = testTasks();
    var left: [3]rt.TaskView = undefined;
    var n: usize = 0;
    for (tasks) |task| if (!std.meta.eql(task.id, id)) {
        left[n] = task;
        n += 1;
    };
    try projection.update(&ui, .{ .background_result = .{ .tail = "all green\n", .result = .{
        .id = "bg-4-1-2",
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 9000,
        .observed_bytes = 10,
        .saved_bytes = 10,
        .archive = null,
        .log_incomplete = false,
    } } });
    try task_view.setTasks(&ui, .{ .rows = &left, .total = 3, .unknown = 1, .version = 9 });
    for (0..2) |_| {
        const rows = try paintAt(&p, a, w, &ui, 120_000);
        try t.expectEqualDeep(id, p.current.?);
        try t.expect(hasText(rows, "Output  bg-4-1-2") and hasText(rows, "all green") and hasText(rows, "3 done"));
    }
    try t.expectEqualDeep(id, (try press(&p, &ui, &.{'p'})).pager);
    _ = try press(&p, &ui, &.{v.Key.up});
    const moved = try paintAt(&p, a, w, &ui, 120_000);
    try t.expect(!std.meta.eql(p.current, id) and !hasText(moved, "bg-4-1-2"));
}

test "Progress expands the plan by default, soft wraps child text and preserves the manual fold" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    try ui.todo.update(a, "- [x] read\n  - [>] write exporter tests for multiple accounts 整理测试结果\n- [ ] ship", 60_000);
    var p: Progress = .{};
    const w = try testWindow(a, 56, 22);
    const rows = try paintAt(&p, a, w, &ui, 110_000);
    try t.expect(mem.find(u8, rows[3], "✓ read") != null and mem.endsWith(u8, rows[3], "50s"));
    try t.expect(mem.find(u8, rows[4], "▸ write exporter") != null and mem.endsWith(u8, rows[4], "1m00s"));
    try t.expectEqual(column(rows[3], "read") + 2, column(rows[4], "write"));
    // Task words, not the wider progress bar, bound the plan on a narrow pane.
    try t.expect(mem.find(u8, rows[4], "write exporter tests for") != null);
    try t.expect(mem.find(u8, rows[5], "multiple accounts") != null);
    try t.expectEqual(column(rows[4], "write"), column(rows[5], "multiple"));
    try t.expect(w.readCell(@intCast(column(rows[5], "multiple")), 5).?.style.bold);
    const text = try mem.join(a, "\n", rows[4..12]);
    try t.expect(mem.find(u8, text, "结果") != null and mem.count(u8, text, " now ") == 1 and mem.find(u8, text, "○ ship") != null);
    // The step has no clock while nothing runs, and has it again with the next turn.
    for ([_]@FieldType(View, "status"){ .idle, .blocked, .working }) |status| {
        ui.status = status;
        const line = (try paintAt(&p, a, w, &ui, 110_000))[4];
        try t.expect(mem.find(u8, line, " now") != null);
        try t.expectEqual(status == .working, mem.endsWith(u8, line, "1m00s"));
    }
    _ = try press(&p, &ui, &.{v.Key.enter});
    try t.expect(ui.todo.collapsed);
    p = .{}; // reopening does not change the user's choice
    try p.render(a, w, &ui);
    try t.expect(mem.find(u8, try rowText(a, w, 3), "Background") != null);
    _ = try press(&p, &ui, &.{'3'});
    try t.expectEqual(2, p.selected);
    _ = try press(&p, &ui, &.{'1'});
    try t.expect(ui.todo.collapsed);
    _ = try press(&p, &ui, &.{v.Key.enter});
    try t.expect(!ui.todo.collapsed);
    _ = try press(&p, &ui, &.{v.Key.enter});
    try ui.todo.update(a, "", 120_000);
    try t.expect(!ui.todo.collapsed);
    try t.expect(try press(&p, &ui, &.{v.Key.escape}) == .close);
}

test "progress follow paints a task archive's last rows, a carriage return redrawing its line" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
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
    var p: Progress = .{};
    _ = try press(&p, &ui, &.{ '3', 'o' });
    try p.refreshTail(&ui, 110_000);
    try tmp.dir.deleteFile(t.io, name);
    const rows = try paintAt(&p, a, try testWindow(a, 60, 8), &ui, 110_000);
    try t.expect(mem.find(u8, rows[2], "Bash(zig build)") != null);
    for ([_][]const u8{ kit.glyph.elbow ++ "  line 37", "line 38", "line 39", "Compiling 9/9" }, rows[3..7]) |want, got| try t.expectEqualStrings(want, mem.trim(u8, got, " "));
}

test "a poll between a result and the removal of its row never opens the settled archive" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui = try testView(a);
    ui.session_dir = tmp.dir;
    const id = try m.task.Id.parse("bg-4-1-2");
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, "bg-4-1-2");
    try tmp.dir.createDirPath(t.io, std.fs.path.dirname(name).?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "from the file\n" });
    var tasks = testTasks();
    for (&tasks) |*task| if (std.meta.eql(task.id, id)) {
        task.progress = .{ .observed_bytes = 14, .saved_bytes = 14 };
    };
    try task_view.setTasks(&ui, .{ .rows = &tasks, .total = 4, .unknown = 1 });
    var p: Progress = .{ .current = id };
    for ([_]bool{ false, true }) |done| {
        if (done) try projection.update(&ui, .{ .background_result = .{ .tail = "from the report\n", .result = .{
            .id = "bg-4-1-2",
            .origin_head = @fromBackingInt(@intCast(1)),
            .branch_ref = "",
            .status = .exited,
            .exit_code = 0,
            .duration_ms = 9,
            .observed_bytes = 14,
            .saved_bytes = 14,
            .archive = name,
            .log_incomplete = false,
        } } });
        try t.expect(task_view.findTask(&ui, id) != null);
        ui.ui.followed.id = null;
        ui.ui.tails = @splat(.{});
        try p.refreshTail(&ui, 110_000);
        task_view.refreshTails(&ui, a, 110_000);
        try t.expectEqual(done, ui.ui.followed.id == null);
        try t.expectEqualStrings(if (done) "" else "from the file", task_view.taskTail(&ui, id));
    }
}

test "progress scrolls an expanded plan longer than the window to its last item" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    var plan: std.ArrayList(u8) = .empty;
    for (0..20) |i| try plan.print(a, "- [{s}] step {d}\n", .{ if (i == 0) ">" else " ", i + 1 });
    try ui.todo.update(ui.a, plan.items, 60_000);
    var p: Progress = .{};
    const w = try testWindow(a, 80, 10);
    _ = try paintAt(&p, a, w, &ui, 110_000);
    _ = try press(&p, &ui, &.{ v.Key.page_down, v.Key.page_down, v.Key.page_down });
    try t.expect(hasText(try paintAt(&p, a, w, &ui, 110_000), "step 20"));
}

test "Progress opens at the current step with what follows it, and a scroll stays put" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    const Size = struct { cols: u16, rows: u16 };
    for ([_]struct { steps: usize, current: usize }{ .{ .steps = 14, .current = 12 }, .{ .steps = 30, .current = 12 }, .{ .steps = 30, .current = 29 } }) |plan| {
        var text: std.ArrayList(u8) = .empty;
        for (1..plan.steps + 1) |i| try text.print(a, "- [{s}] step {d}.\n", .{ if (i < plan.current) "x" else if (i == plan.current) ">" else " ", i });
        try ui.todo.update(a, text.items, 60_000);
        for ([_]Size{ .{ .cols = 50, .rows = 4 }, .{ .cols = 50, .rows = 20 }, .{ .cols = 80, .rows = 24 }, .{ .cols = 120, .rows = 40 } }) |size| {
            var p: Progress = .{};
            const w = try testWindow(a, size.cols, size.rows);
            const rows = try paintAt(&p, a, w, &ui, 110_000);
            try t.expect(hasText(rows, try a.print("▸ step {d}.", .{plan.current})) and !hasText(rows, "Output"));
            // Five tasks and their heading follow the plan.
            const after = plan.steps - plan.current + 6;
            try t.expectEqual(after < size.rows - 4, hasText(rows, "bg-3-1-2"));
            // The list never ends above the footer while steps are hidden above.
            if (p.list.top != 0) try t.expect(rows[size.rows - 2].len != 0);
            p.scroll(-100);
            for (0..2) |_| {
                try t.expect(mem.find(u8, (try paintAt(&p, a, w, &ui, 111_000))[2], "main") != null);
                _ = try press(&p, &ui, &.{'d'});
            }
        }
    }
    const w = try testWindow(a, 80, 24);
    var p: Progress = .{};
    _ = try paintAt(&p, a, w, &ui, 110_000);
    _ = try press(&p, &ui, &.{'2'});
    try t.expect(hasText(try paintAt(&p, a, w, &ui, 110_000), "Output  bg-4-1-3"));
    for ([_][]const u8{ "- [x] one\n- [x] two\n", "" }) |plan| {
        try ui.todo.update(a, plan, 120_000);
        p = .{};
        const rows = try paintAt(&p, a, w, &ui, 120_000);
        try t.expect(mem.find(u8, rows[2], "main") != null and hasText(rows, "bg-3-1-2") and !hasText(rows, "Output"));
    }
}

test "progress follow: o follows the selected line, [ ] move between lines, shift keeps ID, esc goes back" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    try projection.update(&ui, .{ .tool_call = .{ .call_id = "c1", .args = .{ .command = "zig build test --test-filter export" } } });
    try projection.update(&ui, .{ .tool_started = "c1" });
    var p: Progress = .{};
    _ = try press(&p, &ui, &.{'o'});
    try t.expect(p.follow);
    const w = try testWindow(a, 100, 12);
    ui.ui.chat.home();
    ui.ui.transcript.home();
    var rows = try paintAt(&p, a, w, &ui, 110_000);
    try t.expect(ui.current(&ui.ui.progress) and ui.ui.chat.anchor != null and ui.ui.transcript.anchor != null);
    try t.expect(ui.ui.progress.anchor == null and ui.ui.progress.fold == .committed);
    try t.expectEqualStrings("  main  split the billing module  1/3 · 1m50s", rows[0]);
    var found = false;
    for (rows[2..11], 2..) |r, y| {
        if (mem.find(u8, r, "$ zig build test --test-filter export") == null) continue;
        try t.expectEqualStrings("● Running 1 shell command…", mem.trim(u8, rows[y - 1], " "));
        found = true;
    }
    try t.expect(found);
    try t.expect(mem.startsWith(u8, rows[11], "  Esc back · [ prev · ] next · read-only · live") and mem.endsWith(u8, rows[11], "q close"));
    try t.expectEqualStrings("e", w.readCell(100 - kit.margin - 1, 11).?.char.grapheme);
    _ = try press(&p, &ui, &.{ ']', ']' });
    try t.expectEqual(2, p.selected);
    rows = try paintAt(&p, a, w, &ui, 110_000);
    try t.expect(mem.startsWith(u8, rows[0], "  bg-4-1-2  zig build") and mem.find(u8, rows[2], "Bash(zig build)") != null);
    try t.expectEqualStrings(kit.glyph.elbow ++ "  running", mem.trim(u8, rows[3], " "));
    // When the followed task moves to ready and the list shifts, follow stays on the same ID.
    ui.window[1].state = .ready;
    rows = try paintAt(&p, a, w, &ui, 111_000);
    try t.expect(mem.startsWith(u8, rows[0], "  bg-4-1-2  zig build") and p.selected == 3);
    _ = try press(&p, &ui, &.{ '[', '[', '[', '[' });
    try t.expectEqual(5, p.selected);
    try t.expect(try press(&p, &ui, &.{v.Key.escape}) == .none and !p.follow);
    try t.expect(try press(&p, &ui, &.{v.Key.escape}) == .close);
}

test "the Progress footer lists only keys that do something now" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const w = try testWindow(a, 80, 8);
    var p: Progress = .{};
    try t.expectEqualStrings("Esc/q close", mem.trim(u8, (try paintAt(&p, a, w, &ui, 0))[7], " "));
    _ = try ui.block(.assistant, "hello", true);
    try ui.todo.update(a, "- [>] one\n- [ ] two\n", 0);
    try t.expect(mem.startsWith(u8, (try paintAt(&p, a, w, &ui, 0))[7], "  Enter todos · o follow  "));
    try ui.todo.update(a, "- [>] one\n- [ ] two\n- [ ] three\n- [ ] four\n- [ ] five\n", 0);
    try t.expect(mem.startsWith(u8, (try paintAt(&p, a, w, &ui, 0))[7], "  Enter todos · o follow · PgUp/PgDn  "));
    _ = try press(&p, &ui, &.{'o'});
    try t.expect(mem.startsWith(u8, (try paintAt(&p, a, w, &ui, 0))[7], "  Esc back · read-only · live  "));
    p = .{};
    try ui.todo.update(a, "", 0);
    try task_view.setTasks(&ui, .{ .rows = testTasks()[1..2], .total = 1 });
    try t.expect(mem.startsWith(u8, (try paintAt(&p, a, w, &ui, 0))[7], "  o follow · ↑/↓ · Jump to 1 2  "));
}

fn manyTasks(rows: []rt.TaskView) void {
    for (rows, 0..) |*task, i| {
        task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 5, .call = @intCast(i / 16 + 1), .op = @intCast(i % 16 + 1) }, .state = .running, .timeout_s = 60, .start_ms = 0, .progress = .{ .observed_bytes = i, .saved_bytes = i } };
        task.preview("make");
    }
}

test "progress pages past 100 tasks and keeps its selection by full ID while output, cancellation, settlement and slot reuse change the window" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [150]rt.TaskView = undefined;
    manyTasks(&rows);
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    _ = try ui.block(.assistant, "hello", true);
    try task_view.setTasks(&ui, .{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    const w = try testWindow(a, 80, 24);
    var p: Progress = .{};
    const footer = (try paintAt(&p, a, w, &ui, 1000))[23];
    try t.expect(mem.startsWith(u8, footer, "  o follow · PgDn next 100") and mem.endsWith(u8, footer, " Esc/q close"));
    try t.expectEqual(w.width - kit.margin, theme.width(footer));
    // PgDn to the end of the window, then once more for the next 100.
    while (!p.at_end) {
        _ = try press(&p, &ui, &.{v.Key.page_down});
        _ = try paintAt(&p, a, w, &ui, 1000);
    }
    _ = try press(&p, &ui, &.{v.Key.page_down});
    try t.expectEqual(100, ui.task_cursor);
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 1 });
    const back = (try paintAt(&p, a, w, &ui, 1000))[23];
    try t.expect(mem.find(u8, back, "PgUp back 100") != null and theme.width(back) == w.width - kit.margin);
    // Main anchors each page, even while idle.
    try t.expectEqualStrings(try rows[100].id.text(a), (try p.lines(a, &ui, 1000)).list[1].id);
    try t.expectEqual(null, p.current);
    for (0..20) |_| _ = try press(&p, &ui, &.{v.Key.down});
    const selected = rows[119].id;
    const name = try selected.text(a);
    try t.expectEqualDeep(selected, p.current.?);
    // Output changes, a task before it is cancelled and another settles.
    rows[119].progress.?.observed_bytes += 4096;
    rows[105].state = .cancel_requested;
    var window: [49]rt.TaskView = undefined;
    @memcpy(window[0..10], rows[100..110]);
    @memcpy(window[10..], rows[111..150]);
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = &window, .total = 149, .version = 2 });
    _ = try paintAt(&p, a, w, &ui, 1000);
    try t.expectEqualDeep(selected, p.current.?);
    try t.expectEqualStrings(name, (try p.lines(a, &ui, 1000)).list[p.selected].id);
    // Follow it; its slot settles and a new task takes the slot: the
    // follow view stays on the settled ID with its own facts.
    _ = try press(&p, &ui, &.{'o'});
    window[18] = rows[119];
    window[18].id = .{ .epoch = 5, .call = 9, .op = 1 };
    window[18].progress = .{};
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = &window, .total = 149, .version = 3 });
    try projection.update(&ui, .{ .background_result = .{ .result = .{
        .id = name,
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
    } } });
    const shot = try paintAt(&p, a, w, &ui, 1000);
    try t.expect(mem.startsWith(u8, shot[0], try a.print("  {s}  make", .{name})));
    try t.expect(hasText(shot, "saved 119/8000 B · cut archive_total at byte 119 (incomplete)"));
    // Back in the list and to the first window.
    _ = try press(&p, &ui, &.{v.Key.escape});
    p.list.top = 0;
    _ = try press(&p, &ui, &.{v.Key.page_up});
    try t.expectEqual(0, ui.task_cursor);
}

test "progress shows each task's archive facts under its row, briefly on a narrow window" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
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
        const shot = try paintAt(&p, a, w, &ui, 1000);
        try t.expect(mem.find(u8, shot[4], try rows[0].id.text(a)) != null);
        try t.expectEqualStrings(want[0], mem.trim(u8, shot[5], " "));
        try t.expectEqualStrings(want[1], mem.trim(u8, shot[7], " "));
        if (cols == 120) try t.expectEqual(column(shot[4], "make"), column(shot[5], want[0][0..4]));
        try t.expectEqual(ui.palette().@"error", w.readCell(@intCast(column(shot[5], want[0][0..4])), 5).?.style.fg);
    }
}

test "Enter cancels only after a frame showed the prompt with the whole ID" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui = try testView(a);
    ui.can_task = true;
    const id = ui.window[1].id;
    const Size = struct { cols: u16, rows: u16, shown: bool };
    for ([_]Size{
        .{ .cols = 60, .rows = 1, .shown = false },
        .{ .cols = 60, .rows = 2, .shown = false },
        .{ .cols = 60, .rows = 3, .shown = true },
        .{ .cols = 15, .rows = 10, .shown = false },
        .{ .cols = 60, .rows = 10, .shown = true },
    }) |size| {
        var p: Progress = .{ .current = id };
        // The prompt was on screen once; only the frame after the resize counts.
        try p.render(a, try testWindow(a, 80, 24), &ui);
        try t.expectEqual(.none, try press(&p, &ui, &.{'x'}));
        try p.render(a, try testWindow(a, 80, 24), &ui);
        const w = try testWindow(a, size.cols, size.rows);
        try p.render(a, w, &ui);
        try t.expectEqual(size.shown, hasText(try screenRows(a, w), try id.text(a)) and hasText(try screenRows(a, w), "Cancel"));
        const act = try press(&p, &ui, &.{v.Key.enter});
        try t.expectEqualDeep(if (size.shown) Progress.Action{ .cancel = id } else .none, act);
        // A new `x` needs its own frame, even right after an earlier prompt.
        try t.expectEqual(.none, try press(&p, &ui, &.{ 'x', v.Key.enter }));
    }
}

test "tiny heights: list and follow keep row 0 off the footer and leave blank footer cells unclickable" {
    const t = std.testing;
    var ar: std.heap.ArenaAllocator = .init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var hits: Hit.Map = .{};
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    _ = try ui.block(.assistant, "hello", true);
    for ([_]u16{ 1, 2, 3 }) |rows| {
        const list_y: u16 = @intFromBool(rows >= 2);
        for ([_]struct { follow: bool, pane: bool, want: []const u8 }{
            .{ .follow = false, .pane = false, .want = "main" },
            .{ .follow = true, .pane = false, .want = "hello" },
            .{ .follow = true, .pane = true, .want = "idle" },
        }) |case| {
            const w = try testWindow(a, 60, rows);
            hits = .{ .width = 60, .height = rows };
            ui.ui.hits = &hits;
            var p: Progress = .{ .follow = case.follow };
            ui.ui.pane = if (case.pane) .{ .content = .{ .progress = p } } else null;
            try (if (case.pane) &ui.ui.pane.?.content.progress else &p).render(a, w, &ui);
            try t.expect(mem.find(u8, try rowText(a, w, list_y), case.want) != null);
            if (rows == 3) try t.expect(mem.find(u8, try rowText(a, w, 2), case.want) == null);
            if (rows == 3 and !case.follow) {
                try t.expectEqual(.default, w.readCell(35, 2).?.style.bg);
                try t.expect(hits.at(.{ .kind = .press, .button = .left, .col = 35, .row = 2 }) == null);
            }
        }
    }
}
