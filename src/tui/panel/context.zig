//! /context: the committed context rows ranked by size, largest first, so a
//! person (and the model, which reads the same file) sees at a glance what
//! fills the context and what to trim. A read-only snapshot of the committed
//! head; `Enter` opens one row in full and `i` the raw file under the full
//! ledger, both through the overlay's text view. Everything draws through
//! ui.zig.

const std = @import("std");
const ListCursor = @import("../list_cursor.zig");
const v = @import("vaxis");
const m = @import("hanu_model");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const Doc = @import("../render_text.zig");
const cells = @import("../cells.zig");
const report = @import("report.zig");
const A = std.mem.Allocator;
const mem = std.mem;
const Context = @This();

pub const Kind = enum {
    user,
    /// Assistant text without tool calls.
    answer,
    /// An assistant row with tool calls, with or without text.
    call,
    bash,
    note,
    bg,

    fn of(row: m.context.Row) Kind {
        return switch (row.kind) {
            .user => .user,
            .assistant => if (row.tool_calls != null and row.tool_calls.?.len != 0) .call else .answer,
            .tool_output => .bash,
            .note => .note,
            .background_result => .bg,
        };
    }
};

pub const Row = struct {
    /// Position in the file, from 0.
    index: usize,
    /// The user turn the row belongs to, from 1; 0 before the first user row.
    turn: usize,
    kind: Kind,
    /// The row's bytes in the file, its newline included.
    bytes: usize,
    /// One line with every control byte and escape sequence removed.
    preview: []const u8,
    /// The row's whole content, for the row view.
    full: []const u8,
};

pub const Open = enum { list, row, raw };

arena: std.heap.ArenaAllocator,
/// The rows in file order, and the file order of the rows ranked by size.
rows: []const Row = &.{},
ranked_order: []const usize = &.{},
/// The committed file, for `y` and the raw view.
file: []const u8 = "",
/// Distinct opaque blobs the rows refer to.
blobs: usize = 0,
lang: m.Language = .en,
/// Column widths the rows fix, measured once.
widths: Widths = .{},
/// Header facts, flush right: input share, file fill, soft share.
facts: []const []const u8 = &.{},
/// The full input share for wide windows.
facts_wide: []const []const u8 = &.{},
/// Every other number, on one dim line above the footer; a narrow window
/// keeps the first ones that fit.
line: []const []const u8 = &.{},
/// The full ledger, shown above the raw file behind `i`; the overlay sets it.
ledger: []const u8 = "",
/// A projection whose user counts differ from the lineage's.
differs: bool = false,
ranked: bool = true,
/// The selected row, by file index, so `r` keeps it.
current: usize = 0,
/// The first list row painted, and the rows the last paint had room for.
list: ListCursor = .{},
open: Open = .list,

pub fn deinit(c: *Context) void {
    c.arena.deinit();
}

/// Everything the ledger says beyond the rows.
pub const Facts = struct {
    budget: m.Budget = .{},
    head: m.NodeId = .root,
    shell: m.ShellSnapshot = .{ .cwd = "/" },
    wire: []const u8 = "",
    lang: m.Language = .en,
};

pub fn init(gpa: A, bytes: []const u8, facts: Facts) !Context {
    var c: Context = .{ .arena = .init(gpa), .lang = facts.lang };
    errdefer c.deinit();
    const a = c.arena.allocator();
    c.file = try a.dupe(u8, bytes);
    const parsed = try parse(a, c.file, facts.lang);
    c.rows = parsed.rows;
    c.blobs = parsed.blobs;
    c.ranked_order = try rank(a, c.rows);
    c.widths = try .of(c.rows);
    try c.describe(a, facts);
    if (c.rows.len != 0) c.current = c.ranked_order[0];
    return c;
}

/// The file order of `rows`, largest first; equal sizes keep file order.
pub fn rank(a: A, rows: []const Row) ![]const usize {
    const order = try a.alloc(usize, rows.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, rows, larger);
    return order;
}

