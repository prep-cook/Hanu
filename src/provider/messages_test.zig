const std = @import("std");
const t = std.testing;
const m = @import("hanu_model");
const c = @import("common.zig");
const msg = @import("messages.zig");
const sse = @import("wire_sse.zig");
const seg = @import("segment.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const endpoint = "https://example.org/v1/messages";
const model = "claude-opus-5-5";
const start =
    \\{"type":"message_start","message":{"type":"message","role":"assistant","content":[],"stop_reason":null,"usage":{"input_tokens":5,"cache_read_input_tokens":3,"cache_creation_input_tokens":2,"output_tokens":1}}}
;
const text_start =
    \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
;
const text_delta =
    \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"界"}}
;
const block_stop =
    \\{"type":"content_block_stop","index":0}
;
const stop =
    \\{"type":"message_stop"}
;
const price: m.Price = .{ .input = 4 * m.Price.scale, .cached_input = m.Price.scale, .cache_write = 5 * m.Price.scale, .output = 8 * m.Price.scale };

fn charge(u: c.Usage) m.MeterSnapshot {
    var meter = u.snapshot();
    price.charge(&meter, u.reads != null, u.writes);
    return meter;
}

fn request(a: A) !msg.Stream {
    return (try msg.encode(a, endpoint, .{ .model = model, .instructions = "sys", .messages = &.{.{ .text = "go" }} })).stream;
}

fn feed(s: *msg.Stream, data: Text) !c.Update {
    return s.feed(.{ .event = null, .data = data });
}

fn finish(s: *msg.Stream, reason: Text) !c.Update {
    const data = try std.json.Stringify.valueAlloc(s.arena, .{ .type = "message_delta", .delta = .{ .stop_reason = reason } }, .{});
    _ = try feed(s, data);
    return feed(s, stop);
}

fn json(a: A, bytes: Text) !std.json.ObjectMap {
    return (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object;
}

fn expectJson(a: A, expected: Text, value: std.json.Value) !void {
    try t.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(a, value, .{}));
}

test "Messages request: grouped roles, notes, auto Bash, adaptive effort and only two cache markers" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "low", "medium", "high", "xhigh", "max" }) |effort| {
        const req = try msg.encode(a, endpoint, .{
            .model = model,
            .instructions = "sys",
            .effort = effort,
            .cache_key = "unused",
            .history = &.{ .{ .kind = .user, .text = "go" }, .{ .kind = .assistant, .text = "ok" }, .{ .kind = .note, .text = "n" } },
            .messages = &.{ .{ .text = "a" }, .{ .text = "b" } },
        });
        const root = try json(a, req.body);
        try t.expectEqual(10, root.count());
        try t.expectEqualStrings(model, root.get("model").?.string);
        try t.expect(root.get("stream").?.bool);
        try t.expectEqual(16384, root.get("max_tokens").?.integer);
        try expectJson(a, "{\"type\":\"adaptive\",\"display\":\"summarized\"}", root.get("thinking").?);
        try t.expectEqualStrings(effort, root.get("output_config").?.object.get("effort").?.string);
        try expectJson(a, "{\"type\":\"auto\"}", root.get("tool_choice").?);
        try expectJson(a, "{\"type\":\"ephemeral\"}", root.get("cache_control").?);
        try expectJson(a,
            \\[{"type":"text","text":"sys","cache_control":{"type":"ephemeral"}}]
        , root.get("system").?);
        try expectJson(a,
            \\[{"role":"user","content":[{"type":"text","text":"go"}]},{"role":"assistant","content":[{"type":"text","text":"ok"},{"type":"text","text":"[context note]\nn"}]},{"role":"user","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}]
        , root.get("messages").?);
        const tools = root.get("tools").?.array.items;
        try t.expectEqual(1, tools.len);
        try t.expectEqualStrings("bash", tools[0].object.get("name").?.string);
        try t.expectEqualStrings(c.bash_description, tools[0].object.get("description").?.string);
        try expectJson(a, try std.json.Stringify.valueAlloc(a, c.ArgSchema, .{}), tools[0].object.get("input_schema").?);
        try t.expectEqual(2, std.mem.count(u8, req.body, "cache_control"));
    }
    try t.expectError(error.BackgroundReplayUnsupported, msg.encode(a, endpoint, .{ .model = model, .history = &.{.{ .kind = .background_result }} }));
}

test "Messages send images after their text and keep the one request cache marker" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const png = "\x89PNG\r\n\x1a\nfixture";
    const jpeg = "\xff\xd8\xff";
    const images = [_]m.Image{ try .init(a, png), try .init(a, jpeg) };
    const same = [_]m.Image{ images[0], images[0] };
    // A bare item belongs to Responses, so Messages rebuilds this call from the row.
    const foreign = m.BlobHash.of("{}").hex();
    const blobs = [_]m.context.ResolvedBlob{ .{ .hash = .of(png), .bytes = png }, .{ .hash = .of(jpeg), .bytes = jpeg }, .{ .hash = .of("{}"), .bytes = "{}" } };
    const png_block =
        \\{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgpmaXh0dXJl"}}
    ;
    const two = "{\"type\":\"text\",\"text\":\"look\"}," ++ png_block ++
        ",{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"/9j/\"}}";
    const twice = "{\"type\":\"text\",\"text\":\"again\"}," ++ png_block ++ "," ++ png_block;
    const marker = "],\"cache_control\":{\"type\":\"ephemeral\"}}";

    const first = try msg.encode(a, endpoint, .{ .model = model, .blobs = &blobs, .messages = &.{.{ .text = "look", .images = &images }} });
    try t.expect(std.mem.endsWith(u8, first.body, "\"messages\":[{\"role\":\"user\",\"content\":[" ++ two ++ "]}" ++ marker));
    const later = try msg.encode(a, endpoint, .{
        .model = model,
        .blobs = &blobs,
        .history = &.{
            .{ .kind = .user, .text = "look", .images = &images },
            .{ .kind = .assistant, .tool_calls = &.{.{ .call_id = "a", .args = .{ .command = "pwd" } }}, .opaque_ref = &foreign },
            .{ .kind = .tool_output, .call_id = "a", .output = "/" },
        },
        .messages = &.{.{ .text = "again", .images = &same }},
    });
    try t.expect(std.mem.endsWith(u8, later.body, "\"messages\":[{\"role\":\"user\",\"content\":[" ++ two ++
        \\]},{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"bash","input":{"command":"pwd","timeout_s":120}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"/"},
    ++ twice ++ "]}" ++ marker));
    try t.expectEqual(1, std.mem.count(u8, later.body, "cache_control"));
    try t.expectError(error.ImageUnavailable, msg.encode(a, endpoint, .{ .model = model, .messages = &.{.{ .text = "look", .images = &images }} }));
}

