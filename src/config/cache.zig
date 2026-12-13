//! One gateway slot and one independent AA snapshot. Only a complete, validated source replaces its predecessor.
const std = @import("std");
const files = @import("files.zig");
const catalog = @import("hanu_provider").catalog;
const models = @import("models.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const eq = std.mem.eql;
const filename = "models-cache.json";
const max_bytes = 8 * 1024 * 1024;
pub const gateway_ttl = 3600;
pub const aa_ttl = 86400;
const Reason = enum { rate_limited, denied, detail_unavailable, refresh_failed, missing_key, offline, refresh_in_progress };
pub const Warning = enum { cache_invalid, cache_unavailable, refresh_in_progress, cache_write_failed };
pub const Status = struct { state: enum { fresh, stale, unavailable }, fetched_at: ?i64, age_s: ?i64, reason: ?Reason };
const List = struct { fetched_at: i64, rows: []const catalog.Model };
const Detail = struct { id: Text, fetched_at: i64, row: catalog.Model };
pub const Gateway = struct {
    base_key: Text,
    list: ?List = null,
    details: []const Detail = &.{},
    retry_at: i64 = 0,
    reason: ?Reason = null,

    pub fn timestamp(self: Gateway, id: ?Text) ?i64 {
        if (id) |target| {
            for (self.details) |d| if (eq(u8, d.id, target)) return d.fetched_at;
            const list = self.list orelse return null;
            for (list.rows) |item| if (eq(u8, item.id, target)) return list.fetched_at;
            return null;
        }
        return if (self.list) |l| l.fetched_at else null;
    }
    fn upsert(self: *Gateway, a: A, row: catalog.Model, now: i64) !void {
        var details: std.ArrayList(Detail) = .empty;
        for (self.details) |d| if (!eq(u8, d.id, row.id)) {
            try details.append(a, d);
        };
        try details.append(a, .{ .id = row.id, .row = row, .fetched_at = now });
        const Order = struct {
            fn less(_: void, x: Detail, y: Detail) bool {
                return if (x.fetched_at != y.fetched_at) x.fetched_at < y.fetched_at else std.mem.lessThan(u8, x.id, y.id);
            }
        };
        if (details.items.len > 256) {
            std.mem.sort(Detail, details.items, {}, Order.less);
            _ = details.orderedRemove(0);
        }
        self.details = details.items;
    }
};
const dataset = "aa-v2-language-free-v1";
pub const Analysis = struct {
    source: Text = dataset,
    fetched_at: ?i64 = null,
    pages: u8 = 0,
    variants: []const catalog.Variant = &.{},
    retry_at: i64 = 0,
    reason: ?Reason = null,
};
const Disk = struct { version: u8 = 1, gateway: ?Gateway = null, aa: Analysis = .{} };
pub const Result = struct {
    gateway: Gateway,
    aa: Analysis,
    gateway_status: Status,
    aa_status: Status,
    warnings: []const Warning,
};

pub fn baseKey(a: A, base: Text) !Text {
    var uri = try std.Uri.parse(base);
    uri.host = .{ .percent_encoded = try std.ascii.allocLowerString(a, uri.host.?.percent_encoded) };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try a.print("{f}", .{uri}), &digest, .{});
    return try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}
