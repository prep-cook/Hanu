//! Static capabilities are local assertions. Remote observations never participate in startup.

const std = @import("std");
const config = @import("config.zig");
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const Value = std.json.Value;
const Budget = config.SoftBudget;
const Price = @import("hanu_model").Price;

pub const Query = struct {
    id: ?Text = null,
    offline: bool = false,
    refresh: bool = false,
};

pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };
const transport = @import("hanu_provider").transport;
const Api = enum { responses, chat_completions, messages, unknown };
const Source = enum { user, project };

const Sources = struct {
    aa_slug: ?Source = null,
    context_window: ?Source = null,
    context_budget: ?Source = null,
    price: ?Source = null,
    efforts: ?Source = null,
    default_effort: ?Source = null,
    api: ?Source = null,
    profile: ?Source = null,
    notes: ?Source = null,
};

pub const Entry = struct {
    aa_slug: ?Text = null,
    context_window: ?u64 = null,
    context_budget: ?Budget = null,
    price: ?Price = null,
    efforts: ?[]const Effort = null,
    default_effort: ?Effort = null,
    api: ?Api = null,
    profile: ?transport.Profile = null,
    notes: ?Text = null,
    field_sources: Sources = .{},

    fn validEffort(e: Entry, level: Effort) bool {
        return e.api != .chat_completions or level == .low or level == .high or level == .max;
    }

    fn supports(e: Entry, level: Effort) ?bool {
        if (!e.validEffort(level)) return false;
        return std.mem.findScalar(Effort, e.efforts orelse return null, level) != null;
    }

    pub fn select(e: Entry, level: ?Text) !struct { api: transport.Api, effort: Text } {
        const api: transport.Api = switch (e.api orelse .unknown) {
            .unknown, .responses => .responses,
            .chat_completions => .{ .chat_completions = e.profile.? },
            .messages => return error.UnsupportedApi,
        };
        const fallback: Effort = if (e.api == .chat_completions) .high else .medium;
        const selected = if (level) |v| std.meta.stringToEnum(Effort, v) orelse return error.InvalidConfig else e.default_effort orelse fallback;
        if (!(e.supports(selected) orelse true)) {
            if (level != null) return error.UnsupportedEffort;
            std.log.warn("EffortRequired: choose --effort from {f}", .{std.json.fmt(e.efforts.?, .{})});
            return error.EffortRequired;
        }
        return .{ .api = api, .effort = @tagName(selected) };
    }
};

pub const Directory = std.StringHashMapUnmanaged(Entry);

pub const validId = catalog.validId;

fn validSlug(s: Text) bool {
    if (s.len == 0 or s.len > 160 or s[0] == '-' or s[s.len - 1] == '-' or std.mem.find(u8, s, "--") != null) return false;
    for (s) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return true;
}

fn effort(v: Value) !Effort {
    if (v != .string) return error.InvalidEffort;
    return std.meta.stringToEnum(Effort, v.string) orelse error.InvalidEffort;
}

fn rate(v: Value) !u64 {
    if (v != .number_string) return error.InvalidPrice;
    const whole, const decimal = std.mem.cutScalar(u8, v.number_string, '.') orelse .{ v.number_string, "" };
    const fraction = std.mem.trimEnd(u8, decimal, "0");
    if (whole[0] == '-' or fraction.len > 9) return error.InvalidPrice;
    const units = try std.math.mul(u64, try std.fmt.parseUnsigned(u64, whole, 10), Price.scale);
    if (fraction.len == 0) return units;
    const subunits = try std.fmt.parseUnsigned(u64, fraction, 10) * std.math.pow(u64, 10, 9 - fraction.len);
    return std.math.add(u64, units, subunits);
}

fn prices(v: Value) !Price {
    if (v != .object) return error.InvalidPrice;
    var p: Price = .{
        .input = try rate(v.object.get("input") orelse return error.InvalidPrice),
        .output = try rate(v.object.get("output") orelse return error.InvalidPrice),
    };
    var fields: usize = 2;
    inline for (.{ "cached_input", "cache_write" }) |key| {
        if (v.object.get(key)) |value| {
            @field(p, key) = try rate(value);
            fields += 1;
        }
    }
    if (v.object.count() != fields) return error.InvalidPrice;
    return p;
}

