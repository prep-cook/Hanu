//! Remote gateway observations and AA benchmarks. A launch takes only an unset window from them.
const std = @import("std");
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const Value = std.json.Value;
const auth = @import("auth.zig");
const Settings = @import("settings.zig").Settings;
const models = @import("models.zig");
const Entry = models.Entry;
const Directory = models.Directory;
const Effort = models.Effort;
const Price = @import("hanu_model").Price;

pub const Query = struct {
    id: ?Text = null,
    offline: bool = false,
    refresh: bool = false,
};

const transport = @import("hanu_provider").transport;
const catalog = @import("hanu_provider").catalog;
const cache = @import("cache.zig");
pub const Gateway = cache.Gateway;

fn family(entry: Entry, id: Text, buf: *[256]u8) ?Text {
    if (entry.field_sources.aa_slug != null) return entry.aa_slug;
    if (id.len > buf.len) return null;
    for (id, 0..) |b, i| buf[i] = if (b == '.') '-' else std.ascii.toLower(b);
    return if (models.validSlug(buf[0..id.len])) buf[0..id.len] else null;
}

fn namedLevel(name: Text) ?Effort {
    const prefix = std.mem.cutSuffix(u8, std.mem.trimEnd(u8, name, " \t"), ")") orelse return null;
    const pair = std.mem.cutLast(u8, prefix, "(") orelse return null;
    const word = std.mem.trim(u8, pair[1], " \t");
    if (std.ascii.eqlIgnoreCase(word, "non-reasoning")) return .none;
    for (std.enums.values(Effort)) |level| if (std.ascii.eqlIgnoreCase(word, @tagName(level))) return level;
    return null;
}

const Matched = struct {
    level: ?Effort,
    supported: ?bool,
    ambiguous: bool = false,
    metrics: *const catalog.Variant,

    fn less(_: void, x: Matched, y: Matched) bool {
        if (x.level != y.level) return if (x.level) |l| y.level == null or @backingInt(l) < @backingInt(y.level.?) else false;
        const order = std.mem.order(u8, x.metrics.slug, y.metrics.slug);
        return if (order == .eq) std.mem.lessThan(u8, x.metrics.name, y.metrics.name) else order == .lt;
    }
};

const Index = std.StringHashMapUnmanaged(std.ArrayList(*const catalog.Variant));

fn indexAA(a: A, rows: []const catalog.Variant) !Index {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var index: Index = .empty;
    for (rows) |*row| {
        const complete = try std.json.Stringify.valueAlloc(a, row.*, .{});
        if ((try seen.getOrPut(a, complete)).found_existing) continue;
        const group = try index.getOrPut(a, try std.ascii.allocLowerString(a, row.slug));
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(a, row);
    }
    return index;
}

const Match = struct {
    variants: []const Matched = &.{},
    conflict: bool = false,
    ambiguous: bool = false,
};

fn match(a: A, index: Index, key: Text, entry: Entry) !Match {
    var result: Match = .{};
    var rows: std.ArrayList(Matched) = .empty;
    const no_level = std.enums.values(Effort).len;
    var counts: [no_level + 1]u16 = @splat(0);
    var creator: ?Text = null;
    var different_creators = false;
    // Exact lookups only. Never strip a supposed model or effort suffix from the gateway ID.
    for ([_]Text{ "", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "non-reasoning" }) |suffix| {
        var buf: [192]u8 = undefined;
        const slug = if (suffix.len == 0) key else try std.fmt.bufPrint(&buf, "{s}-{s}", .{ key, suffix });
        const candidates = index.get(slug) orelse continue;
        const by_slug = if (eq(u8, suffix, "non-reasoning")) Effort.none else std.meta.stringToEnum(Effort, suffix);
        for (candidates.items) |row| {
            const by_name = namedLevel(row.name);
            if (by_slug != null and by_name != null and by_slug != by_name) {
                result.conflict = true;
                continue;
            }
            if (row.creator) |c| {
                if (creator) |prior| if (!eq(u8, prior, c)) {
                    different_creators = true;
                };
                creator = c;
            }
            const level = by_name orelse by_slug;
            counts[if (level) |v| @backingInt(v) else no_level] += 1;
            try rows.append(a, .{
                .level = level,
                .supported = if (level) |v| entry.supports(v) else null,
                .metrics = row,
            });
        }
    }
    for (rows.items) |*row| {
        row.ambiguous = different_creators or counts[if (row.level) |v| @backingInt(v) else no_level] > 1;
        result.ambiguous = result.ambiguous or row.ambiguous;
    }
    std.mem.sort(Matched, rows.items, {}, Matched.less);
    result.variants = rows.items;
    return result;
}

