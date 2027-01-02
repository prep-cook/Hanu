const std = @import("std");
const t = std.testing;
const Io = std.Io;
const c = @import("codec.zig");
const seg = @import("segment.zig");
const Wire = seg.Wire;
const common = @import("common.zig");
const ws = @import("wire_ws.zig");
const sse = @import("wire_sse.zig");

fn expectFrames(input: []const u8, expected: []const sse.Frame) !void {
    for (0..input.len + 1) |split| {
        errdefer std.debug.print("SSE split at byte {d}\n", .{split});
        var buf: [256]u8 = undefined;
        var r = t.Reader.init(&buf, &.{ .{ .buffer = input[0..split] }, .{ .buffer = input[split..] } });
        var frames: sse.Frames = .{};
        defer frames.deinit(t.allocator);
        for (expected) |frame| try t.expectEqualDeep(frame, try frames.next(t.allocator, &r.interface));
        try t.expectError(error.EndOfStream, frames.next(t.allocator, &r.interface));
    }
}

test "SSE: strip a UTF-8 BOM only at stream start" {
    try expectFrames("\xef\xbb\xbfevent: start\ndata: \xef\xbb\xbfhi\n\n", &.{
        .{ .event = "start", .data = "\xef\xbb\xbfhi" },
    });
}

test "SSE: CRLF and bare CR delimit named events at every byte split" {
    const input = "\xef\xbb\xbfevent:first\r\ndata: café\r\n: ping\r\ndata: ☕\r\n\r\n" ++
        "event: second\rdata: two\r\r\rdata: three\n\n";
    try expectFrames(input, &.{
        .{ .event = "first", .data = "café\n☕" },
        .{ .event = "second", .data = "two" },
        .{ .event = null, .data = "three" },
    });
}

test "SSE: join empty and multiline data, keep the last event name" {
    try expectFrames("event: old\ndata\ndata:  x:y\nevent: new\ndata:\n\nevent: old\nevent:\ndata:\n\n", &.{
        .{ .event = "new", .data = "\n x:y\n" },
        .{ .event = null, .data = "" },
    });
}

test "SSE: comments and blank keep-alives never dispatch or leak event names" {
    try expectFrames(": ping\n\n\nevent: unused\n\ndata: one\n\nevent: next\n: ping\ndata: two\n\ndata: unfinished\n", &.{
        .{ .event = null, .data = "one" },
        .{ .event = "next", .data = "two" },
    });
}

test "SSE: [DONE] is ordinary data" {
    try expectFrames("data: [DONE]\n\ndata: after\n\n", &.{
        .{ .event = null, .data = "[DONE]" },
        .{ .event = null, .data = "after" },
    });
}

test "SSE: multi-line completion and usage, not status code or EOF" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var st: c.Stream = .{ .arena = ar.allocator() };
    var frames: sse.Frames = .{};
    defer frames.deinit(t.allocator);
    var r = Io.Reader.fixed(": one\r\n\r\nevent: response.completed\r\ndata: {\"type\":\"response.completed\",\r\ndata: \"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}\r\n\r\n");
    const data = try c.sseData(try frames.next(t.allocator, &r));
    try t.expectEqual(@as(u64, 2), (try st.feed(data)).completed.usage.?.input_tokens);
    var eof = Io.Reader.fixed("data: [DONE]\n\n");
    try t.expectError(error.IncompleteResponse, c.sseData(try frames.next(t.allocator, &eof)));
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
    try ws.write(t.io, &w, 10, (try f.next(t.allocator, &r)).ping, null);
    try t.expectEqualSlices(u8, "\x8a\x81", buf[0..2]);
    try t.expectEqual(@as(u8, 'x'), buf[6] ^ buf[2]);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var stream: c.Stream = .{ .arena = ar.allocator() };
    try t.expectEqual(@as(u64, 1), (try stream.feed((try f.next(t.allocator, &r)).text)).completed.usage.?.output_tokens);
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
    try t.expectEqualSlices(u8, try std.fmt.bufPrint(&expected, "{s}\ntail", .{hex}), (try chunked.next(t.allocator, &rr.interface)).data);
}

