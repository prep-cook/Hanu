//! /resume: the sessions of this directory, or of every project, newest
//! activity first, to switch to one. A snapshot taken when the picker opens:
//! the current session, any session a running Hanu holds, and any whose
//! launch environment differs from this process's (`--resume` would refuse
//! it) are listed but cannot be chosen. Journals are scanned, not verified;
//! Enter verifies the one it picks (`recheck`). Typing filters by name, ID or
//! first message; Space previews the transcript, Ctrl+R renames, Ctrl+A
//! switches between this directory and all projects, Ctrl+W adds the other
//! worktrees of this repository, and Ctrl+B keeps only the current branch.
//! Everything draws through ui.zig.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const command = @import("command.zig");
const Context = @import("context.zig");
const Doc = @import("render_text.zig");
const View = @import("view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Sessions = @This();

pub const State = enum { free, current, busy, foreign, incomplete, gone, moved };

/// One session as the inventory reports it.
pub const Session = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    first: ?[]const u8 = null,
    role: ?m.Role = null,
    last_ms: ?i64 = null,
    /// The journal's head node when listed: the preview reads up to it.
    head: ?u64 = null,
    /// A running Hanu holds its journal.
    busy: bool = false,
    /// Launched in another stable environment, so `--resume` from here fails.
    foreign: bool = false,
    /// Background tasks are registered and not yet settled.
    bg: bool = false,
    /// The journal's size in bytes.
    size: ?u64 = null,
    /// The project directory's name under the sessions root.
    project: []const u8 = "",
    /// Where it was launched: the first shell directory of its root node.
    launch: ?[]const u8 = null,
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",
    /// No journal: the session never started or its files are gone.
    missing: bool = false,
};

/// One list entry, each display string on one clean line.
pub const Entry = struct {
    id: []const u8,
    name: ?[]const u8,
    first: ?[]const u8,
    role: []const u8,
    head: ?u64 = null,
    /// Last activity, relative to when the picker opened.
    when: []const u8,
    state: State,
    bg: bool = false,
    size: []const u8 = "",
    project: []const u8 = "",
    /// Another project's launch directory; null for this directory's sessions.
    elsewhere: ?[]const u8 = null,
    /// The launch directory with the home directory as `~`.
    place: []const u8 = "",
    /// One of this directory's sessions.
    here: bool = true,
    /// The Git branch, clean for display.
    branch: []const u8 = "",
    /// Raw identities for matching, not display text.
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",

    fn title(e: Entry) []const u8 {
        return e.name orelse e.first orelse "";
    }
};

/// What the list shows and whose session is this one.
pub const Scope = struct {
    current: []const u8,
    now_ms: i64,
    /// This directory's project name under the sessions root.
    here: []const u8 = "",
    home: []const u8 = "",
    /// Every project, not only this directory.
    all: bool = false,
};

pub const Mode = enum { list, preview, rename };

/// Whose sessions the list shows: this directory's, those of every
/// worktree of its repository (Ctrl+W), or every project's (Ctrl+A).
pub const Range = enum { directory, worktrees, projects };

/// What the list shows: a range and, with `branch` (Ctrl+B), only sessions
/// on the current branch.
pub const Filter = struct { range: Range = .directory, branch: bool = false };

arena: std.heap.ArenaAllocator,
entries: []Entry,
filter: Filter = .{},
/// The list holds every project's sessions, not only this directory's.
every: bool = false,
/// The current session's Git branch and common directory, raw, as last
/// known: from its latest launch until a probe of the launch directory
/// reports. Both are empty outside a repository, the branch on a detached HEAD.
known_branch: []const u8 = "",
known_common_dir: []const u8 = "",
/// The values Ctrl+B and Ctrl+W took when pressed, which the list filters by.
branch: []const u8 = "",
common_dir: []const u8 = "",
/// `branch`, clean for the scope line.
branch_name: []const u8 = "",
mode: Mode = .list,
/// Entry indexes the filter keeps, in list order.
visible: std.ArrayList(usize) = .empty,
query_buf: [max_query]u8 = undefined,
query_len: usize = 0,
name_buf: [rt.inventory.max_name]u8 = undefined,
name_len: usize = 0,
/// The selected position in `visible`; null when no entry can be chosen.
sel: ?usize = null,
/// The first entry painted, and the entries the last paint had room for.
top: usize = 0,
page: usize = 1,
reveal: bool = true,
/// The transcript Space opened, the width it is laid out for, and its facts line.
shown: ?*View = null,
shown_width: u16 = 0,
shown_facts: []const u8 = "",
/// The window's width changed since the transcript was laid out: read it again.
stale: bool = false,
/// This directory's name: the last part of the current session's launch directory.
here_name: []const u8 = "",
/// Why the last key did nothing, for the footer.
note: []const u8 = "",

const max_query = 128;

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

/// The sessions under `root`, the sessions root that holds one directory per
/// project: only `scope.here`, or all of them. Each journal is read once;
/// `env` is the fingerprint of this process's launch environment.
pub fn load(gpa: A, io: Io, root: Io.Dir, env: m.BlobHash, scope: Scope) !Sessions {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    var c: Collect = .{ .gpa = gpa, .tmp = ar.allocator(), .env = env, .scope = scope };
    if (scope.all) {
        try rt.inventory.each(io, root, &c);
    } else {
        const dir = try root.openDir(io, scope.here, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try rt.inventory.eachIn(io, dir, scope.here, &c);
    }
    return init(gpa, c.list.items, scope);
}

/// Walk every session directory under `root`, propagating cancellation.
pub const each = rt.inventory.each;

const Collect = struct {
    gpa: A,
    tmp: A,
    env: m.BlobHash,
    scope: Scope,
    list: std.ArrayList(Session) = .empty,

    pub fn visit(c: *Collect, io: Io, project_name: []const u8, id: []const u8, dir: Io.Dir) !void {
        var one = std.heap.ArenaAllocator.init(c.gpa);
        defer one.deinit();
        // Only the head of each journal is read, and only the session Enter
        // picks is verified (`recheck`).
        const sv = try rt.inventory.glance(one.allocator(), io, dir);
        const f = try rt.inventory.summarize(c.tmp, id, &sv, try rt.inventory.readName(one.allocator(), io, dir));
        const own = mem.eql(u8, project_name, c.scope.here) and mem.eql(u8, f.id, c.scope.current);
        const size = try journalSize(io, dir);
        try c.list.append(c.tmp, .{
            .id = f.id,
            .name = f.name,
            .first = f.first_message,
            .role = f.role,
            .head = f.head,
            // The head holds only the oldest nodes; the last write is the newest.
            .last_ms = if (sv.journal_mtime_ms) |t| @max(t, f.last_activity_ms orelse t) else f.last_activity_ms,
            // An unreadable lock counts as held.
            .busy = !own and (rt.inventory.running(io, dir) catch |err| switch (err) {
                error.Canceled => return err,
                else => true,
            }),
            .foreign = !own and !sameEnv(&sv, c.env),
            .bg = if (sv.meta) |md| md.pending_bg.len != 0 else false,
            .size = size,
            .missing = size == null,
            .project = try c.tmp.dupe(u8, project_name),
            .launch = f.launch_path,
            .git_branch = f.git_branch orelse "",
            .git_worktree = f.git_worktree orelse "",
            .git_common_dir = f.git_common_dir orelse "",
        });
    }
};

fn journalSize(io: Io, dir: Io.Dir) !?u64 {
    const f = dir.openFile(io, "session.jsonl", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer f.close(io);
    return (f.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    }).size;
}

/// Why `id` cannot be resumed now, or null when it can. The list is a
/// snapshot that never verifies a journal, so Enter asks again for the one
/// session it would switch to, just before this one ends. `project` is the
/// session's project directory.
pub fn recheck(gpa: A, io: Io, project: Io.Dir, id: []const u8) !?State {
    const dir = project.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .gone,
        else => return err,
    };
    defer dir.close(io);
    if (rt.inventory.running(io, dir) catch |err| switch (err) {
        error.Canceled => return err,
        else => true,
    }) return .busy;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    return if ((try rt.inventory.read(ar.allocator(), io, dir)).complete) null else .incomplete;
}

/// Whether `--resume` run in `launch` finds the session under `project`:
/// the directory still exists and its canonical path still names that project.
pub fn placed(gpa: A, io: Io, launch: []const u8, project: []const u8) bool {
    var dir = Io.Dir.openDirAbsolute(io, launch, .{}) catch return false;
    defer dir.close(io);
    const canon = dir.realPathFileAlloc(io, ".", gpa) catch return false;
    defer gpa.free(canon);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon, &digest, .{});
    return mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), project);
}

/// Mark `id` of `project` as `state`, as a recheck found it, and keep `q` as the filter.
pub fn refresh(s: *Sessions, q: []const u8, project: []const u8, id: []const u8, state: State) !void {
    for (s.entries) |*e| if (mem.eql(u8, e.id, id) and mem.eql(u8, e.project, project)) {
        e.state = state;
    };
    try s.search(q);
}

