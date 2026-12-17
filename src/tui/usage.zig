//! /usage and /cost: the current Session meter, this session's Agents ledger
//! and machine-wide Stats. The last two are loaded on workers.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Range = rt.stats.Range;
const Doc = @import("render_text.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Usage = @This();

pub const Tab = enum { session, agents, stats };

const range_labels: std.EnumArray(Range, []const u8) = .init(.{ .all = "all time", .week = "7d", .month = "30d" });

/// `agents`: read the agent ledger, on opening the Agents tab and on `r` there.
pub const Action = enum { none, close, agents };

tab: Tab = .session,
range: Range = .all,
/// The first body row in view, and the rows the last paint had room for.
top: usize = 0,
page: usize = 1,
/// Null while the worker reads the sessions.
stats: ?*rt.stats.Snapshot = null,
/// The worker could not read the sessions root.
failed: bool = false,
/// Null until the worker reads this session's agent ledger.
agents: ?*Agents = null,
/// The worker could not read the agent ledger.
agents_failed: bool = false,

pub fn deinit(u: *Usage) void {
    if (u.stats) |st| st.destroy();
    u.stats = null;
    if (u.agents) |ag| ag.destroy();
    u.agents = null;
}

/// The worker's result, which this takes: null when the sessions cannot be read.
pub fn loaded(u: *Usage, st: ?*rt.stats.Snapshot) void {
    if (u.stats) |old| old.destroy();
    u.stats = st;
    u.failed = st == null;
}

/// The ledger worker's result, which this takes: null when the ledger cannot be read.
pub fn agentsLoaded(u: *Usage, ag: ?*Agents) void {
    if (u.agents) |old| old.destroy();
    u.agents = ag;
    u.agents_failed = ag == null;
}

pub fn key(u: *Usage, k: v.Key, pasted: bool) Action {
    if (pasted) return .none;
    switch (k.codepoint) {
        v.Key.escape, 'q' => return .close,
        v.Key.left => return u.switchTab(std.enums.values(Tab).len - 1),
        v.Key.right, v.Key.tab => return u.switchTab(1),
        v.Key.up => u.top -|= 1,
        v.Key.down => u.top +|= 1,
        v.Key.page_up => u.top -|= u.page,
        v.Key.page_down => u.top +|= u.page,
        v.Key.home => u.top = 0,
        v.Key.end => u.top = std.math.maxInt(u32),
        'r' => switch (u.tab) {
            .session => {},
            .agents => return .agents,
            .stats => u.range = switch (u.range) {
                .all => .week,
                .week => .month,
                .month => .all,
            },
        },
        else => {},
    }
    return .none;
}

/// `step` tabs forward, wrapping; opening Agents reads the ledger again.
fn switchTab(u: *Usage, step: usize) Action {
    u.tab = @fromBackingInt(@intCast((@backingInt(u.tab) + step) % std.enums.values(Tab).len));
    u.top = 0;
    return if (u.tab == .agents) .agents else .none;
}

// ---- Agents ------------------------------------------------------------

/// This session's agent ledger: every run directory under `agents/`.
pub const Agents = struct {
    arena: std.heap.ArenaAllocator,
    sum: rt.ledger.Summary = .{},

    /// Read `session`'s ledger as `hanu usage --agents SID` does; no
    /// `agents` directory is a session without workers. Oldest first.
    pub fn load(gpa: A, io: Io, session: Io.Dir) !*Agents {
        try io.checkCancel();
        const ag = try gpa.create(Agents);
        ag.* = .{ .arena = .init(gpa) };
        errdefer ag.destroy();
        const dir = session.openDir(io, "agents", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return ag,
            else => return err,
        };
        defer dir.close(io);
        ag.sum = try rt.ledger.scanSession(ag.arena.allocator(), io, dir);
        try io.checkCancel();
        mem.sort(rt.ledger.Entry, ag.sum.entries.items, {}, older);
        return ag;
    }

    fn older(_: void, x: rt.ledger.Entry, y: rt.ledger.Entry) bool {
        if (x.started_ms != y.started_ms) return x.started_ms < y.started_ms;
        return mem.lessThan(u8, x.child_run, y.child_run);
    }

    pub fn destroy(ag: *Agents) void {
        const gpa = ag.arena.child_allocator;
        ag.arena.deinit();
        gpa.destroy(ag);
    }
};

const AgentCol = enum { run, state, model, turns, cost, children };
const gap = 2;

/// `$0.0812`, `~` when estimated, `—` when unknown.
fn money(a: A, micro: ?u64, estimated: bool) ![]const u8 {
    return if (micro) |n| try dollars(a, n, estimated) else "—";
}

/// The Agents tab: one row per worker this session's runs started, from the
/// ledger `hanu usage --agents SID` reads, and the total.
fn agentsLines(a: A, width: u16, u: *const Usage) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.put("this session", .muted);
    const ag = u.agents orelse {
        try l.end();
        try l.blank();
        try l.say(if (u.agents_failed) "Cannot read the agent ledger" else "loading…", .subtle);
        return l.list.items;
    };
    const sum = ag.sum;
    const entries = sum.entries.items;
    if (entries.len != 0) {
        try l.sep();
        try l.put(try a.print("{d} worker{s}", .{ entries.len, if (entries.len == 1) "" else "s" }), .muted);
    }
    try l.end();
    try l.blank();
    if (entries.len == 0 and !sum.invalid and !sum.truncated) {
        try l.say("no worker runs in this session", .subtle);
        return l.list.items;
    }
    const Cells = std.enums.EnumArray(AgentCol, []const u8);
    const rows = try a.alloc(Cells, entries.len + 2);
    rows[0] = .init(.{ .run = "run", .state = "state", .model = "model", .turns = "turns", .cost = "cost", .children = "children" });
    var estimated = false;
    var turns: u64 = 0;
    for (entries, rows[1..][0..entries.len]) |e, *r| {
        estimated = estimated or e.estimated;
        turns +|= e.turns;
        r.* = .init(.{
            .run = try a.print("{s}{s}", .{ e.child_run[0..6], kit.glyph.ellipsis }),
            .state = @tagName(e.state),
            .model = try Doc.single(a, e.model),
            .turns = try a.print("{d}", .{e.turns}),
            .cost = try money(a, e.cost_microusd, e.estimated),
            .children = try money(a, e.children_cost_microusd, false),
        });
    }
    // An unreadable entry leaves the total unknown, never a partial sum.
    const unknown: []const u8 = "—*";
    rows[rows.len - 1] = .init(.{
        .run = "total",
        .state = "",
        .model = "",
        .turns = try a.print("{d}", .{turns}),
        .cost = if (sum.invalid) unknown else try money(a, sum.own, estimated),
        .children = if (sum.invalid) unknown else try money(a, sum.descendants, false),
    });
    // Every column is as wide as its widest cell, so money is never cut.
    var widths: std.enums.EnumArray(AgentCol, u16) = .initFill(0);
    for (rows) |r| for (std.enums.values(AgentCol)) |c| {
        widths.set(c, @max(widths.get(c), theme.width(r.get(c))));
    };
    // Children, then model, turns, state and run go first on narrow panels;
    // `cut` is cut to the room left when it keeps `least` columns. Cost
    // always keeps its width.
    const Set = struct { cols: []const AgentCol, cut: ?AgentCol = null, least: u16 = 0 };
    const sets = [_]Set{
        .{ .cols = &.{ .run, .state, .model, .turns, .cost, .children }, .cut = .model, .least = 10 },
        .{ .cols = &.{ .run, .state, .model, .turns, .cost }, .cut = .model, .least = 10 },
        .{ .cols = &.{ .run, .state, .turns, .cost } },
        .{ .cols = &.{ .run, .state, .cost } },
        .{ .cols = &.{ .run, .cost }, .cut = .run, .least = 4 },
        .{ .cols = &.{.cost} },
    };
    const avail = width -| kit.item_x;
    const cols = for (sets) |set| {
        var need: u16 = 0;
        for (set.cols) |c| if (c != set.cut) {
            need +|= widths.get(c);
        };
        need +|= @as(u16, @intCast(set.cols.len - 1)) * gap;
        const cut = set.cut orelse if (need <= avail) break set.cols else continue;
        const room = avail -| need;
        if (room >= @min(widths.get(cut), set.least)) {
            widths.set(cut, @min(widths.get(cut), room));
            break set.cols;
        }
    } else sets[sets.len - 1].cols;
    for (rows, 0..) |r, i| {
        var x: u16 = kit.item_x;
        for (cols, 0..) |c, n| {
            const text = r.get(c);
            const tone: Tone = if (i == 0) .muted else if (mem.eql(u8, text, unknown)) .warning else .text;
            try l.at(x, text, tone, if (n + 1 == cols.len) null else x + widths.get(c));
            x += widths.get(c) + gap;
        }
        try l.end();
    }
    if (sum.invalid or sum.truncated) try l.blank();
    if (sum.invalid) try l.say("* unreadable entries skipped; total unknown", .muted);
    if (sum.truncated) try l.say("* ledger truncated at 256 entries per run", .muted);
    return l.list.items;
}

