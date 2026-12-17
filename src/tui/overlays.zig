//! Only the runtime owner builds tree/context snapshots; key handling
//! and painting never traverse a mutating store. No second renderer or editor shortcuts.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const i18n = @import("i18n.zig");
const Doc = @import("render_text.zig");
const Selection = @import("selection.zig");
const View = @import("view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const O = @This();

const Entry = struct { id: m.NodeId, label: []const u8 };
const Kind = enum { tree, context, logs, pager, command, help, transcript, progress, sessions, usage };
const Archive = @import("pager.zig");
const Find = @import("find.zig");
const Progress = @import("progress.zig");
const Ledger = @import("context.zig");
const Sessions = @import("sessions.zig");
const Usage = @import("usage.zig");
const cells = @import("cells.zig");
const Help = @import("help.zig");
const Bookmark = struct { only: bool = false, query: Find.Query = .{}, top: usize = 0 };

kind: Kind,
a: A,
info: Doc = .{},
body: Doc = .{},
archive: ?Archive = null,
find: Find = .{},
height: u16 = 0,
selection: Selection = .{},
entries: std.ArrayList(Entry) = .empty,
// App holds the view mutex for all modal input and painting. Keep ordinals,
// never pointers into the growing transcript or copies of unselected logs.
view: ?*View = null,
background: bool = false,
/// A background pager's task while it still runs: its archive keeps growing
/// up to the saved prefix, and its facts keep changing after a cut.
task: ?m.task.Id = null,
/// A background pager's facts when it has no readable archive.
facts: ?m.task.Progress = null,
/// Why a background pager has no archive: no verified file, or the open error.
missing: []const u8 = "",
// Picker coordinates are visible positions. The pager retains a raw call
// index and a small return bookmark, never the match list or log contents.
back: ?Bookmark = null,
only: bool = false,
matches: ?std.ArrayList(usize) = null,
remap: ?usize = null,
top: usize = 0,
selected: usize = 0,
page: usize = 1,
progress: Progress = .{},
/// /context: the ranked rows, the ledger and the row or ledger in view.
ledger: ?Ledger = null,
/// /resume: the sessions of this directory.
sessions: ?Sessions = null,
/// /usage and /cost.
usage: ?Usage = null,
/// /help: how to draw each body row, and the width the body is laid out for.
marks: std.ArrayList(Help.Mark) = .empty,
help_width: u16 = 0,

pub fn deinit(o: *O) void {
    if (o.sessions) |*c| c.deinit();
    if (o.usage) |*c| c.deinit();
    if (o.ledger) |*c| c.deinit();
    if (o.archive) |arc| arc.close(o.a);
    if (o.matches) |*list| list.deinit(o.a);
    for (o.entries.items) |e| o.a.free(e.label);
    o.entries.deinit(o.a);
    o.marks.deinit(o.a);
    o.body.deinit(o.a);
    o.info.deinit(o.a);
}

pub fn tree(a: A, r: *rt) !O {
    var o: O = .{ .kind = .tree, .a = a };
    errdefer o.deinit();
    try o.info.replace(a, m.feedback.navigation);
    var start: usize = 0;
    for (r.session.ends.items) |id| {
        var ar = std.heap.ArenaAllocator.init(a);
        defer ar.deinit();
        const tmp = ar.allocator();
        const batch = r.session.tree().nodes[start .. @backingInt(id) + 1];
        start = @backingInt(id) + 1;
        if (!r.session.boundary(id)) continue;
        var label: std.Io.Writer.Allocating = .init(tmp);
        const w = &label.writer;
        try w.print("#{d}", .{@backingInt(id)});
        if (batch[0].parent_id) |p| try w.print(" <- #{d}", .{@backingInt(p)}) else try w.writeAll(" root");
        for (r.session.meta.branches) |br| if (br.head == id) try w.print(" [{s}{s}]", .{ if (std.mem.eql(u8, br.name, r.session.meta.branch)) @as([]const u8, "*") else "", br.name });
        if (batch[0].kind == .background_result) for (batch) |n| try w.print("  {s}", .{n.kind.background_result.id});
        for (batch) |n| if (n.kind == .user_message) {
            const text = std.mem.sliceTo(n.kind.user_message.text, '\n');
            try w.print("  {s}", .{text[0..@min(120, text.len)]});
            break;
        };
        if (id == r.session.meta.head) o.selected = o.entries.items.len;
        try o.entries.ensureUnusedCapacity(a, 1);
        o.entries.appendAssumeCapacity(.{ .id = id, .label = try a.dupe(u8, label.written()) });
    }
    return o;
}

fn contextInfo(a: A, head: m.NodeId, b: m.Budget, blobs: usize, shell: m.ShellSnapshot) ![]const u8 {
    const f = b.file;
    const u = b.usage;
    const fill = try Ledger.percent(a, f.bytes, f.limit);
    const hit = if (b.cachePercent()) |rate| try a.print("{d}%", .{rate}) else "?";
    const provenance = if (f.users != b.lineage_users)
        "\n" ++ kit.glyph.warn ++ " User counts differ · immutable execution facts remain in session.jsonl"
    else if (b.context_edits != 0)
        "\nEdited projection · immutable execution facts remain in session.jsonl"
    else
        "";
    var input: [20]u8 = undefined;
    var cached: [20]u8 = undefined;
    var output: [20]u8 = undefined;
    var cap: [25]u8 = undefined;
    var soft: [64]u8 = undefined;
    var price: [24]u8 = undefined;
    var info: Io.Writer.Allocating = .init(a);
    const w = &info.writer;
    try w.print("head #{d} · {d} rows · {d} notes · {d} opaque blobs · {d} context edits\n", .{ @backingInt(head), f.rows, f.notes, blobs, b.context_edits });
    try w.print("file {d} bytes / {d} MiB ({s}) · users {d} · lineage_users {d}{s}\n", .{ f.bytes, f.limit / (1024 * 1024), fill, f.users, b.lineage_users, provenance });
    try w.print("last in {s}/{s} · {s}{s} · cached {s} · out {s}\n", .{
        m.feedback.amount(&input, b.last_in),
        m.feedback.capacity(&cap, b.capacity),
        try m.feedback.inputShare(a, b),
        m.feedback.softShare(&soft, b, .human),
        m.feedback.lastCached(&cached, b),
        m.feedback.amount(&output, b.last_out),
    });
    try w.print("Σ in {d} · cached {d} ({s}) · out {d} · cost {s} · turn {d}\n", .{ u.input, u.cached, hit, u.output, m.feedback.cost(&price, u), u.turn });
    try w.print("cwd {s} · env_delta {d}", .{ try Doc.single(a, shell.cwd), shell.env_delta.len });
    return info.written();
}

pub fn context(a: A, r: *rt, ui: *const View) !O {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const snap = try r.session.snapshot(tmp); // committed head, NOT the live Bash edit draft
    const wire = if (ui.seq == 0) ui.wire else try tmp.print("{s}#{d}", .{ ui.wire, ui.seq });
    return contextView(a, snap.bytes, .{
        .budget = snap.budget.configured(r.budget.capacity, r.budget.soft_budget),
        .head = r.session.meta.head,
        .shell = snap.shell,
        .wire = wire,
    });
}

/// The /context view of a committed file and its ledger: the rows ranked
/// by size, parsed once; `Enter` puts one row in the text view, and `i` the
/// raw file under the full ledger, as /context showed it before the list.
fn contextView(a: A, bytes: []const u8, facts: Ledger.Facts) !O {
    var o: O = .{ .kind = .context, .a = a };
    errdefer o.deinit();
    o.ledger = try Ledger.init(a, bytes, facts);
    const c = &o.ledger.?;
    const arena = c.arena.allocator();
    c.ledger = try arena.print("{s} · {s}", .{ try contextInfo(arena, facts.head, facts.budget, c.blobs, facts.shell), facts.wire });
    return o;
}

/// The ranked list is in view, not a row or the ledger.
fn contextList(o: *const O) bool {
    const c = o.ledger orelse return false;
    return o.kind == .context and c.open == .list;
}

/// Put the selected row or the raw file in the text view, or go back to the list.
fn contextOpen(o: *O, open: Ledger.Open) !void {
    const c = &o.ledger.?;
    o.selection = .{};
    o.find = .{};
    o.top = 0;
    o.body.mode = .raw;
    o.info.reset();
    switch (open) {
        .list => o.body.reset(),
        .row => {
            const r = c.chosen() orelse return;
            if (r.kind != .bash) o.body.mode = .prose;
            try o.body.replace(o.a, r.full);
        },
        .raw => {
            o.info.mode = .prose;
            try o.info.replace(o.a, c.ledger);
            try o.body.replace(o.a, c.file);
        },
    }
    c.open = open;
}

fn contextKey(o: *O, k: v.Key, pasted: bool) !Action {
    if (pasted) return .none;
    const c = &o.ledger.?;
    switch (c.key(k)) {
        .none => {},
        .close => return .close,
        .open => try o.contextOpen(.row),
        .raw => try o.contextOpen(.raw),
        .copy => if (o.view) |ui| try ui.copy(c.file),
    }
    return .none;
}

/// /help in the interface language, laid out at each width it is drawn in.
pub fn help(a: A, ui: *View) O {
    return .{ .kind = .help, .a = a, .view = ui };
}

/// /resume: a picker over a snapshot of this directory's sessions.
pub fn sessionsView(a: A, list: Sessions, ui: *View) O {
    return .{ .kind = .sessions, .a = a, .view = ui, .sessions = list };
}

/// /usage and /cost: the Session tab at once, Agents and Stats once workers deliver them.
pub fn usageView(a: A, ui: *View) O {
    return .{ .kind = .usage, .a = a, .view = ui, .usage = .{} };
}

/// The /usage panel, when it is in view.
fn usagePanel(o: *O) ?*Usage {
    if (o.kind != .usage or o.view == null) return null;
    return if (o.usage) |*u| u else null;
}

/// The /resume list, when it is in view.
fn sessionList(o: *O) ?*Sessions {
    if (o.kind != .sessions) return null;
    return if (o.sessions) |*c| c else null;
}

/// The Ctrl+O viewer. It scrolls and selects through the view's own
/// transcript, opened at the end of the latest cell.
pub fn transcript(ui: *View) O {
    ui.selection = .{};
    ui.end();
    return .{ .kind = .transcript, .a = ui.a, .view = ui };
}

/// Ctrl+T Progress: the lines of work, read live from the view.
pub fn progressView(ui: *View) O {
    ui.selection = .{};
    return .{ .kind = .progress, .a = ui.a, .view = ui };
}

/// The visible lines' IDs, for keys that select, open or follow one.
fn progressKey(o: *O, k: v.Key, pasted: bool) !Action {
    if (pasted) return .none;
    const ui = o.view.?;
    var ar = std.heap.ArenaAllocator.init(o.a);
    defer ar.deinit();
    const all = try Progress.lines(ar.allocator(), ui, ui.now());
    const ids = try ar.allocator().alloc([]const u8, all.list.len);
    for (all.list, ids) |line, *id| id.* = line.id;
    defer ui.task_cursor = o.progress.cursor;
    // Until the window asked for arrives, PgDn asks for nothing more: each
    // next cursor once.
    if (k.codepoint == v.Key.page_down and ui.window_cursor != o.progress.cursor) return .none;
    return switch (o.progress.key(k, ids, ui.window_next)) {
        .none => .none,
        .close => .close,
    };
}

pub fn pager(a: A, runtime: *rt, archive: ?[]const u8, inline_doc: *const Doc) !O {
    var o: O = .{ .kind = .pager, .a = a };
    errdefer o.deinit();
    if (archive) |path| {
        o.archive = try Archive.open(a, runtime, path, null);
        _ = try o.archive.?.window(a, &o.body, &o.info, .{ .raw = 0 });
    } else {
        try o.info.replace(a, "inline output");
        try o.body.text.appendSlice(a, inline_doc.text.items);
        try o.body.runs.appendSlice(a, inline_doc.runs.items);
        try o.body.tabs.appendSlice(a, inline_doc.tabs.items);
    }
    return o;
}

/// A background task's archive: a live task's (`live`) or a settled result's.
/// A missing or refused file still shows the task's archive facts.
pub fn backgroundPager(a: A, runtime: *rt, path: ?[]const u8, facts: m.task.Progress, live: ?m.task.Id) !O {
    var o: O = .{ .kind = .pager, .a = a, .background = true, .task = live, .facts = facts };
    errdefer o.deinit();
    o.missing = "no verified archive";
    if (path) |p| {
        if (Archive.open(a, runtime, p, facts)) |arc| {
            o.archive = arc;
            _ = try o.archive.?.window(a, &o.body, &o.info, .{ .raw = 0 });
            return o;
        } else |err| o.missing = @errorName(err);
    }
    try o.describeMissing();
    return o;
}

fn describeMissing(o: *O) !void {
    var label: Io.Writer.Allocating = .init(o.a);
    defer label.deinit();
    try label.writer.print("{s}\n", .{o.missing});
    try m.feedback.writeArchiveStatus(&label.writer, o.facts.?);
    try o.info.replace(o.a, label.written());
}

/// Take a background pager's newest facts and the file they vouch for: a
/// running task's archive, or a settled result's verified file. `live`
/// while its task runs; a settled result ends the follow. A file that
/// appears opens at its end. Without one, an open file closes with its body
/// and only the facts remain, as does one the settled path no longer names;
/// the named file then opens. A reader at the end of the window stays at
/// the end as the saved prefix grows; one scrolled up keeps its place.
pub fn backgroundFacts(o: *O, runtime: *rt, path: ?[]const u8, facts: m.task.Progress, live: bool) !void {
    if (!live) o.task = null;
    o.facts = facts;
    if (o.archive) |arc| if (path == null or (!live and !(arc.names(runtime, path.?) catch false))) {
        arc.close(o.a);
        o.archive = null;
        o.missing = "no verified archive";
        o.body.reset();
        o.selection = .{};
        o.top = 0;
    };
    const opened = o.archive == null and path != null;
    if (opened) o.archive = Archive.open(o.a, runtime, path.?, facts) catch |err| blk: {
        o.missing = @errorName(err);
        break :blk null;
    };
    const arc = if (o.archive) |*arc| arc else return o.describeMissing();
    const tail = opened or (o.top >= o.last() and arc.end == arc.size);
    if (!(try arc.refresh(facts) or opened) or !tail) return arc.describe(o.a, &o.info);
    const width = o.body.width;
    o.selection = .{};
    _ = try arc.window(o.a, &o.body, &o.info, .{ .raw = arc.size });
    if (width == 0) return;
    try o.layout(width);
    o.top = o.last();
    o.syncTop();
}

/// Whether `y` may copy the whole loaded body: never a background log that
/// is still running or incomplete.
fn wholeCopy(o: *const O) bool {
    if (!o.background) return true;
    const facts = o.facts orelse return false;
    return o.task == null and !facts.log_incomplete;
}

fn picker(o: *const O) bool {
    return o.kind == .tree or o.kind == .logs;
}

fn entryCount(o: *const O) usize {
    if (o.kind == .tree) return o.entries.items.len;
    if (o.kind == .logs) if (o.matches) |list| return list.items.len;
    return if (o.view) |ui| ui.calls.items.len else 0;
}

fn rawIndex(o: *const O, visible: usize) usize {
    return if (o.matches) |list| list.items[visible] else visible;
}

pub fn selectedCall(o: *const O) usize {
    return o.remap orelse if (o.selected < o.entryCount()) o.rawIndex(o.selected) else 0;
}

pub fn focusedCall(o: *const O) ?usize {
    if (o.background or (o.kind != .logs and o.kind != .pager and o.kind != .command)) return null;
    const ui = o.view orelse return null;
    const i = if (o.kind == .logs) o.selectedCall() else o.selected;
    return if (i < ui.calls.items.len) ui.callAt(i).serial else null;
}

pub fn followCall(o: *O, serial: ?usize) void {
    if (o.background or (o.kind != .logs and o.kind != .pager and o.kind != .command)) return;
    const ui = o.view orelse return;
    var raw = if (o.kind == .logs) o.selectedCall() else o.selected;
    if (serial != null and o.focusedCall() != serial) {
        raw = for (0..ui.calls.items.len) |i| {
            if (ui.callAt(i).serial == serial) break i;
        } else std.math.maxInt(usize);
    }
    if (o.kind != .logs) {
        o.selected = raw;
    } else if (o.matches == null and o.remap == null) {
        o.selected = @min(raw, o.last());
    } else o.remap = raw;
}

fn query(o: *const O) *const Find.Query {
    return if (o.find.input) |*q| q else &o.find.query;
}

// Coalesce pasted characters and background updates. No scanning on a clock
// tick, no archive access, and a following key need not wait for a paint.
fn refresh(o: *O) !void {
    if (o.kind != .logs) return;
    const raw = o.remap orelse return;
    const q = o.query();
    if (o.only or q.len != 0) {
        if (o.matches == null) o.matches = .empty;
        const list = &o.matches.?;
        list.clearRetainingCapacity();
        var pos: usize = 0;
        if (o.view) |ui| for (0..ui.calls.items.len) |i| {
            const b = ui.callAt(i);
            if (o.only and !b.exceptional()) continue;
            if (q.len != 0) {
                var buf: [32]u8 = undefined;
                const number = try std.fmt.bufPrint(&buf, "#{d}", .{b.ordinal});
                if (q.find(number, false) == null and q.find(b.cmd, false) == null and q.find(b.doc.text.items, false) == null) continue;
            }
            if (i <= raw) pos = list.items.len;
            try list.append(o.a, i);
        };
        o.selected = pos;
    } else {
        if (o.matches) |*list| list.deinit(o.a);
        o.matches = null;
        o.selected = @min(raw, o.last());
    }
    o.remap = null;
    o.selection.clear();
}

pub fn bookmark(o: *const O) ?Bookmark {
    return if (o.kind == .logs) .{ .only = o.only, .query = o.find.query, .top = o.top } else o.back;
}

pub fn logs(a: A, ui: *View, selected: usize, origin: ?Bookmark) O {
    const saved = origin orelse Bookmark{};
    return .{
        .kind = .logs,
        .view = ui,
        .a = a,
        .only = saved.only,
        .find = .{ .query = saved.query },
        .top = saved.top,
        .selected = selected,
        .remap = if (origin != null) selected else null,
    };
}

/// /help speaks the interface language; the other viewers stay English.
fn strings(o: *const O) *const i18n.Strings {
    return i18n.of(if (o.kind == .help and o.view != null) o.view.?.lang else .en);
}

fn backToLogs(o: *const O) bool {
    return !o.background and (o.kind == .command or (o.kind == .pager and (o.back != null or o.entryCount() > 1)));
}

// Pin metadata when it fits. In a short window scroll it with the text
// without adding host labels to the searchable/copyable body.
fn scrollHeader(o: *const O) usize {
    const n = o.info.rows.items.len;
    return if (!o.picker() and o.height > 4 and n >= o.height - 3) n else 0;
}

fn totalRows(o: *const O) usize {
    if (o.picker()) return o.entryCount();
    const trailing = std.mem.endsWith(u8, o.body.text.items, "\n");
    return o.scrollHeader() + o.body.rows.items.len -| @intFromBool(trailing);
}

fn last(o: *const O) usize {
    return o.totalRows() -| if (o.picker()) @as(usize, 1) else o.page;
}

fn layout(o: *O, width: u16) !void {
    if (o.kind == .help and o.help_width != width) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(o.a);
        const source = if (o.find.hit) |at| Help.sourceOffset(o.marks.items, at) else null;
        try Help.build(o.a, &o.strings().help, width, &text, &o.marks);
        if (source) |at| o.find.remap(text.items, Help.displayOffset(o.marks.items, at));
        try o.body.replace(o.a, text.items);
        o.help_width = width;
    }
    if (o.info.text.items.len != 0) try o.info.layout(o.a, width);
    o.page = @max(1, o.height -| 3 -| (o.info.rows.items.len - o.scrollHeader()));
    if (!o.picker()) try o.body.layout(o.a, width);
}

