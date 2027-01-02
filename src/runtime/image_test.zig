//! Images from the first send to every later replay, against real peers.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const m = @import("hanu_model");
const R = @import("engine.zig");
const Peer = @import("engine_test.zig").TestPeer;
const recovery = @import("recovery_test.zig");

const png = "\x89PNG\r\n\x1a\nfixture";
const sent =
    \\{"role":"user","content":[{"type":"input_text","text":"look"},{"type":"input_image","image_url":"data:image/png;base64,iVBORw0KGgpmaXh0dXJl"}]}
;
const twice = std.fmt.comptimePrint("{s},{s}", .{ sent[0 .. sent.len - 2], sent[std.mem.find(u8, sent, "{\"type\":\"input_image\"").?..] });
const ok =
    \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}
;

const Rig = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    listener: Io.net.Server,
    opts: R.Options,
    r: R,

    fn init(rig: *Rig, opts: R.Options) !void {
        rig.tmp = t.tmpDir(.{});
        rig.arena = .init(t.allocator);
        const a = rig.arena.allocator();
        rig.env = .init(a);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        rig.listener = try addr.listen(t.io, .{});
        rig.opts = opts;
        rig.opts.link.url = try a.print("http://127.0.0.1:{d}/responses", .{rig.listener.socket.address.getPort()});
        try rig.open(false);
    }

    fn open(rig: *Rig, resumed: bool) !void {
        rig.r = try R.init(t.allocator, t.io, rig.tmp.dir, &rig.env, "/", rig.opts, resumed, .{});
    }

    fn deinit(rig: *Rig) void {
        rig.r.deinit();
        rig.listener.deinit(t.io);
        rig.arena.deinit();
        rig.tmp.cleanup();
    }

    /// Run one turn against one SSE reply and return the request's input items.
    fn send(rig: *Rig, prompt: []const u8, files: []const []const u8) ![]const u8 {
        const a = rig.arena.allocator();
        var peer = try t.io.concurrent(Peer.receive, .{ &rig.listener, a, ok });
        defer _ = peer.cancel(t.io) catch {};
        try rig.r.runWithImages(.human, prompt, files);
        return input(try peer.await(t.io));
    }

    fn commit(rig: *Rig, data: []const u8) !void {
        const a = rig.arena.allocator();
        const s = &rig.r.session;
        _ = try s.putBlob(data);
        _ = try s.commit(try s.begin(a, .human), &.{ .{ .user_message = .{ .text = "look", .images = &.{try .init(a, data)} } }, .{ .model_turn = .{ .assistant_text = "ok" } } }, 0);
    }

    /// Nothing is sent, published or left open.
    fn refuse(rig: *Rig, err: anyerror, files: []const []const u8) !void {
        const head = rig.r.session.meta.head;
        try t.expectError(err, rig.r.runWithImages(.human, "more", files));
        const why = rig.r.provider_error.?;
        try t.expect(std.mem.startsWith(u8, why, @errorName(err)) and std.mem.find(u8, why, "rewind") != null);
        try t.expect(head == rig.r.session.meta.head and !rig.r.session.active and rig.r.session.usable and rig.r.link.last_wire == null);
    }
};

fn input(body: []const u8) []const u8 {
    const start = std.mem.find(u8, body, "\"input\":[").? + "\"input\":[".len;
    return body[start..std.mem.find(u8, body, "],\"tools\":").?];
}

fn options(link: @FieldType(R.Options, "link")) R.Options {
    var opts: R.Options = .{ .model = "local", .session_id = "s", .link = link };
    opts.link.key = "fixture";
    opts.link.idle_timeout_ms = 3000;
    return opts;
}

test "an image goes out with its prompt and again, byte for byte, after a resume" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
    defer rig.deinit();
    try t.expectEqualStrings(twice, try rig.send("look", &.{ png, png }));
    rig.r.deinit();
    try rig.open(true);
    try t.expectEqualStrings(twice ++ ",{\"role\":\"assistant\",\"content\":\"ok\"},{\"role\":\"user\",\"content\":\"again\"}", try rig.send("again", &.{}));
}

test "steering that joins a prompt with an image stays text" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
    defer rig.deinit();
    try rig.r.post(.{ .steer = "also" });
    try t.expectEqualStrings(sent ++ ",{\"role\":\"user\",\"content\":\"also\"}", try rig.send("look", &.{png}));
}

