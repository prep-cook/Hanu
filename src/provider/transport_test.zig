const std = @import("std");
const m = @import("hanu_model");
const common = @import("common.zig");
const seg = @import("segment.zig");
const Exchange = @import("exchange.zig");
const tr = @import("transport.zig");
const Session = tr.Session;
const Api = tr.Api;
const Options = tr.Options;

test "interim usage cannot price a drop or cancellation after send" {
    const t = std.testing;
    const latest: common.Usage = .{ .input_tokens = 5, .output_tokens = 2, .reads = 3 };
    for ([_]seg.Failure{ .{ .kind = .drop }, .{ .kind = .canceled } }) |why| {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = t.allocator } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 0 });
        x.phase = .sent;
        x.stream.responses.recordUsage(latest);
        x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 3, .total_tokens = 6 });
        x.fail(why);
        const f = x.result.?.failed;
        try t.expect(f.why.partial and f.why.kind == why.kind);
        try t.expect(try f.usage == null);
        try t.expectEqualDeep(m.MeterSnapshot{}, f.partial.usage);
    }
}

test "invalid stream usage alone leaves usage unknown on drop" {
    const t = std.testing;
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = t.allocator } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    x.stream.responses.recordUsage(.{ .input_tokens = std.math.maxInt(u64), .output_tokens = 1 });
    x.fail(.{ .kind = .drop });
    try t.expect(try x.result.?.failed.usage == null);
}

test "terminal failure usage replaces partial usage and survives teardown" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    x.stream.responses.recordUsage(.{ .input_tokens = 5, .output_tokens = 1 });
    try x.feedResponses(
        \\{"type":"response.failed","response":{"usage":{"input_tokens":5,"output_tokens":4}}}
    );
    x.fail(.{ .kind = .canceled });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(4, (try f.usage).?.output_tokens);
}

test "invalid failed usage keeps the remote retry decision" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    x.feedResponses(
        \\{"type":"response.failed","status":429,"response":{"error":{"code":"rate_limit_exceeded"},"usage":{"input_tokens":2,"output_tokens":1,"total_tokens":5}}}
    ) catch x.fail(.{ .kind = .protocol });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.rate_limit_exceeded, f.why.code);
    try t.expectEqual(429, f.why.status);
    var budget = seg.Budget.init(.sse);
    try budget.issue(.{});
    try t.expect(budget.failed(.{}, f.why, false, 0) == .retry);
    try t.expectError(error.InvalidUsage, f.usage);
}

test "terminal completion survives a retryable teardown error" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator() } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    x.stream.responses.recordUsage(.{ .input_tokens = 1, .output_tokens = 0 });
    try x.feedResponses(
        \\{"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":2,"output_tokens":1}}}
    );
    x.fail(.{ .kind = .drop });
    try t.expect(x.result.? == .complete);
    try t.expectEqual(2, x.result.?.complete.usage.?.input_tokens);
    try t.expectEqualDeep(x.result.?.complete.usage, try x.stream.responses.latest_usage);
}

test "SSE and WebSocket errors redact gateway keys and headers" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]Api{ .responses, .{ .chat_completions = .glm }, .responses }, [_]seg.Mode{ .sse, .sse, .ws }) |api, mode| {
        var session = try Session.init(t.allocator, t.io, .{
            .url = if (api == .responses) "https://example.com/responses" else "https://example.com/chat/completions",
            .key = "test-secret",
            .headers = &.{.{ .name = "X-Proxy", .value = "proxy-value" }},
            .api = api,
            .mode = mode,
        });
        defer session.deinit();
        const req = try session.prepare(ar.allocator(), try session.budget(true, "alias", null), .{ .model = "alias" });
        var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        const data =
            \\{"type":"error","status":400,"error":{"message":"invalid test-secret proxy-value"}}
        ;
        if (mode == .ws) try x.feedResponses(data) else try x.feedSse(.{ .event = null, .data = data });
        var buf: [256]u8 = undefined;
        try t.expect(std.mem.eql(u8, "http 400: invalid [redacted] [redacted]", try x.result.?.failed.why.describe(&buf, false)));
    }
}

