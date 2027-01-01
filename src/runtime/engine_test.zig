//! Runtime whitebox tests. This file is only mounted by the test root.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const ledger = @import("ledger.zig");
const provider = @import("hanu_provider");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Mail = @import("queue.zig");
const project_instructions = @import("project_instructions.zig");
const tr = provider.transport;
const Io = std.Io;
const A = std.mem.Allocator;
const Runtime = @import("engine.zig");
const Turn = @import("turn.zig").Turn(Runtime);
const Tasks = @import("tasks.zig").Tasks(Runtime);
const Controls = @import("controls.zig").Controls(Runtime);
const Accounting = @import("accounting.zig").Accounting(Runtime);
const Files = @import("files.zig").Files(Runtime);
const ChildEnv = bg.ChildEnv;
const init = Runtime.init;
const Options = Runtime.Options;
const Command = Runtime.Command;
const control = Runtime.control;
const Observer = Runtime.Observer;
const Batch = Runtime.Batch;
const Report = Runtime.Report;
const TaskView = Runtime.TaskView;
const TaskViews = Runtime.TaskViews;
const SteeringView = Runtime.SteeringView;
const HandoffRun = Runtime.HandoffRun;
const WakeHint = Runtime.WakeHint;
const todo_file = Runtime.todo_file;
const host_os = Runtime.host_os;
const inventory = Runtime.inventory;
const fork = Runtime.fork;
const ForkFailure = Runtime.ForkFailure;
const taskCli = Runtime.taskCli;
const attemptUsage = Turn.attemptUsage;
const Publish = Turn.Publish;
const ModelJob = Turn.ModelJob;
const timer = Turn.timer;

const TestTrace = struct {
    working: usize = 0,
    other: usize = 0,

    fn observe(ptr: *anyopaque, e: Report) !void {
        const s: *@This() = @ptrCast(@alignCast(ptr));
        if (e == .status) {
            if (e.status == .working) s.working += 1 else s.other += 1;
        }
    }
};

test "HTTP 500, remote status and failed handshake cost nothing" {
    for ([_]provider.segment.Failure{ .{ .kind = .http, .status = 500 }, .{ .kind = .remote, .status = 429 }, .{ .kind = .drop, .handshake = true } }) |why| {
        try std.testing.expect(attemptUsage(.{ .failed = .{ .why = why, .partial = .{} } }, true, null) == null);
    }
}

test "invalid reported usage overrides a rejection status with unknown cost" {
    const u = attemptUsage(.{ .failed = .{ .why = .{ .kind = .remote, .status = 429 }, .partial = .{}, .usage = error.InvalidUsage } }, true, .{ .input = 1, .output = 1 });
    try std.testing.expect(u != null and u.?.cost_microusd == null);
}

test "a completion with invalid usage costs an unknown amount even with prices" {
    const u = attemptUsage(.{ .complete = .{ .model = .{}, .blobs = &.{}, .usage = null } }, true, .{ .input = 1, .output = 1 });
    try std.testing.expect(u != null and u.?.cost_microusd == null);
}

test "an unwritten request is not charged" {
    try std.testing.expect(attemptUsage(error.WriteFailed, false, null) == null);
}

test "a drop or cancellation after send makes spend unknown even after a priced retry" {
    for ([_]provider.segment.Failure{ .{ .kind = .drop }, .{ .kind = .canceled }, .{ .kind = .incomplete } }) |why| {
        var spend: m.Spend = .{};
        spend.include(attemptUsage(.{ .failed = .{ .why = why, .partial = .{} } }, true, null).?, false);
        spend.include(.{ .cost_microusd = 3 }, true);
        try std.testing.expect(spend.cost_microusd == null);
        try std.testing.expectEqual(1, spend.turns);
    }
}

test "a Zig error after send without an Outcome costs unknown" {
    try std.testing.expect(attemptUsage(error.MissingTerminal, true, null).?.cost_microusd == null);
}

test "attempt pricing preserves known and unknown write counts on success and drop" {
    const price: m.Price = .{ .input = 4 * m.Price.scale, .cached_input = m.Price.scale, .cache_write = 5 * m.Price.scale, .output = 8 * m.Price.scale };
    for ([_]?u64{ 2, 0, null }, [_]?u64{ 89, 87, null }) |writes, cost| {
        const usage: provider.Usage = .{ .input_tokens = 10, .reads = 3, .writes = writes, .output_tokens = 7 };
        for ([_]tr.Outcome{
            .{ .complete = .{ .model = .{}, .blobs = &.{}, .usage = usage } },
            .{ .failed = .{ .why = .{ .kind = .drop }, .partial = .{}, .usage = usage } },
        }) |out| {
            const u = attemptUsage(out, true, price).?;
            try std.testing.expectEqualDeep(m.MeterSnapshot{ .input = 10, .context = 10, .cached = 3, .output = 7, .cost_microusd = cost }, u);
        }
    }
}

test "reported usage on failed and incomplete attempts overrides status and charges cached tokens" {
    for ([_]provider.segment.Failure{ .{ .kind = .remote, .status = 500 }, .{ .kind = .incomplete } }) |why| {
        const usage = attemptUsage(.{ .failed = .{ .why = why, .partial = .{}, .usage = .{ .input_tokens = 5, .reads = 4, .output_tokens = 2 } } }, true, .{ .input = 2 * m.Price.scale, .cached_input = m.Price.scale, .output = 3 * m.Price.scale }).?;
        try std.testing.expectEqual(12, usage.cost_microusd.?);
        try std.testing.expect(!usage.cost_estimated);
    }
}

const ledgerOpts: Options = .{ .model = "fixture", .session_id = "sid", .link = .{ .url = "http://fixture.invalid", .key = "fixture" } };

test "malformed and missing private refs reach the codec unresolved" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    const budget = try r.link.budget(true, ledgerOpts.model, r.currentPromptHash());
    for ([_][]const u8{ "bad", &m.BlobHash.of("missing").hex() }) |ref| {
        const rows = [_]m.context.Row{.{ .kind = .assistant, .opaque_ref = ref }};
        const resolved = try Turn.loadBlobs(&r, a, &rows, &.{});
        try t.expectError(error.PrivateHistoryMismatch, r.link.prepare(a, budget, .{
            .model = ledgerOpts.model,
            .history = &rows,
            .blobs = resolved,
        }));
    }
}

test "charge a drop and its retry once each but leave partial journal usage empty" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = ledgerOpts;
    opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var job: ModelJob = undefined;
    job.sent = .init(true);
    var budget = try r.link.budget(true, opts.model, r.currentPromptHash());
    try budget.issue(r.link.opts.policy);
    const usage: provider.Usage = .{ .input_tokens = 3, .output_tokens = 1 };
    var stream: provider.codec.Stream = .{ .arena = t.allocator };
    stream.recordUsage(usage);
    stream.recordUsage(usage);
    job.out = .{ .failed = .{ .why = .{ .kind = .drop }, .partial = stream.partial(), .usage = stream.latest_usage } };
    Turn.charge(&r, &job, &r.freezeProvenance());
    const failure = (try job.out).failed;
    try t.expectEqual(4, r.spend.cost_microusd.?);
    try t.expectEqualStrings(opts.model, failure.partial.model);
    try t.expectEqualDeep(m.MeterSnapshot{}, failure.partial.usage);

    try t.expect(r.link.afterFailure(&budget, failure.why, false) == .retry);
    try budget.issue(r.link.opts.policy);
    job.out = .{ .complete = .{ .model = .{}, .blobs = &.{}, .usage = usage } };
    Turn.charge(&r, &job, &r.freezeProvenance());
    try t.expectEqual(8, r.spend.cost_microusd.?);
    try t.expectEqual(1, r.spend.turns);
}

test "each charge replaces one private run file; resume preserves the previous exit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const dir = try tmp.dir.createDirPathOpen(t.io, "reports", .{ .open_options = .{ .iterate = true } });
    defer dir.close(t.io);
    var opts = ledgerOpts;
    opts.parent_ledger = try dir.realPathFileAlloc(t.io, ".", a);
    opts.parent_run = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    for (0..2) |i| {
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, i != 0, .{});
        defer r.deinit();
        const name = try a.print("{s}.json", .{r.run_id});
        var job: ModelJob = undefined;
        job.sent = .init(true);
        job.out = .{ .failed = .{ .why = .{ .kind = .remote }, .partial = .{}, .usage = .{ .input_tokens = 3, .output_tokens = 1 } } };
        for ([_]u64{ 4, 8 }) |cost| {
            Turn.charge(&r, &job, &r.freezeProvenance());
            const stat = try dir.statFile(t.io, name, .{});
            try t.expect(stat.size <= 4096 and stat.permissions.toMode() & 0o777 == 0o600);
            const item = try std.json.parseFromSliceLeaky(ledger.Entry, a, try dir.readFileAlloc(t.io, name, a, .limited(4096)), .{});
            try t.expect(item.state == .running and item.cost_microusd == cost and item.estimated);
            try t.expectEqualStrings("sid", item.session_id);
            try t.expectEqualStrings(opts.parent_run.?, item.parent_run);
        }
    }
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(t.io)) |e| {
        const item = try std.json.parseFromSliceLeaky(ledger.Entry, a, try dir.readFileAlloc(t.io, e.name, a, .limited(4096)), .{});
        try t.expect(item.state == .exited and item.cost_microusd == 8);
        count += 1;
    }
    try t.expectEqual(2, count);
}

fn childReport(a: A, r: *Runtime, id: u64, parent: []const u8, own: ?u64, descendants: ?u64) !void {
    const run_id = try a.print("{x:0>32}", .{id});
    const data = try std.json.Stringify.valueAlloc(a, .{ .schema = 1, .parent_run = parent, .child_run = run_id, .session_id = "child", .launch_path = "/", .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = "running", .turns = 1, .input = 3, .cached = 1, .output = 2, .cost_microusd = own, .estimated = false, .children_cost_microusd = descendants }, .{});
    try Io.Dir.cwd().writeFile(r.io, .{ .sub_path = try a.print("{s}/{s}.json", .{ r.ledger_path, run_id }), .data = data });
}

test "resume isolates 300 old reports and corruption from the new hard limit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const old = blk: {
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
        defer r.deinit();
        for (0..300) |i| try childReport(a, &r, i, &r.run_id, 1, 0);
        break :blk try Io.Dir.openDirAbsolute(t.io, r.ledger_path, .{});
    };
    defer old.close(t.io);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, true, .{});
    defer r.deinit();
    r.opts.limits = .{ .hard = true, .max_cost_microusd = 9 };
    try childReport(a, &r, 301, &r.run_id, 9, 0);
    const cost = r.costs();
    try t.expect(!cost.truncated and cost.total == 9);
    try t.expectError(error.LimitReached, Accounting.beforeSend(&r));
    try old.writeFile(t.io, .{ .sub_path = "bad.json", .data = "{" });
    try t.expectEqual(9, r.costs().children.?);
    const current = try Io.Dir.openDirAbsolute(t.io, r.ledger_path, .{});
    defer current.close(t.io);
    try t.expectEqual(0o700, (try current.stat(t.io)).permissions.toMode() & 0o777);
    try current.writeFile(t.io, .{ .sub_path = "bad.json", .data = "{" });
    try t.expect(r.costs().total == null);
}

test "only this run's children and descendants count toward both cost limits and one meter" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    try t.expectEqual(0o700, (try tmp.dir.statFile(t.io, "agents", .{})).permissions.toMode() & 0o777);
    const info = try HandoffRun.init(a, &r, "/", null);
    try childReport(a, &r, 1, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", null, null);
    try t.expectEqual(0, r.costs().children.?);
    try childReport(a, &r, 2, &info.nonce, 3, 2);
    r.spend.cost_microusd = 1;
    r.opts.limits.max_cost_microusd = 6;
    try r.observeLimits(false);
    try t.expect(r.limit_state.get(.cost).crossed);
    const view = Accounting.limitView(&r, r.costs());
    const meter = try m.feedback.formatForModel(a, .{}, .{ .call_id = "x", .exit_code = 0 }, null, view);
    try t.expect(std.mem.find(u8, meter, "cost=$0.000006/$0.000006") != null and std.mem.find(u8, meter, "child") == null);
    try t.expect(std.mem.find(u8, try m.feedback.notice(a, view), " Includes workers.") != null);
    r.opts.limits.hard = true;
    try t.expectError(error.LimitReached, Accounting.beforeSend(&r));
    try childReport(a, &r, 2, &info.nonce, 3, null);
    try t.expect(r.costs().total == null);
    try t.expectError(error.LimitReached, Accounting.beforeSend(&r));
    try childReport(a, &r, 2, &info.nonce, null, 0);
    try t.expect(r.costs().children == null);
    try childReport(a, &r, 2, &info.nonce, std.math.maxInt(u64), 1);
    try t.expect(r.costs().total == null);
}

test "invalid, oversized, symlink and nonregular entries make child spend unknown" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    const path = try Io.Dir.path.join(t.allocator, &.{ r.ledger_path, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json" });
    defer t.allocator.free(path);
    try tmp.dir.symLink(t.io, "missing", path, .{});
    try t.expect(r.costs().total == null);
    try tmp.dir.deleteFile(t.io, path);
    for ([_][]const u8{ "{}", &@as([4097]u8, @splat(' ')) }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = bad });
        try t.expect(r.costs().total == null);
    }
    try tmp.dir.deleteFile(t.io, path);
    try tmp.dir.createDir(t.io, path, .default_dir);
    try t.expect(r.costs().total == null);
}

fn scanInvalid(io: Io, agents: Io.Dir) !bool {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    return (try ledger.scanSession(ar.allocator(), io, agents)).invalid;
}

test "a cancel during a scan ends it with error.Canceled, never an invalid report" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const parents = [_][]const u8{ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "cccccccccccccccccccccccccccccccc" };
    for (parents) |parent| {
        const sub = try a.print("agents/{s}", .{parent});
        (try tmp.dir.createDirPathOpen(t.io, sub, .{})).close(t.io);
        const path = try tmp.dir.realPathFileAlloc(t.io, sub, a);
        for (0..256) |i| {
            var id: [32]u8 = undefined;
            _ = try std.fmt.bufPrint(&id, "{x:0>32}", .{i});
            try ledger.write(t.io, path, .{ .schema = 1, .parent_run = parent, .child_run = &id, .session_id = "child", .launch_path = "/", .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 0, .cost_microusd = 1, .estimated = false, .children_cost_microusd = 0 });
        }
    }
    const agents = try tmp.dir.openDir(t.io, "agents", .{ .iterate = true });
    defer agents.close(t.io);
    try t.expect(!try scanInvalid(t.io, agents));
    // Cancel at points spread over the scan; most land inside a report read.
    var canceled: usize = 0;
    for (0..40) |i| {
        var scan_ = try t.io.concurrent(scanInvalid, .{ t.io, agents });
        try t.io.sleep(.fromNanoseconds(@intCast(i * 100_000)), .awake);
        if (scan_.cancel(t.io)) |invalid| try t.expect(!invalid) else |err| {
            try t.expectEqual(error.Canceled, err);
            canceled += 1;
        }
    }
    try t.expect(canceled != 0);
}

test "a valid 4096-byte ledger report becomes unknown with one extra JSON space" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    try childReport(a, &r, 1, &r.run_id, 7, 2);
    const dir = try Io.Dir.openDirAbsolute(t.io, r.ledger_path, .{});
    defer dir.close(t.io);
    const name = "00000000000000000000000000000001.json";
    // The bounded reader returns only the first 4096 bytes. Keep that prefix valid.
    var bytes: [4097]u8 = @splat(' ');
    _ = try dir.readFile(t.io, name, &bytes);
    try dir.writeFile(t.io, .{ .sub_path = name, .data = bytes[0..4096] });
    try t.expectEqual(@as(?u64, 9), r.costs().children);
    try dir.writeFile(t.io, .{ .sub_path = name, .data = &bytes });
    try t.expectEqual(@as(?u64, null), r.costs().children);
}

test "ledger truncation keeps a soft subtotal but blocks the next hard send" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    const info = try HandoffRun.init(ar.allocator(), &r, "/", null);
    for (0..257) |i| try childReport(ar.allocator(), &r, i, &info.nonce, 1, 0);
    const cost = r.costs();
    try t.expectEqual(256, cost.total.?);
    try t.expect(cost.truncated);
    r.opts.limits = .{ .hard = true, .max_cost_microusd = 300 };
    const hard = r.costs();
    try t.expect(hard.truncated and hard.children == null and hard.total == null);
    try t.expectError(error.LimitReached, Accounting.beforeSend(&r));
}

test "trusted Bash budget subtracts own turns and total spend, freezes time and omits unknown cost" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    r.opts.limits = .{ .max_turns = 5, .max_cost_microusd = 1000007, .timeout_ms = 5000, .hard = true };
    r.spend = .{ .turns = 3, .cost_microusd = 2 };
    try childReport(ar.allocator(), &r, 1, &r.run_id, 2, 1);
    var buf: ChildEnv = undefined;
    const entries = Accounting.childEnv(&r, &buf, 2000);
    r.spend.turns = 6;
    try t.expectEqualStrings("2", envValue(entries, "HANU_MAX_TURNS").?);
    try t.expectEqualStrings("1.000002", envValue(entries, "HANU_MAX_COST").?);
    try t.expectEqualStrings("3s", envValue(entries, "HANU_TIMEOUT").?);
    try t.expectEqualStrings("1", envValue(entries, "HANU_HARD_LIMITS").?);
    try t.expectEqualStrings(&r.run_id, envValue(entries, "HANU_AGENT_RUN").?);
    try t.expect(std.mem.endsWith(u8, envValue(entries, "HANU_AGENT_LEDGER").?, try ar.allocator().print("/agents/{s}", .{r.run_id})));
    r.opts.limits.hard = false;
    r.spend.cost_microusd = 1000007;
    const zero = Accounting.childEnv(&r, &buf, 6000);
    try t.expectEqualStrings("0", envValue(zero, "HANU_MAX_TURNS").?);
    try t.expectEqualStrings("0", envValue(zero, "HANU_MAX_COST").?);
    try t.expectEqualStrings("0s", envValue(zero, "HANU_TIMEOUT").?);
    try t.expect(envValue(zero, "HANU_HARD_LIMITS") == null);
    r.spend.cost_microusd = null;
    try t.expect(envValue(Accounting.childEnv(&r, &buf, 0), "HANU_MAX_COST") == null);
    r.opts.limits.hard = true;
    try t.expectEqualStrings("0", envValue(Accounting.childEnv(&r, &buf, 0), "HANU_MAX_COST").?);
}

fn envValue(entries: []const m.EnvEntry, key: []const u8) ?[]const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return null;
}

test "hard limits block before consuming input, with time then cost then turns precedence" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{ .model = "fixture", .session_id = "cap", .link = .{ .url = "http://fixture.invalid", .key = "fixture" }, .limits = .{ .hard = true, .max_turns = 1, .max_cost_microusd = 5, .timeout_ms = 1 } }, false, .{});
    defer r.deinit();
    r.spend = .{ .turns = 1, .cost_microusd = 5 };
    r.started_ms -= 10;
    try t.expectError(error.LimitReached, r.run(.human, "no"));
    try t.expectEqual(m.LimitKind.time, r.limit_hit.?);
    for (r.limit_state.values) |state| try t.expect(state.crossed);
    r.opts.limits.timeout_ms = null;
    try t.expectError(error.LimitReached, r.run(.human, "no"));
    try t.expectEqual(m.LimitKind.cost, r.limit_hit.?);
    r.opts.limits.max_cost_microusd = null;
    try t.expectError(error.LimitReached, r.run(.human, "no"));
    try t.expectEqual(m.LimitKind.turns, r.limit_hit.?);
    try t.expect(r.session.meta.status == .blocked and r.session.meta.head == .root and !r.session.active);
}

pub const TestPeer = struct {
    const t = std.testing;

    pub fn receive(listener: *Io.net.Server, a: A, items: []const u8) ![]const u8 {
        return respond(listener, a, .ok, items);
    }

    pub fn respond(listener: *Io.net.Server, a: A, status: std.http.Status, items: []const u8) ![]const u8 {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in);
        var writer = stream.writer(t.io, &out);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        const body = try request.readerExpectNone(&.{}).allocRemaining(a, .limited(24 * 1024 * 1024));
        if (status != .ok) {
            try request.respond("{\"error\":{\"code\":\"fixture\"}}", .{ .status = status, .keep_alive = false });
            return body;
        }
        try request.respond(try std.mem.concat(a, u8, &.{ "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[", items, "],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" }), .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
        return body;
    }
};

