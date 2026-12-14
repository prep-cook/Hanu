//! Byte framing and editor semantics are separate: in a paste, CR/LF are text, not keys.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const A = std.mem.Allocator;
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
    paste_start,
    /// A user key with no binding; it only ends the editor's edit chains.
    unbound,
    graphics,
    query,
};

pub const Decoder = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    pasting: bool = false,
    cr: bool = false,
    parser: v.Parser = .{},
    skip: enum { none, csi, string } = .none,
    discard_mouse: bool = false,
    was_esc: bool = false,

    const end = "\x1b[201~";

    fn key(s: *Decoder, h: anytype, k: v.Key) !void {
        try h.event(.{ .key = .{ .k = k, .pasted = s.pasting } });
    }

    /// Only a bounded numeric keyboard CSI is delegated to the vaxis key parser. Mouse
    /// coordinates and unrecognized terminal replies never enter the text editor.
    fn seq(s: *Decoder, h: anytype, b: []const u8) !void {
        if (mem.eql(u8, b, "\x1b[200~")) {
            try h.event(.paste_start);
            s.pasting = true;
            s.cr = false;
            return;
        }
        if (mem.eql(u8, b, end)) return;
        if (mem.startsWith(u8, b, "\x1b_G") and mem.endsWith(u8, b, ";OK\x1b\\")) {
            try h.event(.graphics);
            return;
        }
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
        const last = b[b.len - 1];
        // SS3 only carries keys; legacy Shift+Tab is the one unbound CSI key.
        if (b[1] == 'O' and b.len == 3 and mem.findScalar(u8, "ABCDHF", last) == null) return h.event(.unbound);
        if (mem.eql(u8, b, "\x1b[Z")) return h.event(.unbound);
        if (b.len > 64 or (b[1] != 'O' and b[1] != '[') or mem.findScalar(u8, "ABCDHF~u", last) == null) return;
        for (b[2 .. b.len - 1]) |ch| if (!std.ascii.isDigit(ch) and ch != ';' and ch != ':') return;
        if (b[1] == 'O' and (b.len != 3 or last == '~' or last == 'u')) return;
        if (last != '~' and last != 'u') {
            const first = mem.sliceTo(b[2 .. b.len - 1], ';');
            if (first.len != 0 and !mem.eql(u8, first, "1")) return;
        }
        const result = s.parser.parse(b, null) catch return;
        if (result.event) |e| if (e == .key_press) {
            try s.key(h, e.key_press);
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
        const ch = b[0];
        if (s.pasting) {
            if (ch == 27) {
                if (b.len < end.len and mem.startsWith(u8, end, b)) return 0;
                if (mem.startsWith(u8, b, end)) {
                    s.pasting = false;
                    s.cr = false;
                    return end.len;
                }
                return 1;
            }
            if (ch == '\r' or ch == '\n') {
                const ignore = s.cr and ch == '\n';
                s.cr = ch == '\r';
                if (!ignore) try s.key(h, .{ .codepoint = v.Key.enter });
                return 1;
            }
            s.cr = false;
            if (ch == '\t') {
                try s.key(h, .{ .codepoint = ' ', .text = "    " });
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
                        try s.seq(h, b[0 .. i + 1]);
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
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        if (n > b.len) return 0;
        const cp = std.unicode.utf8Decode(b[0..n]) catch {
            try s.key(h, .{ .codepoint = 0xfffd, .text = "�" });
            return 1;
        };
        // vaxis reports 0x1c-0x1f as bare codepoints. 0x1f is Ctrl+_ (also Ctrl+/ and Ctrl+7).
        if (ch >= 0x1c and ch < 32) {
            if (ch == 0x1f) try s.key(h, .{ .codepoint = '_', .mods = .{ .ctrl = true } }) else try h.event(.unbound);
            return 1;
        }
        if (cp > 127 and cp <= 159) return n;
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
            }
            mem.copyForwards(u8, s.buf[0 .. s.len - used], s.buf[used..s.len]);
            s.len -= used;
        }
    }

    pub fn expire(s: *Decoder, h: anytype) !void {
        s.discard_mouse = false;
        if (!s.pasting and s.len == 1 and s.buf[0] == 27) try s.key(h, .{ .codepoint = v.Key.escape });
        s.len = 0;
    }
};

pub const Action = enum {
    none,
    submit,
    recall,
    cancel,
    exit,
    hint,
    complete,
    page_up,
    page_down,
    home,
    end,
    thinking,
    card,
    too_long,
};