/// The current session's Git branch and common directory as a probe found
/// them now, in place of its latest launch's.
/// Nothing on screen changes: the next Ctrl+B or Ctrl+W takes them.
pub fn live(s: *Sessions, branch: []const u8, common_dir: []const u8) !void {
    const a = s.arena.allocator();
    s.known_branch = try a.dupe(u8, branch);
    s.known_common_dir = try a.dupe(u8, common_dir);
}

/// Take over the Git values of `old`, the list this one replaces.
pub fn keep(s: *Sessions, old: *const Sessions) !void {
    const a = s.arena.allocator();
    s.known_branch = try a.dupe(u8, old.known_branch);
    s.known_common_dir = try a.dupe(u8, old.known_common_dir);
    s.branch = try a.dupe(u8, old.branch);
    s.common_dir = try a.dupe(u8, old.common_dir);
    s.branch_name = try a.dupe(u8, old.branch_name);
}

/// Filter by `q`, as a fresh list takes over an old one's filter.
pub fn search(s: *Sessions, q: []const u8) !void {
    const n = @min(q.len, max_query);
    mem.copyForwards(u8, s.query_buf[0..n], q[0..n]);
    s.query_len = n;
    try s.refilter();
}

/// `id` of `project` is now named `name`.
/// Show `tv`, the transcript read for `id` of `project` and laid out `width`
/// wide, which this takes, with `facts` below it, if that session is still
/// the one being previewed.
pub fn showTranscript(s: *Sessions, project: []const u8, id: []const u8, tv: *View, width: u16, facts: []const u8) !void {
    const e = s.chosen();
    if (s.mode != .preview or e == null or !mem.eql(u8, e.?.id, id) or !mem.eql(u8, e.?.project, project)) {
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
pub fn previewFacts(a: A, e: *const Entry, nodes: []const *const m.EventNode) ![]const u8 {
    var n: usize = 0;
    for (nodes) |node| switch (node.kind) {
        .user_message => n += 1,
        .model_turn => |t| n += @intFromBool(t.assistant_text.len != 0),
        else => {},
    };
    const sep = if (e.when.len == 0) "" else kit.glyph.sep;
    return a.print("{s}{s}{d} {s}", .{ e.when, sep, n, if (n == 1) "message" else "messages" });
}

pub fn renamed(s: *Sessions, id: []const u8, project: []const u8, name: []const u8) !void {
    for (s.entries) |*e| if (mem.eql(u8, e.id, id) and mem.eql(u8, e.project, project)) {
        e.name = try clean(s.arena.allocator(), name);
    };
    // The new name may no longer match the filter.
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

pub fn init(gpa: A, list: []const Session, scope: Scope) !Sessions {
    var s: Sessions = .{ .arena = .init(gpa), .entries = undefined, .filter = .{ .range = if (scope.all) .projects else .directory }, .every = scope.all };
    errdefer s.deinit();
    const a = s.arena.allocator();
    // The current session before its first message or name is not one to
    // resume, as in Claude Code: a switch away from it removes it.
    var order: std.ArrayList(usize) = .empty;
    for (list, 0..) |src, i| {
        const own = (src.project.len == 0 or mem.eql(u8, src.project, scope.here)) and mem.eql(u8, src.id, scope.current);
        if (own) {
            if (src.launch) |p| s.here_name = (try clean(a, Io.Dir.path.basename(p))) orelse "";
            s.known_branch = try a.dupe(u8, src.git_branch);
            s.known_common_dir = try a.dupe(u8, src.git_common_dir);
        }
        if (own and src.first == null and src.name == null) continue;
        try order.append(a, i);
    }
    mem.sort(usize, order.items, list, newer);
    const entries = try a.alloc(Entry, order.items.len);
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
            .when = try ago(a, src.last_ms, scope.now_ms),
            .state = if (here and mem.eql(u8, src.id, scope.current))
                .current
            else if (src.missing)
                .incomplete
            else if (src.busy)
                .busy
            else if (src.foreign)
                .foreign
            else if (!here and src.launch == null)
                .incomplete
            else
                .free,
            .bg = src.bg,
            .size = try bytes(a, src.size),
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
    s.entries = entries;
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

/// `path` with the home directory as `~`.
fn tilde(a: A, path: []const u8, home: []const u8) ![]const u8 {
    if (command.under(path, home)) |rest| return a.print("~{s}", .{rest});
    return path;
}

/// `512B`, `667.2KB`, `21.4MB`, `1.2GB`; empty when unknown.
pub fn bytes(a: A, size: ?u64) ![]const u8 {
    const n = size orelse return "";
    if (n < 1024) return a.print("{d}B", .{n});
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var x: f64 = @floatFromInt(n);
    var u: usize = 0;
    x /= 1024;
    while (x >= 1024 and u + 1 < units.len) : (u += 1) x /= 1024;
    return a.print("{d:.1}{s}", .{ x, units[u] });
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

pub fn query(s: *const Sessions) []const u8 {
    return s.query_buf[0..s.query_len];
}

/// The name being typed while renaming.
pub fn draft(s: *const Sessions) []const u8 {
    return s.name_buf[0..s.name_len];
}

fn matches(e: Entry, q: []const u8) bool {
    if (q.len == 0) return true;
    for ([_]?[]const u8{ e.name, e.id, e.first }) |field| {
        if (field) |text| if (std.ascii.findIgnoreCase(text, q) != null) return true;
    }
    return false;
}

/// Whether the filter keeps `e`, before the search.
fn shows(s: *const Sessions, e: Entry) bool {
    if (s.filter.branch and !mem.eql(u8, e.git_branch, s.branch)) return false;
    if (s.filter.range == .projects or e.here) return true;
    return s.filter.range == .worktrees and s.common_dir.len != 0 and mem.eql(u8, e.git_common_dir, s.common_dir);
}

/// Rebuild the visible entries; the selection stays on its session while it is shown.
fn refilter(s: *Sessions) !void {
    const kept = s.chosen();
    s.visible.clearRetainingCapacity();
    for (s.entries, 0..) |e, i| if (s.shows(e) and matches(e, s.query())) try s.visible.append(s.arena.allocator(), i);
    s.sel = null;
    if (kept) |old| for (s.visible.items, 0..) |i, p| if (&s.entries[i] == old and s.free(p)) {
        s.sel = p;
    };
    if (s.sel == null) s.sel = s.seek(0, true);
    if (s.sel == null) s.mode = .list;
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

/// Move by `by` entries, landing on the nearest selectable one.
fn step(s: *Sessions, by: i64) void {
    const p = s.sel orelse return;
    const n = s.visible.items.len;
    const down = by > 0;
    const dist: usize = @intCast(@abs(by));
    const to = if (down) @min(n - 1, p +| dist) else p -| dist;
    if (to == p) return;
    // One entry: the next selectable one past the current; a page: the
    // nearest to its target, ahead first.
    s.sel = if (dist == 1)
        (if (down) s.seek(p + 1, true) else if (p == 0) null else s.seek(p - 1, false)) orelse p
    else
        s.seek(to, down) orelse s.seek(to, !down) orelse p;
    s.reveal = true;
}

/// Move the list, or the preview, by one entry or line per wheel step.
pub fn scroll(s: *Sessions, by: i64) void {
    switch (s.mode) {
        .preview => if (s.shown) |tv| tv.scroll(by),
        // The draft belongs to the row being renamed: it stays put.
        .rename => {},
        .list => {
            s.reveal = false;
            s.top = if (by < 0) s.top -| 1 else s.top +| 1;
        },
    }
}

/// Whether the last paint showed the selection.
fn inView(s: *const Sessions) bool {
    const p = s.sel orelse return false;
    return p >= s.top and p < s.top + s.page;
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
    scope: Filter,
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
    const e = s.chosen() orelse return null;
    return .{ .id = e.id, .project = e.project, .elsewhere = e.elsewhere, .head = e.head };
}

fn open(s: *const Sessions) Action {
    return if (s.pick()) |p| .{ .open = p } else .none;
}

/// Show `f`: at once when the list holds the sessions it needs, or ask for
/// every project's once.
fn refine(s: *Sessions, f: Filter) !Action {
    if (f.range != .directory and !s.every) return .{ .scope = f };
    s.filter = f;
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
    // A key acts on the selection: bring it back into view. One the wheel
    // scrolled away is not acted on until it shows again.
    const hidden = !s.reveal and !s.inView();
    s.reveal = true;
    if (!pasted) {
        switch (k.codepoint) {
            // Esc clears the search first, then closes.
            v.Key.escape => {
                if (s.query_len == 0) return .close;
                s.query_len = 0;
                try s.refilter();
                return .none;
            },
            v.Key.enter => return if (hidden) .none else s.open(),
            v.Key.up => s.step(-1),
            v.Key.down => s.step(1),
            v.Key.page_up => s.step(-@as(i64, @intCast(s.page))),
            v.Key.page_down => s.step(@intCast(s.page)),
            v.Key.home => s.step(std.math.minInt(i32)),
            v.Key.end => s.step(std.math.maxInt(i32)),
            v.Key.backspace => {
                s.query_len = lastGrapheme(s.query());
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
            s.query_len = 0;
            try s.refilter();
        }
        var f = s.filter;
        if (k.matches('a', .{ .ctrl = true })) {
            f.range = if (f.range == .projects) .directory else .projects;
            return s.refine(f);
        }
        if (k.matches('b', .{ .ctrl = true })) {
            f.branch = !f.branch;
            if (f.branch) {
                if (s.known_branch.len == 0) {
                    s.note = if (s.known_common_dir.len == 0) "No current branch: not a Git repository" else "No current branch: HEAD is detached";
                    return .none;
                }
                s.branch = s.known_branch;
                s.branch_name = (try clean(s.arena.allocator(), s.branch)) orelse "";
            }
            return s.refine(f);
        }
        if (k.matches('w', .{ .ctrl = true })) {
            f.range = if (f.range == .worktrees) .directory else .worktrees;
            if (f.range == .worktrees) {
                if (s.known_common_dir.len == 0) {
                    s.note = "No other worktrees: not a Git repository";
                    return .none;
                }
                s.common_dir = s.known_common_dir;
            }
            return s.refine(f);
        }
        if (k.matches('r', .{ .ctrl = true })) if (s.chosen()) |e| {
            const name = e.name orelse "";
            const n = @min(name.len, s.name_buf.len);
            @memcpy(s.name_buf[0..n], name[0..n]);
            s.name_len = n;
            s.mode = .rename;
        };
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
    }
    if (typed(k, &s.query_buf, &s.query_len)) try s.refilter();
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
        else => if (s.shown) |tv| switch (k.codepoint) {
            v.Key.up => tv.scroll(-1),
            v.Key.down => tv.scroll(1),
            v.Key.page_up => tv.scroll(-@as(i64, @intCast(tv.page_size))),
            v.Key.page_down => tv.scroll(@intCast(tv.page_size)),
            v.Key.home => tv.home(),
            v.Key.end => tv.end(),
            else => {},
        },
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
                if (!rt.inventory.validName(s.draft())) {
                    s.note = "Invalid name: use " ++ rt.inventory.name_rule;
                    return .none;
                }
                s.mode = .list;
                const p = s.pick() orelse return .none;
                return .{ .rename = .{ .pick = p, .name = s.draft() } };
            },
            v.Key.backspace => {
                s.name_len = lastGrapheme(s.draft());
                return .none;
            },
            else => {},
        }
        if (k.matches('u', .{ .ctrl = true })) s.name_len = 0;
        if (k.mods.ctrl or k.mods.alt or k.mods.super) return .none;
    }
    _ = typed(k, &s.name_buf, &s.name_len);
    return .none;
}

/// Where the last grapheme of `text` starts.
fn lastGrapheme(text: []const u8) usize {
    var it = v.unicode.graphemeIterator(text);
    var start: usize = 0;
    while (it.next()) |g| start = g.start;
    return start;
}

/// Append the key's printable text to `buf`; false when nothing joins it.
/// Text with a line break, as a paste can carry, is not typed at all.
fn typed(k: v.Key, buf: []u8, len: *usize) bool {
    var one: [4]u8 = undefined;
    const printable = (k.codepoint >= 0x20 and k.codepoint < 0x7f) or (k.codepoint >= 0xa0 and (k.codepoint < 57344 or k.codepoint > 63743));
    const text = k.text orelse if (printable)
        one[0..(std.unicode.utf8Encode(k.codepoint, &one) catch return false)]
    else
        return false;
    if (text.len == 0 or len.* + text.len > buf.len) return false;
    for (text) |b| if (b < 0x20 or b == 0x7f) return false;
    @memcpy(buf[len.*..][0..text.len], text);
    len.* += text.len;
    return true;
}

fn stateText(st: State) []const u8 {
    return switch (st) {
        .free => "",
        .current => "current",
        .busy => "in use",
        .foreign => "other env",
        .incomplete => "incomplete",
        .gone => "removed",
        .moved => "moved",
    };
}

/// The footer's key hints, in Claude Code's words, built in `buf`.
fn hintItems(s: *const Sessions, buf: *[7][]const u8) []const []const u8 {
    return switch (s.mode) {
        .list => if (s.visible.items.len == 0 and s.query_len != 0) &.{"esc to clear"} else list: {
            buf.* = .{
                "space to preview",
                "enter to resume",
                if (s.filter.range == .projects) "ctrl+a to show this directory" else "ctrl+a to show all projects",
                if (s.filter.branch) "ctrl+b to show all branches" else "ctrl+b to only show current branch",
                if (s.filter.range == .worktrees) "ctrl+w to show this worktree" else "ctrl+w to show all worktrees",
                "ctrl+r to rename",
                if (s.query_len != 0) "esc to clear" else "esc to close",
            };
            break :list buf;
        },
        .preview => &.{ "↑/↓ to scroll", "enter to resume", "esc to go back" },
        .rename => &.{ "enter to save", "esc to cancel" },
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
    if (s.mode == .preview) if (s.chosen()) |e| return s.paintPreview(a, win, pal, e);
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
        if (s.query_len == 0) {
            _ = pal.write(room, lay.search, x, "type to search", .{ .fg = pal.muted });
            if (s.mode == .list) win.showCursor(x, lay.search);
        } else {
            const q = pal.write(room, lay.search, x, s.query(), .{ .fg = pal.text });
            if (s.mode == .list and q < room.width) win.showCursor(q, lay.search);
        }
    }
    const rows = lay.end -| lay.top;
    s.page = @max(1, (rows + 1) / entry_rows);
    const n = s.visible.items.len;
    if (s.reveal) if (s.sel) |p| {
        if (p >= s.top + s.page) s.top = p + 1 - s.page;
        s.top = @min(s.top, p);
    };
    s.top = @min(s.top, n -| s.page);
    // The wheel moved the list past the selection: the selection follows into view.
    if (!s.reveal) if (s.sel) |p| if (p < s.top or p >= s.top + s.page) {
        const down = p < s.top;
        if (s.seek(if (down) s.top else s.top + s.page - 1, down)) |q| if (q >= s.top and q < s.top + s.page) {
            s.sel = q;
        };
    };
    if (n == 0 and s.query_len != 0) {
        if (lay.top -| 1 > lay.search and lay.top -| 1 < lay.footer)
            _ = pal.write(room, lay.top - 1, kit.item_x, try a.print("No sessions match \"{s}\".", .{s.query()}), .{ .fg = pal.subtle });
        return;
    }
    if (lay.scope) |y| if (y < lay.footer) {
        const x = kit.item_x + 2;
        const scope = if (s.filter.range == .projects) "all projects" else s.here_name;
        const text = if (!s.filter.branch) scope else if (scope.len == 0) s.branch_name else text: {
            const cut = share(room.width -| x -| theme.width(kit.glyph.sep), theme.width(s.branch_name), theme.width(scope));
            break :text try a.print("{s}{s}{s}", .{ try head(a, scope, cut[1]), kit.glyph.sep, try head(a, s.branch_name, cut[0]) });
        };
        _ = kit.dim(pal, room, y, x, text);
    };
    if (n == 0 and lay.top < lay.end) _ = kit.dim(pal, room, lay.top, kit.item_x + 2, "no sessions");
    for (s.top..n) |p| {
        if (p - s.top >= s.page) break;
        const y = lay.top + @as(u16, @intCast((p - s.top) * entry_rows));
        if (y >= lay.end) break;
        const active = s.sel == p;
        try s.paintEntry(a, room, pal, y, lay.end, s.entries[s.visible.items[p]], active, if (active and s.mode == .rename) s.draft() else null);
    }
}

/// One entry: the name or first message, then its facts dim below: the
/// time, the Git branch, the size and the rest. Cut
/// text is built in `a`, the frame's arena: the screen keeps the slices.
fn paintEntry(s: *const Sessions, a: A, w: v.Window, pal: *const theme.Palette, y: u16, end: u16, e: Entry, active: bool, editing: ?[]const u8) !void {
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
    const state = stateText(e.state);
    const place = if (s.filter.range == .directory) "" else e.place;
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
        .{ if (cut[0] < 2) "" else try head(a, e.branch, cut[0]), dim },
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

/// The fewest columns a cut branch or directory keeps.
const min_cut = 4;

/// Columns in `room` for a branch `branch` wide and a directory `place`
/// wide: the branch gives way first, down to `min_cut`, then the directory.
fn share(room: u16, branch: u16, place: u16) [2]u16 {
    if (branch + place <= room) return .{ branch, place };
    const b = @min(branch, room, @max(@min(branch, min_cut), room -| place));
    return .{ b, @min(place, room - b) };
}

/// The start of `text` that fits `cols` columns, an ellipsis last when cut.
fn head(a: A, text: []const u8, cols: u16) ![]const u8 {
    if (theme.width(text) <= cols) return text;
    var it = v.unicode.graphemeIterator(text);
    var used: u16 = 0;
    var end: usize = 0;
    while (it.next()) |g| {
        const n = v.gwidth.gwidth(g.bytes(text), .unicode);
        if (used + n + 1 > cols) break;
        used += n;
        end = g.start + g.len;
    }
    return a.print("{s}{s}", .{ text[0..end], kit.glyph.ellipsis });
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
fn paintPreview(s: *Sessions, a: A, win: v.Window, pal: *const theme.Palette, e: *const Entry) !void {
    const room = kit.bottomPanel(win);
    const rows = win.height;
    if (rows < 4) return;
    kit.rule(pal, win, rows - 3, pal.border, &.{});
    _ = kit.dim(pal, room, rows - 2, kit.item_x, if (s.shown_facts.len != 0) s.shown_facts else e.when);
    var buf: [7][]const u8 = undefined;
    _ = kit.hints(pal, room, rows - 1, kit.item_x, s.hintItems(&buf), .default);
    const body = win.child(.{ .height = rows - 3 });
    if (s.shown) |tv| {
        if (body.width == s.shown_width) return tv.previewInto(a, body);
        // Laid out for another width: read again off the TTY thread.
        s.hide();
        s.stale = true;
    }
    // The transcript is still being read.
    _ = kit.dim(pal, room, 1, kit.item_x, "loading");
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

/// The row painted at `y` as one text, every row of the window joined by newlines.
fn screenText(a: A, w: v.Window) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..w.height) |y| {
        try out.appendSlice(a, try rowText(a, w, @intCast(y)));
        try out.append(a, '\n');
    }
    return out.items;
}

const hour = std.time.ms_per_hour;
/// 2026-12-16 12:00 UTC.
const noon: i64 = 1_797_422_400_000;

/// Seven sessions: the current one, one held by another Hanu, one from
/// another launch environment, one named, one without a turn, and two plain
/// ones, given oldest first.
fn sample() [7]Session {
    return .{
        .{ .id = "away0001", .first = "started in another shell", .role = .agent, .last_ms = noon - 4 * hour, .foreign = true },
        .{ .id = "0000old0", .first = "port the exporter", .role = .agent, .last_ms = noon - 3 * std.time.ms_per_day, .size = 21_400_000 },
        .{ .id = "busy1234aaaa", .first = "review PR 12", .role = .advisor, .last_ms = noon - 2 * hour, .busy = true },
        .{ .id = "named567", .name = "billing split", .first = "split the billing module", .role = .agent, .last_ms = noon - 5 * hour, .bg = true, .size = 683_213 },
        .{ .id = "fresh999", .role = .agent, .last_ms = noon - 30 * std.time.ms_per_min },
        .{ .id = "me000000", .first = "fix the \x1b[31mflaky\x1b[0m test\nsecond line", .role = .agent, .last_ms = noon, .size = 512, .launch = "/home/zakk/code/billing", .git_branch = "topic" },
        .{ .id = "plain222", .first = "write the README", .role = .advisor, .last_ms = noon - 10 * std.time.ms_per_min, .size = 2048 },
    };
}

const local: Scope = .{ .current = "me000000", .now_ms = noon };

fn ids(s: *const Sessions, a: A) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.visible.items) |i| {
        if (out.items.len != 0) try out.append(a, ' ');
        try out.appendSlice(a, s.entries[i].id);
    }
    return out.items;
}

fn press(s: *Sessions, cp: u21) !Action {
    return s.key(.{ .codepoint = cp }, false);
}

fn ctrl(s: *Sessions, c: u21) !Action {
    return s.key(.{ .codepoint = c, .mods = .{ .ctrl = true } }, false);
}

fn typeText(s: *Sessions, text: []const u8) !void {
    for (text) |c| _ = try s.key(.{ .codepoint = c, .text = &.{c} }, false);
}

test "resume picker: entries own the Git fields from the latest launch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = testing.io;
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", testing.environ.getPosix("PATH") orelse return error.NoPath);
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "topic" },
        &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-q", "--allow-empty", "-m", "initial" },
    }) |argv| {
        const result = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .environ_map = &env });
        try testing.expect(result.term.success());
    }
    const dir = try tmp.dir.createDirPathOpen(io, "here/saved", .{});
    defer dir.close(io);
    var run = try rt.init(testing.allocator, io, dir, &env, cwd, .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "m",
        .session_id = "saved",
    }, false, .{});
    run.deinit();
    var s = try load(testing.allocator, io, tmp.dir, try rt.fingerprint(a, &env), .{ .current = "cur", .here = "here", .now_ms = noon });
    defer s.deinit();
    const entry = s.chosen().?;
    try testing.expectEqualStrings("topic", entry.git_branch);
    try testing.expectEqualStrings(cwd, entry.git_worktree);
    try testing.expectEqualStrings(try a.print("{s}/.git", .{cwd}), entry.git_common_dir);
    try testing.expect(mem.find(u8, try previewFacts(a, entry, &.{}), "topic") == null);
}