test "resumed responses record the model sent and its price" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var opts = ledgerOpts;
    opts.link.mode = .sse;
    opts.link.url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    for ([_][]const u8{ "first", "second" }, 1..) |model, rate| {
        opts.model = model;
        opts.price = .{ .input = rate * m.Price.scale, .output = m.Price.scale };
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, rate != 1, .{});
        defer r.deinit();
        var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
        defer _ = peer.cancel(t.io) catch {};
        try r.run(.human, "go");
        const wire = try std.json.parseFromSliceLeaky(struct { model: []const u8 }, a, try peer.await(t.io), .{ .ignore_unknown_fields = true });
        const turn = (try r.session.tree().get(r.session.meta.head)).kind.model_turn;
        try t.expectEqualStrings(model, wire.model);
        try t.expectEqualStrings(wire.model, turn.model);
        try t.expectEqual(rate + 1, turn.usage.cost_microusd.?);
    }
}

test "session prompt hash and actual request instructions agree on the host OS" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, ".git", .default_dir);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    const opts: Options = .{
        .model = "local",
        .session_id = "s",
        .skills = &.{"demo"},
        .link = .{
            .mode = .sse,
            .url = url,
            .key = "fixture",
            .policy = .{ .max_attempts = 1 },
        },
    };
    const base = std.process.Environ.Map.init(a);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const uts = std.posix.uname();
    const sys = std.mem.sliceTo(&uts.sysname, 0);
    const os: []const u8 = if (std.mem.eql(u8, sys, "Darwin")) "macOS" else if (std.mem.eql(u8, sys, "Linux")) "Linux" else return error.UnexpectedHost;
    const expected = try m.prompt.build(a, cwd, os, "bash", opts.skills, .{ .mode = .unattended });
    for ([_]bool{ false, true }) |resuming| {
        var r = try init(t.allocator, t.io, tmp.dir, &base, if (resuming) "/different" else cwd, opts, resuming, .{});
        defer r.deinit();
        const hash = (try r.session.tree().get(.root)).kind.session_init.prompt_hash;
        try t.expect(hash.eql(m.BlobHash.of(expected)));
        var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
        defer _ = peer.cancel(t.io) catch {};
        try r.run(.human, "go");
        const body = try peer.await(t.io);
        const wire = try std.json.parseFromSliceLeaky(struct { instructions: []const u8 }, a, body, .{ .ignore_unknown_fields = true });
        try t.expectEqualStrings(expected, wire.instructions);
    }
}

fn requestInstructions(r: *Runtime, listener: *Io.net.Server, a: A) ![]const u8 {
    const t = std.testing;
    var peer = try t.io.concurrent(TestPeer.receive, .{ listener, a, "" });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "go");
    const wire = try std.json.parseFromSliceLeaky(struct { instructions: []const u8 }, a, try peer.await(t.io), .{ .ignore_unknown_fields = true });
    return wire.instructions;
}

const ProjectPromptCase = enum { start, advisor, resume_session, empty, invalid_utf8, invalid_cut, denied, missing_start, removed_start };

fn expectProjectPrompt(comptime scenario: ProjectPromptCase) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDirPath(t.io, "repo/sub/deep");
    try tmp.dir.createDir(t.io, "session", .default_dir);
    try tmp.dir.createDir(t.io, "repo/.git", .default_dir);
    const start_file = "repo/sub/deep/AGENTS.md";
    const text = "Run the narrow check.\n";
    const invalid_cut: [40_000]u8 = @splat(0x80);
    const resuming = scenario == .resume_session or scenario == .removed_start;
    switch (scenario) {
        .start, .advisor => {
            try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/AGENTS.md", .data = "Shadowed instructions.\n" });
            try tmp.dir.writeFile(t.io, .{ .sub_path = start_file, .data = text });
        },
        .empty, .invalid_utf8, .invalid_cut, .denied => {
            try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/AGENTS.md", .data = "Shadowed instructions.\n" });
            try tmp.dir.writeFile(t.io, .{ .sub_path = start_file, .data = switch (scenario) {
                .invalid_utf8 => "\xff\xfe",
                .invalid_cut => &invalid_cut,
                .denied => text,
                else => "",
            } });
            if (scenario == .denied) {
                const file = try tmp.dir.openFile(t.io, start_file, .{});
                defer file.close(t.io);
                try file.setPermissions(t.io, .fromMode(0));
                if (tmp.dir.openFile(t.io, start_file, .{})) |readable| {
                    readable.close(t.io);
                    return error.SkipZigTest;
                } else |err| try t.expectEqual(error.AccessDenied, err);
            }
        },
        .resume_session, .missing_start, .removed_start => {},
    }
    const session_dir = try tmp.dir.openDir(t.io, "session", .{});
    defer session_dir.close(t.io);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, "repo/sub/deep", a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const opts: Options = .{
        .identity = .{ .role = if (scenario == .advisor) .advisor else .agent },
        .model = "fixture",
        .session_id = "s",
        .skills = &.{"demo"},
        .link = .{
            .mode = .sse,
            .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
            .key = "fixture",
            .policy = .{ .max_attempts = 1 },
        },
    };
    const base = std.process.Environ.Map.init(a);
    const fixed = try m.prompt.build(a, cwd, host_os, "bash", &.{}, .{ .mode = .unattended, .role = opts.identity.role });
    const original = try std.mem.concat(a, u8, &.{ fixed, "- demo\n" });
    if (resuming) {
        var initial = try init(t.allocator, t.io, session_dir, &base, cwd, opts, false, .{});
        initial.deinit();
    }
    if (scenario == .resume_session) try tmp.dir.writeFile(t.io, .{ .sub_path = start_file, .data = text });
    if (scenario == .missing_start or scenario == .removed_start) try tmp.dir.deleteDir(t.io, "repo/sub/deep");
    var r = try init(t.allocator, t.io, session_dir, &base, if (resuming) "/" else cwd, opts, resuming, .{});
    defer r.deinit();
    const instructions = try requestInstructions(&r, &listener, a);
    const hash = (try r.session.tree().get(.root)).kind.session_init.prompt_hash;
    try t.expect(hash.eql(m.BlobHash.of(if (resuming) original else instructions)));
    if (scenario != .start and scenario != .resume_session) return t.expectEqualStrings(original, instructions);
    const expected = try std.mem.concat(a, u8, &.{ fixed, "\nProject instructions (AGENTS.md at AGENTS.md):\n", text, "- demo\n" });
    try t.expectEqualStrings(expected, instructions);
}

test "project prompt uses the launch file before skills" {
    try expectProjectPrompt(.start);
}

test "project prompt leaves Advisor instructions unchanged" {
    try expectProjectPrompt(.advisor);
}

test "project prompt omits the section for an empty file" {
    try expectProjectPrompt(.empty);
}

test "project prompt skips invalid UTF-8" {
    try expectProjectPrompt(.invalid_utf8);
}

test "project prompt skips invalid bytes at the truncation cut" {
    try expectProjectPrompt(.invalid_cut);
}

test "project prompt skips an unreadable file" {
    try expectProjectPrompt(.denied);
}

test "project prompt allows starting with a missing directory" {
    try expectProjectPrompt(.missing_start);
}

test "project prompt allows resuming after the start directory was removed" {
    try expectProjectPrompt(.removed_start);
}

test "project prompt reloads on resume without changing the persisted prompt hash" {
    try expectProjectPrompt(.resume_session);
}

test "retry wake delivered after Esc cannot emit another response.create" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var base = std.process.Environ.Map.init(t.allocator);
    defer base.deinit();
    var trace: TestTrace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &base, "/", .{
        .link = .{
            .url = "http://fixture.invalid/v1/responses",
            .key = "fixture",
            .policy = .{ .initial_delay_ms = 0, .max_attempts = 2 },
        },
        .model = "fixture",
        .session_id = "local",
    }, false, .{ .ptr = &trace, .receive = TestTrace.observe });
    defer r.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var budget = try r.link.budget(true, r.opts.model, r.currentPromptHash());
    const epoch = r.epoch;
    try budget.issue(r.link.opts.policy);
    const body = try provider.codec.encode(a, .ws, .{ .model = "fixture", .messages = &.{.{ .text = "hello" }} }, null);
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const peer: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer peer.close(t.io);
    {
        const client: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer client.close(t.io);
        var wb: [1024]u8 = undefined;
        var sent = client.writerStreaming(t.io, &wb);
        try r.fence.issue().create(t.io, &sent.interface, body);
        try r.set(.{ .working = .{} });
        var stream: provider.codec.Stream = .{ .arena = a };
        const nack = (try stream.feed("{\"type\":\"error\",\"status\":503,\"error\":{\"code\":\"auth_unavailable\"}}")).failed;
        const failure: provider.segment.Failure = .{ .kind = .remote, .status = nack.status, .code = nack.code };
        const d = r.link.afterFailure(&budget, failure, false);
        try t.expect(d == .retry);
        try Turn.retryStatus(&r, 2, r.link.opts.policy.max_attempts, d.retry, failure);
        const ticket = r.fence.issue();
        const key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
        _ = try r.session.begin(a, .human);
        var sleeper = try t.io.concurrent(timer, .{ Publish{ .rt = &r, .key = key }, ticket, d.retry });
        sleeper.await(t.io); // timer is ready and in the REAL mailbox
        try r.post(.cancel);
        const wake = (try Turn.wait(&r, key, .timer, &sleeper)).?;
        try t.expect(r.epoch != epoch and r.target != null);
        wake.create(t.io, &sent.interface, body) catch |err| if (err != error.Canceled) return err;
    }
    var rb: [1024]u8 = undefined;
    var reader = peer.readerStreaming(t.io, &rb);
    const rd = &reader.interface;
    var creates: usize = 0;
    while (rd.takeByte()) |op| {
        try t.expectEqual(@as(u8, 0x81), op);
        const lead = try rd.takeByte();
        try t.expect(lead & 128 != 0);
        const n: usize = switch (lead & 127) {
            126 => try rd.takeInt(u16, .big),
            127 => return error.FrameTooLarge,
            else => |v| v,
        };
        const mask = (try rd.takeArray(4)).*;
        const raw = try a.alloc(u8, n);
        try rd.readSliceAll(raw);
        for (raw, 0..) |*b_, i| b_.* ^= mask[i % 4];
        const decoded = try std.json.parseFromSliceLeaky(struct { type: []const u8 }, a, raw, .{ .ignore_unknown_fields = true });
        try t.expectEqualStrings("response.create", decoded.type);
        creates += 1;
    } else |err| if (err != error.EndOfStream) return err;
    try t.expectEqual(@as(usize, 1), creates);
    try t.expectEqual(@as(usize, 0), trace.other);
    try t.expectEqual(@as(usize, 2), trace.working);
}

test "arguments ready then drop: zero Bash starts on failed attempt; one on completion" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var base = std.process.Environ.Map.init(a);
    try base.put("PATH", t.environ.getPosix("PATH").?);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var r = try init(t.allocator, t.io, tmp.dir, &base, cwd, .{
        .link = .{
            .url = "http://fixture.invalid/v1/responses",
            .key = "fixture",
            .policy = .{ .max_attempts = 2 },
        },
        .model = "fixture",
        .session_id = "local",
    }, false, .{});
    defer r.deinit();
    const g = try r.session.begin(a, .human);
    var b: Batch = .{ .guard = g, .shell = .{ .cwd = cwd } };
    var budget = try r.link.budget(true, r.opts.model, r.currentPromptHash());
    try budget.issue(r.link.opts.policy);
    const item = .{
        .type = "function_call",
        .name = "bash",
        .id = "i1",
        .call_id = "local-call",
        .arguments = "{\"command\":\"printf x >> starts\"}",
    };
    const added = try std.json.Stringify.valueAlloc(a, .{
        .type = "response.output_item.added",
        .output_index = 0,
        .item = item,
    }, .{});
    const done = try std.json.Stringify.valueAlloc(a, .{
        .type = "response.output_item.done",
        .output_index = 0,
        .item = item,
    }, .{});
    var stream: provider.codec.Stream = .{ .arena = a };
    _ = try stream.feed(added);
    const preview = (try stream.feed(done)).notice;
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = r.fence.issue().generation };
    var pub_ = Publish{ .rt = &r, .key = key };
    Publish.notify(&pub_, preview);
    var worker = try t.io.concurrent(Publish.end, .{ pub_, .model });
    _ = try Turn.wait(&r, key, .model, &worker);
    const premature = tmp.dir.readFileAlloc(t.io, "starts", a, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try t.expectEqual(@as(usize, 0), premature.len);
    try t.expectEqual(@as(usize, 0), r.session.meta.intents.len);
    const d = r.link.afterFailure(&budget, .{ .kind = .drop, .partial = stream.seen }, r.session.meta.intents.len != 0);
    try t.expect(d == .retry);
    try budget.issue(r.link.opts.policy);
    var next: provider.codec.Stream = .{ .arena = a };
    const packet = try std.json.Stringify.valueAlloc(a, .{ .type = "response.completed", .response = .{
        .status = "completed",
        .output = .{item},
        .usage = .{ .input_tokens = 2, .output_tokens = 1 },
    } }, .{});
    const final = (try next.feed(packet)).completed;
    const retry_key: Mail.Key = .{ .epoch = r.epoch, .attempt = r.fence.issue().generation };
    b.planned = final.model.tool_calls;
    try Turn.dispatch(&r, a, &b, retry_key, final.model.usage);
    _ = try r.session.commit(g, &.{ .{ .model_turn = final.model }, .{ .tool_exec = b.results.items[0] } }, 0);
    try t.expectEqualStrings("x", try tmp.dir.readFileAlloc(t.io, "starts", a, .limited(64)));
    try t.expectEqual(@as(u8, 2), budget.used);
    try t.expectEqual(key.epoch, r.epoch);
}

test "256 event slots reserve terminal/control capacity; 16 steering messages" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var base = std.process.Environ.Map.init(t.allocator);
    defer base.deinit();
    var r = try init(t.allocator, t.io, tmp.dir, &base, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "m",
        .session_id = "s",
    }, false, .{});
    defer r.deinit();
    const k: Mail.Key = .{ .epoch = r.epoch, .attempt = 1 };
    for (0..260) |_| try r.queue.post(t.io, t.allocator, .{ .key = k, .data = .{ .preview = .{ .text = "delta" } } });
    try t.expectEqual(@as(usize, 248), r.queue.len);
    try r.queue.post(t.io, t.allocator, .{ .key = k, .data = .{ .ended = .model } });
    for (0..3) |_| try r.post(.{ .retry = null });
    try t.expectError(error.QueueFull, r.post(.ack_effects));
    for (0..3) |_| r.queue.popCommandMatching(t.io, .all).?.release(t.allocator);
    try r.post(.cancel);
    const e = try r.queue.take(t.io, .model, false);
    defer e.release(t.allocator);
    try t.expect(e.data == .command and e.data.command == .cancel);
    for (0..17) |_| try Controls.command(&r, .{ .steer = "hi" });
    try t.expectEqual(@as(usize, 16), r.steered);
}

test "queued tool preview owns its description" {
    const t = std.testing;
    var q: Mail = .{};
    defer q.clear(t.io, t.allocator);
    var text = "List files in the directory".*;
    try q.post(t.io, t.allocator, .{
        .key = .{ .epoch = .initial, .attempt = 1 },
        .data = .{ .preview = .{ .ready = .{ .call_id = "id", .args = .{ .command = "ls", .description = &text } } } },
    });
    @memset(&text, 'x');
    const e = try q.take(t.io, .model, false);
    defer e.release(t.allocator);
    try t.expectEqualStrings("List files in the directory", e.data.preview.ready.args.description orelse "");
}

test "latest exec preview borrows ring parts and leaves terminal slots free" {
    const t = std.testing;
    var q: Mail = .{};
    defer q.clear(t.io, t.allocator);
    const key: Mail.Key = .{ .epoch = .initial, .attempt = 4 };
    var tail: [4096]u8 = @splat('x');
    for (0..300) |i| {
        tail[4095] = @truncate(i);
        q.output(t.io, t.allocator, key, "foo", .{ "old", &tail }, 4099 + i);
    }
    try t.expectEqual(@as(usize, 1), q.len);
    const e = try q.take(t.io, .exec, false);
    defer e.release(t.allocator);
    try t.expectEqualSlices(u8, &tail, e.data.output.text);
    try t.expectEqual(@as(u64, 4398), e.data.output.total);
}

test "navigation grammar does not conflate omitted head, explicit root or malformed ids" {
    const t = std.testing;
    try t.expect((try control("/branch feature/ui")).?.branch.head == null);
    try t.expectEqual(m.NodeId.root, (try control("/branch alt root")).?.branch.head.?);
    try t.expect((try control("/segment")).? == .segment);
    try t.expectError(error.TuiOnly, control("/rewind"));
    for ([_][]const u8{ "/rewind -1", "/branch x nan", "/clear extra", "/branch x\x1b" }) |v| try t.expectError(error.InvalidCommand, control(v));
}

test "owner orders pending navigation and discards only steering superseded by it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var base = std.process.Environ.Map.init(t.allocator);
    defer base.deinit();
    var r = try init(t.allocator, t.io, tmp.dir, &base, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "m",
        .session_id = "s",
    }, false, .{});
    defer r.deinit();
    try r.post(.{ .steer = "old" });
    try r.post(.{ .branch = .{ .name = "a" } });
    try r.post(.{ .branch = .{ .name = "b" } });
    try r.post(.{ .steer = "new" });
    try r.drainCommands();
    try t.expectEqual(m.NodeId.root, r.session.branchHead("a").?);
    try t.expectEqualStrings("b", r.session.meta.branch);
    try t.expectEqual(@as(usize, 1), r.steered);
    try t.expectEqualStrings("new", r.steering[0].text);
}

test "scheduler refuses the real exec job before an intent can become durable" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var base = std.process.Environ.Map.init(a);
    try base.put("PATH", t.environ.getPosix("PATH").?);
    var limited = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .nothing });
    defer limited.deinit();
    const opts: Options = .{
        .model = "local",
        .session_id = "only",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    {
        var r = try init(t.allocator, limited.io(), tmp.dir, &base, cwd, opts, false, .{});
        defer r.deinit();
        const g = try r.session.begin(a, .human);
        var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell };
        batch.planned = &.{.{ .call_id = "never", .args = .{ .command = "touch ran" } }};
        try t.expectError(error.ConcurrencyUnavailable, Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{}));
        try t.expect(r.session.meta.intents.len == 0);
    }
    var resumed = try init(t.allocator, t.io, tmp.dir, &base, cwd, opts, true, .{});
    defer resumed.deinit();
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "ran", .{}));
    _ = try resumed.session.begin(a, .human);
}

test "summary failure settles precisely the prefix of Bash calls actually reaped" {
    const t = std.testing;
    const Fail = struct {
        remaining: usize,

        fn receive(ptr: *anyopaque, e: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (e == .tool_summary) {
                self.remaining -= 1;
                if (self.remaining == 0) return error.SummaryFailed;
            }
        }
    };
    for ([_]usize{ 1, 2 }) |fail_at| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var base = std.process.Environ.Map.init(a);
        try base.put("PATH", t.environ.getPosix("PATH").?);
        const opts: Options = .{
            .model = "local",
            .session_id = "only",
            .link = .{ .url = "http://fixture.invalid", .key = "" },
        };
        const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        {
            var fail: Fail = .{ .remaining = fail_at };
            var r = try init(t.allocator, t.io, tmp.dir, &base, cwd, opts, false, .{ .ptr = &fail, .receive = Fail.receive });
            defer r.deinit();
            if (fail_at == 2) {
                const pre = try r.session.begin(a, .human);
                try r.session.working.writeFile(t.io, .{ .sub_path = try r.session.draftPath(a, pre), .data = "{\"kind\":\"note\",\"text\":\"cut\"}\n" });
                try Turn.reportCommit(&r, try r.session.commit(pre, &.{.{ .model_turn = .{ .usage = .{ .input = 17 } } }}, 0));
                try t.expect(r.budget.last_stale);
            }
            const g = try r.session.begin(a, .human);
            var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell };
            const calls = [_]m.Call{ .{ .call_id = "one", .args = .{ .command = "printf 1 >> ran" } }, .{ .call_id = "two", .args = .{ .command = "printf 2 >> ran" } }, .{ .call_id = "three", .args = .{ .command = "printf 3 >> ran" } } };
            batch.planned = &calls;
            try t.expectError(error.SummaryFailed, Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{}));
            try t.expectEqual(fail_at, batch.results.items.len);
            try t.expectEqualStrings("123"[0..fail_at], try tmp.dir.readFileAlloc(t.io, "ran", a, .limited(32)));
            try t.expectEqual(g.pre_head, r.session.meta.head);
            try t.expectEqualDeep(g.snapshot.budget, r.budget);
            try t.expectEqual(0, r.session.meta.intents.len);
        }
        var resumed = try init(t.allocator, t.io, tmp.dir, &base, cwd, opts, true, .{});
        defer resumed.deinit();
        _ = try resumed.session.begin(a, .human);
    }
}

