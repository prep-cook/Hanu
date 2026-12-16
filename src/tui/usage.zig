//! /usage, and /cost with it: a bottom panel like /resume with two tabs.
//! Session shows this session's meter, the numbers the footer and /context
//! read; Stats reads every session on this machine, as Ctrl+A in /resume
//! lists them, on a worker.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Sessions = @import("sessions.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Usage = @This();

pub const Tab = enum { session, stats };

/// Which responses the Stats table and totals count. The heatmap always
/// shows the last 52 weeks.
pub const Range = enum {
    all,
    week,
    month,

    pub fn label(r: Range) []const u8 {
        return switch (r) {
            .all => "all time",
            .week => "7d",
            .month => "30d",
        };
    }

    fn since(r: Range, now_ms: i64) i64 {
        return switch (r) {
            .all => std.math.minInt(i64),
            .week => now_ms - 7 * ms_per_day,
            .month => now_ms - 30 * ms_per_day,
        };
    }
};

pub const Action = enum { none, close };

tab: Tab = .session,
range: Range = .all,
/// The first body row in view, and the rows the last paint had room for.
top: usize = 0,
page: usize = 1,
/// Null while the worker reads the sessions.
stats: ?*Stats = null,
/// The worker could not read the sessions root.
failed: bool = false,

pub fn deinit(u: *Usage) void {
    if (u.stats) |st| st.destroy();
    u.stats = null;
}

/// The worker's result, which this takes: null when the sessions cannot be read.
pub fn loaded(u: *Usage, st: ?*Stats) void {
    u.deinit();
    u.stats = st;
    u.failed = st == null;
}

pub fn key(u: *Usage, k: v.Key, pasted: bool) Action {
    if (pasted) return .none;
    switch (k.codepoint) {
        v.Key.escape, 'q' => return .close,
        v.Key.left, v.Key.right, v.Key.tab => return u.switchTab(),
        v.Key.up => u.top -|= 1,
        v.Key.down => u.top +|= 1,
        v.Key.page_up => u.top -|= u.page,
        v.Key.page_down => u.top +|= u.page,
        v.Key.home => u.top = 0,
        v.Key.end => u.top = std.math.maxInt(u32),
        'r' => if (u.tab == .stats) {
            u.range = switch (u.range) {
                .all => .week,
                .week => .month,
                .month => .all,
            };
        },
        else => {},
    }
    return .none;
}

fn switchTab(u: *Usage) Action {
    u.tab = if (u.tab == .session) .stats else .session;
    u.top = 0;
    return .none;
}

// ---- Stats -------------------------------------------------------------

const ms_per_day = std.time.ms_per_day;
pub const weeks = 52;
const days_shown = weeks * 7;

/// One model's responses.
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

    fn add(r: *Row, u: m.MeterSnapshot) void {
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

    fn merge(r: *Row, o: Row) void {
        r.input +|= o.input;
        r.cached +|= o.cached;
        r.output +|= o.output;
        r.cost +|= o.cost;
        r.requests += o.requests;
        r.priced += o.priced;
        r.estimated = r.estimated or o.estimated;
    }

    pub fn unpriced(r: Row) bool {
        return r.priced < r.requests;
    }

    fn tokens(r: Row) u64 {
        return r.input +| r.output;
    }
};

/// What one range counts.
pub const Totals = struct {
    rows: std.ArrayList(Row) = .empty,
    /// Sessions with a response in the range.
    sessions: usize = 0,
    /// UTC days with a response in the range.
    days: std.AutoHashMapUnmanaged(i64, void) = .empty,
    cost: u64 = 0,
    estimated: bool = false,
    unpriced: bool = false,

    fn row(t: *Totals, a: A, model: []const u8) !*Row {
        for (t.rows.items) |*r| if (mem.eql(u8, r.model, model)) return r;
        try t.rows.append(a, .{ .model = model });
        return &t.rows.items[t.rows.items.len - 1];
    }

    fn finish(t: *Totals) void {
        mem.sort(Row, t.rows.items, {}, larger);
        for (t.rows.items) |r| {
            t.cost +|= r.cost;
            t.estimated = t.estimated or r.estimated;
            t.unpriced = t.unpriced or r.unpriced();
        }
    }

    fn larger(_: void, x: Row, y: Row) bool {
        if (x.cost != y.cost) return x.cost > y.cost;
        if (x.tokens() != y.tokens()) return x.tokens() > y.tokens();
        return mem.lessThan(u8, x.model, y.model);
    }
};