test "resume picker: newest first, the current session marked and skipped, clean titles" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try testing.expectEqualStrings("me000000 plain222 fresh999 busy1234aaaa away0001 named567 0000old0", try ids(&s, a));
    try testing.expectEqual(State.current, s.entries[0].state);
    try testing.expectEqualStrings("fix the flaky test second line", s.entries[0].title());
    // The selection starts on the newest session that is not this one.
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    // Equal times order by id.
    const tied = [_]Session{ .{ .id = "b", .last_ms = 5 }, .{ .id = "a", .last_ms = 5 }, .{ .id = "c" } };
    var t2 = try init(testing.allocator, &tied, .{ .current = "x", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqualStrings("a b c", try ids(&t2, a));
}

test "resume picker: sessions in use are never selected; Enter opens the selection, Esc closes" {
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try testing.expectEqual(State.busy, s.entries[3].state);
    try testing.expectEqual(State.foreign, s.entries[4].state);
    _ = try press(&s, v.Key.down);
    try testing.expectEqualStrings("fresh999", s.chosen().?.id);
    // Down skips the session in use and the one from another environment.
    _ = try press(&s, v.Key.down);
    try testing.expectEqualStrings("named567", s.chosen().?.id);
    _ = try press(&s, v.Key.up);
    try testing.expectEqualStrings("fresh999", s.chosen().?.id);
    // Up stops below the current session; End and Home reach the ends.
    _ = try press(&s, v.Key.up);
    _ = try press(&s, v.Key.up);
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    _ = try press(&s, v.Key.end);
    try testing.expectEqualStrings("0000old0", s.chosen().?.id);
    _ = try press(&s, v.Key.home);
    try testing.expectEqualStrings("plain222", s.chosen().?.id);
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("plain222", act.open.id);
    try testing.expectEqual(null, act.open.elsewhere);
    try testing.expectEqual(Action.close, try press(&s, v.Key.escape));
    // Only sessions that cannot be chosen: Enter, Space and Ctrl+R do nothing.
    const stuck = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = 9 }, .{ .id = "held", .last_ms = 5, .busy = true } };
    var t2 = try init(testing.allocator, &stuck, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqual(null, t2.chosen());
    _ = try press(&t2, v.Key.down);
    try testing.expectEqual(Action.none, try press(&t2, v.Key.enter));
    _ = try press(&t2, v.Key.space);
    _ = try ctrl(&t2, 'r');
    try testing.expectEqual(Mode.list, t2.mode);
}