test "current window and soft budget apply on init, commit, live cancellation and navigation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, cwd, .{
        .model = "gpt-6.3-astra",
        .context_window = 922000,
        .context_budget = 461000,
        .session_id = "cap",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    }, false, .{});
    defer r.deinit();
    try t.expectEqual(@as(u64, 922000), r.budget.capacity);
    try t.expectEqual(461000, r.budget.soft_budget);
    const g = try r.session.begin(a, .human);
    const result = try r.session.commit(g, &.{.{ .model_turn = .{ .usage = .{ .input = 600000 } } }}, 1);
    try Turn.reportCommit(&r, result);
    const measured = result.budget.configured(922000, 461000);
    try t.expectEqualDeep(measured, r.budget);

    const CancelOnPreview = struct {
        fn receive(ptr: *anyopaque, e: Report) !void {
            if (e != .tool_preview) return;
            const rt: *Runtime = @ptrCast(@alignCast(ptr));
            try t.expectEqual(461000, rt.budget.soft_budget);
            try t.expectEqual(42, rt.budget.last_in.?);
            try rt.post(.cancel);
        }
    };
    r.observer = .{ .ptr = &r, .receive = CancelOnPreview.receive };
    var live = try r.session.begin(a, .human);
    live.soft_budget = r.opts.context_budget;
    var batch: Batch = .{ .guard = live, .shell = live.snapshot.shell, .planned = &.{.{
        .call_id = "busy",
        .args = .{ .command = "while :; do echo busy; sleep 0.1; done", .timeout_s = 5 },
    }} };
    try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{ .input = 42 });
    try t.expect(batch.results.items[0].cancelled);
    try t.expectEqualDeep(measured, r.budget);
    try t.expectError(error.Reconciled, Controls.reconcileTo(&r, Controls.takeTarget(&r).?, &batch));
    try t.expectEqualDeep(measured, r.budget);

    for ([_]Command{ .segment, .{ .branch = .{ .name = "fork" } }, .clear, .{ .rewind = result.head } }) |cmd| {
        try r.post(cmd);
        try r.drainCommands();
        try t.expectEqualDeep(if (cmd == .clear) (m.Budget{}).configured(922000, 461000) else measured, r.budget);
    }
}

test "reportCommit adopts the published budget when the draft is a directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "local",
        .context_window = 200,
        .context_budget = 40,
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    }, false, .{});
    defer r.deinit();
    const s = &r.session;
    var g = try s.begin(a, .human);
    g.soft_budget = r.opts.context_budget;
    const path = try s.draftPath(a, g);
    try s.working.deleteFile(t.io, path);
    try s.working.createDir(t.io, path, .default_dir);
    const result = try s.commit(g, &.{.{ .model_turn = .{ .assistant_text = "new", .usage = .{ .input = 80 } } }}, 1);
    try Turn.reportCommit(&r, result);
    try t.expectEqual(80, r.budget.last_in.?);
    try t.expectEqual(40, r.budget.soft_budget);
    try t.expectEqualDeep((try s.snapshot(a)).budget.configured(200, 40), r.budget);
}

test "reconcileTo adopts the selected budget when the draft is a directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "local",
        .context_window = 200,
        .context_budget = 40,
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    }, false, .{});
    defer r.deinit();
    const s = &r.session;
    const target = try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .usage = .{ .input = 25 } } }}, 1);
    try Turn.reportCommit(&r, target);
    try Turn.reportCommit(&r, try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .usage = .{ .input = 80 } } }}, 2));
    try t.expectEqual(80, r.budget.last_in.?);
    const g = try s.begin(a, .human);
    const path = try s.draftPath(a, g);
    try s.working.deleteFile(t.io, path);
    try s.working.createDir(t.io, path, .default_dir);
    try Controls.command(&r, .{ .rewind = target.head });
    try t.expectError(error.Reconciled, Controls.reconcileTo(&r, Controls.takeTarget(&r).?, &.{ .guard = g, .shell = g.snapshot.shell }));
    try t.expectEqual(target.head, s.meta.head);
    try t.expectEqual(25, r.budget.last_in.?);
    try t.expectEqual(40, r.budget.soft_budget);
    try t.expectEqualDeep((try s.snapshot(a)).budget.configured(200, 40), r.budget);
}

test "live edit and budget reports need no blob after publication" {
    const t = std.testing;
    const Capture = struct {
        edit: ?m.EditSummary = null,
        budget: ?m.Budget = null,
        head: ?m.NodeId = null,

        fn receive(ptr: *anyopaque, e: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (e) {
                .context_edited => |summary| self.edit = summary,
                .budget => |b| self.budget = b,
                .published => |head| self.head = head,
                else => return error.UnexpectedReport,
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var capture: Capture = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "local",
        .session_id = "s",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    }, false, .{ .ptr = &capture, .receive = Capture.receive });
    defer r.deinit();
    const s = &r.session;
    _ = try s.commit(try s.begin(a, .human), &.{ .{ .user_message = .{ .text = "old" } }, .{ .model_turn = .{} } }, 1);
    const guard = try s.begin(a, .human);
    const draft = "{\"kind\":\"note\",\"text\":\"short\"}\n";
    try s.working.writeFile(t.io, .{ .sub_path = try s.draftPath(a, guard), .data = draft });
    const result = try s.commit(guard, &.{.{ .model_turn = .{ .usage = .{ .input = 5 } } }}, 2);
    const id = (try s.tree().get(result.head)).parent_id.?;
    const expected = try s.editSummary(id);
    try t.expectEqual(1, expected.users_removed);
    try t.expectEqualDeep(expected, result.edit.?);
    try s.blobs.deleteFile(t.io, &m.BlobHash.of(draft).hex());
    try t.expectError(error.FileNotFound, s.editSummary(id));
    try Turn.reportCommit(&r, result);
    try t.expectEqualDeep(expected, capture.edit.?);
    try t.expectEqualDeep(result.budget, capture.budget.?);
    try t.expectEqualDeep(result.budget, r.budget);
    try t.expectEqual(result.head, capture.head.?);
}

test "saturated mailbox delivers coalesced cancel and rejects ABA on slot reuse" {
    const t = std.testing;
    var r: Runtime = undefined;
    r.io = t.io;
    r.queue = .{};
    const q = &r.queue;
    defer q.clear(t.io, t.allocator);
    const key: Mail.Key = .{ .attempt = 1, .epoch = .initial };
    for (0..252) |_| try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .{ .retry = null } } });
    for (0..2) |_| try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .{ .bg = .all } } });
    for (0..2) |_| try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .ended = .model } });
    var token: m.task.Token = .{
        .slot = 1,
        .generation = 7,
        .control = 10,
        .id = m.BlobHash.of("old"),
        .origin_head = @fromBackingInt(2),
        .branch = m.BlobHash.of("main"),
    };
    try q.reserve(t.io, t.allocator, 1);
    q.expect(t.io, token);
    try t.expect(r.mail().work);
    try t.expect(q.complete(t.io, token));
    const stamp = q.completions(t.io).watermark;
    try t.expect(!q.complete(t.io, token));
    try t.expectEqual(stamp, q.completions(t.io).watermark);
    try t.expectEqual(1, q.completions(t.io).watermark);
    var buf: [1]Mail.Completion = undefined;
    const first = q.collect(t.io, t.allocator, &buf)[0];
    try t.expectEqual(token, first.token);
    try t.expectEqual(1, first.seq);
    const old = token;
    token.generation += 1;
    try q.reserve(t.io, t.allocator, 1);
    q.expect(t.io, token);
    try t.expect(!q.complete(t.io, old));
    try t.expectEqual(1, q.completions(t.io).watermark);
    try t.expectEqual(0, q.completions(t.io).ready);
    try t.expect(q.complete(t.io, token));
    try t.expectEqual(1, q.completions(t.io).ready);
    try t.expectEqual(256, q.len);
    const stop: Mail.Event = .{ .key = key, .data = .{ .command = .cancel } };
    try q.post(t.io, t.allocator, stop);
    try q.post(t.io, t.allocator, stop);
    try t.expect(q.popCommandMatching(t.io, .all).?.data.command == .cancel);
    try t.expect(!q.cancel_pending and q.len == 256);
    try q.post(t.io, t.allocator, stop);
    try t.expect((try q.take(t.io, .model, true)).data == .ended);
    try t.expect((try q.take(t.io, .model, false)).data.command == .cancel);
    try q.post(t.io, t.allocator, stop);
    q.clear(t.io, t.allocator);
    try t.expect(q.popCommandMatching(t.io, .all) == null);
    try t.expect(r.mail().work); // still has a completion, no commands
    _ = q.collect(t.io, t.allocator, &buf);
    try t.expect(!r.mail().work);
}

test "five workers join through a saturated mailbox and invalidate the prefix before observer failure" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    try env.put("HANU_TASK_STATE", "inherited");
    try env.put("HANU_CONTEXT_FILE", "inherited");
    try env.put("HANU_TODO_FILE", "inherited");
    try env.put("HANU_TASK_STAGING", "inherited");
    try env.put("PRIVATE", "secret");
    const Trace = struct {
        wakeups: std.atomic.Value(u32) = .init(0),

        fn notify(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.wakeups.fetchAdd(1, .monotonic);
        }

        fn fail(_: *anyopaque, _: Report) !void {
            return error.ObserverFailed;
        }
    };
    var trace: Trace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "fixture",
        .session_id = "local",
        .identity = .{ .role = .advisor },
        .interactive = true,
        .private_env = &.{"PRIVATE"},
        .worker_env = &.{ .{ .key = "HANU_API_KEY_ENV", .value = "HANU_WORKER_KEY" }, .{ .key = "HANU_WORKER_KEY", .value = "distinct" } },
    }, false, .{
        .ptr = &trace,
        .receive = Trace.fail,
        .notifyIdle = Trace.notify,
    });
    defer r.deinit();
    const key: Mail.Key = .{ .epoch = .initial, .attempt = 1 };
    // Fill with deferred controls: live cancellation is now serviced while
    // the owner waits for start acknowledgments and would free a cell.
    r.queue.defer_navigation = true;
    for (0..254) |_| try r.queue.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .clear } });
    for (0..2) |_| try r.queue.post(t.io, t.allocator, .{ .key = key, .data = .{ .ended = .model } });
    r.opts.limits.max_turns = 2;
    r.opts.background.archive_max = 64 * 1024 * 1024;
    try testWatches(&r, &.{
        "[[ $HANU_API_KEY_ENV == HANU_WORKER_KEY && $HANU_WORKER_KEY == distinct && -z ${PRIVATE+x} && -d $HANU_AGENT_LEDGER && ${#HANU_AGENT_RUN} == 32 && $HANU_MAX_TURNS == 2 ]] || exit 1; printf '%s' \"$HANU_TASK_STATE$HANU_CONTEXT_FILE$HANU_TODO_FILE$HANU_TASK_STAGING$KEPT\"; cd /tmp; export KEPT=changed",
        "dd if=/dev/zero bs=1048576 count=65 2>/dev/null",
        "exit 7",
        "kill -TERM $$",
        "exit 9",
    });
    r.link.previous = try t.allocator.dupe(u8, "previous");
    for (r.slots.order.items) |i| r.slots.get(i).?.awaitWorker();
    try t.expectEqual(5, trace.wakeups.load(.acquire));
    try t.expectEqual(5, r.queue.completions(t.io).ready);
    try t.expectEqual(5, r.session.meta.pending_bg.len);
    try t.expectError(error.ObserverFailed, r.drainBackground());
    try t.expect(r.link.previous == null);
    try t.expectEqual(0, r.session.meta.pending_bg.len);
    try t.expectEqual(256, r.queue.len);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const snapshot = try r.session.snapshot(a);
    try t.expectEqualStrings("/", snapshot.shell.cwd);
    try t.expect(snapshot.shell.env_delta.len == 0 and snapshot.budget.usage.turn == 1);
    const results = snapshot.background;
    try t.expectEqual(5, results.len);
    try t.expectEqual(9, results[4].exit_code.?);
    try t.expectEqualStrings("small", try tmp.dir.readFileAlloc(t.io, results[0].archive.?, a, .unlimited));
    try t.expectEqual(65 * 1024 * 1024, results[1].observed_bytes);
    try t.expectEqual(64 * 1024 * 1024, results[1].saved_bytes);
    try t.expect(results[1].log_incomplete);
    const archive = try r.session.openArchive(results[1].archive.?);
    defer archive.close(t.io);
    try t.expectEqual(64 * 1024 * 1024, try archive.length(t.io));
    try t.expectEqual(7, results[2].exit_code.?);
    try t.expect(results[3].status == .signaled and results[3].exit_code == null);
}

test "a background task finds the program of the runtime options as hanu" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "renamed.bin", .data = "#!/bin/sh\necho linked\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var path: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, t.environ.getPosix("PATH") orelse return error.NoPath, ':');
    while (it.next()) |dir| {
        Io.Dir.cwd().access(t.io, try a.print("{s}/hanu", .{dir}), .{}) catch try path.print(a, "{s}:", .{dir});
    }
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", path.items);
    const Trace = struct {
        fn receive(_: *anyopaque, _: Report) !void {}
        fn notify(_: *anyopaque) void {}
    };
    var trace: u8 = 0;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "fixture",
        .session_id = "local",
        .identity = .{ .role = .advisor },
        .interactive = true,
        .self_exe = try tmp.dir.realPathFileAlloc(t.io, "renamed.bin", a),
    }, false, .{ .ptr = &trace, .receive = Trace.receive, .notifyIdle = Trace.notify });
    defer r.deinit();
    try testWatches(&r, &.{"[[ $(hanu) == linked ]]"});
    for (r.slots.order.items) |i| r.slots.get(i).?.awaitWorker();
    try t.expect(try r.drainBackground());
    const results = (try r.session.snapshot(a)).background;
    try t.expectEqual(1, results.len);
    try t.expectEqual(0, results[0].exit_code.?);
}

test "clear posted during tool commit reaches the owner before a second SSE request" {
    const t = std.testing;
    const Trace = struct {
        runtime: *Runtime = undefined,
        sends: usize = 0,
        cleared: bool = false,

        fn observe(ptr: *anyopaque, event: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (event == .connecting) self.sends += 1;
            if (event == .budget and !self.cleared) {
                try t.expect(!self.runtime.session.active and self.runtime.session.meta.head != .root);
                self.cleared = true;
                try self.runtime.post(.clear);
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: Trace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "test",
        .session_id = "local",
        .link = .{
            .url = url,
            .mode = .sse,
            .key = "fixture",
            .policy = .{ .max_attempts = 1 },
        },
    }, false, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    r.opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    trace.runtime = &r;
    const item =
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    ;
    var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, item });
    defer _ = peer.cancel(t.io) catch {};
    try t.expectError(error.Canceled, r.run(.human, "go"));
    _ = try peer.await(t.io);
    try t.expect(trace.cleared and r.session.meta.head == .root and !r.session.active);
    try t.expectEqual(2, r.spend.cost_microusd.?);
    try t.expectEqual(1, r.spend.turns);
    try t.expectEqual(1, trace.sends);
    // TestPeer always closes the response: another request needs a second connection.
    var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN }};
    try t.expectEqual(0, try std.posix.poll(&fds, 0));
}

test "a tool continuation does not end the turn; the turn ends before done without duplicating an unchanged task view" {
    const t = std.testing;
    const item =
        \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
    ;
    const Trace = struct {
        log: [64]u8 = undefined,
        n: usize = 0,

        fn push(self: *@This(), c: u8) void {
            self.log[self.n] = c;
            self.n += 1;
        }
        fn observe(ptr: *anyopaque, event: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (event == .connecting) self.push('c');
            if (event == .status and event.status == .done) self.push('d');
        }
        fn tasks(ptr: *anyopaque, _: TaskViews) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.push('t');
        }
        fn ended(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.push('e');
        }
        fn serve(listener: *Io.net.Server, a: A) !void {
            _ = try TestPeer.receive(listener, a, item);
            _ = try TestPeer.receive(listener, a, "");
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: Trace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .model = "test",
        .session_id = "local",
        .link = .{ .url = url, .mode = .sse, .key = "fixture", .policy = .{ .max_attempts = 1 } },
    }, false, .{ .ptr = &trace, .receive = Trace.observe, .tasks = Trace.tasks, .ended = Trace.ended });
    defer r.deinit();
    var peer = try t.io.concurrent(Trace.serve, .{ &listener, a });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "go");
    try peer.await(t.io);
    const seen = trace.log[0..trace.n];
    try t.expectEqual(2, std.mem.count(u8, seen, "c"));
    try t.expectEqual(1, std.mem.count(u8, seen, "e"));
    try t.expect(std.mem.lastIndexOfScalar(u8, seen, 'c').? < std.mem.indexOfScalar(u8, seen, 'd').?);
    // The TUI can receive Ctrl-C as soon as the observer publishes done.
    try t.expectEqualStrings("ed", seen[seen.len - 2 ..]);
    try t.expectEqual(1, std.mem.count(u8, seen, "t"));
}

pub fn testWatches(r: *Runtime, commands: []const []const u8) !void {
    comptime std.debug.assert(builtin.is_test);
    var ar = std.heap.ArenaAllocator.init(r.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    const s: m.task.State = .{
        .v = 1,
        .tx = "0123456789abcdef0123456789abcdef",
        .epoch = @backingInt(g.epoch),
        .call = 1,
        .capacity = m.task.capacity,
        .remaining_ops = 64,
        .slots = &.{},
    };
    var staged = m.task.empty(s);
    const ops = try a.alloc(m.task.Op, commands.len);
    for (ops, commands, 1..) |*op, cmd, index| {
        const id: m.task.Id = .{ .epoch = s.epoch, .call = 1, .op = @intCast(index) };
        op.* = .{ .op = .watch, .id = try id.text(a), .command = cmd, .timeout_s = 60 };
    }
    staged.ops = ops;
    var plan: bg.Plan = .{};
    defer plan.discard(&r.slots);
    var shell = g.snapshot.shell;
    shell.env_delta = &.{.{ .key = "KEPT", .value = try a.dupe(u8, "small") }};
    try plan.accept(&r.slots, &r.session, .{ .table = try m.task.fold(a, s, staged), .ops = ops }, shell, try a.dupe(u8, shell.cwd));
    const call_id = try a.print("register-{d}", .{s.epoch});
    g.background = try plan.delta(a, &r.slots);
    try r.queue.reserve(r.io, r.gpa, g.background.new.len);
    try r.session.markIntent(g, .{ .call_id = call_id });
    const reg = try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = call_id, .args = .{ .command = "register" } }} } }, .{ .tool_exec = .{ .call_id = call_id, .exit_code = 0 } } }, 0);
    Tasks.activate(r, &plan, reg.head);
    const starts = try a.alloc(m.task.Start, ops.len);
    for (starts, ops) |*dst, op| dst.* = .{ .id = op.id };
    try Tasks.acknowledge(r, g.background.new, starts);
    for (starts, g.background.new) |start, registration| {
        const retained = r.slots.get(registration.slot).?.start;
        try std.testing.expectEqualDeep(retained, start.facts);
        const notice = try m.feedback.backgroundStart(a, start);
        try std.testing.expect(std.mem.startsWith(u8, notice, "[background_start] "));
        try std.testing.expect(std.mem.find(u8, notice, try a.print("\nrunning: {d}\nmemory: ", .{retained.?.running})) != null);
    }
}

