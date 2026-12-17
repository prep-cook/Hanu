//! Exclusive journal writer; meta publishes node batches before their optional file annotations.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const m = @import("hanu_model");
const c = m.context;
const archives = @import("archives.zig");
pub const fs = @import("files.zig");

pub const Handoff = @import("handoff.zig");
pub const inventory = @import("inventory.zig");
pub const stats = @import("stats.zig");

const mem = std.mem;
const Session = @This();

pub const max_record = 64 * 1024 * 1024;
const Branch = struct { name: []const u8, head: m.NodeId };
pub const Identity = struct { role: m.Role = .agent, env_hash_version: u8 = 2 };

pub const PendingBg = struct {
    slot: u32,
    id: []const u8,
    origin_epoch: u64,
    origin_head: m.NodeId,
    branch: []const u8,
    timeout_s: u32,
    command_sha256: []const u8,
    cancel_requested: bool,

    fn matches(p: PendingBg, t: m.task.Token) bool {
        return p.slot == t.slot and p.origin_head == t.origin_head and t.id.eql(m.BlobHash.of(p.id)) and t.branch.eql(m.BlobHash.of(p.branch));
    }
};

pub const Registration = struct { slot: u32, id: []const u8, timeout_s: u32, command_hash: m.BlobHash };
pub const Delta = struct { limit: u32 = m.task.capacity, new: []const Registration = &.{}, cancel: []const u32 = &.{} };
pub const Settlement = struct { token: m.task.Token, result: m.BackgroundResult };

pub const Fork = struct { session: []const u8 };

pub const Meta = struct {
    role: ?m.Role = null,
    env_hash_version: u8 = 1,
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",
    fork: ?Fork = null,

    head: m.NodeId,
    branch: []const u8,
    branches: []const Branch,
    epoch: m.Epoch,
    context_hash: m.BlobHash,
    intents: []const []const u8,
    pending_bg: []const PendingBg = &.{},
    // Session policy, not lineage telemetry. Moving the head never replenishes it.
    auto_used: u8 = 0,
    intent_details: []const m.Intent = &.{},
    // A synced journal line can precede its meta publication. Remember its physical
    // extent, not just the active branch tip (which can legitimately move backward).
    record_tip: ?m.NodeId = null,
    unpublished: []const m.NodeId = &.{},
    // Optional on read for pre-telemetry sessions. Rebuild from the selected lineage on recovery.
    status: std.meta.Tag(m.ProgramStatus) = .idle,
    turn_count: u64 = 0,
    usage: m.MeterSnapshot = .{},
    context_edits: u64 = 0,
    cwd: []const u8 = "",

    pub fn published(meta: *const Meta, id: m.NodeId) bool {
        if (meta.record_tip) |tip| if (@backingInt(id) > @backingInt(tip)) return false;
        return std.sort.binarySearch(m.NodeId, meta.unpublished, id, orderId) == null;
    }

    fn setGit(meta: *Meta, git: m.GitLaunch) void {
        meta.git_branch = git.git_branch;
        meta.git_worktree = git.git_worktree;
        meta.git_common_dir = git.git_common_dir;
    }

    fn identity(meta: *const Meta) !Identity {
        return switch (meta.env_hash_version) {
            1 => if (meta.role == null) .{ .env_hash_version = 1 } else error.InvalidMeta,
            2 => .{ .role = meta.role orelse return error.InvalidMeta },
            else => error.InvalidMeta,
        };
    }

    fn clearIntents(meta: *Meta) void {
        meta.intents = &.{};
        meta.intent_details = &.{};
    }

    fn project(meta: *Meta, snap: c.WorkingSnapshot) void {
        meta.cwd = snap.shell.cwd;
        meta.usage = snap.budget.usage;
        meta.turn_count = meta.usage.turn;
        meta.context_edits = snap.budget.context_edits;
    }
};

/// The journal and JSON export share this header. Patch bytes never enter either.
pub const TurnFiles = struct {
    head: m.NodeId,
    state: @FieldType(m.TurnFiles, "state"),
    reason: ?[]const u8,
    truncated: bool,
    files: []const File,

    pub const File = struct {
        path: []const u8,
        status: @FieldType(m.TurnFiles.File, "status"),
        added: ?u64,
        deleted: ?u64,
        reason: ?[]const u8,

        fn less(_: void, left: File, right: File) bool {
            return mem.lessThan(u8, left.path, right.path);
        }
    };

    const max_files = 200;
    const max_bytes = 64 * 1024;

    fn validate(f: TurnFiles) !void {
        if (f.files.len > max_files) return error.RecordTooLarge;
        if (f.state != .ok and (f.files.len != 0 or f.truncated)) return error.InvalidTurnFiles;
        switch (f.state) {
            .ok => if (f.reason != null) return error.InvalidTurnFiles,
            .unavailable => if ((f.reason orelse return error.InvalidTurnFiles).len == 0) return error.InvalidTurnFiles,
            .not_git => if (!mem.eql(u8, f.reason orelse "", "not a Git work tree")) return error.InvalidTurnFiles,
        }
        for (f.files, 0..) |file, i| {
            if (i != 0 and !File.less({}, f.files[i - 1], file)) return error.InvalidTurnFiles;
            if (mem.findScalar(u8, file.path, 0) != null) return error.InvalidTurnFiles;
            var parts = mem.splitScalar(u8, file.path, '/');
            while (parts.next()) |part| if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return error.InvalidTurnFiles;
        }
    }

    fn hash(f: TurnFiles, a: A) !m.BlobHash {
        const canon = try std.json.Stringify.valueAlloc(a, .{ .turn_files = f }, .{});
        defer a.free(canon);
        return m.BlobHash.of(canon);
    }

    fn encode(a: A, value: m.TurnFiles) ![]const u8 {
        const files = try a.alloc(File, value.files.len);
        for (files, value.files) |*out, in| out.* = .{
            .path = in.path,
            .status = in.status,
            .added = in.added,
            .deleted = in.deleted,
            .reason = in.reason,
        };
        mem.sort(File, files, {}, File.less);
        var f: TurnFiles = .{ .head = value.head, .state = value.state, .reason = value.reason, .truncated = value.truncated, .files = &.{} };
        // Count JSON escaping and the envelope, including the fixed-width hash.
        var buf: [256]u8 = undefined;
        var size = Io.Writer.Discarding.init(&buf);
        try std.json.Stringify.value(Record{ .hash = &zero_hash.hex(), .nodes = &.{}, .turn_files = f }, .{}, &size.writer);
        for (files, 0..) |file, i| {
            if (i == max_files) break;
            if (i != 0) try size.writer.writeByte(',');
            try std.json.Stringify.value(file, .{}, &size.writer);
            if (size.fullCount() > max_bytes) break;
            f.files = files[0 .. i + 1];
        }
        if (f.files.len < files.len) f.truncated = true;
        const h = try f.hash(a);
        return std.json.Stringify.valueAlloc(a, Record{ .hash = &h.hex(), .nodes = &.{}, .turn_files = f }, .{});
    }
};

pub const Record = struct {
    hash: []const u8,
    nodes: []const m.EventNode,
    turn_files: ?TurnFiles = null,

    pub fn parse(a: A, line: []const u8) !Record {
        return std.json.parseFromSliceLeaky(Record, a, line, .{ .allocate = .alloc_always });
    }

    pub fn verify(r: Record, a: A, bytes: usize, index: anytype) !void {
        const digest = if (r.turn_files) |f| blk: {
            if (r.nodes.len != 0) return error.InvalidTurnFiles;
            if (bytes > TurnFiles.max_bytes) return error.RecordTooLarge;
            try f.validate();
            break :blk try f.hash(a);
        } else blk: {
            if (r.nodes.len == 0) return error.EmptyBatch;
            const canon = try std.json.Stringify.valueAlloc(a, r.nodes, .{});
            defer a.free(canon);
            break :blk m.BlobHash.of(canon);
        };
        if (!mem.eql(u8, r.hash, &digest.hex())) return error.RecordHashMismatch;
        if (r.turn_files) |f| {
            const end = try BatchEnd.published(index, f.head) orelse return error.InvalidTurnHead;
            if (f.head == .root or !end.foreground) return error.InvalidTurnHead;
            if (end.annotated) return error.DuplicateTurnFiles;
        }
    }
};

