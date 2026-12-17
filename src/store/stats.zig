//! Local usage by recorded UTC date and model, independent of the selected lineage.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const m = @import("hanu_model");

const inventory = @import("inventory.zig");
const fs = @import("files.zig");
const mem = std.mem;

fn utcDay(ms: i64) i64 {
    return @divFloor(ms, 86_400_000);
}

pub const Range = enum {
    all,
    week,
    month,

    fn includes(r: Range, today: i64, day: i64) bool {
        return switch (r) {
            .all => true,
            .week => day >= today - 6 and day <= today,
            .month => day >= today - 29 and day <= today,
        };
    }

    fn window(r: Range, today: i64, days: []const Day) []const Day {
        if (r == .all) return days;
        var end = days.len;
        while (end != 0 and days[end - 1].day > today) end -= 1;
        var start = end;
        while (start != 0 and r.includes(today, days[start - 1].day)) start -= 1;
        return days[start..end];
    }
};

pub const Counts = struct {
    input: u64 = 0,
    cached: u64 = 0,
    output: u64 = 0,
    requests: u64 = 0,
    priced: u64 = 0,
    /// Subtotal for the priced responses, not a quote for the whole row.
    cost_microusd: u64 = 0,
    estimated: bool = false,
    write_reports: u64 = 0,
    write_tokens: u64 = 0,

    pub fn add(c: *Counts, usage: m.MeterSnapshot, recorded_writes: ?u64) void {
        c.merge(.{
            .input = usage.input,
            .cached = usage.cached,
            .output = usage.output,
            .requests = 1,
            .priced = @intFromBool(usage.cost_microusd != null),
            .cost_microusd = usage.cost_microusd orelse 0,
            .estimated = usage.cost_microusd != null and usage.cost_estimated,
            .write_reports = @intFromBool(recorded_writes != null),
            .write_tokens = recorded_writes orelse 0,
        });
    }

    pub fn merge(c: *Counts, other: Counts) void {
        c.input +|= other.input;
        c.cached +|= other.cached;
        c.output +|= other.output;
        c.requests +|= other.requests;
        c.priced +|= other.priced;
        c.cost_microusd +|= other.cost_microusd;
        c.estimated = c.estimated or other.estimated;
        c.write_reports +|= other.write_reports;
        c.write_tokens +|= other.write_tokens;
    }

    pub fn tokens(c: Counts) u64 {
        return c.input +| c.output;
    }

    /// Gate the entire column on the range total, including measured zeros.
    pub fn hasWrites(c: Counts) bool {
        return c.write_reports != 0;
    }

    pub fn writes(c: Counts) ?u64 {
        return if (c.hasWrites() and c.write_reports == c.requests) c.write_tokens else null;
    }
};

/// The empty model ID is a distinct, unknown model.
pub const Model = struct { model: []const u8, totals: Counts };
pub const Day = struct { day: i64, totals: Counts, models: []const Model };
pub const Longest = struct { project: []const u8, id: []const u8, duration_ms: u64 };

pub const Summary = struct {
    sessions: usize = 0,
    totals: Counts = .{},
    /// Descending cost, descending tokens, then bytewise model ID.
    models: []const Model = &.{},
    /// Only active UTC dates, oldest first. Day zero is 1970-01-01.
    days: []const Day = &.{},
    longest_streak: usize = 0,
    current_streak: usize = 0,
    longest_session: ?Longest = null,
    most_active_day: ?i64 = null,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    today: i64,
    unreadable: usize = 0,
    reads: inventory.Reads = .{},
    ranges: std.EnumArray(Range, Summary) = .initFill(.{}),

    pub fn summary(st: *const Snapshot, range: Range) *const Summary {
        return st.ranges.getPtrConst(range);
    }

    pub fn destroy(st: *Snapshot) void {
        const gpa = st.arena.child_allocator;
        st.arena.deinit();
        gpa.destroy(st);
    }
};

