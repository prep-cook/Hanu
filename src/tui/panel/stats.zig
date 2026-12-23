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
const Summary = rt.stats.Summary;
const Doc = @import("../render_text.zig");
const Writer = std.Io.Writer;

state: union(enum) { idle, loading, ready: *rt.stats.Snapshot, failed } = .idle,
range: Range = .all,
mode: enum { overview, models } = .overview,
notice: ?[]const u8 = null,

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

/// The heatmap needs this many columns; narrower panels keep the totals and records.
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
        if (mo == last) continue;
        const label = words.months[mo - 1];
        if (c == 0 and month(first + (weeks - 1) * 7) == mo) continue;
        // Four-cell month names may be only four Mondays apart.
        const start = @min(@max(x, free), heat_width - theme.width(label));
        try l.at(start, label, .muted, null);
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

fn rangeName(u: *const Stats, words: *const Words) []const u8 {
    return switch (u.range) {
        .all => words.all_time,
        .week => "7d",
        .month => "30d",
    };
}

const Format = enum { screen, copy };

fn tokenCount(a: A, n: u64, format: Format) ![]const u8 {
    if (format == .copy or n < 1000) return a.print("{d}", .{n});
    var unit: u64 = 1000;
    for ("kMGTPE") |suffix| {
        const tenths = scale(n, 10, unit);
        if (tenths < 10_000) return a.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
        unit *= 1000;
    }
    unreachable;
}

fn duration(a: A, ms: u64, words: *const Words, format: Format) ![]const u8 {
    const sizes = [_]u64{ std.time.ms_per_day, std.time.ms_per_hour, std.time.ms_per_min, std.time.ms_per_s, 1 };
    const counted = @import("../turn_status.zig").counted;
    if (ms == 0) return counted(a, words.duration_units[3], 0);
    var parts: [sizes.len][]const u8 = undefined;
    var count: usize = 0;
    var rest = ms;
    for (sizes, words.duration_units) |size, pattern| {
        if (rest < size) continue;
        parts[count] = try counted(a, pattern, rest / size);
        rest %= size;
        count += 1;
        if (format == .screen and count == 2) break;
    }
    return mem.join(a, " ", parts[0..count]);
}

fn overview(l: *Lines, cols: u16, t: *const Summary, words: *const Words, format: Format) !void {
    const a = l.a;
    const sum = t.totals;
    const total = if (sum.priced == 0) "—" else try a.print("{s}{s}", .{ try dollars(a, sum.cost_microusd, sum.estimated), if (sum.priced < sum.requests) "*" else "" });
    try l.metric(cols, words.sessions, .text, try a.print("{d}", .{t.sessions}));
    try l.metric(cols, words.active_days, .text, try a.print("{d}", .{t.days.len}));
    try l.metric(cols, words.total, .text, total);
    try l.end();
    if (sum.requests == 0) return l.say(words.empty_range, .subtle);
    try l.metric(cols, "", .subtle, try a.print("{d} {s}", .{ sum.requests, if (sum.requests == 1) words.request else words.requests }));
    try l.metric(cols, words.tokens, .subtle, try tokenCount(a, sum.tokens(), format));
    try l.end();
    for (words.columns[0..3], [_]u64{ sum.input, sum.cached, sum.output }) |label, n| {
        try l.metric(cols, label, .subtle, try tokenCount(a, n, format));
    }
    try l.end();
    if (sum.hasWrites()) {
        try l.metric(cols, words.writes, .subtle, if (sum.writes()) |n| try tokenCount(a, n, format) else words.unknown);
        try l.end();
    }
    try l.blank();
    try l.metric(cols, words.current_streak, .subtle, try a.print("{d}", .{t.current_streak}));
    try l.metric(cols, words.longest_streak, .subtle, try a.print("{d}", .{t.longest_streak}));
    try l.end();
    if (t.longest_session) |session| {
        const time = try duration(a, session.duration_ms, words, format);
        try l.pair(cols, theme.width(words.longest_session) - 1, words.longest_session, time);
    }
    if (t.most_active_day) |day| try l.pair(cols, theme.width(words.most_active) - 1, words.most_active, try date(a, day));
}

fn modelName(a: A, model: []const u8, words: *const Words) ![]const u8 {
    return if (model.len == 0) words.unknown else try Doc.single(a, model);
}