/// Every recorded response on this machine, by model, per range, and per
/// UTC day for the heatmap.
pub const Stats = struct {
    arena: std.heap.ArenaAllocator,
    now_ms: i64,
    ranges: std.enums.EnumArray(Range, Totals) = .initFill(.{}),
    /// Input plus output tokens per UTC day, from the Monday of the first week.
    heat: [days_shown]u64 = @splat(0),
    first_day: i64,
    /// Sessions whose journal could not be read or verified; not counted.
    unreadable: usize = 0,

    pub fn create(gpa: A, now_ms: i64) !*Stats {
        const st = try gpa.create(Stats);
        const day = @divFloor(now_ms, ms_per_day);
        st.* = .{ .arena = .init(gpa), .now_ms = now_ms, .first_day = day - weekday(day) - (weeks - 1) * 7 };
        return st;
    }

    pub fn destroy(st: *Stats) void {
        const gpa = st.arena.child_allocator;
        st.arena.deinit();
        gpa.destroy(st);
    }

    /// Read every session under `root`, the sessions root. Cancelable
    /// between sessions.
    pub fn load(gpa: A, io: Io, root: Io.Dir, now_ms: i64) !*Stats {
        const st = try create(gpa, now_ms);
        errdefer st.destroy();
        try Sessions.each(io, root, st);
        st.finish();
        return st;
    }

    pub fn visit(st: *Stats, io: Io, project: []const u8, id: []const u8, dir: Io.Dir) !void {
        _ = project;
        _ = id;
        try io.checkCancel();
        var one: One = .{ .st = st, .io = io };
        defer one.deinit();
        const ok = rt.inventory.stream(st.arena.child_allocator, io, dir, &one) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => false,
        };
        try one.end(ok);
    }

    /// `visit` over a journal already read: its verified, published batches.
    pub fn add(st: *Stats, sv: *const rt.inventory.Salvage) !void {
        var one: One = .{ .st = st };
        defer one.deinit();
        for (sv.batches) |b| if (b.verified and b.published) try one.record(b.nodes);
        try one.end(sv.bad.len == 0);
    }

    pub fn finish(st: *Stats) void {
        for (std.enums.values(Range)) |r| st.ranges.getPtr(r).finish();
    }

    fn today(st: *const Stats) i64 {
        return @divFloor(st.now_ms, ms_per_day);
    }
};

/// One session's completed responses on every branch, summed as its
/// journal is read and added to the totals only once all of it reads clean,
/// under the model its root records. A journal with a bad line is skipped and
/// counted.
const One = struct {
    st: *Stats,
    io: ?Io = null,
    model: std.ArrayList(u8) = .empty,
    rooted: bool = false,
    records: usize = 0,
    rows: std.enums.EnumArray(Range, Row) = .initFill(.{ .model = "" }),
    days: std.enums.EnumArray(Range, std.AutoHashMapUnmanaged(i64, void)) = .initFill(.empty),
    heat: [days_shown]u64 = @splat(0),

    fn gpa(o: *const One) A {
        return o.st.arena.child_allocator;
    }

    fn deinit(o: *One) void {
        o.model.deinit(o.gpa());
        for (std.enums.values(Range)) |r| o.days.getPtr(r).deinit(o.gpa());
    }

    /// One batch's nodes, valid only during the call.
    pub fn record(o: *One, nodes: []const m.EventNode) !void {
        if (o.io) |io| try io.checkCancel();
        o.records += 1;
        const st = o.st;
        for (nodes) |n| switch (n.kind) {
            .session_init => |init| if (n.id == .root) {
                o.model.clearRetainingCapacity();
                try o.model.appendSlice(o.gpa(), init.model);
                o.rooted = true;
            },
            .model_turn => |turn| if (turn.status == .completed) {
                const day = @divFloor(n.ts_ms, ms_per_day);
                const i = day - st.first_day;
                if (i >= 0 and i < days_shown) o.heat[@intCast(i)] +|= turn.usage.input +| turn.usage.output;
                for (std.enums.values(Range)) |r| if (n.ts_ms >= r.since(st.now_ms)) {
                    o.rows.getPtr(r).add(turn.usage);
                    try o.days.getPtr(r).put(o.gpa(), day, {});
                };
            },
            else => {},
        };
    }

    /// Add the sums when the whole journal read clean.
    fn end(o: *One, clean: bool) !void {
        const st = o.st;
        // No journal: a session that never started.
        if (o.records == 0 and clean) return;
        if (!clean or !o.rooted) {
            st.unreadable += 1;
            return;
        }
        const a = st.arena.allocator();
        const name = try a.dupe(u8, o.model.items);
        for (std.enums.values(Range)) |r| {
            const part = o.rows.get(r);
            if (part.requests == 0) continue;
            const t = st.ranges.getPtr(r);
            (try t.row(a, name)).merge(part);
            var it = o.days.getPtr(r).keyIterator();
            while (it.next()) |day| try t.days.put(a, day.*, {});
            t.sessions += 1;
        }
        for (&st.heat, o.heat) |*cell, n| cell.* +|= n;
    }
};

