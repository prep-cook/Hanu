//! Append-only feedback logs, write-once route reverse map, lock-free queries
//! and redacted explicit export.
//!
//! Layout under `<data_root>`:
//! - `feedback/<stem>.jsonl`          active segment (`0600`)
//! - `feedback/<stem>.NNNNNN.jsonl`   rotated segments (`0600`, 1-based 6-digit seq)
//! - `feedback/<stem>.lock`           dedicated writer lock (`0600`, never rotated/unlinked)
//! - `models/<route_key>/route.json`  write-once `RouteDescriptor` (`0600`)
//!
//! All directories created by this module use mode `0700`; all files use `0600`.
//! Open descriptors are verified via `hanu_ownership` (owned by effective UID,
//! single hard link, regular file, no symlink following).

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const owner = @import("hanu_ownership");
const fs = @import("files.zig");
const journal = @import("journal.zig");
const scan = @import("scan.zig");

pub const uf = m.user_feedback;
pub const global_stem = "_global";
pub const max_route_bytes = 16 * 1024;
pub const redaction_marker = "[REDACTED]";

pub fn validProjectKey(key: []const u8) bool {
    return m.model_profile.validHash(key);
}

pub fn validRouteKey(key: []const u8) bool {
    return validProjectKey(key);
}

pub fn validStem(stem: []const u8) bool {
    return mem.eql(u8, stem, global_stem) or validProjectKey(stem);
}

/// Open `<data_root>` (creating missing path components with `0700` when `create` is true).
pub fn openDataRoot(io: Io, path: []const u8, create: bool) !Io.Dir {
    if (create) {
        return Io.Dir.cwd().createDirPathOpen(io, path, fs.create_dirs);
    }
    return Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
}

fn verifyDirFd(io: Io, dir: Io.Dir, ost: ?owner.Stat) !void {
    const st = ost orelse return error.UnsafeDirectory;
    if (st.uid != owner.euid()) return error.UnsafeDirectory;
    if ((st.mode & 0o077) != 0) return error.UnsafeDirectory;
    const fst = dir.stat(io) catch return error.UnsafeDirectory;
    if (fst.kind != .directory) return error.UnsafeDirectory;
    if ((fst.permissions.toMode() & 0o077) != 0) return error.UnsafeDirectory;
}

fn verifyFileFd(io: Io, file: Io.File, ost: ?owner.Stat) !void {
    const st = ost orelse return error.UnsafeFile;
    if (st.uid != owner.euid()) return error.UnsafeFile;
    if ((st.mode & 0o7777) != owner.private_file.toMode()) return error.UnsafeFile;
    const fst = file.stat(io) catch return error.UnsafeFile;
    if (fst.kind != .file or fst.nlink != 1) return error.UnsafeFile;
    if ((fst.permissions.toMode() & 0o7777) != owner.private_file.toMode()) return error.UnsafeFile;
}

pub fn openPrivateDir(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
    const dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.SymLinkLoop, error.NotDir => return error.UnsafeDirectory,
        error.AccessDenied, error.PermissionDenied, error.NameTooLong, error.Canceled => return err,
        else => return error.UnsafeDirectory,
    };
    errdefer dir.close(io);
    try verifyDirFd(io, dir, owner.stat(dir.handle));
    return dir;
}

pub fn createPrivateDirIfMissing(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
    var created = true;
    parent.createDir(io, name, owner.private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => created = false,
        else => return err,
    };
    const dir = try openPrivateDir(io, parent, name);
    errdefer dir.close(io);
    if (created) {
        const sync_parent = try parent.openDir(io, ".", .{ .iterate = true });
        defer sync_parent.close(io);
        try owner.syncDir(sync_parent);
    }
    return dir;
}

pub fn openPrivateFd(io: Io, dir: Io.Dir, name: []const u8, mode: enum { read, write, create }) !Io.File {
    const create = mode == .create;
    const flags: posix.O = .{
        .ACCMODE = if (mode == .read) .RDONLY else .RDWR,
        .CREAT = create,
        .EXCL = create,
        .NOFOLLOW = true,
        .NONBLOCK = !create,
        .CLOEXEC = true,
    };
    const fd = posix.openat(dir.handle, name, flags, if (create) owner.private_file.toMode() else 0) catch |err| switch (err) {
        error.FileNotFound => return if (create) error.OpenFailed else err,
        error.PathAlreadyExists => return if (create) err else error.OpenFailed,
        error.NameTooLong, error.AccessDenied, error.PermissionDenied => return err,
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.UnsafeFile,
        else => return error.OpenFailed,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = mode == .read } };
    errdefer file.close(io);
    try verifyFileFd(io, file, owner.stat(fd));
    if (create) try owner.syncDir(dir);
    return file;
}

/// Retry once if rotation wins the race between exclusive creation and open.
fn openForAppend(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    for (0..2) |_| {
        return openPrivateFd(io, dir, name, .create) catch |err| switch (err) {
            error.PathAlreadyExists => openPrivateFd(io, dir, name, .write) catch |open_err| switch (open_err) {
                error.FileNotFound => continue,
                else => return open_err,
            },
            else => return err,
        };
    }
    return error.OpenFailed;
}

/// Store-internal lock on a permanent private file. Recheck metadata after waiting.
pub fn lockPrivate(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const file = try openForAppend(io, dir, name);
    errdefer file.close(io);
    try file.lock(io, .exclusive);
    errdefer file.unlock(io);
    try verifyFileFd(io, file, owner.stat(file.handle));
    return file;
}

/// Receipt returned only after `file.sync()` (or idempotent duplicate match).
pub const Receipt = struct {
    saved: bool = true,
    deduplicated: bool = false,
    binding: ?uf.BindState = null,
    ts_ms: i64 = 0,
};

fn receiptFor(payload: uf.Payload, deduplicated: bool) Receipt {
    return .{
        .saved = true,
        .deduplicated = deduplicated,
        .binding = switch (payload) {
            .feedback => |fb| fb.binding,
            .bind => |b| switch (b.status) {
                .bound => .bound,
                .unbound => .unbound,
            },
            .resolution => null,
        },
        .ts_ms = payload.tsMs(),
    };
}

pub const SegmentInfo = struct {
    name: []const u8,
    /// `null` for the active `<stem>.jsonl` segment; 1-based sequence for rotated `<stem>.NNNNNN.jsonl`.
    seq: ?u64,

    fn older(_: void, x: SegmentInfo, y: SegmentInfo) bool {
        const xs = x.seq orelse std.math.maxInt(u64);
        const ys = y.seq orelse std.math.maxInt(u64);
        if (xs != ys) return xs < ys;
        return mem.lessThan(u8, x.name, y.name);
    }
};

/// Parse `<stem>.jsonl` (returns `seq = null`) or `<stem>.NNNNNN.jsonl` (`seq >= 1`).
fn parseSegmentForStem(stem: []const u8, filename: []const u8) ?SegmentInfo {
    if (!mem.endsWith(u8, filename, ".jsonl")) return null;
    const base = filename[0 .. filename.len - ".jsonl".len];
    if (mem.eql(u8, base, stem)) return .{ .name = filename, .seq = null };
    if (!mem.startsWith(u8, base, stem)) return null;
    if (base.len <= stem.len + 1 or base[stem.len] != '.') return null;
    const digits = base[stem.len + 1 ..];
    if (digits.len < 6) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    const seq = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
    if (seq == 0) return null;
    if (digits.len > 6 and digits[0] == '0') return null;
    return .{ .name = filename, .seq = seq };
}

/// Extract stem from any `<stem>.jsonl` or `<stem>.NNNNNN.jsonl` entry name.
fn parseStemFromSegment(filename: []const u8) ?[]const u8 {
    if (!mem.endsWith(u8, filename, ".jsonl")) return null;
    const base = filename[0 .. filename.len - ".jsonl".len];
    if (validStem(base)) return base;
    const dot = mem.findScalarLast(u8, base, '.') orelse return null;
    const stem = base[0..dot];
    if (!validStem(stem)) return null;
    if (parseSegmentForStem(stem, filename) == null) return null;
    return stem;
}

pub fn listSegmentsForStem(a: A, io: Io, fb_dir: Io.Dir, stem: []const u8) ![]SegmentInfo {
    var list: std.ArrayList(SegmentInfo) = .empty;
    var it = fb_dir.iterate();
    while (try it.next(io)) |entry| {
        const parsed = parseSegmentForStem(stem, entry.name) orelse continue;
        try list.append(a, .{
            .name = try a.dupe(u8, entry.name),
            .seq = parsed.seq,
        });
    }
    mem.sort(SegmentInfo, list.items, {}, SegmentInfo.older);
    return list.items;
}

