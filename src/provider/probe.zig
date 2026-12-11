//! Opt-in one-request Responses diagnostics. No session, tools, retry or fallback.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Client = std.http.Client;
const limit = 64 * 1024;

pub const Wire = enum { ws, sse };
pub const Usage = struct { input_tokens: u64, output_tokens: u64 };
pub const Result = union(enum) { completed: Usage, http_status: std.http.Status };
pub const Options = struct { http_url: []const u8, key: []const u8, model: []const u8, wire: Wire };

pub fn run(gpa: mem.Allocator, io: Io, opts: Options) !Result {
    // The default POSIX backend does not implement ConnectOptions.timeout.
    const Race = union(enum) { request: anyerror!Result, deadline: Io.Cancelable!void };
    var slots: [2]Race = undefined;
    var race = Io.Select(Race).init(io, &slots);
    defer race.cancelDiscard();
    try race.concurrent(.request, request, .{ gpa, io, opts });
    try race.concurrent(.deadline, Io.sleep, .{ io, .fromSeconds(20), .awake });
    switch (try race.await()) {
        .request => |result| return result,
        .deadline => |result| {
            try result;
            return error.ProbeTimedOut;
        },
    }
}

fn request(gpa: mem.Allocator, io: Io, opts: Options) !Result {
    for (opts.key) |b| if (b < 0x21 or b >= 0x7f) return error.InvalidCredential;
    const bearer = try std.fmt.allocPrint(gpa, "Bearer {s}", .{opts.key});
    defer gpa.free(bearer);
    var client: Client = .{ .allocator = gpa, .io = io, .read_buffer_size = limit };
    defer client.deinit();
    const uri = try std.Uri.parse(opts.http_url);
    const ws = opts.wire == .ws;
    var nonce: [16]u8 = undefined;
    var key_buf: [24]u8 = undefined;
    if (ws) try io.randomSecure(&nonce);
    const key = if (ws) std.base64.standard.Encoder.encode(&key_buf, &nonce) else "";
    var req = try client.request(if (ws) .GET else .POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{ .authorization = .{ .override = bearer }, .connection = .{ .override = if (ws) "Upgrade" else "close" }, .content_type = if (ws) .omit else .{ .override = "application/json" }, .accept_encoding = .{ .override = "identity" } },
        .extra_headers = if (ws) &.{ .{ .name = "Upgrade", .value = "websocket" }, .{ .name = "Sec-WebSocket-Version", .value = "13" }, .{ .name = "Sec-WebSocket-Key", .value = key } } else &.{.{ .name = "Accept", .value = "text/event-stream" }},
    });
    defer {
        req.connection.?.closing = true;
        req.deinit();
    }
    const input = .{.{ .role = "user", .content = "Reply OK." }};
    const body = if (ws) try std.json.Stringify.valueAlloc(gpa, .{ .type = "response.create", .model = opts.model, .input = input, .store = false }, .{}) else try std.json.Stringify.valueAlloc(gpa, .{ .model = opts.model, .input = input, .store = false, .stream = true }, .{});
    defer gpa.free(body);
    if (ws) try req.sendBodiless() else try req.sendBodyComplete(body);
    var response = try req.receiveHead(&.{});
    if (response.head.status != (if (ws) @as(std.http.Status, .switching_protocols) else .ok)) return .{ .http_status = response.head.status };
    if (ws) {
        try checkUpgrade(response.head, key);
        const conn = req.connection.?;
        try maskedFrame(io, conn.writer(), 1, body);
        const usage = try wsUsage(gpa, io, conn.reader(), conn.writer());
        try maskedFrame(io, conn.writer(), 8, "\x03\xe8");
        return .{ .completed = usage };
    }
    const media = response.head.content_type orelse return error.NotEventStream;
    var parts = mem.splitScalar(u8, media, ';');
    if (!std.ascii.eqlIgnoreCase(mem.trim(u8, parts.first(), " \t"), "text/event-stream") or response.head.content_encoding != .identity) return error.NotEventStream;
    var buf: [limit]u8 = undefined;
    return .{ .completed = try sseUsage(gpa, response.reader(&buf)) };
}

