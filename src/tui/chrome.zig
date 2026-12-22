//! Compose the live region around the input, search, status, popup and dock.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Editor = @import("editor.zig").Editor;
const cells = @import("cells.zig");
const Popup = @import("slash.zig").Popup;
const A = std.mem.Allocator;
const mem = std.mem;
const View = @import("view.zig");
const Dock = tasks.Dock;
const transcript = @import("transcript.zig");
const tasks = @import("tasks_view.zig");

const i18n = @import("i18n.zig");
const tokens = cells.tokens;

/// `ctx ~14%` (and the token count at 100 columns or more), `ctx 1.2k/?`
/// when the capacity is unknown, or the file size under pressure.
pub fn usage(s: *const View, a: A, wide: bool) !struct { full: []const u8, short: []const u8 } {
    const b = s.budget;
    if (b.file.bytes >= b.file.limit * 3 / 4 or b.last_stale) {
        const mib = 1024 * 1024;
        const size = if (b.file.bytes >= mib) try a.print("{d:.1}", .{@as(f64, @floatFromInt(b.file.bytes)) / mib}) else try cells.bytes(a, b.file.bytes);
        const short = try a.print("{s}/{d} MiB", .{ size, b.file.limit / mib });
        return .{ .full = try a.print("{s}file {s}", .{ if (b.last_stale) "edited · " else "", short }), .short = short };
    }
    const in = if (b.last_in) |n| try tokens(a, n) else "—";
    const pct = b.inputPercent() orelse {
        const cap = if (b.capacity != 0) try tokens(a, b.capacity) else "?";
        const text = try a.print("ctx {s}/{s}", .{ in, cap });
        return .{ .full = text, .short = text };
    };
    const short = try a.print("ctx ~{d}%", .{pct});
    if (!wide) return .{ .full = short, .short = short };
    return .{ .full = try a.print("{s} · {s}/{s}", .{ short, in, try tokens(a, b.capacity) }), .short = short };
}

/// `◆ Hanu  model · effort · cwd (branch) · ctx ~14% · 150k/922k`. Narrow
/// widths drop the cwd, then the effort, the model and the token count.
pub fn identity(s: *View, a: A, w: v.Window, cwd: []const u8, model: []const u8) !void {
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
        if (size - 2 <= w.width) break;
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
}

/// Draft text for display: each paste placeholder becomes its label.
fn draftText(pal: *const theme.Palette, a: A, ed: *Doc, editor: *const Editor, text: []const u8) !void {
    var it = editor.parts(text);
    while (it.next()) |part| {
        const slot = part.slot orelse {
            try ed.append(a, part.text);
            continue;
        };
        var buf: [32]u8 = undefined;
        ed.decoder.style = .{ .fg = pal.subtle, .bg = pal.overlay_bg };
        try ed.append(a, editor.label(&buf, slot));
        ed.decoder.style = .{};
    }
}

fn draftLayout(s: *View, a: A, ed: *Doc, width: u16, editor: *const Editor) !usize {
    const pal = s.palette();
    try draftText(pal, a, ed, editor, editor.bytes.items[0..editor.cursor]);
    const display_cursor = ed.text.items.len;
    try draftText(pal, a, ed, editor, editor.bytes.items[editor.cursor..]);
    try ed.finish(a);
    try ed.layout(a, width);
    return display_cursor;
}

fn composer(s: *View, a: A, cols: u16, height: u16, editor: *const Editor, paint: ?v.Window) !u16 {
    const pal = s.palette();
    var ed: Doc = .{};
    const prompt: u16 = if (cols > 2) 2 else 0;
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
    if (editor.bytes.items.len == 0) _ = pal.write(input, y, 0, if (busy) "Queue another message" ++ kit.glyph.ellipsis else "Message Hanu" ++ kit.glyph.ellipsis, .{ .fg = pal.muted, .bg = pal.composer_bg });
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
    kit.header(pal, w, p.top, "History search", &.{ "Ctrl+R/↑ older", "↓ newer", "Enter edit", "Esc cancel" });
    var at = q.at;
    for (0..p.matches) |n| {
        const i = at.?;
        try searchMatch(s, a, w, p.top + 1 + @as(u16, @intCast(n)), editor.history.items[i], q.query(), n == 0);
        at = editor.seek(i, true);
    }
}