test "Messages leave out an empty text beside images and keep the host notice" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const png = "\x89PNG\r\n\x1a\none";
    const blobs = [_]m.context.ResolvedBlob{.{ .hash = .of(png), .bytes = png }};
    const req = try msg.encode(a, endpoint, .{ .model = model, .blobs = &blobs, .history = &.{.{ .kind = .user, .text = "", .images = &.{try .init(a, png)}, .environment_notice = true }} });
    const notice = try std.json.Stringify.valueAlloc(a, "Host: " ++ m.feedback.environment_notice, .{});
    try t.expect(std.mem.find(u8, req.body, try a.print("\"messages\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":{s}}}," ++
        \\{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"iVBORw0KGgpvbmU="}}}}]}}]
    , .{notice})) != null);
}

test "Messages omit output_config for the API default effort" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const req = try msg.encode(a, endpoint, .{ .model = model, .messages = &.{.{ .text = "go" }} });
    try t.expect(!(try json(a, req.body)).contains("output_config"));
}

test "Messages reject none effort locally" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    try t.expectError(error.MessagesUnsupportedEffortNone, msg.encode(ar.allocator(), endpoint, .{ .model = model, .effort = "none" }));
}

test "Messages reject minimal effort locally" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    try t.expectError(error.MessagesUnsupportedEffortMinimal, msg.encode(ar.allocator(), endpoint, .{ .model = model, .effort = "minimal" }));
}

const Fixture = struct {
    reader: std.Io.Reader,
    frames: sse.Frames = .{},

    fn init(a: A, comptime name: Text) !Fixture {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/m3/messages/" ++ name ++ ".sse", a, .limited(65536));
        return .{ .reader = .fixed(bytes) };
    }

    fn next(f: *Fixture, s: *msg.Stream) !c.Update {
        return s.feed(try f.frames.next(s.arena, &f.reader));
    }
};

fn calls(a: A) !c.Complete {
    var s = try request(a);
    var fixture = try Fixture.init(a, "calls");
    var previews: usize = 0;
    while (true) {
        const update = try fixture.next(&s);
        switch (update) {
            .completed => |v| {
                try t.expectEqual(2, previews);
                try t.expect(s.finished);
                return v;
            },
            .notice => |n| {
                try t.expectEqualStrings(if (previews == 0) "pwd" else "ls", n.ready.args.command);
                previews += 1;
            },
            .none, .ignored, .content => {},
            .failed => return error.UnexpectedFailure,
        }
        try t.expect(!s.finished);
    }
}

test "Messages M3: signed resume preserves ordered blocks, original inputs, results and steering" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try calls(a);
    try t.expectEqualStrings(model, v.served_model.name().?);
    try t.expectEqualStrings("", v.model.assistant_text);
    try t.expectEqualStrings("", v.model.reasoning_summary);
    try t.expectEqual(2, v.model.tool_calls.len);
    try t.expectEqual(1, v.blobs.len);
    try t.expect(v.model.opaque_blobs[0].eql(m.BlobHash.of(v.blobs[0].bytes)));
    const ref = v.blobs[0].hash.hex();
    const first = "toolu_01UcHow86i6dYpgz3AZZvtWT";
    const second = "toolu_01PKQiNejLUoFLmBDVBFpmVt";
    var rows = [_]m.context.Row{
        .{ .kind = .user, .text = "go" },
        .{ .kind = .assistant, .tool_calls = v.model.tool_calls, .opaque_ref = &ref },
        .{ .kind = .tool_output, .call_id = first, .output = "one\n[meter]" },
        .{ .kind = .tool_output, .call_id = second, .output = "two" },
    };
    var input: c.Input = .{ .model = model, .instructions = "sys", .blobs = v.blobs, .history = &rows, .messages = &.{.{ .text = "steer" }} };
    const replay = try msg.encode(a, endpoint, input);
    const messages = (try json(a, replay.body)).get("messages").?.array.items;
    try t.expectEqual(3, messages.len);
    const content = messages[1].object.get("content").?;
    const blocks = content.array.items;
    try t.expectEqual(4, blocks.len);
    try expectJson(a, try std.json.Stringify.valueAlloc(a, content, .{}), (try json(a, v.blobs[0].bytes)).get("item").?.object.get("content").?);
    try expectJson(a,
        \\{"type":"tool_use","id":"toolu_01UcHow86i6dYpgz3AZZvtWT","name":"bash","input":{"command":"pwd"},"caller":{"type":"direct"}}
    , blocks[0]);
    try t.expectEqualStrings("thinking", blocks[1].object.get("type").?.string);
    try t.expectEqualStrings("", blocks[1].object.get("thinking").?.string);
    try t.expectEqualStrings("e1451d3cf6c522aac1020910898e10ae58fdd81d25d5cedf399f70c51438e010", &m.BlobHash.of(blocks[1].object.get("signature").?.string).hex());
    try t.expectEqualStrings("redacted_thinking", blocks[2].object.get("type").?.string);
    try t.expectEqualStrings("a5fcad0dab0d01897ed4a37854e87cd2c8a8dda62f9f9244faaa5292f78d1d25", &m.BlobHash.of(blocks[2].object.get("data").?.string).hex());
    try t.expectEqualStrings(second, blocks[3].object.get("id").?.string);
    try expectJson(a,
        \\{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01UcHow86i6dYpgz3AZZvtWT","content":"one\n[meter]"},{"type":"tool_result","tool_use_id":"toolu_01PKQiNejLUoFLmBDVBFpmVt","content":"two"},{"type":"text","text":"steer"}]}
    , messages[2]);
    var f = try Fixture.init(a, "answer");
    var stream = replay.stream;
    var text: std.ArrayList(u8) = .empty;
    const answer = while (true) {
        switch (try f.next(&stream)) {
            .completed => |complete| break complete,
            .notice => |n| try text.appendSlice(a, n.text),
            .none, .ignored, .content => {},
            .failed => return error.UnexpectedFailure,
        }
    };
    try t.expectEqualStrings("OK", text.items);
    try t.expectEqualStrings("OK", answer.model.assistant_text);
    try t.expectEqual(89, charge(answer.usage.?).cost_microusd.?);
    const answer_ref = answer.blobs[0].hash.hex();
    const next = rows ++ [_]m.context.Row{ .{ .kind = .user, .text = "steer" }, .{ .kind = .assistant, .text = "OK", .opaque_ref = &answer_ref } };
    const resumed = try msg.encode(a, endpoint, .{ .model = model, .instructions = "sys", .history = &next, .blobs = &.{ v.blobs[0], answer.blobs[0] }, .messages = &.{.{ .text = "again" }} });
    const prefix = (try json(a, resumed.body)).get("messages").?.array.items;
    for (messages, prefix[0..messages.len]) |old, new| try expectJson(a, try std.json.Stringify.valueAlloc(a, old, .{}), new);

    // Switching producers omits the private item, not the public calls.
    input.model = "claude-sonnet-5-5";
    const switched = try msg.encode(a, endpoint, input);
    try t.expect(std.mem.find(u8, switched.body, "thinking\":\"\"") == null);
    try t.expect(std.mem.find(u8, switched.body, "signature") == null);
    try t.expect(std.mem.find(u8, switched.body, "redacted_thinking") == null);
    try t.expectEqual(2, std.mem.count(u8, switched.body, "\"tool_use\""));
    input.model = model;
    input.blobs = &.{};
    try t.expectError(error.PrivateHistoryMismatch, msg.encode(a, endpoint, input));
}