// Fix the domain clock and recorded tool outcome: the only varied input is the byte carrier.
test "fragmented WS plus Ping and chunked multiline SSE yield identical EventTree and WorkingSnapshot" {
    const m = @import("hanu_model");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call = .{
        .type = "function_call",
        .id = "f1",
        .call_id = "x",
        .name = "bash",
        .arguments = "{\"command\":\"true\"}",
    };
    const packets = [_][]const u8{ "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\"}}", "{\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}", try std.json.Stringify.valueAlloc(a, .{
        .type = "response.output_item.done",
        .output_index = 1,
        .item = call,
    }, .{}), try std.json.Stringify.valueAlloc(a, .{ .type = "response.completed", .response = .{
        .id = "r1",
        .status = "completed",
        .output = .{ .{
            .type = "reasoning",
            .id = "rs",
            .encrypted_content = "sample",
            .summary = .{.{ .type = "summary_text", .text = "thinking" }},
        }, call },
        .usage = .{ .input_tokens = 3, .output_tokens = 1 },
    } }, .{}) };
    var encoded: [2][]const u8 = undefined;
    var projected: [2][]const u8 = undefined;
    for ([_]Wire{ .ws, .sse }, 0..) |wire, k| {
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
        var stream: c.Stream = .{ .arena = a, .producer = try common.Producer.init(a, "responses", "http://local/responses", "fixture") };
        var pings: usize = 0;
        const final = while (true) {
            const msg = if (wire == .sse) try c.sseData(try sf.next(a, &r.interface)) else switch (try wf.next(a, &r.interface)) {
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
        const nodes = [_]m.EventNode{ .{
            .id = .root,
            .parent_id = null,
            .kind = .{ .session_init = .{
                .initial_shell = .{ .cwd = "/" },
                .base_env_hash = hash,
                .model = "m",
                .prompt_hash = hash,
            } },
        }, .{
            .id = @fromBackingInt(@intCast(1)),
            .parent_id = .root,
            .kind = .{ .user_message = .{ .text = "work" } },
        }, .{
            .id = @fromBackingInt(@intCast(2)),
            .parent_id = @fromBackingInt(@intCast(1)),
            .kind = .{ .model_turn = final.model },
        }, .{
            .id = @fromBackingInt(@intCast(3)),
            .parent_id = @fromBackingInt(@intCast(2)),
            .kind = .{ .tool_exec = .{
                .call_id = "x",
                .exit_code = 0,
                .head_tail_output = "known result",
            } },
        } };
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

const tr = @import("transport.zig");
const Stall = enum { refused, silent, keepalive, partial, cancel, done, partial_done };

fn sawDelta(ptr: *anyopaque, _: common.Notice) void {
    const ready: *Io.Event = @ptrCast(@alignCast(ptr));
    ready.set(t.io);
}

fn stalledExchange(wire: Wire, stall: Stall) !void {
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const url = try ar.allocator().print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var s = try tr.Session.init(t.allocator, io, .{
        .url = url,
        .key = "test",
        .mode = if (wire == .ws) .ws else .sse,
        .silence_timeout_ms = if (stall == .partial) 500 else 800,
        .idle_timeout_ms = if (stall == .cancel) 300_000 else 400,
    });
    defer s.deinit();
    if (stall == .refused) s.opts.open_timeout_ms = 400;
    var budget = try s.budget(true, "test", null);
    try budget.issue(s.opts.policy);
    var fence: tr.Fence = .{};
    var ready: Io.Event = .unset;
    const prepared = try s.prepare(ar.allocator(), budget, .{ .model = "test" });
    var sent = std.atomic.Value(bool).init(false);
    var ticket = fence.issue();
    ticket.sent = &sent;
    var job = try io.concurrent(tr.Session.attempt, .{ &s, prepared, ticket, tr.Observer{ .ptr = &ready, .notify = sawDelta } });
    defer _ = job.cancel(io) catch {};

    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    const w = &writer.interface;
    var http = std.http.Server.init(&reader.interface, w);
    var request = try http.receiveHead();
    if (stall == .refused) {
        try t.expect(request.upgradeRequested() == .websocket);
        try w.writeAll("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 32\r\n\r\n");
        try w.flush();
    } else if (wire == .ws) {
        var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
        try w.flush();
        _ = try socket.readSmallMessage();
    } else {
        _ = try request.readerExpectNone(&.{}).discardRemaining();
        try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
        try w.flush();
    }
    const start = Io.Clock.awake.now(io);
    if (stall == .partial or stall == .partial_done or stall == .cancel) {
        // A real delta extends the deadline; subsequent silence must still expire.
        if (stall == .partial) try io.sleep(.fromMilliseconds(220), .awake);
        const delta = "{\"type\":\"response.output_text.delta\",\"delta\":\"draft\"}";
        try w.writeAll(if (wire == .ws) "\x81" ++ [1]u8{delta.len} ++ delta else "data: " ++ delta ++ "\n\n");
        try w.flush();
        try ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
        if (stall == .cancel) _ = try job.cancel(io);
    }
    if (stall == .done or stall == .partial_done) {
        try w.writeAll("data: [DONE]\n\ndata: invalid\n\n");
        try w.flush();
    }
    // Require client teardown, not just a returned error or a server-side EOF.
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN }};
    while (try std.posix.poll(&fds, 75) == 0) {
        try t.expect(start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 1500);
        if (stall == .keepalive) {
            try w.writeAll(if (wire == .ws) "\x8a\x00" else ": ping\n\ndata: {\"type\":\"response.in_progress\"}\n\n");
            try w.flush();
        }
    }
    // EOF, or a reset when the peer's stack answers a keepalive written after
    // its close (macOS does): both mean the client tore the connection down.
    if (reader.interface.takeByte()) |_| return error.TestUnexpectedByte else |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => try t.expectEqual(error.ConnectionResetByPeer, reader.err.?),
    }
    const elapsed = start.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    const failure = (try job.await(io)).failed;
    const decision = s.afterFailure(&budget, failure.why, false);
    try t.expectEqual(wire, budget.wire);
    if (stall == .cancel) {
        try t.expect(elapsed < 1000 and decision == .canceled);
        return;
    }
    if (stall == .refused) {
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings("http 503", try failure.why.describe(&buf, false));
        try t.expect(failure.why.handshake);
        try t.expect(!sent.load(.acquire) and try failure.usage == null);
        try t.expect(elapsed < 1500);
        return;
    }
    if (stall == .keepalive and wire == .sse) {
        try t.expect(elapsed >= 700 and decision == .incomplete);
        try t.expect(sent.load(.acquire) and try failure.usage == null and failure.why.partial);
        return;
    }
    try t.expectEqual(.drop, failure.why.kind);
    try t.expect(!failure.why.handshake);
    if (stall == .partial or stall == .partial_done) {
        if (stall == .partial) try t.expect(elapsed >= 580);
        try t.expect(decision == .retry);
        try t.expectEqualStrings("draft", failure.partial.assistant_text);
        try t.expect(failure.partial.status == .incomplete);
        try t.expect(budget.failed(.{ .retry_on_midstream_drop = false }, failure.why, false, 0) == .incomplete);
        try t.expect(budget.failed(.{}, failure.why, true, 0) == .incomplete);
    } else {
        if (stall != .done) try t.expect(elapsed >= 350);
        try t.expect(decision == .retry);
    }
}

test "WS handshake deadline preserves HTTP 503 when the body stalls" {
    try stalledExchange(.ws, .refused);
}

test "Responses: early SSE [DONE] is a drop before and after partial output" {
    try stalledExchange(.sse, .done);
    try stalledExchange(.sse, .partial_done);
}

test "active exchange deadline: silence and WS Pongs expire; comments have a hard cap" {
    for ([_]Wire{ .sse, .ws }) |wire| {
        try stalledExchange(wire, .silent);
        try stalledExchange(wire, .keepalive);
    }
}

test "active exchange deadline: partial output renews idle time and obeys midstream policy" {
    for ([_]Wire{ .sse, .ws }) |wire| try stalledExchange(wire, .partial);
}

test "cancel interrupts an active SSE or WS read without waiting for the idle deadline" {
    for ([_]Wire{ .sse, .ws }) |wire| try stalledExchange(wire, .cancel);
}

const Reason = enum { late, chunked, unterminated, cut_json, cut_text, short, long, state_long, upgrade, upgrade_stall, cancel };

const state_loss = "{\"error\":{\"code\":\"previous_response_not_found\"}";

fn lateReason(case: Reason) !void {
    errdefer std.debug.print("case={s}\n", .{@tagName(case)});
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const upgrade = case == .upgrade or case == .upgrade_stall;
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test-key",
        .mode = if (upgrade) .ws else .sse,
    });
    defer s.deinit();
    const prepared = try s.prepare(a, try s.budget(true, "test", null), .{ .model = "test" });
    var fence: tr.Fence = .{};
    var job = try io.concurrent(tr.Session.attempt, .{ &s, prepared, fence.issue(), tr.Observer{} });
    defer _ = job.cancel(io) catch {};
    const stream = try listener.accept(io);
    var open = true;
    defer if (open) stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    const w = &writer.interface;
    var http = std.http.Server.init(&reader.interface, w);
    var request = try http.receiveHead();
    if (!upgrade) _ = try request.readerExpectNone(&.{}).discardRemaining();
    const text = switch (case) {
        .cut_json => "{\"message\":\"expired test-k",
        .cut_text, .short, .upgrade_stall => "expired test-k",
        // The closing brace is the first byte over the limit.
        .long => "{\"message\":\"expired\"" ++ @as([65536 - 20]u8, @splat(' ')) ++ "}",
        .state_long => state_loss ++ @as([65536 - state_loss.len]u8, @splat(' ')) ++ "}",
        else => "{\"message\":\"expired test-key\"}",
    };
    const chunked = case == .chunked or case == .unterminated;
    try w.writeAll(if (case == .state_long) "HTTP/1.1 400 Bad Request\r\n" else "HTTP/1.1 401 Unauthorized\r\n");
    if (chunked) try w.writeAll("Transfer-Encoding: chunked\r\n\r\n") else try w.print("Content-Length: {d}\r\n\r\n", .{text.len + @as(usize, switch (case) {
        .cut_json, .cut_text, .short, .upgrade_stall => 20,
        else => 0,
    })});
    try w.flush();
    const start = Io.Clock.awake.now(io);
    try io.sleep(.fromMilliseconds(200), .awake);
    if (case == .cancel) {
        // The open socket shows that the client still waits for the body.
        var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN }};
        try t.expectEqual(0, try std.posix.poll(&fds, 0));
    } else {
        if (chunked) try w.print("{x}\r\n{s}\r\n", .{ text.len, text }) else try w.writeAll(text);
        if (case == .chunked) try w.writeAll("0\r\n\r\n");
        try w.flush();
    }
    if (case == .short) {
        stream.close(io);
        open = false;
    }
    const ending = Io.Clock.awake.now(io);
    const result = (if (case == .cancel) try job.cancel(io) else try job.await(io)).failed;
    const elapsed = start.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    if (case == .cancel) try t.expect(ending.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 500);
    const stalled = case == .unterminated or case == .cut_json or case == .cut_text or case == .upgrade_stall;
    if (stalled) try t.expect(elapsed >= 900);
    try t.expect(elapsed < 5000);
    var buf: [seg.Failure.description_limit]u8 = undefined;
    try t.expectEqualStrings(switch (case) {
        .cut_json, .cut_text, .short, .long, .upgrade_stall, .cancel => "http 401",
        .state_long => "http 400",
        else => "http 401: expired [redacted]",
    }, try result.why.describe(&buf, false));
    // The runtime charges nothing for an HTTP rejection.
    try t.expect(result.why.kind == .http and !result.why.partial and try result.usage == null);
    try t.expectEqual(upgrade, result.why.handshake);
    var budget = seg.Budget.init(.sse);
    try budget.issue(.{});
    try t.expectEqual(seg.Decision.stop, budget.failed(.{}, result.why, false, 0));
}