const Observation = struct { row: ?catalog.Model = null, at: ?i64 = null, detail: bool = false };

pub const Row = struct {
    id: Text,
    availability: enum { listed, detail, stale, configured_only, not_listed },
    owned_by: ?Text,
    created: ?u64,
    max_input_tokens: ?u64,
    max_tokens: ?u64,
    api: ?models.Api,
    profile: ?transport.Profile,
    context_window: ?u64,
    context_budget: ?Value,
    price: ?Price,
    efforts: ?[]const Effort,
    default_effort: ?Effort,
    notes: ?Text,
    field_sources: models.Sources,
    aa_slug: ?Text,
    match_source: enum { disabled, manual, normalized, unmatched, unavailable },
    variants: []const Matched,
    conflict: bool,
    ambiguous: bool,

    pub fn jsonStringify(row: Row, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(Row).@"struct".field_names) |field| {
            const is_price = comptime eq(u8, field, "price");
            if (!is_price or row.price != null) {
                try j.objectField(field);
                try j.write(@field(row, field));
            }
        }
        try j.endObject();
    }
};

fn budgetNumber(a: A, b: models.SoftBudget) !Value {
    return .{ .number_string = switch (b) {
        .tokens => |n| try a.print("{d}", .{n}),
        .off => "0",
        .ratio => |r| try a.print("0.{s}", .{r}),
    } };
}

fn listRows(a: A, dir: Directory, res: Result, settings: *const Settings) ![]const Row {
    const known = res.known;
    const now = res.now;
    const index = try indexAA(a, res.aa.variants);
    var rows: std.ArrayList(Row) = .empty;
    for (known.keys(), known.values()) |id, observed| {
        const prefix = settings.providers.prefix(id);
        const here = eq(u8, prefix orelse "", settings.providerName() orelse "");
        const e = models.capabilities(dir, id, prefix) orelse Entry{};
        var buf: [256]u8 = undefined;
        const key = if (family(e, id, &buf)) |k| try a.dupe(u8, k) else null;
        const m = if (key) |k| try match(a, index, k, e) else Match{};
        try rows.append(a, .{
            .id = id,
            .availability = if (observed.row == null) (if (here and cache.fresh(now, res.gateway.listTime(), cache.gateway_ttl)) .not_listed else .configured_only) else if (!cache.fresh(now, observed.at, cache.gateway_ttl)) .stale else if (observed.detail) .detail else .listed,
            .owned_by = if (observed.row) |r| r.owned_by else null,
            .created = if (observed.row) |r| r.created else null,
            .max_input_tokens = if (observed.row) |r| r.max_input_tokens else null,
            .max_tokens = if (e.max_tokens) |limit| limit else if (observed.row) |r| r.max_tokens else null,
            .api = e.api,
            .profile = e.profile,
            .context_window = e.context_window,
            .context_budget = if (e.context_budget) |b| try budgetNumber(a, b) else null,
            .price = e.price,
            .efforts = e.efforts orelse if (observed.row) |r| r.efforts else null,
            .default_effort = e.default_effort,
            .notes = e.notes,
            .field_sources = e.field_sources,
            .aa_slug = key,
            .match_source = if (e.field_sources.aa_slug != null and key == null) .disabled else if (res.aa.fetched_at == null) .unavailable else if (m.variants.len == 0) .unmatched else if (e.aa_slug != null) .manual else .normalized,
            .variants = m.variants,
            .conflict = m.conflict,
            .ambiguous = m.ambiguous,
        });
    }
    const Order = struct {
        fn less(_: void, x: Row, y: Row) bool {
            if (x.availability != y.availability) return @backingInt(x.availability) < @backingInt(y.availability);
            return std.mem.lessThan(u8, x.id, y.id);
        }
    };
    std.mem.sort(Row, rows.items, {}, Order.less);
    return rows.items;
}

fn label(v: anytype) Text {
    return if (v) |x| @tagName(x) else "?";
}