/// Monday is 0; the first epoch day was a Thursday.
fn weekday(day: i64) i64 {
    return @mod(day + 3, 7);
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
    months,
    /// Monday is 0.
    heat: u8,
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

fn colHead(c: Col) []const u8 {
    return switch (c) {
        .in => "in",
        .cached => "cached",
        .out => "out",
        .cost => "cost",
        .share => "share",
    };
}

fn colWidth(c: Col) u16 {
    return switch (c) {
        .in, .cached, .out => 9,
        // `$12.345678`: exact dollars, a space before.
        .cost => 12,
        .share => 7,
    };
}

/// The model column and the numeric columns that fit `width`: share, then
/// cached go first; the model name is cut to what is left.
const Table = struct {
    cols: []const Col,
    model_w: u16,

    fn of(rows: []const Row, width: u16, share: bool) Table {
        const sets: []const []const Col = &.{ &.{ .in, .cached, .out, .cost, .share }, &.{ .in, .cached, .out, .cost }, &.{ .in, .out, .cost } };
        var longest: u16 = theme.width("model");
        for (rows) |r| longest = @max(longest, theme.width(r.model));
        for (sets[@intFromBool(!share)..]) |cols| {
            var numeric: u16 = 0;
            for (cols) |c| numeric += colWidth(c);
            const room = width -| kit.item_x -| numeric;
            if (room >= 10 or cols.len == 3) return .{ .cols = cols, .model_w = @min(longest, room) };
        }
        unreachable;
    }

    fn head(t: Table, l: *Lines) !void {
        try l.at(kit.item_x, "model", .muted, kit.item_x + t.model_w);
        var x = kit.item_x + t.model_w;
        for (t.cols) |c| {
            x += colWidth(c);
            try l.at(x - theme.width(colHead(c)), colHead(c), .muted, null);
        }
        try l.end();
    }

    fn row(t: Table, l: *Lines, r: Row, total: u64) !void {
        const a = l.a;
        try l.at(kit.item_x, r.model, .text, kit.item_x + t.model_w);
        var x = kit.item_x + t.model_w;
        for (t.cols) |c| {
            x += colWidth(c);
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
};

/// `* no price for a, b; set it in the model catalog`, or nothing.
fn priceNote(l: *Lines, rows: []const Row) !void {
    var names: std.ArrayList(u8) = .empty;
    for (rows) |r| if (r.unpriced()) {
        if (names.items.len != 0) try names.appendSlice(l.a, ", ");
        try names.appendSlice(l.a, r.model);
    };
    if (names.items.len == 0) return;
    try l.say(try l.a.print("* no price for {s}; set it in the model catalog", .{names.items}), .muted);
}

/// The Session tab: `meter` is the view's budget usage, the footer's numbers.
fn sessionLines(a: A, width: u16, meter: m.MeterSnapshot, recorded: []const u8, current: []const u8) ![]const Line {
    // Until responses record their model, the session's usage is credited to
    // the one it started with, as Stats does.
    const model = recorded;
    var l: Lines = .{ .a = a };
    try l.say("this session", .muted);
    if (meter.turn == 0) {
        try l.blank();
        try l.say("no responses yet", .subtle);
        return l.list.items;
    }
    const r: Row = .{
        .model = model,
        .input = meter.input,
        .cached = meter.cached,
        .output = meter.output,
        .cost = meter.cost_microusd orelse 0,
        .requests = meter.turn,
        .priced = if (meter.cost_microusd != null) meter.turn else 0,
        .estimated = meter.cost_estimated,
    };
    try l.put("cost ", .subtle);
    try l.put(if (meter.cost_microusd) |c| try dollars(a, c, meter.cost_estimated) else "—", .text);
    try l.sep();
    try l.put("cache hit ", .subtle);
    try l.put(if (meter.input == 0) "—" else try a.print("{d}%", .{@as(u128, meter.cached) * 100 / meter.input}), .text);
    try l.sep();
    try l.put(try a.print("{d} request{s}", .{ meter.turn, if (meter.turn == 1) "" else "s" }), .text);
    try l.end();
    try l.blank();
    const rows = [_]Row{r};
    const t: Table = .of(&rows, width, false);
    try t.head(&l);
    try t.row(&l, r, 0);
    const moved = !mem.eql(u8, recorded, current);
    if (r.unpriced() or moved) try l.blank();
    if (r.unpriced()) try priceNote(&l, &rows);
    if (moved) try l.say(try a.print("model changed on resume; usage is shown under {s}", .{recorded}), .muted);
    return l.list.items;
}

/// The heatmap needs this many columns; narrower panels keep the table only.
pub const heat_width = 60;
const heat_x = kit.item_x + 4;

fn statsLines(a: A, width: u16, u: *const Usage) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.put("this machine", .muted);
    try l.sep();
    try l.put(u.range.label(), .muted);
    // `r  all time · 7d · 30d` flush right when it fits.
    var hint: u16 = 2;
    for (std.enums.values(Range), 0..) |r, i| hint += theme.width(r.label()) + if (i == 0) 0 else theme.width(kit.glyph.sep);
    if (width >= l.x + 4 + hint) {
        l.x = width - hint - 1;
        try l.put("r ", .subtle);
        for (std.enums.values(Range), 0..) |r, i| {
            if (i != 0) try l.sep();
            try l.put(r.label(), if (r == u.range) .accent else .muted);
        }
    }
    try l.end();
    try l.blank();
    const st = u.stats orelse {
        try l.say(if (u.failed) "Cannot read the sessions" else "loading…", .subtle);
        return l.list.items;
    };
    if (width >= heat_width) {
        try l.list.append(a, .months);
        for (0..7) |d| try l.list.append(a, .{ .heat = @intCast(d) });
        try l.blank();
    }
    const t = st.ranges.getPtrConst(u.range);
    try l.put(try a.print("sessions {d}", .{t.sessions}), .text);
    try l.sep();
    try l.put(try a.print("active days {d}", .{t.days.count()}), .text);
    try l.sep();
    try l.put("total ", .text);
    var priced = false;
    for (t.rows.items) |r| priced = priced or r.priced != 0;
    // No price at all: nothing to add up.
    try l.put(if (!priced) "—" else try a.print("{s}{s}", .{ try dollars(a, t.cost, t.estimated), if (t.unpriced) "*" else "" }), .text);
    try l.end();
    try l.blank();
    if (t.rows.items.len == 0) {
        try l.say("no responses in this range", .subtle);
    } else {
        const table: Table = .of(t.rows.items, width, true);
        try table.head(&l);
        for (t.rows.items) |r| try table.row(&l, r, t.cost);
    }
    if (t.unpriced or st.unreadable != 0) try l.blank();
    try priceNote(&l, t.rows.items);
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

fn paintLine(pal: *const theme.Palette, w: v.Window, y: u16, line: Line, st: ?*const Stats) void {
    switch (line) {
        .parts => |parts| for (parts) |p| {
            const room = if (p.end) |e| w.child(.{ .width = @min(e, w.width) }) else w;
            _ = pal.write(room, y, p.x, p.text, style(pal, p.tone));
        },
        .months => {
            const s = st orelse return;
            var free: u16 = heat_x;
            var last: u8 = 0;
            for (0..weeks) |c| {
                const mo = month(s.first_day + @as(i64, @intCast(c)) * 7);
                defer last = mo;
                const x = heat_x + @as(u16, @intCast(c));
                if (mo == last or x < free) continue;
                // The first column's month only when its label has room before the next.
                if (c == 0 and month(s.first_day + 21) != mo) continue;
                free = pal.write(w, y, x, months[mo - 1], .{ .fg = pal.muted }) + 1;
            }
        },
        .heat => |d| {
            const s = st orelse return;
            if (d % 2 == 0 and d < 6) _ = pal.write(w, y, kit.item_x, ([_][]const u8{ "Mon", "Wed", "Fri" })[d / 2], .{ .fg = pal.muted });
            var max: u64 = 0;
            for (s.heat) |n| max = @max(max, n);
            for (0..weeks) |c| {
                const i = c * 7 + d;
                if (s.first_day + @as(i64, @intCast(i)) > s.today()) break;
                const lv = level(s.heat[i], max);
                _ = pal.write(w, y, heat_x + @as(u16, @intCast(c)), shades[lv], .{ .fg = if (lv == 0) pal.border else pal.accent });
            }
        },
    }
}

/// Paint the panel under its `▔` edge. `meter` is the view's; `recorded` the
/// model the session started with, `current` the one it runs now.
pub fn render(u: *Usage, a: A, win: v.Window, pal: *const theme.Palette, meter: m.MeterSnapshot, recorded: []const u8, current: []const u8) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    kit.panelEdge(pal, win, 0, pal.border);
    if (win.height < 2) return;
    var x: u16 = kit.item_x;
    for (std.enums.values(Tab), 0..) |tab, i| {
        if (i != 0) x = kit.separator(pal, win, 1, x, .default);
        const on = tab == u.tab;
        x = pal.write(win, 1, x, if (tab == .session) "Session" else "Stats", .{ .fg = if (on) pal.accent else pal.muted, .bold = on });
    }
    _ = kit.hintsRight(pal, win, 1, &.{ "←/→ tab", "esc" }, x + 2, .default);
    const top = 2;
    const rows: usize = win.height -| top;
    // Off the last column, as /resume.
    const body = theme.strip(win, 0, win.width -| 1);
    const lines = switch (u.tab) {
        .session => try sessionLines(a, body.width, meter, recorded, current),
        .stats => try statsLines(a, body.width, u),
    };
    u.page = @max(1, rows);
    u.top = @min(u.top, lines.len -| rows);
    for (lines[u.top..][0..@min(rows, lines.len - u.top)], 0..) |line, i| paintLine(pal, body, top + @as(u16, @intCast(i)), line, u.stats);
}

// ---- Tests -------------------------------------------------------------

const testing = std.testing;

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y) orelse break;
        try out.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return mem.trimEnd(u8, out.items, " ");
}

