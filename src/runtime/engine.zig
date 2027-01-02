//! Single control owner. Workers post observations; only this reducer can authorize a tool.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("hanu_model");
const Store = @import("hanu_store");
pub const profiles = Store.model_profile;
pub const ledger = @import("ledger.zig");
const provider = @import("hanu_provider");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Mail = @import("queue.zig");
const FeedbackMod = @import("feedback.zig");
const project_instructions = @import("project_instructions.zig");
const tr = provider.transport;
const Io = std.Io;
const A = std.mem.Allocator;
const Runtime = @This();

pub const host_os = switch (builtin.os.tag) {
    .linux => "Linux",
    .macos => "macOS",
    else => @compileError("unsupported Hanu host"),
};

pub const Role = m.Role;
pub const Image = m.Image;
pub const isBlank = m.isBlank;
pub const ServedModel = provider.codec.ServedModel;
pub const SystemFingerprint = tr.SystemFingerprint;
pub const FeedbackInput = FeedbackMod.FeedbackInput;
pub const FeedbackAck = FeedbackMod.FeedbackAck;
pub const FlushSummary = FeedbackMod.FlushSummary;
pub const FeedbackTargetChoice = FeedbackMod.FeedbackTargetChoice;
pub const ActiveTurn = FeedbackMod.ActiveTurn;
pub const PendingBind = FeedbackMod.PendingBind;
pub const taskCli = Store.Handoff.cli;
pub const taskRequest = m.task.request;
pub const openArchiveAt = Store.openArchiveAt;
pub const Identity = Store.Identity;
pub const inspectLaunch = Store.inspectLaunch;
pub const environment_notice = m.feedback.environment_notice;
pub const ForkFailure = Store.ForkFailure;
pub const fork = Store.fork;
pub const worktreeRoot = project_instructions.worktreeRoot;
pub const gitLaunch = exec.gitLaunch;
pub const baseEnvironment = exec.snapshot.baseEnvironment;
pub const threadMask = exec.threadMask;

/// Files and folders under `cwd`, relative to it. A folder ends in `/`.
pub fn listPaths(a: A, tmp: A, io: Io, base: *const std.process.Environ.Map, cwd: []const u8, stop: *const Io.Event) ![]const []const u8 {
    // Unlike `worktreeRoot`, Git follows a `.git` that is a link.
    var at: ?[]const u8 = cwd;
    const in_git = while (at) |dir| : (at = Io.Dir.path.dirname(dir)) {
        if (Io.Dir.cwd().access(io, try Io.Dir.path.join(tmp, &.{ dir, ".git" }), .{})) |_| break true else |err| if (err != error.FileNotFound) return err;
    } else false;
    return exec.listPaths(a, tmp, io, base, cwd, in_git, stop);
}

pub const Selection = struct {
    model: []const u8,
    effort: m.Effort,
    levels: std.EnumSet(m.Effort) = .full,
    price: ?m.Price = null,
    context_window: u64 = 0,
    context_budget: u64 = 0,
    max_tokens: ?u32 = null,
};

pub const Options = struct {
    background: m.task.Policy = .{},
    record_files: bool = false,
    interactive: bool = false,
    live_steering: bool = false,
    defer_navigation: bool = false,
    identity: Identity = .{},
    expected_head: ?m.NodeId = null,
    private_env: []const []const u8 = &.{},
    worker_env: []const m.EnvEntry = &.{},
    self_exe: ?[]const u8 = null,
    parent_ledger: ?[]const u8 = null,
    parent_run: ?[]const u8 = null,
    advisor_text: []const u8 = "",
    replace_advisor: bool = false,
    link: tr.Options,
    provider_name: ?[]const u8 = null,
    missing_credential: []const u8 = "provider credential missing",
    model: []const u8,
    price: ?m.Price = null,
    limits: m.Limits = .{},
    context_window: u64 = 0,
    max_tokens: ?u32 = null,
    context_budget: u64 = 0,
    session_id: []const u8,
    /// True while `init` writes the files of a new session, and after that fails.
    storing: ?*bool = null,
    reasoning_effort: []const u8 = "medium",
    levels: std.EnumSet(m.Effort) = .full,
    store: bool = false,
    skills: []const []const u8 = &.{},
    data_root: ?[]const u8 = null,
    project_key: ?[]const u8 = null,
    base_url: []const u8 = "",
    rsi_mode: m.RsiMode = .manual,
    run_purpose: m.RunPurpose = .normal,
    prompt_overlay: ?m.prompt_overlay.Overlay = null,

    pub fn rsiEnabled(o: Options) bool {
        return o.rsi_mode != .off;
    }

    pub fn wireModel(o: *const Options) []const u8 {
        return m.wireModel(o.model, o.provider_name);
    }

    pub fn canTask(o: Options) bool {
        return o.interactive and o.identity.role == .advisor and o.link.supportsBackground();
    }
};

