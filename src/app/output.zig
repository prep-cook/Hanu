//! One output shape for every list and show: a table for people, JSON for scripts.

const std = @import("std");
const Writer = std.Io.Writer;
const A = std.mem.Allocator;
const Text = []const u8;

pub const Format = enum { table, json, md };

pub const Cell = union(enum) {
    none,
    text: Text,
    int: u64,
    /// Milliseconds since the Unix epoch, printed in UTC.
    time_ms: i64,
    flag: bool,
    words: []const Text,
    /// Encoded JSON; a table prints it as is.
    raw: Text,
};

/// Columns of prose that may be cut to fit a terminal; ids and times never are.
const free_text = [_]Text{ "first_message", "description", "notes", "value", "launch_path", "path", "name" };

/// Rows of cells under `columns`, one header line, two spaces between columns.
/// With `fit` (the terminal width) a row that would wrap cuts its last free-text
/// column with an ellipsis; without it (a pipe) nothing is cut.
pub fn table(w: *Writer, a: A, columns: []const Text, rows: []const []const Cell, fit: ?usize) !void {
    const cells = try a.alloc(Text, columns.len * (rows.len + 1));
    const widths = try a.alloc(usize, columns.len);
    for (columns, 0..) |name, j| {
        const head = try std.ascii.allocUpperString(a, name);
        std.mem.replaceScalar(u8, head, '_', ' ');
        cells[j] = head;
        widths[j] = head.len;
    }
    for (rows, 1..) |row, i| for (row, 0..) |cell, j| {
        const text = try plain(a, cell);
        cells[i * columns.len + j] = text;
        widths[j] = @max(widths[j], width(text));
    };
    var total = 2 * (columns.len -| 1);
    for (widths) |n| total += n;
    const flexible: ?usize = blk: {
        var at = columns.len;
        while (at > 0) {
            at -= 1;
            for (free_text) |name| if (std.mem.eql(u8, name, columns[at])) break :blk at;
        }
        break :blk null;
    };
    if (fit) |limit| if (flexible) |j| if (total > limit) {
        // Keep at least the ellipsis; other columns are never cut.
        const room = @max(limit -| (total - widths[j]), 1);
        for (0..rows.len + 1) |i| {
            const slot = &cells[i * columns.len + j];
            slot.* = try clip(a, slot.*, room);
        }
        widths[j] = room;
    };
    for (0..rows.len + 1) |i| {
        const line = cells[i * columns.len ..][0..columns.len];
        for (line, 0..) |text, j| {
            try w.writeAll(text);
            if (j + 1 == line.len) break;
            try w.splatByteAll(' ', widths[j] - width(text) + 2);
        }
        try w.writeByte('\n');
    }
}

/// One record as `field  value` lines.
pub fn fields(w: *Writer, a: A, columns: []const Text, row: []const Cell) !void {
    var pad: usize = 0;
    for (columns) |name| pad = @max(pad, name.len);
    for (columns, row) |name, cell| {
        try w.writeAll(name);
        try w.splatByteAll(' ', pad - name.len + 2);
        try w.print("{s}\n", .{try plain(a, cell)});
    }
}

/// A JSON array of objects keyed by column name.
pub const JsonRows = struct {
    columns: []const Text,
    rows: []const []const Cell,

    pub fn jsonStringify(value: JsonRows, s: *std.json.Stringify) !void {
        try s.beginArray();
        for (value.rows) |row| try object(s, value.columns, row);
        try s.endArray();
    }
};

pub fn jsonRows(w: *Writer, columns: []const Text, rows: []const []const Cell) !void {
    try std.json.Stringify.value(JsonRows{ .columns = columns, .rows = rows }, .{}, w);
    try w.writeByte('\n');
}

/// One JSON object keyed by column name.
pub fn jsonObject(w: *Writer, columns: []const Text, row: []const Cell) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try object(&s, columns, row);
    try w.writeByte('\n');
}

