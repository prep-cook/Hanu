//! Shared request projection, Bash contract and per-attempt results for API codecs.
const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const Blob = m.context.ResolvedBlob;
const eq = std.mem.eql;

pub const Usage = struct {
    input_tokens: u64,
    output_tokens: u64,
    total_tokens: ?u64 = null,
    input_tokens_details: ?struct { cached_tokens: ?u64 = null } = null,
    output_tokens_details: ?struct { reasoning_tokens: u64 = 0 } = null,

    pub fn validate(u: Usage) !void {
        const total = try std.math.add(u64, u.input_tokens, u.output_tokens);
        if ((u.cachedTokens() orelse 0) > u.input_tokens or (u.output_tokens_details != null and u.output_tokens_details.?.reasoning_tokens > u.output_tokens) or (u.total_tokens != null and u.total_tokens.? != total)) return error.InvalidUsage;
    }

    pub fn snapshot(u: Usage) m.MeterSnapshot {
        return .{ .input = u.input_tokens, .cached = u.cachedTokens() orelse 0, .output = u.output_tokens, .context = u.input_tokens };
    }

    pub fn cachedTokens(u: Usage) ?u64 {
        return if (u.input_tokens_details) |d| d.cached_tokens else null;
    }
};

pub const Input = struct {
    producer: ?Producer = null,
    background: []const m.BackgroundResult = &.{},
    history: []const m.context.Row = &.{},
    blobs: []const m.context.ResolvedBlob = &.{},
    messages: []const []const u8 = &.{},
    instructions: []const u8 = "",
    model: []const u8,
    cache_key: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    store: bool = false,
};

pub const FailureCode = enum {
    unknown,
    rate_limit_exceeded,
    server_error,
    overloaded,
    auth_unavailable,
    websocket_connection_limit_reached,
    previous_response_not_found,
};

pub const Complete = struct {
    model: m.ModelTurn,
    blobs: []const m.context.ResolvedBlob,
    /// Null means no valid report, not a report of zero tokens.
    usage: ?Usage,
};
pub const Notice = union(enum) { text: []const u8, reasoning: []const u8, ready: m.Call };
// Invalid usage affects accounting, not the provider's failure or retry decision.
pub const FailedUsage = error{InvalidUsage}!?Usage;

pub const Update = union(enum) { ignored, none, notice: Notice, completed: Complete, failed: struct { code: FailureCode, status: u16, incomplete: bool } };

pub const item_limit = 1024;

pub fn countPayload(bytes: *usize, len: usize) !void {
    if (len > 1024 * 1024 or bytes.* + len > 16 * 1024 * 1024) return error.StreamLimit;
    bytes.* += len;
}

pub const bash_description = "Run a shell command and return its bounded output.";

pub const ArgSchema = .{
    .type = "object",
    .properties = .{
        .command = .{ .type = "string" },
        .timeout_s = .{
            .type = "integer",
            .minimum = 1,
            .maximum = 86400,
        },
        .cwd = .{ .type = "string" },
    },
    .required = .{"command"},
    .additionalProperties = false,
};

// Legacy JSON byte arrays can decode to non-UTF-8 slices. Wire text must stay a string.
pub fn wireText(a: A, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return a.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

pub fn rows(a: A, bytes: []const u8, tail: ?usize) ![]const m.context.Row {
    var out: std.ArrayList(m.context.Row) = .empty;
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (out.items.len < (tail orelse std.math.maxInt(usize))) {
        const line = lines.next() orelse break;
        if (line.len != 0) {
            const row = try std.json.parseFromSliceLeaky(m.context.Row, a, line, .{});
            try row.checkSpelling(line);
            try out.append(a, row);
        }
    }
    if (tail) |n| if (n != out.items.len) return error.InvalidContinuation;
    std.mem.reverse(m.context.Row, out.items);
    return out.items;
}

pub fn asCall(a: A, call_id: ?[]const u8, name: ?[]const u8, args: []const u8) !m.Call {
    const id = call_id orelse return error.InvalidCall;
    if (id.len == 0 or id.len > 256 or !eq(u8, name orelse "", "bash")) return error.InvalidCall;
    const command = try std.json.parseFromSliceLeaky(m.CommandSpec, a, args, .{});
    if (command.timeout_s == 0 or command.timeout_s > 86400 or std.mem.findScalar(u8, command.command, 0) != null) return error.InvalidArguments;
    if (command.cwd) |p| if (p.len == 0 or std.mem.findScalar(u8, p, 0) != null) return error.InvalidArguments;
    return .{ .call_id = id, .args = command };
}

// The journal hash covers both producer and payload.
pub const Producer = struct {
    api: []const u8,
    fingerprint: m.BlobHash,

    pub fn init(a: A, api: []const u8, endpoint: []const u8, model: []const u8) !Producer {
        const identity = try std.json.Stringify.valueAlloc(a, .{ api, endpoint, model }, .{});
        return .{ .api = api, .fingerprint = m.BlobHash.of(identity) };
    }

    pub fn bind(p: Producer, a: A, item: anytype) !Blob {
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .version = 1,
            .producer = &p.fingerprint.hex(),
            .item = item,
        }, .{ .emit_null_optional_fields = false });
        return .{ .hash = m.BlobHash.of(bytes), .bytes = bytes };
    }

    /// A foreign item stays in the session but does not enter this request.
    pub fn resolve(p: Producer, a: A, ref: []const u8, blobs: []const Blob) !?std.json.Value {
        const hash = m.BlobHash.parse(ref) catch return error.PrivateHistoryMismatch;
        const bytes = for (blobs) |b| {
            if (hash.eql(b.hash)) break b.bytes;
        } else return error.PrivateHistoryMismatch;

        const value = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.PrivateHistoryMismatch,
        };
        if (value != .object) return error.PrivateHistoryMismatch;
        const obj = value.object;
        const version = obj.get("version") orelse {
            // Only Responses wrote bare items.
            if (obj.contains("producer")) return error.PrivateHistoryMismatch;
            return if (std.mem.eql(u8, p.api, "responses")) value else null;
        };
        if (version != .integer or version.integer != 1) return error.PrivateHistoryMismatch;
        const producer = obj.get("producer") orelse return error.PrivateHistoryMismatch;
        if (producer != .string) return error.PrivateHistoryMismatch;
        const fingerprint = m.BlobHash.parse(producer.string) catch return error.PrivateHistoryMismatch;
        const item = obj.get("item") orelse return error.PrivateHistoryMismatch;
        return if (fingerprint.eql(p.fingerprint)) item else null;
    }
};

test "private replay omits foreign items and treats legacy items as Responses" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const responses = try Producer.init(a, "responses", "https://example.org", "m");
    const other = try Producer.init(a, "other", "https://example.org", "m");
    const item = .{ .text = "private" };
    const bound = try responses.bind(a, item);
    try t.expect(!bound.hash.eql((try other.bind(a, item)).hash));
    const foreign = try other.resolve(a, &bound.hash.hex(), &.{bound});
    try t.expect(foreign == null);

    const raw = try std.json.Stringify.valueAlloc(a, item, .{});
    const legacy: Blob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    const own = try responses.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expectEqualStrings("private", own.?.object.get("text").?.string);
    const omitted = try other.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expect(omitted == null);
}

test "private replay rejects malformed refs and bindings even on another API" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const other = try Producer.init(a, "other", "https://example.org", "m");
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, "bad", &.{}));
    const raw =
        \\{"version":1,"producer":"not a fingerprint","item":{}}
    ;
    const damaged: Blob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, &damaged.hash.hex(), &.{damaged}));
}