pub const Report = union(enum) {
    inspect: Mail.Inspect,
    /// `tail` is the end of the saved log, borrowed until return. Empty when it could not be read.
    background_result: struct { result: m.BackgroundResult, tail: []const u8 = "" },
    bg_count: usize,
    bg_list: BgAnswer,
    reconciled: struct { branch: []const u8, head: m.NodeId, action: m.Action, workspace_reverted: bool = false },
    interrupted: m.Interruption,
    effects_unknown: struct { intents: usize, bg_id: []const u8 },
    effects_resolved: struct { branch: []const u8, head: m.NodeId, cleared: usize },
    turn_incomplete: struct { text: []const u8, reasoning: []const u8, calls: []const m.Call, reason: []const u8, stop_reason: m.StopReason = .@"error" },
    diagnostic: []const u8,
    user: []const u8,
    /// A user message with images, in place of `user`.
    user_images: struct { text: []const u8, images: []const m.Image },
    tool_call: m.Call,
    /// Typed by the user with `!`. The tool reports that follow describe it.
    user_command: m.Call,
    tool_preview: @FieldType(@FieldType(Mail.Event, "data"), "output"),
    tool_summary: struct {
        id: []const u8,
        output: []const u8,
        code: ?u8,
        failed: bool,
        task_id: ?[]const u8 = null,
        timed_out: bool = false,
        cancelled: bool = false,
        bytes: u64,
        ms: u64,
        archive: ?[]const u8 = null,
        log_incomplete: bool = false,

        pub const jsonStringify = m.writeCallFields;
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
    feedback_ack: FeedbackAck,
    rollback,
    steering_full,

    pub fn tool(tool_exec: m.ToolExec, output: []const u8) Report {
        return .{ .tool_summary = .{
            .id = tool_exec.call_id,
            .output = output,
            .code = tool_exec.exit_code,
            .failed = tool_exec.task_id == null and tool_exec.state() != .ok,
            .task_id = tool_exec.task_id,
            .timed_out = tool_exec.timed_out,
            .cancelled = tool_exec.cancelled,
            .bytes = tool_exec.total_bytes,
            .ms = tool_exec.duration_ms,
            .archive = tool_exec.spill_path,
            .log_incomplete = tool_exec.log_incomplete,
        } };
    }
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
    kind: enum { list, requested, finished, not_found, discarded } = .list,
    list: List = .{},
    waiting: []const m.task.Id = &.{},
    revoked: []const m.task.Id = &.{},

    /// Borrowed for one report. Keep display text out of the task ledger.
    pub const List = struct {
        branch: []const u8 = "",
        max_tasks: u32 = 0,
        total: usize = 0,
        running: usize = 0,
        rows: []const Row = &.{},
        recent: []const m.BackgroundResult = &.{},
    };
    pub const Row = struct {
        slot: u32,
        id: m.task.Id,
        state: @FieldType(TaskView, "state"),
        origin: m.NodeId = .root,
        elapsed_ms: i64 = 0,
        progress: ?m.task.Progress = null,
        archive: ?[]const u8 = null,
    };
};

pub const SteeringView = struct {
    len: usize = 0,
    held: bool = false,
    items: [16]struct { id: u64 = 0, preview: [160]u8 = @splat(0) } = @splat(.{}),
};

/// Report slices are borrowed only for the duration of the synchronous receive callback.
pub const MoveToken = Mail.MoveToken;
pub const Movable = Mail.Movable;
pub const MoveStage = enum { spawning, claiming, claimed };

/// Available to interactive controllers and in-process test hosts; not a CLI command.
pub fn moveToBackground(r: *Runtime, token: MoveToken) !void {
    try r.post(.{ .move_to_background = token });
}

pub const Observer = struct {
    movable: ?*const fn (*anyopaque, Movable) anyerror!void = null,
    /// Non-projecting publication. Never seals the foreground transcript.
    handed_over: ?*const fn (*anyopaque, MoveToken, m.NodeId, m.ToolExec) void = null,
    /// Owner-only callback. File paths and hunks are borrowed until return.
    files: ?*const fn (*anyopaque, m.TurnFiles) void = null,
    /// Interactive projection only. Never part of the Report/JSONL stream.
    tasks: ?*const fn (*anyopaque, TaskViews) void = null,
    steering: ?*const fn (*anyopaque, SteeringView, bool) void = null,
    /// The turn starts no further request or tool. Called before done and the final task refresh.
    ended: ?*const fn (*anyopaque) void = null,
    /// Null for failed attempts; a completed response may omit its model name.
    charged: ?*const fn (*anyopaque, m.MeterSnapshot, ?ServedModel) void = null,
    /// Borrowed original text; true acknowledges a completed, infallible copy.
    recall: ?*const fn (*anyopaque, u64, ?[]const u8) bool = null,
    feedback_targets: ?*const fn (*anyopaque, []const FeedbackTargetChoice) anyerror!void = null,
    notifyIdle: ?*const fn (*anyopaque) void = null,
    ptr: ?*anyopaque = null,
    receive: ?*const fn (*anyopaque, Report) anyerror!void = null,
};

pub const Origin = Store.Origin;
pub const WakeHint = struct { control: u64, head: m.NodeId, last_id: m.BlobHash };

pub const Target = struct { head: m.NodeId, branch: []const u8, action: m.Action };
pub const FrozenProvenance = struct {
    route_key: [64]u8,
    effective_prompt_hash: [64]u8,
    run_purpose: m.RunPurpose,
    profile_hash: ?[64]u8 = null,
};

io: Io,
gpa: A,
base: *const std.process.Environ.Map,
opts: Options,
selected_id: [m.model_id_limit]u8 = undefined,
root_cwd: []const u8,
project: ?m.prompt.ProjectInstructions,
prompt: []const u8,
session: Store,
link: tr.Session,
observer: Observer,
move_probe: if (builtin.is_test) ?*const fn (*anyopaque, MoveStage, MoveToken, ?exec.Boundary) anyerror!void else void = if (builtin.is_test) null else {},
queue: Mail = .{},
capture: Files.TurnCapture = .{},
activity: exec.TurnDiff.Activity,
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
command_count: usize = 0, // guarded by queue.mutex through the last reap
spend: m.Spend = .{},
run_id: [32]u8,
launch_path: []const u8,
ledger_path: [:0]const u8,
wall_start_ms: i64,
started_ms: i64,
note_file: ?[]const u8 = null,
limit_hit: ?m.LimitKind = null,
/// A command was allowed to start since the frontend last cleared this.
commanded: bool = false,
/// A soft time limit stopped this turn's retries.
retry_expired: bool = false,
limit_state: std.EnumArray(m.LimitKind, Accounting.LimitState) = .initFill(.{}),
target: ?Target = null,
steering: [steering_bound]Mail.Input = undefined,
cancel_idle: bool = false,
held: bool = false,
park_through: u64 = 0,
exiting: std.atomic.Value(bool) = .init(false),
steered: usize = 0,
retry_buf: [provider.segment.Failure.description_limit + 40]u8 = undefined,
provider_error: ?[]const u8 = null,
unsent: Shell.Unsent,
budget: m.Budget,
route_key: [64]u8 = undefined,
effective_prompt_hash: [64]u8 = undefined,
profile_hash: ?[64]u8 = null,
turn_seq: u64 = 0,
active_turn: ?ActiveTurn = null,
pending_feedback: std.ArrayList(PendingBind) = .empty,
feedback_writer: FeedbackMod.Writer = .{},

pub fn routeIdentity(opts: Options) m.user_feedback.RouteIdentity {
    const raw_base = if (opts.base_url.len != 0) opts.base_url else opts.link.url;
    const parts = opts.link.api.routeParts();
    return .{
        .version = m.user_feedback.schema_version,
        .normalized_base_url = tr.baseUrl(raw_base),
        .api = parts.api,
        .profile = parts.profile,
        .wire_model = opts.wireModel(),
    };
}

// A model switch changes the adaptation, not the run's AGENTS.md snapshot.
fn loadProject(a: A, io: Io, cwd: []const u8, role: Role) !?m.prompt.ProjectInstructions {
    if (role == .advisor) return null;
    var buf: [project_instructions.limit]u8 = undefined;
    var project = (project_instructions.load(io, cwd, &buf) catch null) orelse return null;
    project.text = try a.dupe(u8, project.text);
    return project;
}

const Instructions = struct {
    route_key: [64]u8,
    prompt: []const u8,
    prompt_hash: m.BlobHash,
    profile_hash: ?[64]u8,
    warning: ?[]const u8,

    fn finish(ins: *const Instructions, gpa: A, io: Io, opts: Options) void {
        if (!opts.rsiEnabled()) return;
        if (ins.warning) |warning| std.log.warn("{s}", .{warning});
        ensureRouteBestEffort(gpa, io, opts, &ins.route_key);
    }
};

fn resolveOverlay(gpa: A, tmp: A, io: Io, opts: Options, route: []const u8) !profiles.ResolvedProfile {
    if (!opts.rsiEnabled()) return .{};
    if (opts.prompt_overlay) |ov| {
        try m.prompt_overlay.checkCompatibility(ov, opts.identity.role);
        return .{ .overlay = ov };
    }
    const path = opts.data_root orelse return .{};
    const root = Store.feedback.openDataRoot(io, path, false) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.Canceled => return err,
        else => return .{ .warning = try tmp.print("Cannot read active model profile ({t}); using base prompt", .{err}) },
    };
    defer root.close(io);
    return profiles.resolveActive(gpa, tmp, io, root, route, opts.project_key, opts.identity.role);
}

