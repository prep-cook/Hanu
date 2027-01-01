//! Journal framing, checksums and turn annotations. Only newline-terminated records are complete.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const c = m.context;
const owner = @import("hanu_ownership");
const fs = @import("files.zig");
const archives = @import("archives.zig");
const metadata = @import("metadata.zig");
const Meta = metadata.Meta;

pub const max_record = 64 * 1024 * 1024;
pub const max_turn_end_bytes = 1024;
pub const TurnEnd = m.user_feedback.TurnEnd;
const zero_hash = m.BlobHash{ .digest = @splat(0) };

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

    pub fn encode(a: A, value: m.TurnFiles) ![]const u8 {
        const files = try a.alloc(File, value.files.len);
        // Project just the stored fields, never transient hunks.
        for (files, value.files) |*out, in| inline for (@typeInfo(File).@"struct".field_names) |key| {
            @field(out, key) = @field(in, key);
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
        const h = try digestOf(a, .{ .turn_files = f });
        return std.json.Stringify.valueAlloc(a, Record{ .hash = &h.hex(), .nodes = &.{}, .turn_files = f }, .{});
    }
};

pub fn digestOf(a: A, value: anytype) !m.BlobHash {
    const canon = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(canon);
    return m.BlobHash.of(canon);
}

pub fn encodeTurnEnd(a: A, te: TurnEnd) ![]const u8 {
    const h = try digestOf(a, .{ .turn_end = te });
    const line = try std.json.Stringify.valueAlloc(a, Record{ .hash = &h.hex(), .nodes = &.{}, .turn_end = te }, .{});
    errdefer a.free(line);
    if (line.len > max_turn_end_bytes) return error.RecordTooLarge;
    return line;
}

pub const Record = struct {
    hash: []const u8,
    nodes: []const m.EventNode,
    turn_files: ?TurnFiles = null,
    turn_end: ?TurnEnd = null,

    // Omit null annotation fields so existing `turn_files` and node records stay byte-identical.
    pub fn jsonStringify(r: Record, j: *std.json.Stringify) !void {
        try j.beginObject();
        try j.objectField("hash");
        try j.write(r.hash);
        try j.objectField("nodes");
        try j.write(r.nodes);
        if (r.turn_files) |f| {
            try j.objectField("turn_files");
            try j.write(f);
        }
        if (r.turn_end) |te| {
            try j.objectField("turn_end");
            try j.write(te);
        }
        try j.endObject();
    }

    pub fn parse(a: A, line: []const u8) !Record {
        return std.json.parseFromSliceLeaky(Record, a, line, .{ .allocate = .alloc_always });
    }

    pub fn verify(r: Record, a: A, bytes: usize, index: anytype) !void {
        if (r.turn_files != null and r.turn_end != null) return error.InvalidTurnEnd;
        const digest = if (r.turn_files) |f| blk: {
            if (r.nodes.len != 0) return error.InvalidTurnFiles;
            if (bytes > TurnFiles.max_bytes) return error.RecordTooLarge;
            try f.validate();
            break :blk try digestOf(a, .{ .turn_files = f });
        } else if (r.turn_end) |te| blk: {
            if (r.nodes.len != 0) return error.InvalidTurnEnd;
            if (bytes > max_turn_end_bytes) return error.RecordTooLarge;
            break :blk try digestOf(a, .{ .turn_end = te });
        } else blk: {
            if (r.nodes.len == 0) return error.EmptyBatch;
            break :blk try digestOf(a, r.nodes);
        };
        if (!mem.eql(u8, r.hash, &digest.hex())) return error.RecordHashMismatch;
        // Inventory, stats and forks share this framing check with recovery.
        for (r.nodes) |node| if (node.kind == .bash_handover) {
            if (r.nodes.len != 1 or node.parent_id == null) return error.InvalidBatch;
            try node.kind.bash_handover.validate();
        };
        if (r.turn_files) |f| {
            const end = try BatchEnd.published(index, f.head) orelse return error.InvalidTurnHead;
            if (f.head == .root or !end.foreground) return error.InvalidTurnHead;
            if (end.annotated) return error.DuplicateTurnFiles;
        }
        if (r.turn_end) |te| {
            const end = try BatchEnd.published(index, te.head) orelse return error.InvalidTurnHead;
            if (te.head == .root or !end.foreground) return error.InvalidTurnHead;
            if (end.turn_ended) return error.DuplicateTurnEnd;
        }
    }
};