test "a WS continuation carries a pending image without the earlier history" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .ws }));
    defer rig.deinit();
    const a = rig.arena.allocator();
    try rig.commit(png);
    const snap = try rig.r.session.snapshot(a);
    var budget = try rig.r.link.budget(true, "local", rig.r.currentPromptHash());
    rig.r.link.previous = try t.allocator.dupe(u8, "prefix");
    const Turn = @import("turn.zig").Turn(R);
    const msgs = [_]@import("hanu_provider").Message{.{ .text = "look", .images = snap.images }};
    var large = snap.images[0];
    large.bytes = m.Image.max_replay;
    try t.expectError(error.TooManyImageBytes, Turn.prepare(&rig.r, a, budget, snap, 0, &.{.{ .text = "", .images = &.{large} }}, null, &.{}, &.{}));
    const live = (try Turn.prepare(&rig.r, a, budget, snap, 0, &msgs, null, &.{}, &.{})).body;
    try t.expectEqualStrings(sent, input(live));
    // The bytes must match every descriptor, even when an earlier one already loaded them.
    var retyped = snap.images[0];
    retyped.type = .jpeg;
    var longer = snap.images[0];
    longer.bytes += 1;
    var shorter = snap.images[0];
    shorter.bytes = 1;
    var malformed = snap.images[0];
    malformed.blob = "bad";
    for ([_]m.Image{ retyped, longer, shorter, malformed }) |wrong| for ([_][]const m.Image{ &.{wrong}, &.{ snap.images[0], wrong } }) |images|
        try t.expectError(error.ImageUnavailable, Turn.prepare(&rig.r, a, budget, snap, 0, &.{.{ .text = "", .images = images }}, null, &.{}, &.{}));
    budget.wire = .sse;
    const full = (try Turn.prepare(&rig.r, a, budget, snap, null, &msgs, null, &.{}, &.{})).body;
    try t.expectEqualStrings(sent ++ ",{\"role\":\"assistant\",\"content\":\"ok\"}," ++ sent, input(full));
}

test "an interrupted turn keeps its image; an incomplete one records it but leaves the context" {
    for ([_]bool{ true, false }) |interrupted| {
        var rig: Rig = undefined;
        var opts = options(.{ .url = "", .key = "", .mode = .sse, .policy = .{ .max_attempts = 1 } });
        opts.interactive = true;
        try rig.init(opts);
        defer rig.deinit();
        const a = rig.arena.allocator();
        var trace: recovery.Trace = .{ .a = a, .runtime = &rig.r, .stop_at = if (interrupted) .tool_ready else null };
        rig.r.observer = .{ .ptr = &trace, .receive = recovery.Trace.observe };
        var peer = try t.io.concurrent(recovery.serve, .{ &rig.listener, &.{recovery.sealed}, interrupted });
        defer peer.cancel(t.io) catch {};
        try t.expectError(if (interrupted) error.Canceled else error.ProviderFailed, rig.r.runWithImages(.human, "look", &.{png}));
        try peer.await(t.io);
        try t.expectEqual(1, rig.r.session.tree().nodes[1].kind.user_message.images.len);
        const snap = try rig.r.session.snapshot(a);
        try t.expectEqual(interrupted, snap.images.len == 1);
        try t.expectEqual(interrupted, std.mem.find(u8, snap.bytes, "\"images\":[{\"blob\":") != null);
    }
}

test "images past 16 MiB are refused before the turn, and again before a replay loads them" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
    defer rig.deinit();
    const data = try rig.arena.allocator().alloc(u8, m.Image.max_bytes);
    @memset(data, 0);
    @memcpy(data[0..png.len], png);
    try rig.commit(data);
    const epoch = rig.r.session.meta.epoch;
    const rest = m.Image.max_replay - m.Image.max_bytes;
    try rig.refuse(error.TooManyImageBytes, &.{data[0 .. rest + 1]});
    try t.expectEqual(epoch, rig.r.session.meta.epoch);
    const body = try rig.send("look", &.{data[0..rest]});
    try t.expect(body.len > std.base64.standard.Encoder.calcSize(m.Image.max_replay));
    rig.r.link.reset();
    try rig.commit(png);
    try rig.refuse(error.TooManyImageBytes, &.{});
    // No blob fits in this memory.
    var room: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&room);
    const snap = try rig.r.session.snapshot(rig.arena.allocator());
    try t.expectError(error.TooManyImageBytes, @import("turn.zig").Turn(R).prepare(&rig.r, fixed.allocator(), try rig.r.link.budget(true, "local", rig.r.currentPromptHash()), snap, null, &.{}, null, &.{}, &.{}));
}