/// Only the rendered bytes escape into the runtime. The warning lives in tmp
/// until publication; neither the binding nor its rules are consulted on send.
fn resolveInstructions(gpa: A, tmp: A, io: Io, opts: Options, cwd: []const u8, project: ?m.prompt.ProjectInstructions) !Instructions {
    const route_key = try m.user_feedback.routeKey(tmp, routeIdentity(opts));
    const active = try resolveOverlay(gpa, tmp, io, opts, &route_key);
    const overlay = if (active.warning == null) active.overlay else null;
    const profile_hash: ?[64]u8 = if (overlay) |ov|
        if (active.binding) |b| b.profile_hash.?[0..64].* else try m.prompt_overlay.profileHash(tmp, ov)
    else
        null;
    const prompt = try m.prompt.build(gpa, cwd, host_os, "bash", opts.skills, .{
        .mode = if (opts.interactive) .interactive else if (opts.live_steering) .steerable else .unattended,
        .project = project,
        .role = opts.identity.role,
        .can_task = opts.canTask(),
        .auto_limit = opts.background.auto_limit,
        .extra = opts.advisor_text,
        .replace = opts.replace_advisor,
        .overlay_rules = if (overlay) |ov| ov.rules else &.{},
    });
    return .{
        .route_key = route_key,
        .prompt = prompt,
        .prompt_hash = m.BlobHash.of(prompt),
        .profile_hash = profile_hash,
        .warning = active.warning,
    };
}

