//! Tests for L1 `hanu_store` feedback logs, `route.json`, evidence verification,
//! redaction, truncation, concurrency, and `hanu_ownership` permissions.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const mem = std.mem;
const m = @import("hanu_model");
const uf = m.user_feedback;
const S = @import("session.zig");
const fb = S.feedback;
const fs = S.fs;

const proj_a = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".*;
const proj_b = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210".*;

fn sessionInit(key_names: []const []const u8) m.SessionInit {
    return .{
        .initial_shell = .{ .cwd = "/workspace/project-a" },
        .base_env_hash = m.BlobHash.of("base"),
        .model = "openai/gpt-5.4",
        .prompt_hash = m.BlobHash.of("prompt"),
        .key_names = key_names,
    };
}

fn writeSegmentFile(dir: Io.Dir, name: []const u8, data: []const u8) !void {
    const f = try dir.createFile(t.io, name, .{ .truncate = true, .permissions = .fromMode(0o600) });
    defer f.close(t.io);
    try f.writeStreamingAll(t.io, data);
    try f.sync(t.io);
}

fn appendHost(root: Io.Dir, stem: []const u8, id: []const u8, ts_ms: i64, rating: uf.Rating) !fb.Receipt {
    return fb.appendFeedback(t.allocator, t.io, root, stem, .{
        .id = id,
        .ts_ms = ts_ms,
        .rating = rating,
        .target = .{ .type = .host },
    });
}

fn segmentName(a: mem.Allocator, stem: []const u8, idx: usize, total: usize) ![]const u8 {
    return if (idx < total) a.print("{s}.{d:0>6}.jsonl", .{ stem, idx }) else a.print("{s}.jsonl", .{stem});
}

test "feedback: 0700/0600 permissions and hanu_ownership reject symlinks, hardlinks, FIFOs and loose modes" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Invalid stems and route keys are refused before touching disk.
    for ([_][]const u8{ "", "../escape", "ABCD" ++ "000000000000000000000000000000000000000000000000000000000000" }) |bad_stem| {
        try t.expectError(error.InvalidStem, appendHost(tmp.dir, bad_stem, "fb-bad-stem", 1, .up));
        try t.expectError(error.InvalidStem, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = bad_stem } }));
        try t.expectError(error.InvalidStem, fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = bad_stem } }));
    }
    try t.expectError(error.InvalidRouteKey, fb.readRoute(a, t.io, tmp.dir, "../etc"));

    // Normal creation sets 0700 on dirs and 0600 (nlink=1) on log and lock files.
    const r = try appendHost(tmp.dir, &proj_a, "fb-perm-1", 100, .up);
    try t.expect(r.saved and !r.deduplicated);

    const fb_stat = try tmp.dir.statFile(t.io, "feedback", .{ .follow_symlinks = false });
    try t.expectEqual(@as(u32, 0o700), fb_stat.permissions.toMode() & 0o777);
    const active_name = try a.print("feedback/{s}.jsonl", .{&proj_a});
    const lock_name = try a.print("feedback/{s}.lock", .{&proj_a});
    for ([_][]const u8{ active_name, lock_name }) |path| {
        const st = try tmp.dir.statFile(t.io, path, .{ .follow_symlinks = false });
        try t.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o7777);
        try t.expectEqual(@as(u64, 1), st.nlink);
    }

    // Group-readable active log (0640) rejected by both writer and reader.
    try tmp.dir.setFilePermissions(t.io, active_name, .fromMode(0o640), .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, &proj_a, "fb-perm-2", 200, .down));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } }));
    try tmp.dir.setFilePermissions(t.io, active_name, .fromMode(0o600), .{});

    // Hardlink (nlink == 2) on active log rejected by writer and reader.
    const hard_copy = try a.print("feedback/{s}.hardcopy", .{&proj_a});
    try tmp.dir.hardLink(active_name, tmp.dir, hard_copy, t.io, .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, &proj_a, "fb-perm-hard", 201, .down));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } }));
    try tmp.dir.deleteFile(t.io, hard_copy);

    // Loose permissions on lock file (0640) rejected.
    try tmp.dir.setFilePermissions(t.io, lock_name, .fromMode(0o640), .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, &proj_a, "fb-perm-lock", 202, .down));
    try tmp.dir.setFilePermissions(t.io, lock_name, .fromMode(0o600), .{});

    // Symlink active log (both live target and dangling) rejected.
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    try writeSegmentFile(fb_dir, "decoy", "");
    try fb_dir.symLink(t.io, "decoy", "_global.jsonl", .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, fb.global_stem, "fb-sym", 203, .up));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } }));
    try fb_dir.deleteFile(t.io, "_global.jsonl");
    try fb_dir.symLink(t.io, "does-not-exist", "_global.jsonl", .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, fb.global_stem, "fb-dangling", 204, .up));
    try fb_dir.deleteFile(t.io, "_global.jsonl");

    // FIFO at active log never hangs and is rejected with UnsafeFile.
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", "_global.jsonl" }, .cwd = .{ .dir = fb_dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    try fb_dir.setFilePermissions(t.io, "_global.jsonl", .fromMode(0o600), .{});
    try t.expectError(error.UnsafeFile, appendHost(tmp.dir, fb.global_stem, "fb-fifo", 205, .up));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } }));
    try fb_dir.deleteFile(t.io, "_global.jsonl");

    // Loose permissions on feedback/ directory (0750) rejected.
    try tmp.dir.setFilePermissions(t.io, "feedback", .fromMode(0o750), .{});
    try t.expectError(error.UnsafeDirectory, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .all }));
    try t.expectError(error.UnsafeDirectory, appendHost(tmp.dir, fb.global_stem, "fb-dirmode", 206, .up));
    try tmp.dir.setFilePermissions(t.io, "feedback", .fromMode(0o700), .{});

    // Symlink feedback/ directory rejected.
    var tmp2 = t.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    try tmp2.dir.createDir(t.io, "real_fb", .fromMode(0o700));
    try tmp2.dir.symLink(t.io, "real_fb", "feedback", .{ .is_directory = true });
    try t.expectError(error.UnsafeDirectory, appendHost(tmp2.dir, fb.global_stem, "fb-symdir", 207, .up));
    try t.expectError(error.UnsafeDirectory, fb.query(t.allocator, a, t.io, tmp2.dir, .{ .scope = .all }));
}