// ---- Stats -------------------------------------------------------------

pub const weeks = 52;
const days_shown = weeks * 7;

/// One model's responses on the current Session lineage.
pub const Row = struct {
    model: []const u8,
    input: u64 = 0,
    cached: u64 = 0,
    output: u64 = 0,
    /// The sum over the priced responses.
    cost: u64 = 0,
    requests: u64 = 0,
    priced: u64 = 0,
    estimated: bool = false,

    pub fn get(rows: *std.ArrayList(Row), a: A, model: []const u8) !*Row {
        for (rows.items) |*r| if (mem.eql(u8, r.model, model)) return r;
        try rows.ensureUnusedCapacity(a, 1);
        rows.appendAssumeCapacity(.{ .model = try a.dupe(u8, model) });
        return &rows.items[rows.items.len - 1];
    }

    pub fn clear(rows: *std.ArrayList(Row), a: A) void {
        for (rows.items) |r| a.free(r.model);
        rows.clearRetainingCapacity();
    }

    pub fn add(r: *Row, u: m.MeterSnapshot) void {
        r.input +|= u.input;
        r.cached +|= u.cached;
        r.output +|= u.output;
        r.requests += 1;
        if (u.cost_microusd) |c| {
            r.cost +|= c;
            r.priced += 1;
            r.estimated = r.estimated or u.cost_estimated;
        }
    }

    pub fn unpriced(r: Row) bool {
        return r.priced < r.requests;
    }
};

