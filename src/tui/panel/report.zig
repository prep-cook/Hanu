//! Frame-owned lines and shared numeric columns for Settings reports.
const std = @import("std");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const A = std.mem.Allocator;
const Words = @import("../i18n.zig").Strings.Settings;
const v = @import("vaxis");
const m = @import("hanu_model");
const Doc = @import("../render_text.zig");

pub const Tone = enum { border, text, subtle, muted, accent, warning };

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
        for (rows.items) |*r| if (std.mem.eql(u8, r.model, model)) return r;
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

/// Text at column `x`, cut at column `end`.
const Part = struct { x: u16, text: []const u8, tone: Tone = .text, end: ?u16 = null };

pub const Line = []const Part;

pub const Lines = struct {
    a: A,
    list: std.ArrayList(Line) = .empty,
    parts: std.ArrayList(Part) = .empty,
    x: u16 = 0,

    pub fn put(l: *Lines, text: []const u8, tone: Tone) !void {
        try l.parts.append(l.a, .{ .x = l.x, .text = text, .tone = tone });
        l.x +|= theme.width(text);
    }

    pub fn at(l: *Lines, x: u16, text: []const u8, tone: Tone, stop: ?u16) !void {
        try l.parts.append(l.a, .{ .x = x, .text = text, .tone = tone, .end = stop });
        l.x = x +| theme.width(text);
    }

    /// Align the values, stacking below labels when fewer than eight cells remain.
    pub fn pair(l: *Lines, width: u16, longest: u16, label: []const u8, value: []const u8) !void {
        const x = if (width >= longest + 10) longest + 2 else 0;
        if (x == 0) {
            try l.wrapped(width, 0, label, .subtle);
        } else try l.put(label, .subtle);
        try l.wrapped(width, x, value, .text);
    }

    pub fn wrapped(l: *Lines, width: u16, x: u16, value: []const u8, tone: Tone) !void {
        var doc: Doc = .{};
        try doc.replace(l.a, value);
        try doc.layout(l.a, width - x);
        for (doc.rows.items) |row| {
            try l.at(x, doc.text.items[row.start..row.end], tone, null);
            try l.end();
        }
        if (doc.rows.items.len == 0) try l.end();
    }

    pub fn sep(l: *Lines) !void {
        try l.put(kit.glyph.sep, .muted);
    }

    /// Break a summary between metrics, never between a label and its value.
    pub fn metric(l: *Lines, width: u16, label: []const u8, tone: Tone, value: []const u8) !void {
        if (l.x != 0) {
            const prefix = if (label.len == 0) 0 else theme.width(label) + 1;
            const need = theme.width(kit.glyph.sep) + prefix + theme.width(value);
            if (need > width -| l.x) try l.end() else try l.sep();
        }
        if (label.len != 0) {
            try l.put(label, tone);
            try l.put(" ", tone);
        }
        try l.put(value, .text);
    }

    pub fn end(l: *Lines) !void {
        try l.list.append(l.a, try l.parts.toOwnedSlice(l.a));
        l.x = 0;
    }

    pub fn blank(l: *Lines) !void {
        try l.list.append(l.a, &.{});
    }

    pub fn say(l: *Lines, s: []const u8, tone: Tone) !void {
        try l.put(s, tone);
        try l.end();
    }
};

/// Exact dollars as the limits print them (`$0.42`, `$0.0481`), with `~`
/// when the provider omitted cache usage.
/// The panels' one cost format: `—` when unknown, `~` when estimated.
pub fn dollars(a: A, micro: ?u64, estimated: bool) ![]const u8 {
    var buf: [24]u8 = undefined;
    const n = micro orelse return "—";
    return a.print("{s}{s}", .{ if (estimated) "~" else "", m.feedback.dollars(&buf, n) });
}

/// `812`, `41.2k`, `12.3M`, `1.2B`, `1.0T`. Rounding moves on to the next unit.
pub fn count(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    var unit: u64 = 1000;
    for ("kMBTPE") |suffix| {
        const tenths = scale(n, 10, unit);
        if (tenths < 10_000) return a.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, suffix });
        unit *= 1000;
    }
    unreachable;
}

/// `n * multiplier / divisor`, rounded.
pub fn scale(n: u64, multiplier: u64, divisor: u64) u64 {
    return @intCast((@as(u128, n) * multiplier + divisor / 2) / divisor);
}

