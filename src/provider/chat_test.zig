const std = @import("std");
const t = std.testing;
const A = std.mem.Allocator;
const m = @import("hanu_model");
const chat = @import("chat.zig");
const c = @import("common.zig");
const sse = @import("wire_sse.zig");

const endpoint = "https://example.org/v1/chat/completions";
const usage =
    \\{"prompt_tokens":10,"completion_tokens":7,"total_tokens":17,"prompt_cache_hit_tokens":3,"prompt_cache_miss_tokens":7}
;
const stop =
    \\{"id":"r","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
;
const tools =
    \\{"id":"r","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
;
const call =
    \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"type":"function","id":"x","function":{"name":"bash","arguments":"{\"command\":\"pwd\"}"}}]}}]}
;
const trailer = "{\"choices\":[],\"usage\":" ++ usage ++ "}";

fn stream(a: A) !chat.Stream {
    return (try chat.encode(a, .deepseek, endpoint, .{ .model = "m", .effort = "high" })).stream;
}

fn feed(s: *chat.Stream, data: []const u8) !c.Update {
    return s.feed(.{ .data = data, .event = null });
}

fn json(a: A, raw: []const u8) !std.json.ObjectMap {
    return (try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})).object;
}

fn expectJson(a: A, expected: []const u8, actual: std.json.Value) !void {
    try t.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(a, actual, .{}));
}

test "Chat sends a system message only for non-empty instructions" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const user =
        \\{"role":"user","content":"Reply OK."}
    ;
    const system =
        \\{"role":"system","content":"system prompt"}
    ;
    for (std.enums.values(c.Profile)) |profile| {
        var input: c.Input = .{ .model = "m", .messages = &.{.{ .text = "Reply OK." }} };
        const empty = try json(a, (try chat.encode(a, profile, endpoint, input)).body);
        try expectJson(a, "[" ++ user ++ "]", empty.get("messages").?);

        input.instructions = "system prompt";
        const non_empty = try json(a, (try chat.encode(a, profile, endpoint, input)).body);
        try expectJson(a, "[" ++ system ++ "," ++ user ++ "]", non_empty.get("messages").?);
    }
}

test "Chat sends images after their text, in history as in new input" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const png = "\x89PNG\r\n\x1a\nfixture";
    const jpeg = "\xff\xd8\xff";
    const images = [_]m.Image{ try .init(a, png), try .init(a, jpeg) };
    const same = [_]m.Image{ images[0], images[0] };
    const blobs = [_]m.context.ResolvedBlob{ .{ .hash = .of(png), .bytes = png }, .{ .hash = .of(jpeg), .bytes = jpeg } };
    const png_part =
        \\{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgpmaXh0dXJl"}}
    ;
    const two = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"look\"}," ++ png_part ++
        ",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/jpeg;base64,/9j/\"}}]}";
    const twice = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"again\"}," ++ png_part ++ "," ++ png_part ++ "]}";

    const first = try chat.encode(a, .glm, endpoint, .{ .model = "m", .blobs = &blobs, .messages = &.{.{ .text = "look", .images = &images }} });
    try t.expect(std.mem.find(u8, first.body, "\"messages\":[" ++ two ++ "],\"tools\":") != null);
    const later = try chat.encode(a, .glm, endpoint, .{
        .model = "m",
        .blobs = &blobs,
        .history = &.{
            .{ .kind = .user, .text = "look", .images = &images },
            .{ .kind = .assistant, .tool_calls = &.{.{ .call_id = "a", .args = .{ .command = "pwd" } }} },
            .{ .kind = .tool_output, .call_id = "a", .output = "/" },
        },
        .messages = &.{.{ .text = "again", .images = &same }},
    });
    try t.expect(std.mem.find(u8, later.body, "\"messages\":[" ++ two ++
        \\,{"role":"assistant","content":null,"tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pwd\",\"timeout_s\":120}"}}]},{"role":"tool","content":"/","tool_call_id":"a"},
    ++ twice ++ "],\"tools\":") != null);
    try t.expectError(error.ImageUnavailable, chat.encode(a, .glm, endpoint, .{ .model = "m", .messages = &.{.{ .text = "look", .images = &images }} }));
}

test "Chat leaves out an empty text beside images and keeps their order" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const one = "\x89PNG\r\n\x1a\none";
    const two = "\x89PNG\r\n\x1a\ntwo";
    const images = [_]m.Image{ try .init(a, one), try .init(a, two) };
    const blobs = [_]m.context.ResolvedBlob{ .{ .hash = .of(one), .bytes = one }, .{ .hash = .of(two), .bytes = two } };
    const req = try chat.encode(a, .glm, endpoint, .{ .model = "m", .blobs = &blobs, .history = &.{.{ .kind = .user, .text = "", .images = &images, .environment_notice = true }} });
    const notice = try std.json.Stringify.valueAlloc(a, m.feedback.environment_notice, .{});
    try t.expect(std.mem.find(u8, req.body, try a.print("\"messages\":[{{\"role\":\"system\",\"content\":{s}}}," ++
        \\{{"role":"user","content":[{{"type":"image_url","image_url":{{"url":"data:image/png;base64,iVBORw0KGgpvbmU="}}}},{{"type":"image_url","image_url":{{"url":"data:image/png;base64,iVBORw0KGgp0d28="}}}}]}}],"tools":
    , .{notice})) != null);
}