fn ensureRouteBestEffort(gpa: A, io: Io, opts: Options, route_key: *const [64]u8) void {
    const root_path = opts.data_root orelse return;
    var root_dir = Store.feedback.openDataRoot(io, root_path, true) catch |err| {
        std.log.warn("route.json open: {t}", .{err});
        return;
    };
    defer root_dir.close(io);
    const id = routeIdentity(opts);
    const secrets = opts.link.secrets();
    if (secrets.reflected(id.normalized_base_url) or secrets.reflected(id.wire_model)) return;
    Store.feedback.ensureRoute(gpa, io, root_dir, id.descriptor(route_key)) catch |err| {
        std.log.warn("route.json: {t}", .{err});
    };
}

pub fn currentRouteKey(r: *const Runtime) []const u8 {
    return &r.route_key;
}

pub fn currentPromptHash(r: *const Runtime) *const [64]u8 {
    return &r.effective_prompt_hash;
}

pub fn currentProfileHash(r: *const Runtime) ?[]const u8 {
    return if (r.profile_hash) |*h| h else null;
}

pub fn freezeProvenance(r: *const Runtime) FrozenProvenance {
    return .{
        .route_key = r.route_key,
        .effective_prompt_hash = r.effective_prompt_hash,
        .run_purpose = r.opts.run_purpose,
        .profile_hash = r.profile_hash,
    };
}

