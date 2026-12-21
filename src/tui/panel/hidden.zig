//! A single replace-only secret field. Never lend the painter the input bytes.
const std = @import("std");
const Hidden = @This();
const A = std.mem.Allocator;

line: @import("../line_input.zig").LineInput(8192) = .{},

pub fn wipe(h: *Hidden) void {
    std.crypto.secureZero(u8, &h.line.buf);
    h.line.len = 0;
    h.line.cursor = 0;
}

/// Show that the field has input, but never its size or edit position.
pub fn mask(h: *const Hidden, width: u16) struct { text: []const u8, caret: u16 } {
    const n = if (h.line.len == 0) 0 else @min(width, 5);
    return .{ .text = "*****"[0..n], .caret = @min(n, width -| 1) };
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

test "narrow masks clip to the field and reject overflow" {
    const t = std.testing;
    var h: Hidden = .{};
    defer h.wipe();
    try t.expect(h.line.insert("字e\u{301}ab"));
    h.line.step(false);
    const shown = h.mask(3);
    try t.expectEqualStrings("***", shown.text);
    try t.expectEqual(2, shown.caret);
    try t.expect(!h.line.insert(&@as([8192]u8, @splat('x'))));
}

test "mask and caret reveal neither length nor cursor position" {
    const t = std.testing;
    var h: Hidden = .{};
    defer h.wipe();
    for ([_][]const u8{ "x", "字", "e\u{301}ab", "some long value" }) |bytes| {
        try t.expect(h.line.insert(bytes));
        h.line.step(false);
        const shown = h.mask(60);
        try t.expectEqualStrings("*****", shown.text);
        try t.expectEqual(5, shown.caret);
    }
}

test "wipe clears even bytes past the logical end" {
    var h: Hidden = .{};
    @memset(&h.line.buf, 'X');
    h.line.set("short");
    h.wipe();
    try std.testing.expect(std.mem.allEqual(u8, &h.line.buf, 0));
    try std.testing.expect(h.line.len == 0 and h.line.cursor == 0);
}