pub const Input = struct {
    path: ?files.Path,
    base: Text,
    headers: []const std.http.Header,
    user_agent: Text,
    aa_url: Text = catalog.aa_url,
    api: transport.Api = .responses,
    gateway_key: Text,
    aa_key: Text,
    query: Query,
    directory: Directory,
    settings: ?*const Settings = null,

    fn reference(in: Input, a: A, model: Text) !?Text {
        const s = in.settings orelse return model;
        if (s.providerName()) |name| {
            const id = try a.print("{s}/{s}", .{ name, model });
            return if (models.validId(id)) id else null;
        }
        // A flat listing must not claim a configured prefix.
        return if (s.providers.prefix(model) == null) model else null;
    }
};

const Known = std.StringArrayHashMapUnmanaged(Observation);

pub const Result = struct {
    gateway: cache.Gateway,
    aa: cache.Analysis,
    known: Known,
    now: i64,
    gateway_status: cache.Status,
    aa_status: cache.Status,
    warnings: []const cache.Warning,
};

fn seconds(io: Io) i64 {
    return @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000);
}

// A complete list is the baseline. On clock rollback prefer usable observations
// over future ones; equal seconds favor the detail (list refresh clears details).
fn preferDetail(now: i64, list: ?i64, detail: i64) bool {
    const stamp = list orelse return true;
    if ((stamp <= now) != (detail <= now)) return detail <= now;
    return detail >= stamp;
}

/// What the cache holds for one base URL, whatever its age. Empty without a usable cache.
pub fn cached(a: A, io: Io, path: ?files.Path, base: Text) !cache.Gateway {
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    tx.load(a, io, path);
    return cache.visible(tx.disk, try cache.baseKey(a, base));
}

/// The preferred observation of a wire model, without an unusable input limit. Empty if there is none.
pub fn reported(io: Io, g: cache.Gateway, wire: Text) catalog.Model {
    var row = for (g.details) |d| {
        if (eq(u8, d.id, wire) and preferDetail(seconds(io), g.listTime(), d.fetched_at)) break d.row;
    } else for (if (g.list) |list| list.rows else &.{}) |item| {
        if (eq(u8, item.id, wire)) break item;
    } else return .{ .id = wire };
    if (row.max_input_tokens) |n| if (n == 0 or n > std.math.maxInt(u32)) {
        row.max_input_tokens = null;
    };
    return row;
}

const Plan = struct {
    known: Known = .empty,
    at: ?i64,
    gateway: cache.Fetch,
    aa: cache.Fetch,
};

fn plan(a: A, in: Input, g: cache.Gateway, aa: cache.Analysis, now: i64, blocked: ?cache.Reason) !Plan {
    const q = in.query;
    var known: Known = .empty;
    if (q.id) |id| {
        if (in.directory.contains(id)) try known.put(a, id, .{});
    } else {
        var ids = in.directory.keyIterator();
        while (ids.next()) |id| try known.put(a, id.*, .{});
    }
    if (g.list) |list| for (list.rows) |item| {
        const ref = try in.reference(a, item.id) orelse continue;
        if (q.id) |id| if (!eq(u8, id, ref)) continue;
        try known.put(a, ref, .{ .row = item, .at = list.fetched_at });
    };
    var latest: ?i64 = null;
    for (g.details) |d| {
        const ref = try in.reference(a, d.id) orelse continue;
        if (q.id) |id| if (!eq(u8, id, ref)) continue;
        if (!preferDetail(now, g.listTime(), d.fetched_at)) continue;
        try known.put(a, ref, .{ .row = d.row, .at = d.fetched_at, .detail = true });
        if (preferDetail(now, latest, d.fetched_at)) latest = d.fetched_at;
    }
    const at = if (q.id) |id| (known.get(id) orelse Observation{}).at else g.listTime();
    var buf: [256]u8 = undefined;
    const candidate = for (known.keys()) |id| {
        if (family(in.directory.get(id) orelse .{}, id, &buf) != null) break true;
    } else false;
    return .{
        .known = known,
        .at = at orelse g.listTime() orelse latest,
        .gateway = cache.schedule(g, now, at, cache.gateway_ttl, q.refresh, in.gateway_key.len != 0, blocked),
        .aa = if (candidate) cache.schedule(aa, now, aa.fetched_at, cache.aa_ttl, q.refresh, in.aa_key.len != 0, blocked) else .skip,
    };
}

