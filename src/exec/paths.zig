//! The files and folders under a directory, for a person to pick from.

const std = @import("std");
const m = @import("hanu_model");
const git = @import("git.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const mem = std.mem;

const max_bytes = 4 * 1024 * 1024;
const max_rows = 200_000;
const max_row_bytes = 8 * 1024 * 1024;
const max_entries = 20_000;

/// Paths relative to `cwd`, a folder with a `/` at its end. `a` owns them, `tmp`
/// everything else. In a repository Git alone decides, even when it fails.
pub fn list(a: A, tmp: A, io: Io, base: *const std.process.Environ.Map, cwd: []const u8, in_git: bool, stop: *const Io.Event) ![]const []const u8 {
    var rows: Rows = .{ .a = a, .tmp = tmp };
    if (in_git) {
        const prefix = try git.argvPrefix(tmp, io, base, cwd);
        var env = try git.scanEnvironment(tmp, base);
        var truncated = false;
        const out = try git.run(tmp, io, &env, &(prefix ++ .{ "ls-files", "-co", "--exclude-standard", "-z" }), .{
            .stop = stop,
            .truncated = &truncated,
            .limit = max_bytes,
            .any_bytes = true,
            .deadline = git.deadlineFromNow(io, .fromSeconds(10)),
        });
        var names = mem.tokenizeScalar(u8, out, 0);
        while (names.next()) |name| try rows.add(name);
    } else {
        // Reading Documents and the like makes macOS ask for access.
        for (try walk(tmp, io, cwd, sameDir(tmp, io, cwd, base.get("HOME") orelse ""), stop)) |name| try rows.add(name);
    }
    return rows.out.items;
}

const Rows = struct {
    a: A,
    tmp: A,
    out: std.ArrayList([]const u8) = .empty,
    bytes: usize = 0,
    folders: std.StringHashMapUnmanaged(void) = .empty,
    last: []const u8 = "",

    fn add(r: *Rows, name: []const u8) !void {
        if (!printable(name)) return;
        // An unmerged file is listed once for each side.
        if (mem.eql(u8, r.last, name)) return;
        const path = try r.a.dupe(u8, name);
        r.last = path;
        var end = path.len;
        if (path[end - 1] != '/') {
            if (!try r.push(path)) return;
            end = parent(path);
        }
        while (end != 0) : (end = parent(path[0 .. end - 1])) {
            if ((try r.folders.getOrPut(r.tmp, path[0..end])).found_existing) return;
            if (!try r.push(path[0..end])) return;
        }
    }

    /// Each key filters every row, so folders count too.
    fn push(r: *Rows, path: []const u8) !bool {
        if (r.out.items.len == max_rows or path.len > max_row_bytes - r.bytes) return false;
        r.bytes += path.len;
        try r.out.append(r.a, path);
        return true;
    }

    fn parent(path: []const u8) usize {
        return if (mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
    }
};

fn sameDir(tmp: A, io: Io, x: []const u8, y: []const u8) bool {
    const real = Io.Dir.cwd().realPathFileAlloc(io, x, tmp) catch return false;
    return mem.eql(u8, real, Io.Dir.cwd().realPathFileAlloc(io, y, tmp) catch return false);
}

/// One bad name costs that name, not the list.
fn printable(name: []const u8) bool {
    var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
    while (it.nextCodepoint()) |cp| if (m.isControlOrLineBreak(cp)) return false;
    return true;
}

/// Nearest folders first, without links and dot folders, for at most 2 seconds.
fn walk(a: A, io: Io, cwd: []const u8, first_level: bool, stop: *const Io.Event) ![]const []const u8 {
    const root = try Io.Dir.openDirAbsolute(io, cwd, .{ .iterate = true });
    defer root.close(io);
    const deadline = git.deadlineFromNow(io, null);
    var names: std.ArrayList([]const u8) = .empty;
    var seen: usize = 0;
    var at: usize = 0;
    var folder: []const u8 = "";
    while (true) {
        if (root.openDir(io, if (folder.len == 0) "." else folder[0 .. folder.len - 1], .{ .iterate = true, .follow_symlinks = false })) |dir| {
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch |err| if (err == error.Canceled) return err else null) |entry| {
                if (stop.isSet()) return error.Canceled;
                if (seen == max_entries or deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return names.items;
                seen += 1;
                const inner = entry.kind == .directory;
                if (entry.kind == .sym_link or (inner and entry.name[0] == '.')) continue;
                try names.append(a, try a.print("{s}{s}{s}", .{ folder, entry.name, if (inner) "/" else "" }));
            }
        } else |err| if (err == error.Canceled) return err;
        if (first_level) return names.items;
        folder = while (at < names.items.len) {
            at += 1;
            if (mem.endsWith(u8, names.items[at - 1], "/")) break names.items[at - 1];
        } else return names.items;
    }
}
