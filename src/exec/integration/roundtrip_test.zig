//! Offline composition fixture, a distinct module from all three production roots.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const bash = @import("hanu_exec");
const t = std.testing;
const Io = std.Io;

test "two closed local turns across restart, atomic good/bad edits, real dual-pipe spill" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var base = std.process.Environ.Map.init(a);
    try base.put("PATH", t.environ.getPosix("PATH").?);
    try base.put("DROP", "before");
    const base_hash = try bash.snapshot.fingerprint(a, &base);
    const root = try tmp.dir.createDirPathOpen(t.io, "session", .{});
    defer root.close(t.io);
    const work = try tmp.dir.createDirPathOpen(t.io, "project", .{});
    defer work.close(t.io);
    try work.createDirPath(t.io, "sub/.venv/bin");
    try work.writeFile(t.io, .{ .sub_path = "sub/.venv/bin/activate", .data = "export VIRTUAL_ENV=\"$PWD/.venv\" PATH=\"$PWD/.venv/bin:$PATH\"" });
    const start = try work.realPathFileAlloc(t.io, ".", a);
    const description = "Set up the project environment";
    var stop = bash.Cancellation.init(false);
    {
        var s = try Store.create(t.allocator, t.io, root, .{}, .{
            .initial_shell = .{ .cwd = start },
            .base_env_hash = base_hash,
            .model = "offline",
            .prompt_hash = m.BlobHash.of("prompt"),
        }, .agent);
        defer s.close();
        const guard = try s.begin(a, .human);
        var spill = Io.Writer.fixed(&.{});
        const spec: m.CommandSpec = .{ .description = description, .command =
            \\cd sub && source .venv/bin/activate && unset DROP || exit 1
            \\printf '%s\n' '{"kind":"note","text":"known baseline"}' > "$HANU_CONTEXT_FILE.tmp" && mv "$HANU_CONTEXT_FILE.tmp" "$HANU_CONTEXT_FILE" || exit 2
            \\printf 'first'
        };
        try s.markIntent(guard, .{ .call_id = "one", .command = spec.command, .description = spec.description, .cwd = start });
        try t.expectEqualStrings(description, s.meta.intent_details[0].description orelse "");
        const result = try bash.run(a, t.io, &base, (try s.snapshot(a)).shell, spec, .{
            .cancel = &stop,
            .call_id = "one",
            .scratch = root,
            .host_env = &.{.{ .key = "HANU_CONTEXT_FILE", .value = try s.draftPath(a, guard) }},
            .spill = &spill,
            .spill_path = "unused",
        });
        try t.expectEqual(@as(?u8, 0), result.exit_code);
        const commit = try s.commit(guard, &.{ .{ .user_message = .{ .text = "setup" } }, .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "one", .args = spec }} } }, .{ .tool_exec = result } }, 1000);
        try t.expect(commit.diagnostic == null and s.tree().nodes[1].kind == .context_edit);
    }
    try base.put("DROP", "after");
    try base.put("EXAMPLE", "current");
    try base.put("PATH", try a.print("{s}:/changed", .{base.get("PATH").?}));
    const latest = try bash.snapshot.fingerprint(a, &base);
    {
        var s = try Store.recover(t.allocator, t.io, root, .{}, latest, .{});
        defer s.close();
        const pre = try s.snapshot(a);
        try t.expect(std.mem.endsWith(u8, pre.shell.cwd, "/sub"));
        try t.expectEqualStrings(description, s.tree().nodes[3].kind.model_turn.tool_calls[0].args.description orelse "");
        try t.expectEqualStrings(description, s.tree().nodes[4].kind.tool_exec.description orelse "");
        try t.expect(std.mem.find(u8, pre.bytes, "\"description\":\"" ++ description ++ "\"") != null);
        const g = try s.begin(a, .human);
        const spec: m.CommandSpec = .{ .command =
            \\[[ $EXAMPLE == current && $PATH != *:/changed && -z ${DROP+x} && $VIRTUAL_ENV == "$PWD/.venv" && $PATH == "$VIRTUAL_ENV/bin:"* && $(<"$HANU_CONTEXT_FILE") == *'known baseline'* ]] || exit 3
            \\printf 'broken draft' > "$HANU_CONTEXT_FILE"
            \\printf '%040000d' 0; printf '%040000d' 0 >&2
        };
        try root.createDirPath(t.io, "artifacts");
        const path = "artifacts/call_two.log";
        const file = try root.createFile(t.io, path, .{});
        defer file.close(t.io);
        var writer = file.writerStreaming(t.io, &.{});
        try s.markIntent(g, .{ .call_id = "two", .command = spec.command, .cwd = pre.shell.cwd });
        const result = try bash.run(a, t.io, &base, pre.shell, spec, .{
            .cancel = &stop,
            .call_id = "two",
            .scratch = root,
            .host_env = &.{.{ .key = "HANU_CONTEXT_FILE", .value = try s.draftPath(a, g) }},
            .spill = &writer.interface,
            .spill_path = path,
        });
        try t.expectEqual(@as(?u8, 0), result.exit_code);
        try t.expect(!result.log_incomplete);
        try t.expectEqual(@as(u64, 80000), result.total_bytes);
        try t.expectEqualStrings(path, result.spill_path.?);
        const expected = try a.alloc(u8, 80000);
        @memset(expected, '0');
        const actual = try root.readFileAlloc(t.io, path, a, .unlimited);
        try t.expectEqual(m.BlobHash.of(expected), m.BlobHash.of(actual));
        const commit = try s.commit(g, &.{ .{ .user_message = .{ .text = "verify" } }, .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "two", .args = spec }} } }, .{ .tool_exec = result } }, 2000);
        try t.expect(commit.diagnostic != null);
        try t.expectEqualStrings("broken draft", try s.working.readFileAlloc(t.io, "context.jsonl.rejected", a, .unlimited));
        const closed = try s.snapshot(a);
        try t.expect(std.mem.startsWith(u8, closed.bytes, pre.bytes));
        try t.expect(std.mem.find(u8, closed.bytes, "context edit rejected") != null);
        try t.expect(std.mem.find(u8, closed.bytes, path) != null);
        try t.expectEqualStrings(closed.bytes, try s.working.readFileAlloc(t.io, "context.jsonl", a, .unlimited));
    }
    var resumed = try Store.recover(t.allocator, t.io, root, .{}, base_hash, .{});
    defer resumed.close();
    try t.expect(resumed.environment_changed);
    try t.expectEqual(@as(usize, 0), resumed.meta.intents.len);
    const g = try resumed.begin(a, .human);
    try t.expectError(error.CallAlreadyExecuted, resumed.markIntent(g, .{ .call_id = "two" }));
}

