//! Session inventory across projects, including `hanu session` summaries,
//! export and lock-checked removal. Never repairs a journal or touches a draft.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const mem = std.mem;
const m = @import("hanu_model");
const S = @import("session.zig");
const fs = @import("files.zig");

/// Walk an iterable sessions root. Names and directory handles are borrowed
/// only for ctx.visit(io, project, id, dir). Never descend through a link.
pub fn each(io: Io, base: Io.Dir, ctx: anytype) !void {
    var projects = base.iterate();
    while (try projects.next(io)) |p| {
        if (p.kind != .directory) continue;
        const project = base.openDir(io, p.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        defer project.close(io);
        try eachIn(io, project, p.name, ctx);
    }
}

pub fn eachIn(io: Io, project: Io.Dir, name: []const u8, ctx: anytype) !void {
    var sessions = project.iterate();
    while (try sessions.next(io)) |entry| {
        if (entry.kind != .directory or !validId(entry.name)) continue;
        const dir = project.openDir(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        defer dir.close(io);
        try ctx.visit(io, name, entry.name, dir);
    }
}

/// A session's optional display name, written once at creation beside the journal.
pub const name_file = "name";
pub const max_name = 64;

/// A journal line that could not be verified, with its 1-based line number.
pub const Bad = struct { line: u64, reason: []const u8 };

const Batch = struct {
    line: u64,
    nodes: []const m.EventNode,
    hash: []const u8 = "",
    verified: bool,
    published: bool,
    turn_files: ?S.TurnFiles = null,
};

/// The verifiable part of a session. Every batch checks its own record hash; a bad
/// line is reported, never dropped silently, and later lines are still read.
pub const Salvage = struct {
    meta: ?S.Meta,
    meta_error: ?[]const u8,
    batches: []const Batch,
    /// Root to head through every parsed batch; unverified batches only link it.
    lineage: []const Step,
    /// Recovery would accept the session as it stands.
    complete: bool,
    bad: []const Bad,
    journal_mtime_ms: ?i64,

    pub const Step = struct { batch: usize, node: *const m.EventNode };

    /// Published nodes of verified batches in journal order.
    fn each(sv: *const Salvage, f: anytype) void {
        for (sv.batches) |b| if (b.verified and b.published) for (b.nodes) |*n| f.visit(n);
    }
};

const max_record = S.max_record;

pub fn read(a: A, io: Io, dir: Io.Dir) !Salvage {
    var sv = try peek(a, io, dir);
    sv.complete = if (S.verify(a, io, dir)) true else |err| if (err == error.OutOfMemory) return err else false;
    return sv;
}

/// `read` without asking whether recovery accepts the session, which reads
/// the journal a second time and rebuilds its context: `complete` is false.
/// For a listing that checks only the session it opens.
pub fn peek(a: A, io: Io, dir: Io.Dir) !Salvage {
    var sv = try salvage(a, io, dir, .end);
    if (sv.meta) |md| try walk(a, &sv, @backingInt(md.head));
    return sv;
}

/// `peek` that reads the journal only up to node `head`, as a listing saw
/// it: a session that went on since is shown as it was then.
pub fn peekUpTo(a: A, io: Io, dir: Io.Dir, head: u64) !Salvage {
    var sv = try salvage(a, io, dir, .{ .node = head });
    try walk(a, &sv, head);
    return sv;
}

/// Where a scan stops: at the end of the journal, at the first user message
/// among the records that end within that many bytes, or at the batch that
/// reaches a node.
const Stop = union(enum) { end, first_message: u64, node: u64 };

/// Meta and the journal's batches, up to `stop`.
fn salvage(a: A, io: Io, dir: Io.Dir, stop: Stop) !Salvage {
    var meta_error: ?[]const u8 = null;
    const meta: ?S.Meta = S.readMeta(a, io, dir) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        meta_error = @errorName(err);
        break :blk null;
    };
    var batches: std.ArrayList(Batch) = .empty;
    var bad: std.ArrayList(Bad) = .empty;
    var mtime: ?i64 = null;
    if (fs.regular(io, dir, "session.jsonl")) |journal| {
        defer journal.close(io);
        mtime = (try journal.stat(io)).mtime.toMilliseconds();
        try scan(a, io, journal, meta, &batches, &bad, stop);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => try bad.append(a, .{ .line = 0, .reason = @errorName(err) }),
    }
    return .{
        .meta = meta,
        .meta_error = meta_error,
        .batches = batches.items,
        .lineage = &.{},
        .complete = false,
        .bad = bad.items,
        .journal_mtime_ms = mtime,
    };
}

/// `peek` for a listing: meta and the journal only up to its first user
/// message in its first `head_bytes`, so a long session costs no more than a
/// short one. No lineage; activity past the head is the journal's mtime.
pub fn glance(a: A, io: Io, dir: Io.Dir) !Salvage {
    return salvage(a, io, dir, .{ .first_message = head_bytes });
}

const head_bytes = 1024 * 1024;

/// Each published, verified node batch in order, without retaining payloads.
/// Annotations can refer to any earlier foreground end, in any order. Exact
/// duplicate detection in one pass needs one slot per such end, plus other
/// batch boundaries when checking unpublished ancestors.
/// `ctx.record(nodes)` sees one batch's nodes, valid only during the call.
/// False at the first line that cannot be read or verified, where it stops;
/// an unterminated last line is a write in progress and is skipped.
/// For a reader that sums a whole journal; `read` and `peek` keep every batch.
pub fn stream(gpa: A, io: Io, dir: Io.Dir, ctx: anytype) !bool {
    var reads: Reads = .{};
    return streamCounted(gpa, io, dir, ctx, &reads, .salvage);
}

pub const Reads = struct { opens: usize = 0, bytes: u64 = 0 };

/// Count actual journal opens and bytes, even on verification failure.
/// Salvage can check hashes without metadata. Stats must not cache a guess
/// about which batches an unreadable publication record excludes. In that
/// mode beginFork can defer a stream and record receives the checked hash.
pub fn streamCounted(gpa: A, io: Io, dir: Io.Dir, ctx: anytype, reads: *Reads, comptime policy: enum { salvage, published_only }) !bool {
    var meta_ar = std.heap.ArenaAllocator.init(gpa);
    defer meta_ar.deinit();
    const meta: ?S.Meta = S.readMeta(meta_ar.allocator(), io, dir) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.FileNotFound => null,
        else => if (policy == .published_only) return false else null,
    };
    if (policy == .published_only) {
        const fork = if (meta) |md| md.fork else null;
        if (fork) |f| if (!try ctx.beginFork(f.session)) return true;
    }
    const journal = fs.regular(io, dir, "session.jsonl") catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer journal.close(io);
    reads.opens += 1;
    var index: Index = .{ .a = gpa, .meta = meta };
    defer index.heads.deinit(gpa);
    var rec = std.heap.ArenaAllocator.init(gpa);
    defer rec.deinit();
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var buf: [16384]u8 = undefined;
    var offset: u64 = 0;
    var number: u64 = 0;
    while (true) {
        const n = try journal.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        reads.bytes += n;
        offset += n;
        var rest = buf[0..n];
        while (rest.len > 0) {
            const lf = mem.findScalar(u8, rest, '\n');
            const len = lf orelse rest.len;
            if (line.items.len + len > max_record) return false;
            try line.appendSlice(gpa, rest[0..len]);
            if (lf == null) break;
            number += 1;
            _ = rec.reset(.retain_capacity);
            var bad: std.ArrayList(Bad) = .empty;
            const b = try index.batch(rec.allocator(), number, line.items, &bad);
            if (bad.items.len != 0) return false;
            if (b.published) switch (policy) {
                .salvage => try ctx.record(b.nodes),
                .published_only => try ctx.record(b.nodes, b.hash),
            };
            line.clearRetainingCapacity();
            rest = rest[len + 1 ..];
        }
    }
    // A final line without its newline is a write still in progress, not
    // yet published: skipped, as the journal's next reader will see it whole.
    return true;
}

