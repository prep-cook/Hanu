//! Background planning, observer windows, activation, ordered settlement and wake eligibility.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Mail = @import("queue.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub fn Tasks(comptime Runtime: type) type {
    return struct {
        const Accounting = @import("accounting.zig").Accounting(Runtime);
        pub fn disarm(r: *Runtime) void {
            r.armed = false;
            r.pending_wake = null;
        }

        pub fn autoPaused(r: *const Runtime) bool {
            const limit = r.opts.background.auto_limit;
            return limit != 0 and r.session.meta.auto_used >= limit;
        }

        pub fn pauseReason(r: *const Runtime, buf: *[64]u8) ?[]const u8 {
            if (!r.autoPaused()) return null;
            return m.task.pausedMessage(buf, r.session.meta.auto_used, r.opts.background.auto_limit);
        }

        pub fn canAutoWake(r: *const Runtime) bool {
            const hint = r.pending_wake orelse return false;
            if (!r.opts.canTask() or !r.armed or hint.control != r.control_generation or
                hint.head != r.session.meta.head or !r.session.boundary(hint.head) or
                !r.session.usable or r.session.active or r.target != null or r.steered != 0 or
                r.session.unknown() or r.opts.link.key.len == 0 or r.autoPaused()) return false;
            var walk = r.session.tree().ancestors(hint.head);
            while (walk.next() catch return false) |node| {
                if (node.kind == .background_result and hint.last_id.eql(m.BlobHash.of(node.kind.background_result.id))) return true;
            }
            return false;
        }

        fn stateLocked(r: *Runtime, i: u32, s: *bg.Slot) m.task.Slot {
            const finished = s.phase == .joined or (s.phase == .running and r.queue.readyLocked(s.token));
            const staged = if (r.planning) |p| std.mem.findScalar(u32, p.cancel.items, i) != null else false;
            return .{
                .slot = i,
                .id = s.id,
                .progress = if (s.phase == .reserved) null else s.monitor.snapshot(r.io),
                .state = if (s.phase == .reserved) .staged else if (finished) .ready else if (s.stop.load(.acquire) or staged) .cancel_requested else .running,
            };
        }

        /// Only an invocation needs all the occupied slots. Observers use taskWindow.
        pub fn table(r: *Runtime, a: A) ![]const m.task.Slot {
            const slots = try a.alloc(m.task.Slot, r.slots.order.items.len);
            r.queue.mutex.lockUncancelable(r.io);
            defer r.queue.mutex.unlock(r.io);
            for (r.slots.order.items, slots) |i, *row| {
                row.* = stateLocked(r, i, r.slots.get(i) orelse return error.EffectsUnknown);
                // The handoff exposes a started task's archive before its first read.
                if (row.state != .staged and row.progress == null) row.progress = .{};
            }
            return slots;
        }

        /// A task that can still deliver a result, regardless of the visible page.
        pub fn hasTask(r: *const Runtime, id: m.task.Id) bool {
            return r.slots.ids.contains(id);
        }

        /// Owner-only. The rows expire on the next call. No worker receipt crosses this boundary.
        pub fn taskWindow(r: *Runtime, cursor: u32) Runtime.TaskViews {
            r.queue.mutex.lockUncancelable(r.io);
            defer r.queue.mutex.unlock(r.io);
            const version = r.slots.version + r.queue.completion_seq + r.archive_version.load(.acquire);
            if (r.cached_tasks.version == version and r.cached_tasks.cursor == cursor) return r.cached_tasks;
            const indices = r.slots.order.items[r.slots.lower(cursor)..];
            const rows = r.task_rows[0..@min(indices.len, r.task_rows.len)];
            const live = r.queue.expected.count() - r.queue.completed.count();
            var cancelling = r.queue.cancelling;
            if (r.planning) |p| for (p.cancel.items) |i| {
                const s = r.slots.get(i) orelse continue;
                if (!s.stop.load(.acquire) and !r.queue.readyLocked(s.token)) cancelling += 1;
            };
            const ready = r.queue.completed.count() + r.slots.joined;
            for (rows, indices[0..rows.len]) |*row, i| {
                const e = r.slots.entries.get(i).?;
                row.* = .{ .slot = i, .id = e.id, .timeout_s = e.timeout_s, .state = .unknown };
                const s = e.run orelse continue;
                const state = stateLocked(r, i, s);
                row.progress = state.progress;
                if (state.state != .staged and row.progress == null) {
                    row.progress = .{};
                    row.archive_pending = true;
                }
                row.state = switch (state.state) {
                    inline else => |tag| @field(@TypeOf(row.state), @tagName(tag)),
                };
                if (row.state != .staged) row.start_ms = s.start_ms;
                row.cancel_staged = row.state == .cancel_requested and !s.stop.load(.acquire);
                row.preview(s.spec.command);
            }
            const total = r.slots.order.items.len;
            r.cached_tasks = .{
                .version = version,
                .cursor = cursor,
                .next = if (indices.len > rows.len) indices[rows.len] else null,
                .rows = rows,
                .total = total,
                .running = live - cancelling,
                .cancel_requested = cancelling,
                .ready = ready,
                .unknown = r.slots.unknown,
                .staged = total - live - ready - r.slots.unknown,
            };
            return r.cached_tasks;
        }

        pub fn refreshTasks(r: *Runtime) void {
            const notify = r.observer.tasks orelse return;
            const view = r.taskWindow(0);
            if (view.version == r.reported_tasks) return;
            r.reported_tasks = view.version;
            notify(r.observer.ptr.?, view);
        }

        pub fn accept(r: *Runtime, a: A, b: *Runtime.Batch, h: Store.Handoff, result: m.ToolExec, cwd: []const u8) !?[]const u8 {
            const accepted = h.seal(a) catch |err| return try a.print("task operations discarded: {t}", .{err});
            if (accepted.ops.len == 0) return null;
            if (b.plan.inhibit) return "task operations discarded: /bg cancel all";
            if (result.state() != .ok) return "task operations discarded: Bash did not exit successfully";
            if (b.guard.origin == .background and r.autoPaused()) {
                for (accepted.ops) |op| if (op.op == .watch) return "task operations discarded: auto budget exhausted";
            }
            defer refreshTasks(r);
            try b.plan.accept(&r.slots, &r.session, accepted, b.shell, cwd);
            return "task operations staged for batch publication";
        }

        pub fn claim(r: *Runtime, i: u32, s: *bg.Slot, head: m.NodeId) void {
            r.slot_generation += 1;
            s.token = .{
                .generation = r.slot_generation,
                .control = r.control_generation,
                .slot = @intCast(i),
                .origin_head = head,
                .id = m.BlobHash.of(s.id),
                .branch = m.BlobHash.of(r.session.meta.branch),
            };
            r.session.claim(s.token);
        }

        /// No allocation or fallible observer between the Meta point and live ownership.
        pub fn activate(r: *Runtime, p: *bg.Plan, head: m.NodeId) void {
            for (p.reserved.items) |i| {
                const s = r.slots.get(i).?;
                claim(r, i, s, head);
            }
            for (p.cancel.items) |i| stopTask(r, r.slots.get(i).?);
            for (p.reserved.items) |i| {
                const s = r.slots.get(i).?;
                s.launch(.{
                    .policy = r.opts.background,
                    .budget = &r.live_saved,
                    .changed = &r.archive_version,
                    .startup = &r.startup,
                    .queue = &r.queue,
                    .activity = &r.activity,
                    .base = r.base,
                    .private_env = r.opts.private_env,
                    .worker_env = r.opts.worker_env,
                    .self_exe = r.opts.self_exe,
                    .host_env = Accounting.childEnv(r, &s.child_env, Accounting.elapsedMs(r)),
                    .wake = .{ .ptr = r.observer.ptr, .notifyIdle = r.observer.notifyIdle },
                });
            }
            if (p.reserved.items.len != 0) r.slots.version += 1;
            p.reserved.clearRetainingCapacity();
            p.discard(&r.slots);
            refreshTasks(r);
        }

        /// Freeze once per logical request, not on transport retry. Settlement
        /// still carries these facts even if this request omits or loses a notice.
        pub fn archiveNotices(r: *Runtime, a: A) ![]const m.task.LiveNotice {
            var notices: std.ArrayList(m.task.LiveNotice) = .empty;
            for (r.slots.order.items) |i| {
                const s = r.slots.get(i) orelse continue;
                if (s.phase != .running or s.reported) continue;
                const p = s.monitor.snapshot(r.io) orelse continue;
                if (p.cut == null and p.archive_error == null) continue;
                try notices.append(a, .{ .id = s.id, .progress = p });
                s.reported = true;
            }
            return notices.items;
        }

        pub fn backgroundFacts(r: *Runtime) m.task.Facts {
            const memory = exec.memory.sample(r.io);
            return .{ .memory = memory, .running = @intCast(r.queue.completions(r.io).running) };
        }

        /// Copy start outcomes before drainBackground can retire a fast worker. IDs
        /// are owned by the next logical request, not the worker or attempt arena.
        pub fn acknowledge(r: *Runtime, registrations: []const Store.Registration, starts: []m.task.Start) !void {
            if (starts.len == 0) return;
            for (registrations, starts) |reg, *start| {
                const s = r.slots.get(reg.slot).?;
                const spawned = while (true) {
                    if (r.queue.awaitStart(r.io, s.token, r.target == null)) |ok| break ok;
                    try r.pollControls();
                };
                if (spawned) continue;
                const failure = s.result.?;
                start.cause = failure.cause orelse "cancelled";
                start.headroom = failure.headroom;
            }
            const sample = backgroundFacts(r);
            for (registrations, starts) |reg, *start| {
                start.facts = sample;
                r.slots.get(reg.slot).?.start = sample;
            }
        }

        /// The only publication path for completions. Deliberately never starts a turn.
        pub fn drainBackground(r: *Runtime) !bool {
            if (r.session.active or r.session.meta.intents.len != 0) return false;
            errdefer disarm(r);
            var changed = false;
            while (true) {
                if (r.queue.completions(r.io).ready == 0 and r.slots.joined == 0) return changed;
                var ar = std.heap.ArenaAllocator.init(r.gpa);
                defer ar.deinit();
                const a = ar.allocator();
                const count = r.slots.order.items.len;
                const stamps = try a.alloc(Mail.Completion, count);
                const receipts = try a.alloc(Store.Settlement, @min(count, m.task.settlement_batch));
                var reportable = false;
                var lost = false;
                var n: usize = 0;
                for (r.queue.collect(r.io, r.gpa, stamps)) |stamp| {
                    const t = stamp.token;
                    const s = r.slots.get(t.slot).?;
                    std.debug.assert(s.phase == .running and std.meta.eql(t, s.token));
                    s.awaitWorker();
                    s.phase = .joined;
                    r.slots.joined += 1;
                    if (s.result == null) {
                        _ = r.session.local.remove(t.slot);
                        r.slots.release(t.slot, true);
                        lost = true;
                    }
                }
                for (r.slots.order.items) |i| {
                    const s = r.slots.get(i) orelse continue;
                    if (s.phase == .joined and s.result != null) {
                        if (n == receipts.len) break;
                        const result = s.result.?;
                        receipts[n] = .{ .token = s.token, .result = result };
                        if (result.status != .cancelled) reportable = true;
                        n += 1;
                    }
                }
                // Consume every collected token before returning. Real receipts stay
                // joined, even if another slot in this drain has lost its evidence.
                if (lost or n != 0) refreshTasks(r);
                if (lost) {
                    disarm(r);
                    r.clearInputs();
                    try r.set(.{ .@"error" = .{ .msg = "EffectsUnknown: verify before /ack-effects" } });
                    try r.report(.{ .steering_count = 0 });
                    for (r.session.meta.pending_bg) |p| if (r.session.local.get(p.slot) == null) {
                        try r.report(.{ .effects_unknown = .{ .intents = r.session.meta.intents.len, .bg_id = p.id } });
                    };
                    return error.EffectsUnknown;
                }
                if (n == 0) return changed;
                // A retry may include both retained receipts and new completions.
                // Only the latter need a sample; keep facts stable across write faults.
                var sample: ?m.task.Facts = null;
                for (receipts[0..n]) |*receipt| {
                    if (receipt.result.finish != null) continue;
                    if (sample == null) sample = backgroundFacts(r);
                    const slot = r.slots.get(receipt.token.slot).?;
                    receipt.result.start = slot.start;
                    receipt.result.finish = sample;
                    slot.result = receipt.result;
                }
                const prior = r.session.meta.head;
                const budget = try r.session.commitBackground(receipts[0..n]);
                r.link.reset();
                var pause_buf: [64]u8 = undefined;
                const pause = r.pauseReason(&pause_buf);
                const notify = r.armed and reportable;
                if (pause != null) {
                    disarm(r);
                } else if (r.opts.canTask() and r.armed and reportable) {
                    r.pending_wake = .{
                        .control = r.control_generation,
                        .head = r.session.meta.head,
                        .last_id = receipts[n - 1].token.id,
                    };
                } else if (r.pending_wake) |*hint| {
                    // Cancellation-only batches advance the same head, never create a hint.
                    if (hint.head == prior) hint.head = r.session.meta.head;
                }
                changed = true;
                r.budget = budget.configured(r.opts.context_window, r.opts.context_budget);
                // A preview that cannot be copied out of its slot is left out.
                const tails: [][]const u8 = a.alloc([]const u8, n) catch &.{};
                for (tails, receipts[0..tails.len]) |*tail, entry| tail.* = a.dupe(u8, r.slots.get(entry.token.slot).?.tail) catch "";
                for (receipts[0..n]) |entry| r.slots.release(entry.token.slot, false);
                r.slots.compact();
                const nodes = r.session.tree().nodes;
                {
                    // Results before rows, so that a view never finds a task in neither.
                    defer refreshTasks(r);
                    try r.report(.{ .bg_count = r.session.meta.pending_bg.len });
                    for (nodes[nodes.len - n ..], 0..) |node, i| try r.report(.{ .background_result = .{ .result = node.kind.background_result, .tail = if (i < tails.len) tails[i] else "" } });
                }
                try r.report(.{ .budget = r.budget });
                try r.report(.{ .published = r.session.meta.head });
                if (pause) |why| {
                    if (notify and (r.session.meta.status == .idle or r.session.meta.status == .done)) {
                        try r.set(.{ .blocked = .{ .kind = .question, .msg = why } });
                    } else if (notify) try r.report(.{ .diagnostic = why });
                }
            }
        }

        pub fn shutdownBackground(r: *Runtime) !void {
            disarm(r);
            for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
                if (s.phase == .running) stopTask(r, s);
            };
            refreshTasks(r);
            for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
                if (s.phase == .running) s.awaitWorker();
            };
            // Never assume an open guard has been reconciled during an error shutdown.
            if (r.session.active or r.session.meta.intents.len != 0) {
                for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
                    if (s.phase == .running) s.phase = .joined;
                };
                refreshTasks(r);
                if (r.session.meta.pending_bg.len != 0) return error.EffectsUnknown;
                return;
            }
            _ = try r.drainBackground();
        }

        pub fn backgroundCommand(r: *Runtime, op: Mail.Background) !void {
            if (!r.opts.canTask()) return error.TaskUnavailable;
            var ar = std.heap.ArenaAllocator.init(r.gpa);
            defer ar.deinit();
            const a = ar.allocator();
            if (op == .list) {
                const view = r.taskWindow(0);
                const rows = try a.alloc(Runtime.BgAnswer.Row, view.rows.len);
                const now = Io.Clock.awake.now(r.io).toMilliseconds();
                for (view.rows, rows) |v, *row| {
                    row.* = .{ .slot = v.slot, .id = v.id, .state = v.state, .progress = v.progress };
                    if (v.state == .unknown) continue;
                    const s = r.slots.get(v.slot).?;
                    row.origin = if (v.state == .staged) r.session.meta.head else s.token.origin_head;
                    if (v.start_ms) |start| row.elapsed_ms = @max(0, now - start);
                    if (v.progress) |p| if (p.hasArchive()) {
                        row.archive = s.path;
                    };
                }
                return r.report(.{ .bg_list = .{ .list = .{
                    .branch = r.session.meta.branch,
                    .max_tasks = r.opts.background.max_tasks,
                    .total = view.total,
                    .running = view.running + view.cancel_requested,
                    .rows = rows,
                    .recent = try r.recent(a),
                } } });
            }
            if (r.session.unknown()) return error.EffectsUnknown;
            const one = if (op == .cancel) r.slots.ids.get(op.cancel) orelse return r.report(.{ .bg_list = .{ .kind = .not_found } }) else null;
            errdefer refreshTasks(r);
            if (op == .all) if (r.planning) |p| {
                p.inhibit = true;
            };
            const indices: []const u32 = if (one) |i| try a.dupe(u32, &.{i}) else try a.dupe(u32, r.slots.order.items);
            var cancel: std.ArrayList(u32) = .empty;
            var revoked: std.ArrayList(m.task.Id) = .empty;
            for (indices) |i| {
                const s = r.slots.get(i).?;
                r.queue.mutex.lockUncancelable(r.io);
                const v = stateLocked(r, i, s);
                r.queue.mutex.unlock(r.io);
                switch (v.state) {
                    .staged => {
                        try revoked.append(a, r.slots.entries.get(i).?.id);
                        r.planning.?.revoke(&r.slots, i);
                    },
                    .ready => if (one != null) return r.report(.{ .bg_list = .{ .kind = .finished } }),
                    .running, .cancel_requested => try cancel.append(a, i),
                }
            }
            const waiting = try a.alloc(m.task.Id, cancel.items.len);
            if (cancel.items.len != 0) {
                try r.session.markCancel(cancel.items);
                for (cancel.items, waiting) |i, *id| {
                    const entry = r.slots.entries.get(i).?;
                    id.* = entry.id;
                    stopTask(r, entry.run.?);
                }
            }
            refreshTasks(r);
            try r.report(.{ .bg_list = .{ .kind = .requested, .waiting = waiting, .revoked = revoked.items } });
        }

        fn stopTask(r: *Runtime, s: *bg.Slot) void {
            r.queue.cancellingTask(r.io, s.token, true);
            s.stop.store(true, .release);
            s.bg.wake.set(r.io);
            r.slots.version += 1;
        }

        pub fn recent(r: *Runtime, a: A) ![]const m.BackgroundResult {
            var out: std.ArrayList(m.BackgroundResult) = .empty;
            var walk = r.published();
            const branch = m.BlobHash.of(r.session.meta.branch).hex();
            while (try walk.next()) |node| if (node.kind == .background_result and std.mem.eql(u8, &branch, node.kind.background_result.branch_ref)) {
                try out.append(a, node.kind.background_result);
                if (out.items.len == 16) break;
            };
            return out.items;
        }
    };
}
