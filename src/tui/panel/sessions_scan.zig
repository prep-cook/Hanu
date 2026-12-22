//! Journal scan, ordering, display facts and filtering. No terminal dependencies.
const std = @import("std");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const Index = @This();

const i18n = @import("../i18n.zig");
const Words = i18n.Strings.Sessions;

pub const State = enum {
    free,
    current,
    busy,
    version,
    denied,
    damaged,
    checksum,
    gone,
    moved,

    pub fn text(st: State, words: *const Words) []const u8 {
        return switch (st) {
            .free => "",
            inline else => |tag| @field(words, @tagName(tag)),
        };
    }

    pub fn refusal(st: State, words: *const Words) []const u8 {
        return if (st == .busy) words.running_elsewhere else st.text(words);
    }

    fn unreadable(issue: rt.inventory.Issue) State {
        return switch (issue) {
            inline else => |tag| @field(State, @tagName(tag)),
        };
    }
};

/// One session as the inventory reports it.
pub const Session = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    first: ?[]const u8 = null,
    branched: bool = false,
    role: ?m.Role = null,
    last_ms: ?i64 = null,
    /// The journal's head node when listed: the preview reads up to it.
    head: ?u64 = null,
    busy: bool = false,
    /// Background tasks are registered and not yet settled.
    bg: bool = false,
    size: ?u64 = null,
    /// The project directory's name under the sessions root.
    project: []const u8 = "",
    /// Where it was launched: the first shell directory of its root node.
    launch: ?[]const u8 = null,
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",
    issue: ?rt.inventory.Issue = null,

    pub fn state(s: Session, here: bool, current: []const u8) State {
        if (here and mem.eql(u8, s.id, current)) return .current;
        if (s.issue) |issue| return .unreadable(issue);
        if (s.busy) return .busy;
        return if (!here and s.launch == null) .damaged else .free;
    }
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
    here: bool = true,
    branch: []const u8 = "",
    /// Raw identities for matching, not display text.
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",

    pub fn is(e: *const Entry, project: []const u8, id: []const u8) bool {
        return mem.eql(u8, e.id, id) and mem.eql(u8, e.project, project);
    }

    pub fn title(e: Entry) []const u8 {
        return e.name orelse e.first orelse e.id;
    }
};

/// What the list shows and whose session is this one.
pub const Scope = struct {
    lang: m.Language = .en,
    current: []const u8,
    now_ms: i64,
    /// This directory's project name under the sessions root.
    here: []const u8 = "",
    home: []const u8 = "",
    /// Every project, not only this directory.
    all: bool = false,
};

pub const Range = enum { directory, worktrees, projects };

pub const Filter = struct { range: Range = .directory, branch: bool = false };

entries: []Entry,
filter: Filter = .{},
/// The list holds every project's sessions, not only this directory's.
every: bool = false,
others: bool = false,
scope_count: usize = 0,
/// Latest launch until the probe reports; detached HEAD has no branch.
known_branch: []const u8 = "",
known_common_dir: []const u8 = "",
/// The values Ctrl+B and Ctrl+W took when pressed, which the list filters by.
branch: []const u8 = "",
common_dir: []const u8 = "",
/// `branch`, clean for the scope line.
branch_name: []const u8 = "",
/// Entry indexes the filter keeps, in list order.
visible: std.ArrayList(usize) = .empty,
/// The selected position in `visible`; null only for an empty list.
sel: ?usize = null,
/// This directory's name: the last part of the current session's launch directory.
here_name: []const u8 = "",

