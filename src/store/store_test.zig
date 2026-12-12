const std = @import("std");
const t = std.testing;
const m = @import("hanu_model");
const S = @import("session.zig");
const fs = @import("files.zig");
fn init() m.SessionInit {
    return .{ .initial_shell = .{ .cwd = "/" }, .model = "local", .prompt_hash = m.BlobHash.of("prompt"), .base_env_hash = m.BlobHash.of("base") };
}
const note = "{\"kind\":\"note\",\"text\":\"summary\"}\n";
const turn = [_]m.NodeKind{ .{ .user_message = .{ .text = "hello" } }, .{ .model_turn = .{ .assistant_text = "world" } } };
test "valid edit before new nodes, stable branch head, torn tail repaired after validation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var head: m.NodeId = undefined;
    var end: u64 = 0;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        try t.expectError(error.WouldBlock, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
        const stale = try s.begin(a);
        const old = try s.draftPath(a, stale);
        const g = try s.begin(a);
        try t.expectError(error.StaleTurn, s.commit(stale, &turn, 0));
        try tmp.dir.writeFile(t.io, .{ .sub_path = old, .data = "late garbage" });
        // Simulate an editor replacing the visible file, not just writing through a symlink.
        try fs.atomic(t.io, s.working, "context.jsonl", note);
        const result = try s.commit(g, &turn, 3);
        head = result.head;
        try t.expect(result.diagnostic == null and s.tree().nodes[1].kind == .context_edit);
        try t.expectEqualStrings(note, try s.getBlob(a, s.tree().nodes[1].kind.context_edit.snapshot_blob));
        try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, note));
        const b = try s.putBlob(note);
        try t.expect(b.eql(s.tree().nodes[1].kind.context_edit.snapshot_blob));
        try s.selectHead("alternate", .root, null);
        end = try s.journal.length(t.io);
        try s.journal.writePositionalAll(t.io, "{\"half", end);
    }
    {
        var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
        defer s.close();
        try t.expectEqual(end, try s.journal.length(t.io));
        try t.expectEqual(m.NodeId.root, s.meta.head);
        try t.expectEqualStrings("alternate", s.meta.branch);
        try t.expectEqualStrings("", (try s.snapshot(a)).bytes);
        try s.selectHead("main", head, null);
        try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, note));
    }
    try t.expectError(error.BaseEnvironmentMismatch, S.recover(t.allocator, t.io, tmp.dir, m.BlobHash.of("changed")));
}
test "invalid, oversized and unauthorized drafts never replace the closed baseline" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, init());
    defer s.close();
    const h = try s.putBlob("not authorized by any ancestor");
    for ([_][]const u8{ "{broken", try a.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}", .{h.hex()}) }) |bad| {
        const g = try s.begin(a);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = bad });
        const result = try s.commit(g, &turn, 0);
        try t.expect(result.diagnostic != null);
        try t.expectEqualStrings(bad, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        try m.context.validateWorkingContext(a, (try s.snapshot(a)).bytes, &.{});
    }
    const g = try s.begin(a);
    const f = try tmp.dir.openFile(t.io, try s.draftPath(a, g), .{ .mode = .write_only });
    defer f.close(t.io);
    try f.setLength(t.io, m.context.max_bytes + 1);
    try t.expectEqualStrings("ContextTooLarge", (try s.commit(g, &turn, 0)).diagnostic.?);
    try t.expectEqual(m.context.max_bytes, (try s.working.statFile(t.io, "context.jsonl.rejected", .{})).size);
}
test "unpublished complete batch is not the head; pending intent means effects unknown" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        const g = try s.begin(a);
        try s.markIntent(g, .{ .call_id = "x" });
        try t.expectError(error.EffectsUnknown, s.markIntent(g, .{ .call_id = "x" }));
        const prior = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        _ = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "true" } }} } }, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0 } } }, 0);
        // Disk image at the log-sync / head-publication boundary.
        try fs.atomic(t.io, s.dir, "meta.json", prior);
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    try t.expectEqual(m.NodeId.root, s.meta.head);
    try t.expectEqualStrings("x", s.meta.intents[0]);
    try t.expectError(error.EffectsUnknown, s.begin(a));
}
test "complete corruption, invalid parents, missing or altered blobs fail closed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var h: m.BlobHash = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        h = try s.putBlob("private");
        const g = try s.begin(a);
        _ = try s.commit(g, &.{.{ .model_turn = .{ .opaque_blobs = &.{h} } }}, 0);
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const corrupt = try a.dupe(u8, journal);
    const at = std.mem.find(u8, corrupt, "local").?;
    corrupt[at] = 'x';
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}torn", .{corrupt}) });
    try t.expectError(error.RecordHashMismatch, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
    try t.expectEqual(journal.len + 4, (try tmp.dir.statFile(t.io, "session.jsonl", .{})).size);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = journal });
    const path = try a.print("blobs/{s}", .{h.hex()});
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "corrupt" });
    try t.expectError(error.BlobMismatch, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
    try tmp.dir.deleteFile(t.io, path);
    try t.expectError(error.FileNotFound, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
    const bad = [_]m.EventNode{.{ .id = .root, .parent_id = .root, .kind = .{ .session_init = init() } }};
    const bytes = try std.json.Stringify.valueAlloc(a, bad, .{});
    const record = try a.print("{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ m.BlobHash.of(bytes).hex(), bytes });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = record });
    try t.expectError(error.InvalidNode, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
}

test "a closed draft cannot steal the call ID of the about-to-be-published batch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, init());
    defer s.close();
    const g = try s.begin(a);
    try s.markIntent(g, .{ .call_id = "live" });
    const collision = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"live\",\"args\":{\"command\":\"true\"}}]}\n{\"kind\":\"tool_output\",\"call_id\":\"live\",\"output\":\"stale\"}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = collision });
    const result = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "live", .args = .{ .command = "true" } }} } }, .{ .tool_exec = .{ .call_id = "live", .exit_code = 0 } } }, 0);
    try t.expectEqualStrings("DuplicateCall", result.diagnostic.?);
    try t.expectEqualStrings(collision, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
    try t.expectEqual(@as(usize, 0), s.meta.intents.len);
}

