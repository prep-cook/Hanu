//! /resume: the sessions of this directory, newest activity first, to switch
//! to one. A snapshot taken when the picker opens: the current session, any
//! session a running Hanu holds, and any whose launch environment differs
//! from this process's (`--resume` would refuse it) are listed but cannot be
//! chosen. Journals are scanned, not verified; Enter verifies the one it
//! picks (`recheck`). Typing filters by name, ID or first message.
//! Everything draws through ui.zig.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Context = @import("context.zig");
const Doc = @import("render_text.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Sessions = @This();

pub const State = enum { free, current, busy, foreign, incomplete, gone };

/// One session as the inventory reports it.
pub const Session = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    first: ?[]const u8 = null,
    role: ?m.Role = null,
    model: ?[]const u8 = null,
    last_ms: ?i64 = null,
    /// A running Hanu holds its journal.
    busy: bool = false,
    /// Launched in another stable environment, so `--resume` from here fails.
    foreign: bool = false,
};

/// One list row, every text on one clean line.
pub const Entry = struct {
    id: []const u8,
    name: ?[]const u8,
    first: ?[]const u8,
    role: []const u8,
    model: []const u8,
    /// Last activity, relative to when the picker opened.
    when: []const u8,
    state: State,

    fn title(e: Entry) []const u8 {
        return e.name orelse e.first orelse "";
    }
};

arena: std.heap.ArenaAllocator,
entries: []Entry,
/// Entry indexes the filter keeps, in list order.
visible: std.ArrayList(usize) = .empty,
query_buf: [max_query]u8 = undefined,
query_len: usize = 0,
/// The selected position in `visible`; null when no row can be chosen.
sel: ?usize = null,
widths: Widths = .{},
/// The first list row painted, and the rows the last paint had room for.
top: usize = 0,
page: usize = 1,
reveal: bool = true,

const max_query = 128;

pub fn deinit(s: *Sessions) void {
    s.arena.deinit();
}

/// The sessions under `sessions`, each journal read once; `current` is this
/// process's own and `env` the fingerprint of its launch environment.
pub fn load(gpa: A, io: Io, sessions: Io.Dir, current: []const u8, env: m.BlobHash, now_ms: i64) !Sessions {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const tmp = ar.allocator();
    var list: std.ArrayList(Session) = .empty;
    var it = sessions.iterate();
    while (try it.next(io)) |entry| {
        // Only an id `--resume` accepts can be switched to.
        if (entry.kind != .directory or !rt.inventory.validId(entry.name)) continue;
        const dir = sessions.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        var one = std.heap.ArenaAllocator.init(gpa);
        defer one.deinit();
        // Only the session Enter picks is verified (`recheck`).
        const sv = try rt.inventory.peek(one.allocator(), io, dir);
        const f = try rt.inventory.summarize(tmp, entry.name, &sv, try rt.inventory.readName(one.allocator(), io, dir));
        const own = mem.eql(u8, f.id, current);
        try list.append(tmp, .{
            .id = f.id,
            .name = f.name,
            .first = f.first_message,
            .role = f.role,
            .model = f.model,
            .last_ms = f.last_activity_ms,
            // An unreadable lock counts as held.
            .busy = !own and (rt.inventory.running(io, dir) catch true),
            .foreign = !own and !sameEnv(&sv, env),
        });
    }
    return init(gpa, list.items, current, now_ms);
}

/// Why `id` cannot be resumed now, or null when it can. The list is a
/// snapshot that never verifies a journal, so Enter asks again for the one
/// session it would switch to, just before this one ends.
pub fn recheck(gpa: A, io: Io, sessions: Io.Dir, id: []const u8) !?State {
    const dir = sessions.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .gone,
        else => return err,
    };
    defer dir.close(io);
    if (rt.inventory.running(io, dir) catch true) return .busy;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    return if ((try rt.inventory.read(ar.allocator(), io, dir)).complete) null else .incomplete;
}