/// Enough of a verified batch to check annotations without retaining its nodes.
pub const BatchEnd = struct {
    parent: ?m.NodeId,
    foreground: bool,
    annotated: bool = false,

    pub fn init(nodes: []const m.EventNode) BatchEnd {
        return .{
            .parent = nodes[0].parent_id,
            .foreground = switch (nodes[nodes.len - 1].kind) {
                .model_turn, .tool_exec => true,
                else => false,
            },
        };
    }

    fn published(index: anytype, id: m.NodeId) !?BatchEnd {
        const end = index.batchEnd(id) orelse return null;
        // Inventory can still verify the journal when it cannot read meta.json.
        const meta: ?Meta = index.meta;
        const md = meta orelse return end;
        if (!md.published(id)) return null;
        if (md.unpublished.len == 0) return end;
        // Each batch starts at a previous boundary, even on inactive branches.
        var child = id;
        var parent = end.parent;
        while (parent) |p| {
            if (@backingInt(p) >= @backingInt(child) or !md.published(p)) return error.InvalidMeta;
            child = p;
            parent = (index.batchEnd(p) orelse return error.InvalidMeta).parent;
        }
        return end;
    }
};

pub const Origin = enum { human, background };

pub const Guard = struct {
    origin: Origin,
    reset_auto: bool = false,
    epoch: m.Epoch,
    pre_head: m.NodeId,
    pre_hash: m.BlobHash,
    snapshot: c.WorkingSnapshot,
    // Per-batch input to commit, never part of the snapshot or journal usage.
    soft_budget: u64 = 0,
    limits: m.LimitView = .{},
    background: Delta = .{},
};

const zero_hash = m.BlobHash{ .digest = @splat(0) };

io: Io,
gpa: A,
dir: Io.Dir,
blobs: Io.Dir,
working: Io.Dir,
journal: Io.File,
resident: std.ArrayList(std.heap.ArenaAllocator.State) = .empty,
meta_mem: std.heap.ArenaAllocator,
pending_rows: []const []const u8 = &.{},
nodes: std.ArrayList(m.EventNode) = .empty,
ends: std.ArrayList(m.NodeId) = .empty,
/// Where each verified `turn_files` record lies in the journal, by head.
/// Payloads stay on disk; `turnFiles` reads one line back.
turn_files: std.AutoHashMapUnmanaged(m.NodeId, Line) = .empty,
meta: Meta = .{
    .head = .root,
    .branch = "main",
    .branches = &.{.{ .name = "main", .head = .root }},
    .epoch = .initial,
    .context_hash = zero_hash,
    .intents = &.{},
},
usable: bool = true,
active: bool = false,
local: std.AutoHashMapUnmanaged(u32, m.task.Token) = .empty,
history: @import("background_history.zig") = .{},

fn handles(a: A, io: Io, parent: Io.Dir, mode: enum { create, recover, inspect }) !Session {
    const dir = try parent.openDir(io, ".", .{ .iterate = true });
    errdefer dir.close(io);
    const journal = if (mode == .create) try dir.createFile(io, "session.jsonl", .{
        .exclusive = true,
        .read = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = fs.private,
    }) else try dir.openFile(io, "session.jsonl", .{
        .mode = if (mode == .inspect) .read_only else .read_write,
        .lock = if (mode == .inspect) .none else .exclusive,
        .lock_nonblocking = true,
        .follow_symlinks = false,
    });
    errdefer journal.close(io);
    const opt: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true, .follow_symlinks = false }, .permissions = .fromMode(0o700) };
    const blobs = if (mode == .create) try dir.createDirPathOpen(io, "blobs", opt) else try dir.openDir(io, "blobs", opt.open_options);
    errdefer blobs.close(io);
    const working = if (mode == .create) try dir.createDirPathOpen(io, "working", opt) else try dir.openDir(io, "working", opt.open_options);
    errdefer working.close(io);
    if (mode == .create) try fs.syncDir(dir);
    return .{
        .io = io,
        .gpa = a,
        .dir = dir,
        .journal = journal,
        .blobs = blobs,
        .working = working,
        .meta_mem = .init(a),
    };
}

