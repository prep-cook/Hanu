//! Only the runtime owner builds tree/context snapshots; key handling
//! and painting never traverse a mutating store. No second renderer or editor shortcuts.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const Doc = @import("render_text.zig");
const View = @import("view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const O = @This();
const Entry = struct { id: m.NodeId, label: []const u8 };
const Kind = enum { tree, context, logs, pager };
const notice = "Rewinds conversation tree, working/context.jsonl, ShellSnapshot and WS chain ONLY. Workspace files and Git are NOT reverted.";
const pager_limit = 512 * 1024;
const Archive = struct { file: Io.File, io: Io, name: []const u8, size: u64, offset: u64 = 0 };
kind: Kind,
a: A,
info: Doc = .{},
body: Doc = .{},
archive: ?Archive = null,
entries: std.ArrayList(Entry) = .empty,
// App holds the view mutex for all modal input and painting. Keep ordinals,
// never pointers into the growing transcript or copies of unselected logs.
log_view: ?*const View = null,
from_logs: bool = false,
top: usize = 0,
selected: usize = 0,
page: usize = 1,

pub fn deinit(o: *O) void {
    if (o.archive) |arc| {
        arc.file.close(arc.io);
        o.a.free(arc.name);
    }
    for (o.entries.items) |e| o.a.free(e.label);
    o.entries.deinit(o.a);
    o.body.deinit(o.a);
    o.info.deinit(o.a);
}
pub fn tree(a: A, r: *rt) !O {
    var o: O = .{ .kind = .tree, .a = a };
    errdefer o.deinit();
    try o.info.replace(a, notice);
    var start: usize = 0;
    for (r.session.ends.items) |id| {
        var ar = std.heap.ArenaAllocator.init(a);
        defer ar.deinit();
        const tmp = ar.allocator();
        const batch = r.session.tree().nodes[start .. @backingInt(id) + 1];
        start = @backingInt(id) + 1;
        if (!r.session.boundary(id)) continue;
        var label: std.Io.Writer.Allocating = .init(tmp);
        const w = &label.writer;
        try w.print("#{d}", .{@backingInt(id)});
        if (batch[0].parent_id) |p| try w.print(" <- #{d}", .{@backingInt(p)}) else try w.writeAll(" root");
        for (r.session.meta.branches) |br| if (br.head == id) try w.print(" [{s}{s}]", .{ if (std.mem.eql(u8, br.name, r.session.meta.branch)) @as([]const u8, "*") else "", br.name });
        for (batch) |n| if (n.kind == .user_message) {
            const text = std.mem.sliceTo(n.kind.user_message.text, '\n');
            try w.print("  {s}", .{text[0..@min(120, text.len)]});
            break;
        };
        if (id == r.session.meta.head) o.selected = o.entries.items.len;
        try o.entries.ensureUnusedCapacity(a, 1);
        o.entries.appendAssumeCapacity(.{ .id = id, .label = try a.dupe(u8, label.written()) });
    }
    return o;
}
pub fn context(a: A, r: *rt) !O {
    var o: O = .{ .kind = .context, .a = a };
    errdefer o.deinit();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const snap = try r.session.snapshot(tmp); // committed head, NOT the live Bash edit draft
    var refs = std.AutoHashMap([32]u8, void).init(tmp);
    var lines = std.mem.tokenizeScalar(u8, snap.bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        const row = try std.json.parseFromSliceLeaky(m.context.Row, tmp, line, .{});
        for (row.refs()) |ref| try refs.put((try m.BlobHash.parse(ref)).digest, {});
    }
    try o.info.replace(a, try tmp.print("head #{d} · {d} rows · {d} bytes / 8 MiB · {d} opaque blobs · {d} context edits\ncwd {s} · env_delta {d}", .{ @backingInt(r.session.meta.head), count, snap.bytes.len, refs.count(), r.session.meta.context_edits, snap.shell.cwd, snap.shell.env_delta.len }));
    try o.body.replace(a, snap.bytes);
    return o;
}
// Reuse one bounded window and keep the decoder alive across chunk boundaries.
fn load(o: *O, r: *Io.Reader, size: u64, offset: u64, buf: []u8) !void {
    o.body.reset();
    var left: usize = @min(size - offset, pager_limit);
    try o.body.text.ensureTotalCapacityPrecise(o.a, left);
    var leading = offset != 0;
    while (left != 0) {
        const part = buf[0..@min(buf.len, left)];
        try r.readSliceAll(part);
        var start: usize = 0;
        if (leading) {
            while (start < part.len and part[start] & 0xc0 == 0x80) start += 1;
            leading = start == part.len;
        }
        try o.body.append(o.a, part[start..]);
        left -= part.len;
    }
    try o.body.finish(o.a);
}
fn window(o: *O, offset: u64) !void {
    const arc = &o.archive.?;
    var reader = arc.file.reader(arc.io, &.{});
    try reader.seekTo(offset);
    var buf: [8192]u8 = undefined;
    try o.load(&reader.interface, arc.size, offset, &buf);
    arc.offset = offset;
    const label = if (arc.size > pager_limit)
        try o.a.print("bytes {d}..{d} of {d} · 512 KiB window · artifacts/{s}", .{ offset, offset + pager_limit, arc.size, arc.name })
    else
        try o.a.print("artifacts/{s} · {d} bytes", .{ arc.name, arc.size });
    defer o.a.free(label);
    try o.info.replace(o.a, label);
}
pub fn pager(a: A, runtime: *rt, archive: ?[]const u8, inline_doc: *const Doc) !O {
    var o: O = .{ .kind = .pager, .a = a };
    errdefer o.deinit();
    if (archive) |path| {
        o.archive = blk: {
            const file = try runtime.session.openArchive(path);
            errdefer file.close(runtime.io);
            break :blk .{ .file = file, .io = runtime.io, .size = try file.length(runtime.io), .name = try a.dupe(u8, Io.Dir.path.basename(path)) };
        };
        try o.window(0);
    } else {
        try o.info.replace(a, "inline output");
        try o.body.text.appendSlice(a, inline_doc.text.items);
        try o.body.runs.appendSlice(a, inline_doc.runs.items);
    }
    return o;
}
fn picker(o: *const O) bool {
    return o.kind == .tree or o.kind == .logs;
}
fn entryCount(o: *const O) usize {
    if (o.kind == .tree) return o.entries.items.len;
    return if (o.log_view) |ui| ui.calls.items.len else 0;
}
fn backToLogs(o: *const O) bool {
    return o.kind == .pager and (o.from_logs or o.entryCount() > 1);
}
fn last(o: *const O) usize {
    if (o.picker()) return o.entryCount() -| 1;
    const trailing = o.kind == .pager and std.mem.endsWith(u8, o.body.text.items, "\n");
    return o.body.rows.items.len -| @intFromBool(trailing) -| o.page;
}
pub fn scroll(o: *O, by: i64) void {
    const pos = if (o.picker()) &o.selected else &o.top;
    pos.* = @intCast(std.math.clamp(@as(i64, @intCast(pos.*)) +| by, 0, @as(i64, @intCast(o.last()))));
}
pub const Action = union(enum) { none, close, logs, pager, rewind: m.NodeId };
pub fn key(o: *O, k: v.Key) !Action {
    if (k.matches('q', .{}) or k.codepoint == v.Key.escape) return .close;
    if (o.backToLogs() and (k.matches('b', .{}) or k.matches(v.Key.backspace, .{}))) return .logs;
    switch (k.codepoint) {
        v.Key.up => o.scroll(-1),
        v.Key.down => o.scroll(1),
        v.Key.page_up => o.scroll(-@as(i64, @intCast(o.page))),
        v.Key.page_down => o.scroll(@intCast(o.page)),
        v.Key.home, v.Key.end => {
            const end = k.codepoint == v.Key.end;
            if (o.archive) |arc| {
                const offset = if (end) arc.size -| pager_limit else 0;
                if (arc.offset != offset) try o.window(offset);
                if (o.body.rows.items.len == 0) {
                    // Clamp against the new header height and wrapped rows on the next paint.
                    o.top = if (end) std.math.maxInt(i64) else 0;
                    return .none;
                }
            }
            o.scroll(if (end) std.math.maxInt(i64) else std.math.minInt(i64));
        },
        v.Key.enter => if (o.picker() and o.selected < o.entryCount()) {
            if (o.kind == .logs) return .pager;
            return .{ .rewind = o.entries.items[o.selected].id };
        },
        else => {},
    }
    return .none;
}
pub fn render(o: *O, frame: A, win: v.Window, pal: *const theme.Palette) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    if (o.picker()) o.selected = @min(o.selected, o.last());
    const title: []const u8 = switch (o.kind) {
        .tree => "Rewind · committed boundary tree",
        .context => "Context · working/context.jsonl (read only)",
        .logs => "Bash calls · logs",
        .pager => "Bash log pager",
    };
    const badge = switch (o.kind) {
        .tree, .logs => try frame.print(" {d}/{d} ", .{ @min(o.selected + 1, o.entryCount()), o.entryCount() }),
        .context => " snapshot ",
        .pager => if (o.archive == null) " inline " else " archive ",
    };
    pal.bar(win, 0, pal.overlay);
    const end = pal.write(win, 0, 1, title, .{ .fg = pal.iris, .bg = pal.overlay, .bold = true });
    if (win.width -| end > badge.len + 1) _ = pal.write(win, 0, win.width - 1 - @as(u16, @intCast(badge.len)), badge, .{ .fg = pal.foam, .bg = pal.surface });
    pal.rule(win, 1, pal.highlight_med);
    if (o.info.text.items.len != 0) try o.info.layout(o.a, win.width);
    const footer = win.height - 1;
    var y: u16 = 2;
    for (o.info.rows.items) |row| {
        if (y >= footer) break;
        o.info.paint(pal, win, y, row, .{ .fg = pal.subtle });
        y += 1;
    }
    o.page = @max(1, footer -| y);
    if (o.picker()) {
        o.top = std.math.clamp(o.top, o.selected + 1 -| o.page, o.selected);
        for (o.top..o.entryCount()) |i| {
            if (y >= footer) break;
            const active = i == o.selected;
            if (active) {
                pal.bar(win, y, pal.overlay);
                _ = pal.write(win, y, 0, "▸", .{ .fg = pal.foam, .bg = pal.overlay });
            }
            const row = theme.strip(win, 2, win.width);
            const style: v.Style = .{ .fg = if (active) pal.text else pal.subtle, .bg = if (active) pal.overlay else .default };
            if (o.kind == .logs) {
                try o.log_view.?.logRow(frame, row, y, i, style);
            } else try Doc.label(frame, pal, row, y, o.entries.items[i].label, style);
            y += 1;
        }
    } else {
        try o.body.layout(o.a, win.width);
        o.top = @min(o.top, o.last());
        for (o.body.rows.items[o.top..]) |row| {
            if (y >= footer) break;
            o.body.paint(pal, win, y, row, .{});
            y += 1;
        }
    }
    const hint = if (o.picker())
        " ↑/↓ · PgUp/PgDn · Enter selects · Esc/q closes"
    else if (o.backToLogs())
        " b calls · PgUp/PgDn · Home/End · wheel · Esc/q closes"
    else
        " PgUp/PgDn · Home/End · wheel · Esc/q closes";
    try Doc.label(frame, pal, win, footer, hint, .{ .fg = pal.subtle });
}

