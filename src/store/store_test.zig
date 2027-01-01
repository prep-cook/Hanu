const std = @import("std");
const t = std.testing;
const m = @import("hanu_model");
const S = @import("session.zig");
const fs = @import("files.zig");
const replay = @import("journal.zig").Replay(S);
const metadata = @import("metadata.zig");

fn init() m.SessionInit {
    return .{
        .initial_shell = .{ .cwd = "/" },
        .model = "local",
        .prompt_hash = m.BlobHash.of("prompt"),
        .base_env_hash = m.BlobHash.of("base"),
    };
}

const note = "{\"kind\":\"note\",\"text\":\"summary\"}\n";
const turn = [_]m.NodeKind{ .{ .user_message = .{ .text = "hello" } }, .{ .model_turn = .{ .assistant_text = "world" } } };

test "regular store reads reject a writerless FIFO and final symlink, but distinguish missing files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", "pipe" }, .cwd = .{ .dir = tmp.dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "abc" });
    try tmp.dir.symLink(t.io, "file", "link", .{});
    for ([_][]const u8{ "pipe", "link", "." }) |path|
        try t.expectError(error.NotRegular, fs.regular(t.io, tmp.dir, path));
    try t.expectError(error.FileNotFound, fs.regular(t.io, tmp.dir, "missing"));
    const r = try fs.bounded(t.allocator, t.io, tmp.dir, "file", 2);
    defer t.allocator.free(r.bytes);
    try t.expect(r.oversize);
    try t.expectEqualStrings("ab", r.bytes);
}

test "note refuses links and stale files and truncates a MiB at a UTF-8 boundary" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try a.alloc(u8, 1024 * 1024);
    @memset(data, 'a');
    @memcpy(data[32767..][0..3], "界");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "note", .data = data });
    try tmp.dir.symLink(t.io, "note", "link", .{});
    try t.expect(try fs.readNote(a, t.io, tmp.dir, "link", 0) == null);
    try t.expect(try fs.readNote(a, t.io, tmp.dir, "note", std.math.maxInt(i96)) == null);
    const truncated = (try fs.readNote(a, t.io, tmp.dir, "note", 0)).?;
    try t.expect(std.unicode.utf8ValidateSlice(truncated) and truncated.len < 32800 and std.mem.endsWith(u8, truncated, "[truncated]"));
}

test "valid edit before new nodes, stable branch head, torn tail repaired after validation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var head: m.NodeId = undefined;
    var end: u64 = 0;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        try t.expectError(error.WouldBlock, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
        const stale = try s.begin(a, .human);
        const old = try s.draftPath(a, stale);
        const g = try s.begin(a, .human);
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
        _ = try s.selectHead("alternate", .root, null);
        end = try s.journal.length(t.io);
        try s.journal.writePositionalAll(t.io, "{\"half", end);
    }
    {
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
        defer s.close();
        try t.expectEqual(end, try s.journal.length(t.io));
        try t.expectEqual(m.NodeId.root, s.meta.head);
        try t.expectEqualStrings("alternate", s.meta.branch);
        try t.expectEqualStrings("", (try s.snapshot(a)).bytes);
        _ = try s.selectHead("main", head, null);
        try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, note));
    }
    for ([_]bool{ true, false, true }, 0..) |changed, i| {
        const hash = if (i < 2) m.BlobHash.of("changed") else init().base_env_hash;
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, hash, .{});
        defer s.close();
        try t.expectEqual(changed, s.environment_changed);
        try t.expect(s.meta.launch_hash.?.eql(hash));
        try t.expect(s.meta.environment_notice);
    }
}

test "invalid, oversized and unauthorized drafts never replace the closed baseline" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const h = try s.putBlob("not authorized by any ancestor");
    for ([_][]const u8{ "{broken", try a.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}", .{h.hex()}) }) |bad| {
        const g = try s.begin(a, .human);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = bad });
        const result = try s.commit(g, &turn, 0);
        try t.expect(result.diagnostic != null);
        try t.expectEqualStrings(bad, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        _ = try m.context.validateForTurn(a, (try s.snapshot(a)).bytes, &.{}, &.{}, null);
    }
    const g = try s.begin(a, .human);
    const f = try tmp.dir.openFile(t.io, try s.draftPath(a, g), .{ .mode = .write_only });
    defer f.close(t.io);
    try f.setLength(t.io, m.context.max_bytes + 1);
    var buf: [256]u8 = undefined;
    const large = (try s.commit(g, &turn, 0)).diagnostic.?;
    try t.expectEqualStrings("ContextTooLarge (draft)", m.feedback.rejection(&buf, large));
    try t.expectEqual(m.context.max_bytes, (try s.working.statFile(t.io, "context.jsonl.rejected", .{})).size);
    const broken = try s.begin(a, .human);
    try s.working.deleteFile(t.io, "context.jsonl");
    try s.working.symLink(t.io, "invalid", "context.jsonl", .{});
    const link = (try s.commit(broken, &turn, 0)).diagnostic.?;
    try t.expectEqualStrings("InvalidDraftLink (read)", m.feedback.rejection(&buf, link));
}

fn blockDraft(s: *S, a: std.mem.Allocator, g: S.Guard) ![]const u8 {
    const path = try s.draftPath(a, g);
    try s.working.deleteFile(t.io, path);
    try s.working.createDir(t.io, path, .default_dir);
    return path;
}

fn expectDirectory(s: *S, path: []const u8) !void {
    try t.expectEqual(.directory, (try s.working.statFile(t.io, path, .{ .follow_symlinks = false })).kind);
}

fn expectSettled(s: *S, a: std.mem.Allocator, head: m.NodeId) !void {
    try t.expect(s.usable and !s.active);
    try t.expectEqual(head, s.meta.head);
    try t.expectEqual(0, s.meta.intents.len);
    try t.expectEqual(0, s.meta.intent_details.len);
    const disk = try s.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    try t.expectEqualDeep(s.meta, try std.json.parseFromSliceLeaky(S.Meta, a, disk, .{}));
    const context = try fs.bounded(a, t.io, s.working, "context.jsonl", m.context.max_bytes);
    try t.expect(!context.oversize);
    try t.expectEqualStrings((try s.snapshot(a)).bytes, context.bytes);
}

fn commitJoined(s: *S, g: S.Guard) !S.Commit {
    const call: m.Call = .{ .call_id = "joined", .args = .{ .command = "true" } };
    try s.markIntent(g, .{ .call_id = call.call_id });
    return s.commit(g, &.{
        .{ .model_turn = .{ .tool_calls = &.{call}, .usage = .{ .input = 80, .cached = 5 } } },
        .{ .tool_exec = .{ .call_id = call.call_id, .exit_code = 0 } },
    }, 1);
}

test "commit returns the published head and receipt when the draft is a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var head: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        const path = try blockDraft(&s, a, g);
        const result = try commitJoined(&s, g);
        head = result.head;
        try t.expect(head != g.pre_head and result.edit == null);
        try expectSettled(&s, a, head);
        try expectDirectory(&s, path);
        var buf: [256]u8 = undefined;
        try t.expectEqualStrings("NotRegular (read)", m.feedback.rejection(&buf, result.diagnostic.?));
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    try t.expectEqual(head, s.meta.head);
    const receipt = (try s.tree().get(head)).kind.tool_exec.head_tail_output;
    try t.expectEqualStrings("\n[meter last_in=80/? last_cached=5 file=0/8388608 total=80/5/0 cost=? turn=1 elapsed=0s result=exit:0]\n[context edit rejected: NotRegular (read)]", receipt);
}

test "baseline overflow still settles intents and returns ContextTooLarge when the draft is a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const payload = try a.alloc(u8, m.context.max_bytes - 80);
    @memset(payload, 'x');
    _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = payload } }}, 0);
    const g = try s.begin(a, .human);
    const path = try blockDraft(&s, a, g);
    const size = try s.journal.length(t.io);
    try t.expectError(error.ContextTooLarge, commitJoined(&s, g));
    try t.expectEqual(size, try s.journal.length(t.io));
    try expectSettled(&s, a, g.pre_head);
    try expectDirectory(&s, path);
}

test "selectHead publishes the joined switch and target budget when the draft is a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const target = try s.commit(try s.begin(a, .human), &turn, 1);
    _ = try s.commit(try s.begin(a, .human), &turn, 2);
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = "joined" });
    const path = try blockDraft(&s, a, g);
    const budget = try s.selectHead("alt", target.head, .{ .guard = g, .results = &.{.{ .call_id = "joined", .cancelled = true }} });
    try t.expectEqualDeep(target.budget, budget);
    try t.expectEqualStrings("alt", s.meta.branch);
    try expectSettled(&s, a, target.head);
    try expectDirectory(&s, path);
}

test "begin links a usable new generation when the previous draft is a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const old = try s.begin(a, .human);
    const path = try blockDraft(&s, a, old);
    const g = try s.begin(a, .human);
    try t.expect(s.usable and s.active);
    try t.expectEqual(@backingInt(old.epoch) + 1, @backingInt(g.epoch));
    try t.expectEqualStrings(try s.draftPath(a, g), try s.working.realPathFileAlloc(t.io, "context.jsonl", a));
    try expectDirectory(&s, path);
}

test "first recover restores the projection when the crashed generation's draft is a directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g: S.Guard = undefined;
    var path: []const u8 = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.commit(try s.begin(a, .human), &turn, 1);
        g = try s.begin(a, .human);
        path = try blockDraft(&s, a, g);
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    try t.expectEqual(@backingInt(g.epoch) + 1, @backingInt(s.meta.epoch));
    try expectSettled(&s, a, g.pre_head);
    try expectDirectory(&s, path);
}

test "a directory at context.jsonl.rejected cannot strand a joined intent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const g = try s.begin(a, .human);
    try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = "{}" });
    try s.working.createDir(t.io, "context.jsonl.rejected", .default_dir);
    const result = try commitJoined(&s, g);
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("InvalidJsonl at line 1: missing field", m.feedback.rejection(&buf, result.diagnostic.?));
    try t.expect(result.head != g.pre_head and result.edit == null);
    try expectSettled(&s, a, result.head);
    try expectDirectory(&s, "context.jsonl.rejected");
    _ = try s.begin(a, .human);
}

test "a directory at authoritative context.jsonl still fails commit and poisons a published point" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const g = try s.begin(a, .human);
    try s.working.deleteFile(t.io, "context.jsonl");
    try s.working.createDir(t.io, "context.jsonl", .default_dir);
    try t.expectError(error.IsDir, s.commit(g, &turn, 1));
    try t.expect(s.usable and s.meta.head == g.pre_head);
    try t.expectError(error.IsDir, s.selectHead("alt", .root, null));
    try t.expectEqualStrings("alt", s.meta.branch);
    try t.expect(!s.usable);
    try t.expectError(error.ReopenRequired, s.begin(a, .human));
    try expectDirectory(&s, "context.jsonl");
}

test "unpublished complete batch is not the head; pending intent means effects unknown" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{ .call_id = "x" });
        try t.expectError(error.EffectsUnknown, s.markIntent(g, .{ .call_id = "x" }));
        const prior = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        _ = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "true" } }} } }, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0 } } }, 0);
        // Disk image at the log-sync / head-publication boundary.
        try fs.atomic(t.io, s.dir, "meta.json", prior);
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    try t.expectEqual(m.NodeId.root, s.meta.head);
    try t.expectEqualStrings("x", s.meta.intents[0]);
    try t.expectError(error.EffectsUnknown, s.begin(a, .human));
}

test "recovery rejects journal corruption and invalid parents but defers private blob reads" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var h: m.BlobHash = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        h = try s.putBlob("private");
        const g = try s.begin(a, .human);
        _ = try s.commit(g, &.{.{ .model_turn = .{ .opaque_blobs = &.{h} } }}, 0);
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const corrupt = try a.dupe(u8, journal);
    const at = std.mem.find(u8, corrupt, "local").?;
    corrupt[at] = 'x';
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}torn", .{corrupt}) });
    try t.expectError(error.RecordHashMismatch, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
    try t.expectEqual(journal.len + 4, (try tmp.dir.statFile(t.io, "session.jsonl", .{})).size);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = journal });
    const path = try a.print("blobs/{s}", .{h.hex()});
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "corrupt" });
    for ([_]anyerror{ error.BlobMismatch, error.FileNotFound }) |err| {
        if (err == error.FileNotFound) try tmp.dir.deleteFile(t.io, path);
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
        defer s.close();
        try t.expectError(err, s.getBlob(a, h));
        const g = try s.begin(a, .human);
        try t.expectError(err, s.commit(g, &.{.{ .model_turn = .{ .opaque_blobs = &.{h} } }}, 1));
    }
    const bad = [_]m.EventNode{.{ .id = .root, .parent_id = .root, .kind = .{ .session_init = init() } }};
    const bytes = try std.json.Stringify.valueAlloc(a, bad, .{});
    const record = try a.print("{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ m.BlobHash.of(bytes).hex(), bytes });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = record });
    try t.expectError(error.InvalidNode, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
}

test "a closed draft cannot steal the call ID of the about-to-be-published batch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = "live" });
    const collision = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"live\",\"args\":{\"command\":\"true\"}}]}\n{\"kind\":\"tool_output\",\"call_id\":\"live\",\"output\":\"stale\"}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = collision });
    const result = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "live", .args = .{ .command = "true" } }} } }, .{ .tool_exec = .{ .call_id = "live", .exit_code = 0 } } }, 0);
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("DuplicateCall at line 1", m.feedback.rejection(&buf, result.diagnostic.?));
    try t.expectEqualStrings(collision, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
    try t.expectEqual(@as(usize, 0), s.meta.intents.len);
}

test "diagnosis_survives_commit: last_not_total and only the batch tail reports the committed shell" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const draft = note ++ note ++ note ++ note ++ note ++ note ++ note ++ note ++
        "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"private\\nID\",\"args\":{\"command\":\"true\"}}]}\n" ++ note;
    const calls = [_]m.Call{
        .{ .call_id = "one", .args = .{ .command = "cd next; false" } },
        .{ .call_id = "two", .args = .{ .command = "sleep 9" } },
    };
    const why = "UnclosedCalls at line 10; assistant@9 expects tool_output #1";
    var pass: S.Commit = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = "kept", .usage = .{ .input = 100, .cached = 90 } } }}, 0);
        const g = try s.begin(a, .human);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = draft });
        for (calls) |call| try s.markIntent(g, .{ .call_id = call.call_id });
        pass = try s.commit(g, &.{
            .{ .model_turn = .{ .tool_calls = &calls, .usage = .{ .input = 80, .cached = 5 } } },
            .{ .tool_exec = .{ .call_id = "one", .exit_code = 7, .next_shell = .{ .cwd = "/next" } } },
            .{ .tool_exec = .{ .call_id = "two", .timed_out = true, .effective_cwd = "/override" } },
        }, 1);
        try t.expect(pass.edit == null and pass.head == s.meta.head and s.meta.intents.len == 0);
        try t.expectEqualStrings(draft, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, g.snapshot.bytes));
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    var buf: [256]u8 = undefined;
    const base = "{\"kind\":\"assistant\",\"text\":\"kept\"}\n";
    const prefix = try a.print("\n[meter last_in=80/? last_cached=5 file={d}/8388608 total=180/95/0 cost=? turn=2 elapsed=0s result=", .{base.len});
    const nodes = s.tree().nodes;
    try t.expectEqualStrings(try a.print("{s}exit:7]", .{prefix}), nodes[3].kind.tool_exec.head_tail_output);
    try t.expectEqualStrings(why, m.feedback.rejection(&buf, pass.diagnostic.?));
    try t.expectEqualStrings(try a.print("{s}timeout cwd=\"/next\"]\n[context edit rejected: {s}]", .{ prefix, why }), nodes[4].kind.tool_exec.head_tail_output);
    try t.expectEqualStrings("/next", s.meta.cwd);
}

test "telemetry travels with the published head and rebuilds old-format meta on recovery" {
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, d.dir, .{}, init(), .agent);
        defer s.close();
        try s.setStatus(.working);
        const g = try s.begin(a, .human);
        _ = try s.commit(g, &.{.{ .model_turn = .{ .assistant_text = "ok", .usage = .{
            .input = 5,
            .cached = 2,
            .output = 3,
        } } }}, 0);
        try t.expectEqualStrings("/", s.meta.cwd);
        try t.expectEqual(@as(u64, 1), s.meta.turn_count);
        try t.expectEqual(@as(u64, 2), s.meta.usage.cached);
        try t.expectEqual(.working, s.meta.status);
        const prior = try std.json.Stringify.valueAlloc(a, .{
            .head = s.meta.head,
            .branches = s.meta.branches,
            .branch = s.meta.branch,
            .epoch = s.meta.epoch,
            .context_hash = s.meta.context_hash,
            .intents = s.meta.intents,
        }, .{});
        try fs.atomic(t.io, s.dir, "meta.json", prior);
    }
    var r = try S.recover(t.allocator, t.io, d.dir, .{}, init().base_env_hash, .{ .env_hash_version = 1 });
    defer r.close();
    try t.expectEqual(.idle, r.meta.status);
    try t.expectEqual(@as(u64, 1), r.meta.turn_count);
    try t.expectEqual(@as(u64, 3), r.meta.usage.output);
    _ = try r.selectHead("main", .root, null);
    try t.expectEqual(@as(u64, 0), r.meta.turn_count);
}