test "Messages M3: usage is provisional before message_stop, block stops only preview" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    var f = try Fixture.init(a, "calls");
    _ = try f.next(&s);
    try t.expect(!s.seen and !s.finished);
    try t.expectEqual(41, charge((try s.latest_usage).?).cost_microusd.?);
    while ((try f.next(&s)) != .notice) {}
    try t.expect(s.seen and !s.finished);
    try t.expect(s.partial().status == .incomplete and s.partial().opaque_blobs.len == 0);
    try t.expectEqual(41, charge((try s.latest_usage).?).cost_microusd.?);
}

test "Messages M3: HTTP overload then success, stream overload after text cannot retry" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var err = try Fixture.init(a, "overload");
    const frame = try err.frames.next(a, &err.reader);
    var b = seg.Budget.init(.sse);
    try b.issue(.{});
    const code = msg.httpError(a, frame.data);
    try t.expectEqual(c.FailureCode.overloaded, code);
    try t.expect(b.failed(.{}, .{ .kind = .http, .status = 529, .code = code }, false, 0) == .retry);
    try b.issue(.{});
    var s = try request(a);
    var f = try Fixture.init(a, "answer");
    while ((try f.next(&s)) != .completed) {}
    try t.expectEqual(2, b.used);
    var late = try request(a);
    for ([_]Text{ start, text_start, text_delta }) |data| _ = try feed(&late, data);
    const fault = (try late.feed(frame)).failed;
    try t.expect(!fault.incomplete and late.finished and late.seen);
    try t.expectEqual(529, fault.status);
    try t.expect(b.failed(.{}, .{ .kind = .remote, .partial = late.seen, .code = fault.code, .status = fault.status }, false, 0) == .incomplete);
    try t.expectEqualStrings("界", late.partial().assistant_text);
    try t.expectEqual(0, late.partial().opaque_blobs.len);
    inline for (.{ "rate_limit_error", "api_error", "timeout_error", "overloaded_error", "bad_request_error" }, .{ 429, 500, 504, 529, 0 }) |kind, status| {
        var early = try request(a);
        const update = try feed(&early, "{\"type\":\"error\",\"error\":{\"type\":\"" ++ kind ++ "\",\"message\":\"secret\"}}");
        try t.expectEqual(status, update.failed.status);
        try t.expect(!early.seen);
    }
}

test "Messages usage merges before each charge, never decreases and preserves unknowns" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":null},"usage":{"input_tokens":0,"cache_read_input_tokens":1,"output_tokens":4}}
    );
    try t.expectEqual(65, charge((try s.latest_usage).?).cost_microusd.?);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":3,"cache_creation_input_tokens":0,"output_tokens":7}}
    );
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{},"usage":{"output_tokens":2}}
    );
    const v = (try feed(&s, stop)).completed;
    try t.expectEqual(10, v.model.usage.context);
    try t.expectEqual(3, v.model.usage.cached);
    try t.expectEqual(7, v.model.usage.output);
    try t.expectEqual(2, v.usage.?.writes.?);
    try t.expectEqual(89, charge(v.usage.?).cost_microusd.?);
    var missing = try request(a);
    _ = try feed(&missing,
        \\{"type":"message_start","message":{"usage":{"input_tokens":3,"output_tokens":2}}}
    );
    const report = (try missing.latest_usage).?;
    try t.expect(report.writes == null and report.reads == null and charge(report).cost_microusd == null);
    _ = try feed(&missing,
        \\{"type":"message_delta","delta":{"stop_reason":"stop_sequence"},"usage":{"cache_creation_input_tokens":0}}
    );
    try t.expect(charge((try feed(&missing, stop)).completed.usage.?).cost_estimated);
}

test "Messages keep a complete answer with invalid usage but not its cost" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    inline for (.{
        \\{"input_tokens":18446744073709551615}
        ,
        \\{"output_tokens":18446744073709551615}
        ,
        \\{"cache_creation_input_tokens":-1}
        ,
        \\{"cache_read_input_tokens":"1"}
        ,
        \\{"cache_creation":{"ephemeral_1h_input_tokens":null}}
    }) |usage| {
        var s = try request(a);
        _ = try feed(&s, start);
        _ = try feed(&s, "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":" ++ usage ++ "}");
        try t.expectEqual(null, (try feed(&s, stop)).completed.usage);
    }
}