test "telemetry travels with the published head and rebuilds old-format meta on recovery" {
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, d.dir, init());
        defer s.close();
        try s.setStatus(.working);
        const g = try s.begin(a);
        _ = try s.commit(g, &.{.{ .model_turn = .{ .assistant_text = "ok", .usage = .{ .input = 5, .cached = 2, .output = 3 } } }}, 0);
        try t.expectEqualStrings("/", s.meta.cwd);
        try t.expectEqual(@as(u64, 1), s.meta.turn_count);
        try t.expectEqual(@as(u64, 2), s.meta.usage.cached);
        try t.expectEqual(.working, s.meta.status);
        const prior = try std.json.Stringify.valueAlloc(a, .{ .head = s.meta.head, .branches = s.meta.branches, .branch = s.meta.branch, .epoch = s.meta.epoch, .context_hash = s.meta.context_hash, .intents = s.meta.intents }, .{});
        try fs.atomic(t.io, s.dir, "meta.json", prior);
    }
    var r = try S.recover(t.allocator, t.io, d.dir, init().base_env_hash);
    defer r.close();
    try t.expectEqual(.idle, r.meta.status);
    try t.expectEqual(@as(u64, 1), r.meta.turn_count);
    try t.expectEqual(@as(u64, 3), r.meta.usage.output);
    try r.selectHead("main", .root, null);
    try t.expectEqual(@as(u64, 0), r.meta.turn_count);
}