fn listStems(a: A, io: Io, fb_dir: Io.Dir) ![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    var it = fb_dir.iterate();
    while (try it.next(io)) |entry| {
        const stem = parseStemFromSegment(entry.name) orelse continue;
        if (seen.contains(stem)) continue;
        const duped = try a.dupe(u8, stem);
        try seen.put(a, duped, {});
        try out.append(a, duped);
    }
    mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
}

fn writeRecordLine(io: Io, file: Io.File, line: []const u8, offset: u64) !void {
    try file.writePositionalAll(io, line, offset);
    try file.writePositionalAll(io, "\n", offset + line.len);
    try file.sync(io);
}

/// Only a torn EOF may be repaired on the active log. Rotated logs are
/// immutable: salvage later IDs after a corrupt record, but never repair them.
fn scanForAppend(gpa: A, io: Io, file: Io.File, kind: enum { active, rotated }, payload: uf.Payload, duplicate: *?Receipt) !u64 {
    var lines: journal.Lines = .{ .file = file };
    defer lines.scratch.deinit(gpa);
    var rec = std.heap.ArenaAllocator.init(gpa);
    defer rec.deinit();
    var good: u64 = 0;
    while (true) {
        _ = rec.reset(.retain_capacity);
        const raw = lines.next(gpa, io) catch |err| switch (err) {
            error.RecordTooLarge => {
                if (!try lines.skip(io)) break;
                if (kind == .active) return error.CorruptFeedbackLog;
                continue;
            },
            else => return err,
        } orelse break;
        const env = uf.Envelope.decode(rec.allocator(), raw) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (kind == .active) return error.CorruptFeedbackLog;
            continue;
        };
        good += raw.len + 1;
        if (!mem.eql(u8, env.payload.id(), payload.id())) continue;
        if (!uf.eqlPayload(env.payload, payload)) return error.ConflictingSubmissionId;
        // Keep only the original scalar receipt across scratch resets.
        if (duplicate.* == null) duplicate.* = receiptFor(env.payload, true);
    }
    return good;
}

fn appendPayload(gpa: A, io: Io, data_root: Io.Dir, stem: []const u8, payload: uf.Payload, max_seg_bytes: u64) !Receipt {
    if (!validStem(stem)) return error.InvalidStem;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const tmp = ar.allocator();

    // Validate & encode before touching disk or taking any lock.
    const line = try uf.Envelope.encode(tmp, payload);

    const fb_dir = try createPrivateDirIfMissing(io, data_root, "feedback");
    defer fb_dir.close(io);

    var check: FeedbackCheck = .{ .payload = payload };
    try appendSegmented(gpa, tmp, io, fb_dir, stem, line, max_seg_bytes, &check);
    return check.duplicate orelse receiptFor(payload, false);
}

const FeedbackCheck = struct {
    payload: uf.Payload,
    duplicate: ?Receipt = null,

    pub fn scanFile(self: *FeedbackCheck, gpa: A, io: Io, file: Io.File, active: bool) !u64 {
        return scanForAppend(gpa, io, file, if (active) .active else .rotated, self.payload, &self.duplicate);
    }
};

/// Store-internal JSONL publication. The schema-specific scan validates records,
/// detects duplicates and returns the byte length of the last complete prefix.
pub fn appendSegmented(gpa: A, tmp: A, io: Io, fb_dir: Io.Dir, stem: []const u8, line: []const u8, max_seg_bytes: u64, check: anytype) !void {
    const lock_file = try lockPrivate(io, fb_dir, try tmp.print("{s}.lock", .{stem}));
    defer lock_file.close(io);
    defer lock_file.unlock(io);

    const segments = try listSegmentsForStem(tmp, io, fb_dir, stem);
    const active_name = try std.fmt.allocPrint(tmp, "{s}.jsonl", .{stem});
    var active_file = try openForAppend(io, fb_dir, active_name);
    var active_open = true;
    defer if (active_open) active_file.close(io);

    var good = try check.scanFile(gpa, io, active_file, true);
    var max_seq: u64 = 0;
    for (segments) |seg| {
        max_seq = @max(max_seq, seg.seq orelse continue);
        const rot = try openPrivateFd(io, fb_dir, seg.name, .read);
        defer rot.close(io);
        _ = try check.scanFile(gpa, io, rot, false);
    }

    // Repair torn EOF tail on the active segment under lock before returning or appending.
    const file_len = try active_file.length(io);
    if (file_len > good) {
        try active_file.setLength(io, good);
        try active_file.sync(io);
    }

    if (check.duplicate != null) return;

    // Rotate active segment when `good > 0` and adding this record would exceed `max_seg_bytes`.
    if (good > 0 and good + line.len + 1 > max_seg_bytes) {
        const next_seq = try std.math.add(u64, max_seq, 1);
        const rotated_name = try std.fmt.allocPrint(tmp, "{s}.{d:0>6}.jsonl", .{ stem, next_seq });
        if (fb_dir.statFile(io, rotated_name, .{ .follow_symlinks = false })) |_| {
            return error.UnsafeFile;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try fb_dir.rename(active_name, fb_dir, rotated_name, io);
        try owner.syncDir(fb_dir);
        active_file.close(io);
        active_open = false;
        active_file = try openPrivateFd(io, fb_dir, active_name, .create);
        active_open = true;
        good = 0;
    }

    // Append `line + "\n"` and sync; roll back on write/sync failure so `saved` is reported only post-sync.
    writeRecordLine(io, active_file, line, good) catch |err| {
        active_file.setLength(io, good) catch {};
        active_file.sync(io) catch {};
        return err;
    };
}

pub fn appendFeedback(gpa: A, io: Io, data_root: Io.Dir, stem: []const u8, record: uf.FeedbackRecord) !Receipt {
    return appendPayload(gpa, io, data_root, stem, .{ .feedback = record }, uf.max_segment_bytes);
}

pub fn appendBind(gpa: A, io: Io, data_root: Io.Dir, stem: []const u8, record: uf.BindRecord) !Receipt {
    return appendPayload(gpa, io, data_root, stem, .{ .bind = record }, uf.max_segment_bytes);
}

pub fn appendResolution(gpa: A, io: Io, data_root: Io.Dir, stem: []const u8, record: uf.ResolutionRecord) !Receipt {
    return appendPayload(gpa, io, data_root, stem, .{ .resolution = record }, uf.max_segment_bytes);
}

/// Write-once persistence of `models/<route_key>/route.json` (`0700` dirs, `0600` file,
/// ownership-checked). Tolerates benign `PathAlreadyExists` races.
pub fn ensureRoute(gpa: A, io: Io, data_root: Io.Dir, descriptor: uf.RouteDescriptor) !void {
    if (!validRouteKey(descriptor.route_key)) return error.InvalidRouteKey;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const tmp = ar.allocator();
    try descriptor.verify(tmp);

    const models_dir = try createPrivateDirIfMissing(io, data_root, "models");
    defer models_dir.close(io);
    const route_dir = try createPrivateDirIfMissing(io, models_dir, descriptor.route_key);
    defer route_dir.close(io);

    if (openPrivateFd(io, route_dir, "route.json", .read)) |existing| {
        existing.close(io);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const bytes = try std.json.Stringify.valueAlloc(tmp, descriptor, .{});
    if (bytes.len > max_route_bytes) return error.RecordTooLarge;
    fs.create(io, route_dir, "route.json", bytes) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const winner = try openPrivateFd(io, route_dir, "route.json", .read);
            winner.close(io);
            return;
        },
        else => return err,
    };
}

