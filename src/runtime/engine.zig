//! Single control owner. Workers post observations; only this reducer can authorize a tool.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("hanu_model");
const Store = @import("hanu_store");
pub const ledger = @import("ledger.zig");
const provider = @import("hanu_provider");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Mail = @import("queue.zig");
const project_instructions = @import("project_instructions.zig");
const tr = provider.transport;
const Io = std.Io;
const A = std.mem.Allocator;
const Runtime = @This();

const host_os = switch (builtin.os.tag) {
    .linux => "Linux",
    .macos => "macOS",
    else => @compileError("unsupported Hanu host"),
};

pub const Command = Mail.Command;
pub const steering_bound = Mail.steering_bound;

pub fn retryCommand(line: []const u8) !Command {
    if (std.mem.eql(u8, line, "/retry") or std.mem.eql(u8, line, "/retry status")) return .{ .retry = null };
    if (std.mem.eql(u8, line, "/retry on")) return .{ .retry = true };
    if (std.mem.eql(u8, line, "/retry off")) return .{ .retry = false };
    return error.InvalidCommand;
}

/// Controls have exactly the same grammar in both frontends. Unknown slash text stays a prompt.
pub fn control(line: []const u8) !?Command {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const verb = words.next() orelse return null;
    const eql = std.mem.eql;
    // App consumes these locally. Never promote a UI command to headless steering.
    for ([_][]const u8{ "/theme", "/context", "/copy", "/pager", "/logs", "/help", "/image" }) |local|
        if (eql(u8, verb, local)) return error.TuiOnly;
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
    } else if (eql(u8, verb, "/rewind"))
        .{ .rewind = try nodeId(words.next() orelse return error.TuiOnly) }
    else if (eql(u8, verb, "/segment"))
        .segment
    else if (eql(u8, verb, "/clear"))
        .clear
    else if (eql(u8, verb, "/cancel"))
        .cancel
    else if (eql(u8, verb, "/ack-effects"))
        .ack_effects
    else if (eql(u8, verb, "/retry"))
        return try retryCommand(line)
    else
        return null;
    if (words.next() != null) return error.InvalidCommand;
    return cmd;
}

fn nodeId(s: []const u8) !m.NodeId {
    if (std.mem.eql(u8, s, "root")) return .root;
    for (s) |b| if (!std.ascii.isDigit(b)) return error.InvalidCommand;
    return @fromBackingInt(std.fmt.parseUnsigned(u64, s, 10) catch return error.InvalidCommand);
}

pub const Role = m.Role;
pub const taskCli = Store.Handoff.cli;
pub const taskRequest = m.task.request;
pub const Session = Store;
pub const Identity = Store.Identity;
pub const inspectIdentity = Store.inspectIdentity;
pub const checkEnvironment = Store.checkEnvironment;
pub const ForkFailure = Store.ForkFailure;
pub const fork = Store.fork;
pub const worktreeRoot = project_instructions.worktreeRoot;
pub const fingerprint = exec.snapshot.fingerprint;
pub const gitLaunch = exec.gitLaunch;
pub const baseEnvironment = exec.snapshot.baseEnvironment;

pub const Options = struct {
    background: m.task.Policy = .{},
    record_files: ?*const fn (*Session, m.TurnFiles) anyerror!void = null,
    interactive: bool = false,
    defer_navigation: bool = false,
    identity: Identity = .{},
    legacy_hash: ?m.BlobHash = null,
    private_env: []const []const u8 = &.{},
    worker_env: []const m.EnvEntry = &.{},
    parent_ledger: ?[]const u8 = null,
    parent_run: ?[]const u8 = null,
    advisor_text: []const u8 = "",
    replace_advisor: bool = false,
    link: tr.Options,
    model: []const u8,
    price: ?m.Price = null,
    limits: m.Limits = .{},
    context_window: u64 = 0,
    max_tokens: ?u32 = null,
    context_budget: u64 = 0,
    session_id: []const u8,
    reasoning_effort: []const u8 = "medium",
    store: bool = false,
    skills: []const []const u8 = &.{},

    fn canTask(o: Options) bool {
        return o.interactive and o.identity.role == .advisor and o.link.supportsBackground();
    }

    const todo_prompt = "\n\nKeep your plan in $HANU_TODO_FILE, one item per line: \"- [x] done\", \"- [>] current\", \"- [ ] pending\".";

    fn stripTodoPrompt(a: A, full: []const u8) ![]const u8 {
        const at = std.mem.find(u8, full, todo_prompt) orelse return full;
        errdefer a.free(full);
        const stripped = try std.mem.concat(a, u8, &.{ full[0..at], full[at + todo_prompt.len ..] });
        a.free(full);
        return stripped;
    }

    fn instructions(o: Options, a: A, io: Io, cwd: []const u8) ![]const u8 {
        var buf: [project_instructions.limit]u8 = undefined;
        const full = try m.prompt.build(a, cwd, host_os, "bash", o.skills, .{
            .project = if (o.identity.role == .advisor) null else project_instructions.load(io, cwd, &buf) catch null,
            .role = o.identity.role,
            .can_task = o.canTask(),
            .auto_limit = o.background.auto_limit,
            .extra = o.advisor_text,
            .replace = o.replace_advisor,
        });
        if (o.interactive) return full;
        return stripTodoPrompt(a, full);
    }
};

pub const Report = union(enum) {
    inspect: Mail.Inspect,
    background_result: m.BackgroundResult,
    bg_count: usize,
    bg_list: BgAnswer,
    reconciled: struct {
        branch: []const u8,
        head: m.NodeId,
        action: m.Action,
        workspace_reverted: bool = false,
    },
    interrupted: m.Interruption,
    effects_unknown: struct { intents: usize, bg_id: []const u8 },
    effects_resolved: struct { branch: []const u8, head: m.NodeId, cleared: usize },
    turn_incomplete: struct {
        text: []const u8,
        reasoning: []const u8,
        calls: []const m.Call,
        reason: []const u8,
        stop_reason: m.StopReason = .@"error",
    },
    diagnostic: []const u8,
    user: []const u8,
    tool_call: m.Call,
    tool_preview: struct { id: []const u8, text: []const u8, total: u64 },
    tool_summary: struct {
        id: []const u8,
        output: []const u8,
        code: ?u8,
        failed: bool,
        timed_out: bool = false,
        cancelled: bool = false,
        bytes: u64,
        ms: u64,
        archive: ?[]const u8 = null,
        log_incomplete: bool = false,
    },
    reasoning_done: []const u8,
    steering_count: usize,
    context_edited: m.EditSummary,
    connecting: []const u8,
    link_state: struct { name: []const u8, seq: u64 },
    status: m.ProgramStatus,
    text: []const u8,
    reasoning: []const u8,
    answer: []const u8,
    cwd: []const u8,
    tool_ready: []const u8,
    tool_started: []const u8,
    tool_finished: []const u8,
    budget: m.Budget,
    /// The new head after a foreground or background batch is durably committed; never sent on reconcile.
    published: m.NodeId,
    limit: struct {
        kind: m.LimitKind,
        hard: bool,
        idle: bool,
        known: bool,
        cost_own: ?u64,
        cost_children: ?u64,
        cost_total: ?u64,
        max_microusd: ?u64,
        ledger_truncated: bool = false,
    },
    retrying: struct { epoch: m.Epoch, attempt: u8, max_attempts: u8, wait_ms: u32, reason: []const u8 },
    retry_enabled: bool,
    rollback,
    steering_full,
};

pub const TaskView = bg.TaskView;
pub const TaskViews = struct {
    version: u64 = 0,
    cursor: u32 = 0,
    next: ?u32 = null,
    rows: []const TaskView = &.{},
    total: usize = 0,
    running: usize = 0,
    cancel_requested: usize = 0,
    ready: usize = 0,
    staged: usize = 0,
    unknown: usize = 0,
};

/// Only the owner knows which tasks a cancel reached, including those
/// outside the current window. Revoked reservations will have no result.
pub const BgAnswer = struct {
    text: []const u8,
    waiting: []const m.task.Id = &.{},
    revoked: []const m.task.Id = &.{},
};

/// What `/bg cancel` and an interruption report as `bg_list`. The TUI turns
/// them into stop-task cells.
pub const bg_note = struct {
    pub const requested = "bg cancellation requested";
    pub const finished = "AlreadyFinished";
    pub const not_found = "TaskNotFound: not registered";
    pub const discarded = "Unpublished task operations discarded on interruption";
};

pub const SteeringView = struct {
    len: usize = 0,
    held: bool = false,
    items: [16]struct { id: u64 = 0, preview: [160]u8 = @splat(0) } = @splat(.{}),
};

/// Report slices are borrowed only for the duration of the synchronous receive callback.
pub const Observer = struct {
    /// Owner-only callback. File paths and hunks are borrowed until return.
    files: ?struct { ptr: *anyopaque, notify: *const fn (*anyopaque, m.TurnFiles) void } = null,
    /// Interactive projection only. Never part of the Report/JSONL stream.
    tasks: ?*const fn (*anyopaque, TaskViews) void = null,
    steering: ?*const fn (*anyopaque, SteeringView, bool) void = null,
    /// The turn starts no further request or tool. Called before done and the final task refresh.
    ended: ?*const fn (*anyopaque) void = null,
    /// Per-frontend-turn charges, independent of head changes.
    turn_meter: ?*m.Spend = null,
    /// Borrowed original text; true acknowledges a completed, infallible copy.
    recall: ?*const fn (*anyopaque, u64, ?[]const u8) bool = null,
    notifyIdle: ?*const fn (*anyopaque) void = null,
    ptr: ?*anyopaque = null,
    receive: ?*const fn (*anyopaque, Report) anyerror!void = null,
};