/// The composer row while searching: `search: QUERY` and, right-aligned, the
/// count or `no match`. The count wins the space; the query shows its tail.
fn searchLine(s: *View, a: A, w: v.Window, y: u16, editor: *const Editor) !void {
    const pal = s.palette();
    const bg = pal.composer_bg;
    const n = editor.tally();
    const count = if (editor.history.items.len == 0) "no history" else if (n.total == 0) "no match" else try a.print("{d}/{d}", .{ n.rank, n.total });
    const size = theme.width(count);
    const right = if (w.width > size + 1) w.width - size else if (n.total == 0) 0 else w.width;
    if (right < w.width) _ = pal.write(w, y, right, count, .{ .fg = if (n.total == 0) pal.warning else pal.subtle, .bg = bg });
    const left = theme.strip(w, 0, right -| 1);
    const label = "search: ";
    var x: u16 = 0;
    if (left.width >= label.len + 8) x = pal.write(left, y, 0, label, .{ .fg = pal.subtle, .bg = bg });
    const query = try Doc.single(a, editor.search.?.query());
    var wide: usize = theme.width(query);
    var cut: usize = 0;
    var it = v.unicode.graphemeIterator(query);
    while (wide + 1 > left.width -| x) {
        const g = it.next() orelse break;
        wide -= v.gwidth.gwidth(g.bytes(query), .unicode);
        cut = g.start + g.len;
    }
    x = pal.write(left, y, x, query[cut..], .{ .fg = pal.text, .bg = bg });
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
    const hit = std.ascii.findIgnoreCase(line, query) orelse line.len;
    const stop = @min(line.len, hit + query.len);
    const room = w.width -| x;
    var cut: usize = 0;
    var wide: usize = theme.width(line[0..hit]);
    if (wide > room / 2) {
        var it = v.unicode.graphemeIterator(line[0..hit]);
        while (wide > room / 3) {
            const g = it.next() orelse break;
            wide -= v.gwidth.gwidth(g.bytes(line[0..hit]), .unicode);
            cut = g.start + g.len;
        }
        x = pal.write(w, y, x, kit.glyph.ellipsis, .{ .fg = pal.muted, .bg = bg });
    }
    x = pal.write(w, y, x, line[cut..hit], .{ .fg = pal.text, .bg = bg });
    x = pal.write(w, y, x, line[hit..stop], .{ .fg = pal.warning, .bg = bg, .bold = true });
    _ = pal.write(w, y, x, line[stop..], .{ .fg = pal.text, .bg = bg });
}

fn inputRows(s: *View, a: A, w: v.Window, dock: Dock) !void {
    const pal = s.palette();
    const q = &s.steering;
    const first = q.len - dock.inputs;
    for (q.items[first..q.len], 0..) |*item, i| {
        const y = dock.top + dock.rows + @as(u16, @intCast(i));
        const tail = first + i + 1 == q.len;
        const color = if (q.held) pal.warning else if (tail) pal.focus else pal.subtle;
        const folded = if (i == 0 and first > 0) try a.print("+{d} ", .{first}) else "";
        const prefix = try a.print("{s} {s}{s}#{d}  ", .{ if (tail) kit.glyph.newest else kit.glyph.gutter, if (q.held) "paused " else "queued ", folded, item.id });
        const right = if (tail and w.width >= 48) kit.hintsRight(pal, w, y, &.{"Alt+↑ edit"}, 0, .default) orelse w.width else w.width;
        const line = theme.strip(w, 0, if (right == w.width) right else right - 1);
        const x = pal.write(line, y, 0, prefix, .{ .fg = color, .bold = tail });
        const text = try Doc.single(a, mem.sliceTo(&item.preview, 0));
        _ = pal.write(line, y, x, text, .{ .fg = if (tail) pal.text else pal.subtle });
    }
}

/// Prefer the description. Otherwise show the short command only if it
/// differs from the one the group is showing (possibly an earlier call).
fn runningLabel(s: *const View, a: A, b: *const cells.Block) !?[]const u8 {
    if (b.description.len != 0) return try Doc.single(a, b.description);
    const line = try command.literal(a, b.cmd);
    const cut = if (mem.find(u8, line, " -")) |i| line[0..i] else line;
    const label = try command.preview(a, cut, b.base, s.home_dir, 40);
    const head = &s.blocks.items[b.group.start];
    if (head.group.hint) |index| {
        const port = s.ui.chat.selection.port;
        const row = head.first_row + 1;
        const visible = if (s.ui.fullscreen) row >= port.top and row < port.top + port.height else s.ui.live_rows != 0;
        if (visible) {
            const shown = try cells.Bash.hintCommand(a, &s.blocks.items[index], s.home_dir, b.width);
            if (mem.eql(u8, label, shown)) return null;
        }
    }
    return label;
}

fn busyKeys(s: *const View, a: A, tick: i64, available: u16) ![]const u8 {
    const words = i18n.of(s.lang);
    const esc = try a.print(kit.glyph.sep ++ "{s}", .{words.turn.interrupt});
    const info = s.movable orelse return esc;
    if (tick - info.start_ms <= 2000) return esc;
    const move = if (s.tmux) words.activity.move_hint_tmux else words.activity.move_hint;
    const short = if (s.tmux) "ctrl+b ctrl+b" else "ctrl+b";
    const fits = theme.width(move) + theme.width(esc) + 4 <= available;
    return a.print(kit.glyph.sep ++ "{s}{s}", .{ if (fits) move else short, esc });
}

