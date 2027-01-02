const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const Doc = @import("../render_text.zig");
const Selection = @import("../selection.zig");
const projection = @import("../projection.zig");
const task_view = @import("../tasks_view.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Archive = @import("pager.zig");
const Progress = @import("progress.zig");
const Ledger = @import("context.zig");
const Sessions = @import("sessions.zig");
const cells = @import("../cells.zig");
const overlays = @import("overlays.zig");
const Viewer = @import("text_viewer.zig");
const Picker = @import("picker.zig");
const O = overlays.Overlay;
const Kind = std.meta.Tag(O);
const Action = overlays.Action;
const contextInfo = overlays.contextInfo;
const contextView = overlays.contextView;
const backgroundPager = overlays.backgroundPager;
const pager = overlays.pager;
const transcript = overlays.transcript;
const progressView = overlays.progressView;

fn fixture(a: A, kind: Kind) !O {
    return switch (kind) {
        .context => .{ .context = .{ .ledger = .{ .arena = .init(a), .open = .raw } } },
        .pager => .{ .pager = .{} },
        .reader => .{ .reader = .{ .path = "", .jump = 0, .lines = &.{} } },
        .command => .{ .command = .{ .call = .{} } },
        .help => .{ .help = .{} },
        .tree => .{ .tree = .{} },
        .logs => .{ .logs = .{} },
        .transcript => .transcript,
        .progress => .{ .progress = .{} },
        .settings => .{ .settings = .{} },
        .model => .{ .model = .{
            .arena = .init(a),
            .versions = @splat(null),
            .form = try @import("model.zig").Form.init(&.{.{ .model = "m", .notes = null, .levels = .full, .effort = .low, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null }}, "m", "m", .low, .model),
        } },
        .sessions => .{ .sessions = try Sessions.init(a, &.{}, .{ .current = "me", .now_ms = 0 }) },
        .feedback => .{ .feedback = try @import("feedback_picker.zig").init(a, &.{
            .{ .label = "task", .target_type = .episode, .start_node = 1, .end_node = 2 },
            .{ .label = "Hanu (host)", .target_type = .host },
        }) },
    };
}

fn viewer(o: *O) *Viewer {
    return switch (o.*) {
        inline .pager, .command, .help, .context, .reader => |*p| &p.text,
        else => unreachable,
    };
}

fn pick(o: *O) ?*Picker {
    return switch (o.*) {
        inline .tree, .logs => |*p| &p.picker,
        else => null,
    };
}

fn selection(o: *O) *Selection {
    return if (pick(o)) |p| &p.selection else &viewer(o).selection;
}

test "fuzz overlay navigation, resize and bounded chunked pager" {
    try std.testing.fuzz({}, fuzz, .{});
}

fn fuzz(_: void, smith: *std.testing.Smith) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var o: O = .{ .pager = .{} };
    var rand: [192]u8 = undefined;
    smith.bytes(&rand);
    const bytes = try std.mem.concat(a, u8, &.{ "界\x1b[31mred\x1b]2;blocked\x07\n", &rand, "\x1b\\\n尾" });
    var buf: [20]u8 = undefined;
    var rd = Io.Reader.fixed(bytes);
    const cap = smith.valueRangeAtMost(u16, 0, @intCast(bytes.len));
    try Archive.read(&viewer(&o).body, a, &rd, cap, buf[0..smith.valueRangeAtMost(u8, 1, buf.len)]);
    try viewer(&o).body.finish(a);
    var oracle: Doc = .{};
    try oracle.replace(a, bytes[0..cap]);
    try t.expectEqualStrings(oracle.text.items, viewer(&o).body.text.items);
    try t.expect(std.unicode.utf8ValidateSlice(viewer(&o).body.text.items));
    try t.expect(std.mem.findAny(u8, viewer(&o).body.text.items, "\x07\x1b") == null);
    var panels: [std.enums.values(Kind).len]O = undefined;
    for (std.enums.values(Kind), &panels) |kind, *panel| {
        panel.* = try fixture(a, kind);
        if (kind == .reader) {
            panel.reader.text.markdown = true;
            panel.reader.text.body.media_cache.as_text = true;
        }
        switch (kind) {
            .tree => for (0..smith.valueRangeAtMost(u8, 0, 16)) |i| try panel.tree.entries.append(a, .{ .id = @fromBackingInt(i), .label = "entry" }),
            .context, .pager, .help, .command, .reader => try viewer(panel).body.replace(a, bytes[0..cap]),
            else => {},
        }
    }
    const keys = [_]u21{ v.Key.home, v.Key.end, v.Key.page_up, v.Key.page_down, v.Key.up, v.Key.down, v.Key.enter, v.Key.backspace, v.Key.escape, 'b', 'q', '/', 'n', 'N', 'm' };
    for (0..20) |_| {
        const panel = &panels[@backingInt(smith.value(Kind))];
        const page = smith.valueRangeAtMost(u8, 1, 22);
        switch (panel.*) {
            inline .tree, .logs => |*p| p.picker.list.page = page,
            inline .pager, .context, .command, .help, .reader => |*p| {
                const width = smith.valueRangeAtMost(u8, 1, 40);
                if (panel.* == .reader) try panel.render(&ui, a, try testScreen(a, width, page + 3), ui.palette()) else try p.text.body.layout(a, width);
                p.text.page = page;
            },
            else => {},
        }
        try panel.scroll(&ui, smith.value(i8));
        const act = try panel.key(&ui, .{ .codepoint = keys[smith.valueRangeAtMost(u8, 0, keys.len - 1)] }, smith.value(bool));
        if (act == .rewind) try t.expect(panel.* == .tree and panel.tree.entries.items[panel.tree.picker.selected].id == act.rewind);
        switch (panel.*) {
            .tree => |*p| try t.expect(p.picker.selected < @max(1, p.entries.items.len)),
            .logs => |*p| try t.expect(p.picker.selected < @max(1, p.count(&ui))),
            inline .context, .pager, .help, .command, .reader => |*p| {
                try t.expect(p.text.top <= p.text.last());
                for (p.text.body.rows.items) |row| try t.expect(std.unicode.utf8ValidateSlice(p.text.body.text.items[row.start..row.end]));
            },
            .progress, .sessions, .transcript, .settings, .model, .feedback => {
                const w = try testScreen(a, 60, @intCast(page + 4));
                try panel.render(&ui, a, w, ui.palette());
                switch (panel.*) {
                    .progress => |*p| try t.expect(p.list.top <= (try p.lines(a, &ui, ui.now())).list.len),
                    .model => |*p| try t.expect(p.form.picker.selected == 0),
                    .sessions => |*p| try t.expect(p.index.chosen() == null and p.list.top == 0),
                    .transcript => try t.expect(ui.ui.transcript.selection.port.top <= ui.ui.transcript.selection.port.total),
                    .settings => |*p| {
                        const top = p.cursor().top;
                        _ = try panel.key(&ui, .{ .codepoint = v.Key.end }, false);
                        try panel.render(&ui, a, w, ui.palette());
                        try t.expect(top <= p.cursor().top and p.cursor().top < std.math.maxInt(u32));
                    },
                    .feedback => |*p| try t.expect(p.picker.selected < @max(1, p.choices.len)),
                    else => unreachable,
                }
            },
        }
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{ .read = true });
    defer file.close(t.io);
    try file.writePositionalAll(t.io, bytes, 0);
    o = .{ .pager = .{
        .text = .{ .height = 10 },
        .archive = .{
            .io = t.io,
            .file = file,
            .name = "archive",
            .size = bytes.len,
            .span = 80,
        },
    } };
    _ = try o.pager.archive.?.window(a, &viewer(&o).body, &viewer(&o).info, .{ .raw = 0 });
    try viewer(&o).layout(a, 32);
    viewer(&o).top = viewer(&o).last();
    try o.scroll(&ui, 3);
    try t.expect(o.pager.archive.?.offset > 0);
    _ = try o.key(&ui, .{ .codepoint = '/' }, false);
    _ = try o.key(&ui, .{ .codepoint = 'x', .text = bytes }, true);
    const input = &viewer(&o).find.prompt.input.?.line;
    try t.expect(std.unicode.utf8ValidateSlice(input.buf[0..input.len]));
    try t.expect(std.mem.findAny(u8, input.buf[0..input.len], "\x1b\r\n\x07") == null);
    _ = try o.key(&ui, .{ .codepoint = 'x' }, false);
    for ([_]u21{ v.Key.enter, 'n', 'N', v.Key.home, v.Key.end, v.Key.up }) |cp| {
        viewer(&o).height = smith.valueRangeAtMost(u8, 1, 24);
        try viewer(&o).layout(a, smith.valueRangeAtMost(u8, 1, 80));
        try o.scroll(&ui, smith.value(i8));
        _ = try o.key(&ui, .{ .codepoint = cp }, false);
        try t.expect(viewer(&o).top <= viewer(&o).last() and o.pager.archive.?.end <= bytes.len);
        try t.expect(std.unicode.utf8ValidateSlice(viewer(&o).body.text.items));
        try t.expect(std.mem.findAny(u8, viewer(&o).body.text.items, "\x1b\x07") == null);
    }
}

test "rewind reclaims the scrollbar column when only the height grows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = try fixture(a, .tree);
    try o.tree.info.replace(a, "123456789012");
    try o.tree.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    const win = try testScreen(a, 12, 6);
    try o.render(&ui, a, win.child(.{ .height = 5 }), ui.palette());
    try t.expect(selection(&o).port.overflow());
    try t.expectEqual(2, o.tree.info.rows.items.len);
    try o.render(&ui, a, win, ui.palette());
    try t.expectEqual(1, o.tree.info.rows.items.len);
    try t.expect(!selection(&o).port.overflow());
}

test "rewind picker moves the focus indicator and selection background on real vaxis cells" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o = try fixture(a, .tree);
    try o.tree.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    for (0..2) |selected| for (std.enums.values(theme.Builtin)) |name| {
        const pal = theme.palette(name);
        pick(&o).?.selected = selected;
        try o.render(&ui, a, vx.window(), pal);
        var found: usize = 0;
        for (0..8) |y| {
            const row: u16 = @intCast(y);
            const cell = vx.window().readCell(2, row).?;
            if (!std.mem.eql(u8, cell.char.grapheme, "r") and !std.mem.eql(u8, cell.char.grapheme, "l")) continue;
            const active = selected == @intFromBool(cell.char.grapheme[0] == 'l');
            try t.expect(!cell.style.reverse);
            try t.expectEqual(if (active) pal.selection_bg else v.Color.default, cell.style.bg);
            try t.expectEqual(if (active) pal.text else pal.subtle, cell.style.fg);
            const indicator = vx.window().readCell(0, row).?;
            try t.expectEqual(active, std.mem.eql(u8, indicator.char.grapheme, kit.glyph.select));
            if (active) try t.expectEqual(pal.focus, indicator.style.fg);
            found += 1;
        }
        try t.expectEqual(@as(usize, 2), found);
    };
}

test "logs reuse the rewind selector, show live call states and navigate by page" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 10, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const labels = [_][]const u8{ "OK", "exit 7", "TIMEOUT", "CANCELLED", "NO EXIT", "RUN", "QUEUED" };
    for (labels, 0..) |id, i| {
        try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = "  printf \x1b[31mtest\nsecret" } } });
        // Durations, sizes and line counts of different widths.
        if (i < 5) try projection.update(&ui, .{ .tool_summary = .{
            .id = id,
            .output = if (i == 1) "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n" else "first\nlast\n",
            .code = if (i == 0) 0 else if (i == 4) null else 7,
            .failed = i != 0,
            .timed_out = i == 2,
            .cancelled = i == 3,
            .bytes = if (i == 3) 512 else 2048,
            .ms = if (i == 2) 75_000 else 9,
            .archive = if (i == 0) "out.log" else null,
        } });
    }
    var o = try fixture(a, .logs);
    pick(&o).?.selected = 6;
    const pal = ui.palette();
    const w = vx.window();
    try o.render(&ui, a, w, pal);
    try projection.update(&ui, .{ .tool_started = "RUN" });
    try o.render(&ui, a, w, pal);
    for (labels, 0..) |state, i| {
        const y: u16 = @intCast(i + 2);
        var text: std.ArrayList(u8) = .empty;
        for (0..w.width) |x| try text.appendSlice(a, w.readCell(@intCast(x), y).?.char.grapheme);
        const label = try a.print("#{d} {s} $ printf test…", .{ i + 1, state });
        try t.expect(std.mem.find(u8, text.items, label) != null);
        if (i == 1) try t.expectEqual(pal.warning, w.readCell(5, y).?.style.fg);
        if (i >= 2 and i <= 4) try t.expectEqual(pal.@"error", w.readCell(5, y).?.style.fg);
        // The facts end at the right margin, `[log]` after the columns.
        if (i == 0) try t.expect(std.mem.endsWith(u8, text.items, "0.0s  2.0 KiB   2L  [log]  "));
        try t.expectEqual(i == 6, v.Color.eql(w.readCell(2, y).?.style.bg, pal.selection_bg));
    }
    try t.expectEqualStrings("結束代碼 7", try ui.callAt(1).badge(a, .@"zh-TW"));
    // Each fact column ends in one column on every row that has facts, the
    // durations (0.0s, 1m15s), sizes (2.0 KiB, 512 B) and counts (2L, 12L)
    // of different widths: before the 5-column notes field at the margin.
    for (2..7) |y| {
        for ([_]u16{ 56, 65, 70 }, [_][]const u8{ "s", "B", "L" }) |x, c| try t.expectEqualStrings(c, w.readCell(x, @intCast(y)).?.char.grapheme);
    }
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 8).?.char.grapheme);
    o.logs.picker.list.page = 3;
    for ([_]u21{ v.Key.up, v.Key.page_up, v.Key.home, v.Key.down, v.Key.page_down, v.Key.end }, [_]usize{ 5, 2, 0, 1, 4, 6 }) |k, i| {
        try t.expect(try o.key(&ui, .{ .codepoint = k }, false) == .none);
        try t.expectEqual(i, pick(&o).?.selected);
    }
    try t.expect(try o.key(&ui, .{ .codepoint = v.Key.enter }, false) == .pager);
    const selected = o.logs.picker.selected;
    o = .{ .pager = .{ .source = .{ .call = .{ .raw = selected } } } };
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings("b", w.readCell(2, 9).?.char.grapheme);
    try t.expect(try o.key(&ui, .{ .codepoint = v.Key.backspace }, false) == .logs);
}

