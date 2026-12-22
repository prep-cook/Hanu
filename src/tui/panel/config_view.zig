//! The grouped list and the selected field share one frame. Only the list
//! scrolls away from focus; errors and actions stay above the bottom inset.
const std = @import("std");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const cells = @import("../cells.zig");
const Hit = @import("../hit.zig");
const kit = @import("../ui.zig");
const theme = @import("../theme.zig");
const Doc = @import("../render_text.zig");
const Viewport = @import("../selection.zig").Viewport;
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
    if (r.is(Config.Connection.add_row)) return w.add_provider;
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
        .repair => return c.repair.text(a, &w.refusal),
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
    if (c.mode != .list and row.collection and !row.is("skills_dirs")) return w.plaintext;
    return "";
}

fn footer(f: *kit.Footer, c: *const Config, words: *const i18n.Strings) void {
    const w = &words.config;
    if (c.rows.len == 0) return f.tabHint(words.settings.switch_tab);
    const r = c.current();
    switch (c.mode) {
        .list => {
            if (!c.busy and !r.locked(c.scope)) {
                f.key(v.Key.enter, w.edit);
                if (if (Config.Connection.gatewayRow(r)) r.pending() else !Config.Connection.special(r) and r.target != null) f.key('r', w.reset);
            }
            if (!c.busy and c.count() != 0) f.add(Config.review_key, w.check);
            f.tabHint(words.settings.switch_tab);
        },
        .review => {
            if (!c.busy) f.key(v.Key.enter, w.save);
            f.add(Config.back_key, w.back);
        },
        .form, .entry => {
            if (c.canFocus()) f.key(v.Key.enter, w.stage);
            f.add(Config.back_key, w.back);
            if (!c.canFocus()) return;
            if (c.mode == .entry and c.fields() > 1) f.vertical(w.navigate);
            if (r.choices.len == 0) {
                f.group(w.move, &.{ .{ .start = 0, .end = 6, .cp = 'b', .ctrl = true }, .{ .start = 7, .cp = 'f', .ctrl = true } });
            } else if (r.boolean()) f.key(' ', w.toggle) else if (r.choices.len > 1) f.brackets(w.cycle);
        },
        .collection => {
            if (!c.busy) {
                f.key('a', w.add);
                if (r.entries.len != 0) {
                    f.key('e', w.modify);
                    f.key('d', w.remove);
                }
                if (r.is("skills_dirs") and r.entries.len > 1) f.brackets(w.reorder);
            }
            f.add(Config.back_key, w.back);
        },
        else => unreachable,
    }
}

pub fn render(c: *Config, a: A, win: v.Window, pal: *const Palette, lang: i18n.Language, controls: ?*Hit.Map, port: *Viewport) !void {
    const words = i18n.of(lang);
    const hits = if (c.busy) null else controls;
    switch (c.mode) {
        .list, .form, .entry, .collection, .review => {},
        else => return connection.render(c, a, win, pal, words, hits, port),
    }
    const w = &words.config;
    const x = kit.marginAt(win.width);
    const body = theme.strip(kit.panel(win), x, win.width);
    const bottom = win.height - 1;
    const base = c.target();
    var f = kit.Footer.initTarget(pal, win, bottom, hits, base, v.Key.escape, words.settings.close);
    footer(&f, c, words);
    if (bottom < 2) return;
    const split = win.width >= 96;
    const details = if (split) theme.strip(body, list_width + 3, body.width) else body;
    const note = try message(c, a, w);
    const wide_note = theme.width(note) > details.width;
    _ = pal.write(if (wide_note) body else details, bottom - 1, 0, note, .{ .fg = if (c.notice == .saved) pal.success else pal.warning });
    if (bottom <= 3 or c.rows.len == 0) return;
    const scope = w.scopes[@backingInt(c.scope)];
    const label = try a.print("{s}{s}", .{ w.scope, scope });
    var end = pal.write(body, 2, 0, label, .{ .fg = pal.accent, .bold = true });
    if (c.mode == .list and c.count() == 0 and end == theme.width(label)) {
        if (hits) |map| map.add(body, 2, 0, end, .{ .codepoint = ']' }, base);
    }
    if (c.count() != 0) {
        const pending = try a.print("{s}{d}", .{ w.pending, c.count() });
        if (theme.width(pending) + theme.width(kit.glyph.sep) <= body.width -| end) {
            const start = kit.separator(pal, body, 2, end, .default);
            end = pal.write(body, 2, start, pending, .{ .fg = pal.warning });
            if (c.mode == .list) if (hits) |map| {
                map.add(body, 2, start, end, Config.review_key, base);
            };
        }
    }
    const hint = switch (c.mode) {
        .list => if (c.count() == 0) w.switch_scope else "",
        .form, .entry => words.settings.switch_tab,
        .collection => w.back,
        .review => w.review,
        else => unreachable,
    };
    if (hint.len != 0 and theme.width(hint) +| 2 <= body.width -| end) {
        var line = kit.Footer.line(pal, win, 2, hits, base);
        line.x = line.end - theme.width(hint);
        switch (c.mode) {
            .list => line.brackets(hint),
            .form, .entry => line.tabHint(hint),
            .collection => line.add(Config.back_key, hint),
            else => line.add(null, hint),
        }
    }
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
        try rows(c, a, list, list_height, x, pal, words, hits, port);
    }
    try detail(c, a, details, bottom - 1 - detail_height, detail_height, pal, words, hits);
}