fn larger(rows: []const Row, l: usize, r: usize) bool {
    return rows[l].bytes > rows[r].bytes or (rows[l].bytes == rows[r].bytes and l < r);
}

pub const Parsed = struct { rows: []const Row, blobs: usize };

/// The rows of a context file in file order, and the distinct opaque blobs
/// they refer to.
pub fn parse(a: A, bytes: []const u8, lang: m.Language) !Parsed {
    var list: std.ArrayList(Row) = .empty;
    var blobs: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    var turn: usize = 0;
    var rest = bytes;
    while (rest.len != 0) {
        const end = mem.findScalar(u8, rest, '\n');
        const line = rest[0 .. end orelse rest.len];
        const size = if (end) |e| e + 1 else rest.len;
        rest = rest[size..];
        if (line.len == 0) continue;
        const raw = try std.json.parseFromSliceLeaky(m.context.Row, a, line, .{});
        for (raw.refs()) |ref| try blobs.put(a, (try m.BlobHash.parse(ref)).digest, {});
        if (raw.kind == .user) turn += 1;
        const full = try content(a, raw, lang);
        try list.append(a, .{
            .index = list.items.len,
            .turn = turn,
            .kind = .of(raw),
            .bytes = size,
            .preview = try preview(a, full),
            .full = full,
        });
    }
    return .{ .rows = list.items, .blobs = blobs.count() };
}

fn content(a: A, row: m.context.Row, lang: m.Language) ![]const u8 {
    const words = &@import("../i18n.zig").of(lang).viewer.ledger;
    return switch (row.kind) {
        .user, .note => row.text orelse "",
        .tool_output => row.output orelse "",
        .background_result => a.print("{s} {s}", .{ words.background, row.id orelse "" }),
        .assistant => {
            // The commands first: a `call` row is known by what it runs.
            var out: std.ArrayList(u8) = .empty;
            for (row.tool_calls orelse &.{}) |call| {
                if (out.items.len != 0) try out.append(a, '\n');
                try out.print(a, "$ {s}", .{call.args.command});
            }
            if (row.text) |text| {
                if (out.items.len != 0) try out.append(a, '\n');
                try out.appendSlice(a, text);
            }
            const blobs = row.refs().len;
            if (blobs != 0) try out.print(a, "{s}[{d} {s}]", .{ if (out.items.len != 0) "\n" else "", blobs, if (blobs == 1) words.blob else words.blobs });
            return out.items;
        },
    };
}

/// The start of `text` on one line: escape sequences and control bytes
/// removed, line breaks and runs of blanks folded into one space.
pub fn preview(a: A, text: []const u8) ![]const u8 {
    var cut = @min(text.len, 512);
    while (cut < text.len and cut > 0 and text[cut] & 0xc0 == 0x80) cut -= 1;
    var d: Doc = .{};
    try d.replace(a, text[0..cut]);
    var out: std.ArrayList(u8) = .empty;
    var blank = true;
    for (d.text.items) |b| {
        const space = b == ' ' or b == '\n' or b == '\t' or b == '\r' or b < 0x20 or b == 0x7f;
        if (space) {
            if (!blank) try out.append(a, ' ');
            blank = true;
        } else {
            try out.append(a, b);
            blank = false;
        }
    }
    return mem.trimEnd(u8, out.items, " ");
}

/// `part` as a share of `whole`: the file's fill in the header and the
/// ledger, and each row's share of the file.
pub fn percent(a: A, part: usize, whole: usize) ![]const u8 {
    if (part == 0) return "0%";
    if (whole == 0) return "?";
    const pct = part * 100 / whole;
    return if (pct == 0) "<1%" else a.print("{d}%", .{pct});
}

