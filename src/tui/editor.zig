//! Composer and history. Paste placeholders are owned by one editor.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const image_input = @import("image_input.zig");
const A = std.mem.Allocator;
const mem = std.mem;

pub const Action = enum { none, submit, recall, cancel, exit, hint, complete, edit, page_up, page_down, home, end, thinking, card, too_long };

pub const Editor = struct {
    pub const exit_ms = 1500;
    pub const limit = 64 * 1024;
    pub const undo_depth = 64;
    pub const undo_budget = 1024 * 1024;
    pub const ring = 8;
    /// A paste of at least this many lines or bytes collapses into one placeholder.
    pub const fold_lines = 20;
    pub const fold_bytes = 2048;
    /// Placeholder slot i is the Plane 16 private-use codepoint U+100000 + i,
    /// whose UTF-8 always starts with 0xf4. Any other one becomes U+FFFD (`own`).
    const token_base: u21 = 0x100000;
    const token_slots = 256;
    const paste_budget = 1024 * 1024;
    /// Undo can bring back a deleted chip, so its image stays for the draft.
    const image_budget = 4 * m.Image.max_replay;
    /// What a chip counts beyond its placeholder: at least its label in any language.
    const chip_extra = 16;

    /// Edit kinds that may coalesce into the previous undo step.
    const Chain = enum { none, word, blank, yank };

    const Paste = struct { bytes: []u8, image: bool = false };

    pub const Search = struct {
        buf: [256]u8 = undefined,
        len: usize = 0,
        /// History index of the current match.
        at: ?usize = null,

        pub fn query(q: *const Search) []const u8 {
            return q.buf[0..q.len];
        }
    };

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
    /// Collapsed pastes and images by slot. Undo steps and the history draft may
    /// still refer to a deleted placeholder, so slots live until `clear`.
    pastes: std.ArrayList(Paste) = .empty,
    pasted_bytes: usize = 0,
    image_bytes: usize = 0,
    /// Goes up when another text replaces the draft.
    drafts: u32 = 0,
    /// The language of the image labels.
    lang: m.Language = .en,
    /// Bytes the placeholders in the draft add once expanded.
    extra: usize = 0,
    /// The bracketed paste being read; `endPaste` inserts it whole or not at all.
    paste: ?std.ArrayList(u8) = null,
    search: ?Search = null,

    pub fn deinit(e: *Editor, a: A) void {
        e.clear(a);
        if (e.paste) |*text| text.deinit(a);
        e.undo.deinit(a);
        e.pastes.deinit(a);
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
        e.drafts +%= 1;
        e.detach(a);
        e.forget(a);
        e.bytes.clearRetainingCapacity();
        e.cursor = 0;
        e.armed = null;
        for (e.kills.items) |*text| dropChips(a, text);
        for (e.pastes.items) |paste| a.free(paste.bytes);
        e.pastes.clearRetainingCapacity();
        e.pasted_bytes = 0;
        e.image_bytes = 0;
        e.extra = 0;
        e.search = null;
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

    /// Loads history entry `index`, stashing the draft so Down can return to it.
    fn jump(e: *Editor, a: A, index: usize) !void {
        if (e.draft == null) e.draft = .{ .text = try a.dupe(u8, e.bytes.items), .cursor = e.cursor, .index = e.history.items.len };
        errdefer e.detach(a);
        e.forget(a);
        try e.bytes.replaceRange(a, 0, e.bytes.items.len, e.history.items[index]);
        e.drafts +%= 1;
        e.draft.?.index = index;
        e.cursor = e.own(0, e.bytes.items.len);
        e.extra = 0;
        e.goal = null;
    }

    fn recall(e: *Editor, a: A, up: bool) !void {
        const d = e.draft orelse {
            if (up and e.history.items.len != 0) try e.jump(a, e.history.items.len - 1);
            return;
        };
        if (up) {
            if (d.index != 0) try e.jump(a, d.index - 1);
            return;
        }
        if (d.index + 1 < e.history.items.len) return e.jump(a, d.index + 1);
        e.forget(a);
        e.bytes.replaceRangeAssumeCapacity(0, e.bytes.items.len, d.text);
        e.drafts +%= 1;
        e.cursor = d.cursor;
        e.extra = e.extraIn(e.bytes.items);
        e.detach(a);
    }

    /// Whether history entry `i` contains the search query, ignoring ASCII case.
    pub fn hit(e: *const Editor, i: usize) bool {
        return std.ascii.findIgnoreCase(e.history.items[i], e.search.?.query()) != null;
    }

    /// The nearest match older (or newer) than history index `from`.
    pub fn seek(e: *const Editor, from: usize, older: bool) ?usize {
        var i = from;
        while (if (older) i > 0 else i + 1 < e.history.items.len) {
            i = if (older) i - 1 else i + 1;
            if (e.hit(i)) return i;
        }
        return null;
    }

    pub const Tally = struct { rank: usize = 0, total: usize = 0 };

    /// The current match's position among all matches, newest first.
    pub fn tally(e: *const Editor) Tally {
        const at = e.search.?.at orelse return .{};
        var r: Tally = .{};
        for (0..e.history.items.len) |i| if (e.hit(i)) {
            r.total += 1;
            if (i >= at) r.rank += 1;
        };
        return r;
    }

    /// Keys while searching history. Null means: take the match, then handle the key as usual.
    fn searchKey(e: *Editor, a: A, k: v.Key, pasted: bool, busy: bool) !?Action {
        const q = &e.search.?;
        const ctrl: v.Key.Modifiers = .{ .ctrl = true };
        if (!pasted) {
            if (k.codepoint == v.Key.enter and !k.mods.alt and !k.mods.shift) {
                if (q.at) |i| try e.jump(a, i);
                e.search = null;
                return .none;
            }
            const interrupt_key = k.matches('c', ctrl);
            if (k.codepoint == v.Key.escape or k.matches('g', ctrl) or interrupt_key) {
                e.search = null;
                return if (interrupt_key and busy) .cancel else .none;
            }
            const older = k.matches('r', ctrl) or k.matches(v.Key.up, .{});
            if (older or k.matches(v.Key.down, .{})) {
                if (q.at) |i| q.at = e.seek(i, older) orelse i;
                return .none;
            }
            if (k.matches(v.Key.backspace, .{})) {
                var it = v.unicode.graphemeIterator(q.query());
                var last: usize = 0;
                while (it.next()) |g| last = g.start;
                q.len = last;
                q.at = e.seek(e.history.items.len, true);
                return .none;
            }
        } else if (k.codepoint == v.Key.enter) return .none;
        if (!k.mods.ctrl and !k.mods.alt and !k.mods.super) {
            var b: [4]u8 = undefined;
            const plain = k.codepoint >= 32 and k.codepoint < token_base and (k.codepoint < 57344 or k.codepoint > 63743);
            const txt = k.text orelse if (plain) b[0 .. std.unicode.utf8Encode(k.codepoint, &b) catch return .none] else null;
            if (txt) |s| {
                if (!std.unicode.utf8ValidateSlice(s) or mem.findAny(u8, s, "\r\n\x1b\x00\xf4") != null) return .none;
                if (s.len > q.buf.len - q.len) return .none;
                @memcpy(q.buf[q.len..][0..s.len], s);
                q.len += s.len;
                q.at = e.seek(e.history.items.len, true);
                return .none;
            }
        }
        // A key with no editor binding would do nothing after loading the match.
        if (pasted or command(k) == null) return .none;
        if (q.at) |i| try e.jump(a, i);
        e.search = null;
        return null;
    }

    /// The paste slot of a live placeholder starting at `text[at]`.
    pub fn token(e: *const Editor, text: []const u8, at: usize) ?usize {
        if (at + 4 > text.len or text[at] != 0xf4) return null;
        const cp = std.unicode.utf8Decode(text[at..][0..4]) catch return null;
        const slot = cp - token_base;
        return if (slot < e.pastes.items.len) slot else null;
    }

    pub const Part = struct { text: []const u8, slot: ?usize };

    /// Splits text into plain runs and single placeholders.
    pub const Parts = struct {
        e: *const Editor,
        text: []const u8,
        i: usize = 0,

        pub fn next(p: *Parts) ?Part {
            const start = p.i;
            if (start == p.text.len) return null;
            var at = start;
            while (mem.findScalarPos(u8, p.text, at, 0xf4)) |j| : (at = j + 1) {
                const slot = p.e.token(p.text, j) orelse continue;
                p.i = if (j == start) j + 4 else j;
                return .{ .text = p.text[start..p.i], .slot = if (j == start) slot else null };
            }
            p.i = p.text.len;
            return .{ .text = p.text[start..], .slot = null };
        }
    };

    pub fn parts(e: *const Editor, text: []const u8) Parts {
        return .{ .e = e, .text = text };
    }

    /// `text`, a part of the draft, with each paste in full and each image as its
    /// label, or still a chip for the kill ring. The caller owns the result.
    fn expanded(e: *const Editor, a: A, text: []const u8, images_as: enum { label, chip }) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var it = e.parts(text);
        while (it.next()) |p| {
            const paste = e.pastes.items[
                p.slot orelse {
                    try out.appendSlice(a, p.text);
                    continue;
                }
            ];
            var buf: [32]u8 = undefined;
            try out.appendSlice(a, if (!paste.image) paste.bytes else if (images_as == .chip) p.text else e.label(&buf, p, e.lang));
        }
        return out.toOwnedSlice(a);
    }

    /// The images of the draft, borrowed, in the order of their chips.
    pub fn images(e: *const Editor, a: A) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(a);
        var it = e.parts(e.bytes.items);
        while (it.next()) |p| if (p.slot) |i| {
            if (e.pastes.items[i].image) try out.append(a, e.pastes.items[i].bytes);
        };
        return out.toOwnedSlice(a);
    }

    /// The chips in the draft before byte `end`.
    pub fn chips(e: *const Editor, end: usize) usize {
        var n: usize = 0;
        var it = e.parts(e.bytes.items[0..end]);
        while (it.next()) |p| if (p.slot) |i| {
            n += @intFromBool(e.pastes.items[i].image);
        };
        return n;
    }

    pub fn hasImage(e: *const Editor) bool {
        return e.extra != 0 and e.chips(e.bytes.items.len) != 0;
    }

    /// The kill ring outlives the images of the draft that ends.
    fn dropChips(a: A, text: *[]u8) void {
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text.*[i] == 0xf4) {
                i += 4;
                continue;
            }
            text.*[n] = text.*[i];
            n += 1;
            i += 1;
        }
        if (n == text.len) return;
        text.* = a.realloc(text.*, n) catch {
            @memset(text.*[n..], ' ');
            return;
        };
    }

    /// Enter runs the draft instead of sending it. A draft with a collapsed paste
    /// or an image does not count: the reader cannot see what would run.
    pub fn isCommand(e: *const Editor) bool {
        return e.search == null and e.extra == 0 and std.mem.startsWith(u8, e.bytes.items, "!");
    }

    pub fn tabCompletes(e: *const Editor) bool {
        return e.search == null and std.mem.startsWith(u8, e.bytes.items, "/");
    }

    /// The draft as sent, or null when it holds no placeholder.
    pub fn expand(e: *const Editor, a: A) !?[]u8 {
        if (e.extra == 0) return null;
        return try e.expanded(a, e.bytes.items, .label);
    }

    /// Bytes the placeholders in `text` add once expanded, at most; a paste is
    /// always longer than its placeholder.
    pub fn extraIn(e: *const Editor, text: []const u8) usize {
        var n: usize = 0;
        var it = e.parts(text);
        while (it.next()) |p| if (p.slot) |i| {
            const paste = e.pastes.items[i];
            n += if (paste.image) chip_extra else paste.bytes.len - 4;
        };
        return n;
    }

    /// Replaces Plane 16 characters in `bytes[start..end]` with U+FFFD so text
    /// from outside a paste never aliases a placeholder. Returns the new end.
    pub fn own(e: *Editor, start: usize, end: usize) usize {
        const b = e.bytes.items;
        if (mem.findScalar(u8, b[start..end], 0xf4) == null) return end;
        var w = start;
        var r = start;
        while (r < end) {
            if (b[r] == 0xf4 and r + 4 <= end) {
                @memcpy(b[w..][0..3], "\u{fffd}");
                w += 3;
                r += 4;
            } else {
                b[w] = b[r];
                w += 1;
                r += 1;
            }
        }
        e.bytes.replaceRangeAssumeCapacity(w, end - w, "");
        return w;
    }

    fn lines(text: []const u8) usize {
        if (text.len == 0) return 0;
        return mem.count(u8, text, "\n") + @intFromBool(text[text.len - 1] != '\n');
    }

    /// What the composer shows for `part`, a placeholder in the draft. Images
    /// count from 1 in the order they stand in it.
    pub fn label(e: *const Editor, buf: *[32]u8, part: Part, lang: m.Language) []const u8 {
        const paste = e.pastes.items[part.slot.?];
        if (paste.image) return image_input.label(buf, lang, 1 + e.chips(@intFromPtr(part.text.ptr) - @intFromPtr(e.bytes.items.ptr)));
        const text = paste.bytes;
        const n = lines(text);
        const words = &@import("i18n.zig").of(lang).chat;
        return (if (n > 1)
            std.fmt.bufPrint(buf, "[{s}{s}{d} {s}]", .{ words.pasted_lines, if (lang == .en) " " else "", n, words.lines })
        else
            std.fmt.bufPrint(buf, "[{s} {d} KiB]", .{ words.pasted, (text.len + 1023) / 1024 })) catch unreachable;
    }

    fn cells(e: *const Editor, glyph: []const u8) usize {
        var buf: [32]u8 = undefined;
        if (e.token(glyph, 0)) |slot| return @import("theme.zig").width(e.label(&buf, .{ .text = glyph, .slot = slot }, e.lang));
        return if (glyph[0] == '\t') 4 else v.gwidth.gwidth(glyph, .unicode); // as render_text draws it
    }

    /// Collects a bracketed paste, unless a history search takes its text.
    pub fn startPaste(e: *Editor) void {
        e.interrupt();
        if (e.search == null) e.paste = .empty;
    }

    pub fn dropPaste(e: *Editor, a: A) void {
        if (e.paste) |*text| text.deinit(a);
        e.paste = null;
    }

    /// Inserts `files` as chips in one step and takes their bytes over. False
    /// leaves both as they were: the draft cannot hold that many.
    pub fn attach(e: *Editor, a: A, files: []const []u8) !bool {
        var size: usize = 0;
        for (files) |bytes| size += bytes.len;
        if (e.pastes.items.len + files.len > token_slots or size > image_budget - e.image_bytes) return false;
        if (!e.fits(files.len * (5 + chip_extra), 0)) return false;
        try e.record(a, .none, .none);
        e.detach(a);
        try e.pastes.ensureUnusedCapacity(a, files.len);
        try e.bytes.ensureUnusedCapacity(a, files.len * 5);
        e.armed = null;
        for (files, 0..) |bytes, i| {
            if (i != 0) e.place(" ");
            var b: [4]u8 = undefined;
            _ = std.unicode.utf8Encode(token_base + @as(u21, @intCast(e.pastes.items.len)), &b) catch unreachable;
            e.pastes.appendAssumeCapacity(.{ .bytes = bytes, .image = true });
            e.place(&b);
        }
        e.image_bytes += size;
        e.extra += files.len * chip_extra;
        e.snap();
        return true;
    }

    fn place(e: *Editor, s: []const u8) void {
        e.bytes.insertSliceAssumeCapacity(e.cursor, s);
        e.cursor += s.len;
    }

    /// Inserts the paste in one step, a large one as a placeholder.
    pub fn endPaste(e: *Editor, a: A) !Action {
        var text = e.paste orelse return .none;
        e.paste = null;
        defer text.deinit(a);
        if (text.items.len == 0) return .none;
        e.armed = null;
        if (!e.fits(text.items.len, 0)) return .too_long;
        try e.record(a, .none, .none);
        e.detach(a);
        const start = e.cursor;
        try e.bytes.insertSlice(a, start, text.items);
        e.cursor = e.own(start, start + text.items.len);
        try e.fold(a, start);
        e.snap();
        return .none;
    }

    /// Replaces a large paste, from `start` to the cursor, with a placeholder.
    fn fold(e: *Editor, a: A, start: usize) !void {
        const text = e.bytes.items[start..e.cursor];
        if (lines(text) < fold_lines and text.len < fold_bytes) return;
        if (e.pastes.items.len == token_slots or e.pasted_bytes + text.len > paste_budget) return;
        try e.pastes.ensureUnusedCapacity(a, 1);
        e.pastes.appendAssumeCapacity(.{ .bytes = try a.dupe(u8, text) });
        e.pasted_bytes += text.len;
        e.extra += text.len - 4;
        var b: [4]u8 = undefined;
        _ = std.unicode.utf8Encode(token_base + @as(u21, @intCast(e.pastes.items.len - 1)), &b) catch unreachable;
        e.bytes.replaceRangeAssumeCapacity(start, text.len, &b);
        e.cursor = start + b.len;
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
            while (it.next()) |g| col += e.cells(g.bytes(prefix));
            e.goal = col;
        }
        e.cursor = if (up) lineStart(text[0 .. start - 1]) else end + 1;
        const line = mem.sliceTo(text[e.cursor..], '\n');
        var it = v.unicode.graphemeIterator(line);
        var left = e.goal.?;
        while (it.next()) |g| {
            const width = e.cells(g.bytes(line));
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
    pub fn before(e: *const Editor) v.unicode.Grapheme {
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

    // Typing coalesces per word (a blank joins the word before it).
    fn record(e: *Editor, a: A, prev: Chain, next: Chain) !void {
        defer e.chain = next;
        const joined = switch (next) {
            .word => prev == .word,
            .blank => prev == .word or prev == .blank,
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
        e.extra = e.extraIn(e.bytes.items);
        return .none;
    }

    fn kill(e: *Editor, a: A, start: usize, end: usize, prev: Chain) !Action {
        if (start != end) {
            if (e.kills.items.len == ring) a.free(e.kills.orderedRemove(0));
            try e.kills.ensureUnusedCapacity(a, 1);
            // The ring outlives the draft's pastes, so it keeps their text.
            e.kills.appendAssumeCapacity(try e.expanded(a, e.bytes.items[start..end], .chip));
        }
        return e.erase(a, start, end, prev);
    }

    fn erase(e: *Editor, a: A, start: usize, end: usize, prev: Chain) !Action {
        if (start != end) try e.record(a, prev, .none);
        e.detach(a);
        e.extra -= e.extraIn(e.bytes.items[start..end]);
        e.bytes.replaceRangeAssumeCapacity(start, end - start, "");
        e.cursor = start;
        e.snap();
        return .none;
    }

    fn fits(e: *const Editor, add: usize, remove: usize) bool {
        return add -| remove <= limit -| (e.bytes.items.len + e.extra);
    }

    pub fn insert(e: *Editor, a: A, s: []const u8) !Action {
        if (!e.fits(s.len, 0)) return .too_long;
        e.detach(a);
        try e.bytes.insertSlice(a, e.cursor, s);
        e.cursor = e.own(e.cursor, e.cursor + s.len);
        e.snap();
        return .none;
    }

    /// Replaces `bytes[start..end]`, which holds no chip, in one undo step.
    pub fn replace(e: *Editor, a: A, start: usize, end: usize, s: []const u8) !Action {
        if (!e.fits(s.len, end - start)) return .too_long;
        try e.record(a, .none, .none);
        e.detach(a);
        try e.bytes.replaceRange(a, start, end - start, s);
        e.cursor = e.own(start, start + s.len);
        e.snap();
        return .none;
    }

    fn typed(e: *Editor, a: A, s: []const u8, prev: Chain, next: Chain) !Action {
        if (!e.fits(s.len, 0)) return .too_long;
        try e.record(a, prev, next);
        return e.insert(a, s);
    }

    fn kind(s: []const u8) Chain {
        return if (m.isBlank(s)) .blank else .word;
    }

    /// Puts the kill `index` steps back in place of the last yank, chips included.
    fn pull(e: *Editor, a: A, index: usize) !Action {
        const y = &e.yank;
        const s = e.kills.items[e.kills.items.len - 1 - index];
        const added = e.extraIn(s);
        const removed = e.extraIn(e.bytes.items[y.start..][0..y.len]);
        if (!e.fits(s.len + added, y.len + removed)) return .too_long;
        try e.bytes.replaceRange(a, y.start, y.len, s);
        e.extra = e.extra + added - removed;
        e.cursor = y.start + s.len;
        e.snap();
        y.* = .{ .start = y.start, .len = s.len, .index = index };
        return .none;
    }

    /// Replaces the draft with `text`, made from what `expand` gave, in one undo
    /// step. An image stays a chip where its label first stands, and goes if the
    /// label is gone. False leaves the draft as it was: the text is too long.
    pub fn rewrite(e: *Editor, a: A, text: []const u8) !bool {
        var size = text.len;
        var old = e.parts(e.bytes.items);
        var seen: usize = 0;
        while (old.next()) |p| if (p.slot) |i| if (e.pastes.items[i].image) {
            seen += 1;
            var buf: [32]u8 = undefined;
            const was = image_input.label(&buf, e.lang, seen);
            if (mem.find(u8, text, was) != null) size = size - was.len + p.text.len + chip_extra;
        };
        if (size > limit) return false;
        try e.record(a, .none, .none);
        e.detach(a);
        try e.bytes.replaceRange(a, 0, e.bytes.items.len, text);
        e.drafts +%= 1;
        _ = e.own(0, e.bytes.items.len);
        var it = e.parts(e.undo.getLast().text);
        var n: usize = 0;
        while (it.next()) |p| if (p.slot) |i| if (e.pastes.items[i].image) {
            n += 1;
            var buf: [32]u8 = undefined;
            const was = image_input.label(&buf, e.lang, n);
            if (mem.find(u8, e.bytes.items, was)) |at| e.bytes.replaceRangeAssumeCapacity(at, was.len, p.text);
        };
        e.extra = e.extraIn(e.bytes.items);
        e.cursor = e.bytes.items.len;
        return true;
    }

    pub fn set(e: *Editor, a: A, s: []const u8) !void {
        e.clear(a);
        _ = try e.insert(a, s);
    }

    /// An editor command bound to a key; text input is not a command.
    const Command = enum { recall, vertical, enter, interrupt, undo, yank, yank_pop, search, edit, thinking, card, kill_start, kill_end, kill_word, word_back, word_forward, home, end, escape, page_up, page_down, tab, left, backspace, right, delete };

    /// The command `press` runs for an unpasted key, or null when the key types text or does nothing.
    fn command(k: v.Key) ?Command {
        const ctrl: v.Key.Modifiers = .{ .ctrl = true };
        const alt: v.Key.Modifiers = .{ .alt = true };
        if (k.matchExact(v.Key.up, alt)) return .recall;
        if (k.codepoint == v.Key.up or k.codepoint == v.Key.down) return .vertical;
        if (k.codepoint == v.Key.enter) return .enter;
        if (k.matches('c', ctrl)) return .interrupt;
        if (k.matches('_', ctrl) or k.matches('/', ctrl) or k.matches('7', ctrl)) return .undo;
        if (k.matches('y', ctrl)) return .yank;
        if (k.matches('y', alt)) return .yank_pop;
        if (k.matches('r', ctrl)) return .search;
        if (k.matches('g', ctrl)) return .edit;
        if (k.matches('t', ctrl)) return .thinking;
        if (k.matches('o', ctrl)) return .card;
        if (k.matches('u', ctrl)) return .kill_start;
        if (k.matches('k', ctrl)) return .kill_end;
        if (k.matches('w', ctrl) or k.matches(v.Key.backspace, alt)) return .kill_word;
        if (k.matches('b', alt) or k.matches(v.Key.left, alt) or k.matches(v.Key.left, ctrl)) return .word_back;
        if (k.matches('f', alt) or k.matches(v.Key.right, alt) or k.matches(v.Key.right, ctrl)) return .word_forward;
        if (k.codepoint == v.Key.home or k.matches('a', ctrl)) return .home;
        if (k.codepoint == v.Key.end or k.matches('e', ctrl)) return .end;
        return switch (k.codepoint) {
            v.Key.escape => .escape,
            v.Key.page_up => .page_up,
            v.Key.page_down => .page_down,
            v.Key.tab => .tab,
            v.Key.left => .left,
            v.Key.backspace => .backspace,
            v.Key.right => .right,
            v.Key.delete => .delete,
            else => null,
        };
    }

    pub fn exitWait(e: *const Editor, now: i64) i32 {
        const elapsed = now - (e.armed orelse return 0);
        return if (elapsed < 0 or elapsed > exit_ms) 0 else @intCast(exit_ms + 1 - elapsed);
    }

    pub fn press(e: *Editor, a: A, k: v.Key, pasted: bool, busy: bool, now: i64) !Action {
        const prev = e.chain;
        e.chain = .none;
        if (e.search != null) if (try e.searchKey(a, k, pasted, busy)) |action| return action;
        if (pasted) {
            // One byte past the limit is enough for `endPaste` to refuse it.
            if (e.paste) |*text| if (text.items.len <= limit) try text.appendSlice(a, if (k.codepoint == v.Key.enter) "\n" else k.text orelse "");
            return .none;
        }
        const cmd = command(k);
        if (cmd == .recall) return .recall;
        if (cmd == .vertical) {
            e.armed = null;
            try e.vertical(a, k.codepoint == v.Key.up);
            return .none;
        }
        e.goal = null;
        if (k.codepoint == v.Key.enter) {
            e.armed = null;
            if (k.mods.alt or k.mods.shift) return e.typed(a, "\n", prev, .none);
            if (e.bytes.items.len + e.extra > limit) return .too_long;
            return if (m.isBlank(e.bytes.items)) .none else .submit;
        }
        if (cmd == .interrupt) {
            if (busy) {
                e.armed = null;
                return .cancel;
            }
            if (e.bytes.items.len != 0) {
                e.clear(a);
                return .none;
            }
            if (e.exitWait(now) != 0) return .exit;
            e.armed = now;
            return .hint;
        }
        e.armed = null;
        const text = e.bytes.items;
        if (cmd) |c| switch (c) {
            .recall, .vertical, .enter, .interrupt => unreachable,
            .undo => return e.revert(a),
            .yank => {
                const s = e.kills.getLastOrNull() orelse return .none;
                if (!e.fits(s.len + e.extraIn(s), 0)) return .too_long;
                try e.record(a, prev, .yank);
                e.detach(a);
                e.yank = .{ .start = e.cursor };
                return e.pull(a, 0);
            },
            // Alt+Y swaps the text of the last yank for the next older kill.
            .yank_pop => {
                if (prev != .yank) return .none;
                e.chain = .yank;
                return e.pull(a, (e.yank.index + 1) % e.kills.items.len);
            },
            .search => {
                e.search = .{};
                e.search.?.at = e.seek(e.history.items.len, true);
                return .none;
            },
            .edit => return .edit,
            .thinking => return .thinking,
            .card => return .card,
            .kill_start => return e.kill(a, lineStart(text[0..e.cursor]), e.cursor, prev),
            .kill_end => return e.kill(a, e.cursor, lineEnd(text, e.cursor), prev),
            .kill_word => return e.kill(a, e.word(false), e.cursor, prev),
            .word_back, .word_forward => {
                e.cursor = e.word(c == .word_forward);
                return .none;
            },
            .home, .end => {
                if (text.len == 0 and k.codepoint == v.Key.home) return .home;
                if (text.len == 0 and k.codepoint == v.Key.end) return .end;
                e.cursor = if (c == .home) lineStart(text[0..e.cursor]) else lineEnd(text, e.cursor);
                return .none;
            },
            .escape => return if (busy) .cancel else .none,
            .page_up => return .page_up,
            .page_down => return .page_down,
            .tab => {
                e.detach(a);
                return .complete;
            },
            .left, .backspace => {
                const start = if (e.cursor == 0) 0 else e.before().start;
                if (c == .backspace) return e.erase(a, start, e.cursor, prev);
                e.cursor = start;
                return .none;
            },
            .right, .delete => {
                var it = v.unicode.graphemeIterator(text[e.cursor..]);
                const end = if (it.next()) |g| e.cursor + g.len else e.cursor;
                if (c == .delete) return e.erase(a, e.cursor, end, prev);
                e.cursor = end;
                return .none;
            },
        };
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
        if (k.text) |txt| {
            if (!std.unicode.utf8ValidateSlice(txt) or mem.findAny(u8, txt, "\r\n\x1b\x00") != null) return .none;
            return e.typed(a, txt, prev, kind(txt));
        }
        if (k.codepoint >= 32 and (k.codepoint < 57344 or k.codepoint > 63743)) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(k.codepoint, &b) catch return .none;
            return e.typed(a, b[0..n], prev, kind(b[0..n]));
        }
        return .none;
    }
};
