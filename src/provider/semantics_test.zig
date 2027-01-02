const std = @import("std");
const t = std.testing;
const m = @import("hanu_model");
const c = @import("codec.zig");
const http = @import("http.zig");
const common = @import("common.zig");
const seg = @import("segment.zig");

test "Responses advertises an optional Bash description and replays it with the command" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const body = try c.encode(a, .sse, .{ .model = "m" }, null);
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
    const schema = root.get("tools").?.array.items[0].object.get("parameters").?.object;
    try t.expect(!schema.get("additionalProperties").?.bool);
    const required = schema.get("required").?.array.items;
    try t.expectEqual(1, required.len);
    try t.expectEqualStrings("command", required[0].string);
    const prop = schema.get("properties").?.object.get("description") orelse return error.MissingDescription;
    try t.expectEqualStrings("string", prop.object.get("type").?.string);

    const history = try c.rows(a,
        \\{"kind":"assistant","tool_calls":[{"call_id":"x","args":{"command":"pwd","description":"Show the current working directory"}}]}
        \\{"kind":"tool_output","call_id":"x","output":"/"}
    , null);
    const replay = try c.encode(a, .ws, .{ .model = "m", .history = history }, null);
    const input = (try std.json.parseFromSliceLeaky(std.json.Value, a, replay, .{})).object.get("input").?.array.items;
    const args = input[0].object.get("arguments").?.string;
    try t.expectEqualStrings(
        \\{"command":"pwd","timeout_s":120,"description":"Show the current working directory"}
    , args);
}

test "failed and incomplete responses retain validated usage" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    inline for (.{ "failed", "incomplete" }) |kind| {
        var s: c.Stream = .{ .arena = ar.allocator() };
        const update = try s.feed("{\"type\":\"response." ++ kind ++ "\",\"response\":{\"usage\":{\"input_tokens\":5,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4}}}}");
        try t.expect(update == .failed);
        const u = (try s.latest_usage).?;
        try t.expectEqual(5, u.input_tokens);
        try t.expectEqual(4, u.reads.?);
        try t.expectEqual(2, u.output_tokens);
        var bad: c.Stream = .{ .arena = ar.allocator() };
        const invalid = try bad.feed("{\"type\":\"response." ++ kind ++ "\",\"response\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":4}}}}");
        try t.expect(invalid == .failed);
        try t.expectError(error.InvalidUsage, bad.latest_usage);
    }
}

test "Responses keeps an answer without usable usage, but a failed event is never free" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    inline for (.{
        "",
        ",\"usage\":null",
        ",\"usage\":{}",
        ",\"usage\":[]",
        ",\"usage\":{\"input_tokens\":5}",
        ",\"usage\":{\"input_tokens\":-5,\"output_tokens\":2}",
        ",\"usage\":{\"input_tokens\":18446744073709551616.0,\"output_tokens\":2}",
        ",\"usage\":{\"input_tokens\":5,\"output_tokens\":\"2\"}",
        ",\"usage\":{\"input_tokens\":5,\"output_tokens\":2,\"total_tokens\":9}",
        ",\"usage\":{\"input_tokens\":5,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":6}}",
    }, 0..) |report, i| {
        var s: c.Stream = .{ .arena = ar.allocator() };
        const done = (try s.feed("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]" ++ report ++ "}}")).completed;
        try t.expectEqualStrings("ok", done.model.assistant_text);
        try t.expect(done.usage == null);
        try t.expectEqualDeep(m.MeterSnapshot{}, done.model.usage);

        var failed: c.Stream = .{ .arena = ar.allocator() };
        const update = try failed.feed("{\"type\":\"response.failed\",\"status\":429,\"response\":{\"status\":\"failed\"" ++ report ++ "}}");
        try t.expectEqual(429, update.failed.status);
        if (i < 2) try t.expect(try failed.latest_usage == null) else try t.expectError(error.InvalidUsage, failed.latest_usage);
    }
    var zero: c.Stream = .{ .arena = ar.allocator() };
    const done = (try zero.feed("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":0,\"output_tokens\":2}}}")).completed;
    try t.expectEqual(2, done.usage.?.output_tokens);
    try t.expectError(error.InvalidFinish, zero.feed("{\"type\":\"response.completed\"}"));
}

test "Responses charges cache writes once and never at the input rate" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const scale = m.Price.scale;
    const full: m.Price = .{ .input = 4 * scale, .cached_input = scale, .cache_write = 5 * scale, .output = 8 * scale };
    var bare = full;
    bare.cache_write = null;
    // Ten input tokens include three reads and the writes.
    inline for (.{ "", ",\"cache_write_tokens\":null", ",\"cache_write_tokens\":0", ",\"cache_write_tokens\":2", ",\"cache_write_tokens\":7", ",\"cache_write_tokens\":8" }, [_]?u64{ 87, 87, 87, 89, 94, null }, [_]?u64{ 87, 87, 87, null, null, null }) |writes, cost, unpriced| {
        const report = "\"usage\":{\"input_tokens\":10,\"output_tokens\":7,\"total_tokens\":17,\"input_tokens_details\":{\"cached_tokens\":3" ++ writes ++ "}}";
        var s: c.Stream = .{ .arena = ar.allocator() };
        const done = (try s.feed("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]," ++ report ++ "}}")).completed;
        var failed: c.Stream = .{ .arena = ar.allocator() };
        _ = try failed.feed("{\"type\":\"response.failed\",\"response\":{" ++ report ++ "}}");
        const u = done.usage.?;
        // An impossible split keeps the token counts of an answer only.
        if (u.writes == null) try t.expectError(error.InvalidUsage, failed.latest_usage) else try t.expectEqualDeep(u, (try failed.latest_usage).?);
        for ([_]m.Price{ full, bare }, [_]?u64{ cost, unpriced }) |price, want| {
            var meter = u.snapshot();
            price.charge(&meter, u.reads != null, u.writes);
            try t.expectEqualDeep(m.MeterSnapshot{ .input = 10, .context = 10, .cached = 3, .output = 7, .cost_microusd = want }, meter);
        }
    }
    inline for (.{ "-1", "\"2\"", "{}", "18446744073709551616.0" }) |bad| {
        var s: c.Stream = .{ .arena = ar.allocator() };
        const done = (try s.feed("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":7,\"input_tokens_details\":{\"cache_write_tokens\":" ++ bad ++ "}}}}")).completed;
        try t.expect(done.usage == null);
    }
}

test "one codec: hydrate authorized reasoning, full vs incremental input and exact usage" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const producer = try common.Producer.init(a, "responses", "http://local/responses", "m");
    var s: c.Stream = .{ .arena = a, .producer = producer };
    _ = try s.feed("{\"type\":\"response.created\",\"response\":{\"id\":\"r\"}}");
    _ = try s.feed("{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"why\"}");
    const turn = (try s.feed("{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs\",\"encrypted_content\":\"cipher\"},{\"type\":\"function_call\",\"call_id\":\"x\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}],\"usage\":{\"input_tokens\":5,\"input_tokens_details\":{\"cached_tokens\":3},\"output_tokens\":2,\"total_tokens\":7}}}")).completed;
    try t.expectEqual(@as(u64, 5), turn.model.usage.context);
    try t.expectEqual(@as(u64, 5), turn.model.usage.input);
    try t.expectEqual(@as(u64, 3), turn.model.usage.cached);
    try t.expectEqual(@as(u64, 2), turn.model.usage.output);
    try t.expectEqualStrings("why", turn.model.reasoning_summary);
    try t.expectEqualStrings("true", turn.model.tool_calls[0].args.command);
    const history = try a.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\",\"tool_calls\":[{{\"call_id\":\"x\",\"args\":{{\"command\":\"true\"}}}}]}}\n{{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":\"ok\"}}\n", .{turn.blobs[0].hash.hex()});
    const in: common.Input = .{
        .model = "m",
        .history = try c.rows(a, history, null),
        .blobs = turn.blobs,
        .producer = producer,
        .cache_key = "session",
    };
    const full = try c.encode(a, .sse, in, null);
    var incremental = in;
    incremental.history = try c.rows(a, history, 1);
    incremental.blobs = &.{};
    const delta = try c.encode(a, .ws, incremental, "r");
    try t.expect(std.mem.find(u8, full, "cipher") != null and std.mem.find(u8, delta, "cipher") == null);
    try t.expect(std.mem.find(u8, delta, "function_call_output") != null and std.mem.find(u8, delta, "previous_response_id") != null);
    var missing = in;
    missing.blobs = &.{};
    try t.expectError(error.PrivateHistoryMismatch, c.encode(a, .ws, missing, null));
    try t.expectError(error.InvalidContinuation, c.encode(a, .ws, in, "r"));
    try t.expectError(error.InvalidContinuation, c.rows(a, history, 3));
    // Pre-fix journals may contain a byte array. Even a replay of one must put a string on the wire.
    incremental.history = try c.rows(a, "{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":[255,65]}", 1);
    const legacy = try std.json.parseFromSliceLeaky(std.json.Value, a, try c.encode(a, .ws, incremental, "r"), .{});
    try t.expectEqualStrings("�A", legacy.object.get("input").?.array.items[0].object.get("output").?.string);
}

