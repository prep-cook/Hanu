//! Machine-wide totals, model table and all-time heatmap. One snapshot per opening.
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
const Stats = @This();
const Range = rt.stats.Range;

state: union(enum) { idle, loading, ready: *rt.stats.Snapshot, failed } = .idle,
range: Range = .all,

pub fn deinit(u: *Stats) void {
    if (u.state == .ready) u.state.ready.destroy();
    u.* = .{};
}

pub fn loaded(u: *Stats, st: ?*rt.stats.Snapshot) void {
    if (u.state == .ready) u.state.ready.destroy();
    u.state = if (st) |snapshot| .{ .ready = snapshot } else .failed;
}

pub fn cycle(u: *Stats) void {
    u.range = switch (u.range) {
        .all => .week,
        .week => .month,
        .month => .all,
    };
}

pub const weeks = 52;
const days_shown = weeks * 7;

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

/// The heatmap needs this many columns; narrower panels keep the table only.
pub const heat_width = 60;
const heat_x = 4;

/// Always shade the visible weeks from all time, independent of the table range.
fn heatmap(l: *Lines, st: *const rt.stats.Snapshot, words: *const Words) !void {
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
    var free: u16 = heat_x;
    var last: u8 = 0;
    for (0..weeks) |c| {
        const mo = month(first + @as(i64, @intCast(c)) * 7);
        defer last = mo;
        const x = heat_x + @as(u16, @intCast(c));
        if (mo == last or x < free) continue;
        const label = words.months[mo - 1];
        if (c == 0 and month(first + theme.width(label) * 7) != mo) continue;
        try l.at(x, label, .muted, null);
        free = l.x + 1;
    }
    try l.end();
    for (0..7) |d| {
        if (d % 2 == 0 and d < 6) try l.put(words.days[d / 2], .muted);
        l.x = heat_x;
        for (0..1 + (today - d) / 7) |c| {
            const shade = level(tokens[c * 7 + d], peak);
            try l.put(kit.glyph.heat[shade], if (shade == 0) .border else .accent);
        }
        try l.end();
    }
    try l.blank();
}

pub fn lines(u: *const Stats, a: A, width: u16, words: *const Words) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.blank();
    try l.put(words.machine, .muted);
    try l.sep();
    try l.put(switch (u.range) {
        .all => words.all_time,
        .week => "7d",
        .month => "30d",
    }, .accent);
    try l.end();
    try l.blank();
    if (u.state != .ready) {
        try l.say(if (u.state == .failed) words.stats_failed else try a.print("{s}{s}", .{ words.loading, kit.glyph.ellipsis }), .subtle);
        return l.list.items;
    }
    const st = u.state.ready;
    if (width >= heat_width) try heatmap(&l, st, words);
    const t: *const rt.stats.Summary = st.summary(u.range);
    const sum = t.totals;
    const unpriced = sum.priced < sum.requests;
    try l.put(try a.print("{s} {d}", .{ words.sessions, t.sessions }), .text);
    try l.sep();
    try l.put(try a.print("{s} {d}", .{ words.active_days, t.days.len }), .text);
    try l.sep();
    try l.put(words.total, .text);
    try l.put(" ", .text);
    try l.put(if (sum.priced == 0) "—" else try a.print("{s}{s}", .{ try dollars(a, sum.cost_microusd, sum.estimated), if (unpriced) "*" else "" }), .text);
    try l.end();
    try l.blank();
    var table: Table = .of(width, true, words);
    if (t.models.len == 0) {
        try l.say(words.empty_range, .subtle);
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
    if (st.unreadable != 0) try l.say(try a.print("{d} {s}", .{ st.unreadable, if (st.unreadable == 1) words.unreadable else words.unreadable_many }), .muted);
    return l.list.items;
}

fn month(day: i64) u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, day) * std.time.s_per_day) };
    return es.getEpochDay().calculateYearDay().calculateMonthDay().month.numeric();
}