fn scan(a: A, io: Io, journal: Io.File, meta: ?S.Meta, batches: *std.ArrayList(Batch), bad: *std.ArrayList(Bad), stop: Stop) !void {
    var offset: u64 = 0;
    var buf: [16384]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    var number: u64 = 0;
    var oversize = false;
    var index: Index = .{ .a = a, .meta = meta, .batches = batches };
    while (true) {
        const n = try journal.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        offset += n;
        var rest = buf[0..n];
        while (rest.len > 0) {
            const lf = mem.findScalar(u8, rest, '\n');
            const len = lf orelse rest.len;
            // A record that ends past the limit is not read at all.
            if (stop == .first_message and offset - rest.len + len > stop.first_message) return;
            if (line.items.len + len > max_record) oversize = true else try line.appendSlice(a, rest[0..len]);
            if (lf == null) break;
            number += 1;
            if (oversize) {
                try bad.append(a, .{ .line = number, .reason = "RecordTooLarge" });
            } else {
                const b = try index.batch(a, number, line.items, bad);
                if (b.nodes.len != 0) try batches.append(a, b);
            }
            switch (stop) {
                .end => {},
                .first_message => if (opens(batches.items)) return,
                .node => |id| if (reaches(batches.items, id)) return,
            }
            line.clearRetainingCapacity();
            oversize = false;
            rest = rest[len + 1 ..];
        }
    }
    if (line.items.len != 0 or oversize) try bad.append(a, .{ .line = number + 1, .reason = "Truncated" });
}

const Index = struct {
    a: A,
    meta: ?S.Meta,
    batches: ?*std.ArrayList(Batch) = null,
    heads: std.AutoHashMapUnmanaged(m.NodeId, Slot) = .empty,

    const Slot = struct { batch: usize, end: S.BatchEnd };

    pub fn batchEnd(index: *const Index, id: m.NodeId) ?S.BatchEnd {
        return (index.heads.get(id) orelse return null).end;
    }

    fn batch(index: *Index, a: A, number: u64, line: []const u8, bad: *std.ArrayList(Bad)) !Batch {
        var out: Batch = .{ .line = number, .nodes = &.{}, .verified = false, .published = false };
        const r = S.Record.parse(a, line) catch |err| {
            if (err == error.OutOfMemory) return err;
            try bad.append(a, .{ .line = number, .reason = "InvalidRecord" });
            return out;
        };
        if (r.nodes.len != 0) {
            out.nodes = r.nodes;
            out.published = if (index.meta) |md| md.published(r.nodes[r.nodes.len - 1].id) else true;
        }
        r.verify(a, line.len, index) catch |err| {
            if (err == error.OutOfMemory) return err;
            try bad.append(a, .{ .line = number, .reason = @errorName(err) });
            return out;
        };
        if (r.turn_files) |f| {
            const slot = index.heads.getPtr(f.head).?;
            if (index.batches) |bs| bs.items[slot.batch].turn_files = f;
            slot.end.annotated = true;
        } else {
            const end = S.BatchEnd.init(r.nodes);
            if (end.foreground or (index.meta != null and index.meta.?.unpublished.len != 0)) {
                _ = try index.heads.getOrPutValue(index.a, r.nodes[r.nodes.len - 1].id, .{
                    .batch = if (index.batches) |bs| bs.items.len else 0,
                    .end = end,
                });
            }
        }
        out.hash = r.hash;
        out.verified = true;
        return out;
    }
};

/// Whether the last batch holds node `id` or a later one.
fn reaches(batches: []const Batch, id: u64) bool {
    if (batches.len == 0) return false;
    for (batches[batches.len - 1].nodes) |n| if (@backingInt(n.id) >= id) return true;
    return false;
}

/// Whether the last batch holds a verified user message.
fn opens(batches: []const Batch) bool {
    if (batches.len == 0) return false;
    const b = batches[batches.len - 1];
    if (!b.verified) return false;
    for (b.nodes) |n| if (n.kind == .user_message) return true;
    return false;
}

