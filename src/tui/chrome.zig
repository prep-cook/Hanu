//! Compose the live region around the input, search, status, popup and dock.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Editor = @import("editor.zig").Editor;
const cells = @import("cells.zig");
const Turn = @import("turn_status.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const View = @import("view.zig");
const Dock = @import("dock.zig");
const transcript = @import("transcript.zig");

const m = @import("hanu_model");
const i18n = @import("i18n.zig");
const tokens = cells.tokens;

/// `ctx ~14%` (and the token count at 100 columns or more), `ctx 1.2k/?`
/// when the capacity is unknown, or the file size under pressure.
pub fn usage(s: *const View, a: A, wide: bool) !struct { full: []const u8, short: []const u8 } {
    const b = s.budget;
    const words = s.words();
    if (b.file.bytes >= b.file.limit * 3 / 4 or b.last_stale) {
        const mib = 1024 * 1024;
        const size = if (b.file.bytes >= mib) try a.print("{d:.1}", .{@as(f64, @floatFromInt(b.file.bytes)) / mib}) else try cells.bytes(a, b.file.bytes);
        const short = try a.print("{s}/{d} MiB", .{ size, b.file.limit / mib });
        return .{ .full = try a.print("{s}{s}{s} {s}", .{ if (b.last_stale) words.edited else "", if (b.last_stale) kit.glyph.sep else "", words.context_file, short }), .short = short };
    }
    const in = if (b.last_in) |n| try tokens(a, n) else "—";
    const pct = b.inputPercent() orelse {
        const cap = if (b.capacity != 0) try tokens(a, b.capacity) else "?";
        const text = try a.print("{s} {s}/{s}", .{ words.ctx, in, cap });
        return .{ .full = text, .short = text };
    };
    const short = try a.print("{s} ~{d}%", .{ words.ctx, pct });
    return .{ .full = if (wide) try a.print("{s}" ++ kit.glyph.sep ++ "{s}/{s}", .{ short, in, try tokens(a, b.capacity) }) else short, .short = short };
}

/// `◆ Hanu  model · effort · cwd (branch) · ctx ~14% · 150k/922k`. Narrow
/// widths drop the cwd, then the effort, the model and the token count.
fn identity(s: *View, a: A, w: v.Window, cwd: []const u8, model: []const u8, editor: *const Editor, dock: Dock) !void {
    const pal = s.palette();
    const y = w.height - 1;
    const b = s.budget;
    const name: []const u8 = if (s.role == .advisor) "Hanu Advisor" else "Hanu";
    const ctx = try usage(s, a, w.width >= 100);
    const place = if (s.branch.items.len == 0) cwd else try a.print("{s} ({s})", .{ cwd, try Doc.single(a, s.branch.items) });
    var parts = [_][]const u8{ model, try Doc.single(a, s.effort), place, ctx.full };
    const brand = 2 + theme.width(name);
    var keep: [4]bool = undefined;
    for (parts, &keep) |part, *kept| kept.* = part.len != 0;
    for ([_]usize{ 2, 1, 0, 3 }) |drop| {
        var size: usize = brand;
        for (parts, keep) |part, kept| if (kept) {
            size += theme.width(part) + 3;
        };
        // The brand takes two spaces before the first metric, not three.
        if (size - 1 <= w.width) break;
        if (drop == 3) parts[3] = ctx.short else keep[drop] = false;
    }
    var x = pal.write(w, y, 0, kit.glyph.assistant, .{ .fg = pal.accent });
    if (w.width >= brand + theme.width(parts[3]) + 2) {
        x = pal.write(w, y, x + 1, name, .{ .fg = pal.accent, .bold = true });
        x += 1;
    }
    var first = true;
    for (parts, keep, 0..) |part, kept, i| {
        if (!kept) continue;
        x = if (first) pal.write(w, y, x, " ", .{ .fg = pal.muted }) else kit.separator(pal, w, y, x, .default);
        first = false;
        const warm = i == 3 and (b.file.bytes >= b.file.limit * 3 / 4 or b.softExceeded());
        x = pal.write(w, y, x, part, .{ .fg = if (warm) pal.warning else pal.subtle });
    }
    // Only spare footer columns belong to actions. Never squeeze a metric for a hint.
    if (editor.search != null or s.ui.files.active(editor) != null) return;
    const words = s.words();
    const busy = s.status == .working;
    var storage: [3]kit.Hint = undefined;
    var hints: std.ArrayList(kit.Hint) = .initBuffer(&storage);
    const draft = editor.bytes.items;
    const shell = editor.isCommand();
    if (draft.len != 0) {
        if (mem.startsWith(u8, mem.trimStart(u8, draft, &std.ascii.whitespace), "/")) return;
        if (!m.isBlank(if (shell) draft[1..] else draft) and !(busy and (shell or editor.hasImage())) and draft.len + editor.extra <= Editor.limit and s.unknown_effects == 0 and s.unknown_bg == 0 and dock.unknown == 0 and s.queued < s.steering.items.len)
            hints.appendAssumeCapacity(.{ .text = if (shell) i18n.of(s.lang).shell.run else if (busy) words.enqueue else words.send, .key = .{ .codepoint = v.Key.enter } });
        hints.appendAssumeCapacity(.{ .text = words.newline, .key = .{ .codepoint = v.Key.enter, .mods = .{ .alt = true } } });
    }
    const progress: kit.Hint = .{ .text = words.progress, .key = kit.ctrl('t') };
    const want_progress = !s.progressShown() and dock.rows == 0;
    if (want_progress and (busy or dock.count != 0 or s.todo.active())) hints.appendAssumeCapacity(progress);
    if (draft.len == 0) {
        hints.appendAssumeCapacity(.{ .text = "/context", .target = .command(.context, null) });
        if (editor.history.items.len != 0) hints.appendAssumeCapacity(.{ .text = words.history, .key = kit.ctrl('r') });
    }
    if (kit.keysRight(pal, w, y, s.ui.hits, hints.items, x +| 2, .default) != null) return;
    // A long identity can fill the footer. The empty busy composer still
    // has room on the right without touching the placeholder or the caret.
    if (want_progress and busy and draft.len == 0 and w.height >= 4) {
        const left = kit.flushRight(pal, w, y - 2, words.progress, .{ .fg = pal.muted, .bg = pal.composer_bg }, theme.width(words.queue) + 5) orelse return;
        if (s.ui.hits) |hits| hits.add(w, y - 2, left, w.width, progress.key, .{});
    }
}

/// Draft text for display: each paste placeholder becomes its label.
fn draftText(lang: m.Language, pal: *const theme.Palette, a: A, ed: *Doc, editor: *const Editor, text: []const u8) !void {
    var it = editor.parts(text);
    while (it.next()) |part| {
        const slot = part.slot orelse {
            try ed.append(a, part.text);
            continue;
        };
        var buf: [32]u8 = undefined;
        ed.decoder.style = if (editor.pastes.items[slot].image) .{ .fg = pal.focus } else .{ .fg = pal.subtle, .bg = pal.overlay_bg };
        try ed.append(a, editor.label(&buf, part, lang));
        ed.decoder.style = .{};
    }
}

fn draftLayout(s: *View, a: A, ed: *Doc, width: u16, editor: *const Editor) !usize {
    const pal = s.palette();
    try draftText(s.lang, pal, a, ed, editor, editor.bytes.items[0..editor.cursor]);
    const display_cursor = ed.text.items.len;
    try draftText(s.lang, pal, a, ed, editor, editor.bytes.items[editor.cursor..]);
    try ed.finish(a);
    try ed.layout(a, width);
    return display_cursor;
}

fn composer(s: *View, a: A, cols: u16, height: u16, editor: *const Editor, paint: ?v.Window) !u16 {
    const pal = s.palette();
    var ed: Doc = .{};
    // The `!` of a command takes the prompt mark's place.
    const prompt: u16 = if (cols > 2 and !editor.isCommand()) 2 else 0;
    const ew = cols - prompt;
    // An empty draft takes one row. Don't allocate for each wheel step.
    const empty = paint == null and editor.bytes.items.len == 0;
    const display_cursor = if (empty) 0 else try draftLayout(s, a, &ed, ew, editor);
    const rows: u16 = if (empty or editor.search != null) 1 else @intCast(@min(ed.rows.items.len, 4, @max(1, height / 3)));
    // At 1..4 rows, keep the caret first, then status, identity and rules.
    const bottom = if (height >= 4) height - 2 else @min(2, height);
    const y = bottom - rows;
    const w = paint orelse return y -| 2;
    const busy = s.status == .working;
    const accent = if (busy) pal.warning else pal.focus;
    if (y >= 2) kit.rule(pal, w, y - 1, if (busy) pal.warning else pal.border, &.{});
    if (w.height >= 4) kit.rule(pal, w, bottom, pal.border, &.{});
    if (editor.search != null) {
        if (pal.composer_bg != .default) pal.bar(w, y, pal.composer_bg);
        if (prompt > 0) _ = pal.write(w, y, 0, kit.glyph.prompt, .{ .fg = accent, .bg = pal.composer_bg, .bold = true });
        try searchLine(s, a, theme.strip(w, prompt, ew), y, editor);
        return y -| 2;
    }
    var caret: usize = 0;
    for (ed.rows.items, 0..) |row, i| {
        if (row.start <= display_cursor) caret = i else break;
    }
    const from = caret + 1 -| rows;
    const input = theme.strip(w, prompt, ew);
    for (ed.rows.items[from..][0..@min(rows, ed.rows.items.len - from)], 0..) |r, i| {
        const line_y = y + @as(u16, @intCast(i));
        if (pal.composer_bg != .default) pal.bar(w, line_y, pal.composer_bg);
        ed.paint(pal, input, line_y, r, .{ .fg = pal.text, .bg = pal.composer_bg }, null);
    }
    if (prompt > 0) _ = pal.write(w, y, 0, if (from > 0) kit.glyph.more else kit.glyph.prompt, .{
        .fg = accent,
        .bg = pal.composer_bg,
        .bold = true,
    });
    if (editor.isCommand() and from == 0) _ = pal.write(w, y, 0, "!", .{ .fg = pal.warning, .bg = pal.composer_bg, .bold = true });
    if (editor.bytes.items.len == 0) {
        const words = s.words();
        const label = if (busy) words.queue else words.message;
        const base = try a.print("{s}" ++ kit.glyph.ellipsis, .{label});
        const style: v.Style = .{ .fg = pal.muted, .bg = pal.composer_bg };
        const end = pal.write(input, y, 0, base, style);
        if (!busy) {
            const hints = if (s.lang == .en) try a.print(" ({s}, {s})", .{ words.commands, words.keys }) else try a.print("（{s}，{s}）", .{ words.commands, words.keys });
            if (theme.width(hints) <= ew -| end) _ = pal.write(input, y, end, hints, style);
        }
    }
    const line = ed.rows.items[caret];
    const cursor = @min(display_cursor, line.end);
    const col = if (cursor >= line.start and std.unicode.utf8ValidateSlice(ed.text.items[line.start..cursor])) theme.width(ed.text.items[line.start..cursor]) else 0;
    w.showCursor(@min(w.width - 1, prompt +| col), @min(w.height - 1, y + @as(u16, @intCast(caret - from))));
    return y -| 2;
}

/// Ctrl+R: query and match count above the newest hits.
const Search = struct {
    top: u16 = 0,
    matches: u16 = 0,

    fn layout(editor: *const Editor, status_y: u16) Search {
        const q = editor.search orelse return .{};
        // Keep one transcript row.
        const room = status_y -| 1;
        if (room == 0) return .{};
        var found: u16 = 0;
        var at = q.at;
        while (at) |i| : (at = editor.seek(i, true)) {
            if (found == 4) break;
            found += 1;
        }
        const matches = @min(found, room - 1);
        return .{ .top = status_y - 1 - matches, .matches = matches };
    }
};

fn searchPanel(s: *View, a: A, w: v.Window, editor: *const Editor, p: Search) !void {
    const pal = s.palette();
    const q = &editor.search.?;
    for (p.top + 1..p.top + 1 + p.matches) |y| pal.bar(w, @intCast(y), pal.overlay_bg);
    const words = s.words();
    var storage: [4]kit.Hint = undefined;
    var hints: std.ArrayList(kit.Hint) = .initBuffer(&storage);
    if (q.at) |at| {
        if (editor.seek(at, true) != null) hints.appendAssumeCapacity(.{ .text = words.older, .key = kit.ctrl('r') });
        if (editor.seek(at, false) != null) hints.appendAssumeCapacity(.{ .text = words.newer, .key = .{ .codepoint = v.Key.down } });
        hints.appendAssumeCapacity(.{ .text = words.edit, .key = .{ .codepoint = v.Key.enter } });
    }
    hints.appendAssumeCapacity(.{ .text = i18n.of(s.lang).viewer.cancel, .key = .{ .codepoint = v.Key.escape } });
    kit.header(pal, w, p.top, words.search_title, &.{});
    _ = kit.keysRight(pal, w, p.top, s.ui.hits, hints.items, theme.width(words.search_title) + 3, pal.overlay_bg);
    var at = q.at;
    for (0..p.matches) |n| {
        const i = at.?;
        try searchMatch(s, a, w, p.top + 1 + @as(u16, @intCast(n)), editor.history.items[i], q.query(), n == 0);
        at = editor.seek(i, true);
    }
}

/// Drop leading graphemes until the suffix fits in `cols` display columns.
fn tailSlice(text: []const u8, cols: u16) []const u8 {
    var wide = theme.width(text);
    var cut: usize = 0;
    var it = v.unicode.graphemeIterator(text);
    while (wide > cols) {
        const g = it.next() orelse break;
        wide -|= v.gwidth.gwidth(g.bytes(text), .unicode);
        cut = g.start + g.len;
    }
    return text[cut..];
}

/// The composer row while searching: `search: QUERY` and, right-aligned, the
/// count or `no match`. The count wins the space; the query shows its tail.
fn searchLine(s: *View, a: A, w: v.Window, y: u16, editor: *const Editor) !void {
    const pal = s.palette();
    const bg = pal.composer_bg;
    const n = editor.tally();
    const words = s.words();
    const count = if (editor.history.items.len == 0) words.no_history else if (n.total == 0) words.no_match else try a.print("{d}/{d}", .{ n.rank, n.total });
    const size = theme.width(count);
    const right = if (w.width > size + 1) w.width - size else if (n.total == 0) 0 else w.width;
    if (right < w.width) _ = pal.write(w, y, right, count, .{ .fg = if (n.total == 0) pal.warning else pal.subtle, .bg = bg });
    const left = theme.strip(w, 0, right -| 1);
    const label = try a.print("{s} ", .{words.search});
    var x: u16 = 0;
    if (left.width >= theme.width(label) + 8) x = pal.write(left, y, 0, label, .{ .fg = pal.subtle, .bg = bg });
    const query = try Doc.single(a, editor.search.?.query());
    const shown = if (left.width > x) tailSlice(query, left.width - x - 1) else "";
    x = pal.write(left, y, x, shown, .{ .fg = pal.text, .bg = bg });
    w.showCursor(@min(w.width - 1, x), y);
}

/// One line of a history entry: the line holding the match, scrolled so the
/// match stays visible, with the matched text highlighted.
fn searchMatch(s: *View, a: A, w: v.Window, y: u16, entry: []const u8, query: []const u8, current: bool) !void {
    const pal = s.palette();
    const bg = kit.listRow(pal, w, y, current, pal.overlay_bg);
    const at = std.ascii.findIgnoreCase(entry, query) orelse 0;
    const start = if (mem.findScalarLast(u8, entry[0..at], '\n')) |i| i + 1 else 0;
    const line = try Doc.single(a, entry[start .. mem.findScalarPos(u8, entry, at, '\n') orelse entry.len]);
    var x: u16 = kit.item_x;
    // Measured as drawn: a tab takes four columns in both.
    const shown = try Doc.single(a, query);
    const hit = std.ascii.findIgnoreCase(line, shown) orelse line.len;
    const stop = @min(line.len, hit + shown.len);
    const room = w.width -| x;
    var prefix = line[0..hit];
    if (theme.width(prefix) > room / 2) {
        prefix = tailSlice(prefix, room / 3);
        x = pal.write(w, y, x, kit.glyph.ellipsis, .{ .fg = pal.muted, .bg = bg });
    }
    x = pal.write(w, y, x, prefix, .{ .fg = pal.text, .bg = bg });
    x = pal.write(w, y, x, line[hit..stop], .{ .fg = pal.warning, .bg = bg, .bold = true });
    _ = pal.write(w, y, x, line[stop..], .{ .fg = pal.text, .bg = bg });
}

fn inputRows(s: *View, a: A, w: v.Window, dock: Dock, editor: *const Editor) !void {
    const words = s.words();
    const pal = s.palette();
    const q = &s.steering;
    const first = q.len - dock.inputs;
    for (q.items[first..q.len], 0..) |*item, i| {
        const y = dock.top + dock.rows + @as(u16, @intCast(i));
        const tail = first + i + 1 == q.len;
        const color = if (q.held) pal.warning else if (tail) pal.focus else pal.subtle;
        const folded = if (i == 0 and first > 0) try a.print("+{d} ", .{first}) else "";
        const prefix = try a.print("{s} {s} {s}#{d}  ", .{ if (tail) kit.glyph.newest else kit.glyph.gutter, if (q.held) words.paused else words.queued, folded, item.id });
        const right = if (tail and editor.bytes.items.len == 0 and editor.search == null and editor.draft == null and w.width >= 48)
            kit.keysRight(pal, w, y, s.ui.hits, &.{.{ .text = words.recall, .key = .{ .codepoint = v.Key.up, .mods = .{ .alt = true } }, .target = .{ .id = item.id } }}, 0, .default)
        else
            null;
        const line = if (right) |at| theme.strip(w, 0, at -| 1) else w;
        const x = pal.write(line, y, 0, prefix, .{ .fg = color, .bold = tail });
        const text = try Doc.single(a, mem.sliceTo(&item.preview, 0));
        _ = pal.write(line, y, x, text, .{ .fg = if (tail) pal.text else pal.subtle });
    }
}

fn runningLabel(s: *const View, a: A, b: *const cells.Block) !?[]const u8 {
    if (b.description.len != 0) return try Doc.single(a, b.description);
    if (s.ui.command_visible) return null;
    const line = try command.literal(a, b.cmd);
    const cut = if (mem.find(u8, line, " -")) |i| line[0..i] else line;
    return try command.preview(a, cut, b.base, s.home_dir, 40);
}

/// The keys a busy status row can name, in the order it shows them.
fn busyKeys(s: *const View, tick: i64, available: u16, keys: Input, buf: *[2]kit.Hint) []const kit.Hint {
    if (keys.searching) return &.{};
    const words = i18n.of(s.lang);
    const interrupt: kit.Hint = .{ .text = words.turn.interrupt, .key = .{ .codepoint = v.Key.escape } };
    const esc = !keys.popup and theme.width(interrupt.text) + 4 <= available;
    buf[1] = interrupt;
    const only = buf[1..][0..@intFromBool(esc)];
    const info = s.movable orelse return only;
    if (tick - info.start_ms <= 2000) return only;
    const move = if (s.tmux) words.activity.move_hint_tmux else words.activity.move_hint;
    const short = if (s.tmux) "Ctrl+B Ctrl+B" else "Ctrl+B";
    const room = available -| ((if (esc) theme.width(kit.glyph.sep) + theme.width(interrupt.text) else 0) + 4);
    if (room < short.len) return only;
    buf[0] = .{ .text = if (theme.width(move) <= room) move else short, .key = kit.ctrl('b'), .target = .scoped(.{}, info.token) };
    return buf[0 .. 1 + only.len];
}

fn keysWidth(keys: []const kit.Hint) u16 {
    var n: u16 = 0;
    for (keys) |key| n +|= theme.width(kit.glyph.sep) +| theme.width(key.text);
    return n;
}

/// Whether the status row has anything to say. Idle with no feedback, it
/// takes no row.
fn hasStatus(s: *const View, dock: Dock) bool {
    return s.status == .working or s.status == .@"error" or s.status == .blocked or s.retry_at != 0 or
        s.unknown_effects != 0 or s.unknown_bg != 0 or dock.unknown != 0 or s.feedback.items.len != 0 or
        s.hint.items.len != 0 or (dock.inputs == 0 and s.queued != 0) or
        (!s.progressShown() and ((dock.bg == 0 and dock.count != dock.unknown) or (dock.plan == 0 and s.todo.active() and s.todo.focus() != null)));
}

const Input = struct { searching: bool = false, popup: bool = false, command: bool = false };

pub fn statusLine(s: *View, a: A, w: v.Window, y: u16, tick: i64, dock: Dock, input: Input) !void {
    const lang = i18n.of(s.lang);
    const chat = &lang.chat;
    const words = &lang.turn;
    const pal = s.palette();
    const notice = if (s.feedback.items.len != 0) s.feedback.items else s.hint.items;
    const hint = try Doc.single(a, notice);
    const spinner = if (s.reduced_motion) kit.glyph.still else kit.spin(tick - s.began);
    const unknown_bg = @max(s.unknown_bg, dock.unknown);
    const warning = unknown_bg != 0 or s.unknown_effects != 0;
    const state: []const u8, const accent: v.Color = if (warning) blk: {
        const full = if (unknown_bg != 0) try a.print(kit.glyph.warn ++ " {s} ({d} + {s} {d})", .{ chat.effects, s.unknown_effects, chat.bg, unknown_bg }) else try a.print(kit.glyph.warn ++ " {s} ({d})", .{ chat.effects, s.unknown_effects });
        const short = try a.print(kit.glyph.warn ++ " {s}", .{lang.viewer.unknown});
        const ack = "/ack-effects";
        const text = if (s.status == .working or dock.count != dock.unknown or input.searching or theme.width(short) + 1 + ack.len > w.width)
            full
        else if (theme.width(full) + 3 + ack.len <= w.width)
            try a.print("{s}" ++ kit.glyph.sep ++ "{s}", .{ full, ack })
        else
            try a.print("{s} {s}", .{ short, ack });
        break :blk .{ text, pal.@"error" };
    } else if (s.retry_at != 0) blk: {
        // Round up so the count never shows zero before the request goes out.
        const left: u64 = @intCast(@max(1, s.retry_at - tick));
        const delay = try Turn.duration(a, (left + 999) / 1000 * 1000, words);
        break :blk .{ try a.print("{s} {s} {d}/{d} {s} ({s})", .{ spinner, chat.retry, s.retry_n, s.retry_max, try Turn.substitute(a, chat.retry_in, delay), try Doc.single(a, try Turn.problem(a, s.lang, s.retry_reason.items)) }), pal.warning };
    } else if (s.status == .@"error" or s.status == .blocked) .{
        try a.print(kit.glyph.warn ++ " {s} {s}", .{ if (s.status == .blocked) lang.viewer.blocked else lang.viewer.error_state, try Doc.single(a, try Turn.problem(a, s.lang, s.problem.items)) }),
        pal.@"error",
    } else if (s.status == .working) blk: {
        if (s.running) |i| if (!s.turn.command) {
            if (try runningLabel(s, a, &s.blocks.items[i])) |label| break :blk .{ try a.print("{s} {s}", .{ spinner, label }), pal.warning };
        };
        break :blk .{ try a.print("{s} {s}" ++ kit.glyph.ellipsis, .{ spinner, if (s.turn.command) lang.shell.running else words.live[s.turn.verb] }), pal.warning };
    } else .{ "", pal.focus };
    const busy = s.status == .working and s.retry_at == 0 and !warning;
    const plan = if (!s.progressShown() and dock.plan == 0 and s.todo.active() and (busy or s.todo.focus() != null))
        try a.print("{s} {d}/{d}", .{ words.todo, s.todo.done(), s.todo.items.items.len })
    else
        "";
    const known = dock.count - dock.unknown;
    const bg = if (!s.progressShown() and dock.bg == 0 and known != 0) try a.print("{s} {d}", .{ chat.bg, known }) else "";
    const steer = if (s.queued == 0) "" else if (s.steering.held and w.width >= 24) try a.print("{s} {d} {s}", .{ chat.steer, s.queued, chat.paused }) else try a.print("{s} {d}", .{ chat.steer, s.queued });
    const steer_width = theme.width(steer);
    const show_steer = dock.inputs == 0 and steer_width > 0 and w.width >= steer_width + 2 and
        (!warning or w.width >= theme.width(state) + steer_width + 1);
    // On a squeezed status row prefer complete localized counts to fragments
    // of the busy verb. The spinner alone still signals the active turn.
    const dense = busy and plan.len != 0 and bg.len != 0 and
        1 + theme.width(plan) + theme.width(bg) + 6 + (if (show_steer) steer_width + 3 else 0) > w.width;
    const gap: u16 = if (dense) 1 else 3;
    const reserved: u16 = if (show_steer) steer_width + (if (w.width >= theme.width(state) + steer_width + 3) gap else 1) else 0;
    var available = w.width - reserved;
    // Keep whole fallback counts before allocating optional clocks and keys.
    if (busy) for ([_][]const u8{ bg, plan }) |part| {
        const n = theme.width(part);
        if (n != 0 and n + gap < available) available -= n + gap;
    };
    // Feedback such as a rejected Ctrl+B must still fit on a narrow screen.
    var storage: [2]kit.Hint = undefined;
    var keys = if (s.status == .working and !warning) busyKeys(s, tick, available, input, &storage) else &.{};
    if (hint.len != 0 and theme.width(hint) +| 4 +| keysWidth(keys) > available) keys = &.{};
    const room = theme.strip(w, 0, available);
    const label_width = @max(@min(available, 1), available -| keysWidth(keys));
    // Leave room for a key's explanation even beside a long command.
    const crowded = busy and hint.len != 0 and theme.width(state) +| 3 +| theme.width(hint) > label_width;
    const label = if (crowded or available < 3 or (busy and plan.len != 0 and label_width < 6)) mem.sliceTo(state, ' ') else state;
    // A long error or retry gives way to an answer, but its first words stay.
    const whole = label_width -| (3 +| theme.width(hint));
    // These say what to type instead, so they are cut rather than left out.
    const clip = s.feedback.items.len == 0 and (s.prompt == .branch_usage or s.prompt == .no_skills);
    var least: u16 = 3 + 10;
    for ([_][]const u8{ bg, plan }) |part| least +|= if (part.len == 0) 0 else theme.width(part) +| gap;
    const beside = if (clip and theme.width(state) +| least <= label_width) label_width else if (clip and whole < 8) label_width / 2 else whole;
    const label_room = if (busy or warning or hint.len == 0 or beside < 8) label_width else beside;
    var used = pal.write(theme.strip(room, 0, label_room), y, 0, label, .{ .fg = if (busy) pal.text else accent });
    if (busy) {
        _ = pal.write(room, y, 0, spinner, .{ .fg = accent });
        var space = label_width -| used;
        if (hint.len != 0) space -|= 3 + theme.width(hint);
        const elapsed: u64 = @intCast(@max(0, tick - s.began));
        const detail = if (s.turn.command)
            (if (elapsed < 5000) "" else try a.print(" ({s})", .{try Turn.duration(a, elapsed, words)}))
        else
            try s.turn.detail(a, words, try Doc.single(a, s.effort), elapsed, space);
        if (theme.width(detail) <= space) used = kit.dim(pal, room, y, used, detail);
    }
    for (keys) |key| {
        const start = kit.dim(pal, room, y, used, kit.glyph.sep);
        used = kit.dim(pal, room, y, start, key.text);
        if (s.ui.hits) |hits| hits.add(room, y, start, used, key.key, key.target);
    }
    if (show_steer) {
        if (used != 0 and reserved > steer_width + 1) used = kit.separator(pal, w, y, used, .default) else used += @intFromBool(used != 0);
        used = pal.write(w, y, used, steer, .{ .fg = pal.warning });
    }
    for ([_][]const u8{ bg, plan }) |part| {
        if (part.len == 0 or w.width -| used < theme.width(part) + (if (used == 0) 0 else gap)) continue;
        if (used != 0) used = if (dense) used + 1 else kit.separator(pal, w, y, used, .default);
        used = kit.dim(pal, w, y, used, part);
    }
    if (hint.len > 0 and w.width -| used > 3) {
        const action = if (s.feedback.items.len != 0) s.prompt == .copy_usage else s.prompt != null and s.prompt != .editor_limit and s.prompt != .paste_limit;
        const space = w.width -| used -| @as(u16, if (used == 0) 0 else 3);
        if (!action or clip or theme.width(hint) <= space) {
            if (used != 0) used = kit.separator(pal, w, y, used, .default);
            used = pal.write(w, y, used, hint, .{ .fg = if (action) pal.muted else pal.focus });
        }
    }
    if (input.command and hint.len == 0) {
        if (used != 0) used = kit.separator(pal, w, y, used, .default);
        used = kit.dim(pal, w, y, used, lang.shell.hint);
    }
}

const Layout = struct {
    popup: u16,
    input: Input,
    dock: Dock,
    status_y: ?u16,
    squeezed: ?u16,
    search: Search,
    limit: u16,
};

fn layout(s: *View, editor: *const Editor, width: u16, height: u16, rule: u16) Layout {
    // Release the row before measuring the dock and transcript, not just at paint.
    if (s.prompt == .exit_again and (s.status == .working or editor.exitWait(s.now()) == 0)) s.clearHint();
    // The popup sits on the composer's top rule, capped at rows - 6.
    const draft = editor.bytes.items;
    s.ui.slash.no_bg = s.role != .advisor;
    s.ui.slash.lang = s.lang;
    const files = s.ui.files.active(editor) != null;
    const active = files or s.ui.slash.active(draft, editor.search != null);
    const popup: u16 = if (active) @min(if (files) s.ui.files.rows() else s.ui.slash.rows(draft), height -| 6, rule -| 1) else 0;
    const edge = rule - popup;
    const bare = Dock.layout(edge, s, width, 1);
    const shell = editor.isCommand() and s.status != .working;
    const status = edge >= 2 and (shell or hasStatus(s, bare));
    var dock = if (status) Dock.layout(edge, s, width, 2) else bare;
    dock.commands = draft.len == 0 and editor.search == null;
    const status_y: ?u16 = if (status) dock.top - 1 else null;
    // Under six rows the status row outranks the rules, then the footer: it
    // takes the top rule's row, else the bottom rule's, else the footer's.
    const squeezed: ?u16 = if (!status and height >= 3 and height <= 5 and hasStatus(s, bare))
        (if (height == 5) 1 else 2)
    else
        null;
    const above = status_y orelse dock.top;
    const search = Search.layout(editor, above);
    const limit = if (search.top != 0) search.top else above;
    return .{ .popup = popup, .input = .{ .popup = active, .searching = editor.search != null, .command = shell }, .dock = dock, .status_y = status_y, .squeezed = squeezed, .search = search, .limit = if (height == 1) 0 else limit };
}

/// A click on a command completes it like Tab. It never runs one: the first
/// row starts out selected.
fn popupHits(s: *const View, w: v.Window, y: u16, draft: []const u8) void {
    const hits = s.ui.hits orelse return;
    const f = s.ui.slash.found(draft);
    var row: usize = 0;
    for (0..f.len) |n| {
        row += @intFromBool(f.headed(n));
        if (s.ui.slash.list.at(row, y)) |at| hits.add(w, at, 0, w.width, .{ .codepoint = v.Key.tab }, .{ .control = .slash, .arg = @intCast(n) });
        row += 1;
    }
}

/// Refresh chat geometry before scrolling, without painting a second frame.
pub fn ensureChat(s: *View, a: A, cols: u16, rows: u16, editor: *const Editor) !void {
    const rule = try composer(s, a, cols, rows, editor, null) + 1;
    const space = layout(s, editor, cols, rows, rule);
    try transcript.prepareChat(s, a, cols, space.limit, s.now());
}

/// Paint transcript rows at the top of the sheet and chrome at the bottom.
pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    s.ui.live_top = win.height;
    s.ui.live_rows = 0;
    s.ui.command_visible = false;
    s.ui.popup_rows = 0;
    if (win.height == 0 or win.width == 0) return;
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    const tick = s.now();
    const cwd = try s.shortCwd(a);
    const model = try Doc.single(a, s.model);
    const rule = try composer(s, a, win.width, win.height, editor, win) + 1;
    const space = layout(s, editor, win.width, win.height, rule);
    const draft = editor.bytes.items;
    const popup = space.popup;
    const edge = rule - popup;
    const dock = space.dock;
    const limit = space.limit;
    s.ui.popup_rows = popup;
    if (s.ui.fullscreen) {
        try transcript.chat(s, a, win.child(.{ .height = limit }), tick);
    } else if (limit > 1) {
        // Only inline reserves a row for committed history.
        s.ui.live_rows = try transcript.liveCells(s, a, win.child(.{ .height = limit - 1 }), tick);
    }
    if (s.ui.files.active(editor) != null) {
        try s.ui.files.paint(a, pal, s.lang, win, edge, popup, s.ui.hits);
    } else {
        s.ui.slash.paint(pal, s.lang, win, edge, popup, draft);
        if (popup != 0) popupHits(s, win, edge, draft);
    }
    if (dock.rows != 0) try dock.paint(s, a, win, tick);
    if (dock.inputs != 0) try inputRows(s, a, win, dock, editor);
    if (space.search.top != 0) try searchPanel(s, a, win, editor, space.search);
    if (space.status_y) |y| if (win.height >= 2) try statusLine(s, a, win, y, tick, dock, space.input);
    if (win.height >= 3 and space.squeezed != win.height - 1) {
        const p = s.ui.chat.selection.port;
        const unseen = p.total -| p.top -| p.height;
        var storage: [3]kit.Hint = undefined;
        var keys: std.ArrayList(kit.Hint) = .initBuffer(&storage);
        if (s.ui.pane) |*pane| if (pane.chat_focused and !editor.tabCompletes() and s.ui.files.active(editor) == null)
            keys.appendAssumeCapacity(.{ .text = if (pane.content == .progress) i18n.of(s.lang).viewer.to_progress else i18n.of(s.lang).viewer.to_reader, .key = .{ .codepoint = v.Key.tab } });
        if (s.ui.fullscreen and p.height != 0 and s.ui.chat.anchor != null and unseen != 0 and draft.len == 0 and editor.search == null) {
            keys.appendAssumeCapacity(.{ .text = try a.print("↑ {d}L", .{unseen}), .key = .{ .codepoint = v.Key.end } });
            keys.appendAssumeCapacity(.{ .text = "End ↓", .key = .{ .codepoint = v.Key.end } });
        }
        const right = kit.keysRight(pal, win, win.height - 1, s.ui.hits, keys.items, 2, .default);
        try identity(s, a, if (right) |x| theme.strip(win, 0, x - 2) else win, cwd, model, editor, dock);
    }
    if (space.squeezed) |y| {
        pal.canvas(win.child(.{ .y_off = y, .height = 1 }));
        try statusLine(s, a, win, y, tick, dock, space.input);
    }
    // Two rows still leave one for history. Only a one-row terminal is all caret.
    s.ui.live_top = limit;
}