/// Read and verify `models/<route_key>/route.json`, or return `null` if absent.
/// Decoded strings live in `a` (pass an arena).
pub fn readRoute(a: A, io: Io, data_root: Io.Dir, route_key: []const u8) !?uf.RouteDescriptor {
    if (!validRouteKey(route_key)) return error.InvalidRouteKey;
    const models_dir = openPrivateDir(io, data_root, "models") catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer models_dir.close(io);
    const route_dir = openPrivateDir(io, models_dir, route_key) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer route_dir.close(io);
    const file = openPrivateFd(io, route_dir, "route.json", .read) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const bytes = try fs.readPrivate(a, io, file, 2, max_route_bytes);
    const desc = std.json.parseFromSliceLeaky(uf.RouteDescriptor, a, bytes, .{ .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidRouteDescriptor;
    };
    if (!mem.eql(u8, desc.route_key, route_key)) return error.InvalidRouteDescriptor;
    try desc.verify(a);
    return desc;
}

pub const Scope = union(enum) {
    /// One specific log stem (`<project_key>` 64-hex or `"_global"`).
    stem: []const u8,
    /// All stems present under `feedback/`.
    all,
};

pub const QueryOptions = struct {
    scope: Scope,
    since_ms: ?i64 = null,
    open_only: bool = false,

    fn includes(opts: QueryOptions, fe: uf.FoldedEntry) bool {
        if (opts.since_ms) |since| if (fe.feedback.ts_ms < since) return false;
        return !opts.open_only or fe.isOpen();
    }
};

/// Resolve a CLI target from a read-only inventory snapshot. Prefer the selected
/// branch, then try other published branches for an explicit off-lineage prompt.
pub fn resolvePublishedTarget(a: A, sv: *const scan.Salvage, project_key: []const u8, sid: []const u8, node_id: ?u64) !uf.Target {
    const md = sv.meta orelse return error.TargetNotFound;
    var cursor: m.episode.TaskCursor = .{};
    var i = sv.lineage.len;
    while (i != 0) {
        i -= 1;
        const step = sv.lineage[i];
        const batch = sv.batches[step.batch];
        if (!batch.verified or !batch.published) continue;
        const end = cursor.visit(step.node, batch.turn_end);
        if (node_id != @backingInt(step.node.id) and !(node_id == null and end != null)) continue;
        var target = try uf.Target.fromNode(step.node, project_key, sid);
        target.end_node = end;
        return target;
    }

    const nid = node_id orelse return error.NoPublishedTask;
    var published: std.AutoHashMapUnmanaged(u64, scan.Salvage.Step) = .empty;
    defer published.deinit(a);
    for (sv.batches, 0..) |batch, idx| {
        if (!batch.verified or !batch.published) continue;
        for (batch.nodes) |*node| {
            _ = try published.getOrPutValue(a, @backingInt(node.id), .{ .batch = idx, .node = node });
        }
    }
    const start = published.get(nid) orelse return error.TargetNotFound;
    var target = try uf.Target.fromNode(start.node, project_key, sid);
    if (target.type != .episode) return target;
    for (md.branches) |branch| {
        cursor = .{};
        var id = @backingInt(branch.head);
        while (published.get(id)) |step| {
            const end = cursor.visit(step.node, sv.batches[step.batch].turn_end);
            if (id == nid) {
                target.end_node = end.?;
                return target;
            }
            const pid = step.node.parent_id orelse break;
            if (@backingInt(pid) >= id or @backingInt(pid) < nid) break;
            id = @backingInt(pid);
        }
    }
    return target;
}

pub const Provenance = struct {
    model: ?[]const u8 = null,
    route_key: ?[]const u8 = null,
    served_model: ?[]const u8 = null,
    system_fingerprint: ?[]const u8 = null,
    effective_prompt_hash: ?[]const u8 = null,
    profile_hash: ?[]const u8 = null,
    run_purpose: ?m.RunPurpose = null,
    effort: ?m.Effort = null,
    mixed_models: bool = false,
    route: ?uf.RouteDescriptor = null,

    pub fn isEmpty(p: Provenance) bool {
        return p.model == null and
            p.route_key == null and
            p.served_model == null and
            p.system_fingerprint == null and
            p.effective_prompt_hash == null and
            p.profile_hash == null and
            p.run_purpose == null and
            p.effort == null and
            !p.mixed_models and
            p.route == null;
    }

    pub fn jsonStringify(p: Provenance, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(Provenance).@"struct".field_names) |name| {
            const field = @field(p, name);
            if (comptime mem.eql(u8, name, "mixed_models")) {
                if (field) {
                    try j.objectField(name);
                    try j.write(true);
                }
            } else if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
                try j.objectField(name);
                try j.write(field);
            }
        }
        try j.endObject();
    }
};

pub const EntryView = struct {
    stem: []const u8,
    folded: uf.FoldedEntry,
    /// Effective binding state after verifying session/node/call_id evidence.
    binding: uf.BindState,
    provenance: Provenance = .{},
};

pub const QueryResult = struct {
    entries: []const EntryView,
    skipped_corrupt: usize = 0,
};

pub const ShowResult = struct {
    stem: []const u8,
    entry: EntryView,
    skipped_corrupt: usize = 0,
};

const CachedSession = struct {
    present: bool,
    salvage: scan.Salvage = .{ .meta = null, .batches = &.{}, .bad = &.{} },
    nodes: std.AutoHashMapUnmanaged(u64, *const m.EventNode) = .empty,
};

pub const RouteCache = struct {
    a: A,
    io: Io,
    data_root: Io.Dir,
    map: std.StringHashMapUnmanaged(?uf.RouteDescriptor) = .empty,

    pub fn get(rc: *RouteCache, route_key: []const u8) !?uf.RouteDescriptor {
        if (!validRouteKey(route_key)) return null;
        if (rc.map.get(route_key)) |hit| return hit;
        const desc = readRoute(rc.a, rc.io, rc.data_root, route_key) catch |err| switch (err) {
            error.InvalidRouteDescriptor, error.UnsupportedSchemaVersion => null,
            else => return err,
        };
        try rc.map.put(rc.a, try rc.a.dupe(u8, route_key), desc);
        return desc;
    }
};

const SessionCache = struct {
    a: A,
    io: Io,
    data_root: Io.Dir,
    sessions_dir: ?Io.Dir = null,
    sessions_checked: bool = false,
    map: std.StringHashMapUnmanaged(CachedSession) = .empty,
    routes: *RouteCache,

    fn deinit(sc: *SessionCache) void {
        if (sc.sessions_dir) |d| d.close(sc.io);
    }

    fn openSessions(sc: *SessionCache) ?Io.Dir {
        if (!sc.sessions_checked) {
            sc.sessions_checked = true;
            sc.sessions_dir = sc.data_root.openDir(sc.io, "sessions", .{ .iterate = false, .follow_symlinks = false }) catch null;
        }
        return sc.sessions_dir;
    }

    fn get(sc: *SessionCache, project_key: []const u8, sid: []const u8) !*const CachedSession {
        const cache_key = try std.fmt.allocPrint(sc.a, "{s}/{s}", .{ project_key, sid });
        if (sc.map.getPtr(cache_key)) |hit| return hit;

        var entry: CachedSession = .{ .present = false };
        if (validProjectKey(project_key) and scan.validId(sid)) {
            if (sc.openSessions()) |sessions| {
                if (sessions.openDir(sc.io, project_key, .{ .iterate = false, .follow_symlinks = false })) |pdir| {
                    defer pdir.close(sc.io);
                    if (pdir.openDir(sc.io, sid, .{ .iterate = false, .follow_symlinks = false })) |sdir| {
                        defer sdir.close(sc.io);
                        const sv = try scan.peek(sc.a, sc.io, sdir);
                        // Salvage without meta can supply redaction keys, not publication evidence.
                        entry.salvage = sv;
                        if (sv.meta != null) {
                            for (sv.batches) |b| {
                                if (!b.verified or !b.published) continue;
                                for (b.nodes) |*n| {
                                    _ = try entry.nodes.getOrPutValue(sc.a, @backingInt(n.id), n);
                                }
                            }
                            entry.present = entry.nodes.count() != 0;
                        }
                    } else |_| {}
                } else |_| {}
            }
        }
        const gop = try sc.map.getOrPut(sc.a, cache_key);
        gop.value_ptr.* = entry;
        return gop.value_ptr;
    }
};

fn provenanceFromTurns(turns: []const m.ModelTurn) Provenance {
    if (turns.len == 0) return .{};
    const cfg = m.episode.summarizeTurns(turns);
    return .{
        .model = cfg.model,
        .route_key = cfg.route_key,
        .served_model = cfg.served_model,
        .system_fingerprint = cfg.system_fingerprint,
        .effective_prompt_hash = cfg.effective_prompt_hash,
        .profile_hash = cfg.profile_hash,
        .run_purpose = if (cfg.mixed_run_purpose) null else turns[0].run_purpose,
        .effort = cfg.effort,
        .mixed_models = cfg.mixed_models,
    };
}

const EvidenceOutcome = struct {
    binding: uf.BindState,
    provenance: Provenance = .{},
};