fn screenText(a: A, w: v.Window) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..w.height) |y| {
        try out.appendSlice(a, try rowText(a, w, @intCast(y)));
        try out.append(a, '\n');
    }
    return out.items;
}

fn has(text: []const u8, needle: []const u8) bool {
    return mem.find(u8, text, needle) != null;
}

const day0: i64 = 20_000 * ms_per_day; // 2024-10-04, a Friday
const now: i64 = day0 + 12 * std.time.ms_per_hour;

fn response(ts: i64, input: u64, cached: u64, output: u64, cost: ?u64) m.EventNode {
    return .{ .id = @fromBackingInt(@intCast(1)), .parent_id = .root, .ts_ms = ts, .kind = .{ .model_turn = .{ .usage = .{ .input = input, .cached = cached, .output = output, .cost_microusd = cost } } } };
}

fn salvage(a: A, model: []const u8, turns: []const m.EventNode) !rt.inventory.Salvage {
    const nodes = try a.alloc(m.EventNode, turns.len + 1);
    nodes[0] = .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .base_env_hash = m.BlobHash.of(""), .model = model, .prompt_hash = m.BlobHash.of("") } } };
    @memcpy(nodes[1..], turns);
    const batches = try a.alloc(@typeInfo(@FieldType(rt.inventory.Salvage, "batches")).pointer.child, 1);
    batches[0] = .{ .line = 1, .nodes = nodes, .verified = true, .published = true };
    return .{ .meta = null, .meta_error = null, .batches = batches, .lineage = &.{}, .complete = true, .bad = &.{}, .journal_mtime_ms = null };
}