pub fn emitTurnEnd(r: *Runtime, stop_reason: m.StopReason) void {
    if (!r.opts.rsiEnabled()) return;
    const at = if (r.active_turn) |*v| v else return;
    const head = at.last_published_head orelse return;
    at.last_published_head = null;
    if (!r.session.usable or r.session.hasTurnEnd(head)) return;
    r.session.appendTurnEnd(.{
        .head = head,
        .origin = at.origin,
        .stop_reason = stop_reason,
    }) catch |err| std.log.warn("turn end: {t}", .{err});
}

pub fn init(a: A, io: Io, dir: Io.Dir, base: *const std.process.Environ.Map, cwd: []const u8, opts: Options, resuming: bool, observer: Observer) !Runtime {
    if (!opts.rsiEnabled() and opts.prompt_overlay != null) return error.RsiDisabled;
    const hash = try exec.snapshot.fingerprint(a, base);
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    exec.TurnDiff.sweep(io);
    const git = exec.gitLaunch(ar.allocator(), io, base, cwd) catch m.GitLaunch{};
    var opened: ?Store = if (resuming)
        try Store.recover(a, io, dir, .{ .git = git, .expected_head = opts.expected_head, .private_env = opts.private_env }, hash, opts.identity)
    else
        null;
    errdefer if (opened) |*s| s.close();
    const start_dir = if (opened) |*s| (try s.tree().get(.root)).kind.session_init.initial_shell.cwd else cwd;
    const root_cwd = try a.dupe(u8, start_dir);
    errdefer a.free(root_cwd);
    const project = try loadProject(a, io, root_cwd, opts.identity.role);
    errdefer if (project) |v| a.free(v.text);
    const ins = try resolveInstructions(a, ar.allocator(), io, opts, root_cwd, project);
    errdefer a.free(ins.prompt);
    if (opts.storing) |at| at.* = !resuming;
    if (!resuming) opened = try Store.create(a, io, dir, git, .{
        .initial_shell = .{ .cwd = root_cwd },
        .base_env_hash = hash,
        .key_names = opts.private_env,
        .model = opts.model,
        .prompt_hash = ins.prompt_hash,
    }, opts.identity.role);
    const session = &opened.?;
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
    if (opts.storing) |at| at.* = false;
    const ledger_path = try run_dir.realPathFileAlloc(io, ".", a);
    errdefer a.free(ledger_path);
    var slots = try bg.Set.restore(a, session.meta.pending_bg);
    slots.limit = opts.background.limit();
    session.auto_limit = opts.background.auto_limit;
    errdefer slots.deinit();
    const link = try tr.Session.init(a, io, conn);
    ins.finish(a, io, opts);
    return .{
        .io = io,
        .gpa = a,
        .session = session.*,
        .slots = slots,
        .activity = .{ .a = a },
        .link = link,
        .opts = opts,
        .root_cwd = root_cwd,
        .project = project,
        .prompt = ins.prompt,
        .base = base,
        .observer = observer,
        .unsent = .{ .mem = .init(a) },
        .queue = .{ .defer_navigation = opts.defer_navigation },
        .budget = view.configured(opts.context_window, opts.context_budget),
        .route_key = ins.route_key,
        .effective_prompt_hash = ins.prompt_hash.hex(),
        .profile_hash = ins.profile_hash,
        .started_ms = Io.Clock.awake.now(io).toMilliseconds(),
        .run_id = run_id,
        .launch_path = cwd,
        .ledger_path = ledger_path,
        .wall_start_ms = Io.Clock.real.now(io).toMilliseconds(),
    };
}