test "Chat drains all sealed calls before DONE over SSE" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{
        .url = "https://example.com/chat/completions",
        .key = "key",
        .api = .{ .chat_completions = .glm },
        .mode = .sse,
    };
    try t.expect(!opts.supportsBackground());
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const b = try session.budget(true, "alias", null);
    try t.expectEqual(.sse, b.mode);
    try t.expectEqual(.sse, b.wire);
    try t.expect(session.prefix(b) == null);
    const req = try session.prepare(ar.allocator(), b, .{ .model = "alias" });
    const Recorder = struct {
        calls: [2][]const u8 = undefined,
        count: usize = 0,
        fn notify(ptr: *anyopaque, n: common.Notice) void {
            const r: *@This() = @ptrCast(@alignCast(ptr));
            r.calls[r.count] = n.ready.call_id;
            r.count += 1;
        }
    };
    var recorder: Recorder = .{};
    var x: Exchange = .{ .stream = req.stream, .obs = .{ .ptr = &recorder, .notify = Recorder.notify }, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try x.feedSse(.{ .event = "message", .data =
        \\{"id":"c","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"bash","arguments":"{\"command\":\"pwd\"}"}},{"index":0,"id":"a","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":1}}
    });
    try t.expectEqual(2, recorder.count);
    try t.expectEqualStrings("a", recorder.calls[0]);
    try t.expectEqualStrings("b", recorder.calls[1]);
    try t.expect(x.result == null);
    try x.feedSse(.{ .event = null, .data = "[DONE]" });
    try t.expectEqual(2, recorder.count);
    try t.expectEqual(2, x.result.?.complete.model.tool_calls.len);
}

test "Messages stream overload retains usage and only a redacted excerpt" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{ .url = "https://example.com/v1/messages", .key = "test-secret", .headers = &.{.{ .name = "X-Proxy", .value = "proxy-value" }}, .api = .messages, .mode = .sse };
    try t.expect(!opts.supportsBackground() and opts.api.billsWrites());
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const req = try session.prepare(ar.allocator(), try session.budget(true, "alias", null), .{ .model = "alias" });
    var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try x.feedSse(.{ .event = "message_start", .data =
        \\{"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1,"cache_read_input_tokens":3,"cache_creation_input_tokens":2}}}
    });
    try x.feedSse(.{ .event = "error", .data =
        \\{"type":"error","error":{"type":"overloaded_error","message":"busy test-secret proxy-value"},"request_id":"private"}
    });
    const f = x.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.overloaded, f.why.code);
    try t.expectEqual(10, (try f.usage).?.input_tokens);
    var buf: [256]u8 = undefined;
    try t.expect(std.mem.eql(u8, "http 529: busy [redacted] [redacted]", try f.why.describe(&buf, false)));
}

test "Session.init rejects keys over 8192 bytes and accepts empty key for offline use" {
    const t = std.testing;
    var offline = try Session.init(t.allocator, t.io, .{ .url = "http://fixture.invalid", .key = "" });
    defer offline.deinit();
    var max_key = try Session.init(t.allocator, t.io, .{ .url = "https://example.com/v1/responses", .key = &@as([8192]u8, @splat('x')) });
    defer max_key.deinit();
    try t.expectError(error.InvalidCredential, Session.init(t.allocator, t.io, .{
        .url = "https://example.com/v1/responses",
        .key = &@as([8193]u8, @splat('x')),
    }));
    try t.expectError(error.InvalidCredential, Session.init(t.allocator, t.io, .{
        .url = "https://example.com/v1/responses",
        .key = "bad key",
    }));
}