test "Chat replays interleaved calls as one assistant, then exact receipts and steering" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    var r = std.Io.Reader.fixed(
        \\data: {"id":"r","choices":[{"index":0,"delta":{"role":"assistant","content":null}}]}
        \\
        \\data: {"id":"r","choices":[{"index":0,"delta":{"reasoning_content":"私"}}]}
        \\
        \\data: {"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ec"}},{"index":0,"id":"a","type":"function","function":{"name":"bash","arguments":"{ \"command\": "}}]}}]}
        \\
        \\data: {"id":"r","choices":[{"index":0,"delta":{"reasoning_content":"密","tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"bash","arguments":"\"pwd\" }"}},{"index":1,"function":{"arguments":"ho ☕\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":10,"completion_tokens":7,"prompt_cache_hit_tokens":3,"prompt_cache_miss_tokens":7}}
        \\
        \\data: [DONE]
        \\
        \\
    );
    var frames: sse.Frames = .{};
    defer frames.deinit(t.allocator);
    for (0..4) |i| {
        const u = try s.feed(try frames.next(t.allocator, &r));
        try t.expect(if (i == 0) u == .ignored else u == .content);
        try t.expectEqual(i != 0, s.seen);
        try t.expectEqualStrings("", s.partial().reasoning_summary);
    }
    try t.expect(!s.finished);
    const previews = s.partial().tool_calls;
    try t.expectEqual(2, previews.len);
    for (previews) |preview| try t.expectEqualDeep(preview, s.nextReady().?.ready);
    try t.expect(s.nextReady() == null);
    try t.expectEqualStrings("pwd", previews[0].args.command);
    try t.expectEqualStrings("echo ☕", previews[1].args.command);
    try t.expectEqual(3, (try s.latest_usage).?.reads.?);
    const done = (try s.feed(try frames.next(t.allocator, &r))).completed;
    try t.expectEqualDeep(previews, done.model.tool_calls);
    try t.expectEqualStrings("", done.model.reasoning_summary);
    try t.expectEqual(1, done.blobs.len);
    try t.expect(m.BlobHash.of(done.blobs[0].bytes).eql(done.model.opaque_blobs[0]));
    try t.expect(std.mem.find(u8, done.blobs[0].bytes, "私密") != null);
    const input: c.Input = .{
        .model = "m",
        .instructions = "system prompt",
        .messages = &.{ .{ .text = "next" }, .{ .text = "steer" } },
        .effort = "max",
        .history = &.{
            .{ .kind = .user, .text = "go" },
            .{ .kind = .assistant, .text = done.model.assistant_text, .tool_calls = done.model.tool_calls, .opaque_ref = &done.blobs[0].hash.hex() },
            .{ .kind = .tool_output, .call_id = "a", .output = "result\n[meter ...]" },
            .{ .kind = .tool_output, .call_id = "b", .output = "☕" },
        },
        .blobs = done.blobs,
    };
    const req = try chat.encode(a, .deepseek, endpoint, input);
    const root = try json(a, req.body);
    try expectJson(a,
        \\[{"role":"system","content":"system prompt"},{"role":"user","content":"go"},{"role":"assistant","content":null,"reasoning_content":"私密","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{ \"command\": \"pwd\" }"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo ☕\"}"}}]},{"role":"tool","content":"result\n[meter ...]","tool_call_id":"a"},{"role":"tool","content":"☕","tool_call_id":"b"},{"role":"user","content":"next"},{"role":"user","content":"steer"}]
    , root.get("messages").?);
    try expectJson(a,
        \\[{"type":"function","function":{"name":"bash","description":"Run a shell command and return its bounded output.","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout_s":{"type":"integer","minimum":1,"maximum":86400},"cwd":{"type":"string"},"description":{"type":"string","description":"Clear, concise description of what this command does in active voice, 5–10 words (for example: 'List files in the current directory', 'Run the test suite')."}},"required":["command"],"additionalProperties":false}}}]
    , root.get("tools").?);
    try t.expectEqualStrings("max", root.get("reasoning_effort").?.string);
    try t.expect(root.get("stream").?.bool);
    try expectJson(a, "{\"type\":\"enabled\"}", root.get("thinking").?);
    try expectJson(a, "{\"include_usage\":true}", root.get("stream_options").?);
    try t.expectEqual(7, root.count());
    var wrong = input;
    wrong.blobs = &.{};
    try t.expectError(error.PrivateHistoryMismatch, chat.encode(a, .deepseek, endpoint, wrong));
    wrong = input;
    wrong.model = "other";
    for ([_]chat.Request{
        try chat.encode(a, .deepseek, endpoint, wrong),
        try chat.encode(a, .deepseek, "https://other", input),
        try chat.encode(a, .glm, endpoint, input),
    }) |foreign| {
        try t.expect(std.mem.find(u8, foreign.body, "私密") == null);
        try t.expect(std.mem.find(u8, foreign.body, "reasoning_content") == null);
        try t.expect(std.mem.find(u8, foreign.body, "pwd") != null);
    }
}

