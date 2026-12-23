//! Byte framing and editor semantics are separate: in a paste, CR/LF are text, not keys.

const std = @import("std");
const v = @import("vaxis");
const mem = std.mem;

pub const Mouse = struct {
    kind: enum { press, release, drag, move, wheel_up, wheel_down },
    button: enum { left, middle, right, none },
    col: u16,
    row: u16,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,

    fn parse(args: []const u8, release: bool) ?Mouse {
        for (args) |c| if (!std.ascii.isDigit(c) and c != ';') return null;
        var parts = mem.splitScalar(u8, args, ';');
        const b = std.fmt.parseUnsigned(u8, parts.first(), 10) catch return null;
        const col = std.fmt.parseUnsigned(u16, parts.next() orelse return null, 10) catch return null;
        const row = std.fmt.parseUnsigned(u16, parts.next() orelse return null, 10) catch return null;
        if (parts.next() != null or col == 0 or row == 0) return null;
        const code = b & ~@as(u8, 4 | 8 | 16);
        if (release and code > 2) return null;
        return .{
            .kind = switch (code) {
                0...2 => if (release) .release else .press,
                32...34 => .drag,
                35 => .move,
                64 => .wheel_up,
                65 => .wheel_down,
                else => return null,
            },
            .button = switch (code) {
                0, 32 => .left,
                1, 33 => .middle,
                2, 34 => .right,
                else => .none,
            },
            .col = col - 1,
            .row = row - 1,
            .shift = b & 4 != 0,
            .alt = b & 8 != 0,
            .ctrl = b & 16 != 0,
        };
    }
};

pub const Event = union(enum) {
    key: struct { k: v.Key, pasted: bool },
    mouse: Mouse,
    keyboard,
    focus_in,
    focus_out,
    graphics: []const u8,
    paste_start,
    paste_end,
    /// A character discarded or replaced during ordinary input.
    invalid_text,
    /// A user key with no binding; it only ends the editor's edit chains.
    unbound,
    query,
    /// The reply to `CSI 6n`, zero-based.
    cursor_position: struct { row: u16, col: u16 },
    /// The reply to OSC 11: whether the terminal's background is light.
    background: bool,
};

/// XParseColor's `rgb:` or `rgba:` with one to four hex digits per channel.
fn lightReply(b: []const u8) ?bool {
    const spec = mem.cutPrefix(u8, b, "\x1b]11;") orelse return null;
    const kind, const channels = mem.cutScalar(u8, mem.trimEnd(u8, spec, "\x07\x1b\\"), ':') orelse return null;
    if (!mem.eql(u8, kind, "rgb") and !mem.eql(u8, kind, "rgba")) return null;
    var it = mem.splitScalar(u8, channels, '/');
    var luma: f32 = 0;
    for ([_]f32{ 0.2126, 0.7152, 0.0722 }) |weight| {
        const hex = it.next() orelse return null;
        if (hex.len > 4) return null;
        const n = std.fmt.parseUnsigned(u16, hex, 16) catch return null;
        luma += weight * @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt((@as(u32, 1) << @intCast(4 * hex.len)) - 1));
    }
    return luma > 0.5;
}

