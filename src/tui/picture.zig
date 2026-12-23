//! The Kitty graphics commands, and the picture page: a reader snapshot with one placement.
const std = @import("std");
const v = @import("vaxis");
const media = @import("media.zig");
const Picture = @This();
const A = std.mem.Allocator;
const Writer = std.Io.Writer;

card: media.Card,
png: []const u8 = "",
padding: []u8 = &.{},
stride: usize = 0,
size: ?v.Winsize = null,
tmux: bool = false,
id: u32 = 0,
deadline: i64 = 0,
phase: enum { blocks, waiting, sending, sharp } = .blocks,
offset: usize = 0,

pub fn load(a: A, path: []const u8, bytes: []const u8) !Picture {
    var p: Picture = .{ .card = .{ .path = try a.dupe(u8, path), .next = null } };
    errdefer p.deinit(a);
    try p.card.decode(a, bytes, true);
    if (bytes[0] == 0x89) p.png = try a.dupe(u8, bytes);
    return p;
}

pub fn deinit(p: *Picture, a: A) void {
    a.free(p.card.path);
    a.free(p.card.pixels);
    a.free(p.card.raster);
    a.free(p.png);
    a.free(p.padding);
}

fn command(tmux: bool, w: *Writer, comptime fmt: []const u8, args: anytype) !void {
    try w.writeAll(if (tmux) "\x1bPtmux;\x1b\x1b_G" else "\x1b_G");
    try w.print(fmt, args);
    try w.writeAll(if (tmux) "\x1b\x1b\\\x1b\\" else "\x1b\\");
}

/// tmux can turn a true-colour foreground into another colour, so an ID is a palette index from 16 and a top byte from 1.
pub fn nextId(last: *u32) u32 {
    const high = (last.* >> 24) % 255 + 1;
    var index = (last.* & 255) + @intFromBool(high == 1);
    if (index < 16 or index > 255) index = 16;
    last.* = high << 24 | index;
    return last.*;
}

pub fn query(w: *Writer, tmux: bool, id: u32) !void {
    try command(tmux, w, "a=q,i={d},s=1,v=1,t=d,f=24;AAAA", .{id});
}

/// Whether the terminal accepted query `id`, or null for a reply to another command.
pub fn answer(bytes: []const u8, id: u32) ?bool {
    var buf: [16]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "Gi={d};", .{id}) catch unreachable;
    return std.mem.eql(u8, std.mem.cutPrefix(u8, bytes, prefix) orelse return null, "OK");
}

const Format = struct { name: []const u8, width: usize, height: usize };

/// Send the next chunk, and the placement after the last one. Whether that was it.
pub fn chunk(w: *Writer, tmux: bool, id: u32, offset: *usize, data: []const u8, format: Format, cols: u16, rows: u16) !bool {
    const end = @min(data.len, offset.* + 3072);
    var buf: [4096]u8 = undefined;
    const text = std.base64.standard.Encoder.encode(&buf, data[offset.*..end]);
    const more = @intFromBool(end < data.len);
    if (offset.* == 0) {
        try command(tmux, w, "a=t,i={d},f={s},s={d},v={d},q=2,m={d};{s}", .{ id, format.name, format.width, format.height, more, text });
    } else try command(tmux, w, "q=2,m={d};{s}", .{ more, text });
    offset.* = end;
    if (end < data.len) return false;
    try command(tmux, w, "a=p,U=1,i={d},c={d},r={d},q=2", .{ id, cols, rows });
    return true;
}

/// Transparent pixels show `bg`.
pub fn placeholders(frame: A, win: v.Window, y: u16, left: u16, row: usize, cols: u16, id: u32, bg: v.Color) !void {
    for (0..cols) |col| {
        const cell = try frame.print("\u{10eeee}{u}{u}{u}", .{ marks[row], marks[col], marks[id >> 24] });
        win.writeCell(@intCast(left + col), y, .{ .char = .{ .grapheme = cell, .width = 1 }, .style = .{ .fg = .{ .index = @truncate(id) }, .bg = bg } });
    }
}

pub fn delete(w: *Writer, tmux: bool, id: u32) void {
    command(tmux, w, "a=d,d=I,i={d},q=2", .{id}) catch {};
}

pub fn reset(p: *Picture, w: *Writer) void {
    if (p.offset != 0) delete(w, p.tmux, p.id);
    p.phase = .blocks;
    p.id = 0;
    p.size = null;
    p.offset = 0;
}