fn resolveEvidence(tmp: A, sc: *SessionCache, stem: []const u8, entry: uf.FoldedEntry) !EvidenceOutcome {
    if (entry.binding != .bound) return .{ .binding = entry.binding };
    const tgt = entry.target;

    if (tgt.type == .host and tgt.session_id == null) {
        return .{ .binding = .bound };
    }

    const sid = tgt.session_id orelse return .{ .binding = .missing_evidence };
    const pkey = tgt.project_key orelse (if (validProjectKey(stem)) stem else return .{ .binding = .missing_evidence });
    const cached = try sc.get(pkey, sid);
    if (!cached.present) return .{ .binding = .missing_evidence };

    var prov: Provenance = .{};
    switch (tgt.type) {
        .host => {},
        .session => {
            var turns: std.ArrayList(m.ModelTurn) = .empty;
            if (cached.salvage.lineage.len != 0) {
                for (cached.salvage.lineage) |step| {
                    const batch = cached.salvage.batches[step.batch];
                    if (!batch.verified or !batch.published) continue;
                    if (step.node.kind == .model_turn) try turns.append(tmp, step.node.kind.model_turn);
                }
            } else {
                for (cached.salvage.batches) |b| {
                    if (!b.verified or !b.published) continue;
                    for (b.nodes) |n| if (n.kind == .model_turn) try turns.append(tmp, n.kind.model_turn);
                }
            }
            prov = provenanceFromTurns(turns.items);
        },
        .model_turn => {
            const nid = tgt.node_id orelse return .{ .binding = .missing_evidence };
            const node = cached.nodes.get(nid) orelse return .{ .binding = .missing_evidence };
            if (node.kind != .model_turn) return .{ .binding = .missing_evidence };
            prov = provenanceFromTurns(&.{node.kind.model_turn});
        },
        .tool_call => {
            const nid = tgt.node_id orelse return .{ .binding = .missing_evidence };
            const node = cached.nodes.get(nid) orelse return .{ .binding = .missing_evidence };
            const ran = node.kind.ran() orelse return .{ .binding = .missing_evidence };
            if (tgt.call_id) |cid| {
                if (!mem.eql(u8, ran.call_id, cid)) return .{ .binding = .missing_evidence };
            }
            if (node.kind == .tool_exec) {
                // Walk ancestors to the originating model_turn (multiple tool_execs chain under one model_turn).
                var cur = node.parent_id;
                while (cur) |pid| {
                    const parent = cached.nodes.get(@backingInt(pid)) orelse break;
                    switch (parent.kind) {
                        .model_turn => |turn| {
                            prov = provenanceFromTurns(&.{turn});
                            break;
                        },
                        .tool_exec, .bash_handover => cur = parent.parent_id,
                        else => break,
                    }
                }
            }
        },
        .episode => {
            if (tgt.start_node != null and tgt.end_node != null) {
                const start_id = tgt.start_node.?;
                const end_id = tgt.end_node.?;
                if (!cached.nodes.contains(start_id) or !cached.nodes.contains(end_id)) {
                    return .{ .binding = .missing_evidence };
                }
                var turns: std.ArrayList(m.ModelTurn) = .empty;
                var cur: ?u64 = end_id;
                var reached_start = false;
                while (cur) |id| {
                    const node = cached.nodes.get(id) orelse break;
                    if (node.kind == .model_turn) try turns.append(tmp, node.kind.model_turn);
                    if (id == start_id) {
                        reached_start = true;
                        break;
                    }
                    const pid = node.parent_id orelse break;
                    if (@backingInt(pid) >= id) break;
                    cur = @backingInt(pid);
                }
                if (!reached_start) return .{ .binding = .missing_evidence };
                mem.reverse(m.ModelTurn, turns.items);
                prov = provenanceFromTurns(turns.items);
            } else if (tgt.start_node) |start_id| {
                const node = cached.nodes.get(start_id) orelse return .{ .binding = .missing_evidence };
                if (node.kind == .model_turn) prov = provenanceFromTurns(&.{node.kind.model_turn});
            } else if (tgt.node_id) |nid| {
                const node = cached.nodes.get(nid) orelse return .{ .binding = .missing_evidence };
                if (node.kind == .model_turn) prov = provenanceFromTurns(&.{node.kind.model_turn});
            } else {
                return .{ .binding = .missing_evidence };
            }
        },
    }

    if (prov.route_key) |rk| {
        prov.route = try sc.routes.get(rk);
    }

    return .{ .binding = .bound, .provenance = prov };
}

fn dupeOptStr(a: A, s: ?[]const u8) !?[]const u8 {
    return if (s) |v| try a.dupe(u8, v) else null;
}

fn dupeFeedbackRecord(a: A, fb: uf.FeedbackRecord) !uf.FeedbackRecord {
    var out = fb;
    out.id = try a.dupe(u8, fb.id);
    out.note = try dupeOptStr(a, fb.note);
    out.target = try fb.target.clone(a);
    if (out.observed) |*obs| obs.branch = try dupeOptStr(a, obs.branch);
    return out;
}

fn dupeBindRecord(a: A, b: uf.BindRecord) !uf.BindRecord {
    var out = b;
    out.id = try a.dupe(u8, b.id);
    out.fb_id = try a.dupe(u8, b.fb_id);
    if (b.target) |target| out.target = try target.clone(a);
    out.reason = try dupeOptStr(a, b.reason);
    return out;
}

fn dupeResolutionRecord(a: A, r: uf.ResolutionRecord) !uf.ResolutionRecord {
    var out = r;
    out.id = try a.dupe(u8, r.id);
    out.fb_id = try a.dupe(u8, r.fb_id);
    out.proposal_id = try dupeOptStr(a, r.proposal_id);
    out.ref = try dupeOptStr(a, r.ref);
    out.note = try dupeOptStr(a, r.note);
    return out;
}

fn dupePayload(a: A, p: uf.Payload) !uf.Payload {
    return switch (p) {
        .feedback => |fb| .{ .feedback = try dupeFeedbackRecord(a, fb) },
        .bind => |b| .{ .bind = try dupeBindRecord(a, b) },
        .resolution => |r| .{ .resolution = try dupeResolutionRecord(a, r) },
    };
}

pub fn dupeRouteDescriptor(a: A, d: uf.RouteDescriptor) !uf.RouteDescriptor {
    return .{
        .version = d.version,
        .route_key = try a.dupe(u8, d.route_key),
        .normalized_base_url = try a.dupe(u8, d.normalized_base_url),
        .api = try a.dupe(u8, d.api),
        .profile = try dupeOptStr(a, d.profile),
        .wire_model = try a.dupe(u8, d.wire_model),
    };
}

fn dupeProvenance(a: A, p: Provenance) !Provenance {
    var out = p;
    out.model = try dupeOptStr(a, p.model);
    out.route_key = try dupeOptStr(a, p.route_key);
    out.served_model = try dupeOptStr(a, p.served_model);
    out.system_fingerprint = try dupeOptStr(a, p.system_fingerprint);
    out.effective_prompt_hash = try dupeOptStr(a, p.effective_prompt_hash);
    out.profile_hash = try dupeOptStr(a, p.profile_hash);
    if (p.route) |r| out.route = try dupeRouteDescriptor(a, r);
    return out;
}

fn dupeEntryView(a: A, v: EntryView) !EntryView {
    var out = v;
    out.stem = try a.dupe(u8, v.stem);
    out.provenance = try dupeProvenance(a, v.provenance);
    out.folded.feedback = try dupeFeedbackRecord(a, v.folded.feedback);
    out.folded.target = try v.folded.target.clone(a);
    if (v.folded.latest_bind) |b| out.folded.latest_bind = try dupeBindRecord(a, b);
    const res = try a.alloc(uf.ResolutionRecord, v.folded.resolutions.len);
    for (v.folded.resolutions, res) |src, *dst| dst.* = try dupeResolutionRecord(a, src);
    out.folded.resolutions = res;
    return out;
}

const LoadedSegment = struct {
    stem: []const u8,
    seq: ?u64,
    mtime_ns: i96,
    payloads: []const uf.Payload,
};

const LoadedStem = struct {
    segments: []const LoadedSegment,
    folded: []const uf.FoldedEntry,
    skipped_corrupt: usize,
};