/// Mark `id` as `state`, as a recheck found it, and keep `q` as the filter.
pub fn refresh(s: *Sessions, q: []const u8, id: []const u8, state: State) !void {
    for (s.entries) |*e| if (mem.eql(u8, e.id, id)) {
        e.state = state;
    };
    s.widths = .of(s.entries);
    const n = @min(q.len, max_query);
    @memcpy(s.query_buf[0..n], q[0..n]);
    s.query_len = n;
    try s.refilter();
}

/// Whether `--resume` from this process passes the session's environment
/// check. A session hashed the old way, or without a readable root, is left
/// to `--resume` to judge.
fn sameEnv(sv: *const rt.inventory.Salvage, env: m.BlobHash) bool {
    const md = sv.meta orelse return true;
    if (md.env_hash_version != 2) return true;
    for (sv.batches) |b| if (b.verified) for (b.nodes) |n| {
        if (n.id == .root and n.kind == .session_init) return n.kind.session_init.base_env_hash.eql(env);
    };
    return true;
}

pub fn init(gpa: A, list: []const Session, current: []const u8, now_ms: i64) !Sessions {
    var s: Sessions = .{ .arena = .init(gpa), .entries = undefined };
    errdefer s.deinit();
    const a = s.arena.allocator();
    const order = try a.alloc(usize, list.len);
    for (order, 0..) |*o, i| o.* = i;
    mem.sort(usize, order, list, newer);
    const entries = try a.alloc(Entry, list.len);
    for (order, entries) |i, *e| {
        const src = list[i];
        e.* = .{
            .id = try a.dupe(u8, src.id),
            .name = if (src.name) |text| try clean(a, text) else null,
            .first = if (src.first) |text| try clean(a, text) else null,
            .role = if (src.role) |r| @tagName(r) else "",
            .model = if (src.model) |text| (try clean(a, text)) orelse "" else "",
            .when = try ago(a, src.last_ms, now_ms),
            .state = if (mem.eql(u8, src.id, current)) .current else if (src.busy) .busy else if (src.foreign) .foreign else .free,
        };
    }
    s.entries = entries;
    s.widths = .of(entries);
    try s.refilter();
    return s;
}

fn newer(list: []const Session, l: usize, r: usize) bool {
    const p = list[l].last_ms orelse std.math.minInt(i64);
    const q = list[r].last_ms orelse std.math.minInt(i64);
    return if (p != q) p > q else mem.lessThan(u8, list[l].id, list[r].id);
}

/// `text` on one line with escapes and control bytes removed; null when nothing is left.
fn clean(a: A, text: []const u8) !?[]const u8 {
    const line = try Context.preview(a, text);
    return if (line.len == 0) null else line;
}

/// `now`, `3m ago`, `2h ago`, then the UTC date: `Dec 14`, or
/// `2025-12-14` in another year. Empty when the session never started.
pub fn ago(a: A, then_ms: ?i64, now_ms: i64) ![]const u8 {
    const then = then_ms orelse return "";
    const d = now_ms - then;
    if (d < std.time.ms_per_min) return "now";
    if (d < std.time.ms_per_hour) return a.print("{d}m ago", .{@divFloor(d, std.time.ms_per_min)});
    if (d < std.time.ms_per_day) return a.print("{d}h ago", .{@divFloor(d, std.time.ms_per_hour)});
    const date = day(then);
    if (date.year == day(now_ms).year) return a.print("{s} {d}", .{ months[date.month - 1], date.day });
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ date.year, date.month, date.day });
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn day(ms: i64) struct { year: u16, month: u8, day: u8 } {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(ms, 1000))) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return .{ .year = yd.year, .month = md.month.numeric(), .day = @as(u8, md.day_index) + 1 };
}

/// The rule `hanu -n` applies (`sessionName` in src/app/cli.zig): 1 to 64
/// bytes of UTF-8 without control or invisible format characters.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > rt.inventory.max_name or !std.unicode.utf8ValidateSlice(name)) return false;
    var it = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c < 0xa0) or invisible(c)) return false;
    return true;
}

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