pub const Editor = struct {
    pub const limit = 64 * 1024;
    const undo_depth = 64;
    const undo_budget = 1024 * 1024;
    const ring = 8;

    /// Edit kinds that may coalesce into the previous undo step.
    const Chain = enum { none, word, blank, paste, yank };

    bytes: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    armed: ?i64 = null,
    goal: ?usize = null,
    history: std.ArrayList([]const u8) = .empty,
    history_bytes: usize = 0,
    draft: ?struct { text: []u8, cursor: usize, index: usize } = null,
    undo: std.ArrayList(struct { text: []u8, cursor: usize }) = .empty,
    undo_bytes: usize = 0,
    chain: Chain = .none,
    kills: std.ArrayList([]u8) = .empty,
    yank: struct { start: usize = 0, len: usize = 0, index: usize = 0 } = .{},

    pub fn deinit(e: *Editor, a: A) void {
        e.detach(a);
        e.forget(a);
        e.undo.deinit(a);
        for (e.kills.items) |text| a.free(text);
        e.kills.deinit(a);
        for (e.history.items) |text| a.free(text);
        e.history.deinit(a);
        e.bytes.deinit(a);
    }

    /// Ends typing, paste and yank chains for input that never reaches `press`.
    pub fn interrupt(e: *Editor) void {
        e.chain = .none;
    }

    /// Drops undo steps; call whenever the text is replaced from outside the editor.
    pub fn forget(e: *Editor, a: A) void {
        for (e.undo.items) |step| a.free(step.text);
        e.undo.clearRetainingCapacity();
        e.undo_bytes = 0;
        e.chain = .none;
    }

    fn detach(e: *Editor, a: A) void {
        if (e.draft) |d| a.free(d.text);
        e.draft = null;
        e.goal = null;
    }

    pub fn clear(e: *Editor, a: A) void {
        e.detach(a);
        e.forget(a);
        e.bytes.clearRetainingCapacity();
        e.cursor = 0;
        e.armed = null;
    }

    pub fn remember(e: *Editor, a: A, text: []const u8) !void {
        const budget = 256 * 1024;
        if (text.len == 0 or text.len > budget or !std.unicode.utf8ValidateSlice(text)) return;
        if (e.history.getLastOrNull()) |last| if (mem.eql(u8, last, text)) return;
        while (e.history.items.len >= 128 or e.history_bytes + text.len > budget) {
            const old = e.history.orderedRemove(0);
            e.history_bytes -= old.len;
            a.free(old);
        }
        try e.history.ensureUnusedCapacity(a, 1);
        e.history.appendAssumeCapacity(try a.dupe(u8, text));
        e.history_bytes += text.len;
    }

    fn recall(e: *Editor, a: A, up: bool) !void {
        const entries = e.history.items;
        if (e.draft == null) {
            if (!up or entries.len == 0) return;
            e.draft = .{ .text = try a.dupe(u8, e.bytes.items), .cursor = e.cursor, .index = entries.len };
        }
        errdefer e.detach(a);
        const d = &e.draft.?;
        if (up and d.index == 0) return;
        e.forget(a);
        const index = if (up) d.index - 1 else d.index + 1;
        if (index == entries.len) {
            e.bytes.replaceRangeAssumeCapacity(0, e.bytes.items.len, d.text);
            e.cursor = d.cursor;
            e.detach(a);
        } else {
            try e.bytes.replaceRange(a, 0, e.bytes.items.len, entries[index]);
            d.index = index;
            e.cursor = e.bytes.items.len;
            e.goal = null;
        }
    }

    fn lineStart(prefix: []const u8) usize {
        return if (mem.findScalarLast(u8, prefix, '\n')) |i| i + 1 else 0;
    }

    fn lineEnd(text: []const u8, at: usize) usize {
        return mem.findScalarPos(u8, text, at, '\n') orelse text.len;
    }

    fn vertical(e: *Editor, a: A, up: bool) !void {
        const text = e.bytes.items;
        // Consecutive recalls skip whole entries until the cursor moves into the text.
        if (e.draft != null and e.cursor == text.len) return e.recall(a, up);
        const start = lineStart(text[0..e.cursor]);
        const end = lineEnd(text, e.cursor);
        if ((up and start == 0) or (!up and end == text.len)) return e.recall(a, up);
        if (e.goal == null) {
            const prefix = text[start..e.cursor];
            var it = v.unicode.graphemeIterator(prefix);
            var col: usize = 0;
            while (it.next()) |g| col += v.gwidth.gwidth(g.bytes(prefix), .unicode);
            e.goal = col;
        }
        e.cursor = if (up) lineStart(text[0 .. start - 1]) else end + 1;
        const line = mem.sliceTo(text[e.cursor..], '\n');
        var it = v.unicode.graphemeIterator(line);
        var left = e.goal.?;
        while (it.next()) |g| {
            const width = v.gwidth.gwidth(g.bytes(line), .unicode);
            if (width > left) break;
            left -= width;
            e.cursor += g.len;
        }
    }

    // Scan forward even for a backward jump: grapheme boundaries need left context.
    fn word(e: *const Editor, forward: bool) usize {
        const text = if (forward) e.bytes.items[e.cursor..] else e.bytes.items[0..e.cursor];
        var it = v.unicode.graphemeIterator(text);
        var start: usize = 0;
        var inside = false;
        while (it.next()) |g| {
            var cp = std.unicode.Utf8View.initUnchecked(g.bytes(text)).iterator();
            const space = m.isBlank(cp.nextCodepointSlice().?);
            if (inside and space and forward) return e.cursor + g.start;
            if (!inside and !space) start = g.start;
            inside = !space;
        }
        return if (forward) e.bytes.items.len else start;
    }

    // Grapheme boundaries depend on the preceding text, but not on earlier lines.
    fn before(e: *const Editor) v.unicode.Grapheme {
        const start = lineStart(e.bytes.items[0 .. e.cursor - 1]);
        var it = v.unicode.graphemeIterator(e.bytes.items[start..]);
        while (it.next()) |g| {
            if (start + g.start + g.len >= e.cursor) return .{ .start = start + g.start, .len = g.len };
        }
        unreachable;
    }

    fn snap(e: *Editor) void {
        // Inserting a joiner or removing a separator can fuse the two sides.
        if (e.cursor == 0 or e.cursor == e.bytes.items.len) return;
        if (e.bytes.items[e.cursor - 1] < 128 and e.bytes.items[e.cursor] < 128) return;
        const g = e.before();
        e.cursor = g.start + g.len;
    }

    // Typing coalesces per word (a blank joins the word before it); a paste is one step.
    fn record(e: *Editor, a: A, prev: Chain, next: Chain) !void {
        defer e.chain = next;
        const joined = switch (next) {
            .word => prev == .word,
            .blank => prev == .word or prev == .blank,
            .paste => prev == .paste,
            .none, .yank => false,
        };
        if (joined) return;
        const text = e.bytes.items;
        while (e.undo.items.len != 0 and (e.undo.items.len >= undo_depth or e.undo_bytes + text.len > undo_budget)) {
            const old = e.undo.orderedRemove(0);
            e.undo_bytes -= old.text.len;
            a.free(old.text);
        }
        try e.undo.ensureUnusedCapacity(a, 1);
        e.undo.appendAssumeCapacity(.{ .text = try a.dupe(u8, text), .cursor = e.cursor });
        e.undo_bytes += text.len;
    }

    fn revert(e: *Editor, a: A) !Action {
        const step = e.undo.pop() orelse return .none;
        defer a.free(step.text);
        e.undo_bytes -= step.text.len;
        e.detach(a);
        try e.bytes.replaceRange(a, 0, e.bytes.items.len, step.text);
        e.cursor = step.cursor;
        return .none;
    }

    fn kill(e: *Editor, a: A, start: usize, end: usize, prev: Chain) !Action {
        if (start != end) {
            if (e.kills.items.len == ring) a.free(e.kills.orderedRemove(0));
            try e.kills.ensureUnusedCapacity(a, 1);
            e.kills.appendAssumeCapacity(try a.dupe(u8, e.bytes.items[start..end]));
        }
        return e.erase(a, start, end, prev);
    }

    fn erase(e: *Editor, a: A, start: usize, end: usize, prev: Chain) !Action {
        if (start != end) try e.record(a, prev, .none);
        e.detach(a);
        e.bytes.replaceRangeAssumeCapacity(start, end - start, "");
        e.cursor = start;
        e.snap();
        return .none;
    }

    fn fits(e: *const Editor, add: usize, remove: usize) bool {
        return add -| remove <= limit -| e.bytes.items.len;
    }

    fn insert(e: *Editor, a: A, s: []const u8) !Action {
        if (!e.fits(s.len, 0)) return .too_long;
        e.detach(a);
        try e.bytes.insertSlice(a, e.cursor, s);
        e.cursor += s.len;
        e.snap();
        return .none;
    }

    fn typed(e: *Editor, a: A, s: []const u8, prev: Chain, next: Chain) !Action {
        if (!e.fits(s.len, 0)) return .too_long;
        try e.record(a, prev, next);
        return e.insert(a, s);
    }

    fn kind(s: []const u8, pasted: bool) Chain {
        return if (pasted) .paste else if (m.isBlank(s)) .blank else .word;
    }

    // Alt+Y swaps the text of the last yank for the next older kill.
    fn cycle(e: *Editor, a: A) !Action {
        e.chain = .yank;
        const y = &e.yank;
        const n = e.kills.items.len;
        const index = (y.index + 1) % n;
        const s = e.kills.items[n - 1 - index];
        if (!e.fits(s.len, y.len)) return .too_long;
        try e.bytes.replaceRange(a, y.start, y.len, s);
        e.cursor = y.start + s.len;
        e.snap();
        y.* = .{ .start = y.start, .len = s.len, .index = index };
        return .none;
    }

    pub fn set(e: *Editor, a: A, s: []const u8) !void {
        e.clear(a);
        _ = try e.insert(a, s);
    }

    pub fn press(e: *Editor, a: A, k: v.Key, pasted: bool, busy: bool, now: i64) !Action {
        const prev = e.chain;
        e.chain = .none;
        if (!pasted and k.matchExact(v.Key.up, .{ .alt = true })) return .recall;
        if (!pasted and (k.codepoint == v.Key.up or k.codepoint == v.Key.down)) {
            e.armed = null;
            try e.vertical(a, k.codepoint == v.Key.up);
            return .none;
        }
        e.goal = null;
        if (k.codepoint == v.Key.enter) {
            e.armed = null;
            if (pasted or k.mods.alt or k.mods.shift) return e.typed(a, "\n", prev, if (pasted) .paste else .none);
            if (e.bytes.items.len > limit) return .too_long;
            return if (m.isBlank(e.bytes.items)) .none else .submit;
        }
        if (!pasted and k.matches('c', .{ .ctrl = true })) {
            if (busy) {
                e.armed = null;
                return .cancel;
            }
            if (e.bytes.items.len != 0) {
                e.clear(a);
                return .none;
            }
            if (e.armed) |ms| if (now - ms >= 0 and now - ms <= 1500) return .exit;
            e.armed = now;
            return .hint;
        }
        e.armed = null;
        if (!pasted) {
            const ctrl: v.Key.Modifiers = .{ .ctrl = true };
            const alt: v.Key.Modifiers = .{ .alt = true };
            const text = e.bytes.items;
            if (k.matches('_', ctrl) or k.matches('/', ctrl) or k.matches('7', ctrl)) return e.revert(a);
            if (k.matches('y', ctrl)) {
                const s = e.kills.getLastOrNull() orelse return .none;
                const start = e.cursor;
                const action = try e.typed(a, s, prev, .yank);
                if (action == .none) e.yank = .{ .start = start, .len = s.len, .index = 0 };
                return action;
            }
            if (k.matches('y', alt)) return if (prev == .yank) e.cycle(a) else .none;
            if (k.matches('t', ctrl)) return .thinking;
            if (k.matches('o', ctrl)) return .card;
            if (k.matches('u', ctrl)) return e.kill(a, lineStart(text[0..e.cursor]), e.cursor, prev);
            if (k.matches('k', ctrl)) return e.kill(a, e.cursor, lineEnd(text, e.cursor), prev);
            if (k.matches('w', ctrl) or k.matches(v.Key.backspace, alt)) return e.kill(a, e.word(false), e.cursor, prev);
            const back = k.matches('b', alt) or k.matches(v.Key.left, alt) or k.matches(v.Key.left, ctrl);
            if (back or k.matches('f', alt) or k.matches(v.Key.right, alt) or k.matches(v.Key.right, ctrl)) {
                e.cursor = e.word(!back);
                return .none;
            }
            if (text.len == 0 and k.codepoint == v.Key.home) return .home;
            if (text.len == 0 and k.codepoint == v.Key.end) return .end;
            const home = k.codepoint == v.Key.home or k.matches('a', ctrl);
            if (home or k.codepoint == v.Key.end or k.matches('e', ctrl)) {
                e.cursor = if (home) lineStart(text[0..e.cursor]) else lineEnd(text, e.cursor);
                return .none;
            }
            switch (k.codepoint) {
                v.Key.escape => return if (busy) .cancel else .none,
                v.Key.page_up => return .page_up,
                v.Key.page_down => return .page_down,
                v.Key.tab => {
                    e.detach(a);
                    return .complete;
                },
                v.Key.left, v.Key.backspace => {
                    const start = if (e.cursor == 0) 0 else e.before().start;
                    if (k.codepoint == v.Key.backspace) return e.erase(a, start, e.cursor, prev);
                    e.cursor = start;
                    return .none;
                },
                v.Key.right, v.Key.delete => {
                    var it = v.unicode.graphemeIterator(text[e.cursor..]);
                    const end = if (it.next()) |g| e.cursor + g.len else e.cursor;
                    if (k.codepoint == v.Key.delete) return e.erase(a, e.cursor, end, prev);
                    e.cursor = end;
                    return .none;
                },
                else => {},
            }
        }
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
        if (k.text) |txt| {
            if (!std.unicode.utf8ValidateSlice(txt) or mem.findAny(u8, txt, "\r\n\x1b\x00") != null) return .none;
            return e.typed(a, txt, prev, kind(txt, pasted));
        }
        if (k.codepoint >= 32 and (k.codepoint < 57344 or k.codepoint > 63743)) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(k.codepoint, &b) catch return .none;
            return e.typed(a, b[0..n], prev, kind(b[0..n], pasted));
        }
        return .none;
    }
};

