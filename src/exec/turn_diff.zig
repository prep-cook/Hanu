//! Two Git trees in a disposable repository. Only the index probe sees the worktree.
const std = @import("std");
const git = @import("git.zig");
const ownership = @import("hanu_ownership");
const Io = std.Io;
const A = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Files = @import("hanu_model").TurnFiles;
const Diff = @This();
const Str = []const u8;
const eq = std.mem.eql;
const LargeFile = struct {
    size: u64,
    mtime: Io.Timestamp,
    executable: bool,
    unchanged: bool = false,
    reason: Str,
};
const Baseline = struct {
    stat: Io.File.Stat,
    mode: Str,
    oid: Str = "",

    fn matches(b: Baseline, st: Io.File.Stat) bool {
        const old = b.stat;
        return old.inode == st.inode and old.kind == st.kind and old.size == st.size and
            old.permissions.toMode() == st.permissions.toMode() and
            old.mtime.compare(.eq, st.mtime) and old.ctime.compare(.eq, st.ctime);
    }
};
const Sample = struct {
    crlf: bool = false,
    ident: bool = false,
    nul: bool = false,
};
const max_file = 1024 * 1024;
const max_files = 200;
const max_dirty = 1024;
const max_data = 16 * max_file;
const max_patch_total = 256 * 1024;
const max_record_bytes = 64 * 1024;
/// Bytes reserved for the store's JSONL record wrapper around `TurnFiles`.
/// Verified against `Store.Record` in `exec/integration/roundtrip_test.zig`.
pub const record_envelope_bytes: usize = 100;
const max_metadata_bytes = max_record_bytes - record_envelope_bytes;

/// When Bash ran during a turn. Foreground and background commands share one record.
pub const Activity = struct {
    const Period = struct { from: Io.Timestamp, to: ?Io.Timestamp = null, spawned: bool = false };
    // The kernel stamps files from a clock that runs up to one 10 ms tick behind the real one, never ahead.
    const tick: Io.Duration = .fromMilliseconds(10);

    a: A,
    mutex: Io.Mutex = .init,
    live: usize = 0,
    periods: std.ArrayList(Period) = .empty,

    pub fn enter(v: *Activity, io: Io) !void {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        if (v.live == 0) try v.periods.append(v.a, .{ .from = Io.Clock.real.now(io) });
        v.live += 1;
    }

    /// A command that failed to spawn leaves no period of its own.
    pub fn leave(v: *Activity, io: Io, spawned: bool) void {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        const last = &v.periods.items[v.periods.items.len - 1];
        last.spawned = last.spawned or spawned;
        v.live -= 1;
        if (v.live != 0) return;
        if (last.spawned) last.to = Io.Clock.real.now(io) else _ = v.periods.pop();
    }

    /// Start a turn. A background task from an earlier turn may still be running.
    pub fn restart(v: *Activity, io: Io) void {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        v.periods.clearRetainingCapacity();
        if (v.live != 0) v.periods.appendAssumeCapacity(.{ .from = Io.Clock.real.now(io), .spawned = true });
    }

    pub fn ran(v: *Activity, io: Io) bool {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        return v.periods.items.len != 0;
    }

    pub fn covers(v: *Activity, io: Io, at: Io.Timestamp) bool {
        v.mutex.lockUncancelable(io);
        defer v.mutex.unlock(io);
        for (v.periods.items) |p| {
            if (at.compare(.gte, p.from.subDuration(tick)) and (p.to == null or at.compare(.lte, p.to.?))) return true;
        }
        return false;
    }
};

pub const Options = struct {
    activity: *Activity,
    stop: ?*const Io.Event = null,
    /// Each endpoint gets a fresh deadline. Null uses the standard Git timeout.
    scan_timeout: ?Io.Duration = null,
};

io: Io,
a: A,
base: *const Map,
options: Options,
cwd: Str,
root: Str,
objects: Str,
format: Str,
path: Str,
parent: Io.Dir,
dir: Io.Dir,
began: Io.Timestamp = undefined,
tree: Str = "",
oversized: std.StringArrayHashMapUnmanaged(LargeFile) = .empty,
baseline: std.StringArrayHashMapUnmanaged(Baseline) = .empty,
samples: std.StringArrayHashMapUnmanaged(Sample) = .empty,
autocrlf: bool = false,

/// All bytes belong to the caller's arena. Call deinit even if finish is skipped.
pub fn start(a: A, io: Io, base: *const Map, cwd: Str, options: Options) !Diff {
    const began = Io.Clock.real.now(io);
    var s = try Scan.init(a, io, base, cwd, options);
    var d = try s.prepare(base);
    errdefer d.deinit();
    d.began = began;
    d.tree = try s.snapshot(&d, "start");
    try s.recheck();
    return d;
}