fn readSegmentFile(a: A, io: Io, fb_dir: Io.Dir, stem: []const u8, seg: SegmentInfo, skipped_corrupt: *usize) !LoadedSegment {
    const file = try openPrivateFd(io, fb_dir, seg.name, .read);
    defer file.close(io);
    const fst = try file.stat(io);
    var payloads: std.ArrayList(uf.Payload) = .empty;
    var lines: journal.Lines = .{ .file = file };
    defer lines.scratch.deinit(a);
    while (true) {
        const raw = lines.next(a, io) catch |err| switch (err) {
            error.RecordTooLarge => {
                if (try lines.skip(io)) {
                    skipped_corrupt.* += 1;
                    continue;
                }
                break;
            },
            else => return err,
        } orelse break;
        const env = uf.Envelope.decode(a, raw) catch |err| {
            if (err == error.OutOfMemory) return err;
            skipped_corrupt.* += 1;
            continue;
        };
        try payloads.append(a, env.payload);
    }
    return .{
        .stem = stem,
        .seq = seg.seq,
        .mtime_ns = fst.mtime.toNanoseconds(),
        .payloads = payloads.items,
    };
}

fn loadStem(a: A, io: Io, fb_dir: Io.Dir, stem: []const u8) !LoadedStem {
    const seg_infos = try listSegmentsForStem(a, io, fb_dir, stem);
    var loaded: std.ArrayList(LoadedSegment) = .empty;
    var folder: uf.Folder = .{};
    defer folder.deinit(a);
    var skipped: usize = 0;

    for (seg_infos) |info| {
        const seg = try readSegmentFile(a, io, fb_dir, stem, info, &skipped);
        for (seg.payloads) |p| try folder.apply(a, p);
        try loaded.append(a, seg);
    }
    return .{
        .segments = loaded.items,
        .folded = try folder.finish(a),
        .skipped_corrupt = skipped,
    };
}

fn entryNewer(_: void, x: EntryView, y: EntryView) bool {
    if (x.folded.feedback.ts_ms != y.folded.feedback.ts_ms) return x.folded.feedback.ts_ms > y.folded.feedback.ts_ms;
    if (!mem.eql(u8, x.folded.feedback.id, y.folded.feedback.id)) return mem.lessThan(u8, x.folded.feedback.id, y.folded.feedback.id);
    return mem.lessThan(u8, x.stem, y.stem);
}

fn resolveScopeStems(a: A, io: Io, fb_dir: Io.Dir, scope: Scope) ![]const []const u8 {
    return switch (scope) {
        .stem => |s| blk: {
            if (!validStem(s)) return error.InvalidStem;
            const out = try a.alloc([]const u8, 1);
            out[0] = s;
            break :blk out;
        },
        .all => try listStems(a, io, fb_dir),
    };
}

/// One lock-free read of the requested logs. The sorted entries and original
/// append-order segments borrow the same decoded payloads in `tmp`.
pub const ExplicitSnapshot = struct {
    result: QueryResult = .{ .entries = &.{} },
    segments: []const LoadedSegment = &.{},
};

pub const ExportKeys = struct {
    redactor: *Redactor,
    env: ?*const std.process.Environ.Map,
};

pub fn loadExplicit(tmp: A, routes: *RouteCache, opts: QueryOptions, keys: ?ExportKeys) !ExplicitSnapshot {
    if (opts.scope == .stem and !validStem(opts.scope.stem)) return error.InvalidStem;
    const io = routes.io;
    const fb_dir = openPrivateDir(io, routes.data_root, "feedback") catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer fb_dir.close(io);

    var sc: SessionCache = .{ .a = tmp, .io = io, .data_root = routes.data_root, .routes = routes };
    defer sc.deinit();
    var out: std.ArrayList(EntryView) = .empty;
    var segments: std.ArrayList(LoadedSegment) = .empty;
    var skipped: usize = 0;
    for (try resolveScopeStems(tmp, io, fb_dir, opts.scope)) |stem| {
        const loaded = try loadStem(tmp, io, fb_dir, stem);
        skipped += loaded.skipped_corrupt;
        if (keys != null) try segments.appendSlice(tmp, loaded.segments);
        for (loaded.folded) |fe| {
            if (!opts.includes(fe)) continue;
            // Even pending/unbound records may name a session with private keys.
            if (keys != null and fe.binding != .bound) {
                if (fe.target.session_id) |sid| {
                    const pkey = fe.target.project_key orelse (if (validProjectKey(stem)) stem else null);
                    if (pkey) |pk| _ = try sc.get(pk, sid);
                }
            }
            const ev = try resolveEvidence(tmp, &sc, stem, fe);
            try out.append(tmp, .{ .stem = stem, .folded = fe, .binding = ev.binding, .provenance = ev.provenance });
        }
    }
    if (keys) |k| {
        var it = sc.map.valueIterator();
        while (it.next()) |cached| {
            if (cached.salvage.root()) |root| {
                for (root.key_names) |name| try k.redactor.addKey(name, k.env);
            }
            if (cached.salvage.meta) |meta| {
                for (meta.private_env) |name| try k.redactor.addKey(name, k.env);
            }
        }
    }
    mem.sort(EntryView, out.items, {}, entryNewer);
    return .{ .result = .{ .entries = out.items, .skipped_corrupt = skipped }, .segments = segments.items };
}

/// Lock-free read-only query across rotated + active segments of the requested scope.
/// Returned entries live in `arena`; temporary buffers use `gpa`.
pub fn query(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: QueryOptions) !QueryResult {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var routes: RouteCache = .{ .a = tmp, .io = io, .data_root = data_root };
    const res = (try loadExplicit(tmp, &routes, opts, null)).result;
    const entries = try arena.alloc(EntryView, res.entries.len);
    for (res.entries, entries) |v, *dst| dst.* = try dupeEntryView(arena, v);
    return .{ .entries = entries, .skipped_corrupt = res.skipped_corrupt };
}

/// Build the search order for `show` / `findStem`: `project_key` (if valid) -> `_global` -> remaining stems.
fn searchOrder(a: A, io: Io, fb_dir: Io.Dir, project_key: ?[]const u8) ![]const []const u8 {
    var order: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    if (project_key) |pk| {
        if (validStem(pk)) {
            try seen.put(a, pk, {});
            try order.append(a, pk);
        }
    }
    if (!seen.contains(global_stem)) {
        try seen.put(a, global_stem, {});
        try order.append(a, global_stem);
    }
    for (try listStems(a, io, fb_dir)) |stem| {
        if (seen.contains(stem)) continue;
        try seen.put(a, stem, {});
        try order.append(a, stem);
    }
    return order.items;
}

/// Lock-free lookup of one feedback record by ID.
/// Search order: `project_key` (if provided) -> `_global` -> all remaining project stems.
pub fn show(gpa: A, arena: A, io: Io, data_root: Io.Dir, project_key: ?[]const u8, fb_id: []const u8) !?ShowResult {
    if (!uf.validId(fb_id)) return error.InvalidFeedbackId;
    const fb_dir = openPrivateDir(io, data_root, "feedback") catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fb_dir.close(io);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var routes: RouteCache = .{ .a = tmp, .io = io, .data_root = data_root };
    var sc: SessionCache = .{ .a = tmp, .io = io, .data_root = data_root, .routes = &routes };
    defer sc.deinit();

    var skipped: usize = 0;
    for (try searchOrder(tmp, io, fb_dir, project_key)) |stem| {
        const loaded = try loadStem(tmp, io, fb_dir, stem);
        skipped += loaded.skipped_corrupt;
        for (loaded.folded) |fe| {
            if (!mem.eql(u8, fe.feedback.id, fb_id)) continue;
            const ev = try resolveEvidence(tmp, &sc, stem, fe);
            const duped = try dupeEntryView(arena, .{
                .stem = stem,
                .folded = fe,
                .binding = ev.binding,
                .provenance = ev.provenance,
            });
            return .{
                .stem = duped.stem,
                .entry = duped,
                .skipped_corrupt = skipped,
            };
        }
    }
    return null;
}

/// Find the log stem owning `fb_id` using the same search order as `show`.
pub fn findStem(gpa: A, arena: A, io: Io, data_root: Io.Dir, project_key: ?[]const u8, fb_id: []const u8) !?[]const u8 {
    if (!uf.validId(fb_id)) return error.InvalidFeedbackId;
    const fb_dir = openPrivateDir(io, data_root, "feedback") catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fb_dir.close(io);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    for (try searchOrder(tmp, io, fb_dir, project_key)) |stem| {
        const loaded = try loadStem(tmp, io, fb_dir, stem);
        for (loaded.folded) |fe| {
            if (mem.eql(u8, fe.feedback.id, fb_id)) return try arena.dupe(u8, stem);
        }
    }
    return null;
}