fn describe(c: *Context, a: A, f: Facts) !void {
    const b = f.budget;
    const words = &@import("../i18n.zig").of(f.lang).viewer.ledger;
    const in = if (b.last_in) |n| try cells.tokens(a, n) else "?";
    const cap = if (b.capacity != 0) try cells.tokens(a, b.capacity) else "?";
    const stale = try a.print("{s} {s}", .{ words.ctx, words.pre_edit });
    const share: []const u8, const wide: []const u8 = if (b.last_stale) .{ stale, stale } else if (b.inputPercent()) |pct| .{
        try a.print("{s} ~{d}%", .{ words.ctx, pct }),
        try a.print("{s} ~{d}% · {s}/{s}", .{ words.ctx, pct, in, cap }),
    } else blk: {
        const text = try a.print("{s} {s}/{s}", .{ words.ctx, in, cap });
        break :blk .{ text, text };
    };
    const file = try a.print("{s} {s} ({s})", .{ words.file, try cells.bytes(a, b.file.bytes), try percent(a, b.file.bytes, b.file.limit) });
    const soft: ?[]const u8 = if (b.soft_budget == 0) null else if (b.softPercent()) |pct|
        try a.print("{s} {d}%", .{ words.soft, pct })
    else
        try a.print("{s} {s}", .{ words.soft, if (b.last_stale) words.pre_edit else "?" });
    const narrow: []const []const u8 = if (soft) |s| &.{ share, file, s } else &.{ share, file };
    c.facts = try a.dupe([]const u8, narrow);
    const full: []const []const u8 = if (soft) |s| &.{ wide, file, s } else &.{ wide, file };
    c.facts_wide = try a.dupe([]const u8, full);
    c.differs = b.file.users != b.lineage_users;

    // The line leads with what changes each turn; the head, the wire and
    // the exact figures are in the full ledger behind `i`.
    const u = b.usage;
    var parts: std.ArrayList([]const u8) = .empty;
    if (c.differs) try parts.append(a, try a.print("{s} {d}/{d}", .{ words.users_differ, b.file.users, b.lineage_users }));
    try parts.append(a, try a.print("{s} {d}", .{ words.turn, u.turn }));
    try parts.append(a, if (u.cost_microusd) |micro|
        try report.dollars(a, micro, u.cost_estimated)
    else
        try a.print("{s} {s}", .{ words.cost, try report.dollars(a, null, false) }));
    try parts.append(a, try a.print("Σ {s} {s} {s} {s} {s} {s}", .{ words.in, try cells.tokens(a, u.input), words.cached, try cells.tokens(a, u.cached), words.out, try cells.tokens(a, u.output) }));
    const cached = if (b.last_stale) "?" else if (b.last_cached) |n| (if (n == 0) "0*" else try cells.tokens(a, n)) else "?";
    const out = if (b.last_out) |n| try cells.tokens(a, n) else "?";
    try parts.append(a, try a.print("{s} {s} {s} {s}", .{ words.last_cached, cached, words.out, out }));
    if (b.context_edits != 0) try parts.append(a, try a.print("{s} {d}", .{ words.edited, b.context_edits }));
    try parts.append(a, try a.print("{d} {s}", .{ c.blobs, if (c.blobs == 1) words.blob else words.blobs }));
    try parts.append(a, try a.print("{s} {s}", .{ words.cwd, try Doc.single(a, f.shell.cwd) }));
    try parts.append(a, try a.print("{s} {d}", .{ words.env, f.shell.env_delta.len }));
    c.line = parts.items;
}

/// The file index of list position `pos`.
fn at(c: *const Context, pos: usize) usize {
    return if (c.ranked) c.ranked_order[pos] else pos;
}

/// The list position of the selected row.
pub fn selected(c: *const Context) usize {
    if (!c.ranked) return c.current;
    return mem.findScalar(usize, c.ranked_order, c.current) orelse 0;
}

/// The selected row, if there is one.
pub fn chosen(c: *const Context) ?*const Row {
    return if (c.current < c.rows.len) &c.rows[c.current] else null;
}

fn pick(c: *Context, pos: usize) void {
    if (c.rows.len == 0) return;
    c.current = c.at(@min(pos, c.rows.len - 1));
    c.list.reveal = true;
}

pub const Action = enum { none, close, open, raw, copy };

