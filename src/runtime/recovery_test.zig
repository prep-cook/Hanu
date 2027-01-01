//! Exercise the public owner/observer API with a real SSE peer and real Bash.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const A = std.mem.Allocator;
const R = @import("engine.zig");
const m = @import("hanu_model");

pub const Trace = struct {
    a: A,
    runtime: *R = undefined,
    stop_at: ?std.meta.Tag(R.Report) = null,
    events: std.ArrayList(R.Report) = .empty,
    charges: std.ArrayList(?u64) = .empty,
    dispatches: std.ArrayList(m.Budget) = .empty,
    published: ?m.NodeId = null,
    watch_files: bool = false,
    park: bool = false,
    interactive: bool = false,
    fail_commit: bool = false,
    ops: Io.VTable = undefined,
    file_reports: std.ArrayList(m.TurnFiles) = .empty,

    fn full(_: ?*anyopaque, _: Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) Io.File.WritePositionalError!usize {
        return error.NoSpaceLeft;
    }

    fn files(ptr: *anyopaque, value: m.TurnFiles) void {
        const self: *Trace = @ptrCast(@alignCast(ptr));
        const bytes = std.json.Stringify.valueAlloc(self.a, value, .{}) catch unreachable;
        self.file_reports.append(self.a, std.json.parseFromSliceLeaky(m.TurnFiles, self.a, bytes, .{}) catch unreachable) catch unreachable;
    }

    pub fn observe(ptr: *anyopaque, e: R.Report) !void {
        const self: *Trace = @ptrCast(@alignCast(ptr));
        if (self.watch_files and e == .connecting) {
            // Simulate model latency without relying on relative subprocess speed.
            try self.runtime.capture.ready.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
        }
        // Consume event fields synchronously, like a JSONL observer.
        const bytes = try std.json.Stringify.valueAlloc(self.a, e, .{});
        try self.events.append(self.a, try std.json.parseFromSliceLeaky(R.Report, self.a, bytes, .{}));
        if (e == .tool_started) try self.dispatches.append(self.a, self.runtime.budget);
        if (e == .published) self.published = e.published;
        // A frontend may commit the blocks these reports finalize: their batch is already published.
        if (e == .answer or e == .turn_incomplete) try t.expect(self.published == self.runtime.session.meta.head);
        if (e == .turn_incomplete) {
            const session = &self.runtime.session;
            try t.expect(!session.active);
            try t.expect((try session.tree().get(session.meta.head)).kind.model_turn.status == .incomplete);
        }
        if (self.stop_at != std.meta.activeTag(e)) return;
        self.stop_at = null;
        if (e == .tool_preview) {
            const session = &self.runtime.session;
            const intents = try session.pendingIntents(self.a);
            try t.expectEqual(2, intents.len);
            try t.expectEqualStrings("two", intents[1].call_id);
            try t.expect(std.mem.endsWith(u8, intents[1].cwd, "/sub/nested"));
            try self.runtime.post(.ack_effects);
        }
        if (self.fail_commit) {
            self.ops = self.runtime.session.io.vtable.*;
            self.ops.fileWritePositional = full;
            self.runtime.session.io.vtable = &self.ops;
        }
        if (self.park) try self.runtime.post(.{ .steer = "parked" });
        try self.runtime.post(.cancel);
    }

    fn interruption(self: Trace) ![]const m.CallFact {
        const all = self.events.items;
        try t.expect(all.len >= 3);
        const tail = all[all.len - 3 ..];
        try t.expect(tail[0] == .reconciled and tail[1] == .interrupted and tail[2] == .status and tail[2].status == .idle);
        try t.expect(!tail[0].reconciled.workspace_reverted and tail[0].reconciled.action == .cancel);
        try t.expectEqual(m.Action.cancel, tail[1].interrupted.action);
        return tail[1].interrupted.calls;
    }
};

pub fn serve(listener: *Io.net.Server, replies: []const []const u8, hold: bool) !void {
    for (replies, 0..) |reply, i| {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in);
        var writer = stream.writer(t.io, &out);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        _ = try req.readerExpectNone(&.{}).discardRemaining();
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
        try writer.interface.writeAll(reply);
        try writer.interface.flush();
        if (hold and i + 1 == replies.len) try t.expectError(error.EndOfStream, reader.interface.takeByte());
    }
}

fn exercise(trace: *Trace, dir: Io.Dir, replies: []const []const u8, failure: ?anyerror) !void {
    const a = trace.a;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    const opts: R.Options = .{ .model = "local", .session_id = "s", .interactive = trace.interactive, .link = .{
        .url = url,
        .key = "fixture",
        .mode = .sse,
        .idle_timeout_ms = 3000,
        .policy = .{ .max_attempts = 2, .retry_on_midstream_drop = trace.stop_at == .retrying, .jitter = false },
    } };
    var base = std.process.Environ.Map.init(a);
    try base.put("PATH", t.environ.getPosix("PATH").?);
    var r = try R.init(t.allocator, t.io, dir, &base, try dir.realPathFileAlloc(t.io, ".", a), opts, false, .{ .ptr = trace, .receive = Trace.observe, .files = if (trace.watch_files) Trace.files else null });
    defer r.deinit();
    trace.runtime = &r;
    var peer = try t.io.concurrent(serve, .{ &listener, replies, trace.stop_at == .tool_ready });
    defer peer.cancel(t.io) catch {};
    if (failure) |err| try t.expectError(err, r.run(.human, "go")) else try r.run(.human, "go");
    try peer.await(t.io);
    try t.expect(!r.session.active and r.session.meta.intents.len == 0 and r.session.meta.intent_details.len == 0);
    if (trace.fail_commit) try t.expect(!r.session.usable and r.target == null);
    if (trace.interactive and trace.watch_files) {
        try t.expectEqual(1, r.budget.lineage_users);
        try t.expectEqual(2, r.budget.usage.turn);
        const head = try r.session.tree().get(r.session.meta.head);
        try t.expect(head.kind == .model_turn and head.kind.model_turn.status == .interrupted);
        try t.expect((try r.session.tree().get(head.parent_id.?)).kind == .tool_exec);
    } else if (failure != null and failure.? == error.Canceled) {
        try t.expectEqual(trace.published.?, r.session.meta.head);
        try t.expectEqualStrings("go", r.session.tree().nodes[1].kind.user_message.text);
        try t.expectEqual(1, r.budget.lineage_users);
    }
}

fn completedPacket(comptime items: []const u8) []const u8 {
    return "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ items ++ "],\"usage\":{\"input_tokens\":1,\"output_tokens\":2}}}";
}

fn complete(comptime items: []const u8) []const u8 {
    return comptime "data: " ++ completedPacket(items) ++ "\n\n";
}