const Capture = struct {
    a: A,
    e: Editor = .{},
    submits: usize = 0,
    pages: usize = 0,
    mouse: ?Mouse = null,
    queries: usize = 0,
    graphics: usize = 0,
    last: []const u8 = "",

    pub fn event(s: *Capture, vv: Event) !void {
        switch (vv) {
            .key => |v_| if (try s.e.press(s.a, v_.k, v_.pasted, false, 0) == .submit) {
                s.submits += 1;
                s.last = try s.a.dupe(u8, s.e.bytes.items);
                s.e.clear(s.a);
            },
            .mouse => |mouse| {
                s.mouse = mouse;
                if (mouse.kind == .wheel_up or mouse.kind == .wheel_down) s.pages += 1;
            },
            .query => s.queries += 1,
            .keyboard => {},
            .paste_start, .unbound => s.e.interrupt(),
            .graphics => s.graphics += 1,
        }
    }
};

test "SGR 1006 fragmented coordinates, modifiers, motion and wheel" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    for ([_]struct { []const u8, Mouse }{
        .{ "28;1;4M", .{
            .kind = .press,
            .button = .left,
            .col = 0,
            .row = 3,
            .shift = true,
            .alt = true,
            .ctrl = true,
        } },
        .{ "17;5;1m", .{ .kind = .release, .button = .middle, .col = 4, .row = 0, .ctrl = true } },
        .{ "42;2;7M", .{ .kind = .drag, .button = .right, .col = 1, .row = 6, .alt = true } },
        .{ "35;65535;1M", .{ .kind = .move, .button = .none, .col = 65534, .row = 0 } },
        .{ "68;1;2M", .{ .kind = .wheel_up, .button = .none, .col = 0, .row = 1, .shift = true } },
        .{ "65;3;4M", .{ .kind = .wheel_down, .button = .none, .col = 2, .row = 3 } },
    }) |case| {
        try d.feed(&h, "\x1b[<");
        for (case[0]) |b| try d.feed(&h, &.{b});
        try t.expectEqualDeep(case[1], h.mouse.?);
    }
    try t.expectEqual(2, h.pages);
    try t.expectEqual(0, h.e.bytes.items.len);
}