pub fn key(c: *Context, k: v.Key) Action {
    if (k.codepoint == v.Key.escape or k.matches('q', .{})) return .close;
    if (k.matches('y', .{})) return .copy;
    if (k.matches('i', .{})) return .raw;
    if (k.matches('r', .{})) {
        c.ranked = !c.ranked;
        c.list.reveal = true;
        return .none;
    }
    if (ListCursor.delta(k.codepoint, c.list.page)) |by| c.pick(ListCursor.move(c.selected(), by));
    switch (k.codepoint) {
        v.Key.home => c.pick(0),
        v.Key.end => c.pick(c.rows.len -| 1),
        v.Key.enter => if (c.rows.len != 0) return .open,
        else => {},
    }
    return .none;
}

/// A row is heavy when it alone holds a tenth of a file of some size.
fn heavy(r: Row, total: usize) bool {
    return r.bytes >= 4096 and r.bytes * 10 >= total;
}

/// The widths the rows fix: rank digits, the widest turn and size.
const Widths = struct {
    num: u16 = 1,
    turn: u16 = 2,
    size: u16 = 3,

    fn of(rows: []const Row) !Widths {
        var w: Widths = .{ .num = digits(rows.len) };
        var turns: usize = 0;
        for (rows) |r| {
            turns = @max(turns, r.turn);
            // A larger size can print narrower ("1.0 MiB" after "1000.0 KiB").
            var buf: [32]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buf);
            w.size = @max(w.size, theme.width(try cells.bytes(fixed.allocator(), r.bytes)));
        }
        w.turn = 1 + digits(turns);
        return w;
    }

    fn digits(n: usize) u16 {
        var d: u16 = 1;
        var x = n;
        while (x >= 10) : (x /= 10) d += 1;
        return d;
    }
};

/// Column positions shared by every row: number, kind, turn and preview from
/// the left; the bar, size and share flush right, the shares ending at the
/// panel's right margin, where the footer's `esc` does. As the window narrows, whole columns drop in a
/// fixed order, so no two ever overlap: the bar, the preview, the turn, the
/// share, the kind, then the size.
const Cols = struct {
    num: u16 = kit.item_x,
    num_w: u16,
    kind: ?u16 = null,
    turn: ?u16 = null,
    turn_w: u16,
    preview: ?u16 = null,
    preview_w: u16 = 0,
    bar: ?u16 = null,
    size: ?u16 = null,
    size_w: u16,
    /// The right edge of the shares, when shown.
    share: ?u16 = null,

    const gap = 2;
    const bar_w = 8;
    const share_w = 4; // "100%"
    const kind_w = 6; // "answer"
    const preview_min = 16;

    const Drop = enum { bar, preview, turn, share, kind, size };

    fn of(width: u16, w: Widths) Cols {
        var show: std.EnumSet(Drop) = .full;
        var drops = std.enums.values(Drop);
        while (need(show, w) > width and drops.len != 0) : (drops = drops[1..]) show.remove(drops[0]);
        var c: Cols = .{ .num_w = w.num, .turn_w = w.turn, .size_w = w.size };
        var left = c.num + c.num_w;
        if (show.contains(.kind)) {
            c.kind = left + gap;
            left = c.kind.? + kind_w;
        }
        if (show.contains(.turn)) {
            c.turn = left + gap;
            left = c.turn.? + c.turn_w;
        }
        var right = width;
        if (show.contains(.share)) {
            c.share = right;
            right -= share_w + gap;
        }
        if (show.contains(.size)) {
            c.size = right - c.size_w;
            right = c.size.? - gap;
        }
        if (show.contains(.bar)) {
            c.bar = right - bar_w;
            right = c.bar.? - gap;
        }
        if (show.contains(.preview)) {
            c.preview = left + gap;
            c.preview_w = right - c.preview.?;
        }
        return c;
    }

    /// The columns `show` takes, gaps included.
    fn need(show: std.EnumSet(Drop), w: Widths) usize {
        var n: usize = kit.item_x + w.num;
        if (show.contains(.kind)) n += gap + kind_w;
        if (show.contains(.turn)) n += gap + w.turn;
        if (show.contains(.preview)) n += gap + preview_min;
        if (show.contains(.bar)) n += gap + bar_w;
        if (show.contains(.size)) n += gap + w.size;
        if (show.contains(.share)) n += gap + share_w;
        return n;
    }
};