pub const sealed =
    \\data: {"type":"response.output_text.delta","delta":"draft"}
    \\
    \\data: {"type":"response.reasoning_summary_text.delta","delta":"thinking"}
    \\
    \\data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","name":"bash","call_id":"waiting","arguments":"{\"command\":\"touch never\"}"}}
    \\
    \\
;

/// Call two prints until cancelled, so its first preview arrives while it runs.
const running = complete(
    \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"touch kept; cd sub\"}"},
    \\data: {"type":"function_call","name":"bash","call_id":"two","arguments":"{\"command\":\"while :; do echo busy; sleep 0.1; done\",\"cwd\":\"nested\",\"timeout_s\":5}"},
    \\data: {"type":"function_call","name":"bash","call_id":"three","arguments":"{\"command\":\"touch never\"}"}
);

test "cancel a running Bash batch: finished, cancelled, not_started" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var trace: Trace = .{ .a = ar.allocator(), .stop_at = .tool_preview };
    try tmp.dir.createDirPath(t.io, "sub/nested");
    try exercise(&trace, tmp.dir, &.{running}, error.Canceled);
    const calls = try trace.interruption();
    try t.expectEqual(3, calls.len);
    for (calls, [_][]const u8{ "one", "two", "three" }, [_]m.CallState{ .ok, .cancelled, .not_started }) |call, id, state| {
        try t.expectEqualStrings(id, call.call_id);
        try t.expectEqual(state, call.state);
    }
    try tmp.dir.access(t.io, "kept", .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "sub/never", .{}));
    for (trace.events.items) |event| {
        if (event == .diagnostic and std.mem.find(u8, event.diagnostic, "refused") != null) break;
    } else return error.MissingLiveRefusal;
}

test "a batch is published after the summary of every call in it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var trace: Trace = .{ .a = ar.allocator() };
    const batch = complete(
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"},
        \\data: {"type":"function_call","name":"bash","call_id":"two","arguments":"{\"command\":\"true\"}"}
    );
    try exercise(&trace, tmp.dir, &.{ batch, complete("") }, null);
    var summaries: std.ArrayList([]const u8) = .empty;
    var heads: std.ArrayList(m.NodeId) = .empty;
    for (trace.events.items) |event| switch (event) {
        .tool_summary => |summary| {
            try t.expectEqual(0, heads.items.len);
            try summaries.append(trace.a, summary.id);
        },
        .published => |head| {
            try t.expect(summaries.items.len == 2 and (heads.items.len == 0 or @backingInt(head) > @backingInt(heads.getLast())));
            try heads.append(trace.a, head);
        },
        .user => try t.expectEqual(0, heads.items.len),
        else => {},
    };
    try t.expectEqualStrings("one", summaries.items[0]);
    try t.expectEqualStrings("two", summaries.items[1]);
    try t.expectEqual(2, heads.items.len);
}

test "a cancel during call two publishes the batch before it reconciles" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var trace: Trace = .{ .a = ar.allocator(), .stop_at = .tool_preview };
    try tmp.dir.createDirPath(t.io, "sub/nested");
    try exercise(&trace, tmp.dir, &.{running}, error.Canceled);
    var summaries: usize = 0;
    var published: ?m.NodeId = null;
    var reconciled = false;
    for (trace.events.items) |event| switch (event) {
        .published => |head| {
            try t.expect(published == null and summaries == 1 and !reconciled);
            published = head;
        },
        .tool_summary => summaries += 1,
        .reconciled => |nav| {
            try t.expectEqual(published.?, nav.head);
            reconciled = true;
        },
        else => {},
    };
    try t.expect(reconciled);
}

test "answer and incomplete reports follow the publication of their batch" {
    for ([_]bool{ false, true }) |incomplete| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var trace: Trace = .{ .a = ar.allocator() };
        const answer = complete(
            \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]}
        );
        try exercise(&trace, tmp.dir, &.{if (incomplete) sealed else answer}, if (incomplete) error.ProviderFailed else null);
        var published = false;
        var finalized = false;
        for (trace.events.items) |event| switch (event) {
            .published => published = true,
            .answer, .turn_incomplete => {
                try t.expect(published);
                finalized = true;
            },
            else => {},
        };
        try t.expect(finalized);
    }
}

test "a background receipt is reported before its publication" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: R.Options = .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "fixture",
        .session_id = "local",
        .identity = .{ .role = .advisor },
        .interactive = true,
    };
    var trace: Trace = .{ .a = a };
    var r = try R.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    trace.runtime = &r;
    try R.testWatches(&r, &.{"true"});
    r.slots.get(0).?.awaitWorker();
    trace.events.clearRetainingCapacity();
    try t.expect(try r.drainBackground());
    var received = false;
    var published: usize = 0;
    for (trace.events.items) |event| switch (event) {
        .background_result => |settled| {
            try t.expectEqual(0, published);
            try t.expectEqual(.exited, settled.result.status);
            received = true;
        },
        .published => |head| {
            try t.expect(received);
            try t.expectEqual(r.session.meta.head, head);
            published += 1;
        },
        else => {},
    };
    try t.expectEqual(1, published);
}

test "cancel at ready includes sealed plan; rollback drops it before retry sleep" {
    for ([_]std.meta.Tag(R.Report){ .tool_ready, .retrying }) |stop| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var trace: Trace = .{ .a = ar.allocator(), .stop_at = stop, .interactive = stop == .retrying };
        try exercise(&trace, tmp.dir, &.{sealed}, error.Canceled);
        const calls = try trace.interruption();
        try t.expectEqual(@as(usize, if (stop == .tool_ready) 1 else 0), calls.len);
        if (stop == .tool_ready) {
            try t.expectEqualStrings("waiting", calls[0].call_id);
            try t.expectEqual(m.CallState.not_started, calls[0].state);
        }
        var rolled_back = false;
        for (trace.events.items) |event| switch (event) {
            .rollback => rolled_back = true,
            .tool_started, .turn_incomplete => return error.UnexpectedPublication,
            else => {},
        };
        try t.expectEqual(stop == .retrying, rolled_back);
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "never", .{}));
    }
}

