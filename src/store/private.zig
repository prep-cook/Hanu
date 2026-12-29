//! Owner-checked storage primitives shared by private logs and model routes.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const owner = @import("hanu_ownership");
const fs = @import("files.zig");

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

fn verifyFileFd(io: Io, file: Io.File, ost: ?owner.Stat) !Io.File.Stat {
    const st = ost orelse return error.UnsafeFile;
    if (st.uid != owner.euid()) return error.UnsafeFile;
    if ((st.mode & 0o7777) != owner.private_file.toMode()) return error.UnsafeFile;
    const fst = file.stat(io) catch return error.UnsafeFile;
    if (fst.kind != .file or fst.nlink > 1) return error.UnsafeFile;
    if ((fst.permissions.toMode() & 0o7777) != owner.private_file.toMode()) return error.UnsafeFile;
    if (fst.nlink == 0) return error.FileReplaced;
    return fst;
}

pub fn openDir(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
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

pub fn createDirIfMissing(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
    var created = true;
    parent.createDir(io, name, owner.private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => created = false,
        else => return err,
    };
    const dir = try openDir(io, parent, name);
    errdefer dir.close(io);
    if (created) {
        const sync_parent = try parent.openDir(io, ".", .{ .iterate = true });
        defer sync_parent.close(io);
        try owner.syncDir(sync_parent);
    }
    return dir;
}

const Mode = enum { read, write, create };
const CheckedFile = struct { file: Io.File, size: u64 };

fn openOnce(io: Io, dir: Io.Dir, name: []const u8, mode: Mode) !CheckedFile {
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
    const stat = try verifyFileFd(io, file, owner.stat(fd));
    if (create) try owner.syncDir(dir);
    return .{ .file = file, .size = stat.size };
}

// Rename can unlink an otherwise safe descriptor between openat and fstat.
// Reopen readers only; a genuinely missing path is still FileNotFound.
fn openChecked(io: Io, dir: Io.Dir, name: []const u8, mode: Mode) !CheckedFile {
    for (0..4) |_| {
        return openOnce(io, dir, name, mode) catch |err| {
            if (mode == .read and err == error.FileReplaced) continue;
            return err;
        };
    }
    return error.FileReplaced;
}

pub fn openFd(io: Io, dir: Io.Dir, name: []const u8, mode: Mode) !Io.File {
    return (try openChecked(io, dir, name, mode)).file;
}

/// Atomic JSON files are immutable once published. Use the verified stat,
/// not a second link-count check that could race another replacement.
pub fn readBytes(a: A, io: Io, dir: Io.Dir, name: []const u8, limit: usize) ![]const u8 {
    const checked = try openChecked(io, dir, name, .read);
    defer checked.file.close(io);
    if (checked.size < 2 or checked.size > limit) return error.UnsafeFile;
    const bytes = try a.alloc(u8, @intCast(checked.size));
    errdefer a.free(bytes);
    if (try checked.file.readPositionalAll(io, bytes, 0) != bytes.len) return error.FileChanged;
    return bytes;
}

/// Retry once if rotation wins the race between exclusive creation and open.
fn openForAppend(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    for (0..2) |_| {
        return openFd(io, dir, name, .create) catch |err| switch (err) {
            error.PathAlreadyExists => openFd(io, dir, name, .write) catch |open_err| switch (open_err) {
                error.FileNotFound => continue,
                else => return open_err,
            },
            else => return err,
        };
    }
    return error.OpenFailed;
}

/// Store-internal lock on a permanent private file. Recheck metadata after waiting.
pub fn lock(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const file = try openForAppend(io, dir, name);
    errdefer file.close(io);
    try file.lock(io, .exclusive);
    errdefer file.unlock(io);
    _ = try verifyFileFd(io, file, owner.stat(file.handle));
    return file;
}

pub fn subdir(io: Io, parent: Io.Dir, name: []const u8, create: bool) !Io.Dir {
    return if (create) createDirIfMissing(io, parent, name) else openDir(io, parent, name);
}

pub fn modelDir(io: Io, root: Io.Dir, route: []const u8, create: bool) !Io.Dir {
    if (!m.BlobHash.validHex(route)) return error.InvalidRouteKey;
    const models = try subdir(io, root, "models", create);
    defer models.close(io);
    return subdir(io, models, route, create);
}

pub const max_route_bytes = 16 * 1024;
const RouteDescriptor = m.user_feedback.RouteDescriptor;

/// Read and verify `models/<route_key>/route.json`, or return `null` if absent.
/// Decoded strings live in `a` (pass an arena).
pub fn readRoute(a: A, io: Io, data_root: Io.Dir, route_key: []const u8) !?RouteDescriptor {
    const route_dir = modelDir(io, data_root, route_key, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer route_dir.close(io);
    const bytes = readBytes(a, io, route_dir, "route.json", max_route_bytes) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer a.free(bytes);
    const desc = std.json.parseFromSliceLeaky(RouteDescriptor, a, bytes, .{ .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.InvalidRouteDescriptor;
    };
    if (!mem.eql(u8, desc.route_key, route_key)) return error.InvalidRouteDescriptor;
    try desc.verify(a);
    return desc;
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
pub fn parseSegment(stem: []const u8, filename: []const u8) ?SegmentInfo {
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

pub fn listSegments(a: A, io: Io, dir: Io.Dir, stem: []const u8) ![]SegmentInfo {
    var list: std.ArrayList(SegmentInfo) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const parsed = parseSegment(stem, entry.name) orelse continue;
        try list.append(a, .{
            .name = try a.dupe(u8, entry.name),
            .seq = parsed.seq,
        });
    }
    mem.sort(SegmentInfo, list.items, {}, SegmentInfo.older);
    return list.items;
}

fn writeRecordLine(io: Io, file: Io.File, line: []const u8, offset: u64) !void {
    try file.writePositionalAll(io, line, offset);
    try file.writePositionalAll(io, "\n", offset + line.len);
    try file.sync(io);
}

/// Store-internal JSONL publication. The schema-specific scan validates records,
/// detects duplicates and returns the byte length of the last complete prefix.
pub fn appendSegmented(gpa: A, tmp: A, io: Io, dir: Io.Dir, stem: []const u8, line: []const u8, max_seg_bytes: u64, check: anytype) !void {
    const lock_file = try lock(io, dir, try tmp.print("{s}.lock", .{stem}));
    defer lock_file.close(io);
    defer lock_file.unlock(io);

    const segments = try listSegments(tmp, io, dir, stem);
    const active_name = try tmp.print("{s}.jsonl", .{stem});
    var active_file = try openForAppend(io, dir, active_name);
    var active_open = true;
    defer if (active_open) active_file.close(io);

    var good = try check.scanFile(gpa, io, active_file, true);
    var max_seq: u64 = 0;
    for (segments) |seg| {
        max_seq = @max(max_seq, seg.seq orelse continue);
        const rot = try openFd(io, dir, seg.name, .read);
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
        const rotated_name = try tmp.print("{s}.{d:0>6}.jsonl", .{ stem, next_seq });
        if (dir.statFile(io, rotated_name, .{ .follow_symlinks = false })) |_| {
            return error.UnsafeFile;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try dir.rename(active_name, dir, rotated_name, io);
        try owner.syncDir(dir);
        active_file.close(io);
        active_open = false;
        active_file = try openFd(io, dir, active_name, .create);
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

test "private storage: foreign owner rejected for files and directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir = try createDirIfMissing(t.io, tmp.dir, "feedback");
    defer dir.close(t.io);
    const file = try openForAppend(t.io, dir, "_global.jsonl");
    defer file.close(t.io);

    try verifyDirFd(t.io, dir, owner.stat(dir.handle));
    _ = try verifyFileFd(t.io, file, owner.stat(file.handle));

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
