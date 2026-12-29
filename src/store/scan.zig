//! Read-only session walks, verifying streams and best-effort lineage scans.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const fs = @import("files.zig");
const log = @import("journal.zig");
const metadata = @import("metadata.zig");

/// A disappearing or inaccessible child is not a reason to stop the walk.
pub fn child(io: Io, parent: Io.Dir, name: []const u8, iterate: bool) !?Io.Dir {
    return parent.openDir(io, name, .{ .iterate = iterate, .follow_symlinks = false }) catch |err| return if (err == error.Canceled) err else null;
}

/// Walk an iterable sessions root. Names and directory handles are borrowed
/// only for ctx.visit(io, project, id, dir). Never descend through a link.
pub fn each(io: Io, base: Io.Dir, ctx: anytype) !void {
    var projects = base.iterate();
    while (try projects.next(io)) |p| {
        if (p.kind != .directory) continue;
        const project = try child(io, base, p.name, true) orelse continue;
        defer project.close(io);
        try eachIn(io, project, p.name, ctx);
    }
}

pub fn eachIn(io: Io, project: Io.Dir, name: []const u8, ctx: anytype) !void {
    var sessions = project.iterate();
    while (try sessions.next(io)) |entry| {
        if (entry.kind != .directory or !validId(entry.name)) continue;
        const dir = try child(io, project, entry.name, false) orelse continue;
        defer dir.close(io);
        try ctx.visit(io, name, entry.name, dir);
    }
}

/// Session directory names: the ids `--session-id` accepts.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
    return true;
}

/// A journal line that could not be verified, with its 1-based line number.
pub const Bad = struct { line: u64, reason: []const u8 };

pub const Batch = struct {
    line: u64,
    nodes: []const m.EventNode,
    hash: []const u8 = "",
    verified: bool,
    published: bool,
    turn_files: ?log.TurnFiles = null,
    turn_end: ?m.user_feedback.TurnEnd = null,
};

/// The verifiable part of a session. Every batch checks its own record hash; a bad
/// line is reported, never dropped silently, and later lines are still read.
pub const Salvage = struct {
    meta: ?metadata.Meta,
    meta_error: ?[]const u8 = null,
    read_error: ?anyerror = null,
    batches: []const Batch,
    /// Root to head through every parsed batch; unverified batches only link it.
    lineage: []const Step = &.{},
    /// Recovery would accept the session as it stands.
    complete: bool = false,
    bad: []const Bad,
    journal_mtime_ms: ?i64 = null,

    pub const Step = struct { batch: usize, node: *const m.EventNode };

    pub fn root(sv: *const Salvage) ?m.SessionInit {
        for (sv.batches) |b| if (b.verified) for (b.nodes) |*n| if (n.id == .root and n.kind == .session_init) return n.kind.session_init;
        return null;
    }

    pub fn forkedFrom(sv: *const Salvage) ?[]const u8 {
        const meta = sv.meta orelse return null;
        return (meta.fork orelse return null).session;
    }
};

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
    var sv: Salvage = .{ .meta = null, .batches = &.{}, .bad = &.{} };
    sv.meta = metadata.readMeta(a, io, dir) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        sv.meta_error = @errorName(err);
        sv.read_error = err;
        break :blk null;
    };
    var batches: std.ArrayList(Batch) = .empty;
    var bad: std.ArrayList(Bad) = .empty;
    if (fs.regular(io, dir, "session.jsonl")) |journal| {
        defer journal.close(io);
        sv.journal_mtime_ms = (try journal.stat(io)).mtime.toMilliseconds();
        try scan(a, io, journal, sv.meta, &batches, &bad, stop);
    } else |err| {
        sv.read_error = err;
        if (err != error.FileNotFound) try bad.append(a, .{ .line = 0, .reason = @errorName(err) });
    }
    sv.batches = batches.items;
    sv.bad = bad.items;
    return sv;
}

/// `peek` for a listing: meta and the journal only up to its first user
/// message in its first `head_bytes`, so a long session costs no more than a
/// short one. No lineage; activity past the head is the journal's mtime.
pub fn glance(a: A, io: Io, dir: Io.Dir) !Salvage {
    return salvage(a, io, dir, .{ .first_message = head_bytes });
}