/// Compare against the current worktree, not the current index or the old HEAD.
pub fn finish(d: *Diff) !Files {
    var s = Scan.init(d.a, d.io, d.base, d.cwd, d.options) catch |err| return if (err == error.NotWorktree) error.RepositoryChanged else err;
    if (!eq(u8, d.root, s.root) or !eq(u8, d.objects, s.objects) or !eq(u8, d.format, s.format)) return error.RepositoryChanged;
    const tree = try s.snapshot(d, "end");
    const files = try s.compare(d, tree);
    try s.recheck();
    return files;
}

pub fn failure(err: anyerror) Files {
    return .{ .state = if (err == error.NotWorktree) .not_git else .unavailable, .reason = switch (err) {
        error.NotWorktree => "not a Git work tree",
        error.Timeout => "timeout",
        error.TooManyPaths => "too many dirty paths",
        error.TooMuchData => "dirty data over 16 MiB",
        error.Canceled, error.ConcurrencyUnavailable => "scan incomplete",
        else => "snapshot failed",
    } };
}

fn privateDir(io: Io, parent: Io.Dir, name: Str) !Io.Dir {
    const dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).permissions.toMode() & 0o5777 != 0o700) return error.UnsafeDirectory;
    if (!ownership.owned(dir.handle)) return error.UnsafeDirectory;
    return dir;
}

fn lock(io: Io, dir: Io.Dir) !bool {
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    return file.tryLock(io, .exclusive);
}

fn scratch(buf: *[64]u8) Str {
    return std.fmt.bufPrint(buf, "/tmp/hanu-diff-{d}", .{ownership.euid()}) catch unreachable;
}

/// Startup recovery. Never follow links or remove another live scan's repository.
pub fn sweep(io: Io) void {
    var buf: [64]u8 = undefined;
    const parent = privateDir(io, .cwd(), scratch(&buf)) catch return;
    defer parent.close(io);
    if (!(lock(io, parent) catch return)) return;
    var it = parent.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .directory or entry.name.len != 32 or std.mem.trim(u8, entry.name, "0123456789abcdef").len != 0) continue;
        const dir = privateDir(io, parent, entry.name) catch continue;
        defer dir.close(io);
        if (lock(io, dir) catch false) parent.deleteTree(io, entry.name) catch {};
    }
}

pub fn deinit(d: *Diff) void {
    const old = d.io.swapCancelProtection(.blocked);
    defer _ = d.io.swapCancelProtection(old);
    d.parent.deleteTree(d.io, Io.Dir.path.basename(d.path)) catch {};
    d.dir.close(d.io);
    d.parent.close(d.io);
}

