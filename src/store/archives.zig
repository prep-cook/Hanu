//! Archive names are data. Only traverse pinned directories and canonical leaves.
const std = @import("std");
const Io = std.Io;
const fs = @import("files.zig");
const owner = @import("hanu_ownership");
const mem = std.mem;
const m = @import("hanu_model");
const Names = std.StringHashMap(void);

fn isBackground(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "artifacts/bg/");
}

/// A legacy foreground ref can include a directory prefix. Use only its basename.
pub const Ref = struct {
    leaf: []const u8,
    bg: bool,
    canonical: bool,

    pub fn parse(path: []const u8) !Ref {
        const leaf = Io.Dir.path.basename(path);
        const stem = mem.cutSuffix(u8, leaf, ".log") orelse return error.InvalidArtifact;
        const epoch, const hash = mem.cutScalar(u8, stem, '-') orelse return error.InvalidArtifact;
        _ = std.fmt.parseUnsigned(u64, epoch, 10) catch return error.InvalidArtifact;
        _ = m.BlobHash.parse(hash) catch return error.InvalidArtifact;
        const digits = for (epoch) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else true;
        const bg = isBackground(path);
        const exact = !bg or mem.eql(u8, path["artifacts/bg/".len..], leaf);
        return .{ .leaf = leaf, .bg = bg, .canonical = exact and digits and epoch.len > 0 and epoch[0] != '0' and m.task.validHex(hash, 64) };
    }

    pub fn open(ref: Ref, io: Io, dir: Io.Dir) !Io.File {
        const artifacts = try dir.openDir(io, "artifacts", .{ .follow_symlinks = false });
        defer artifacts.close(io);
        if (!ref.bg) return fs.regular(io, artifacts, ref.leaf);
        if (!ref.canonical) return error.InvalidArtifact;
        const bg = try artifacts.openDir(io, "bg", .{ .follow_symlinks = false });
        defer bg.close(io);
        const f = try fs.regular(io, bg, ref.leaf);
        errdefer f.close(io);
        if ((try f.stat(io)).nlink != 1) return error.InvalidArtifact;
        return f;
    }
};

/// Create only a derived, exclusive leaf. Workers borrow the session directory until joined.
pub fn createBackgroundArchive(io: Io, dir: Io.Dir, id: []const u8) !Io.File {
    var buf: [128]u8 = undefined;
    const leaf = Io.Dir.path.basename(try m.task.archivePath(&buf, id));
    const artifacts = try dir.createDirPathOpen(io, "artifacts", fs.create_dirs);
    defer artifacts.close(io);
    const bg = try artifacts.createDirPathOpen(io, "bg", fs.create_dirs);
    defer bg.close(io);
    if ((try bg.stat(io)).permissions.toMode() & 0o5777 != owner.private_dir.toMode()) return error.InvalidArtifact;
    const f = try bg.createFile(io, leaf, .{ .exclusive = true, .permissions = owner.private_file });
    errdefer f.close(io);
    const stat = try f.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o7777 != owner.private_file.toMode()) return error.InvalidArtifact;
    try owner.syncDir(bg);
    try owner.syncDir(artifacts);
    return f;
}

/// Rename the verified leaf, never copying or reopening it for writing. The caller
/// retains the streaming descriptor (and its offset) through terminal verification.
pub fn adoptArchive(io: Io, dir: Io.Dir, file: Io.File, source: []const u8, id: []const u8, bytes: u64) !void {
    const ref = try Ref.parse(source);
    if (ref.bg or !ref.canonical) return error.InvalidArtifact;
    const artifacts = try dir.openDir(io, "artifacts", fs.create_dirs.open_options);
    defer artifacts.close(io);
    const bg = try artifacts.createDirPathOpen(io, "bg", fs.create_dirs);
    defer bg.close(io);
    if ((try bg.stat(io)).permissions.toMode() & 0o5777 != owner.private_dir.toMode()) return error.InvalidArtifact;
    var buf: [128]u8 = undefined;
    const leaf = Io.Dir.path.basename(try m.task.archivePath(&buf, id));
    try verifyPinned(io, artifacts, ref.leaf, file, bytes);
    try artifacts.renamePreserve(ref.leaf, bg, leaf, io);
    try verifyPinned(io, bg, leaf, file, bytes);
    try owner.syncDir(bg);
    try owner.syncDir(artifacts);
}