test "Chat allows notes, edited rows and missing reasoning, omits foreign blobs" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const producer = try c.Producer.init(a, "responses", endpoint, "m");
    const foreign = try producer.bind(a, .{ .encrypted_content = "secret" });
    const input: c.Input = .{ .model = "m", .effort = "low", .blobs = &.{foreign}, .history = &.{
        .{ .kind = .note, .text = "edited" },
        .{ .kind = .assistant, .text = "", .opaque_ref = &foreign.hash.hex() },
        .{ .kind = .assistant, .text = "authored" },
        .{ .kind = .assistant, .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "pwd" } }} },
        .{ .kind = .tool_output, .call_id = "x", .output = "\xff" },
    } };
    const root = try json(a, (try chat.encode(a, .glm, endpoint, input)).body);
    try expectJson(a,
        \\[{"role":"assistant","content":"[context note]\nedited"},{"role":"assistant","content":""},{"role":"assistant","content":"authored"},{"role":"assistant","content":null,"tool_calls":[{"id":"x","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pwd\",\"timeout_s\":120}"}}]},{"role":"tool","content":"�","tool_call_id":"x"}]
    , root.get("messages").?);
    try expectJson(a, "{\"type\":\"enabled\",\"clear_thinking\":false}", root.get("thinking").?);
    try t.expect(root.get("tool_stream").?.bool and !root.contains("stream_options"));
    try t.expectError(error.BackgroundReplayUnsupported, chat.encode(a, .glm, endpoint, .{ .model = "m", .history = &.{.{ .kind = .background_result }} }));
}

test "DeepSeek replays reasoning without tool calls as empty assistant content" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    _ = try feed(&s,
        \\{"id":"r","model":"deepseek-served","choices":[{"index":0,"delta":{"reasoning_content":"x"},"finish_reason":"stop"}]}
    );
    _ = try feed(&s, trailer);
    const done = (try feed(&s, "[DONE]")).completed;
    try t.expectEqualStrings("deepseek-served", done.served_model.name().?);
    const request = try chat.encode(a, .deepseek, endpoint, .{
        .model = "m",
        .blobs = done.blobs,
        .history = &.{.{ .kind = .assistant, .text = done.model.assistant_text, .opaque_ref = &done.blobs[0].hash.hex() }},
    });
    const messages = (try json(a, request.body)).get("messages").?.array.items;
    try expectJson(a,
        \\{"role":"assistant","content":"","reasoning_content":"x"}
    , messages[0]);
}

test "Chat keeps explicit empty content and reasoning but not stale private data after edits" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"content":"","reasoning_content":""}}]}
    );
    _ = try feed(&s, call);
    _ = try feed(&s, tools);
    _ = try feed(&s, trailer);
    const done = (try feed(&s, "[DONE]")).completed;
    var rows = [_]m.context.Row{
        .{ .kind = .assistant, .text = "", .tool_calls = done.model.tool_calls, .opaque_ref = &done.blobs[0].hash.hex() },
        .{ .kind = .tool_output, .call_id = "x", .output = "done" },
    };
    const in: c.Input = .{ .model = "m", .history = &rows, .blobs = done.blobs };
    const same = (try chat.encode(a, .deepseek, endpoint, in)).body;
    try t.expect(std.mem.find(u8, same, "\"content\":\"\",\"reasoning_content\":\"\"") != null);
    rows[0].text = "edited";
    const edited = (try chat.encode(a, .deepseek, endpoint, in)).body;
    try t.expect(std.mem.find(u8, edited, "edited") != null and std.mem.find(u8, edited, "reasoning_content") == null);
}

test "Chat joins UTF-8 split across deltas without previewing partial code points" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    const prefix = "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"";
    const suffix = "\"}}]}";
    const first = try feed(&s, prefix ++ "a\xf0\x9f" ++ suffix);
    try t.expectEqualStrings("a", first.notice.text);
    try t.expectEqualStrings("a", s.partial().assistant_text);
    const second = try feed(&s, prefix ++ "\x98\x80b" ++ suffix);
    try t.expectEqualStrings("😀b", second.notice.text);
    _ = try feed(&s, stop);
    _ = try feed(&s, trailer);
    const done = (try feed(&s, "[DONE]")).completed;
    try t.expectEqualStrings("a😀b", done.model.assistant_text);
    try t.expectEqual(10, done.model.usage.input);
    try t.expectEqual(10, done.model.usage.context);
    try t.expectEqual(3, done.model.usage.cached);
    try t.expectEqual(7, done.model.usage.output);
    try t.expectEqualDeep(done.usage, try s.latest_usage);
}

test "Chat ignores empty tool IDs and names in argument deltas" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"x","function":{"name":"bash","arguments":"{\"command\":"}}]}}]}
    );
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"","function":{"name":"","arguments":"\"pwd\"}"}}]},"finish_reason":"tool_calls"}]}
    );
    _ = try feed(&s, trailer);
    const calls = (try feed(&s, "[DONE]")).completed.model.tool_calls;
    try t.expectEqual(1, calls.len);
    try t.expectEqualStrings("x", calls[0].call_id);
    try t.expectEqualStrings("pwd", calls[0].args.command);
}

