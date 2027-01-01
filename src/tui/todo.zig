//! The model's plan, `working/todo.md`: one `- [x] done`, `- [>] current` or
//! `- [ ] pending` item per line, written with Bash. The host reads it after
//! each Bash call settles and stamps when each item changes state. Nothing
//! here reaches the model; malformed lines are ignored.

const std = @import("std");
const mem = std.mem;
const m = @import("hanu_model");
const A = mem.Allocator;
const Todo = @This();

pub const max_bytes = 64 * 1024;
pub const max_items = 200;
pub const max_text = 240;

pub const Mark = enum { done, current, pending };

pub const Item = struct {
    mark: Mark,
    text: []const u8,
    child: bool = false,
    /// Milliseconds on the view clock: first read, became current, became done.
    seen: i64,
    started: ?i64 = null,
    ended: ?i64 = null,
};

items: std.ArrayList(Item) = .empty,
/// Re-reading the same file after another Bash call must not revive a finished plan.
content: ?m.BlobHash = null,
retired: bool = false,
/// A reader choice belongs to this plan, not a particular panel opening.
collapsed: bool = false,

pub fn deinit(t: *Todo, a: A) void {
    for (t.items.items) |item| a.free(item.text);
    t.items.deinit(a);
    t.* = .{};
}

pub const Line = struct { mark: Mark, text: []const u8, child: bool };

/// One item line, or null when it is not one.
pub fn line(raw: []const u8) ?Line {
    const s = mem.trim(u8, raw, " \t\r");
    if (s.len < 7 or !mem.startsWith(u8, s, "- [") or s[4] != ']' or s[5] != ' ') return null;
    const mark: Mark = switch (s[3]) {
        'x', 'X' => .done,
        '>' => .current,
        ' ' => .pending,
        else => return null,
    };
    const text = mem.trim(u8, s[6..], " \t");
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return null;
    return .{
        .mark = mark,
        .text = text[0..m.utf8PrefixEnd(text, max_text)],
        .child = mem.startsWith(u8, raw, "  ") or raw[0] == '\t',
    };
}

/// Replace the list with `bytes`. A list of the same length keeps each
/// position's stamps, so a reworded item keeps its time; otherwise an item
/// keeps the stamps of an old item with the same text. A read longer than
/// `max_bytes` drops its cut last line.
pub fn update(t: *Todo, a: A, bytes: []const u8, now: i64) !void {
    const content = m.BlobHash.of(bytes[0..@min(bytes.len, max_bytes + 1)]);
    if (t.content) |old| if (old.eql(content)) return;
    var next: std.ArrayList(Item) = .empty;
    errdefer {
        for (next.items) |item| a.free(item.text);
        next.deinit(a);
    }
    const slice = bytes[0..@min(bytes.len, max_bytes)];
    const body = if (bytes.len > max_bytes) slice[0..(mem.findScalarLast(u8, slice, '\n') orelse 0)] else slice;
    var parsed: [max_items]Line = undefined;
    var n: usize = 0;
    var lines = mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        if (n == max_items) break;
        parsed[n] = line(raw) orelse continue;
        n += 1;
    }
    try next.ensureTotalCapacity(a, n);
    const by_position = n == t.items.items.len;
    var used: [max_items]bool = @splat(false);
    for (parsed[0..n], 0..) |p, at| {
        const old: ?Item = if (by_position) t.items.items[at] else for (t.items.items, 0..) |item, i| {
            if (!used[i] and mem.eql(u8, item.text, p.text)) {
                used[i] = true;
                break item;
            }
        } else null;
        const base: Item = old orelse .{ .mark = p.mark, .text = "", .seen = now };
        const was: ?Mark = if (old) |o| o.mark else null;
        next.appendAssumeCapacity(.{
            .mark = p.mark,
            .text = try a.dupe(u8, p.text),
            .child = p.child,
            .seen = base.seen,
            .started = switch (p.mark) {
                .pending => null,
                .current => if (was == .current) base.started else now,
                .done => base.started,
            },
            .ended = if (p.mark != .done) null else if (was == .done) base.ended else now,
        });
    }
    for (t.items.items) |item| a.free(item.text);
    t.items.deinit(a);
    t.* = .{ .items = next, .content = content, .collapsed = n != 0 and t.collapsed };
}

