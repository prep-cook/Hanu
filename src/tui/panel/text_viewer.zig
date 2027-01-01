//! Searchable, selectable text. The owner lends its archive for navigation
//! and its help marks for reflow; only body bytes are copied or searched.
const std = @import("std");
const v = @import("vaxis");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const Doc = @import("../render_text.zig");
const Selection = @import("../selection.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Archive = @import("pager.zig");
const Find = @import("find.zig");
const cells = @import("../cells.zig");
const Help = @import("help.zig");
const ListCursor = @import("../list_cursor.zig");
const TextViewer = @This();

info: Doc = .{},
body: Doc = .{},
/// Requested view for a Markdown file. Keep the last painted rows until reflow.
markdown: ?bool = null,
find: Find = .{},
height: u16 = 0,
selection: Selection = .{},
top: usize = 0,
page: usize = 1,

pub fn deinit(o: *TextViewer, a: A) void {
    o.body.deinit(a);
    o.info.deinit(a);
}

// Pin metadata when it fits. In a short window scroll it with the text
// without adding host labels to the searchable/copyable body.
pub fn scrollHeader(o: *const TextViewer) usize {
    const n = o.info.rows.items.len;
    return if (o.height > 4 and n >= o.height - 3) n else 0;
}

pub fn totalRows(o: *const TextViewer) usize {
    const trailing = std.mem.endsWith(u8, o.body.text.items, "\n");
    return o.scrollHeader() + o.body.rows.items.len -| @intFromBool(trailing);
}

pub fn last(o: *const TextViewer) usize {
    return o.totalRows() -| o.page;
}

pub fn layout(o: *TextViewer, a: A, width: u16) !void {
    if (o.info.text.items.len != 0) try o.info.layout(a, width);
    o.page = @max(1, o.height -| 3 -| (o.info.rows.items.len - o.scrollHeader()));
    try o.body.layout(a, width);
}

pub fn rowAt(doc: *const Doc, pos: usize) usize {
    const rows = doc.rows.items;
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid].start <= pos) lo = mid + 1 else hi = mid;
    }
    const last_row = lo -| 1;
    if (doc.mode != .markdown or rows.len == 0 or pos >= doc.text.items.len) return last_row;
    // Wrapped table cells share a line offset but not their source bytes.
    var i = last_row;
    while (i > 0 and rows[i - 1].start == rows[last_row].start) i -= 1;
    if (i != last_row) for (rows[i..lo], i..) |row, index| {
        for (doc.parts.items[row.first..][0..row.count]) |part| {
            if (part.kind == .content and cells.offset(part.text, doc.text.items[pos..]) != null) return index;
        }
    };
    return i;
}

pub fn firstByte(o: *const TextViewer) usize {
    const row = o.top -| o.scrollHeader();
    const rows = o.body.rows.items;
    if (row >= rows.len) return 0;
    const at = rows[row];
    if (row > 0 and rows[row - 1].start == at.start) {
        for (o.body.parts.items[at.first..][0..at.count]) |part| {
            if (part.kind == .content) return cells.offset(o.body.text.items, part.text) orelse at.start;
        }
    }
    return at.start;
}

pub fn scroll(o: *TextViewer, a: A, archive: ?*Archive, by: i64) !void {
    o.find.moved();
    if (archive) |arc| {
        const down = by > 0 and o.top == o.last() and arc.end < arc.size;
        const up = by < 0 and o.top == 0 and arc.offset > 0;
        if (down or up) {
            const width = o.body.width;
            o.selection = .{};
            const at = try arc.window(a, &o.body, &o.info, .{
                .raw = if (down) arc.end else arc.offset,
                .seed = if (down) arc.start else null,
                .delta = @as(i64, @intCast(o.firstByte())) - @as(i64, @intCast(if (down) o.body.text.items.len else 0)),
            });
            try o.layout(a, width);
            o.top = o.scrollHeader() + rowAt(&o.body, at);
        }
    }
    o.top = @min(ListCursor.move(o.top, by), o.last());
    o.selection.port.top = o.top;
}