fn overlay(a: A, e: *Entry, obj: Value, source: Source) !void {
    if (obj != .object) return error.InvalidModel;
    var fields = obj.object.iterator();
    while (fields.next()) |pair| {
        const v = pair.value_ptr.*;
        const key = std.meta.stringToEnum(std.meta.FieldEnum(Sources), pair.key_ptr.*) orelse return error.InvalidField;
        switch (key) {
            .aa_slug => e.aa_slug = if (v == .null) null else if (v == .string and validSlug(v.string)) v.string else return error.InvalidSlug,
            .context_window => e.context_window = if (v == .number_string) try std.fmt.parseUnsigned(u64, v.number_string, 10) else return error.InvalidWindow,
            .context_budget => e.context_budget = if (v == .number_string) try Budget.parse(v.number_string) else return error.InvalidBudget,
            .price => e.price = try prices(v),
            .efforts => {
                if (v != .array or v.array.items.len == 0 or v.array.items.len > 7) return error.InvalidEffort;
                const set = try a.alloc(Effort, v.array.items.len);
                for (v.array.items, 0..) |level, i| {
                    set[i] = try effort(level);
                    if (std.mem.findScalar(Effort, set[0..i], set[i]) != null) return error.DuplicateEffort;
                }
                e.efforts = set;
            },
            .default_effort => e.default_effort = try effort(v),
            .api => e.api = if (v == .string) std.meta.stringToEnum(Api, v.string) orelse return error.InvalidApi else return error.InvalidApi,
            .profile => e.profile = if (v == .string) std.meta.stringToEnum(transport.Profile, v.string) orelse return error.InvalidProfile else return error.InvalidProfile,
            .notes => e.notes = if (v == .string and catalog.clean(v.string, 1024)) v.string else return error.InvalidNotes,
        }
        switch (key) {
            inline else => |k| @field(e.field_sources, @tagName(k)) = source,
        }
    }
}

fn loadFile(a: A, io: Io, project: Io.Dir, path: files.Path, source: Source, dir: *Directory) !void {
    const d = try files.directory(io, project, path, false);
    defer d.close(io);
    const access: files.Access = if (source == .user) .user else .project;
    const raw = try files.read(a, io, d, "models.json", access, 256 * 1024);
    try files.checkDir(io, d, access);
    const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .@"error" });
    if (root != .object or root.object.count() != 2) return error.InvalidSchema;
    const version = root.object.get("version") orelse return error.InvalidSchema;
    const entries = root.object.get("models") orelse return error.InvalidSchema;
    if (version != .number_string or !eq(u8, version.number_string, "1") or entries != .object or entries.object.count() > 1024) return error.InvalidSchema;
    var it = entries.object.iterator();
    while (it.next()) |p| {
        if (!validId(p.key_ptr.*)) return error.InvalidId;
        const stored = try dir.getOrPut(a, p.key_ptr.*);
        if (!stored.found_existing) stored.value_ptr.* = .{};
        try overlay(a, stored.value_ptr, p.value_ptr.*, source);
    }
}

pub fn loadDirectory(a: A, io: Io, project: Io.Dir, user: ?files.Path) !Directory {
    var dir: Directory = .empty;
    for ([_]Source{ .user, .project }) |source| {
        loadFile(a, io, project, if (source == .user) user orelse continue else .{ .relative = ".hanu" }, source, &dir) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return err,
            else => return error.InvalidModelsCatalog,
        };
    }
    var it = dir.valueIterator();
    while (it.next()) |e| {
        if ((e.api == .chat_completions) != (e.profile != null)) return error.InvalidModelsCatalog;
        for (e.efforts orelse &.{}) |level| if (!e.validEffort(level)) return error.InvalidModelsCatalog;
        if (e.default_effort) |level| if (!(e.supports(level) orelse true)) return error.InvalidModelsCatalog;
    }
    return dir;
}