test "feedback: concurrent writers serialize under .lock without touching session.jsonl lock" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Hold an exclusive session.jsonl lock throughout the entire concurrent feedback burst.
    const sdir = try tmp.dir.createDirPathOpen(t.io, try a.print("sessions/{s}/live-sid", .{&proj_a}), .{ .open_options = .{ .iterate = true } });
    defer sdir.close(t.io);
    var live = try S.create(t.allocator, t.io, sdir, .{}, sessionInit(&.{}), .agent);
    defer live.close();

    const Worker = struct {
        fn run(root: Io.Dir, worker_id: usize) anyerror!void {
            var local = std.heap.ArenaAllocator.init(t.allocator);
            defer local.deinit();
            const la = local.allocator();
            for (0..12) |i| {
                const id = try la.print("fb-w{d}-{d}", .{ worker_id, i });
                const rec = try fb.appendFeedback(t.allocator, t.io, root, &proj_a, .{
                    .id = id,
                    .ts_ms = @intCast(1000 + worker_id * 100 + i),
                    .rating = .up,
                    .note = try la.print("worker {d} item {d}", .{ worker_id, i }),
                    .target = .{ .type = .session, .project_key = &proj_a, .session_id = "live-sid" },
                });
                try t.expect(rec.saved and !rec.deduplicated);

                // Every worker also retries one shared idempotent ID concurrently.
                const shared = try fb.appendFeedback(t.allocator, t.io, root, &proj_a, .{
                    .id = "fb-shared-retry",
                    .ts_ms = @intCast(5000 + worker_id),
                    .rating = .note,
                    .note = "shared idempotent payload",
                    .target = .{ .type = .host },
                });
                try t.expect(shared.saved);
            }
        }
    };

    const workers = 4;
    var futures: [workers]Io.Future(anyerror!void) = undefined;
    for (&futures, 0..) |*fut, w| {
        fut.* = try t.io.concurrent(Worker.run, .{ tmp.dir, w });
    }
    for (&futures) |*fut| try fut.await(t.io);

    // Every record is intact and verified, with exact count: 4*12 unique + 1 shared = 49.
    const res = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
    try t.expectEqual(@as(usize, 0), res.skipped_corrupt);
    try t.expectEqual(@as(usize, 49), res.entries.len);
}