test "selecting a head settles exactly the joined generation, never a recovered unknown effect" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var d = t.tmpDir(.{});
    defer d.cleanup();
    var s = try S.create(t.allocator, t.io, d.dir, .{}, init(), .agent);
    defer s.close();
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = "joined" });
    const bad = [_]m.ToolExec{.{ .call_id = "other" }};
    try t.expectError(error.MissingResult, s.selectHead("alt", .root, .{ .guard = g, .results = &bad }));
    try t.expectError(error.EffectsUnknown, s.selectHead("alt", .root, null));
    const joined = [_]m.ToolExec{.{ .call_id = "joined", .cancelled = true }};
    _ = try s.selectHead("alt", .root, .{ .guard = g, .results = &joined });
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
    var store = try S.create(t.allocator, t.io, d.dir, .{}, init(), .agent);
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
                _ = try store.commit(try store.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = name, .usage = .{ .output = 1 } } }}, 0);
                refs[branch] = count;
            },
            1, 2 => {
                const dest = if (step == 1) 1 else smith.valueRangeAtMost(u8, 0, 3);
                const head = if (op == 1) refs[dest] orelse refs[branch].? else smith.valueRangeAtMost(u8, 0, @intCast(count));
                _ = try store.selectHead(names[dest], @fromBackingInt(head), null);
                branch = dest;
                refs[dest] = head;
            },
            else => {
                store.close();
                open = false;
                store = try S.recover(t.allocator, t.io, d.dir, .{}, init().base_env_hash, .{});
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
        var s = try S.create(t.allocator, t.io, d.dir, .{}, init(), .agent);
        defer s.close();
        kept = (try s.commit(try s.begin(a, .human), &turn, 0)).head;
        _ = try s.selectHead("main", .root, null);
        const g = try s.begin(a, .human);
        const published = try d.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        hidden = (try s.commit(g, &turn, 1)).head;
        try fs.atomic(t.io, s.dir, "meta.json", published);
    }
    for (0..2) |_| {
        var s = try S.recover(t.allocator, t.io, d.dir, .{}, init().base_env_hash, .{});
        defer s.close();
        try t.expect(s.boundary(kept) and !s.boundary(hidden));
        try t.expectError(error.InvalidBranch, s.selectHead("bad", hidden, null));
        _ = try s.selectHead("detached", kept, null);
        _ = try s.commit(try s.begin(a, .human), &turn, 2);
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
    const tool_turn = [_]m.NodeKind{ .{ .model_turn = .{ .tool_calls = &.{call}, .usage = .{ .input = 8 } } }, .{ .tool_exec = .{
        .call_id = call.call_id,
        .exit_code = 0,
        .head_tail_output = "joined",
    } } };
    const payload = try a.alloc(u8, m.context.max_bytes - 80);
    @memset(payload, 'x');
    var head: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        const draft = try a.print("{{\"kind\":\"note\",\"text\":\"{s}\"}}\n", .{payload});
        _ = try m.context.validateForTurn(a, draft, &.{}, &.{}, null);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = draft });
        try s.markIntent(g, .{ .call_id = call.call_id });
        const pass = try s.commit(g, &tool_turn, 1);
        try t.expect(pass.diagnostic.?.at == .projection and pass.diagnostic.?.err == error.ContextTooLarge);
        try t.expect(!pass.budget.last_stale and pass.edit == null);
        const receipt = (try s.tree().get(pass.head)).kind.tool_exec.head_tail_output;
        try t.expectEqual(1, std.mem.count(u8, receipt, "\n[meter "));
        try t.expect(std.mem.find(u8, receipt, "pre-edit") == null and std.mem.find(u8, receipt, " cwd=") == null);
        try t.expect(std.mem.find(u8, receipt, "file=0/8388608") != null and s.meta.intents.len == 0);
        try t.expectEqualStrings(draft, try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        try t.expect(s.nodes.items.len == 3 and s.nodes.items[1].kind == .model_turn);
        try t.expect(std.mem.find(u8, (try s.snapshot(a)).bytes, "context edit rejected: ContextTooLarge") != null);
        // Leave room for the assistant and one sealed receipt, not its rejection line.
        const soft = " soft=4(200%)";
        _ = try s.selectHead("tight", .root, null);
        _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = payload[0 .. m.context.max_bytes - 340 - soft.len] } }}, 2);
        var tight = try s.begin(a, .human);
        tight.soft_budget = 4;
        tight.limits.limits.max_turns = 1;
        tight.limits.own.turns = 1;
        tight.limits.announce.insert(.turns);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, tight), .data = note ++ "{}" });
        try s.markIntent(tight, .{ .call_id = call.call_id });
        const plain = try s.commit(tight, &tool_turn, 2);
        try t.expect(!plain.notice_sealed);
        var buf: [256]u8 = undefined;
        const why = m.feedback.rejection(&buf, plain.diagnostic.?);
        try t.expectEqualStrings("InvalidJsonl at line 2: missing field", why);
        try t.expect(plain.head == s.meta.head and plain.head != tight.pre_head and s.meta.intents.len == 0);
        const sealed = (try s.tree().get(plain.head)).kind.tool_exec.head_tail_output;
        try t.expectEqual(1, std.mem.count(u8, sealed, "\n[meter "));
        try t.expectEqual(1, std.mem.count(u8, sealed, soft));
        try t.expect(std.mem.find(u8, sealed, "[context edit rejected:") == null);
        try t.expect(std.mem.endsWith(u8, sealed, "result=exit:0]"));
        try t.expect(plain.budget.file.bytes + why.len > m.context.max_bytes);
        _ = try s.selectHead("big", .root, null);
        head = (try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = payload } }}, 2)).head;
        const before = try s.begin(a, .human);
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
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    const retry = try s.begin(a, .human);
    try t.expectEqual(head, retry.pre_head);
    try t.expectError(error.CallAlreadyExecuted, s.checkIntent(retry, call.call_id));
    _ = try s.selectHead("main", .root, null);
    _ = try s.commit(try s.begin(a, .human), &turn, 4);
}

test "crash before any joined receipt does not settle a durable intent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        try s.markIntent(try s.begin(a, .human), .{ .call_id = "unjoined" });
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    try t.expectError(error.EffectsUnknown, s.begin(a, .human));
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
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{
            .call_id = "cut",
            .command = std.mem.asBytes(&chars),
            .cwd = try a.print("/{s}", .{exact}),
        });
        try s.markIntent(g, .{ .call_id = "keep", .command = exact, .cwd = "/" });
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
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
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        break :blk try std.json.Stringify.valueAlloc(a, .{
            .head = s.meta.head,
            .branches = s.meta.branches,
            .branch = s.meta.branch,
            .epoch = s.meta.epoch,
            .context_hash = s.meta.context_hash,
            .intents = .{"legacy"},
        }, .{});
    };
    var meta = try std.json.parseFromSliceLeaky(S.Meta, a, old, .{});
    for ([_][]const m.Intent{ &.{.{ .call_id = "orphan" }}, &.{ .{ .call_id = "legacy" }, .{ .call_id = "legacy" } } }) |bad| {
        meta.intent_details = bad;
        const invalid = try std.json.Stringify.valueAlloc(a, meta, .{});
        try fs.atomic(t.io, tmp.dir, "meta.json", invalid);
        try t.expectError(error.InvalidIntent, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .env_hash_version = 1 }));
        try t.expectEqualStrings(invalid, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
    }
    try fs.atomic(t.io, tmp.dir, "meta.json", old);
    var resumed = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .env_hash_version = 1 });
    defer resumed.close();
    const pending = try resumed.pendingIntents(a);
    try t.expectEqual(1, pending.len);
    try t.expectEqualStrings("legacy", pending[0].call_id);
    try t.expectEqualStrings("", pending[0].cwd);
    try t.expectError(error.EffectsUnknown, resumed.begin(a, .human));
}

test "acknowledge effects refuses live work and only advances idle metadata" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const head = blk: {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const head = (try s.commit(try s.begin(a, .human), &turn, 0)).head;
        _ = try s.selectHead("kept", head, null);
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{ .call_id = "busy", .command = "touch never", .cwd = "/" });
        try t.expectError(error.TurnActive, s.acknowledgeEffects(&.{}));
        try t.expectEqual(g.epoch, s.meta.epoch);
        try t.expectEqual(1, s.meta.intent_details.len);
        break :blk head;
    };
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    const epoch = s.meta.epoch;
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const working = try s.working.statFile(t.io, "context.jsonl", .{});
    try t.expectError(error.EffectsUnknown, s.selectHead("other", .root, null));
    try t.expectError(error.EffectsUnknown, s.begin(a, .human));
    try t.expectEqual(1, try s.acknowledgeEffects(&.{}));
    try t.expectEqual(@backingInt(epoch) + 1, @backingInt(s.meta.epoch));
    try t.expectEqual(head, s.meta.head);
    try t.expectEqualStrings("kept", s.meta.branch);
    try t.expect(s.meta.intents.len == 0 and s.meta.intent_details.len == 0);
    try t.expectEqualStrings(journal, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectEqual(working.inode, (try s.working.statFile(t.io, "context.jsonl", .{})).inode);
    const disk = try std.json.parseFromSliceLeaky(S.Meta, a, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited), .{});
    try t.expectEqualDeep(s.meta, disk);
    const resolved = try tmp.dir.statFile(t.io, "meta.json", .{});
    try t.expectEqual(0, try s.acknowledgeEffects(&.{}));
    try t.expectEqual(resolved.inode, (try tmp.dir.statFile(t.io, "meta.json", .{})).inode);
    _ = try s.begin(a, .human);
}

test "recovery rejects a frozen response without a model before changing the session" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    // Original checksum from before model_turn recorded the request model.
    const line =
        \\{"hash":"3028608869df66bec7ed73f960e23e38e57c596027b3397766471f115b6aaa3e","nodes":[{"id":1,"parent_id":"root","kind":{"model_turn":{"assistant_text":"","reasoning_summary":"","tool_calls":[{"call_id":"x","name":"bash","args":{"command":"true","timeout_s":120,"cwd":null}}],"opaque_blobs":[],"usage":{"context":17,"capacity":4096,"input":12,"cached":5,"output":5,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":1},"status":"completed"}},"ts_ms":1},{"id":2,"parent_id":1,"kind":{"tool_exec":{"call_id":"x","command":"true","effective_cwd":"/","exit_code":0,"timed_out":false,"cancelled":false,"head_tail_output":"ok\n[meter ctx=0/0 in=0 cached=0 out=0 cost=$0.000000 turn=0 elapsed=0s]","total_bytes":2,"spill_path":null,"log_incomplete":false,"duration_ms":1,"next_shell":null}},"ts_ms":1}]}
        \\
    ;
    const context =
        \\{"kind":"assistant","text":"","tool_calls":[{"call_id":"x","name":"bash","args":{"command":"true","timeout_s":120}}]}
        \\{"kind":"tool_output","call_id":"x","output":"ok\n[meter ctx=0/0 in=0 cached=0 out=0 cost=$0.000000 turn=0 elapsed=0s]"}
        \\
    ;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        try s.journal.writePositionalAll(t.io, line, try s.journal.length(t.io));
        const meta = try std.json.Stringify.valueAlloc(a, .{
            .head = 2,
            .branch = "main",
            .branches = .{.{ .name = "main", .head = 2 }},
            .epoch = 2,
            .intents = &[_][]const u8{},
            .context_hash = m.BlobHash.of(context),
        }, .{});
        try fs.atomic(t.io, s.dir, "meta.json", meta);
    }
    const original = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const meta = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    try t.expectError(error.RecordHashMismatch, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .env_hash_version = 1 }));
    try t.expectEqualStrings(original, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectEqualStrings(meta, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
}

test "only new receipts use the committing batch's soft budget" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var previous: []const u8 = "";
    for ([_]u64{ 0, 40, 100 }, [_][]const u8{ "a", "b", "c" }, [_][]const u8{
        "last_in=80/200(cfg) last_cached=0*",
        "last_in=80/200(cfg) soft=40(200%) last_cached=0*",
        "last_in=80/200(cfg) soft=100(80%) last_cached=0*",
    }) |soft, id, expected| {
        var s = if (previous.len == 0) try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent) else try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
        defer s.close();
        var g = try s.begin(a, .human);
        g.soft_budget = soft;
        try t.expectEqualStrings(previous, g.snapshot.bytes);
        try s.markIntent(g, .{ .call_id = id });
        const calls = [_]m.Call{.{ .call_id = id, .args = .{ .command = "true" } }};
        const result = try s.commit(g, &.{
            .{ .model_turn = .{ .tool_calls = &calls, .usage = .{ .input = 80, .capacity = 200 } } },
            .{ .tool_exec = .{ .call_id = id, .exit_code = 0 } },
        }, 1);
        const receipt = (try s.tree().get(result.head)).kind.tool_exec.head_tail_output;
        try t.expect(std.mem.find(u8, receipt, expected) != null);
        const snap = try s.snapshot(a);
        try t.expectEqual(0, snap.budget.soft_budget);
        try t.expect(std.mem.startsWith(u8, snap.bytes, previous));
        previous = snap.bytes;
    }
}

test "closed user and tool edits are accepted, reported against their own parent and recoverable" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const user = "{\"kind\":\"user\",\"text\":\"hello\"}\n";
    const done = "{\"kind\":\"assistant\",\"text\":\"ok\"}\n";
    const call = "{\"kind\":\"assistant\",\"text\":\"\",\"tool_calls\":[{\"call_id\":\"x\",\"args\":{\"command\":\"true\"}}]}\n";
    const forged =
        \\{"kind":"assistant","tool_calls":[{"call_id":"fake","args":{"command":"true"}}]}
        \\{"kind":"tool_output","call_id":"fake","output":"ok"}
    ;
    var edits: std.ArrayList(struct { id: m.NodeId, summary: m.EditSummary }) = .empty;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{ .call_id = "x" });
        const base = try s.commit(g, &.{
            turn[0],
            .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "true" } }} } },
            .{ .tool_exec = .{ .call_id = "x", .head_tail_output = "ok", .exit_code = 0 } },
        }, 1);
        const output = (try s.tree().get(base.head)).kind.tool_exec.head_tail_output;
        const preserved = try a.print("{{ \"output\": {f}, \"call_id\": \"x\", \"kind\": \"tool_output\" }}\n", .{std.json.fmt(output, .{})});
        const reflow = "{ \"text\": \"hello\", \"kind\": \"user\" }\n" ++
            "{\"tool_calls\":[{\"args\":{\"timeout_s\":120,\"command\":\"true\"}, \"name\":\"bash\", \"call_id\":\"x\"}],\"text\":\"\",\"kind\":\"assistant\"}\n";
        const changed = user ++ "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"x\",\"args\":{\"command\":\"false\"}}]}\n";
        const Case = struct {
            draft: []const u8,
            rows: usize = 3,
            notes: usize = 0,
            removed: usize = 0,
            added: usize = 0,
            altered: usize = 0,
        };
        for ([_]Case{
            .{ .draft = user ++ done ++ note, .notes = 1 },
            .{ .draft = note, .rows = 1, .notes = 1, .removed = 1 },
            .{ .draft = "{\"kind\":\"user\",\"text\":\"other\"}\n" ++ done, .rows = 2, .removed = 1, .added = 1 },
            .{ .draft = try std.mem.concat(a, u8, &.{ changed, preserved }), .altered = 1 },
            .{ .draft = user ++ call ++ "{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":\"fake\"}\n", .altered = 1 },
            .{ .draft = user ++ forged, .altered = 2 },
            .{ .draft = try std.mem.concat(a, u8, &.{ reflow, preserved }) },
        }) |case| {
            _ = try s.selectHead("main", base.head, null);
            const guard = try s.begin(a, .human);
            try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, guard), .data = case.draft });
            const index = s.tree().nodes.len;
            const result = try s.commit(guard, &turn, 2);
            try t.expect(result.diagnostic == null);
            const id = s.tree().nodes[index].id;
            const summary = result.edit.?;
            try t.expectEqualDeep(try s.editSummary(id), summary);
            try t.expectEqualDeep(m.EditSummary{
                .before_bytes = guard.snapshot.bytes.len,
                .after_bytes = case.draft.len,
                .before_rows = 3,
                .after_rows = case.rows,
                .after_notes = case.notes,
                .users_removed = case.removed,
                .users_added = case.added,
                .tools_altered = case.altered,
            }, summary);
            try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, case.draft));
            try t.expectEqual(case.rows + 2, result.budget.file.rows);
            try t.expectEqual(case.notes, result.budget.file.notes);
            try t.expectEqual(2, result.budget.lineage_users);
            try t.expectEqual(2 - case.removed + case.added, result.budget.file.users);
            try edits.append(a, .{ .id = id, .summary = summary });
        }
    }
    var r = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer r.close();
    const head = r.meta.head;
    const epoch = r.meta.epoch;
    for (edits.items) |edit| try t.expectEqualDeep(edit.summary, try r.editSummary(edit.id));
    try t.expectEqual(head, r.meta.head);
    try t.expectEqual(epoch, r.meta.epoch);
    try t.expectError(error.InvalidEditBase, r.editSummary(head));
}

test "incomplete turns roll back pending users and do not refresh a pre-edit measurement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const partial = [_]m.NodeKind{
        .{ .user_message = .{ .text = "gone" } },
        .{ .user_message = .{ .text = "also gone", .source = .steer } },
        .{ .model_turn = .{ .status = .incomplete, .usage = .{
            .input = 99,
            .cached = 88,
            .output = 77,
            .cost_microusd = 66,
        } } },
    };
    const complete = [_]m.NodeKind{
        .{ .user_message = .{ .text = "kept" } },
        .{ .model_turn = .{ .assistant_text = "answer", .usage = .{ .input = 3, .cached = 1, .output = 2 } } },
    };
    var stale: m.Budget = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = note });
        const zero = (try s.commit(g, &partial, 1)).budget;
        try t.expect(zero.last_stale and zero.usage.turn == 0 and zero.last_in == null);
        try t.expectEqual(0, zero.lineage_users);
        stale = (try s.commit(try s.begin(a, .human), &complete, 2)).budget;
        try t.expect(stale.last_stale and stale.last_in == 3 and stale.last_cached == 1 and stale.last_out == 2);
        try t.expectEqual(1, stale.lineage_users);
        try t.expectEqual(1, stale.file.users);
        try t.expectEqualDeep(stale, (try s.commit(try s.begin(a, .human), &partial, 3)).budget);
        try t.expectEqualDeep(stale.usage, s.meta.usage);
    }
    var r = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer r.close();
    try t.expectEqualDeep(stale, (try r.snapshot(a)).budget);
    const fresh = (try r.commit(try r.begin(a, .human), &complete, 4)).budget;
    try t.expect(!fresh.last_stale and fresh.usage.turn == 2);
    try t.expectEqual(2, fresh.file.users);
    try t.expectEqual(2, fresh.lineage_users);
    const g = try r.begin(a, .human);
    try r.working.writeFile(t.io, .{ .sub_path = try r.draftPath(a, g), .data = note });
    const edit_index = r.tree().nodes.len;
    const next = try r.commit(g, &complete, 5);
    try t.expect(next.budget.last_stale and next.budget.context_edits == 2);
    const summary = next.edit.?;
    try t.expectEqualDeep(try r.editSummary(r.tree().nodes[edit_index].id), summary);
    try t.expectEqual(2, summary.users_removed);
    try t.expectEqual(5, summary.before_rows);
    try t.expectEqualStrings(try a.print("context edited · bytes {d} → {d} · rows 5 → 1 · notes 1 · users removed 2, added 0 · tools altered 0", .{ fresh.file.bytes, note.len }), try m.feedback.editSummary(a, summary));
}

test "an edit on an incomplete turn keeps receipts and published budgets in step through recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var commits: [2]S.Commit = undefined;
    const expected = [_][]const u8{ "[meter last_in=(pre-edit)/200(cfg) last_cached=?", "[meter last_in=42/200(cfg) last_cached=0*" };
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.commit(try s.begin(a, .human), &turn, 1);
        const guard = try s.begin(a, .human);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, guard), .data = note });
        const partial = try s.commit(guard, &.{.{ .model_turn = .{ .status = .incomplete } }}, 2);
        try t.expect(partial.edit != null and partial.budget.last_stale and partial.budget.usage.turn == 1);
        for (&commits, [_][]const u8{ "a", "b" }, 0..) |*result, id, i| {
            const g = try s.begin(a, .human);
            try s.markIntent(g, .{ .call_id = id });
            const calls = [_]m.Call{.{ .call_id = id, .args = .{ .command = "true" } }};
            result.* = try s.commit(g, &.{
                .{ .model_turn = .{ .tool_calls = &calls, .usage = .{ .input = 41 + i, .capacity = 200 } } },
                .{ .tool_exec = .{ .call_id = id, .exit_code = 0 } },
            }, 3);
            try t.expectEqual(i == 0, result.budget.last_stale);
            try t.expectEqual(41 + i, result.budget.last_in.?);
            const receipt = (try s.tree().get(result.head)).kind.tool_exec.head_tail_output;
            try t.expect(std.mem.find(u8, receipt, expected[i]) != null);
        }
    }
    var r = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer r.close();
    try t.expectEqualDeep(commits[1].budget, (try r.snapshot(a)).budget);
    for (commits, expected) |result, marker| {
        const receipt = (try r.tree().get(result.head)).kind.tool_exec.head_tail_output;
        try t.expect(std.mem.find(u8, receipt, marker) != null);
        try t.expectEqualDeep(result.budget, try r.selectHead("main", result.head, null));
    }
}

