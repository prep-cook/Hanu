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
}
