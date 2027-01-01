//! The standalone panel owns its catalog. The form borrows public rows so a
//! settings draft can use the same cursor and effort controls without saving.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const Model = @import("../model_choice.zig");
const Picker = @import("picker.zig");
const List = @import("../list_cursor.zig");
const Doc = @import("../render_text.zig");
const theme = @import("../theme.zig");
const Hit = @import("../hit.zig");
const kit = @import("../ui.zig");
const Lines = @import("help.zig").Lines;
const i18n = @import("../i18n.zig");
const Words = i18n.Strings.Picker;
const Panel = @This();
const A = std.mem.Allocator;
const Text = []const u8;
const levels = std.enums.values(m.Effort);
const limit = 6;
/// Below this many columns the panel gives things up to keep the list.
const full_width = 56;

arena: std.heap.ArenaAllocator,
versions: [4]?[32]u8,
form: Form,
busy: bool = false,
notice: union(enum) { none, text: Text, apply: Text, refused: m.Refusal, not_default } = .none,
message: [128]u8 = undefined,

pub const outcome_capacity = blk: {
    var capacity: usize = 0;
    for (std.enums.values(i18n.Language)) |lang| {
        const words = i18n.of(lang).picker;
        for (std.meta.fieldNames(Words)) |field| capacity = @max(capacity, @field(words, field).len);
    }
    break :blk capacity;
};

pub fn deinit(p: *Panel) void {
    p.arena.deinit();
}

pub const Mode = enum { model, effort, embedded };
pub const Action = enum { none, cancel, accept, session };

const no_row: Model.Row = .{ .model = "", .notes = null, .levels = .empty, .effort = null, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null };

