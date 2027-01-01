//! Tool calls with unusable arguments become failed results and never run.

const std = @import("std");
const m = @import("hanu_model");
const tr = @import("hanu_provider").transport;
const R = @import("engine.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const t = std.testing;
const json = std.json.Stringify.valueAlloc;

/// A call ID and the argument text that the provider sends for it.
const Sent = [2][]const u8;
const broken: Sent = .{ "a", "{\"command\":\"touch ran-a" };

/// One complete response with `calls`, or an answer if there are none.
fn reply(a: A, api: tr.Api, calls: []const Sent, usage: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (api) {
        .responses => {
            try out.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"prefix\",\"status\":\"completed\",\"output\":[");
            for (calls, 0..) |call, i| try out.print(a, "{s}{{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"{s}\",\"arguments\":{f}}}", .{ if (i == 0) "" else ",", call[0], std.json.fmt(call[1], .{}) });
            try out.print(a, "]{s}}}}}\n\n", .{if (usage) ",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}" else ""});
        },
        .chat_completions => {
            for (calls, 0..) |call, i| try out.print(a, "data: {{\"id\":\"r\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{f}}}}}]}}}}]}}\n\n", .{ i, call[0], std.json.fmt(call[1], .{}) });
            try out.print(a, "data: {{\"id\":\"r\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"\"}},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"prompt_tokens\":1,\"completion_tokens\":1}}}}\n\ndata: [DONE]\n\n", .{if (calls.len == 0) "stop" else "tool_calls"});
        },
        .messages => {
            try out.appendSlice(a, "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
            for (calls, 0..) |call, i| try out.print(a,
                \\data: {{"type":"content_block_start","index":{d},"content_block":{{"type":"tool_use","id":"{s}","name":"bash","input":{{}}}}}}
                \\
                \\data: {{"type":"content_block_delta","index":{d},"delta":{{"type":"input_json_delta","partial_json":{f}}}}}
                \\
                \\data: {{"type":"content_block_stop","index":{d}}}
                \\
                \\
            , .{ i, call[0], i, std.json.fmt(call[1], .{}), i });
            try out.print(a, "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":1}}}}\n\ndata: {{\"type\":\"message_stop\"}}\n\n", .{if (calls.len == 0) "end_turn" else "tool_use"});
        },
    }
    return out.items;
}

const Bench = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    /// Open only while a response is scripted, so another request fails at once.
    addr: Io.net.IpAddress,
    opts: R.Options,
    r: R,
    bodies: std.ArrayList([]const u8) = .empty,
    started: usize = 0,
    /// Results the frontend saw.
    results: usize = 0,
    /// Cancel while this call runs.
    cancel: []const u8 = "",
    /// Why the last turn stopped early.
    stopped: []const u8 = "",

    fn init(api: tr.Api, mode: @import("hanu_provider").segment.Mode) !*Bench {
        const b = try t.allocator.create(Bench);
        b.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator), .env = undefined, .addr = undefined, .opts = undefined, .r = undefined };
        const a = b.arena.allocator();
        b.env = .init(a);
        try b.env.put("PATH", t.environ.getPosix("PATH").?);
        b.addr = .{ .ip4 = .loopback(0) };
        var probe = try b.listen();
        b.addr = probe.socket.address;
        probe.deinit(t.io);
        b.opts = .{ .model = "m", .session_id = "s", .max_tokens = 64, .link = .{
            .api = api,
            .url = try a.print("http://127.0.0.1:{d}/responses", .{b.addr.getPort()}),
            .key = "fixture",
            .mode = mode,
            .policy = .{ .max_attempts = 1 },
        } };
        try b.open(false);
        return b;
    }

    fn open(b: *Bench, resuming: bool) !void {
        b.r = try R.init(t.allocator, t.io, b.tmp.dir, &b.env, try b.tmp.dir.realPathFileAlloc(t.io, ".", b.arena.allocator()), b.opts, resuming, .{ .ptr = b, .receive = observe });
    }

    fn listen(b: *Bench) !Io.net.Server {
        return b.addr.listen(t.io, .{ .reuse_address = true });
    }

    fn deinit(b: *Bench) void {
        b.r.deinit();
        b.arena.deinit();
        b.tmp.cleanup();
        t.allocator.destroy(b);
    }

    fn observe(ptr: *anyopaque, e: R.Report) !void {
        const b: *Bench = @ptrCast(@alignCast(ptr));
        switch (e) {
            .tool_started => b.started += 1,
            .tool_summary => b.results += 1,
            .tool_preview => |v| if (std.mem.eql(u8, v.id, b.cancel)) {
                b.cancel = "";
                try b.r.post(.cancel);
            },
            .status => |status| switch (status) {
                .@"error" => |v| b.stopped = try b.arena.allocator().dupe(u8, v.msg.?),
                .blocked => |v| b.stopped = try b.arena.allocator().dupe(u8, v.msg.?),
                else => {},
            },
            else => {},
        }
    }

    fn serve(b: *Bench, server_: Io.net.Server, replies: []const []const u8) !void {
        var listener = server_;
        defer listener.deinit(t.io);
        const a = b.arena.allocator();
        for (replies) |text| {
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [8192]u8 = undefined;
            var out: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &out);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            try b.bodies.append(a, try req.readerExpectNone(&.{}).allocRemaining(a, .limited(1 << 20)));
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
            try writer.interface.writeAll(text);
            try writer.interface.flush();
        }
    }

    /// Run one prompt. The turn must ask for exactly these responses.
    fn say(b: *Bench, replies: []const []const u8, failure: ?anyerror) !void {
        const before = b.bodies.items.len;
        var peer = try t.io.concurrent(serve, .{ b, try b.listen(), replies });
        defer _ = peer.cancel(t.io) catch {};
        if (failure) |err| try t.expectError(err, b.r.run(.human, "go")) else try b.r.run(.human, "go");
        try peer.await(t.io);
        try t.expectEqual(replies.len, b.bodies.items.len - before);
        try t.expect(!b.r.session.active and b.r.session.meta.intents.len == 0 and !b.r.session.unknown());
    }

    fn ran(b: *Bench, name: []const u8) bool {
        b.tmp.dir.access(t.io, name, .{}) catch return false;
        return true;
    }
};