test "pager End and Home seek a single validated 512 KiB window across a UTF-8 boundary" {
    const t = std.testing;
    const a = t.allocator;
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try rt.init(a, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    try tmp.dir.createDirPath(t.io, "artifacts");
    const path = "artifacts/1-" ++ @as([64]u8, @splat('a')) ++ ".log";
    const size = 3 * Archive.limit;
    const marker = "UNIQUE-FINAL-LINE\n";
    {
        const f = try tmp.dir.createFile(t.io, path, .{});
        defer f.close(t.io);
        var chunk: [4096]u8 = @splat('x');
        for (0..64) |i| chunk[i * 64 + 63] = '\n';
        for (0..size / chunk.len) |i| {
            for (0..64) |j| _ = try std.fmt.bufPrint(chunk[j * 64 ..][0..6], "{d:0>6}", .{i * 64 + j});
            try f.writePositionalAll(t.io, &chunk, i * chunk.len);
        }
        try f.writePositionalAll(t.io, "\x1b[31mred\x1b[0m", Archive.limit + 1024 + 12);
        try f.writePositionalAll(t.io, "\x1b]2;UNTRUSTED-CAPTION\x07", Archive.limit + 2048);
        try f.writePositionalAll(t.io, "\x1b[1mfail\x1b[0med", Archive.limit + 32768 - 9);
        try f.writePositionalAll(t.io, "Failed", size - 2048);
        try f.writePositionalAll(t.io, "HEAD\n", 0);
        try f.writePositionalAll(t.io, "界TAIL\n", size - Archive.limit - 1);
        try f.writePositionalAll(t.io, "\n" ++ marker, size - marker.len - 1);
    }
    var o = try pager(a, &engine, .en, path, &.{});
    defer o.deinit(a);
    try tmp.dir.deleteFile(t.io, path); // navigation must not reopen an untrusted path
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 12, .cols = 90, .x_pixel = 0, .y_pixel = 0 });
    for ([_]?u21{ null, v.Key.end, v.Key.home }) |keycode| {
        if (keycode) |k| _ = try o.key(&ui, .{ .codepoint = k }, false);
        try o.render(&ui, ar.allocator(), vx.window(), theme.palette(.main));
        const text = viewer(&o).body.text.items;
        if (keycode == v.Key.end) {
            try t.expect(std.mem.startsWith(u8, viewer(&o).info.text.items, "bytes 1048576..1572864"));
            try t.expectEqual(@as(usize, Archive.limit - 2), text.len);
            try t.expect(std.mem.startsWith(u8, text, "TAIL\n"));
            try t.expect(viewer(&o).top > 0 and viewer(&o).top == viewer(&o).last());
            const bottom = viewer(&o).body.rows.items[viewer(&o).top + viewer(&o).page - 1];
            try t.expectEqualStrings(marker, text[bottom.start..]);
        } else {
            try t.expect(std.mem.startsWith(u8, viewer(&o).info.text.items, "bytes 0..524288"));
            try t.expectEqual(@as(usize, Archive.limit), text.len);
            try t.expect(viewer(&o).top == 0 and std.mem.startsWith(u8, text, "HEAD\n"));
            try t.expect(std.mem.find(u8, text, marker) == null);
        }
    }
    for ([_]u21{ v.Key.down, v.Key.page_down }) |k| {
        viewer(&o).top = viewer(&o).last();
        const before = try lineNumber(&o);
        const step = if (k == v.Key.down) 1 else viewer(&o).page;
        _ = try o.key(&ui, .{ .codepoint = k }, false);
        try t.expectEqual(Archive.limit / 2, o.pager.archive.?.offset);
        try t.expectEqual(before + step, try lineNumber(&o));
        viewer(&o).top = 0;
        const first = try lineNumber(&o);
        _ = try o.key(&ui, .{ .codepoint = if (k == v.Key.down) v.Key.up else v.Key.page_up }, false);
        try t.expectEqual(0, o.pager.archive.?.offset);
        try t.expectEqual(first - step, try lineNumber(&o));
    }
    viewer(&o).top = viewer(&o).last();
    const edge = try lineNumber(&o);
    try o.scroll(&ui, 3);
    try t.expectEqual(edge + 3, try lineNumber(&o));
    viewer(&o).top = 0;
    const first = try lineNumber(&o);
    try o.scroll(&ui, -3);
    try t.expectEqual(first - 3, try lineNumber(&o));
    _ = try o.key(&ui, .{ .codepoint = v.Key.home }, false);
    try lookup(&o, &ui, "UNTRUSTED-CAPTION");
    try t.expectEqual(.missing, viewer(&o).find.status);
    try t.expectEqual(0, o.pager.archive.?.offset);
    try lookup(&o, &ui, "failed");
    try t.expectEqual(.found, viewer(&o).find.status);
    try t.expectEqualStrings("failed", viewer(&o).body.text.items[viewer(&o).find.hit.?..][0..6]);
    try t.expect(o.pager.archive.?.offset > 0 and o.pager.archive.?.end < size);
    try t.expect(viewer(&o).firstByte() <= viewer(&o).find.hit.? and viewer(&o).find.hit.? - viewer(&o).firstByte() < 64);
    _ = try o.key(&ui, .{ .codepoint = 'n' }, false);
    try t.expectEqualStrings("Failed", viewer(&o).body.text.items[viewer(&o).find.hit.?..][0..6]);
    _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
    try t.expectEqualStrings("failed", viewer(&o).body.text.items[viewer(&o).find.hit.?..][0..6]);
    const old = viewer(&o).top;
    const offset = o.pager.archive.?.offset;
    try lookup(&o, &ui, "UNTRUSTED-CAPTION");
    try t.expectEqual(.missing, viewer(&o).find.status);
    try t.expect(viewer(&o).top == old and offset == o.pager.archive.?.offset);
    try t.expect(viewer(&o).body.text.capacity <= Archive.limit);
}

test "pager repaints blank cells, raw text and SGR resets in the active palette" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o = try fixture(a, .pager);
    try viewer(&o).info.replace(a, "inline output");
    try viewer(&o).body.replace(a, "a\x1b[31mb\x1b[0mc");
    const win = vx.window();
    for (std.enums.values(theme.Builtin)) |name| {
        const pal = theme.palette(name);
        try o.render(&ui, a, win, pal);
        try t.expectEqual(pal.overlay_bg, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 1).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(3, 3).?.style.bg);
        try t.expectEqual(1, win.readCell(3, 3).?.style.fg.index);
        for ([_]u16{ 0, 2, 4, 49 }) |x| {
            try t.expectEqual(pal.text, win.readCell(x, 3).?.style.fg);
            try t.expectEqual(v.Color.default, win.readCell(x, 3).?.style.bg);
        }
    }
}

fn lookup(o: *O, ui: *View, text: []const u8) !void {
    _ = try o.key(ui, .{ .codepoint = '/' }, false);
    _ = try o.key(ui, .{ .codepoint = 'x', .text = text }, true);
    _ = try o.key(ui, .{ .codepoint = v.Key.enter }, false);
}

fn lineNumber(o: *O) !usize {
    return std.fmt.parseUnsigned(usize, viewer(o).body.text.items[viewer(o).firstByte()..][0..6], 10);
}

test "context and inline pager share smart case, highlights, wrap and miss position" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var screen = try v.Screen.init(a, .{ .cols = 48, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 48,
        .height = 7,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const pal = theme.palette(.moon);
    for ([_]Kind{ .context, .pager }) |kind| {
        var o = try fixture(a, kind);
        try viewer(&o).body.replace(a, "A\x1b[31mlpha\x1b[0m alpha\nother\nlast\nALPHA\nend");
        try o.render(&ui, a, w, pal);
        try lookup(&o, &ui, "alpha");
        try t.expectEqual(0, viewer(&o).find.hit.?);
        try o.render(&ui, a, w, pal);
        try t.expectEqual(pal.warning, w.readCell(5, 2).?.style.bg);
        try t.expectEqual(pal.focus, w.readCell(8, 2).?.style.bg);
        try t.expectEqual(v.Color.default, w.readCell(7, 2).?.style.bg);
        _ = try o.key(&ui, .{ .codepoint = 'n' }, false);
        try t.expectEqual(6, viewer(&o).find.hit.?);
        _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
        _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
        try t.expectEqual(.wrapped, viewer(&o).find.status);
        try t.expectEqual(1, viewer(&o).top);
        try lookup(&o, &ui, "Alpha");
        try t.expectEqual(.wrapped, viewer(&o).find.status);
        try t.expectEqual(0, viewer(&o).find.hit.?);
        _ = try o.key(&ui, .{ .codepoint = 'n' }, false);
        try t.expectEqual(.wrapped, viewer(&o).find.status);
        try o.scroll(&ui, 1);
        try lookup(&o, &ui, "aLPha");
        try t.expectEqual(.missing, viewer(&o).find.status);
        try t.expectEqual(1, viewer(&o).top);
    }
}

test "archive scan pauses at 16 MiB and resumes with decoder and overlap intact" {
    const t = std.testing;
    const a = t.allocator;
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "big", .{ .read = true });
    const boundary = Archive.limit + 16 * 1024 * 1024;
    try file.writePositionalAll(t.io, "fail\x1b[0med\n", boundary - 6);
    var o: O = .{ .pager = .{
        .text = .{ .height = 12 },
        .archive = .{
            .file = file,
            .io = t.io,
            .size = try file.length(t.io),
            .name = try a.dupe(u8, "big"),
        },
    } };
    defer o.deinit(a);
    _ = try o.pager.archive.?.window(a, &viewer(&o).body, &viewer(&o).info, .{ .raw = 0 });
    try viewer(&o).layout(a, 80);
    try lookup(&o, &ui, "failed");
    try t.expectEqual(.limited, viewer(&o).find.status);
    try t.expectEqual(boundary, viewer(&o).find.scan.?.pos);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    const screen = try testScreen(frame, 120, 12);
    try o.render(&ui, frame, screen, ui.palette());
    const status = try screenRow(frame, screen, 11);
    for ([_][]const u8{ "16 MiB limit", "n continue", "N continue back", "Esc/q close" }) |part| try t.expect(std.mem.find(u8, status, part) != null);
    try t.expectEqual(0, o.pager.archive.?.offset);
    _ = try o.key(&ui, .{ .codepoint = 'n' }, false);
    try t.expectEqual(.found, viewer(&o).find.status);
    try t.expectEqualStrings("failed\n", viewer(&o).body.text.items[viewer(&o).find.hit.?..]);
    _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
    try t.expectEqual(.limited, viewer(&o).find.status);
    _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
    try t.expectEqual(.wrapped, viewer(&o).find.status);
}

test "context ledger separates last and cumulative usage, unknowns and lineage differences" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const shell: m.ShellSnapshot = .{ .cwd = "/repo", .env_delta = &.{.{ .key = "A", .value = "B" }} };
    const empty = try contextInfo(a, .root, .{}, 0, shell, .en);
    for ([_][]const u8{ "head #0", "file 0 bytes / 8 MiB (0%)", "last in ?/? · ? · cached ? · out ?", "Σ in 0 · cached 0 (?) · out 0 · cost — · turn 0" }) |field| try t.expect(std.mem.find(u8, empty, field) != null);
    for ([_][]const u8{ "<1%", "cached 0 (0%)", "$0", "(cfg)", "users differ" }) |bad| try t.expect(std.mem.find(u8, empty, bad) == null);
    var b: m.Budget = .{
        .usage = .{ .input = 30, .cached = 15, .output = 9, .turn = 3 },
        .last_in = 12,
        .last_cached = 5,
        .last_out = 4,
        .capacity = 60,
        .file = .{ .rows = 7, .notes = 2, .users = 1, .bytes = 6 * 1024 * 1024 },
        .context_edits = 1,
        .lineage_users = 2,
    };
    const info = try contextInfo(a, @fromBackingInt(8), b, 2, shell, .en);
    for ([_][]const u8{
        "head #8 · rows 7 · notes 2 · 2 blobs · edits 1",
        "6291456 bytes / 8 MiB (75%) · user messages 1 · in history 2",
        "users differ",
        "original records remain in session.jsonl",
        "last in 12/60(cfg) · ~20% · cached 5 · out 4",
        "Σ in 30 · cached 15 (50%) · out 9 · cost — · turn 3",
        "cwd /repo · env 1",
    }) |field| try t.expect(std.mem.find(u8, info, field) != null);
    b.soft_budget = 10;
    try t.expect(std.mem.find(u8, try contextInfo(a, .root, b, 2, shell, .en), "last in 12/60(cfg) · ~20% · soft 10 (120%) · cached 5") != null);
    b.last_cached = 0;
    try t.expect(std.mem.find(u8, try contextInfo(a, .root, b, 2, shell, .en), "cached 0* · out 4") != null);
    b.last_stale = true;
    b.usage.cost_microusd = 2500001;
    const stale = try contextInfo(a, .root, b, 2, shell, .en);
    try t.expect(std.mem.find(u8, stale, "last in 12/60(cfg) · pre-edit · soft 10 (pre-edit) · cached ? · out 4") != null);
    try t.expect(std.mem.find(u8, stale, "~20%") == null);
    try t.expect(std.mem.find(u8, stale, "cost $2.500001") != null);
}

test "short context overlay scrolls past the ledger and finds only working rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var screen = try v.Screen.init(a, .{ .cols = 40, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 40,
        .height = 8,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var o = try fixture(a, .context);
    try viewer(&o).info.replace(a, try contextInfo(a, .root, .{}, 0, .{ .cwd = "/" }, .en));
    try viewer(&o).body.replace(a, "first\nsecond\nturn\nthird\nfourth\nfifth\nlast");
    const pal = theme.palette(.main);
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings("h", w.readCell(2, 2).?.char.grapheme);
    _ = try o.key(&ui, .{ .codepoint = '/' }, false);
    _ = try o.key(&ui, .{ .codepoint = 't', .text = "turn" }, true);
    _ = try o.key(&ui, .{ .codepoint = v.Key.enter }, false);
    try o.render(&ui, a, w, pal);
    try t.expectEqual(13, viewer(&o).find.hit.?);
    try t.expectEqualStrings("t", w.readCell(2, 2).?.char.grapheme);
    _ = try o.key(&ui, .{ .codepoint = v.Key.end }, false);
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings("l", w.readCell(2, 6).?.char.grapheme);
}