pub fn query(s: *const Sessions) []const u8 {
    return s.query_buf[0..s.query_len];
}

fn matches(e: Entry, q: []const u8) bool {
    if (q.len == 0) return true;
    for ([_]?[]const u8{ e.name, e.id, e.first }) |field| {
        if (field) |text| if (std.ascii.findIgnoreCase(text, q) != null) return true;
    }
    return false;
}

/// Rebuild the visible rows; the selection stays on its session while it is shown.
fn refilter(s: *Sessions) !void {
    const kept = if (s.chosen()) |e| e.id else null;
    s.visible.clearRetainingCapacity();
    for (s.entries, 0..) |e, i| if (matches(e, s.query())) try s.visible.append(s.arena.allocator(), i);
    s.sel = null;
    if (kept) |id| for (s.visible.items, 0..) |i, p| if (mem.eql(u8, s.entries[i].id, id) and s.free(p)) {
        s.sel = p;
    };
    if (s.sel == null) s.sel = s.seek(0, true);
    s.top = 0;
    s.reveal = true;
}

fn free(s: *const Sessions, pos: usize) bool {
    return s.entries[s.visible.items[pos]].state == .free;
}

/// The first selectable position from `from` on, in either direction.
fn seek(s: *const Sessions, from: usize, down: bool) ?usize {
    const n = s.visible.items.len;
    if (n == 0) return null;
    var p = @min(from, n - 1);
    while (true) {
        if (s.free(p)) return p;
        if (down) {
            if (p + 1 >= n) return null;
            p += 1;
        } else {
            if (p == 0) return null;
            p -= 1;
        }
    }
}

/// The selected session, if one can be chosen.
pub fn chosen(s: *const Sessions) ?*const Entry {
    const p = s.sel orelse return null;
    return &s.entries[s.visible.items[p]];
}

/// Move by `by` rows, landing on the nearest selectable row.
fn step(s: *Sessions, by: i64) void {
    const p = s.sel orelse return;
    const n = s.visible.items.len;
    const down = by > 0;
    const dist: usize = @intCast(@abs(by));
    const to = if (down) @min(n - 1, p +| dist) else p -| dist;
    if (to == p) return;
    // One row: the next selectable one past the current; a page: the
    // nearest to its target, ahead first.
    s.sel = if (dist == 1)
        (if (down) s.seek(p + 1, true) else if (p == 0) null else s.seek(p - 1, false)) orelse p
    else
        s.seek(to, down) orelse s.seek(to, !down) orelse p;
    s.reveal = true;
}

/// Move the list by `by` rows: the wheel.
pub fn scroll(s: *Sessions, by: i64) void {
    s.reveal = false;
    const n: usize = @intCast(@abs(by));
    s.top = if (by < 0) s.top -| n else s.top +| n;
}

pub const Action = union(enum) { none, close, open: []const u8 };

pub fn key(s: *Sessions, k: v.Key, pasted: bool) !Action {
    if (!pasted) {
        switch (k.codepoint) {
            v.Key.escape => return .close,
            v.Key.enter => return if (s.chosen()) |e| .{ .open = e.id } else .none,
            v.Key.up => s.step(-1),
            v.Key.down => s.step(1),
            v.Key.page_up => s.step(-@as(i64, @intCast(s.page))),
            v.Key.page_down => s.step(@intCast(s.page)),
            v.Key.home => s.step(std.math.minInt(i32)),
            v.Key.end => s.step(std.math.maxInt(i32)),
            v.Key.backspace => {
                var it = v.unicode.graphemeIterator(s.query());
                var start: usize = 0;
                while (it.next()) |g| start = g.start;
                s.query_len = start;
                try s.refilter();
            },
            else => {},
        }
        if (k.matches('u', .{ .ctrl = true })) {
            s.query_len = 0;
            try s.refilter();
        }
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
    }
    var buf: [4]u8 = undefined;
    const printable = (k.codepoint >= 0x20 and k.codepoint < 0x7f) or (k.codepoint >= 0xa0 and (k.codepoint < 57344 or k.codepoint > 63743));
    const text = k.text orelse if (printable)
        buf[0..(std.unicode.utf8Encode(k.codepoint, &buf) catch return .none)]
    else
        return .none;
    if (text.len == 0 or s.query_len + text.len > max_query) return .none;
    // Only printable text joins the query; a pasted line break ends it.
    for (text) |b| if (b < 0x20 or b == 0x7f) return .none;
    @memcpy(s.query_buf[s.query_len..][0..text.len], text);
    s.query_len += text.len;
    try s.refilter();
    return .none;
}