fn verifyPinned(io: Io, dir: Io.Dir, leaf: []const u8, file: Io.File, bytes: u64) !void {
    const named = try dir.statFile(io, leaf, .{ .follow_symlinks = false });
    const pinned = try file.stat(io);
    if (named.kind != .file or named.inode != pinned.inode or pinned.nlink != 1 or pinned.permissions.toMode() & 0o7777 != owner.private_file.toMode() or pinned.size != bytes) return error.InvalidArtifact;
}

pub fn openArchiveAt(io: Io, dir: Io.Dir, path: []const u8) !Io.File {
    return (try Ref.parse(path)).open(io, dir);
}

fn sweep(io: Io, dir: Io.Dir, keep: Names) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or keep.contains(entry.name) or !(Ref.parse(entry.name) catch continue).canonical) continue;
        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file or st.nlink != 1 or st.inode != entry.inode) continue;
        dir.deleteFile(io, entry.name) catch continue;
    }
}

/// Remove archives no published node names. `held` results are not published yet.
pub fn collect(s: anytype, held: []const m.ToolExec) !void {
    if (s.meta.intents.len != 0) return;
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var foreground = Names.init(a);
    var background = Names.init(a);
    for (s.meta.pending_bg) |p| {
        var buf: [128]u8 = undefined;
        if ((try m.task.Id.parse(p.id)).op == m.task.handover_op) {
            const h = (try s.tree().get(p.origin_head)).kind.bash_handover;
            try foreground.put(try a.print("{d}-{s}.log", .{ p.origin_epoch, m.BlobHash.of(h.call_id).hex() }), {});
        }
        try background.put(try a.dupe(u8, Io.Dir.path.basename(try m.task.archivePath(&buf, p.id))), {});
    }
    for (held) |tool| if (tool.spill_path) |path| try foreground.put(Io.Dir.path.basename(path), {});
    var start: usize = 0;
    for (s.ends.items) |end| {
        const batch = s.nodes.items[start .. @backingInt(end) + 1];
        start += batch.len;
        if (!s.meta.published(end)) continue;
        for (batch) |node| switch (node.kind) {
            .tool_exec, .user_message => if (node.kind.ran()) |tool| if (tool.spill_path) |path| {
                const names = if (isBackground(path)) &background else &foreground;
                try names.put(Io.Dir.path.basename(path), {});
            },
            .background_result => |r| if (r.archive) |path| try background.put(Io.Dir.path.basename(path), {}),
            else => {},
        };
    }
    const options = fs.create_dirs.open_options;
    const dir = try s.dir.openDir(s.io, "artifacts", options);
    defer dir.close(s.io);
    try sweep(s.io, dir, foreground);
    const bg = try dir.openDir(s.io, "bg", options);
    defer bg.close(s.io);
    try sweep(s.io, bg, background);
}

const builtin = @import("builtin");
const os = builtin.os.tag;
const linux = std.os.linux;

// fstatfs isn't wrapped by std.Io. Only the common counters are needed.
const LinuxStat = extern struct {
    kind: u64,
    block: u64,
    blocks: u64,
    free: u64,
    available: u64,
    files: u64,
    unused: u64,
    rest: [16]u64,
};
const DarwinStat = extern struct {
    block: u32,
    iosize: i32,
    blocks: u64,
    free: u64,
    available: u64,
    files: u64,
    unused: u64,
    rest: [4096]u8,
};
extern "c" fn fstatfs(c_int, *DarwinStat) c_int;
extern "c" fn @"fstatfs$INODE64"(c_int, *DarwinStat) c_int;
extern "c" fn fclonefileat(c_int, c_int, [*:0]const u8, u32) c_int;

fn checkSpace(st: anytype, bytes: u64, entries: u64) !void {
    if (st.block == 0 or (st.files != 0 and st.unused < entries)) return error.NoSpaceLeft;
    const data = try std.math.divCeil(u64, bytes, st.block);
    if (st.available < data or st.available - data < entries) return error.NoSpaceLeft;
}