test "selecting a head settles exactly the joined generation, never a recovered unknown effect" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var s = try S.create(t.allocator, t.io, d.dir, init());
    defer s.close();
    const g = try s.begin(a);
    try s.markIntent(g, .{ .call_id = "joined" });
    const bad = [_]m.ToolExec{.{ .call_id = "other" }};
    try t.expectError(error.MissingResult, s.selectHead("alt", .root, .{ .guard = g, .results = &bad }));
    try t.expectError(error.EffectsUnknown, s.selectHead("alt", .root, null));
    const joined = [_]m.ToolExec{.{ .call_id = "joined", .cancelled = true }};
    try s.selectHead("alt", .root, .{ .guard = g, .results = &joined });
    try t.expectEqual(@as(usize, 0), s.meta.intents.len);
    try t.expectEqual(0, s.meta.intent_details.len);
    try t.expectEqual(@as(usize, 1), s.tree().nodes.len);
    try t.expectError(error.StaleTurn, s.commit(g, &turn, 0));
}

test "fuzz multi-branch rewind and resume against independent parent and reference tables" {
    try t.fuzz({}, lineage, .{});
}
fn lineage(_: void, smith: *t.Smith) !void {
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var store = try S.create(t.allocator, t.io, d.dir, init());
    var open = true;
    defer if (open) store.close();
    const names = [_][]const u8{ "main", "a", "b", "c" };
    var refs = [_]?usize{ 0, null, null, null };
    var branch: usize = 0;
    var parents: [14]usize = undefined;
    var count: usize = 0;
    for (0..13) |step| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const op = if (step == 0) 0 else if (step == 1) 1 else if (step == 12) 3 else smith.valueRangeAtMost(u8, 0, 3);
        switch (op) {
            0 => {
                count += 1;
                parents[count] = refs[branch].?;
                const name = try a.print("node:{d}", .{count});
                _ = try store.commit(try store.begin(a), &.{.{ .model_turn = .{ .assistant_text = name, .usage = .{ .output = 1 } } }}, 0);
                refs[branch] = count;
            },
            1, 2 => {
                const dest = if (step == 1) 1 else smith.valueRangeAtMost(u8, 0, 3);
                const head = if (op == 1) refs[dest] orelse refs[branch].? else smith.valueRangeAtMost(u8, 0, @intCast(count));
                try store.selectHead(names[dest], @fromBackingInt(head), null);
                branch = dest;
                refs[dest] = head;
            },
            else => {
                store.close();
                open = false;
                store = try S.recover(t.allocator, t.io, d.dir, init().base_env_hash);
                open = true;
            },
        }
        for (names, refs) |name, ref| try t.expectEqual(if (ref) |v| @as(?m.NodeId, @fromBackingInt(v)) else null, store.branchHead(name));
        try t.expectEqualStrings(names[branch], store.meta.branch);
        try t.expectEqual(refs[branch].?, @backingInt(store.meta.head));
        var cur = refs[branch].?;
        var path: [14]usize = undefined;
        var depth: usize = 0;
        while (cur != 0) : (depth += 1) {
            path[depth] = cur;
            cur = parents[cur];
        }
        try t.expectEqual(depth, store.meta.usage.output);
        const bytes = try store.working.readFileAlloc(t.io, "context.jsonl", a, .limited(8192));
        try t.expectEqualStrings(bytes, (try store.snapshot(a)).bytes);
        var rows = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (depth != 0) {
            depth -= 1;
            const row = try std.json.parseFromSliceLeaky(m.context.Row, a, rows.next() orelse return error.MissingRow, .{});
            try t.expectEqualStrings(try a.print("node:{d}", .{path[depth]}), row.text.?);
        }
        try t.expect(rows.next() == null);
    }
}