test "a missing or damaged image stops only the history that holds it" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
    defer rig.deinit();
    try rig.commit(png);
    const path = &m.BlobHash.of(png).hex();
    try rig.r.session.blobs.writeFile(t.io, .{ .sub_path = path, .data = "\x89PNG\r\n\x1a\ndamaged" });
    try rig.refuse(error.ImageUnavailable, &.{});
    try rig.r.session.blobs.deleteFile(t.io, path);
    try rig.refuse(error.ImageUnavailable, &.{});
    _ = try rig.r.session.selectHead("main", .root, null);
    try t.expectEqualStrings("{\"role\":\"user\",\"content\":\"hi\"}", try rig.send("hi", &.{}));
}

/// Answer one request with an HTTP error.
fn reject(listener: *Io.net.Server, status: std.http.Status) !void {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [8192]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var req = try server.receiveHead();
    // An upgrade has no body, and the shared empty reader is constant.
    const body_in = req.readerExpectNone(&.{});
    if (body_in != Io.Reader.ending) _ = try body_in.discardRemaining();
    const body = "{\"error\":{\"message\":\"no image\"}}";
    try writer.interface.print("HTTP/1.1 {d} No\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ @backingInt(status), body.len, body });
    try writer.interface.flush();
}

test "a refused request that carried images names the rewind, and keeps no new image" {
    const hint = "; rewind before it or start fresh";
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse, .policy = .{ .max_attempts = 1 } }));
    defer rig.deinit();
    const Case = struct { files: []const []const u8 = &.{}, status: std.http.Status = .bad_request, hinted: bool };
    const run = struct {
        fn run(on: *Rig, case: Case) !void {
            const head = on.r.session.meta.head;
            var peer = try t.io.concurrent(reject, .{ &on.listener, case.status });
            defer peer.cancel(t.io) catch {};
            try t.expectError(error.ProviderFailed, on.r.runWithImages(.human, "more", case.files));
            try peer.await(t.io);
            try t.expectEqual(case.hinted, std.mem.endsWith(u8, on.r.provider_error.?, hint));
            try t.expectEqual(head, on.r.session.meta.head);
        }
    }.run;
    try run(&rig, .{ .hinted = false });
    try run(&rig, .{ .files = &.{png}, .hinted = true });
    try run(&rig, .{ .hinted = false }); // The refused image never entered the history.
    try rig.commit(png);
    try run(&rig, .{ .hinted = true });
    try run(&rig, .{ .hinted = true }); // Every later turn fails until a rewind.
    for ([_]std.http.Status{ .payload_too_large, .unsupported_media_type, .unprocessable_entity }) |status|
        try run(&rig, .{ .status = status, .hinted = true });
    // A refused key or a rate limit says nothing about the image.
    try run(&rig, .{ .status = .unauthorized, .hinted = false });
    try run(&rig, .{ .status = .too_many_requests, .hinted = false });
}

/// Refuse the WebSocket upgrade, or accept it, ask for a tool call and refuse the request that returns its result.
fn refuseSocket(listener: *Io.net.Server, upgrade: bool) !void {
    if (upgrade) return reject(listener, .bad_request);
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [65536]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var req = try server.receiveHead();
    var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
    try writer.interface.flush();
    _ = try socket.readSmallMessage();
    try socket.writeMessage(
        \\{"type":"response.completed","response":{"id":"a","status":"completed","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2},"output":[{"type":"function_call","name":"bash","call_id":"c","arguments":"{\"command\":\"true\"}"}]}}
    , .text);
    _ = try socket.readSmallMessage();
    try socket.writeMessage(
        \\{"type":"error","status":400,"error":{"message":"no"}}
    , .text);
}