test "Messages accept a complete answer without usage and leave it unknown" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{
        \\{"type":"message_start","message":{}}
        ,
        \\{"type":"message_start","message":{"usage":{"input_tokens":1}}}
    }) |opening| {
        var s = try request(a);
        for ([_]Text{ opening, text_start, text_delta, block_stop }) |data| _ = try feed(&s, data);
        const done = (try finish(&s, "end_turn")).completed;
        try t.expectEqualStrings("界", done.model.assistant_text);
        try t.expectEqual(1, done.blobs.len);
        try t.expectEqual(null, done.usage);
    }
}

test "Messages stop reasons gate success and distinguish refusal even without content" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "max_tokens", "model_context_window_exceeded", "pause_turn", "refusal", "end_turn", "stop_sequence" }, 0..) |reason, i| {
        var s = try request(a);
        for ([_]Text{ start, text_start, text_delta, block_stop }) |data| _ = try feed(&s, data);
        const update = try finish(&s, reason);
        if (i >= 4) try t.expectEqualStrings("界", update.completed.model.assistant_text) else {
            try t.expect(update.failed.incomplete);
            try t.expectEqual(i == 3, update.failed.code == .refusal);
            try t.expectEqualStrings(if (i == 3) "" else "界", s.partial().assistant_text);
        }
        try t.expectError(error.InvalidFinish, feed(&s, stop));
    }
    var empty = try request(a);
    _ = try feed(&empty, start);
    try t.expect((try finish(&empty, "refusal")).failed.code == .refusal);
    for ([_]Text{ "unknown", "tool_use" }) |reason| {
        var s = try request(a);
        _ = try feed(&s, start);
        try t.expectError(error.InvalidFinish, finish(&s, reason));
    }
    for ([_]Text{ "end_turn", "stop_sequence", "refusal" }, 0..) |reason, i| {
        var s = try request(a);
        var f = try Fixture.init(a, "calls");
        while ((try f.next(&s)) != .notice) {}
        if (i == 2) {
            try t.expect((try finish(&s, reason)).failed.code == .refusal);
            try t.expectEqual(0, s.partial().tool_calls.len);
        } else try t.expectError(error.InvalidFinish, finish(&s, reason));
    }
}

test "Messages reject malformed transitions, mismatched names and unsupported blocks" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    try t.expect(try feed(&s, "{\"type\":\"ping\"}") == .none);
    try t.expect(try feed(&s, "{\"type\":\"future\"}") == .ignored);
    try t.expect(!s.seen);
    try t.expectError(error.EventMismatch, s.feed(.{ .event = "ping", .data = start }));
    const thinking =
        \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    ;
    const tool =
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"x","name":"bash","input":{}}}
    ;
    for ([_][]const Text{
        &.{text_start},
        &.{ start, start },
        &.{ start, stop },
        &.{ start, text_delta },
        &.{ start, text_start, stop },
        &.{ start, text_start, text_start },
        &.{ start, text_start, block_stop, block_stop },
        &.{ start, thinking, block_stop },
        &.{ start, thinking, text_delta },
        &.{ start, "{\"type\":\"message_delta\",\"delta\":{}}", stop },
        &.{ start, "{\"type\":\"message_delta\",\"delta\":{}}", text_start },
        &.{ start, "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}" },
        &.{ start, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\"}}" },
        &.{ start, tool, text_delta },
    }) |events| {
        var bad = try request(a);
        for (events) |event| {
            const update = feed(&bad, event) catch break;
            try t.expect(update != .completed);
        } else return error.ExpectedProtocolFailure;
        try t.expect(bad.finished);
    }
    var hidden = try request(a);
    _ = try feed(&hidden, start);
    _ = try feed(&hidden, thinking);
    const delta = try feed(&hidden,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"private"}}
    );
    try t.expectEqualStrings("private", delta.notice.reasoning);
    try t.expect(hidden.seen);
    try t.expectEqualStrings("private", hidden.partial().reasoning_summary);
}

test "Messages summarize reasoning from block starts and deltas, and a refusal discards it" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "end_turn", "refusal" }) |reason| {
        var s = try request(a);
        _ = try feed(&s, start);
        const first = try feed(&s,
            \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"A","signature":""}}
        );
        try t.expectEqualStrings("A", first.notice.reasoning);
        const second = try feed(&s,
            \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"B"}}
        );
        try t.expectEqualStrings("B", second.notice.reasoning);
        try t.expect(try feed(&s,
            \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}
        ) == .none);
        _ = try feed(&s,
            \\{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}
        );
        _ = try feed(&s, block_stop);
        try t.expectEqualStrings("AB", s.partial().reasoning_summary);
        _ = try feed(&s, try a.print("{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":7}}}}", .{reason}));
        const last = try feed(&s, stop);
        if (std.mem.eql(u8, reason, "refusal")) {
            try t.expectEqual(c.FailureCode.refusal, last.failed.code);
            try t.expectEqualStrings("", s.partial().reasoning_summary);
            continue;
        }
        try t.expectEqualStrings("AB", last.completed.model.reasoning_summary);
        const block = (try json(a, last.completed.blobs[0].bytes)).get("item").?.object.get("content").?.array.items[0];
        try expectJson(a, "{\"type\":\"thinking\",\"thinking\":\"AB\",\"signature\":\"sig\"}", block);
    }
}