test "Chat rejects identity conflicts, legacy calls and contradictory finishes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        \\{"id":"","choices":[{"index":0,"delta":{}}]}
        ,
        \\{"id":"other","choices":[{"index":0,"delta":{}}]}
        ,
        \\{"id":"r","choices":[{"index":1,"delta":{}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{}},{"index":1,"delta":{}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"function_call":{}}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"y"}]}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"x"}}]}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"type":"custom"}]}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"id":"x"}]}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"finish_reason":"surprise"}]}
        ,
        stop,
        "[DONE]",
    }) |bad| {
        var s = try stream(ar.allocator());
        _ = try feed(&s, call);
        if (feed(&s, bad)) |_| return error.AcceptedInvalidChunk else |_| {}
    }
    var empty = try stream(ar.allocator());
    try t.expectError(error.InvalidFinish, feed(&empty, tools));
    for ([_][]const u8{ call, stop, tools }) |late| {
        var s = try stream(ar.allocator());
        _ = try feed(&s, stop);
        try t.expectError(error.InvalidFinish, feed(&s, late));
    }
}

test "Chat rejects gaps, duplicate IDs and indexes out of range" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{
        \\{"index":2,"id":"y","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}
        ,
        \\{"index":1,"id":"x","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}
        ,
        \\{"index":1024,"id":"y"}
        ,
    }) |bad| {
        var s = try stream(a);
        _ = try feed(&s, call);
        const chunk = try std.mem.concat(a, u8, &.{ "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[", bad, "]},\"finish_reason\":\"tool_calls\"}]}" });
        if (feed(&s, chunk)) |_| return error.AcceptedInvalidCall else |_| {}
        try t.expectEqual(0, s.partial().tool_calls.len);
    }
}

test "Chat answers a call with bad arguments and replays it as valid JSON" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2][]const u8{
        .{ "\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"", "the arguments are not valid JSON (UnexpectedEndOfInput)" },
        .{ "\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":5}\"", "\"command\" must be a string" },
        .{ "\"name\":\"bash\",\"arguments\":{\"command\":\"ls\"}", "the arguments must be a string that holds a JSON object" },
        .{ "\"name\":\"bash\",\"arguments\":[123,125]", "the arguments must be a string that holds a JSON object" },
        .{ "\"name\":\"bash\"", "the arguments are not valid JSON (UnexpectedEndOfInput)" },
        .{ "\"name\":\"ls\",\"arguments\":\"{}\"", "there is no tool \"ls\", only \"bash\"" },
    }) |case| {
        var s = try stream(a);
        _ = try feed(&s, call);
        _ = try feed(&s, try a.print("{{\"id\":\"r\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":1,\"id\":\"y\",\"type\":\"function\",\"function\":{{{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}", .{case[0]}));
        const done = (try s.feed(.{ .data = "[DONE]", .event = null })).completed;
        const got = done.model.tool_calls;
        try t.expect(got.len == 2 and got[0].invalid == null);
        try t.expect(std.mem.startsWith(u8, got[1].invalid.?, try a.print("InvalidToolCall: {s}. No command ran.", .{case[1]})));
        const ref = done.blobs[0].hash.hex();
        const body = (try chat.encode(a, .deepseek, endpoint, .{ .model = "m", .blobs = done.blobs, .history = &.{
            .{ .kind = .user, .text = "go" },
            .{ .kind = .assistant, .text = "", .tool_calls = got, .opaque_ref = &ref },
            .{ .kind = .tool_output, .call_id = got[0].call_id, .output = "ok" },
            .{ .kind = .tool_output, .call_id = got[1].call_id, .output = got[1].invalid.? },
        } })).body;
        const messages = (try json(a, body)).get("messages").?.array.items;
        const sent = messages[1].object.get("tool_calls").?.array.items;
        try expectJson(a,
            \\{"id":"y","type":"function","function":{"name":"bash","arguments":"{\"command\":\"\",\"timeout_s\":120}"}}
        , sent[1]);
        try t.expectEqualStrings(s.slots.items[0].args.items, sent[0].object.get("function").?.object.get("arguments").?.string);
    }
}

test "Chat names a gap in the tool call numbering and publishes no call" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"y","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}}]}
    );
    try t.expectError(error.ToolCallIndexGap, feed(&s, tools));
    try t.expectEqual(0, s.partial().tool_calls.len);
}

test "Chat names an empty tool call that leaves no gap" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"","function":{"name":"","arguments":""}}]}}]}
    );
    try t.expectError(error.EmptyToolCall, feed(&s, tools));
}

test "Chat maps non-success finishes and never publishes blobs on failure" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "length", "model_context_window_exceeded", "aborted", "network_error", "insufficient_system_resource" }, 0..) |reason, i| {
        var s = try stream(a);
        const raw = try std.json.Stringify.valueAlloc(a, .{ .id = "r", .choices = .{.{ .index = 0, .finish_reason = reason }} }, .{});
        _ = try feed(&s, raw);
        _ = try feed(&s, trailer);
        const f = (try feed(&s, "[DONE]")).failed;
        try t.expectEqual(i < 3, f.incomplete);
        if (!f.incomplete) try t.expect(f.code == .server_error or f.code == .overloaded);
        try t.expect(!s.seen and s.finished);
        try t.expectEqual(0, s.partial().opaque_blobs.len);
        try t.expectEqual(7, (try s.latest_usage).?.output_tokens);
    }
}

