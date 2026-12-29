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
    if (key.len != 64) return false;
    for (key) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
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

fn openPrivateDir(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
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

fn createPrivateDirIfMissing(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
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

fn openPrivateRead(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const flags: posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fd = posix.openat(dir.handle, name, flags, 0) catch |err| switch (err) {
        error.FileNotFound, error.NameTooLong, error.AccessDenied, error.PermissionDenied => return err,
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.UnsafeFile,
        else => return error.OpenFailed,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    try verifyFileFd(io, file, owner.stat(file.handle));
    return file;
}

fn createExclusivePrivateRw(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const flags: posix.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const fd = posix.openat(dir.handle, name, flags, owner.private_file.toMode()) catch |err| switch (err) {
        error.PathAlreadyExists, error.NameTooLong, error.AccessDenied, error.PermissionDenied => return err,
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.UnsafeFile,
        else => return error.OpenFailed,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    try verifyFileFd(io, file, owner.stat(file.handle));
    return file;
}

fn openOrCreatePrivateRw(io: Io, dir: Io.Dir, name: []const u8, created: *bool) !Io.File {
    var attempts: usize = 0;
    while (attempts < 2) : (attempts += 1) {
        if (createExclusivePrivateRw(io, dir, name)) |file| {
            created.* = true;
            return file;
        } else |err| switch (err) {
            error.PathAlreadyExists => {
                created.* = false;
                const flags: posix.O = .{
                    .ACCMODE = .RDWR,
                    .NOFOLLOW = true,
                    .NONBLOCK = true,
                    .CLOEXEC = true,
                };
                const fd = posix.openat(dir.handle, name, flags, 0) catch |oerr| switch (oerr) {
                    error.FileNotFound => continue,
                    error.NameTooLong, error.AccessDenied, error.PermissionDenied => return oerr,
                    error.SymLinkLoop, error.IsDir, error.NotDir => return error.UnsafeFile,
                    else => return error.OpenFailed,
                };
                const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                errdefer file.close(io);
                try verifyFileFd(io, file, owner.stat(file.handle));
                return file;
            },
            else => return err,
        }
    }
    return error.OpenFailed;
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

const SegmentInfo = struct {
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

fn listSegmentsForStem(a: A, io: Io, fb_dir: Io.Dir, stem: []const u8) ![]SegmentInfo {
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

fn appendPayload(gpa: A, io: Io, data_root: Io.Dir, stem: []const u8, payload: uf.Payload, max_seg_bytes: u64) !Receipt {
    if (!validStem(stem)) return error.InvalidStem;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const tmp = ar.allocator();

    // Validate & encode before touching disk or taking any lock.
    const line = try uf.Envelope.encode(tmp, payload);

    const fb_dir = try createPrivateDirIfMissing(io, data_root, "feedback");
    defer fb_dir.close(io);

    const lock_name = try std.fmt.allocPrint(tmp, "{s}.lock", .{stem});
    var lock_created = false;
    const lock_file = try openOrCreatePrivateRw(io, fb_dir, lock_name, &lock_created);
    defer lock_file.close(io);
    if (lock_created) try owner.syncDir(fb_dir);

    try lock_file.lock(io, .exclusive);
    defer lock_file.unlock(io);
    // Re-verify lock descriptor after acquisition in case metadata changed while waiting.
    try verifyFileFd(io, lock_file, owner.stat(lock_file.handle));

    const segments = try listSegmentsForStem(tmp, io, fb_dir, stem);
    var max_seq: u64 = 0;
    for (segments) |seg| {
        if (seg.seq) |s| max_seq = @max(max_seq, s);
    }

    const active_name = try std.fmt.allocPrint(tmp, "{s}.jsonl", .{stem});
    var active_created = false;
    var active_file = try openOrCreatePrivateRw(io, fb_dir, active_name, &active_created);
    var active_open = true;
    defer if (active_open) active_file.close(io);
    if (active_created) try owner.syncDir(fb_dir);

    // 1. Scan active segment: detect interior corruption, torn EOF tail, and active dedup/conflict.
    var good: u64 = 0;
    var dup_match: ?uf.Payload = null;
    {
        var lines: journal.Lines = .{ .file = active_file };
        defer lines.scratch.deinit(tmp);
        while (true) {
            const raw = lines.next(tmp, io) catch |err| switch (err) {
                error.RecordTooLarge => {
                    if (try lines.skip(io)) return error.CorruptFeedbackLog;
                    break;
                },
                else => return err,
            } orelse break;
            const env = uf.Envelope.decode(tmp, raw) catch |err| {
                if (err == error.OutOfMemory) return err;
                return error.CorruptFeedbackLog;
            };
            if (mem.eql(u8, env.payload.id(), payload.id())) {
                if (!uf.eqlPayload(env.payload, payload)) return error.ConflictingSubmissionId;
                if (dup_match == null) dup_match = env.payload;
            }
            good += raw.len + 1;
        }
    }

    // 2. Scan rotated segments of `<stem>` for idempotency / conflicting ID reuse.
    for (segments) |seg| {
        if (seg.seq == null) continue;
        const rot = try openPrivateRead(io, fb_dir, seg.name);
        defer rot.close(io);
        var lines: journal.Lines = .{ .file = rot };
        defer lines.scratch.deinit(tmp);
        while (true) {
            const raw = lines.next(tmp, io) catch |err| switch (err) {
                error.RecordTooLarge => {
                    if (!try lines.skip(io)) break;
                    continue;
                },
                else => return err,
            } orelse break;
            const env = uf.Envelope.decode(tmp, raw) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            if (mem.eql(u8, env.payload.id(), payload.id())) {
                if (!uf.eqlPayload(env.payload, payload)) return error.ConflictingSubmissionId;
                if (dup_match == null) dup_match = env.payload;
            }
        }
    }

    // Repair torn EOF tail on the active segment under lock before returning or appending.
    const file_len = try active_file.length(io);
    if (file_len > good) {
        try active_file.setLength(io, good);
        try active_file.sync(io);
    }

    if (dup_match) |existing| {
        return receiptFor(existing, true);
    }

    // 3. Rotate active segment when `good > 0` and adding this record would exceed `max_seg_bytes`.
    if (good > 0 and good + line.len + 1 > max_seg_bytes) {
        const next_seq = max_seq + 1;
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
        active_file = try createExclusivePrivateRw(io, fb_dir, active_name);
        active_open = true;
        try owner.syncDir(fb_dir);
        good = 0;
    }

    // 4. Append `line + "\n"` and sync; roll back on write/sync failure so `saved` is reported only post-sync.
    writeRecordLine(io, active_file, line, good) catch |err| {
        active_file.setLength(io, good) catch {};
        active_file.sync(io) catch {};
        return err;
    };

    return receiptFor(payload, false);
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

    if (openPrivateRead(io, route_dir, "route.json")) |existing| {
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
            const winner = try openPrivateRead(io, route_dir, "route.json");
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
    const file = openPrivateRead(io, route_dir, "route.json") catch |err| switch (err) {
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

const SessionCache = struct {
    a: A,
    io: Io,
    data_root: Io.Dir,
    sessions_dir: ?Io.Dir = null,
    sessions_checked: bool = false,
    map: std.StringHashMapUnmanaged(CachedSession) = .empty,
    routes: std.StringHashMapUnmanaged(?uf.RouteDescriptor) = .empty,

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

    fn getRoute(sc: *SessionCache, route_key: []const u8) !?uf.RouteDescriptor {
        if (!validRouteKey(route_key)) return null;
        if (sc.routes.get(route_key)) |hit| return hit;
        const desc = readRoute(sc.a, sc.io, sc.data_root, route_key) catch |err| switch (err) {
            error.InvalidRouteDescriptor, error.UnsupportedSchemaVersion => null,
            else => return err,
        };
        try sc.routes.put(sc.a, try sc.a.dupe(u8, route_key), desc);
        return desc;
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
        prov.route = try sc.getRoute(rk);
    }

    return .{ .binding = .bound, .provenance = prov };
}

fn dupeOptStr(a: A, s: ?[]const u8) !?[]const u8 {
    return if (s) |v| try a.dupe(u8, v) else null;
}

fn dupeObserved(a: A, obs: ?uf.Observed) !?uf.Observed {
    const o = obs orelse return null;
    return .{
        .head = o.head,
        .branch = try dupeOptStr(a, o.branch),
    };
}

fn dupeFeedbackRecord(a: A, fb: uf.FeedbackRecord) !uf.FeedbackRecord {
    return .{
        .id = try a.dupe(u8, fb.id),
        .ts_ms = fb.ts_ms,
        .source = fb.source,
        .rating = fb.rating,
        .kind = fb.kind,
        .note = try dupeOptStr(a, fb.note),
        .acceptance = fb.acceptance,
        .target = try fb.target.clone(a),
        .observed = try dupeObserved(a, fb.observed),
        .binding = fb.binding,
    };
}

fn dupeBindRecord(a: A, b: uf.BindRecord) !uf.BindRecord {
    return .{
        .id = try a.dupe(u8, b.id),
        .fb_id = try a.dupe(u8, b.fb_id),
        .ts_ms = b.ts_ms,
        .status = b.status,
        .target = if (b.target) |t| try t.clone(a) else null,
        .reason = try dupeOptStr(a, b.reason),
    };
}

fn dupeResolutionRecord(a: A, r: uf.ResolutionRecord) !uf.ResolutionRecord {
    return .{
        .id = try a.dupe(u8, r.id),
        .fb_id = try a.dupe(u8, r.fb_id),
        .ts_ms = r.ts_ms,
        .status = r.status,
        .proposal_id = try dupeOptStr(a, r.proposal_id),
        .ref = try dupeOptStr(a, r.ref),
        .note = try dupeOptStr(a, r.note),
    };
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
    return .{
        .model = try dupeOptStr(a, p.model),
        .route_key = try dupeOptStr(a, p.route_key),
        .served_model = try dupeOptStr(a, p.served_model),
        .system_fingerprint = try dupeOptStr(a, p.system_fingerprint),
        .effective_prompt_hash = try dupeOptStr(a, p.effective_prompt_hash),
        .profile_hash = try dupeOptStr(a, p.profile_hash),
        .run_purpose = p.run_purpose,
        .effort = p.effort,
        .mixed_models = p.mixed_models,
        .route = if (p.route) |r| try dupeRouteDescriptor(a, r) else null,
    };
}

fn dupeEntryView(a: A, v: EntryView) !EntryView {
    const res = try a.alloc(uf.ResolutionRecord, v.folded.resolutions.len);
    for (v.folded.resolutions, res) |src, *dst| dst.* = try dupeResolutionRecord(a, src);
    return .{
        .stem = try a.dupe(u8, v.stem),
        .folded = .{
            .feedback = try dupeFeedbackRecord(a, v.folded.feedback),
            .binding = v.folded.binding,
            .target = try v.folded.target.clone(a),
            .latest_bind = if (v.folded.latest_bind) |b| try dupeBindRecord(a, b) else null,
            .resolutions = res,
        },
        .binding = v.binding,
        .provenance = try dupeProvenance(a, v.provenance),
    };
}

const LoadedSegment = struct {
    stem: []const u8,
    seq: ?u64,
    mtime_ns: i96,
    payloads: []const uf.Payload,
};

const LoadedStem = struct {
    stem: []const u8,
    segments: []const LoadedSegment,
    folded: []const uf.FoldedEntry,
    skipped_corrupt: usize,
};

fn readSegmentFile(a: A, io: Io, fb_dir: Io.Dir, stem: []const u8, seg: SegmentInfo, skipped_corrupt: *usize) !LoadedSegment {
    const file = try openPrivateRead(io, fb_dir, seg.name);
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
        .stem = stem,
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

/// Lock-free read-only query across rotated + active segments of the requested scope.
/// Returned entries live in `arena`; temporary buffers use `gpa`.
pub fn query(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: QueryOptions) !QueryResult {
    switch (opts.scope) {
        .stem => |s| if (!validStem(s)) return error.InvalidStem,
        .all => {},
    }
    const fb_dir = openPrivateDir(io, data_root, "feedback") catch |err| switch (err) {
        error.FileNotFound => return .{ .entries = &.{} },
        else => return err,
    };
    defer fb_dir.close(io);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    const stems = try resolveScopeStems(tmp, io, fb_dir, opts.scope);
    var sc: SessionCache = .{ .a = tmp, .io = io, .data_root = data_root };
    defer sc.deinit();

    var out: std.ArrayList(EntryView) = .empty;
    var skipped: usize = 0;

    for (stems) |stem| {
        const loaded = try loadStem(tmp, io, fb_dir, stem);
        skipped += loaded.skipped_corrupt;
        for (loaded.folded) |fe| {
            if (opts.since_ms) |since| if (fe.feedback.ts_ms < since) continue;
            if (opts.open_only and !fe.isOpen()) continue;
            const ev = try resolveEvidence(tmp, &sc, stem, fe);
            const view: EntryView = .{
                .stem = stem,
                .folded = fe,
                .binding = ev.binding,
                .provenance = ev.provenance,
            };
            try out.append(arena, try dupeEntryView(arena, view));
        }
    }

    mem.sort(EntryView, out.items, {}, entryNewer);
    return .{
        .entries = out.items,
        .skipped_corrupt = skipped,
    };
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

    var sc: SessionCache = .{ .a = tmp, .io = io, .data_root = data_root };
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

    pub fn jsonStringify(r: ExportRecord, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(ExportRecord).@"struct".field_names) |name| {
            const field = @field(r, name);
            if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
                try j.objectField(name);
                try j.write(field);
            }
        }
        try j.endObject();
    }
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

pub const ExplicitSegments = struct {
    segments: []ExportSegment,
    skipped_corrupt: usize = 0,
};

pub fn dupeExportRecord(a: A, r: ExportRecord) !ExportRecord {
    return .{
        .v = r.v,
        .stem = try a.dupe(u8, r.stem),
        .payload = try dupePayload(a, r.payload),
        .effective_binding = r.effective_binding,
        .effective_status = r.effective_status,
        .open = r.open,
        .provenance = if (r.provenance) |p| try dupeProvenance(a, p) else null,
    };
}

/// Collect and render redacted explicit feedback segments into `tmp` using the caller's
/// `redactor` (augmenting it with `key_names`/`private_env` from every peeked session and
/// finalizing it before rendering). Shared by `exportExplicit` and `signals.exportBundle`.
pub fn collectExplicitSegments(tmp: A, io: Io, data_root: Io.Dir, opts: ExportOptions, redactor: *Redactor) !ExplicitSegments {
    switch (opts.scope) {
        .stem => |s| if (!validStem(s)) return error.InvalidStem,
        .all => {},
    }
    const fb_dir = openPrivateDir(io, data_root, "feedback") catch |err| switch (err) {
        error.FileNotFound => {
            redactor.finalize();
            return .{ .segments = &.{} };
        },
        else => return err,
    };
    defer fb_dir.close(io);

    const stems = try resolveScopeStems(tmp, io, fb_dir, opts.scope);
    var sc: SessionCache = .{ .a = tmp, .io = io, .data_root = data_root };
    defer sc.deinit();

    const FoldedMeta = struct {
        included: bool,
        binding: uf.BindState,
        status: ?uf.ResolutionStatus,
        open: bool,
        provenance: Provenance,
    };

    var loaded_stems: std.ArrayList(LoadedStem) = .empty;
    var stem_maps: std.ArrayList(std.StringHashMapUnmanaged(FoldedMeta)) = .empty;
    var skipped: usize = 0;

    for (stems) |stem| {
        const loaded = try loadStem(tmp, io, fb_dir, stem);
        skipped += loaded.skipped_corrupt;
        var map: std.StringHashMapUnmanaged(FoldedMeta) = .empty;
        for (loaded.folded) |fe| {
            var included = true;
            if (opts.since_ms) |since| if (fe.feedback.ts_ms < since) {
                included = false;
            };
            if (opts.open_only and !fe.isOpen()) included = false;
            const ev = if (included) blk: {
                // Also harvest session private_env/key_names for pending/unbound records that name a session.
                if (fe.binding != .bound) {
                    if (fe.target.session_id) |sid| {
                        const pkey = fe.target.project_key orelse (if (validProjectKey(stem)) stem else null);
                        if (pkey) |pk| _ = try sc.get(pk, sid);
                    }
                }
                break :blk try resolveEvidence(tmp, &sc, stem, fe);
            } else EvidenceOutcome{ .binding = fe.binding };
            try map.put(tmp, fe.feedback.id, .{
                .included = included,
                .binding = ev.binding,
                .status = fe.status(),
                .open = fe.isOpen(),
                .provenance = ev.provenance,
            });
        }
        try loaded_stems.append(tmp, loaded);
        try stem_maps.append(tmp, map);
    }

    // Collect `key_names` and `private_env` from every peeked session for redaction.
    var sess_it = sc.map.valueIterator();
    while (sess_it.next()) |cached| {
        if (cached.salvage.root()) |root| {
            for (root.key_names) |name| try redactor.addKey(name, opts.secrets.env);
        }
        if (cached.salvage.meta) |meta| {
            for (meta.private_env) |name| try redactor.addKey(name, opts.secrets.env);
        }
    }
    redactor.finalize();

    // Render redacted JSONL per segment.
    var segs: std.ArrayList(ExportSegment) = .empty;
    for (loaded_stems.items, stem_maps.items) |loaded, *map| {
        for (loaded.segments) |seg| {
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
                const meta = map.get(fb_id);
                if (meta) |info| {
                    if (!info.included) continue;
                } else if (opts.since_ms != null or opts.open_only) {
                    continue;
                }

                const redacted_payload = try redactor.redactPayload(tmp, payload);
                var rec: ExportRecord = .{
                    .stem = loaded.stem,
                    .payload = redacted_payload,
                };
                if (payload == .feedback) {
                    if (meta) |info| {
                        rec.effective_binding = info.binding;
                        rec.effective_status = info.status;
                        rec.open = info.open;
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
                .stem = loaded.stem,
                .seq = seg.seq,
                .mtime_ns = seg.mtime_ns,
                .min_ts_ms = min_ts,
                .max_ts_ms = max_ts,
                .records = recs.items,
                .jsonl = buf.written(),
            });
        }
    }

    return .{
        .segments = segs.items,
        .skipped_corrupt = skipped,
    };
}

/// Lock-free explicit feedback export with redaction and whole-segment truncation.
/// Enforces RFC v2 §8 bounds (`<= 200` newest segments, `<= 1 MiB` JSONL) and never reads `blobs/` or `credentials`.
pub fn exportExplicit(gpa: A, arena: A, io: Io, data_root: Io.Dir, opts: ExportOptions) !ExportResult {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var redactor: Redactor = .{ .a = tmp };
    try redactor.addSecrets(opts.secrets);
    const collected = try collectExplicitSegments(tmp, io, data_root, opts, &redactor);
    const segs = collected.segments;
    const skipped = collected.skipped_corrupt;

    mem.sort(ExportSegment, segs, {}, ExportSegment.newestFirst);

    // Whole-segment truncation: select contiguous newest prefix fitting <= 200 segments and <= 1 MiB.
    var take: usize = 0;
    var total_bytes: usize = 0;
    var total_records: usize = 0;
    for (segs) |seg| {
        if (take >= uf.max_export_segments or total_bytes + seg.jsonl.len > uf.max_export_bytes) break;
        take += 1;
        total_bytes += seg.jsonl.len;
        total_records += seg.records.len;
    }

    const truncated = take < segs.len;
    const omitted_segments = segs.len - take;
    var omitted_records: usize = 0;
    for (segs[take..]) |seg| omitted_records += seg.records.len;

    const jsonl_out = try arena.alloc(u8, total_bytes);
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
        .skipped_corrupt = skipped,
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

/// Atomically create a new `0600` export file without following symlinks or clobbering
/// an existing entry, and verify the descriptor through `hanu_ownership`.
pub fn writeExportFile(io: Io, dir: Io.Dir, name: []const u8, bytes: []const u8) !void {
    if (name.len == 0 or mem.findScalar(u8, name, '/') != null or mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) {
        return error.InvalidPath;
    }
    if (!owner.owned(dir.handle)) return error.UnsafeDirectory;
    const sync_dir = try dir.openDir(io, ".", .{ .iterate = true });
    defer sync_dir.close(io);
    try fs.create(io, sync_dir, name, bytes);
    const f = try openPrivateRead(io, sync_dir, name);
    f.close(io);
}

/// Write an exported payload to `path` (`0600`, no symlink following, no clobber, ownership-checked).
pub fn writeExportPath(io: Io, path: []const u8, bytes: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    const base = Io.Dir.path.basename(path);
    const parent_path = Io.Dir.path.dirname(path) orelse ".";
    const parent = if (Io.Dir.path.isAbsolute(parent_path))
        Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.UnsafeDirectory,
            else => return err,
        }
    else
        Io.Dir.cwd().openDir(io, parent_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.UnsafeDirectory,
            else => return err,
        };
    defer parent.close(io);
    try writeExportFile(io, parent, base, bytes);
}

// White-box unit tests for internal descriptor ownership and small-threshold rotation boundaries
// (keeping public API free of `*_with` test hooks per DESIGN §0).

test "feedback internal: foreign owner rejected for files and directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir = try createPrivateDirIfMissing(t.io, tmp.dir, "feedback");
    defer dir.close(t.io);
    var created = false;
    const file = try openOrCreatePrivateRw(t.io, dir, "_global.jsonl", &created);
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