const Span = struct {
    first_ms: i64 = std.math.maxInt(i64),
    last_ms: i64 = std.math.minInt(i64),

    fn extend(s: *Span, first: i64, last: i64) void {
        s.first_ms = @min(s.first_ms, first);
        s.last_ms = @max(s.last_ms, last);
    }
};

const Row = struct { day: i64, model: []const u8, totals: Counts, span: Span };

const Seen = std.StringHashMapUnmanaged(void);
const hash_len = 64;

/// Journal buffers expire at the next batch. Only copy a model on first use.
const One = struct {
    io: Io,
    a: A,
    rooted: bool = false,
    seen: *const Seen,
    prefix: m.BlobHash,
    defer_forks: bool,
    parent: ?[]const u8 = null,
    shared: ?[hash_len]u8 = null,
    owned: std.ArrayList(u8) = .empty,
    days: std.AutoArrayHashMapUnmanaged(i64, std.StringArrayHashMapUnmanaged(Row)) = .empty,

    pub fn beginFork(one: *One, parent: []const u8) !bool {
        one.parent = try one.a.dupe(u8, parent);
        return !one.defer_forks;
    }

    pub fn record(one: *One, nodes: []const m.EventNode, hash: []const u8) !void {
        try one.io.checkCancel();
        // Forks copy whole batches. Hash the history too: after divergence
        // two resumes can write identical batches at the same node IDs.
        one.prefix = m.BlobHash.of(&(one.prefix.digest ++ hash[0..hash_len].*));
        var counted = false;
        for (nodes) |n| switch (n.kind) {
            .session_init => one.rooted = one.rooted or n.id == .root,
            .model_turn => |turn| if (turn.status == .completed) {
                if (!counted) {
                    const id = one.prefix.hex();
                    if (one.parent != null and one.seen.contains(&id)) {
                        one.shared = id;
                        return;
                    }
                    try one.owned.appendSlice(one.a, &id);
                    counted = true;
                }
                const day = utcDay(n.ts_ms);
                const models = (try one.days.getOrPutValue(one.a, day, .empty)).value_ptr;
                const slot = try models.getOrPut(one.a, turn.model);
                if (!slot.found_existing) {
                    slot.key_ptr.* = try one.a.dupe(u8, turn.model);
                    slot.value_ptr.* = .{ .day = day, .model = slot.key_ptr.*, .totals = .{}, .span = .{} };
                }
                slot.value_ptr.totals.add(turn.usage, null);
                slot.value_ptr.span.extend(n.ts_ms, n.ts_ms);
            },
            else => {},
        };
    }

    fn rows(one: *One, a: A) ![]const Row {
        var count: usize = 0;
        for (one.days.values()) |*models| count += models.count();
        var list = try std.ArrayList(Row).initCapacity(a, count);
        for (one.days.values()) |*models| for (models.values()) |row| {
            var copy = row;
            copy.model = try a.dupe(u8, row.model);
            list.appendAssumeCapacity(copy);
        };
        return list.items;
    }
};

const Models = std.StringArrayHashMapUnmanaged(Counts);

fn larger(_: void, x: Model, y: Model) bool {
    if (x.totals.cost_microusd != y.totals.cost_microusd) return x.totals.cost_microusd > y.totals.cost_microusd;
    if (x.totals.tokens() != y.totals.tokens()) return x.totals.tokens() > y.totals.tokens();
    return mem.lessThan(u8, x.model, y.model);
}

fn sortedModels(a: A, models: *const Models, copy: bool) ![]const Model {
    const result = try a.alloc(Model, models.count());
    for (result, models.keys(), models.values()) |*row, name, totals| {
        row.* = .{ .model = if (copy) try a.dupe(u8, name) else name, .totals = totals };
    }
    mem.sort(Model, result, {}, larger);
    return result;
}

fn earlier(_: void, x: Day, y: Day) bool {
    return x.day < y.day;
}

fn wins(x: Longest, y: Longest) bool {
    if (x.duration_ms != y.duration_ms) return x.duration_ms > y.duration_ms;
    if (!mem.eql(u8, x.project, y.project)) return mem.lessThan(u8, x.project, y.project);
    return mem.lessThan(u8, x.id, y.id);
}