/// Keep the items and their stamps for Progress after leaving the dock.
pub fn finish(t: *Todo) void {
    t.retired = t.focus() == null;
}

pub fn active(t: *const Todo) bool {
    return !t.retired and t.items.items.len != 0;
}

pub fn done(t: *const Todo) usize {
    var n: usize = 0;
    for (t.items.items) |item| n += @intFromBool(item.mark == .done);
    return n;
}

/// The active boundary, or the next pending item when none is marked current.
pub fn focus(t: *const Todo) ?usize {
    var next: ?usize = null;
    for (t.items.items, 0..) |it, i| switch (it.mark) {
        .current => return i,
        .pending => next = next orelse i,
        .done => {},
    };
    return next;
}

/// How long a done item took: from when it became current, else from the
/// previous item's end or its first read. Null when nothing measured it.
pub fn took(t: *const Todo, i: usize) ?u64 {
    const item = t.items.items[i];
    const end = item.ended orelse return null;
    const start = item.started orelse blk: {
        var from = item.seen;
        for (t.items.items[0..i]) |prev| if (prev.ended) |e| {
            from = @max(from, e);
        };
        break :blk from;
    };
    if (item.started == null and start >= end) return null;
    return @intCast(@max(0, end - start));
}

const tt = std.testing;

test "todo lines: three marks, malformed lines ignored, text cut on a UTF-8 boundary" {
    try tt.expectEqual(Mark.done, line("- [x] read the old exporter").?.mark);
    try tt.expectEqual(Mark.done, line("  - [X] upper").?.mark);
    for ([_][]const u8{ "  ", "    ", "\t" }) |prefix| {
        var buf: [40]u8 = undefined;
        try tt.expect(line(try std.fmt.bufPrint(&buf, "{s}- [x] nested", .{prefix})).?.child);
    }
    try tt.expect(!line(" - [ ] top").?.child);
    try tt.expectEqual(Mark.current, line("- [>] write tests\r").?.mark);
    try tt.expectEqualStrings("write tests", line("- [>] write tests\r").?.text);
    try tt.expectEqual(Mark.pending, line("- [ ] implement").?.mark);
    for ([_][]const u8{ "", "# Plan", "- [ ]", "- [ ]   ", "- [?] odd", "* [x] star", "-[x] tight", "- [x]no space", "- [] empty", "1. [x] numbered", "- [x] \xff" }) |bad|
        try tt.expectEqual(null, line(bad));
    const long = "- [ ] " ++ @as([max_text - 1]u8, @splat('a')) ++ "é";
    try tt.expectEqual(max_text - 1, line(long).?.text.len);
}

test "todo update: caps items and bytes, drops a cut last line" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(tt.allocator);
    for (0..max_items + 5) |i| try big.print(tt.allocator, "- [ ] item {d}\n", .{i});
    try t.update(tt.allocator, big.items, 0);
    try tt.expectEqual(max_items, t.items.items.len);
    big.clearRetainingCapacity();
    while (big.items.len < max_bytes - 20) try big.appendSlice(tt.allocator, "#\n");
    try big.appendSlice(tt.allocator, "- [x] whole\n- [ ] cut off here");
    try tt.expect(big.items.len > max_bytes);
    try t.update(tt.allocator, big.items, 0);
    try tt.expectEqual(1, t.items.items.len);
    try tt.expectEqualStrings("whole", t.items.items[0].text);
    try t.update(tt.allocator, "", 0);
    try tt.expectEqual(0, t.items.items.len);
}

