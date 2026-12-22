const std = @import("std");
const t = std.testing;
const Io = std.Io;
const m = @import("hanu_model");
const S = @import("session.zig");
const stats = S.stats;
const day = 86_400_000;
const now = 100 * day + day / 2;
const cache_name = "usage-stats-v1.json";
const journal = "session.jsonl";

const Fixture = struct {
    tmp: t.TmpDir,
    root: Io.Dir,
    cache: Io.Dir,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.createDirPathOpen(t.io, "sessions", .{ .open_options = .{ .iterate = true } });
        errdefer root.close(t.io);
        try tmp.dir.createDir(t.io, "cache", .fromMode(0o700));
        return .{ .tmp = tmp, .root = root, .cache = try tmp.dir.openDir(t.io, "cache", .{ .iterate = true }), .arena = .init(t.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.root.close(t.io);
        f.cache.close(t.io);
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, path: []const u8, nodes: []const m.EventNode, tail: []const u8) !u64 {
        const a = f.arena.allocator();
        const dir = try f.root.createDirPathOpen(t.io, path, .{});
        defer dir.close(t.io);
        var out: std.ArrayList(u8) = .empty;
        for (nodes) |node| try f.batch(&out, node);
        try out.appendSlice(a, tail);
        try dir.writeFile(t.io, .{ .sub_path = journal, .data = out.items });
        return out.items.len;
    }

    fn fork(f: *Fixture, path: []const u8, parent: []const u8, nodes: []const m.EventNode) !u64 {
        const bytes = try f.write(path, nodes, "");
        const tip = nodes[nodes.len - 1].id;
        const meta: S.Meta = .{ .fork = .{ .session = parent }, .head = tip, .branch = "main", .branches = &.{}, .epoch = .initial, .context_hash = m.BlobHash.of(""), .intents = &.{}, .record_tip = tip };
        const a = f.arena.allocator();
        try S.fs.atomic(t.io, f.root, try a.print("{s}/meta.json", .{path}), try std.json.Stringify.valueAlloc(a, meta, .{}));
        return bytes;
    }

    fn batch(f: *Fixture, out: *std.ArrayList(u8), node: m.EventNode) !void {
        const a = f.arena.allocator();
        const bytes = try std.json.Stringify.valueAlloc(a, &[_]m.EventNode{node}, .{});
        try out.print(a, "{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ &m.BlobHash.of(bytes).hex(), bytes });
    }

    fn load(f: *Fixture, at: i64) !*stats.Snapshot {
        return stats.load(t.allocator, t.io, f.root, f.cache, at);
    }

    fn compare(f: *Fixture, at: i64, opens: usize, bytes: u64, count: u64) !void {
        const cold = try stats.load(t.allocator, t.io, f.root, null, at);
        defer cold.destroy();
        const st = try f.load(at);
        defer st.destroy();
        try t.expectEqual(count, st.summary(.all).totals.requests);
        try t.expectEqual(opens, st.reads.opens);
        try t.expectEqual(bytes, st.reads.bytes);
        try t.expectEqual(cold.unreadable, st.unreadable);
        for (std.enums.values(stats.Range)) |r| try t.expectEqualDeep(cold.summary(r).*, st.summary(r).*);
    }

    fn cached(f: *Fixture) ![]const u8 {
        return (try S.fs.bounded(f.arena.allocator(), t.io, f.cache, cache_name, 16 * 1024 * 1024)).bytes;
    }
};

const root_node: m.EventNode = .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .base_env_hash = .{ .digest = @splat(0) }, .model = "launch", .prompt_hash = .{ .digest = @splat(0) } } } };

fn turn(id: u64, ts: i64, model: []const u8, input: u64) m.EventNode {
    return .{ .id = @fromBackingInt(id), .parent_id = .root, .ts_ms = ts, .kind = .{ .model_turn = .{ .model = model, .assistant_text = "private answer", .usage = .{ .input = input } } } };
}