fn summarize(st: *Snapshot, io: Io, tmp: A, sessions: []const Session) !void {
    const a = st.arena.allocator();
    var dates: std.AutoArrayHashMapUnmanaged(i64, Models) = .empty;
    for (sessions) |session| {
        try io.checkCancel();
        var spans = std.EnumArray(Range, Span).initFill(.{});
        for (session.rows) |row| {
            const models = (try dates.getOrPutValue(tmp, row.day, .empty)).value_ptr;
            (try models.getOrPutValue(tmp, row.model, .{})).value_ptr.merge(row.totals);
            for (std.enums.values(Range)) |r| if (r.includes(st.today, row.day)) {
                spans.getPtr(r).extend(row.span.first_ms, row.span.last_ms);
            };
        }
        for (std.enums.values(Range)) |r| {
            const span = spans.get(r);
            if (span.first_ms > span.last_ms) continue;
            const s = st.ranges.getPtr(r);
            s.sessions += 1;
            const candidate: Longest = .{ .project = session.project, .id = session.id, .duration_ms = @intCast(@as(i128, span.last_ms) - span.first_ms) };
            if (s.longest_session == null or wins(candidate, s.longest_session.?)) s.longest_session = candidate;
        }
    }
    const days = try a.alloc(Day, dates.count());
    for (days, dates.keys(), dates.values()) |*d, date, *models| {
        d.* = .{ .day = date, .totals = .{}, .models = try sortedModels(a, models, true) };
        for (d.models) |row| d.totals.merge(row.totals);
    }
    mem.sort(Day, days, {}, earlier);
    for (std.enums.values(Range)) |r| {
        const s = st.ranges.getPtr(r);
        if (s.longest_session) |*winner| {
            winner.project = try a.dupe(u8, winner.project);
            winner.id = try a.dupe(u8, winner.id);
        }
        s.days = r.window(st.today, days);
        var models: Models = .empty;
        var streak: usize = 0;
        var peak: u64 = 0;
        for (s.days, 0..) |d, i| {
            try io.checkCancel();
            s.totals.merge(d.totals);
            for (d.models) |row| (try models.getOrPutValue(tmp, row.model, .{})).value_ptr.merge(row.totals);
            if (s.most_active_day == null or d.totals.tokens() > peak) {
                s.most_active_day = d.day;
                peak = d.totals.tokens();
            }
            streak = if (i > 0 and s.days[i - 1].day + 1 == d.day) streak + 1 else 1;
            s.longest_streak = @max(s.longest_streak, streak);
            if (d.day == st.today or d.day == st.today - 1) s.current_streak = streak;
        }
        s.models = try sortedModels(a, &models, false);
    }
}

