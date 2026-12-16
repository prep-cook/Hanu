const std = @import("std");
const Io = std.Io;
const ProjectInstructions = @import("hanu_model").prompt.ProjectInstructions;

pub const limit = 32 * 1024;

pub fn load(io: Io, start_dir: []const u8, buf: *[limit]u8) !?ProjectInstructions {
    var path = start_dir;
    var parent_levels: usize = 0;
    while (true) : (parent_levels += 1) {
        const dir = try Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        if (try read(io, dir, buf, parent_levels)) |project| return project;
        path = Io.Dir.path.dirname(path) orelse return null;
        if (try isWorktree(io, dir)) return null;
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

fn read(io: Io, dir: Io.Dir, buf: *[limit]u8, parent_levels: usize) !?ProjectInstructions {
    // A FIFO must not wait for a writer before the descriptor can be checked.
    const fd = std.posix.openat(dir.handle, "AGENTS.md", .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.NoDevice => return null,
        else => return err,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return null;
    var end = try file.readPositionalAll(io, buf, 0);
    const truncated = end == buf.len and stat.size > buf.len;
    if (truncated) {
        var last = end - 1;
        while (end - last < 4 and buf[last] & 0xc0 == 0x80) last -= 1;
        if (last + try std.unicode.utf8ByteSequenceLength(buf[last]) > end) end = last;
    }
    const text = buf[0..end];
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    return .{ .parent_levels = parent_levels, .text = text, .truncated = truncated };
}

const t = std.testing;

test "project lookup skips directories and follows symlinks to regular files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "sub/deep/AGENTS.md");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git", .data = "gitdir: elsewhere\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "Root instructions.\n" });
    const cwd = try tmp.dir.realPathFileAlloc(t.io, "sub/deep", t.allocator);
    defer t.allocator.free(cwd);
    var buf: [limit]u8 = undefined;
    const root = (try load(t.io, cwd, &buf)) orelse return error.MissingProjectInstructions;
    try t.expectEqual(@as(usize, 2), root.parent_levels);
    try t.expectEqualStrings("Root instructions.\n", root.text);

    try tmp.dir.deleteDir(t.io, "sub/deep/AGENTS.md");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/deep/rules.md", .data = "Local instructions.\n" });
    try tmp.dir.symLink(t.io, "rules.md", "sub/deep/AGENTS.md", .{});
    const local = (try load(t.io, cwd, &buf)) orelse return error.MissingProjectInstructions;
    try t.expectEqual(@as(usize, 0), local.parent_levels);
    try t.expectEqualStrings("Local instructions.\n", local.text);
}

test "project lookup never searches above the worktree root" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "repo/sub");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/.git", .data = "gitdir: elsewhere\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = "Outside instructions.\n" });
    const cwd = try tmp.dir.realPathFileAlloc(t.io, "repo/sub", t.allocator);
    defer t.allocator.free(cwd);
    var buf: [limit]u8 = undefined;
    try t.expectEqual(null, try load(t.io, cwd, &buf));
}

test "project lookup keeps exact-limit text and drops a split UTF-8 code point" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    const prefix: [limit - 1]u8 = @splat('x');
    var buf: [limit]u8 = undefined;
    for ([_][]const u8{ &(prefix ++ "x".*), &(prefix ++ "界\n".*) }) |data| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "AGENTS.md", .data = data });
        const project = (try load(t.io, cwd, &buf)) orelse return error.MissingProjectInstructions;
        try t.expectEqual(data.len > limit, project.truncated);
        try t.expectEqualStrings(if (data.len > limit) &prefix else data, project.text);
    }
}

test "project lookup skips a FIFO with no writer" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, ".git", .default_dir);
    const result = try std.process.run(t.allocator, t.io, .{ .argv = &.{ "mkfifo", "AGENTS.md" }, .cwd = .{ .dir = tmp.dir } });
    defer t.allocator.free(result.stdout);
    defer t.allocator.free(result.stderr);
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    var buf: [limit]u8 = undefined;
    try t.expectEqual(null, try load(t.io, cwd, &buf));
}
