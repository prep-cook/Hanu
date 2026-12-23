//! A local file snapshot. Byte offsets refer to the decoded body, not the gutter.
const std = @import("std");
const mem = std.mem;
const A = mem.Allocator;
const Io = std.Io;
const v = @import("vaxis");
const Viewer = @import("text_viewer.zig");
const View = @import("../view.zig");
const Target = @import("../hit.zig").Target;
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const Reader = @This();
const Line = struct { start: u32, added: bool = false };
const Picture = @import("../picture.zig");
const media = @import("../media.zig");
const limit = 1024 * 1024;

text: Viewer = .{},
path: []const u8,
lines: []Line,
jump: usize,
changed: bool = false,
transcript: bool = false,
picture: ?Picture = null,

pub fn deinit(r: *Reader, a: A) void {
    if (r.picture) |*p| p.deinit(a);
    a.free(r.path);
    a.free(r.lines);
    r.text.deinit(a);
}

pub const Request = struct {
    path: []const u8,
    line: usize = 0,
    root: bool = false,
    turn: ?usize = null,

    pub fn parse(s: []const u8) Request {
        const plain: Request = .{ .path = s };
        const i = mem.findScalarLast(u8, s, ':') orelse return plain;
        for (s[i + 1 ..]) |c| if (!std.ascii.isDigit(c)) return plain;
        const n = std.fmt.parseInt(usize, s[i + 1 ..], 10) catch return plain;
        return if (n == 0) plain else .{ .path = s[0..i], .line = n };
    }

    pub fn resolve(ui: *View, t: Target) ?Request {
        for (ui.blocks.items) |*b| {
            if (b.serial != t.id or b.dropped) continue;
            if (b.files) |f| return .{ .path = f.list.items[t.arg].raw, .turn = b.turn, .root = true };
            // A stream append or replacement invalidates the painted offsets.
            if (b.doc.laid == 0 or b.doc.laid != b.doc.text.items.len) return null;
            if (t.op == 1) {
                for (b.doc.rows.items) |line| if (line.start == t.arg and line.count != 0) {
                    if (b.doc.parts.items[line.first].card) |c| return .{ .path = c.full };
                };
                return null;
            }
            var req = parse(b.doc.text.items[t.arg..][0..t.call]);
            req.turn = b.turn;
            return req;
        }
        return null;
    }
};

const Snapshot = struct { raw: []const u8, relative: ?[]const u8, reader: Reader };

fn regular(io: Io, path: []const u8) !Io.File {
    if (path.len >= Io.Dir.max_path_bytes) return error.NameTooLong;
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len > 255) return error.NameTooLong;
    return media.openRegular(io, path);
}

pub fn load(a: A, tmp: A, io: Io, launch: []const u8, home: []const u8, req: Request) !Snapshot {
    const root = (@import("hanu_runtime").worktreeRoot(io, launch) catch null) orelse launch;
    const name = req.path;
    if (name.len == 0 or mem.findScalar(u8, name, 0) != null) return error.NoPath;
    const local = !req.root and !Io.Dir.path.isAbsolute(name) and !mem.startsWith(u8, name, "~/");
    var path = if (req.root or local)
        try Io.Dir.path.join(tmp, &.{ if (local) launch else root, name })
    else if (mem.cutPrefix(u8, name, "~/")) |rest|
        try Io.Dir.path.join(tmp, &.{ home, rest })
    else
        name;
    const file = regular(io, path) catch |err| blk: {
        if (!local or root.len == launch.len or err != error.FileNotFound) return err;
        path = try Io.Dir.path.join(tmp, &.{ root, name });
        break :blk try regular(io, path);
    };
    defer file.close(io);
    const st = try file.stat(io);
    if (st.size > media.max_bytes) return error.TextTooLong;
    if (st.size > limit) {
        var head: [26]u8 = undefined;
        if (try file.readPositionalAll(io, &head, 0) != head.len) return error.FileChanged;
        if (media.dimensions(&head) == null and !mem.startsWith(u8, &head, "\xff\xd8")) return error.TextTooLong;
    }
    const raw = try tmp.alloc(u8, @intCast(st.size));
    if (try file.readPositionalAll(io, raw, 0) != raw.len) return error.FileChanged;
    const after = try file.stat(io);
    if (st.size != after.size or !std.meta.eql(st.mtime, after.mtime)) return error.FileChanged;
    if (media.dimensions(raw) != null) image: {
        var pic = Picture.load(a, path, raw) catch break :image;
        errdefer pic.deinit(a);
        return .{ .raw = raw, .relative = null, .reader = .{
            .path = try @import("../turn_files.zig").escapePath(a, Io.Dir.path.basename(name)),
            .lines = &.{},
            .jump = 0,
            .picture = pic,
        } };
    }
    if (raw.len > limit) return error.TextTooLong;
    if (mem.findScalar(u8, raw, 0) != null) return error.Binary;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const count = mem.countScalar(u8, raw, '\n') + @as(usize, @intFromBool(raw.len != 0 and !mem.endsWith(u8, raw, "\n")));
    const lines = try a.alloc(Line, count);
    errdefer a.free(lines);
    var text: Viewer = .{};
    errdefer text.deinit(a);
    text.body.text_limit = limit;
    var it = mem.splitScalar(u8, raw, '\n');
    for (lines) |*line| {
        const bytes = it.next().?;
        line.* = .{ .start = @intCast(text.body.text.items.len) };
        try text.body.append(a, bytes);
        try text.body.finish(a);
        text.body.decoder = .{};
        if (it.peek() != null) try text.body.append(a, "\n");
    }
    text.body.runs.clearRetainingCapacity();
    if (std.ascii.endsWithIgnoreCase(name, ".md") or std.ascii.endsWithIgnoreCase(name, ".markdown")) {
        text.markdown = req.line == 0 and !req.root;
        text.body.media_cache.as_text = true;
    }
    const buf = try tmp.alloc(u8, Io.Dir.max_path_bytes);
    const absolute = if (file.realPath(io, buf)) |n| buf[0..n] else |_| try Io.Dir.path.resolve(tmp, &.{path});
    const rel = if (req.root) name else mem.cutPrefix(u8, absolute, try Io.Dir.path.join(tmp, &.{ root, "/" }));
    return .{ .raw = raw, .relative = rel, .reader = .{
        .path = try @import("../turn_files.zig").escapePath(a, name),
        .lines = lines,
        .text = text,
        .jump = @min(req.line, count),
    } };
}

