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
        const stale = try s.begin();
        const old = try s.draftPath(a, stale);
        const g = try s.begin();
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
        try s.selectHead("alternate", .root);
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
        try s.selectHead("main", head);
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
        const g = try s.begin();
        try tmp.dir.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = bad });
        const result = try s.commit(g, &turn, 0);
        try t.expect(result.diagnostic != null);
        try t.expectEqualStrings(bad, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        try m.context.validateWorkingContext(a, (try s.snapshot(a)).bytes, &.{});
    }
    const g = try s.begin();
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
        const g = try s.begin();
        try s.markIntent(g, "x");
        try t.expectError(error.EffectsUnknown, s.markIntent(g, "x"));
        const prior = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        _ = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "true" } }} } }, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0 } } }, 0);
        // Disk image at the log-sync / head-publication boundary.
        try fs.atomic(t.io, s.dir, "meta.json", prior);
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, init().base_env_hash);
    defer s.close();
    try t.expectEqual(m.NodeId.root, s.meta.head);
    try t.expectEqualStrings("x", s.meta.intents[0]);
    try t.expectError(error.EffectsUnknown, s.begin());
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
        const g = try s.begin();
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
    const g = try s.begin();
    try s.markIntent(g, "live");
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
        const g = try s.begin();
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
    try r.selectHead("main", .root);
    try t.expectEqual(@as(u64, 0), r.meta.turn_count);
}