test "Chat refusal overrides success, clears previews, charges usage and suppresses calls" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        \\{"id":"r","choices":[{"index":0,"finish_reason":"content_filter"}]}
        ,
        \\{"id":"r","choices":[{"index":0,"finish_reason":"sensitive"}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"refusal":"no","content":"hidden"},"finish_reason":"stop"}]}
        ,
        \\{"id":"r","choices":[{"index":0,"delta":{"refusal":"no"},"finish_reason":"vendor_block"}]}
        ,
        \\{"id":"r","choices":[{"index":0,"message":{"refusal":"no"},"finish_reason":"tool_calls"}]}
        ,
    }) |raw| {
        var s = try stream(ar.allocator());
        _ = try feed(&s,
            \\{"id":"r","choices":[{"index":0,"delta":{"content":"preview","reasoning_content":"private"}}]}
        );
        _ = try feed(&s, call);
        _ = try feed(&s, raw);
        _ = try feed(&s, trailer);
        try t.expect((try feed(&s, "[DONE]")).failed.incomplete);
        try t.expectEqualDeep(m.ModelTurn{ .status = .incomplete }, s.partial());
        try t.expectEqual(10, (try s.latest_usage).?.input_tokens);
    }
}

test "Chat prefers root usage, falls back to choice zero and tracks absent cache reads" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_][]const u8{
        \\{"id":"r","choices":[{"index":0,"finish_reason":"stop","usage":{"prompt_tokens":1,"completion_tokens":1}}],"usage":{"prompt_tokens":10,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":3}}}
        ,
        \\{"id":"r","choices":[{"index":0,"finish_reason":"stop","usage":{"prompt_tokens":10,"completion_tokens":7,"cached_tokens":3}}]}
        ,
        \\{"id":"r","choices":[{"index":0,"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":7}}
        ,
    }, 0..) |raw, i| {
        var s = try stream(ar.allocator());
        _ = try feed(&s, raw);
        const u = (try feed(&s, "[DONE]")).completed.usage.?;
        try t.expectEqual(10, u.input_tokens);
        try t.expectEqual(7, u.output_tokens);
        try t.expectEqual(@as(?u64, if (i == 2) null else 3), u.reads);
    }
}

test "Chat charges the last usage report, or an unknown amount if it is unusable" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const interim =
        \\{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":1}}
    ;
    for ([_][]const u8{
        \\{"choices":[],"usage":{"prompt_tokens":10}}
        ,
        \\{"choices":[],"usage":{}}
        ,
        \\{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":8,"total_tokens":17}}
        ,
    }) |unusable| {
        var s = try stream(ar.allocator());
        _ = try feed(&s, stop);
        _ = try feed(&s, unusable);
        _ = try feed(&s, interim);
        _ = try feed(&s, trailer);
        const valid = (try s.latest_usage).?;
        try t.expectEqual(7, valid.output_tokens);
        const done = (try feed(&s, "[DONE]")).completed;
        try t.expectEqualDeep(valid, done.usage.?);
        try t.expectEqualDeep(valid.snapshot(), done.model.usage);

        var late = try stream(ar.allocator());
        _ = try feed(&late, stop);
        _ = try feed(&late, interim);
        _ = try feed(&late, unusable);
        try t.expect((try feed(&late, "[DONE]")).completed.usage == null);
        try t.expectError(error.InvalidUsage, late.latest_usage);
    }
}

test "Chat completes without a usage report on every profile" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]c.Profile{ .deepseek, .glm, .kimi }) |profile| {
        var s = (try chat.encode(ar.allocator(), profile, endpoint, .{ .model = "m" })).stream;
        _ = try feed(&s,
            \\{"id":"r","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}
        );
        const done = (try feed(&s, "[DONE]")).completed;
        try t.expectEqualStrings("ok", done.model.assistant_text);
        try t.expect(done.usage == null and try s.latest_usage == null);
        try t.expectEqualDeep(m.MeterSnapshot{}, done.model.usage);
    }
}

test "Chat completes with unknown cost when all usage reports are invalid" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{
        \\{"total_tokens":17}
        ,
        \\{"prompt_tokens":10,"completion_tokens":7,"total_tokens":16}
        ,
        \\{"prompt_tokens":10,"completion_tokens":7,"prompt_cache_hit_tokens":4,"prompt_cache_miss_tokens":7}
        ,
        \\{"prompt_tokens":10,"completion_tokens":7,"cached_tokens":1,"prompt_tokens_details":{"cached_tokens":3}}
        ,
        \\{"prompt_tokens":10,"completion_tokens":7,"cached_tokens":11}
        ,
        \\{"prompt_tokens":18446744073709551615,"completion_tokens":1}
        ,
        \\{"prompt_tokens":-1,"completion_tokens":7}
        ,
    }) |bad| {
        var s = try stream(a);
        _ = try feed(&s,
            \\{"id":"r","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}
        );
        _ = try feed(&s, try std.mem.concat(a, u8, &.{ "{\"choices\":[],\"usage\":", bad, "}" }));
        try t.expect(!s.finished);
        try t.expect(try s.latest_usage == null);
        const done = (try feed(&s, "[DONE]")).completed;
        try t.expectEqualStrings("ok", done.model.assistant_text);
        try t.expect(done.usage == null);
        try t.expectEqualDeep(m.MeterSnapshot{}, done.model.usage);
        try t.expectError(error.InvalidUsage, s.latest_usage);
    }
}

