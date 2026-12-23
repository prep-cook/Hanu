const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const Usage = @import("usage.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Agents = Usage.Agents;
const Row = @import("report.zig").Row;
const Settings = @import("settings.zig");
const Stats = @import("stats.zig");
const Tab = Settings.Tab;
const Action = Settings.Action;
const Range = rt.stats.Range;
const level = Stats.level;
const weeks = Stats.weeks;
const ms_per_day = std.time.ms_per_day;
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

fn initNode(model: []const u8) m.EventNode {
    return .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .base_env_hash = m.BlobHash.of(""), .model = model, .prompt_hash = m.BlobHash.of("") } } };
}

/// Drive the same verified journal path as the panel, not a synthetic summary.
fn sessionLog(a: A, root: Io.Dir, path: []const u8, model: []const u8, turns: []const m.EventNode, tail: []const u8) !void {
    const dir = try root.createDirPathOpen(testing.io, path, .{});
    defer dir.close(testing.io);
    var out: std.ArrayList(u8) = .empty;
    try record(a, &out, &.{initNode(model)});
    for (turns, 1..) |turn, i| {
        var node = turn;
        node.id = @fromBackingInt(@intCast(i));
        node.parent_id = @fromBackingInt(@intCast(i - 1));
        node.kind.model_turn.model = model;
        try record(a, &out, &.{node});
    }
    try out.appendSlice(a, tail);
    try dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = out.items });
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
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try testWindow(a, 120, 14);
    try u.render(a, w, theme.palette(.main), .{ .meter = b.usage, .rows = &.{row} });
    const text = try screenText(a, w);
    try testing.expectEqualStrings("  this session", try rowText(a, w, 4));
    try testing.expectEqualStrings("  cost $0.42 · cache hit 74% · 2 requests", try rowText(a, w, 5));
    try testing.expectEqualStrings("  model           in  cached   out   cost", try rowText(a, w, 7));
    try testing.expectEqualStrings("  gpt-6.2-sol  41.2k   30.5k  3.1k  $0.42", try rowText(a, w, 8));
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
    var u: Settings = .{ .tab = .usage };
    const w = try testWindow(a, 80, 14);
    try u.render(a, w, theme.palette(.main), .{ .meter = b.usage, .rows = &.{.{ .model = "other-model", .input = 2_000, .output = 400, .requests = 1 }} });
    const text = try screenText(a, w);
    try testing.expect(has(text, "cost — · cache hit 0% · 1 request"));
    try testing.expect(has(text, "—*"));
    try testing.expect(has(text, "* no price for other-model; set it in the model catalog"));
    // No response yet: no table.
    var empty: Settings = .{ .tab = .usage };
    const e = try testWindow(a, 80, 8);
    try empty.render(a, e, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    try testing.expect(has(try screenText(a, e), "no responses yet"));
}

test "Stats: several sessions add up by model; a corrupt one is skipped and counted" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/one", "sol", &.{ response(now - 1000, 1000, 500, 100, 2_000_000), response(now - 2000, 1000, 0, 100, 1_000_000) }, "");
    try sessionLog(a, tmp.dir, "p/two", "sol", &.{response(now - 3 * ms_per_day, 4000, 1000, 400, 1_000_000)}, "");
    try sessionLog(a, tmp.dir, "p/three", "free", &.{response(now - 40 * ms_per_day, 500, 0, 50, null)}, "");
    try sessionLog(a, tmp.dir, "p/bad", "sol", &.{response(now, 9, 9, 9, 9)}, "{\"hash\":\"bad\",\"nodes\":[]}\n");
    const st = try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now);
    defer st.destroy();
    try testing.expectEqual(1, st.unreadable);
    const all = st.summary(.all);
    try testing.expectEqual(3, all.sessions);
    try testing.expectEqual(3, all.days.len);
    try testing.expectEqual(4_000_000, all.totals.cost_microusd);
    try testing.expect(all.totals.priced < all.totals.requests);
    try testing.expectEqual(2, all.models.len);
    const sol = all.models[0];
    try testing.expectEqualStrings("sol", sol.model);
    try testing.expectEqual(6000, sol.totals.input);
    try testing.expectEqual(1500, sol.totals.cached);
    try testing.expectEqual(600, sol.totals.output);
    try testing.expectEqual(3, sol.totals.requests);
    try testing.expectEqualStrings("free", all.models[1].model);
    try testing.expect(all.models[1].totals.priced == 0);
}

test "Stats: an empty journal without publication is not unreadable" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.createDirPathOpen(testing.io, "p/empty", .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = "" });
    const st = try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now);
    defer st.destroy();
    try testing.expectEqual(0, st.unreadable);
    try testing.expectEqual(0, st.summary(.all).sessions);
}

test "Stats: 7d and 30d count responses by their own UTC calendar day" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A single session straddles each UTC midnight. Now is noon, not midnight.
    try sessionLog(a, tmp.dir, "p/one", "sol", &.{
        response(day0 + ms_per_day, 1, 0, 0, 0),
        response(day0 + ms_per_day - 1, 10, 0, 1, 1),
        response(day0 - 6 * ms_per_day, 20, 0, 2, 2),
        response(day0 - 6 * ms_per_day - 1, 30, 0, 3, 3),
        response(day0 - 29 * ms_per_day, 40, 0, 4, 4),
        response(day0 - 29 * ms_per_day - 1, 80, 0, 8, 8),
    }, "");
    try sessionLog(a, tmp.dir, "p/two", "old", &.{response(now - 200 * ms_per_day, 160, 0, 16, 16)}, "");
    const st = try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now);
    defer st.destroy();
    const week = st.summary(.week);
    try testing.expectEqual(1, week.sessions);
    try testing.expectEqual(30, week.models[0].totals.input);
    try testing.expectEqual(3, week.totals.cost_microusd);
    try testing.expectEqual(2, week.days.len);
    const mon = st.summary(.month);
    try testing.expectEqual(100, mon.models[0].totals.input);
    try testing.expectEqual(1, mon.models.len);
    try testing.expectEqual(4, mon.days.len);
    const all = st.summary(.all);
    try testing.expectEqual(2, all.sessions);
    try testing.expectEqual(7, all.days.len);
    try testing.expectEqual(341, all.totals.input);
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
    const today = @divFloor(now, ms_per_day);
    const first = Stats.firstDay(today);
    try testing.expectEqual(0, @mod(first + 3, 7));
    const last = today - first;
    try testing.expect(last >= (weeks - 1) * 7 and last < weeks * 7);
}

fn statsWindow(a: A, cols: u16, u: *Settings) !v.Window {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/one", "gpt-6.2-sol-with-a-long-name", &.{ response(now - 1000, 12_300_000, 9_100_000, 1_200_000, 20_400_000), response(now - 9 * ms_per_day, 100, 0, 10, 100) }, "");
    try sessionLog(a, tmp.dir, "p/two", "other", &.{response(now - 2 * ms_per_day, 1_000, 0, 10, null)}, "");
    u.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    u.tab = .stats;
    const w = try testWindow(a, cols, 30);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    return w;
}