test "Responses server_error cannot override HTTP 402 or 409" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const code = c.httpError(ar.allocator(),
        \\{"error":{"code":"server_error"}}
    );
    try t.expectEqual(.server_error, code);
    var b = seg.Budget.init(.sse);
    try b.issue(.{});
    for ([_]u16{ 402, 409 }) |status| {
        try t.expect(b.failed(.{}, .{ .kind = .http, .status = status, .code = code }, false, 0) == .stop);
    }
    try t.expect(b.failed(.{}, .{ .kind = .remote, .code = code }, false, 0) == .retry);
    try t.expect(b.failed(.{}, .{ .kind = .remote, .code = code, .partial = true }, false, 0) == .incomplete);
}

test "HTTP 400 naming an expired WS segment retries WS before generic upgrade fallback" {
    for ([_]common.FailureCode{ .websocket_connection_limit_reached, .previous_response_not_found }) |code| {
        var b = seg.Budget.init(.auto);
        try b.issue(.{});
        try t.expect(b.failed(.{}, .{
            .kind = .http,
            .handshake = true,
            .status = 400,
            .code = code,
        }, false, 0) == .retry);
        try t.expectEqual(seg.Wire.ws, b.wire);
        try t.expectEqual(@as(u8, 1), b.used);
    }
}

test "default retry budget allows ten capped waits after the first attempt" {
    const policy: seg.Policy = .{};
    try t.expectEqual(11, policy.max_attempts);
    try t.expectEqual(60000, policy.max_delay_ms);
    try t.expect(policy.jitter and policy.respect_retry_after);

    var budget = seg.Budget.init(.ws);
    const drop: seg.Failure = .{ .kind = .drop };
    // The largest jitter sample selects the upper bound without sleeping.
    for ([_]u32{ 1, 2, 4, 8, 16, 32, 60, 60, 60, 60 }) |seconds| {
        try budget.issue(policy);
        const decision = budget.failed(policy, drop, false, std.math.maxInt(u32));
        try t.expect(decision == .retry);
        try t.expectEqual(seconds * 1000, decision.retry);
    }
    try budget.issue(policy);
    try t.expect(budget.failed(policy, drop, false, 0) == .stop);
    try t.expectError(error.Exhausted, budget.issue(policy));
}

test "Retry-After accepts seconds and IMF-fixdate only" {
    const instant = 784111777;
    const cap = 5000;
    const date = "Sun, 06 Nov 1994 08:49:37 GMT";
    try t.expectEqual(@as(?u32, 3000), http.retryAfter(date, instant - 3, cap));
    try t.expectEqual(@as(?u32, 0), http.retryAfter(date, instant + 1, cap));
    try t.expectEqual(@as(?u32, 3000), http.retryAfter(" 3\t", instant, cap));
    try t.expectEqual(@as(?u32, cap), http.retryAfter("9999999999999999999999999", 0, cap));
    for ([_][]const u8{ "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994", "broken", "Sun, 31 Feb 1994 08:49:37 GMT", "0.5" }) |invalid| {
        try t.expect(http.retryAfter(invalid, instant - 3, cap) == null);
    }
}

test "a Retry-After longer than the remaining waits stops the request" {
    const instant = 784111777;
    const cap = std.math.maxInt(u32);
    const date = "Sun, 06 Nov 1994 08:49:37 GMT";
    const Case = struct { raw: []const u8, used: u8 = 1, policy: seg.Policy = .{ .jitter = false }, want: seg.Decision };
    for ([_]Case{
        .{ .raw = "2778", .want = .too_long },
        // Ten waits of 60 s are left, then one.
        .{ .raw = "600", .want = .{ .retry = 60_000 } },
        .{ .raw = "601", .want = .too_long },
        .{ .raw = "60", .used = 10, .want = .{ .retry = 60_000 } },
        .{ .raw = "61", .used = 10, .want = .too_long },
        .{ .raw = "2778", .used = 11, .want = .stop },
        .{ .raw = "2778", .policy = .{ .jitter = false, .respect_retry_after = false }, .want = .{ .retry = 1000 } },
        .{ .raw = "2778", .policy = .{ .enabled = false }, .want = .stop },
        .{ .raw = "172800", .want = .too_long },
        .{ .raw = date, .want = .too_long },
        .{ .raw = "9999999999999999999999999", .want = .too_long },
        .{ .raw = "9999999999999999999999999", .policy = .{ .max_attempts = 64, .max_delay_ms = 300_000 }, .want = .too_long },
        .{ .raw = "2778s", .want = .{ .retry = 1000 } },
        .{ .raw = "-2778", .want = .{ .retry = 1000 } },
    }) |case| {
        errdefer std.debug.print("case: {s} after {d}\n", .{ case.raw, case.used });
        var b: seg.Budget = .{ .mode = .sse, .wire = .sse, .used = case.used };
        const f: seg.Failure = .{ .kind = .http, .status = 429, .retry_after = http.retryAfter(case.raw, instant - 2778, cap) };
        try t.expectEqual(case.want, b.failed(case.policy, f, false, 0));
    }
}

test "the error names a long wait before the reason" {
    var buf: [seg.Failure.description_limit]u8 = undefined;
    const reason: common.Excerpt = .fromText("busy", .{});
    for ([_]struct { seg.Failure, []const u8 }{
        .{ .{ .kind = .http, .status = 429, .retry_after = 2_778_000, .excerpt = reason }, "http 429: busy" },
        .{ .{ .kind = .http, .status = 429, .retry_after = 2_778_000, .too_long = true, .excerpt = reason }, "http 429, retry after 46m18s: busy" },
        .{ .{ .kind = .http, .status = 429, .retry_after = http.retryAfter("172800", 0, std.math.maxInt(u32)), .too_long = true }, "http 429, retry after 2880m" },
        .{ .{ .kind = .remote, .code = .rate_limit_exceeded, .retry_after = http.retryAfter("9999999999999999999999999", 0, std.math.maxInt(u32)), .too_long = true, .excerpt = reason }, "rate_limit_exceeded, retry after 71582m47s: busy" },
    }) |case| try t.expectEqualStrings(case[1], try case[0].describe(&buf, false));
}

test "a long Retry-After stops neither the fallback to SSE nor a full resend" {
    const long: seg.Failure = .{ .kind = .http, .handshake = true, .status = 429, .retry_after = 2_778_000 };
    const p: seg.Policy = .{};
    var refused = long;
    refused.status = 426;
    var b: seg.Budget = .{ .mode = .auto, .wire = .ws, .used = 1 };
    try t.expectEqual(seg.Decision{ .retry = 60_000 }, b.failed(p, refused, false, 0));
    try t.expectEqual(.sse, b.wire);

    b = .{ .mode = .auto, .wire = .ws, .used = 3, .handshake_failures = 2 };
    try t.expectEqual(seg.Decision{ .retry = 60_000 }, b.failed(p, long, false, 0));
    try t.expectEqual(.sse, b.wire);

    for ([_]common.FailureCode{ .websocket_connection_limit_reached, .previous_response_not_found }) |code| {
        b = .{ .mode = .auto, .wire = .ws, .used = 1 };
        try t.expectEqual(seg.Decision{ .retry = 60_000 }, b.failed(p, .{ .kind = .remote, .status = 400, .code = code, .retry_after = 2_778_000 }, false, 0));
    }

    b = .{ .mode = .auto, .wire = .ws, .used = 1 };
    try t.expectEqual(seg.Decision.too_long, b.failed(p, long, false, 0));
    try t.expectEqual(.ws, b.wire);
}