fn walk(a: A, sv: *Salvage, head: u64) !void {
    var index: std.AutoHashMapUnmanaged(u64, Salvage.Step) = .empty;
    // Verified nodes win an ID; an unverified batch can only fill a gap.
    for ([_]bool{ true, false }) |verified| for (sv.batches, 0..) |b, i| {
        if (b.verified != verified or !b.published) continue;
        for (b.nodes) |*n| {
            const slot = try index.getOrPut(a, @backingInt(n.id));
            if (!slot.found_existing) slot.value_ptr.* = .{ .batch = i, .node = n };
        }
    };
    var steps: std.ArrayList(Salvage.Step) = .empty;
    var at = head;
    while (index.get(at)) |step| {
        try steps.append(a, step);
        const parent = step.node.parent_id orelse break;
        // Parents strictly precede children; anything else is not a lineage.
        if (@backingInt(parent) >= at) break;
        at = @backingInt(parent);
    }
    mem.reverse(Salvage.Step, steps.items);
    sv.lineage = steps.items;
}

pub fn readName(a: A, io: Io, dir: Io.Dir) !?[]const u8 {
    const r = fs.bounded(a, io, dir, name_file, max_name) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return r.bytes;
}

/// The one rule for a session name, `hanu -n` and `/rename` alike, as their
/// messages state it.
pub const name_rule = "1 to 64 bytes of printable text, no space at either end";

/// Printable UTF-8 up to the stored limit: names land in tables and file
/// contents. No control or invisible format character, and no space
/// separator first or last, where it would not show.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or !std.unicode.utf8ValidateSlice(name)) return false;
    var it = std.unicode.Utf8View.initUnchecked(name).iterator();
    var first = true;
    var last: u21 = 0;
    while (it.nextCodepoint()) |c| {
        if (c < 0x20 or (c >= 0x7f and c < 0xa0) or invisible(c) or (first and space(c))) return false;
        first = false;
        last = c;
    }
    return !space(last);
}

/// Unicode space separators (Zs).
fn space(c: u21) bool {
    return switch (c) {
        0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Format characters (Cf) and line or paragraph separators that can reorder,
/// hide or break a line.
fn invisible(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0xad, 0xad },       .{ 0x600, 0x605 },     .{ 0x61c, 0x61c },     .{ 0x6dd, 0x6dd },
        .{ 0x70f, 0x70f },     .{ 0x890, 0x891 },     .{ 0x8e2, 0x8e2 },     .{ 0x180e, 0x180e },
        .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x2064 },   .{ 0x2066, 0x206f },
        .{ 0xfeff, 0xfeff },   .{ 0xfff9, 0xfffb },   .{ 0x110bd, 0x110bd }, .{ 0x110cd, 0x110cd },
        .{ 0x13430, 0x1343f }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1d173, 0x1d17a }, .{ 0xe0001, 0xe0001 },
        .{ 0xe0020, 0xe007f },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

pub fn writeName(io: Io, dir: Io.Dir, name: []const u8) !void {
    if (!validName(name)) return error.InvalidName;
    // A path-only descriptor cannot be synced; reopen it readable.
    const d = try dir.openDir(io, ".", .{ .iterate = true });
    defer d.close(io);
    try fs.atomic(io, d, name_file, name);
}

pub const Summary = struct {
    id: []const u8,
    name: ?[]const u8,
    last_activity_ms: ?i64,
    role: ?m.Role,
    model: ?[]const u8,
    first_message: ?[]const u8,
    status: ?[]const u8,
    launch_path: ?[]const u8,
    git_branch: ?[]const u8,
    git_worktree: ?[]const u8,
    git_common_dir: ?[]const u8,
    forked_from: ?[]const u8,
    head: ?u64,
    branch: ?[]const u8,
    turns: ?u64,
    complete: bool,
};

fn root(sv: *const Salvage) ?*const m.EventNode {
    for (sv.batches) |b| if (b.verified) for (b.nodes) |*n| if (n.id == .root and n.kind == .session_init) return n;
    return null;
}

/// The newest node time, or the journal time for a session with no turn yet.
fn activity(sv: *const Salvage) ?i64 {
    const Scan = struct {
        last: i64 = 0,
        fn visit(s: *@This(), n: *const m.EventNode) void {
            s.last = @max(s.last, n.ts_ms);
        }
    };
    var found: Scan = .{};
    sv.each(&found);
    return if (found.last > 0) found.last else sv.journal_mtime_ms;
}

fn forkedFrom(sv: *const Salvage) ?[]const u8 {
    const meta = sv.meta orelse return null;
    return (meta.fork orelse return null).session;
}

pub fn summarize(a: A, id: []const u8, sv: *const Salvage, name: ?[]const u8) !Summary {
    const Scan = struct {
        first: ?[]const u8 = null,
        fn visit(s: *@This(), n: *const m.EventNode) void {
            if (s.first == null and n.kind == .user_message) s.first = n.kind.user_message.text;
        }
    };
    var found: Scan = .{};
    sv.each(&found);
    const init = if (root(sv)) |n| n.kind.session_init else null;
    const md = sv.meta;
    return .{
        .id = try a.dupe(u8, id),
        .name = if (name) |v| try a.dupe(u8, v) else null,
        .last_activity_ms = activity(sv),
        .role = if (md) |v| v.role orelse .agent else null,
        .model = if (init) |v| try a.dupe(u8, v.model) else null,
        .first_message = if (found.first) |text| try a.dupe(u8, firstLine(text)) else null,
        .status = if (md) |v| @tagName(v.status) else null,
        .launch_path = if (init) |v| try a.dupe(u8, v.initial_shell.cwd) else null,
        .git_branch = if (md) |v| try a.dupe(u8, v.git_branch) else null,
        .git_worktree = if (md) |v| try a.dupe(u8, v.git_worktree) else null,
        .git_common_dir = if (md) |v| try a.dupe(u8, v.git_common_dir) else null,
        .forked_from = if (forkedFrom(sv)) |sid| try a.dupe(u8, sid) else null,
        .head = if (md) |v| @backingInt(v.head) else null,
        .branch = if (md) |v| try a.dupe(u8, v.branch) else null,
        .turns = if (md) |v| v.turn_count else null,
        .complete = sv.complete,
    };
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = mem.trimStart(u8, text, " \t\r\n");
    return mem.trimEnd(u8, trimmed[0 .. mem.findScalar(u8, trimmed, '\n') orelse trimmed.len], " \t\r");
}