/// One row: number, kind, turn, preview, bar, size, share.
fn paintRow(c: *const Context, pal: *const theme.Palette, a: A, w: v.Window, y: u16, cols: Cols, r: Row, number: usize, bg: v.Color, active: bool) !void {
    const total = c.file.len;
    const big = heavy(r, total);
    const num = try a.print("{d}", .{number + 1});
    _ = pal.write(w, y, cols.num + cols.num_w -| theme.width(num), num, .{ .fg = pal.muted, .bg = bg });
    if (cols.kind) |x| _ = pal.write(w, y, x, c.kindName(r.kind), .{ .fg = if (big) pal.warning else pal.text, .bg = bg, .bold = big });
    if (cols.turn) |x| if (r.turn != 0) {
        _ = pal.write(w, y, x, try a.print("t{d}", .{r.turn}), .{ .fg = pal.muted, .bg = bg });
    };
    if (cols.preview) |x| {
        _ = pal.write(theme.strip(w, 0, x + cols.preview_w), y, x, r.preview, .{ .fg = if (active) pal.text else pal.subtle, .bg = bg });
    }
    if (cols.bar) |x| _ = kit.progress(pal, w, y, x, r.bytes, total, Cols.bar_w, bg);
    if (cols.size) |x| {
        const size = try cells.bytes(a, r.bytes);
        _ = pal.write(w, y, x + cols.size_w -| theme.width(size), size, .{ .fg = if (big) pal.warning else pal.text, .bg = bg, .bold = big });
    }
    if (cols.share) |end| {
        const share = try percent(a, r.bytes, total);
        _ = pal.write(w, y, end -| theme.width(share), share, .{ .fg = pal.muted, .bg = bg });
    }
}

/// Paint the list. `feedback`, when set, takes the footer.
pub fn render(c: *Context, a: A, win: v.Window, pal: *const theme.Palette, ui: *const @import("../view.zig")) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    const words = &@import("../i18n.zig").of(ui.lang).viewer;
    if (win.height > 1) kit.panelHeader(pal, win, 0, words.context_title, if (win.width >= 100) c.facts_wide else c.facts);
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(@as(u16, if (win.height >= 4) 2 else 1), footer);
    // The ledger line needs a list row left above it.
    const ledger = win.height >= 6;
    const bottom = if (ledger) footer - 1 else footer;
    c.list.page = @max(1, bottom -| top);
    const pos = c.selected();
    c.list.fit(c.rows.len, pos, pos + 1);
    const body = kit.panel(win);
    const cols: Cols = .of(body.width, c.widths);
    if (c.rows.len == 0 and top < bottom) _ = kit.dim(pal, body, top, kit.item_x, words.empty);
    for (c.list.top..c.rows.len) |p| {
        const y = c.list.at(p, top) orelse break;
        if (y >= bottom) break;
        const active = p == pos;
        const bg = kit.listRow(pal, body, y, active, .default);
        if (ui.ui.hits) |hits| hits.item(body, y, active, .{ .id = c.at(p) });
        try c.paintRow(pal, a, body, y, cols, c.rows[c.at(p)], p, bg, active);
    }
    if (ledger) {
        var x = kit.lead(win.width);
        if (c.differs) {
            const mk = kit.mark(pal, .unknown);
            x = pal.write(body, footer - 1, x, mk.glyph, .{ .fg = mk.color }) + 1;
        }
        for (c.line, 0..) |part, i| {
            const gap: u16 = if (i == 0) 0 else theme.width(kit.glyph.sep);
            if (x + gap + theme.width(part) > body.width) break;
            if (i != 0) x = kit.separator(pal, body, footer - 1, x, .default);
            x = kit.dim(pal, body, footer - 1, x, part);
        }
    }
    if (footer == win.height) return;
    var f = kit.Footer.init(pal, win, footer, ui.ui.hits, 'q', words.close);
    if (ui.feedback.items.len != 0) return @import("text_viewer.zig").message(a, &f, ui.feedback.items);
    f.target = .{ .id = c.current };
    if (c.chosen() != null) f.key(v.Key.enter, words.open);
    f.key('r', if (c.ranked) words.file_order else words.by_size);
    f.key('i', words.raw);
    f.key('y', words.copy);
    f.navigation();
}

