//! Sharp pictures in fullscreen chat: one query per screen, one Kitty image per card.

const std = @import("std");
const v = @import("vaxis");
const media = @import("media.zig");
const kitty = @import("picture.zig");
const Previews = @This();
const A = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Decoded pixels the terminal may hold for the chat: 18 cards of the largest size.
const budget = 32 * 1024 * 1024;

const Item = struct {
    /// Null once the card was freed, resized or evicted: only its deletion is left.
    card: ?*const media.Card,
    cols: u16,
    rows: u16,
    bytes: usize,
    /// 0 until the transfer starts.
    id: u24 = 0,
    /// The compressed pixels, until the terminal has all of them.
    data: []const u8 = "",
    offset: usize = 0,
    /// The last frame that painted a row of the picture.
    seen: u64 = 0,
};

items: std.ArrayList(Item) = .empty,
frame: u64 = 0,
size: ?v.Winsize = null,
phase: enum { unknown, waiting, no, yes } = .unknown,
query: u24 = 0,
deadline: i64 = 0,

pub fn deinit(s: *Previews, a: A) void {
    for (s.items.items) |u| a.free(u.data);
    s.items.deinit(a);
}

/// Another terminal may be attached now, without any of the images.
pub fn reset(s: *Previews) void {
    for (s.items.items) |*u| u.card = null;
    s.phase = .unknown;
}

pub fn resize(s: *Previews, size: v.Winsize) void {
    if (s.size) |old| if (!std.meta.eql(old, size)) s.reset();
    s.size = size;
}

/// Before a document frees its cards.
pub fn retire(s: *Previews, cache: *const media.Cache) void {
    var it = cache.head;
    while (it) |card| : (it = card.next) for (s.items.items) |*u| if (u.card == card) {
        u.card = null;
    };
}

/// Before the terminal is handed back.
pub fn clear(s: *Previews, a: A, w: *Writer, tmux: bool) void {
    while (s.items.items.len != 0) s.drop(a, w, tmux, 0);
    s.phase = .unknown;
}

/// Before each frame. A card that never started counts only while it is painted.
pub fn begin(s: *Previews) void {
    s.frame += 1;
    var i = s.items.items.len;
    while (i > 0) {
        i -= 1;
        if (s.items.items[i].id == 0) _ = s.items.orderedRemove(i);
    }
}

/// Paint over the half blocks of one card row if the terminal has the picture.
pub fn paint(s: *Previews, a: A, frame: A, pal: *const @import("theme.zig").Palette, w: v.Window, y: u16, card: *const media.Card, line: u16) !void {
    if (line == 0 or line > card.rows) return;
    const u = try s.item(a, card);
    u.seen = s.frame;
    if (u.id == 0 or u.data.len != 0) return;
    try kitty.placeholders(frame, w, y, card.inset(w), line - 1, card.cols, u.id, .{ .rgb = media.backdrop(pal) });
}

fn item(s: *Previews, a: A, card: *const media.Card) !*Item {
    for (s.items.items) |*u| if (u.card == card) {
        if (u.cols == card.cols and u.rows == card.rows) return u;
        u.card = null;
    };
    try s.items.append(a, .{ .card = card, .cols = card.cols, .rows = card.rows, .bytes = std.mem.sliceAsBytes(card.pixels).len });
    return &s.items.items[s.items.items.len - 1];
}

pub fn reply(s: *Previews, bytes: []const u8, now: i64) void {
    if (s.phase != .waiting or now >= s.deadline) return;
    s.phase = if (kitty.answer(bytes, s.query) orelse return) .yes else .no;
}

/// One command per loop turn. Under an overlay only deletions go out.
pub fn step(s: *Previews, a: A, w: *Writer, tmux: bool, nonce: *u24, now: i64, covered: bool) !enum { idle, sent, placed } {
    // No other graphics command may come between two chunks, so finish or delete that image first.
    for (s.items.items, 0..) |*u, i| if (u.data.len != 0) {
        if (!covered and u.card != null and u.seen == s.frame) return if (try send(a, w, tmux, u)) .placed else .sent;
        s.drop(a, w, tmux, i);
        return .sent;
    };
    // Cells of the last frame may still show the image: the next frame replaces them.
    for (s.items.items, 0..) |u, i| if (u.card == null and u.seen != s.frame) {
        s.drop(a, w, tmux, i);
        return .sent;
    };
    if (covered) return .idle;
    var held: usize = 0;
    var shown: usize = 0;
    for (s.items.items) |u| if (u.id != 0) {
        held += u.bytes;
        if (u.seen == s.frame) shown += u.bytes;
    };
    const next = for (s.items.items) |*u| {
        if (u.id == 0 and u.card != null and shown + u.bytes <= budget) break u;
    } else return .idle;
    if (s.phase == .unknown) {
        s.query = kitty.nextId(nonce);
        try kitty.query(w, tmux, s.query);
        s.phase = .waiting;
        s.deadline = now + 500;
    }
    if (s.phase != .yes) return .idle;
    if (held + next.bytes > budget) {
        var oldest: usize = 0;
        for (s.items.items, 0..) |u, i| if (u.id != 0 and (s.items.items[oldest].id == 0 or u.seen < s.items.items[oldest].seen)) {
            oldest = i;
        };
        s.drop(a, w, tmux, oldest);
        return .sent;
    }
    next.data = try compress(a, std.mem.sliceAsBytes(next.card.?.pixels));
    next.id = kitty.nextId(nonce);
    return if (try send(a, w, tmux, next)) .placed else .sent;
}