pub fn close(s: *Session) void {
    s.local.deinit(s.gpa);
    s.history.deinit(s.gpa);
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

pub fn create(a: A, io: Io, dir: Io.Dir, git: m.GitLaunch, init: m.SessionInit, role: m.Role) !Session {
    var s = try handles(a, io, dir, .create);
    errdefer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    s.meta.setGit(git);
    s.meta.role = role;
    s.meta.env_hash_version = 2;
    _ = try s.publish(ar.allocator(), &.{.{
        .id = .root,
        .parent_id = null,
        .kind = .{ .session_init = init },
    }}, s.meta);
    return s;
}

// Validate one native object at a time without retaining a second metadata tree.
const PendingWire = struct {
    bytes: usize = 0,

    pub fn jsonParse(a: A, source: anytype, options: std.json.ParseOptions) !PendingWire {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const start = source.cursor;
        var count: usize = 0;
        var last = start;
        while (try source.peekNextTokenType() != .array_end) {
            if (count == m.task.capacity) return error.UnexpectedToken;
            const item = try std.json.innerParse(std.json.Value, scratch.allocator(), source, options);
            if (source.cursor - last + @as(usize, @intFromBool(count == 0)) > 512) return error.UnexpectedToken;
            m.task.strict(PendingBg, item) catch return error.UnexpectedToken;
            _ = scratch.reset(.retain_capacity);
            count += 1;
            last = source.cursor;
        }
        _ = try source.next();
        return .{ .bytes = last - start };
    }
};

// The default enum/int decoders also accept ordinals and quoted numbers.
// Require native tokens for identity, pending tasks and automatic admission.
pub fn readMeta(a: A, io: Io, dir: Io.Dir) !Meta {
    const file = try fs.bounded(a, io, dir, "meta.json", c.max_bytes + m.task.capacity * 512);
    if (file.oversize) return error.InvalidMeta;
    const Wire = struct {
        role: std.json.Value = .null,
        auto_used: std.json.Value = .{ .number_string = "0" },
        pending_bg: PendingWire = .{},
        env_hash_version: std.json.Value = .{ .number_string = "1" },
    };
    const wire = std.json.parseFromSliceLeaky(Wire, a, file.bytes, .{ .ignore_unknown_fields = true, .parse_numbers = false }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidMeta;
    if (wire.role != .null and (wire.role != .string or std.meta.stringToEnum(m.Role, wire.role.string) == null)) return error.InvalidMeta;
    const version = wire.env_hash_version;
    if (version != .number_string or !(mem.eql(u8, version.number_string, "1") or mem.eql(u8, version.number_string, "2"))) return error.InvalidMeta;
    if (file.bytes.len - wire.pending_bg.bytes > c.max_bytes) return error.InvalidMeta;
    m.task.strict(u8, wire.auto_used) catch return error.InvalidMeta;
    const meta = std.json.parseFromSliceLeaky(Meta, a, file.bytes, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidMeta;
    try checkMetaSize(meta);
    if (meta.auto_used > m.task.auto_limit) return error.InvalidMeta;
    _ = try meta.identity();
    // Both log and recovery binary-search this exclusion set.
    var prev: m.NodeId = .root;
    for (meta.unpublished) |id| {
        if (@backingInt(id) <= @backingInt(prev) or meta.record_tip == null or @backingInt(id) > @backingInt(meta.record_tip.?)) return error.InvalidMeta;
        prev = id;
    }
    return meta;
}

/// Read-only preflight for selecting prompt and fingerprint. Rechecked under the journal lock.
pub fn inspectIdentity(a: A, io: Io, dir: Io.Dir) !Identity {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    return (try readMeta(ar.allocator(), io, dir)).identity();
}

pub fn recover(a: A, io: Io, dir: Io.Dir, git: m.GitLaunch, base_env_hash: m.BlobHash, expected: Identity) !Session {
    var s = try handles(a, io, dir, .recover);
    errdefer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const meta = try readMeta(s.meta_mem.allocator(), io, s.dir);
    if (!std.meta.eql(expected, try meta.identity())) return error.RoleMismatch;
    // Validate every complete record and the selected reference BEFORE repairing the torn tail.
    const checked = try s.validate(a, tmp, meta, base_env_hash);
    var next = meta;
    next.setGit(git);
    next.unpublished = checked.excluded;
    next.record_tip = s.ends.items[s.ends.items.len - 1];
    next.epoch = checked.epoch;
    next.status = .idle;
    next.project(checked.snap);
    var prepared = try PreparedMeta.init(&s, next);
    defer prepared.arena.deinit();
    if (checked.scan.end != checked.scan.good) try s.repairTail(checked.scan.good);
    try prepared.install(&s);
    try fs.atomic(io, s.working, "context.jsonl", checked.snap.bytes);
    s.removeDraft(meta.epoch);
    archives.collect(&s) catch {};
    return s;
}

/// Check the immutable first record before reserving a fork, without locking the writer.
pub fn checkEnvironment(a: A, io: Io, dir: Io.Dir, hash: m.BlobHash) !void {
    var s = try handles(a, io, dir, .inspect);
    defer s.close();
    _ = try s.scanJournal(a, .root, null);
    try s.checkRoot(hash);
}

fn checkRoot(s: *const Session, hash: ?m.BlobHash) !void {
    if (s.nodes.items.len == 0) return error.MissingSessionInit;
    if (hash) |h| if (!s.nodes.items[0].kind.session_init.base_env_hash.eql(h)) return error.BaseEnvironmentMismatch;
}

/// Recovery's checks of a stored session, without repairing anything. A null base hash
/// skips the one check that depends on the caller's environment.
fn validate(s: *Session, a: A, tmp: A, meta: Meta, base_env_hash: ?m.BlobHash) !struct {
    scan: Scan,
    excluded: []const m.NodeId,
    snap: c.WorkingSnapshot,
    epoch: m.Epoch,
} {
    s.meta = meta;
    const scan = try s.scanJournal(a, null, null);
    try s.checkRoot(base_env_hash);
    if (meta.record_tip) |tip| if (!s.recordEnd(tip)) return error.InvalidMeta;
    var excluded: std.ArrayList(m.NodeId) = .empty;
    for (meta.unpublished) |id| {
        if (!s.recordEnd(id)) return error.InvalidMeta;
        try excluded.append(tmp, id);
    }
    // Preserve complete but never-published records as evidence, never as picker
    // destinations. Older journals have no watermark: retain their existing catalog.
    if (meta.record_tip) |tip| for (s.ends.items) |id| {
        if (@backingInt(id) > @backingInt(tip)) try excluded.append(tmp, id);
    };
    var seen = std.StringHashMap(void).init(tmp);
    var selected = false;
    for (meta.branches) |br| {
        if (br.name.len == 0 or (try seen.getOrPut(br.name)).found_existing) return error.InvalidBranch;
        try s.checkPublished(br.head);
        if (mem.eql(u8, br.name, meta.branch)) {
            if (meta.head != br.head) return error.InvalidHead;
            selected = true;
        }
    }
    if (!selected) return error.InvalidHead;
    if (@backingInt(meta.epoch) == 0) return error.InvalidMeta;
    const epoch = try advance(meta.epoch);
    _ = try s.pendingIntents(tmp);
    try s.validatePending(tmp);
    const snap = try s.snapshot(tmp);
    if (!c.fitsPending(snap.bytes.len, meta.pending_bg.len)) return error.InvalidMeta;
    if (!snap.closed or !m.BlobHash.of(snap.bytes).eql(meta.context_hash)) return error.InvalidHead;
    return .{ .scan = scan, .excluded = excluded.items, .snap = snap, .epoch = epoch };
}

/// Succeeds exactly when recovery would accept the session, identity and environment
/// aside. Read-only and lock-free, like writeLog.
pub fn verify(a: A, io: Io, dir: Io.Dir) !void {
    var s = try handles(a, io, dir, .inspect);
    defer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    _ = try s.validate(a, ar.allocator(), try readMeta(s.meta_mem.allocator(), io, s.dir), null);
}

/// Retain the validated relative path for the launcher's single diagnostic.
pub const ForkFailure = struct {
    path: [Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
};

/// Copy one publication without taking the journal lock. The launcher owns the
/// new directory until the frontend starts, including cleanup on failure.
pub fn fork(a: A, io: Io, src: Io.Dir, sid: []const u8, dst: Io.Dir, failure: *ForkFailure) !void {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    var meta = try readMeta(ar.allocator(), io, src);
    if (meta.intents.len != 0 or meta.pending_bg.len != 0) return error.UnsettledEffects;

    var dest = try handles(a, io, dst, .create);
    defer dest.close();
    const original = meta;
    meta.fork = .{ .session = sid };
    meta.setGit(.{});
    var prepared = try PreparedMeta.init(&dest, meta);
    defer prepared.arena.deinit();
    try dest.copyPrefix(src, original, failure, prepared.bytes.len);
    try prepared.install(&dest);
    try verify(a, io, dst);
}

// Release the source tree before verify loads the destination tree.
fn copyPrefix(dest: *Session, src: Io.Dir, meta: Meta, failure: *ForkFailure, meta_bytes: u64) !void {
    var source = try handles(dest.gpa, dest.io, src, .inspect);
    defer source.close();
    source.meta = meta;
    // Meta follows journal sync. Its record_tip, not the selected head or EOF,
    // fixes the stable prefix across all branches, including unpublished holes.
    _ = try source.scanJournal(dest.gpa, meta.record_tip, dest.journal);
    if (meta.record_tip) |tip| if (!source.recordEnd(tip)) return error.InvalidMeta;
    try dest.journal.sync(dest.io);
    const Archive = struct { path: []const u8, size: u64 };
    var files: std.ArrayList(Archive) = .empty;
    defer files.deinit(dest.gpa);
    var start: usize = 0;
    for (source.ends.items) |end| {
        const batch = source.nodes.items[start .. @backingInt(end) + 1];
        start += batch.len;
        for (batch) |node| switch (node.kind) {
            .model_turn => |turn| for (turn.opaque_blobs) |h| try source.linkBlob(dest, h),
            .context_edit => |edit| try source.linkBlob(dest, edit.snapshot_blob),
            .tool_exec => |tool| if (tool.spill_path) |path| if (meta.published(end)) try files.append(dest.gpa, .{ .path = path, .size = tool.total_bytes }),
            .background_result => |bg| if (bg.archive) |path| if (meta.published(end)) try files.append(dest.gpa, .{ .path = path, .size = bg.saved_bytes }),
            else => {},
        };
    }
    // context_hash identifies a projection, not necessarily a stored blob.
    // Never read working/context.jsonl: it may already be a live draft.
    source.linkBlob(dest, meta.context_hash) catch |err| {
        if (err != error.FileNotFound) return err;
        const snap = try source.snapshot(source.meta_mem.allocator());
        if (!(try dest.putBlob(snap.bytes)).eql(meta.context_hash)) return error.InvalidHead;
    };
    try fs.syncDir(dest.blobs);
    // Journal, metadata and actual blob copies are charged before any clone.
    try archives.reserve(dest.dir, meta_bytes, files.items.len + 3);
    for (files.items, 0..) |file, i| try source.copyArchive(dest, file.path, file.size, failure, files.items.len - i, meta_bytes);
}

fn linkBlob(s: *const Session, dst: *Session, h: m.BlobHash) !void {
    const name = h.hex();
    // Blobs are immutable. verify() checks linked node references on disk.
    s.blobs.hardLink(&name, dst.blobs, &name, s.io, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        error.FileNotFound => return err,
        else => {
            const bytes = try s.getBlob(s.gpa, h);
            defer s.gpa.free(bytes);
            try fs.atomic(s.io, dst.blobs, &name, bytes);
        },
    };
    if (s.meta.context_hash.eql(h)) s.gpa.free(try dst.getBlob(s.gpa, h));
}

fn copyArchive(s: *const Session, dst: *Session, path: []const u8, size: u64, failure: *ForkFailure, remaining: usize, meta_bytes: u64) !void {
    const io = s.io;
    const input = try s.openArchive(path);
    defer input.close(io);
    const bg = archives.isBackground(path);
    const leaf = Io.Dir.path.basename(path);
    const sub = if (bg) "artifacts/bg" else "artifacts";
    const before = try input.stat(io);
    failure.len = (try std.fmt.bufPrint(&failure.path, "{s}/{s}", .{ sub, leaf })).len;
    if (before.size != size) return error.ArchiveSizeMismatch;
    const options: Io.Dir.CreateDirPathOpenOptions = .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true, .follow_symlinks = false } };
    const root = try dst.dir.createDirPathOpen(io, "artifacts", options);
    defer root.close(io);
    const dir = if (bg) try root.createDirPathOpen(io, "bg", options) else root;
    defer if (bg) dir.close(io);
    try archives.copy(io, dir, leaf, input, size, remaining, meta_bytes);
    errdefer dir.deleteFile(io, leaf) catch {};
    const current = try s.openArchive(path);
    defer current.close(io);
    const after = try current.stat(io);
    if (before.inode != after.inode or before.mtime.nanoseconds != after.mtime.nanoseconds or after.size != size) return error.ArchiveSizeMismatch;
    if (bg) try fs.syncDir(root);
    try fs.syncDir(dst.dir);
    failure.len = 0;
}

const Scan = struct { end: u64, good: u64 };

fn scanJournal(s: *Session, a: A, until: ?m.NodeId, copy: ?Io.File) !Scan {
    var offset: u64 = 0;
    var good: u64 = 0;
    var buf: [16384]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    // A complete line can still be rolled back until the writer finishes syncing.
    // Hold the directory lock only to pin EOF, not while copying history.
    const end = if (copy != null) blk: {
        const lock = try s.lockAnnotations(.shared);
        defer lock.unlock(s.io);
        break :blk try s.journal.length(s.io);
    } else std.math.maxInt(u64);
    var trailing = false;
    while (offset < end) {
        const n = try s.journal.readPositional(s.io, &.{buf[0..@min(end - offset, buf.len)]}, offset);
        if (n == 0) break;
        offset += n;
        var rest = buf[0..n];
        while (rest.len > 0) {
            const lf = mem.findScalar(u8, rest, '\n');
            const len = lf orelse rest.len;
            if (len > max_record - line.items.len) return error.RecordTooLarge;
            try line.appendSlice(a, rest[0..len]);
            if (lf == null) break;
            var record = std.heap.ArenaAllocator.init(s.gpa);
            defer record.deinit();
            const r = Record.parse(record.allocator(), line.items) catch |err| {
                // Beyond the pinned tip only recognizable annotations belong to the fork.
                if (trailing and err != error.OutOfMemory) return .{ .end = offset, .good = good };
                return err;
            };
            if (trailing and r.nodes.len != 0) return .{ .end = offset, .good = good };
            try s.ingest(&record, r, line.items, good);
            if (copy) |file| {
                try file.writePositionalAll(s.io, line.items, good);
                try file.writePositionalAll(s.io, "\n", good + line.items.len);
            }
            good += line.items.len + 1;
            if (until) |head| if (s.ends.items[s.ends.items.len - 1] == head) {
                if (copy == null) return .{ .end = offset, .good = good };
                trailing = true;
            };
            line.clearRetainingCapacity();
            rest = rest[len + 1 ..];
        }
    }
    return .{ .end = offset, .good = good };
}

/// Read exactly the lineage of the atomically published head without locking out a writer,
/// repairing a tail, or touching the editable projection.
pub fn writeLog(a: A, io: Io, dir: Io.Dir, w: *Io.Writer) !void {
    var s = try handles(a, io, dir, .inspect);
    defer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const meta = try readMeta(tmp, io, s.dir);
    s.meta = meta;
    _ = try s.scanJournal(a, meta.head, null);
    try s.checkPublished(meta.head);
    for (try s.tree().lineage(tmp, meta.head)) |node| {
        try std.json.Stringify.value(node.*, .{}, w);
        try w.writeByte('\n');
    }
}

fn advance(e: m.Epoch) !m.Epoch {
    return @fromBackingInt(@intCast(try std.math.add(u64, @backingInt(e), 1)));
}

pub fn boundary(s: *const Session, id: m.NodeId) bool {
    return s.recordEnd(id) and s.meta.published(id);
}

fn checkPublished(s: *const Session, head: m.NodeId) !void {
    _ = try BatchEnd.published(s, head) orelse return error.InvalidMeta;
}

fn batchEnd(s: *const Session, id: m.NodeId) ?BatchEnd {
    const i = std.sort.binarySearch(m.NodeId, s.ends.items, id, orderId) orelse return null;
    const start = if (i == 0) 0 else @backingInt(s.ends.items[i - 1]) + 1;
    var end = BatchEnd.init(s.nodes.items[start .. @backingInt(id) + 1]);
    end.annotated = s.turn_files.contains(id);
    return end;
}

fn orderId(a: m.NodeId, b: m.NodeId) std.math.Order {
    return std.math.order(@backingInt(a), @backingInt(b));
}

fn recordEnd(s: *const Session, id: m.NodeId) bool {
    return std.sort.binarySearch(m.NodeId, s.ends.items, id, orderId) != null;
}

pub fn tree(s: *const Session) m.EventTree {
    return .{ .nodes = s.nodes.items };
}

/// Create only a derived, exclusive leaf. Workers borrow the session directory until joined.
pub fn createBackgroundArchive(io: Io, dir: Io.Dir, id: []const u8) !Io.File {
    var buf: [128]u8 = undefined;
    const leaf = Io.Dir.path.basename(try m.task.archivePath(&buf, id));
    const opt: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true, .follow_symlinks = false }, .permissions = .fromMode(0o700) };
    const artifacts = try dir.createDirPathOpen(io, "artifacts", opt);
    defer artifacts.close(io);
    const bg = try artifacts.createDirPathOpen(io, "bg", opt);
    defer bg.close(io);
    if ((try bg.stat(io)).permissions.toMode() & 0o5777 != 0o700) return error.InvalidArtifact;
    const f = try bg.createFile(io, leaf, .{ .exclusive = true, .permissions = fs.private });
    errdefer f.close(io);
    const stat = try f.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o7777 != 0o600) return error.InvalidArtifact;
    try fs.syncDir(bg);
    try fs.syncDir(artifacts);
    return f;
}