test "resume picker: typing filters by name, id or first message; Backspace and Ctrl+U widen it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try typeText(&s, "BILL");
    try testing.expectEqualStrings("named567", try ids(&s, a));
    try testing.expectEqualStrings("named567", s.chosen().?.id);
    _ = try press(&s, v.Key.backspace);
    _ = try ctrl(&s, 'u');
    try testing.expectEqualStrings("", s.query());
    try testing.expectEqual(7, s.visible.items.len);
    // By id, and by the first message of a named session.
    for ("fresh") |c| _ = try press(&s, c);
    try testing.expectEqualStrings("fresh999", try ids(&s, a));
    _ = try ctrl(&s, 'u');
    _ = try s.key(.{ .codepoint = 'x', .text = "split the" }, true);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    // No match: nothing to open; a pasted line break is not typed.
    _ = try press(&s, 'z');
    try testing.expectEqual(0, s.visible.items.len);
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    _ = try s.key(.{ .codepoint = 'x', .text = "a\nb" }, true);
    try testing.expectEqualStrings("split thez", s.query());
    // The selection stays on its session while the filter keeps it.
    // Esc clears the search first, then closes.
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqualStrings("", s.query());
    try testing.expectEqual(Action.close, try press(&s, v.Key.escape));
    _ = try press(&s, v.Key.end);
    _ = try press(&s, 'o');
    try testing.expectEqualStrings("0000old0", s.chosen().?.id);
}

test "resume picker: relative times, then the date; sizes" {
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
    try testing.expectEqualStrings("512B", try bytes(a, 512));
    try testing.expectEqualStrings("667.2KB", try bytes(a, 683_213));
    try testing.expectEqualStrings("21.4MB", try bytes(a, 22_439_526));
    try testing.expectEqualStrings("", try bytes(a, null));
}

