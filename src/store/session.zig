//! Exclusive journal writer; a checksummed line is one closed batch. Only meta publishes it.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const m = @import("hanu_model");
const c = m.context;
const fs = @import("files.zig");
const mem = std.mem;
const Session = @This();
const max_record = 64 * 1024 * 1024;
const Branch = struct { name: []const u8, head: m.NodeId };
pub const Meta = struct {
    head: m.NodeId,
    branch: []const u8,
    branches: []const Branch,
    epoch: m.Epoch,
    context_hash: m.BlobHash,
    intents: []const []const u8,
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
    fn account(meta: *Meta, k: m.NodeKind) void {
        switch (k) {
            .context_edit => meta.context_edits += 1,
            .model_turn => |v| if (v.status == .completed) {
                meta.usage.include(v.usage);
                meta.turn_count = meta.usage.turn;
            },
            else => {},
        }
    }
};
const Record = struct { hash: []const u8, nodes: []const m.EventNode };
pub const Guard = struct { epoch: m.Epoch, pre_head: m.NodeId, pre_hash: m.BlobHash };
const zero_hash = m.BlobHash{ .digest = @splat(0) };
io: Io,
gpa: A,
dir: Io.Dir,
blobs: Io.Dir,
working: Io.Dir,
journal: Io.File,
resident: std.heap.ArenaAllocator,
meta_mem: std.heap.ArenaAllocator,
nodes: std.ArrayList(m.EventNode) = .empty,
ends: std.ArrayList(m.NodeId) = .empty,
meta: Meta = .{ .head = .root, .branch = "main", .branches = &.{.{ .name = "main", .head = .root }}, .epoch = .initial, .context_hash = zero_hash, .intents = &.{} },
usable: bool = true,
active: bool = false,