test "todo stamps: state changes stamp, carried items keep theirs, done takes its time" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    try t.update(tt.allocator, "- [>] read\n- [ ] write\n- [ ] ship\n", 1000);
    try tt.expectEqual(1000, t.items.items[0].started.?);
    try tt.expectEqual(0, t.done());
    try tt.expectEqualStrings("read", t.items.items[t.focus().?].text);
    try t.update(tt.allocator, "- [x] read\n- [>] write\n- [ ] ship\n", 51_000);
    try tt.expectEqual(1000, t.items.items[0].started.?);
    try tt.expectEqual(51_000, t.items.items[0].ended.?);
    try tt.expectEqual(50_000, t.took(0).?);
    try tt.expectEqual(51_000, t.items.items[1].started.?);
    try tt.expectEqual(null, t.items.items[2].started);
    // A rewrite that keeps the marks keeps the stamps.
    try t.update(tt.allocator, "# plan\n- [x] read\n- [>] write\n- [ ] ship\n", 90_000);
    try tt.expectEqual(51_000, t.items.items[1].started.?);
    // Straight from pending to done: measured from the previous end.
    try t.update(tt.allocator, "- [x] read\n- [x] write\n- [x] ship\n", 120_000);
    try tt.expectEqual(69_000, t.took(1).?);
    try tt.expectEqual(null, t.took(2));
    try tt.expectEqual(3, t.done());
    try tt.expectEqual(null, t.focus());
    // Back to pending clears the stamps.
    try t.update(tt.allocator, "- [ ] read\n", 130_000);
    try tt.expectEqual(null, t.items.items[0].started);
    try tt.expectEqual(null, t.items.items[0].ended);
    try tt.expectEqual(0, t.focus().?);
}

/// read done after 20 s, write current since 21 s, ship pending.
fn planned(t: *Todo) !void {
    try t.update(tt.allocator, "- [>] read\n- [ ] write\n- [ ] ship\n", 1000);
    try t.update(tt.allocator, "- [x] read\n- [>] write\n- [ ] ship\n", 21_000);
}

test "todo reword: the current item keeps its elapsed time" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    try planned(&t);
    try t.update(tt.allocator, "- [x] read\n- [>] write the exporter tests\n- [ ] ship\n", 40_000);
    try tt.expectEqualStrings("write the exporter tests", t.items.items[t.focus().?].text);
    try tt.expectEqual(@as(?i64, 21_000), t.items.items[t.focus().?].started);
}

test "todo reword: a done item keeps its duration" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    try planned(&t);
    try t.update(tt.allocator, "- [x] read the old exporter\n- [>] write\n- [ ] ship\n", 40_000);
    try tt.expectEqualStrings("read the old exporter", t.items.items[0].text);
    try tt.expectEqual(@as(?u64, 20_000), t.took(0));
    try tt.expectEqual(@as(?i64, 21_000), t.items.items[1].started);
}

test "todo insert: an item added at the top leaves the others' times alone" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    try planned(&t);
    try t.update(tt.allocator, "- [ ] scope\n- [x] read\n- [>] write\n- [ ] ship\n", 40_000);
    try tt.expectEqual(@as(?i64, null), t.items.items[0].started);
    try tt.expectEqual(@as(?u64, 20_000), t.took(1));
    try tt.expectEqual(@as(?i64, 21_000), t.items.items[2].started);
    try tt.expectEqual(@as(?i64, null), t.items.items[3].started);
}

test "todo remove: dropping an item leaves the others' times alone" {
    var t: Todo = .{};
    defer t.deinit(tt.allocator);
    try planned(&t);
    try t.update(tt.allocator, "- [>] write\n- [ ] ship\n", 40_000);
    try tt.expectEqual(@as(?i64, 21_000), t.items.items[0].started);
    try tt.expectEqualStrings("ship", t.items.items[1].text);
    try tt.expectEqual(@as(?i64, null), t.items.items[1].started);
}