test "resume picker: two-line entries, the title, the search and scope lines and Claude Code's key hints" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    const w = try testWindow(a, 120, 30);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings(kit.glyph.edge, w.readCell(0, 0).?.char.grapheme);
    try testing.expectEqualStrings("  Resume session", try rowText(a, w, 1));
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " type to search", try rowText(a, w, 3));
    // The scope: this directory's name, from the current session's launch directory.
    try testing.expectEqualStrings("    billing", try rowText(a, w, 4));
    try testing.expectEqual(pal.muted, w.readCell(4, 4).?.style.fg);
    // Entry rows: the title, then the facts, then a blank row.
    try testing.expectEqualStrings("    fix the flaky test second line", try rowText(a, w, 6));
    // Line 2: the time, the Git branch, then the size.
    try testing.expectEqualStrings("    now · topic · 512B · current", try rowText(a, w, 7));
    try testing.expectEqualStrings("", try rowText(a, w, 8));
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " write the README", try rowText(a, w, 9));
    try testing.expectEqualStrings("    10m ago · advisor · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqual(pal.focus, w.readCell(4, 9).?.style.fg);
    try testing.expectEqual(pal.muted, w.readCell(4, 10).?.style.fg);
    try testing.expectEqualStrings("    30m ago", try rowText(a, w, 13));
    try testing.expectEqualStrings("    review PR 12", try rowText(a, w, 15));
    try testing.expectEqualStrings("    2h ago · advisor · in use", try rowText(a, w, 16));
    try testing.expectEqual(pal.muted, w.readCell(4, 15).?.style.fg);
    try testing.expectEqualStrings("    4h ago · other env", try rowText(a, w, 19));
    try testing.expectEqualStrings("    billing split", try rowText(a, w, 21));
    try testing.expectEqualStrings("    5h ago · 667.2KB · bg", try rowText(a, w, 22));
    try testing.expectEqualStrings("    Dec 13 · 20.4MB", try rowText(a, w, 25));
    try testing.expectEqualStrings("  space to preview · enter to resume · ctrl+a to show all projects · ctrl+b to only show current branch", try rowText(a, w, 28));
    try testing.expectEqualStrings("  ctrl+w to show all worktrees · ctrl+r to rename · esc to close", try rowText(a, w, 29));
    // At 80 columns the hints wrap at whole pairs.
    const narrow = try testWindow(a, 80, 30);
    try s.render(a, narrow, pal, "");
    try testing.expectEqualStrings("  space to preview · enter to resume · ctrl+a to show all projects", try rowText(a, narrow, 27));
    try testing.expectEqualStrings("  ctrl+b to only show current branch · ctrl+w to show all worktrees", try rowText(a, narrow, 28));
    try testing.expectEqualStrings("  ctrl+r to rename · esc to close", try rowText(a, narrow, 29));
    // A search shows on its line.
    _ = try s.key(.{ .codepoint = 'r', .text = "readme" }, true);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " readme", try rowText(a, w, 3));
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " write the README", try rowText(a, w, 6));
}

test "resume picker: a CJK title is cut on a whole character at 40, 80 and 120 columns" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const long = "訓練鬥地主模型，AI翻譯軟件固定API版，再把整個專案的測試全部跑一遍並且整理成報告給大家看看";
    const list = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon }, .{ .id = "cjk", .name = long, .last_ms = noon - hour, .size = 1 << 20 } };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    for ([_]u16{ 40, 80, 120 }) |width| {
        // At 40 columns the key hints take five rows.
        const w = try testWindow(a, width, 20);
        try s.render(a, w, pal, "");
        const row = try rowText(a, w, 9);
        try testing.expect(mem.startsWith(u8, row, "  " ++ kit.glyph.select ++ " 訓練鬥地主模型"));
        // The title ends before the last column, on an ellipsis when cut, and no wide glyph is split.
        try testing.expect(theme.width(row) <= width - 1);
        try testing.expectEqual(width < 120, mem.endsWith(u8, row, kit.glyph.ellipsis));
        var x: u16 = 0;
        while (x < width) : (x += 1) {
            const cell = w.readCell(x, 9).?;
            if (cell.char.width == 2) try testing.expect(x + 1 < width - 1);
        }
        try testing.expectEqualStrings("    1h ago · 1.0MB", try rowText(a, w, 10));
    }
}

test "resume picker: a long list scrolls with the selection and keeps it in view" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "");
    // Rows 6 to 20 hold five entries of three rows.
    try testing.expectEqual(5, s.page);
    const selected = struct {
        fn row(al: A, win: v.Window, id: []const u8) !?u16 {
            for (0..win.height) |y| {
                const text = try rowText(al, win, @intCast(y));
                if (mem.startsWith(u8, text, "  " ++ kit.glyph.select ++ " task ") and mem.endsWith(u8, text, id[1..])) return @intCast(y);
            }
            return null;
        }
    };
    for ([_]u21{ v.Key.page_down, v.Key.page_down, v.Key.down, v.Key.end, v.Key.page_up, v.Key.home }) |c| {
        _ = try press(&s, c);
        try s.render(a, w, pal, "");
        const y = (try selected.row(a, w, s.chosen().?.id)) orelse return error.SelectionOffScreen;
        try testing.expect(y >= 6 and y < 21);
    }
    _ = try press(&s, v.Key.end);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("s29", s.chosen().?.id);
    try testing.expectEqual(25, s.top);
}

test "resume picker: Space previews the whole transcript in the main view's cells; Esc goes back, Enter resumes" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    try typeText(&s, "bill");
    const act = try press(&s, v.Key.space);
    try testing.expectEqual(Mode.preview, s.mode);
    try testing.expectEqualStrings("named567", act.preview.id);
    try testing.expectEqualStrings("bill", s.query());
    const nodes = [_]m.EventNode{
        .{ .id = @fromBackingInt(@intCast(1)), .parent_id = @fromBackingInt(@intCast(0)), .kind = .{ .user_message = .{ .text = "split the billing module" } } },
        .{ .id = @fromBackingInt(@intCast(2)), .parent_id = @fromBackingInt(@intCast(1)), .kind = .{ .model_turn = .{ .assistant_text = "Done: invoices and payments are apart." } } },
        .{ .id = @fromBackingInt(@intCast(3)), .parent_id = @fromBackingInt(@intCast(2)), .kind = .{ .user_message = .{ .text = "now run the billing suite" } } },
        .{ .id = @fromBackingInt(@intCast(4)), .parent_id = @fromBackingInt(@intCast(3)), .kind = .{ .model_turn = .{ .assistant_text = "All 48 tests pass." } } },
    };
    const tv = try testing.allocator.create(View);
    tv.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    const refs = [_]*const m.EventNode{ &nodes[0], &nodes[1], &nodes[2], &nodes[3] };
    try tv.replay(&refs);
    try s.showTranscript("", "named567", tv, 80, try previewFacts(a, s.chosen().?, &refs));
    const w = try testWindow(a, 80, 20);
    try s.render(a, w, pal, "");
    const text = try screenText(a, w);
    try testing.expect(mem.find(u8, text, "split the billing module") != null);
    try testing.expect(mem.find(u8, text, "All 48 tests pass.") != null);
    try testing.expectEqualStrings(kit.glyph.rule, w.readCell(0, 17).?.char.grapheme);
    try testing.expectEqualStrings("  5h ago · 4 messages", try rowText(a, w, 18));
    try testing.expectEqualStrings("  ↑/↓ to scroll · enter to resume · esc to go back", try rowText(a, w, 19));
    // Typing does not reach the search; Esc returns to the list and drops the transcript.
    _ = try press(&s, 'x');
    try testing.expectEqualStrings("bill", s.query());
    _ = try press(&s, v.Key.up);
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqual(Mode.list, s.mode);
    try testing.expectEqual(null, s.shown);
    // A transcript read for a session no longer previewed is dropped.
    const late = try testing.allocator.create(View);
    late.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    try s.showTranscript("", "named567", late, 80, "");
    try testing.expectEqual(null, s.shown);
    _ = try press(&s, v.Key.space);
    try testing.expectEqualStrings("named567", (try press(&s, v.Key.enter)).open.id);
}

test "resume picker: Ctrl+R renames the selection in place; Enter saves a valid name, Esc cancels" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    // An unnamed session starts empty; Esc leaves it as it was.
    _ = try ctrl(&s, 'r');
    try testing.expectEqual(Mode.rename, s.mode);
    try testing.expectEqualStrings("", s.draft());
    try typeText(&s, "docs");
    try testing.expectEqualStrings("", s.query());
    try testing.expectEqual(Action.none, try press(&s, v.Key.escape));
    try testing.expectEqual(Mode.list, s.mode);
    try testing.expectEqualStrings("write the README", s.chosen().?.title());
    // A named one starts from its name; the editor takes line 1.
    try typeText(&s, "bill");
    _ = try ctrl(&s, 'r');
    try testing.expectEqualStrings("billing split", s.draft());
    for (0..6) |_| _ = try press(&s, v.Key.backspace);
    try typeText(&s, "v2");
    const w = try testWindow(a, 80, 20);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  " ++ kit.glyph.select ++ " billingv2", try rowText(a, w, 6));
    try testing.expectEqualStrings("  enter to save · esc to cancel", try rowText(a, w, 19));
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("named567", act.rename.pick.id);
    try testing.expectEqualStrings("billingv2", act.rename.name);
    try testing.expectEqual(Mode.list, s.mode);
    try s.renamed("named567", "", "billingv2");
    try testing.expectEqualStrings("billingv2", s.chosen().?.title());
    // A name the rule refuses stays in the editor with the rule in the footer.
    _ = try ctrl(&s, 'r');
    _ = try ctrl(&s, 'u');
    try typeText(&s, " padded");
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    try testing.expectEqual(Mode.rename, s.mode);
    try s.render(a, w, pal, "");
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 19), "  Invalid name: use 1 to 64 bytes"));
    // A session another Hanu took meanwhile: the app refuses and marks it.
    _ = try press(&s, v.Key.escape);
    try s.refresh(s.query(), "", "named567", .busy);
    try testing.expectEqual(null, s.chosen());
}