test "malformed, oversized and incomplete SGR mouse frames never become editor text" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var d: Decoder = .{};
    const long: [600]u8 = @splat('1');
    for ([_][]const u8{ "0;0;1M", "1;2;0m", "64;1;65536M", "0;1;2;3M", "0;1M", "0;;1M", "64;1;1m", "66;2;3M", "128;1;2M", "0;1_2;2M", "x;3;4M", "0;1;" ++ long ++ "M", "", "16;2;", &long }) |bad| {
        try d.feed(&h, "\x1b[<");
        try d.feed(&h, bad);
        try d.expire(&h);
    }
    try d.feed(&h, "ok");
    try t.expect(h.mouse == null);
    try t.expectEqualStrings("ok", h.e.bytes.items);
}

test "fragmented paste and CRLF produce one multiline submit only after Enter" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var h: Capture = .{ .a = ar.allocator() };
    var s: Decoder = .{};
    for ("\x1b[200~a\r\n中\nb\x1b[201~") |b| try s.feed(&h, &.{b});
    try std.testing.expectEqual(@as(usize, 0), h.submits);
    try s.feed(&h, "\r\x1b[<64;1;1M\x1b]7501;?\x1b\\");
    try std.testing.expectEqualStrings("a\n中\nb", h.last);
    try std.testing.expectEqual(@as(usize, 1), h.pages);
    try std.testing.expectEqual(@as(usize, 1), h.queries);
}