/// An archive ref from a journal is data, not an arbitrary path to open. Resolve
/// just an epoch/hash leaf under this session's no-follow artifacts descriptor.
pub fn openArchive(s: *const Session, path: []const u8) !Io.File {
    return openArchiveAt(s.io, s.dir, path);
}

pub fn openArchiveAt(io: Io, dir: Io.Dir, path: []const u8) !Io.File {
    const leaf = Io.Dir.path.basename(path);
    const stem = mem.cutSuffix(u8, leaf, ".log") orelse return error.InvalidArtifact;
    const pair = mem.cutScalar(u8, stem, '-') orelse return error.InvalidArtifact;
    _ = std.fmt.parseUnsigned(u64, pair[0], 10) catch return error.InvalidArtifact;
    _ = m.BlobHash.parse(pair[1]) catch return error.InvalidArtifact;
    const artifacts = try dir.openDir(io, "artifacts", .{ .follow_symlinks = false });
    defer artifacts.close(io);
    if (archives.isBackground(path)) {
        if (!mem.eql(u8, path["artifacts/bg/".len..], leaf) or !m.task.validHex(pair[1], 64) or pair[0].len == 0 or pair[0][0] == '0') return error.InvalidArtifact;
        for (pair[0]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidArtifact;
        const bg = try artifacts.openDir(io, "bg", .{ .follow_symlinks = false });
        defer bg.close(io);
        const f = try fs.regular(io, bg, leaf);
        errdefer f.close(io);
        if ((try f.stat(io)).nlink != 1) return error.InvalidArtifact;
        return f;
    }
    return fs.regular(io, artifacts, leaf);
}

pub fn getBlob(s: *const Session, a: A, h: m.BlobHash) ![]const u8 {
    return fs.readBlob(a, s.io, s.blobs, h, max_record);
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

fn project(s: *const Session, a: A, candidate: m.EventTree, head: m.NodeId) !c.WorkingSnapshot {
    var walk = candidate.ancestors(head);
    while (try walk.next()) |node| if (node.kind == .context_edit) {
        const h = node.kind.context_edit.snapshot_blob;
        const bytes = try fs.readBlob(s.gpa, s.io, s.blobs, h, c.max_bytes);
        defer s.gpa.free(bytes);
        // Each immutable edit was checked by readChange on ingest. A candidate
        // has also passed validateEdit against the guard, and is rechecked at ingest.
        return c.materializeJournal(a, candidate, head, .{ .hash = h, .bytes = bytes });
    };
    return c.materialize(a, candidate, head, &.{});
}

pub fn snapshot(s: *const Session, a: A) !c.WorkingSnapshot {
    return s.project(a, s.tree(), s.meta.head);
}

const Edit = struct { before: []const u8, after: []const u8 };

fn readChange(s: *const Session, a: A, node: *const m.EventNode) !Edit {
    if (node.kind != .context_edit) return error.InvalidEditBase;
    const edit = node.kind.context_edit;
    const prior = try s.project(a, s.tree(), node.parent_id.?);
    if (!prior.closed or !m.BlobHash.of(prior.bytes).eql(edit.prev_hash)) return error.InvalidEditBase;
    const after = try fs.readBlob(a, s.io, s.blobs, edit.snapshot_blob, c.max_bytes);
    _ = try c.validateEdit(a, after, prior.allowed, &.{}, null, prior.background, null);
    return .{ .before = prior.bytes, .after = after };
}

/// The working file may already be a draft for another generation or branch.
pub fn editSummary(s: *const Session, id: m.NodeId) !m.EditSummary {
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const change = try s.readChange(ar.allocator(), try s.tree().get(id));
    return c.editSummary(s.gpa, change.before, change.after);
}

fn checkNodes(s: *Session, batch: []const m.EventNode) !void {
    if (batch.len == 0) return error.EmptyBatch;
    const pure = batch[0].kind == .background_result;
    if (pure and (batch.len > m.task.capacity or s.meta.role != .advisor)) return error.InvalidBatch;
    const base = s.nodes.items.len - batch.len;
    // Only closed records enter ends. Thus a result's parent is already
    // closed, without re-serializing the entire lineage for every result.
    var pending: []const m.Call = &.{};
    for (batch, 0..) |n, i| {
        if ((n.kind == .background_result) != pure) return error.InvalidBatch;
        if (@backingInt(n.id) != base + i) return error.InvalidNode;
        _ = try s.tree().get(n.id);
        if (i > 0 and n.parent_id != batch[i - 1].id) return error.InvalidParent;
        if (i == 0 and n.parent_id != null and !s.recordEnd(n.parent_id.?)) return error.InvalidParent;
        if (n.kind == .session_init and batch.len != 1) return error.InvalidBatch;
        if (n.kind == .context_edit and i != 0) return error.InvalidBatch;
        if (pending.len != 0 and n.kind != .tool_exec) return error.UnclosedCalls;
        var ar = std.heap.ArenaAllocator.init(s.gpa);
        defer ar.deinit();
        switch (n.kind) {
            .model_turn => |turn| {
                if (turn.status == .completed) pending = turn.tool_calls;
            },
            .tool_exec => |tool| {
                if (pending.len == 0 or !mem.eql(u8, pending[0].call_id, tool.call_id)) return error.UnmatchedOutput;
                pending = pending[1..];
            },
            .context_edit => _ = try s.readChange(ar.allocator(), &n),
            .background_result => |result| {
                try result.validate();
                const parent = batch[0].parent_id orelse return error.InvalidBatch;
                const id = try m.task.Id.parse(result.id);
                if (id.epoch > @backingInt(s.meta.epoch) or !s.history.validOrigin(parent, result.origin_head, id)) return error.InvalidBackground;
                if (i != 0 and !mem.eql(u8, batch[0].kind.background_result.branch_ref, result.branch_ref)) return error.InvalidBackground;
                const entry = try s.history.settled.getOrPut(s.gpa, result.id);
                if (entry.found_existing) return error.InvalidBackground;
                entry.value_ptr.* = batch[batch.len - 1].id;
            },
            .user_message => if (i + 1 == batch.len) return error.OpenTurn,
            .session_init => {},
        }
    }
    if (pending.len != 0) return error.UnclosedCalls;
}

/// A verified line: where it lies and the digest of all its bytes.
pub const Line = struct { at: u64, len: u32, digest: m.BlobHash };

/// The verified record annotating `head`, read back from its journal line
/// without a pass over the rest. Null when the turn has none.
pub fn turnFiles(s: *const Session, a: A, head: m.NodeId) !?TurnFiles {
    const line = s.turn_files.get(head) orelse return null;
    const bytes = try a.alloc(u8, line.len);
    if (try s.journal.readPositionalAll(s.io, bytes, line.at) != bytes.len) return error.JournalChanged;
    // Only the exact line ingestion verified: any other bytes may hold another record.
    if (!m.BlobHash.of(bytes).eql(line.digest)) return error.JournalChanged;
    return (try Record.parse(a, bytes)).turn_files.?;
}

fn ingest(s: *Session, record: *std.heap.ArenaAllocator, r: Record, line: []const u8, at: u64) !void {
    try r.verify(s.gpa, line.len, s);
    if (r.turn_files) |f| return s.turn_files.put(s.gpa, f.head, .{ .at = at, .len = @intCast(line.len), .digest = .of(line) });
    // Only node batches lend strings to the session tree.
    try s.resident.append(s.gpa, record.state);
    record.state = .init;
    try s.nodes.appendSlice(s.gpa, r.nodes);
    try s.checkNodes(r.nodes);
    try s.history.add(s.gpa, r.nodes);
    try s.ends.append(s.gpa, r.nodes[r.nodes.len - 1].id);
}

// Borrow the session directory descriptor. The journal itself stays exclusively
// locked by its writer for the whole session, including during a live fork.
fn lockAnnotations(s: *const Session, mode: Io.File.Lock) !Io.File {
    const file: Io.File = .{ .handle = s.dir.handle, .flags = .{ .nonblocking = false } };
    try file.lock(s.io, mode);
    return file;
}

/// A failed annotation never rolls back the already published turn.
pub fn appendTurnFiles(s: *Session, value: m.TurnFiles) !void {
    if (!s.usable) return error.ReopenRequired;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const line = try TurnFiles.encode(ar.allocator(), value);
    const lock = try s.lockAnnotations(.exclusive);
    defer lock.unlock(s.io);
    const offset = try s.journal.length(s.io);
    try s.ingest(&ar, try Record.parse(ar.allocator(), line), line, offset);
    s.writeLine(line, offset) catch |err| {
        s.repairTail(offset) catch {
            s.usable = false;
            // A failed truncate can leave the entire line, including its newline.
            if ((s.journal.length(s.io) catch return err) == offset + line.len + 1) return err;
        };
        _ = s.turn_files.remove(value.head);
        return err;
    };
}

fn repairTail(s: *Session, offset: u64) !void {
    try s.journal.setLength(s.io, offset);
    try s.journal.sync(s.io);
}

fn writeLine(s: *Session, line: []const u8, offset: u64) !void {
    try s.journal.writePositionalAll(s.io, line, offset);
    try s.journal.writePositionalAll(s.io, "\n", offset + line.len);
    try s.journal.sync(s.io);
}

fn checkMetaSize(meta: Meta) !void {
    if (meta.pending_bg.len > m.task.capacity) return error.InvalidMeta;
    var base = meta;
    base.pending_bg = &.{};
    var count: Io.Writer.Discarding = .init(&.{});
    try std.json.Stringify.value(base, .{}, &count.writer);
    if (count.fullCount() > c.max_bytes) return error.InvalidMeta;
    for (meta.pending_bg) |p| {
        var entry: Io.Writer.Discarding = .init(&.{});
        try std.json.Stringify.value(p, .{}, &entry.writer);
        if (entry.fullCount() >= 512) return error.InvalidMeta;
    }
}

fn sanitizeMeta(a: A, meta: *Meta) !void {
    meta.git_branch = try m.sanitizeUtf8(a, meta.git_branch);
    meta.git_worktree = try m.sanitizeUtf8(a, meta.git_worktree);
    meta.git_common_dir = try m.sanitizeUtf8(a, meta.git_common_dir);
    if (meta.fork) |*fork_meta| fork_meta.session = try m.sanitizeUtf8(a, fork_meta.session);
    meta.branch = try m.sanitizeUtf8(a, meta.branch);
    meta.cwd = try m.sanitizeUtf8(a, meta.cwd);
    if (for (meta.branches) |br| {
        if (!std.unicode.utf8ValidateSlice(br.name)) break true;
    } else false) {
        const branches = try a.alloc(Branch, meta.branches.len);
        for (branches, meta.branches) |*out, in| out.* = .{
            .name = try m.sanitizeUtf8(a, in.name),
            .head = in.head,
        };
        meta.branches = branches;
    }
    if (for (meta.intents) |id| {
        if (!std.unicode.utf8ValidateSlice(id)) break true;
    } else false) {
        const intents = try a.alloc([]const u8, meta.intents.len);
        for (intents, meta.intents) |*out, in| out.* = try m.sanitizeUtf8(a, in);
        meta.intents = intents;
    }
    if (for (meta.intent_details) |d| {
        if (!std.unicode.utf8ValidateSlice(d.call_id) or
            !std.unicode.utf8ValidateSlice(d.command) or
            !std.unicode.utf8ValidateSlice(d.cwd) or
            (d.description != null and !std.unicode.utf8ValidateSlice(d.description.?))) break true;
    } else false) {
        const details = try a.alloc(m.Intent, meta.intent_details.len);
        for (details, meta.intent_details) |*out, in| out.* = .{
            .call_id = try m.sanitizeUtf8(a, in.call_id),
            .command = try m.sanitizeUtf8(a, in.command),
            .description = if (in.description) |desc| try m.sanitizeUtf8(a, desc) else null,
            .cwd = try m.sanitizeUtf8(a, in.cwd),
        };
        meta.intent_details = details;
    }
}

// Finish allocations before journal append, including the next resident metadata.
const PreparedMeta = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    owned: Meta,
    pending_rows: []const []const u8 = &.{},

    fn init(s: *const Session, meta: Meta) !PreparedMeta {
        const pending = meta.pending_bg;
        if (pending.len > m.task.capacity) return error.InvalidMeta;
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var base = meta;
        base.pending_bg = &.{};
        try sanitizeMeta(a, &base);
        try checkMetaSize(base);
        const bytes = try std.json.Stringify.valueAlloc(a, base, .{});
        var owned = try std.json.parseFromSliceLeaky(Meta, a, bytes, .{});
        if (pending.len == 0) return .{ .arena = arena, .bytes = bytes, .owned = owned };

        // Only the host encoder produces this empty array. The opening quote
        // cannot match inside a string, where it would be escaped.
        const key = ",\"pending_bg\":[";
        const at = (mem.find(u8, bytes, key) orelse unreachable) + key.len;
        var out = Io.Writer.fixed(try a.alloc(u8, bytes.len + 512 * pending.len));
        try out.writeAll(bytes[0..at]);
        const rows = try a.alloc([]const u8, pending.len);
        const copy = try a.dupe(PendingBg, pending);
        // Merge sorted slots. Only unchanged, already bounded rows can be
        // copied verbatim. No slice may outlive the arena replaced by install.
        var prev: usize = 0;
        for (copy, rows, 0..) |*entry, *row, i| {
            if (i != 0) try out.writeByte(',');
            const start = out.end;
            while (prev < s.pending_rows.len and s.meta.pending_bg[prev].slot < entry.slot) prev += 1;
            if (prev < s.pending_rows.len and std.meta.eql(s.meta.pending_bg[prev], entry.*)) {
                try out.writeAll(s.pending_rows[prev]);
            } else {
                if (!std.unicode.utf8ValidateSlice(entry.id) or !std.unicode.utf8ValidateSlice(entry.branch) or !std.unicode.utf8ValidateSlice(entry.command_sha256)) return error.InvalidMeta;
                std.json.Stringify.value(entry.*, .{}, &out) catch return error.InvalidMeta;
                if (out.end - start >= 512) return error.InvalidMeta;
            }
            row.* = out.buffered()[start..];
            entry.id = try a.dupe(u8, entry.id);
            entry.branch = try a.dupe(u8, entry.branch);
            entry.command_sha256 = try a.dupe(u8, entry.command_sha256);
        }
        try out.writeAll(bytes[at..]);
        owned.pending_bg = copy;
        return .{ .arena = arena, .bytes = out.buffered(), .owned = owned, .pending_rows = rows };
    }

    fn install(prepared: *PreparedMeta, s: *Session) !void {
        errdefer s.usable = false;
        try fs.atomic(s.io, s.dir, "meta.json", prepared.bytes);
        s.meta_mem.deinit();
        s.meta_mem = prepared.arena;
        prepared.arena.state = .init;
        s.meta = prepared.owned;
        s.pending_rows = prepared.pending_rows;
    }
};

fn writeMeta(s: *Session, meta: Meta) !void {
    var prepared = try PreparedMeta.init(s, meta);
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
    // Check new private refs at publication. Recovery must allow rewinding past a damaged blob.
    for (nodes) |node| if (node.kind == .model_turn) {
        for (node.kind.model_turn.opaque_blobs) |h| s.gpa.free(try s.getBlob(s.gpa, h));
    };
    const head = nodes[nodes.len - 1].id;
    const snap = try s.project(a, .{ .nodes = s.nodes.items, .pending = nodes }, head);
    if (!snap.closed) return error.OpenTurn;
    if (!c.fitsPending(snap.bytes.len, proposed.pending_bg.len)) return error.ContextTooLarge;
    const h = blk: {
        const canon = try std.json.Stringify.valueAlloc(s.gpa, nodes, .{});
        defer s.gpa.free(canon);
        break :blk m.BlobHash.of(canon);
    };
    const line = try std.json.Stringify.valueAlloc(a, .{ .hash = &h.hex(), .nodes = nodes }, .{});
    if (line.len > max_record) return error.RecordTooLarge;
    var next = proposed;
    next.record_tip = head;
    next.head = head;
    var prepared = try PreparedMeta.init(s, try s.preparePoint(a, next, snap));
    defer prepared.arena.deinit();
    // Validate and reserve before any journal write. On uncertain I/O, stop instead of retrying effects.
    errdefer s.usable = false;
    var record = std.heap.ArenaAllocator.init(s.gpa);
    defer record.deinit();
    const offset = try s.journal.length(s.io);
    try s.ingest(&record, try Record.parse(record.allocator(), line), line, offset);
    try s.writeLine(line, offset);
    try prepared.install(s);
    try fs.atomic(s.io, s.working, "context.jsonl", snap.bytes);
    return snap.budget;
}

/// The journal watermark may advance, move sideways, or stay put after a rejected live turn.
/// In all three cases meta publishes the same closed head, branch and working projection.
fn preparePoint(s: *Session, a: A, meta: Meta, snap: c.WorkingSnapshot) !Meta {
    var next = meta;
    const branches = try mem.concat(a, Branch, &.{ s.meta.branches, &.{.{ .name = next.branch, .head = next.head }} });
    next.branches = branches;
    for (branches[0..s.meta.branches.len]) |*br| if (mem.eql(u8, br.name, next.branch)) {
        br.head = next.head;
        next.branches = branches[0..s.meta.branches.len];
        break;
    };
    next.project(snap);
    next.context_hash = m.BlobHash.of(snap.bytes);
    next.clearIntents();
    return next;
}

fn point(s: *Session, next: Meta, snap: c.WorkingSnapshot) !void {
    try s.writeMeta(next);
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
        if (next.auto_used >= m.task.auto_limit) return error.AutoBudgetExhausted;
        next.auto_used += 1;
    }
    const snap = try s.snapshot(arena);
    const old = s.meta.epoch;
    next.epoch = try advance(old);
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
    try fs.syncDir(s.working);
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
    var walk = s.tree().ancestors(s.meta.head);
    while (try walk.next()) |node| if (node.kind == .tool_exec and mem.eql(u8, node.kind.tool_exec.call_id, id)) return error.CallAlreadyExecuted;
    for (s.meta.intents) |v| if (mem.eql(u8, v, id)) return error.EffectsUnknown;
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
pub fn acknowledgeEffects(s: *Session) !usize {
    if (!s.usable) return error.ReopenRequired;
    if (s.active) return error.TurnActive;
    if (s.local.count() != 0) return error.TurnActive;
    const count = s.meta.intents.len + s.meta.pending_bg.len;
    if (count == 0) return 0;
    var next = s.meta;
    next.epoch = try advance(next.epoch);
    next.clearIntents();
    next.pending_bg = &.{};
    try s.writeMeta(next);
    archives.collect(s) catch {};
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
    var executed: usize = 0;
    var last_tool: ?usize = null;
    var human = false;
    var complete = false;
    for (turn, 0..) |k, i| switch (k) {
        .user_message => |msg| human = human or !m.isBlank(msg.text),
        .model_turn => |v| complete = v.status == .completed,
        .context_edit, .session_init, .background_result => return error.InvalidBatch,
        .tool_exec => |tool| {
            if (executed >= s.meta.intents.len or !mem.eql(u8, s.meta.intents[executed], tool.call_id)) return error.MissingIntent;
            executed += 1;
            last_tool = i;
        },
    };
    const reset_auto = g.origin == .human and g.reset_auto and human and complete;
    if (executed != s.meta.intents.len) return error.MissingResult;
    const storage = try a.alloc(m.EventNode, turn.len + 1);
    var edited: ?c.FileStats = null;
    var diagnosis: ?c.Rejection = null;
    const edit = s.readEdit(a, g) catch |err| switch (err) {
        error.FileNotFound, error.NotRegular, error.NotLink, error.InvalidDraftLink, error.FileChanged => r: {
            diagnosis = .{ .err = err, .at = .read };
            break :r fs.Read{ .bytes = "", .oversize = false };
        },
        else => return err,
    };
    if (edit.oversize) diagnosis = .{ .err = error.ContextTooLarge, .at = .draft };
    if (diagnosis == null and !m.BlobHash.of(edit.bytes).eql(g.pre_hash)) {
        var pos: c.Position = undefined;
        if (c.validateEdit(a, edit.bytes, g.snapshot.allowed, s.meta.intents, &pos, g.snapshot.background, null)) |file| {
            edited = file;
            storage[0].kind = .{ .context_edit = .{ .prev_hash = g.pre_hash, .snapshot_blob = try s.putBlob(edit.bytes) } };
        } else |err| {
            if (err == error.OutOfMemory) return err;
            diagnosis = .{ .err = err, .at = pos };
        }
    }
    const summary = if (edited != null) try c.editSummary(s.gpa, g.snapshot.bytes, edit.bytes) else null;
    var notice_sealed = last_tool != null and g.limits.announce.count() != 0;
    const budget = while (true) {
        const nodes = if (edited != null) storage else storage[1..];
        try seal(a, &g, edited, turn, storage[1..], last_tool);
        if (notice_sealed) {
            const tool = &storage[1 + last_tool.?].kind.tool_exec;
            tool.head_tail_output = try a.print("{s}\n{s}", .{ tool.head_tail_output, try m.feedback.notice(a, g.limits) });
        }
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
            n.* = .{
                .id = @fromBackingInt(@intCast(s.nodes.items.len + i)),
                .parent_id = parent,
                .kind = n.kind,
                .ts_ms = ts_ms,
            };
            parent = n.id;
        }
        try s.check(g);
        var next = s.meta;
        next.pending_bg = try s.plan(a, g.background, nodes);
        if (reset_auto) {
            next.auto_used = 0;
        }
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
        if (s.meta.intents.len != j.results.len) return error.MissingResult;
        for (s.meta.intents, j.results) |id, res| if (!mem.eql(u8, id, res.call_id)) return error.MissingResult;
    } else if (s.meta.intents.len != 0) return error.EffectsUnknown;
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or !s.boundary(head)) return error.InvalidBranch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const snap = try s.project(a, s.tree(), head);
    if (!snap.closed) return error.OpenTurn;
    const old = s.meta.epoch;
    var next = s.meta;
    next.epoch = try advance(old);
    next.head = head;
    next.branch = name;
    next.status = .idle;
    try s.point(try s.preparePoint(a, next, snap), snap);
    s.active = false;
    s.removeDraft(old);
    return snap.budget;
}

