//! Shared command grammar, steering, cancellation and head reconciliation.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const bg = @import("background.zig");
const Mail = @import("queue.zig");

pub fn Controls(comptime Runtime: type) type {
    return struct {
        const Tasks = @import("tasks.zig").Tasks(Runtime);
        const Files = @import("files.zig").Files(Runtime);
        const Feedback = @import("feedback.zig").Feedback(Runtime);
        const Command = Mail.Command;

        pub fn retryCommand(line: []const u8) !Command {
            if (std.mem.eql(u8, line, "/retry") or std.mem.eql(u8, line, "/retry status")) return .{ .retry = null };
            if (std.mem.eql(u8, line, "/retry on")) return .{ .retry = true };
            if (std.mem.eql(u8, line, "/retry off")) return .{ .retry = false };
            return error.InvalidCommand;
        }

        /// Controls have exactly the same grammar in both frontends. Unknown slash text stays a prompt.
        pub fn control(line: []const u8) !?Command {
            var words = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
            const verb = words.next() orelse return null;
            const eql = std.mem.eql;
            const cmd: Command = if (eql(u8, verb, "/bg")) blk: {
                const arg = words.next() orelse "ls";
                if (eql(u8, arg, "ls")) break :blk .{ .bg = .list };
                if (!eql(u8, arg, "cancel")) return error.InvalidCommand;
                const id = words.next() orelse return error.InvalidCommand;
                break :blk .{ .bg = if (eql(u8, id, "all")) .all else .{ .cancel = m.task.Id.parse(id) catch return error.InvalidCommand } };
            } else if (eql(u8, verb, "/branch")) blk: {
                const name = words.next() orelse return error.InvalidCommand;
                if (!m.task.validBranch(name)) return error.InvalidCommand;
                break :blk .{ .branch = .{ .name = name, .head = if (words.next()) |v| try nodeId(v) else null } };
            } else if (eql(u8, verb, "/rewind")) .{ .rewind = try nodeId(words.next() orelse return error.TuiOnly) } else blk: {
                if (eql(u8, verb, "/retry")) return try retryCommand(line);
                for ([_][]const u8{ "/segment", "/clear", "/cancel", "/ack-effects" }, [_]Command{ .segment, .clear, .cancel, .ack_effects }) |name, value|
                    if (eql(u8, verb, name)) break :blk value;
                return null;
            };
            if (words.next() != null) return error.InvalidCommand;
            return cmd;
        }

        fn nodeId(s: []const u8) !m.NodeId {
            if (std.mem.eql(u8, s, "root")) return .root;
            for (s) |b| if (!std.ascii.isDigit(b)) return error.InvalidCommand;
            return @fromBackingInt(std.fmt.parseUnsigned(u64, s, 10) catch return error.InvalidCommand);
        }

        pub fn steeringView(r: *const Runtime) Runtime.SteeringView {
            var view: Runtime.SteeringView = .{ .len = r.steered, .held = r.held };
            for (r.steering[0..r.steered], 0..) |v, i| {
                view.items[i].id = v.id;
                bg.singleLine(&view.items[i].preview, v.raw orelse v.text);
            }
            return view;
        }

        pub fn publishSteering(r: *Runtime, invalidate: bool) void {
            if (r.observer.steering) |f| f(r.observer.ptr.?, r.steeringView(), invalidate);
        }

        pub fn tailId(r: *const Runtime) u64 {
            return if (r.steered == 0) 0 else r.steering[r.steered - 1].id;
        }

        fn popSteering(r: *Runtime) void {
            r.steered -= 1;
            const v = r.steering[r.steered];
            r.queue.releaseInput(r.io, v.id, tailId(r));
            r.gpa.free(v.text);
            if (v.raw) |raw| r.gpa.free(raw);
            if (r.steered == 0) r.held = false;
        }

        pub fn dropSteering(r: *Runtime) void {
            while (r.steered != 0) popSteering(r);
        }

        /// Hard stop: invalidate even an in-flight edit or a submission still in Mail.
        pub fn clearInputs(r: *Runtime) void {
            Tasks.disarm(r);
            dropSteering(r);
            r.queue.discardInputs(r.io, r.gpa);
            publishSteering(r, true);
        }

        fn enqueue(r: *Runtime, v: Mail.Input) !void {
            const prior = r.steered;
            defer if (r.steered == prior) r.queue.releaseInput(r.io, v.id, tailId(r));
            if (r.session.unknown()) return error.EffectsUnknown;
            if (!r.session.usable and v.id != 0) return error.ReopenRequired;
            if (r.target != null or m.isBlank(v.text)) return;
            if (r.steered == r.steering.len) return r.report(.steering_full);
            const text = try r.gpa.dupe(u8, v.text);
            const raw = if (v.raw) |original| r.gpa.dupe(u8, original) catch |err| {
                r.gpa.free(text);
                return err;
            } else null;
            r.steering[r.steered] = .{ .id = v.id, .text = text, .raw = raw };
            r.steered += 1;
            // A saturated mailbox can deliver cancel before earlier input mail.
            r.held = v.id != 0 and v.id <= r.park_through;
            publishSteering(r, false);
            try r.report(.{ .steering_count = r.steered });
        }

        pub fn post(r: *Runtime, c: Command) !void {
            const cmd: Command = if (r.opts.interactive and c == .steer) .{ .enqueue = .{ .text = c.steer } } else c;
            try r.queue.post(r.io, r.gpa, .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = cmd } });
        }

        pub fn command(r: *Runtime, c: Command) !void {
            switch (c) {
                .move_to_background => {}, // Only the matching exec wait can consume it.
                .bg => |op| try Tasks.backgroundCommand(r, op),
                // Explicit pages must not suppress the next versioned refresh of the first window.
                .task_window => |cursor| if (r.observer.tasks) |f| f(r.observer.ptr.?, r.taskWindow(cursor)),
                .inspect => |kind| try r.report(.{ .inspect = kind }),
                .ack_effects => {
                    if (r.session.unknown()) {
                        const had_input = r.steered != 0;
                        r.clearInputs();
                        if (had_input) try r.report(.{ .steering_count = 0 });
                    }
                    if (r.session.active) return r.report(.{ .diagnostic = "Turn active; /ack-effects refused" });
                    if (!r.session.unknown()) return r.report(.{ .diagnostic = "No pending effects to acknowledge" });
                    if (r.slots.ids.count() != 0) return r.report(.{ .diagnostic = "Unsettled background receipts; reopen before /ack-effects" });
                    Tasks.disarm(r);
                    const cleared = try r.session.acknowledgeEffects(r.unsent.results.items);
                    r.slots.deinit();
                    Tasks.refreshTasks(r);
                    r.link.reset();
                    try r.report(.{ .effects_resolved = .{ .branch = r.session.meta.branch, .head = r.session.meta.head, .cleared = cleared } });
                    try r.set(.idle);
                },
                .steer => |v| try enqueue(r, .{ .text = v }),
                .enqueue => |v| try enqueue(r, v),
                .recall => |req| {
                    const transfer = r.observer.recall orelse return;
                    if (req.tail == 0 or tailId(r) != req.tail or r.target != null or !r.session.usable or
                        r.session.unknown() or r.exiting.load(.acquire))
                    {
                        _ = transfer(r.observer.ptr.?, req.request, null);
                        return;
                    }
                    const v = r.steering[r.steered - 1];
                    if (!transfer(r.observer.ptr.?, req.request, v.raw orelse v.text)) return;
                    popSteering(r);
                    publishSteering(r, false);
                },
                .retry => |on| {
                    if (on) |v| r.link.opts.policy.enabled = v;
                    try r.report(.{ .retry_enabled = r.link.opts.policy.enabled });
                },
                .feedback => |input| try Feedback.submit(r, input),
                .feedback_targets => if (r.observer.feedback_targets) |f| {
                    var ar = std.heap.ArenaAllocator.init(r.gpa);
                    defer ar.deinit();
                    try f(r.observer.ptr.?, try Feedback.feedbackTargets(r, ar.allocator()));
                },
                inline .cancel, .clear, .segment, .rewind, .branch => |_, tag| {
                    if (r.session.unknown()) return error.EffectsUnknown;
                    const id = switch (c) {
                        .rewind => |v| v,
                        .clear => m.NodeId.root,
                        .branch => |v| v.head orelse r.session.branchHead(v.name) orelse r.session.meta.head,
                        else => r.session.meta.head,
                    };
                    const branch = if (c == .branch) c.branch.name else r.session.meta.branch;
                    if (!r.session.boundary(id)) return error.NotCommittedBoundary;
                    const copy = try r.gpa.dupe(u8, branch);
                    if (r.target) |old| r.gpa.free(old.branch);
                    r.target = .{ .head = id, .branch = copy, .action = @field(m.Action, @tagName(tag)) };
                    r.epoch = @fromBackingInt(try std.math.add(u64, @backingInt(r.epoch), 1));
                    r.fence.invalidate();
                    r.stop.store(true, .release);
                    // A joined call can still fail during cleanup before reconcileTo.
                    // Never let that failure turn cancellation into a fresh request.
                    if (tag == .cancel and r.opts.interactive and !r.exiting.load(.acquire)) {
                        Tasks.disarm(r);
                        r.park_through = r.mail().cancel_through;
                        r.held = r.steered != 0;
                        publishSteering(r, false);
                    }
                },
            }
        }

        pub fn takeTarget(r: *Runtime) ?Runtime.Target {
            defer r.target = null;
            return r.target;
        }

        /// The owner has already advanced the epoch, fenced sends and joined the old task.
        pub fn reconcileTo(r: *Runtime, target: Runtime.Target, live: ?*const Runtime.Batch) !void {
            defer r.gpa.free(target.branch);
            Tasks.disarm(r);
            const navigate = target.action == .branch or target.action == .rewind or target.action == .clear;
            // A cancel that published its batch already spent the Guard and took its facts.
            var joined: ?Store.Joined = null;
            if (live) |b| {
                if (b.calls == null) joined = .{ .guard = b.guard, .results = b.results.items };
            }
            const discarded = if (live) |b| b.plan.reserved.items.len != 0 or b.plan.cancel.items.len != 0 else false;
            var revoked: [m.task.max_batch]m.task.Id = undefined;
            var n: usize = 0;
            if (r.planning) |p| {
                for (p.reserved.items) |i| {
                    revoked[n] = r.slots.entries.get(i).?.id;
                    n += 1;
                }
                p.discard(&r.slots);
                Tasks.refreshTasks(r);
            }
            if (navigate) {
                try Files.retireFiles(r);
                if (r.session.meta.pending_bg.len != 0) {
                    // First reconcile the foreground on its own head. The requested target
                    // was frozen when the command arrived, before the old branch's results.
                    if (joined != null) _ = try r.session.selectHead(r.session.meta.branch, r.session.meta.head, joined);
                    joined = null;
                    try r.shutdownBackground();
                }
                r.control_generation += 1;
            }
            const moved = navigate and (target.head != r.session.meta.head or !std.mem.eql(u8, target.branch, r.session.meta.branch));
            const view = try r.session.selectHead(target.branch, target.head, joined);
            if (r.active_turn) |at| {
                r.emitTurnEnd(.cancelled);
                r.active_turn = null;
                Feedback.abandonPending(r, at.turn_seq, if (target.action == .cancel) "cancelled" else "reconciled");
            }
            if (moved) r.unsent.clear();
            if (navigate) Files.clearTodo(r);
            r.link.reset();
            if (target.action != .cancel or !r.opts.interactive or r.exiting.load(.acquire)) dropSteering(r);
            // A loan may already target mail *after* this control. Old IDs miss in
            // command(.recall); only a hard clear invalidates all pending loans.
            publishSteering(r, false);
            r.budget = view.configured(r.opts.context_window, r.opts.context_budget);
            try r.report(.{ .cwd = r.session.meta.cwd });
            try r.report(.{ .budget = r.budget });
            try r.report(.{ .steering_count = r.steered });
            try r.report(.{ .reconciled = .{ .branch = r.session.meta.branch, .head = r.session.meta.head, .action = target.action } });
            if (live) |b| {
                var ar = std.heap.ArenaAllocator.init(r.gpa);
                defer ar.deinit();
                try r.report(.{ .interrupted = .{ .action = target.action, .answer = b.interrupted, .calls = b.calls orelse try b.facts(ar.allocator(), r.session.tree()) } });
                if (discarded) try r.report(.{ .bg_list = .{ .kind = .discarded, .revoked = revoked[0..n] } });
            }
            if (r.opts.defer_navigation and target.action == .cancel) {
                r.cancel_idle = true;
            } else try r.set(.idle);
            if (live != null) return error.Reconciled;
        }

        /// Skip task windows but stop at other controls so navigation cannot
        /// discard steering that arrived before it at the end of a turn.
        pub fn takeSteering(r: *Runtime) !bool {
            while (r.queue.popCommandMatching(r.io, .steering)) |ev| {
                defer ev.release(r.gpa);
                try command(r, ev.data.command);
            }
            return r.steered != 0;
        }

        /// Owner-only between turns. Deferred navigation never drains past a user.
        pub fn drainCommands(r: *Runtime) !void {
            r.drainFiles();
            try r.drainReceipts();
            defer if (r.session.unknown() or !r.session.usable) r.clearInputs();
            while (true) {
                if (r.cancel_idle) {
                    r.cancel_idle = false;
                    try r.set(.idle);
                }
                const ev = r.queue.popCommandMatching(r.io, if (r.opts.defer_navigation) .controls else .all) orelse break;
                defer ev.release(r.gpa);
                try command(r, ev.data.command);
                if (takeTarget(r)) |v| try reconcileTo(r, v, null);
            }
            _ = try r.drainBackground();
        }

        pub fn liveCommand(r: *Runtime, cmd: Command) !void {
            command(r, cmd) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                // Feedback is a side channel: refuse it, never the turn it arrived in.
                if (cmd == .feedback or cmd == .feedback_targets) return r.report(.{ .diagnostic = @errorName(err) }) catch |failed| switch (failed) {
                    error.Canceled, error.OutOfMemory => failed,
                    else => {},
                };
                if (err != error.NotCommittedBoundary and err != error.TaskUnavailable) return err;
                try r.report(.{ .diagnostic = @errorName(err) });
            };
        }

        pub fn pollControls(r: *Runtime) !void {
            while (r.target == null) {
                const ev = r.queue.popCommandMatching(r.io, .live) orelse break;
                defer ev.release(r.gpa);
                try liveCommand(r, ev.data.command);
            }
        }
    };
}