fn tableFor(u: *const Stats, a: A, t: *const Summary, words: *const Words) !Table {
    // Overview only needs the unpriced names, not every numeric cell.
    if (u.mode == .overview) {
        var notes_only = try Table.init(a, words, 0);
        if (t.totals.priced == t.totals.requests) return notes_only;
        for (t.models) |r| {
            if (r.totals.priced == r.totals.requests) continue;
            if (notes_only.unpriced.items.len != 0) try notes_only.unpriced.appendSlice(a, ", ");
            try notes_only.unpriced.appendSlice(a, try modelName(a, r.model, words));
        }
        return notes_only;
    }
    var table = try Table.init(a, words, t.models.len);
    for (t.models, 0..) |r, i| try table.row(a, i, .{
        .model = if (r.model.len == 0) words.unknown else r.model,
        .input = r.totals.input,
        .cached = r.totals.cached,
        .output = r.totals.output,
        .requests = r.totals.requests,
        .priced = r.totals.priced,
        .cost = r.totals.cost_microusd,
        .estimated = r.totals.estimated,
    }, t.totals.cost_microusd);
    return table;
}

fn notes(l: *Lines, cols: u16, table: Table, unreadable: usize) !void {
    if (table.unpriced.items.len != 0 or unreadable != 0) try l.blank();
    try table.priceNote(l, cols);
    if (unreadable != 0) try l.say(try l.a.print("{d} {s}", .{ unreadable, if (unreadable == 1) table.words.unreadable else table.words.unreadable_many }), .muted);
}

pub fn lines(u: *const Stats, a: A, cols: u16, page: u16, words: *const Words) ![]const Line {
    var l: Lines = .{ .a = a };
    try l.put(words.machine, .muted);
    try l.sep();
    try l.put(u.rangeName(words), .accent);
    try l.end();
    try l.blank();
    if (u.state != .ready) {
        try l.say(if (u.state == .failed) words.stats_failed else try a.print("{s}{s}", .{ words.loading, kit.glyph.ellipsis }), .subtle);
        return l.list.items;
    }
    const st = u.state.ready;
    const t = st.summary(u.range);
    const table = try u.tableFor(a, t, words);
    switch (u.mode) {
        .overview => {
            if (cols >= heat_width) try heatmap(&l, st, words);
            try overview(&l, cols, t, words, .screen);
        },
        .models => {
            if (cols < 26) {
                try l.say(words.narrow, .subtle);
            } else if (t.days.len < 2) {
                try l.say(words.short_series, .subtle);
            } else {
                const chart = Chart.init(t, cols);
                try chart.draw(&l, cols, page, words);
                try l.blank();
            }
            if (t.models.len == 0) try l.say(words.empty_range, .subtle) else try table.draw(&l, cols, true);
        },
    }
    try notes(&l, cols, table, st.unreadable);
    return l.list.items;
}

fn calendar(day: i64) std.time.epoch.YearAndDay {
    // The Gregorian calendar repeats every 400 years. Keep pre-epoch
    // timestamps and large journal dates within EpochDay's unsigned year.
    const d: std.time.epoch.EpochDay = .{ .day = @intCast(@mod(day, 146097)) };
    return d.calculateYearDay();
}

fn month(day: i64) u8 {
    return calendar(day).calculateMonthDay().month.numeric();
}

fn date(a: A, day: i64) ![]const u8 {
    const yd = calendar(day);
    const md = yd.calculateMonthDay();
    const year = @as(i64, yd.year) + @divFloor(day, 146097) * 400;
    return a.print("{s}{d:0>4}-{d:0>2}-{d:0>2}", .{ if (year < 0) "-" else "", @abs(year), md.month.numeric(), @as(u8, md.day_index) + 1 });
}

fn dailyTokens(day: rt.stats.Day, name: []const u8) ?u64 {
    for (day.models) |r| if (mem.eql(u8, r.model, name)) return r.totals.tokens();
    return null;
}