/// Every session directory under `sessions`, newest activity first.
pub fn list(a: A, io: Io, sessions: Io.Dir) ![]Summary {
    var out: std.ArrayList(Summary) = .empty;
    var it = sessions.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        var ar = std.heap.ArenaAllocator.init(a);
        defer ar.deinit();
        const tmp = ar.allocator();
        const dir = sessions.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        const sv = try read(tmp, io, dir);
        try out.append(a, try summarize(a, entry.name, &sv, try readName(tmp, io, dir)));
    }
    std.mem.sort(Summary, out.items, {}, newer);
    return out.items;
}

fn newer(_: void, x: Summary, y: Summary) bool {
    const p = x.last_activity_ms orelse std.math.minInt(i64);
    const q = y.last_activity_ms orelse std.math.minInt(i64);
    return if (p != q) p > q else mem.lessThan(u8, x.id, y.id);
}

/// Session directory names: the ids `--session-id` accepts.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
    return true;
}

pub fn newId(a: A, io: Io) ![]const u8 {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

/// True while a writer holds the journal lock (a live or starting session).
pub fn running(io: Io, dir: Io.Dir) !bool {
    const f = dir.openFile(io, "session.jsonl", .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.WouldBlock => return true,
        error.FileNotFound => return false,
        else => return err,
    };
    f.close(io);
    return false;
}

/// A session directory opened under its journal lock, the lock a running Hanu holds.
const Held = struct {
    dir: Io.Dir,
    journal: Io.File,

    /// No journal means the session is still starting (or never started): nothing to lock.
    fn take(io: Io, sessions: Io.Dir, id: []const u8) !Held {
        const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const journal = dir.openFile(io, "session.jsonl", .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| return switch (err) {
            error.WouldBlock => error.SessionRunning,
            error.FileNotFound => error.NoJournal,
            else => err,
        };
        return .{ .dir = dir, .journal = journal };
    }

    fn release(h: Held, io: Io) void {
        h.journal.close(io);
        h.dir.close(io);
    }
};

/// Name a session that no running Hanu holds, under its journal lock;
/// `error.SessionRunning` when one does.
pub fn renameIdle(io: Io, sessions: Io.Dir, id: []const u8, name: []const u8) !void {
    const held = try Held.take(io, sessions, id);
    defer held.release(io);
    try writeName(io, held.dir, name);
}

/// Delete one session directory while holding its journal lock.
pub fn remove(io: Io, sessions: Io.Dir, id: []const u8) !void {
    if (!validId(id)) return error.InvalidSession;
    const held = try Held.take(io, sessions, id);
    defer held.release(io);
    try sessions.deleteTree(io, id);
}

/// Delete a session last active before `cutoff_ms`, judged under its journal lock so a
/// session resumed meanwhile stays. Only a valid id with a journal is ever a candidate.
pub fn removeIdle(a: A, io: Io, sessions: Io.Dir, id: []const u8, cutoff_ms: i64) !bool {
    if (!validId(id)) return false;
    const held = Held.take(io, sessions, id) catch |err| return if (err == error.NoJournal) false else err;
    defer held.release(io);
    const sv = try read(a, io, held.dir);
    if ((activity(&sv) orelse return false) >= cutoff_ms) return false;
    try sessions.deleteTree(io, id);
    return true;
}

/// One entry per command in the lineage, or one marker per unverified batch on it.
pub const Command = struct {
    line: u64,
    node: ?u64 = null,
    command: ?[]const u8 = null,
    description: ?[]const u8 = null,
    exit_code: ?u8 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    duration_ms: u64 = 0,
    log_incomplete: bool = false,
    incomplete: bool = false,
};

/// A deterministic record of what a session did, built without a model call.
pub const Export = struct {
    session_id: []const u8,
    status: ?[]const u8,
    meta_error: ?[]const u8,
    complete: bool,
    launch_path: ?[]const u8,
    git_branch: ?[]const u8,
    git_worktree: ?[]const u8,
    git_common_dir: ?[]const u8,
    forked_from: ?[]const u8,
    role: ?m.Role,
    model: ?[]const u8,
    branch: ?[]const u8,
    head: ?u64,
    usage: ?m.MeterSnapshot,
    usage_by_model: std.json.ArrayHashMap(m.Spend),
    commands: []const Command,
    background: []const m.BackgroundResult,
    changed_files: []const S.TurnFiles,
    last_answer: ?[]const u8,
    incomplete: []const Bad,
};

pub fn exportOf(a: A, id: []const u8, sv: *const Salvage) !Export {
    var usage_by_model: std.json.ArrayHashMap(m.Spend) = .{};
    var commands: std.ArrayList(Command) = .empty;
    var background: std.ArrayList(m.BackgroundResult) = .empty;
    var changed_files: std.ArrayList(S.TurnFiles) = .empty;
    var answer: ?[]const u8 = null;
    var marked: ?usize = null;
    for (sv.lineage) |step| {
        const b = sv.batches[step.batch];
        if (!b.verified) {
            if (marked != step.batch) try commands.append(a, .{ .line = b.line, .incomplete = true });
            marked = step.batch;
            continue;
        }
        if (b.turn_files) |f| if (step.node.id == f.head) try changed_files.append(a, f);
        switch (step.node.kind) {
            .background_result => |result| try background.append(a, result),
            .tool_exec => |tool| try commands.append(a, .{
                .line = b.line,
                .node = @backingInt(step.node.id),
                .command = tool.command,
                .description = tool.description,
                .exit_code = tool.exit_code,
                .timed_out = tool.timed_out,
                .cancelled = tool.cancelled,
                .duration_ms = tool.duration_ms,
                .log_incomplete = tool.log_incomplete,
            }),
            .model_turn => |turn| {
                if (turn.assistant_text.len != 0) answer = turn.assistant_text;
                if (turn.status == .completed) {
                    const row = try usage_by_model.map.getOrPut(a, turn.model);
                    if (!row.found_existing) row.value_ptr.* = .{};
                    row.value_ptr.include(turn.usage, true);
                }
            },
            else => {},
        }
    }
    const init = if (root(sv)) |n| n.kind.session_init else null;
    const md = sv.meta;
    return .{
        .session_id = id,
        .status = if (md) |v| @tagName(v.status) else null,
        .meta_error = sv.meta_error,
        .complete = sv.complete,
        .launch_path = if (init) |v| v.initial_shell.cwd else null,
        .git_branch = if (md) |v| v.git_branch else null,
        .git_worktree = if (md) |v| v.git_worktree else null,
        .git_common_dir = if (md) |v| v.git_common_dir else null,
        .forked_from = forkedFrom(sv),
        .role = if (md) |v| v.role orelse .agent else null,
        .model = if (init) |v| v.model else null,
        .branch = if (md) |v| v.branch else null,
        .head = if (md) |v| @backingInt(v.head) else null,
        .usage = if (md) |v| v.usage else null,
        .usage_by_model = usage_by_model,
        .commands = commands.items,
        .background = background.items,
        .changed_files = changed_files.items,
        .last_answer = answer,
        .incomplete = sv.bad,
    };
}

const Usage = struct { own: m.Spend, children_cost_microusd: ?u64, elapsed_ms: u64 };

pub const RunFacts = struct {
    launch_path: []const u8,
    start_head: u64,
    stop_reason: m.StopReason,
    status: []const u8,
    effects_unknown: bool,
    limits_crossed: []const m.LimitKind,
    usage: Usage,
    ledger_truncated: bool = false,
    changed_files: ?m.ChangedFiles = null,
    changed_files_error: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

pub const Handoff = struct {
    schema: u8 = 1,
    session_id: []const u8,
    launch_path: []const u8,
    @"resume": []const u8,
    head: ?u64,
    start_head: u64,
    branch: ?[]const u8,
    status: []const u8,
    stop_reason: m.StopReason,
    effects_unknown: bool,
    limits_crossed: []const m.LimitKind,
    usage: Usage,
    ledger_truncated: bool = false,
    commands: []const Command,
    commands_omitted: usize,
    changed_files: ?m.ChangedFiles,
    changed_files_error: ?[]const u8,
    last_answer: ?[]const u8,
    note: ?[]const u8,
    complete: bool,
    incomplete: []const Bad,
    meta_error: ?[]const u8,
};

pub fn handoffOf(a: A, id: []const u8, sv: *const Salvage, run: RunFacts) !Handoff {
    const e = try exportOf(a, id, sv);
    const omitted = e.commands.len -| 200;
    const cwd = try mem.replaceOwned(u8, a, run.launch_path, "'", "'\\''");
    return .{
        .session_id = id,
        .launch_path = run.launch_path,
        .@"resume" = try a.print("hanu -C '{s}' --resume {s}", .{ cwd, id }),
        .head = e.head,
        .start_head = run.start_head,
        .branch = e.branch,
        .status = run.status,
        .stop_reason = run.stop_reason,
        .effects_unknown = run.effects_unknown,
        .limits_crossed = run.limits_crossed,
        .usage = run.usage,
        .ledger_truncated = run.ledger_truncated,
        .commands = e.commands[omitted..],
        .commands_omitted = omitted,
        .changed_files = run.changed_files,
        .changed_files_error = run.changed_files_error,
        .last_answer = e.last_answer,
        .note = run.note,
        .complete = e.complete,
        .incomplete = e.incomplete,
        .meta_error = e.meta_error,
    };
}

fn renderJson(w: *Io.Writer, e: anytype) !void {
    try std.json.Stringify.value(e, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

fn heading(w: *Io.Writer, e: anytype, status: []const u8) !void {
    try w.print("# Session {s}\n\n- Status: {s}\n- Complete: {s}\n", .{ e.session_id, status, if (e.complete) "yes" else "no" });
    if (e.meta_error) |err| try w.print("- Meta: unreadable ({s})\n", .{err});
    if (e.branch) |b| try w.print("- Branch: {s}, head {?d}\n", .{ b, e.head });
}

pub fn render(w: *Io.Writer, e: Export, markdown: bool) !void {
    if (!markdown) return renderJson(w, e);
    try heading(w, e, e.status orelse "unknown");
    try w.print("- Launch path: {s}\n- Role: {s}\n- Model: {s}\n", .{ e.launch_path orelse "unknown", if (e.role) |r| @tagName(r) else "unknown", e.model orelse "unknown" });
    if (e.usage) |u| try w.print("- Usage: {d} turns; tokens in {d}, cached {d}, out {d}\n", .{ u.turn, u.input, u.cached, u.output });
    var rows = e.usage_by_model.map.iterator();
    while (rows.next()) |row| {
        const u = row.value_ptr;
        var buf: [24]u8 = undefined;
        try w.writeAll("  - ");
        try escaped(w, row.key_ptr.*);
        try w.print(": {d} turns; tokens in {d}, cached {d}, out {d}; cost {s}{s}\n", .{ u.turns, u.input, u.cached, u.output, if (u.estimated) "~" else "", m.feedback.dollars(&buf, u.cost_microusd) });
    }
    if (e.background.len != 0) try w.writeAll("\n## Background tasks\n");
    for (e.background) |result| {
        if (result.validate()) |_| {
            try w.print("- {s} · {t} · {s} · ", .{ result.id, result.status, result.archive orelse "no archive" });
            try m.feedback.writeArchiveStatus(w, result.progress());
            try w.writeByte('\n');
        } else |_| try w.writeAll("- invalid background result\n");
    }
    try tail(w, e, 0);
}

fn handoffMarkdown(w: *Io.Writer, e: Handoff) !void {
    try heading(w, e, e.status);
    try w.print("- Stop reason: {t}\n- Effects unknown: {}\n- Launch path: ", .{ e.stop_reason, e.effects_unknown });
    try escaped(w, e.launch_path);
    try w.writeAll("\n- Resume: `");
    try escaped(w, e.@"resume");
    try w.print("`\n- Start head: {d}\n", .{e.start_head});
    for (e.limits_crossed) |kind| try w.print("- Limit crossed: {t}\n", .{kind});
    const u = e.usage.own;
    var buf: [24]u8 = undefined;
    try w.print("- Usage: {d} turns; tokens in {d}, cached {d}, out {d}; cost {s}{s}; elapsed {d} ms\n", .{ u.turns, u.input, u.cached, u.output, if (u.estimated) "~" else "", m.feedback.dollars(&buf, u.cost_microusd), e.usage.elapsed_ms });
    try w.print("- Children: {s}\n", .{m.feedback.dollars(&buf, e.usage.children_cost_microusd)});
    if (e.ledger_truncated) try w.writeAll("- Agent ledger truncated at 256 entries.\n");
    if (e.note) |note| try w.print("\n## Agent note\n\n{s}\n", .{note});
    try w.writeAll("\n## Changed files\n\n");
    if (e.changed_files) |files| {
        try w.print("HEAD: {s} to {s}\n", .{ files.git_head_start orelse "unborn", files.git_head_end orelse "unborn" });
        for (files.paths) |p| {
            try w.print("- {s} `", .{p.status});
            try escaped(w, p.path);
            try w.writeAll(if (p.preexisting) "` (preexisting)\n" else "`\n");
        }
        if (files.truncated) try w.writeAll("List truncated.\n");
    } else try w.print("Unavailable: {s}\n", .{e.changed_files_error orelse "unknown"});
    try tail(w, e, e.commands_omitted);
}

fn escaped(w: *Io.Writer, text: []const u8) !void {
    for (text) |b| switch (b) {
        '|' => try w.writeAll("\\|"),
        '`' => try w.writeByte('\''),
        '\n', '\r' => try w.writeByte(' '),
        else => try w.writeByte(b),
    };
}

fn tail(w: *Io.Writer, e: anytype, omitted: usize) !void {
    try w.writeAll("\n## Commands\n\n");
    if (omitted > 0) try w.print("{d} earlier commands omitted.\n\n", .{omitted});
    if (e.commands.len == 0) try w.writeAll("None.\n") else {
        try w.writeAll("| Line | Node | Result | Command |\n|---|---|---|---|\n");
        for (e.commands) |cmd| {
            if (cmd.incomplete) {
                try w.print("| {d} | - | incomplete | (this batch failed verification) |\n", .{cmd.line});
                continue;
            }
            try w.print("| {d} | {?d} | ", .{ cmd.line, cmd.node });
            if (cmd.cancelled) try w.writeAll("cancelled") else if (cmd.timed_out) try w.writeAll("timeout") else if (cmd.exit_code) |code| try w.print("exit {d}", .{code}) else try w.writeAll("no exit code");
            try w.writeAll(" | `");
            try escaped(w, cmd.command orelse "");
            try w.writeAll("` |\n");
        }
    }
    try w.print("\n## Last answer\n\n{s}\n", .{e.last_answer orelse "None."});
    if (e.incomplete.len != 0) {
        try w.writeAll("\n## Incomplete lines\n\n");
        for (e.incomplete) |bad| try w.print("- line {d}: {s}\n", .{ bad.line, bad.reason });
    }
}

pub fn writeHandoff(a: A, io: Io, dir: Io.Dir, stem: []const u8, h: Handoff) !void {
    var buffer: Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    const md = try a.print("{s}.md", .{stem});
    try handoffMarkdown(&buffer.writer, h);
    errdefer dir.deleteFile(io, md) catch {};
    try fs.atomic(io, dir, md, buffer.written());
    buffer.writer.end = 0;
    try renderJson(&buffer.writer, h);
    try fs.atomic(io, dir, try a.print("{s}.json", .{stem}), buffer.written());
}

const t = std.testing;

fn testInit(cwd: []const u8) m.SessionInit {
    return .{
        .initial_shell = .{ .cwd = cwd },
        .model = "local",
        .prompt_hash = m.BlobHash.of("prompt"),
        .base_env_hash = m.BlobHash.of("base"),
    };
}

/// One user turn that runs `command` and answers `answer`.
fn testTurn(s: *S, a: A, text: []const u8, command: []const u8, code: u8, answer: []const u8, ts: i64) !void {
    const call = try a.print("c{d}", .{ts});
    const g = try s.begin(a, .human);
    try s.markIntent(g, .{ .call_id = call, .command = command });
    _ = try s.commit(g, &.{
        .{ .user_message = .{ .text = text } },
        .{ .model_turn = .{ .model = "local", .tool_calls = &.{.{ .call_id = call, .args = .{ .command = command } }} } },
        .{ .tool_exec = .{ .call_id = call, .command = command, .exit_code = code, .duration_ms = 5 } },
        .{ .model_turn = .{ .model = "local", .assistant_text = answer } },
    }, ts);
}

test "sessions list newest node activity first with name, role, model and first message" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]struct { id: []const u8, ts: i64, role: m.Role }{
        .{ .id = "old", .ts = 1_000, .role = .agent },
        .{ .id = "new", .ts = 9_000, .role = .advisor },
        .{ .id = "mid", .ts = 5_000, .role = .agent },
    }) |c| {
        const dir = try tmp.dir.createDirPathOpen(t.io, c.id, .{});
        defer dir.close(t.io);
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), c.role);
        defer s.close();
        try testTurn(&s, a, try a.print("  fix {s}\nsecond line", .{c.id}), "make", 0, "ok", c.ts);
        if (c.role == .advisor) try writeName(t.io, dir, "named");
    }
    const rows = try list(a, t.io, tmp.dir);
    try t.expectEqual(3, rows.len);
    for (rows, [_][]const u8{ "new", "mid", "old" }) |row, id| try t.expectEqualStrings(id, row.id);
    try t.expectEqualStrings("named", rows[0].name.?);
    try t.expect(rows[0].role == .advisor and rows[1].name == null);
    try t.expectEqual(9_000, rows[0].last_activity_ms.?);
    try t.expectEqualStrings("local", rows[0].model.?);
    try t.expectEqualStrings("fix new", rows[0].first_message.?);
    try t.expectEqualStrings("/work", rows[0].launch_path.?);
    try t.expect(rows[0].complete and rows[0].turns.? == 2);
}

