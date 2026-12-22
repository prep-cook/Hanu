//! TTY-owned transcript position. The View owns the documents and one layout.
const cells = @import("cells.zig");
const Selection = @import("selection.zig");
const Viewport = @This();

pub const Surface = enum { chat, transcript, progress };
pub const Layout = struct { surface: Surface, width: u16, fold: cells.Fold, thinking: bool };

pub const Anchor = struct {
    serial: usize = 0,
    block: usize,
    file: ?usize = null,
    byte: ?usize = null,
    subrow: usize = 0,
    on_command: bool = false,
    after_text: bool = false,
};

surface: Surface,
anchor: ?Anchor = null,
selection: Selection = .{},
fold: cells.Fold = .committed,
thinking: bool = true,
laid_blocks: usize = 0,
/// Serial of the call heading the group opened or closed last.
focus: usize = 0,
/// Serial of the cell pressed last. A double click stays on one.
clicked: usize = 0,
/// Set while the viewer was opened to find.
find: ?@import("panel/find.zig").Cells = null,

pub fn key(p: *const Viewport, width: u16) Layout {
    return .{ .surface = p.surface, .width = width, .fold = p.fold, .thinking = p.thinking };
}

pub fn reset(p: *Viewport) void {
    p.* = .{ .surface = p.surface, .thinking = p.thinking };
}

pub fn end(p: *Viewport) void {
    p.selection.port.top = p.selection.port.total -| p.selection.port.height;
    p.anchor = null;
}

pub fn home(p: *Viewport) void {
    const port = p.selection.port;
    if (port.height != 0 and port.total <= port.height) return p.end();
    p.selection.port.top = 0;
    p.anchor = .{ .block = 0 };
}

pub fn invalidate(p: *Viewport, blocks: []const cells.Block, first: usize) void {
    p.laid_blocks = @min(p.laid_blocks, first);
    const at = if (p.anchor) |*a| a else return;
    if (at.block < first or at.serial == 0) return;
    if (at.block < blocks.len and blocks[at.block].serial == at.serial and !blocks[at.block].dropped) return;
    for (blocks[first..], first..) |*b, i| {
        if (b.serial == at.serial and !b.dropped) {
            at.block = i;
            return;
        }
    }
    // A retry may replace a thought with an answer or vice versa.
    // Keep the slot and byte offset when the original cell is gone.
    if (at.block < blocks.len and !blocks[at.block].dropped) {
        at.serial = blocks[at.block].serial;
    } else p.end();
}