test "incomplete report follows durable sealed turn but context stays empty" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var trace: Trace = .{ .a = a };
    try exercise(&trace, tmp.dir, &.{sealed}, error.ProviderFailed);
    const all = trace.events.items;
    try t.expect(all[all.len - 3] == .published and all[all.len - 2] == .turn_incomplete and all[all.len - 1].status == .@"error");
    const b = all[all.len - 4].budget;
    try t.expect(b.usage.turn == 0 and b.last_in == null and b.lineage_users == 0 and b.file.users == 0);
    const event = all[all.len - 2].turn_incomplete;
    try t.expectEqualStrings("draft", event.text);
    try t.expectEqualStrings("thinking", event.reasoning);
    try t.expectEqualStrings("drop; attempt may have been billed; cost unknown", event.reason);
    try t.expectEqual(1, event.calls.len);
    try t.expectEqualStrings("waiting", event.calls[0].call_id);
    const bytes = try tmp.dir.readFileAlloc(t.io, "working/context.jsonl", a, .unlimited);
    try t.expectEqualStrings("", bytes);
    _ = try m.context.validateForTurn(a, bytes, &.{}, &.{}, null);
    var log: Io.Writer.Allocating = .init(a);
    try R.log(t.allocator, t.io, tmp.dir, &log.writer);
    var lines = std.mem.tokenizeScalar(u8, log.written(), '\n');
    _ = lines.next();
    _ = lines.next();
    const stored = (try std.json.parseFromSliceLeaky(m.EventNode, a, lines.next().?, .{})).kind.model_turn;
    try t.expect(stored.status == .incomplete and lines.next() == null);
    try t.expectEqualDeep(event.calls, stored.tool_calls);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "never", .{}));
}

test "done summarizes only committed failed or timed out calls across batches" {
    const success = complete(
        \\{"type":"function_call","name":"bash","call_id":"ok","arguments":"{\"command\":\"true\"}"}
    );
    const failed = complete(
        \\{"type":"function_call","name":"bash","call_id":"bad","arguments":"{\"command\":\"false\"}"},
        \\data: {"type":"function_call","name":"bash","call_id":"slow","arguments":"{\"command\":\"sleep 5\",\"timeout_s\":1}"}
    );
    const replies = [_][]const u8{ failed, success, complete("") };
    for (0..3) |start| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var trace: Trace = .{ .a = ar.allocator() };
        try exercise(&trace, tmp.dir, replies[start..], null);
        const done = trace.events.getLast().status.done;
        if (start == 0) {
            try t.expect(done.msg != null);
            try t.expectEqualStrings("Bash: 3 calls · 1 failed · 1 timed out · 0 cancelled", done.msg.?);
        } else try t.expect(done.msg == null);
    }
}

test "recovery updates the latest launch after git switch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const common = try a.print("{s}/.git", .{cwd});
    const dir = try tmp.dir.createDirPathOpen(t.io, "session", .{});
    defer dir.close(t.io);
    const opts: R.Options = .{
        .model = "offline",
        .session_id = "session",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    const init = try std.process.run(a, t.io, .{
        .argv = &.{ "git", "init", "-q", "-b", "first", cwd },
        .environ_map = &env,
    });
    try t.expect(init.term.success());
    {
        var r = try R.init(t.allocator, t.io, dir, &env, cwd, opts, false, .{});
        defer r.deinit();
        try t.expectEqualStrings("first", r.session.meta.git_branch);
        try t.expectEqualStrings(cwd, r.session.meta.git_worktree);
        try t.expectEqualStrings(common, r.session.meta.git_common_dir);
    }
    for ([_][]const []const u8{
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-q", "--allow-empty", "-m", "initial" },
        &.{ "git", "switch", "-q", "-c", "topic" },
        &.{ "git", "tag", "topic" },
    }) |argv| {
        const result = try std.process.run(a, t.io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .environ_map = &env });
        try t.expect(result.term.success());
    }
    var resumed = try R.init(t.allocator, t.io, dir, &env, cwd, opts, true, .{});
    resumed.deinit();
    const saved = (try R.inventory.read(a, t.io, dir)).meta.?;
    try t.expectEqualStrings("topic", saved.git_branch);
    try t.expectEqualStrings(cwd, saved.git_worktree);
    try t.expectEqualStrings(common, saved.git_common_dir);
}

test "only explicit idle ack unlocks a recovered session; refusals do not flash working" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var base = std.process.Environ.Map.init(a);
    const opts: R.Options = .{
        .model = "offline",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    {
        var r = try R.init(t.allocator, t.io, tmp.dir, &base, "/", opts, false, .{});
        defer r.deinit();
        try r.session.markIntent(try r.session.begin(a, .human), .{
            .call_id = "crash",
            .command = "touch unknown",
            .cwd = "/",
        });
    }
    var trace: Trace = .{ .a = a };
    var r = try R.init(t.allocator, t.io, tmp.dir, &base, "/", opts, true, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    const before = try tmp.dir.statFile(t.io, "meta.json", .{});
    try t.expectError(error.InvalidCommand, R.control("/ack-effects now"));
    try t.expectError(error.InvalidCommand, R.control("/ack-effects\tforce"));
    for ([_][]const u8{ "/rewind root", "/branch new", "/clear", "/segment" }) |line| {
        try r.post((try R.control(line)).?);
        try t.expectError(error.EffectsUnknown, r.drainCommands());
    }
    try t.expectError(error.EffectsUnknown, r.run(.human, "no"));
    try t.expectEqual(0, trace.events.items.len);
    try t.expectEqual(before.inode, (try tmp.dir.statFile(t.io, "meta.json", .{})).inode);
    r.link.previous = try t.allocator.dupe(u8, "old-prefix");
    try r.post((try R.control("/ack-effects")).?);
    try r.drainCommands();
    try t.expect(r.link.previous == null and r.session.meta.intents.len == 0);
    try t.expectEqual(2, trace.events.items.len);
    const resolved = trace.events.items[0].effects_resolved;
    try t.expectEqualStrings("main", resolved.branch);
    try t.expectEqual(m.NodeId.root, resolved.head);
    try t.expectEqual(1, resolved.cleared);
    try t.expect(trace.events.items[1].status == .idle);
    try r.post(.ack_effects);
    try r.drainCommands();
    try t.expect(trace.events.getLast() == .diagnostic);
    try r.post(.clear);
    try r.drainCommands();
    const all = trace.events.items;
    try t.expectEqual(m.Action.clear, all[all.len - 2].reconciled.action);
    try t.expect(trace.events.getLast().status == .idle);
    for (all) |event| try t.expect(event != .interrupted);
}

test "an edit stales only its own measurement across dispatch, commit, resume, rewind and clear" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var trace: Trace = .{ .a = a };
    const before = complete(
        \\{"type":"function_call","name":"bash","call_id":"before","arguments":"{\"command\":\"true\"}"}
    );
    const draft = "{\"kind\":\"note\",\"text\":\"cut\"}";
    const edit = complete(
        \\{"type":"function_call","name":"bash","call_id":"edit","arguments":"{\"command\":\"printf '%s' '{\\\"kind\\\":\\\"note\\\",\\\"text\\\":\\\"cut\\\"}' > \\\"$HANU_CONTEXT_FILE\\\"\"}"}
    );
    const fresh =
        \\data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","name":"bash","call_id":"fresh","arguments":"{\"command\":\"true\"}"}],"usage":{"input_tokens":31,"input_tokens_details":{"cached_tokens":7},"output_tokens":4}}}
        \\
        \\
    ;
    try exercise(&trace, tmp.dir, &.{ before, edit, fresh, complete("") }, null);
    var reports: std.ArrayList(m.Budget) = .empty;
    var edits: std.ArrayList(m.EditSummary) = .empty;
    for (trace.events.items) |e| switch (e) {
        .budget => |b| try reports.append(a, b),
        .context_edited => |summary| try edits.append(a, summary),
        else => {},
    };
    try t.expectEqual(4, reports.items.len);
    try t.expectEqual(1, edits.items.len);
    const first, const stale, const measured, const last = reports.items[0..4].*;
    try t.expect(!first.last_stale);
    try t.expect(stale.last_stale);
    try t.expect(!measured.last_stale and !last.last_stale);
    try t.expectEqual(1, stale.lineage_users);
    try t.expectEqual(0, stale.file.users);
    try t.expectEqual(1, stale.file.notes);
    try t.expectEqual(3, stale.file.rows);
    try t.expectEqualDeep(m.EditSummary{
        .before_bytes = first.file.bytes,
        .before_rows = 3,
        .after_bytes = draft.len,
        .after_rows = 1,
        .after_notes = 1,
        .users_removed = 1,
    }, edits.items[0]);
    try t.expectEqual(3, trace.dispatches.items.len);
    const live = trace.dispatches.items[2];
    try t.expect(!live.last_stale);
    try t.expectEqualDeep(stale.file, live.file);
    try t.expectEqualDeep(measured.usage, live.usage);
    try t.expect(live.last_in == 31 and live.last_cached == 7 and live.last_out == 4);
    try t.expect(measured.usage.input == 33 and measured.usage.cached == 7 and measured.usage.output == 8 and measured.usage.turn == 3);

    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: R.Options = .{
        .model = "local",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    var r = try R.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    try t.expectEqualDeep(last, r.budget);
    try t.expectEqual(last.file.bytes, (try tmp.dir.statFile(t.io, "working/context.jsonl", .{})).size);
    const nodes = r.session.tree().nodes;
    try t.expectEqualDeep(edits.items[0], try r.session.editSummary(nodes[4].id));
    const old_receipt = nodes[6].kind.tool_exec.head_tail_output;
    try t.expect(std.mem.startsWith(u8, old_receipt, try a.print("\n[meter last_in=(pre-edit)/? last_cached=? file={d}/8388608 ", .{draft.len})));
    const receipt = nodes[8].kind.tool_exec.head_tail_output;
    try t.expect(std.mem.startsWith(u8, receipt, try a.print("\n[meter last_in=31/? last_cached=7 file={d}/8388608 total=33/7/8 cost=? turn=3 ", .{stale.file.bytes})));
    try r.post(.{ .rewind = nodes[6].id });
    try r.drainCommands();
    try t.expectEqualDeep(stale, r.budget);
    try r.post(.{ .rewind = nodes[3].id });
    try r.drainCommands();
    try t.expectEqualDeep(first, r.budget);
    try r.post(.clear);
    try r.drainCommands();
    try t.expectEqualDeep(m.Budget{}, r.budget);
}