test "feedback: idempotent dedup, conflicting ID refusal and sync-failure rollback" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const base: uf.FeedbackRecord = .{
        .id = "fb-dedup-1",
        .ts_ms = 1234,
        .source = .human,
        .rating = .down,
        .kind = .prompt,
        .note = "lost constraint",
        .target = .{ .type = .host },
        .observed = .{ .head = 3, .branch = "main" },
        .binding = .pending,
    };

    const first = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, base);
    try t.expect(first.saved and !first.deduplicated and first.binding == .pending and first.ts_ms == 1234);

    // Retry with different ts_ms, observed and binding -> original receipt, no extra line.
    const size_before = (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size;
    var retry = base;
    retry.ts_ms = 9999;
    retry.observed = .{ .head = 9, .branch = "other" };
    retry.binding = .bound;
    const dup = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, retry);
    try t.expect(dup.saved and dup.deduplicated and dup.binding == .pending and dup.ts_ms == 1234);
    try t.expectEqual(size_before, (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size);

    // Same ID with different payload or cross-type reuse -> ConflictingSubmissionId.
    var conflict = base;
    conflict.rating = .up;
    try t.expectError(error.ConflictingSubmissionId, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, conflict));
    try t.expectEqual(size_before, (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size);
    try t.expectError(error.ConflictingSubmissionId, fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-dedup-1",
        .fb_id = "fb-other",
        .ts_ms = 2000,
        .status = .unbound,
    }));

    // Bind and resolution idempotent retry and conflict.
    const b: uf.BindRecord = .{ .id = "bind-1", .fb_id = "fb-dedup-1", .ts_ms = 1500, .status = .unbound, .reason = "cancelled" };
    try t.expect(!(try fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, b)).deduplicated);
    const b_dup = try fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, .{ .id = b.id, .fb_id = b.fb_id, .ts_ms = 1600, .status = .unbound, .reason = "cancelled" });
    try t.expect(b_dup.deduplicated and b_dup.ts_ms == 1500);
    try t.expectError(error.ConflictingSubmissionId, fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, .{ .id = b.id, .fb_id = b.fb_id, .ts_ms = 1600, .status = .unbound, .reason = "other" }));

    const res: uf.ResolutionRecord = .{ .id = "res-1", .fb_id = "fb-dedup-1", .ts_ms = 1700, .status = .triaged, .note = "investigating" };
    try t.expect(!(try fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, res)).deduplicated);
    const r_dup = try fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, .{ .id = res.id, .fb_id = res.fb_id, .ts_ms = 1800, .status = .triaged, .note = "investigating" });
    try t.expect(r_dup.deduplicated and r_dup.ts_ms == 1700);
    try t.expectError(error.ConflictingSubmissionId, fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, .{ .id = res.id, .fb_id = res.fb_id, .ts_ms = 1800, .status = .wontfix }));

    // Sync failure rolls back the appended line and never reports saved.
    const before_fail = (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size;
    var fail_io = t.io;
    var ops = fail_io.vtable.*;
    ops.fileSync = struct {
        fn fail(_: ?*anyopaque, _: Io.File) Io.File.SyncError!void {
            return error.NoSpaceLeft;
        }
    }.fail;
    fail_io.vtable = &ops;
    try t.expectError(error.NoSpaceLeft, fb.appendFeedback(t.allocator, fail_io, tmp.dir, fb.global_stem, .{
        .id = "fb-sync-fail",
        .ts_ms = 2100,
        .rating = .up,
        .target = .{ .type = .host },
    }));
    try t.expectEqual(before_fail, (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size);
    try t.expect(try fb.show(t.allocator, a, t.io, tmp.dir, null, "fb-sync-fail") == null);
}

test "feedback: torn tail ignored by readers and repaired by writers; interior corruption refused by writers" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    _ = try appendHost(tmp.dir, fb.global_stem, "fb-good-1", 100, .up);

    // Append an unterminated torn tail.
    const active = try tmp.dir.openFile(t.io, "feedback/_global.jsonl", .{ .mode = .read_write });
    const good_len = try active.length(t.io);
    try active.writePositionalAll(t.io, "{\"v\":1,\"hash\":\"partial", good_len);
    active.close(t.io);

    // Readers silently ignore torn tail without reporting skipped_corrupt.
    const q1 = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } });
    try t.expectEqual(@as(usize, 0), q1.skipped_corrupt);
    try t.expectEqual(@as(usize, 1), q1.entries.len);
    try t.expectEqualStrings("fb-good-1", q1.entries[0].folded.feedback.id);

    // Next writer truncates torn tail under lock and appends cleanly.
    const r2 = try appendHost(tmp.dir, fb.global_stem, "fb-good-2", 200, .down);
    try t.expect(r2.saved and !r2.deduplicated);
    const raw_after = try tmp.dir.readFileAlloc(t.io, "feedback/_global.jsonl", a, .unlimited);
    try t.expect(mem.find(u8, raw_after, "partial") == null);
    const q2 = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } });
    try t.expectEqual(@as(usize, 0), q2.skipped_corrupt);
    try t.expectEqual(@as(usize, 2), q2.entries.len);

    // Append a newline-terminated corrupt line (bad checksum) + another valid line after it.
    const fb3_line = try uf.Envelope.encode(a, .{ .feedback = .{ .id = "fb-good-3", .ts_ms = 300, .rating = .note, .target = .{ .type = .host } } });
    const bad_line = try mem.replaceOwned(u8, a, fb3_line, "fb-good-3", "fb-tamper");
    const corrupt_data = try a.print("{s}{s}\n{s}\n", .{ raw_after, bad_line, fb3_line });
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    try writeSegmentFile(fb_dir, "_global.jsonl", corrupt_data);

    // Writers refuse interior corruption and leave file unchanged.
    try t.expectError(error.CorruptFeedbackLog, appendHost(tmp.dir, fb.global_stem, "fb-after-corrupt", 400, .up));
    try t.expectEqualStrings(corrupt_data, try tmp.dir.readFileAlloc(t.io, "feedback/_global.jsonl", a, .unlimited));

    // Readers skip corrupt line, report skipped_corrupt == 1, and still surface fb-good-1, 2, 3.
    const q3 = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } });
    try t.expectEqual(@as(usize, 1), q3.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), q3.entries.len);

    const ex = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } });
    try t.expectEqual(@as(usize, 1), ex.skipped_corrupt);
    try t.expectEqual(@as(usize, 3), ex.included_records);

    // Rotated corruption does not hide later IDs or permit rewriting history.
    try fb_dir.rename("_global.jsonl", fb_dir, "_global.000001.jsonl", t.io);
    var retry = (try uf.Envelope.decode(a, fb3_line)).payload.feedback;
    retry.ts_ms = 999;
    const dup = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, retry);
    try t.expect(dup.deduplicated and dup.ts_ms == 300);
    retry.rating = .down;
    try t.expectError(error.ConflictingSubmissionId, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, retry));
    try t.expectEqualStrings(corrupt_data, try fb_dir.readFileAlloc(t.io, "_global.000001.jsonl", a, .unlimited));
}