test "fuzz overlay navigation, resize and bounded chunked pager" {
    try std.testing.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, smith: *std.testing.Smith) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var o: O = .{ .kind = .pager, .a = a };
    var rand: [192]u8 = undefined;
    smith.bytes(&rand);
    const bytes = try std.mem.concat(a, u8, &.{ "界\x1b[31mred\x1b]2;blocked\x07\n", &rand, "\x1b\\\n尾" });
    var buf: [20]u8 = undefined;
    var rd = Io.Reader.fixed(bytes);
    const cap = smith.valueRangeAtMost(u16, 0, @intCast(bytes.len));
    try o.load(&rd, cap, 0, buf[0..smith.valueRangeAtMost(u8, 1, buf.len)]);
    var oracle: Doc = .{};
    try oracle.replace(a, bytes[0..cap]);
    try t.expectEqualStrings(oracle.text.items, o.body.text.items);
    try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items));
    try t.expect(std.mem.findAny(u8, o.body.text.items, "\x07\x1b") == null);
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |i| try o.entries.append(a, .{ .id = @fromBackingInt(i), .label = "entry" });
    const keys = [_]u21{ v.Key.home, v.Key.end, v.Key.page_up, v.Key.page_down, v.Key.up, v.Key.down, v.Key.enter, v.Key.backspace, v.Key.escape, 'b', 'q' };
    for (0..20) |_| {
        o.kind = smith.value(Kind);
        try o.body.layout(a, smith.valueRangeAtMost(u8, 1, 40));
        o.page = smith.valueRangeAtMost(u8, 1, 22);
        o.scroll(smith.value(i8));
        const act = try o.key(.{ .codepoint = keys[smith.valueRangeAtMost(u8, 0, keys.len - 1)] });
        if (act == .rewind) try t.expect(o.kind == .tree and o.entries.items[o.selected].id == act.rewind);
        if (o.picker()) try t.expect(o.selected < @max(1, o.entryCount())) else try t.expect(o.top <= o.last());
        for (o.body.rows.items) |row| try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items[row.start..row.end]));
    }
}