pub fn deinit(r: *Runtime) void {
    r.shutdownFeedback();
    r.shutdownFiles();
    r.shutdownBackground() catch {};
    r.activity.periods.deinit(r.gpa);
    Accounting.publishUsage(r, .exited);
    r.gpa.free(r.ledger_path);
    // On I/O failure leave the published pending evidence for recovery.
    r.slots.deinit();
    r.queue.deinitTasks(r.gpa);
    Controls.dropSteering(r);
    if (r.target) |v| r.gpa.free(v.branch);
    r.queue.clear(r.io, r.gpa);
    r.unsent.mem.deinit();
    r.link.deinit();
    r.gpa.free(r.prompt);
    if (r.project) |v| r.gpa.free(v.text);
    r.gpa.free(r.root_cwd);
    r.session.close();
}

pub fn report(r: *Runtime, e: Report) !void {
    if (r.observer.receive) |f| try f(r.observer.ptr.?, e);
}

pub fn set(r: *Runtime, status: m.ProgramStatus) !void {
    try r.session.setStatus(status);
    try r.report(.{ .status = status });
}

pub const log = Store.writeLog;
pub const inventory = Store.inventory;
pub const stats = Store.stats;
pub const feedback = Store.feedback;
pub const signals = Store.signals;

const Feedback = FeedbackMod.Feedback(Runtime);
pub const flushFeedback = Feedback.flushFeedback;
pub const shutdownFeedback = Feedback.shutdownFeedback;
pub const feedbackTargets = Feedback.feedbackTargets;
pub const drainReceipts = Feedback.drainReceipts;

const Turn = @import("turn.zig").Turn(Runtime);
pub const run = Turn.run;
pub const runWithImages = Turn.runWithImages;
pub const imageRoom = Turn.imageRoom;
pub const Batch = Turn.Batch;

const Shell = @import("shell.zig").Shell(Runtime);
pub const checkShell = Shell.checkShell;
pub const runShell = Shell.runShell;

const Tasks = @import("tasks.zig").Tasks(Runtime);
pub const autoPaused = Tasks.autoPaused;
pub const pauseReason = Tasks.pauseReason;
pub const canAutoWake = Tasks.canAutoWake;
pub const hasTask = Tasks.hasTask;
pub const taskWindow = Tasks.taskWindow;
pub const drainBackground = Tasks.drainBackground;
pub const shutdownBackground = Tasks.shutdownBackground;
pub const recent = Tasks.recent;

const Files = @import("files.zig").Files(Runtime);
pub const todo_file = Files.todo_file;
pub const readTodo = Files.readTodo;
pub const journalFiles = Files.journalFiles;
pub const closeFiles = Files.closeFiles;
pub const drainFiles = Files.drainFiles;
pub const shutdownFiles = Files.shutdownFiles;

const Accounting = @import("accounting.zig").Accounting(Runtime);
pub const beginLimits = Accounting.beginLimits;
pub const costs = Accounting.costs;
pub const observeLimits = Accounting.observeLimits;
pub const HandoffRun = Accounting.HandoffRun;
pub const HandoffPaths = Accounting.HandoffPaths;
pub const turnNote = Accounting.turnNote;
pub const writeHandoff = Accounting.writeHandoff;

const Controls = @import("controls.zig").Controls(Runtime);
pub const Command = Mail.Command;
pub const steering_bound = Mail.steering_bound;
pub const control = Controls.control;
pub const retryCommand = Controls.retryCommand;
pub const steeringView = Controls.steeringView;
pub const post = Controls.post;
pub const clearInputs = Controls.clearInputs;
pub const takeSteering = Controls.takeSteering;
pub const drainCommands = Controls.drainCommands;
pub const pollControls = Controls.pollControls;

/// Owner snapshots borrow immutable slices until the next publication.
pub fn position(r: *const Runtime) struct { head: m.NodeId, branch: []const u8, branches: @FieldType(Store.Meta, "branches"), usage: m.MeterSnapshot, cwd: []const u8 } {
    const meta = &r.session.meta;
    return .{ .head = meta.head, .branch = meta.branch, .branches = meta.branches, .usage = meta.usage, .cwd = meta.cwd };
}