test "ordered call groups count changed rows without blocking closed edits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const lhs = "{\"kind\":\"assistant\",\"tool_calls\":[";
    const rhs = "]}\n";
    const x = "{\"call_id\":\"x\",\"args\":{\"command\":\"true\"}}";
    const y = "{\"call_id\":\"y\",\"args\":{\"command\":\"true\"}}";
    const out_x = "{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":\"X\"}\n";
    const out_y = "{\"kind\":\"tool_output\",\"call_id\":\"y\",\"output\":\"Y\"}\n";
    const xy = lhs ++ x ++ "," ++ y ++ rhs;
    const g = try s.begin(a, .human);
    try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = xy ++ out_x ++ out_y });
    const base = try s.commit(g, turn[1..], 1);
    const reflow = "{ \"tool_calls\": [{\"args\":{\"timeout_s\":120, \"command\":\"true\"},\"name\":\"bash\",\"call_id\":\"x\"}," ++ y ++ "], \"kind\":\"assistant\" }\n";
    const changed_x = "{\"call_id\":\"x\",\"args\":{\"command\":\"true\",\"timeout_s\":15}}";
    const changed_y = "{\"call_id\":\"y\",\"args\":{\"command\":\"false\",\"cwd\":\"/tmp\"}}";
    const fake_y = "{\"kind\":\"tool_output\",\"call_id\":\"y\",\"output\":\"other\"}\n";
    const z = "{\"call_id\":\"z\",\"args\":{\"command\":\"true\"}}";
    const out_z = "{\"kind\":\"tool_output\",\"call_id\":\"z\",\"output\":\"Z\"}\n";
    const Case = struct { draft: []const u8, altered: usize };
    for ([_]Case{
        .{ .draft = reflow ++ out_x ++ out_y, .altered = 0 },
        .{ .draft = note, .altered = 0 },
        .{ .draft = lhs ++ y ++ "," ++ x ++ rhs ++ out_y ++ out_x, .altered = 1 },
        .{ .draft = lhs ++ x ++ rhs ++ out_x ++ lhs ++ y ++ rhs ++ out_y, .altered = 2 },
        .{ .draft = lhs ++ x ++ rhs ++ out_x, .altered = 1 },
        .{ .draft = lhs ++ x ++ "," ++ y ++ "," ++ z ++ rhs ++ out_x ++ out_y ++ out_z, .altered = 2 },
        .{ .draft = lhs ++ x ++ "," ++ changed_y ++ rhs ++ out_x ++ out_y, .altered = 1 },
        .{ .draft = lhs ++ changed_x ++ "," ++ changed_y ++ rhs ++ out_x ++ out_y, .altered = 1 },
        .{ .draft = xy ++ out_x ++ fake_y, .altered = 1 },
        .{ .draft = lhs ++ x ++ "," ++ changed_y ++ rhs ++ out_x ++ fake_y, .altered = 2 },
    }) |case| {
        _ = try s.selectHead("main", base.head, null);
        const guard = try s.begin(a, .human);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, guard), .data = case.draft });
        const result = try s.commit(guard, turn[1..], 2);
        try t.expect(result.diagnostic == null and result.edit != null);
        try t.expectEqual(case.altered, result.edit.?.tools_altered);
        try t.expectEqual(case.altered != 0, m.feedback.editWarning(result.edit.?) != null);
        try t.expect(std.mem.startsWith(u8, (try s.snapshot(a)).bytes, case.draft));
    }
}

// Byte-for-byte journal emitted by adf1ce4, deliberately not generated by today's types.
test "frozen v1 journal survives identity preflight, hash check and recovery" {
    const journal =
        \\{"hash":"03e3e2a5676341d81dc4a779d439ea4656ff2961189e8547c4c2bc07b88d132a","nodes":[{"id":"root","parent_id":null,"kind":{"session_init":{"initial_shell":{"cwd":"/data/code/Hanu/.zig-cache/wave1-jEqcob","env_delta":[]},"base_env_hash":{"digest":[134,155,123,165,97,144,59,115,183,177,230,16,54,192,124,221,159,223,83,230,236,11,137,110,117,134,188,246,246,125,221,70]},"model":"gpt-5.4","prompt_hash":{"digest":[211,192,194,36,84,77,237,92,154,93,144,131,99,201,146,202,173,130,50,122,2,72,2,83,86,147,163,213,78,92,195,96]}}},"ts_ms":0}]}
        \\
    ;
    const meta =
        \\{"head":"root","branch":"main","branches":[{"name":"main","head":"root"}],"epoch":2,"context_hash":{"digest":[227,176,196,66,152,252,28,20,154,251,244,200,153,111,185,36,39,174,65,228,100,155,147,76,164,149,153,27,120,82,184,85]},"intents":[]}
    ;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "blobs", .fromMode(0o700));
    try tmp.dir.createDir(t.io, "working", .fromMode(0o700));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = journal });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = meta });
    const disk = try S.inspectIdentity(t.allocator, t.io, tmp.dir);
    try t.expect(disk.role == .agent and disk.env_hash_version == 1);
    const hash = m.BlobHash.of("HOME\x00/data/code/Hanu/.zig-cache/wave1-jEqcob\x00");
    var log: std.Io.Writer.Allocating = .init(t.allocator);
    defer log.deinit();
    try S.writeLog(t.allocator, t.io, tmp.dir, &log.writer);
    try t.expect(std.mem.find(u8, log.written(), "gpt-5.4") != null);
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, hash, disk);
    defer s.close();
    _ = try s.selectHead("fork", .root, null);
    try t.expectEqual(disk, try S.inspectIdentity(t.allocator, t.io, tmp.dir));
    const bytes = try tmp.dir.readFileAlloc(t.io, "session.jsonl", t.allocator, .unlimited);
    defer t.allocator.free(bytes);
    try t.expectEqualStrings(journal, bytes);
}

test "role and fingerprint version checked inside writer lock before torn tail repair" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        _ = try s.selectHead("fork", .root, null);
        try s.journal.writePositionalAll(t.io, "torn", try s.journal.length(t.io));
    }
    const disk = try S.inspectIdentity(t.allocator, t.io, tmp.dir);
    try t.expect(disk.role == .advisor and disk.env_hash_version == 2);
    try t.expectError(error.RoleMismatch, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
    try t.expectError(error.RoleMismatch, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor, .env_hash_version = 1 }));
    const bytes = try tmp.dir.readFileAlloc(t.io, "session.jsonl", t.allocator, .unlimited);
    defer t.allocator.free(bytes);
    try t.expect(std.mem.endsWith(u8, bytes, "torn"));
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, disk);
    defer s.close();
    try t.expect(s.meta.role == .advisor and s.meta.env_hash_version == 2);
}

test "identity tokens reject ordinal roles and quoted or fractional versions before log and recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        try s.journal.writePositionalAll(t.io, "torn", try s.journal.length(t.io));
    }
    const original = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const rest = std.mem.cutPrefix(u8, original, "{\"role\":\"advisor\",\"env_hash_version\":2,").?;
    for ([_][]const u8{
        "\"role\":1,\"env_hash_version\":2",               "\"role\":\"1\",\"env_hash_version\":2",
        "\"role\":\"advisor\",\"env_hash_version\":\"2\"", "\"role\":\"advisor\",\"env_hash_version\":2.0",
        "\"role\":\"advisor\",\"env_hash_version\":2e0",   "\"env_hash_version\":2",
        "\"env_hash_version\":3",                          "\"role\":\"advisor\"",
        "\"role\":\"other\",\"env_hash_version\":2",
    }) |prefix| {
        const bad = try a.print("{{{s},{s}", .{ prefix, rest });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = bad });
        var log: std.Io.Writer.Allocating = .init(a);
        try t.expectError(error.InvalidMeta, S.inspectIdentity(t.allocator, t.io, tmp.dir));
        try t.expectError(error.InvalidMeta, S.writeLog(t.allocator, t.io, tmp.dir, &log.writer));
        try t.expectEqual(0, log.written().len);
        try t.expectError(error.InvalidMeta, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor }));
        try t.expectEqualStrings(bad, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
        try t.expectEqualStrings(journal, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    }
}

const task_id = "bg-2-1-1";

fn register(s: *S, a: std.mem.Allocator, before: ?*[]const u8) !m.task.Token {
    var g = try s.begin(a, .human);
    const cmd = "echo staged";
    const call: m.Call = .{ .call_id = "reg", .args = .{ .command = cmd } };
    try s.markIntent(g, .{ .call_id = call.call_id });
    if (before) |out| out.* = try s.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    g.background = .{ .new = &.{.{
        .slot = 2,
        .id = task_id,
        .timeout_s = 120,
        .command_hash = m.BlobHash.of(cmd),
    }} };
    const result = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = .{ .call_id = call.call_id, .command = cmd, .exit_code = 0 } } }, 1);
    return .{
        .slot = 2,
        .generation = 3,
        .control = 2,
        .id = m.BlobHash.of(task_id),
        .branch = m.BlobHash.of("main"),
        .origin_head = result.head,
    };
}

fn finish(s: *S, token: m.task.Token) !void {
    try settle(s, token);
}

fn settle(s: *S, token: m.task.Token) !void {
    const hash = token.branch.hex();
    const settled: S.Settlement = .{ .token = token, .result = .{
        .id = task_id,
        .origin_head = token.origin_head,
        .branch_ref = &hash,
        .status = .spawn_failed,
        .cause = "SystemResources",
        .exit_code = null,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .duration_ms = 0,
        .archive = null,
        .log_incomplete = false,
    } };
    _ = try s.commitBackground(&.{settled});
}

test "pending_bg without local ownership is EffectsUnknown; only ack clears both sources" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const token = try register(&s, a, null);
        try t.expect(s.unknown());
        try t.expectError(error.EffectsUnknown, s.begin(a, .human));
        s.claim(token);
        try t.expect(!s.unknown());
        try t.expectError(error.TurnActive, s.acknowledgeEffects(&.{}));
        const g = try s.begin(a, .human);
        try t.expectError(error.TurnActive, finish(&s, token));
        _ = try s.commit(g, &turn, 2);
        try t.expectEqual(1, s.meta.pending_bg.len);
        _ = try s.selectHead("main", s.meta.head, null);
        try t.expectEqual(1, s.meta.pending_bg.len);
        try t.expectError(error.BackgroundActive, s.selectHead("fork", s.meta.head, null));
        try s.markIntent(try s.begin(a, .human), .{ .call_id = "crash" });
    }
    var restored = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer restored.close();
    const head = restored.meta.head;
    try t.expectError(error.EffectsUnknown, restored.selectHead("fork", .root, null));
    const epoch = @backingInt(restored.meta.epoch);
    try t.expectEqual(2, try restored.acknowledgeEffects(&.{}));
    try t.expectEqual(epoch + 1, @backingInt(restored.meta.epoch));
    try t.expect(!restored.unknown() and restored.meta.pending_bg.len == 0 and restored.meta.head == head);
}

test "crash cuts: unpublished registration, unowned pending, unpublished settlement and published terminal" {
    for (0..4) |cut| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
            defer s.close();
            var before: []const u8 = undefined;
            const token = try register(&s, a, &before);
            const pending = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
            if (cut >= 2) {
                s.claim(token);
                var stale = token;
                stale.generation += 1;
                try t.expectError(error.InvalidBackground, finish(&s, stale));
                try finish(&s, token);
                try t.expectError(error.InvalidBackground, finish(&s, token));
            }
            if (cut == 0 or cut == 2) try fs.atomic(t.io, s.dir, "meta.json", if (cut == 0) before else pending);
            try fs.atomic(t.io, s.working, "context.jsonl", "stale");
        }
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
        defer s.close();
        try t.expectEqual(cut != 3, s.unknown());
        if (cut == 0) {
            try t.expectEqualStrings("reg", s.meta.intents[0]);
            try t.expect(s.meta.pending_bg.len == 0 and s.meta.head == .root);
            try t.expect(!s.boundary(s.ends.items[1]));
        }
        try t.expectEqual(@as(usize, @intFromBool(cut == 0 or cut == 2)), s.meta.unpublished.len);
        const snap = try s.snapshot(a);
        try t.expectEqualStrings(snap.bytes, try s.working.readFileAlloc(t.io, "context.jsonl", a, .unlimited));
        try t.expectEqual(@as(usize, @intFromBool(cut == 3)), snap.background.len);
        if (s.unknown()) {
            try t.expectError(error.EffectsUnknown, s.begin(a, .human));
            try t.expectEqual(1, try s.acknowledgeEffects(&.{}));
            try t.expectEqual(0, (try s.snapshot(a)).background.len);
        }
    }
}

test "invalid pending metadata fails before repairing the tail" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var meta: S.Meta = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        _ = try register(&s, a, null);
        meta = try std.json.parseFromSliceLeaky(S.Meta, a, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited), .{});
        try s.journal.writePositionalAll(t.io, "TORN", try s.journal.length(t.io));
    }
    const orig = meta.pending_bg[0];
    for (0..10) |case| {
        var p = orig;
        switch (case) {
            0 => p.slot = m.task.capacity,
            1 => p.branch = "other",
            2 => p.command_sha256 = "BAD",
            3 => p.origin_epoch = 3,
            4 => p.timeout_s = 0,
            5 => p.origin_head = .root,
            6 => p.id = "bg-2-2-1",
            7, 8 => {},
            9 => p.timeout_s = 86401,
            else => unreachable,
        }
        var many: [2]S.PendingBg = @splat(p);
        if (case == 7) many[1].id = "bg-2-1-2"; // only slot collides
        if (case == 8) many[1].slot = 1; // only ID collides
        meta.pending_bg = many[0..switch (case) {
            7, 8 => @as(usize, 2),
            else => 1,
        }];
        try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = try std.json.Stringify.valueAlloc(a, meta, .{}) });
        try t.expectError(error.InvalidMeta, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor }));
        try t.expect(std.mem.endsWith(u8, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited), "TORN"));
    }
}

test "authorization is the ordered parent projection; deleting a result survives edits, branches and recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const line = "{\"kind\":\"background_result\",\"id\":\"bg-2-1-1\"}\n";
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const token = try register(&s, a, null);
        s.claim(token);
        try finish(&s, token);
        const head = s.meta.head;
        const snap = try s.snapshot(a);
        try t.expectEqual(1, snap.background.len);
        try t.expectEqual(1, snap.budget.usage.turn);
        try t.expect(std.mem.endsWith(u8, snap.bytes, line));
        try t.expectError(error.UnauthorizedBackground, m.context.validateForTurn(a, line, &.{}, &.{}, null));
        try t.expectError(error.UnauthorizedBackground, m.context.editSummary(a, snap.bytes, line ++ line));
        for ([_][]const u8{ line ++ line, "{\"kind\":\"background_result\",\"id\":\"bg-2-1-1\",\"text\":null}", "{\"kind\":\"user\",\"text\":\"open\"}\n" ++ line, "{\"kind\":\"background_result\",\"id\":\"bg-2-1-2\"}" }) |bad| {
            const g = try s.begin(a, .human);
            try fs.atomic(t.io, s.working, "context.jsonl", bad);
            const result = try s.commit(g, &turn, 2);
            try t.expect(result.diagnostic != null);
        }
        _ = try s.selectHead("other", token.origin_head, null);
        const fork = try s.begin(a, .human);
        try fs.atomic(t.io, s.working, "context.jsonl", line);
        try t.expect((try s.commit(fork, &turn, 3)).diagnostic != null);
        _ = try s.selectHead("main", head, null);
        const del = try s.begin(a, .human);
        try fs.atomic(t.io, s.working, "context.jsonl", note);
        try t.expect((try s.commit(del, &turn, 4)).edit != null);
        try t.expectEqual(0, (try s.snapshot(a)).background.len);
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer s.close();
    const g = try s.begin(a, .human);
    try fs.atomic(t.io, s.working, "context.jsonl", line);
    try t.expect((try s.commit(g, &turn, 5)).diagnostic != null);
    try t.expectEqual(0, (try s.snapshot(a)).background.len);
}

test "pending reserves 82 bytes even on edit fallback and keeps capacity for real settlement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    const token = try register(&s, a, null);
    s.claim(token);
    const snap = try s.snapshot(a);
    const empty = [_]m.NodeKind{.{ .model_turn = .{} }};
    const overhead = "{\"kind\":\"assistant\",\"text\":\"\"}\n".len;
    const g = try s.begin(a, .human);
    const draft = try a.alloc(u8, m.context.max_bytes - overhead - 81);
    const prefix = "{\"kind\":\"note\",\"text\":\"";
    const suffix = "\"}\n";
    @memset(draft, 'x');
    @memcpy(draft[0..prefix.len], prefix);
    @memcpy(draft[draft.len - suffix.len ..], suffix);
    try fs.atomic(t.io, s.working, "context.jsonl", draft);
    const fallback = try s.commit(g, &empty, 0);
    try t.expect(fallback.edit == null and fallback.diagnostic.?.err == error.ContextTooLarge and fallback.diagnostic.?.at == .projection);
    try t.expectEqual(snap.bytes.len + overhead, fallback.budget.file.bytes);
    try t.expectEqual(1, s.meta.pending_bg.len);
    const resealed = try s.snapshot(a);
    try t.expect(std.mem.startsWith(u8, resealed.bytes, snap.bytes));
    const data = try a.alloc(u8, m.context.max_bytes - resealed.bytes.len - overhead - 81);
    @memset(data, 'x');
    const too_big = [_]m.NodeKind{.{ .model_turn = .{ .assistant_text = data } }};
    try t.expectError(error.ContextTooLarge, s.commit(try s.begin(a, .human), &too_big, 0));
    try t.expect(s.meta.head == fallback.head and !s.active);
    _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .assistant_text = data[0 .. data.len - 1] } }}, 1);
    try t.expectEqual(m.context.max_bytes - 82, (try s.snapshot(a)).bytes.len);
    try finish(&s, token);
    try t.expect(s.meta.pending_bg.len == 0 and (try s.snapshot(a)).bytes.len <= m.context.max_bytes);
}

test "handoff state inode lock, strict typed files, sealed and replaced paths" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var env = std.process.Environ.Map.init(a);
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const ls = &.{"ls"};
    const watch = &.{ "watch", "--timeout-s", "60", "--", "echo hi" };
    try t.expectError(error.TaskUnavailable, S.Handoff.cli(a, t.io, &env, ls, &out, null));
    for (0..8) |case| {
        const h = try S.Handoff.create(a, t.io, s.working, .initial, 1, if (case == 0) 1 else 64, &.{}, .{});
        defer h.close();
        try env.put("HANU_TASK_STATE", h.state_path);
        try env.put("HANU_TASK_STAGING", h.staging_path);
        out.end = 0;
        try t.expect(try S.Handoff.cli(a, t.io, &env, watch, &out, null));
        try t.expectEqualStrings("bg-1-1-1\n", out.buffered());
        switch (case) {
            0 => {
                try t.expectError(error.TaskLimit, S.Handoff.cli(a, t.io, &env, watch, &out, null));
                try t.expectEqual(1, (try h.seal(a)).ops.len);
                try t.expectError(error.TaskUnavailable, S.Handoff.cli(a, t.io, &env, ls, &out, null));
                continue;
            },
            1 => try fs.atomic(t.io, h.dir, "state.json", h.original),
            2 => try h.dir.writeFile(t.io, .{ .sub_path = "state.json", .data = "{}" }),
            3 => try h.dir.writeFile(t.io, .{ .sub_path = "staging.json", .data = "{}{}" }),
            4, 5, 6 => {
                try h.dir.deleteFile(t.io, "staging.json");
                var p = try std.process.spawn(t.io, .{ .cwd = .{ .dir = h.dir }, .argv = switch (case) {
                    4 => &.{ "mkfifo", "staging.json" },
                    5 => &.{ "ln", "state.json", "staging.json" },
                    else => &.{ "ln", "-s", "state.json", "staging.json" },
                } });
                try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try p.wait(t.io));
            },
            7 => {
                try h.lock.lock(t.io, .exclusive);
                try t.expectError(error.TaskBusy, S.Handoff.cli(a, t.io, &env, watch, &out, null));
                h.lock.unlock(t.io);
                try t.expectEqual(1, (try h.seal(a)).ops.len);
                continue;
            },
            else => unreachable,
        }
        if (h.seal(a)) |_| return error.AcceptedChangedFile else |_| {}
    }
}

test "failed stdout rolls back watch and cancel under the state lock" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var env = std.process.Environ.Map.init(a);
    const watch = &.{ "watch", "--timeout-s", "60", "--", "true" };
    for ([_]bool{ false, true }) |cancel| {
        const h = try S.Handoff.create(a, t.io, s.working, .initial, 1, 64, &.{}, .{});
        defer h.close();
        try env.put("HANU_TASK_STATE", h.state_path);
        try env.put("HANU_TASK_STAGING", h.staging_path);
        var ok = std.Io.Writer.Discarding.init(&.{});
        if (cancel) try t.expect(try S.Handoff.cli(a, t.io, &env, watch, &ok.writer, null));
        const before = try h.dir.readFileAlloc(t.io, "staging.json", a, .unlimited);
        var failing = std.Io.Writer.failing;
        try t.expectError(error.WriteFailed, S.Handoff.cli(a, t.io, &env, if (cancel) &.{ "cancel", "bg-1-1-1" } else watch, &failing, null));
        const after = try h.dir.readFileAlloc(t.io, "staging.json", a, .unlimited);
        const sealed = try h.seal(a);
        try t.expectEqual(@as(usize, @intFromBool(cancel)), sealed.ops.len);
        try t.expectEqualStrings(before, after);
    }
}