pub const head_bytes = 1024 * 1024;

/// `ctx.record(nodes)` borrows each verified published batch until it returns.
/// Stop at corruption; skip an unterminated last line (a write in progress).
/// Keep foreground boundaries for duplicate annotations, and other boundaries
/// only when checking unpublished ancestors.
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
    const meta: ?metadata.Meta = metadata.readMeta(meta_ar.allocator(), io, dir) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.FileNotFound => null,
        else => if (policy == .published_only) return false else null,
    };
    if (policy == .published_only) if (meta) |md| if (md.fork) |f| {
        if (!try ctx.beginFork(f.session)) return true;
    };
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
    var lines: log.Lines = .{ .file = journal };
    defer lines.scratch.deinit(gpa);
    defer reads.bytes += lines.offset;
    var number: u64 = 1;
    while (lines.next(gpa, io) catch |err| return if (err == error.RecordTooLarge) false else err) |line| : (number += 1) {
        _ = rec.reset(.retain_capacity);
        var bad: std.ArrayList(Bad) = .empty;
        const b = try index.batch(rec.allocator(), number, line, &bad);
        if (bad.items.len != 0) return false;
        if (b.published) switch (policy) {
            .salvage => try ctx.record(b.nodes),
            .published_only => try ctx.record(b.nodes, b.hash),
        };
    }
    return true;
}

fn scan(a: A, io: Io, journal: Io.File, meta: ?metadata.Meta, batches: *std.ArrayList(Batch), bad: *std.ArrayList(Bad), stop: Stop) !void {
    var index: Index = .{ .a = a, .meta = meta, .batches = batches };
    var lines: log.Lines = .{ .file = journal };
    // The byte at the listing limit may be the terminating LF.
    if (stop == .first_message) lines.limit = stop.first_message + 1;
    var number: u64 = 1;
    while (true) : (number += 1) {
        const line = lines.next(a, io) catch |err| {
            if (err != error.RecordTooLarge) return err;
            if (!try lines.skip(io)) break;
            try bad.append(a, .{ .line = number, .reason = "RecordTooLarge" });
            continue;
        } orelse break;
        const b = try index.batch(a, number, line, bad);
        if (b.nodes.len != 0) try batches.append(a, b);
        switch (stop) {
            .end => {},
            .first_message => if (b.verified) for (b.nodes) |*n| {
                if (n.kind == .user_message and n.kind.user_message.shell == null) return;
            },
            .node => |id| for (b.nodes) |*n| {
                if (@backingInt(n.id) >= id) return;
            },
        }
    }
    if (lines.offset != lines.limit and lines.scratch.items.len != 0) try bad.append(a, .{ .line = number, .reason = "Truncated" });
}

const Index = struct {
    a: A,
    meta: ?metadata.Meta,
    batches: ?*std.ArrayList(Batch) = null,
    heads: std.AutoHashMapUnmanaged(m.NodeId, Slot) = .empty,

    const Slot = struct { batch: usize, end: log.BatchEnd };

    pub fn batchEnd(index: *const Index, id: m.NodeId) ?log.BatchEnd {
        return (index.heads.get(id) orelse return null).end;
    }

    fn batch(index: *Index, a: A, number: u64, line: []const u8, bad: *std.ArrayList(Bad)) !Batch {
        var out: Batch = .{ .line = number, .nodes = &.{}, .verified = false, .published = false };
        const r = log.Record.parse(a, line) catch |err| {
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
        } else if (r.turn_end) |te| {
            const slot = index.heads.getPtr(te.head).?;
            if (index.batches) |bs| bs.items[slot.batch].turn_end = te;
            slot.end.turn_ended = true;
        } else {
            const end = log.BatchEnd.init(r.nodes);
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
        if (@backingInt(parent) >= at) break; // Not a lineage.
        at = @backingInt(parent);
    }
    mem.reverse(Salvage.Step, steps.items);
    sv.lineage = steps.items;
}