fn headingRows(c: *const Config, i: usize) usize {
    if (c.mode == .review) return 0;
    if (i == 0) return 1;
    return if (c.rows[i - 1].group != c.rows[i].group) 2 else 0;
}

fn rows(c: *Config, a: A, gutter: v.Window, height: u16, x: u16, pal: *const Palette, words: *const i18n.Strings, hits: ?*Hit.Map, port: *Viewport) !void {
    const w = &words.config;
    const win = kit.panel(gutter);
    const review = c.mode == .review;
    const base = c.target();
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
        if (hits) |map| {
            if (review or c.mode == .list) {
                const edit = on and !review and !r.locked(c.scope);
                map.item(win, y, edit, base.named(r.key).pick(.setting, i));
            }
        }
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
    port.* = Viewer.viewport(gutter, height, total, x);
    port.top = list.top;
    port.y = list_top;
}

fn detail(c: *Config, a: A, win: v.Window, top: u16, height: u16, pal: *const Palette, words: *const i18n.Strings, hits: ?*Hit.Map) !void {
    const w = &words.config;
    const row = c.current();
    const timing = if (row.is("language") or row.is("theme")) w.live else if (row.is("tui") or row.is("symbols")) w.next_start else w.next;
    const end = pal.write(win, top, 0, labelFor(w, row), .{ .fg = pal.accent, .bold = true });
    _ = kit.flushRight(pal, win, top, timing, .{ .fg = pal.subtle }, end +| 1);
    if (height < 2) return;
    if (row.is(Config.Connection.add_row)) return;
    const launch = &c.net.state;
    // On a named provider these two rows show its values, not the file's flat ones.
    if (Config.Connection.special(row) or (launch.name.len != 0 and Config.Connection.connectionRow(row))) {
        const state = for (launch.gateways) |*g| {
            if (Config.Connection.gatewayRow(row) and std.mem.eql(u8, g.name, row.key[0 .. row.key.len - 1])) break g;
        } else launch;
        const key = row.is("api_key");
        const names = if (key) [_]Text{ words.settings.source, w.variable, w.file } else if (Config.Connection.gatewayRow(row)) [_]Text{ "base_url", w.variable, words.settings.source } else [_]Text{ w.provider, "model", "base_url" };
        const base = if (state.mask_url) "*****" else state.base;
        const vals = if (key) [_]Text{ try connection.keySource(a, words, state), state.variable, "~/.config/hanu/credentials" } else if (Config.Connection.gatewayRow(row)) [_]Text{ base, state.variable, try connection.keySource(a, words, state) } else [_]Text{ if (state.name.len != 0) state.name else state.provider.label(), state.model, base };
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
    if (c.mode == .collection or c.mode == .entry) return collection(c, a, win, top + 1, height - 1, pal, w, hits);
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
        connection.field(c.lineAt(0), win, y, pal, true, pal.composer_bg, hits, c.target().pick(.cursor, 0));
        return;
    }
    c.choice.list.page = limit - y;
    c.choice.sync(row.choices.len);
    for (row.choices, 0..) |item, i| {
        const line = c.choice.list.at(i, y) orelse continue;
        const active = c.choice.selected == i;
        if (hits) |map| map.item(win, line, active, c.target().named(item).pick(.choice, i));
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

fn collection(c: *Config, a: A, win: v.Window, top: u16, height: u16, pal: *const Palette, w: *const Words, hits: ?*Hit.Map) !void {
    const row = c.current();
    if (c.mode == .entry) {
        const fields = if (c.canFocus()) hits else null;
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
                if (fields) |map| map.add(win, y, 0, theme.width(label), .{ .codepoint = 0 }, c.target().pick(.focus, i));
                const end = pal.write(win, y, 0, label, .{ .fg = if (active) pal.accent else pal.subtle });
                if (hidden and c.operation == .edit and !c.require_secret) _ = kit.flushRight(pal, win, y, w.keep, .{ .fg = pal.subtle }, end +| 1);
                y += 1;
            }
            const bg = if (active) pal.composer_bg else v.Color.default;
            if (active) pal.bar(win, y, bg);
            if (hidden)
                connection.field(&c.hidden, win, y, pal, active, bg, fields, c.target().pick(.focus, i))
            else
                connection.field(c.lineAt(i), win, y, pal, active, bg, fields, c.target().pick(.cursor, i));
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
        if (hits) |map| map.item(win, y, active, c.target().named(entry.name).pick(.item, i));
        const bg = if (active) pal.selection_bg else v.Color.default;
        if (active) pal.bar(win, y, bg);
        const prefix = if (entry.missing()) "! " else "";
        const name = try Doc.single(a, entry.name);
        const text = if (row.is("skills_dirs")) try a.print("{d}. {s}", .{ i + 1, name }) else if (row.is("extra_headers")) try a.print("{s}{s}: *****", .{ prefix, name }) else try a.print("{s}{s}  stdio  {s}  {s}", .{ prefix, name, if (entry.args or entry.secret != null) "*****" else "", entry.bindings });
        _ = pal.write(win, y, 0, try kit.cut(a, text, win.width), .{ .fg = if (entry.missing()) pal.warning else pal.text, .bg = bg, .bold = active });
    }
}