test "handoff and archive allow inherited setgid only on private directories" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    try s.working.setPermissions(t.io, .fromMode(0o2700));
    try s.dir.setPermissions(t.io, .fromMode(0o2700));
    const h = try S.Handoff.create(a, t.io, s.working, .initial, 1, 64, &.{}, .{});
    defer h.close();
    const f = try S.createBackgroundArchive(t.io, s.dir, task_id);
    defer f.close(t.io);
    const bg = try s.dir.openDir(t.io, "artifacts/bg", .{ .iterate = true });
    defer bg.close(t.io);
    // Also exercise a filesystem which doesn't propagate setgid at mkdir.
    try bg.setPermissions(t.io, .fromMode(0o2700));
    (try S.createBackgroundArchive(t.io, s.dir, "bg-2-1-2")).close(t.io);
    for ([_]u16{ 0o750, 0o770, 0o1700 }) |mode| {
        try h.dir.setPermissions(t.io, .fromMode(mode));
        try t.expectError(error.TaskUnavailable, h.seal(a));
        try bg.setPermissions(t.io, .fromMode(mode));
        try t.expectError(error.InvalidArtifact, S.createBackgroundArchive(t.io, s.dir, "bg-2-1-3"));
    }
    try h.dir.setPermissions(t.io, .fromMode(0o2700));
    _ = try h.seal(a);
}

test "releaseGuard fences stale owners and preserves unmatched foreground intents" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    const empty = try s.begin(a, .human);
    s.releaseGuard(empty);
    try t.expect(!s.active and !s.unknown());
    try t.expectEqual(0, try s.acknowledgeEffects(&.{}));
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = "no-receipt" });
    s.releaseGuard(empty);
    try t.expect(s.active and !s.unknown());
    s.releaseGuard(g);
    try t.expect(!s.active and s.unknown());
    try t.expectEqualStrings("no-receipt", s.meta.intents[0]);
    try t.expectError(error.EffectsUnknown, s.begin(a, .human));
    try t.expectEqual(1, try s.acknowledgeEffects(&.{}));
}

test "unpublished result ancestor invalidates log and recovery before tail repair" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const token = try register(&s, a, null);
        s.claim(token);
        try finish(&s, token);
        const result = s.meta.head;
        _ = try s.commit(try s.begin(a, .human), &turn, 0);
        var meta = s.meta;
        meta.unpublished = &.{result};
        try fs.atomic(t.io, s.dir, "meta.json", try std.json.Stringify.valueAlloc(a, meta, .{}));
        try s.journal.writePositionalAll(t.io, "TORN", try s.journal.length(t.io));
    }
    var log = std.Io.Writer.Allocating.init(a);
    try t.expectError(error.InvalidMeta, S.writeLog(t.allocator, t.io, tmp.dir, &log.writer));
    try t.expectEqual(0, log.written().len);
    try t.expectError(error.InvalidMeta, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor }));
    try t.expect(std.mem.endsWith(u8, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited), "TORN"));
}

test "ingest rejects open tool groups and duplicate background results even beyond the watermark" {
    for ([_]bool{ false, true }) |open| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
            defer s.close();
            const token = try register(&s, a, null);
            s.claim(token);
            try finish(&s, token);
            const parent = try s.tree().get(s.meta.head);
            const bad: m.NodeKind = if (open) .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "open", .args = .{ .command = "true" } }} } } else parent.kind;
            const nodes = [_]m.EventNode{.{
                .id = @fromBackingInt(@intCast(s.nodes.items.len)),
                .parent_id = parent.id,
                .kind = bad,
            }};
            const canon = try std.json.Stringify.valueAlloc(a, nodes, .{});
            const record = try a.print("{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ m.BlobHash.of(canon).hex(), canon });
            try s.journal.writePositionalAll(t.io, record, try s.journal.length(t.io));
        }
        try t.expectError(if (open) error.UnclosedCalls else error.InvalidBackground, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor }));
    }
}

test "automatic policy requires native tokens before tail repair; legacy omissions default to disarmed values" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        try s.journal.writePositionalAll(t.io, "TORN", try s.journal.length(t.io));
    }
    const bytes = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    const at = std.mem.find(u8, bytes, "\"auto_used\":0,").?;
    const after = bytes[at + "\"auto_used\":0,".len ..];
    for ([_][]const u8{
        "\"auto_used\":4294967296,", "\"auto_used\":\"1\",", "\"auto_used\":1.0,", "\"auto_used\":1e0,", "\"auto_used\":-0,", "\"auto_used\":null,",
        "\"auto_used\":12800,",      "",
    }) |fields| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = try std.mem.concat(a, u8, &.{ bytes[0..at], fields, after }) });
        const open = S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
        if (fields.len == 0 or std.mem.eql(u8, fields, "\"auto_used\":12800,")) {
            var old = try open;
            defer old.close();
            try t.expectEqual(@as(u32, if (fields.len == 0) 0 else 12800), old.meta.auto_used);
        } else {
            try t.expectError(error.InvalidMeta, open);
            try t.expect(std.mem.endsWith(u8, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited), "TORN"));
        }
    }
}

test "automatic debit precedes guard return; non-human selection and acknowledgement never refund" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        s.auto_limit = 6;
        for (1..7) |count| {
            const g = try s.begin(a, .background);
            const disk = try std.json.parseFromSliceLeaky(S.Meta, a, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited), .{});
            try t.expectEqual(count, disk.auto_used);
            try t.expectEqual(g.epoch, disk.epoch);
            if (count == 6) {
                try s.markIntent(g, .{ .call_id = "lost" });
                break;
            }
            _ = try s.selectHead("fork", .root, null);
            try t.expectEqual(count, s.meta.auto_used);
        }
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer s.close();
    s.auto_limit = 6;
    try t.expectEqual(1, try s.acknowledgeEffects(&.{}));
    try t.expectEqual(6, s.meta.auto_used);
    try t.expectError(error.AutoBudgetExhausted, s.begin(a, .background));
    var g = try s.begin(a, .human);
    g.reset_auto = true;
    const data = try a.alloc(u8, m.context.max_bytes);
    @memset(data, 'x');
    try t.expectError(error.ContextTooLarge, s.commit(g, &.{ turn[0], .{ .model_turn = .{ .assistant_text = data } } }, 0));
    try t.expectEqual(6, s.meta.auto_used);
    s.auto_limit = 0;
    _ = try s.begin(a, .background);
    try t.expectEqual(7, s.meta.auto_used);
}

test "only trusted complete human input resets the automatic request budget" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
            defer s.close();
            const token = try register(&s, a, null);
            s.claim(token);
            const g = try s.begin(a, .background);
            _ = try s.commit(g, turn[1..], 0);
            try settle(&s, token);
        }
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
        defer s.close();
        try t.expect(s.meta.pending_bg.len == 0 and (try s.tree().get(s.meta.head)).kind == .background_result);
        _ = try s.selectHead("alternate", .root, null);
        _ = try s.commit(try s.begin(a, .human), &turn, 0); // untrusted source
        for ([_][]const m.NodeKind{
            turn[1..],
            &.{ .{ .user_message = .{ .text = " \t\n" } }, turn[1] },
            &.{ .{ .user_message = .{ .text = "\u{3000}" } }, turn[1] },
            &.{ .{ .user_message = .{ .text = "\u{a0}" } }, turn[1] },
            &.{ .{ .user_message = .{ .text = " \t\u{3000}\n\u{a0}" } }, turn[1] },
            &.{ turn[0], .{ .model_turn = .{ .status = .incomplete } } },
            &.{ .{ .user_message = .{ .text = "hi\u{3000}there" } }, turn[1] },
        }) |batch| {
            var g = try s.begin(a, .human);
            try t.expectEqual(1, s.meta.auto_used);
            g.reset_auto = true;
            _ = try s.commit(g, batch, 0);
        }
        try t.expect(s.meta.auto_used == 0);
    }
}

test "100 interleaved registrations, cancellations and settlements reuse five slots" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var lifetime = std.heap.ArenaAllocator.init(t.allocator);
    defer lifetime.deinit();
    const branch = m.BlobHash.of("main");
    const hex = branch.hex();
    const receipts = try lifetime.allocator().alloc(S.Settlement, 5);
    var ids = std.StringHashMap(void).init(lifetime.allocator());
    // Fill five, settle the oldest, then register in that slot while the other four stay live.
    for (0..104) |i| {
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        if (i < 100) {
            const slot: u32 = @intCast(i % 5);
            var g = try s.begin(a, .human);
            const id = try lifetime.allocator().print("bg-{d}-1-1", .{@backingInt(g.epoch)});
            try ids.putNoClobber(id, {});
            const call: m.Call = .{ .call_id = id, .args = .{ .command = "watch" } };
            try s.markIntent(g, .{ .call_id = id });
            g.background = .{ .new = &.{.{
                .id = id,
                .slot = slot,
                .timeout_s = 1,
                .command_hash = m.BlobHash.of("job"),
            }} };
            const reg = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = .{ .call_id = id, .exit_code = 0 } } }, 0);
            const token: m.task.Token = .{
                .slot = slot,
                .id = m.BlobHash.of(id),
                .origin_head = reg.head,
                .branch = branch,
                .control = 1,
                .generation = i + 1,
            };
            s.claim(token);
            if (i >= 5) try t.expectError(error.InvalidBackground, s.commitBackground(&.{receipts[slot]}));
            receipts[slot] = .{ .token = token, .result = .{
                .id = id,
                .origin_head = reg.head,
                .branch_ref = &hex,
                .status = .cancelled,
                .exit_code = null,
                .observed_bytes = 0,
                .saved_bytes = 0,
                .duration_ms = 1,
                .archive = null,
                .log_incomplete = false,
            } };
            try t.expectEqual(@min(5, i + 1), s.meta.pending_bg.len);
        }
        if (i < 4) continue;
        const slot: u32 = @intCast((i - 4) % 5);
        const count = s.meta.pending_bg.len;
        try s.markCancel(&.{slot});
        try t.expectEqual(count, s.meta.pending_bg.len);
        for (s.meta.pending_bg) |pending| try t.expectEqual(pending.slot == slot, pending.cancel_requested);
        var receipt = receipts[slot];
        // A racing exit wins over the earlier cancel request on alternating rounds.
        if (i % 2 == 0) {
            receipt.result.status = .exited;
            receipt.result.exit_code = 0;
        }
        _ = try s.commitBackground(&.{receipt});
        try t.expectEqual(count - 1, s.meta.pending_bg.len);
        try t.expectEqual(receipt.result.status, (try s.tree().get(s.meta.head)).kind.background_result.status);
        try t.expectError(error.InvalidBackground, s.commitBackground(&.{receipt}));
        try t.expect(s.local.get(slot) == null and !s.unknown());
    }
    try t.expectEqual(0, s.meta.pending_bg.len);
    try t.expectEqual(100, ids.count());
    for (s.tree().nodes) |node| if (node.kind == .background_result) {
        try t.expect(ids.remove(node.kind.background_result.id));
    };
    try t.expectEqual(0, ids.count());
}

test "fork takes only the published prefix and its assets across branches without touching the writer" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var failure: S.ForkFailure = .{};
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = try tmp.dir.createDirPathOpen(t.io, "live", .{});
    defer src.close(t.io);
    const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
    defer dst.close(t.io);
    var s = try S.create(t.allocator, t.io, src, .{ .git_branch = "old", .git_worktree = "/old", .git_common_dir = "/old/.git" }, init(), .advisor);
    defer s.close();
    const token = try register(&s, a, null);
    s.claim(token);
    var buf: [128]u8 = undefined;
    const bg = try m.task.archivePath(&buf, task_id);
    const file = try S.createBackgroundArchive(t.io, src, task_id);
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "log");
    _ = try s.commitBackground(&.{.{ .token = token, .result = .{
        .id = task_id,
        .origin_head = token.origin_head,
        .branch_ref = &token.branch.hex(),
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 5,
        .observed_bytes = 10,
        .saved_bytes = 3,
        .archive = bg,
        .log_incomplete = true,
    } }});
    const g = try s.begin(a, .human);
    try fs.atomic(t.io, s.working, "context.jsonl", note);
    const secret = try s.putBlob("secret");
    const path = try a.print("artifacts/3-{s}.log", .{m.BlobHash.of("call").hex()});
    try src.writeFile(t.io, .{ .sub_path = path, .data = "raw" });
    try s.markIntent(g, .{ .call_id = "call" });
    const main = try s.commit(g, &.{
        .{ .model_turn = .{ .opaque_blobs = &.{secret}, .tool_calls = &.{.{ .call_id = "call", .args = .{ .command = "true" } }} } },
        .{ .tool_exec = .{ .call_id = "call", .exit_code = 0, .spill_path = try src.realPathFileAlloc(t.io, path, a), .total_bytes = 3 } },
    }, 2);
    try t.expect(main.diagnostic == null);
    _ = try s.selectHead("side", .root, null);
    _ = try s.commit(try s.begin(a, .human), &turn, 3);
    var meta = try S.readMeta(a, t.io, src);
    const baseline = (try s.snapshot(a)).bytes;
    const hidden = try s.commit(try s.begin(a, .human), &turn, 4);
    meta.record_tip = hidden.head;
    meta.unpublished = &.{hidden.head};
    meta.auto_used = 5;
    const prefix = try src.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    _ = try s.commit(try s.begin(a, .human), &turn, 5);
    try fs.atomic(t.io, s.dir, "meta.json", try std.json.Stringify.valueAlloc(a, meta, .{}));
    try src.createDirPath(t.io, "agents/run");
    try src.writeFile(t.io, .{ .sub_path = "agents/run/child.json", .data = "{}" });
    try src.writeFile(t.io, .{ .sub_path = "working/todo.md", .data = "- [>] original" });
    const paths = [_][]const u8{ "meta.json", "session.jsonl", "working/context.jsonl", "agents/run/child.json", path, bg, try a.print("blobs/{s}", .{secret.hex()}), try a.print("blobs/{s}", .{m.BlobHash.of(note).hex()}) };
    var before: [paths.len]fs.Read = undefined;
    for (paths, &before) |p, *r| r.* = try fs.bounded(a, t.io, src, p, 65536);
    try S.fork(t.allocator, t.io, src, "live", dst, &failure);
    for (paths, before) |p, r| try t.expectEqualDeep(r, try fs.bounded(a, t.io, src, p, 65536));
    try S.verify(t.allocator, t.io, dst);
    const copy = try S.readMeta(a, t.io, dst);
    try t.expectEqualStrings("live", copy.fork.?.session);
    try t.expectEqual(meta.head, copy.head);
    try t.expectEqual(meta.epoch, copy.epoch);
    try t.expectEqual(meta.record_tip, copy.record_tip);
    try t.expectEqualDeep(meta.unpublished, copy.unpublished);
    try t.expectEqualDeep(meta.branches, copy.branches);
    try t.expect(copy.git_branch.len == 0 and copy.git_worktree.len == 0 and copy.git_common_dir.len == 0);
    try t.expectEqualStrings(prefix, try dst.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectError(error.FileNotFound, dst.statFile(t.io, "agents", .{}));
    try t.expectError(error.FileNotFound, dst.statFile(t.io, "working/todo.md", .{}));
    for (paths[4..], 4..) |p, i| {
        try t.expectEqualStrings(before[i].bytes, try dst.readFileAlloc(t.io, p, a, .unlimited));
        try t.expectEqual(i >= 6, (try src.statFile(t.io, p, .{})).inode == (try dst.statFile(t.io, p, .{})).inode);
    }
    var resumed = try S.recover(t.allocator, t.io, dst, .{ .git = .{ .git_branch = "new" } }, init().base_env_hash, .{ .role = .advisor });
    defer resumed.close();
    try t.expectEqualStrings("new", resumed.meta.git_branch);
    try t.expectEqualStrings(baseline, try resumed.getBlob(a, copy.context_hash));
    try t.expect(resumed.meta.auto_used == 5);
    try t.expect(!resumed.boundary(hidden.head));
    _ = try resumed.selectHead("main", main.head, null);
}

test "fork refuses live and unknown effects, never acknowledging them" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]bool{ false, true }) |background| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var failure: S.ForkFailure = .{};
        const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
        defer dst.close(t.io);
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        const a = ar.allocator();
        if (background) s.claim(try register(&s, a, null)) else try s.markIntent(try s.begin(a, .human), .{ .call_id = "active" });
        const before = try fs.bounded(a, t.io, tmp.dir, "meta.json", 8192);
        try t.expect(!s.unknown());
        try t.expectError(error.UnsettledEffects, S.fork(t.allocator, t.io, tmp.dir, "source", dst, &failure));
        s.close();
        try t.expectError(error.UnsettledEffects, S.fork(t.allocator, t.io, tmp.dir, "source", dst, &failure));
        try t.expectEqualDeep(before, try fs.bounded(a, t.io, tmp.dir, "meta.json", 8192));
    }
}

test "fork identifies a short archive and refuses a missing blob" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = try tmp.dir.createDirPathOpen(t.io, "source", .{});
    defer src.close(t.io);
    var s = try S.create(t.allocator, t.io, src, .{}, init(), .agent);
    defer s.close();
    const path = try a.print("artifacts/2-{s}.log", .{m.BlobHash.of("tool").hex()});
    try src.createDirPath(t.io, "artifacts");
    try src.writeFile(t.io, .{ .sub_path = path, .data = "short" });
    const g = try s.begin(a, .human);
    const h = try s.putBlob("secret");
    try s.markIntent(g, .{ .call_id = "tool" });
    _ = try s.commit(g, &.{
        .{ .model_turn = .{ .opaque_blobs = &.{h}, .tool_calls = &.{.{ .call_id = "tool", .args = .{ .command = "true" } }} } },
        .{ .tool_exec = .{ .call_id = "tool", .spill_path = path, .total_bytes = 6 } },
    }, 0);
    const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
    defer dst.close(t.io);
    var failure: S.ForkFailure = .{};
    try t.expectError(error.ArchiveSizeMismatch, S.fork(t.allocator, t.io, src, "source", dst, &failure));
    try t.expectEqualStrings(path, failure.path[0..failure.len]);
    try t.expectError(error.FileNotFound, dst.access(t.io, path, .{}));
    try s.blobs.deleteFile(t.io, &h.hex());
    const other = try tmp.dir.createDirPathOpen(t.io, "other", .{});
    defer other.close(t.io);
    try t.expectError(error.FileNotFound, S.fork(t.allocator, t.io, src, "source", other, &failure));
}

test "fork copies a cut foreground log as it is and refuses a damaged one" {
    for ([_]struct { disk: []const u8, total: u64, saved: ?u64 = null, incomplete: bool = true, ok: bool }{
        .{ .disk = "short", .total = 9, .saved = 5, .ok = true },
        .{ .disk = "short", .total = 9, .saved = 6, .ok = false },
        .{ .disk = "short", .total = 9, .ok = true },
        .{ .disk = "", .total = 9, .ok = true },
        .{ .disk = "short", .total = 4, .ok = false },
        .{ .disk = "short", .total = 9, .incomplete = false, .ok = false },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const src = try tmp.dir.createDirPathOpen(t.io, "source", .{});
        defer src.close(t.io);
        var s = try S.create(t.allocator, t.io, src, .{}, init(), .agent);
        defer s.close();
        const path = try a.print("artifacts/2-{s}.log", .{m.BlobHash.of("tool").hex()});
        try src.createDirPath(t.io, "artifacts");
        try src.writeFile(t.io, .{ .sub_path = path, .data = case.disk });
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{ .call_id = "tool" });
        _ = try s.commit(g, &.{
            .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "tool", .args = .{ .command = "true" } }} } },
            .{ .tool_exec = .{ .call_id = "tool", .exit_code = 0, .spill_path = path, .total_bytes = case.total, .log_incomplete = case.incomplete, .saved_bytes = case.saved } },
        }, 0);
        const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
        defer dst.close(t.io);
        var failure: S.ForkFailure = .{};
        const result = S.fork(t.allocator, t.io, src, "source", dst, &failure);
        if (!case.ok) {
            try t.expectError(error.ArchiveSizeMismatch, result);
            continue;
        }
        try result;
        try t.expectEqualStrings(case.disk, try dst.readFileAlloc(t.io, path, a, .unlimited));
        try S.verify(t.allocator, t.io, dst);
    }
}