test "turn files span all Bash batches and follow the last published head including incomplete turns" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = complete(
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"echo first > turn.txt\"}"}
    );
    const second = complete(
        \\{"type":"function_call","name":"bash","call_id":"two","arguments":"{\"command\":\"echo second >> turn.txt\"}"}
    );
    for ([_]?anyerror{ null, error.ProviderFailed, error.Canceled }) |failure| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const git = try std.process.run(a, t.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .dir = tmp.dir } });
        try t.expect(git.term.success());
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/info/exclude", .data = "*\n!turn.txt\n" });
        const cancel = failure != null and failure.? == error.Canceled;
        var trace: Trace = .{ .a = a, .watch_files = true, .interactive = cancel, .stop_at = if (cancel) .tool_ready else null };
        try exercise(&trace, tmp.dir, &.{ first, second, if (failure != null) sealed else complete("") }, failure);
        try t.expectEqual(1, trace.file_reports.items.len);
        const files = trace.file_reports.items[0];
        try t.expectEqual(trace.published.?, files.head);
        try t.expectEqual(.ok, files.state);
        try t.expectEqual(1, files.files.len);
        try t.expectEqualStrings("turn.txt", files.files[0].path);
        try t.expectEqual(2, files.files[0].added.?);
    }
}

const DeadlinePeer = struct {
    const Case = enum { no_headers, silent, close, pings, partial, cap, hard, soft };
    requests: usize = 0,

    fn charged(ptr: *anyopaque, meter: m.MeterSnapshot, _: ?R.ServedModel) void {
        const trace: *Trace = @ptrCast(@alignCast(ptr));
        trace.charges.append(trace.a, meter.cost_microusd) catch unreachable;
    }

    fn reply(self: *DeadlinePeer, listener: *Io.net.Server, scenario: Case) !void {
        const io = t.io;
        for (0..2) |attempt| {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var in: [65536]u8 = undefined;
            var out: [512]u8 = undefined;
            var reader = stream.reader(io, &in);
            var writer = stream.writer(io, &out);
            const w = &writer.interface;
            var http = std.http.Server.init(&reader.interface, w);
            var req = try http.receiveHead();
            const ws = req.upgradeRequested() == .websocket;
            if (!ws) _ = try req.readerExpectNone(&.{}).discardRemaining();
            if (attempt == 0 and scenario == .no_headers) {
                // A stalled upgrade has not received a model request.
                if (!ws) self.requests += 1;
                try t.expectError(error.EndOfStream, reader.interface.takeByte());
                continue;
            }
            if (ws) {
                var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
                try w.flush();
                _ = try socket.readSmallMessage();
            }
            self.requests += 1;
            if (attempt == 0 and scenario == .close) {
                if (ws) try w.writeAll("\x88\x02\x03\xf3"); // 1011
                try w.flush();
                continue;
            }
            if (!ws) try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
            try w.flush();
            if (attempt != 0 or scenario == .partial) {
                const data = if (attempt != 0) completedPacket("") else
                    \\{"type":"response.output_text.delta","delta":"draft"}
                ;
                if (ws) try w.writeAll(&.{ 0x81, @intCast(data.len) }) else try w.writeAll("data: ");
                try w.writeAll(data);
                if (!ws) try w.writeAll("\n\n");
                try w.flush();
                continue;
            }
            if (scenario == .cap) {
                // Ping until the client gives up, long past its limit on a slow machine.
                for (0..100) |_| {
                    w.writeAll(if (ws) "\x89\x00" else ": ping\n\n") catch break;
                    w.flush() catch break;
                    if (ws) reader.interface.discardAll(6) catch break; // masked Pong
                    try io.sleep(.fromMilliseconds(90), .awake);
                } else return error.PingsExtendedSilence;
                return; // no retry may follow
            }
            if (scenario == .pings) for (0..3) |_| {
                try io.sleep(.fromMilliseconds(90), .awake);
                try w.writeAll(if (ws) "\x89\x00" else ": ping\n\n");
                try w.flush();
                if (ws) try reader.interface.discardAll(6); // masked Pong
            };
            try t.expectError(error.EndOfStream, reader.interface.takeByte());
        }
    }

    fn check(ws: bool, scenario: Case, retry: bool) anyerror!void {
        errdefer std.debug.print("ws={} scenario={s} retry={}\n", .{ ws, @tagName(scenario), retry });
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        const limited = scenario == .hard or scenario == .soft;
        const opts: R.Options = .{
            .model = "local",
            .session_id = "s",
            .link = .{
                .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
                .key = "fixture",
                .mode = if (ws) .ws else .sse,
                // Only the deadline under test is short, and it also covers a retry on a slow machine.
                .open_timeout_ms = if (ws and scenario == .no_headers) 3000 else 60_000,
                .idle_timeout_ms = switch (scenario) {
                    .close, .partial, .cap => 60_000,
                    else => 3000,
                },
                .silence_timeout_ms = if (scenario == .cap) 450 else 60_000,
                .policy = .{ .max_attempts = 2, .retry_on_midstream_drop = retry, .initial_delay_ms = 0 },
            },
            .price = .{ .input = m.Price.scale, .output = m.Price.scale },
            .limits = .{ .max_cost_microusd = if (limited) 100 else null, .hard = scenario == .hard },
        };
        var trace: Trace = .{ .a = a };
        const env = std.process.Environ.Map.init(a);
        var r = try R.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{ .ptr = &trace, .receive = Trace.observe, .charged = charged });
        defer r.deinit();
        trace.runtime = &r;
        var server: DeadlinePeer = .{};
        var peer = try t.io.concurrent(reply, .{ &server, &listener, scenario });
        const result = r.run(.human, "go");
        peer.cancel(t.io) catch |err| if (err != error.Canceled) return err;
        const upgrade = ws and scenario == .no_headers;
        const success = upgrade or (retry and scenario != .hard and scenario != .cap);
        const expected: []const ?u64 = if (upgrade) &.{3} else if (success) &.{ null, 3 } else &.{null};
        try t.expectEqual(expected.len, server.requests);
        try t.expectEqualSlices(?u64, expected, trace.charges.items);
        try t.expectEqual(@as(?u64, if (upgrade) 3 else null), r.spend.cost_microusd);
        try t.expectEqual(@intFromBool(success), r.spend.turns);
        if (success) try result else try t.expectError(if (scenario == .hard) error.LimitReached else error.ProviderFailed, result);
        var notices: usize = 0;
        var limits: usize = 0;
        for (trace.events.items) |event| switch (event) {
            .retrying, .turn_incomplete => {
                const reason = if (event == .retrying) event.retrying.reason else event.turn_incomplete.reason;
                try t.expectEqual(success or scenario == .hard, event == .retrying);
                try t.expect(std.mem.find(u8, reason, if (upgrade) "WebSocket upgrade timed out" else if (scenario == .cap) "has been billed" else "may have been billed") != null);
                notices += 1;
            },
            .limit => |l| {
                try t.expect(l.kind == .cost and !l.known and l.hard == opts.limits.hard);
                limits += 1;
            },
            else => {},
        };
        try t.expectEqual(1, notices);
        try t.expectEqual(@intFromBool(limited), limits);
    }
};