/// The widths the rows fix, measured once.
const Widths = struct {
    id: u16 = 0,
    role: u16 = 0,
    model: u16 = 0,
    when: u16 = 0,
    state: u16 = 0,

    const id_max = 8;
    const model_max = 20;

    fn of(entries: []const Entry) Widths {
        var w: Widths = .{};
        for (entries) |e| {
            w.id = @max(w.id, @min(id_max, theme.width(e.id)));
            w.role = @max(w.role, theme.width(e.role));
            w.model = @max(w.model, @min(model_max, theme.width(e.model)));
            w.when = @max(w.when, theme.width(e.when));
            w.state = @max(w.state, theme.width(stateText(e.state)));
        }
        return w;
    }
};

fn stateText(st: State) []const u8 {
    return switch (st) {
        .free => "",
        .current => "current",
        .busy => "in use",
        .foreign => "other env",
        .incomplete => "incomplete",
        .gone => "removed",
    };
}

/// Column positions shared by every row: the title from the left; ID, role,
/// model, last activity and state flush right, ending where the footer's
/// `esc` does. As the window narrows, whole columns drop in a fixed order,
/// so no two ever overlap: the role, the model, the ID, the state, then the time.
pub const Cols = struct {
    title: u16 = kit.item_x,
    title_w: u16 = 0,
    id: ?u16 = null,
    role: ?u16 = null,
    model: ?u16 = null,
    when: ?u16 = null,
    state: ?u16 = null,

    pub const gap = 2;
    pub const title_min = 12;

    const Drop = enum { role, model, id, state, when };

    pub fn of(width: u16, w: Widths) Cols {
        var show: std.EnumSet(Drop) = .full;
        inline for (.{ .role, .model, .id, .state, .when }) |d| if (size(w, d) == 0) show.remove(d);
        var drops = std.enums.values(Drop);
        while (need(show, w) > width and drops.len != 0) : (drops = drops[1..]) show.remove(drops[0]);
        var c: Cols = .{};
        var right = width;
        // Right to left: state, time, model, role, ID.
        inline for (.{ .state, .when, .model, .role, .id }) |d| if (show.contains(d)) {
            const x = right -| size(w, d);
            @field(c, @tagName(d)) = x;
            right = x -| gap;
        };
        c.title_w = right -| c.title;
        return c;
    }

    fn size(w: Widths, d: Drop) u16 {
        return switch (d) {
            inline else => |tag| @field(w, @tagName(tag)),
        };
    }

    /// The columns `show` takes, gaps included.
    fn need(show: std.EnumSet(Drop), w: Widths) usize {
        var n: usize = kit.item_x + title_min;
        var it = show.iterator();
        while (it.next()) |d| n += gap + size(w, d);
        return n;
    }
};