test "an invalid call fails with its reason, its neighbours run in order, and the history stays replayable" {
    for ([_]tr.Api{ .responses, .{ .chat_completions = .deepseek }, .messages }) |api| {
        const b = try Bench.init(api, .sse);
        defer b.deinit();
        const a = b.arena.allocator();
        try b.say(&.{
            try reply(a, api, &.{ broken, .{ "b", "{\"command\":\"touch ran-b; echo fine\"}" }, .{ "c", "{\"cmd\":\"touch ran-c\"}" } }, true),
            try reply(a, api, &.{}, true),
        }, null);
        try t.expect(!b.ran("ran-a") and b.ran("ran-b") and !b.ran("ran-c"));
        try t.expectEqual(1, b.started);
        {
            const nodes = b.r.session.tree().nodes;
            const turn = nodes[2].kind.model_turn;
            try t.expectEqual(3, turn.tool_calls.len);
            for ([_]?u8{ null, 0, null }, nodes[3..6]) |code, node| {
                try t.expectEqual(code, node.kind.tool_exec.exit_code);
                try t.expectEqual(if (code == null) m.CallState.failed else .ok, node.kind.tool_exec.state());
            }
            const first = nodes[3].kind.tool_exec.head_tail_output;
            try t.expect(std.mem.startsWith(u8, first, "InvalidToolCall: the arguments are not valid JSON (UnexpectedEndOfInput). No command ran. Received 23 bytes: {\"command\":\"touch ran-a\n[meter "));
            try t.expect(std.mem.startsWith(u8, nodes[5].kind.tool_exec.head_tail_output, "InvalidToolCall: \"command\" is missing. No command ran. Received 21 bytes: {\"cmd\":\"touch ran-c\"}\n[meter "));
        }
        // The same history goes out again after a restart.
        b.r.deinit();
        try b.open(true);
        try b.say(&.{try reply(a, api, &.{}, true)}, null);
        for (b.bodies.items[1..]) |body| {
            const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
            const text = try json(a, root.get(if (api == .responses) "input" else "messages").?, .{});
            const want: [3][]const u8 = switch (api) {
                .responses => .{
                    \\"call_id":"a","name":"bash","arguments":"{\"command\":\"\",\"timeout_s\":120}"
                    ,
                    \\"arguments":"{\"command\":\"touch ran-b; echo fine\",\"timeout_s\":120}"
                    ,
                    \\"call_id":"c","name":"bash","arguments":"{\"command\":\"\",\"timeout_s\":120}"
                },
                .chat_completions => .{
                    \\"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"\",\"timeout_s\":120}"}
                    ,
                    \\"arguments":"{\"command\":\"touch ran-b; echo fine\"}"
                    ,
                    \\"id":"c","type":"function","function":{"name":"bash","arguments":"{\"command\":\"\",\"timeout_s\":120}"}
                },
                .messages => .{
                    \\"id":"a","name":"bash","input":{}
                    ,
                    \\"id":"b","name":"bash","input":{"command":"touch ran-b; echo fine"}
                    ,
                    \\"id":"c","name":"bash","input":{"cmd":"touch ran-c"}
                },
            };
            var at: usize = 0;
            for (want) |part| at = (std.mem.findPos(u8, text, at, part) orelse {
                std.debug.print("{s}\n", .{text});
                return error.MissingCall;
            }) + part.len;
            try t.expect(std.mem.find(u8, text[at..], "InvalidToolCall: the arguments are not valid JSON") != null);
        }
    }
}

