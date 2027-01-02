//! Exclusive journal writer; meta publishes node batches before their optional file annotations.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const m = @import("hanu_model");
const c = m.context;
const archives = @import("archives.zig");
pub const fs = @import("files.zig");
const owner = @import("hanu_ownership");
const metadata = @import("metadata.zig");
const journal_format = @import("journal.zig");
const replay = journal_format.Replay(Session);

pub const Handoff = @import("handoff.zig");
pub const CallFiles = @import("call_files.zig");
pub const inventory = @import("inventory.zig").Inventory(verify);
pub const stats = @import("stats.zig");
pub const model_profile = @import("model_profile.zig");
pub const feedback = @import("feedback.zig");
pub const signals = @import("signals.zig");

const mem = std.mem;
const Session = @This();

pub const Identity = metadata.Identity;
pub const PendingBg = metadata.PendingBg;
pub const Registration = metadata.Registration;
pub const Delta = metadata.Delta;
pub const Settlement = metadata.Settlement;
pub const Fork = metadata.Fork;
pub const Meta = metadata.Meta;
pub const readMeta = metadata.readMeta;
pub const inspectIdentity = metadata.inspectIdentity;
pub const max_record = journal_format.max_record;
pub const Record = journal_format.Record;
pub const TurnFiles = journal_format.TurnFiles;
pub const TurnEnd = journal_format.TurnEnd;
pub const BatchEnd = journal_format.BatchEnd;
pub const Line = journal_format.Line;
pub const verify = replay.verify;
pub const inspectLaunch = replay.inspectLaunch;
pub const writeLog = replay.writeLog;
pub const boundary = replay.boundary;
pub const editSummary = replay.editSummary;
pub const snapshot = replay.snapshot;
pub const batchEnd = replay.batchEnd;
pub const turnFiles = replay.turnFiles;
pub const appendTurnFiles = replay.appendTurnFiles;
pub const hasTurnEnd = replay.hasTurnEnd;
pub const turnEnd = replay.turnEnd;
pub const appendTurnEnd = replay.appendTurnEnd;
pub const createBackgroundArchive = archives.createBackgroundArchive;
pub const adoptArchive = archives.adoptArchive;
pub const openArchiveAt = archives.openArchiveAt;
pub const ForkFailure = archives.ForkFailure;
pub const fork = replay.fork;

pub const Origin = enum { human, background };

pub const Guard = struct {
    origin: Origin,
    reset_auto: bool = false,
    /// The user cancelled this batch. Commit ignores the live draft and accepts
    /// cancelled results without an intent for calls that never started.
    cancelled: bool = false,
    epoch: m.Epoch,
    pre_head: m.NodeId,
    moves: usize = 0,
    pre_hash: m.BlobHash,
    snapshot: c.WorkingSnapshot,
    // Per-batch input to commit, never part of the snapshot or journal usage.
    soft_budget: u64 = 0,
    limits: m.LimitView = .{},
    background: Delta = .{},
};

io: Io,
gpa: A,
dir: Io.Dir,
blobs: Io.Dir,
working: Io.Dir,
environment_changed: bool = false,
journal: Io.File,
resident: std.ArrayList(std.heap.ArenaAllocator.State) = .empty,
meta_mem: std.heap.ArenaAllocator,
pending_rows: []const []const u8 = &.{},
nodes: std.ArrayList(m.EventNode) = .empty,
ends: std.ArrayList(m.NodeId) = .empty,
/// Where each verified `turn_files` record lies in the journal, by head.
/// Payloads stay on disk; `turnFiles` reads one line back.
turn_files: std.AutoHashMapUnmanaged(m.NodeId, Line) = .empty,
/// Verified `turn_end` annotations indexed by published foreground head.
turn_ends: std.AutoHashMapUnmanaged(m.NodeId, TurnEnd) = .empty,
meta: Meta = .{
    .head = .root,
    .branch = "main",
    .branches = &.{.{ .name = "main", .head = .root }},
    .epoch = .initial,
    .context_hash = .{ .digest = @splat(0) },
    .intents = &.{},
},
usable: bool = true,
active: bool = false,
auto_limit: u32 = 0,
local: std.AutoHashMapUnmanaged(u32, m.task.Token) = .empty,
history: @import("background_history.zig") = .{},

/// Called after shutdown joins, while this process still holds the journal lock.
/// Every turn (including intents and tasks) and head change advances the epoch.
pub fn discardUntouched(s: *Session, root: Io.Dir, id: []const u8) !bool {
    if (!s.usable or s.meta.epoch != .initial or !inventory.validId(id)) return false;
    const dir = try root.openDir(s.io, id, .{ .follow_symlinks = false });
    defer dir.close(s.io);
    if ((try dir.stat(s.io)).inode != (try s.dir.stat(s.io)).inode) return false;
    const named = try dir.statFile(s.io, "session.jsonl", .{ .follow_symlinks = false });
    if (named.inode != (try s.journal.stat(s.io)).inode) return false;
    if (dir.statFile(s.io, inventory.name_file, .{ .follow_symlinks = false })) |_| return false else |err| if (err != error.FileNotFound) return err;
    try root.deleteTree(s.io, id);
    return true;
}