const catalog = @import("hanu_provider").catalog;
const cache = @import("cache.zig");

fn family(entry: Entry, id: Text, buf: *[256]u8) ?Text {
    if (entry.field_sources.aa_slug != null) return entry.aa_slug;
    if (id.len > buf.len) return null;
    for (id, 0..) |b, i| buf[i] = if (b == '.') '-' else std.ascii.toLower(b);
    return if (validSlug(buf[0..id.len])) buf[0..id.len] else null;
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
    var counts: [8]u16 = @splat(0);
    var creator: ?Text = null;
    var different_creators = false;
    // Exact lookups only. Never strip a supposed model or effort suffix from the gateway ID.
    for ([_]Text{ "", "none", "minimal", "low", "medium", "high", "xhigh", "max", "non-reasoning" }) |suffix| {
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
            counts[if (level) |v| @backingInt(v) else 7] += 1;
            try rows.append(a, .{
                .level = level,
                .supported = if (level) |v| entry.supports(v) else null,
                .metrics = row,
            });
        }
    }
    for (rows.items) |*row| {
        row.ambiguous = different_creators or counts[if (row.level) |v| @backingInt(v) else 7] > 1;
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
    api: ?Api,
    profile: ?transport.Profile,
    context_window: ?u64,
    context_budget: ?Value,
    price: ?Price,
    efforts: ?[]const Effort,
    default_effort: ?Effort,
    notes: ?Text,
    field_sources: Sources,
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

fn budgetNumber(a: A, b: Budget) !Value {
    return .{ .number_string = switch (b) {
        .tokens => |n| try a.print("{d}", .{n}),
        .off => "0",
        .ratio => |r| try a.print("0.{s}", .{r}),
    } };
}

fn listRows(a: A, dir: Directory, res: Result) ![]const Row {
    const known = res.known;
    const now = res.now;
    const index = try indexAA(a, res.aa.variants);
    var rows: std.ArrayList(Row) = .empty;
    for (known.keys(), known.values()) |id, observed| {
        const e = dir.get(id) orelse Entry{};
        var buf: [256]u8 = undefined;
        const key = if (family(e, id, &buf)) |k| try a.dupe(u8, k) else null;
        const m = if (key) |k| try match(a, index, k, e) else Match{};
        try rows.append(a, .{
            .id = id,
            .availability = if (observed.row == null) (if (cache.fresh(now, res.gateway.listTime(), cache.gateway_ttl)) .not_listed else .configured_only) else if (!cache.fresh(now, observed.at, cache.gateway_ttl)) .stale else if (observed.detail) .detail else .listed,
            .owned_by = if (observed.row) |r| r.owned_by else null,
            .created = if (observed.row) |r| r.created else null,
            .api = e.api,
            .profile = e.profile,
            .context_window = e.context_window,
            .context_budget = if (e.context_budget) |b| try budgetNumber(a, b) else null,
            .price = e.price,
            .efforts = e.efforts,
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

fn metric(w: *Io.Writer, n: ?f64) !void {
    if (n) |v| try w.print(" {d}", .{v}) else try w.writeAll(" ?");
}

/// The AA benchmark rows behind one model, as `hanu model show` prints them.
pub fn writeBenchmarks(w: *Io.Writer, row: Row) !void {
    if (row.variants.len == 0) return;
    try w.writeAll("AA benchmark (not billing): level supported IQ Eng Coding Agentic USD/task in out hit write (USD/M) tok/s TTFT-s first-answer-s slug\n");
    for (row.variants) |v| {
        const r = v.metrics;
        try w.print("  {s} {s}", .{ label(v.level), if (v.supported) |b| if (b) "yes" else "no" else "?" });
        for ([_]?f64{ r.iq, r.engineering, r.coding, r.agentic, r.usd_per_task, r.input, r.output, r.cache_hit, r.cache_write, r.tokens_per_s, r.ttft_s, r.first_answer_s }) |n| try metric(w, n);
        try w.print(" {s} {s}{s}\n", .{ r.slug, r.creator orelse "?", if (v.ambiguous) " ambiguous" else "" });
    }
}

pub const Input = struct {
    path: ?files.Path,
    base: Text,
    headers: []const std.http.Header,
    aa_url: Text = catalog.aa_url,
    gateway_key: Text,
    aa_key: Text,
    query: Query,
    directory: Directory,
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
        if (q.id) |id| if (!eq(u8, id, item.id)) continue;
        try known.put(a, item.id, .{ .row = item, .at = list.fetched_at });
    };
    var latest: ?i64 = null;
    for (g.details) |d| {
        if (q.id) |id| if (!eq(u8, id, d.id)) continue;
        if (!preferDetail(now, g.listTime(), d.fetched_at)) continue;
        try known.put(a, d.id, .{ .row = d.row, .at = d.fetched_at, .detail = true });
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

pub fn collect(a: A, io: Io, in: Input) !Result {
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
    const gateway = work.gateway;
    var gr = gateway.reason();
    if (gateway == .get) {
        var failure: catalog.Failure = .{};
        if (catalog.gateway(a, io, in.base, q.id, in.gateway_key, in.headers, &failure)) |rows| {
            const at = seconds(io);
            if (q.id != null) try g.upsert(a, rows[0], at) else g = .{ .base_key = key, .list = .{ .fetched_at = at, .rows = rows } };
            g.reason = null;
            g.retry_at = 0;
            work = try plan(a, in, g, tx.disk.aa, at, blocked);
            dirty = true;
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            if (failure.status == 404 and q.id != null) {
                gr = .detail_unavailable;
            } else {
                cache.failed(&g, seconds(io), failure);
                gr = g.reason;
                dirty = tx.disk.gateway == null or eq(u8, tx.disk.gateway.?.base_key, key);
            }
        }
        if (dirty) tx.disk.gateway = g;
    }
    const aa = &tx.disk.aa;
    var ar = work.aa.reason();
    if (work.aa == .get) {
        var failure: catalog.Failure = .{};
        if (catalog.artificialAnalysis(a, io, in.aa_url, in.aa_key, &failure)) |data| {
            aa.* = .{ .fetched_at = seconds(io), .variants = data.variants, .pages = data.pages };
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            cache.failed(aa, seconds(io), failure);
            ar = aa.reason;
        }
        dirty = true;
    }
    if (dirty) tx.publish(a, io) catch try warnings.append(a, .cache_write_failed);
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

    /// The versioned envelope scripts read; `models` holds whole rows.
    pub fn writeJson(r: Report, w: *Io.Writer) !void {
        try std.json.Stringify.value(.{
            .version = 1,
            .query = r.query,
            .sources = r.sources,
            .models = r.rows,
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

pub fn report(a: A, io: Io, cfg: config.Config, env: *const std.process.Environ.Map, q: Query) !Report {
    const res = try collect(a, io, .{
        .path = cfg.cache_dir,
        .base = cfg.urls.base,
        .headers = cfg.settings.extra_headers,
        .gateway_key = if (q.offline) "" else env.get(cfg.settings.api_key_env) orelse "",
        .aa_key = if (q.offline) "" else env.get(cfg.settings.aa_api_key_env) orelse "",
        .query = q,
        .directory = cfg.directory,
    });
    const rows = try listRows(a, cfg.directory, res);
    const sources: Freshness = .{ .gateway = res.gateway_status, .aa = res.aa_status };
    const problem: ?Text = if (rows.len != 0 or (q.id == null and res.gateway.list != null))
        null
    else if (q.offline)
        "OfflineMiss"
    else if (sources.gateway.reason != .missing_key)
        "CatalogUnavailable"
    else if (cache.fresh(res.now, res.gateway.listTime(), cache.gateway_ttl))
        "ModelNotFound"
    else
        "MissingCredential";
    return .{ .query = q.id, .rows = rows, .sources = sources, .warnings = res.warnings, .problem = problem };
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
}