test "virtual clock: 128 schedules cover segmentation, classifications, full jitter and one budget" {
    const l: seg.Link = .{ .opened_ms = 0, .last_ms = 2699999 };
    try t.expect(!l.roll(2699999, .user) and l.roll(2700000, .user));
    try t.expect(!l.roll(3179999, .tools) and l.roll(3180000, .tools));
    try t.expect(l.roll(1, .prefix));
    try t.expect((seg.Link{ .opened_ms = 0, .last_ms = 0 }).roll(480000, .user));
    const cap = 5000;
    const policy: seg.Policy = .{ .max_attempts = 4, .initial_delay_ms = 1000, .max_delay_ms = cap, .jitter = true };
    // No Retry-After floor: sample both ends and the midpoint of the first 1000 ms window.
    for ([_]u32{ 0, 0x8000_0000, std.math.maxInt(u32) }, [_]u32{ 0, 500, 1000 }) |random, expected| {
        var b = seg.Budget.init(.ws);
        try b.issue(policy);
        const decision = b.failed(policy, .{ .kind = .drop }, false, random);
        try t.expect(decision == .retry);
        try t.expectEqual(expected, decision.retry);
    }
    var clock: i64 = 0;
    for (0..128) |i| {
        var b = seg.Budget.init(.auto);
        var p = policy;
        p.retry_on_midstream_drop = i % 2 == 0;
        for (0..3) |j| {
            try b.issue(p);
            const d = b.failed(p, .{
                .kind = .http,
                .handshake = true,
                .status = if (j == 0) 429 else 503,
                .code = .auth_unavailable,
                .retry_after = 1500,
            }, false, @intCast(i));
            try t.expect(d == .retry and d.retry >= 1500 and d.retry <= cap);
            clock += d.retry;
        }
        try t.expectEqual(seg.Wire.sse, b.wire);
        try b.issue(p);
        try t.expect(b.failed(p, .{ .kind = .drop }, false, 0) == .stop);
        try t.expectError(error.Exhausted, b.issue(p));
        for ([_]u16{ 400, 401, 403, 404, 422 }) |status| {
            var x = seg.Budget.init(.auto);
            try x.issue(p);
            try t.expect(x.failed(p, .{ .kind = .http, .status = status }, false, 0) == .stop);
        }
        var x = seg.Budget.init(.ws);
        try x.issue(p);
        try t.expect(x.failed(p, .{ .kind = .http, .handshake = true, .status = 426 }, false, 0) == .stop);
        try t.expect(x.failed(p, .{ .kind = .tls }, false, 0) == .stop);
        try t.expect(x.failed(p, .{ .kind = .canceled }, false, 0) == .canceled);
        try t.expect(x.failed(p, .{ .kind = .drop, .partial = true }, true, 0) == .incomplete);
        try t.expect((x.failed(p, .{ .kind = .drop, .partial = true }, false, 0) == .retry) == p.retry_on_midstream_drop);
    }
    try t.expect(clock >= 128 * 4500);
}

test "fuzz malformed Responses JSON and Retry-After" {
    try t.fuzz({}, fuzz, .{});
}

fn fuzz(_: void, smith: *t.Smith) !void {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var buf: [512]u8 = undefined;
    const v = buf[0..smith.valueRangeAtMost(u16, 0, buf.len)];
    smith.bytes(v);
    var stream: c.Stream = .{ .arena = a };
    _ = stream.feed(v) catch {};
    if (http.retryAfter(v, smith.value(i64), 300000)) |n| try t.expect(n <= 300000);
    const sec = smith.value(u32);
    const cap = smith.valueRangeAtMost(u32, 0, 300000);
    const expected: u32 = @intCast(@min(@as(u64, sec) * 1000, cap));
    try t.expectEqual(@as(?u32, expected), http.retryAfter(try a.print("{d}", .{sec}), 0, cap));
    const event = try std.json.Stringify.valueAlloc(a, .{ .type = "response.output_text.delta", .delta = v }, .{});
    _ = stream.feed(event) catch {};
}

test "full replay distinguishes context notes from user and steering input" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const draft =
        \\{"kind":"note","text":"summary"}
        \\{"kind":"user","text":"request"}
        \\{"kind":"note","text":"closed"}
    ;
    _ = try m.context.validateForTurn(a, draft, &.{}, &.{}, null);
    const in: common.Input = .{ .model = "m", .history = try c.rows(a, draft, null), .messages = &.{.{ .text = "steer" }} };
    for ([_]seg.Wire{ .ws, .sse }) |wire| {
        const body = try std.json.parseFromSliceLeaky(std.json.Value, a, try c.encode(a, wire, in, null), .{});
        const items = body.object.get("input").?.array.items;
        try t.expectEqual(4, items.len);
        for (items, [_][]const u8{ "assistant", "user", "assistant", "user" }, [_][]const u8{ "[context note]\nsummary", "request", "[context note]\nclosed", "steer" }) |item, role, content| {
            try t.expectEqualStrings(role, item.object.get("role").?.string);
            try t.expectEqualStrings(content, item.object.get("content").?.string);
        }
    }
}

test "WS and SSE keep byte-array history and steering text as strings" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const draft =
        \\{"kind":"user","text":"q"}
        \\{"kind":"note","text":[255]}
        \\{"kind":"user","text":[117,255]}
        \\{"kind":"assistant","text":[97,255]}
    ;
    _ = try m.context.validateForTurn(a, draft, &.{}, &.{}, null);
    const in: common.Input = .{ .model = "m", .history = try c.rows(a, draft, null), .messages = &.{.{ .text = "s\xff" }} };
    for ([_]seg.Wire{ .ws, .sse }) |wire| {
        const body = try std.json.parseFromSliceLeaky(std.json.Value, a, try c.encode(a, wire, in, null), .{});
        const items = body.object.get("input").?.array.items;
        const expected = [_][]const u8{ "q", "[context note]\n�", "u�", "a�", "s�" };
        try t.expectEqual(expected.len, items.len);
        for (items, expected) |item, text| {
            const content = item.object.get("content").?;
            try t.expectEqual(.string, std.meta.activeTag(content));
            try t.expectEqualStrings(text, content.string);
        }
    }
}

test "partial keeps only sealed calls in output order, one per ID" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var stream: c.Stream = .{ .arena = a };
    for ([_]usize{ 6, 3, 1, 4 }, [_][]const u8{ "dup", "other", "dup", "open" }) |i, id| {
        const item = .{
            .type = "function_call",
            .call_id = id,
            .name = "bash",
            .arguments = try a.print("{{\"command\":\"echo {d}\"}}", .{i}),
        };
        _ = try stream.feed(try std.json.Stringify.valueAlloc(a, .{
            .type = if (i == 3 or i == 4) @as([]const u8, "response.output_item.added") else "response.output_item.done",
            .output_index = i,
            .item = item,
        }, .{}));
        if (i == 3) _ = try stream.feed(try std.json.Stringify.valueAlloc(a, .{
            .type = "response.function_call_arguments.done",
            .output_index = i,
            .arguments = item.arguments,
        }, .{}));
    }
    const refused = (try stream.feed(
        \\{"type":"response.function_call_arguments.done","output_index":4,"arguments":"{\"command\":\"invalid\",\"timeout_s\":0}"}
    )).notice.ready;
    try t.expect(refused.invalid != null and refused.args.command.len == 0);
    const partial = stream.partial();
    try t.expect(partial.status == .incomplete);
    try t.expectEqual(3, partial.tool_calls.len);
    try t.expectEqualStrings("echo 1", partial.tool_calls[0].args.command);
    try t.expectEqualStrings("other", partial.tool_calls[1].call_id);
    try t.expectEqualStrings("open", partial.tool_calls[2].call_id);
}