/// One row: title, ID, role, model, last activity, state.
fn paintRow(pal: *const theme.Palette, w: v.Window, y: u16, cols: Cols, wd: Widths, e: Entry, bg: v.Color, active: bool) void {
    const unavailable = e.state == .busy or e.state == .foreign;
    const quiet: v.Color = if (unavailable) pal.muted else pal.subtle;
    const title_fg = if (unavailable) pal.muted else if (active or e.name != null) pal.text else pal.subtle;
    const text = e.title();
    _ = pal.write(theme.strip(w, 0, cols.title + cols.title_w), y, cols.title, if (text.len == 0) "(empty)" else text, .{ .fg = if (text.len == 0) pal.muted else title_fg, .bg = bg, .bold = active });
    if (cols.id) |x| _ = pal.write(theme.strip(w, 0, x + wd.id), y, x, e.id[0..@min(e.id.len, Widths.id_max)], .{ .fg = pal.muted, .bg = bg });
    if (cols.role) |x| _ = pal.write(w, y, x, e.role, .{ .fg = quiet, .bg = bg });
    if (cols.model) |x| _ = pal.write(theme.strip(w, 0, x + wd.model), y, x, e.model, .{ .fg = quiet, .bg = bg });
    if (cols.when) |x| _ = pal.write(w, y, x + wd.when -| theme.width(e.when), e.when, .{ .fg = quiet, .bg = bg });
    if (cols.state) |x| _ = pal.write(w, y, x, stateText(e.state), .{ .fg = if (e.state == .current) pal.accent else pal.muted, .bg = bg });
}

/// `N sessions`, or `M/N sessions` while a filter hides some.
fn count(s: *const Sessions, a: A) ![]const u8 {
    const n = s.entries.len;
    const unit = if (n == 1) "session" else "sessions";
    if (s.visible.items.len == n) return a.print("{d} {s}", .{ n, unit });
    return a.print("{d}/{d} {s}", .{ s.visible.items.len, n, unit });
}

/// Paint the list. `feedback`, when set, takes the footer.
pub fn render(s: *Sessions, a: A, win: v.Window, pal: *const theme.Palette, feedback: []const u8) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    if (win.height > 1) kit.header(pal, win, 0, "Resume", &.{ try s.count(a), "this directory" });
    if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    const top: u16 = @min(@as(u16, if (win.height >= 4) 2 else 1), footer);
    s.page = @max(1, footer -| top);
    const n = s.visible.items.len;
    if (s.reveal) if (s.sel) |p| {
        if (p >= s.top + s.page) s.top = p + 1 - s.page;
        s.top = @min(s.top, p);
    };
    s.top = @min(s.top, n -| s.page);
    const cols: Cols = .of(win.width, s.widths);
    if (n == 0 and top < footer) _ = kit.dim(pal, win, top, kit.item_x, if (s.entries.len == 0) "no sessions" else "no match");
    for (s.top..n) |p| {
        if (p - s.top >= s.page) break;
        const y = top + @as(u16, @intCast(p - s.top));
        if (y >= footer) break;
        const active = s.sel == p;
        const bg = kit.listRow(pal, win, y, active, .default);
        paintRow(pal, win, y, cols, s.widths, s.entries[s.visible.items[p]], bg, active);
    }
    if (footer == win.height) return;
    if (feedback.len != 0) {
        _ = pal.write(win, footer, 1, try Doc.single(a, feedback), .{ .fg = pal.subtle });
        return;
    }
    var end: u16 = 1;
    if (s.query_len == 0) {
        end = kit.hints(pal, win, footer, 1, &.{ "type to filter", "enter resume" }, .default);
    } else {
        end = kit.hints(pal, win, footer, 1, &.{"filter"}, .default);
        end = pal.write(win, footer, end + 1, s.query(), .{ .fg = pal.text });
        if (end < win.width) win.showCursor(end, footer);
        end = kit.separator(pal, win, footer, end, .default);
        end = kit.hints(pal, win, footer, end, &.{"enter resume"}, .default);
    }
    _ = kit.hintsRight(pal, win, footer, &.{"esc"}, end + 2, .default);
}

const testing = std.testing;

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return mem.trimEnd(u8, text.items, " ");
}

const hour = std.time.ms_per_hour;
/// 2026-12-16 12:00 UTC.
const noon: i64 = 1_797_422_400_000;