fn rowAt(doc: *const Doc, pos: usize) usize {
    const rows = doc.rows.items;
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid].start <= pos) lo = mid + 1 else hi = mid;
    }
    return lo -| 1;
}

fn firstByte(o: *const O) usize {
    const row = o.top -| o.scrollHeader();
    return if (row < o.body.rows.items.len) o.body.rows.items[row].start else 0;
}

fn syncTop(o: *O) void {
    if (o.picker()) {
        const bottom = o.entryCount() -| o.page;
        o.top = std.math.clamp(o.top, o.selected + 1 -| o.page, @min(o.selected, bottom));
    }
    o.selection.port.top = o.top;
}

pub fn scroll(o: *O, by: i64) !void {
    if (o.kind == .transcript) return o.view.?.scroll(by);
    if (o.kind == .progress) return o.progress.scroll(by);
    if (o.contextList()) return o.ledger.?.scroll(by);
    if (o.sessionList()) |c| return c.scroll(by);
    try o.refresh();
    o.find.moved();
    const pos = if (o.picker()) &o.selected else &o.top;
    if (o.archive) |*arc| {
        const down = by > 0 and o.top == o.last() and arc.end < arc.size;
        const up = by < 0 and o.top == 0 and arc.offset > 0;
        if (down or up) {
            const width = o.body.width;
            o.selection = .{};
            const at = try arc.window(o.a, &o.body, &o.info, .{
                .raw = if (down) arc.end else arc.offset,
                .seed = if (down) arc.start else null,
                .delta = @as(i64, @intCast(o.firstByte())) - @as(i64, @intCast(if (down) o.body.text.items.len else 0)),
            });
            try o.layout(width);
            o.top = o.scrollHeader() + rowAt(&o.body, at);
        }
    }
    pos.* = @intCast(std.math.clamp(@as(i64, @intCast(pos.*)) +| by, 0, @as(i64, @intCast(o.last()))));
    o.syncTop();
}

fn seek(o: *O, reverse: bool) !void {
    const width = o.body.width;
    try o.find.seek(o.a, &o.body, if (o.archive) |*arc| arc else null, &o.info, o.firstByte(), reverse);
    if (o.find.hit) |at| {
        if (o.find.scan != null) return;
        if (o.archive != null) o.selection = .{};
        try o.layout(width);
        o.top = @min(o.scrollHeader() + rowAt(&o.body, at), o.last());
        o.syncTop();
    }
}

pub fn selectionRow(o: *const O, index: usize) ?Selection.Row {
    if (o.picker() or index >= o.totalRows()) return null;
    const header = o.scrollHeader();
    if (index < header) return null;
    return Selection.Row.fromDoc(&o.body, index - header);
}

pub fn mouse(o: *O, m_event: @import("input.zig").Mouse) !bool {
    const ui = o.view orelse return false;
    if (o.kind == .transcript) return ui.mouse(m_event);
    if (o.kind == .progress or o.sessionList() != null or o.contextList()) return false;
    if (o.remap != null) {
        try o.refresh();
        o.syncTop();
        o.selection.port.total = o.totalRows();
    }
    const ms = Io.Clock.awake.now(ui.io).toMilliseconds();
    switch (o.selection.mouse(o, m_event, ms, !o.picker())) {
        .none => return false,
        .paint => {},
        .copy => try ui.copySelection(o, o.selection.range.?),
        .scroll => {
            o.find.moved();
            o.top = o.selection.port.top;
            if (o.picker()) o.selected = std.math.clamp(o.selected, o.top, o.top + o.page - 1);
        },
    }
    return true;
}

/// `session` is what /resume asks of the app; its text lives as long as the overlay.
/// `agents`: /usage asks for this session's agent ledger.
pub const Action = union(enum) { none, close, logs, pager, agents, rewind: m.NodeId, session: Sessions.Action };

pub fn key(o: *O, k: v.Key, pasted: bool) !Action {
    if (o.kind == .transcript) return o.viewerKey(k, pasted);
    if (o.kind == .progress) return o.progressKey(k, pasted);
    if (o.contextList()) return o.contextKey(k, pasted);
    if (o.usagePanel()) |u| return switch (u.key(k, pasted)) {
        .none => .none,
        .close => .close,
        .agents => .agents,
    };
    if (o.sessionList()) |c| return switch (try c.key(k, pasted)) {
        .none => .none,
        .close => .close,
        else => |act| .{ .session = act },
    };
    if (!o.picker() and !pasted and o.find.input == null and k.matches('y', .{})) {
        if (o.view) |ui| {
            if (o.selection.range) |span| {
                try ui.copySelection(o, span);
            } else if (!o.wholeCopy()) {
                try ui.showFeedback("Cannot copy an incomplete background log; select text to copy it");
            } else try ui.copyDoc(&o.body, o.body.text.items);
        }
        return .none;
    }
    o.selection.clear();
    if (o.kind != .tree and o.find.input != null) {
        const accepted = o.find.edit(k, pasted);
        if (o.kind == .logs) o.remap = o.selectedCall() else if (accepted) try o.seek(false);
        return .none;
    }
    if (pasted) return .none;
    try o.refresh();
    if (o.kind == .logs and k.matches('f', .{})) {
        o.remap = o.selectedCall();
        o.only = !o.only;
        return .none;
    }
    if (o.kind != .tree and k.matches('/', .{})) {
        if (o.kind == .logs) o.remap = o.selectedCall();
        o.find.input = .{};
        return .none;
    }
    // Use a separate document so even very long, multiline commands are
    // searchable and copyable, without contaminating the output clipboard.
    if (!o.background and (o.kind == .logs or o.kind == .pager) and k.matches('c', .{}) and o.selected < o.entryCount()) {
        var cmd: O = .{
            .a = o.a,
            .kind = .command,
            .view = o.view,
            .selected = o.selectedCall(),
            .back = o.bookmark(),
        };
        errdefer cmd.deinit();
        try cmd.body.replace(o.a, o.view.?.callAt(cmd.selected).cmd);
        o.deinit();
        o.* = cmd;
        return .none;
    }
    if (!o.picker()) {
        const prev = k.matches('N', .{}) or k.matches('n', .{ .shift = true });
        if (prev or k.matches('n', .{})) {
            try o.seek(prev);
            return .none;
        }
    }
    if (k.codepoint == v.Key.escape and o.back != null) return .logs;
    if (k.codepoint == v.Key.escape and o.ledger != null) {
        try o.contextOpen(.list);
        return .none;
    }
    if (k.matches('q', .{}) or k.codepoint == v.Key.escape) return .close;
    if (o.backToLogs() and (k.matches('b', .{}) or k.matches(v.Key.backspace, .{}))) return .logs;
    switch (k.codepoint) {
        v.Key.up => try o.scroll(-1),
        v.Key.down => try o.scroll(1),
        v.Key.page_up => try o.scroll(-@as(i64, @intCast(o.page))),
        v.Key.page_down => try o.scroll(@intCast(o.page)),
        v.Key.home, v.Key.end => {
            const end = k.codepoint == v.Key.end;
            o.find.moved();
            if (o.archive) |*arc| {
                if (if (end) arc.end < arc.size else arc.offset > 0) {
                    const width = o.body.width;
                    o.selection = .{};
                    _ = try arc.window(o.a, &o.body, &o.info, .{ .raw = if (end) arc.size else 0 });
                    if (width != 0) try o.layout(width);
                }
            }
            const pos = if (o.picker()) &o.selected else &o.top;
            pos.* = if (!end) 0 else if (!o.picker() and o.body.rows.items.len == 0) std.math.maxInt(i64) else o.last();
            o.syncTop();
        },
        v.Key.enter => if (o.picker() and o.selected < o.entryCount()) {
            if (o.kind == .logs) return .pager;
            return .{ .rewind = o.entries.items[o.selected].id };
        },
        else => {},
    }
    return .none;
}