pub const Form = struct {
    /// With tabs, the shown provider's rows, possibly none.
    rows: []const Model.Row,
    live: *const Model.Row,
    tabs: []const Model.Tab = &.{},
    shown: usize = 0,
    mode: Mode,
    picker: Picker = .{ .list = .{ .page = limit } },
    effort: ?m.Effort,
    visible: bool = false,

    pub fn init(rows: []const Model.Row, live: Text, draft: Text, effort: ?m.Effort, mode: Mode) !Form {
        var f: Form = .{ .rows = rows, .mode = mode, .live = &rows[try index(rows, live)], .effort = effort };
        f.picker.selected = try index(rows, if (mode == .effort) live else draft);
        if (effort) |level| if (!f.row().levels.contains(level)) {
            f.effort = null;
        };
        return f;
    }

    fn index(rows: []const Model.Row, id: Text) !usize {
        for (rows, 0..) |r, i| if (std.mem.eql(u8, r.model, id)) return i;
        return error.UnknownModel;
    }

    pub fn row(f: *const Form) Model.Row {
        return if (f.rows.len == 0) no_row else f.rows[f.picker.selected];
    }

    pub fn moved(f: *const Form) bool {
        return f.rows.len != 0 and &f.rows[f.picker.selected] != f.live;
    }

    /// Show only the provider of the selected row. The tabs hold all rows in order.
    pub fn group(f: *Form, tabs: []const Model.Tab) void {
        for (tabs, 0..) |tab, i| {
            if (f.picker.selected < tab.rows.len) {
                f.tabs = tabs;
                f.shown = i;
                f.rows = tab.rows;
                return;
            }
            f.picker.selected -= tab.rows.len;
        }
    }

    fn show(f: *Form, i: usize) void {
        f.shown = i;
        f.rows = f.tabs[i].rows;
        f.picker = .{ .selected = f.tabs[i].start, .list = .{ .page = limit } };
        f.reset();
    }

    /// The running effort may be unknown to the entry a new launch would use.
    fn reset(f: *Form) void {
        f.effort = f.row().effort;
        if (f.effort) |level| if (!f.row().levels.contains(level)) {
            f.effort = null;
        };
    }

    /// What the list leaves out of the shown IDs.
    pub fn prefix(f: *const Form) Text {
        return if (f.tabs.len == 0) "" else f.tabs[f.shown].prefix;
    }

    fn step(f: *Form, by: i64, wrap: bool) void {
        var choices: [levels.len]m.Effort = undefined;
        var n: usize = 0;
        var at: ?usize = null;
        for (levels) |level| {
            if (!f.row().levels.contains(level)) continue;
            if (f.effort == level) at = n;
            choices[n] = level;
            n += 1;
        }
        if (n == 0) return;
        const i = at orelse {
            // Without a default, cycling left starts at the last level.
            const last = if (wrap) by < 0 else by > 0;
            f.effort = choices[if (last) n - 1 else 0];
            return;
        };
        f.effort = choices[if (wrap) List.cycle(i, n, by < 0) else @min(List.move(i, by), n - 1)];
    }

    pub fn move(f: *Form, by: i64) void {
        if (f.mode == .effort) return f.step(by, false);
        const was = f.picker.selected;
        f.picker.move(f.rows.len, by);
        if (was != f.picker.selected) f.reset();
    }

    pub fn target(f: *const Form, base: Hit.Target) Hit.Target {
        return base.scoped(.{ f.mode, f.effort }).named(f.row().model);
    }

    pub fn ready(f: *const Form) bool {
        return f.visible and f.row().disabled == null and f.effort != null;
    }

    pub fn pick(f: *Form, base: Hit.Target, t: Hit.Target) bool {
        if (!f.visible) return false;
        const current = f.target(base);
        const i = t.arg;
        switch (t.control) {
            .model => {
                if (f.mode == .effort or i >= f.rows.len or current.named(f.rows[i].model).id != t.id) return false;
                f.move(@as(i64, i) - @as(i64, @intCast(f.picker.selected)));
            },
            .tab => {
                if (i >= f.tabs.len or base.named(f.tabs[i].prefix).id != t.id) return false;
                f.show(i);
            },
            .effort => {
                if (current.id != t.id or i >= levels.len or !f.row().levels.contains(levels[i])) return false;
                f.effort = levels[i];
            },
            else => return false,
        }
        return true;
    }

    pub fn key(f: *Form, k: v.Key, pasted: bool) Action {
        if (pasted) return .none;
        if (f.mode == .embedded) {
            if (k.matchExact('g', .{ .ctrl = true })) return .cancel;
            if (k.codepoint == v.Key.tab or k.codepoint == v.Key.left or k.codepoint == v.Key.right) return .none;
        } else if (k.matchExact('c', .{ .ctrl = true })) return .cancel;
        if (f.tabs.len != 0) for ([_]usize{ 1, f.tabs.len - 1 }, [_]bool{ false, true }) |by, back| {
            if (k.matchExact(v.Key.tab, .{ .shift = back })) f.show((f.shown + by) % f.tabs.len);
        };
        if (!k.matchExact(k.codepoint, .{})) return .none;
        if (List.delta(k.codepoint, if (f.mode == .effort) levels.len else f.picker.list.page)) |by| {
            f.move(by);
        } else switch (k.codepoint) {
            v.Key.escape, 'q' => return .cancel,
            v.Key.home => f.move(-@as(i64, @intCast(f.rows.len + levels.len))),
            v.Key.end => f.move(@intCast(f.rows.len + levels.len)),
            '[', v.Key.left => f.step(-1, true),
            ']', v.Key.right => f.step(1, true),
            v.Key.enter, 's' => {
                if (!f.ready()) return .none;
                if (k.codepoint == v.Key.enter) return .accept;
                if (f.mode != .embedded) return .session;
            },
            else => {},
        }
        return .none;
    }

    pub fn warning(f: *const Form, words: *const Words) Text {
        if (f.row().disabled) |reason| return switch (reason) {
            .budget => words.budget,
        };
        return if (f.effort == null and f.rows.len != 0) words.required else "";
    }

    fn drawLevels(f: *const Form, a: A, pal: *const theme.Palette, w: v.Window, y: u16, words: *const Words, hits: ?*Hit.Map, base: Hit.Target) !void {
        var x = pal.write(w, y, kit.item_x, kit.glyph.effort, .{ .fg = pal.accent });
        var labels: [levels.len]struct { text: Text, i: usize } = undefined;
        var n: usize = 0;
        var at: usize = 0;
        var used: u16 = 0; // through the chosen level
        var total: u16 = 0;
        for (levels, 0..) |level, i| {
            if (!f.row().levels.contains(level)) continue;
            const chosen = level == f.effort;
            const name = if (f.mode == .embedded and level == .none) words.none else @tagName(level);
            labels[n] = .{ .text = if (chosen) try a.print("[{s}]", .{name}) else name, .i = i };
            total += 2 + theme.width(labels[n].text);
            if (chosen) {
                at = n;
                used = total;
            }
            n += 1;
        }
        // Always show the chosen level; an ellipsis stands for those at the ends that do not fit.
        const more = 2 + theme.width(kit.glyph.ellipsis);
        const all = w.width -| x;
        const room = if (total <= all) all else all -| 2 * more;
        var from: usize = 0;
        while (used > room and from < at) : (from += 1) used -= 2 + theme.width(labels[from].text);
        if (from != 0) x = kit.dim(pal, w, y, x + 2, kit.glyph.ellipsis);
        for (labels[from..n], from..) |label, j| {
            const start = x + 2;
            const rest: u16 = if (j + 1 == n) 0 else more;
            if (theme.width(label.text) + rest > w.width -| start) {
                _ = kit.dim(pal, w, y, start, kit.glyph.ellipsis);
                return;
            }
            const chosen = levels[label.i] == f.effort;
            x = pal.write(w, y, start, label.text, .{ .fg = if (chosen) pal.focus else pal.subtle, .bold = chosen });
            if (hits) |map| map.add(w, y, start, x, .{ .codepoint = 0 }, f.target(base).pick(.effort, label.i));
        }
    }

    const tab_gap = 3;

    fn namesWidth(f: *const Form, a: A) !u16 {
        var n: u16 = 0;
        for (f.tabs, 0..) |tab, i| n +|= theme.width(try single(a, tab.label)) +| @as(u16, if (i == 0) 0 else tab_gap);
        return n;
    }

    /// The providers from column `left` of the title row. Always show the
    /// current name; an ellipsis stands for names at the ends that do not fit.
    fn drawTabs(f: *const Form, a: A, pal: *const theme.Palette, w: v.Window, left: u16, words: *const Words, hits: ?*Hit.Map) !void {
        const more = kit.glyph.ellipsis;
        const all = w.width -| left;
        const room = if (try f.namesWidth(a) <= all) all else all -| 2 * (tab_gap + 1);
        const cells = try a.alloc(Text, f.tabs.len);
        for (f.tabs, cells) |tab, *cell| cell.* = try kit.cut(a, try single(a, tab.label), room);
        var first = f.shown;
        var used = theme.width(cells[first]);
        while (first > 0) : (first -= 1) {
            used += tab_gap + theme.width(cells[first - 1]);
            if (used > room) break;
        }
        var x = left;
        if (first > 0) x = kit.dim(pal, w, 0, x, more) + 1;
        for (cells[first..], f.tabs[first..], first..) |cell, tab, i| {
            const rest: u16 = if (i + 1 == f.tabs.len) 0 else 2;
            if (theme.width(cell) + rest > w.width -| x) {
                _ = kit.dim(pal, w, 0, x - tab_gap + 1, more);
                return;
            }
            const end = pal.write(w, 0, x, cell, if (i == f.shown) .{ .fg = pal.focus, .bold = true } else .{ .fg = pal.subtle });
            if (i != f.shown) if (hits) |map| map.add(w, 0, x, end, .{ .codepoint = 0 }, (Hit.Target{}).named(tab.prefix).pick(.tab, i));
            x = end + tab_gap;
        }
        if (theme.width(words.providers) > w.width -| x) return;
        const end = kit.dim(pal, w, 0, x, words.providers);
        if (hits) |map| map.add(w, 0, x, end, .{ .codepoint = v.Key.tab }, f.target(.{}));
    }

    pub fn draw(f: *Form, a: A, pal: *const theme.Palette, w: v.Window, words: *const Words, hits: ?*Hit.Map, base: Hit.Target) !void {
        f.visible = false;
        if (w.height == 0 or (f.mode == .embedded and w.width < full_width)) return;
        if (f.mode == .effort) {
            try f.drawLevels(a, pal, w, 0, words, hits, base);
            f.visible = true;
            return;
        }
        if (w.height < 3) return;
        if (f.rows.len == 0) {
            const line = try a.print("{s}{s}{s}", .{ words.unlisted[0], f.prefix(), words.unlisted[1] });
            _ = kit.dim(pal, w, 0, kit.item_x, try kit.cut(a, line, w.width - kit.item_x));
            f.visible = true;
            return;
        }
        const page = @min(limit, w.height - 2, f.rows.len);
        f.picker.list.page = page;
        f.picker.sync(f.rows.len);
        const top = f.picker.list.top;
        var cells: [limit]Cells = undefined;
        var id_width: u16 = theme.width(words.title);
        var context_width = theme.width(words.context);
        var price_width = theme.width(words.prices);
        for (f.rows[top..][0..page], cells[0..page]) |r, *c| {
            var bare = r;
            bare.model = r.model[f.prefix().len..];
            c.* = try Cells.init(a, bare);
            context_width = @max(context_width, theme.width(c.window));
            price_width = @max(price_width, theme.width(c.price));
            id_width = @max(id_width, theme.width(c.id));
        }
        const title = if (f.tabs.len == 0) words.title else try a.print("{s}  {d}/{d}", .{ words.title, f.picker.selected + 1, f.rows.len });
        const gap: u16 = if (w.width >= 80) 4 else 2;
        const fixed = context_width + gap + kit.item_x;
        // Only a narrow list gives up the prices, before it cuts an ID on any page.
        const narrow = w.width < full_width;
        var need = @max(5, theme.width(title));
        if (narrow) for (f.rows) |r| {
            need = @max(need, theme.width(r.model[f.prefix().len..]));
        };
        const priced = !narrow or w.width -| (price_width + gap + fixed) >= need;
        const context_end = if (priced) w.width -| (price_width + gap) else w.width;
        const room = context_end -| fixed;
        if (room < 5) return;
        const context = w.child(.{ .width = context_end });
        id_width = @min(id_width, room);
        const heading: v.Style = .{ .fg = pal.muted };
        _ = pal.write(w, 0, kit.item_x, title, heading);
        _ = kit.flushRight(pal, context, 0, words.context, heading, 0);
        if (priced) _ = kit.flushRight(pal, w, 0, words.prices, heading, 0);
        var y: u16 = 1;
        for (cells[0..page], top..) |c, i| {
            const selected = i == f.picker.selected;
            if (hits) |map| map.item(w, y, false, f.target(base).named(f.rows[i].model).pick(.model, i));
            const bg = kit.listRow(pal, w, y, selected, .default);
            const style: v.Style = .{ .fg = if (selected) pal.focus else if (f.rows[i].disabled != null) pal.muted else pal.text, .bg = bg, .bold = selected };
            _ = pal.write(w, y, kit.item_x, try kit.cut(a, c.id, id_width), style);
            const subtle: v.Style = .{ .fg = pal.subtle, .bg = bg };
            // A narrow row leaves a note out rather than show less than eight columns of it.
            const note = try kit.cut(a, c.notes, room -| (id_width + gap));
            const scrap = narrow and note.ptr != c.notes.ptr and theme.width(note) < 8 + theme.width(kit.glyph.ellipsis);
            if (!scrap) _ = pal.write(w, y, kit.item_x + id_width + gap, note, subtle);
            _ = kit.flushRight(pal, context, y, c.window, subtle, 0);
            if (priced) _ = kit.flushRight(pal, w, y, c.price, subtle, 0);
            y += 1;
            if (selected) {
                try f.drawLevels(a, pal, w, y, words, hits, base);
                y += 1;
            }
        }
        f.visible = true;
    }
};