test "interrupt policy: busy cancels; empty idle editor needs two Ctrl-C within 1.5s" {
    const t = std.testing;
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    const ctrl: v.Key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } };
    try t.expectEqual(Action.cancel, try e.press(t.allocator, ctrl, false, true, 0));
    try e.set(t.allocator, "typed");
    try t.expectEqual(Action.none, try e.press(t.allocator, ctrl, false, false, 10));
    try t.expectEqual(Action.hint, try e.press(t.allocator, ctrl, false, false, 20));
    try t.expectEqual(Action.hint, try e.press(t.allocator, ctrl, false, false, 1521));
    try t.expectEqual(Action.exit, try e.press(t.allocator, ctrl, false, false, 3021));
}

test "fuzz input framing: arbitrary chunks, truncated escapes and bracketed paste" {
    try std.testing.fuzz({}, fuzz, .{});
}

fn fuzz(_: void, s: *std.testing.Smith) !void {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var dec: Decoder = .{};
    var h: Capture = .{ .a = a };
    try h.e.remember(a, "a\n界e\u{301}👩‍🚀");
    var raw: [600]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, raw.len);
    s.bytes(raw[0..n]);
    try dec.feed(&h, raw[0..n]);
    try dec.expire(&h);
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.e.bytes.items));
    try std.testing.expect(h.e.cursor <= h.e.bytes.items.len);
    if (h.e.cursor > 0) {
        const g = h.e.before();
        try std.testing.expectEqual(h.e.cursor, g.start + g.len);
    }
    dec = .{};
    h = .{ .a = a };
    const script = "\x1b[200~one\r\n两\nthree\x1b[201~";
    var i: usize = 0;
    while (i < script.len) {
        const j = @min(script.len, i + s.valueRangeAtMost(u8, 1, 12));
        try dec.feed(&h, script[i..j]);
        i = j;
    }
    try std.testing.expectEqual(@as(usize, 0), h.submits);
    try dec.feed(&h, "\r");
    try std.testing.expectEqualStrings("one\n两\nthree", h.last);
}

test "composer arrows and deletion preserve combining and ZWJ grapheme boundaries" {
    const t = std.testing;
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    for ([_][]const u8{ "e\u{301}", "👩‍🚀" }) |glyph| {
        try e.set(t.allocator, "a");
        _ = try e.insert(t.allocator, glyph);
        _ = try e.insert(t.allocator, "b");
        for ([_]u21{ v.Key.left, v.Key.left, v.Key.right, v.Key.backspace }, [_]usize{ 1 + glyph.len, 1, 1 + glyph.len, 1 }) |key, pos| {
            _ = try e.press(t.allocator, .{ .codepoint = key }, false, false, 0);
            try t.expectEqual(pos, e.cursor);
        }
        try t.expectEqualStrings("ab", e.bytes.items);
        _ = try e.insert(t.allocator, glyph);
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.left }, false, false, 0);
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.delete }, false, false, 0);
        try t.expectEqualStrings("ab", e.bytes.items);
        try t.expectEqual(@as(usize, 1), e.cursor);
    }
    try e.set(t.allocator, "👩🚀");
    _ = try e.press(t.allocator, .{ .codepoint = v.Key.left }, false, false, 0);
    _ = try e.insert(t.allocator, "\u{200d}");
    try t.expectEqual(e.bytes.items.len, e.cursor);
}