const filename = "usage-stats-v1.json";
const max_bytes = 16 * 1024 * 1024;
// Bump for any change in verification, counting rules or units.
const version = 2;
const Identity = struct { device: u64, inode: u64 };
const Stamp = struct {
    file: Identity,
    size: u64,
    mtime_ns: i96,

    /// Io.File.Stat omits the device. Get both parts of the identity in
    /// the same no-follow lookup as size and mtime, without opening the file.
    fn read(dir: Io.Dir, path: [:0]const u8, kind: Io.File.Kind) !Stamp {
        const posix = std.posix;
        var device: u64 = undefined;
        const stat = if (@import("builtin").os.tag == .linux) blk: {
            const linux = std.os.linux;
            var raw: linux.Statx = undefined;
            switch (linux.errno(linux.statx(dir.handle, path.ptr, linux.AT.SYMLINK_NOFOLLOW, Io.Threaded.linux_statx_request, &raw))) {
                .SUCCESS => {},
                .NOENT => return error.FileNotFound,
                else => return error.StatFailed,
            }
            device = (@as(u64, raw.dev_major) << 32) | raw.dev_minor;
            break :blk try Io.Threaded.statFromLinux(&raw);
        } else blk: {
            var raw: posix.Stat = undefined;
            switch (posix.errno(posix.system.fstatat(dir.handle, path.ptr, &raw, posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => {},
                .NOENT => return error.FileNotFound,
                else => return error.StatFailed,
            }
            device = @bitCast(@as(i64, raw.dev));
            break :blk Io.Threaded.statFromPosix(&raw);
        };
        if (stat.kind != kind) return error.WrongKind;
        return .{ .file = .{ .device = device, .inode = stat.inode }, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

const Key = struct {
    journal: Stamp,
    // Publication can advance after journal sync without another append.
    meta: ?Stamp,

    fn read(dir: Io.Dir) !Key {
        return .{
            .journal = try Stamp.read(dir, "session.jsonl", .file),
            .meta = Stamp.read(dir, "meta.json", .file) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            },
        };
    }
};

const Session = struct {
    project: []const u8,
    id: []const u8,
    key: Key,
    rows: []const Row,
    parent: ?[]const u8 = null,
    // Last inherited response batch and concatenated SHA-256 hex IDs of
    // the batches contributing to rows. A cache hit must still own this suffix.
    shared: []const u8 = "",
    owned: []const u8 = "",

    fn newest(_: void, x: Session, y: Session) bool {
        return x.key.journal.mtime_ns > y.key.journal.mtime_ns;
    }
};

const Disk = struct { version: u32, root: Identity, sessions: []const Session, sha256: []const u8 };
// Hash the exact prefix through the closing array bracket. A damaged counter
// can still be a valid JSON number, and re-encoding on a hit would be wasteful.
const checksum_field = ",\"sha256\":\"";
const trailer_size = checksum_field.len + 64 + 2;
const Index = std.StringHashMapUnmanaged(Session);

fn readCache(a: A, io: Io, cache: Io.Dir, root: Identity) !Index {
    const file = try fs.regular(io, cache, filename);
    defer file.close(io);
    return readCacheFile(a, io, file, root, @import("hanu_ownership").owned(file.handle));
}

fn readCacheFile(a: A, io: Io, file: Io.File, root: Identity, owned: bool) !Index {
    if (!owned) return error.InvalidCache;
    const stat = try file.stat(io);
    if (stat.size <= trailer_size or stat.size > max_bytes or stat.permissions.toMode() & 0o7777 != 0o600 or stat.nlink != 1) return error.InvalidCache;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidCache;
    const disk = try std.json.parseFromSliceLeaky(Disk, a, bytes, .{});
    if (disk.version != version or !std.meta.eql(disk.root, root)) return error.InvalidCache;
    const expected = m.BlobHash.of(bytes[0 .. bytes.len - trailer_size]);
    if (!mem.eql(u8, &expected.hex(), disk.sha256)) return error.InvalidCache;
    var index: Index = .empty;
    for (disk.sessions) |session| {
        try io.checkCancel();
        if (!inventory.validId(session.id)) return error.InvalidCache;
        if (session.owned.len % hash_len != 0 or (session.shared.len != 0 and session.shared.len != hash_len)) return error.InvalidCache;
        var days: std.AutoHashMapUnmanaged(i64, std.StringHashMapUnmanaged(void)) = .empty;
        for (session.rows) |row| {
            const c = row.totals;
            if (c.requests == 0 or c.priced > c.requests or c.write_reports > c.requests or c.cached > c.input or
                row.span.first_ms > row.span.last_ms or utcDay(row.span.first_ms) != row.day or
                utcDay(row.span.last_ms) != row.day) return error.InvalidCache;
            if (session.rows.len > 1) {
                const models = (try days.getOrPutValue(a, row.day, .empty)).value_ptr;
                if ((try models.getOrPut(a, row.model)).found_existing) return error.InvalidCache;
            }
        }
        const name = try a.print("{s}/{s}", .{ session.project, session.id });
        const entry = try index.getOrPut(a, name);
        if (entry.found_existing) return error.InvalidCache;
        entry.value_ptr.* = session;
    }
    return index;
}

fn cacheHeader(w: *Io.Writer, root: Identity) !std.json.Stringify {
    var json: std.json.Stringify = .{ .writer = w };
    try json.beginObject();
    try json.objectField("version");
    try json.write(version);
    try json.objectField("root");
    try json.write(root);
    try json.objectField("sessions");
    try json.beginArray();
    return json;
}

fn writeCache(a: A, io: Io, cache: Io.Dir, root: Identity, sessions: []Session) !void {
    mem.sort(Session, sessions, {}, Session.newest);
    // Measure complete sessions, reserving the closing bracket and checksum.
    var scratch: [4096]u8 = undefined;
    var size = Io.Writer.Discarding.init(&scratch);
    var measure = try cacheHeader(&size.writer, root);
    var count: usize = 0;
    var len = size.fullCount();
    for (sessions) |session| {
        try io.checkCancel();
        try measure.write(session);
        if (size.fullCount() > max_bytes - 1 - trailer_size) break;
        len = size.fullCount();
        count += 1;
    }
    var w = Io.Writer.fixed(try a.alloc(u8, @intCast(len + 1 + trailer_size)));
    var json = try cacheHeader(&w, root);
    for (sessions[0..count]) |session| {
        try io.checkCancel();
        try json.write(session);
    }
    try json.endArray();
    const hash = m.BlobHash.of(w.buffered());
    try w.writeAll(checksum_field);
    try w.writeAll(&hash.hex());
    try w.writeAll("\"}");
    try io.checkCancel();
    try fs.atomic(io, cache, filename, w.buffered());
}

const Scan = struct {
    a: A,
    st: *Snapshot,
    old: Index = .empty,
    sessions: std.ArrayList(Session) = .empty,
    seen: Seen = .empty,
    forks: std.StringHashMapUnmanaged([]const u8) = .empty,
    defer_forks: bool = true,
    hits: usize = 0,
    stable: bool = true,

    fn include(scan: *Scan, session: Session) !void {
        try scan.sessions.append(scan.a, session);
        var ids = mem.window(u8, session.owned, hash_len, hash_len);
        while (ids.next()) |id| try scan.seen.put(scan.a, id, {});
    }

    fn queue(scan: *Scan, project: []const u8, name: []const u8, parent: []const u8) !void {
        try scan.forks.put(scan.a, name, try scan.a.print("{s}/{s}", .{ project, parent }));
    }

    // Visit sources before copies, regardless of directory order. Removing
    // each pending entry also bounds the walk for cyclic fork metadata.
    fn finish(scan: *Scan, io: Io, root: Io.Dir) !void {
        scan.defer_forks = false;
        var names: std.ArrayList([]const u8) = .empty;
        var it = scan.forks.keyIterator();
        while (it.next()) |name| try names.append(scan.a, name.*);
        mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return mem.lessThan(u8, x, y);
            }
        }.less);
        var chain: std.ArrayList([]const u8) = .empty;
        for (names.items) |start| {
            var name = start;
            while (scan.forks.fetchRemove(name)) |entry| {
                try chain.append(scan.a, entry.key);
                name = entry.value;
            }
            while (chain.pop()) |path| {
                const slash = mem.findScalar(u8, path, '/').?;
                const project = path[0..slash];
                const id = path[slash + 1 ..];
                const base = root.openDir(io, project, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.Canceled => return err,
                    else => continue,
                };
                defer base.close(io);
                const dir = base.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.Canceled => return err,
                    else => continue,
                };
                defer dir.close(io);
                try scan.visit(io, project, id, dir);
            }
        }
    }

    pub fn visit(scan: *Scan, io: Io, project: []const u8, id: []const u8, dir: Io.Dir) !void {
        try io.checkCancel();
        const st = scan.st;
        const key = Key.read(dir) catch |err| {
            if (err != error.FileNotFound) st.unreadable += 1;
            return;
        };
        const name = try scan.a.print("{s}/{s}", .{ project, id });
        if (scan.old.get(name)) |cached| {
            if (std.meta.eql(cached.key, key)) {
                if (cached.parent) |parent| if (scan.defer_forks) return scan.queue(project, name, parent);
                // A deleted or replaced source can move the fork boundary.
                if ((cached.shared.len == 0 or scan.seen.contains(cached.shared)) and
                    (cached.parent == null or cached.owned.len == 0 or !scan.seen.contains(cached.owned[0..hash_len])))
                {
                    scan.hits += 1;
                    return scan.include(cached);
                }
            }
        }
        const gpa = st.arena.child_allocator;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        var one: One = .{ .a = scratch.allocator(), .io = io, .seen = &scan.seen, .prefix = m.BlobHash.of(project), .defer_forks = scan.defer_forks };
        const clean = inventory.streamCounted(gpa, io, dir, &one, &st.reads, .published_only) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => false,
        };
        if (one.parent) |parent| if (scan.defer_forks) return scan.queue(project, name, parent);
        if (!clean or !one.rooted) {
            st.unreadable += 1;
            return;
        }
        // Keep a concurrent publication in the live snapshot only. Never
        // associate a stream with metadata from a different revision.
        if (Key.read(dir)) |after| {
            if (!std.meta.eql(key, after)) scan.stable = false;
        } else |_| scan.stable = false;
        try scan.include(.{
            .project = name[0..project.len],
            .id = name[project.len + 1 ..],
            .key = key,
            .rows = try one.rows(scan.a),
            .parent = if (one.parent) |parent| try scan.a.dupe(u8, parent) else null,
            .owned = try scan.a.dupe(u8, one.owned.items),
            .shared = if (one.shared) |id_hash| try scan.a.dupe(u8, &id_hash) else "",
        });
    }
};