test "context height changes preserve the first body row across pinned and scrolling headers" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var screen = try v.Screen.init(a, .{ .cols = 100, .rows = 9, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 100,
        .height = 9,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const short = tall.child(.{ .height = 8 });
    const pal = theme.palette(.main);
    var o = try fixture(a, .context);
    try viewer(&o).info.replace(a, try contextInfo(a, .root, .{}, 0, .{ .cwd = "/" }, .en));
    try viewer(&o).body.replace(a, "A\nB\nC\nD\nE\nF\nG\nH\nI");
    try o.render(&ui, a, short, pal);
    try t.expectEqual(5, viewer(&o).scrollHeader());
    try t.expectEqualStrings("h", short.readCell(2, 2).?.char.grapheme);
    try o.scroll(&ui, 6);
    for ([_]v.Window{ short, tall, short, tall }) |w| {
        try o.render(&ui, a, w, pal);
        try t.expect(viewer(&o).find.hit == null);
        try t.expectEqual(2, viewer(&o).firstByte());
        try t.expectEqualStrings("B", w.readCell(2, if (w.height == 8) 2 else 7).?.char.grapheme);
    }
    try o.scroll(&ui, 2);
    try o.render(&ui, a, short, pal);
    try t.expectEqualStrings("D", short.readCell(2, 2).?.char.grapheme);
    _ = try o.key(&ui, .{ .codepoint = v.Key.home }, false);
    try o.render(&ui, a, short, pal);
    try t.expectEqualStrings("h", short.readCell(2, 2).?.char.grapheme);
}

test "all overlays reserve exactly one column on overflow, pickers drag without selecting text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 18, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 18,
        .height = 12,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const win = tall.child(.{ .height = 7 });
    const pal = theme.palette(.main);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    for (std.enums.values(Kind)) |kind| {
        // Their own layouts, tested with them; /help lays out its own rows.
        if (kind == .reader or kind == .transcript or kind == .progress or kind == .settings or kind == .model or kind == .help) continue;
        if (kind == .sessions) {
            // A real session picker cannot fall through to a document viewer.
            var panel: O = .{ .sessions = try Sessions.init(a, &.{ .{ .id = "one", .first = "one" }, .{ .id = "two", .first = "two" } }, .{ .current = "me", .now_ms = 0 }) };
            defer panel.deinit(a);
            try panel.render(&ui, a, win, pal);
            try t.expect(!try panel.mouse(&ui, .{ .col = 17, .row = 3, .kind = .press, .button = .left }));
            try panel.scroll(&ui, 3);
            try panel.render(&ui, a, win, pal);
            try t.expectEqual(1, panel.sessions.list.top);
            try panel.render(&ui, a, try testScreen(a, 80, 24), pal);
            try t.expectEqual(0, panel.sessions.list.top);
            continue;
        }
        if (kind == .feedback) {
            // Target picker has its own header/meta/note rows, reserves column 17 on list overflow, and never selects text on drag.
            const FeedbackPicker = @import("feedback_picker.zig");
            const choices = [_]rt.FeedbackTargetChoice{
                .{ .label = "task-0", .target_type = .episode, .start_node = 1, .end_node = 2 },
                .{ .label = "task-1", .target_type = .episode, .start_node = 3, .end_node = 4 },
                .{ .label = "task-2", .target_type = .episode, .start_node = 5, .end_node = 6 },
                .{ .label = "session", .target_type = .session },
                .{ .label = "Hanu (host)", .target_type = .host },
            };
            var panel: O = .{ .feedback = try FeedbackPicker.init(a, &choices) };
            defer panel.deinit(a);
            try panel.render(&ui, a, win, pal);
            try t.expectEqual(@as(u16, 17), panel.feedback.picker.selection.port.cols());
            try t.expectEqualStrings("▕", win.readCell(17, 2).?.char.grapheme);
            try t.expectEqual(pal.muted, win.readCell(17, 2).?.style.fg);
            try t.expect(try panel.mouse(&ui, .{ .col = 17, .row = 2, .kind = .press, .button = .left }));
            try t.expect(try panel.mouse(&ui, .{ .col = 16, .row = 3, .kind = .drag, .button = .left }));
            try panel.render(&ui, a, win, pal);
            try t.expectEqual(@as(usize, 3), panel.feedback.picker.list.top);
            try t.expectEqualStrings("▕", win.readCell(17, 3).?.char.grapheme);
            try t.expectEqual(pal.subtle, win.readCell(17, 3).?.style.fg);
            try t.expect(try panel.mouse(&ui, .{ .col = 16, .row = 3, .kind = .release, .button = .left }));
            const before = panel.feedback.picker.selected;
            _ = try panel.mouse(&ui, .{ .col = 1, .row = 2, .kind = .press, .button = .left });
            _ = try panel.mouse(&ui, .{ .col = 4, .row = 3, .kind = .drag, .button = .left });
            _ = try panel.mouse(&ui, .{ .col = 4, .row = 3, .kind = .release, .button = .left });
            try t.expect(panel.feedback.picker.selection.range == null and ui.pending.items.len == 0);
            _ = try panel.key(&ui, .{ .codepoint = v.Key.down }, false);
            try t.expectEqual(@min(choices.len - 1, before + 1), panel.feedback.picker.selected);
            try panel.render(&ui, a, tall, pal);
            try t.expectEqual(@as(u16, 18), panel.feedback.picker.selection.port.cols());
            continue;
        }
        var o = try fixture(a, kind);
        if (pick(&o) != null) {
            for (0..8) |i| {
                const id = try a.print("test-{d}", .{i});
                if (kind == .tree) try o.tree.entries.append(a, .{ .id = .root, .label = id }) else try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
            }
        } else try viewer(&o).body.replace(a, "0\n1\n2\n3\n4\n5\n6\n7\n");
        try o.render(&ui, a, win, pal);
        try t.expectEqualStrings("▕", win.readCell(17, 2).?.char.grapheme);
        try t.expectEqual(pal.muted, win.readCell(17, 3).?.style.fg);
        try t.expect(try o.mouse(&ui, .{ .col = 17, .row = 3, .kind = .press, .button = .left }));
        try t.expect(try o.mouse(&ui, .{ .col = 16, .row = 5, .kind = .drag, .button = .left }));
        try o.render(&ui, a, win, pal);
        try t.expectEqual(4, if (pick(&o)) |p| p.list.top else viewer(&o).top);
        try t.expectEqual(pal.subtle, win.readCell(17, 5).?.style.fg);
        try t.expect(try o.mouse(&ui, .{ .col = 16, .row = 5, .kind = .release, .button = .left }));
        if (pick(&o) != null) {
            try t.expectEqual(4, pick(&o).?.selected);
            _ = try o.mouse(&ui, .{ .col = 1, .row = 3, .kind = .press, .button = .left });
            _ = try o.mouse(&ui, .{ .col = 4, .row = 4, .kind = .drag, .button = .left });
            _ = try o.mouse(&ui, .{ .col = 4, .row = 4, .kind = .release, .button = .left });
            _ = try o.key(&ui, .{ .codepoint = v.Key.down }, false);
            try t.expectEqual(5, pick(&o).?.selected);
        } else try t.expectEqual(17, viewer(&o).body.width);
        try t.expect(selection(&o).range == null and ui.pending.items.len == 0);
        try o.render(&ui, a, tall, pal);
        try t.expectEqual(18, selection(&o).port.cols());
        if (pick(&o) == null) try t.expectEqual(18, viewer(&o).body.width);
    }
}

test "picker resize clamps top to the last full page and keeps the entire thumb in bounds" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 40, .rows = 14, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 40,
        .height = 14,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    inline for (.{ .logs, .tree }) |kind| {
        var o = try fixture(a, kind);
        pick(&o).?.selected = 9;
        for (0..10) |i| {
            const id = try a.print("entry-{d}", .{i});
            if (kind == .tree) try o.tree.entries.append(a, .{ .id = .root, .label = id }) else try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        }
        for ([_]u16{ 6, 10, 14 }, [_]usize{ 7, 3, 0 }) |height, top| {
            try o.render(&ui, a, tall.child(.{ .height = height }), ui.palette());
            const p = selection(&o).port;
            try t.expectEqual(top, p.top);
            try t.expect(p.top <= p.total -| p.height);
            if (p.thumb()) |bar| try t.expect(bar.y >= p.y and bar.y + bar.len <= p.y + p.height);
            try t.expectEqualStrings(kit.glyph.select, tall.readCell(0, @intCast(p.y + pick(&o).?.selected - top)).?.char.grapheme);
        }
    }
}

test "overlay anchors header and body bytes independently and applies wheel before drag" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 12, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 12,
        .height = 8,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = try fixture(a, .pager);
    try viewer(&o).info.replace(a, "inline output");
    try viewer(&o).body.replace(a, "1234567890\nB\nC\nD\nE\nF\nG\nH\nI\nJ");
    for ([_]u16{ 12, 7 }) |width| {
        try o.render(&ui, a, w.child(.{ .height = 5, .width = width }), ui.palette());
        try t.expectEqual(0, viewer(&o).top);
        try t.expect(viewer(&o).scrollHeader() > 0 and viewer(&o).selectionRow(0) == null);
        try t.expectEqualStrings("i", w.readCell(0, 2).?.char.grapheme);
    }
    try o.render(&ui, a, w.child(.{ .width = 11 }), ui.palette());
    try o.scroll(&ui, 1);
    for ([_]u16{ 11, 6, 11 }) |width| {
        try o.render(&ui, a, w.child(.{ .width = width }), ui.palette());
        try t.expectEqual(11, viewer(&o).firstByte());
        try t.expectEqualStrings("B", w.readCell(0, selection(&o).port.y).?.char.grapheme);
    }
    for ([_]bool{ false, true }) |paint| {
        o = try fixture(a, .command);
        try viewer(&o).body.replace(a, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
        try o.render(&ui, a, w, ui.palette());
        _ = try o.mouse(&ui, .{ .row = 3, .col = 0, .kind = .press, .button = .left });
        try o.scroll(&ui, 3);
        if (paint) try o.render(&ui, a, w, ui.palette());
        _ = try o.mouse(&ui, .{ .row = 6, .col = 0, .kind = .drag, .button = .left });
        _ = try o.mouse(&ui, .{ .row = 6, .col = 0, .kind = .release, .button = .left });
        try t.expectEqual(4, viewer(&o).top);
        try t.expectEqualStrings(try @import("term_proto").clipboard(a, "b\nc\nd\ne\nf\ng\nh\ni"), ui.pending.items);
        ui.pending.clearRetainingCapacity();
    }
}

test "archive y restores only TABs in the loaded window, not decoder look-behind" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    const tail = "    abc\tdef\n";
    const file = try tmp.dir.createFile(t.io, "log", .{ .read = true });
    try file.writePositionalAll(t.io, "\tbefore\n" ++ tail, 0);
    const size = try file.length(t.io);
    var o: O = .{ .pager = .{
        .archive = .{
            .file = file,
            .io = t.io,
            .size = size,
            .span = tail.len,
            .name = try a.dupe(u8, "log"),
        },
    } };
    defer o.deinit(a);
    _ = try o.pager.archive.?.window(a, &viewer(&o).body, &viewer(&o).info, .{ .raw = size });
    _ = try o.key(&ui, .{ .codepoint = 'y' }, false);
    const record = try @import("term_proto").clipboard(a, tail);
    defer a.free(record);
    try t.expectEqualStrings(record, ui.pending.items);
}

test "tiny modal windows keep one usable row, not just the title and metadata" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 32, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 32,
        .height = 6,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try projection.update(&ui, .{ .tool_call = .{ .call_id = "a", .args = .{ .command = "cmd" } } });
    for ([_]Kind{ .logs, .pager, .command }) |kind| {
        var o = try fixture(a, kind);
        if (kind == .pager) try viewer(&o).info.replace(a, "inline output");
        if (kind != .logs) try viewer(&o).body.replace(a, "XYZ");
        for (1..5) |rows| for (1..33) |cols| {
            const win = w.child(.{ .height = @intCast(rows), .width = @intCast(cols) });
            try o.render(&ui, a, win, ui.palette());
            // Text keeps the margin from 20 columns; the logs marker sits in it.
            const x = if (kind == .logs) 0 else kit.marginAt(win.width);
            try t.expectEqualStrings(if (kind == .logs) kit.glyph.select else "X", win.readCell(x, selection(&o).port.y).?.char.grapheme);
        };
    }
}

fn screenRow(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return std.mem.trimEnd(u8, text.items, " ");
}

fn screenText(a: A, w: v.Window) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..w.height) |y| try text.print(a, "{s}\n", .{try screenRow(a, w, @intCast(y))});
    return text.items;
}

/// The text of row `y` from column `from` to `to`.
fn cellSpan(a: A, w: v.Window, y: u16, from: u16, to: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x = from;
    while (x < @min(to, w.width)) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return text.items;
}

fn testScreen(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

test "/help: headings, keys and one description column inside the margins at 120 and 60 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    inline for (comptime std.enums.values(i18n.Language)) |lang| for ([_]u16{ 120, 60 }) |cols| for ([_]bool{ false, true }) |full| {
        const words = i18n.of(lang);
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .lang = lang, .ui = .{ .fullscreen = full } };
        const pal = ui.palette();
        var o: O = .{ .help = .{} };
        const w = try testScreen(a, cols, 60);
        try o.render(&ui, a, w, pal);
        try t.expectEqualStrings(words.help_title, std.mem.trimStart(u8, try screenRow(a, w, 0), " "));
        // Every row keeps two blank columns on each side.
        for (2..59) |y| for ([_]u16{ 0, 1, cols - 2, cols - 1 }) |x| {
            t.expectEqualStrings(" ", w.readCell(x, @intCast(y)).?.char.grapheme) catch |e| {
                std.debug.print("{t} at {d}: column {d} of row {d}: {s}\n", .{ lang, cols, x, y, try screenRow(a, w, @intCast(y)) });
                return e;
            };
        };
        var keys: u16 = 0;
        for (0..words.help.groups.len) |i| for (words.help.rows(i, full)) |r| {
            keys = @max(keys, theme.width(r.key));
        };
        const desc_x = kit.margin + keys + 2;
        // Each key bold at the margin, its description plain in the shared column.
        var rows: usize = 0;
        for (words.help.groups, 0..) |g, i| {
            const heading = for (2..59) |y| {
                if (std.mem.eql(u8, try screenRow(a, w, @intCast(y)), try std.fmt.allocPrint(a, "  {s}", .{g.title}))) break @as(u16, @intCast(y));
            } else return error.TestUnexpectedResult;
            try t.expectEqual(pal.accent, w.readCell(kit.margin, heading).?.style.fg);
            try t.expect(w.readCell(kit.margin, heading).?.style.bold);
            var y = heading + 1;
            for (words.help.rows(i, full)) |r| {
                try t.expectEqualStrings(r.key, std.mem.trim(u8, try cellSpan(a, w, y, 0, desc_x), " "));
                try t.expect(w.readCell(kit.margin, y).?.style.bold);
                const first = try cellSpan(a, w, y, desc_x, cols);
                try t.expect(first.len != 0 and std.mem.startsWith(u8, r.about, first[0..@min(first.len, 3)]));
                try t.expect(!w.readCell(desc_x, y).?.style.bold);
                y += 1;
                // Wrapped lines stay in the description column.
                while ((try screenRow(a, w, y)).len != 0 and std.mem.trim(u8, try cellSpan(a, w, y, 0, desc_x), " ").len == 0) : (y += 1) {
                    try t.expect(!std.mem.eql(u8, " ", w.readCell(desc_x, y).?.char.grapheme));
                }
                rows += 1;
            }
        }
        try t.expectEqual(@as(usize, if (full) 28 else 27), rows);
        try t.expectEqualStrings("Ctrl+B", words.help.groups[0].rows[4].key);
        // The warning in its colour, after the glyph.
        const warn = for (2..59) |y| {
            if (std.mem.startsWith(u8, try screenRow(a, w, @intCast(y)), "  " ++ kit.glyph.warn ++ " ")) break @as(u16, @intCast(y));
        } else return error.TestUnexpectedResult;
        try t.expectEqual(pal.warning, w.readCell(kit.margin + 2, warn).?.style.fg);
        // The intro's slash is the only bold cell on its row.
        try t.expect(w.readCell(kit.margin + theme.width(words.help.intro[0]), 3).?.style.bold);
        try t.expect(!w.readCell(kit.margin, 3).?.style.bold);
    };
    // At 60 columns a long English description wraps under its own column.
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: O = .{ .help = .{} };
    const w = try testScreen(a, 60, 60);
    try o.render(&ui, a, w, ui.palette());
    const text = try screenText(a, w);
    try t.expect(std.mem.find(u8, text, "  Esc / Ctrl+C             cancel when busy, pause unsent\n" ++ @as([27]u8, @splat(' ')) ++ "inputs\n") != null);
    // Too narrow for the column: each description goes under its key.
    const thin = try testScreen(a, 36, 80);
    try o.render(&ui, a, thin, ui.palette());
    try t.expect(std.mem.find(u8, try screenText(a, thin), "  Alt+Enter / Shift+Enter\n    new line\n") != null);
}

