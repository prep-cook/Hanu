//! A bounded list of gateways and one independent AA snapshot. Only a complete, validated source replaces its predecessor.

const std = @import("std");
const files = @import("files.zig");
const catalog = @import("hanu_provider").catalog;
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const filename = "models-cache.json";
const max_bytes = 8 * 1024 * 1024;
const format = 2;
pub const max_gateways = 16;
pub const gateway_ttl = 3600;
pub const aa_ttl = 86400;

pub const Reason = enum {
    rate_limited,
    denied,
    detail_unavailable,
    refresh_failed,
    server_error,
    missing_key,
    offline,
    refresh_in_progress,
    cache_unavailable,
};

pub const Warning = enum { cache_invalid, cache_unavailable, refresh_in_progress, cache_write_failed };

pub const Status = struct {
    state: enum {
        fresh,
        stale,
        unavailable,
    },
    fetched_at: ?i64,
    age_s: ?i64,
    reason: ?Reason,
    refresh_failed: bool,
};

const List = struct { fetched_at: i64, rows: []const catalog.Model };
const Detail = struct { id: Text, fetched_at: i64, row: catalog.Model };

pub const Gateway = struct {
    base_key: Text,
    list: ?List = null,
    details: []const Detail = &.{},
    retry_at: i64 = 0,
    reason: ?Reason = null,

    pub fn listTime(self: Gateway) ?i64 {
        return if (self.list) |l| l.fetched_at else null;
    }

    pub fn upsert(self: *Gateway, a: A, row: catalog.Model, now: i64) !void {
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
        // Only the serialized copy is bounded; the new observation may sort first.
        if (details.items.len > 256) std.mem.sort(Detail, details.items, {}, Order.less);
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

pub const Disk = struct { version: u8 = format, gateways: []const Gateway = &.{}, aa: Analysis = .{} };

/// `gateways` with `g` first, in place of what that gateway had.
pub fn put(a: A, gateways: []const Gateway, g: Gateway) ![]const Gateway {
    var kept: std.ArrayList(Gateway) = .empty;
    try kept.append(a, g);
    kept.items[0].details = g.details[g.details.len -| 256..];
    for (gateways) |old| if (!eq(u8, old.base_key, g.base_key)) try kept.append(a, old);
    return kept.items;
}

pub fn baseKey(a: A, base: Text) !Text {
    var uri = try std.Uri.parse(base);
    uri.host = .{ .percent_encoded = try std.ascii.allocLowerString(a, uri.host.?.percent_encoded) };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try a.print("{f}", .{uri}), &digest, .{});
    return try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn validModel(row: catalog.Model) bool {
    return catalog.validId(row.id) and catalog.clean(row.object orelse "", 64) and catalog.clean(row.owned_by orelse "", 256);
}

fn parseGateway(a: A, v: std.json.Value, earlier: []const Gateway) !Gateway {
    const g = try std.json.parseFromValueLeaky(Gateway, a, v, .{});
    if (g.base_key.len != 64 or g.details.len > 256 or g.reason == .detail_unavailable) return error.InvalidCache;
    for (g.base_key) |c| if (!std.ascii.isHex(c)) return error.InvalidCache;
    for (earlier) |old| if (eq(u8, old.base_key, g.base_key)) return error.InvalidCache;
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    if (g.list) |l| {
        if (l.rows.len > 4096 or l.fetched_at < 0) return error.InvalidCache;
        for (l.rows) |row| if (!validModel(row) or (try ids.getOrPut(a, row.id)).found_existing) return error.InvalidCache;
    }
    ids.clearRetainingCapacity();
    for (g.details) |d| if (d.fetched_at < 0 or !eq(u8, d.row.id, d.id) or !validModel(d.row) or (try ids.getOrPut(a, d.id)).found_existing) return error.InvalidCache;
    return g;
}

fn parseGateways(a: A, v: std.json.Value) ![]const Gateway {
    if (v != .array or v.array.items.len > max_gateways) return error.InvalidCache;
    const gateways = try a.alloc(Gateway, v.array.items.len);
    for (gateways, v.array.items, 0..) |*g, item, i| g.* = try parseGateway(a, item, gateways[0..i]);
    return gateways;
}

fn parseAA(a: A, v: std.json.Value) !Analysis {
    const aa = try std.json.parseFromValueLeaky(Analysis, a, v, .{});
    const pages: usize = aa.pages;
    if (aa.fetched_at != null and (v.object.get("source") orelse return error.InvalidCache) != .string) return error.InvalidCache;
    if (!eq(u8, aa.source, dataset) or pages > 8 or aa.variants.len < pages or aa.variants.len > pages * 250 or
        (pages == 0) != (aa.fetched_at == null) or (aa.fetched_at orelse 0) < 0) return error.InvalidCache;
    for (aa.variants) |row| {
        if (row.slug.len == 0 or row.name.len == 0 or !catalog.clean(row.slug, 192) or !catalog.clean(row.name, 512) or !catalog.clean(row.creator orelse "", 256) or !catalog.clean(row.release_date orelse "", 64)) return error.InvalidCache;
        inline for (@typeInfo(catalog.Variant).@"struct".field_names) |name| if (@FieldType(catalog.Variant, name) == ?f64) {
            if (@field(row, name)) |n| if (!std.math.isFinite(n) or n < 0) return error.InvalidCache;
        };
    }
    return aa;
}

fn read(a: A, io: Io, dir: Io.Dir, invalid: *bool) !Disk {
    const bytes = try files.read(a, io, dir, filename, .cache, max_bytes, null);
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (obj != .object) return error.InvalidCache;
    const version = obj.object.get("version") orelse return error.InvalidCache;
    if (version != .integer or version.integer != format) return .{};
    var disk: Disk = .{};
    if (obj.object.get("gateways")) |v| disk.gateways = parseGateways(a, v) catch blk: {
        invalid.* = true;
        break :blk &.{};
    };
    if (obj.object.get("aa")) |v| disk.aa = parseAA(a, v) catch blk: {
        invalid.* = true;
        break :blk .{};
    };
    return disk;
}

fn save(a: A, io: Io, dir: Io.Dir, tmp: *Io.File.Atomic, data: Disk, good: Disk) !void {
    var disk = data;
    var left = good;
    var w = Io.Writer.fixed(try a.alloc(u8, max_bytes));
    while (disk.gateways.len > max_gateways or std.meta.isError(std.json.Stringify.value(disk, .{}, &w))) : (w.end = 0) {
        if (left.gateways.len == 0) return error.CacheTooLarge;
        disk = left;
        left.gateways.len -= 1;
    }
    try tmp.file.writeStreamingAll(io, w.buffered());
    try tmp.file.sync(io);
    try tmp.replace(io);
    try files.syncDir(dir);
}

pub fn open(io: Io, path: files.Path, create: bool) !Io.Dir {
    const dir = try files.directory(io, .cwd(), path, create, null);
    errdefer dir.close(io);
    try files.checkDir(io, dir, .cache);
    return dir;
}

pub fn fresh(now: i64, at: ?i64, ttl: i64) bool {
    const stamp = at orelse return false;
    return stamp <= now and now - stamp < ttl;
}

pub fn status(now: i64, at: ?i64, ttl: i64, reason: ?Reason, refresh_failed: bool) Status {
    return .{
        .state = if (at == null) .unavailable else if (fresh(now, at, ttl)) .fresh else .stale,
        .fetched_at = at,
        .age_s = if (at != null and at.? <= now) now - at.? else null,
        .reason = reason,
        .refresh_failed = refresh_failed,
    };
}

pub fn failed(source: anytype, now: i64, failure: catalog.Failure) void {
    source.reason = switch (failure.status) {
        401, 403 => .denied,
        429 => .rate_limited,
        500...599 => .server_error,
        else => .refresh_failed,
    };
    source.retry_at = switch (failure.status) {
        401, 403 => now + 3600,
        429 => failure.retry_at orelse now + 3600,
        else => now + 300,
    };
}

// Cache age, refresh eligibility and failure of *this* refresh are distinct.
pub const Fetch = union(enum) {
    skip,
    get,
    blocked: Reason,

    pub fn reason(self: Fetch) ?Reason {
        return if (self == .blocked) self.blocked else null;
    }
};

pub fn schedule(source: anytype, now: i64, at: ?i64, ttl: i64, force: bool, has_key: bool, blocked: ?Reason) Fetch {
    if (!force and fresh(now, at, ttl)) return .skip;
    if (blocked) |reason| return .{ .blocked = reason };
    if (source.retry_at > now and source.retry_at - now <= 86400 and (!force or source.reason == .rate_limited))
        return .{ .blocked = source.reason orelse .refresh_failed };
    return if (has_key) .get else .{ .blocked = .missing_key };
}

pub fn visible(disk: Disk, key: Text) Gateway {
    for (disk.gateways) |g| if (eq(u8, g.base_key, key)) return g;
    return .{ .base_key = key };
}

/// Own the descriptors through publication, never across rendering or a session.
pub const Transaction = struct {
    dir: ?Io.Dir = null,
    handle: ?Io.File = null,
    tmp: ?Io.File.Atomic = null,
    invalid: bool = false,
    disk: Disk = .{},

    pub fn deinit(tx: *Transaction, io: Io) void {
        if (tx.tmp) |*tmp| tmp.deinit(io);
        if (tx.handle) |f| f.close(io);
        if (tx.dir) |d| d.close(io);
    }

    pub fn load(tx: *Transaction, a: A, io: Io, path: ?files.Path) void {
        const d = tx.dir orelse open(io, path orelse return, false) catch return;
        tx.dir = d;
        tx.invalid = false;
        tx.disk = read(a, io, d, &tx.invalid) catch |err| blk: {
            if (err != error.FileNotFound) tx.invalid = true;
            break :blk .{};
        };
    }

    pub fn prepare(tx: *Transaction, a: A, io: Io, path: ?files.Path) !void {
        const d = tx.dir orelse try open(io, path orelse return error.NoCacheHome, true);
        tx.dir = d;
        tx.handle = try files.lock(io, d, "models-cache.lock");
        tx.load(a, io, path);
        // Reserve the actual publication file before spending requests on a refresh.
        tx.tmp = try d.createFileAtomic(io, filename, .{ .permissions = files.private, .replace = true });
    }

    /// `good` has no new failure. Without room for everything, only it is stored, less its oldest gateways.
    pub fn publish(tx: *Transaction, a: A, io: Io, good: Disk) !void {
        if (tx.tmp) |*tmp| try save(a, io, tx.dir.?, tmp, tx.disk, good);
    }
};
