//! The grouped list and the selected field share one frame. Only the list
//! scrolls away from focus; errors and actions stay above the bottom inset.
const std = @import("std");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const cells = @import("../cells.zig");
const kit = @import("../ui.zig");
const theme = @import("../theme.zig");
const Doc = @import("../render_text.zig");
const Viewer = @import("text_viewer.zig");
const connection = @import("connection_view.zig");
const Config = @import("config.zig");
const Text = []const u8;
const A = std.mem.Allocator;
const Words = i18n.Strings.Config;
const Palette = theme.Palette;
const list_width = 48;
const list_top = 4;

fn labelFor(w: *const Words, r: Config.Row) Text {
    if (r.is("provider")) return w.provider;
    if (r.is("api_key")) return w.key_action;
    return r.key;
}

fn sourceLabel(w: *const Words, source: Text) Text {
    inline for (@typeInfo(@TypeOf(w.sources)).@"struct".field_names) |name| {
        if (std.mem.eql(u8, name, source)) return @field(w.sources, name);
    }
    return source; // File names stay literal.
}

fn display(a: A, words: *const i18n.Strings, row: Config.Row, text: Text) !Text {
    const w = &words.config;
    if (std.mem.eql(u8, text, "0")) {
        if (row.is("context_window")) return w.zero_window;
        if (row.is("context_budget")) return w.zero_budget;
        if (row.is("background.max_tasks") or row.is("background.auto_limit")) return w.zero_limit;
    }
    if (row.is("background.archive_max") or row.is("background.archive_total")) {
        // A target can already include a unit. Effective values are decimal bytes.
        const n = std.fmt.parseUnsigned(u64, text, 10) catch return Doc.single(a, text);
        return cells.exactBytes(a, n);
    }
    return Doc.single(a, connection.valueLabel(words, row, text));
}

fn message(c: *const Config, a: A, w: *const Words) !Text {
    if (c.busy) return w.busy;
    switch (c.notice) {
        .none => {},
        inline else => |note| return @field(w, @tagName(note)),
    }
    if (c.rows.len == 0) return w.read_failed;
    const row = c.current();
    if (c.mode == .review) for (c.rows) |pending| {
        if (pending.pending() and pending.collection and !pending.is("skills_dirs")) return w.plaintext;
    };
    if (row.env) |name| return a.print("{s} {s}", .{ w.env, name });
    if (row.user_only and c.scope == .project) return w.user_only;
    if (row.locked(c.scope)) return w.read_only;
    if (row.is("api_key")) return w.key_hint;
    if (row.is("tui")) return w.fallback;
    if (c.mode != .list and row.collection and !row.is("skills_dirs")) return w.plaintext;
    return "";
}