test "the picker can revisit detached published ends but never adopt a synced unpublished batch" {
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var kept: m.NodeId = undefined;
    var hidden: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, d.dir, init());
        defer s.close();
        kept = (try s.commit(try s.begin(a), &turn, 0)).head;
        try s.selectHead("main", .root, null);
        const g = try s.begin(a);
        const published = try d.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        hidden = (try s.commit(g, &turn, 1)).head;
        try fs.atomic(t.io, s.dir, "meta.json", published);
    }
    for (0..2) |_| {
        var s = try S.recover(t.allocator, t.io, d.dir, init().base_env_hash);
        defer s.close();
        try t.expect(s.boundary(kept) and !s.boundary(hidden));
        try t.expectError(error.InvalidBranch, s.selectHead("bad", hidden, null));
        try s.selectHead("detached", kept, null);
        _ = try s.commit(try s.begin(a), &turn, 2);
        try t.expect(!s.boundary(hidden));
    }
}

test "final projection overflow rejects a valid draft; baseline overflow settles only a proven joined turn" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call: m.Call = .{ .call_id = "joined", .args = .{ .command = "pwd" } };
    const tool_turn = [_]m.NodeKind{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = .{ .call_id = call.call_id, .exit_code = 0, .head_tail_output = "joined" } } };
    const payload = try a.alloc(u8, m.context.max_bytes - 80);
    @memset(payload, 'x');
    var head: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        const g = try s.begin(a);
        const draft = try a.print("{{\"kind\":\"note\",\"text\":\"{s}\"}}\n", .{payload});
        try m.context.validateWorkingContext(a, draft, &.{});
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = draft });
        try s.markIntent(g, .{ .call_id = call.call_id });
        const pass = try s.commit(g, &tool_turn, 1);
        try t.expectEqualStrings("ContextTooLarge", pass.diagnostic.?);
        try t.expectEqualStrings(draft, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        try t.expect(s.nodes.items.len == 3 and s.nodes.items[1].kind == .model_turn);
        try t.expect(std.mem.find(u8, (try s.snapshot(a)).bytes, "context edit rejected: ContextTooLarge") != null);
        try s.selectHead("big", .root, null);
        head = (try s.commit(try s.begin(a), &.{.{ .model_turn = .{ .assistant_text = payload } }}, 2)).head;
        const before = try s.begin(a);
        const len = s.nodes.items.len;
        const ends = s.ends.items.len;
        const journal = try s.journal.length(t.io);
        try t.expectError(error.MissingIntent, s.commit(before, &.{ .{ .model_turn = tool_turn[0].model_turn }, .{ .tool_exec = .{ .cancelled = true, .call_id = call.call_id } } }, 2));
        try s.markIntent(before, .{ .call_id = call.call_id });
        try t.expectError(error.ContextTooLarge, s.commit(before, &tool_turn, 3));
        try t.expect(s.usable and !s.active and s.meta.intents.len == 0 and s.nodes.items.len == len and s.ends.items.len == ends);
        try t.expectEqual(head, s.meta.head);
        try t.expectEqual(journal, try s.journal.length(t.io));
        try t.expectEqualStrings(before.snapshot.bytes, try s.working.readFileAlloc(t.io, "context.jsonl", a, .unlimited));
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    try t.expectEqual(head, (try s.begin(a)).pre_head);
    try s.selectHead("main", .root, null);
    _ = try s.commit(try s.begin(a), &turn, 4);
}

test "crash before any joined receipt does not settle a durable intent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        try s.markIntent(try s.begin(a), .{ .call_id = "unjoined" });
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    try t.expectError(error.EffectsUnknown, s.begin(a));
    try t.expectEqualStrings("unjoined", s.meta.intents[0]);
}

