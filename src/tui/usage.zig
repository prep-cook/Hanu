//! /usage, and /cost with it: a bottom panel like /resume with three tabs.
//! Session shows this session's meter, the numbers the footer and /context
//! read; Agents reads this session's agent ledger, as `hanu usage --agents`
//! does; Stats reads every session on this machine, as Ctrl+A in /resume
//! lists them. Agents and Stats read on workers.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Sessions = @import("sessions.zig");
const Doc = @import("render_text.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Usage = @This();

pub const Tab = enum { session, agents, stats };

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

/// `agents`: read the agent ledger, on opening the Agents tab and on `r` there.
pub const Action = enum { none, close, agents };

tab: Tab = .session,
range: Range = .all,
/// The first body row in view, and the rows the last paint had room for.
top: usize = 0,
page: usize = 1,
/// Null while the worker reads the sessions.
stats: ?*Stats = null,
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
pub fn loaded(u: *Usage, st: ?*Stats) void {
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

/// Keep one session's sums separate until every batch has verified.
const One = struct {
    st: *Stats,
    io: ?Io = null,
    rooted: bool = false,
    records: usize = 0,
    ranges: std.enums.EnumArray(Range, Totals) = .initFill(.{}),
    heat: [days_shown]u64 = @splat(0),

    fn gpa(o: *const One) A {
        return o.st.arena.child_allocator;
    }

    fn deinit(o: *One) void {
        for (std.enums.values(Range)) |r| {
            const part = o.ranges.getPtr(r);
            Row.clear(&part.rows, o.gpa());
            part.rows.deinit(o.gpa());
            part.days.deinit(o.gpa());
        }
    }

    /// One batch's nodes, valid only during the call.
    pub fn record(o: *One, nodes: []const m.EventNode) !void {
        if (o.io) |io| try io.checkCancel();
        o.records += 1;
        const st = o.st;
        for (nodes) |n| switch (n.kind) {
            .session_init => o.rooted = o.rooted or n.id == .root,
            .model_turn => |turn| if (turn.status == .completed) {
                const day = @divFloor(n.ts_ms, ms_per_day);
                const i = day - st.first_day;
                if (i >= 0 and i < days_shown) o.heat[@intCast(i)] +|= turn.usage.input +| turn.usage.output;
                for (std.enums.values(Range)) |r| if (n.ts_ms >= r.since(st.now_ms)) {
                    const part = o.ranges.getPtr(r);
                    (try Row.get(&part.rows, o.gpa(), turn.model)).add(turn.usage);
                    try part.days.put(o.gpa(), day, {});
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
        for (std.enums.values(Range)) |r| {
            const part = o.ranges.getPtr(r);
            if (part.rows.items.len == 0) continue;
            const t = st.ranges.getPtr(r);
            for (part.rows.items) |row| (try Row.get(&t.rows, a, row.model)).merge(row);
            var it = part.days.keyIterator();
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
        try l.at(kit.item_x, try Doc.single(a, r.model), .text, kit.item_x + t.model_w);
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
        try names.appendSlice(l.a, try Doc.single(l.a, r.model));
    };
    if (names.items.len == 0) return;
    try l.say(try l.a.print("* no price for {s}; set it in the model catalog", .{names.items}), .muted);
}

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
    try l.put(if (meter.cost_microusd) |c| try dollars(a, c, meter.cost_estimated) else "—", .text);
    try l.sep();
    try l.put("cache hit ", .subtle);
    try l.put(if (meter.input == 0) "—" else try a.print("{d}%", .{@as(u128, meter.cached) * 100 / meter.input}), .text);
    try l.sep();
    try l.put(try a.print("{d} request{s}", .{ meter.turn, if (meter.turn == 1) "" else "s" }), .text);
    try l.end();
    try l.blank();
    const t: Table = .of(rows, width, false);
    try t.head(&l);
    for (rows) |r| try t.row(&l, r, 0);
    if (meter.cost_microusd == null) {
        try l.blank();
        try priceNote(&l, rows);
    }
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
    for (nodes[1..]) |*node| node.kind.model_turn.model = model;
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
    var row: Row = .{ .model = "gpt-6.2-sol" };
    for ([_]m.MeterSnapshot{
        .{ .input = 30_000, .cached = 20_000, .output = 2_000, .cost_microusd = 300_000 },
        .{ .input = 11_200, .cached = 10_500, .output = 1_100, .cost_microusd = 120_000 },
    }) |turn| {
        b = b.measured(turn);
        row.add(turn);
    }
    var u: Usage = .{};
    defer u.deinit();
    const w = try testWindow(a, 120, 14);
    try u.render(a, w, theme.palette(.main), b.usage, &.{row});
    const text = try screenText(a, w);
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 1), "  Session · Agents · Stats"));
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
    try u.render(a, w, theme.palette(.main), b.usage, &.{.{ .model = "other-model", .input = 2_000, .output = 400, .requests = 1 }});
    const text = try screenText(a, w);
    try testing.expect(has(text, "cost — · cache hit 0% · 1 request"));
    try testing.expect(has(text, "—*"));
    try testing.expect(has(text, "* no price for other-model; set it in the model catalog"));
    // No response yet: no table.
    var empty: Usage = .{};
    const e = try testWindow(a, 80, 8);
    try empty.render(a, e, theme.palette(.main), .{}, &.{});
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
    try u.render(a, w, theme.palette(.main), .{}, &.{});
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
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    const week = try screenText(a, w);
    try testing.expect(has(week, "this machine · 7d"));
    try testing.expect(has(week, "sessions 2 · active days 2"));
    try testing.expect(has(week, "█")); // the heatmap still shows 52 weeks
    // ←/→ switch tabs; Esc closes.
    _ = u.key(.{ .codepoint = v.Key.left }, false);
    try testing.expectEqual(Tab.agents, u.tab);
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
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    try testing.expect(has(try screenText(a, w), "loading…"));
    u.loaded(null);
    try u.render(a, w, theme.palette(.main), .{}, &.{});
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
        .model = "sol",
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

test "Stats counts a journal with a pre-model response as unreadable" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old =
        \\{"hash":"f1abd027deb1cd9ac98c313f1bc1f4656f1f1df3cd75ee41c1eea801ae8a4156","nodes":[{"id":1,"parent_id":"root","kind":{"model_turn":{"assistant_text":"done","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"completed"}},"ts_ms":1}]}
        \\
    ;
    try journal(ar.allocator(), tmp.dir, 0, 0, old);
    const st = try Stats.create(testing.allocator, now);
    defer st.destroy();
    try st.visit(testing.io, "p", "old", tmp.dir);
    try testing.expectEqual(1, st.unreadable);
    try testing.expectEqual(0, st.ranges.get(.all).sessions);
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
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    const text = try screenText(a, w);
    try testing.expect(has(text, "total —"));
    try testing.expect(!has(text, "$0.00"));
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 100, .output = 10, .cost_microusd = 425_000 });
    u.tab = .session;
    var row: Row = .{ .model = "m" };
    row.add(b.usage);
    try u.render(a, w, theme.palette(.main), b.usage, &.{row});
    try testing.expect(has(try screenText(a, w), "cost $0.425 "));
}

const parent_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const parent_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const run_a = "77c0a100000000000000000000000000";
const run_b = "9be4f200000000000000000000000000";

fn worker(parent: []const u8, run: []const u8, state: rt.ledger.State, model: []const u8, turns: u64, cost: ?u64, children: ?u64, started: i64) rt.ledger.Entry {
    return .{ .schema = 1, .parent_run = parent, .child_run = run, .session_id = "child", .launch_path = "/tmp/demo/billing-api", .model = model, .effort = "high", .started_ms = started, .updated_ms = started + 1, .state = state, .turns = turns, .input = 10, .cached = 0, .output = 1, .cost_microusd = cost, .estimated = false, .children_cost_microusd = children };
}

/// Two workers, each under its own run directory, as two Hanu runs of this
/// session leave them.
fn ledger(a: A, session: Io.Dir) !void {
    for ([_]rt.ledger.Entry{
        worker(parent_b, run_b, .running, "gpt-6.3-astra", 2, 210_000, 45_000, 20),
        worker(parent_a, run_a, .exited, "gpt-6.2-sol", 4, 81_200, 0, 10),
    }) |e| {
        const sub = try a.print("agents/{s}", .{e.parent_run});
        (try session.createDirPathOpen(testing.io, sub, .{})).close(testing.io);
        try rt.ledger.write(testing.io, try session.realPathFileAlloc(testing.io, sub, a), e);
    }
}

fn agentsWindow(a: A, u: *Usage, session: Io.Dir, cols: u16) !v.Window {
    u.agentsLoaded(try Agents.load(testing.allocator, testing.io, session));
    u.tab = .agents;
    const w = try testWindow(a, cols, 14);
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    return w;
}

/// The row that starts with `start` after the indent, or "".
fn rowStarting(a: A, w: v.Window, start: []const u8) ![]const u8 {
    for (0..w.height) |y| {
        const row = try rowText(a, w, @intCast(y));
        if (mem.startsWith(u8, mem.trimStart(u8, row, " "), start)) return row;
    }
    return "";
}

test "Agents: one row per worker from every run directory, then the total" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    var u: Usage = .{};
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 120);
    const text = try screenText(a, w);
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 1), "  Session · Agents · Stats"));
    try testing.expect(has(text, "this session · 2 workers"));
    const head = try rowStarting(a, w, "run ");
    for ([_][]const u8{ "state", "model", "turns", "cost", "children" }) |col| try testing.expect(has(head, col));
    // Oldest first, short ids, exact dollars.
    const first = try rowStarting(a, w, "77c0a1" ++ kit.glyph.ellipsis);
    const second = try rowStarting(a, w, "9be4f2" ++ kit.glyph.ellipsis);
    try testing.expect(mem.find(u8, text, first).? < mem.find(u8, text, second).?);
    for ([_][]const u8{ "exited", "gpt-6.2-sol", " 4 ", "$0.0812", "$0.00" }) |cell| try testing.expect(has(first, cell));
    for ([_][]const u8{ "running", "gpt-6.3-astra", " 2 ", "$0.21", "$0.045" }) |cell| try testing.expect(has(second, cell));
    const total = try rowStarting(a, w, "total ");
    try testing.expect(has(total, "$0.2912") and has(total, "$0.045"));
    try testing.expect(!has(text, "unreadable"));
}