pub fn close(s: *Session) void {
    s.local.deinit(s.gpa);
    s.history.deinit(s.gpa);
    s.turn_ends.deinit(s.gpa);
    s.turn_files.deinit(s.gpa);
    s.ends.deinit(s.gpa);
    s.nodes.deinit(s.gpa);
    s.meta_mem.deinit();
    for (s.resident.items) |state| state.promote(s.gpa).deinit();
    s.resident.deinit(s.gpa);
    s.working.close(s.io);
    s.blobs.close(s.io);
    s.journal.close(s.io);
    s.dir.close(s.io);
    s.* = undefined;
}

pub fn tree(s: *const Session) m.EventTree {
    return .{ .nodes = s.nodes.items };
}

pub fn getBlob(s: *const Session, a: A, h: m.BlobHash) ![]const u8 {
    return fs.readBlob(a, s.io, s.blobs, h, max_record);
}

/// Never reads past the size in the descriptor.
pub fn getImage(s: *const Session, a: A, image: m.Image) ![]const u8 {
    return fs.readBlob(a, s.io, s.blobs, try .parse(image.blob), image.bytes);
}

pub fn putBlob(s: *Session, bytes: []const u8) !m.BlobHash {
    if (!s.usable) return error.ReopenRequired;
    if (bytes.len > max_record) return error.BlobTooLarge;
    const h = m.BlobHash.of(bytes);
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    if (s.getBlob(ar.allocator(), h)) |_| return h else |err| if (err != error.FileNotFound) return err;
    try fs.atomic(s.io, s.blobs, &h.hex(), bytes);
    return h;
}

pub fn create(a: A, io: Io, dir: Io.Dir, git: m.GitLaunch, init: m.SessionInit, role: m.Role) !Session {
    var s = try replay.handles(a, io, dir, .create);
    errdefer s.close();
    // Under the journal lock, and the journal last: until then no other process can take the session.
    errdefer {
        s.working.deleteFile(io, "context.jsonl") catch {};
        s.dir.deleteFile(io, "meta.json") catch {};
        for ([_][]const u8{ "working", "blobs" }) |path| s.dir.deleteDir(io, path) catch {};
        s.dir.deleteFile(io, "session.jsonl") catch {};
    }
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    s.meta.setGit(git);
    s.meta.role = role;
    s.meta.env_hash_version = 2;
    s.meta.launch_hash = init.base_env_hash;
    const root: m.EventNode = .{ .id = .root, .parent_id = null, .kind = .{ .session_init = init } };
    _ = try s.publish(ar.allocator(), &.{root}, s.meta);
    return s;
}

pub const Launch = struct { expected_head: ?m.NodeId = null, git: m.GitLaunch = .{}, private_env: []const []const u8 = &.{} };

pub fn recover(a: A, io: Io, dir: Io.Dir, launch: Launch, base_env_hash: m.BlobHash, expected: Identity) !Session {
    var s = try replay.handles(a, io, dir, .recover);
    errdefer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const meta = try readMeta(s.meta_mem.allocator(), io, s.dir);
    if (!std.meta.eql(expected, try meta.identity())) return error.RoleMismatch;
    if (launch.expected_head) |head| if (head != meta.head) return error.SessionChanged;
    // Validate every complete record and the selected reference BEFORE repairing the torn tail.
    const checked = try replay.validate(&s, a, tmp, meta);
    var next = meta;
    next.setGit(launch.git);
    // A different writer may have added a private name between preflight and locking.
    for (meta.private_env) |name| if (!m.reservedEnv(name, launch.private_env)) return error.SessionChanged;
    next.private_env = launch.private_env;
    const previous = meta.launch_hash orelse s.nodes.items[0].kind.session_init.base_env_hash;
    s.environment_changed = !previous.eql(base_env_hash);
    next.launch_hash = base_env_hash;
    next.environment_notice = meta.environment_notice or s.environment_changed;
    next.unpublished = checked.excluded;
    next.record_tip = s.ends.items[s.ends.items.len - 1];
    next.epoch = checked.epoch;
    next.status = .idle;
    next.project(checked.snap);
    var prepared = try metadata.PreparedMeta.init(&s, next);
    defer prepared.arena.deinit();
    if (checked.scan.end != checked.scan.good) try replay.repairTail(&s, checked.scan.good);
    try prepared.install(&s);
    try fs.atomic(io, s.working, "context.jsonl", checked.snap.bytes);
    s.removeDraft(meta.epoch);
    archives.collect(&s, &.{}) catch {};
    return s;
}

