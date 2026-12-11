const std = @import("std");
const t = std.testing;
const Io = std.Io;
const c = @import("codec.zig");
const ws = @import("wire_ws.zig");
const sse = @import("wire_sse.zig");
test "SSE: multi-line completion and usage, not status code or EOF" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var st: c.Stream = .{ .arena = ar.allocator() };
    var frames: sse.Frames = .{};
    defer frames.deinit(t.allocator);
    var r = Io.Reader.fixed(": one\r\n\r\nevent: response.completed\r\ndata: {\"type\":\"response.completed\",\r\ndata: \"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}\r\n\r\n");
    try t.expectEqual(@as(u64, 2), (try st.feed(try frames.next(t.allocator, &r))).completed.usage.input_tokens);
    var eof = Io.Reader.fixed("data: [DONE]\n\n");
    try t.expectError(error.IncompleteResponse, frames.next(t.allocator, &eof));
    var bad: c.Stream = .{ .arena = ar.allocator() };
    try t.expectError(error.MissingUsage, bad.feed("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}"));
}
test "WS requires upgrade proof and a completed event; client masks pong" {
    const head = try std.http.Client.Response.Head.parse("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n");
    try ws.checkUpgrade(head, "dGhlIHNhbXBsZSBub25jZQ==");
    try t.expectError(error.InvalidUpgrade, ws.checkUpgrade(head, "other"));
    const event = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}";
    var r = Io.Reader.fixed("\x01\x02" ++ event[0..2] ++ "\x89\x01x\x80" ++ [1]u8{event.len - 2} ++ event[2..] ++ "\x88\x02\x03\xe8");
    var f: ws.Frames = .{};
    defer f.deinit(t.allocator);
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try ws.write(t.io, &w, 10, (try f.next(t.allocator, &r)).ping);
    try t.expectEqualSlices(u8, "\x8a\x81", buf[0..2]);
    try t.expectEqual(@as(u8, 'x'), buf[6] ^ buf[2]);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var stream: c.Stream = .{ .arena = ar.allocator() };
    try t.expectEqual(@as(u64, 1), (try stream.feed((try f.next(t.allocator, &r)).text)).completed.usage.output_tokens);
    try t.expect((try f.next(t.allocator, &r)) == .close);
}
test "fuzz wire framing: lengths, mask, continuation, control and SSE boundaries" {
    try t.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, s: *t.Smith) !void {
    var buf: [386]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, buf.len);
    const data = buf[0..n];
    s.bytes(data);
    var r = Io.Reader.fixed(data);
    var f: ws.Frames = .{};
    defer f.deinit(t.allocator);
    _ = f.next(t.allocator, &r) catch {};
    var text: sse.Frames = .{};
    defer text.deinit(t.allocator);
    r = .fixed(data);
    _ = text.next(t.allocator, &r) catch {};
    var bytes: [260]u8 = undefined;
    const split = s.valueRangeAtMost(u8, 0, 125);
    @memset(&bytes, 'a');
    bytes[0] = 1;
    bytes[1] = split;
    const j = @as(usize, split) + 2;
    bytes[j..][0..4].* = "\x89\x00\x80\x01".*;
    bytes[j + 4] = 'b';
    r = .fixed(bytes[0 .. j + 5]);
    var valid: ws.Frames = .{};
    defer valid.deinit(t.allocator);
    try t.expect((try valid.next(t.allocator, &r)) == .ping);
    try t.expectEqual(@as(usize, split) + 1, (try valid.next(t.allocator, &r)).text.len);
    const ending = if (s.value(bool)) @as([]const u8, "\r\n") else "\n";
    var safe: [32]u8 = undefined;
    s.bytes(&safe);
    const hex = std.fmt.bytesToHex(safe, .lower);
    var ab: [256]u8 = undefined;
    const framed = try std.fmt.bufPrint(&ab, "data: {s}{s}data: tail{s}{s}", .{ hex, ending, ending, ending });
    var sb: [13]u8 = undefined;
    var rr = t.Reader.init(&sb, &.{.{ .buffer = framed }});
    rr.artificial_limit = .limited(s.valueRangeAtMost(u8, 1, 13));
    var chunked: sse.Frames = .{};
    defer chunked.deinit(t.allocator);
    var expected: [69]u8 = undefined;
    try t.expectEqualSlices(u8, try std.fmt.bufPrint(&expected, "{s}\ntail", .{hex}), try chunked.next(t.allocator, &rr.interface));
}

