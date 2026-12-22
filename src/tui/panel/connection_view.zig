//! Forms use the same insets, tabs and fixed action line as the Config list.
const std = @import("std");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const theme = @import("../theme.zig");
const Hit = @import("../hit.zig");
const kit = @import("../ui.zig");
const report = @import("report.zig");
const Viewer = @import("text_viewer.zig");
const Config = @import("config.zig");
const Net = Config.Connection;
const Palette = theme.Palette;
const A = std.mem.Allocator;
const Text = []const u8;
const Words = i18n.Strings.Config;

pub fn render(c: *Config, a: A, win: v.Window, pal: *const Palette, words: *const i18n.Strings, hits: ?*Hit.Map, port: *@import("../selection.zig").Viewport) !void {
    const w = &words.config;
    const n = &c.net;
    n.visible = false;
    const x = kit.marginAt(win.width);
    const body = theme.strip(kit.panel(win), x, win.width);
    const bottom = win.height - 1;
    var f = kit.Footer.initTarget(pal, win, bottom, hits, c.target(), v.Key.escape, words.settings.close);
    if (bottom < 2) return;
    const note = if (c.busy) (if (c.mode == .restart) w.restart_busy else w.busy) else switch (c.notice) {
        .none, .saved => "",
        .repair => try c.repair.text(a, &w.refusal),
        inline else => |notice| @field(w, @tagName(notice)),
    };
    if (bottom < 6 or body.width < 24 or ((c.mode == .summary or c.mode == .http or c.mode == .restart) and bottom < 9)) {
        _ = pal.write(body, bottom - 1, 0, if (note.len != 0) note else words.picker.small, .{ .fg = pal.warning });
        return;
    }
    const title = switch (c.mode) {
        .connect => if (n.at == .new) w.add_provider else w.groups[0],
        .models => w.choose_model,
        .model_edit => if (n.adding) w.model_add else w.model_edit,
        .summary => w.review,
        .http => w.http_title,
        .restart => w.restart_title,
        .partial => w.partial_title,
        else => unreachable,
    };
    const end = pal.write(body, 2, 0, title, .{ .fg = pal.accent, .bold = true });
    const scope = try a.print("{s}{s}", .{ w.scope, w.scopes[@backingInt(c.scope)] });
    if (c.mode != .restart and c.mode != .partial) _ = kit.flushRight(pal, body, 2, scope, .{ .fg = pal.subtle }, end + 2);
    const height = bottom - 5;
    const area = body.child(.{ .y_off = 4, .height = height });
    var hint: Text = "";
    switch (c.mode) {
        .models => {
            if (n.form) |*form| {
                try form.draw(a, pal, kit.panel(win).child(.{ .y_off = 4, .height = height }), &words.picker, hits, c.modelBase());
                hint = if (!form.visible) words.picker.small else if (form.row().disabled == null and form.effort == null) w.choose_effort else form.warning(&words.picker);
            } else hint = w.no_entries;
        },
        .model_edit, .connect => {
            try fields(c, a, area, pal, words, if (c.canFocus()) hits else null);
            hint = if (c.mode == .connect) w.key_hint else if (n.fieldAt(c.focus) == .efforts) w.efforts_hint else "";
        },
        .restart => {
            if (height >= 4) {
                _ = pal.write(area, 0, 0, w.restart_hint, .{ .fg = pal.subtle });
                for (w.restart_choices, 0..) |label, i| {
                    const active = i == @intFromBool(n.restart);
                    const y: u16 = @intCast(i + 2);
                    if (hits) |map| map.add(area, y, 0, area.width, .{ .codepoint = if (i == 0) v.Key.up else v.Key.down }, c.target());
                    const bg = kit.listRow(pal, kit.panel(win), y + 4, active, .default);
                    _ = pal.write(area, y, 0, label, .{ .fg = if (active) pal.focus else pal.text, .bold = active, .bg = bg });
                }
                n.visible = true;
            } else hint = words.picker.small;
        },
        .partial => {
            _ = pal.write(area, 0, 0, try a.print("{s}: {s}", .{ w.written, c.partial }), .{ .fg = pal.warning });
        },
        .summary, .http => {
            const lines = try review(c, a, area.width, words);
            n.scroll.page = height;
            n.scroll.top = @min(n.scroll.top, lines.len -| height);
            for (lines[n.scroll.top..][0..@min(height, lines.len - n.scroll.top)], 0..) |line, i| report.paintLine(pal, area, @intCast(i), line);
            port.* = Viewer.viewport(win, height, lines.len, x);
            port.top = n.scroll.top;
            port.y = 4;
            const action = if (c.mode == .http) w.http_accept else if (n.state.reviewed().remote) w.proceed else w.save;
            const fits = theme.width(action) <= f.end -| f.x;
            n.visible = n.scroll.top + height >= lines.len and fits;
            if (!n.visible) hint = if (!fits) words.picker.small else w.more;
        },
        else => unreachable,
    }
    footer(&f, c, w);
    _ = pal.write(body, bottom - 1, 0, if (note.len != 0) note else hint, .{ .fg = if (note.len != 0 or c.mode == .http) pal.warning else pal.subtle });
}

