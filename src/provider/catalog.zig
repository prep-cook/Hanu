//! One-shot catalog GETs. No Responses session, transport fallbacks, cache, or environment.

const std = @import("std");
const transport = @import("transport.zig");
const segment = @import("segment.zig");
const A = std.mem.Allocator;
const Io = std.Io;

const Text = []const u8;
const V = std.json.Value;
const eq = std.mem.eql;
pub const aa_url = "https://artificialanalysis.ai/api/v2/language/models/free";

pub const Model = struct {
    id: Text,
    object: ?Text = null,
    created: ?u64 = null,
    owned_by: ?Text = null,
    max_input_tokens: ?u64 = null,
    max_tokens: ?u64 = null,
};

pub const Variant = struct {
    slug: Text,
    name: Text,
    creator: ?Text = null,
    release_date: ?Text = null,
    iq: ?f64 = null,
    engineering: ?f64 = null,
    coding: ?f64 = null,
    agentic: ?f64 = null,
    usd_per_task: ?f64 = null,
    input: ?f64 = null,
    output: ?f64 = null,
    cache_hit: ?f64 = null,
    cache_write: ?f64 = null,
    tokens_per_s: ?f64 = null,
    ttft_s: ?f64 = null,
    first_answer_s: ?f64 = null,
};

pub const Dataset = struct { pages: u8, variants: []const Variant };
pub const Failure = struct { status: u16 = 0, retry_at: ?i64 = null };

pub const GatewayAuth = struct { api: transport.Api, key: Text, headers: []const std.http.Header };

const Request = struct {
    url: Text,
    limit: usize,
    user_agent: Text,
    credential: union(enum) { aa: Text, gateway: GatewayAuth },
};

pub fn validateKey(key: Text) error{InvalidCredential}!void {
    if (key.len == 0 or key.len > 8192) return error.InvalidCredential;
    for (key) |b| if (b < 33 or b >= 127) return error.InvalidCredential;
}

fn get(a: A, io: Io, req: Request, failure: *Failure) !Text {
    var client: std.http.Client = .{ .io = io, .allocator = std.heap.page_allocator };
    defer client.deinit();
    const key = switch (req.credential) {
        .aa => |v| v,
        .gateway => |v| v.key,
    };
    try validateKey(key);
    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.append(a, .{ .name = "Accept", .value = "application/json" });
    var agent = req.user_agent;
    switch (req.credential) {
        .aa => try headers.append(a, .{ .name = "x-api-key", .value = key }),
        .gateway => |v| {
            for (v.headers) |h| try transport.validateHeader(h);
            agent = try transport.appendExtraHeaders(a, &headers, v.headers, agent);
            try v.api.appendAuth(a, &headers, key);
            if (v.api == .messages) try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
        },
    }
    var r = try client.request(.GET, try std.Uri.parse(req.url), .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .{ .override = "identity" }, .user_agent = .{ .override = agent } },
        .extra_headers = headers.items,
    });
    defer r.deinit();
    try r.sendBodiless();
    var resp = try r.receiveHead(&.{});
    if (resp.head.status != .ok) {
        failure.status = @backingInt(resp.head.status);
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "Retry-After")) {
            const now = @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000);
            if (segment.retryAfter(h.value, now, 86400000)) |ms| failure.retry_at = now + @max(60, ms / 1000);
        };
        return error.HttpStatus;
    }
    var mime = std.mem.splitScalar(u8, resp.head.content_type orelse return error.InvalidResponse, ';');
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, mime.first(), " \t"), "application/json") or resp.head.content_encoding != .identity) return error.InvalidResponse;
    // A socket EOF can also end allocRemaining before a fixed-length body is complete.
    const length = if (resp.head.transfer_encoding == .none) resp.head.content_length else null;
    if (length) |n| if (n > req.limit) return error.ResponseTooLarge;
    var buf: [8192]u8 = undefined;
    const bytes = try resp.reader(&buf).allocRemaining(a, .limited(req.limit));
    if (length) |n| if (bytes.len != n) return error.TruncatedResponse;
    return bytes;
}