test "provider deadline matrix: retries, notices and charges on both transports" {
    var jobs: std.ArrayList(Io.Future(anyerror!void)) = .empty;
    defer jobs.deinit(t.allocator);
    try jobs.ensureTotalCapacity(t.allocator, 4 * std.enums.values(DeadlinePeer.Case).len);
    defer for (jobs.items) |*job| job.cancel(t.io) catch {};
    for ([_]bool{ true, false }) |ws| for (std.enums.values(DeadlinePeer.Case)) |scenario| {
        for ([_]bool{ true, false }) |retry| {
            jobs.appendAssumeCapacity(try t.io.concurrent(DeadlinePeer.check, .{ ws, scenario, retry }));
            if (scenario == .hard or scenario == .soft) break;
        }
    };
    var result: anyerror!void = {};
    for (jobs.items) |*job| job.await(t.io) catch |err| {
        result = err;
    };
    return result;
}

test "interactive interruption keeps only public text and parks steering even with pending background work" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const opts: R.Options = .{ .model = "local", .session_id = "s", .interactive = true, .identity = .{ .role = .advisor }, .link = .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "fixture",
        .mode = .sse,
    } };
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: Trace = .{ .a = a, .stop_at = .tool_ready, .park = true };
    var r = try R.init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    trace.runtime = &r;
    try R.testWatches(&r, &.{"sleep 60"});
    r.armed = true;
    const old = r.session.tree().nodes.len;
    var peer = try t.io.concurrent(serve, .{ &listener, &.{sealed}, true });
    defer peer.cancel(t.io) catch {};
    try t.expectError(error.Canceled, r.run(.human, "go"));
    try peer.await(t.io);
    try r.drainCommands();
    const nodes = r.session.tree().nodes[old..];
    try t.expectEqual(2, nodes.len);
    try t.expectEqualStrings("go", nodes[0].kind.user_message.text);
    try t.expectEqualDeep(m.ModelTurn{
        .model = "local",
        .effort = .medium,
        .assistant_text = "draft",
        .status = .interrupted,
        .route_key = r.currentRouteKey(),
        .effective_prompt_hash = r.currentPromptHash(),
        .run_purpose = .normal,
    }, nodes[1].kind.model_turn);
    try t.expectEqual(nodes[1].id, r.session.meta.head);
    try t.expect(!r.session.active and !r.armed and r.held and r.steered == 1);
    try t.expectEqual(1, r.session.meta.pending_bg.len);
    try t.expectEqual(0, r.spend.turns);
    try t.expect(r.spend.cost_microusd == null);
    const calls = try trace.interruption();
    var rolled_back = false;
    for (trace.events.items) |event| switch (event) {
        .rollback => rolled_back = true,
        .published => try t.expect(rolled_back),
        .interrupted => try t.expectEqualStrings("draft", event.interrupted.answer.?),
        else => {},
    };
    try t.expectEqual(trace.published.?, nodes[1].id);
    try t.expectEqual(1, calls.len);
    try t.expectEqual(.not_started, calls[0].state);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "never", .{}));
}

/// Read one request, send `reply` and close. The body belongs to the caller.
fn exchange(listener: *Io.net.Server, a: A, reply: []const u8) ![]const u8 {
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [8192]u8 = undefined;
    var out: [1024]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var req = try server.receiveHead();
    const body = try req.readerExpectNone(&.{}).allocRemaining(a, .limited(24 * 1024 * 1024));
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    try writer.interface.writeAll(reply);
    try writer.interface.flush();
    return body;
}