pub fn reserve(dir: Io.Dir, bytes: u64, entries: u64) !void {
    if (os == .linux and @sizeOf(usize) == 8) {
        var st: LinuxStat = undefined;
        if (linux.syscall2(.fstatfs, @intCast(dir.handle), @intFromPtr(&st)) != 0) return error.SpaceCheckFailed;
        try checkSpace(st, bytes, entries);
    } else if (os == .macos) {
        var st: DarwinStat = undefined;
        const stat = if (builtin.cpu.arch == .x86_64) @"fstatfs$INODE64" else fstatfs;
        if (stat(dir.handle, &st) != 0) return error.SpaceCheckFailed;
        try checkSpace(st, bytes, entries);
    }
}

/// Retain the validated relative path for the launcher's single diagnostic.
pub const ForkFailure = struct {
    path: [Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
};

/// The recorded archive size. An older record of an incomplete log gives only
/// the bytes observed, so any shorter file matches it.
pub const Size = union(enum) { exact: u64, at_most: u64 };

pub fn copyArchive(io: Io, src: Io.Dir, dst: Io.Dir, path: []const u8, recorded: Size, failure: *ForkFailure, remaining: usize, meta_bytes: u64) !void {
    const ref = try Ref.parse(path);
    const input = try ref.open(io, src);
    defer input.close(io);
    const sub = if (ref.bg) "artifacts/bg" else "artifacts";
    const before = try input.stat(io);
    failure.len = (try std.fmt.bufPrint(&failure.path, "{s}/{s}", .{ sub, ref.leaf })).len;
    const size = before.size;
    if (switch (recorded) {
        .exact => |n| size != n,
        .at_most => |n| size > n,
    }) return error.ArchiveSizeMismatch;
    const root = try dst.createDirPathOpen(io, "artifacts", fs.create_dirs);
    defer root.close(io);
    const dir = if (ref.bg) try root.createDirPathOpen(io, "bg", fs.create_dirs) else root;
    defer if (ref.bg) dir.close(io);
    try copy(io, dir, ref.leaf, input, size, remaining, meta_bytes);
    errdefer dir.deleteFile(io, ref.leaf) catch {};
    const current = try ref.open(io, src);
    defer current.close(io);
    const after = try current.stat(io);
    if (before.inode != after.inode or before.mtime.nanoseconds != after.mtime.nanoseconds or after.size != size) return error.ArchiveSizeMismatch;
    if (ref.bg) try owner.syncDir(root);
    try owner.syncDir(dst);
    failure.len = 0;
}

fn copy(io: Io, dir: Io.Dir, leaf: []const u8, input: Io.File, size: u64, remaining: usize, meta_bytes: u64) !void {
    const cloned = if (os == .macos) blk: {
        var name: [Io.Dir.max_name_bytes:0]u8 = undefined;
        const z = try std.fmt.bufPrintSentinel(&name, "{s}", .{leaf}, 0);
        break :blk fclonefileat(input.handle, dir.handle, z.ptr, 0) == 0;
    } else false;
    const output = if (cloned) fs.regular(io, dir, leaf) catch |err| {
        dir.deleteFile(io, leaf) catch {};
        return err;
    } else try dir.createFile(io, leaf, .{ .exclusive = true, .permissions = owner.private_file });
    defer output.close(io);
    errdefer dir.deleteFile(io, leaf) catch {};
    // Linux FICLONE takes the source fd by value.
    if (!cloned and !(os == .linux and linux.ioctl(output.handle, 0x40049409, @intCast(input.handle)) == 0)) {
        try reserve(dir, std.math.add(u64, size, meta_bytes) catch return error.NoSpaceLeft, remaining);
        var buf: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (offset < size) {
            const n = try input.readPositional(io, &.{buf[0..@min(buf.len, size - offset)]}, offset);
            if (n == 0) return error.ArchiveSizeMismatch;
            try output.writeStreamingAll(io, buf[0..n]);
            offset += n;
        }
    }
    const stat = try output.stat(io);
    if (stat.size != size or stat.nlink != 1) return error.ArchiveSizeMismatch;
    try output.sync(io);
    try owner.syncDir(dir);
}

test "S1 fork reserves inodes and rounded copy blocks" {
    var st: LinuxStat = undefined;
    st.block = 4096;
    st.files = 100;
    st.unused = 1;
    st.available = 4;
    try std.testing.expectError(error.NoSpaceLeft, checkSpace(st, 1, 2));
    st.unused = 2;
    try std.testing.expectError(error.NoSpaceLeft, checkSpace(st, 8193, 2));
    try checkSpace(st, 8192, 2);
}