fn bounded(a: A, io: Io, req: Request, failure: *Failure, ms: i64) !Text {
    if (ms <= 0) return error.Timeout;
    const Event = union(enum) { body: anyerror!Text, timeout: Io.Cancelable!void };
    var storage: [2]Event = undefined;
    var race = Io.Select(Event).init(io, &storage);
    defer race.cancelDiscard();
    try race.concurrent(.body, get, .{ a, io, req, failure });
    try race.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
    return switch (try race.await()) {
        .body => |b| try b,
        .timeout => |result| {
            try result;
            return error.Timeout;
        },
    };
}

fn parseObject(a: A, bytes: Text) !V {
    const value = try std.json.parseFromSliceLeaky(V, a, bytes, .{});
    if (value != .object) return error.InvalidResponse;
    return value;
}

fn field(v: V, k: Text) V {
    if (v != .object) return .null;
    return v.object.get(k) orelse .null;
}

fn number(v: V) !?f64 {
    const x: f64 = switch (v) {
        .null => return null,
        .integer => |i| @floatFromInt(i),
        .float => |n| n,
        else => return error.InvalidNumber,
    };
    if (x < 0 or !std.math.isFinite(x)) return error.InvalidNumber;
    return x;
}

pub fn clean(value: Text, max: usize) bool {
    if (value.len > max) return false;
    var it = (std.unicode.Utf8View.init(value) catch return false).iterator();
    while (it.nextCodepoint()) |cp| if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) return false;
    return true;
}

pub fn validId(id: Text) bool {
    if (id.len == 0 or id.len > 256 or eq(u8, id, ".") or eq(u8, id, "..")) return false;
    var it = (std.unicode.Utf8View.init(id) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...32, 127...0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => return false,
        else => {},
    };
    return true;
}

const Secrets = @import("common.zig").Secrets;

fn text(a: A, v: V, secrets: Secrets, max: usize) !?Text {
    if (v == .null) return null;
    if (v != .string or !clean(v.string, max) or secrets.reflected(v.string)) return error.InvalidField;
    return try a.dupe(u8, v.string);
}

fn unsigned(v: V) !?u64 {
    return switch (v) {
        .null => null,
        .integer => |i| if (i >= 0) @intCast(i) else error.InvalidField,
        else => error.InvalidField,
    };
}

fn model(a: A, v: V, auth: GatewayAuth) !Model {
    const secrets: Secrets = .{ .key = auth.key, .headers = auth.headers };
    const id = try text(a, field(v, "id"), secrets, 256) orelse return error.MissingId;
    if (!validId(id)) return error.InvalidId;
    return .{
        .id = id,
        .object = try text(a, field(v, "object"), secrets, 64),
        .owned_by = try text(a, field(v, "owned_by"), secrets, 256),
        .created = try unsigned(field(v, "created")),
        .max_input_tokens = if (auth.api == .messages) try unsigned(field(v, "max_input_tokens")) else null,
        .max_tokens = if (auth.api == .messages) try unsigned(field(v, "max_tokens")) else null,
    };
}