/// `-` for a measurement, and any other text as it is.
fn amount(text: []const u8) []const u8 {
    if (std.mem.eql(u8, text, "unknown")) return "-";
    _ = std.fmt.parseFloat(f64, std.mem.cutSuffix(u8, text, " GiB") orelse return text) catch return text;
    return "-";
}

/// `second` must be `first` with the input `expected`, where a background notice has `-` for each amount of memory.
fn expectRequest(a: A, first: []const u8, second: []const u8, expected: []const u8) !void {
    var want = try std.json.parseFromSliceLeaky(std.json.Value, a, first, .{});
    var got = try std.json.parseFromSliceLeaky(std.json.Value, a, second, .{});
    for (got.object.get("input").?.array.items) |*item| {
        const role = item.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "developer")) continue;
        const content = item.object.getPtr("content").?;
        const before, const rest = std.mem.cut(u8, content.string, "\nmemory: ").?;
        const available, const tail = std.mem.cut(u8, rest, " available of ").?;
        const total, const after = std.mem.cut(u8, tail, "\n").?;
        content.* = .{ .string = try a.print("{s}\nmemory: {s} available of {s}\n{s}", .{ before, amount(available), amount(total), after }) };
    }
    want.object.getPtr("input").?.* = try std.json.parseFromSliceLeaky(std.json.Value, a, expected, .{});
    try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, want, .{}), try std.json.Stringify.valueAlloc(a, got, .{}));
}

test "a cancel at join keeps the response: completed calls get results, a failed one keeps its text, another command drops it" {
    const Race = struct {
        r: *R = undefined,
        exit: bool = false,
        command: ?R.Command = .cancel,
        requests: usize = 0,
        fn cancel(ptr: *anyopaque, _: m.MeterSnapshot, _: ?R.ServedModel) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const cmd = self.command orelse return;
            self.command = null;
            self.r.exiting.store(self.exit, .release);
            @import("controls.zig").Controls(R).command(self.r, cmd) catch unreachable;
        }
        fn receive(ptr: *anyopaque, e: R.Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .connecting) self.requests += 1;
        }
    };
    const done = complete(
        \\{"type":"reasoning","id":"rs","encrypted_content":"cipher"},
        \\data: {"type":"message","role":"assistant","content":[{"type":"output_text","text":"final"}]},
        \\data: {"type":"function_call","name":"bash","call_id":"x","arguments":"{\"command\":\"touch never\"}"}
    );
    for ([_][]const u8{
        done, sealed,
        complete(
            \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"  "}]}
        ),
        done, done,
    }, 0..) |reply, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        const opts: R.Options = .{ .model = "local", .session_id = "s", .interactive = true, .link = .{
            .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
            .key = "fixture",
            .mode = .sse,
        } };
        var race: Race = .{ .exit = i == 3, .command = if (i == 4) .segment else .cancel };
        const env = std.process.Environ.Map.init(a);
        var r = try R.init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{ .ptr = &race, .charged = Race.cancel, .receive = Race.receive });
        defer r.deinit();
        race.r = &r;
        var peer = try t.io.concurrent(exchange, .{ &listener, a, reply });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.Canceled, r.run(.human, "go"));
        const first = try peer.await(t.io);
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "never", .{}));
        try t.expectEqual(1, race.requests);
        try t.expectEqual(@intFromBool(i != 1), r.spend.turns);
        try t.expectEqual(@as(u64, if (i == 1) 0 else 2), r.spend.output);
        try t.expectEqual(@intFromBool(i != 1 and i != 4), r.budget.usage.turn);
        var output: []const u8 = "";
        {
            const nodes = r.session.tree().nodes;
            try t.expectEqual(([_]usize{ 4, 3, 3, 4, 1 })[i], nodes.len);
            try t.expectEqual(nodes[nodes.len - 1].id, r.session.meta.head);
            if (nodes.len > 1) {
                try t.expectEqualStrings("go", nodes[1].kind.user_message.text);
                try t.expectEqual(i == 1, nodes[2].kind.model_turn.status == .interrupted);
            }
            if (nodes.len > 3) {
                try t.expectEqual(1, nodes[2].kind.model_turn.opaque_blobs.len);
                try t.expect(nodes[3].kind.tool_exec.neverStarted());
                output = try a.dupe(u8, nodes[3].kind.tool_exec.head_tail_output);
            }
        }
        r.exiting.store(false, .release);
        var next = try t.io.concurrent(exchange, .{ &listener, a, complete("") });
        defer _ = next.cancel(t.io) catch {};
        try r.run(.human, "next");
        try t.expectEqual(2, race.requests);
        try expectRequest(a, first, try next.await(t.io), switch (i) {
            1 =>
            \\[{"role":"user","content":"go"},{"role":"assistant","content":"draft\n\n[The user interrupted this response here.]"},{"role":"user","content":"next"}]
            ,
            2 =>
            \\[{"role":"user","content":"go"},{"role":"assistant","content":"  "},{"role":"user","content":"next"}]
            ,
            4 =>
            \\[{"role":"user","content":"next"}]
            ,
            else => try a.print(
                \\[{{"role":"user","content":"go"}},{{"type":"reasoning","id":"rs","summary":[],"encrypted_content":"cipher"}},{{"role":"assistant","content":"final"}},{{"type":"function_call","call_id":"x","name":"bash","arguments":"{{\"command\":\"touch never\",\"timeout_s\":120}}"}},{{"type":"function_call_output","call_id":"x","output":{f}}},{{"role":"user","content":"next"}}]
            , .{std.json.fmt(output, .{})}),
        });
    }
}