test "only a complete successful Kitty APC advertises graphics" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(t.allocator);
    var d: Decoder = .{};
    try d.feed(&h, "\x1b_Gi=1;EINVAL\x1b\\\x1b]Gi=1;OK\x07");
    try t.expectEqual(@as(usize, 0), h.graphics);
    for ("\x1b_Gi=1;OK\x1b\\") |b| try d.feed(&h, &.{b});
    try t.expectEqual(@as(usize, 1), h.graphics);
    try t.expectEqual(@as(usize, 0), h.e.bytes.items.len);
}

test "vertical arrows retain display column across short lines and whole graphemes" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const mixed = "界e\u{301}👩‍🚀";
    const prefix = mixed ++ "!\nx\n";
    try h.e.set(h.a, prefix ++ "12345");
    try dec.feed(&h, "\x1b[A");
    try t.expectEqual(prefix.len - 1, h.e.cursor);
    try dec.feed(&h, "\x1b[A");
    try t.expectEqual(mixed.len, h.e.cursor);
    try dec.feed(&h, "\x1b[B\x1b[B");
    try t.expectEqual(prefix.len + 5, h.e.cursor);
    try dec.feed(&h, "\x1b[D\x1b[A\x1b[A"); // column 4 falls inside the ZWJ emoji
    try t.expectEqual("界e\u{301}".len, h.e.cursor);
    try dec.feed(&h, "\x1b[C!");
    try t.expectEqualStrings(mixed ++ "!!\nx\n12345", h.e.bytes.items);
}

test "history crosses multiline entries and restores only an untouched draft" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const up = "\x1b[A";
    const down = "\x1b[B";
    try h.e.remember(h.a, "older\nline");
    try h.e.remember(h.a, "newer\nentry");
    try h.e.set(h.a, "界here\nab");
    try dec.feed(&h, up ++ up);
    try t.expectEqualStrings("newer\nentry", h.e.bytes.items);
    try dec.feed(&h, up ++ up);
    try t.expectEqualStrings("older\nline", h.e.bytes.items);
    try dec.feed(&h, down ++ down);
    try t.expectEqualStrings("界here\nab", h.e.bytes.items);
    try t.expectEqual("界".len, h.e.cursor);
    for ([_][]const u8{ "!", "\x7f", "\x01\x1b[3~", "\x03", "\t", "\x17", "\x15", "\x01\x0b", "\x1b[200~paste\x1b[201~" }) |edit| {
        try h.e.set(h.a, "draft");
        try dec.feed(&h, up);
        try dec.feed(&h, edit);
        try dec.feed(&h, down);
        try t.expect(h.e.draft == null and !mem.eql(u8, "draft", h.e.bytes.items));
        try t.expectEqualStrings("newer\nentry", h.e.history.items[1]);
    }
}

test "history skips empty and adjacent duplicates and evicts by count and bytes" {
    const t = std.testing;
    const a = t.allocator;
    var e: Editor = .{};
    defer e.deinit(a);
    for (0..129) |i| {
        var buf: [4]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try e.remember(a, text);
        try e.remember(a, "");
        try e.remember(a, text);
    }
    try t.expectEqual(128, e.history.items.len);
    try t.expectEqualStrings("1", e.history.items[0]);
    try t.expectEqualStrings("128", e.history.items[127]);
    const large = try a.alloc(u8, 256 * 1024 + 1);
    defer a.free(large);
    @memset(large, 'a');
    for ("abab") |ch| {
        large[0] = ch;
        try e.remember(a, large[0..65536]);
    }
    try t.expectEqual(4, e.history.items.len);
    try t.expectEqual(256 * 1024, e.history_bytes);
    try e.remember(a, "z");
    try e.remember(a, large);
    try t.expectEqual(4, e.history.items.len);
    try t.expectEqual('b', e.history.items[0][0]);
    try t.expectEqualStrings("z", e.history.items[3]);
    try t.expectEqual(3 * 65536 + 1, e.history_bytes);
    try e.remember(a, large[1..]);
    try t.expectEqual(1, e.history.items.len);
    _ = try e.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try t.expectEqual(Action.too_long, try e.press(a, .{ .codepoint = 'z' }, false, false, 0));
    try t.expectEqual(Action.too_long, try e.press(a, .{ .codepoint = v.Key.enter }, false, false, 0));
}

