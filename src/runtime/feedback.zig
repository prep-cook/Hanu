//! Runtime feedback targeting, live pending-bind tracking and bounded async FIFO writer.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const uf = m.user_feedback;
const Io = std.Io;
const A = std.mem.Allocator;

/// Maximum user feedback items queued in the async writer before rejecting with `FeedbackQueueFull`.
pub const queue_cap: usize = 32;
/// Ring buffer capacity: reserves room for matching follow-up `bind` records alongside `queue_cap` user items.
const ring_cap: usize = queue_cap * 2;
/// Maximum input string size accepted by the mailbox before returning `error.MessageTooLong`.
pub const max_mailbox_bytes: usize = 65536;

/// Non-urgent feedback command submitted by TUI or headless clients.
pub const FeedbackInput = struct {
    /// Optional caller-supplied submission ID (e.g. headless idempotency key).
    /// When `null`, the runtime generates a unique valid ID.
    id: ?[]const u8 = null,
    source: uf.Source = .human,
    rating: uf.Rating,
    kind: uf.Kind = .unknown,
    note: ?[]const u8 = null,
    acceptance: ?uf.Acceptance = null,
    /// Explicit target type. When `null`, inferred from `node_id` or resolved via live/idle rules.
    target_type: ?uf.TargetType = null,
    /// Explicit node target (for `.model_turn`, `.tool_call`, or node-inferred targets).
    node_id: ?u64 = null,
    /// Explicit episode start/end node bounds (e.g. from TUI `/fb` picker).
    start_node: ?u64 = null,
    end_node: ?u64 = null,
    /// Optional call ID verification for explicit `.tool_call` targets (or active call).
    call_id: ?[]const u8 = null,
};

/// Post-sync (or immediate refusal) acknowledgment emitted on `Report.feedback_ack`.
pub const FeedbackAck = struct {
    id: []const u8,
    saved: bool,
    binding: ?uf.BindState = null,
    deduplicated: bool = false,
    @"error": ?[]const u8 = null,

    pub fn jsonStringify(ack: FeedbackAck, j: *std.json.Stringify) !void {
        try j.beginObject();
        try j.objectField("id");
        try j.write(ack.id);
        try j.objectField("saved");
        try j.write(ack.saved);
        if (ack.binding) |b| {
            try j.objectField("binding");
            try j.write(b);
        }
        try j.objectField("deduplicated");
        try j.write(ack.deduplicated);
        if (ack.@"error") |err| {
            try j.objectField("error");
            try j.write(err);
        }
        try j.endObject();
    }
};

/// Result returned by `Runtime.flushFeedback(timeout_ms)`.
pub const FlushSummary = struct {
    unsaved: usize = 0,
    failed: usize = 0,
};

/// Candidate target returned by `Runtime.feedbackTargets` for the TUI `/fb` picker.
pub const FeedbackTargetChoice = struct {
    label: []const u8,
    live: bool = false,
    target_type: uf.TargetType,
    node_id: ?u64 = null,
    start_node: ?u64 = null,
    end_node: ?u64 = null,
    call_id: ?[]const u8 = null,
};

/// Per-foreground-turn live state owned by `Runtime` while `runWithImages` is active.
pub const ActiveTurn = struct {
    turn_seq: u64,
    origin: uf.TurnOrigin,
    start_head: m.NodeId,
    first_node: usize,
    last_published_head: ?m.NodeId = null,
    current_call_id: ?[]const u8 = null,
    current_call_cmd: ?[]const u8 = null,
    prompt_preview: ?[]const u8 = null,
    incomplete_reason: ?m.StopReason = null,
};

/// Pending live feedback waiting for commit or turn end to emit its follow-up `bind`.
pub const PendingBind = struct {
    fb_id: []u8,
    stem: []u8,
    project_key: []u8,
    data_root: []u8,
    turn_seq: u64,
    target_type: uf.TargetType,
    call_id: ?[]u8 = null,

    pub fn deinit(pb: PendingBind, a: A) void {
        a.free(pb.fb_id);
        a.free(pb.stem);
        a.free(pb.project_key);
        a.free(pb.data_root);
        if (pb.call_id) |c| a.free(c);
    }
};

const WriteJob = struct {
    arena: *std.heap.ArenaAllocator,
    data_root: []const u8,
    stem: []const u8,
    payload: uf.Payload,

    fn deinit(j: WriteJob, gpa: A) void {
        j.arena.deinit();
        gpa.destroy(j.arena);
    }
};

pub const Writer = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    ring: [ring_cap]WriteJob = undefined,
    head: usize = 0,
    count: usize = 0,
    user_queued: usize = 0,
    busy: bool = false,
    closing: bool = false,
    timed_out: bool = false,
    failed: usize = 0,
    failed_ids: std.StringHashMapUnmanaged(void) = .empty,
    worker: ?Io.Future(void) = null,
    test_pause: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},
    test_entered: if (builtin.is_test) ?*Io.Event else void = if (builtin.is_test) null else {},

    fn recordFailedLocked(w: *Writer, gpa: A, fb_id: []const u8) void {
        w.failed += 1;
        if (w.failed_ids.contains(fb_id)) return;
        const copy = gpa.dupe(u8, fb_id) catch return;
        w.failed_ids.put(gpa, copy, {}) catch gpa.free(copy);
    }

    fn clearFailedIds(w: *Writer, gpa: A) void {
        var it = w.failed_ids.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        w.failed_ids.deinit(gpa);
        w.failed_ids = .empty;
    }
};