pub fn render(c: *Config, a: A, win: v.Window, pal: *const Palette, lang: i18n.Language) !void {
    const words = i18n.of(lang);
    switch (c.mode) {
        .list, .form, .entry, .collection, .review => {},
        else => return connection.render(c, a, win, pal, words),
    }
    const w = &words.config;
    const x = kit.marginAt(win.width);
    const body = theme.strip(kit.panel(win), x, win.width);
    const bottom = win.height - 1;
    const keys: []const Text = if (c.rows.len == 0 or c.busy) &.{words.settings.switch_tab} else switch (c.mode) {
        .list => if (c.current().locked(c.scope)) &.{ w.check, words.settings.switch_tab } else if (Config.Connection.special(c.current())) &.{ w.edit, w.check, words.settings.switch_tab } else &.{ w.edit, w.reset, w.check, words.settings.switch_tab },
        .form => &.{ w.stage, w.back, if (c.current().choices.len == 0) w.move else if (c.current().boolean()) w.toggle else w.cycle },
        .collection => if (c.current().is("skills_dirs")) &.{ w.add, w.modify, w.remove, w.reorder, w.back } else &.{ w.add, w.modify, w.remove, w.back },
        .entry => &.{ w.stage, w.back, w.navigate, w.move },
        .review => &.{ w.save, w.back },
        else => unreachable,
    };
    var n = keys.len;
    while (n > 0 and kit.hintWidth(keys[0..n]) + 2 + theme.width(words.settings.close) > body.width) n -= 1;
    kit.footer(pal, win, bottom, keys[0..n], &.{words.settings.close});
    if (bottom < 2) return;
    const split = win.width >= 96;
    const details = if (split) theme.strip(body, list_width + 3, body.width) else body;
    const note = try message(c, a, w);
    const wide_note = theme.width(note) > details.width;
    _ = pal.write(if (wide_note) body else details, bottom - 1, 0, note, .{ .fg = if (c.notice == .saved) pal.success else pal.warning });
    if (bottom <= 3 or c.rows.len == 0) return;
    const scope = w.scopes[@backingInt(c.scope)];
    var end = pal.write(body, 2, 0, try a.print("{s}{s}", .{ w.scope, scope }), .{ .fg = pal.accent, .bold = true });
    if (c.count() != 0) {
        end = kit.separator(pal, body, 2, end, .default);
        end = pal.write(body, 2, end, try a.print("{s}{d}", .{ w.pending, c.count() }), .{ .fg = pal.warning });
    }
    const hint = switch (c.mode) {
        .list => if (c.count() == 0) w.switch_scope else "",
        .form, .entry => words.settings.switch_tab,
        .collection => w.back,
        .review => w.review,
        else => unreachable,
    };
    _ = kit.flushRight(pal, body, 2, hint, .{ .fg = pal.subtle }, end +| 2);
    if (bottom <= list_top + 1) return;
    const room = bottom - list_top - 1;
    const stacked: u16 = switch (c.mode) {
        .entry => if (room >= 16 and c.fields() == 4) 12 else 10,
        .form, .review, .collection => 8,
        .list => 6,
        else => unreachable,
    };
    const detail_height = if (split) room else @min(room, stacked);
    const list_height = if (split) room + @as(u16, @intFromBool(!wide_note)) else room -| (detail_height + 1);
    if (list_height > 0) {
        const list = win.child(.{ .width = if (split) list_width + 2 * x else win.width });
        try rows(c, a, list, list_height, x, pal, words);
    }
    try detail(c, a, details, bottom - 1 - detail_height, detail_height, pal, words);
}

fn headingRows(c: *const Config, i: usize) usize {
    if (c.mode == .review) return 0;
    if (i == 0) return 1;
    return if (c.rows[i - 1].group != c.rows[i].group) 2 else 0;
}

fn rows(c: *Config, a: A, gutter: v.Window, height: u16, x: u16, pal: *const Palette, words: *const i18n.Strings) !void {
    const w = &words.config;
    const win = kit.panel(gutter);
    const review = c.mode == .review;
    const list = if (review) &c.review.list else &c.list;
    list.page = height;
    var total: usize = 0;
    var selected: usize = 0;
    for (c.rows, 0..) |r, i| {
        if (review and !r.pending()) continue;
        total += headingRows(c, i);
        if (i == c.selected) selected = total;
        total += 1;
    }
    if (review) {
        c.review.sync(total);
    } else {
        const heading = height > 1 and headingRows(c, c.selected) != 0;
        list.fit(total, selected - @intFromBool(heading), selected + 1);
    }
    const width = win.width -| x;
    var pos: usize = 0;
    for (c.rows, 0..) |r, i| {
        if (review and !r.pending()) continue;
        const heading = headingRows(c, i);
        if (heading != 0) {
            pos += heading;
            if (list.at(pos - 1, list_top)) |y| _ = pal.write(win, y, x, w.groups[@backingInt(r.group)], .{ .fg = pal.accent, .bold = true });
        }
        const on = if (review) c.review.selected == pos else c.selected == i;
        const line = list.at(pos, list_top);
        pos += 1;
        const y = line orelse continue;
        const bg = kit.listRow(pal, win, y, on, .default);
        const start = x +| @min(width / 2, 24);
        const stop = win.width -| 11;
        const name = labelFor(w, r);
        const label = if (r.pending()) try a.print("* {s}", .{name}) else name;
        const key_width = if (width >= 32) start - x - 1 else width;
        _ = pal.write(win, y, x, try kit.cut(a, label, key_width), .{ .fg = if (r.pending()) pal.warning else if (r.locked(c.scope)) pal.subtle else pal.text, .bold = on, .bg = bg });
        if (width < 32) continue;
        const value = if (r.collection)
            try a.print("{d} {s}", .{ r.effective_count, if (r.effective_count == 1) w.item else w.items })
        else
            try display(a, words, r, r.value);
        _ = pal.write(win, y, start, try kit.cut(a, value, stop -| start), .{ .fg = pal.text, .bg = bg });
        _ = kit.flushRight(pal, win, y, sourceLabel(w, r.source), .{ .fg = pal.subtle, .bg = bg }, stop);
    }
    if (x == 0) return;
    var port = Viewer.viewport(gutter, height, total, x);
    port.top = list.top;
    port.y = list_top;
    if (port.thumb()) |thumb| {
        for (thumb.y..thumb.y + thumb.len) |y| _ = pal.write(gutter, @intCast(y), port.bar(), kit.glyph.scrollbar, .{ .fg = pal.muted });
    }
}