fn viewerKey(o: *O, k: v.Key, pasted: bool) !Action {
    const ui = o.view.?;
    if (pasted) return .none;
    if (k.matches('y', .{})) {
        if (ui.selection.range) |span| try ui.copySelection(ui, span);
        return .none;
    }
    ui.selection.clear();
    if (k.matches('q', .{}) or k.codepoint == v.Key.escape or k.matches('o', .{ .ctrl = true })) return .close;
    // Archived output: /logs on the last call shown, Enter opens its log.
    if (k.matches('p', .{ .ctrl = true })) return .logs;
    if (k.matches('t', .{ .ctrl = true })) ui.thinking = !ui.thinking;
    const page: i64 = @intCast(ui.page_size);
    switch (k.codepoint) {
        v.Key.up => ui.scroll(-1),
        v.Key.down => ui.scroll(1),
        v.Key.page_up => ui.scroll(-page),
        v.Key.page_down => ui.scroll(page),
        v.Key.home => ui.home(),
        v.Key.end => ui.end(),
        else => {},
    }
    return .none;
}

pub fn render(o: *O, frame: A, win: v.Window, pal: *const theme.Palette) !void {
    if (o.kind == .transcript) return o.view.?.viewer(frame, win);
    if (o.kind == .progress) return o.progress.render(frame, win, o.view.?);
    if (o.contextList()) return o.ledger.?.render(frame, win, pal, if (o.view) |ui| ui.feedback.items else "");
    if (o.sessionList()) |c| return c.render(frame, win, pal, if (o.view) |ui| ui.feedback.items else "");
    if (o.usagePanel()) |u| {
        const ui = o.view.?;
        return u.render(frame, win, pal, ui.budget.usage, ui.usage_rows.items);
    }
    const links = if (o.view) |ui| ui.links() else null;
    defer theme.wrapLinks(win);
    pal.canvas(win);
    win.hideCursor();
    if (win.width == 0 or win.height == 0) {
        o.selection = .{};
        return;
    }
    try o.refresh();
    if (o.picker()) o.selected = @min(o.selected, o.last());
    const title: []const u8 = switch (o.kind) {
        .tree => "Rewind · committed boundary tree",
        .context => if (o.ledger != null and o.ledger.?.open == .row) "Context" else "Context · working/context.jsonl (read only)",
        .logs => "Bash calls · logs",
        .pager => if (o.background) "Background log pager" else "Bash log pager",
        .command => "Bash command",
        .help => o.strings().help_title,
        .sessions => "Resume",
        .usage => "Usage",
        .transcript, .progress => unreachable,
    };
    const badge = switch (o.kind) {
        .tree, .logs => try frame.print("{d}/{d}", .{ @min(o.selected + 1, o.entryCount()), o.entryCount() }),
        .context => if (o.ledger != null and o.ledger.?.open == .row) try o.ledger.?.rowFacts(frame) else "snapshot",
        .help, .command, .transcript, .progress, .sessions, .usage => "",
        .pager => if (o.archive != null) "archive" else if (o.background) "no file" else "inline",
    };
    if (win.height > 1) {
        kit.panelHeader(pal, win, 0, title, &.{badge});
        if (win.height >= 4) kit.rule(pal, win, 1, pal.border, &.{});
    }
    const old = o.selection.port;
    const resized = old.width != 0 and (o.height != win.height or old.width != win.width);
    // The two documents have independent byte origins. Keep a scrolling header
    // anchored in the header, not at the first byte of the body.
    const in_header = o.top < o.scrollHeader();
    const anchor = if (in_header) o.info.rows.items[o.top].start else o.firstByte();
    o.height = win.height;
    // Text keeps the margins; the scrollbar sits in the right one. Narrow
    // windows have none, and the scrollbar takes the text's last column.
    const margin = kit.marginAt(win.width);
    if (margin != 0) {
        try o.layout(win.width - 2 * margin);
    } else {
        // A loaded document is immutable until an archive seek. Don't re-wrap
        // an entire window at both widths on every drag or search keystroke.
        const cols = if (!resized and old.overflow()) old.cols() else win.width;
        try o.layout(cols);
        if (cols == win.width and cols >= 4 and o.totalRows() > o.page) try o.layout(cols - 1);
    }
    const header = o.scrollHeader();

    const height: u16 = @intCast(o.page);
    const footer = if (win.height >= 3) win.height - 1 else win.height;
    var port: Selection.Viewport = .{
        .width = win.width,
        .y = footer - height,
        .height = height,
        .total = o.totalRows(),
        .x = if (o.picker()) 0 else margin,
        .inset = margin,
    };
    // List rows put their marker in the left margin; text starts after it.
    const rows = theme.strip(win, 0, port.cols());
    const body = theme.strip(win, margin, port.cols() -| margin);
    var y: u16 = @min(2, port.y);
    if (!o.picker()) {
        if (o.find.hit) |at| {
            o.top = header + rowAt(&o.body, at);
        } else if (resized) {
            o.top = if (in_header) @min(header, rowAt(&o.info, anchor)) else header + rowAt(&o.body, anchor);
        }
        o.top = @min(o.top, o.last());
    }
    o.syncTop();
    for (o.info.rows.items[@min(header, o.top)..]) |row| {
        if (o.height <= 4 or y >= footer or (o.picker() and y >= port.y)) break;
        o.info.paint(pal, body, y, row, .{ .fg = pal.subtle }, links);
        y += 1;
    }
    if (o.picker()) {
        var log_cols: View.LogColumns = .{};
        if (o.kind == .logs) for (0..o.entryCount()) |i| try o.view.?.fitLog(frame, &log_cols, o.rawIndex(i));
        for (o.top..o.entryCount()) |i| {
            if (y >= footer) break;
            const active = i == o.selected;
            const bg = kit.listRow(pal, rows, y, active, .default);
            const row = theme.strip(rows, kit.item_x, rows.width);
            const style: v.Style = .{ .fg = if (active) pal.text else pal.subtle, .bg = bg };
            if (o.kind == .logs) {
                try o.view.?.logRow(frame, row, y, o.rawIndex(i), style, log_cols);
            } else try Doc.label(frame, pal, row, y, o.entries.items[i].label, style, links);
            y += 1;
        }
    } else {
        for (o.body.rows.items[o.top -| header..]) |row| {
            if (y >= footer) break;
            o.body.paint(pal, body, y, row, .{ .fg = pal.text }, links);
            // One mark per line; a key wider than a narrow window wraps.
            if (o.kind == .help) {
                const line = std.mem.countScalar(u8, o.body.text.items[0..row.start], '\n');
                if (line < o.marks.items.len) Help.style(pal, body, y, o.marks.items[line]);
            }
            o.find.highlight(body, pal, y, o.body.text.items, row);
            y += 1;
        }
    }
    port.top = o.top;
    o.selection.place(port);
    pal.selection(win, &o.selection, o);
    if (footer == win.height) return;
    // Feedback and find messages are whole lines; everything else is key hints.
    const feedback = if (o.view) |ui| ui.feedback.items else "";
    const words = &o.strings().viewer;
    const message = if (feedback.len != 0) feedback else if (o.picker()) null else try o.find.hint(frame, words);
    if (message) |text| {
        _ = pal.write(kit.panel(win), footer, margin, try Doc.single(frame, text), .{ .fg = pal.subtle });
        return;
    }
    const q = try Doc.single(frame, o.query().text());
    const keys: []const []const u8 = if (o.kind == .logs and o.find.input != null)
        try frame.dupe([]const u8, &.{ try frame.print("/{s}", .{q}), "# / command / retained output", "Enter apply", "Esc cancel" })
    else if (o.kind == .logs)
        try frame.dupe([]const u8, &.{ if (o.only) "f issues" else "f all", try frame.print("/{s} (retained)", .{q}), "↑/↓", "Enter log", "c command", "Esc/q close" })
    else if (o.picker())
        &.{ "↑/↓", "PgUp/PgDn", "Enter selects", "Esc/q close" }
    else blk: {
        var list: std.ArrayList([]const u8) = .empty;
        if (o.backToLogs()) try list.append(frame, "b calls");
        if (o.kind == .pager and !o.background) try list.append(frame, "c command");
        try list.appendSlice(frame, &.{ words.copy, words.find, words.next });
        try list.appendSlice(frame, if (o.back != null or o.ledger != null) @as([]const []const u8, &.{ "Esc back", words.quit }) else &.{ "PgUp/PgDn", "Home/End", words.wheel, words.close });
        break :blk list.items;
    };
    kit.footer(pal, win, footer, keys, &.{});
}

test "fuzz overlay navigation, resize and bounded chunked pager" {
    try std.testing.fuzz({}, fuzz, .{});
}

fn fuzz(_: void, smith: *std.testing.Smith) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var o: O = .{ .kind = .pager, .a = a };
    var rand: [192]u8 = undefined;
    smith.bytes(&rand);
    const bytes = try std.mem.concat(a, u8, &.{ "界\x1b[31mred\x1b]2;blocked\x07\n", &rand, "\x1b\\\n尾" });
    var buf: [20]u8 = undefined;
    var rd = Io.Reader.fixed(bytes);
    const cap = smith.valueRangeAtMost(u16, 0, @intCast(bytes.len));
    try Archive.read(&o.body, a, &rd, cap, buf[0..smith.valueRangeAtMost(u8, 1, buf.len)]);
    try o.body.finish(a);
    var oracle: Doc = .{};
    try oracle.replace(a, bytes[0..cap]);
    try t.expectEqualStrings(oracle.text.items, o.body.text.items);
    try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items));
    try t.expect(std.mem.findAny(u8, o.body.text.items, "\x07\x1b") == null);
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |i| try o.entries.append(a, .{ .id = @fromBackingInt(i), .label = "entry" });
    const keys = [_]u21{ v.Key.home, v.Key.end, v.Key.page_up, v.Key.page_down, v.Key.up, v.Key.down, v.Key.enter, v.Key.backspace, v.Key.escape, 'b', 'q', '/', 'n', 'N' };
    for (0..20) |_| {
        o.kind = smith.value(Kind);
        try o.body.layout(a, smith.valueRangeAtMost(u8, 1, 40));
        o.page = smith.valueRangeAtMost(u8, 1, 22);
        try o.scroll(smith.value(i8));
        const act = try o.key(.{ .codepoint = keys[smith.valueRangeAtMost(u8, 0, keys.len - 1)] }, smith.value(bool));
        if (act == .rewind) try t.expect(o.kind == .tree and o.entries.items[o.selected].id == act.rewind);
        if (o.picker()) try t.expect(o.selected < @max(1, o.entryCount())) else try t.expect(o.top <= o.last());
        for (o.body.rows.items) |row| try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items[row.start..row.end]));
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{ .read = true });
    defer file.close(t.io);
    try file.writePositionalAll(t.io, bytes, 0);
    o = .{
        .a = a,
        .kind = .pager,
        .height = 10,
        .archive = .{
            .io = t.io,
            .file = file,
            .name = "archive",
            .size = bytes.len,
            .span = 80,
        },
    };
    _ = try o.archive.?.window(a, &o.body, &o.info, .{ .raw = 0 });
    try o.layout(32);
    o.top = o.last();
    try o.scroll(3);
    try t.expect(o.archive.?.offset > 0);
    _ = try o.key(.{ .codepoint = '/' }, false);
    _ = try o.key(.{ .codepoint = 'x', .text = bytes }, true);
    const input = &o.find.input.?;
    try t.expect(std.unicode.utf8ValidateSlice(input.buf[0..input.len]));
    try t.expect(std.mem.findAny(u8, input.buf[0..input.len], "\x1b\r\n\x07") == null);
    _ = try o.key(.{ .codepoint = 'x' }, false);
    for ([_]u21{ v.Key.enter, 'n', 'N', v.Key.home, v.Key.end, v.Key.up }) |cp| {
        o.height = smith.valueRangeAtMost(u8, 1, 24);
        try o.layout(smith.valueRangeAtMost(u8, 1, 80));
        try o.scroll(smith.value(i8));
        _ = try o.key(.{ .codepoint = cp }, false);
        try t.expect(o.top <= o.last() and o.archive.?.end <= bytes.len);
        try t.expect(std.unicode.utf8ValidateSlice(o.body.text.items));
        try t.expect(std.mem.findAny(u8, o.body.text.items, "\x1b\x07") == null);
    }
}