test "Chat recognizes remote errors before payloads, without WS recovery codes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    const failed = (try feed(&s,
        \\{"error":{"status":429,"type":"rate_limit_reached_error","message":"redacted"},"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":7}}
    )).failed;
    try t.expectEqual(.rate_limit_exceeded, failed.code);
    try t.expect(!failed.incomplete and !s.seen and s.finished);
    try t.expectEqual(429, failed.status);
    try t.expectEqual(10, (try s.latest_usage).?.input_tokens);
    try t.expectEqual(.unknown, chat.httpError(a, "{\"error\":{\"code\":\"previous_response_not_found\"}}"));
    var glm = try stream(a);
    const busy = (try feed(&glm,
        \\{"error":{"code":"1302"}}
    )).failed;
    try t.expectEqual(.rate_limit_exceeded, busy.code);
    var late = try stream(a);
    _ = try feed(&late, call);
    const filtered = (try feed(&late,
        \\{"error":{"code":"1301"},"choices":[{"index":0,"usage":{"prompt_tokens":10,"completion_tokens":7}}]}
    )).failed;
    try t.expectEqual(.unknown, filtered.code);
    try t.expectEqual(7, (try late.latest_usage).?.output_tokens);
    try t.expectEqual(.overloaded, chat.httpError(a, "{\"error\":{\"code\":\"1305\"}}"));
}

test "Chat keeps reasoning bound to the preceding assistant on a full replay" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var rows: [2]m.context.Row = undefined;
    var blobs: [2]m.context.ResolvedBlob = undefined;
    for (0..2) |i| {
        var req = try chat.encode(a, .glm, endpoint, .{ .model = "m", .history = rows[0..i], .blobs = blobs[0..i] });
        try t.expectEqualStrings("high", (try json(a, req.body)).get("reasoning_effort").?.string);
        _ = try feed(&req.stream,
            \\{"id":"r","choices":[{"index":0,"delta":{"content":"same","reasoning_content":"secret"},"finish_reason":"stop"}]}
        );
        _ = try feed(&req.stream, trailer);
        const done = (try feed(&req.stream, "[DONE]")).completed;
        blobs[i] = done.blobs[0];
        rows[i] = .{ .kind = .assistant, .text = done.model.assistant_text, .opaque_ref = try a.dupe(u8, &blobs[i].hash.hex()) };
    }
    try t.expect(!blobs[0].hash.eql(blobs[1].hash));
    const in: c.Input = .{ .model = "m", .history = &rows, .blobs = &blobs };
    const full = try chat.encode(a, .glm, endpoint, in);
    try t.expectEqual(2, std.mem.count(u8, full.body, "secret"));
    std.mem.swap(m.context.Row, &rows[0], &rows[1]);
    const swapped = try chat.encode(a, .glm, endpoint, in);
    try t.expectEqual(0, std.mem.count(u8, swapped.body, "secret"));
    try t.expectEqual(2, std.mem.count(u8, swapped.body, "same"));
}

test "Chat late refusal retracts sealed previews before DONE" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    _ = try feed(&s, call);
    _ = try feed(&s, tools);
    _ = try feed(&s, trailer);
    try t.expect(!s.finished and s.seen);
    try t.expectEqual(1, s.partial().tool_calls.len);
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"message":{"refusal":"no"}}]}
    );
    try t.expectEqual(0, s.partial().tool_calls.len);
    try t.expect((try feed(&s, "[DONE]")).failed.incomplete);
    try t.expectEqual(3, (try s.latest_usage).?.reads.?);
}

test "Chat preserves the error over a malformed choice" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var other = try stream(ar.allocator());
    const err = (try feed(&other,
        \\{"error":{"type":"server_error"},"choices":[{}],"usage":{"total_tokens":17}}
    )).failed;
    try t.expectEqual(.server_error, err.code);
    try t.expectError(error.InvalidUsage, other.latest_usage);
}

test "Chat partial output excludes private text and unsealed calls on an SSE drop" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    var frames: sse.Frames = .{};
    defer frames.deinit(t.allocator);
    var reader = std.Io.Reader.fixed(
        \\data: {"id":"r","choices":[{"index":0,"delta":{"reasoning_content":"why","tool_calls":[{"index":0,"id":"x","function":{"name":"bash","arguments":"{"}}]}}],"usage":{"prompt_tokens":10,"completion_tokens":4}}
        \\
        \\data: {"id":"r","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":7}}
        \\
        \\
    );
    for (0..2) |_| _ = try s.feed(try frames.next(t.allocator, &reader));
    try t.expectError(error.EndOfStream, frames.next(t.allocator, &reader));
    try t.expect(!s.finished and s.seen);
    try t.expectEqualDeep(m.ModelTurn{ .status = .incomplete }, s.partial());
    try t.expectEqual(7, (try s.latest_usage).?.output_tokens);
}