/// Monday of the first displayed week; today is in the last column.
pub fn firstDay(today: i64) i64 {
    return today - @mod(today + 3, 7) - (weeks - 1) * 7;
}

/// A heatmap cell's shade: 0 for no tokens, else 1 to 4 by quarter of the busiest day.
pub fn level(n: u64, max: u64) u8 {
    if (n == 0 or max == 0) return 0;
    const q = (@as(u128, n) * 4 + max - 1) / max;
    return @intCast(@max(1, @min(4, q)));
}

pub const shades = [_][]const u8{ "·", "░", "▒", "▓", "█" };

// ---- Layout ------------------------------------------------------------

const Tone = enum { text, subtle, muted, accent, warning };

/// Text at column `x`, cut at column `end`.
const Part = struct { x: u16, text: []const u8, tone: Tone = .text, end: ?u16 = null };

const Line = union(enum) {
    parts: []const Part,
    months: i64,
    heat: struct { weekday: u8, levels: []const u8 },
};

const Lines = struct {
    a: A,
    list: std.ArrayList(Line) = .empty,
    parts: std.ArrayList(Part) = .empty,
    x: u16 = kit.item_x,

    fn put(l: *Lines, text: []const u8, tone: Tone) !void {
        try l.parts.append(l.a, .{ .x = l.x, .text = text, .tone = tone });
        l.x += theme.width(text);
    }

    fn at(l: *Lines, x: u16, text: []const u8, tone: Tone, stop: ?u16) !void {
        try l.parts.append(l.a, .{ .x = x, .text = text, .tone = tone, .end = stop });
        l.x = x + theme.width(text);
    }

    fn sep(l: *Lines) !void {
        try l.put(kit.glyph.sep, .muted);
    }

    fn end(l: *Lines) !void {
        try l.list.append(l.a, .{ .parts = try l.parts.toOwnedSlice(l.a) });
        l.x = kit.item_x;
    }

    fn blank(l: *Lines) !void {
        try l.list.append(l.a, .{ .parts = &.{} });
    }

    fn say(l: *Lines, s: []const u8, tone: Tone) !void {
        try l.put(s, tone);
        try l.end();
    }
};

