//! Session meter and per-worker ledger for the Usage tab.
const std = @import("std");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const A = std.mem.Allocator;
const Words = @import("../i18n.zig").Strings.Settings;
const rt = @import("hanu_runtime");
const mem = std.mem;
const report = @import("report.zig");
const Lines = report.Lines;
const Line = report.Line;
const Table = report.Table;
const dollars = report.dollars;
const Doc = @import("../render_text.zig");
const m = @import("hanu_model");
const Io = std.Io;
const Usage = @This();
const Tone = report.Tone;

mode: enum { session, agents } = .session,
/// Null until the worker reads this session's agent ledger.
agents: ?*Agents = null,
/// The worker could not read the agent ledger.
agents_failed: bool = false,

pub fn deinit(u: *Usage) void {
    if (u.agents) |ag| ag.destroy();
    u.agents = null;
}

/// The ledger worker's result, which this takes: null when the ledger cannot be read.
pub fn agentsLoaded(u: *Usage, ag: ?*Agents) void {
    if (u.agents) |old| old.destroy();
    u.agents = ag;
    u.agents_failed = ag == null;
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

/// The Agents view: one row per worker this session's runs started, from the
/// ledger `hanu usage --agents SID` reads, and the total.
pub fn agentsLines(a: A, width: u16, u: *const Usage, words: *const Words) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.put(words.session, .muted);
    const ag = u.agents orelse {
        try l.end();
        try l.blank();
        try l.say(if (u.agents_failed) words.ledger_failed else try a.print("{s}{s}", .{ words.loading, kit.glyph.ellipsis }), .subtle);
        return l.list.items;
    };
    const sum = ag.sum;
    const entries = sum.entries.items;
    if (entries.len != 0) {
        try l.sep();
        try l.put(try a.print("{d} {s}", .{ entries.len, if (entries.len == 1) words.worker else words.workers }), .muted);
    }
    try l.end();
    try l.blank();
    if (entries.len == 0 and !sum.invalid and !sum.truncated) {
        try l.say(words.no_workers, .subtle);
        return l.list.items;
    }
    const Cells = std.enums.EnumArray(AgentCol, []const u8);
    const rows = try a.alloc(Cells, entries.len + 2);
    for (std.enums.values(AgentCol), words.agent_columns) |col, label| rows[0].set(col, label);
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
        .run = words.total,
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
    const cols = for (sets) |set| {
        var need: u16 = 0;
        for (set.cols) |c| if (c != set.cut) {
            need +|= widths.get(c);
        };
        need +|= @as(u16, @intCast(set.cols.len - 1)) * gap;
        const cut = set.cut orelse if (need <= width) break set.cols else continue;
        const room = width -| need;
        if (room >= @min(widths.get(cut), set.least)) {
            widths.set(cut, @min(widths.get(cut), room));
            break set.cols;
        }
    } else sets[sets.len - 1].cols;
    for (rows, 0..) |r, i| {
        var x: u16 = 0;
        for (cols, 0..) |c, n| {
            const text = r.get(c);
            const tone: Tone = if (i == 0) .muted else if (mem.eql(u8, text, unknown)) .warning else .text;
            if (c == .turns or c == .cost or c == .children) {
                const right = if (n + 1 == cols.len) width else x + widths.get(c);
                try l.at(right -| theme.width(text), text, tone, right);
            } else try l.at(x, text, tone, x + widths.get(c));
            x += widths.get(c) + gap;
        }
        try l.end();
    }
    if (sum.invalid or sum.truncated) try l.blank();
    if (sum.invalid) try l.say(words.invalid, .muted);
    if (sum.truncated) try l.say(words.truncated, .muted);
    return l.list.items;
}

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

/// The Session view: `meter` is the view's budget usage, the footer's numbers.
pub fn sessionLines(a: A, width: u16, meter: m.MeterSnapshot, rows: []const Row, words: *const Words) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.say(words.session, .muted);
    if (meter.turn == 0) {
        try l.blank();
        try l.say(words.no_responses, .subtle);
        return l.list.items;
    }
    try l.put(words.columns[3], .subtle);
    try l.put(" ", .subtle);
    try l.put(try money(a, meter.cost_microusd, meter.cost_estimated), .text);
    try l.sep();
    try l.put(words.cache_hit, .subtle);
    try l.put(" ", .subtle);
    try l.put(if (meter.input == 0) "—" else try a.print("{d}%", .{@as(u128, meter.cached) * 100 / meter.input}), .text);
    try l.sep();
    try l.put(try a.print("{d} {s}", .{ meter.turn, if (meter.turn == 1) words.request else words.requests }), .text);
    try l.end();
    try l.blank();
    var t: Table = .of(width, false, words);
    try t.head(&l);
    for (rows) |r| try t.row(&l, r, 0);
    if (meter.cost_microusd == null) {
        try l.blank();
        try t.priceNote(&l);
    }
    return l.list.items;
}

test {
    _ = @import("usage_test.zig");
}