test "Messages Exchange keeps invalid usage null on unfinished drop and preserves InvalidUsage on SSE error" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const opts: Options = .{ .url = "https://example.com/v1/messages", .key = "key", .api = .messages, .mode = .sse };
    var session = try Session.init(t.allocator, t.io, opts);
    defer session.deinit();
    const bad_start =
        \\{"type":"message_start","message":{"usage":{"input_tokens":-1,"output_tokens":1}}}
    ;
    const req1 = try session.prepare(ar.allocator(), try session.budget(true, "alias", null), .{ .model = "alias" });
    var dropped: Exchange = .{ .stream = req1.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try dropped.feedSse(.{ .event = "message_start", .data = bad_start });
    dropped.fail(.{ .kind = .drop });
    try t.expect(!dropped.stream.messages.finished);
    try t.expect(try dropped.result.?.failed.usage == null);

    const req2 = try session.prepare(ar.allocator(), try session.budget(true, "alias", null), .{ .model = "alias" });
    var errored: Exchange = .{ .stream = req2.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try errored.feedSse(.{ .event = "message_start", .data = bad_start });
    try errored.feedSse(.{ .event = "error", .data =
        \\{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}
    });
    const f = errored.result.?.failed;
    try t.expectEqual(.remote, f.why.kind);
    try t.expectEqual(.rate_limit_exceeded, f.why.code);
    try t.expectEqual(429, f.why.status);
    try t.expectError(error.InvalidUsage, f.usage);
}

test "gateway headers keep one User-Agent slot and separate Messages auth from Bearer" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const extra = [_]std.http.Header{ .{ .name = "user-AGENT", .value = "custom" }, .{ .name = "X-Proxy", .value = "local" } };
    for ([_]Api{ .responses, .{ .chat_completions = .kimi }, .messages }) |api| {
        var headers: std.ArrayList(std.http.Header) = .empty;
        try t.expectEqualStrings("custom", try api.appendHeaders(ar.allocator(), &headers, "fixture", &extra, "default"));
        try t.expectEqualDeep(extra[1], headers.items[0]);
        if (api == .messages) {
            try t.expectEqualDeep(@as([]const std.http.Header, &.{
                .{ .name = "x-api-key", .value = "fixture" },
                .{ .name = "anthropic-version", .value = "2023-06-01" },
            }), headers.items[1..]);
        } else try t.expectEqualDeep(@as([]const std.http.Header, &.{.{ .name = "Authorization", .value = "Bearer fixture" }}), headers.items[1..]);
    }
}

test "HTTP heads require identity bodies and expose each Retry-After including invalid duplicates" {
    const t = std.testing;
    const http = @import("http.zig");
    const head = try std.http.Client.Response.Head.parse("HTTP/1.1 429 Too Many Requests\r\nContent-Type: Application/JSON ; charset=utf-8\r\nRetry-After: 30\r\nretry-after: broken\r\n\r\n");
    try t.expect(http.isContentType(head, "application/json"));
    try t.expect(!http.isContentType(head, "text/event-stream"));
    var it = head.iterateHeaders();
    try t.expectEqual(2500, http.nextRetryAfter(&it, t.io, 2500).?.ms.?);
    try t.expect(http.nextRetryAfter(&it, t.io, 2500).?.ms == null);
    try t.expect(http.nextRetryAfter(&it, t.io, 2500) == null);
    const zipped = try std.http.Client.Response.Head.parse("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: gzip\r\n\r\n");
    try t.expect(!http.isContentType(zipped, "text/event-stream"));
}