test "rewind picker moves the foam selector and overlay highlight on real vaxis cells" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o: O = .{ .a = a, .kind = .tree };
    try o.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    const pal = theme.palette(.main);
    for (0..2) |selected| {
        o.selected = selected;
        try o.render(a, vx.window(), pal);
        var found: usize = 0;
        for (0..8) |y| {
            const row: u16 = @intCast(y);
            const cell = vx.window().readCell(2, row).?;
            if (!std.mem.eql(u8, cell.char.grapheme, "r") and !std.mem.eql(u8, cell.char.grapheme, "l")) continue;
            const active = selected == @intFromBool(cell.char.grapheme[0] == 'l');
            try t.expect(!cell.style.reverse);
            try t.expectEqual(active, v.Color.eql(cell.style.bg, pal.overlay));
            const indicator = vx.window().readCell(0, row).?;
            try t.expectEqual(active, std.mem.eql(u8, indicator.char.grapheme, "▸"));
            if (active) try t.expectEqual(pal.foam, indicator.style.fg);
            found += 1;
        }
        try t.expectEqual(@as(usize, 2), found);
    }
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
    const labels = [_][]const u8{ "OK", "exit=7", "TIMEOUT", "CANCELLED", "NO_EXIT", "RUN", "QUEUED" };
    for (labels, 0..) |id, i| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "  printf \x1b[31mtest\nsecret" } } });
        if (i < 5) try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "first\nlast\n",
            .code = if (i == 0) 0 else if (i == 4) null else 7,
            .failed = i != 0,
            .timed_out = i == 2,
            .cancelled = i == 3,
            .bytes = 2048,
            .ms = 9,
            .archive = if (i == 0) "out.log" else null,
        } });
    }
    var o: O = .{ .a = a, .kind = .logs, .log_view = &ui, .selected = 6 };
    const pal = ui.palette();
    const w = vx.window();
    try o.render(a, w, pal);
    try ui.update(.{ .tool_started = "RUN" });
    try o.render(a, w, pal);
    for (labels, 0..) |state, i| {
        const y: u16 = @intCast(i + 2);
        var text: std.ArrayList(u8) = .empty;
        for (0..w.width) |x| try text.appendSlice(a, w.readCell(@intCast(x), y).?.char.grapheme);
        const label = try a.print("#{d} {s} $printf test…", .{ i + 1, state });
        try t.expect(std.mem.find(u8, text.items, label) != null);
        if (i == 0) try t.expect(std.mem.endsWith(u8, text.items, "9ms · 2.0 KiB · 2L [log]"));
        try t.expectEqual(i == 6, v.Color.eql(w.readCell(2, y).?.style.bg, pal.overlay));
    }
    try t.expectEqualStrings("▸", w.readCell(0, 8).?.char.grapheme);
    o.page = 3;
    for ([_]u21{ v.Key.up, v.Key.page_up, v.Key.home, v.Key.down, v.Key.page_down, v.Key.end }, [_]usize{ 5, 2, 0, 1, 4, 6 }) |k, i| {
        try t.expect(try o.key(.{ .codepoint = k }) == .none);
        try t.expectEqual(i, o.selected);
    }
    try t.expect(try o.key(.{ .codepoint = v.Key.enter }) == .pager);
    o.kind = .pager;
    try o.render(a, w, pal);
    try t.expectEqualStrings("b", w.readCell(1, 9).?.char.grapheme);
    try t.expect(try o.key(.{ .codepoint = v.Key.backspace }) == .logs);
}