const Cells = struct {
    id: Text,
    notes: Text,
    window: Text,
    price: Text,

    fn init(a: A, r: Model.Row) !Cells {
        const n = r.context_window;
        return .{
            .id = try single(a, r.model),
            .notes = try single(a, r.notes orelse ""),
            .window = if (n == 0) "?" else if (n % 1000 == 0) try a.print("{d}k", .{n / 1000}) else try a.print("{d}", .{n}),
            .price = if (r.price) |p| try a.print("${s}/${s}", .{ try rate(a, p.input), try rate(a, p.output) }) else "?",
        };
    }
};

fn single(a: A, text: Text) !Text {
    const line = try Doc.single(a, text);
    var clean: std.ArrayList(u8) = .empty;
    var it = (try std.unicode.Utf8View.init(line)).iterator();
    var start: usize = 0;
    while (it.nextCodepointSlice()) |bytes| if (Model.unsafeCodepoint(try std.unicode.utf8Decode(bytes))) {
        try clean.appendSlice(a, line[start .. it.i - bytes.len]);
        try clean.append(a, '?');
        start = it.i;
    };
    if (start == 0) return line;
    try clean.appendSlice(a, line[start..]);
    return clean.items;
}

pub fn rate(a: A, n: u64) !Text {
    const scale = m.Price.scale;
    if (n % scale == 0) return a.print("{d}", .{n / scale});
    return std.mem.trimEnd(u8, try a.print("{d}.{d:0>9}", .{ n / scale, n % scale }), "0");
}

