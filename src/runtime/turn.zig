//! One foreground turn: guards, fenced attempts, tool execution and commit.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const provider = @import("hanu_provider");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Mail = @import("queue.zig");
const tr = provider.transport;
const Io = std.Io;
const A = std.mem.Allocator;

pub fn Turn(comptime Runtime: type) type {
    return struct {
        const Controls = @import("controls.zig").Controls(Runtime);
        const Tasks = @import("tasks.zig").Tasks(Runtime);
        const Files = @import("files.zig").Files(Runtime);
        const Accounting = @import("accounting.zig").Accounting(Runtime);
        const Feedback = @import("feedback.zig").Feedback(Runtime);
        /// A model that cannot correct its calls would otherwise run up cost forever.
        const max_refusals = 3;

        pub const Batch = struct {
            plan: bg.Plan = .{},
            starts: []const m.task.Start = &.{},
            guard: Store.Guard,
            shell: m.ShellSnapshot,
            first_node: usize = 0,
            planned: []const m.Call = &.{},
            interrupted: ?[]const u8 = null,
            /// Facts of a published cancel, taken before its commit: the tree then
            /// holds these receipts too, and results for calls that never started.
            calls: ?[]const m.CallFact = null,
            results: std.ArrayList(m.ToolExec) = .empty,
            /// How many calls the frontend saw start, and how many results.
            launched: usize = 0,
            shown: usize = 0,

            pub fn facts(b: *const Batch, a: A, tree: m.EventTree) ![]const m.CallFact {
                var calls: std.ArrayList(m.CallFact) = .empty;
                // Earlier batches of this prompt are already durable. Only the current
                // batch borrows the attempt's plan and the joined prefix of receipts.
                for (tree.nodes[b.first_node..]) |node| if (node.kind == .tool_exec) try calls.append(a, .finished(node.kind.tool_exec));
                for (b.results.items) |tool| try calls.append(a, .finished(tool));
                for (b.planned[b.results.items.len..]) |call| try calls.append(a, .{
                    .call_id = call.call_id,
                    .command = call.args.command,
                    .description = call.args.description,
                    .state = .not_started,
                });
                return calls.items;
            }
        };

        pub const Publish = struct {
            rt: *Runtime,
            key: Mail.Key,

            pub fn notify(ptr: *anyopaque, n: provider.codec.Notice) void {
                const p: *Publish = @ptrCast(@alignCast(ptr));
                p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .preview = n } }) catch {};
            }

            pub fn end(p: Publish, k: Mail.Kind) void {
                p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .ended = k } }) catch unreachable;
            }
        };

        pub const ModelJob = struct {
            pub_: Publish,
            request: tr.Session.Request,
            t: tr.Ticket,
            out: anyerror!tr.Outcome = error.NotStarted,
            sent: std.atomic.Value(bool) = .init(false),

            fn run(j: *ModelJob) void {
                defer j.pub_.end(.model);
                j.t.sent = &j.sent;
                j.out = j.pub_.rt.link.attempt(j.request, j.t, .{ .ptr = &j.pub_, .notify = Publish.notify });
            }
        };

        pub fn attemptUsage(result: anyerror!tr.Outcome, sent: bool, price: ?m.Price) ?m.MeterSnapshot {
            const usage = if (result) |out| switch (out) {
                .complete => |v| v.usage orelse return .unreported,
                .failed => |f| (f.usage catch return .{}) orelse {
                    if (!sent or f.why.handshake or f.why.kind == .http or f.why.status != 0) return null;
                    return .{};
                },
            } else |_| return if (sent) .{} else null;
            var u = usage.snapshot();
            if (price) |p| p.charge(&u, usage.reads != null, usage.writes);
            return u;
        }

        pub fn charge(r: *Runtime, job: *ModelJob, frozen: *const Runtime.FrozenProvenance) void {
            const usage = attemptUsage(job.out, job.sent.load(.acquire), r.opts.price);
            const completion: ?Runtime.ServedModel = if (job.out) |*out| blk: {
                const turn = switch (out.*) {
                    .complete => |*v| &v.model,
                    .failed => |*f| &f.partial,
                };
                turn.model = r.opts.model;
                turn.provider = r.opts.provider_name;
                turn.effort = std.meta.stringToEnum(m.Effort, r.opts.reasoning_effort).?;
                if (r.opts.rsiEnabled()) {
                    turn.route_key = &frozen.route_key;
                    turn.effective_prompt_hash = &frozen.effective_prompt_hash;
                    turn.run_purpose = frozen.run_purpose;
                    turn.profile_hash = if (frozen.profile_hash) |*h| h else null;
                    switch (out.*) {
                        inline else => |*v| {
                            turn.served_model = v.served_model.name();
                            turn.system_fingerprint = v.system_fingerprint.name();
                        },
                    }
                }
                switch (out.*) {
                    .complete => |*v| {
                        turn.usage = usage.?;
                        break :blk v.served_model;
                    },
                    .failed => break :blk null,
                }
            } else |_| null;
            const u = usage orelse return;
            r.spend.include(u, completion != null);
            if (r.observer.charged) |notify| notify(r.observer.ptr.?, u, completion);
            Accounting.publishUsage(r, .running);
        }

        const ExecJob = @import("handover.zig").Job(Runtime);

        /// Where a command's full output goes when it spills.
        pub const Artifact = struct {
            name: []const u8,
            path: []const u8,
            file: Io.File,

            // Never use model-controlled IDs as filesystem paths. A name is unique to this epoch and call.
            pub fn create(r: *Runtime, a: A, epoch: m.Epoch, id: []const u8) !Artifact {
                const name = try a.print("artifacts/{d}-{s}.log", .{ @backingInt(epoch), m.BlobHash.of(id).hex() });
                _ = try r.session.dir.createDirPathStatus(r.io, "artifacts", .fromMode(0o700));
                const file = try r.session.dir.createFile(r.io, name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
                errdefer {
                    file.close(r.io);
                    r.session.dir.deleteFile(r.io, name) catch {};
                }
                return .{ .name = name, .path = try r.session.dir.realPathFileAlloc(r.io, name, a), .file = file };
            }
        };

        /// The result of a command that never started, or whose supervision failed.
        pub fn launchFailure(a: A, call: m.Call, cwd: []const u8, err: anyerror) !m.ToolExec {
            return .{
                .call_id = call.call_id,
                .command = call.args.command,
                .description = call.args.description,
                .effective_cwd = cwd,
                .cancelled = err == error.Canceled,
                .head_tail_output = try exec.launchError(a, err, call.args),
            };
        }

        pub fn timer(p: Publish, t: tr.Ticket, ms: u32) void {
            const wake = t.wait(p.rt.io, ms) catch null;
            p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .wake = wake } }) catch unreachable;
        }

        pub fn wait(r: *Runtime, key: Mail.Key, k: Mail.Kind, f: *Io.Future(void)) anyerror!?tr.Ticket {
            return waitFor(r, key, k, f, null);
        }

        fn waitFor(r: *Runtime, key: Mail.Key, k: Mail.Kind, f: *Io.Future(void), request: ?*ExecJob.Request) anyerror!?tr.Ticket {
            errdefer {
                r.stop.store(true, .release);
                f.cancel(r.io);
            }
            while (true) {
                const ev = try r.queue.take(r.io, k, r.target != null);
                defer ev.release(r.gpa);
                switch (ev.data) {
                    .spawned => |info| if (request) |req| {
                        if (r.target == null and std.meta.eql(info.token, req.job.token)) {
                            if (r.observer.movable) |notify| try notify(r.observer.ptr.?, info);
                        }
                    },
                    .background_ready => Tasks.refreshTasks(r),
                    .receipts_ready => try r.drainReceipts(),
                    .command => |cmd| {
                        if (cmd == .move_to_background) {
                            const req = request orelse continue;
                            if (!r.opts.canTask() or !std.meta.eql(cmd.move_to_background, req.job.token) or key.epoch != r.epoch) continue;
                            ExecJob.move(req, f) catch |err| {
                                if (!r.session.usable) return err;
                                try r.report(.{ .diagnostic = @errorName(err) });
                            };
                            if (req.receipt != null) return null;
                            continue;
                        }
                        try Controls.liveCommand(r, cmd);
                        if (cmd == .task_window or cmd == .feedback or cmd == .feedback_targets) continue;
                        if (r.target != null and k != .exec) f.cancel(r.io);
                        if (k == .timer and !r.link.opts.policy.enabled) {
                            r.fence.invalidate();
                            f.cancel(r.io);
                        }
                    },
                    .preview => |n| {
                        if (ev.key.epoch != r.epoch or ev.key.attempt != key.attempt) continue;
                        switch (n) {
                            .text => |v| try r.report(.{ .text = v }),
                            .reasoning => |v| try r.report(.{ .reasoning = v }),
                            .ready => |call| {
                                try r.report(.{ .tool_call = call });
                                try r.report(.{ .tool_ready = call.call_id });
                            },
                        }
                    },
                    .output => |v| if (std.meta.eql(key, ev.key) and ev.key.epoch == r.epoch) {
                        try r.report(.{ .tool_preview = v });
                    },
                    .ended, .wake => {
                        if (!std.meta.eql(key, ev.key)) continue;
                        f.await(r.io);
                        return if (ev.data == .wake) ev.data.wake else null;
                    },
                }
            }
        }

        pub fn dispatch(r: *Runtime, a: A, b: *Batch, key: Mail.Key, usage: m.MeterSnapshot) anyerror!void {
            if (b.planned.len != 0) try Files.checkBaseline(r);
            // A completed response has measured this input. Never promote the staged
            // measurement over the committed head on cancellation or observer failure.
            const prior = r.budget;
            const snap = &b.guard.snapshot;
            r.budget = snap.budget.measured(usage).projected(snap.budget.file, snap.last_edit_turn).configured(r.opts.context_window, r.opts.context_budget);
            defer r.budget = prior;
            executeCalls(r, a, b, key) catch |err| {
                if (b.results.items.len != 0 and r.session.usable and b.results.items.len == r.session.meta.intents.len + b.guard.moves) _ = try r.session.selectHead(r.session.meta.branch, b.guard.pre_head, .{ .guard = b.guard, .results = b.results.items });
                return err;
            };
        }

        fn executeCalls(r: *Runtime, a: A, b: *Batch, key: Mail.Key) !void {
            try b.results.ensureUnusedCapacity(a, b.planned.len);
            for (b.planned) |call| try r.session.checkIntent(b.guard, call.call_id); // preflight the entire set before the first spawn
            for (b.planned, 1..) |call, index| {
                try r.pollControls();
                if (r.target != null) break; // never claim an unlaunched call as a joined result
                if (call.invalid) |text| {
                    b.launched = index;
                    try refuse(r, b, call, text);
                    continue;
                }
                const log = try Artifact.create(r, a, b.guard.epoch, call.call_id);
                var transferred = false;
                defer if (!transferred) log.file.close(r.io);
                var authorized = false;
                errdefer if (!authorized) r.session.dir.deleteFile(r.io, log.name) catch {};
                const draft = try r.session.draftPath(a, b.guard);
                var scratch = std.heap.ArenaAllocator.init(r.gpa);
                defer scratch.deinit();
                const tmp = scratch.allocator();
                const private = if (r.opts.canTask()) try Store.CallFiles.create(tmp, r.io, r.session.working, draft) else null;
                defer if (!transferred) {
                    if (private) |files| files.close();
                };
                var child: bg.ChildEnv = undefined;
                var entries: [5 + child.entries.len]m.EnvEntry = undefined;
                var env: std.ArrayList(m.EnvEntry) = .initBuffer(&entries);
                env.appendAssumeCapacity(.{ .key = "HANU_CONTEXT_FILE", .value = if (private) |files| files.context else draft });
                if (r.opts.interactive) env.appendAssumeCapacity(.{ .key = "HANU_TODO_FILE", .value = if (private) |files| files.todo else try std.fs.path.join(a, &.{ std.fs.path.dirname(draft).?, Files.todo_file }) });
                const handoff = if (r.opts.canTask() and !b.plan.inhibit) try Store.Handoff.create(tmp, r.io, r.session.working, b.guard.epoch, @intCast(index), b.plan.remaining, try Tasks.table(r, tmp), .{ .policy = r.opts.background, .results = b.guard.snapshot.background, .starts = b.starts }) else null;
                defer if (handoff) |h| h.close();
                if (handoff) |h| {
                    env.appendAssumeCapacity(.{ .key = "HANU_TASK_STATE", .value = h.state_path });
                    env.appendAssumeCapacity(.{ .key = "HANU_TASK_STAGING", .value = h.staging_path });
                }
                if (r.note_file) |path| env.appendAssumeCapacity(.{ .key = "HANU_NOTE_FILE", .value = path });
                env.appendSliceAssumeCapacity(Accounting.childEnv(r, &child, Accounting.elapsedMs(r)));
                const token: Mail.MoveToken = .{ .key = key, .ordinal = @intCast(index) };
                const job = try ExecJob.create(r, token, call, b.shell, log.file, log.path, env.items, private);
                defer if (!transferred) job.destroy();
                defer if (private != null) r.queue.closeMove(r.io, r.gpa, token, call.call_id);
                const cwd = try exec.effectiveCwd(a, b.shell, call.args);
                if (r.active_turn) |*at| {
                    at.current_call_id = call.call_id;
                    at.current_call_cmd = call.args.command;
                }
                defer if (r.active_turn) |*at| {
                    at.current_call_id = null;
                    at.current_call_cmd = null;
                };
                b.launched = index;
                try r.report(.{ .tool_call = call });
                try r.report(.{ .tool_started = call.call_id });
                var f = try r.io.concurrent(ExecJob.run, .{job});
                r.session.markIntent(b.guard, .{
                    .call_id = call.call_id,
                    .command = call.args.command,
                    .description = call.args.description,
                    .cwd = cwd,
                }) catch |err| {
                    f.cancel(r.io);
                    return err;
                };
                authorized = true;
                r.commanded = true;
                job.authorized.set(r.io);
                // Only a published move can return without joining. Keep a concrete
                // receipt even when a foreground observer fails.
                var wait_error: ?anyerror = null;
                var request: ExecJob.Request = .{ .a = a, .batch = b, .job = job, .cwd = cwd };
                _ = waitFor(r, key, .exec, &f, &request) catch |err| blk: {
                    wait_error = err;
                    break :blk null;
                };
                if (request.receipt) |receipt| {
                    transferred = true;
                    b.results.appendAssumeCapacity(receipt);
                    if (r.observer.handed_over) |notify| notify(r.observer.ptr.?, token, b.guard.pre_head, receipt);
                    Tasks.refreshTasks(r);
                    b.shown = b.results.items.len;
                    try r.report(Runtime.Report.tool(receipt, receipt.head_tail_output));
                    try r.report(.{ .tool_finished = call.call_id });
                    continue;
                }
                const result = job.result(a, call, cwd, log.path) catch |err| blk: {
                    if (job.started) switch (err) {
                        error.FileNotFound, error.NotDir, error.InvalidCommand, error.NoExecutable, error.PermissionDenied, error.AccessDenied, error.Canceled => {},
                        else => return err, // its effects are unknown
                    };
                    var failed = try launchFailure(a, call, cwd, err);
                    if (!job.started and failed.cancelled) failed.head_tail_output = m.ToolExec.never_started;
                    break :blk failed;
                };
                b.results.appendAssumeCapacity(result);
                if (result.spill_path == null) try r.session.dir.deleteFile(r.io, log.name);
                if (wait_error) |err| return err;
                // A navigation racing an already reaped child must not relabel its receipt.
                if (key.epoch != r.epoch) break;
                if (private) |files| try files.accept(tmp);
                if (handoff) |h| {
                    const receipt = try Tasks.accept(r, tmp, b, h, result, cwd);
                    if (receipt) |msg| b.results.items[b.results.items.len - 1].head_tail_output = try a.print("{s}\n[host: {s}]", .{ result.head_tail_output, msg });
                }
                b.shell = try m.context.afterTool(b.shell, result);
                b.shown = b.results.items.len;
                try r.report(Runtime.Report.tool(result, b.results.items[b.results.items.len - 1].head_tail_output));
                try r.report(.{ .tool_finished = call.call_id });
            }
            try r.pollControls();
        }

        /// Give every call of a cancelled batch a result that says what happened to it.
        fn closeCalls(r: *Runtime, a: A, b: *Batch) !void {
            b.calls = try b.facts(a, r.session.tree());
            for (b.results.items) |*tool| if (tool.cancelled and !tool.neverStarted()) {
                tool.head_tail_output = try a.print("{s}\n" ++ m.ToolExec.stopped, .{tool.head_tail_output});
            };
            for (b.planned[b.results.items.len..]) |call| b.results.appendAssumeCapacity(.{
                .call_id = call.call_id,
                .command = call.args.command,
                .description = call.args.description,
                .effective_cwd = exec.effectiveCwd(a, b.shell, call.args) catch b.shell.cwd,
                .cancelled = true,
                .head_tail_output = if (call.invalid) |text| try a.print(m.ToolExec.never_started ++ "\n{s}", .{text}) else m.ToolExec.never_started,
            });
        }

        /// Finish the live cards of a published cancel. JSONL already lists these
        /// calls in the interrupted event.
        fn showCalls(r: *Runtime, b: *const Batch) !void {
            if (!r.opts.interactive) return;
            for (b.planned[b.shown..], b.results.items[b.shown..], b.shown..) |call, tool, i| {
                if (i >= b.launched) try r.report(.{ .tool_call = call });
                try r.report(Runtime.Report.tool(tool, tool.head_tail_output));
            }
        }

        /// Answer a call that cannot run. Its intent only closes the batch.
        fn refuse(r: *Runtime, b: *Batch, call: m.Call, text: []const u8) !void {
            try r.report(.{ .tool_call = call });
            try r.session.markIntent(b.guard, .{ .call_id = call.call_id, .cwd = b.shell.cwd });
            b.results.appendAssumeCapacity(.{ .call_id = call.call_id, .effective_cwd = b.shell.cwd, .head_tail_output = text });
            b.shown = b.results.items.len;
            try r.report(Runtime.Report.tool(b.results.items[b.results.items.len - 1], text));
            try r.report(.{ .tool_finished = call.call_id });
        }

        pub fn prepare(
            r: *Runtime,
            tmp: A,
            budget: provider.segment.Budget,
            snap: m.context.WorkingSnapshot,
            tail: ?usize,
            msgs: []const provider.Message,
            sample: ?m.task.Facts,
            starts: []const m.task.Start,
            live: []const m.task.LiveNotice,
        ) !tr.Session.Request {
            const full = tail == null;
            var room = try m.Image.fit(m.Image.max_replay, snap.images);
            for (msgs) |msg| room = try m.Image.fit(room, msg.images);
            const rows = try provider.codec.rows(tmp, snap.bytes, tail);
            return r.link.prepare(tmp, budget, .{
                .instructions = r.prompt,
                .environment_notice = msgs.len != 0 and r.session.meta.environment_notice,
                .history = rows,
                .background = if (full) snap.background else &.{},
                .running = if (sample) |v| v.running else null,
                .memory = if (sample) |v| v.memory else .{},
                .starts = starts,
                .live = live,
                .blobs = try loadBlobs(r, tmp, rows, msgs),
                .messages = msgs,
                .model = r.opts.wireModel(),
                .effort = r.opts.reasoning_effort,
                .max_tokens = r.opts.max_tokens,
                .store = r.opts.store,
            });
        }

        /// The blobs that `rows` and `msgs` name. A WS continuation has no such rows.
        pub fn loadBlobs(r: *Runtime, a: A, rows: []const m.context.Row, msgs: []const provider.Message) ![]const m.context.ResolvedBlob {
            var out: std.ArrayList(m.context.ResolvedBlob) = .empty;
            var seen = std.AutoHashMap([32]u8, void).init(a);
            for (rows) |row| {
                for (row.refs()) |ref| try loadBlob(r, a, &out, &seen, ref, null);
                for (row.images orelse &.{}) |image| try loadBlob(r, a, &out, &seen, image.blob, image);
            }
            for (msgs) |msg| for (msg.images) |image| try loadBlob(r, a, &out, &seen, image.blob, image);
            return out.items;
        }

        fn loadBlob(r: *Runtime, a: A, out: *std.ArrayList(m.context.ResolvedBlob), seen: *std.AutoHashMap([32]u8, void), ref: []const u8, image: ?m.Image) !void {
            // Leave damaged refs unresolved. The codec rejects them when it builds the request.
            const h = m.BlobHash.parse(ref) catch return;
            if ((try seen.getOrPut(h.digest)).found_existing) return;
            const bytes = (if (image) |v| r.session.getImage(a, v) else r.session.getBlob(a, h)) catch |err| switch (err) {
                error.FileNotFound, error.BlobMismatch, error.FileChanged, error.NotRegular => return,
                error.OutOfMemory, error.Canceled => return err,
                else => return if (image == null) err else {},
            };
            try out.append(a, .{ .hash = h, .bytes = bytes });
        }

        /// How many bytes new images can have. A full replay sends every image in the history.
        pub fn imageRoom(r: *Runtime, a: A) !usize {
            return m.Image.fit(m.Image.max_replay, (try r.session.snapshot(a)).images);
        }

        /// Refuse images that a full replay could not carry, then store them.
        fn attach(r: *Runtime, a: A, files: []const []const u8) ![]const m.Image {
            const room = try imageRoom(r, a);
            const images = try a.alloc(m.Image, files.len);
            for (files, images) |bytes, *image| image.* = try .init(a, bytes);
            _ = try m.Image.fit(room, images);
            for (files) |bytes| _ = try r.session.putBlob(bytes);
            return images;
        }

        pub fn retryStatus(r: *Runtime, attempt: u8, max: u8, ms: u32, f: provider.segment.Failure) !void {
            var reason_buf: [provider.segment.Failure.description_limit]u8 = undefined;
            const reason = try f.describe(&reason_buf, false);
            const msg = try std.fmt.bufPrint(&r.retry_buf, "retry {d}/{d} in {d}ms ({s})", .{ attempt, max, ms, reason });
            try r.set(.{ .working = .{ .msg = msg } });
            try r.report(.{ .retrying = .{
                .epoch = r.epoch,
                .attempt = attempt,
                .max_attempts = max,
                .wait_ms = ms,
                .reason = reason,
            } });
        }

        pub fn reportCommit(r: *Runtime, result: Store.Commit) !void {
            r.budget = result.budget.configured(r.opts.context_window, r.opts.context_budget);
            if (r.active_turn) |*at| {
                at.last_published_head = result.head;
                Feedback.onCommit(r, at.turn_seq, result.head);
            }
            if (result.edit) |summary| {
                r.link.reset();
                try r.report(.{ .context_edited = summary });
            }
            var buf: [256]u8 = undefined;
            if (result.diagnostic) |why| try r.report(.{ .diagnostic = m.feedback.rejection(&buf, why) });
            try r.report(.{ .budget = r.budget });
            try r.report(.{ .published = result.head });
            if (r.capture.active) r.capture.head = result.head;
        }

        /// Publish what a cancel before the end of a response leaves: the staged
        /// messages and the public text so far. Calls in it never started.
        fn keepInterrupted(r: *Runtime, a: A, b: *Batch, nodes: *std.ArrayList(m.NodeKind), carried: usize, partial: ?m.ModelTurn) !void {
            const turn: m.ModelTurn = partial orelse .{
                .model = r.opts.model,
                .provider = r.opts.provider_name,
                .effort = std.meta.stringToEnum(m.Effort, r.opts.reasoning_effort).?,
            };
            const blank = m.isBlank(turn.assistant_text);
            if (blank and nodes.items.len == 0) return;
            const calls = try b.facts(a, r.session.tree());
            try nodes.append(a, .{ .model_turn = .{
                .status = .interrupted,
                .assistant_text = if (blank) "(no answer yet)" else turn.assistant_text,
                .model = turn.model,
                .provider = turn.provider,
                .effort = turn.effort,
                .route_key = turn.route_key,
                .effective_prompt_hash = turn.effective_prompt_hash,
                .run_purpose = turn.run_purpose,
                .served_model = turn.served_model,
                .system_fingerprint = turn.system_fingerprint,
                .profile_hash = turn.profile_hash,
            } });
            const committed = try r.session.commit(b.guard, nodes.items, Io.Clock.real.now(r.io).toMilliseconds());
            b.calls = calls;
            if (carried != 0) r.unsent.clear();
            r.target.?.head = committed.head;
            if (r.opts.interactive) {
                if (!blank) b.interrupted = turn.assistant_text;
                try r.report(.rollback);
            }
            try reportCommit(r, committed);
        }

        fn loop(r: *Runtime, origin: Store.Origin, prompt: ?[]const u8, files: []const []const u8) !void {
            var ended = false;
            defer endTurn(r, &ended); // also covers returns before a batch exists
            if (!r.session.usable) return error.ReopenRequired;
            if (r.session.unknown() or r.session.meta.intents.len != 0) return error.EffectsUnknown;
            const first_node = r.session.tree().nodes.len;
            var summary: m.TurnSummary = .{};
            var original = if (m.isBlank(prompt orelse "")) null else prompt;
            var new_outputs: usize = 0;
            var worked = false; // whether any call was not refused
            var refusals: u8 = 0; // consecutive responses that have only invalid calls
            var start_mem = std.heap.ArenaAllocator.init(r.gpa);
            defer start_mem.deinit();
            var starts: []const m.task.Start = &.{};
            var finishing = false;
            if (r.opts.link.key.len == 0) {
                try r.set(.{ .blocked = .{ .kind = .auth, .msg = r.opts.missing_credential } });
                return error.MissingCredential;
            }
            if (r.held and original != null) {
                if (files.len != 0) return error.SteeringTextOnly;
                try r.post(.{ .steer = original.? });
                original = null;
            }
            var current = origin;
            const start = Io.Clock.awake.now(r.io);
            while (true) {
                var ar = std.heap.ArenaAllocator.init(r.gpa);
                defer ar.deinit();
                const a = ar.allocator();
                // Settlement resets the transport prefix, not the logical need for a
                // tool continuation (which may still owe a debit or a pause).
                while (true) {
                    _ = try r.drainBackground();
                    if (r.session.unknown()) return error.EffectsUnknown;
                    try r.pollControls();
                    if (Controls.takeTarget(r)) |nav| {
                        try Controls.reconcileTo(r, nav, null);
                        return error.Reconciled;
                    }
                    r.drainFiles();
                    try r.drainReceipts();
                    if (!r.mail().work) break;
                }
                if (r.held or r.exiting.load(.acquire)) return;
                // The last queued input can be recalled between commit and this Guard.
                if (finishing and r.steered == 0) return finish(r, a, summary, &ended);
                if (original != null or r.steered != 0) {
                    current = .human;
                } else if (current == .human and new_outputs == 0) return;
                if (current == .background) {
                    var pause_buf: [64]u8 = undefined;
                    if (r.pauseReason(&pause_buf)) |why| {
                        Tasks.disarm(r);
                        if (new_outputs != 0) {
                            r.link.reset(); // Last outputs are durable but absent from the WS prefix.
                            try r.set(.{ .blocked = .{ .kind = .question, .msg = why } });
                        }
                        return;
                    }
                    if (new_outputs == 0 and !r.canAutoWake()) return;
                }
                try Accounting.beforeSend(r);
                const images = if (original != null and files.len != 0) try attach(r, a, files) else &.{};
                var g = try r.session.begin(a, current);
                r.pending_wake = null; // This snapshot includes all settled results, regardless of origin.
                defer r.session.releaseGuard(g);
                // Restore an abandoned draft only when no effect needs evidence.
                errdefer if (r.session.usable and r.session.active and r.session.meta.epoch == g.epoch and r.session.meta.intents.len == 0) {
                    _ = r.session.selectHead(r.session.meta.branch, r.session.meta.head, null) catch {
                        r.session.usable = false;
                    };
                };
                try Files.startFiles(r);
                if (r.session.meta.status != .working) try r.set(.{ .working = .{} });
                g.soft_budget = r.opts.context_budget;
                const snap = g.snapshot;
                var batch: Batch = .{ .guard = g, .shell = snap.shell, .first_node = first_node, .starts = starts };
                r.planning = &batch.plan;
                defer {
                    batch.plan.discard(&r.slots);
                    r.planning = null;
                    Tasks.refreshTasks(r);
                }
                var next = false; // only falling off this body continues the turn
                defer if (!next) endTurn(r, &ended);
                var nodes: std.ArrayList(m.NodeKind) = .empty;
                var msgs: std.ArrayList(provider.Message) = .empty;
                // Only a human message carries them. A background wake-up leaves them waiting.
                if (original != null or r.steered != 0) for (r.unsent.results.items) |tool| {
                    try msgs.append(a, .{ .text = try m.context.userCommand(a, tool) });
                    try nodes.append(a, .{ .user_message = .{ .text = "", .shell = tool } });
                };
                const carried = nodes.items.len;
                if (original) |v| {
                    try msgs.append(a, .{ .text = v, .images = images });
                    try nodes.append(a, .{ .user_message = .{ .text = v, .images = images } });
                    original = null;
                }
                for (r.steering[0..r.steered]) |v| {
                    const msg = try a.dupe(u8, v.text);
                    try msgs.append(a, .{ .text = msg });
                    try nodes.append(a, .{ .user_message = .{ .text = msg, .source = .steer } });
                }
                if (msgs.items.len != 0) nodes.items[0].user_message.environment_notice = r.session.meta.environment_notice;
                Controls.dropSteering(r);
                Controls.publishSteering(r, false);
                try r.report(.{ .steering_count = 0 });
                for (msgs.items[carried..]) |msg| try r.report(if (msg.images.len == 0) .{ .user = msg.text } else .{ .user_images = .{ .text = msg.text, .images = msg.images } });
                var budget = try r.link.budget(msgs.items.len != 0, r.opts.wireModel(), r.currentPromptHash());
                const live = try Tasks.archiveNotices(r, a);
                const sample: ?m.task.Facts = if (!r.opts.canTask()) null else if (starts.len != 0) starts[0].facts else Tasks.backgroundFacts(r);
                var ticket = r.fence.issue();

                while (true) {
                    try ticket.check();
                    try Accounting.beforeSend(r);
                    var attempt_ar = std.heap.ArenaAllocator.init(r.gpa);
                    defer attempt_ar.deinit();
                    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
                    const tmp = attempt_ar.allocator();
                    const full = r.link.prefix(budget) == null;
                    const frozen = r.freezeProvenance();
                    const request = try prepare(r, tmp, budget, snap, if (full) null else new_outputs, msgs.items, sample, starts, live);
                    try budget.issue(r.link.opts.policy);
                    try r.report(.{ .connecting = @tagName(budget.wire) });
                    if (budget.used > 1) try r.set(.{ .working = .{} });
                    var job: ModelJob = .{ .pub_ = .{ .rt = r, .key = key }, .request = request, .t = ticket };
                    {
                        var f = try r.io.concurrent(ModelJob.run, .{&job});
                        defer charge(r, &job, &frozen);
                        _ = try wait(r, key, .model, &f);
                    }
                    try r.observeLimits(false);
                    // Observe the joined stream, not a (possibly dropped) preview. Both
                    // complete and sealed-only plans live until this attempt is released.
                    batch.planned = if (job.out) |*out| switch (out.*) {
                        .complete => |*v| v.model.tool_calls,
                        .failed => |failure| failure.partial.tool_calls,
                    } else |_| &.{};
                    // Keep ownership of the target until publication succeeds. On failure
                    // the ordinary Guard cleanup and run error path still own it.
                    const completed = if (job.out) |out| out == .complete else |_| false;
                    if (r.target) |nav| if (nav.action != .cancel or !completed) {
                        if (nav.action == .cancel) try keepInterrupted(r, a, &batch, &nodes, carried, if (job.out) |out| out.failed.partial else |_| null);
                        return Controls.reconcileTo(r, Controls.takeTarget(r).?, &batch);
                    };
                    if (r.link.last_wire) |wire| try r.report(.{ .link_state = .{ .name = @tagName(wire), .seq = r.link.segment_seq } });
                    switch (try job.out) {
                        .failed => |failure| {
                            // Earlier batches are committed. Only this response's effects can block replay.
                            const effect = r.session.meta.intents.len != 0 or batch.results.items.len != 0;
                            const d = r.link.afterFailure(&budget, failure.why, effect);
                            const left = Accounting.retryLeft(r);
                            r.retry_expired = (d == .retry or d == .too_long) and left == 0;
                            decide: switch (if (r.retry_expired) .stop else d) {
                                .canceled => return error.Canceled,
                                .stop, .incomplete, .too_long => {
                                    var why = failure.why;
                                    why.too_long = d == .too_long;
                                    r.provider_error = try why.describe(&r.retry_buf, full and snap.background.len != 0);
                                    // A model without image input refuses every replay of the image.
                                    // A WS continuation sends only new messages, and a refused handshake sends none.
                                    if (!failure.why.handshake and (images.len != 0 or (full and snap.images.len != 0))) switch (failure.why.status) {
                                        400, 413, 415, 422 => {
                                            const hint = "; rewind before it or start fresh";
                                            const end = r.provider_error.?.len + hint.len;
                                            @memcpy(r.retry_buf[end - hint.len .. end], hint);
                                            r.provider_error = r.retry_buf[0..end];
                                        },
                                        else => {},
                                    };
                                    if (failure.why.partial or d == .incomplete) {
                                        try nodes.append(a, .{ .model_turn = failure.partial });
                                        // The projection drops these messages. The next one carries the results.
                                        try reportCommit(r, try r.session.commit(g, nodes.items[carried..], Io.Clock.real.now(r.io).toMilliseconds()));
                                        const dropped_after_tool = worked and failure.why.partial and
                                            (failure.why.kind == .drop or failure.why.kind == .closed);
                                        const incomplete_stop: m.StopReason = if (r.retry_expired) .timeout else if (dropped_after_tool) .stream_dropped_after_tool else .@"error";
                                        if (r.active_turn) |*at| at.incomplete_reason = incomplete_stop;
                                        try r.report(.{ .turn_incomplete = .{
                                            .text = failure.partial.assistant_text,
                                            .reasoning = failure.partial.reasoning_summary,
                                            .calls = failure.partial.tool_calls,
                                            .reason = r.provider_error.?,
                                            .stop_reason = incomplete_stop,
                                        } });
                                    }
                                    return error.ProviderFailed;
                                },
                                .retry => |ms| {
                                    batch.planned = &.{};
                                    if (failure.why.partial) try r.report(.rollback);
                                    ticket = r.fence.issue();
                                    try retryStatus(r, budget.used + 1, r.link.opts.policy.max_attempts, @min(ms, left), failure.why);
                                    const retry_key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
                                    var waiter = try r.io.concurrent(timer, .{ Publish{ .rt = r, .key = retry_key }, ticket, @min(ms, Accounting.retryLeft(r)) });
                                    const wake = try wait(r, retry_key, .timer, &waiter);
                                    if (r.target) |nav| {
                                        if (nav.action == .cancel) try keepInterrupted(r, a, &batch, &nodes, carried, null);
                                        return Controls.reconcileTo(r, Controls.takeTarget(r).?, &batch);
                                    }
                                    if (!r.link.opts.policy.enabled) return error.RetryDisabled;
                                    ticket = wake orelse return error.Canceled;
                                    if (Accounting.retryLeft(r) != 0) continue;
                                    r.retry_expired = true;
                                    continue :decide .stop;
                                },
                            }
                        },
                        .complete => |v| {
                            for (v.blobs) |blob| {
                                const hash = try r.session.putBlob(blob.bytes);
                                if (!hash.eql(blob.hash)) return error.BlobMismatch;
                            }
                            var recorded = v.model;
                            recorded.usage.elapsed_s = @intCast(@divTrunc(@max(0, start.durationTo(Io.Clock.awake.now(r.io)).toMilliseconds()), 1000));
                            recorded.usage.capacity = r.opts.context_window;
                            if (recorded.reasoning_summary.len != 0) try r.report(.{ .reasoning_done = recorded.reasoning_summary });
                            try nodes.append(a, .{ .model_turn = recorded });
                            try dispatch(r, a, &batch, key, recorded.usage);
                            g = batch.guard;
                            if (r.target) |nav| {
                                if (nav.action != .cancel) return Controls.reconcileTo(r, Controls.takeTarget(r).?, &batch);
                                // A cancelled batch is published like any other, except
                                // for its context edits and staged background tasks.
                                try closeCalls(r, a, &batch);
                                g.cancelled = true;
                            }
                            for (batch.results.items) |result| try nodes.append(a, .{ .tool_exec = result });
                            if (!g.cancelled) g.background = try batch.plan.delta(a, &r.slots);
                            try r.queue.reserve(r.io, r.gpa, g.background.new.len);
                            _ = start_mem.reset(.retain_capacity);
                            const sa = start_mem.allocator();
                            const next_starts = try sa.alloc(m.task.Start, g.background.new.len);
                            for (next_starts, g.background.new) |*dst, reg| dst.* = .{ .id = try sa.dupe(u8, reg.id) };
                            starts = next_starts;
                            g.reset_auto = current == .human and msgs.items.len != 0 and !g.cancelled;
                            g.limits = Accounting.limitView(r, r.costs());
                            for (std.enums.values(m.LimitKind)) |kind| {
                                if (r.opts.limits.hard or r.limit_state.get(kind).noticed) g.limits.announce.remove(kind);
                            }
                            const committed = r.session.commit(g, nodes.items, Io.Clock.real.now(r.io).toMilliseconds()) catch |err| {
                                if (r.session.usable and r.session.active) _ = try r.session.selectHead(r.session.meta.branch, g.pre_head, .{ .guard = g, .results = batch.results.items[0 .. r.session.meta.intents.len + g.moves] });
                                return err;
                            };
                            if (carried != 0) r.unsent.clear();
                            if (committed.reset_auto) r.armed = r.opts.canTask();
                            if (!g.cancelled) Tasks.activate(r, &batch.plan, committed.head);
                            try Tasks.acknowledge(r, g.background.new, next_starts);
                            if (committed.notice_sealed) {
                                var notices = g.limits.announce.iterator();
                                while (notices.next()) |kind| r.limit_state.getPtr(kind).noticed = true;
                                if (r.limit_hit) |prior| g.limits.announce.insert(prior);
                                r.limit_hit = Accounting.strongest(g.limits.announce);
                            }
                            try r.observeLimits(false);
                            // Cards come before their publication, but a failing frontend
                            // must not leave the runtime behind the committed head.
                            const cards: anyerror!void = if (g.cancelled) showCalls(r, &batch) else {};
                            try reportCommit(r, committed);
                            try cards;
                            if (g.background.new.len != 0) try r.report(.{ .bg_count = r.session.meta.pending_bg.len });
                            for (batch.results.items) |result| summary.include(result);
                            if (!std.mem.eql(u8, batch.shell.cwd, snap.shell.cwd)) try r.report(.{ .cwd = batch.shell.cwd });
                            if (v.model.assistant_text.len != 0) try r.report(.{ .answer = v.model.assistant_text });
                            if (v.picture) r.report(.{ .diagnostic = m.feedback.picture_omitted }) catch {}; // never stops the turn
                            if (g.cancelled) {
                                r.target.?.head = committed.head;
                                return Controls.reconcileTo(r, Controls.takeTarget(r).?, &batch);
                            }
                            new_outputs = v.model.tool_calls.len;
                            var invalid: usize = 0;
                            for (v.model.tool_calls) |call| invalid += @intFromBool(call.invalid != null);
                            // The provider's own copy still has the broken call. Replay ours.
                            if (invalid != 0) r.link.reset();
                            worked = worked or invalid != new_outputs;
                            refusals = if (invalid != 0 and invalid == new_outputs) refusals + 1 else 0;
                            if (refusals == max_refusals) {
                                r.provider_error = std.fmt.comptimePrint("InvalidToolCalls: {d} consecutive responses had only invalid tool calls", .{max_refusals});
                                return error.ProviderFailed;
                            }
                            finishing = new_outputs == 0;
                            if (finishing and r.steered == 0) return finish(r, a, summary, &ended);
                            break;
                        },
                    }
                }
                next = true;
            }
        }

        fn finish(r: *Runtime, a: A, summary: m.TurnSummary, ended: *bool) !void {
            var msg = try m.feedback.failureSummary(a, summary);
            var pause_buf: [64]u8 = undefined;
            if (r.pauseReason(&pause_buf)) |why| {
                Tasks.disarm(r);
                msg = if (msg) |issues| try a.print("{s} · {s}", .{ why, issues }) else why;
            }
            try r.session.setStatus(.done);
            r.emitTurnEnd(.done);
            if (r.active_turn) |at| {
                r.active_turn = null;
                Feedback.abandonPending(r, at.turn_seq, "no_publication");
            }
            // The TUI can act on done before this worker runs its cleanup defers.
            endTurn(r, ended);
            try r.report(.{ .status = .{ .done = .{ .msg = msg } } });
        }

        pub fn run(r: *Runtime, origin: Store.Origin, prompt: ?[]const u8) !void {
            return runWithImages(r, origin, prompt, &.{});
        }

        fn closeTurn(r: *Runtime, stop_reason: m.StopReason, unbound_reason: []const u8) void {
            r.emitTurnEnd(stop_reason);
            if (r.active_turn) |at| {
                r.active_turn = null;
                Feedback.abandonPending(r, at.turn_seq, unbound_reason);
            }
        }

        /// `files` holds the bytes of the images that belong to `prompt`.
        pub fn runWithImages(r: *Runtime, origin: Store.Origin, prompt: ?[]const u8, files: []const []const u8) !void {
            std.debug.assert(origin == .human or prompt == null);
            if (!r.capture.active) try Files.retireFiles(r);
            defer if (r.opts.interactive) r.closeFiles();
            r.provider_error = null;
            r.stop.store(false, .release);
            defer if (r.session.unknown() or !r.session.usable or r.exiting.load(.acquire)) r.clearInputs();
            r.turn_seq += 1;
            r.active_turn = .{
                .turn_seq = r.turn_seq,
                .origin = if (origin == .background) .auto else .human,
                .start_head = r.session.meta.head,
                .first_node = r.session.tree().nodes.len,
                .prompt_preview = if (m.isBlank(prompt orelse "")) null else prompt,
            };
            defer closeTurn(r, .@"error", "turn_failed");
            loop(r, origin, prompt, files) catch |err| {
                Tasks.disarm(r);
                const incomplete_reason = if (r.active_turn) |at| at.incomplete_reason else null;
                const stop_reason: m.StopReason = switch (err) {
                    error.LimitReached => switch (r.limit_hit.?) {
                        .turns => .turn_limit,
                        .cost => .cost_limit,
                        .time => .timeout,
                    },
                    error.Reconciled, error.Canceled => .cancelled,
                    error.ProviderFailed => if (r.retry_expired) .timeout else incomplete_reason orelse .@"error",
                    else => .@"error",
                };
                const unbound_reason: []const u8 = switch (err) {
                    error.LimitReached => "limit_reached",
                    error.Reconciled, error.Canceled => "cancelled",
                    else => "turn_failed",
                };
                closeTurn(r, stop_reason, unbound_reason);
                if (err == error.LimitReached) {
                    r.clearInputs();
                    _ = try r.drainBackground();
                    var buf: [24]u8 = undefined;
                    const msg = switch (r.limit_hit.?) {
                        .turns => try std.fmt.bufPrint(&r.retry_buf, "turn_limit: {d} reached", .{r.opts.limits.max_turns.?}),
                        .cost => if (r.costs().total == null) "cost unknown" else try std.fmt.bufPrint(&r.retry_buf, "cost_limit: {s} reached", .{m.feedback.dollars(&buf, r.opts.limits.max_cost_microusd)}),
                        .time => "timeout",
                    };
                    try r.set(.{ .blocked = .{ .kind = .limit, .msg = msg } });
                    return err;
                }
                if (err == error.MissingCredential or !r.session.usable) {
                    r.clearInputs();
                    try r.report(.{ .steering_count = 0 });
                }
                if (err == error.EffectsUnknown) r.clearInputs();
                if (err == error.MissingCredential or err == error.EffectsUnknown) return err;
                if (err == error.Reconciled) {
                    _ = try r.drainBackground();
                    return error.Canceled;
                }
                if (Controls.takeTarget(r)) |v| r.gpa.free(v.branch);
                r.link.reset();
                if (!r.session.usable) return err;
                if (!r.session.active) _ = try r.drainBackground();
                r.provider_error = switch (err) {
                    error.PrivateHistoryMismatch => "PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh",
                    error.ImageUnavailable => "ImageUnavailable: an image in this session is missing or damaged; rewind before it or start fresh",
                    error.TooManyImageBytes => "TooManyImageBytes: the images in this session would pass 16 MiB; rewind or drop an earlier image",
                    else => r.provider_error,
                };
                try r.set(.{ .@"error" = .{ .msg = r.provider_error orelse @errorName(err) } });
                return err;
            };
            const exiting = r.exiting.load(.acquire);
            closeTurn(r, if (exiting) .cancelled else .done, if (exiting) "cancelled" else "no_publication");
            _ = try r.drainBackground();
        }

        fn endTurn(r: *Runtime, ended: *bool) void {
            if (ended.*) return;
            ended.* = true;
            if (r.observer.ended) |f| f(r.observer.ptr.?);
        }
    };
}
