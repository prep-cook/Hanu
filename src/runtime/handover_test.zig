//! Exercise the same mailbox and owner used by interactive callers, without a terminal.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const m = @import("hanu_model");
const exec = @import("hanu_exec");
const Runtime = @import("engine.zig");
const Turn = @import("turn.zig").Turn(Runtime);
const Controls = @import("controls.zig").Controls(Runtime);
const Tasks = @import("tasks.zig").Tasks(Runtime);
const Scenario = enum { during_spawn, stale, before, after, silent, noisy, cancel_first, cancel_before, cancel_after, rollback, timeout, spill, cut, max_cut, fault, siblings, cancel_sibling, stop };
const Trace = struct {
    r: *Runtime,
    scenario: Scenario,
    token: ?Runtime.MoveToken = null,
    batch: *Runtime.Batch = undefined,
    claims: usize = 0,
    summaries: usize = 0,
    inode: ?u64 = null,
    probe: ?exec.Boundary = null,
    announced: usize = 0,

    fn spawned(ptr: *anyopaque, info: Runtime.Movable) !void {
        const self: *Trace = @ptrCast(@alignCast(ptr));
        if (self.scenario == .siblings and info.token.ordinal != 2) return;
        if (self.scenario == .cancel_sibling and info.token.ordinal == 2) {
            try self.r.moveToBackground(self.token.?); // stale first sibling
            return self.r.post(.cancel);
        }
        self.token = info.token;
        self.announced += 1;
        switch (self.scenario) {
            .during_spawn, .spill, .cut, .max_cut, .fault, .noisy, .siblings => return,
            .stale => {
                var token = info.token;
                token.ordinal += 1;
                try self.r.moveToBackground(token);
                token = info.token;
                token.key.attempt += 1;
                return self.r.moveToBackground(token);
            },
            .cancel_first => try self.r.post(.cancel),
            else => {},
        }
        try self.r.moveToBackground(info.token);
        try self.r.moveToBackground(info.token);
    }

    fn report(ptr: *anyopaque, event: Runtime.Report) !void {
        const self: *Trace = @ptrCast(@alignCast(ptr));
        if (self.scenario == .siblings and event == .tool_finished and std.mem.eql(u8, event.tool_finished, "first")) {
            // An already admitted watch must survive the move even at max_tasks=1.
            var buf: [64]u8 = undefined;
            const batch = self.batch;
            const watch: m.task.Op = .{ .op = .watch, .id = try std.fmt.bufPrint(&buf, "bg-{d}-1-1", .{@backingInt(batch.guard.epoch)}), .command = "true", .timeout_s = 5 };
            try batch.plan.reserved.append(t.allocator, try self.r.slots.add(&self.r.session, watch, batch.shell, batch.shell.cwd));
        }
        if (event == .tool_summary) {
            self.summaries += 1;
            if (event.tool_summary.task_id != null) try t.expect(!event.tool_summary.failed);
        }
        if (event != .tool_preview or !std.mem.eql(u8, event.tool_preview.id, "move")) return;
        const min: usize = switch (self.scenario) {
            .cut, .max_cut, .spill, .fault, .noisy => 65536,
            .siblings => 3,
            else => return,
        };
        if (event.tool_preview.total >= min) try self.r.moveToBackground(self.token.?);
    }

    fn barrier(ptr: *anyopaque, stage: Runtime.MoveStage, token: Runtime.MoveToken, boundary: ?exec.Boundary) !void {
        const self: *Trace = @ptrCast(@alignCast(ptr));
        const dir = self.r.session.dir;
        if (stage == .spawning) {
            if (self.scenario == .during_spawn) try self.r.moveToBackground(token);
            return;
        }
        self.probe = boundary;
        if (stage == .claimed) self.claims += 1;
        if ((stage == .claiming and self.scenario == .before) or (stage == .claimed and self.scenario == .after)) {
            try dir.writeFile(t.io, .{ .sub_path = "go", .data = "" });
            for (0..5000) |_| {
                if (try boundary.?.exited()) return;
                try Io.sleep(t.io, .fromMilliseconds(1), .awake);
            }
            return error.NoExit;
        }
        if (stage == .claiming and self.scenario == .cancel_before) try self.r.post(.cancel);
        if (stage != .claimed) return;
        switch (self.scenario) {
            .cancel_after, .rollback => {
                try self.r.post(.cancel);
                if (self.scenario == .rollback) return error.TestRollback;
            },
            .cut, .max_cut, .fault, .spill => {
                var buf: [128]u8 = undefined;
                const name = try std.fmt.bufPrint(&buf, "artifacts/{d}-{s}.log", .{ @backingInt(self.r.session.meta.epoch), m.BlobHash.of("move").hex() });
                const stat = try dir.statFile(t.io, name, .{});
                self.inode = stat.inode;
                if (self.scenario == .max_cut) try t.expectEqual(12345, stat.size);
                if (self.scenario == .fault) try dir.deleteFile(t.io, name);
            },
            else => {},
        }
    }
};