test "rewind picker moves the focus indicator and selection background on real vaxis cells" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o: O = .{ .a = a, .kind = .tree };
    try o.entries.appendSlice(a, &.{ .{ .id = .root, .label = "root" }, .{ .id = @fromBackingInt(1), .label = "leaf" } });
    for (0..2) |selected| for (std.enums.values(theme.Builtin)) |name| {
        const pal = theme.palette(name);
        o.selected = selected;
        try o.render(a, vx.window(), pal);
        var found: usize = 0;
        for (0..8) |y| {
            const row: u16 = @intCast(y);
            const cell = vx.window().readCell(2, row).?;
            if (!std.mem.eql(u8, cell.char.grapheme, "r") and !std.mem.eql(u8, cell.char.grapheme, "l")) continue;
            const active = selected == @intFromBool(cell.char.grapheme[0] == 'l');
            try t.expect(!cell.style.reverse);
            try t.expectEqual(if (active) pal.selection_bg else v.Color.default, cell.style.bg);
            try t.expectEqual(if (active) pal.text else pal.subtle, cell.style.fg);
            const indicator = vx.window().readCell(0, row).?;
            try t.expectEqual(active, std.mem.eql(u8, indicator.char.grapheme, kit.glyph.select));
            if (active) try t.expectEqual(pal.focus, indicator.style.fg);
            found += 1;
        }
        try t.expectEqual(@as(usize, 2), found);
    };
}

test "logs reuse the rewind selector, show live call states and navigate by page" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 10, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const labels = [_][]const u8{ "OK", "exit=7", "TIMEOUT", "CANCELLED", "NO_EXIT", "RUN", "QUEUED" };
    for (labels, 0..) |id, i| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "  printf \x1b[31mtest\nsecret" } } });
        // Durations, sizes and line counts of different widths.
        if (i < 5) try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = if (i == 1) "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n" else "first\nlast\n",
            .code = if (i == 0) 0 else if (i == 4) null else 7,
            .failed = i != 0,
            .timed_out = i == 2,
            .cancelled = i == 3,
            .bytes = if (i == 3) 512 else 2048,
            .ms = if (i == 2) 1234 else 9,
            .archive = if (i == 0) "out.log" else null,
        } });
    }
    var o: O = .{ .a = a, .kind = .logs, .view = &ui, .selected = 6 };
    const pal = ui.palette();
    const w = vx.window();
    try o.render(a, w, pal);
    try ui.update(.{ .tool_started = "RUN" });
    try o.render(a, w, pal);
    for (labels, 0..) |state, i| {
        const y: u16 = @intCast(i + 2);
        var text: std.ArrayList(u8) = .empty;
        for (0..w.width) |x| try text.appendSlice(a, w.readCell(@intCast(x), y).?.char.grapheme);
        const label = try a.print("#{d} {s} $printf test…", .{ i + 1, state });
        try t.expect(std.mem.find(u8, text.items, label) != null);
        if (i == 1) try t.expectEqual(pal.warning, w.readCell(5, y).?.style.fg);
        if (i >= 2 and i <= 4) try t.expectEqual(pal.@"error", w.readCell(5, y).?.style.fg);
        // The facts end at the right margin, `[log]` after the columns.
        if (i == 0) try t.expect(std.mem.endsWith(u8, text.items, "9ms  2.0 KiB   2L  [log]  "));
        try t.expectEqual(i == 6, v.Color.eql(w.readCell(2, y).?.style.bg, pal.selection_bg));
    }
    // Each fact column ends in one column on every row that has facts, the
    // durations (9ms, 1234ms), sizes (2.0 KiB, 512 B) and counts (2L, 12L)
    // of different widths: before the 5-column notes field at the margin.
    for (2..7) |y| {
        for ([_]u16{ 55, 56, 65, 70 }, [_][]const u8{ "m", "s", "B", "L" }) |x, c| try t.expectEqualStrings(c, w.readCell(x, @intCast(y)).?.char.grapheme);
    }
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 8).?.char.grapheme);
    o.page = 3;
    for ([_]u21{ v.Key.up, v.Key.page_up, v.Key.home, v.Key.down, v.Key.page_down, v.Key.end }, [_]usize{ 5, 2, 0, 1, 4, 6 }) |k, i| {
        try t.expect(try o.key(.{ .codepoint = k }, false) == .none);
        try t.expectEqual(i, o.selected);
    }
    try t.expect(try o.key(.{ .codepoint = v.Key.enter }, false) == .pager);
    o.kind = .pager;
    try o.render(a, w, pal);
    try t.expectEqualStrings("b", w.readCell(2, 9).?.char.grapheme);
    try t.expect(try o.key(.{ .codepoint = v.Key.backspace }, false) == .logs);
}

test "pager End and Home seek a single validated 512 KiB window across a UTF-8 boundary" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try rt.init(a, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    try tmp.dir.createDirPath(t.io, "artifacts");
    const path = "artifacts/1-" ++ @as([64]u8, @splat('a')) ++ ".log";
    const size = 3 * Archive.limit;
    const marker = "UNIQUE-FINAL-LINE\n";
    {
        const f = try tmp.dir.createFile(t.io, path, .{});
        defer f.close(t.io);
        var chunk: [4096]u8 = @splat('x');
        for (0..64) |i| chunk[i * 64 + 63] = '\n';
        for (0..size / chunk.len) |i| {
            for (0..64) |j| _ = try std.fmt.bufPrint(chunk[j * 64 ..][0..6], "{d:0>6}", .{i * 64 + j});
            try f.writePositionalAll(t.io, &chunk, i * chunk.len);
        }
        try f.writePositionalAll(t.io, "\x1b[31mred\x1b[0m", Archive.limit + 1024 + 12);
        try f.writePositionalAll(t.io, "\x1b]2;UNTRUSTED-CAPTION\x07", Archive.limit + 2048);
        try f.writePositionalAll(t.io, "\x1b[1mfail\x1b[0med", Archive.limit + 32768 - 9);
        try f.writePositionalAll(t.io, "Failed", size - 2048);
        try f.writePositionalAll(t.io, "HEAD\n", 0);
        try f.writePositionalAll(t.io, "界TAIL\n", size - Archive.limit - 1);
        try f.writePositionalAll(t.io, "\n" ++ marker, size - marker.len - 1);
    }
    var o = try pager(a, &engine, path, &.{});
    defer o.deinit();
    try tmp.dir.deleteFile(t.io, path); // navigation must not reopen an untrusted path
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 12, .cols = 90, .x_pixel = 0, .y_pixel = 0 });
    for ([_]?u21{ null, v.Key.end, v.Key.home }) |keycode| {
        if (keycode) |k| _ = try o.key(.{ .codepoint = k }, false);
        try o.render(ar.allocator(), vx.window(), theme.palette(.main));
        const text = o.body.text.items;
        if (keycode == v.Key.end) {
            try t.expect(std.mem.startsWith(u8, o.info.text.items, "bytes 1048576..1572864"));
            try t.expectEqual(@as(usize, Archive.limit - 2), text.len);
            try t.expect(std.mem.startsWith(u8, text, "TAIL\n"));
            try t.expect(o.top > 0 and o.top == o.last());
            const bottom = o.body.rows.items[o.top + o.page - 1];
            try t.expectEqualStrings(marker, text[bottom.start..]);
        } else {
            try t.expect(std.mem.startsWith(u8, o.info.text.items, "bytes 0..524288"));
            try t.expectEqual(@as(usize, Archive.limit), text.len);
            try t.expect(o.top == 0 and std.mem.startsWith(u8, text, "HEAD\n"));
            try t.expect(std.mem.find(u8, text, marker) == null);
        }
    }
    for ([_]u21{ v.Key.down, v.Key.page_down }) |k| {
        o.top = o.last();
        const before = try lineNumber(&o);
        const step = if (k == v.Key.down) 1 else o.page;
        _ = try o.key(.{ .codepoint = k }, false);
        try t.expectEqual(Archive.limit / 2, o.archive.?.offset);
        try t.expectEqual(before + step, try lineNumber(&o));
        o.top = 0;
        const first = try lineNumber(&o);
        _ = try o.key(.{ .codepoint = if (k == v.Key.down) v.Key.up else v.Key.page_up }, false);
        try t.expectEqual(0, o.archive.?.offset);
        try t.expectEqual(first - step, try lineNumber(&o));
    }
    o.top = o.last();
    const edge = try lineNumber(&o);
    try o.scroll(3);
    try t.expectEqual(edge + 3, try lineNumber(&o));
    o.top = 0;
    const first = try lineNumber(&o);
    try o.scroll(-3);
    try t.expectEqual(first - 3, try lineNumber(&o));
    _ = try o.key(.{ .codepoint = v.Key.home }, false);
    try lookup(&o, "UNTRUSTED-CAPTION");
    try t.expectEqual(.missing, o.find.status);
    try t.expectEqual(0, o.archive.?.offset);
    try lookup(&o, "failed");
    try t.expectEqual(.found, o.find.status);
    try t.expectEqualStrings("failed", o.body.text.items[o.find.hit.?..][0..6]);
    try t.expect(o.archive.?.offset > 0 and o.archive.?.end < size);
    try t.expect(o.firstByte() <= o.find.hit.? and o.find.hit.? - o.firstByte() < 64);
    _ = try o.key(.{ .codepoint = 'n' }, false);
    try t.expectEqualStrings("Failed", o.body.text.items[o.find.hit.?..][0..6]);
    _ = try o.key(.{ .codepoint = 'N' }, false);
    try t.expectEqualStrings("failed", o.body.text.items[o.find.hit.?..][0..6]);
    const old = o.top;
    const offset = o.archive.?.offset;
    try lookup(&o, "UNTRUSTED-CAPTION");
    try t.expectEqual(.missing, o.find.status);
    try t.expect(o.top == old and offset == o.archive.?.offset);
    try t.expect(o.body.text.capacity <= Archive.limit);
}

test "pager repaints blank cells, raw text and SGR resets in the active palette" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 8, .cols = 50, .x_pixel = 0, .y_pixel = 0 });
    var o: O = .{ .a = a, .kind = .pager };
    try o.info.replace(a, "inline output");
    try o.body.replace(a, "a\x1b[31mb\x1b[0mc");
    const win = vx.window();
    for (std.enums.values(theme.Builtin)) |name| {
        const pal = theme.palette(name);
        try o.render(a, win, pal);
        try t.expectEqual(pal.overlay_bg, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 1).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(3, 3).?.style.bg);
        try t.expectEqual(1, win.readCell(3, 3).?.style.fg.index);
        for ([_]u16{ 0, 2, 4, 49 }) |x| {
            try t.expectEqual(pal.text, win.readCell(x, 3).?.style.fg);
            try t.expectEqual(v.Color.default, win.readCell(x, 3).?.style.bg);
        }
    }
}

fn lookup(o: *O, text: []const u8) !void {
    _ = try o.key(.{ .codepoint = '/' }, false);
    _ = try o.key(.{ .codepoint = 'x', .text = text }, true);
    _ = try o.key(.{ .codepoint = v.Key.enter }, false);
}

fn lineNumber(o: *const O) !usize {
    return std.fmt.parseUnsigned(usize, o.body.text.items[o.firstByte()..][0..6], 10);
}

test "context and inline pager share smart case, highlights, wrap and miss position" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 48, .rows = 7, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 48,
        .height = 7,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const pal = theme.palette(.moon);
    for ([_]Kind{ .context, .pager }) |kind| {
        var o: O = .{ .kind = kind, .a = a };
        try o.body.replace(a, "A\x1b[31mlpha\x1b[0m alpha\nother\nlast\nALPHA\nend");
        try o.render(a, w, pal);
        try lookup(&o, "alpha");
        try t.expectEqual(0, o.find.hit.?);
        try o.render(a, w, pal);
        try t.expectEqual(pal.warning, w.readCell(5, 2).?.style.bg);
        try t.expectEqual(pal.focus, w.readCell(8, 2).?.style.bg);
        try t.expectEqual(v.Color.default, w.readCell(7, 2).?.style.bg);
        _ = try o.key(.{ .codepoint = 'n' }, false);
        try t.expectEqual(6, o.find.hit.?);
        _ = try o.key(.{ .codepoint = 'N' }, false);
        _ = try o.key(.{ .codepoint = 'N' }, false);
        try t.expectEqual(.wrapped, o.find.status);
        try t.expectEqual(1, o.top);
        try lookup(&o, "Alpha");
        try t.expectEqual(.wrapped, o.find.status);
        try t.expectEqual(0, o.find.hit.?);
        _ = try o.key(.{ .codepoint = 'n' }, false);
        try t.expectEqual(.wrapped, o.find.status);
        try o.scroll(1);
        try lookup(&o, "aLPha");
        try t.expectEqual(.missing, o.find.status);
        try t.expectEqual(1, o.top);
    }
}