pub fn collect(gpa: A, a: A, io: Io, in: Input) !Result {
    const q = in.query;
    const key = try cache.baseKey(a, in.base);
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    tx.load(a, io, in.path);
    var warnings: std.ArrayList(cache.Warning) = .empty;
    var blocked: ?cache.Reason = if (q.offline) .offline else null;
    var g = cache.visible(tx.disk, key);
    var work = try plan(a, in, g, tx.disk.aa, seconds(io), blocked);
    if (work.gateway == .get or work.aa == .get) {
        tx.prepare(a, io, in.path) catch |err| {
            const busy = err == error.WouldBlock;
            try warnings.append(a, if (busy) .refresh_in_progress else .cache_unavailable);
            const old = cache.visible(tx.disk, key);
            if (busy) blocked = .refresh_in_progress else if (!q.refresh and (old.list != null or old.details.len != 0 or tx.disk.aa.fetched_at != null)) blocked = .cache_unavailable;
        };
        g = cache.visible(tx.disk, key);
        work = try plan(a, in, g, tx.disk.aa, seconds(io), blocked);
    }
    if (tx.invalid) try warnings.append(a, .cache_invalid);
    var dirty = false;
    var good = tx.disk;
    const gateway = work.gateway;
    var gr = gateway.reason();
    if (gateway == .get) {
        auth.warnHttp(in.base, in.gateway_key, in.headers);
        var failure: catalog.Failure = .{};
        const wire = if (q.id != null and in.settings != null and in.settings.?.providerName() != null) in.settings.?.wireModel() else q.id;
        if (catalog.gateway(gpa, a, io, in.base, wire, .all, .{ .api = in.api, .key = in.gateway_key, .headers = in.headers }, in.user_agent, &failure)) |rows| {
            const at = seconds(io);
            if (q.id != null) try g.upsert(a, rows[0], at) else g = .{ .base_key = key, .list = .{ .fetched_at = at, .rows = rows } };
            g.reason = null;
            g.retry_at = 0;
            good.gateways = try cache.put(a, good.gateways, g);
            work = try plan(a, in, g, tx.disk.aa, at, blocked);
            dirty = true;
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            if (failure.status == 404 and q.id != null) {
                gr = .detail_unavailable;
            } else {
                cache.failed(&g, seconds(io), failure);
                gr = g.reason;
                dirty = true;
            }
        }
        if (dirty) tx.disk.gateways = try cache.put(a, tx.disk.gateways, g);
    }
    const aa = &tx.disk.aa;
    var ar = work.aa.reason();
    if (work.aa == .get) {
        var failure: catalog.Failure = .{};
        if (catalog.artificialAnalysis(gpa, a, io, in.aa_url, in.aa_key, in.user_agent, &failure)) |data| {
            aa.* = .{ .fetched_at = seconds(io), .variants = data.variants, .pages = data.pages };
            good.aa = aa.*;
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            cache.failed(aa, seconds(io), failure);
            ar = aa.reason;
        }
        dirty = true;
    }
    if (dirty) tx.publish(a, io, good) catch try warnings.append(a, .cache_write_failed);
    const now = seconds(io);
    return .{
        .gateway = g,
        .aa = aa.*,
        .known = work.known,
        .now = now,
        .warnings = warnings.items,
        .gateway_status = cache.status(now, work.at, cache.gateway_ttl, gr, gr != null and (q.refresh or gateway == .get)),
        .aa_status = cache.status(now, aa.fetched_at, cache.aa_ttl, ar, ar != null and (q.refresh or work.aa == .get)),
    };
}

pub const Freshness = struct { gateway: cache.Status, aa: cache.Status };

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    query: ?Text,
    rows: []const Row,
    sources: Freshness,
    warnings: []const cache.Warning,
    problem: ?Text,

    /// 77 when only a credential is missing, 1 for any other problem.
    pub fn code(r: Report) u8 {
        const err = r.problem orelse return 0;
        return if (eq(u8, err, "MissingCredential")) 77 else 1;
    }

    /// The versioned envelope scripts read; `models` holds the selected rows and columns.
    pub fn writeJson(r: Report, w: *Io.Writer, rows: anytype) !void {
        try std.json.Stringify.value(.{
            .version = 1,
            .query = r.query,
            .sources = r.sources,
            .models = rows,
            .warnings = r.warnings,
            .@"error" = r.problem,
        }, .{}, w);
        try w.writeByte('\n');
    }

    /// Freshness of both sources and any cache warnings, one per line.
    pub fn writeSources(r: Report, w: *Io.Writer) !void {
        inline for (.{ "gateway", "aa" }) |name| {
            const st = @field(r.sources, name);
            try w.print("{s}={t} age_s={?d} fetched_at={?d} refresh_failed={} reason={s}\n", .{ name, st.state, st.age_s, st.fetched_at, st.refresh_failed, label(st.reason) });
        }
        for (r.warnings) |warn| try w.print("warning: {t}\n", .{warn});
    }
};