test "Messages answer a call with bad input and replay a block the API accepts" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { block: Text, delta: Text = "", why: Text, replay: Text = "{}" };
    for ([_]Case{
        .{ .block = "\"name\":\"bash\",\"input\":{}", .why = "\"command\" is missing" },
        .{ .block = "\"name\":\"bash\",\"input\":{}", .delta = "{bad", .why = "the arguments are not valid JSON (SyntaxError)" },
        .{ .block = "\"name\":\"bash\",\"input\":{}", .delta = "{\"command\":5.0}", .why = "\"command\" must be a string", .replay = "{\"command\":5.0}" },
        .{ .block = "\"name\":\"bash\",\"input\":\"pwd\"", .why = "the arguments must be a JSON object" },
        // The header is wrong, so the text after it does not count.
        .{ .block = "\"name\":\"bash\",\"input\":\"pwd\"", .delta = "{\"command\":\"ls\"}", .why = "the arguments must be a JSON object" },
        .{ .block = "\"name\":\"bash\"", .why = "the arguments must be a JSON object" },
        .{ .block = "\"name\":\"bash\",\"input\":{}", .delta = "{\"cmd\":" ++ @as([130]u8, @splat('[')) ++ @as([130]u8, @splat(']')) ++ "}", .why = "\"command\" is missing" },
        .{ .block = "\"input\":{\"command\":\"ls\"}", .why = "there is no tool \"\", only \"bash\"", .replay = "{\"command\":\"ls\"}" },
        .{ .block = "\"name\":null,\"input\":{}", .why = "there is no tool \"\", only \"bash\"" },
        .{ .block = "\"name\":\"\",\"input\":{}", .why = "there is no tool \"\", only \"bash\"" },
        .{ .block = "\"name\":\"ls\",\"input\":{\"path\":\"/\"}", .why = "there is no tool \"ls\", only \"bash\"", .replay = "{\"path\":\"/\"}" },
    }) |case| {
        for ([_]bool{ false, true }) |truncated| {
            var s = try request(a);
            _ = try feed(&s, start);
            _ = try feed(&s, try a.print("{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"x\",{s}}}}}", .{case.block}));
            if (case.delta.len != 0) _ = try feed(&s, try a.print("{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}", .{std.json.fmt(case.delta, .{})}));
            const ready = (try feed(&s, block_stop)).notice.ready;
            try t.expect(std.mem.startsWith(u8, ready.invalid.?, try a.print("InvalidToolCall: {s}. No command ran.", .{case.why})));
            // An output limit that cut the input is still an incomplete response.
            if (truncated) {
                try t.expect((try finish(&s, "max_tokens")).failed.incomplete);
                continue;
            }
            const done = (try finish(&s, "tool_use")).completed;
            const ref = done.blobs[0].hash.hex();
            const body = (try msg.encode(a, endpoint, .{ .model = model, .instructions = "sys", .blobs = done.blobs, .history = &.{
                .{ .kind = .user, .text = "go" },
                .{ .kind = .assistant, .text = "", .tool_calls = done.model.tool_calls, .opaque_ref = &ref },
                .{ .kind = .tool_output, .call_id = "x", .output = ready.invalid.? },
            } })).body;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .parse_numbers = false });
            const block = parsed.object.get("messages").?.array.items[1].object.get("content").?.array.items[0].object;
            try t.expectEqualStrings("bash", block.get("name").?.string);
            try expectJson(a, case.replay, block.get("input").?);
        }
    }
    // A field of the wrong type breaks the protocol. No result can repair that.
    for ([_][2]Text{ .{ "5", "\"\"" }, .{ "\"bash\"", "5" } }) |pair| {
        var s = try request(a);
        _ = try feed(&s, start);
        _ = try feed(&s, try a.print("{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"x\",\"name\":{s},\"input\":{{}}}}}}", .{pair[0]}));
        const delta = feed(&s, try a.print("{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}", .{pair[1]}));
        try t.expectError(error.UnexpectedToken, if (delta) |_| feed(&s, block_stop) else |err| err);
    }
}

test "Messages M3: API and endpoint switches keep calls but never transmit foreign private blocks" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const v = try calls(a);
    const ref = v.blobs[0].hash.hex();
    const responses = @import("codec.zig");
    const chat = @import("chat.zig");
    const producer = try c.Producer.init(a, "responses", endpoint, model);
    var rows = [_]m.context.Row{
        .{ .kind = .user, .text = "go" },
        .{ .kind = .assistant, .text = "", .tool_calls = v.model.tool_calls, .opaque_ref = &ref },
        .{ .kind = .tool_output, .call_id = v.model.tool_calls[0].call_id, .output = "first" },
        .{ .kind = .tool_output, .call_id = v.model.tool_calls[1].call_id, .output = "second" },
    };
    var input: c.Input = .{ .producer = producer, .model = model, .instructions = "sys", .history = &rows, .blobs = v.blobs };
    for ([_]Text{
        try responses.encode(a, .sse, input, null),
        (try chat.encode(a, .kimi, endpoint, input)).body,
        (try msg.encode(a, "https://other/messages", input)).body,
    }) |body| {
        try t.expect(std.mem.find(u8, body, "signature") == null);
        try t.expect(std.mem.find(u8, body, "redacted_thinking") == null);
        try t.expect(std.mem.find(u8, body, v.model.tool_calls[0].call_id) != null);
    }
    input.instructions = "updated system prompt";
    const resumed = try msg.encode(a, endpoint, input);
    try t.expect(std.mem.find(u8, resumed.body, "signature") == null);
    input.instructions = "sys";
    rows[2].call_id = rows[3].call_id;
    try t.expectError(error.UnmatchedOutput, msg.encode(a, endpoint, input));
    rows[2].call_id = v.model.tool_calls[0].call_id;
    const other = try c.Producer.init(a, "chat_completions", endpoint, model);
    for ([_]c.Producer{ producer, other }) |p| {
        const blob = try p.bind(a, .{ .reasoning_content = "hidden" });
        const key = blob.hash.hex();
        rows[1].opaque_ref = &key;
        input.blobs = &.{blob};
        const req = try msg.encode(a, endpoint, input);
        try t.expect(std.mem.find(u8, req.body, "hidden") == null);
        try t.expectEqual(2, std.mem.count(u8, req.body, "\"tool_use\""));
    }
}

test "Messages reject conflicting cache write totals and ignore placeholder zeros" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"cache_creation_input_tokens":3,"cache_creation":{"ephemeral_5m_input_tokens":2,"ephemeral_1h_input_tokens":0}}}
    );
    try t.expectEqual(null, (try feed(&s, stop)).completed.usage);
}

test "Messages reject duplicate IDs, too many blocks and usage after an oversized frame" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    _ = try feed(&s, start);
    inline for (.{ "0", "1" }, 0..) |i, n| {
        _ = try feed(&s, "{\"type\":\"content_block_start\",\"index\":" ++ i ++ ",\"content_block\":{\"type\":\"tool_use\",\"id\":\"id\",\"name\":\"bash\",\"input\":{\"command\":\"pwd\"}}}");
        const close = "{\"type\":\"content_block_stop\",\"index\":" ++ i ++ "}";
        if (n == 0) try t.expect((try feed(&s, close)).notice == .ready) else try t.expectError(error.DuplicateCall, feed(&s, close));
    }
    var blocks = try request(a);
    _ = try feed(&blocks, start);
    try blocks.content.resize(a, c.item_limit);
    try t.expectError(error.StreamLimit, feed(&blocks,
        \\{"type":"content_block_start","index":1024,"content_block":{"type":"text","text":""}}
    ));
    var large = try request(a);
    try t.expectError(error.StreamLimit, feed(&large, try a.alloc(u8, 1024 * 1024 + 1)));
    try t.expectError(error.InvalidFinish, feed(&large, start));
}