/// Rank the full selection, not just the dates that fit. Resizing trims
/// the oldest columns without changing either the legend or the table.
const Chart = struct {
    const tones = [_]report.Tone{ .accent, .warning, .text };
    const height = 8;
    const capacity = 52;
    const Series = struct {
        name: []const u8,
        total: u64,
        values: [capacity]?u64 = @splat(null),
    };
    series: [3]Series = undefined,
    count: usize = 0,
    first: i64 = 0,
    len: u16 = 0,
    peak: u64 = 0,

    fn ranked(t: *const Summary) Chart {
        var chart: Chart = .{};
        for (t.models) |r| {
            const total = r.totals.tokens();
            var at: usize = 0;
            for (chart.series[0..chart.count]) |s| {
                if (total > s.total or (total == s.total and mem.lessThan(u8, r.model, s.name))) break;
                at += 1;
            }
            if (at == chart.series.len) continue;
            chart.count = @min(chart.count + 1, chart.series.len);
            mem.copyBackwards(Series, chart.series[at + 1 .. chart.count], chart.series[at .. chart.count - 1]);
            chart.series[at] = .{ .name = r.model, .total = total };
        }
        return chart;
    }

    fn init(t: *const Summary, cols: u16) Chart {
        var chart = ranked(t);
        const last = t.days[t.days.len - 1].day;
        chart.first = @max(t.days[0].day, last + 1 - @as(i64, @min(cols - 6, capacity)));
        chart.len = @intCast(last + 1 - chart.first);
        var days = mem.reverseIterator(t.days);
        while (days.next()) |day| {
            if (day.day < chart.first) break;
            const x: usize = @intCast(day.day - chart.first);
            for (chart.series[0..chart.count]) |*s| {
                const n = dailyTokens(day, s.name) orelse continue;
                s.values[x] = n;
                chart.peak = @max(chart.peak, n);
            }
        }
        return chart;
    }

    fn draw(c: *const Chart, l: *Lines, cols: u16, page: u16, words: *const Words) !void {
        const a = l.a;
        try l.put(words.daily, .subtle);
        for (c.series[0..c.count], 0..) |*s, i| {
            const label = try modelName(a, s.name, words);
            if (theme.width(label) +| theme.width(kit.glyph.sep) > cols -| l.x) try l.end() else try l.sep();
            try l.put(label, tones[i]);
        }
        try l.end();
        // Reserve dates, a spacer, the table header and three model rows.
        const rows = std.math.clamp(page -| (l.list.items.len + 6), 4, height);
        const bottom = rows - 1;
        const Cell = struct { glyph: []const u8, tone: report.Tone };
        var plot: [height][capacity]?Cell = @splat(@splat(null));
        for (c.series[0..c.count], 0..) |*s, i| {
            var previous: ?usize = null;
            for (s.values[0..c.len], 0..) |value, x| {
                const n = value orelse {
                    previous = null;
                    continue;
                };
                const y = bottom - scale(n, bottom, @max(1, c.peak));
                const from = previous orelse y;
                previous = y;
                // A step turns twice in the new day's column. The first
                // series to reach a cell owns both its shape and color.
                for (@min(from, y)..@max(from, y) + 1) |row| {
                    if (plot[row][x] != null) continue;
                    plot[row][x] = .{ .glyph = stroke(from, y, row), .tone = tones[i] };
                }
            }
        }
        var last: ?u64 = null;
        for (0..rows) |y| {
            const tick = scale(c.peak, bottom - y, bottom);
            if (y == bottom or (tick != 0 and tick != last)) {
                const label = try axisLabel(a, tick);
                try l.at(@intCast(5 - label.len), label, .muted, null);
                last = tick;
            }
            try l.at(5, if (y == 0 or y == bottom) kit.glyph.axis else kit.glyph.tick, .border, null);
            for (plot[y][0..c.len], 0..) |cell, x| {
                if (cell) |point| {
                    try l.at(@intCast(x + 6), point.glyph, point.tone, null);
                } else if (y == bottom) try l.put(kit.glyph.rule, .border);
            }
            try l.end();
        }
        const start = try date(a, c.first);
        const end = try date(a, c.first + c.len - 1);
        try l.at(6, start[start.len - 5 ..], .muted, null);
        try l.at(6 + @max(6, c.len -| 5), end[end.len - 5 ..], .muted, null);
        try l.end();
    }
};

fn stroke(from: usize, to: usize, row: usize) []const u8 {
    if (from == to) return kit.glyph.rule;
    if (row == from) return if (to < from) kit.glyph.bottom_right else kit.glyph.top_right;
    if (row == to) return if (to < from) kit.glyph.top_left else kit.glyph.bottom_left;
    return kit.glyph.gutter;
}

fn scale(n: u64, multiplier: u64, divisor: u64) u64 {
    return @intCast((@as(u128, n) * multiplier + divisor / 2) / divisor);
}

fn axisLabel(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    var unit: u64 = 1000;
    for ("kMBTPE") |suffix| {
        const rounded = scale(n, 1, unit);
        if (rounded < 100) {
            const tenths = scale(n, 10, unit);
            return a.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
        }
        if (rounded < 1000) return a.print("{d}{c}", .{ rounded, suffix });
        unit *= 1000;
    }
    unreachable;
}

/// Export the selection, never the clipped viewport or rounded table counts.
/// OSC 52 is queued only after the entire UTF-8 report fits the raw limit.
pub fn copy(u: *const Stats, ui: *@import("../view.zig")) ![]const u8 {
    const words = &@import("../i18n.zig").of(ui.lang).settings;
    const st = switch (u.state) {
        .idle, .loading => return words.loading,
        .failed => return words.stats_failed,
        .ready => |st| st,
    };
    const t = st.summary(u.range);
    if (t.totals.requests == 0) return words.empty_range;
    var arena = std.heap.ArenaAllocator.init(ui.a);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.fixed(try a.alloc(u8, @import("term_proto").max_clipboard));
    u.writeReport(a, &out, st, t, words) catch |err| switch (err) {
        error.WriteFailed => return words.copy_large,
        else => return err,
    };
    try ui.enqueueCopy(out.buffered());
    return words.copy_sent;
}