test "fork without a watermark keeps all complete records but still verifies their hashes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var failure: S.ForkFailure = .{};
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    _ = try s.commit(try s.begin(a, .human), &turn, 1);
    _ = try s.selectHead("main", .root, null);
    var meta = s.meta;
    meta.record_tip = null;
    try fs.atomic(t.io, s.dir, "meta.json", try std.json.Stringify.valueAlloc(a, meta, .{}));
    const bytes = try s.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    try s.journal.writePositionalAll(t.io, "partial", bytes.len);
    const copy = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
    defer copy.close(t.io);
    try S.fork(t.allocator, t.io, tmp.dir, "source", copy, &failure);
    try t.expectEqualStrings(bytes, try copy.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectEqual(null, (try S.readMeta(a, t.io, copy)).record_tip);
    try s.journal.writePositionalAll(t.io, "HELLO", std.mem.find(u8, bytes, "hello").?);
    const bad = try tmp.dir.createDirPathOpen(t.io, "bad", .{});
    defer bad.close(t.io);
    try t.expectError(error.RecordHashMismatch, S.fork(t.allocator, t.io, tmp.dir, "source", bad, &failure));
}

test "fork does not follow a blob symlink even if its target has the expected hash" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const src = try tmp.dir.createDirPathOpen(t.io, "source", .{});
    defer src.close(t.io);
    const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
    defer dst.close(t.io);
    var s = try S.create(t.allocator, t.io, src, .{}, init(), .agent);
    defer s.close();
    // The baseline reaches hardLink without a prior node reference opening it.
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const bytes = (try s.snapshot(ar.allocator())).bytes;
    try s.blobs.writeFile(t.io, .{ .sub_path = "target", .data = bytes });
    try s.blobs.symLink(t.io, "target", &s.meta.context_hash.hex(), .{});
    var failure: S.ForkFailure = .{};
    try t.expectError(error.NotRegular, S.fork(t.allocator, t.io, src, "source", dst, &failure));
}

// Build the wire payload independently, including the tag in the digest.
fn filesLine(a: std.mem.Allocator, head: m.NodeId) ![]const u8 {
    const payload = try std.json.Stringify.valueAlloc(a, .{ .turn_files = m.TurnFiles{ .head = head } }, .{});
    return a.print("{{\"hash\":\"{s}\",\"nodes\":[],{s}\n", .{ m.BlobHash.of(payload).hex(), payload[1..] });
}

const CountBatches = struct {
    count: usize = 0,

    pub fn record(self: *@This(), nodes: []const m.EventNode) !void {
        try t.expect(nodes.len > 0);
        self.count += 1;
    }
};

test "turn files rehashed against an unpublished batch fail recovery and stream but not later export" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var last: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const hidden = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
        _ = try s.selectHead("main", .root, null);
        try s.journal.writePositionalAll(t.io, try filesLine(a, hidden), try s.journal.length(t.io));
        last = (try s.commit(try s.begin(a, .human), &turn, 2)).head;
        try s.journal.writePositionalAll(t.io, try filesLine(a, last), try s.journal.length(t.io));
        s.meta.unpublished = &.{hidden};
        try t.expectError(error.InvalidTurnHead, s.appendTurnFiles(.{ .head = hidden }));
        try fs.atomic(t.io, s.dir, "meta.json", try std.json.Stringify.valueAlloc(a, s.meta, .{}));
    }
    var log = std.Io.Writer.Allocating.init(a);
    try t.expectError(error.InvalidTurnHead, S.writeLog(t.allocator, t.io, tmp.dir, &log.writer));
    try t.expectError(error.InvalidTurnHead, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
    var count: CountBatches = .{};
    try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
    const sv = try S.inventory.read(a, t.io, tmp.dir);
    const e = try S.inventory.exportOf(a, "demo", &sv);
    try t.expect(!e.complete);
    try t.expectEqual(1, e.incomplete.len);
    try t.expectEqual(3, e.incomplete[0].line);
    try t.expectEqualStrings("InvalidTurnHead", e.incomplete[0].reason);
    try t.expectEqualStrings("world", e.last_answer.?);
    try t.expectEqual(1, e.changed_files.len);
    try t.expectEqual(last, e.changed_files[0].head);
}

test "turn files fork retains both branches behind the tip, not a torn tail or the next batch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const main = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    try s.appendTurnFiles(.{ .head = main });
    _ = try s.selectHead("side", .root, null);
    const side = (try s.commit(try s.begin(a, .human), &turn, 2)).head;
    try s.appendTurnFiles(.{ .head = side });
    _ = try s.selectHead("main", main, null);
    const pinned = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    const prefix = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    for ([_][]const u8{ "torn", "unparseable", "advanced" }, 0..) |name, i| {
        try s.journal.setLength(t.io, prefix.len);
        if (i == 1) try s.journal.writePositionalAll(t.io, "\x00\x00\x00\n", prefix.len);
        if (i == 2) {
            const next = (try s.commit(try s.begin(a, .human), &turn, 3)).head;
            try s.appendTurnFiles(.{ .head = next });
            try fs.atomic(t.io, s.dir, "meta.json", pinned);
        }
        try s.journal.writePositionalAll(t.io, "{\"torn", try s.journal.length(t.io));
        const dst = try tmp.dir.createDirPathOpen(t.io, name, .{});
        defer dst.close(t.io);
        var failure: S.ForkFailure = .{};
        try S.fork(t.allocator, t.io, tmp.dir, "source", dst, &failure);
        try t.expectEqualStrings(prefix, try dst.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
        var count: CountBatches = .{};
        try t.expect(try S.inventory.stream(t.allocator, t.io, dst, &count));
        try t.expectEqual(3, count.count);
        var copy = try S.recover(t.allocator, t.io, dst, .{}, init().base_env_hash, .{});
        defer copy.close();
        for ([_]m.NodeId{ main, side }) |head| {
            _ = try copy.selectHead(if (head == main) "main" else "side", head, null);
            const sv = try S.inventory.read(a, t.io, dst);
            const e = try S.inventory.exportOf(a, "demo", &sv);
            try t.expect(e.complete);
            try t.expectEqual(1, e.changed_files.len);
            try t.expectEqual(head, e.changed_files[0].head);
        }
    }
}

test "turn files contribute to offline JSON but not Markdown, node logs or the run handoff" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    const facts: S.inventory.RunFacts = .{
        .launch_path = "/",
        .start_head = 0,
        .stop_reason = .done,
        .status = "done",
        .effects_unknown = false,
        .limits_crossed = &.{},
        .usage = .{ .own = .{}, .children_cost_microusd = null, .elapsed_ms = 1 },
        .changed_files = .{ .git_head_start = null, .git_head_end = null, .paths = &.{.{ .path = "preexisting", .status = "M", .preexisting = true }}, .truncated = false },
    };
    var output: [2][]const u8 = undefined;
    for (&output, 0..) |*out, i| {
        if (i != 0) try s.appendTurnFiles(.{ .head = head });
        const sv = try S.inventory.read(a, t.io, tmp.dir);
        const e = try S.inventory.exportOf(a, "demo", &sv);
        const handoff = try S.inventory.handoffOf(a, "demo", &sv, facts);
        var buf = std.Io.Writer.Allocating.init(a);
        try S.inventory.render(&buf.writer, e, true);
        try S.writeLog(t.allocator, t.io, tmp.dir, &buf.writer);
        try std.json.Stringify.value(handoff, .{}, &buf.writer);
        out.* = buf.written();
        const json = try std.json.Stringify.valueAlloc(a, e, .{});
        try t.expect(std.mem.find(u8, json, if (i == 0) "\"changed_files\":[]" else "\"changed_files\":[{\"head\":2,") != null);
    }
    try t.expectEqualStrings(output[0], output[1]);
}

test "turn files sort headers, omit hunks and export in lineage order without publishing a batch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const first = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    const second = (try s.commit(try s.begin(a, .human), &turn, 2)).head;
    const third = (try s.commit(try s.begin(a, .human), &turn, 3)).head;
    const meta = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    const before = (try s.snapshot(a)).bytes;
    try t.expectError(error.InvalidTurnHead, s.appendTurnFiles(.{ .head = .root }));
    try t.expectError(error.InvalidTurnHead, s.appendTurnFiles(.{ .head = @fromBackingInt(1) }));
    try t.expectError(error.InvalidTurnFiles, s.appendTurnFiles(.{ .head = first, .files = &.{ .{ .path = "a", .status = .A }, .{ .path = "a", .status = .D } } }));
    try s.appendTurnFiles(.{ .head = third, .state = .not_git, .reason = "not a Git work tree" });
    try s.appendTurnFiles(.{ .head = second, .state = .unavailable, .reason = "timeout" });
    try s.appendTurnFiles(.{ .head = first, .files = &.{
        .{ .path = "src/界.zig", .status = .M, .added = 3, .deleted = 1, .hunks = "@@ private patch" },
        .{ .path = "a\nfile", .status = .unknown, .reason = "file too large" },
    } });
    try t.expectError(error.DuplicateTurnFiles, s.appendTurnFiles(.{ .head = first }));
    try t.expectEqualStrings(meta, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
    try t.expectEqualStrings(before, (try s.snapshot(a)).bytes);
    try t.expectEqual(4, s.ends.items.len);
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    try t.expect(std.mem.find(u8, journal, "hunks") == null and std.mem.find(u8, journal, "private patch") == null);
    const e = try S.inventory.exportOf(a, "demo", &try S.inventory.read(a, t.io, tmp.dir));
    try t.expect(e.complete);
    try t.expectEqual(3, e.changed_files.len);
    const f = e.changed_files[0];
    try t.expectEqual(first, f.head);
    try t.expectEqualStrings("a\nfile", f.files[0].path);
    try t.expect(f.files[0].added == null and f.files[0].status == .unknown);
    try t.expectEqualStrings("src/界.zig", f.files[1].path);
    try t.expectEqual(3, f.files[1].added.?);
    try t.expectEqual(.unavailable, e.changed_files[1].state);
    try t.expectEqual(.not_git, e.changed_files[2].state);
}

test "turn files cap the whole encoded line and keep only complete entries" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    for ([_][]const u8{ "", &@as([200]u8, @splat(1)) }) |suffix| {
        const head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
        var files: [201]m.TurnFiles.File = undefined;
        for (&files, 0..) |*file, i| file.* = .{ .path = try a.print("{d:0>3}{s}", .{ i, suffix }), .status = .A, .added = 1, .deleted = 0 };
        const offset = try s.journal.length(t.io);
        try s.appendTurnFiles(.{ .head = head, .files = &files });
        try t.expect(try s.journal.length(t.io) - offset <= 65536 + 1);
        const sv = try S.inventory.peek(a, t.io, tmp.dir);
        const e = try S.inventory.exportOf(a, "demo", &sv);
        const f = e.changed_files[e.changed_files.len - 1];
        try t.expectEqual(head, f.head);
        try t.expect(f.truncated);
        if (suffix.len == 0) try t.expectEqual(200, f.files.len) else try t.expect(f.files.len > 0 and f.files.len < 200);
        for (f.files, 0..) |file, i| try t.expectEqualStrings(files[i].path, file.path);
    }
    try S.verify(t.allocator, t.io, tmp.dir);
}

test "a session whose first files cannot be written leaves none, and keeps its lock to the end" {
    const Io = std.Io;
    const Fault = struct {
        var renames: usize = 0;
        var unlocked: usize = 0;

        fn write(_: ?*anyopaque, _: Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) Io.File.WritePositionalError!usize {
            return error.NoSpaceLeft;
        }

        fn mkdir(ctx: ?*anyopaque, dir: Io.Dir, path: []const u8, mode: Io.Dir.Permissions) Io.Dir.CreateDirError!void {
            if (std.mem.eql(u8, path, "working")) return error.NoSpaceLeft;
            return t.io.vtable.dirCreateDir(ctx, dir, path, mode);
        }

        fn rename(ctx: ?*anyopaque, old: Io.Dir, from: []const u8, new: Io.Dir, to: []const u8) Io.Dir.RenameError!void {
            if (renames == 0) return error.NoSpaceLeft;
            renames -= 1;
            return t.io.vtable.dirRename(ctx, old, from, new, to);
        }

        fn delete(ctx: ?*anyopaque, dir: Io.Dir, path: []const u8) Io.Dir.DeleteFileError!void {
            if (std.mem.eql(u8, path, "session.jsonl") and !(S.inventory.running(t.io, dir) catch false)) unlocked += 1;
            return t.io.vtable.dirDeleteFile(ctx, dir, path);
        }
    };
    for ([_]enum { directory, journal, meta, context }{ .directory, .journal, .meta, .context }) |at| {
        errdefer std.debug.print("fault: {t}\n", .{at});
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(t.io, .{ .sub_path = S.inventory.name_file, .data = "kept" });
        var ops = t.io.vtable.*;
        ops.dirDeleteFile = Fault.delete;
        Fault.unlocked = 0;
        switch (at) {
            .directory => ops.dirCreateDir = Fault.mkdir,
            .journal => ops.fileWritePositional = Fault.write,
            .meta, .context => {
                ops.dirRename = Fault.rename;
                Fault.renames = if (at == .meta) 0 else 1;
            },
        }
        try t.expectError(error.NoSpaceLeft, S.create(t.allocator, .{ .userdata = t.io.userdata, .vtable = &ops }, tmp.dir, .{}, init(), .agent));
        var it = tmp.dir.iterate();
        while (try it.next(t.io)) |entry| try t.expectEqualStrings(S.inventory.name_file, entry.name);
        try t.expectEqual(0, Fault.unlocked);
        // A journal that was already there is another session's.
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        try t.expectError(error.PathAlreadyExists, S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent));
        try S.verify(t.allocator, t.io, tmp.dir);
    }
}

test "a new session refuses files that were already there, and a failed start keeps them" {
    for ([_]enum { meta, blobs, link }{ .meta, .blobs, .link }) |case| {
        errdefer std.debug.print("case: {t}\n", .{case});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(t.io, "session");
        try tmp.dir.createDirPath(t.io, "other");
        try tmp.dir.writeFile(t.io, .{ .sub_path = "other/context.jsonl", .data = "kept" });
        const dir = try tmp.dir.openDir(t.io, "session", .{ .iterate = true });
        defer dir.close(t.io);
        const name: []const u8, const kept: []const u8 = switch (case) {
            .meta => .{ "meta.json", "meta.json" },
            .blobs => .{ "blobs", "blobs/old" },
            .link => .{ "working", "working/context.jsonl" },
        };
        switch (case) {
            .meta => {},
            .blobs => try dir.createDir(t.io, "blobs", .default_dir),
            .link => try dir.symLink(t.io, "../other", "working", .{ .is_directory = true }),
        }
        if (case != .link) try dir.writeFile(t.io, .{ .sub_path = kept, .data = "kept" });
        try t.expectError(error.PathAlreadyExists, S.create(t.allocator, t.io, dir, .{}, init(), .agent));
        const left = try dir.readFileAlloc(t.io, kept, t.allocator, .unlimited);
        defer t.allocator.free(left);
        try t.expectEqualStrings("kept", left);
        // Everything the failed start made is gone.
        var it = dir.iterate();
        while (try it.next(t.io)) |entry| try t.expectEqualStrings(name, entry.name);
    }
}

test "turn annotations roll back a short write and require recovery if truncation fails" {
    const Io = std.Io;
    const Fault = struct {
        fn partial(_: ?*anyopaque, file: Io.File, _: []const u8, data: []const []const u8, _: usize, offset: u64) Io.File.WritePositionalError!usize {
            if (data[0].len <= 1) return error.NoSpaceLeft;
            return file.writePositional(t.io, &.{data[0][0 .. data[0].len - 1]}, offset);
        }

        fn fail(_: ?*anyopaque, _: Io.File, _: u64) Io.File.SetLengthError!void {
            return error.InputOutput;
        }
    };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]enum { files, end }{ .files, .end }) |kind| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var end: u64 = undefined;
        var head: m.NodeId = undefined;
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
            defer s.close();
            var ops = t.io.vtable.*;
            ops.fileWritePositional = Fault.partial;
            for ([_]bool{ false, true }) |broken| {
                head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
                end = try s.journal.length(t.io);
                if (broken) ops.fileSetLength = Fault.fail;
                s.io.vtable = &ops;
                switch (kind) {
                    .files => try t.expectError(error.NoSpaceLeft, s.appendTurnFiles(.{ .head = head })),
                    .end => try t.expectError(error.NoSpaceLeft, s.appendTurnEnd(.{ .head = head, .origin = .human, .stop_reason = .done })),
                }
                s.io = t.io;
                try t.expectEqual(head, s.meta.head);
                try t.expect(if (kind == .files) !s.turn_files.contains(head) else !s.hasTurnEnd(head));
                try t.expectEqual(!broken, end == try s.journal.length(t.io));
            }
            try t.expectError(error.ReopenRequired, s.begin(a, .human));
        }
        var copy = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
        defer copy.close();
        try t.expectEqual(head, copy.meta.head);
        try t.expectEqual(end, try copy.journal.length(t.io));
        try t.expectEqual(@as(usize, 0), if (kind == .files) copy.turn_files.count() else copy.turn_ends.count());
    }
}

test "turn files reject a changed digest, oversized line and duplicate head in every reader" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    const offset = try s.journal.length(t.io);
    const line = try filesLine(a, head);
    const corrupt = try std.mem.replaceOwned(u8, a, line, "false", "true");
    const padded = try a.alloc(u8, 65536);
    @memset(padded, ' ');
    const cases = [_]struct { bytes: []const u8, err: anyerror }{
        .{ .bytes = corrupt, .err = error.RecordHashMismatch },
        .{ .bytes = try std.mem.concat(a, u8, &.{ padded, line }), .err = error.RecordTooLarge },
        .{ .bytes = try std.mem.concat(a, u8, &.{ line, line }), .err = error.DuplicateTurnFiles },
    };
    for (cases) |case| {
        try s.journal.setLength(t.io, offset);
        try s.journal.writePositionalAll(t.io, case.bytes, offset);
        try t.expectError(case.err, S.verify(t.allocator, t.io, tmp.dir));
        var count: CountBatches = .{};
        try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
        const sv = try S.inventory.peek(a, t.io, tmp.dir);
        try t.expectEqual(1, sv.bad.len);
        try t.expectEqualStrings(@errorName(case.err), sv.bad[0].reason);
        const e = try S.inventory.exportOf(a, "demo", &sv);
        try t.expectEqual(@as(usize, @intFromBool(case.err == error.DuplicateTurnFiles)), e.changed_files.len);
    }
}

test "turn files reject an unpublished ancestor even off the selected branch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const hidden = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
        _ = try s.commit(try s.begin(a, .human), &turn, 2);
        const child = (try s.commit(try s.begin(a, .human), &turn, 3)).head;
        _ = try s.selectHead("main", .root, null);
        s.meta.unpublished = &.{hidden};
        try fs.atomic(t.io, s.dir, "meta.json", try std.json.Stringify.valueAlloc(a, s.meta, .{}));
        try S.verify(t.allocator, t.io, tmp.dir);
        try t.expectError(error.InvalidMeta, s.appendTurnFiles(.{ .head = child }));
        try s.journal.writePositionalAll(t.io, try filesLine(a, child), try s.journal.length(t.io));
    }
    try t.expectError(error.InvalidMeta, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
    const sv = try S.inventory.peek(a, t.io, tmp.dir);
    try t.expectEqual(1, sv.bad.len);
    try t.expectEqual(5, sv.bad[0].line);
    try t.expectEqualStrings("InvalidMeta", sv.bad[0].reason);
    var count: CountBatches = .{};
    try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
}

test "turn files still verify when inventory cannot read meta" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    try s.appendTurnFiles(.{ .head = head });
    try fs.atomic(t.io, s.dir, "meta.json", "{");
    var count: CountBatches = .{};
    try t.expect(try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
    try t.expectEqual(2, count.count);
    const sv = try S.inventory.peek(a, t.io, tmp.dir);
    try t.expect(sv.meta_error != null);
    try t.expectEqual(0, sv.bad.len);
    try s.journal.writePositionalAll(t.io, try filesLine(a, head), try s.journal.length(t.io));
    try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
}

