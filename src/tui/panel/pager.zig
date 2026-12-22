//! A single decoded window on an already validated archive handle. Positions
//! are u64 and every read is a bounded positional read, so an archive past
//! 4 GiB pages like a small one. A background archive is read only up to its
//! verified saved prefix, never into the bytes its task discarded.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const i18n = @import("../i18n.zig");
const Doc = @import("../render_text.zig");
const sep = @import("../ui.zig").glyph.sep;
const A = std.mem.Allocator;
const Io = std.Io;
const Archive = @This();

pub const limit = 512 * 1024;
pub const chunk = 32 * 1024;

lang: m.Language = .en,
file: Io.File,
io: Io,
name: []const u8,
/// The bytes a window may cover: the file's length, at most a background
/// task's saved prefix.
size: u64,
offset: u64 = 0,
end: u64 = 0,
span: usize = limit,
start: Checkpoint = .{},
/// A background task's archive facts, shown with the window and bounding it.
facts: ?m.task.Progress = null,

pub fn open(a: A, runtime: *rt, lang: m.Language, path: []const u8, facts: ?m.task.Progress) !Archive {
    const file = try rt.openArchiveAt(runtime.io, runtime.sessionDir(), path);
    errdefer file.close(runtime.io);
    var arc: Archive = .{
        .file = file,
        .lang = lang,
        .io = runtime.io,
        .size = 0,
        .facts = facts,
        .name = try a.dupe(u8, std.mem.cutPrefix(u8, path, "artifacts/") orelse Io.Dir.path.basename(path)),
    };
    arc.size = try arc.extent();
    return arc;
}

pub fn close(arc: Archive, a: A) void {
    arc.file.close(arc.io);
    a.free(arc.name);
}

/// Whether `path` still names this handle's file: the same device and inode.
pub fn names(arc: *const Archive, runtime: *rt, path: []const u8) !bool {
    const file = try rt.openArchiveAt(runtime.io, runtime.sessionDir(), path);
    defer file.close(arc.io);
    return sameFile(arc.file, file);
}

fn sameFile(x: Io.File, y: Io.File) !bool {
    if (builtin.os.tag == .linux) {
        const l = std.os.linux;
        var st: [2]l.Statx = undefined;
        for ([_]Io.File{ x, y }, &st) |f, *s| {
            if (l.statx(f.handle, "", l.AT.EMPTY_PATH, .{ .INO = true }, s) != 0 or !s.mask.INO) return error.Unexpected;
        }
        return st[0].dev_major == st[1].dev_major and st[0].dev_minor == st[1].dev_minor and st[0].ino == st[1].ino;
    }
    var st: [2]std.c.Stat = undefined;
    for ([_]Io.File{ x, y }, &st) |f, *s| if (std.c.fstat(f.handle, s) != 0) return error.Unexpected;
    return st[0].dev == st[1].dev and st[0].ino == st[1].ino;
}

/// The readable length now: the file's, capped by the saved prefix.
pub fn extent(arc: *const Archive) !u64 {
    const len = try arc.file.length(arc.io);
    return if (arc.facts) |p| @min(len, p.saved_bytes) else len;
}

/// Take a live task's newest facts and extent. True when the extent moved.
pub fn refresh(arc: *Archive, facts: m.task.Progress) !bool {
    arc.facts = facts;
    const size = try arc.extent();
    defer arc.size = size;
    return size != arc.size;
}

pub fn complete(arc: Archive, a: A, total: u64, doc: *Doc) !void {
    if (arc.size != total) return error.SizeMismatch;
    if (arc.size > @import("term_proto").max_clipboard) return error.ClipboardTooLarge;
    var reader = arc.file.reader(arc.io, &.{});
    var buf: [8192]u8 = undefined;
    try read(doc, a, &reader.interface, arc.size, &buf);
    if (try arc.file.length(arc.io) != total) return error.SizeMismatch;
    try doc.finish(a);
}

pub const Checkpoint = struct { pos: u64 = 0, decoder: Doc.Decoder = .{} };

// The raw cut is shared by both windows. Distances from it are measured in
// decoded bytes, not file bytes: tabs expand and control strings disappear.
pub const Anchor = struct { raw: u64, delta: i64 = 0, seed: ?Checkpoint = null };

pub fn read(doc: *Doc, a: A, reader: *Io.Reader, count: u64, buf: []u8) !void {
    var left = count;
    while (left != 0) {
        const part = buf[0..@intCast(@min(left, buf.len))];
        try reader.readSliceAll(part);
        try doc.append(a, part);
        left -= part.len;
    }
}

/// Fill `buf` from `pos`; a file shorter than that is a short read.
fn readAt(arc: *const Archive, buf: []u8, pos: u64) !void {
    if (try arc.file.readPositionalAll(arc.io, buf, pos) != buf.len) return error.EndOfStream;
}

