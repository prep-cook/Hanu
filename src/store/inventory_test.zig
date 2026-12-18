//! Inventory, export, listing limits and idle-session locks.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const S = @import("session.zig");
const inv = S.inventory;

const t = std.testing;

fn testInit(cwd: []const u8) m.SessionInit {
    return .{
        .initial_shell = .{ .cwd = cwd },
        .model = "local",
        .prompt_hash = m.BlobHash.of("prompt"),
        .base_env_hash = m.BlobHash.of("base"),
    };
}

/// One user turn that runs `command` and answers `answer`.
fn testTurn(s: *S, a: A, text: []const u8, command: []const u8, code: u8, answer: []const u8, ts: i64) !void {
    const call = try a.print("c{d}", .{ts});
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = call, .command = command });
    _ = try s.commit(g, &.{
        .{ .user_message = .{ .text = text } },
        .{ .model_turn = .{ .model = "local", .tool_calls = &.{.{ .call_id = call, .args = .{ .command = command } }} } },
        .{ .tool_exec = .{ .call_id = call, .command = command, .exit_code = code, .duration_ms = 5 } },
        .{ .model_turn = .{ .model = "local", .assistant_text = answer } },
    }, ts);
}

test "sessions list newest node activity first with name, role, model and first message" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { id: []const u8, ts: i64, role: m.Role }{
        .{ .id = "old", .ts = 1_000, .role = .agent },
        .{ .id = "new", .ts = 9_000, .role = .advisor },
        .{ .id = "mid", .ts = 5_000, .role = .agent },
    }) |c| {
        const dir = try tmp.dir.createDirPathOpen(t.io, c.id, .{});
        defer dir.close(t.io);
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), c.role);
        defer s.close();
        try testTurn(&s, a, try a.print("  fix {s}\nsecond line", .{c.id}), "make", 0, "ok", c.ts);
        if (c.role == .advisor) try inv.writeName(t.io, dir, "named");
    }
    const rows = try inv.list(a, t.io, tmp.dir);
    try t.expectEqual(3, rows.len);
    for (rows, [_][]const u8{ "new", "mid", "old" }) |row, id| try t.expectEqualStrings(id, row.id);
    try t.expectEqualStrings("named", rows[0].name.?);
    try t.expect(rows[0].role == .advisor and rows[1].name == null);
    try t.expectEqual(9_000, rows[0].last_activity_ms.?);
    try t.expectEqualStrings("local", rows[0].model.?);
    try t.expectEqualStrings("fix new", rows[0].first_message.?);
    try t.expectEqualStrings("/work", rows[0].launch_path.?);
    try t.expect(rows[0].complete and rows[0].turns.? == 2);
}

test "glance stops at the first message; renameIdle refuses a held session" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    {
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "first", "make", 0, "answer 1", 10);
        for (2..41) |i| try testTurn(&s, a, try a.print("turn {d}", .{i}), "make", 0, try a.print("answer {d}", .{i}), @intCast(10 * i));
    }
    const g = try inv.glance(a, t.io, dir);
    const f = try inv.summarize(a, "sid", &g, null);
    try t.expectEqualStrings("first", f.first_message.?);
    try t.expectEqualStrings("/work", f.launch_path.?);
    try t.expect(g.batches.len <= 3);
    try inv.renameIdle(t.io, tmp.dir, "sid", "idle name");
    try t.expectEqualStrings("idle name", (try inv.readName(a, t.io, dir)).?);
    const taken = try dir.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
    defer taken.close(t.io);
    try t.expectError(error.SessionRunning, inv.renameIdle(t.io, tmp.dir, "sid", "held name"));
    try t.expectEqualStrings("idle name", (try inv.readName(a, t.io, dir)).?);
}

test "rm and prune never delete a locked session" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const live = try tmp.dir.createDirPathOpen(t.io, "live", .{});
    defer live.close(t.io);
    var s = try S.create(t.allocator, t.io, live, .{}, testInit("/"), .agent);
    try t.expect(try inv.running(t.io, live));
    try t.expectError(error.SessionRunning, inv.remove(t.io, tmp.dir, "live"));
    try t.expect(try inv.running(t.io, live));
    s.close();
    try t.expect(!try inv.running(t.io, live));
    {
        const idle = try tmp.dir.createDirPathOpen(t.io, "idle", .{});
        defer idle.close(t.io);
        var other = try S.create(t.allocator, t.io, idle, .{}, testInit("/"), .agent);
        other.close();
    }
    try inv.remove(t.io, tmp.dir, "idle");
    try t.expectError(error.FileNotFound, tmp.dir.openDir(t.io, "idle", .{}));
    try inv.remove(t.io, tmp.dir, "live");
    try t.expectEqual(0, (try inv.list(a, t.io, tmp.dir)).len);
}