fn handles(a: A, io: Io, parent: Io.Dir, mode: enum { create, recover, inspect }) !Session {
    const dir = try parent.openDir(io, ".", .{ .iterate = true });
    errdefer dir.close(io);
    const journal = if (mode == .create) try dir.createFile(io, "session.jsonl", .{ .exclusive = true, .read = true, .lock = .exclusive, .lock_nonblocking = true, .permissions = fs.private }) else try dir.openFile(io, "session.jsonl", .{ .mode = if (mode == .inspect) .read_only else .read_write, .lock = if (mode == .inspect) .none else .exclusive, .lock_nonblocking = true, .follow_symlinks = false });
    errdefer journal.close(io);
    const opt: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true, .follow_symlinks = false }, .permissions = .fromMode(0o700) };
    const blobs = if (mode == .create) try dir.createDirPathOpen(io, "blobs", opt) else try dir.openDir(io, "blobs", opt.open_options);
    errdefer blobs.close(io);
    const working = if (mode == .create) try dir.createDirPathOpen(io, "working", opt) else try dir.openDir(io, "working", opt.open_options);
    errdefer working.close(io);
    if (mode == .create) try fs.syncDir(dir);
    return .{ .io = io, .gpa = a, .dir = dir, .journal = journal, .blobs = blobs, .working = working, .resident = .init(a), .meta_mem = .init(a) };
}
pub fn close(s: *Session) void {
    s.ends.deinit(s.gpa);
    s.nodes.deinit(s.gpa);
    s.meta_mem.deinit();
    s.resident.deinit();
    s.working.close(s.io);
    s.blobs.close(s.io);
    s.journal.close(s.io);
    s.dir.close(s.io);
    s.* = undefined;
}
pub fn create(a: A, io: Io, dir: Io.Dir, init: m.SessionInit) !Session {
    var s = try handles(a, io, dir, .create);
    errdefer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    try s.publish(ar.allocator(), &.{.{ .id = .root, .parent_id = null, .kind = .{ .session_init = init } }});
    return s;
}
pub fn recover(a: A, io: Io, dir: Io.Dir, base_env_hash: m.BlobHash) !Session {
    var s = try handles(a, io, dir, .recover);
    errdefer s.close();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const meta_file = try fs.bounded(tmp, io, s.dir, "meta.json", c.max_bytes);
    if (meta_file.oversize) return error.InvalidMeta;
    const meta = try std.json.parseFromSliceLeaky(Meta, s.meta_mem.allocator(), meta_file.bytes, .{ .allocate = .alloc_always });
    const scan = try s.scanJournal(a, null);
    if (s.nodes.items.len == 0 or !s.nodes.items[0].kind.session_init.base_env_hash.eql(base_env_hash)) return error.BaseEnvironmentMismatch;
    s.meta = meta;
    if (meta.record_tip) |tip| if (!s.recordEnd(tip)) return error.InvalidMeta;
    var excluded: std.ArrayList(m.NodeId) = .empty;
    for (meta.unpublished) |id| {
        if (id == .root or !s.recordEnd(id) or meta.record_tip == null or @backingInt(id) > @backingInt(meta.record_tip.?)) return error.InvalidMeta;
        if (excluded.getLastOrNull()) |prev| if (@backingInt(id) <= @backingInt(prev)) return error.InvalidMeta;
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
        if (br.name.len == 0 or !s.boundary(br.head) or (try seen.getOrPut(br.name)).found_existing) return error.InvalidBranch;
        if (mem.eql(u8, br.name, meta.branch)) {
            if (meta.head != br.head) return error.InvalidHead;
            selected = true;
        }
    }
    if (!selected) return error.InvalidHead;
    if (@backingInt(meta.epoch) == 0) return error.InvalidMeta;
    var intents = std.StringHashMap(void).init(tmp);
    for (meta.intents) |id| if (id.len == 0 or (try intents.getOrPut(id)).found_existing) return error.InvalidIntent;
    const snap = try s.snapshot(tmp);
    if (!snap.closed or !m.BlobHash.of(snap.bytes).eql(meta.context_hash)) return error.InvalidHead;
    // Validate every complete record and the selected reference BEFORE repairing the torn tail.
    if (scan.end != scan.good) {
        try s.journal.setLength(io, scan.good);
        try s.journal.sync(io);
    }
    var next = meta;
    next.unpublished = excluded.items;
    next.record_tip = s.ends.items[s.ends.items.len - 1];
    next.epoch = try advance(meta.epoch);
    try s.restoreTelemetry(tmp, &next, snap.shell.cwd);
    try s.writeMeta(next);
    try fs.atomic(io, s.working, "context.jsonl", snap.bytes);
    try s.removeDraft(meta.epoch);
    return s;
}
fn scanJournal(s: *Session, a: A, until: ?m.NodeId) !struct { end: u64, good: u64 } {
    var offset: u64 = 0;
    var good: u64 = 0;
    var buf: [16384]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    while (true) {
        const n = try s.journal.readPositional(s.io, &.{&buf}, offset);
        if (n == 0) break;
        offset += n;
        var rest = buf[0..n];
        while (rest.len > 0) {
            const lf = mem.findScalar(u8, rest, '\n');
            const len = lf orelse rest.len;
            if (len > max_record - line.items.len) return error.RecordTooLarge;
            try line.appendSlice(a, rest[0..len]);
            if (lf == null) break;
            try s.ingest(line.items);
            good += line.items.len + 1;
            if (until) |head| if (s.ends.items[s.ends.items.len - 1] == head) return .{ .end = offset, .good = good };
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
    const file = try fs.bounded(tmp, io, s.dir, "meta.json", c.max_bytes);
    if (file.oversize) return error.InvalidMeta;
    const meta = try std.json.parseFromSliceLeaky(Meta, tmp, file.bytes, .{});
    s.meta = meta;
    _ = try s.scanJournal(a, meta.head);
    if (!s.boundary(meta.head)) return error.InvalidHead;
    var rows: std.ArrayList(*const m.EventNode) = .empty;
    var id: ?m.NodeId = meta.head;
    while (id) |cur| {
        const n = try s.tree().get(cur);
        try rows.append(tmp, n);
        id = n.parent_id;
    }
    var i = rows.items.len;
    while (i > 0) {
        i -= 1;
        try std.json.Stringify.value(rows.items[i].*, .{}, w);
        try w.writeByte('\n');
    }
}
fn advance(e: m.Epoch) !m.Epoch {
    return @fromBackingInt(@intCast(try std.math.add(u64, @backingInt(e), 1)));
}
pub fn boundary(s: *const Session, id: m.NodeId) bool {
    if (s.meta.record_tip) |tip| if (@backingInt(id) > @backingInt(tip)) return false;
    return s.recordEnd(id) and std.sort.binarySearch(m.NodeId, s.meta.unpublished, id, orderId) == null;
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
/// An archive ref from a journal is data, not an arbitrary path to open. Resolve
/// just an epoch/hash leaf under this session's no-follow artifacts descriptor.
pub fn openArchive(s: *const Session, path: []const u8) !Io.File {
    const leaf = Io.Dir.path.basename(path);
    const stem = mem.cutSuffix(u8, leaf, ".log") orelse return error.InvalidArtifact;
    const pair = mem.cutScalar(u8, stem, '-') orelse return error.InvalidArtifact;
    _ = std.fmt.parseUnsigned(u64, pair[0], 10) catch return error.InvalidArtifact;
    _ = m.BlobHash.parse(pair[1]) catch return error.InvalidArtifact;
    const artifacts = try s.dir.openDir(s.io, "artifacts", .{ .follow_symlinks = false });
    defer artifacts.close(s.io);
    return fs.regular(s.io, artifacts, leaf);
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
fn project(s: *Session, a: A, head: m.NodeId) !c.WorkingSnapshot {
    var id: ?m.NodeId = head;
    var blobs: [1]c.ResolvedBlob = undefined;
    var n: usize = 0;
    defer if (n != 0) s.gpa.free(blobs[0].bytes);
    while (id) |cur| {
        const node = try s.tree().get(cur);
        if (node.kind == .context_edit) {
            const h = node.kind.context_edit.snapshot_blob;
            blobs[0] = .{ .hash = h, .bytes = try fs.readBlob(s.gpa, s.io, s.blobs, h, c.max_bytes) };
            n = 1;
            break;
        }
        id = node.parent_id;
    }
    return c.materialize(a, s.tree(), head, blobs[0..n]);
}
pub fn snapshot(s: *Session, a: A) !c.WorkingSnapshot {
    return s.project(a, s.meta.head);
}
fn checkNodes(s: *Session, batch: []const m.EventNode) !void {
    if (batch.len == 0) return error.EmptyBatch;
    const base = s.nodes.items.len - batch.len;
    for (batch, 0..) |n, i| {
        if (@backingInt(n.id) != base + i) return error.InvalidNode;
        _ = try s.tree().get(n.id);
        if (i > 0 and n.parent_id != batch[i - 1].id) return error.InvalidParent;
        if (i == 0 and n.parent_id != null and !s.recordEnd(n.parent_id.?)) return error.InvalidParent;
        if (n.kind == .session_init and batch.len != 1) return error.InvalidBatch;
        if (n.kind == .context_edit and i != 0) return error.InvalidBatch;
        var ar = std.heap.ArenaAllocator.init(s.gpa);
        defer ar.deinit();
        switch (n.kind) {
            .model_turn => |turn| for (turn.opaque_blobs) |h| {
                _ = try s.getBlob(ar.allocator(), h);
            },
            .context_edit => |edit| {
                const prior = try s.project(ar.allocator(), n.parent_id.?);
                if (!prior.closed or !m.BlobHash.of(prior.bytes).eql(edit.prev_hash)) return error.InvalidEditBase;
                _ = try fs.readBlob(ar.allocator(), s.io, s.blobs, edit.snapshot_blob, c.max_bytes);
            },
            else => {},
        }
    }
}
fn ingest(s: *Session, line: []const u8) !void {
    const r = try std.json.parseFromSliceLeaky(Record, s.resident.allocator(), line, .{ .allocate = .alloc_always });
    const canon = try std.json.Stringify.valueAlloc(s.gpa, r.nodes, .{});
    defer s.gpa.free(canon);
    if (!mem.eql(u8, r.hash, &m.BlobHash.of(canon).hex())) return error.RecordHashMismatch;
    try s.nodes.appendSlice(s.gpa, r.nodes);
    try s.checkNodes(r.nodes);
    try s.ends.append(s.gpa, r.nodes[r.nodes.len - 1].id);
}
fn writeMeta(s: *Session, meta: Meta) !void {
    const bytes = try std.json.Stringify.valueAlloc(s.gpa, meta, .{});
    defer s.gpa.free(bytes);
    if (bytes.len > c.max_bytes) return error.InvalidMeta;
    var fresh = std.heap.ArenaAllocator.init(s.gpa);
    errdefer fresh.deinit();
    const owned = try std.json.parseFromSliceLeaky(Meta, fresh.allocator(), bytes, .{ .allocate = .alloc_always });
    errdefer s.usable = false;
    try fs.atomic(s.io, s.dir, "meta.json", bytes);
    s.meta_mem.deinit();
    s.meta_mem = fresh;
    s.meta = owned;
}
fn restoreTelemetry(s: *Session, a: A, next: *Meta, cwd: []const u8) !void {
    next.status = .idle;
    next.usage = .{};
    next.context_edits = 0;
    next.turn_count = 0;
    next.cwd = cwd;
    var path: std.ArrayList(*const m.EventNode) = .empty;
    var id: ?m.NodeId = next.head;
    while (id) |n| {
        const node = try s.tree().get(n);
        try path.append(a, node);
        id = node.parent_id;
    }
    var i = path.items.len;
    while (i != 0) {
        i -= 1;
        next.account(path.items[i].kind);
    }
}
pub fn setStatus(s: *Session, state: std.meta.Tag(m.ProgramStatus)) !void {
    if (!s.usable) return error.ReopenRequired;
    if (s.meta.status == state) return;
    var next = s.meta;
    next.status = state;
    try s.writeMeta(next);
}
fn publish(s: *Session, a: A, nodes: []const m.EventNode) !void {
    const canon = try std.json.Stringify.valueAlloc(a, nodes, .{});
    const h = m.BlobHash.of(canon);
    const line = try std.json.Stringify.valueAlloc(a, Record{ .hash = &h.hex(), .nodes = nodes }, .{});
    if (line.len > max_record) return error.RecordTooLarge;
    // Validate and reserve before any journal write. On uncertain I/O, stop instead of retrying effects.
    errdefer s.usable = false;
    try s.ingest(line);
    const head = nodes[nodes.len - 1].id;
    const snap = try s.project(a, head);
    if (!snap.closed) return error.OpenTurn;
    const branches = try a.dupe(Branch, s.meta.branches);
    for (branches) |*br| if (mem.eql(u8, br.name, s.meta.branch)) {
        br.head = head;
        break;
    };
    const offset = try s.journal.length(s.io);
    try s.journal.writePositionalAll(s.io, line, offset);
    try s.journal.writePositionalAll(s.io, "\n", offset + line.len);
    try s.journal.sync(s.io);
    var next = s.meta;
    next.record_tip = head;
    next.head = head;
    next.cwd = snap.shell.cwd;
    for (nodes) |n| next.account(n.kind);
    next.branches = branches;
    next.context_hash = m.BlobHash.of(snap.bytes);
    next.intents = &.{};
    try s.writeMeta(next);
    try fs.atomic(s.io, s.working, "context.jsonl", snap.bytes);
}
fn draft(buf: []u8, epoch: m.Epoch) []const u8 {
    return std.fmt.bufPrint(buf, "edit-{d}.jsonl", .{@backingInt(epoch)}) catch unreachable;
}
fn removeDraft(s: *Session, e: m.Epoch) !void {
    var b: [48]u8 = undefined;
    s.working.deleteFile(s.io, draft(&b, e)) catch |err| if (err != error.FileNotFound) return err;
}
pub fn begin(s: *Session) !Guard {
    if (!s.usable) return error.ReopenRequired;
    if (s.meta.intents.len != 0) return error.EffectsUnknown;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const snap = try s.snapshot(ar.allocator());
    const old = s.meta.epoch;
    var next = s.meta;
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
    try s.removeDraft(old);
    s.active = true;
    return .{ .epoch = s.meta.epoch, .pre_head = s.meta.head, .pre_hash = s.meta.context_hash };
}
fn check(s: *const Session, g: Guard) !void {
    if (!s.usable) return error.ReopenRequired;
    if (!s.active or s.meta.epoch != g.epoch or s.meta.head != g.pre_head or !s.meta.context_hash.eql(g.pre_hash)) return error.StaleTurn;
}
pub fn draftPath(s: *Session, a: A, g: Guard) ![]const u8 {
    try s.check(g);
    var b: [48]u8 = undefined;
    return s.working.realPathFileAlloc(s.io, draft(&b, g.epoch), a);
}
pub fn checkIntent(s: *const Session, g: Guard, id: []const u8) !void {
    try s.check(g);
    if (id.len == 0) return error.InvalidCall;
    var cursor: ?m.NodeId = s.meta.head;
    while (cursor) |nid| {
        const node = try s.tree().get(nid);
        if (node.kind == .tool_exec and mem.eql(u8, node.kind.tool_exec.call_id, id)) return error.CallAlreadyExecuted;
        cursor = node.parent_id;
    }
    for (s.meta.intents) |v| if (mem.eql(u8, v, id)) return error.EffectsUnknown;
}
pub fn markIntent(s: *Session, g: Guard, id: []const u8) !void {
    try s.checkIntent(g, id);
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(s.gpa);
    try ids.appendSlice(s.gpa, s.meta.intents);
    try ids.append(s.gpa, id);
    var next = s.meta;
    next.intents = ids.items;
    try s.writeMeta(next);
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
fn validateEdit(s: *Session, a: A, bytes: []const u8) !void {
    var allowed: std.ArrayList(m.BlobHash) = .empty;
    var id: ?m.NodeId = s.meta.head;
    while (id) |cur| {
        const n = try s.tree().get(cur);
        if (n.kind == .model_turn and n.kind.model_turn.status == .completed) try allowed.appendSlice(a, n.kind.model_turn.opaque_blobs);
        id = n.parent_id;
    }
    try c.validateForTurn(a, bytes, allowed.items, s.meta.intents);
}
pub const Commit = struct { head: m.NodeId, diagnostic: ?[]const u8 };
pub fn commit(s: *Session, g: Guard, turn: []const m.NodeKind, ts_ms: i64) !Commit {
    try s.check(g);
    if (turn.len == 0) return error.EmptyBatch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    var kinds: std.ArrayList(m.NodeKind) = .empty;
    var executed: usize = 0;
    for (turn) |k| switch (k) {
        .context_edit, .session_init => return error.InvalidBatch,
        .tool_exec => |tool| {
            if (executed == s.meta.intents.len and tool.cancelled and tool.exit_code == null and tool.next_shell == null) continue;
            if (executed >= s.meta.intents.len or !mem.eql(u8, s.meta.intents[executed], tool.call_id)) return error.MissingIntent;
            executed += 1;
        },
        else => {},
    };
    if (executed != s.meta.intents.len) return error.MissingResult;
    var diagnosis: ?[]const u8 = null;
    const edit = s.readEdit(a, g) catch |err| switch (err) {
        error.FileNotFound, error.NotRegular, error.NotLink, error.InvalidDraftLink, error.FileChanged => r: {
            diagnosis = @errorName(err);
            break :r fs.Read{ .bytes = "", .oversize = false };
        },
        else => return err,
    };
    if (edit.oversize) diagnosis = "ContextTooLarge";
    if (diagnosis == null and !m.BlobHash.of(edit.bytes).eql(g.pre_hash)) {
        s.validateEdit(a, edit.bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => diagnosis = @errorName(err),
        };
        if (diagnosis == null) {
            const hash = try s.putBlob(edit.bytes);
            try kinds.append(a, .{ .context_edit = .{ .prev_hash = g.pre_hash, .snapshot_blob = hash } });
        }
    }
    if (diagnosis != null) {
        try fs.atomic(s.io, s.working, "context.jsonl.rejected", edit.bytes);
        try fs.atomic(s.io, s.working, "context.jsonl", (try s.snapshot(a)).bytes);
    }
    try kinds.appendSlice(a, turn);
    if (diagnosis) |why| {
        var i = kinds.items.len;
        while (i > 0) {
            i -= 1;
            if (kinds.items[i] == .tool_exec) {
                const tool = &kinds.items[i].tool_exec;
                tool.head_tail_output = try a.print("{s}\n[context edit rejected: {s}]", .{ tool.head_tail_output, why });
                break;
            }
        }
    }
    const nodes = try a.alloc(m.EventNode, kinds.items.len);
    var parent = g.pre_head;
    for (nodes, kinds.items, 0..) |*n, k, i| {
        n.* = .{ .id = @fromBackingInt(@intCast(s.nodes.items.len + i)), .parent_id = parent, .kind = k, .ts_ms = ts_ms };
        parent = n.id;
    }
    try s.check(g);
    try s.publish(a, nodes);
    s.active = false;
    try s.removeDraft(g.epoch);
    return .{ .head = s.meta.head, .diagnostic = diagnosis };
}
/// Publish a branch reference, not a second copy of its history. No filesystem rewind.
pub const Joined = struct { guard: Guard, results: []const m.ToolExec };
pub fn branchHead(s: *const Session, name: []const u8) ?m.NodeId {
    for (s.meta.branches) |br| if (mem.eql(u8, br.name, name)) return br.head;
    return null;
}
pub fn selectHead(s: *Session, name: []const u8, head: m.NodeId, joined: ?Joined) !void {
    if (!s.usable) return error.ReopenRequired;
    // Only the live owner can settle its own generation, and only after all launched
    // children returned. A crash/reopen has no such evidence: preserve EffectsUnknown.
    if (joined) |j| {
        try s.check(j.guard);
        if (s.meta.intents.len != j.results.len) return error.MissingResult;
        for (s.meta.intents, j.results) |id, res| if (!mem.eql(u8, id, res.call_id)) return error.MissingResult;
    } else if (s.meta.intents.len != 0) return error.EffectsUnknown;
    if (name.len == 0 or !s.boundary(head)) return error.InvalidBranch;
    var ar = std.heap.ArenaAllocator.init(s.gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const snap = try s.project(a, head);
    if (!snap.closed) return error.OpenTurn;
    var branches: std.ArrayList(Branch) = .empty;
    try branches.appendSlice(a, s.meta.branches);
    for (branches.items) |*br| {
        if (mem.eql(u8, name, br.name)) {
            br.head = head;
            break;
        }
    } else try branches.append(a, .{ .name = name, .head = head });
    const old = s.meta.epoch;
    var next: Meta = .{ .record_tip = s.meta.record_tip, .unpublished = s.meta.unpublished, .head = head, .epoch = try advance(old), .branch = name, .branches = branches.items, .intents = &.{}, .context_hash = m.BlobHash.of(snap.bytes) };
    try s.restoreTelemetry(a, &next, snap.shell.cwd);
    try s.writeMeta(next);
    errdefer s.usable = false;
    try fs.atomic(s.io, s.working, "context.jsonl", snap.bytes);
    s.active = false;
    try s.removeDraft(old);
}
test {
    _ = @import("store_test.zig");
}