/// Caller-supplied active credentials and private environment data for export redaction.
/// `hanu_store` never imports `config` or reads `credentials` / `blobs/`.
pub const RedactSecrets = struct {
    /// Active credential values (API key, worker key, AA key, etc.).
    secret_values: []const []const u8 = &.{},
    /// Nonempty values from active `extra_headers`.
    extra_header_values: []const []const u8 = &.{},
    /// Additional private environment variable names to redact.
    private_env_names: []const []const u8 = &.{},
    /// Explicit private environment `key=value` entries to redact.
    private_env_entries: []const m.EnvEntry = &.{},
    /// Optional environment map used to resolve live values of `private_env` / `key_names`.
    env: ?*const std.process.Environ.Map = null,
};

pub const ExportOptions = struct {
    scope: Scope,
    since_ms: ?i64 = null,
    open_only: bool = false,
    secrets: RedactSecrets = .{},
};

pub const ExportRecord = struct {
    v: u8 = uf.schema_version,
    stem: []const u8,
    payload: uf.Payload,
    effective_binding: ?uf.BindState = null,
    effective_status: ?uf.ResolutionStatus = null,
    open: ?bool = null,
    provenance: ?Provenance = null,

    pub const jsonStringify = uf.writeNonNullFields;
};

pub const ExportResult = struct {
    jsonl: []const u8,
    records: []const ExportRecord,
    included_segments: usize = 0,
    included_records: usize = 0,
    truncated: bool = false,
    coverage_start_ms: ?i64 = null,
    coverage_end_ms: ?i64 = null,
    omitted_segments: usize = 0,
    omitted_records: usize = 0,
    skipped_corrupt: usize = 0,
};

pub const Redactor = struct {
    a: A,
    key_set: std.StringHashMapUnmanaged(void) = .empty,
    val_set: std.StringHashMapUnmanaged(void) = .empty,
    keys: std.ArrayList([]const u8) = .empty,
    vals: std.ArrayList([]const u8) = .empty,
    finalized: bool = false,

    pub fn addValue(r: *Redactor, v: []const u8) !void {
        if (v.len == 0) return;
        if (r.val_set.contains(v)) return;
        const duped = try r.a.dupe(u8, v);
        try r.val_set.put(r.a, duped, {});
        try r.vals.append(r.a, duped);
        r.finalized = false;
    }

    pub fn addKey(r: *Redactor, k: []const u8, env: ?*const std.process.Environ.Map) !void {
        if (k.len == 0) return;
        if (!r.key_set.contains(k)) {
            const duped = try r.a.dupe(u8, k);
            try r.key_set.put(r.a, duped, {});
            try r.keys.append(r.a, duped);
            r.finalized = false;
        }
        if (env) |e| {
            if (e.get(k)) |v| try r.addValue(v);
        }
    }

    pub fn addSecrets(r: *Redactor, s: RedactSecrets) !void {
        for (s.secret_values) |v| try r.addValue(v);
        for (s.extra_header_values) |v| try r.addValue(v);
        for (s.private_env_names) |k| try r.addKey(k, s.env);
        for (s.private_env_entries) |entry| {
            try r.addKey(entry.key, s.env);
            if (entry.value) |v| try r.addValue(v);
        }
        if (s.env) |env| {
            if (env.get("HANU_WORKER_KEY")) |v| {
                try r.addKey("HANU_WORKER_KEY", null);
                try r.addValue(v);
            }
            if (env.get("HANU_EXTRA_HEADERS")) |raw| {
                try r.addKey("HANU_EXTRA_HEADERS", null);
                try r.addValue(raw);
                if (std.json.parseFromSliceLeaky(std.json.Value, r.a, raw, .{})) |val| {
                    if (val == .object) {
                        var it = val.object.iterator();
                        while (it.next()) |kv| {
                            if (kv.value_ptr.* == .string) try r.addValue(kv.value_ptr.string);
                        }
                    }
                } else |_| {}
            }
        }
    }

    fn longerFirst(_: void, x: []const u8, y: []const u8) bool {
        if (x.len != y.len) return x.len > y.len;
        return mem.lessThan(u8, x, y);
    }

    pub fn finalize(r: *Redactor) void {
        if (r.finalized) return;
        mem.sort([]const u8, r.vals.items, {}, longerFirst);
        mem.sort([]const u8, r.keys.items, {}, longerFirst);
        r.finalized = true;
    }

    fn consumeAttachedValue(text: []const u8, start: usize) usize {
        var i = start;
        if (i >= text.len or (text[i] != '=' and text[i] != ':')) return start;
        i += 1;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
        if (i >= text.len) return i;
        if (text[i] == '"' or text[i] == '\'') {
            const quote = text[i];
            i += 1;
            while (i < text.len and text[i] != '\n' and text[i] != '\r') : (i += 1) {
                if (text[i] == '\\' and i + 1 < text.len) {
                    i += 1;
                    continue;
                }
                if (text[i] == quote) {
                    i += 1;
                    break;
                }
            }
            return i;
        }
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                ' ', '\t', '\n', '\r', ',', ';', ')', ']', '}', '"', '\'' => break,
                else => {},
            }
        }
        return i;
    }

    pub fn redactText(r: *const Redactor, a: A, text: []const u8) ![]const u8 {
        if (text.len == 0 or (r.vals.items.len == 0 and r.keys.items.len == 0)) return text;

        var cur = text;
        if (r.vals.items.len != 0) {
            var out: std.ArrayList(u8) = .empty;
            var changed = false;
            var i: usize = 0;
            while (i < cur.len) {
                var matched: ?usize = null;
                for (r.vals.items) |v| {
                    if (mem.startsWith(u8, cur[i..], v)) {
                        matched = v.len;
                        break;
                    }
                }
                if (matched) |n| {
                    if (!changed) {
                        try out.appendSlice(a, cur[0..i]);
                        changed = true;
                    }
                    try out.appendSlice(a, redaction_marker);
                    i += n;
                } else {
                    if (changed) try out.append(a, cur[i]);
                    i += 1;
                }
            }
            if (changed) cur = out.items;
        }

        if (r.keys.items.len != 0) {
            var out: std.ArrayList(u8) = .empty;
            var changed = false;
            var i: usize = 0;
            while (i < cur.len) {
                if (mem.startsWith(u8, cur[i..], redaction_marker)) {
                    if (changed) try out.appendSlice(a, redaction_marker);
                    i += redaction_marker.len;
                    continue;
                }
                var matched: ?usize = null;
                for (r.keys.items) |k| {
                    if (mem.startsWith(u8, cur[i..], k)) {
                        matched = k.len;
                        break;
                    }
                }
                if (matched) |n| {
                    if (!changed) {
                        try out.appendSlice(a, cur[0..i]);
                        changed = true;
                    }
                    try out.appendSlice(a, redaction_marker);
                    i = consumeAttachedValue(cur, i + n);
                } else {
                    if (changed) try out.append(a, cur[i]);
                    i += 1;
                }
            }
            if (changed) cur = out.items;
        }

        return cur;
    }

    pub fn redactOpt(r: *const Redactor, a: A, s: ?[]const u8) !?[]const u8 {
        const v = s orelse return null;
        return try r.redactText(a, v);
    }

    /// Only pseudonymize sensitive IDs. A single replacement marker would join
    /// unrelated records; use a stable, ID-safe token across all export views.
    pub fn redactId(r: *const Redactor, a: A, id: []const u8) ![]const u8 {
        const clean = try r.redactText(a, id);
        if (mem.eql(u8, clean, id)) return id;
        const digest = m.BlobHash.of(id).hex();
        return a.print("redacted-{s}", .{digest[0..32]});
    }

    fn redactOptId(r: *const Redactor, a: A, id: ?[]const u8) !?[]const u8 {
        return if (id) |v| try r.redactId(a, v) else null;
    }

    pub fn redactTarget(r: *const Redactor, a: A, tgt: uf.Target) !uf.Target {
        var out = tgt;
        out.session_id = try r.redactOptId(a, tgt.session_id);
        out.run_id = try r.redactOptId(a, tgt.run_id);
        out.call_id = try r.redactOptId(a, tgt.call_id);
        return out;
    }

    pub fn redactPayload(r: *const Redactor, a: A, p: uf.Payload) !uf.Payload {
        return switch (p) {
            .feedback => |fb| blk: {
                var out = fb;
                out.id = try r.redactId(a, fb.id);
                out.note = try r.redactOpt(a, fb.note);
                out.target = try r.redactTarget(a, fb.target);
                if (fb.observed) |obs| {
                    out.observed = .{
                        .head = obs.head,
                        .branch = try r.redactOpt(a, obs.branch),
                    };
                }
                break :blk .{ .feedback = out };
            },
            .bind => |b| blk: {
                var out = b;
                out.id = try r.redactId(a, b.id);
                out.fb_id = try r.redactId(a, b.fb_id);
                out.reason = try r.redactOpt(a, b.reason);
                if (b.target) |t| out.target = try r.redactTarget(a, t);
                break :blk .{ .bind = out };
            },
            .resolution => |res| blk: {
                var out = res;
                out.id = try r.redactId(a, res.id);
                out.fb_id = try r.redactId(a, res.fb_id);
                out.proposal_id = try r.redactOptId(a, res.proposal_id);
                out.ref = try r.redactOpt(a, res.ref);
                out.note = try r.redactOpt(a, res.note);
                break :blk .{ .resolution = out };
            },
        };
    }

    pub fn redactRoute(r: *const Redactor, a: A, rt: uf.RouteDescriptor) !uf.RouteDescriptor {
        var rcopy = rt;
        rcopy.normalized_base_url = try r.redactText(a, rt.normalized_base_url);
        rcopy.wire_model = try r.redactText(a, rt.wire_model);
        rcopy.profile = try r.redactOpt(a, rt.profile);
        return rcopy;
    }

    pub fn redactProvenance(r: *const Redactor, a: A, p: Provenance) !Provenance {
        var out = p;
        out.model = try r.redactOpt(a, p.model);
        out.served_model = try r.redactOpt(a, p.served_model);
        out.system_fingerprint = try r.redactOpt(a, p.system_fingerprint);
        if (p.route) |rt| {
            out.route = try r.redactRoute(a, rt);
        }
        return out;
    }
};

