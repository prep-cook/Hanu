//! Forms use the same insets, tabs and fixed action line as the Config list.
const std = @import("std");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const report = @import("report.zig");
const Viewer = @import("text_viewer.zig");
const Config = @import("config.zig");
const Net = Config.Connection;
const Palette = theme.Palette;
const A = std.mem.Allocator;
const Text = []const u8;
const Words = i18n.Strings.Config;

pub fn render(c: *Config, a: A, win: v.Window, pal: *const Palette, words: *const i18n.Strings) !void {
    const w = &words.config;
    const n = &c.net;
    n.visible = false;
    const x = kit.marginAt(win.width);
    const body = theme.strip(kit.panel(win), x, win.width);
    const bottom = win.height - 1;
    const choosing = switch (c.mode) {
        .connect => c.focus == 0 or c.focus == 3,
        .model_edit => n.fieldAt(c.focus) == .default_effort or (n.fieldAt(c.focus) == .provider and !n.choosing),
        else => false,
    };
    const hints: []const Text = switch (c.mode) {
        .models => if (n.state.catalog != null) &.{ w.stage, w.check, w.back, w.add, w.modify } else &.{ w.add, w.modify, w.stage, w.back, w.cycle },
        .connect, .model_edit => if (choosing) &.{ w.stage, w.back, w.cycle, if (body.width < 70) "↑/↓" else w.navigate } else &.{ w.stage, w.back, w.navigate },
        .summary => &.{ if (c.net.state.remote) w.proceed else w.save, w.back },
        .http => &.{ w.http_accept, w.back },
        .partial => &.{w.reload},
        else => &.{ w.accept, w.navigate },
    };
    var count = hints.len;
    while (count > 0 and kit.hintWidth(hints[0..count]) + 2 + theme.width(words.settings.close) > body.width) count -= 1;
    kit.footer(pal, win, bottom, hints[0..count], &.{words.settings.close});
    if (bottom < 2) return;
    const note = if (c.busy) (if (c.mode == .restart) w.restart_busy else w.busy) else switch (c.notice) {
        .none, .saved => "",
        inline else => |notice| @field(w, @tagName(notice)),
    };
    if (bottom < 6 or body.width < 24 or ((c.mode == .summary or c.mode == .http or c.mode == .restart) and bottom < 9)) {
        _ = pal.write(body, bottom - 1, 0, if (note.len != 0) note else words.picker.small, .{ .fg = pal.warning });
        return;
    }
    const title = switch (c.mode) {
        .connect => w.groups[0],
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
                try form.draw(a, pal, kit.panel(win).child(.{ .y_off = 4, .height = height }), &words.picker, null, .{});
                hint = if (form.visible) form.warning(&words.picker) else words.picker.small;
            } else hint = w.no_entries;
        },
        .model_edit, .connect => {
            try fields(c, a, area, pal, words);
            hint = if (c.mode == .connect) w.key_hint else if (n.fieldAt(c.focus) == .efforts) w.efforts_hint else "";
        },
        .restart => {
            if (height >= 4) {
                _ = pal.write(area, 0, 0, w.restart_hint, .{ .fg = pal.subtle });
                for (w.restart_choices, 0..) |label, i| {
                    const active = i == @intFromBool(n.restart);
                    const y: u16 = @intCast(i + 2);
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
            var port = Viewer.viewport(win, height, lines.len, x);
            port.top = n.scroll.top;
            port.y = 4;
            if (port.thumb()) |thumb| for (thumb.y..thumb.y + thumb.len) |y| {
                _ = pal.write(win, @intCast(y), port.bar(), kit.glyph.scrollbar, .{ .fg = pal.muted });
            };
            n.visible = n.scroll.top + height >= lines.len and count != 0;
            if (!n.visible) hint = if (count == 0) words.picker.small else w.more;
        },
        else => unreachable,
    }
    _ = pal.write(body, bottom - 1, 0, if (note.len != 0) note else hint, .{ .fg = if (note.len != 0 or c.mode == .http) pal.warning else pal.subtle });
}

fn text(line: anytype, win: v.Window, pal: *const Palette, active: bool, bg: v.Color) void {
    const shown = if (active) line.visible(win.width) else line.text();
    _ = pal.write(win, 0, 0, shown, .{ .fg = pal.text, .bg = bg });
    if (active) win.showCursor(theme.width(shown[0 .. line.cursor - (line.len - shown.len)]), 0);
}

fn choices(a: A, win: v.Window, pal: *const Palette, active: bool, items: []const Text, selected: usize) !void {
    if (!active) {
        _ = pal.write(win, 0, 0, items[selected], .{ .fg = pal.text });
        return;
    }
    const focus: v.Style = .{ .fg = pal.focus, .bg = pal.composer_bg, .bold = true };
    const other: v.Style = .{ .fg = pal.subtle, .bg = pal.composer_bg };
    if (kit.hintWidth(items) > win.width) {
        const compact = try a.print("{s} {s} {s} {d}/{d}", .{ kit.glyph.previous, items[selected], kit.glyph.newest, selected + 1, items.len });
        if (theme.width(compact) <= win.width) _ = pal.write(win, 0, 0, compact, focus);
        return;
    }
    var x: u16 = 0;
    for (items, 0..) |label, i| {
        if (i != 0) x = pal.write(win, 0, x, kit.glyph.sep, other);
        x = pal.write(win, 0, x, label, if (i == selected) focus else other);
    }
}