fn send(a: A, w: *Writer, tmux: bool, u: *Item) !bool {
    const source = u.card.?.source;
    if (!try kitty.chunk(w, tmux, u.id, &u.offset, u.data, .{ .name = "32,o=z", .width = source.w, .height = source.h }, u.cols, u.rows)) return false;
    a.free(u.data);
    u.data = "";
    return true;
}

fn drop(s: *Previews, a: A, w: *Writer, tmux: bool, i: usize) void {
    const u = s.items.orderedRemove(i);
    a.free(u.data);
    if (u.id != 0) kitty.delete(w, tmux, u.id);
}

/// A chart shrinks to about 3 %, which a slow SSH link needs.
fn compress(a: A, pixels: []const u8) ![]const u8 {
    const flate = std.compress.flate;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var out = try Writer.Allocating.initCapacity(a, 4096);
    defer out.deinit();
    var c = try flate.Compress.init(&out.writer, window, .zlib, .default);
    try c.writer.writeAll(pixels);
    try c.finish();
    return out.toOwnedSlice();
}

const t = std.testing;
const mark = "\u{10eeee}";

/// A chat of `cards` on a grid of 40 rows and 80 columns, without the loop.
const Lab = struct {
    s: Previews = .{},
    arena: std.heap.ArenaAllocator,
    screen: v.Screen,
    nonce: u24 = 0x20000,
    buf: [4352]u8 = undefined,
    sent: []const u8 = "",

    fn init() !Lab {
        return .{ .arena = .init(t.allocator), .screen = try .init(t.allocator, .{ .rows = 40, .cols = 80, .x_pixel = 0, .y_pixel = 0 }) };
    }

    fn deinit(l: *Lab) void {
        l.s.deinit(t.allocator);
        l.screen.deinit(t.allocator);
        l.arena.deinit();
    }

    fn window(l: *Lab) v.Window {
        return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 40, .screen = &l.screen };
    }

    /// One frame with every row of these cards, one below the other.
    fn draw(l: *Lab, cards: []const *const media.Card) !void {
        l.window().clear();
        l.s.begin();
        var y: u16 = 0;
        for (cards) |card| for (0..card.rows + 2) |line| {
            try l.row(l.window(), y, card, @intCast(line));
            y += 1;
        };
    }

    fn row(l: *Lab, w: v.Window, y: u16, card: *const media.Card, line: u16) !void {
        try l.s.paint(t.allocator, l.arena.allocator(), @import("theme.zig").palette(.main), w, y, card, line);
    }

    fn step(l: *Lab, covered: bool) !@typeInfo(@typeInfo(@TypeOf(Previews.step)).@"fn".return_type.?).error_union.payload {
        var w: Writer = .fixed(&l.buf);
        defer l.sent = w.buffered();
        return l.s.step(t.allocator, &w, false, &l.nonce, 0, covered);
    }

    fn expect(l: *Lab, covered: bool, comptime fmt: []const u8, args: anytype) !void {
        _ = try l.step(covered);
        try t.expectEqualStrings(try l.arena.allocator().print(fmt, args), l.sent);
    }

    fn accept(l: *Lab) !void {
        try t.expectEqual(.idle, try l.step(false));
        l.s.reply(try l.arena.allocator().print("Gi={d};OK", .{l.s.query}), 0);
    }

    /// Finish one upload and return its ID.
    fn upload(l: *Lab) !u24 {
        while (true) switch (try l.step(false)) {
            .idle => return error.NothingSent,
            .sent => {},
            .placed => return l.nonce,
        };
    }

    fn marks(l: *Lab) usize {
        var n: usize = 0;
        for (0..40) |y| for (0..80) |x| {
            n += @intFromBool(std.mem.startsWith(u8, l.window().readCell(@intCast(x), @intCast(y)).?.char.grapheme, mark));
        };
        return n;
    }
};