test "durable intent details bound both fields at UTF-8 boundaries" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const globes: [1024][4]u8 = @splat("🌐".*);
    const chars: [1500][3]u8 = @splat("界".*);
    const exact = std.mem.asBytes(&globes);
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        const g = try s.begin(a);
        try s.markIntent(g, .{ .call_id = "cut", .command = std.mem.asBytes(&chars), .cwd = try a.print("/{s}", .{exact}) });
        try s.markIntent(g, .{ .call_id = "keep", .command = exact, .cwd = "/" });
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    const pending = try s.pendingIntents(a);
    try t.expectEqual(2, pending.len);
    try t.expectEqual(4095, pending[0].command.len);
    try t.expectEqual(4096, pending[0].cwd.len);
    try t.expectEqualStrings(try a.print("{s}…", .{std.mem.asBytes(&chars)[0..4092]}), pending[0].command);
    try t.expectEqualStrings(try a.print("/{s}…", .{exact[0..4092]}), pending[0].cwd);
    try t.expectEqualStrings(exact, pending[1].command);
}

test "recover rejects orphan and duplicate details but accepts old ID-only metadata" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const old = blk: {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        break :blk try std.json.Stringify.valueAlloc(a, .{ .head = s.meta.head, .branches = s.meta.branches, .branch = s.meta.branch, .epoch = s.meta.epoch, .context_hash = s.meta.context_hash, .intents = .{"legacy"} }, .{});
    };
    var meta = try std.json.parseFromSliceLeaky(S.Meta, a, old, .{});
    for ([_][]const m.Intent{ &.{.{ .call_id = "orphan" }}, &.{ .{ .call_id = "legacy" }, .{ .call_id = "legacy" } } }) |bad| {
        meta.intent_details = bad;
        const invalid = try std.json.Stringify.valueAlloc(a, meta, .{});
        try fs.atomic(t.io, tmp.dir, "meta.json", invalid);
        try t.expectError(error.InvalidIntent, S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash));
        try t.expectEqualStrings(invalid, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
    }
    try fs.atomic(t.io, tmp.dir, "meta.json", old);
    var resumed = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer resumed.close();
    const pending = try resumed.pendingIntents(a);
    try t.expectEqual(1, pending.len);
    try t.expectEqualStrings("legacy", pending[0].call_id);
    try t.expectEqualStrings("", pending[0].cwd);
    try t.expectError(error.EffectsUnknown, resumed.begin(a));
}

test "acknowledge effects refuses live work and only advances idle metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const head = blk: {
        var s = try S.create(t.allocator, t.io, tmp.dir, init());
        defer s.close();
        const head = (try s.commit(try s.begin(a), &turn, 0)).head;
        try s.selectHead("kept", head, null);
        const g = try s.begin(a);
        try s.markIntent(g, .{ .call_id = "busy", .command = "touch never", .cwd = "/" });
        try t.expectError(error.TurnActive, s.acknowledgeEffects());
        try t.expectEqual(g.epoch, s.meta.epoch);
        try t.expectEqual(1, s.meta.intent_details.len);
        break :blk head;
    };
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    const epoch = s.meta.epoch;
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const working = try s.working.statFile(t.io, "context.jsonl", .{});
    try t.expectError(error.EffectsUnknown, s.selectHead("other", .root, null));
    try t.expectError(error.EffectsUnknown, s.begin(a));
    try t.expectEqual(1, try s.acknowledgeEffects());
    try t.expectEqual(@backingInt(epoch) + 1, @backingInt(s.meta.epoch));
    try t.expectEqual(head, s.meta.head);
    try t.expectEqualStrings("kept", s.meta.branch);
    try t.expect(s.meta.intents.len == 0 and s.meta.intent_details.len == 0);
    try t.expectEqualStrings(journal, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectEqual(working.inode, (try s.working.statFile(t.io, "context.jsonl", .{})).inode);
    const disk = try std.json.parseFromSliceLeaky(S.Meta, a, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited), .{});
    try t.expectEqualDeep(s.meta, disk);
    const resolved = try tmp.dir.statFile(t.io, "meta.json", .{});
    try t.expectEqual(0, try s.acknowledgeEffects());
    try t.expectEqual(resolved.inode, (try tmp.dir.statFile(t.io, "meta.json", .{})).inode);
    _ = try s.begin(a);
}
