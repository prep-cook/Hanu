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
    var budget = try rig.r.link.budget(true, "local");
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
    try t.expectError(error.TooManyImageBytes, @import("turn.zig").Turn(R).prepare(&rig.r, fixed.allocator(), try rig.r.link.budget(true, "local"), snap, null, &.{}, null, &.{}, &.{}));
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

test "another API refuses a session with an image until a rewind to before it" {
    const chat =
        \\data: {"id":"r","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const messages =
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":1,"output_tokens":1}}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    ;
    for ([_]@FieldType(@FieldType(R.Options, "link"), "api"){ .{ .chat_completions = .glm }, .messages }, [_][]const u8{ chat, messages }) |api, reply| {
        var rig: Rig = undefined;
        try rig.init(options(.{ .url = "", .key = "", .mode = .sse }));
        defer rig.deinit();
        _ = try rig.send("hi", &.{});
        const before = rig.r.session.meta.head;
        _ = try rig.send("look", &.{png});
        rig.r.deinit();
        rig.opts.link.api = api;
        try rig.open(true);
        try rig.refuse(error.ImagesUnsupported, &.{});
        try rig.r.post(.{ .rewind = before });
        try rig.r.drainCommands();
        try t.expectEqual(before, rig.r.session.meta.head);
        try rig.refuse(error.ImagesUnsupported, &.{png ++ "new"});
        try t.expectError(error.FileNotFound, rig.r.session.getBlob(t.allocator, .of(png ++ "new")));
        var peer = try t.io.concurrent(recovery.serve, .{ &rig.listener, &.{reply}, false });
        defer peer.cancel(t.io) catch {};
        try rig.r.run(.human, "next");
        try peer.await(t.io);
        try t.expect(rig.r.session.meta.head != before);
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
