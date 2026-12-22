//! Index only direct <skills-dir>/<skill>/SKILL.md frontmatter. Never read the whole body.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const fs = @import("files.zig");
const safe = @import("escape.zig").safe;

const Skill = struct {
    bytes: [160 * 4]u8 = undefined,
    len: usize = 0,
    name_len: usize,
    shortened: bool = false,
    path: []const u8 = "",

    pub fn text(s: *const Skill) []const u8 {
        return s.bytes[0..s.len];
    }
};

fn scalar(value: []const u8) []const u8 {
    const v = mem.trim(u8, value, " \t\r");
    if (v.len >= 2 and (v[0] == '"' or v[0] == '\'') and v[v.len - 1] == v[0]) return v[1 .. v.len - 1];
    return v;
}

// A deliberately small frontmatter subset: top-level name and description;
// quoted single-line values, or an indented literal/folded description.
pub fn parse(prefix: []const u8) ?Skill {
    var lines = mem.splitScalar(u8, prefix, '\n');
    if (!mem.eql(u8, mem.trimEnd(u8, lines.next() orelse return null, "\r"), "---")) return null;
    var name: []const u8 = "";
    var desc: []const u8 = "";
    var block: ?usize = null;
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (mem.eql(u8, line, "---")) break;
        if (block) |start| {
            if (line.len == 0 or std.ascii.isWhitespace(line[0])) {
                desc = prefix[start..if (lines.index) |next| next - 1 else prefix.len];
                continue;
            }
            block = null;
        }
        if (mem.cutPrefix(u8, line, "name:")) |v| name = scalar(v);
        if (mem.cutPrefix(u8, line, "description:")) |v| {
            desc = scalar(v);
            if (mem.eql(u8, desc, "|") or mem.eql(u8, desc, ">") or mem.eql(u8, desc, "|-") or mem.eql(u8, desc, ">-")) {
                desc = raw[raw.len..];
                block = lines.index;
            }
        }
    } else return null;
    if (name.len == 0 or name.len > 64) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and mem.findScalar(u8, "-_.", c) == null) return null;
    var s: Skill = .{ .name_len = name.len, .len = name.len + 2 };
    @memcpy(s.bytes[0..name.len], name);
    s.bytes[name.len..][0..2].* = ": ".*;
    var chars = s.len;
    var it = (std.unicode.Utf8View.init(desc) catch return null).iterator();
    var space = false;
    while (it.nextCodepointSlice()) |cp| {
        const n = std.unicode.utf8Decode(cp) catch return null;
        if (n <= 0x20 or (n >= 0x7f and n <= 0x9f) or n == 0x2028 or n == 0x2029) {
            space = chars > name.len + 2;
            continue;
        }
        if (chars + @as(usize, @intFromBool(space)) + 1 > 160) {
            s.shortened = true;
            break;
        }
        if (space) {
            s.bytes[s.len] = ' ';
            s.len += 1;
            chars += 1;
            space = false;
        }
        @memcpy(s.bytes[s.len..][0..cp.len], cp);
        s.len += cp.len;
        chars += 1;
    }
    return if (chars == name.len + 2) null else s;
}

pub const Index = struct {
    entries: [64]Skill = undefined,
    len: usize = 0,
    truncated: bool = false,

    pub fn forPrompt(idx: *const Index, a: mem.Allocator) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        for (idx.entries[0..idx.len]) |*s| {
            if (!std.unicode.utf8ValidateSlice(s.path) or mem.findAny(u8, s.path, "\r\n\x1b") != null) continue;
            if ((try std.unicode.utf8CountCodepoints(s.path)) + s.name_len + 5 > 160) continue; // never advertise a truncated path
            try lines.append(a, try a.print("{s} ({s}): {s}", .{ s.text()[0..s.name_len], s.path, s.text()[s.name_len + 2 ..] }));
        }
        return lines.items;
    }

    // Keep the first 64 names lexically, independent of readdir order. Later directories override.
    fn insert(idx: *Index, skill: Skill) ?*Skill {
        idx.truncated = idx.truncated or skill.shortened;
        var at: usize = 0;
        while (at < idx.len) : (at += 1) {
            const old = &idx.entries[at];
            switch (mem.order(u8, old.bytes[0..old.name_len], skill.bytes[0..skill.name_len])) {
                .eq => {
                    idx.entries[at] = skill;
                    return &idx.entries[at];
                },
                .gt => break,
                .lt => {},
            }
        }
        if (idx.len == idx.entries.len) idx.truncated = true else idx.len += 1;
        if (at >= idx.len) return null;
        mem.copyBackwards(Skill, idx.entries[at + 1 .. idx.len], idx.entries[at .. idx.len - 1]);
        idx.entries[at] = skill;
        return &idx.entries[at];
    }
};