pub fn height(p: *const Panel) u16 {
    if (p.form.mode == .effort) return 8;
    // The largest provider decides, so that switching never resizes the panel.
    var n = p.form.rows.len;
    for (p.form.tabs) |tab| n = @max(n, tab.rows.len);
    return 10 + @as(u16, @intCast(@min(limit, n)));
}

pub fn render(p: *Panel, a: A, win: v.Window, pal: *const theme.Palette, strings: *const i18n.Strings, hits: ?*Hit.Map) !void {
    const words = &strings.picker;
    const f = &p.form;
    const effort = f.mode == .effort;
    pal.canvas(win);
    win.hideCursor();
    const w = kit.bottomPanel(win);
    const h = win.height;
    f.visible = false;
    // Never confirm without room for the key that does.
    const keys = kit.item_x + theme.width(words.save) + 2 + theme.width(words.cancel);
    if (w.width >= keys and h >= (if (effort) @as(u16, 8) else 11)) {
        try f.draw(a, pal, w.child(.{ .y_off = 3, .height = if (effort) 1 else h - 8 }), words, hits, .{});
    }
    if (!f.visible) {
        _ = pal.write(w, 0, kit.lead(w.width), words.small, .{ .fg = pal.warning });
        return;
    }
    kit.panelEdge(pal, win, 0, pal.border);
    const title = if (effort) words.level else if (f.tabs.len != 0) words.switch_model else try a.print("{s}  {d}/{d}", .{ words.switch_model, f.picker.selected + 1, f.rows.len });
    const narrow = w.width < full_width;
    const live = f.live;
    const name = try single(a, live.model);
    const level = if (live.effort) |e| @tagName(e) else "?";
    const names = !effort and f.tabs.len != 0;
    const running = try a.print("{s} ", .{words.running});
    var head: struct { Text, Text } = .{ title, running };
    var room: u16 = 0;
    // A narrow header gives up "In use:" before it cuts the running ID, then
    // the count and the title to show eight columns of it.
    for ([_]@TypeOf(head){ head, .{ title, "" }, .{ if (effort) title else words.switch_model, "" }, .{ "", "" } }, 0..) |parts, i| {
        head = parts;
        const taken = theme.width(parts[0]) + theme.width(parts[1]) + theme.width(kit.glyph.sep) + theme.width(level);
        room = w.width -| (kit.item_x + 2 + taken);
        if (!narrow or names or room >= @min(theme.width(name), if (i == 0) std.math.maxInt(u16) else @as(u16, 8))) break;
    }
    const end = pal.write(w, 1, kit.item_x, head[0], .{ .fg = pal.accent, .bold = true });
    const label = try a.print("{s}{s}" ++ kit.glyph.sep ++ "{s}", .{ head[1], try kit.cut(a, name, room), level });
    // The running model gives way to the names and their key.
    var used = end;
    if (names) {
        used +|= Form.tab_gap +| try f.namesWidth(a);
        const key = Form.tab_gap + theme.width(words.providers);
        if (used +| key <= w.width) used += key;
    }
    const edge = kit.flushRight(pal, w, 1, label, .{ .fg = pal.subtle }, used +| 2) orelse w.width + 2;
    if (names) try f.drawTabs(a, pal, w.child(.{ .y_off = 1, .width = edge - 2 }), end + Form.tab_gap, words, hits);
    const fits = w.width - kit.item_x;
    // Enter restarts Hanu here: always say so.
    const hint = if (effort) "" else if (f.row().gateway != null)
        (if (theme.width(words.other_provider) < fits) words.other_provider else words.restarts)
    else if (f.moved()) words.replay else "";
    if (theme.width(hint) < fits) _ = kit.dim(pal, w, h - 4, kit.item_x, hint);
    // A narrow notice also takes the blank row under it.
    const notice = switch (p.notice) {
        .none => f.warning(words),
        .text, .apply => |text| text,
        .refused => |r| try r.text(a, &strings.config.refusal),
        .not_default => blk: {
            // Two rows, less what a break at a space can leave empty.
            const space = if (narrow) 2 * fits - 12 else fits - 1;
            const suffix = if (theme.width(words.not_default) + @min(theme.width(name), 8) <= space)
                words.not_default
            else
                words.not_default_short;
            const shown = try kit.cut(a, name, space -| theme.width(suffix));
            break :blk if (shown.len == 0) suffix else try a.print("{s} {s}", .{ shown, suffix });
        },
    };
    const target = f.target(.{});
    const can_apply = f.ready() and !p.busy;
    if (notice.len != 0) {
        // Only fixed keycaps in the translated prompt, never model names.
        var caps: [2]struct { at: usize, cp: u21 } = undefined;
        var n: usize = 0;
        if (p.notice == .none and f.row().disabled == null and f.effort == null) {
            for ([_]Text{ kit.glyph.back, "→" }, [_]u21{ v.Key.left, v.Key.right }) |cap, cp| {
                caps[n] = .{ .at = std.mem.find(u8, notice, cap) orelse continue, .cp = cp };
                n += 1;
            }
        } else if (can_apply and (p.notice == .apply or p.notice == .not_default)) {
            if (std.mem.findLast(u8, notice, " s ")) |i| {
                caps[0] = .{ .at = i + 1, .cp = 's' };
                n = 1;
            }
        }
        var lines: Lines = .{ .text = notice, .cols = if (narrow) fits else std.math.maxInt(u16) };
        for ([_]u16{ h - 3, h - 2 }) |y| {
            const line = lines.next() orelse break;
            const right = pal.write(w, y, kit.item_x, line, .{ .fg = pal.warning });
            const map = hits orelse continue;
            const off = line.ptr - notice.ptr;
            for (caps[0..n]) |cap| {
                if (cap.at < off or cap.at >= off + line.len) continue;
                const x = kit.item_x + theme.width(line[0 .. cap.at - off]);
                if (x < right) map.add(w, y, x, x + 1, .{ .codepoint = cap.cp }, target);
            }
        }
    } else {
        var hints = kit.Footer.line(pal, win, h - 3, hits, target);
        if (!effort and f.rows.len > 1) hints.group(words.move, &.{ .{ .start = 0, .end = 1, .cp = v.Key.up }, .{ .start = 1, .cp = v.Key.down } });
        if (f.row().levels.count() > 1) hints.group(words.cycle, &.{ .{ .start = 0, .end = 1, .cp = v.Key.left }, .{ .start = 1, .cp = v.Key.right } });
        if (!effort and !p.busy) {
            hints.key('a', strings.config.add);
            if (f.rows.len != 0) hints.key('e', strings.config.modify);
        }
    }
    var footer = kit.Footer.initTarget(pal, win, h - 1, hits, target, v.Key.escape, words.cancel);
    if (can_apply) {
        footer.key(v.Key.enter, words.save);
        footer.key('s', words.session);
    }
}