pub fn readiness(r: *const Runtime) struct { usable: bool, settled: bool, unknown: bool, intents: usize, pending: usize, unpublished: bool } {
    const meta = &r.session.meta;
    return .{
        .usable = r.session.usable,
        .settled = !r.session.active and meta.intents.len == 0,
        .unknown = r.session.unknown(),
        .intents = meta.intents.len,
        .pending = meta.pending_bg.len,
        .unpublished = meta.unpublished.len != 0,
    };
}

/// The owner must retain control through validation, any save, and install.
pub fn checkSelection(r: *Runtime) !void {
    const ready = r.readiness();
    if (!ready.usable or !ready.settled or ready.unknown or r.exiting.load(.acquire) or
        r.target != null or r.steered != 0 or r.mail().commands or r.canAutoWake()) return error.Busy;
}

/// Whether the next request would replay a background result. Only Responses can.
pub fn replaysBackground(r: *Runtime, gpa: A) !bool {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    return (try r.session.snapshot(ar.allocator())).background.len != 0;
}

/// The returned ID borrows runtime storage until the next install.
pub fn selection(r: *const Runtime) Selection {
    return .{
        .model = r.opts.model,
        .effort = std.meta.stringToEnum(m.Effort, r.opts.reasoning_effort).?,
        .levels = r.opts.levels,
        .price = r.opts.price,
        .context_window = r.opts.context_window,
        .context_budget = r.opts.context_budget,
        .max_tokens = r.opts.max_tokens,
    };
}

pub const PreparedSelection = struct {
    choice: Selection,
    arena: std.heap.ArenaAllocator,
    instructions: ?Instructions = null,
};

/// Owner only, after checkSelection. Do all fallible work before taking the
/// view lock. Follow a successful prepare with installPrepared and finishSelection.
pub fn prepareSelection(r: *const Runtime, choice: Selection) !PreparedSelection {
    var prepared: PreparedSelection = .{ .choice = choice, .arena = .init(r.gpa) };
    var same = choice;
    same.model = r.opts.model;
    same.effort = r.selection().effort;
    if (std.mem.eql(u8, r.opts.model, choice.model) and std.meta.eql(same, r.selection())) return prepared;
    if (choice.model.len == 0 or choice.model.len > r.selected_id.len) return error.InvalidModel;
    if (r.opts.provider_name) |name| {
        if (choice.model.len <= name.len + 1 or !std.mem.startsWith(u8, choice.model, name) or choice.model[name.len] != '/') return error.InvalidModel;
    }
    errdefer prepared.arena.deinit();
    const tmp = prepared.arena.allocator();
    prepared.choice.model = try tmp.dupe(u8, choice.model);
    var opts = r.opts;
    opts.model = prepared.choice.model;
    prepared.instructions = try resolveInstructions(r.gpa, tmp, r.io, opts, r.root_cwd, r.project);
    return prepared;
}

/// Infallible publication. The next request, not selection, decides replay.
pub fn installPrepared(r: *Runtime, prepared: *const PreparedSelection) void {
    const choice = prepared.choice;
    r.opts.reasoning_effort = @tagName(choice.effort);
    const ins = prepared.instructions orelse return;
    const id = r.selected_id[0..choice.model.len];
    @memcpy(id, choice.model);
    r.opts.model = id;
    r.opts.levels = choice.levels;
    r.opts.price = choice.price;
    r.opts.context_window = choice.context_window;
    r.opts.context_budget = choice.context_budget;
    r.opts.max_tokens = choice.max_tokens;
    r.budget = r.budget.configured(choice.context_window, choice.context_budget);
    r.gpa.free(r.prompt);
    r.prompt = ins.prompt;
    r.effective_prompt_hash = ins.prompt_hash.hex();
    r.profile_hash = ins.profile_hash;
    r.route_key = ins.route_key;
}

/// Release scratch storage and perform best-effort I/O outside the view lock.
pub fn finishSelection(r: *const Runtime, prepared: *PreparedSelection) void {
    defer prepared.arena.deinit();
    if (prepared.instructions) |*ins| ins.finish(r.gpa, r.io, r.opts);
}