test "an invalid Messages input that is nested too deep does not block later requests" {
    const b = try Bench.init(.messages, .sse);
    defer b.deinit();
    const a = b.arena.allocator();
    const deep = "{\"cmd\":" ++ @as([130]u8, @splat('[')) ++ @as([130]u8, @splat(']')) ++ "}";
    try b.say(&.{ try reply(a, .messages, &.{.{ "a", deep }}, true), try reply(a, .messages, &.{}, true) }, null);
    b.r.deinit();
    try b.open(true);
    try b.say(&.{try reply(a, .messages, &.{}, true)}, null);
    for (b.bodies.items[1..]) |body| try t.expect(std.mem.find(u8, body, "\"id\":\"a\",\"name\":\"bash\",\"input\":{}") != null);
}

test "a cancel keeps the reason of each invalid call beside the cancelled one" {
    const b = try Bench.init(.responses, .sse);
    defer b.deinit();
    const a = b.arena.allocator();
    b.r.opts.interactive = true;
    b.cancel = "b";
    try b.say(&.{try reply(a, .responses, &.{ broken, .{ "b", "{\"command\":\"echo busy; sleep 30\"}" }, .{ "c", "[]" } }, true)}, error.Canceled);
    try t.expectEqual(1, b.started);
    try t.expectEqual(3, b.results); // one for each card
    var outputs: [3][]const u8 = undefined;
    for (b.r.session.tree().nodes[3..6], [_]bool{ false, true, true }, &outputs) |node, cancelled, *output| {
        try t.expectEqual(cancelled, node.kind.tool_exec.cancelled);
        output.* = try a.dupe(u8, node.kind.tool_exec.head_tail_output);
    }
    try t.expect(std.mem.startsWith(u8, outputs[0], "InvalidToolCall: the arguments are not valid JSON"));
    try t.expect(std.mem.startsWith(u8, outputs[1], "busy\n") and std.mem.find(u8, outputs[1], "\n" ++ m.ToolExec.stopped) != null);
    try t.expect(std.mem.startsWith(u8, outputs[2], m.ToolExec.never_started ++ "\nInvalidToolCall: the arguments must be a JSON object."));
    try t.expect(b.r.session.tree().nodes[5].kind.tool_exec.neverStarted());
    try b.say(&.{try reply(a, .responses, &.{}, true)}, null);
    for (outputs) |output| try t.expect(std.mem.find(u8, b.bodies.getLast(), try json(a, output, .{})) != null);
}

test "a call refused while it streamed does not run when the final item names bash" {
    const b = try Bench.init(.responses, .sse);
    defer b.deinit();
    const a = b.arena.allocator();
    const args = "\"arguments\":\"{\\\"command\\\":\\\"touch ran\\\"}\"";
    const events =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"a\",\"name\":\"other\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"item_id\":\"i\"," ++ args ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"a\"," ++ args ++ "}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"id\":\"i\",\"call_id\":\"a\",\"name\":\"bash\"," ++ args ++ "}]}}\n\n";
    try b.say(&.{ events, try reply(a, .responses, &.{}, true) }, null);
    try t.expect(b.started == 0 and !b.ran("ran"));
    const tool = b.r.session.tree().nodes[3].kind.tool_exec;
    try t.expectEqual(m.CallState.failed, tool.state());
    try t.expect(std.mem.startsWith(u8, tool.head_tail_output, "InvalidToolCall: there is no tool \"other\", only \"bash\"."));
}