pub const ExportSegment = struct {
    stem: []const u8,
    seq: ?u64,
    mtime_ns: i96,
    min_ts_ms: i64,
    max_ts_ms: i64,
    records: []const ExportRecord,
    jsonl: []const u8,

    pub fn newestFirst(_: void, x: ExportSegment, y: ExportSegment) bool {
        if (x.max_ts_ms != y.max_ts_ms) return x.max_ts_ms > y.max_ts_ms;
        if (x.mtime_ns != y.mtime_ns) return x.mtime_ns > y.mtime_ns;
        if (!mem.eql(u8, x.stem, y.stem)) return mem.lessThan(u8, x.stem, y.stem);
        const xs = x.seq orelse std.math.maxInt(u64);
        const ys = y.seq orelse std.math.maxInt(u64);
        return xs > ys;
    }
};

pub fn dupeExportRecord(a: A, r: ExportRecord) !ExportRecord {
    var out = r;
    out.stem = try a.dupe(u8, r.stem);
    out.payload = try dupePayload(a, r.payload);
    if (r.provenance) |prov| out.provenance = try dupeProvenance(a, prov);
    return out;
}

/// Apply export-only filters after session joining. Feedback IDs are local to a
/// stem. Finalize only once both explicit and implicit redaction keys are known.
pub fn renderExplicit(tmp: A, snapshot: ExplicitSnapshot, opts: QueryOptions, redactor: *Redactor) ![]ExportSegment {
    redactor.finalize();
    const Index = std.StringHashMapUnmanaged(*const EntryView);
    var by_stem: std.StringHashMapUnmanaged(Index) = .empty;
    for (snapshot.result.entries) |*view| {
        if (!opts.includes(view.folded)) continue;
        const gop = try by_stem.getOrPut(tmp, view.stem);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.put(tmp, view.folded.feedback.id, view);
    }
    var segs: std.ArrayList(ExportSegment) = .empty;
    for (snapshot.segments) |seg| {
        const map = by_stem.getPtr(seg.stem);
        var recs: std.ArrayList(ExportRecord) = .empty;
        var buf: Io.Writer.Allocating = .init(tmp);
        var min_ts: i64 = std.math.maxInt(i64);
        var max_ts: i64 = std.math.minInt(i64);

        for (seg.payloads) |payload| {
            const fb_id = switch (payload) {
                .feedback => |fb| fb.id,
                .bind => |b| b.fb_id,
                .resolution => |r| r.fb_id,
            };
            const meta = if (map) |ids| ids.get(fb_id) else null;
            // Preserve orphan bind/resolution records only on unfiltered exports.
            if (meta == null and (opts.since_ms != null or opts.open_only)) continue;

            const redacted_payload = try redactor.redactPayload(tmp, payload);
            var rec: ExportRecord = .{
                .stem = seg.stem,
                .payload = redacted_payload,
            };
            if (payload == .feedback) {
                if (meta) |info| {
                    rec.effective_binding = info.binding;
                    rec.effective_status = info.folded.status();
                    rec.open = info.folded.isOpen();
                    const rp = try redactor.redactProvenance(tmp, info.provenance);
                    if (!rp.isEmpty()) rec.provenance = rp;
                }
            }

            try std.json.Stringify.value(rec, .{}, &buf.writer);
            try buf.writer.writeByte('\n');
            try recs.append(tmp, rec);
            const ts = payload.tsMs();
            min_ts = @min(min_ts, ts);
            max_ts = @max(max_ts, ts);
        }

        if (recs.items.len == 0) continue;
        try segs.append(tmp, .{
            .stem = seg.stem,
            .seq = seg.seq,
            .mtime_ns = seg.mtime_ns,
            .min_ts_ms = min_ts,
            .max_ts_ms = max_ts,
            .records = recs.items,
            .jsonl = buf.written(),
        });
    }
    return segs.items;
}

/// Reserve room for the CLI's export_meta line, including its newline.
pub const ExportBudget = struct {
    const body_limit = uf.max_export_bytes - 512;
    segments: usize = 0,
    bytes: usize = 0,

    pub fn takeSegment(b: *ExportBudget, len: usize) bool {
        if (b.segments >= uf.max_export_segments or !b.takeBytes(len)) return false;
        b.segments += 1;
        return true;
    }

    pub fn takeBytes(b: *ExportBudget, len: usize) bool {
        if (len > body_limit - b.bytes) return false;
        b.bytes += len;
        return true;
    }
};

/// Lock-free explicit feedback export with redaction and whole-segment truncation.
/// Enforces RFC v2 §8 bounds (`<= 200` newest segments, `<= 1 MiB` JSONL) and never reads `blobs/` or `credentials`.
pub fn exportExplicit(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: ExportOptions) !ExportResult {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var redactor: Redactor = .{ .a = tmp };
    try redactor.addSecrets(opts.secrets);
    var routes: RouteCache = .{ .a = tmp, .io = io, .data_root = data_root };
    const filter: QueryOptions = .{ .scope = opts.scope, .since_ms = opts.since_ms, .open_only = opts.open_only };
    const snapshot = try loadExplicit(tmp, &routes, filter, .{ .redactor = &redactor, .env = opts.secrets.env });
    const segs = try renderExplicit(tmp, snapshot, filter, &redactor);
    mem.sort(ExportSegment, segs, {}, ExportSegment.newestFirst);

    var budget: ExportBudget = .{};
    var total_records: usize = 0;
    for (segs) |seg| {
        if (!budget.takeSegment(seg.jsonl.len)) break;
        total_records += seg.records.len;
    }

    const take = budget.segments;
    const truncated = take < segs.len;
    const omitted_segments = segs.len - take;
    var omitted_records: usize = 0;
    for (segs[take..]) |seg| omitted_records += seg.records.len;

    const jsonl_out = try arena.alloc(u8, budget.bytes);
    const records_out = try arena.alloc(ExportRecord, total_records);
    var jsonl_pos: usize = 0;
    var rec_pos: usize = 0;
    var cov_start: ?i64 = null;
    var cov_end: ?i64 = null;

    // Emit oldest-included to newest-included so records preserve chronological append order.
    var idx = take;
    while (idx > 0) {
        idx -= 1;
        const seg = segs[idx];
        @memcpy(jsonl_out[jsonl_pos..][0..seg.jsonl.len], seg.jsonl);
        jsonl_pos += seg.jsonl.len;
        for (seg.records) |r| {
            records_out[rec_pos] = try dupeExportRecord(arena, r);
            rec_pos += 1;
        }
        cov_start = if (cov_start) |cur| @min(cur, seg.min_ts_ms) else seg.min_ts_ms;
        cov_end = if (cov_end) |cur| @max(cur, seg.max_ts_ms) else seg.max_ts_ms;
    }

    return .{
        .jsonl = jsonl_out,
        .records = records_out,
        .included_segments = take,
        .included_records = total_records,
        .truncated = truncated,
        .coverage_start_ms = cov_start,
        .coverage_end_ms = cov_end,
        .omitted_segments = omitted_segments,
        .omitted_records = omitted_records,
        .skipped_corrupt = snapshot.result.skipped_corrupt,
    };
}