pub fn request(p: *const Panel, a: A, save: bool) !Model.Choice {
    return .{
        .model = if (p.form.mode == .effort) null else try a.dupe(u8, p.form.row().model),
        .effort = p.form.effort.?,
        .versions = p.versions,
        .save = save,
    };
}

pub fn outcome(words: *const Words, save: bool, result: Model.Result) Text {
    if (!save) return words.applied;
    if (result.dir_sync_failed) return if (result.project) words.masked_sync else words.sync;
    if (result.launch_error) |err| {
        if (err == error.UnsupportedEffort and result.effort_flag) return if (result.project) words.masked_effort_flag else words.effort_flag;
        if (err == error.UnsupportedEffort) return if (result.project) words.masked_unsupported else words.unsupported;
        return if (result.project) words.masked_launch else words.launch;
    }
    if (result.project) return words.project;
    return if (result.flag) words.flag else words.saved;
}

const sample: Model.Row = .{
    .model = "atlas",
    .levels = .initMany(&.{ .low, .high }),
    .effort = .low,
    .price = .{ .input = 0, .output = 1 },
    .context_window = 128000,
    .context_budget = 0,
    .max_tokens = null,
    .notes = "\x1b[32m說明\u{202e}\nsecond line",
};

test "embedded form returns a draft to its host and never applies or saves" {
    const t = std.testing;
    var rows = [_]Model.Row{ sample, sample };
    rows[1].model = "other";
    var form = try Form.init(&rows, "atlas", "other", .high, .embedded);
    form.visible = true;
    try t.expectEqual(&rows[0], form.live);
    try t.expectEqual(1, form.picker.selected);
    // Even with tabs, Tab belongs to the host.
    form.group(&.{ .{ .prefix = "", .label = "one", .rows = rows[0..1] }, .{ .prefix = "", .label = "two", .rows = rows[1..] } });
    const Settings = @import("settings.zig");
    var host: Settings = .{ .tab = .config, .config = .{ .scope = .project, .rows = &.{.{ .key = "model", .source = "user", .value = "atlas" }} } };
    defer host.deinit();
    const next: v.Key = .{ .codepoint = ']' };
    try t.expectEqual(.scope, host.key(next, false).config);
    for ([_]v.Key{ .{ .codepoint = v.Key.tab }, .{ .codepoint = v.Key.tab, .mods = .{ .shift = true } }, .{ .codepoint = v.Key.left }, .{ .codepoint = v.Key.right } }, [_]Settings.Tab{ .usage, .config, .status, .config }) |k, tab| {
        try t.expectEqual(.none, form.key(k, false));
        try t.expectEqual(m.Effort.high, form.effort);
        _ = host.key(k, false);
        try t.expectEqual(tab, host.tab);
    }
    try t.expectEqual(1, form.shown);
    try t.expectEqual(.project, host.config.scope);
    try t.expectEqual(.none, form.key(.{ .codepoint = ']' }, false));
    try t.expectEqual(m.Effort.low, form.effort);
    try t.expectEqual(.accept, form.key(.{ .codepoint = v.Key.enter }, false));
    try t.expectEqual(.none, form.key(.{ .codepoint = 's' }, false));
    try t.expectEqual(.none, form.key(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, false));
    try t.expectEqual(.cancel, form.key(.{ .codepoint = 'g', .mods = .{ .ctrl = true } }, false));
}