fn detail(c: *Config, a: A, win: v.Window, top: u16, height: u16, pal: *const Palette, words: *const i18n.Strings) !void {
    const w = &words.config;
    const row = c.current();
    const timing = if (row.is("language") or row.is("theme")) w.live else if (row.is("tui")) w.next_start else w.next;
    const end = pal.write(win, top, 0, labelFor(w, row), .{ .fg = pal.accent, .bold = true });
    _ = kit.flushRight(pal, win, top, timing, .{ .fg = pal.subtle }, end +| 1);
    if (height < 2) return;
    if (Config.Connection.special(row)) {
        const state = &c.net.state;
        const key = row.is("api_key");
        const names = if (key) [_]Text{ words.settings.source, w.variable, w.file } else [_]Text{ w.provider, "model", "base_url" };
        const vals = if (key) [_]Text{ try connection.keySource(a, words, state), state.variable, "~/.config/hanu/credentials" } else [_]Text{ row.value, state.model, if (state.mask_url) "*****" else state.base };
        var col: u16 = 0;
        for (names) |name| col = @max(col, theme.width(name) + 2);
        for (names, vals, 0..) |name, val, i| {
            if (i + 2 >= height) break;
            const y = top + 2 + @as(u16, @intCast(i));
            _ = pal.write(win, y, 0, name, .{ .fg = pal.subtle });
            _ = pal.write(win, y, col, try kit.cut(a, val, win.width -| col), .{ .fg = pal.text });
        }
        return;
    }
    if (c.mode == .collection or c.mode == .entry) return collection(c, a, win, top + 1, height - 1, pal, w);
    const limit = top + height;
    var y = top + 1;
    const control = c.mode == .form;
    const last = if (control) limit - 1 else limit;
    const target = if (row.target) |text| try display(a, words, row, text) else w.inherits;
    const overridden = row.target != null and !std.mem.eql(u8, @tagName(c.scope), row.source);
    const label_source = sourceLabel(w, row.source);
    const source = if (overridden) try a.print("{s} ({s})", .{ label_source, w.overridden }) else label_source;
    const labels = [_]Text{ w.before, w.target, w.effective, words.settings.source };
    const values = [_]Text{ if (row.original) |s| try display(a, words, row, s) else w.inherits, target, try display(a, words, row, row.value), source };
    var longest: u16 = 0;
    for (labels) |label| longest = @max(longest, theme.width(label));
    for (labels, values, 0..) |label, val, i| {
        if (i == 0 and !row.pending()) continue;
        if (y >= last) break;
        _ = pal.write(win, y, 0, label, .{ .fg = pal.subtle });
        _ = pal.write(win, y, longest + 2, val, .{ .fg = if (i == 1 and row.pending()) pal.warning else pal.text });
        y += 1;
    }
    if (!control) return;
    if (y + 2 < limit) y += 1;
    if (row.choices.len == 0) {
        pal.bar(win, y, pal.composer_bg);
        const text = c.field.visible(win.width);
        const caret = c.field.cursor - (c.field.len - text.len);
        _ = pal.write(win, y, 0, text, .{ .fg = pal.text, .bg = pal.composer_bg });
        win.showCursor(theme.width(text[0..caret]), y);
        return;
    }
    c.choice.list.page = limit - y;
    c.choice.sync(row.choices.len);
    for (row.choices, 0..) |item, i| {
        const line = c.choice.list.at(i, y) orelse continue;
        const active = c.choice.selected == i;
        const bg = if (active) pal.selection_bg else v.Color.default;
        if (active) pal.bar(win, line, bg);
        const label = if (row.is("language")) switch (std.meta.stringToEnum(i18n.Language, item).?) {
            .en => "English",
            .@"zh-TW" => "繁體中文",
            .@"zh-CN" => "简体中文",
        } else connection.valueLabel(words, row, item);
        _ = pal.write(win, line, 0, label, .{ .fg = if (active) pal.focus else pal.text, .bg = bg, .bold = active });
    }
}