fn footer(f: *kit.Footer, c: *const Config, w: *const Words) void {
    const n = &c.net;
    switch (c.mode) {
        .models => {
            if (!c.busy) {
                const can_review = !n.choosing and c.count() != 0;
                if (!can_review) f.key('a', w.add);
                if (n.form) |*form| if (form.ready()) {
                    f.key(v.Key.enter, w.stage);
                };
                if (can_review) f.add(Config.review_key, w.check);
                f.add(Config.back_key, w.back);
                if (can_review) f.key('a', w.add);
                if (n.form) |*form| {
                    if (form.visible) f.key('e', w.modify);
                    if (form.visible and (form.row().levels.count() > 1 or form.effort == null)) f.brackets(w.cycle);
                }
                return;
            }
        },
        .connect, .model_edit => {
            if (c.canFocus()) f.key(v.Key.enter, w.stage);
            f.add(Config.back_key, w.back);
            if (!c.canFocus()) return;
            const choosing = if (c.mode == .connect) switch (n.controlAt(c.focus)) {
                .provider, .operation, .api => true,
                else => false,
            } else n.fieldAt(c.focus) == .default_effort or (n.fieldAt(c.focus) == .provider and !n.choosing);
            if (choosing) f.brackets(w.cycle);
            if (choosing and f.room.width < 72) f.arrows() else f.vertical(w.navigate);
            return;
        },
        .summary, .http => if (n.visible and !c.busy) {
            f.key(v.Key.enter, if (c.mode == .http) w.http_accept else if (n.state.reviewed().remote) w.proceed else w.save);
        },
        .partial => return f.key(v.Key.enter, w.reload),
        .restart => {
            if (n.visible) {
                if (!n.restart or !c.busy) f.key(v.Key.enter, w.accept);
                f.arrows();
            }
            return;
        },
        else => unreachable,
    }
    f.add(Config.back_key, w.back);
}

pub fn field(line: anytype, win: v.Window, y: u16, pal: *const Palette, active: bool, bg: v.Color, hits: ?*Hit.Map, t: Hit.Target) void {
    if (hits) |map| map.item(win, y, false, t);
    const shown = if (@TypeOf(line) == *Config.Hidden) line.mask(win.width) else blk: {
        const text = if (active) line.visible(win.width) else line.text();
        break :blk .{ .text = text, .caret = if (active) theme.width(text[0 .. line.cursor - (line.len - text.len)]) else 0 };
    };
    _ = pal.write(win, y, 0, shown.text, .{ .fg = pal.text, .bg = bg });
    if (active) win.showCursor(shown.caret, y);
}

fn choices(a: A, win: v.Window, pal: *const Palette, active: bool, items: []const Text, selected: usize, hits: ?*Hit.Map, base: Hit.Target) !void {
    if (!active) {
        _ = pal.write(win, 0, 0, items[selected], .{ .fg = pal.text });
        return;
    }
    const focus: v.Style = .{ .fg = pal.focus, .bg = pal.composer_bg, .bold = true };
    const other: v.Style = .{ .fg = pal.subtle, .bg = pal.composer_bg };
    if (kit.hintWidth(items) > win.width) {
        const compact = try a.print("{s} {s} {s} {d}/{d}", .{ kit.glyph.previous, items[selected], kit.glyph.newest, selected + 1, items.len });
        if (theme.width(compact) <= win.width) {
            _ = pal.write(win, 0, 0, compact, focus);
            if (hits) |map| {
                const x = theme.width(kit.glyph.previous) + 2 + theme.width(items[selected]);
                map.add(win, 0, 0, theme.width(kit.glyph.previous), .{ .codepoint = '[' }, base);
                map.add(win, 0, x, x + theme.width(kit.glyph.newest), .{ .codepoint = ']' }, base);
            }
        }
        return;
    }
    var x: u16 = 0;
    for (items, 0..) |label, i| {
        if (i != 0) x = pal.write(win, 0, x, kit.glyph.sep, other);
        const left = x;
        x = pal.write(win, 0, x, label, if (i == selected) focus else other);
        if (hits) |map| map.add(win, 0, left, x, .{ .codepoint = 0 }, base.pick(.option, i));
    }
}