test "pager End and Home seek a single validated 512 KiB window across a UTF-8 boundary" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try rt.init(a, t.io, tmp.dir, &env, "/", .{ .link = .{ .url = "http://fixture.invalid", .key = "" }, .session_id = "test", .model = "m" }, false, .{});
    defer engine.deinit();
    try tmp.dir.createDirPath(t.io, "artifacts");
    const path = "artifacts/1-" ++ @as([64]u8, @splat('a')) ++ ".log";
    const size = 3 * pager_limit;
    const marker = "UNIQUE-FINAL-LINE\n";
    {
        const f = try tmp.dir.createFile(t.io, path, .{});
        defer f.close(t.io);
        var chunk: [4096]u8 = @splat('x');
        for (0..64) |i| chunk[i * 64 + 63] = '\n';
        for (0..size / chunk.len) |i| try f.writePositionalAll(t.io, &chunk, i * chunk.len);
        try f.writePositionalAll(t.io, "HEAD\n", 0);
        try f.writePositionalAll(t.io, "界TAIL\n", size - pager_limit - 1);
        try f.writePositionalAll(t.io, "\n" ++ marker, size - marker.len - 1);
    }
    var o = try pager(a, &engine, path, &.{});
    defer o.deinit();
    try tmp.dir.deleteFile(t.io, path); // navigation must not reopen an untrusted path
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 12, .cols = 90, .x_pixel = 0, .y_pixel = 0 });
    for ([_]?u21{ null, v.Key.end, v.Key.home }) |keycode| {
        if (keycode) |k| _ = try o.key(.{ .codepoint = k });
        try o.render(ar.allocator(), vx.window(), theme.palette(.main));
        const text = o.body.text.items;
        if (keycode == v.Key.end) {
            try t.expect(std.mem.startsWith(u8, o.info.text.items, "bytes 1048576..1572864"));
            try t.expectEqual(@as(usize, pager_limit - 2), text.len);
            try t.expect(std.mem.startsWith(u8, text, "TAIL\n"));
            try t.expect(o.top > 0 and o.top == o.last());
            const bottom = o.body.rows.items[o.top + o.page - 1];
            try t.expectEqualStrings(marker, text[bottom.start..]);
        } else {
            try t.expect(std.mem.startsWith(u8, o.info.text.items, "bytes 0..524288"));
            try t.expectEqual(@as(usize, pager_limit), text.len);
            try t.expect(o.top == 0 and std.mem.startsWith(u8, text, "HEAD\n"));
            try t.expect(std.mem.find(u8, text, marker) == null);
        }
    }
}

test "pager repaints blank cells, raw text and SGR resets in the active palette" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o: O = .{ .a = a, .kind = .pager };
    try o.info.replace(a, "inline output");
    try o.body.replace(a, "a\x1b[31mb\x1b[0mc");
    const win = vx.window();
    for ([_]theme.Name{ .main, .moon, .dawn }) |name| {
        const pal = theme.palette(name);
        try o.render(a, win, pal);
        try t.expectEqual(pal.overlay, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 1).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(1, 3).?.style.bg);
        try t.expectEqual(1, win.readCell(1, 3).?.style.fg.index);
        for ([_]u16{ 0, 2, 49 }) |x| {
            try t.expectEqual(pal.text, win.readCell(x, 3).?.style.fg);
            try t.expectEqual(v.Color.default, win.readCell(x, 3).?.style.bg);
        }
    }
}