test "a state-loss code past 64 KiB starts no recovery" {
    try lateReason(.state_long);
}

test "a 401 waits up to one second for its reason and never shows a cut body" {
    for ([_]Reason{ .late, .chunked, .unterminated, .cut_json, .cut_text, .short, .long, .upgrade, .upgrade_stall }) |case| try lateReason(case);
}

test "a cancellation while a 401 body is pending keeps the rejection" {
    try lateReason(.cancel);
}

const answer = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}";

/// Each attempt sends `head` and `data`, then stalls. A null text stands for a full answer.
fn stalledRequest(wire: Wire, head: []const u8, data: []const u8, expected: []const ?[]const u8) !void {
    errdefer std.debug.print("wire={s} head={s} data={s}\n", .{ @tagName(wire), head, data });
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test",
        .mode = if (wire == .ws) .ws else .sse,
        .idle_timeout_ms = 1000,
    });
    defer s.deinit();
    var budget = try s.budget(true, "test", null);
    var fence: tr.Fence = .{};
    for (expected, 1..) |expect, n| {
        const reply = if (expect == null) answer else data;
        try budget.issue(s.opts.policy);
        var job = try io.concurrent(tr.Session.attempt, .{ &s, try s.prepare(a, budget, .{ .model = "test" }), fence.issue(), tr.Observer{} });
        defer _ = job.cancel(io) catch {};
        const stream = try listener.accept(io);
        defer stream.close(io);
        var in: [8192]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        const w = &writer.interface;
        var http = std.http.Server.init(&reader.interface, w);
        var request = try http.receiveHead();
        if (wire == .ws) {
            var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
            try w.flush();
            _ = try socket.readSmallMessage();
            if (reply.len != 0) try socket.writeMessage(reply, .text);
        } else {
            _ = try request.readerExpectNone(&.{}).discardRemaining();
            try w.writeAll(head);
            if (reply.len != 0) try w.print("data: {s}\n\n", .{reply});
        }
        try w.flush();
        const text = expect orelse {
            try t.expect(try job.await(io) == .complete);
            return;
        };
        const failed = (try job.await(io)).failed;
        const why = failed.why;
        var buf: [seg.Failure.description_limit]u8 = undefined;
        try t.expectEqualStrings(text, try why.describe(&buf, false));
        try t.expect(try failed.usage == null and why.partial == (why.kind != .http));
        try t.expectEqual(n == 1, s.afterFailure(&budget, why, false) == .retry);
    }
}