test "full-window panels start their text at column 2 and keep the scrollbar in the right margin" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = try fixture(a, .pager);
    var text: std.ArrayList(u8) = .empty;
    for (0..30) |i| try text.print(a, "line {d} " ++ @as([40]u8, @splat('x')) ++ "\n", .{i});
    try viewer(&o).body.replace(a, text.items);
    const w = try testScreen(a, 40, 10);
    try o.render(&ui, a, w, ui.palette());
    // Wrapped at 36 columns, two blank columns on the left.
    try t.expectEqualStrings("  line 0 " ++ @as([29]u8, @splat('x')) ++ " " ++ kit.glyph.scrollbar, try screenRow(a, w, 2));
    try t.expectEqualStrings("  " ++ @as([11]u8, @splat('x')), try screenRow(a, w, 3));
    try t.expectEqual(36, viewer(&o).body.width);
    try t.expectEqual(38, selection(&o).port.cols());
    try t.expectEqualStrings(kit.glyph.scrollbar, w.readCell(39, 2).?.char.grapheme);
    try t.expectEqualStrings(" ", w.readCell(38, 2).?.char.grapheme);
    // The footer starts in the same column.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 9), "  y copy · / find"));
}

test "a drag, a double click and a triple click select the text right of the margin" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = try fixture(a, .pager);
    try viewer(&o).body.replace(a, "alpha beta gamma\nsecond line\n");
    const w = try testScreen(a, 40, 10);
    try o.render(&ui, a, w, ui.palette());
    const Mouse = @import("../decoder.zig").Mouse;
    const at = struct {
        fn press(col: u16, row: u16, kind: @FieldType(Mouse, "kind")) Mouse {
            return .{ .col = col, .row = row, .kind = kind, .button = .left };
        }
    };
    // From the margin's first column to "beta": the copy starts at "alpha".
    _ = try o.mouse(&ui, at.press(0, 2, .press));
    _ = try o.mouse(&ui, at.press(11, 2, .drag));
    _ = try o.mouse(&ui, at.press(11, 2, .release));
    const span = selection(&o).range.?.ordered();
    try t.expectEqual(0, span.anchor.col);
    try t.expectEqual(9, span.focus.col);
    var got = try span.extract(a, viewer(&o));
    try t.expectEqualStrings("alpha beta", got.items);
    // The highlight sits on the text, not on the margin.
    try o.render(&ui, a, w, ui.palette());
    try t.expect(!std.meta.eql(ui.palette().selection_bg, w.readCell(1, 2).?.style.bg));
    try t.expectEqual(ui.palette().selection_bg, w.readCell(2, 2).?.style.bg);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(11, 2).?.style.bg);
    try t.expect(!std.meta.eql(ui.palette().selection_bg, w.readCell(12, 2).?.style.bg));
    // A double click on "gamma" takes the word under the pointer.
    _ = try o.mouse(&ui, at.press(14, 2, .press));
    _ = try o.mouse(&ui, at.press(14, 2, .release));
    _ = try o.mouse(&ui, at.press(14, 2, .press));
    got = try selection(&o).range.?.ordered().extract(a, viewer(&o));
    try t.expectEqualStrings("gamma", got.items);
    // A triple click takes the line.
    _ = try o.mouse(&ui, at.press(14, 2, .press));
    got = try selection(&o).range.?.ordered().extract(a, viewer(&o));
    try t.expectEqualStrings("alpha beta gamma", got.items);
}

test "/help keeps a find hit on its match when a resize wraps the rows anew" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const pal = ui.palette();
    var o: O = .{ .help = .{} };
    try o.render(&ui, a, try testScreen(a, 120, 12), pal);
    // The second "word": the description of the erase-word keys.
    try lookup(&o, &ui, "word");
    _ = try o.key(&ui, .{ .codepoint = 'n' }, false);
    try t.expectEqual(.found, viewer(&o).find.status);
    const words = "erase word";
    try t.expect(std.mem.startsWith(u8, viewer(&o).body.text.items[viewer(&o).find.hit.? - 6 ..], words));
    // Narrow: each description goes under its key, at other byte offsets.
    for ([_]u16{ 40, 70, 120 }) |cols| {
        const w = try testScreen(a, cols, 12);
        try o.render(&ui, a, w, pal);
        try t.expect(std.mem.startsWith(u8, viewer(&o).body.text.items[viewer(&o).find.hit.? - 6 ..], words));
        var shown = false;
        for (2..11) |y| shown = shown or std.mem.find(u8, try screenRow(a, w, @intCast(y)), words) != null;
        try t.expect(shown);
    }
}

test "/help keeps the PgUp hit when widening reveals an earlier empty draft" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: O = .{ .help = .{} };
    const needle = "empty draft";
    for ([_]u16{ 47, 120 }) |cols| {
        try o.render(&ui, a, try testScreen(a, cols, 12), ui.palette());
        if (cols == 47) try lookup(&o, &ui, needle);
        const text = viewer(&o).body.text.items;
        const pgup = std.mem.find(u8, text, "PgUp / Home").?;
        try t.expectEqual(std.mem.findPos(u8, text, pgup, needle).?, viewer(&o).find.hit.?);
    }
    // When the Alt+↑ hit splits, fall forward to PgUp.
    _ = try o.key(&ui, .{ .codepoint = 'N' }, false);
    try t.expectEqual(.found, viewer(&o).find.status);
    try o.render(&ui, a, try testScreen(a, 47, 12), ui.palette());
    try t.expectEqual(std.mem.find(u8, viewer(&o).body.text.items, needle).?, viewer(&o).find.hit.?);
    // Only Alt+↑ fits now. Don't jump backward when PgUp splits.
    try o.render(&ui, a, try testScreen(a, 55, 12), ui.palette());
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, needle) != null);
    try t.expect(viewer(&o).find.hit == null and viewer(&o).find.status == .idle);
}

test "/help shows its footer and find line in its language; so does the pager" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const english = [_][]const u8{ "copy", "find", "next/prev", "wheel", "close", "cancel", "not found" };
    inline for (comptime std.enums.values(i18n.Language)) |lang| for ([_]Kind{ .help, .pager }) |kind| {
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .lang = lang };
        var o = try fixture(a, kind);
        if (kind == .pager) try viewer(&o).body.replace(a, "pager text");
        const w = try testScreen(a, 160, 12);
        var rows: [3][]const u8 = undefined;
        try o.render(&ui, a, w, ui.palette());
        rows[0] = try screenRow(a, w, 11);
        try lookup(&o, &ui, "absent-word");
        try o.render(&ui, a, w, ui.palette());
        rows[1] = try screenRow(a, w, 11);
        _ = try o.key(&ui, .{ .codepoint = '/' }, false);
        try o.render(&ui, a, w, ui.palette());
        rows[2] = try screenRow(a, w, 11);
        const localized = lang != .en;
        for (rows, 0..) |row, i| {
            const found = for (english) |word| {
                if (std.mem.find(u8, row, word) != null) break true;
            } else false;
            t.expect(found != localized) catch |e| {
                std.debug.print("{t} {t} row {d}: {s}\n", .{ lang, kind, i, row });
                return e;
            };
        }
    };
}

test "Ctrl+O viewer opens at the end with every cell expanded; Home shows the rows below; Ctrl+T hides thinking" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\nTWELVE\n";
    try projection.update(&ui, .{ .user = "run it" });
    try projection.update(&ui, .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "seq 12" } } });
    try projection.update(&ui, .{ .tool_summary = .{ .id = "x", .output = output, .code = 0, .failed = false, .bytes = output.len, .ms = 3 } });
    try projection.update(&ui, .{ .reasoning_done = "why" });
    try projection.update(&ui, .{ .answer = "LAST-LINE" });
    const pal = ui.palette();
    var o = transcript(&ui);
    const win = try testScreen(a, 40, 12);
    try o.render(&ui, a, win, pal);
    try t.expectEqualStrings(" Transcript", try screenRow(a, win, 0));
    try t.expectEqual(pal.overlay_bg, win.readCell(39, 0).?.style.bg);
    try t.expectEqualStrings("  Ctrl+T thinking · ↑/↓    Esc/q close", try screenRow(a, win, 11));
    // At the end: the answer is the last body row, nothing below it.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "◆ LAST-LINE"));
    try t.expect(std.mem.find(u8, try screenRow(a, win, 11), "End ↓") == null);
    _ = try o.key(&ui, .{ .codepoint = v.Key.home }, false);
    try o.render(&ui, a, win, pal);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 2), "❯ run it"));
    const bottom = try screenRow(a, win, 11);
    try t.expect(std.mem.find(u8, bottom, "L · End ↓") != null);
    // Every line of the call shows; nothing folds.
    const tall = try testScreen(a, 40, 30);
    try o.render(&ui, a, tall, pal);
    const all = try screenText(a, tall);
    for ([_][]const u8{ "● Bash(seq 12)", "TWELVE", "◇ Thought", "│ why" }) |part| try t.expect(std.mem.find(u8, all, part) != null);
    try t.expect(std.mem.find(u8, all, "Ctrl+O to expand") == null);
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 't', .mods = .{ .ctrl = true } }, false));
    try o.render(&ui, a, tall, pal);
    const hidden = try screenText(a, tall);
    try t.expect(std.mem.find(u8, hidden, "◇ Thought · 3 B (Ctrl+T)") != null and std.mem.find(u8, hidden, "│ why") == null);
    for ([_]v.Key{ .{ .codepoint = 'q' }, .{ .codepoint = v.Key.escape }, .{ .codepoint = 'o', .mods = .{ .ctrl = true } } }) |k| {
        try t.expectEqual(Action.close, try o.key(&ui, k, false));
    }
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'x' }, false));
    // Ctrl+P opens /logs; its hint comes last, after the keys a narrow footer keeps.
    try t.expectEqual(Action.logs, try o.key(&ui, .{ .codepoint = 'p', .mods = .{ .ctrl = true } }, false));
    _ = try o.key(&ui, .{ .codepoint = v.Key.end }, false);
    const wide = try testScreen(a, 60, 12);
    try o.render(&ui, a, wide, pal);
    const keys = try screenRow(a, wide, 11);
    try t.expect(std.mem.startsWith(u8, keys, "  Ctrl+T thinking · y copy · Ctrl+P logs") and std.mem.endsWith(u8, keys, "Esc/q close"));
}

test "viewer drag copies the rendered graphemes and y copies the selection again" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const proto = @import("term_proto");
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try projection.update(&ui, .{ .answer = "alpha 界 beta\nsecond" });
    var o = transcript(&ui);
    const win = try testScreen(a, 30, 8);
    try o.render(&ui, a, win, ui.palette());
    try t.expectEqualStrings("◆ alpha 界 beta", try screenRow(a, win, 2));
    _ = try o.mouse(&ui, .{ .col = 2, .row = 2, .kind = .press, .button = .left });
    _ = try o.mouse(&ui, .{ .col = 9, .row = 2, .kind = .drag, .button = .left });
    _ = try o.mouse(&ui, .{ .col = 9, .row = 2, .kind = .release, .button = .left });
    const want = try proto.clipboard(a, "alpha 界");
    try t.expectEqualStrings(want, ui.pending.items);
    ui.pending.clearRetainingCapacity();
    try o.render(&ui, a, win, ui.palette());
    try t.expectEqual(ui.palette().selection_bg, win.readCell(4, 2).?.style.bg);
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'y' }, false));
    try t.expectEqualStrings(want, ui.pending.items);
}

/// A realistic committed file: an edited note on top, two turns, one long
/// Bash output with an escape sequence and tabs, and a second note of the
/// first one's size.
fn contextFixture(a: A) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"kind\":\"note\",\"text\":\"Tax rules live in tax.zig\"}\n");
    try out.appendSlice(a, "{\"kind\":\"user\",\"text\":\"survey the billing module\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"c1\",\"name\":\"bash\",\"args\":{\"command\":\"ls src/billing\",\"timeout_s\":120}}]}\n");
    try out.appendSlice(a, "{\"kind\":\"tool_output\",\"call_id\":\"c1\",\"output\":\"\\u001b[31msrc/billing/invoice_1.zig\\tok\\u0007");
    for (2..200) |i| try out.print(a, "\\nsrc/billing/invoice_{d}.zig\\tok", .{i});
    try out.appendSlice(a, "\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"text\":\"The module has 199 invoice files.\"}\n");
    try out.appendSlice(a, "{\"kind\":\"user\",\"text\":\"run the tests\\n\\n   please\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"c2\",\"name\":\"bash\",\"args\":{\"command\":\"zig build test\",\"timeout_s\":120}}]}\n");
    try out.appendSlice(a, "{\"kind\":\"tool_output\",\"call_id\":\"c2\",\"output\":\"All 5 passed\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"text\":\"All pass.\"}\n");
    try out.appendSlice(a, "{\"kind\":\"note\",\"text\":\"Pay rules live in pay.zig\"}\n");
    return out.items;
}

fn contextFacts(bytes: []const u8) Ledger.Facts {
    return .{
        .budget = .{
            .usage = .{ .input = 300_000, .cached = 150_000, .output = 9_000, .turn = 2, .cost_microusd = 1_420_000 },
            .last_in = 150_000,
            .last_cached = 70_000,
            .last_out = 4_000,
            .capacity = 922_000,
            .soft_budget = 100_000,
            .file = .{ .bytes = bytes.len, .users = 2, .rows = 10, .notes = 2 },
            .lineage_users = 2,
            .context_edits = 1,
        },
        .head = @fromBackingInt(8),
        .shell = .{ .cwd = "/repo", .env_delta = &.{.{ .key = "A", .value = "B" }} },
        .wire = "ws#3",
    };
}

/// The file order of the fixture's rows, largest first, ties in file order.
fn contextRanking(a: A, bytes: []const u8) ![]const usize {
    var sizes: std.ArrayList(usize) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (it.next()) |line| try sizes.append(a, line.len + 1);
    const order = try a.alloc(usize, sizes.items.len);
    for (order, 0..) |*o, i| o.* = i;
    std.sort.insertion(usize, order, sizes.items, struct {
        fn f(s: []const usize, l: usize, r: usize) bool {
            return s[l] > s[r];
        }
    }.f);
    return order;
}

