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
    {
        var s = try Store.recover(t.allocator, t.io, root, .{}, base_hash, .{});
        defer s.close();
        const pre = try s.snapshot(a);
        try t.expect(std.mem.endsWith(u8, pre.shell.cwd, "/sub"));
        try t.expectEqualStrings(description, s.tree().nodes[3].kind.model_turn.tool_calls[0].args.description orelse "");
        try t.expectEqualStrings(description, s.tree().nodes[4].kind.tool_exec.description orelse "");
        try t.expect(std.mem.find(u8, pre.bytes, "\"description\":\"" ++ description ++ "\"") != null);
        const g = try s.begin(a, .human);
        const spec: m.CommandSpec = .{ .command =
            \\[[ -z ${DROP+x} && $VIRTUAL_ENV == "$PWD/.venv" && $PATH == "$VIRTUAL_ENV/bin:"* && $(<"$HANU_CONTEXT_FILE") == *'known baseline'* ]] || exit 3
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
    try t.expectEqual(@as(usize, 0), resumed.meta.intents.len);
    const g = try resumed.begin(a, .human);
    try t.expectError(error.CallAlreadyExecuted, resumed.markIntent(g, .{ .call_id = "two" }));
}