fn inside(path: Str, root: Str) bool {
    return eq(u8, root, "/") or (std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/'));
}

const Scan = struct {
    a: A,
    io: Io,
    cwd: Str,
    env: Map,
    source: Map = undefined,
    deadline: Io.Clock.Timestamp,
    options: Options,
    root: Str = "",
    objects: Str = "",
    index: Str = "",
    exclude: Str = "",
    excludes_file: Str = "",
    format: Str = "",
    head: ?Str = null,
    autocrlf: bool = false,

    fn check(s: *Scan) !void {
        try s.io.checkCancel();
        if (s.options.stop) |stop| if (stop.isSet()) return error.Canceled;
        if (s.deadline.durationFromNow(s.io).raw.toNanoseconds() <= 0) return error.Timeout;
    }

    fn run(s: *Scan, dir: Str, args: []const Str, options: git.Options) !Str {
        try s.check();
        const prefix = (try git.argvPrefix(s.a, s.io, &s.env, dir)) ++ .{
            "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "--no-pager", "--literal-pathspecs",
        };
        var argv: [32]Str = undefined;
        @memcpy(argv[0..prefix.len], &prefix);
        @memcpy(argv[prefix.len..][0..args.len], args);
        var opts = options;
        opts.deadline = s.deadline;
        opts.stop = s.options.stop;
        return git.run(s.a, s.io, &s.env, argv[0 .. prefix.len + args.len], opts);
    }

    fn rev(s: *Scan) !?Str {
        const line = s.run(s.cwd, &.{ "rev-parse", "--verify", "-q", "HEAD" }, .{}) catch |err| {
            if (err != error.GitProbeFailed) return err;
            _ = try s.run(s.cwd, &.{ "symbolic-ref", "-q", "HEAD" }, .{});
            return null;
        };
        const oid = std.mem.trimEnd(u8, line, "\n");
        if (oid.len != s.oidLen()) return error.InvalidGitOutput;
        return oid;
    }

    fn oidLen(s: *const Scan) usize {
        return if (eq(u8, s.format, "sha1")) 40 else 64;
    }

    fn init(a: A, io: Io, base: *const Map, cwd: Str, options: Options) !Scan {
        const deadline = git.deadlineFromNow(io, options.scan_timeout);
        var s: Scan = .{ .a = a, .io = io, .cwd = cwd, .deadline = deadline, .options = options, .env = try git.scanEnvironment(a, base) };
        const paths = s.run(cwd, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "objects", "--git-path", "index", "--git-path", "info/exclude", "--show-object-format" }, .{}) catch |err| switch (err) {
            error.GitProbeFailed => return error.NotWorktree,
            else => return err,
        };
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, paths, "\n"), '\n');
        for ([_]*Str{ &s.root, &s.objects, &s.index, &s.exclude }) |out| {
            out.* = it.next() orelse return error.InvalidGitOutput;
            if (!Io.Dir.path.isAbsolute(out.*)) return error.InvalidGitOutput;
        }
        s.format = it.next() orelse return error.InvalidGitOutput;
        if (it.next() != null or (!eq(u8, s.format, "sha1") and !eq(u8, s.format, "sha256"))) return error.InvalidGitOutput;
        s.head = try s.rev();
        const excludes = s.run(cwd, &.{ "config", "--path", "--get", "core.excludesFile" }, .{}) catch |err| switch (err) {
            error.GitProbeFailed => "",
            else => return err,
        };
        s.excludes_file = std.mem.trimEnd(u8, excludes, "\n");
        const crlf = s.run(cwd, &.{ "config", "--type=bool-or-str", "--get", "core.autocrlf" }, .{}) catch |err| switch (err) {
            error.GitProbeFailed => "",
            else => return err,
        };
        s.autocrlf = eq(u8, crlf, "true\n") or std.ascii.eqlIgnoreCase(crlf, "input\n");
        s.source = try s.env.clone(a);
        try s.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try s.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try s.env.put("GIT_ATTR_NOSYSTEM", "1");
        return s;
    }

    fn prepare(s: *Scan, base: *const Map) !Diff {
        const io = s.io;
        var buf: [64]u8 = undefined;
        const top = scratch(&buf);
        // Git reports physical paths. On Darwin /tmp is itself an OS alias.
        const tmp = try Io.Dir.cwd().realPathFileAlloc(io, "/tmp", s.a);
        const physical = try Io.Dir.path.join(s.a, &.{ tmp, Io.Dir.path.basename(top) });
        const common = Io.Dir.path.dirname(s.objects) orelse return error.UnsafeDirectory;
        const git_dir = Io.Dir.path.dirname(s.index) orelse return error.UnsafeDirectory;
        for ([_]Str{ s.root, common, git_dir }) |root| {
            if (inside(physical, root) or inside(root, physical)) return error.UnsafeDirectory;
        }
        Io.Dir.createDirAbsolute(io, top, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
        const parent = try privateDir(io, .cwd(), top);
        errdefer parent.close(io);
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const name = std.fmt.bytesToHex(nonce, .lower);
        const path = try s.a.print("{s}/{s}", .{ top, name });
        // Exclude a sweep between mkdir and flock, not between concurrent captures.
        const guard: Io.File = .{ .handle = parent.handle, .flags = .{ .nonblocking = false } };
        const dir = blk: {
            while (!try guard.tryLock(io, .shared)) {
                try s.check();
                try io.sleep(.fromMilliseconds(5), .awake);
            }
            defer guard.unlock(io);
            try parent.createDir(io, &name, .fromMode(0o700));
            errdefer parent.deleteDir(io, &name) catch {};
            const dir = try privateDir(io, parent, &name);
            errdefer dir.close(io);
            if (!try lock(io, dir)) return error.UnsafeDirectory;
            break :blk dir;
        };
        errdefer {
            parent.deleteTree(io, &name) catch {};
            dir.close(io);
        }
        _ = try s.run(path, &.{ "init", "-q", "--bare", "--template=", try s.a.print("--object-format={s}", .{s.format}), "repo" }, .{});
        try dir.writeFile(io, .{ .sub_path = "repo/objects/info/alternates", .data = try s.a.print("{s}\n", .{s.objects}) });
        return .{ .a = s.a, .io = io, .cwd = s.cwd, .base = base, .options = s.options, .root = s.root, .objects = s.objects, .format = s.format, .path = path, .parent = parent, .dir = dir };
    }

    fn status(s: *Scan, d: *Diff) !Str {
        const p = d.path;
        try s.env.put("GIT_DIR", try s.a.print("{s}/repo", .{p}));
        try s.env.put("GIT_OBJECT_DIRECTORY", try s.a.print("{s}/repo/objects", .{p}));
        if (s.head) |h| {
            _ = try s.run(p, &.{ "update-ref", "--no-deref", "HEAD", h }, .{});
        } else if (d.tree.len != 0) {
            // The source may have switched from a commit to an unborn branch.
            try d.dir.writeFile(s.io, .{ .sub_path = "repo/HEAD", .data = "ref: refs/heads/unborn\n" });
        }
        try d.dir.createDirPath(s.io, "repo/info");
        try s.mirror(d.dir, s.index, "probe");
        try s.mirror(d.dir, s.exclude, "repo/info/exclude");
        try s.env.put("GIT_INDEX_FILE", try s.a.print("{s}/probe", .{p}));
        try s.env.put("GIT_WORK_TREE", s.root);
        defer _ = s.env.swapRemove("GIT_WORK_TREE");
        const argv = [_]Str{ "-c", try s.a.print("core.excludesFile={s}", .{s.excludes_file}), "-c", "core.bare=false", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=all", "--no-renames" };
        return s.run(s.root, argv[if (s.excludes_file.len == 0) @as(usize, 2) else 0..], .{}) catch |err| switch (err) {
            error.GitOutputTooLong => return error.TooManyPaths,
            else => return err,
        };
    }

    fn openRegular(io: Io, parent: Io.Dir, path: Str) !Io.File {
        const fd = try std.posix.openat(parent.handle, path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
        const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        errdefer f.close(io);
        if ((try f.stat(io)).kind != .file) return error.UnsafeFile;
        return f;
    }

    fn copy(s: *Scan, src: Io.File, st: Io.File.Stat, dst: Io.File, sample: ?*Sample) !void {
        var buf: [64 * 1024 + 3]u8 = undefined;
        var tail: usize = 0;
        var offset: u64 = 0;
        while (offset < st.size) {
            try s.check();
            const chunk = buf[tail..][0..@min(64 * 1024, st.size - offset)];
            if (try src.readPositionalAll(s.io, chunk, offset) != chunk.len) return error.FileChanged;
            try dst.writeStreamingAll(s.io, chunk);
            offset += chunk.len;
            if (sample) |raw| {
                // Keep enough overlap for a CRLF or $Id: across a read boundary.
                const bytes = buf[0 .. tail + chunk.len];
                raw.crlf = raw.crlf or std.mem.find(u8, bytes, "\r\n") != null;
                raw.ident = raw.ident or std.mem.find(u8, bytes, "$Id:") != null;
                raw.nul = raw.nul or std.mem.findScalar(u8, bytes, 0) != null;
                tail = @min(3, bytes.len);
                @memmove(buf[0..tail], bytes[bytes.len - tail ..]);
            }
        }
        const end = try src.stat(s.io);
        if (st.size != end.size or !st.ctime.compare(.eq, end.ctime)) return error.FileChanged;
    }

    fn mirror(s: *Scan, dir: Io.Dir, path: Str, dest: Str) !void {
        try s.check();
        dir.deleteFile(s.io, dest) catch |err| if (err != error.FileNotFound) return err;
        const src = openRegular(s.io, .cwd(), path) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer src.close(s.io);
        const st = try src.stat(s.io);
        const dst = try dir.createFile(s.io, dest, .{ .exclusive = true });
        defer dst.close(s.io);
        try s.copy(src, st, dst, null);
        try dst.setTimestamps(s.io, .{ .modify_timestamp = .{ .new = st.mtime } });
    }

    fn feed(s: *Scan, d: *Diff, args: []const Str, data: Str) !Str {
        const file = try d.dir.createFile(s.io, "stdin", .{ .read = true, .exclusive = true });
        defer file.close(s.io);
        try d.dir.deleteFile(s.io, "stdin");
        try file.writePositionalAll(s.io, data, 0);
        return s.run(d.path, args, .{ .stdin = file });
    }

    const Entry = struct { path: Str, file: Baseline };

    fn openParent(io: Io, root: Io.Dir, path: Str) !Io.Dir {
        var parent = root;
        errdefer if (parent.handle != root.handle) parent.close(io);
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or eq(u8, part, "..") or eq(u8, part, ".")) return error.InvalidGitOutput;
            if (parts.peek() == null) break;
            const child = try parent.openDir(io, part, .{ .follow_symlinks = false });
            if (parent.handle != root.handle) parent.close(io);
            parent = child;
        }
        return parent;
    }

    fn look(s: *Scan, root: Io.Dir, path: Str) !?Io.File.Stat {
        const parent = openParent(s.io, root, path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
            else => return err,
        };
        defer if (parent.handle != root.handle) parent.close(s.io);
        return parent.statFile(s.io, Io.Dir.path.basename(path), .{ .follow_symlinks = false }) catch |err| if (err == error.FileNotFound) null else err;
    }

    // A commit can remove a path from status without changing the file.
    fn unchanged(s: *Scan, root: Io.Dir, path: Str, before: LargeFile) !bool {
        const st = try s.look(root, path) orelse return false;
        return st.kind == .file and st.size == before.size and st.mtime.compare(.eq, before.mtime) and
            (st.permissions.toMode() & 0o100 != 0) == before.executable;
    }

    /// Did Bash run when this path last changed? The writer can set mtime but not ctime.
    fn touched(s: *Scan, d: *const Diff, root: Io.Dir, path: Str) !bool {
        const activity = s.options.activity;
        // A directory that took the place of a file does not date the file.
        const own = if (try s.look(root, path)) |st| (if (st.kind == .directory) null else st) else null;
        if (own) |st| {
            if (activity.covers(s.io, st.ctime)) return true;
            if (st.ctime.compare(.gte, d.began)) return false;
        }
        // An unchanged file moved with a directory above it. Only the nearest directory left can date a deletion.
        var next = Io.Dir.path.dirname(path);
        while (next) |name| : (next = Io.Dir.path.dirname(name)) {
            const st = try s.look(root, name) orelse continue;
            if (st.kind != .directory) continue;
            if (activity.covers(s.io, st.ctime)) return true;
            if (own == null) return false;
        }
        return own == null and activity.covers(s.io, (try root.stat(s.io)).ctime);
    }

    const Budget = struct {
        remaining: u64 = max_data,
        recheck: bool = false,
    };

    fn stage(s: *Scan, d: *Diff, root: Io.Dir, path: Str, name: Str, budget: *Budget, sample: ?*Sample) !?Baseline {
        const io = s.io;
        const parent = openParent(io, root, path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return error.PathAbsent,
            else => return err,
        };
        defer if (parent.handle != root.handle) parent.close(io);
        const leaf = Io.Dir.path.basename(path);
        const st = parent.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.PathAbsent,
            else => return err,
        };
        if (st.kind == .directory) return error.PathAbsent;
        if (st.kind != .sym_link and st.kind != .file) return error.UnsafeFile;
        if (d.baseline.get(path)) |before| {
            if (before.matches(st)) return before;
        }
        if (st.size > max_file or st.size > budget.remaining) {
            // A recheck can run out of space only if the file grew.
            if (st.size <= max_file and !budget.recheck) return error.TooMuchData;
            try d.oversized.put(s.a, path, .{
                .size = st.size,
                .mtime = st.mtime,
                .executable = st.permissions.toMode() & 0o100 != 0,
                .reason = if (st.size > max_file) "file too large" else "size limit",
            });
            return null;
        }
        budget.remaining -= st.size;
        const dst = try d.dir.createFile(io, name, .{ .exclusive = true });
        defer dst.close(io);
        if (st.kind == .sym_link) {
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const len = try parent.readLink(io, leaf, &buf);
            if (len != st.size) return error.FileChanged;
            try dst.writeStreamingAll(io, buf[0..len]);
            return .{ .stat = st, .mode = "120000" };
        }
        const src = try openRegular(io, parent, leaf);
        defer src.close(io);
        if ((try src.stat(io)).inode != st.inode) return error.FileChanged;
        try s.copy(src, st, dst, sample);
        return .{ .stat = st, .mode = if (st.permissions.toMode() & 0o100 != 0) "100755" else "100644" };
    }

    fn snapshot(s: *Scan, d: *Diff, name: Str) !Str {
        const start_scan = eq(u8, name, "start");
        if (start_scan) d.autocrlf = s.autocrlf;
        const rows = try s.status(d);
        if (rows.len != 0 and rows[rows.len - 1] != 0) return error.InvalidGitOutput;
        try s.env.put("GIT_INDEX_FILE", try s.a.print("{s}/{s}", .{ d.path, name }));
        _ = try s.run(d.path, &.{ "read-tree", s.head orelse "--empty" }, .{});
        var dirty: std.StringArrayHashMapUnmanaged(enum { present, probe, recheck }) = .empty;
        var it = std.mem.tokenizeScalar(u8, rows, 0);
        while (it.next()) |row| {
            if (row.len < 4 or row[2] != ' ') return error.InvalidGitOutput;
            const path = row[3..];
            if (path[path.len - 1] == '/') continue; // nested untracked repository
            const slot = try dirty.getOrPut(s.a, path);
            // A staged deletion may leave an ignored file on disk.
            if (!slot.found_existing or eq(u8, row[0..2], "??")) {
                slot.value_ptr.* = if (row[1] == 'D' or eq(u8, row[0..2], "D ")) .probe else .present;
            }
            if (dirty.count() > max_dirty) return error.TooManyPaths;
        }
        const root = try Io.Dir.openDirAbsolute(s.io, s.root, .{ .follow_symlinks = false });
        defer root.close(s.io);
        for (d.oversized.keys(), d.oversized.values()) |path, *before| {
            try s.check();
            before.unchanged = try s.unchanged(root, path, before.*);
        }
        // An index refresh or a new ignore rule can hide a baseline path
        // from status. Compare its bytes and mode even without a status row.
        // Reserve each recheck's original size so a growing file cannot
        // crowd out later comparisons or consume the dirty data allowance.
        var rechecks: Budget = .{ .recheck = true };
        for (d.baseline.keys(), d.baseline.values()) |path, before| {
            if (dirty.contains(path)) continue;
            try dirty.put(s.a, path, .recheck);
            rechecks.remaining -= before.stat.size;
        }
        var updates: Io.Writer.Allocating = .init(s.a);
        const zeroes: [64]u8 = @splat('0');
        var entries: std.ArrayList(Entry) = .empty;
        var current: Budget = .{};
        for (dirty.keys(), dirty.values()) |path, status_hint| {
            try s.check();
            if (d.oversized.contains(path)) continue;
            const number = try s.a.print("{d}", .{entries.items.len});
            // Check conversions only when the baseline came from Git.
            const check_conversion = !start_scan and !d.baseline.contains(path);
            var sample: Sample = .{};
            const budget = if (status_hint == .recheck) blk: {
                rechecks.remaining += d.baseline.get(path).?.stat.size;
                break :blk &rechecks;
            } else &current;
            // Another program's change keeps its start entry, so its bytes are never read.
            if (!start_scan and !try s.touched(d, root, path)) {
                if (d.baseline.get(path)) |before| try updates.writer.print("{s} {s}\t{s}\x00", .{ before.mode, before.oid, path });
                continue;
            }
            const file = (s.stage(d, root, path, number, budget, if (check_conversion) &sample else null) catch |err| {
                if (err != error.PathAbsent or status_hint == .present) return err;
                try updates.writer.print("0 {s}\t{s}\x00", .{ zeroes[0..s.oidLen()], path });
                continue;
            }) orelse continue;
            if (file.oid.len != 0) {
                try updates.writer.print("{s} {s}\t{s}\x00", .{ file.mode, file.oid, path });
                continue;
            }
            if (check_conversion and !eq(u8, file.mode, "120000")) try d.samples.put(s.a, path, sample);
            try entries.append(s.a, .{ .path = path, .file = file });
        }
        var offset: usize = 0;
        while (offset < entries.items.len) : (offset += 512) {
            const batch = entries.items[offset..@min(offset + 512, entries.items.len)];
            var names: Io.Writer.Allocating = .init(s.a);
            for (0..batch.len) |i| try names.writer.print("{d}\n", .{offset + i});
            const oids = try s.feed(d, &.{ "hash-object", "-w", "--no-filters", "--stdin-paths" }, names.written());
            var lines = std.mem.tokenizeScalar(u8, oids, '\n');
            for (batch, 0..) |entry, i| {
                const oid = lines.next() orelse return error.InvalidGitOutput;
                if (oid.len != s.oidLen()) return error.InvalidGitOutput;
                const file = entry.file;
                if (start_scan) try d.baseline.put(s.a, entry.path, .{ .stat = file.stat, .mode = file.mode, .oid = oid });
                try updates.writer.print("{s} {s}\t{s}\x00", .{ file.mode, oid, entry.path });
                try d.dir.deleteFile(s.io, try s.a.print("{d}", .{offset + i}));
            }
            if (lines.next() != null) return error.InvalidGitOutput;
        }
        if (updates.written().len != 0) _ = try s.feed(d, &.{ "update-index", "-z", "--index-info" }, updates.written());
        const tree = std.mem.trimEnd(u8, try s.run(d.path, &.{"write-tree"}, .{}), "\n");
        if (tree.len != s.oidLen()) return error.InvalidGitOutput;
        return tree;
    }

    fn recheck(s: *Scan) !void {
        std.mem.swap(Map, &s.env, &s.source);
        defer std.mem.swap(Map, &s.env, &s.source);
        if (!eq(u8, s.head orelse "", (try s.rev()) orelse "")) return error.HeadMoved;
        try s.check();
    }

    const diff_args = [_]Str{ "diff-tree", "-r", "--no-commit-id", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=all" };

    fn compare(s: *Scan, d: *Diff, tree: Str) !Files {
        const root = try Io.Dir.openDirAbsolute(s.io, s.root, .{ .follow_symlinks = false });
        defer root.close(s.io);
        var truncated = false;
        const raw = try s.run(d.path, &(diff_args ++ .{ "--raw", "--no-abbrev", "-z", d.tree, tree, "--" }), .{ .truncated = &truncated });
        var rows = std.mem.tokenizeScalar(u8, raw, 0);
        var files: std.ArrayList(Files.File) = .empty;
        var checks: Io.Writer.Allocating = .init(s.a);
        var sides: [max_files]u8 = @splat(0);
        while (rows.next()) |header| {
            const path = rows.next() orelse if (truncated) break else return error.InvalidGitOutput;
            if (d.oversized.contains(path) or !try s.touched(d, root, path)) continue;
            if (files.items.len == max_files) {
                truncated = true;
                break;
            }
            var cols = std.mem.splitScalar(u8, header, ' ');
            _ = cols.next();
            _ = cols.next();
            const old = cols.next() orelse return error.InvalidGitOutput;
            const new = cols.next() orelse return error.InvalidGitOutput;
            if (eq(u8, old, new)) _ = d.samples.swapRemove(path); // mode only
            for ([_]Str{ old, new }) |oid| {
                if (oid.len != s.oidLen()) return error.InvalidGitOutput;
                if (std.mem.trim(u8, oid, "0").len == 0) continue;
                try checks.writer.print("{s}\n", .{oid});
                sides[files.items.len] += 1;
            }
            const code = cols.next() orelse return error.InvalidGitOutput;
            const status_code = std.meta.stringToEnum(@FieldType(Files.File, "status"), code) orelse return error.InvalidGitOutput;
            try files.append(s.a, .{ .path = path, .status = status_code });
        }
        const sizes = if (checks.written().len == 0) "" else try s.feed(d, &.{ "cat-file", "--batch-check=%(objectsize)" }, checks.written());
        var lines = std.mem.tokenizeScalar(u8, sizes, '\n');
        // Reuse the Git buffers. Only kept hunks belong in the result arena.
        var temp = std.heap.ArenaAllocator.init(s.a);
        defer temp.deinit();
        var probe = s.*;
        probe.a = temp.allocator();
        var budget: usize = max_patch_total;
        for (files.items, 0..) |*f, i| {
            for (0..sides[i]) |_| {
                const size = try std.fmt.parseInt(u64, lines.next() orelse return error.InvalidGitOutput, 10);
                if (size > max_file) f.reason = "file too large";
            }
            defer _ = temp.reset(.retain_capacity);
            if (f.reason != null) continue;
            if (f.status == .M and try probe.mayConvert(d, f.path)) {
                f.status = .unknown;
                f.reason = "Git conversion";
                continue;
            }
            try probe.content(d, tree, f, &budget);
        }
        if (lines.next() != null) return error.InvalidGitOutput;
        for (d.oversized.keys(), d.oversized.values()) |path, large| {
            if (large.unchanged or !try s.touched(d, root, path)) continue;
            if (files.items.len == max_files) {
                truncated = true;
                break;
            }
            try files.append(s.a, .{ .path = path, .status = .unknown, .reason = large.reason });
        }
        std.mem.sort(Files.File, files.items, {}, less);
        // Count escaped metadata, not transient hunks. Leave room for a full-width
        // head and the store's journal record envelope.
        var buf: [256]u8 = undefined;
        var encoded = Io.Writer.Discarding.init(&buf);
        try std.json.Stringify.value(Files{ .head = @fromBackingInt(@intCast(std.math.maxInt(u64))) }, .{}, &encoded.writer);
        for (files.items, 0..) |file, i| {
            if (i != 0) try encoded.writer.writeByte(',');
            try std.json.Stringify.value(.{ .path = file.path, .status = file.status, .added = file.added, .deleted = file.deleted, .reason = file.reason }, .{}, &encoded.writer);
            if (encoded.fullCount() > max_metadata_bytes) return .{ .files = files.items[0..i], .truncated = true };
        }
        return .{ .files = files.items, .truncated = truncated };
    }

    fn less(_: void, a: Files.File, b: Files.File) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    // A stat cache hit on just one side can compare a clean pointer to its
    // unchanged checkout. Reject ambiguous conversions without running a filter.
    fn mayConvert(s: *Scan, d: *Diff, path: Str) !bool {
        const sample = d.samples.get(path) orelse return false;
        // The attributes themselves can change between endpoints. Consult the
        // private index that supplied the cached blob, not today's worktree.
        var cached = s.*;
        cached.env = try s.env.clone(s.a);
        try cached.env.put("GIT_INDEX_FILE", try s.a.print("{s}/start", .{d.path}));
        const attrs = cached.run(d.path, &.{ "check-attr", "--cached", "-z", "filter", "text", "eol", "working-tree-encoding", "ident", "--", path }, .{}) catch |err| switch (err) {
            error.GitOutputTooLong, error.InvalidGitOutput => return true,
            else => return err,
        };
        var it = std.mem.splitScalar(u8, attrs, 0);
        var text: Str = "unspecified";
        var eol = false;
        while (it.next()) |attr_path| {
            if (attr_path.len == 0) break;
            const key = it.next() orelse return error.InvalidGitOutput;
            const value = it.next() orelse return error.InvalidGitOutput;
            if (eq(u8, key, "text")) text = value;
            if (eq(u8, value, "unspecified") or eq(u8, value, "unset")) continue;
            if (eq(u8, key, "filter")) return true;
            if (eq(u8, key, "working-tree-encoding") and !std.ascii.eqlIgnoreCase(value, "UTF-8")) return true;
            if (eq(u8, key, "ident") and sample.ident) return true;
            if (eq(u8, key, "eol")) eol = true;
        }
        if (!sample.crlf or eq(u8, text, "unset")) return false;
        if (eq(u8, text, "set")) return true;
        if (eq(u8, text, "auto")) return !sample.nul;
        return eol or (d.autocrlf and !sample.nul);
    }

    fn content(s: *Scan, d: *Diff, tree: Str, f: *Files.File, budget: *usize) !void {
        const pair = .{ d.tree, tree, "--", f.path };
        const num = try s.run(d.path, &(diff_args ++ .{ "--numstat", "-z" } ++ pair), .{});
        var fields = std.mem.splitScalar(u8, num, '\t');
        const added = fields.first();
        const deleted = fields.next() orelse return error.InvalidGitOutput;
        if (eq(u8, added, "-") and eq(u8, deleted, "-")) {
            f.reason = "binary";
            return;
        }
        f.added = try std.fmt.parseInt(u64, added, 10);
        f.deleted = try std.fmt.parseInt(u64, deleted, 10);
        const patch = s.run(d.path, &(diff_args ++ .{ "-p", "-U3" } ++ pair), .{}) catch |err| {
            f.reason = switch (err) {
                error.GitOutputTooLong => "size limit",
                error.InvalidGitOutput => "binary",
                else => return err,
            };
            return;
        };
        const first = std.mem.find(u8, patch, "\n@@") orelse return;
        const hunks = patch[first + 1 ..];
        if (patch.len > budget.*) {
            f.reason = "size limit";
            return;
        }
        f.hunks = try d.a.dupe(u8, hunks);
        budget.* -= patch.len;
    }
};