test "the running effort is not chosen again when the next launch lacks it" {
    const t = std.testing;
    var rows = [_]Model.Row{ sample, sample };
    rows[0].effort = .max;
    rows[1].model = "other";
    var form = try Form.init(&rows, "atlas", "atlas", .max, .model);
    try t.expect(form.effort == null and form.live.effort == .max);
    form.move(1);
    form.move(-1);
    try t.expect(form.effort == null);
}

test "exact price, sanitized notes and required effort; confirmations require visible choices" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c = try Cells.init(a, sample);
    try t.expectEqualStrings("說明?", c.notes);
    var bare = sample;
    bare.notes = null;
    try t.expectEqualStrings("", (try Cells.init(a, bare)).notes);
    try t.expectEqualStrings("$0/$0.000000001", c.price);
    try t.expectEqualStrings("128k", c.window);
    try t.expectEqualStrings("18446744073.709551615", try rate(a, std.math.maxInt(u64)));
    var form = try Form.init(&.{sample}, "atlas", "atlas", null, .model);
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    form.visible = true;
    try t.expectEqual(.none, form.key(enter, false));
    _ = form.key(.{ .codepoint = v.Key.left }, false);
    try t.expectEqual(m.Effort.high, form.effort);
    try t.expectEqual(.none, form.key(.{ .codepoint = v.Key.enter, .mods = .{ .shift = true } }, false));
    try t.expectEqual(.none, form.key(.{ .codepoint = 's', .mods = .{ .alt = true } }, false));
    try t.expectEqual(.none, form.key(enter, true));
    try t.expectEqual(.accept, form.key(enter, false));
    form.visible = false;
    try t.expectEqual(.none, form.key(enter, false));
    try t.expectEqual(.none, form.key(.{ .codepoint = 's' }, false));
}

test "picker launch failures distinguish a live change from a project mask" {
    const words = &i18n.of(.en).picker;
    const installed: Model.Result = .{ .install = .{ .model = "atlas", .effort = .high, .context_window = 128000, .context_budget = 0 }, .launch_error = error.InvalidConfig };
    try std.testing.expectEqualStrings("Saved; applied; cannot start with these settings", outcome(words, true, installed));
}

test "picker masked launch failures do not assume the project supplied the effort" {
    const words = &i18n.of(.en).picker;
    var masked: Model.Result = .{ .install = null, .project = true, .launch_error = error.InvalidConfig };
    try std.testing.expectEqualStrings("Saved; session unchanged; cannot start here", outcome(words, true, masked));
    masked.launch_error = error.UnsupportedEffort;
    try std.testing.expectEqualStrings("Saved; session unchanged; effort unsupported here", outcome(words, true, masked));
}
