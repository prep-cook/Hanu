//! Retained turn-file patches, headers, and the shared row/file lookup.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const i18n = @import("i18n.zig");
const Doc = @import("render_text.zig");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const A = std.mem.Allocator;
const mem = std.mem;

const Bytes = std.ArrayList(u8);

/// A turn's changed files, copied from `Observer.files` with the hunks Git
/// kept, or from the journal as headers only.
pub const Files = struct {
    /// Why the whole list is missing (`timeout`, `scan incomplete`, …), or null.
    unavailable: ?[]const u8 = null,
    truncated: bool = false,
    list: std.ArrayList(File) = .empty,

    pub const File = struct {
        /// Root-relative, with control bytes and invalid UTF-8 escaped.
        path: []const u8,
        raw: []const u8 = "",
        patch: []const u8 = "",
        added: ?u64 = null,
        deleted: ?u64 = null,
        reason: ?[]const u8 = null,
        /// The hunks from the first `@@`, without terminal escapes or SGR.
        doc: Doc = .{},
        /// The path as the header shows it at `cols`, and whether the counts fit.
        shown: Bytes = .empty,
        counts: bool = true,
        cols: ?u16 = null,
        lang: m.Language = .en,

        fn deinit(f: *File, a: A) void {
            a.free(f.path);
            a.free(f.raw);
            a.free(f.patch);
            if (f.reason) |r| a.free(r);
            f.doc.deinit(a);
            f.shown.deinit(a);
        }
    };

    /// Null for a clean turn or a directory outside Git: nothing to show.
    pub fn copy(a: A, value: m.TurnFiles) !?Files {
        switch (value.state) {
            .not_git => return null,
            .ok => if (value.files.len == 0 and !value.truncated) return null,
            .unavailable => {},
        }
        var out: Files = .{ .truncated = value.truncated };
        errdefer out.deinit(a);
        if (value.state == .unavailable) {
            out.unavailable = try a.dupe(u8, value.reason orelse "snapshot failed");
            return out;
        }
        try out.list.ensureTotalCapacity(a, value.files.len);
        for (value.files) |in| {
            var f: File = .{ .path = try escapePath(a, in.path), .added = in.added, .deleted = in.deleted };
            errdefer f.deinit(a);
            f.raw = try a.dupe(u8, in.path);
            f.patch = try a.dupe(u8, in.hunks);
            if (in.reason) |r| f.reason = try a.dupe(u8, r);
            try hunks(a, &f.doc, in.hunks);
            out.list.appendAssumeCapacity(f);
        }
        return out;
    }

    pub fn deinit(f: *Files, a: A) void {
        if (f.unavailable) |r| a.free(r);
        for (f.list.items) |*file| file.deinit(a);
        f.list.deinit(a);
    }
};