pub fn scan(arena: mem.Allocator, io: Io, project: Io.Dir, dirs: []const []const u8, home: []const u8) !Index {
    return scanDirs(arena, io, project, dirs, home, false);
}

/// Advisor never consumes the configurable project index, including via symlinks.
pub fn advisor(arena: mem.Allocator, io: Io, home: []const u8) !Index {
    if (!Io.Dir.path.isAbsolute(home)) return .{};
    return scanDirs(arena, io, .cwd(), &.{".agents/skills"}, home, true);
}

fn scanDirs(arena: mem.Allocator, io: Io, project: Io.Dir, dirs: []const []const u8, home: []const u8, trusted: bool) !Index {
    var idx: Index = .{};
    var buf: [8192]u8 = undefined;
    for (dirs) |dir_name| {
        const path = if (mem.cutPrefix(u8, dir_name, "~/")) |rel| if (home.len > 0) try Io.Dir.path.join(arena, &.{ home, rel }) else continue else dir_name;
        const dir = (if (trusted) fs.directory(io, project, .{ .root = home, .relative = path }, false, null) else project.openDir(io, path, .{ .iterate = true })) catch |err| {
            try skipped(err, path, "", "");
            continue;
        };
        defer dir.close(io);
        if (trusted) fs.checkDir(io, dir, .user, null) catch |err| {
            try skipped(err, path, "", "");
            continue;
        };
        var entries = dir.iterate();
        while (entries.next(io) catch |err| {
            try skipped(err, path, "", "");
            break;
        }) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            const child = dir.openDir(io, entry.name, .{ .follow_symlinks = !trusted }) catch |err| {
                if (err != error.NotDir) try skipped(broken(io, dir, entry.name, err), path, entry.name, "");
                continue;
            };
            defer child.close(io);
            const prefix = readPrefix(io, child, trusted, &buf) catch |err| {
                try skipped(broken(io, child, "SKILL.md", err), path, entry.name, "/SKILL.md");
                continue;
            };
            const skill = parse(prefix) orelse continue;
            var resolved: [Io.Dir.max_path_bytes]u8 = undefined;
            const n = child.realPathFile(io, "SKILL.md", &resolved) catch |err| {
                try skipped(err, path, entry.name, "/SKILL.md");
                continue;
            };
            if (idx.insert(skill)) |slot| slot.path = try arena.dupe(u8, resolved[0..n]);
        }
    }
    return idx;
}

fn readPrefix(io: Io, child: Io.Dir, trusted: bool, buf: []u8) ![]const u8 {
    if (trusted) try fs.checkDir(io, child, .user, null);
    const file = try if (trusted) fs.regular(io, child, "SKILL.md", .user, .RDONLY, null) else fs.follow(io, child, "SKILL.md");
    defer file.close(io);
    return buf[0..try file.readPositionalAll(io, buf, 0)];
}

/// Tell a link to nothing from a missing entry, which is no fault.
fn broken(io: Io, dir: Io.Dir, name: []const u8, err: anyerror) anyerror {
    if (err != error.FileNotFound) return err;
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return err;
    return error.BrokenLink;
}

fn skipped(err: anyerror, path: []const u8, name: []const u8, suffix: []const u8) !void {
    switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.FileNotFound => {},
        else => std.log.warn("skipping skill path {f}{s}{f}{s}: {t}", .{ safe(path), if (name.len == 0) "" else "/", safe(name), suffix, err }),
    }
}
