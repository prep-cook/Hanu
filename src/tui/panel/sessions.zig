//! /resume: filter a snapshot, preview a transcript or rename a session.
//! Only Enter verifies the journal. Keep preview ownership in this panel.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const command = @import("../command.zig");
const Context = @import("context.zig");
const Doc = @import("../render_text.zig");
const history = @import("../transcript.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Sessions = @This();

const Index = @import("sessions_scan.zig");
const ListCursor = @import("../list_cursor.zig");
const LineInput = @import("../line_input.zig").LineInput;
pub const Mode = enum { list, preview, rename };
arena: std.heap.ArenaAllocator,
index: Index,
mode: Mode = .list,
query: LineInput(128) = .{},
draft: LineInput(rt.inventory.max_name) = .{},
list: ListCursor = .{},
/// The transcript Space opened, the width it is laid out for, and its facts line.
shown: ?*View = null,
shown_width: u16 = 0,
shown_facts: []const u8 = "",
/// The window's width changed since the transcript was laid out: read it again.
stale: bool = false,
/// Why the last key did nothing, for the footer.
note: []const u8 = "",

pub fn deinit(s: *Sessions) void {
    s.hide();
    s.arena.deinit();
}

/// Close the preview's transcript.
fn hide(s: *Sessions) void {
    const tv = s.shown orelse return;
    const gpa = s.arena.child_allocator;
    tv.deinit();
    gpa.destroy(tv);
    s.shown = null;
    s.shown_facts = "";
}

pub fn load(gpa: A, io: Io, root: Io.Dir, env: m.BlobHash, scope: Index.Scope) !Sessions {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    return init(gpa, try Index.collect(gpa, ar.allocator(), io, root, env, scope), scope);
}

/// Mark `id` of `project` as `state`, as a recheck found it, and keep `q` as the filter.
pub fn refresh(s: *Sessions, q: []const u8, project: []const u8, id: []const u8, state: Index.State) !void {
    for (s.index.entries) |*e| {
        if (e.is(project, id)) e.state = state;
    }
    try s.search(q);
}

/// Filter by `q`, as a fresh list takes over an old one's filter.
pub fn search(s: *Sessions, q: []const u8) !void {
    s.query.set(q);
    try s.refilter();
}

/// Take the preview and its facts, dropping stale results by project and id.
pub fn showTranscript(s: *Sessions, project: []const u8, id: []const u8, tv: *View, width: u16, facts: []const u8) !void {
    const e = s.index.chosen();
    if (s.mode != .preview or e == null or !e.?.is(project, id)) {
        tv.deinit();
        s.arena.child_allocator.destroy(tv);
        return;
    }
    // On failure the caller still owns `tv`.
    const kept = try s.arena.allocator().dupe(u8, facts);
    s.hide();
    s.shown = tv;
    s.shown_width = width;
    s.shown_facts = kept;
}

/// The facts below a preview: last activity and message count.
pub fn previewFacts(a: A, e: *const Index.Entry, nodes: []const *const m.EventNode) ![]const u8 {
    var n: usize = 0;
    for (nodes) |node| switch (node.kind) {
        .user_message => n += 1,
        .model_turn => |t| n += @intFromBool(t.assistant_text.len != 0),
        else => {},
    };
    const sep = if (e.when.len == 0) "" else kit.glyph.sep;
    return a.print("{s}{s}{d} {s}", .{ e.when, sep, n, if (n == 1) "message" else "messages" });
}

/// `id` of `project` is now named `name`.
pub fn renamed(s: *Sessions, id: []const u8, project: []const u8, name: []const u8) !void {
    for (s.index.entries) |*e| if (e.is(project, id)) {
        e.name = try clean(s.arena.allocator(), name);
    };
    // The new name may no longer match the filter.
    try s.refilter();
}

pub fn init(gpa: A, list: []const Index.Session, scope: Index.Scope) !Sessions {
    var s: Sessions = .{ .arena = .init(gpa), .index = .{ .entries = undefined, .filter = .{ .range = if (scope.all) .projects else .directory }, .every = scope.all } };
    errdefer s.deinit();
    const a = s.arena.allocator();
    // An empty, unnamed current session disappears on switch.
    var order: std.ArrayList(usize) = .empty;
    for (list, 0..) |src, i| {
        const own = (src.project.len == 0 or mem.eql(u8, src.project, scope.here)) and mem.eql(u8, src.id, scope.current);
        if (own) {
            if (src.launch) |p| s.index.here_name = (try clean(a, Io.Dir.path.basename(p))) orelse "";
            try s.index.live(a, src.git_branch, src.git_common_dir);
        }
        if (own and src.first == null and src.name == null) continue;
        try order.append(a, i);
    }
    mem.sort(usize, order.items, list, Index.newer);
    const entries = try a.alloc(Index.Entry, order.items.len);
    for (order.items, entries) |i, *e| {
        const src = list[i];
        const here = src.project.len == 0 or mem.eql(u8, src.project, scope.here);
        const elsewhere = if (here) null else src.launch;
        e.* = .{
            .id = try a.dupe(u8, src.id),
            .name = if (src.name) |text| try clean(a, text) else null,
            .first = if (src.first) |text| try clean(a, text) else null,
            .role = if (src.role) |r| @tagName(r) else "",
            .head = src.head,
            .when = try Index.ago(a, src.last_ms, scope.now_ms),
            .state = src.state(here, scope.current),
            .bg = src.bg,
            .size = try Index.bytes(a, src.size),
            .project = try a.dupe(u8, src.project),
            .elsewhere = if (elsewhere) |p| try a.dupe(u8, p) else null,
            .place = if (src.launch) |p| try tilde(a, (try clean(a, p)) orelse "", scope.home) else "",
            .here = here,
            .branch = (try clean(a, src.git_branch)) orelse "",
            .git_branch = try a.dupe(u8, src.git_branch),
            .git_worktree = try a.dupe(u8, src.git_worktree),
            .git_common_dir = try a.dupe(u8, src.git_common_dir),
        };
    }
    s.index.entries = entries;
    try s.refilter();
    return s;
}

/// `text` on one line with escapes and control bytes removed; null when nothing is left.
fn clean(a: A, text: []const u8) !?[]const u8 {
    const line = try Context.preview(a, text);
    return if (line.len == 0) null else line;
}

/// `path` with the home directory as `~`.
fn tilde(a: A, path: []const u8, home: []const u8) ![]const u8 {
    if (command.under(path, home)) |rest| return a.print("~{s}", .{rest});
    return path;
}

fn refilter(s: *Sessions) !void {
    try s.index.refilter(s.arena.allocator(), s.query.text());
    if (s.index.sel == null) s.mode = .list;
    s.list = .{ .page = s.list.page };
}

/// Move by `by` entries, landing on the nearest selectable one.
fn step(s: *Sessions, by: i64) void {
    const p = s.index.sel orelse return;
    const n = s.index.visible.items.len;
    const down = by > 0;
    const to = @min(n - 1, ListCursor.move(p, by));
    if (to == p) return;
    // Only page jumps may fall back to the nearest row behind the target.
    s.index.sel = s.index.seek(to, down) orelse if (@abs(by) == 1) p else s.index.seek(to, !down) orelse p;
    s.list.reveal = true;
}

/// Move the list, or the preview, by one entry or line per wheel step.
pub fn scroll(s: *Sessions, by: i64) void {
    switch (s.mode) {
        .preview => if (s.shown) |tv| history.scroll(tv, &tv.ui.transcript, by),
        // The draft belongs to the row being renamed: it stays put.
        .rename => {},
        .list => s.list.scroll(if (by < 0) -1 else 1),
    }
}

/// Whether the last paint showed the selection.
fn inView(s: *const Sessions) bool {
    return s.list.at(s.index.sel orelse return false, 0) != null;
}

/// The session Enter would switch to: its project, and its launch directory
/// when that is not this one.
pub const Pick = struct {
    id: []const u8,
    project: []const u8 = "",
    elsewhere: ?[]const u8 = null,
    /// The journal's head node when listed.
    head: ?u64 = null,

    pub fn copy(p: Pick, a: A) !Pick {
        return .{ .id = try a.dupe(u8, p.id), .project = try a.dupe(u8, p.project), .elsewhere = if (p.elsewhere) |d| try a.dupe(u8, d) else null, .head = p.head };
    }
};

pub const Action = union(enum) {
    none,
    close,
    open: Pick,
    /// Name the session; the text lives as long as the list.
    rename: struct { pick: Pick, name: []const u8 },
    /// List again under this filter, reading every project's sessions
    /// when it shows more than this directory.
    scope: Index.Filter,
    /// Read the transcript of the session the preview shows.
    preview: Pick,

    /// A copy in `a`, to outlive the list.
    pub fn copy(act: Action, a: A) !Action {
        return switch (act) {
            .open => |p| .{ .open = try p.copy(a) },
            .rename => |r| .{ .rename = .{ .pick = try r.pick.copy(a), .name = try a.dupe(u8, r.name) } },
            .preview => |p| .{ .preview = try p.copy(a) },
            .none, .close, .scope => act,
        };
    }
};

/// The previewed session once a width change made its layout stale; once.
pub fn restale(s: *Sessions) ?Pick {
    if (!s.stale or s.mode != .preview) return null;
    s.stale = false;
    return s.pick();
}

fn pick(s: *const Sessions) ?Pick {
    const e = s.index.chosen() orelse return null;
    return .{ .id = e.id, .project = e.project, .elsewhere = e.elsewhere, .head = e.head };
}

fn open(s: *const Sessions) Action {
    return if (s.pick()) |p| .{ .open = p } else .none;
}

/// Show `f`: at once when the list holds the sessions it needs, or ask for
/// every project's once.
fn refine(s: *Sessions, f: Index.Filter) !Action {
    if (f.range != .directory and !s.index.every) return .{ .scope = f };
    s.index.filter = f;
    try s.refilter();
    return .none;
}

pub fn key(s: *Sessions, k: v.Key, pasted: bool) !Action {
    s.note = "";
    switch (s.mode) {
        .list => {},
        .preview => return s.previewKey(k, pasted),
        .rename => return s.renameKey(k, pasted),
    }
    // Do not act on a selection scrolled out of view.
    const hidden = !s.list.reveal and !s.inView();
    s.list.reveal = true;
    if (!pasted) {
        if (ListCursor.delta(k.codepoint, s.list.page)) |by| s.step(by);
        switch (k.codepoint) {
            // Esc clears the search first, then closes.
            v.Key.escape => {
                if (s.query.len == 0) return .close;
                s.query.len = 0;
                try s.refilter();
                return .none;
            },
            v.Key.enter => return if (hidden) .none else s.open(),
            v.Key.home => s.step(std.math.minInt(i32)),
            v.Key.end => s.step(std.math.maxInt(i32)),
            v.Key.backspace => {
                s.query.erase();
                try s.refilter();
            },
            v.Key.space => if (!k.mods.ctrl and !k.mods.alt and !k.mods.super) {
                if (hidden) return .none;
                const p = s.pick() orelse return .none;
                s.mode = .preview;
                return .{ .preview = p };
            },
            else => {},
        }
        if (k.matches('u', .{ .ctrl = true })) {
            s.query.len = 0;
            try s.refilter();
        }
        var f = s.index.filter;
        if (k.matches('a', .{ .ctrl = true })) {
            f.range = if (f.range == .projects) .directory else .projects;
            return s.refine(f);
        }
        if (k.matches('b', .{ .ctrl = true })) {
            f.branch = !f.branch;
            if (f.branch) {
                if (s.index.known_branch.len == 0) {
                    s.note = if (s.index.known_common_dir.len == 0) "No current branch: not a Git repository" else "No current branch: HEAD is detached";
                    return .none;
                }
                s.index.branch = s.index.known_branch;
                s.index.branch_name = (try clean(s.arena.allocator(), s.index.branch)) orelse "";
            }
            return s.refine(f);
        }
        if (k.matches('w', .{ .ctrl = true })) {
            f.range = if (f.range == .worktrees) .directory else .worktrees;
            if (f.range == .worktrees) {
                if (s.index.known_common_dir.len == 0) {
                    s.note = "No other worktrees: not a Git repository";
                    return .none;
                }
                s.index.common_dir = s.index.known_common_dir;
            }
            return s.refine(f);
        }
        if (k.matches('r', .{ .ctrl = true })) if (s.index.chosen()) |e| {
            s.draft.set(e.name orelse "");
            s.mode = .rename;
        };
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
    }
    if (s.query.typeKey(k, false)) try s.refilter();
    return .none;
}

fn previewKey(s: *Sessions, k: v.Key, pasted: bool) Action {
    if (pasted) return .none;
    switch (k.codepoint) {
        v.Key.escape, v.Key.space => {
            s.mode = .list;
            s.hide();
        },
        v.Key.enter => return s.open(),
        else => if (s.shown) |tv| history.navigate(tv, &tv.ui.transcript, k.codepoint),
    }
    return .none;
}

fn renameKey(s: *Sessions, k: v.Key, pasted: bool) Action {
    if (!pasted) {
        switch (k.codepoint) {
            v.Key.escape => {
                s.mode = .list;
                return .none;
            },
            v.Key.enter => {
                if (!rt.inventory.validName(s.draft.text())) {
                    s.note = "Invalid name: use " ++ rt.inventory.name_rule;
                    return .none;
                }
                s.mode = .list;
                const p = s.pick() orelse return .none;
                return .{ .rename = .{ .pick = p, .name = s.draft.text() } };
            },
            v.Key.backspace => {
                s.draft.erase();
                return .none;
            },
            else => {},
        }
        if (k.matches('u', .{ .ctrl = true })) s.draft.len = 0;
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
    }
    _ = s.draft.typeKey(k, false);
    return .none;
}

/// The footer's key hints, in Claude Code's words, built in `buf`.
fn hintItems(s: *const Sessions, buf: *[7][]const u8) []const []const u8 {
    return switch (s.mode) {
        .list => if (s.index.visible.items.len == 0 and s.query.len != 0) &.{"Esc to clear"} else list: {
            buf.* = .{
                "Space to preview",
                "Enter to resume",
                if (s.index.filter.range == .projects) "Ctrl+A to show this directory" else "Ctrl+A to show all projects",
                if (s.index.filter.branch) "Ctrl+B to show all branches" else "Ctrl+B to only show current branch",
                if (s.index.filter.range == .worktrees) "Ctrl+W to show this worktree" else "Ctrl+W to show all worktrees",
                "Ctrl+R to rename",
                if (s.query.len != 0) "Esc to clear" else "Esc to close",
            };
            break :list buf;
        },
        .preview => &.{ "↑/↓ to scroll", "Enter to resume", "Esc to go back" },
        .rename => &.{ "Enter to save", "Esc to cancel" },
    };
}

/// Where each part of the picker goes in a window `height` rows tall with
/// `foot` footer rows: a blank row under the title and above the list when
/// there is room, the scope line right under the search line.
const Layout = struct {
    search: u16,
    scope: ?u16,
    /// The first and one past the last row of the list.
    top: u16,
    end: u16,
    footer: u16,

    fn of(height: u16, foot: u16) Layout {
        const footer = height -| foot;
        if (height >= full_rows) return .{ .search = 3, .scope = 4, .top = 6, .end = footer -| 1, .footer = footer };
        return .{ .search = @min(2, footer), .scope = null, .top = @min(3, footer), .end = footer, .footer = footer };
    }
};

/// The fewest rows that hold the picker's full layout: the title, the
/// search and scope lines, an entry and the key hints.
pub const full_rows = 12;

/// Two rows per entry and a blank row between entries.
const entry_rows = 3;

/// Paint the picker. `feedback`, when set, takes the footer.
pub fn render(s: *Sessions, a: A, win: v.Window, pal: *const theme.Palette, feedback: []const u8) !void {
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) return;
    if (s.mode == .preview) if (s.index.chosen()) |e| return s.paintPreview(a, win, pal, e);
    kit.panelEdge(pal, win, 0, pal.border);
    if (win.height < 2) return;
    const room = kit.bottomPanel(win);
    _ = pal.write(room, 1, kit.item_x, "Resume session", .{ .fg = pal.accent, .bold = true });
    const note = if (feedback.len != 0) feedback else s.note;
    var buf: [7][]const u8 = undefined;
    const items = s.hintItems(&buf);
    const foot: u16 = if (win.height < 4) 0 else if (note.len != 0) 1 else @min(kit.hintRows(items, kit.item_x, room.width), win.height / 4 + 1);
    const lay: Layout = .of(win.height, foot);
    if (foot != 0) {
        if (note.len != 0)
            _ = pal.write(room, lay.footer, kit.item_x, try Doc.single(a, note), .{ .fg = pal.subtle })
        else
            _ = kit.wrapHints(pal, room.child(.{ .y_off = lay.footer, .height = foot }), 0, kit.item_x, items);
    }
    if (lay.search < lay.footer) {
        const x = pal.write(room, lay.search, kit.item_x, kit.glyph.search, .{ .fg = pal.muted }) + 1;
        const empty = s.query.len == 0;
        const end = pal.write(room, lay.search, x, if (empty) "type to search" else s.query.text(), .{ .fg = if (empty) pal.muted else pal.text });
        if (s.mode == .list and (empty or end < room.width)) win.showCursor(if (empty) x else end, lay.search);
    }
    const rows = lay.end -| lay.top;
    s.list.page = @max(1, (rows + 1) / entry_rows);
    const n = s.index.visible.items.len;
    const pos = s.index.sel orelse s.list.top;
    s.list.fit(n, pos, pos +| 1);
    // The wheel moved the list past the selection: the selection follows into view.
    if (!s.list.reveal) if (s.index.sel) |p| if (!s.inView()) {
        const down = p < s.list.top;
        if (s.index.seek(if (down) s.list.top else s.list.top + s.list.page - 1, down)) |q| if (s.list.at(q, 0) != null) {
            s.index.sel = q;
        };
    };
    if (n == 0 and s.query.len != 0) {
        if (lay.top -| 1 > lay.search and lay.top -| 1 < lay.footer)
            _ = pal.write(room, lay.top - 1, kit.item_x, try a.print("No sessions match \"{s}\".", .{s.query.text()}), .{ .fg = pal.subtle });
        return;
    }
    if (lay.scope) |y| if (y < lay.footer) {
        const x = kit.item_x + 2;
        const scope = if (s.index.filter.range == .projects) "all projects" else s.index.here_name;
        const text = if (!s.index.filter.branch) scope else if (scope.len == 0) s.index.branch_name else text: {
            const cut = share(room.width -| x -| theme.width(kit.glyph.sep), theme.width(s.index.branch_name), theme.width(scope));
            break :text try a.print("{s}{s}{s}", .{ try scopePart(a, scope, cut[1]), kit.glyph.sep, try scopePart(a, s.index.branch_name, cut[0]) });
        };
        _ = kit.dim(pal, room, y, x, text);
    };
    if (n == 0 and lay.top < lay.end) _ = kit.dim(pal, room, lay.top, kit.item_x + 2, "no sessions");
    for (s.list.top..n) |p| {
        if (p - s.list.top >= s.list.page) break;
        const y = lay.top + @as(u16, @intCast((p - s.list.top) * entry_rows));
        if (y >= lay.end) break;
        const active = s.index.sel == p;
        try s.paintEntry(a, room, pal, y, lay.end, s.index.entries[s.index.visible.items[p]], active, if (active and s.mode == .rename) s.draft.text() else null);
    }
}