test "Messages bound retained block metadata before re-encoding" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    const left: [256]u8 = @splat('[');
    const right: [256]u8 = @splat(']');
    try t.expectError(error.StreamLimit, feed(&s, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\",\"extra\":" ++ left ++ "0" ++ right ++ "}}"));
}

test "Messages M3: replay joined thinking bytes with the recorded signature" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = (try msg.encode(a, endpoint, .{
        .model = model,
        .instructions = "sys",
        .messages = &.{.{ .text = "go" }},
    })).stream;
    var f = try Fixture.init(a, "thinking");
    var summary: std.ArrayList(u8) = .empty;
    const turn = while (true) {
        switch (try f.next(&s)) {
            .completed => |v| break v,
            .notice => |n| switch (n) {
                .reasoning => |text| try summary.appendSlice(a, text),
                else => try t.expectEqualStrings("OK", n.text),
            },
            .none, .ignored, .content => {},
            .failed => return error.UnexpectedFailure,
        }
    };
    try t.expectEqualStrings("OK", turn.model.assistant_text);
    try t.expectEqualStrings(summary.items, turn.model.reasoning_summary);
    const ref = turn.blobs[0].hash.hex();
    const req = try msg.encode(a, endpoint, .{
        .model = model,
        .instructions = "sys",
        .history = &.{ .{ .kind = .user, .text = "go" }, .{ .kind = .assistant, .text = "OK", .opaque_ref = &ref } },
        .blobs = turn.blobs,
        .messages = &.{.{ .text = "again" }},
    });
    const assistant = (try json(a, req.body)).get("messages").?.array.items[1].object;
    const block = assistant.get("content").?.array.items[0].object;
    try t.expectEqualStrings("thinking", block.get("type").?.string);
    try t.expectEqualStrings("5e5e1b781d495f9e8e99d09c89ac6cef10603e50e5f8cffc55bac7985c037f0f", &m.BlobHash.of(block.get("thinking").?.string).hex());
    try t.expectEqualStrings(summary.items, block.get("thinking").?.string);
    try t.expectEqualStrings("dbf11c3eea54a1d58de342e14d5e1c4ea85b3388566d0862e9ce001453922ca5", &m.BlobHash.of(block.get("signature").?.string).hex());
}

/// Answer a request with one signed block, then the text or a call with an unusual number.
fn signed(s: *msg.Stream, signature: Text, call: ?Text) !c.Complete {
    const a = s.arena;
    _ = try feed(s, start);
    _ = try feed(s, try a.print("{{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"{s}\"}}}}", .{signature}));
    _ = try feed(s, block_stop);
    _ = try feed(s, if (call) |id|
        try a.print("{{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"bash\",\"input\":{{\"command\":\"pwd\",\"timeout_s\":1.0}}}}}}", .{id})
    else
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":"ok"}}
    );
    _ = try feed(s, "{\"type\":\"content_block_stop\",\"index\":1}");
    return (try finish(s, if (call != null) "tool_use" else "end_turn")).completed;
}

test "Messages send a signed block only while everything before it is unchanged" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const png = "\x89PNG\r\n\x1a\none";
    const other = "\x89PNG\r\n\x1a\ntwo";
    const original = "\"input\":{\"command\":\"pwd\",\"timeout_s\":1.0}";
    for (
        [_]enum { nothing, system, text, image, result, call, reference }{ .nothing, .system, .text, .image, .result, .call, .reference },
        [_]bool{ true, false, false, false, true, false, false }, // the first signature survives
        [_]bool{ true, true, true, true, true, false, false }, // the call keeps its spelling
    ) |change, first, spelling| {
        errdefer std.debug.print("change: {t}\n", .{change});
        var rows: std.ArrayList(m.context.Row) = .empty;
        var blobs: std.ArrayList(m.context.ResolvedBlob) = .empty;
        for ([_]Text{ png, other }) |bytes| try blobs.append(a, .{ .hash = .of(bytes), .bytes = bytes });
        var input: c.Input = .{ .model = model, .instructions = "sys" };

        try rows.append(a, .{ .kind = .user, .text = "look", .images = &.{try .init(a, png)} });
        input.history = rows.items;
        input.blobs = blobs.items;
        var req = try msg.encode(a, endpoint, input);
        const one = try signed(&req.stream, "sig-one", "x");
        try blobs.append(a, one.blobs[0]);
        try rows.append(a, .{ .kind = .assistant, .tool_calls = one.model.tool_calls, .opaque_ref = try a.dupe(u8, &one.blobs[0].hash.hex()) });
        try rows.append(a, .{ .kind = .tool_output, .call_id = "x", .output = "/a" });
        input.history = rows.items;
        input.blobs = blobs.items;
        req = try msg.encode(a, endpoint, input);
        const two = try signed(&req.stream, "sig-two", null);
        try blobs.append(a, two.blobs[0]);
        try rows.append(a, .{ .kind = .assistant, .text = "ok", .opaque_ref = try a.dupe(u8, &two.blobs[0].hash.hex()) });

        switch (change) {
            .nothing => {},
            .system => input.instructions = "new sys",
            .text => rows.items[0].text = "looked",
            .image => rows.items[0].images = &.{try .init(a, other)},
            .result => rows.items[2].output = "/b",
            .call => {
                const edited = try a.dupe(m.Call, one.model.tool_calls);
                edited[0].args.command = "date";
                rows.items[1].tool_calls = edited;
            },
            .reference => rows.items[1].opaque_ref = null,
        }
        try rows.append(a, .{ .kind = .user, .text = "more" });
        input.history = rows.items;
        input.blobs = blobs.items;
        req = try msg.encode(a, endpoint, input);
        const three = try signed(&req.stream, "sig-new", null);
        try blobs.append(a, three.blobs[0]);
        try rows.append(a, .{ .kind = .assistant, .text = "ok", .opaque_ref = try a.dupe(u8, &three.blobs[0].hash.hex()) });
        input.history = rows.items;
        input.blobs = blobs.items;
        input.messages = &.{.{ .text = "again" }};
        const body = (try msg.encode(a, endpoint, input)).body;
        try t.expectEqual(first, std.mem.find(u8, body, "sig-one") != null);
        try t.expectEqual(change == .nothing, std.mem.find(u8, body, "sig-two") != null);
        try t.expect(std.mem.find(u8, body, "sig-new") != null);
        try t.expectEqual(spelling, std.mem.find(u8, body, original) != null);
        try t.expectEqual(1, std.mem.count(u8, body, "\"tool_use\""));
        try t.expectEqual(2, std.mem.count(u8, body, "\"text\":\"ok\""));
    }
}