test "context ranks rows largest first: rank, kind, turn, preview, bar, size and share in aligned columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit(a);
    const w = try testScreen(a, 100, 16);
    const pal = ui.palette();
    try o.render(&ui, a, w, pal);
    const rows: [16][]const u8 = blk: {
        var r: [16][]const u8 = undefined;
        for (&r, 0..) |*row, y| row.* = try screenRow(a, w, @intCast(y));
        break :blk r;
    };
    // Header: the title, and the facts flush right.
    try t.expect(std.mem.startsWith(u8, rows[0], "  Context "));
    try t.expect(std.mem.find(u8, rows[0], "ctx ~16% · 150k/922k · file ") != null);
    try t.expect(std.mem.endsWith(u8, rows[0], " · soft 150%"));
    try t.expectEqual(100 - kit.margin, theme.width(rows[0]));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    // The rows by size, the largest first and selected; the equal notes keep file order.
    const order = try contextRanking(a, bytes);
    try t.expectEqual(3, order[0]);
    const kinds = [_][]const u8{ "note", "user", "call", "bash", "answer", "user", "call", "bash", "answer", "note" };
    for (order, 0..) |index, rank| {
        const row = rows[2 + rank];
        const want = try a.print("{d:>2}  {s}", .{ rank + 1, kinds[index] });
        try t.expect(std.mem.startsWith(u8, row[if (rank == 0) kit.glyph.select.len + 1 else 2..], want));
    }
    // Ties keep file order: the two calls of 119 bytes, the note, user and note of 51.
    try t.expectEqualSlices(usize, &.{ 3, 2, 6, 4, 7, 5, 0, 1, 9, 8 }, order);
    try t.expect(std.mem.find(u8, rows[2], "t1  src/billing/invoice_1.zig ok src/billing/invoice_2.zig") != null);
    try t.expect(std.mem.endsWith(u8, rows[2], "%"));
    // Columns: kind, turn and preview start, sizes end and shares end in the same columns.
    const kind = column(rows[3], kinds[order[1]]);
    for (3..12) |y| try t.expectEqual(kind, column(rows[y], kinds[order[y - 2]]));
    try t.expectEqual(column(rows[2], "t1"), column(rows[4], "t2"));
    try t.expectEqual(column(rows[2], "src/"), column(rows[4], "$ zig build test"));
    // Shares end at the right margin, two columns before the window edge.
    for (2..12) |y| try t.expectEqual(98, theme.width(rows[y]));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(76, 2).?.char.grapheme);
    try t.expectEqual(pal.focus, w.readCell(76, 2).?.style.fg);
    try t.expectEqual(pal.selection_bg, w.readCell(97, 2).?.style.bg);
    // The long output stands out; a small row does not.
    try t.expectEqual(pal.warning, w.readCell(@intCast(kind), 2).?.style.fg);
    try t.expectEqual(pal.text, w.readCell(@intCast(kind), 3).?.style.fg);
    // Every other number on one dim line; key hints below, esc flush right.
    try t.expect(std.mem.startsWith(u8, rows[14], "  turn 2 · $1.42 · Σ in 300k cached 150k out 9k · last cached 70k out 4k · edits 1 · 0 blobs"));
    try t.expectEqual(pal.muted, w.readCell(2, 14).?.style.fg);
    try t.expect(std.mem.startsWith(u8, rows[15], "  Enter open · r file order · i raw · y copy") and std.mem.endsWith(u8, rows[15], " Esc/q close"));
    try t.expectEqualStrings("e", w.readCell(97, 15).?.char.grapheme);
    // Wider, the line ends with the cwd and the environment delta; the rest is behind `i`.
    const wide = try testScreen(a, 140, 16);
    try o.render(&ui, a, wide, pal);
    try t.expect(std.mem.endsWith(u8, try screenRow(a, wide, 14), " · cwd /repo · env 1"));
}

fn column(row: []const u8, needle: []const u8) usize {
    return theme.width(row[0..std.mem.find(u8, row, needle).?]);
}

test "context previews drop control bytes and fold blank runs, cut to the width with an ellipsis" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit(a);
    const w = try testScreen(a, 72, 14);
    try o.render(&ui, a, w, ui.palette());
    var saw_user = false;
    for (0..14) |y| {
        const row = try screenRow(a, w, @intCast(y));
        try t.expect(std.mem.findAny(u8, row, "\x1b\x07\t\r") == null);
        try t.expect(theme.width(row) <= 72);
        if (std.mem.find(u8, row, "run the tests please") != null) saw_user = true;
    }
    try t.expect(saw_user);
    const top = try screenRow(a, w, 2);
    try t.expect(std.mem.find(u8, top, "src/billing/invoice_1.zig ok src/" ++ kit.glyph.ellipsis) != null or
        std.mem.find(u8, top, kit.glyph.ellipsis) != null);
}

test "context keys: arrows select, r keeps the row in file order, enter opens it in full, esc goes back then closes, y and i" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit(a);
    const w = try testScreen(a, 100, 16);
    const pal = ui.palette();
    const order = try contextRanking(a, bytes);
    try o.render(&ui, a, w, pal);
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.down }, false));
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.down }, false));
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 4).?.char.grapheme);
    // `r`: file order, the same row still selected, now at its file position.
    const index = order[2];
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'r' }, false));
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, @intCast(2 + index)).?.char.grapheme);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 2), "note") != null);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 5), "bash") != null);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 15), "r by size") != null);
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'r' }, false));
    // Enter: the largest row in full, through the text view.
    _ = try o.key(&ui, .{ .codepoint = v.Key.home }, false);
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.enter }, false));
    try o.render(&ui, a, w, pal);
    const head = try screenRow(a, w, 0);
    try t.expect(std.mem.startsWith(u8, head, "  Context"));
    try t.expect(std.mem.find(u8, head, "bash · t1 · #4 · ") != null);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 2), "  src/billing/invoice_1.zig    ok"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 3), "  src/billing/invoice_2.zig    ok"));
    try t.expect(std.mem.find(u8, try screenRow(a, w, 15), "Esc back") != null);
    // Esc goes back to the list, the selection kept; Esc again closes.
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.escape }, false));
    try o.render(&ui, a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 2).?.char.grapheme);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 2), "bash") != null);
    // `y` copies the whole committed file, as before.
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'y' }, false));
    try t.expect(ui.pending.items.len != 0);
    try t.expect(std.mem.find(u8, ui.feedback.items, "copied") != null);
    ui.clearFeedback();
    // `i`: the view /context opened before the list, the full ledger over
    // the raw file, with find, scroll and copy; Esc back.
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'i' }, false));
    try o.render(&ui, a, w, pal);
    const raw = try screenText(a, w);
    try t.expect(std.mem.startsWith(u8, raw, "  Context · working/context.jsonl (read only)"));
    try t.expect(std.mem.find(u8, raw, " snapshot\n") != null);
    try t.expect(std.mem.find(u8, raw, "head #8 · rows 10 · notes 2 · 0 blobs · edits 1") != null);
    try t.expect(std.mem.find(u8, raw, "{\"kind\":\"note\",\"text\":\"Tax rules live in tax.zig\"}") != null);
    try t.expectEqualStrings(bytes, viewer(&o).body.text.items);
    _ = try o.key(&ui, .{ .codepoint = '/' }, false);
    _ = try o.key(&ui, .{ .codepoint = 'x', .text = "invoice_150.zig" }, true);
    _ = try o.key(&ui, .{ .codepoint = v.Key.enter }, false);
    try o.render(&ui, a, w, pal);
    try t.expectEqual(std.mem.find(u8, bytes, "invoice_150.zig").?, viewer(&o).find.hit.?);
    try t.expect(std.mem.find(u8, try screenText(a, w), "invoice_150.zig") != null);
    try t.expect(viewer(&o).top > 0);
    _ = try o.key(&ui, .{ .codepoint = 'y' }, false);
    try t.expect(std.mem.endsWith(u8, ui.pending.items, try @import("term_proto").clipboard(a, bytes)));
    ui.clearFeedback();
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.escape }, false));
    try t.expect(o.context.ledger.open == .list);
    try t.expectEqual(Action.close, try o.key(&ui, .{ .codepoint = v.Key.escape }, false));
}

test "context header and ledger read the file fill alike, an empty file included; blobs counted once" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blob = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const small = "{\"kind\":\"user\",\"text\":\"hi\"}\n{\"kind\":\"assistant\",\"opaque_refs\":[\"" ++ blob ++ "\",\"" ++ blob ++ "\"]}\n";
    for ([_]struct { []const u8, []const u8 }{ .{ "", "0%" }, .{ small, "<1%" } }) |case| {
        const bytes, const fill = case;
        var facts = contextFacts(bytes);
        facts.budget.file.rows = 0;
        var o = try contextView(a, bytes, facts);
        defer o.deinit(a);
        const c = &o.context.ledger;
        try t.expectEqualStrings(try a.print("file {s} ({s})", .{ try cells.bytes(a, bytes.len), fill }), c.facts[1]);
        try t.expect(std.mem.find(u8, c.ledger, try a.print("file {d} bytes / 8 MiB ({s})", .{ bytes.len, fill })) != null);
        const blobs = try a.print("{d} blob", .{@intFromBool(bytes.len != 0)});
        try t.expect(std.mem.find(u8, c.ledger, blobs) != null);
    }
}

test "context fits tiny terminals: 1-6 rows, 1-40 columns, the selected row in view" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit(a);
    for ([_]u16{ 1, 2, 3, 4, 5, 6 }) |rows| for ([_]u16{ 1, 8, 20, 24, 30, 36, 40 }) |cols| {
        const w = try testScreen(a, cols, rows);
        for ([_]u21{ v.Key.end, v.Key.up, v.Key.home }) |k| {
            _ = try o.key(&ui, .{ .codepoint = k }, false);
            try o.render(&ui, a, w, ui.palette());
            if (rows < 3 or cols < 20) continue;
            // The header on top, the footer at the bottom, the selection between.
            try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 0), "  Context"));
            const marked = for (0..rows) |y| {
                if (std.mem.eql(u8, w.readCell(0, @intCast(y)).?.char.grapheme, kit.glyph.select)) break y;
            } else return error.TestUnexpectedResult;
            try t.expect(marked >= 1 and marked < rows - 1);
            const row = try screenRow(a, w, @intCast(marked));
            try t.expect(std.mem.find(u8, row, " B") != null or std.mem.find(u8, row, "KiB") != null);
        }
    };
    // Columns never overlap: every word on a row is a whole column of that
    // row, in column order, and the size outlasts the kind.
    _ = try o.key(&ui, .{ .codepoint = v.Key.home }, false);
    for (8..21) |cols| {
        const w = try testScreen(a, @intCast(cols), 16);
        try o.render(&ui, a, w, ui.palette());
        const c = &o.context.ledger;
        for (2..14) |y| {
            const pos = c.list.top + y - 2;
            if (pos >= c.rows.len) break;
            const r = c.rows[c.ranked_order[pos]];
            var want: std.ArrayList([]const u8) = .empty;
            try want.append(a, try a.print("{d}", .{pos + 1}));
            try want.append(a, @tagName(r.kind));
            if (r.turn != 0) try want.append(a, try a.print("t{d}", .{r.turn}));
            var size = std.mem.splitScalar(u8, try cells.bytes(a, r.bytes), ' ');
            while (size.next()) |part| try want.append(a, part);
            const size_at = want.items.len - 2;
            try want.append(a, try a.print("{d}%", .{r.bytes * 100 / c.file.len}));
            var next: usize = 0;
            var kind = false;
            var sized = false;
            var words = std.mem.tokenizeScalar(u8, try screenRow(a, w, @intCast(y)), ' ');
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, kit.glyph.select)) continue;
                if (std.mem.count(u8, word, kit.glyph.bar) * kit.glyph.bar.len == word.len) continue;
                const at = for (want.items[next..], next..) |item, i| {
                    if (std.mem.eql(u8, item, word) or (std.mem.eql(u8, word, "<1%") and i == want.items.len - 1)) break i;
                } else {
                    std.debug.print("{d} columns, row {d}: {s} out of place in \"{s}\"\n", .{ cols, y, word, try screenRow(a, w, @intCast(y)) });
                    return error.TestUnexpectedResult;
                };
                if (at == 1) kind = true;
                if (at == size_at) sized = true;
                next = at + 1;
            }
            try t.expect(sized or !kind);
        }
    }
    // Enter and Esc in a 3-row window.
    const w = try testScreen(a, 24, 3);
    _ = try o.key(&ui, .{ .codepoint = v.Key.enter }, false);
    try o.render(&ui, a, w, ui.palette());
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = v.Key.escape }, false));
    try o.render(&ui, a, w, ui.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 0), "  Context"));
}

fn testEngine(tmp: *std.testing.TmpDir, env: *std.process.Environ.Map) !rt {
    return rt.init(std.testing.allocator, std.testing.io, tmp.dir, env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
}

test "a background pager reads a sparse archive past 4 GiB by positional windows, never past the saved prefix" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-1");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    const wrap: u64 = 1 << 32;
    const saved = wrap + 3 * Archive.limit;
    {
        const f = try tmp.dir.createFile(t.io, path, .{});
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "HEAD\n", 0);
        // 界 straddles byte 2^32.
        try f.writePositionalAll(t.io, "\nAB界CD\n", wrap - 4);
        try f.writePositionalAll(t.io, "\nTAIL\n", saved - 6);
        // Bytes past the saved prefix: a replaced file, never shown.
        try f.writePositionalAll(t.io, "SECRET\n", saved);
    }
    const facts: m.task.Progress = .{ .observed_bytes = saved + 4096, .saved_bytes = saved, .cut = .archive_max, .cut_offset = saved, .log_incomplete = true };
    var o = try backgroundPager(a, &engine, .en, path, facts, null);
    defer o.deinit(a);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const arc = &o.pager.archive.?;
    try t.expectEqual(saved, arc.size);
    const status = try std.fmt.allocPrint(a, "\nsaved {d}/{d} B · cut archive_max at byte {d} (incomplete)", .{ saved, saved + 4096, saved });
    defer a.free(status);
    try t.expect(std.mem.endsWith(u8, viewer(&o).info.text.items, status));
    try t.expect(std.mem.startsWith(u8, viewer(&o).body.text.items, "HEAD\n"));
    viewer(&o).height = 12;
    try viewer(&o).layout(a, 80);
    // The last window ends at the saved prefix, never in the discarded bytes.
    _ = try o.key(&ui, .{ .codepoint = v.Key.end }, false);
    try t.expect(arc.offset > wrap and arc.end == saved);
    try t.expect(std.mem.endsWith(u8, viewer(&o).body.text.items, "TAIL\n"));
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "SECRET") == null);
    // A window across 2^32 decodes the split character whole; scrolling back
    // from its top loads the window before it.
    _ = try arc.window(a, &viewer(&o).body, &viewer(&o).info, .{ .raw = wrap });
    try t.expect(arc.offset < wrap and wrap < arc.end);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "AB界CD") != null);
    try viewer(&o).layout(a, 80);
    viewer(&o).top = 0;
    const before = arc.offset;
    try o.scroll(&ui, -1);
    try t.expect(arc.offset < before and std.unicode.utf8ValidateSlice(viewer(&o).body.text.items));
    try t.expect(viewer(&o).body.text.capacity <= Archive.limit);
    // A saved prefix is never copied as the whole log; a selection still copies.
    _ = try o.key(&ui, .{ .codepoint = 'y' }, false);
    try t.expect(std.mem.startsWith(u8, ui.feedback.items, "Incomplete background log"));
    // The file shrinks under the window: a short read, not bytes from elsewhere.
    const f = try tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
    defer f.close(t.io);
    try f.setLength(t.io, wrap);
    try t.expectError(error.EndOfStream, o.key(&ui, .{ .codepoint = v.Key.end }, false));
}