pub fn openArchive(s: *const Session, path: []const u8) !Io.File {
    return (try archives.Ref.parse(path)).open(s.io, s.dir);
}

fn writeMeta(s: *Session, meta: Meta) !void {
    var prepared = try metadata.PreparedMeta.init(s, meta);
    defer prepared.arena.deinit();
    try prepared.install(s);
}

pub fn setStatus(s: *Session, state: std.meta.Tag(m.ProgramStatus)) !void {
    if (!s.usable) return error.ReopenRequired;
    if (s.meta.status == state) return;
    var next = s.meta;
    next.status = state;
    try s.writeMeta(next);
}

fn publish(s: *Session, a: A, nodes: []const m.EventNode, proposed: Meta) !m.Budget {
    // Check new blobs at publication. Recovery must allow rewinding past a damaged one.
    for (nodes) |node| switch (node.kind) {
        .model_turn => |turn| for (turn.opaque_blobs) |h| s.gpa.free(try s.getBlob(s.gpa, h)),
        .user_message => |msg| for (msg.images) |image| s.gpa.free(try s.getImage(s.gpa, image)),
        else => {},
    };
    const head = nodes[nodes.len - 1].id;
    const snap = try replay.project(s, a, .{ .nodes = s.nodes.items, .pending = nodes }, head);
    if (!snap.closed) return error.OpenTurn;
    if (!c.fitsPending(snap.bytes.len, proposed.pending_bg.len)) return error.ContextTooLarge;
    var next = proposed;
    next.record_tip = head;
    next.head = head;
    next.clearIntents();
    try s.appendPoint(a, nodes, try s.preparePoint(a, next, snap));
    errdefer s.usable = false;
    try fs.atomic(s.io, s.working, "context.jsonl", snap.bytes);
    return snap.budget;
}

fn appendPoint(s: *Session, a: A, nodes: []const m.EventNode, next: Meta) !void {
    const h = try journal_format.digestOf(s.gpa, nodes);
    const line = try std.json.Stringify.valueAlloc(a, .{ .hash = &h.hex(), .nodes = nodes }, .{});
    if (line.len > max_record) return error.RecordTooLarge;
    var prepared = try metadata.PreparedMeta.init(s, next);
    defer prepared.arena.deinit();
    var record = std.heap.ArenaAllocator.init(s.gpa);
    defer record.deinit();
    const offset = try s.journal.length(s.io);
    const parsed = try Record.parse(record.allocator(), line);
    // Ingestion may mutate resident indices. From here on, reopen on failure.
    errdefer s.usable = false;
    try replay.ingest(s, &record, parsed, line, offset);
    try replay.writeLine(s, line, offset);
    try prepared.install(s);
}

fn updateBranch(s: *const Session, a: A, next: *Meta) !void {
    const branches = try mem.concat(a, metadata.Branch, &.{ s.meta.branches, &.{.{ .name = next.branch, .head = next.head }} });
    next.branches = branches;
    for (branches[0..s.meta.branches.len]) |*br| if (mem.eql(u8, br.name, next.branch)) {
        br.head = next.head;
        next.branches = branches[0..s.meta.branches.len];
        break;
    };
}

/// The journal watermark may advance, move sideways, or stay put after a rejected live turn.
/// In all three cases meta publishes the same closed head, branch and working projection.
fn preparePoint(s: *Session, a: A, meta: Meta, snap: c.WorkingSnapshot) !Meta {
    var next = meta;
    try s.updateBranch(a, &next);
    next.project(snap);
    next.context_hash = m.BlobHash.of(snap.bytes);
    return next;
}

/// Without a published result, retire the IDs in the same write that clears uncertainty.
fn writeWithoutResults(s: *Session, meta: Meta) !void {
    if (meta.intents.len == 0) return s.writeMeta(meta);
    var next = meta;
    next.retired_call_ids = try mem.concat(s.gpa, []const u8, &.{ meta.retired_call_ids, meta.intents });
    defer s.gpa.free(next.retired_call_ids);
    next.clearIntents();
    try s.writeMeta(next);
}

fn point(s: *Session, next: Meta, snap: c.WorkingSnapshot) !void {
    try s.writeWithoutResults(next);
    errdefer s.usable = false;
    try fs.atomic(s.io, s.working, "context.jsonl", snap.bytes);
}

fn draft(buf: []u8, epoch: m.Epoch) []const u8 {
    return std.fmt.bufPrint(buf, "edit-{d}.jsonl", .{@backingInt(epoch)}) catch unreachable;
}