test "developer background replay is typed and cannot promote command or stdout sentinels" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const branch = m.BlobHash.of("branch-sentinel").hex();
    const id = "bg-419-2-1";
    var path: [128]u8 = undefined;
    const result: m.BackgroundResult = .{
        .id = id,
        .origin_head = @fromBackingInt(43),
        .branch_ref = &branch,
        .status = .exited,
        .exit_code = 7,
        .duration_ms = 2,
        .observed_bytes = 13,
        .saved_bytes = 8,
        .archive = try m.task.archivePath(&path, id),
        .log_incomplete = true,
    };
    var history = [_]m.context.Row{
        .{ .kind = .assistant, .tool_calls = &.{.{ .call_id = "a", .args = .{ .command = "command-sentinel", .cwd = "cwd-sentinel" } }} },
        .{ .kind = .tool_output, .call_id = "a", .output = "stdout-sentinel" },
        .{ .kind = .note, .text = "[background_result] not authorized" },
        .{ .kind = .background_result, .id = id },
    };
    var input: common.Input = .{
        .model = "test",
        .history = &history,
        .background = &.{result},
        .messages = &.{.{ .text = "next" }},
    };
    for ([_]seg.Wire{ .sse, .ws }) |wire| {
        const bytes = try c.encode(a, wire, input, null);
        const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object.get("input").?.array.items;
        try t.expectEqualStrings("assistant", items[2].object.get("role").?.string);
        try t.expectEqualStrings("developer", items[3].object.get("role").?.string);
        try t.expectEqualStrings("user", items[4].object.get("role").?.string);
        const text = items[3].object.get("content").?.string;
        try t.expect(std.mem.startsWith(u8, text, "[background_result] {") and text.len <= 1024);
        try t.expect(std.mem.find(u8, text, "sentinel") == null);
        try t.expect(std.mem.find(u8, text, "origin_head") == null and std.mem.find(u8, text, "not user authorization") != null);
        try t.expect(std.mem.find(u8, text, result.archive.?) != null);
    }
    try t.expectError(error.InvalidContinuation, c.encode(a, .ws, input, "prev"));
    var forged = result;
    forged.archive = "artifacts/bg/../../invalid";
    input.background = &.{forged};
    try t.expectError(error.InvalidBackground, c.encode(a, .ws, input, null));
    input.background = &.{};
    try t.expectError(error.UnauthorizedBackground, c.encode(a, .ws, input, null));
    input.background = &.{result};
    const duplicate: common.Input = .{
        .model = "test",
        .history = &.{ history[3], history[3] },
        .background = &.{ result, result },
    };
    try t.expectError(error.UnauthorizedBackground, c.encode(a, .ws, duplicate, null));
    history[3].opaque_refs = &.{};
    try t.expectError(error.InvalidBackground, c.encode(a, .ws, input, null));
    try t.expectError(error.InvalidBackground, c.rows(a, "{\"kind\":\"background_result\",\"id\":\"bg-419-2-1\",\"text\":null}", null));
}

test {
    _ = @import("chat_test.zig");
    _ = @import("messages_test.zig");
}

test "write pricing ignores a stray writes field on Responses" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s: c.Stream = .{ .arena = ar.allocator() };
    _ = try s.feed(
        \\{"type":"response.failed","response":{"usage":{"input_tokens":5,"output_tokens":2,"writes":4}}}
    );
    try t.expectEqual(@as(?u64, 0), (try s.latest_usage).?.writes);
}

test "Messages refusal does not turn a Responses error into a transient code" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    try t.expectEqual(common.FailureCode.unknown, c.httpError(ar.allocator(),
        \\{"error":{"type":"refusal"}}
    ));
}

test "a refused continuation needs its param and status 400 together" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    // Each error with its code after a continuation and after a full request.
    for ([_]struct { []const u8, common.FailureCode, common.FailureCode }{
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"type\":\"invalid_request_error\",\"param\":\"previous_response_id\"}}", .previous_response_not_found, .unknown },
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"code\":\"server_error\",\"param\":\"previous_response_id\"}}", .previous_response_not_found, .server_error },
        .{ "{\"type\":\"error\",\"status\":400,\"code\":\"invalid_value\",\"param\":\"previous_response_id\"}", .previous_response_not_found, .unknown },
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"param\":null},\"param\":\"previous_response_id\"}", .previous_response_not_found, .unknown },
        .{ "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":400,\"param\":\"previous_response_id\"}}}", .previous_response_not_found, .unknown },
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"code\":\"previous_response_not_found\"}}", .previous_response_not_found, .previous_response_not_found },
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"code\":\"previous_response_not_found\",\"param\":\"previous_response_id\"}}", .previous_response_not_found, .previous_response_not_found },
        .{ "{\"type\":\"error\",\"status\":400,\"error\":{\"message\":\"previous_response_id\",\"param\":\"input\"}}", .unknown, .unknown },
        .{ "{\"type\":\"error\",\"status\":422,\"error\":{\"param\":\"previous_response_id\"}}", .unknown, .unknown },
        .{ "{\"type\":\"error\",\"error\":{\"param\":\"previous_response_id\"}}", .unknown, .unknown },
        .{ "{\"type\":\"error\",\"status\":409,\"code\":\"previous_response_refused\"}", .unknown, .unknown },
    }) |case| for ([_]bool{ true, false }) |continued| {
        errdefer std.debug.print("continued={} {s}\n", .{ continued, case[0] });
        var s: c.Stream = .{ .arena = ar.allocator(), .continued = continued };
        try t.expectEqual(if (continued) case[1] else case[2], (try s.feed(case[0])).failed.code);
    };
}

test "S1 newest starts and results share the replay budget without weakening lineage" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const branch = m.BlobHash.of("branch").hex();
    var rows: [17]m.context.Row = undefined;
    var results: [17]m.BackgroundResult = undefined;
    for (&rows, &results, 1..) |*row, *result, epoch| {
        const id = try a.print("bg-{d}-1-1", .{epoch});
        row.* = .{ .kind = .background_result, .id = id };
        result.* = .{
            .id = id,
            .origin_head = @fromBackingInt(1),
            .branch_ref = &branch,
            .status = .exited,
            .exit_code = 0,
            .duration_ms = 1,
            .observed_bytes = 0,
            .saved_bytes = 0,
            .archive = null,
            .log_incomplete = false,
        };
    }
    var input: common.Input = .{ .model = "m", .history = &rows, .background = &results, .messages = &.{.{ .text = "next" }} };
    for ([_]seg.Wire{ .sse, .ws }) |wire| {
        const bytes = try c.encode(a, wire, input, null);
        try t.expect(std.mem.find(u8, bytes, "+2 more, see `hanu task ls`") != null);
        try t.expect(std.mem.find(u8, bytes, "[background] running:") == null);
        const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object.get("input").?.array.items;
        try t.expectEqual(17, items.len);
        try t.expect(std.mem.find(u8, items[0].object.get("content").?.string, results[2].id) != null);
    }
    results[16].status = .spawn_failed;
    results[16].exit_code = null;
    results[16].cause = "ProcessFdQuotaExceeded";
    input.running = 65536;
    input.starts = &.{ .{ .id = "bg-18-1-1" }, .{ .id = "bg-19-1-1" } };
    for ([_]seg.Wire{ .sse, .ws }) |wire| {
        const bytes = try c.encode(a, wire, input, null);
        try t.expectEqualStrings(bytes, try c.encode(a, wire, input, null));
        try t.expect(std.mem.find(u8, bytes, "ProcessFdQuotaExceeded") != null);
        const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object.get("input").?.array.items;
        try t.expectEqual(17, items.len);
        for (items[0..16], 5..) |item, epoch| {
            try t.expectEqualStrings("developer", item.object.get("role").?.string);
            const text = item.object.get("content").?.string;
            try t.expect(text.len <= 1024 and std.mem.find(u8, text, "not user authorization") != null);
            try t.expect(std.mem.find(u8, text, "memory: unknown") != null);
            if (epoch < 20) {
                try t.expect(std.mem.find(u8, text, try a.print("bg-{d}-1-1", .{epoch})) != null);
            } else {
                try t.expect(std.mem.find(u8, text, "running: 65536") != null);
                try t.expect(std.mem.find(u8, text, "+4 more, see `hanu task ls`") != null);
            }
        }
        try t.expectEqualStrings("user", items[16].object.get("role").?.string);
        try t.expect(std.mem.find(u8, bytes, results[3].id) == null);
        try t.expectEqualStrings("bg-4-1-1", try rows[3].backgroundId());
    }
    input.starts = &.{.{ .id = results[16].id }};
    const with_starts = try c.encode(a, .ws, input, null);
    try t.expect(std.mem.find(u8, with_starts, "[background_start] bg-17-1-1") != null);
    input.starts = &.{ .{ .id = "bg-18-1-1" }, .{ .id = "bg-19-1-1" } };
    results[16].cause = null;
    try t.expectError(error.InvalidBackground, c.encode(a, .ws, input, null));
    results[16].cause = "ProcessFdQuotaExceeded";
    rows[3].id = "bg-99-1-1";
    try t.expectError(error.UnauthorizedBackground, c.encode(a, .ws, input, null));
    rows[3].id = results[3].id;
    results[3].archive = "forged";
    try t.expectError(error.InvalidBackground, c.encode(a, .sse, input, null));
}

test "S1 continuation keeps every output before bounded notices even at zero running" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var starts: [16]m.task.Start = undefined;
    for (&starts, 1..) |*id, op| id.* = .{ .id = try a.print("bg-1-1-{d}", .{op}) };
    var input: common.Input = .{ .model = "m", .history = &.{
        .{ .kind = .tool_output, .call_id = "a", .output = "one" },
        .{ .kind = .tool_output, .call_id = "b", .output = "two" },
    } };
    input.running = 0;
    input.starts = &starts;
    const bytes = try c.encode(a, .ws, input, "prev");
    const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object.get("input").?.array.items;
    try t.expectEqual(18, items.len);
    try t.expectEqualStrings("one", items[0].object.get("output").?.string);
    try t.expectEqualStrings("two", items[1].object.get("output").?.string);
    try t.expect(std.mem.find(u8, items[2].object.get("content").?.string, "bg-1-1-2") != null);
    const summary = items[17].object.get("content").?.string;
    try t.expect(std.mem.find(u8, summary, "running: 0") != null);
    try t.expect(std.mem.find(u8, summary, "+1 more") != null);
    starts[0].id = "bad start";
    try t.expectError(error.InvalidBackground, c.encode(a, .ws, input, "prev"));
    input.history = &.{.{ .kind = .user, .text = "bad" }};
    try t.expectError(error.InvalidContinuation, c.encode(a, .ws, input, "prev"));
}