test "export lists commands, exit codes, usage and the last answer from the verified log" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "build", "make", 2, "build failed", 10);
        try testTurn(&s, a, "test", "make test", 0, "all green", 20);
    }
    const sv = try inv.read(a, t.io, tmp.dir);
    const e = try inv.exportOf(a, "sid", &sv);
    try t.expect(e.complete and e.incomplete.len == 0);
    try t.expectEqualStrings("idle", e.status.?);
    try t.expectEqualStrings("/work", e.launch_path.?);
    try t.expectEqual(8, e.head.?);
    try t.expectEqualStrings("all green", e.last_answer.?);
    try t.expectEqual(2, e.commands.len);
    try t.expectEqualStrings("make", e.commands[0].command.?);
    try t.expectEqual(2, e.commands[0].exit_code.?);
    try t.expectEqual(0, e.commands[1].exit_code.?);
    try t.expectEqual(4, e.usage.?.turn);
    try t.expectEqual(4, e.usage_by_model.map.get("local").?.turns);
    const json = try std.json.Stringify.valueAlloc(a, e, .{});
    try t.expectEqualStrings(json, try std.json.Stringify.valueAlloc(a, try inv.exportOf(a, "sid", &try inv.read(a, t.io, tmp.dir)), .{}));
}

test "a corrupt batch is marked incomplete, not skipped, and later batches still count" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "one", "echo one", 0, "first", 10);
        try testTurn(&s, a, "two", "echo two", 0, "second", 20);
        try testTurn(&s, a, "three", "echo three", 0, "third", 30);
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const corrupt = try a.dupe(u8, journal);
    const at = mem.find(u8, corrupt, "echo two").?;
    corrupt[at] = 'E';
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{{\"torn", .{corrupt}) });
    const sv = try inv.read(a, t.io, tmp.dir);
    const e = try inv.exportOf(a, "sid", &sv);
    try t.expect(!e.complete);
    try t.expectEqual(2, e.incomplete.len);
    try t.expectEqual(3, e.incomplete[0].line);
    try t.expectEqualStrings("RecordHashMismatch", e.incomplete[0].reason);
    try t.expectEqualStrings("Truncated", e.incomplete[1].reason);
    try t.expectEqual(3, e.commands.len);
    try t.expectEqualStrings("echo one", e.commands[0].command.?);
    try t.expect(e.commands[1].incomplete and e.commands[1].line == 3 and e.commands[1].command == null);
    try t.expectEqualStrings("echo three", e.commands[2].command.?);
    try t.expectEqualStrings("third", e.last_answer.?);
    const h = try inv.handoffOf(a, "sid", &sv, .{ .launch_path = "/work", .start_head = 0, .stop_reason = .cancelled, .status = "cancelled", .effects_unknown = false, .limits_crossed = &.{}, .usage = .{ .own = .{}, .children_cost_microusd = null, .elapsed_ms = 1 } });
    try t.expect(!h.complete and h.commands[1].incomplete and h.incomplete.len == 2);
    try tmp.dir.createDir(t.io, "fail.json", .fromMode(0o700));
    if (inv.writeHandoff(a, t.io, tmp.dir, "fail", h)) |_| return error.ExpectedWriteFailure else |_| {}
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "fail.md", .{}));
    const row = try inv.summarize(a, "sid", &sv, null);
    try t.expect(!row.complete and row.last_activity_ms.? == 30);
}

test "a session directory without a journal is never removed" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "starting", .fromMode(0o700));
    try t.expectError(error.NoJournal, inv.remove(t.io, tmp.dir, "starting"));
    (try tmp.dir.openDir(t.io, "starting", .{})).close(t.io);
}

test "prune takes only idle sessions with a valid id and a journal, judged under the lock" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "starting", .fromMode(0o700));
    for ([_][]const u8{ "backup.old", "idle", "resumed" }) |id| {
        const dir = try tmp.dir.createDirPathOpen(t.io, id, .{});
        defer dir.close(t.io);
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/"), .agent);
        defer s.close();
        try testTurn(&s, a, "x", "true", 0, "ok", 10);
        // Resumed after a listing that saw it idle.
        if (mem.eql(u8, id, "resumed")) try testTurn(&s, a, "y", "true", 0, "ok", 30);
    }
    for ([_][]const u8{ "starting", "backup.old", "idle", "resumed" }) |id|
        try t.expectEqual(mem.eql(u8, id, "idle"), try inv.removeIdle(a, t.io, tmp.dir, id, 20));
    try t.expectError(error.FileNotFound, tmp.dir.openDir(t.io, "idle", .{}));
    for ([_][]const u8{ "starting", "backup.old", "resumed" }) |id| (try tmp.dir.openDir(t.io, id, .{})).close(t.io);
}