test "stats: a clean zero-byte journal has not started" {
    var f = try Fixture.init();
    defer f.deinit();
    try t.expectEqual(0, try f.write("p/new", &.{}, ""));
    for ([_]?Io.Dir{ null, f.cache }) |cache| {
        const st = try stats.load(t.allocator, t.io, f.root, cache, now);
        defer st.destroy();
        try t.expectEqual(0, st.unreadable);
        try t.expectEqual(0, st.summary(.all).sessions);
    }
    // No root yet is not enough: malformed metadata and nonempty logs still count.
    try S.fs.atomic(t.io, f.root, "p/new/meta.json", "{");
    _ = try f.write("p/partial", &.{}, "{torn");
    const broken = try f.load(now);
    defer broken.destroy();
    try t.expectEqual(2, broken.unreadable);
    try f.root.deleteFile(t.io, "p/new/meta.json");
    const n = try f.write("p/new", &.{ root_node, turn(1, now, "m", 1) }, "");
    try f.compare(now, 2, n + "{torn".len, 1);
}

fn expectTruncatedPublication(forked: bool) !void {
    var f = try Fixture.init();
    defer f.deinit();
    const src = try f.root.createDirPathOpen(t.io, "p/source", .{});
    defer src.close(t.io);
    var session = try S.create(t.allocator, t.io, src, .{}, root_node.kind.session_init, .agent);
    session.close();
    const dir = if (forked) try f.root.createDirPathOpen(t.io, "p/child", .{}) else src;
    defer if (forked) dir.close(t.io);
    if (forked) {
        var failure: S.ForkFailure = .{};
        try S.fork(t.allocator, t.io, src, "source", dir, &failure);
    }
    try S.verify(t.allocator, t.io, dir);
    const initial = try f.load(now);
    defer initial.destroy();
    try t.expectEqual(0, initial.unreadable);
    try dir.writeFile(t.io, .{ .sub_path = journal, .data = "" });
    try t.expectError(error.MissingSessionInit, S.verify(t.allocator, t.io, dir));
    for ([_]?Io.Dir{ f.cache, null }) |cache| {
        const st = try stats.load(t.allocator, t.io, f.root, cache, now);
        defer st.destroy();
        try t.expectEqual(1, st.unreadable);
    }
}

test "stats: zero-byte journal after publication is unreadable" {
    try expectTruncatedPublication(false);
}

test "stats: zero-byte journal after fork publication is unreadable" {
    try expectTruncatedPublication(true);
}

test "stats: publication racing zero-byte EOF distinguishes a new root from truncation" {
    const Publish = struct {
        threaded: Io.Threaded,
        dir: Io.Dir,
        root: []const u8,

        fn read(ctx: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
            const n = try file.readPositional(t.io, data, offset);
            if (n != 0) return n;
            const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx));
            const self: *@This() = @fieldParentPtr("threaded", threaded);
            if (self.root.len != 0) self.dir.writeFile(t.io, .{ .sub_path = journal, .data = self.root }) catch return error.InputOutput;
            self.dir.rename("pending", self.dir, "meta.json", t.io) catch return error.InputOutput;
            return 0;
        }
    };
    for ([_]bool{ false, true }) |truncated| {
        var f = try Fixture.init();
        defer f.deinit();
        const dir = try f.root.createDirPathOpen(t.io, "p/new", .{});
        defer dir.close(t.io);
        var session = try S.create(t.allocator, t.io, dir, .{}, root_node.kind.session_init, .agent);
        session.close();
        const root = try dir.readFileAlloc(t.io, journal, f.arena.allocator(), .unlimited);
        try dir.rename("meta.json", dir, "pending", t.io);
        try dir.writeFile(t.io, .{ .sub_path = journal, .data = "" });
        var race: Publish = .{ .threaded = .init(t.allocator, .{}), .dir = dir, .root = if (truncated) "" else root };
        defer race.threaded.deinit();
        var io = race.threaded.io();
        var ops = io.vtable.*;
        ops.fileReadPositional = Publish.read;
        io.vtable = &ops;
        const st = try stats.load(t.allocator, io, f.root, null, now);
        defer st.destroy();
        try t.expectEqual(@as(usize, @intFromBool(truncated)), st.unreadable);
        if (truncated) try t.expectError(error.MissingSessionInit, S.verify(t.allocator, t.io, dir)) else try S.verify(t.allocator, t.io, dir);
    }
}