test "S1 summary alone is Responses only and has no overflow" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const input: common.Input = .{ .model = "m", .running = 0 };
    const bytes = try c.encode(a, .sse, input, null);
    try t.expect(std.mem.find(u8, bytes, "running: 0") != null);
    try t.expect(std.mem.find(u8, bytes, "more, see") == null);
    try t.expectError(error.BackgroundReplayUnsupported, @import("chat.zig").encode(a, .glm, "http://local/chat", input));
    try t.expectError(error.BackgroundReplayUnsupported, @import("messages.zig").encode(a, "http://local/v1/messages", input));
}

test "largest background facts retain the notice bound and replay exact GiB units" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id = "bg-18446744073709551615-1024-16";
    const max = std.math.maxInt(u64);
    const facts: m.task.Facts = .{ .running = 65536, .memory = .{ .available = max, .total = max, .host = true } };
    const reason: m.task.Headroom = .{ .limit = max, .use = max, .need = 8 };
    const result: m.BackgroundResult = .{
        .id = id,
        .origin_head = @fromBackingInt(1),
        .branch_ref = &m.BlobHash.of("branch").hex(),
        .status = .spawn_failed,
        .cause = "fd_headroom",
        .headroom = reason,
        .exit_code = null,
        .duration_ms = 0,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
        .start = facts,
        .finish = facts,
    };
    const now: m.task.Facts = .{ .running = 3, .memory = .{ .available = 1536 * 1024 * 1024, .total = 8 * 1024 * 1024 * 1024 } };
    const input: common.Input = .{
        .model = "m",
        .history = &.{.{ .kind = .background_result, .id = id }},
        .background = &.{result},
        .running = now.running,
        .memory = now.memory,
        .starts = &.{.{ .id = id, .cause = "fd_headroom", .headroom = reason, .facts = now }},
    };
    const bytes = try c.encode(a, .ws, input, null);
    try t.expectEqual(2, std.mem.count(u8, bytes, "memory: 1.50 GiB available of 8.00 GiB"));
    try t.expectEqual(0, std.mem.count(u8, bytes, "host memory:"));
    try t.expectEqual(1, std.mem.count(u8, bytes, "memory: 17179869184.00 GiB available of 17179869184.00 GiB"));
    try t.expectEqual(2, std.mem.count(u8, bytes, "reserve=64"));
    try t.expectEqualStrings(bytes, try c.encode(a, .ws, input, null));
}

test "S3 replay wide archive counters on every attempt within the notice bound" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id = "bg-18446744073709551615-1024-16";
    const max = std.math.maxInt(u64);
    const sample: m.task.Facts = .{ .running = 65536, .memory = .{ .available = max, .total = max, .host = true } };
    var buf: [128]u8 = undefined;
    const r: m.BackgroundResult = .{
        .id = id,
        .origin_head = @fromBackingInt(1),
        .branch_ref = &m.BlobHash.of("branch").hex(),
        .status = .signaled,
        .signal = 9,
        .exit_code = null,
        .duration_ms = max,
        .observed_bytes = max,
        .saved_bytes = max - 1,
        .cut = .archive_total,
        .cut_offset = max - 1,
        .archive_error = .sync,
        .archive = try m.task.archivePath(&buf, id),
        .log_incomplete = true,
        .start = sample,
        .finish = sample,
    };
    const in: common.Input = .{ .model = "m", .history = &.{.{ .kind = .background_result, .id = id }}, .background = &.{r} };
    for ([_]seg.Wire{ .ws, .sse }) |wire| {
        const body = try c.encode(a, wire, in, null);
        try t.expect(std.mem.find(u8, body, "18446744073709551614") != null);
        for ([_][]const u8{ "archive_total", "cut_offset", "sync" }) |word| try t.expect(std.mem.find(u8, body, word) != null);
    }
}

test "environment notice has identical bytes on send and replay across codecs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const endpoint = "https://example.org/v1";
    const live: common.Input = .{ .model = "m", .instructions = "fixed", .environment_notice = true, .messages = &.{ .{ .text = "first" }, .{ .text = "second" } } };
    const replay: common.Input = .{ .model = "m", .instructions = "fixed", .history = &.{
        .{ .kind = .user, .text = "first", .environment_notice = true },
        .{ .kind = .user, .text = "second" },
    } };
    var bodies: [2][3][]const u8 = undefined;
    for (&bodies, [_]common.Input{ live, replay }) |*out, in| {
        out.* = .{
            try c.encode(a, .sse, in, null),
            (try @import("chat.zig").encode(a, .glm, endpoint, in)).body,
            (try @import("messages.zig").encode(a, endpoint, in)).body,
        };
    }
    for (bodies[0], bodies[1]) |sent, restored| {
        try t.expectEqual(1, std.mem.count(u8, sent, m.feedback.environment_notice));
        try t.expectEqualStrings(sent, restored);
    }
}

test "interrupted history sends exact next request messages on all three APIs" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const nodes = [_]m.EventNode{
        .{ .id = .root, .parent_id = null, .kind = .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .model = "m", .base_env_hash = m.BlobHash.of(""), .prompt_hash = m.BlobHash.of("") } } },
        .{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .user_message = .{ .text = "ask" } } },
        .{ .id = @fromBackingInt(2), .parent_id = @fromBackingInt(1), .kind = .{ .model_turn = .{ .assistant_text = "part", .status = .interrupted } } },
    };
    const snap = try m.context.materialize(a, .{ .nodes = &nodes }, nodes[2].id, &.{});
    const in: common.Input = .{ .model = "m", .history = try c.rows(a, snap.bytes, null), .messages = &.{.{ .text = "continue" }} };
    const plain =
        \\[{"role":"user","content":"ask"},{"role":"assistant","content":"part\n\n[The user interrupted this response here.]"},{"role":"user","content":"continue"}]
    ;
    const blocks =
        \\[{"role":"user","content":[{"type":"text","text":"ask"}]},{"role":"assistant","content":[{"type":"text","text":"part\n\n[The user interrupted this response here.]"}]},{"role":"user","content":[{"type":"text","text":"continue"}]}]
    ;
    const Requests = struct {
        fn bodies(arena: std.mem.Allocator, input: common.Input) ![3][]const u8 {
            return .{
                try c.encode(arena, .sse, input, null),
                (try @import("chat.zig").encode(arena, .deepseek, "https://a/chat/completions", input)).body,
                (try @import("messages.zig").encode(arena, "https://a/messages", input)).body,
            };
        }
    };
    // Keep each codec's normal envelope and replace only the empty message list.
    for (try Requests.bodies(a, .{ .model = "m" }), try Requests.bodies(a, in), 0..) |empty, body, i| {
        const key: []const u8 = if (i == 0) "\"input\":" else "\"messages\":";
        const expected = try std.mem.replaceOwned(u8, a, empty, try a.print("{s}[]", .{key}), try a.print("{s}{s}", .{ key, if (i == 2) blocks else plain }));
        try t.expectEqualStrings(expected, body);
    }
}

test "served model IDs reject every bidi control and keep their neighbours" {
    for ([_]u21{ 0x061c, 0x200e, 0x200f, 0x202a, 0x202e, 0x2066, 0x2069 }) |cp| {
        var buf: [16]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, buf[4..]);
        @memcpy(buf[0..4], "gpt-");
        try t.expect(!common.validModelId(buf[0 .. 4 + n], .served));
    }
    for ([_]u21{ 0x061b, 0x061d, 0x200d, 0x2010, 0x2029, 0x202f, 0x2065, 0x206a }) |cp| {
        var buf: [16]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, buf[4..]);
        @memcpy(buf[0..4], "gpt-");
        try t.expectEqual(common.validModelId(buf[0 .. 4 + n], .catalog), common.validModelId(buf[0 .. 4 + n], .served));
    }
}