fn run(which: Scenario) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r: Runtime = undefined;
    var trace: Trace = .{ .r = &r, .scenario = which };
    r = try Runtime.init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{ .link = .{ .url = "http://fixture.invalid", .key = "" }, .model = "fixture", .session_id = "local", .identity = .{ .role = .advisor }, .interactive = true, .background = .{ .max_tasks = 1, .archive_max = if (which == .max_cut) 12345 else 1 << 30, .archive_total = if (which == .cut) 12345 else 1 << 30 } }, false, .{ .ptr = &trace, .movable = Trace.spawned, .receive = Trace.report });
    defer r.deinit();
    r.move_probe = Trace.barrier;
    const wait = "while [[ ! -e go ]]; do sleep .01; done; ";
    const cmd = switch (which) {
        .during_spawn, .stale => "sleep .05; exit 7",
        .noisy => "while [[ ! -e go ]]; do printf '%1024s' x; done; printf end",
        .timeout, .cancel_before, .cancel_first, .rollback, .stop => "sleep 20",
        .silent => "exec >&- 2>&-; " ++ wait ++ "exit 7",
        .cut, .max_cut, .spill, .fault => "printf '%65536s' x; " ++ wait ++ "printf tail",
        .siblings => "printf bad >\"$HANU_CONTEXT_FILE\"; printf bad >\"$HANU_TODO_FILE\"; printf pre; " ++ wait ++ "printf late >\"$HANU_CONTEXT_FILE\"; printf late >\"$HANU_TODO_FILE\"; export BAD=1; printf post",
        else => wait ++ "exit 7",
    };
    const call: m.Call = .{ .call_id = "move", .args = .{ .command = try a.print("echo $$ >> counter; {s}", .{cmd}), .timeout_s = if (which == .timeout) 1 else 5 } };
    var calls = [_]m.Call{ .{ .call_id = "first", .args = .{ .command = "echo '{\"kind\":\"note\",\"text\":\"kept\"}' >\"$HANU_CONTEXT_FILE\"; echo kept >\"$HANU_TODO_FILE\"" } }, call, .{ .call_id = "last", .args = .{ .command = "cat \"$HANU_TODO_FILE\"; cat \"$HANU_CONTEXT_FILE\"; touch go" } } };
    if (which == .cancel_sibling) calls[2].args.command = "sleep 10";
    const guard = try r.session.begin(a, .human);
    defer r.session.releaseGuard(guard);
    var batch: Runtime.Batch = .{ .guard = guard, .shell = guard.snapshot.shell, .planned = if (which == .siblings) &calls else if (which == .cancel_sibling) calls[1..] else calls[1..2] };
    defer batch.plan.discard(&r.slots);
    trace.batch = &batch;
    try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
    try t.expectEqual(1, trace.announced);
    const tool = batch.results.items[if (which == .siblings) 1 else 0];
    const moved = switch (which) {
        .during_spawn, .stale, .before, .cancel_first, .cancel_before, .rollback => false,
        else => true,
    };
    try t.expectEqual(moved, tool.task_id != null);
    try t.expectEqual(@as(usize, @intFromBool(moved or which == .rollback)), trace.claims);
    try t.expectEqual(@as(usize, @intFromBool(moved)), r.session.meta.pending_bg.len);
    if (!moved) {
        if (which == .cancel_first or which == .cancel_before or which == .rollback) try t.expect(tool.cancelled) else try t.expectEqual(7, tool.exit_code.?);
        if (which == .before) {
            try t.expectError(error.WaitObservationFailed, trace.probe.?.exited());
            try t.expectEqual(1, std.mem.count(u8, try tmp.dir.readFileAlloc(t.io, "counter", a, .unlimited), "\n"));
            try t.expectEqual(1, trace.summaries);
        }
        try t.expectEqual(0, r.slots.order.items.len);
        try t.expectEqual(1, r.session.nodes.items.len);
        return;
    }
    try t.expect(tool.next_shell == null and tool.exit_code == null and tool.spill_path == null);
    const id = tool.task_id.?;
    try t.expect(std.mem.endsWith(u8, tool.head_tail_output, try a.print("moved to background by the user, task ID {s}", .{id})));
    try t.expect(!try r.drainBackground());
    if (which == .stop) {
        try Tasks.backgroundCommand(&r, .{ .cancel = try m.task.Id.parse(id) });
        try t.expect(r.session.meta.pending_bg[0].cancel_requested);
    }
    try t.expectError(error.TaskLimit, r.slots.add(&r.session, .{ .op = .watch, .id = "bg-1-1-1", .command = "true", .timeout_s = 1 }, batch.shell, batch.shell.cwd));
    if (which == .cancel_after or which == .cancel_sibling) {
        if (which == .cancel_sibling) try t.expect(batch.results.items[1].cancelled);
        try t.expectError(error.Reconciled, Controls.reconcileTo(&r, Controls.takeTarget(&r).?, &batch));
        try t.expectEqual(1, r.taskWindow(0).running);
    } else {
        try t.expectEqual(batch.planned.len, trace.summaries);
        var nodes: std.ArrayList(m.NodeKind) = .empty;
        try nodes.append(a, .{ .model_turn = .{ .tool_calls = batch.planned } });
        for (batch.results.items) |result| try nodes.append(a, .{ .tool_exec = result });
        if (which == .siblings) {
            try t.expect(std.mem.startsWith(u8, batch.results.items[2].head_tail_output, "kept\n{\"kind\":\"note\""));
            batch.guard.background = try batch.plan.delta(a, &r.slots);
            try r.queue.reserve(t.io, t.allocator, 1);
        }
        const commit = try r.session.commit(batch.guard, nodes.items, 1);
        Tasks.activate(&r, &batch.plan, commit.head);
        const snapshot = try r.session.snapshot(a);
        try t.expectEqual(1, std.mem.count(u8, snapshot.bytes, "result=handed_to_background"));
    }
    if (which != .timeout and which != .stop) try tmp.dir.writeFile(t.io, .{ .sub_path = "go", .data = "" });
    for (0..8000) |_| {
        _ = try r.drainBackground();
        if (r.session.meta.pending_bg.len == 0) break;
        try Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(0, r.session.meta.pending_bg.len);
    try t.expect(!try r.drainBackground());
    try t.expectEqual(0, r.live_saved.load(.acquire));
    try t.expectError(error.WaitObservationFailed, trace.probe.?.exited());
    const snapshot = try r.session.snapshot(a);
    var found: usize = 0;
    for (snapshot.background) |result| {
        if (!std.mem.eql(u8, id, result.id)) continue;
        found += 1;
        switch (which) {
            .timeout => try t.expectEqual(.timeout, result.status),
            .stop => try t.expectEqual(.cancelled, result.status),
            .after, .silent, .cancel_after, .cancel_sibling => try t.expectEqual(7, result.exit_code.?),
            .fault => try t.expect(result.log_incomplete and result.archive_error != null and result.archive == null and result.observed_bytes == 65540),
            .cut, .max_cut, .spill => {
                const path = result.archive.?;
                try t.expectEqual(trace.inode.?, (try tmp.dir.statFile(t.io, path, .{})).inode);
                try t.expectEqual(65540, result.observed_bytes);
                const bytes = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
                if (which != .spill) {
                    try t.expectEqual(12345, bytes.len);
                    try t.expectEqual(12345, result.cut_offset.?);
                    try t.expectEqual(if (which == .cut) m.task.Cut.archive_total else .archive_max, result.cut.?);
                } else {
                    try t.expectEqual(65540, bytes.len);
                    try t.expectEqualStrings("xtail", bytes[65535..]);
                }
            },
            .siblings => {
                try t.expectEqualStrings("prepost", try tmp.dir.readFileAlloc(t.io, result.archive.?, a, .unlimited));
                try t.expectEqualStrings("kept\n", try r.session.working.readFileAlloc(t.io, "todo.md", a, .unlimited));
                try t.expectEqual(0, snapshot.shell.env_delta.len);
            },
            .noisy => try t.expect(result.saved_bytes == result.observed_bytes and result.observed_bytes > 65536),
            else => unreachable,
        }
    }
    try t.expectEqual(1, found);
    // Settlement releases the adopted generation for ordinary admission.
    try t.expectEqual(0, try r.slots.add(&r.session, .{ .op = .watch, .id = "bg-1-1-1", .command = "true", .timeout_s = 1 }, batch.shell, batch.shell.cwd));
    if (which != .stop) try t.expectEqual(1, std.mem.count(u8, try tmp.dir.readFileAlloc(t.io, "counter", a, .unlimited), "\n"));
}

test "handover: ignore key during spawn, stale token and key after cancel" {
    try run(.during_spawn);
    try run(.stale);
    try run(.cancel_first);
}
test "handover: finish just before claim versus after claim before activation" {
    try run(.before);
    try run(.after);
}
test "handover: cancel before claim, while publishing and on rollback" {
    try run(.cancel_before);
    try run(.cancel_after);
    try run(.cancel_sibling);
    try run(.rollback);
}
test "handover: silent EOF, sustained output, group cancellation and timeout" {
    try run(.silent);
    try run(.noisy);
    try run(.stop);
    try run(.timeout);
}
test "handover: pinned spill, budget cut and failed identity still drain" {
    try run(.spill);
    try run(.cut);
    try run(.max_cut);
    try run(.fault);
}
test "handover: private drafts, immediate next sibling and already admitted watch" {
    try run(.siblings);
}