/// Stream the whole UTC interval into the bounded writer. Only the ranking
/// is shared with the chart, not its visible date window.
fn writeDaily(u: *const Stats, a: A, out: *Writer, today: i64, t: *const Summary, words: *const Words) !void {
    const top = Chart.ranked(t);
    var names: [3][]const u8 = undefined;
    for (top.series[0..top.count], 0..) |*s, i| names[i] = try modelName(a, s.name, words);
    const last = if (u.range == .all) t.days[t.days.len - 1].day else today;
    var day = switch (u.range) {
        .all => t.days[0].day,
        .week => today - 6,
        .month => today - 29,
    };
    try out.print("{s}\n", .{words.daily});
    var remaining = t.days;
    while (day <= last) : (day += 1) {
        const active = remaining.len != 0 and remaining[0].day == day;
        const label = try date(a, day);
        defer a.free(label);
        for (top.series[0..top.count], 0..) |*s, i| {
            const n = if (active) dailyTokens(remaining[0], s.name) orelse 0 else 0;
            try out.print("{s}\t{s}\t{d}\n", .{ label, names[i], n });
        }
        if (active) remaining = remaining[1..];
    }
}

fn writeReport(u: *const Stats, a: A, out: *Writer, st: *const rt.stats.Snapshot, t: *const Summary, words: *const Words) !void {
    try out.print("{s} · {s} · {s}\n", .{ words.stats_modes[@backingInt(u.mode)], words.machine, u.rangeName(words) });
    const table = try u.tableFor(a, t, words);
    switch (u.mode) {
        .overview => {
            var l: Lines = .{ .a = a };
            try overview(&l, 120, t, words, .copy);
            for (l.list.items) |line| {
                var x: u16 = 0;
                for (line) |part| {
                    try out.splatByteAll(' ', part.x -| x);
                    try out.writeAll(part.text);
                    x = part.x + theme.width(part.text);
                }
                try out.writeByte('\n');
            }
            if (t.longest_session) |s| try out.print("{s}/{s}\n", .{ try Doc.single(a, s.project), try Doc.single(a, s.id) });
            try out.print("\n{s} · {s}\n", .{ words.daily, words.all_time });
            const first = firstDay(st.today);
            for (st.summary(.all).days) |day| {
                if (day.day < first or day.day > st.today) continue;
                try out.print("{s}\t{d}\n", .{ try date(a, day.day), day.totals.tokens() });
            }
        },
        .models => {
            if (t.days.len != 0) try u.writeDaily(a, out, st.today, t, words);
            try out.print("\n{s}", .{words.agent_columns[2]});
            for (words.columns) |label| try out.print("\t{s}", .{label});
            try out.writeByte('\n');
            for (table.rows[1..], t.models) |row, model| {
                const n = model.totals;
                try out.print("{s}\t{d}\t{d}\t{d}\t{s}\t{s}\n", .{ row.get(.model), n.input, n.cached, n.output, row.get(.cost), row.get(.share) });
            }
        },
    }
    if (table.unpriced.items.len != 0) try out.print("{s}{s}{s}\n", .{ words.price_note, table.unpriced.items, words.price_help });
    if (st.unreadable != 0) try out.print("{d} {s}\n", .{ st.unreadable, if (st.unreadable == 1) words.unreadable else words.unreadable_many });
}

test "Stats axis labels fit five cells even at the counter limit" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    for ([_]u64{ 0, 999, 1600, 1999, 999999, 12345678, 9876543210, 10_000_000_000_000, std.math.maxInt(u64) }, [_][]const u8{ "0", "999", "1.6k", "2.0k", "1.0M", "12.3M", "9.9B", "10.0T", "18.4E" }) |n, label| {
        try std.testing.expectEqualStrings(label, try axisLabel(ar.allocator(), n));
    }
    try std.testing.expectEqualStrings("1969-12-31", try date(ar.allocator(), -1));
}

test "Stats token counts carry rounded tenths without changing exact copies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 999_949, 999_950, 999_960, 999_960_000, 999_960_000_000, std.math.maxInt(u64) }, [_][]const u8{ "999.9k", "1.0M", "1.0M", "1.0G", "1.0T", "18.4E" }) |n, expected| {
        try std.testing.expectEqualStrings(expected, try tokenCount(a, n, .screen));
        try std.testing.expectEqualStrings(try a.print("{d}", .{n}), try tokenCount(a, n, .copy));
    }
    for ([_]u64{ 999_960, 999_960_000, 999_960_000_000 }, [_][]const u8{ "1.0M", "1.0B", "1.0T" }) |n, expected| {
        try std.testing.expectEqualStrings(expected, try axisLabel(a, n));
    }
}