fn object(s: *std.json.Stringify, columns: []const Text, row: []const Cell) !void {
    try s.beginObject();
    for (columns, row) |name, cell| {
        try s.objectField(name);
        switch (cell) {
            .none => try s.write(null),
            .text => |v| try s.write(v),
            .int => |v| try s.write(v),
            .flag => |v| try s.write(v),
            .words => |v| try s.write(v),
            .time_ms => |ms| {
                var buf: [32]u8 = undefined;
                try s.write(utc(&buf, ms, .iso) catch unreachable); // The ISO timestamp fits in 32 bytes.
            },
            .raw => |v| {
                try s.beginWriteRaw();
                try s.writer.writeAll(v);
                s.endWriteRaw();
            },
        }
    }
    try s.endObject();
}

/// The table text of a cell: control bytes and invisible format characters escaped.
pub fn plain(a: A, cell: Cell) !Text {
    var out: Writer.Allocating = .init(a);
    const w = &out.writer;
    switch (cell) {
        .none => try w.writeByte('-'),
        .text => |v| try w.print("{f}", .{safe(v)}),
        .int => |v| try w.print("{d}", .{v}),
        .flag => |v| try w.writeAll(if (v) "yes" else "no"),
        .words => |list| for (list, 0..) |v, i| try w.print("{s}{f}", .{ if (i == 0) "" else ",", safe(v) }),
        .time_ms => |ms| {
            var buf: [32]u8 = undefined;
            try w.writeAll(try utc(&buf, ms, .table));
        },
        .raw => |v| try w.print("{f}", .{safe(v)}),
    }
    return out.written();
}

/// Print validated MCP blocks without decoding media or following links.
pub fn blocks(w: *Writer, content: []const std.json.Value, structured: bool) !void {
    if (content.len == 0 and structured) try w.writeAll("[structured only: use -f json]\n");
    for (content) |block| {
        const kind = block.object.get("type").?.string;
        if (!std.mem.eql(u8, kind, "text")) {
            try w.print("[{s}]\n", .{kind});
            continue;
        }
        const body = block.object.get("text").?.string;
        try w.print("{f}", .{Safe{ .text = body, .multiline = true }});
        if (!std.mem.endsWith(u8, body, "\n")) try w.writeByte('\n');
    }
}

pub fn safe(text: Text) Safe {
    return .{ .text = text };
}

/// Escape what could forge or hide terminal output; keep printable UTF-8.
pub const Safe = struct {
    text: Text,
    multiline: bool = false,

    pub fn format(self: Safe, w: *Writer) Writer.Error!void {
        var i: usize = 0;
        while (i < self.text.len) {
            const n = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            if (n > 1 and i + n <= self.text.len) {
                const c = std.unicode.utf8Decode(self.text[i..][0..n]) catch 0;
                if (c >= 0xa0) {
                    if (invisible(c)) try w.print("\\u{{{x}}}", .{c}) else try w.writeAll(self.text[i..][0..n]);
                    i += n;
                    continue;
                }
            }
            const b = self.text[i];
            if (b == '\\' and !self.multiline) {
                try w.writeAll("\\\\");
            } else if ((b >= 0x20 and b < 0x7f) or (self.multiline and b == '\n')) {
                try w.writeByte(b);
            } else try w.print("\\x{x:0>2}", .{b});
            i += 1;
        }
    }
};

/// Format characters (Unicode category Cf) and line or paragraph separators that
/// can reorder, hide or break a line.
pub fn invisible(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0xad, 0xad },       .{ 0x600, 0x605 },     .{ 0x61c, 0x61c },     .{ 0x6dd, 0x6dd },
        .{ 0x70f, 0x70f },     .{ 0x890, 0x891 },     .{ 0x8e2, 0x8e2 },     .{ 0x180e, 0x180e },
        .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x2064 },   .{ 0x2066, 0x206f },
        .{ 0xfeff, 0xfeff },   .{ 0xfff9, 0xfffb },   .{ 0x110bd, 0x110bd }, .{ 0x110cd, 0x110cd },
        .{ 0x13430, 0x1343f }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1d173, 0x1d17a }, .{ 0xe0001, 0xe0001 },
        .{ 0xe0020, 0xe007f },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

/// Terminal columns of escaped (valid UTF-8) text; East Asian wide and fullwidth count two.
pub fn width(text: Text) usize {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch return text.len).iterator();
    var prev: u21 = 0xfe0f;
    while (it.nextCodepoint()) |c| {
        n += columnsOf(c);
        // Emoji presentation widens a narrow base to two columns.
        if (c == 0xfe0f and columnsOf(prev) == 1) n += 1;
        prev = c;
    }
    return n;
}