test "stats: verified branches, duplicate IDs, unknown price and model, torn tail and bad sessions" {
    var f = try Fixture.init();
    defer f.deinit();
    var paid = turn(1, now, "m", 5);
    paid.kind.model_turn.usage = .{ .input = 5, .cached = 3, .output = 2, .cost_microusd = 4, .cost_estimated = true };
    var partial = turn(3, now, "skip", 40);
    partial.kind.model_turn.status = .incomplete;
    var stopped = turn(4, now, "skip", 0);
    stopped.kind.model_turn.status = .interrupted;
    const bytes = try f.write("a/id", &.{ root_node, paid, turn(2, now, "", 50), partial, stopped }, "{torn");
    const other = try f.write("b/id", &.{ root_node, turn(1, now, "m", 1) }, "");
    const bad = try f.write("a/bad", &.{ root_node, paid }, "bad\n");
    const unrooted = try f.write("a/none", &.{paid}, "");
    _ = try f.write("a/invalid.id", &.{ root_node, paid }, "");
    try f.root.createDirPath(t.io, "a/empty");
    try f.root.symLink(t.io, "id", "a/link", .{ .is_directory = true });
    try f.root.symLink(t.io, "a", "link", .{ .is_directory = true });
    try f.compare(now, 4, bytes + other + bad + unrooted, 3);
    try f.compare(now, 2, bad + unrooted, 3);
    const st = try f.load(now);
    defer st.destroy();
    const all = st.summary(.all);
    try t.expectEqual(2, st.unreadable);
    try t.expectEqual(2, all.sessions);
    try t.expectEqual(2, all.models.len);
    try t.expectEqualStrings("m", all.models[0].model);
    try t.expectEqualStrings("", all.models[1].model);
    try t.expectEqual(58, all.totals.tokens());
    try t.expectEqual(3, all.totals.cached);
    try t.expectEqual(1, all.totals.priced);
    try t.expectEqual(4, all.totals.cost_microusd);
    try t.expect(all.totals.estimated and !all.totals.hasWrites());
    try t.expect(std.mem.find(u8, try f.cached(), "private answer") == null);
}

test "stats: UTC ranges, midnight, gaps, zero tokens, longest span and ties" {
    var f = try Fixture.init();
    defer f.deinit();
    const nodes = [_]m.EventNode{ root_node, turn(1, 71 * day - 1, "a", 1), turn(2, 71 * day, "a", 0), turn(3, 94 * day - 1, "a", 0), turn(4, 94 * day, "a", 5), turn(5, 98 * day, "b", 0), turn(6, 99 * day, "a", 5) };
    for ([_][]const u8{ "b/a", "a/z", "a/b" }) |path| _ = try f.write(path, &nodes, "");
    _ = try f.write("a/single", &.{ root_node, turn(1, -1, "unknown", 0) }, "");
    const st = try f.load(now);
    defer st.destroy();
    const week = st.summary(.week);
    try t.expectEqual(3, week.sessions);
    try t.expectEqual(9, week.totals.requests);
    try t.expectEqual(15, st.summary(.month).totals.requests);
    try t.expectEqual(-1, st.summary(.all).days[0].day);
    try t.expectEqual(2, week.current_streak);
    try t.expectEqual(2, week.longest_streak);
    try t.expectEqual(94, week.most_active_day.?);
    try t.expectEqual(15, week.days[0].totals.tokens());
    try t.expectEqualStrings("a", week.longest_session.?.project);
    try t.expectEqualStrings("b", week.longest_session.?.id);
    try t.expectEqual(5 * day, week.longest_session.?.duration_ms);
    for ([_]i64{ now, 101 * day, 140 * day }) |at| try f.compare(at, 0, 0, 19);
    const next = try f.load(101 * day);
    defer next.destroy();
    try t.expectEqual(6, next.summary(.week).totals.requests);
    try t.expectEqual(12, next.summary(.month).totals.requests);
    try t.expectEqual(0, next.summary(.week).current_streak);
    const later = try f.load(140 * day);
    defer later.destroy();
    const empty = later.summary(.month);
    try t.expect(empty.most_active_day == null and empty.longest_session == null);
    try t.expectEqual(0, empty.longest_streak);
}