test "Stats: the heatmap, the totals, a share per model; r cycles the range" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try statsWindow(a, 120, &u);
    const text = try screenText(a, w);
    try testing.expect(has(text, "this machine · all time"));
    try testing.expect(has(text, "r all/7d/30d"));
    try testing.expect(has(text, "Mon "));
    try testing.expect(has(text, "█"));
    const last_col = kit.item_x + 4 + weeks - 1;
    try testing.expectEqualStrings("█", w.readCell(last_col, 11).?.char.grapheme); // Friday
    try testing.expectEqualStrings(" ", w.readCell(last_col, 12).?.char.grapheme);
    try testing.expectEqualStrings("░", w.readCell(last_col - 1, 9).?.char.grapheme);
    try testing.expect(has(text, "sessions 2 · active days 3 · total $20.4001*"));
    try testing.expect(has(text, "current streak 1") and has(text, "longest streak 1"));
    try testing.expect(has(text, "most active day 2024-10-04") and has(text, "longest session"));
    try testing.expect(!has(text, "cache writes"));
    _ = u.key(.{ .codepoint = ']' }, false);
    try u.render(a, w, theme.palette(.main), .{});
    try testing.expectEqualStrings("  model                            in  cached   out      cost  share", try rowStarting(a, w, "model "));
    try testing.expectEqualStrings("  gpt-6.2-sol-with-a-long-name  12.3M    9.1M  1.2M  $20.4001   100%", try rowStarting(a, w, "gpt-"));
    try testing.expectEqualStrings("  other                          1.0k       0    10        —*      —", try rowStarting(a, w, "other "));
    try testing.expect(has(text, "* no price for other; set it in the model catalog"));
    _ = u.key(.{ .codepoint = '[' }, false);
    _ = u.key(.{ .codepoint = 'r' }, false);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    const week = try screenText(a, w);
    try testing.expect(has(week, "this machine · 7d"));
    try testing.expect(has(week, "sessions 2 · active days 2"));
    try testing.expect(has(week, "█")); // the heatmap still shows 52 weeks
    try testing.expectEqualStrings("░", w.readCell(last_col - 1, 9).?.char.grapheme);
    // ←/→ switch tabs; Esc closes.
    _ = u.key(.{ .codepoint = v.Key.left }, false);
    try testing.expectEqual(Tab.usage, u.tab);
    try testing.expectEqual(Action.close, u.key(.{ .codepoint = v.Key.escape }, false));
}

test "Stats below 60 columns drops the heatmap and wraps model names" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try statsWindow(a, 50, &u);
    const text = try screenText(a, w);
    try testing.expect(!has(text, "Mon "));
    try testing.expect(!has(text, "█"));
    try testing.expect(has(text, "sessions 2"));
    _ = u.key(.{ .codepoint = ']' }, false);
    try u.render(a, w, theme.palette(.main), .{});
    const models = try screenText(a, w);
    try testing.expect(has(models, "gpt-6.2-sol"));
    try testing.expect(has(models, "long-name"));
    try testing.expect(!has(models, kit.glyph.ellipsis));
    // Exact dollars keep a space from the column before.
    try testing.expect(has(models, " $20.400100") or has(models, " $20.4001"));
    try testing.expect(has(models, "12.3M"));
    for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= 50);
}

test "Stats says loading… until the worker delivers, and when the sessions cannot be read" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Settings = .{ .tab = .stats };
    const w = try testWindow(a, 80, 10);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    try testing.expect(has(try screenText(a, w), "loading…"));
    u.stats.loaded(null);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    try testing.expect(has(try screenText(a, w), "Cannot read sessions"));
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
    try record(a, &out, &.{initNode("sol")});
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
    const st = try rt.stats.load(peak.allocator(), testing.io, root, null, now);
    defer st.destroy();
    try testing.expectEqual(0, st.unreadable);
    try testing.expectEqual(400, st.summary(.all).models[0].totals.requests);
    // The journal is over 3 MiB; the read never holds more than a record or two.
    try testing.expect(peak.peak < 512 * 1024);
}

test "Stats counts a journal with a pre-model response as unreadable" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const old =
        \\{"hash":"f1abd027deb1cd9ac98c313f1bc1f4656f1f1df3cd75ee41c1eea801ae8a4156","nodes":[{"id":1,"parent_id":"root","kind":{"model_turn":{"assistant_text":"done","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"completed"}},"ts_ms":1}]}
        \\
    ;
    try sessionLog(ar.allocator(), tmp.dir, "p/old", "sol", &.{}, old);
    const st = try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now);
    defer st.destroy();
    try testing.expectEqual(1, st.unreadable);
    try testing.expectEqual(0, st.summary(.all).sessions);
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
    const st = try rt.stats.load(testing.allocator, testing.io, root, null, now);
    defer st.destroy();
    try testing.expectEqual(0, st.unreadable);
    try testing.expectEqual(3, st.summary(.all).models[0].totals.requests);
}

test "money prints as the limits do, exact; an all-unpriced total is —" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/free", "free", &.{response(now - 1000, 1_000, 0, 10, null)}, "");
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    u.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    u.tab = .stats;
    const w = try testWindow(a, 100, 24);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    const text = try screenText(a, w);
    try testing.expect(has(text, "total —"));
    try testing.expect(!has(text, "$0.00"));
    var b: m.Budget = .{};
    b = b.measured(.{ .input = 100, .output = 10, .cost_microusd = 425_000 });
    u.tab = .usage;
    var row: Row = .{ .model = "m" };
    row.add(b.usage);
    try u.render(a, w, theme.palette(.main), .{ .meter = b.usage, .rows = &.{row} });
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

fn agentsWindow(a: A, u: *Settings, session: Io.Dir, cols: u16) !v.Window {
    u.usage.agentsLoaded(try Agents.load(testing.allocator, testing.io, session));
    u.usage.mode = .agents;
    const w = try testWindow(a, cols, 14);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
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
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 120);
    const text = try screenText(a, w);
    try testing.expectEqualStrings("  this session", try rowText(a, w, 4));
    try testing.expectEqualStrings("  2 workers", try rowText(a, w, 5));
    try testing.expectEqualStrings("", try rowText(a, w, 6));
    try testing.expectEqualStrings("  run      state    model          turns     cost  children", try rowText(a, w, 7));
    try testing.expectEqualStrings("  77c0a1…  exited   gpt-6.2-sol        4  $0.0812     $0.00", try rowText(a, w, 8));
    try testing.expectEqualStrings("  9be4f2…  running  gpt-6.3-astra      2    $0.21    $0.045", try rowText(a, w, 9));
    try testing.expectEqualStrings("  total                                6  $0.2912    $0.045", try rowText(a, w, 10));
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
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 120);
    const text = try screenText(a, w);
    // The readable rows stay; the total does not guess.
    try testing.expect(has(text, "  this session\n  2 workers"));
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
    var u: Settings = .{ .tab = .usage, .usage = .{ .mode = .agents } };
    defer u.deinit();
    const w = try testWindow(a, 80, 10);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    try testing.expect(has(try screenText(a, w), "loading…"));
    // No `agents` directory: no worker ever ran.
    _ = try agentsWindow(a, &u, tmp.dir, 80);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    const text = try screenText(a, w);
    try testing.expect(has(text, "no worker runs in this session"));
    try testing.expect(!has(text, "total"));
    u.usage.agentsLoaded(null);
    try u.render(a, w, theme.palette(.main), .{ .meter = .{}, .rows = &.{} });
    try testing.expect(has(try screenText(a, w), "Cannot read the agent ledger"));
}

test "settings wraps, preserves scroll and requests Stats once, including failure" {
    var u: Settings = .{ .tab = .usage };
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = ']' }, false));
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = 'r' }, false));
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false));
    u.cursor().top = 5;
    try testing.expectEqual(Action.stats, u.key(.{ .codepoint = v.Key.right }, false));
    try testing.expect(u.stats.state == .loading);
    u.stats.loaded(null);
    _ = u.key(.{ .codepoint = v.Key.tab }, false);
    try testing.expectEqual(Tab.status, u.tab);
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = v.Key.tab, .mods = .{ .shift = true } }, false));
    try testing.expect(u.tab == .stats and u.stats.state == .failed);
    _ = u.key(.{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false);
    try testing.expectEqual(Range.all, u.stats.range);
    _ = u.key(.{ .codepoint = 'r' }, false);
    try testing.expectEqual(Range.week, u.stats.range);
    try testing.expectEqual(Action.agents, u.key(.{ .codepoint = v.Key.left }, false));
    try testing.expectEqual(5, u.cursor().top);
    _ = u.key(.{ .codepoint = '[' }, false);
    try testing.expect(u.usage.mode == .session and u.cursor().top == 0);
    try testing.expectEqual(Action.none, u.key(.{ .codepoint = 'q' }, true));
}

