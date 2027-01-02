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

    // The frame keeps a wait that is longer than the remaining attempts.
    for ([_][]const u8{ "2778", "172800" }, [_]u32{ 2_778_000, 172_800_000 }) |header, ms| {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(try std.fmt.allocPrint(a,
            \\{{"type":"error","status":429,"headers":{{"Retry-After":"{s}"}},"error":{{"code":429,"message":"Rate limit exceeded"}}}}
        , .{header}));
        try t.expectEqual(ms, x.result.?.failed.why.retry_after);
        var budget = seg.Budget.init(.auto);
        try budget.issue(.{});
        try t.expectEqual(seg.Decision.too_long, budget.failed(.{}, x.result.?.failed.why, false, 0));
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

test "a flat Responses error event keeps its redacted message" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_][2][]const u8{
        .{ "{\"type\":\"error\",\"code\":\"server_error\",\"message\":\"busy secret\"}", "server_error: busy [redacted]" },
        .{ "{\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"nested\"},\"message\":\"flat\"}", "server_error: nested" },
        .{ "{\"type\":\"error\",\"code\":\"server_error\",\"message\":7}", "server_error" },
    }) |case| {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = ar.allocator(), .secrets = .{ .key = "secret" } } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        try x.feedResponses(case[0]);
        var buf: [seg.Failure.description_limit]u8 = undefined;
        try t.expectEqualStrings(case[1], try x.result.?.failed.why.describe(&buf, false));
    }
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
    try t.expectEqualStrings("protocol: transport MessageTooLong: an event or SSE line is over 1 MiB", try seg.readFailure(error.MessageTooLong, common.event_limit).describe(&buf, false));
    const limited = seg.protocolFailure("chat_completions", error.StreamLimit, "response.reasoning_summary_text.delta", .{}, common.event_limit);
    try t.expectEqualStrings("protocol: chat_completions StreamLimit: over 1 MiB per event, 16 MiB per response, 1,024 items or 128 nesting levels (type=response.reasoning_summary_text.delta)", try limited.describe(&buf, false));
    const redacted = seg.protocolFailure("responses", error.UnexpectedToken, Exchange.peekType("{\"type\":\"my-secret-key\"}"), .{ .key = "my-secret-key" }, common.event_limit);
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