test "Messages omit a signed block when an earlier one is gone but the text is the same" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    const one = try signed(&s, "sig-one", null);
    const first = one.blobs[0].hash.hex();
    var rows = [_]m.context.Row{
        .{ .kind = .user, .text = "go" },
        .{ .kind = .assistant, .text = "ok", .opaque_ref = &first },
        .{ .kind = .user, .text = "more" },
        .{ .kind = .assistant, .text = "ok" },
    };
    var input: c.Input = .{ .model = model, .instructions = "sys", .history = rows[0..3], .blobs = one.blobs };
    var req = try msg.encode(a, endpoint, input);
    const two = try signed(&req.stream, "sig-two", null);
    const second = two.blobs[0].hash.hex();
    rows[3].opaque_ref = &second;
    input.history = &rows;
    input.blobs = &.{ one.blobs[0], two.blobs[0] };
    for ([_]?Text{ &first, null }) |ref| {
        rows[1].opaque_ref = ref;
        const body = (try msg.encode(a, endpoint, input)).body;
        try t.expectEqual(ref != null, std.mem.find(u8, body, "sig-two") != null);
    }
}

test "Messages replay an alpha.7 blob without its unverifiable signatures" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/m3/messages/alpha7-blob.json", a, .limited(65536));
    const hash: m.BlobHash = .of(bytes);
    const ref = hash.hex();
    const made = (try calls(a)).model.tool_calls;
    const req = try msg.encode(a, endpoint, .{
        .model = model,
        .instructions = "sys",
        .blobs = &.{.{ .hash = hash, .bytes = bytes }},
        .history = &.{
            .{ .kind = .user, .text = "go" },
            .{ .kind = .assistant, .tool_calls = made, .opaque_ref = &ref },
            .{ .kind = .tool_output, .call_id = made[0].call_id, .output = "one" },
            .{ .kind = .tool_output, .call_id = made[1].call_id, .output = "two" },
        },
    });
    const content = (try json(a, bytes)).get("item").?.object.get("content").?.array.items;
    try t.expectEqual(4, content.len);
    const kept = try std.json.Stringify.valueAlloc(a, [_]std.json.Value{ content[0], content[3] }, .{});
    try expectJson(a, kept, (try json(a, req.body)).get("messages").?.array.items[1].object.get("content").?);
}

test "Messages check every reference of a row, then replay several publicly" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    const one = (try signed(&s, "sig-one", null)).blobs[0];
    s = try request(a);
    const two = (try signed(&s, "sig-two", null)).blobs[0];
    const refs = [_]Text{ &one.hash.hex(), &two.hash.hex() };
    for ([_]Text{ "ok", "edited" }) |text| {
        var input: c.Input = .{
            .model = model,
            .instructions = "sys",
            .blobs = &.{ one, two },
            .history = &.{ .{ .kind = .user, .text = "go" }, .{ .kind = .assistant, .text = text, .opaque_refs = &refs } },
        };
        const root = try json(a, (try msg.encode(a, endpoint, input)).body);
        try expectJson(a, try a.print("[{{\"type\":\"text\",\"text\":\"{s}\"}}]", .{text}), root.get("messages").?.array.items[1].object.get("content").?);
        input.blobs = &.{one};
        try t.expectError(error.PrivateHistoryMismatch, msg.encode(a, endpoint, input));
    }
    // One reference to an edited answer sends the new text, not the stored one.
    const edited = try msg.encode(a, endpoint, .{
        .model = model,
        .instructions = "sys",
        .blobs = &.{one},
        .history = &.{ .{ .kind = .user, .text = "go" }, .{ .kind = .assistant, .text = "edited", .opaque_ref = refs[0] } },
    });
    try expectJson(a,
        \\[{"type":"text","text":"edited"}]
    , (try json(a, edited.body)).get("messages").?.array.items[1].object.get("content").?);
}

test "Messages replay calls that never had private data" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const req = try msg.encode(a, endpoint, .{ .model = model, .history = &.{
        .{ .kind = .user, .text = "go" },
        .{ .kind = .assistant, .text = "on it", .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "pwd" } }} },
        .{ .kind = .tool_output, .call_id = "x", .output = "/" },
    } });
    try expectJson(a,
        \\[{"type":"text","text":"on it"},{"type":"tool_use","id":"x","name":"bash","input":{"command":"pwd","timeout_s":120}}]
    , (try json(a, req.body)).get("messages").?.array.items[1].object.get("content").?);
}

test "Messages reject message_delta inside an open block" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s, text_start);
    try t.expectError(error.InvalidFinish, feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"}}
    ));
}

test "Messages reject conflicting stop reasons across deltas" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"refusal"}}
    );
    try t.expectError(error.InvalidFinish, feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"}}
    ));
}

test "Messages reject empty redacted thinking data" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    try t.expectError(error.InvalidBlock, feed(&s,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":""}}
    ));
}

test "Messages preserve start-frame tool numbers through blob storage and replay" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try request(a);
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"x","name":"bash","input":{"command":"pwd","timeout_s":1.0}}}
    );
    _ = try feed(&s, block_stop);
    const turn = (try finish(&s, "tool_use")).completed;
    const input = "\"input\":{\"command\":\"pwd\",\"timeout_s\":1.0}";
    try t.expect(std.mem.find(u8, turn.blobs[0].bytes, input) != null);
    const ref = turn.blobs[0].hash.hex();
    const replay = try msg.encode(a, endpoint, .{
        .model = model,
        .instructions = "sys",
        .blobs = turn.blobs,
        .history = &.{
            .{ .kind = .user, .text = "go" },
            .{ .kind = .assistant, .tool_calls = turn.model.tool_calls, .opaque_ref = &ref },
            .{ .kind = .tool_output, .call_id = "x", .output = "ok" },
        },
    });
    try t.expect(std.mem.find(u8, replay.body, input) != null);
}