test "a background pager without a readable file keeps the task's archive facts" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-2");
    const open_failed: m.task.Progress = .{ .observed_bytes = 4, .archive_error = .open, .log_incomplete = true };
    for ([_]?[]const u8{ path, null }, [_][]const u8{ "Failed: FileNotFound", "no verified archive" }) |file, why| {
        var o = try backgroundPager(a, &engine, .en, file, open_failed, null);
        defer o.deinit(a);
        try t.expect(o.pager.archive == null and o.pager.source == .background);
        const want = try std.fmt.allocPrint(a, "{s}\nsaved 0/4 B · archive I/O failure: open (incomplete)", .{why});
        defer a.free(want);
        try t.expectEqualStrings(want, viewer(&o).info.text.items);
    }
    // A live task's file appears later: its facts still change, never into another task's file.
    var o = try backgroundPager(a, &engine, .en, path, .{ .observed_bytes = 0 }, m.task.Id.parse("bg-7-1-2") catch unreachable);
    defer o.deinit(a);
    try o.pager.backgroundFacts(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, true);
    try t.expectEqualStrings("Failed: FileNotFound\nsaved 9/9 B", viewer(&o).info.text.items);
    try o.pager.backgroundFacts(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expectEqual(null, o.task());
}

test "a live background pager grows with the saved prefix, follows its end and keeps a scrolled place" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-3");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    const f = try tmp.dir.createFile(t.io, path, .{});
    defer f.close(t.io);
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(a);
    for (0..40) |i| try log.print(a, "line {d}\n", .{i});
    try f.writePositionalAll(t.io, log.items, 0);
    const id = try m.task.Id.parse("bg-7-1-3");
    var o = try backgroundPager(a, &engine, .en, path, .{ .observed_bytes = log.items.len, .saved_bytes = log.items.len }, id);
    defer o.deinit(a);
    viewer(&o).height = 10;
    try viewer(&o).layout(a, 60);
    viewer(&o).top = viewer(&o).last();
    // New bytes inside the saved prefix: the reader at the end stays there.
    try f.writePositionalAll(t.io, "line 40\nline 41\n", log.items.len);
    const grown = log.items.len + 16;
    try o.pager.backgroundFacts(a, &engine, path, .{ .observed_bytes = grown, .saved_bytes = grown }, true);
    try t.expectEqual(grown, o.pager.archive.?.size);
    try t.expect(std.mem.endsWith(u8, viewer(&o).body.text.items, "line 41\n") and viewer(&o).top == viewer(&o).last());
    // Cut: the saved prefix stops, the observed count goes on; bytes the
    // file may hold past the prefix stay unread.
    try f.writePositionalAll(t.io, "DISCARDED\n", grown);
    const cut: m.task.Progress = .{ .observed_bytes = grown + 4000, .saved_bytes = grown, .cut = .archive_total, .cut_offset = grown, .log_incomplete = true };
    viewer(&o).top = 0;
    try o.pager.backgroundFacts(a, &engine, path, cut, true);
    try t.expectEqual(0, viewer(&o).top);
    try t.expectEqual(grown, o.pager.archive.?.size);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "DISCARDED") == null);
    const want = try std.fmt.allocPrint(a, "saved {d}/{d} B · cut archive_total at byte {d} (incomplete)", .{ grown, grown + 4000, grown });
    defer a.free(want);
    try t.expect(std.mem.endsWith(u8, viewer(&o).info.text.items, want));
}

test "settlement reconciles a background pager with the verified file: one that appeared opens, one refused closes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-4");
    const id = try m.task.Id.parse("bg-7-1-4");
    // Opened before the file existed, the pager shows the file it settles with.
    var o = try backgroundPager(a, &engine, .en, path, .{ .observed_bytes = 0 }, id);
    defer o.deinit(a);
    viewer(&o).height = 10;
    try viewer(&o).layout(a, 60);
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "verified\n" });
    try o.pager.backgroundFacts(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expect(o.pager.archive != null and o.task() == null);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "verified") != null);
    // Open while the task ran, the file then fails its identity check: the
    // body goes, nothing is left to select, the facts stay.
    var p = try backgroundPager(a, &engine, .en, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, id);
    defer p.deinit(a);
    p.pager.text.height = 10;
    try p.pager.text.layout(a, 60);
    try t.expect(std.mem.find(u8, p.pager.text.body.text.items, "verified") != null);
    try p.pager.backgroundFacts(a, &engine, null, .{ .observed_bytes = 9, .saved_bytes = 9, .archive_error = .identity, .log_incomplete = true }, false);
    try t.expect(p.pager.archive == null and p.pager.text.body.text.items.len == 0 and p.pager.text.top == 0);
    try t.expectEqualStrings("no verified archive\nsaved 9/9 B · archive I/O failure: identity (incomplete)", p.pager.text.info.text.items);
}

test "settlement drops a descriptor on a file the verified path no longer names and opens the named one" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-5");
    const id = try m.task.Id.parse("bg-7-1-5");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "replaced\n" });
    var o = try backgroundPager(a, &engine, .en, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, id);
    defer o.deinit(a);
    viewer(&o).height = 10;
    try viewer(&o).layout(a, 60);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "replaced") != null);
    // The path settles on another inode of the same length.
    try tmp.dir.deleteFile(t.io, path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "verified\n" });
    try o.pager.backgroundFacts(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expect(o.pager.archive != null and o.task() == null);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "verified") != null);
    try t.expect(std.mem.find(u8, viewer(&o).body.text.items, "replaced") == null);
}

test "Progress pages forward once until the window it asked for arrives" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var ui: View = .{ .a = ar.allocator(), .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var rows: [150]rt.TaskView = undefined;
    for (&rows, 0..) |*task, i| task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 1, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 60 };
    try task_view.setTasks(&ui, .{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    var o = progressView(&ui);
    o.progress.at_end = true;
    for (0..3) |_| _ = try o.key(&ui, .{ .codepoint = v.Key.page_down }, false);
    try t.expectEqual(1, o.progress.depth);
    try t.expectEqual(100, ui.task_cursor);
    // The window arrives; PgUp at its top goes back to the first.
    try task_view.setTasks(&ui, .{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 1 });
    _ = try o.key(&ui, .{ .codepoint = v.Key.page_up }, false);
    try t.expectEqual(0, o.progress.depth);
    try t.expectEqual(0, ui.task_cursor);
}

test "ListCursor pins long selections and clamps detached pages after shrinking" {
    const t = std.testing;
    const Cursor = @import("../list_cursor.zig");
    var list: Cursor = .{ .page = 3 };
    list.fit(20, 4, 11);
    try t.expectEqual(4, list.top);
    try t.expectEqual(9, list.at(6, 7).?);
    try t.expectEqual(null, list.at(7, 7));
    list.scroll(std.math.maxInt(i64));
    list.fit(7, 0, 1);
    try t.expectEqual(4, list.top);
    list.fit(0, 0, 0);
    try t.expectEqual(0, list.top);
    list.scroll(std.math.minInt(i64));
    try t.expectEqual(0, list.top);
    list.reveal = true;
    list.fit(9, 7, 8);
    try t.expectEqual(5, list.top);
}

test "LineInput keeps whole graphemes, rejects broken fields and filters pasted find text" {
    const t = std.testing;
    var line: @import("../line_input.zig").LineInput(5) = .{};
    line.set("ae\u{301}");
    try t.expect(!line.typeKey(.{ .codepoint = '界' }, false));
    try t.expectEqualStrings("ae\u{301}", line.text());
    line.erase();
    try t.expectEqualStrings("a", line.text());
    const key: v.Key = .{ .codepoint = 'x', .text = "\r界\n\x1b\u{85}\u{2028}z" };
    try t.expect(!line.typeKey(key, false));
    try t.expect(!line.typeKey(.{ .codepoint = 'x', .text = "\xff" }, true));
    try t.expect(line.typeKey(key, true));
    try t.expectEqualStrings("a界z", line.text());
    try t.expect(!line.typeKey(.{ .codepoint = 'x' }, true));
}

test "TextViewer excludes the scrolling header and final newline from selectable rows" {
    const t = std.testing;
    var text: Viewer = .{ .height = 5 };
    defer text.deinit(t.allocator);
    try text.info.replace(t.allocator, "title\nnotice");
    try text.body.replace(t.allocator, "first\nlast\n");
    try text.layout(t.allocator, 32);
    try t.expectEqual(2, text.scrollHeader());
    try t.expectEqual(4, text.totalRows());
    try t.expectEqual(null, text.selectionRow(1));
    try t.expectEqualStrings("first", text.selectionRow(2).?.text);
    try t.expectEqual(null, text.selectionRow(4));
    try text.scroll(t.allocator, null, std.math.maxInt(i64));
    try t.expectEqual(2, text.top);
    try t.expectEqual(text.top, text.selection.port.top);
}

test "Overlay dispatches every tag without a residual call or clipboard on pasted shortcuts" {
    const t = std.testing;
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    for (std.enums.values(Kind)) |kind| {
        var panel = try fixture(t.allocator, kind);
        defer panel.deinit(t.allocator);
        for ([_]u21{ 'q', 'y', 'c', v.Key.escape }) |cp| {
            try t.expectEqual(Action.none, try panel.key(&ui, .{ .codepoint = cp }, true));
            try t.expectEqual(kind, std.meta.activeTag(panel));
        }
        try t.expectEqual(null, panel.focusedCall(&ui));
        try t.expectEqual(null, panel.task());
        try t.expectEqual(0, ui.pending.items.len);
    }
}

test "Overlay consumes Esc in a log filter before switching to a bookmarked command" {
    const t = std.testing;
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try projection.update(&ui, .{ .tool_call = .{ .call_id = "one", .args = .{ .command = "printf x" } } });
    var o: O = .{ .logs = .{} };
    defer o.deinit(t.allocator);
    try lookup(&o, &ui, "printf");
    for ([_]u21{ '/', 'c', v.Key.escape }) |cp| {
        try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = cp }, false));
        try t.expect(o == .logs);
    }
    try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = 'c' }, false));
    try t.expect(o == .command);
    try t.expectEqualStrings("printf", o.command.call.back.?.query.line.text());
    try t.expectEqualStrings("printf x", o.command.text.body.text.items);
    try t.expectEqual(Action.logs, try o.key(&ui, .{ .codepoint = v.Key.escape }, false));
}

test "model picker cells keep CJK notes, live choice and exact prices apart at both widths" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [8]@import("../model_choice.zig").Row = undefined;
    const notes = try std.mem.concat(a, u8, &@as([70][]const u8, @splat("測試")));
    for (&rows, 0..) |*row, i| row.* = .{
        .model = try a.print("model-{d}", .{i}),
        .notes = notes,
        .levels = .initMany(&.{ .low, .high }),
        .effort = .low,
        .price = if (i == 0) null else .{ .input = 0, .output = 1 },
        .context_window = 128000,
        .context_budget = 0,
        .max_tokens = null,
    };
    var o: O = .{ .model = .{
        .arena = .init(a),
        .versions = @splat(null),
        .form = try @import("model.zig").Form.init(&rows, "model-0", "model-0", .low, .model),
    } };
    defer o.deinit(a);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "model-0", .effort = "low" };
    defer ui.deinit();
    try o.scroll(&ui, 3);
    try t.expect((try o.key(&ui, .{ .codepoint = v.Key.enter }, false)) == .none);
    for (std.enums.values(i18n.Language)) |lang| for ([_]u16{ 120, 60 }) |cols| {
        ui.lang = lang;
        const w = try testScreen(a, cols, o.model.height());
        try o.render(&ui, a, w, ui.palette());
        const header = try screenRow(a, w, 1);
        try t.expect(std.mem.endsWith(u8, header, "model-0 · low"));
        const words = &i18n.of(lang).picker;
        try t.expectEqualStrings(words.replay, std.mem.trim(u8, try screenRow(a, w, 12), " "));
        for ([_]u16{ 2, 11, 14 }) |y| try t.expectEqualStrings("", try screenRow(a, w, y));
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 4), "?"));
        const selected = try screenRow(a, w, 7);
        try t.expect(std.mem.startsWith(u8, selected, kit.glyph.select ++ " model-3"));
        try t.expect(std.mem.find(u8, selected, kit.glyph.ellipsis) != null);
        try t.expect(std.mem.endsWith(u8, selected, "$0/$0.000000001"));
        try t.expectEqual(cols - 2, theme.width(selected));
        try t.expectEqualStrings("  " ++ kit.glyph.effort ++ "  [low]  high", try screenRow(a, w, 8));
        try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 9), "  model-4"));
        try t.expect(std.mem.find(u8, try screenText(a, w), "model-6") == null);
        try t.expect((try o.key(&ui, .{ .codepoint = v.Key.enter }, false)).model);
        for ([_]u16{ 1, 4, 10 }) |h| {
            try o.render(&ui, a, try testScreen(a, cols, h), ui.palette());
            try t.expect((try o.key(&ui, .{ .codepoint = 's' }, false)) == .none);
        }
    };
    try o.scroll(&ui, -3);
    const same = try testScreen(a, 60, o.model.height());
    try o.render(&ui, a, same, ui.palette());
    try t.expectEqualStrings("", try screenRow(a, same, 12));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, same, 4), kit.glyph.select ++ " model-0"));
}