/// One entry: the name or first message, then its facts dim below: the
/// time, the Git branch, the size and the rest. Cut
/// text is built in `a`, the frame's arena: the screen keeps the slices.
fn paintEntry(s: *const Sessions, a: A, w: v.Window, pal: *const theme.Palette, y: u16, end: u16, e: Index.Entry, active: bool, editing: ?[]const u8) !void {
    const x = kit.item_x + 2;
    const unavailable = e.state != .free;
    if (active) _ = pal.write(w, y, kit.item_x, kit.glyph.select, .{ .fg = pal.focus, .bold = true });
    if (editing) |name| {
        const at = pal.write(w, y, x, name, .{ .fg = pal.text, .bold = true });
        if (at < w.width) w.showCursor(at, y);
    } else {
        const text = e.title();
        const fg = if (text.len == 0 or unavailable) pal.muted else if (active) pal.focus else pal.text;
        _ = pal.write(w, y, x, if (text.len == 0) "(empty)" else text, .{ .fg = fg, .bold = active });
    }
    if (y + 1 >= end) return;
    const dim: v.Style = .{ .fg = pal.muted };
    const role = if (mem.eql(u8, e.role, "agent")) "" else e.role;
    const bg = if (e.bg) "bg" else "";
    const state = Index.stateText(e.state);
    const place = if (s.index.filter.range == .directory) "" else e.place;
    // Everything else stays whole; the branch and the directory share what is left.
    const sep = theme.width(kit.glyph.sep);
    var fixed: u16 = 0;
    for ([_][]const u8{ e.when, role, e.size, bg, state }) |text| if (text.len != 0) {
        fixed += theme.width(text) + sep;
    };
    const bw = theme.width(e.branch);
    const pw = theme.width(place);
    const left = w.width -| x -| fixed +| sep;
    var cut = share(left -| (if (bw == 0) 0 else sep) -| (if (pw == 0) 0 else sep), bw, pw);
    // Too little room for the directory: the branch takes it.
    if (cut[1] < min_cut) cut = .{ @min(bw, left -| sep), 0 };
    const parts = [_]struct { []const u8, v.Style }{
        .{ e.when, dim },
        .{ if (cut[0] < 2) "" else try kit.cut(a, e.branch, cut[0]), dim },
        .{ role, dim },
        .{ e.size, dim },
        .{ bg, .{ .fg = pal.subtle } },
        .{ state, .{ .fg = if (e.state == .current) pal.accent else pal.muted } },
        .{ if (cut[1] == 0) "" else try tail(a, place, cut[1]), dim },
    };
    var at: u16 = x;
    var first = true;
    for (parts) |part| {
        if (part[0].len == 0) continue;
        if (!first) at = pal.write(w, y + 1, at, kit.glyph.sep, dim);
        at = pal.write(w, y + 1, at, part[0], part[1]);
        first = false;
    }
}