test "Messages ignore usage on error events" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"error","error":{"type":"overloaded_error"},"usage":{"output_tokens":99}}
    );
    try t.expectEqual(1, (try s.latest_usage).?.output_tokens);
}

test "Messages ignore non-API total_tokens" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"total_tokens":23}}
    );
    try t.expect((try feed(&s, stop)) == .completed);
}

test "Messages count cache writes from the breakdown alone and never add the total twice" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s,
        \\{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":3,"cache_creation":{"ephemeral_5m_input_tokens":2,"ephemeral_1h_input_tokens":1},"output_tokens":1}}}
    );
    try t.expectEqual(@as(?u64, 3), (try s.latest_usage).?.writes);
    try t.expectEqual(46, charge((try s.latest_usage).?).cost_microusd.?);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{},"usage":{"cache_creation_input_tokens":null,"cache_creation":{"ephemeral_1h_input_tokens":4}}}
    );
    try t.expectEqual(@as(?u64, 4), (try s.latest_usage).?.writes);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"cache_creation_input_tokens":4,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":4}}}
    );
    const report = (try feed(&s, stop)).completed.usage.?;
    try t.expectEqual(12, report.input_tokens);
    try t.expectEqual(51, charge(report).cost_microusd.?);
}

test "Messages reject overflow in a cache breakdown without a total" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var s = try request(ar.allocator());
    _ = try feed(&s, start);
    _ = try feed(&s,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"cache_creation":{"ephemeral_5m_input_tokens":18446744073709551615,"ephemeral_1h_input_tokens":1}}}
    );
    try t.expectEqual(null, (try feed(&s, stop)).completed.usage);
}

test "Messages probe accepts a validated one-token stop, not other incomplete replies" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "max_tokens", "end_turn", "refusal", "pause_turn", "model_context_window_exceeded" }, 0..) |reason, i| {
        var req = try msg.encode(a, endpoint, .{ .model = model, .effort = "low", .probe = true, .max_tokens = 64_000, .messages = &.{.{ .text = "Reply OK." }} });
        const root = try json(a, req.body);
        try t.expectEqual(1, root.get("max_tokens").?.integer);
        try t.expect(!root.contains("tools") and !root.contains("tool_choice"));
        _ = try feed(&req.stream, start);
        const result = try finish(&req.stream, reason);
        if (i < 2) {
            try t.expectEqual(1, result.completed.usage.?.output_tokens);
            try t.expectEqual(0, result.completed.blobs.len);
        } else try t.expect(result.failed.incomplete);
    }
}

test "Messages invalid usage stays null until terminal completion and overrides SSE error frames" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const bad_start =
        \\{"type":"message_start","message":{"usage":{"input_tokens":-1,"output_tokens":1}}}
    ;

    var errored = try request(a);
    _ = try feed(&errored, bad_start);
    try t.expect(!errored.finished);
    try t.expect(try errored.latest_usage == null);
    const err_update = (try feed(&errored,
        \\{"type":"error","error":{"type":"overloaded_error","message":"busy"}}
    )).failed;
    try t.expectEqual(.overloaded, err_update.code);
    try t.expectEqual(529, err_update.status);
    try t.expect(errored.finished);
    try t.expectError(error.InvalidUsage, errored.latest_usage);

    var refused = try request(a);
    _ = try feed(&refused, bad_start);
    try t.expect(!refused.finished);
    try t.expect(try refused.latest_usage == null);
    try t.expectEqual(.refusal, (try finish(&refused, "refusal")).failed.code);
    try t.expect(refused.finished);
    try t.expectError(error.InvalidUsage, refused.latest_usage);

    var ended = try request(a);
    _ = try feed(&ended, bad_start);
    try t.expectEqual(null, (try finish(&ended, "end_turn")).completed.usage);
    try t.expect(ended.finished);

    var recovered = try request(a);
    _ = try feed(&recovered, bad_start);
    _ = try feed(&recovered,
        \\{"type":"message_delta","delta":{},"usage":{"input_tokens":5,"output_tokens":4}}
    );
    _ = try feed(&recovered,
        \\{"type":"error","error":{"type":"api_error","message":"boom"}}
    );
    try t.expectEqual(4, (try recovered.latest_usage).?.output_tokens);
}

test "Messages captures optional system_fingerprint on message_start and leaves absent or invalid values null" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const secrets: c.Secrets = .{ .key = "msg-secret", .headers = &.{ .{ .name = "X-Empty", .value = "" }, .{ .name = "X-Proxy", .value = "msg-hdr" } } };

    // Valid system_fingerprint on message_start propagates on normal completion and probe completion.
    inline for (.{ false, true }) |is_probe| {
        var req = try msg.encode(a, endpoint, .{ .model = model, .probe = is_probe, .messages = &.{.{ .text = "go" }} });
        req.stream.secrets = secrets;
        _ = try feed(&req.stream,
            \\{"type":"message_start","message":{"type":"message","role":"assistant","model":"claude-served","system_fingerprint":"fp_msg_1","content":[],"stop_reason":null,"usage":{"input_tokens":5,"output_tokens":1}}}
        );
        const done = (try finish(&req.stream, "end_turn")).completed;
        try t.expectEqualStrings("claude-served", done.served_model.name().?);
        try t.expectEqualStrings("fp_msg_1", done.system_fingerprint.name().?);
    }

    // Absent, invalid, and reflected values stay null.
    for ([_][]const u8{
        start,
        "{\"type\":\"message_start\",\"message\":{\"system_fingerprint\":\"fp_界\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}",
        "{\"type\":\"message_start\",\"message\":{\"system_fingerprint\":\"leak-msg-hdr\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}",
    }) |bad_start| {
        var s = try request(a);
        s.secrets = secrets;
        _ = try feed(&s, bad_start);
        try t.expect((try finish(&s, "end_turn")).completed.system_fingerprint.name() == null);
    }
}