test "terminal line edits and fragmented word keys never split graphemes" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    const word = "e\u{301}👩‍🚀";
    const start = "head\n";
    const left = start ++ "界  ";
    const line = left ++ word;
    try h.e.set(h.a, line ++ "\ntail");
    try dec.feed(&h, "\x1b[A\x01");
    try t.expectEqual(start.len, h.e.cursor);
    try dec.feed(&h, "\x05");
    try t.expectEqual(line.len, h.e.cursor);
    for ([_][]const u8{ "\x1b[1;5D", "\x1b[1;3D", "\x1bb", "\x1bB" }, [_][]const u8{ "\x1b[1;5C", "\x1b[1;3C", "\x1bf", "\x1bF" }) |back, forward| {
        for (back) |b| try dec.feed(&h, &.{b});
        try t.expectEqual(left.len, h.e.cursor);
        for (forward) |b| try dec.feed(&h, &.{b});
        try t.expectEqual(line.len, h.e.cursor);
    }
    try dec.feed(&h, "\x1bb\x15");
    try t.expectEqualStrings(start ++ word ++ "\ntail", h.e.bytes.items);
    try dec.feed(&h, "\x0b");
    try t.expectEqualStrings(start ++ "\ntail", h.e.bytes.items);
    for ([_][]const u8{ "\x17", "\x1b\x7f", "\x1b\x08" }) |erase| {
        try h.e.set(h.a, line ++ " \u{3000}");
        try dec.feed(&h, erase);
        try t.expectEqualStrings(left, h.e.bytes.items);
    }
    try h.e.remember(h.a, "ignored");
    for ("\x1bq\x1b界\x1b(B\x1b[999~\x1b[999A\x1b[?25h\x1b]2;ignored\x07\x1c") |b| try dec.feed(&h, &.{b});
    try t.expectEqualStrings(left, h.e.bytes.items);
}

test "busy Ctrl-C and Esc preserve the stashed history draft and cursor" {
    const t = std.testing;
    for ([_]v.Key{ .{ .codepoint = 'c', .mods = .{ .ctrl = true } }, .{ .codepoint = v.Key.escape } }) |key| {
        var e: Editor = .{};
        defer e.deinit(t.allocator);
        try e.remember(t.allocator, "history");
        try e.set(t.allocator, "界draft");
        e.cursor = "界".len;
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.up }, false, true, 0);
        try t.expectEqualStrings("history", e.bytes.items);
        try t.expectEqual(Action.cancel, try e.press(t.allocator, key, false, true, 1));
        _ = try e.press(t.allocator, .{ .codepoint = v.Key.down }, false, false, 2);
        try t.expectEqualStrings("界draft", e.bytes.items);
        try t.expectEqual("界".len, e.cursor);
        try t.expect(e.draft == null);
    }
}

test "kill ring: Ctrl+Y yanks the newest kill and Alt+Y cycles only right after a yank" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqual(0, h.e.bytes.items.len);
    try h.e.set(h.a, "one two three");
    try dec.feed(&h, "\x17\x17");
    try t.expectEqualStrings("one ", h.e.bytes.items);
    try dec.feed(&h, "\x19");
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("one three", h.e.bytes.items);
    try t.expectEqual("one three".len, h.e.cursor);
    try dec.feed(&h, "\x1b[121;3u"); // Kitty Alt+Y wraps to the newest
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try dec.feed(&h, "\x1b[D\x1by");
    try t.expectEqualStrings("one two ", h.e.bytes.items);
    try h.e.set(h.a, "head\ntail");
    h.e.cursor = 2;
    try dec.feed(&h, "\x0b\x15");
    try t.expectEqualStrings("\ntail", h.e.bytes.items);
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqualStrings("ad\ntail", h.e.bytes.items);
    try h.e.set(h.a, "x界y");
    try dec.feed(&h, "\x7f\x1b[D\x1b[3~\x19");
    try t.expectEqualStrings("xhe", h.e.bytes.items);
    try h.e.set(h.a, "a b");
    try dec.feed(&h, "\x1b\x7f\x19\x19");
    try t.expectEqualStrings("a bb", h.e.bytes.items);
}

test "undo coalesces each typed word and restores erased text with its cursor" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "hello world");
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("hello ", h.e.bytes.items);
    try dec.feed(&h, "\x1b[47;5u"); // Kitty Ctrl+/
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try h.e.set(h.a, "alpha beta gamma");
    h.e.cursor = "alpha beta".len;
    try dec.feed(&h, "\x17");
    try t.expectEqualStrings("alpha  gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1b[55;5u"); // Kitty Ctrl+7
    try t.expectEqualStrings("alpha beta gamma", h.e.bytes.items);
    try t.expectEqual("alpha beta".len, h.e.cursor);
    // Backspace and a paste are one step each.
    try dec.feed(&h, "\x7f\x1b[200~x\ny\x1b[201~");
    try t.expectEqualStrings("alpha betx\ny gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1b[45:95;6u"); // Kitty Ctrl+Shift+- reports '_' as shifted
    try t.expectEqualStrings("alpha bet gamma", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("alpha beta gamma", h.e.bytes.items);
    try t.expectEqual("alpha beta".len, h.e.cursor);
}