/// Cancels the second of three calls at a chosen moment.
const CancelTwo = struct {
    r: *R = undefined,
    interactive: bool = true,
    advisor: bool = false,
    exit: bool = false,
    command: R.Command = .cancel,
    at: enum { launching, running, finished } = .running,
    /// Fail on the summary of the cancelled call.
    fail: bool = false,
    sent: bool = false,
    requests: usize = 0,
    started: usize = 0,
    summaries: usize = 0,
    code: ?u8 = null,
    calls: ?[3]m.CallState = null,
    planned: usize = 3,

    fn receive(ptr: *anyopaque, e: R.Report) !void {
        const s: *CancelTwo = @ptrCast(@alignCast(ptr));
        switch (e) {
            .connecting => s.requests += 1,
            .tool_started => |id| {
                s.started += 1;
                if (s.at != .launching or !std.mem.eql(u8, id, "two")) return;
                s.r.exiting.store(s.exit, .release);
                // The stop is set before the worker exists.
                try @import("controls.zig").Controls(R).command(s.r, s.command);
            },
            .tool_preview => |preview| {
                if (s.at != .running or s.sent or !std.mem.eql(u8, preview.id, "two")) return;
                s.sent = true;
                s.r.exiting.store(s.exit, .release);
                try s.r.post(s.command);
            },
            .tool_summary => |result| {
                s.summaries += 1;
                if (!std.mem.eql(u8, result.id, "two")) return;
                s.code = result.code;
                if (s.fail) return error.ObserverFailed;
            },
            .interrupted => |event| {
                try t.expectEqual(s.planned, event.calls.len);
                var states: [3]m.CallState = undefined;
                for (&states, event.calls[0..3]) |*state, call| state.* = call.state;
                s.calls = states;
            },
            else => {},
        }
    }

    /// The process exists. Let it finish, then let the cancel overtake its result.
    fn movable(ptr: *anyopaque, info: R.Movable) !void {
        const s: *CancelTwo = @ptrCast(@alignCast(ptr));
        if (s.at != .finished or info.token.ordinal != 2) return;
        while (true) {
            s.r.queue.mutex.lockUncancelable(t.io);
            const left = s.r.command_count;
            s.r.queue.mutex.unlock(t.io);
            if (left == 0) break;
            try t.io.sleep(.fromMilliseconds(1), .awake);
        }
        try s.r.post(s.command);
    }
};

fn threeCalls(a: A, one: []const u8, two: []const u8) ![]const u8 {
    return bashCalls(a, &.{ .{ "one", one }, .{ "two", two }, .{ "three", "touch never" } });
}

/// Each call is an ID and a command.
fn bashCalls(a: A, calls: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[");
    for (calls, 0..) |call, i| try out.print(a, "{s}{{\"type\":\"function_call\",\"name\":\"bash\",\"call_id\":\"{s}\",\"arguments\":\"{{\\\"command\\\":\\\"{s}\\\"}}\"}}", .{ if (i == 0) "" else ",", call[0], call[1] });
    try out.appendSlice(a, "],\"usage\":{\"input_tokens\":1,\"output_tokens\":2}}}\n\n");
    return out.items;
}

test "a cancel during call two of three keeps every call, and the next request carries their results" {
    // Case 3 also edits the context and stages a background task in the first call.
    const stage =
        \\echo junk >>"$HANU_CONTEXT_FILE"
        \\epoch=$(sed 's/.*"epoch":\([0-9]*\).*/\1/' "$HANU_TASK_STAGING")
        \\op='{"op":"watch","id":"bg-'$epoch'-1-1","command":"touch staged","timeout_s":60}'
        \\ops=$(sed "s/\"ops\":\[\]/\"ops\":[$op]/" "$HANU_TASK_STAGING")
        \\printf %s "$ops" >"$HANU_TASK_STAGING"
    ;
    for ([_]CancelTwo{
        .{}, // Esc
        .{ .exit = true }, // quitting, or a signal in the TUI
        .{ .interactive = false, .exit = true }, // a signal
        .{ .advisor = true },
        .{ .at = .launching },
        .{ .at = .launching, .interactive = false, .exit = true },
        .{ .at = .finished, .advisor = true },
        .{ .fail = true },
        .{ .command = .{ .rewind = .root } },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var stop = case;
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        var r = try R.init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
            .model = "local",
            .session_id = "s",
            .interactive = case.interactive,
            .identity = .{ .role = if (case.advisor) .advisor else .agent },
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse },
        }, false, .{ .ptr = &stop, .receive = CancelTwo.receive, .movable = CancelTwo.movable });
        defer r.deinit();
        stop.r = &r;
        try tmp.dir.writeFile(t.io, .{ .sub_path = "stage.sh", .data = stage });
        const one = if (i == 3) "bash stage.sh" else "true";
        const two = if (case.at == .finished) "echo busy" else "echo busy; sleep 30";
        const first = blk: {
            var peer = try t.io.concurrent(exchange, .{ &listener, a, try threeCalls(a, one, two) });
            defer _ = peer.cancel(t.io) catch {};
            try t.expectError(if (case.fail) error.ObserverFailed else error.Canceled, r.run(.human, "go"));
            break :blk try peer.await(t.io);
        };
        const two_state: m.CallState = switch (case.at) {
            .launching => .not_started,
            .running => .cancelled,
            .finished => .ok,
        };
        if (!case.fail) try t.expectEqualSlices(m.CallState, &.{ .ok, two_state, .not_started }, &stop.calls.?);
        try t.expect(stop.requests == 1 and stop.started == 2);
        try t.expect(r.spend.turns == 1 and r.spend.output == 2);
        // Every live card gets its result, so it matches the restored one.
        const cards: usize = if (!case.interactive or case.command == .rewind) 1 else if (case.fail) 2 else 3;
        try t.expectEqual(cards, stop.summaries);
        try t.expectEqual(@as(?u8, if (case.at == .finished) 0 else null), stop.code);
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "never", .{}));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "staged", .{}));
        try t.expect(!r.session.active and r.session.meta.intents.len == 0 and !r.session.unknown());
        try t.expect(r.session.meta.pending_bg.len == 0 and r.slots.ids.count() == 0);
        var outputs: [3][]const u8 = undefined;
        {
            const nodes = r.session.tree().nodes;
            if (case.command == .rewind) {
                try t.expectEqual(1, nodes.len);
            } else {
                try t.expectEqual(6, nodes.len); // no context edit
                try t.expectEqual(nodes[5].id, r.session.meta.head);
                try t.expectEqual(1, r.budget.lineage_users);
                try t.expect(nodes[1].kind == .user_message and nodes[2].kind.model_turn.status == .completed);
                for (nodes[3..], &outputs) |node, *output| output.* = try a.dupe(u8, node.kind.tool_exec.head_tail_output);
                try t.expect(!nodes[3].kind.tool_exec.cancelled and nodes[5].kind.tool_exec.neverStarted());
                try t.expectEqual(case.at == .launching, nodes[4].kind.tool_exec.neverStarted());
                try t.expectEqual(case.at != .finished, nodes[4].kind.tool_exec.cancelled);
            }
        }

        r.exiting.store(false, .release);
        var peer = try t.io.concurrent(exchange, .{ &listener, a, complete("") });
        defer _ = peer.cancel(t.io) catch {};
        try r.run(.human, "next");
        const second = try peer.await(t.io);
        try t.expectEqual(2, stop.requests);
        if (case.command == .rewind) {
            try expectRequest(a, first, second,
                \\[{"role":"user","content":"next"}]
            );
            continue;
        }
        try t.expectEqual(i == 3, std.mem.find(u8, outputs[0], "staged for batch publication") != null);
        try t.expectEqual(case.at == .running, std.mem.find(u8, outputs[1], "busy\n") != null and std.mem.find(u8, outputs[1], "\n[cancelled; it may have had side effects]\n[meter ") != null);
        for (outputs, 0..) |output, n| try t.expectEqual(n == 2, std.mem.endsWith(u8, output, "\n[cancelled: context edits and staged background tasks from this batch were not applied]"));
        const notice = if (case.advisor) try a.print("{{\"role\":\"developer\",\"content\":{f}}},", .{std.json.fmt("[background] running: 0\nmemory: - available of -\n" ++ m.feedback.host_caution, .{})}) else "";
        try expectRequest(a, first, second, try a.print(
            \\[{{"role":"user","content":"go"}},{{"type":"function_call","call_id":"one","name":"bash","arguments":"{{\"command\":\"{s}\",\"timeout_s\":120}}"}},{{"type":"function_call","call_id":"two","name":"bash","arguments":"{{\"command\":\"{s}\",\"timeout_s\":120}}"}},{{"type":"function_call","call_id":"three","name":"bash","arguments":"{{\"command\":\"touch never\",\"timeout_s\":120}}"}},{{"type":"function_call_output","call_id":"one","output":{f}}},{{"type":"function_call_output","call_id":"two","output":{f}}},{{"type":"function_call_output","call_id":"three","output":{f}}},{s}{{"role":"user","content":"next"}}]
        , .{ one, two, std.json.fmt(outputs[0], .{}), std.json.fmt(outputs[1], .{}), std.json.fmt(outputs[2], .{}), notice }));
    }
}

