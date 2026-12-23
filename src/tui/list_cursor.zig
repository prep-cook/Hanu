//! Rows, not item identities: panels decide what is selectable and how many
//! rows it occupies. A wheel scroll detaches the viewport until the next pick.
const std = @import("std");
const Key = @import("vaxis").Key;
const ListCursor = @This();

top: usize = 0,
page: usize = 1,
reveal: bool = true,

pub fn delta(cp: u21, page: usize) ?i64 {
    return switch (cp) {
        Key.up => -1,
        Key.down => 1,
        Key.page_up => -@as(i64, @intCast(page)),
        Key.page_down => @intCast(page),
        else => null,
    };
}

pub fn cycle(index: usize, count: usize, back: bool) usize {
    return (index + (if (back) count - 1 else 1)) % count;
}

pub fn move(pos: usize, by: i64) usize {
    const n: usize = @intCast(@abs(by));
    return if (by < 0) pos -| n else pos +| n;
}

pub fn scroll(c: *ListCursor, by: i64) void {
    c.reveal = false;
    c.top = move(c.top, by);
}

/// Reveal [first, end), preferring its start if it cannot fit.
pub fn fit(c: *ListCursor, total: usize, first: usize, end: usize) void {
    if (c.reveal) c.top = @min(first, @max(c.top, end -| c.page));
    c.top = @min(c.top, total -| c.page);
}

pub fn at(c: ListCursor, row: usize, y: u16) ?u16 {
    if (row < c.top or row - c.top >= c.page) return null;
    return y + @as(u16, @intCast(row - c.top));
}