// Fix the domain clock and recorded tool outcome: the only varied input is the byte carrier.
test "fragmented WS plus Ping and chunked multiline SSE yield identical EventTree and WorkingSnapshot" {
    const m = @import("hanu_model");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call = .{ .type = "function_call", .id = "f1", .call_id = "x", .name = "bash", .arguments = "{\"command\":\"true\"}" };
    const packets = [_][]const u8{ "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", "{\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}", try std.json.Stringify.valueAlloc(a, .{ .type = "response.output_item.done", .output_index = 1, .item = call }, .{}), try std.json.Stringify.valueAlloc(a, .{ .type = "response.completed", .response = .{ .id = "r1", .status = "completed", .output = .{ .{ .type = "reasoning", .id = "rs", .encrypted_content = "sample", .summary = .{.{ .type = "summary_text", .text = "thinking" }} }, call }, .usage = .{ .input_tokens = 3, .output_tokens = 1 } } }, .{}) };
    var encoded: [2][]const u8 = undefined;
    var projected: [2][]const u8 = undefined;
    for ([_]c.Wire{ .ws, .sse }, 0..) |wire, k| {
        var bytes: Io.Writer.Allocating = .init(a);
        for (packets) |p| {
            if (wire == .sse) {
                const j = std.mem.findScalar(u8, p, ',').? + 1;
                try bytes.writer.print("data: {s}\r\ndata: {s}\r\n\r\n", .{ p[0..j], p[j..] });
            } else {
                var i: usize = 0;
                while (i < p.len) {
                    const n = @min(57, p.len - i);
                    try bytes.writer.writeByte(@as(u8, if (i == 0) 1 else 0) | @as(u8, if (i + n == p.len) 128 else 0));
                    try bytes.writer.writeByte(@intCast(n));
                    try bytes.writer.writeAll(p[i..][0..n]);
                    i += n;
                    if (i != p.len) try bytes.writer.writeAll("\x89\x01?");
                }
            }
        }
        var buf: [16]u8 = undefined;
        var r = t.Reader.init(&buf, &.{.{ .buffer = bytes.written() }});
        r.artificial_limit = .limited(3);
        var sf: sse.Frames = .{};
        defer sf.deinit(a);
        var wf: ws.Frames = .{};
        defer wf.deinit(a);
        var stream: c.Stream = .{ .arena = a };
        var pings: usize = 0;
        const final = while (true) {
            const msg = if (wire == .sse) try sf.next(a, &r.interface) else switch (try wf.next(a, &r.interface)) {
                .text => |p| p,
                .ping => {
                    pings += 1;
                    continue;
                },
                else => return error.UnexpectedFrame,
            };
            const ev = try stream.feed(msg);
            if (ev == .completed) break ev.completed;
        };
        if (wire == .ws) try t.expect(pings != 0);
        const hash = m.BlobHash.of("fixture");
        const nodes = [_]m.EventNode{ .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .base_env_hash = hash, .model = "m", .prompt_hash = hash } } }, .{ .id = @fromBackingInt(@intCast(1)), .parent_id = .root, .kind = .{ .user_message = .{ .text = "work" } } }, .{ .id = @fromBackingInt(@intCast(2)), .parent_id = @fromBackingInt(@intCast(1)), .kind = .{ .model_turn = final.model } }, .{ .id = @fromBackingInt(@intCast(3)), .parent_id = @fromBackingInt(@intCast(2)), .kind = .{ .tool_exec = .{ .call_id = "x", .exit_code = 0, .head_tail_output = "known result" } } } };
        const tree: m.EventTree = .{ .nodes = &nodes };
        const snap = try m.context.materialize(a, tree, nodes[3].id, final.blobs);
        try t.expect(snap.closed);
        encoded[k] = try std.json.Stringify.valueAlloc(a, tree, .{});
        projected[k] = try std.json.Stringify.valueAlloc(a, snap, .{});
    }
    try t.expectEqualStrings(encoded[0], encoded[1]);
    try t.expectEqualStrings(projected[0], projected[1]);
    try t.expect(std.mem.find(u8, projected[0], "known result") != null);
}