test "a cancel whose output does not fit the context keeps the turn with cut results" {
    const thirteen = comptime blk: {
        var list: [13][2][]const u8 = undefined;
        for (list[0..12], 'a'..) |*call, id| call.* = .{ &.{id}, "printf %04000d 7" };
        list[12] = .{ "two", "echo busy; sleep 30" };
        break :blk list;
    };
    // The 1 KiB tails of thirteen calls do not fit either: only the states stay.
    for ([_]bool{ false, true }) |many| {
        const calls: []const [2][]const u8 = if (many)
            &thirteen
        else
            &.{ .{ "one", "printf %040000d 7" }, .{ "two", "echo busy; sleep 30" }, .{ "three", "touch never" } };
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        var stop: CancelTwo = .{ .planned = calls.len };
        var r = try R.init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{
            .model = "local",
            .session_id = "s",
            .interactive = true,
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse },
        }, false, .{ .ptr = &stop, .receive = CancelTwo.receive });
        defer r.deinit();
        stop.r = &r;
        const payload = try a.alloc(u8, m.context.max_bytes - 12_000);
        @memset(payload, 'x');
        _ = try r.session.commit(try r.session.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = payload } }}, 0);
        var peer = try t.io.concurrent(exchange, .{ &listener, a, try bashCalls(a, calls) });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.Canceled, r.run(.human, "go"));
        _ = try peer.await(t.io);
        try t.expect(r.session.meta.intents.len == 0 and !r.session.unknown());
        const nodes = r.session.tree().nodes;
        try t.expectEqual(4 + calls.len, nodes.len);
        for (nodes[4..], calls) |node, call| {
            const tool = node.kind.tool_exec;
            const text = tool.head_tail_output;
            if (std.mem.eql(u8, call[0], "three")) {
                try t.expect(tool.neverStarted());
            } else if (!many) {
                try t.expect(text.len < 1100);
                if (tool.cancelled) try t.expect(std.mem.find(u8, text, "busy\n") != null) else {
                    try t.expect(std.mem.startsWith(u8, text, "[output cut: the context is full]\n0"));
                    try t.expect(std.mem.find(u8, text, "7\n[meter ") != null);
                }
            } else {
                const state = if (tool.cancelled) m.ToolExec.stopped ++ "\n[meter " else "[meter ";
                try t.expect(std.mem.startsWith(u8, text, try a.print("[output cut: the context is full]\n{s}", .{state})));
                try t.expect(std.mem.find(u8, text, if (tool.cancelled) " result=cancelled" else " result=exit:0") != null);
            }
        }
    }
}

test "interruption resets a live WS chain and replays the full history without measuring the partial" {
    const Peer = struct {
        fn run(listener: *Io.net.Server, a: A) !void {
            for ([_]bool{ false, true }) |replay| {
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
                const body = (try socket.readSmallMessage()).data;
                const obj = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
                try t.expect(!obj.contains("previous_response_id"));
                if (replay) {
                    try t.expectEqualStrings(
                        \\[{"role":"user","content":"A"},{"role":"assistant","content":"one"},{"role":"user","content":"B"},{"role":"assistant","content":"part\n\n[The user interrupted this response here.]"},{"role":"user","content":"continue"}]
                    , try std.json.Stringify.valueAlloc(a, obj.get("input").?, .{}));
                    try socket.writeMessage(completedPacket(""), .text);
                    return;
                }
                try socket.writeMessage(
                    \\{"type":"response.completed","response":{"id":"prefix","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"one"}]}],"usage":{"input_tokens":90,"output_tokens":2}}}
                , .text);
                const second = (try socket.readSmallMessage()).data;
                try t.expect(std.mem.find(u8, second, "\"previous_response_id\":\"prefix\"") != null);
                try socket.writeMessage(
                    \\{"type":"response.output_text.delta","delta":"part"}
                , .text);
                try t.expectError(error.EndOfStream, reader.interface.takeByte());
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const opts: R.Options = .{ .model = "local", .session_id = "s", .interactive = true, .context_window = 300, .context_budget = 60, .link = .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "fixture",
        .mode = .ws,
        .idle_timeout_ms = 3000,
        .policy = .{ .max_attempts = 1 },
    } };
    const env = std.process.Environ.Map.init(a);
    var trace: Trace = .{ .a = a };
    var r = try R.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    trace.runtime = &r;
    var peer = try t.io.concurrent(Peer.run, .{ &listener, a });
    defer peer.cancel(t.io) catch {};
    try r.run(.human, "A");
    var expected = r.budget;
    trace.stop_at = .text;
    try t.expectError(error.Canceled, r.run(.human, "B"));
    try t.expect(r.link.previous == null);
    expected.file = r.budget.file;
    expected.lineage_users += 1;
    try t.expectEqualDeep(expected, r.budget);
    try t.expectEqual(150, r.budget.softPercent().?);
    try r.run(.human, "continue");
    try peer.await(t.io);
}

test "interruption commit failure releases the Guard and preserves the earlier batch on recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const first = complete(
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    );
    var trace: Trace = .{ .a = ar.allocator(), .stop_at = .tool_ready, .interactive = true, .fail_commit = true };
    try exercise(&trace, tmp.dir, &.{ first, sealed }, error.NoSpaceLeft);
    const S = @import("hanu_store");
    try S.verify(t.allocator, t.io, tmp.dir);
    const meta = try S.readMeta(trace.a, t.io, tmp.dir);
    try t.expectEqual(trace.published.?, meta.head);
    try t.expectEqual(1, meta.usage.turn);
}