test "archive scan pauses at 16 MiB and resumes with decoder and overlap intact" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "big", .{ .read = true });
    const boundary = Archive.limit + 16 * 1024 * 1024;
    try file.writePositionalAll(t.io, "fail\x1b[0med\n", boundary - 6);
    var o: O = .{
        .a = a,
        .kind = .pager,
        .height = 12,
        .archive = .{
            .file = file,
            .io = t.io,
            .size = try file.length(t.io),
            .name = try a.dupe(u8, "big"),
        },
    };
    defer o.deinit();
    _ = try o.archive.?.window(a, &o.body, &o.info, .{ .raw = 0 });
    try o.layout(80);
    try lookup(&o, "failed");
    try t.expectEqual(.limited, o.find.status);
    try t.expectEqual(boundary, o.find.scan.?.pos);
    try t.expect(std.mem.find(u8, (try o.find.hint(a, &i18n.of(.en).viewer)).?, "n/N continue") != null);
    try t.expectEqual(0, o.archive.?.offset);
    _ = try o.key(.{ .codepoint = 'n' }, false);
    try t.expectEqual(.found, o.find.status);
    try t.expectEqualStrings("failed\n", o.body.text.items[o.find.hit.?..]);
    _ = try o.key(.{ .codepoint = 'N' }, false);
    try t.expectEqual(.limited, o.find.status);
    _ = try o.key(.{ .codepoint = 'N' }, false);
    try t.expectEqual(.wrapped, o.find.status);
}

test "context ledger separates last and cumulative usage, unknowns and lineage differences" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const shell: m.ShellSnapshot = .{ .cwd = "/repo", .env_delta = &.{.{ .key = "A", .value = "B" }} };
    const empty = try contextInfo(a, .root, .{}, 0, shell);
    for ([_][]const u8{ "head #0", "file 0 bytes / 8 MiB (0%)", "last in ?/? · ? · cached ? · out ?", "Σ in 0 · cached 0 (?) · out 0 · cost ? · turn 0" }) |field| try t.expect(std.mem.find(u8, empty, field) != null);
    for ([_][]const u8{ "<1%", "cached 0 (0%)", "$0", "(cfg)", "counts differ" }) |bad| try t.expect(std.mem.find(u8, empty, bad) == null);
    var b: m.Budget = .{
        .usage = .{ .input = 30, .cached = 15, .output = 9, .turn = 3 },
        .last_in = 12,
        .last_cached = 5,
        .last_out = 4,
        .capacity = 60,
        .file = .{ .rows = 7, .notes = 2, .users = 1, .bytes = 6 * 1024 * 1024 },
        .context_edits = 1,
        .lineage_users = 2,
    };
    const info = try contextInfo(a, @fromBackingInt(8), b, 2, shell);
    for ([_][]const u8{
        "head #8 · 7 rows · 2 notes · 2 opaque blobs · 1 context edits",
        "6291456 bytes / 8 MiB (75%) · users 1 · lineage_users 2",
        "User counts differ",
        "immutable execution facts remain in session.jsonl",
        "last in 12/60(cfg) · ~20% · cached 5 · out 4",
        "Σ in 30 · cached 15 (50%) · out 9 · cost ? · turn 3",
        "cwd /repo · env_delta 1",
    }) |field| try t.expect(std.mem.find(u8, info, field) != null);
    b.soft_budget = 10;
    try t.expect(std.mem.find(u8, try contextInfo(a, .root, b, 2, shell), "last in 12/60(cfg) · ~20% · soft 10 (120%) · cached 5") != null);
    b.last_cached = 0;
    try t.expect(std.mem.find(u8, try contextInfo(a, .root, b, 2, shell), "cached 0* · out 4") != null);
    b.last_stale = true;
    b.usage.cost_microusd = 2500001;
    const stale = try contextInfo(a, .root, b, 2, shell);
    try t.expect(std.mem.find(u8, stale, "last in 12/60(cfg) · pre-edit (stale) · soft 10 (pre-edit (stale)) · cached ? · out 4") != null);
    try t.expect(std.mem.find(u8, stale, "~20%") == null);
    try t.expect(std.mem.find(u8, stale, "cost $2.500001") != null);
}

test "short context overlay scrolls past the ledger and finds only working rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 40, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 40,
        .height = 8,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var o: O = .{ .a = a, .kind = .context };
    try o.info.replace(a, try contextInfo(a, .root, .{}, 0, .{ .cwd = "/" }));
    try o.body.replace(a, "first\nsecond\nturn\nthird\nfourth\nfifth\nlast");
    const pal = theme.palette(.main);
    try o.render(a, w, pal);
    try t.expectEqualStrings("h", w.readCell(2, 2).?.char.grapheme);
    _ = try o.key(.{ .codepoint = '/' }, false);
    _ = try o.key(.{ .codepoint = 't', .text = "turn" }, true);
    _ = try o.key(.{ .codepoint = v.Key.enter }, false);
    try o.render(a, w, pal);
    try t.expectEqual(13, o.find.hit.?);
    try t.expectEqualStrings("t", w.readCell(2, 2).?.char.grapheme);
    _ = try o.key(.{ .codepoint = v.Key.end }, false);
    try o.render(a, w, pal);
    try t.expectEqualStrings("l", w.readCell(2, 6).?.char.grapheme);
}

test "context height changes preserve the first body row across pinned and scrolling headers" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 100, .rows = 9, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 100,
        .height = 9,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const short = tall.child(.{ .height = 8 });
    const pal = theme.palette(.main);
    var o: O = .{ .a = a, .kind = .context };
    try o.info.replace(a, try contextInfo(a, .root, .{}, 0, .{ .cwd = "/" }));
    try o.body.replace(a, "A\nB\nC\nD\nE\nF\nG\nH\nI");
    try o.render(a, short, pal);
    try t.expectEqual(5, o.scrollHeader());
    try t.expectEqualStrings("h", short.readCell(2, 2).?.char.grapheme);
    try o.scroll(6);
    for ([_]v.Window{ short, tall, short, tall }) |w| {
        try o.render(a, w, pal);
        try t.expect(o.find.hit == null);
        try t.expectEqual(2, o.firstByte());
        try t.expectEqualStrings("B", w.readCell(2, if (w.height == 8) 2 else 7).?.char.grapheme);
    }
    try o.scroll(2);
    try o.render(a, short, pal);
    try t.expectEqualStrings("D", short.readCell(2, 2).?.char.grapheme);
    _ = try o.key(.{ .codepoint = v.Key.home }, false);
    try o.render(a, short, pal);
    try t.expectEqualStrings("h", short.readCell(2, 2).?.char.grapheme);
}

test "all overlays reserve exactly one column on overflow, pickers drag without selecting text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 18, .rows = 12, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 18,
        .height = 12,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    const win = tall.child(.{ .height = 7 });
    const pal = theme.palette(.main);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    for (std.enums.values(Kind)) |kind| {
        // Their own layouts, tested with them; /help lays out its own rows.
        if (kind == .transcript or kind == .progress or kind == .usage or kind == .help) continue;
        var o: O = .{ .a = a, .kind = kind, .view = &ui };
        if (o.picker()) {
            for (0..8) |i| {
                const id = try a.print("test-{d}", .{i});
                if (kind == .tree) try o.entries.append(a, .{ .id = .root, .label = id }) else try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
            }
        } else try o.body.replace(a, "0\n1\n2\n3\n4\n5\n6\n7\n");
        try o.render(a, win, pal);
        try t.expectEqualStrings("▕", win.readCell(17, 2).?.char.grapheme);
        try t.expectEqual(pal.muted, win.readCell(17, 3).?.style.fg);
        try t.expect(try o.mouse(.{ .col = 17, .row = 3, .kind = .press, .button = .left }));
        try t.expect(try o.mouse(.{ .col = 16, .row = 5, .kind = .drag, .button = .left }));
        try o.render(a, win, pal);
        try t.expectEqual(4, o.top);
        try t.expectEqual(pal.subtle, win.readCell(17, 5).?.style.fg);
        try t.expect(try o.mouse(.{ .col = 16, .row = 5, .kind = .release, .button = .left }));
        if (o.picker()) {
            try t.expectEqual(4, o.selected);
            _ = try o.mouse(.{ .col = 1, .row = 3, .kind = .press, .button = .left });
            _ = try o.mouse(.{ .col = 4, .row = 4, .kind = .drag, .button = .left });
            _ = try o.mouse(.{ .col = 4, .row = 4, .kind = .release, .button = .left });
            _ = try o.key(.{ .codepoint = v.Key.down }, false);
            try t.expectEqual(5, o.selected);
        } else try t.expectEqual(17, o.body.width);
        try t.expect(o.selection.range == null and ui.pending.items.len == 0);
        try o.render(a, tall, pal);
        try t.expectEqual(18, o.selection.port.cols());
        if (!o.picker()) try t.expectEqual(18, o.body.width);
    }
}

test "picker resize clamps top to the last full page and keeps the entire thumb in bounds" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 40, .rows = 14, .x_pixel = 0, .y_pixel = 0 });
    const tall: v.Window = .{
        .screen = &screen,
        .width = 40,
        .height = 14,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    inline for (.{ .logs, .tree }) |kind| {
        var o: O = .{ .kind = kind, .a = a, .view = &ui, .selected = 9 };
        for (0..10) |i| {
            const id = try a.print("entry-{d}", .{i});
            if (kind == .tree) try o.entries.append(a, .{ .id = .root, .label = id }) else try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        }
        for ([_]u16{ 6, 10, 14 }, [_]usize{ 7, 3, 0 }) |height, top| {
            try o.render(a, tall.child(.{ .height = height }), ui.palette());
            const p = o.selection.port;
            try t.expectEqual(top, p.top);
            try t.expect(p.top <= p.total -| p.height);
            if (p.thumb()) |bar| try t.expect(bar.y >= p.y and bar.y + bar.len <= p.y + p.height);
            try t.expectEqualStrings(kit.glyph.select, tall.readCell(0, @intCast(p.y + o.selected - top)).?.char.grapheme);
        }
    }
}

test "overlay anchors header and body bytes independently and applies wheel before drag" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 12, .rows = 8, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 12,
        .height = 8,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: O = .{ .a = a, .kind = .pager, .view = &ui };
    try o.info.replace(a, "inline output");
    try o.body.replace(a, "1234567890\nB\nC\nD\nE\nF\nG\nH\nI\nJ");
    for ([_]u16{ 12, 7 }) |width| {
        try o.render(a, w.child(.{ .height = 5, .width = width }), ui.palette());
        try t.expectEqual(0, o.top);
        try t.expect(o.scrollHeader() > 0 and o.selectionRow(0) == null);
        try t.expectEqualStrings("i", w.readCell(0, 2).?.char.grapheme);
    }
    try o.render(a, w.child(.{ .width = 11 }), ui.palette());
    try o.scroll(1);
    for ([_]u16{ 11, 6, 11 }) |width| {
        try o.render(a, w.child(.{ .width = width }), ui.palette());
        try t.expectEqual(11, o.firstByte());
        try t.expectEqualStrings("B", w.readCell(0, o.selection.port.y).?.char.grapheme);
    }
    for ([_]bool{ false, true }) |paint| {
        o = .{ .a = a, .kind = .command, .view = &ui };
        try o.body.replace(a, "a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
        try o.render(a, w, ui.palette());
        _ = try o.mouse(.{ .row = 3, .col = 0, .kind = .press, .button = .left });
        try o.scroll(3);
        if (paint) try o.render(a, w, ui.palette());
        _ = try o.mouse(.{ .row = 6, .col = 0, .kind = .drag, .button = .left });
        _ = try o.mouse(.{ .row = 6, .col = 0, .kind = .release, .button = .left });
        try t.expectEqual(4, o.top);
        try t.expectEqualStrings(try @import("term_proto").clipboard(a, "b\nc\nd\ne\nf\ng\nh\ni"), ui.pending.items);
        ui.pending.clearRetainingCapacity();
    }
}

test "archive y restores only TABs in the loaded window, not decoder look-behind" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    const tail = "    abc\tdef\n";
    const file = try tmp.dir.createFile(t.io, "log", .{ .read = true });
    try file.writePositionalAll(t.io, "\tbefore\n" ++ tail, 0);
    const size = try file.length(t.io);
    var o: O = .{
        .a = a,
        .kind = .pager,
        .view = &ui,
        .archive = .{
            .file = file,
            .io = t.io,
            .size = size,
            .span = tail.len,
            .name = try a.dupe(u8, "log"),
        },
    };
    defer o.deinit();
    _ = try o.archive.?.window(a, &o.body, &o.info, .{ .raw = size });
    _ = try o.key(.{ .codepoint = 'y' }, false);
    const record = try @import("term_proto").clipboard(a, tail);
    defer a.free(record);
    try t.expectEqualStrings(record, ui.pending.items);
}

test "tiny modal windows keep one usable row, not just the title and metadata" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 32, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{
        .screen = &screen,
        .width = 32,
        .height = 6,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "cmd" } } });
    for ([_]Kind{ .logs, .pager, .command }) |kind| {
        var o: O = .{ .a = a, .kind = kind, .view = &ui };
        if (kind == .pager) try o.info.replace(a, "inline output");
        try o.body.replace(a, "XYZ");
        for (1..5) |rows| for (1..33) |cols| {
            const win = w.child(.{ .height = @intCast(rows), .width = @intCast(cols) });
            try o.render(a, win, ui.palette());
            // Text keeps the margin from 20 columns; the logs marker sits in it.
            const x = if (kind == .logs) 0 else kit.marginAt(win.width);
            try t.expectEqualStrings(if (kind == .logs) kit.glyph.select else "X", win.readCell(x, o.selection.port.y).?.char.grapheme);
        };
    }
}

fn screenRow(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return std.mem.trimEnd(u8, text.items, " ");
}

fn screenText(a: A, w: v.Window) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..w.height) |y| try text.print(a, "{s}\n", .{try screenRow(a, w, @intCast(y))});
    return text.items;
}

/// The text of row `y` from column `from` to `to`.
fn cellSpan(a: A, w: v.Window, y: u16, from: u16, to: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x = from;
    while (x < @min(to, w.width)) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return text.items;
}

