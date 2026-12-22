//! One full-window panel. The TTY starts requested reads after releasing the view.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("../theme.zig");
const Hit = @import("../hit.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const Selection = @import("../selection.zig");
const ListCursor = @import("../list_cursor.zig");
const TextViewer = @import("text_viewer.zig");
const Status = @import("status.zig");
const Config = @import("config.zig");
const Usage = @import("usage.zig");
const Stats = @import("stats.zig");
const report = @import("report.zig");
const Settings = @This();

pub const Tab = enum { status, config, usage, stats };
pub const Action = union(enum) { none, close, agents, stats, config: Config.Action };
pub const Input = struct {
    hits: ?*Hit.Map = null,
    lang: m.Language = .en,
    version: []const u8 = "",
    name: []const u8 = "",
    id: []const u8 = "",
    cwd: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    status: Status.Data = .{},
    meter: m.MeterSnapshot = .{},
    rows: []const Usage.Row = &.{},
};

tab: Tab = .status,
config: Config = .{},
usage: Usage = .{},
stats: Stats = .{},
bar: Selection = .{},
positions: std.EnumArray(Tab, ListCursor) = .initFill(.{}),

pub fn deinit(s: *Settings) void {
    s.config.deinit();
    s.usage.deinit();
    s.stats.deinit();
}

pub fn cursor(s: *Settings) *ListCursor {
    return s.positions.getPtr(s.tab);
}

// Only the scrollbar is selectable. In particular, never offer Config
// values as a source of clipboard text.
pub fn selectionRow(_: *const Settings, _: usize) ?Selection.Row {
    return null;
}

pub fn mouse(s: *Settings, event: @import("../decoder.zig").Mouse) bool {
    const c = &s.config;
    const list = if (s.tab != .config) s.cursor() else switch (c.mode) {
        .list => &c.list,
        .review => &c.review.list,
        .summary, .http => &c.net.scroll,
        else => return false,
    };
    if (event.alt or event.shift or event.ctrl) {
        s.bar.clear();
        return false;
    }
    switch (s.bar.mouse(s, event, 0, false)) {
        .none => return false,
        .scroll => {
            list.reveal = false;
            list.top = s.bar.port.top;
            c.net.visible = false;
        },
        .paint, .copy => {},
    }
    return true;
}

fn switchTab(s: *Settings, back: bool) Action {
    const count = std.enums.values(Tab).len;
    const step: usize = if (back) count - 1 else 1;
    return s.selectTab(@fromBackingInt(@intCast((@backingInt(s.tab) + step) % count)));
}

fn selectTab(s: *Settings, tab: Tab) Action {
    if (s.tab == tab) return .none;
    if (s.tab == .config) s.config.suspendSecrets();
    if (s.tab == .stats) s.stats.notice = null;
    s.tab = tab;
    if (s.tab == .config and s.config.rows.len == 0) return .{ .config = .load };
    if (s.tab == .stats and s.stats.state == .idle) {
        s.stats.state = .loading;
        return .stats;
    }
    return if (s.tab == .usage and s.usage.mode == .agents) .agents else .none;
}

/// The overlay lends the locked view only for dispatch, never across frames.
pub fn keyWithView(s: *Settings, ui: *@import("../view.zig"), k: v.Key, pasted: bool) !Action {
    s.bar.clear();
    if (s.tab == .stats and !pasted and k.matchExact('s', .{ .ctrl = true })) {
        s.stats.notice = try s.stats.copy(ui);
        return .none;
    }
    return s.key(k, pasted);
}

pub fn key(s: *Settings, k: v.Key, pasted: bool) Action {
    if (s.tab == .stats) s.stats.notice = null;
    if (!pasted) {
        if (k.matchExact(v.Key.escape, .{})) return .close;
        if (k.matchExact(v.Key.tab, .{ .shift = true }) or k.matchExact(v.Key.left, .{})) return s.switchTab(true);
        if (k.matchExact(v.Key.tab, .{}) or k.matchExact(v.Key.right, .{})) return s.switchTab(false);
    }
    if (s.tab == .config) {
        if (!pasted and k.matchExact('c', .{ .ctrl = true })) return .close;
        return switch (s.config.key(k, pasted)) {
            .none => .none,
            else => |action| .{ .config = action },
        };
    }
    if (pasted or !k.matchExact(k.codepoint, .{})) return .none;
    const list = s.cursor();
    switch (k.codepoint) {
        'q' => return .close,
        v.Key.home => list.top = 0,
        v.Key.end => list.top = std.math.maxInt(u32),
        '[', ']' => if (s.tab == .usage) {
            list.top = 0;
            s.usage.mode = if (s.usage.mode == .session) .agents else .session;
            if (s.usage.mode == .agents) return .agents;
        } else if (s.tab == .stats) {
            list.top = 0;
            s.stats.mode = if (s.stats.mode == .overview) .models else .overview;
        },
        'r' => switch (s.tab) {
            .usage => if (s.usage.mode == .agents) return .agents,
            .stats => {
                s.stats.cycle();
                list.top = 0;
            },
            else => {},
        },
        else => if (ListCursor.delta(k.codepoint, list.page)) |by| list.scroll(by),
    }
    return .none;
}

fn target(s: *const Settings) Hit.Target {
    const base = (Hit.Target{}).scoped(s.tab);
    return switch (s.tab) {
        .status => base,
        .config => s.config.target(),
        .usage => base.scoped(s.usage.mode),
        .stats => base.scoped(.{ s.stats.mode, s.stats.range }),
    };
}

pub fn valid(s: *const Settings, e: Hit.Entry) bool {
    if (s.tab == .config) return s.config.valid(e);
    return s.target().id == e.target.id;
}

pub fn pick(s: *Settings, e: Hit.Entry, col: u16) Action {
    s.bar.clear();
    if (e.target.control == .tab) return s.selectTab(@fromBackingInt(@intCast(e.target.arg)));
    if (s.tab != .config) return .none;
    return switch (s.config.pick(e, col)) {
        .none => .none,
        else => |action| .{ .config = action },
    };
}

fn tabs(pal: *const theme.Palette, body: v.Window, y: u16, labels: []const []const u8, active: usize, bg: v.Color, hits: ?*Hit.Map, base: Hit.Target) void {
    const compact = kit.hintWidth(labels) > body.width;
    var x: u16 = 0;
    for (labels, 0..) |label, i| {
        if (compact and active != i) continue;
        if (x != 0) x = kit.separator(pal, body, y, x, bg);
        const left = x;
        x = pal.write(body, y, x, label, .{ .fg = if (i == active) pal.accent else pal.subtle, .bold = i == active, .bg = bg });
        if (i == active or x - left != theme.width(label)) continue;
        if (hits) |map| {
            if (y == 0) map.add(body, y, left, x, .{ .codepoint = 0 }, base.pick(.tab, i)) else map.add(body, y, left, x, .{ .codepoint = ']' }, base);
        }
    }
}

fn footer(s: *const Settings, pal: *const theme.Palette, win: v.Window, words: *const i18n.Strings.Settings, hits: ?*Hit.Map, scroll: bool) void {
    const y = win.height - 1;
    const base = s.target();
    if (s.tab == .stats) if (s.stats.notice) |notice| {
        const line = kit.Footer.line(pal, win, y, hits, base);
        const end = pal.write(line.room, y, line.x, notice, .{ .fg = pal.subtle });
        if (kit.flushRight(pal, line.room, y, words.close, .{ .fg = pal.subtle }, end +| 2)) |left| {
            if (hits) |map| map.add(line.room, y, left, line.room.width, .{ .codepoint = v.Key.escape }, base);
        }
        return;
    };
    var f = kit.Footer.initTarget(pal, win, y, hits, base, v.Key.escape, words.close);
    const compact = s.tab == .stats and f.room.width < 80;
    if (!compact) f.tabHint(words.switch_tab);
    if (s.tab == .stats or s.tab == .usage) f.brackets(words.switch_view);
    if (s.tab == .usage and s.usage.mode == .agents) f.key('r', words.refresh);
    if (s.tab == .stats and s.stats.state == .ready) {
        f.key('r', words.range);
        if (s.stats.state.ready.summary(s.stats.range).totals.requests != 0) f.add(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, words.stats_copy);
    }
    if (scroll) f.vertical(words.scroll);
    if (compact) f.tabHint(words.switch_tab);
}

pub fn render(s: *Settings, a: std.mem.Allocator, win: v.Window, active: *const theme.Palette, input: Input) !void {
    const pal = if (s.tab == .config) s.config.palette(active) else active;
    const lang = if (s.tab == .config) s.config.language(input.lang) else input.lang;
    s.config.net.visible = false;
    if (s.config.net.form) |*form| form.visible = false;
    var port: Selection.Viewport = .{};
    defer {
        s.bar.place(port);
        s.bar.paint(pal, win, s);
    }
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    const words = &i18n.of(lang).settings;
    const x = kit.marginAt(win.width);
    const body = theme.strip(kit.panel(win), x, win.width);
    kit.panelHeader(pal, win, 0, "", &.{});
    tabs(pal, body, 0, &words.tabs, @backingInt(s.tab), pal.overlay_bg, input.hits, s.target());
    if (win.height == 1) return;
    if (s.tab == .config) return @import("config_view.zig").render(&s.config, a, win, pal, lang, input.hits, &port);
    if (win.height == 2) return s.footer(pal, win, words, input.hits, false);
    // Keep at least one scrollable row, even on very short screens.
    var top: u16 = if (win.height >= 4) 2 else 1;
    if ((s.tab == .usage or s.tab == .stats) and win.height >= 4) {
        const modes_y: u16 = if (win.height >= 5) 2 else 1;
        if (s.tab == .stats)
            tabs(pal, body, modes_y, &words.stats_modes, @backingInt(s.stats.mode), .default, input.hits, s.target())
        else
            tabs(pal, body, modes_y, &words.modes, @backingInt(s.usage.mode), .default, input.hits, s.target());
        top = @min(4, win.height - 2);
    }
    const page = win.height - top - 1;
    var lines = try s.layout(a, body.width, page, input);
    port = TextViewer.viewport(win, page, lines.len, x);
    // Without margins, reserve the last cell for the scrollbar only on overflow.
    if (port.cols() < body.width) {
        lines = try s.layout(a, port.cols(), page, input);
        port.total = lines.len;
    }
    const list = s.cursor();
    list.page = page;
    list.top = @min(list.top, lines.len -| page);
    for (lines[list.top..][0..@min(page, lines.len - list.top)], 0..) |line, i| {
        report.paintLine(pal, body, top + @as(u16, @intCast(i)), line);
    }
    s.footer(pal, win, words, input.hits, lines.len > page);
    port.top = list.top;
}

fn layout(s: *const Settings, a: std.mem.Allocator, width: u16, page: u16, input: Input) ![]const report.Line {
    const words = &i18n.of(input.lang).settings;
    return switch (s.tab) {
        .status => try Status.lines(a, width, input),
        .config => unreachable,
        .usage => switch (s.usage.mode) {
            .session => try Usage.sessionLines(a, width, input.meter, input.rows, words),
            .agents => try Usage.agentsLines(a, width, &s.usage, words),
        },
        .stats => try s.stats.lines(a, width, page, words),
    };
}