test "background Bash inherits the timeout remaining at launch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var clock = t.io.vtable.*;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    // Freeze the runtime clock only. The worker keeps the session's real clock.
    clock.now = struct {
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(10 * std.time.ns_per_s);
        }
    }.now;
    r.io.vtable = &clock;
    r.started_ms = 0;
    r.opts.limits.timeout_ms = 30000;
    try testWatches(&r, &.{"printf '%s' \"$HANU_TIMEOUT\""});
    const slot = r.slots.get(0).?;
    slot.awaitWorker();
    try t.expectEqual(0, slot.result.?.exit_code.?);
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("20s", try tmp.dir.readFile(t.io, slot.result.?.archive.?, &buf));
}

test "lost background evidence frees joined storage but retains unknown until human ack" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    try testWatches(&r, &.{"true"});
    const slot = r.slots.get(0).?;
    slot.awaitWorker();
    try t.expect(slot.result.?.status == .exited);
    slot.result = null; // Model loss of post-spawn evidence, after the real worker joined.
    try Controls.command(&r, .{ .steer = "stale" });
    const head = r.session.meta.head;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
    try t.expect(r.slots.get(0) == null);
    try t.expect(r.session.unknown() and r.session.local.get(0) == null and r.steered == 0);
    try t.expectEqual(.@"error", r.session.meta.status);
    try t.expectEqual(1, r.session.meta.pending_bg.len);
    try t.expectError(error.EffectsUnknown, Controls.command(&r, .{ .steer = "late" }));
    try Controls.command(&r, .ack_effects);
    try t.expect(!r.session.unknown() and r.session.meta.pending_bg.len == 0 and r.session.meta.head == head);
}

test "a watch that ran and then lost its status is unknown, not spawn_failed" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var ops = t.io.vtable.*;
    ops.childWait = loseStatus;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    r.session.io.vtable = &ops;
    try testWatches(&r, &.{try a.print(": > '{s}/marker'", .{try tmp.dir.realPathFileAlloc(t.io, ".", a)})});
    const slot = r.slots.get(0).?;
    slot.awaitWorker();
    try tmp.dir.access(t.io, "marker", .{});
    try t.expect(slot.result == null);
    try t.expectError(error.EffectsUnknown, r.drainBackground());
    try t.expect(r.session.unknown() and r.session.meta.pending_bg.len == 1);
}

pub const test_advisor: Options = .{
    .link = .{ .url = "http://fixture.invalid", .key = "" },
    .model = "fixture",
    .session_id = "local",
    .identity = .{ .role = .advisor },
    .interactive = true,
};

test "a settled task reports the end of its saved log with its result, before its row goes" {
    const t = std.testing;
    const Seen = struct {
        tail: [4096]u8 = undefined,
        len: ?usize = null,
        early: bool = false,
        r: *Runtime = undefined,
        held: bool = false,
        fn rows(ptr: *anyopaque, tasks: Runtime.TaskViews) void {
            const seen: *@This() = @ptrCast(@alignCast(ptr));
            if (tasks.total == 0 and seen.len == null) seen.early = true;
        }
        fn report(ptr: *anyopaque, e: Report) !void {
            const seen: *@This() = @ptrCast(@alignCast(ptr));
            if (e != .background_result and e != .bg_count) return;
            if (seen.r.slots.order.items.len != 0 or seen.r.link.previous != null) seen.held = true;
            if (e == .bg_count) return;
            const tail = e.background_result.tail;
            @memcpy(seen.tail[0..tail.len], tail);
            seen.len = tail.len;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var seen: Seen = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &seen, .receive = Seen.report, .tasks = Seen.rows });
    defer r.deinit();
    seen.r = &r;
    for ([_][]const u8{ "true", "printf 'one\\ntwo\\n'", "printf '%05000d\\nlast\\n' 0" }, [_]usize{ 0, 8, 4096 }, [_][]const u8{ "", "one\ntwo\n", "0\nlast\n" }) |command, len, end| {
        seen.len = null;
        try testWatches(&r, &.{command});
        r.slots.get(0).?.awaitWorker();
        seen.early = false;
        seen.held = false;
        r.link.previous = try t.allocator.dupe(u8, "response");
        try t.expect(try r.drainBackground());
        // Nobody hears of it while the slot or the WS prefix is still there.
        try t.expect(!seen.early and !seen.held);
        try t.expectEqual(len, seen.len.?);
        try t.expect(std.mem.endsWith(u8, seen.tail[0..len], end));
    }
    // A failed allocation costs the preview or leaves the result to the next drain, never loses it.
    var dropped = false;
    for (0..64) |index| {
        seen.len = null;
        try testWatches(&r, &.{"printf '%05000d' 0"});
        r.slots.get(0).?.awaitWorker();
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        r.gpa = failing.allocator();
        const settled = r.drainBackground();
        r.gpa = t.allocator;
        if (settled) |_| {
            if (seen.len.? == 0) dropped = true;
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(1, r.session.meta.pending_bg.len);
            try t.expect(try r.drainBackground());
        }
        if (!failing.has_induced_failure) break;
    } else return error.NeverSucceeded;
    try t.expect(dropped);
}

test "failed settlement retains joined receipt; spawn_failed publishes and slot can be reused" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    try testWatches(&r, &.{"true"}); // no PATH, no executable
    var slot = r.slots.get(0).?;
    slot.awaitWorker();
    const token = slot.token;
    try t.expectEqual(.spawn_failed, slot.result.?.status);
    const failure = try m.feedback.background(t.allocator, slot.result.?);
    defer t.allocator.free(failure);
    try t.expect(std.mem.find(u8, failure, "NoExecutable") != null);
    try t.expect(std.mem.endsWith(u8, failure, "running: unknown\nmemory: unknown"));
    slot.result.?.exit_code = 7;
    try t.expectError(error.InvalidBackground, r.drainBackground());
    try t.expectEqual(.joined, slot.phase);
    try t.expect(slot.result.?.finish != null);
    const sampled = slot.result.?.finish;
    try t.expectEqual(0, r.queue.completions(t.io).ready);
    try t.expect(r.session.meta.pending_bg.len == 1 and std.meta.eql(token, r.session.local.get(0).?));
    try t.expectError(error.TurnActive, r.session.acknowledgeEffects(&.{}));
    slot.result.?.exit_code = null;
    try t.expect(try r.drainBackground());
    try t.expectEqual(.spawn_failed, (try r.session.tree().get(r.session.meta.head)).kind.background_result.status);
    try t.expectEqualDeep(sampled, (try r.session.tree().get(r.session.meta.head)).kind.background_result.finish);
    try t.expect(r.slots.get(0) == null and r.session.meta.pending_bg.len == 0);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    try t.expect(try r.replaysBackground(t.allocator));
    try testWatches(&r, &.{"exit 0"});
    slot = r.slots.get(0).?;
    try t.expect(slot.token.generation > token.generation);
    slot.awaitWorker();
    try t.expect(try r.drainBackground());
    try t.expectEqual(.exited, (try r.session.tree().get(r.session.meta.head)).kind.background_result.status);
    try t.expect(r.slots.get(0) == null and r.session.meta.pending_bg.len == 0);
}

test "background leader exit preserves code and cleans same-group descendants with or without pipes" {
    const t = std.testing;
    const posix = std.posix;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    var r = try init(t.allocator, t.io, tmp.dir, &env, cwd, test_advisor, false, .{});
    defer r.deinit();
    for ([_][]const u8{ "sleep 30 & echo $! > pid; exit 0", "trap '' TERM; sleep 30 >/dev/null 2>&1 & echo $! > pid; exit 0" }) |cmd| {
        try testWatches(&r, &.{cmd});
        r.slots.get(0).?.awaitWorker();
        const receipt = r.slots.get(0).?.result.?;
        try t.expectEqual(.exited, receipt.status);
        try t.expectEqual(0, receipt.exit_code.?);
        var buf: [64]u8 = undefined;
        const child = try std.fmt.parseUnsigned(posix.pid_t, std.mem.trimEnd(u8, try tmp.dir.readFile(t.io, "pid", &buf), "\n"), 10);
        try t.expect(child > 1);
        // Allow the system reaper to collect a terminated orphan.
        for (0..100) |_| {
            posix.kill(child, @fromBackingInt(0)) catch |err| if (err == error.ProcessNotFound) break else return err;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        } else {
            posix.kill(child, .KILL) catch {};
            return error.BackgroundDescendantStillAlive;
        }
        try t.expect(try r.drainBackground());
    }
}

test "only a net task plan earns the interruption discard notice" {
    const t = std.testing;
    const Notices = struct {
        fn observe(ptr: *anyopaque, e: Report) !void {
            const n: *usize = @ptrCast(@alignCast(ptr));
            if (e == .bg_list) n.* += 1;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    var notices: usize = 0;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &notices, .receive = Notices.observe });
    defer r.deinit();
    for ([_][]const u8{ "first", "second" }, 0..) |id, cancel| {
        const g = try r.session.begin(a, .human);
        var b: Batch = .{
            .guard = g,
            .shell = g.snapshot.shell,
            .planned = &.{.{ .call_id = id, .args = .{ .command = "true" } }},
        };
        try r.session.markIntent(g, .{ .call_id = id });
        try b.results.append(a, .{ .call_id = id, .exit_code = 0 });
        if (cancel != 0) try b.plan.cancel.append(a, 0);
        try Controls.command(&r, .cancel);
        try t.expectError(error.Reconciled, Controls.reconcileTo(&r, Controls.takeTarget(&r).?, &b));
        try t.expectEqual(@as(usize, cancel), notices);
    }
}

test "resume is disarmed even with an unconsumed result on the published head" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = test_advisor;
    opts.link.key = "fixture";
    var hint: WakeHint = undefined;
    {
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        r.armed = true;
        try testWatches(&r, &.{"true"});
        r.slots.get(0).?.awaitWorker();
        try t.expect(try r.drainBackground());
        try t.expect(r.canAutoWake());
        hint = r.pending_wake.?;
        r.pending_wake.?.control += 1;
        try r.run(.background, null);
        try t.expectEqual(0, r.session.meta.auto_used);
        r.pending_wake = hint;
        r.pending_wake.?.head = .root;
        try r.run(.background, null);
        try t.expectEqual(0, r.session.meta.auto_used);
    }
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    try t.expect(!r.armed and r.pending_wake == null);
    r.pending_wake = hint;
    try t.expect(!r.canAutoWake());
}

test "cancelled batch publishes but cannot wake; cancel and segment disarm late results" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = test_advisor;
    opts.link.key = "fixture";
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    r.armed = true;
    try testWatches(&r, &.{"sleep 60"});
    try Controls.command(&r, .{ .bg = .all });
    r.slots.get(0).?.awaitWorker();
    try t.expect(try r.drainBackground());
    try t.expectEqual(.cancelled, (try r.session.tree().get(r.session.meta.head)).kind.background_result.status);
    try t.expect(r.armed and r.pending_wake == null and !r.canAutoWake());
    for ([_]Command{ .cancel, .segment }) |cmd| {
        r.armed = true;
        try testWatches(&r, &.{"true"});
        r.slots.get(0).?.awaitWorker();
        try r.post(cmd);
        try r.drainCommands();
        try t.expect(!r.armed and r.pending_wake == null and r.session.meta.pending_bg.len == 0);
    }
}

const AutoCase = enum { cap, retry, steer, reject, reject_human, handshake, human, foreground };

const AutoTrace = struct {
    runtime: *Runtime = undefined,
    scenario: AutoCase,
    attempts: usize = 0,
    debits: [8]u32 = @splat(0),
    users: usize = 0,
    paused: bool = false,

    fn observe(ptr: *anyopaque, e: Report) !void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const r = self.runtime;
        switch (e) {
            .user => self.users += 1,
            .connecting => {
                self.debits[self.attempts] = r.session.meta.auto_used;
                self.attempts += 1;
                if (self.scenario == .cap and self.attempts == 6) {
                    for ([_][]const u8{ "\u{3000}", "\u{a0}", " \t\u{3000}\u{a0}\n" }) |blank| try r.post(.{ .steer = blank });
                }
                if (self.attempts == 1) switch (self.scenario) {
                    .steer => try r.post(.{ .steer = "hi\u{3000}there" }),
                    .foreground => {
                        try r.session.dir.writeFile(r.io, .{ .sub_path = "finish", .data = "" });
                        r.slots.get(0).?.awaitWorker(); // pending while the foreground guard is active
                    },
                    else => {},
                };
            },
            .status => |st| if (st == .blocked) {
                self.paused = st.blocked.kind == .question and std.mem.eql(u8, "Auto paused 6/6 · send a message", st.blocked.msg.?);
            },
            else => {},
        }
    }

    fn serve(listener: *Io.net.Server, a: A, scenario: AutoCase, bodies: *[8][]const u8) !void {
        for (bodies, 0..) |*dst, i| {
            const status: std.http.Status = if (scenario == .reject or scenario == .reject_human or scenario == .handshake) .bad_request else if (scenario == .retry and i == 0) .service_unavailable else .ok;
            const call = (scenario == .cap and i < 7) or (scenario == .foreground and i == 0);
            const item = if (!call) "" else try std.json.Stringify.valueAlloc(a, .{
                .type = "function_call",
                .name = "bash",
                .call_id = try a.print("tool-{d}", .{i + 1}),
                .arguments = try std.json.Stringify.valueAlloc(a, .{ .command = try a.print("echo OUTPUT-{d}", .{i + 1}) }, .{}),
            }, .{});
            dst.* = try TestPeer.respond(listener, a, status, item);
            if (!call and !(i == 0 and (scenario == .retry or scenario == .steer))) return;
        }
    }
};

fn exerciseAuto(scenario: AutoCase) !void {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: AutoTrace = .{ .scenario = scenario };
    var opts = test_advisor;
    if (scenario == .cap) opts.background.auto_limit = 6;
    opts.link = .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "fixture",
        .mode = .sse,
        .policy = .{ .initial_delay_ms = 0, .max_attempts = 2 },
    };
    if (scenario == .handshake) opts.link.mode = .ws;
    var r = try init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{ .ptr = &trace, .receive = AutoTrace.observe });
    defer r.deinit();
    trace.runtime = &r;
    r.armed = true;
    try testWatches(&r, &.{if (scenario == .foreground) "while [[ ! -e finish ]]; do sleep .01; done" else "true"});
    if (scenario != .foreground) {
        r.slots.get(0).?.awaitWorker();
        try t.expect(try r.drainBackground());
        try t.expect(r.canAutoWake());
    }
    var bodies: [8][]const u8 = @splat("");
    var peer = try t.io.concurrent(AutoTrace.serve, .{ &listener, a, scenario, &bodies });
    defer peer.cancel(t.io) catch {};
    const foreground = scenario == .human or scenario == .foreground or scenario == .reject_human;
    const result = if (foreground) r.run(.human, "human") else r.run(.background, null);
    if (scenario == .reject or scenario == .reject_human or scenario == .handshake) try t.expectError(error.ProviderFailed, result) else try result;
    if (scenario == .cap) {
        try t.expectEqual(6, trace.attempts);
        peer.cancel(t.io) catch |err| if (err != error.Canceled) return err;
    } else try peer.await(t.io);
    try t.expect(r.pending_wake == null and !r.canAutoWake());
    if (scenario == .handshake) {
        try t.expectEqualStrings("http 400", r.provider_error.?);
        try t.expect(!r.armed and trace.attempts == 1 and bodies[0].len == 0);
        return;
    }
    const replay = bodies[@intFromBool(scenario == .foreground)];
    try t.expectEqual(2, std.mem.count(u8, replay, "\"role\":\"developer\""));
    try t.expectEqual(@as(usize, @intFromBool(foreground)), std.mem.count(u8, replay, "\"role\":\"user\""));
    const wire = try std.json.parseFromSliceLeaky(struct { instructions: []const u8 }, a, replay, .{ .ignore_unknown_fields = true });
    try t.expect((try r.session.tree().get(.root)).kind.session_init.prompt_hash.eql(m.BlobHash.of(wire.instructions)));
    switch (scenario) {
        .cap => {
            try t.expectEqualSlices(u32, &.{ 1, 2, 3, 4, 5, 6 }, trace.debits[0..6]);
            try t.expect(trace.paused and !r.armed and r.link.last_wire == null and r.session.meta.auto_used == 6);
            try t.expectEqual(0, trace.users);
            var manual = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
            defer _ = manual.cancel(t.io) catch {};
            try r.run(.human, "again");
            try t.expect(std.mem.find(u8, try manual.await(t.io), "OUTPUT-6") != null);
            try t.expect(r.armed and r.session.meta.auto_used == 0 and trace.debits[6] == 6);
        },
        .retry => {
            try t.expectEqualSlices(u32, &.{ 1, 1 }, trace.debits[0..trace.attempts]);
            try t.expectEqualStrings(bodies[0], bodies[1]);
            try t.expectEqual(1, r.session.meta.auto_used);
        },
        .handshake => unreachable,
        .reject, .reject_human => {
            try t.expect(r.session.meta.status == .@"error" and !r.armed);
            try t.expectEqual(@as(u32, @intFromBool(!foreground)), r.session.meta.auto_used);
            try t.expectEqualStrings("http 400 · developer replay", r.provider_error.?);
            try t.expectEqual(1, trace.attempts);
        },
        .steer => {
            try t.expectEqualSlices(u32, &.{ 1, 1 }, trace.debits[0..trace.attempts]);
            try t.expect(std.mem.find(u8, bodies[1], "hi\u{3000}there") != null);
            try t.expect(r.armed and r.session.meta.auto_used == 0);
            try t.expectEqual(1, trace.users);
        },
        .human, .foreground => {
            try t.expectEqual(@as(usize, if (scenario == .foreground) 2 else 1), trace.attempts);
            try t.expect(r.armed and r.session.meta.auto_used == 0);
        },
    }
}

test "Unicode whitespace cannot take over request six or bypass the tool-chain cap" {
    try exerciseAuto(.cap);
}

test "automatic retry reuses one guard; HTTP 400 on developer disarms without role substitution" {
    try exerciseAuto(.retry);
    try exerciseAuto(.reject);
    try exerciseAuto(.reject_human);
    try exerciseAuto(.handshake);
}

test "steering owns the next request; human and foreground tool snapshots consume settled hints" {
    try exerciseAuto(.steer);
    try exerciseAuto(.human);
    try exerciseAuto(.foreground);
}

test "wake hint rejects forged and off-lineage IDs but survives cancellation-only head" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = test_advisor;
    opts.link.key = "fixture";
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    r.armed = true;
    try testWatches(&r, &.{ "true", "sleep 60" });
    r.slots.get(0).?.awaitWorker();
    try t.expect(try r.drainBackground());
    try t.expect(r.canAutoWake());
    try t.expectError(error.Busy, r.checkSelection());
    const hint = r.pending_wake.?;
    r.pending_wake.?.last_id = m.BlobHash.of("forged");
    try t.expect(!r.canAutoWake());
    r.pending_wake = hint;
    try Controls.command(&r, .{ .bg = .all });
    r.slots.get(1).?.awaitWorker();
    try t.expect(try r.drainBackground());
    try t.expect((try r.session.tree().get(r.session.meta.head)).kind.background_result.status == .cancelled);
    try t.expect(r.pending_wake.?.head != hint.head and r.pending_wake.?.last_id.eql(hint.last_id));
    try t.expect(r.canAutoWake());
    _ = try r.session.selectHead("other", .root, null);
    r.pending_wake.?.head = .root;
    try t.expect(!r.canAutoWake());
}