fn testCard(pixels: anytype, cols: u16, rows: u16) media.Card {
    return .{ .next = null, .path = "", .pixels = pixels, .source = .{ .w = pixels.len, .h = 1 }, .cols = cols, .rows = rows };
}

const removal = "\x1b_Ga=d,d=I,i={d},q=2\x1b\\";

test "one query serves every card; no answer, a refusal and a late one keep half blocks" {
    var l = try Lab.init();
    defer l.deinit();
    var pixels: [4]v.zigimg.color.Rgba32 = @splat(.{ .r = 1, .g = 2, .b = 3, .a = 4 });
    const a = testCard(&pixels, 4, 2);
    const b = testCard(&pixels, 6, 3);
    try l.draw(&.{});
    try l.expect(false, "", .{});
    try l.draw(&.{ &a, &b });
    try l.expect(false, "\x1b_Ga=q,i={d},s=1,v=1,t=d,f=24;AAAA\x1b\\", .{0x20001});
    const Bad = struct { text: []const u8, at: i64, phase: @FieldType(Previews, "phase") };
    for ([_]Bad{ .{ .text = "Gi=131074;OK", .at = 0, .phase = .waiting }, .{ .text = "Gi=131073;OK", .at = 500, .phase = .waiting }, .{ .text = "Gi=131073;EINVAL:no", .at = 499, .phase = .no } }) |bad| {
        l.s.phase = .waiting;
        l.s.reply(bad.text, bad.at);
        try t.expectEqual(bad.phase, l.s.phase);
        try l.draw(&.{ &a, &b });
        try l.expect(false, "", .{});
        try t.expectEqual(0, l.marks());
    }
    // The answer is kept until the terminal may have changed.
    const size: v.Winsize = .{ .rows = 40, .cols = 80, .x_pixel = 800, .y_pixel = 800 };
    l.s.resize(size);
    l.s.resize(size);
    try t.expectEqual(.no, l.s.phase);
    var zoomed = size;
    zoomed.x_pixel = 1600;
    l.s.resize(zoomed);
    try l.draw(&.{ &a, &b });
    try l.expect(false, "\x1b_Ga=q,i={d},s=1,v=1,t=d,f=24;AAAA\x1b\\", .{0x20002});
    l.s.reply("Gi=131074;OK", 499);
    const first = try l.upload();
    const second = try l.upload();
    try t.expect(first == 0x20003 and second == 0x20004);
    try l.expect(false, "", .{});
    try l.draw(&.{ &a, &b });
    try t.expectEqual(4 * 2 + 6 * 3, l.marks());
}

test "a transfer sends one chunk per step, then the rows in view carry their own marks" {
    var l = try Lab.init();
    defer l.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    var pixels: [3000]v.zigimg.color.Rgba32 = undefined;
    prng.random().bytes(std.mem.sliceAsBytes(&pixels));
    const card = testCard(&pixels, 60, 16);
    try l.draw(&.{&card});
    try l.accept();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(t.allocator);
    var chunks: usize = 0;
    while (true) {
        const result = try l.step(false);
        try t.expectEqual(1, std.mem.count(u8, l.sent, "m="));
        const head = if (chunks == 0) "\x1b_Ga=t,i=131074,f=32,o=z,s=3000,v=1,q=2,m=1;" else if (result == .sent) "\x1b_Gq=2,m=1;" else "\x1b_Gq=2,m=0;";
        const text = std.mem.sliceTo(std.mem.cutPrefix(u8, l.sent, head).?, 27);
        const decoder = std.base64.standard.Decoder;
        try decoder.decode(try data.addManyAsSlice(t.allocator, try decoder.calcSizeForSlice(text)), text);
        chunks += 1;
        const placement = "\x1b_Ga=p,U=1,i=131074,c=60,r=16,q=2\x1b\\";
        try t.expectEqual(result == .placed, std.mem.endsWith(u8, l.sent, placement));
        if (result == .placed) break;
        try l.draw(&.{&card});
        try t.expectEqual(0, l.marks());
    }
    try t.expectEqual(4, chunks);
    var in: std.Io.Reader = .fixed(data.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var z: std.compress.flate.Decompress = .init(&in, .zlib, &window);
    const raw = try z.reader.allocRemaining(t.allocator, .unlimited);
    defer t.allocator.free(raw);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&pixels), raw);

    // Its top rows are scrolled away.
    l.window().clear();
    l.s.begin();
    const pane = l.window().child(.{ .x_off = 10, .width = 70, .height = 3 });
    for (0..3) |y| try l.row(pane, @intCast(y), &card, @intCast(5 + y));
    try t.expectEqual(3 * 60, l.marks());
    const cell = l.window().readCell(13, 2).?;
    // Line 7 of the card is row 6 of the picture.
    try t.expectEqualStrings(mark ++ "\u{33e}\u{30d}", cell.char.grapheme);
    try t.expectEqual([3]u8{ 2, 0, 2 }, cell.style.fg.rgb);
    try t.expectEqual(media.backdrop(@import("theme.zig").palette(.main)), cell.style.bg.rgb);
}