fn removeDraft(s: *Session, e: m.Epoch) void {
    var b: [48]u8 = undefined;
    s.working.deleteFile(s.io, draft(&b, e)) catch {};
}

/// One durable debit per logical request. Transport attempts share this guard.
pub fn begin(s: *Session, arena: A, origin: Origin) !Guard {
    if (!s.usable) return error.ReopenRequired;
    if (s.unknown() or s.meta.intents.len != 0) return error.EffectsUnknown;
    var next = s.meta;
    if (origin == .background) {
        if (s.auto_limit != 0 and next.auto_used >= s.auto_limit) return error.AutoBudgetExhausted;
        next.auto_used +|= 1;
    }
    const snap = try s.snapshot(arena);
    const old = s.meta.epoch;
    next.epoch = try replay.advance(old);
    var b: [48]u8 = undefined;
    const name = draft(&b, next.epoch);
    try s.writeMeta(next);
    errdefer s.usable = false;
    try fs.atomic(s.io, s.working, name, snap.bytes);
    // Atomic editor renames work at either spelling. Give Bash the generation-specific path;
    // a late writer there can never replace the next generation's context.
    s.working.deleteFile(s.io, ".next") catch |err| if (err != error.FileNotFound) return err;
    try s.working.symLink(s.io, name, ".next", .{});
    try s.working.rename(".next", s.working, "context.jsonl", s.io);
    try owner.syncDir(s.working);
    s.removeDraft(old);
    s.active = true;
    return .{
        .origin = origin,
        .epoch = s.meta.epoch,
        .pre_head = s.meta.head,
        .pre_hash = s.meta.context_hash,
        .snapshot = snap,
    };
}

/// A failed owner must not mask durable intents or release a newer turn.
pub fn releaseGuard(s: *Session, g: Guard) void {
    if (s.active and s.meta.epoch == g.epoch) s.active = false;
}

fn check(s: *const Session, g: Guard) !void {
    if (!s.usable) return error.ReopenRequired;
    if (s.unknown()) return error.EffectsUnknown;
    if (!s.active or s.meta.epoch != g.epoch or s.meta.head != g.pre_head or !s.meta.context_hash.eql(g.pre_hash)) return error.StaleTurn;
}

pub fn draftPath(s: *Session, a: A, g: Guard) ![]const u8 {
    try s.check(g);
    var b: [48]u8 = undefined;
    return s.working.realPathFileAlloc(s.io, draft(&b, g.epoch), a);
}