test "Session: the totals are the meter's, one row for the model; cache hit is cached over input" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // The view's budget accumulates responses exactly as the footer reads them.
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 30_000, .cached = 20_000, .output = 2_000, .cost_microusd = 300_000 });
    b = b.measured(.{ .input = 11_200, .cached = 10_500, .output = 1_100, .cost_microusd = 120_000 });
    var u: Usage = .{};
    defer u.deinit();
    const w = try testWindow(a, 120, 14);
    try u.render(a, w, theme.palette(.main), b.usage, "gpt-6.2-sol", "gpt-6.2-sol");
    const text = try screenText(a, w);
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 1), "  Session · Stats"));
    try testing.expect(has(text, "this session"));
    try testing.expect(has(text, "cost $0.42 · cache hit 74% · 2 requests"));
    try testing.expect(has(text, "gpt-6.2-sol"));
    try testing.expect(has(text, "41.2k"));
    try testing.expect(has(text, "30.5k"));
    try testing.expect(has(text, "3.1k"));
    try testing.expect(!has(text, "no price"));
    // The same number the meter holds, never a second sum.
    try testing.expectEqual(@as(?u64, 420_000), b.usage.cost_microusd);
}

test "Session: an unpriced model shows — and the catalog footnote, never a guess" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 2_000, .output = 400 });
    var u: Usage = .{};
    const w = try testWindow(a, 80, 14);
    try u.render(a, w, theme.palette(.main), b.usage, "other-model", "other-model");
    const text = try screenText(a, w);
    try testing.expect(has(text, "cost — · cache hit 0% · 1 request"));
    try testing.expect(has(text, "—*"));
    try testing.expect(has(text, "* no price for other-model; set it in the model catalog"));
    // No response yet: no table.
    var empty: Usage = .{};
    const e = try testWindow(a, 80, 8);
    try empty.render(a, e, theme.palette(.main), .{}, "m", "m");
    try testing.expect(has(try screenText(a, e), "no responses yet"));
}