test "turn files payloads do not stay resident after append or recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var meter = t.FailingAllocator.init(t.allocator, .{});
    const payload: [48 * 1024]u8 = @splat('a');
    var head: m.NodeId = undefined;
    var baseline: usize = undefined;
    {
        var s = try S.create(meter.allocator(), t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        head = (try s.commit(try s.begin(ar.allocator(), .human), &turn, 1)).head;
        baseline = meter.allocated_bytes - meter.freed_bytes;
        try s.appendTurnFiles(.{ .head = head, .state = .unavailable, .reason = &payload });
        try t.expect(meter.allocated_bytes - meter.freed_bytes < baseline + payload.len);
    }
    var copy = try S.recover(meter.allocator(), t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer copy.close();
    try t.expect(copy.turn_files.contains(head));
    try t.expect(meter.allocated_bytes - meter.freed_bytes < baseline + payload.len);
}

// Pause a writer after a real sync. Let the fork run until it either finishes
// or has to wait for the writer, then report a late I/O error to the writer.
const LateFailure = struct {
    const Io = std.Io;
    threaded: Io.Threaded,
    start: Io.Event = .unset,
    synced: Io.Event = .unset,
    release: Io.Event = .unset,

    fn from(ctx: ?*anyopaque) *LateFailure {
        const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx));
        return @fieldParentPtr("threaded", threaded);
    }

    fn install(self: *LateFailure, ops: *Io.VTable) Io {
        var io = self.threaded.io();
        ops.* = io.vtable.*;
        ops.fileSync = sync;
        io.vtable = ops;
        return io;
    }

    fn sync(ctx: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        try file.sync(t.io);
        const self = from(ctx);
        if (self.synced.isSet()) return;
        self.synced.set(t.io);
        try self.release.wait(t.io);
        return error.InputOutput;
    }

    fn lock(ctx: ?*anyopaque, file: Io.File, mode: Io.File.Lock) Io.File.LockError!void {
        if (try file.tryLock(t.io, mode)) return;
        from(ctx).release.set(t.io);
        try file.lock(t.io, mode);
    }

    fn startAndWaitForSync(self: *LateFailure) void {
        self.start.set(t.io);
        self.synced.waitUncancelable(t.io);
    }

    fn unlock(ctx: ?*anyopaque, file: Io.File) void {
        file.unlock(t.io);
        // The fork has pinned EOF but cannot read until the new line is on disk.
        from(ctx).startAndWaitForSync();
    }

    fn append(self: *LateFailure, s: *S, head: m.NodeId) !void {
        defer self.synced.set(t.io);
        try self.start.wait(t.io);
        try s.appendTurnFiles(.{ .head = head });
    }

    fn failTruncate(_: ?*anyopaque, _: Io.File, _: u64) Io.File.SetLengthError!void {
        return error.InputOutput;
    }
};

test "turn files fork never inherits a live append that rolls back" {
    try expectForkRollback(.before_pin);
}

test "turn files fork excludes a live append after pinning EOF" {
    try expectForkRollback(.after_pin);
}

fn expectForkRollback(append: enum { before_pin, after_pin }) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dst = try tmp.dir.createDirPathOpen(t.io, "fork", .{});
    defer dst.close(t.io);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
    defer s.close();
    const head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    const prefix = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    var fault: LateFailure = .{ .threaded = .init(t.allocator, .{}) };
    defer fault.threaded.deinit();
    var ops: std.Io.VTable = undefined;
    s.io = fault.install(&ops);
    defer s.io = t.io;
    var writer = try t.io.concurrent(LateFailure.append, .{ &fault, &s, head });
    defer {
        fault.start.set(t.io);
        fault.release.set(t.io);
        _ = writer.await(t.io) catch {};
    }
    var fork_io = fault.threaded.io();
    var fork_ops = fork_io.vtable.*;
    fork_io.vtable = &fork_ops;
    switch (append) {
        .before_pin => {
            fork_ops.fileLock = LateFailure.lock;
            fault.startAndWaitForSync();
        },
        .after_pin => fork_ops.fileUnlock = LateFailure.unlock,
    }
    var failure: S.ForkFailure = .{};
    try S.fork(t.allocator, fork_io, tmp.dir, "source", dst, &failure);
    if (append == .after_pin) try t.expect(try s.journal.length(t.io) > prefix.len);
    fault.release.set(t.io);
    try t.expectError(error.InputOutput, writer.await(t.io));
    try t.expectEqualStrings(prefix, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    try t.expectEqualStrings(prefix, try dst.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    const sv = try S.inventory.peek(a, t.io, dst);
    const e = try S.inventory.exportOf(a, "fork", &sv);
    try t.expectEqual(0, e.changed_files.len);
}

test "turn files index agrees with recovery after a late sync error" {
    for ([_]bool{ false, true }) |broken| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        var head: m.NodeId = undefined;
        var indexed: bool = undefined;
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
            defer s.close();
            head = (try s.commit(try s.begin(ar.allocator(), .human), &turn, 1)).head;
            var fault: LateFailure = .{ .threaded = .init(t.allocator, .{}), .release = .is_set };
            defer fault.threaded.deinit();
            var ops: std.Io.VTable = undefined;
            s.io = fault.install(&ops);
            if (broken) ops.fileSetLength = LateFailure.failTruncate;
            defer s.io = t.io;
            try t.expectError(error.InputOutput, s.appendTurnFiles(.{ .head = head }));
            indexed = s.turn_files.contains(head);
            if (broken) try t.expectError(error.ReopenRequired, s.begin(ar.allocator(), .human));
        }
        var copy = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
        defer copy.close();
        try t.expectEqual(broken, copy.turn_files.contains(head));
        try t.expectEqual(indexed, copy.turn_files.contains(head));
    }
}

test "turn files reread rejects a mixed record of the same length and annotation hash" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var head: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        head = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
        try s.appendTurnFiles(.{ .head = head, .state = .unavailable, .reason = "timeout" });
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const cut = std.mem.findScalarLast(u8, journal[0 .. journal.len - 1], '\n').? + 1;
    const line = journal[cut .. journal.len - 1];
    const batch = if (std.mem.findScalarLast(u8, journal[0 .. cut - 1], '\n')) |i| i + 1 else 0;
    const node = try std.json.Stringify.valueAlloc(a, (try S.Record.parse(a, journal[batch .. cut - 1])).nodes[0], .{});
    const at = std.mem.find(u8, line, "\"nodes\":[]").? + "\"nodes\":[".len;
    // JSON whitespace pads the annotation: the same record, indexed on recovery.
    const padding = try a.alloc(u8, node.len);
    @memset(padding, ' ');
    const padded = try std.mem.concat(a, u8, &.{ journal[0..cut], line[0..at], padding, line[at..], "\n" });
    const mixed = try std.mem.concat(a, u8, &.{ journal[0..cut], line[0..at], node, line[at..], "\n" });
    try t.expectEqual(padded.len, mixed.len);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = padded });
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{});
    defer s.close();
    try t.expect(try s.turnFiles(a, head) != null);
    // A node replaces the padding; the annotation and its hash are unchanged.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = mixed });
    try t.expectEqual(head, (try S.Record.parse(a, mixed[cut..])).turn_files.?.head);
    try t.expectError(error.JournalChanged, s.turnFiles(a, head));
}

test "S1 accepts five registrations and recovers disarmed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        var g = try s.begin(a, .human);
        const call: m.Call = .{ .call_id = "five", .args = .{ .command = "watch" } };
        try s.markIntent(g, .{ .call_id = call.call_id });
        const regs = try a.alloc(S.Registration, 5);
        for (regs, 1..) |*r, i| r.* = .{ .slot = @intCast(5 - i), .id = try a.print("bg-2-1-{d}", .{i}), .timeout_s = 1, .command_hash = m.BlobHash.of("watch") };
        g.background = .{ .new = regs };
        _ = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = .{ .call_id = call.call_id, .exit_code = 0 } } }, 1);
        for (s.meta.pending_bg, 0..) |p, i| try t.expectEqual(i, p.slot);
    }
    var restored = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer restored.close();
    try t.expect(restored.unknown());
    try t.expectEqual(5, try restored.acknowledgeEffects(&.{}));
}

test "S1 exclusive GC protects pending archives until ack" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        _ = try register(&s, ar.allocator(), null);
        (try S.createBackgroundArchive(t.io, s.dir, task_id)).close(t.io);
        (try S.createBackgroundArchive(t.io, s.dir, "bg-2-1-2")).close(t.io);
    }
    var other: [128]u8 = undefined;
    const orphan = try m.task.archivePath(&other, "bg-2-1-2");
    try S.verify(t.allocator, t.io, tmp.dir);
    try tmp.dir.access(t.io, orphan, .{});
    var restored = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer restored.close();
    try tmp.dir.access(t.io, path, .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, orphan, .{}));
    _ = try restored.acknowledgeEffects(&.{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, path, .{}));
}

test "S1 metadata ceiling and one over" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var meta = s.meta;
    const pending = try a.alloc(S.PendingBg, 65537);
    const hash = m.BlobHash.of("job").hex();
    for (pending, 0..) |*p, i| {
        const epoch = std.math.maxInt(u64) - i;
        p.* = .{ .slot = @intCast(i), .id = try a.print("bg-{d}-1024-16", .{epoch}), .origin_epoch = epoch, .origin_head = @fromBackingInt(std.math.maxInt(u64)), .branch = &@as([96]u8, @splat('b')), .timeout_s = 86400, .command_sha256 = &hash, .cancel_requested = false };
    }
    for ([_]usize{ 65536, 65537 }) |n| {
        meta.pending_bg = pending[0..n];
        const bytes = try std.json.Stringify.valueAlloc(a, meta, .{});
        try t.expect(bytes.len > m.context.max_bytes and bytes.len <= 40 * 1024 * 1024);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = bytes });
        var read = std.heap.ArenaAllocator.init(t.allocator);
        defer read.deinit();
        const result = S.readMeta(read.allocator(), t.io, tmp.dir);
        if (n == 65536) {
            try t.expectEqual(n, (try result).pending_bg.len);
            const sv = try S.inventory.peek(read.allocator(), t.io, tmp.dir);
            try t.expectEqual(n, sv.meta.?.pending_bg.len);
            const exported = try S.inventory.exportOf(read.allocator(), "test", &sv);
            try t.expect(exported.meta_error == null);
        } else try t.expectError(error.InvalidMeta, result);
    }
}

test "S1 synthetic reverse pure batch fits journal and projection at ceiling" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const count = 65536;
    const branch = m.BlobHash.of("main");
    const hex = branch.hex();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const origin = try register(&s, a, null);
        const pending = try a.alloc(S.PendingBg, count);
        const receipts = try a.alloc(S.Settlement, count + 1);
        // Share one checked origin to isolate settlement scaling from foreground turns.
        s.meta.epoch = @fromBackingInt(std.math.maxInt(u64) - 2);
        try s.local.ensureTotalCapacity(t.allocator, count);
        for (pending, 0..) |*p, i| {
            const epoch = @backingInt(s.meta.epoch) - i;
            const id = try a.print("bg-{d}-1-16", .{epoch});
            p.* = s.meta.pending_bg[0];
            p.slot = @intCast(i);
            p.id = id;
            p.origin_epoch = epoch;
            var token = origin;
            token.slot = p.slot;
            token.id = m.BlobHash.of(id);
            var path: [128]u8 = undefined;
            receipts[count - 1 - i] = .{ .token = token, .result = .{ .id = id, .origin_head = origin.origin_head, .branch_ref = &hex, .status = .exited, .exit_code = 255, .duration_ms = std.math.maxInt(u64), .observed_bytes = std.math.maxInt(u64), .saved_bytes = std.math.maxInt(u64) - 1, .cut = .archive_total, .cut_offset = std.math.maxInt(u64) - 1, .archive_error = .sync, .archive = try a.dupe(u8, try m.task.archivePath(&path, id)), .log_incomplete = true } };
        }
        s.meta.pending_bg = pending;
        for (receipts[0..count]) |item| s.claim(item.token);
        const before = try s.journal.length(t.io);
        try t.expectError(error.InvalidBatch, s.commitBackground(receipts));
        try t.expectEqual(before, try s.journal.length(t.io));
        const budget = try s.commitBackground(receipts[0..count]);
        try t.expect(budget.file.bytes <= count * 82 + 4096);
        try t.expect(try s.journal.length(t.io) - before <= count * 962 + 1024);
        try t.expectEqualStrings(pending[count - 1].id, s.nodes.items[s.nodes.items.len - 1].kind.background_result.id);
        try t.expectEqual(0, s.local.count());
    }
    try S.verify(t.allocator, t.io, tmp.dir);
}

test "S1 raw metadata cannot borrow pending space for padding" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    _ = try register(&s, a, null);
    const raw = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    const at = std.mem.find(u8, raw, "\"slot\"").?;
    const pad = try a.alloc(u8, m.context.max_bytes);
    @memset(pad, ' ');
    for ([_][]const u8{ try std.mem.concat(a, u8, &.{ raw[0..at], pad[0..512], raw[at..] }), try std.mem.concat(a, u8, &.{ raw, pad }) }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = bad });
        try t.expectError(error.InvalidMeta, S.readMeta(a, t.io, tmp.dir));
    }
}

test "S1 257 registrations claim the highest sparse slot and cancel across calls" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const regs = try a.alloc(S.Registration, 16);
        for (0..17) |batch| {
            var g = try s.begin(a, .human);
            const call: m.Call = .{ .call_id = try a.print("reg-{d}", .{batch}), .args = .{ .command = "watch" } };
            try s.markIntent(g, .{ .call_id = call.call_id });
            const group = regs[0..if (batch == 16) @as(usize, 1) else 16];
            for (group, 0..) |*r, i| r.* = .{
                .slot = if (batch == 0 and i == 0) 65535 else @intCast(batch * 16 + i),
                .id = try a.print("bg-{d}-1-{d}", .{ @backingInt(g.epoch), i + 1 }),
                .timeout_s = 86400,
                .command_hash = m.BlobHash.of("job"),
            };
            g.background = .{ .new = group, .cancel = if (batch == 16) &.{65535} else &.{} };
            const result = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = .{ .call_id = call.call_id, .exit_code = 0 } } }, 1);
            for (group) |r| s.claim(.{ .slot = r.slot, .generation = r.slot, .control = 1, .origin_head = result.head, .branch = m.BlobHash.of("main"), .id = m.BlobHash.of(r.id) });
        }
        try t.expectEqual(257, s.meta.pending_bg.len);
        try t.expect(s.meta.pending_bg[256].cancel_requested and !s.unknown());
        try t.expectError(error.InvalidTask, s.markCancel(&.{ 256, 65536 }));
        try t.expect(!s.meta.pending_bg[255].cancel_requested);
        try s.markCancel(&.{256});
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer s.close();
    try t.expect(s.unknown() and s.meta.pending_bg[255].cancel_requested);
    try t.expectEqual(257, try s.acknowledgeEffects(&.{}));
}
test "S1 preserve any published spill_path that openArchive resolves" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        (try S.createBackgroundArchive(t.io, s.dir, task_id)).close(t.io);
        const g = try s.begin(a, .human);
        try s.markIntent(g, .{ .call_id = "call" });
        _ = try s.commit(g, &.{
            .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "call", .args = .{ .command = "true" } }} } },
            .{ .tool_exec = .{ .call_id = "call", .exit_code = 0, .spill_path = path, .total_bytes = 0 } },
        }, 1);
        (try s.openArchive(path)).close(t.io);
    }
    var restored = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer restored.close();
    (try restored.openArchive(path)).close(t.io);
}

test "S1 GC defers uncertain intent archives and leaves unrelated entries alone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    const link = try a.print("artifacts/2-{s}.log", .{m.BlobHash.of("link").hex()});
    var users: [2][]const u8 = undefined;
    for (&users, [_][]const u8{ "waiting", "lost" }) |*log, id| log.* = try a.print("artifacts/2-{s}.log", .{m.BlobHash.of(id).hex()});
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        try s.markIntent(try s.begin(a, .human), .{ .call_id = "unfinished" });
        (try S.createBackgroundArchive(t.io, s.dir, task_id)).close(t.io);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "artifacts/notes.log", .data = "keep" });
        try tmp.dir.symLink(t.io, "notes.log", link, .{});
        for (users) |log| try tmp.dir.writeFile(t.io, .{ .sub_path = log, .data = "full" });
    }
    var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer s.close();
    try tmp.dir.access(t.io, path, .{});
    // A result that still waits for a message keeps its log.
    _ = try s.acknowledgeEffects(&.{.{ .call_id = "waiting", .exit_code = 0, .spill_path = users[0] }});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, path, .{}));
    try tmp.dir.access(t.io, users[0], .{});
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, users[1], .{}));
    try tmp.dir.access(t.io, link, .{});
}

test "S3 sparse archive survives wide counters, then replays after deletion" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const size: u64 = (1 << 32) + 31;
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, task_id);
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const token = try register(&s, a, null);
        s.claim(token);
        const f = try S.createBackgroundArchive(t.io, s.dir, task_id);
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "end", size - 3);
        const opened = try s.openArchive(path);
        defer opened.close(t.io);
        var bytes: [3]u8 = undefined;
        try t.expectEqual(3, try opened.readPositionalAll(t.io, &bytes, size - 3));
        try t.expectEqualStrings("end", &bytes);
        _ = try s.commitBackground(&.{.{ .token = token, .result = .{
            .id = task_id,
            .origin_head = token.origin_head,
            .branch_ref = &token.branch.hex(),
            .status = .exited,
            .exit_code = 0,
            .observed_bytes = size + 1,
            .saved_bytes = size,
            .cut = .archive_total,
            .cut_offset = size,
            .duration_ms = 1,
            .archive = path,
            .log_incomplete = true,
        } }});
    }
    try tmp.dir.deleteFile(t.io, path);
    var recovered = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
    defer recovered.close();
    const result = (try recovered.snapshot(a)).background[0];
    try t.expectEqual(size, result.saved_bytes);
    try t.expectEqual(size, result.cut_offset.?);
    try t.expectEqual(m.task.Cut.archive_total, result.cut.?);
}

test "non-UTF-8 bytes in meta.cwd and intent details never corrupt meta.json or brick readMeta" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var bad_init = init();
    bad_init.initial_shell.cwd = "/tmp/start-\xff";
    const bad_git: m.GitLaunch = .{
        .git_branch = "feat-\xff",
        .git_worktree = "/wt/\xff",
        .git_common_dir = "/wt/\xff/.git",
    };

    const edge_cmd = try a.alloc(u8, 4096);
    @memset(edge_cmd[0..4095], 'a');
    edge_cmd[4095] = 0xff;
    const long_cwd = try a.alloc(u8, 4101);
    long_cwd[0] = '/';
    @memset(long_cwd[1..], 0xff);

    {
        var s = try S.create(t.allocator, t.io, tmp.dir, bad_git, bad_init, .agent);
        defer s.close();
        try t.expectEqualStrings("/tmp/start-\u{fffd}", s.meta.cwd);
        try t.expectEqualStrings("feat-\u{fffd}", s.meta.git_branch);

        const g1 = try s.begin(a, .human);
        try t.expectError(error.InvalidCall, s.markIntent(g1, .{ .call_id = "bad\xff" }));
        try s.markIntent(g1, .{
            .call_id = "c1",
            .command = "cd /tmp/next-\xff",
            .description = "enter \xff dir",
            .cwd = "/tmp/start-\xff",
        });
        _ = try s.commit(g1, &.{
            .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "c1", .args = .{ .command = "cd /tmp/next-\xff" } }} } },
            .{ .tool_exec = .{ .call_id = "c1", .exit_code = 0, .next_shell = .{ .cwd = "/tmp/next-\xff" } } },
        }, 1);
        try t.expectEqualStrings("/tmp/next-\u{fffd}", s.meta.cwd);
        try t.expectError(error.InvalidBranch, s.selectHead("br\xff", s.meta.head, null));

        const g2 = try s.begin(a, .human);
        try s.markIntent(g2, .{
            .call_id = "short",
            .command = "echo \xff",
            .description = "desc \xff",
            .cwd = "/work/\xff",
        });
        try s.markIntent(g2, .{
            .call_id = "edge",
            .command = edge_cmd,
            .description = edge_cmd,
            .cwd = long_cwd,
        });
    }

    const raw = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
    try t.expect(std.unicode.utf8ValidateSlice(raw));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    const obj = parsed.object;
    try t.expectEqualStrings("/tmp/next-\u{fffd}", obj.get("cwd").?.string);
    try t.expectEqualStrings("feat-\u{fffd}", obj.get("git_branch").?.string);
    const details = obj.get("intent_details").?.array.items;
    try t.expectEqual(@as(usize, 2), details.len);
    try t.expectEqualStrings("echo \u{fffd}", details[0].object.get("command").?.string);
    try t.expectEqualStrings("/work/\u{fffd}", details[0].object.get("cwd").?.string);
    try t.expectEqualStrings("desc \u{fffd}", details[0].object.get("description").?.string);
    for ([_][]const u8{ "command", "cwd", "description" }) |field| {
        const value = details[1].object.get(field).?.string;
        try t.expect(value.len <= 4096 and std.unicode.utf8ValidateSlice(value));
        try t.expect(std.mem.endsWith(u8, value, "…"));
    }

    const meta = try S.readMeta(a, t.io, tmp.dir);
    try t.expectEqualStrings("/tmp/next-\u{fffd}", meta.cwd);
    try t.expectEqualStrings("echo \u{fffd}", meta.intent_details[0].command);
    try t.expectEqualStrings("/work/\u{fffd}", meta.intent_details[0].cwd);
    try t.expectEqualStrings("desc \u{fffd}", meta.intent_details[0].description.?);

    var recovered = try S.recover(t.allocator, t.io, tmp.dir, .{ .git = bad_git }, bad_init.base_env_hash, .{});
    defer recovered.close();
    try t.expectEqualStrings("/tmp/next-\u{fffd}", recovered.meta.cwd);
    try t.expectEqualStrings("/tmp/next-\xff", (try recovered.snapshot(a)).shell.cwd);
    const pending = try recovered.pendingIntents(a);
    try t.expectEqual(@as(usize, 2), pending.len);
    try t.expectEqualStrings("echo \u{fffd}", pending[0].command);
    try t.expectEqualStrings("/work/\u{fffd}", pending[0].cwd);
    try t.expectEqualStrings("desc \u{fffd}", pending[0].description.?);
    try t.expect(std.unicode.utf8ValidateSlice(pending[1].command));
    try t.expect(std.unicode.utf8ValidateSlice(pending[1].cwd));
    try t.expect(std.unicode.utf8ValidateSlice(pending[1].description.?));
}