test "Agents: an unreadable entry makes the total unknown, with a footnote" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "agents/" ++ parent_a ++ "/" ++ "cccccccccccccccccccccccccccccccc" ++ ".json", .data = "{not json" });
    var u: Usage = .{};
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 120);
    const text = try screenText(a, w);
    // The readable rows stay; the total does not guess.
    try testing.expect(has(text, "this session · 2 workers"));
    try testing.expect(has(try rowStarting(a, w, "77c0a1"), "$0.0812"));
    const total = try rowStarting(a, w, "total ");
    try testing.expect(has(total, "—*"));
    try testing.expect(!has(total, "$0.2912"));
    try testing.expect(has(text, "* unreadable entries skipped; total unknown"));
}

test "Agents: a session without workers says so; loading… until the worker delivers" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var u: Usage = .{ .tab = .agents };
    defer u.deinit();
    const w = try testWindow(a, 80, 10);
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    try testing.expect(has(try screenText(a, w), "loading…"));
    // No `agents` directory: no worker ever ran.
    _ = try agentsWindow(a, &u, tmp.dir, 80);
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    const text = try screenText(a, w);
    try testing.expect(has(text, "no worker runs in this session"));
    try testing.expect(!has(text, "total"));
    u.agentsLoaded(null);
    try u.render(a, w, theme.palette(.main), .{}, &.{});
    try testing.expect(has(try screenText(a, w), "Cannot read the agent ledger"));
}