pub fn prepare(p: *Picture, a: A, w: *Writer, size: v.Winsize, tmux: bool) !void {
    if (p.size) |old| {
        if (std.meta.eql(old, size)) return;
        p.reset(w);
    }
    p.tmux = tmux;
    p.size = size;
    if (size.rows < 3 or size.cols == 0) return;
    const cw: usize = if (size.x_pixel >= size.cols) size.x_pixel / size.cols else 8;
    const ch: usize = if (size.y_pixel >= size.rows) size.y_pixel / size.rows else 16;
    const c = &p.card;
    const fit = media.fit(c.width, c.height, size.cols * cw, (size.rows - 2) * ch);
    try c.scale(a, @max(1, fit.w / cw), @max(1, fit.h / ch));
    // A virtual placement fills at least one cell. Pad a smaller image instead of enlarging it.
    a.free(p.padding);
    p.padding = &.{};
    if (c.width < cw and c.height < ch) {
        if (cw > media.max_dim or ch > media.max_dim) return p.reset(w);
        p.stride = cw;
        p.padding = try a.alloc(u8, cw * ch * 4);
        @memset(p.padding, 0);
        for (0..c.height) |y| {
            const at = ((ch - c.height) / 2 + y) * cw + (cw - c.width) / 2;
            @memcpy(p.padding[4 * at ..][0 .. 4 * c.width], std.mem.sliceAsBytes(c.pixels[y * c.width ..][0..c.width]));
        }
    }
}

pub fn reply(p: *Picture, bytes: []const u8, now: i64) void {
    if (p.phase != .waiting or now >= p.deadline) return;
    p.phase = if (answer(bytes, p.id) orelse return) .sending else .blocks;
}

/// The TTY polls for input between chunks, outside View.mutex.
pub fn step(p: *Picture, w: *Writer, nonce: *u32, now: i64) !bool {
    if (p.size == null or p.size.?.rows < 3 or p.size.?.cols == 0) return false;
    if (p.id == 0) {
        if (p.card.cols > marks.len or p.card.rows > marks.len) return false;
        p.id = nextId(nonce);
        try query(w, p.tmux, p.id);
        p.phase = .waiting;
        p.deadline = now + 500;
    }
    if (p.phase != .sending) return false;
    const c = &p.card;
    const padded = p.padding.len != 0;
    const data = if (padded) p.padding else if (p.png.len != 0) p.png else std.mem.sliceAsBytes(c.pixels);
    const width = if (padded) p.stride else c.width;
    const height = if (padded) p.padding.len / 4 / width else c.height;
    const format = if (!padded and p.png.len != 0) "100" else "32";
    if (try chunk(w, p.tmux, p.id, &p.offset, data, .{ .name = format, .width = width, .height = height }, c.cols, c.rows)) p.phase = .sharp;
    return true;
}

pub fn paint(p: *Picture, frame: A, pal: *const @import("theme.zig").Palette, win: v.Window) !void {
    const c = &p.card;
    if (win.height < c.rows + 2 or win.width < c.cols) return;
    const left = (win.width - c.cols) / 2;
    for (0..c.rows) |row| {
        const y: u16 = @intCast((win.height - c.rows) / 2 + row);
        if (p.phase == .sharp) try placeholders(frame, win, y, left, row, c.cols, p.id, .default) else c.blocks(pal, win, y, left, row);
    }
}