test "effort picker omits the replay row and keeps the running effort on long IDs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id = "model-with-a-long-name-that-does-not-fit-in-the-picker-header";
    const row: @import("../model_choice.zig").Row = .{
        .model = id,
        .levels = .initMany(&.{ .low, .high }),
        .effort = .low,
        .price = null,
        .context_window = 0,
        .context_budget = 0,
        .max_tokens = null,
        .notes = null,
    };
    var o: O = .{ .model = .{
        .arena = .init(a),
        .versions = @splat(null),
        .form = try @import("model.zig").Form.init(&.{row}, id, id, .high, .effort),
    } };
    defer o.deinit(a);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = id, .effort = "low" };
    defer ui.deinit();
    for (std.enums.values(i18n.Language)) |lang| {
        ui.lang = lang;
        const w = try testScreen(a, 60, o.model.height());
        try o.render(&ui, a, w, ui.palette());
        const words = &i18n.of(lang).picker;
        try t.expect(std.mem.find(u8, try screenText(a, w), words.replay) == null);
        try t.expectEqual(8, w.height);
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 1), kit.glyph.ellipsis ++ " · low"));
        try t.expectEqualStrings("  " ++ kit.glyph.effort ++ "  low  [high]", try screenRow(a, w, 3));
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 5), words.cycle));
        o.model.notice = .not_default;
        const narrow = try testScreen(a, 60, o.model.height());
        try o.render(&ui, a, narrow, ui.palette());
        const notice = try screenRow(a, narrow, 5);
        try t.expect(std.mem.find(u8, notice, " s ") != null and std.mem.find(u8, notice, "/model") != null);
        o.model.notice = .none;
    }
}

test "/model and /effort stay usable on a phone and give up prices before the list" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Model = @import("model.zig");
    const Hit = @import("../hit.zig");
    var rows: [8]@import("../model_choice.zig").Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{
        .model = try a.print("model-{d}", .{i}),
        .notes = "a note",
        .levels = .full,
        .effort = .max,
        .price = .{ .input = 0, .output = 0 },
        .context_window = 128000,
        .context_budget = 0,
        .max_tokens = null,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "model-0", .effort = "low" };
    defer ui.deinit();
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    for (std.enums.values(i18n.Language)) |lang| for ([_][2]u16{ .{ 46, 20 }, .{ 40, 16 } }) |size| {
        const cols, const height = size;
        errdefer std.debug.print("{t} {d}x{d}\n", .{ lang, cols, height });
        ui.lang = lang;
        const words = &i18n.of(lang).picker;
        for ([_]Model.Mode{ .model, .effort }) |mode| {
            rows[7].model = "model-7";
            var o: O = .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = try Model.Form.init(&rows, "model-0", "model-6", .ultra, mode) } };
            const h = @min(height, o.model.height());
            var w = try testScreen(a, cols, h);
            try o.model.render(a, w, ui.palette(), i18n.of(lang), null);
            // The chosen level is the last of eight; an ellipsis stands for the first ones.
            const top: u16 = if (mode == .effort) 2 else 9;
            const level = try screenRow(a, w, top + 1);
            try t.expect(std.mem.startsWith(u8, level, "  " ++ kit.glyph.effort ++ "  " ++ kit.glyph.ellipsis));
            try t.expect(std.mem.endsWith(u8, level, "max  [ultra]"));
            const last = try screenRow(a, w, h - 1);
            try t.expect(std.mem.startsWith(u8, last[2..], words.save) and std.mem.endsWith(u8, last, words.cancel));
            if (mode == .model) {
                try t.expect(std.mem.startsWith(u8, try screenRow(a, w, top), kit.glyph.select ++ " model-6"));
                try t.expect(std.mem.endsWith(u8, try screenRow(a, w, top), "$0/$0"));
                // One long ID anywhere in the list takes the room of the prices.
                rows[7].model = "model-7-with-a-long-name";
                w = try testScreen(a, cols, h);
                try o.model.render(a, w, ui.palette(), i18n.of(lang), null);
                try t.expect(std.mem.endsWith(u8, try screenRow(a, w, top), "128k"));
                try t.expect(std.mem.find(u8, try screenText(a, w), "$") == null);
                // Eleven rows hold one model and its levels.
                w = try testScreen(a, cols, 11);
                try o.model.render(a, w, ui.palette(), i18n.of(lang), null);
                try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 4), kit.glyph.select ++ " model-6"));
                try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 5), "[ultra]"));
            }
            // An early level hides the last ones instead.
            o.model.form.effort = .none;
            w = try testScreen(a, cols, h);
            try o.model.render(a, w, ui.palette(), i18n.of(lang), null);
            const first = for (0..h) |y| {
                const line = try screenRow(a, w, @intCast(y));
                if (std.mem.startsWith(u8, line, "  " ++ kit.glyph.effort)) break line;
            } else return error.MissingLevels;
            try t.expect(std.mem.find(u8, first, "[none]") != null and std.mem.endsWith(u8, first, "  " ++ kit.glyph.ellipsis));
            // A notice that needs two rows keeps its key clickable.
            o.model.notice = .not_default;
            w = try testScreen(a, cols, h);
            var hits: Hit.Map = .{ .width = cols, .height = h };
            try o.model.render(a, w, ui.palette(), i18n.of(lang), &hits);
            const notice = try std.mem.concat(a, u8, &.{ try screenRow(a, w, h - 3), " ", std.mem.trim(u8, try screenRow(a, w, h - 2), " ") });
            try t.expect(std.mem.find(u8, notice, "model-0") != null and std.mem.find(u8, notice, "/model") != null);
            try t.expect((try o.key(&ui, enter, false)) == .model);
            // Here the wrap moves the key to the second row.
            o.model.notice = .{ .apply = "HANU_REASONING_EFFORT sets it. Not saved. s to apply." };
            w = try testScreen(a, cols, h);
            hits.len = 0;
            try o.model.render(a, w, ui.palette(), i18n.of(lang), &hits);
            const second = try screenRow(a, w, h - 2);
            const x: u16 = @intCast(std.mem.find(u8, second, "s to apply.").?);
            try t.expectEqualStrings("s", w.readCell(x, h - 2).?.char.grapheme);
            const click = hits.at(.{ .row = h - 2, .col = x, .button = .left, .kind = .press }) orelse return error.MissingKey;
            try t.expectEqual(h - 2, click.row);
            try t.expectEqual(x, click.left);
            try t.expectEqual(x + 1, click.right);
            try t.expect(!(try o.key(&ui, click.key(), false)).model);
            // Without room for the Enter hint nothing can be confirmed.
            for ([_][2]u16{ .{ 24, h }, .{ cols, 7 } }) |small| {
                w = try testScreen(a, small[0], small[1]);
                try o.model.render(a, w, ui.palette(), i18n.of(lang), null);
                try t.expect(std.mem.startsWith(u8, std.mem.trim(u8, try screenRow(a, w, 0), " "), words.small[0..9]));
                try t.expect((try o.key(&ui, enter, false)) == .none);
            }
        }
    };
}

test "a narrow picker keeps the running ID and the restart warning, and shows no scrap of a note" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Model = @import("model.zig");
    var rows: [2]@import("../model_choice.zig").Row = @splat(.{
        .model = "fixture",
        .notes = "Daily work",
        .levels = .full,
        .effort = .minimal,
        .price = .{ .input = 1, .output = 1 },
        .context_window = 64000,
        .context_budget = 0,
        .max_tokens = null,
    });
    rows[1].model = "other";
    rows[1].gateway = "nova";
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "fixture", .effort = "minimal" };
    defer ui.deinit();
    for (std.enums.values(i18n.Language)) |lang| for ([_]Model.Mode{ .model, .effort }) |mode| for (34..61) |cols| {
        errdefer std.debug.print("{t} {t} {d}\n", .{ lang, mode, cols });
        ui.lang = lang;
        const words = &i18n.of(lang).picker;
        var o: O = .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = try Model.Form.init(&rows, "fixture", "other", .minimal, mode) } };
        const h = o.model.height();
        const w = try testScreen(a, @intCast(cols), h);
        try o.render(&ui, a, w, ui.palette());
        if (!o.model.form.visible) {
            try t.expect(cols < 40);
            continue;
        }
        try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 1), "fixture · minimal"));
        if (mode == .effort) continue;
        const warning = std.mem.trim(u8, try screenRow(a, w, h - 4), " ");
        try t.expect(std.mem.eql(u8, warning, words.other_provider) or std.mem.eql(u8, warning, words.restarts));
        try t.expect((try o.key(&ui, .{ .codepoint = v.Key.enter }, false)).model);
        const row = try screenRow(a, w, 4);
        // The whole note, or nine columns with the ellipsis, or none of it.
        if (cols < 58 and std.mem.find(u8, row, "Daily wo") == null) try t.expect(std.mem.find(u8, row, "D") == null);
    };
}

test "a narrow picker takes every notice, and leaves out a note cut below eight columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Model = @import("model.zig");
    var row: @import("../model_choice.zig").Row = .{ .model = "fixture", .notes = "1234567中文测试", .levels = .full, .effort = .low, .price = .{ .input = 0, .output = 0 }, .context_window = 128000, .context_budget = 0, .max_tokens = null };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "fixture", .effort = "low" };
    defer ui.deinit();
    for (std.enums.values(i18n.Language)) |lang| for ([_]Model.Mode{ .model, .effort }) |mode| for (20..61) |cols| {
        errdefer std.debug.print("{t} {t} {d}\n", .{ lang, mode, cols });
        ui.lang = lang;
        var o: O = .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = try Model.Form.init(&.{row}, "fixture", "fixture", .low, mode) } };
        const h = o.model.height();
        const words = &i18n.of(lang).picker;
        inline for (comptime std.meta.fieldNames(i18n.Strings.Picker)) |field| {
            if (@FieldType(i18n.Strings.Picker, field) == []const u8) for ([_]@TypeOf(o.model.notice){ .{ .text = @field(words, field) }, .{ .apply = @field(words, field) } }) |notice| {
                o.model.notice = notice;
                try o.render(&ui, a, try testScreen(a, @intCast(cols), h), ui.palette());
            };
        }
        for (std.enums.values(m.Refusal.Cause)) |cause| {
            o.model.notice = .{ .refused = .{ .cause = cause, .path = "~/.config/hanu/設定 .json" } };
            try o.render(&ui, a, try testScreen(a, @intCast(cols), h), ui.palette());
        }
        o.model.notice = .not_default;
        const w = try testScreen(a, @intCast(cols), h);
        try o.render(&ui, a, w, ui.palette());
        if (!o.model.form.visible) continue;
        const shown = try screenRow(a, w, h - 3);
        try t.expect(std.mem.startsWith(u8, shown, "  ") and shown[2] != ' ');
    };
    row.model = "m0";
    ui.lang = .en;
    for ([_]u16{ 44, 45 }, [_][]const u8{ "", "1234567中" }) |cols, want| {
        var o: O = .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = try Model.Form.init(&.{row}, "m0", "m0", .low, .model) } };
        const w = try testScreen(a, cols, o.model.height());
        try o.render(&ui, a, w, ui.palette());
        const line = try screenRow(a, w, 4);
        errdefer std.debug.print("{d} {s}\n", .{ cols, line });
        try t.expectEqual(want.len != 0, std.mem.find(u8, line, "1234567") != null);
        try t.expect(std.mem.find(u8, line, want) != null);
    }
}

test "from 60 columns the picker keeps the prices or refuses" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Model = @import("model.zig");
    const most = std.math.maxInt(u64);
    var row: @import("../model_choice.zig").Row = .{ .model = "a-model-with-a-name-longer-than-its-column", .notes = null, .levels = .full, .effort = .low, .price = .{ .input = 0, .output = 0 }, .context_window = 0, .context_budget = 0, .max_tokens = null };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = row.model, .effort = "low" };
    defer ui.deinit();
    for ([_]bool{ false, true }) |huge| {
        if (huge) row.price = .{ .input = most, .output = most };
        var o: O = .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = try Model.Form.init(&.{row}, row.model, row.model, .low, .model) } };
        const w = try testScreen(a, 60, o.model.height());
        try o.render(&ui, a, w, ui.palette());
        try t.expectEqual(!huge, o.model.form.visible);
        if (!huge) try t.expect(std.mem.endsWith(u8, try screenRow(a, w, 4), "$0/$0"));
    }
}

const Tabs = struct {
    const Model = @import("model.zig");
    const Choice = @import("../model_choice.zig");
    const Hit = @import("../hit.zig");

    fn row(id: []const u8, effort: m.Effort) Choice.Row {
        return .{ .model = id, .levels = .initMany(&.{ .low, .high }), .effort = effort, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null, .notes = null };
    }
    const rows = [_]Choice.Row{ row("atlas", .low), row("beam", .high), row("nova/one", .low), row("nova/two", .high) };
    const tabs = [_]Choice.Tab{
        .{ .prefix = "", .label = "OpenAI", .rows = rows[0..2] },
        .{ .prefix = "nova/", .label = "nova", .rows = rows[2..], .start = 1 },
        .{ .prefix = "local/", .label = "local", .rows = &.{} },
    };

    fn open(a: A, draft: []const u8) !O {
        var form = try Model.Form.init(&rows, "atlas", draft, .low, .model);
        form.group(&tabs);
        return .{ .model = .{ .arena = .init(a), .versions = @splat(null), .form = form } };
    }

    fn press(o: *O, ui: *View, key: v.Key) !overlays.Action {
        return o.key(ui, key, false);
    }
    const next: v.Key = .{ .codepoint = v.Key.tab };
    const back: v.Key = .{ .codepoint = v.Key.tab, .mods = .{ .shift = true } };
};

test "the picker lists one provider at a time and confirms the full ID" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "atlas", .effort = "low" };
    defer ui.deinit();
    var o = try Tabs.open(a, "atlas");
    defer o.deinit(a);
    const p = &o.model;
    const words = &i18n.of(.en).picker;
    const h = p.height();
    try t.expectEqual(12, h);
    var w = try testScreen(a, 80, h);
    try o.render(&ui, a, w, ui.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 1), "  Switch model   OpenAI   nova   local   Tab switch provider"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 3), "  Model  1/2 "));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 4), kit.glyph.select ++ " atlas"));
    try t.expect(std.mem.find(u8, try screenText(a, w), "one") == null);

    // A provider opens on its own running or default model, here the second.
    p.notice = .{ .text = "old" };
    try t.expect(try Tabs.press(&o, &ui, Tabs.next) == .none);
    try t.expect(p.notice == .none);
    w = try testScreen(a, 80, h);
    try o.render(&ui, a, w, ui.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 3), "  Model  2/2 "));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 4), "  one"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 5), kit.glyph.select ++ " two"));
    try t.expect(std.mem.find(u8, try screenText(a, w), "nova/") == null);
    try t.expectEqualStrings(words.replay, std.mem.trim(u8, try screenRow(a, w, h - 4), " "));
    try t.expectEqual(m.Effort.high, p.form.effort);
    for ([_]u21{ v.Key.enter, 's' }) |cp| {
        const save = (try Tabs.press(&o, &ui, .{ .codepoint = cp })).model;
        try t.expectEqual(cp != 's', save);
        try t.expectEqualStrings("nova/two", (try p.request(a, save)).model.?);
    }
    // The list ends at the provider's own models.
    _ = try Tabs.press(&o, &ui, .{ .codepoint = v.Key.down });
    try t.expectEqualStrings("nova/two", p.form.row().model);
    _ = try Tabs.press(&o, &ui, .{ .codepoint = v.Key.home });
    try t.expectEqualStrings("nova/one", p.form.row().model);

    _ = try Tabs.press(&o, &ui, Tabs.next);
    for (std.enums.values(i18n.Language)) |lang| for ([_]u16{ 80, 60 }) |cols| {
        ui.lang = lang;
        w = try testScreen(a, cols, h);
        try o.render(&ui, a, w, ui.palette());
        const text = i18n.of(lang).picker.unlisted;
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ "  ", text[0], "local/", text[1] }), try screenRow(a, w, 3));
        try t.expect(std.mem.find(u8, try screenRow(a, w, 1), "0/0") == null);
        try t.expect(std.mem.find(u8, try screenText(a, w), i18n.of(lang).picker.required) == null);
    };
    for ([_]u21{ v.Key.enter, 's', 'e', v.Key.left, v.Key.right, v.Key.up, v.Key.end }) |cp| try t.expect(try Tabs.press(&o, &ui, .{ .codepoint = cp }) == .none);
    try t.expect((try Tabs.press(&o, &ui, .{ .codepoint = 'a' })).catalog);
    try t.expectEqualStrings("local/", p.form.prefix());
    try t.expectEqual(h, p.height());

    _ = try Tabs.press(&o, &ui, Tabs.next);
    try t.expectEqualStrings("atlas", p.form.row().model);
    try t.expectEqual(m.Effort.low, p.form.effort);
    _ = try Tabs.press(&o, &ui, Tabs.back);
    try t.expectEqual(2, p.form.shown);
    _ = try Tabs.press(&o, &ui, Tabs.back);
    try t.expectEqualStrings("nova/two", p.form.row().model);

    // A typed ID opens on its own row, not on the provider's default.
    var typed = try Tabs.open(a, "nova/one");
    defer typed.deinit(a);
    try t.expectEqualStrings("nova/one", typed.model.form.row().model);
    try t.expectEqual(1, typed.model.form.shown);
}