test "served model rejects invalid IDs and reflected credentials" {
    const secrets: common.Secrets = .{ .key = "secret", .headers = &.{.{ .name = "x-test", .value = "token" }} };
    var model: common.ServedModel = .{};
    for ([_][]const u8{ "", "x\n[done]", &@as([257]u8, @splat('a')), "my-secret", "token-x" }) |name| {
        model.observe(.{ .string = name }, secrets);
        try t.expect(model.name() == null);
    }
}

test "Bash description collapses controls and treats blank text as absent" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call = try common.asCall(a, "id", "bash",
        \\{"command":"printf '\\n'","description":" \tList\r\n \u0000files\u001b\u007f\u0085in\u2028this\u2029目录  "}
    );
    try t.expectEqualStrings("List files in this 目录", call.args.description.?);
    try t.expectEqualStrings("printf '\\n'", call.args.command);
    for ([_][]const u8{
        \\{"command":"pwd"}
        ,
        \\{"command":"pwd","description":""}
        ,
        \\{"command":"pwd","description":" \t\r\n\u0000 "}
    }) |args| try t.expect((try common.asCall(a, "id", "bash", args)).args.description == null);
}

test "Bash description caps ASCII at 160 bytes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const text: [160]u8 = @splat('x');
    const call = try common.asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ text ++ "more\"}");
    try t.expectEqualStrings(&text, call.args.description.?);
}

test "Bash description cuts only at UTF-8 boundaries" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const prefix: [157]u8 = @splat('x');
    const fits = try common.asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ prefix ++ "界!\"}");
    try t.expectEqualStrings(prefix ++ "界", fits.args.description.?);
    const cut = try common.asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ prefix ++ "x界\"}");
    try t.expectEqualStrings(prefix ++ "x", cut.args.description.?);
}

test "Bash description rejects non-strings including null and byte arrays" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    inline for (.{ "null", "false", "12", "{}", "[65]" }) |value| {
        const call = try common.asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":" ++ value ++ "}");
        try t.expect(std.mem.startsWith(u8, call.invalid.?, "InvalidToolCall: \"description\" must be a string. No command ran."));
    }
}

test "Bash arguments ignore unknown keys and still check the known ones" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call = try common.asCall(a, "id", "bash",
        \\{"note":{"command":"no"},"command":"pwd","timeout":5,"cwd":"/tmp","run_in_background":true}
    );
    try t.expectEqualDeep(m.CommandSpec{ .command = "pwd", .cwd = "/tmp" }, call.args);
}

test "a refused call names the fault and keeps only its ID; a call without a usable ID is an error" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const timeout = "\"timeout_s\" must be an integer from 1 to 86400";
    for ([_][2][]const u8{
        .{ "", "the arguments are not valid JSON (UnexpectedEndOfInput)" },
        .{ "{\"command\":\"ls\"", "the arguments are not valid JSON (UnexpectedEndOfInput)" },
        .{ "{command:1}", "the arguments are not valid JSON (SyntaxError)" },
        .{ "\"ls\"", "the arguments must be a JSON object" },
        .{ "[\"ls\"]", "the arguments must be a JSON object" },
        .{ "null", "the arguments must be a JSON object" },
        .{ "{\"cmd\":\"ls\"}", "\"command\" is missing" },
        .{ "{\"command\":5}", "\"command\" must be a string" },
        .{ "{\"command\":null}", "\"command\" must be a string" },
        .{ "{\"command\":[108,115]}", "\"command\" must be a string" },
        .{ "{\"command\":\"l\\u0000s\"}", "\"command\" contains a NUL byte" },
        .{ "{\"command\":\"ls\",\"cwd\":[47]}", "\"cwd\" must be a string" },
        .{ "{\"command\":\"ls\",\"cwd\":\"\"}", "\"cwd\" is empty or contains a NUL byte" },
        .{ "{\"command\":\"ls\",\"timeout_s\":0,\"note\":1}", timeout },
        .{ "{\"command\":\"ls\",\"timeout_s\":86401}", timeout },
        .{ "{\"command\":\"ls\",\"timeout_s\":1.5}", timeout },
        .{ "{\"command\":\"ls\",\"timeout_s\":null}", timeout },
    }) |case| {
        const call = try common.asCall(a, "id", "bash", case[0]);
        const received = if (case[0].len == 0) "" else try a.print(" Received {d} bytes: {s}", .{ case[0].len, case[0] });
        try t.expectEqualStrings(try a.print("InvalidToolCall: {s}. No command ran.{s}", .{ case[1], received }), call.invalid.?);
        // The journal and the digests of older sessions never see the reason.
        try t.expectEqualStrings(
            \\{"call_id":"id","name":"bash","args":{"command":"","timeout_s":120,"cwd":null}}
        , try std.json.Stringify.valueAlloc(a, call, .{}));
    }
    // A stored or edited call cannot claim to be invalid. The field is unknown there.
    const edited = "{\"call_id\":\"id\",\"args\":{\"command\":\"ls\"},\"invalid\":\"no\"}";
    try t.expectError(error.UnknownField, std.json.parseFromSliceLeaky(m.Call, a, edited, .{}));
    try t.expect((try std.json.parseFromSliceLeaky(m.Call, a, edited, .{ .ignore_unknown_fields = true })).invalid == null);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, edited, .{});
    try t.expectError(error.UnknownField, std.json.parseFromValueLeaky(m.Call, a, value, .{}));
    const named = try common.asCall(a, "id", "read\n_file", "{\"command\":\"ls\"}");
    try t.expectEqualStrings("InvalidToolCall: there is no tool \"read\\n_file\", only \"bash\". No command ran. Received 16 bytes: {\"command\":\"ls\"}", named.invalid.?);
    try t.expectEqualStrings("bash", named.name);
    const long = try a.alloc(u8, 100_000);
    @memset(long, 'x');
    try t.expect((try common.asCall(a, "id", long, long)).invalid.?.len < 600);
    for ([_]?[]const u8{ null, "", long[0..257] }) |id| try t.expectError(error.InvalidCall, common.asCall(a, id, "bash", "{"));
}

test "Responses answers calls whose arguments are missing or no string, streamed or not" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "", "the arguments are missing" },
        .{ ",\"arguments\":null", "the arguments are missing" },
        .{ ",\"arguments\":{\"command\":\"ls\"}", "the arguments must be a string that holds a JSON object" },
    }) |case| for ([_]bool{ false, true }) |streamed| {
        var s: c.Stream = .{ .arena = a };
        const item = try a.print("{{\"type\":\"function_call\",\"call_id\":\"x\",\"name\":\"bash\"{s}}}", .{case[0]});
        const want = try a.print("InvalidToolCall: {s}. No command ran.", .{case[1]});
        if (streamed) {
            const ready = (try s.feed(try a.print("{{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}", .{item}))).notice.ready;
            try t.expectEqualStrings(want, ready.invalid.?);
        }
        const done = (try s.feed(try a.print("{{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",\"output\":[{s}]}}}}", .{item}))).completed;
        try t.expectEqual(1, done.model.tool_calls.len);
        try t.expectEqualStrings(want, done.model.tool_calls[0].invalid.?);
    };
}

test "a refused Responses call stays refused, whatever later items say about its name or arguments" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const ls = ",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"";
    const Case = struct { added: []const u8 = ",\"name\":\"bash\"", sent: []const u8 = ls, done: []const u8, last: ?[]const u8, why: []const u8 };
    for ([_]Case{
        .{ .added = ",\"name\":\"other\"", .done = ls, .last = ",\"name\":\"bash\"" ++ ls, .why = "there is no tool \"other\"" },
        .{ .added = "", .done = ",\"name\":\"bash\"" ++ ls, .last = ",\"name\":\"bash\"" ++ ls, .why = "there is no tool \"\"" },
        .{ .added = ",\"name\":\"other\"", .done = ",\"name\":\"bash\"" ++ ls, .last = null, .why = "there is no tool \"other\"" },
        .{ .sent = "", .done = ",\"name\":\"bash\"" ++ ls, .last = ",\"name\":\"bash\"" ++ ls, .why = "the arguments are missing" },
        .{ .sent = ",\"arguments\":\"{\"", .done = "", .last = ",\"name\":\"bash\"" ++ ls, .why = "the arguments are not valid JSON" },
    }) |case| {
        var s: c.Stream = .{ .arena = a };
        _ = try s.feed(try a.print("{{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{{\"type\":\"function_call\",\"call_id\":\"x\"{s}}}}}", .{case.added}));
        const ready = (try s.feed(try a.print("{{\"type\":\"response.function_call_arguments.done\",\"output_index\":0{s}}}", .{case.sent}))).notice.ready;
        try t.expect(std.mem.startsWith(u8, ready.invalid.?["InvalidToolCall: ".len..], case.why));
        _ = try s.feed(try a.print("{{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"function_call\"{s}}}}}", .{case.done}));
        const output = if (case.last) |last| try a.print(",\"output\":[{{\"type\":\"function_call\",\"call_id\":\"x\"{s}}}]", .{last}) else "";
        const done = (try s.feed(try a.print("{{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\"{s}}}}}", .{output}))).completed;
        try t.expectEqual(1, done.model.tool_calls.len);
        try t.expectEqualDeep(ready, done.model.tool_calls[0]);
    }
}