fn validModel(row: catalog.Model) bool {
    return models.validId(row.id) and models.clean(row.object orelse "", 64) and models.clean(row.owned_by orelse "", 256);
}
fn parseGateway(a: A, v: std.json.Value) !Gateway {
    const g = try std.json.parseFromValueLeaky(Gateway, a, v, .{});
    if (g.base_key.len != 64 or g.details.len > 256) return error.InvalidCache;
    for (g.base_key) |c| if (!std.ascii.isHex(c)) return error.InvalidCache;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    if (g.list) |l| {
        if (l.rows.len > 4096 or l.fetched_at < 0) return error.InvalidCache;
        for (l.rows) |row| if (!validModel(row) or (try ids.getOrPut(a, row.id)).found_existing) return error.InvalidCache;
    }
    ids.clearRetainingCapacity();
    for (g.details) |d| if (d.fetched_at < 0 or !eq(u8, d.row.id, d.id) or !validModel(d.row) or (try ids.getOrPut(a, d.id)).found_existing) return error.InvalidCache;
    return g;
}
fn parseAA(a: A, v: std.json.Value) !Analysis {
    const aa = try std.json.parseFromValueLeaky(Analysis, a, v, .{});
    if (!eq(u8, aa.source, dataset) or aa.pages > 8 or aa.variants.len > 2000 or (aa.pages == 0) != (aa.fetched_at == null) or (aa.variants.len == 0) != (aa.pages == 0) or (aa.fetched_at orelse 0) < 0) return error.InvalidCache;
    for (aa.variants) |row| {
        if (row.slug.len == 0 or row.name.len == 0 or !models.clean(row.slug, 192) or !models.clean(row.name, 512) or !models.clean(row.creator orelse "", 256) or !models.clean(row.release_date orelse "", 64)) return error.InvalidCache;
        inline for (@typeInfo(catalog.Variant).@"struct".field_names) |name| if (@FieldType(catalog.Variant, name) == ?f64) {
            if (@field(row, name)) |n| if (!std.math.isFinite(n) or n < 0) return error.InvalidCache;
        };
    }
    return aa;
}
fn read(a: A, io: Io, dir: Io.Dir, invalid: *bool) !Disk {
    const bytes = try files.read(a, io, dir, filename, .cache, max_bytes);
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (obj != .object) return error.InvalidCache;
    const version = obj.object.get("version") orelse return error.InvalidCache;
    if (version != .integer or version.integer != 1) return error.InvalidCache;
    var disk: Disk = .{};
    if (obj.object.get("gateway")) |g| if (g != .null) {
        disk.gateway = parseGateway(a, g) catch blk: {
            invalid.* = true;
            break :blk null;
        };
    };
    if (obj.object.get("aa")) |v| disk.aa = parseAA(a, v) catch blk: {
        invalid.* = true;
        break :blk .{};
    };
    return disk;
}
fn lock(io: Io, dir: Io.Dir) !Io.File {
    const name = "models-cache.lock";
    const file = dir.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = files.private }) catch |err| switch (err) {
        error.PathAlreadyExists => try files.regular(io, dir, name, .cache),
        else => return err,
    };
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) return error.WouldBlock;
    return file;
}
fn save(a: A, io: Io, dir: Io.Dir, disk: Disk) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, disk, .{});
    if (bytes.len > max_bytes) return error.CacheTooLarge;
    var tmp = try dir.createFileAtomic(io, filename, .{ .permissions = files.private, .replace = true });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.file.sync(io);
    try tmp.replace(io);
    while (true) switch (std.posix.errno(std.posix.system.fsync(dir.handle))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.DirectorySyncFailed,
    };
}
fn open(io: Io, path: Text, create: bool) !Io.Dir {
    const dir = try files.directory(io, .cwd(), path, create);
    errdefer dir.close(io);
    try files.checkDir(io, dir, .cache);
    return dir;
}
pub fn fresh(now: i64, at: ?i64, ttl: i64) bool {
    const stamp = at orelse return false;
    return stamp <= now and now - stamp < ttl;
}
fn status(now: i64, at: ?i64, ttl: i64, reason: ?Reason) Status {
    return .{ .state = if (at == null) .unavailable else if (fresh(now, at, ttl)) .fresh else .stale, .fetched_at = at, .age_s = if (at != null and at.? <= now) now - at.? else null, .reason = reason };
}
fn failed(source: anytype, now: i64, failure: catalog.Failure, detail: bool) void {
    source.reason = switch (failure.status) {
        401, 403 => .denied,
        429 => .rate_limited,
        404 => if (detail) .detail_unavailable else .refresh_failed,
        else => .refresh_failed,
    };
    source.retry_at = now + switch (failure.status) {
        401, 403 => @as(i64, 3600),
        429 => std.math.clamp(failure.retry_s orelse 3600, 60, 86400),
        else => 300,
    };
}
fn needed(source: anytype, now: i64, at: ?i64, ttl: i64, force: bool) bool {
    if (source.retry_at > now and source.retry_at - now <= 86400 and (!force or source.reason == .rate_limited)) return false;
    return force or !fresh(now, at, ttl);
}
fn visible(disk: Disk, key: Text) Gateway {
    if (disk.gateway) |g| if (eq(u8, g.base_key, key)) return g;
    return .{ .base_key = key };
}