test "←/→ and Tab cycle Session, Agents, Stats; entering Agents or r there reads the ledger" {
    var u: Usage = .{};
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = v.Key.right }, false));
    try testing.expectEqual(Tab.agents, u.tab);
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = 'r' }, false));
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = v.Key.tab }, false));
    try testing.expectEqual(Tab.stats, u.tab);
    _ = u.key(.{ .codepoint = v.Key.tab }, false);
    try testing.expectEqual(Tab.session, u.tab);
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = 'r' }, false));
    _ = u.key(.{ .codepoint = v.Key.left }, false);
    try testing.expectEqual(Tab.stats, u.tab);
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = v.Key.left }, false));
    try testing.expectEqual(Tab.agents, u.tab);
    // r on Stats still cycles the range.
    _ = u.key(.{ .codepoint = v.Key.right }, false);
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = 'r' }, false));
    try testing.expectEqual(Range.week, u.range);
}

test "Agents on narrow panels drops children, then model, then turns; rows fit the width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    var u: Usage = .{};
    defer u.deinit();
    const full = try rowStarting(a, try agentsWindow(a, &u, tmp.dir, 61), "run ");
    try testing.expect(has(full, "children") and has(full, "model"));
    const mid = try agentsWindow(a, &u, tmp.dir, 51);
    const head = try rowStarting(a, mid, "run ");
    try testing.expect(!has(head, "children") and has(head, "model") and has(head, "cost"));
    try testing.expect(has(try rowStarting(a, mid, "9be4f2"), "gpt-6.3-astra"));
    const small = try rowStarting(a, try agentsWindow(a, &u, tmp.dir, 41), "run ");
    try testing.expect(!has(small, "model") and has(small, "turns") and has(small, "cost"));
    const narrow = try agentsWindow(a, &u, tmp.dir, 35);
    const least = try rowStarting(a, narrow, "run ");
    try testing.expect(!has(least, "turns") and has(least, "state") and has(least, "cost"));
    try testing.expect(has(try rowStarting(a, narrow, "77c0a1"), "$0.0812"));
    for ([_]v.Window{ mid, narrow }) |w| for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= w.width);
}