test "two idle timeouts end the retries, with or without output before them" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
    const billed = "; attempt may have been billed; cost unknown";
    const stopped = [_]?[]const u8{ "drop: no data for 1 s" ++ billed, "drop: 2 attempts timed out: no data for 1 s" ++ billed };
    const output = "{\"type\":\"response.output_text.delta\",\"delta\":\"a\"}";
    for ([_]Wire{ .sse, .ws }) |wire| {
        try stalledRequest(wire, ok, "", &stopped);
        try stalledRequest(wire, ok, output, &stopped);
        try stalledRequest(wire, ok, output, &.{ stopped[0], null });
    }
    try stalledRequest(.sse, "", "", &.{ "drop: response headers timed out" ++ billed, "drop: 2 attempts timed out: response headers timed out" ++ billed });
    // A rejection whose body never arrives costs the same wait, but nothing is billed.
    try stalledRequest(.sse, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 9\r\n\r\n", "", &.{ "http 503: no data for 1 s", "http 503: 2 attempts timed out: no data for 1 s" });
}

fn unavailable(closes: usize) !void {
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test",
        .policy = .{ .max_attempts = if (closes == 0) 1 else 4 },
    });
    defer s.deinit();
    var budget = try s.budget(true, "test", null);
    var fence: tr.Fence = .{};
    for (0..s.opts.policy.max_attempts) |i| {
        try budget.issue(s.opts.policy);
        const req = try s.prepare(a, budget, .{ .model = "test" });
        var job = try io.concurrent(tr.Session.attempt, .{ &s, req, fence.issue(), tr.Observer{} });
        defer _ = job.cancel(io) catch {};
        {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var in: [8192]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            try t.expectEqual(if (i < closes or closes == 0) std.http.Method.GET else .POST, request.head.method);
            if (i < closes) {
                var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
                try writer.interface.flush();
                _ = try socket.readSmallMessage();
                // First EOF, then a retryable Close without a data frame.
                if (i == 1) {
                    try writer.interface.writeAll("\x88\x02\x03\xf3");
                    try writer.interface.flush();
                }
            } else {
                if (request.head.method == .GET) {
                    // A bodyless upgrade returns the read-only Io.Reader.ending.
                    try t.expect(request.upgradeRequested() == .websocket);
                } else {
                    _ = try request.readerExpectNone(&.{}).discardRemaining();
                }
                try request.respond(
                    \\{"error":{"code":"server_error"}}
                , .{ .status = .service_unavailable, .keep_alive = false });
            }
        }
        const why = (try job.await(io)).failed.why;
        const decision = s.afterFailure(&budget, why, false);
        if (i >= closes) {
            var buf: [256]u8 = undefined;
            try t.expectEqualStrings("http 503", try why.describe(&buf, false));
            try t.expectEqual(closes == 0, why.handshake);
        }
        try t.expectEqual(i + 1 < s.opts.policy.max_attempts, decision == .retry);
    }
    try t.expectEqual(Wire.ws, (try s.budget(true, "test", null)).wire);
}