fn fields(c: *Config, a: A, win: v.Window, pal: *const Palette, words: *const i18n.Strings, hits: ?*Hit.Map) !void {
    const w = &words.config;
    const n = &c.net;
    const model = c.mode == .model_edit;
    const base = c.target();
    const count = if (model) n.fieldCount() else n.controlCount();
    var labels: [10]Text = undefined;
    var longest: u16 = 0;
    var slots: [10]usize = undefined;
    const spaced = win.height >= count + 3;
    var prices: ?usize = null;
    var total: usize = 0;
    for (0..count) |i| {
        const control = if (model) .name else n.controlAt(i);
        labels[i] = if (model) w.model_fields[@backingInt(n.fieldAt(i))] else switch (control) {
            .name => w.name,
            .provider => w.provider,
            .url => "base_url",
            .variable => "api_key_env",
            .operation => w.key_action,
            .api => "API",
            .key => w.key_paste,
            .headers => w.clear_headers,
        };
        longest = @max(longest, theme.width(labels[i]));
        if (spaced and (if (model) i == 2 or n.fieldAt(i) == .input else i == 1 or control == .operation or control == .headers)) total += 1;
        if (model and n.fieldAt(i) == .input) {
            prices = total;
            total += 1;
        }
        slots[i] = total;
        total += 1;
    }
    n.scroll.page = win.height;
    n.scroll.fit(total, slots[c.focus], slots[c.focus] + 1);
    if (prices) |slot| if (n.scroll.at(slot, 0)) |y| {
        _ = pal.write(win, y, 0, w.price_units, .{ .fg = pal.accent, .bold = true });
    };
    for (labels[0..count], 0..) |label, i| {
        const y = n.scroll.at(slots[i], 0) orelse continue;
        const active = c.focus == i;
        const bg = if (active) pal.composer_bg else v.Color.default;
        if (active) pal.bar(win, y, bg);
        _ = pal.write(win, y, 0, label, .{ .fg = if (active) pal.accent else pal.subtle, .bold = active, .bg = bg });
        const label_width = theme.width(label);
        if (hits) |map| map.add(win, y, 0, label_width, .{ .codepoint = 0 }, base.pick(.focus, i));
        if (longest + 2 >= win.width) continue;
        const value = win.child(.{ .x_off = longest + 2, .y_off = y, .height = 1 });
        const control: Net.Control = if (model) .name else n.controlAt(i);
        if (!model and control == .key) {
            field(&c.hidden, value, 0, pal, active, bg, hits, base.pick(.focus, i));
            continue;
        }
        const editable = if (model) switch (n.fieldAt(i)) {
            .id => n.adding,
            .provider, .default_effort => false,
            else => true,
        } else control == .url or control == .variable or (control == .name and n.at == .new);
        if (!editable and !active) {
            if (hits) |map| map.item(value, 0, false, base.pick(.focus, i));
        }
        if (if (model) n.fieldAt(i) == .provider else control == .provider or control == .api) {
            const providers = std.enums.values(Net.Provider);
            var items: [providers.len]Text = undefined;
            for (providers, &items) |p, *item| item.* = p.label();
            try choices(a, value, pal, active and !n.choosing, &items, @backingInt(if (model) n.api else n.provider), hits, base);
        } else if (model) {
            const f = n.fieldAt(i);
            if (f == .default_effort) {
                var options: Net.EffortOptions = undefined;
                const items = n.efforts(&options);
                const selected = n.effortIndex(items) orelse items.len;
                // If editing the supported list invalidated the old default,
                // keep it visible until the user chooses its replacement.
                if (selected == items.len) options[selected] = n.fields.getPtrConst(f).text();
                const labels_effort = options[0..@max(items.len, selected + 1)];
                labels_effort[0] = w.inherits;
                for (labels_effort) |*item| if (std.mem.eql(u8, item.*, "none")) {
                    item.* = words.settings.none;
                };
                try choices(a, value, pal, active, labels_effort, selected, hits, base);
            } else field(n.fields.getPtrConst(f), value, 0, pal, active and editable, bg, if (editable) hits else null, base.pick(.cursor, i));
        } else switch (control) {
            .name, .url, .variable => field(c.lineAt(i), value, 0, pal, active and editable, bg, if (editable) hits else null, base.pick(.cursor, i)),
            .operation => {
                const ops = n.operations();
                var items: [w.operations.len]Text = undefined;
                for (ops, 0..) |op, j| items[j] = w.operations[@backingInt(op)];
                try choices(a, value, pal, active, items[0..ops.len], std.mem.findScalar(Net.Operation, ops, n.op) orelse 0, hits, base);
            },
            else => {
                _ = pal.write(value, 0, 0, if (n.clear_headers) "[x]" else "[ ]", .{ .fg = pal.text, .bg = bg });
                if (active) {
                    if (hits) |map| map.add(value, 0, 0, 3, .{ .codepoint = ' ' }, base);
                    if (kit.flushRight(pal, value, 0, w.toggle, .{ .fg = pal.subtle, .bg = bg }, 5)) |start| {
                        if (hits) |map| map.add(value, 0, start, value.width, .{ .codepoint = ' ' }, base);
                    }
                }
            },
        }
    }
    if (!model and win.height >= total + 3) {
        const y: u16 = @intCast(total + 1);
        _ = pal.write(win, y, 0, w.file, .{ .fg = pal.subtle });
        _ = pal.write(win, y, longest + 2, "~/.config/hanu/credentials", .{ .fg = pal.subtle });
        _ = pal.write(win, y + 1, 0, w.plaintext_key, .{ .fg = pal.warning });
    }
}