fn columnsOf(c: u21) usize {
    return if (joining(c)) 0 else @as(usize, 1) + @intFromBool(wide(c));
}

/// Combining marks, variation selectors, emoji skin tones and the zero-width joiner
/// extend the previous character; a cut never separates them from it.
fn joining(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x300, 0x36f },     .{ 0x1ab0, 0x1aff }, .{ 0x1dc0, 0x1dff }, .{ 0x200d, 0x200d },
        .{ 0x20d0, 0x20ff },   .{ 0xfe00, 0xfe0f }, .{ 0xfe20, 0xfe2f }, .{ 0x1f3fb, 0x1f3ff },
        .{ 0xe0100, 0xe01ef },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

fn wide(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0x1100, 0x115f },   .{ 0x2e80, 0x303e },   .{ 0x3041, 0x33ff },   .{ 0x3400, 0x4dbf },
        .{ 0x4e00, 0x9fff },   .{ 0xa000, 0xa4cf },   .{ 0xac00, 0xd7a3 },   .{ 0xf900, 0xfaff },
        .{ 0xfe30, 0xfe4f },   .{ 0xff00, 0xff60 },   .{ 0xffe0, 0xffe6 },   .{ 0x1f300, 0x1f64f },
        .{ 0x1f680, 0x1f6ff }, .{ 0x1f7e0, 0x1f7eb }, .{ 0x1f900, 0x1f9ff }, .{ 0x1fa70, 0x1faff },
        .{ 0x20000, 0x2fffd }, .{ 0x30000, 0x3fffd },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

/// Cut to `max` columns, never inside a wide character or before its combining
/// marks, and end with an ellipsis.
fn clip(a: A, text: Text, max: usize) !Text {
    if (width(text) <= max) return text;
    var used: usize = 0;
    var end: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch return text[0..@min(text.len, max)]).iterator();
    while (it.nextCodepointSlice()) |cp| {
        const c = std.unicode.utf8Decode(cp) catch 0;
        var cols = columnsOf(c);
        // A base followed by U+FE0F is one two-column cell: measure it with its selector.
        if (cols == 1 and std.mem.startsWith(u8, text[end + cp.len ..], "\u{fe0f}")) cols = 2;
        if (cols != 0 and used + cols > max -| 1) break;
        used += cols;
        end += cp.len;
    }
    return std.mem.concat(a, u8, &.{ text[0..end], "…" });
}

const Style = enum { table, iso };

/// `2026-12-15 08:30Z` for tables, `2026-12-15T08:30:12Z` for JSON.
pub fn utc(buf: []u8, ms: i64, style: Style) !Text {
    const secs: u64 = @intCast(@max(0, @divFloor(ms, 1000)));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const y = yd.year;
    const mo = md.month.numeric();
    const d = md.day_index + 1;
    const h = ds.getHoursIntoDay();
    const mi = ds.getMinutesIntoHour();
    return switch (style) {
        .table => std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}Z", .{ y, mo, d, h, mi }),
        .iso => std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ y, mo, d, h, mi, ds.getSecondsIntoMinute() }),
    };
}

/// The subset of `all` cells named by `picked` (in that order), or the defaults.
pub fn pick(a: A, all: []const Text, row: []const Cell, picked: []const Text) ![]const Cell {
    const out = try a.alloc(Cell, picked.len);
    for (picked, out) |name, *cell| {
        const at = for (all, 0..) |n, j| {
            if (std.mem.eql(u8, n, name)) break j;
        } else unreachable; // The parser accepts only listed columns.
        cell.* = row[at];
    }
    return out;
}

test "tables pad columns, escape control bytes and count wide characters; a pipe cuts nothing" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    const long: [70]u8 = @splat('x');
    try table(&out.writer, a, &.{ "id", "first_message", "turns" }, &.{
        &.{ .{ .text = "a1" }, .{ .text = "修复\x1b[2J" }, .{ .int = 3 } },
        &.{ .{ .text = "b22" }, .{ .text = &long }, .none },
    }, null);
    try t.expectEqualStrings(
        "ID   FIRST MESSAGE" ++ @as([57]u8, @splat(' ')) ++ "  TURNS\n" ++
            "a1   修复\\x1b[2J" ++ @as([61]u8, @splat(' ')) ++ "3\n" ++
            "b22  " ++ long ++ "  -\n",
        out.written(),
    );
}