test "auto reports HTTP 503 on a refused WS handshake" {
    try unavailable(0);
}

test "auto uses SSE for the rest of the request after two empty WS closes" {
    try unavailable(2);
}

test "WS live exchange: numeric 503 error retries with Retry-After, idle frame retires link as drop, and protocol error reports stage" {
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test",
        .mode = .ws,
        .policy = .{ .initial_delay_ms = 50, .jitter = false },
    });
    defer s.deinit();
    var fence: tr.Fence = .{};

    // 1. Live WS frame with numeric error.code + headers.Retry-After decodes as retryable HTTP 503.
    {
        var budget = try s.budget(true, "test", null);
        try budget.issue(s.opts.policy);
        const req = try s.prepare(a, budget, .{ .model = "test" });
        var job = try io.concurrent(tr.Session.attempt, .{ &s, req, fence.issue(), tr.Observer{} });
        defer _ = job.cancel(io) catch {};
        {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var in: [8192]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
            try writer.interface.flush();
            _ = try socket.readSmallMessage();
            try socket.writeMessage(
                \\{"type":"error","status":503,"headers":{"Retry-After":"2"},"error":{"code":503,"message":"upstream busy","status":"INTERNAL"}}
            , .text);
            try writer.interface.flush();
        }
        const why = (try job.await(io)).failed.why;
        var buf: [256]u8 = undefined;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqualStrings("http 503: upstream busy", try why.describe(&buf, false));
        try t.expectEqual(seg.Decision{ .retry = 2000 }, s.afterFailure(&budget, why, false));
    }

    // 2. Unsolicited text on an idle WS socket retires the socket as a retryable drop, never permanent protocol.
    {
        var budget = try s.budget(true, "test", null);
        try budget.issue(s.opts.policy);
        const req1 = try s.prepare(a, budget, .{ .model = "test" });
        var job1 = try io.concurrent(tr.Session.attempt, .{ &s, req1, fence.issue(), tr.Observer{} });
        defer _ = job1.cancel(io) catch {};
        const stream = try listener.accept(io);
        defer stream.close(io);
        var in: [8192]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
        try writer.interface.flush();
        _ = try socket.readSmallMessage();
        try socket.writeMessage(
            \\{"type":"response.completed","response":{"id":"r1","status":"completed","output":[],"usage":{"input_tokens":2,"output_tokens":1}}}
        , .text);
        try writer.interface.flush();
        try t.expect((try job1.await(io)) == .complete);

        // Prepare Turn 2 before the idle socket receives an unsolicited text frame (exact race window).
        var budget2 = try s.budget(true, "test", null);
        try budget2.issue(s.opts.policy);
        const req2 = try s.prepare(a, budget2, .{ .model = "test" });
        try socket.writeMessage("{\"type\":\"keepalive_error\"}", .text);
        try writer.interface.flush();
        while (!s.link.?.isBroken()) try io.sleep(.fromMilliseconds(1), .awake);
        const outcome2 = try s.attempt(req2, fence.issue(), .{});
        try t.expectEqual(.drop, outcome2.failed.why.kind);
        try t.expect(outcome2.failed.why.empty_ws);
        try t.expect(s.afterFailure(&budget2, outcome2.failed.why, false) == .retry);
    }

    // 3. Genuine codec protocol failure includes stage, Zig error name, and event type.
    {
        var budget = try s.budget(true, "test", null);
        try budget.issue(s.opts.policy);
        const req = try s.prepare(a, budget, .{ .model = "test" });
        var job = try io.concurrent(tr.Session.attempt, .{ &s, req, fence.issue(), tr.Observer{} });
        defer _ = job.cancel(io) catch {};
        {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var in: [8192]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
            try writer.interface.flush();
            _ = try socket.readSmallMessage();
            try socket.writeMessage(
                \\{"type":"response.completed","response":{"id":"r2","status":"queued","output":[]}}
            , .text);
            try writer.interface.flush();
        }
        const why = (try job.await(io)).failed.why;
        var buf: [256]u8 = undefined;
        try t.expectEqual(.protocol, why.kind);
        try t.expectEqualStrings("protocol: responses UnexpectedResponse (type=response.completed)", try why.describe(&buf, false));
        try t.expectEqual(seg.Decision.stop, s.afterFailure(&budget, why, false));
    }
}