fn kindName(c: *const Context, kind: Kind) []const u8 {
    return @import("../i18n.zig").of(c.lang).viewer.ledger.kinds[@backingInt(kind)];
}

/// The row view's header facts: kind, turn, row and size.
pub fn rowFacts(c: *const Context, a: A) ![]const u8 {
    const r = c.chosen() orelse return "";
    const turn = if (r.turn != 0) try a.print("t{d} · ", .{r.turn}) else "";
    return a.print("{s} · {s}#{d} · {s} ({s})", .{ c.kindName(r.kind), turn, r.index + 1, try cells.bytes(a, r.bytes), try percent(a, r.bytes, c.file.len) });
}

test "context rows: kind words, tool calls as call with the command first, turns, sizes with the newline, previews on one clean line" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const file =
        \\{"kind":"note","text":"keep\ttabs   out"}
        \\{"kind":"user","text":"\u001b]2;title\u0007fix\r\n\n the bug"}
        \\{"kind":"assistant","text":"Looking.","tool_calls":[{"call_id":"c1","name":"bash","args":{"command":"zig build","timeout_s":60}}]}
        \\{"kind":"tool_output","call_id":"c1","output":"\u001b[31mred\u001b[0m line\nnext"}
        \\{"kind":"background_result","id":"bg-1-1-1"}
        \\{"kind":"user","text":"again"}
        \\{"kind":"assistant","tool_calls":[{"call_id":"c2","name":"bash","args":{"command":"ls","timeout_s":60}}]}
        \\{"kind":"tool_output","call_id":"c2","output":""}
        \\{"kind":"assistant","text":"Done."}
    ;
    const rows = (try parse(a, file, .en)).rows;
    try t.expectEqual(9, rows.len);
    const kinds = [_]Kind{ .note, .user, .call, .bash, .bg, .user, .call, .bash, .answer };
    const turns = [_]usize{ 0, 1, 1, 1, 1, 2, 2, 2, 2 };
    var it = mem.splitScalar(u8, file, '\n');
    for (rows, kinds, turns, 0..) |r, kind, turn, i| {
        try t.expectEqual(kind, r.kind);
        try t.expectEqual(turn, r.turn);
        try t.expectEqual(i, r.index);
        const line = it.next().?;
        try t.expectEqual(line.len + @intFromBool(i != 8), r.bytes);
        try t.expect(mem.findAny(u8, r.preview, "\x1b\x07\t\r\n") == null);
    }
    try t.expectEqualStrings("keep tabs out", rows[0].preview);
    try t.expectEqualStrings("fix the bug", rows[1].preview);
    try t.expectEqualStrings("$ zig build Looking.", rows[2].preview);
    try t.expectEqualStrings("$ zig build\nLooking.", rows[2].full);
    try t.expectEqualStrings("red line next", rows[3].preview);
    try t.expectEqualStrings("background result bg-1-1-1", rows[4].preview);
    try t.expectEqualStrings("$ ls", rows[6].preview);
    try t.expectEqualStrings("", rows[7].preview);
    try t.expectEqualStrings("Done.", rows[8].preview);
    // A long preview stops at a character boundary.
    const long = try a.alloc(u8, 3 * 300);
    for (0..300) |i| @memcpy(long[i * 3 ..][0..3], "界");
    const cut = try preview(a, long);
    try t.expect(std.unicode.utf8ValidateSlice(cut) and cut.len <= 512 and cut.len % 3 == 0);
}