test "Agents on narrow panels drops children, then model, then turns; rows fit the width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    var u: Settings = .{ .tab = .usage };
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
    var u: Settings = .{ .tab = .usage };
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

test "Agents wraps a long CJK model name within its column" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    const sub = "agents/" ++ parent_a;
    try rt.ledger.write(testing.io, try tmp.dir.realPathFileAlloc(testing.io, sub, a), worker(parent_a, "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5", .running, "通义千问超长模型名称测试版本二〇二六年十二月发布", 1, 1_000, 0, 40));
    var u: Settings = .{ .tab = .usage };
    defer u.deinit();
    const w = try agentsWindow(a, &u, tmp.dir, 80);
    try testing.expect(has(try rowStarting(a, w, "run "), "model"));
    const row = try rowStarting(a, w, "e5e5e5");
    try testing.expect(has(try screenText(a, w), "十二月发布"));
    try testing.expect(has(row, "通义千问") and has(row, "$0.001"));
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
    var u: Settings = .{ .tab = .usage };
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

test "settings cell goldens at 120x40 and 60x20, all languages, both Usage views" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try ledger(a, tmp.dir);
    var panel: Settings = .{ .tab = .usage };
    defer panel.deinit();
    _ = try agentsWindow(a, &panel, tmp.dir, 120);
    _ = try statsWindow(a, 120, &panel);
    const Golden = struct { lang: m.Language, tabs: []const u8, key: []const u8, servers: []const u8, modes: []const u8, machine: []const u8 };
    for ([_]Golden{
        .{ .lang = .en, .tabs = "  Status · Config · Usage · Stats", .key = "  Key              env DEMO_KEY", .servers = "  MCP servers      none", .modes = "  Session · Agents", .machine = "  this machine · all time" },
        .{ .lang = .@"zh-TW", .tabs = "  狀態 · 設定 · 用量 · 統計", .key = "  金鑰          env DEMO_KEY", .servers = "  MCP 伺服器    無", .modes = "  工作階段 · 子代理程式", .machine = "  本機 · 全部" },
        .{ .lang = .@"zh-CN", .tabs = "  状态 · 配置 · 用量 · 统计", .key = "  密钥        env DEMO_KEY", .servers = "  MCP 服务器  无", .modes = "  会话 · 子智能体", .machine = "  本机 · 全部" },
    }) |gold| for ([_]u16{ 120, 60, 120 }) |cols| {
        const win = try testWindow(a, cols, if (cols == 60) 20 else 40);
        const input: @import("status.zig").Input = .{
            .lang = gold.lang,
            .version = "1.0",
            .name = "工作",
            .id = "id",
            .cwd = "/tmp/demo",
            .model = "m",
            .effort = "high",
            .status = .{ .provider = "Responses", .key_source = "env DEMO_KEY", .sources = "flag" },
            .meter = .{ .turn = 1, .cost_microusd = 20_000 },
            .rows = &.{.{ .model = "m", .requests = 1, .priced = 1, .cost = 20_000 }},
        };
        for ([_]Tab{ .status, .config, .usage, .usage, .stats }, 0..) |tab, i| {
            panel.config.rows = &.{.{ .key = "context_window", .source = "flag", .value = "8192" }};
            panel.tab = tab;
            panel.usage.mode = if (i == 3) .agents else .session;
            try panel.render(a, win, pal, input);
            try testing.expectEqualStrings(gold.tabs, try rowText(a, win, 0));
            try testing.expectEqualStrings("", try rowText(a, win, 1));
            for (0..win.height) |y| {
                const row = try rowText(a, win, @intCast(y));
                try testing.expect(row.len == 0 or mem.startsWith(u8, row, "  ") or (tab == .config and mem.startsWith(u8, row, kit.glyph.select ++ " ")));
                try testing.expect(theme.width(row) <= cols - 2 and !has(row, "\u{273b}"));
            }
            try testing.expectEqual(cols - 2, theme.width(try rowText(a, win, win.height - 1)));
            switch (tab) {
                .status => {
                    try testing.expectEqualStrings(gold.key, try rowText(a, win, 9));
                    try testing.expectEqualStrings(gold.servers, try rowText(a, win, 10));
                },
                .config => {
                    const row = try rowText(a, win, 5);
                    try testing.expect(has(row, "context_window") and has(row, "8192") and has(row, @import("../i18n.zig").of(gold.lang).config.sources.flag));
                },
                .usage => {
                    try testing.expectEqualStrings(gold.modes, try rowText(a, win, 2));
                    try testing.expectEqualStrings("", try rowText(a, win, 3));
                    try testing.expectEqualStrings("", try rowText(a, win, 6));
                    const row = try rowStarting(a, win, if (i == 3) "77c0a1" else "m ");
                    if (i == 3) {
                        try testing.expect(has(row, "gpt-6.2-sol") and has(row, "$0.0812"));
                        try testing.expect(mem.endsWith(u8, row, "$0.00"));
                    } else {
                        const expected = if (gold.lang == .en) "  m       0       0    0  $0.02" else "  m        0     0     0  $0.02";
                        try testing.expectEqualStrings(expected, row);
                    }
                },
                .stats => {
                    try testing.expectEqualStrings(gold.machine, try rowText(a, win, 4));
                    _ = panel.key(.{ .codepoint = ']' }, false);
                    _ = panel.key(.{ .codepoint = v.Key.end }, false);
                    try panel.render(a, win, pal, input);
                    _ = panel.key(.{ .codepoint = '[' }, false);
                    const row = try rowStarting(a, win, "gpt-");
                    try testing.expect(!has(row, kit.glyph.ellipsis));
                    const end = mem.find(u8, row, kit.glyph.scrollbar) orelse row.len;
                    const content = mem.trimEnd(u8, row[0..end], " ");
                    try testing.expect(mem.endsWith(u8, content, "100%"));
                    try testing.expect(theme.width(content) <= cols - 2);
                },
            }
        }
    };
}