test "Responses error frames tolerate numeric codes, string errors, gRPC status, and Retry-After headers" {
    const t = std.testing;
    const codec = @import("codec.zig");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Numeric error.code (503 / 429) must remain retryable remote failures, never unretryable protocol errors.
    {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(
            \\{"type":"error","status":503,"error":{"code":503,"message":"No available upstream accounts","status":"INTERNAL"}}
        );
        const why = x.result.?.failed.why;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqual(@as(u16, 503), why.status);
        try t.expectEqual(common.FailureCode.server_error, why.code);
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings("http 503: No available upstream accounts", try why.describe(&buf, false));
        var budget = seg.Budget.init(.auto);
        try budget.issue(.{});
        try t.expect(budget.failed(.{}, why, false, 0) == .retry);
    }

    // WS error frame carrying headers.Retry-After enforces the retry delay floor.
    {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(
            \\{"type":"error","status":429,"headers":{"Retry-After":"12"},"error":{"code":429,"message":"Rate limit exceeded","status":"RESOURCE_EXHAUSTED"}}
        );
        const why = x.result.?.failed.why;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqual(@as(u16, 429), why.status);
        try t.expectEqual(common.FailureCode.rate_limit_exceeded, why.code);
        try t.expectEqual(@as(?u32, 12_000), why.retry_after);
        var budget = seg.Budget.init(.auto);
        try budget.issue(.{});
        try t.expectEqual(seg.Decision{ .retry = 12_000 }, budget.failed(.{}, why, false, 0));
    }

    // Bare string error and missing top-level numeric status still decode cleanly.
    {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(
            \\{"type":"error","status":"503","error":"upstream temporarily unavailable"}
        );
        const why = x.result.?.failed.why;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqual(@as(u16, 503), why.status);
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings("http 503: upstream temporarily unavailable", try why.describe(&buf, false));
    }
    {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(
            \\{"type":"error","error":{"status":"RESOURCE_EXHAUSTED","message":"quota busy"}}
        );
        const why = x.result.?.failed.why;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqual(@as(u16, 0), why.status);
        try t.expectEqual(common.FailureCode.rate_limit_exceeded, why.code);
        var budget = seg.Budget.init(.auto);
        try budget.issue(.{});
        try t.expect(budget.failed(.{}, why, false, 0) == .retry);
    }

    // Unlisted HTTP status (402) stays non-retryable even when a transient code/status string is present.
    {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(
            \\{"type":"error","status":402,"error":{"code":402,"status":"INTERNAL","message":"billing required"}}
        );
        const why = x.result.?.failed.why;
        try t.expectEqual(@as(u16, 402), why.status);
        var budget = seg.Budget.init(.auto);
        try budget.issue(.{});
        try t.expectEqual(seg.Decision.stop, budget.failed(.{}, why, false, 0));
    }

    try t.expectEqual(common.FailureCode.server_error, codec.httpError(a,
        \\{"error":{"code":503}}
    ));
    try t.expectEqual(common.FailureCode.rate_limit_exceeded, codec.httpError(a,
        \\{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}
    ));
}

test "Chat and Messages error frames tolerate numeric codes and bare string errors" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    for ([_]struct { api: Api, url: []const u8, payload: []const u8, want: []const u8 }{
        .{
            .api = .{ .chat_completions = .deepseek },
            .url = "https://example.com/chat/completions",
            .payload = "{\"error\":{\"code\":503,\"message\":\"backend busy\",\"status\":\"INTERNAL\"}}",
            .want = "http 503: backend busy",
        },
        .{
            .api = .{ .chat_completions = .deepseek },
            .url = "https://example.com/chat/completions",
            .payload = "{\"error\":\"service unavailable\",\"status\":503}",
            .want = "http 503: service unavailable",
        },
        .{
            .api = .messages,
            .url = "https://example.com/v1/messages",
            .payload = "{\"type\":\"error\",\"error\":{\"code\":503,\"message\":\"backend busy\"}}",
            .want = "http 503: backend busy",
        },
        .{
            .api = .messages,
            .url = "https://example.com/v1/messages",
            .payload = "{\"type\":\"error\",\"error\":\"busy key\",\"status\":503}",
            .want = "http 503: busy [redacted]",
        },
    }) |case| {
        var session = try Session.init(t.allocator, t.io, .{ .url = case.url, .key = "key", .api = case.api, .mode = .sse });
        defer session.deinit();
        const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
        var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedSse(.{ .event = if (case.api == .messages) "error" else null, .data = case.payload });
        const why = x.result.?.failed.why;
        try t.expectEqual(.remote, why.kind);
        try t.expectEqual(@as(u16, 503), why.status);
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings(case.want, try why.describe(&buf, false));
        var budget = seg.Budget.init(.sse);
        try budget.issue(.{});
        try t.expect(budget.failed(.{}, why, false, 0) == .retry);
    }
}