/// Whether the status row has anything to say. Idle with no feedback, it
/// takes no row.
fn hasStatus(s: *const View, dock: Dock) bool {
    return s.status == .working or s.status == .@"error" or s.status == .blocked or s.retry_at != 0 or
        s.unknown_effects != 0 or s.unknown_bg != 0 or dock.unknown != 0 or s.feedback.items.len != 0 or
        s.hint.items.len != 0 or (dock.inputs == 0 and s.queued != 0) or
        (dock.rows == 0 and dock.count != dock.unknown);
}

pub fn statusLine(s: *View, a: A, w: v.Window, y: u16, tick: i64, dock: Dock) !void {
    const pal = s.palette();
    const hint = try Doc.single(a, if (s.feedback.items.len != 0) s.feedback.items else s.hint.items);
    var accent = pal.focus;
    const spinner = if (s.reduced_motion) kit.glyph.still else kit.spin(tick - s.began);
    const unknown_bg = @max(s.unknown_bg, dock.unknown);
    const state: []const u8 = if (unknown_bg != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 46) kit.glyph.warn ++ " unknown /ack-effects" else try a.print(kit.glyph.warn ++ " effects unknown ({d} + bg {d}) · /ack-effects", .{ s.unknown_effects, unknown_bg });
    } else if (s.unknown_effects != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 38) kit.glyph.warn ++ " unknown /ack-effects" else try a.print(kit.glyph.warn ++ " effects unknown ({d}) · /ack-effects", .{s.unknown_effects});
    } else if (s.retry_at != 0) blk: {
        accent = pal.warning;
        break :blk try a.print("{s} retry {d}/{d} in {d}ms ({s})", .{ spinner, s.retry_n, s.retry_max, @max(0, s.retry_at - tick), try Doc.single(a, s.retry_reason.items) });
    } else if (s.status == .@"error" or s.status == .blocked) blk: {
        accent = pal.@"error";
        break :blk try a.print(kit.glyph.warn ++ " {s} {s}", .{ @tagName(s.status), try Doc.single(a, s.problem.items) });
    } else if (s.status == .working) blk: {
        accent = pal.accent;
        if (s.running) |i| {
            if (try runningLabel(s, a, &s.blocks.items[i])) |label| break :blk try a.print("{s} {s}", .{ spinner, label });
        }
        break :blk try a.print("{s} {s}" ++ kit.glyph.ellipsis, .{ spinner, i18n.of(s.lang).turn.live[s.turn.verb] });
    } else "";
    const warning = unknown_bg != 0 or s.unknown_effects != 0;
    const busy = s.status == .working and s.retry_at == 0 and !warning;
    const words = &i18n.of(s.lang).turn;
    const plan = if (busy and s.todo.items.items.len != 0) try a.print("{s} {d}/{d}", .{ words.todo, s.todo.done(), s.todo.items.items.len }) else "";
    const item = if (plan.len != 0) if (s.todo.current()) |current| try Doc.single(a, current.text) else "" else "";
    const left = w;
    const steer = if (s.queued == 0) "" else if (s.steering.held and left.width >= 24) try a.print("steer {d} paused", .{s.queued}) else try a.print("steer {d}", .{s.queued});
    const show_steer = dock.inputs == 0 and steer.len > 0 and left.width >= steer.len + 2 and
        (!warning or left.width >= theme.width(state) + steer.len + 1);
    const reserved: u16 = if (show_steer) @intCast(steer.len + (if (left.width >= theme.width(state) + steer.len + 3) @as(usize, 3) else 1)) else 0;
    const available = left.width - reserved;
    // Feedback such as a rejected Ctrl+B must still fit on a narrow screen.
    const hints = if (busy) try busyKeys(s, a, tick, available) else "";
    const keys = if (hint.len != 0 and theme.width(hint) +| 4 +| theme.width(hints) > available) "" else hints;
    const room = theme.strip(left, 0, available);
    const label_width = @max(@min(available, 1), available -| theme.width(keys));
    // Leave room for a key's explanation even beside a long command.
    const crowded = busy and hint.len != 0 and theme.width(state) +| 3 +| theme.width(hint) > label_width;
    const label = if (crowded or available < 3) mem.sliceTo(state, ' ') else state;
    var used = pal.write(theme.strip(room, 0, label_width), y, 0, label, .{ .fg = if (busy) pal.text else accent });
    if (busy) {
        _ = pal.write(room, y, 0, spinner, .{ .fg = accent });
        var space = label_width -| used;
        if (hint.len != 0) space -|= 3 + theme.width(hint);
        const counter_room = space;
        if (plan.len != 0) space -|= 3 + theme.width(plan);
        if (item.len != 0) space -|= 3 + theme.width(item);
        const elapsed: u64 = @intCast(@max(0, tick - s.began));
        const detail = try s.turn.detail(a, words, try Doc.single(a, s.effort), elapsed, space);
        if (theme.width(detail) <= counter_room) used = kit.dim(pal, room, y, used, detail);
        used = kit.dim(pal, room, y, used, keys);
    }
    if (show_steer) {
        if (used != 0 and reserved > steer.len + 1) used = kit.separator(pal, left, y, used, .default) else used += @intFromBool(used != 0);
        used = pal.write(left, y, used, steer, .{ .fg = pal.warning });
    }
    const known = dock.count - dock.unknown;
    if (dock.rows == 0 and known != 0 and left.width -| used >= 7) {
        if (used != 0) used = kit.separator(pal, left, y, used, .default);
        used = kit.dim(pal, left, y, used, try a.print("bg {d}", .{known}));
    }
    if (hint.len > 0 and left.width -| used > 3) {
        if (used != 0) used = kit.separator(pal, left, y, used, .default);
        used = pal.write(left, y, used, hint, .{ .fg = pal.focus });
    }
    // The plan while busy, after everything above: errors, retries and
    // pending effects replace the busy state and with it this segment.
    if (plan.len != 0 and left.width -| used > 3) {
        used = kit.separator(pal, left, y, used, .default);
        used = kit.dim(pal, left, y, used, plan);
        if (item.len != 0 and left.width -| used > 2) {
            used = pal.write(left, y, used + 1, kit.glyph.task, .{ .fg = pal.focus });
            _ = pal.write(left, y, used + 1, item, .{ .fg = pal.text });
        }
    }
}