test "Stats: several sessions add up by model; a corrupt one is skipped and counted" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const st = try Stats.create(testing.allocator, now);
    defer st.destroy();
    try st.add(&try salvage(a, "sol", &.{ response(now - 1000, 1000, 500, 100, 2_000_000), response(now - 2000, 1000, 0, 100, 1_000_000) }));
    try st.add(&try salvage(a, "sol", &.{response(now - 3 * ms_per_day, 4000, 1000, 400, 1_000_000)}));
    try st.add(&try salvage(a, "free", &.{response(now - 40 * ms_per_day, 500, 0, 50, null)}));
    var bad = try salvage(a, "sol", &.{response(now, 9, 9, 9, 9)});
    bad.bad = &.{.{ .line = 2, .reason = "hash" }};
    try st.add(&bad);
    st.finish();
    try testing.expectEqual(1, st.unreadable);
    const all = st.ranges.get(.all);
    try testing.expectEqual(3, all.sessions);
    try testing.expectEqual(3, all.days.count());
    try testing.expectEqual(4_000_000, all.cost);
    try testing.expect(all.unpriced);
    try testing.expectEqual(2, all.rows.items.len);
    const sol = all.rows.items[0];
    try testing.expectEqualStrings("sol", sol.model);
    try testing.expectEqual(6000, sol.input);
    try testing.expectEqual(1500, sol.cached);
    try testing.expectEqual(600, sol.output);
    try testing.expectEqual(3, sol.requests);
    try testing.expectEqualStrings("free", all.rows.items[1].model);
    try testing.expect(all.rows.items[1].priced == 0);
}

test "Stats: 7d and 30d count responses by their own time" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const st = try Stats.create(testing.allocator, now);
    defer st.destroy();
    // One session spans all three ranges.
    try st.add(&try salvage(a, "sol", &.{
        response(now - ms_per_day, 10, 0, 1, 1),
        response(now - 7 * ms_per_day + 1, 20, 0, 2, 2),
        response(now - 7 * ms_per_day - 1, 40, 0, 4, 4),
        response(now - 30 * ms_per_day - 1, 80, 0, 8, 8),
    }));
    try st.add(&try salvage(a, "old", &.{response(now - 200 * ms_per_day, 160, 0, 16, 16)}));
    st.finish();
    const week = st.ranges.get(.week);
    try testing.expectEqual(1, week.sessions);
    try testing.expectEqual(30, week.rows.items[0].input);
    try testing.expectEqual(3, week.cost);
    const mon = st.ranges.get(.month);
    try testing.expectEqual(70, mon.rows.items[0].input);
    try testing.expectEqual(1, mon.rows.items.len);
    const all = st.ranges.get(.all);
    try testing.expectEqual(2, all.sessions);
    try testing.expectEqual(4, all.days.count());
}