test "turn_diff and store TurnFiles agree on truncated across the 64 KiB Record envelope boundary" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Verify TurnDiff's reserved envelope matches the actual Store.Record wrapper.
    const zero = m.BlobHash{ .digest = @splat(0) };
    const empty: Store.TurnFiles = .{ .head = .root, .state = .ok, .reason = null, .truncated = false, .files = &.{} };
    const record_len = (try std.json.Stringify.valueAlloc(a, Store.Record{ .hash = &zero.hex(), .nodes = &.{}, .turn_files = empty }, .{})).len;
    const payload_len = (try std.json.Stringify.valueAlloc(a, empty, .{})).len;
    try t.expectEqual(bash.TurnDiff.record_envelope_bytes, record_len - payload_len);

    var base = std.process.Environ.Map.init(a);
    try base.put("PATH", t.environ.getPosix("PATH").?);
    const repo = try tmp.dir.createDirPathOpen(t.io, "repo", .{ .open_options = .{ .iterate = true } });
    defer repo.close(t.io);
    const repo_cwd = try repo.realPathFileAlloc(t.io, ".", a);
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "config", "user.name", "Test" },
        &.{ "git", "config", "user.email", "test@example.org" },
        &.{ "git", "config", "commit.gpgsign", "false" },
        &.{ "git", "commit", "-q", "--allow-empty", "-m", "initial" },
    }) |argv| {
        const res = try std.process.run(a, t.io, .{ .argv = argv, .cwd = .{ .dir = repo }, .environ_map = &base });
        try t.expect(res.term.success());
    }

    const session_dir = try tmp.dir.createDirPathOpen(t.io, "session", .{ .open_options = .{ .iterate = true } });
    defer session_dir.close(t.io);
    var s = try Store.create(t.allocator, t.io, session_dir, .{}, .{
        .initial_shell = .{ .cwd = repo_cwd },
        .base_env_hash = try bash.snapshot.fingerprint(a, &base),
        .model = "offline",
        .prompt_hash = m.BlobHash.of("prompt"),
    }, .agent);
    defer s.close();

    const turn = [_]m.NodeKind{ .{ .user_message = .{ .text = "hi" } }, .{ .model_turn = .{ .assistant_text = "ok" } } };
    const head1 = (try s.commit(try s.begin(a, .human), &turn, 1)).head;
    const head2 = (try s.commit(try s.begin(a, .human), &turn, 2)).head;

    // 100 files whose escaped JSON sits in the ~65,500-byte zone: fits in 65536
    // without the 100-byte Record wrapper, exceeds 65536 with it.
    var names: [100][]const u8 = undefined;
    var expected_files: [100]Store.TurnFiles.File = undefined;
    const ctrl98: [98]u8 = @splat(1);
    const ctrl99: [99]u8 = @splat(1);
    for (0..100) |i| {
        names[i] = if (i < 64)
            try a.print("{s}{d:0>3}", .{ &ctrl98, i })
        else
            try a.print("{s}{d:0>3}", .{ &ctrl99, i });
        expected_files[i] = .{ .path = names[i], .status = .A, .added = 0, .deleted = 0, .reason = null };
    }
    const bare_all = try std.json.Stringify.valueAlloc(a, Store.TurnFiles{
        .head = @fromBackingInt(@intCast(std.math.maxInt(u64))),
        .state = .ok,
        .reason = null,
        .truncated = false,
        .files = &expected_files,
    }, .{});
    const wrapped_all = try std.json.Stringify.valueAlloc(a, Store.Record{
        .hash = &zero.hex(),
        .nodes = &.{},
        .turn_files = .{ .head = head1, .state = .ok, .reason = null, .truncated = false, .files = &expected_files },
    }, .{});
    try t.expect(bare_all.len <= 65536);
    try t.expect(wrapped_all.len > 65536);

    // Case 1: all 100 files -> both turn_diff and Store must agree on truncated=true (99 files).
    var activity: bash.TurnDiff.Activity = .{ .a = a };
    try activity.enter(t.io);
    var d1 = try bash.TurnDiff.start(a, t.io, &base, repo_cwd, .{ .activity = &activity, .scan_timeout = .fromSeconds(60) });
    defer d1.deinit();
    for (names) |name| try repo.writeFile(t.io, .{ .sub_path = name, .data = "" });
    var diff1 = try d1.finish();
    diff1.head = head1;
    try t.expectEqual(.ok, diff1.state);
    try t.expect(diff1.truncated);
    try t.expectEqual(@as(usize, 99), diff1.files.len);
    const off1 = try s.journal.length(t.io);
    try s.appendTurnFiles(diff1);
    try t.expect(try s.journal.length(t.io) - off1 <= 65536 + 1);
    const stored1 = (try s.turnFiles(a, head1)).?;
    try t.expectEqual(diff1.truncated, stored1.truncated);
    try t.expectEqual(diff1.files.len, stored1.files.len);

    // Case 2: 99 files -> fits with Record envelope; both agree on truncated=false (99 files).
    for (names) |name| try repo.deleteFile(t.io, name);
    var d2 = try bash.TurnDiff.start(a, t.io, &base, repo_cwd, .{ .activity = &activity, .scan_timeout = .fromSeconds(60) });
    defer d2.deinit();
    for (names[0..99]) |name| try repo.writeFile(t.io, .{ .sub_path = name, .data = "" });
    var diff2 = try d2.finish();
    diff2.head = head2;
    try t.expectEqual(.ok, diff2.state);
    try t.expect(!diff2.truncated);
    try t.expectEqual(@as(usize, 99), diff2.files.len);
    const off2 = try s.journal.length(t.io);
    try s.appendTurnFiles(diff2);
    try t.expect(try s.journal.length(t.io) - off2 <= 65536 + 1);
    const stored2 = (try s.turnFiles(a, head2)).?;
    try t.expectEqual(diff2.truncated, stored2.truncated);
    try t.expectEqual(diff2.files.len, stored2.files.len);

    try Store.verify(t.allocator, t.io, session_dir);
}