/// Git orders hunks by increasing line number. Compare before decoding controls.
pub fn mark(r: *Reader, raw: []const u8, patch: []const u8) void {
    var input = mem.splitScalar(u8, raw, '\n');
    var diff = mem.tokenizeScalar(u8, patch, '\n');
    var seen: usize = 0;
    var n: usize = 0;
    while (diff.next()) |line| switch (line[0]) {
        '@' => {
            const start = (mem.findScalar(u8, line, '+') orelse return) + 1;
            const end = mem.findAnyPos(u8, line, start, ", ") orelse return;
            n = std.fmt.parseInt(usize, line[start..end], 10) catch return;
        },
        ' ' => n += 1,
        '+' => {
            if (n > r.lines.len or n <= seen) break;
            while (seen + 1 < n) : (seen += 1) _ = input.next();
            if (!mem.eql(u8, input.next() orelse break, line[1..])) break;
            seen = n;
            r.lines[n - 1].added = true;
            n += 1;
        },
        else => {},
    } else return;
    r.changed = true;
    for (r.lines) |*line| line.added = false;
}

pub fn gutter(r: *const Reader) u16 {
    if (r.text.body.mode == .markdown) return 0;
    return 4 + @as(u16, std.math.log10_int(@max(1, r.lines.len)));
}

fn lineAt(r: *const Reader, pos: usize) usize {
    return std.sort.upperBound(Line, r.lines, pos, struct {
        fn cmp(at: usize, line: Line) std.math.Order {
            return std.math.order(at, line.start);
        }
    }.cmp);
}

pub fn header(r: *Reader, ui: *View, a: A, w: v.Window, first: bool) !void {
    const pal = ui.palette();
    const words = &@import("../i18n.zig").of(ui.lang).viewer;
    const margin = kit.marginAt(w.width);
    const x = pal.write(w, 0, margin, try a.print(kit.glyph.back ++ " {s}", .{words.reader_back}), .{ .fg = pal.accent });
    if (ui.ui.hits) |hits| hits.add(w, 0, margin, x, .{ .codepoint = v.Key.escape }, .{});
    const target = if (r.jump != 0) Viewer.rowAt(&r.text.body, r.lines[r.jump - 1].start) -| r.text.page / 3 else 0;
    if (first) r.text.top = @min(target, r.text.last());
    const at_jump = r.jump != 0 and r.text.top == @min(target, r.text.last());
    const n = if (r.text.body.mode == .markdown)
        r.lineAt(r.text.firstByte())
    else if (r.text.find.hit) |at|
        r.lineAt(at)
    else if (at_jump) r.jump else r.lineAt(r.text.firstByte());
    const count = if (r.picture) |*p| try a.print("{d} × {d}", .{ p.card.width, p.card.height }) else try a.print("{d}/{d}", .{ n, r.lines.len });
    const right = w.width -| margin -| theme.width(count);
    if (right > x) _ = kit.dim(pal, w, 0, right, count);
    _ = pal.write(w, 0, x + 2, try kit.cut(a, r.path, right -| x -| 3), .{ .fg = pal.text, .bold = true });
    if (r.changed and w.height >= 4) _ = kit.dim(pal, w, 1, margin, words.changed);
}

pub fn row(r: *const Reader, a: A, pal: *const theme.Palette, w: v.Window, y: u16, pos: usize, width: u16) !v.Color {
    if (r.text.body.mode == .markdown) return .default;
    const n = r.lineAt(pos);
    if (n == 0) return .default;
    const line = r.lines[n - 1];
    const jump = n == r.jump;
    const bg: v.Color = if (jump) pal.selection_bg else if (line.added) pal.diff_add_bg else .default;
    pal.bar(w, y, bg);
    if (pos == line.start and width != 0) {
        const number = try a.print("{d}", .{n});
        _ = pal.write(w, y, width - 3 - theme.width(number), number, .{ .fg = if (jump) pal.accent else pal.muted, .bold = jump, .bg = bg });
        if (line.added) _ = pal.write(w, y, width - 2, "+", .{ .fg = pal.success, .bg = bg });
    }
    return bg;
}