test "Agents never cuts money; the total row sums turns" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    const sub = "agents/" ++ parent_a;
    try rt.ledger.write(testing.io, try tmp.dir.realPathFileAlloc(testing.io, sub, a), worker(parent_a, "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4", .exited, "gpt-6.2-sol", 9, 123_456_789, 987_654_321, 30));
    var u: Usage = .{};
    defer u.deinit();
    for ([_]u16{ 120, 80 }) |cols| {
        const w = try agentsWindow(a, &u, tmp.dir, cols);
        const row = try rowStarting(a, w, "d4d4d4");
        try testing.expect(has(row, "$123.456789") and has(row, "$987.654321"));
        try testing.expect(!has(row, "$123.4567" ++ kit.glyph.ellipsis));
        const total = try rowStarting(a, w, "total ");
        try testing.expect(has(total, " 15 "));
        try testing.expect(has(total, "$123.747989") and has(total, "$987.699321"));
    }
}

test "Agents cuts a long CJK model name to the room left, keeping the column" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    const sub = "agents/" ++ parent_a;
    try rt.ledger.write(testing.io, try tmp.dir.realPathFileAlloc(testing.io, sub, a), worker(parent_a, "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5", .running, "通义千问超长模型名称测试版本二〇二六年十二月发布", 1, 1_000, 0, 40));
    var u: Usage = .{};
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 80);
    try testing.expect(has(try rowStarting(a, w, "run "), "model"));
    const row = try rowStarting(a, w, "e5e5e5");
    try testing.expect(has(row, "通义千问") and has(row, kit.glyph.ellipsis ++ " ") and has(row, "$0.001"));
    try testing.expect(has(try rowStarting(a, w, "9be4f2"), "gpt-6.3-astra"));
    for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= w.width);
}

test "Agents keeps money whole on the narrowest panels, dropping or cutting run and state" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    const sub = "agents/" ++ parent_a;
    try rt.ledger.write(testing.io, try tmp.dir.realPathFileAlloc(testing.io, sub, a), worker(parent_a, "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4", .running, "gpt-6.2-sol", 9, 123_456_789, 0, 30));
    var u: Usage = .{};
    defer u.deinit();
    const wide = try agentsWindow(a, &u, tmp.dir, 29);
    const head = try rowStarting(a, wide, "run ");
    try testing.expect(!has(head, "state") and has(head, "cost"));
    try testing.expect(has(try rowStarting(a, wide, "d4d4d4"), "$123.456789"));
    try testing.expect(has(try rowStarting(a, wide, "total "), "$123.747989"));
    const narrow = try agentsWindow(a, &u, tmp.dir, 21);
    try testing.expect(has(try screenText(a, narrow), "  d4d" ++ kit.glyph.ellipsis ++ "  $123.456789"));
    try testing.expect(has(try screenText(a, narrow), "$123.747989"));
    for ([_]v.Window{ wide, narrow }) |w| for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= w.width);
}