/// Seven sessions: the current one, one held by another Hanu, one from
/// another launch environment, one named, one without a turn, and two plain
/// ones, given oldest first.
fn sample() [7]Session {
    return .{
        .{ .id = "away0001", .first = "started in another shell", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon - 4 * hour, .foreign = true },
        .{ .id = "0000old0", .first = "port the exporter", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon - 3 * std.time.ms_per_day },
        .{ .id = "busy1234aaaa", .first = "review PR 12", .role = .advisor, .model = "gpt-6.2-astra", .last_ms = noon - 2 * hour, .busy = true },
        .{ .id = "named567", .name = "billing split", .first = "split the billing module", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon - 5 * hour },
        .{ .id = "fresh999", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon - 30 * std.time.ms_per_min },
        .{ .id = "me000000", .first = "fix the \x1b[31mflaky\x1b[0m test\nsecond line", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon },
        .{ .id = "plain222", .first = "write the README", .role = .agent, .model = "gpt-6.2-sol", .last_ms = noon - 10 * std.time.ms_per_min },
    };
}

fn ids(s: *const Sessions, a: A) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.visible.items) |i| {
        if (out.items.len != 0) try out.append(a, ' ');
        try out.appendSlice(a, s.entries[i].id);
    }
    return out.items;
}

test "resume picker: newest first, the current session marked and skipped, clean titles" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, "me000000", noon);
    defer s.deinit();
    try testing.expectEqualStrings("me000000 plain222 fresh999 busy1234aaaa away0001 named567 0000old0", try ids(&s, a));
    try testing.expectEqual(State.current, s.entries[0].state);
    try testing.expectEqualStrings("fix the flaky test second line", s.entries[0].title());
    // The selection starts on the newest session that is not this one.
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    // Equal times order by id.
    const tied = [_]Session{ .{ .id = "b", .last_ms = 5 }, .{ .id = "a", .last_ms = 5 }, .{ .id = "c" } };
    var t2 = try init(testing.allocator, &tied, "x", noon);
    defer t2.deinit();
    try testing.expectEqualStrings("a b c", try ids(&t2, a));
}

test "resume picker: sessions in use are never selected; Enter opens the selection, Esc closes" {
    const list = sample();
    var s = try init(testing.allocator, &list, "me000000", noon);
    defer s.deinit();
    try testing.expectEqual(State.busy, s.entries[3].state);
    try testing.expectEqual(State.foreign, s.entries[4].state);
    _ = try s.key(.{ .codepoint = v.Key.down }, false);
    try testing.expectEqualStrings("fresh999", s.chosen().?.id);
    // Down skips the session in use and the one from another environment.
    _ = try s.key(.{ .codepoint = v.Key.down }, false);
    try testing.expectEqualStrings("named567", s.chosen().?.id);
    _ = try s.key(.{ .codepoint = v.Key.up }, false);
    try testing.expectEqualStrings("fresh999", s.chosen().?.id);
    // Up stops below the current session; End and Home reach the ends.
    _ = try s.key(.{ .codepoint = v.Key.up }, false);
    _ = try s.key(.{ .codepoint = v.Key.up }, false);
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    _ = try s.key(.{ .codepoint = v.Key.end }, false);
    try testing.expectEqualStrings("0000old0", s.chosen().?.id);
    _ = try s.key(.{ .codepoint = v.Key.home }, false);
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    const act = try s.key(.{ .codepoint = v.Key.enter }, false);
    try testing.expectEqualStrings("plain222", act.open);
    try testing.expectEqual(Action.close, try s.key(.{ .codepoint = v.Key.escape }, false));
    // Only sessions that cannot be chosen: Enter does nothing.
    const stuck = [_]Session{ .{ .id = "me", .last_ms = 9 }, .{ .id = "held", .last_ms = 5, .busy = true } };
    var t2 = try init(testing.allocator, &stuck, "me", noon);
    defer t2.deinit();
    try testing.expectEqual(null, t2.chosen());
    _ = try t2.key(.{ .codepoint = v.Key.down }, false);
    try testing.expectEqual(Action.none, try t2.key(.{ .codepoint = v.Key.enter }, false));
}