test "a session is complete exactly when recovery accepts it" {
    const Case = enum { intact, torn, duplicate, tip, epoch };
    for (std.enums.values(Case)) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
            defer s.close();
            try testTurn(&s, a, "one", "echo one", 0, "first", 10);
            try testTurn(&s, a, "two", "echo two", 0, "second", 20);
        }
        const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        const first = journal[0 .. mem.findScalar(u8, journal, '\n').? + 1];
        const meta = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        switch (case) {
            .intact => {},
            .torn => try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{{\"torn", .{journal}) }),
            .duplicate => try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{s}", .{ first, journal }) }),
            .tip => {
                const moved = try mem.replaceOwned(u8, a, meta, "\"record_tip\":8", "\"record_tip\":9");
                try t.expect(!mem.eql(u8, moved, meta));
                try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = moved });
            },
            .epoch => {
                const key = "\"epoch\":";
                const at = mem.find(u8, meta, key).? + key.len;
                var end = at;
                while (std.ascii.isDigit(meta[end])) end += 1;
                const moved = try a.print("{s}18446744073709551615{s}", .{ meta[0..at], meta[end..] });
                try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = moved });
            },
        }
        const sv = try inv.read(a, t.io, tmp.dir);
        const accepted = if (S.recover(t.allocator, t.io, tmp.dir, .{}, m.BlobHash.of("base"), try S.inspectIdentity(a, t.io, tmp.dir))) |r| blk: {
            var s = r;
            s.close();
            break :blk true;
        } else |_| false;
        try t.expectEqual(case == .intact or case == .torn, accepted);
        try t.expectEqual(accepted, (try inv.exportOf(a, "sid", &sv)).complete);
    }
}

test "a session name is printable text with no space at either end" {
    try t.expect(inv.validName("billing split"));
    try t.expect(inv.validName("界界界界界界界界界界界界界界界界界界界界界"));
    try t.expect(inv.validName(&@as([64]u8, @splat('x'))));
    try t.expect(inv.validName("a"));
    for ([_][]const u8{ "", &@as([65]u8, @splat('x')), "tab\there", "bell\x07", "\xc2\x85next", "zero\u{200b}width", "bidi\u{202e}", "\xff\xfe", " lead", "trail ", " ", "\u{a0}nbsp", "wide\u{3000}" }) |name|
        try t.expect(!inv.validName(name));
}

test "remove refuses an id that is not a plain session name" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", "..", "a/b", "../x", ".hidden" }) |id| try t.expectError(error.InvalidSession, inv.remove(t.io, tmp.dir, id));
}

test "export reports an unreadable meta file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = "{" });
    const json = try std.json.Stringify.valueAlloc(a, try inv.exportOf(a, "sid", &try inv.read(a, t.io, tmp.dir)), .{});
    try t.expect(mem.find(u8, json, "\"meta_error\":\"InvalidMeta\"") != null);
}

test "glance never parses a record that ends past the listing limit" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    {
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
        defer s.close();
        const big = try a.alloc(u8, 2 * @import("scan.zig").head_bytes);
        @memset(big, 'x');
        try testTurn(&s, a, big, "make", 0, "ok", 10);
    }
    // Only the root fits the limit; the 2 MiB turn is left unread.
    const g = try inv.glance(a, t.io, dir);
    try t.expectEqual(1, g.batches.len);
}

test "peekUpTo reads the journal only up to the head a listing saw" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
    defer s.close();
    try testTurn(&s, a, "first", "make", 0, "answer 1", 10);
    const head = @backingInt((try inv.glance(a, t.io, dir)).meta.?.head);
    // The session goes on after the listing.
    try testTurn(&s, a, "second", "make", 0, "answer 2", 20);
    const sv = try inv.peekUpTo(a, t.io, dir, head);
    try t.expectEqual(2, sv.batches.len);
    try t.expectEqual(head, @backingInt(sv.lineage[sv.lineage.len - 1].node.id));
    try t.expectEqual(sv.lineage.len + 4, (try inv.peek(a, t.io, dir)).lineage.len);
}

test "glance accepts LF exactly at the byte limit but ignores a line past it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limit = @import("scan.zig").head_bytes;
    const journal = try tmp.dir.createFile(t.io, "session.jsonl", .{});
    defer journal.close(t.io);
    for ([_]usize{ limit, limit + 1 }) |lf| {
        try journal.setLength(t.io, 0);
        try journal.writePositionalAll(t.io, "\n", lf);
        const g = try inv.glance(a, t.io, tmp.dir);
        try t.expectEqual(@as(usize, @intFromBool(lf == limit)), g.bad.len);
        if (lf == limit) try t.expectEqualStrings("InvalidRecord", g.bad[0].reason);
    }
}