test "feedback: 16 MiB active segment rotation keeps .lock inode and preserves dedup and resolutions" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Seed an active segment just under 16 MiB using one pre-encoded valid 1 KiB line repeated in chunks.
    _ = try appendHost(tmp.dir, &proj_a, "fb-16m-first", 100, .down);
    const lock_path = try a.print("feedback/{s}.lock", .{&proj_a});
    const lock_inode_before = (try tmp.dir.statFile(t.io, lock_path, .{ .follow_symlinks = false })).inode;

    const note_1k: [1024]u8 = @splat('x');
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    const active_name = try a.print("{s}.jsonl", .{&proj_a});
    const active = try fb_dir.openFile(t.io, active_name, .{ .mode = .read_write });
    var offset = try active.length(t.io);

    const fill_line = try a.print("{s}\n", .{try uf.Envelope.encode(a, .{ .feedback = .{
        .id = "fb-fill",
        .ts_ms = 200,
        .rating = .note,
        .note = &note_1k,
        .target = .{ .type = .host },
    } })});
    const copies: usize = 512;
    const chunk = try a.alloc(u8, fill_line.len * copies);
    for (0..copies) |i| @memcpy(chunk[i * fill_line.len ..][0..fill_line.len], fill_line);
    while (offset + fill_line.len <= uf.max_segment_bytes) {
        const rem_lines = @min(copies, @as(usize, @intCast((uf.max_segment_bytes - offset) / @as(u64, @intCast(fill_line.len)))));
        const bytes = chunk[0 .. rem_lines * fill_line.len];
        try active.writePositionalAll(t.io, bytes, offset);
        offset += bytes.len;
    }
    try active.sync(t.io);
    active.close(t.io);
    try t.expect(offset <= uf.max_segment_bytes and offset + fill_line.len > uf.max_segment_bytes);

    // Both the active scan and rotated retry must stay within a 1 MiB streaming buffer.
    var scratch: std.heap.FixedBufferAllocator = .init(try a.alloc(u8, 1024 * 1024));
    const r_rot = try fb.appendFeedback(scratch.allocator(), t.io, tmp.dir, &proj_a, .{
        .id = "fb-16m-trigger",
        .ts_ms = 99999,
        .rating = .up,
        .note = &note_1k,
        .target = .{ .type = .host },
    });
    try t.expect(r_rot.saved and !r_rot.deduplicated);

    const rot_stat = try tmp.dir.statFile(t.io, try a.print("feedback/{s}.000001.jsonl", .{&proj_a}), .{ .follow_symlinks = false });
    try t.expectEqual(offset, rot_stat.size);
    try t.expectEqual(@as(u32, 0o600), rot_stat.permissions.toMode() & 0o7777);

    const active_stat = try tmp.dir.statFile(t.io, try a.print("feedback/{s}.jsonl", .{&proj_a}), .{ .follow_symlinks = false });
    try t.expect(active_stat.size > 0 and active_stat.size < 2048);
    try t.expectEqual(@as(u32, 0o600), active_stat.permissions.toMode() & 0o7777);
    try t.expectEqual(lock_inode_before, (try tmp.dir.statFile(t.io, lock_path, .{ .follow_symlinks = false })).inode);

    // Cross-segment dedup and resolution fold across `.000001.jsonl` + active segment.
    scratch.reset();
    const dup = try fb.appendFeedback(scratch.allocator(), t.io, tmp.dir, &proj_a, .{
        .id = "fb-16m-first",
        .ts_ms = 55555,
        .rating = .down,
        .target = .{ .type = .host },
    });
    try t.expect(dup.saved and dup.deduplicated and dup.ts_ms == 100);

    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-16m-first",
        .fb_id = "fb-16m-first",
        .ts_ms = 100000,
        .status = .promoted,
        .proposal_id = "prop-16m",
    });
    const shown = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-16m-first")).?;
    try t.expectEqual(@as(?uf.ResolutionStatus, .promoted), shown.entry.folded.status());
    try t.expect(!shown.entry.folded.isOpen());
}