const Layout = struct {
    popup: u16,
    dock: Dock,
    status_y: ?u16,
    squeezed: ?u16,
    search: Search,
    limit: u16,
};

fn layout(s: *View, editor: *const Editor, height: u16, rule: u16) Layout {
    // The popup sits on the composer's top rule, capped at rows - 6.
    const draft = editor.bytes.items;
    const popup: u16 = if (s.ui.slash.active(draft, editor.search != null)) @min(Popup.rows(draft), height -| 6, rule -| 1) else 0;
    const edge = rule - popup;
    const bare = Dock.layout(edge, s, s.steering.len, 1);
    const with_status = Dock.layout(edge, s, s.steering.len, 2);
    const status = edge >= 2 and (hasStatus(s, bare) or hasStatus(s, with_status));
    const dock = if (status) with_status else bare;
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
    return .{ .popup = popup, .dock = dock, .status_y = status_y, .squeezed = squeezed, .search = search, .limit = if (height == 1) 0 else limit };
}

/// Refresh chat geometry before scrolling, without painting a second frame.
pub fn ensureChat(s: *View, a: A, cols: u16, rows: u16, editor: *const Editor) !void {
    const rule = try composer(s, a, cols, rows, editor, null) + 1;
    const space = layout(s, editor, rows, rule);
    try transcript.prepareChat(s, a, cols, space.limit, s.now());
}

/// Paint transcript rows at the top of the sheet and chrome at the bottom.
pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    s.ui.live_top = win.height;
    s.ui.live_rows = 0;
    s.ui.popup_rows = 0;
    if (win.height == 0 or win.width == 0) return;
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    const tick = s.now();
    const cwd = try s.shortCwd(a);
    const model = try Doc.single(a, s.model);
    const rule = try composer(s, a, win.width, win.height, editor, win) + 1;
    const space = layout(s, editor, win.height, rule);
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
    s.ui.slash.paint(pal, s.lang, win, edge, popup, draft);
    if (dock.rows != 0) {
        tasks.refreshTails(s, a, tick);
        try tasks.taskRows(s, a, win, dock, tick);
    }
    if (dock.inputs != 0) try inputRows(s, a, win, dock);
    if (space.search.top != 0) try searchPanel(s, a, win, editor, space.search);
    if (space.status_y) |y| if (win.height >= 2) try statusLine(s, a, win, y, tick, dock);
    if (win.height >= 3 and space.squeezed != win.height - 1) {
        const p = s.ui.chat.selection.port;
        const unseen = p.total -| p.top -| p.height;
        const right = if (s.ui.fullscreen and p.height != 0 and unseen != 0) kit.hintsRight(pal, win, win.height - 1, &.{ try a.print("↑ {d}L", .{unseen}), "End ↓" }, 2, .default) else null;
        try identity(s, a, if (right) |x| theme.strip(win, 0, x - 2) else win, cwd, model);
    }
    if (space.squeezed) |y| {
        pal.canvas(win.child(.{ .y_off = y, .height = 1 }));
        try statusLine(s, a, win, y, tick, dock);
    }
    s.ui.live_top = if (win.height < 3) 0 else limit;
}