test "three responses in a row with only invalid calls end the turn; a valid call starts the count again" {
    const b = try Bench.init(.responses, .sse);
    defer b.deinit();
    const a = b.arena.allocator();
    var replies: [8][]const u8 = undefined;
    for (replies[0..7], 0..) |*text, i| {
        const id = try a.print("id-{d}", .{i});
        // Two invalid, one mixed, two invalid, one valid, one invalid.
        text.* = try reply(a, .responses, switch (i) {
            2 => &.{ .{ id, "" }, .{ "mixed", "{\"command\":\"true\"}" } },
            5 => &.{.{ id, "{\"command\":\"true\"}" }},
            else => &.{.{ id, "[]" }},
        }, true);
    }
    replies[7] = try reply(a, .responses, &.{}, true);
    try b.say(&replies, null);
    try t.expectEqual(2, b.started);

    for (replies[0..3], 0..) |*text, i| text.* = try reply(a, .responses, &.{.{ try a.print("more-{d}", .{i}), "5" }}, true);
    try b.say(replies[0..3], error.ProviderFailed);
    try t.expectEqual(2, b.started);
    try t.expectEqualStrings("InvalidToolCalls: 3 consecutive responses had only invalid tool calls", b.stopped);
    // The results are published, so the next prompt continues from them.
    try b.say(&.{try reply(a, .responses, &.{}, true)}, null);
    const body = b.bodies.getLast();
    for (0..3) |i| try t.expect(std.mem.find(u8, body, try a.print("\"call_id\":\"more-{d}\",\"output\":\"InvalidToolCall: the arguments must be a JSON object.", .{i})) != null);
}

test "a hard turn limit and an unknown cost stop the turn before the model can correct a call" {
    for ([_]bool{ false, true }) |unknown| {
        const b = try Bench.init(.responses, .sse);
        defer b.deinit();
        const a = b.arena.allocator();
        b.r.opts.limits = .{ .hard = true, .max_turns = if (unknown) null else 1, .max_cost_microusd = if (unknown) 1_000_000 else null };
        try b.say(&.{try reply(a, .responses, &.{broken}, !unknown)}, error.LimitReached);
        const nodes = b.r.session.tree().nodes;
        try t.expectEqual(4, nodes.len);
        try t.expectEqual(nodes[3].id, b.r.session.meta.head);
        try t.expect(std.mem.startsWith(u8, nodes[3].kind.tool_exec.head_tail_output, "InvalidToolCall: "));
        try t.expectEqualStrings(if (unknown) "cost unknown" else "turn_limit: 1 reached", b.stopped);
    }
}

test "a WebSocket link replays the full history after an invalid call" {
    const b = try Bench.init(.responses, .ws);
    defer b.deinit();
    const a = b.arena.allocator();
    const Peer = struct {
        fn run(server_: Io.net.Server, mem: A, packets: [2][]const u8) ![]const u8 {
            var listener = server_;
            defer listener.deinit(t.io);
            for (packets, 0..) |packet, i| {
                const stream = try listener.accept(t.io);
                defer stream.close(t.io);
                var in: [32768]u8 = undefined;
                var out: [1024]u8 = undefined;
                var reader = stream.reader(t.io, &in);
                var writer = stream.writer(t.io, &out);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
                try writer.interface.flush();
                const body = try mem.dupe(u8, (try socket.readSmallMessage()).data);
                try socket.writeMessage(std.mem.trim(u8, packet["data: ".len..], "\n"), .text);
                if (i == 1) return body;
                // The host closes this link instead of continuing on it.
                try t.expectError(error.EndOfStream, reader.interface.takeByte());
            }
            unreachable;
        }
    };
    var peer = try t.io.concurrent(Peer.run, .{ try b.listen(), a, .{ try reply(a, .responses, &.{broken}, true), try reply(a, .responses, &.{}, true) } });
    defer _ = peer.cancel(t.io) catch {};
    try b.r.run(.human, "go");
    const wire = (try std.json.parseFromSliceLeaky(std.json.Value, a, try peer.await(t.io), .{})).object;
    try t.expect(!wire.contains("previous_response_id"));
    const input = wire.get("input").?.array.items;
    try t.expectEqual(3, input.len);
    try t.expectEqualStrings("go", input[0].object.get("content").?.string);
    try t.expectEqualStrings("{\"command\":\"\",\"timeout_s\":120}", input[1].object.get("arguments").?.string);
}