fn seek(o: *TextViewer, a: A, archive: ?*Archive, reverse: bool) !void {
    const width = o.body.width;
    try o.find.seek(a, &o.body, archive, &o.info, o.firstByte(), reverse);
    if (o.find.hit) |at| {
        if (o.find.scan != null) return;
        if (archive != null) o.selection = .{};
        try o.layout(a, width);
        o.top = @min(o.scrollHeader() + rowAt(&o.body, at), o.last());
        o.selection.port.top = o.top;
    }
}

pub fn selectionRow(o: *const TextViewer, index: usize) ?Selection.Row {
    if (index >= o.totalRows()) return null;
    const header = o.scrollHeader();
    if (index < header) return null;
    return Selection.Row.fromDoc(&o.body, index - header);
}

pub fn mouse(o: *TextViewer, ui: *View, m_event: @import("../decoder.zig").Mouse) !bool {
    const ms = Io.Clock.awake.now(ui.io).toMilliseconds();
    switch (o.selection.mouse(o, m_event, ms, true)) {
        .none => return false,
        .paint => {},
        .copy => try ui.copySelection(o, &o.selection),
        .scroll => {
            o.find.moved();
            o.top = o.selection.port.top;
        },
    }
    return true;
}

/// Leave panel transitions to the owner. Pasted keys never navigate.
pub fn key(o: *TextViewer, ui: *View, archive: ?*Archive, whole_copy: bool, k: v.Key, pasted: bool) !bool {
    if (!pasted and o.find.prompt.input == null and k.matches('y', .{})) {
        if (o.selection.range != null) {
            try ui.copySelection(o, &o.selection);
        } else if (!whole_copy) {
            try ui.showFeedback(i18n.of(ui.lang).viewer.copy_selection);
        } else try ui.copyDoc(&o.body, o.body.text.items);
        return true;
    }
    o.selection.clear();
    if (o.find.prompt.input != null) {
        const accepted = o.find.prompt.edit(k, pasted);
        if (!pasted and k.codepoint == v.Key.enter) o.find.moved();
        if (accepted) try o.seek(ui.a, archive, false);
        return true;
    }
    if (pasted) return true;
    const prev = k.matches('N', .{}) or k.matches('n', .{ .shift = true });
    if (k.matches('m', .{}) and o.markdown != null) {
        o.markdown = !o.markdown.?;
    } else if (k.matches('/', .{})) {
        o.find.prompt.input = .{};
    } else if (prev or k.matches('n', .{})) {
        try o.seek(ui.a, archive, prev);
    } else if (ListCursor.delta(k.codepoint, o.page)) |by| {
        try o.scroll(ui.a, archive, by);
    } else if (k.codepoint == v.Key.home or k.codepoint == v.Key.end) {
        const end = k.codepoint == v.Key.end;
        o.find.moved();
        if (archive) |arc| if (if (end) arc.end < arc.size else arc.offset > 0) {
            const width = o.body.width;
            o.selection = .{};
            _ = try arc.window(ui.a, &o.body, &o.info, .{ .raw = if (end) arc.size else 0 });
            if (width != 0) try o.layout(ui.a, width);
        };
        o.top = if (!end) 0 else if (o.body.rows.items.len == 0) std.math.maxInt(i64) else o.last();
        o.selection.port.top = o.top;
    } else return false;
    return true;
}

pub const Marks = struct { items: std.ArrayList(Help.Mark) = .empty, width: u16 = 0 };
pub const Header = struct {
    title: []const u8,
    badge: []const u8 = "",
    reader: ?*@import("reader.zig") = null,
    marks: ?*Marks = null,
    calls: bool = false,
    command: bool = false,
    serial: usize = 0,
    back: bool = false,
    to_progress: bool = false,
};

