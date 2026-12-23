//! Rewind and /logs: one selectable row per entry. Only the indicator and
//! the scrollbar move; these panels do not permit text selection.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const Doc = @import("../render_text.zig");
const Selection = @import("../selection.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const command = @import("../command.zig");
const Viewer = @import("text_viewer.zig");
const Find = @import("find.zig");
const ListCursor = @import("../list_cursor.zig");
const Picker = @This();

selected: usize = 0,
list: ListCursor = .{},
selection: Selection = .{},

pub const Tree = struct {
    picker: Picker = .{},
    info: Doc = .{},
    entries: std.ArrayList(struct { id: m.NodeId, label: []const u8 }) = .empty,

    pub fn deinit(t: *Tree, a: A) void {
        t.info.deinit(a);
        for (t.entries.items) |e| a.free(e.label);
        t.entries.deinit(a);
    }

    pub fn init(a: A, r: *rt, lang: m.Language) !Tree {
        const labels = @import("../i18n.zig").of(lang);
        const words = &labels.viewer;
        var o: Tree = .{};
        errdefer o.deinit(a);
        try o.info.replace(a, words.navigation);
        const pos = r.position();
        var cursor: usize = 0;
        while (r.nextBoundary(&cursor)) |batch| {
            const id = batch[batch.len - 1].id;
            var ar = std.heap.ArenaAllocator.init(a);
            defer ar.deinit();
            const tmp = ar.allocator();
            var label: std.Io.Writer.Allocating = .init(tmp);
            const w = &label.writer;
            try w.print("#{d}", .{@backingInt(id)});
            if (batch[0].parent_id) |p| try w.print(" <- #{d}", .{@backingInt(p)}) else try w.print(" {s}", .{words.root});
            const last = batch[batch.len - 1].kind;
            if (last == .model_turn and last.model_turn.status == .interrupted)
                try w.print("  {s}", .{labels.chat.answer_interrupted});
            for (pos.branches) |br| if (br.head == id) try w.print(" [{s}{s}]", .{ if (std.mem.eql(u8, br.name, pos.branch)) @as([]const u8, "*") else "", br.name });
            if (batch[0].kind == .background_result) for (batch) |n| try w.print("  {s}", .{n.kind.background_result.id});
            const text = try summary(tmp, batch);
            if (text.len != 0) try w.print("  {s}", .{text});
            if (id == pos.head) o.picker.selected = o.entries.items.len;
            try o.entries.ensureUnusedCapacity(a, 1);
            o.entries.appendAssumeCapacity(.{ .id = id, .label = try a.dupe(u8, label.written()) });
        }
        return o;
    }
};

/// What a step did: its user message, else its first command or the start of
/// its answer.
fn summary(a: A, batch: []const m.EventNode) ![]const u8 {
    for (batch) |n| if (n.kind == .user_message and n.kind.user_message.shell == null) return line(a, n.kind.user_message.text);
    for (batch) |n| if (n.kind == .model_turn) {
        const turn = n.kind.model_turn;
        if (turn.tool_calls.len != 0) return line(a, try a.print("$ {s}", .{std.mem.trim(u8, turn.tool_calls[0].args.command, blank)}));
        return line(a, turn.assistant_text);
    };
    return "";
}

const blank = " \t\r\n";

/// The first line that says something, one command being one line.
fn line(a: A, text: []const u8) ![]const u8 {
    var rest = std.mem.trim(u8, text, blank);
    if (!std.mem.startsWith(u8, rest, "$ ")) rest = std.mem.sliceTo(rest, '\n');
    return kit.cut(a, try @import("context.zig").preview(a, rest), 120);
}

pub const Bookmark = struct { only: bool = false, query: Find.Query = .{}, top: usize = 0 };
pub const Call = struct { raw: usize = 0, back: ?Bookmark = null };

pub const Logs = struct {
    picker: Picker = .{},
    filter: Find.Prompt = .{},
    only: bool = false,
    matches: ?std.ArrayList(usize) = null,
    remap: ?usize = null,

    pub fn init(selected: usize, origin: ?Bookmark) Logs {
        const saved = origin orelse Bookmark{};
        return .{ .picker = .{ .selected = selected, .list = .{ .top = saved.top } }, .only = saved.only, .filter = .{ .query = saved.query }, .remap = if (origin != null) selected else null };
    }

    pub fn deinit(o: *Logs, a: A) void {
        if (o.matches) |*list| list.deinit(a);
    }

    pub fn count(o: *const Logs, ui: *const View) usize {
        return if (o.matches) |list| list.items.len else ui.calls.items.len;
    }

    pub fn rawIndex(o: *const Logs, visible: usize) usize {
        return if (o.matches) |list| list.items[visible] else visible;
    }

    pub fn call(o: *const Logs, ui: *const View) Call {
        const i = o.picker.selected;
        return .{ .raw = o.remap orelse if (i < o.count(ui)) o.rawIndex(i) else 0, .back = .{ .only = o.only, .query = o.filter.query, .top = o.picker.list.top } };
    }

    fn query(o: *const Logs) *const Find.Query {
        return if (o.filter.input) |*q| q else &o.filter.query;
    }

    pub fn edit(o: *Logs, ui: *View, k: v.Key, pasted: bool) !bool {
        if (o.filter.input != null) {
            _ = o.filter.edit(k, pasted);
        } else {
            if (pasted) return true;
            try o.refresh(ui);
            if (k.matches('f', .{})) o.only = !o.only else if (k.matches('/', .{})) o.filter.input = .{} else return false;
        }
        o.remap = o.call(ui).raw;
        return true;
    }

    // Coalesce pasted characters and background updates. No scanning on a clock
    // tick, no archive access, and a following key need not wait for a paint.
    pub fn refresh(o: *Logs, ui: *View) !void {
        const raw = o.remap orelse return;
        const q = o.query();
        if (o.only or q.line.len != 0) {
            if (o.matches == null) o.matches = .empty;
            const list = &o.matches.?;
            list.clearRetainingCapacity();
            var pos: usize = 0;
            for (0..ui.calls.items.len) |i| {
                const b = ui.callAt(i);
                if (o.only and !b.exceptional()) continue;
                if (q.line.len != 0) {
                    var buf: [32]u8 = undefined;
                    const number = try std.fmt.bufPrint(&buf, "#{d}", .{b.ordinal});
                    if (q.find(number, false) == null and q.find(b.cmd, false) == null and q.find(b.doc.text.items, false) == null) continue;
                }
                if (i <= raw) pos = list.items.len;
                try list.append(ui.a, i);
            }
            o.picker.selected = pos;
        } else {
            if (o.matches) |*list| list.deinit(ui.a);
            o.matches = null;
            o.picker.selected = @min(raw, o.count(ui) -| 1);
        }
        o.remap = null;
        o.picker.selection.clear();
    }
};

pub fn sync(p: *Picker, n: usize) void {
    p.list.fit(n, p.selected, p.selected +| 1);
    p.selection.port.top = p.list.top;
    p.selection.port.total = n;
}

pub fn move(p: *Picker, n: usize, by: i64) void {
    p.selected = @min(ListCursor.move(p.selected, by), n -| 1);
    p.sync(n);
}

pub fn navigate(p: *Picker, n: usize, cp: u21) bool {
    if (ListCursor.delta(cp, p.list.page)) |by| p.move(n, by) else switch (cp) {
        v.Key.home, v.Key.end => {
            p.selected = if (cp == v.Key.home) 0 else n -| 1;
            p.sync(n);
        },
        else => return false,
    }
    return true;
}

pub fn selectionRow(_: *const Picker, _: usize) ?Selection.Row {
    return null;
}

pub fn mouse(p: *Picker, ui: *View, event: @import("../decoder.zig").Mouse) bool {
    switch (p.selection.mouse(p, event, std.Io.Clock.awake.now(ui.io).toMilliseconds(), false)) {
        .none => return false,
        .scroll => {
            p.list.top = p.selection.port.top;
            p.selected = std.math.clamp(p.selected, p.list.top, p.list.top + p.list.page - 1);
        },
        .paint, .copy => {},
    }
    return true;
}

pub fn render(data: anytype, ui: *View, frame: A, win: v.Window, pal: *const theme.Palette) !void {
    const logs = @TypeOf(data) == *Logs;
    const p = &data.picker;
    defer theme.wrapLinks(win);
    if (logs) try data.refresh(ui);
    const n = if (logs) data.count(ui) else data.entries.items.len;
    p.selected = @min(p.selected, n -| 1);
    const words = &@import("../i18n.zig").of(ui.lang).viewer;
    const title = if (logs) words.calls_title else words.rewind_title;
    if (!Viewer.begin(&p.selection, win, pal, title, try frame.print("{d}/{d}", .{ @min(p.selected + 1, n), n }))) return;
    const margin = kit.marginAt(win.width);
    // Measure without a scrollbar first: reclaiming one column may free a whole row.
    var cols = win.width - 2 * margin;
    while (true) {
        if (!logs and data.info.text.items.len != 0) try data.info.layout(ui.a, cols);
        p.list.page = @max(1, win.height -| 3 -| if (logs) 0 else data.info.rows.items.len);
        if (margin != 0 or cols != win.width or cols < 4 or n <= p.list.page) break;
        cols -= 1;
    }
    p.sync(n);
    var port = Viewer.viewport(win, p.list.page, n, 0);
    port.top = p.list.top;
    const footer = port.y + port.height;
    const rows = theme.strip(win, 0, port.cols());
    var y: u16 = @min(2, port.y);
    if (!logs) for (data.info.rows.items) |row| {
        if (win.height <= 4 or y >= port.y) break;
        data.info.paint(pal, theme.strip(rows, margin, rows.width -| margin), y, row, .{ .fg = pal.subtle }, ui.links());
        y += 1;
    };
    var log_cols: LogColumns = .{};
    if (logs) for (0..n) |i| try fitLog(ui, frame, &log_cols, data.rawIndex(i));
    for (port.top..n) |i| {
        if (y >= footer) break;
        const active = i == p.selected;
        const bg = kit.listRow(pal, rows, y, active, .default);
        const row = theme.strip(rows, kit.item_x, rows.width);
        const style: v.Style = .{ .fg = if (active) pal.text else pal.subtle, .bg = bg };
        if (logs) try logRow(ui, frame, row, y, data.rawIndex(i), style, log_cols) else try Doc.label(frame, pal, row, y, data.entries.items[i].label, style, ui.links());
        if (!logs or data.filter.input == null) if (ui.ui.hits) |hits| {
            const id = if (logs) ui.callAt(data.rawIndex(i)).serial else @backingInt(data.entries.items[i].id);
            hits.item(rows, y, active, .{ .id = id });
        };
        y += 1;
    }
    p.selection.place(port);
    p.selection.paint(pal, win, p);
    if (footer == win.height) return;
    if (logs and data.filter.input != null) {
        var f = kit.Footer.init(pal, win, footer, ui.ui.hits, v.Key.escape, words.cancel);
        try Viewer.prompt(frame, &f, words, data.query().line.text(), words.apply);
        f.add(null, words.retained);
        return;
    }
    var f = kit.Footer.init(pal, win, footer, ui.ui.hits, 'q', words.close);
    if (ui.feedback.items.len != 0) return Viewer.message(frame, &f, ui.feedback.items);
    if (n != 0) {
        f.target = .{ .id = if (logs) ui.callAt(data.rawIndex(p.selected)).serial else @backingInt(data.entries.items[p.selected].id) };
        f.key(v.Key.enter, if (logs) words.log else words.select);
        if (logs) f.key('c', words.command);
    }
    if (logs) {
        f.key('/', words.filter);
        const q = try Doc.single(frame, data.query().line.text());
        if (q.len != 0) f.add(null, try kit.cut(frame, try frame.print("/{s}", .{q}), @min(24, win.width / 4)));
        f.key('f', if (data.only) words.all else words.issues);
        f.add(null, words.retained);
    }
    f.navigation();
}

/// The /logs fact columns: duration, size and line count each right-aligned,
/// then the log notes left-aligned, so every column's values share an edge.
pub const LogColumns = struct {
    widths: [4]u16 = @splat(0),
    const gap = 2;

    pub fn fit(c: *LogColumns, facts: [4][]const u8) void {
        for (&c.widths, facts) |*n, fact| n.* = @max(n.*, theme.width(fact));
    }

    /// The columns' width with the gaps between them.
    fn width(c: LogColumns) u16 {
        const notes = c.widths[3];
        return c.widths[0] + c.widths[1] + c.widths[2] + 2 * gap + if (notes == 0) 0 else gap + notes;
    }
};

/// Widen `cols` to fit call `i`'s facts.
pub fn fitLog(s: *View, a: A, cols: *LogColumns, i: usize) !void {
    if (try s.callAt(i).facts(a, s.now(), s.words())) |facts| cols.fit(facts);
}

/// One /logs row: number, state and command, then the facts in `cols`.
pub fn logRow(s: *View, a: A, w: v.Window, y: u16, i: usize, style: v.Style, cols: LogColumns) !void {
    const b = s.callAt(i);
    const pal = s.palette();
    const badge = try b.badge(a, s.words());
    const number = try a.print("#{d} ", .{i + 1});
    const marker: []const u8 = if (b.log_incomplete) "!" else "";
    var x: u16 = if (w.width >= number.len + badge.len + marker.len) pal.write(w, y, 0, number, style) else 0;
    x = pal.write(w, y, x, marker, .{ .fg = pal.@"error", .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, badge, .{ .fg = b.accent(pal), .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, " $", style);
    const st: v.Style = .{ .fg = if (b.log_incomplete) pal.@"error" else pal.subtle, .bg = style.bg };
    const available = w.width -| x -| 8;
    var right = w.width;
    if (try b.facts(a, s.now(), s.words())) |facts| {
        var c = cols;
        c.fit(facts);
        if (c.width() <= available) {
            var edge = w.width;
            if (c.widths[3] != 0) {
                _ = pal.write(w, y, edge - c.widths[3], facts[3], st);
                edge -= c.widths[3] + LogColumns.gap;
            }
            var k: usize = 3;
            while (k > 0) {
                k -= 1;
                _ = pal.write(w, y, edge - theme.width(facts[k]), facts[k], st);
                edge -|= c.widths[k] + LogColumns.gap;
            }
            right = w.width - c.width() - 2;
        } else if (kit.flushRight(pal, w, y, b.shortFacts(available), st, 0)) |at| right = at - 2;
    }
    try Doc.label(a, pal, theme.strip(w, x, right -| x), y, try command.literal(a, b.cmd), style, s.links());
}

test "a rewind row without a user message shows its first command or answer, cut between characters" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{.{ .call_id = "c", .args = .{ .command = "zig build test\n--summary all" } }};
    const root: m.NodeId = .root;
    try t.expectEqualStrings("$ zig build test --summary all", try summary(a, &.{.{ .id = root, .parent_id = null, .kind = .{ .model_turn = .{ .assistant_text = "Run it.", .tool_calls = &calls } } }}));
    try t.expectEqualStrings("The fix is in.", try summary(a, &.{.{ .id = root, .parent_id = null, .kind = .{ .model_turn = .{ .assistant_text = "The fix is in.\nDetails" } } }}));
    try t.expectEqualStrings("Hello", try summary(a, &.{.{ .id = root, .parent_id = null, .kind = .{ .model_turn = .{ .assistant_text = "\r\nHello\r\nmore" } } }}));
    const indented = [_]m.Call{.{ .call_id = "c", .args = .{ .command = "\n" ++ "                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        " ++ "ls" } }};
    try t.expectEqualStrings("$ ls", try summary(a, &.{.{ .id = root, .parent_id = null, .kind = .{ .model_turn = .{ .tool_calls = &indented } } }}));
    var text: std.ArrayList(u8) = .empty;
    try text.append(a, 'a');
    for (0..80) |_| try text.appendSlice(a, "界");
    const long = try summary(a, &.{.{ .id = root, .parent_id = null, .kind = .{ .user_message = .{ .text = text.items } } }});
    try t.expect(std.unicode.utf8ValidateSlice(long) and theme.width(long) <= 120 and std.mem.endsWith(u8, long, kit.glyph.ellipsis));
}