test "on a terminal only the last free-text column is cut, at a display-width boundary" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id: [32]u8 = @splat('f');
    const rows = [_][]const Cell{
        &.{ .{ .text = &id }, .{ .text = "flaky" }, .{ .text = "修复解析器测试中的偶发失败问题" } },
        &.{ .{ .text = "short" }, .none, .{ .text = "e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}" } },
    };
    var out: Writer.Allocating = .init(a);
    // 32 + 2 + 5 + 2 = 41 columns before the message; 16 remain at width 57.
    try table(&out.writer, a, &.{ "id", "name", "first_message" }, &rows, 57);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| try t.expect(width(line) <= 57);
    // An odd budget never splits a wide character: 7 CJK (14) + … (1) = 15 of 16.
    try t.expect(std.mem.indexOf(u8, out.written(), &id ++ "  flaky  修复解析器测试…\n") != null);
    // Combining accents stay with their letter: 15 letters + … = 16 columns.
    try t.expect(std.mem.indexOf(u8, out.written(), "-      e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}…\n") != null);
    // Ids are never cut, even when nothing else can give way.
    out = .init(a);
    try table(&out.writer, a, &.{ "id", "name", "first_message" }, &rows, 20);
    try t.expect(std.mem.indexOf(u8, out.written(), &id) != null);
    // A table that fits is printed whole.
    out = .init(a);
    try table(&out.writer, a, &.{ "id", "first_message" }, &.{&.{ .{ .text = "a" }, .{ .text = "fits" } }}, 80);
    try t.expectEqualStrings("ID  FIRST MESSAGE\na   fits\n", out.written());
}

test "show prints whole values as field lines" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    try fields(&out.writer, a, &.{ "id", "last_activity", "complete" }, &.{ .{ .text = &@as([70]u8, @splat('x')) }, .{ .time_ms = 1765787412345 }, .{ .flag = false } });
    try t.expectEqualStrings("id" ++ @as([13]u8, @splat(' ')) ++ @as([70]u8, @splat('x')) ++ "\nlast_activity  2025-12-15 08:30Z\ncomplete" ++ @as([7]u8, @splat(' ')) ++ "no\n", out.written());
}

test "JSON keeps column names as keys and typed values" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    const all = [_]Text{ "id", "window", "efforts", "notes", "last_activity", "budget" };
    const row = [_]Cell{ .{ .text = "m\n" }, .{ .int = 200000 }, .{ .words = &.{ "low", "high" } }, .none, .{ .time_ms = 1765787412345 }, .{ .raw = "0.25" } };
    try jsonRows(&out.writer, &.{ "id", "window" }, &.{try pick(a, &all, &row, &.{ "id", "window" })});
    try jsonObject(&out.writer, &all, &row);
    try t.expectEqualStrings(
        \\[{"id":"m\n","window":200000}]
        \\{"id":"m\n","window":200000,"efforts":["low","high"],"notes":null,"last_activity":"2025-12-15T08:30:12Z","budget":0.25}
        \\
    , out.written());
}

test "emoji count two columns and a skin tone stays with its base" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]Text{ "\u{1f680}", "\u{1fa77}", "\u{1f7e0}", "\u{1f44d}\u{1f3fd}" }) |e| try t.expectEqual(2, width(e));
    try t.expectEqualStrings("\u{1f44d}\u{1f3fd}…", try clip(ar.allocator(), "\u{1f44d}\u{1f3fd}\u{1f44d}\u{1f3fd}", 3));
    // U+2764 U+FE0F is two columns and a cut keeps the selector with its base.
    try t.expectEqual(2, width("\u{2764}\u{fe0f}"));
    try t.expectEqual(3, width("a\u{2764}\u{fe0f}"));
    try t.expectEqualStrings("\u{2764}\u{fe0f}…", try clip(ar.allocator(), "\u{2764}\u{fe0f}\u{2764}\u{fe0f}", 3));
}