fn testScreen(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .cols = cols, .rows = rows, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

test "/help: headings, keys and one description column inside the margins at 120 and 60 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    inline for (comptime std.enums.values(i18n.Language)) |lang| for ([_]u16{ 120, 60 }) |cols| {
        const words = i18n.of(lang);
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .lang = lang };
        const pal = ui.palette();
        var o = O.help(a, &ui);
        const w = try testScreen(a, cols, 60);
        try o.render(a, w, pal);
        try t.expectEqualStrings(words.help_title, std.mem.trimStart(u8, try screenRow(a, w, 0), " "));
        // Every row keeps two blank columns on each side.
        for (2..59) |y| for ([_]u16{ 0, 1, cols - 2, cols - 1 }) |x| {
            t.expectEqualStrings(" ", w.readCell(x, @intCast(y)).?.char.grapheme) catch |e| {
                std.debug.print("{t} at {d}: column {d} of row {d}: {s}\n", .{ lang, cols, x, y, try screenRow(a, w, @intCast(y)) });
                return e;
            };
        };
        var keys: u16 = 0;
        for (words.help.groups) |g| for (g.rows) |r| {
            keys = @max(keys, theme.width(r.key));
        };
        const desc_x = kit.margin + keys + 2;
        // Each key bold at the margin, its description plain in the shared column.
        var rows: usize = 0;
        for (words.help.groups) |g| {
            const heading = for (2..59) |y| {
                if (std.mem.eql(u8, try screenRow(a, w, @intCast(y)), try std.fmt.allocPrint(a, "  {s}", .{g.title}))) break @as(u16, @intCast(y));
            } else return error.TestUnexpectedResult;
            try t.expectEqual(pal.accent, w.readCell(kit.margin, heading).?.style.fg);
            try t.expect(w.readCell(kit.margin, heading).?.style.bold);
            var y = heading + 1;
            for (g.rows) |r| {
                try t.expectEqualStrings(r.key, std.mem.trim(u8, try cellSpan(a, w, y, 0, desc_x), " "));
                try t.expect(w.readCell(kit.margin, y).?.style.bold);
                const first = try cellSpan(a, w, y, desc_x, cols);
                try t.expect(first.len != 0 and std.mem.startsWith(u8, r.about, first[0..@min(first.len, 3)]));
                try t.expect(!w.readCell(desc_x, y).?.style.bold);
                y += 1;
                // Wrapped lines stay in the description column.
                while ((try screenRow(a, w, y)).len != 0 and std.mem.trim(u8, try cellSpan(a, w, y, 0, desc_x), " ").len == 0) : (y += 1) {
                    try t.expect(!std.mem.eql(u8, " ", w.readCell(desc_x, y).?.char.grapheme));
                }
                rows += 1;
            }
        }
        try t.expectEqual(17, rows);
        // The warning in its colour, after the glyph.
        const warn = for (2..59) |y| {
            if (std.mem.startsWith(u8, try screenRow(a, w, @intCast(y)), "  " ++ kit.glyph.warn ++ " ")) break @as(u16, @intCast(y));
        } else return error.TestUnexpectedResult;
        try t.expectEqual(pal.warning, w.readCell(kit.margin + 2, warn).?.style.fg);
        // The intro's slash is the only bold cell on its row.
        try t.expect(w.readCell(kit.margin + theme.width(words.help.intro[0]), 3).?.style.bold);
        try t.expect(!w.readCell(kit.margin, 3).?.style.bold);
    };
    // At 60 columns a long English description wraps under its own column.
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = O.help(a, &ui);
    const w = try testScreen(a, 60, 60);
    try o.render(a, w, ui.palette());
    const text = try screenText(a, w);
    try t.expect(std.mem.find(u8, text, "  Esc / Ctrl+C             cancel when busy, pausing\n" ++ @as([27]u8, @splat(' ')) ++ "unsent inputs\n") != null);
    // Too narrow for the column: each description goes under its key.
    const thin = try testScreen(a, 36, 80);
    try o.render(a, thin, ui.palette());
    try t.expect(std.mem.find(u8, try screenText(a, thin), "  Alt+Enter / Shift+Enter\n    new line\n") != null);
}

test "full-window panels start their text at column 2 and keep the scrollbar in the right margin" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: O = .{ .a = a, .kind = .pager, .view = &ui };
    var text: std.ArrayList(u8) = .empty;
    for (0..30) |i| try text.print(a, "line {d} " ++ @as([40]u8, @splat('x')) ++ "\n", .{i});
    try o.body.replace(a, text.items);
    const w = try testScreen(a, 40, 10);
    try o.render(a, w, ui.palette());
    // Wrapped at 36 columns, two blank columns on the left.
    try t.expectEqualStrings("  line 0 " ++ @as([29]u8, @splat('x')) ++ " " ++ kit.glyph.scrollbar, try screenRow(a, w, 2));
    try t.expectEqualStrings("  " ++ @as([11]u8, @splat('x')), try screenRow(a, w, 3));
    try t.expectEqual(36, o.body.width);
    try t.expectEqual(38, o.selection.port.cols());
    try t.expectEqualStrings(kit.glyph.scrollbar, w.readCell(39, 2).?.char.grapheme);
    try t.expectEqualStrings(" ", w.readCell(38, 2).?.char.grapheme);
    // The footer starts in the same column.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 9), "  c command · y copy"));
}

test "a drag, a double click and a triple click select the text right of the margin" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o: O = .{ .a = a, .kind = .pager, .view = &ui };
    try o.body.replace(a, "alpha beta gamma\nsecond line\n");
    const w = try testScreen(a, 40, 10);
    try o.render(a, w, ui.palette());
    const Mouse = @import("input.zig").Mouse;
    const at = struct {
        fn press(col: u16, row: u16, kind: @FieldType(Mouse, "kind")) Mouse {
            return .{ .col = col, .row = row, .kind = kind, .button = .left };
        }
    };
    // From the margin's first column to "beta": the copy starts at "alpha".
    _ = try o.mouse(at.press(0, 2, .press));
    _ = try o.mouse(at.press(11, 2, .drag));
    _ = try o.mouse(at.press(11, 2, .release));
    const span = o.selection.range.?.ordered();
    try t.expectEqual(0, span.anchor.col);
    try t.expectEqual(9, span.focus.col);
    var got = try span.extract(a, &o);
    try t.expectEqualStrings("alpha beta", got.items);
    // The highlight sits on the text, not on the margin.
    try o.render(a, w, ui.palette());
    try t.expect(!std.meta.eql(ui.palette().selection_bg, w.readCell(1, 2).?.style.bg));
    try t.expectEqual(ui.palette().selection_bg, w.readCell(2, 2).?.style.bg);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(11, 2).?.style.bg);
    try t.expect(!std.meta.eql(ui.palette().selection_bg, w.readCell(12, 2).?.style.bg));
    // A double click on "gamma" takes the word under the pointer.
    _ = try o.mouse(at.press(14, 2, .press));
    _ = try o.mouse(at.press(14, 2, .release));
    _ = try o.mouse(at.press(14, 2, .press));
    got = try o.selection.range.?.ordered().extract(a, &o);
    try t.expectEqualStrings("gamma", got.items);
    // A triple click takes the line.
    _ = try o.mouse(at.press(14, 2, .press));
    got = try o.selection.range.?.ordered().extract(a, &o);
    try t.expectEqualStrings("alpha beta gamma", got.items);
}

test "/help keeps a find hit on its match when a resize wraps the rows anew" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const pal = ui.palette();
    var o = O.help(a, &ui);
    try o.render(a, try testScreen(a, 120, 12), pal);
    // The second "word": the description of the erase-word keys.
    try lookup(&o, "word");
    _ = try o.key(.{ .codepoint = 'n' }, false);
    try t.expectEqual(.found, o.find.status);
    const words = "erase word";
    try t.expect(std.mem.startsWith(u8, o.body.text.items[o.find.hit.? - 6 ..], words));
    // Narrow: each description goes under its key, at other byte offsets.
    for ([_]u16{ 40, 70, 120 }) |cols| {
        const w = try testScreen(a, cols, 12);
        try o.render(a, w, pal);
        try t.expect(std.mem.startsWith(u8, o.body.text.items[o.find.hit.? - 6 ..], words));
        var shown = false;
        for (2..11) |y| shown = shown or std.mem.find(u8, try screenRow(a, w, @intCast(y)), words) != null;
        try t.expect(shown);
    }
}

test "/help keeps the PgUp hit when widening reveals an earlier empty draft" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    var o = O.help(a, &ui);
    const needle = "empty draft";
    for ([_]u16{ 47, 120 }) |cols| {
        try o.render(a, try testScreen(a, cols, 12), ui.palette());
        if (cols == 47) try lookup(&o, needle);
        const text = o.body.text.items;
        const pgup = std.mem.find(u8, text, "PgUp / Home").?;
        try t.expectEqual(std.mem.findPos(u8, text, pgup, needle).?, o.find.hit.?);
    }
    // When the Alt+↑ hit splits, fall forward to PgUp.
    _ = try o.key(.{ .codepoint = 'N' }, false);
    try t.expectEqual(.found, o.find.status);
    try o.render(a, try testScreen(a, 47, 12), ui.palette());
    try t.expectEqual(std.mem.find(u8, o.body.text.items, needle).?, o.find.hit.?);
    // Only Alt+↑ fits now. Don't jump backward when PgUp splits.
    try o.render(a, try testScreen(a, 55, 12), ui.palette());
    try t.expect(std.mem.find(u8, o.body.text.items, needle) != null);
    try t.expect(o.find.hit == null and o.find.status == .idle);
}

test "/help shows its footer and find line in its language; the pager keeps English" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const english = [_][]const u8{ "copy", "find", "next/prev", "wheel", "close", "cancel", "not found" };
    inline for (comptime std.enums.values(i18n.Language)) |lang| for ([_]Kind{ .help, .pager }) |kind| {
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .lang = lang };
        var o: O = .{ .a = a, .kind = kind, .view = &ui };
        if (kind == .pager) try o.body.replace(a, "pager text");
        const w = try testScreen(a, 160, 12);
        var rows: [3][]const u8 = undefined;
        try o.render(a, w, ui.palette());
        rows[0] = try screenRow(a, w, 11);
        try lookup(&o, "absent-word");
        try o.render(a, w, ui.palette());
        rows[1] = try screenRow(a, w, 11);
        _ = try o.key(.{ .codepoint = '/' }, false);
        try o.render(a, w, ui.palette());
        rows[2] = try screenRow(a, w, 11);
        const localized = kind == .help and lang != .en;
        for (rows, 0..) |row, i| {
            const found = for (english) |word| {
                if (std.mem.find(u8, row, word) != null) break true;
            } else false;
            t.expect(found != localized) catch |e| {
                std.debug.print("{t} {t} row {d}: {s}\n", .{ lang, kind, i, row });
                return e;
            };
        }
    };
}

test "Ctrl+O viewer opens at the end with every cell expanded; Home shows the rows below; Ctrl+T hides thinking" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\nTWELVE\n";
    try ui.update(.{ .user = "run it" });
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "seq 12" } } });
    try ui.update(.{ .tool_summary = .{ .id = "x", .output = output, .code = 0, .failed = false, .bytes = output.len, .ms = 3 } });
    try ui.update(.{ .reasoning_done = "why" });
    try ui.update(.{ .answer = "LAST-LINE" });
    const pal = ui.palette();
    var o = transcript(&ui);
    const win = try testScreen(a, 40, 12);
    try o.render(a, win, pal);
    try t.expectEqualStrings(" Transcript", try screenRow(a, win, 0));
    try t.expectEqual(pal.overlay_bg, win.readCell(39, 0).?.style.bg);
    try t.expectEqualStrings(" ctrl+t thinking · y copy · Esc/q close", try screenRow(a, win, 11));
    // At the end: the answer is the last body row, nothing below it.
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 10), "◆ LAST-LINE"));
    try t.expect(std.mem.find(u8, try screenRow(a, win, 11), "End ↓") == null);
    _ = try o.key(.{ .codepoint = v.Key.home }, false);
    try o.render(a, win, pal);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, win, 2), "❯ run it"));
    const bottom = try screenRow(a, win, 11);
    try t.expect(std.mem.endsWith(u8, bottom, "L · End ↓"));
    // Every line of the call shows; nothing folds.
    const tall = try testScreen(a, 40, 30);
    try o.render(a, tall, pal);
    const all = try screenText(a, tall);
    for ([_][]const u8{ "● Bash(seq 12)", "TWELVE", "◇ Thought", "│ why" }) |part| try t.expect(std.mem.find(u8, all, part) != null);
    try t.expect(std.mem.find(u8, all, "ctrl+o to expand") == null);
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 't', .mods = .{ .ctrl = true } }, false));
    try o.render(a, tall, pal);
    const hidden = try screenText(a, tall);
    try t.expect(std.mem.find(u8, hidden, "◇ Thought · 3 B (ctrl+t)") != null and std.mem.find(u8, hidden, "│ why") == null);
    for ([_]v.Key{ .{ .codepoint = 'q' }, .{ .codepoint = v.Key.escape }, .{ .codepoint = 'o', .mods = .{ .ctrl = true } } }) |k| {
        try t.expectEqual(Action.close, try o.key(k, false));
    }
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'x' }, false));
    // Ctrl+P opens /logs; its hint comes last, after the keys a narrow footer keeps.
    try t.expectEqual(Action.logs, try o.key(.{ .codepoint = 'p', .mods = .{ .ctrl = true } }, false));
    _ = try o.key(.{ .codepoint = v.Key.end }, false);
    const wide = try testScreen(a, 60, 12);
    try o.render(a, wide, pal);
    try t.expectEqualStrings(" ctrl+t thinking · y copy · Esc/q close · ctrl+p logs", try screenRow(a, wide, 11));
}