test "Usage wraps long summaries between metrics at 60x20" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .usage };
    const w = try testWindow(a, 60, 20);
    const cost = 1_234_567_890_123_456;
    try panel.render(a, w, theme.palette(.main), .{
        .meter = .{ .turn = 123456, .input = 100, .cached = 100, .cost_microusd = cost },
        .rows = &.{.{ .model = "large", .requests = 123456, .priced = 123456, .cost = cost }},
    });
    try testing.expectEqualStrings("  cost $1234567890.123456 · cache hit 100%", try rowText(a, w, 5));
    try testing.expectEqualStrings("  123456 requests", try rowText(a, w, 6));
    try testing.expect(mem.endsWith(u8, try rowStarting(a, w, "large "), "  $1234567890.123456"));
}

test "Usage scrolls past wrapped rows at 60x20 without moving either tab bar" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .usage };
    const w = try testWindow(a, 60, 20);
    var rows: [11]Row = @splat(.{ .model = "long-model-name-that-needs-another-line", .requests = 1, .priced = 1 });
    rows[10].model = "last";
    const input: @import("status.zig").Input = .{ .rows = &rows, .meter = .{ .turn = rows.len, .cost_microusd = 0 } };
    try panel.render(a, w, theme.palette(.main), input);
    try testing.expect(!has(try screenText(a, w), "  last "));
    _ = panel.key(.{ .codepoint = v.Key.end }, false);
    try panel.render(a, w, theme.palette(.main), input);
    try testing.expectEqualStrings("  Session · Agents", try rowText(a, w, 2));
    try testing.expectEqualStrings("", try rowText(a, w, 3));
    try testing.expect(has(try rowText(a, w, 17), "line"));
    try testing.expect(has(try rowText(a, w, 18), "  last "));
    try testing.expect(has(try rowText(a, w, 19), "Esc close"));
}

test "Status sanitizes and wraps by grapheme, stacks at 20 and keeps the active tab at short heights" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var panel: Settings = .{};
    const input: @import("status.zig").Input = .{ .model = "\x1b[31m模型測試e\u{301}模型測試\x1b[0m" };
    const w = try testWindow(a, 30, 20);
    try panel.render(a, w, pal, input);
    try testing.expectEqualStrings("  Model            模型測試e\u{301}", try rowText(a, w, 6));
    try testing.expectEqualStrings("                   模型測試", try rowText(a, w, 7));
    const stacked = try testWindow(a, 20, 30);
    try panel.render(a, stacked, pal, input);
    try testing.expectEqualStrings("  Model", try rowText(a, stacked, 10));
    try testing.expectEqualStrings("  模型測試e\u{301}模型測", try rowText(a, stacked, 11));
    for ([_]u16{ 1, 2, 3, 4, 8 }) |height| {
        const small = try testWindow(a, 20, height);
        panel.tab = .stats;
        try panel.render(a, small, pal, input);
        try testing.expectEqualStrings("  Stats", try rowText(a, small, 0));
    }
}

test "Config keeps the caret, controls and error inside short and split frames" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    panel.config.rows = &.{.{ .key = "worker_api_key_env", .value = "很長的變數名稱", .source = "project" }};
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    panel.config.notice = .invalid;
    for ([_]u16{ 1, 18, 60, 95, 96, 120, 60 }) |cols| {
        for ([_]u16{ 1, 2, 4, 6, 9, 20 }) |height| {
            const win = try testWindow(a, cols, height);
            try panel.render(a, win, theme.palette(.main), .{ .lang = .@"zh-TW" });
            if (cols < 60 or height < 4) continue;
            try testing.expect(has(try rowText(a, win, height - 2), "值無效"));
            try testing.expect(has(try rowText(a, win, height - 1), "Enter 暫存"));
        }
    }
}

test "Config shows the complete directory sync warning in stacked and split layouts" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    panel.config.rows = &.{.{ .key = "store", .value = "true", .source = "project" }};
    panel.config.notice = .saved_unsynced;
    for ([_]u16{ 60, 96, 120 }) |cols| {
        const win = try testWindow(a, cols, 20);
        try panel.render(a, win, theme.palette(.main), .{ .lang = .en });
        try testing.expect(has(try rowText(a, win, 18), "Saved; directory sync failed; durability unconfirmed"));
    }
}

test "Config separates all five headings and scrolls to the last setting and back" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    panel.config.rows = &.{
        .{ .group = .connection, .key = "store", .value = "true", .source = "user" },
        .{ .group = .model, .key = "context_window", .value = "0", .source = "default" },
        .{ .group = .retry, .key = "retry.initial_delay_ms", .value = "0", .source = "project" },
        .{ .group = .tools, .key = "background.auto_limit", .value = "0", .source = "default" },
        .{ .group = .appearance, .key = "tui", .value = "default", .source = "default" },
    };
    for ([_]u16{ 120, 60 }) |cols| {
        const win = try testWindow(a, cols, if (cols == 60) 20 else 40);
        const list = win.child(.{ .width = 50 });
        for ([_]u21{ v.Key.home, v.Key.end, v.Key.home }) |key| {
            _ = panel.key(.{ .codepoint = key }, false);
            try panel.render(a, win, theme.palette(.main), .{ .lang = .@"zh-TW" });
            try testing.expectEqualStrings("  寫入：使用者", try rowText(a, list, 2));
            try testing.expectEqualStrings("", try rowText(a, win, 3));
            if (cols == 60 and key == v.Key.end) {
                try testing.expectEqualStrings("", try rowText(a, list, 8));
                try testing.expectEqualStrings("  外觀", try rowText(a, list, 9));
                try testing.expect(mem.startsWith(u8, try rowText(a, list, 10), kit.glyph.select ++ " tui"));
                continue;
            }
            for ([_][]const u8{ "  連線", "  模型與上下文", "  重試", "  工具", "  外觀" }, 0..) |heading, i| {
                const y: u16 = @intCast(4 + 3 * i);
                if (cols == 60 and y > 10) break;
                try testing.expectEqualStrings("", try rowText(a, list, y - 1));
                try testing.expectEqualStrings(heading, try rowText(a, list, y));
            }
            if (cols == 120) try testing.expectEqualStrings("  retry.initial_delay_ms  0                   專案", try rowText(a, list, 11));
        }
    }
}