test "transient socket errors classify as drop while protocol failures carry redacted stage diagnostics" {
    const t = std.testing;
    for ([_]anyerror{
        error.BrokenPipe,
        error.ConnectionAborted,
        error.SocketNotConnected,
        error.NetworkDown,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
    }) |err| {
        try t.expectEqual(seg.Failure.Kind.drop, seg.classify(err, false).kind);
    }
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("protocol: handshake InvalidUpgrade", try seg.classify(error.InvalidUpgrade, true).describe(&buf, false));
    try t.expectEqualStrings("protocol: transport MessageTooLong", try seg.classify(error.MessageTooLong, false).describe(&buf, false));
    const redacted = seg.protocolFailure("responses", error.UnexpectedToken, Exchange.peekType("{\"type\":\"my-secret-key\"}"), .{ .key = "my-secret-key" });
    try t.expectEqualStrings("protocol: responses UnexpectedToken (type=[redacted])", try redacted.describe(&buf, false));
}

test "private, refusal and custom tool deltas reset the silence deadline without previews" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    for ([_][]const u8{ "reasoning_text", "refusal", "custom_tool_call_input" }) |kind| {
        x.deadline.silence_until_ms.store(1, .release);
        try x.feedResponses(try a.print("{{\"type\":\"response.{s}.delta\",\"delta\":\"\"}}", .{kind}));
        try t.expectEqual(1, x.deadline.silence_until_ms.load(.acquire));
        try x.feedResponses(try a.print("{{\"type\":\"response.{s}.delta\",\"delta\":\"private\"}}", .{kind}));
        try t.expect(x.deadline.silence_until_ms.load(.acquire) > 1);
    }
    try t.expectEqual(0, x.stream.responses.partial().assistant_text.len);
    try t.expectEqual(0, x.stream.responses.partial().reasoning_summary.len);
}

test "connection diagnostics name the redacted gateway and preserve retry classification" {
    const t = std.testing;
    const Io = std.Io;
    const net = Io.net;
    const Mock = struct {
        fn lookup(_: ?*anyopaque, host: net.HostName, q: *Io.Queue(net.HostName.LookupResult), opts: net.HostName.LookupOptions) net.HostName.LookupError!void {
            defer q.close(t.io);
            if (std.mem.eql(u8, host.bytes, "missing.invalid")) return error.UnknownHostName;
            q.putOne(t.io, .{ .address = .{ .ip4 = .loopback(opts.port) } }) catch unreachable;
        }
        fn connect(_: ?*anyopaque, addr: *const net.IpAddress, _: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
            if (addr.getPort() == 8318) try t.io.sleep(.fromSeconds(2), .awake);
            return error.ConnectionRefused;
        }
    };
    var io = t.io;
    var table = io.vtable.*;
    table.netLookup = Mock.lookup;
    table.netConnectIp = Mock.connect;
    io.vtable = &table;
    for ([_][]const u8{ "127.0.0.1:8317", "127.0.0.1:8318", "missing.invalid" }, [_][]const u8{ "connection refused", "connection timed out", "DNS lookup failed" }) |host, expected| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var s = try Session.init(t.allocator, io, .{
            .url = try a.print("http://{s}/secret/proxy-key/v1/responses", .{host}),
            .key = "secret",
            .headers = &.{.{ .name = "X-Proxy", .value = "proxy-key" }},
            .open_timeout_ms = 300,
            .mode = .sse,
        });
        defer s.deinit();
        var fence: tr.Fence = .{};
        var b = try s.budget(true, "test", null);
        try b.issue(.{});
        const req = try s.prepare(a, b, .{ .model = "test" });
        const f = (try s.attempt(req, fence.issue(), .{})).failed.why;
        try t.expect(s.afterFailure(&b, f, false) == .retry);
        var buf: [seg.Failure.description_limit]u8 = undefined;
        const detail = try f.describe(&buf, false);
        try t.expect(std.mem.find(u8, detail, try a.print("http://{s}/[redacted]/[redacted]/v1: {s}", .{ host, expected })) != null);
        try t.expect(std.mem.find(u8, detail, "base_url") != null);
    }
}