test "WebSocket age counts the time the machine sleeps" {
    const Clock = struct {
        var slept: std.atomic.Value(i64) = .init(0);

        // Sleep advances only the boot clock.
        fn now(ptr: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const ts = t.io.vtable.now(ptr, clock);
            return if (clock == .boot) ts.addDuration(.fromSeconds(slept.load(.acquire))) else ts;
        }

        fn serve(listener: *Io.net.Server) !void {
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &out);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try http.receiveHead();
            var socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
            try writer.interface.flush();
            _ = try socket.readSmallMessage();
            try socket.writeMessage(
                \\{"type":"response.completed","response":{"id":"r1","status":"completed","output":[],"usage":{"input_tokens":2,"output_tokens":1}}}
            , .text);
            try writer.interface.flush();
            _ = reader.interface.discardRemaining() catch {}; // until the client closes
        }
    };
    var ops = t.io.vtable.*;
    ops.now = Clock.now;
    const io: Io = .{ .userdata = t.io.userdata, .vtable = &ops };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { user: bool, sleep: i64, limit: i64 }{
        .{ .user = true, .sleep = seg.default_idle_s, .limit = seg.default_idle_s },
        .{ .user = false, .sleep = seg.default_soft_s + 480, .limit = seg.default_soft_s + 480 },
    }) |case| {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        Clock.slept.store(100_000, .release); // An earlier sleep must not age a new link.
        var s = try tr.Session.init(t.allocator, io, .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "test", .mode = .ws });
        defer s.deinit();
        var peer = try t.io.concurrent(Clock.serve, .{&listener});
        defer peer.cancel(t.io) catch {};
        var fence: tr.Fence = .{};
        const budget = try s.budget(true, "test", null);
        try t.expect(try s.attempt(try s.prepare(a, budget, .{ .model = "test" }), fence.issue(), .{}) == .complete);
        _ = try s.budget(case.user, "test", null);
        try t.expect(s.link != null and s.previous != null);
        _ = Clock.slept.fetchAdd(case.sleep, .release);
        _ = try s.budget(case.user, "test", null);
        try t.expect(s.link == null and s.previous == null);
    }
}