pub fn keySource(a: A, words: *const i18n.Strings, s: *const Net.State) !Text {
    const w = &words.config;
    return switch (s.source_kind) {
        .none => words.settings.none,
        .env => a.print("{s} {s}", .{ w.sources.env, s.variable }),
        .saved => a.print("{s}{s}{s}", .{ w.saved_provider[0], if (s.name.len != 0) s.name else s.provider.label(), w.saved_provider[1] }),
    };
}

pub fn valueLabel(words: *const i18n.Strings, row: Config.Row, text_value: Text) Text {
    if (row.is("tui") and std.mem.eql(u8, text_value, "default")) return words.config.sources.default;
    if ((row.is("api_key") and row.source.len == 0) or (row.is("reasoning_effort") and std.mem.eql(u8, text_value, "none"))) return words.settings.none;
    return text_value;
}

fn review(c: *const Config, a: A, width: u16, words: *const i18n.Strings) ![]const report.Line {
    const launch = &c.net.state;
    const s = launch.reviewed();
    const w = &words.config;
    const op = launch.op();
    var lines = report.Lines{ .a = a };
    const labels = [_]Text{ w.provider, "base_url", w.destination, w.variable, w.headers, w.key_action, words.settings.source, w.file };
    var longest: u16 = 0;
    for (labels) |label| longest = @max(longest, theme.width(label));
    const values = [_]Text{
        // Another gateway's API matters only to a new key.
        if (launch.other != null and !op.paste()) s.name else if (s.name.len != 0) try a.print("{s} ({s})", .{ s.name, s.provider.label() }) else s.provider.label(),
        s.base,
        s.destination,
        s.variable,
        if (s.headers.len == 0) words.settings.none else s.headers,
        if (op.paste()) try a.print("{s}  *****", .{w.operations[@backingInt(op)]}) else w.operations[@backingInt(op)],
        try keySource(a, words, s),
        "~/.config/hanu/credentials",
    };
    for (labels, values, 0..) |label, value, i| {
        if (i == 5) try lines.blank();
        if (i == 7 and !op.writes()) continue;
        try lines.pair(width, longest, label, value);
    }
    if (op.writes()) try lines.wrapped(width, 0, w.plaintext_key, .warning);
    if (c.mode != .http) {
        try lines.blank();
        var key_width = longest;
        for (c.rows) |r| if (r.pending()) {
            key_width = @max(key_width, theme.width(r.key));
        };
        if (launch.catalog != null) try lines.pair(width, key_width, "models.json", launch.edited);
        if (launch.other == null) try lines.pair(width, key_width, "model", launch.model);
        for (c.rows) |r| {
            if (!r.pending() or Net.connectionRow(r)) continue;
            if (r.is("model") and std.mem.eql(u8, r.target orelse "", launch.model)) continue;
            const value = if (r.collection) try a.print("{d} {s}", .{ r.entries.len, if (r.entries.len == 1) w.item else w.items }) else valueLabel(words, r, r.target orelse w.inherits);
            try lines.pair(width, key_width, if (r.is("model")) w.target else r.key, value);
        }
    }
    if (launch.exposed.len != 0) try lines.blank();
    for (launch.exposed) |name| {
        const warning = try a.print("{s}{s}{s}", .{ w.visible_variable[0], name, w.visible_variable[1] });
        try lines.wrapped(width, 0, warning, .warning);
    }
    if (s.remote) {
        try lines.blank();
        try lines.wrapped(width, 0, w.http_warning, .warning);
    }
    return lines.list.items;
}
