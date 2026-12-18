//! Sanitized text boundaries shared by raw rows, Markdown and selection.
const std = @import("std");
const proto = @import("term_proto");

pub const Row = struct { start: usize, end: usize, first: u32 = 0, count: u32 = 0 };

/// Match at the start of sanitized UTF-8. Leave sentence punctuation and
/// unmatched closing delimiters to the surrounding prose.
pub fn bareUrl(s: []const u8) ?[]const u8 {
    if (!proto.isUrl(s)) return null;
    var balance = [_]isize{ 0, 0, 0 };
    var end: usize = 0;
    while (end < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[end]) catch break;
        if (n > s.len - end) break;
        const cp = std.unicode.utf8Decode(s[end..][0..n]) catch break;
        if (proto.urlSpace(cp) or cp == '<' or cp == '>' or cp == '"') break;
        if (end + n > proto.max_link) return null;
        if (cp < 128) {
            const b: u8 = @intCast(cp);
            if (std.mem.findScalar(u8, "([{", b)) |i| balance[i] += 1;
            if (std.mem.findScalar(u8, ")]}", b)) |i| balance[i] -= 1;
        }
        end += n;
    }
    while (end != 0) : (end -= 1) {
        const b = s[end - 1];
        if (b >= 128) {
            // Only strip whole three-byte punctuation, never a byte suffix.
            if (end < 3 or std.mem.find(u8, "。，；：！？）】》」』、…", s[end - 3 .. end]) == null) break;
            end -= 2;
            continue;
        }
        if (std.mem.findScalar(u8, ".,;:!?", b) != null) continue;
        const i = std.mem.findScalar(u8, ")]}", b) orelse break;
        if (balance[i] >= 0) break;
        balance[i] += 1;
    }
    return s[0..end];
}

// Tabs are already expanded by the decoder. Keep non-breaking spaces in words.
pub fn isSpace(glyph: []const u8) bool {
    if (glyph.len == 1) return glyph[0] == ' ';
    if (glyph.len != 3 or glyph[0] < 0xe0) return false;
    return switch (std.unicode.utf8Decode(glyph) catch return false) {
        0x1680, 0x2000...0x2006, 0x2008...0x200a, 0x205f, 0x3000 => true,
        else => false,
    };
}