test "heatmap cells shade by quarter of the busiest day" {
    try testing.expectEqual(0, level(0, 100));
    try testing.expectEqual(1, level(1, 100));
    try testing.expectEqual(1, level(25, 100));
    try testing.expectEqual(2, level(26, 100));
    try testing.expectEqual(3, level(75, 100));
    try testing.expectEqual(4, level(76, 100));
    try testing.expectEqual(4, level(100, 100));
    try testing.expectEqual(4, level(std.math.maxInt(u64), std.math.maxInt(u64)));
    // Monday of the week 51 weeks before this one; today is in the last column.
    const st = try Stats.create(testing.allocator, now);
    defer st.destroy();
    try testing.expectEqual(0, weekday(st.first_day));
    const last = st.today() - st.first_day;
    try testing.expect(last >= (weeks - 1) * 7 and last < days_shown);
}

fn statsWindow(a: A, cols: u16, u: *Usage) !v.Window {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const st = try Stats.create(testing.allocator, now);
    try st.add(&try salvage(ar.allocator(), "gpt-6.2-sol-with-a-long-name", &.{ response(now - 1000, 12_300_000, 9_100_000, 1_200_000, 20_400_000), response(now - 9 * ms_per_day, 100, 0, 10, 100) }));
    try st.add(&try salvage(ar.allocator(), "other", &.{response(now - 2 * ms_per_day, 1_000, 0, 10, null)}));
    st.finish();
    u.loaded(st);
    u.tab = .stats;
    const w = try testWindow(a, cols, 30);
    try u.render(a, w, theme.palette(.main), .{}, "m", "m");
    return w;
}

test "Stats: the heatmap, the totals, a share per model; r cycles the range" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Usage = .{};
    defer u.deinit();
    const w = try statsWindow(a, 120, &u);
    const text = try screenText(a, w);
    try testing.expect(has(text, "this machine · all time"));
    try testing.expect(has(text, "r all time · 7d · 30d"));
    try testing.expect(has(text, "Mon "));
    try testing.expect(has(text, "█"));
    try testing.expect(has(text, "sessions 2 · active days 3 · total $20.4001*"));
    try testing.expect(has(text, "12.3M"));
    try testing.expect(has(text, "100%"));
    try testing.expect(has(text, "* no price for other; set it in the model catalog"));
    for (0..w.height) |y| {
        const row = try rowText(a, w, @intCast(y));
        if (mem.startsWith(u8, row, "  other ")) try testing.expect(mem.endsWith(u8, row, "—*      —"));
    }
    _ = u.key(.{ .codepoint = 'r' }, false);
    try u.render(a, w, theme.palette(.main), .{}, "m", "m");
    const week = try screenText(a, w);
    try testing.expect(has(week, "this machine · 7d"));
    try testing.expect(has(week, "sessions 2 · active days 2"));
    try testing.expect(has(week, "█")); // the heatmap still shows 52 weeks
    // ←/→ switch tabs; Esc closes.
    _ = u.key(.{ .codepoint = v.Key.left }, false);
    try testing.expectEqual(Tab.session, u.tab);
    try testing.expectEqual(Action.close, u.key(.{ .codepoint = v.Key.escape }, false));
}

test "Stats below 60 columns drops the heatmap, keeps the table and cuts names by width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Usage = .{};
    defer u.deinit();
    const w = try statsWindow(a, 50, &u);
    const text = try screenText(a, w);
    try testing.expect(!has(text, "Mon "));
    try testing.expect(!has(text, "█"));
    try testing.expect(has(text, "sessions 2"));
    try testing.expect(has(text, "gpt-6.2-sol" ++ kit.glyph.ellipsis) or has(text, "gpt-6.2-sol-" ++ kit.glyph.ellipsis) or has(text, "gpt-6.2-sol-w"));
    try testing.expect(has(text, kit.glyph.ellipsis));
    // Exact dollars keep a space from the column before.
    try testing.expect(has(text, " $20.400100") or has(text, " $20.4001"));
    try testing.expect(has(text, "12.3M"));
    for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= 50);
}

test "Stats says loading… until the worker delivers, and when the sessions cannot be read" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Usage = .{ .tab = .stats };
    const w = try testWindow(a, 80, 10);
    try u.render(a, w, theme.palette(.main), .{}, "m", "m");
    try testing.expect(has(try screenText(a, w), "loading…"));
    u.loaded(null);
    try u.render(a, w, theme.palette(.main), .{}, "m", "m");
    try testing.expect(has(try screenText(a, w), "Cannot read the sessions"));
}