test "live WS prefix with two outputs, settlement and steering is fully replayed on retry" {
    const t = std.testing;
    const Peer = struct {
        r: *Runtime,
        var probes: usize = 0;

        fn open(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            if (std.mem.eql(u8, path, "/proc/meminfo")) probes += 1;
            return t.io.vtable.dirOpenFile(userdata, dir, path, options);
        }

        fn observe(ptr: *anyopaque, e: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const r = self.r;
            if (e != .tool_finished or !std.mem.eql(u8, e.tool_finished, "second")) return;
            try t.expectEqualStrings("old", r.link.previous.?);
            try t.expect(r.session.active and r.session.meta.intents.len == 2);
            try r.session.dir.writeFile(r.io, .{ .sub_path = "release", .data = "" });
            r.slots.get(0).?.awaitWorker();
            try t.expectEqual(1, r.queue.completions(r.io).ready);
            try r.post(.{ .steer = "take over" });
        }

        fn serve(listener: *Io.net.Server, a: A, bodies: *[3][]const u8) !void {
            const replies = [_][]const u8{
                \\{"type":"response.completed","response":{"id":"old","status":"completed","output":[{"type":"function_call","name":"bash","call_id":"first","arguments":"{\"command\":\"echo ONE\"}"},{"type":"function_call","name":"bash","call_id":"second","arguments":"{\"command\":\"echo TWO\"}"}],"usage":{"input_tokens":1,"output_tokens":1}}}
                ,
                \\{"type":"error","status":503,"error":{"code":"server_error"}}
                ,
                \\{"type":"response.completed","response":{"id":"new","status":"completed","output":[],"usage":{"input_tokens":1,"output_tokens":1}}}
                ,
            };
            for (replies, bodies, 0..) |reply, *dst, i| {
                const stream = try listener.accept(t.io);
                defer stream.close(t.io);
                var in: [32768]u8 = undefined;
                var out: [1024]u8 = undefined;
                var reader = stream.reader(t.io, &in);
                var writer = stream.writer(t.io, &out);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
                try writer.interface.flush();
                dst.* = try a.dupe(u8, (try socket.readSmallMessage()).data);
                try socket.writeMessage(reply, .text);
                // Keep the old connection healthy: the client must invalidate it.
                if (i != 2) try t.expectError(error.EndOfStream, reader.interface.takeByte());
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = test_advisor;
    opts.link = .{
        .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}),
        .key = "fixture",
        .mode = .ws,
        .idle_timeout_ms = 3000,
        .policy = .{ .initial_delay_ms = 0, .max_attempts = 2 },
    };
    var r = try init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{});
    defer r.deinit();
    var hooks = t.io.vtable.*;
    hooks.dirOpenFile = Peer.open;
    r.io.vtable = &hooks;
    var trace: Peer = .{ .r = &r };
    r.observer = .{ .ptr = &trace, .receive = Peer.observe };
    try testWatches(&r, &.{"until test -e release; do sleep .01; done"});
    var bodies: [3][]const u8 = undefined;
    var peer = try t.io.concurrent(Peer.serve, .{ &listener, a, &bodies });
    defer peer.cancel(t.io) catch {};
    try r.run(.human, "run both");
    try peer.await(t.io);
    // One start batch, two logical requests and one settlement. No retry probe.
    if (builtin.os.tag == .linux) try t.expectEqual(4, Peer.probes);
    try t.expectEqualStrings(bodies[1], bodies[2]);
    try t.expectEqual(2, std.mem.count(u8, bodies[1], "memory: "));
    const body = (try std.json.parseFromSliceLeaky(std.json.Value, a, bodies[1], .{})).object;
    try t.expect(!body.contains("previous_response_id"));
    const items = body.get("input").?.array.items;
    try t.expectEqual(10, items.len);
    try t.expectEqualStrings("run both", items[2].object.get("content").?.string);
    for ([_][]const u8{ "first", "second" }, [_][]const u8{ "ONE\n", "TWO\n" }, 0..) |id, text, i| {
        const call = items[3 + i].object;
        const output = items[5 + i].object;
        try t.expectEqualStrings("function_call", call.get("type").?.string);
        try t.expectEqualStrings(id, call.get("call_id").?.string);
        try t.expectEqualStrings("function_call_output", output.get("type").?.string);
        try t.expectEqualStrings(id, output.get("call_id").?.string);
        try t.expect(std.mem.startsWith(u8, output.get("output").?.string, text));
    }
    try t.expectEqualStrings("developer", items[7].object.get("role").?.string);
    try t.expect(std.mem.startsWith(u8, items[7].object.get("content").?.string, "[background_result] {\"id\":\"bg-2-1-1\""));
    try t.expect(std.mem.find(u8, items[8].object.get("content").?.string, "running: 0") != null);
    try t.expectEqualStrings("user", items[9].object.get("role").?.string);
    try t.expectEqualStrings("take over", items[9].object.get("content").?.string);
    try t.expect(r.session.meta.auto_used == 0 and r.pending_wake == null and !r.canAutoWake());
}

test "blank initial prompts and steering leave a paused cycle unarmed" {
    const t = std.testing;
    const Trace = struct {
        fn observe(_: *anyopaque, e: Report) !void {
            if (e == .connecting or e == .user) return error.UnexpectedBlankRequest;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = test_advisor;
    opts.background.auto_limit = 6;
    opts.link.key = "fixture";
    var trace: Trace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{ .ptr = &trace, .receive = Trace.observe });
    defer r.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for (0..6) |_| {
        const guard = try r.session.begin(ar.allocator(), .background);
        _ = try r.session.commit(guard, &.{.{ .model_turn = .{} }}, 0);
    }
    const epoch = r.session.meta.epoch;
    for ([_][]const u8{ "\u{3000}", "\u{a0}", "\t\u{3000}\u{a0}\n " }) |s| {
        try r.post(.{ .steer = s });
        try r.run(.human, s);
        try t.expectEqual(epoch, r.session.meta.epoch);
        try t.expect(r.session.meta.auto_used == 6);
        try t.expect(!r.armed and r.steered == 0 and r.pending_wake == null);
    }
}

test "background.auto_limit 0 is unlimited and positive limits format pause reasons dynamically" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = test_advisor;
    opts.link.key = "fixture";
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var buf: [64]u8 = undefined;
    for (1..9) |n| {
        const guard = try r.session.begin(ar.allocator(), .background);
        _ = try r.session.commit(guard, &.{.{ .model_turn = .{} }}, 0);
        try t.expectEqual(@as(u32, @intCast(n)), r.session.meta.auto_used);
        try t.expect(r.pauseReason(&buf) == null);
    }
    r.opts.background.auto_limit = 6;
    r.session.auto_limit = 6;
    try t.expectEqualStrings("Auto paused 8/6 · send a message", r.pauseReason(&buf).?);
    try t.expectError(error.AutoBudgetExhausted, r.session.begin(ar.allocator(), .background));
    r.opts.background.auto_limit = 12800;
    r.session.auto_limit = 12800;
    try t.expect(r.pauseReason(&buf) == null);
}

const TaskTrace = struct {
    rows: [100]?TaskView = @splat(null),

    fn observe(ptr: *anyopaque, rows: TaskViews) void {
        const trace: *TaskTrace = @ptrCast(@alignCast(ptr));
        trace.rows = @splat(null);
        for (rows.rows) |row| trace.rows[row.slot] = row;
    }

    fn stage(r: *Runtime, a: A, batch: *Batch, call: u16, cancel: ?m.task.Id, watch: ?[]const u8) !void {
        const h = try Store.Handoff.create(a, r.io, r.session.working, batch.guard.epoch, call, batch.plan.remaining, try Tasks.table(r, a), .{});
        defer h.close();
        var env = std.process.Environ.Map.init(a);
        try env.put("HANU_TASK_STATE", h.state_path);
        try env.put("HANU_TASK_STAGING", h.staging_path);
        var out: Io.Writer.Allocating = .init(a);
        if (cancel) |id| _ = try taskCli(a, r.io, &env, &.{ "cancel", try id.text(a) }, &out.writer, null);
        if (watch) |cmd| _ = try taskCli(a, r.io, &env, &.{ "watch", "--timeout-s", "60", "--", cmd }, &out.writer, null);
        _ = try Tasks.accept(r, a, batch, h, .{ .call_id = "bash", .exit_code = 0 }, "/");
    }
};

test "task projection follows equal-count replacement, revocation and discarded cancellation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: TaskTrace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &trace, .tasks = TaskTrace.observe });
    defer r.deinit();
    // A long-running cancellation target; assertions use owner boundaries, not delays.
    try testWatches(&r, &.{"exec sleep 60"});
    const running = trace.rows[0].?;
    try r.checkSelection();
    const slot = r.slots.get(0).?;
    const prompt = try a.dupe(u8, r.prompt);
    try r.install(.{ .model = "B", .effort = .high });
    try t.expectEqualStrings(prompt, r.prompt);
    try t.expect(r.opts.canTask() and r.slots.get(0).? == slot and !slot.stop.load(.acquire));
    try t.expect(running.state == .running and running.start_ms == r.slots.get(0).?.start_ms);
    const g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell };
    r.planning = &batch.plan;
    defer r.planning = null;
    defer batch.plan.discard(&r.slots);
    try TaskTrace.stage(&r, a, &batch, 1, null, "echo\n界\x1b" ++ @as([160]u8, @splat('x')));
    const first = trace.rows[1].?;
    try t.expect(first.state == .staged and first.start_ms == null and first.timeout_s == 60);
    try TaskTrace.stage(&r, a, &batch, 2, first.id, "second");
    const second = trace.rows[1].?;
    try t.expect(second.id.call == 2 and second.id.op == 2);
    try t.expectEqualStrings("second", std.mem.sliceTo(&second.command, 0));
    const saved = std.mem.sliceTo(&first.command, 0);
    try t.expect(std.unicode.utf8ValidateSlice(saved) and std.mem.endsWith(u8, saved, "…") and std.mem.findAny(u8, saved, "\n\x1b") == null);
    try TaskTrace.stage(&r, a, &batch, 3, second.id, null);
    try t.expect(trace.rows[1] == null);
    try TaskTrace.stage(&r, a, &batch, 4, null, "third");
    try Controls.command(&r, .{ .bg = .{ .cancel = trace.rows[1].?.id } });
    try t.expect(trace.rows[1] == null);
    try TaskTrace.stage(&r, a, &batch, 5, running.id, null);
    try t.expect(trace.rows[0].?.state == .cancel_requested and trace.rows[0].?.cancel_staged);
    try Controls.command(&r, .cancel);
    try t.expectError(error.Reconciled, Controls.reconcileTo(&r, Controls.takeTarget(&r).?, &batch));
    try t.expectEqualDeep(running, trace.rows[0].?);
    try r.post(.segment);
    try r.drainCommands();
    try t.expectEqualDeep(running, trace.rows[0].?);
    try r.post(.clear);
    try r.drainCommands();
    try t.expect(trace.rows[0] == null and r.session.meta.pending_bg.len == 0 and r.session.meta.head == .root);
}

test "task projection preserves staged revocations if cancel all fails to mark running slots" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var trace: TaskTrace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &trace, .tasks = TaskTrace.observe });
    defer r.deinit();
    try testWatches(&r, &.{"exec sleep 60"});
    const g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell };
    r.planning = &batch.plan;
    defer r.planning = null;
    defer batch.plan.discard(&r.slots);
    try TaskTrace.stage(&r, a, &batch, 1, null, "staged");
    try t.expect(trace.rows[1].?.state == .staged);
    r.session.usable = false;
    try t.expectError(error.ReopenRequired, Controls.command(&r, .{ .bg = .all }));
    r.session.usable = true;
    try t.expect(trace.rows[0].?.state == .running and trace.rows[1] == null);
    try Controls.command(&r, .{ .bg = .{ .cancel = trace.rows[0].?.id } });
    try t.expect(trace.rows[0].?.state == .cancel_requested and !trace.rows[0].?.cancel_staged);
    try t.expect(r.session.meta.pending_bg[0].cancel_requested);
}

test "task readiness is one non-consuming edge per complete token and survives failed settlement" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    try testWatches(&r, &.{"true"}); // missing PATH -> spawn_failed
    const slot = r.slots.get(0).?;
    slot.awaitWorker();
    var stale = slot.token;
    stale.generation += 1;
    try t.expect(!r.queue.complete(t.io, stale));
    slot.token = stale;
    const state = try Tasks.table(&r, t.allocator);
    defer t.allocator.free(state);
    try t.expect(state[0].state == .running);
    slot.token = r.session.local.get(0).?;
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = 1 };
    try r.queue.post(t.io, r.gpa, .{ .key = key, .data = .{ .ended = .model } });
    var done: Io.Future(void) = .{ .any_future = null, .result = {} };
    // Activation can already see .ready. Observe only the pending mailbox edge in wait.
    var trace: TaskTrace = .{};
    r.observer = .{ .ptr = &trace, .tasks = TaskTrace.observe };
    _ = try Turn.wait(&r, key, .model, &done);
    try t.expect(trace.rows[0].?.state == .ready and slot.phase == .running);
    try t.expectEqual(1, r.queue.completions(t.io).ready);
    try t.expectEqual(0, r.queue.len);
    slot.result.?.exit_code = 7;
    try r.post(.clear);
    const head = r.session.meta.head;
    try t.expectError(error.InvalidBackground, r.drainCommands());
    try t.expect(slot.phase == .joined and trace.rows[0].?.state == .ready and r.session.meta.head == head);
    try t.expectEqual(0, r.queue.completions(t.io).ready);
    slot.result.?.exit_code = null;
    try t.expect(try r.drainBackground());
    try t.expect(trace.rows[0] == null);
}

const SteeringTrace = struct {
    runtime: *Runtime = undefined,
    view: SteeringView = .{},
    copies: usize = 0,
    misses: usize = 0,
    attempts: usize = 0,
    mode: enum { plain, last, model, exec, timer, fail_cwd } = .plain,

    fn project(ptr: *anyopaque, v: SteeringView, _: bool) void {
        const s: *@This() = @ptrCast(@alignCast(ptr));
        s.view = v;
    }

    fn take(ptr: *anyopaque, _: u64, msg: ?[]const u8) bool {
        const s: *@This() = @ptrCast(@alignCast(ptr));
        if (msg == null) {
            s.misses += 1;
            return false;
        }
        s.copies += 1;
        return true;
    }

    fn receive(ptr: *anyopaque, e: Report) !void {
        const s: *@This() = @ptrCast(@alignCast(ptr));
        const r = s.runtime;
        if (e == .connecting) {
            s.attempts += 1;
            if (s.attempts > 1) return error.UnexpectedRequest;
        }
        if (s.mode == .fail_cwd and e == .cwd) {
            try std.testing.expect(r.steered == 0 and !r.held and s.view.len == 0);
            return error.ObserverRejected;
        }
        if (s.mode == .last) {
            if (e == .connecting) try r.post(.{ .steer = "last" });
            if (e == .budget) {
                try std.testing.expectEqual(1, r.steered);
                try r.post(.{ .recall = .{ .tail = Controls.tailId(r), .request = 1 } });
            }
        }
        if ((s.mode == .model and e == .connecting) or (s.mode == .exec and e == .tool_started) or (s.mode == .timer and e == .retrying)) {
            try r.post(.{ .steer = "A" });
            try r.post(.{ .steer = "B" });
            try r.post(.cancel);
        }
    }

    fn observer(s: *@This()) Observer {
        return .{ .ptr = s, .steering = project, .recall = take, .receive = receive };
    }
};

test "recall checks the exact tail across consumption, equal text and a new id" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const env = std.process.Environ.Map.init(a);
    var trace: SteeringTrace = .{};
    var opts = test_advisor;
    opts.link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse };
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, trace.observer());
    defer r.deinit();
    trace.runtime = &r;
    try r.post(.{ .steer = "first-A" });
    const first = r.mail().tail;
    try r.post(.{ .steer = "last-B" });
    try r.post(.{ .recall = .{ .tail = r.mail().tail, .request = 1 } });
    var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, null);
    const body = try peer.await(t.io);
    try t.expect(std.mem.count(u8, body, "first-A") == 1 and std.mem.find(u8, body, "last-B") == null);
    try t.expect(trace.copies == 1 and r.steered == 0 and trace.view.len == 0);
    try r.post(.{ .steer = "first-A" });
    const fresh = r.mail().tail;
    try t.expect(fresh > first);
    try r.post(.{ .recall = .{ .tail = first, .request = 2 } });
    try r.drainCommands();
    try t.expect(trace.copies == 1 and trace.misses == 1 and Controls.tailId(&r) == fresh and trace.view.items[0].id == fresh);
}

test "recall of the last item between commit and next Guard finishes the turn" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const env = std.process.Environ.Map.init(a);
    var trace: SteeringTrace = .{ .mode = .last };
    var opts = test_advisor;
    opts.link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse };
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, trace.observer());
    defer r.deinit();
    trace.runtime = &r;
    var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "once");
    _ = try peer.await(t.io);
    try t.expect(trace.copies == 1 and trace.attempts == 1 and r.steered == 0);
    try t.expect(r.session.meta.status == .done and r.session.meta.auto_used == 0 and !r.session.active);
}

test "interactive model exec and retry cancellation park A B until C resumes FIFO" {
    const t = std.testing;
    for ([_]@FieldType(SteeringTrace, "mode"){ .model, .exec, .timer }) |mode| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var opts = test_advisor;
        opts.link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse, .policy = .{ .initial_delay_ms = 0, .max_attempts = 2 } };
        var trace: SteeringTrace = .{ .mode = mode };
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, trace.observer());
        defer r.deinit();
        trace.runtime = &r;
        r.armed = true;
        const cmd =
            \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"true\"}"}
        ;
        {
            // Nobody answers the model request: an answer could come before the cancel.
            var peer = if (mode == .model) null else try t.io.concurrent(TestPeer.respond, .{ &listener, a, if (mode == .timer) std.http.Status.service_unavailable else std.http.Status.ok, if (mode == .exec) cmd else "" });
            defer if (peer) |*p| {
                _ = p.cancel(t.io) catch {};
            };
            try t.expectError(error.Canceled, r.run(.human, "cancel me"));
        }
        try t.expect(r.held and trace.view.held and r.steered == 2 and trace.view.len == 2);
        try t.expect(!r.armed and !r.canAutoWake() and r.session.meta.intents.len == 0 and r.session.meta.status == .idle);
        try r.run(.background, null);
        try r.run(.human, null);
        try t.expect(trace.attempts == 1 and r.session.meta.auto_used == 0);
        // Use a fresh listener: a canceled model connect may remain in the backlog.
        var next = try addr.listen(t.io, .{});
        defer next.deinit(t.io);
        var link = opts.link;
        link.url = try a.print("http://127.0.0.1:{d}/responses", .{next.socket.address.getPort()});
        r.link.deinit();
        r.link = try tr.Session.init(t.allocator, t.io, link);
        trace.mode = .plain;
        trace.attempts = 0;
        var peer = try t.io.concurrent(TestPeer.receive, .{ &next, a, "" });
        defer _ = peer.cancel(t.io) catch {};
        try r.post(.{ .steer = "C" });
        try r.run(.human, null);
        const body = try peer.await(t.io);
        try t.expectEqual(4, std.mem.count(u8, body, "\"role\":\"user\""));
        const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object.get("input").?.array.items;
        try t.expectEqualStrings("cancel me", items[0].object.get("content").?.string);
        if (mode == .exec) {
            try t.expectEqualStrings("one", items[1].object.get("call_id").?.string);
            try t.expectEqualStrings("one", items[2].object.get("call_id").?.string);
            try t.expect(items[2].object.contains("output")); // the cancel can come before or after the process
        } else try t.expectEqualStrings("(no answer yet)\n\n[The user interrupted this response here.]", items[1].object.get("content").?.string);
        try t.expectEqual(@as(usize, if (mode == .exec) 7 else 6), items.len); // with one background notice
        const nodes = r.session.tree().nodes;
        for (nodes[nodes.len - 4 .. nodes.len - 1], [_][]const u8{ "A", "B", "C" }, 0..) |node, text, i| {
            try t.expectEqualStrings(text, items[items.len - 3 + i].object.get("content").?.string);
            try t.expectEqualStrings(text, node.kind.user_message.text);
            try t.expect(node.kind.user_message.source == .steer);
        }
        try t.expect(!r.held and r.steered == 0 and trace.attempts == 1 and r.session.meta.auto_used == 0);
    }
}

/// The command ran and was reaped, but its status was lost.
fn loseStatus(ptr: ?*anyopaque, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    _ = try std.testing.io.vtable.childWait(ptr, child);
    return error.Unexpected;
}

