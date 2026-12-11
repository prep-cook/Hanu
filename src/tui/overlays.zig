//! Modal, owned snapshots. Only the runtime owner builds tree/context data; key handling
//! and painting never traverse a mutating store. No second renderer or editor shortcuts.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const Doc = @import("render_text.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const O = @This();
const Entry = struct { id: m.NodeId, label: []const u8 };
const Kind = enum { tree, context, pager };
const notice = "Rewinds conversation tree, working/context.jsonl, ShellSnapshot and WS chain ONLY. Workspace files and Git are NOT reverted.";
const pager_limit = 512 * 1024;
kind: Kind,
a: A,
info: Doc = .{},
body: Doc = .{},
entries: std.ArrayList(Entry) = .empty,
top: usize = 0,
selected: usize = 0,
page: usize = 1,

pub fn deinit(o: *O) void {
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
// Open no more than a bounded prefix, always in small chunks. Preserve the SGR/UTF-8
// decoder across chunk boundaries; finish a partial last codepoint safely at the cap.
fn load(o: *O, r: *Io.Reader, size: u64, limit: usize, buf: []u8) !void {
    var left = @min(size, limit);
    while (left != 0) {
        const part = buf[0..@min(buf.len, left)];
        try r.readSliceAll(part);
        try o.body.append(o.a, part);
        left -= part.len;
    }
    try o.body.finish(o.a);
}
pub fn pager(a: A, runtime: *rt, archive: ?[]const u8, inline_doc: *const Doc) !O {
    var o: O = .{ .kind = .pager, .a = a };
    errdefer o.deinit();
    if (archive) |path| {
        const f = try runtime.session.openArchive(path);
        defer f.close(runtime.io);
        const size = try f.length(runtime.io);
        var buf: [8192]u8 = undefined;
        var reader = f.reader(runtime.io, &.{});
        try o.load(&reader.interface, size, pager_limit, &buf);
        const label = try a.print("artifacts/{s} · {d} bytes{s}", .{ Io.Dir.path.basename(path), size, if (size > pager_limit) @as([]const u8, " · truncated to first 512 KiB") else "" });
        defer a.free(label);
        try o.info.replace(a, label);
    } else {
        try o.info.replace(a, "inline output");
        try o.body.text.appendSlice(a, inline_doc.text.items);
        try o.body.runs.appendSlice(a, inline_doc.runs.items);
    }
    return o;
}
fn last(o: *const O) usize {
    return if (o.kind == .tree) o.entries.items.len -| 1 else o.body.rows.items.len -| o.page;
}
pub fn scroll(o: *O, by: i64) void {
    const pos = if (o.kind == .tree) &o.selected else &o.top;
    pos.* = @intCast(std.math.clamp(@as(i64, @intCast(pos.*)) +| by, 0, @as(i64, @intCast(o.last()))));
}
pub const Action = union(enum) { none, close, rewind: m.NodeId };
pub fn key(o: *O, k: v.Key) Action {
    if (k.matches('q', .{}) or k.codepoint == v.Key.escape) return .close;
    switch (k.codepoint) {
        v.Key.up => o.scroll(-1),
        v.Key.down => o.scroll(1),
        v.Key.page_up => o.scroll(-@as(i64, @intCast(o.page))),
        v.Key.page_down => o.scroll(@intCast(o.page)),
        v.Key.home => o.scroll(std.math.minInt(i64)),
        v.Key.end => o.scroll(std.math.maxInt(i64)),
        v.Key.enter => if (o.kind == .tree and o.selected < o.entries.items.len) return .{ .rewind = o.entries.items[o.selected].id },
        else => {},
    }
    return .none;
}
pub fn render(o: *O, frame: A, win: v.Window) !void {
    win.clear();
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    try Doc.label(frame, win, 0, switch (o.kind) {
        .tree => "Rewind · committed boundary tree",
        .context => "Context · working/context.jsonl (read only)",
        .pager => "Bash log pager",
    }, .{ .bold = true });
    try o.info.layout(o.a, win.width);
    const footer = win.height - 1;
    var y: u16 = 1;
    for (o.info.rows.items) |row| {
        if (y >= footer) break;
        o.info.paint(win, y, row, .{ .fg = .{ .index = 3 } });
        y += 1;
    }
    o.page = @max(1, footer -| y);
    if (o.kind == .tree) {
        o.selected = @min(o.selected, o.last());
        o.top = std.math.clamp(o.top, o.selected + 1 -| o.page, o.selected);
        for (o.entries.items[o.top..], o.top..) |row, i| {
            if (y >= footer) break;
            try Doc.label(frame, win, y, try frame.print("{s} {s}", .{ if (i == o.selected) @as([]const u8, ">") else " ", row.label }), .{ .reverse = i == o.selected });
            y += 1;
        }
    } else {
        try o.body.layout(o.a, win.width);
        o.top = @min(o.top, o.last());
        for (o.body.rows.items[o.top..]) |row| {
            if (y >= footer) break;
            o.body.paint(win, y, row, .{});
            y += 1;
        }
    }
    try Doc.label(frame, win, footer, if (o.kind == .tree) "Up/Down · PgUp/PgDn · Enter selects · Esc/q closes" else "PgUp/PgDn · Home/End · wheel · Esc/q closes", .{ .dim = true });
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
    try o.load(&rd, bytes.len, cap, buf[0..smith.valueRangeAtMost(u8, 1, buf.len)]);
    var oracle: Doc = .{};
    try oracle.replace(a, bytes[0..cap]);
    try t.expectEqualStrings(oracle.text.items, o.body.text.items);
    try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items));
    try t.expect(std.mem.findAny(u8, o.body.text.items, "\x07\x1b") == null);
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |i| try o.entries.append(a, .{ .id = @fromBackingInt(i), .label = "entry" });
    const keys = [_]u21{ v.Key.home, v.Key.end, v.Key.page_up, v.Key.page_down, v.Key.up, v.Key.down, v.Key.enter, v.Key.escape, 'q' };
    for (0..20) |_| {
        o.kind = smith.value(Kind);
        try o.body.layout(a, smith.valueRangeAtMost(u8, 1, 40));
        o.page = smith.valueRangeAtMost(u8, 1, 22);
        o.scroll(smith.value(i8));
        const act = o.key(.{ .codepoint = keys[smith.valueRangeAtMost(u8, 0, keys.len - 1)] });
        if (act == .rewind) try t.expect(o.kind == .tree and o.entries.items[o.selected].id == act.rewind);
        if (o.kind == .tree) try t.expect(o.selected < @max(1, o.entries.items.len)) else try t.expect(o.top <= o.last());
        for (o.body.rows.items) |row| try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items[row.start..row.end]));
    }
}

test "rewind picker moves reverse video on real vaxis cells" {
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
    for (0..2) |selected| {
        o.selected = selected;
        try o.render(a, vx.window());
        var found: usize = 0;
        for (0..8) |y| {
            const row: u16 = @intCast(y);
            const cell = vx.window().readCell(2, row).?;
            if (!std.mem.eql(u8, cell.char.grapheme, "r") and !std.mem.eql(u8, cell.char.grapheme, "l")) continue;
            try t.expectEqual(selected == @intFromBool(cell.char.grapheme[0] == 'l'), cell.style.reverse);
            found += 1;
        }
        try t.expectEqual(@as(usize, 2), found);
    }
}