/// Enough of a verified batch to check annotations without retaining its nodes.
pub const BatchEnd = struct {
    parent: ?m.NodeId,
    foreground: bool,
    annotated: bool = false,
    turn_ended: bool = false,

    pub fn init(nodes: []const m.EventNode) BatchEnd {
        const last = nodes[nodes.len - 1].kind;
        return .{ .parent = nodes[0].parent_id, .foreground = last == .model_turn or last == .tool_exec };
    }

    pub fn published(index: anytype, id: m.NodeId) !?BatchEnd {
        const end = index.batchEnd(id) orelse return null;
        // Inventory can still verify the journal when it cannot read meta.json.
        const md = @as(?Meta, index.meta) orelse return end;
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

/// A verified line: where it lies and the digest of all its bytes.
pub const Line = struct { at: u64, len: u32, digest: m.BlobHash };

/// `offset` counts physical reads (including read-ahead); the returned line
/// borrows scratch until the next call. At EOF scratch retains a torn tail.
pub const Lines = struct {
    file: Io.File,
    limit: u64 = std.math.maxInt(u64),
    offset: u64 = 0,
    buffer: [16 * 1024]u8 = undefined,
    rest: []const u8 = "",
    scratch: std.ArrayList(u8) = .empty,

    fn fill(it: *Lines, io: Io) !bool {
        if (it.rest.len != 0) return true;
        if (it.offset == it.limit) return false;
        const n = try it.file.readPositional(io, &.{it.buffer[0..@min(it.limit - it.offset, it.buffer.len)]}, it.offset);
        it.offset += n;
        it.rest = it.buffer[0..n];
        return n != 0;
    }

    pub fn next(it: *Lines, a: A, io: Io) !?[]const u8 {
        it.scratch.clearRetainingCapacity();
        while (try it.fill(io)) {
            const lf = mem.findScalar(u8, it.rest, '\n');
            const len = lf orelse it.rest.len;
            if (len > max_record - it.scratch.items.len) return error.RecordTooLarge;
            try it.scratch.appendSlice(a, it.rest[0..len]);
            it.rest = it.rest[len..];
            if (lf != null) {
                it.rest = it.rest[1..];
                return it.scratch.items;
            }
        }
        return null;
    }

    /// Only salvage continues beyond an oversized record. False for a torn one.
    pub fn skip(it: *Lines, io: Io) !bool {
        while (try it.fill(io)) {
            if (mem.findScalar(u8, it.rest, '\n')) |lf| {
                it.rest = it.rest[lf + 1 ..];
                return true;
            }
            it.rest = "";
        }
        return false;
    }
};

/// Bind the resident index to the owning Session. Replay, inspection and hot
/// fork verify the same batches; only exclusive recovery may repair the tail.
pub fn Replay(comptime Session: type) type {
    return struct {
        pub fn handles(a: A, io: Io, parent: Io.Dir, mode: enum { create, recover, inspect }) !Session {
            const dir = try parent.openDir(io, ".", .{ .iterate = true });
            errdefer dir.close(io);
            const log = if (mode == .create) try dir.createFile(io, "session.jsonl", .{
                .exclusive = true,
                .read = true,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .permissions = owner.private_file,
            }) else try dir.openFile(io, "session.jsonl", .{
                .mode = if (mode == .inspect) .read_only else .read_write,
                .lock = if (mode == .inspect) .none else .exclusive,
                .lock_nonblocking = true,
                .follow_symlinks = false,
            });
            errdefer log.close(io);
            // `create` accepts nothing that is already there, so undoing it removes only its own files.
            const dirs = [_][]const u8{ "blobs", "working" };
            var made: usize = 0;
            errdefer if (mode == .create) {
                for (dirs[0..made]) |path| dir.deleteDir(io, path) catch {};
                dir.deleteFile(io, "session.jsonl") catch {};
            };
            const opt = fs.create_dirs;
            if (mode == .create) {
                if (dir.statFile(io, "meta.json", .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
                for (dirs) |path| {
                    try dir.createDir(io, path, opt.permissions);
                    made += 1;
                }
            }
            const blobs = try dir.openDir(io, "blobs", opt.open_options);
            errdefer blobs.close(io);
            const working = try dir.openDir(io, "working", opt.open_options);
            errdefer working.close(io);
            if (mode == .create) try owner.syncDir(dir);
            return .{ .io = io, .gpa = a, .dir = dir, .journal = log, .blobs = blobs, .working = working, .meta_mem = .init(a) };
        }

        /// Read one published head for role, former private variables and model.
        pub fn inspectLaunch(a: A, arena: A, io: Io, dir: Io.Dir, role: ?m.Role) !struct {
            identity: metadata.Identity,
            head: m.NodeId,
            names: []const []const u8,
            last: ?m.ModelTurn.Selection,
        } {
            var s = try handles(a, io, dir, .inspect);
            defer s.close();
            const nodes = try publishedLineage(&s, role);
            const root = s.nodes.items[0].kind.session_init;
            const names = try mem.concat(arena, []const u8, &.{ root.key_names, s.meta.private_env });
            for (names) |*name| name.* = try arena.dupe(u8, name.*);
            var it = mem.reverseIterator(nodes);
            const last: ?m.ModelTurn.Selection = while (it.next()) |node| {
                if (node.kind != .model_turn) continue;
                const turn = node.kind.model_turn;
                break .{
                    .effort = turn.effort orelse break null,
                    .model = try arena.dupe(u8, turn.model),
                    .provider = if (turn.provider) |name| try arena.dupe(u8, name) else null,
                };
            } else null;
            return .{ .identity = try s.meta.identity(), .head = s.meta.head, .names = names, .last = last };
        }

        /// Recovery's checks of a stored session, without repairing anything.
        pub fn validate(s: *Session, a: A, tmp: A, meta: Meta) !struct {
            scan: Scan,
            excluded: []const m.NodeId,
            snap: c.WorkingSnapshot,
            epoch: m.Epoch,
        } {
            s.meta = meta;
            const scan = try scanJournal(s, a, null, null);
            if (s.nodes.items.len == 0) return error.MissingSessionInit;
            if (meta.record_tip) |tip| if (endIndex(s, tip) == null) return error.InvalidMeta;
            var excluded: std.ArrayList(m.NodeId) = .empty;
            for (meta.unpublished) |id| {
                if (endIndex(s, id) == null) return error.InvalidMeta;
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
                try checkPublished(s, br.head);
                if (mem.eql(u8, br.name, meta.branch)) {
                    if (meta.head != br.head) return error.InvalidHead;
                    selected = true;
                }
            }
            if (!selected) return error.InvalidHead;
            if (@backingInt(meta.epoch) == 0) return error.InvalidMeta;
            const epoch = try advance(meta.epoch);
            _ = try s.pendingIntents(tmp);
            try metadata.validatePending(s, tmp);
            const snap = try s.snapshot(tmp);
            if (!c.fitsPending(snap.bytes.len, meta.pending_bg.len)) return error.InvalidMeta;
            if (!snap.closed or !m.BlobHash.of(snap.bytes).eql(meta.context_hash)) return error.InvalidHead;
            return .{ .scan = scan, .excluded = excluded.items, .snap = snap, .epoch = epoch };
        }

        /// Succeeds exactly when recovery would accept the session, identity
        /// aside. Read-only and lock-free, like writeLog.
        pub fn verify(a: A, io: Io, dir: Io.Dir) !void {
            var s = try handles(a, io, dir, .inspect);
            defer s.close();
            const tmp = s.meta_mem.allocator();
            _ = try validate(&s, a, tmp, try metadata.readMeta(tmp, io, s.dir));
        }

        /// Copy one publication without taking the journal lock. The launcher owns the
        /// new directory until the frontend starts, including cleanup on failure.
        pub fn fork(a: A, io: Io, src: Io.Dir, sid: []const u8, dst: Io.Dir, failure: *archives.ForkFailure) !void {
            var ar = std.heap.ArenaAllocator.init(a);
            defer ar.deinit();
            var meta = try metadata.readMeta(ar.allocator(), io, src);
            if (meta.intents.len != 0 or meta.pending_bg.len != 0) return error.UnsettledEffects;

            var dest = try handles(a, io, dst, .create);
            defer dest.close();
            const original = meta;
            meta.fork = .{ .session = sid };
            meta.setGit(.{});
            var prepared = try metadata.PreparedMeta.init(&dest, meta);
            defer prepared.arena.deinit();
            try copyPrefix(&dest, src, original, failure, prepared.bytes.len);
            try prepared.install(&dest);
            try verify(a, io, dst);
        }

        // Release the source tree before verify loads the destination tree.
        fn copyPrefix(dest: *Session, src: Io.Dir, meta: Meta, failure: *archives.ForkFailure, meta_bytes: u64) !void {
            var source = try handles(dest.gpa, dest.io, src, .inspect);
            defer source.close();
            source.meta = meta;
            // Meta follows journal sync. Its record_tip, not the selected head or EOF,
            // fixes the stable prefix across all branches, including unpublished holes.
            _ = try scanJournal(&source, dest.gpa, meta.record_tip, dest.journal);
            if (meta.record_tip) |tip| if (endIndex(&source, tip) == null) return error.InvalidMeta;
            try dest.journal.sync(dest.io);
            const Archive = struct { path: []const u8, size: archives.Size };
            var files: std.ArrayList(Archive) = .empty;
            defer files.deinit(dest.gpa);
            var start: usize = 0;
            for (source.ends.items) |end| {
                const batch = source.nodes.items[start .. @backingInt(end) + 1];
                start += batch.len;
                for (batch) |node| if (node.kind == .user_message) for (node.kind.user_message.images) |image| try linkBlob(&source, dest, try .parse(image.blob));
                for (batch) |node| switch (node.kind) {
                    .model_turn => |turn| for (turn.opaque_blobs) |h| try linkBlob(&source, dest, h),
                    .context_edit => |edit| try linkBlob(&source, dest, edit.snapshot_blob),
                    .tool_exec, .user_message => if (node.kind.ran()) |tool| if (tool.spill_path) |path| if (meta.published(end)) try files.append(dest.gpa, .{
                        .path = path,
                        .size = if (tool.saved_bytes) |n| .{ .exact = n } else if (tool.log_incomplete) .{ .at_most = tool.total_bytes } else .{ .exact = tool.total_bytes },
                    }),
                    .background_result => |bg| if (bg.archive) |path| if (meta.published(end)) try files.append(dest.gpa, .{ .path = path, .size = .{ .exact = bg.saved_bytes } }),
                    else => {},
                };
            }
            // context_hash identifies a projection, not necessarily a stored blob.
            // Never read working/context.jsonl: it may already be a live draft.
            linkBlob(&source, dest, meta.context_hash) catch |err| {
                if (err != error.FileNotFound) return err;
                const snap = try source.snapshot(source.meta_mem.allocator());
                if (!(try dest.putBlob(snap.bytes)).eql(meta.context_hash)) return error.InvalidHead;
            };
            try owner.syncDir(dest.blobs);
            // Journal, metadata and actual blob copies are charged before any clone.
            try archives.reserve(dest.dir, meta_bytes, files.items.len + 3);
            for (files.items, 0..) |file, i| try archives.copyArchive(dest.io, source.dir, dest.dir, file.path, file.size, failure, files.items.len - i, meta_bytes);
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

        const Scan = struct { end: u64, good: u64 };

        fn scanJournal(s: *Session, a: A, until: ?m.NodeId, copy: ?Io.File) !Scan {
            var good: u64 = 0;
            // A complete line can still be rolled back until the writer finishes syncing.
            // Hold the directory lock only to pin EOF, not while copying history.
            const end = if (copy != null) blk: {
                const lock = try lockAnnotations(s, .shared);
                defer lock.unlock(s.io);
                break :blk try s.journal.length(s.io);
            } else std.math.maxInt(u64);
            var lines: Lines = .{ .file = s.journal, .limit = end };
            defer lines.scratch.deinit(a);
            var trailing = false;
            while (try lines.next(a, s.io)) |line| {
                var record = std.heap.ArenaAllocator.init(s.gpa);
                defer record.deinit();
                const r = Record.parse(record.allocator(), line) catch |err| {
                    // Beyond the pinned tip only recognizable annotations belong to the fork.
                    if (trailing and err != error.OutOfMemory) break;
                    return err;
                };
                if (trailing and r.nodes.len != 0) break;
                try ingest(s, &record, r, line, good);
                if (copy) |file| {
                    try file.writePositionalAll(s.io, line, good);
                    try file.writePositionalAll(s.io, "\n", good + line.len);
                }
                good += line.len + 1;
                if (until) |head| if (s.ends.items[s.ends.items.len - 1] == head) {
                    if (copy == null) break;
                    trailing = true;
                };
            }
            return .{ .end = lines.offset, .good = good };
        }

        /// Read exactly the lineage of the atomically published head without locking out a writer,
        /// repairing a tail, or touching the editable projection.
        pub fn writeLog(a: A, io: Io, dir: Io.Dir, w: *Io.Writer) !void {
            var s = try handles(a, io, dir, .inspect);
            defer s.close();
            for (try publishedLineage(&s, null)) |published| {
                var node = published.*;
                if (node.kind == .user_message) {
                    const images = try s.meta_mem.allocator().dupe(m.Image, node.kind.user_message.images);
                    for (images) |*image| image.blob = "";
                    node.kind.user_message.images = images;
                }
                try std.json.Stringify.value(node, .{}, w);
                try w.writeByte('\n');
            }
        }

        fn publishedLineage(s: *Session, role: ?m.Role) ![]const *const m.EventNode {
            const tmp = s.meta_mem.allocator();
            s.meta = try metadata.readMeta(tmp, s.io, s.dir);
            if (role) |expected| if ((try s.meta.identity()).role != expected) return error.RoleMismatch;
            _ = try scanJournal(s, s.gpa, s.meta.head, null);
            if (s.nodes.items.len == 0) return error.MissingSessionInit;
            try checkPublished(s, s.meta.head);
            return s.tree().lineage(tmp, s.meta.head);
        }

        pub fn advance(e: m.Epoch) !m.Epoch {
            return @fromBackingInt(@intCast(try std.math.add(u64, @backingInt(e), 1)));
        }

        fn endIndex(s: *const Session, id: m.NodeId) ?usize {
            return std.sort.binarySearch(m.NodeId, s.ends.items, id, metadata.orderId);
        }

        pub fn boundary(s: *const Session, id: m.NodeId) bool {
            return endIndex(s, id) != null and s.meta.published(id);
        }

        fn checkPublished(s: *const Session, head: m.NodeId) !void {
            _ = try BatchEnd.published(s, head) orelse return error.InvalidMeta;
        }

        pub fn batchEnd(s: *const Session, id: m.NodeId) ?BatchEnd {
            const i = endIndex(s, id) orelse return null;
            const start = if (i == 0) 0 else @backingInt(s.ends.items[i - 1]) + 1;
            var end = BatchEnd.init(s.nodes.items[start .. @backingInt(id) + 1]);
            end.annotated = s.turn_files.contains(id);
            end.turn_ended = s.turn_ends.contains(id);
            return end;
        }

        pub fn project(s: *const Session, a: A, candidate: m.EventTree, head: m.NodeId) !c.WorkingSnapshot {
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
            return project(s, a, s.tree(), s.meta.head);
        }

        const Edit = struct { before: []const u8, after: []const u8 };

        fn readChange(s: *const Session, a: A, node: *const m.EventNode) !Edit {
            if (node.kind != .context_edit) return error.InvalidEditBase;
            const edit = node.kind.context_edit;
            const prior = try project(s, a, s.tree(), node.parent_id.?);
            if (!prior.closed or !m.BlobHash.of(prior.bytes).eql(edit.prev_hash)) return error.InvalidEditBase;
            const after = try fs.readBlob(a, s.io, s.blobs, edit.snapshot_blob, c.max_bytes);
            _ = try c.validateEdit(a, after, prior.allowed, &.{}, null, prior.background, prior.images, null);
            return .{ .before = prior.bytes, .after = after };
        }

        /// The working file may already be a draft for another generation or branch.
        pub fn editSummary(s: *const Session, id: m.NodeId) !m.EditSummary {
            var ar = std.heap.ArenaAllocator.init(s.gpa);
            defer ar.deinit();
            const change = try readChange(s, ar.allocator(), try s.tree().get(id));
            return c.editSummary(s.gpa, change.before, change.after);
        }

        fn checkNodes(s: *Session, batch: []const m.EventNode) !void {
            if (batch.len == 0) return error.EmptyBatch;
            const pure = batch[0].kind == .background_result;
            if (pure and (batch.len > m.task.settlement_batch or s.meta.role != .advisor)) return error.InvalidBatch;
            const base = s.nodes.items.len - batch.len;
            // Only closed records enter ends. Thus a result's parent is already
            // closed, without re-serializing the entire lineage for every result.
            var pending: []const m.Call = &.{};
            var ordinal: usize = 0;
            for (batch, 0..) |n, i| {
                if ((n.kind == .background_result) != pure) return error.InvalidBatch;
                if (@backingInt(n.id) != base + i) return error.InvalidNode;
                _ = try s.tree().get(n.id);
                if (i > 0 and n.parent_id != batch[i - 1].id) return error.InvalidParent;
                if (i == 0 and n.parent_id != null and endIndex(s, n.parent_id.?) == null) return error.InvalidParent;
                if (n.kind == .session_init and batch.len != 1) return error.InvalidBatch;
                if (n.kind == .context_edit and i != 0) return error.InvalidBatch;
                if (pending.len != 0 and n.kind != .tool_exec) return error.UnclosedCalls;
                var ar = std.heap.ArenaAllocator.init(s.gpa);
                defer ar.deinit();
                switch (n.kind) {
                    .model_turn => |turn| {
                        if (turn.status == .completed) pending = turn.tool_calls;
                        if (turn.status == .interrupted) {
                            if (i + 1 != batch.len or m.isBlank(turn.assistant_text) or turn.tool_calls.len != 0 or
                                turn.opaque_blobs.len != 0 or turn.reasoning_summary.len != 0) return error.InvalidBatch;
                            for (batch[0..i]) |prev| if (prev.kind != .user_message) return error.InvalidBatch;
                        }
                    },
                    .bash_handover => |h| {
                        if (s.meta.role != .advisor) return error.InvalidBatch;
                        if ((try m.task.Id.parse(h.task_id)).epoch > @backingInt(s.meta.epoch)) return error.InvalidBackground;
                    },
                    .tool_exec => |tool| {
                        if (pending.len == 0 or !mem.eql(u8, pending[0].call_id, tool.call_id)) return error.UnmatchedOutput;
                        ordinal += 1;
                        if (tool.task_id) |task_id| {
                            const id = try m.task.Id.parse(task_id);
                            if (id.call != ordinal or id.op != m.task.handover_op) return error.InvalidBackground;
                            var walk = s.tree().ancestors(batch[0].parent_id orelse return error.InvalidBackground);
                            while (try walk.next()) |prev| {
                                if (prev.kind != .bash_handover) return error.InvalidBackground;
                                if (prev.kind.bash_handover.matches(tool)) {
                                    if (prev.kind.bash_handover.timeout_s != pending[0].args.timeout_s) return error.InvalidBackground;
                                    break;
                                }
                            } else return error.InvalidBackground;
                            if (!mem.eql(u8, pending[0].args.command, tool.command)) return error.InvalidBackground;
                        }
                        pending = pending[1..];
                    },
                    .context_edit => _ = try readChange(s, ar.allocator(), &n),
                    .background_result => |result| {
                        try result.validate();
                        const parent = batch[0].parent_id orelse return error.InvalidBatch;
                        const id = try m.task.Id.parse(result.id);
                        if (id.epoch > @backingInt(s.meta.epoch) or !s.history.validOrigin(parent, result.origin_head, id)) return error.InvalidBackground;
                        if (id.op == m.task.handover_op) {
                            const h = (try s.tree().get(result.origin_head)).kind.bash_handover;
                            if (!mem.eql(u8, result.branch_ref, &m.BlobHash.of(h.branch).hex()) or result.observed_bytes < h.total_bytes or result.status == .spawn_failed) return error.InvalidBackground;
                        }
                        if (i != 0 and !mem.eql(u8, batch[0].kind.background_result.branch_ref, result.branch_ref)) return error.InvalidBackground;
                        const entry = try s.history.settled.getOrPut(s.gpa, result.id);
                        if (entry.found_existing) return error.InvalidBackground;
                        entry.value_ptr.* = batch[batch.len - 1].id;
                    },
                    .user_message => |msg| {
                        if (i + 1 == batch.len) return error.OpenTurn;
                        if (msg.shell) |tool| if (msg.text.len != 0 or tool.next_shell != null or tool.task_id != null) return error.InvalidBatch;
                        for (msg.images) |image| if (msg.source == .steer or image.bytes > m.Image.max_bytes) return error.InvalidBatch;
                        _ = m.Image.fit(m.Image.max_replay, msg.images) catch return error.InvalidBatch;
                    },
                    .session_init => {},
                }
            }
            if (pending.len != 0) return error.UnclosedCalls;
        }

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

        pub fn hasTurnEnd(s: *const Session, head: m.NodeId) bool {
            return s.turn_ends.contains(head);
        }

        pub fn turnEnd(s: *const Session, head: m.NodeId) ?TurnEnd {
            return s.turn_ends.get(head);
        }

        pub fn ingest(s: *Session, record: *std.heap.ArenaAllocator, r: Record, line: []const u8, at: u64) !void {
            try r.verify(s.gpa, line.len, s);
            if (r.turn_files) |f| return s.turn_files.put(s.gpa, f.head, .{ .at = at, .len = @intCast(line.len), .digest = .of(line) });
            if (r.turn_end) |te| return s.turn_ends.put(s.gpa, te.head, te);
            // Only node batches lend strings to the session tree.
            try s.resident.append(s.gpa, record.state);
            record.state = .init;
            try s.nodes.appendSlice(s.gpa, r.nodes);
            try checkNodes(s, r.nodes);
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
            const lock = try lockAnnotations(s, .exclusive);
            defer lock.unlock(s.io);
            const offset = try s.journal.length(s.io);
            try ingest(s, &ar, try Record.parse(ar.allocator(), line), line, offset);
            writeLine(s, line, offset) catch |err| {
                repairTail(s, offset) catch {
                    s.usable = false;
                    // A failed truncate can leave the entire line, including its newline.
                    if ((s.journal.length(s.io) catch return err) == offset + line.len + 1) return err;
                };
                _ = s.turn_files.remove(value.head);
                return err;
            };
        }

        /// Append one checksummed `turn_end` annotation for a published foreground head.
        /// A failed annotation never rolls back the already published turn.
        pub fn appendTurnEnd(s: *Session, value: TurnEnd) !void {
            if (!s.usable) return error.ReopenRequired;
            var ar = std.heap.ArenaAllocator.init(s.gpa);
            defer ar.deinit();
            const line = try encodeTurnEnd(ar.allocator(), value);
            const lock = try lockAnnotations(s, .exclusive);
            defer lock.unlock(s.io);
            const offset = try s.journal.length(s.io);
            try ingest(s, &ar, try Record.parse(ar.allocator(), line), line, offset);
            writeLine(s, line, offset) catch |err| {
                repairTail(s, offset) catch {
                    s.usable = false;
                    // A failed truncate can leave the entire line, including its newline.
                    if ((s.journal.length(s.io) catch return err) == offset + line.len + 1) return err;
                };
                _ = s.turn_ends.remove(value.head);
                return err;
            };
        }

        pub fn repairTail(s: *Session, offset: u64) !void {
            try s.journal.setLength(s.io, offset);
            try s.journal.sync(s.io);
        }

        pub fn writeLine(s: *Session, line: []const u8, offset: u64) !void {
            try s.journal.writePositionalAll(s.io, line, offset);
            try s.journal.writePositionalAll(s.io, "\n", offset + line.len);
            try s.journal.sync(s.io);
        }
    };
}
