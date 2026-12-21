//! A single replace-only secret field. Never lend the painter the input bytes.
const std = @import("std");
const v = @import("vaxis");
const Hidden = @This();
const A = std.mem.Allocator;

line: @import("../line_input.zig").LineInput(8192) = .{},

pub fn wipe(h: *Hidden) void {
    std.crypto.secureZero(u8, &h.line.buf);
    h.line.len = 0;
    h.line.cursor = 0;
}

pub fn mask(h: *const Hidden, a: A, width: u16) !struct { text: []const u8, caret: u16 } {
    var count: usize = 0;
    var left: usize = 0;
    var it = v.unicode.graphemeIterator(h.line.text());
    while (it.next()) |g| {
        count += 1;
        left += @intFromBool(g.start < h.line.cursor);
    }
    const caret = @min(left, width -| 1);
    const stars = try a.alloc(u8, @min(width, count - left + caret));
    @memset(stars, '*');
    return .{ .text = stars, .caret = @intCast(caret) };
}

/// Back entire arena chunks, including abandoned allocations and error paths.
/// The backing allocator must outlive the arena. Refuse unwiped relocations.
pub fn wiping(backing: *const A) A {
    return .{ .ptr = @constCast(backing), .vtable = &.{ .alloc = alloc, .resize = A.noResize, .remap = A.noRemap, .free = free } };
}
fn alloc(ptr: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const a: *const A = @ptrCast(@alignCast(ptr));
    return a.rawAlloc(n, alignment, ra);
}
fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
    const a: *const A = @ptrCast(@alignCast(ptr));
    std.crypto.secureZero(u8, bytes);
    a.rawFree(bytes, alignment, ra);
}

test "mask counts graphemes, pans at the caret and rejects overflow" {
    const t = std.testing;
    var h: Hidden = .{};
    defer h.wipe();
    try t.expect(h.line.insert("字e\u{301}ab"));
    h.line.step(false);
    const shown = try h.mask(t.allocator, 3);
    defer t.allocator.free(shown.text);
    try t.expectEqualStrings("***", shown.text);
    try t.expectEqual(2, shown.caret);
    try t.expect(!h.line.insert(&@as([8192]u8, @splat('x'))));
}