test "context overflow diagnostics work with a code or a provider message and never authorize retries" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try x.feedResponses(
        \\{"type":"response.failed","response":{"error":{"code":"context_length_exceeded"}}}
    );
    var incomplete: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try incomplete.feedResponses(
        \\{"type":"response.incomplete","response":{"incomplete_details":{"reason":"context_length_exceeded"}}}
    );
    const body = "{\"error\":{\"code\":\"context_length_exceeded\"}}";
    for ([_]seg.Failure{
        x.result.?.failed.why,
        incomplete.result.?.failed.why,
        .{ .kind = .http, .status = 400, .code = @import("messages.zig").httpError(a, body) },
        .{ .kind = .http, .status = 400, .code = @import("codec.zig").httpError(a, body) },
        .{ .kind = .http, .status = 400, .code = @import("chat.zig").httpError(a, body) },
        .{ .kind = .http, .status = 400, .excerpt = .fromText("prompt is too long: 12000 tokens", .{}) },
    }) |f| {
        var b = seg.Budget.init(.sse);
        try b.issue(.{});
        const decision = b.failed(.{}, f, false, 0);
        try t.expect(decision == .stop or decision == .incomplete);
        var buf: [seg.Failure.description_limit]u8 = undefined;
        const detail = try f.describe(&buf, false);
        for ([_][]const u8{ "/rewind", "/branch", "earlier turn", "/compact", "full history" }) |word| try t.expect(std.mem.find(u8, detail, word) != null);
    }
}

test "Messages stop diagnostics name the model setting or the context recovery commands" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "max_tokens", "model_context_window_exceeded" }, [_][]const u8{ "max_tokens", "/rewind" }) |reason, hint| {
        const req = try @import("messages.zig").encode(a, "https://example.org/v1/messages", .{ .model = "m" });
        var x: Exchange = .{ .stream = .{ .messages = req.stream }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedSse(.{ .event = null, .data = "{\"type\":\"message_start\",\"message\":{}}" });
        try x.feedSse(.{ .event = null, .data = try std.json.Stringify.valueAlloc(a, .{ .type = "message_delta", .delta = .{ .stop_reason = reason } }, .{}) });
        try x.feedSse(.{ .event = null, .data = "{\"type\":\"message_stop\"}" });
        var buf: [seg.Failure.description_limit]u8 = undefined;
        const detail = try x.result.?.failed.why.describe(&buf, false);
        try t.expect(std.mem.find(u8, detail, hint) != null);
    }
}