test "a Bash call that never started is a failed result; one that may have run still blocks" {
    const t = std.testing;
    const Fault = enum { command, name, path, loop, lost };
    for (std.enums.values(Fault)) |fault| {
        errdefer std.debug.print("fault={t}\n", .{fault});
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH").?);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", .{
            .model = "fixture",
            .session_id = "local",
            .link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .sse },
        }, false, .{});
        defer r.deinit();
        if (fault == .loop) try tmp.dir.symLink(t.io, "loop", "loop", .{});
        var ops = t.io.vtable.*;
        if (fault == .lost) {
            ops.childWait = loseStatus;
            r.io.vtable = &ops;
        }
        // macOS counts the environment too. A provider call is capped at 1 MiB, so pad there.
        const long = try a.alloc(u8, if (builtin.os.tag == .linux) 200_000 else 900_000);
        @memset(long, 'x');
        if (builtin.os.tag != .linux and fault == .command) try env.put("PAD", long[0..200_000]);
        const item = try std.json.Stringify.valueAlloc(a, .{
            .type = "function_call",
            .name = "bash",
            .call_id = "call",
            .arguments = try std.json.Stringify.valueAlloc(a, .{
                .command = if (fault == .command) try a.print(": {s}", .{long}) else "true",
                .cwd = switch (fault) {
                    .command, .lost => "/",
                    .name => try a.print("/{s}", .{long[0..300]}),
                    .path => try std.mem.replaceOwned(u8, a, long[0..5000], "xx", "/x"),
                    .loop => try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "loop" }),
                },
            }, .{}),
        }, .{});
        const Peer = struct {
            fn serve(l: *Io.net.Server, mem: A, call: []const u8) ![]const u8 {
                _ = try TestPeer.receive(l, mem, call);
                return TestPeer.receive(l, mem, "");
            }
        };
        var peer = try t.io.concurrent(Peer.serve, .{ &listener, a, item });
        defer _ = peer.cancel(t.io) catch {};
        if (fault == .lost) {
            try t.expectError(error.Unexpected, r.run(.human, "go"));
            try t.expectEqual(1, r.session.meta.intents.len);
            try t.expectError(error.EffectsUnknown, r.run(.human, "again"));
            continue;
        }
        try r.run(.human, "go");
        const input = (try std.json.parseFromSliceLeaky(std.json.Value, a, try peer.await(t.io), .{})).object.get("input").?.array.items;
        const output = input[input.len - 1].object.get("output").?.string;
        try t.expect(std.mem.startsWith(u8, output, switch (fault) {
            .command => try a.print("CommandTooLong: the command is {d} bytes; ", .{long.len + 2}),
            .name, .path => "CwdTooLong: the working directory path",
            .loop => if (builtin.os.tag == .linux) "SymLinkLoop" else "", // posix_spawn does not name it
            .lost => unreachable,
        }));
        try t.expect(r.session.meta.intents.len == 0 and r.session.meta.status == .done);
        const tool = for (r.session.tree().nodes) |node| {
            if (node.kind == .tool_exec) break node.kind.tool_exec;
        } else return error.MissingResult;
        try t.expect(tool.state() == .failed and tool.exit_code == null);
    }
}

test "saturated cancellation parks earlier steering mail; hard navigation invalidates before failing reports" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var trace: SteeringTrace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, trace.observer());
    defer r.deinit();
    trace.runtime = &r;
    try r.post(.{ .steer = "prior" });
    try r.drainCommands();
    try r.post(.{ .steer = "in flight" });
    for (1..252) |_| try r.post(.{ .retry = null });
    for (0..2) |_| try r.post(.{ .bg = .all });
    try r.post(.cancel);
    try t.expect(r.queue.cancel_pending);
    try r.drainCommands();
    try t.expect(r.steered == 2 and r.held and trace.view.held);
    try r.post(.{ .rewind = @fromBackingInt(999) });
    try t.expectError(error.NotCommittedBoundary, r.drainCommands());
    try t.expect(r.steered == 2 and r.held);
    for ([_]Command{ .{ .rewind = .root }, .{ .branch = .{ .name = "next" } }, .clear, .segment }) |nav| {
        try r.post(.{ .steer = "unsent" });
        try r.post(.cancel);
        try r.drainCommands();
        try t.expect(r.held);
        const old = Controls.tailId(&r);
        trace.mode = .fail_cwd;
        try r.post(nav);
        try r.post(.{ .recall = .{ .tail = old, .request = old } });
        try t.expectError(error.ObserverRejected, r.drainCommands());
        trace.mode = .plain;
        try r.drainCommands();
        try t.expect(r.mail().tail == 0 and trace.copies == 0 and !r.held);
    }
}

test "cancel fence parks inputs even if joined exec artifact cleanup fails before reconcile" {
    const t = std.testing;
    const Fault = struct {
        fn receive(ptr: *anyopaque, e: Report) !void {
            const trace: *SteeringTrace = @ptrCast(@alignCast(ptr));
            const r = trace.runtime;
            try SteeringTrace.receive(ptr, e);
            if (e == .tool_started) {
                // The placeholder is open but the child has not yet launched.
                // Its missing name will fail deleteFile after the receipt joins.
                var buf: [128]u8 = undefined;
                const path = try std.fmt.bufPrint(&buf, "artifacts/{d}-{s}.log", .{ @backingInt(r.session.meta.epoch), m.BlobHash.of(e.tool_started).hex() });
                try r.session.dir.deleteFile(r.io, path);
                for ([_][]const u8{ "A", "B", "edit me" }) |text| try r.post(.{ .steer = text });
                try r.post(.cancel);
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var opts = test_advisor;
    opts.link = .{ .mode = .sse, .key = "fixture", .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}) };
    var trace: SteeringTrace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, trace.observer());
    defer r.deinit();
    trace.runtime = &r;
    r.observer.receive = Fault.receive;
    r.armed = true;
    const epoch = r.epoch;
    const cmd =
        \\{"type":"function_call","name":"bash","call_id":"cleanup","arguments":"{\"command\":\"true\"}"}
    ;
    {
        var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, cmd });
        defer _ = peer.cancel(t.io) catch {};
        try t.expectError(error.FileNotFound, r.run(.human, "original"));
        _ = try peer.await(t.io);
    }
    try t.expect(r.epoch != epoch and r.session.usable and !r.session.active and !r.session.unknown());
    try t.expect(r.held and trace.view.held and trace.view.len == 3 and !r.armed);
    try r.drainCommands();
    try r.run(.human, null);
    try r.run(.background, null);
    try t.expect(trace.attempts == 1 and r.session.meta.auto_used == 0);
    try r.post(.{ .recall = .{ .tail = Controls.tailId(&r), .request = 1 } });
    try r.drainCommands();
    try t.expect(trace.copies == 1 and r.steered == 2 and r.held);
    trace.attempts = 0;
    var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
    defer _ = peer.cancel(t.io) catch {};
    try r.post(.{ .steer = "C" });
    try r.run(.human, null);
    const body = try peer.await(t.io);
    const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object.get("input").?.array.items;
    try t.expectEqual(3, std.mem.count(u8, body, "\"role\":\"user\""));
    for (items[items.len - 3 ..], [_][]const u8{ "A", "B", "C" }) |item, want| try t.expectEqualStrings(want, item.object.get("content").?.string);
    try t.expect(!r.held and r.steered == 0 and trace.attempts == 1);
}

test "joining observes late background readiness once before exec ends without consuming controls or receipts" {
    const t = std.testing;
    const Join = struct {
        signal: Io.Event = .unset,
        edges: usize = 0,

        fn observe(ptr: *anyopaque, tasks: TaskViews) void {
            const j: *@This() = @ptrCast(@alignCast(ptr));
            if (tasks.rows.len != 0 and tasks.rows[0].state == .ready) {
                j.edges += 1;
                j.signal.set(t.io);
            }
        }

        fn reap(j: *@This(), pub_: Publish) void {
            defer pub_.end(.exec);
            // Bound a regression that would otherwise wait forever for .ended.
            j.signal.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var j: Join = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), test_advisor, false, .{ .ptr = &j, .tasks = Join.observe });
    defer r.deinit();
    try testWatches(&r, &.{"until test -e release; do sleep .01; done"});
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = 1 };
    try Controls.command(&r, .cancel);
    try r.post(.{ .retry = false });
    try t.expect(r.target != null and r.queue.completions(t.io).ready == 0);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "release", .data = "" });
    var f = try t.io.concurrent(Join.reap, .{ &j, Publish{ .rt = &r, .key = key } });
    _ = try Turn.wait(&r, key, .exec, &f);
    try t.expectEqual(1, j.edges);
    try t.expect(r.queue.len == 1 and r.queue.items[0].data.command == .retry);
    try t.expect(r.queue.completions(t.io).ready == 1 and r.slots.get(0).?.phase == .running);
    try t.expect(r.session.meta.pending_bg.len == 1);
    r.observer.tasks = null;
    try t.expect(try r.drainBackground());
}

test "the plan file is read only from a regular file, never through a symlink" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var r: Runtime = undefined;
    r.io = t.io;
    r.session.working = tmp.dir;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere.md", .data = "- [>] leak\n" });
    try tmp.dir.symLink(t.io, "elsewhere.md", todo_file, .{});
    try t.expectEqualStrings("", r.readTodo(&buf));
    try tmp.dir.deleteFile(t.io, todo_file);
    try tmp.dir.writeFile(t.io, .{ .sub_path = todo_file, .data = "- [>] plan\n" });
    try t.expectEqualStrings("- [>] plan\n", r.readTodo(&buf));
}

test "a fork retains lineage usage but starts with a fresh cache key and run limits" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var failure: ForkFailure = .{};
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const src = try tmp.dir.createDirPathOpen(t.io, ledgerOpts.session_id, .{});
    defer src.close(t.io);
    const env = std.process.Environ.Map.init(t.allocator);
    var source = try init(t.allocator, t.io, src, &env, "/", ledgerOpts, false, .{});
    defer source.deinit();
    const g = try source.session.begin(ar.allocator(), .human);
    _ = try source.session.commit(g, &.{.{ .model_turn = .{ .usage = .{ .input = 12, .cost_microusd = 50 } } }}, 1);
    var opts = ledgerOpts;
    opts.limits = .{ .hard = true, .max_turns = 1, .max_cost_microusd = 1 };
    opts.session_id = try inventory.newId(ar.allocator(), t.io);
    const copy = try tmp.dir.createDirPathOpen(t.io, opts.session_id, .{});
    defer copy.close(t.io);
    try fork(t.allocator, t.io, src, ledgerOpts.session_id, copy, &failure);
    var child = try init(t.allocator, t.io, copy, &env, "/", opts, true, .{});
    defer child.deinit();
    try t.expect(!std.mem.eql(u8, child.opts.session_id, source.opts.session_id));
    try t.expectEqualStrings(opts.session_id, child.link.opts.session_id.?);
    try t.expectEqualStrings(source.opts.session_id, child.session.meta.fork.?.session);
    try t.expectEqual(1, child.session.meta.usage.turn);
    try t.expectEqual(50, child.session.meta.usage.cost_microusd.?);
    const limits = Accounting.limitView(&child, child.costs());
    try t.expectEqual(0, limits.own.turns);
    try t.expectEqual(0, limits.total_cost_microusd.?);
    try t.expect(limits.announce.count() == 0);
}

fn testScanWait(comptime step: enum { start, dispatch, retire, reuse }) !void {
    const t = std.testing;
    // Deliver the previous worker's receipt only when the owner actually
    // waits for it. For cancellation, interrupt that same wait instead.
    const Hook = struct {
        threadlocal var owner: ?*Runtime = null;

        fn wait(ctx: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
            const r = owner orelse return t.io.vtable.futexWait(ctx, ptr, expected, timeout);
            const event = if (step == .dispatch) &r.capture.ready else &r.capture.posted;
            if (@intFromPtr(ptr) != @intFromPtr(event)) return t.io.vtable.futexWait(ctx, ptr, expected, timeout);
            owner = null;
            if (step != .reuse) return error.Canceled;
            r.queue.postFiles(t.io, .{ .arena = .init(t.allocator), .value = exec.TurnDiff.failure(error.Canceled) });
            event.set(t.io);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var opts = ledgerOpts;
    opts.record_files = true;
    var hooks = t.io.vtable.*;
    hooks.futexWait = Hook.wait;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    r.io.vtable = &hooks;
    r.capture.worker = .{ .any_future = null, .result = {} };
    r.capture.active = step == .dispatch;
    if (step == .retire) r.capture.head = .root;
    Hook.owner = &r;
    defer Hook.owner = null;
    const result: Io.Cancelable!void = switch (step) {
        .start, .reuse => Files.startFiles(&r),
        .dispatch => Files.checkBaseline(&r),
        .retire => Files.retireFiles(&r),
    };
    try t.expect(Hook.owner == null);
    if (step == .reuse) {
        try result;
        try t.expect(r.capture.active and !r.capture.rejected and r.capture.worker != null);
        try t.expect(!r.mail().files);
    } else try t.expectError(error.Canceled, result);
}

test "turn files propagate cancellation while starting" {
    try testScanWait(.start);
}

test "turn files propagate cancellation before dispatch" {
    try testScanWait(.dispatch);
}

test "turn files propagate cancellation while retiring" {
    try testScanWait(.retire);
}

test "turn files reuse the worker slot released during startFiles" {
    try testScanWait(.reuse);
}

test "turn files keep each head across back-to-back turns" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{ "git", "init", "-q", "repo" } });
    try t.expect(setup.term.success());
    const cwd = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = ledgerOpts;
    opts.record_files = true;
    var r = try init(t.allocator, t.io, tmp.dir, &env, cwd, opts, false, .{});
    defer r.deinit();
    const paths = [_][]const u8{ "first", "second" };
    var heads: [paths.len]m.NodeId = undefined;
    for (&heads, paths, 0..) |*head, path, i| {
        if (i != 0) try r.run(.human, null);
        const g = try r.session.begin(a, .human);
        defer r.session.releaseGuard(g);
        try Files.startFiles(&r);
        try t.expect(r.capture.worker != null);
        try r.capture.ready.wait(t.io);
        var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell, .planned = &.{.{
            .call_id = path,
            .args = .{ .command = try a.print("echo test > {s}", .{path}) },
        }} };
        try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
        const committed = try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = batch.planned } }, .{ .tool_exec = batch.results.items[0] } }, 0);
        try Turn.reportCommit(&r, committed);
        head.* = committed.head;
        r.closeFiles();
        try r.capture.posted.wait(t.io);
    }
    r.shutdownFiles();
    for (heads, paths) |head, path| {
        const files = (try r.journalFiles(a, head)).?;
        try t.expectEqual(.ok, files.state);
        try t.expectEqual(1, files.files.len);
        try t.expectEqualStrings(path, files.files[0].path);
        try t.expectEqual(.A, files.files[0].status);
    }
}

/// A repository beside its session, with other programs writing into it between commands.
const OwnFiles = struct {
    const t = std.testing;
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    r: Runtime,
    guard: Store.Guard = undefined,
    /// Another program writes this file once the named call has finished.
    between: ?struct { call: []const u8, path: []const u8 } = null,
    move: bool = false,

    fn init(f: *OwnFiles) !void {
        f.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator), .env = undefined, .r = undefined };
        const a = f.arena.allocator();
        // This git logs each status scan. It fails or hangs the scan on request.
        const setup = try std.process.run(a, t.io, .{ .cwd = .{ .dir = f.tmp.dir }, .argv = &.{
            "bash", "-ec",
            \\git init -q repo; mkdir bin
            \\printf '#!/bin/sh\ncase "$*" in *status*) echo >> "%s/scans"; if test -f "%s/fail"; then exit 1; fi; if test -f "%s/slow"; then exec sleep 10; fi;; esac\nexec "%s" "$@"\n' "$PWD" "$PWD" "$PWD" "$(command -v git)" > bin/git
            \\chmod +x bin/git
        } });
        try t.expect(setup.term.success());
        const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        f.env = .init(a);
        try f.env.put("PATH", try a.print("{s}/bin:{s}", .{ root, t.environ.getPosix("PATH").? }));
        var opts = test_advisor;
        opts.record_files = true;
        f.r = try Runtime.init(t.allocator, t.io, f.tmp.dir, &f.env, try a.print("{s}/repo", .{root}), opts, false, .{ .ptr = f, .receive = receive, .movable = movable });
    }

    fn deinit(f: *OwnFiles) void {
        f.r.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn receive(ptr: *anyopaque, e: Runtime.Report) !void {
        const f: *OwnFiles = @ptrCast(@alignCast(ptr));
        const next = f.between orelse return;
        if (e == .tool_finished and std.mem.eql(u8, e.tool_finished, next.call)) try f.foreign(next.path);
    }

    fn movable(ptr: *anyopaque, info: Runtime.Movable) !void {
        const f: *OwnFiles = @ptrCast(@alignCast(ptr));
        if (f.move) try f.r.moveToBackground(info.token);
    }

    fn write(f: *OwnFiles, path: []const u8) !void {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "x\n" });
    }

    /// The pauses keep the write clear of the periods around it, however slow the host is.
    fn foreign(f: *OwnFiles, path: []const u8) !void {
        try Io.sleep(t.io, .fromMilliseconds(100), .awake);
        try f.write(path);
        try Io.sleep(t.io, .fromMilliseconds(100), .awake);
    }

    fn begin(f: *OwnFiles) !void {
        f.guard = try f.r.session.begin(f.arena.allocator(), .human);
        try Files.startFiles(&f.r);
    }

    fn ready(f: *OwnFiles) !void {
        try f.r.capture.ready.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } });
    }

    fn end(f: *OwnFiles, calls: []const m.Call) !m.TurnFiles {
        const a = f.arena.allocator();
        const r = &f.r;
        var batch: Batch = .{ .guard = f.guard, .shell = f.guard.snapshot.shell, .planned = calls };
        try Turn.dispatch(r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
        var nodes: std.ArrayList(m.NodeKind) = .empty;
        try nodes.append(a, .{ .model_turn = .{ .tool_calls = calls } });
        for (batch.results.items) |result| try nodes.append(a, .{ .tool_exec = result });
        const committed = try r.session.commit(batch.guard, nodes.items, if (calls.len == 0) 1 else 0);
        try Turn.reportCommit(r, committed);
        // The model is thinking. A background task may still be writing.
        try f.write("go");
        for (r.slots.order.items) |i| r.slots.get(i).?.awaitWorker();
        try f.foreign("repo/after");
        r.closeFiles();
        r.shutdownFiles();
        r.session.releaseGuard(f.guard);
        const files = (try r.journalFiles(a, committed.head)).?;
        try t.expectEqual(.ok, files.state);
        try t.expectEqual(null, files.reason);
        return files;
    }

    fn expect(files: m.TurnFiles, paths: []const []const u8) !void {
        for (files.files[0..@min(files.files.len, paths.len)], paths[0..@min(files.files.len, paths.len)]) |file, path| try t.expectEqualStrings(path, file.path);
        try t.expectEqual(paths.len, files.files.len);
    }
};

test "turn files leave out changes made before, between and after the turn's commands" {
    var f: OwnFiles = undefined;
    try f.init();
    defer f.deinit();
    try f.begin();
    try f.ready();
    try f.foreign("repo/before");
    f.between = .{ .call = "one", .path = "repo/between" };
    try OwnFiles.expect(try f.end(&.{
        .{ .call_id = "one", .args = .{ .command = "sleep .1; echo x > one" } },
        .{ .call_id = "two", .args = .{ .command = "sleep .1; echo x > two; touch -t 200001010000 two" } },
    }), &.{ "one", "two" });
}

test "turn files list what a background task or a moved call writes while the model is thinking" {
    const wait = "while [[ ! -e ../go ]]; do sleep .01; done; echo x > ";
    for ([_]bool{ false, true }) |move| {
        var f: OwnFiles = undefined;
        try f.init();
        defer f.deinit();
        f.move = move;
        if (!move) try testWatches(&f.r, &.{wait ++ "task"}); // from an earlier turn
        try f.begin();
        try f.ready();
        const calls: []const m.Call = if (move) &.{.{ .call_id = "call", .args = .{ .command = wait ++ "task", .timeout_s = 60 } }} else &.{};
        try OwnFiles.expect(try f.end(calls), &.{"task"});
        try std.testing.expectEqual(1, f.r.slots.order.items.len);
    }
}