test "Chat distinguishes literal backslashes from private-use escapes in split UTF-8" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const prefix =
        \\{"id":"r","choices":[{"index":0,"delta":{"content":"
    ;
    const suffix = "\"}}]}";
    var s = try stream(ar.allocator());
    _ = try feed(&s, prefix ++ "\\\\ue0\\\\uE080\xe2" ++ suffix);
    _ = try feed(&s, prefix ++ "\x98\x95" ++ suffix);
    try t.expectEqualStrings("\\ue0\\uE080☕", s.partial().assistant_text);
    for ([_][]const u8{ "\\ue080", "\\\\\\uE080" }) |escape| {
        var collision = try stream(ar.allocator());
        const frame = try std.mem.concat(ar.allocator(), u8, &.{ prefix, escape, "\xe2", suffix });
        try t.expectError(error.InvalidUtf8, feed(&collision, frame));
    }
}

test "Chat joins split private and tool bytes separately and rejects truncated UTF-8" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try stream(a);
    for ([_][]const u8{
        "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"\xe7\xa7\",\"tool_calls\":[{\"index\":0,\"id\":\"咖\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo \xe2\"}}]}}]}",
        "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"\x81\",\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\x98\x95\\\"}\"}}]}}]}",
        tools,
        trailer,
    }, 0..) |chunk, i| {
        const update = try feed(&s, chunk);
        try t.expect(if (i < 2) update == .content else update == .none);
    }
    const done = (try feed(&s, "[DONE]")).completed;
    try t.expectEqualStrings("咖", done.model.tool_calls[0].call_id);
    try t.expectEqualStrings("echo ☕", done.model.tool_calls[0].args.command);
    try t.expect(std.mem.find(u8, done.blobs[0].bytes, "私") != null);
    var truncated = try stream(a);
    _ = try feed(&truncated, "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\xe7\"}}]}");
    _ = try feed(&truncated, stop);
    _ = try feed(&truncated, trailer);
    try t.expectError(error.InvalidUtf8, feed(&truncated, "[DONE]"));
}

test "Chat notices remain readable after text grows and a choice-only usage trailer drains" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try stream(ar.allocator());
    const first = (try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"content":"keep"}}]}
    )).notice.text;
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"delta":{"content":"adding a larger payload to force the previous preview out of its initial allocation, which may be waiting in the mailbox"},"finish_reason":"stop"}]}
    );
    try t.expectEqualStrings("keep", first);
    _ = try feed(&s,
        \\{"id":"r","choices":[{"index":0,"usage":{"prompt_tokens":10,"completion_tokens":7}}]}
    );
    try t.expectEqual(10, (try feed(&s, "[DONE]")).completed.usage.?.input_tokens);
}

test "Kimi omits thinking and reads the write count from a usage trailer" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var req = try chat.encode(a, .kimi, endpoint, .{ .model = "kimi-k3" });
    const body = try json(a, req.body);
    try t.expect(!body.contains("thinking") and !body.contains("tool_stream"));
    try t.expectEqual(16384, body.get("max_tokens").?.integer);
    try t.expect(body.get("stream_options").?.object.get("include_usage").?.bool);
    const last =
        \\{"id":"r","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":3,"cache_write_tokens":2}}}
    ;
    _ = try feed(&req.stream, stop);
    _ = try feed(&req.stream, last);
    const u = (try feed(&req.stream, "[DONE]")).completed.usage.?;
    try t.expectEqual(@as(?u64, 2), u.writes);
    try t.expectEqualDeep(m.MeterSnapshot{ .input = 10, .context = 10, .cached = 3, .output = 7 }, u.snapshot());
    var other = try stream(a);
    _ = try feed(&other, last);
    try t.expectEqual(@as(?u64, 0), (try other.latest_usage).?.writes);
}