test "context keys: ranked by default, r keeps the selected row, selection clamps at both ends" {
    const t = std.testing;
    const file =
        \\{"kind":"user","text":"a"}
        \\{"kind":"assistant","text":"a much longer answer than the rest"}
        \\{"kind":"note","text":"b"}
    ;
    var c = try Context.init(t.allocator, file, .{});
    defer c.deinit();
    try t.expectEqualSlices(usize, &.{ 1, 0, 2 }, c.ranked_order);
    try t.expectEqual(1, c.current);
    try t.expectEqual(Action.none, c.key(.{ .codepoint = v.Key.down }));
    try t.expectEqual(0, c.current);
    try t.expectEqual(1, c.selected());
    try t.expectEqual(Action.none, c.key(.{ .codepoint = 'r' }));
    try t.expect(!c.ranked);
    try t.expectEqual(0, c.current);
    try t.expectEqual(0, c.selected());
    _ = c.key(.{ .codepoint = v.Key.up });
    try t.expectEqual(0, c.current);
    _ = c.key(.{ .codepoint = v.Key.end });
    _ = c.key(.{ .codepoint = v.Key.down });
    try t.expectEqual(2, c.current);
    _ = c.key(.{ .codepoint = 'r' });
    try t.expectEqual(2, c.selected());
    try t.expectEqual(Action.open, c.key(.{ .codepoint = v.Key.enter }));
    try t.expectEqual(Action.raw, c.key(.{ .codepoint = 'i' }));
    try t.expectEqual(Action.copy, c.key(.{ .codepoint = 'y' }));
    try t.expectEqual(Action.close, c.key(.{ .codepoint = 'q' }));
    // An empty file opens nothing.
    var empty = try Context.init(t.allocator, "", .{});
    defer empty.deinit();
    try t.expectEqual(Action.none, empty.key(.{ .codepoint = v.Key.enter }));
    _ = empty.key(.{ .codepoint = v.Key.down });
    try t.expectEqual(null, empty.chosen());
}

test "context ranking: largest first, equal sizes in file order, on many rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const rows = try a.alloc(Row, 30_000);
    var prng: std.Random.DefaultPrng = .init(7);
    for (rows, 0..) |*r, i| r.* = .{ .index = i, .turn = 0, .kind = .note, .bytes = prng.random().uintLessThan(usize, 64), .preview = "", .full = "" };
    const order = try rank(a, rows);
    try t.expectEqual(rows.len, order.len);
    for (order[0 .. order.len - 1], order[1..]) |l, r| {
        try t.expect(rows[l].bytes > rows[r].bytes or (rows[l].bytes == rows[r].bytes and l < r));
    }
}

test "context counts distinct opaque blobs while it parses the rows" {
    const t = std.testing;
    const one = "1111111111111111111111111111111111111111111111111111111111111111";
    const two = "2222222222222222222222222222222222222222222222222222222222222222";
    const file = "{\"kind\":\"user\",\"text\":\"look\"}\n" ++
        "{\"kind\":\"assistant\",\"opaque_ref\":\"" ++ one ++ "\"}\n" ++
        "{\"kind\":\"assistant\",\"opaque_refs\":[\"" ++ one ++ "\",\"" ++ two ++ "\"]}\n";
    var c = try Context.init(t.allocator, file, .{});
    defer c.deinit();
    try t.expectEqual(3, c.rows.len);
    try t.expectEqual(2, c.blobs);
    try t.expectEqualStrings("2 blobs", c.line[4]);
    try t.expectEqualStrings("[1 blob]", c.rows[1].full);
}

test "context shares: one formatter for the file's fill and each row's share" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("0%", try percent(a, 0, 100));
    try t.expectEqualStrings("0%", try percent(a, 0, 0));
    try t.expectEqualStrings("<1%", try percent(a, 1, 1000));
    try t.expectEqualStrings("50%", try percent(a, 1, 2));
    try t.expectEqualStrings("?", try percent(a, 1, 0));
}

test "a narrow window gives up the usage bar before the preview" {
    const cols: Cols = .of(58, .{ .num = 2, .turn = 3, .size = 9 });
    try std.testing.expect(cols.preview != null and cols.bar == null);
}
