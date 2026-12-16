//! Provider-private history. The journal hash covers both producer and payload.
const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const Blob = m.context.ResolvedBlob;

pub const Producer = struct {
    api: []const u8,
    fingerprint: [64]u8,

    pub fn init(a: A, api: []const u8, endpoint: []const u8, model: []const u8) !Producer {
        const identity = try std.json.Stringify.valueAlloc(a, .{ api, endpoint, model }, .{});
        return .{ .api = api, .fingerprint = m.BlobHash.of(identity).hex() };
    }

    pub fn bind(p: Producer, a: A, item: anytype) !Blob {
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .version = 1,
            .producer = &p.fingerprint,
            .item = item,
        }, .{ .emit_null_optional_fields = false });
        return .{ .hash = m.BlobHash.of(bytes), .bytes = bytes };
    }

    pub fn resolve(p: Producer, a: A, ref: []const u8, blobs: []const Blob) !std.json.Value {
        const hash = m.BlobHash.parse(ref) catch return error.PrivateHistoryMismatch;
        const bytes = for (blobs) |b| {
            if (hash.eql(b.hash)) break b.bytes;
        } else return error.PrivateHistoryMismatch;
        if (!hash.eql(m.BlobHash.of(bytes))) return error.PrivateHistoryMismatch;

        const value = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.PrivateHistoryMismatch,
        };
        if (value != .object) return error.PrivateHistoryMismatch;
        const obj = value.object;
        const version = obj.get("version") orelse {
            // Only Responses wrote bare items. Use the configured endpoint for those sessions.
            if (std.mem.eql(u8, p.api, "responses") and !obj.contains("producer")) return value;
            return error.PrivateHistoryMismatch;
        };
        if (version != .integer or version.integer != 1) return error.PrivateHistoryMismatch;
        const producer = obj.get("producer") orelse return error.PrivateHistoryMismatch;
        if (producer != .string or !std.mem.eql(u8, producer.string, &p.fingerprint)) return error.PrivateHistoryMismatch;
        return obj.get("item") orelse error.PrivateHistoryMismatch;
    }
};

test "identical private items from different APIs have distinct refs; only Responses accepts a legacy ref" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const responses = try Producer.init(a, "responses", "https://example.org", "m");
    const other = try Producer.init(a, "other", "https://example.org", "m");
    const item = .{ .text = "private" };
    const bound = try responses.bind(a, item);
    try t.expect(!bound.hash.eql((try other.bind(a, item)).hash));
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, &bound.hash.hex(), &.{bound}));

    const raw = try std.json.Stringify.valueAlloc(a, item, .{});
    const legacy: Blob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    _ = try responses.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, &legacy.hash.hex(), &.{legacy}));
}