test "stats: cold and warm after append, fork, deletion, replacement and truncation" {
    var f = try Fixture.init();
    defer f.deinit();
    const nodes = [_]m.EventNode{ root_node, turn(1, now, "m", 1), turn(2, now, "m", 2) };
    const first = try f.write("p/id", nodes[0..2], "");
    try f.compare(now, 1, first, 1);
    try f.compare(now, 0, 0, 1);
    try f.compare(now, 0, 0, 1);
    const path = "p/id/" ++ journal;
    const original = try f.root.openFile(t.io, path, .{ .mode = .read_write });
    defer original.close(t.io);
    var append: std.ArrayList(u8) = .empty;
    try f.batch(&append, nodes[2]);
    const before = try original.stat(t.io);
    try original.writePositionalAll(t.io, append.items, first);
    // Hold mtime constant to isolate changes in size, then change only mtime.
    try original.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = before.mtime } });
    const full = first + append.items.len;
    try f.compare(now, 1, full, 2);
    try original.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    try f.compare(now, 1, full, 2);
    const child = try f.fork("p/fork", "id", &.{ root_node, nodes[1], nodes[2], turn(3, now, "m", 3) });
    try f.compare(now, 1, child, 3);
    try f.compare(now, 0, 0, 3);
    try f.root.deleteTree(t.io, "p/fork");
    try f.compare(now, 0, 0, 2);
    try t.expect(std.mem.find(u8, try f.cached(), "fork") == null);
    const old = try f.root.statFile(t.io, path, .{});
    _ = try f.write("p/tmp", &.{ root_node, turn(1, now, "z", 8), nodes[2] }, "");
    const file = try f.root.openFile(t.io, "p/tmp/" ++ journal, .{ .mode = .read_write });
    defer file.close(t.io);
    try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = old.mtime } });
    try f.root.rename("p/tmp/" ++ journal, f.root, path, t.io);
    try f.compare(now, 1, full, 2);
    try file.setLength(t.io, first);
    try f.compare(now, 1, first, 1);
    try f.compare(now, 0, 0, 1);
}

test "stats: fork of a fork counts each priced response once even after deletion" {
    var f = try Fixture.init();
    defer f.deinit();
    var paid = turn(1, now - day, "m", 7);
    paid.kind.model_turn.usage.cost_microusd = 12;
    const nodes = [_]m.EventNode{ root_node, paid, turn(2, now, "m", 4), turn(3, now + 1, "m", 1) };
    _ = try f.fork("p/a", "b", &nodes);
    _ = try f.fork("p/b", "c", nodes[0..3]);
    _ = try f.write("p/c", nodes[0..2], "");
    for ([_][]const u8{ "p/b", "p/c", "p/a" }, 0..) |path, i| {
        const st = try f.load(now);
        defer st.destroy();
        const all = st.summary(.all);
        try t.expectEqual(12, all.totals.cost_microusd);
        try t.expectEqual(12, all.totals.tokens());
        try t.expectEqual(3 - i, all.sessions);
        try t.expectEqual(([_]u64{ 0, 1, day + 1 })[i], all.longest_session.?.duration_ms);
        try f.compare(now, 0, 0, 3);
        try f.root.deleteTree(t.io, path);
    }
}