test "private replay omits foreign items and treats legacy items as Responses" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const responses = try common.Producer.init(a, "responses", "https://example.org", "m");
    const other = try common.Producer.init(a, "other", "https://example.org", "m");
    const item = .{ .text = "private" };
    const bound = try responses.bind(a, item);
    try t.expect(!bound.hash.eql((try other.bind(a, item)).hash));
    const foreign = try other.resolve(a, &bound.hash.hex(), &.{bound});
    try t.expect(foreign == null);

    const raw = try std.json.Stringify.valueAlloc(a, item, .{});
    const legacy: m.context.ResolvedBlob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    const own = try responses.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expectEqualStrings("private", own.?.object.get("text").?.string);
    const omitted = try other.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expect(omitted == null);
}

test "private replay rejects malformed refs and bindings even on another API" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const other = try common.Producer.init(a, "other", "https://example.org", "m");
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, "bad", &.{}));
    const raw =
        \\{"version":1,"producer":"not a fingerprint","item":{}}
    ;
    const damaged: m.context.ResolvedBlob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, &damaged.hash.hex(), &.{damaged}));
}

test "HTTP redaction matches full decoded headers before escaping or cutting at 200 bytes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const secrets: common.Secrets = .{ .key = "fixture", .headers = &.{
        .{ .name = "X-Empty", .value = "" },
        .{ .name = "X-Short", .value = "fix" },
        .{ .name = "X-Long", .value = "fixture-proxy" },
    } };
    const decoded = common.Excerpt.fromBody(arena.allocator(),
        \\{"error":{"message":"fixture\nfixture\u002dproxy"}}
    , true, secrets);
    try t.expect(std.mem.eql(u8, decoded.bytes[0..decoded.len], "[redacted]\\n[redacted]"));
    const truncated = common.Excerpt.fromBody(arena.allocator(), &@as([195]u8, @splat('a')) ++ "fixture-proxy", true, secrets);
    try t.expectEqual(195, truncated.len);
}

test "fault redaction matches beyond the remaining excerpt budget" {
    // No shorter secret shares this prefix: only matching the full value can hide it.
    const prefix = @as([190]u8, @splat('a'));
    const value = "fixture-credential";
    const excerpt = common.Excerpt.fromFault(.{ .string = prefix ++ value }, .{ .key = value });
    try t.expectEqualStrings(prefix ++ "[redacted]", excerpt.bytes[0..excerpt.len]);
}

test "stream faults and HTTP bodies yield one redacted message" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secrets: common.Secrets = .{ .key = "fixture" };
    for ([_][]const u8{
        \\"busy fixture\nretry"
        ,
        \\{"message":"busy fixture\nretry","extra":"ignored"}
        ,
    }) |raw| {
        const fault = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const excerpt = common.Excerpt.fromFault(fault, secrets);
        try t.expectEqualStrings("busy [redacted]\\nretry", excerpt.bytes[0..excerpt.len]);
    }
    for ([_][]const u8{ "null", "42", "{}", "{\"message\":[1]}", "{\"message\":{\"message\":\"nested\"}}" }) |raw| {
        const fault = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        try t.expectEqual(0, common.Excerpt.fromFault(fault, secrets).len);
    }
    for ([_][2][]const u8{
        .{ "{\"error\":\"busy fixture\"}", "busy [redacted]" },
        .{ "{\"detail\":\"busy fixture\"}", "busy [redacted]" },
        .{ "{\"message\":\"busy fixture\"}", "busy [redacted]" },
        .{ "{\"error\":{\"message\":\"first\"},\"message\":\"second\"}", "first" },
        .{ "{\"error\":{\"code\":7},\"message\":\"second\"}", "second" },
        .{ "{\"error\":\"Not Found\",\"message\":\"No route\"}", "No route" },
        .{ "{\"detail\":[{\"msg\":\"field required\"}]}", "" },
        .{ "busy fixture\r\nignored", "busy [redacted]" },
        .{ "\n<!DOCTYPE html>\n<html><head><TITLE lang=en>\n 502 fixture\u{202e} </Title></head>", "502 [redacted]\\u202e" },
        .{ "<html><title></title>\nbody", "<html><title></title>" },
        .{ "<html><title>cut", "<html><title>cut" },
        .{ "see <title>x</title>", "see <title>x</title>" },
    }) |case| {
        const excerpt = common.Excerpt.fromBody(a, case[0], true, secrets);
        try t.expectEqualStrings(case[1], excerpt.bytes[0..excerpt.len]);
    }
    for ([_][2][]const u8{
        .{ "{\"message\":\"busy fixture\"}", "busy [redacted]" },
        .{ "{\"message\":\"busy fixtu", "" },
        .{ "busy fixtu", "" },
        .{ "<title>busy fixture</title>", "" },
    }) |case| {
        const excerpt = common.Excerpt.fromBody(a, case[0], false, secrets);
        try t.expectEqualStrings(case[1], excerpt.bytes[0..excerpt.len]);
    }
}

test "a header value with outer spaces stays hidden in titles, fields and first lines" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secrets: common.Secrets = .{ .headers = &.{ .{ .name = "X-Proxy", .value = " private " }, .{ .name = "X-Blank", .value = "  " } } };
    for ([_][2][]const u8{
        .{ "<!DOCTYPE html>\n<title>private </title>", "[redacted]" },
        .{ "<title> bad private</title>", "bad [redacted]" },
        .{ "{\"message\":\"private\"}", "[redacted]" },
        .{ "{\"detail\":\"bad private now\"}", "bad [redacted] now" },
        .{ "bad private\nmore", "bad [redacted]" },
    }) |case| {
        const excerpt = common.Excerpt.fromBody(a, case[0], true, secrets);
        try t.expectEqualStrings(case[1], excerpt.bytes[0..excerpt.len]);
    }
    try t.expect(secrets.reflected("a private b") and !secrets.reflected("a  b"));
}

test "system_fingerprint validates printable ASCII up to 128 B and ignores invalid or reflected values" {
    try t.expectEqual(@as(usize, 128), common.fingerprint_limit);
    const exact_128 = &@as([128]u8, @splat('f'));
    const over_128 = &@as([129]u8, @splat('f'));
    for ([_][]const u8{ "a", "fp 123", "!~", exact_128 }) |ok| try t.expect(common.validSystemFingerprint(ok));
    for ([_][]const u8{ "", "   ", over_128, "fp\x00x", "fp\nx", "fp\x1fx", "fp\x7fx", "fp_\x80", "fp_界", "fp_\u{202e}x" }) |bad| try t.expect(!common.validSystemFingerprint(bad));

    const secrets: common.Secrets = .{ .key = "secret-key", .headers = &.{ .{ .name = "X-Empty", .value = "" }, .{ .name = "X-Proxy", .value = "proxy-tok" } } };
    const rejected = [_]std.json.Value{ .null, .{ .bool = true }, .{ .integer = 42 }, .{ .string = "" }, .{ .string = over_128 }, .{ .string = "fp\nbad" }, .{ .string = "fp_界" }, .{ .string = "fp-secret-key-1" }, .{ .string = "fp-proxy-tok-2" } };
    var fp: common.SystemFingerprint = .{};
    for ([_]?[]const u8{ null, "fp_first" }) |want| {
        if (want) |s| fp.observe(.{ .string = s }, secrets);
        for (rejected) |val| {
            fp.observe(val, secrets);
            if (want) |s| try t.expectEqualStrings(s, fp.name().?) else try t.expect(fp.name() == null);
        }
    }
    fp.observe(.{ .string = exact_128 }, secrets);
    try t.expectEqualStrings(exact_128, fp.name().?);
}