/// Worker only. Both directories are borrowed; root must be iterable.
/// Pass null without a private cache. The caller owns the returned snapshot.
pub fn load(gpa: A, io: Io, root: Io.Dir, cache: ?Io.Dir, now_ms: i64) !*Snapshot {
    const st = try gpa.create(Snapshot);
    errdefer st.destroy();
    st.* = .{ .arena = .init(gpa), .today = utcDay(now_ms) };
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var scan: Scan = .{ .a = a, .st = st };
    const identity = (try Stamp.read(root, ".", .directory)).file;
    var rebuild = false;
    if (cache) |dir| {
        scan.old = readCache(a, io, dir, identity) catch |err| switch (err) {
            error.Canceled => return err,
            else => blk: {
                rebuild = true;
                break :blk .empty;
            },
        };
    }
    try inventory.each(io, root, &scan);
    try scan.finish(io, root);
    try summarize(st, io, a, scan.sessions.items);
    if (cache) |dir| {
        // A hit for every old and current session also rules out deletions.
        const changed = rebuild or scan.hits != scan.old.count() or scan.hits != scan.sessions.items.len;
        if (scan.stable and changed) {
            writeCache(a, io, dir, identity, scan.sessions.items) catch |err| if (err == error.Canceled) return err;
        }
    }
    return st;
}