/// Exact dollars as the limits print them (`$0.42`, `$0.0481`), with `~`
/// when the provider omitted cache usage.
fn dollars(a: A, micro: u64, estimated: bool) ![]const u8 {
    var buf: [24]u8 = undefined;
    return a.print("{s}{s}", .{ if (estimated) "~" else "", m.feedback.dollars(&buf, micro) });
}

/// `812`, `41.2k`, `12.3M`.
fn count(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    const x: f64 = @floatFromInt(n);
    if (n < 1_000_000) return a.print("{d:.1}k", .{x / 1e3});
    if (n < 1_000_000_000) return a.print("{d:.1}M", .{x / 1e6});
    return a.print("{d:.1}G", .{x / 1e9});
}

const Col = enum { in, cached, out, cost, share };

// Exact dollars keep a space from the preceding column.
const col_width: std.EnumArray(Col, u16) = .init(.{ .in = 9, .cached = 9, .out = 9, .cost = 12, .share = 7 });

/// The model column and the numeric columns that fit `width`: share, then
/// cached go first; the model name is cut to what is left.
const Table = struct {
    cols: []const Col,
    model_w: u16,
    unpriced: std.ArrayList(u8) = .empty,

    fn of(rows: anytype, width: u16, share: bool) Table {
        const sets: []const []const Col = &.{ &.{ .in, .cached, .out, .cost, .share }, &.{ .in, .cached, .out, .cost }, &.{ .in, .out, .cost } };
        var longest: u16 = theme.width("model");
        for (rows) |r| longest = @max(longest, theme.width(r.model));
        for (sets[@intFromBool(!share)..]) |cols| {
            var numeric: u16 = 0;
            for (cols) |c| numeric += col_width.get(c);
            const room = width -| kit.item_x -| numeric;
            if (room >= 10 or cols.len == 3) return .{ .cols = cols, .model_w = @min(longest, room) };
        }
        unreachable;
    }

    fn head(t: Table, l: *Lines) !void {
        try l.at(kit.item_x, "model", .muted, kit.item_x + t.model_w);
        var x = kit.item_x + t.model_w;
        for (t.cols) |c| {
            x += col_width.get(c);
            try l.at(x - theme.width(@tagName(c)), @tagName(c), .muted, null);
        }
        try l.end();
    }

    fn row(t: *Table, l: *Lines, r: Row, total: u64) !void {
        const a = l.a;
        const model = try Doc.single(a, r.model);
        if (r.unpriced()) {
            if (t.unpriced.items.len != 0) try t.unpriced.appendSlice(a, ", ");
            try t.unpriced.appendSlice(a, model);
        }
        try l.at(kit.item_x, model, .text, kit.item_x + t.model_w);
        var x = kit.item_x + t.model_w;
        for (t.cols) |c| {
            x += col_width.get(c);
            const cell: []const u8 = switch (c) {
                .in => try count(a, r.input),
                .cached => try count(a, r.cached),
                .out => try count(a, r.output),
                .cost => if (r.priced == 0) "—*" else if (r.unpriced()) try a.print("{s}*", .{try dollars(a, r.cost, r.estimated)}) else try dollars(a, r.cost, r.estimated),
                .share => if (total == 0 or r.priced == 0) "—" else try a.print("{d}%", .{@as(u128, r.cost) * 100 / total}),
            };
            try l.at(x - theme.width(cell), cell, if (c == .cost and r.unpriced()) .warning else .text, null);
        }
        try l.end();
    }

    fn priceNote(t: Table, l: *Lines) !void {
        if (t.unpriced.items.len > 0) try l.say(try l.a.print("* no price for {s}; set it in the model catalog", .{t.unpriced.items}), .muted);
    }
};