test "Config explains zero by key and shows exact archive units without changing input" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    panel.config.rows = &.{
        .{ .group = .model, .key = "context_window", .value = "0", .source = "default" },
        .{ .group = .model, .key = "context_budget", .value = "0", .source = "default" },
        .{ .group = .tools, .key = "background.max_tasks", .value = "0", .source = "default" },
        .{ .group = .tools, .key = "background.auto_limit", .value = "0", .source = "default" },
        .{ .group = .tools, .key = "background.archive_max", .value = "5368709120", .source = "user", .target = "5368709120", .original = "524288" },
        .{ .group = .tools, .key = "background.archive_total", .value = "21474836480", .source = "user", .target = "20 GiB", .original = "1048577" },
    };
    const win = try testWindow(a, 120, 40);
    const values = win.child(.{ .x_off = 26, .width = 13 });
    const Golden = struct { lang: m.Language, scope: []const u8, window: []const u8, budget: []const u8, unlimited: []const u8 };
    for ([_]Golden{
        .{ .lang = .en, .scope = "  Write to: User · Pending: 2", .window = "0 (unknown)", .budget = "0 (disabled)", .unlimited = "0 (unlimited)" },
        .{ .lang = .@"zh-TW", .scope = "  寫入：使用者 · 待儲存：2", .window = "0（未知）", .budget = "0（停用）", .unlimited = "0（不限）" },
        .{ .lang = .@"zh-CN", .scope = "  写入：用户 · 待保存：2", .window = "0（未知）", .budget = "0（禁用）", .unlimited = "0（不限）" },
    }) |gold| {
        try panel.render(a, win, theme.palette(.main), .{ .lang = gold.lang });
        try testing.expectEqualStrings(gold.scope, try rowText(a, win, 2));
        for ([_]u16{ 5, 6, 9, 10, 11, 12 }, [_][]const u8{ gold.window, gold.budget, gold.unlimited, gold.unlimited, "5 GiB", "20 GiB" }) |y, value| {
            try testing.expectEqualStrings(value, try rowText(a, values, y));
        }
    }
    panel.config.selected = 4;
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    try panel.render(a, win, theme.palette(.main), .{ .lang = .en });
    const details = win.child(.{ .x_off = 53 });
    try testing.expectEqualStrings("Before     512 KiB", try rowText(a, details, 5));
    try testing.expectEqualStrings("Target     5 GiB", try rowText(a, details, 6));
    try testing.expectEqualStrings("Effective  5 GiB", try rowText(a, details, 7));
    try testing.expectEqualStrings("5368709120", panel.config.input());
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    _ = panel.key(.{ .codepoint = v.Key.end }, false);
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    const narrow = try testWindow(a, 60, 20);
    try panel.render(a, narrow, theme.palette(.main), .{ .lang = .en });
    try testing.expectEqualStrings("  Before     1048577 B", try rowText(a, narrow, 11));
    try testing.expectEqualStrings("  Effective  20 GiB", try rowText(a, narrow, 13));
    try testing.expectEqualStrings("20 GiB", panel.config.input());
}

fn copied(a: A, osc: []const u8) ![]const u8 {
    const prefix = "\x1b]52;c;";
    try testing.expect(mem.startsWith(u8, osc, prefix) and mem.endsWith(u8, osc, "\x1b\\"));
    const encoded = osc[prefix.len .. osc.len - 2];
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(bytes, encoded);
    try testing.expect(std.unicode.utf8ValidateSlice(bytes) and !has(bytes, "\x1b") and !has(bytes, "\u{273b}"));
    return bytes;
}

const copy_key: v.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } };

test "settings overlay dispatches Ctrl+S to the selected Stats report but ignores paste" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: @import("../view.zig") = .{ .a = a, .io = testing.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var overlay: @import("overlays.zig").Overlay = .{ .settings = .{} };
    defer overlay.deinit(a);
    _ = try statsWindow(a, 60, &overlay.settings);

    _ = try overlay.key(&ui, copy_key, true);
    try testing.expectEqual(0, ui.pending.items.len);
    _ = try overlay.key(&ui, copy_key, false);
    try testing.expect(mem.startsWith(u8, try copied(a, ui.pending.items), "Overview · this machine · all time\n"));

    ui.pending.clearRetainingCapacity();
    _ = try overlay.key(&ui, .{ .codepoint = ']' }, false);
    _ = try overlay.key(&ui, .{ .codepoint = 'r' }, false);
    _ = try overlay.key(&ui, copy_key, false);
    try testing.expect(mem.startsWith(u8, try copied(a, ui.pending.items), "Models · this machine · 7d\n"));
}

test "Stats golden chart spans, margins, overlaps, ranking, exact copy and resize use one snapshot" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Cost order is deliberately different. All four models tie on tokens.
    for ([_][]const u8{ "模型模型模型模型模型模型模型", "c", "b", "a" }, 0..) |model, i| {
        try sessionLog(a, tmp.dir, try a.print("p/{d}", .{i}), model, &.{
            response(now - 70 * ms_per_day, 7, 0, 3, if (i == 0) 50 else null),
            response(now - 2 * ms_per_day, 1234567, 5, 2, 100),
            response(now, 1234567, 5, 2, 100),
        }, "");
    }
    const st = try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now);
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    u.stats.loaded(st);
    const reads = st.reads;
    var ui: @import("../view.zig") = .{ .a = a, .io = testing.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    const Keys = struct {
        panel: *Settings,
        view: *@import("../view.zig"),
        pub fn event(self: @This(), e: @import("../decoder.zig").Event) !void {
            if (e == .key) _ = try self.panel.keyWithView(self.view, e.key.k, e.key.pasted);
        }
    };
    var decoder: @import("../decoder.zig").Decoder = .{};
    u.cursor().top = 30;
    _ = u.key(.{ .codepoint = ']' }, false);
    try testing.expectEqual(0, u.cursor().top);
    var first_report: ?[]const u8 = null;
    for ([_]u16{ 26, 27, 29, 30, 40, 60, 120, 60, 30 }, [_]u16{ 0, 0, 0, 20, 30, 50, 52, 50, 20 }) |cols, span| {
        const w = try testWindow(a, cols, 70);
        try u.render(a, w, theme.palette(.main), .{});
        try testing.expectEqualStrings("  Overview · Models", try rowText(a, w, 2));
        const text = try screenText(a, w);
        try testing.expectEqual(span == 0, has(text, "too narrow"));
        for (0..w.height) |y| {
            const line = try rowText(a, w, @intCast(y));
            try testing.expect(line.len == 0 or mem.startsWith(u8, line, "  "));
            try testing.expect(theme.width(line) <= cols - 2);
        }
        ui.pending.clearRetainingCapacity();
        try decoder.feed(&Keys{ .panel = &u, .view = &ui }, "\x13");
        const plain = try copied(a, ui.pending.items);
        try testing.expect(has(plain, "2024-10-02\ta\t1234569\n2024-10-02\tb\t1234569\n2024-10-02\tc\t1234569"));
        try testing.expect(has(plain, "2024-10-03\ta\t0") and has(plain, "2024-10-04\tc\t1234569"));
        try testing.expectEqual(71, mem.count(u8, plain, "\ta\t"));
        try testing.expect(has(plain, "2024-07-26\ta\t10") and has(plain, "2024-07-27\tc\t0"));
        if (first_report) |first| try testing.expectEqualStrings(first, plain) else first_report = plain;
        try testing.expect(has(plain, "模型模型模型模型模型模型模型\t2469141\t10\t7"));
        if (span == 0) continue;
        const top = try rowStarting(a, w, "1.2M┼");
        try testing.expectEqual(span + 8, theme.width(top));
        const dates = try rowStarting(a, w, "09-");
        if (span == 20) try testing.expectEqualStrings("        09-15          10-04", dates);
        try testing.expect(mem.endsWith(u8, top, "─ ─"));
        try testing.expectEqual(6, mem.count(u8, text, "┤"));
        try testing.expectEqual(2, mem.count(u8, text, "┼"));
    }
    u.cursor().top = 25;
    _ = u.key(.{ .codepoint = 'r' }, false);
    try testing.expectEqual(0, u.cursor().top);
    const wide = try testWindow(a, 120, 40);
    try u.render(a, wide, theme.palette(.main), .{});
    try testing.expectEqualStrings("   1.2M┼─ ─", try rowStarting(a, wide, "1.2M┼"));
    for ([_]usize{ 7, 30 }, [_][]const u8{ "2024-09-28", "2024-09-05" }) |days, start| {
        ui.pending.clearRetainingCapacity();
        try decoder.feed(&Keys{ .panel = &u, .view = &ui }, "\x13");
        const plain = try copied(a, ui.pending.items);
        try testing.expectEqual(days, mem.count(u8, plain, "\ta\t"));
        try testing.expect(has(plain, start) and !has(plain, "2024-07-26"));
        _ = u.key(.{ .codepoint = 'r' }, false);
    }
    try testing.expectEqualDeep(reads, st.reads);
}