test "glance stops at the first message; renameIdle refuses a held session" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    {
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "first", "make", 0, "answer 1", 10);
        for (2..41) |i| try testTurn(&s, a, try a.print("turn {d}", .{i}), "make", 0, try a.print("answer {d}", .{i}), @intCast(10 * i));
    }
    const g = try glance(a, t.io, dir);
    const f = try summarize(a, "sid", &g, null);
    try t.expectEqualStrings("first", f.first_message.?);
    try t.expectEqualStrings("/work", f.launch_path.?);
    try t.expect(g.batches.len <= 3);
    try renameIdle(t.io, tmp.dir, "sid", "idle name");
    try t.expectEqualStrings("idle name", (try readName(a, t.io, dir)).?);
    const taken = try dir.openFile(t.io, "session.jsonl", .{ .lock = .exclusive });
    defer taken.close(t.io);
    try t.expectError(error.SessionRunning, renameIdle(t.io, tmp.dir, "sid", "held name"));
    try t.expectEqualStrings("idle name", (try readName(a, t.io, dir)).?);
}

test "rm and prune never delete a locked session" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const live = try tmp.dir.createDirPathOpen(t.io, "live", .{});
    defer live.close(t.io);
    var s = try S.create(t.allocator, t.io, live, .{}, testInit("/"), .agent);
    try t.expect(try running(t.io, live));
    try t.expectError(error.SessionRunning, remove(t.io, tmp.dir, "live"));
    try t.expect(try running(t.io, live));
    s.close();
    try t.expect(!try running(t.io, live));
    {
        const idle = try tmp.dir.createDirPathOpen(t.io, "idle", .{});
        defer idle.close(t.io);
        var other = try S.create(t.allocator, t.io, idle, .{}, testInit("/"), .agent);
        other.close();
    }
    try remove(t.io, tmp.dir, "idle");
    try t.expectError(error.FileNotFound, tmp.dir.openDir(t.io, "idle", .{}));
    try remove(t.io, tmp.dir, "live");
    try t.expectEqual(0, (try list(a, t.io, tmp.dir)).len);
}