test "feedback: pending -> bind -> resolution folding, target provenance, and missing_evidence on deletion" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const route1_id: uf.RouteIdentity = .{ .normalized_base_url = "https://api.example.test/v1", .api = "responses", .profile = null, .wire_model = "gpt-5.4" };
    const rk1 = try uf.routeKey(a, route1_id);
    try fb.ensureRoute(t.allocator, t.io, tmp.dir, route1_id.descriptor(&rk1));
    const route2_id: uf.RouteIdentity = .{ .normalized_base_url = "https://api.z.ai/api/paas/v4", .api = "chat_completions", .profile = "glm", .wire_model = "glm-4.7" };
    const rk2 = try uf.routeKey(a, route2_id);
    try fb.ensureRoute(t.allocator, t.io, tmp.dir, route2_id.descriptor(&rk2));

    const prompt_hash = m.BlobHash.of("effective-prompt-v1").hex();
    const profile = m.BlobHash.of("profile-v1").hex();

    // Real session with provenance on model_turn (2), tool_exec (3), mixed-model continuation (4..5), and diverged branch `alt`.
    const sdir = try tmp.dir.createDirPathOpen(t.io, try a.print("sessions/{s}/sid-1", .{&proj_a}), .{ .open_options = .{ .iterate = true } });
    defer sdir.close(t.io);
    var ep_mixed_end: u64 = 0;
    var alt_node: u64 = 0;
    {
        var s = try S.create(t.allocator, t.io, sdir, .{}, sessionInit(&.{"ACME_SECRET"}), .agent);
        defer s.close();

        const g1 = try s.begin(a, .human);
        try s.markIntent(g1, .{ .call_id = "call-7", .command = "zig build" });
        const c1 = try s.commit(g1, &.{
            .{ .user_message = .{ .text = "build offline" } },
            .{ .model_turn = .{
                .model = "openai/gpt-5.4",
                .provider = "openai",
                .effort = .high,
                .tool_calls = &.{.{ .call_id = "call-7", .args = .{ .command = "zig build" } }},
                .route_key = &rk1,
                .effective_prompt_hash = &prompt_hash,
                .profile_hash = &profile,
                .run_purpose = .eval,
                .served_model = "gpt-5.4-2026-04",
                .system_fingerprint = "fp_abc123",
            } },
            .{ .tool_exec = .{ .call_id = "call-7", .command = "zig build", .exit_code = 0 } },
        }, 1000);
        try t.expectEqual(@as(u64, 3), @backingInt(c1.head));

        const g2 = try s.begin(a, .human);
        ep_mixed_end = @backingInt((try s.commit(g2, &.{
            .{ .user_message = .{ .text = "keep going", .source = .steer } },
            .{ .model_turn = .{ .model = "zai/glm-4.7", .provider = "zai", .effort = .medium, .assistant_text = "done", .route_key = &rk2, .effective_prompt_hash = &prompt_hash, .run_purpose = .eval } },
        }, 2000)).head);

        _ = try s.selectHead("alt", .root, null);
        alt_node = @backingInt((try s.commit(try s.begin(a, .human), &.{
            .{ .user_message = .{ .text = "other branch" } },
            .{ .model_turn = .{ .model = "openai/gpt-5.4", .assistant_text = "branch answer" } },
        }, 3000)).head);
    }

    // 1. Pending episode -> bound [1..3] -> promoted (closed).
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-ep",
        .ts_ms = 1000,
        .rating = .down,
        .kind = .prompt,
        .acceptance = .rejected,
        .note = "lost offline build rule",
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .run_id = "run-1", .turn_seq = 1 },
        .binding = .pending,
    });
    _ = try fb.appendBind(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "bind-ep",
        .fb_id = "fb-ep",
        .ts_ms = 1100,
        .status = .bound,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = 1, .end_node = 3, .run_id = "run-1", .turn_seq = 1 },
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{ .id = "res-ep-1", .fb_id = "fb-ep", .ts_ms = 1300, .status = .promoted, .proposal_id = "prop-1" });

    // 2..7. Direct targets: model_turn, matching/mismatched tool_call, wrong node kind, mixed-model episode, cross-branch episode.
    for ([_]uf.FeedbackRecord{
        .{ .id = "fb-mt", .ts_ms = 1400, .rating = .up, .target = .{ .type = .model_turn, .project_key = &proj_a, .session_id = "sid-1", .node_id = 2 } },
        .{ .id = "fb-tool-ok", .ts_ms = 1500, .rating = .down, .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sid-1", .node_id = 3, .call_id = "call-7" } },
        .{ .id = "fb-tool-bad", .ts_ms = 1600, .rating = .down, .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sid-1", .node_id = 3, .call_id = "wrong-call" } },
        .{ .id = "fb-mt-wrong-kind", .ts_ms = 1650, .rating = .down, .target = .{ .type = .model_turn, .project_key = &proj_a, .session_id = "sid-1", .node_id = 3 } },
        .{ .id = "fb-mixed", .ts_ms = 1700, .rating = .note, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = 1, .end_node = ep_mixed_end } },
        .{ .id = "fb-disconnected", .ts_ms = 1750, .rating = .note, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = 1, .end_node = alt_node } },
        .{ .id = "fb-unbound", .ts_ms = 1800, .rating = .note, .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .run_id = "run-2", .turn_seq = 2 }, .binding = .pending },
    }) |rec| _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, rec);
    _ = try fb.appendBind(t.allocator, t.io, tmp.dir, &proj_a, .{ .id = "bind-unbound", .fb_id = "fb-unbound", .ts_ms = 1810, .status = .unbound, .reason = "cancelled before publication" });
    _ = try appendHost(tmp.dir, fb.global_stem, "fb-host", 1900, .up);

    // Verify show() provenance, ancestor walk, mismatch rejections, mixed-model clearing, and unbound/host survival.
    const show_ep = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-ep")).?;
    try t.expect(show_ep.entry.binding == .bound and show_ep.entry.folded.status() == .promoted and !show_ep.entry.folded.isOpen());
    try t.expectEqualStrings("openai/gpt-5.4", show_ep.entry.provenance.model.?);
    try t.expectEqualStrings(&rk1, show_ep.entry.provenance.route_key.?);
    try t.expectEqualStrings("gpt-5.4-2026-04", show_ep.entry.provenance.served_model.?);
    try t.expectEqualStrings("fp_abc123", show_ep.entry.provenance.system_fingerprint.?);
    try t.expectEqualStrings(&prompt_hash, show_ep.entry.provenance.effective_prompt_hash.?);
    try t.expectEqualStrings(&profile, show_ep.entry.provenance.profile_hash.?);
    try t.expectEqual(@as(?m.RunPurpose, .eval), show_ep.entry.provenance.run_purpose);
    try t.expectEqual(@as(?m.Effort, .high), show_ep.entry.provenance.effort);
    try t.expectEqualStrings("https://api.example.test/v1", show_ep.entry.provenance.route.?.normalized_base_url);

    const show_mt = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mt")).?;
    try t.expect(show_mt.entry.binding == .bound and mem.eql(u8, "fp_abc123", show_mt.entry.provenance.system_fingerprint.?));

    const show_tool = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-tool-ok")).?;
    try t.expect(show_tool.entry.binding == .bound);
    try t.expectEqualStrings("openai/gpt-5.4", show_tool.entry.provenance.model.?);
    try t.expectEqualStrings(&rk1, show_tool.entry.provenance.route_key.?);

    for ([_][]const u8{ "fb-tool-bad", "fb-mt-wrong-kind", "fb-disconnected" }) |bad_id| {
        try t.expectEqual(uf.BindState.missing_evidence, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, bad_id)).?.entry.binding);
    }
    const show_mixed = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mixed")).?;
    try t.expect(show_mixed.entry.binding == .bound and show_mixed.entry.provenance.mixed_models);
    try t.expect(show_mixed.entry.provenance.model == null and show_mixed.entry.provenance.route_key == null and show_mixed.entry.provenance.profile_hash == null);
    try t.expectEqual(uf.BindState.unbound, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-unbound")).?.entry.binding);

    // Search order: project_key -> _global -> all other projects.
    const show_host = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-host")).?;
    try t.expectEqualStrings(fb.global_stem, show_host.stem);
    try t.expectEqual(uf.BindState.bound, show_host.entry.binding);
    try t.expectEqualStrings(&proj_a, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-mt")).?.stem);
    try t.expectEqualStrings(&proj_a, (try fb.findStem(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-mt")).?);

    // open_only and since_ms filters.
    const open_only = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .open_only = true });
    for (open_only.entries) |e| try t.expect(!mem.eql(u8, e.folded.feedback.id, "fb-ep"));
    const since = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .all, .since_ms = 1800 });
    try t.expectEqual(@as(usize, 2), since.entries.len);
    try t.expectEqualStrings("fb-host", since.entries[0].folded.feedback.id);
    try t.expectEqualStrings("fb-unbound", since.entries[1].folded.feedback.id);

    // Corrupt meta.json: journal lines stay salvageable, but publication evidence is lost.
    try fs.atomic(t.io, sdir, "meta.json", "not-json");
    const salvage = try S.inventory.peek(a, t.io, sdir);
    try t.expect(salvage.meta == null and salvage.root() != null);
    const corrupt = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mt")).?;
    try t.expect(corrupt.entry.binding == .missing_evidence and corrupt.entry.provenance.isEmpty());

    // Delete the session directory -> previously bound targets report missing_evidence; unbound/host survive.
    try tmp.dir.deleteTree(t.io, try a.print("sessions/{s}/sid-1", .{&proj_a}));
    for ([_][]const u8{ "fb-ep", "fb-mt", "fb-tool-ok", "fb-mixed" }) |id| {
        const after = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, id)).?;
        try t.expect(after.entry.binding == .missing_evidence and after.entry.provenance.isEmpty());
    }
    try t.expectEqual(uf.BindState.unbound, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-unbound")).?.entry.binding);
    try t.expectEqual(uf.BindState.bound, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-host")).?.entry.binding);
}

test "feedback: route.json is write-once, ownership-checked, and tolerates concurrent creation races" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const id: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.example.test/v1",
        .api = "chat_completions",
        .profile = "kimi",
        .wire_model = "kimi-k2.5",
    };
    const rk = try uf.routeKey(a, id);
    const desc = id.descriptor(&rk);

    try t.expect(try fb.readRoute(a, t.io, tmp.dir, &rk) == null);

    // Concurrent writers racing to create the exact same route.json all succeed cleanly.
    const Race = struct {
        fn run(root: Io.Dir, d: uf.RouteDescriptor) anyerror!void {
            try fb.ensureRoute(t.allocator, t.io, root, d);
        }
    };
    var futures: [6]Io.Future(anyerror!void) = undefined;
    for (&futures) |*fut| fut.* = try t.io.concurrent(Race.run, .{ tmp.dir, desc });
    for (&futures) |*fut| try fut.await(t.io);

    const route_path = try a.print("models/{s}/route.json", .{&rk});
    const st1 = try tmp.dir.statFile(t.io, route_path, .{ .follow_symlinks = false });
    try t.expectEqual(@as(u32, 0o600), st1.permissions.toMode() & 0o7777);
    try t.expectEqual(@as(u64, 1), st1.nlink);
    try t.expectEqual(@as(u32, 0o700), (try tmp.dir.statFile(t.io, "models", .{})).permissions.toMode() & 0o777);
    try t.expectEqual(@as(u32, 0o700), (try tmp.dir.statFile(t.io, try a.print("models/{s}", .{&rk}), .{})).permissions.toMode() & 0o777);

    // Second ensureRoute is a write-once fast-path no-op (inode unchanged).
    try fb.ensureRoute(t.allocator, t.io, tmp.dir, desc);
    try t.expectEqual(st1.inode, (try tmp.dir.statFile(t.io, route_path, .{ .follow_symlinks = false })).inode);

    const loaded = (try fb.readRoute(a, t.io, tmp.dir, &rk)).?;
    try t.expectEqualDeep(desc, loaded);

    // Reject loose mode or hardlink on route.json.
    try tmp.dir.setFilePermissions(t.io, route_path, .fromMode(0o644), .{});
    try t.expectError(error.UnsafeFile, fb.readRoute(a, t.io, tmp.dir, &rk));
    try t.expectError(error.UnsafeFile, fb.ensureRoute(t.allocator, t.io, tmp.dir, desc));
    try tmp.dir.setFilePermissions(t.io, route_path, .fromMode(0o600), .{});

    // Tampered route.json fails digest verification.
    const route_dir = try tmp.dir.openDir(t.io, try a.print("models/{s}", .{&rk}), .{ .iterate = true });
    defer route_dir.close(t.io);
    try writeSegmentFile(route_dir, "route.json", try mem.replaceOwned(u8, a, try route_dir.readFileAlloc(t.io, "route.json", a, .unlimited), "kimi-k2.5", "tampered"));
    try t.expectError(error.InvalidRouteDescriptor, fb.readRoute(a, t.io, tmp.dir, &rk));
}