test "resume picker: Ctrl+A asks for every project; entries elsewhere show their directory, cut from the left" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    try testing.expectEqual(Action{ .scope = .{ .range = .projects } }, blk: {
        const one = sample();
        var s = try init(testing.allocator, &one, local);
        defer s.deinit();
        break :blk try ctrl(&s, 'a');
    });
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/home/zakk/code/Hanu", .last_ms = noon },
        .{ .id = "near", .first = "here too", .project = "aaaa", .launch = "/home/zakk/code/Hanu", .last_ms = noon - hour },
        .{ .id = "far", .first = "train the model", .project = "bbbb", .launch = "/home/zakk/work/a-very-long-project-directory-name/sub", .last_ms = noon - 2 * hour },
        .{ .id = "lost", .first = "no root", .project = "cccc", .last_ms = noon - 3 * hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .home = "/home/zakk", .all = true });
    defer s.deinit();
    try testing.expectEqual(State.current, s.entries[0].state);
    try testing.expectEqual(null, s.entries[1].elsewhere);
    try testing.expectEqualStrings("/home/zakk/work/a-very-long-project-directory-name/sub", s.entries[2].elsewhere.?);
    // Without a launch directory a session elsewhere cannot be resumed.
    try testing.expectEqual(State.incomplete, s.entries[3].state);
    const w = try testWindow(a, 120, 20);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  Resume session", try rowText(a, w, 1));
    try testing.expectEqualStrings("    all projects", try rowText(a, w, 4));
    try testing.expectEqualStrings("    1h ago · ~/code/Hanu", try rowText(a, w, 10));
    try testing.expectEqualStrings("    2h ago · ~/work/a-very-long-project-directory-name/sub", try rowText(a, w, 13));
    try testing.expect(mem.find(u8, try rowText(a, w, 18), "ctrl+a to show this directory") != null);
    const narrow = try testWindow(a, 40, 20);
    try s.render(a, narrow, pal, "");
    const cut_row = try rowText(a, narrow, 13);
    try testing.expectEqualStrings("    2h ago · " ++ kit.glyph.ellipsis ++ "oject-directory-name/sub", cut_row);
    // It ends at the right margin.
    try testing.expectEqual(38, theme.width(cut_row));
    _ = try press(&s, v.Key.down);
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("far", act.open.id);
    try testing.expectEqualStrings("bbbb", act.open.project);
    try testing.expectEqualStrings("/home/zakk/work/a-very-long-project-directory-name/sub", act.open.elsewhere.?);
}

test "resume picker: an empty list, a search that matches nothing, and a tiny window" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var s = try init(testing.allocator, &.{}, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    for ([_]u21{ v.Key.down, v.Key.up, v.Key.page_down, v.Key.end, v.Key.backspace, v.Key.space }) |c| _ = try press(&s, c);
    _ = try ctrl(&s, 'r');
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    const w = try testWindow(a, 40, 14);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    no sessions", try rowText(a, w, 6));
    const list = sample();
    var t2 = try init(testing.allocator, &list, local);
    defer t2.deinit();
    _ = try t2.key(.{ .codepoint = 'q', .text = "qqq" }, true);
    const wide = try testWindow(a, 80, 14);
    try t2.render(a, wide, pal, "");
    try testing.expectEqualStrings("  " ++ kit.glyph.search ++ " qqq", try rowText(a, wide, 3));
    try testing.expectEqualStrings("", try rowText(a, wide, 4));
    try testing.expectEqualStrings("  No sessions match \"qqq\".", try rowText(a, wide, 5));
    try testing.expectEqualStrings("  esc to clear", try rowText(a, wide, 13));
    for ([_]u16{ 1, 2, 3, 5, 8 }) |rows| try t2.render(a, try testWindow(a, 20, rows), pal, "");
}

test "resume picker: a recheck marks only its own project's session when two share an id" {
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/w/a", .last_ms = noon },
        .{ .id = "dup", .first = "here", .project = "aaaa", .launch = "/w/a", .last_ms = noon - hour },
        .{ .id = "dup", .first = "there", .project = "bbbb", .launch = "/w/b", .last_ms = noon - 2 * hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer s.deinit();
    try s.refresh("", "bbbb", "dup", .busy);
    try testing.expectEqual(State.free, s.entries[1].state);
    try testing.expectEqual(State.busy, s.entries[2].state);
    try testing.expectEqualStrings("here", s.chosen().?.title());
}

test "resume picker: a renamed session the filter no longer matches leaves the list" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    // Pasted: a typed space would open the preview.
    _ = try s.key(.{ .codepoint = 'x', .text = "billing s" }, true);
    try testing.expectEqualStrings("named567", try ids(&s, a));
    try s.renamed("named567", "", "ledger");
    try testing.expectEqualStrings("", try ids(&s, a));
    try testing.expectEqual(null, s.chosen());
}

test "resume picker: long launch directories cut in a narrow window each keep their own text" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/home/zakk/alpha-project-with-a-long-name/src", .last_ms = noon },
        .{ .id = "far", .first = "train", .project = "bbbb", .launch = "/srv/beta-service-with-another-long-name/api", .last_ms = noon - hour },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer s.deinit();
    const w = try testWindow(a, 40, 20);
    try s.render(a, w, pal, "");
    const one = try rowText(a, w, 7);
    const two = try rowText(a, w, 10);
    try testing.expect(mem.endsWith(u8, one, "long-name/src"));
    try testing.expect(mem.endsWith(u8, two, "long-name/api"));
}

test "resume picker: the wheel keeps the selection in view, the facts line, a missing journal cannot be chosen" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "");
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "");
    _ = try ctrl(&s, 'r');
    try s.render(a, w, pal, "");
    var editing = false;
    for (5..21) |y| editing = editing or mem.eql(u8, try rowText(a, w, @intCast(y)), "  " ++ kit.glyph.select ++ "");
    try testing.expect(editing);
    // The facts: time, state and directory.
    const long = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/w/a", .last_ms = noon },
        .{ .id = "x", .first = "x", .project = "aaaa", .launch = "/w/a", .busy = true, .last_ms = noon - hour },
    };
    var t2 = try init(testing.allocator, &long, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = true });
    defer t2.deinit();
    const narrow = try testWindow(a, 80, 16);
    try t2.render(a, narrow, pal, "");
    const facts = try rowText(a, narrow, 10);
    try testing.expectEqualStrings("    1h ago · in use · /w/a", facts);
    // No journal: listed, never selected.
    const gone = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon }, .{ .id = "nojournal", .first = "lost", .last_ms = 1, .missing = true } };
    var t3 = try init(testing.allocator, &gone, .{ .current = "me", .now_ms = noon });
    defer t3.deinit();
    try testing.expectEqual(State.incomplete, t3.entries[1].state);
    try testing.expectEqual(null, t3.chosen());
}

test "resume picker: the wheel never moves a rename to another session" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "");
    _ = try ctrl(&s, 'r');
    try typeText(&s, "kept");
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "");
    const act = try press(&s, v.Key.enter);
    try testing.expectEqualStrings("s01", act.rename.pick.id);
    try testing.expectEqualStrings("kept", act.rename.name);
}

test "resume picker: Enter does nothing while the wheel has scrolled the selection out of view" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    // Two free sessions on top, then only sessions another Hanu holds.
    var list: [30]Session = undefined;
    for (&list, 0..) |*e, i| e.* = .{ .id = try a.print("s{d:0>2}", .{i}), .first = try a.print("task {d:0>2}", .{i}), .last_ms = noon - @as(i64, @intCast(i)) * hour, .busy = i > 2 };
    var s = try init(testing.allocator, &list, .{ .current = "s00", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 24);
    try s.render(a, w, pal, "");
    for (0..12) |_| s.scroll(1);
    try s.render(a, w, pal, "");
    try testing.expectEqual(Action.none, try press(&s, v.Key.enter));
    // The key brought the selection back; now Enter opens it.
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("s01", (try press(&s, v.Key.enter)).open.id);
}

test "resume picker: the scope line shows a clean directory name" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/home/zakk/bad\x1b[2Jname" }, .{ .id = "x", .first = "x", .last_ms = noon - hour } };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 16);
    try s.render(a, w, pal, "");
    try testing.expectEqual(null, mem.findScalar(u8, s.here_name, 0x1b));
    try testing.expectEqualStrings("    badname", try rowText(a, w, 4));
}