/// Measure formatted cells, including headers and totals, before choosing columns.
pub fn Grid(comptime Col: type, comptime first_number: Col) type {
    return struct {
        pub const Cells = std.EnumArray(Col, []const u8);
        pub const Set = struct { cols: []const Col, flex: ?Col = null, least: u16 = 0 };
        const gap = 2;

        pub fn draw(l: *Lines, width: u16, rows: []const Cells, sets: []const Set) !void {
            var widths: std.EnumArray(Col, u16) = .initFill(0);
            for (rows) |r| for (std.enums.values(Col)) |c| {
                widths.set(c, @max(widths.get(c), theme.width(r.get(c))));
            };
            const cols = for (sets) |set| {
                var need: u16 = @as(u16, @intCast(set.cols.len - 1)) * gap;
                for (set.cols) |c| if (c != set.flex) {
                    need +|= widths.get(c);
                };
                if (need > width) continue;
                if (set.flex) |c| {
                    const room = width - need;
                    if (room < @min(widths.get(c), set.least)) continue;
                    widths.set(c, @min(widths.get(c), room));
                }
                break set.cols;
            } else sets[sets.len - 1].cols;

            for (rows, 0..) |r, i| {
                var x: u16 = 0;
                var model: Doc = .{};
                var model_x: u16 = 0;
                for (cols) |c| {
                    const right = x + widths.get(c);
                    const number = @backingInt(c) >= @backingInt(first_number);
                    var text = r.get(c);
                    if (c == .model and theme.width(text) > widths.get(c)) {
                        model_x = x;
                        try model.replace(l.a, text);
                        try model.layout(l.a, widths.get(c));
                        text = model.text.items[0..model.rows.items[0].end];
                    }
                    const tone: Tone = if (i == 0) .muted else if (number and std.mem.endsWith(u8, text, "*")) .warning else .text;
                    try l.at(if (number) right - theme.width(text) else x, text, tone, right);
                    x = right +| gap;
                }
                try l.end();
                if (model.rows.items.len == 0) continue;
                for (model.rows.items[1..]) |line| {
                    try l.at(model_x, model.text.items[line.start..line.end], .text, null);
                    try l.end();
                }
            }
        }
    };
}

const ModelCol = enum { model, in, cached, out, cost, share };
const Models = Grid(ModelCol, .in);

pub const Table = struct {
    rows: []Models.Cells,
    unpriced: std.ArrayList(u8) = .empty,
    words: *const Words,

    pub fn init(a: A, words: *const Words, len: usize) !Table {
        const rows = try a.alloc(Models.Cells, len + 1);
        rows[0].set(.model, words.agent_columns[2]);
        for (std.enums.values(ModelCol)[1..], words.columns) |c, label| rows[0].set(c, label);
        return .{ .rows = rows, .words = words };
    }

    pub fn row(t: *Table, a: A, i: usize, r: Row, total: u64) !void {
        const model = try Doc.single(a, r.model);
        if (r.unpriced()) {
            if (t.unpriced.items.len != 0) try t.unpriced.appendSlice(a, ", ");
            try t.unpriced.appendSlice(a, model);
        }
        t.rows[i + 1] = .init(.{
            .model = model,
            .in = try count(a, r.input),
            .cached = try count(a, r.cached),
            .out = try count(a, r.output),
            .cost = if (r.priced == 0) "—*" else if (r.unpriced()) try a.print("{s}*", .{try dollars(a, r.cost, r.estimated)}) else try dollars(a, r.cost, r.estimated),
            .share = if (total == 0 or r.priced == 0) "—" else try a.print("{d}%", .{@as(u128, r.cost) * 100 / total}),
        });
    }

    pub fn draw(t: Table, l: *Lines, width: u16, share: bool) !void {
        const sets = [_]Models.Set{
            .{ .cols = &.{ .model, .in, .cached, .out, .cost, .share }, .flex = .model, .least = 10 },
            .{ .cols = &.{ .model, .in, .cached, .out, .cost }, .flex = .model, .least = 10 },
            .{ .cols = &.{ .model, .in, .out, .cost }, .flex = .model, .least = 5 },
            .{ .cols = &.{ .model, .cost }, .flex = .model, .least = 5 },
            .{ .cols = &.{.cost} },
        };
        try Models.draw(l, width, t.rows, sets[@intFromBool(!share)..]);
    }

    pub fn priceNote(t: Table, l: *Lines, width: u16) !void {
        if (t.unpriced.items.len == 0) return;
        const note = try l.a.print("{s}{s}{s}", .{ t.words.price_note, t.unpriced.items, t.words.price_help });
        try l.wrapped(width, 0, note, .muted);
    }
};

fn style(pal: *const theme.Palette, tone: Tone) v.Style {
    return .{ .fg = switch (tone) {
        .border => pal.border,
        .text => pal.text,
        .subtle => pal.subtle,
        .muted => pal.muted,
        .accent => pal.accent,
        .warning => pal.warning,
    } };
}

pub fn paintLine(pal: *const theme.Palette, w: v.Window, y: u16, line: Line) void {
    for (line) |p| {
        const room = if (p.end) |e| w.child(.{ .width = @min(e, w.width) }) else w;
        _ = pal.write(room, y, p.x, p.text, style(pal, p.tone));
    }
}

test "a count rounds into the next unit instead of reaching 1000.0" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]u64{ 999, 41_200, 999_949, 999_960, 999_949_999, 999_960_000, 1_000_000_000_000, std.math.maxInt(u64) }, [_][]const u8{ "999", "41.2k", "999.9k", "1.0M", "999.9M", "1.0B", "1.0T", "18.4E" }) |n, want|
        try t.expectEqualStrings(want, try count(ar.allocator(), n));
}