test "clicking a provider shows it; a control of the previous list is dead" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var map: Tabs.Hit.Map = .{ .width = 80, .height = 14 };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "atlas", .effort = "low" };
    defer ui.deinit();
    ui.ui.hits = &map;
    defer ui.ui.hits = null;
    var o = try Tabs.open(a, "atlas");
    defer o.deinit(a);
    try o.render(&ui, a, try testScreen(a, 80, 14), ui.palette());
    const at = struct {
        fn at(hits: *const Tabs.Hit.Map, col: u16, line: u16) ?Tabs.Hit.Entry {
            return hits.at(.{ .col = col, .row = line, .button = .left, .kind = .press });
        }
    }.at;
    try t.expect(at(&map, 18, 1) == null); // the shown one
    const beam = at(&map, 4, 6).?;
    const hint = at(&map, 42, 1).?;
    try t.expect(try o.resolve(&ui, hint) and hint.cp == v.Key.tab);
    try t.expect(!try o.resolve(&ui, at(&map, 27, 1).?));
    try t.expectEqualStrings("nova/two", o.model.form.row().model);
    try t.expect(!try o.resolve(&ui, beam) and !try o.resolve(&ui, hint));
    try t.expectEqualStrings("nova/two", o.model.form.row().model);
}

test "60 columns always show the current provider; low windows still list them" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "atlas", .effort = "low" };
    defer ui.deinit();
    var o = try Tabs.open(a, "atlas");
    defer o.deinit(a);
    const names = [_][]const u8{ "gateway.with-a-host-longer-than-the-whole-panel-at-sixty-columns.invalid", "first-provider", "second-provider", "third-provider", "fourth-provider", "fifth" };
    var tabs: [names.len]Tabs.Choice.Tab = undefined;
    for (&tabs, names, 0..) |*tab, name, i| tab.* = .{ .prefix = "", .label = name, .rows = if (i == 0) &Tabs.rows else &.{} };
    o.model.form.tabs = &tabs;
    for ([_][]const u8{
        "  Switch model   gateway.with-a-host-longer-than-… …",
        "  Switch model   … first-provider   second-provider …",
        "  Switch model   … first-provider   second-provider …",
        "  Switch model   … second-provider   third-provider …",
        "  Switch model   … third-provider   fourth-provider …",
        "  Switch model   … fourth-provider   fifth",
    }, 0..) |want, i| {
        const w = try testScreen(a, 60, 16);
        try o.render(&ui, a, w, ui.palette());
        try t.expectEqual(i, o.model.form.shown);
        const names_row = try screenRow(a, w, 1);
        try t.expectEqualStrings(want, names_row[0..@min(want.len, names_row.len)]);
        const cell = w.readCell(@intCast(theme.width(want[0..if (i == 0) 17 else std.mem.find(u8, want, names[i]).?])), 1).?;
        try t.expect(cell.style.bold);
        _ = try Tabs.press(&o, &ui, Tabs.next);
    }
    for ([_]u16{ 11, 12, 13 }) |h| {
        const w = try testScreen(a, 60, h);
        try o.render(&ui, a, w, ui.palette());
        try t.expect(o.model.form.visible);
        try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 1), "  Switch model   gateway"));
        try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 4), kit.glyph.select ++ " "));
    }
}

const ClickCase = struct {
    panel: Kind,
    setup: []const u21 = &.{},
    keys: []const u21,
};

// Use fresh, identical state on each side. Compare the request handed to
// App (including rewind's node), clipboard, task window and resulting screen.
fn exerciseFooter(a: A, case: ClickCase, lang: i18n.Language, index: usize, click: bool) ![]const u8 {
    const t = std.testing;
    const Hit = @import("../hit.zig");
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low", .lang = lang };
    var o = try fixture(a, case.panel);
    for ([_][]const u8{ "first", "second" }) |id| {
        try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try projection.update(&ui, .{ .tool_summary = .{ .id = id, .output = "one\ntwo\n", .bytes = 8, .code = 0, .failed = false, .ms = 1 } });
    }
    switch (o) {
        .tree => |*p| for (1..12) |i| try p.entries.append(a, .{ .id = @fromBackingInt(i), .label = try a.print("node {d}", .{i}) }),
        .context => {
            const bytes = try contextFixture(a);
            o = try contextView(a, bytes, contextFacts(bytes));
        },
        .command, .pager => {
            if (o == .pager) o.pager.source.call.back = .{};
            try viewer(&o).body.replace(a, "one\ntwo\none\ntwo\nthree\nfour\nfive\nsix\nseven\n");
        },
        .progress => {
            ui.status = .working;
            // Elapsed time stays 0 however long the two renders take.
            ui.began = ui.now() + std.time.ms_per_min;
            try ui.todo.update(a, "- [ ] task\n", 0);
            var tasks: [8]rt.TaskView = undefined;
            for (&tasks, 1..) |*task, i| task.* = .{ .id = .{ .epoch = 3, .call = 1, .op = @intCast(i) }, .state = .staged, .timeout_s = 30 };
            try task_view.setTasks(&ui, .{ .rows = &tasks, .total = tasks.len });
        },
        .transcript => for (0..14) |_| try projection.update(&ui, .{ .user = "a line" }),
        else => {},
    }
    const w = try testScreen(a, 200, 10);
    try o.render(&ui, a, w, ui.palette());
    for (case.setup) |cp| _ = try o.key(&ui, .{ .codepoint = cp }, false);
    var hits: Hit = .{};
    // For each list also reach the second item directly and by Down.
    if (case.panel != .progress and case.setup.len == 0 and case.keys[index] == v.Key.enter) {
        if (click) {
            ui.ui.hits = hits.begin(w, 0);
            try o.render(&ui, a, w, ui.palette());
            hits.publish();
            const second = hits.current().entries[1];
            try t.expect(second.cp == 0 and !try o.resolve(&ui, second));
        } else _ = try o.key(&ui, .{ .codepoint = v.Key.down }, false);
    }
    const map = hits.begin(w, 0);
    ui.ui.hits = map;
    try o.render(&ui, a, w, ui.palette());
    ui.ui.hits = null;
    hits.publish();
    var buttons: std.ArrayList(Hit.Entry) = .empty;
    for (map.entries[0..map.len]) |e| if (e.row == w.height - 1) {
        try buttons.append(a, e);
    };
    errdefer std.debug.print("{t} {s}\n", .{ lang, screenRow(a, w, w.height - 1) catch "" });
    try t.expectEqual(case.keys.len, buttons.items.len);
    const cp = case.keys[index];
    var key: v.Key = .{ .codepoint = cp, .mods = .{ .ctrl = cp == 't' or cp == 'p' } };
    if (click) {
        const e = buttons.items[index];
        if (case.setup.len == 0 and cp == v.Key.enter) {
            const row = map.entries[@intFromBool(case.panel != .progress)];
            try t.expectEqual(v.Key.enter, row.cp);
            try t.expectEqual(e.target, row.target);
        }
        var mouse: @import("../decoder.zig").Mouse = .{ .kind = .press, .button = .left, .col = e.right - 1, .row = e.row };
        try t.expect(hits.mouse(mouse, 0) == .consume);
        mouse.kind = .release;
        const button = hits.mouse(mouse, 0).click;
        try t.expect(try o.resolve(&ui, button));
        try t.expectEqualDeep(key, button.key());
        key = button.key();
    }
    const action = try o.key(&ui, key, false);
    try o.render(&ui, a, w, ui.palette());
    return a.print("{s} {d} {d}\n{s}\n{s}", .{ @tagName(action), if (action == .rewind) @backingInt(action.rewind) else 0, ui.task_cursor, ui.pending.items, try screenText(a, w) });
}

test "every painted footer button equals its key, including find, follow and hidden transcript rows" {
    const t = std.testing;
    const k = v.Key;
    const nav = [_]u21{ k.up, k.down, k.page_up, k.page_down, k.home, k.end };
    const edit = &[_]u21{ k.escape, k.enter, k.backspace };
    const cases = [_]ClickCase{
        .{ .panel = .help, .keys = &([_]u21{ 'q', 'y', '/' } ++ nav) },
        .{ .panel = .help, .setup = &.{ '/', 'x' }, .keys = edit },
        .{ .panel = .pager, .setup = &.{ '/', 'o', k.enter }, .keys = &([_]u21{ 'q', 'n', 'N', 'b', 'c', k.escape, 'y', '/' } ++ nav) },
        .{ .panel = .command, .keys = &([_]u21{ 'q', 'b', 'y', '/' } ++ nav) },
        .{ .panel = .tree, .keys = &([_]u21{ 'q', k.enter } ++ nav) },
        .{ .panel = .logs, .keys = &([_]u21{ 'q', k.enter, 'c', '/', 'f' } ++ nav) },
        .{ .panel = .logs, .setup = &.{ '/', 's' }, .keys = edit },
        .{ .panel = .context, .keys = &([_]u21{ 'q', k.enter, 'r', 'i', 'y' } ++ nav) },
        .{ .panel = .context, .setup = &.{'i'}, .keys = &([_]u21{ 'q', k.escape, 'y', '/' } ++ nav) },
        .{ .panel = .progress, .keys = &.{ 'q', k.enter, 'o', k.page_up, k.page_down, k.up, k.down, '1', '2', '3', '4', '5', '6', '7', '8', '9' } },
        .{ .panel = .progress, .setup = &.{'o'}, .keys = &.{ 'q', k.escape, '[', ']' } },
        .{ .panel = .transcript, .keys = &([_]u21{ 'q', 't', 'y', 'p' } ++ nav) },
        .{ .panel = .transcript, .setup = &.{k.home}, .keys = &.{ 'q', k.end, k.end, 't', 'y', 'p', k.up, k.down, k.page_up, k.page_down, k.home } },
    };
    for (std.enums.values(i18n.Language)) |lang| for (cases) |case| for (0..case.keys.len) |i| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        try t.expectEqualStrings(try exerciseFooter(ar.allocator(), case, lang, i, false), try exerciseFooter(ar.allocator(), case, lang, i, true));
    };
}

test "stale row and footer clicks cannot open another log or rewind to another node" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    for ([_][]const u8{ "first", "second" }) |id| {
        try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    }
    for ([_]Kind{ .logs, .tree }) |kind| {
        var o = try fixture(a, kind);
        if (kind == .tree) for (1..3) |i| try o.tree.entries.append(a, .{ .id = @fromBackingInt(i), .label = "same label" });
        const w = try testScreen(a, 100, 10);
        var hits: @import("../hit.zig") = .{};
        const map = hits.begin(w, 0);
        ui.ui.hits = map;
        try o.render(&ui, a, w, ui.palette());
        ui.ui.hits = null;
        // Change the selected identity without republishing the painted targets.
        _ = try o.key(&ui, .{ .codepoint = v.Key.down }, false);
        try t.expectEqual(1, pick(&o).?.selected);
        var checked: usize = 0;
        for (map.entries[0..map.len]) |e| {
            if (e.cp != v.Key.enter and e.cp != 'c') continue;
            try t.expect(!try o.resolve(&ui, e));
            checked += 1;
        }
        try t.expectEqual(@as(usize, if (kind == .tree) 2 else 3), checked);
    }
}

test "a missing call disables b and Backspace and removes the calls button" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    for ([_][]const u8{ "first", "second" }) |id| try projection.update(&ui, .{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    for ([_]Kind{ .pager, .command }) |kind| {
        var o = try fixture(a, kind);
        try t.expectEqual(Action.logs, try o.key(&ui, .{ .codepoint = 'b' }, false));
        o.followCall(&ui, 999);
        for ([_]u21{ 'b', v.Key.backspace }) |cp| try t.expectEqual(Action.none, try o.key(&ui, .{ .codepoint = cp }, false));
        const w = try testScreen(a, 100, 10);
        try o.render(&ui, a, w, ui.palette());
        try t.expect(std.mem.find(u8, try screenRow(a, w, 9), "b calls") == null);
    }
}

test "Chinese Bash viewers localize titles, inline source and copy count" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var engine: rt = undefined;
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| {
        var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low", .lang = lang };
        const words = &i18n.of(lang).viewer;
        const w = try testScreen(a, 60, 10);
        try projection.update(&ui, .{ .tool_call = .{ .call_id = "1", .args = .{ .command = "echo 中文" } } });
        var o = try fixture(a, .logs);
        try o.render(&ui, a, w, ui.palette());
        try t.expect(std.mem.find(u8, try screenRow(a, w, 0), words.calls_title) != null);
        var body: Doc = .{};
        try body.replace(a, "中文");
        o = try pager(a, &engine, lang, null, &body);
        try o.render(&ui, a, w, ui.palette());
        try t.expect(std.mem.find(u8, try screenRow(a, w, 0), words.log_title) != null);
        try t.expect(std.mem.find(u8, try screenRow(a, w, 2), words.inline_output) != null);
        _ = try o.key(&ui, .{ .codepoint = 'y' }, false);
        try t.expectEqualStrings(if (lang == .@"zh-TW") "已複製 2 個字元" else "已复制 2 个字符", ui.feedback.items);
        _ = try o.key(&ui, .{ .codepoint = 'c' }, false);
        try o.render(&ui, a, w, ui.palette());
        try t.expect(std.mem.find(u8, try screenRow(a, w, 0), words.command_title) != null);
    }
}