const Batch = struct {
    plan: bg.Plan = .{},
    starts: []const m.task.Start = &.{},
    guard: Store.Guard,
    shell: m.ShellSnapshot,
    first_node: usize = 0,
    planned: []const m.Call = &.{},
    results: std.ArrayList(m.ToolExec) = .empty,

    fn facts(b: *const Batch, a: A, tree: m.EventTree) ![]const m.CallFact {
        var calls: std.ArrayList(m.CallFact) = .empty;
        // Earlier batches of this prompt are already durable. Only the current
        // batch borrows the attempt's plan and the joined prefix of receipts.
        for (tree.nodes[b.first_node..]) |node| if (node.kind == .tool_exec) {
            try calls.append(a, .finished(node.kind.tool_exec));
        };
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

pub const Origin = Store.Origin;
const WakeHint = struct { control: u64, head: m.NodeId, last_id: m.BlobHash };

const Target = struct { head: m.NodeId, branch: []const u8, action: m.Action };

io: Io,
gpa: A,
base: *const std.process.Environ.Map,
opts: Options,
prompt: []const u8,
session: Store,
link: tr.Session,
observer: Observer,
queue: Mail = .{},
capture: TurnCapture = .{},
file_controller: ?FileController = null,
slots: bg.Set,
live_saved: exec.Archive.Budget = .init(0),
archive_version: std.atomic.Value(u64) = .init(0),
task_rows: [100]TaskView = undefined,
cached_tasks: TaskViews = .{},
startup: Io.Mutex = .init,
reported_tasks: u64 = 0,
planning: ?*bg.Plan = null,
control_generation: u64 = 1,
armed: bool = false,
pending_wake: ?WakeHint = null,
slot_generation: u64 = 0,
epoch: m.Epoch = .initial,
fence: tr.Fence = .{},
stop: exec.Cancellation = .init(false),
spend: m.Spend = .{},
run_id: [32]u8,
launch_path: []const u8,
ledger_path: [:0]const u8,
wall_start_ms: i64,
started_ms: i64,
note_file: ?[]const u8 = null,
limit_hit: ?m.LimitKind = null,
limit_state: std.EnumArray(m.LimitKind, LimitState) = .initFill(.{}),
target: ?Target = null,
steering: [steering_bound]Mail.Input = undefined,
cancel_idle: bool = false,
held: bool = false,
park_through: u64 = 0,
exiting: std.atomic.Value(bool) = .init(false),
steered: usize = 0,
retry_buf: [provider.segment.Failure.description_limit + 40]u8 = undefined,
provider_error: ?[]const u8 = null,
budget: m.Budget,

pub fn baseHash(a: A, base: *const std.process.Environ.Map, identity: Identity, legacy: ?m.BlobHash) !m.BlobHash {
    if (identity.env_hash_version == 1) return legacy orelse error.BaseEnvironmentMismatch;
    return fingerprint(a, base);
}

pub fn init(a: A, io: Io, dir: Io.Dir, base: *const std.process.Environ.Map, cwd: []const u8, opts: Options, resuming: bool, observer: Observer) !Runtime {
    const hash = try baseHash(a, base, opts.identity, opts.legacy_hash);
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    exec.TurnDiff.sweep(io);
    const git = exec.gitLaunch(ar.allocator(), io, base, cwd) catch m.GitLaunch{};
    var session: Store = undefined;
    const prompt = if (resuming) recovered: {
        session = try Store.recover(a, io, dir, git, hash, opts.identity);
        errdefer session.close();
        const root = (try session.tree().get(.root)).kind.session_init;
        break :recovered try opts.instructions(a, io, root.initial_shell.cwd);
    } else created: {
        const prompt = try opts.instructions(a, io, cwd);
        errdefer a.free(prompt);
        session = try Store.create(a, io, dir, git, .{
            .initial_shell = .{ .cwd = cwd },
            .base_env_hash = hash,
            .model = opts.model,
            .prompt_hash = m.BlobHash.of(prompt),
        }, opts.identity.role);
        break :created prompt;
    };
    errdefer session.close();
    errdefer a.free(prompt);
    var conn = opts.link;
    conn.session_id = opts.session_id;
    const view = if (resuming) (try session.snapshot(ar.allocator())).budget else m.Budget{};
    const agents = try dir.createDirPathOpen(io, "agents", .{ .permissions = .fromMode(0o700), .open_options = .{ .follow_symlinks = false } });
    defer agents.close(io);
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const run_id = std.fmt.bytesToHex(nonce, .lower);
    try agents.createDir(io, &run_id, .fromMode(0o700));
    const run_dir = try agents.openDir(io, &run_id, .{ .follow_symlinks = false });
    defer run_dir.close(io);
    const ledger_path = try run_dir.realPathFileAlloc(io, ".", a);
    errdefer a.free(ledger_path);
    var slots = try bg.Set.restore(a, session.meta.pending_bg);
    slots.limit = opts.background.limit();
    session.auto_limit = opts.background.auto_limit;
    errdefer slots.deinit();
    const link = try tr.Session.init(a, io, conn);
    return .{
        .io = io,
        .gpa = a,
        .session = session,
        .slots = slots,
        .link = link,
        .opts = opts,
        .prompt = prompt,
        .base = base,
        .observer = observer,
        .queue = .{ .defer_navigation = opts.defer_navigation },
        .budget = view.configured(opts.context_window, opts.context_budget),
        .started_ms = Io.Clock.awake.now(io).toMilliseconds(),
        .run_id = run_id,
        .launch_path = cwd,
        .ledger_path = ledger_path,
        .wall_start_ms = Io.Clock.real.now(io).toMilliseconds(),
    };
}

pub fn deinit(r: *Runtime) void {
    r.shutdownFiles();
    r.shutdownBackground() catch {};
    r.publishUsage(.exited);
    r.gpa.free(r.ledger_path);
    // On I/O failure leave the published pending evidence for recovery.
    r.slots.deinit();
    r.queue.deinitTasks(r.gpa);
    r.observer.steering = null;
    r.dropSteering();
    if (r.target) |v| r.gpa.free(v.branch);
    r.queue.clear(r.io, r.gpa);
    r.link.deinit();
    r.gpa.free(r.prompt);
    r.session.close();
}

/// The model's plan in the working directory, `$HANU_TODO_FILE`.
pub const todo_file = "todo.md";

/// Read the plan file into `buf`; empty when it is missing, a symlink, not a
/// regular file or unreadable. A FIFO never blocks the read.
pub fn readTodo(r: *Runtime, buf: []u8) []const u8 {
    return readPlan(r.io, r.session.working, buf);
}

fn readPlan(io: Io, dir: Io.Dir, buf: []u8) []const u8 {
    const fd = std.posix.openat(dir.handle, todo_file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return "";
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = file.stat(io) catch return "";
    if (stat.kind != .file) return "";
    return buf[0 .. file.readPositionalAll(io, buf, 0) catch return ""];
}

fn clearTodo(r: *Runtime) void {
    r.session.working.deleteFile(r.io, todo_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("todo clear: {t}", .{err}),
    };
}

fn report(r: *Runtime, e: Report) !void {
    if (r.observer.receive) |f| try f(r.observer.ptr.?, e);
}

pub fn steeringView(r: *const Runtime) SteeringView {
    var view: SteeringView = .{ .len = r.steered, .held = r.held };
    for (r.steering[0..r.steered], 0..) |v, i| {
        view.items[i].id = v.id;
        bg.singleLine(&view.items[i].preview, v.raw orelse v.text);
    }
    return view;
}

fn publishSteering(r: *Runtime, invalidate: bool) void {
    if (r.observer.steering) |f| f(r.observer.ptr.?, r.steeringView(), invalidate);
}

fn tailId(r: *const Runtime) u64 {
    return if (r.steered == 0) 0 else r.steering[r.steered - 1].id;
}

fn popSteering(r: *Runtime) void {
    r.steered -= 1;
    const v = r.steering[r.steered];
    r.queue.releaseInput(r.io, v.id, r.tailId());
    r.gpa.free(v.text);
    if (v.raw) |raw| r.gpa.free(raw);
    if (r.steered == 0) r.held = false;
}

fn dropSteering(r: *Runtime) void {
    while (r.steered != 0) r.popSteering();
}

/// Hard stop: invalidate even an in-flight edit or a submission still in Mail.
pub fn clearInputs(r: *Runtime) void {
    r.disarm();
    r.dropSteering();
    r.queue.discardInputs(r.io, r.gpa);
    r.publishSteering(true);
}

fn enqueue(r: *Runtime, v: Mail.Input) !void {
    const prior = r.steered;
    defer if (r.steered == prior) r.queue.releaseInput(r.io, v.id, r.tailId());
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
    r.publishSteering(false);
    try r.report(.{ .steering_count = r.steered });
}

fn set(r: *Runtime, status: m.ProgramStatus) !void {
    try r.session.setStatus(status);
    try r.report(.{ .status = status });
}

pub fn post(r: *Runtime, c: Command) !void {
    const cmd: Command = if (r.opts.interactive and c == .steer) .{ .enqueue = .{ .text = c.steer } } else c;
    try r.queue.post(r.io, r.gpa, .{ .key = .{ .epoch = .initial, .attempt = 0 }, .data = .{ .command = cmd } });
}

fn command(r: *Runtime, c: Command) !void {
    switch (c) {
        .bg => |op| try r.backgroundCommand(op),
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
            r.disarm();
            const cleared = try r.session.acknowledgeEffects();
            r.slots.deinit();
            r.refreshTasks();
            r.link.reset();
            try r.report(.{ .effects_resolved = .{
                .branch = r.session.meta.branch,
                .head = r.session.meta.head,
                .cleared = cleared,
            } });
            try r.set(.idle);
        },
        .steer => |v| try r.enqueue(.{ .text = v }),
        .enqueue => |v| try r.enqueue(v),
        .recall => |req| {
            const transfer = r.observer.recall orelse return;
            if (req.tail == 0 or r.tailId() != req.tail or r.target != null or !r.session.usable or
                r.session.unknown() or r.exiting.load(.acquire))
            {
                _ = transfer(r.observer.ptr.?, req.request, null);
                return;
            }
            const v = r.steering[r.steered - 1];
            if (!transfer(r.observer.ptr.?, req.request, v.raw orelse v.text)) return;
            r.popSteering();
            r.publishSteering(false);
        },
        .retry => |on| {
            if (on) |v| r.link.opts.policy.enabled = v;
            try r.report(.{ .retry_enabled = r.link.opts.policy.enabled });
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
                r.disarm();
                r.park_through = r.queue.cancelThrough(r.io);
                r.held = r.steered != 0;
                r.publishSteering(false);
            }
        },
    }
}

fn takeTarget(r: *Runtime) ?Target {
    const target = r.target;
    r.target = null;
    return target;
}

/// The owner has already advanced the epoch, fenced sends and joined the old task.
fn reconcileTo(r: *Runtime, target: Target, live: ?*const Batch) !void {
    defer r.gpa.free(target.branch);
    r.disarm();
    const navigate = target.action == .branch or target.action == .rewind or target.action == .clear;
    var joined: ?Store.Joined = if (live) |b| .{ .guard = b.guard, .results = b.results.items } else null;
    const discarded = if (live) |b| b.plan.reserved.items.len != 0 or b.plan.cancel.items.len != 0 else false;
    var revoked: [m.task.max_batch]m.task.Id = undefined;
    var n: usize = 0;
    if (r.planning) |p| {
        for (p.reserved.items) |i| {
            revoked[n] = r.slots.entries.get(i).?.id;
            n += 1;
        }
        p.discard(&r.slots);
        r.refreshTasks();
    }
    if (navigate) {
        r.retireFiles();
        if (r.session.meta.pending_bg.len != 0) {
            // First reconcile the foreground on its own head. The requested target
            // was frozen when the command arrived, before the old branch's results.
            if (joined != null) _ = try r.session.selectHead(r.session.meta.branch, r.session.meta.head, joined);
            joined = null;
            try r.shutdownBackground();
        }
        r.control_generation += 1;
    }
    const view = try r.session.selectHead(target.branch, target.head, joined);
    if (navigate) r.clearTodo();
    r.link.reset();
    if (target.action != .cancel or !r.opts.interactive or r.exiting.load(.acquire)) r.dropSteering();
    // A loan may already target mail *after* this control. Old IDs miss in
    // command(.recall); only a hard clear invalidates all pending loans.
    r.publishSteering(false);
    r.budget = view.configured(r.opts.context_window, r.opts.context_budget);
    try r.report(.{ .cwd = r.session.meta.cwd });
    try r.report(.{ .budget = r.budget });
    try r.report(.{ .steering_count = r.steered });
    try r.report(.{ .reconciled = .{
        .branch = r.session.meta.branch,
        .head = r.session.meta.head,
        .action = target.action,
    } });
    if (live) |b| {
        var ar = std.heap.ArenaAllocator.init(r.gpa);
        defer ar.deinit();
        try r.report(.{ .interrupted = .{ .action = target.action, .calls = try b.facts(ar.allocator(), r.session.tree()) } });
        if (discarded) try r.report(.{ .bg_list = .{ .text = bg_note.discarded, .revoked = revoked[0..n] } });
    }
    if (r.opts.defer_navigation and target.action == .cancel) {
        r.cancel_idle = true;
    } else try r.set(.idle);
    if (live != null) return error.Reconciled;
}

const Publish = struct {
    rt: *Runtime,
    key: Mail.Key,

    fn notify(ptr: *anyopaque, n: provider.codec.Notice) void {
        const p: *Publish = @ptrCast(@alignCast(ptr));
        p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .preview = n } }) catch {};
    }

    fn end(p: Publish, k: Mail.Kind) void {
        p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .ended = k } }) catch unreachable;
    }
};