// A 200, 101, first delta, [DONE] or EOF alone proves nothing about Responses or usage.
fn completed(gpa: mem.Allocator, bytes: []const u8) !?Usage {
    const Event = struct { type: []const u8, response: ?struct { status: []const u8, usage: ?Usage = null, store: ?bool = null } = null };
    const parsed = try std.json.parseFromSlice(Event, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const e = parsed.value;
    if (mem.eql(u8, e.type, "error") or mem.eql(u8, e.type, "response.failed") or mem.eql(u8, e.type, "response.incomplete")) return error.ResponseFailed;
    if (!mem.eql(u8, e.type, "response.completed")) return null;
    const r = e.response orelse return error.MissingResponse;
    if (!mem.eql(u8, r.status, "completed") or r.store == true) return error.UnexpectedResponse;
    return r.usage orelse error.MissingUsage;
}

fn sseUsage(gpa: mem.Allocator, r: *Io.Reader) !Usage {
    var data: [limit]u8 = undefined;
    var event = Io.Writer.fixed(&data);
    for (0..2048) |_| {
        const line = mem.trimEnd(u8, try r.takeDelimiter('\n') orelse return error.IncompleteResponse, "\r");
        if (line.len == 0) {
            if (event.end == 0) continue;
            const record = event.buffered();
            if (mem.eql(u8, record, "[DONE]")) return error.IncompleteResponse;
            if (try completed(gpa, record)) |usage| return usage;
            event.end = 0;
        } else if (mem.cutPrefix(u8, line, "data:")) |v| {
            if (event.end != 0) try event.writeByte('\n');
            try event.writeAll(mem.cutPrefix(u8, v, " ") orelse v);
        }
    }
    return error.ProbeLimitExceeded;
}

fn checkUpgrade(head: Client.Response.Head, key: []const u8) !void {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var accept: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept, &sha.finalResult());
    var upgraded = false;
    var conn = false;
    var valid = false;
    var headers = head.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Upgrade")) upgraded = std.ascii.eqlIgnoreCase(h.value, "websocket");
        if (std.ascii.eqlIgnoreCase(h.name, "Sec-WebSocket-Accept")) valid = mem.eql(u8, h.value, &accept);
        if (std.ascii.eqlIgnoreCase(h.name, "Connection")) {
            var tokens = mem.tokenizeAny(u8, h.value, ", \t");
            while (tokens.next()) |tok| if (std.ascii.eqlIgnoreCase(tok, "upgrade")) {
                conn = true;
            };
        }
    }
    if (!upgraded or !conn or !valid) return error.InvalidUpgrade;
}

fn maskedFrame(io: Io, w: *Io.Writer, opcode: u4, bytes: []const u8) !void {
    if (bytes.len > 65535) return error.ProbeLimitExceeded;
    var mask: [4]u8 = undefined;
    try io.randomSecure(&mask);
    try w.writeByte(0x80 | @as(u8, opcode));
    if (bytes.len < 126) try w.writeByte(0x80 | @as(u8, @intCast(bytes.len))) else {
        try w.writeByte(0xfe);
        try w.writeInt(u16, @intCast(bytes.len), .big);
    }
    try w.writeAll(&mask);
    for (bytes, 0..) |b, i| try w.writeByte(b ^ mask[i % 4]);
    try w.flush();
}

// Intentionally not the M1 transport. Diagnose unsupported features, never fake success.
fn wsUsage(gpa: mem.Allocator, io: Io, r: *Io.Reader, w: *Io.Writer) !Usage {
    var buf: [limit]u8 = undefined;
    for (0..256) |_| {
        const first = try r.takeByte();
        const len = try r.takeByte();
        if (first & 0xf0 != 0x80 or len & 0x80 != 0) return error.UnsupportedProbeFrame;
        const op = first & 0xf;
        if (op >= 8 and len > 125) return error.InvalidControlFrame;
        const n: u64 = switch (len) {
            126 => try r.takeInt(u16, .big),
            127 => try r.takeInt(u64, .big),
            else => len,
        };
        if (n > buf.len) return error.ProbeLimitExceeded;
        const payload = buf[0..@intCast(n)];
        try r.readSliceAll(payload);
        switch (op) {
            1 => if (try completed(gpa, payload)) |usage| return usage,
            8 => return error.IncompleteResponse,
            9 => try maskedFrame(io, w, 10, payload),
            10 => {},
            else => return error.UnsupportedProbeFrame,
        }
    }
    return error.ProbeLimitExceeded;
}

test "SSE: multi-line completion and usage, not status code or EOF" {
    const t = std.testing;
    var ok = Io.Reader.fixed(": one\r\n\r\nevent: response.completed\r\ndata: {\"type\":\"response.completed\",\r\ndata: \"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}\r\n\r\n");
    try t.expectEqual(@as(u64, 2), (try sseUsage(t.allocator, &ok)).input_tokens);
    var truncated = Io.Reader.fixed("data: [DONE]\n\n");
    try t.expectError(error.IncompleteResponse, sseUsage(t.allocator, &truncated));
    try t.expectError(error.MissingUsage, completed(t.allocator, "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}"));
}

test "WS requires upgrade proof and a completed event; client masks pong" {
    const t = std.testing;
    const head = try Client.Response.Head.parse("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n");
    try checkUpgrade(head, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expectError(error.InvalidUpgrade, checkUpgrade(head, "other"));
    const event = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}";
    var stream = Io.Reader.fixed("\x89\x01x\x81" ++ [1]u8{event.len} ++ event);
    var buf: [128]u8 = undefined;
    var sent = Io.Writer.fixed(&buf);
    try t.expectEqual(@as(u64, 1), (try wsUsage(t.allocator, t.io, &stream, &sent)).output_tokens);
    try t.expectEqualSlices(u8, "\x8a\x81", sent.buffered()[0..2]);
    try t.expectEqual(@as(u8, 'x'), buf[6] ^ buf[2]);
    var close = Io.Reader.fixed("\x88\x00");
    try t.expectError(error.IncompleteResponse, wsUsage(t.allocator, t.io, &close, &sent));
}