test "turn files are empty without an end scan when no command ran" {
    const t = std.testing;
    for ([_]enum { idle, launch, next, fail, late }{ .idle, .launch, .next, .fail, .late }) |case| {
        var f: OwnFiles = undefined;
        try f.init();
        defer f.deinit();
        if (case == .next) {
            try f.begin();
            try f.ready();
            try OwnFiles.expect(try f.end(&.{.{ .call_id = "one", .args = .{ .command = "sleep .1; echo x > one" } }}), &.{"one"});
            try f.tmp.dir.deleteFile(t.io, "scans");
        }
        if (case == .fail) try f.write("fail");
        if (case == .late) try f.write("slow");
        try f.begin();
        if (case != .late) try f.ready();
        try f.foreign("repo/before");
        const missing = [_]m.Call{.{ .call_id = "missing", .args = .{ .command = "true", .cwd = "missing" } }};
        try OwnFiles.expect(try f.end(if (case == .launch) &missing else &.{}), &.{});
        const scans = try f.tmp.dir.readFileAlloc(t.io, "scans", f.arena.allocator(), .unlimited);
        try t.expectEqual(1, std.mem.count(u8, scans, "\n"));
    }
}

test "turn files reject a late baseline and retire unfinished work on its original head" {
    const t = std.testing;
    const Trace = struct {
        reports: usize = 0,
        head: m.NodeId = .root,
        reason: ?[]const u8 = null,
        wake: Io.Event = .unset,

        fn waitProbe(dir: Io.Dir) !void {
            for (0..1000) |_| {
                dir.access(t.io, "probing", .{}) catch {
                    try Io.sleep(t.io, .fromMilliseconds(1), .awake);
                    continue;
                };
                return;
            }
            return error.ProbeNotStarted;
        }

        fn notify(ptr: *anyopaque) void {
            const trace: *@This() = @ptrCast(@alignCast(ptr));
            trace.wake.set(t.io);
        }

        fn files(ptr: *anyopaque, result: m.TurnFiles) void {
            const trace: *@This() = @ptrCast(@alignCast(ptr));
            trace.reports += 1;
            trace.head = result.head;
            trace.reason = result.reason;
        }
    };
    const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } };
    for ([_]enum { late, rewind, next, idle }{ .late, .rewind, .next, .idle }) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
        const setup = try std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{
            "bash", "-ec",
            \\git init -q; echo '*' > .git/info/exclude
            \\printf '#!/bin/sh\ncase "$*" in *status*) if test -f "%s/slow"; then if test -f "%s/eof"; then exec >&-; fi; touch "%s/probing"; exec sleep 10; fi;; esac\nexec "%s" "$@"\n' "$PWD" "$PWD" "$PWD" "$(command -v git)" > git
            \\chmod +x git
        } });
        try t.expect(setup.term.success());
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", try a.print("{s}:{s}", .{ cwd, t.environ.getPosix("PATH").? }));
        var trace: Trace = .{};
        var limited = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(1) });
        defer limited.deinit();
        const io = if (case == .idle) limited.io() else t.io;
        var r = try init(t.allocator, io, tmp.dir, &env, cwd, ledgerOpts, false, .{
            .ptr = &trace,
            .notifyIdle = Trace.notify,
            .files = Trace.files,
        });
        defer r.deinit();
        const g = try r.session.begin(a, .human);
        defer r.session.releaseGuard(g);
        if (case == .next) try tmp.dir.writeFile(t.io, .{ .sub_path = "eof", .data = "" });
        if (case == .late) try tmp.dir.writeFile(t.io, .{ .sub_path = "slow", .data = "" });
        try Files.startFiles(&r);
        if (case != .late) {
            try r.activity.enter(t.io);
            r.activity.leave(t.io, true);
            try r.capture.ready.waitTimeout(t.io, limit);
            if (case != .idle) try tmp.dir.writeFile(t.io, .{ .sub_path = "slow", .data = "" });
        }
        const committed = if (case == .late) late: {
            try Trace.waitProbe(tmp.dir);
            var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell, .planned = &.{.{
                .call_id = "first",
                .args = .{ .command = "true" },
            }} };
            try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
            try t.expect(r.capture.rejected);
            break :late try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = batch.planned } }, .{ .tool_exec = batch.results.items[0] } }, 0);
        } else try r.session.commit(g, &.{.{ .model_turn = .{} }}, 1);
        try Turn.reportCommit(&r, committed);
        r.closeFiles();
        if (case != .idle) {
            if (case != .late) try Trace.waitProbe(tmp.dir);
            switch (case) {
                .late => {},
                .rewind => {
                    try r.post(.clear);
                    try r.drainCommands();
                    try t.expectEqual(m.NodeId.root, r.session.meta.head);
                },
                .next => try r.run(.human, null),
                .idle => unreachable,
            }
            try t.expectEqualStrings("scan incomplete", trace.reason.?);
        }
        const cancel_limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } };
        try trace.wake.waitTimeout(t.io, if (case == .idle) limit else cancel_limit);
        if (case == .idle) {
            try t.expectEqual(0, trace.reports);
            try t.expect(r.mail().work);
        }
        try r.drainCommands();
        try t.expectEqual(1, trace.reports);
        if (case == .idle) try t.expectEqual(null, trace.reason);
        try t.expectEqual(committed.head, trace.head);
        try t.expect(r.capture.worker == null);
    }
}

test "turn files start no worker without a consumer and support a recorder alone" {
    const t = std.testing;
    for ([_]bool{ false, true }) |record| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        var opts = ledgerOpts;
        opts.record_files = record;
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        try Files.startFiles(&r);
        try t.expectEqual(record, r.capture.active);
        try t.expectEqual(record, r.capture.worker != null);
    }
}

test "a burst of 257 reverse completions does not occupy mail or repeat a ready edge" {
    const t = std.testing;
    var q: Mail = .{};
    defer q.clear(t.io, t.allocator);
    defer q.deinitTasks(t.allocator);
    try q.reserve(t.io, t.allocator, 257);
    var token: m.task.Token = .{ .slot = 0, .generation = 1, .control = 2, .id = m.BlobHash.of("id"), .origin_head = @fromBackingInt(2), .branch = m.BlobHash.of("main") };
    for (0..257) |i| {
        token.slot = @intCast(i);
        q.expect(t.io, token);
    }
    for (0..257) |i| {
        token.slot = @intCast(256 - i);
        var stale = token;
        stale.control += 1;
        try t.expect(!q.complete(t.io, stale));
        try t.expect(q.complete(t.io, token));
        try t.expect(!q.complete(t.io, token));
    }
    try t.expectEqual(257, q.completions(t.io).watermark);
    try t.expectEqual(0, q.len);
    try t.expect((try q.take(t.io, .model, false)).data == .background_ready);
}

test "task window requests coalesce at the latest cursor before checking capacity" {
    const t = std.testing;
    var q: Mail = .{};
    const key: Mail.Key = .{ .epoch = .initial, .attempt = 0 };
    for ([_]u32{ 100, 100, 200 }) |cursor| {
        try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .{ .task_window = cursor } } });
    }
    try t.expectEqual(1, q.len);
    try t.expectEqual(200, q.items[0].data.command.task_window);
    for (0..251) |_| try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .{ .retry = null } } });
    try q.post(t.io, t.allocator, .{ .key = key, .data = .{ .command = .{ .task_window = 0 } } });
    try t.expectEqual(252, q.len);
    try t.expectEqual(0, q.items[0].data.command.task_window);
}

test "task window requests do not block same-turn steering or let it cross navigation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var opts = test_advisor;
    opts.interactive = false;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    try r.post(.{ .task_window = 100 });
    try r.post(.{ .steer = "now" });
    try r.post(.clear);
    try r.post(.{ .steer = "later" });

    try t.expect(try r.takeSteering());
    try t.expectEqual(1, r.steered);
    try t.expectEqualStrings("now", r.steering[0].text);
    try t.expectEqual(3, r.queue.len);
    try t.expectEqual(100, r.queue.items[0].data.command.task_window);
    try t.expect(r.queue.items[1].data.command == .clear);
    try t.expectEqualStrings("later", r.queue.items[2].data.command.steer);
}

fn expectWindowWait(kind: Mail.Kind) !void {
    const t = std.testing;
    const Probe = struct {
        delivered: Io.Event = .unset,
        received: usize = 0,

        fn observe(ptr: *anyopaque, _: TaskViews) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.delivered.set(t.io);
        }

        fn run(self: *@This(), pub_: Publish, k: Mail.Kind, ticket: tr.Ticket) void {
            defer if (k == .timer) timer(pub_, ticket, 0) else pub_.end(.model);
            // The first callback precedes the cancellation checks. Only a worker
            // that survives them can receive the second window.
            for (0..2) |_| {
                pub_.rt.post(.{ .task_window = 0 }) catch return;
                self.delivered.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return;
                self.delivered.reset();
                self.received += 1;
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var probe: Probe = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &probe, .tasks = Probe.observe });
    defer r.deinit();
    const ticket = r.fence.issue();
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
    if (kind == .model) try Controls.command(&r, .cancel) else r.link.opts.policy.enabled = false;
    var worker = try t.io.concurrent(Probe.run, .{ &probe, Publish{ .rt = &r, .key = key }, kind, ticket });
    const wake = try Turn.wait(&r, key, kind, &worker);
    try t.expectEqual(2, probe.received);
    if (kind == .timer) try (wake orelse return error.Canceled).check();
}

test "task window requests preserve a timer wait with retry disabled" {
    try expectWindowWait(.timer);
}

test "task window requests preserve a model wait with a pending target" {
    try expectWindowWait(.model);
}

test "task window requests notify while idle and during a silent exec without changing the turn" {
    const t = std.testing;
    const Trace = struct {
        delivered: Io.Event = .unset,
        before_end: bool = false,
        windows: usize = 0,
        reports: usize = 0,
        version: u64 = 0,
        cursor: u32 = 0,
        first: ?u32 = null,

        fn observe(ptr: *anyopaque, view: TaskViews) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.windows += 1;
            self.version = view.version;
            self.cursor = view.cursor;
            self.first = if (view.rows.len == 0) null else view.rows[0].slot;
            if (view.cursor == 1) self.delivered.set(t.io);
        }

        fn receive(ptr: *anyopaque, _: Report) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reports += 1;
        }

        fn silent(self: *@This(), pub_: Publish) void {
            defer pub_.end(.exec);
            pub_.rt.post(.{ .task_window = 1 }) catch return;
            // Only the requested window can release the worker before the timeout.
            self.delivered.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return;
            self.before_end = true;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var trace: Trace = .{};
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{ .ptr = &trace, .tasks = Trace.observe, .receive = Trace.receive });
    defer r.deinit();
    for ([_][]const u8{ "bg-2-1-1", "bg-2-2-1" }) |id| {
        _ = try r.slots.add(&r.session, .{ .op = .watch, .id = id, .command = "true", .timeout_s = 5 }, .{ .cwd = "/" }, "/");
    }
    Tasks.refreshTasks(&r);
    const version = trace.version;
    const bytes = try r.session.journal.length(t.io);
    try r.post(.{ .task_window = 0 });
    try r.drainCommands();
    try t.expectEqual(2, trace.windows);
    try t.expectEqual(version, trace.version);
    try t.expectEqual(0, trace.first.?);
    try t.expectEqual(bytes, try r.session.journal.length(t.io));

    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const g = try r.session.begin(ar.allocator(), .human);
    defer r.session.releaseGuard(g);
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = 1 };
    const active_bytes = try r.session.journal.length(t.io);
    for ([_]bool{ false, true }) |joining| {
        const windows = trace.windows;
        if (joining) {
            try Controls.command(&r, .cancel);
            try r.post(.{ .retry = false });
            trace.delivered.reset();
            trace.before_end = false;
        }
        var f = try t.io.concurrent(Trace.silent, .{ &trace, Publish{ .rt = &r, .key = key } });
        _ = try Turn.wait(&r, key, .exec, &f);
        try t.expect(trace.before_end);
        try t.expectEqual(windows + 1, trace.windows);
        try t.expectEqual(version, trace.version);
        try t.expectEqual(1, trace.cursor);
        try t.expectEqual(1, trace.first.?);
        try t.expectEqual(0, trace.reports);
        try t.expectEqual(active_bytes, try r.session.journal.length(t.io));
        try t.expect(r.session.active and r.steered == 0);
    }
    try t.expect(r.queue.len == 1 and r.queue.items[0].data.command == .retry);
}

test "observer windows stop at 100 and keep sparse tasks ordered on reuse" {
    const t = std.testing;
    try t.expect(m.task.capacity >= 65536);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (0..257) |i| {
        const id: m.task.Id = .{ .epoch = 2, .call = @intCast(i + 1), .op = 1 };
        const index = try r.slots.add(&r.session, .{ .op = .watch, .id = try id.text(a), .command = "true", .timeout_s = 5 }, .{ .cwd = "/" }, "/");
        try t.expectEqual(i, index);
    }
    const first = r.taskWindow(0);
    try t.expectEqual(257, first.staged);
    try t.expectEqual(100, first.rows.len);
    const second = r.taskWindow(first.next.?);
    try t.expectEqual(100, second.rows[0].slot);
    const last = r.taskWindow(second.next.?);
    try t.expect(last.next == null and last.rows.len == 57);
    const survivor = r.slots.get(256).?;
    r.slots.release(101, false);
    r.slots.release(5, false);
    r.slots.compact();
    try t.expectEqual(6, r.taskWindow(5).rows[0].slot);
    const hole = try r.slots.add(&r.session, .{ .op = .watch, .id = "bg-3-1-1", .command = "true", .timeout_s = 5 }, .{ .cwd = "/" }, "/");
    try t.expectEqual(5, hole);
    try t.expectEqual(3, r.taskWindow(0).rows[5].id.epoch);
    try t.expect(r.slots.get(256).? == survivor);
}

test "engine restores six unresolved watches as disarmed unknown tasks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    {
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
        defer r.deinit();
        try testWatches(&r, &(@as([6][]const u8, @splat("true"))));
        // Shutdown cannot settle the workers across an open foreground guard.
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        _ = try r.session.begin(ar.allocator(), .human);
    }
    var resumed = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, true, .{});
    defer resumed.deinit();
    const view = resumed.taskWindow(0);
    try t.expectEqual(6, view.rows.len);
    try t.expectEqual(6, view.unknown);
    try t.expect(!resumed.armed and resumed.session.unknown());
    for (view.rows, 0..) |row, i| {
        try t.expectEqual(i, row.slot);
        try t.expectEqual(i + 1, row.id.op);
        try t.expectEqual(.unknown, row.state);
    }
    try Controls.command(&resumed, .ack_effects);
    try t.expectEqual(0, resumed.taskWindow(0).total);
}

test "descriptor exhaustion settles individual watches without aborting registration" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    const old = try std.posix.getrlimit(.NOFILE);
    var limited = old;
    limited.cur = @min(old.cur, 90);
    try std.posix.setrlimit(.NOFILE, limited);
    defer std.posix.setrlimit(.NOFILE, old) catch unreachable;
    const commands: [16][]const u8 = @splat("exec sleep 60");
    try testWatches(&r, &commands);
    for (0..500) |_| {
        if (r.queue.completions(t.io).ready != 0) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expect(r.queue.completions(t.io).ready != 0);
    // A foreground call still needs its handoff, capture file and spawn pipes.
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell, .planned = &.{.{
        .call_id = "next",
        .args = .{ .command = "true" },
    }} };
    try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
    try t.expectEqual(0, batch.results.items[0].exit_code.?);
    _ = try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = batch.planned } }, .{ .tool_exec = batch.results.items[0] } }, 0);
    try t.expect(try r.drainBackground());
    const result = (try r.session.tree().get(r.session.meta.head)).kind.background_result;
    try t.expectEqual(.spawn_failed, result.status);
    try t.expectEqualStrings("fd_headroom", result.cause.?);
    try t.expect(result.headroom.?.use.? + result.headroom.?.need + m.task.Headroom.reserve > limited.cur);
    try t.expect(r.taskWindow(0).running > 0);
    try r.shutdownBackground();
    try t.expectEqual(0, r.session.meta.pending_bg.len);
}

test "archive and spawn refusals settle with their own cause and no rerun" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var hooks = t.io.vtable.*;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/no/such/directory", test_advisor, false, .{});
    defer r.deinit();
    r.session.io.vtable = &hooks;
    for ([_][]const u8{ "FileNotFound", "SystemFdQuotaExceeded" }) |cause| {
        try testWatches(&r, &.{"true"});
        const slot = r.slots.get(0).?;
        try t.expectEqual(r.session.dir.handle, slot.scratch.handle);
        slot.awaitWorker();
        try t.expect(try r.drainBackground());
        const result = (try r.session.tree().get(r.session.meta.head)).kind.background_result;
        try t.expectEqual(.spawn_failed, result.status);
        try t.expectEqualStrings(cause, result.cause.?);
        try t.expect(result.exit_code == null);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const text = try m.feedback.background(arena.allocator(), result);
        try t.expect(std.mem.find(u8, text, cause) != null);
        hooks.dirCreateFile = struct {
            fn refuse(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
                if (std.mem.endsWith(u8, path, ".log")) return error.SystemFdQuotaExceeded;
                return std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
            }
        }.refuse;
    }
}

test "slot 65537 is refused but holes still take priority in ascending order" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    const slots = &r.slots;
    // Model an occupied prefix without allocating 65,533 unrelated workers.
    slots.high = 65533;
    var op: m.task.Op = .{ .op = .watch, .id = "", .command = "true", .timeout_s = 1 };
    for ([_][]const u8{ "bg-2-1-1", "bg-2-1-2", "bg-2-1-3" }, 65533..) |id, i| {
        op.id = id;
        try t.expectEqual(i, try slots.add(&r.session, op, .{ .cwd = "/" }, "/"));
    }
    op.id = "bg-2-1-4";
    try t.expectError(error.TaskLimit, slots.add(&r.session, op, .{ .cwd = "/" }, "/"));
    slots.release(65535, false);
    slots.release(65533, false);
    slots.compact();
    try t.expectEqual(65533, try slots.add(&r.session, op, .{ .cwd = "/" }, "/"));
    try t.expectEqualSlices(u32, &.{ 65533, 65534 }, slots.order.items);
    try t.expectEqual(1, slots.lower(65534));
}

test "background signal 9 is an ordinary settlement with retained start and finish facts" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    try testWatches(&r, &.{ "kill -9 $$", "true" });
    for (0..2) |i| r.slots.get(@intCast(i)).?.awaitWorker();
    try t.expect(try r.drainBackground());
    const nodes = r.session.tree().nodes;
    const killed = nodes[nodes.len - 2].kind.background_result;
    const other = nodes[nodes.len - 1].kind.background_result;
    try t.expectEqual(.signaled, killed.status);
    try t.expectEqual(9, killed.signal.?);
    try t.expectEqual(0, other.exit_code.?);
    try t.expectEqualDeep(killed.start.?, other.start.?);
    try t.expectEqualDeep(killed.finish.?, other.finish.?);
    try t.expectEqual(0, killed.finish.?.running);
}

test "configured max_tasks counts reservations in Set.add and releases them on rollback" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var opts = test_advisor;
    opts.background.max_tasks = 1;
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
    defer r.deinit();
    var op: m.task.Op = .{ .op = .watch, .id = "bg-1-1-1", .command = "true", .timeout_s = 1 };
    const shell: m.ShellSnapshot = .{ .cwd = "/", .env_delta = &.{} };
    const i = try r.slots.add(&r.session, op, shell, "/");
    op.id = "bg-1-1-2";
    try t.expectError(error.TaskLimit, r.slots.add(&r.session, op, shell, "/"));
    r.slots.release(i, false);
    r.slots.compact();
    try t.expectEqual(i, try r.slots.add(&r.session, op, shell, "/"));
    r.slots.release(i, false);
    r.slots.compact();
}

