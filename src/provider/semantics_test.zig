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
    try t.expectError(error.InvalidArguments, stream.feed(
        \\{"type":"response.function_call_arguments.done","output_index":4,"arguments":"{\"command\":\"invalid\",\"timeout_s\":0}"}
    ));
    const partial = stream.partial();
    try t.expect(partial.status == .incomplete);
    try t.expectEqual(2, partial.tool_calls.len);
    try t.expectEqualStrings("echo 1", partial.tool_calls[0].args.command);
    try t.expectEqualStrings("other", partial.tool_calls[1].call_id);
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

test "Chat and Messages refuse an image in new input or in history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const images = [_]m.Image{try .init(a, "\xff\xd8\xff")};
    for ([_]common.Input{
        .{ .model = "m", .messages = &.{.{ .text = "look", .images = &images }} },
        .{ .model = "m", .history = &.{.{ .kind = .user, .text = "look", .images = &images }} },
    }) |in| {
        try t.expectError(error.ImagesUnsupported, @import("chat.zig").encode(a, .glm, "https://example.org/v1", in));
        try t.expectError(error.ImagesUnsupported, @import("messages.zig").encode(a, "https://example.org/v1", in));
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