pub fn gateway(a: A, io: Io, base: Text, id: ?Text, auth: GatewayAuth, user_agent: Text, failure: *Failure) ![]const Model {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    const tmp = ar.allocator();
    const url = if (id) |name| try tmp.print("{s}/models/{f}", .{ base, std.fmt.alt(std.Uri.Component{ .raw = name }, .formatEscaped) }) else try tmp.print("{s}/models", .{base});
    const bytes = try bounded(tmp, io, .{
        .url = url,
        .limit = 2 * 1024 * 1024,
        .user_agent = user_agent,
        .credential = .{ .gateway = auth },
    }, failure, 5000);
    const root = try parseObject(tmp, bytes);
    if (id) |name| {
        const rows = try a.alloc(Model, 1);
        rows[0] = try model(a, root, auth);
        if (!eq(u8, rows[0].id, name)) return error.WrongModel;
        return rows;
    }
    const data = field(root, "data");
    if (data != .array or data.array.items.len > 4096) return error.InvalidList;
    if (root.object.get("has_more")) |more| if (more != .bool or more.bool) return error.InvalidList;
    const rows = try a.alloc(Model, data.array.items.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (data.array.items, rows) |v, *row| {
        row.* = try model(a, v, auth);
        if ((try seen.getOrPut(tmp, row.id)).found_existing) return error.DuplicateModel;
    }
    return rows;
}

fn object(v: V, name: Text) !V {
    const child = field(v, name);
    return if (child == .null or child == .object) child else error.InvalidField;
}

fn variant(a: A, v: V, secrets: Secrets) !Variant {
    const eval = try object(v, "evaluations");
    const pricing = try object(v, "pricing");
    const perf = try object(v, "performance_v3");
    const cost = try object(try object(v, "artificial_analysis_intelligence_index_cost"), "cost_per_task");
    const slug = try text(a, field(v, "slug"), secrets, 192) orelse return error.MissingSlug;
    const name = try text(a, field(v, "name"), secrets, 512) orelse return error.MissingName;
    if (slug.len == 0 or name.len == 0) return error.InvalidVariant;
    return .{
        .slug = slug,
        .name = name,
        .creator = try text(a, field(try object(v, "model_creator"), "name"), secrets, 256),
        .release_date = try text(a, field(v, "release_date"), secrets, 64),
        .iq = try number(field(eval, "artificial_analysis_intelligence_index")),
        .engineering = try number(field(eval, "artificial_analysis_engineering_index")),
        .coding = try number(field(eval, "artificial_analysis_coding_index")),
        .agentic = try number(field(eval, "artificial_analysis_agentic_index")),
        .usd_per_task = try number(field(cost, "total_cost")),
        .input = try number(field(pricing, "price_1m_input_tokens")),
        .output = try number(field(pricing, "price_1m_output_tokens")),
        .cache_hit = try number(field(pricing, "price_1m_cache_hit_tokens")),
        .cache_write = try number(field(pricing, "price_1m_cache_write_tokens")),
        .tokens_per_s = try number(field(perf, "mean_output_tokens_per_second")),
        .ttft_s = try number(field(perf, "mean_time_to_first_token_seconds")),
        .first_answer_s = try number(field(perf, "mean_time_to_first_answer_token_seconds")),
    };
}

fn count(v: V, max: u16) !u16 {
    if (v != .integer or v.integer <= 0 or v.integer > max) return error.InvalidPagination;
    return @intCast(v.integer);
}

/// No data escapes to the caller until all pages have been checked.
pub fn artificialAnalysis(a: A, io: Io, url: Text, key: Text, user_agent: Text, failure: *Failure) !Dataset {
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 24000;
    var variants: std.ArrayList(Variant) = .empty;
    var nested = false;
    var pages: u16 = 0;
    var size: u16 = 0;
    var remaining: usize = 24 * 1024 * 1024;
    var page_digests: [8][32]u8 = undefined;
    var page: u8 = 1;
    while (page <= 8) : (page += 1) {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        const tmp = ar.allocator();
        const target = try tmp.print("{s}?page={d}", .{ url, page });
        if (remaining == 0) return error.ResponseTooLarge;
        const bytes = try bounded(tmp, io, .{
            .url = target,
            .limit = @min(remaining, 4 * 1024 * 1024),
            .user_agent = user_agent,
            .credential = .{ .aa = key },
        }, failure, @min(8000, deadline - Io.Clock.awake.now(io).toMilliseconds()));
        remaining -= bytes.len;
        const root = try parseObject(tmp, bytes);
        const meta = field(root, "pagination");
        const total = try count(field(meta, "total_pages"), 8);
        const per = try count(field(meta, "page_size"), 250);
        const more = field(meta, "has_more");
        if (page == 1) {
            pages = total;
            size = per;
        }
        if (try count(field(meta, "page"), 8) != page or pages != total or per != size or more != .bool or more.bool != (page < pages)) return error.InvalidPagination;
        var data = field(root, "data");
        if (page == 1) nested = data == .object;
        if ((data == .object) != nested) return error.InvalidPage;
        if (nested) data = field(data, "models");
        if (data != .array or data.array.items.len == 0 or data.array.items.len > size) return error.InvalidPage;
        // Some proxies repeat page 1 with updated pagination. Do not publish a partial dataset.
        const start = variants.items.len;
        for (data.array.items) |v| try variants.append(a, try variant(a, v, .{ .key = key }));
        const digest = &page_digests[page - 1];
        std.crypto.hash.sha2.Sha256.hash(try std.json.Stringify.valueAlloc(tmp, variants.items[start..], .{}), digest, .{});
        for (page_digests[0 .. page - 1]) |prior| if (eq(u8, &prior, digest)) return error.RepeatedPage;
        if (Io.Clock.awake.now(io).toMilliseconds() > deadline) return error.Timeout;
        if (!more.bool) return .{ .pages = page, .variants = variants.items };
    }
    return error.InvalidPagination;
}