fn successful(nodes: []const m.EventNode, call: u16) bool {
    var i: usize = 0;
    for (nodes) |n| if (n.kind == .tool_exec) {
        i += 1;
        if (i == call) return n.kind.tool_exec.state() == .ok;
    };
    return false;
}

fn validatePending(s: *const Session, a: A) !void {
    const meta = s.meta;
    var ids = std.StringHashMap(void).init(a);
    var slots = std.AutoHashMap(u32, void).init(a);
    for (meta.pending_bg) |p| {
        const id = m.task.Id.parse(p.id) catch return error.InvalidMeta;
        if (meta.role != .advisor or p.slot >= m.task.capacity or p.origin_epoch != id.epoch or p.origin_epoch > @backingInt(meta.epoch)) return error.InvalidMeta;
        if (!m.task.validBranch(p.branch) or !mem.eql(u8, p.branch, meta.branch) or !m.task.validHex(p.command_sha256, 64)) return error.InvalidMeta;
        if (p.timeout_s == 0 or p.timeout_s > 86400 or !meta.published(p.origin_head) or !s.history.validOrigin(meta.head, p.origin_head, id)) return error.InvalidMeta;
        if ((try ids.getOrPut(p.id)).found_existing or (try slots.getOrPut(p.slot)).found_existing) return error.InvalidMeta;
        // A complete settlement past the watermark is still an unresolved effect.
        if (s.history.settled.get(p.id)) |end| if (meta.published(end)) return error.InvalidMeta;
    }
}