pub fn checkIntent(s: *const Session, g: Guard, id: []const u8) !void {
    try s.check(g);
    if (id.len == 0 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidCall;
    for (s.meta.retired_call_ids) |v| if (mem.eql(u8, v, id)) return error.CallAlreadyExecuted;
    var walk = s.tree().ancestors(s.meta.head);
    while (try walk.next()) |node| switch (node.kind) {
        .tool_exec => |t| if (mem.eql(u8, t.call_id, id)) return error.CallAlreadyExecuted,
        .bash_handover => |h| if (mem.eql(u8, h.call_id, id)) return error.CallAlreadyExecuted,
        else => {},
    };
    for (s.meta.intents) |v| if (mem.eql(u8, v, id)) return error.EffectsUnknown;
}

/// Publish one closed, projection-neutral record without replacing the editable draft.
/// The caller must install the reserved token before any further session operation.
pub fn handover(s: *Session, g: *Guard, tool: m.ToolExec, timeout_s: u32, slot: u32) !void {
    try s.check(g.*);
    const meta = s.meta;
    const task_id = tool.task_id orelse return error.InvalidTask;
    const id = try m.task.Id.parse(task_id);
    if (meta.role != .advisor or id.epoch != @backingInt(g.epoch) or id.call != meta.intents.len + g.moves or metadata.findSlot(meta.pending_bg, slot) != null) return error.InvalidTask;
    if (meta.intents.len == 0 or !mem.eql(u8, tool.call_id, meta.intents[meta.intents.len - 1])) return error.MissingIntent;
    if (!c.fitsPending(g.snapshot.bytes.len, meta.pending_bg.len + 1)) return error.ContextTooLarge;
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const head: m.NodeId = @fromBackingInt(@intCast(s.nodes.items.len));
    const h: m.BashHandover = .{
        .call_id = tool.call_id,
        .task_id = task_id,
        .branch = meta.branch,
        .slot = slot,
        .command_hash = m.BlobHash.of(tool.command),
        .timeout_s = timeout_s,
        .total_bytes = tool.total_bytes,
        .receipt = tool.head_tail_output,
        .outcome = .handed_to_background,
    };
    try h.validate();
    if (!h.matches(tool)) return error.InvalidTask;
    const node: m.EventNode = .{ .id = head, .parent_id = g.pre_head, .ts_ms = Io.Clock.real.now(s.io).toMilliseconds(), .kind = .{ .bash_handover = h } };
    var next = meta;
    next.record_tip = head;
    next.head = head;
    try s.updateBranch(a, &next);
    next.intents = meta.intents[0 .. meta.intents.len - 1];
    next.intent_details = meta.intent_details[0 .. meta.intent_details.len - 1];
    const hash = h.command_hash.hex();
    const registration: PendingBg = .{
        .id = task_id,
        .slot = slot,
        .origin_epoch = id.epoch,
        .origin_head = head,
        .branch = h.branch,
        .timeout_s = timeout_s,
        .command_sha256 = &hash,
        .cancel_requested = false,
    };
    const pending = try mem.concat(a, PendingBg, &.{ meta.pending_bg, &.{registration} });
    mem.sortUnstable(PendingBg, pending, {}, metadata.lessSlot);
    next.pending_bg = pending;
    try s.local.ensureTotalCapacity(s.gpa, @intCast(pending.len));
    try s.appendPoint(a, &.{node}, next);
    g.pre_head = head;
    g.moves += 1;
}

// Merge ordinary intents and the Guard's consecutive handovers in call order.
fn expectedIds(s: *const Session, g: Guard, a: A) ![]const []const u8 {
    if (g.moves == 0) return s.meta.intents;
    if (g.moves > s.nodes.items.len) return error.StaleTurn;
    const ids = try a.alloc([]const u8, s.meta.intents.len + g.moves);
    var ordinary: usize = 0;
    var moved: usize = 0;
    const nodes = s.nodes.items[s.nodes.items.len - g.moves ..];
    for (ids, 1..) |*id, ordinal| {
        if (moved < nodes.len) {
            if (nodes[moved].kind != .bash_handover) return error.StaleTurn;
            const h = nodes[moved].kind.bash_handover;
            if ((try m.task.Id.parse(h.task_id)).call == ordinal) {
                id.* = h.call_id;
                moved += 1;
                continue;
            }
        }
        if (ordinary >= s.meta.intents.len) return error.MissingIntent;
        id.* = s.meta.intents[ordinary];
        ordinary += 1;
    }
    return ids;
}

fn matchesReceipt(s: *const Session, g: Guard, ids: []const []const u8, index: usize, tool: m.ToolExec) bool {
    if (index >= ids.len or !mem.eql(u8, ids[index], tool.call_id)) return false;
    for (s.nodes.items[s.nodes.items.len - g.moves ..]) |node| {
        const h = node.kind.bash_handover;
        if (mem.eql(u8, h.call_id, tool.call_id)) return h.matches(tool);
    }
    return tool.task_id == null;
}

const DetailBuffer = [4096]u8;

pub fn markIntent(s: *Session, g: Guard, intent: m.Intent) !void {
    try s.checkIntent(g, intent.call_id);
    var command: DetailBuffer = undefined;
    var cwd: DetailBuffer = undefined;
    var description: DetailBuffer = undefined;
    const detail: m.Intent = .{
        .call_id = intent.call_id,
        .command = m.utf8Bound(&command, intent.command),
        .description = if (intent.description) |d| m.utf8Bound(&description, d) else null,
        .cwd = m.utf8Bound(&cwd, intent.cwd),
    };
    var next = s.meta;
    next.intents = try mem.concat(s.gpa, []const u8, &.{ s.meta.intents, &.{intent.call_id} });
    defer s.gpa.free(next.intents);
    next.intent_details = try mem.concat(s.gpa, m.Intent, &.{ s.meta.intent_details, &.{detail} });
    defer s.gpa.free(next.intent_details);
    try s.writeMeta(next);
}

/// The list belongs to the caller; strings borrow meta until the next publication.
pub fn pendingIntents(s: *const Session, a: A) ![]const m.Intent {
    return m.Intent.join(a, s.meta.intents, s.meta.intent_details);
}

/// Acknowledge uncertainty, not success. Never rematerialize a projection or move a ref.
pub fn acknowledgeEffects(s: *Session, held: []const m.ToolExec) !usize {
    if (!s.usable) return error.ReopenRequired;
    if (s.active or s.local.count() != 0) return error.TurnActive;
    const count = s.meta.intents.len + s.meta.pending_bg.len;
    if (count == 0) return 0;
    var next = s.meta;
    next.epoch = try replay.advance(next.epoch);
    next.pending_bg = &.{};
    try s.writeWithoutResults(next);
    archives.collect(s, held) catch {};
    return count;
}

fn readEdit(s: *Session, a: A, g: Guard) !fs.Read {
    var link: [Io.Dir.max_path_bytes]u8 = undefined;
    var b: [48]u8 = undefined;
    const dest = s.working.readLink(s.io, "context.jsonl", &link) catch |err| switch (err) {
        error.NotLink => return fs.bounded(a, s.io, s.working, "context.jsonl", c.max_bytes),
        else => return err,
    };
    const target = link[0..dest];
    if (!mem.eql(u8, target, draft(&b, g.epoch))) return error.InvalidDraftLink;
    return fs.bounded(a, s.io, s.working, target, c.max_bytes);
}

/// Seal results against the closed baseline that will actually be published.
/// Only here do we know whether an edit was accepted. Always start from raw
/// receipts, including when a too-large edit falls back to the original file.
fn seal(a: A, g: *const Guard, edited: ?c.FileStats, turn: []const m.NodeKind, nodes: []m.EventNode, last_tool: ?usize) !void {
    const base = &g.snapshot;
    var shell = base.shell;
    var view = base.budget;
    const last_edit = if (edited != null) view.usage.turn else base.last_edit_turn;
    for (turn, nodes, 0..) |kind, *node, i| {
        node.kind = kind;
        switch (kind) {
            .model_turn => |v| if (v.status == .completed) {
                view = view.measured(v.usage).configured(v.usage.capacity, g.soft_budget).projected(edited orelse view.file, last_edit);
            },
            .tool_exec => |tool| {
                shell = try c.afterTool(shell, tool);
                const report = i == last_tool and (edited != null or !mem.eql(u8, shell.cwd, base.shell.cwd));
                node.kind.tool_exec.head_tail_output = try m.feedback.formatForModel(a, view, tool, if (report) shell.cwd else null, g.limits);
            },
            else => {},
        }
    }
}

pub const Commit = struct {
    notice_sealed: bool,
    head: m.NodeId,
    reset_auto: bool,
    diagnostic: ?c.Rejection,
    budget: m.Budget,
    edit: ?m.EditSummary,
};

pub fn commit(s: *Session, g: Guard, turn: []const m.NodeKind, ts_ms: i64) !Commit {
    try s.check(g);
    if (turn.len == 0) return error.EmptyBatch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const ids = try s.expectedIds(g, a);
    var executed: usize = 0;
    var last_tool: ?usize = null;
    var human = false;
    var complete = false;
    for (turn, 0..) |k, i| switch (k) {
        .user_message => |msg| human = human or !m.isBlank(msg.text),
        .model_turn => |v| complete = v.status == .completed,
        .context_edit, .session_init, .background_result, .bash_handover => return error.InvalidBatch,
        .tool_exec => |tool| {
            last_tool = i;
            if (g.cancelled and executed == ids.len and tool.cancelled and tool.task_id == null) continue;
            if (!s.matchesReceipt(g, ids, executed, tool)) return error.MissingIntent;
            executed += 1;
        },
    };
    const reset_auto = g.origin == .human and g.reset_auto and human and complete;
    if (executed != ids.len) return error.MissingResult;
    const storage = try a.alloc(m.EventNode, turn.len + 1);
    var edited: ?c.FileStats = null;
    var diagnosis: ?c.Rejection = null;
    // Cancellation closes the staged messages against the Guard, never the live draft.
    const last = turn[turn.len - 1];
    const edit = if (g.cancelled or (last == .model_turn and last.model_turn.status == .interrupted))
        fs.Read{ .bytes = g.snapshot.bytes, .oversize = false }
    else
        s.readEdit(a, g) catch |err| switch (err) {
            error.FileNotFound, error.NotRegular, error.NotLink, error.InvalidDraftLink, error.FileChanged => r: {
                diagnosis = .{ .err = err, .at = .read };
                break :r fs.Read{ .bytes = "", .oversize = false };
            },
            else => return err,
        };
    if (edit.oversize) diagnosis = .{ .err = error.ContextTooLarge, .at = .draft };
    if (diagnosis == null and !m.BlobHash.of(edit.bytes).eql(g.pre_hash)) {
        var pos: c.Position = undefined;
        if (c.validateEdit(a, edit.bytes, g.snapshot.allowed, ids, &pos, g.snapshot.background, g.snapshot.images, null)) |file| {
            edited = file;
            storage[0].kind = .{ .context_edit = .{ .prev_hash = g.pre_hash, .snapshot_blob = try s.putBlob(edit.bytes) } };
        } else |err| {
            if (err == error.OutOfMemory) return err;
            diagnosis = .{ .err = err, .at = pos };
        }
    }
    const summary = if (edited != null) try c.editSummary(s.gpa, g.snapshot.bytes, edit.bytes) else null;
    var cut: enum { none, tail, state } = .none;
    var notice_sealed = last_tool != null and g.limits.announce.count() != 0;
    const budget = while (true) {
        const nodes = if (edited != null) storage else storage[1..];
        try seal(a, &g, edited, turn, storage[1..], last_tool);
        if (notice_sealed) {
            const tool = &storage[1 + last_tool.?].kind.tool_exec;
            tool.head_tail_output = try a.print("{s}\n{s}", .{ tool.head_tail_output, try m.feedback.notice(a, g.limits) });
        }
        if (g.cancelled) if (last_tool) |i| {
            const tool = &storage[1 + i].kind.tool_exec;
            tool.head_tail_output = try a.print("{s}\n[cancelled: context edits and staged background tasks from this batch were not applied]", .{tool.head_tail_output});
        };
        // Each tail still holds what the cancel did to the call and the meter.
        if (cut != .none) for (storage[1..]) |*n| if (n.kind == .tool_exec and n.kind.tool_exec.task_id == null) {
            const tool = n.kind.tool_exec;
            const text = tool.head_tail_output;
            const ending = if (tool.cancelled) "\n" ++ m.ToolExec.stopped else "\n[meter ";
            var start = text.len -| 1024;
            if (cut == .state) if (mem.findLast(u8, text, ending)) |i| {
                start = i + @intFromBool(i != 0);
            };
            while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
            if (start != 0) n.kind.tool_exec.head_tail_output = try a.print("[output cut: the context is full]\n{s}", .{text[start..]});
        };
        if (diagnosis) |why| {
            fs.atomic(s.io, s.working, "context.jsonl.rejected", edit.bytes) catch {};
            try fs.atomic(s.io, s.working, "context.jsonl", g.snapshot.bytes);
            if (last_tool) |i| {
                const tool = &storage[1 + i].kind.tool_exec;
                var buf: [256]u8 = undefined;
                tool.head_tail_output = try a.print("{s}\n[context edit rejected: {s}]", .{ tool.head_tail_output, m.feedback.rejection(&buf, why) });
            }
        }
        var parent = g.pre_head;
        for (nodes, 0..) |*n, i| {
            n.id = @fromBackingInt(@intCast(s.nodes.items.len + i));
            n.parent_id = parent;
            n.ts_ms = ts_ms;
            parent = n.id;
        }
        try s.check(g);
        var next = s.meta;
        next.pending_bg = try metadata.plan(s, a, g.background, nodes);
        if (human) next.environment_notice = false;
        if (reset_auto) next.auto_used = 0;
        break s.publish(a, nodes, next) catch |err| {
            if (err != error.ContextTooLarge or !s.usable) return err;
            if (notice_sealed) {
                notice_sealed = false;
                continue;
            }
            if (edited != null) {
                edited = null;
                diagnosis = .{ .err = err, .at = .projection };
                continue;
            }
            if (g.cancelled and cut != .state) {
                cut = if (cut == .none) .tail else .state;
                continue;
            }
            // A full baseline may fit the result but not its extra rejection annotation.
            if (diagnosis != null) {
                try seal(a, &g, null, turn, nodes, last_tool);
                if (s.publish(a, nodes, next)) |view| break view else |plain| if (plain != error.ContextTooLarge or !s.usable) return plain;
            }
            // All intents matched live results above. No journal mutation; never do this on recovery.
            try s.point(try s.preparePoint(a, s.meta, g.snapshot), g.snapshot);
            s.active = false;
            s.removeDraft(g.epoch);
            return err;
        };
    };
    s.active = false;
    s.removeDraft(g.epoch);
    return .{
        .head = s.meta.head,
        .reset_auto = reset_auto,
        .notice_sealed = notice_sealed,
        .diagnostic = diagnosis,
        .budget = budget,
        .edit = if (edited != null) summary else null,
    };
}

pub const Joined = struct { guard: Guard, results: []const m.ToolExec };

pub fn branchHead(s: *const Session, name: []const u8) ?m.NodeId {
    for (s.meta.branches) |br| if (mem.eql(u8, br.name, name)) return br.head;
    return null;
}

/// Publish a branch reference, not a second copy of its history. No filesystem rewind.
pub fn selectHead(s: *Session, name: []const u8, head: m.NodeId, joined: ?Joined) !m.Budget {
    if (!s.usable) return error.ReopenRequired;
    if (s.unknown()) return error.EffectsUnknown;
    if (s.meta.pending_bg.len != 0 and (head != s.meta.head or !mem.eql(u8, name, s.meta.branch))) return error.BackgroundActive;
    // Only the live owner can settle its own generation, and only after all launched
    // children returned. A crash/reopen has no such evidence: preserve EffectsUnknown.
    if (joined) |j| {
        try s.check(j.guard);
        var scratch = std.heap.ArenaAllocator.init(s.gpa);
        defer scratch.deinit();
        const ids = try s.expectedIds(j.guard, scratch.allocator());
        if (ids.len != j.results.len) return error.MissingResult;
        for (j.results, 0..) |res, i| if (!s.matchesReceipt(j.guard, ids, i, res)) return error.MissingResult;
    } else if (s.meta.intents.len != 0) return error.EffectsUnknown;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !s.boundary(head)) return error.InvalidBranch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const snap = try replay.project(s, a, s.tree(), head);
    if (!snap.closed) return error.OpenTurn;
    const old = s.meta.epoch;
    var next = s.meta;
    next.epoch = try replay.advance(old);
    next.head = head;
    next.branch = name;
    next.status = .idle;
    try s.point(try s.preparePoint(a, next, snap), snap);
    s.active = false;
    s.removeDraft(old);
    return snap.budget;
}