test "resume picker: the preview ignores Ctrl+A and reads a transcript again for a new width" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = sample();
    var s = try init(testing.allocator, &list, local);
    defer s.deinit();
    _ = try press(&s, v.Key.space);
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Mode.preview, s.mode);
    const tv = try testing.allocator.create(View);
    tv.* = .{ .a = testing.allocator, .io = testing.io, .host = "local", .model = "", .effort = "" };
    try s.showTranscript("", "plain222", tv, 80, "");
    try testing.expectEqual(null, s.restale());
    // Painted at another width: dropped, shown as loading and asked for once.
    const w = try testWindow(a, 100, 20);
    try s.render(a, w, pal, "");
    try testing.expectEqual(null, s.shown);
    try testing.expectEqualStrings("  loading", try rowText(a, w, 1));
    try testing.expectEqualStrings("plain222", s.restale().?.id);
    try testing.expectEqual(null, s.restale());
}

test "the current session is not listed while it has no message and no name" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const list = [_]Session{
        .{ .id = "me", .last_ms = noon, .launch = "/home/zakk/code/billing" },
        .{ .id = "other", .first = "older work", .last_ms = noon - 1 },
        .{ .id = "blank", .last_ms = noon - 2 },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    // Another session without a message stays: only the empty current one goes.
    try testing.expectEqualStrings("other blank", try ids(&s, a));
    try testing.expectEqualStrings("billing", s.here_name);
    var named = list;
    named[0].name = "kept";
    var t2 = try init(testing.allocator, &named, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqualStrings("me other blank", try ids(&t2, a));
}

/// One repository with two worktrees, newest first: in this one the current
/// session on `main`, another on `main`, one on `topic` and one without Git;
/// in the other worktree one on `main` and one on `topic`; and a session of
/// another repository on `main`.
fn repo() [7]Session {
    const common = "/r/app/.git";
    return .{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/r/app", .last_ms = noon, .size = 512, .git_branch = "main", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "mainA", .first = "main work", .project = "aaaa", .launch = "/r/app", .last_ms = noon - hour, .size = 2048, .git_branch = "main", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "topic1", .first = "topic work", .project = "aaaa", .launch = "/r/app", .last_ms = noon - 2 * hour, .size = 1024, .git_branch = "topic", .git_worktree = "/r/app", .git_common_dir = common },
        .{ .id = "wt1", .first = "fix in the worktree", .project = "bbbb", .launch = "/r/app-wt", .last_ms = noon - 3 * hour, .size = 1024, .git_branch = "main", .git_worktree = "/r/app-wt", .git_common_dir = common },
        .{ .id = "wt2", .first = "topic in the worktree", .project = "bbbb", .launch = "/r/app-wt", .last_ms = noon - 4 * hour, .size = 1024, .git_branch = "topic", .git_worktree = "/r/app-wt", .git_common_dir = common },
        .{ .id = "other", .first = "another repository", .project = "cccc", .launch = "/r/other", .last_ms = noon - 5 * hour, .size = 1024, .git_branch = "main", .git_worktree = "/r/other", .git_common_dir = "/r/other/.git" },
        .{ .id = "plain", .first = "before git init", .project = "aaaa", .launch = "/r/app", .last_ms = noon - 6 * hour, .size = 1024 },
    };
}

/// The footer offers exactly `ctrl_a` and `ctrl_w`, and not their other wording.
fn expectHints(a: A, w: v.Window, ctrl_a: []const u8, ctrl_w: []const u8) !void {
    const text = try screenText(a, w);
    for ([_][]const u8{ ctrl_a, ctrl_w }) |hint| try testing.expect(mem.find(u8, text, hint) != null);
    var other: u8 = 0;
    for ([_][]const u8{ "ctrl+a to show this directory", "ctrl+a to show all projects", "ctrl+w to show this worktree", "ctrl+w to show all worktrees" }) |hint| {
        if (mem.find(u8, text, hint) != null) other += 1;
    }
    try testing.expectEqual(2, other);
}

/// The list Ctrl+A or Ctrl+W asked for: every project, read again under `f`
/// with the search `q`, as the app does.
fn reread(list: []const Session, f: Filter, q: []const u8) !Sessions {
    var s = try init(testing.allocator, list, .{ .current = "me", .now_ms = noon, .here = "aaaa", .all = f.range != .directory });
    errdefer s.deinit();
    // The values the key took on the list before, as `keep` hands them over.
    s.branch = s.known_branch;
    s.branch_name = s.known_branch;
    s.common_dir = s.known_common_dir;
    s.filter = f;
    try s.search(q);
    return s;
}

test "resume picker: Ctrl+B shows only the current branch and names it on the scope line" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var s = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer s.deinit();
    try testing.expectEqualStrings("me mainA topic1 plain", try ids(&s, a));
    _ = try press(&s, v.Key.down);
    try testing.expectEqualStrings("topic1", s.chosen().?.id);
    // A filter on the list itself: nothing to read again.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try testing.expectEqualStrings("mainA", s.chosen().?.id);
    const w = try testWindow(a, 160, 20);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app · main", try rowText(a, w, 4));
    try testing.expectEqualStrings("    1h ago · main · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqualStrings("  space to preview · enter to resume · ctrl+a to show all projects · ctrl+b to show all branches · ctrl+w to show all worktrees · ctrl+r to rename", try rowText(a, w, 18));
    try testing.expectEqualStrings("  esc to close", try rowText(a, w, 19));
    // A search within the branch; no match reads as before.
    try typeText(&s, "topic");
    try testing.expectEqualStrings("", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  No sessions match \"topic\".", try rowText(a, w, 5));
    try testing.expectEqualStrings("  esc to clear", try rowText(a, w, 19));
    // Ctrl+B again shows every branch, keeping the search.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app", try rowText(a, w, 4));
}

test "resume picker: Ctrl+W shows this repository's worktrees, Ctrl+A every project; each key leaves the other's range; both combine with Ctrl+B and the search" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var here = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer here.deinit();
    // This directory's list cannot show other worktrees: Ctrl+W asks for every project.
    const act = try ctrl(&here, 'w');
    try testing.expectEqual(Action{ .scope = .{ .range = .worktrees } }, act);
    var s = try reread(&list, act.scope, "");
    defer s.deinit();
    try testing.expectEqualStrings("me mainA topic1 wt1 wt2 plain", try ids(&s, a));
    try testing.expectEqualStrings("/r/app-wt", s.entries[3].elsewhere.?);
    const w = try testWindow(a, 160, 30);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app", try rowText(a, w, 4));
    // Every entry ends with its launch directory, as under Ctrl+A.
    try testing.expectEqualStrings("    1h ago · main · 2.0KB · /r/app", try rowText(a, w, 10));
    try testing.expectEqualStrings("    3h ago · main · 1.0KB · /r/app-wt", try rowText(a, w, 16));
    try testing.expect(mem.find(u8, try screenText(a, w), "ctrl+w to show this worktree") != null);
    // Ctrl+B and Ctrl+A act on the list already read.
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqualStrings("me mainA wt1 other", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    all projects · main", try rowText(a, w, 4));
    try expectHints(a, w, "ctrl+a to show this directory", "ctrl+w to show all worktrees");
    // Ctrl+W from every project shows the worktrees, and the footer says so.
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqual(Range.worktrees, s.filter.range);
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app · main", try rowText(a, w, 4));
    try expectHints(a, w, "ctrl+a to show all projects", "ctrl+w to show this worktree");
    // Ctrl+A twice: every project, then this directory, from the list already read.
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Action.none, try ctrl(&s, 'a'));
    try testing.expectEqual(Range.directory, s.filter.range);
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try s.render(a, w, pal, "");
    try expectHints(a, w, "ctrl+a to show all projects", "ctrl+w to show all worktrees");
    try testing.expectEqualStrings("    1h ago · main · 2.0KB", try rowText(a, w, 10));
    // Ctrl+W on again reads nothing: the list already holds every project.
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqualStrings("me mainA wt1", try ids(&s, a));
    try typeText(&s, "worktree");
    try testing.expectEqualStrings("wt1", try ids(&s, a));
    try testing.expectEqualStrings("wt1", s.chosen().?.id);
}

test "resume picker: Ctrl+B and Ctrl+W do nothing outside a repository or on a detached HEAD, and say why" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const bare = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/r/plain" }, .{ .id = "x", .first = "older", .last_ms = noon - hour, .git_branch = "main", .git_common_dir = "/r/x/.git" } };
    var s = try init(testing.allocator, &bare, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 80, 16);
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqual(Filter{}, s.filter);
    try testing.expectEqualStrings("me x", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  No current branch: not a Git repository", try rowText(a, w, 15));
    try testing.expectEqual(Action.none, try ctrl(&s, 'w'));
    try testing.expectEqual(Filter{}, s.filter);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("  No other worktrees: not a Git repository", try rowText(a, w, 15));
    // The next key clears the reason.
    _ = try press(&s, v.Key.down);
    try s.render(a, w, pal, "");
    try testing.expect(mem.startsWith(u8, try rowText(a, w, 14), "  ctrl+b to only show current branch"));
    // A detached HEAD has no branch, but its repository has worktrees.
    const detached = [_]Session{ .{ .id = "me", .first = "this one", .last_ms = noon, .git_worktree = "/r/app", .git_common_dir = "/r/app/.git" }, .{ .id = "x", .first = "older", .last_ms = noon - hour } };
    var t2 = try init(testing.allocator, &detached, .{ .current = "me", .now_ms = noon });
    defer t2.deinit();
    try testing.expectEqual(Action.none, try ctrl(&t2, 'b'));
    try t2.render(a, w, pal, "");
    try testing.expectEqualStrings("  No current branch: HEAD is detached", try rowText(a, w, 15));
    try testing.expectEqual(Action{ .scope = .{ .range = .worktrees } }, try ctrl(&t2, 'w'));
}