pub fn unknown(s: *const Session) bool {
    if (!s.active and s.meta.intents.len != 0) return true;
    for (s.meta.pending_bg) |p| if (!p.matches(s.local.get(p.slot) orelse return true)) return true;
    return false;
}

/// Only after publication, with all slot memory prepared. Never reconstructed by recover().
pub fn claim(s: *Session, token: m.task.Token) void {
    const p = s.meta.pending_bg[findSlot(s.meta.pending_bg, token.slot) orelse unreachable];
    std.debug.assert(p.matches(token));
    s.local.putAssumeCapacityNoClobber(token.slot, token);
}

fn lessSlot(_: void, lhs: PendingBg, rhs: PendingBg) bool {
    return lhs.slot < rhs.slot;
}

fn findSlot(pending: []const PendingBg, slot: u32) ?usize {
    return std.sort.binarySearch(PendingBg, pending, slot, struct {
        fn order(key: u32, p: PendingBg) std.math.Order {
            return std.math.order(key, p.slot);
        }
    }.order);
}

fn cancelSlots(pending: []PendingBg, slots: []const u32) !void {
    for (slots) |slot| {
        const i = findSlot(pending, slot) orelse return error.InvalidTask;
        pending[i].cancel_requested = true;
    }
}

fn plan(s: *Session, a: A, delta: Delta, nodes: []const m.EventNode) ![]const PendingBg {
    if (delta.new.len == 0 and delta.cancel.len == 0) return s.meta.pending_bg;
    const old = s.meta.pending_bg;
    if (nodes[nodes.len - 1].kind != .tool_exec or s.meta.role != .advisor or !m.task.validBranch(s.meta.branch)) return error.InvalidTask;
    if (delta.new.len > m.task.max_batch or delta.new.len > @min(m.task.capacity, delta.limit) -| old.len or delta.cancel.len > m.task.max_batch - delta.new.len) return error.InvalidTask;
    const pending = try a.alloc(PendingBg, old.len + delta.new.len);
    @memcpy(pending[0..old.len], old);
    try cancelSlots(pending[0..old.len], delta.cancel);
    var ids = std.StringHashMap(void).init(a);
    try ids.ensureTotalCapacity(@intCast(pending.len));
    for (old) |p| try ids.putNoClobber(p.id, {});
    for (delta.new, pending[old.len..]) |r, *p| {
        const id = try m.task.Id.parse(r.id);
        if (r.slot >= m.task.capacity or id.epoch != @backingInt(s.meta.epoch) or r.timeout_s < 1 or r.timeout_s > 86400 or !successful(nodes, id.call)) return error.InvalidTask;
        if ((try ids.getOrPut(r.id)).found_existing or s.history.settled.contains(r.id)) return error.InvalidTask;
        p.* = .{
            .slot = r.slot,
            .id = r.id,
            .origin_epoch = id.epoch,
            .origin_head = nodes[nodes.len - 1].id,
            .branch = s.meta.branch,
            .timeout_s = r.timeout_s,
            .command_sha256 = try a.dupe(u8, &r.command_hash.hex()),
            .cancel_requested = false,
        };
    }
    mem.sortUnstable(PendingBg, pending, {}, lessSlot);
    for (pending[1..], pending[0 .. pending.len - 1]) |p, prev| if (p.slot == prev.slot) return error.InvalidTask;
    try s.local.ensureTotalCapacity(s.gpa, @intCast(pending.len));
    return pending;
}