const Timing = enum { headers, post_upload, ws_upload, comments, messages, ping };

fn timedRequest(scenario: Timing) anyerror!void {
    errdefer std.debug.print("scenario={s}\n", .{@tagName(scenario)});
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const websocket = scenario == .ws_upload or scenario == .ping;
    const upload = scenario == .post_upload or scenario == .ws_upload;
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test",
        .api = if (scenario == .messages) .messages else .responses,
        .mode = if (websocket) .ws else .sse,
        .open_timeout_ms = 600,
        .idle_timeout_ms = if (upload or scenario == .headers) 2000 else 1500,
    });
    defer s.deinit();
    var fence: tr.Fence = .{};
    var prepared = try s.prepare(a, try s.budget(true, "test", null), .{ .model = "test" });
    const mib = 1024 * 1024;
    if (upload) {
        const large = try a.alloc(u8, 20 * mib);
        @memset(large, ' ');
        prepared.body = large;
    }
    var job = try io.concurrent(tr.Session.attempt, .{ &s, prepared, fence.issue(), tr.Observer{} });
    defer _ = job.cancel(io) catch {};
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    const w = &writer.interface;
    var http = std.http.Server.init(&reader.interface, w);
    var request = try http.receiveHead();
    var socket: std.http.Server.WebSocket = undefined;
    if (websocket) {
        socket = try request.respondWebSocket(.{ .key = request.upgradeRequested().websocket.? });
        try w.flush();
    }
    const body = if (websocket) socket.input else request.readerExpectNone(&.{});
    if (upload) {
        if (websocket) try body.discardAll(14); // masked frame with 64-bit length
        // Each stall outlasts open, and the whole transfer outlasts idle.
        for (0..4) |_| {
            try io.sleep(.fromMilliseconds(1000), .awake);
            try body.discardAll(5 * mib);
        }
    } else if (websocket) {
        _ = try socket.readSmallMessage();
    } else _ = try body.discardRemaining();
    const complete =
        \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":2,"output_tokens":1}}}
    ;
    if (scenario == .headers) try io.sleep(.fromMilliseconds(1000), .awake);
    if (!websocket) try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    if (scenario == .comments) try w.writeAll("event: response.completed\ndata: " ++ complete ++ "\n");
    try w.flush();
    if (scenario == .comments or scenario == .messages or scenario == .ping) for (0..4) |_| {
        try io.sleep(.fromMilliseconds(500), .awake);
        if (websocket) try socket.writeMessage("", .ping) else try w.writeAll(if (scenario == .comments) ": keep-alive\n" else "event: ping\ndata: {\"type\":\"ping\"}\n\n");
        try w.flush();
    };
    if (websocket) try socket.writeMessage(complete, .text) else try w.writeAll(switch (scenario) {
        .comments => "\n",
        .messages => "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":2,\"output_tokens\":1,\"cache_creation_input_tokens\":0}}}\n\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
            "data: {\"type\":\"message_stop\"}\n\n",
        else => "data: " ++ complete ++ "\n\n",
    });
    try w.flush();
    try t.expect((try job.await(io)) == .complete);
}

test "provider deadlines allow slow uploads, delayed headers and keep-alives" {
    const cases = std.enums.values(Timing);
    var jobs: [cases.len]Io.Future(anyerror!void) = undefined;
    var started: usize = 0;
    defer for (jobs[0..started]) |*job| job.cancel(t.io) catch {};
    for (cases, &jobs) |scenario, *job| {
        job.* = try t.io.concurrent(timedRequest, .{scenario});
        started += 1;
    }
    for (&jobs) |*job| try job.await(t.io);
}

test "TLS diagnostics distinguish handshake timeout from failure" {
    try tlsGateway(true);
    try tlsGateway(false);
}