test "set, clear, submit and history recall reset undo" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try dec.feed(&h, "abc\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "abc");
    try h.e.set(h.a, "/theme moon");
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("/theme moon", h.e.bytes.items);
    try dec.feed(&h, "x\x03\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
    try dec.feed(&h, "sent\r\x1f");
    h.a.free(h.last);
    try t.expectEqualStrings("", h.e.bytes.items);
    try h.e.remember(h.a, "older");
    try dec.feed(&h, "draft\x1b[A\x1f");
    try t.expectEqualStrings("older", h.e.bytes.items);
    try dec.feed(&h, "\x1b[B\x1f");
    try t.expectEqualStrings("draft", h.e.bytes.items);
}

test "kill ring and undo stack stay bounded; forget drops undo" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    for (0..100) |_| try dec.feed(&h, "x\x1b[D");
    try t.expectEqual(Editor.undo_depth, h.e.undo.items.len);
    for (0..100) |_| try dec.feed(&h, "\x1f");
    try t.expectEqual(100 - Editor.undo_depth, h.e.bytes.items.len);
    try t.expectEqual(0, h.e.undo_bytes);
    const big: [60 * 1024]u8 = @splat('b');
    try h.e.set(h.a, &big);
    for (0..Editor.undo_depth) |_| try dec.feed(&h, "\x7f");
    try t.expect(h.e.undo_bytes <= Editor.undo_budget and h.e.undo.items.len == Editor.undo_budget / big.len);
    for (0..20) |i| {
        var buf: [4]u8 = undefined;
        try h.e.set(h.a, try std.fmt.bufPrint(&buf, "k{d}", .{i}));
        try dec.feed(&h, "\x15");
    }
    try t.expectEqual(Editor.ring, h.e.kills.items.len);
    try dec.feed(&h, "\x19");
    try t.expectEqualStrings("k19", h.e.bytes.items);
    for (0..Editor.ring - 1) |_| try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("k12", h.e.bytes.items);
    try dec.feed(&h, "\x1by");
    try t.expectEqualStrings("k19", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "gone\x7f\x7f\x7f\x7f");
    h.e.forget(h.a); // what queued-input recall does before loading its text
    try dec.feed(&h, "\x1f");
    try t.expectEqual(0, h.e.bytes.items.len);
    try t.expectEqual(0, h.e.undo.items.len);
}

test "undo after a yank and its Alt+Y swap restores the draft and cursor" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one 界界 \u{e9} tail");
    h.e.cursor = "one 界界 \u{e9}".len;
    try dec.feed(&h, "\x17\x17");
    try t.expectEqualStrings("one  tail", h.e.bytes.items);
    try t.expectEqual(4, h.e.cursor);
    try dec.feed(&h, "\x19\x1by");
    try t.expectEqualStrings("one \u{e9} tail", h.e.bytes.items);
    try t.expectEqual("one \u{e9}".len, h.e.cursor);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one  tail", h.e.bytes.items);
    try t.expectEqual(4, h.e.cursor);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one 界界  tail", h.e.bytes.items);
    try t.expectEqual("one 界界 ".len, h.e.cursor);
}

test "a new paste starts a new undo step even when its delimiters split across reads" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    for ([_][]const u8{ "\x1b[200~o", "ne\x1b[20", "1~\x1b[2", "00~two\x1b[201~" }) |chunk| try dec.feed(&h, chunk);
    try t.expectEqualStrings("onetwo", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("", h.e.bytes.items);
}

test "unbound keys end a yank chain; terminal replies do not" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17");
    for ([_][]const u8{ "\x1bq", "\x1b\x01", "\x1bOP", "\x1c" }) |key| {
        try h.e.set(h.a, "");
        try dec.feed(&h, "\x19");
        try dec.feed(&h, key);
        try dec.feed(&h, "\x1by");
        try t.expectEqualStrings("one ", h.e.bytes.items);
    }
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b[<0;1;1M\x1b[I\x1b[?62;4c\x1b]11;rgb:0/0/0\x07\x1b[?1u\x1by");
    try t.expectEqualStrings("two", h.e.bytes.items);
}

test "ESC y split across reads is Alt+Y before expire and Esc, y after; pasted ESC y and 0x1f stay text" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17\x19\x1b");
    try dec.feed(&h, "y");
    try t.expectEqualStrings("two", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b");
    try dec.expire(&h);
    try dec.feed(&h, "y");
    try t.expectEqualStrings("one y", h.e.bytes.items);
    try h.e.set(h.a, "");
    try dec.feed(&h, "\x19\x1b[200~a\x1byb\x1fc\x1b[201~");
    try t.expectEqualStrings("one aybc", h.e.bytes.items);
    try dec.feed(&h, "\x1f");
    try t.expectEqualStrings("one ", h.e.bytes.items);
}

test "legacy Shift+Tab ends a yank chain, even split across reads" {
    const t = std.testing;
    var h: Capture = .{ .a = t.allocator };
    defer h.e.deinit(h.a);
    var dec: Decoder = .{};
    try h.e.set(h.a, "one two");
    try dec.feed(&h, "\x17\x17");
    for ([_][]const []const u8{ &.{"\x1b[Z"}, &.{ "\x1b", "[", "Z" } }) |chunks| {
        try h.e.set(h.a, "");
        try dec.feed(&h, "\x19");
        for (chunks) |chunk| try dec.feed(&h, chunk);
        try dec.feed(&h, "\x1by");
        try t.expectEqualStrings("one ", h.e.bytes.items);
    }
}