/// The Session tab: `meter` is the view's budget usage, the footer's numbers.
fn sessionLines(a: A, width: u16, meter: m.MeterSnapshot, rows: []const Row) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.say("this session", .muted);
    if (meter.turn == 0) {
        try l.blank();
        try l.say("no responses yet", .subtle);
        return l.list.items;
    }
    try l.put("cost ", .subtle);
    try l.put(try money(a, meter.cost_microusd, meter.cost_estimated), .text);
    try l.sep();
    try l.put("cache hit ", .subtle);
    try l.put(if (meter.input == 0) "—" else try a.print("{d}%", .{@as(u128, meter.cached) * 100 / meter.input}), .text);
    try l.sep();
    try l.put(try a.print("{d} request{s}", .{ meter.turn, if (meter.turn == 1) "" else "s" }), .text);
    try l.end();
    try l.blank();
    var t: Table = .of(rows, width, false);
    try t.head(&l);
    for (rows) |r| try t.row(&l, r, 0);
    if (meter.cost_microusd == null) {
        try l.blank();
        try t.priceNote(&l);
    }
    return l.list.items;
}

/// The heatmap needs this many columns; narrower panels keep the table only.
pub const heat_width = 60;
const heat_x = kit.item_x + 4;

/// Always shade the visible weeks from all time, independent of the table range.
fn heatmap(l: *Lines, st: *const rt.stats.Snapshot) !void {
    const first = firstDay(st.today);
    var days = mem.reverseIterator(st.summary(.all).days);
    var tokens: [days_shown]u64 = @splat(0);
    var peak: u64 = 0;
    while (days.next()) |day| {
        if (day.day < first) break;
        if (day.day > st.today) continue;
        tokens[@intCast(day.day - first)] = day.totals.tokens();
        peak = @max(peak, day.totals.tokens());
    }
    const today: usize = @intCast(st.today - first);
    try l.list.append(l.a, .{ .months = first });
    for (0..7) |d| {
        const levels = try l.a.alloc(u8, 1 + (today - d) / 7);
        for (levels, 0..) |*shade, c| shade.* = level(tokens[c * 7 + d], peak);
        try l.list.append(l.a, .{ .heat = .{ .weekday = @intCast(d), .levels = levels } });
    }
    try l.blank();
}

fn statsLines(a: A, width: u16, u: *const Usage) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.put("this machine", .muted);
    try l.sep();
    try l.put(range_labels.get(u.range), .muted);
    // `r  all time · 7d · 30d` flush right when it fits.
    var hint: u16 = 2;
    for (std.enums.values(Range), 0..) |r, i| hint += theme.width(range_labels.get(r)) + if (i == 0) 0 else theme.width(kit.glyph.sep);
    if (width >= l.x + 4 + hint) {
        l.x = width - hint - 1;
        try l.put("r ", .subtle);
        for (std.enums.values(Range), 0..) |r, i| {
            if (i != 0) try l.sep();
            try l.put(range_labels.get(r), if (r == u.range) .accent else .muted);
        }
    }
    try l.end();
    try l.blank();
    const st = u.stats orelse {
        try l.say(if (u.failed) "Cannot read the sessions" else "loading…", .subtle);
        return l.list.items;
    };
    if (width >= heat_width) try heatmap(&l, st);
    const t: *const rt.stats.Summary = st.summary(u.range);
    const sum = t.totals;
    const unpriced = sum.priced < sum.requests;
    try l.put(try a.print("sessions {d}", .{t.sessions}), .text);
    try l.sep();
    try l.put(try a.print("active days {d}", .{t.days.len}), .text);
    try l.sep();
    try l.put("total ", .text);
    try l.put(if (sum.priced == 0) "—" else try a.print("{s}{s}", .{ try dollars(a, sum.cost_microusd, sum.estimated), if (unpriced) "*" else "" }), .text);
    try l.end();
    try l.blank();
    var table: Table = .of(t.models, width, true);
    if (t.models.len == 0) {
        try l.say("no responses in this range", .subtle);
    } else {
        try table.head(&l);
        for (t.models) |r| try table.row(&l, .{
            .model = r.model,
            .input = r.totals.input,
            .cached = r.totals.cached,
            .output = r.totals.output,
            .requests = r.totals.requests,
            .priced = r.totals.priced,
            .cost = r.totals.cost_microusd,
            .estimated = r.totals.estimated,
        }, sum.cost_microusd);
    }
    if (unpriced or st.unreadable != 0) try l.blank();
    try table.priceNote(&l);
    if (st.unreadable != 0) try l.say(try a.print("{d} session{s} unreadable", .{ st.unreadable, if (st.unreadable == 1) "" else "s" }), .muted);
    return l.list.items;
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn month(day: i64) u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, day) * std.time.s_per_day) };
    return es.getEpochDay().calculateYearDay().calculateMonthDay().month.numeric();
}