/// Decode `from..to` into `doc`, one chunk at a time.
fn decode(arc: *const Archive, a: A, doc: *Doc, from: u64, to: u64, buf: []u8) !void {
    var pos = from;
    while (pos < to) {
        const part = buf[0..@intCast(@min(to - pos, buf.len))];
        try arc.readAt(part, pos);
        try doc.append(a, part);
        pos += part.len;
    }
}

fn load(arc: *Archive, a: A, doc: *Doc, p: Anchor) !usize {
    const offset = @min(p.raw -| arc.span / 2, arc.size -| arc.span);
    const end = @min(offset + arc.span, arc.size);
    var buf: [chunk]u8 = undefined;
    doc.reset();
    // Sliding forward and jumping to a scan result both have a known decoder
    // checkpoint. Direct seeks use bounded look-behind rather than replaying the file.
    const seed = p.seed orelse Checkpoint{ .pos = offset -| chunk };
    var pos = seed.pos;
    doc.decoder = seed.decoder;
    while (pos < offset) {
        const part = buf[0..@intCast(@min(offset - pos, buf.len))];
        try arc.readAt(part, pos);
        pos += part.len;
        var skip: usize = 0;
        if (p.seed == null and seed.pos != 0) {
            while (skip < part.len and part[skip] & 0xc0 == 0x80) skip += 1;
        }
        try doc.append(a, part[skip..]);
        doc.text.clearRetainingCapacity();
        doc.runs.clearRetainingCapacity();
    }
    // The leading partial character belongs to the preceding range, including
    // for a reverse search. Consume only real continuation bytes.
    while (doc.decoder.un != 0 and pos < end) {
        try arc.readAt(buf[0..1], pos);
        if (buf[0] & 0xc0 != 0x80) {
            doc.decoder.un = 0;
            break;
        }
        pos += 1;
        try doc.append(a, buf[0..1]);
        doc.text.clearRetainingCapacity();
        doc.runs.clearRetainingCapacity();
    }
    const start = pos;
    arc.start = .{ .pos = start, .decoder = doc.decoder };
    const cut = @min(end, @max(start, p.raw));
    try arc.decode(a, doc, start, cut, &buf);
    const at: i64 = @intCast(doc.text.items.len);
    try arc.decode(a, doc, cut, end, &buf);
    if (end == arc.size) try doc.finish(a);
    arc.offset = offset;
    arc.end = end;
    return @intCast(std.math.clamp(at + p.delta, 0, @as(i64, @intCast(doc.text.items.len))));
}

pub fn window(arc: *Archive, a: A, doc: *Doc, info: *Doc, p: Anchor) !usize {
    doc.text_limit = limit;
    try doc.text.ensureTotalCapacityPrecise(a, @intCast(@min(limit, arc.size *| 4)));
    // Even a file full of tabs must fit the decoded byte budget.
    const at = while (true) {
        break arc.load(a, doc, p) catch |err| switch (err) {
            error.TextTooLong => {
                arc.span /= 2;
                continue;
            },
            else => return err,
        };
    };
    try arc.describe(a, info);
    return at;
}

/// The window's place in the file, then a background task's archive facts.
/// A saved prefix is never called the whole log.
pub fn describe(arc: *const Archive, a: A, info: *Doc) !void {
    var label: Io.Writer.Allocating = .init(a);
    defer label.deinit();
    const w = &label.writer;
    const words = &i18n.of(arc.lang).viewer;
    if (arc.size > arc.span) {
        if (arc.lang == .en)
            try w.print("bytes {d}..{d} of {d}", .{ arc.offset, arc.end, arc.size })
        else
            try w.print("{d}..{d} / {d} {s}", .{ arc.offset, arc.end, arc.size, words.byte_unit });
        try w.print(sep ++ "{s}" ++ sep ++ "artifacts/{s}", .{ words.window, arc.name });
    } else try w.print("artifacts/{s}" ++ sep ++ "{d} {s}", .{ arc.name, arc.size, words.byte_unit });
    if (arc.facts) |facts| {
        try w.writeByte('\n');
        try writeStatus(w, arc.lang, facts);
    }
    try info.replace(a, label.written());
}

pub fn writeStatus(w: *Io.Writer, lang: m.Language, facts: m.task.Progress) !void {
    if (lang == .en) return m.feedback.writeArchiveStatus(w, facts);
    const words = &i18n.of(lang).viewer;
    try w.print("{s} {d}/{d} B", .{ words.saved, facts.saved_bytes, facts.observed_bytes });
    if (facts.cut) |cause| try w.print(sep ++ "{s} {t} @ {d} B", .{ words.cut, cause, facts.cut_offset.? });
    if (facts.archive_error) |err| try w.print(sep ++ "{s}：{t}", .{ words.io_failure, err });
    if (facts.log_incomplete) try w.print("（{s}）", .{words.incomplete});
}