test "a refusal of a request that sent no image keeps its own text" {
    for ([_]bool{ true, false }) |upgrade| {
        var rig: Rig = undefined;
        try rig.init(options(.{ .url = "", .key = "", .mode = .ws, .policy = .{ .max_attempts = 1 } }));
        defer rig.deinit();
        try rig.commit(png);
        var peer = try t.io.concurrent(refuseSocket, .{ &rig.listener, upgrade });
        defer peer.cancel(t.io) catch {};
        try t.expectError(error.ProviderFailed, rig.r.run(.human, "go"));
        try peer.await(t.io);
        try t.expect(std.mem.find(u8, rig.r.provider_error.?, "400") != null and std.mem.find(u8, rig.r.provider_error.?, "rewind") == null);
    }
}

const Refusal = enum { once, known_code, always, after_text };

/// Answer a text turn, then refuse to continue it. A second connection gets the repeated request.
fn refuseContinuation(listener: *Io.net.Server, a: std.mem.Allocator, case: Refusal) ![]const []const u8 {
    const done =
        \\{"type":"response.completed","response":{"id":"a","status":"completed","usage":{"input_tokens":1,"output_tokens":1},"output":[
    ++ ok ++ "]}}";
    const refused = if (case == .known_code)
        \\{"type":"error","status":400,"error":{"code":"server_error","param":"previous_response_id"}}
    else
        \\{"type":"error","status":400,"error":{"message":"send the full input","type":"invalid_request_error","param":"previous_response_id"}}
    ;
    const again =
        \\{"type":"error","status":400,"error":{"message":"still refused","type":"invalid_request_error","param":"previous_response_id"}}
    ;
    var bodies: std.ArrayList([]const u8) = .empty;
    for (0..if (case == .after_text) 1 else 2) |connection| {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in: [65536]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in);
        var writer = stream.writer(t.io, &out);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
        try writer.interface.flush();
        if (connection == 0) {
            try bodies.append(a, try a.dupe(u8, (try socket.readSmallMessage()).data));
            try socket.writeMessage(done, .text);
        }
        try bodies.append(a, try a.dupe(u8, (try socket.readSmallMessage()).data));
        if (case == .after_text) try socket.writeMessage(
            \\{"type":"response.output_text.delta","delta":"seen"}
        , .text);
        try socket.writeMessage(if (connection == 0) refused else if (case == .always) again else done, .text);
    }
    return bodies.items;
}

test "a refused continuation is sent again once in full, and never after output" {
    for (std.enums.values(Refusal)) |case| {
        errdefer std.debug.print("case={s}\n", .{@tagName(case)});
        var rig: Rig = undefined;
        try rig.init(options(.{ .url = "", .key = "", .mode = .ws, .policy = .{ .initial_delay_ms = 0, .max_attempts = 4 } }));
        defer rig.deinit();
        var peer = try t.io.concurrent(refuseContinuation, .{ &rig.listener, rig.arena.allocator(), case });
        defer _ = peer.cancel(t.io) catch {};
        try rig.r.run(.human, "first");
        const turn = rig.r.runWithImages(.human, "look", &.{png});
        if (case == .once or case == .known_code) try turn else {
            try t.expectError(error.ProviderFailed, turn);
            try t.expect(std.mem.startsWith(u8, rig.r.provider_error.?, if (case == .always) "http 400: still refused" else "http 400: send the full input"));
        }
        const bodies = try peer.await(t.io);
        try t.expect(std.mem.find(u8, bodies[1], "\"previous_response_id\":\"a\"") != null);
        try t.expectEqualStrings(sent, input(bodies[1]));
        if (case == .after_text) continue;
        try t.expect(std.mem.find(u8, bodies[2], "previous_response_id") == null);
        try t.expectEqualStrings("{\"role\":\"user\",\"content\":\"first\"},{\"role\":\"assistant\",\"content\":\"ok\"}," ++ sent, input(bodies[2]));
    }
}

test "a held queue refuses an image with an error and leaves the session usable" {
    var rig: Rig = undefined;
    try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
    defer rig.deinit();
    rig.r.held = true;
    try t.expectError(error.SteeringTextOnly, rig.r.runWithImages(.human, "look", &.{png}));
    rig.r.held = false;
    _ = try rig.send("look", &.{png});
}

/// Draw, then say so, then run a command: three responses over one wire.
const Drawing = struct {
    const size = 3 * 1024 * 1024;
    const answer = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"here\"}]}";
    const think = "{\"type\":\"reasoning\",\"id\":\"rs\",\"summary\":[],\"encrypted_content\":\"cipher\"}";
    const call = "{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{\\\"command\\\":\\\"echo drawn\\\"}\"}";
    const usage = "\"usage\":{\"input_tokens\":7,\"output_tokens\":5}";

    reports: Io.Writer.Allocating,
    notices: usize = 0,
    answers: usize = 0,

    fn observe(ptr: *anyopaque, e: R.Report) !void {
        const d: *Drawing = @ptrCast(@alignCast(ptr));
        try std.json.Stringify.value(e, .{}, &d.reports.writer);
        if (e == .answer) d.answers += 1;
        if (e == .diagnostic) {
            try t.expectEqualStrings("The answer included a picture, which was not saved", e.diagnostic);
            d.notices += 1;
            return error.Unwritable; // must not stop the turn
        }
    }

    fn completed(a: std.mem.Allocator, id: []const u8, items: []const u8) ![]const u8 {
        return a.print("{{\"type\":\"response.completed\",\"response\":{{\"id\":\"{s}\",\"status\":\"completed\",\"output\":[{s}],{s}}}}}", .{ id, items, usage });
    }

    /// The events of each response.
    fn script(a: std.mem.Allocator) ![]const []const []const u8 {
        const pixels = try a.alloc(u8, size);
        @memset(pixels, 'A');
        const picture = try a.print("{{\"type\":\"image_generation_call\",\"id\":\"ig\",\"status\":\"completed\",\"result\":\"{s}\"}}", .{pixels});
        const small = "{\"type\":\"image_generation_call\",\"id\":\"ig2\",\"status\":\"generating\",\"result\":\"AAAAAAAA\"}";
        return a.dupe([]const []const u8, &.{
            try a.dupe([]const u8, &.{
                "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"image_generation_call\",\"id\":\"ig\",\"status\":\"in_progress\"}}",
                "{\"type\":\"response.image_generation_call.partial_image\",\"output_index\":1,\"partial_image_b64\":\"AAAAAAAA\"}",
                try a.print("{{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{s}}}", .{picture}),
                try completed(a, "r1", try a.print("{s},{s},{s}", .{ think, picture, answer })),
            }),
            try a.dupe([]const u8, &.{try completed(a, "r2", small ++ "," ++ call)}),
            try a.dupe([]const u8, &.{try completed(a, "r3", answer)}),
        });
    }

    /// Split a message into three frames with a Ping after the first.
    fn fragments(w: *Io.Writer, text: []const u8) !void {
        const third = text.len / 3;
        for ([_][]const u8{ text[0..third], text[third..][0..third], text[2 * third ..] }, 0..) |part, i| {
            try w.writeByte(@as(u8, if (i == 0) 1 else 0) | @as(u8, if (i == 2) 128 else 0));
            try w.writeByte(127);
            try w.writeInt(u64, part.len, .big);
            try w.writeAll(part);
            if (i == 0) try w.writeAll("\x89\x01?");
        }
        try w.flush();
    }

    /// Return the request of each response.
    fn serve(listener: *Io.net.Server, a: std.mem.Allocator, ws: bool, replies: []const []const []const u8) ![]const []const u8 {
        const bodies = try a.alloc([]const u8, replies.len);
        var done: usize = 0;
        while (done < bodies.len) {
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [65536]u8 = undefined;
            var out: [4096]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &out);
            const w = &writer.interface;
            var server = std.http.Server.init(&reader.interface, w);
            var req = try server.receiveHead();
            if (ws) {
                var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
                try w.flush();
                while (done < bodies.len) : (done += 1) {
                    bodies[done] = while (true) {
                        const msg = try socket.readSmallMessage();
                        if (msg.opcode == .text) break try a.dupe(u8, msg.data);
                    };
                    for (replies[done]) |event| if (event.len > size) try fragments(w, event) else try socket.writeMessage(event, .text);
                }
            } else {
                bodies[done] = try req.readerExpectNone(&.{}).allocRemaining(a, .limited(65536));
                try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
                for (replies[done]) |event| try w.print("data: {s}\n\n", .{event});
                try w.flush();
                done += 1;
            }
        }
        return bodies;
    }
};

test "a picture in an answer is left out, its cost is unknown, and the rest of the answer stays" {
    for ([_]bool{ true, false }) |ws| {
        errdefer std.debug.print("ws={}\n", .{ws});
        var rig: Rig = undefined;
        try rig.init(.{ .model = "m", .session_id = "s", .price = .{ .input = 1, .output = 1 }, .link = .{
            .url = "",
            .key = "fixture",
            .mode = if (ws) .ws else .sse,
            .policy = .{ .max_attempts = 1 },
        } });
        defer rig.deinit();
        const a = rig.arena.allocator();
        try rig.env.put("PATH", t.environ.getPosix("PATH").?);
        var seen: Drawing = .{ .reports = .init(a) };
        rig.r.observer = .{ .ptr = &seen, .receive = Drawing.observe };

        var peer = try t.io.concurrent(Drawing.serve, .{ &rig.listener, a, ws, try Drawing.script(a) });
        defer _ = peer.cancel(t.io) catch {};
        try rig.r.run(.human, "draw");
        try t.expectEqual(1, seen.notices);
        try rig.r.run(.human, "draw again");
        const bodies = try peer.await(t.io);

        // One line for each response with a picture, none for the last.
        try t.expectEqual(2, seen.notices);
        try t.expectEqual(2, seen.answers);
        var turns: usize = 0;
        for (rig.r.session.tree().nodes) |node| if (node.kind == .model_turn) {
            const turn = node.kind.model_turn;
            turns += 1;
            try t.expectEqual(.completed, turn.status);
            try t.expectEqualStrings(if (turns == 2) "" else "here", turn.assistant_text);
            try t.expectEqual(@as(usize, if (turns == 1) 1 else 0), turn.opaque_blobs.len);
            try t.expectEqual(7, turn.usage.input);
            try t.expectEqual(5, turn.usage.output);
            try t.expectEqual(turns == 3, turn.usage.cost_microusd != null);
            try t.expect(!turn.usage.isUnreported());
        };
        try t.expectEqual(3, turns);
        try t.expectEqual(null, rig.r.costs().total);

        // A continuation names the response; a full replay keeps the reasoning and the text.
        for (bodies[1..], [_][]const u8{ "r1", "r2" }) |body, id| {
            const wire = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
            if (ws) try t.expectEqualStrings(id, wire.get("previous_response_id").?.string) else try t.expect(!wire.contains("previous_response_id"));
        }
        if (!ws) for ([_][]const u8{ "cipher", "here", "draw again" }) |text| try t.expect(std.mem.find(u8, bodies[1], text) != null);
        try t.expect(std.mem.find(u8, bodies[2], "function_call_output") != null and std.mem.find(u8, bodies[2], "\"output\":\"drawn") != null);

        const journal = try rig.tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        for ([_][]const u8{ journal, bodies[1], bodies[2], seen.reports.written() }) |bytes| {
            try t.expect(std.mem.find(u8, bytes, "AAAAAAAA") == null);
            try t.expect(std.mem.find(u8, bytes, "image_generation_call") == null);
        }
    }
}

test "a hard cost limit stops after a picture, whose cost is unknown even if the response then fails" {
    const picture = "{\"type\":\"image_generation_call\",\"result\":\"AAAA\"}";
    for ([_]bool{ false, true }) |fails| {
        errdefer std.debug.print("fails={}\n", .{fails});
        var rig: Rig = undefined;
        try rig.init(.{ .model = "m", .session_id = "s", .price = .{ .input = 1, .output = 1 }, .limits = .{ .hard = true, .max_cost_microusd = 1_000_000 }, .link = .{ .url = "", .key = "fixture", .mode = .sse, .idle_timeout_ms = 2000, .policy = .{ .max_attempts = 1 } } });
        defer rig.deinit();
        const a = rig.arena.allocator();
        const events: []const []const u8 = if (fails) &.{
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ picture ++ "}",
            "{\"type\":\"error\",\"status\":500}",
        } else &.{try Drawing.completed(a, "r1", picture ++ "," ++ Drawing.call)};
        var peer = try t.io.concurrent(Drawing.serve, .{ &rig.listener, a, false, &.{events} });
        defer _ = peer.cancel(t.io) catch {};
        if (fails) try t.expectError(error.ProviderFailed, rig.r.run(.human, "draw"));
        // No second request is sent.
        try t.expectError(error.LimitReached, rig.r.run(.human, "draw"));
        _ = try peer.await(t.io);
        try t.expectEqual(@intFromBool(!fails), rig.r.spend.turns);
        try t.expect(rig.r.costs().total == null);
    }
}