test "metadata publication owns 1000 pending rows within a bounded scratch budget" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const rows = try a.alloc(S.PendingBg, 1000);
    const hash = m.BlobHash.of("test").hex();
    for (rows, 0..) |*row, i| row.* = .{
        .id = try a.print("bg-{d}-1-1", .{i + 1}),
        .slot = @intCast(i),
        .branch = "main",
        .origin_epoch = i + 1,
        .origin_head = @fromBackingInt(i + 1),
        .timeout_s = 60,
        .command_sha256 = &hash,
        .cancel_requested = false,
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.FixedBufferAllocator = .init(try a.alloc(u8, 1500 * 1024));
    var s = try replay.handles(scratch.allocator(), t.io, tmp.dir, .create);
    defer s.close();
    var meta = s.meta;
    meta.pending_bg = rows;
    var prepared = try metadata.PreparedMeta.init(&s, meta);
    defer prepared.arena.deinit();
    try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, meta, .{}), prepared.bytes);
    try t.expectEqualDeep(rows, prepared.owned.pending_bg);
}

test "plan rejects slot 65537 and oversized cancellation deltas before allocation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = try replay.handles(t.allocator, t.io, tmp.dir, .create);
    defer s.close();
    s.meta.role = .advisor;
    const pending = try t.allocator.alloc(S.PendingBg, 65536);
    defer t.allocator.free(pending);
    s.meta.pending_bg = pending;
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .ts_ms = 0, .kind = .{ .tool_exec = .{ .call_id = "ok", .exit_code = 0 } } }};
    const one = [_]S.Registration{.{ .slot = 65536, .id = "bg-1-1-1", .timeout_s = 1, .command_hash = m.BlobHash.of("true") }};
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    try t.expectError(error.InvalidTask, metadata.plan(&s, empty.allocator(), .{ .new = &one }, &nodes));
    const cancel = try t.allocator.alloc(u32, 65537);
    defer t.allocator.free(cancel);
    for (cancel, 0..) |*slot, i| slot.* = @intCast(i);
    try t.expectError(error.InvalidTask, metadata.plan(&s, empty.allocator(), .{ .cancel = cancel }, &nodes));
    try t.expectError(error.InvalidTask, metadata.plan(&s, empty.allocator(), .{ .cancel = cancel[0..65] }, &nodes));
    s.meta.pending_bg = pending[0..64];
    try t.expectError(error.InvalidTask, metadata.plan(&s, empty.allocator(), .{ .cancel = cancel[0..64], .new = &one }, &nodes));
}

test "configured max_tasks includes pending registrations in the session plan" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = try replay.handles(t.allocator, t.io, tmp.dir, .create);
    defer s.close();
    s.meta.role = .advisor;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .ts_ms = 0, .kind = .{ .tool_exec = .{ .call_id = "ok", .exit_code = 0 } } }};
    const policy: m.task.Policy = .{ .max_tasks = 1 };
    var reg: S.Registration = .{ .slot = 0, .id = "bg-1-1-1", .timeout_s = 1, .command_hash = m.BlobHash.of("true") };
    s.meta.pending_bg = try metadata.plan(&s, a, .{ .limit = policy.limit(), .new = &.{reg} }, &nodes);
    reg.slot = 1;
    reg.id = "bg-1-1-2";
    try t.expectError(error.InvalidTask, metadata.plan(&s, a, .{ .limit = policy.limit(), .new = &.{reg} }, &nodes));
    try t.expectEqual(2, (try metadata.plan(&s, a, .{ .limit = 2, .new = &.{reg} }, &nodes)).len);
}

test "journal readers disagree only by policy on oversize records and a torn tail" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const root = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        // A sparse second line crosses the physical input buffer and the record cap.
        const lf = root.len + S.max_record + 1;
        try s.journal.writePositionalAll(t.io, "\n", lf);
        try s.journal.writePositionalAll(t.io, root, lf + 1);
        try s.journal.writePositionalAll(t.io, "torn", lf + 1 + root.len);
    }
    var count: CountBatches = .{};
    try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
    try t.expectEqual(1, count.count);
    try t.expectError(error.RecordTooLarge, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
    const sv = try S.inventory.peek(a, t.io, tmp.dir);
    try t.expectEqual(2, sv.batches.len);
    try t.expect(sv.batches[1].verified);
    try t.expectEqual(2, sv.bad.len);
    try t.expectEqual(2, sv.bad[0].line);
    try t.expectEqualStrings("RecordTooLarge", sv.bad[0].reason);
    try t.expectEqual(4, sv.bad[1].line);
    try t.expectEqualStrings("Truncated", sv.bad[1].reason);
}

test "handover crash cuts keep one effect, receipt and settlement across two reopens" {
    // Before publication: spawn only (-1), receipt without its LF (0), synced record (1).
    for ([_]i8{ -1, 0, 1, 2, 3, 4, 5, 6 }) |cut| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const call: m.Call = .{ .call_id = "once", .args = .{ .command = "echo x >> counter" } };
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
            defer s.close();
            var g = try s.begin(a, .human);
            try s.markIntent(g, .{ .call_id = call.call_id });
            var child = try std.process.spawn(t.io, .{ .argv = &.{ "bash", "-c", call.args.command }, .cwd = .{ .dir = tmp.dir } });
            try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(t.io));
            if (cut >= 0) {
                const id = try a.print("bg-{d}-1-17", .{@backingInt(g.epoch)});
                const tool: m.ToolExec = .{ .call_id = call.call_id, .command = call.args.command, .task_id = id, .head_tail_output = try a.print("moved to background by the user, task ID {s}", .{id}) };
                var before = try s.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
                try s.handover(&g, tool, 120, 65536);
                const token: m.task.Token = .{ .slot = 65536, .generation = 1, .control = 1, .origin_head = g.pre_head, .id = m.BlobHash.of(id), .branch = m.BlobHash.of("main") };
                s.claim(token);
                try t.expectError(error.CallAlreadyExecuted, s.checkIntent(g, call.call_id));
                try t.expectEqual(0, s.meta.intents.len);
                try t.expectEqualStrings(g.snapshot.bytes, (try s.snapshot(a)).bytes);
                if (cut >= 3) {
                    before = try s.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
                    _ = try s.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{call} } }, .{ .tool_exec = tool } }, 2);
                }
                if (cut >= 5) {
                    before = try s.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
                    const hash = token.branch.hex();
                    const item: S.Settlement = .{ .token = token, .result = .{ .id = id, .origin_head = token.origin_head, .branch_ref = &hash, .status = .exited, .exit_code = 0, .observed_bytes = 0, .saved_bytes = 0, .log_incomplete = false, .archive = null, .duration_ms = 3, .finish = .{ .running = 65537, .memory = .{} } } };
                    _ = try s.commitBackground(&.{item});
                    try t.expectError(error.InvalidBackground, s.commitBackground(&.{item}));
                }
                if (cut == 0) try s.journal.setLength(t.io, try s.journal.length(t.io) - 1);
                if (cut == 0 or @mod(cut, 2) == 1) try fs.atomic(t.io, s.dir, "meta.json", before);
            }
        }
        if (cut == 6) {
            const copy = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
            defer copy.close(t.io);
            var failure: S.ForkFailure = .{};
            try S.fork(t.allocator, t.io, tmp.dir, "source", copy, &failure);
            const sv = try S.inventory.peek(a, t.io, copy);
            const exported = try S.inventory.exportOf(a, "fork", &sv);
            try t.expectEqual(1, exported.commands.len);
            var markdown: std.Io.Writer.Allocating = .init(a);
            try @import("report.zig").render(&markdown.writer, exported, true);
            try t.expect(std.mem.find(u8, markdown.written(), "handed to background") != null);
        }
        for (0..2) |pass| {
            var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
            defer s.close();
            const snap = try s.snapshot(a);
            try t.expectEqual(@as(usize, @intFromBool(cut == 6)), snap.background.len);
            try t.expectEqual(@as(usize, @intFromBool(cut >= 4)), std.mem.count(u8, snap.bytes, "result=handed_to_background"));
            var count: usize = 0;
            var walk = s.tree().ancestors(s.meta.head);
            while (try walk.next()) |node| if (node.kind == .bash_handover) {
                count += 1;
            };
            try t.expectEqual(@as(usize, @intFromBool(cut >= 2)), count);
            if (pass == 0 and cut != 6) {
                try t.expectError(error.EffectsUnknown, s.begin(a, .human));
                try t.expectEqual(@as(usize, @intFromBool(cut < 2)), s.meta.intents.len);
                try t.expectEqual(1, try s.acknowledgeEffects(&.{}));
            }
            const retry = try s.begin(a, .human);
            try t.expectError(error.CallAlreadyExecuted, s.markIntent(retry, .{ .call_id = call.call_id }));
            try s.checkIntent(retry, "fresh");
            try t.expectEqualStrings("x\n", try s.dir.readFileAlloc(t.io, "counter", a, .unlimited));
        }
    }
}

test "handover batch rollback preserves earlier intent and rejects retry" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var g = try s.begin(a, .human);
    const first: m.ToolExec = .{ .call_id = "first", .exit_code = 0 };
    try s.markIntent(g, .{ .call_id = "first" });
    try s.markIntent(g, .{ .call_id = "second" });
    const id = try a.print("bg-{d}-2-17", .{@backingInt(g.epoch)});
    const move: m.ToolExec = .{ .call_id = "second", .command = "sleep 1", .task_id = id, .head_tail_output = try a.print("moved to background by the user, task ID {s}", .{id}) };
    try s.handover(&g, move, 120, 0);
    s.claim(.{ .slot = 0, .generation = 1, .control = 1, .origin_head = g.pre_head, .id = m.BlobHash.of(id), .branch = m.BlobHash.of("main") });
    try t.expectEqualStrings("first", s.meta.intents[0]);
    try t.expectError(error.MissingResult, s.selectHead("main", g.pre_head, .{ .guard = g, .results = &.{ move, first } }));
    _ = try s.selectHead("main", g.pre_head, .{ .guard = g, .results = &.{ first, move } });
    const retry = try s.begin(a, .human);
    try t.expectError(error.CallAlreadyExecuted, s.checkIntent(retry, "second"));
    try t.expectError(error.CallAlreadyExecuted, s.checkIntent(retry, "first"));
}

test "handover: only the exact origin can settle and a move cannot register as a watch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    var g = try s.begin(a, .human);
    const id = try a.print("bg-{d}-1-17", .{@backingInt(g.epoch)});
    const tool: m.ToolExec = .{ .call_id = "one", .command = "true", .task_id = id, .head_tail_output = try a.print("moved to background by the user, task ID {s}", .{id}) };
    try s.markIntent(g, .{ .call_id = tool.call_id });
    const watch = S.Registration{ .slot = 0, .id = id, .command_hash = m.BlobHash.of("true"), .timeout_s = 1 };
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .tool_exec = .{ .call_id = "one", .exit_code = 0 } } }};
    try t.expectError(error.InvalidTask, metadata.plan(&s, a, .{ .new = &.{watch} }, &nodes));
    try s.handover(&g, tool, 120, 0);
    const parsed = try m.task.Id.parse(id);
    var other = parsed;
    other.call += 1;
    try t.expect(!s.history.validOrigin(g.pre_head, g.pre_head, other));
    other = parsed;
    other.op = 1;
    try t.expect(!s.history.validOrigin(g.pre_head, g.pre_head, other));
    var row = s.meta.pending_bg[0];
    row.timeout_s += 1;
    s.meta.pending_bg = &.{row};
    try t.expectError(error.InvalidMeta, metadata.validatePending(&s, a));
    const h = s.nodes.items[1].kind.bash_handover;
    var invalid = h;
    invalid.receipt = try a.print("bad{s}", .{h.receipt});
    try t.expectError(error.InvalidBackground, invalid.validate());
}

test "private call files reject oversized todos on both seed and import without truncation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();
    const draft = try s.draftPath(a, try s.begin(a, .human));
    const large = try a.alloc(u8, 65537);
    @memset(large, 'x');
    try fs.atomic(t.io, s.working, "todo.md", large);
    try t.expectError(error.TodoTooLarge, S.CallFiles.create(a, t.io, s.working, draft));
    try t.expectEqualStrings(large, try s.working.readFileAlloc(t.io, "todo.md", a, .unlimited));

    const exact = large[0..65536];
    try fs.atomic(t.io, s.working, "todo.md", exact);
    const files = try S.CallFiles.create(a, t.io, s.working, draft);
    defer files.close();
    try files.accept(a);
    try t.expectEqualStrings(exact, try s.working.readFileAlloc(t.io, "todo.md", a, .unlimited));
    try fs.atomic(t.io, s.working, "todo.md", "original");
    try s.working.writeFile(t.io, .{ .sub_path = files.todo, .data = large });
    try t.expectError(error.TodoTooLarge, files.accept(a));
    try t.expectEqualStrings("original", try s.working.readFileAlloc(t.io, "todo.md", a, .unlimited));
}

test "untouched cleanup preserves each independent reason to keep a session" {
    const Case = enum { uncertain, branch, invalid_id, directory, journal, name };
    inline for (std.meta.tags(Case)) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const id = if (case == .invalid_id) "bad.id" else "scratch";
        const dir = try tmp.dir.createDirPathOpen(t.io, id, .{ .open_options = .{ .iterate = true } });
        defer dir.close(t.io);
        var s = try S.create(t.allocator, t.io, dir, .{}, init(), .agent);
        defer s.close();
        switch (case) {
            .uncertain => s.usable = false,
            .branch => _ = try s.selectHead("side", .root, null),
            .invalid_id => {},
            .directory => {
                // The replacement points at the same journal. Only the directory changed.
                try tmp.dir.rename(id, tmp.dir, "previous", t.io);
                const fresh = try tmp.dir.createDirPathOpen(t.io, id, .{});
                defer fresh.close(t.io);
                try dir.hardLink("session.jsonl", fresh, "session.jsonl", t.io, .{});
            },
            .journal => try fs.atomic(t.io, dir, "session.jsonl", "replacement"),
            .name => try S.inventory.writeName(t.io, dir, "keep"),
        }
        try t.expect(!try s.discardUntouched(tmp.dir, id));
        _ = try tmp.dir.statFile(t.io, id, .{});
    }
}

test "untouched cleanup holds the original journal lock through unlink" {
    const Probe = struct {
        var locked: bool = false;
        fn unlink(_: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
            if (std.mem.eql(u8, path, "session.jsonl")) {
                locked = S.inventory.running(t.io, dir) catch unreachable;
                return error.AccessDenied;
            }
            return dir.deleteFile(t.io, path);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.createDirPathOpen(t.io, "scratch", .{});
    defer dir.close(t.io);
    var io = t.io;
    var hooks = io.vtable.*;
    hooks.dirDeleteFile = Probe.unlink;
    io.vtable = &hooks;
    var s = try S.create(t.allocator, io, dir, .{}, init(), .agent);
    defer s.close();
    try t.expectError(error.AccessDenied, s.discardUntouched(tmp.dir, "scratch"));
    try t.expect(Probe.locked);
    _ = try dir.statFile(t.io, "session.jsonl", .{});
}

test "resume uses the published lineage and rejects a changed head before recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const disk = blk: {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .model = "one/x", .provider = "one", .effort = .low, .assistant_text = "first" } }}, 0);
        const first = s.meta.head;
        _ = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .model = "two/y", .provider = "two", .effort = .high, .assistant_text = "second" } }}, 1);
        const before = try S.inspectLaunch(t.allocator, a, t.io, tmp.dir, null);
        try t.expectEqualStrings("two/y", before.last.?.model);
        _ = try s.selectHead("branch", first, null);
        break :blk before;
    };
    try t.expectError(error.SessionChanged, S.recover(t.allocator, t.io, tmp.dir, .{ .expected_head = disk.head }, init().base_env_hash, disk.identity));
    const last = (try S.inspectLaunch(t.allocator, a, t.io, tmp.dir, null)).last.?;
    try t.expectEqualStrings("one/x", last.model);
    try t.expectEqualStrings("one", last.provider.?);
    try t.expectEqual(.low, last.effort);
}

test "interrupted answer spends its Guard, ignores drafts and survives fork, resume and export" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
    defer dst.close(t.io);
    var expected: m.Budget = undefined;
    const batch = [_]m.NodeKind{
        turn[0],
        .{ .user_message = .{ .source = .steer, .text = "more" } },
        .{ .model_turn = .{ .status = .interrupted, .assistant_text = "part" } },
    };
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const edit = try s.begin(a, .human);
        try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, edit), .data = note });
        expected = (try s.commit(edit, &.{.{ .model_turn = .{ .usage = .{ .input = 90, .cached = 10, .output = 3, .cost_microusd = 12 } } }}, 1)).budget;
        try t.expect(expected.last_stale);
        for ([_][]const u8{ "", "bad" }) |draft| {
            const g = try s.begin(a, .human);
            try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, g), .data = draft });
            const result = try s.commit(g, &batch, 2);
            try t.expect(result.diagnostic == null and result.edit == null and !result.reset_auto);
            try t.expectError(error.StaleTurn, s.commit(g, &batch, 3));
            try t.expectError(error.StaleTurn, s.selectHead(s.meta.branch, result.head, .{ .guard = g, .results = &.{} }));
            expected.lineage_users += 2;
            try t.expectEqual(expected.lineage_users, result.budget.file.users);
            try t.expect(result.budget.file.bytes > expected.file.bytes);
            expected.file = result.budget.file;
            try t.expectEqualDeep(expected, result.budget);
        }
        var failure: S.ForkFailure = .{};
        try S.fork(t.allocator, t.io, tmp.dir, "live", dst, &failure);
    }
    for ([_]std.Io.Dir{ tmp.dir, dst }) |dir| {
        var r = try S.recover(t.allocator, t.io, dir, .{}, init().base_env_hash, .{});
        defer r.close();
        const snap = try r.snapshot(a);
        try t.expectEqualDeep(expected, snap.budget);
        try t.expect(std.mem.startsWith(u8, snap.bytes, note));
        try t.expectEqualStrings("part", (try r.tree().get(r.meta.head)).kind.model_turn.assistant_text);
        const sv = try S.inventory.read(a, t.io, dir);
        const e = try S.inventory.exportOf(a, "live", &sv);
        try t.expect(e.complete);
        try t.expectEqualStrings("part\n\n[The user interrupted this response here.]", e.last_answer.?);
    }
}