test "Exchange preserves served_model and system_fingerprint across complete, failed and interrupted outcomes on all APIs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const headers = [_]std.http.Header{
        .{ .name = "X-Empty", .value = "" },
        .{ .name = "X-Proxy", .value = "proxy-secret" },
    };

    // 1. Responses (SSE and WS): complete, remote incomplete/failed, and mid-stream cancel/drop.
    for ([_]seg.Mode{ .sse, .ws }) |mode| {
        var session = try Session.init(t.allocator, t.io, .{
            .url = "https://example.com/v1/responses",
            .key = "api-secret",
            .headers = &headers,
            .api = .responses,
            .mode = mode,
        });
        defer session.deinit();

        const feedResp = struct {
            fn feed(x: *Exchange, is_ws: bool, raw: []const u8) !void {
                if (is_ws) try x.feedResponses(raw) else try x.feedSse(.{ .event = null, .data = raw });
            }
        }.feed;

        // Complete
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try feedResp(&x, mode == .ws, "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-live\",\"system_fingerprint\":\"fp_resp_1\"}}");
            try feedResp(&x, mode == .ws, "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}");
            const done = x.result.?.complete;
            try t.expectEqualStrings("gpt-live", done.served_model.name().?);
            try t.expectEqualStrings("fp_resp_1", done.system_fingerprint.name().?);
        }
        // Failed (remote incomplete with attempted secret reflection does not clobber valid observation)
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try feedResp(&x, mode == .ws, "{\"type\":\"response.created\",\"response\":{\"id\":\"r2\",\"model\":\"gpt-live\",\"system_fingerprint\":\"fp_resp_2\"}}");
            try feedResp(&x, mode == .ws, "{\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}");
            try feedResp(&x, mode == .ws, "{\"type\":\"response.incomplete\",\"response\":{\"id\":\"r2\",\"model\":\"gpt-api-secret\",\"system_fingerprint\":\"fp-proxy-secret\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}");
            const f = x.result.?.failed;
            try t.expectEqual(.incomplete, f.why.kind);
            try t.expectEqualStrings("partial", f.partial.assistant_text);
            try t.expectEqualStrings("gpt-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_resp_2", f.system_fingerprint.name().?);
        }
        // Interrupted (cancel / drop after send)
        for ([_]seg.Failure{ .{ .kind = .canceled }, .{ .kind = .drop } }) |why| {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            x.phase = .sent;
            try feedResp(&x, mode == .ws, "{\"type\":\"response.created\",\"response\":{\"id\":\"r3\",\"model\":\"gpt-live\",\"system_fingerprint\":\"fp_resp_3\"}}");
            try feedResp(&x, mode == .ws, "{\"type\":\"response.output_text.delta\",\"delta\":\"cut\"}");
            x.fail(why);
            const f = x.result.?.failed;
            try t.expect(f.why.partial);
            try t.expect(try f.usage == null);
            try t.expectEqualStrings("cut", f.partial.assistant_text);
            try t.expectEqualStrings("gpt-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_resp_3", f.system_fingerprint.name().?);
        }
    }

    // 2. Chat Completions: complete, remote failed/incomplete, and interrupted.
    {
        var session = try Session.init(t.allocator, t.io, .{
            .url = "https://example.com/v1/chat/completions",
            .key = "api-secret",
            .headers = &headers,
            .api = .{ .chat_completions = .deepseek },
            .mode = .sse,
        });
        defer session.deinit();

        // Remote error after metadata frame
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try x.feedSse(.{ .event = null, .data = "{\"id\":\"c1\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat_fail\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}" });
            try x.feedSse(.{ .event = null, .data = "{\"error\":{\"code\":503,\"message\":\"busy\"}}" });
            const f = x.result.?.failed;
            try t.expectEqual(.remote, f.why.kind);
            try t.expectEqualStrings("half", f.partial.assistant_text);
            try t.expectEqualStrings("ds-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_chat_fail", f.system_fingerprint.name().?);
        }
        // Incomplete finish_reason (length) preserves served_model and system_fingerprint
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try x.feedSse(.{ .event = null, .data = "{\"id\":\"c1b\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat_len\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"trunc\"},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}" });
            try x.feedSse(.{ .event = null, .data = "[DONE]" });
            const f = x.result.?.failed;
            try t.expectEqual(.incomplete, f.why.kind);
            try t.expectEqualStrings("trunc", f.partial.assistant_text);
            try t.expectEqualStrings("ds-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_chat_len", f.system_fingerprint.name().?);
        }
        // Interrupted after send
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            x.phase = .sent;
            try x.feedSse(.{ .event = null, .data = "{\"id\":\"c2\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat_int\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"}}]}" });
            x.fail(.{ .kind = .canceled });
            const f = x.result.?.failed;
            try t.expect(f.why.partial);
            try t.expect(try f.usage == null);
            try t.expectEqualStrings("ds-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_chat_int", f.system_fingerprint.name().?);
        }
        // Reflected secrets stay null on failed outcome
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            x.phase = .sent;
            try x.feedSse(.{ .event = null, .data = "{\"id\":\"c3\",\"model\":\"api-secret\",\"system_fingerprint\":\"proxy-secret\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}" });
            x.fail(.{ .kind = .drop });
            const f = x.result.?.failed;
            try t.expect(f.served_model.name() == null);
            try t.expect(f.system_fingerprint.name() == null);
        }
    }

    // 3. Messages: complete, remote error, and interrupted (both with and without system_fingerprint).
    {
        var session = try Session.init(t.allocator, t.io, .{
            .url = "https://example.com/v1/messages",
            .key = "api-secret",
            .headers = &headers,
            .api = .messages,
            .mode = .sse,
        });
        defer session.deinit();

        // Remote error after message_start
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try x.feedSse(.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"system_fingerprint\":\"fp_msg_err\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" });
            try x.feedSse(.{ .event = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}" });
            const f = x.result.?.failed;
            try t.expectEqual(.remote, f.why.kind);
            try t.expectEqualStrings("claude-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_msg_err", f.system_fingerprint.name().?);
        }
        // Interrupted after send
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            x.phase = .sent;
            try x.feedSse(.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"system_fingerprint\":\"fp_msg_int\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" });
            try x.feedSse(.{ .event = "content_block_start", .data = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"part\"}}" });
            x.fail(.{ .kind = .canceled });
            const f = x.result.?.failed;
            try t.expect(f.why.partial);
            try t.expect(try f.usage == null);
            try t.expectEqualStrings("part", f.partial.assistant_text);
            try t.expectEqualStrings("claude-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_msg_int", f.system_fingerprint.name().?);
        }
        // Absent system_fingerprint on Messages stays null on failed outcome
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            x.phase = .sent;
            try x.feedSse(.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" });
            x.fail(.{ .kind = .drop });
            const f = x.result.?.failed;
            try t.expectEqualStrings("claude-live", f.served_model.name().?);
            try t.expect(f.system_fingerprint.name() == null);
        }
        // Incomplete stop reasons (max_tokens / refusal) preserve served_model & system_fingerprint, while reflected secrets stay null
        for ([_][]const u8{ "max_tokens", "refusal" }) |reason| {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try x.feedSse(.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"system_fingerprint\":\"fp_msg_inc\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" });
            try x.feedSse(.{ .event = "message_delta", .data = try a.print("{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}}}}", .{reason}) });
            try x.feedSse(.{ .event = "message_stop", .data = "{\"type\":\"message_stop\"}" });
            const f = x.result.?.failed;
            try t.expectEqual(.incomplete, f.why.kind);
            try t.expectEqualStrings("claude-live", f.served_model.name().?);
            try t.expectEqualStrings("fp_msg_inc", f.system_fingerprint.name().?);
        }
        {
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            try x.feedSse(.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"api-secret\",\"system_fingerprint\":\"proxy-secret\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" });
            try x.feedSse(.{ .event = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"boom\"}}" });
            const f = x.result.?.failed;
            try t.expect(f.served_model.name() == null);
            try t.expect(f.system_fingerprint.name() == null);
        }
    }
}