test "feedback: export redacts private_env keys/values, active secrets and extra headers, and never touches blobs or credentials" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Create a session with key_names, meta.private_env, and canary blobs/credentials files.
    const sdir = try tmp.dir.createDirPathOpen(t.io, try a.print("sessions/{s}/sid-red", .{&proj_a}), .{ .open_options = .{ .iterate = true } });
    defer sdir.close(t.io);
    var mt_node: u64 = 0;
    {
        var s = try S.create(t.allocator, t.io, sdir, .{}, sessionInit(&.{"OPENAI_API_KEY"}), .agent);
        defer s.close();
        const blob_hash = try s.putBlob("CANARY_BLOB_SECRET_DO_NOT_READ");
        const g = try s.begin(a, .human);
        const c = try s.commit(g, &.{
            .{ .user_message = .{ .text = "check" } },
            .{ .model_turn = .{ .model = "openai/gpt-5.4", .assistant_text = "ok", .opaque_blobs = &.{blob_hash} } },
        }, 100);
        mt_node = @backingInt(c.head);
    }
    // Recover session with an extra private_env name so meta.private_env records it.
    {
        var s = try S.recover(t.allocator, t.io, sdir, .{ .private_env = &.{"SESSION_PRIV_TOKEN"} }, m.BlobHash.of("base"), .{});
        s.close();
    }
    // Place canary credentials file under data_root and make blobs unreadable to prove export never opens either.
    try writeSegmentFile(tmp.dir, "credentials", "CANARY_CREDENTIAL_FILE_SECRET");
    try sdir.setFilePermissions(t.io, "blobs", .fromMode(0o000), .{});
    defer sdir.setFilePermissions(t.io, "blobs", .fromMode(0o700), .{}) catch {};

    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-red-1",
        .ts_ms = 500,
        .rating = .down,
        .note = "failed with OPENAI_API_KEY=inline_secret_1 SESSION_PRIV_TOKEN=\"quoted secret\" raw=sk-live-secret-999 worker=wk-secret-888 hdr=hdr-secret-777",
        .target = .{ .type = .model_turn, .project_key = &proj_a, .session_id = "sid-red", .node_id = mt_node },
        .observed = .{ .head = mt_node, .branch = "feat/SESSION_PRIV_TOKEN" },
        .binding = .bound,
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-red-1",
        .fb_id = "fb-red-1",
        .ts_ms = 600,
        .status = .triaged,
        .ref = "hdr-secret-777",
        .note = "saw env_val_from_map and env_worker_val and hdr_env_val",
    });
    // Also verify an unbound record referencing the session still gets session private_env redaction.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-red-unbound",
        .ts_ms = 650,
        .rating = .note,
        .note = "unbound saw SESSION_PRIV_TOKEN=unbound_inline_secret",
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-red", .run_id = "r1", .turn_seq = 1 },
        .binding = .unbound,
    });

    var env: std.process.Environ.Map = .init(a);
    try env.put("SESSION_PRIV_TOKEN", "env_val_from_map");
    try env.put("HANU_WORKER_KEY", "env_worker_val");
    try env.put("HANU_EXTRA_HEADERS", "{\"X-Org\":\"hdr_env_val\"}");

    const res = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{
        .scope = .{ .stem = &proj_a },
        .secrets = .{
            .extra_header_values = &.{ "hdr-secret-777", "sk-live-secret-999", "wk-secret-888" },
            .env = &env,
        },
    });
    try t.expect(!res.truncated);
    try t.expectEqual(@as(usize, 1), res.included_segments);
    try t.expectEqual(@as(usize, 3), res.included_records);
    try t.expectEqual(@as(?i64, 500), res.coverage_start_ms);
    try t.expectEqual(@as(?i64, 650), res.coverage_end_ms);

    // Every single secret key and value is redacted from both JSONL and Markdown.
    var md: Io.Writer.Allocating = .init(a);
    try fb.renderExportMarkdown(&md.writer, res);
    for ([_][]const u8{ res.jsonl, md.written() }) |out| {
        for ([_][]const u8{
            "OPENAI_API_KEY",
            "inline_secret_1",
            "SESSION_PRIV_TOKEN",
            "quoted secret",
            "unbound_inline_secret",
            "sk-live-secret-999",
            "wk-secret-888",
            "hdr-secret-777",
            "env_val_from_map",
            "env_worker_val",
            "hdr_env_val",
            "CANARY_BLOB_SECRET_DO_NOT_READ",
            "CANARY_CREDENTIAL_FILE_SECRET",
        }) |leak| {
            try t.expect(mem.find(u8, out, leak) == null);
        }
        try t.expect(mem.find(u8, out, fb.redaction_marker) != null);
    }

    // Exported JSONL lines remain valid JSON.
    var lines = mem.tokenizeScalar(u8, res.jsonl, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        line_count += 1;
    }
    try t.expectEqual(@as(usize, 3), line_count);
}

