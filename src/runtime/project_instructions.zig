const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const ProjectInstructions = m.prompt.ProjectInstructions;

pub const limit = 32 * 1024;

pub fn load(io: Io, start_dir: []const u8, buf: *[limit]u8) !?ProjectInstructions {
    const root = try worktreeRoot(io, start_dir) orelse start_dir;
    const root_dir = try Io.Dir.openDirAbsolute(io, root, .{});
    defer root_dir.close(io);
    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_real = root_buf[0..try root_dir.realPath(io, &root_buf)];
    var path = start_dir;
    var parent_levels: usize = 0;
    while (true) : (parent_levels += 1) {
        const dir = try Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        if (try read(io, dir, root_real, buf, parent_levels)) |project| return project;
        if (std.mem.eql(u8, path, root)) return null;
        path = Io.Dir.path.dirname(path) orelse return null;
    }
}

fn isWorktree(io: Io, dir: Io.Dir) !bool {
    const git = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return git.kind == .directory or git.kind == .file;
}

pub fn worktreeRoot(io: Io, start: []const u8) !?[]const u8 {
    var path = start;
    while (true) {
        const dir = try Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        if (try isWorktree(io, dir)) return path;
        path = Io.Dir.path.dirname(path) orelse return null;
    }
}

fn isInside(root: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, root, "/");
    return path.len > base.len + 1 and std.mem.startsWith(u8, path, base) and path[base.len] == '/';
}

fn read(io: Io, dir: Io.Dir, root_real: []const u8, buf: *[limit]u8, parent_levels: usize) !?ProjectInstructions {
    // A FIFO must not wait for a writer before the descriptor can be checked.
    const fd = std.posix.openat(dir.handle, "AGENTS.md", .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.NoDevice => return null,
        else => return err,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return null;
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const resolved = real_buf[0..try file.realPath(io, &real_buf)];
    if (!isInside(root_real, resolved)) return null;
    const end = try file.readPositionalAll(io, buf, 0);
    const truncated = end == buf.len and stat.size > buf.len;
    const text = try m.utf8ReadPrefix(buf[0..end], truncated);
    return .{ .parent_levels = parent_levels, .text = text, .truncated = truncated };
}