test "export lists commands, exit codes, usage and the last answer from the verified log" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "build", "make", 2, "build failed", 10);
        try testTurn(&s, a, "test", "make test", 0, "all green", 20);
    }
    const sv = try read(a, t.io, tmp.dir);
    const e = try exportOf(a, "sid", &sv);
    try t.expect(e.complete and e.incomplete.len == 0);
    try t.expectEqualStrings("idle", e.status.?);
    try t.expectEqualStrings("/work", e.launch_path.?);
    try t.expectEqual(8, e.head.?);
    try t.expectEqualStrings("all green", e.last_answer.?);
    try t.expectEqual(2, e.commands.len);
    try t.expectEqualStrings("make", e.commands[0].command.?);
    try t.expectEqual(2, e.commands[0].exit_code.?);
    try t.expectEqual(0, e.commands[1].exit_code.?);
    try t.expectEqual(4, e.usage.?.turn);
    try t.expectEqual(4, e.usage_by_model.map.get("local").?.turns);
    const json = try std.json.Stringify.valueAlloc(a, e, .{});
    try t.expectEqualStrings(json, try std.json.Stringify.valueAlloc(a, try exportOf(a, "sid", &try read(a, t.io, tmp.dir)), .{}));
}

test "a corrupt batch is marked incomplete, not skipped, and later batches still count" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
        try testTurn(&s, a, "one", "echo one", 0, "first", 10);
        try testTurn(&s, a, "two", "echo two", 0, "second", 20);
        try testTurn(&s, a, "three", "echo three", 0, "third", 30);
    }
    const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
    const corrupt = try a.dupe(u8, journal);
    const at = mem.find(u8, corrupt, "echo two").?;
    corrupt[at] = 'E';
    try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{{\"torn", .{corrupt}) });
    const sv = try read(a, t.io, tmp.dir);
    const e = try exportOf(a, "sid", &sv);
    try t.expect(!e.complete);
    try t.expectEqual(2, e.incomplete.len);
    try t.expectEqual(3, e.incomplete[0].line);
    try t.expectEqualStrings("RecordHashMismatch", e.incomplete[0].reason);
    try t.expectEqualStrings("Truncated", e.incomplete[1].reason);
    try t.expectEqual(3, e.commands.len);
    try t.expectEqualStrings("echo one", e.commands[0].command.?);
    try t.expect(e.commands[1].incomplete and e.commands[1].line == 3 and e.commands[1].command == null);
    try t.expectEqualStrings("echo three", e.commands[2].command.?);
    try t.expectEqualStrings("third", e.last_answer.?);
    const h = try handoffOf(a, "sid", &sv, .{ .launch_path = "/work", .start_head = 0, .stop_reason = .cancelled, .status = "cancelled", .effects_unknown = false, .limits_crossed = &.{}, .usage = .{ .own = .{}, .children_cost_microusd = null, .elapsed_ms = 1 } });
    try t.expect(!h.complete and h.commands[1].incomplete and h.incomplete.len == 2);
    try tmp.dir.createDir(t.io, "fail.json", .fromMode(0o700));
    if (writeHandoff(a, t.io, tmp.dir, "fail", h)) |_| return error.ExpectedWriteFailure else |_| {}
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "fail.md", .{}));
    const row = try summarize(a, "sid", &sv, null);
    try t.expect(!row.complete and row.last_activity_ms.? == 30);
}