test "resume picker: typing filters by name, id or first message; Backspace and Ctrl+U widen it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, "me000000", noon);
    defer s.deinit();
    for ("BILL") |c| _ = try s.key(.{ .codepoint = c, .text = &.{c} }, false);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    try testing.expectEqualStrings("named567", s.chosen().?.id);
    _ = try s.key(.{ .codepoint = v.Key.backspace }, false);
    _ = try s.key(.{ .codepoint = 'u', .mods = .{ .ctrl = true } }, false);
    try testing.expectEqualStrings("", s.query());
    try testing.expectEqual(7, s.visible.items.len);
    // By id, and by the first message of a named session.
    for ("fresh") |c| _ = try s.key(.{ .codepoint = c }, false);
    try testing.expectEqualStrings("fresh999", try ids(&s, a));
    _ = try s.key(.{ .codepoint = 'u', .mods = .{ .ctrl = true } }, false);
    _ = try s.key(.{ .codepoint = 'x', .text = "split the" }, true);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    // No match: nothing to open; a pasted line break is not typed.
    _ = try s.key(.{ .codepoint = 'z' }, false);
    try testing.expectEqual(0, s.visible.items.len);
    try testing.expectEqual(Action.none, try s.key(.{ .codepoint = v.Key.enter }, false));
    _ = try s.key(.{ .codepoint = 'x', .text = "a\nb" }, true);
    try testing.expectEqualStrings("split thez", s.query());
    // The selection stays on its session while the filter keeps it.
    _ = try s.key(.{ .codepoint = 'u', .mods = .{ .ctrl = true } }, false);
    _ = try s.key(.{ .codepoint = v.Key.end }, false);
    _ = try s.key(.{ .codepoint = 'o' }, false);
    try testing.expectEqualStrings("0000old0", s.chosen().?.id);
}

test "resume picker: relative times, then the date" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("now", try ago(a, noon - 59_000, noon));
    try testing.expectEqualStrings("now", try ago(a, noon + 5_000, noon)); // a clock behind the journal
    try testing.expectEqualStrings("3m ago", try ago(a, noon - 3 * std.time.ms_per_min - 1, noon));
    try testing.expectEqualStrings("59m ago", try ago(a, noon - hour + 1, noon));
    try testing.expectEqualStrings("2h ago", try ago(a, noon - 2 * hour, noon));
    try testing.expectEqualStrings("23h ago", try ago(a, noon - 24 * hour + 1, noon));
    try testing.expectEqualStrings("Dec 14", try ago(a, noon - 48 * hour, noon));
    try testing.expectEqualStrings("Jan 1", try ago(a, 1_767_225_600_000, noon));
    try testing.expectEqualStrings("2025-12-14", try ago(a, noon - 367 * std.time.ms_per_day, noon));
    try testing.expectEqualStrings("", try ago(a, null, noon));
}