test "viewer drag copies the rendered graphemes and y copies the selection again" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const proto = @import("term_proto");
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .answer = "alpha 界 beta\nsecond" });
    var o = transcript(&ui);
    const win = try testScreen(a, 30, 8);
    try o.render(a, win, ui.palette());
    try t.expectEqualStrings("◆ alpha 界 beta", try screenRow(a, win, 2));
    _ = try o.mouse(.{ .col = 2, .row = 2, .kind = .press, .button = .left });
    _ = try o.mouse(.{ .col = 9, .row = 2, .kind = .drag, .button = .left });
    _ = try o.mouse(.{ .col = 9, .row = 2, .kind = .release, .button = .left });
    const want = try proto.clipboard(a, "alpha 界");
    try t.expectEqualStrings(want, ui.pending.items);
    ui.pending.clearRetainingCapacity();
    try o.render(a, win, ui.palette());
    try t.expectEqual(ui.palette().selection_bg, win.readCell(4, 2).?.style.bg);
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'y' }, false));
    try t.expectEqualStrings(want, ui.pending.items);
}

/// A realistic committed file: an edited note on top, two turns, one long
/// Bash output with an escape sequence and tabs, and a second note of the
/// first one's size.
fn contextFixture(a: A) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"kind\":\"note\",\"text\":\"Tax rules live in tax.zig\"}\n");
    try out.appendSlice(a, "{\"kind\":\"user\",\"text\":\"survey the billing module\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"c1\",\"name\":\"bash\",\"args\":{\"command\":\"ls src/billing\",\"timeout_s\":120}}]}\n");
    try out.appendSlice(a, "{\"kind\":\"tool_output\",\"call_id\":\"c1\",\"output\":\"\\u001b[31msrc/billing/invoice_1.zig\\tok\\u0007");
    for (2..200) |i| try out.print(a, "\\nsrc/billing/invoice_{d}.zig\\tok", .{i});
    try out.appendSlice(a, "\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"text\":\"The module has 199 invoice files.\"}\n");
    try out.appendSlice(a, "{\"kind\":\"user\",\"text\":\"run the tests\\n\\n   please\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"c2\",\"name\":\"bash\",\"args\":{\"command\":\"zig build test\",\"timeout_s\":120}}]}\n");
    try out.appendSlice(a, "{\"kind\":\"tool_output\",\"call_id\":\"c2\",\"output\":\"All 5 passed\"}\n");
    try out.appendSlice(a, "{\"kind\":\"assistant\",\"text\":\"All pass.\"}\n");
    try out.appendSlice(a, "{\"kind\":\"note\",\"text\":\"Pay rules live in pay.zig\"}\n");
    return out.items;
}

fn contextFacts(bytes: []const u8) Ledger.Facts {
    return .{
        .budget = .{
            .usage = .{ .input = 300_000, .cached = 150_000, .output = 9_000, .turn = 2, .cost_microusd = 1_420_000 },
            .last_in = 150_000,
            .last_cached = 70_000,
            .last_out = 4_000,
            .capacity = 922_000,
            .soft_budget = 100_000,
            .file = .{ .bytes = bytes.len, .users = 2, .rows = 10, .notes = 2 },
            .lineage_users = 2,
            .context_edits = 1,
        },
        .head = @fromBackingInt(8),
        .shell = .{ .cwd = "/repo", .env_delta = &.{.{ .key = "A", .value = "B" }} },
        .wire = "ws#3",
    };
}

/// The file order of the fixture's rows, largest first, ties in file order.
fn contextRanking(a: A, bytes: []const u8) ![]const usize {
    var sizes: std.ArrayList(usize) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (it.next()) |line| try sizes.append(a, line.len + 1);
    const order = try a.alloc(usize, sizes.items.len);
    for (order, 0..) |*o, i| o.* = i;
    std.sort.insertion(usize, order, sizes.items, struct {
        fn f(s: []const usize, l: usize, r: usize) bool {
            return s[l] > s[r];
        }
    }.f);
    return order;
}

test "context ranks rows largest first: rank, kind, turn, preview, bar, size and share in aligned columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit();
    o.view = &ui;
    const w = try testScreen(a, 100, 16);
    const pal = ui.palette();
    try o.render(a, w, pal);
    const rows: [16][]const u8 = blk: {
        var r: [16][]const u8 = undefined;
        for (&r, 0..) |*row, y| row.* = try screenRow(a, w, @intCast(y));
        break :blk r;
    };
    // Header: the title, and the facts flush right.
    try t.expect(std.mem.startsWith(u8, rows[0], "  Context "));
    try t.expect(std.mem.find(u8, rows[0], "ctx ~16% · 150k/922k · file ") != null);
    try t.expect(std.mem.endsWith(u8, rows[0], " · soft 150%"));
    try t.expectEqual(100 - kit.margin, theme.width(rows[0]));
    try t.expectEqualStrings(kit.glyph.rule, w.readCell(0, 1).?.char.grapheme);
    // The rows by size, the largest first and selected; the equal notes keep file order.
    const order = try contextRanking(a, bytes);
    try t.expectEqual(3, order[0]);
    const kinds = [_][]const u8{ "note", "user", "call", "bash", "answer", "user", "call", "bash", "answer", "note" };
    for (order, 0..) |index, rank| {
        const row = rows[2 + rank];
        const want = try a.print("{d:>2}  {s}", .{ rank + 1, kinds[index] });
        try t.expect(std.mem.startsWith(u8, row[if (rank == 0) kit.glyph.select.len + 1 else 2..], want));
    }
    // Ties keep file order: the two calls of 119 bytes, the note, user and note of 51.
    try t.expectEqualSlices(usize, &.{ 3, 2, 6, 4, 7, 5, 0, 1, 9, 8 }, order);
    try t.expect(std.mem.find(u8, rows[2], "t1  src/billing/invoice_1.zig ok src/billing/invoice_2.zig") != null);
    try t.expect(std.mem.endsWith(u8, rows[2], "%"));
    // Columns: kind, turn and preview start, sizes end and shares end in the same columns.
    const kind = column(rows[3], kinds[order[1]]);
    for (3..12) |y| try t.expectEqual(kind, column(rows[y], kinds[order[y - 2]]));
    try t.expectEqual(column(rows[2], "t1"), column(rows[4], "t2"));
    try t.expectEqual(column(rows[2], "src/"), column(rows[4], "$ zig build test"));
    // Shares end at the right margin, two columns before the window edge.
    for (2..12) |y| try t.expectEqual(98, theme.width(rows[y]));
    try t.expectEqualStrings(kit.glyph.bar, w.readCell(76, 2).?.char.grapheme);
    try t.expectEqual(pal.focus, w.readCell(76, 2).?.style.fg);
    try t.expectEqual(pal.selection_bg, w.readCell(97, 2).?.style.bg);
    // The long output stands out; a small row does not.
    try t.expectEqual(pal.warning, w.readCell(@intCast(kind), 2).?.style.fg);
    try t.expectEqual(pal.text, w.readCell(@intCast(kind), 3).?.style.fg);
    // Every other number on one dim line; key hints below, esc flush right.
    try t.expect(std.mem.startsWith(u8, rows[14], "  turn 2 · $1.42 · Σ in 300k cached 150k out 9k · last cached 70k out 4k · edited 1x · 0 blobs"));
    try t.expectEqual(pal.muted, w.readCell(2, 14).?.style.fg);
    try t.expect(std.mem.startsWith(u8, rows[15], "  enter open · r file order · i raw · y copy") and std.mem.endsWith(u8, rows[15], " esc"));
    try t.expectEqualStrings("c", w.readCell(97, 15).?.char.grapheme);
    // Wider, the line ends with the cwd and the environment delta; the rest is behind `i`.
    const wide = try testScreen(a, 140, 16);
    try o.render(a, wide, pal);
    try t.expect(std.mem.endsWith(u8, try screenRow(a, wide, 14), " · cwd /repo · env 1"));
}

fn column(row: []const u8, needle: []const u8) usize {
    return theme.width(row[0..std.mem.find(u8, row, needle).?]);
}

test "context previews drop control bytes and fold blank runs, cut to the width with an ellipsis" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit();
    o.view = &ui;
    const w = try testScreen(a, 72, 14);
    try o.render(a, w, ui.palette());
    var saw_user = false;
    for (0..14) |y| {
        const row = try screenRow(a, w, @intCast(y));
        try t.expect(std.mem.findAny(u8, row, "\x1b\x07\t\r") == null);
        try t.expect(theme.width(row) <= 72);
        if (std.mem.find(u8, row, "run the tests please") != null) saw_user = true;
    }
    try t.expect(saw_user);
    const top = try screenRow(a, w, 2);
    try t.expect(std.mem.find(u8, top, "src/billing/invoice_1.zig ok src/" ++ kit.glyph.ellipsis) != null or
        std.mem.find(u8, top, kit.glyph.ellipsis) != null);
}

test "context keys: arrows select, r keeps the row in file order, enter opens it in full, esc goes back then closes, y and i" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit();
    o.view = &ui;
    const w = try testScreen(a, 100, 16);
    const pal = ui.palette();
    const order = try contextRanking(a, bytes);
    try o.render(a, w, pal);
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.down }, false));
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.down }, false));
    try o.render(a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 4).?.char.grapheme);
    // `r`: file order, the same row still selected, now at its file position.
    const index = order[2];
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'r' }, false));
    try o.render(a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, @intCast(2 + index)).?.char.grapheme);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 2), "note") != null);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 5), "bash") != null);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 15), "r by size") != null);
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'r' }, false));
    // Enter: the largest row in full, through the text view.
    _ = try o.key(.{ .codepoint = v.Key.home }, false);
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.enter }, false));
    try o.render(a, w, pal);
    const head = try screenRow(a, w, 0);
    try t.expect(std.mem.startsWith(u8, head, "  Context"));
    try t.expect(std.mem.find(u8, head, "bash · t1 · #4 · ") != null);
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 2), "  src/billing/invoice_1.zig    ok"));
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 3), "  src/billing/invoice_2.zig    ok"));
    try t.expect(std.mem.find(u8, try screenRow(a, w, 15), "Esc back") != null);
    // Esc goes back to the list, the selection kept; Esc again closes.
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.escape }, false));
    try o.render(a, w, pal);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 2).?.char.grapheme);
    try t.expect(std.mem.find(u8, try screenRow(a, w, 2), "bash") != null);
    // `y` copies the whole committed file, as before.
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'y' }, false));
    try t.expect(ui.pending.items.len != 0);
    try t.expect(std.mem.find(u8, ui.feedback.items, "copied") != null);
    ui.clearFeedback();
    // `i`: the view /context opened before the list, the full ledger over
    // the raw file, with find, scroll and copy; Esc back.
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = 'i' }, false));
    try o.render(a, w, pal);
    const raw = try screenText(a, w);
    try t.expect(std.mem.startsWith(u8, raw, "  Context · working/context.jsonl (read only)"));
    try t.expect(std.mem.find(u8, raw, " snapshot\n") != null);
    try t.expect(std.mem.find(u8, raw, "head #8 · 10 rows · 2 notes · 0 opaque blobs · 1 context edits") != null);
    try t.expect(std.mem.find(u8, raw, "{\"kind\":\"note\",\"text\":\"Tax rules live in tax.zig\"}") != null);
    try t.expectEqualStrings(bytes, o.body.text.items);
    _ = try o.key(.{ .codepoint = '/' }, false);
    _ = try o.key(.{ .codepoint = 'x', .text = "invoice_150.zig" }, true);
    _ = try o.key(.{ .codepoint = v.Key.enter }, false);
    try o.render(a, w, pal);
    try t.expectEqual(std.mem.find(u8, bytes, "invoice_150.zig").?, o.find.hit.?);
    try t.expect(std.mem.find(u8, try screenText(a, w), "invoice_150.zig") != null);
    try t.expect(o.top > 0);
    _ = try o.key(.{ .codepoint = 'y' }, false);
    try t.expect(std.mem.endsWith(u8, ui.pending.items, try @import("term_proto").clipboard(a, bytes)));
    ui.clearFeedback();
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.escape }, false));
    try t.expect(o.contextList());
    try t.expectEqual(Action.close, try o.key(.{ .codepoint = v.Key.escape }, false));
}

test "context header and ledger read the file fill alike, an empty file included; blobs counted once" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blob = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const small = "{\"kind\":\"user\",\"text\":\"hi\"}\n{\"kind\":\"assistant\",\"opaque_refs\":[\"" ++ blob ++ "\",\"" ++ blob ++ "\"]}\n";
    for ([_]struct { []const u8, []const u8 }{ .{ "", "0%" }, .{ small, "<1%" } }) |case| {
        const bytes, const fill = case;
        var facts = contextFacts(bytes);
        facts.budget.file.rows = 0;
        var o = try contextView(a, bytes, facts);
        defer o.deinit();
        const c = &o.ledger.?;
        try t.expectEqualStrings(try a.print("file {s} ({s})", .{ try cells.bytes(a, bytes.len), fill }), c.facts[1]);
        try t.expect(std.mem.find(u8, c.ledger, try a.print("file {d} bytes / 8 MiB ({s})", .{ bytes.len, fill })) != null);
        const blobs = try a.print("{d} opaque blobs", .{@intFromBool(bytes.len != 0)});
        try t.expect(std.mem.find(u8, c.ledger, blobs) != null);
    }
}