fn scopePart(a: A, text: []const u8, cols: u16) ![]const u8 {
    return if (cols == 0) kit.glyph.ellipsis else kit.cut(a, text, cols);
}

/// The fewest columns a cut branch or directory keeps.
const min_cut = 4;

/// Columns in `room` for a branch `branch` wide and a directory `place`
/// wide: the branch gives way first, down to `min_cut`, then the directory.
fn share(room: u16, branch: u16, place: u16) [2]u16 {
    if (branch + place <= room) return .{ branch, place };
    const b = @min(branch, room, @max(@min(branch, min_cut), room -| place));
    return .{ b, @min(place, room - b) };
}

/// The end of `text` that fits `cols` columns, an ellipsis first when cut.
fn tail(a: A, text: []const u8, cols: u16) ![]const u8 {
    var total = theme.width(text);
    if (total <= cols) return text;
    var it = v.unicode.graphemeIterator(text);
    var from: usize = text.len;
    while (it.next()) |g| {
        if (total + 1 <= cols) {
            from = g.start;
            break;
        }
        total -|= v.gwidth.gwidth(g.bytes(text), .unicode);
    }
    return a.print("{s}{s}", .{ kit.glyph.ellipsis, text[from..] });
}

/// The preview: the selected session's transcript in the cells of the main
/// view, then a rule, its facts and the key hints.
fn paintPreview(s: *Sessions, a: A, win: v.Window, pal: *const theme.Palette, e: *const Index.Entry) !void {
    const room = kit.bottomPanel(win);
    const rows = win.height;
    if (rows < 4) {
        if (s.shown) |tv| tv.forgetLayout();
        return;
    }
    kit.rule(pal, win, rows - 3, pal.border, &.{});
    _ = kit.dim(pal, room, rows - 2, kit.item_x, if (s.shown_facts.len != 0) s.shown_facts else e.when);
    var buf: [7][]const u8 = undefined;
    _ = kit.hints(pal, room, rows - 1, kit.item_x, s.hintItems(&buf), .default);
    const body = win.child(.{ .height = history.bodyHeight(rows) });
    if (s.shown) |tv| {
        if (body.width == s.shown_width) return history.previewInto(tv, &tv.ui.transcript, a, body);
        // Laid out for another width: read again off the TTY thread.
        s.hide();
        s.stale = true;
    }
    // The transcript is still being read.
    _ = kit.dim(pal, room, 1, kit.item_x, "loading");
}