test "resume picker: line 2 shows a clean branch, and none without one; the footer wraps at narrow widths" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .last_ms = noon, .launch = "/r/app", .git_branch = "ma\x1b[2Jin", .git_common_dir = "/r/app/.git" },
        .{ .id = "x", .first = "on a branch", .last_ms = noon - hour, .size = 2048, .git_branch = "fe\x1b[31mat/\nx", .git_common_dir = "/r/app/.git" },
        .{ .id = "y", .first = "detached", .last_ms = noon - 2 * hour, .size = 2048, .git_common_dir = "/r/app/.git" },
    };
    var s = try init(testing.allocator, &list, .{ .current = "me", .now_ms = noon });
    defer s.deinit();
    const w = try testWindow(a, 40, 24);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    1h ago · feat/ x · 2.0KB", try rowText(a, w, 10));
    try testing.expectEqualStrings("    2h ago · 2.0KB", try rowText(a, w, 13));
    // Matching uses the raw branch; the scope line shows the clean one.
    _ = try ctrl(&s, 'b');
    try testing.expectEqualStrings("me", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app · main", try rowText(a, w, 4));
    // At 40 columns each pair takes its own row, and none is cut.
    try testing.expectEqualStrings("  ctrl+b to show all branches", try rowText(a, w, 21));
    try testing.expectEqualStrings("  ctrl+w to show all worktrees", try rowText(a, w, 22));
    try testing.expectEqualStrings("  ctrl+r to rename · esc to close", try rowText(a, w, 23));
    for (0..w.height) |y| try testing.expect(theme.width(try rowText(a, w, @intCast(y))) <= 40);
}

test "resume picker: a probe result changes nothing on screen; the next Ctrl+B uses it" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const list = repo();
    var s = try init(testing.allocator, &[_]Session{ list[0], list[1], list[2], list[6] }, .{ .current = "me", .now_ms = noon, .here = "aaaa" });
    defer s.deinit();
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    // Renaming `mainA` when the probe finds `topic`: the rename stays on `mainA`.
    _ = try ctrl(&s, 'r');
    try typeText(&s, "kept");
    try s.live("topic", "/r/app/.git");
    try testing.expectEqualStrings("me mainA", try ids(&s, a));
    try testing.expectEqual(Mode.rename, s.mode);
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.enter)).rename.pick.id);
    // Previewing `mainA` when the probe finds a detached HEAD: Enter resumes `mainA`.
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.space)).preview.id);
    try s.live("", "/r/app/.git");
    try testing.expectEqual(Mode.preview, s.mode);
    try testing.expectEqualStrings("mainA", (try press(&s, v.Key.enter)).open.id);
    _ = try press(&s, v.Key.escape);
    try testing.expect(s.filter.branch);
    const w = try testWindow(a, 160, 20);
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app · main", try rowText(a, w, 4));
    // Ctrl+B off, then on: the probe's values now apply.
    try s.live("topic", "/r/app/.git");
    _ = try ctrl(&s, 'b');
    _ = try ctrl(&s, 'b');
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    try s.render(a, w, pal, "");
    try testing.expectEqualStrings("    app · topic", try rowText(a, w, 4));
    try s.live("", "/r/app/.git");
    try testing.expectEqualStrings("topic1", try ids(&s, a));
    _ = try ctrl(&s, 'b');
    try testing.expectEqual(Action.none, try ctrl(&s, 'b'));
    try testing.expectEqualStrings("No current branch: HEAD is detached", s.note);
}

test "resume picker: at 40 and 60 columns a long branch gives way first, then the directory; time, size and state stay whole" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const wide = "界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界";
    const common = "/r/app/.git";
    const list = [_]Session{
        .{ .id = "me", .first = "this one", .project = "aaaa", .launch = "/r/a-very-long-directory-name-for-the-scope-line", .last_ms = noon, .git_branch = "main", .git_common_dir = common },
        .{ .id = "x", .first = "held", .project = "bbbb", .launch = "/r/a-long-worktree-directory-name", .last_ms = noon - hour, .size = 2048, .busy = true, .git_branch = wide, .git_common_dir = common },
    };
    var s = try reread(&list, .{ .range = .worktrees, .branch = false }, "");
    defer s.deinit();
    for ([_]u16{ 40, 60 }) |cols| {
        const w = try testWindow(a, cols, 24);
        try s.render(a, w, pal, "");
        const row = try rowText(a, w, 10);
        try testing.expect(mem.startsWith(u8, row, "    1h ago · 界"));
        try testing.expect(mem.find(u8, row, kit.glyph.ellipsis ++ " · 2.0KB · in use") != null);
        try testing.expect(theme.width(row) <= cols - 1);
        // At 60 the directory keeps its end; at 40 it goes, and the branch keeps the room.
        try testing.expectEqual(cols == 60, mem.endsWith(u8, row, "directory-name"));
        if (cols == 40) try testing.expect(mem.endsWith(u8, row, "in use"));
    }
    // The scope line: a long directory name gives way to the branch.
    _ = try ctrl(&s, 'b');
    for ([_]u16{ 40, 60 }) |cols| {
        const w = try testWindow(a, cols, 24);
        try s.render(a, w, pal, "");
        const row = try rowText(a, w, 4);
        try testing.expect(mem.startsWith(u8, row, "    a-very-long"));
        if (cols == 40)
            try testing.expect(mem.endsWith(u8, row, kit.glyph.ellipsis ++ " · main"))
        else
            try testing.expectEqualStrings("    a-very-long-directory-name-for-the-scope-line · main", row);
        try testing.expect(theme.width(row) <= cols - 1);
    }
}

test "sessions scan propagates error.Canceled and rejects symlinked project directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const root = try tmp.dir.createDirPathOpen(testing.io, "sessions", .{ .open_options = .{ .iterate = true } });
    defer root.close(testing.io);
    const real_sess = try tmp.dir.createDirPathOpen(testing.io, "sessions/projA/sess1", .{});
    defer real_sess.close(testing.io);
    const outside_sess = try tmp.dir.createDirPathOpen(testing.io, "outside/ext1", .{});
    defer outside_sess.close(testing.io);
    var opts: rt.Options = .{
        .model = "local",
        .session_id = "ext1",
        .link = .{ .url = "http://fixture.invalid", .key = "" },
    };
    var ext_rt = try rt.init(testing.allocator, testing.io, outside_sess, &env, "/", opts, false, .{});
    ext_rt.deinit();
    opts.session_id = "sess1";
    var real_rt = try rt.init(testing.allocator, testing.io, real_sess, &env, "/", opts, false, .{});
    real_rt.deinit();
    const outside_abs = try tmp.dir.realPathFileAlloc(testing.io, "outside", a);
    try root.symLink(testing.io, outside_abs, "proj_link", .{ .is_directory = true });

    // Symlinked project directory under sessions root is rejected for direct load and skipped for all-projects scan.
    const fp = try rt.fingerprint(testing.allocator, &env);
    if (load(testing.allocator, testing.io, root, fp, .{
        .current = "other",
        .now_ms = 0,
        .here = "proj_link",
        .all = false,
    })) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.NotDir or err == error.SymLinkLoop);
    var all = try load(testing.allocator, testing.io, root, fp, .{
        .current = "other",
        .now_ms = 0,
        .here = "projA",
        .all = true,
    });
    defer all.deinit();
    try testing.expectEqual(@as(usize, 1), all.entries.len);
    try testing.expectEqualStrings("sess1", all.entries[0].id);

    // Cancellation during project or session dir open propagates error.Canceled instead of being swallowed.
    const CancelOpen = struct {
        var fail_on: usize = 0;
        var calls: usize = 0;
        var base_open: @FieldType(Io.VTable, "dirOpenDir") = undefined;

        fn openDir(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
            calls += 1;
            if (calls == fail_on) return error.Canceled;
            return base_open(userdata, dir, sub_path, options);
        }
    };
    const Noop = struct {
        pub fn visit(_: *@This(), _: Io, _: []const u8, _: []const u8, _: Io.Dir) !void {}
    };
    CancelOpen.base_open = testing.io.vtable.dirOpenDir;
    var vtable = testing.io.vtable.*;
    vtable.dirOpenDir = CancelOpen.openDir;
    var io = testing.io;
    io.vtable = &vtable;
    for ([_]usize{ 1, 2 }) |which| {
        CancelOpen.fail_on = which;
        CancelOpen.calls = 0;
        var noop: Noop = .{};
        try testing.expectError(error.Canceled, each(io, root, &noop));
        CancelOpen.calls = 0;
        try testing.expectError(error.Canceled, load(testing.allocator, io, root, fp, .{
            .current = "other",
            .now_ms = 0,
            .here = "projA",
            .all = true,
        }));
    }
}