pub fn unknown(s: *const Session) bool {
    if (!s.active and s.meta.intents.len != 0) return true;
    for (s.meta.pending_bg) |p| if (!p.matches(s.local.get(p.slot) orelse return true)) return true;
    return false;
}

/// Only after publication, with all slot memory prepared. Never reconstructed by recover().
pub fn claim(s: *Session, token: m.task.Token) void {
    const p = s.meta.pending_bg[metadata.findSlot(s.meta.pending_bg, token.slot) orelse unreachable];
    std.debug.assert(p.matches(token));
    s.local.putAssumeCapacityNoClobber(token.slot, token);
}

pub fn markCancel(s: *Session, slots: []const u32) !void {
    if (!s.usable) return error.ReopenRequired;
    if (s.unknown()) return error.EffectsUnknown;
    var next = s.meta;
    const pending = try s.gpa.dupe(PendingBg, next.pending_bg);
    defer s.gpa.free(pending);
    try metadata.cancelSlots(pending, slots);
    next.pending_bg = pending;
    try s.writeMeta(next);
}

/// A pure settlement does not open an editable draft or impersonate a model turn.
pub fn commitBackground(s: *Session, results: []const Settlement) !m.Budget {
    if (!s.usable) return error.ReopenRequired;
    if (s.active) return error.TurnActive;
    if (s.unknown() or s.meta.intents.len != 0) return error.EffectsUnknown;
    if (results.len == 0 or results.len > m.task.settlement_batch) return error.InvalidBatch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var parent = s.meta.head;
    const now = Io.Clock.real.now(s.io).toMilliseconds();
    var by_slot = std.AutoHashMap(u32, *const Settlement).init(a);
    try by_slot.ensureTotalCapacity(@intCast(results.len));
    for (results) |*item| {
        const entry = try by_slot.getOrPut(item.token.slot);
        if (entry.found_existing) return error.InvalidBackground;
        entry.value_ptr.* = item;
    }
    var nodes = try std.ArrayList(m.EventNode).initCapacity(a, results.len);
    var pending = try std.ArrayList(PendingBg).initCapacity(a, s.meta.pending_bg.len -| results.len);
    for (s.meta.pending_bg) |p| {
        if (by_slot.get(p.slot)) |settled| {
            const r = settled.result;
            if (!std.meta.eql(s.local.get(p.slot).?, settled.token) or !mem.eql(u8, p.id, r.id) or p.origin_head != r.origin_head) return error.InvalidBackground;
            if (!mem.eql(u8, r.branch_ref, &m.BlobHash.of(s.meta.branch).hex()) or !mem.eql(u8, s.meta.branch, p.branch)) return error.InvalidBackground;
            if (!s.history.validOrigin(s.meta.head, p.origin_head, try m.task.Id.parse(r.id))) return error.InvalidBackground;
            try r.validate();
            const id: m.NodeId = @fromBackingInt(@intCast(s.nodes.items.len + nodes.items.len));
            try nodes.append(a, .{ .id = id, .parent_id = parent, .ts_ms = now, .kind = .{ .background_result = r } });
            parent = id;
        } else try pending.append(a, p);
    }
    if (nodes.items.len != results.len) return error.InvalidBackground;
    var next = s.meta;
    next.pending_bg = pending.items;
    const budget = try s.publish(a, nodes.items, next);
    for (results) |settled| _ = s.local.remove(settled.token.slot);
    if (s.local.count() == 0) s.local.clearAndFree(s.gpa);
    return budget;
}

test {
    _ = Handoff;
    _ = @import("private.zig");
    _ = model_profile;
    _ = @import("model_profile_test.zig");
    _ = feedback;
    _ = signals;
    _ = @import("feedback_test.zig");
    _ = @import("signals_test.zig");
    _ = @import("handoff_test.zig");
    _ = @import("inventory_test.zig");
    _ = @import("store_test.zig");
    _ = @import("stats_test.zig");
}