pub const Input = struct {
    path: ?Text,
    base: Text,
    headers: []const std.http.Header,
    aa_url: Text,
    gateway_key: Text,
    aa_key: Text,
    query: models.Query,
    directory: models.Directory,
    now: i64,
};
fn load(a: A, io: Io, dir: ?Io.Dir, invalid: *bool) Disk {
    return read(a, io, dir orelse return .{}, invalid) catch |err| {
        if (err != error.FileNotFound) invalid.* = true;
        return .{};
    };
}
pub fn collect(a: A, io: Io, in: Input) !Result {
    const q = in.query;
    const now = in.now;
    const key = try baseKey(a, in.base);
    var warnings: std.ArrayList(Warning) = .empty;
    var dir: ?Io.Dir = if (in.path) |path| open(io, path, false) catch null else null;
    defer if (dir) |d| d.close(io);
    var invalid = false;
    var disk = load(a, io, dir, &invalid);
    var g = visible(disk, key);
    var handle: ?Io.File = null;
    defer if (handle) |file| file.close(io);
    var can_fetch = !q.offline;
    var dirty = false;
    var gateway_reason: ?Reason = null;
    var aa_reason: ?Reason = null;
    const want_g = in.gateway_key.len != 0 and needed(g, now, g.timestamp(q.id), gateway_ttl, q.refresh);
    const want_aa = in.aa_key.len != 0 and needed(disk.aa, now, disk.aa.fetched_at, aa_ttl, q.refresh) and models.hasCandidate(in.directory, g, q.id);
    if (can_fetch and (want_g or want_aa)) {
        if (dir == null) if (in.path) |path| {
            dir = open(io, path, true) catch null;
        };
        if (dir) |d| handle = lock(io, d) catch |err| blk: {
            if (err == error.WouldBlock) {
                can_fetch = false;
                try warnings.append(a, .refresh_in_progress);
            }
            break :blk null;
        };
        if (handle != null) {
            // A writer may have won since our optimistic read. Recompute both plans under lock.
            disk = load(a, io, dir, &invalid);
            g = visible(disk, key);
        } else if (can_fetch) {
            try warnings.append(a, .cache_unavailable);
            can_fetch = q.refresh or (g.list == null and g.details.len == 0 and disk.aa.fetched_at == null);
        }
    }
    if (invalid) try warnings.append(a, .cache_invalid);
    if (needed(g, now, g.timestamp(q.id), gateway_ttl, q.refresh)) {
        if (!can_fetch or in.gateway_key.len == 0) {
            gateway_reason = if (q.offline) .offline else if (in.gateway_key.len == 0) .missing_key else .refresh_in_progress;
        } else {
            var failure: catalog.Failure = .{};
            if (catalog.gateway(a, io, in.base, q.id, in.gateway_key, in.headers, &failure)) |rows| {
                if (q.id != null) try g.upsert(a, rows[0], now) else {
                    g.list = .{ .fetched_at = now, .rows = rows };
                    g.details = &.{};
                }
                g.reason = null;
                g.retry_at = 0;
                disk.gateway = g;
                dirty = true;
            } else |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                failed(&g, now, failure, q.id != null);
                if (disk.gateway == null or eq(u8, disk.gateway.?.base_key, key)) {
                    disk.gateway = g;
                    dirty = true;
                }
            }
        }
    }
    if (needed(disk.aa, now, disk.aa.fetched_at, aa_ttl, q.refresh) and models.hasCandidate(in.directory, g, q.id)) {
        if (!can_fetch or in.aa_key.len == 0) {
            aa_reason = if (q.offline) .offline else if (in.aa_key.len == 0) .missing_key else .refresh_in_progress;
        } else {
            var failure: catalog.Failure = .{};
            if (catalog.artificialAnalysis(a, io, in.aa_url, in.aa_key, &failure)) |data| {
                disk.aa = .{ .fetched_at = now, .variants = data.variants, .pages = data.pages };
            } else |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                failed(&disk.aa, now, failure, false);
            }
            dirty = true;
        }
    }
    if (dirty and handle != null) save(a, io, dir.?, disk) catch try warnings.append(a, .cache_write_failed);
    return .{ .gateway = g, .aa = disk.aa, .warnings = warnings.items, .gateway_status = status(now, g.timestamp(q.id), gateway_ttl, gateway_reason orelse g.reason), .aa_status = status(now, disk.aa.fetched_at, aa_ttl, aa_reason orelse disk.aa.reason) };
}