/// Show control bytes, invalid UTF-8 and the backslash itself as escapes, so
/// a file name can neither drive the terminal nor pass for another name.
pub fn escapePath(a: A, raw: []const u8) ![]const u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) {
        const n = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        // C1 controls and the line and paragraph separators stay escaped.
        const cp: u21 = if (n > 1 and n <= raw.len - i) std.unicode.utf8Decode(raw[i..][0..n]) catch 0 else 0;
        if (cp >= 0xa0 and cp != 0x2028 and cp != 0x2029) {
            try out.appendSlice(a, raw[i..][0..n]);
            i += n;
            continue;
        }
        const b = raw[i];
        switch (b) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '\t' => try out.appendSlice(a, "\\t"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            0x20...0x5b, 0x5d...0x7e => try out.append(a, b),
            else => try out.print(a, "\\x{x:0>2}", .{b}),
        }
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// File content is literal: an escape sequence never runs past its line and
/// SGR never colors it. Only the diff sign styles a row.
fn hunks(a: A, d: *Doc, raw: []const u8) !void {
    var lines_ = mem.splitScalar(u8, mem.trimEnd(u8, raw, "\n"), '\n');
    var first = true;
    while (lines_.next()) |line| {
        d.decoder = .{};
        if (!first) try d.append(a, "\n");
        first = false;
        try d.append(a, line);
        try d.finish(a);
    }
    d.decoder = .{};
    d.runs.clearRetainingCapacity();
}

pub const Target = union(enum) { row: usize, file: usize };
pub fn Diff(comptime C: type) type {
    return struct {
        const Ctx = C.Ctx;
        const Fold = C.Fold;
        /// Changed files listed under a summary before `+N files`.
        const files_shown = 5;
        /// The hunks below one file's header: the first five rows and a fold line,
        /// all of them in the Ctrl+O view. A patch over its size limit keeps its
        /// counts and says so instead. Label texts are filled in when painted.
        fn fileBody(f: *const Files.File, pal: *const theme.Palette, fold: Fold) C.Body {
            const n = C.docLines(&f.doc);
            const note: ?C.Label = if (f.added != null and f.reason != null) .{ .text = "", .style = .{ .fg = pal.warning } } else null;
            if (fold == .expanded or n <= C.ok_lines) return .{ .label = note, .head = n, .diff = true };
            return .{ .label = note, .head = C.ok_lines, .fold = .{ .text = "", .style = .{ .fg = pal.muted } }, .diff = true };
        }

        /// Files listed one by one: five, or every retained file in the Ctrl+O view.
        fn listed(f: *const Files, fold: Fold) []const Files.File {
            return f.list.items[0..if (fold == .expanded) f.list.items.len else @min(f.list.items.len, files_shown)];
        }

        /// Locate a file by painted row, or the same file after reflow. The end
        /// position (no file) is also where the optional list notices start.
        const FileAt = struct { start: usize, index: usize, file: ?*const Files.File = null, body: C.Body = .{} };

        pub fn fileAt(f: *const Files, pal: *const theme.Palette, fold: Fold, target: Target) FileAt {
            const shown = listed(f, fold);
            var start: usize = 0;
            for (shown, 0..) |*file, i| {
                const body = fileBody(file, pal, fold);
                const end = start + 1 + body.count();
                if (switch (target) {
                    .row => |j| j < end,
                    .file => |index| i == index,
                })
                    return .{ .start = start, .index = i, .file = file, .body = body };
                start = end;
            }
            return .{ .start = start, .index = shown.len };
        }

        pub fn count(f: *const Files, c: Ctx) usize {
            if (f.unavailable != null) return 1;
            const end = fileAt(f, c.pal, c.fold, .{ .file = f.list.items.len });
            return end.start + @intFromBool(end.index < f.list.items.len) + @intFromBool(f.truncated);
        }

        /// What row `j` of a files cell shows.
        const Spot = union(enum) {
            unavailable: []const u8,
            header: usize,
            body: struct { file: *const Files.File, p: C.Body, k: usize },
            more: usize,
            truncated,
            none,
        };

        fn spot(f: *const Files, c: Ctx, j: usize) Spot {
            if (f.unavailable) |why| return if (j == 0) .{ .unavailable = why } else .none;
            const at = fileAt(f, c.pal, c.fold, .{ .row = j });
            var k = j - at.start;
            if (at.file) |file| {
                if (k == 0) return .{ .header = at.index };
                return .{ .body = .{ .file = file, .p = at.body, .k = k - 1 } };
            }
            if (at.index < f.list.items.len) {
                if (k == 0) return .{ .more = f.list.items.len - at.index };
                k -= 1;
            }
            return if (k == 0 and f.truncated) .truncated else .none;
        }

        fn reason(lang: m.Language, raw: []const u8) []const u8 {
            // The journal retains the original reason. Leave unfamiliar values alone.
            const words = &i18n.of(lang).chat;
            if (mem.eql(u8, raw, "unknown")) return i18n.of(lang).viewer.unknown;
            inline for (.{ "binary", "large", "size_limit", "conversion", "timeout", "paths", "large_diff", "scan", "snapshot" }) |key| {
                if (mem.eql(u8, raw, @field(i18n.of(.en).chat, key))) return @field(words.*, key);
            }
            return raw;
        }

        /// `+3 −1`, or why a file has no counts.
        fn countsText(a: A, f: *const Files.File) ![]const u8 {
            if (f.added) |n| return a.print("+{d} " ++ kit.glyph.minus ++ "{d}", .{ n, f.deleted orelse 0 });
            return a.print("{s} ({s})", .{ i18n.of(f.lang).chat.missing, reason(f.lang, f.reason orelse "unknown") });
        }

        const header_gap = 2;

        /// Fit a file header into `cols`: the whole path, then with its leading
        /// directories elided, then without the counts, then cut on a grapheme.
        fn fitHeader(f: *Files.File, gpa: A, a: A, cols: u16) !void {
            f.cols = cols;
            f.shown.clearRetainingCapacity();
            const counts = theme.width(try countsText(a, f)) + header_gap;
            if (cols > counts) if (elided(a, f.path, cols - counts)) |path| {
                f.counts = true;
                return f.shown.appendSlice(gpa, path);
            };
            f.counts = false;
            const base = if (mem.findScalarLast(u8, f.path, '/')) |i| f.path[i + 1 ..] else f.path;
            const last = if (base.len == f.path.len) base else try mem.concat(a, u8, &.{ kit.glyph.ellipsis ++ "/", base });
            try f.shown.appendSlice(gpa, try kit.cut(a, last, cols));
        }

        /// `path`, or `…/rest` dropping whole leading directories, within `cols`.
        fn elided(a: A, path: []const u8, cols: u16) ?[]const u8 {
            if (theme.width(path) <= cols) return path;
            var at: usize = 0;
            while (mem.findScalarPos(u8, path, at, '/')) |i| : (at = i + 1) {
                const rest = path[i + 1 ..];
                if (rest.len == 0) break;
                // A path of escapes can saturate the width: never add past it.
                if (theme.width(rest) +| theme.width(kit.glyph.ellipsis ++ "/") <= cols) return mem.concat(a, u8, &.{ kit.glyph.ellipsis ++ "/", rest }) catch null;
            }
            return null;
        }

        pub fn layout(f: *Files, c: Ctx, width: u16, x: u16) !void {
            for (f.list.items) |*file| {
                try file.doc.layout(c.gpa, width -| C.body_x);
                if (file.cols != width -| x or file.lang != c.lang) {
                    file.lang = c.lang;
                    try fitHeader(file, c.gpa, c.a, width -| x);
                }
            }
        }

        pub fn selectable(f: *const Files, c: Ctx, width: u16, x: u16, j: usize) ?Selection.Row {
            return switch (spot(f, c, j)) {
                .header => |i| if (f.list.items[i].shown.items.len == 0) null else .{ .text = f.list.items[i].shown.items, .x = x, .limit = width },
                .body => |at| C.selectBody(&at.file.doc, at.p, at.k, width),
                else => null,
            };
        }

        pub fn paint(f: *const Files, c: Ctx, w: v.Window, y: u16, x: u16, j: usize) !void {
            const pal = c.pal;
            const words = &i18n.of(c.lang).chat;
            switch (spot(f, c, j)) {
                .none => {},
                .unavailable => |why| _ = pal.write(w, y, x, try c.a.print("{s} ({s})", .{ words.diff_missing, reason(c.lang, why) }), .{ .fg = pal.warning }),
                .more => |n| {
                    const end = kit.dim(pal, w, y, x, try c.a.print("+{d} {s}", .{ n, if (n == 1) words.file else words.files }));
                    _ = C.action(c, w, y, end, .fold);
                },
                .truncated => _ = pal.write(w, y, x, words.truncated, .{ .fg = pal.warning }),
                .header => |index| {
                    const file = &f.list.items[index];
                    var end = pal.write(w, y, x, file.shown.items, .{ .fg = pal.text });
                    const active = if (c.paths) |map| map.file(w, y, x, file.shown.items, .{ .control = .file, .id = c.serial, .arg = @intCast(index) }) else false;
                    if (!file.counts) return;
                    end += header_gap;
                    if (file.added) |n| {
                        end = pal.write(w, y, end, try c.a.print("+{d}", .{n}), .{ .fg = pal.success });
                        end = pal.write(w, y, end + 1, try c.a.print(kit.glyph.minus ++ "{d}", .{file.deleted orelse 0}), .{ .fg = pal.@"error" });
                    } else end = pal.write(w, y, end, try countsText(c.a, file), .{ .fg = pal.warning });
                    const hint = i18n.of(c.lang).viewer.click_open;
                    if (active and w.width -| end >= theme.width(hint) + 3) _ = kit.dim(pal, w, y, end, try c.a.print(" ({s})", .{hint}));
                },
                .body => |at| {
                    var p = at.p;
                    if (p.label) |*label| label.text = try c.a.print("{s} ({s})", .{ words.patch_missing, reason(c.lang, at.file.reason.?) });
                    if (p.fold) |*more| more.* = try C.expand(c, C.docLines(&at.file.doc) - p.head, false, "");
                    C.paintBody(c, w, y, &at.file.doc, p, at.k);
                },
            }
        }
    };
}
