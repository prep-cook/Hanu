//! Publication primitives for the session store. Rename alone is not durable.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const m = @import("hanu_model");
const owner = @import("hanu_ownership");

pub const private = owner.private_file;
pub const syncDir = owner.syncDir;
pub const create_dirs: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true, .follow_symlinks = false }, .permissions = owner.private_dir };

pub fn atomic(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = private });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
    try syncDir(dir);
}

pub const Identity = struct { device: u64, inode: u64 };
pub const Stamp = struct {
    file: Identity,
    size: u64,
    mtime_ns: i96,

    /// Io.File.Stat omits the device. Get both parts of the identity in
    /// the same no-follow lookup as size and mtime, without opening the file.
    pub fn read(dir: Io.Dir, path: [:0]const u8, kind: Io.File.Kind) !Stamp {
        var device: u64 = undefined;
        const stat = if (@import("builtin").os.tag == .linux) blk: {
            const linux = std.os.linux;
            var raw: linux.Statx = undefined;
            switch (linux.errno(linux.statx(dir.handle, path.ptr, linux.AT.SYMLINK_NOFOLLOW, Io.Threaded.linux_statx_request, &raw))) {
                .SUCCESS => {},
                .NOENT => return error.FileNotFound,
                else => return error.StatFailed,
            }
            device = (@as(u64, raw.dev_major) << 32) | raw.dev_minor;
            break :blk try Io.Threaded.statFromLinux(&raw);
        } else blk: {
            var raw: posix.Stat = undefined;
            switch (posix.errno(posix.system.fstatat(dir.handle, path.ptr, &raw, posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => {},
                .NOENT => return error.FileNotFound,
                else => return error.StatFailed,
            }
            device = @bitCast(@as(i64, raw.dev));
            break :blk Io.Threaded.statFromPosix(&raw);
        };
        if (stat.kind != kind) return error.WrongKind;
        return .{ .file = .{ .device = device, .inode = stat.inode }, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

/// Read an already owner-checked private descriptor. Reject unsafe sizes before allocation.
pub fn readPrivate(a: std.mem.Allocator, io: Io, file: Io.File, min: usize, max: usize) ![]const u8 {
    const st = try file.stat(io);
    if (st.kind != .file or st.nlink != 1 or st.permissions.toMode() & 0o7777 != private.toMode() or st.size < min or st.size > max) return error.UnsafeFile;
    const bytes = try a.alloc(u8, @intCast(st.size));
    errdefer a.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.FileChanged;
    return bytes;
}

pub const Read = struct { bytes: []const u8, oversize: bool, mtime_ns: i96 = 0 };

// Nonblocking/no-follow open before fstat: a replaced FIFO must never hang the store.
pub fn regular(io: Io, dir: Io.Dir, path: []const u8) !Io.File {
    const flags: posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fd = posix.openat(dir.handle, path, flags, 0) catch |err| switch (err) {
        error.SymLinkLoop => return error.NotRegular,
        error.FileNotFound, error.NameTooLong, error.AccessDenied, error.PermissionDenied => return err,
        else => return error.OpenFailed,
    };
    const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer f.close(io);
    if ((try f.stat(io)).kind != .file) return error.NotRegular;
    return f;
}

pub fn bounded(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, max: usize) !Read {
    const f = try regular(io, dir, path);
    defer f.close(io);
    const stat = try f.stat(io);
    const buf = try a.alloc(u8, @intCast(@min(max, stat.size)));
    errdefer a.free(buf);
    const n = try f.readPositionalAll(io, buf, 0);
    if (n != buf.len or (try f.length(io)) != stat.size) return error.FileChanged;
    return .{ .bytes = buf, .oversize = stat.size > max, .mtime_ns = stat.mtime.toNanoseconds() };
}

pub fn readNote(a: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8, start_ns: i96) !?[]const u8 {
    const note = bounded(a, io, dir, name, 32 * 1024) catch return null;
    if (note.mtime_ns < start_ns) return null;
    var text = note.bytes;
    if (note.oversize and text.len != 0) {
        var i = text.len - 1;
        while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        if (i + width > text.len) text = text[0..i];
    }
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    return if (note.oversize) try a.print("{s}\n[truncated]", .{text}) else text;
}

test "note refuses links and stale files and truncates a MiB at a UTF-8 boundary" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try a.alloc(u8, 1024 * 1024);
    @memset(data, 'a');
    @memcpy(data[32767..][0..3], "界");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "note", .data = data });
    try tmp.dir.symLink(t.io, "note", "link", .{});
    try t.expect(try readNote(a, t.io, tmp.dir, "link", 0) == null);
    try t.expect(try readNote(a, t.io, tmp.dir, "note", std.math.maxInt(i96)) == null);
    const note = (try readNote(a, t.io, tmp.dir, "note", 0)).?;
    try t.expect(std.unicode.utf8ValidateSlice(note) and note.len < 32800 and std.mem.endsWith(u8, note, "[truncated]"));
}

pub fn readBlob(a: std.mem.Allocator, io: Io, dir: Io.Dir, h: m.BlobHash, max: usize) ![]const u8 {
    const r = try bounded(a, io, dir, &h.hex(), max);
    errdefer a.free(r.bytes);
    if (r.oversize or !m.BlobHash.of(r.bytes).eql(h)) return error.BlobMismatch;
    return r.bytes;
}
