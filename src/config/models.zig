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
pub const Query = struct { id: ?Text = null, json: bool = false, offline: bool = false, refresh: bool = false };
pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };
const Api = enum { responses, chat_completions, messages, unknown };
const Source = enum { user, project };
const Sources = struct { aa_slug: ?Source = null, context_window: ?Source = null, context_budget: ?Source = null, efforts: ?Source = null, default_effort: ?Source = null, api: ?Source = null, notes: ?Source = null };
pub const Entry = struct {
    aa_slug: ?Text = null,
    context_window: ?u64 = null,
    context_budget: ?Budget = null,
    efforts: ?[]const Effort = null,
    default_effort: ?Effort = null,
    api: ?Api = null,
    notes: ?Text = null,
    field_sources: Sources = .{},

    fn supports(e: Entry, level: Effort) ?bool {
        return std.mem.findScalar(Effort, e.efforts orelse return null, level) != null;
    }
    pub fn select(e: Entry, level: ?Text) !Text {
        if (e.api) |api| if (api != .unknown and api != .responses) return error.UnsupportedApi;
        const selected = if (level) |v| std.meta.stringToEnum(Effort, v) orelse return error.InvalidConfig else e.default_effort orelse Effort.medium;
        if (!(e.supports(selected) orelse true)) return if (level == null) error.EffortRequired else error.UnsupportedEffort;
        return @tagName(selected);
    }
};
pub const Directory = std.StringHashMapUnmanaged(Entry);

