//! Local-only previews. A document owns its cards across reflow and streaming edits.

const std = @import("std");
const v = @import("vaxis");
const t = @import("theme.zig");
const kitty = @import("picture.zig");
const Previews = @import("previews.zig");
const marks = @import("ui.zig").glyph;
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Image = v.zigimg.Image;

const RGB = [3]u8;
const RGBA = v.zigimg.color.Rgba32;
pub const max_bytes = 8 * 1024 * 1024;
pub const max_dim = 4096;
const max_cols = 60;
const max_rows = 16;
/// Pixels kept for a preview: the fewest that leave the tick labels of a 2200 × 1500 chart readable.
const kept: Size = .{ .w = max_cols * 15, .h = max_rows * 32 };

pub const Cache = struct {
    as_text: bool = false,
    head: ?*Card = null,
    io: ?Io = null,
    cwd: []const u8 = "",

    pub fn deinit(c: *Cache, a: A) void {
        while (c.head) |card| {
            c.head = card.next;
            a.free(card.path);
            a.free(card.full);
            a.free(card.alt);
            a.free(card.label);
            a.free(card.pixels);
            a.free(card.raster);
            a.destroy(card);
        }
    }

    pub fn get(c: *Cache, a: A, alt: []const u8, path: []const u8) !*Card {
        var it = c.head;
        while (it) |card| : (it = card.next) {
            if (mem.eql(u8, path, card.path) and mem.eql(u8, alt, card.alt)) return card;
        }
        const card = try a.create(Card);
        errdefer a.destroy(card);
        card.* = .{ .path = try a.dupe(u8, path), .next = c.head };
        errdefer a.free(card.path);
        card.alt = try a.dupe(u8, alt);
        errdefer a.free(card.alt);
        if (c.io) |io| card.load(a, io, c.cwd) catch {};
        errdefer a.free(card.pixels);
        errdefer a.free(card.full);
        const name = Io.Dir.path.basename(path);
        card.label = if (card.pixels.len == 0)
            try a.print("{s}{s}{s} (unavailable)", .{ alt, if (alt.len > 0) marks.sep else "", path })
        else
            try a.print("{s} · {d}×{d}", .{ if (alt.len > 0) alt else name, card.width, card.height });
        card.label_width = t.width(card.label);
        c.head = card;
        return card;
    }
};

fn localPath(target: []const u8) ?[]const u8 {
    var path = mem.trim(u8, target, " ");
    if (std.ascii.startsWithIgnoreCase(path, "file://")) {
        path = path[7..];
        if (!mem.startsWith(u8, path, "/")) return null; // no URL authority
    }
    if (path.len == 0 or mem.startsWith(u8, path, "//") or mem.findAny(u8, path, "\\\x00\n\r") != null or
        mem.findScalar(u8, mem.sliceTo(path, '/'), ':') != null) return null;
    return path;
}