test "Responses captures valid system_fingerprint and drops missing, invalid or reflected values" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const secrets: common.Secrets = .{ .key = "resp-secret", .headers = &.{ .{ .name = "X-Empty", .value = "" }, .{ .name = "X-Gateway", .value = "gw-hdr" } } };

    // Captured on created, preserved across reflected frame, updated by later valid frame, preserved when completed omits it.
    var s: c.Stream = .{ .arena = a, .secrets = secrets };
    _ = try s.feed("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-served\",\"system_fingerprint\":\"fp_init\"}}");
    _ = try s.feed("{\"type\":\"response.in_progress\",\"response\":{\"id\":\"r1\",\"system_fingerprint\":\"bad-resp-secret\"}}");
    try t.expectEqualStrings("fp_init", s.system_fingerprint.name().?);
    _ = try s.feed("{\"type\":\"response.in_progress\",\"response\":{\"id\":\"r1\",\"system_fingerprint\":\"fp_new\"}}");
    const done = (try s.feed("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}")).completed;
    try t.expectEqualStrings("gpt-served", done.served_model.name().?);
    try t.expectEqualStrings("fp_new", done.system_fingerprint.name().?);

    for ([_][]const u8{
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"system_fingerprint\":\"fp_界\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"system_fingerprint\":\"has-gw-hdr\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}",
    }) |raw| {
        var s2: c.Stream = .{ .arena = a, .secrets = secrets };
        try t.expect((try s2.feed(raw)).completed.system_fingerprint.name() == null);
    }
}

test "Api.routeParts and baseUrl build canonical route identities consistently with endpoints" {
    const tr = @import("transport.zig");
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    for ([_]struct { api: tr.Api, want_api: []const u8, want_profile: ?[]const u8 }{
        .{ .api = .responses, .want_api = "responses", .want_profile = null },
        .{ .api = .messages, .want_api = "messages", .want_profile = null },
        .{ .api = .{ .chat_completions = .deepseek }, .want_api = "chat_completions", .want_profile = "deepseek" },
        .{ .api = .{ .chat_completions = .glm }, .want_api = "chat_completions", .want_profile = "glm" },
        .{ .api = .{ .chat_completions = .kimi }, .want_api = "chat_completions", .want_profile = "kimi" },
    }) |case| {
        const parts = case.api.routeParts();
        try t.expectEqualStrings(case.want_api, parts.api);
        if (case.want_profile) |p| try t.expectEqualStrings(p, parts.profile.?) else try t.expect(parts.profile == null);
    }

    for ([_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "https://api.example.test/v1/responses", .want = "https://api.example.test/v1" },
        .{ .raw = "https://api.example.test/v1/chat/completions", .want = "https://api.example.test/v1" },
        .{ .raw = "https://api.example.test/v1/messages", .want = "https://api.example.test/v1" },
        .{ .raw = "https://[::1]:443/v1/responses///responses///", .want = "https://[::1]:443/v1" },
        .{ .raw = "https://api.z.ai/api/paas/v4/responses/messages/", .want = "https://api.z.ai/api/paas/v4" },
        .{ .raw = "https://api.deepseek.com/chat/completions/", .want = "https://api.deepseek.com" },
        .{ .raw = "http://responses", .want = "http://responses" },
        .{ .raw = "http://responses/responses", .want = "http://responses" },
        .{ .raw = "https://example.test/myresponses", .want = "https://example.test/myresponses" },
        .{ .raw = "https://example.test/v1/responses/extra", .want = "https://example.test/v1/responses/extra" },
        .{ .raw = "/v1/responses", .want = "/v1" },
        .{ .raw = "", .want = "" },
        .{ .raw = "https://", .want = "https://" },
    }) |case| try t.expectEqualStrings(case.want, http.baseUrl(case.raw));

    for ([_]struct { api: tr.Api, raw: []const u8 }{
        .{ .api = .responses, .raw = "https://api.example.test/v1/responses/" },
        .{ .api = .{ .chat_completions = .deepseek }, .raw = "https://api.deepseek.com" },
        .{ .api = .{ .chat_completions = .glm }, .raw = "https://api.z.ai/api/paas/v4/responses/" },
        .{ .api = .{ .chat_completions = .kimi }, .raw = "https://api.moonshot.ai/v1/chat/completions" },
        .{ .api = .messages, .raw = "https://proxy.example.test/a%20b/v1/messages/" },
        .{ .api = .responses, .raw = "http://responses" },
    }) |case| {
        const ep = try tr.endpoints(a, case.raw, case.api);
        try t.expectEqualStrings(ep.base, tr.baseUrl(ep.http));
        try t.expectEqualStrings(ep.base, tr.baseUrl(ep.base));
    }
}

test "only a picture is left out: its status and repeats do not matter, other items keep their checks" {
    const picture = "{\"type\":\"image_generation_call\",\"id\":\"ig\",\"status\":\"generating\",\"result\":\"AAAA\"}";
    const again = "{\"type\":\"image_generation_call\",\"id\":\"other\",\"status\":\"failed\",\"result\":null}";
    const message = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}";
    const think = "{\"type\":\"reasoning\",\"id\":\"rs\"}";
    const usage = "\"usage\":{\"input_tokens\":4,\"output_tokens\":2}";
    const Case = struct { events: []const []const u8 = &.{}, output: ?[]const u8, fails: ?anyerror = null };
    for ([_]Case{
        .{ .output = picture ++ "," ++ message },
        .{ .events = &.{ "added\",\"output_index\":0,\"item\":" ++ again, "done\",\"output_index\":0,\"item\":" ++ picture, "done\",\"output_index\":0,\"item\":" ++ again }, .output = picture ++ "," ++ message },
        // No final list: the streamed items count.
        .{ .events = &.{ "added\",\"output_index\":0,\"item\":" ++ picture, "done\",\"output_index\":1,\"item\":" ++ message }, .output = null },
        .{ .output = "{\"type\":\"message\",\"status\":\"generating\"}", .fails = error.UnfinishedItem },
        .{ .output = "{\"type\":\"web_search_call\",\"status\":\"completed\"}", .fails = error.UnknownOutputItem },
        // The final list lacks a streamed picture: at the end, in the middle, and either one of two.
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ message, "done\",\"output_index\":1,\"item\":" ++ picture }, .output = message },
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ think, "done\",\"output_index\":1,\"item\":" ++ picture, "done\",\"output_index\":2,\"item\":" ++ message }, .output = think ++ "," ++ message },
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ picture, "done\",\"output_index\":1,\"item\":" ++ again, "done\",\"output_index\":2,\"item\":" ++ message }, .output = picture ++ "," ++ message },
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ picture, "done\",\"output_index\":1,\"item\":" ++ again, "done\",\"output_index\":2,\"item\":" ++ message }, .output = again ++ "," ++ message },
        // Any other item that is missing or different still fails.
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ message, "done\",\"output_index\":1,\"item\":" ++ picture, "done\",\"output_index\":2,\"item\":" ++ think }, .output = message, .fails = error.InvalidItemIndex },
        .{ .events = &.{ "done\",\"output_index\":0,\"item\":" ++ picture, "done\",\"output_index\":1,\"item\":" ++ think }, .output = message, .fails = error.ItemMismatch },
        .{ .events = &.{"added\",\"output_index\":0,\"item\":" ++ message}, .output = picture, .fails = error.ItemMismatch },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var s: c.Stream = .{ .arena = a };
        for (case.events) |event| _ = try s.feed(try a.print("{{\"type\":\"response.output_item.{s}}}", .{event}));
        const output = if (case.output) |items| try a.print("\"output\":[{s}],", .{items}) else "";
        const last = s.feed(try a.print("{{\"type\":\"response.completed\",\"response\":{{\"status\":\"completed\",{s}{s}}}}}", .{ output, usage }));
        if (case.fails) |err| {
            try t.expectError(err, last);
            continue;
        }
        const got = (try last).completed;
        try t.expect(got.picture);
        try t.expectEqualStrings("ok", got.model.assistant_text);
        try t.expectEqual(4, got.usage.?.input_tokens);
        try t.expectEqual(null, got.usage.?.writes);
    }
    // A response that fails after the picture keeps its counts, unless they contradict each other.
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s: c.Stream = .{ .arena = ar.allocator() };
    const failed = try s.feed("{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"output\":[" ++ picture ++ "]," ++ usage ++ "}}");
    try t.expect(failed.failed.incomplete);
    const kept = (try s.latest_usage).?;
    try t.expectEqual(4, kept.input_tokens);
    try t.expectEqual(null, kept.writes);
    for ([_][]const u8{
        "{\"type\":\"response.incomplete\",\"response\":{\"output\":[" ++ picture ++ "],\"usage\":{\"input_tokens\":10,\"output_tokens\":2,\"input_tokens_details\":{\"cached_tokens\":3,\"cache_write_tokens\":8}}}}",
        "{\"type\":\"response.failed\",\"response\":{\"output\":[" ++ picture ++ "]}}",
    }) |event| {
        s = .{ .arena = ar.allocator() };
        _ = try s.feed(event);
        try t.expectError(error.InvalidUsage, s.latest_usage);
    }
}