test "only an idle timeout after a full send counts, and the second one ends the retries" {
    const t = std.testing;
    var x: Exchange = .{ .stream = .{ .responses = .{ .arena = t.allocator } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 300_000 }, .phase = .sent };
    var buf: [seg.Failure.description_limit]u8 = undefined;
    for ([_][]const u8{ "drop: no data for 300 s", "drop: 2 attempts timed out: no data for 300 s" }, 0..) |want, earlier| {
        const f = x.idled(error.Timeout, seg.classify(error.Timeout, false), @intCast(earlier));
        try t.expectEqual(earlier + 1, f.timeouts);
        try t.expectEqualStrings(want, try f.describe(&buf, false));
    }
    for ([_]anyerror{ error.Silence, error.EndOfStream, error.Canceled }) |err| try t.expectEqual(0, x.idled(err, seg.classify(err, false), 0).timeouts);
    try t.expectEqual(0, x.idled(error.Timeout, .{ .kind = .http, .status = 401 }, 0).timeouts);
    for ([_]seg.Phase{ .opening, .upgrade, .upload }) |phase| {
        x.phase = phase;
        try t.expectEqual(0, x.idled(error.Timeout, seg.openFailure(error.Timeout, phase == .upgrade, phase, "", .{}), 0).timeouts);
    }
    var b = seg.Budget.init(.sse);
    for ([_]seg.Failure{ .{ .kind = .drop }, .{ .kind = .drop, .timeouts = 1, .partial = true }, .{ .kind = .http, .status = 503 }, .{ .kind = .drop, .partial = true } }) |f| {
        try b.issue(.{});
        try t.expect(b.failed(.{}, f, false, 0) == .retry);
    }
    try b.issue(.{});
    try t.expectEqual(1, b.timeouts);
    try t.expectEqual(seg.Decision.stop, b.failed(.{}, .{ .kind = .drop, .timeouts = b.timeouts + 1, .partial = true }, false, 0));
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

test "an incomplete response names its reason on SSE, WebSocket and Chat" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const fields = "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":";
    for ([_][2][]const u8{
        .{ fields ++ "\"max_output_tokens\"}}}", "incomplete: output limit reached" },
        .{ fields ++ "\"content_filter\"}}}", "incomplete: content_filter" },
        .{ fields ++ "\"a\\nsecret-key\"}}}", "incomplete: a\\n[redacted]" },
        .{ fields ++ "\"" ++ @as([300]u8, @splat('x')) ++ "\"}}}", "incomplete: " ++ @as([common.Excerpt.limit]u8, @splat('x')) },
        .{ fields ++ "7}}}", "incomplete" },
        .{ fields ++ "\"content_filter\"},\"error\":{\"message\":\"blocked\"}}}", "incomplete: blocked" },
        .{ "{\"type\":\"response.incomplete\"}", "incomplete" },
        .{ "{\"type\":\"response.incomplete\",\"status\":400,\"response\":{\"error\":{\"code\":\"context_length_exceeded\"},\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}", "http 400: context window exceeded; use /rewind or /branch from an earlier turn; /compact also needs the full history" },
    }) |case| for ([_]bool{ false, true }) |ws| {
        var x: Exchange = .{ .stream = .{ .responses = .{ .arena = a, .secrets = .{ .key = "secret-key", .headers = &.{.{ .name = "X-Route", .value = "limit" }} } } }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
        if (ws) try x.feedResponses(case[0]) else try x.feedSse(.{ .event = null, .data = case[0] });
        const why = x.result.?.failed.why;
        var buf: [seg.Failure.description_limit]u8 = undefined;
        try t.expectEqualStrings(case[1], try why.describe(&buf, false));
        var b = seg.Budget.init(.sse);
        try b.issue(.{});
        try t.expectEqual(seg.Decision.incomplete, b.failed(.{}, why, false, 0));
    };
    const req = try @import("chat.zig").encode(a, .deepseek, "https://example.org/v1/chat/completions", .{ .model = "m" });
    var x: Exchange = .{ .stream = .{ .chat_completions = req.stream }, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
    try x.feedSse(.{ .event = null, .data = "{\"id\":\"c\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"},\"finish_reason\":\"length\"}]}" });
    try x.feedSse(.{ .event = null, .data = "[DONE]" });
    var buf: [seg.Failure.description_limit]u8 = undefined;
    try t.expectEqualStrings("incomplete: output limit reached", try x.result.?.failed.why.describe(&buf, false));
}

test "Exchange preserves served_model and system_fingerprint across complete, failed and interrupted outcomes on all APIs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const headers = [_]std.http.Header{ .{ .name = "X-Empty", .value = "" }, .{ .name = "X-Proxy", .value = "proxy-secret" } };
    const Frame = struct { event: ?[]const u8 = null, data: []const u8 };
    const Case = struct {
        api: Api,
        both_modes: bool = false,
        frames: []const Frame,
        fail: ?seg.Failure = null,
        complete: bool = false,
        why: ?seg.Failure.Kind = null,
        text: ?[]const u8 = null,
        model: ?[]const u8,
        fp: ?[]const u8,
    };
    const resp_created = "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-live\",\"system_fingerprint\":\"fp_resp\"}}";
    const msg_start = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"system_fingerprint\":\"fp_msg\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}";
    for ([_]Case{
        // Responses (SSE & WS): complete, incomplete with reflected secret (does not clobber), canceled, drop.
        .{ .api = .responses, .both_modes = true, .complete = true, .model = "gpt-live", .fp = "fp_resp", .frames = &.{ .{ .data = resp_created }, .{ .data = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}" } } },
        .{ .api = .responses, .both_modes = true, .why = .incomplete, .text = "partial", .model = "gpt-live", .fp = "fp_resp", .frames = &.{ .{ .data = resp_created }, .{ .data = "{\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}" }, .{ .data = "{\"type\":\"response.incomplete\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-api-secret\",\"system_fingerprint\":\"fp-proxy-secret\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}" } } },
        .{ .api = .responses, .both_modes = true, .fail = .{ .kind = .canceled }, .text = "cut", .model = "gpt-live", .fp = "fp_resp", .frames = &.{ .{ .data = resp_created }, .{ .data = "{\"type\":\"response.output_text.delta\",\"delta\":\"cut\"}" } } },
        .{ .api = .responses, .both_modes = true, .fail = .{ .kind = .drop }, .text = "cut", .model = "gpt-live", .fp = "fp_resp", .frames = &.{ .{ .data = resp_created }, .{ .data = "{\"type\":\"response.output_text.delta\",\"delta\":\"cut\"}" } } },
        // Chat Completions: remote error, incomplete finish_reason (length), canceled, reflected secrets -> null.
        .{ .api = .{ .chat_completions = .deepseek }, .why = .remote, .text = "half", .model = "ds-live", .fp = "fp_chat", .frames = &.{ .{ .data = "{\"id\":\"c1\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}" }, .{ .data = "{\"error\":{\"code\":503,\"message\":\"busy\"}}" } } },
        .{ .api = .{ .chat_completions = .deepseek }, .why = .incomplete, .text = "trunc", .model = "ds-live", .fp = "fp_chat", .frames = &.{ .{ .data = "{\"id\":\"c1\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"trunc\"},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}" }, .{ .data = "[DONE]" } } },
        .{ .api = .{ .chat_completions = .deepseek }, .fail = .{ .kind = .canceled }, .model = "ds-live", .fp = "fp_chat", .frames = &.{.{ .data = "{\"id\":\"c2\",\"model\":\"ds-live\",\"system_fingerprint\":\"fp_chat\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"}}]}" }} },
        .{ .api = .{ .chat_completions = .deepseek }, .fail = .{ .kind = .drop }, .model = null, .fp = null, .frames = &.{.{ .data = "{\"id\":\"c3\",\"model\":\"api-secret\",\"system_fingerprint\":\"proxy-secret\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}" }} },
        // Messages: remote error, canceled, absent fp on drop, incomplete (max_tokens & refusal), reflected secrets -> null.
        .{ .api = .messages, .why = .remote, .model = "claude-live", .fp = "fp_msg", .frames = &.{ .{ .event = "message_start", .data = msg_start }, .{ .event = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}" } } },
        .{ .api = .messages, .fail = .{ .kind = .canceled }, .text = "part", .model = "claude-live", .fp = "fp_msg", .frames = &.{ .{ .event = "message_start", .data = msg_start }, .{ .event = "content_block_start", .data = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"part\"}}" } } },
        .{ .api = .messages, .fail = .{ .kind = .drop }, .model = "claude-live", .fp = null, .frames = &.{.{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-live\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" }} },
        .{ .api = .messages, .why = .incomplete, .model = "claude-live", .fp = "fp_msg", .frames = &.{ .{ .event = "message_start", .data = msg_start }, .{ .event = "message_delta", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}" }, .{ .event = "message_stop", .data = "{\"type\":\"message_stop\"}" } } },
        .{ .api = .messages, .why = .incomplete, .model = "claude-live", .fp = "fp_msg", .frames = &.{ .{ .event = "message_start", .data = msg_start }, .{ .event = "message_delta", .data = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}}" }, .{ .event = "message_stop", .data = "{\"type\":\"message_stop\"}" } } },
        .{ .api = .messages, .why = .remote, .model = null, .fp = null, .frames = &.{ .{ .event = "message_start", .data = "{\"type\":\"message_start\",\"message\":{\"model\":\"api-secret\",\"system_fingerprint\":\"proxy-secret\",\"usage\":{\"input_tokens\":4,\"output_tokens\":1}}}" }, .{ .event = "error", .data = "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"boom\"}}" } } },
    }) |case| {
        const url = switch (case.api) {
            .responses => "https://example.com/v1/responses",
            .chat_completions => "https://example.com/v1/chat/completions",
            .messages => "https://example.com/v1/messages",
        };
        const modes: []const seg.Mode = if (case.both_modes) &.{ .sse, .ws } else &.{.sse};
        for (modes) |mode| {
            var session = try Session.init(t.allocator, t.io, .{ .url = url, .key = "api-secret", .headers = &headers, .api = case.api, .mode = mode });
            defer session.deinit();
            const req = try session.prepare(a, try session.budget(true, "alias", null), .{ .model = "alias" });
            var x: Exchange = .{ .stream = req.stream, .obs = .{}, .deadline = .{ .io = t.io, .idle_ms = 1000 } };
            if (case.fail != null) x.phase = .sent;
            for (case.frames) |frame| if (mode == .ws) try x.feedResponses(frame.data) else try x.feedSse(.{ .event = frame.event, .data = frame.data });
            if (case.fail) |why| x.fail(why);
            const got: [2]?[]const u8 = if (case.complete)
                .{ x.result.?.complete.served_model.name(), x.result.?.complete.system_fingerprint.name() }
            else blk: {
                const f = x.result.?.failed;
                if (case.why) |k| try t.expectEqual(k, f.why.kind);
                if (case.fail != null) try t.expect(f.why.partial and ((try f.usage) == null));
                if (case.text) |txt| try t.expectEqualStrings(txt, f.partial.assistant_text);
                break :blk .{ f.served_model.name(), f.system_fingerprint.name() };
            };
            if (case.model) |want| try t.expectEqualStrings(want, got[0].?) else try t.expect(got[0] == null);
            if (case.fp) |want| try t.expectEqualStrings(want, got[1].?) else try t.expect(got[1] == null);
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