fn tlsGateway(stall: bool) !void {
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = try a.print("https://127.0.0.1:{d}/v1", .{listener.socket.address.getPort()});
    var s = try tr.Session.init(t.allocator, io, .{ .url = try a.print("{s}/responses", .{base}), .key = "fixture", .mode = .ws, .open_timeout_ms = 700 });
    defer s.deinit();
    var b = try s.budget(true, "test", null);
    try b.issue(.{});
    const req = try s.prepare(a, b, .{ .model = "test" });
    var fence: tr.Fence = .{};
    var job = try io.concurrent(tr.Session.attempt, .{ &s, req, fence.issue(), tr.Observer{} });
    defer _ = job.cancel(io) catch {};
    const stream = try listener.accept(io);
    defer stream.close(io);
    var out: [128]u8 = undefined;
    var writer = stream.writer(io, &out);
    if (!stall) try writer.interface.writeAll("HTTP/1.1 400 Bad Request\r\n\r\n");
    try writer.interface.flush();
    const f = (try job.await(io)).failed.why;
    try t.expect((s.afterFailure(&b, f, false) == .retry) == stall);
    var buf: [seg.Failure.description_limit]u8 = undefined;
    const detail = try f.describe(&buf, false);
    try t.expect(std.mem.find(u8, detail, base) != null and std.mem.find(u8, detail, "TLS") != null);
    try t.expect((std.mem.find(u8, detail, "timed out") != null) == stall);
}

test "interrupted SSE leaves a split UTF-8 code point or surrogate pair out of the answer" {
    const delta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"";
    inline for (.{ "\xf0\x9f", "\\ud83d" }) |cut| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var reader = Io.Reader.fixed(delta ++ "hi\"}\n\n" ++ delta ++ cut);
        var frames: sse.Frames = .{};
        var stream: c.Stream = .{ .arena = a };
        _ = try stream.feed((try frames.next(a, &reader)).data);
        try t.expectError(error.EndOfStream, frames.next(a, &reader));
        try t.expectEqualStrings("hi", stream.partial().assistant_text);
    }
}

/// Answer one request with `len` bytes of text and return why it failed.
fn oversized(api: tr.Api, websocket: bool, len: usize) ![]const u8 {
    const io = t.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try tr.Session.init(t.allocator, io, .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "test",
        .api = api,
        .mode = if (websocket) .ws else .sse,
    });
    defer s.deinit();
    var fence: tr.Fence = .{};
    const request = try s.prepare(a, try s.budget(true, "test", null), .{ .model = "test", .max_tokens = 64 });
    var job = try io.concurrent(tr.Session.attempt, .{ &s, request, fence.issue(), tr.Observer{} });
    defer _ = job.cancel(io) catch {};
    const stream = try listener.accept(io);
    defer stream.close(io);
    var in: [8192]u8 = undefined;
    var out: [512]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    const w = &writer.interface;
    var http = std.http.Server.init(&reader.interface, w);
    var req = try http.receiveHead();
    if (websocket) {
        var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
        try w.flush();
        _ = try socket.readSmallMessage();
        try w.writeAll("\x81\x7f");
        try w.writeInt(u64, len, .big); // refused before any of the payload
        try w.flush();
    } else {
        _ = try req.readerExpectNone(&.{}).discardRemaining();
        try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
        // The client can hang up before it has read everything.
        w.splatByteAll('x', len) catch {};
        w.flush() catch {};
    }
    const why = (try job.await(io)).failed.why;
    try t.expectEqual(.protocol, why.kind);
    var buf: [seg.Failure.description_limit]u8 = undefined;
    return t.allocator.dupe(u8, try why.describe(&buf, false));
}

test "Responses takes 8 MiB per event or line, Chat and Messages 1 MiB, and the error names the limit" {
    const mib = 1024 * 1024;
    const text = "protocol: transport MessageTooLong: an event or SSE line is over ";
    const billed = "; attempt may have been billed; cost unknown";
    const Case = struct { api: tr.Api, ws: bool = false, mib: usize };
    for ([_]Case{
        .{ .api = .responses, .ws = true, .mib = 8 },
        .{ .api = .responses, .mib = 8 },
        .{ .api = .{ .chat_completions = .deepseek }, .mib = 1 },
        .{ .api = .messages, .mib = 1 },
    }) |case| {
        errdefer std.debug.print("api={t} ws={}\n", .{ case.api, case.ws });
        const got = try oversized(case.api, case.ws, case.mib * mib + 1);
        defer t.allocator.free(got);
        var want: [160]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&want, "{s}{d} MiB{s}", .{ text, case.mib, billed }), got);
    }
    // Data lines can add up to more than one line may hold.
    var total: usize = 0;
    try t.expectError(error.StreamLimit, common.countPayload(&total, 8 * mib + 1, common.responses_event_limit));
    try common.countPayload(&total, 8 * mib, common.responses_event_limit);
    try common.countPayload(&total, 8 * mib, common.responses_event_limit);
    try t.expectError(error.StreamLimit, common.countPayload(&total, 1, common.responses_event_limit)); // 16 MiB in all
}
