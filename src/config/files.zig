//! Config/cache are not session files. Walk writes and private files by descriptor.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const owner = @import("hanu_ownership");
pub const private = owner.private_file;
pub const syncDir = owner.syncDir;
pub const owned = owner.owned;

/// Open a regular file through any links (e.g. NixOS or GNU Stow).
pub fn follow(io: Io, dir: Io.Dir, path: Text) !Io.File {
    // Nonblocking open avoids hanging on a FIFO before stat checks the file kind.
    const fd = try posix.openat(dir.handle, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.UnsafeFile;
    return file;
}

pub fn readProject(arena: A, io: Io, project: Io.Dir, path: Text, limit: usize) !?[]const u8 {
    const file = follow(io, project, path) catch |err| return if (err == error.FileNotFound) null else err;
    defer file.close(io);
    return try contents(arena, io, file, limit);
}

/// The user's file chooses where the key goes and what runs. Links may lead
/// anywhere, but nobody else may be able to change what they lead to.
pub fn readUser(arena: A, io: Io, base: Io.Dir, path: Path, dest: Destination, limit: usize, hint: Hint) !?[]const u8 {
    var dir = base.openDir(io, path.root, .{}) catch |err| return if (err == error.FileNotFound) null else err;
    defer dir.close(io);
    var it = std.mem.tokenizeScalar(u8, path.relative, '/');
    while (it.next()) |part| {
        const place: Place = if (it.peek() != null) .config else .of(path);
        const next = dir.openDir(io, part, .{}) catch |err| {
            switch (err) {
                error.FileNotFound => return null,
                error.NotDir => place.explain(hint, .not_dir),
                error.AccessDenied => place.explain(hint, .denied),
                else => {},
            }
            return err;
        };
        dir.close(io);
        dir = next;
        if (exposure(owner.stat(dir.handle), owner.euid())) |cause| {
            place.explain(hint, cause);
            return error.UnsafeDirectory;
        }
    }
    const file = follow(io, dir, @tagName(dest)) catch |err| return if (err == error.FileNotFound) null else err;
    defer file.close(io);
    if (exposure(owner.stat(file.handle), owner.euid())) |cause| {
        explainFile(dest, .of(path), hint, if (cause == .owner) .owner else .writable);
        return error.UnsafeFile;
    }
    return try contents(arena, io, file, limit);
}

/// How someone other than `user` and root can change an entry. A group with
/// the user's own ID is private to the user, as with umask 002 on Debian.
fn exposure(entry: ?owner.Stat, user: u32) ?Cause {
    const st = entry orelse return .owner;
    if (st.uid != user and st.uid != 0) return .owner;
    return writable(if (st.gid == user) st.mode & 0o002 else st.mode);
}

fn writable(mode: u32) ?Cause {
    return switch (mode & 0o022) {
        0 => null,
        0o020 => .group,
        0o002 => .other,
        else => .both,
    };
}

fn contents(arena: A, io: Io, file: Io.File, limit: usize) ![]const u8 {
    if ((try file.stat(io)).size > limit) return error.FileTooLarge;
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(arena, .limited(limit + 1)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => return error.FileTooLarge,
        error.OutOfMemory => |e| return e,
    };
}

/// The caller supplies the trusted root (including OS aliases). Only descendants
/// owned by Hanu are walked one component at a time with NOFOLLOW.
pub const Path = struct { root: []const u8 = ".", relative: []const u8 };

// Only static paths and repair instructions cross into the settings UI.
pub const Hint = ?*?Text;
const Cause = enum { symlink, not_dir, owner, group, other, both, denied };
const Place = enum {
    home,
    config,
    user,
    xdg,
    project,

    inline fn label(comptime place: Place) Text {
        return switch (place) {
            .home => "~",
            .config => "~/.config",
            .user => "~/.config/hanu",
            .xdg => "\"$XDG_CONFIG_HOME/hanu\"",
            .project => ".hanu",
        };
    }

    fn of(path: Path) Place {
        if (std.mem.eql(u8, path.relative, "hanu")) return .xdg;
        if (std.mem.eql(u8, path.relative, ".hanu")) return .project;
        return .user;
    }

    fn explain(place: Place, hint: Hint, cause: Cause) void {
        const out = hint orelse return;
        out.* = switch (place) {
            inline else => |p| switch (cause) {
                .symlink => p.label() ++ " is a symbolic link; use a real directory",
                .not_dir => p.label() ++ " is not a directory; use a real directory",
                .owner => p.label() ++ " is not yours; use a directory you own",
                .group => p.label() ++ " is writable by its group; run chmod g-w " ++ p.label(),
                .other => p.label() ++ " is writable by others; run chmod o-w " ++ p.label(),
                .both => p.label() ++ " is writable by everyone; run chmod go-w " ++ p.label(),
                .denied => p.label() ++ ": permission denied; check ownership and access permissions",
            },
        };
    }
};

pub fn directory(io: Io, base: Io.Dir, path: Path, create: bool, reason: Hint) !Io.Dir {
    var dir = base.openDir(io, path.root, .{ .iterate = true }) catch |err| missing: {
        // The XDG root may not exist yet. Never create HOME itself.
        if (err != error.FileNotFound or !create or !std.mem.eql(u8, path.relative, "hanu")) return err;
        _ = try base.createDirPathStatus(io, path.root, owner.private_dir);
        break :missing try base.openDir(io, path.root, .{ .iterate = true });
    };
    errdefer dir.close(io);
    var it = std.mem.tokenizeScalar(u8, path.relative, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
        if (std.mem.eql(u8, part, ".")) continue;
        if (create) dir.createDir(io, part, owner.private_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const place: Place = if (it.peek() != null) .config else .of(path);
        const next = dir.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
            // Linux also returns NotDir for O_DIRECTORY | O_NOFOLLOW on a link.
            if (reason != null) switch (err) {
                error.NotDir => {
                    const st = dir.statFile(io, part, .{ .follow_symlinks = false }) catch return err;
                    place.explain(reason, if (st.kind == .sym_link) .symlink else .not_dir);
                },
                error.SymLinkLoop => place.explain(reason, .symlink),
                error.AccessDenied => place.explain(reason, .denied),
                else => {},
            };
            return err;
        };
        dir.close(io);
        dir = next;
        if (it.peek() != null) try checkAt(io, dir, .user, reason, place);
    }
    return dir;
}

pub const Target = enum { user, project };
pub const Access = enum { project, user, cache, credentials };

/// Resolve system aliases through HOME, never below it. Never create HOME.
pub fn credentialDirectory(io: Io, home: []const u8, create: bool, hint: Hint) !Io.Dir {
    if (!Io.Dir.path.isAbsolute(home)) return error.MissingHome;
    var parts = std.mem.tokenizeScalar(u8, home, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
    }
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try Io.Dir.realPathFileAbsolute(io, home, &buf);
    const dir = try Io.Dir.openDirAbsolute(io, buf[0..len], .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    try checkAt(io, dir, .user, hint, .home);
    return checkedDirectory(io, dir, .{ .relative = ".config/hanu" }, create, .user, hint);
}

pub fn checkedDirectory(io: Io, base: Io.Dir, path: Path, create: bool, access: Access, hint: Hint) !Io.Dir {
    const child = try directory(io, base, path, create, hint);
    errdefer child.close(io);
    try checkAt(io, child, access, hint, .of(path));
    return child;
}

fn checkCredentialFile(io: Io, file: Io.File) !void {
    const st = try file.stat(io);
    if (st.kind != .file or st.nlink != 1 or !owned(file.handle)) return error.UnsafeFile;
    const mode = st.permissions.toMode() & 0o7777;
    if (mode & 0o044 != 0) return error.ReadableCredentials;
    if (mode != private.toMode()) return error.UnsafeFile;
}

fn reject(reason: ?*?[]const u8, text: []const u8, err: anytype) @TypeOf(err) {
    if (reason) |out| out.* = text;
    return err;
}

pub fn checkDir(io: Io, dir: Io.Dir, access: Access, reason: Hint) !void {
    return checkAt(io, dir, access, reason, null);
}

fn checkAt(io: Io, dir: Io.Dir, access: Access, reason: Hint, place: ?Place) !void {
    const mode = (try dir.stat(io)).permissions.toMode();
    if (access != .project and !owned(dir.handle)) {
        if (place) |p| p.explain(reason, .owner);
        return error.UnsafeDirectory;
    }
    if (writable(mode)) |cause| {
        const p = place orelse return reject(reason, "directory is writable by other users", error.UnsafeDirectory);
        p.explain(reason, cause);
        return error.UnsafeDirectory;
    }
    if (access == .cache and mode & 0o777 != owner.private_dir.toMode()) return error.UnsafeDirectory;
}

pub fn regular(io: Io, dir: Io.Dir, path: []const u8, access: Access, mode_flag: posix.ACCMODE, reason: ?*?[]const u8) !Io.File {
    const fd = try posix.openat(dir.handle, path, .{
        .ACCMODE = mode_flag,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if (access == .credentials) {
        try checkCredentialFile(io, file);
        return file;
    }
    const st = try file.stat(io);
    const mode = st.permissions.toMode();
    if (st.kind != .file) return reject(reason, "not a regular file", error.UnsafeFile);
    if (mode & 0o022 != 0) return reject(reason, "file is writable by other users", error.UnsafeFile);
    if (access != .project and !owned(fd)) return reject(reason, "file is not owned by the current user", error.UnsafeFile);
    if (access != .project and st.nlink != 1) return reject(reason, "file has multiple hard links", error.UnsafeFile);
    if (access == .cache and mode & 0o777 != private.toMode()) return error.UnsafeFile;
    return file;
}

pub fn read(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8, access: Access, limit: usize, reason: ?*?[]const u8) ![]const u8 {
    const file = try regular(io, dir, path, access, .RDONLY, reason);
    defer file.close(io);
    const st = try file.stat(io);
    if (st.size > limit) return error.FileTooLarge;
    const bytes = try a.alloc(u8, @intCast(st.size));
    const n = try file.readPositionalAll(io, bytes, 0);
    if (access == .credentials) try checkCredentialFile(io, file);
    const end = try file.stat(io);
    if (n != bytes.len or end.size != st.size or !std.meta.eql(st.ctime, end.ctime)) return error.FileChanged;
    return bytes;
}

pub fn lock(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    const file = dir.createFile(io, name, .{
        .read = true,
        .exclusive = true,
        .permissions = private,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => try regular(io, dir, name, .cache, .RDWR, null),
        else => return err,
    };
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) return error.WouldBlock;
    return file;
}

const Text = []const u8;
const A = std.mem.Allocator;

pub const Write = struct {
    path: Path,
    access: Access,
    limit: usize,
    original: ?Text,
    bytes: Text,
};

pub const Destination = enum { @"models.json", credentials, @"config.json" };
pub const Writes = std.EnumArray(Destination, ?Write);
pub const Completed = std.EnumSet(Destination);

pub const readable = "readable credentials; run chmod 600 \"$HOME/.config/hanu/credentials\"";

pub fn snapshot(a: A, io: Io, dir: Io.Dir, dest: Destination, access: Access, limit: usize, path: Path, hint: Hint) !?Text {
    return read(a, io, dir, @tagName(dest), access, limit, null) catch |err| {
        if (err == error.FileNotFound) return null;
        const out = hint orelse return err;
        if (err == error.ReadableCredentials) out.* = readable;
        if (err == error.SymLinkLoop) out.* = switch (dest) {
            .credentials => "~/.config/hanu/credentials is a symbolic link; use a regular file",
            inline else => |d| @tagName(d) ++ ": Hanu does not write through a symbolic link; edit its target directly",
        };
        if (err == error.UnsafeFile and access != .credentials) {
            const st = dir.statFile(io, @tagName(dest), .{ .follow_symlinks = false }) catch return err;
            if (st.kind != .file) return err;
            explainFile(dest, .of(path), hint, if (writable(st.permissions.toMode()) != null) .writable else if (st.nlink != 1) .links else .owner);
        }
        return err;
    };
}

fn explainFile(dest: Destination, place: Place, hint: Hint, cause: enum { owner, writable, links }) void {
    const out = hint orelse return;
    out.* = switch (place) {
        inline else => |p| switch (dest) {
            inline else => |d| switch (cause) {
                .owner => p.label() ++ "/" ++ @tagName(d) ++ " is not yours; use a file you own",
                .writable => @tagName(d) ++ " is writable by others; run chmod go-w " ++ p.label() ++ "/" ++ @tagName(d),
                .links => @tagName(d) ++ ": Hanu does not replace a file with several hard links; edit it directly",
            },
        },
    };
}

const Pending = struct {
    dir: Io.Dir,
    guard: Io.File,
    tmp: Io.File.Atomic,

    fn deinit(p: *Pending, io: Io) void {
        p.tmp.deinit(io);
        p.guard.close(io);
        p.dir.close(io);
    }
};

fn checkOriginal(a: A, io: Io, dir: Io.Dir, dest: Destination, w: Write, hint: Hint) !void {
    const current = try snapshot(a, io, dir, dest, w.access, w.limit, w.path, hint);
    if (current) |bytes| {
        if (!std.mem.eql(u8, bytes, w.original orelse return error.FileChanged)) return error.FileChanged;
    } else if (w.original != null) return error.FileChanged;
}

pub threadlocal var fail_sync_at_for_test: ?Destination = null;

/// Prepare every destination before the first rename. A directory sync can fail
/// after replacement, so record the name as soon as the file becomes visible.
pub fn publish(a: A, io: Io, project: Io.Dir, writes: Writes, completed: *Completed, hint: Hint) !void {
    completed.* = .empty;
    var pending = std.EnumArray(Destination, ?Pending).initFill(null);
    defer for (&pending.values) |*slot| if (slot.*) |*p| p.deinit(io);
    for (std.enums.values(Destination)) |dest| {
        const w = writes.get(dest) orelse continue;
        if (w.bytes.len > w.limit) return error.FileTooLarge;
        const name = @tagName(dest);
        const dir = if (dest == .credentials) blk: {
            if (w.access != .credentials or !std.mem.eql(u8, w.path.relative, ".config/hanu")) return error.UnsafePath;
            break :blk try credentialDirectory(io, w.path.root, true, hint);
        } else try checkedDirectory(io, project, w.path, true, w.access, hint);
        errdefer dir.close(io);
        if (dest == .credentials) try checkAt(io, dir, w.access, hint, .user);
        const guard = try lock(io, dir, try a.print("{s}.lock", .{name}));
        errdefer guard.close(io);
        try checkOriginal(a, io, dir, dest, w, hint);
        var tmp = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = private });
        errdefer tmp.deinit(io);
        if (dest == .credentials) try checkCredentialFile(io, tmp.file);
        try tmp.file.writeStreamingAll(io, w.bytes);
        try tmp.file.sync(io);
        pending.set(dest, .{ .dir = dir, .guard = guard, .tmp = tmp });
    }
    for (std.enums.values(Destination)) |dest| {
        const p = if (pending.getPtr(dest).*) |*p| p else continue;
        const w = writes.get(dest).?;
        try checkOriginal(a, io, p.dir, dest, w, hint);
        if (dest == .credentials) {
            try checkAt(io, p.dir, .user, hint, .user);
            try checkCredentialFile(io, p.tmp.file);
        }
        if (w.original == null) try p.tmp.link(io) else try p.tmp.replace(io);
        completed.insert(dest);
        if (@import("builtin").is_test and fail_sync_at_for_test == dest) return error.DirectorySyncFailed;
        try syncDir(p.dir);
    }
}

test "exposure trusts the user, root and a group with the user's own ID" {
    const t = std.testing;
    const Case = struct { u32, u32, u32, ?Cause };
    for ([_]Case{
        .{ 501, 20, 0o755, null },   .{ 0, 0, 0o755, null },       .{ 0, 501, 0o775, null },
        .{ 501, 501, 0o775, null },  .{ 501, 501, 0o664, null },   .{ 501, 20, 0o775, .group },
        .{ 0, 0, 0o775, .group },    .{ 501, 501, 0o777, .other }, .{ 501, 20, 0o707, .other },
        .{ 501, 20, 0o1777, .both }, .{ 502, 501, 0o700, .owner }, .{ 502, 20, 0o777, .owner },
    }) |case| {
        const uid, const gid, const mode, const want = case;
        try t.expectEqual(want, exposure(.{ .uid = uid, .gid = gid, .mode = mode }, 501));
    }
    try t.expectEqual(Cause.owner, exposure(null, 501).?);
}

test "credentialDirectory accepts symlinks at HOME and above it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, "real/home");
    try tmp.dir.symLink(t.io, "real", "ancestor", .{ .is_directory = true });
    try tmp.dir.symLink(t.io, "real/home", "alias", .{ .is_directory = true });
    const alias = try t.allocator.print("{s}/alias", .{root});
    defer t.allocator.free(alias);
    const nested = try t.allocator.print("{s}/ancestor/home", .{root});
    defer t.allocator.free(nested);
    const dir = try credentialDirectory(t.io, alias, true, null);
    dir.close(t.io);
    const reopened = try credentialDirectory(t.io, nested, false, null);
    reopened.close(t.io);
}

test "credentialDirectory refuses symlinks at .config and .config/hanu" {
    const t = std.testing;
    for ([_]Text{ ".config", ".config/hanu" }) |path| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(home);
        try tmp.dir.createDirPath(t.io, ".config/hanu");
        const target = try t.allocator.print("{s}.real", .{path});
        defer t.allocator.free(target);
        try tmp.dir.rename(path, tmp.dir, target, t.io);
        try tmp.dir.symLink(t.io, Io.Dir.path.basename(target), path, .{ .is_directory = true });
        const dir = credentialDirectory(t.io, home, false, null) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => continue,
            else => return err,
        };
        dir.close(t.io);
        return error.FollowedSymlink;
    }
}

test "regular refuses a symlink to a private credentials file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "target", .{ .permissions = private });
    defer file.close(t.io);
    try checkCredentialFile(t.io, file);
    try tmp.dir.symLink(t.io, "target", "credentials", .{});
    try t.expectError(error.SymLinkLoop, regular(t.io, tmp.dir, "credentials", .credentials, .RDONLY, null));
}

test "checkCredentialFile refuses group or world reads and multiple links" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "credentials", .{ .permissions = private });
    defer file.close(t.io);
    try checkCredentialFile(t.io, file);
    for ([_]posix.mode_t{ 0o640, 0o604 }) |mode| {
        try file.setPermissions(t.io, .fromMode(mode));
        try t.expectError(error.ReadableCredentials, checkCredentialFile(t.io, file));
    }
    try file.setPermissions(t.io, private);
    try tmp.dir.hardLink("credentials", tmp.dir, "second", t.io, .{});
    try t.expectError(error.UnsafeFile, checkCredentialFile(t.io, file));
}