/// Read each journal once, under `scope.here` or across all projects.
pub fn collect(gpa: A, tmp: A, io: Io, root: Io.Dir, scope: Scope, others: *bool) ![]const Session {
    var c: Collect = .{ .gpa = gpa, .tmp = tmp, .scope = scope };
    if (scope.all) {
        try rt.inventory.each(io, root, &c);
    } else {
        const dir = try root.openDir(io, scope.here, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try rt.inventory.eachIn(io, dir, scope.here, &c);
        // Stop at the first nonempty session elsewhere. Don't materialize the
        // rest of the all-project list until the user asks for it.
        c.probing = true;
        const base = try root.openDir(io, ".", .{ .iterate = true });
        defer base.close(io);
        rt.inventory.each(io, base, &c) catch |err| switch (err) {
            error.OtherProject => others.* = true,
            else => return err,
        };
    }
    return c.list.items;
}

const Collect = struct {
    gpa: A,
    tmp: A,
    scope: Scope,
    list: std.ArrayList(Session) = .empty,
    probing: bool = false,

    pub fn visit(c: *Collect, io: Io, project_name: []const u8, id: []const u8, dir: Io.Dir) !void {
        const here = mem.eql(u8, project_name, c.scope.here);
        if (c.probing and here) return;
        var one = std.heap.ArenaAllocator.init(c.gpa);
        defer one.deinit();
        // Glance at the journal head. Only Enter verifies (`recheck`).
        const sv = try rt.inventory.glance(one.allocator(), io, dir);
        const size = try journalSize(io, dir);
        const own = here and mem.eql(u8, id, c.scope.current);
        if (!own and (size orelse 0) == 0 and sv.meta == null) return;
        const a = one.allocator();
        const name = rt.inventory.readName(a, io, dir) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => null,
        };
        const f = try rt.inventory.summarize(if (c.probing) a else c.tmp, id, &sv, name);
        // A message beyond the bounded glance, or a broken journal, is not
        // evidence of an empty session. Fall back to its ID for display.
        const issue = f.issue orelse if ((size orelse 0) == 0) rt.inventory.Issue.damaged else null;
        const first = f.first_message orelse if (issue != null or (size orelse 0) > rt.inventory.head_bytes) f.id else null;
        if (!own and !rt.inventory.resumable(f.name, first, f.branched)) return;
        if (c.probing) return error.OtherProject;
        try c.list.append(c.tmp, .{
            .id = f.id,
            .name = f.name,
            .first = first,
            .branched = f.branched,
            .role = f.role,
            .head = f.head,
            // The head holds only the oldest nodes; the last write is the newest.
            .last_ms = if (sv.journal_mtime_ms) |t| @max(t, f.last_activity_ms orelse t) else f.last_activity_ms,
            // An unreadable lock counts as held.
            .busy = !own and (rt.inventory.running(io, dir) catch |err| switch (err) {
                error.Canceled => return err,
                else => true,
            }),
            .bg = if (sv.meta) |md| md.pending_bg.len != 0 else false,
            .size = size,
            .issue = issue,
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

/// Recheck the chosen session just before switching, not during the scan.
pub fn recheck(gpa: A, io: Io, project: Io.Dir, id: []const u8) !?State {
    const dir = project.openDir(io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .gone,
        else => return err,
    };
    defer dir.close(io);
    if (try rt.inventory.running(io, dir)) return .busy;
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const sv = try rt.inventory.read(ar.allocator(), io, dir);
    return if (sv.complete) null else .unreadable(rt.inventory.problem(&sv) orelse .damaged);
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

pub fn newer(list: []const Session, l: usize, r: usize) bool {
    const p = list[l].last_ms orelse std.math.minInt(i64);
    const q = list[r].last_ms orelse std.math.minInt(i64);
    return if (p != q) p > q else mem.lessThan(u8, list[l].id, list[r].id);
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
pub fn ago(a: A, lang: m.Language, then_ms: ?i64, now_ms: i64) ![]const u8 {
    const then = then_ms orelse return "";
    const d = now_ms - then;
    const words = &i18n.of(lang).sessions;
    if (d < std.time.ms_per_min) return words.now;
    if (lang != .en) {
        if (d < std.time.ms_per_hour) return a.print("{d}{s}", .{ @divFloor(d, std.time.ms_per_min), words.minutes });
        if (d < std.time.ms_per_day) return a.print("{d}{s}", .{ @divFloor(d, std.time.ms_per_hour), words.hours });
    }
    if (d < std.time.ms_per_hour) return a.print("{d}m ago", .{@divFloor(d, std.time.ms_per_min)});
    if (d < std.time.ms_per_day) return a.print("{d}h ago", .{@divFloor(d, std.time.ms_per_hour)});
    const date = day(then);
    if (lang == .en and date.year == day(now_ms).year) return a.print("{s} {d}", .{ months[date.month - 1], date.day });
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ date.year, date.month, date.day });
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn day(ms: i64) struct { year: u16, month: u8, day: u8 } {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(ms, 1000))) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return .{ .year = yd.year, .month = md.month.numeric(), .day = @as(u8, md.day_index) + 1 };
}

fn matches(e: Entry, q: []const u8) bool {
    if (q.len == 0) return true;
    for ([_]?[]const u8{ e.name, e.id, e.first }) |field| {
        if (field) |text| if (std.ascii.findIgnoreCase(text, q) != null) return true;
    }
    return false;
}

/// Whether the filter keeps `e`, before the search.
fn shows(s: *const Index, e: Entry) bool {
    if (s.filter.branch and !mem.eql(u8, e.git_branch, s.branch)) return false;
    if (s.filter.range == .projects or e.here) return true;
    return s.filter.range == .worktrees and s.common_dir.len != 0 and mem.eql(u8, e.git_common_dir, s.common_dir);
}

/// Rebuild the visible entries; the selection stays on its session while it is shown.
pub fn refilter(s: *Index, a: A, query: []const u8) !void {
    const kept = s.chosen();
    s.visible.clearRetainingCapacity();
    s.sel = null;
    s.scope_count = 0;
    var first_free: ?usize = null;
    for (s.entries, 0..) |*e, i| {
        if (!s.shows(e.*)) continue;
        s.scope_count += 1;
        if (!matches(e.*, query)) continue;
        if (kept == e) s.sel = s.visible.items.len;
        if (e.state == .free and first_free == null) first_free = s.visible.items.len;
        try s.visible.append(a, i);
    }
    if (s.sel == null and s.visible.items.len != 0) s.sel = first_free orelse 0;
}

/// The selected session, if one can be chosen.
pub fn chosen(s: *const Index) ?*const Entry {
    const p = s.sel orelse return null;
    return &s.entries[s.visible.items[p]];
}

/// Take the current branch and common directory from the probe.
/// Nothing on screen changes: the next Ctrl+B or Ctrl+W takes them.
pub fn live(s: *Index, a: A, branch: []const u8, common_dir: []const u8) !void {
    s.known_branch = try a.dupe(u8, branch);
    s.known_common_dir = try a.dupe(u8, common_dir);
}

/// A refresh may reorder the list or change a row's availability.
pub fn select(s: *Index, project: []const u8, id: []const u8) ?*Entry {
    for (s.visible.items, 0..) |i, pos| {
        const e = &s.entries[i];
        if (!e.is(project, id)) continue;
        s.sel = pos;
        return e;
    }
    return null;
}

/// Take over the Git values of `old`, the list this one replaces.
pub fn keep(s: *Index, a: A, old: *const Index) !void {
    try s.live(a, old.known_branch, old.known_common_dir);
    s.branch = try a.dupe(u8, old.branch);
    s.common_dir = try a.dupe(u8, old.common_dir);
    s.branch_name = try a.dupe(u8, old.branch_name);
}
