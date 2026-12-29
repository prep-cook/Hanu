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

test "feedback: 0700/0600 permissions and hanu_ownership reject symlinks, hardlinks, FIFOs and loose modes" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Invalid stems and route keys are refused before touching disk.
    for ([_][]const u8{ "", ".", "..", "../escape", "short", "_global/x", "ABCD" ++ "000000000000000000000000000000000000000000000000000000000000" }) |bad_stem| {
        try t.expectError(error.InvalidStem, fb.appendFeedback(t.allocator, t.io, tmp.dir, bad_stem, .{
            .id = "fb-bad-stem",
            .ts_ms = 1,
            .rating = .up,
            .target = .{ .type = .host },
        }));
        try t.expectError(error.InvalidStem, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = bad_stem } }));
        try t.expectError(error.InvalidStem, fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = bad_stem } }));
    }
    try t.expectError(error.InvalidRouteKey, fb.readRoute(a, t.io, tmp.dir, "../etc"));

    // Normal creation sets 0700 on dirs and 0600 (nlink=1) on log and lock files.
    const r = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-perm-1",
        .ts_ms = 100,
        .rating = .up,
        .target = .{ .type = .host },
    });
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
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-perm-2",
        .ts_ms = 200,
        .rating = .down,
        .target = .{ .type = .host },
    }));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } }));
    try tmp.dir.setFilePermissions(t.io, active_name, .fromMode(0o600), .{});

    // Hardlink (nlink == 2) on active log rejected by writer and reader.
    const hard_copy = try a.print("feedback/{s}.hardcopy", .{&proj_a});
    try tmp.dir.hardLink(active_name, tmp.dir, hard_copy, t.io, .{});
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-perm-hard",
        .ts_ms = 201,
        .rating = .down,
        .target = .{ .type = .host },
    }));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a } }));
    try tmp.dir.deleteFile(t.io, hard_copy);

    // Loose permissions on lock file (0640) rejected.
    try tmp.dir.setFilePermissions(t.io, lock_name, .fromMode(0o640), .{});
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-perm-lock",
        .ts_ms = 202,
        .rating = .down,
        .target = .{ .type = .host },
    }));
    try tmp.dir.setFilePermissions(t.io, lock_name, .fromMode(0o600), .{});

    // Symlink active log (both live target and dangling) rejected.
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    try writeSegmentFile(fb_dir, "decoy", "");
    try fb_dir.symLink(t.io, "decoy", "_global.jsonl", .{});
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-sym",
        .ts_ms = 203,
        .rating = .up,
        .target = .{ .type = .host },
    }));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } }));
    try fb_dir.deleteFile(t.io, "_global.jsonl");
    try fb_dir.symLink(t.io, "does-not-exist", "_global.jsonl", .{});
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-dangling",
        .ts_ms = 204,
        .rating = .up,
        .target = .{ .type = .host },
    }));
    try fb_dir.deleteFile(t.io, "_global.jsonl");

    // FIFO at active log never hangs and is rejected with UnsafeFile.
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", "_global.jsonl" }, .cwd = .{ .dir = fb_dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    try fb_dir.setFilePermissions(t.io, "_global.jsonl", .fromMode(0o600), .{});
    try t.expectError(error.UnsafeFile, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-fifo",
        .ts_ms = 205,
        .rating = .up,
        .target = .{ .type = .host },
    }));
    try t.expectError(error.UnsafeFile, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } }));
    try fb_dir.deleteFile(t.io, "_global.jsonl");

    // Loose permissions on feedback/ directory (0750) rejected.
    try tmp.dir.setFilePermissions(t.io, "feedback", .fromMode(0o750), .{});
    try t.expectError(error.UnsafeDirectory, fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .all }));
    try t.expectError(error.UnsafeDirectory, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-dirmode",
        .ts_ms = 206,
        .rating = .up,
        .target = .{ .type = .host },
    }));
    try tmp.dir.setFilePermissions(t.io, "feedback", .fromMode(0o700), .{});

    // Symlink feedback/ directory rejected.
    var tmp2 = t.tmpDir(.{ .iterate = true });
    defer tmp2.cleanup();
    try tmp2.dir.createDir(t.io, "real_fb", .fromMode(0o700));
    try tmp2.dir.symLink(t.io, "real_fb", "feedback", .{ .is_directory = true });
    try t.expectError(error.UnsafeDirectory, fb.appendFeedback(t.allocator, t.io, tmp2.dir, fb.global_stem, .{
        .id = "fb-symdir",
        .ts_ms = 207,
        .rating = .up,
        .target = .{ .type = .host },
    }));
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
    try t.expect(first.saved and !first.deduplicated);
    try t.expectEqual(@as(?uf.BindState, .pending), first.binding);
    try t.expectEqual(@as(i64, 1234), first.ts_ms);

    // Retry with different ts_ms, observed and binding -> original receipt, no extra line.
    const size_before = (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size;
    var retry = base;
    retry.ts_ms = 9999;
    retry.observed = .{ .head = 9, .branch = "other" };
    retry.binding = .bound;
    const dup = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, retry);
    try t.expect(dup.saved and dup.deduplicated);
    try t.expectEqual(@as(?uf.BindState, .pending), dup.binding);
    try t.expectEqual(@as(i64, 1234), dup.ts_ms);
    try t.expectEqual(size_before, (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size);

    // Same ID with different payload -> ConflictingSubmissionId.
    var conflict = base;
    conflict.rating = .up;
    try t.expectError(error.ConflictingSubmissionId, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, conflict));
    try t.expectEqual(size_before, (try tmp.dir.statFile(t.io, "feedback/_global.jsonl", .{})).size);

    // Cross-type ID collision (bind reusing feedback ID) -> ConflictingSubmissionId.
    try t.expectError(error.ConflictingSubmissionId, fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-dedup-1",
        .fb_id = "fb-other",
        .ts_ms = 2000,
        .status = .unbound,
    }));

    // Bind & resolution idempotent retry and conflict.
    const b: uf.BindRecord = .{
        .id = "bind-1",
        .fb_id = "fb-dedup-1",
        .ts_ms = 1500,
        .status = .unbound,
        .reason = "cancelled",
    };
    const b_rec = try fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, b);
    try t.expect(b_rec.saved and !b_rec.deduplicated);
    var b_retry = b;
    b_retry.ts_ms = 1600;
    const b_dup = try fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, b_retry);
    try t.expect(b_dup.saved and b_dup.deduplicated);
    try t.expectEqual(@as(i64, 1500), b_dup.ts_ms);
    var b_conflict = b;
    b_conflict.reason = "different";
    try t.expectError(error.ConflictingSubmissionId, fb.appendBind(t.allocator, t.io, tmp.dir, fb.global_stem, b_conflict));

    const r: uf.ResolutionRecord = .{
        .id = "res-1",
        .fb_id = "fb-dedup-1",
        .ts_ms = 1700,
        .status = .triaged,
        .note = "investigating",
    };
    const r_rec = try fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, r);
    try t.expect(r_rec.saved and !r_rec.deduplicated);
    var r_retry = r;
    r_retry.ts_ms = 1800;
    const r_dup = try fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, r_retry);
    try t.expect(r_dup.saved and r_dup.deduplicated);
    try t.expectEqual(@as(i64, 1700), r_dup.ts_ms);
    var r_conflict = r;
    r_conflict.status = .wontfix;
    try t.expectError(error.ConflictingSubmissionId, fb.appendResolution(t.allocator, t.io, tmp.dir, fb.global_stem, r_conflict));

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

    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-good-1",
        .ts_ms = 100,
        .rating = .up,
        .target = .{ .type = .host },
    });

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
    const r2 = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-good-2",
        .ts_ms = 200,
        .rating = .down,
        .target = .{ .type = .host },
    });
    try t.expect(r2.saved and !r2.deduplicated);
    const raw_after = try tmp.dir.readFileAlloc(t.io, "feedback/_global.jsonl", a, .unlimited);
    try t.expect(mem.find(u8, raw_after, "partial") == null);
    const q2 = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = fb.global_stem } });
    try t.expectEqual(@as(usize, 0), q2.skipped_corrupt);
    try t.expectEqual(@as(usize, 2), q2.entries.len);

    // Append a newline-terminated corrupt line (bad checksum) + another valid line after it.
    const fb3_line = try uf.Envelope.encode(a, .{ .feedback = .{
        .id = "fb-good-3",
        .ts_ms = 300,
        .rating = .note,
        .target = .{ .type = .host },
    } });
    const bad_line = try mem.replaceOwned(u8, a, fb3_line, "fb-good-3", "fb-tamper");
    const corrupt_data = try a.print("{s}{s}\n{s}\n", .{ raw_after, bad_line, fb3_line });
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    try writeSegmentFile(fb_dir, "_global.jsonl", corrupt_data);

    // Writers refuse interior corruption and leave file unchanged.
    try t.expectError(error.CorruptFeedbackLog, fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-after-corrupt",
        .ts_ms = 400,
        .rating = .up,
        .target = .{ .type = .host },
    }));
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
    try t.expect(dup.deduplicated);
    try t.expectEqual(300, dup.ts_ms);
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

    // Seed an active segment just under 16 MiB using valid ~1 KiB records so one real
    // `appendFeedback` crosses `uf.max_segment_bytes` without any test hook.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-16m-first",
        .ts_ms = 100,
        .rating = .down,
        .target = .{ .type = .host },
    });
    const lock_path = try a.print("feedback/{s}.lock", .{&proj_a});
    const lock_inode_before = (try tmp.dir.statFile(t.io, lock_path, .{ .follow_symlinks = false })).inode;

    const note_1k: [1024]u8 = @splat('x');
    const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
    defer fb_dir.close(t.io);
    const active_name = try a.print("{s}.jsonl", .{&proj_a});
    const active = try fb_dir.openFile(t.io, active_name, .{ .mode = .read_write });
    var offset = try active.length(t.io);

    // Precompute a valid 1 KiB template line (~1.25 KiB) and write distinct valid lines up to ~16 MiB.
    var chunk: std.ArrayList(u8) = .empty;
    var seq: usize = 0;
    while (offset + chunk.items.len + 2048 < uf.max_segment_bytes) : (seq += 1) {
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "fb-fill-{d:0>6}", .{seq});
        const line = try uf.Envelope.encode(a, .{ .feedback = .{
            .id = id,
            .ts_ms = @intCast(200 + seq),
            .rating = .note,
            .note = &note_1k,
            .target = .{ .type = .host },
        } });
        try chunk.appendSlice(a, line);
        try chunk.append(a, '\n');
        if (chunk.items.len >= 512 * 1024) {
            try active.writePositionalAll(t.io, chunk.items, offset);
            offset += chunk.items.len;
            chunk.clearRetainingCapacity();
        }
    }
    if (chunk.items.len != 0) {
        try active.writePositionalAll(t.io, chunk.items, offset);
        offset += chunk.items.len;
        chunk.clearRetainingCapacity();
    }
    // Fill remaining gap so `offset` is within 1.1 KiB of 16 MiB.
    while (offset + 1200 <= uf.max_segment_bytes) : (seq += 1) {
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "fb-fill-{d:0>6}", .{seq});
        const line = try uf.Envelope.encode(a, .{ .feedback = .{
            .id = id,
            .ts_ms = @intCast(200 + seq),
            .rating = .note,
            .note = &note_1k,
            .target = .{ .type = .host },
        } });
        try active.writePositionalAll(t.io, line, offset);
        try active.writePositionalAll(t.io, "\n", offset + line.len);
        offset += line.len + 1;
    }
    try active.sync(t.io);
    active.close(t.io);
    try t.expect(offset <= uf.max_segment_bytes and offset + 1200 > uf.max_segment_bytes);

    // Both the active scan and the rotated retry must fit well below one segment.
    var scratch: std.heap.FixedBufferAllocator = .init(try a.alloc(u8, 1024 * 1024));
    // One more 1 KiB feedback record pushes past 16 MiB and triggers real rotation.
    const r_rot = try fb.appendFeedback(scratch.allocator(), t.io, tmp.dir, &proj_a, .{
        .id = "fb-16m-trigger",
        .ts_ms = 99999,
        .rating = .up,
        .note = &note_1k,
        .target = .{ .type = .host },
    });
    try t.expect(r_rot.saved and !r_rot.deduplicated);

    const rotated_path = try a.print("feedback/{s}.000001.jsonl", .{&proj_a});
    const rot_stat = try tmp.dir.statFile(t.io, rotated_path, .{ .follow_symlinks = false });
    try t.expectEqual(offset, rot_stat.size);
    try t.expectEqual(@as(u32, 0o600), rot_stat.permissions.toMode() & 0o7777);

    const active_stat = try tmp.dir.statFile(t.io, try a.print("feedback/{s}.jsonl", .{&proj_a}), .{ .follow_symlinks = false });
    try t.expect(active_stat.size > 0 and active_stat.size < 2048);
    try t.expectEqual(@as(u32, 0o600), active_stat.permissions.toMode() & 0o7777);

    // Dedicated lock file was NEVER rotated or replaced.
    try t.expectEqual(lock_inode_before, (try tmp.dir.statFile(t.io, lock_path, .{ .follow_symlinks = false })).inode);

    // Dedup & conflict still catch `fb-16m-first` inside `.000001.jsonl`, and resolution folds across segments.
    scratch.reset();
    const dup = try fb.appendFeedback(scratch.allocator(), t.io, tmp.dir, &proj_a, .{
        .id = "fb-16m-first",
        .ts_ms = 55555,
        .rating = .down,
        .target = .{ .type = .host },
    });
    try t.expect(dup.saved and dup.deduplicated);
    try t.expectEqual(@as(i64, 100), dup.ts_ms);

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

    // Persist two routes for provenance lookup.
    const route1_id: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.example.test/v1",
        .api = "responses",
        .profile = null,
        .wire_model = "gpt-5.4",
    };
    const rk1 = try route1_id.key(a);
    const desc1 = route1_id.descriptor(&rk1);
    try fb.ensureRoute(t.allocator, t.io, tmp.dir, desc1);

    const route2_id: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.z.ai/api/paas/v4",
        .api = "chat_completions",
        .profile = "glm",
        .wire_model = "glm-4.7",
    };
    const rk2 = try route2_id.key(a);
    try fb.ensureRoute(t.allocator, t.io, tmp.dir, route2_id.descriptor(&rk2));

    const prompt_hash = m.BlobHash.of("effective-prompt-v1").hex();
    const profile = m.BlobHash.of("profile-v1").hex();

    // Create a real session with provenance on model_turns, a tool_call, and a mixed-model episode.
    const sdir = try tmp.dir.createDirPathOpen(t.io, try a.print("sessions/{s}/sid-1", .{&proj_a}), .{ .open_options = .{ .iterate = true } });
    defer sdir.close(t.io);
    var mt1_node: u64 = 0;
    var tool_node: u64 = 0;
    var ep1_start: u64 = 0;
    var ep1_end: u64 = 0;
    var ep_mixed_end: u64 = 0;
    var alt_node: u64 = 0;
    {
        var s = try S.create(t.allocator, t.io, sdir, .{}, sessionInit(&.{"ACME_SECRET"}), .agent);
        defer s.close();

        // Turn 1: user prompt (1) -> model_turn (2) with tool call -> tool_exec (3)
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
        ep1_start = 1;
        mt1_node = 2;
        tool_node = 3;
        ep1_end = @backingInt(c1.head);
        try t.expectEqual(@as(u64, 3), ep1_end);

        // Turn 2 on same branch with a DIFFERENT model/route -> makes episode [1..5] mixed_models.
        const g2 = try s.begin(a, .human);
        const c2 = try s.commit(g2, &.{
            .{ .user_message = .{ .text = "keep going", .source = .steer } },
            .{ .model_turn = .{
                .model = "zai/glm-4.7",
                .provider = "zai",
                .effort = .medium,
                .assistant_text = "done",
                .route_key = &rk2,
                .effective_prompt_hash = &prompt_hash,
                .run_purpose = .eval,
            } },
        }, 2000);
        ep_mixed_end = @backingInt(c2.head);

        // Diverged branch from root so we can test cross-branch episode rejection.
        _ = try s.selectHead("alt", .root, null);
        const g3 = try s.begin(a, .human);
        const c3 = try s.commit(g3, &.{
            .{ .user_message = .{ .text = "other branch" } },
            .{ .model_turn = .{ .model = "openai/gpt-5.4", .assistant_text = "branch answer" } },
        }, 3000);
        alt_node = @backingInt(c3.head);
    }

    // 1. Pending episode -> bound to [1..3] -> triaged -> promoted.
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
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = ep1_start, .end_node = ep1_end },
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-ep-1",
        .fb_id = "fb-ep",
        .ts_ms = 1200,
        .status = .triaged,
    });
    _ = try fb.appendResolution(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "res-ep-2",
        .fb_id = "fb-ep",
        .ts_ms = 1300,
        .status = .promoted,
        .proposal_id = "prop-1",
    });

    // 2. Model turn target (exact provenance).
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-mt",
        .ts_ms = 1400,
        .rating = .up,
        .target = .{ .type = .model_turn, .project_key = &proj_a, .session_id = "sid-1", .node_id = mt1_node },
        .binding = .bound,
    });

    // 3. Tool call target with matching call_id -> inherits parent model_turn provenance.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-tool-ok",
        .ts_ms = 1500,
        .rating = .down,
        .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sid-1", .node_id = tool_node, .call_id = "call-7" },
        .binding = .bound,
    });

    // 4. Tool call target with MISMATCHED call_id -> missing_evidence.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-tool-bad",
        .ts_ms = 1600,
        .rating = .down,
        .target = .{ .type = .tool_call, .project_key = &proj_a, .session_id = "sid-1", .node_id = tool_node, .call_id = "wrong-call" },
        .binding = .bound,
    });

    // 5. Model turn target pointing at a tool_exec node -> missing_evidence.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-mt-wrong-kind",
        .ts_ms = 1650,
        .rating = .down,
        .target = .{ .type = .model_turn, .project_key = &proj_a, .session_id = "sid-1", .node_id = tool_node },
        .binding = .bound,
    });

    // 6. Mixed-model episode [1..5] -> sets mixed_models = true and does not attribute to last model.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-mixed",
        .ts_ms = 1700,
        .rating = .note,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = ep1_start, .end_node = ep_mixed_end },
        .binding = .bound,
    });

    // 7. Cross-branch disconnected episode [ep1_start..alt_node] -> missing_evidence.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-disconnected",
        .ts_ms = 1750,
        .rating = .note,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .start_node = ep1_start, .end_node = alt_node },
        .binding = .bound,
    });

    // 8. Pending -> unbound after cancel -> stays .unbound (never missing_evidence).
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "fb-unbound",
        .ts_ms = 1800,
        .rating = .note,
        .target = .{ .type = .episode, .project_key = &proj_a, .session_id = "sid-1", .run_id = "run-2", .turn_seq = 2 },
        .binding = .pending,
    });
    _ = try fb.appendBind(t.allocator, t.io, tmp.dir, &proj_a, .{
        .id = "bind-unbound",
        .fb_id = "fb-unbound",
        .ts_ms = 1810,
        .status = .unbound,
        .reason = "cancelled before publication",
    });

    // 9. Global host feedback -> stays .bound without session.
    _ = try fb.appendFeedback(t.allocator, t.io, tmp.dir, fb.global_stem, .{
        .id = "fb-host",
        .ts_ms = 1900,
        .rating = .up,
        .kind = .hanu_bug,
        .note = "global note",
        .target = .{ .type = .host },
        .binding = .bound,
    });

    // Verify show() provenance for episode, model_turn, tool_call, mixed, missing_evidence, unbound, host.
    const show_ep = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-ep")).?;
    try t.expectEqual(uf.BindState.bound, show_ep.entry.binding);
    try t.expectEqual(@as(?uf.ResolutionStatus, .promoted), show_ep.entry.folded.status());
    try t.expect(!show_ep.entry.folded.isOpen());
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
    try t.expectEqual(uf.BindState.bound, show_mt.entry.binding);
    try t.expectEqualStrings("fp_abc123", show_mt.entry.provenance.system_fingerprint.?);

    const show_tool_ok = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-tool-ok")).?;
    try t.expectEqual(uf.BindState.bound, show_tool_ok.entry.binding);
    try t.expectEqualStrings("openai/gpt-5.4", show_tool_ok.entry.provenance.model.?);
    try t.expectEqualStrings(&rk1, show_tool_ok.entry.provenance.route_key.?);

    try t.expectEqual(uf.BindState.missing_evidence, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-tool-bad")).?.entry.binding);
    try t.expectEqual(uf.BindState.missing_evidence, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mt-wrong-kind")).?.entry.binding);
    try t.expectEqual(uf.BindState.missing_evidence, (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-disconnected")).?.entry.binding);

    const show_mixed = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mixed")).?;
    try t.expectEqual(uf.BindState.bound, show_mixed.entry.binding);
    try t.expect(show_mixed.entry.provenance.mixed_models);
    try t.expect(show_mixed.entry.provenance.profile_hash == null);
    try t.expect(show_mixed.entry.provenance.model == null and show_mixed.entry.provenance.route_key == null);
    try t.expectEqual(@as(?m.RunPurpose, .eval), show_mixed.entry.provenance.run_purpose);
    try t.expectEqualStrings(&prompt_hash, show_mixed.entry.provenance.effective_prompt_hash.?);

    const show_unbound = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-unbound")).?;
    try t.expectEqual(uf.BindState.unbound, show_unbound.entry.binding);

    // Search order: project_key -> _global -> all other projects.
    const show_host = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-host")).?;
    try t.expectEqualStrings(fb.global_stem, show_host.stem);
    try t.expectEqual(uf.BindState.bound, show_host.entry.binding);
    const cross_proj = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-mt")).?;
    try t.expectEqualStrings(&proj_a, cross_proj.stem);
    try t.expectEqualStrings(&proj_a, (try fb.findStem(t.allocator, a, t.io, tmp.dir, &proj_b, "fb-mt")).?);

    // open_only and since_ms filters.
    const open_only = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_a }, .open_only = true });
    for (open_only.entries) |e| try t.expect(!mem.eql(u8, e.folded.feedback.id, "fb-ep"));
    const since = try fb.query(t.allocator, a, t.io, tmp.dir, .{ .scope = .all, .since_ms = 1800 });
    try t.expectEqual(@as(usize, 2), since.entries.len);
    try t.expectEqualStrings("fb-host", since.entries[0].folded.feedback.id);
    try t.expectEqualStrings("fb-unbound", since.entries[1].folded.feedback.id);

    // Verified journal lines remain salvageable, but unreadable publication
    // metadata cannot prove that any of these nodes were published.
    try fs.atomic(t.io, sdir, "meta.json", "not-json");
    const salvage = try S.inventory.peek(a, t.io, sdir);
    try t.expect(salvage.meta == null and salvage.root() != null);
    const corrupt = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, "fb-mt")).?;
    try t.expectEqual(uf.BindState.missing_evidence, corrupt.entry.binding);
    try t.expect(corrupt.entry.provenance.isEmpty());

    // Delete the session directory -> previously bound targets now report missing_evidence!
    try tmp.dir.deleteTree(t.io, try a.print("sessions/{s}/sid-1", .{&proj_a}));
    for ([_][]const u8{ "fb-ep", "fb-mt", "fb-tool-ok", "fb-mixed" }) |id| {
        const after = (try fb.show(t.allocator, a, t.io, tmp.dir, &proj_a, id)).?;
        try t.expectEqual(uf.BindState.missing_evidence, after.entry.binding);
        try t.expect(after.entry.provenance.isEmpty());
    }
    // Unbound and host entries are unaffected by session deletion.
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
    const rk = try id.key(a);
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
            .secret_values = &.{ "sk-live-secret-999", "wk-secret-888" },
            .extra_header_values = &.{"hdr-secret-777"},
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