fn reflow(o: *TextViewer, ui: *View, marks: ?*Marks, width: u16) !void {
    const a = ui.a;
    if (marks) |h| if (h.width != width) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        const source = if (o.find.hit) |at| Help.sourceOffset(h.items.items, at) else null;
        try Help.build(a, &i18n.of(ui.lang).help, ui.ui.fullscreen, width, &text, &h.items);
        if (source) |at| o.find.remap(text.items, Help.displayOffset(h.items.items, at));
        try o.body.replace(a, text.items);
        h.width = width;
    };
    try o.layout(a, width);
}

pub fn begin(selection: *Selection, win: v.Window, pal: *const theme.Palette, title: []const u8, badge: []const u8) bool {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) {
        selection.* = .{};
        return false;
    }
    if (win.height > 1 and title.len != 0) {
        kit.panelHeader(pal, win, 0, title, &.{badge});
        if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    }
    return true;
}

pub fn viewport(win: v.Window, page: usize, total: usize, x: u16) Selection.Viewport {
    const height: u16 = @intCast(page);
    const bottom = if (win.height >= 3) win.height - 1 else win.height;
    return .{ .width = win.width, .y = bottom - height, .height = height, .total = total, .x = x, .inset = kit.marginAt(win.width) };
}

pub fn message(frame: A, f: *kit.Footer, text: []const u8) !void {
    f.add(null, try kit.cut(frame, try Doc.single(frame, text), f.end -| f.x));
}

pub fn prompt(frame: A, f: *kit.Footer, words: *const i18n.Strings.Viewer, query: []const u8, accept: []const u8) !void {
    f.key(v.Key.enter, accept);
    const text = try frame.print("/{s}", .{try Doc.single(frame, query)});
    f.add(null, try kit.cut(frame, text, f.end -| f.x -| theme.width(kit.glyph.sep)));
    f.key(v.Key.backspace, words.erase);
}

pub fn searchKeys(a: A, f: *kit.Footer, words: *const i18n.Strings.Viewer, status: Find.Status, query: []const u8, width: u16) !void {
    if (status.text(words)) |state| {
        f.add(null, state);
        f.add(null, try kit.cut(a, try a.print("/{s}", .{try Doc.single(a, query)}), @min(24, width / 4)));
    }
    if (query.len != 0) {
        f.key('n', if (status == .limited) words.more else words.next);
        f.key('N', if (status == .limited) words.less else words.prev);
    }
}