test "Stats Overview writes coverage, copy refusal and sanitized reports" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: @import("../view.zig") = .{ .a = a, .io = testing.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var u: Settings = .{ .tab = .stats };
    var st: rt.stats.Snapshot = .{ .arena = .init(a), .today = 20_000 };
    u.stats.state = .loading;
    _ = try u.keyWithView(&ui, copy_key, false);
    u.stats.loaded(null);
    _ = try u.keyWithView(&ui, copy_key, false);
    u.stats.loaded(&st);
    _ = try u.keyWithView(&ui, copy_key, false);
    const sum = st.ranges.getPtr(.all);
    sum.models = &.{.{ .model = "a\x1b[31m界", .totals = .{ .requests = 2 } }};
    sum.totals.requests = 2;
    _ = try u.keyWithView(&ui, copy_key, true);
    try testing.expectEqual(0, ui.pending.items.len);
    const w = try testWindow(a, 60, 20);
    for ([_]u64{ 0, 1, 2 }, [_][]const u8{ "", "cache writes unknown", "cache writes 0" }) |reports, expected| {
        sum.totals.write_reports = reports;
        try u.render(a, w, theme.palette(.main), .{});
        const text = try screenText(a, w);
        try testing.expectEqual(reports != 0, has(text, "cache writes"));
        try testing.expect(has(text, expected));
        ui.pending.clearRetainingCapacity();
        _ = try u.keyWithView(&ui, copy_key, false);
        const plain = try copied(a, ui.pending.items);
        try testing.expect(has(plain, "Overview") and has(plain, expected) and has(plain, "no price for a界"));
    }
    ui.pending.clearRetainingCapacity();
    _ = u.key(.{ .codepoint = ']' }, false);
    const big = try a.alloc(u8, 1024 * 1024);
    @memset(big, 'a');
    sum.models = &.{.{ .model = big, .totals = .{ .requests = 2 } }};
    _ = try u.keyWithView(&ui, copy_key, false);
    try testing.expectEqual(0, ui.pending.items.len);
    try testing.expectEqualStrings(@import("../i18n.zig").of(.en).settings.copy_large, u.stats.notice.?);
}

test "Stats copy notices take priority over the close hint from 26 columns" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    _ = try statsWindow(a, 60, &u);
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }) |lang| {
        const words = &@import("../i18n.zig").of(lang).settings;
        for (26..45) |cols| {
            const small = try testWindow(a, @intCast(cols), 20);
            for ([_][]const u8{ words.copy_sent, words.copy_large, words.loading, words.empty_range, words.stats_failed }) |notice| {
                u.stats.notice = notice;
                try u.render(a, small, theme.palette(.main), .{ .lang = lang });
                const footer = try rowText(a, small, 19);
                try testing.expect(has(footer, notice));
                const fits = theme.width(notice) + 2 + theme.width(words.close) <= cols - 4;
                try testing.expectEqual(fits, mem.endsWith(u8, footer, words.close));
            }
        }
    }
}

test "Stats plots two consecutive UTC days in two adjacent cells at every chart width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/one", "a", &.{ response(now - ms_per_day, 1999, 0, 0, 2), response(now, 1999, 0, 0, 2) }, "");
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    u.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    _ = u.key(.{ .codepoint = ']' }, false);
    for ([_]u16{ 30, 60, 120 }) |cols| {
        const w = try testWindow(a, cols, 40);
        try u.render(a, w, theme.palette(.main), .{});
        try testing.expectEqualStrings("   2.0k┼──", try rowStarting(a, w, "2.0k"));
        try testing.expectEqualStrings("      0┼──", try rowStarting(a, w, "0┼"));
    }
}

test "Stats connects steps, breaks at absent dates, gives crossings to the leading model and fits three rows" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "atlas", "nova-mini", "quartz" }, [_][5]u64{ .{ 0, 70, 70, 20, 70 }, @splat(30), @splat(10) }) |name, values| {
        var turns: [5]m.EventNode = undefined;
        for (&turns, values, [_]i64{ 5, 4, 3, 2, 0 }) |*turn, n, ago| turn.* = response(now - ago * ms_per_day, n, 0, 0, 1);
        try sessionLog(a, tmp.dir, try a.print("p/{s}", .{name}), name, &turns, "");
    }
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    u.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    _ = u.key(.{ .codepoint = ']' }, false);
    const pal = theme.palette(.main);
    const wide = try testWindow(a, 120, 40);
    try u.render(a, wide, pal, .{});
    for ([_][]const u8{
        "     70┼ ╭─╮ ─",
        "     60┤ │ │",
        "     50┤ │ │",
        "     40┤ │ │",
        "     30┤─│─│ ─",
        "     20┤ │ ╰",
        "     10┤─│── ─",
        "      0┼─╯────",
    }, 7..) |expected, y| try testing.expectEqualStrings(expected, try rowText(a, wide, @intCast(y)));
    try testing.expectEqual(pal.accent, wide.readCell(9, 11).?.style.fg);
    try testing.expectEqual(pal.warning, wide.readCell(8, 11).?.style.fg);
    try testing.expectEqual(pal.text, wide.readCell(8, 13).?.style.fg);
    try testing.expectEqual(pal.accent, wide.readCell(8, 14).?.style.fg);
    try testing.expectEqual(pal.border, wide.readCell(12, 14).?.style.fg);
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }) |lang| {
        const small = try testWindow(a, 60, 20);
        try u.render(a, small, pal, .{ .lang = lang });
        try testing.expect(has(try rowText(a, small, 13), "09-29"));
        try testing.expectEqualStrings("", try rowText(a, small, 14));
        for ([_][]const u8{ "atlas", "nova-mini", "quartz" }, 16..) |name, y| try testing.expect(has(try rowText(a, small, @intCast(y)), name));
    }
}

test "Stats Overview compacts counts and localizes the two largest duration units without rounding the copy" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/one", "atlas", &.{
        response(now - 80 * ms_per_day - 3 * std.time.ms_per_hour - 1234, 3_462_672, 865_644, 692_467, 1),
        response(now, 0, 0, 0, 0),
    }, "");
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    u.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    const w = try testWindow(a, 60, 20);
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "80d 3h", "80 天 3 小時", "80 天 3 小时" }) |lang, duration| {
        try u.render(a, w, theme.palette(.main), .{ .lang = lang });
        const text = try screenText(a, w);
        const label = @import("../i18n.zig").of(lang).settings.longest_session;
        try testing.expect(mem.endsWith(u8, try rowStarting(a, w, label), duration));
        for ([_][]const u8{ "4.2M", "3.5M", "865.6k", "692.5k" }) |expected| try testing.expect(has(text, expected));
    }
    var ui: @import("../view.zig") = .{ .a = a, .io = testing.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    _ = try u.keyWithView(&ui, copy_key, false);
    const plain = try copied(a, ui.pending.items);
    try testing.expect(has(plain, "tokens 4155139") and has(plain, "in 3462672"));
    try testing.expect(has(plain, "80d 3h 1s 234ms"));
}