fn style(pal: *const theme.Palette, tone: Tone) v.Style {
    return .{ .fg = switch (tone) {
        .text => pal.text,
        .subtle => pal.subtle,
        .muted => pal.muted,
        .accent => pal.accent,
        .warning => pal.warning,
    } };
}

fn paintLine(pal: *const theme.Palette, w: v.Window, y: u16, line: Line) void {
    switch (line) {
        .parts => |parts| for (parts) |p| {
            const room = if (p.end) |e| w.child(.{ .width = @min(e, w.width) }) else w;
            _ = pal.write(room, y, p.x, p.text, style(pal, p.tone));
        },
        .months => |first| {
            var free: u16 = heat_x;
            var last: u8 = 0;
            for (0..weeks) |c| {
                const mo = month(first + @as(i64, @intCast(c)) * 7);
                defer last = mo;
                const x = heat_x + @as(u16, @intCast(c));
                if (mo == last or x < free) continue;
                // The first column's month only when its label has room before the next.
                if (c == 0 and month(first + 21) != mo) continue;
                free = pal.write(w, y, x, months[mo - 1], .{ .fg = pal.muted }) + 1;
            }
        },
        .heat => |heat| {
            const d = heat.weekday;
            if (d % 2 == 0 and d < 6) _ = pal.write(w, y, kit.item_x, ([_][]const u8{ "Mon", "Wed", "Fri" })[d / 2], .{ .fg = pal.muted });
            for (heat.levels, 0..) |lv, c| {
                _ = pal.write(w, y, heat_x + @as(u16, @intCast(c)), shades[lv], .{ .fg = if (lv == 0) pal.border else pal.accent });
            }
        },
    }
}

/// Paint the panel under its `▔` edge.
pub fn render(u: *Usage, a: A, win: v.Window, pal: *const theme.Palette, meter: m.MeterSnapshot, session: []const Row) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    kit.panelEdge(pal, win, 0, pal.border);
    if (win.height < 2) return;
    var x: u16 = kit.item_x;
    for (std.enums.values(Tab), 0..) |tab, i| {
        if (i != 0) x = kit.separator(pal, win, 1, x, .default);
        const on = tab == u.tab;
        x = pal.write(win, 1, x, switch (tab) {
            .session => "Session",
            .agents => "Agents",
            .stats => "Stats",
        }, .{ .fg = if (on) pal.accent else pal.muted, .bold = on });
    }
    // Right-aligned columns and hints end at the right margin, as /resume.
    const body = kit.bottomPanel(win);
    const refresh: []const u8 = switch (u.tab) {
        .session => "",
        .agents => "r refresh",
        .stats => "r all/7d/30d",
    };
    var keys: std.ArrayList([]const u8) = .empty;
    try keys.appendSlice(a, &.{ "←/→/Tab tab", "↑/↓ scroll" });
    if (refresh.len != 0) try keys.append(a, refresh);
    try keys.append(a, "esc");
    _ = kit.hintsRight(pal, body, 1, keys.items, x + 2, .default);
    const top = 2;
    const rows: usize = win.height -| top;
    const lines = switch (u.tab) {
        .session => try sessionLines(a, body.width, meter, session),
        .agents => try agentsLines(a, body.width, u),
        .stats => try statsLines(a, body.width, u),
    };
    u.page = @max(1, rows);
    u.top = @min(u.top, lines.len -| rows);
    for (lines[u.top..][0..@min(rows, lines.len - u.top)], 0..) |line, i| paintLine(pal, body, top + @as(u16, @intCast(i)), line);
}

test {
    _ = @import("usage_test.zig");
}