/// Borrows cfg and q. Release the collected rows with report.arena.deinit().
pub fn report(gpa: A, io: Io, gateway: auth.Gateway, q: Query, user_agent: Text) !Report {
    const cfg = gateway.cfg;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const res = try collect(gpa, a, io, .{
        .path = cfg.cache_dir,
        .base = cfg.urls.base,
        .api = cfg.api,
        .headers = cfg.settings.extra_headers,
        .user_agent = user_agent,
        .settings = &cfg.settings,
        .gateway_key = gateway.credential.key,
        .aa_key = gateway.aa_key,
        .query = q,
        .directory = cfg.directory,
    });
    const rows = try listRows(a, cfg.directory, res, &cfg.settings);
    const sources: Freshness = .{ .gateway = res.gateway_status, .aa = res.aa_status };
    const problem: ?Text = if (rows.len != 0 or (q.id == null and res.gateway.list != null))
        null
    else if (q.offline)
        "OfflineMiss"
    else if (sources.gateway.reason == .detail_unavailable)
        "ModelNotFound"
    else if (sources.gateway.reason != .missing_key)
        "CatalogUnavailable"
    else if (cache.fresh(res.now, res.gateway.listTime(), cache.gateway_ttl))
        "ModelNotFound"
    else
        "MissingCredential";
    return .{ .arena = arena, .query = q.id, .rows = rows, .sources = sources, .warnings = res.warnings, .problem = problem };
}

test "AA exact families, non-reasoning alias, conflicts, duplicates and support" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const index = try indexAA(a, &.{
        .{ .slug = "gpt-6-1-sol-mini", .name = "Sol Mini" },
        .{ .slug = "gpt-6-1-sol-mini-high", .name = "Sol Mini (High)" },
        .{ .slug = "gpt-6-1-sol-preview", .name = "Sol Preview" },
        .{ .slug = "gpt-6-1-terra-non-reasoning", .name = "GPT-6.1 Terra" },
        .{ .slug = "gpt-6-3-astra", .name = "Astra (Max)", .iq = 64 },
        .{ .slug = "gpt-6-3-astra", .name = "Astra (Max)", .iq = 64 },
        .{ .slug = "gpt-6-3-astra-low", .name = "Astra (Low)", .iq = 43 },
        .{ .slug = "gpt-6-3-astra-high", .name = "Astra (LOW)" },
        .{ .slug = "gpt-6-3-sol", .name = "Sol" },
        .{ .slug = "gpt-6-3-sol-ultra", .name = "Sol" },
        .{ .slug = "other", .name = "Other (Max) Preview" },
        .{ .slug = "other-low", .name = "Other (Low)", .iq = 1 },
        .{ .slug = "other-low", .name = "Other (Low)", .iq = 2 },
        .{ .slug = "cross", .name = "Cross", .creator = "one" },
        .{ .slug = "cross-none", .name = "Cross (None)", .creator = "two" },
    });
    try t.expectEqual(0, (try match(a, index, "gpt-6-1-sol", .{})).variants.len);
    const terra = try match(a, index, "gpt-6-1-terra", .{});
    try t.expectEqual(1, terra.variants.len);
    try t.expect(terra.variants[0].level == .none and terra.variants[0].supported == null);
    try t.expect(namedLevel("Terra (Non-reasoning)") == .none);
    var buf: [256]u8 = undefined;
    const astra = try match(a, index, family(.{}, "GPT-6.3-Astra", &buf).?, .{ .efforts = &.{.low} });
    try t.expect(astra.conflict and !astra.ambiguous);
    try t.expectEqual(2, astra.variants.len);
    try t.expect(astra.variants[0].level == .low and astra.variants[0].supported.?);
    try t.expect(astra.variants[1].level == .max and !astra.variants[1].supported.?);
    try t.expect(family(.{}, "vendor/gpt-6.3-astra", &buf) == null);
    const other = try match(a, index, "other", .{});
    try t.expect(other.ambiguous and other.variants.len == 3 and other.variants[2].level == null);
    try t.expect((try match(a, index, "cross", .{})).ambiguous);
    const sol = try match(a, index, "gpt-6-3-sol", .{});
    try t.expect(sol.variants.len == 2 and !sol.ambiguous);
    try t.expect(sol.variants[0].level == .ultra and sol.variants[1].level == null);
}