/// Render a single exported feedback record bullet in Markdown.
pub fn renderExportRecordMarkdown(w: *Io.Writer, rec: ExportRecord) !void {
    switch (rec.payload) {
        .feedback => |fb| {
            const bind = rec.effective_binding orelse fb.binding;
            try w.print("- `{s}` ({s}) rating={t} kind={t} source={t} binding={t} ts={d}", .{
                fb.id,
                rec.stem,
                fb.rating,
                fb.kind,
                fb.source,
                bind,
                fb.ts_ms,
            });
            if (fb.acceptance) |acc| try w.print(" acceptance={t}", .{acc});
            if (rec.effective_status) |st| try w.print(" status={t}", .{st});
            if (rec.provenance) |prov| {
                if (prov.model) |model| try w.print(" model=`{s}`", .{model});
                if (prov.route_key) |rk| try w.print(" route=`{s}`", .{rk});
                if (prov.served_model) |sm| try w.print(" served_model=`{s}`", .{sm});
                if (prov.system_fingerprint) |fp| try w.print(" fingerprint=`{s}`", .{fp});
                if (prov.profile_hash) |ph| try w.print(" profile_hash=`{s}`", .{ph});
                if (prov.run_purpose) |rp| try w.print(" purpose={t}", .{rp});
                if (prov.effort) |ef| try w.print(" effort={t}", .{ef});
                if (prov.mixed_models) try w.writeAll(" mixed_models=true");
            }
            if (fb.note) |note| try w.print(" — {s}", .{note});
            try w.writeByte('\n');
        },
        .bind => |b| {
            try w.print("- bind `{s}` -> `{s}` status={t} ts={d}", .{ b.id, b.fb_id, b.status, b.ts_ms });
            if (b.reason) |reason| try w.print(" ({s})", .{reason});
            try w.writeByte('\n');
        },
        .resolution => |r| {
            try w.print("- resolution `{s}` -> `{s}` status={t} ts={d}", .{ r.id, r.fb_id, r.status, r.ts_ms });
            if (r.proposal_id) |pid| try w.print(" proposal=`{s}`", .{pid});
            if (r.ref) |ref| try w.print(" ref=`{s}`", .{ref});
            if (r.note) |note| try w.print(" — {s}", .{note});
            try w.writeByte('\n');
        },
    }
}

/// Render an explicit feedback export as Markdown, including truncation and coverage metadata.
pub fn renderExportMarkdown(w: *Io.Writer, res: ExportResult) !void {
    try w.writeAll("# Feedback Export\n\n");
    try w.print("- Included segments: {d}\n", .{res.included_segments});
    try w.print("- Included records: {d}\n", .{res.included_records});
    try w.print("- Truncated: {}\n", .{res.truncated});
    if (res.coverage_start_ms) |s| try w.print("- Coverage start (ms): {d}\n", .{s});
    if (res.coverage_end_ms) |e| try w.print("- Coverage end (ms): {d}\n", .{e});
    if (res.omitted_segments != 0) try w.print("- Omitted segments: {d}\n", .{res.omitted_segments});
    if (res.omitted_records != 0) try w.print("- Omitted records: {d}\n", .{res.omitted_records});
    if (res.skipped_corrupt != 0) try w.print("- Skipped corrupt lines: {d}\n", .{res.skipped_corrupt});
    try w.writeAll("\n## Records\n\n");
    if (res.records.len == 0) {
        try w.writeAll("None.\n");
        return;
    }
    for (res.records) |rec| try renderExportRecordMarkdown(w, rec);
}

// White-box unit tests for internal descriptor ownership and small-threshold rotation boundaries
// (keeping public API free of `*_with` test hooks per DESIGN §0).

test "feedback internal: foreign owner rejected for files and directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir = try createPrivateDirIfMissing(t.io, tmp.dir, "feedback");
    defer dir.close(t.io);
    const file = try openForAppend(t.io, dir, "_global.jsonl");
    defer file.close(t.io);

    try verifyDirFd(t.io, dir, owner.stat(dir.handle));
    try verifyFileFd(t.io, file, owner.stat(file.handle));

    const foreign = owner.euid() +% 1;
    try t.expectError(error.UnsafeDirectory, verifyDirFd(t.io, dir, .{ .uid = foreign, .gid = 0, .mode = 0o040700 }));
    try t.expectError(error.UnsafeDirectory, verifyDirFd(t.io, dir, null));
    try t.expectError(error.UnsafeFile, verifyFileFd(t.io, file, .{ .uid = foreign, .gid = 0, .mode = 0o100600 }));
    try t.expectError(error.UnsafeFile, verifyFileFd(t.io, file, null));

    if (owner.euid() != 0) {
        const root = try Io.Dir.openDirAbsolute(t.io, "/", .{});
        defer root.close(t.io);
        try t.expectError(error.UnsafeDirectory, verifyDirFd(t.io, root, owner.stat(root.handle)));
    }
}

test "feedback internal: exact rotation boundary preserves IDs, dedup, binds and resolutions across segments" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const fb1: uf.FeedbackRecord = .{
        .id = "fb-rot-1",
        .ts_ms = 100,
        .rating = .down,
        .kind = .prompt,
        .note = "first record before rotation",
        .target = .{ .type = .host },
        .binding = .pending,
    };
    const fb2: uf.FeedbackRecord = .{
        .id = "fb-rot-2",
        .ts_ms = 200,
        .rating = .up,
        .kind = .model,
        .note = "second record triggers rotation",
        .target = .{ .type = .host },
        .binding = .bound,
    };
    const b1: uf.BindRecord = .{
        .id = "bind-rot-1",
        .fb_id = "fb-rot-1",
        .ts_ms = 250,
        .status = .bound,
        .target = .{ .type = .host },
    };
    const r1: uf.ResolutionRecord = .{
        .id = "res-rot-1",
        .fb_id = "fb-rot-1",
        .ts_ms = 300,
        .status = .promoted,
        .proposal_id = "prop-7",
    };

    const line1 = try uf.Envelope.encode(a, .{ .feedback = fb1 });
    // Cap exactly at line1.len + 1 so record 1 fits without rotating and record 2 rotates to .000001.jsonl.
    const cap: u64 = line1.len + 1;

    const rec1 = try appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .feedback = fb1 }, cap);
    try t.expect(rec1.saved and !rec1.deduplicated);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "feedback/_global.000001.jsonl", .{}));

    const rec2 = try appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .feedback = fb2 }, cap);
    try t.expect(rec2.saved and !rec2.deduplicated);
    _ = try tmp.dir.statFile(t.io, "feedback/_global.000001.jsonl", .{});

    // Dedup and conflict still detect fb-rot-1 even after it moved into .000001.jsonl.
    var retry1 = fb1;
    retry1.ts_ms = 999;
    const dup = try appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .feedback = retry1 }, cap);
    try t.expect(dup.saved and dup.deduplicated);
    try t.expectEqual(@as(i64, 100), dup.ts_ms);

    var conflict1 = fb1;
    conflict1.rating = .up;
    try t.expectError(error.ConflictingSubmissionId, appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .feedback = conflict1 }, cap));

    // Bind & resolution in later rotated segments fold onto fb-rot-1 in .000001.jsonl.
    _ = try appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .bind = b1 }, cap);
    _ = try appendPayload(t.allocator, t.io, tmp.dir, global_stem, .{ .resolution = r1 }, cap);
    _ = try tmp.dir.statFile(t.io, "feedback/_global.000002.jsonl", .{});
    _ = try tmp.dir.statFile(t.io, "feedback/_global.000003.jsonl", .{});

    const shown = (try show(t.allocator, a, t.io, tmp.dir, null, "fb-rot-1")).?;
    try t.expectEqual(uf.BindState.bound, shown.entry.binding);
    try t.expectEqual(@as(?uf.ResolutionStatus, .promoted), shown.entry.folded.status());
    try t.expect(!shown.entry.folded.isOpen());
    try t.expectEqualStrings("bind-rot-1", shown.entry.folded.latest_bind.?.id);
}
