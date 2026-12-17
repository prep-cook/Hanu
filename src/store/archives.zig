//! Archive names are data. Only traverse pinned directories and canonical leaves.
const std = @import("std");
const Io = std.Io;
const S = @import("session.zig");
const m = @import("hanu_model");
const Names = std.StringHashMap(void);

pub fn isBackground(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "artifacts/bg/");
}

fn recognized(leaf: []const u8) bool {
    const stem = std.mem.cutSuffix(u8, leaf, ".log") orelse return false;
    const pair = std.mem.cutScalar(u8, stem, '-') orelse return false;
    if (pair[0].len == 0 or pair[0][0] == '0' or !m.task.validHex(pair[1], 64)) return false;
    for (pair[0]) |ch| if (!std.ascii.isDigit(ch)) return false;
    _ = std.fmt.parseUnsigned(u64, pair[0], 10) catch return false;
    return true;
}

fn sweep(io: Io, dir: Io.Dir, keep: Names) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !recognized(entry.name) or keep.contains(entry.name)) continue;
        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .file or st.nlink != 1 or st.inode != entry.inode) continue;
        dir.deleteFile(io, entry.name) catch continue;
    }
}

pub fn collect(s: *const S) !void {
    if (s.meta.intents.len != 0) return;
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var foreground = Names.init(a);
    var background = Names.init(a);
    for (s.meta.pending_bg) |p| {
        var buf: [128]u8 = undefined;
        try background.put(try a.dupe(u8, Io.Dir.path.basename(try m.task.archivePath(&buf, p.id))), {});
    }
    var start: usize = 0;
    for (s.ends.items) |end| {
        const batch = s.nodes.items[start .. @backingInt(end) + 1];
        start += batch.len;
        if (!s.meta.published(end)) continue;
        for (batch) |node| switch (node.kind) {
            .tool_exec => |tool| if (tool.spill_path) |path| {
                const names = if (isBackground(path)) &background else &foreground;
                try names.put(Io.Dir.path.basename(path), {});
            },
            .background_result => |r| if (r.archive) |path| try background.put(Io.Dir.path.basename(path), {}),
            else => {},
        };
    }
    const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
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

pub fn copy(io: Io, dir: Io.Dir, leaf: []const u8, input: Io.File, size: u64, remaining: usize, meta_bytes: u64) !void {
    const cloned = if (os == .macos) blk: {
        var name: [Io.Dir.max_name_bytes:0]u8 = undefined;
        const z = try std.fmt.bufPrintSentinel(&name, "{s}", .{leaf}, 0);
        break :blk fclonefileat(input.handle, dir.handle, z.ptr, 0) == 0;
    } else false;
    const output = if (cloned) S.fs.regular(io, dir, leaf) catch |err| {
        dir.deleteFile(io, leaf) catch {};
        return err;
    } else try dir.createFile(io, leaf, .{ .exclusive = true, .permissions = S.fs.private });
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
    try S.fs.syncDir(dir);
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