test "stats: write coverage follows the selected days and models" {
    const t = std.testing;
    var st: Snapshot = .{ .arena = .init(t.allocator), .today = 10 };
    defer st.arena.deinit();
    var missing: Counts = .{};
    missing.add(.{}, null);
    var zero: Counts = .{};
    zero.add(.{}, 0);
    const rows = [_]Row{
        .{ .day = 1, .model = "a", .totals = missing, .span = .{ .first_ms = 86400000, .last_ms = 86400000 } },
        .{ .day = 10, .model = "a", .totals = zero, .span = .{ .first_ms = 864000000, .last_ms = 864000000 } },
        .{ .day = 10, .model = "b", .totals = zero, .span = .{ .first_ms = 864000000, .last_ms = 864000000 } },
    };
    try summarize(&st, t.io, st.arena.allocator(), &.{.{ .project = "p", .id = "s", .key = undefined, .rows = &rows }});
    const all = st.summary(.all);
    try t.expect(all.totals.hasWrites() and all.totals.writes() == null);
    try t.expect(all.models[0].totals.writes() == null);
    try t.expectEqual(0, all.models[1].totals.writes().?);
    try t.expectEqual(0, st.summary(.week).totals.writes().?);
}

// Use the writer so every malformed cache still has a matching checksum.
fn expectInvalidCache(fault: enum { mode, links, owner, id, shared, owned, requests, priced, writes, cached, span, first, last, duplicate }) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root: Identity = .{ .device = 1, .inode = 2 };
    const row: Row = .{ .day = 0, .model = "m", .totals = .{ .requests = 1, .input = 1 }, .span = .{ .first_ms = 1, .last_ms = 2 } };
    var rows = [_]Row{ row, row };
    var session: Session = .{ .project = "p", .id = "id", .key = std.mem.zeroes(Key), .rows = rows[0..1], .owned = &m.BlobHash.of("test").hex() };
    switch (fault) {
        .id => session.id = "a.b",
        .shared => {
            session.parent = "source";
            session.shared = "short";
        },
        .owned => session.owned = "short",
        .requests => rows[0].totals.requests = 0,
        .priced => rows[0].totals.priced = 2,
        .writes => rows[0].totals.write_reports = 2,
        .cached => rows[0].totals.cached = 2,
        .span => rows[0].span.first_ms = 3,
        .first => rows[0].span.first_ms = -1,
        .last => rows[0].span.last_ms = 86_400_000,
        .duplicate => session.rows = &rows,
        else => {},
    }
    var sessions = [_]Session{session};
    try writeCache(a, t.io, tmp.dir, root, &sessions);
    switch (fault) {
        .mode => try tmp.dir.setFilePermissions(t.io, filename, .fromMode(0o640), .{}),
        .links => try tmp.dir.hardLink(filename, tmp.dir, "copy", t.io, .{}),
        .owner => {
            // Simulate a foreign owner without requiring chown privileges.
            const file = try fs.regular(t.io, tmp.dir, filename);
            defer file.close(t.io);
            return t.expectError(error.InvalidCache, readCacheFile(a, t.io, file, root, false));
        },
        else => {},
    }
    try t.expectError(error.InvalidCache, readCache(a, t.io, tmp.dir, root));
}

