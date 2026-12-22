//! Text shown on a terminal, for config and the CLI.

const std = @import("std");
const Writer = std.Io.Writer;
const Text = []const u8;

pub fn safe(text: Text) Safe {
    return .{ .text = text };
}

/// Escape what could forge or hide terminal output; keep printable UTF-8.
pub const Safe = struct {
    text: Text,
    multiline: bool = false,

    pub fn format(self: Safe, w: *Writer) Writer.Error!void {
        var i: usize = 0;
        while (i < self.text.len) {
            const n = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            if (n > 1 and i + n <= self.text.len) {
                const c = std.unicode.utf8Decode(self.text[i..][0..n]) catch 0;
                if (c >= 0xa0) {
                    if (invisible(c)) try w.print("\\u{{{x}}}", .{c}) else try w.writeAll(self.text[i..][0..n]);
                    i += n;
                    continue;
                }
            }
            const b = self.text[i];
            if (b == '\\' and !self.multiline) {
                try w.writeAll("\\\\");
            } else if ((b >= 0x20 and b < 0x7f) or (self.multiline and b == '\n')) {
                try w.writeByte(b);
            } else try w.print("\\x{x:0>2}", .{b});
            i += 1;
        }
    }
};

/// Format characters (Unicode category Cf) and line or paragraph separators that
/// can reorder, hide or break a line.
fn invisible(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0xad, 0xad },       .{ 0x600, 0x605 },     .{ 0x61c, 0x61c },     .{ 0x6dd, 0x6dd },
        .{ 0x70f, 0x70f },     .{ 0x890, 0x891 },     .{ 0x8e2, 0x8e2 },     .{ 0x180e, 0x180e },
        .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x2064 },   .{ 0x2066, 0x206f },
        .{ 0xfeff, 0xfeff },   .{ 0xfff9, 0xfffb },   .{ 0x110bd, 0x110bd }, .{ 0x110cd, 0x110cd },
        .{ 0x13430, 0x1343f }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1d173, 0x1d17a }, .{ 0xe0001, 0xe0001 },
        .{ 0xe0020, 0xe007f },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}