fn isTaskStart(node: *const m.EventNode) bool {
    return node.kind == .user_message and
        node.kind.user_message.source == .prompt and
        node.kind.user_message.shell == null;
}

fn singleLine(a: A, raw: []const u8, max_bytes: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var prev_space = false;
    for (trimmed) |b| {
        const c: u8 = if (b == '\n' or b == '\r' or b == '\t') ' ' else b;
        if (c == ' ') {
            if (prev_space) continue;
            prev_space = true;
        } else {
            prev_space = false;
        }
        try out.append(a, c);
        if (out.items.len >= max_bytes + 4) break;
    }
    const end = m.utf8PrefixEnd(out.items, max_bytes);
    return a.dupe(u8, out.items[0..end]);
}

pub fn Feedback(comptime Runtime: type) type {
    return struct {
        fn genId(io: Io, prefix: []const u8, buf: []u8) []const u8 {
            var nonce: [8]u8 = undefined;
            io.random(&nonce);
            const hex = std.fmt.bytesToHex(nonce, .lower);
            return std.fmt.bufPrint(buf, "{s}-{s}", .{ prefix, &hex }) catch unreachable;
        }

        fn emitRefusal(r: *Runtime, id: []const u8, err_name: []const u8, count_failure: bool) !void {
            if (count_failure) {
                r.feedback_writer.mutex.lockUncancelable(r.io);
                r.feedback_writer.failed += 1;
                r.feedback_writer.mutex.unlock(r.io);
            }
            try r.report(.{ .feedback_ack = .{
                .id = id,
                .saved = false,
                .@"error" = err_name,
            } });
        }

        /// Look up a node by ID only if it belongs to a published batch in `r.session`.
        fn publishedNode(r: *const Runtime, nid: u64) ?*const m.EventNode {
            const id: m.NodeId = @fromBackingInt(nid);
            const node = r.session.tree().get(id) catch return null;
            const ends = r.session.ends.items;
            var lo: usize = 0;
            var hi: usize = ends.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (@backingInt(ends[mid]) < nid) lo = mid + 1 else hi = mid;
            }
            if (lo >= ends.len) return null;
            if (!r.session.meta.published(ends[lo])) return null;
            return node;
        }

        fn isAncestor(r: *const Runtime, ancestor_id: u64, descendant_id: u64) bool {
            if (ancestor_id > descendant_id) return false;
            var walk = r.session.tree().ancestors(@fromBackingInt(descendant_id));
            while (walk.next() catch return false) |node| {
                const cur = @backingInt(node.id);
                if (cur == ancestor_id) return true;
                if (cur < ancestor_id) return false;
            }
            return false;
        }

        fn latestPromptOnLineage(r: *const Runtime, head: m.NodeId) ?m.NodeId {
            var walk = r.session.tree().ancestors(head);
            while (walk.next() catch return null) |node| {
                if (isTaskStart(node)) return node.id;
            }
            return null;
        }

        fn episodeEndOnLineage(r: *const Runtime, start_id: u64) !u64 {
            var ar = std.heap.ArenaAllocator.init(r.gpa);
            defer ar.deinit();
            const lineage = r.session.tree().lineage(ar.allocator(), r.session.meta.head) catch return start_id;
            for (lineage, 0..) |node, i| {
                if (@backingInt(node.id) != start_id) continue;
                var end_id = start_id;
                for (lineage[i + 1 ..]) |later| {
                    if (isTaskStart(later)) break;
                    end_id = @backingInt(later.id);
                }
                return end_id;
            }
            return start_id;
        }

        fn batchNodesFor(r: *const Runtime, head: m.NodeId) ?[]const m.EventNode {
            const ends = r.session.ends.items;
            const target = @backingInt(head);
            var lo: usize = 0;
            var hi: usize = ends.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (@backingInt(ends[mid]) < target) lo = mid + 1 else hi = mid;
            }
            if (lo >= ends.len or ends[lo] != head) return null;
            const start = if (lo == 0) 0 else @backingInt(ends[lo - 1]) + 1;
            const nodes = r.session.tree().nodes;
            if (target >= nodes.len or start > target) return null;
            return nodes[start .. target + 1];
        }

        fn ensureWorkerLocked(r: *Runtime) !void {
            const w = &r.feedback_writer;
            if (w.worker != null) return;
            w.closing = false;
            w.timed_out = false;
            w.worker = try r.io.concurrent(writerLoop, .{r});
        }

        fn enqueueJob(r: *Runtime, job: WriteJob, is_user: bool) enum { ok, queue_full, spawn_failed } {
            const w = &r.feedback_writer;
            w.mutex.lockUncancelable(r.io);
            defer w.mutex.unlock(r.io);
            if (w.closing or w.timed_out) return .spawn_failed;
            if (is_user and w.user_queued >= queue_cap) return .queue_full;
            if (w.count >= ring_cap) return .queue_full;
            ensureWorkerLocked(r) catch return .spawn_failed;
            const slot = (w.head + w.count) % ring_cap;
            w.ring[slot] = job;
            w.count += 1;
            if (is_user) w.user_queued += 1;
            w.cond.signal(r.io);
            return .ok;
        }

        fn writerLoop(r: *Runtime) void {
            const w = &r.feedback_writer;
            while (true) {
                const picked = blk: {
                    w.mutex.lockUncancelable(r.io);
                    defer w.mutex.unlock(r.io);
                    if (w.timed_out) return;
                    while (w.count == 0) {
                        if (w.closing) return;
                        w.cond.wait(r.io, &w.mutex) catch return;
                        if (w.timed_out) return;
                    }
                    const next = w.ring[w.head];
                    w.head = (w.head + 1) % ring_cap;
                    w.count -= 1;
                    if (next.payload == .feedback) w.user_queued -= 1;
                    w.busy = true;
                    break :blk .{
                        .job = next,
                        .entered = if (builtin.is_test) w.test_entered else {},
                        .pause = if (builtin.is_test) w.test_pause else {},
                    };
                };
                defer {
                    picked.job.deinit(r.gpa);
                    w.mutex.lockUncancelable(r.io);
                    w.busy = false;
                    w.cond.broadcast(r.io);
                    w.mutex.unlock(r.io);
                }

                if (builtin.is_test) {
                    if (picked.entered) |ev| ev.set(r.io);
                    if (picked.pause) |gate| gate.wait(r.io) catch return;
                }

                processJob(r, picked.job);
            }
        }

        fn processJob(r: *Runtime, job: WriteJob) void {
            const w = &r.feedback_writer;
            switch (job.payload) {
                .feedback => |fb| {
                    var dir = Store.feedback.openDataRoot(r.io, job.data_root, true) catch |err| {
                        w.mutex.lockUncancelable(r.io);
                        w.recordFailedLocked(r.gpa, fb.id);
                        w.mutex.unlock(r.io);
                        r.report(.{ .feedback_ack = .{
                            .id = fb.id,
                            .saved = false,
                            .@"error" = @errorName(err),
                        } }) catch {};
                        return;
                    };
                    defer dir.close(r.io);
                    const receipt = Store.feedback.appendFeedback(r.gpa, r.io, dir, job.stem, fb) catch |err| {
                        w.mutex.lockUncancelable(r.io);
                        if (err == error.ConflictingSubmissionId) {
                            w.failed += 1;
                        } else {
                            w.recordFailedLocked(r.gpa, fb.id);
                        }
                        w.mutex.unlock(r.io);
                        r.report(.{ .feedback_ack = .{
                            .id = fb.id,
                            .saved = false,
                            .@"error" = @errorName(err),
                        } }) catch {};
                        return;
                    };
                    w.mutex.lockUncancelable(r.io);
                    if (w.failed_ids.fetchRemove(fb.id)) |kv| r.gpa.free(kv.key);
                    w.mutex.unlock(r.io);
                    r.report(.{ .feedback_ack = .{
                        .id = fb.id,
                        .saved = receipt.saved,
                        .binding = receipt.binding,
                        .deduplicated = receipt.deduplicated,
                    } }) catch {};
                },
                .bind => |b| {
                    const parent_failed = blk: {
                        w.mutex.lockUncancelable(r.io);
                        defer w.mutex.unlock(r.io);
                        break :blk w.failed_ids.contains(b.fb_id);
                    };
                    if (parent_failed) return;
                    var dir = Store.feedback.openDataRoot(r.io, job.data_root, true) catch |err| {
                        w.mutex.lockUncancelable(r.io);
                        w.failed += 1;
                        w.mutex.unlock(r.io);
                        std.log.warn("feedback bind open: {t}", .{err});
                        return;
                    };
                    defer dir.close(r.io);
                    _ = Store.feedback.appendBind(r.gpa, r.io, dir, job.stem, b) catch |err| {
                        w.mutex.lockUncancelable(r.io);
                        w.failed += 1;
                        w.mutex.unlock(r.io);
                        std.log.warn("feedback bind: {t}", .{err});
                        return;
                    };
                },
                .resolution => unreachable,
            }
        }

        /// Owner-only handler for `Command.feedback`. Never cancels or blocks the active turn.
        pub fn submit(r: *Runtime, input: FeedbackInput) !void {
            var gen_buf: [32]u8 = undefined;
            const fb_id = input.id orelse genId(r.io, "fb", &gen_buf);
            if (!uf.validId(fb_id)) return emitRefusal(r, fb_id, "InvalidFeedbackId", false);
            if (input.note) |note| uf.validateNote(note) catch |err| {
                return emitRefusal(r, fb_id, @errorName(err), false);
            };
            const data_root = r.opts.data_root orelse return emitRefusal(r, fb_id, "FeedbackUnavailable", true);

            const Resolved = struct {
                stem: []const u8,
                target: uf.Target,
                binding: uf.BindState,
                pending_turn_seq: ?u64 = null,
                pending_call_id: ?[]const u8 = null,
            };

            const resolved: Resolved = resolve: {
                const is_host = input.target_type == .host;
                if (is_host) {
                    if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                    if (input.node_id != null or input.start_node != null or input.end_node != null or input.call_id != null) {
                        return emitRefusal(r, fb_id, "InvalidTarget", false);
                    }
                    break :resolve .{
                        .stem = Store.feedback.global_stem,
                        .target = .{ .type = .host },
                        .binding = .bound,
                    };
                }

                const pkey = r.opts.project_key orelse return emitRefusal(r, fb_id, "FeedbackUnavailable", true);
                if (!Store.feedback.validProjectKey(pkey)) return emitRefusal(r, fb_id, "InvalidProjectKey", true);
                const sid = r.opts.session_id;

                if (input.target_type == .session) {
                    if (input.node_id != null or input.start_node != null or input.end_node != null or input.call_id != null) {
                        return emitRefusal(r, fb_id, "InvalidTarget", false);
                    }
                    break :resolve .{
                        .stem = pkey,
                        .target = .{ .type = .session, .project_key = pkey, .session_id = sid },
                        .binding = .bound,
                    };
                }

                const has_explicit_node = input.node_id != null or input.start_node != null or input.end_node != null;
                if (has_explicit_node) {
                    if (input.start_node != null or input.end_node != null) {
                        if (input.target_type != null and input.target_type != .episode) {
                            return emitRefusal(r, fb_id, "InvalidTarget", false);
                        }
                        if (input.node_id != null or input.call_id != null) {
                            return emitRefusal(r, fb_id, "InvalidTarget", false);
                        }
                        const s_id = input.start_node orelse return emitRefusal(r, fb_id, "InvalidTarget", false);
                        const e_id = input.end_node orelse return emitRefusal(r, fb_id, "InvalidTarget", false);
                        if (s_id > e_id) return emitRefusal(r, fb_id, "InvalidTarget", false);
                        if (publishedNode(r, s_id) == null or publishedNode(r, e_id) == null) {
                            return emitRefusal(r, fb_id, "TargetNotFound", false);
                        }
                        if (!isAncestor(r, s_id, e_id)) return emitRefusal(r, fb_id, "InvalidTarget", false);
                        break :resolve .{
                            .stem = pkey,
                            .target = .{
                                .type = .episode,
                                .project_key = pkey,
                                .session_id = sid,
                                .start_node = s_id,
                                .end_node = e_id,
                            },
                            .binding = .bound,
                        };
                    }

                    const nid = input.node_id.?;
                    const node = publishedNode(r, nid) orelse return emitRefusal(r, fb_id, "TargetNotFound", false);
                    if (input.target_type) |explicit_type| {
                        switch (explicit_type) {
                            .model_turn => {
                                if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                                if (input.call_id != null or node.kind != .model_turn) {
                                    return emitRefusal(r, fb_id, "InvalidTarget", false);
                                }
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .model_turn,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .node_id = nid,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .tool_call => {
                                if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                                const ran = node.kind.ran() orelse return emitRefusal(r, fb_id, "InvalidTarget", false);
                                if (input.call_id) |cid| {
                                    if (!std.mem.eql(u8, ran.call_id, cid)) {
                                        return emitRefusal(r, fb_id, "CallIdMismatch", false);
                                    }
                                }
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .tool_call,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .node_id = nid,
                                        .call_id = ran.call_id,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .episode => {
                                if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                                const end_id = try episodeEndOnLineage(r, nid);
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .episode,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .start_node = nid,
                                        .end_node = end_id,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .host, .session => unreachable,
                        }
                    } else {
                        // Infer target type from the published node kind.
                        switch (node.kind) {
                            .model_turn => {
                                if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                                if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .model_turn,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .node_id = nid,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .tool_exec => |tool| {
                                if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                                if (input.call_id) |cid| {
                                    if (!std.mem.eql(u8, tool.call_id, cid)) {
                                        return emitRefusal(r, fb_id, "CallIdMismatch", false);
                                    }
                                }
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .tool_call,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .node_id = nid,
                                        .call_id = tool.call_id,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .user_message => |msg| {
                                if (msg.shell) |tool| {
                                    if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                                    if (input.call_id) |cid| {
                                        if (!std.mem.eql(u8, tool.call_id, cid)) {
                                            return emitRefusal(r, fb_id, "CallIdMismatch", false);
                                        }
                                    }
                                    break :resolve .{
                                        .stem = pkey,
                                        .target = .{
                                            .type = .tool_call,
                                            .project_key = pkey,
                                            .session_id = sid,
                                            .node_id = nid,
                                            .call_id = tool.call_id,
                                        },
                                        .binding = .bound,
                                    };
                                }
                                if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                                const end_id = try episodeEndOnLineage(r, nid);
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .episode,
                                        .project_key = pkey,
                                        .session_id = sid,
                                        .start_node = nid,
                                        .end_node = end_id,
                                    },
                                    .binding = .bound,
                                };
                            },
                            .session_init => {
                                if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                                break :resolve .{
                                    .stem = pkey,
                                    .target = .{
                                        .type = .session,
                                        .project_key = pkey,
                                        .session_id = sid,
                                    },
                                    .binding = .bound,
                                };
                            },
                            else => return emitRefusal(r, fb_id, "InvalidTarget", false),
                        }
                    }
                }

                // No explicit node IDs: handle explicit live target types or implicit active/idle rules.
                if (r.active_turn) |at| {
                    if (input.target_type == .model_turn) {
                        return emitRefusal(r, fb_id, "InvalidTarget", false);
                    }
                    if (input.target_type == .tool_call) {
                        if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                        const live_cid = at.current_call_id orelse return emitRefusal(r, fb_id, "TargetNotFound", false);
                        if (input.call_id) |want| {
                            if (!std.mem.eql(u8, live_cid, want)) return emitRefusal(r, fb_id, "CallIdMismatch", false);
                        }
                        break :resolve .{
                            .stem = pkey,
                            .target = .{
                                .type = .tool_call,
                                .project_key = pkey,
                                .session_id = sid,
                                .call_id = live_cid,
                                .run_id = &r.run_id,
                                .turn_seq = at.turn_seq,
                            },
                            .binding = .pending,
                            .pending_turn_seq = at.turn_seq,
                            .pending_call_id = live_cid,
                        };
                    }
                    if (input.target_type == .episode) {
                        if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                        break :resolve .{
                            .stem = pkey,
                            .target = .{
                                .type = .episode,
                                .project_key = pkey,
                                .session_id = sid,
                                .run_id = &r.run_id,
                                .turn_seq = at.turn_seq,
                            },
                            .binding = .pending,
                            .pending_turn_seq = at.turn_seq,
                        };
                    }
                    // Implicit active rule: running Bash call -> `.tool_call`, otherwise -> `.episode`.
                    if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                    if (at.current_call_id) |live_cid| {
                        if (input.acceptance != null) return emitRefusal(r, fb_id, "AcceptanceRequiresTaskTarget", false);
                        break :resolve .{
                            .stem = pkey,
                            .target = .{
                                .type = .tool_call,
                                .project_key = pkey,
                                .session_id = sid,
                                .call_id = live_cid,
                                .run_id = &r.run_id,
                                .turn_seq = at.turn_seq,
                            },
                            .binding = .pending,
                            .pending_turn_seq = at.turn_seq,
                            .pending_call_id = live_cid,
                        };
                    }
                    break :resolve .{
                        .stem = pkey,
                        .target = .{
                            .type = .episode,
                            .project_key = pkey,
                            .session_id = sid,
                            .run_id = &r.run_id,
                            .turn_seq = at.turn_seq,
                        },
                        .binding = .pending,
                        .pending_turn_seq = at.turn_seq,
                    };
                }

                // Idle with no explicit node IDs.
                if (input.target_type == .model_turn or input.target_type == .tool_call) {
                    return emitRefusal(r, fb_id, "InvalidTarget", false);
                }
                if (input.call_id != null) return emitRefusal(r, fb_id, "InvalidTarget", false);
                if (latestPromptOnLineage(r, r.session.meta.head)) |start_node| {
                    break :resolve .{
                        .stem = pkey,
                        .target = .{
                            .type = .episode,
                            .project_key = pkey,
                            .session_id = sid,
                            .start_node = @backingInt(start_node),
                            .end_node = @backingInt(r.session.meta.head),
                        },
                        .binding = .bound,
                    };
                }
                if (input.target_type == .episode) {
                    return emitRefusal(r, fb_id, "TargetNotFound", false);
                }
                break :resolve .{
                    .stem = pkey,
                    .target = .{
                        .type = .session,
                        .project_key = pkey,
                        .session_id = sid,
                    },
                    .binding = .bound,
                };
            };

            const now_ms = Io.Clock.real.now(r.io).toMilliseconds();
            const job_arena = try r.gpa.create(std.heap.ArenaAllocator);
            job_arena.* = .init(r.gpa);
            var job_owned = true;
            defer if (job_owned) {
                job_arena.deinit();
                r.gpa.destroy(job_arena);
            };
            const ja = job_arena.allocator();

            const record: uf.FeedbackRecord = .{
                .id = try ja.dupe(u8, fb_id),
                .ts_ms = now_ms,
                .source = input.source,
                .rating = input.rating,
                .kind = input.kind,
                .note = if (input.note) |n| try ja.dupe(u8, n) else null,
                .acceptance = input.acceptance,
                .target = .{
                    .type = resolved.target.type,
                    .project_key = if (resolved.target.project_key) |s| try ja.dupe(u8, s) else null,
                    .session_id = if (resolved.target.session_id) |s| try ja.dupe(u8, s) else null,
                    .node_id = resolved.target.node_id,
                    .start_node = resolved.target.start_node,
                    .end_node = resolved.target.end_node,
                    .call_id = if (resolved.target.call_id) |s| try ja.dupe(u8, s) else null,
                    .run_id = if (resolved.target.run_id) |s| try ja.dupe(u8, s) else null,
                    .turn_seq = resolved.target.turn_seq,
                },
                .observed = .{
                    .head = @backingInt(r.session.meta.head),
                    .branch = try ja.dupe(u8, r.session.meta.branch),
                },
                .binding = resolved.binding,
            };

            // Validate encoded envelope size before enqueueing so oversized records fail synchronously.
            const check_line = uf.Envelope.encode(ja, .{ .feedback = record }) catch |err| {
                return emitRefusal(r, fb_id, @errorName(err), false);
            };
            ja.free(check_line);

            // Pre-allocate PendingBind before enqueueing so OOM never leaves an orphaned pending record.
            var pending_entry: ?PendingBind = null;
            defer if (pending_entry) |pb| pb.deinit(r.gpa);
            if (resolved.pending_turn_seq) |tseq| {
                const already_pending = for (r.pending_feedback.items) |existing| {
                    if (existing.turn_seq == tseq and std.mem.eql(u8, existing.fb_id, fb_id)) break true;
                } else false;
                if (!already_pending) {
                    try r.pending_feedback.ensureUnusedCapacity(r.gpa, 1);
                    const pb_fb_id = try r.gpa.dupe(u8, fb_id);
                    errdefer r.gpa.free(pb_fb_id);
                    const pb_stem = try r.gpa.dupe(u8, resolved.stem);
                    errdefer r.gpa.free(pb_stem);
                    const pb_pkey = try r.gpa.dupe(u8, resolved.target.project_key.?);
                    errdefer r.gpa.free(pb_pkey);
                    const pb_root = try r.gpa.dupe(u8, data_root);
                    errdefer r.gpa.free(pb_root);
                    const pb_cid = if (resolved.pending_call_id) |cid| try r.gpa.dupe(u8, cid) else null;
                    pending_entry = .{
                        .fb_id = pb_fb_id,
                        .stem = pb_stem,
                        .project_key = pb_pkey,
                        .data_root = pb_root,
                        .turn_seq = tseq,
                        .target_type = resolved.target.type,
                        .call_id = pb_cid,
                    };
                }
            }

            const job: WriteJob = .{
                .arena = job_arena,
                .data_root = try ja.dupe(u8, data_root),
                .stem = try ja.dupe(u8, resolved.stem),
                .payload = .{ .feedback = record },
            };

            switch (enqueueJob(r, job, true)) {
                .ok => {
                    job_owned = false;
                    if (pending_entry) |pb| {
                        r.pending_feedback.appendAssumeCapacity(pb);
                        pending_entry = null;
                    }
                },
                .queue_full => return emitRefusal(r, fb_id, "FeedbackQueueFull", true),
                .spawn_failed => return emitRefusal(r, fb_id, "FeedbackWriterUnavailable", true),
            }
        }

        fn buildBindJob(r: *Runtime, pb: PendingBind, status: uf.BindStatus, target: ?uf.Target, reason: ?[]const u8) !WriteJob {
            const job_arena = try r.gpa.create(std.heap.ArenaAllocator);
            errdefer r.gpa.destroy(job_arena);
            job_arena.* = .init(r.gpa);
            errdefer job_arena.deinit();
            const ja = job_arena.allocator();

            var id_buf: [32]u8 = undefined;
            const bind_id = genId(r.io, "bind", &id_buf);
            const dup_target: ?uf.Target = if (target) |tgt| .{
                .type = tgt.type,
                .project_key = if (tgt.project_key) |s| try ja.dupe(u8, s) else null,
                .session_id = if (tgt.session_id) |s| try ja.dupe(u8, s) else null,
                .node_id = tgt.node_id,
                .start_node = tgt.start_node,
                .end_node = tgt.end_node,
                .call_id = if (tgt.call_id) |s| try ja.dupe(u8, s) else null,
                .run_id = if (tgt.run_id) |s| try ja.dupe(u8, s) else null,
                .turn_seq = tgt.turn_seq,
            } else null;

            const rec: uf.BindRecord = .{
                .id = try ja.dupe(u8, bind_id),
                .fb_id = try ja.dupe(u8, pb.fb_id),
                .ts_ms = Io.Clock.real.now(r.io).toMilliseconds(),
                .status = status,
                .target = dup_target,
                .reason = if (reason) |why| try ja.dupe(u8, why) else null,
            };

            return .{
                .arena = job_arena,
                .data_root = try ja.dupe(u8, pb.data_root),
                .stem = try ja.dupe(u8, pb.stem),
                .payload = .{ .bind = rec },
            };
        }

        fn enqueueBind(r: *Runtime, pb: PendingBind, status: uf.BindStatus, target: ?uf.Target, reason: ?[]const u8) void {
            const job = buildBindJob(r, pb, status, target, reason) catch {
                r.feedback_writer.mutex.lockUncancelable(r.io);
                r.feedback_writer.failed += 1;
                r.feedback_writer.mutex.unlock(r.io);
                return;
            };
            switch (enqueueJob(r, job, false)) {
                .ok => {},
                .queue_full, .spawn_failed => {
                    job.deinit(r.gpa);
                    r.feedback_writer.mutex.lockUncancelable(r.io);
                    r.feedback_writer.failed += 1;
                    r.feedback_writer.mutex.unlock(r.io);
                },
            }
        }

        /// Match pending live feedback for `turn_seq` against committed batch nodes ending at `head`.
        pub fn onCommit(r: *Runtime, turn_seq: u64, head: m.NodeId) void {
            if (r.pending_feedback.items.len == 0) return;
            const batch_nodes = batchNodesFor(r, head) orelse return;
            var i: usize = 0;
            while (i < r.pending_feedback.items.len) {
                const pb = r.pending_feedback.items[i];
                if (pb.turn_seq != turn_seq) {
                    i += 1;
                    continue;
                }
                if (pb.target_type == .tool_call) {
                    const want_cid = pb.call_id orelse {
                        i += 1;
                        continue;
                    };
                    const matched: ?*const m.EventNode = for (batch_nodes) |*node| {
                        if (node.kind.ran()) |ran| {
                            if (std.mem.eql(u8, ran.call_id, want_cid)) break node;
                        }
                    } else null;
                    if (matched) |node| {
                        enqueueBind(r, pb, .bound, .{
                            .type = .tool_call,
                            .project_key = pb.project_key,
                            .session_id = r.opts.session_id,
                            .node_id = @backingInt(node.id),
                            .call_id = want_cid,
                            .run_id = &r.run_id,
                            .turn_seq = pb.turn_seq,
                        }, null);
                        _ = r.pending_feedback.orderedRemove(i);
                        pb.deinit(r.gpa);
                        continue;
                    }
                    i += 1;
                } else {
                    const start_id: u64 = if (latestPromptOnLineage(r, head)) |pid|
                        @backingInt(pid)
                    else
                        @backingInt(batch_nodes[0].id);
                    enqueueBind(r, pb, .bound, .{
                        .type = .episode,
                        .project_key = pb.project_key,
                        .session_id = r.opts.session_id,
                        .start_node = start_id,
                        .end_node = @backingInt(head),
                        .run_id = &r.run_id,
                        .turn_seq = pb.turn_seq,
                    }, null);
                    _ = r.pending_feedback.orderedRemove(i);
                    pb.deinit(r.gpa);
                }
            }
        }

        /// Resolve remaining pending feedback as `unbound` (never guessing `head`).
        /// When `turn_seq` is `null`, resolves all remaining pending entries.
        pub fn abandonPending(r: *Runtime, turn_seq: ?u64, reason: []const u8) void {
            var i: usize = 0;
            while (i < r.pending_feedback.items.len) {
                const pb = r.pending_feedback.items[i];
                if (turn_seq) |want| {
                    if (pb.turn_seq != want) {
                        i += 1;
                        continue;
                    }
                }
                enqueueBind(r, pb, .unbound, null, reason);
                _ = r.pending_feedback.orderedRemove(i);
                pb.deinit(r.gpa);
            }
        }

        /// Resolve any lingering pending feedback as `unbound`, drain queued mailbox
        /// feedback commands (when `timeout_ms > 0`), and drain the FIFO writer
        /// up to `timeout_ms`. Safe to call multiple times.
        pub fn flushFeedback(r: *Runtime, timeout_ms: u64) FlushSummary {
            if (timeout_ms > 0) {
                while (r.queue.popCommandMatching(r.io, .feedback)) |ev| {
                    defer ev.release(r.gpa);
                    submit(r, ev.data.command.feedback) catch {
                        r.feedback_writer.mutex.lockUncancelable(r.io);
                        r.feedback_writer.failed += 1;
                        r.feedback_writer.mutex.unlock(r.io);
                    };
                }
            }
            abandonPending(r, null, "shutdown");
            const queued_mail = if (timeout_ms == 0) r.queue.countFeedback(r.io) else 0;
            const w = &r.feedback_writer;
            w.mutex.lockUncancelable(r.io);
            defer w.mutex.unlock(r.io);
            const now_ms = Io.Clock.awake.now(r.io).toMilliseconds();
            const deadline_ms = now_ms + @as(i64, @intCast(@min(timeout_ms, @as(u64, std.math.maxInt(i64) / 2))));
            const until: Io.Clock.Timestamp = .{
                .clock = .awake,
                .raw = .fromNanoseconds(@as(i96, deadline_ms) * std.time.ns_per_ms),
            };
            while (w.count > 0 or w.busy) {
                if (timeout_ms == 0) break;
                w.cond.waitTimeout(r.io, &w.mutex, .{ .deadline = until }) catch |err| switch (err) {
                    error.Timeout, error.Canceled => break,
                };
            }
            const remaining = w.count + @intFromBool(w.busy) + queued_mail;
            if (remaining > 0) {
                w.timed_out = true;
                w.cond.broadcast(r.io);
            }
            return .{ .unsaved = remaining, .failed = w.failed };
        }

        /// Owner teardown: join or cancel the writer and release all feedback buffers.
        pub fn shutdownFeedback(r: *Runtime) void {
            const w = &r.feedback_writer;
            const timed_out = blk: {
                w.mutex.lockUncancelable(r.io);
                defer w.mutex.unlock(r.io);
                break :blk w.timed_out;
            };
            if (!timed_out) abandonPending(r, null, "shutdown") else {
                for (r.pending_feedback.items) |pb| pb.deinit(r.gpa);
                r.pending_feedback.clearRetainingCapacity();
            }
            const worker = blk: {
                w.mutex.lockUncancelable(r.io);
                defer w.mutex.unlock(r.io);
                w.closing = true;
                w.cond.broadcast(r.io);
                const f = w.worker;
                w.worker = null;
                break :blk f;
            };
            if (worker) |f| {
                var job = f;
                if (timed_out) job.cancel(r.io) else job.await(r.io);
            }
            w.mutex.lockUncancelable(r.io);
            while (w.count > 0) {
                const next = w.ring[w.head];
                w.head = (w.head + 1) % ring_cap;
                w.count -= 1;
                if (next.payload == .feedback) w.user_queued -= 1;
                next.deinit(r.gpa);
            }
            w.clearFailedIds(r.gpa);
            w.mutex.unlock(r.io);
            for (r.pending_feedback.items) |pb| pb.deinit(r.gpa);
            r.pending_feedback.deinit(r.gpa);
            r.pending_feedback = .empty;
        }

        /// Owner-thread snapshot of selectable feedback targets for the TUI `/fb` picker.
        /// Index 0 is the default pre-selected target (live call/turn when active, latest episode
        /// when idle, or session when empty). All slices are allocated in `a`.
        pub fn feedbackTargets(r: *const Runtime, a: A) ![]const FeedbackTargetChoice {
            var out: std.ArrayList(FeedbackTargetChoice) = .empty;
            errdefer out.deinit(a);

            if (r.active_turn) |at| {
                if (at.current_call_id) |cid| {
                    const cmd_label = if (at.current_call_cmd) |cmd| try singleLine(a, cmd, 96) else "";
                    try out.append(a, .{
                        .label = if (cmd_label.len != 0) cmd_label else try a.dupe(u8, cid),
                        .live = true,
                        .target_type = .tool_call,
                        .call_id = try a.dupe(u8, cid),
                    });
                }
                const prompt_label = if (at.prompt_preview) |p| try singleLine(a, p, 96) else "";
                try out.append(a, .{
                    .label = if (prompt_label.len != 0) prompt_label else try a.dupe(u8, "Current turn"),
                    .live = true,
                    .target_type = .episode,
                });
            }

            var tmp_ar = std.heap.ArenaAllocator.init(r.gpa);
            defer tmp_ar.deinit();
            const lineage = try r.session.tree().lineage(tmp_ar.allocator(), r.session.meta.head);

            // Collect published episodes on the current lineage, newest first (max 16).
            const EpisodeSpan = struct { start: u64, end: u64, text: []const u8 };
            var episodes: std.ArrayList(EpisodeSpan) = .empty;
            var cur_start: ?usize = null;
            for (lineage, 0..) |node, i| {
                if (isTaskStart(node)) {
                    if (cur_start) |s_idx| {
                        try episodes.append(tmp_ar.allocator(), .{
                            .start = @backingInt(lineage[s_idx].id),
                            .end = @backingInt(lineage[i - 1].id),
                            .text = lineage[s_idx].kind.user_message.text,
                        });
                    }
                    cur_start = i;
                }
            }
            if (cur_start) |s_idx| {
                try episodes.append(tmp_ar.allocator(), .{
                    .start = @backingInt(lineage[s_idx].id),
                    .end = @backingInt(lineage[lineage.len - 1].id),
                    .text = lineage[s_idx].kind.user_message.text,
                });
            }
            var ep_added: usize = 0;
            var ep_i = episodes.items.len;
            while (ep_i > 0 and ep_added < 16) : (ep_added += 1) {
                ep_i -= 1;
                const ep = episodes.items[ep_i];
                const label = try singleLine(a, ep.text, 96);
                try out.append(a, .{
                    .label = if (label.len != 0) label else try std.fmt.allocPrint(a, "Task #{d}..#{d}", .{ ep.start, ep.end }),
                    .target_type = .episode,
                    .start_node = ep.start,
                    .end_node = ep.end,
                });
            }

            // Collect recent published tool calls and model turns on the current lineage, newest first (max 24).
            var node_added: usize = 0;
            var li = lineage.len;
            while (li > 0 and node_added < 24) {
                li -= 1;
                const node = lineage[li];
                switch (node.kind) {
                    .tool_exec => |tool| {
                        const label = try singleLine(a, tool.command, 96);
                        try out.append(a, .{
                            .label = if (label.len != 0) label else try a.dupe(u8, tool.call_id),
                            .target_type = .tool_call,
                            .node_id = @backingInt(node.id),
                            .call_id = try a.dupe(u8, tool.call_id),
                        });
                        node_added += 1;
                    },
                    .user_message => |msg| if (msg.shell) |tool| {
                        const label = try singleLine(a, tool.command, 96);
                        try out.append(a, .{
                            .label = if (label.len != 0) label else try a.dupe(u8, tool.call_id),
                            .target_type = .tool_call,
                            .node_id = @backingInt(node.id),
                            .call_id = try a.dupe(u8, tool.call_id),
                        });
                        node_added += 1;
                    },
                    .model_turn => |turn| {
                        const text_preview = try singleLine(a, turn.assistant_text, 96);
                        const label = if (text_preview.len != 0)
                            text_preview
                        else if (turn.model.len != 0)
                            try a.dupe(u8, turn.model)
                        else
                            try std.fmt.allocPrint(a, "Model turn #{d}", .{@backingInt(node.id)});
                        try out.append(a, .{
                            .label = label,
                            .target_type = .model_turn,
                            .node_id = @backingInt(node.id),
                        });
                        node_added += 1;
                    },
                    else => {},
                }
            }

            // Session and Host targets are always selectable.
            try out.append(a, .{
                .label = try a.dupe(u8, r.opts.session_id),
                .target_type = .session,
            });
            try out.append(a, .{
                .label = try a.dupe(u8, "Hanu (host)"),
                .target_type = .host,
            });

            return out.items;
        }
    };
}