pub fn install(r: *Runtime, choice: Selection) !void {
    var prepared = try r.prepareSelection(choice);
    r.installPrepared(&prepared);
    r.finishSelection(&prepared);
}

/// The directory handle, unlike the journal view, is stable for the run.
pub fn sessionDir(r: *const Runtime) Io.Dir {
    return r.session.dir;
}

pub fn effects(r: *const Runtime, a: A) !struct { intents: []const m.Intent, missing: []const Store.PendingBg } {
    var missing: std.ArrayList(Store.PendingBg) = .empty;
    for (r.session.meta.pending_bg) |p| if (!r.session.local.contains(p.slot)) try missing.append(a, p);
    return .{ .intents = try r.session.pendingIntents(a), .missing = missing.items };
}

pub fn published(r: *const Runtime) m.EventTree.Walk {
    return r.session.tree().ancestors(r.session.meta.head);
}

const Edit = struct { node: m.NodeId, summary: m.EditSummary };
pub fn replay(r: *const Runtime, a: A) !struct { nodes: []const *const m.EventNode, edits: []const Edit } {
    const nodes = try r.session.tree().lineage(a, r.session.meta.head);
    var edits: std.ArrayList(Edit) = .empty;
    for (nodes) |node| if (node.kind == .context_edit) try edits.append(a, .{ .node = node.id, .summary = try r.session.editSummary(node.id) });
    return .{ .nodes = nodes, .edits = edits.items };
}

pub fn nextBoundary(r: *const Runtime, cursor: *usize) ?[]const m.EventNode {
    const ends = r.session.ends.items;
    while (cursor.* < ends.len) {
        const i = cursor.*;
        cursor.* += 1;
        if (!r.session.boundary(ends[i])) continue;
        const start = if (i == 0) 0 else @backingInt(ends[i - 1]) + 1;
        return r.session.tree().nodes[start .. @backingInt(ends[i]) + 1];
    }
    return null;
}

pub fn committed(r: *const Runtime, a: A) !m.context.WorkingSnapshot {
    var snap = try r.session.snapshot(a);
    snap.budget = snap.budget.configured(r.budget.capacity, r.budget.soft_budget);
    return snap;
}

/// Close foreground admission even if the owner is blocked in an observer.
/// A noninteractive caller has no background tasks to shut down separately.
pub fn stopCommands(r: *Runtime) bool {
    r.queue.mutex.lockUncancelable(r.io);
    defer r.queue.mutex.unlock(r.io);
    r.exiting.store(true, .release);
    r.stop.store(true, .release);
    return r.command_count == 0;
}

/// One mailbox observation; never consumes mail or joins a worker.
pub fn mail(r: *Runtime) struct { tail: u64, cancel_through: u64, commands: bool, work: bool, files: bool, receipts: bool, steering: bool } {
    const q = &r.queue;
    q.mutex.lockUncancelable(r.io);
    defer q.mutex.unlock(r.io);
    return .{
        .tail = q.input_tail,
        .files = q.files != null,
        .receipts = q.receipts.first != null,
        .cancel_through = q.cancel_through,
        .steering = q.commandIndex(.any_input) != null,
        .commands = q.cancel_pending or q.commandIndex(.all) != null,
        .work = q.files != null or q.receipts.first != null or q.completed.count() != 0 or q.cancel_pending or q.commandIndex(.live) != null,
    };
}

pub fn hasNextSteering(r: *Runtime) bool {
    if (r.steered != 0) return true;
    r.queue.mutex.lockUncancelable(r.io);
    defer r.queue.mutex.unlock(r.io);
    return !r.queue.cancel_pending and r.queue.commandIndex(.steering) != null;
}

pub const testWatches = if (builtin.is_test) @import("engine_test.zig").testWatches else @compileError("tests only");

test {
    _ = @import("project_instructions_test.zig");
    _ = @import("engine_test.zig");
    _ = @import("feedback_test.zig");
    _ = @import("handover_test.zig");
    _ = @import("image_test.zig");
    _ = @import("invalid_call_test.zig");
    _ = @import("profile_lifecycle_test.zig");
    _ = bg;
    _ = @import("recovery_test.zig");
    _ = @import("shell_test.zig");
}