test "interrupted journal entries reject blank text, calls, private blobs and reasoning" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]m.ModelTurn{
        .{ .assistant_text = " \t\n" },
        .{ .assistant_text = "part", .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "true" } }} },
        .{ .assistant_text = "part", .opaque_blobs = &.{m.BlobHash.of("blob")} },
        .{ .assistant_text = "part", .reasoning_summary = "thinking" },
    }) |bad| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        s.close();
        var answer = bad;
        answer.status = .interrupted;
        const a = ar.allocator();
        const root = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .model_turn = answer } }};
        const bytes = try std.json.Stringify.valueAlloc(a, nodes, .{});
        const line = try a.print("{s}{{\"hash\":\"{s}\",\"nodes\":{s}}}\n", .{ root, &m.BlobHash.of(bytes).hex(), bytes });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = line });
        try t.expectError(error.InvalidBatch, S.verify(t.allocator, t.io, tmp.dir));
    }
}

test "image blobs are checked at publication, follow a fork and never block a rewind" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const src = try tmp.dir.createDirPathOpen(t.io, "source", .{});
    defer src.close(t.io);
    const data = "\x89PNG\r\n\x1a\nx";
    const image = try m.Image.init(a, data);
    const batch = [_]m.NodeKind{ .{ .user_message = .{ .text = "look", .images = &.{image} } }, turn[1] };
    {
        var s = try S.create(t.allocator, t.io, src, .{}, init(), .agent);
        defer s.close();
        const g = try s.begin(a, .human);
        try t.expectError(error.FileNotFound, s.commit(g, &batch, 0));
        _ = try s.putBlob(data);
        const sent = try s.commit(g, &batch, 0);
        var log: std.Io.Writer.Allocating = .init(a);
        try S.writeLog(t.allocator, t.io, src, &log.writer);
        try t.expect(std.mem.find(u8, log.written(), "\"images\":[{\"type\":\"png\",\"bytes\":9}]") != null);

        const dst = try tmp.dir.createDirPathOpen(t.io, "copy", .{});
        defer dst.close(t.io);
        var failure: S.ForkFailure = .{};
        try S.fork(t.allocator, t.io, src, "source", dst, &failure);
        var copy = try S.recover(t.allocator, t.io, dst, .{}, init().base_env_hash, .{});
        defer copy.close();
        try t.expectEqualStrings(data, try copy.getImage(a, (try copy.snapshot(a)).images[0]));

        // An edit drops the image; a later one cannot bring it back, even in a forged record.
        const with = (try s.snapshot(a)).bytes;
        const keep = try s.begin(a, .human);
        try fs.atomic(t.io, s.working, "context.jsonl", try std.mem.concat(a, u8, &.{ note, with }));
        try t.expect((try s.commit(keep, &turn, 1)).edit != null);
        try t.expectEqual(1, (try s.snapshot(a)).images.len);
        const drop = try s.begin(a, .human);
        try fs.atomic(t.io, s.working, "context.jsonl", note);
        try t.expect((try s.commit(drop, &turn, 1)).edit != null);
        const back = try s.begin(a, .human);
        try fs.atomic(t.io, s.working, "context.jsonl", with);
        try t.expectEqual(error.UnauthorizedImage, (try s.commit(back, &turn, 2)).diagnostic.?.err);
        const at = s.nodes.items.len;
        const forged = [_]m.EventNode{
            .{ .id = @fromBackingInt(@intCast(at)), .parent_id = s.meta.head, .kind = .{ .context_edit = .{ .prev_hash = s.meta.context_hash, .snapshot_blob = try s.putBlob(with) } } },
            .{ .id = @fromBackingInt(@intCast(at + 1)), .parent_id = @fromBackingInt(@intCast(at)), .kind = turn[1] },
        };
        const digest = try @import("journal.zig").digestOf(a, &forged);
        const line = try std.json.Stringify.valueAlloc(a, .{ .hash = &digest.hex(), .nodes = &forged }, .{});
        _ = try s.selectHead("main", sent.head, null);
        var record = std.heap.ArenaAllocator.init(t.allocator);
        defer record.deinit();
        try t.expectError(error.UnauthorizedImage, replay.ingest(&s, &record, try S.Record.parse(record.allocator(), line), line, 0));
    }
    var s = try S.recover(t.allocator, t.io, src, .{}, init().base_env_hash, .{});
    defer s.close();
    for ([_][]const u8{ data ++ "longer", "\x89PNG\r\n\x1a\ny" }) |damaged| {
        try s.blobs.writeFile(t.io, .{ .sub_path = image.blob, .data = damaged });
        // The recorded size also bounds the read.
        var room: [data.len]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&room);
        try t.expectError(error.BlobMismatch, s.getImage(fixed.allocator(), image));
    }
    _ = try s.selectHead("main", .root, null);
    try t.expect((try s.commit(try s.begin(a, .human), &turn, 3)).diagnostic == null);
}

test "a journal with a changed image, a steering image or images over a limit is refused" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const data = "\x89PNG\r\n\x1a\nx";
    const image = try m.Image.init(a, data);
    var full = image;
    full.bytes = m.Image.max_bytes;
    var over = image;
    over.bytes = m.Image.max_bytes + 1;
    var rest = image;
    rest.bytes = m.Image.max_replay - m.Image.max_bytes;
    var past = rest;
    past.bytes += 1;
    for ([_]struct { m.NodeKind, bool }{
        .{ .{ .user_message = .{ .text = "", .images = &.{ full, rest } } }, true },
        .{ .{ .user_message = .{ .text = "", .images = &.{ full, past } } }, false },
        .{ .{ .user_message = .{ .text = "", .images = &.{over} } }, false },
        .{ .{ .user_message = .{ .text = "", .source = .steer, .images = &.{image} } }, false },
    }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        const nodes = [_]m.EventNode{
            .{ .id = @fromBackingInt(1), .parent_id = .root, .kind = case[0] },
            .{ .id = @fromBackingInt(2), .parent_id = @fromBackingInt(1), .kind = turn[1] },
        };
        const digest = try @import("journal.zig").digestOf(a, &nodes);
        const line = try std.json.Stringify.valueAlloc(a, .{ .hash = &digest.hex(), .nodes = &nodes }, .{});
        var record = std.heap.ArenaAllocator.init(t.allocator);
        defer record.deinit();
        const read = replay.ingest(&s, &record, try S.Record.parse(record.allocator(), line), line, 0);
        if (case[1]) try read else try t.expectError(error.InvalidBatch, read);
    }

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.putBlob(data);
        _ = try s.commit(try s.begin(a, .human), &.{ .{ .user_message = .{ .text = "look", .images = &.{image} } }, turn[1] }, 0);
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try std.mem.replaceOwned(u8, a, journal, "\"bytes\":9}", "\"bytes\":8}") });
    try t.expectError(error.RecordHashMismatch, S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{}));
}

test "a saved conversation has messages, answers, commands and results, without thinking, output or image data" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const image = try m.Image.init(a, "\x89PNG\r\n\x1a\nx");
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
        defer s.close();
        const token = try register(&s, a, null);
        s.claim(token);
        _ = try s.commit(try s.begin(a, .background), turn[1..], 0);
        try settle(&s, token);
    }
    {
        var s = try S.recover(t.allocator, t.io, tmp.dir, .{}, init().base_env_hash, .{ .role = .advisor });
        defer s.close();
        _ = try s.putBlob("\x89PNG\r\n\x1a\nx");
        _ = try s.commit(try s.begin(a, .human), &.{
            .{ .user_message = .{ .text = "", .shell = .{ .call_id = "typed", .command = "git status", .exit_code = 0, .head_tail_output = "SHELL OUTPUT" } } },
            .{ .user_message = .{ .text = "why does [Image #1] fail?", .images = &.{image} } },
            .{ .model_turn = .{ .assistant_text = "- Half of\n  ````md\n  ```\n  const x", .status = .interrupted } },
        }, 1);
        const calls = [_]m.Call{
            .{ .call_id = "one", .args = .{ .command = "echo `a` |\ncat" } },
            .{ .call_id = "two", .args = .{ .command = "sleep 9" } },
        };
        const g = try s.begin(a, .human);
        for (calls) |call| try s.markIntent(g, .{ .call_id = call.call_id, .command = call.args.command });
        _ = try s.commit(g, &.{
            .{ .user_message = .{ .text = "go on" } },
            .{ .model_turn = .{ .assistant_text = "Running both.", .reasoning_summary = "SECRET THOUGHT", .tool_calls = &calls } },
            .{ .tool_exec = .{ .call_id = "one", .command = calls[0].args.command, .exit_code = 7, .head_tail_output = "TOOL OUTPUT" } },
            .{ .tool_exec = .{ .call_id = "two", .command = calls[1].args.command, .timed_out = true } },
            .{ .user_message = .{ .text = "shorter", .source = .steer } },
            .{ .model_turn = .{ .assistant_text = "Done." } },
        }, 2);
        // A branch left behind stays out.
        const kept = s.meta.head;
        _ = try s.commit(try s.begin(a, .human), &.{ .{ .user_message = .{ .text = "ABANDONED" } }, turn[1] }, 3);
        _ = try s.selectHead("retry", kept, null);
        // The session is open and locked: the reader takes no lock.
        const before = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        const path = try S.inventory.saveConversation(a, t.io, tmp.dir, .{ .id = "0123456789", .name = "a/b", .path = null, .cwd = cwd, .stamp = "20261224-1820" });
        try t.expectEqualStrings(try a.print("{s}/hanu-a-b-20261224-1820.md", .{cwd}), path);
        try t.expectEqualStrings(before, try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited));
    }
    try t.expectEqualStrings(
        \\# a/b
        \\
        \\- Session: 0123456789
        \\- Branch: retry
        \\
        \\## Hanu
        \\
        \\- `echo staged` · exit 0
        \\
        \\world
        \\
        \\- Background task bg-2-1-1 · spawn_failed
        \\
        \\## User
        \\
        \\- `! git status` · exit 0
        \\
        \\why does [Image #1] fail?
        \\
        \\## Hanu
        \\
        \\- Half of
        \\  ````md
        \\  ```
        \\  const x
        \\  ````
        \\
        \\[Interrupted]
        \\
        \\## User
        \\
        \\go on
        \\
        \\## Hanu
        \\
        \\Running both.
        \\
        \\- `` echo `a` | cat `` · exit 7
        \\- `sleep 9` · timeout
        \\
        \\## User
        \\
        \\shorter
        \\
        \\## Hanu
        \\
        \\Done.
        \\
    , try tmp.dir.readFileAlloc(t.io, "hanu-a-b-20261224-1820.md", a, .unlimited));
}

test "a saved conversation never replaces a file and leaves nothing behind on failure" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{ "session", "out" }) |dir| try tmp.dir.createDir(t.io, dir, .default_dir);
    const dir = try tmp.dir.openDir(t.io, "session", .{ .iterate = true });
    defer dir.close(t.io);
    const out = try tmp.dir.openDir(t.io, "out", .{ .iterate = true });
    defer out.close(t.io);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, "out", a);
    {
        var s = try S.create(t.allocator, t.io, dir, .{}, init(), .agent);
        defer s.close();
        _ = try s.commit(try s.begin(a, .human), &turn, 1);
    }
    var to: @import("report.zig").Save = .{ .id = "0123456789", .name = null, .path = null, .cwd = cwd, .stamp = "20261224-1820" };
    for ([_][]const u8{ "", "-2", "-3" }) |suffix|
        try t.expectEqualStrings(try a.print("{s}/hanu-01234567-20261224-1820{s}.md", .{ cwd, suffix }), try S.inventory.saveConversation(a, t.io, dir, to));
    const stat = try out.statFile(t.io, "hanu-01234567-20261224-1820.md", .{});
    try t.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    // A link, even one that leads nowhere, has the name too.
    try out.symLink(t.io, "elsewhere", "link.md", .{});
    try out.writeFile(t.io, .{ .sub_path = "mine.md", .data = "mine" });
    for ([_][]const u8{ "link.md", "mine.md" }) |name| {
        to.path = try a.print("{s}/{s}", .{ cwd, name });
        try t.expectError(error.PathAlreadyExists, S.inventory.saveConversation(a, t.io, dir, to));
    }
    try t.expectEqualStrings("mine", try out.readFileAlloc(t.io, "mine.md", a, .unlimited));
    try t.expectError(error.FileNotFound, out.statFile(t.io, "elsewhere", .{}));
    to.path = try a.print("{s}/none/x.md", .{cwd});
    try t.expectError(error.FileNotFound, S.inventory.saveConversation(a, t.io, dir, to));
    // The disk fills up while the file is written.
    var io = t.io;
    var ops = io.vtable.*;
    ops.fileSync = struct {
        fn full(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            return error.NoSpaceLeft;
        }
    }.full;
    io.vtable = &ops;
    to.path = try a.print("{s}/full.md", .{cwd});
    try t.expectError(error.NoSpaceLeft, S.inventory.saveConversation(a, io, dir, to));
    // A damaged journal gives no partial conversation.
    to.path = try a.print("{s}/damaged.md", .{cwd});
    const journal = try dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    journal[std.mem.find(u8, journal, "world").?] = 'W';
    try dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = journal });
    try t.expectError(error.UnreadableSession, S.inventory.saveConversation(a, t.io, dir, to));
    var names = out.iterate();
    var count: usize = 0;
    while (try names.next(t.io)) |_| count += 1;
    try t.expectEqual(5, count);
}

fn turnEndLine(a: std.mem.Allocator, te: S.TurnEnd) ![]const u8 {
    const payload = try std.json.Stringify.valueAlloc(a, .{ .turn_end = te }, .{});
    return a.print("{{\"hash\":\"{s}\",\"nodes\":[],{s}\n", .{ m.BlobHash.of(payload).hex(), payload[1..] });
}

test "turn_end annotates foreground heads, coexists with turn_files, preserves wire format and survives fork and recovery" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dst = try tmp.dir.createDirPathOpen(t.io, "forked", .{});
    defer dst.close(t.io);

    var first: m.NodeId = undefined;
    var second: m.NodeId = undefined;
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .agent);
        defer s.close();
        first = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
        second = (try s.commit(try s.begin(a, .human), &turn, 2)).head;
        const meta_before = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);

        // Reject root and interior non-boundary node.
        try t.expectError(error.InvalidTurnHead, s.appendTurnEnd(.{ .head = .root, .origin = .human, .stop_reason = .done }));
        try t.expectError(error.InvalidTurnHead, s.appendTurnEnd(.{ .head = @fromBackingInt(1), .origin = .human, .stop_reason = .done }));

        // Coexist with turn_files in both orders; reject duplicate turn_end.
        try s.appendTurnFiles(.{ .head = first });
        try t.expect(!s.hasTurnEnd(first));
        try s.appendTurnEnd(.{ .head = first, .origin = .human, .stop_reason = .done });
        try t.expect(s.hasTurnEnd(first));
        try t.expectEqualDeep(S.TurnEnd{ .head = first, .origin = .human, .stop_reason = .done }, s.turnEnd(first).?);
        try s.appendTurnEnd(.{ .head = second, .origin = .auto, .stop_reason = .turn_limit });
        try s.appendTurnFiles(.{ .head = second });
        try t.expect(s.hasTurnEnd(second));
        try t.expectError(error.DuplicateTurnEnd, s.appendTurnEnd(.{ .head = first, .origin = .human, .stop_reason = .cancelled }));

        // Annotations never alter meta.json, add batch boundaries, or serialize null sibling fields.
        try t.expectEqualStrings(meta_before, try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited));
        try t.expectEqual(@as(usize, 3), s.ends.items.len);
        const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        try t.expect(std.mem.find(u8, journal, "\"turn_end\":null") == null and std.mem.find(u8, journal, "\"turn_files\":null") == null);

        var failure: S.ForkFailure = .{};
        try S.fork(t.allocator, t.io, tmp.dir, "source", dst, &failure);
    }

    for ([_]std.Io.Dir{ tmp.dir, dst }) |dir| {
        try S.verify(t.allocator, t.io, dir);
        var count: CountBatches = .{};
        try t.expect(try S.inventory.stream(t.allocator, t.io, dir, &count));
        try t.expectEqual(@as(usize, 3), count.count);
        const sv = try S.inventory.read(a, t.io, dir);
        try t.expect(sv.complete and sv.bad.len == 0);
        try t.expectEqualDeep(S.TurnEnd{ .head = first, .origin = .human, .stop_reason = .done }, sv.batches[1].turn_end.?);
        try t.expectEqualDeep(S.TurnEnd{ .head = second, .origin = .auto, .stop_reason = .turn_limit }, sv.batches[2].turn_end.?);
        var r = try S.recover(t.allocator, t.io, dir, .{}, init().base_env_hash, .{});
        defer r.close();
        try t.expect(r.hasTurnEnd(first) and r.hasTurnEnd(second));
        try t.expectEqual(m.StopReason.turn_limit, r.turnEnd(second).?.stop_reason);
        try t.expect(try r.turnFiles(a, first) != null and try r.turnFiles(a, second) != null);
    }
}

test "turn_end rejects mixed annotations, non-empty nodes, oversize lines, bad digests, duplicates and non-foreground heads" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var s = try S.create(t.allocator, t.io, tmp.dir, .{}, init(), .advisor);
    defer s.close();

    // Background settlement head is rejected as non-foreground.
    const token = try register(&s, a, null);
    const fg_head = token.origin_head;
    s.claim(token);
    _ = try s.commit(try s.begin(a, .background), turn[1..], 2);
    try settle(&s, token);
    try t.expectError(error.InvalidTurnHead, s.appendTurnEnd(.{ .head = s.meta.head, .origin = .auto, .stop_reason = .done }));

    const offset = try s.journal.length(t.io);
    const good = try turnEndLine(a, .{ .head = fg_head, .origin = .human, .stop_reason = .done });
    const pad: [1024]u8 = @splat(' ');
    const h = m.BlobHash.of("x").hex();
    const fg = @backingInt(fg_head);
    const cases = [_]struct { bytes: []const u8, err: anyerror }{
        .{ .bytes = try std.mem.replaceOwned(u8, a, good, "\"done\"", "\"cancelled\""), .err = error.RecordHashMismatch },
        .{ .bytes = try std.mem.concat(a, u8, &.{ &pad, good }), .err = error.RecordTooLarge },
        .{ .bytes = try a.print("{{\"hash\":\"{s}\",\"nodes\":[],\"turn_files\":{{\"head\":{d},\"state\":\"ok\",\"reason\":null,\"truncated\":false,\"files\":[]}},\"turn_end\":{{\"head\":{d},\"origin\":\"human\",\"stop_reason\":\"done\"}}}}\n", .{ h, fg, fg }), .err = error.InvalidTurnEnd },
        .{ .bytes = try a.print("{{\"hash\":\"{s}\",\"nodes\":[{{\"id\":99,\"parent_id\":0,\"ts_ms\":0,\"kind\":{{\"model_turn\":{{\"assistant_text\":\"x\"}}}}}}],\"turn_end\":{{\"head\":{d},\"origin\":\"human\",\"stop_reason\":\"done\"}}}}\n", .{ h, fg }), .err = error.InvalidTurnEnd },
        .{ .bytes = try std.mem.concat(a, u8, &.{ good, good }), .err = error.DuplicateTurnEnd },
    };
    for (cases) |case| {
        try s.journal.setLength(t.io, offset);
        try s.journal.writePositionalAll(t.io, case.bytes, offset);
        try t.expectError(case.err, S.verify(t.allocator, t.io, tmp.dir));
        var count: CountBatches = .{};
        try t.expect(!try S.inventory.stream(t.allocator, t.io, tmp.dir, &count));
        const sv = try S.inventory.peek(a, t.io, tmp.dir);
        try t.expectEqual(@as(usize, 1), sv.bad.len);
        try t.expectEqualStrings(@errorName(case.err), sv.bad[0].reason);
        try t.expectEqual(if (case.err == error.RecordHashMismatch) S.inventory.Issue.checksum else S.inventory.Issue.damaged, S.inventory.problem(&sv).?);
    }
}