test "Stats heatmap fits November between wide month labels in both Chinese locales" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var u: Settings = .{ .tab = .stats };
    defer u.deinit();
    _ = try statsWindow(a, 120, &u);
    u.stats.state.ready.today = 20808; // 2026-12-21
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "佔比", "占比" }) |lang, share| {
        for ([_]u16{ 64, 120 }) |cols| {
            const w = try testWindow(a, cols, 40);
            try u.render(a, w, theme.palette(.main), .{ .lang = lang });
            const months = try rowText(a, w, 6);
            try testing.expect(has(months, "10月 11月 12月"));
            try testing.expect(theme.width(months) <= cols - 2);
            _ = u.key(.{ .codepoint = ']' }, false);
            try u.render(a, w, theme.palette(.main), .{ .lang = lang });
            try testing.expect(has(try screenText(a, w), share));
            _ = u.key(.{ .codepoint = '[' }, false);
        }
    }
}

test "Models copy includes a lone active day and refuses oversized daily rows without sending a prefix" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/one", "atlas", &.{ response(now - 100_000 * ms_per_day, 1, 0, 0, 1), response(now - ms_per_day, 4, 0, 5, 1) }, "");
    var panel: Settings = .{ .tab = .stats };
    defer panel.deinit();
    panel.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    var ui: @import("../view.zig") = .{ .a = a, .io = testing.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    _ = panel.key(.{ .codepoint = ']' }, false);
    _ = try panel.keyWithView(&ui, copy_key, false);
    try testing.expectEqual(0, ui.pending.items.len);
    try testing.expectEqualStrings(@import("../i18n.zig").of(.en).settings.copy_large, panel.stats.notice.?);
    _ = panel.key(.{ .codepoint = 'r' }, false);
    _ = try panel.keyWithView(&ui, copy_key, false);
    const plain = try copied(a, ui.pending.items);
    try testing.expectEqual(7, mem.count(u8, plain, "\tatlas\t"));
    try testing.expect(has(plain, "2024-10-03\tatlas\t9\n2024-10-04\tatlas\t0"));
}

test "masked collection rows survive narrow and short resizes without painting secrets" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    defer panel.deinit();
    panel.config.rows = &.{.{ .key = "mcp_servers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "demo", .command = "/很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑很長的路徑", .bindings = "KEY=MCP_KEY", .args = true }} }};
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    _ = panel.key(.{ .codepoint = 'e' }, false);
    for (0..3) |_| _ = panel.key(.{ .codepoint = v.Key.down }, false);
    _ = panel.key(.{ .codepoint = '[', .text = "[\"secret\"]" }, true);
    for ([_]u16{ 120, 60, 1, 19, 95, 96, 60, 120 }) |cols| {
        for ([_]u16{ 1, 3, 7, 9, 20 }) |height| {
            const win = try testWindow(a, cols, height);
            try panel.render(a, win, theme.palette(.main), .{ .lang = .@"zh-CN" });
            var masked = false;
            for (0..height) |y| {
                const line = try rowText(a, win, @intCast(y));
                try testing.expect(!has(line, "secret"));
                if (has(line, "*****")) masked = true;
                if (cols >= 60) try testing.expect(theme.width(line) <= cols - 2);
            }
            if (cols >= 60 and height == 20) try testing.expect(masked);
        }
    }
}

test "MCP hints show binding separation and literal arguments in every locale" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    defer panel.deinit();
    panel.config.rows = &.{.{ .key = "mcp_servers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "demo", .command = "/opt/demo", .args = true }} }};
    _ = panel.key(.{ .codepoint = v.Key.enter }, false);
    _ = panel.key(.{ .codepoint = 'e' }, false);
    for (std.enums.values(m.Language)) |lang| {
        const win = try testWindow(a, 60, 20);
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        try testing.expect(has(try rowText(a, win, 13), "A=MCP_A B=MCP_B"));
        if (lang == .en) try testing.expect(has(try rowText(a, win, 15), "Blank keeps current value"));
        try testing.expect(has(try rowText(a, win, 15), "[\"--port\",\"8080\"]"));
    }
}

test "collection previews in the split list use effective counts instead of clipped JSON" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    defer panel.deinit();
    var rows = [_]@import("config.zig").Row{.{ .key = "extra_headers", .value = "{\"X-Foo\":\"<hidden>\",\"X-Two\":\"<hidden>\"}", .source = "env", .collection = true }};
    panel.config.rows = &rows;
    for ([_]m.Language{ .en, .@"zh-TW", .@"zh-CN" }, [_][]const u8{ "2 items", "2 項", "2 项" }) |lang, expected| {
        const win = try testWindow(a, 120, 40);
        rows[0].effective_count = 2;
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        const line = try rowText(a, win, 5);
        try testing.expect(has(line[0..48], expected) and !has(line[0..48], "{"));
    }
    const win = try testWindow(a, 60, 20);
    rows[0].effective_count = 1;
    try panel.render(a, win, theme.palette(.main), .{ .lang = .en });
    try testing.expect(has(try rowText(a, win, 5), "1 item "));
    rows[0].effective_count = 0;
    try panel.render(a, win, theme.palette(.main), .{ .lang = .en });
    try testing.expect(has(try rowText(a, win, 5), "0 items"));
}

test "collection forms separate fields when tall and keep every field when compact" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "mcp_servers", "extra_headers" }, [_]usize{ 4, 2 }) |key, count| {
        var panel: Settings = .{ .tab = .config };
        defer panel.deinit();
        panel.config.rows = &.{.{ .key = key, .value = "{}", .source = "user", .collection = true }};
        _ = panel.key(.{ .codepoint = v.Key.enter }, false);
        _ = panel.key(.{ .codepoint = 'a' }, false);
        for (0..count) |_| {
            _ = panel.key(.{ .codepoint = 'x' }, false);
            _ = panel.key(.{ .codepoint = v.Key.down }, false);
        }
        for ([_]u16{ 40, @intCast(7 + 2 * count), 40 }, [_]u16{ 3, 2, 3 }) |height, stride| {
            const win = try testWindow(a, 120, height);
            try panel.render(a, win, theme.palette(.main), .{ .lang = .@"zh-TW" });
            for (0..count) |i| {
                const y: u16 = 5 + @as(u16, @intCast(i)) * stride;
                const label = try rowText(a, win, y);
                try testing.expect(theme.width(label) > 53);
                if (i != 0 and stride == 3) try testing.expect(theme.width(try rowText(a, win, y - 1)) <= 53);
                try testing.expect(mem.endsWith(u8, try rowText(a, win, y + 1), if (i == count - 1) "*****" else "x"));
            }
        }
    }
}