test "Kimi defaults omitted writes to zero on failed attempts" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "{}", "{\"cache_write_tokens\":0}", "{\"cache_write_tokens\":2}" }, [_]?u64{ 0, 0, 2 }) |details, writes| {
        var s = (try chat.encode(a, .kimi, endpoint, .{ .model = "m" })).stream;
        _ = try feed(&s, try std.mem.concat(a, u8, &.{
            \\{"id":"r","choices":[{"index":0,"usage":{"prompt_tokens":10,"completion_tokens":7,"cached_tokens":3,"prompt_tokens_details":
            ,
            details,
            "}}]}",
        }));
        const f = (try feed(&s,
            \\{"error":{"status":429,"type":"engine_overloaded_error"}}
        )).failed;
        try t.expectEqual(.overloaded, f.code);
        const u = (try s.latest_usage).?;
        try t.expectEqual(@as(?u64, 3), u.reads);
        try t.expectEqual(writes, u.writes);
    }
}

test "Kimi counts repeated stream usage once" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{
        .{
            "kimi-k2.6", 0, 0,
            \\"cached_tokens":0
        },
        .{
            "kimi-k2.6", 2048, 0,
            \\"cached_tokens":2048,"prompt_tokens_details":{"cached_tokens":2048}
        },
        .{
            "kimi-k3", 0, 3584,
            \\"cached_tokens":0,"prompt_tokens_details":{"cache_write_tokens":3584}
        },
        .{
            "kimi-k3", 3584, 0,
            \\"cached_tokens":3584,"prompt_tokens_details":{"cached_tokens":3584,"cache_write_tokens":0}
        },
    }) |case| {
        const model, const reads, const writes, const cache_fields = case;
        var s = (try chat.encode(a, .kimi, endpoint, .{ .model = model })).stream;
        const expected: c.Usage = .{ .input_tokens = 4096, .output_tokens = 7, .reads = reads, .writes = writes };
        const report = "{\"prompt_tokens\":4096,\"completion_tokens\":7," ++ cache_fields ++ "}";
        const finish =
            \\{"id":"r","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":
        ++ report ++ "}";
        try t.expect((try feed(&s, finish)) == .none);
        try t.expectEqualDeep(expected, (try s.latest_usage).?);
        try t.expect((try feed(&s, "{\"choices\":[],\"usage\":" ++ report ++ "}")) == .none);
        const done = (try feed(&s, "[DONE]")).completed;
        try t.expectEqualDeep(expected, done.usage.?);
        try t.expectEqualDeep(expected.snapshot(), done.model.usage);
    }
}

test "Kimi completes with unknown cost on invalid write counts without wrapping" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const counts = "{\"cached_tokens\":3,\"cache_write_tokens\":";
    for ([_][]const u8{
        "null",
        "[]",
        counts ++ "8}",
        counts ++ "-1}",
        counts ++ "null}",
        counts ++ "\"2\"}",
        counts ++ "18446744073709551615}",
        counts ++ "18446744073709551616}",
    }) |details| {
        var s = (try chat.encode(a, .kimi, endpoint, .{ .model = "m" })).stream;
        _ = try feed(&s, call);
        _ = try feed(&s, tools);
        _ = try feed(&s, try std.mem.concat(a, u8, &.{
            \\{"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":7,"prompt_tokens_details":
            ,
            details,
            "}}",
        }));
        const done = (try feed(&s, "[DONE]")).completed;
        try t.expect(done.usage == null and done.model.tool_calls.len != 0);
        try t.expectError(error.InvalidUsage, s.latest_usage);
    }
}

test "Kimi restores null and empty content on unedited assistants without calls" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    inline for (.{ "null", "\"\"" }) |content| {
        var s = (try chat.encode(a, .kimi, endpoint, .{ .model = "m" })).stream;
        _ = try feed(&s, "{\"id\":\"r\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"why\",\"content\":" ++ content ++ "}}]}");
        _ = try feed(&s, stop);
        _ = try feed(&s, trailer);
        const done = (try feed(&s, "[DONE]")).completed;
        const request = try chat.encode(a, .kimi, endpoint, .{
            .model = "m",
            .blobs = done.blobs,
            .history = &.{.{ .kind = .assistant, .text = done.model.assistant_text, .opaque_ref = &done.blobs[0].hash.hex() }},
        });
        const messages = (try json(a, request.body)).get("messages").?.array.items;
        try expectJson(a, "{\"role\":\"assistant\",\"content\":" ++ content ++ ",\"reasoning_content\":\"why\"}", messages[0]);
    }
}

test "Chat captures system_fingerprint on non-shielded frames and rejects invalid or reflected values" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const secrets: c.Secrets = .{ .key = "chat-secret", .headers = &.{ .{ .name = "X-Empty", .value = "" }, .{ .name = "X-Extra", .value = "extra-hdr" } } };

    // Valid fingerprint observed, preserved across shielded/reflected chunks, updated by later valid chunk.
    var s = try stream(a);
    s.secrets = secrets;
    _ = try feed(&s, "{\"id\":\"r\",\"model\":\"deepseek-v3\",\"system_fingerprint\":\"fp_chat_1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi \"}}]}");
    _ = try feed(&s, "{\"id\":\"r\",\"system_fingerprint\":\"fp_shielded\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\xe7\x95\"}}]}");
    _ = try feed(&s, "{\"id\":\"r\",\"system_fingerprint\":\"fp-chat-secret\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\x8c\"}}]}");
    try t.expectEqualStrings("fp_chat_1", s.system_fingerprint.name().?);
    _ = try feed(&s, "{\"id\":\"r\",\"system_fingerprint\":\"fp_chat_2\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    _ = try feed(&s, trailer);
    const done = (try feed(&s, "[DONE]")).completed;
    try t.expectEqualStrings("deepseek-v3", done.served_model.name().?);
    try t.expectEqualStrings("fp_chat_2", done.system_fingerprint.name().?);

    // Invalid and reflected header values stay null.
    for ([_][]const u8{
        "{\"id\":\"r\",\"system_fingerprint\":\"fp_界\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}",
        "{\"id\":\"r\",\"system_fingerprint\":\"x-extra-hdr\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}",
    }) |chunk| {
        var s2 = try stream(a);
        s2.secrets = secrets;
        _ = try feed(&s2, chunk);
        _ = try feed(&s2, trailer);
        try t.expect((try feed(&s2, "[DONE]")).completed.system_fingerprint.name() == null);
    }
}