test "stats: cache rejects group-readable mode" {
    try expectInvalidCache(.mode);
}

test "stats: cache rejects multiple hard links" {
    try expectInvalidCache(.links);
}

test "stats: cache rejects a foreign owner" {
    try expectInvalidCache(.owner);
}

test "stats: cache rejects an invalid session ID" {
    try expectInvalidCache(.id);
}

test "stats: cache rejects a truncated shared batch ID" {
    try expectInvalidCache(.shared);
}

test "stats: cache rejects a truncated contributing batch ID" {
    try expectInvalidCache(.owned);
}

test "stats: cache rejects zero requests" {
    try expectInvalidCache(.requests);
}

test "stats: cache rejects more prices than requests" {
    try expectInvalidCache(.priced);
}

test "stats: cache rejects more write reports than requests" {
    try expectInvalidCache(.writes);
}

test "stats: cache rejects more cached tokens than input" {
    try expectInvalidCache(.cached);
}

test "stats: cache rejects a reversed span" {
    try expectInvalidCache(.span);
}

test "stats: cache rejects a start before the row day" {
    try expectInvalidCache(.first);
}

test "stats: cache rejects an end after the row day" {
    try expectInvalidCache(.last);
}

test "stats: cache rejects duplicate day and model rows" {
    try expectInvalidCache(.duplicate);
}

test "stats: small cache write fits a small allocator" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    var small = std.heap.FixedBufferAllocator.init(&buf);
    var sessions = [_]Session{.{ .project = "p", .id = "id", .key = std.mem.zeroes(Key), .rows = &.{} }};
    try writeCache(small.allocator(), t.io, tmp.dir, .{ .device = 1, .inode = 2 }, &sessions);
}