test "privateDir accepts 0700 and 2700 SGID and rejects writable, special, symlink or foreign dirs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const plain = try tmp.dir.createDirPathOpen(t.io, "plain", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer plain.close(t.io);
    try plain.setPermissions(t.io, .fromMode(0o700));
    (try privateDir(t.io, tmp.dir, "plain")).close(t.io);

    const sgid = try tmp.dir.createDirPathOpen(t.io, "sgid", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer sgid.close(t.io);
    try sgid.setPermissions(t.io, .fromMode(0o2700));
    try t.expectEqual(@as(u32, 0o2700), (try sgid.stat(t.io)).permissions.toMode() & 0o7777);
    (try privateDir(t.io, tmp.dir, "sgid")).close(t.io);

    // Child under an SGID parent inherits 02700 on Linux; set explicitly for filesystems that do not.
    try sgid.createDir(t.io, "child", .fromMode(0o700));
    const child = try sgid.openDir(t.io, "child", .{ .iterate = true, .follow_symlinks = false });
    defer child.close(t.io);
    try child.setPermissions(t.io, .fromMode(0o2700));
    try t.expectEqual(@as(u32, 0o2700), (try child.stat(t.io)).permissions.toMode() & 0o7777);
    (try privateDir(t.io, sgid, "child")).close(t.io);

    try tmp.dir.symLink(t.io, "plain", "link", .{ .is_directory = true });
    if (privateDir(t.io, tmp.dir, "link")) |d| {
        d.close(t.io);
        return error.TestUnexpectedResult;
    } else |err| try t.expect(err == error.NotDir or err == error.SymLinkLoop);

    for ([_]u16{ 0o720, 0o702, 0o750, 0o770, 0o777, 0o1700, 0o4700 }) |mode| {
        try sgid.setPermissions(t.io, .fromMode(mode));
        try t.expectError(error.UnsafeDirectory, privateDir(t.io, tmp.dir, "sgid"));
    }

    if (ownership.euid() == 0) {
        const foreign = try tmp.dir.createDirPathOpen(t.io, "foreign", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer foreign.close(t.io);
        try foreign.setPermissions(t.io, .fromMode(0o700));
        try foreign.setOwner(t.io, 65534, null);
        try t.expectEqual(@as(u32, 0o700), (try foreign.stat(t.io)).permissions.toMode() & 0o5777);
        try t.expectError(error.UnsafeDirectory, privateDir(t.io, tmp.dir, "foreign"));
    } else {
        try t.expectError(error.UnsafeDirectory, privateDir(t.io, .cwd(), "/"));
    }
}
