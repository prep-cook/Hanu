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

/// Whether prose may break between two graphemes without a space. CJK text
/// has none, so a row may break on either side of a wide CJK character, but
/// closing punctuation never starts a row and an opening bracket never ends one.
pub fn breaks(prev: []const u8, next: []const u8) bool {
    if (prev.len == 0 or next.len == 0) return false;
    if (prev[0] < 0x80 and next[0] < 0x80) return false;
    const l = first(prev);
    const r = first(next);
    if (!cjk(l) and !cjk(r) or isSpace(prev) or isSpace(next)) return false;
    return !opens(l) and !closes(r);
}

/// The text before a break, one grapheme after another. Keep it across rows:
/// a row can start with an opening mark.
pub const Before = struct {
    glyph: []const u8 = "",
    /// The last visible grapheme is CJK, or an opening mark after such text.
    cjk: bool = false,

    pub fn push(b: *Before, glyph: []const u8) void {
        if (!isSpace(glyph)) b.cjk = isCjk(glyph) or (b.cjk and opens(first(glyph)));
        b.glyph = glyph;
    }

    /// Whether prose may break at the spaces between here and the next visible
    /// grapheme, "" at the end of the text. Beside CJK text the punctuation of
    /// `breaks` holds on, but an ASCII mark after a space often starts a word,
    /// as in `.env`.
    pub fn breaksAtSpace(b: Before, next: []const u8) bool {
        const r = first(next);
        if (!b.cjk and !cjk(r)) return true;
        return !opens(first(b.glyph)) and (r < 0x80 or !closes(r));
    }
};

pub fn isCjk(glyph: []const u8) bool {
    return cjk(first(glyph));
}

fn first(glyph: []const u8) u21 {
    if (glyph.len == 0) return 0;
    const n = std.unicode.utf8ByteSequenceLength(glyph[0]) catch return 0;
    return std.unicode.utf8Decode(glyph[0..@min(n, glyph.len)]) catch 0;
}

/// Two-column letters, kana, hangul and punctuation, but not emoji.
fn cjk(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115f, 0x2e80...0xa4cf, 0xa960...0xa97c, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x20000...0x3fffd => true,
        else => false,
    };
}

// A non-breaking space is in both sets.
pub fn opens(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', 0xa0, '‘', '“', '〈', '《', '「', '『', '【', '〔', '〖', '〘', '〚', '〝', '（', '［', '｛', '｟' => true,
        else => false,
    };
}

fn closes(cp: u21) bool {
    return switch (cp) {
        ')', ']', '}', ',', '.', ':', ';', '!', '?', 0xa0, '’', '”', '…' => true,
        '、', '。', '〉', '》', '」', '』', '】', '〕', '〗', '〙', '〛', '〞', '〟', '！', '）', '，', '．', '：', '；', '？', '］', '｝', '｠' => true,
        else => false,
    };
}

test "prose breaks beside CJK text, never before closing punctuation or after an opening bracket" {
    const t = std.testing;
    for ([_][2][]const u8{ .{ "中", "文" }, .{ "y", "的" }, .{ "，", "a" }, .{ "か", "ナ" }, .{ "한", "국" }, .{ "中", "（" }, .{ "）", "中" }, .{ "👩‍🚀", "中" } }) |p| try t.expect(breaks(p[0], p[1]));
    for ([_][2][]const u8{ .{ "a", "b" }, .{ "é", "b" }, .{ "a", "🚀" }, .{ "a", "—" }, .{ "中", " " }, .{ "　", "中" }, .{ "中", "\u{a0}" }, .{ "\u{a0}", "中" } }) |p| try t.expect(!breaks(p[0], p[1]));
    for ([_][]const u8{ "，", "。", "、", "；", "：", "！", "？", "）", "」", "』", "】", "》", "…", "”", ",", ")" }) |c| try t.expect(!breaks("中", c) and breaks("，", "中"));
    for ([_][]const u8{ "（", "「", "『", "【", "《", "“", "(" }) |c| try t.expect(!breaks(c, "中") and breaks("中", c));
    // Every pair of the CJK Symbols and Punctuation block.
    for ([_][2][]const u8{ .{ "〈", "〉" }, .{ "《", "》" }, .{ "「", "」" }, .{ "『", "』" }, .{ "【", "】" }, .{ "〔", "〕" }, .{ "〖", "〗" }, .{ "〘", "〙" }, .{ "〚", "〛" }, .{ "〝", "〞" }, .{ "〝", "〟" } }) |p| {
        try t.expect(!breaks(p[0], "中") and breaks("中", p[0]) and !breaks("中", p[1]) and breaks(p[1], "中"));
    }
    for ([_][2][]const u8{ .{ "", "" }, .{ "", "中" }, .{ "中", "" }, .{ "", "a" } }) |p| try t.expect(!breaks(p[0], p[1]));
}

test "spaces beside CJK text do not separate a mark from what it opens or closes" {
    const t = std.testing;
    for ([_]struct { []const []const u8, []const u8, bool }{
        .{ &.{"a"}, "b", true }, .{ &.{"("}, "b", true }, .{ &.{"a"}, ",", true },
        .{ &.{"a"}, "”", true },
        .{ &.{ "a", "“" }, "b", true },
        .{ &.{"中"}, "文", true },
        .{ &.{"，"}, "a", true },
        .{ &.{"中"}, "（", true },
        .{ &.{"中"}, ".", true },
        .{ &.{"中"}, "", true },
        .{ &.{}, "", true },
        .{ &.{}, "中", true },
        .{ &.{"（"}, "a", false },
        .{ &.{"("}, "中", false },
        .{ &.{"a"}, "，", false },
        .{ &.{"中"}, "”", false },
        .{ &.{ "中", "“" }, "a", false },
        .{ &.{ "中", " ", "“", "(" }, "a", false },
    }) |case| {
        var before: Before = .{};
        for (case[0]) |glyph| before.push(glyph);
        errdefer std.debug.print("{s} {s}\n", .{ before.glyph, case[1] });
        try t.expectEqual(case[2], before.breaksAtSpace(case[1]));
    }
}