test "context fits tiny terminals: 1-6 rows, 1-40 columns, the selected row in view" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "h", .model = "m", .effort = "low" };
    const bytes = try contextFixture(a);
    var o = try contextView(a, bytes, contextFacts(bytes));
    defer o.deinit();
    o.view = &ui;
    for ([_]u16{ 1, 2, 3, 4, 5, 6 }) |rows| for ([_]u16{ 1, 8, 20, 24, 30, 36, 40 }) |cols| {
        const w = try testScreen(a, cols, rows);
        for ([_]u21{ v.Key.end, v.Key.up, v.Key.home }) |k| {
            _ = try o.key(.{ .codepoint = k }, false);
            try o.render(a, w, ui.palette());
            if (rows < 3 or cols < 20) continue;
            // The header on top, the footer at the bottom, the selection between.
            try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 0), "  Context"));
            const marked = for (0..rows) |y| {
                if (std.mem.eql(u8, w.readCell(0, @intCast(y)).?.char.grapheme, kit.glyph.select)) break y;
            } else return error.TestUnexpectedResult;
            try t.expect(marked >= 1 and marked < rows - 1);
            const row = try screenRow(a, w, @intCast(marked));
            try t.expect(std.mem.find(u8, row, " B") != null or std.mem.find(u8, row, "KiB") != null);
        }
    };
    // Columns never overlap: every word on a row is a whole column of that
    // row, in column order, and the size outlasts the kind.
    _ = try o.key(.{ .codepoint = v.Key.home }, false);
    for (8..21) |cols| {
        const w = try testScreen(a, @intCast(cols), 16);
        try o.render(a, w, ui.palette());
        const c = &o.ledger.?;
        for (2..14) |y| {
            const pos = c.top + y - 2;
            if (pos >= c.rows.len) break;
            const r = c.rows[c.ranked_order[pos]];
            var want: std.ArrayList([]const u8) = .empty;
            try want.append(a, try a.print("{d}", .{pos + 1}));
            try want.append(a, @tagName(r.kind));
            if (r.turn != 0) try want.append(a, try a.print("t{d}", .{r.turn}));
            var size = std.mem.splitScalar(u8, try cells.bytes(a, r.bytes), ' ');
            while (size.next()) |part| try want.append(a, part);
            const size_at = want.items.len - 2;
            try want.append(a, try a.print("{d}%", .{r.bytes * 100 / c.file.len}));
            var next: usize = 0;
            var kind = false;
            var sized = false;
            var words = std.mem.tokenizeScalar(u8, try screenRow(a, w, @intCast(y)), ' ');
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, kit.glyph.select)) continue;
                if (std.mem.count(u8, word, kit.glyph.bar) * kit.glyph.bar.len == word.len) continue;
                const at = for (want.items[next..], next..) |item, i| {
                    if (std.mem.eql(u8, item, word) or (std.mem.eql(u8, word, "<1%") and i == want.items.len - 1)) break i;
                } else {
                    std.debug.print("{d} columns, row {d}: {s} out of place in \"{s}\"\n", .{ cols, y, word, try screenRow(a, w, @intCast(y)) });
                    return error.TestUnexpectedResult;
                };
                if (at == 1) kind = true;
                if (at == size_at) sized = true;
                next = at + 1;
            }
            try t.expect(sized or !kind);
        }
    }
    // Enter and Esc in a 3-row window.
    const w = try testScreen(a, 24, 3);
    _ = try o.key(.{ .codepoint = v.Key.enter }, false);
    try o.render(a, w, ui.palette());
    try t.expectEqual(Action.none, try o.key(.{ .codepoint = v.Key.escape }, false));
    try o.render(a, w, ui.palette());
    try t.expect(std.mem.startsWith(u8, try screenRow(a, w, 0), "  Context"));
}

fn testEngine(tmp: *std.testing.TmpDir, env: *std.process.Environ.Map) !rt {
    return rt.init(std.testing.allocator, std.testing.io, tmp.dir, env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
}

test "a background pager reads a sparse archive past 4 GiB by positional windows, never past the saved prefix" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-1");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    const wrap: u64 = 1 << 32;
    const saved = wrap + 3 * Archive.limit;
    {
        const f = try tmp.dir.createFile(t.io, path, .{});
        defer f.close(t.io);
        try f.writePositionalAll(t.io, "HEAD\n", 0);
        // 界 straddles byte 2^32.
        try f.writePositionalAll(t.io, "\nAB界CD\n", wrap - 4);
        try f.writePositionalAll(t.io, "\nTAIL\n", saved - 6);
        // Bytes past the saved prefix: a replaced file, never shown.
        try f.writePositionalAll(t.io, "SECRET\n", saved);
    }
    const facts: m.task.Progress = .{ .observed_bytes = saved + 4096, .saved_bytes = saved, .cut = .archive_max, .cut_offset = saved, .log_incomplete = true };
    var o = try backgroundPager(a, &engine, path, facts, null);
    defer o.deinit();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    o.view = &ui;
    const arc = &o.archive.?;
    try t.expectEqual(saved, arc.size);
    const status = try std.fmt.allocPrint(a, "\nsaved {d}/{d} B · cut archive_max at byte {d} (incomplete)", .{ saved, saved + 4096, saved });
    defer a.free(status);
    try t.expect(std.mem.endsWith(u8, o.info.text.items, status));
    try t.expect(std.mem.startsWith(u8, o.body.text.items, "HEAD\n"));
    o.height = 12;
    try o.layout(80);
    // The last window ends at the saved prefix, never in the discarded bytes.
    _ = try o.key(.{ .codepoint = v.Key.end }, false);
    try t.expect(arc.offset > wrap and arc.end == saved);
    try t.expect(std.mem.endsWith(u8, o.body.text.items, "TAIL\n"));
    try t.expect(std.mem.find(u8, o.body.text.items, "SECRET") == null);
    // A window across 2^32 decodes the split character whole; scrolling back
    // from its top loads the window before it.
    _ = try arc.window(a, &o.body, &o.info, .{ .raw = wrap });
    try t.expect(arc.offset < wrap and wrap < arc.end);
    try t.expect(std.mem.find(u8, o.body.text.items, "AB界CD") != null);
    try o.layout(80);
    o.top = 0;
    const before = arc.offset;
    try o.scroll(-1);
    try t.expect(arc.offset < before and std.unicode.utf8ValidateSlice(o.body.text.items));
    try t.expect(o.body.text.capacity <= Archive.limit);
    // A saved prefix is never copied as the whole log; a selection still copies.
    _ = try o.key(.{ .codepoint = 'y' }, false);
    try t.expect(std.mem.startsWith(u8, ui.feedback.items, "Cannot copy an incomplete background log"));
    // The file shrinks under the window: a short read, not bytes from elsewhere.
    const f = try tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
    defer f.close(t.io);
    try f.setLength(t.io, wrap);
    try t.expectError(error.EndOfStream, o.key(.{ .codepoint = v.Key.end }, false));
}

test "a background pager without a readable file keeps the task's archive facts" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-2");
    const open_failed: m.task.Progress = .{ .observed_bytes = 4, .archive_error = .open, .log_incomplete = true };
    for ([_]?[]const u8{ path, null }, [_][]const u8{ "FileNotFound", "no verified archive" }) |file, why| {
        var o = try backgroundPager(a, &engine, file, open_failed, null);
        defer o.deinit();
        try t.expect(o.archive == null and o.background);
        const want = try std.fmt.allocPrint(a, "{s}\nsaved 0/4 B · archive I/O failure: open (incomplete)", .{why});
        defer a.free(want);
        try t.expectEqualStrings(want, o.info.text.items);
    }
    // A live task's file appears later: its facts still change, never into another task's file.
    var o = try backgroundPager(a, &engine, path, .{ .observed_bytes = 0 }, m.task.Id.parse("bg-7-1-2") catch unreachable);
    defer o.deinit();
    try o.backgroundFacts(&engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, true);
    try t.expectEqualStrings("FileNotFound\nsaved 9/9 B", o.info.text.items);
    try o.backgroundFacts(&engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expectEqual(null, o.task);
}

test "a live background pager grows with the saved prefix, follows its end and keeps a scrolled place" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-3");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    const f = try tmp.dir.createFile(t.io, path, .{});
    defer f.close(t.io);
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(a);
    for (0..40) |i| try log.print(a, "line {d}\n", .{i});
    try f.writePositionalAll(t.io, log.items, 0);
    const id = try m.task.Id.parse("bg-7-1-3");
    var o = try backgroundPager(a, &engine, path, .{ .observed_bytes = log.items.len, .saved_bytes = log.items.len }, id);
    defer o.deinit();
    o.height = 10;
    try o.layout(60);
    o.top = o.last();
    // New bytes inside the saved prefix: the reader at the end stays there.
    try f.writePositionalAll(t.io, "line 40\nline 41\n", log.items.len);
    const grown = log.items.len + 16;
    try o.backgroundFacts(&engine, path, .{ .observed_bytes = grown, .saved_bytes = grown }, true);
    try t.expectEqual(grown, o.archive.?.size);
    try t.expect(std.mem.endsWith(u8, o.body.text.items, "line 41\n") and o.top == o.last());
    // Cut: the saved prefix stops, the observed count goes on; bytes the
    // file may hold past the prefix stay unread.
    try f.writePositionalAll(t.io, "DISCARDED\n", grown);
    const cut: m.task.Progress = .{ .observed_bytes = grown + 4000, .saved_bytes = grown, .cut = .archive_total, .cut_offset = grown, .log_incomplete = true };
    o.top = 0;
    try o.backgroundFacts(&engine, path, cut, true);
    try t.expectEqual(0, o.top);
    try t.expectEqual(grown, o.archive.?.size);
    try t.expect(std.mem.find(u8, o.body.text.items, "DISCARDED") == null);
    const want = try std.fmt.allocPrint(a, "saved {d}/{d} B · cut archive_total at byte {d} (incomplete)", .{ grown, grown + 4000, grown });
    defer a.free(want);
    try t.expect(std.mem.endsWith(u8, o.info.text.items, want));
}

test "settlement reconciles a background pager with the verified file: one that appeared opens, one refused closes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-4");
    const id = try m.task.Id.parse("bg-7-1-4");
    // Opened before the file existed, the pager shows the file it settles with.
    var o = try backgroundPager(a, &engine, path, .{ .observed_bytes = 0 }, id);
    defer o.deinit();
    o.height = 10;
    try o.layout(60);
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "verified\n" });
    try o.backgroundFacts(&engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expect(o.archive != null and o.task == null);
    try t.expect(std.mem.find(u8, o.body.text.items, "verified") != null);
    // Open while the task ran, the file then fails its identity check: the
    // body goes, nothing is left to select, the facts stay.
    var p = try backgroundPager(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, id);
    defer p.deinit();
    p.height = 10;
    try p.layout(60);
    try t.expect(std.mem.find(u8, p.body.text.items, "verified") != null);
    try p.backgroundFacts(&engine, null, .{ .observed_bytes = 9, .saved_bytes = 9, .archive_error = .identity, .log_incomplete = true }, false);
    try t.expect(p.archive == null and p.body.text.items.len == 0 and p.top == 0);
    try t.expectEqualStrings("no verified archive\nsaved 9/9 B · archive I/O failure: identity (incomplete)", p.info.text.items);
}

test "settlement drops a descriptor on a file the verified path no longer names and opens the named one" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var engine = try testEngine(&tmp, &env);
    defer engine.deinit();
    var buf: [128]u8 = undefined;
    const path = try m.task.archivePath(&buf, "bg-7-1-5");
    const id = try m.task.Id.parse("bg-7-1-5");
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "replaced\n" });
    var o = try backgroundPager(a, &engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, id);
    defer o.deinit();
    o.height = 10;
    try o.layout(60);
    try t.expect(std.mem.find(u8, o.body.text.items, "replaced") != null);
    // The path settles on another inode of the same length.
    try tmp.dir.deleteFile(t.io, path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "verified\n" });
    try o.backgroundFacts(&engine, path, .{ .observed_bytes = 9, .saved_bytes = 9 }, false);
    try t.expect(o.archive != null and o.task == null);
    try t.expect(std.mem.find(u8, o.body.text.items, "verified") != null);
    try t.expect(std.mem.find(u8, o.body.text.items, "replaced") == null);
}

test "Progress pages forward once until the window it asked for arrives" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var ui: View = .{ .a = ar.allocator(), .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var rows: [150]rt.TaskView = undefined;
    for (&rows, 0..) |*task, i| task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 1, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 60 };
    try ui.setTasks(.{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    var o = progressView(&ui);
    o.progress.at_end = true;
    for (0..3) |_| _ = try o.key(.{ .codepoint = v.Key.page_down }, false);
    try t.expectEqual(1, o.progress.depth);
    try t.expectEqual(100, ui.task_cursor);
    // The window arrives; PgUp at its top goes back to the first.
    try ui.setTasks(.{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 1 });
    _ = try o.key(.{ .codepoint = v.Key.page_up }, false);
    try t.expectEqual(0, o.progress.depth);
    try t.expectEqual(0, ui.task_cursor);
}