fn fields(c: *Config, a: A, win: v.Window, pal: *const Palette, words: *const i18n.Strings) !void {
    const w = &words.config;
    const n = &c.net;
    const model = c.mode == .model_edit;
    const count = if (model) n.fieldCount() else n.controlCount();
    var labels: [10]Text = undefined;
    var longest: u16 = 0;
    var slots: [10]usize = undefined;
    const spaced = win.height >= count + 3;
    var prices: ?usize = null;
    var total: usize = 0;
    for (0..count) |i| {
        labels[i] = if (model) w.model_fields[@backingInt(n.fieldAt(i))] else switch (i) {
            0 => w.provider,
            1 => "base_url",
            2 => "api_key_env",
            3 => w.key_action,
            4 => if (n.op.paste()) w.key_paste else w.clear_headers,
            else => w.clear_headers,
        };
        longest = @max(longest, theme.width(labels[i]));
        if (spaced and (if (model) i == 2 or n.fieldAt(i) == .input else i == 1 or i == 3 or (i + 1 == count and n.state.headers.len != 0))) total += 1;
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
        const value = win.child(.{ .x_off = longest + 2, .y_off = y, .height = 1 });
        if (if (model) n.fieldAt(i) == .provider else i == 0) {
            const providers = std.enums.values(Net.Provider);
            var items: [providers.len]Text = undefined;
            for (providers, &items) |p, *item| item.* = p.label();
            try choices(a, value, pal, active and !n.choosing, &items, @backingInt(if (model) n.api else n.provider));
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
                try choices(a, value, pal, active, labels_effort, selected);
            } else text(n.fields.getPtrConst(f), value, pal, active and (f != .id or n.adding), bg);
        } else switch (i) {
            1, 2 => text(if (i == 1) &c.field else &c.command, value, pal, active, bg),
            3 => {
                const ops = n.operations();
                var items: [w.operations.len]Text = undefined;
                for (ops, 0..) |op, j| items[j] = w.operations[@backingInt(op)];
                try choices(a, value, pal, active, items[0..ops.len], std.mem.findScalar(Net.Operation, ops, n.op) orelse 0);
            },
            else => if (i == 4 and n.op.paste()) {
                const mask = c.hidden.mask(value.width);
                _ = pal.write(value, 0, 0, mask.text, .{ .fg = pal.text, .bg = bg });
                if (active) value.showCursor(mask.caret, 0);
            } else {
                _ = pal.write(value, 0, 0, if (n.clear_headers) "[x]" else "[ ]", .{ .fg = pal.text, .bg = bg });
                if (active) _ = kit.flushRight(pal, value, 0, w.toggle, .{ .fg = pal.subtle, .bg = bg }, 5);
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
        .saved => a.print("{s}{s}{s}", .{ w.saved_provider[0], s.provider.label(), w.saved_provider[1] }),
    };
}

pub fn valueLabel(words: *const i18n.Strings, row: Config.Row, text_value: Text) Text {
    if (row.is("tui") and std.mem.eql(u8, text_value, "default")) return words.config.sources.default;
    if ((row.is("api_key") and row.source.len == 0) or (row.is("reasoning_effort") and std.mem.eql(u8, text_value, "none"))) return words.settings.none;
    return text_value;
}

fn review(c: *const Config, a: A, width: u16, words: *const i18n.Strings) ![]const report.Line {
    const s = &c.net.state;
    const w = &words.config;
    const op = s.op();
    var lines = report.Lines{ .a = a };
    const labels = [_]Text{ w.provider, "base_url", w.destination, w.variable, w.headers, w.key_action, words.settings.source, w.file };
    var longest: u16 = 0;
    for (labels) |label| longest = @max(longest, theme.width(label));
    const values = [_]Text{
        s.provider.label(),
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
        if (s.catalog != null) try lines.pair(width, key_width, "models.json", s.edited);
        try lines.pair(width, key_width, "model", s.model);
        for (c.rows) |r| {
            if (!r.pending() or Net.connectionRow(r)) continue;
            if (r.is("model") and std.mem.eql(u8, r.target orelse "", s.model)) continue;
            const value = if (r.collection) try a.print("{d} {s}", .{ r.entries.len, if (r.entries.len == 1) w.item else w.items }) else valueLabel(words, r, r.target orelse w.inherits);
            try lines.pair(width, key_width, if (r.is("model")) w.target else r.key, value);
        }
    }
    if (s.exposed.len != 0) try lines.blank();
    for (s.exposed) |name| {
        const warning = try a.print("{s}{s}{s}", .{ w.visible_variable[0], name, w.visible_variable[1] });
        try lines.wrapped(width, 0, warning, .warning);
    }
    if (s.remote) {
        try lines.blank();
        try lines.wrapped(width, 0, w.http_warning, .warning);
    }
    return lines.list.items;
}