pub fn clean(value: Text, max: usize) bool {
    if (value.len > max) return false;
    var it = (std.unicode.Utf8View.init(value) catch return false).iterator();
    while (it.nextCodepoint()) |cp| if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) return false;
    return true;
}
pub fn validId(id: Text) bool {
    return id.len != 0 and clean(id, 256) and std.mem.findScalar(u8, id, ' ') == null and !eq(u8, id, ".") and !eq(u8, id, "..");
}
fn validSlug(s: Text) bool {
    if (s.len == 0 or s.len > 160 or s[0] == '-' or s[s.len - 1] == '-' or std.mem.find(u8, s, "--") != null) return false;
    for (s) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return true;
}
fn effort(v: Value) !Effort {
    if (v != .string) return error.InvalidEffort;
    return std.meta.stringToEnum(Effort, v.string) orelse error.InvalidEffort;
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
            .notes => e.notes = if (v == .string and clean(v.string, 1024)) v.string else return error.InvalidNotes,
        }
        switch (key) {
            inline else => |k| @field(e.field_sources, @tagName(k)) = source,
        }
    }
}
fn loadFile(a: A, io: Io, project: Io.Dir, path: Text, source: Source, dir: *Directory) !void {
    const d = try files.directory(io, project, path, false);
    defer d.close(io);
    const access: files.Access = if (source == .user) .user else .project;
    const raw = try files.read(a, io, d, "models.json", access, 256 * 1024);
    try files.checkDir(io, d, access);
    const root = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false });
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
pub fn loadDirectory(a: A, io: Io, project: Io.Dir, user: ?Text) !Directory {
    var dir: Directory = .empty;
    for ([_]Source{ .user, .project }) |source| {
        loadFile(a, io, project, if (source == .user) user orelse continue else ".hanu", source, &dir) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return err,
            else => return error.InvalidModelsCatalog,
        };
    }
    var it = dir.valueIterator();
    while (it.next()) |e| if (e.default_effort) |level| if (!(e.supports(level) orelse true)) return error.InvalidModelsCatalog;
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
pub fn hasCandidate(dir: Directory, g: cache.Gateway, target: ?Text) bool {
    var buf: [256]u8 = undefined;
    if (target) |id| return (dir.contains(id) or g.timestamp(id) != null) and family(dir.get(id) orelse .{}, id, &buf) != null;
    var it = dir.iterator();
    while (it.next()) |kv| if (family(kv.value_ptr.*, kv.key_ptr.*, &buf) != null) return true;
    if (g.list) |list| for (list.rows) |row| {
        if (family(dir.get(row.id) orelse .{}, row.id, &buf) != null) return true;
    };
    for (g.details) |d| if (family(dir.get(d.id) orelse .{}, d.id, &buf) != null) return true;
    return false;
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
const Match = struct { variants: []const Matched = &.{}, conflict: bool = false, ambiguous: bool = false };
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
            try rows.append(a, .{ .level = level, .supported = if (level) |v| entry.supports(v) else null, .metrics = row });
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
const Row = struct {
    id: Text,
    availability: enum { listed, detail, stale, configured_only, not_listed },
    owned_by: ?Text,
    created: ?u64,
    api: ?Api,
    context_window: ?u64,
    context_budget: ?Value,
    efforts: ?[]const Effort,
    default_effort: ?Effort,
    notes: ?Text,
    field_sources: Sources,
    aa_slug: ?Text,
    match_source: enum { disabled, manual, normalized, unmatched, unavailable },
    variants: []const Matched,
    conflict: bool,
    ambiguous: bool,
};
fn budgetNumber(a: A, b: Budget) !Value {
    return .{ .number_string = switch (b) {
        .tokens => |n| try a.print("{d}", .{n}),
        .off => "0",
        .ratio => |r| try a.print("0.{s}", .{r}),
    } };
}
fn listRows(a: A, dir: Directory, res: cache.Result, target: ?Text, now: i64) ![]const Row {
    var known: std.StringArrayHashMapUnmanaged(Observation) = .empty;
    var ids = dir.keyIterator();
    while (ids.next()) |id| try known.put(a, id.*, .{});
    if (res.gateway.list) |list| for (list.rows) |item| {
        try known.put(a, item.id, .{ .row = item, .at = list.fetched_at });
    };
    for (res.gateway.details) |d| try known.put(a, d.id, .{ .row = d.row, .at = d.fetched_at, .detail = true });
    const index = try indexAA(a, res.aa.variants);
    var rows: std.ArrayList(Row) = .empty;
    for (known.keys(), known.values()) |id, observed| {
        if (target) |name| if (!eq(u8, name, id)) continue;
        const e = dir.get(id) orelse Entry{};
        var buf: [256]u8 = undefined;
        const key = if (family(e, id, &buf)) |k| try a.dupe(u8, k) else null;
        const m = if (key) |k| try match(a, index, k, e) else Match{};
        try rows.append(a, .{
            .id = id,
            .availability = if (observed.row == null) (if (res.gateway.list != null and res.gateway_status.state == .fresh) .not_listed else .configured_only) else if (!cache.fresh(now, observed.at, cache.gateway_ttl)) .stale else if (observed.detail) .detail else .listed,
            .owned_by = if (observed.row) |r| r.owned_by else null,
            .created = if (observed.row) |r| r.created else null,
            .api = e.api,
            .context_window = e.context_window,
            .context_budget = if (e.context_budget) |b| try budgetNumber(a, b) else null,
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
fn display(w: *Io.Writer, row: Row, detail: bool) !void {
    try w.print("{s}  {t}  api={s} window=", .{ row.id, row.availability, label(row.api) });
    if (row.context_window) |v| try w.print("{d}", .{v}) else try w.writeByte('?');
    try w.writeAll(" efforts=");
    if (row.efforts) |set| {
        for (set, 0..) |v, i| try w.print("{s}{t}", .{ if (i == 0) "" else ",", v });
    } else try w.writeByte('?');
    try w.print(" default={s} AA={d}{s}{s}\n", .{ label(row.default_effort), row.variants.len, if (row.conflict) " conflict" else "", if (row.ambiguous) " ambiguous" else "" });
    if (!detail) return;
    try w.print("  owner={s} family={s} ({t}) budget=", .{ row.owned_by orelse "?", row.aa_slug orelse "?", row.match_source });
    if (row.context_budget) |b| try std.json.Stringify.value(b, .{}, w) else try w.writeByte('?');
    try w.print("\n  sources={f}\n", .{std.json.fmt(row.field_sources, .{ .emit_null_optional_fields = false })});
    if (row.notes) |notes| try w.print("  {s}\n", .{notes});
    if (row.variants.len != 0) try w.writeAll("  AA benchmark (not billing): level supported IQ Eng Coding Agentic USD/task in out hit write (USD/M) tok/s TTFT-s first-answer-s slug\n");
    for (row.variants) |v| {
        const r = v.metrics;
        try w.print("  {s} {s}", .{ label(v.level), if (v.supported) |b| if (b) "yes" else "no" else "?" });
        for ([_]?f64{ r.iq, r.engineering, r.coding, r.agentic, r.usd_per_task, r.input, r.output, r.cache_hit, r.cache_write, r.tokens_per_s, r.ttft_s, r.first_answer_s }) |n| try metric(w, n);
        try w.print(" {s} {s}{s}\n", .{ r.slug, r.creator orelse "?", if (v.ambiguous) " ambiguous" else "" });
    }
}
pub fn run(a: A, io: Io, cfg: config.Config, env: *const std.process.Environ.Map, q: Query, w: *Io.Writer) !u8 {
    const now = @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000);
    const res = try cache.collect(a, io, .{
        .path = cfg.cache_dir,
        .base = std.mem.cutSuffix(u8, cfg.urls.http, "/responses").?,
        .headers = cfg.settings.extra_headers,
        .aa_url = catalog.aa_url,
        .gateway_key = if (q.offline) "" else env.get(cfg.settings.api_key_env) orelse "",
        .aa_key = if (q.offline) "" else env.get(cfg.settings.aa_api_key_env) orelse "",
        .query = q,
        .directory = cfg.directory,
        .now = now,
    });
    const rows = try listRows(a, cfg.directory, res, q.id, now);
    const sources = .{ .gateway = res.gateway_status, .aa = res.aa_status };
    const problem: ?Text = if (rows.len != 0 or (q.id == null and res.gateway.list != null)) null else if (q.offline) "OfflineMiss" else if (res.gateway_status.reason == .detail_unavailable or res.gateway.list != null) "ModelNotFound" else if (res.gateway_status.reason == .missing_key) "MissingCredential" else "CatalogUnavailable";
    if (q.json) {
        try std.json.Stringify.value(.{ .version = 1, .query = q.id, .sources = sources, .models = rows, .warnings = res.warnings, .@"error" = problem }, .{}, w);
        try w.writeByte('\n');
    } else {
        try w.print("gateway={t} AA={t}\n", .{ sources.gateway.state, sources.aa.state });
        inline for (.{ "gateway", "aa" }) |name| if (@field(sources, name).reason) |r| try w.print("{s}: {t}\n", .{ name, r });
        for (res.warnings) |warn| try w.print("warning: {t}\n", .{warn});
        for (rows) |row| try display(w, row, q.id != null);
        if (problem) |err| try w.print("{s}\n", .{err});
    }
    return if (problem) |err| if (eq(u8, err, "MissingCredential")) 77 else 1 else 0;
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
        .{ .slug = "gpt-6-1-terra-non-reasoning", .name = "GPT-6.1 Terra (Non-reasoning)" },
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