test "a session directory without a journal is never removed" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "starting", .fromMode(0o700));
    try t.expectError(error.NoJournal, remove(t.io, tmp.dir, "starting"));
    (try tmp.dir.openDir(t.io, "starting", .{})).close(t.io);
}

test "prune takes only idle sessions with a valid id and a journal, judged under the lock" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "starting", .fromMode(0o700));
    for ([_][]const u8{ "backup.old", "idle", "resumed" }) |id| {
        const dir = try tmp.dir.createDirPathOpen(t.io, id, .{});
        defer dir.close(t.io);
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/"), .agent);
        defer s.close();
        try testTurn(&s, a, "x", "true", 0, "ok", 10);
        // Resumed after a listing that saw it idle.
        if (mem.eql(u8, id, "resumed")) try testTurn(&s, a, "y", "true", 0, "ok", 30);
    }
    for ([_][]const u8{ "starting", "backup.old", "idle", "resumed" }) |id|
        try t.expectEqual(mem.eql(u8, id, "idle"), try removeIdle(a, t.io, tmp.dir, id, 20));
    try t.expectError(error.FileNotFound, tmp.dir.openDir(t.io, "idle", .{}));
    for ([_][]const u8{ "starting", "backup.old", "resumed" }) |id| (try tmp.dir.openDir(t.io, id, .{})).close(t.io);
}