test "feedback: segments and drift share the body budget without consuming export_meta space" {
    var budget: fb.ExportBudget = .{};
    const limit = uf.max_export_bytes - 512;
    try t.expect(!budget.takeSegment(limit + 1));
    try t.expect(budget.takeSegment(limit - 1));
    try t.expect(!budget.takeBytes(2));
    try t.expect(budget.takeBytes(1));
    try t.expect(!budget.takeSegment(1));
    try t.expectEqual(limit, budget.bytes);
    try t.expectEqual(1, budget.segments);
}

test "feedback: export enforces 200-segment cap and 1 MiB byte cap with whole-segment truncation metadata" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Part 1: 205 segments (204 rotated + 1 active) -> newest 200 included, oldest 5 omitted.
    {
        var tmp = t.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDir(t.io, "feedback", .fromMode(0o700));
        const fb_dir = try tmp.dir.openDir(t.io, "feedback", .{ .iterate = true });
        defer fb_dir.close(t.io);

        for (1..206) |i| {
            const name = if (i <= 204)
                try a.print("{s}.{d:0>6}.jsonl", .{ &proj_a, i })
            else
                try a.print("{s}.jsonl", .{&proj_a});
            const line = try uf.Envelope.encode(a, .{ .feedback = .{
                .id = try a.print("fb-seg-{d:0>3}", .{i}),
                .ts_ms = @intCast(i * 1000),
                .rating = .up,
                .target = .{ .type = .host },
            } });
            try writeSegmentFile(fb_dir, name, try a.print("{s}\n", .{line}));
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
        const per_seg: usize = 250; // ~250 * 1.25 KiB ≈ 312 KiB exported per segment -> 3 fit (~936 KiB), 4th exceeds 1 MiB.
        for (1..6) |seg_idx| {
            const name = if (seg_idx <= 4)
                try a.print("{s}.{d:0>6}.jsonl", .{ &proj_b, seg_idx })
            else
                try a.print("{s}.jsonl", .{&proj_b});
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
            try writeSegmentFile(fb_dir, name, content.items);
        }

        const res = try fb.exportExplicit(t.allocator, a, t.io, tmp.dir, .{ .scope = .{ .stem = &proj_b } });
        try t.expect(res.truncated);
        try t.expect(res.jsonl.len + 512 <= uf.max_export_bytes);
        try t.expectEqual(@as(usize, 3), res.included_segments);
        try t.expectEqual(@as(usize, 3 * per_seg), res.included_records);
        try t.expectEqual(@as(usize, 2), res.omitted_segments);
        try t.expectEqual(@as(usize, 2 * per_seg), res.omitted_records);
        // Segments 3, 4, 5 included whole; segments 1 and 2 omitted whole.
        try t.expectEqual(@as(?i64, 30_000), res.coverage_start_ms);
        try t.expectEqual(@as(?i64, 50_000 + per_seg - 1), res.coverage_end_ms);
        try t.expectEqualStrings("fb-b3-000", res.records[0].payload.id());
        try t.expectEqualStrings("fb-b5-249", res.records[res.records.len - 1].payload.id());
    }
}