/// Counts the bytes live at once through it.
const Peak = struct {
    child: A,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(p: *Peak) A {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(p: *Peak, old: usize, new: usize) void {
        p.live = p.live - old + new;
        p.peak = @max(p.peak, p.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const r = p.child.rawAlloc(len, al, ra) orelse return null;
        p.grow(0, len);
        return r;
    }
    fn resize(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(buf, al, len, ra)) return false;
        p.grow(buf.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const r = p.child.rawRemap(buf, al, len, ra) orelse return null;
        p.grow(buf.len, len);
        return r;
    }
    fn free(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(buf, al, ra);
        p.live -= buf.len;
    }
};

fn record(a: A, out: *std.ArrayList(u8), nodes: []const m.EventNode) !void {
    const canon = try std.json.Stringify.valueAlloc(a, nodes, .{});
    try out.print(a, "{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ &m.BlobHash.of(canon).hex(), canon });
}

/// A journal of `n` priced responses with `text_len`-byte answers, then `tail`.
fn journal(a: A, dir: Io.Dir, n: usize, text_len: usize, tail: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    const root = (try salvage(a, "sol", &.{})).batches[0].nodes;
    try record(a, &out, root);
    const text = try a.alloc(u8, text_len);
    @memset(text, 'x');
    for (1..n + 1) |i| try record(a, &out, &.{.{ .id = @fromBackingInt(@intCast(i)), .parent_id = @fromBackingInt(@intCast(i - 1)), .ts_ms = now - 1000, .kind = .{ .model_turn = .{
        .assistant_text = text,
        .usage = .{ .input = 10, .output = 1, .cost_microusd = 1 },
    } } }});
    try out.appendSlice(a, tail);
    try dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = out.items });
}

test "Stats reads a long journal record by record and keeps only the sums" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.createDirPathOpen(testing.io, "sessions/p/long", .{});
    defer dir.close(testing.io);
    try journal(ar.allocator(), dir, 400, 8 * 1024, "");
    const root = try tmp.dir.openDir(testing.io, "sessions", .{ .iterate = true });
    defer root.close(testing.io);
    var peak: Peak = .{ .child = testing.allocator };
    const st = try Stats.load(peak.allocator(), testing.io, root, now);
    defer st.destroy();
    try testing.expectEqual(0, st.unreadable);
    try testing.expectEqual(400, st.ranges.get(.all).rows.items[0].requests);
    // The journal is over 3 MiB; the read never holds more than a record or two.
    try testing.expect(peak.peak < 512 * 1024);
}

test "Stats skips a final line a live Hanu is still writing; the session stays readable" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.createDirPathOpen(testing.io, "sessions/p/live", .{});
    defer dir.close(testing.io);
    try journal(ar.allocator(), dir, 3, 8, "{\"hash\":\"ab");
    const root = try tmp.dir.openDir(testing.io, "sessions", .{ .iterate = true });
    defer root.close(testing.io);
    const st = try Stats.load(testing.allocator, testing.io, root, now);
    defer st.destroy();
    try testing.expectEqual(0, st.unreadable);
    try testing.expectEqual(3, st.ranges.get(.all).rows.items[0].requests);
}

test "money prints as the limits do, exact; an all-unpriced total is —" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const st = try Stats.create(testing.allocator, now);
    try st.add(&try salvage(a, "free", &.{response(now - 1000, 1_000, 0, 10, null)}));
    st.finish();
    var u: Usage = .{};
    defer u.deinit();
    u.loaded(st);
    u.tab = .stats;
    const w = try testWindow(a, 100, 24);
    try u.render(a, w, theme.palette(.main), .{}, "m", "m");
    const text = try screenText(a, w);
    try testing.expect(has(text, "total —"));
    try testing.expect(!has(text, "$0.00"));
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 100, .output = 10, .cost_microusd = 425_000 });
    u.tab = .session;
    try u.render(a, w, theme.palette(.main), b.usage, "m", "m");
    try testing.expect(has(try screenText(a, w), "cost $0.425 "));
}

test "Session credits the model the session started with; a resume on another model says so" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 100, .output = 10, .cost_microusd = 1 });
    var u: Usage = .{};
    const w = try testWindow(a, 100, 14);
    try u.render(a, w, theme.palette(.main), b.usage, "gpt-start", "gpt-now");
    const moved = try screenText(a, w);
    try testing.expect(has(moved, "  gpt-start "));
    try testing.expect(!has(moved, "  gpt-now "));
    try testing.expect(has(moved, "model changed on resume; usage is shown under gpt-start"));
    try u.render(a, w, theme.palette(.main), b.usage, "gpt-start", "gpt-start");
    try testing.expect(!has(try screenText(a, w), "model changed"));
}