test "stats: resume both sides of a fork with overlapping node IDs" {
    var f = try Fixture.init();
    defer f.deinit();
    const common = turn(1, now, "m", 1);
    _ = try f.write("p/source", &.{ root_node, common }, "");
    _ = try f.fork("p/child", "source", &.{ root_node, common });
    const initial = try f.load(now);
    defer initial.destroy();
    try t.expectEqual(1, initial.summary(.all).sessions);
    const parent = try f.write("p/source", &.{ root_node, common, turn(2, now, "m", 2) }, "");
    try f.compare(now, 1, parent, 2);
    const child = try f.fork("p/child", "source", &.{ root_node, common, turn(2, now, "m", 4) });
    try f.compare(now, 1, child, 3);
    try f.compare(now, 0, 0, 3);
    const st = try f.load(now);
    defer st.destroy();
    try t.expectEqual(7, st.summary(.week).totals.tokens());
}

test "stats: identical batches after fork divergence remain separate" {
    var f = try Fixture.init();
    defer f.deinit();
    const common = turn(1, now, "m", 1);
    const same = turn(3, now, "m", 8);
    const child = try f.fork("p/child", "source", &.{ root_node, common, turn(2, now, "m", 2), same });
    try f.compare(now, 1, child, 3);
    // A previously missing parent now owns the prefix again.
    const source = try f.write("p/source", &.{ root_node, common, turn(2, now, "m", 4), same }, "");
    try f.compare(now, 2, source + child, 5);
    try f.compare(now, 0, 0, 5);
}

test "stats: publication changes without journal writes" {
    var f = try Fixture.init();
    defer f.deinit();
    const bytes = try f.write("p/id", &.{ root_node, turn(1, now, "yes", 1), turn(2, now, "hole", 2), turn(3, now, "later", 4) }, "");
    var meta: S.Meta = .{ .head = .root, .branch = "main", .branches = &.{}, .epoch = .initial, .context_hash = m.BlobHash.of(""), .intents = &.{}, .record_tip = @fromBackingInt(2), .unpublished = &.{@fromBackingInt(2)} };
    for (1..3) |n| {
        try S.fs.atomic(t.io, f.root, "p/id/meta.json", try std.json.Stringify.valueAlloc(f.arena.allocator(), meta, .{}));
        try f.compare(now, 1, bytes, n);
        try f.compare(now, 0, 0, n);
        meta.record_tip = @fromBackingInt(3);
    }
    try S.fs.atomic(t.io, f.root, "p/id/meta.json", "{");
    const broken = try f.load(now);
    defer broken.destroy();
    try t.expectEqual(1, broken.unreadable);
    try t.expectEqual(0, broken.summary(.all).totals.requests);
}

test "stats: invalid version, corrupt or oversize cache and different root rebuild" {
    var f = try Fixture.init();
    defer f.deinit();
    const bytes = try f.write("p/id", &.{ root_node, turn(1, now, "m", 1) }, "");
    try f.compare(now, 1, bytes, 1);
    const data = try f.arena.allocator().dupe(u8, try f.cached());
    const field = "\"version\":2";
    data[(std.mem.find(u8, data, field) orelse return error.NoVersion) + field.len - 1] = '9';
    // Isolate the version check from the checksum check.
    const checksum = ",\"sha256\":\"";
    const end = std.mem.find(u8, data, checksum) orelse return error.NoChecksum;
    @memcpy(data[end + checksum.len ..][0..64], &m.BlobHash.of(data[0..end]).hex());
    const damaged = try f.arena.allocator().dupe(u8, try f.cached());
    const input = "\"input\":1";
    damaged[(std.mem.find(u8, damaged, input) orelse return error.NoInput) + input.len - 1] = '9';
    for ([_][]const u8{ data, "{bad", damaged }) |bad| {
        try f.cache.writeFile(t.io, .{ .sub_path = cache_name, .data = bad });
        try f.compare(now, 1, bytes, 1);
    }
    const file = try f.cache.openFile(t.io, cache_name, .{ .mode = .read_write });
    defer file.close(t.io);
    try file.setLength(t.io, 16 * 1024 * 1024 + 1);
    try f.compare(now, 1, bytes, 1);
    const other = try f.tmp.dir.createDirPathOpen(t.io, "other", .{ .open_options = .{ .iterate = true } });
    try f.root.rename("p", other, "p", t.io);
    f.root.close(t.io);
    f.root = other;
    try f.compare(now, 1, bytes, 1);
}