pub const Decoder = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    pasting: bool = false,
    /// The composer normalizes pasted controls. A hidden field must reject
    /// the entire paste if any byte was omitted or replaced.
    paste_changed: bool = false,
    cr: bool = false,
    parser: v.Parser = .{},
    skip: enum { none, csi, string } = .none,
    discard_mouse: bool = false,
    was_esc: bool = false,
    /// Outstanding `CSI 6n` requests. A reply looks like Shift+F3 in legacy
    /// encodings, so `CSI row;col R` is a position only while one is pending.
    cpr_pending: u8 = 0,
    /// Bytes of `start` that expired before the rest arrived, as over a slow
    /// link: the ESC became a key, and what follows may still open the paste.
    late: usize = 0,

    const start = "\x1b[200~";
    const end = "\x1b[201~";

    fn key(s: *Decoder, h: anytype, k: v.Key) !void {
        try h.event(.{ .key = .{ .k = k, .pasted = s.pasting } });
    }

    /// The kitty protocol gives keypad keys private-use codepoints. Only for its
    /// sequences: as text, those are glyphs.
    fn mainKey(cp: u21) u21 {
        return switch (cp) {
            v.Key.kp_0...v.Key.kp_9 => '0' + (cp - v.Key.kp_0),
            v.Key.kp_decimal => '.',
            v.Key.kp_divide => '/',
            v.Key.kp_multiply => '*',
            v.Key.kp_subtract => '-',
            v.Key.kp_add => '+',
            v.Key.kp_equal => '=',
            v.Key.kp_separator => ',',
            v.Key.kp_enter => v.Key.enter,
            v.Key.kp_left => v.Key.left,
            v.Key.kp_right => v.Key.right,
            v.Key.kp_up => v.Key.up,
            v.Key.kp_down => v.Key.down,
            v.Key.kp_page_up => v.Key.page_up,
            v.Key.kp_page_down => v.Key.page_down,
            v.Key.kp_home => v.Key.home,
            v.Key.kp_end => v.Key.end,
            v.Key.kp_delete => v.Key.delete,
            else => cp,
        };
    }

    /// Only a bounded numeric keyboard CSI is delegated to the vaxis key parser. Mouse
    /// coordinates and unrecognized terminal replies never enter the text editor.
    fn seq(s: *Decoder, h: anytype, b: []const u8) !void {
        if (mem.eql(u8, b, start)) {
            try h.event(.paste_start);
            s.paste_changed = false;
            s.pasting = true;
            s.cr = false;
            return;
        }
        if (mem.eql(u8, b, end)) return;
        if (mem.eql(u8, b, "\x1b[I")) return h.event(.focus_in);
        if (mem.eql(u8, b, "\x1b[O")) return h.event(.focus_out);
        if (@import("term_proto").isStatusQuery(b)) {
            try h.event(.query);
            return;
        }
        if (b.len >= 4 and b[1] == '[' and b[2] == '?' and b[b.len - 1] == 'u') {
            for (b[3 .. b.len - 1]) |ch| if (!std.ascii.isDigit(ch)) return;
            try h.event(.keyboard);
            return;
        }
        if (b.len < 3) return;
        if (lightReply(b)) |light| return h.event(.{ .background = light });
        const last = b[b.len - 1];
        if (last == 'R' and b[1] == '[' and s.cpr_pending != 0) {
            var it = mem.splitScalar(u8, b[2 .. b.len - 1], ';');
            const row = std.fmt.parseInt(u16, it.next() orelse "", 10) catch return;
            const col = std.fmt.parseInt(u16, it.next() orelse "", 10) catch return;
            if (it.next() != null or row == 0 or col == 0) return;
            s.cpr_pending -= 1;
            return h.event(.{ .cursor_position = .{ .row = row - 1, .col = col - 1 } });
        }
        // SS3 only carries keys.
        if (b[1] == 'O' and b.len == 3 and mem.findScalar(u8, "ABCDHF", last) == null) return h.event(.unbound);
        if (mem.eql(u8, b, "\x1b[Z")) return s.key(h, .{ .codepoint = v.Key.tab, .mods = .{ .shift = true } });
        if (b.len > 64 or (b[1] != 'O' and b[1] != '[') or mem.findScalar(u8, "ABCDHF~u", last) == null) return;
        for (b[2 .. b.len - 1]) |ch| if (!std.ascii.isDigit(ch) and ch != ';' and ch != ':') return;
        if (b[1] == 'O' and (b.len != 3 or last == '~' or last == 'u')) return;
        if (last != '~' and last != 'u') {
            const first = mem.sliceTo(b[2 .. b.len - 1], ';');
            if (first.len != 0 and !mem.eql(u8, first, "1")) return;
        }
        const result = s.parser.parse(b, null) catch return;
        if (result.event) |e| if (e == .key_press) {
            var k = e.key_press;
            k.codepoint = mainKey(k.codepoint);
            try s.key(h, k);
        };
    }

    fn step(s: *Decoder, h: anytype, b: []const u8) !usize {
        if (s.discard_mouse) {
            // Retain one byte so an unterminated overlong report still expires.
            const i = mem.findAny(u8, b, "Mm\x1b\x03") orelse return b.len - 1;
            s.discard_mouse = false;
            if (b[i] == 'M' or b[i] == 'm') return i + 1;
            if (i != 0) return i;
        }
        if (s.skip != .none) {
            for (b, 0..) |ch, i| {
                const done = if (s.skip == .csi) ch >= 0x40 and ch <= 0x7e else ch == 7 or (s.was_esc and ch == '\\');
                s.was_esc = ch == 27;
                if (done) {
                    s.skip = .none;
                    return i + 1;
                }
            }
            return b.len;
        }
        if (s.late != 0) {
            const rest = start[s.late..];
            if (b.len < rest.len and mem.startsWith(u8, rest, b)) return 0;
            s.late = 0;
            if (mem.startsWith(u8, b, rest)) {
                try s.seq(h, start);
                return rest.len;
            }
        }
        const ch = b[0];
        if (s.pasting) {
            if (ch == 27) {
                if (b.len < end.len and mem.startsWith(u8, end, b)) return 0;
                if (mem.startsWith(u8, b, end)) {
                    s.pasting = false;
                    s.cr = false;
                    try h.event(.paste_end);
                    return end.len;
                }
                s.paste_changed = true;
                return 1;
            }
            if (ch < 32 or ch == 127) s.paste_changed = true;
            if (ch == '\r' or ch == '\n') {
                const ignore = s.cr and ch == '\n';
                s.cr = ch == '\r';
                if (!ignore) try s.key(h, .{ .codepoint = v.Key.enter });
                return 1;
            }
            s.cr = false;
            if (ch == '\t') {
                try s.key(h, .{ .codepoint = ' ', .text = "\t" }); // text, never the Tab key
                return 1;
            }
            if (ch < 32 or ch == 127) return 1;
        } else if (ch == 27) {
            if (b.len < 2) return 0;
            const kind = b[1];
            if (mem.startsWith(u8, b, "\x1b[<")) {
                // Frame the entire report even for non-numeric fields. A stray
                // CSI final in a bad field must not expose the remaining digits.
                for (b[3..], 3..) |c, i| switch (c) {
                    'M', 'm' => {
                        if (Mouse.parse(b[3..i], c == 'm')) |mouse| try h.event(.{ .mouse = mouse });
                        return i + 1;
                    },
                    27, 3 => return i, // resync at ESC or Ctrl-C, leaving the key for step
                    else => {},
                };
                if (b.len == s.buf.len) {
                    s.discard_mouse = true;
                    return b.len - 1;
                }
                return 0;
            }
            if (kind == '[' or kind == 'O') {
                for (b[2..], 2..) |c, i| if (c >= 0x40 and c <= 0x7e) {
                    try s.seq(h, b[0 .. i + 1]);
                    return i + 1;
                };
                if (b.len == s.buf.len) {
                    s.skip = .csi;
                    return b.len;
                }
                return 0;
            }
            if (mem.findScalar(u8, "]P_X^", kind) != null) {
                for (b[2..], 2..) |c, i| {
                    if (c == 7 or (c == '\\' and b[i - 1] == 27)) {
                        if (kind != '_') {
                            try s.seq(h, b[0 .. i + 1]);
                        } else if (c != 7 and mem.startsWith(u8, b[2..], "Gi=")) try h.event(.{ .graphics = b[2 .. i - 1] });
                        return i + 1;
                    }
                }
                if (b.len == s.buf.len) {
                    s.skip = .string;
                    s.was_esc = b[b.len - 1] == 27;
                    return b.len;
                }
                return 0;
            }
            if (kind == 27) {
                try s.key(h, .{ .codepoint = v.Key.escape });
                return 1;
            }
            if (kind >= 0x20 and kind <= 0x2f) {
                // ESC intermediates, e.g. a terminal character set selection.
                for (b[2..], 2..) |c, i| if (c < 0x20 or c > 0x2f) return i + 1;
                return if (b.len == s.buf.len) b.len else 0;
            }
            const alt: u21 = switch (kind) {
                '\r', '\n' => v.Key.enter,
                'b', 'B' => 'b',
                'f', 'F' => 'f',
                'y', 'Y' => 'y',
                8, 127 => v.Key.backspace,
                else => {
                    // Consume the entire unbound Alt character, including UTF-8 continuations.
                    const n = std.unicode.utf8ByteSequenceLength(kind) catch return 2;
                    if (b.len <= n) return 0;
                    try h.event(.unbound);
                    return 1 + n;
                },
            };
            try s.key(h, .{ .codepoint = alt, .mods = .{ .alt = true } });
            return 2;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch {
            if (s.pasting) s.paste_changed = true else try h.event(.invalid_text);
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        if (n > b.len) return 0;
        const cp = std.unicode.utf8Decode(b[0..n]) catch {
            if (s.pasting) s.paste_changed = true else try h.event(.invalid_text);
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        // vaxis reports 0x1c-0x1f as bare codepoints. 0x1f is Ctrl+_ (also Ctrl+/ and Ctrl+7).
        if (ch >= 0x1c and ch < 32) {
            if (ch == 0x1f) try s.key(h, .{ .codepoint = '_', .mods = .{ .ctrl = true } }) else {
                try h.event(.invalid_text);
                try h.event(.unbound);
            }
            return 1;
        }
        if (cp > 127 and cp <= 159) {
            if (s.pasting) s.paste_changed = true else try h.event(.invalid_text);
            return n;
        }
        if (ch == '\n') {
            try s.key(h, .{ .codepoint = v.Key.enter });
            return 1;
        }
        if (cp >= 32 and cp != 127) {
            try s.key(h, .{ .codepoint = cp, .text = b[0..n] });
            return n;
        }
        if ((try s.parser.parse(b[0..1], null)).event) |e| if (e == .key_press) {
            try s.key(h, e.key_press);
        };
        return 1;
    }

    pub fn feed(s: *Decoder, h: anytype, bytes: []const u8) !void {
        // A single read may contain an entire hidden field. Keep only the
        // incomplete escape or UTF-8 sequence needed for the next read.
        defer std.crypto.secureZero(u8, s.buf[s.len..]);
        errdefer s.len = 0;
        const holding = holds(h);
        // The ESC that expired while a query was out began its reply after all.
        if (s.late == 1 and s.len == 0 and s.cpr_pending != 0 and bytes.len != 0 and (bytes[0] == '[' or bytes[0] == ']')) {
            s.buf[0] = 27;
            s.len = 1;
            s.late = 0;
        }
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(s.buf.len - s.len, rest.len);
            @memcpy(s.buf[s.len..][0..n], rest[0..n]);
            s.len += n;
            rest = rest[n..];
            var used: usize = 0;
            while (used < s.len) {
                const amount = try s.step(h, s.buf[used..s.len]);
                if (amount == 0) break;
                used += amount;
                // Ctrl+Z handed the terminal back: what was read with it,
                // a mode reply included, belongs to no one.
                if (holding and !holds(h)) {
                    s.len = 0;
                    return;
                }
            }
            mem.copyForwards(u8, s.buf[0 .. s.len - used], s.buf[used..s.len]);
            s.len -= used;
        }
    }

    fn holds(h: anytype) bool {
        return if (comptime @hasField(@TypeOf(h.*), "held")) h.held else false;
    }

    /// Whether the held bytes stop waiting for the rest of their sequence. What
    /// may still continue `start` waits for the next byte, whenever it comes.
    pub fn expires(s: *const Decoder) bool {
        return s.len != 0 and !s.pasting and s.late == 0;
    }

    pub fn expire(s: *Decoder, h: anytype) !void {
        if (!s.expires()) return;
        defer std.crypto.secureZero(u8, &s.buf);
        s.discard_mouse = false;
        const b = s.buf[0..s.len];
        s.len = 0;
        if (b[0] >= 128) try h.event(.invalid_text);
        if (b.len == 1 and b[0] == 27) try s.key(h, .{ .codepoint = v.Key.escape });
        if (mem.startsWith(u8, start, b)) s.late = b.len;
    }
};