pub fn render(o: *TextViewer, ui: *View, frame: A, win: v.Window, pal: *const theme.Palette, h: Header) !void {
    defer theme.wrapLinks(win);
    const words = &i18n.of(ui.lang).viewer;
    const title = if (h.to_progress) try frame.print(kit.glyph.back ++ " {s}  {s}", .{ words.progress_title, h.title }) else h.title;
    if (!begin(&o.selection, win, pal, title, h.badge)) return;
    if (h.to_progress and win.height > 1) if (ui.ui.hits) |hits| {
        const left = kit.lead(win.width);
        hits.add(win, 0, left, left + 2 + theme.width(words.progress_title), .{ .codepoint = 'b' }, .{});
    };
    if (h.reader) |r| if (r.picture) |*p| {
        if (win.height >= 3) try r.header(ui, frame, win, false);
        var f = kit.Footer.init(pal, win, win.height - 1, ui.ui.hits, 'q', words.close);
        f.key('y', words.copy_path);
        return p.paint(frame, pal, win);
    };
    const links = ui.links();
    const old = o.selection.port;
    const switched = o.markdown != null and o.markdown.? != (o.body.mode == .markdown);
    if (switched) {
        o.body.mode = if (o.markdown.?) .markdown else .raw;
        o.body.width = 0;
    }
    const resized = old.width != 0 and (switched or o.height != win.height or old.width != win.width);
    // The two documents have independent byte origins. Keep a scrolling header
    // anchored in the header, not at the first byte of the body.
    const in_header = o.top < o.scrollHeader();
    const anchor = if (in_header) o.info.rows.items[o.top].start else o.firstByte();
    o.height = win.height;
    // Text keeps the margins; the scrollbar sits in the right one. Narrow
    // windows have none, and the scrollbar takes the text's last column.
    const margin = kit.marginAt(win.width);
    const gutter = if (h.reader) |r| if (win.width > r.gutter() + 1) r.gutter() else 0 else 0;
    if (margin != 0) {
        try o.reflow(ui, h.marks, win.width - 2 * margin - gutter);
    } else {
        // A loaded document is immutable until an archive seek. Don't re-wrap
        // an entire window at both widths on every drag or search keystroke.
        const cols = if (!resized and old.overflow()) old.cols() else win.width;
        try o.reflow(ui, h.marks, cols - gutter);
        if (cols == win.width and cols >= 4 and o.totalRows() > o.page) try o.reflow(ui, h.marks, cols - 1 - gutter);
    }
    const header = o.scrollHeader();
    var port = viewport(win, o.page, o.totalRows(), margin + gutter);
    const footer = port.y + port.height;
    const body = theme.strip(win, port.x, port.cols() -| port.x);
    var y: u16 = @min(2, port.y);
    if (o.find.hit) |at| {
        o.top = header + rowAt(&o.body, at);
    } else if (resized) {
        o.top = if (in_header) @min(header, rowAt(&o.info, anchor)) else header + rowAt(&o.body, anchor);
    }
    o.top = @min(o.top, o.last());
    if (h.reader) |r| if (win.height >= 3) try r.header(ui, frame, win, old.width == 0);
    for (o.info.rows.items[@min(header, o.top)..]) |row| {
        if (o.height <= 4 or y >= footer) break;
        o.info.paint(pal, body, y, row, .{ .fg = pal.subtle }, links);
        y += 1;
    }
    const first = o.top -| header;
    for (o.body.rows.items[first .. o.totalRows() - header], first..) |row, index| {
        if (y >= footer) break;
        const bg = if (h.reader) |r| try r.row(frame, pal, theme.strip(win, margin, port.cols() -| margin), y, row.start, gutter) else v.Color.default;
        o.body.paint(pal, body, y, row, .{ .fg = pal.text, .bg = bg }, links);
        // One mark per line; a key wider than a narrow window wraps.
        if (h.marks) |marks| {
            const line = std.mem.countScalar(u8, o.body.text.items[0..row.start], '\n');
            if (line < marks.items.items.len) Help.style(pal, body, y, marks.items.items[line]);
        }
        o.find.highlight(body, pal, y, &o.body, index);
        y += 1;
    }
    port.top = o.top;
    o.selection.place(port);
    o.selection.paint(pal, win, o);
    if (footer == win.height) return;
    const focused = if (ui.ui.pane) |*p| !p.chat_focused and p.content == .reader and h.reader == &p.content.reader else false;
    if (o.find.prompt.input) |*q| {
        var f = kit.Footer.init(pal, win, footer, ui.ui.hits, v.Key.escape, words.cancel);
        if (focused) f.key(v.Key.tab, words.to_chat);
        return prompt(frame, &f, words, q.line.text(), words.enter_find);
    }
    var f = kit.Footer.init(pal, win, footer, ui.ui.hits, 'q', if (h.back) words.quit else words.close);
    if (focused) f.key(v.Key.tab, words.to_chat);
    if (ui.feedback.items.len != 0) return message(frame, &f, ui.feedback.items);
    if (o.markdown) |rendered| f.key('m', if (rendered) words.source else words.preview);
    try searchKeys(frame, &f, words, o.find.status, o.find.prompt.query.line.text(), win.width);
    f.target = .{ .id = h.serial };
    if (h.to_progress) f.key('b', words.back_progress);
    if (h.calls) f.key('b', words.calls);
    if (h.command) f.key('c', words.command);
    if (h.back) f.key(v.Key.escape, words.back);
    f.key('y', words.copy);
    f.key('/', words.find);
    f.navigation();
}