test "connection cells keep both margins, mask replacements and wrap the reviewed proxy on resize" {
    const Config = @import("config.zig");
    const Net = Config.Connection;
    const token = "TokenForMaskedField";
    const base = "http://gateway.invalid/" ++ "proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/proxy/" ++ "end-of-path";
    for (std.enums.values(@import("../i18n.zig").Language)) |lang| {
        var panel: Settings = .{ .tab = .config };
        defer panel.deinit();
        const c = &panel.config;
        c.rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }};
        c.net.state = .{ .url = base, .base = base, .destination = base ++ "/responses", .variable = "TEST_VARIABLE", .headers = "X-Proxy", .remote = true };
        Net.open(c);
        c.net.op = .save;
        c.focus = 4;
        try testing.expect(c.hidden.line.insert(token));
        for ([_]u16{ 60, 120, 60 }) |cols| {
            var ar = std.heap.ArenaAllocator.init(testing.allocator);
            defer ar.deinit();
            const a = ar.allocator();
            for ([_]u16{ 1, 4, 7, 20, 40 }) |height| {
                const win = try testWindow(a, cols, height);
                c.mode = .connect;
                try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
                const shown = try screenText(a, win);
                try testing.expect(!has(shown, token) and !has(shown, "******"));
                if (height >= 20) {
                    try testing.expect(has(shown, "*****"));
                    for (4..height - 2) |y| {
                        const line = try rowText(a, win, @intCast(y));
                        try testing.expect(line.len == 0 or mem.startsWith(u8, line, "  "));
                        try testing.expect(theme.width(line) <= cols - 2);
                    }
                }
                c.mode = .http;
                c.net.scroll = .{};
                try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
                if (height < 10) try testing.expect(!c.net.visible);
                if (height >= 20) {
                    _ = panel.key(.{ .codepoint = v.Key.end }, false);
                    try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
                    try testing.expect(c.net.visible);
                    try testing.expect(has(try screenText(a, win), "end-of-path"));
                }
            }
        }
        Net.edit(c, true);
        c.net.fields.getPtr(.id).set("很長的模型名稱很長的模型名稱很長的模型名稱很長的模型名稱很長的模型名稱");
        c.net.fields.getPtr(.input).set("0.000000001");
        for ([_]u16{ 60, 120, 60 }) |cols| {
            var ar = std.heap.ArenaAllocator.init(testing.allocator);
            defer ar.deinit();
            const a = ar.allocator();
            const win = try testWindow(a, cols, 20);
            try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
            const screen = try screenText(a, win);
            try testing.expect(has(screen, "0.000000001") and !has(screen, token));
        }
    }
}

test "Restart now during a turn explains the wait and keeps the selection until idle" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var panel: Settings = .{ .tab = .config };
    defer panel.deinit();
    const c = &panel.config;
    c.rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }};
    c.mode = .restart;
    c.busy = true;
    const win = try testWindow(a, 60, 20);
    _ = c.key(.{ .codepoint = v.Key.down }, false);
    try panel.render(a, win, theme.palette(.main), .{});
    try testing.expect(has(try screenText(a, win), "You can restart when the turn ends."));
    const enter = v.Key{ .codepoint = v.Key.enter };
    try testing.expectEqual(.none, c.key(enter, false));
    try testing.expect(c.mode == .restart and c.net.restart);
    c.busy = false;
    try panel.render(a, win, theme.palette(.main), .{});
    try testing.expect(!has(try screenText(a, win), "when the turn ends"));
    try testing.expectEqual(.restart, c.key(enter, false));
}

test "Config translates sources, empty keys and saved providers in list, detail and review" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]m.Language{ .@"zh-TW", .@"zh-CN" }) |lang| {
        const tw = lang == .@"zh-TW";
        var panel: Settings = .{ .tab = .config };
        defer panel.deinit();
        const c = &panel.config;
        c.rows = &.{
            .{ .key = "api_key", .value = "none", .source = "" },
            .{ .key = "model", .value = "atlas", .source = "user" },
            .{ .key = "tui", .value = "default", .source = "default" },
        };
        const win = try testWindow(a, 120, 40);
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        const list = try screenText(a, win);
        try testing.expect(has(list, if (tw) "使用者" else "用户"));
        try testing.expect(has(list, if (tw) "預設" else "默认"));
        try testing.expect(has(list, if (tw) "無" else "无"));
        for ([_][]const u8{ "default", "user", "none" }) |word| try testing.expect(!has(list, word));
        c.net.state.source_kind = .saved;
        for ([_]@import("config.zig").Mode{ .list, .summary, .http }) |mode| {
            c.mode = mode;
            try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
            try testing.expect(has(try screenText(a, win), if (tw) "已儲存（Responses）" else "已保存（Responses）"));
        }
    }
}

test "Config choice rows show whole options and cycling hints above a labeled price group" {
    const i18n = @import("../i18n.zig");
    const Net = @import("config.zig").Connection;
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| {
        var ar = std.heap.ArenaAllocator.init(testing.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const win = try testWindow(a, cols, if (cols == 60) 20 else 40);
        const w = &i18n.of(lang).config;
        var panel: Settings = .{ .tab = .config };
        defer panel.deinit();
        const c = &panel.config;
        c.rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }};
        Net.open(c);
        _ = c.key(.{ .codepoint = '[' }, false);
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        const row = try rowText(a, win, 4);
        try testing.expect(has(row, "Claude Messages") and !has(row, kit.glyph.ellipsis));
        try testing.expect(has(row, if (cols == 60) "5/5" else "DeepSeek"));
        const x = theme.width(row[0..mem.find(u8, row, "Claude Messages").?]);
        try testing.expectEqual(theme.palette(.main).focus, win.readCell(x, 4).?.style.fg);
        try testing.expect(has(try screenText(a, win), w.cycle));
        c.focus = 3;
        c.net.state.saved.insert(.messages);
        _ = c.key(.{ .codepoint = ']' }, false);
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        const ops = try rowText(a, win, 9);
        try testing.expect(has(ops, w.operations[1]) and !has(ops, kit.glyph.ellipsis));
        try testing.expect(has(ops, "2/4") or (has(ops, w.operations[3]) and has(ops, w.operations[4])));
        try testing.expect(has(try screenText(a, win), w.cycle));
        Net.edit(c, true);
        c.net.fields.getPtr(.efforts).set("low,high");
        c.focus = 3;
        _ = c.key(.{ .codepoint = '[' }, false);
        try testing.expectEqualStrings("high", c.net.fields.getPtrConst(.default_effort).text());
        try panel.render(a, win, theme.palette(.main), .{ .lang = lang });
        const screen = try screenText(a, win);
        try testing.expect(has(screen, "low · high") and has(screen, w.cycle));
        try testing.expect(mem.find(u8, screen, w.price_units).? < mem.find(u8, screen, w.model_fields[6]).?);
        try testing.expect(!has(try rowText(a, win, win.height - 2), w.price_units));
    };
}

test "settings clicks: localized Stats range, copy and close fit as whole hints" {
    const Hit = @import("../hit.zig");
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try sessionLog(a, tmp.dir, "p/0", "模型", &.{response(now, 4, 0, 2, 1)}, "");
    var s: Settings = .{ .tab = .stats };
    defer s.deinit();
    s.stats.loaded(try rt.stats.load(testing.allocator, testing.io, tmp.dir, null, now));
    var h: Hit = .{};
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |width| {
        const w = try testWindow(a, width, 20);
        const words = &@import("../i18n.zig").of(lang).settings;
        const map = h.begin(w, 1);
        try s.render(a, w, theme.palette(.main), .{ .lang = lang, .hits = map });
        const footer = try rowText(a, w, 19);
        for ([_][]const u8{ words.range, words.stats_copy, words.close }, [_]u21{ 'r', 's', v.Key.escape }) |label, cp| {
            const i = mem.find(u8, footer, label) orelse return error.MissingHint;
            const x = theme.width(footer[0..i]);
            const e = map.at(.{ .kind = .press, .button = .left, .row = 19, .col = x + theme.width(label) - 1 }) orelse return error.MissingTarget;
            try testing.expect(s.valid(e) and e.cp == cp and e.ctrl == (cp == 's'));
            try testing.expectEqual(x, e.left);
            try testing.expectEqual(x + theme.width(label), e.right);
        }
    };
}