test "S3 exact prefix, one over, early output close, live charge reuse and independent noisy siblings" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var opts = test_advisor;
    opts.background = .{ .archive_max = 5, .archive_total = 7 };
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var r = try init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{});
    defer r.deinit();
    try testWatches(&r, &.{ "printf 12345; exec 1>&- 2>&-; while [[ ! -f release ]]; do sleep .02; done", "printf abcdef; while [[ ! -f release ]]; do sleep .02; done" });
    const end = Io.Clock.awake.now(t.io).toMilliseconds() + 5000;
    while (true) {
        var sum: u64 = 0;
        for (r.slots.order.items) |i| {
            const size = (try tmp.dir.statFile(t.io, r.slots.get(i).?.path, .{})).size;
            try t.expect(size <= 5);
            sum += size;
        }
        try t.expect(sum <= 7);
        if (sum == 7) break;
        if (Io.Clock.awake.now(t.io).toMilliseconds() >= end) return error.Starved;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testWatches(&r, &.{"printf '%0100000d' 0; printf done > marker"});
    const zero = r.slots.get(2).?;
    zero.awaitWorker();
    try t.expectEqual(7, r.live_saved.load(.monotonic));
    try t.expectEqual(.archive_total, zero.result.?.cut.?);
    try t.expectEqual(0, zero.result.?.cut_offset.?);
    try t.expectEqual(0, zero.result.?.saved_bytes);
    try t.expectEqual(100000, zero.result.?.observed_bytes);
    const views = r.taskWindow(0);
    try t.expectEqual(100000, views.rows[2].progress.?.observed_bytes);
    const notices = try Tasks.archiveNotices(&r, a);
    try t.expect(notices.len >= 2);
    try t.expectEqual(0, (try Tasks.archiveNotices(&r, a)).len);
    try t.expectEqualStrings("done", try tmp.dir.readFileAlloc(t.io, "marker", a, .unlimited));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "release", .data = "" });
    for (0..2) |i| r.slots.get(@intCast(i)).?.awaitWorker();
    try t.expectEqual(0, r.live_saved.load(.monotonic));
    // Publishing the joined receipts can fail. That must not pin the budget
    // or release it a second time on retry.
    zero.result.?.cut_offset = 1;
    try t.expectError(error.InvalidBackground, r.drainBackground());
    zero.result.?.cut_offset = 0;
    _ = try r.drainBackground();
    try t.expectEqual(0, r.live_saved.load(.monotonic));
    for ([_][]const u8{ "12345", "123456" }) |bytes| {
        try testWatches(&r, &.{try a.print("printf {s}", .{bytes})});
        const s = r.slots.get(0).?;
        s.awaitWorker();
        const result = s.result.?;
        try t.expectEqualStrings("12345", try tmp.dir.readFileAlloc(t.io, result.archive.?, a, .unlimited));
        try t.expectEqual(bytes.len > 5, result.log_incomplete);
        if (bytes.len > 5) {
            try t.expectEqual(.archive_max, result.cut.?);
            try t.expectEqual(5, result.cut_offset.?);
        } else try t.expect(result.cut == null);
        _ = try r.drainBackground();
    }
}

test "shutdownFiles awaits an active TurnCapture worker once and drainFiles handles cleared worker" {
    const t = std.testing;
    const Counter = struct {
        var awaits: std.atomic.Value(usize) = .init(0);
        var base_await: @FieldType(Io.VTable, "await") = undefined;

        fn countAwait(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
            _ = awaits.fetchAdd(1, .monotonic);
            base_await(userdata, future, result, result_alignment);
        }
    };
    const Trace = struct {
        reports: usize = 0,
        head: m.NodeId = .root,

        fn files(ptr: *anyopaque, result: m.TurnFiles) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.reports += 1;
            self.head = result.head;
        }
    };
    Counter.base_await = t.io.vtable.await;
    var vtable = t.io.vtable.*;
    vtable.await = Counter.countAwait;
    var io = t.io;
    io.vtable = &vtable;

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    var trace: Trace = .{};
    var r = try init(t.allocator, io, tmp.dir, &env, "/", ledgerOpts, false, .{
        .ptr = &trace,
        .files = Trace.files,
    });
    defer r.deinit();
    const g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    try Files.startFiles(&r);
    try t.expect(r.capture.active and r.capture.worker != null and r.capture.worker.?.any_future != null);
    const committed = try r.session.commit(g, &.{.{ .model_turn = .{} }}, 1);
    try Turn.reportCommit(&r, committed);

    Counter.awaits.store(0, .monotonic);
    r.shutdownFiles();
    try t.expectEqual(@as(usize, 1), Counter.awaits.load(.monotonic));
    try t.expect(r.capture.worker == null);
    try t.expect(!r.mail().files);
    try t.expectEqual(@as(usize, 1), trace.reports);
    try t.expectEqual(committed.head, trace.head);

    // Second shutdown is idempotent (e.g. Controller.deinit followed by Runtime.deinit).
    r.shutdownFiles();
    try t.expectEqual(@as(usize, 1), Counter.awaits.load(.monotonic));

    // Draining a queued result after worker is already cleared must not panic.
    r.capture.head = committed.head;
    r.queue.postFiles(io, .{ .arena = .init(t.allocator), .value = exec.TurnDiff.failure(error.NotWorktree) });
    r.drainFiles();
    try t.expect(!r.mail().files);
    try t.expectEqual(@as(usize, 2), trace.reports);
}

test "session instructions stay fixed across turns and only interactive runs expose HANU_TODO_FILE" {
    const t = std.testing;
    for ([_]bool{ false, true }) |interactive| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        var env = std.process.Environ.Map.init(a);
        try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(t.io, .{});
        defer listener.deinit(t.io);
        var opts = ledgerOpts;
        opts.interactive = interactive;
        opts.link.url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
        opts.link.key = "fixture";
        opts.link.mode = .sse;
        var r = try init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        try t.expectEqual(interactive, std.mem.find(u8, r.prompt, "HANU_TODO_FILE") != null);

        const first = try requestInstructions(&r, &listener, a);
        const line = "This run is unattended: no one will reply until it ends. Do the task now; do not stop to ask for approval.";
        try t.expectEqual(@as(usize, @intFromBool(!interactive)), std.mem.count(u8, first, line));
        try t.expectEqual(interactive, std.mem.find(u8, first, "HANU_TODO_FILE") != null);
        try t.expectEqual(interactive, std.mem.find(u8, first, "by typing `! command`") != null);
        try t.expectEqualStrings(first, try requestInstructions(&r, &listener, a));

        const g = try r.session.begin(a, .human);
        defer r.session.releaseGuard(g);
        var batch: Batch = .{
            .guard = g,
            .shell = g.snapshot.shell,
            .planned = &.{.{
                .call_id = "check_todo_env",
                .args = .{ .command = if (interactive)
                    "[[ $HANU_TODO_FILE == */working/todo.md ]]"
                else
                    "[[ -z ${HANU_TODO_FILE+x} ]]" },
            }},
        };
        try Turn.dispatch(&r, a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
        try t.expectEqual(@as(?u8, 0), batch.results.items[0].exit_code);
        _ = try r.session.selectHead(r.session.meta.branch, g.pre_head, .{ .guard = g, .results = batch.results.items });
    }
}

test "navigation reconciliation removes working/todo.md while cancel and segment preserve it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();

    // Non-navigation controls preserve working/todo.md.
    for ([_]Command{ .cancel, .segment }) |cmd| {
        try r.session.working.writeFile(t.io, .{ .sub_path = todo_file, .data = "- [>] keep\n" });
        try r.post(cmd);
        try r.drainCommands();
        _ = try r.session.working.statFile(t.io, todo_file, .{});
    }
    // Navigation controls remove working/todo.md even on same-lineage root reconciliation.
    for ([_]Command{ .clear, .{ .rewind = .root }, .{ .branch = .{ .name = "main" } } }) |cmd| {
        try r.session.working.writeFile(t.io, .{ .sub_path = todo_file, .data = "- [>] clear me\n" });
        try r.post(cmd);
        try r.drainCommands();
        try t.expectError(error.FileNotFound, r.session.working.statFile(t.io, todo_file, .{}));
    }
}

test "handover: Responses continues with ordered outputs before exit, then replays settlement" {
    const t = std.testing;
    const Peer = struct {
        const items =
            \\{"type":"function_call","name":"bash","call_id":"one","arguments":"{\"command\":\"echo run >> count; while [[ ! -e done ]]; do sleep .01; done; printf tail\",\"timeout_s\":5}"},{"type":"function_call","name":"bash","call_id":"two","arguments":"{\"command\":\"echo sibling\"}"}
        ;
        fn serve(listener: *Io.net.Server, a: A) ![]const u8 {
            _ = try TestPeer.receive(listener, a, items);
            return TestPeer.receive(listener, a, "");
        }
        fn move(ptr: *anyopaque, info: Runtime.Movable) !void {
            const rt: *Runtime = @ptrCast(@alignCast(ptr));
            if (info.token.ordinal == 1) try rt.moveToBackground(info.token);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var opts = test_advisor;
    opts.link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .mode = .sse, .key = "fixture", .policy = .{ .max_attempts = 1 } };
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var r: Runtime = undefined;
    r = try init(t.allocator, t.io, tmp.dir, &env, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{ .ptr = &r, .movable = Peer.move });
    defer r.deinit();
    var peer = try t.io.concurrent(Peer.serve, .{ &listener, a });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "go");
    const body = try peer.await(t.io);
    try t.expectEqual(1, r.taskWindow(0).running);
    const id = try a.dupe(u8, r.session.meta.pending_bg[0].id);
    const receipt = try a.print("moved to background by the user, task ID {s}", .{id});
    try t.expect(std.mem.find(u8, body, receipt).? < std.mem.find(u8, body, "sibling\\n").?);
    try t.expect(std.mem.find(u8, body, "[background_start]") == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "done", .data = "" });
    for (0..5000) |_| {
        if (try r.drainBackground()) break;
        try Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expect(r.canAutoWake());
    for ([_]Store.Origin{ .background, .human }) |origin| {
        var reply = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
        defer _ = reply.cancel(t.io) catch {};
        try r.run(origin, if (origin == .human) "more" else null);
        const replay = try reply.await(t.io);
        try t.expect(std.mem.find(u8, replay, "[background_result]") != null);
        try t.expect(std.mem.find(u8, replay, id) != null);
    }
    const snap = try r.session.snapshot(a);
    try t.expectEqual(1, snap.background.len);
    try t.expectEqual(1, std.mem.count(u8, snap.bytes, receipt));
    try t.expectEqualStrings("run\n", try tmp.dir.readFileAlloc(t.io, "count", a, .unlimited));
}

fn frozenRequest(a: A, r: *Runtime, budget: provider.segment.Budget, snap: m.context.WorkingSnapshot) ![]const u8 {
    var attempt = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer attempt.deinit();
    const sample: ?m.task.Facts = if (r.link.opts.api == .responses) .{ .running = 1, .memory = .{} } else null;
    const req = try Turn.prepare(r, attempt.allocator(), budget, snap, if (r.link.prefix(budget) == null) null else 1, &.{.{ .text = "same low message" }}, sample, &.{}, &.{});
    return a.dupe(u8, req.body);
}

test "effort byte oracle: only the quoted field changes on all four wires" {
    const t = std.testing;
    for ([_]tr.Api{ .responses, .responses, .{ .chat_completions = .glm }, .messages }, [_]provider.segment.Mode{ .ws, .sse, .sse, .sse }) |api, mode| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        const base = std.process.Environ.Map.init(a);
        var opts = ledgerOpts;
        opts.link.api = api;
        opts.link.mode = mode;
        opts.reasoning_effort = "low";
        var r = try init(t.allocator, t.io, tmp.dir, &base, "/", opts, false, .{});
        defer r.deinit();
        const budget = try r.link.budget(true, opts.model, r.currentPromptHash());
        if (mode == .ws) r.link.previous = try t.allocator.dupe(u8, "old");
        var snap = try r.committed(a);
        // A foreign replay blob authorizes the public tool call on Messages too.
        const blob = try std.json.Stringify.valueAlloc(a, .{ .version = 1, .producer = &m.BlobHash.of("other").hex(), .item = .{} }, .{});
        const ref = (try r.session.putBlob(blob)).hex();
        snap.bytes = try std.mem.replaceOwned(u8, a,
            \\{"kind":"user","text":"history"}
            \\{"kind":"assistant","opaque_ref":"REF","tool_calls":[{"call_id":"c","name":"bash","args":{"command":"echo low"}}]}
            \\{"kind":"tool_output","call_id":"c","output":"frozen output"}
            \\
        , "REF", &ref);
        const before = try frozenRequest(a, &r, budget, snap);
        try r.checkSelection();
        try r.install(.{ .model = opts.model, .effort = .high });
        const after = try frozenRequest(a, &r, budget, snap);
        const field: []const u8 = switch (api) {
            .responses => "\"reasoning\":{\"effort\":",
            .chat_completions => "\"reasoning_effort\":",
            .messages => "\"output_config\":{\"effort\":",
        };
        for ([_][]const u8{ before, after }, [_][]const u8{ "\"low\"", "\"high\"" }) |body, value| {
            try t.expectEqual(1, std.mem.count(u8, body, field));
            try t.expect(std.mem.startsWith(u8, body[std.mem.find(u8, body, field).? + field.len ..], value));
            try t.expect(std.mem.find(u8, body, "frozen output") != null);
            try t.expect(std.mem.find(u8, body, "same low message") != null);
            try t.expectEqual(api == .responses, std.mem.find(u8, body, "[background] running: 1") != null);
            try t.expectEqual(mode != .ws, std.mem.find(u8, body, "echo low") != null);
            if (api == .responses) try t.expect(std.mem.find(u8, body, "\"prompt_cache_key\":\"sid\"") != null);
            if (mode == .ws) try t.expect(std.mem.find(u8, body, "\"previous_response_id\":\"old\"") != null);
        }
        const start = std.mem.find(u8, before, field).? + field.len;
        try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ before[0..start], "\"high\"", before[start + "\"low\"".len ..] }), after);
    }
}

test "idle install keeps Agent prompt, charges and healthy WS prefix through A B A" {
    const t = std.testing;
    const Peer = struct {
        fn serve(listener: *Io.net.Server, a: A) ![2][]const u8 {
            const stream = try listener.accept(t.io);
            defer stream.close(t.io);
            var in: [32768]u8 = undefined;
            var out: [1024]u8 = undefined;
            var reader = stream.reader(t.io, &in);
            var writer = stream.writer(t.io, &out);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            var socket = try req.respondWebSocket(.{ .key = req.upgradeRequested().websocket.? });
            try writer.interface.flush();
            var bodies: [2][]const u8 = undefined;
            for (&bodies) |*body| {
                body.* = try a.dupe(u8, (try socket.readSmallMessage()).data);
                try socket.writeMessage(
                    \\{"type":"response.completed","response":{"id":"old","status":"completed","output":[],"usage":{"input_tokens":10,"output_tokens":2}}}
                , .text);
            }
            return bodies;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    const base = std.process.Environ.Map.init(a);
    const marker = "AGENT-SELECTION-92";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = marker });
    var opts = ledgerOpts;
    opts.link = .{ .url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()}), .key = "fixture", .mode = .ws, .idle_timeout_ms = 3000, .policy = .{ .max_attempts = 1 } };
    opts.reasoning_effort = "low";
    opts.price = .{ .input = m.Price.scale, .output = m.Price.scale };
    opts.context_window = 1000;
    opts.context_budget = 300;
    var r = try init(t.allocator, t.io, tmp.dir, &base, try tmp.dir.realPathFileAlloc(t.io, ".", a), opts, false, .{});
    defer r.deinit();
    const prompt = try a.dupe(u8, r.prompt);
    try t.expect(std.mem.find(u8, prompt, marker) != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "changed" });
    var peer = try t.io.concurrent(Peer.serve, .{ &listener, a });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, "first");
    const head = r.position().head;
    const projection = (try r.committed(a)).bytes;
    const bytes = try r.session.journal.length(t.io);
    const spend = r.spend;
    try t.expectEqual(12, r.position().usage.cost_microusd.?);
    const budget = r.budget;
    const seq = r.link.segment_seq;
    try t.expectEqualStrings("old", r.link.previous.?);
    try r.checkSelection();
    var high = r.selection();
    high.effort = .high;
    try r.install(high);
    try t.expectEqualDeep(budget, r.budget);
    try t.expectEqualDeep(opts.price, r.opts.price);
    try t.expectEqualStrings("old", r.link.previous.?);
    for (0..3) |_| {
        var id = "other".*;
        try r.install(.{ .model = &id, .effort = .low, .context_window = 800, .context_budget = 200, .max_tokens = 73 });
        @memset(&id, '!');
        try t.expectEqualStrings("other", r.opts.model);
        try t.expectEqualDeep(budget.configured(800, 200), r.budget);
        try t.expect(r.opts.price == null and r.opts.max_tokens == 73);
        try r.install(.{ .model = opts.model, .effort = .high, .price = opts.price, .context_window = 1000, .context_budget = 300 });
    }
    // The same model with other limits takes them.
    try r.install(.{ .model = opts.model, .effort = .high, .levels = .initOne(.high), .price = opts.price, .context_window = 900 });
    try t.expect(r.opts.context_window == 900 and r.selection().levels.count() == 1);
    try r.install(high);
    try t.expectEqualStrings(prompt, r.prompt);
    try t.expectEqualStrings(projection, (try r.committed(a)).bytes);
    try t.expectEqualStrings("sid", r.opts.session_id);
    try t.expectEqual(head, r.position().head);
    try t.expectEqualDeep(spend, r.spend);
    try t.expectEqual(12, r.position().usage.cost_microusd.?);
    try t.expectEqualDeep(opts.link.policy, r.link.opts.policy);
    try t.expectEqualDeep(opts.price, r.opts.price);
    try t.expectEqualDeep(budget, r.budget);
    try t.expectEqual(bytes, try r.session.journal.length(t.io));
    try t.expectEqual(seq, r.link.segment_seq);
    try t.expectEqualStrings("old", r.link.previous.?);
    try r.run(.human, "second");
    for (try peer.await(t.io), [_][]const u8{ "low", "high" }, 0..) |body, effort, i| {
        const wire = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object;
        try t.expectEqualStrings(prompt, wire.get("instructions").?.string);
        try t.expectEqualStrings("sid", wire.get("prompt_cache_key").?.string);
        try t.expectEqualStrings(effort, wire.get("reasoning").?.object.get("effort").?.string);
        if (i == 1) try t.expectEqualStrings("old", wire.get("previous_response_id").?.string);
    }
}

test "idle install rejects active work, steering, controls and shutdown" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = std.process.Environ.Map.init(t.allocator);
    var r = try init(t.allocator, t.io, tmp.dir, &base, "/", ledgerOpts, false, .{});
    defer r.deinit();
    r.session.active = true;
    try t.expectError(error.Busy, r.checkSelection());
    r.session.active = false;
    try r.post(.{ .steer = "wait" });
    try t.expectError(error.Busy, r.checkSelection());
    try r.drainCommands();
    try t.expectError(error.Busy, r.checkSelection());
    Controls.dropSteering(&r);
    try r.post(.segment);
    try t.expectError(error.Busy, r.checkSelection());
    try r.drainCommands();
    try r.checkSelection();
    r.exiting.store(true, .release);
    try t.expectError(error.Busy, r.checkSelection());
}

test "idle install prices only future turns, survives navigation but not resume" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const base = std.process.Environ.Map.init(a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(t.io, .{});
    defer listener.deinit(t.io);
    var opts = ledgerOpts;
    opts.link.mode = .sse;
    opts.link.url = try a.print("http://127.0.0.1:{d}/responses", .{listener.socket.address.getPort()});
    {
        var r = try init(t.allocator, t.io, tmp.dir, &base, "/", opts, false, .{});
        defer r.deinit();
        for ([_][]const u8{ "B", "C" }, 1..) |id, n| {
            try r.checkSelection();
            try r.install(.{ .model = id, .effort = .low, .context_window = 100, .context_budget = 33, .price = .{ .input = n * m.Price.scale, .output = 0 } });
            var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
            defer _ = peer.cancel(t.io) catch {};
            try r.run(.human, "go");
            const body = (try std.json.parseFromSliceLeaky(std.json.Value, a, try peer.await(t.io), .{})).object;
            try t.expectEqualStrings(id, body.get("model").?.string);
        }
        try t.expectEqual(3, r.position().usage.cost_microusd.?);
        for ([_]Command{ .{ .branch = .{ .name = "another" } }, .{ .rewind = .root }, .clear }) |cmd| {
            try r.post(cmd);
            try r.drainCommands();
            try t.expectEqualStrings("C", r.opts.model);
            try t.expectEqual(33, r.budget.soft_budget);
        }
    }
    var reopened = try init(t.allocator, t.io, tmp.dir, &base, "/", opts, true, .{});
    defer reopened.deinit();
    try t.expectEqualStrings(opts.model, reopened.opts.model);
    try t.expectEqualStrings(opts.reasoning_effort, reopened.opts.reasoning_effort);
}