const ModelJob = struct {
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

fn attemptUsage(result: anyerror!tr.Outcome, sent: bool, price: ?m.Price) ?m.MeterSnapshot {
    const usage = if (result) |out| switch (out) {
        .complete => |v| v.usage orelse return .{},
        .failed => |f| (f.usage catch return .{}) orelse {
            if (!sent or f.why.handshake or f.why.kind == .http or f.why.status != 0) return null;
            return .{};
        },
    } else |_| return if (sent) .{} else null;
    var u = usage.snapshot();
    if (price) |p| p.charge(&u, usage.reads != null, usage.writes);
    return u;
}

fn charge(r: *Runtime, job: *ModelJob) void {
    const usage = attemptUsage(job.out, job.sent.load(.acquire), r.opts.price);
    const complete = if (job.out) |*out| blk: {
        const turn = switch (out.*) {
            .complete => |*v| &v.model,
            .failed => |*f| &f.partial,
        };
        turn.model = r.opts.model;
        if (out.* == .complete) turn.usage = usage.?;
        break :blk out.* == .complete;
    } else |_| false;
    const u = usage orelse return;
    r.spend.include(u, complete);
    if (r.observer.turn_meter) |meter| meter.include(u, complete);
    r.publishUsage(.running);
}

fn publishUsage(r: *const Runtime, state: ledger.State) void {
    const path = r.opts.parent_ledger orelse return;
    const parent = r.opts.parent_run orelse return;
    ledger.write(r.io, path, .{
        .schema = 1,
        .parent_run = parent,
        .child_run = &r.run_id,
        .session_id = r.opts.session_id,
        .launch_path = r.launch_path,
        .model = r.opts.model,
        .effort = r.opts.reasoning_effort,
        .started_ms = r.wall_start_ms,
        .updated_ms = Io.Clock.real.now(r.io).toMilliseconds(),
        .state = state,
        .turns = r.spend.turns,
        .input = r.spend.input,
        .cached = r.spend.cached,
        .output = r.spend.output,
        .cost_microusd = r.spend.cost_microusd,
        .estimated = r.spend.estimated,
        .children_cost_microusd = r.costs().children,
    }) catch |err| std.log.warn("agent usage: {t}", .{err});
}

const ExecJob = struct {
    pub_: Publish,
    a: A,
    shell: m.ShellSnapshot,
    call: m.Call,
    opts: exec.Options,
    authorized: Io.Event = .unset,
    out: anyerror!m.ToolExec = error.NotStarted,

    fn preview(ptr: *anyopaque, parts: [2][]const u8, total: u64) void {
        const j: *ExecJob = @ptrCast(@alignCast(ptr));
        const r = j.pub_.rt;
        r.queue.output(r.io, r.gpa, j.pub_.key, j.call.call_id, parts, total);
    }

    fn run(j: *ExecJob) void {
        const r = j.pub_.rt;
        j.authorized.wait(r.io) catch return;
        defer j.pub_.end(.exec);
        if (r.observer.receive != null) j.opts.preview = .{ .ptr = j, .update = ExecJob.preview };
        j.out = exec.run(j.a, r.io, r.base, j.shell, j.call.args, j.opts);
    }
};

fn timer(p: Publish, t: tr.Ticket, ms: u32) void {
    const wake = t.wait(p.rt.io, ms) catch null;
    p.rt.queue.post(p.rt.io, p.rt.gpa, .{ .key = p.key, .data = .{ .wake = wake } }) catch unreachable;
}

fn wait(r: *Runtime, key: Mail.Key, k: Mail.Kind, f: *Io.Future(void)) anyerror!?tr.Ticket {
    errdefer {
        r.stop.store(true, .release);
        f.cancel(r.io);
    }
    while (true) {
        const ev = try r.queue.take(r.io, k, r.target != null);
        defer ev.release(r.gpa);
        switch (ev.data) {
            .background_ready => r.refreshTasks(),
            .command => |cmd| {
                r.command(cmd) catch |err| switch (err) {
                    error.NotCommittedBoundary, error.TaskUnavailable => try r.report(.{ .diagnostic = @errorName(err) }),
                    else => return err,
                };
                if (cmd == .task_window) continue;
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
                try r.report(.{ .tool_preview = .{ .id = v.id, .text = v.text, .total = v.total } });
            },
            .ended => {
                if (!std.meta.eql(key, ev.key)) continue;
                f.await(r.io);
                return null;
            },
            .wake => |t| {
                if (!std.meta.eql(key, ev.key)) continue;
                f.await(r.io);
                return t;
            },
        }
    }
}

fn dispatch(r: *Runtime, a: A, b: *Batch, key: Mail.Key, usage: m.MeterSnapshot) anyerror!void {
    if (b.planned.len != 0) r.checkBaseline();
    // A completed response has measured this input. Never promote the staged
    // measurement over the committed head on cancellation or observer failure.
    const prior = r.budget;
    const snap = &b.guard.snapshot;
    r.budget = snap.budget.measured(usage).projected(snap.budget.file, snap.last_edit_turn).configured(r.opts.context_window, r.opts.context_budget);
    defer r.budget = prior;
    r.executeCalls(a, b, key) catch |err| {
        if (b.results.items.len != 0 and b.results.items.len == r.session.meta.intents.len) _ = try r.session.selectHead(r.session.meta.branch, b.guard.pre_head, .{ .guard = b.guard, .results = b.results.items });
        return err;
    };
}

const ChildEnv = bg.ChildEnv;

fn childEnv(r: *const Runtime, buf: *ChildEnv, elapsed_ms: u64) []const m.EnvEntry {
    const limits = r.opts.limits;
    var entries = &buf.entries;
    entries[0] = .{ .key = "HANU_AGENT_LEDGER", .value = r.ledger_path };
    entries[1] = .{ .key = "HANU_AGENT_RUN", .value = &r.run_id };
    var n: usize = 2;
    if (limits.max_turns) |turns| {
        entries[n] = .{ .key = "HANU_MAX_TURNS", .value = std.fmt.bufPrint(&buf.turns, "{d}", .{@as(u64, turns) -| r.spend.turns}) catch unreachable };
        n += 1;
    }
    if (limits.max_cost_microusd) |max| {
        const spent = r.costs().total;
        if (spent != null or limits.hard) {
            const left = max -| (spent orelse max);
            entries[n] = .{ .key = "HANU_MAX_COST", .value = if (left == 0) "0" else m.feedback.dollars(&buf.cost, left)[1..] };
            n += 1;
        }
    }
    if (limits.timeout_ms) |ms| {
        entries[n] = .{ .key = "HANU_TIMEOUT", .value = std.fmt.bufPrint(&buf.timeout, "{d}s", .{(ms -| elapsed_ms) / 1000}) catch unreachable };
        n += 1;
    }
    if (limits.hard) {
        entries[n] = .{ .key = "HANU_HARD_LIMITS", .value = "1" };
        n += 1;
    }
    return entries[0..n];
}

fn executeCalls(r: *Runtime, a: A, b: *Batch, key: Mail.Key) !void {
    try b.results.ensureUnusedCapacity(a, b.planned.len);
    for (b.planned) |call| try r.session.checkIntent(b.guard, call.call_id); // preflight the entire set before the first spawn
    for (b.planned, 1..) |call, index| {
        try r.pollControls();
        if (r.target != null) break; // never claim an unlaunched call as a joined result
        // Never use model-controlled IDs as filesystem paths. A name is unique to this turn and call.
        const artifact = try a.print("artifacts/{d}-{s}.log", .{ @backingInt(b.guard.epoch), m.BlobHash.of(call.call_id).hex() });
        _ = try r.session.dir.createDirPathStatus(r.io, "artifacts", .fromMode(0o700));
        const file = try r.session.dir.createFile(r.io, artifact, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer file.close(r.io);
        var w = file.writerStreaming(r.io, &.{});
        const draft = try r.session.draftPath(a, b.guard);
        const dest = try r.session.dir.realPathFileAlloc(r.io, artifact, a);
        var scratch = std.heap.ArenaAllocator.init(r.gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var child: ChildEnv = undefined;
        var env: [5 + child.entries.len]m.EnvEntry = undefined;
        env[0] = .{ .key = "HANU_CONTEXT_FILE", .value = draft };
        var count: usize = 1;
        if (r.opts.interactive) {
            env[count] = .{ .key = "HANU_TODO_FILE", .value = try std.fs.path.join(a, &.{ std.fs.path.dirname(draft).?, todo_file }) };
            count += 1;
        }
        const handoff = if (r.opts.canTask() and !b.plan.inhibit) try Store.Handoff.create(tmp, r.io, r.session.working, b.guard.epoch, @intCast(index), b.plan.remaining, try r.table(tmp), .{ .policy = r.opts.background, .results = b.guard.snapshot.background, .starts = b.starts }) else null;
        defer if (handoff) |h| h.close();
        if (handoff) |h| {
            env[count] = .{ .key = "HANU_TASK_STATE", .value = h.state_path };
            env[count + 1] = .{ .key = "HANU_TASK_STAGING", .value = h.staging_path };
            count += 2;
        }
        if (r.note_file) |path| {
            env[count] = .{ .key = "HANU_NOTE_FILE", .value = path };
            count += 1;
        }
        const budget = r.childEnv(&child, r.elapsedMs());
        @memcpy(env[count..][0..budget.len], budget);
        count += budget.len;
        var job: ExecJob = .{
            .pub_ = .{ .rt = r, .key = key },
            .a = a,
            .shell = b.shell,
            .call = call,
            .opts = .{
                .scratch = r.session.dir,
                .host_env = env[0..count],
                .private_env = r.opts.private_env,
                .worker_env = r.opts.worker_env,
                .spill = &w.interface,
                .spill_path = dest,
                .call_id = call.call_id,
                .cancel = &r.stop,
            },
        };
        errdefer if (!job.authorized.isSet()) r.session.dir.deleteFile(r.io, artifact) catch {};
        const cwd = try exec.effectiveCwd(a, b.shell, call.args);
        try r.report(.{ .tool_call = call });
        try r.report(.{ .tool_started = call.call_id });
        var f = try r.io.concurrent(ExecJob.run, .{&job});
        r.session.markIntent(b.guard, .{
            .call_id = call.call_id,
            .command = call.args.command,
            .description = call.args.description,
            .cwd = cwd,
        }) catch |err| {
            f.cancel(r.io);
            return err;
        };
        job.authorized.set(r.io);
        // wait joins the worker even on observer error. Preserve any concrete receipt first.
        var wait_error: ?anyerror = null;
        _ = r.wait(key, .exec, &f) catch |err| blk: {
            wait_error = err;
            break :blk null;
        };
        const result = job.out catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.InvalidCommand, error.NoExecutable, error.PermissionDenied, error.AccessDenied, error.Canceled => m.ToolExec{
                .call_id = call.call_id,
                .command = call.args.command,
                .description = call.args.description,
                .effective_cwd = cwd,
                .cancelled = err == error.Canceled,
                .head_tail_output = @errorName(err),
            },
            else => return err,
        };
        b.results.appendAssumeCapacity(result);
        if (result.spill_path == null) try r.session.dir.deleteFile(r.io, artifact);
        if (wait_error) |err| return err;
        // A navigation racing an already reaped child must not relabel its receipt.
        if (key.epoch != r.epoch) break;
        if (handoff) |h| {
            const receipt = try r.accept(tmp, b, h, result, cwd);
            if (receipt) |msg| b.results.items[b.results.items.len - 1].head_tail_output = try a.print("{s}\n[host: {s}]", .{ result.head_tail_output, msg });
        }
        b.shell = try m.context.afterTool(b.shell, result);
        try r.report(.{ .tool_summary = .{
            .id = call.call_id,
            .output = b.results.items[b.results.items.len - 1].head_tail_output,
            .code = result.exit_code,
            .failed = result.state() != .ok,
            .timed_out = result.timed_out,
            .cancelled = result.cancelled,
            .bytes = result.total_bytes,
            .ms = result.duration_ms,
            .archive = result.spill_path,
            .log_incomplete = result.log_incomplete,
        } });
        try r.report(.{ .tool_finished = call.call_id });
    }
    try r.pollControls();
}

fn loadBlobs(r: *Runtime, a: A, rows: []const m.context.Row) ![]const m.context.ResolvedBlob {
    var out: std.ArrayList(m.context.ResolvedBlob) = .empty;
    var seen = std.AutoHashMap([32]u8, void).init(a);
    for (rows) |row| for (row.refs()) |ref| {
        // Leave damaged refs unresolved. The codec rejects them when it builds the request.
        const h = m.BlobHash.parse(ref) catch continue;
        if ((try seen.getOrPut(h.digest)).found_existing) continue;
        const bytes = r.session.getBlob(a, h) catch |err| switch (err) {
            error.FileNotFound, error.BlobMismatch, error.FileChanged, error.NotRegular => continue,
            else => return err,
        };
        try out.append(a, .{ .hash = h, .bytes = bytes });
    };
    return out.items;
}

fn retryStatus(r: *Runtime, attempt: u8, max: u8, ms: u32, f: provider.segment.Failure) !void {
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

const FileController = struct { mutex: *Io.Mutex, changed: *Io.Condition };

const TurnCapture = struct {
    // Only the owner touches these fields. A rejected turn can overlap the
    // previous worker's cleanup, but never uses its result or events.
    active: bool = false,
    rejected: bool = false,
    head: ?m.NodeId = null,
    worker: ?Io.Future(void) = null,

    ready: Io.Event = .unset,
    close: Io.Event = .unset,
    stop: Io.Event = .unset,

    fn endpoints(r: *Runtime, a: A) !m.TurnFiles {
        if (try worktreeRoot(r.io, r.launch_path) == null) return error.NotWorktree;
        var d = try exec.TurnDiff.start(a, r.io, r.base, r.launch_path, .{ .stop = &r.capture.stop });
        defer d.deinit();
        r.capture.ready.set(r.io);
        try r.capture.close.wait(r.io);
        return d.finish();
    }

    fn run(r: *Runtime, controller: ?FileController, observer: Observer) void {
        var arena = std.heap.ArenaAllocator.init(r.gpa);
        const files = endpoints(r, arena.allocator()) catch |err| exec.TurnDiff.failure(err);
        // Even an early discovery failure belongs to the eventual published head.
        r.capture.ready.set(r.io);
        r.capture.close.waitUncancelable(r.io);
        if (controller) |c| c.mutex.lockUncancelable(r.io);
        r.queue.postFiles(r.io, .{ .arena = arena, .value = files });
        if (controller) |c| {
            c.changed.broadcast(r.io);
            c.mutex.unlock(r.io);
        } else if (observer.notifyIdle) |notify| notify(observer.ptr.?);
    }
};

fn startFiles(r: *Runtime) void {
    if (r.opts.record_files == null and r.observer.files == null) return;
    const c = &r.capture;
    if (c.active) return;
    c.active = true;
    if (c.worker != null) {
        c.rejected = true;
        return;
    }
    c.* = .{ .active = true };
    c.worker = r.io.concurrent(TurnCapture.run, .{ r, r.file_controller, r.observer }) catch {
        c.rejected = true;
        return;
    };
}

fn checkBaseline(r: *Runtime) void {
    const c = &r.capture;
    if (!c.active or c.rejected or c.ready.isSet()) return;
    c.rejected = true;
    c.stop.set(r.io);
}

fn deliverFiles(r: *Runtime, value: m.TurnFiles) void {
    const head = r.capture.head orelse return;
    r.capture.head = null;
    var walk = r.session.tree().ancestors(r.session.meta.head);
    while (walk.next() catch return) |node| {
        if (node.id == head) break;
    } else return;
    var files = value;
    files.head = head;
    if (r.opts.record_files) |record| record(&r.session, files) catch |err| std.log.warn("turn files: {t}", .{err});
    if (r.observer.files) |observer| observer.notify(observer.ptr, files);
}

/// The controller may call run more than once for one headless result.
pub fn closeFiles(r: *Runtime) void {
    const c = &r.capture;
    if (!c.active) return;
    r.checkBaseline();
    c.active = false;
    if (c.head == null) c.stop.set(r.io);
    c.close.set(r.io);
    if (c.rejected) r.deliverFiles(exec.TurnDiff.failure(error.Canceled));
}

fn awaitFiles(r: *Runtime) void {
    if (r.capture.worker) |*job| {
        job.await(r.io);
        r.capture.worker = null;
    }
}

pub fn hasFiles(r: *Runtime) bool {
    r.queue.mutex.lockUncancelable(r.io);
    defer r.queue.mutex.unlock(r.io);
    return r.queue.files != null;
}

/// Never join a live probe. A mailbox receipt means all Git work is over.
pub fn drainFiles(r: *Runtime) void {
    var result = r.queue.takeFiles(r.io) orelse return;
    defer result.arena.deinit();
    r.awaitFiles();
    if (!r.capture.active) r.deliverFiles(result.value);
}

fn retireFiles(r: *Runtime) void {
    r.drainFiles();
    const c = &r.capture;
    c.active = false;
    c.stop.set(r.io);
    c.close.set(r.io);
    r.deliverFiles(exec.TurnDiff.failure(error.Canceled));
}

/// Shutdown runs after output, while the observer and session are still alive.
pub fn shutdownFiles(r: *Runtime) void {
    r.closeFiles();
    r.awaitFiles();
    r.drainFiles();
}

fn reportCommit(r: *Runtime, result: Store.Commit) !void {
    r.budget = result.budget.configured(r.opts.context_window, r.opts.context_budget);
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

fn disarm(r: *Runtime) void {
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

const LimitState = struct {
    report: enum { pending, reached, unknown } = .pending,
    crossed: bool = false,
    noticed: bool = false,
};

pub fn beginLimits(r: *Runtime) void {
    r.limit_hit = null;
    for (&r.limit_state.values) |*state| state.crossed = false;
}

fn elapsedMs(r: *const Runtime) u64 {
    return @intCast(Io.Clock.awake.now(r.io).toMilliseconds() - r.started_ms);
}

const Costs = struct { own: ?u64, children: ?u64, total: ?u64, truncated: bool = false };

pub fn costs(r: *const Runtime) Costs {
    const own = r.spend.cost_microusd;
    const unknown: Costs = .{ .own = own, .children = null, .total = null };
    const agents = r.session.dir.openDir(r.io, "agents", .{ .follow_symlinks = false }) catch return unknown;
    defer agents.close(r.io);
    const dir = agents.openDir(r.io, &r.run_id, .{ .iterate = true, .follow_symlinks = false }) catch return unknown;
    defer dir.close(r.io);
    const sum = ledger.scan(r.gpa, r.io, dir, &r.run_id) catch return unknown;
    const children = if (sum.truncated and r.opts.limits.hard) null else ledger.add(sum.own, sum.descendants);
    if (sum.truncated) std.log.warn("agent ledger truncated at 256 entries", .{});
    return .{ .own = own, .children = children, .total = ledger.add(own, children), .truncated = sum.truncated };
}

fn strongest(set_: m.LimitSet) ?m.LimitKind {
    if (set_.contains(.time)) return .time;
    if (set_.contains(.cost)) return .cost;
    if (set_.contains(.turns)) return .turns;
    return null;
}

fn limitView(r: *const Runtime, cost: Costs) m.LimitView {
    const limits = r.opts.limits;
    var v: m.LimitView = .{ .limits = limits, .own = r.spend, .total_cost_microusd = cost.total, .elapsed_ms = if (limits.timeout_ms != null) r.elapsedMs() else 0 };
    v.note_file = r.note_file != null;
    if (limits.max_turns) |n| if (r.spend.turns >= n) {
        v.announce.insert(.turns);
    };
    if (limits.max_cost_microusd) |n| if (if (v.total_cost_microusd) |spent| spent >= n else limits.hard) {
        v.announce.insert(.cost);
    };
    if (limits.timeout_ms) |ms| if (v.elapsed_ms >= ms) {
        v.announce.insert(.time);
    };
    return v;
}

pub fn observeLimits(r: *Runtime, idle: bool) !void {
    const cost = r.costs();
    const v = r.limitView(cost);
    for (std.enums.values(m.LimitKind)) |kind| {
        const state = r.limit_state.getPtr(kind);
        const unknown = kind == .cost and v.limits.max_cost_microusd != null and cost.total == null;
        const reached = v.announce.contains(kind);
        if (!unknown and !reached) continue;
        const next: @TypeOf(state.report) = if (unknown) .unknown else .reached;
        if (state.report == next) continue;
        if (state.report == .pending) state.crossed = reached;
        state.report = next;
        try r.report(.{ .limit = .{
            .kind = kind,
            .hard = v.limits.hard,
            .idle = idle,
            .known = cost.total != null,
            .cost_own = cost.own,
            .cost_children = cost.children,
            .cost_total = cost.total,
            .max_microusd = v.limits.max_cost_microusd,
            .ledger_truncated = cost.truncated,
        } });
    }
}

fn beforeSend(r: *Runtime) !void {
    if (!r.opts.limits.hard) return;
    const hit = strongest(r.limitView(r.costs()).announce) orelse return;
    r.limit_hit = hit;
    try r.observeLimits(false);
    return error.LimitReached;
}

fn loop(r: *Runtime, origin: Origin, prompt: ?[]const u8) !void {
    var ended = false;
    defer r.endTurn(&ended); // also covers returns before a batch exists
    if (!r.session.usable) return error.ReopenRequired;
    if (r.session.unknown() or r.session.meta.intents.len != 0) return error.EffectsUnknown;
    const first_node = r.session.tree().nodes.len;
    var summary: m.TurnSummary = .{};
    var original = if (m.isBlank(prompt orelse "")) null else prompt;
    var new_outputs: usize = 0;
    var start_mem = std.heap.ArenaAllocator.init(r.gpa);
    defer start_mem.deinit();
    var starts: []const m.task.Start = &.{};
    var finishing = false;
    if (r.opts.link.key.len == 0) {
        try r.set(.{ .blocked = .{ .kind = .auth, .msg = "provider credential missing" } });
        return error.MissingCredential;
    }
    if (r.held and original != null) {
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
            if (r.takeTarget()) |nav| {
                try r.reconcileTo(nav, null);
                return error.Reconciled;
            }
            r.drainFiles();
            if (!r.queue.hasPendingWork(r.io)) break;
        }
        if (r.held or r.exiting.load(.acquire)) return;
        // The last queued input can be recalled between commit and this Guard.
        if (finishing and r.steered == 0) return r.finish(a, summary, &ended);
        if (original != null or r.steered != 0) {
            current = .human;
        } else if (current == .human and new_outputs == 0) return;
        if (current == .background) {
            var pause_buf: [64]u8 = undefined;
            if (r.pauseReason(&pause_buf)) |why| {
                r.disarm();
                if (new_outputs != 0) {
                    r.link.reset(); // Last outputs are durable but absent from the WS prefix.
                    try r.set(.{ .blocked = .{ .kind = .question, .msg = why } });
                }
                return;
            }
            if (new_outputs == 0 and !r.canAutoWake()) return;
        }
        try r.beforeSend();
        var g = try r.session.begin(a, current);
        r.startFiles();
        r.pending_wake = null; // This snapshot includes all settled results, regardless of origin.
        defer r.session.releaseGuard(g);
        // Restore an abandoned draft only when no effect needs evidence.
        errdefer if (r.session.usable and r.session.active and r.session.meta.epoch == g.epoch and r.session.meta.intents.len == 0) {
            _ = r.session.selectHead(r.session.meta.branch, g.pre_head, null) catch {
                r.session.usable = false;
            };
        };
        if (r.session.meta.status != .working) try r.set(.{ .working = .{} });
        g.soft_budget = r.opts.context_budget;
        const snap = g.snapshot;
        var batch: Batch = .{ .guard = g, .shell = snap.shell, .first_node = first_node, .starts = starts };
        r.planning = &batch.plan;
        defer {
            batch.plan.discard(&r.slots);
            r.planning = null;
            r.refreshTasks();
        }
        var next = false; // only falling off this body continues the turn
        defer if (!next) r.endTurn(&ended);
        var nodes: std.ArrayList(m.NodeKind) = .empty;
        var msgs: std.ArrayList([]const u8) = .empty;
        if (original) |v| {
            try msgs.append(a, v);
            try nodes.append(a, .{ .user_message = .{ .text = v } });
            original = null;
        }
        for (r.steering[0..r.steered]) |v| {
            const msg = try a.dupe(u8, v.text);
            try msgs.append(a, msg);
            try nodes.append(a, .{ .user_message = .{ .text = msg, .source = .steer } });
        }
        r.dropSteering();
        r.publishSteering(false);
        try r.report(.{ .steering_count = 0 });
        for (msgs.items) |msg| try r.report(.{ .user = msg });
        var budget = try r.link.budget(msgs.items.len != 0, r.opts.model);
        const live = try r.archiveNotices(a);
        const sample: ?m.task.Facts = if (!r.opts.canTask()) null else if (starts.len != 0) starts[0].facts else r.backgroundFacts();
        var ticket = r.fence.issue();

        while (true) {
            try ticket.check();
            try r.beforeSend();
            var attempt_ar = std.heap.ArenaAllocator.init(r.gpa);
            defer attempt_ar.deinit();
            const key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
            const tmp = attempt_ar.allocator();
            const full = r.link.prefix(budget) == null;
            const rows = try provider.codec.rows(tmp, snap.bytes, if (full) null else new_outputs);
            const request = try r.link.prepare(tmp, budget, .{
                .instructions = r.prompt,
                .history = rows,
                .background = if (full) snap.background else &.{},
                .running = if (sample) |v| v.running else null,
                .memory = if (sample) |v| v.memory else .{},
                .starts = starts,
                .live = live,
                .blobs = if (full) try r.loadBlobs(tmp, rows) else &.{},
                .messages = msgs.items,
                .model = r.opts.model,
                .effort = r.opts.reasoning_effort,
                .max_tokens = r.opts.max_tokens,
                .store = r.opts.store,
            });
            try budget.issue(r.link.opts.policy);
            try r.report(.{ .connecting = @tagName(budget.wire) });
            if (budget.used > 1) try r.set(.{ .working = .{} });
            var job: ModelJob = .{
                .pub_ = .{ .rt = r, .key = key },
                .request = request,
                .t = ticket,
            };
            {
                var f = try r.io.concurrent(ModelJob.run, .{&job});
                defer r.charge(&job);
                _ = try r.wait(key, .model, &f);
            }
            try r.observeLimits(false);
            // Observe the joined stream, not a (possibly dropped) preview. Both
            // complete and sealed-only plans live until this attempt is released.
            batch.planned = if (job.out) |*out| switch (out.*) {
                .complete => |*v| v.model.tool_calls,
                .failed => |failure| failure.partial.tool_calls,
            } else |_| &.{};
            if (r.takeTarget()) |nav| return r.reconcileTo(nav, &batch);
            if (r.link.last_wire) |wire| try r.report(.{ .link_state = .{ .name = @tagName(wire), .seq = r.link.segment_seq } });
            switch (try job.out) {
                .failed => |failure| {
                    // Earlier batches are committed. Only this response's effects can block replay.
                    const effect = r.session.meta.intents.len != 0 or batch.results.items.len != 0;
                    const d = r.link.afterFailure(&budget, failure.why, effect);
                    switch (d) {
                        .canceled => return error.Canceled,
                        .stop, .incomplete => {
                            r.provider_error = try failure.why.describe(&r.retry_buf, full and snap.background.len != 0);
                            if (failure.why.partial or d == .incomplete) {
                                try nodes.append(a, .{ .model_turn = failure.partial });
                                try r.reportCommit(try r.session.commit(g, nodes.items, Io.Clock.real.now(r.io).toMilliseconds()));
                                const dropped_after_tool = summary.total != 0 and failure.why.partial and
                                    (failure.why.kind == .drop or failure.why.kind == .closed);
                                try r.report(.{ .turn_incomplete = .{
                                    .text = failure.partial.assistant_text,
                                    .reasoning = failure.partial.reasoning_summary,
                                    .calls = failure.partial.tool_calls,
                                    .reason = r.provider_error.?,
                                    .stop_reason = if (dropped_after_tool) .stream_dropped_after_tool else .@"error",
                                } });
                            }
                            return error.ProviderFailed;
                        },
                        .retry => |ms| {
                            batch.planned = &.{};
                            if (failure.why.partial) try r.report(.rollback);
                            ticket = r.fence.issue();
                            try r.retryStatus(budget.used + 1, r.link.opts.policy.max_attempts, ms, failure.why);
                            const retry_key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
                            var waiter = try r.io.concurrent(timer, .{ Publish{ .rt = r, .key = retry_key }, ticket, ms });
                            const wake = try r.wait(retry_key, .timer, &waiter);
                            if (r.takeTarget()) |nav| return r.reconcileTo(nav, &batch);
                            if (!r.link.opts.policy.enabled) return error.RetryDisabled;
                            ticket = wake orelse return error.Canceled;
                            continue;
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
                    try r.dispatch(a, &batch, key, recorded.usage);
                    if (r.takeTarget()) |nav| return r.reconcileTo(nav, &batch);
                    for (batch.results.items) |result| try nodes.append(a, .{ .tool_exec = result });
                    g.background = try batch.plan.delta(a, &r.slots);
                    try r.queue.reserve(r.io, r.gpa, g.background.new.len);
                    _ = start_mem.reset(.retain_capacity);
                    const sa = start_mem.allocator();
                    const next_starts = try sa.alloc(m.task.Start, g.background.new.len);
                    for (next_starts, g.background.new) |*dst, reg| dst.* = .{ .id = try sa.dupe(u8, reg.id) };
                    starts = next_starts;
                    g.reset_auto = current == .human and msgs.items.len != 0;
                    g.limits = r.limitView(r.costs());
                    for (std.enums.values(m.LimitKind)) |kind| {
                        if (r.opts.limits.hard or r.limit_state.get(kind).noticed) g.limits.announce.remove(kind);
                    }
                    const committed = r.session.commit(g, nodes.items, Io.Clock.real.now(r.io).toMilliseconds()) catch |err| {
                        if (r.session.usable and r.session.active) _ = try r.session.selectHead(r.session.meta.branch, g.pre_head, .{ .guard = g, .results = batch.results.items });
                        return err;
                    };
                    if (committed.reset_auto) {
                        r.armed = r.opts.canTask();
                    }
                    r.activate(&batch.plan, committed.head);
                    try r.acknowledge(g.background.new, next_starts);
                    if (committed.notice_sealed) {
                        var notices = g.limits.announce.iterator();
                        while (notices.next()) |kind| r.limit_state.getPtr(kind).noticed = true;
                        if (r.limit_hit) |prior| g.limits.announce.insert(prior);
                        r.limit_hit = strongest(g.limits.announce);
                    }
                    try r.observeLimits(false);
                    try r.reportCommit(committed);
                    if (g.background.new.len != 0) try r.report(.{ .bg_count = r.session.meta.pending_bg.len });
                    for (batch.results.items) |result| summary.include(result);
                    if (!std.mem.eql(u8, batch.shell.cwd, snap.shell.cwd)) try r.report(.{ .cwd = batch.shell.cwd });
                    if (v.model.assistant_text.len != 0) try r.report(.{ .answer = v.model.assistant_text });
                    new_outputs = v.model.tool_calls.len;
                    finishing = new_outputs == 0;
                    if (finishing and r.steered == 0) return r.finish(a, summary, &ended);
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
        r.disarm();
        msg = if (msg) |issues| try a.print("{s} · {s}", .{ why, issues }) else why;
    }
    try r.session.setStatus(.done);
    // The TUI can act on done before this worker runs its cleanup defers.
    r.endTurn(ended);
    try r.report(.{ .status = .{ .done = .{ .msg = msg } } });
}

pub fn run(r: *Runtime, origin: Origin, prompt: ?[]const u8) !void {
    std.debug.assert(origin == .human or prompt == null);
    if (!r.capture.active) r.retireFiles();
    defer if (r.file_controller == null) r.closeFiles();
    r.provider_error = null;
    r.stop.store(false, .release);
    defer if (r.session.unknown() or !r.session.usable or r.exiting.load(.acquire)) r.clearInputs();
    r.loop(origin, prompt) catch |err| {
        r.disarm();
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
        if (r.takeTarget()) |v| r.gpa.free(v.branch);
        r.link.reset();
        if (!r.session.usable) return err;
        if (!r.session.active) _ = try r.drainBackground();
        if (err == error.PrivateHistoryMismatch) r.provider_error = "PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh";
        try r.set(.{ .@"error" = .{ .msg = r.provider_error orelse @errorName(err) } });
        return err;
    };
    _ = try r.drainBackground();
}

/// Whether `takeSteering()` has steering ready before any other control.
pub fn hasNextSteering(r: *Runtime) bool {
    if (r.steered != 0) return true;
    r.queue.mutex.lockUncancelable(r.io);
    defer r.queue.mutex.unlock(r.io);
    if (r.queue.cancel_pending) return false;
    for (r.queue.items[0..r.queue.len]) |ev| {
        if (ev.data != .command) continue;
        switch (ev.data.command) {
            .task_window => continue,
            .steer, .enqueue => return true,
            else => return false,
        }
    }
    return false;
}

/// Skip task windows but stop at other controls so navigation cannot
/// discard steering that arrived before it at the end of a turn.
pub fn takeSteering(r: *Runtime) !bool {
    while (r.queue.popCommandMatching(r.io, .steering)) |ev| {
        defer ev.release(r.gpa);
        try r.command(ev.data.command);
    }
    return r.steered != 0;
}

/// Owner-only between turns. Deferred navigation never drains past a user.
pub fn drainCommands(r: *Runtime) !void {
    r.drainFiles();
    defer if (r.session.unknown() or !r.session.usable) r.clearInputs();
    while (true) {
        if (r.cancel_idle) {
            r.cancel_idle = false;
            try r.set(.idle);
        }
        const ev = r.queue.popCommandMatching(r.io, if (r.opts.defer_navigation) .controls else .all) orelse break;
        defer ev.release(r.gpa);
        try r.command(ev.data.command);
        if (r.takeTarget()) |v| try r.reconcileTo(v, null);
    }
    _ = try r.drainBackground();
}

fn pollControls(r: *Runtime) !void {
    while (r.target == null) {
        const ev = r.queue.popCommandMatching(r.io, .live) orelse break;
        defer ev.release(r.gpa);
        r.command(ev.data.command) catch |err| switch (err) {
            error.NotCommittedBoundary, error.TaskUnavailable => try r.report(.{ .diagnostic = @errorName(err) }),
            else => return err,
        };
    }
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
fn table(r: *Runtime, a: A) ![]const m.task.Slot {
    const slots = try a.alloc(m.task.Slot, r.slots.order.items.len);
    r.queue.mutex.lockUncancelable(r.io);
    defer r.queue.mutex.unlock(r.io);
    for (r.slots.order.items, slots) |i, *row| {
        row.* = r.stateLocked(i, r.slots.get(i) orelse return error.EffectsUnknown);
        // The handoff exposes a started task's archive before its first read.
        if (row.state != .staged and row.progress == null) row.progress = .{};
    }
    return slots;
}

/// A task that can still deliver a result, regardless of the visible page.
pub fn hasTask(r: *const Runtime, id: m.task.Id) bool {
    return r.slots.ids.contains(id);
}

pub fn taskViews(r: *Runtime) TaskViews {
    return r.taskWindow(0);
}

/// Owner-only. The rows expire on the next call. No worker receipt crosses this boundary.
pub fn taskWindow(r: *Runtime, cursor: u32) TaskViews {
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
        const state = r.stateLocked(i, s);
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

fn endTurn(r: *Runtime, ended: *bool) void {
    if (ended.*) return;
    ended.* = true;
    if (r.observer.ended) |f| f(r.observer.ptr.?);
}

fn refreshTasks(r: *Runtime) void {
    if (r.observer.tasks) |f| {
        const view = r.taskViews();
        if (view.version == r.reported_tasks) return;
        r.reported_tasks = view.version;
        f(r.observer.ptr.?, view);
    }
}

fn accept(r: *Runtime, a: A, b: *Batch, h: Store.Handoff, result: m.ToolExec, cwd: []const u8) !?[]const u8 {
    const accepted = h.seal(a) catch |err| return try a.print("task operations discarded: {t}", .{err});
    if (accepted.ops.len == 0) return null;
    if (b.plan.inhibit) return "task operations discarded: /bg cancel all";
    if (result.state() != .ok) return "task operations discarded: Bash did not exit successfully";
    if (b.guard.origin == .background and r.autoPaused()) {
        for (accepted.ops) |op| if (op.op == .watch) return "task operations discarded: auto budget exhausted";
    }
    defer r.refreshTasks();
    try b.plan.accept(&r.slots, &r.session, accepted, b.shell, cwd);
    return "task operations staged for batch publication";
}

/// No allocation or fallible observer between the Meta point and live ownership.
fn activate(r: *Runtime, p: *bg.Plan, head: m.NodeId) void {
    for (p.reserved.items) |i| {
        const s = r.slots.get(i).?;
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
    for (p.cancel.items) |i| r.stopTask(r.slots.get(i).?);
    for (p.reserved.items) |i| {
        const s = r.slots.get(i).?;
        s.launch(.{
            .policy = r.opts.background,
            .budget = &r.live_saved,
            .changed = &r.archive_version,
            .startup = &r.startup,
            .queue = &r.queue,
            .base = r.base,
            .private_env = r.opts.private_env,
            .worker_env = r.opts.worker_env,
            .host_env = r.childEnv(&s.child_env, r.elapsedMs()),
            .wake = .{ .ptr = r.observer.ptr, .notifyIdle = r.observer.notifyIdle },
        });
    }
    if (p.reserved.items.len != 0) r.slots.version += 1;
    p.reserved.clearRetainingCapacity();
    p.discard(&r.slots);
    r.refreshTasks();
}

/// Freeze once per logical request, not on transport retry. Settlement
/// still carries these facts even if this request omits or loses a notice.
fn archiveNotices(r: *Runtime, a: A) ![]const m.task.LiveNotice {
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

fn backgroundFacts(r: *Runtime) m.task.Facts {
    const memory = exec.memory.sample(r.io);
    return .{ .memory = memory, .running = @intCast(r.queue.runningCount(r.io)) };
}

/// Copy start outcomes before drainBackground can retire a fast worker. IDs
/// are owned by the next logical request, not the worker or attempt arena.
fn acknowledge(r: *Runtime, registrations: []const Store.Registration, starts: []m.task.Start) !void {
    if (starts.len == 0) return;
    for (registrations, starts) |reg, *start| {
        const s = r.slots.get(reg.slot).?;
        while (true) {
            const spawned = r.queue.awaitStart(r.io, s.token, r.target == null) orelse {
                try r.pollControls();
                continue;
            };
            if (!spawned) {
                const failure = s.result.?;
                start.cause = failure.cause orelse "cancelled";
                start.headroom = failure.headroom;
            }
            break;
        }
    }
    const sample = r.backgroundFacts();
    for (registrations, starts) |reg, *start| {
        start.facts = sample;
        r.slots.get(reg.slot).?.start = sample;
    }
}

/// The only publication path for completions. Deliberately never starts a turn.
pub fn drainBackground(r: *Runtime) !bool {
    if (r.session.active or r.session.meta.intents.len != 0) return false;
    errdefer r.disarm();
    var changed = false;
    while (true) {
        if (r.queue.readyCount(r.io) == 0 and r.slots.joined == 0) return changed;
        var ar = std.heap.ArenaAllocator.init(r.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const count = r.slots.order.items.len;
        const stamps = try a.alloc(Mail.Completion, count);
        const receipts = try a.alloc(Store.Settlement, count);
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
                const result = s.result.?;
                receipts[n] = .{ .token = s.token, .result = result };
                if (result.status != .cancelled) reportable = true;
                n += 1;
            }
        }
        // Consume every collected token before returning. Real receipts stay
        // joined, even if another slot in this drain has lost its evidence.
        if (lost or n != 0) r.refreshTasks();
        if (lost) {
            r.disarm();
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
            if (sample == null) sample = r.backgroundFacts();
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
            r.disarm();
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
        for (receipts[0..n]) |entry| r.slots.release(entry.token.slot, false);
        r.slots.compact();
        r.refreshTasks();
        const nodes = r.session.tree().nodes;
        try r.report(.{ .bg_count = r.session.meta.pending_bg.len });
        for (nodes[nodes.len - n ..]) |node| try r.report(.{ .background_result = node.kind.background_result });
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
    r.disarm();
    for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
        if (s.phase == .running) r.stopTask(s);
    };
    r.refreshTasks();
    for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
        if (s.phase == .running) s.awaitWorker();
    };
    // Never assume an open guard has been reconciled during an error shutdown.
    if (r.session.active or r.session.meta.intents.len != 0) {
        for (r.slots.order.items) |i| if (r.slots.get(i)) |s| {
            if (s.phase == .running) s.phase = .joined;
        };
        r.refreshTasks();
        if (r.session.meta.pending_bg.len != 0) return error.EffectsUnknown;
        return;
    }
    _ = try r.drainBackground();
}

fn backgroundCommand(r: *Runtime, op: Mail.Background) !void {
    if (!r.opts.canTask()) return error.TaskUnavailable;
    var ar = std.heap.ArenaAllocator.init(r.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    if (op == .list) {
        const view = r.taskViews();
        var list: std.ArrayList(u8) = .empty;
        try list.print(a, "bg {d} tasks · {s}", .{ view.total, r.session.meta.branch });
        if (r.opts.background.max_tasks != 0) try list.print(a, " · background.max_tasks={d}", .{r.opts.background.max_tasks});
        try list.print(a, " · running: {d}", .{view.running + view.cancel_requested});
        for (view.rows) |v| {
            const id = try v.id.text(a);
            if (v.state == .unknown) {
                try list.print(a, "\n{s}", .{try m.feedback.unknownBackground(a, id)});
                continue;
            }
            const s = r.slots.get(v.slot).?;
            const staged = v.state == .staged;
            const elapsed = if (staged) 0 else @max(0, Io.Clock.awake.now(r.io).toMilliseconds() - s.start_ms);
            try list.print(a, "\nslot {d} {s} {t} · origin #{d} · {d}ms · {s}", .{ v.slot, id, v.state, @backingInt(if (staged) r.session.meta.head else s.token.origin_head), elapsed, if (v.progress) |p| try m.feedback.archiveStatus(a, p) else "archive pending" });
            if (v.progress) |p| try list.print(a, " · {s}", .{if (p.hasArchive()) s.path else "no archive"});
        }
        if (view.next != null) try list.print(a, "\n+{d}", .{view.total - view.rows.len});
        for (try r.recent(a)) |res| try list.print(a, "\n{s}", .{try m.feedback.background(a, res)});
        return r.report(.{ .bg_list = .{ .text = list.items } });
    }
    if (r.session.unknown()) return error.EffectsUnknown;
    const one = if (op == .cancel) r.slots.ids.get(op.cancel) orelse return r.report(.{ .bg_list = .{ .text = bg_note.not_found } }) else null;
    errdefer r.refreshTasks();
    if (op == .all) if (r.planning) |p| {
        p.inhibit = true;
    };
    const indices: []const u32 = if (one) |i| try a.dupe(u32, &.{i}) else try a.dupe(u32, r.slots.order.items);
    var cancel: std.ArrayList(u32) = .empty;
    var revoked: std.ArrayList(m.task.Id) = .empty;
    for (indices) |i| {
        const s = r.slots.get(i).?;
        r.queue.mutex.lockUncancelable(r.io);
        const v = r.stateLocked(i, s);
        r.queue.mutex.unlock(r.io);
        switch (v.state) {
            .staged => {
                try revoked.append(a, r.slots.entries.get(i).?.id);
                r.planning.?.revoke(&r.slots, i);
            },
            .ready => if (one != null) return r.report(.{ .bg_list = .{ .text = bg_note.finished } }),
            .running, .cancel_requested => try cancel.append(a, i),
        }
    }
    const waiting = try a.alloc(m.task.Id, cancel.items.len);
    if (cancel.items.len != 0) {
        try r.session.markCancel(cancel.items);
        for (cancel.items, waiting) |i, *id| {
            const entry = r.slots.entries.get(i).?;
            id.* = entry.id;
            r.stopTask(entry.run.?);
        }
    }
    r.refreshTasks();
    try r.report(.{ .bg_list = .{ .text = bg_note.requested, .waiting = waiting, .revoked = revoked.items } });
}

fn stopTask(r: *Runtime, s: *bg.Slot) void {
    r.queue.cancellingTask(r.io, s.token, true);
    s.stop.store(true, .release);
    s.bg.wake.set(r.io);
    r.slots.version += 1;
}

pub fn recent(r: *Runtime, a: A) ![]const m.BackgroundResult {
    var out: std.ArrayList(m.BackgroundResult) = .empty;
    var walk = r.session.tree().ancestors(r.session.meta.head);
    const branch = m.BlobHash.of(r.session.meta.branch).hex();
    while (try walk.next()) |node| if (node.kind == .background_result and std.mem.eql(u8, &branch, node.kind.background_result.branch_ref)) {
        try out.append(a, node.kind.background_result);
        if (out.items.len == 16) break;
    };
    return out.items;
}

pub const log = Store.writeLog;
pub const inventory = Store.inventory;
pub const stats = Store.stats;

pub const HandoffRun = struct {
    dir: []const u8,
    nonce: [32]u8,
    cwd: []const u8,
    head: u64,
    git_start: ?Io.Future(anyerror!exec.GitState) = null,

    pub fn init(a: A, r: *const Runtime, cwd: []const u8, dest: ?[]const u8) !HandoffRun {
        const dir = if (dest) |d|
            if (Io.Dir.path.isAbsolute(d)) d else try Io.Dir.path.join(a, &.{ cwd, d })
        else
            try Io.Dir.path.join(a, &.{ try r.session.dir.realPathFileAlloc(r.io, ".", a), "handoff" });
        return .{
            .dir = dir,
            .nonce = r.run_id,
            .cwd = cwd,
            .head = @backingInt(r.session.meta.head),
        };
    }

    pub fn prepareNote(info: *const HandoffRun, a: A, io: Io) ![]const u8 {
        _ = try Io.Dir.cwd().createDirPathStatus(io, info.dir, .fromMode(0o700));
        return Io.Dir.path.join(a, &.{ info.dir, try a.print("{s}-note.md", .{info.nonce}) });
    }

    pub fn probe(info: *HandoffRun, a: A, r: *const Runtime) void {
        info.git_start = r.io.concurrent(exec.gitState, .{ a, r.io, r.base, info.cwd, null }) catch null;
    }

    pub fn cancel(info: *HandoffRun, io: Io) void {
        if (info.git_start) |*f| _ = f.cancel(io) catch {};
    }

    fn changed(info: *HandoffRun, a: A, r: *const Runtime) !m.ChangedFiles {
        const start = if (info.git_start) |*f| try f.await(r.io) else return error.ConcurrencyUnavailable;
        const end = try exec.gitState(a, r.io, r.base, info.cwd, start);
        const paths = end.dirty.values();
        return .{ .git_head_start = start.head, .git_head_end = end.head, .paths = paths[0..@min(200, paths.len)], .truncated = start.truncated or end.truncated or paths.len > 200 };
    }
};

pub const HandoffPaths = struct { json: []const u8, md: []const u8 };

pub fn turnNote(r: *const Runtime, a: A, since_ns: i96) ?[]const u8 {
    const path = r.note_file orelse return null;
    return Store.fs.readNote(a, r.io, .cwd(), path, since_ns) catch null;
}

pub fn writeHandoff(r: *const Runtime, a: A, info: *HandoffRun, turn: u64, status: []const u8, reason: m.StopReason, unknown: bool, crossed: []const m.LimitKind, note: ?[]const u8) !HandoffPaths {
    const dir = try Io.Dir.cwd().createDirPathOpen(r.io, info.dir, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true, .follow_symlinks = false } });
    defer dir.close(r.io);
    const cost = r.costs();
    var facts: inventory.RunFacts = .{
        .launch_path = info.cwd,
        .start_head = info.head,
        .status = status,
        .stop_reason = reason,
        .effects_unknown = unknown,
        .limits_crossed = crossed,
        .note = note,
        .ledger_truncated = cost.truncated,
        .usage = .{ .own = r.spend, .children_cost_microusd = cost.children, .elapsed_ms = r.elapsedMs() },
    };
    if (info.changed(a, r)) |files| facts.changed_files = files else |err| facts.changed_files_error = @errorName(err);
    const sv = try inventory.read(a, r.io, r.session.dir);
    const h = try inventory.handoffOf(a, r.opts.session_id, &sv, facts);
    const stem = try a.print("{s}-t{d}", .{ info.nonce, turn });
    try inventory.writeHandoff(a, r.io, dir, stem, h);
    const base = try Io.Dir.path.join(a, &.{ info.dir, stem });
    return .{ .json = try a.print("{s}.json", .{base}), .md = try a.print("{s}.md", .{base}) };
}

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
    const budget = try r.link.budget(true, ledgerOpts.model);
    for ([_][]const u8{ "bad", &m.BlobHash.of("missing").hex() }) |ref| {
        const rows = [_]m.context.Row{.{ .kind = .assistant, .opaque_ref = ref }};
        const resolved = try r.loadBlobs(a, &rows);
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
    var budget = try r.link.budget(true, opts.model);
    try budget.issue(r.link.opts.policy);
    const usage: provider.Usage = .{ .input_tokens = 3, .output_tokens = 1 };
    var stream: provider.codec.Stream = .{ .arena = t.allocator };
    stream.recordUsage(usage);
    stream.recordUsage(usage);
    job.out = .{ .failed = .{ .why = .{ .kind = .drop }, .partial = stream.partial(), .usage = stream.latest_usage } };
    r.charge(&job);
    const failure = (try job.out).failed;
    try t.expectEqual(4, r.spend.cost_microusd.?);
    try t.expectEqualStrings(opts.model, failure.partial.model);
    try t.expectEqualDeep(m.MeterSnapshot{}, failure.partial.usage);

    try t.expect(r.link.afterFailure(&budget, failure.why, false) == .retry);
    try budget.issue(r.link.opts.policy);
    job.out = .{ .complete = .{ .model = .{}, .blobs = &.{}, .usage = usage } };
    r.charge(&job);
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
            r.charge(&job);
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
    try t.expectError(error.LimitReached, r.beforeSend());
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
    const view = r.limitView(r.costs());
    const meter = try m.feedback.formatForModel(a, .{}, .{ .call_id = "x", .exit_code = 0 }, null, view);
    try t.expect(std.mem.find(u8, meter, "cost=$0.000006/$0.000006") != null and std.mem.find(u8, meter, "child") == null);
    try t.expect(std.mem.find(u8, try m.feedback.notice(a, view), " Includes workers.") != null);
    r.opts.limits.hard = true;
    try t.expectError(error.LimitReached, r.beforeSend());
    try childReport(a, &r, 2, &info.nonce, 3, null);
    try t.expect(r.costs().total == null);
    try t.expectError(error.LimitReached, r.beforeSend());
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
    try t.expectError(error.LimitReached, r.beforeSend());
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
    const entries = r.childEnv(&buf, 2000);
    r.spend.turns = 6;
    try t.expectEqualStrings("2", envValue(entries, "HANU_MAX_TURNS").?);
    try t.expectEqualStrings("1.000002", envValue(entries, "HANU_MAX_COST").?);
    try t.expectEqualStrings("3s", envValue(entries, "HANU_TIMEOUT").?);
    try t.expectEqualStrings("1", envValue(entries, "HANU_HARD_LIMITS").?);
    try t.expectEqualStrings(&r.run_id, envValue(entries, "HANU_AGENT_RUN").?);
    try t.expect(std.mem.endsWith(u8, envValue(entries, "HANU_AGENT_LEDGER").?, try ar.allocator().print("/agents/{s}", .{r.run_id})));
    r.opts.limits.hard = false;
    r.spend.cost_microusd = 1000007;
    const zero = r.childEnv(&buf, 6000);
    try t.expectEqualStrings("0", envValue(zero, "HANU_MAX_TURNS").?);
    try t.expectEqualStrings("0", envValue(zero, "HANU_MAX_COST").?);
    try t.expectEqualStrings("0s", envValue(zero, "HANU_TIMEOUT").?);
    try t.expect(envValue(zero, "HANU_HARD_LIMITS") == null);
    r.spend.cost_microusd = null;
    try t.expect(envValue(r.childEnv(&buf, 0), "HANU_MAX_COST") == null);
    r.opts.limits.hard = true;
    try t.expectEqualStrings("0", envValue(r.childEnv(&buf, 0), "HANU_MAX_COST").?);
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

const TestPeer = struct {
    const t = std.testing;

    fn receive(listener: *Io.net.Server, a: A, items: []const u8) ![]const u8 {
        return respond(listener, a, .ok, items);
    }

    fn respond(listener: *Io.net.Server, a: A, status: std.http.Status, items: []const u8) ![]const u8 {
        const stream = try listener.accept(t.io);
        defer stream.close(t.io);
        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &in);
        var writer = stream.writer(t.io, &out);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        const body = try request.readerExpectNone(&.{}).allocRemaining(a, .limited(64 * 1024));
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
    const expected = try Options.stripTodoPrompt(a, try m.prompt.build(a, cwd, os, "bash", opts.skills, .{}));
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
    const fixed = try Options.stripTodoPrompt(a, try m.prompt.build(a, cwd, host_os, "bash", &.{}, .{ .role = opts.identity.role }));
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
    var budget = try r.link.budget(true, r.opts.model);
    const epoch = r.epoch;
    try budget.issue(r.link.opts.policy);
    const body = try provider.codec.encode(a, .ws, .{ .model = "fixture", .messages = &.{"hello"} }, null);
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
        try r.retryStatus(2, r.link.opts.policy.max_attempts, d.retry, failure);
        const ticket = r.fence.issue();
        const key: Mail.Key = .{ .epoch = r.epoch, .attempt = ticket.generation };
        _ = try r.session.begin(a, .human);
        var sleeper = try t.io.concurrent(timer, .{ Publish{ .rt = &r, .key = key }, ticket, d.retry });
        sleeper.await(t.io); // timer is ready and in the REAL mailbox
        try r.post(.cancel);
        const wake = (try r.wait(key, .timer, &sleeper)).?;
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
    var budget = try r.link.budget(true, r.opts.model);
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
    _ = try r.wait(key, .model, &worker);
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
    try r.dispatch(a, &b, retry_key, final.model.usage);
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
    for (0..3) |_| r.queue.popCommand(t.io).?.release(t.allocator);
    try r.post(.cancel);
    const e = try r.queue.take(t.io, .model, false);
    defer e.release(t.allocator);
    try t.expect(e.data == .command and e.data.command == .cancel);
    for (0..17) |_| try r.command(.{ .steer = "hi" });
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
        try t.expectError(error.ConcurrencyUnavailable, r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{}));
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
                try r.reportCommit(try r.session.commit(pre, &.{.{ .model_turn = .{ .usage = .{ .input = 17 } } }}, 0));
                try t.expect(r.budget.last_stale);
            }
            const g = try r.session.begin(a, .human);
            var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell };
            const calls = [_]m.Call{ .{ .call_id = "one", .args = .{ .command = "printf 1 >> ran" } }, .{ .call_id = "two", .args = .{ .command = "printf 2 >> ran" } }, .{ .call_id = "three", .args = .{ .command = "printf 3 >> ran" } } };
            batch.planned = &calls;
            try t.expectError(error.SummaryFailed, r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{}));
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
    try r.reportCommit(result);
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
    try r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{ .input = 42 });
    try t.expect(batch.results.items[0].cancelled);
    try t.expectEqualDeep(measured, r.budget);
    try t.expectError(error.Reconciled, r.reconcileTo(r.takeTarget().?, &batch));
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
    try r.reportCommit(result);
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
    try r.reportCommit(target);
    try r.reportCommit(try s.commit(try s.begin(a, .human), &.{.{ .model_turn = .{ .usage = .{ .input = 80 } } }}, 2));
    try t.expectEqual(80, r.budget.last_in.?);
    const g = try s.begin(a, .human);
    const path = try s.draftPath(a, g);
    try s.working.deleteFile(t.io, path);
    try s.working.createDir(t.io, path, .default_dir);
    try r.command(.{ .rewind = target.head });
    try t.expectError(error.Reconciled, r.reconcileTo(r.takeTarget().?, &.{ .guard = g, .shell = g.snapshot.shell }));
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
    try r.reportCommit(result);
    try t.expectEqualDeep(expected, capture.edit.?);
    try t.expectEqualDeep(result.budget, capture.budget.?);
    try t.expectEqualDeep(result.budget, r.budget);
    try t.expectEqual(result.head, capture.head.?);
}

test {
    _ = project_instructions;
    _ = @import("recovery_test.zig");
}

test "saturated mailbox delivers coalesced cancel and rejects ABA on slot reuse" {
    const t = std.testing;
    var q: Mail = .{};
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
    try t.expect(q.hasPendingWork(t.io));
    try t.expect(q.complete(t.io, token));
    const stamp = q.watermark(t.io);
    try t.expect(!q.complete(t.io, token));
    try t.expectEqual(stamp, q.watermark(t.io));
    try t.expectEqual(1, q.watermark(t.io));
    var buf: [1]Mail.Completion = undefined;
    const first = q.collect(t.io, t.allocator, &buf)[0];
    try t.expectEqual(token, first.token);
    try t.expectEqual(1, first.seq);
    const old = token;
    token.generation += 1;
    try q.reserve(t.io, t.allocator, 1);
    q.expect(t.io, token);
    try t.expect(!q.complete(t.io, old));
    try t.expectEqual(1, q.watermark(t.io));
    try t.expectEqual(0, q.readyCount(t.io));
    try t.expect(q.complete(t.io, token));
    try t.expectEqual(1, q.readyCount(t.io));
    try t.expectEqual(256, q.len);
    const stop: Mail.Event = .{ .key = key, .data = .{ .command = .cancel } };
    try q.post(t.io, t.allocator, stop);
    try q.post(t.io, t.allocator, stop);
    try t.expect(q.popCommand(t.io).?.data.command == .cancel);
    try t.expect(!q.cancel_pending and q.len == 256);
    try q.post(t.io, t.allocator, stop);
    try t.expect((try q.take(t.io, .model, true)).data == .ended);
    try t.expect((try q.take(t.io, .model, false)).data.command == .cancel);
    try q.post(t.io, t.allocator, stop);
    q.clear(t.io, t.allocator);
    try t.expect(q.popCommand(t.io) == null);
    try t.expect(q.hasPendingWork(t.io)); // still has a completion, no commands
    _ = q.collect(t.io, t.allocator, &buf);
    try t.expect(!q.hasPendingWork(t.io));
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
    try t.expectEqual(5, r.queue.readyCount(t.io));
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
    r.activate(&plan, reg.head);
    const starts = try a.alloc(m.task.Start, ops.len);
    for (starts, ops) |*dst, op| dst.* = .{ .id = op.id };
    try r.acknowledge(g.background.new, starts);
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
    try r.command(.{ .steer = "stale" });
    const head = r.session.meta.head;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
    try t.expect(r.slots.get(0) == null);
    try t.expect(r.session.unknown() and r.session.local.get(0) == null and r.steered == 0);
    try t.expectEqual(.@"error", r.session.meta.status);
    try t.expectEqual(1, r.session.meta.pending_bg.len);
    try t.expectError(error.EffectsUnknown, r.command(.{ .steer = "late" }));
    try r.command(.ack_effects);
    try t.expect(!r.session.unknown() and r.session.meta.pending_bg.len == 0 and r.session.meta.head == head);
}

const test_advisor: Options = .{
    .link = .{ .url = "http://fixture.invalid", .key = "" },
    .model = "fixture",
    .session_id = "local",
    .identity = .{ .role = .advisor },
    .interactive = true,
};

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
    try t.expectEqual(0, r.queue.readyCount(t.io));
    try t.expect(r.session.meta.pending_bg.len == 1 and std.meta.eql(token, r.session.local.get(0).?));
    try t.expectError(error.TurnActive, r.session.acknowledgeEffects());
    slot.result.?.exit_code = null;
    try t.expect(try r.drainBackground());
    try t.expectEqual(.spawn_failed, (try r.session.tree().get(r.session.meta.head)).kind.background_result.status);
    try t.expectEqualDeep(sampled, (try r.session.tree().get(r.session.meta.head)).kind.background_result.finish);
    try t.expect(r.slots.get(0) == null and r.session.meta.pending_bg.len == 0);
    try env.put("PATH", t.environ.getPosix("PATH").?);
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
    for (0..2) |cancel| {
        const g = try r.session.begin(a, .human);
        var b: Batch = .{
            .guard = g,
            .shell = g.snapshot.shell,

            .planned = &.{.{ .call_id = "tool", .args = .{ .command = "true" } }},
        };
        try r.session.markIntent(g, .{ .call_id = "tool" });
        try b.results.append(a, .{ .call_id = "tool", .exit_code = 0 });
        if (cancel != 0) try b.plan.cancel.append(a, 0);
        try r.command(.cancel);
        try t.expectError(error.Reconciled, r.reconcileTo(r.takeTarget().?, &b));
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
    try r.command(.{ .bg = .all });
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
    const hint = r.pending_wake.?;
    r.pending_wake.?.last_id = m.BlobHash.of("forged");
    try t.expect(!r.canAutoWake());
    r.pending_wake = hint;
    try r.command(.{ .bg = .all });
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
            try t.expectEqual(1, r.queue.readyCount(r.io));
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
        const h = try Store.Handoff.create(a, r.io, r.session.working, batch.guard.epoch, call, batch.plan.remaining, try r.table(a), .{});
        defer h.close();
        var env = std.process.Environ.Map.init(a);
        try env.put("HANU_TASK_STATE", h.state_path);
        try env.put("HANU_TASK_STAGING", h.staging_path);
        var out: Io.Writer.Allocating = .init(a);
        if (cancel) |id| _ = try taskCli(a, r.io, &env, &.{ "cancel", try id.text(a) }, &out.writer, null);
        if (watch) |cmd| _ = try taskCli(a, r.io, &env, &.{ "watch", "--timeout-s", "60", "--", cmd }, &out.writer, null);
        _ = try r.accept(a, batch, h, .{ .call_id = "bash", .exit_code = 0 }, "/");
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
    try r.command(.{ .bg = .{ .cancel = trace.rows[1].?.id } });
    try t.expect(trace.rows[1] == null);
    try TaskTrace.stage(&r, a, &batch, 5, running.id, null);
    try t.expect(trace.rows[0].?.state == .cancel_requested and trace.rows[0].?.cancel_staged);
    try r.command(.cancel);
    try t.expectError(error.Reconciled, r.reconcileTo(r.takeTarget().?, &batch));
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
    try t.expectError(error.ReopenRequired, r.command(.{ .bg = .all }));
    r.session.usable = true;
    try t.expect(trace.rows[0].?.state == .running and trace.rows[1] == null);
    try r.command(.{ .bg = .{ .cancel = trace.rows[0].?.id } });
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
    const state = try r.table(t.allocator);
    defer t.allocator.free(state);
    try t.expect(state[0].state == .running);
    slot.token = r.session.local.get(0).?;
    const key: Mail.Key = .{ .epoch = r.epoch, .attempt = 1 };
    try r.queue.post(t.io, r.gpa, .{ .key = key, .data = .{ .ended = .model } });
    var done: Io.Future(void) = .{ .any_future = null, .result = {} };
    // Activation can already see .ready. Observe only the pending mailbox edge in wait.
    var trace: TaskTrace = .{};
    r.observer = .{ .ptr = &trace, .tasks = TaskTrace.observe };
    _ = try r.wait(key, .model, &done);
    try t.expect(trace.rows[0].?.state == .ready and slot.phase == .running);
    try t.expectEqual(1, r.queue.readyCount(t.io));
    try t.expectEqual(0, r.queue.len);
    slot.result.?.exit_code = 7;
    try r.post(.clear);
    const head = r.session.meta.head;
    try t.expectError(error.InvalidBackground, r.drainCommands());
    try t.expect(slot.phase == .joined and trace.rows[0].?.state == .ready and r.session.meta.head == head);
    try t.expectEqual(0, r.queue.readyCount(t.io));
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
                try r.post(.{ .recall = .{ .tail = r.tailId(), .request = 1 } });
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
    const first = r.queue.inputTail(t.io);
    try r.post(.{ .steer = "last-B" });
    try r.post(.{ .recall = .{ .tail = r.queue.inputTail(t.io), .request = 1 } });
    var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
    defer _ = peer.cancel(t.io) catch {};
    try r.run(.human, null);
    const body = try peer.await(t.io);
    try t.expect(std.mem.count(u8, body, "first-A") == 1 and std.mem.find(u8, body, "last-B") == null);
    try t.expect(trace.copies == 1 and r.steered == 0 and trace.view.len == 0);
    try r.post(.{ .steer = "first-A" });
    const fresh = r.queue.inputTail(t.io);
    try t.expect(fresh > first);
    try r.post(.{ .recall = .{ .tail = first, .request = 2 } });
    try r.drainCommands();
    try t.expect(trace.copies == 1 and trace.misses == 1 and r.tailId() == fresh and trace.view.items[0].id == fresh);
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
            var peer = try t.io.concurrent(TestPeer.respond, .{ &listener, a, if (mode == .timer) std.http.Status.service_unavailable else std.http.Status.ok, if (mode == .exec) cmd else "" });
            defer _ = peer.cancel(t.io) catch {};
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
        try t.expectEqual(3, std.mem.count(u8, body, "\"role\":\"user\""));
        const items = (try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{})).object.get("input").?.array.items;
        for (r.session.tree().nodes[1..4], [_][]const u8{ "A", "B", "C" }, 0..) |node, text, i| {
            try t.expectEqualStrings(text, items[items.len - 3 + i].object.get("content").?.string);
            try t.expectEqualStrings(text, node.kind.user_message.text);
            try t.expect(node.kind.user_message.source == .steer);
        }
        try t.expect(!r.held and r.steered == 0 and trace.attempts == 1 and r.session.meta.auto_used == 0);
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
        const old = r.tailId();
        trace.mode = .fail_cwd;
        try r.post(nav);
        try r.post(.{ .recall = .{ .tail = old, .request = old } });
        try t.expectError(error.ObserverRejected, r.drainCommands());
        trace.mode = .plain;
        try r.drainCommands();
        try t.expect(r.queue.inputTail(t.io) == 0 and trace.copies == 0 and !r.held);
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
    try r.post(.{ .recall = .{ .tail = r.tailId(), .request = 1 } });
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
    try r.command(.cancel);
    try r.post(.{ .retry = false });
    try t.expect(r.target != null and r.queue.readyCount(t.io) == 0);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "release", .data = "" });
    var f = try t.io.concurrent(Join.reap, .{ &j, Publish{ .rt = &r, .key = key } });
    _ = try r.wait(key, .exec, &f);
    try t.expectEqual(1, j.edges);
    try t.expect(r.queue.len == 1 and r.queue.items[0].data.command == .retry);
    try t.expect(r.queue.readyCount(t.io) == 1 and r.slots.get(0).?.phase == .running);
    try t.expect(r.session.meta.pending_bg.len == 1);
    r.observer.tasks = null;
    try t.expect(try r.drainBackground());
}

test "the plan file is read only from a regular file, never through a symlink" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "elsewhere.md", .data = "- [>] leak\n" });
    try tmp.dir.symLink(t.io, "elsewhere.md", todo_file, .{});
    try t.expectEqualStrings("", readPlan(t.io, tmp.dir, &buf));
    try tmp.dir.deleteFile(t.io, todo_file);
    try tmp.dir.writeFile(t.io, .{ .sub_path = todo_file, .data = "- [>] plan\n" });
    try t.expectEqualStrings("- [>] plan\n", readPlan(t.io, tmp.dir, &buf));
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
    const limits = child.limitView(child.costs());
    try t.expectEqual(0, limits.own.turns);
    try t.expectEqual(0, limits.total_cost_microusd.?);
    try t.expect(limits.announce.count() == 0);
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
            .files = .{ .ptr = &trace, .notify = Trace.files },
        });
        defer r.deinit();
        const g = try r.session.begin(a, .human);
        defer r.session.releaseGuard(g);
        if (case == .next) try tmp.dir.writeFile(t.io, .{ .sub_path = "eof", .data = "" });
        if (case == .late) try tmp.dir.writeFile(t.io, .{ .sub_path = "slow", .data = "" });
        r.startFiles();
        if (case != .late) {
            try r.capture.ready.waitTimeout(t.io, limit);
            if (case != .idle) try tmp.dir.writeFile(t.io, .{ .sub_path = "slow", .data = "" });
        }
        const committed = if (case == .late) late: {
            try Trace.waitProbe(tmp.dir);
            var batch: Batch = .{ .guard = g, .shell = g.snapshot.shell, .planned = &.{.{
                .call_id = "first",
                .args = .{ .command = "true" },
            }} };
            try r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
            try t.expect(r.capture.rejected);
            break :late try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = batch.planned } }, .{ .tool_exec = batch.results.items[0] } }, 0);
        } else try r.session.commit(g, &.{.{ .model_turn = .{} }}, 1);
        try r.reportCommit(committed);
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
            try t.expect(r.queue.hasPendingWork(t.io));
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
    const Recorder = struct {
        fn record(_: *Session, _: m.TurnFiles) !void {}
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", ledgerOpts, false, .{});
    defer r.deinit();
    r.startFiles();
    try t.expect(!r.capture.active and r.capture.worker == null);
    r.opts.record_files = Recorder.record;
    r.startFiles();
    try t.expect(r.capture.active and r.capture.worker != null);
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
    try t.expectEqual(257, q.watermark(t.io));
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
    if (kind == .model) try r.command(.cancel) else r.link.opts.policy.enabled = false;
    var worker = try t.io.concurrent(Probe.run, .{ &probe, Publish{ .rt = &r, .key = key }, kind, ticket });
    const wake = try r.wait(key, kind, &worker);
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
    r.refreshTasks();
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
            try r.command(.cancel);
            try r.post(.{ .retry = false });
            trace.delivered.reset();
            trace.before_end = false;
        }
        var f = try t.io.concurrent(Trace.silent, .{ &trace, Publish{ .rt = &r, .key = key } });
        _ = try r.wait(key, .exec, &f);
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
    const first = r.taskViews();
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
    try t.expectEqual(3, r.taskViews().rows[5].id.epoch);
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
    const view = resumed.taskViews();
    try t.expectEqual(6, view.rows.len);
    try t.expectEqual(6, view.unknown);
    try t.expect(!resumed.armed and resumed.session.unknown());
    for (view.rows, 0..) |row, i| {
        try t.expectEqual(i, row.slot);
        try t.expectEqual(i + 1, row.id.op);
        try t.expectEqual(.unknown, row.state);
    }
    try resumed.command(.ack_effects);
    try t.expectEqual(0, resumed.taskViews().total);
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
        if (r.queue.readyCount(t.io) != 0) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expect(r.queue.readyCount(t.io) != 0);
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
    try r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
    try t.expectEqual(0, batch.results.items[0].exit_code.?);
    _ = try r.session.commit(g, &.{ .{ .model_turn = .{ .tool_calls = batch.planned } }, .{ .tool_exec = batch.results.items[0] } }, 0);
    try t.expect(try r.drainBackground());
    const result = (try r.session.tree().get(r.session.meta.head)).kind.background_result;
    try t.expectEqual(.spawn_failed, result.status);
    try t.expectEqualStrings("fd_headroom", result.cause.?);
    try t.expect(result.headroom.?.use.? + result.headroom.?.need + m.task.Headroom.reserve > limited.cur);
    try t.expect(r.taskViews().running > 0);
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
    var r = try init(t.allocator, t.io, tmp.dir, &env, "/", test_advisor, false, .{});
    defer r.deinit();
    r.session.io.vtable = &hooks;
    hooks.processSpawn = struct {
        fn refuse(_: ?*anyopaque, _: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
            return error.SystemResources;
        }
    }.refuse;
    for ([_][]const u8{ "SystemResources", "SystemFdQuotaExceeded" }) |cause| {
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
    const views = r.taskViews();
    try t.expectEqual(100000, views.rows[2].progress.?.observed_bytes);
    const notices = try r.archiveNotices(a);
    try t.expect(notices.len >= 2);
    try t.expectEqual(0, (try r.archiveNotices(a)).len);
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
        .files = .{ .ptr = &trace, .notify = Trace.files },
    });
    defer r.deinit();
    const g = try r.session.begin(a, .human);
    defer r.session.releaseGuard(g);
    r.startFiles();
    try t.expect(r.capture.active and r.capture.worker != null and r.capture.worker.?.any_future != null);
    const committed = try r.session.commit(g, &.{.{ .model_turn = .{} }}, 1);
    try r.reportCommit(committed);

    Counter.awaits.store(0, .monotonic);
    r.shutdownFiles();
    try t.expectEqual(@as(usize, 1), Counter.awaits.load(.monotonic));
    try t.expect(r.capture.worker == null);
    try t.expect(!r.hasFiles());
    try t.expectEqual(@as(usize, 1), trace.reports);
    try t.expectEqual(committed.head, trace.head);

    // Second shutdown is idempotent (e.g. Controller.deinit followed by Runtime.deinit).
    r.shutdownFiles();
    try t.expectEqual(@as(usize, 1), Counter.awaits.load(.monotonic));

    // Draining a queued result after worker is already cleared must not panic.
    r.capture.head = committed.head;
    r.queue.postFiles(io, .{ .arena = .init(t.allocator), .value = exec.TurnDiff.failure(error.NotWorktree) });
    r.drainFiles();
    try t.expect(!r.hasFiles());
    try t.expectEqual(@as(usize, 2), trace.reports);
}

test "headless omits HANU_TODO_FILE from prompt and Bash env while interactive retains both" {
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

        var peer = try t.io.concurrent(TestPeer.receive, .{ &listener, a, "" });
        defer _ = peer.cancel(t.io) catch {};
        try r.run(.human, "go");
        const body = try peer.await(t.io);
        const wire = try std.json.parseFromSliceLeaky(struct { instructions: []const u8 }, a, body, .{ .ignore_unknown_fields = true });
        try t.expectEqual(interactive, std.mem.find(u8, wire.instructions, "HANU_TODO_FILE") != null);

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
        try r.dispatch(a, &batch, .{ .epoch = r.epoch, .attempt = 1 }, .{});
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