fn collection(c: *Config, a: A, win: v.Window, top: u16, height: u16, pal: *const Palette, w: *const Words) !void {
    const row = c.current();
    if (c.mode == .entry) {
        const labels: []const Text = switch (c.fields()) {
            1 => &.{w.path},
            2 => &.{ w.name, w.header_value },
            else => &.{ w.name, w.command, w.bindings, w.args },
        };
        // Drop the gaps before scrolling any field out of view.
        const spaced = height >= 3 * labels.len - 1;
        const slots = @max(1, height / 2);
        const first = c.focus + 1 -| slots;
        var y = top;
        for (labels[first..], first..) |label, i| {
            if (spaced and i != first) y += 1;
            const active = i == c.focus;
            const hidden = i > 0 and i == labels.len - 1;
            if (height >= 2) {
                const end = pal.write(win, y, 0, label, .{ .fg = if (active) pal.accent else pal.subtle });
                if (hidden and c.operation == .edit and !c.require_secret) _ = kit.flushRight(pal, win, y, w.keep, .{ .fg = pal.subtle }, end +| 1);
                y += 1;
            }
            const bg = if (active) pal.composer_bg else v.Color.default;
            if (active) pal.bar(win, y, bg);
            if (hidden) {
                const mask = c.hidden.mask(win.width);
                _ = pal.write(win, y, 0, mask.text, .{ .fg = pal.text, .bg = bg });
                if (active) win.showCursor(mask.caret, y);
            } else {
                const line = switch (i) {
                    0 => &c.field,
                    1 => &c.command,
                    else => &c.bindings,
                };
                const text = if (active) line.visible(win.width) else line.text();
                _ = pal.write(win, y, 0, text, .{ .fg = pal.text, .bg = bg });
                if (active) win.showCursor(theme.width(text[0 .. line.cursor - (line.len - text.len)]), y);
            }
            y += 1;
            if (y + 1 >= top + height) break;
        }
        return;
    }
    if (row.entries.len == 0) {
        _ = pal.write(win, top, 0, w.no_entries, .{ .fg = pal.subtle });
        return;
    }
    c.items.list.page = height;
    c.items.sync(row.entries.len);
    for (row.entries, 0..) |entry, i| {
        const y = c.items.list.at(i, top) orelse continue;
        const active = i == c.items.selected;
        const bg = if (active) pal.selection_bg else v.Color.default;
        if (active) pal.bar(win, y, bg);
        const prefix = if (entry.missing()) "! " else "";
        const name = try Doc.single(a, entry.name);
        const text = if (row.is("skills_dirs")) try a.print("{d}. {s}", .{ i + 1, name }) else if (row.is("extra_headers")) try a.print("{s}{s}: *****", .{ prefix, name }) else try a.print("{s}{s}  stdio  {s}  {s}", .{ prefix, name, if (entry.args or entry.secret != null) "*****" else "", entry.bindings });
        _ = pal.write(win, y, 0, try kit.cut(a, text, win.width), .{ .fg = if (entry.missing()) pal.warning else pal.text, .bg = bg, .bold = active });
    }
}
