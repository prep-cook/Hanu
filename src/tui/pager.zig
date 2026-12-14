//! A single decoded window on an already validated archive handle.

const std = @import("std");
const Doc = @import("render_text.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Archive = @This();

pub const limit = 512 * 1024;
pub const chunk = 32 * 1024;

file: Io.File,
io: Io,
name: []const u8,
size: u64,
offset: u64 = 0,
end: u64 = 0,
span: usize = limit,
start: Checkpoint = .{},

pub fn open(a: A, runtime: *@import("hanu_runtime"), path: []const u8) !Archive {
    const file = try runtime.session.openArchive(path);
    errdefer file.close(runtime.io);
    return .{
        .file = file,
        .io = runtime.io,
        .size = try file.length(runtime.io),
        .name = try a.dupe(u8, Io.Dir.path.basename(path)),
    };
}

pub fn close(arc: Archive, a: A) void {
    arc.file.close(arc.io);
    a.free(arc.name);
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
        const part = buf[0..@min(left, buf.len)];
        try reader.readSliceAll(part);
        try doc.append(a, part);
        left -= part.len;
    }
}

fn load(arc: *Archive, a: A, doc: *Doc, p: Anchor) !usize {
    const offset = @min(p.raw -| arc.span / 2, arc.size -| arc.span);
    const end = @min(offset + arc.span, arc.size);
    var reader = arc.file.reader(arc.io, &.{});
    var buf: [chunk]u8 = undefined;
    doc.reset();
    // Sliding forward and jumping to a scan result both have a known decoder
    // checkpoint. Direct seeks use bounded look-behind rather than replaying the file.
    const seed = p.seed orelse Checkpoint{ .pos = offset -| chunk };
    try reader.seekTo(seed.pos);
    doc.decoder = seed.decoder;
    while (reader.logicalPos() < offset) {
        const part = buf[0..@min(offset - reader.logicalPos(), buf.len)];
        try reader.interface.readSliceAll(part);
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
    while (doc.decoder.un != 0 and reader.logicalPos() < end) {
        try reader.interface.readSliceAll(buf[0..1]);
        const byte = buf[0];
        if (byte & 0xc0 != 0x80) {
            try reader.seekTo(reader.logicalPos() - 1);
            doc.decoder.un = 0;
            break;
        }
        try doc.append(a, &.{byte});
        doc.text.clearRetainingCapacity();
        doc.runs.clearRetainingCapacity();
    }
    const start = reader.logicalPos();
    arc.start = .{ .pos = start, .decoder = doc.decoder };
    const cut = @min(end, @max(start, p.raw));
    try read(doc, a, &reader.interface, cut - start, &buf);
    const at: i64 = @intCast(doc.text.items.len);
    try read(doc, a, &reader.interface, end - cut, &buf);
    if (end == arc.size) try doc.finish(a);
    arc.offset = offset;
    arc.end = end;
    return @intCast(std.math.clamp(at + p.delta, 0, @as(i64, @intCast(doc.text.items.len))));
}

pub fn window(arc: *Archive, a: A, doc: *Doc, info: *Doc, p: Anchor) !usize {
    doc.text_limit = limit;
    try doc.text.ensureTotalCapacityPrecise(a, @min(limit, arc.size *| 4));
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
    const label = if (arc.size > arc.span)
        try a.print("bytes {d}..{d} of {d} · 512 KiB window · artifacts/{s}", .{ arc.offset, arc.end, arc.size, arc.name })
    else
        try a.print("artifacts/{s} · {d} bytes", .{ arc.name, arc.size });
    defer a.free(label);
    try info.replace(a, label);
    return at;
}