test "resume picker: columns at 120, 80 and 40 columns never overlap and end on the last column" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, "me000000", noon);
    defer s.deinit();
    for ([_]u16{ 120, 80, 40 }) |width| {
        const c: Cols = .of(width, s.widths);
        // Every shown column starts past the previous one's end plus the gap.
        var end: u16 = c.title + @max(c.title_w, Cols.title_min);
        var last: u16 = end;
        inline for (.{ "id", "role", "model", "when", "state" }) |name| if (@field(c, name)) |x| {
            try testing.expect(x >= end + Cols.gap);
            end = x + @field(s.widths, name);
            last = end;
        };
        try testing.expectEqual(width, last);
        const w = try testWindow(a, width, 12);
        try s.render(a, w, pal, "");
        const head = try rowText(a, w, 0);
        try testing.expect(mem.startsWith(u8, head, " Resume") and mem.endsWith(u8, head, "7 sessions · this directory"));
        const current = try rowText(a, w, 2);
        try testing.expect(mem.startsWith(u8, current, "  fix the flaky") and mem.endsWith(u8, current, "current"));
        try testing.expect(mem.startsWith(u8, try rowText(a, w, 3), kit.glyph.select ++ " write the README"));
        const busy = try rowText(a, w, 5);
        try testing.expect(mem.endsWith(u8, busy, "in use"));
        try testing.expectEqual(pal.muted, w.readCell(kit.item_x, 5).?.style.fg);
        try testing.expect(mem.endsWith(u8, try rowText(a, w, 6), "other env"));
        try testing.expectEqual(pal.muted, w.readCell(kit.item_x, 6).?.style.fg);
        try testing.expect(mem.endsWith(u8, try rowText(a, w, 11), "esc"));
        if (width >= 80) {
            try testing.expect(mem.find(u8, current, "me000000") != null and mem.find(u8, current, "gpt-6.2-sol") != null);
            try testing.expect(mem.find(u8, try rowText(a, w, 4), "30m ago") != null);
            try testing.expect(mem.find(u8, busy, "busy1234 ") != null); // the short id
        }
        if (width == 120) try testing.expect(mem.find(u8, busy, "advisor") != null);
    }
    // The named session's name in text, an unnamed one's first message in subtle.
    const w = try testWindow(a, 120, 12);
    try s.render(a, w, pal, "");
    try testing.expectEqual(pal.text, w.readCell(kit.item_x, 7).?.style.fg);
    try testing.expectEqual(pal.subtle, w.readCell(kit.item_x, 8).?.style.fg);
    // A filter shows in the footer with the count in the header.
    _ = try s.key(.{ .codepoint = 'r', .text = "readme" }, true);
    try s.render(a, w, pal, "");
    try testing.expect(mem.endsWith(u8, try rowText(a, w, 0), "1/7 sessions · this directory"));
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 11), " filter readme · enter resume"));
}

test "resume picker: an empty list, and a filter that matches nothing" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var s = try init(testing.allocator, &.{}, "me", noon);
    defer s.deinit();
    for ([_]u21{ v.Key.down, v.Key.up, v.Key.page_down, v.Key.end, v.Key.backspace }) |c| _ = try s.key(.{ .codepoint = c }, false);
    try testing.expectEqual(Action.none, try s.key(.{ .codepoint = v.Key.enter }, false));
    const w = try testWindow(a, 40, 6);
    try s.render(a, w, pal, "");
    try testing.expect(mem.endsWith(u8, try rowText(a, w, 0), "0 sessions · this directory"));
    try testing.expectEqualStrings("  no sessions", try rowText(a, w, 2));
    const list = sample();
    var t2 = try init(testing.allocator, &list, "me000000", noon);
    defer t2.deinit();
    _ = try t2.key(.{ .codepoint = 'q', .text = "qqq" }, true);
    try t2.render(a, w, pal, "");
    try testing.expectEqualStrings("  no match", try rowText(a, w, 2));
}

test "resume picker: a long list scrolls with the selection" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, "s00", noon);
    defer s.deinit();
    const w = try testWindow(a, 60, 8);
    try s.render(a, w, pal, "");
    try testing.expectEqual(5, s.page);
    _ = try s.key(.{ .codepoint = v.Key.page_down }, false);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("s06", s.chosen().?.id);
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 6), kit.glyph.select ++ " (empty)"));
    _ = try s.key(.{ .codepoint = v.Key.end }, false);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("s29", s.chosen().?.id);
    try testing.expectEqual(25, s.top);
}

test "/rename names follow the rule hanu -n applies" {
    try testing.expect(validName("billing split"));
    try testing.expect(validName("界界界界界界界界界界界界界界界界界界界界界"));
    try testing.expect(validName(&@as([64]u8, @splat('x'))));
    try testing.expect(!validName(""));
    try testing.expect(!validName(&@as([65]u8, @splat('x'))));
    try testing.expect(!validName("tab\there"));
    try testing.expect(!validName("bell\x07"));
    try testing.expect(!validName("\xc2\x85next")); // C1 control
    try testing.expect(!validName("zero\u{200b}width"));
    try testing.expect(!validName("bidi\u{202e}"));
    try testing.expect(!validName("\xff\xfe"));
}