/// Pre-screen existing devices; return only a verified regular fd even if the path changes.
pub fn openRegular(io: Io, path: []const u8) !Io.File {
    const dir = Io.Dir.cwd();
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.InvalidSize;
    const fd = try std.posix.openat(dir.handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidSize;
    return file;
}

// Bound the canvas *before* zigimg allocates pixel storage. Unknown formats do not
// get a speculative decode. JPEG SOF may follow arbitrary EXIF/ICC segments.
pub fn dimensions(b: []const u8) ?[2]u32 {
    if (b.len < 26) return null;
    if (mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"))
        return .{ mem.readInt(u32, b[16..20], .big), mem.readInt(u32, b[20..24], .big) };
    if (mem.startsWith(u8, b, "BM") and mem.readInt(u32, b[14..18], .little) >= 40)
        return .{ mem.readInt(u32, b[18..22], .little), @abs(mem.readInt(i32, b[22..26], .little)) };
    if (mem.startsWith(u8, b, "GIF87a") or mem.startsWith(u8, b, "GIF89a"))
        return .{ mem.readInt(u16, b[6..8], .little), mem.readInt(u16, b[8..10], .little) };
    if (mem.startsWith(u8, b, "qoif")) return .{ mem.readInt(u32, b[4..8], .big), mem.readInt(u32, b[8..12], .big) };
    var rest = mem.cutPrefix(u8, b, "\xff\xd8") orelse return null;
    while (rest.len >= 9 and rest[0] == 0xff) {
        if (rest[1] == 0xff) {
            rest = rest[1..];
            continue;
        }
        const size = mem.readInt(u16, rest[2..4], .big);
        if (size < 2 or size > rest.len - 2) return null;
        switch (rest[1]) {
            0xc0...0xc2 => return .{ mem.readInt(u16, rest[7..9], .big), mem.readInt(u16, rest[5..7], .big) },
            0xda, 0xd9 => return null,
            else => rest = rest[2..][size..],
        }
    }
    return null;
}

const Size = struct { w: usize, h: usize };

pub fn fit(w: usize, h: usize, cols: usize, rows: usize) Size {
    const x = @min(w, cols);
    const y = @min(h, rows);
    if (x * h <= y * w) return .{ .w = x, .h = @max(1, (x * h + w / 2) / w) };
    return .{ .h = y, .w = @max(1, (y * w + h / 2) / h) };
}

fn average(sum: u64, n: u64) u8 {
    return if (n == 0) 0 else @intCast((sum + n / 2) / n);
}

/// Average in premultiplied color, retaining alpha for both cached sizes.
fn sample(a: A, src: []const RGBA, sw: usize, sh: usize, size: Size) ![]RGBA {
    const result = try a.alloc(RGBA, size.w * size.h);
    for (0..size.h) |y| {
        const top = y * sh / size.h;
        const bottom = @max(top + 1, (y + 1) * sh / size.h);
        for (0..size.w) |x| {
            const left = x * sw / size.w;
            const right = @max(left + 1, (x + 1) * sw / size.w);
            var sum: [3]u64 = @splat(0);
            var alpha: u64 = 0;
            for (top..bottom) |row| {
                for (src[row * sw + left .. row * sw + right]) |p| {
                    alpha += p.a;
                    sum[0] += @as(u64, p.r) * p.a;
                    sum[1] += @as(u64, p.g) * p.a;
                    sum[2] += @as(u64, p.b) * p.a;
                }
            }
            result[y * size.w + x] = .{
                .r = average(sum[0], alpha),
                .g = average(sum[1], alpha),
                .b = average(sum[2], alpha),
                .a = average(alpha, (right - left) * (bottom - top)),
            };
        }
    }
    return result;
}

fn blend(p: RGBA, surface: RGB) RGB {
    var rgb = RGB{ p.r, p.g, p.b };
    const alpha: u16 = p.a;
    for (&rgb, surface) |*c, bg| c.* = @intCast((c.* * alpha + bg * (255 - alpha) + 127) / 255);
    return rgb;
}

/// What transparent pixels lie on.
pub fn backdrop(pal: *const t.Palette) RGB {
    if (pal.tool_bg == .rgb) return pal.tool_bg.rgb;
    return if (pal.overlay_bg == .rgb) pal.overlay_bg.rgb else .{ 0x1f, 0x1d, 0x2e };
}

pub const Card = struct {
    next: ?*Card,
    path: []const u8,
    full: []const u8 = "",
    alt: []const u8 = "",
    label: []const u8 = "",
    label_width: u16 = 0,
    width: usize = 0,
    height: usize = 0,
    source: Size = .{ .w = 0, .h = 0 },
    pixels: []RGBA = &.{},
    raster: []RGBA = &.{},
    cols: u16 = 0,
    rows: u16 = 0,

    fn load(card: *Card, a: A, io: Io, cwd: []const u8) !void {
        const path = localPath(card.path) orelse return error.NotLocal;
        var temp = std.heap.ArenaAllocator.init(a);
        defer temp.deinit();
        const tmp = temp.allocator();
        const full = if (Io.Dir.path.isAbsolute(path)) path else try Io.Dir.path.join(tmp, &.{ cwd, path });
        const bytes = blk: {
            const file = try openRegular(io, full);
            defer file.close(io);
            const stat = try file.stat(io);
            if (stat.size == 0 or stat.size > max_bytes) return error.InvalidSize;
            const data = try tmp.alloc(u8, @intCast(stat.size));
            if (try file.readPositionalAll(io, data, 0) != data.len or try file.length(io) != stat.size) return error.FileChanged;
            break :blk data;
        };
        const saved = try a.dupe(u8, full);
        errdefer a.free(saved);
        try card.decode(a, bytes, false);
        card.full = saved;
    }

    pub fn decode(card: *Card, a: A, bytes: []const u8, page: bool) !void {
        const dims = dimensions(bytes) orelse return error.UnknownFormat;
        for (dims) |n| if (n == 0 or n > max_dim) return error.InvalidSize;
        // Frames and decoder scratch must also be bounded (e.g. animated GIFs).
        // Reserve address space; only pages actually used by zigimg are touched.
        const pages = std.heap.page_allocator;
        const limit = 256 * 1024 * 1024;
        const buf = pages.rawAlloc(limit, .@"1", @returnAddress()) orelse return error.OutOfMemory;
        defer pages.rawFree(buf[0..limit], .@"1", @returnAddress());
        var pool = std.heap.FixedBufferAllocator.init(buf[0..limit]);
        var img = try Image.fromMemory(pool.allocator(), bytes);
        if (img.width != dims[0] or img.height != dims[1]) return error.InvalidSize;
        try img.convert(pool.allocator(), .rgba32);
        if (img.pixels.rgba32.len != img.width * img.height) return error.InvalidSize;
        card.width = img.width;
        card.height = img.height;
        if (page) {
            card.source = .{ .w = img.width, .h = img.height };
            card.pixels = try a.dupe(RGBA, img.pixels.rgba32);
            return;
        }
        card.source = fit(img.width, img.height, kept.w, kept.h);
        card.pixels = try sample(a, img.pixels.rgba32, img.width, img.height, card.source);
    }

    pub fn layout(card: *Card, a: A, width: u16) !void {
        if (card.pixels.len == 0) return;
        const size = fit(card.width, card.height, @min(max_cols, @max(1, width -| 4)), max_rows * 2);
        const rows = (size.h + 1) / 2;
        try card.scale(a, size.w, rows);
    }

    pub fn scale(card: *Card, a: A, cols: usize, rows: usize) !void {
        if (card.cols == cols and card.rows == rows) return;
        const raster = try sample(a, card.pixels, card.source.w, card.source.h, .{ .w = cols, .h = rows * 2 });
        a.free(card.raster);
        card.raster = raster;
        card.cols = @intCast(cols);
        card.rows = @intCast(rows);
    }

    pub fn edgeAt(card: *const Card, w: v.Window) u16 {
        return @min(w.width, @max(card.cols + 4, card.label_width +| 7));
    }

    /// Half blocks, or the picture itself once `sharp` has it in the terminal.
    pub fn paint(card: *const Card, pal: *const t.Palette, w: v.Window, y: u16, line: u16, sharp: ?Previews.Painter) !void {
        const border: v.Style = .{ .fg = pal.border };
        const edge = card.edgeAt(w);
        if (line == 0 or line > card.rows) {
            const top = line == 0;
            pal.fill(w, y, 0, edge, marks.rule, border);
            _ = pal.write(w, y, 0, if (top) marks.top_left else marks.bottom_left, border);
            _ = pal.write(w, y, edge -| 1, if (top) marks.top_right else marks.bottom_right, border);
            if (top and edge > 6) {
                const style: v.Style = .{ .fg = if (card.rows == 0) pal.muted else pal.accent };
                const suffix = " (unavailable)";
                const clipped = card.rows == 0 and card.label_width > edge - 6 and edge >= suffix.len + 10;
                const stop = if (clipped) edge - 3 - @as(u16, suffix.len) else edge - 3;
                var end = pal.write(t.strip(w, 0, stop), y, 3, card.label, style);
                if (clipped) end = pal.write(w, y, end, suffix, style);
                pal.fill(w, y, 2, 3, " ", .{ .fg = pal.text });
                pal.fill(w, y, end, end + 1, " ", .{ .fg = pal.text });
            }
            return;
        }
        pal.fill(w, y, 1, edge -| 1, " ", .{ .fg = pal.text, .bg = pal.tool_bg });
        _ = pal.write(w, y, 0, marks.gutter, border);
        _ = pal.write(w, y, edge -| 1, marks.gutter, border);
        if (edge < card.cols + 4) return;
        const left = (edge - card.cols) / 2;
        if (sharp) |s| if (try s.previews.image(s.gpa, card)) |id| {
            return kitty.placeholders(s.frame, w, y, left, line - 1, card.cols, id, .{ .rgb = backdrop(pal) });
        };
        card.blocks(pal, w, y, left, line - 1);
    }

    pub fn blocks(card: *const Card, pal: *const t.Palette, w: v.Window, y: u16, left: u16, row: usize) void {
        const surface = backdrop(pal);
        for (0..card.cols) |x| {
            const i = row * 2 * card.cols + x;
            w.writeCell(left + @as(u16, @intCast(x)), y, .{ .char = .{ .grapheme = "▀", .width = 1 }, .style = .{ .fg = .{ .rgb = blend(card.raster[i], surface) }, .bg = .{ .rgb = blend(card.raster[i + card.cols], surface) } } });
        }
    }
};

test "local PNG, transparent pixels, cached half-block lifetime across palette changes" {
    const test_ = std.testing;
    const a = test_.allocator;
    var tmp = test_.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(test_.io, ".", a);
    defer a.free(cwd);
    const path = try Io.Dir.path.join(a, &.{ cwd, "pair.png" });
    defer a.free(path);
    var png = try Image.create(a, 2, 2, .rgba32);
    defer png.deinit(a);
    @memset(png.pixels.rgba32[0..2], .{ .r = 241, .g = 37, .b = 59, .a = 255 });
    @memset(png.pixels.rgba32[2..], .{ .r = 120, .g = 230, .b = 70, .a = 0 });
    var buf: [8192]u8 = undefined;
    try png.writeToFilePath(a, test_.io, path, &buf, .{ .png = .{} });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var tty = Io.Writer.Allocating.init(a);
    defer tty.deinit();
    var vx = try v.init(test_.io, a, &env, .{});
    defer vx.deinit(a, &tty.writer);
    try vx.resize(a, &tty.writer, .{ .rows = 8, .cols = 60, .x_pixel = 0, .y_pixel = 0 });
    var cache: Cache = .{ .io = test_.io, .cwd = cwd };
    defer cache.deinit(a);
    const card = try cache.get(a, "", "pair.png");
    try test_.expectEqual(@as(usize, 2), card.width);
    try tmp.dir.deleteFile(test_.io, "pair.png");
    try test_.expect(card == try cache.get(a, "", "pair.png"));
    try card.layout(a, 60);
    const raster = card.raster.ptr;
    try card.layout(a, 60);
    try test_.expectEqual(raster, card.raster.ptr);
    try test_.expectEqual(@as(u16, 1), card.rows);
    const pal = t.palette(.main);
    try card.paint(pal, vx.window(), 1, 1, null);
    const x = (t.width(card.label) + 7 - card.cols) / 2;
    const cell = vx.window().readCell(x, 1).?;
    try test_.expectEqualStrings("▀", cell.char.grapheme);
    try test_.expectEqual(RGB{ 241, 37, 59 }, cell.style.fg.rgb);
    try test_.expectEqual(pal.tool_bg, cell.style.bg);
    var transparent = try t.parseJson(a,
        \\{"base":"mist","colors":{"tool_bg":""}}
    );
    try card.paint(&transparent, vx.window(), 1, 1, null);
    try test_.expectEqual(transparent.overlay_bg, vx.window().readCell(x, 1).?.style.bg);
    transparent.overlay_bg = .default;
    try card.paint(&transparent, vx.window(), 1, 1, null);
    try test_.expectEqual(RGB{ 0x1f, 0x1d, 0x2e }, vx.window().readCell(x, 1).?.style.bg.rgb);
    const sent = tty.written().len;
    for ([_]t.Builtin{ .dawn, .mist }, [_]RGB{ .{ 0xff, 0xfa, 0xf3 }, .{ 0xe5, 0xef, 0xf6 } }) |name, surface| {
        const light = t.palette(name);
        for (0..2) |_| {
            try card.paint(light, vx.window(), 1, 1, null);
            const half = vx.window().readCell(x, 1).?;
            try test_.expectEqualStrings("▀", half.char.grapheme);
            try test_.expectEqual(RGB{ 241, 37, 59 }, half.style.fg.rgb);
            try test_.expectEqual(surface, half.style.bg.rgb);
            try test_.expect(half.image == null);
            try test_.expectEqual(raster, card.raster.ptr);
        }
    }
    cache.deinit(a);
    try test_.expect(cache.head == null);
    try test_.expectEqual(sent, tty.written().len);
}

test "bounded aspect, local URI only, missing, oversized and undecodable image cards" {
    const test_ = std.testing;
    const a = test_.allocator;
    try test_.expectEqual(Size{ .w = 60, .h = 30 }, fit(4000, 2000, 60, 32));
    try test_.expectEqual(Size{ .w = 16, .h = 32 }, fit(2000, 4000, 60, 32));
    for ([_][]const u8{ "https://example.org/a.png", "HTTP://a", "ftp://b", "//other", "file://host/tmp/file", "data:foo" }) |s| try test_.expect(localPath(s) == null);
    try test_.expectEqualStrings("/tmp/x", localPath("file:///tmp/x").?);
    var tmp = test_.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(test_.io, ".", a);
    defer a.free(cwd);
    const huge = try tmp.dir.createFile(test_.io, "huge", .{});
    defer huge.close(test_.io);
    try huge.setLength(test_.io, max_bytes + 1);
    try tmp.dir.writeFile(test_.io, .{ .sub_path = "wide", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x10\x01\x00\x00\x00\x01XXX" });
    try tmp.dir.writeFile(test_.io, .{ .sub_path = "broken", .data = "not an image" });
    try tmp.dir.writeFile(test_.io, .{ .sub_path = "truncated", .data = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02" });
    var cache: Cache = .{ .io = test_.io, .cwd = cwd };
    defer cache.deinit(a);
    for ([_][]const u8{ "huge", "wide", "missing", "broken", "truncated", "https://example.org/x" }) |path| {
        const card = try cache.get(a, "alt", path);
        try card.layout(a, 80);
        try test_.expectEqual(@as(u16, 0), card.rows);
        try test_.expect(mem.endsWith(u8, card.label, "(unavailable)"));
    }
}

test "exact-length JPEG, GIF, BMP, QOI and PNG previews through a local symlink" {
    const T = std.testing;
    const a = T.allocator;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    defer a.free(cwd);
    try tmp.dir.symLink(T.io, "source", "alias", .{});
    var img = try Image.create(a, 8, 8, .rgb24);
    defer img.deinit(a);
    @memset(img.pixels.rgb24, .{ .r = 220, .g = 20, .b = 40 });
    var buf: [8192]u8 = undefined;
    for ([_]Image.EncoderOptions{ .{ .jpeg = .{} }, .{ .gif = .{ .auto_convert = true } }, .{ .qoi = .{} }, .{ .png = .{} }, .{ .bmp = .{} } }) |format| {
        try img.convert(a, if (format == .bmp) .bgr24 else .rgb24);
        const encoded = try img.writeToMemory(a, &buf, format);
        try tmp.dir.writeFile(T.io, .{ .sub_path = "source", .data = encoded });
        var card: Card = .{ .next = null, .path = "alias" };
        try card.load(a, T.io, cwd);
        defer a.free(card.full);
        defer a.free(card.pixels);
        try T.expect(card.width == 8 and card.height == 8 and card.pixels.len == 64);
        try T.expect(card.pixels[0].r > 190 and card.pixels[0].a == 255);
    }
}

test "preview rejects FIFO and bad data, accepts exact byte and dimension limits" {
    const T = std.testing;
    const a = T.allocator;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(T.io, ".", a);
    defer a.free(cwd);
    var fifo = try std.process.spawn(T.io, .{ .argv = &.{ "mkfifo", "pipe" }, .cwd = .{ .dir = tmp.dir } });
    try T.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(T.io));
    var card: Card = .{ .next = null, .path = "pipe" };
    try T.expectError(error.InvalidSize, card.load(a, T.io, cwd));
    card.path = "picture";
    // A chart keeps 751 × 512 pixels.
    try T.expectEqual(Size{ .w = 751, .h = 512 }, fit(2200, 1500, kept.w, kept.h));
    const file = try tmp.dir.createFile(T.io, card.path, .{});
    defer file.close(T.io);
    try T.expectError(error.InvalidSize, card.load(a, T.io, cwd));
    var img = try Image.create(a, max_dim, 1, .rgb24);
    defer img.deinit(a);
    @memset(img.pixels.rgb24, .{ .r = 1, .g = 2, .b = 3 });
    var buf: [8192]u8 = undefined;
    const png = try img.writeToMemory(a, &buf, .{ .png = .{} });
    try file.writePositionalAll(T.io, png, 0);
    try file.writePositionalAll(T.io, "\x00\x00\x10\x01", 16);
    try T.expectError(error.InvalidSize, card.load(a, T.io, cwd));
    try file.writePositionalAll(T.io, png[16..20], 16);
    try file.setLength(T.io, max_bytes + 1);
    try T.expectError(error.InvalidSize, card.load(a, T.io, cwd));
    try file.setLength(T.io, max_bytes);
    try card.load(a, T.io, cwd);
    defer a.free(card.full);
    defer a.free(card.pixels);
    try T.expect(card.width == max_dim and card.source.w == kept.w);
    // An ancillary chunk ending exactly at EOF is not a replacement for IEND.
    try file.setLength(T.io, png.len);
    try file.writePositionalAll(T.io, "tEXt", png.len - 8);
    var cache: Cache = .{ .io = T.io, .cwd = cwd };
    defer cache.deinit(a);
    const broken = try cache.get(a, "", card.path);
    try T.expect(broken.pixels.len == 0 and mem.endsWith(u8, broken.label, "(unavailable)"));
}