test "a session is complete exactly when recovery accepts it" {
    const Case = enum { intact, torn, duplicate, tip, epoch };
    for (std.enums.values(Case)) |case| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var ar = std.heap.ArenaAllocator.init(t.allocator);
        defer ar.deinit();
        const a = ar.allocator();
        {
            var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
            defer s.close();
            try testTurn(&s, a, "one", "echo one", 0, "first", 10);
            try testTurn(&s, a, "two", "echo two", 0, "second", 20);
        }
        const journal = try tmp.dir.readFileAlloc(t.io, "session.jsonl", a, .unlimited);
        const first = journal[0 .. mem.findScalar(u8, journal, '\n').? + 1];
        const meta = try tmp.dir.readFileAlloc(t.io, "meta.json", a, .unlimited);
        switch (case) {
            .intact => {},
            .torn => try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{{\"torn", .{journal}) }),
            .duplicate => try tmp.dir.writeFile(t.io, .{ .sub_path = "session.jsonl", .data = try a.print("{s}{s}", .{ first, journal }) }),
            .tip => {
                const moved = try mem.replaceOwned(u8, a, meta, "\"record_tip\":8", "\"record_tip\":9");
                try t.expect(!mem.eql(u8, moved, meta));
                try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = moved });
            },
            .epoch => {
                const key = "\"epoch\":";
                const at = mem.find(u8, meta, key).? + key.len;
                var end = at;
                while (std.ascii.isDigit(meta[end])) end += 1;
                const moved = try a.print("{s}18446744073709551615{s}", .{ meta[0..at], meta[end..] });
                try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = moved });
            },
        }
        const sv = try read(a, t.io, tmp.dir);
        const accepted = if (S.recover(t.allocator, t.io, tmp.dir, .{}, m.BlobHash.of("base"), try S.inspectIdentity(a, t.io, tmp.dir))) |r| blk: {
            var s = r;
            s.close();
            break :blk true;
        } else |_| false;
        try t.expectEqual(case == .intact or case == .torn, accepted);
        try t.expectEqual(accepted, (try exportOf(a, "sid", &sv)).complete);
    }
}

test "a session name is printable text with no space at either end" {
    try t.expect(validName("billing split"));
    try t.expect(validName("界界界界界界界界界界界界界界界界界界界界界"));
    try t.expect(validName(&@as([64]u8, @splat('x'))));
    try t.expect(validName("a"));
    for ([_][]const u8{ "", &@as([65]u8, @splat('x')), "tab\there", "bell\x07", "\xc2\x85next", "zero\u{200b}width", "bidi\u{202e}", "\xff\xfe", " lead", "trail ", " ", "\u{a0}nbsp", "wide\u{3000}" }) |name|
        try t.expect(!validName(name));
}

test "remove refuses an id that is not a plain session name" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", "..", "a/b", "../x", ".hidden" }) |id| try t.expectError(error.InvalidSession, remove(t.io, tmp.dir, id));
}

test "export reports an unreadable meta file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    {
        var s = try S.create(t.allocator, t.io, tmp.dir, .{}, testInit("/work"), .agent);
        defer s.close();
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "meta.json", .data = "{" });
    const json = try std.json.Stringify.valueAlloc(a, try exportOf(a, "sid", &try read(a, t.io, tmp.dir)), .{});
    try t.expect(mem.find(u8, json, "\"meta_error\":\"InvalidMeta\"") != null);
}

test "glance never parses a record that ends past the listing limit" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    {
        var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
        defer s.close();
        const big = try a.alloc(u8, 2 * head_bytes);
        @memset(big, 'x');
        try testTurn(&s, a, big, "make", 0, "ok", 10);
    }
    // Only the root fits the limit; the 2 MiB turn is left unread.
    const g = try glance(a, t.io, dir);
    try t.expectEqual(1, g.batches.len);
}

test "peekUpTo reads the journal only up to the head a listing saw" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const dir = try tmp.dir.createDirPathOpen(t.io, "sid", .{});
    defer dir.close(t.io);
    var s = try S.create(t.allocator, t.io, dir, .{}, testInit("/work"), .agent);
    defer s.close();
    try testTurn(&s, a, "first", "make", 0, "answer 1", 10);
    const head = @backingInt((try glance(a, t.io, dir)).meta.?.head);
    // The session goes on after the listing.
    try testTurn(&s, a, "second", "make", 0, "answer 2", 20);
    const sv = try peekUpTo(a, t.io, dir, head);
    try t.expectEqual(2, sv.batches.len);
    try t.expectEqual(head, @backingInt(sv.lineage[sv.lineage.len - 1].node.id));
    try t.expectEqual(sv.lineage.len + 4, (try peek(a, t.io, dir)).lineage.len);
}