test "feedback: export enforces 200-segment cap and 1 MiB byte cap with whole-segment truncation metadata" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Shared body budget reserves 512 B for export_meta across segments and drift bytes.
    var budget: fb.ExportBudget = .{};
    const limit = uf.max_export_bytes - 512;
    try t.expect(!budget.takeSegment(limit + 1) and budget.takeSegment(limit - 1));
    try t.expect(!budget.takeBytes(2) and budget.takeBytes(1) and !budget.takeSegment(1));
    try t.expectEqual(limit, budget.bytes);
    try t.expectEqual(@as(usize, 1), budget.segments);

    // Part 1: 205 segments (204 rotated + 1 active) -> newest 200 included, oldest 5 omitted.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDir(t.io, "feedback", .fromMode(0o700));
        const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
        defer fb_dir.close(t.io);

        for (1..206) |i| {
            const line = try uf.Envelope.encode(a, .{ .feedback = .{
                .id = try a.print("fb-seg-{d:0>3}", .{i}),
                .ts_ms = @intCast(i * 1000),
                .rating = .up,
                .target = .{ .type = .host },
            } });
            try writeSegmentFile(fb_dir, try segmentName(a, &proj_a, i, 205), try a.print("{s}\n", .{line}));
        }

        const res = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } });
        try t.expect(res.truncated);
        try t.expectEqual(@as(usize, uf.max_export_segments), res.included_segments);
        try t.expectEqual(@as(usize, 200), res.included_records);
        try t.expectEqual(@as(usize, 5), res.omitted_segments);
        try t.expectEqual(@as(usize, 5), res.omitted_records);
        try t.expectEqual(@as(?i64, 6000), res.coverage_start_ms);
        try t.expectEqual(@as(?i64, 205000), res.coverage_end_ms);
        try t.expectEqualStrings("fb-seg-006", res.records[0].payload.id());
        try t.expectEqualStrings("fb-seg-205", res.records[res.records.len - 1].payload.id());
    }

    // Part 2: 5 segments of ~300 KiB each (~1.5 MiB total) -> whole-segment truncation under 1 MiB.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDir(t.io, "feedback", .fromMode(0o700));
        const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
        defer fb_dir.close(t.io);

        const big_note: [1000]u8 = @splat('z');
        const per_seg: usize = 250; // ~312 KiB/segment -> 3 fit (~936 KiB), 4th exceeds 1 MiB.
        for (1..6) |seg_idx| {
            var content: std.ArrayList(u8) = .empty;
            for (0..per_seg) |j| {
                const line = try uf.Envelope.encode(a, .{ .feedback = .{
                    .id = try a.print("fb-b{d}-{d:0>3}", .{ seg_idx, j }),
                    .ts_ms = @intCast(seg_idx * 10_000 + j),
                    .rating = .note,
                    .note = &big_note,
                    .target = .{ .type = .host },
                } });
                try content.appendSlice(a, line);
                try content.append(a, '\n');
            }
            try writeSegmentFile(fb_dir, try segmentName(a, &proj_b, seg_idx, 5), content.items);
        }

        const res = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_b } });
        try t.expect(res.truncated and res.jsonl.len + 512 <= uf.max_export_bytes);
        try t.expectEqual(@as(usize, 3), res.included_segments);
        try t.expectEqual(@as(usize, 3 * per_seg), res.included_records);
        try t.expectEqual(@as(usize, 2), res.omitted_segments);
        try t.expectEqual(@as(usize, 2 * per_seg), res.omitted_records);
        try t.expectEqual(@as(?i64, 30_000), res.coverage_start_ms);
        try t.expectEqual(@as(?i64, 50_000 + per_seg - 1), res.coverage_end_ms);
        try t.expectEqualStrings("fb-b3-000", res.records[0].payload.id());
        try t.expectEqualStrings("fb-b5-249", res.records[res.records.len - 1].payload.id());
    }
}