pub fn markCancel(s: *Session, slots: []const u32) !void {
    if (!s.usable) return error.ReopenRequired;
    if (s.unknown()) return error.EffectsUnknown;
    var next = s.meta;
    const pending = try s.gpa.dupe(PendingBg, next.pending_bg);
    defer s.gpa.free(pending);
    try cancelSlots(pending, slots);
    next.pending_bg = pending;
    try s.writeMeta(next);
}

/// A pure settlement does not open an editable draft or impersonate a model turn.
pub fn commitBackground(s: *Session, results: []const Settlement) !m.Budget {
    if (!s.usable) return error.ReopenRequired;
    if (s.active) return error.TurnActive;
    if (s.unknown() or s.meta.intents.len != 0) return error.EffectsUnknown;
    if (results.len == 0 or results.len > m.task.capacity) return error.InvalidBatch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var nodes: std.ArrayList(m.EventNode) = .empty;
    var pending: std.ArrayList(PendingBg) = .empty;
    var parent = s.meta.head;
    const now = Io.Clock.real.now(s.io).toMilliseconds();
    var by_slot = std.AutoHashMap(u32, *const Settlement).init(a);
    try by_slot.ensureTotalCapacity(@intCast(results.len));
    for (results) |*item| {
        const entry = try by_slot.getOrPut(item.token.slot);
        if (entry.found_existing) return error.InvalidBackground;
        entry.value_ptr.* = item;
    }
    try nodes.ensureTotalCapacityPrecise(a, results.len);
    try pending.ensureTotalCapacityPrecise(a, s.meta.pending_bg.len -| results.len);
    for (s.meta.pending_bg) |p| {
        if (by_slot.get(p.slot)) |settled| {
            const r = settled.result;
            if (!std.meta.eql(s.local.get(p.slot).?, settled.token) or !mem.eql(u8, p.id, r.id) or p.origin_head != r.origin_head) return error.InvalidBackground;
            if (!mem.eql(u8, r.branch_ref, &m.BlobHash.of(s.meta.branch).hex()) or !mem.eql(u8, s.meta.branch, p.branch)) return error.InvalidBackground;
            if (!s.history.validOrigin(s.meta.head, p.origin_head, try m.task.Id.parse(r.id))) return error.InvalidBackground;
            try r.validate();
            const id: m.NodeId = @fromBackingInt(@intCast(s.nodes.items.len + nodes.items.len));
            try nodes.append(a, .{
                .id = id,
                .parent_id = parent,
                .ts_ms = now,
                .kind = .{ .background_result = r },
            });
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
    _ = inventory;
    _ = @import("store_test.zig");
    _ = @import("stats_test.zig");
}

test "metadata publication owns 1000 pending rows within a bounded scratch budget" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const rows = try a.alloc(PendingBg, 1000);
    const hash = m.BlobHash.of("test").hex();
    for (rows, 0..) |*row, i| row.* = .{
        .id = try a.print("bg-{d}-1-1", .{i + 1}),
        .slot = @intCast(i),
        .branch = "main",
        .origin_epoch = i + 1,
        .origin_head = @fromBackingInt(i + 1),
        .timeout_s = 60,
        .command_sha256 = &hash,
        .cancel_requested = false,
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.FixedBufferAllocator = .init(try a.alloc(u8, 1500 * 1024));
    var s = try handles(scratch.allocator(), t.io, tmp.dir, .create);
    defer s.close();
    var meta = s.meta;
    meta.pending_bg = rows;
    var prepared = try PreparedMeta.init(&s, meta);
    defer prepared.arena.deinit();
    try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, meta, .{}), prepared.bytes);
    try t.expectEqualDeep(rows, prepared.owned.pending_bg);
}