fn withPrefix(model: []const u8, hash: *const [64]u8) !Session {
    const t = std.testing;
    var s = try Session.init(t.allocator, t.io, .{ .mode = .ws, .url = "http://127.0.0.1:9/responses", .key = "" });
    errdefer s.deinit();
    _ = try s.budget(true, model, hash);
    s.previous = try t.allocator.dupe(u8, "prefix");
    return s;
}

test "WS same model with changed prompt drops prefix at next request" {
    const t = std.testing;
    var hash = m.BlobHash.of("first").hex();
    var s = try withPrefix("A", &hash);
    defer s.deinit();
    hash = m.BlobHash.of("second").hex();
    const b = try s.budget(true, "A", &hash);
    try t.expect(s.prefix(b) == null);
    try t.expectEqualStrings(&hash, &s.last_prompt_hash.?);
}

test "WS same model and prompt retain prefix across request boundaries" {
    const t = std.testing;
    const hash = m.BlobHash.of("same").hex();
    var s = try withPrefix("A", &hash);
    defer s.deinit();
    try t.expectEqualStrings("prefix", s.prefix(try s.budget(false, "A", null)).?);
    try t.expectEqualStrings("prefix", s.prefix(try s.budget(true, "A", &hash)).?);
}

test "WS unsent A B A compares against owned last request identity" {
    const t = std.testing;
    var model = "A".*;
    var hash = m.BlobHash.of("A").hex();
    var s = try withPrefix(&model, &hash);
    defer s.deinit();
    model = "B".*;
    hash = m.BlobHash.of("B").hex();
    try t.expectEqualStrings("A", s.last_model.?);
    try t.expectEqualStrings(&m.BlobHash.of("A").hex(), &s.last_prompt_hash.?);
    model = "A".*;
    hash = m.BlobHash.of("A").hex();
    try t.expectEqualStrings("prefix", s.prefix(try s.budget(true, &model, &hash)).?);
    try t.expect(s.prefix(try s.budget(true, "B", &hash)) == null);
}