test "stats: atomic private cache survives cancellation at rename" {
    var f = try Fixture.init();
    defer f.deinit();
    const bytes = try f.write("p/id", &.{ root_node, turn(1, now, "m", 1) }, "");
    try f.compare(now, 1, bytes, 1);
    const old = try f.cached();
    const stat = try f.cache.statFile(t.io, cache_name, .{});
    try t.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    _ = try f.write("p/new", &.{ root_node, turn(1, now, "m", 1) }, "");
    var io = t.io;
    var vtable = io.vtable.*;
    vtable.dirRename = struct {
        fn cancel(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir, _: []const u8) Io.Dir.RenameError!void {
            return error.Canceled;
        }
    }.cancel;
    io.vtable = &vtable;
    try t.expectError(error.Canceled, stats.load(t.allocator, io, f.root, f.cache, now));
    try t.expectEqualStrings(old, try f.cached());
    var it = f.cache.iterate();
    try t.expectEqualStrings(cache_name, (try it.next(t.io)).?.name);
    try t.expect(try it.next(t.io) == null);
    try f.compare(now, 1, bytes, 2);
    try t.expect(stat.inode != (try f.cache.statFile(t.io, cache_name, .{})).inode);
}

test "stats: 16 MiB cap drops only the oldest journal without dropping its totals" {
    var f = try Fixture.init();
    defer f.deinit();
    const model = try f.arena.allocator().alloc(u8, 8 * 1024 * 1024);
    @memset(model, 'm');
    const old = try f.write("p/old", &.{ root_node, turn(1, now, model, 1) }, "");
    const file = try f.root.openFile(t.io, "p/old/" ++ journal, .{ .mode = .read_write });
    defer file.close(t.io);
    try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1000000000 } } });
    _ = try f.write("p/new", &.{ root_node, turn(1, now, model, 2), turn(2, now, "new", 3) }, "");
    for (0..2) |i| {
        const st = try f.load(now);
        defer st.destroy();
        try t.expectEqual(6, st.summary(.all).totals.tokens());
        try t.expectEqual(2 - i, st.reads.opens);
        if (i != 0) try t.expectEqual(old, st.reads.bytes);
        const size = (try f.cache.statFile(t.io, cache_name, .{})).size;
        try t.expect(size > model.len and size <= 16 * 1024 * 1024);
    }
}

test "stats: missing, measured zero and mixed write coverage" {
    var zero: stats.Counts = .{};
    zero.add(.{}, 0);
    try t.expect(zero.hasWrites());
    try t.expectEqual(0, zero.writes().?);
    var unknown: stats.Counts = .{};
    unknown.add(.{}, null);
    try t.expect(!unknown.hasWrites() and unknown.writes() == null);
    unknown.merge(zero);
    try t.expect(unknown.hasWrites() and unknown.writes() == null);
}

test "stats: today alone, future responses and a journal corrupted after a hit" {
    var f = try Fixture.init();
    defer f.deinit();
    const nodes = [_]m.EventNode{ root_node, turn(1, now, "m", 0), turn(2, 101 * day, "m", 3) };
    _ = try f.write("p/live", &nodes, "");
    const st = try f.load(now);
    defer st.destroy();
    const week = st.summary(.week);
    try t.expectEqual(1, week.totals.requests);
    try t.expectEqual(1, week.current_streak);
    try t.expectEqual(0, week.longest_session.?.duration_ms);
    try t.expectEqual(100, week.most_active_day.?);
    try t.expectEqual(2, st.summary(.all).totals.requests);
    try f.compare(now, 0, 0, 2);
    const bad = try f.write("p/live", &nodes, "bad\n");
    try f.compare(now, 1, bad, 0);
    try t.expect(std.mem.find(u8, try f.cached(), "live") == null);
}