test "plan rejects slot 65537 and oversized cancellation deltas before allocation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = try handles(t.allocator, t.io, tmp.dir, .create);
    defer s.close();
    s.meta.role = .advisor;
    const pending = try t.allocator.alloc(PendingBg, 65536);
    defer t.allocator.free(pending);
    s.meta.pending_bg = pending;
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .ts_ms = 0, .kind = .{ .tool_exec = .{ .call_id = "ok", .exit_code = 0 } } }};
    const one = [_]Registration{.{ .slot = 65536, .id = "bg-1-1-1", .timeout_s = 1, .command_hash = m.BlobHash.of("true") }};
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    try t.expectError(error.InvalidTask, s.plan(empty.allocator(), .{ .new = &one }, &nodes));
    const cancel = try t.allocator.alloc(u32, 65537);
    defer t.allocator.free(cancel);
    for (cancel, 0..) |*slot, i| slot.* = @intCast(i);
    try t.expectError(error.InvalidTask, s.plan(empty.allocator(), .{ .cancel = cancel }, &nodes));
    try t.expectError(error.InvalidTask, s.plan(empty.allocator(), .{ .cancel = cancel[0..65] }, &nodes));
    s.meta.pending_bg = pending[0..64];
    try t.expectError(error.InvalidTask, s.plan(empty.allocator(), .{ .cancel = cancel[0..64], .new = &one }, &nodes));
}

test "configured max_tasks includes pending registrations in the session plan" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var s = try handles(t.allocator, t.io, tmp.dir, .create);
    defer s.close();
    s.meta.role = .advisor;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const nodes = [_]m.EventNode{.{ .id = @fromBackingInt(1), .parent_id = .root, .ts_ms = 0, .kind = .{ .tool_exec = .{ .call_id = "ok", .exit_code = 0 } } }};
    const policy: m.task.Policy = .{ .max_tasks = 1 };
    var reg: Registration = .{ .slot = 0, .id = "bg-1-1-1", .timeout_s = 1, .command_hash = m.BlobHash.of("true") };
    s.meta.pending_bg = try s.plan(a, .{ .limit = policy.limit(), .new = &.{reg} }, &nodes);
    reg.slot = 1;
    reg.id = "bg-1-1-2";
    try t.expectError(error.InvalidTask, s.plan(a, .{ .limit = policy.limit(), .new = &.{reg} }, &nodes));
    try t.expectEqual(2, (try s.plan(a, .{ .limit = 2, .new = &.{reg} }, &nodes)).len);
}
