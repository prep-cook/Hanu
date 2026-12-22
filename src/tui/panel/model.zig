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
const i18n = @import("../i18n.zig");
const Words = i18n.Strings.Picker;
const Panel = @This();
const A = std.mem.Allocator;
const Text = []const u8;
const levels = std.enums.values(m.Effort);
const limit = 6;

arena: std.heap.ArenaAllocator,
versions: [4]?[32]u8,
form: Form,
unlisted: ?Text = null,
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
pub const Action = enum { none, cancel, accept, session, review, outer };

pub const Form = struct {
    rows: []const Model.Row,
    live: usize,
    mode: Mode,
    picker: Picker = .{ .list = .{ .page = limit } },
    effort: ?m.Effort,
    visible: bool = false,

    pub fn init(rows: []const Model.Row, live: Text, draft: Text, effort: ?m.Effort, mode: Mode) !Form {
        var f: Form = .{ .rows = rows, .mode = mode, .live = try index(rows, live), .effort = effort };
        f.picker.selected = if (mode == .effort) f.live else try index(rows, draft);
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
        return f.rows[f.picker.selected];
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
        const delta = if (by < 0) n - 1 else 1;
        f.effort = choices[if (wrap) (i + delta) % n else @min(List.move(i, by), n - 1)];
    }

    pub fn move(f: *Form, by: i64) void {
        if (f.mode == .effort) return f.step(by, false);
        const was = f.picker.selected;
        f.picker.move(f.rows.len, by);
        if (was != f.picker.selected) f.effort = f.row().effort;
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
            if (k.matchExact('s', .{ .ctrl = true })) return .review;
            if (k.codepoint == v.Key.tab or k.codepoint == v.Key.left or k.codepoint == v.Key.right) return .outer;
        } else if (k.matchExact('c', .{ .ctrl = true })) return .cancel;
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
            .restart => words.restart,
            .budget => words.budget,
        };
        return if (f.effort == null) words.required else "";
    }

    fn drawLevels(f: *const Form, a: A, pal: *const theme.Palette, w: v.Window, y: u16, words: *const Words, hits: ?*Hit.Map, base: Hit.Target) !void {
        var x = pal.write(w, y, kit.item_x, kit.glyph.effort, .{ .fg = pal.accent });
        for (levels, 0..) |level, i| {
            if (!f.row().levels.contains(level)) continue;
            const chosen = level == f.effort;
            const name = if (f.mode == .embedded and level == .none) words.none else @tagName(level);
            const label = if (chosen) try a.print("[{s}]", .{name}) else name;
            const start = x + 2;
            if (theme.width(label) > w.width -| start) break;
            x = pal.write(w, y, start, label, .{ .fg = if (chosen) pal.focus else pal.subtle, .bold = chosen });
            if (hits) |map| map.add(w, y, start, x, .{ .codepoint = 0 }, f.target(base).pick(.effort, i));
        }
    }

    /// The heading and the inserted effort line do not count toward the page.
    pub fn draw(f: *Form, a: A, pal: *const theme.Palette, w: v.Window, words: *const Words, hits: ?*Hit.Map, base: Hit.Target) !void {
        f.visible = false;
        if (w.width < 56 or w.height == 0) return;
        if (f.mode == .effort) {
            try f.drawLevels(a, pal, w, 0, words, hits, base);
            f.visible = true;
            return;
        }
        if (w.height < 3) return;
        const page = @min(limit, w.height - 2, f.rows.len);
        f.picker.list.page = page;
        f.picker.sync(f.rows.len);
        const top = f.picker.list.top;
        var cells: [limit]Cells = undefined;
        var id_width: u16 = theme.width(words.title);
        var context_width = theme.width(words.context);
        var price_width = theme.width(words.prices);
        for (f.rows[top..][0..page], cells[0..page]) |r, *c| {
            c.* = try Cells.init(a, r);
            context_width = @max(context_width, theme.width(c.window));
            price_width = @max(price_width, theme.width(c.price));
            id_width = @max(id_width, theme.width(c.id));
        }
        const gap: u16 = if (w.width >= 80) 4 else 2;
        const context_end = w.width -| (price_width + gap);
        const room = context_end -| (context_width + gap + kit.item_x);
        if (room < 5) return;
        const context = w.child(.{ .width = context_end });
        id_width = @min(id_width, room);
        const heading: v.Style = .{ .fg = pal.muted };
        _ = pal.write(w, 0, kit.item_x, words.title, heading);
        _ = kit.flushRight(pal, context, 0, words.context, heading, 0);
        _ = kit.flushRight(pal, w, 0, words.prices, heading, 0);
        var y: u16 = 1;
        for (cells[0..page], top..) |c, i| {
            const selected = i == f.picker.selected;
            if (hits) |map| map.item(w, y, false, f.target(base).named(f.rows[i].model).pick(.model, i));
            const bg = kit.listRow(pal, w, y, selected, .default);
            const style: v.Style = .{ .fg = if (selected) pal.focus else if (f.rows[i].disabled != null) pal.muted else pal.text, .bg = bg, .bold = selected };
            _ = pal.write(w, y, kit.item_x, try kit.cut(a, c.id, id_width), style);
            const subtle: v.Style = .{ .fg = pal.subtle, .bg = bg };
            if (room > id_width + gap) _ = pal.write(w, y, kit.item_x + id_width + gap, try kit.cut(a, c.notes, room - id_width - gap), subtle);
            _ = kit.flushRight(pal, context, y, c.window, subtle, 0);
            _ = kit.flushRight(pal, w, y, c.price, subtle, 0);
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
    while (it.nextCodepointSlice()) |bytes| switch (try std.unicode.utf8Decode(bytes)) {
        0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069, 0x273b => {
            try clean.appendSlice(a, line[start .. it.i - bytes.len]);
            try clean.append(a, '?');
            start = it.i;
        },
        else => {},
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
    return if (p.form.mode == .effort) 8 else 10 + @as(u16, @intCast(@min(limit, p.form.rows.len)));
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
    if (h >= (if (effort) @as(u16, 8) else 11)) {
        try f.draw(a, pal, w.child(.{ .y_off = 3, .height = if (effort) 1 else h - 8 }), words, hits, .{});
    }
    if (!f.visible) {
        _ = pal.write(w, 0, kit.lead(w.width), words.small, .{ .fg = pal.warning });
        return;
    }
    kit.panelEdge(pal, win, 0, pal.border);
    const title = if (effort) words.level else try a.print("{s}  {d}/{d}", .{ words.switch_model, f.picker.selected + 1, f.rows.len });
    const end = pal.write(w, 1, kit.item_x, title, .{ .fg = pal.accent, .bold = true });
    const live = f.rows[f.live];
    const name = try single(a, live.model);
    const level = if (live.effort) |e| @tagName(e) else "?";
    const fixed = theme.width(words.running) + 1 + theme.width(kit.glyph.sep) + theme.width(level);
    const id = try kit.cut(a, name, w.width -| (end + 2 + fixed));
    const label = try a.print("{s} {s}" ++ kit.glyph.sep ++ "{s}", .{ words.running, id, level });
    _ = kit.flushRight(pal, w, 1, label, .{ .fg = pal.subtle }, end + 2);
    const hint = if (effort) "" else if (f.row().gateway != null) words.other_provider else if (f.picker.selected != f.live) words.replay else if (p.unlisted) |provider|
        try a.print("{s}{s}{s}{s}{s}", .{ words.unlisted[0], provider, words.unlisted[1], provider, words.unlisted[2] })
    else
        "";
    if (theme.width(hint) + kit.item_x < w.width) _ = kit.dim(pal, w, h - 4, kit.item_x, hint);
    const notice = switch (p.notice) {
        .none => f.warning(words),
        .text, .apply => |text| text,
        .refused => |r| try r.text(a, &strings.config.refusal),
        .not_default => blk: {
            const room = w.width - kit.item_x - 1;
            const suffix = if (theme.width(words.not_default) + @min(theme.width(name), 8) <= room)
                words.not_default
            else
                words.not_default_short;
            break :blk try a.print("{s} {s}", .{ try kit.cut(a, name, room -| theme.width(suffix)), suffix });
        },
    };
    const target = f.target(.{});
    const can_apply = f.ready() and !p.busy;
    if (notice.len != 0) {
        const right = pal.write(w, h - 3, kit.item_x, notice, .{ .fg = pal.warning });
        if (hits) |map| {
            if (p.notice == .none and f.row().disabled == null and f.effort == null) {
                // Only fixed keycaps in the translated prompt, never model names.
                for ([_]Text{ "←", "→" }, [_]u21{ v.Key.left, v.Key.right }) |cap, cp| {
                    const index = std.mem.find(u8, words.required, cap) orelse continue;
                    const x = kit.item_x + theme.width(words.required[0..index]);
                    if (x < right) map.add(w, h - 3, x, x + 1, .{ .codepoint = cp }, target);
                }
            } else if (can_apply and (p.notice == .apply or p.notice == .not_default)) {
                if (std.mem.findLast(u8, notice, " s ")) |index| {
                    const x = kit.item_x + theme.width(notice[0 .. index + 1]);
                    if (x < right) map.add(w, h - 3, x, x + 1, .{ .codepoint = 's' }, target);
                }
            }
        }
    } else {
        var hints = kit.Footer.line(pal, win, h - 3, hits, target);
        if (!effort and f.rows.len > 1) hints.group(words.move, &.{ .{ .start = 0, .end = 1, .cp = v.Key.up }, .{ .start = 1, .cp = v.Key.down } });
        if (f.row().levels.count() > 1) hints.group(words.cycle, &.{ .{ .start = 0, .end = 1, .cp = v.Key.left }, .{ .start = 1, .cp = v.Key.right } });
        if (!effort and !p.busy) {
            hints.key('a', strings.config.add);
            hints.key('e', strings.config.modify);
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
    try t.expectEqual(0, form.live);
    try t.expectEqual(1, form.picker.selected);
    const Settings = @import("settings.zig");
    var host: Settings = .{ .tab = .config, .config = .{ .scope = .project, .rows = &.{.{ .key = "model", .source = "user", .value = "atlas" }} } };
    defer host.deinit();
    const next: v.Key = .{ .codepoint = ']' };
    try t.expectEqual(.scope, host.key(next, false).config);
    for ([_]v.Key{ .{ .codepoint = v.Key.tab }, .{ .codepoint = v.Key.tab, .mods = .{ .shift = true } }, .{ .codepoint = v.Key.left }, .{ .codepoint = v.Key.right } }, [_]Settings.Tab{ .usage, .config, .status, .config }) |k, tab| {
        try t.expectEqual(.outer, form.key(k, false));
        _ = host.key(k, false);
        try t.expectEqual(tab, host.tab);
    }
    try t.expectEqual(.project, host.config.scope);
    try t.expectEqual(.none, form.key(.{ .codepoint = ']' }, false));
    try t.expectEqual(m.Effort.low, form.effort);
    try t.expectEqual(.accept, form.key(.{ .codepoint = v.Key.enter }, false));
    try t.expectEqual(.none, form.key(.{ .codepoint = 's' }, false));
    try t.expectEqual(.review, form.key(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, false));
    try t.expectEqual(.cancel, form.key(.{ .codepoint = 'g', .mods = .{ .ctrl = true } }, false));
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
    try std.testing.expectEqualStrings("Saved and applied. Can't start here with these settings.", outcome(words, true, installed));
}

test "picker masked launch failures do not assume the project supplied the effort" {
    const words = &i18n.of(.en).picker;
    var masked: Model.Result = .{ .install = null, .project = true, .launch_error = error.InvalidConfig };
    try std.testing.expectEqualStrings("Saved. Session unchanged. Hanu cannot start here.", outcome(words, true, masked));
    masked.launch_error = error.UnsupportedEffort;
    try std.testing.expectEqualStrings("Saved. Session unchanged. Effort blocks startup here.", outcome(words, true, masked));
}