// Kitty graphics protocol: rowcolumn-diacritics.txt, indexed from zero.
const marks = [_]u21{
    0x0305,  0x030D,  0x030E,  0x0310,  0x0312,  0x033D,  0x033E,  0x033F,  0x0346,  0x034A,  0x034B,  0x034C,
    0x0350,  0x0351,  0x0352,  0x0357,  0x035B,  0x0363,  0x0364,  0x0365,  0x0366,  0x0367,  0x0368,  0x0369,
    0x036A,  0x036B,  0x036C,  0x036D,  0x036E,  0x036F,  0x0483,  0x0484,  0x0485,  0x0486,  0x0487,  0x0592,
    0x0593,  0x0594,  0x0595,  0x0597,  0x0598,  0x0599,  0x059C,  0x059D,  0x059E,  0x059F,  0x05A0,  0x05A1,
    0x05A8,  0x05A9,  0x05AB,  0x05AC,  0x05AF,  0x05C4,  0x0610,  0x0611,  0x0612,  0x0613,  0x0614,  0x0615,
    0x0616,  0x0617,  0x0657,  0x0658,  0x0659,  0x065A,  0x065B,  0x065D,  0x065E,  0x06D6,  0x06D7,  0x06D8,
    0x06D9,  0x06DA,  0x06DB,  0x06DC,  0x06DF,  0x06E0,  0x06E1,  0x06E2,  0x06E4,  0x06E7,  0x06E8,  0x06EB,
    0x06EC,  0x0730,  0x0732,  0x0733,  0x0735,  0x0736,  0x073A,  0x073D,  0x073F,  0x0740,  0x0741,  0x0743,
    0x0745,  0x0747,  0x0749,  0x074A,  0x07EB,  0x07EC,  0x07ED,  0x07EE,  0x07EF,  0x07F0,  0x07F1,  0x07F3,
    0x0816,  0x0817,  0x0818,  0x0819,  0x081B,  0x081C,  0x081D,  0x081E,  0x081F,  0x0820,  0x0821,  0x0822,
    0x0823,  0x0825,  0x0826,  0x0827,  0x0829,  0x082A,  0x082B,  0x082C,  0x082D,  0x0951,  0x0953,  0x0954,
    0x0F82,  0x0F83,  0x0F86,  0x0F87,  0x135D,  0x135E,  0x135F,  0x17DD,  0x193A,  0x1A17,  0x1A75,  0x1A76,
    0x1A77,  0x1A78,  0x1A79,  0x1A7A,  0x1A7B,  0x1A7C,  0x1B6B,  0x1B6D,  0x1B6E,  0x1B6F,  0x1B70,  0x1B71,
    0x1B72,  0x1B73,  0x1CD0,  0x1CD1,  0x1CD2,  0x1CDA,  0x1CDB,  0x1CE0,  0x1DC0,  0x1DC1,  0x1DC3,  0x1DC4,
    0x1DC5,  0x1DC6,  0x1DC7,  0x1DC8,  0x1DC9,  0x1DCB,  0x1DCC,  0x1DD1,  0x1DD2,  0x1DD3,  0x1DD4,  0x1DD5,
    0x1DD6,  0x1DD7,  0x1DD8,  0x1DD9,  0x1DDA,  0x1DDB,  0x1DDC,  0x1DDD,  0x1DDE,  0x1DDF,  0x1DE0,  0x1DE1,
    0x1DE2,  0x1DE3,  0x1DE4,  0x1DE5,  0x1DE6,  0x1DFE,  0x20D0,  0x20D1,  0x20D4,  0x20D5,  0x20D6,  0x20D7,
    0x20DB,  0x20DC,  0x20E1,  0x20E7,  0x20E9,  0x20F0,  0x2CEF,  0x2CF0,  0x2CF1,  0x2DE0,  0x2DE1,  0x2DE2,
    0x2DE3,  0x2DE4,  0x2DE5,  0x2DE6,  0x2DE7,  0x2DE8,  0x2DE9,  0x2DEA,  0x2DEB,  0x2DEC,  0x2DED,  0x2DEE,
    0x2DEF,  0x2DF0,  0x2DF1,  0x2DF2,  0x2DF3,  0x2DF4,  0x2DF5,  0x2DF6,  0x2DF7,  0x2DF8,  0x2DF9,  0x2DFA,
    0x2DFB,  0x2DFC,  0x2DFD,  0x2DFE,  0x2DFF,  0xA66F,  0xA67C,  0xA67D,  0xA6F0,  0xA6F1,  0xA8E0,  0xA8E1,
    0xA8E2,  0xA8E3,  0xA8E4,  0xA8E5,  0xA8E6,  0xA8E7,  0xA8E8,  0xA8E9,  0xA8EA,  0xA8EB,  0xA8EC,  0xA8ED,
    0xA8EE,  0xA8EF,  0xA8F0,  0xA8F1,  0xAAB0,  0xAAB2,  0xAAB3,  0xAAB7,  0xAAB8,  0xAABE,  0xAABF,  0xAAC1,
    0xFE20,  0xFE21,  0xFE22,  0xFE23,  0xFE24,  0xFE25,  0xFE26,  0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187,
    0x1D188, 0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
};