test "off-screen cards stay within the budget, oldest out first; visible ones over it stay half blocks" {
    var l = try Lab.init();
    defer l.deinit();
    const pixels = try t.allocator.alloc(v.zigimg.color.Rgba32, budget / 4 / 4);
    defer t.allocator.free(pixels);
    @memset(pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    var cards: [6]media.Card = undefined;
    for (&cards) |*card| card.* = testCard(pixels, 4, 1);
    try l.draw(&.{ &cards[0], &cards[1], &cards[2], &cards[3], &cards[4] });
    try l.accept();
    var ids: [4]u24 = undefined;
    for (&ids) |*id| id.* = try l.upload();
    // Exactly full: the fifth has no room while all are visible.
    try l.expect(false, "", .{});
    try l.draw(&.{ &cards[0], &cards[1], &cards[2], &cards[3], &cards[4] });
    try t.expectEqual(4 * 4, l.marks());
    // Leaving the screen alone deletes nothing.
    try l.draw(&.{ &cards[0], &cards[2], &cards[3] });
    try l.expect(false, "", .{});
    try l.draw(&.{ &cards[0], &cards[3] });
    try l.expect(false, "", .{});
    try l.draw(&.{ &cards[4], &cards[0] });
    try l.expect(false, removal, .{ids[1]});
    _ = try l.upload();
    try l.draw(&.{ &cards[5], &cards[0] });
    try l.expect(false, removal, .{ids[2]});
    _ = try l.upload();
    try l.draw(&.{ &cards[0], &cards[3], &cards[4], &cards[5] });
    try l.expect(false, "", .{});
    try t.expectEqual(4 * 4, l.marks());
}

test "a changed size and a freed card delete their own image, after the frame without it" {
    var l = try Lab.init();
    defer l.deinit();
    var pixels: [4]v.zigimg.color.Rgba32 = @splat(.{ .r = 1, .g = 2, .b = 3, .a = 4 });
    var a = testCard(&pixels, 4, 2);
    var b = testCard(&pixels, 6, 3);
    try l.draw(&.{ &a, &b });
    try l.accept();
    const first = try l.upload();
    const second = try l.upload();
    a.cols = 5;
    try l.draw(&.{ &a, &b });
    try t.expectEqual(6 * 3, l.marks());
    try l.expect(false, removal, .{first});
    const third = try l.upload();
    try t.expect(std.mem.find(u8, l.sent, ",c=5,r=2,") != null);
    try l.draw(&.{ &a, &b });
    try t.expectEqual(5 * 2 + 6 * 3, l.marks());

    l.s.retire(&.{ .head = &b });
    // The screen still shows it.
    try l.expect(false, "", .{});
    try l.draw(&.{&a});
    try l.expect(false, removal, .{second});
    try l.expect(false, "", .{});

    l.s.reset();
    try l.expect(false, "", .{});
    try l.draw(&.{&a});
    try t.expectEqual(0, l.marks());
    try l.expect(false, removal, .{third});
    try l.accept();
    const fourth = try l.upload();
    // The query and a card that never started have no image to delete.
    try l.draw(&.{ &a, &b });
    var w: Writer = .fixed(&l.buf);
    l.s.clear(t.allocator, &w, false);
    try t.expectEqualStrings(try l.arena.allocator().print(removal, .{fourth}), w.buffered());
    try l.draw(&.{&a});
    try t.expectEqual(0, l.marks());
    try l.accept();
}

test "a transfer that is covered or scrolled away is deleted before any other command" {
    var l = try Lab.init();
    defer l.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    var pixels: [3000]v.zigimg.color.Rgba32 = undefined;
    prng.random().bytes(std.mem.sliceAsBytes(&pixels));
    const a = testCard(&pixels, 4, 2);
    const b = testCard(&pixels, 4, 2);
    try l.draw(&.{&a});
    try l.expect(true, "", .{});
    try l.accept();
    try t.expectEqual(.sent, try l.step(false));
    try l.draw(&.{&b});
    try l.expect(false, removal, .{l.nonce});
    try t.expectEqual(.sent, try l.step(false));
    try l.expect(true, removal, .{l.nonce});
    try l.expect(true, "", .{});
    // Only a border row is left on screen.
    l.s.begin();
    try l.row(l.window(), 0, &b, 3);
    try l.expect(false, "", .{});
}
