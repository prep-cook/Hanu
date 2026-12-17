//! Frontend projection only. Runtime events remain authoritative. Rows cache byte offsets;
//! an anchor survives appended blocks and reflow, not just a distance from the live tail.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const media = @import("media.zig");
const Editor = @import("input.zig").Editor;
const cells = @import("cells.zig");
const Popup = @import("slash.zig").Popup;
const Todo = @import("todo.zig");
const UsageRow = @import("usage.zig").Row;
const Block = cells.Block;
/// A held log line, worded as std.log words it.
pub const Notice = struct { level: std.log.Level, text: []const u8 };
const Kind = cells.Kind;
const Issue = cells.Issue;
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const View = @This();

const Bytes = std.ArrayList(u8);

fn put(a: A, b: *Bytes, s: []const u8) !void {
    b.clearRetainingCapacity();
    try b.appendSlice(a, s);
}

const Anchor = struct {
    block: usize,
    file: ?usize = null,
    byte: ?usize = null,
    subrow: usize = 0,
    on_command: bool = false,
    after_text: bool = false,
};

/// The last output line of a running background task, read from its archive
/// at most once a second.
const Tail = struct { id: ?m.task.Id = null, line: [160]u8 = @splat(0), at: i64 = 0 };
/// The end of the archive the Progress follow view shows.
const Followed = struct { id: ?m.task.Id = null, raw: std.ArrayList(u8) = .empty, at: i64 = 0 };

/// A background task's command, kept after its slot settles.
pub const Title = struct { id: m.task.Id, command: [160]u8 };

/// An open group's hint keeps a command on screen at least this long.
pub const hint_ms = 700;

a: A,
io: Io,
host: []const u8,
link_pool: Doc.LinkPool = .{},
/// Another view's pool to intern links in, one that outlives this view's
/// painted cells: the /resume preview's links stay readable after it closes.
borrowed_links: ?*Doc.LinkPool = null,
/// Whether Markdown images are read from disk; the /resume preview only names them.
read_images: bool = true,
feedback: Bytes = .empty,
feedback_id: usize = 0,
active: theme.Active = .{},
home_dir: []const u8 = "",
graphics: ?*media.Graphics = null,
role: m.Role = .agent,
version: []const u8 = "",
model: []const u8,
usage_rows: std.ArrayList(UsageRow) = .empty,
effort: []const u8,
branch: Bytes = .empty,
mutex: Io.Mutex = .init,
blocks: std.ArrayList(Block) = .empty,
// Chronological Bash ordinals stay valid across block reallocations and reflow.
calls: std.ArrayList(usize) = .empty,
serial: usize = 0,
assistant: ?usize = null,
thought: ?usize = null,
// Streamed cells that `published` sealed. The `answer` or `turn_incomplete`
// reported right after it, for the same batch, finishes them in place.
sealed_assistant: ?usize = null,
sealed_thought: ?usize = null,
running: ?usize = null,
last_output_ms: ?i64 = null,
anchor: ?Anchor = null,
hidden_rows: usize = 0,
unread: bool = false,
shift: i64 = 0,
page_size: usize = 1,
selection: Selection = .{},
// The Ctrl+O viewer paints the same cells expanded, with thinking unless Ctrl+T hides it.
fold: cells.Fold = .committed,
thinking: bool = true,
viewer_from: enum { end, page_up, home } = .end,
// Inline output. Blocks before `commit` are in the terminal's scrollback or
// its committed rows; a lineage block commits only once its batch is
// published (`published_upto`), notices when they reach the front.
commit: struct { block: usize = 0, row: usize = 0 } = .{},
published_upto: usize = 0,
head: ?m.NodeId = null,
/// The runtime `restore` read, which delivers each turn's files to this view.
owner: ?*rt = null,
/// The head whose files were appended last, so a turn shows them once.
files_head: ?m.NodeId = null,
/// Files delivered while their turn still works, shown once it has ended.
held: ?struct { head: m.NodeId, files: cells.Files } = null,
/// Log lines held before the TUI started, shown under the header.
notices: []const Notice = &.{},
live_top: u16 = 0, // first row of the last live frame
/// The `/` popup above the composer.
slash: Popup = .{},
/// The interface language: the popup and /help so far.
lang: m.Language = .en,
popup_rows: u16 = 0, // rows of the popup in the last live frame
laid_blocks: usize = 0, // immutable prefix of the published layout
turn_start: usize = 0,
batch_start: usize = 0,
ready: bool = false,
status: std.meta.Tag(m.ProgramStatus) = .idle,
state_record: Bytes = .empty,
cwd: Bytes = .empty,
cwd_dirty: bool = false,
pending: Bytes = .empty,
hint: Bytes = .empty,
problem: Bytes = .empty,
done_msg: Bytes = .empty,
unknown_effects: usize = 0,
unknown_bg: usize = 0,
bg_count: usize = 0,
/// The dock: the first rows of the window from the first slot.
tasks: DockTasks = @splat(null),
/// The rows Progress lists, copied from the runtime's borrowed window that
/// starts at `window_cursor`; `window_next` is where the following one starts.
window: [100]rt.TaskView = undefined,
window_len: usize = 0,
window_cursor: u32 = 0,
window_next: ?u32 = null,
/// The first slot of the window Progress asks for; 0 once it closes.
task_cursor: u32 = 0,
task_version: u64 = 0,
hidden_tasks: usize = 0,
hidden_unknown: usize = 0,
retry_reason: Bytes = .empty,
budget: m.Budget = .{},
queued: usize = 0,
steering: rt.SteeringView = .{},
wire: []const u8 = "offline",
seq: u64 = 0,
began: i64 = 0,
retry_at: i64 = 0,
retry_n: u8 = 0,
retry_max: u8 = 0,
/// The model's plan, `working/todo.md`, read after each Bash call settles.
todo: Todo = .{},
/// The session directory, for background archive tails; null in tests.
session_dir: ?Io.Dir = null,
tails: [4]Tail = @splat(.{}),
followed: Followed = .{},
titles: std.ArrayList(Title) = .empty,
/// The call an open group's hint shows, and since when.
hint_call: struct { serial: usize = 0, at: i64 = 0 } = .{},
/// `/bg` commands the runtime accepted and has not answered, oldest first.
/// It answers them in order.
asked: std.ArrayList(Asked) = .empty,
/// Tasks whose cancellation was accepted, once each, until its result
/// arrives or a restore finds it gone.
stopping: std.AutoHashMapUnmanaged(m.task.Id, void) = .empty,

pub fn links(s: *View) Doc.Links {
    return .{ .a = s.a, .pool = s.borrowed_links orelse &s.link_pool, .host = s.host, .cwd = s.cwd.items };
}

pub fn palette(s: *const View) *const theme.Palette {
    return &s.active.colors;
}

pub fn now(s: *const View) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}

/// Replace the plan with a fresh read of the todo file.
pub fn setTodo(s: *View, raw: []const u8, at: i64) !void {
    try s.todo.update(s.a, raw, at);
}

/// Clear the model's plan after navigation reconciliation.
pub fn clearTodo(s: *View) void {
    s.todo.deinit(s.a);
}

pub const DockTasks = [4]?rt.TaskView;

/// Copy the runtime's borrowed rows: the window Progress asked for, and from
/// the first slot also the dock's first rows and hidden counts.
pub fn setTasks(s: *View, tasks: rt.TaskViews) !void {
    if (tasks.cursor == s.task_cursor) {
        s.window_len = @min(tasks.rows.len, s.window.len);
        @memcpy(s.window[0..s.window_len], tasks.rows[0..s.window_len]);
        s.window_cursor = tasks.cursor;
        s.window_next = tasks.next;
        for (s.window[0..s.window_len]) |task| try s.remember(task);
    }
    if (tasks.cursor != 0) return;
    s.tasks = @splat(null);
    s.task_version = tasks.version;
    const n = @min(tasks.rows.len, s.tasks.len);
    s.hidden_tasks = tasks.total - n;
    s.hidden_unknown = tasks.unknown;
    for (tasks.rows[0..n], 0..) |task, i| {
        s.tasks[i] = task;
        if (task.state == .unknown) s.hidden_unknown -= 1;
        try s.remember(task);
    }
}

/// Keep a task's command for after its slot settles, evicting the oldest.
fn remember(s: *View, task: rt.TaskView) !void {
    if (mem.sliceTo(&task.command, 0).len == 0 or s.taskTitle(task.id) != null) return;
    if (s.titles.items.len == 128) _ = s.titles.orderedRemove(0);
    try s.titles.append(s.a, .{ .id = task.id, .command = task.command });
}

/// A live task's newest row by full ID: the Progress window, then the dock.
pub fn findTask(s: *const View, id: m.task.Id) ?rt.TaskView {
    for (s.window[0..s.window_len]) |task| if (std.meta.eql(task.id, id)) return task;
    for (s.tasks) |entry| if (entry) |task| if (std.meta.eql(task.id, id)) return task;
    return null;
}

/// A task's settled result cell, which replaces its live row for good.
pub fn settled(s: *const View, id: m.task.Id) ?*const Block {
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const b = &s.blocks.items[i];
        if (b.kind != .background or b.bg == null) continue;
        if (std.meta.eql(m.task.Id.parse(b.id) catch continue, id)) return b;
    }
    return null;
}

/// A task's archive facts in the shared words: `saved X/Y B`, the cut and
/// its offset, an I/O failure with its stage, incomplete. `brief`, for a
/// narrow row, keeps only the labels of a cut or failed archive, the cut as
/// `cut CAUSE@OFFSET`: its offset is its saved count, and either one means
/// an incomplete log.
pub fn archiveText(a: A, p: m.task.Progress, brief: bool) ![]const u8 {
    var text: Io.Writer.Allocating = .init(a);
    const w = &text.writer;
    if (!brief or (p.cut == null and p.archive_error == null)) {
        try m.feedback.writeArchiveStatus(w, p);
        return text.written();
    }
    if (p.cut) |cause| try w.print("cut {t}@{d}", .{ cause, p.cut_offset.? });
    if (p.archive_error) |err| try w.print("{s}I/O failure: {t}", .{ if (p.cut != null) kit.glyph.sep else "", err });
    return text.written();
}

/// Archive facts in muted, a cut or incomplete log in warning, an I/O
/// failure in error.
pub fn archiveColor(pal: *const theme.Palette, p: m.task.Progress) v.Color {
    if (p.archive_error != null) return pal.@"error";
    return if (p.cut != null or p.log_incomplete) pal.warning else pal.muted;
}

pub const Asked = @FieldType(rt.Command, "bg");

/// Make room to remember one more `/bg` command before posting it.
pub fn askRoom(s: *View) !void {
    try s.asked.ensureUnusedCapacity(s.a, 1);
}

/// Remember a `/bg` command the runtime accepted. Call `askRoom` first.
pub fn asking(s: *View, op: Asked) void {
    s.asked.appendAssumeCapacity(op);
}

/// The oldest command waiting, when it is of the kind an answer is for.
fn answered(s: *View, list: bool) ?Asked {
    if (s.asked.items.len == 0 or (s.asked.items[0] == .list) != list) return null;
    return s.asked.orderedRemove(0);
}

/// Every command posted has been processed. A cancel still waiting lost its
/// answer to an error, so its tasks still run; nothing waits for a later answer.
pub fn bgSettled(s: *View) !void {
    defer s.asked.clearRetainingCapacity();
    for (s.asked.items) |ask| try s.failAsk(ask);
}

/// The owner's reply names the tasks, even when they are off screen. Only a
/// revoked reservation has stopped for certain. A ready task still has a real
/// result coming, and repeated cancels wait for the same result.
fn bgAnswer(s: *View, answer: rt.BgAnswer) !bool {
    const kind = answer.kind;
    if (kind != .discarded) {
        const ask = s.answered(kind == .list) orelse return false;
        if (kind == .finished or kind == .not_found) {
            if (ask != .cancel) return false;
            try s.stopRow(ask.cancel, if (kind == .finished) .already_finished else .cancel_failed);
            return true;
        }
        for (answer.waiting) |id| try s.stopping.put(s.a, id, {});
    }
    for (answer.revoked) |id| try s.stopRow(id, .stopped);
    return kind == .discarded and answer.revoked.len != 0;
}

/// Restore is owner-synchronous. A missing row on one page does not mean
/// the task is gone, and a new task can occupy the same slot.
fn dropGoneStops(s: *View, r: *const rt) void {
    var ids = s.stopping.keyIterator();
    while (ids.next()) |id| if (!r.hasTask(id.*)) s.stopping.removeByPtr(id);
}

pub fn bgRefused(s: *View) !void {
    if (s.asked.items.len != 0) try s.failAsk(s.asked.orderedRemove(0));
}

/// A refusal is delivered by the owner or after it joins. For `all` look
/// beyond the dock without changing the page Progress asked for.
fn failAsk(s: *View, ask: Asked) !void {
    switch (ask) {
        .list => {},
        .cancel => |id| try s.stopRow(id, .cancel_failed),
        .all => if (s.owner) |r| {
            var tasks = r.taskWindow(0);
            while (true) {
                for (tasks.rows) |task| try s.refusedTask(task);
                tasks = r.taskWindow(tasks.next orelse break);
            }
        } else for (s.tasks) |entry| if (entry) |task| try s.refusedTask(task),
    }
}

fn refusedTask(s: *View, task: rt.TaskView) !void {
    switch (task.state) {
        .staged, .running, .cancel_requested => try s.stopRow(task.id, .cancel_failed),
        .ready, .unknown => {},
    }
}

/// A background task ended: the cell for a cancel that was waiting on it.
fn stopEnded(s: *View, result: m.BackgroundResult) !void {
    const id = m.task.Id.parse(result.id) catch return;
    if (s.stopping.remove(id)) try s.stopRow(id, if (result.status == .cancelled) .stopped else .already_finished);
}

fn stopRow(s: *View, id: m.task.Id, outcome: cells.Stop) !void {
    const what = if (s.taskTitle(id)) |title| try s.a.dupe(u8, title) else try id.text(s.a);
    errdefer s.a.free(what);
    const i = try s.block(.stop, "", false);
    s.blocks.items[i].cmd = what;
    s.blocks.items[i].stop = outcome;
}

/// The remembered command of a background task.
pub fn taskTitle(s: *const View, id: m.task.Id) ?[]const u8 {
    for (s.titles.items) |*t| if (std.meta.eql(t.id, id)) return mem.sliceTo(&t.command, 0);
    return null;
}

/// The last output line of a running task, or "".
pub fn taskTail(s: *const View, id: m.task.Id) []const u8 {
    for (&s.tails) |*t| if (t.id != null and std.meta.eql(t.id.?, id)) return mem.sliceTo(&t.line, 0);
    return "";
}

/// Read the last line of each running task's archive, at most once a second.
pub fn refreshTails(s: *View, a: A, tick: i64) void {
    if (s.session_dir == null) return;
    for (s.tasks, &s.tails) |entry, *t| {
        const task = entry orelse {
            t.* = .{};
            continue;
        };
        if (t.id != null and std.meta.eql(t.id.?, task.id) and tick - t.at < 1000) continue;
        t.* = .{ .id = task.id, .at = tick };
        if (task.state != .running and task.state != .cancel_requested) continue;
        var buf: [4096]u8 = undefined;
        lastLine(a, &t.line, s.readArchive(a, task.id, &buf)) catch continue;
    }
}

/// The end of a task's archive for the Progress follow view, read again at
/// most once a second like the dock's last lines.
pub fn followTask(s: *View, a: A, id: m.task.Id, tick: i64) ![]const u8 {
    const f = &s.followed;
    if (f.id != null and std.meta.eql(f.id.?, id) and tick - f.at < 1000) return f.raw.items;
    f.* = .{ .id = id, .raw = f.raw, .at = tick };
    try f.raw.ensureTotalCapacity(s.a, 16 * 1024);
    f.raw.items.len = s.readArchive(a, id, f.raw.allocatedSlice()[0 .. 16 * 1024]).len;
    return f.raw.items;
}

/// The last `buf.len` bytes of a task's verified saved prefix: a settled
/// result's own file, or a live task's by full ID. Empty while there is none
/// or when the file is missing, a symlink, not a regular file or unreadable.
/// Drawing holds the view's mutex, so a FIFO must never block the open.
fn readArchive(s: *const View, a: A, id: m.task.Id, buf: []u8) []const u8 {
    const dir = s.session_dir orelse return "";
    var path: [128]u8 = undefined;
    const name: []const u8, const saved: u64 = if (s.settled(id)) |b|
        .{ b.archive orelse return "", b.bg.?.saved_bytes }
    else blk: {
        const facts = (s.findTask(id) orelse return "").progress orelse return "";
        if (!facts.hasArchive()) return "";
        break :blk .{ m.task.archivePath(&path, id.text(a) catch return "") catch return "", facts.saved_bytes };
    };
    const file = rt.openArchiveAt(s.io, dir, name) catch return "";
    defer file.close(s.io);
    const extent = @min(file.length(s.io) catch return "", saved);
    const n: usize = @intCast(@min(extent, buf.len));
    return buf[0 .. file.readPositionalAll(s.io, buf[0..n], extent - n) catch return ""];
}

/// The last lines of raw output, oldest first, at most `out.len`, after
/// trailing blank lines. A carriage return redraws its line: each keeps what
/// follows its last one.
pub fn lastRows(out: [][]const u8, raw: []const u8) [][]const u8 {
    var rest = mem.trimEnd(u8, raw, " \t\r\n");
    var n: usize = 0;
    while (n < out.len and rest.len != 0) : (n += 1) {
        const start = if (mem.findScalarLast(u8, rest, '\n')) |i| i + 1 else 0;
        const line = rest[start..];
        out[out.len - 1 - n] = if (mem.findScalarLast(u8, line, '\r')) |i| line[i + 1 ..] else line;
        rest = rest[0..start -| 1];
    }
    return out[out.len - n ..];
}

/// The last non-blank line of raw output, without SGR or controls, cut on a
/// UTF-8 boundary to fit `dest`.
pub fn lastLine(a: A, dest: []u8, raw: []const u8) !void {
    @memset(dest, 0);
    var one: [1][]const u8 = undefined;
    const rows = lastRows(&one, raw);
    if (rows.len == 0) return;
    const piece = rows[0];
    var d: Doc = .{};
    try d.replace(a, piece);
    const text = mem.trim(u8, mem.sliceTo(d.text.items, '\n'), " \t");
    var stop = @min(text.len, dest.len);
    while (stop > 0 and stop < text.len and text[stop] & 0xc0 == 0x80) stop -= 1;
    @memcpy(dest[0..stop], text[0..stop]);
}

pub fn deinit(s: *View) void {
    s.clearHistory();
    if (s.graphics) |g| g.drain(s.a);
    s.link_pool.deinit(s.a);
    s.feedback.deinit(s.a);
    s.blocks.deinit(s.a);
    s.calls.deinit(s.a);
    s.todo.deinit(s.a);
    s.titles.deinit(s.a);
    s.asked.deinit(s.a);
    s.stopping.deinit(s.a);
    s.followed.raw.deinit(s.a);
    s.usage_rows.deinit(s.a);
    inline for (.{ "state_record", "branch", "cwd", "pending", "hint", "problem", "done_msg", "retry_reason" }) |f| @field(s, f).deinit(s.a);
}

pub fn clearHistory(s: *View) void {
    UsageRow.clear(&s.usage_rows, s.a);
    s.selection = .{};
    s.laid_blocks = 0;
    for (s.blocks.items) |*b| b.free(s.a);
    s.blocks.clearRetainingCapacity();
    s.calls.clearRetainingCapacity();
    s.turn_start = 0;
    s.batch_start = 0;
    s.unknown_effects = 0;
    s.unknown_bg = 0;
    s.bg_count = 0;
    s.tasks = @splat(null);
    s.steering = .{};
    s.queued = 0;
    s.done_msg.clearRetainingCapacity();
    s.end();
    s.commit = .{};
    s.published_upto = 0;
    s.assistant = null;
    s.thought = null;
    s.sealed_assistant = null;
    s.sealed_thought = null;
    s.running = null;
    s.last_output_ms = null;
    s.files_head = null;
    s.dropHeld();
    s.clearTodo();
}

pub fn block(s: *View, k: Kind, text: []const u8, staged: bool) !usize {
    var b: Block = .{ .kind = k, .staged = staged };
    errdefer b.free(s.a);
    if (k == .user or k == .thought or k == .divider or k == .effects or k == .interruption or k == .background or k == .summary) b.doc.mode = .prose;
    if (k == .assistant or k == .image) {
        b.doc.mode = .markdown;
        b.doc.preview = k == .image;
        b.doc.media_cache = .{ .io = if (s.read_images) s.io else null, .graphics = s.graphics };
    }
    if (k == .user) {
        var scratch = std.heap.ArenaAllocator.init(s.a);
        defer scratch.deinit();
        if (try command.hc(scratch.allocator(), text)) |label| {
            b.original_user = try s.a.dupe(u8, text);
            try b.doc.append(s.a, label);
        } else try b.doc.append(s.a, text);
    } else try b.doc.append(s.a, text);
    const i = s.blocks.items.len;
    try s.blocks.append(s.a, b);
    return i;
}

pub fn previewImage(s: *View, path: []const u8) !void {
    _ = try s.block(.image, path, false);
    s.end();
}

pub fn callAt(s: *const View, ordinal: usize) *const Block {
    return &s.blocks.items[s.calls.items[ordinal]];
}

fn findCall(s: *const View, id: []const u8) ?usize {
    var i = s.calls.items.len;
    while (i != 0) {
        i -= 1;
        if (mem.eql(u8, id, s.callAt(i).id)) return s.calls.items[i];
    }
    return null;
}

fn card(s: *View, id: []const u8) !*Block {
    if (s.findCall(id)) |i| {
        s.invalidate(i);
        return &s.blocks.items[i];
    }
    return s.newCard(id);
}

fn newCard(s: *View, id: []const u8) !*Block {
    try s.calls.ensureUnusedCapacity(s.a, 1);
    const owned = try s.a.dupe(u8, id);
    errdefer s.a.free(owned);
    const i = try s.block(.bash, "", true);
    s.blocks.items[i].id = owned;
    s.calls.appendAssumeCapacity(i);
    s.blocks.items[i].ordinal = s.calls.items.len;
    s.serial += 1;
    s.blocks.items[i].serial = s.serial;
    s.invalidate(i);
    return &s.blocks.items[i];
}

fn stream(s: *View, k: Kind, delta: []const u8) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    const i = which.* orelse blk: {
        s.sealed_assistant = null;
        s.sealed_thought = null;
        break :blk try s.block(k, "", true);
    };
    which.* = i;
    s.invalidate(i);
    try s.blocks.items[i].doc.append(s.a, delta);
}

fn final(s: *View, k: Kind, text: []const u8, incomplete: ?m.StopReason) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    const sealed = if (k == .thought) &s.sealed_thought else &s.sealed_assistant;
    var i = which.* orelse sealed.* orelse try s.block(k, "", false);
    sealed.* = null;
    // A ready notice can precede either text stream. Seal in replay order
    // (thought, answer, calls), keeping the live documents and their expansion.
    if (incomplete != null) {
        const from = i;
        while (i > 0 and s.blocks.items[i - 1].staged) i -= 1;
        if (i != from) {
            mem.rotate(Block, s.blocks.items[i .. from + 1], from - i);
            if (s.anchor) |*p| {
                if (p.block == from) p.block = i else if (p.block >= i and p.block < from) p.block += 1;
            }
            for ([_]*?usize{ &s.assistant, &s.sealed_assistant }) |ptr| if (ptr.*) |*idx| {
                if (idx.* >= i and idx.* < from) idx.* += 1;
            };
            var it = mem.reverseIterator(s.calls.items);
            while (it.nextPtr()) |idx| {
                if (idx.* < i) break;
                if (idx.* < from) idx.* += 1;
            }
        }
    }
    s.invalidate(i);
    try s.blocks.items[i].doc.replace(s.a, text);
    s.blocks.items[i].staged = false;
    s.blocks.items[i].incomplete = incomplete;
    which.* = null;
}

fn plan(s: *View, c: m.Call) !*Block {
    // Only an outstanding preview belongs to this plan. An incomplete turn
    // does not reserve its call IDs against a later request (or vice versa).
    const b = blk: {
        if (s.findCall(c.call_id)) |i| if (s.blocks.items[i].state == .queued) {
            s.invalidate(i);
            break :blk &s.blocks.items[i];
        };
        break :blk try s.newCard(c.call_id);
    };
    const description = c.args.description orelse "";
    if (!mem.eql(u8, b.description, description)) {
        const text = try s.a.dupe(u8, description);
        b.preview_cols = null;
        s.invalidate(s.calls.items[b.ordinal - 1]);
        s.a.free(b.description);
        b.description = text;
    }
    if (!mem.eql(u8, b.cmd, c.args.command)) {
        const cmd = try s.a.dupe(u8, c.args.command);
        b.preview_cols = null;
        s.invalidate(s.calls.items[b.ordinal - 1]);
        s.a.free(b.cmd);
        b.cmd = cmd;
        b.cmd_doc.reset();
        // An override or a preceding tool in the same batch can make the
        // execution directory unknowable. Never rebase a historical command.
        if (c.args.cwd == null and b.ordinal == s.batch_start + 1 and b.base.len == 0)
            b.base = try s.a.dupe(u8, s.cwd.items);
    }
    b.timeout = c.args.timeout_s;
    return b;
}

fn finishIncomplete(s: *View, text: []const u8, reasoning: []const u8, calls: []const m.Call, reason: m.StopReason) !void {
    if (reasoning.len != 0 or s.thought != null) try s.final(.thought, reasoning, reason);
    try s.final(.assistant, text, reason);
    // Sparse or out-of-order previews are advisory; the sealed list is ordered.
    for (calls) |call| {
        const b = s.orderCall(try s.plan(call));
        b.state = .not_started;
        b.staged = false;
    }
    s.batch_start = s.calls.items.len;
}

// Both execution and sealing are ordered, ready notices are not. Keep
// expansion on the slot and the reader on the actual call.
fn orderCall(s: *View, b: *Block) *Block {
    var first = b.ordinal - 1;
    while (first > 0 and s.callAt(first - 1).state == .queued) first -= 1;
    if (first == b.ordinal - 1) return b;
    const from = s.calls.items[b.ordinal - 1];
    const to = s.calls.items[first];
    const slot = &s.blocks.items[to];
    mem.swap(Block, b, slot);
    mem.swap(usize, &b.ordinal, &slot.ordinal);
    mem.swap(bool, &b.expanded, &slot.expanded);
    // The former first ready call is no longer first: its cwd is uncertain.
    s.a.free(b.base);
    b.base = "";
    b.preview_cols = null;
    if (s.anchor) |*p| {
        if (p.on_command or p.byte != null) {
            if (p.block == from) p.block = to else if (p.block == to) p.block = from;
        }
    }
    s.invalidate(to);
    s.invalidate(from);
    return slot;
}

fn rollback(s: *View) void {
    if (s.running) |i| {
        s.invalidate(i);
        const b = &s.blocks.items[i];
        b.state = .unknown;
        b.ms = @intCast(@max(0, s.now() - b.since));
    }
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const b = &s.blocks.items[i];
        if (b.kind == .image or b.kind == .divider or b.kind == .background) continue;
        if (!b.staged) break;
        s.invalidate(i);
        if (b.kind == .bash) _ = s.calls.pop();
        var removed = s.blocks.orderedRemove(i);
        removed.free(s.a);
    }
    s.assistant = null;
    s.thought = null;
    s.sealed_assistant = null;
    s.sealed_thought = null;
    s.running = null;
    s.last_output_ms = null;
}

pub fn clearFeedback(s: *View) void {
    s.feedback_id +%= 1;
    s.feedback.clearRetainingCapacity();
}

pub fn note(s: *View, text: []const u8) !void {
    s.clearFeedback();
    try put(s.a, &s.hint, text);
}

/// A log line as a transcript cell.
pub fn logLine(s: *View, n: Notice) !void {
    const i = try s.block(.effects, n.text, false);
    s.blocks.items[i].level = n.level;
}

pub fn showFeedback(s: *View, text: []const u8) !void {
    s.clearFeedback();
    try s.feedback.appendSlice(s.a, text);
}

pub const too_large = "Cannot copy: OSC 52 limit is 1 MiB";

pub fn enqueueCopy(s: *View, text: []const u8) !void {
    const record = try proto.clipboard(s.a, text);
    defer s.a.free(record);
    try s.pending.appendSlice(s.a, record);
}

pub fn copy(s: *View, text: []const u8) !void {
    if (text.len == 0) return s.showFeedback("Nothing to copy");
    s.enqueueCopy(text) catch |err| switch (err) {
        error.ClipboardTooLarge => return s.showFeedback(too_large),
        else => return err,
    };
    var buf: [64]u8 = undefined;
    try s.showFeedback(try std.fmt.bufPrint(&buf, "copied {d} chars", .{try std.unicode.utf8CountCodepoints(text)}));
}

pub fn copySelection(s: *View, src: anytype, span: Selection.Range) !void {
    var out = span.extract(s.a, src) catch |err| switch (err) {
        error.ClipboardTooLarge => return s.showFeedback(too_large),
        else => return err,
    };
    defer out.deinit(s.a);
    if (out.items.len == 0) {
        src.selection.range = null;
        return;
    }
    try s.copy(out.items);
}

/// A complete document or fenced body always starts/ends on a line boundary.
pub fn copyDoc(s: *View, doc: *const Doc, text: []const u8) !void {
    if (doc.tabs.items.len == 0 or text.len == 0) return s.copy(text);
    const start = @intFromPtr(text.ptr) - @intFromPtr(doc.text.items.ptr);
    var tabs = doc.tabs.items;
    while (tabs.len != 0 and tabs[0] < start) tabs = tabs[1..];
    while (tabs.len != 0 and tabs[tabs.len - 1] >= start + text.len) tabs = tabs[0 .. tabs.len - 1];
    const size = text.len - 3 * tabs.len;
    if (size > proto.max_clipboard) return s.showFeedback(too_large);
    const buf = try s.a.alloc(u8, size);
    defer s.a.free(buf);
    var out = Io.Writer.fixed(buf);
    var pos: usize = 0;
    for (tabs) |at| {
        try out.writeAll(text[pos .. at - start]);
        try out.writeByte('\t');
        pos = at - start + 4;
    }
    try out.writeAll(text[pos..]);
    try s.copy(buf);
}

/// Borrow an archive only until the caller opens it under the view lock.
pub fn copyBash(s: *View) !?*const Block {
    if (s.calls.getLastOrNull()) |i| {
        const b = &s.blocks.items[i];
        if (b.state == .running or b.state == .queued or b.state == .not_started or b.state == .unknown) {
            try s.showFeedback("Cannot copy: latest Bash has no result");
        } else if (b.log_incomplete) {
            try s.showFeedback("Cannot copy: incomplete Bash output");
        } else if (b.archive != null) return b else try s.copyDoc(&b.doc, b.doc.text.items);
    } else try s.showFeedback("No Bash output to copy");
    return null;
}

pub fn copyCommand(s: *View, arg: []const u8) !void {
    if (arg.len != 0 and !mem.eql(u8, arg, "code")) return error.InvalidCopyArgument;
    var it = mem.reverseIterator(s.blocks.items);
    while (it.nextPtr()) |b| {
        if (b.kind != .assistant) continue;
        const text = b.doc.text.items;
        if (mem.trim(u8, text, " \n").len == 0) continue;
        if (arg.len == 0) return s.copyDoc(&b.doc, text);
        return s.copyDoc(&b.doc, @import("markdown.zig").lastCode(text) orelse return s.showFeedback("No fenced code in last answer"));
    }
    return s.showFeedback("No assistant answer to copy");
}

fn replaceOutput(s: *View, b: *Block, bytes_in: []const u8, total: u64) !void {
    try b.doc.replace(s.a, bytes_in);
    const text = b.doc.text.items;
    b.logical_lines = mem.countScalar(u8, text, '\n') + @intFromBool(text.len != 0 and text[text.len - 1] != '\n');
    b.total = total;
}

pub fn emitStatus(s: *View) !void {
    if (!s.ready) return;
    try s.pending.appendSlice(s.a, s.state_record.items);
}

pub fn update(s: *View, e: rt.Report) !void {
    switch (e) {
        .inspect, .reconciled, .effects_resolved => {}, // owner-synchronous actions handled by App
        .limit => {},
        .published => |head| s.publish(head),
        .effects_unknown => |lost| {
            s.unknown_effects = lost.intents;
            s.unknown_bg += 1;
            s.bg_count -|= 1;
            const text = try m.feedback.unknownBackground(s.a, lost.bg_id);
            defer s.a.free(text);
            _ = try s.block(.effects, text, false);
        },
        .bg_count => |n| s.bg_count = n,
        .bg_list => |answer| {
            if (!try s.bgAnswer(answer)) _ = try s.block(.background, answer.message(), false);
        },
        .background_result => |result| {
            try s.stopEnded(result);
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const i = try s.block(.background, try m.feedback.background(ar.allocator(), result), false);
            const b = &s.blocks.items[i];
            b.id = try s.a.dupe(u8, result.id);
            if (result.archive) |path| b.archive = try s.a.dupe(u8, path);
            b.bg = result.progress();
            b.code = result.exit_code;
            b.ms = result.duration_ms;
            b.state = if (result.status == .exited and result.exit_code == 0) .ok else .failed;
        },
        .turn_incomplete => |turn| {
            try s.finishIncomplete(turn.text, turn.reasoning, turn.calls, turn.stop_reason);
            s.published_upto = s.blocks.items.len; // reported after its batch's commit
        },
        .interrupted => |event| {
            const text = try m.feedback.interrupted(s.a, event);
            defer s.a.free(text);
            _ = try s.block(.interruption, text, false);
            try s.note("Turn interrupted · " ++ m.feedback.workspace);
        },
        .diagnostic => |text| {
            // A command the worker refuses reports its error name; only `/bg` raises this one.
            if (mem.eql(u8, text, "TaskUnavailable")) try s.bgRefused();
            try s.note(text);
        },
        .status => |st| {
            const prev = s.status;
            s.status = st;
            if (prev != s.status) {
                s.clearFeedback();
                if (st != .idle) s.hint.clearRetainingCapacity();
            }
            s.problem.clearRetainingCapacity();
            s.done_msg.clearRetainingCapacity();
            if (prev != .working and st == .working) {
                s.began = s.now();
                s.turn_start = s.calls.items.len;
            }
            if (prev == .working and st != .working) s.sealLast();
            if (st == .done) {
                // Render the actual calls, not a rewrite of the runtime's wire message.
                var issues: std.enums.EnumArray(Issue, usize) = .initFill(0);
                for (s.calls.items[@min(s.turn_start, s.calls.items.len)..]) |index| {
                    const b = &s.blocks.items[index];
                    if (b.log_incomplete) issues.getPtr(.incomplete).* += 1;
                    if (b.issue()) |i| issues.getPtr(i).* += 1;
                }
                if (st.done.msg) |msg| {
                    if (m.task.pausedPrefix(msg)) |prefix| try s.done_msg.appendSlice(s.a, prefix);
                }
                for (std.enums.values(Issue)) |issue| {
                    const n = issues.get(issue);
                    if (n == 0) continue;
                    const label = issue.label();
                    if (s.done_msg.items.len != 0) try s.done_msg.appendSlice(s.a, kit.glyph.sep);
                    try s.done_msg.print(s.a, "{d} {s}", .{ n, label });
                }
                try s.turnSummary();
            }
            s.retry_at = 0;
            const record = try proto.status(s.a, st);
            defer s.a.free(record);
            try put(s.a, &s.state_record, record);
            try s.emitStatus();
            if (st == .@"error" or st == .blocked) {
                const msg = if (st == .blocked) st.blocked.msg else st.@"error".msg;
                try put(s.a, &s.problem, msg orelse "");
            }
            if ((st == .@"error" or st == .idle) and prev == .working) s.rollback();
            if (st != .working and st != .blocked) try s.appendHeld();
        },
        .cwd => |path| {
            try put(s.a, &s.cwd, path);
            s.cwd_dirty = true;
            const dir = try proto.cwd(s.a, s.host, path);
            defer s.a.free(dir);
            const title = try proto.title(s.a, path);
            defer s.a.free(title);
            try s.pending.appendSlice(s.a, dir);
            try s.pending.appendSlice(s.a, title);
        },
        .user => |text| {
            s.done_msg.clearRetainingCapacity();
            _ = try s.block(.user, text, false);
            s.thought = null;
            s.assistant = null;
            s.sealed_thought = null;
            s.sealed_assistant = null;
            try s.note("");
        },
        .text => |delta| try s.stream(.assistant, delta),
        .reasoning => |delta| try s.stream(.thought, delta),
        .reasoning_done => |text| try s.final(.thought, text, null),
        .answer => |text| {
            try s.final(.assistant, text, null);
            s.published_upto = s.blocks.items.len; // reported after its batch's commit
        },
        .rollback => s.rollback(),
        .tool_call => |c| _ = try s.plan(c),
        .tool_ready => {},
        .tool_started => |id| {
            const b = s.orderCall(try s.card(id));
            b.state = .running;
            b.staged = false;
            b.since = s.now();
            s.last_output_ms = null;
            s.running = s.calls.items[b.ordinal - 1];
        },
        .tool_preview => |preview| {
            // Preview deltas cannot change which *earlier* siblings are
            // visible. A drag on their stable text need not be cancelled.
            const b = blk: {
                if (s.running) |i| {
                    const live = &s.blocks.items[i];
                    if (mem.eql(u8, live.id, preview.id)) {
                        if (preview.total > live.total) s.last_output_ms = s.now();
                        s.laid_blocks = @min(s.laid_blocks, i);
                        break :blk live;
                    }
                }
                break :blk try s.card(preview.id);
            };
            try s.replaceOutput(b, preview.text, preview.total);
        },
        .tool_summary => |result| {
            const b = try s.card(result.id);
            b.state = m.CallState.terminal(result.code, result.timed_out, result.cancelled);
            b.staged = false;
            b.log_incomplete = result.log_incomplete;
            b.code = result.code;
            b.ms = result.ms;
            const archive = if (result.archive) |path| try s.a.dupe(u8, path) else null;
            if (b.archive) |path| s.a.free(path);
            b.archive = archive;
            try s.replaceOutput(b, result.output, result.bytes);
            s.running = null;
            s.last_output_ms = null;
        },
        .tool_finished => {},
        .budget => |budget| {
            s.budget = budget;
            s.batch_start = s.calls.items.len;
        },
        .context_edited => |edit| {
            const summary = try m.feedback.editSummary(s.a, edit);
            defer s.a.free(summary);
            if (m.feedback.editWarning(edit)) |warning| {
                const message = try s.a.print(kit.glyph.warn ++ " {s} · {s}", .{ warning, summary });
                defer s.a.free(message);
                const i = try s.block(.divider, message, false);
                s.blocks.items[i].edit_warning = true;
            } else _ = try s.block(.divider, summary, false);
        },
        .connecting => |name| {
            if (s.seq == 0) s.wire = if (mem.eql(u8, name, "ws")) "ws?" else "sse?";
        },
        .link_state => |l| {
            if (s.seq != 0 and (l.seq != s.seq or !mem.eql(u8, l.name, s.wire))) {
                const msg = try s.a.print("{s} segment #{d}", .{ l.name, l.seq });
                defer s.a.free(msg);
                _ = try s.block(.divider, msg, false);
            }
            s.wire = if (mem.eql(u8, l.name, "ws")) "ws" else "sse";
            s.seq = l.seq;
        },
        .steering_count => |n| s.queued = n,
        .steering_full => try s.note("Steering queue full (16)"),
        .retry_enabled => |on| try s.note(if (on) "auto-retry on" else "auto-retry off"),
        .retrying => |r| {
            s.retry_at = s.now() + r.wait_ms;
            s.retry_n = r.attempt;
            s.retry_max = r.max_attempts;
            try put(s.a, &s.retry_reason, r.reason);
        },
    }
    _ = try s.checkSelection();
    // A delta can change the last row without adding any visual lines.
    if (s.anchor != null) switch (e) {
        .user, .text, .answer, .reasoning, .reasoning_done, .turn_incomplete, .tool_call, .tool_started, .tool_preview, .tool_summary, .context_edited => s.unread = true,
        else => {},
    };
}

/// The turn summary: `2 tool calls · 4.1s · ↑ 1.8k ↓ 126`, then any issues.
fn turnSummary(s: *View) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var text: Bytes = .empty;
    const calls = s.calls.items.len -| s.turn_start;
    if (calls != 0) try text.print(a, "{d} tool {s} · ", .{ calls, if (calls == 1) "call" else "calls" });
    try text.appendSlice(a, try cells.secs(a, @intCast(@max(0, s.now() - s.began))));
    if (s.budget.last_in) |n| try text.print(a, " · ↑ {s}", .{try tokens(a, n)});
    if (s.budget.last_out) |n| try text.print(a, " ↓ {s}", .{try tokens(a, n)});
    if (s.done_msg.items.len != 0) try text.print(a, " · {s}", .{s.done_msg.items});
    _ = try s.block(.summary, text.items, false);
}

/// The owner delivers a turn's files after the turn, so Git never delays its
/// last cell or rewrites scrollback. Copy them under the view lock and append
/// them once, while this view shows the session's lineage.
pub fn receiveFiles(s: *View, value: m.TurnFiles) void {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    if (!s.sameLineage(s.owner orelse return)) return;
    if (s.status == .working) return s.holdFiles(value) catch {};
    s.appendFiles(value) catch return;
    if (s.anchor != null) s.unread = true;
}

/// A navigation retires the capture before the runtime reports how the turn
/// ended. Keep those files until the turn's last cell is in place.
fn holdFiles(s: *View, value: m.TurnFiles) !void {
    if (s.files_head == value.head) return;
    const files = try cells.Files.copy(s.a, value) orelse return;
    s.dropHeld();
    s.held = .{ .head = value.head, .files = files };
}

fn dropHeld(s: *View) void {
    if (s.held) |*h| h.files.deinit(s.a);
    s.held = null;
}

fn appendHeld(s: *View) !void {
    var h = s.held orelse return;
    s.held = null;
    if (s.files_head == h.head) return h.files.deinit(s.a);
    errdefer h.files.deinit(s.a);
    const i = try s.block(.summary, "", false);
    s.blocks.items[i].files = h.files;
    s.files_head = h.head;
    if (s.anchor != null) s.unread = true;
}

/// A summary cell with the turn's files. Clean turns and directories outside
/// Git add nothing.
fn appendFiles(s: *View, value: m.TurnFiles) !void {
    if (s.files_head == value.head) return;
    var files = try cells.Files.copy(s.a, value) orelse return;
    errdefer files.deinit(s.a);
    const i = try s.block(.summary, "", false);
    s.blocks.items[i].files = files;
    s.files_head = value.head;
}

/// Every block so far belongs to a durable batch. Text streamed before it
/// is final: a later model turn starts a new cell.
fn publish(s: *View, head: m.NodeId) void {
    s.published_upto = s.blocks.items.len;
    s.head = head;
    for (s.blocks.items) |*b| if (b.kind == .assistant or b.kind == .thought) {
        b.staged = false;
    };
    s.sealed_assistant = s.assistant;
    s.sealed_thought = s.thought;
    s.assistant = null;
    s.thought = null;
}

/// Whether `r` still has the head and branch this view shows.
pub fn sameLineage(s: *const View, r: *rt) bool {
    const head = s.head orelse return false;
    const pos = r.position();
    return head == pos.head and mem.eql(u8, s.branch.items, pos.branch);
}

/// A reconcile to the same head: keep the committed cells, discard the
/// unpublished lineage blocks (notices stay), refresh the counters.
pub fn restoreState(s: *View, r: *rt) !void {
    s.dropUnpublished();
    try s.syncState(r);
}

fn syncState(s: *View, r: *rt) !void {
    const pos = r.readiness();
    s.budget = r.budget;
    s.batch_start = s.calls.items.len;
    s.unknown_effects = pos.intents;
    var pause_buf: [64]u8 = undefined;
    if (!pos.unknown) if (r.pauseReason(&pause_buf)) |why| try s.note(why);
    try s.setTasks(r.taskWindow(0));
    s.dropGoneStops(r);
    s.steering = r.steeringView();
    s.queued = s.steering.len;
    s.bg_count = pos.pending;
}

fn dropUnpublished(s: *View) void {
    s.rollback();
    for (s.blocks.items[@min(s.published_upto, s.blocks.items.len)..]) |*b| switch (b.kind) {
        .user, .assistant, .thought, .bash => b.dropped = true,
        else => {},
    };
}

pub fn includeUsage(s: *View, node: *const m.EventNode) !void {
    if (node.kind != .model_turn) return;
    const turn = node.kind.model_turn;
    if (turn.status == .completed) (try UsageRow.get(&s.usage_rows, s.a, turn.model)).add(turn.usage);
}

/// Rebuild the cells from the lineage: under the session header at start,
/// under a divider after a change of head or branch.
pub fn restore(s: *View, r: *rt) !void {
    const first = s.head == null;
    const pos = r.position();
    s.clearHistory();
    if (first) {
        _ = try s.block(.header, "", false);
        for (s.notices) |n| try s.logLine(n);
        s.notices = &.{};
    } else {
        const line = try std.fmt.allocPrint(s.a, "branch {s} · #{d}", .{ pos.branch, @backingInt(pos.head) });
        defer s.a.free(line);
        _ = try s.block(.divider, line, false);
    }
    s.head = pos.head;
    try put(s.a, &s.branch, pos.branch);
    s.wire = "offline";
    s.seq = 0;
    s.owner = r;
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    // One journal record at a time: the cell keeps its own copy.
    var record = std.heap.ArenaAllocator.init(s.a);
    defer record.deinit();
    const history = try r.replay(a);
    var edits = history.edits;
    for (history.nodes) |node| {
        try s.includeUsage(node);
        if (node.kind == .context_edit) {
            try s.update(.{ .context_edited = edits[0].summary });
            edits = edits[1..];
        } else try s.restoreNode(a, node.kind);
        defer _ = record.reset(.retain_capacity);
        if (try r.journalFiles(record.allocator(), node.id)) |value| try s.appendFiles(value);
    }
    try s.syncState(r);
    const effects = try r.effects(a);
    const intents = effects.intents;
    for (effects.missing) |p| try s.update(.{ .effects_unknown = .{ .intents = intents.len, .bg_id = p.id } });
    if (intents.len != 0) {
        const i = try s.block(.effects, try m.feedback.pendingEffects(a, intents), false);
        if (r.readiness().unpublished) try s.blocks.items[i].doc.append(s.a, "\nUnpublished journal batches were not adopted as head.");
    }
    s.published_upto = s.blocks.items.len;
}

fn committable(s: *const View, i: usize) bool {
    const b = &s.blocks.items[i];
    if (b.dropped) return true;
    const lineage = switch (b.kind) {
        .user, .assistant, .thought, .bash => true,
        else => false,
    };
    if (lineage and i >= s.published_upto) return false;
    return switch (b.kind) {
        .assistant, .thought => !b.staged,
        .bash => (b.finished() or b.state == .not_started) and !b.group.open,
        else => true,
    };
}

/// Paint the next rows ready to commit into `win`, from its top and at most
/// its height, and move the commit cursor past them. Returns the row count.
pub fn commitInto(s: *View, a: A, win: v.Window) !u16 {
    var c = s.cellCtx(a, s.now());
    c.fold = .committed;
    s.regroup(.committed);
    var y: u16 = 0;
    while (y < win.height and s.commit.block < s.blocks.items.len) {
        const i = s.commit.block;
        if (!s.committable(i)) break;
        const b = &s.blocks.items[i];
        b.hidden = false;
        try cells.layout(b, c, win.width, s.cwd.items);
        const n = try cells.rows(b, c);
        while (s.commit.row < n and y < win.height) : ({
            s.commit.row += 1;
            y += 1;
        }) try cells.paint(b, c, win, y, s.commit.row);
        if (s.commit.row < n) break;
        s.commit = .{ .block = i + 1 };
    }
    return y;
}

/// Whether a commit is waiting.
pub fn committing(s: *View) bool {
    s.regroup(.committed);
    return s.commit.block < s.blocks.items.len and s.committable(s.commit.block);
}

/// Group runs of Bash calls for `fold`. See `cells.foldGroups`.
fn regroup(s: *View, fold: cells.Fold) void {
    cells.foldGroups(s.blocks.items, s.status == .working, fold);
}

/// The turn has ended: its last call closes its group, so a later turn's
/// calls never join a group already committed.
fn sealLast(s: *View) void {
    var it = mem.reverseIterator(s.calls.items);
    while (it.next()) |i| {
        const b = &s.blocks.items[i];
        if (b.state == .queued) continue;
        b.sealed = true;
        return;
    }
}

/// Keep an open group's hint on one call for at least `hint_ms`, then show
/// the latest. The hint sits above the call it names, so a call arriving
/// meanwhile does not move it.
fn holdHint(s: *View, tick: i64) void {
    for (s.blocks.items, 0..) |*head, i| {
        if (head.group.role != .head or !head.group.open) continue;
        var latest: ?*Block = null;
        var held: ?*Block = null;
        for (s.blocks.items[i..]) |*b| {
            if (b.kind == .bash and b.group.role != .none) {
                latest = b;
                if (b.serial == s.hint_call.serial) held = b;
            }
            if (b.group.last) break;
        }
        const newest = latest orelse return;
        if (held == null or (held != newest and tick - s.hint_call.at >= hint_ms)) {
            s.hint_call = .{ .serial = newest.serial, .at = tick };
            held = newest;
        }
        newest.group.hint = "";
        held.?.group.hint = held.?.cmd;
        return;
    }
}

/// Paint the cells not yet committed, bottom-anchored in `win`, one column
/// narrower like committed rows. A taller stack shows its newest rows under
/// `… N lines above`. Returns the rows used.
fn liveCells(s: *View, a: A, win: v.Window, tick: i64) !u16 {
    if (win.height == 0 or win.width == 0) return 0;
    var c = s.cellCtx(a, tick);
    c.fold = .live;
    s.regroup(.live);
    s.holdHint(tick);
    const w = theme.strip(win, 0, win.width -| 1);
    const blocks = s.blocks.items[@min(s.commit.block, s.blocks.items.len)..];
    cells.foldQueued(blocks, .live);
    var total: usize = 0;
    for (blocks) |*b| {
        try cells.layout(b, c, w.width, s.cwd.items);
        total += try cells.rows(b, c);
    }
    total -|= if (blocks.len != 0) s.commit.row else 0;
    if (total == 0) return 0;
    const shown: u16 = @intCast(@min(total, win.height));
    const above = if (total > shown) total - shown + 1 else 0;
    var y: u16 = win.height - shown;
    if (above != 0) {
        _ = kit.dim(s.palette(), w, y, 2, try a.print(kit.glyph.ellipsis ++ " {d} lines above", .{above}));
        y += 1;
    }
    var r: usize = 0;
    for (blocks, 0..) |*b, bi| {
        const n = try cells.rows(b, c);
        for (if (bi == 0) @min(s.commit.row, n) else 0..n) |j| {
            defer r += 1;
            if (r < above) continue;
            try cells.paint(b, c, w, y, j);
            y += 1;
        }
    }
    return shown;
}

fn withoutMeter(a: A, output: []const u8) ![]const u8 {
    const before, const rest = mem.cutLast(u8, output, "\n[meter ") orelse return output;
    const line = mem.sliceTo(rest, '\n');
    if (!mem.endsWith(u8, line, "]")) return output;
    if (line.len == rest.len) return before;
    return mem.concat(a, u8, &.{ before, rest[line.len..] });
}

/// Cells for `nodes`, a lineage read from another session's journal, as
/// `restore` builds them; a context edit is skipped, having no summary here.
pub fn replay(s: *View, nodes: []const *const m.EventNode) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    for (nodes) |node| if (node.kind != .context_edit) {
        try s.io.checkCancel();
        try s.restoreNode(ar.allocator(), node.kind);
    };
}

fn restoreNode(s: *View, a: A, kind: m.NodeKind) !void {
    switch (kind) {
        .session_init => {},
        .background_result => |result| try s.update(.{ .background_result = result }),
        .user_message => |u| try s.update(.{ .user = u.text }),
        .context_edit => unreachable,
        .model_turn => |turn| {
            if (turn.status == .incomplete) return s.finishIncomplete(turn.assistant_text, turn.reasoning_summary, turn.tool_calls, .@"error");
            if (turn.reasoning_summary.len != 0) try s.final(.thought, turn.reasoning_summary, null);
            if (turn.assistant_text.len != 0) try s.final(.assistant, turn.assistant_text, null);
            for (turn.tool_calls) |call| try s.update(.{ .tool_call = call });
        },
        .tool_exec => |tool| {
            const data = try withoutMeter(a, tool.head_tail_output);
            if (s.findCall(tool.call_id)) |idx| {
                const b = &s.blocks.items[idx];
                const base = try s.a.dupe(u8, tool.effective_cwd);
                s.a.free(b.base);
                b.base = base;
                b.preview_cols = null;
            }
            try s.update(rt.Report.tool(tool, data));
        },
    }
}

fn cellCtx(s: *const View, a: A, tick: i64) cells.Ctx {
    const cwd = @constCast(s).shortCwd(a) catch "";
    return .{ .gpa = s.a, .a = a, .pal = s.palette(), .links = @constCast(s).links(), .tick = tick, .home = s.home_dir, .fold = s.fold, .thinking = s.thinking, .lang = s.lang, .head = .{
        .role = s.role,
        .version = s.version,
        .model = Doc.single(a, s.model) catch "",
        .effort = Doc.single(a, s.effort) catch "",
        .cwd = cwd,
        .branch = Doc.single(a, s.branch.items) catch "",
    } };
}

/// Home and Ctrl+P can arrive together, before the first viewer layout.
/// Reuse measured heights up to the first block changed since that frame.
fn cellRows(s: *const View, i: usize) usize {
    const b = &s.blocks.items[i];
    if (i < s.laid_blocks) return b.published.height;
    var buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return cells.rows(b, s.cellCtx(fba.allocator(), 0)) catch 1;
}

fn visibleEnd(s: *const View) usize {
    var i = s.blocks.items.len;
    if (s.anchor) |p| {
        i = @min(p.block, s.blocks.items.len);
        var remaining: usize = @max(1, s.selection.port.height);
        if (i < s.blocks.items.len) remaining += s.atOffset(&s.blocks.items[i], p);
        while (i < s.blocks.items.len and remaining != 0) : (i += 1) {
            remaining -|= s.cellRows(i);
        }
    }
    return i;
}

pub fn visibleCall(s: *const View) ?usize {
    const end_block = s.visibleEnd();
    var i = s.calls.items.len;
    while (i != 0) {
        i -= 1;
        if (s.calls.items[i] < end_block) return i;
    }
    return null;
}

pub fn visibleBlock(s: *View, k: Kind) ?*Block {
    var i = s.visibleEnd();
    while (i != 0) {
        i -= 1;
        if (s.blocks.items[i].kind == k) {
            return &s.blocks.items[i];
        }
    }
    return null;
}

pub fn toggle(s: *View, k: Kind) void {
    s.selection = .{};
    const b = if (k == .bash) &s.blocks.items[s.calls.items[s.visibleCall() orelse return]] else s.visibleBlock(k) orelse return;
    b.expanded = !b.expanded;
    s.invalidate(@divExact(@intFromPtr(b) - @intFromPtr(s.blocks.items.ptr), @sizeOf(Block)));
}

pub fn scroll(s: *View, step: i64) void {
    const p = &s.selection.port;
    if (p.height == 0) {
        // No viewport yet (initial layout or a fold change).
        s.shift +|= step;
        return;
    }
    const bottom = p.total -| p.height;
    const limit = if (step < 0) @max(bottom, p.top) else bottom;
    p.top = @intCast(std.math.clamp(@as(i64, @intCast(p.top)) +| step, 0, @as(i64, @intCast(limit))));
    s.moveTo(p.top, bottom);
}

pub fn home(s: *View) void {
    s.selection.port.top = 0;
    s.anchor = .{ .block = 0, .byte = null };
    s.shift = 0;
}

pub fn end(s: *View) void {
    s.selection.port.top = s.selection.port.total -| s.selection.port.height;
    s.anchor = null;
    s.hidden_rows = 0;
    s.unread = false;
    s.shift = 0;
}

fn atOffset(s: *const View, b: *const Block, p: Anchor) usize {
    const span = cells.anchorSpan(b, s.palette(), s.fold, .{ .file = p.file orelse 0 });
    const rows = span.text;
    const first = span.start + span.header;
    const last = b.published.height -| 1;
    const off = p.byte orelse {
        const base = if (p.after_text) first + rows.len else span.start;
        return @min(base + p.subrow, last);
    };
    if (rows.len == 0) return @min(first -| 1, last);
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid].start < off) lo = mid + 1 else hi = mid;
    }
    var row = if (lo < rows.len and rows[lo].start == off) lo else lo -| 1;
    // A grid row or image can get shorter on resize. Keep the anchor inside it.
    while (row < lo + p.subrow and row + 1 < rows.len and rows[row + 1].start == off) row += 1;
    return @min(first + row, last);
}

fn rowAnchor(s: *const View, b: *const Block, i: usize, row: usize) Anchor {
    const span = cells.anchorSpan(b, s.palette(), s.fold, .{ .row = row });
    const rows = span.text;
    const start = span.start + span.header;
    if (row < start or rows.len == 0) return .{ .block = i, .file = span.file, .subrow = row - span.start, .on_command = b.kind == .bash and row == 0 };
    const r = row - start;
    if (r >= rows.len) return .{ .block = i, .file = span.file, .after_text = true, .subrow = r - rows.len };
    var first = r;
    while (first > 0 and rows[first - 1].start == rows[r].start) first -= 1;
    return .{ .block = i, .file = span.file, .byte = rows[r].start, .subrow = r - first };
}

fn top(s: *View, total: usize, h: u16) usize {
    const bottom = total -| h;
    // A taller viewport shows the end rather than rows past it.
    const grew = s.selection.port.height != 0 and h > s.selection.port.height;
    var pos = bottom;
    if (s.anchor) |p| {
        pos = 0;
        for (s.blocks.items, 0..) |*b, i| {
            if (i == p.block) {
                // Keep the byte/command stable even when everything now fits.
                pos += s.atOffset(b, p);
                if (total == 0) {
                    s.end();
                    return 0;
                }
                if (pos >= total) {
                    pos = total - 1;
                    s.moveTo(pos, bottom);
                }
                if (grew and pos > bottom) {
                    pos = bottom;
                    s.moveTo(pos, bottom);
                }
                if (s.shift == 0) return pos;
                break;
            }
            pos += b.published.height;
        }
    }
    const offset: usize = @intCast(std.math.clamp(@as(i64, @intCast(pos)) +| s.shift, 0, @as(i64, @intCast(bottom))));
    s.moveTo(offset, bottom);
    return offset;
}

fn moveTo(s: *View, offset: usize, bottom: usize) void {
    s.shift = 0;
    if (offset == bottom) {
        s.anchor = null;
    } else {
        var rem = offset;
        for (s.blocks.items, 0..) |*b, i| {
            const n = s.cellRows(i);
            if (rem < n) {
                s.anchor = s.rowAnchor(b, i, rem);
                break;
            }
            rem -= n;
        }
    }
}

pub const frame_ms = kit.frame_ms;
const spinner = kit.spin;
const bytes = cells.bytes;
const tokens = cells.tokens;
const duration = cells.duration;

/// The /logs fact columns: duration, size and line count each right-aligned,
/// then the log notes left-aligned, so every column's values share an edge.
pub const LogColumns = struct {
    widths: [4]u16 = @splat(0),
    const gap = 2;

    pub fn fit(c: *LogColumns, facts: [4][]const u8) void {
        for (&c.widths, facts) |*n, fact| n.* = @max(n.*, theme.width(fact));
    }

    /// The columns' width with the gaps between them.
    fn width(c: LogColumns) u16 {
        const notes = c.widths[3];
        return c.widths[0] + c.widths[1] + c.widths[2] + 2 * gap + if (notes == 0) 0 else gap + notes;
    }
};

/// Widen `cols` to fit call `i`'s facts.
pub fn fitLog(s: *View, a: A, cols: *LogColumns, i: usize) !void {
    if (try s.callAt(i).facts(a, s.now())) |facts| cols.fit(facts);
}

/// One /logs row: number, state and command, then the facts in `cols`.
pub fn logRow(s: *View, a: A, w: v.Window, y: u16, i: usize, style: v.Style, cols: LogColumns) !void {
    const b = s.callAt(i);
    const pal = s.palette();
    const badge = try b.badge(a);
    const number = try a.print("#{d} ", .{i + 1});
    const marker: []const u8 = if (b.log_incomplete) "!" else "";
    var x: u16 = if (w.width >= number.len + badge.len + marker.len) pal.write(w, y, 0, number, style) else 0;
    x = pal.write(w, y, x, marker, .{ .fg = pal.@"error", .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, badge, .{ .fg = b.accent(pal), .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, " $", style);
    const st: v.Style = .{ .fg = if (b.log_incomplete) pal.@"error" else pal.subtle, .bg = style.bg };
    const available = w.width -| x -| 8;
    var right = w.width;
    if (try b.facts(a, s.now())) |facts| {
        var c = cols;
        c.fit(facts);
        if (c.width() <= available) {
            var edge = w.width;
            if (c.widths[3] != 0) {
                _ = pal.write(w, y, edge - c.widths[3], facts[3], st);
                edge -= c.widths[3] + LogColumns.gap;
            }
            var k: usize = 3;
            while (k > 0) {
                k -= 1;
                _ = pal.write(w, y, edge - theme.width(facts[k]), facts[k], st);
                edge -|= c.widths[k] + LogColumns.gap;
            }
            right = w.width - c.width() - 2;
        } else if (kit.flushRight(pal, w, y, b.shortFacts(available), st, 0)) |at| right = at - 2;
    }
    try Doc.label(a, pal, theme.strip(w, x, right -| x), y, try command.literal(a, b.cmd), style, s.links());
}

fn shortCwd(s: *View, a: A) ![]const u8 {
    const cwd = try Doc.single(a, s.cwd.items);
    if (command.under(cwd, s.home_dir)) |rest| return a.print("~{s}", .{rest});
    return cwd;
}

/// `ctx ~14%` (and the token count at 100 columns or more), `ctx 1.2k/?`
/// when the capacity is unknown, or the file size under pressure.
fn usage(s: *const View, a: A, wide: bool) !struct { full: []const u8, short: []const u8 } {
    const b = s.budget;
    if (b.file.bytes >= b.file.limit * 3 / 4 or b.last_stale) {
        const mib = 1024 * 1024;
        const size = if (b.file.bytes >= mib) try a.print("{d:.1}", .{@as(f64, @floatFromInt(b.file.bytes)) / mib}) else try bytes(a, b.file.bytes);
        const short = try a.print("{s}/{d} MiB", .{ size, b.file.limit / mib });
        return .{ .full = try a.print("{s}file {s}", .{ if (b.last_stale) "edited · " else "", short }), .short = short };
    }
    const in = if (b.last_in) |n| try tokens(a, n) else "—";
    const pct = b.inputPercent() orelse {
        const cap = if (b.capacity != 0) try tokens(a, b.capacity) else "?";
        const text = try a.print("ctx {s}/{s}", .{ in, cap });
        return .{ .full = text, .short = text };
    };
    const short = try a.print("ctx ~{d}%", .{pct});
    if (!wide) return .{ .full = short, .short = short };
    return .{ .full = try a.print("{s} · {s}/{s}", .{ short, in, try tokens(a, b.capacity) }), .short = short };
}

/// `◆ Hanu  model · effort · cwd (branch) · ctx ~14% · 150k/922k`. Narrow
/// widths drop the cwd, then the effort, the model and the token count.
fn identity(s: *View, a: A, w: v.Window, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    const y = w.height - 1;
    const b = s.budget;
    const name: []const u8 = if (s.role == .advisor) "Hanu Advisor" else "Hanu";
    const ctx = try s.usage(a, w.width >= 100);
    const place = if (s.branch.items.len == 0) cwd else try a.print("{s} ({s})", .{ cwd, try Doc.single(a, s.branch.items) });
    var parts = [_][]const u8{ model, try Doc.single(a, s.effort), place, ctx.full };
    const brand = 2 + theme.width(name);
    var keep: [4]bool = undefined;
    for (parts, &keep) |part, *kept| kept.* = part.len != 0;
    for ([_]usize{ 2, 1, 0, 3 }) |drop| {
        var size: usize = brand;
        for (parts, keep) |part, kept| if (kept) {
            size += theme.width(part) + 3;
        };
        if (size - 2 <= w.width) break;
        if (drop == 3) parts[3] = ctx.short else keep[drop] = false;
    }
    var x = pal.write(w, y, 0, kit.glyph.assistant, .{ .fg = pal.accent });
    if (w.width >= brand + theme.width(parts[3]) + 2) {
        x = pal.write(w, y, x + 1, name, .{ .fg = pal.accent, .bold = true });
        x += 1;
    }
    var first = true;
    for (parts, keep, 0..) |part, kept, i| {
        if (!kept) continue;
        x = if (first) pal.write(w, y, x, " ", .{ .fg = pal.muted }) else kit.separator(pal, w, y, x, .default);
        first = false;
        const warm = i == 3 and (b.file.bytes >= b.file.limit * 3 / 4 or b.softExceeded());
        x = pal.write(w, y, x, part, .{ .fg = if (warm) pal.warning else pal.subtle });
    }
}

// A block edit invalidates its own row identities and can move every later
// block, even if the number of rows stays the same. Do not invalidate history.
fn invalidate(s: *View, index: usize) void {
    s.laid_blocks = @min(s.laid_blocks, index);
}

fn checkSelection(s: *View) !bool {
    const sel = &s.selection;
    const last = if (sel.range) |span| span.ordered().focus else sel.press orelse return false;
    if (s.laid_blocks != 0) {
        const b = &s.blocks.items[s.laid_blocks - 1];
        if (last.row < b.first_row + b.published.height) return false;
    }
    sel.clear();
    try s.showFeedback("Selection cancelled: output changed");
    return true;
}

/// Locate an already measured row, without scanning the transcript for every
/// line of a large selection. Gaps, captions and Bash frames have no content.
fn blockAt(s: *const View, index: usize) ?*const Block {
    var lo: usize = 0;
    var hi = @min(s.blocks.items.len, s.laid_blocks);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (s.blocks.items[mid].first_row <= index) lo = mid + 1 else hi = mid;
    }
    return if (lo == 0) null else &s.blocks.items[lo - 1];
}

pub fn selectionRow(s: *const View, index: usize) ?Selection.Row {
    if (index >= s.selection.port.total) return null;
    const b = s.blockAt(index) orelse return null;
    var buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return cells.selectable(b, s.cellCtx(fba.allocator(), 0), s.selection.port.cols(), index - b.first_row) catch null;
}

pub fn mouse(s: *View, m_event: @import("input.zig").Mouse) !bool {
    const action = s.selection.mouse(s, m_event, s.now(), true);
    // An event may also enter the dirty suffix before the next frame.
    if (try s.checkSelection()) return true;
    switch (action) {
        .none => return false,
        .paint => {},
        .copy => try s.copySelection(s, s.selection.range.?),
        .scroll => {
            const p = s.selection.port;
            s.moveTo(p.top, p.total -| p.height);
        },
    }
    return true;
}

fn measure(s: *View, a: A, width: u16, tick: i64) !usize {
    var total: usize = 0;
    const c = s.cellCtx(a, tick);
    s.regroup(s.fold);
    cells.foldQueued(s.blocks.items, s.fold);
    for (s.blocks.items) |*b| {
        // A /resume preview laid out off the TTY thread stops here when replaced.
        try s.io.checkCancel();
        try cells.layout(b, c, width, s.cwd.items);
        total += try cells.rows(b, c);
    }
    return total -| 1;
}

fn cancelLayout(s: *View) !void {
    s.selection.clear();
    try s.showFeedback("Selection cancelled: layout changed");
}

fn transcript(s: *View, a: A, win: v.Window, tick: i64) !void {
    s.page_size = @max(win.height -| 1, 1);
    var p: Selection.Viewport = .{ .width = win.width, .y = @intCast(win.y_off), .height = win.height };
    // Measure at the width an overflowing transcript is painted at, so a long
    // one is laid out once. One within two screens is measured at the full
    // width too, which decides whether it fits; one column less at most
    // doubles the rows of wrapped text, so a longer one overflows either way.
    p.total = try s.measure(a, win.width - @intFromBool(win.width >= 4), tick);
    if (p.total <= 2 * @as(usize, win.height)) p.total = try s.measure(a, win.width, tick);
    p.reserved = p.overflow(); // freeze the decision across table fallback
    const w = theme.strip(win, 0, p.cols());
    const blocks = s.blocks.items;
    const c = s.cellCtx(a, tick);
    var total: usize = 0;
    for (blocks) |*b| {
        const old_preview = try a.dupe(u8, b.preview.items);
        try cells.layout(b, c, w.width, s.cwd.items);
        const h = try cells.rows(b, c);
        const old = b.published;
        const metrics = cells.anchorMetrics(b, c);
        if (s.selection.touches(b.first_row, b.first_row + old.height) and
            (b.first_row != total or !std.meta.eql(old.metrics, metrics) or old.height != h)) try s.cancelLayout();
        if (b.kind == .bash and s.selection.touches(total, total + 1) and !mem.eql(u8, old_preview, b.preview.items)) try s.cancelLayout();
        b.published = .{ .height = h, .metrics = metrics };
        b.first_row = total;
        total += h;
    }
    s.laid_blocks = blocks.len;
    total -|= 1;
    p.total = total;
    const first = s.top(total, w.height);
    p.top = first;
    if ((s.selection.port.cols() != p.cols() or s.selection.port.y != p.y or s.selection.port.height != p.height) and (s.selection.range != null or s.selection.press != null)) try s.cancelLayout();
    s.selection.place(p);
    s.hidden_rows = total -| first -| w.height;
    if (s.hidden_rows == 0) s.unread = false;
    for (blocks) |*b| {
        const index = b.first_row;
        const count = b.published.height;
        if (index + count <= first) continue;
        if (index >= first + w.height) break;
        const start = first -| index;
        const stop = @min(count, first + w.height - index);
        for (start..stop) |j| try cells.paint(b, c, w, @intCast(index + j - first), j);
    }
}

/// Draft text for display: each paste placeholder becomes its label.
fn draftText(pal: *const theme.Palette, a: A, ed: *Doc, editor: *const Editor, text: []const u8) !void {
    var it = editor.parts(text);
    while (it.next()) |part| {
        const slot = part.slot orelse {
            try ed.append(a, part.text);
            continue;
        };
        var buf: [32]u8 = undefined;
        ed.decoder.style = .{ .fg = pal.subtle, .bg = pal.overlay_bg };
        try ed.append(a, editor.label(&buf, slot));
        ed.decoder.style = .{};
    }
}

fn composer(s: *View, a: A, w: v.Window, editor: *const Editor) !u16 {
    const pal = s.palette();
    var ed: Doc = .{};
    try draftText(pal, a, &ed, editor, editor.bytes.items[0..editor.cursor]);
    const display_cursor = ed.text.items.len;
    try draftText(pal, a, &ed, editor, editor.bytes.items[editor.cursor..]);
    try ed.finish(a);
    const prompt: u16 = if (w.width > 2) 2 else 0;
    const ew = w.width - prompt;
    try ed.layout(a, ew);
    const rows: u16 = if (editor.search != null) 1 else @intCast(@min(ed.rows.items.len, 4, @max(1, w.height / 3)));
    // At 1..4 rows, keep the caret first, then status, identity and rules.
    const bottom = if (w.height >= 4) w.height - 2 else @min(2, w.height);
    const y = bottom - rows;
    const busy = s.status == .working;
    const accent = if (busy) pal.warning else pal.focus;
    if (y >= 2) kit.rule(pal, w, y - 1, if (busy) pal.warning else pal.border, &.{});
    if (w.height >= 4) kit.rule(pal, w, bottom, pal.border, &.{});
    if (editor.search != null) {
        if (pal.composer_bg != .default) pal.bar(w, y, pal.composer_bg);
        if (prompt > 0) _ = pal.write(w, y, 0, kit.glyph.prompt, .{ .fg = accent, .bg = pal.composer_bg, .bold = true });
        try s.searchLine(a, theme.strip(w, prompt, ew), y, editor);
        return y -| 2;
    }
    var caret: usize = 0;
    for (ed.rows.items, 0..) |row, i| {
        if (row.start <= display_cursor) caret = i else break;
    }
    const from = caret + 1 -| rows;
    const input = theme.strip(w, prompt, ew);
    for (ed.rows.items[from..][0..@min(rows, ed.rows.items.len - from)], 0..) |r, i| {
        const line_y = y + @as(u16, @intCast(i));
        if (pal.composer_bg != .default) pal.bar(w, line_y, pal.composer_bg);
        ed.paint(pal, input, line_y, r, .{ .fg = pal.text, .bg = pal.composer_bg }, null);
    }
    if (prompt > 0) _ = pal.write(w, y, 0, if (from > 0) kit.glyph.more else kit.glyph.prompt, .{
        .fg = accent,
        .bg = pal.composer_bg,
        .bold = true,
    });
    if (editor.bytes.items.len == 0) _ = pal.write(input, y, 0, if (busy) "Queue another message" ++ kit.glyph.ellipsis else "Message Hanu" ++ kit.glyph.ellipsis, .{ .fg = pal.muted, .bg = pal.composer_bg });
    const line = ed.rows.items[caret];
    const cursor = @min(display_cursor, line.end);
    const col = if (cursor >= line.start and std.unicode.utf8ValidateSlice(ed.text.items[line.start..cursor])) theme.width(ed.text.items[line.start..cursor]) else 0;
    w.showCursor(@min(w.width - 1, prompt +| col), @min(w.height - 1, y + @as(u16, @intCast(caret - from))));
    return y -| 2;
}

/// Ctrl+R panel above the status line: a title with the keys, then up to
/// four matches, newest first. The query and count live in the composer row,
/// so the search stays visible when the panel has no room.
const Search = struct {
    top: u16 = 0,
    matches: u16 = 0,

    fn layout(editor: *const Editor, status_y: u16) Search {
        const q = editor.search orelse return .{};
        // Keep one transcript row.
        const room = status_y -| 1;
        if (room == 0) return .{};
        var found: u16 = 0;
        var at = q.at;
        while (at) |i| : (at = editor.seek(i, true)) {
            if (found == 4) break;
            found += 1;
        }
        const matches = @min(found, room - 1);
        return .{ .top = status_y - 1 - matches, .matches = matches };
    }
};

fn searchPanel(s: *View, a: A, w: v.Window, editor: *const Editor, p: Search) !void {
    const pal = s.palette();
    const q = &editor.search.?;
    for (p.top + 1..p.top + 1 + p.matches) |y| pal.bar(w, @intCast(y), pal.overlay_bg);
    kit.header(pal, w, p.top, "History search", &.{ "Ctrl+R/↑ older", "↓ newer", "Enter edit", "Esc cancel" });
    var at = q.at;
    for (0..p.matches) |n| {
        const i = at.?;
        try s.searchMatch(a, w, p.top + 1 + @as(u16, @intCast(n)), editor.history.items[i], q.query(), n == 0);
        at = editor.seek(i, true);
    }
}

/// The composer row while searching: `search: QUERY` and, right-aligned, the
/// count or `no match`. The count wins the space; the query shows its tail.
fn searchLine(s: *View, a: A, w: v.Window, y: u16, editor: *const Editor) !void {
    const pal = s.palette();
    const bg = pal.composer_bg;
    const n = editor.tally();
    const count = if (editor.history.items.len == 0) "no history" else if (n.total == 0) "no match" else try a.print("{d}/{d}", .{ n.rank, n.total });
    const size = theme.width(count);
    const right = if (w.width > size + 1) w.width - size else if (n.total == 0) 0 else w.width;
    if (right < w.width) _ = pal.write(w, y, right, count, .{ .fg = if (n.total == 0) pal.warning else pal.subtle, .bg = bg });
    const left = theme.strip(w, 0, right -| 1);
    const label = "search: ";
    var x: u16 = 0;
    if (left.width >= label.len + 8) x = pal.write(left, y, 0, label, .{ .fg = pal.subtle, .bg = bg });
    const query = try Doc.single(a, editor.search.?.query());
    var wide: usize = theme.width(query);
    var cut: usize = 0;
    var it = v.unicode.graphemeIterator(query);
    while (wide + 1 > left.width -| x) {
        const g = it.next() orelse break;
        wide -= v.gwidth.gwidth(g.bytes(query), .unicode);
        cut = g.start + g.len;
    }
    x = pal.write(left, y, x, query[cut..], .{ .fg = pal.text, .bg = bg });
    w.showCursor(@min(w.width - 1, x), y);
}

/// One line of a history entry: the line holding the match, scrolled so the
/// match stays visible, with the matched text highlighted.
fn searchMatch(s: *View, a: A, w: v.Window, y: u16, entry: []const u8, query: []const u8, current: bool) !void {
    const pal = s.palette();
    const bg = kit.listRow(pal, w, y, current, pal.overlay_bg);
    const at = std.ascii.findIgnoreCase(entry, query) orelse 0;
    const start = if (mem.findScalarLast(u8, entry[0..at], '\n')) |i| i + 1 else 0;
    const line = try Doc.single(a, entry[start .. mem.findScalarPos(u8, entry, at, '\n') orelse entry.len]);
    var x: u16 = kit.item_x;
    const hit = std.ascii.findIgnoreCase(line, query) orelse line.len;
    const stop = @min(line.len, hit + query.len);
    const room = w.width -| x;
    var cut: usize = 0;
    var wide: usize = theme.width(line[0..hit]);
    if (wide > room / 2) {
        var it = v.unicode.graphemeIterator(line[0..hit]);
        while (wide > room / 3) {
            const g = it.next() orelse break;
            wide -= v.gwidth.gwidth(g.bytes(line[0..hit]), .unicode);
            cut = g.start + g.len;
        }
        x = pal.write(w, y, x, kit.glyph.ellipsis, .{ .fg = pal.muted, .bg = bg });
    }
    x = pal.write(w, y, x, line[cut..hit], .{ .fg = pal.text, .bg = bg });
    x = pal.write(w, y, x, line[hit..stop], .{ .fg = pal.warning, .bg = bg, .bold = true });
    _ = pal.write(w, y, x, line[stop..], .{ .fg = pal.text, .bg = bg });
}

/// Allocate rows upwards from the status line, leaving the last transcript
/// row to the reader. Margins are a property of the remaining viewport.
const Dock = struct {
    top: u16 = 0,
    rows: u16 = 0,
    count: usize = 0,
    unknown: usize = 0,
    inputs: u16 = 0,

    /// Above `edge`, keeping `keep` rows for the transcript and the status row.
    fn layout(edge: u16, view: *const View, queued: usize, keep: u16) Dock {
        var d: Dock = .{ .top = edge, .count = view.hidden_tasks, .unknown = view.hidden_unknown };
        for (view.tasks) |entry| if (entry) |task| {
            d.count += 1;
            d.unknown += @intFromBool(task.state == .unknown);
        };
        const room = edge -| keep;
        // Prefer the editable tail, but keep a task row if both can fit.
        const reserve: u16 = @intFromBool(room >= 2 and d.count != 0);
        d.inputs = @intCast(@min(queued, 3, room - reserve));
        d.rows = @intCast(@min(d.count, view.tasks.len + 1, room - d.inputs));
        d.top -= d.rows + d.inputs;
        return d;
    }
};

fn taskRows(s: *View, a: A, w: v.Window, d: Dock, tick: i64) !void {
    const pal = s.palette();
    const Row = struct { mark: []const u8, id: []const u8, cmd: []const u8, state: []const u8, word: []const u8, label: []const u8, out: []const u8, facts: ?m.task.Progress, color: v.Color };
    const overflow = d.rows != 0 and d.count > @min(d.rows, s.tasks.len);
    const shown = d.rows - @as(u16, @intFromBool(overflow));
    if (overflow) _ = kit.dim(pal, w, d.top + shown, 0, try a.print("+{d}", .{d.count - shown}));
    const rows = try a.alloc(Row, shown);
    var n: u16 = 0;
    // Columns: mark, id, command, state with its clock, archive facts, last output line.
    var widths: [6]u16 = @splat(0);
    for (&s.tasks) |*entry| {
        if (n == shown) break;
        const task = if (entry.*) |*item| item else continue;
        const live = task.state == .running or task.state == .cancel_requested;
        const timed = live and s.status == .working;
        const elapsed = if (timed) @max(0, tick - task.start_ms.?) else 0;
        const label: []const u8 = switch (task.state) {
            .staged => "staged",
            .running => if (timed) "running" else "waiting",
            .ready => "ready",
            .cancel_requested => if (task.cancel_staged) "cancel staged" else "cancel requested",
            .unknown => "unknown",
        };
        const clock = if (task.state == .unknown) "" else if (timed) try a.print(" {s}/{d}s", .{ try duration(a, @intCast(elapsed)), task.timeout_s }) else try a.print(" · timeout {d}s", .{task.timeout_s});
        const row: Row = .{
            .mark = if (task.state == .unknown) kit.glyph.warn else kit.glyph.task,
            .id = try task.id.text(a),
            .cmd = try Doc.single(a, mem.sliceTo(&task.command, 0)),
            .state = try a.print("{s}{s}", .{ label, clock }),
            .word = if (timed) try a.print("{s}{s}", .{ label, clock }) else label,
            .label = label,
            .out = if (live) try Doc.single(a, s.taskTail(task.id)) else "",
            .facts = if (task.archive_pending) null else task.progress,
            .color = switch (task.state) {
                .unknown => pal.@"error",
                .cancel_requested => pal.warning,
                .staged, .ready => pal.subtle,
                .running => pal.focus,
            },
        };
        for ([_][]const u8{ row.mark, row.id, row.cmd, row.state, row.word, row.label }, &widths) |text, *width| width.* = @max(width.*, theme.width(text));
        rows[n] = row;
        n += 1;
    }
    const id_x = widths[0] + 1;
    const cmd_x = id_x + widths[1] + 2;
    const min_cmd = @min(widths[2], 8);
    // Archive facts stay whole before the command gives way below 8 columns.
    // When they still do not fit, a narrow row drops the command and the
    // static timeout, and a cut or failure keeps only its labels; then the
    // busy clock goes.
    var facts_w = try factsWidth(a, rows[0..n], false);
    const narrow = facts_w != 0 and cmd_x + min_cmd + 2 + widths[3] + 2 + facts_w > w.width;
    if (narrow) facts_w = try factsWidth(a, rows[0..n], true);
    const clocked = !narrow or cmd_x + widths[4] + 2 + facts_w <= w.width;
    const state_w = if (!narrow) widths[3] else if (clocked) widths[4] else widths[5];
    const tail_w: u16 = if (facts_w == 0) 0 else facts_w + 2;
    // One layout for every row: all of them stop short of the first row's
    // hint, which archive facts may displace.
    const reserve = if (facts_w == 0) 0 else cmd_x + min_cmd + 2 + state_w + tail_w;
    const right = if (n != 0 and w.width >= 60) kit.hintsRight(pal, w, d.top, &.{"/bg to manage"}, reserve, .default) orelse w.width else w.width;
    const line = theme.strip(w, 0, if (right == w.width) right else right - 2);
    // The command gives way first, down to 8 columns, to keep the state whole.
    const cmd_w = if (narrow) 0 else @max(@min(widths[2], 40, line.width -| (cmd_x + 2 + widths[3] + tail_w)), min_cmd);
    const state_x = if (cmd_w == 0) cmd_x else cmd_x + cmd_w + 2;
    const facts_x = state_x + state_w + 2;
    for (rows[0..n], 0..) |row, i| {
        const y = d.top + @as(u16, @intCast(i));
        _ = pal.write(line, y, 0, row.mark, .{ .fg = row.color });
        _ = pal.write(line, y, id_x, row.id, .{ .fg = pal.subtle });
        if (cmd_w != 0) _ = pal.write(theme.strip(line, 0, cmd_x + cmd_w), y, cmd_x, row.cmd, .{ .fg = pal.text });
        const edge = pal.write(line, y, state_x, if (!narrow) row.state else if (clocked) row.word else row.label, .{ .fg = row.color });
        if (row.facts) |p| _ = pal.write(line, y, facts_x, try archiveText(a, p, narrow), .{ .fg = archiveColor(pal, p) });
        const out_x = @max(edge, state_x + state_w) + 2 + tail_w;
        if (row.out.len != 0 and line.width > edge + 4 + tail_w) _ = kit.dim(pal, line, y, out_x, row.out);
    }
}

fn factsWidth(a: A, rows: anytype, brief: bool) !u16 {
    var width: u16 = 0;
    for (rows) |row| if (row.facts) |p| {
        width = @max(width, theme.width(try archiveText(a, p, brief)));
    };
    return width;
}

fn inputRows(s: *View, a: A, w: v.Window, dock: Dock) !void {
    const pal = s.palette();
    const q = &s.steering;
    const first = q.len - dock.inputs;
    for (q.items[first..q.len], 0..) |*item, i| {
        const y = dock.top + dock.rows + @as(u16, @intCast(i));
        const tail = first + i + 1 == q.len;
        const color = if (q.held) pal.warning else if (tail) pal.focus else pal.subtle;
        const folded = if (i == 0 and first > 0) try a.print("+{d} ", .{first}) else "";
        const prefix = try a.print("{s} {s}{s}#{d}  ", .{ if (tail) kit.glyph.newest else kit.glyph.gutter, if (q.held) "paused " else "queued ", folded, item.id });
        const right = if (tail and w.width >= 48) kit.hintsRight(pal, w, y, &.{"Alt+↑ edit"}, 0, .default) orelse w.width else w.width;
        const line = theme.strip(w, 0, if (right == w.width) right else right - 1);
        const x = pal.write(line, y, 0, prefix, .{ .fg = color, .bold = tail });
        const text = try Doc.single(a, mem.sliceTo(&item.preview, 0));
        _ = pal.write(line, y, x, text, .{ .fg = if (tail) pal.text else pal.subtle });
    }
}

/// The command a running call shows on the status row: up to its first
/// option, at most 40 columns.
fn runningLabel(s: *const View, a: A, b: *const Block) ![]const u8 {
    const line = try command.literal(a, b.cmd);
    const cut = if (mem.find(u8, line, " -")) |i| line[0..i] else line;
    return command.preview(a, cut, b.base, s.home_dir, 40);
}

/// Whether the status row has anything to say. Idle with no feedback, it
/// takes no row.
fn hasStatus(s: *const View, dock: Dock) bool {
    return s.status == .working or s.status == .@"error" or s.status == .blocked or s.retry_at != 0 or
        s.unknown_effects != 0 or s.unknown_bg != 0 or dock.unknown != 0 or s.feedback.items.len != 0 or
        s.hint.items.len != 0 or (dock.inputs == 0 and s.queued != 0) or
        (dock.rows == 0 and dock.count != dock.unknown);
}

fn statusLine(s: *View, a: A, w: v.Window, y: u16, tick: i64, dock: Dock) !void {
    const pal = s.palette();
    const hint = try Doc.single(a, if (s.feedback.items.len != 0) s.feedback.items else s.hint.items);
    var accent = pal.focus;
    var detail: []const u8 = "";
    const unknown_bg = @max(s.unknown_bg, dock.unknown);
    const state: []const u8 = if (unknown_bg != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 46) kit.glyph.warn ++ " unknown /ack-effects" else try a.print(kit.glyph.warn ++ " effects unknown ({d} + bg {d}) · /ack-effects", .{ s.unknown_effects, unknown_bg });
    } else if (s.unknown_effects != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 38) kit.glyph.warn ++ " unknown /ack-effects" else try a.print(kit.glyph.warn ++ " effects unknown ({d}) · /ack-effects", .{s.unknown_effects});
    } else if (s.retry_at != 0) blk: {
        accent = pal.warning;
        break :blk try a.print("{s} retry {d}/{d} in {d}ms ({s})", .{ spinner(tick - s.began), s.retry_n, s.retry_max, @max(0, s.retry_at - tick), try Doc.single(a, s.retry_reason.items) });
    } else if (s.status == .@"error" or s.status == .blocked) blk: {
        accent = pal.@"error";
        break :blk try a.print(kit.glyph.warn ++ " {s} {s}", .{ @tagName(s.status), try Doc.single(a, s.problem.items) });
    } else if (s.status == .working) blk: {
        accent = pal.accent;
        if (s.running) |i| {
            const b = &s.blocks.items[i];
            detail = try a.print(" · {s} · esc to interrupt", .{try duration(a, b.elapsed(tick))});
            break :blk try a.print("{s} {s}", .{ spinner(tick - s.began), try s.runningLabel(a, b) });
        }
        detail = try a.print(" {s} · esc to interrupt", .{try duration(a, @intCast(@max(0, tick - s.began)))});
        break :blk try a.print("{s} working", .{spinner(tick - s.began)});
    } else "";
    const warning = unknown_bg != 0 or s.unknown_effects != 0;
    const left = w;
    const steer = if (s.queued == 0) "" else if (s.steering.held and left.width >= 24) try a.print("steer {d} paused", .{s.queued}) else try a.print("steer {d}", .{s.queued});
    const show_steer = dock.inputs == 0 and steer.len > 0 and left.width >= steer.len + 2 and
        (!warning or left.width >= theme.width(state) + steer.len + 1);
    const reserved: u16 = if (show_steer) @intCast(steer.len + (if (left.width >= theme.width(state) + steer.len + 3) @as(usize, 3) else 1)) else 0;
    const available = left.width - reserved;
    const label = if (available < 3) mem.sliceTo(state, ' ') else state;
    const room = theme.strip(left, 0, available);
    var used = pal.write(room, y, 0, label, .{ .fg = if (s.status == .working and s.retry_at == 0 and !warning) pal.text else accent });
    if (s.status == .working and label.len != 0 and !warning and s.retry_at == 0) _ = pal.write(w, y, 0, spinner(tick - s.began), .{ .fg = accent });
    if (detail.len != 0) used = kit.dim(pal, room, y, used, detail);
    if (show_steer) {
        if (used != 0 and reserved > steer.len + 1) used = kit.separator(pal, left, y, used, .default) else used += @intFromBool(used != 0);
        used = pal.write(left, y, used, steer, .{ .fg = pal.warning });
    }
    const known = dock.count - dock.unknown;
    if (dock.rows == 0 and known != 0 and left.width -| used >= 7) {
        if (used != 0) used = kit.separator(pal, left, y, used, .default);
        used = kit.dim(pal, left, y, used, try a.print("bg {d}", .{known}));
    }
    if (hint.len > 0 and left.width -| used > 3) {
        if (used != 0) used = kit.separator(pal, left, y, used, .default);
        used = pal.write(left, y, used, hint, .{ .fg = pal.focus });
    }
    // The plan while busy, after everything above: errors, retries and
    // pending effects replace the busy state and with it this segment.
    const busy = s.status == .working and s.retry_at == 0 and !warning;
    if (busy and s.todo.items.items.len != 0 and left.width -| used >= 16) {
        used = kit.separator(pal, left, y, used, .default);
        _ = try s.todoSegment(a, left, y, used);
    }
}

/// `todo 3/6 ▸ <current item>`, cut to the window.
fn todoSegment(s: *const View, a: A, w: v.Window, y: u16, x: u16) !u16 {
    const pal = s.palette();
    var stop = kit.dim(pal, w, y, x, try a.print("todo {d}/{d}", .{ s.todo.done(), s.todo.items.items.len }));
    const item = s.todo.current() orelse return stop;
    stop = pal.write(w, y, stop + 1, kit.glyph.task, .{ .fg = pal.focus });
    return pal.write(w, y, stop + 1, try Doc.single(a, item.text), .{ .fg = pal.text });
}

/// The Ctrl+O viewer: the whole session with every cell expanded, between a
/// title bar and a key line like the other full-window views.
pub fn viewer(s: *View, a: A, win: v.Window) !void {
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    win.hideCursor();
    if (win.height < 4 or win.width == 0) {
        s.selection = .{};
        return;
    }
    kit.header(pal, win, 0, "Transcript", &.{});
    kit.rule(pal, win, 1, pal.border, &.{});
    // Expanded until the viewer closes: selection and scrolling between frames
    // must see the rows painted here.
    s.fold = .expanded;
    const body = win.child(.{ .y_off = 2, .height = win.height - 3 });
    if (s.viewer_from == .home) s.home();
    try s.transcript(a, body, s.now());
    if (s.viewer_from == .page_up) {
        s.scroll(-@as(i64, @intCast(s.page_size)));
        pal.canvas(body);
        try s.transcript(a, body, s.now());
    }
    s.viewer_from = .end;
    pal.selection(win, &s.selection, s);
    const y = win.height - 1;
    const where = if (s.hidden_rows == 0) null else kit.hintsRight(pal, win, y, &.{ try a.print("↑ {d}L", .{s.hidden_rows}), "End ↓" }, 2, .default);
    const keys = theme.strip(win, 0, if (where) |right| right - 2 else win.width);
    if (s.feedback.items.len != 0)
        _ = pal.write(keys, y, 0, try Doc.single(a, s.feedback.items), .{ .fg = pal.subtle })
    else {
        const all = [_][]const u8{ "ctrl+t thinking", "y copy", "Esc/q close", "ctrl+p logs" };
        // A narrow footer drops the last hint whole rather than cut it.
        const fit = if (1 + kit.hintWidth(&all) <= keys.width) all.len else all.len - 1;
        _ = kit.hints(pal, keys, y, 1, all[0..fit], .default);
    }
}

/// Lay out the /resume preview for a window `width` wide before it is shown,
/// so its first paint finds the rows ready.
pub fn prepare(s: *View, width: u16) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    s.fold = .expanded;
    _ = try s.measure(ar.allocator(), width - @intFromBool(width >= 4), s.now());
}

/// The /resume preview: the whole transcript expanded, read only, in `win`.
pub fn previewInto(s: *View, a: A, win: v.Window) !void {
    s.fold = .expanded;
    try s.transcript(a, win, s.now());
}

/// Progress follow for main: the end of the transcript, folded as in the main
/// view, repainted live. The caller restores the view as for the viewer.
pub fn followTail(s: *View, a: A, win: v.Window) !void {
    s.fold = .committed;
    s.end();
    try s.transcript(a, win, s.now());
}

/// Paint the live frame bottom-anchored in `win`, the full terminal height:
/// cells not yet committed, the Ctrl+R panel, the status row, the dock, the
/// composer between its rules and the footer. `live_top` is its first row.
pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    s.live_top = win.height;
    s.popup_rows = 0;
    if (win.height == 0 or win.width == 0) return;
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    const tick = s.now();
    const cwd = try s.shortCwd(a);
    const model = try Doc.single(a, s.model);
    const rule = try s.composer(a, win, editor) + 1;
    // The popup sits on the composer's top rule, capped at rows - 6.
    const draft = editor.bytes.items;
    const popup: u16 = if (s.slash.active(draft, editor.search != null)) @min(Popup.rows(draft), win.height -| 6, rule -| 1) else 0;
    const edge = rule - popup;
    s.popup_rows = popup;
    const bare = Dock.layout(edge, s, s.steering.len, 1);
    const with_status = Dock.layout(edge, s, s.steering.len, 2);
    const status = edge >= 2 and (s.hasStatus(bare) or s.hasStatus(with_status));
    const dock = if (status) with_status else bare;
    const status_y: ?u16 = if (status) dock.top - 1 else null;
    // Under six rows the status row outranks the rules, then the footer: it
    // takes the top rule's row, else the bottom rule's, else the footer's.
    const squeezed: ?u16 = if (!status and win.height >= 3 and win.height <= 5 and s.hasStatus(bare))
        (if (win.height == 5) 1 else 2)
    else
        null;
    const above = status_y orelse dock.top;
    const search = Search.layout(editor, above);
    const limit = if (search.top != 0) search.top else above;
    // Leave the first row to the committed transcript.
    const used = if (limit > 1) try s.liveCells(a, win.child(.{ .y_off = 1, .height = limit - 1 }), tick) else 0;
    s.slash.paint(pal, s.lang, win, edge, popup, draft);
    if (dock.rows != 0) {
        s.refreshTails(a, tick);
        try s.taskRows(a, win, dock, tick);
    }
    if (dock.inputs != 0) try s.inputRows(a, win, dock);
    if (search.top != 0) try s.searchPanel(a, win, editor, search);
    if (status_y) |y| if (win.height >= 2) try s.statusLine(a, win, y, tick, dock);
    if (win.height >= 3 and squeezed != win.height - 1) try s.identity(a, win, cwd, model);
    if (squeezed) |y| {
        pal.canvas(win.child(.{ .y_off = y, .height = 1 }));
        try s.statusLine(a, win, y, tick, dock);
    }
    s.live_top = if (win.height < 3) 0 else limit - used;
}

fn testFiles(ptr: *anyopaque, value: m.TurnFiles) void {
    const ui: *View = @ptrCast(@alignCast(ptr));
    ui.receiveFiles(value);
}

test "each Bash call is its own cell: five lines and a fold row when done, a three line tail while running" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var lines: Bytes = .empty;
    for (1..31) |i| try lines.print(a, "row-{d}\n", .{i});
    try ui.update(.{ .tool_call = .{ .call_id = "k", .args = .{ .command = "test" } } });
    try ui.update(.{ .tool_call = .{ .call_id = "j", .args = .{ .command = "true" } } });
    try ui.update(.{ .tool_started = "k" });
    try ui.update(.{ .tool_preview = .{ .id = "k", .text = lines.items, .total = lines.items.len } });
    const w = try testWindow(a, 60, 24);
    // The committed painter; the live area shows the same cells bottom-anchored.
    try ui.transcript(a, w, 0);
    const running = [_][]const u8{ "● Bash(test)", "     row-28", "     row-29", "     row-30", "", "○ Bash(true)" };
    for (running, 0..) |want, y| try t.expectEqualStrings(want, try rowText(a, w, @intCast(y)));
    try ui.update(.{ .tool_summary = .{ .id = "k", .output = lines.items, .code = 0, .failed = false, .bytes = lines.items.len, .ms = 180 } });
    ui.palette().canvas(w);
    try ui.transcript(a, w, 0);
    const done = [_][]const u8{ "● Bash(test)", "  ⎿  row-1", "     row-2", "     row-3", "     row-4", "     row-5", "     … +25 lines (ctrl+o to expand)", "", "○ Bash(true)" };
    for (done, 0..) |want, y| try t.expectEqualStrings(want, try rowText(a, w, @intCast(y)));
    // An expanded call shows all of its lines.
    ui.blocks.items[ui.calls.items[0]].expanded = true;
    try ui.transcript(a, w, 0);
    try t.expectEqual(32, ui.cellRows(ui.calls.items[0]));
}

test "queued calls show the next two and fold the rest into one row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |id| try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    try ui.update(.{ .tool_started = "a" });
    const w = try testWindow(a, 40, 16);
    try ui.render(a, w, &.{});
    const want = [_][]const u8{ "● Bash(a)", "", "○ Bash(b)", "○ Bash(c)", "  +3 queued" };
    // The live area sits on the composer's top rule (row 12).
    for (want, 12 - want.len..) |line, y| try t.expectEqualStrings(line, try rowText(a, w, @intCast(y)));
    try t.expectEqual(12 - want.len, ui.live_top);
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: Bytes = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width); // a terminal never shows the cell under a wide glyph's right half
    }
    return mem.trimEnd(u8, text.items, " ");
}

fn testWindow(a: A, cols: u16, rows: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{
        .screen = screen,
        .width = cols,
        .height = rows,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
}

/// A hard line after soft wraps must stay at the top of the actual Ctrl+O
/// viewport, not just at the same row index within the previous layout.
fn checkViewerAnchor(kind: Kind) !void {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low", .viewer_from = .home };
    defer ui.deinit();
    const wrap = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz";
    _ = try ui.block(.user, wrap, false);
    switch (kind) {
        .thought => _ = try ui.block(.thought, wrap ++ "\nTARGET", false),
        .stop => {
            const i = try ui.block(.stop, "", false);
            ui.blocks.items[i].cmd = try ui.a.dupe(u8, "sleep 1");
        },
        .summary => try ui.appendFiles(.{ .head = @fromBackingInt(2), .files = &.{
            .{ .path = "first", .status = .M, .added = 1, .deleted = 0, .hunks = "@@\n+" ++ wrap },
            .{ .path = "second", .status = .M, .added = 2, .deleted = 0, .hunks = "@@\n+" ++ wrap ++ "\n+TARGET" },
        } }),
        .assistant => try ui.final(.assistant, wrap ++ "\nTARGET", .cancelled),
        else => unreachable,
    }
    _ = try ui.block(.effects, "tail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\ntail\n", false);
    const b = &ui.blocks.items[1];
    try ui.viewer(a, try testWindow(a, 96, 8));
    const marker = kind == .assistant;
    const offset = b.first_row + b.published.height - 2 - @as(usize, @intFromBool(marker));
    ui.scroll(@intCast(offset));
    try t.expectEqual(1, ui.anchor.?.block);
    if (kind == .stop) {
        try t.expect(ui.anchor.?.byte == null);
    } else {
        const prefix = if (kind == .summary) "@@\n+" ++ wrap ++ "\n" else wrap ++ "\n";
        try t.expectEqual(prefix.len, ui.anchor.?.byte);
        if (kind == .summary) try t.expectEqual(1, ui.anchor.?.file);
    }
    for ([_]u16{ 24, 96, 30, 96 }) |cols| {
        const w = try testWindow(a, cols, 8);
        try ui.viewer(a, w);
        const c = ui.cellCtx(a, 0);
        const first = try cells.rows(&ui.blocks.items[0], c);
        const height = try cells.rows(b, c);
        try t.expectEqual(first, b.first_row);
        try t.expectEqual(height, b.published.height);
        try t.expectEqual(first + height - 2 - @as(usize, @intFromBool(marker)), ui.selection.port.top);
        try t.expect(mem.find(u8, try rowText(a, w, 2), if (kind == .stop) "stopped" else "TARGET") != null);
        for (0..height) |j| try t.expectEqual(j, ui.atOffset(b, ui.rowAnchor(b, 1, j)));
        if (kind == .stop) {
            try t.expectEqual(3, height);
            try t.expect(ui.selectionRow(first + 1) == null);
        }
    }
    if (kind == .thought) {
        try t.expect(!b.expanded);
        ui.thinking = false;
        const w = try testWindow(a, 24, 8);
        try ui.viewer(a, w);
        try t.expectEqual(2, b.published.height);
        try t.expectEqual(b.first_row, ui.selection.port.top);
        try t.expect(ui.selectionRow(b.first_row + 1) == null);
        try t.expect(mem.find(u8, try rowText(a, w, 2), "Thought") != null);
        ui.thinking = true;
        try ui.viewer(a, w);
        try t.expect(mem.find(u8, try rowText(a, w, 2), "TARGET") != null);
    } else if (marker) {
        ui.scroll(1);
        try t.expect(ui.anchor.?.byte == null);
        for ([_]u16{ 24, 96 }) |cols| {
            const w = try testWindow(a, cols, 8);
            try ui.viewer(a, w);
            try t.expectEqual(b.first_row + b.lines(), ui.selection.port.top);
            try t.expect(ui.selectionRow(ui.selection.port.top) == null);
            try t.expect(mem.find(u8, try rowText(a, w, 2), "incomplete") != null);
        }
    }
}

test "Ctrl+O resize anchor: expanded thought tracks bytes across the thinking toggle" {
    try checkViewerAnchor(.thought);
}

test "Ctrl+O resize anchor: stop outcome is a synthetic row" {
    try checkViewerAnchor(.stop);
}

test "Ctrl+O resize anchor: summary tracks the second file's hunk bytes" {
    try checkViewerAnchor(.summary);
}

test "Ctrl+O resize anchor: incomplete assistant keeps both text and marker" {
    try checkViewerAnchor(.assistant);
}

fn expectBlank(w: v.Window, y: u16) !void {
    for (0..w.width) |x| {
        const cell = w.readCell(@intCast(x), y).?;
        try std.testing.expectEqual(v.Color.default, cell.style.bg);
        try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        try std.testing.expectEqualStrings("", cell.link.uri);
    }
}

fn expectRule(w: v.Window, y: u16) !void {
    for (0..w.width) |x| try std.testing.expectEqualStrings(kit.glyph.rule, w.readCell(@intCast(x), y).?.char.grapheme);
}

test "user and Bash have independent rails, text and fills; composer can opt into a solid background" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try ui.update(.{ .user = "request" });
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo ok" } } });
    try ui.update(.{ .tool_summary = .{
        .id = "x",
        .output = "ok",
        .code = 0,
        .failed = false,
        .bytes = 2,
        .ms = 1,
    } });
    const w = try testWindow(a, 48, 16);
    var editor: Editor = .{};
    try editor.set(a, "first\nsecond");
    for ([_]theme.Palette{
        theme.palette(.mist).*,
        try theme.parseJson(a,
            \\{"base":"main","colors":{"user_bg":"","user_border":"#986712","user_fg":"","composer_bg":"#123456"}}
        ),
    }) |pal| {
        ui.active.colors = pal;
        ui.palette().canvas(w);
        try ui.transcript(a, w, 0);
        try t.expectEqualStrings("❯ request", try rowText(a, w, 0));
        try t.expectEqual(pal.user_border, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(pal.user_fg, w.readCell(2, 0).?.style.fg);
        try t.expectEqualStrings("o", w.readCell(5, 3).?.char.grapheme);
        try t.expectEqual(pal.subtle, w.readCell(5, 3).?.style.fg);
        for (0..w.width) |i| {
            const x: u16 = @intCast(i);
            try t.expectEqual(pal.user_bg, w.readCell(x, 0).?.style.bg);
            try t.expectEqual(v.Color.default, w.readCell(x, 3).?.style.bg);
        }
        try ui.render(a, w, &editor);
        for (0..w.width) |i| {
            for ([_]u16{ 12, 13 }) |y| try t.expectEqual(pal.composer_bg, w.readCell(@intCast(i), y).?.style.bg);
        }
        try t.expectEqual(pal.text, w.readCell(2, 12).?.style.fg);
        try t.expectEqual(v.Color.default, w.readCell(0, 14).?.style.bg);
        try ui.render(a, w, &.{});
        try t.expectEqual(pal.composer_bg, w.readCell(2, 13).?.style.bg);
    }
}

test "composer shows continuation only with rows above the visible four" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 40, 12);
    var editor: Editor = .{};
    try editor.set(a, "one\ntwo\nthree\nfour\nfive");
    try ui.render(a, w, &editor);
    try t.expectEqualStrings("⋮ two", try rowText(a, w, 6));
    try t.expectEqualStrings("  five", try rowText(a, w, 9));
    _ = try editor.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expectEqualStrings("❯ one", try rowText(a, w, 6));
}

test "composer draws a paste placeholder as its label" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 40, 12);
    var editor: Editor = .{};
    try editor.set(a, "why? ");
    editor.startPaste();
    for (0..120) |_| {
        _ = try editor.press(a, .{ .codepoint = 'x', .text = "log 界" }, true, false, 0);
        _ = try editor.press(a, .{ .codepoint = v.Key.enter }, true, false, 0);
    }
    try editor.endPaste(a);
    _ = try editor.press(a, .{ .codepoint = '!' }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expectEqualStrings("❯ why? [pasted 120 lines]!", try rowText(a, w, 9));
    try t.expectEqual(ui.palette().overlay_bg, w.readCell(7, 9).?.style.bg);
    try t.expectEqual(v.Color.default, w.readCell(25, 9).?.style.bg);
    try t.expect(w.screen.cursor.row == 9 and w.screen.cursor.col == 26);
    _ = try editor.press(a, .{ .codepoint = v.Key.left }, false, false, 0);
    _ = try editor.press(a, .{ .codepoint = v.Key.left }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expectEqual(7, w.screen.cursor.col);
}

test "Ctrl+R panel shows the query, the count and the newest matches above the status line" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    for ([_][]const u8{ "zig build test --summary all", "fix the failing test\nin headless/root.zig", "deploy", "add a regression TEST for the queue edge case" }) |text| try editor.remember(a, text);
    try editor.set(a, "draft");
    const ctrl_r: v.Key = .{ .codepoint = 'r', .mods = .{ .ctrl = true } };
    _ = try editor.press(a, ctrl_r, false, false, 0);
    for ("test") |c| _ = try editor.press(a, .{ .codepoint = c, .text = &.{c} }, false, false, 0);
    _ = try editor.press(a, ctrl_r, false, false, 0);
    const w = try testWindow(a, 56, 16);
    try ui.render(a, w, &editor);
    const rows = [_][]const u8{
        "History search    Ctrl+R/↑ older · ↓ newer · Enter edit",
        kit.glyph.select ++ " fix the failing test",
        "zig build test --summary all",
    };
    // Idle with no feedback has no status row: the panel sits on the rule.
    for (rows, 9..) |want, y| try t.expectEqualStrings(want, mem.trimStart(u8, try rowText(a, w, @intCast(y)), " "));
    const line = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, line, "❯ search: test ") and mem.endsWith(u8, line, " 2/3") and theme.width(line) == 56);
    try t.expect(w.screen.cursor.row == 13 and w.screen.cursor.col == 14);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(55, 10).?.style.bg);
    try t.expectEqual(ui.palette().warning, w.readCell(19, 10).?.style.fg);
    // A long entry scrolls so the match stays in view; no match keeps the draft.
    try editor.remember(a, @as([120]u8, @splat('x')) ++ " test");
    editor.clear(a);
    _ = try editor.press(a, ctrl_r, false, false, 0);
    for ("test") |c| _ = try editor.press(a, .{ .codepoint = c, .text = &.{c} }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 8), "x test"));
    _ = try editor.press(a, .{ .codepoint = 'q', .text = "q" }, false, false, 0);
    try ui.render(a, w, &editor);
    const none = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, none, "❯ search: testq ") and mem.endsWith(u8, none, " no match"));
    try t.expect(mem.startsWith(u8, mem.trimStart(u8, try rowText(a, w, 11), " "), "History search"));
    for (1..9) |height| {
        const short = w.child(.{ .height = @intCast(height) });
        try ui.render(a, short, &editor);
        try t.expect(short.screen.cursor_vis);
    }
}

test "Ctrl+R query, count and no-match state stay visible on short and narrow screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.remember(a, "deploy");
    try editor.set(a, "draft");
    _ = try editor.press(a, .{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false, false, 0);
    _ = try editor.press(a, .{ .codepoint = 'd', .text = "d" }, false, false, 0);
    const screen = try testWindow(a, 80, 5);
    for ([_]u16{ 80, 12 }) |cols| for (1..6) |rows| {
        const w = theme.strip(screen, 0, cols).child(.{ .height = @intCast(rows) });
        try ui.render(a, w, &editor);
        const row = try rowText(a, w, w.screen.cursor.row);
        try t.expect(mem.find(u8, row, "d") != null and mem.find(u8, row, "1/1") != null);
        try t.expect(mem.find(u8, row, "draft") == null);
    };
    _ = try editor.press(a, .{ .codepoint = 'q', .text = "q" }, false, false, 0);
    for ([_]u16{ 80, 12, 10 }) |cols| for (1..6) |rows| {
        const w = theme.strip(screen, 0, cols).child(.{ .height = @intCast(rows) });
        try ui.render(a, w, &editor);
        const row = try rowText(a, w, w.screen.cursor.row);
        try t.expect(mem.find(u8, row, "no match") != null and (cols < 20 or mem.find(u8, row, "dq") != null));
    };
}

test "tiny chrome keeps the input and cursor clear of the footer and the live cells" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try ui.update(.{ .text = "a\nb\nc\nd\ne\nf\ng" });

    const screen = try testWindow(a, 32, 9);
    for (0..32) |i| {
        const cols: u16 = @intCast(32 - i);
        const narrow = theme.strip(screen, 0, cols);
        try ui.render(a, narrow, &editor);
        // A streaming answer taller than its room shows its newest rows under a marker.
        if (cols >= 20) try t.expect(mem.startsWith(u8, mem.trimStart(u8, try rowText(a, narrow, 1), " "), "… "));
        try ui.update(.{ .text = "!" });
        for ([_]u16{ 4, 1, 2, 3, 5, 6, 7, 8, 9 }) |rows| {
            const w = narrow.child(.{ .height = rows });
            try ui.render(a, w, &editor);
            if (rows >= 6) try expectBlank(w, 0);
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            const y: u16 = if (rows < 4) @min(1, rows - 1) else rows - 3;
            const x: u16 = if (cols > 2) 2 else 0;
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis);
            try t.expectEqual(y, w.screen.cursor.row);
            try t.expectEqual(@min(x + 1, cols - 1), w.screen.cursor.col);
            if (cols > 2) try t.expectEqualStrings("❯", w.readCell(0, y).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 2);
            if (rows >= 5) try expectRule(w, y - 1);
        }
    }
}

test "under six rows the status row takes a rule's place, then the footer's" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try ui.update(.{ .status = .{ .working = .{} } });
    const screen = try testWindow(a, 40, 5);
    for ([_]u16{ 3, 4, 5 }) |rows| {
        const w = screen.child(.{ .height = rows });
        try ui.render(a, w, &editor);
        const y: u16 = if (rows < 4) 1 else rows - 3;
        try t.expectEqual(y, w.screen.cursor.row);
        try t.expectEqualStrings("X", w.readCell(2, y).?.char.grapheme);
        const status: u16 = if (rows == 5) 1 else 2;
        try t.expect(mem.find(u8, try rowText(a, w, status), "working") != null);
        if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
        if (rows == 5) try expectRule(w, rows - 2);
    }
}

test "restore marks incomplete answers even when only reasoning survived" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "draft", .status = .incomplete } });
    try t.expect(s.visibleBlock(.assistant).?.incomplete != null);
    try t.expectEqualStrings("draft", s.visibleBlock(.assistant).?.doc.text.items);
    try s.restoreNode(a, .{ .model_turn = .{ .reasoning_summary = "thinking", .status = .incomplete } });
    try t.expect(s.visibleBlock(.assistant).?.incomplete != null);
    try t.expectEqualStrings("", s.visibleBlock(.assistant).?.doc.text.items);
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "answer" } });
    try t.expect(s.visibleBlock(.assistant).?.incomplete == null);
    try t.expectEqualStrings("answer", s.visibleBlock(.assistant).?.doc.text.items);
}

test "restored Bash strips one meter line, retaining output and context rejection" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const output = "before\n[meter printed by Bash]\nafter\n[meter reading]";
    const receipt = "\n[meter ctx=1/? result=exit:0]";
    const old = "\n[meter last_in=10/? file=0/8388608 total_in=10 cached=4 total_out=3 cost=? turn=1 elapsed=0s result=exit:0]";
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ old));
    const diagnostic = "\n[context edit rejected: UnclosedCalls at line 10; assistant@9 expects tool_output #1]";
    const fresh = try m.feedback.formatForModel(a, .{}, .{
        .call_id = "x",
        .head_tail_output = output,
        .exit_code = 0,
    }, "/a\"\n]", .{});
    try s.restoreNode(a, .{ .tool_exec = .{
        .call_id = "x",
        .exit_code = 0,
        .head_tail_output = try mem.concat(a, u8, &.{ fresh, diagnostic }),
    } });
    try t.expectEqualStrings(output ++ diagnostic, s.visibleBlock(.bash).?.doc.text.items);
    try t.expect(try s.copyBash() == null);
    try t.expectEqualStrings(try proto.clipboard(a, output ++ diagnostic), s.pending.items);
    s.pending.clearRetainingCapacity();
    try s.restoreNode(a, .{ .tool_exec = .{
        .call_id = "y",
        .exit_code = 0,
        .head_tail_output = output ++ receipt,
    } });
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ receipt));
    try t.expect(try s.copyBash() == null);
    try t.expectEqualStrings(try proto.clipboard(a, output), s.pending.items);
}

test "switching palettes repaints the canvas and cached Markdown without a resize" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 16, .cols = 64, .x_pixel = 0, .y_pixel = 0 });
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try s.update(.{ .answer = "Text `code`\n```diff\n+add\n-del\n```" });
    const win = vx.window();
    const RGB = [3]u8;
    const cases = [_]struct { theme.Builtin, RGB }{
        .{ .main, .{ 0xe0, 0xde, 0xf4 } },
        .{ .moon, .{ 0xe0, 0xde, 0xf4 } },
        .{ .dawn, .{ 0x57, 0x52, 0x79 } },
        .{ .mist, .{ 0x33, 0x41, 0x55 } },
    };
    for (cases) |case| {
        const name, const fg = case;
        s.active = try theme.load(a, t.io, null, @tagName(name));
        s.palette().canvas(win);
        try s.transcript(a, win, 0);
        const pal = s.palette();
        try t.expectEqualStrings("T", win.readCell(2, 0).?.char.grapheme);
        for ([_]u16{ 2, 4, 63 }) |x| {
            const style = win.readCell(x, 0).?.style;
            try t.expectEqual(v.Color.default, style.bg);
            try t.expectEqual(fg, style.fg.rgb);
        }
        try t.expectEqual(pal.overlay_bg, win.readCell(7, 0).?.style.bg);
        try t.expectEqual(pal.code, win.readCell(7, 0).?.style.fg);
        try t.expectEqual(pal.success, win.readCell(4, 2).?.style.fg);
        try t.expectEqual(pal.@"error", win.readCell(4, 3).?.style.fg);
        try t.expectEqual(pal.diff_add_bg, win.readCell(4, 2).?.style.bg);
        try t.expectEqual(pal.diff_del_bg, win.readCell(4, 3).?.style.bg);
        try t.expectEqual(pal.border, win.readCell(2, 1).?.style.fg);
        try t.expectEqual(v.Color.default, win.readCell(2, 1).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 12).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 14).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 15).?.style.bg);
        for (vx.screen.buf) |cell| try t.expect(cell.style.fg == .rgb);
    }
    s.active.colors = try theme.parseJson(a,
        \\{"base":"mist","colors":{"code":"#112233","overlay_bg":"","error":"#654321"}}
    );
    try s.transcript(a, win, 0);
    try t.expectEqual(RGB{ 0x11, 0x22, 0x33 }, win.readCell(7, 0).?.style.fg.rgb);
    try t.expectEqual(v.Color.default, win.readCell(7, 0).?.style.bg);
    try t.expectEqual(RGB{ 0x65, 0x43, 0x21 }, win.readCell(4, 3).?.style.fg.rgb);
}

test "sealed cards and both partial captions survive live rollback and replay" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "x", .args = .{ .command = "never" } }, .{ .call_id = "y", .args = .{ .command = "also never" } } };
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    for ([_]bool{ false, true }) |resumed| {
        ui.clearHistory();
        if (resumed) {
            try ui.restoreNode(a, .{ .model_turn = .{
                .status = .incomplete,
                .assistant_text = "draft",
                .reasoning_summary = "why",
                .tool_calls = &calls,
            } });
        } else {
            try ui.update(.{ .status = .{ .working = .{} } });
            try ui.update(.{ .tool_call = calls[1] }); // first preview missing
            try ui.update(.{ .text = "dr" });
            try ui.update(.{ .reasoning = "wh" });
            try ui.update(.{ .turn_incomplete = .{
                .text = "draft",
                .reasoning = "why",
                .calls = &calls,
                .reason = "drop",
            } });
            try ui.update(.{ .status = .{ .@"error" = .{ .msg = "drop" } } });
        }
        try t.expectEqual(4, ui.blocks.items.len);
        const thought = ui.visibleBlock(.thought).?;
        const answer = ui.visibleBlock(.assistant).?;
        try t.expect(thought.incomplete != null and answer.incomplete != null and !thought.staged and !answer.staged);
        try t.expectEqualStrings("why", thought.doc.text.items);
        try t.expectEqualStrings("draft", answer.doc.text.items);
        try t.expectEqual(2, ui.calls.items.len);
        for (calls, 0..) |call, i| {
            const b = ui.callAt(i);
            try t.expectEqualStrings(call.call_id, b.id);
            try t.expect(b.state == .not_started and !b.staged and !b.expanded);
        }
        const w = try testWindow(a, 80, 12);
        try ui.transcript(a, w, 0);
        for ([_]u16{ 0, 3 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), m.feedback.incomplete(.@"error")) != null);
        try t.expectEqualStrings("○ Bash(never)", try rowText(a, w, 5));
        try t.expectEqualStrings("  ⎿  not started", try rowText(a, w, 6));
        try t.expectEqualStrings("○ Bash(also never)", try rowText(a, w, 8));
        try t.expectEqual(10, ui.selection.port.total);
        try t.expectEqual(ui.palette().muted, w.readCell(0, 5).?.style.fg);
        try ui.logRow(a, w, 10, 0, .{}, .{});
        const row = try rowText(a, w, 10);
        try t.expect(mem.find(u8, row, "NOT STARTED") != null);
        try t.expect(mem.find(u8, row, "0ms") == null and mem.find(u8, row, "0 B") == null);
        // Neither a second partial nor a later real execution owns the original card.
        try ui.update(.{ .tool_call = calls[0] });
        try t.expectEqual(3, ui.calls.items.len);
        try t.expectEqual(m.CallState.not_started, ui.callAt(0).state);
    }
}

test "incomplete output stays visible on the command and in logs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo" } } });
    try ui.restoreNode(a, .{ .tool_exec = .{
        .call_id = "x",
        .exit_code = 0,
        .log_incomplete = true,
        .spill_path = "out.log",
    } });
    for ([_]u16{ 80, 36 }) |width| {
        const w = try testWindow(a, width, 6);
        try ui.transcript(a, w, 0);
        try ui.logRow(a, w, 5, 0, .{}, .{});
        for ([_]u16{ 1, 5 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), "incomplete") != null);
    }
}

test "warning rails wrap the entire narrow body and idle preserves the interruption" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = ui.palette();
    for ([_]Kind{ .effects, .interruption }) |kind| {
        ui.clearHistory();
        const text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        _ = try ui.block(kind, text, false);
        // Effects: ▲ then text at column 2. Interruption: ⎿ then text at column 5.
        const glyph: []const u8, const gx: u16, const tx: u16, const fg = if (kind == .effects)
            .{ "▲", 0, 2, pal.@"error" }
        else
            .{ "⎿", 2, 5, pal.muted };
        for ([_]u16{ 7, 11, 20 }) |width| {
            const w = try testWindow(a, width, 40);
            try ui.transcript(a, w, 0);
            try t.expectEqual(.prose, ui.blocks.items[0].doc.mode);
            var visible: Bytes = .empty;
            for (0..ui.blocks.items[0].lines()) |i| {
                const y: u16 = @intCast(i);
                try t.expectEqualStrings(if (i == 0) glyph else " ", w.readCell(gx, y).?.char.grapheme);
                try t.expectEqual(fg, w.readCell(tx, y).?.style.fg);
                try t.expectEqual(v.Color.default, w.readCell(width - 1, y).?.style.bg);
                try visible.appendSlice(a, try rowText(a, theme.strip(w, tx, width - tx), y));
            }

            try t.expectEqualStrings(text, visible.items);
        }
    }
    ui.clearHistory();
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .interrupted = .{ .action = .cancel, .calls = &.{} } });
    try ui.update(.{ .status = .idle });
    try t.expectEqual(.interruption, ui.blocks.items[0].kind);
    try t.expect(mem.find(u8, ui.hint.items, m.feedback.workspace) != null);
}

test "done projects exit counts into the turn summary without rewriting the wire status" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const w = try testWindow(a, 80, 8);
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .tool_summary = .{
        .id = "x",
        .output = "",
        .code = 1,
        .failed = true,
        .bytes = 0,
        .ms = 7,
    } });
    var msg = "Bash: 1 call · 1 failed · 0 timed out · 0 cancelled".*;
    try ui.update(.{ .status = .{ .done = .{ .msg = &msg } } });
    try t.expectEqualStrings(try proto.status(a, .{ .done = .{ .msg = &msg } }), ui.state_record.items);
    @memset(&msg, 'x');
    try ui.render(a, w, &.{});
    const last = struct {
        fn text(s: *const View) []const u8 {
            const b = &s.blocks.items[s.blocks.items.len - 1];
            return if (b.kind == .summary) b.doc.text.items else "";
        }
    }.text;
    try t.expect(mem.endsWith(u8, last(&ui), " · 1 exit≠0"));
    try t.expect(mem.find(u8, try rowText(a, w, 2), "1 exit≠0") != null);
    try t.expectEqual(ui.palette().muted, w.readCell(2, 2).?.style.fg);
    try ui.update(.{ .user = "new" });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .status = .{ .done = .{} } });
    try t.expect(mem.find(u8, last(&ui), "exit") == null);

    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    try ui.update(.{ .status = .idle });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    ui.clearHistory();
    try t.expectEqual(0, ui.done_msg.items.len);
}

test "clock boundaries and steering fallback stay on the status row without input rows" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{
        .a = a,
        .io = t.io,
        .host = "local",
        .model = "m",
        .effort = "low",
        .queued = 2,
        .status = .working,
    };
    const w = try testWindow(a, 108, 9);
    for ([_]u64{ 999, 59000, 60000, 1408000, 3599999, 3900000 }, [_][]const u8{ "0s", "59s", "1m00s", "23m28s", "59m59s", "1h05m" }) |tick, expected| {
        ui.palette().canvas(w);
        try ui.statusLine(a, w, 4, @intCast(tick), .{});
        try t.expect(mem.find(u8, try rowText(a, w, 4), try a.print("working {s} · esc to interrupt · steer 2", .{expected})) != null);
    }
}

test "footer: model, effort, place and context; narrow widths drop the place, effort, model, then the count" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high" };
    try ui.update(.{ .cwd = "/repo" });
    try put(a, &ui.branch, "topic");
    const screen = try testWindow(a, 120, 9);
    try ui.update(.{ .budget = .{ .capacity = 922000, .last_in = 150200 } });
    const cases = [_]struct { u16, []const u8 }{
        .{ 120, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16% · 150.2k/922k" },
        .{ 100, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16% · 150.2k/922k" },
        .{ 99, "◆ Hanu  fixture · high · /repo (topic) · ctx ~16%" },
        .{ 40, "◆ Hanu  fixture · high · ctx ~16%" },
        .{ 31, "◆ Hanu  fixture · ctx ~16%" },
        .{ 20, "◆ Hanu  ctx ~16%" },
        .{ 12, "◆ ctx ~16%" },
    };
    for (cases) |case| {
        const cols, const want = case;
        const w = theme.strip(screen, 0, cols);
        try ui.render(a, w, &.{});
        try t.expectEqualStrings(want, try rowText(a, w, 8));
        try t.expectEqual(ui.palette().accent, w.readCell(0, 8).?.style.fg);
        for ([_][]const u8{ "━", "─", "cache", "Σ", "^P", "^O" }) |bad| try t.expect(mem.find(u8, try rowText(a, w, 8), bad) == null);
    }
    // Unknown capacity keeps the token count; no count at all is a dash.
    try ui.update(.{ .budget = .{ .last_in = 150200 } });
    try ui.render(a, screen, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, screen, 8), " · ctx 150.2k/?"));
    try ui.update(.{ .budget = .{} });
    try ui.render(a, screen, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, screen, 8), " · ctx —/?"));
    try ui.update(.{ .budget = .{ .capacity = 922000 } });
    try ui.render(a, screen, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, screen, 8), " · ctx —/922k"));
    ui.role = .advisor;
    try ui.render(a, screen, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, screen, 8), "◆ Hanu Advisor  fixture"));
}

test "footer: the soft budget and a large file tint only the context, never the rest" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high" };
    const w = try testWindow(a, 120, 9);
    const pal = ui.palette();
    for ([_]u64{ 0, 44, 43, 30 }, [_]bool{ false, false, true, true }) |soft, warn| {
        try ui.update(.{ .budget = .{ .capacity = 100, .last_in = 43, .soft_budget = soft } });
        try ui.render(a, w, &.{});
        const line = try rowText(a, w, 8);
        const at = theme.width(line[0..mem.find(u8, line, "ctx ~43% · 43/100").?]);
        try t.expectEqual(if (warn) pal.warning else pal.subtle, w.readCell(at, 8).?.style.fg);
        try t.expectEqual(pal.subtle, w.readCell(8, 8).?.style.fg); // the model
    }
    const threshold = 6 * 1024 * 1024;
    var b = (m.Budget{ .capacity = 100, .soft_budget = 43 }).measured(.{ .input = 43, .output = 6 });
    for ([_]bool{ false, true }) |stale| {
        b.last_stale = stale;
        for ([_]usize{ 123, threshold - 1, threshold }) |size| {
            b.file.bytes = size;
            try ui.update(.{ .budget = b });
            try ui.render(a, w, &.{});
            const line = try rowText(a, w, 8);
            try t.expectEqual(!stale and size < threshold, mem.find(u8, line, "ctx ~43% · 43/100") != null);
            try t.expectEqual(stale, mem.find(u8, line, "edited · file ") != null);
            if (stale and size == 123) try t.expect(mem.endsWith(u8, line, " · edited · file 123 B/8 MiB"));
            if (size == threshold) try t.expect(mem.endsWith(u8, line, "file 6.0/8 MiB"));
            if (mem.find(u8, line, "file ")) |at| {
                try t.expectEqual(if (size == threshold) pal.warning else pal.subtle, w.readCell(theme.width(line[0..at]), 8).?.style.fg);
            }
        }
    }
}

test "header cell: the chick and three lines, one line when narrow" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high", .version = "1d1fc56" };
    try ui.update(.{ .cwd = "/repo" });
    try put(a, &ui.branch, "topic");
    _ = try ui.block(.header, "", false);
    const pal = ui.palette();
    const w = try testWindow(a, 108, 8);
    try ui.transcript(a, w, 0);
    for ([_][]const u8{ "Hanu 1d1fc56", "fixture · high effort", "/repo (topic)" }, 0..) |want, y| {
        try t.expectEqualStrings(want, try rowText(a, theme.strip(w, 13, 95), @intCast(y)));
    }
    try t.expect(w.readCell(13, 0).?.style.bold);
    try t.expectEqual(pal.muted, w.readCell(18, 0).?.style.fg);
    // The chick keeps a two-column margin from the left edge.
    for (0..3) |y| for (0..2) |x| {
        const g = w.readCell(@intCast(x), @intCast(y)).?.char.grapheme;
        try t.expect(g.len == 0 or mem.eql(u8, g, " "));
    };
    // Every chick pixel uses a palette role; nothing paints a background of its own.
    var painted: usize = 0;
    for (0..3) |y| for (2..10) |x| {
        const cell = w.readCell(@intCast(x), @intCast(y)).?;
        if (mem.eql(u8, cell.char.grapheme, " ") or cell.char.grapheme.len == 0) continue;
        painted += 1;
        for ([_]v.Color{ cell.style.fg, cell.style.bg }) |c| {
            try t.expect(c == .default or std.meta.eql(c, pal.accent) or std.meta.eql(c, pal.warning) or std.meta.eql(c, pal.focus));
        }
    };
    try t.expect(painted >= 16);
    try t.expectEqualStrings("", try rowText(a, w, 3));
    const narrow = try testWindow(a, 39, 4);
    try ui.transcript(a, narrow, 0);
    try t.expectEqualStrings("◆ Hanu  fixture · high · /repo (topic)", try rowText(a, narrow, 0));
    try t.expectEqualStrings("", try rowText(a, narrow, 1));
    ui.role = .advisor;
    try ui.transcript(a, w, 0);
    try t.expect(mem.startsWith(u8, try rowText(a, theme.strip(w, 13, 95), 0), "Hanu Advisor 1d1fc56"));
}

test "cells: ❯ user bar, ◆ answer without a caption, ◇ folded thought and a dim turn summary" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = ui.palette();
    try ui.update(.{ .user = "list the files" });
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .reasoning_done = "why" });
    try ui.update(.{ .answer = "done." });
    try ui.update(.{ .budget = .{ .last_in = 1800, .last_out = 126 } });
    try ui.update(.{ .status = .{ .done = .{} } });
    const w = try testWindow(a, 60, 12);
    try ui.transcript(a, w, 0);
    try t.expectEqualStrings("❯ list the files", try rowText(a, w, 0));
    try t.expectEqual(pal.user_bg, w.readCell(59, 0).?.style.bg);
    try t.expectEqualStrings("◇ Thought · 3 B (ctrl+o)", try rowText(a, w, 2));
    try t.expectEqual(pal.muted, w.readCell(0, 2).?.style.fg);
    try t.expectEqualStrings("◆ done.", try rowText(a, w, 4));
    try t.expectEqual(pal.accent, w.readCell(0, 4).?.style.fg);
    const summary = try rowText(a, w, 6);
    try t.expect(mem.startsWith(u8, summary, "  ") and mem.endsWith(u8, summary, " · ↑ 1.8k ↓ 126"));
    try t.expectEqual(pal.muted, w.readCell(2, 6).?.style.fg);
    for (ui.blocks.items) |*b| if (b.kind == .thought) {
        b.expanded = true;
    };
    pal.canvas(w);
    try ui.transcript(a, w, 0);

    try t.expectEqualStrings("◇ Thought", try rowText(a, w, 2));
    try t.expectEqualStrings("  │ why", try rowText(a, w, 3));
}

test "status row: busy shows the running command or working, idle with no feedback takes no row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 80, 9);
    var editor: Editor = .{};
    try ui.render(a, w, &editor);
    try expectRule(w, 5); // the rule sits right under the transcript
    try t.expectEqualStrings("❯ Message Hanu…", try rowText(a, w, 6));
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.render(a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), "working 0s · esc to interrupt"));
    try t.expectEqualStrings("❯ Queue another message…", try rowText(a, w, 6));
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "zig build test --summary all" } } });
    try ui.update(.{ .tool_started = "x" });
    try ui.render(a, w, &editor);
    const row = try rowText(a, w, 4);
    try t.expect(mem.find(u8, row, " zig build test · ") != null and mem.endsWith(u8, row, " · esc to interrupt"));
    for ([_][]const u8{ "^O", "^P", "/context", "↑", "End" }) |bad| try t.expect(mem.find(u8, row, bad) == null);
    try ui.update(.{ .status = .{ .done = .{} } });
    try ui.update(.{ .status = .idle });
    try ui.render(a, w, &editor);
    try expectRule(w, 5);
    try ui.showFeedback("copied 3 chars");
    try ui.render(a, w, &editor);
    try t.expect(mem.find(u8, try rowText(a, w, 4), "copied 3 chars") != null);
}

test "status row: a plan adds todo n/m and the current item while busy; errors, retries and effects win" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.todo.deinit(a);
    const w = try testWindow(a, 100, 9);
    var editor: Editor = .{};
    try ui.setTodo("- [x] read the old exporter\n- [>] write exporter tests\n- [ ] implement\n", 0);
    // Idle: no status row, no plan.
    try ui.render(a, w, &editor);
    try expectRule(w, 5);
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "zig build test" } } });
    try ui.update(.{ .tool_started = "x" });
    try ui.render(a, w, &editor);
    const row = try rowText(a, w, 4);
    try t.expect(mem.endsWith(u8, row, " · esc to interrupt · todo 1/3 ▸ write exporter tests"));
    const at: u16 = @intCast(theme.width(row) - theme.width("write exporter tests"));
    try t.expectEqual(ui.palette().text, w.readCell(at, 4).?.style.fg);
    try t.expectEqual(ui.palette().focus, w.readCell(at - 2, 4).?.style.fg);
    // Cut to the width, never onto a second row.
    const narrow = theme.strip(w, 0, 58);
    try ui.render(a, narrow, &editor);
    const cut = try rowText(a, narrow, 4);
    try t.expect(mem.find(u8, cut, "todo 1/3 ▸ w") != null and mem.endsWith(u8, cut, "…") and theme.width(cut) == 58);
    // No current item: the count alone.
    try ui.setTodo("- [x] a\n- [x] b\n", 0);
    try ui.render(a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " · todo 2/2"));
    // Retries, errors and pending effects replace it.
    ui.retry_at = 1;
    try ui.render(a, w, &editor);
    try t.expect(mem.find(u8, try rowText(a, w, 4), "todo") == null);
    ui.retry_at = 0;
    ui.unknown_effects = 1;
    try ui.render(a, w, &editor);
    try t.expect(mem.find(u8, try rowText(a, w, 4), "todo") == null);
    ui.unknown_effects = 0;
    try ui.update(.{ .status = .{ .@"error" = .{ .msg = "boom" } } });
    try ui.render(a, w, &editor);
    try t.expect(mem.find(u8, try rowText(a, w, 4), "todo") == null);
}

test "edit divider wraps facts and uses the warning color for each kind of changed history" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const screen = try testWindow(a, 120, 16);
    for ([_]m.EditSummary{ .{}, .{ .users_removed = 1 }, .{ .users_added = 1 }, .{ .tools_altered = 1 } }, 0..) |change, i| {
        var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
        var edit = change;
        edit.before_bytes = 456;
        edit.after_bytes = 87;
        edit.before_rows = 8;
        edit.after_rows = 3;
        edit.after_notes = 1;
        try ui.update(.{ .context_edited = edit });
        for ([_]u16{ 120, 31 }) |width| {
            const w = theme.strip(screen, 0, width);
            ui.palette().canvas(w);
            try ui.transcript(a, w, 0);
            var text: Bytes = .empty;
            for (0..ui.blocks.items[0].lines()) |y| {
                const line = try rowText(a, w, @intCast(y));
                var it = v.unicode.graphemeIterator(line);
                while (it.next()) |g| {
                    if (mem.eql(u8, g.bytes(line), "─") or mem.eql(u8, g.bytes(line), " ")) continue;
                    try t.expectEqual(if (i == 0) ui.palette().muted else ui.palette().warning, w.readCell(theme.width(line[0..g.start]), @intCast(y)).?.style.fg);
                    try text.appendSlice(a, g.bytes(line));
                }
            }
            try t.expectEqual(i != 0, mem.find(u8, text.items, "check/context") != null);
            try t.expect(mem.find(u8, text.items, "contextedited·bytes456→87·rows8→3·notes1") != null);
            if (i != 0) try t.expect(mem.find(u8, text.items, ([_][]const u8{ "usersremoved1", "added1", "toolsaltered1" })[i - 1]) != null);
        }
    }
}

test "working and retry breathe one cell per frame and static states do not animate" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 110, 8);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const expected = [_][]const u8{ "◇", "◈", "◆", "◈", "◇" };
    try ui.update(.{ .status = .{ .working = .{} } });
    for ([_]bool{ false, true }) |retry| {
        if (retry) try ui.update(.{ .retrying = .{
            .epoch = .initial,
            .attempt = 2,
            .max_attempts = 3,
            .wait_ms = 5000,
            .reason = "drop",
        } });
        for (expected, 0..) |glyph, i| {
            const elapsed: i64 = @intCast(i * frame_ms);
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 6, ui.began + elapsed, .{});
            const icon = w.readCell(0, 6).?;
            try t.expectEqualStrings(glyph, icon.char.grapheme);
            try t.expectEqual(1, icon.char.width);
            try t.expectEqual(1, theme.width(glyph));
            try t.expectEqual(if (retry) ui.palette().warning else ui.palette().accent, icon.style.fg);
            const label = if (retry) " retry 2/3 in " else try a.print(" working {d}s", .{@divFloor(elapsed, 1000)});
            try t.expect(mem.startsWith(u8, try rowText(a, w, 6), try a.print("{s}{s}", .{ glyph, label })));
        }
    }
    for ([_]m.ProgramStatus{ .idle, .{ .done = .{} }, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }, [_][]const u8{ "", "", "▲ blocked", "▲ error" }) |state, label| {
        try ui.update(.{ .status = state });
        for ([_]i64{ 0, frame_ms, 1900 }) |tick| {
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 6, ui.began + tick, .{});
            const row = try rowText(a, w, 6);
            try t.expect(if (label.len == 0) row.len == 0 else mem.startsWith(u8, row, label));
        }
    }
}

test "selection restores soft wraps and hard breaks, never rails, Markdown markup or Bash frames" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const prompt = "one   two   three   four   five\n\nnext";
    const body = "http://example.test/a/very/long/path\n│ literal";
    try ui.update(.{ .user = "Start" });
    try ui.update(.{ .user = prompt });
    try ui.update(.{ .reasoning = "thinking" });
    ui.toggle(.thought);
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "echo hi" } } });
    try ui.update(.{ .tool_summary = .{
        .id = "a",
        .output = body,
        .code = 0,
        .failed = false,
        .bytes = body.len,
        .ms = 1,
    } });
    ui.toggle(.bash);
    try ui.update(.{ .answer = "## A heading\nalpha   **change** and [label](./foo) beta\n```zig\n  abcdefghijklmnopqrstuvwxyz\n```" });
    for ([_]u16{ 16, 20, 28, 45 }) |width| {
        const win = try testWindow(a, width, 80);
        try ui.transcript(a, win, 0);
        const span: Selection.Range = .{ .focus = .{ .row = 0, .col = 0 }, .anchor = .{ .row = ui.selection.port.total - 1, .col = width - 1 } };
        const result = try span.extract(a, &ui);
        try t.expectEqualStrings("Start\n" ++ prompt ++ "\nthinking\necho hi\n" ++ body ++ "\nA heading\nalpha   change and label beta\n  abcdefghijklmnopqrstuvwxyz", result.items);
    }
}

test "invalid links keep heading and quote colors; explicit Chinese punctuation stays in the URI" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 70, 10);
    const url = "https://example.test/docs";
    try ui.update(.{ .answer = "# [x](unsupported:x)\n> [y](unsupported:y)\n[z](" ++ url ++ "。) " ++ url ++ "。，；：！？）】》」" });
    try ui.transcript(a, w, 0);
    const h = w.readCell(2, 0).?;
    const q = w.readCell(4, 1).?;
    try t.expect(h.style.bold and q.style.italic and h.style.ul_style == .off and q.style.ul_style == .off);
    try t.expectEqual(ui.palette().accent, h.style.fg);
    try t.expectEqual(ui.palette().subtle, q.style.fg);
    try t.expectEqualStrings(url ++ "%E3%80%82", w.readCell(2, 2).?.link.uri);
    try t.expectEqualStrings(url, w.readCell(4, 2).?.link.uri);
    try t.expectEqual(ui.palette().link, w.readCell(2, 2).?.style.fg);
    try t.expectEqual(.single, w.readCell(2, 2).?.style.ul_style);
}

test "only intact hc envelopes get a label; projected paths and full URL stay aligned" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    const url = "https://example.org/very/long/absolute/path/with/many/segments/index.html";
    const body = "See /var/data/a/really/long/directory/name/and/even/more/segments/a1/brief.md\n" ++ url;
    const request = "<hc from=\"t86\">" ++ body ++ "</hc>";
    try ui.update(.{ .user = request });
    try ui.update(.{ .user = "literal " ++ request });
    try ui.update(.{ .user = request ++ " trailing" });
    try ui.update(.{ .user = "<hc from=\"a\">x</hc><hc from=\"b\">y</hc>" });
    const win = try testWindow(a, 108, 23);
    try ui.transcript(a, win, 0);
    try t.expectEqualStrings(request, ui.blocks.items[0].original_user.?);
    for (ui.blocks.items[1..]) |b| try t.expect(b.original_user == null);
    try t.expectEqualStrings("❯ hc:t86  See …/a1/brief.md", try rowText(a, win, 0));
    try t.expectEqualStrings(url, win.readCell(2, 1).?.link.uri);
    const span: Selection.Range = .{ .anchor = .{ .row = 0, .col = 14 }, .focus = .{ .row = 0, .col = 26 } };
    try t.expectEqualStrings("…/a1/brief.md", (try span.extract(a, &ui)).items);
}

test "tail edge drag copies identical cells across intermediate frames, hard and running" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const win = try testWindow(a, 40, 3);
    for ([_]bool{ false, true }) |hard| for ([_]bool{ false, true }) |paint| {
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
        const text = "1\n2\n3\n4\n5\n6\n7\n8";
        try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "cmd" } } });
        try ui.update(.{ .tool_started = "x" });
        if (hard) try ui.update(.{ .tool_summary = .{
            .id = "x",
            .output = text,
            .code = null,
            .timed_out = true,
            .failed = true,
            .ms = 1,
            .bytes = text.len,
        } }) else try ui.update(.{ .tool_preview = .{
            .id = "x",
            .text = text,
            .total = text.len,
        } });
        try ui.transcript(a, win, 0);
        _ = try ui.mouse(.{ .row = 1, .col = 5, .kind = .press, .button = .left });
        _ = try ui.mouse(.{ .row = 0, .col = 5, .kind = .drag, .button = .left });
        if (paint) try ui.transcript(a, win, 1000);
        _ = try ui.mouse(.{ .row = 0, .col = 5, .kind = .release, .button = .left });
        // The drag at the top edge scrolls back one row first.
        try t.expectEqualStrings(try proto.clipboard(a, if (hard) "5\n6\n7" else "cmd\n6\n7"), ui.pending.items);
    };
}

test "durable status survives feedback, narrow states, raw TAB cursor and core digits" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 90, 11);
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .retrying = .{
        .epoch = .initial,
        .attempt = 2,
        .max_attempts = 5,
        .wait_ms = 1000,
        .reason = "transient",
    } });
    try ui.note("auto-retry on");
    ui.queued = 4;
    try ui.statusLine(a, theme.strip(w, 0, 24), 6, ui.began, .{});
    const row = try rowText(a, w, 6);
    try t.expect(mem.find(u8, row, "retry") != null and mem.endsWith(u8, row, "steer 4"));
    try ui.showFeedback("copied 2 chars");
    try ui.update(.{ .tool_summary = .{
        .id = "a",
        .output = "",
        .code = null,
        .failed = true,
        .bytes = 0,
        .ms = 0,
    } });
    try ui.update(.{ .status = .{ .done = .{} } });
    try t.expectEqual(0, ui.feedback.items.len);
    try ui.showFeedback("copied 3 chars");
    try ui.render(a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "copied 3 chars") != null);
    try t.expect(mem.endsWith(u8, ui.blocks.items[ui.blocks.items.len - 1].doc.text.items, " · 1 no exit"));

    try ui.update(.{ .status = .{ .@"error" = .{ .msg = "lost" } } });
    try ui.note("theme: mist");
    try ui.render(a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "error lost") != null);
    var ed: Editor = .{};
    try ed.remember(a, "a\tb");
    _ = try ed.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try ui.render(a, w, &ed);
    try t.expectEqual(8, w.screen.cursor.col);
    ui.budget = .{ .last_in = 150200, .capacity = 922000 };
    const narrow = theme.strip(w, 0, 12);
    try ui.render(a, narrow, &.{});
    try t.expectEqualStrings("◆ ctx ~16%", try rowText(a, narrow, 10));

    ui.budget.last_stale = true;
    ui.budget.file.bytes = 123;
    try ui.render(a, theme.strip(w, 0, 16), &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 10), "123 B/8 MiB") != null);
}

test "sparse live starts and sealed replay agree on command, alert ordinal and last result" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "first" } }, .{ .call_id = "b", .args = .{ .command = "second" } } };
    const w = try testWindow(a, 80, 9);
    for ([_][]const usize{ &.{1}, &.{ 1, 0 }, &.{}, &.{} }, 0..) |ready, case| {
        // Each call its own cell, as the Ctrl+O view shows them.
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low", .fold = .expanded };
        if (case == 3) try ui.restoreNode(a, .{ .model_turn = .{ .tool_calls = &calls } });
        for (ready) |i| try ui.update(.{ .tool_call = calls[i] });
        for (calls, 0..) |call, i| {
            if (case != 3) {
                try ui.update(.{ .tool_call = call });
                try ui.update(.{ .tool_started = call.call_id });
            }
            try ui.restoreNode(a, .{ .tool_exec = .{
                .call_id = call.call_id,
                .exit_code = if (i == 0) 0 else 7,
                .head_tail_output = if (i == 0) "A" else "B",
            } });
        }
        try ui.transcript(a, w, 0);
        try t.expectEqualStrings("● Bash(first)", try rowText(a, w, 0));
        try t.expectEqualStrings("● Bash(second)", try rowText(a, w, 3));
        try t.expectEqualStrings("  ⎿  exit 7", try rowText(a, w, 4));
        try t.expectEqualStrings("     B", try rowText(a, w, 5));
        try t.expect(try ui.copyBash() == null);
        try t.expectEqualStrings(try proto.clipboard(a, "B"), ui.pending.items);
    }
}

test "one visible row excludes a call below it and narrow labels keep their facts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .user = "request" });
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "first" } } });
    try ui.update(.{ .user = "next" });
    const w = try testWindow(a, 16, 6);
    ui.home();
    ui.scroll(1);
    try ui.transcript(a, w.child(.{ .height = 1 }), 0);
    try t.expect(ui.visibleCall() == null);
    ui.end();
    try ui.transcript(a, w, 0);
    try t.expectEqualStrings("○ Bash(first)", try rowText(a, w, 2));
    ui.blocks.items[1].state = .not_started;
    ui.palette().canvas(w);
    try ui.transcript(a, w, 0);
    try t.expectEqualStrings("  ⎿  not started", try rowText(a, w, 3));
    ui.blocks.items[1].state = .ok;
    ui.blocks.items[1].log_incomplete = true;
    try ui.logRow(a, w, 5, 0, .{}, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 5), "!OK") != null);
}

test "a log line is painted by its level: warning, error, or muted" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = ui.palette();
    const Case = struct { level: std.log.Level, text: []const u8, fg: v.Color };
    for ([_]Case{
        .{ .level = .warn, .text = "warning: API unconfirmed; assuming Responses", .fg = pal.warning },
        .{ .level = .err, .text = "error: background shutdown: Canceled", .fg = pal.@"error" },
        .{ .level = .info, .text = "info: fixture", .fg = pal.muted },
    }) |case| {
        ui.clearHistory();
        try ui.logLine(.{ .level = case.level, .text = case.text });
        const w = try testWindow(a, 80, 4);
        try ui.transcript(a, w, 0);
        try t.expectEqualStrings("▲", w.readCell(0, 0).?.char.grapheme);
        try t.expectEqual(case.fg, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(case.fg, w.readCell(2, 0).?.style.fg);
        try t.expectEqualStrings(case.text, mem.trimEnd(u8, try rowText(a, theme.strip(w, 2, 78), 0), " "));
    }
}

test "usage rows own their names until history is cleared or the view closes" {
    const t = std.testing;
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var name = "first".*;
    const node: m.EventNode = .{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .model_turn = .{ .model = &name } } };
    try ui.includeUsage(&node);
    name = "other".*;
    try t.expectEqualStrings("first", ui.usage_rows.items[0].model);
    ui.clearHistory();
    try ui.includeUsage(&node);
    try t.expectEqual(1, ui.usage_rows.items.len);
    try t.expectEqualStrings("other", ui.usage_rows.items[0].model);
}

test "startup notices sit under the header, indented like other cells, once" {
    const t = std.testing;
    const Observer = struct {
        fn tasks(_: *anyopaque, _: rt.TaskViews) void {}
        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const ui: *View = @ptrCast(@alignCast(ptr));
            try ui.update(e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const warning = "warning: API unconfirmed; assuming Responses";
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low", .ready = true, .notices = &.{.{ .level = .warn, .text = warning }} };
    defer ui.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &ui, .receive = Observer.receive, .tasks = Observer.tasks });
    defer r.deinit();
    try ui.restore(&r);
    try t.expectEqual(.header, ui.blocks.items[0].kind);
    try t.expectEqual(.effects, ui.blocks.items[1].kind);
    try t.expectEqualStrings(warning, ui.blocks.items[1].doc.text.items);
    const w = try testWindow(a, 120, 20);
    try ui.transcript(a, w, 0);
    // The header and its gap, then the notice: the warning glyph, text at column 2.
    const y = cells.headerRows(120) + 1;
    try t.expectEqualStrings("▲", w.readCell(0, y).?.char.grapheme);
    try t.expectEqualStrings(warning, mem.trimEnd(u8, try rowText(a, theme.strip(w, 2, 118), y), " "));
    // A later restore rebuilds under a divider; the notice stays in scrollback only.
    // A cancel waiting on a task the restored session does not have waits no more.
    try ui.stopping.put(t.allocator, .{ .epoch = 7, .call = 1, .op = 1 }, {});
    try ui.restore(&r);
    for (ui.blocks.items) |b| try t.expect(b.kind != .effects);
    try t.expectEqual(0, ui.stopping.count());
}

test "lost live background receipt replaces working OSC and survives transient feedback until ack" {
    const t = std.testing;
    const Observer = struct {
        fn tasks(ptr: *anyopaque, rows: rt.TaskViews) void {
            const ui: *View = @ptrCast(@alignCast(ptr));
            ui.setTasks(rows) catch unreachable;
        }

        fn receive(ptr: *anyopaque, e: rt.Report) !void {
            const ui: *View = @ptrCast(@alignCast(ptr));
            try ui.update(e);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var ui: View = .{
        .a = t.allocator,
        .io = t.io,
        .host = "local",
        .model = "m",
        .effort = "low",
        .ready = true,
    };
    defer ui.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .advisor },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &ui, .receive = Observer.receive, .tasks = Observer.tasks });
    defer r.deinit();
    try rt.testWatches(&r, &.{"true"});
    try ui.restore(&r);
    try t.expectEqual(1, ui.bg_count);
    try t.expect(ui.tasks[0].?.start_ms != null);
    try ui.update(.{ .status = .{ .working = .{} } });
    r.slots.get(0).?.awaitWorker();
    r.slots.get(0).?.result = null;
    try t.expectError(error.EffectsUnknown, r.drainBackground());
    try t.expect(ui.unknown_bg == 1 and ui.bg_count == 0 and ui.status == .@"error");
    try t.expect(mem.find(u8, ui.state_record.items, "state=error") != null and mem.endsWith(u8, ui.pending.items, ui.state_record.items));
    const receipt = ui.blocks.items[ui.blocks.items.len - 1];
    try t.expect(receipt.kind == .effects and mem.find(u8, receipt.doc.text.items, r.session.meta.pending_bg[0].id) != null);
    const unknown = ui.tasks[0].?;
    try t.expect(unknown.state == .unknown and unknown.start_ms == null and unknown.timeout_s == 60 and unknown.command[0] == 0);
    ui.tasks = @splat(null);
    try ui.restore(&r);
    try t.expectEqualDeep(unknown, ui.tasks[0].?);
    try ui.note("theme: moon");
    const w = try testWindow(a, 90, 8);
    try ui.statusLine(a, w, 3, ui.began, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 3), "effects unknown (0 + bg 1) · /ack-effects") != null);
    try r.post(.ack_effects);
    try r.drainCommands();
    try t.expect(ui.tasks[0] == null);
    try ui.restore(&r);
    try t.expect(ui.tasks[0] == null);
    try t.expect(ui.unknown_bg == 0 and ui.status == .idle);
}

fn fourTasks() DockTasks {
    var tasks: DockTasks = @splat(null);
    for (&tasks, 0..) |*item, i| {
        item.* = .{
            .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) },
            .state = .running,
            .timeout_s = 300,
            .start_ms = 1000 + 1000 * @as(i64, @intCast(i)),
        };
        item.*.?.preview("echo 界");
    }
    return tasks;
}

test "task dock clocks use slot origins only while working; static states never tick" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 108, 8);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    ui.tasks[1].?.state = .cancel_requested;
    ui.tasks[2].?.state = .staged;
    ui.tasks[2].?.start_ms = null;
    ui.tasks[3].?.state = .ready;
    const dock = Dock.layout(4, &ui, 0, 1);
    const full = Dock.layout(5, &ui, 0, 1);
    try t.expect(dock.rows == 3 and full.rows == 4);
    try ui.update(.{ .status = .{ .working = .{} } });
    ui.began = 9000;
    ui.palette().canvas(w);
    try ui.taskRows(a, w, full, 10000);
    const first = try rowText(a, w, 1);
    try t.expect(mem.startsWith(u8, first, "▸ bg-12-3-1  echo 界  running 9s/300s") and mem.endsWith(u8, first, "   /bg to manage"));
    try t.expect(mem.find(u8, try rowText(a, w, 2), "/bg") == null);
    try t.expect(mem.find(u8, try rowText(a, w, 2), "cancel requested 8s/300s") != null);
    const staged = try rowText(a, w, 3);
    const ready = try rowText(a, w, 4);
    try t.expect(mem.endsWith(u8, staged, "界  staged · timeout 300s") and mem.endsWith(u8, ready, "界  ready · timeout 300s"));
    ui.palette().canvas(w);
    try ui.taskRows(a, w, full, 10000 + frame_ms);
    try t.expectEqualStrings(first, try rowText(a, w, 1)); // the glyph is static; the clock moves by the second
    ui.palette().canvas(w);
    try ui.taskRows(a, w, full, 11000);
    try t.expect(mem.find(u8, try rowText(a, w, 1), "running 10s/300s") != null);

    for ([_]m.ProgramStatus{ .{ .done = .{} }, .idle, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }) |status| {
        try ui.update(.{ .status = status });
        ui.palette().canvas(w);
        try ui.taskRows(a, w, full, 11000);
        const waiting = try rowText(a, w, 1);
        const cancelling = try rowText(a, w, 2);
        try t.expect(mem.find(u8, waiting, "界  waiting · timeout 300s") != null);
        try t.expect(mem.find(u8, cancelling, "界  cancel requested · timeout 300s") != null);
        ui.palette().canvas(w);
        try ui.taskRows(a, w, full, 97123);
        for ([_][]const u8{ waiting, cancelling, staged, ready }, 1..) |text, y| try t.expectEqualStrings(text, try rowText(a, w, @intCast(y)));
    }
    try ui.update(.{ .status = .{ .working = .{} } });
    ui.tasks[1].?.cancel_staged = true;
    ui.tasks[2].? = .{ .id = ui.tasks[2].?.id, .state = .unknown, .timeout_s = 300 };
    ui.palette().canvas(w);
    try ui.taskRows(a, w, full, 71000);
    try t.expect(mem.find(u8, try rowText(a, w, 1), "running 1m10s/300s") != null);
    try t.expect(mem.find(u8, try rowText(a, w, 2), "cancel staged 1m09s/300s") != null);
    try t.expectEqualStrings("▲ bg-12-3-3           unknown", try rowText(a, w, 3));

    try t.expectEqualStrings(ready, try rowText(a, w, 4));
    try t.expect(ui.pending.items.len == 0);
}

test "task rows align id, command, state and the last output line in columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 120, 6);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    ui.tasks[0].?.preview("zig build -Doptimize=ReleaseSafe");
    ui.tasks[1].?.id.call = 123;
    ui.tasks[1].?.command = @splat(0);
    ui.tasks[1].?.preview("make");
    ui.tasks[2] = null;
    ui.tasks[3] = null;
    try lastLine(a, &ui.tails[0].line, "\x1b[1mCompiling\x1b[0m a\r\x1b[1mCompiling\x1b[0m app (412/980)\n\n");
    ui.tails[0].id = ui.tasks[0].?.id;
    try ui.update(.{ .status = .{ .working = .{} } });
    const d = Dock.layout(4, &ui, 0, 1);
    ui.palette().canvas(w);
    try ui.taskRows(a, w, d, 10000);
    const one = try rowText(a, w, d.top);
    const two = try rowText(a, w, d.top + 1);
    try t.expect(mem.startsWith(u8, one, "▸ bg-12-3-1    zig build -Doptimize=ReleaseSafe  running 9s/300s  Compiling app (412/980)"));
    try t.expect(mem.endsWith(u8, one, "/bg to manage"));
    try t.expectEqualStrings("▸ bg-12-123-2  make                              running 8s/300s", two);
    // The output line is secondary text.
    const col: u16 = @intCast(mem.find(u8, one, "Compiling").? - 2); // "▸" is three bytes, one column
    try t.expectEqual(ui.palette().muted, w.readCell(col, d.top).?.style.fg);
    // A narrow row cuts the command before the state.
    const narrow = theme.strip(w, 0, 44);
    ui.palette().canvas(w);
    try ui.taskRows(a, narrow, d, 10000);
    try t.expect(mem.find(u8, try rowText(a, narrow, d.top), "running 9s/300s") != null);
}

test "task rows share one column layout at 80 columns with long commands and output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 80, 6);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    ui.tasks[0].?.command = @splat(0);
    ui.tasks[0].?.preview("for i in $(seq 1 980); do echo \"Compiling app ($i/980)\"; sleep 0.25; done");
    ui.tasks[1].?.command = @splat(0);
    ui.tasks[1].?.preview("sleep 2; echo \"error: test billing.tax_rounding failed\"; exit 1");
    ui.tasks[2] = null;
    ui.tasks[3] = null;
    for (ui.tasks[0..2], ui.tails[0..2]) |task, *tail| {
        try lastLine(a, &tail.line, "Compiling app (25/980) with a long trailing description\n");
        tail.id = task.?.id;
    }
    try ui.update(.{ .status = .{ .working = .{} } });
    const d = Dock.layout(4, &ui, 0, 1);
    ui.palette().canvas(w);
    try ui.taskRows(a, w, d, 10000);
    const one = try rowText(a, w, d.top);
    const two = try rowText(a, w, d.top + 1);
    try t.expect(mem.endsWith(u8, one, "/bg to manage"));
    try t.expectEqual(mem.find(u8, one, "running").?, mem.find(u8, two, "running").?);
    try t.expectEqual(mem.find(u8, one, "Compiling app"), mem.find(u8, two, "Compiling app"));
}

test "a task archive replaced by a FIFO without a writer never blocks the tail read" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    ui.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, try ui.tasks[0].?.id.text(a));
    try tmp.dir.createDirPath(t.io, std.fs.path.dirname(name).?);
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", name }, .cwd = .{ .dir = tmp.dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    ui.refreshTails(a, 5000);
    try t.expectEqualStrings("", ui.taskTail(ui.tasks[0].?.id));
    try t.expectEqualStrings("", try ui.followTask(a, ui.tasks[0].?.id, 5000));
}

test "task dock deduplicates visible counts and restores the status fallback without hiding steering or unknown effects" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .bg_count = 4, .queued = 2 };
    const w = try testWindow(a, 108, 26);
    ui.steering = queuedInputs();
    ui.steering.len = 2;
    try ui.render(a, w, &.{});
    // Idle with every task and input in view: no status row repeats them.
    try t.expectEqualStrings("", try rowText(a, w, 15));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 21), "› queued #2"));
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(16 + i)), try ui.tasks[i].?.id.text(a)) != null);
    const short = w.child(.{ .height = 6 });
    try ui.render(a, short, &.{});
    try t.expect(mem.find(u8, try rowText(a, short, 1), "steer 2 · bg 4") != null);
    ui.tasks[0].?.state = .unknown;
    try ui.render(a, short, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, short, 1), "▲ effects unknown (0 + bg 1) · /ack-effects"));
    try ui.render(a, w, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 15), "▲ effects unknown (0 + bg 1) · /ack-effects"));

    const narrow = theme.strip(short, 0, 24);
    try ui.render(a, narrow, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, narrow, 1), "▲ unknown /ack-effects"));
    try t.expect(ui.blocks.items.len == 0 and !ui.unread);
}

test "task dock collapses above the composer without covering a single transcript row on tiny screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try ui.update(.{ .text = "Z" });
    const screen = try testWindow(a, 32, 9);
    for (1..33) |width| {
        const cols: u16 = @intCast(width);
        const strip = theme.strip(screen, 0, cols);
        for (1..10) |height| {
            const rows: u16 = @intCast(height);
            const w = strip.child(.{ .height = rows });
            try ui.render(a, w, &editor);
            const x: u16 = if (cols > 2) 2 else 0;
            const y = if (rows < 4) @min(1, rows - 1) else rows - 3;

            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis and w.screen.cursor.row == y and w.screen.cursor.col == @min(x + 1, cols - 1));
            if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 5) try expectRule(w, rows - 2);
            if (rows >= 6) try expectRule(w, y - 1);
            // Idle with no status row: the dock sits on the rule and folds the rest into its last row.
            if (rows >= 7 and rows <= 8 and cols >= 4) try t.expect(mem.startsWith(u8, try rowText(a, w, rows - 5), try a.print("+{d}", .{10 - rows})));
        }
    }
    try editor.set(a, "1\n2\n3\n4");
    try ui.render(a, screen, &editor);
    try t.expect(screen.screen.cursor.row == 6);
    try t.expect(mem.startsWith(u8, try rowText(a, screen, 2), "+3"));
}

fn queuedInputs() rt.SteeringView {
    var q: rt.SteeringView = .{ .len = 16 };
    for (&q.items, 1..) |*item, id| {
        item.id = id;
        const sample = "https://example.invalid/queued";
        @memcpy(item.preview[0..sample.len], sample);
    }
    return q;
}

test "joint dock shows the editable tail only once and folds its two sections independently" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .steering = queuedInputs(), .queued = 16 };
    const w = try testWindow(a, 108, 26);
    try ui.render(a, w, &.{});
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(15 + i)), try ui.tasks[i].?.id.text(a)) != null);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 19), "│ queued +13 #14"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 20), "│ queued #15"));
    const tail = try rowText(a, w, 21);
    try t.expect(mem.startsWith(u8, tail, "› queued #16  https://") and mem.endsWith(u8, tail, "Alt+↑ edit"));
    try t.expectEqualStrings("", try rowText(a, w, 14)); // idle, all in view: no status row
    for (19..22) |y| {
        for (0..108) |x| try t.expect(w.readCell(@intCast(x), @intCast(y)).?.link.uri.len == 0);
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 24, .kind = .press, .button = .left });
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 30, .kind = .release, .button = .left });
        try t.expect(ui.selection.press == null and ui.selection.range == null);
    }
    ui.steering.held = true;
    try ui.render(a, w.child(.{ .height = 7 }), &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 2), "› paused +15 #16"));
    try t.expect(mem.find(u8, try rowText(a, w, 1), "steer 16") == null);

    const short = w.child(.{ .height = 6 });
    try ui.render(a, short, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 1), "steer 16 paused · bg 4") != null);
    for (&ui.tasks) |*entry| entry.*.?.state = .unknown;
    try ui.render(a, short, &.{});
    const warn = try rowText(a, w, 1);
    try t.expect(mem.find(u8, warn, "effects unknown (0 + bg 4) · /ack-effects") != null and mem.count(u8, warn, "bg 4") == 1);
    ui.tasks[1].?.state = .running;
    try ui.render(a, short, &.{});
    const mixed = try rowText(a, w, 1);
    try t.expect(mem.find(u8, mixed, "+ bg 3)") != null and mem.find(u8, mixed, " · bg 1") != null);
    try t.expect(ui.blocks.items.len == 0 and !ui.unread and ui.pending.items.len == 0);
}

test "joint dock 1 to 9 rows by 1 to 32 columns preserves cursor and last transcript row with multiline editors" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks(), .steering = queuedInputs(), .queued = 16 };
    const screen = try testWindow(a, 108, 26);
    try ui.update(.{ .text = "Z" });
    var editor: Editor = .{};
    for ([_][]const u8{ "X", "a\nX", "a\nb\nX", "a\nb\nc\nX" }, 1..) |text, n| {
        try editor.set(a, text);
        try ui.render(a, screen, &editor);
        try t.expect(mem.startsWith(u8, try rowText(a, screen, @intCast(22 - n)), "› queued #16"));
        for (1..33) |width| for (1..10) |height| {
            _ = frame.reset(.retain_capacity);
            const cols: u16 = @intCast(width);
            const rows: u16 = @intCast(height);
            const w = theme.strip(screen, 0, cols).child(.{ .height = rows });
            try ui.render(frame.allocator(), w, &editor);
            const x: u16 = if (cols > 2) 2 else 0;
            const y = if (rows < 4) @min(1, rows - 1) else rows - 3;
            try t.expect(w.screen.cursor_vis and w.screen.cursor.row == y and w.screen.cursor.col == @min(x + 1, cols - 1));
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            if (rows >= 4) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 5) try expectRule(w, rows - 2);
        };
    }
}

test "the short unknown warning fits at 22 to 24 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const screen = try testWindow(a, 24, 1);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for ([_]bool{ false, true }) |bg| {
        ui.unknown_effects = @intFromBool(!bg);
        for ([_]u16{ 22, 23, 24 }) |cols| {
            const w = theme.strip(screen, 0, cols);
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 0, 0, .{ .count = @intFromBool(bg), .unknown = @intFromBool(bg) });
            const text = try rowText(a, w, 0);
            try t.expect(mem.startsWith(u8, text, "▲ unknown /ack-effects"));
        }
    }
}

fn committedText(a: A, ui: *View) ![]const u8 {
    const w = try testWindow(a, 40, 60);
    const n = try ui.commitInto(a, w);
    var out: Bytes = .empty;
    for (0..n) |y| try out.print(a, "{s}\n", .{try rowText(a, w, @intCast(y))});
    return out.items;
}

test "inline: nothing commits before its batch is published, a same-head reconcile drops it, notices still commit" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .user = "first" });
    try ui.update(.{ .reasoning_done = "why" });
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo x" } } });
    try ui.update(.{ .tool_started = "x" });
    try ui.update(.{ .tool_summary = .{ .id = "x", .output = "x", .code = 0, .failed = false, .bytes = 1, .ms = 1 } });
    try t.expect(!ui.committing());
    try t.expectEqualStrings("", try committedText(a, &ui));
    // Cancel: the runtime restores the same head. The blocks never commit.
    ui.dropUnpublished();
    try ui.update(.{ .interrupted = .{ .action = .cancel, .calls = &.{} } });
    const notice = try committedText(a, &ui);
    try t.expect(mem.find(u8, notice, "⎿") != null);
    for ([_][]const u8{ "first", "Bash(", "Thought" }) |gone| try t.expect(mem.find(u8, notice, gone) == null);
    // A published batch commits up to the report; a later answer is published too.
    try ui.update(.{ .user = "second" });
    try ui.update(.{ .text = "let me " });
    try ui.update(.{ .tool_call = .{ .call_id = "y", .args = .{ .command = "echo y" } } });
    try ui.update(.{ .tool_started = "y" });
    try ui.update(.{ .tool_summary = .{ .id = "y", .output = "y", .code = 0, .failed = false, .bytes = 1, .ms = 1 } });
    try t.expectEqualStrings("", try committedText(a, &ui));
    try ui.update(.{ .published = @fromBackingInt(2) });
    const batch = try committedText(a, &ui);
    for ([_][]const u8{ "❯ second", "◆ let me" }) |part| try t.expect(mem.find(u8, batch, part) != null);
    // The lone call waits: a call in the next batch could join it.
    try t.expect(mem.find(u8, batch, "Bash(") == null);
    try ui.update(.{ .text = "do" });
    // The text closes it; the text itself still streams.
    try t.expectEqualStrings("● Bash(echo y)", (try committedRows(a, &ui, 60))[0]);
    try t.expectEqualStrings("", try committedText(a, &ui));
    try ui.update(.{ .answer = "done." });
    try t.expect(mem.startsWith(u8, try committedText(a, &ui), "◆ done."));
    try t.expect(!ui.committing());
    // The runtime reports `published` before the answer of the same batch:
    // the streamed cell is finished in place, not repeated.
    try ui.update(.{ .user = "third" });
    try ui.update(.{ .text = "once" });
    try ui.update(.{ .published = @fromBackingInt(3) });
    try ui.update(.{ .answer = "once" });
    try t.expectEqual(1, mem.count(u8, try committedText(a, &ui), "◆ once"));
    try ui.update(.{ .user = "fourth" });
    try ui.update(.{ .reasoning = "hm" });
    try ui.update(.{ .text = "part" });
    try ui.update(.{ .published = @fromBackingInt(4) });
    try ui.update(.{ .turn_incomplete = .{ .text = "part", .reasoning = "hm", .calls = &.{}, .reason = "drop" } });
    const partial = try committedText(a, &ui);
    try t.expectEqual(1, mem.count(u8, partial, "◆ part"));
    try t.expectEqual(1, mem.count(u8, partial, "Thought"));
}

/// Commit everything ready into one tall window and return its rows.
fn committedRows(a: A, ui: *View, cols: u16) ![]const []const u8 {
    const w = try testWindow(a, cols, 200);
    const n = try ui.commitInto(a, w);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*line, y| line.* = try rowText(a, w, @intCast(y));
    return out;
}

fn rowOf(rows: []const []const u8, needle: []const u8) ?usize {
    for (rows, 0..) |row, i| if (mem.find(u8, row, needle) != null) return i;
    return null;
}

/// One hunk of `n` added lines after a context line, then a deletion.
fn testHunk(a: A, n: usize) ![]const u8 {
    var text: Bytes = .empty;
    try text.print(a, "@@ -1,2 +1,{d} @@\n keep\n", .{n + 1});
    for (0..n) |i| try text.print(a, "+line {d}\n", .{i});
    try text.appendSlice(a, "-gone\n");
    return text.items;
}

test "turn files follow the summary once: five files of five rows, then Ctrl+O shows every file and hunk" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .user = "edit six files" });
    for ([_][]const u8{ "one", "two", "three" }) |id| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "sed -i s/a/b/ src/*.zig" } } });
        try ui.update(.{ .tool_started = id });
        try ui.update(.{ .tool_summary = .{ .id = id, .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 3 } });
    }
    try ui.update(.{ .published = @fromBackingInt(4) });
    try ui.update(.{ .answer = "Edited." });
    try ui.update(.{ .status = .{ .done = .{} } });
    const hunk = try testHunk(a, 8);
    var files: [6]m.TurnFiles.File = undefined;
    for (&files, [_][]const u8{ "src/a.zig", "src/b.zig", "src/c.zig", "src/d.zig", "src/e.zig", "src/f.zig" }) |*f, path| {
        f.* = .{ .path = path, .status = .M, .added = 8, .deleted = 1, .hunks = hunk };
    }
    const value: m.TurnFiles = .{ .head = @fromBackingInt(4), .files = &files };
    try ui.appendFiles(value);
    try ui.appendFiles(value);
    const rows = try committedRows(a, &ui, 80);
    const summary = rowOf(rows, "3 tool calls").?;
    const first = rowOf(rows, "src/a.zig").?;
    try t.expect(summary < first);
    try t.expectEqualStrings("", rows[first - 1]);
    try t.expectEqualStrings("  src/a.zig  +8 −1", rows[first]);
    try t.expectEqualStrings("  ⎿  @@ -1,2 +1,9 @@", rows[first + 1]);
    try t.expectEqualStrings("      keep", rows[first + 2]);
    try t.expectEqualStrings("     +line 0", rows[first + 3]);
    try t.expectEqualStrings("     +line 2", rows[first + 5]);
    try t.expectEqualStrings("     … +6 lines (ctrl+o to expand)", rows[first + 6]);
    try t.expectEqualStrings("  src/b.zig  +8 −1", rows[first + 7]);
    try t.expectEqualStrings("  +1 file", rows[first + 5 * 7]);
    try t.expectEqualStrings("", rows[first + 5 * 7 + 1]);
    try t.expectEqual(first + 5 * 7 + 2, rows.len);
    var count: usize = 0;
    for (rows) |row| count += @intFromBool(mem.eql(u8, row, "  src/a.zig  +8 −1"));
    try t.expectEqual(1, count);
    try t.expect(rowOf(rows, "src/f.zig") == null);

    // Header, @@ and signed rows take their roles.
    const pal = ui.palette();
    const w = try testWindow(a, 80, 200);
    ui.commit = .{};
    _ = try ui.commitInto(a, w);
    const y: u16 = @intCast(first);
    try t.expectEqual(pal.text, w.readCell(2, y).?.style.fg);
    try t.expectEqual(pal.success, w.readCell(13, y).?.style.fg);
    try t.expectEqual(pal.@"error", w.readCell(16, y).?.style.fg);
    try t.expect(w.readCell(5, y + 1).?.style.bold and std.meta.eql(pal.focus, w.readCell(5, y + 1).?.style.fg));
    try t.expectEqual(pal.subtle, w.readCell(6, y + 2).?.style.fg);
    try t.expectEqual(pal.diff_add_bg, w.readCell(5, y + 3).?.style.bg);
    try t.expectEqual(pal.diff_add_bg, w.readCell(79, y + 3).?.style.bg);
    try t.expectEqual(pal.success, w.readCell(5, y + 3).?.style.fg);

    // Ctrl+O expands every retained file and hunk.
    const view = try testWindow(a, 80, 140);
    ui.viewer_from = .home;
    try ui.viewer(a, view);
    var all: Bytes = .empty;
    for (0..140) |row| try all.print(a, "{s}\n", .{try rowText(a, view, @intCast(row))});
    try t.expect(mem.find(u8, all.items, "  src/f.zig  +8 −1") != null);
    try t.expectEqual(6, mem.count(u8, all.items, "     -gone\n"));
    try t.expectEqual(6, mem.count(u8, all.items, "     +line 7\n"));
    try t.expect(mem.find(u8, all.items, "+1 file") == null);
    try t.expect(mem.find(u8, all.items, "lines (ctrl+o to expand)") == null);
}

test "turn files: unavailable scans and files, size limits, truncation, clean turns and directories outside Git" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const before = ui.blocks.items.len;
    try ui.appendFiles(.{ .head = @fromBackingInt(1), .state = .not_git, .reason = "not a Git work tree" });
    try ui.appendFiles(.{ .head = @fromBackingInt(2) });
    try t.expectEqual(before, ui.blocks.items.len);
    try ui.appendFiles(.{ .head = @fromBackingInt(3), .state = .unavailable, .reason = "timeout" });
    const files = [_]m.TurnFiles.File{
        .{ .path = "big.json", .status = .M, .added = 3, .deleted = 1, .reason = "size limit" },
        .{ .path = "logo.png", .status = .A, .reason = "binary" },
        .{ .path = "mode.sh", .status = .M, .added = 0, .deleted = 0 },
    };
    try ui.appendFiles(.{ .head = @fromBackingInt(4), .truncated = true, .files = &files });
    const rows = try committedRows(a, &ui, 60);
    const want = [_][]const u8{
        "  Diff unavailable (timeout)",
        "",
        "  big.json  +3 −1",
        "  ⎿  patch unavailable (size limit)",
        "  logo.png  unavailable (binary)",
        "  mode.sh  +0 −0",
        "  File list truncated",
        "",
    };
    try t.expectEqual(want.len, rows.len);
    for (want, rows) |line, row| try t.expectEqualStrings(line, row);
    const w = try testWindow(a, 60, 10);
    ui.commit = .{};
    _ = try ui.commitInto(a, w);
    const pal = ui.palette();
    try t.expectEqual(pal.warning, w.readCell(2, 0).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(5, 3).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(12, 4).?.style.fg);
    try t.expectEqual(pal.warning, w.readCell(2, 6).?.style.fg);
}

test "turn files: escapes in paths and hunks stay literal; narrow CJK headers elide directories, then counts" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const hostile = [_]m.TurnFiles.File{
        .{ .path = "a\x1b]0;pwn\x07\nb\xc2\x9b\xff\\c", .status = .M, .added = 2, .deleted = 0, .hunks = "@@ -0,0 +1,2 @@\n+\x1b]2;title\n+\x1b[31mred\x1b[0m \x9b2J\r\n" },
    };
    try ui.appendFiles(.{ .head = @fromBackingInt(1), .files = &hostile });
    const rows = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("  a\\x1b]0;pwn\\x07\\nb\\xc2\\x9b\\xff\\\\c  +2 −0", rows[0]);
    try t.expectEqualStrings("     +", rows[2]);
    try t.expectEqualStrings("     +red", rows[3]);
    const doc = &ui.blocks.items[ui.blocks.items.len - 1].files.?.list.items[0].doc;
    try t.expect(mem.findAny(u8, doc.text.items, "\x1b\x07\r") == null);
    try t.expectEqual(0, doc.runs.items.len);

    // 界 and the Japanese directories are two columns wide; nothing splits a grapheme.
    const deep = [_]m.TurnFiles.File{.{ .path = "深い/ディレクトリ/src/界👩‍🚀.zig", .status = .M, .added = 3, .deleted = 1, .hunks = "@@ -1 +1 @@\n-旧い行\n+新しい行で、とても長いので折り返される行です\n" }};
    for ([_]struct { u16, []const u8 }{
        .{ 60, "  深い/ディレクトリ/src/界👩‍🚀.zig  +3 −1" },
        .{ 34, "  …/src/界👩‍🚀.zig  +3 −1" },
        .{ 20, "  …/界👩‍🚀.zig  +3 −1" },
        .{ 16, "  …/界👩‍🚀.zig" },
        .{ 8, "  …/界…" },
    }) |case| {
        ui.clearHistory();
        try ui.appendFiles(.{ .head = @fromBackingInt(2), .files = &deep });
        const narrow = try committedRows(a, &ui, case[0]);
        try t.expectEqualStrings(case[1], narrow[0]);
        for (narrow) |row| {
            try t.expect(std.unicode.utf8ValidateSlice(row));
            try t.expect(theme.width(row) <= case[0]);
        }
    }
    // A long added line wraps and keeps its background on the continuation.
    ui.clearHistory();
    try ui.appendFiles(.{ .head = @fromBackingInt(3), .files = &deep });
    const wrapped = try committedRows(a, &ui, 24);
    try t.expectEqualStrings("     +新しい行で、とても", wrapped[3]);
    const w = try testWindow(a, 24, 10);
    ui.commit = .{};
    _ = try ui.commitInto(a, w);
    try t.expectEqual(ui.palette().diff_add_bg, w.readCell(5, 4).?.style.bg);
    try t.expectEqual(ui.palette().diff_del_bg, w.readCell(5, 2).?.style.bg);
}

test "turn files: a resumed session shows the journal's headers without hunks, and delivery needs the lineage on screen" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: rt.Options = .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    };
    const hunk = try testHunk(a, 2);
    var files: [6]m.TurnFiles.File = undefined;
    for (&files, 0..) |*f, i| f.* = .{ .path = try a.print("src/{d}.zig", .{i}), .status = .M, .added = 2, .deleted = 1, .hunks = hunk };
    var head: m.NodeId = undefined;
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        const turn = try r.session.commit(try r.session.begin(a, .human), &.{
            .{ .user_message = .{ .text = "edit" } },
            .{ .model_turn = .{ .model = "m", .assistant_text = "Edited." } },
        }, 1);
        head = turn.head;
        try r.session.appendTurnFiles(.{ .head = head, .files = &files });
    }
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{ .ptr = &ui, .files = testFiles });
    defer r.deinit();
    try ui.restore(&r);
    const rows = try committedRows(a, &ui, 60);
    const answer = rowOf(rows, "Edited.").?;
    try t.expectEqualStrings("  src/0.zig  +2 −1", rows[answer + 2]);
    try t.expectEqualStrings("  src/1.zig  +2 −1", rows[answer + 3]);
    try t.expectEqualStrings("  +1 file", rows[answer + 7]);
    try t.expect(rowOf(rows, "⎿") == null and rowOf(rows, "@@") == null);

    // The owner's delivery reaches this view once, and only on its lineage.
    const notify = r.observer.files.?;
    try t.expect(r.observer.ptr.? == @as(*anyopaque, &ui));
    const later: m.TurnFiles = .{ .head = head, .state = .unavailable, .reason = "scan incomplete" };
    const count = ui.blocks.items.len;
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count, ui.blocks.items.len);
    ui.files_head = null;
    ui.head = @fromBackingInt(@backingInt(head) + 7);
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count, ui.blocks.items.len);
    ui.head = head;
    notify(r.observer.ptr.?, later);
    try t.expectEqual(count + 1, ui.blocks.items.len);
    try t.expect(rowOf(try committedRows(a, &ui, 60), "Diff unavailable (scan incomplete)") != null);
}

test "turn files: a path whose escapes saturate the width still fits its header" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    // A valid journal path: 16,384 DEL bytes escape to 65,536 columns, past u16.
    const path = try mem.concat(a, u8, &.{ "d/", &@as([16384]u8, @splat(0x7f)) });
    const files = [_]m.TurnFiles.File{.{ .path = path, .status = .A, .added = 1, .deleted = 0 }};
    for ([_]u16{ 60, 120 }) |cols| {
        ui.clearHistory();
        try ui.appendFiles(.{ .head = @fromBackingInt(1), .files = &files });
        const rows = try committedRows(a, &ui, cols);
        try t.expect(mem.startsWith(u8, rows[0], "  …/\\x7f\\x7f"));
        try t.expect(mem.endsWith(u8, rows[0], "…"));
        try t.expect(theme.width(rows[0]) <= cols);
    }
}

test "turn files: a /rewind to the running batch's head shows the files after the interruption" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{ .ptr = &ui, .files = testFiles });
    defer r.deinit();
    try ui.restore(&r);
    // A Bash batch publishes; the continuation stalls; /rewind targets that head.
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .user = "edit" });
    const batch = try r.session.commit(try r.session.begin(a, .human), &.{
        .{ .user_message = .{ .text = "edit" } },
        .{ .model_turn = .{ .model = "m", .assistant_text = "Editing." } },
    }, 1);
    try ui.update(.{ .answer = "Editing." });
    try ui.update(.{ .published = batch.head });
    // reconcileTo retires the capture before it reports the interruption.
    const notify = r.observer.files.?;
    notify(r.observer.ptr.?, .{ .head = batch.head, .state = .unavailable, .reason = "scan incomplete" });
    try ui.restoreState(&r);
    try ui.update(.{ .interrupted = .{ .action = .rewind, .calls = &.{} } });
    try ui.update(.{ .status = .idle });
    const rows = try committedRows(a, &ui, 60);
    const stop = rowOf(rows, "Interrupted (/rewind)").?;
    const files = rowOf(rows, "Diff unavailable (scan incomplete)").?;
    try t.expect(rowOf(rows, "Editing.").? < stop and stop < files);
}

/// Tracks the live and peak bytes of a child allocator.
const Peak = struct {
    child: A,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(p: *Peak) A {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(p: *Peak, old: usize, new: usize) void {
        p.live = p.live - old + new;
        p.peak = @max(p.peak, p.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, al: mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawAlloc(len, al, ra) orelse return null;
        p.grow(0, len);
        return out;
    }
    fn resize(ctx: *anyopaque, buf: []u8, al: mem.Alignment, len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(buf, al, len, ra)) return false;
        p.grow(buf.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, buf: []u8, al: mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawRemap(buf, al, len, ra) orelse return null;
        p.grow(buf.len, len);
        return out;
    }
    fn free(ctx: *anyopaque, buf: []u8, al: mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(buf, al, ra);
        p.grow(buf.len, 0);
    }
};

test "turn files: a restore holds one journal record at a time" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", t.environ.getPosix("PATH").?);
    const opts: rt.Options = .{
        .interactive = true,
        .identity = .{ .role = .agent },
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    };
    // Sixteen turns, each with a record of 150 long paths (about 40 KiB).
    var files: [150]m.TurnFiles.File = undefined;
    for (&files, 0..) |*f, i| f.* = .{ .path = try a.print("src/{d:0>200}.zig", .{i}), .status = .M, .added = 1, .deleted = 1 };
    var record: usize = 0;
    {
        var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, false, .{});
        defer r.deinit();
        for (0..16) |_| {
            const turn = try r.session.commit(try r.session.begin(a, .human), &.{
                .{ .user_message = .{ .text = "edit" } },
                .{ .model_turn = .{ .model = "m", .assistant_text = "Edited." } },
            }, 1);
            try r.session.appendTurnFiles(.{ .head = turn.head, .files = &files });
            record = r.session.turn_files.get(turn.head).?.len;
        }
    }
    var peak: Peak = .{ .child = t.allocator };
    var ui: View = .{ .a = peak.allocator(), .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var r = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", opts, true, .{});
    defer r.deinit();
    try ui.restore(&r);
    var shown: usize = 0;
    for (ui.blocks.items) |b| shown += @intFromBool(b.files != null);
    try t.expectEqual(16, shown);
    // Beyond what the view keeps, a restore needs about one record, not sixteen.
    const transient = peak.peak - peak.live;
    try t.expect(transient < 4 * record);
}

/// One Bash call from plan to result.
fn runCall(ui: *View, id: []const u8, cmd: []const u8, code: ?u8, out: []const u8) !void {
    try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
    try ui.update(.{ .tool_started = id });
    try ui.update(.{ .tool_summary = .{ .id = id, .output = out, .code = code, .failed = code != 0, .bytes = out.len, .ms = 5 } });
}

test "calls with no text between them fold into one line; thinking stays inside, text and a user message flush it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .user = "build it" });
    try ui.update(.{ .reasoning_done = "look first" });
    try runCall(&ui, "a", "ls", 0, "A\n");
    try ui.update(.{ .reasoning_done = "then build" });
    try runCall(&ui, "b", "make", 2, "e1\ne2\ne3\ne4\ne5\ne6\ne7\ne8\n");
    try ui.update(.{ .text = "\n" }); // blank text does not end the group
    try runCall(&ui, "c", "true", 0, "");
    try ui.update(.{ .published = @fromBackingInt(1) });
    // Open while the turn works: only the thought before it commits.
    const before = try committedRows(a, &ui, 60);
    try t.expect(rowOf(before, "Thought") != null and rowOf(before, "Bash") == null and rowOf(before, "Ran") == null);
    try t.expect(!ui.committing());
    try ui.update(.{ .text = "Built with one error." });
    const rows = try committedRows(a, &ui, 60);
    const want = [_][]const u8{
        "● Ran 3 shell commands · 1 failed (ctrl+o to expand)",
        "  ⎿  $ make · exit 2",
        "     … +2 earlier lines (ctrl+o to expand)",
        "     e3",
        "     e4",
        "     e5",
        "     e6",
        "     e7",
        "     e8",
        "",
    };
    try t.expectEqual(want.len, rows.len);
    for (want, rows) |line, got| try t.expectEqualStrings(line, got);
    // The text ends the group: the next call is a cell of its own.
    try ui.update(.{ .answer = "Built with one error." });
    try ui.update(.{ .user = "and again" });
    try runCall(&ui, "d", "make", 0, "ok\n");
    try ui.update(.{ .user = "steer" });
    try runCall(&ui, "e", "ls", 0, "A\n");
    try ui.update(.{ .published = @fromBackingInt(2) });
    try ui.update(.{ .status = .idle });
    const later = try committedRows(a, &ui, 60);
    try t.expect(rowOf(later, "● Bash(make)") != null and rowOf(later, "● Bash(ls)") != null and rowOf(later, "Ran") == null);
    // The Ctrl+O view shows every call and both thoughts.
    ui.fold = .expanded;
    const w = try testWindow(a, 60, 60);
    try ui.transcript(a, w, 0);
    var calls: usize = 0;
    var thoughts: usize = 0;
    for (0..60) |y| {
        const text = try rowText(a, w, @intCast(y));
        calls += @intFromBool(mem.startsWith(u8, text, "● Bash("));
        thoughts += @intFromBool(mem.find(u8, text, "Thought") != null);
    }
    try t.expectEqual(5, calls);
    try t.expectEqual(2, thoughts);
}

test "the end of a turn closes its group; the next turn's calls start another" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    for (0..2) |turn| {
        try ui.update(.{ .status = .{ .working = .{} } });
        try runCall(&ui, if (turn == 0) "a" else "c", "true", 0, "");
        try runCall(&ui, if (turn == 0) "b" else "d", "false", 1, "no\n");
        try ui.update(.{ .published = @fromBackingInt(turn + 1) });
        try t.expectEqual(0, (try committedRows(a, &ui, 60)).len);
        // An auto turn needs no user message: a background result passes through.
        try ui.update(.{ .status = .idle });
        const rows = try committedRows(a, &ui, 60);
        try t.expectEqualStrings("● Ran 2 shell commands · 1 failed (ctrl+o to expand)", rows[0]);
        try t.expectEqualStrings("  ⎿  $ false · exit 1", rows[1]);
        try t.expectEqualStrings("     no", rows[2]);
        try t.expectEqual(4, rows.len);
    }
}

test "a notice closes the group before it, so both commit in order while the turn works" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try runCall(&ui, "a", "true", 0, "");
    try runCall(&ui, "b", "true", 0, "");
    try ui.update(.{ .published = @fromBackingInt(1) });
    try ui.update(.{ .bg_list = .{ .text = "bg 1/4 · main\nslot 0 bg-1-1-1 ready" } });
    const rows = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (ctrl+o to expand)", rows[0]);
    try t.expectEqualStrings("▸ bg 1/4 · main", rows[2]);
    // A call still running keeps its group open: the line is not final yet.
    try runCall(&ui, "c", "true", 0, "");
    try ui.update(.{ .tool_call = .{ .call_id = "d", .args = .{ .command = "sleep 1" } } });
    try ui.update(.{ .tool_started = "d" });
    try ui.update(.{ .published = @fromBackingInt(2) });
    try ui.update(.{ .bg_list = .{ .text = "bg 1/4 · main" } });
    try t.expectEqual(0, (try committedRows(a, &ui, 60)).len);
    try ui.update(.{ .tool_summary = .{ .id = "d", .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 5 } });
    const after = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (ctrl+o to expand)", after[0]);
    try t.expectEqualStrings("▸ bg 1/4 · main", after[2]);
}

test "an open group says Running, shows the latest command for at least 700 ms and the running call's last lines" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try runCall(&ui, "a", "zig fmt --check src", 0, "");
    try ui.update(.{ .tool_call = .{ .call_id = "b", .args = .{ .command = "zig build test" } } });
    try ui.update(.{ .tool_started = "b" });
    try ui.update(.{ .tool_preview = .{ .id = "b", .text = "one\ntwo\nthree\nfour\n", .total = 19 } });
    const w = try testWindow(a, 60, 8);
    const live = struct {
        fn rows(al: A, view: *View, win: v.Window, tick: i64) ![]const []const u8 {
            view.palette().canvas(win);
            const n = try view.liveCells(al, win, tick);
            const out = try al.alloc([]const u8, n);
            for (out, win.height - n..) |*line, y| line.* = try rowText(al, win, @intCast(y));
            return out;
        }
    }.rows;
    const first = try live(a, &ui, w, 1000);
    const want = [_][]const u8{ "● Running 2 shell commands…", "  ⎿  $ zig build test", "     two", "     three", "     four", "" };
    try t.expectEqual(want.len, first.len);
    for (want, first) |line, got| try t.expectEqualStrings(line, got);
    // The call fails: the hint stays above its tail.
    try ui.update(.{ .tool_summary = .{ .id = "b", .output = "", .code = 1, .failed = true, .bytes = 0, .ms = 5 } });
    const failed = try live(a, &ui, w, 1100);
    try t.expectEqualStrings("  ⎿  $ zig build test", failed[1]);
    try t.expectEqualStrings("  ⎿  $ zig build test · exit 1", failed[2]);
    // A quick call later the hint still holds `zig build test`, in the same place.
    try runCall(&ui, "c", "git status", 0, "");
    const held = try live(a, &ui, w, 1500);
    try t.expectEqualStrings("● Running 3 shell commands… · 1 failed", held[0]);
    try t.expectEqualStrings(failed[1], held[1]);
    try t.expectEqualStrings(failed[2], held[2]);
    const moved = try live(a, &ui, w, 1700);
    try t.expectEqualStrings("  ⎿  $ zig build test · exit 1", moved[1]);
    try t.expectEqualStrings("  ⎿  $ git status", moved[2]);
    try t.expectEqual(4, moved.len);
}

test "stop-task cells: a staged task revoked, one already finished or not found, a refused cancel, and staged tasks an interruption discards" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tasks: [2]rt.TaskView = undefined;
    const id: m.task.Id = .{ .epoch = 1, .call = 2, .op = 3 };
    const staged: m.task.Id = .{ .epoch = 1, .call = 2, .op = 4 };
    tasks[0] = .{ .id = id, .state = .ready, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    tasks[1] = .{ .id = staged, .state = .staged, .timeout_s = 600 };
    tasks[1].preview("make watch");
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    // The runtime says a task finished before the cancel.
    try ui.askRoom();
    ui.asking(.{ .cancel = id });
    try ui.update(.{ .bg_list = .{ .kind = .finished } });
    const finished = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Stop task", finished[0]);
    try t.expectEqualStrings("  ⎿  sleep 600 · already finished", finished[1]);
    // An ID with no slot: the cell names it.
    try ui.askRoom();
    ui.asking(.{ .cancel = .{ .epoch = 9, .call = 9, .op = 9 } });
    try ui.update(.{ .bg_list = .{ .kind = .not_found } });
    try t.expectEqualStrings("  ⎿  bg-9-9-9 · cancel failed", (try committedRows(a, &ui, 60))[1]);
    // A refusal leaves every named task running.
    try ui.askRoom();
    ui.asking(.all);
    try ui.update(.{ .diagnostic = "TaskUnavailable" });
    const refused = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", refused[1]);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", refused), "Stop task"));
    // So does an error that ends the command without an answer.
    try ui.askRoom();
    ui.asking(.all);
    try ui.bgSettled();
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", (try committedRows(a, &ui, 60))[1]);
    // A listing answers a listing, not a cancel.
    try ui.askRoom();
    ui.asking(.list);
    try ui.update(.{ .bg_list = .{ .text = "bg 2/4 · main" } });
    try t.expect(mem.startsWith(u8, (try committedRows(a, &ui, 60))[0], "▸ bg 2/4"));
    // An accepted cancel revokes the staged task: it leaves its slot, and that is its stop.
    try ui.askRoom();
    ui.asking(.{ .cancel = staged });
    try ui.setTasks(.{ .rows = tasks[0..1], .total = 1 });
    try ui.update(.{ .bg_list = .{ .kind = .requested, .revoked = &.{staged} } });
    const revoked = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("  ⎿  make watch · stopped", revoked[1]);
    try t.expect(rowOf(revoked, "bg cancellation requested") != null);
    // Esc discards a staged task: it leaves its slot, then the runtime says so.
    tasks[1] = .{ .id = .{ .epoch = 1, .call = 3, .op = 1 }, .state = .staged, .timeout_s = 600 };
    tasks[1].preview("make check");
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    try ui.setTasks(.{ .rows = tasks[0..1], .total = 1 });
    try ui.update(.{ .bg_list = .{ .kind = .discarded, .revoked = &.{tasks[1].id} } });
    const discarded = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Stop task", discarded[0]);
    try t.expectEqualStrings("  ⎿  make check · stopped", discarded[1]);
    try t.expectEqual(3, discarded.len);
}

/// The live area as painted at `tick`, bottom-anchored in `win`.
fn liveRows(a: A, ui: *View, win: v.Window, tick: i64) ![]const []const u8 {
    ui.palette().canvas(win);
    const n = try ui.liveCells(a, win, tick);
    const out = try a.alloc([]const u8, n);
    for (out, win.height - n..) |*line, y| line.* = try rowText(a, win, @intCast(y));
    return out;
}

test "a lone call waits for a boundary, so a call in the next batch joins its group after a repaint" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try runCall(&ui, "a", "true", 0, "");
    try ui.update(.{ .published = @fromBackingInt(1) });
    // Painted between the batches: the live area shows the call, scrollback does not.
    try t.expectEqual(0, (try committedRows(a, &ui, 60)).len);
    try t.expect(rowOf(try liveRows(a, &ui, try testWindow(a, 60, 8), 1000), "Bash(true)") != null);
    try runCall(&ui, "b", "false", 1, "no\n");
    try ui.update(.{ .published = @fromBackingInt(2) });
    try t.expectEqual(0, (try committedRows(a, &ui, 60)).len);
    try ui.update(.{ .text = "Done." });
    const rows = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Ran 2 shell commands · 1 failed (ctrl+o to expand)", rows[0]);
    try t.expectEqualStrings("  ⎿  $ false · exit 1", rows[1]);
    try t.expectEqualStrings("     no", rows[2]);
    try t.expect(rowOf(rows, "Bash(") == null);
}

test "an open group keeps each failed call's label and tail while the next call runs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try runCall(&ui, "a", "make", 2, "e1\ne2\n");
    try ui.update(.{ .tool_call = .{ .call_id = "b", .args = .{ .command = "sleep 60" } } });
    try ui.update(.{ .tool_started = "b" });
    try ui.update(.{ .tool_preview = .{ .id = "b", .text = "tick\n", .total = 5 } });
    const got = try liveRows(a, &ui, try testWindow(a, 60, 12), 1000);
    const want = [_][]const u8{ "● Running 2 shell commands… · 1 failed", "  ⎿  $ make · exit 2", "     e1", "     e2", "  ⎿  $ sleep 60", "     tick", "" };
    try t.expectEqual(want.len, got.len);
    for (want, got) |line, row| try t.expectEqualStrings(line, row);
}

test "the Ctrl+O view shows every queued call" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .tool_call = .{ .call_id = "r", .args = .{ .command = "sleep 9" } } });
    try ui.update(.{ .tool_started = "r" });
    for ([_][]const u8{ "q0", "q1", "q2", "q3" }) |id| try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = try a.print("true {s}", .{id}) } } });
    ui.fold = .expanded;
    const w = try testWindow(a, 60, 30);
    try ui.transcript(a, w, 0);
    var queued: usize = 0;
    for (0..30) |y| {
        const text = try rowText(a, w, @intCast(y));
        queued += @intFromBool(mem.startsWith(u8, text, "○ Bash(true q"));
        try t.expect(mem.find(u8, text, "queued") == null);
    }
    try t.expectEqual(4, queued);
}

test "each /bg cancel gets its own answer; a request alone is no stop; an unrelated diagnostic answers nothing" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tasks: [2]rt.TaskView = undefined;
    const first: m.task.Id = .{ .epoch = 1, .call = 2, .op = 3 };
    const second: m.task.Id = .{ .epoch = 1, .call = 2, .op = 4 };
    tasks[0] = .{ .id = first, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    tasks[1] = .{ .id = second, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[1].preview("make watch");
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    for ([_]m.task.Id{ first, second }) |id| {
        try ui.askRoom();
        ui.asking(.{ .cancel = id });
    }
    try ui.update(.{ .diagnostic = "NotCommittedBoundary" });
    try t.expect(rowOf(try committedRows(a, &ui, 60), "Stop task") == null);
    // The first answer is the first request's, and only a request.
    try ui.update(.{ .bg_list = .{ .kind = .requested, .waiting = &.{first} } });
    const requested = try committedRows(a, &ui, 60);
    try t.expect(rowOf(requested, "Stop task") == null and rowOf(requested, "bg cancellation requested") != null);
    try ui.update(.{ .bg_list = .{ .kind = .not_found } });
    const refused = try committedRows(a, &ui, 60);
    try t.expectEqualStrings("● Stop task", refused[0]);
    try t.expectEqualStrings("  ⎿  make watch · cancel failed", refused[1]);
    try t.expectEqual(3, refused.len);
    // The first task stops: now its cell says so.
    tasks[0].state = .cancel_requested;
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    try ui.setTasks(.{ .rows = tasks[1..], .total = 1 });
    try ui.update(.{ .background_result = .{
        .id = "bg-1-2-3",
        .origin_head = @fromBackingInt(1),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 900,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    } });
    const stopped = try committedRows(a, &ui, 60);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", stopped), "Stop task"));
    try t.expect(rowOf(stopped, "  ⎿  sleep 600 · stopped") != null);
}

fn cancelledResult(id: []const u8) m.BackgroundResult {
    return .{
        .id = id,
        .origin_head = @fromBackingInt(1),
        .branch_ref = "",
        .status = .cancelled,
        .exit_code = null,
        .duration_ms = 900,
        .observed_bytes = 0,
        .saved_bytes = 0,
        .archive = null,
        .log_incomplete = false,
    };
}

test "two cancels of one task leave one stop-task cell and nothing waiting" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tasks: [1]rt.TaskView = undefined;
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 2, .op = 3 }, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    for (0..2) |_| {
        try ui.askRoom();
        ui.asking(.{ .cancel = tasks[0].id });
        try ui.update(.{ .bg_list = .{ .kind = .requested, .waiting = &.{tasks[0].id} } });
    }
    try ui.setTasks(.{});
    try ui.update(.{ .background_result = cancelledResult("bg-1-2-3") });
    const rows = try committedRows(a, &ui, 60);
    try t.expectEqual(1, mem.count(u8, try mem.join(a, "\n", rows), "Stop task"));
    try t.expect(rowOf(rows, "  ⎿  sleep 600 · stopped") != null);
    try t.expectEqual(0, ui.stopping.count());
}

test "a task ready before the cancel's answer still waits for its result" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    var tasks: [1]rt.TaskView = undefined;
    tasks[0] = .{ .id = .{ .epoch = 1, .call = 2, .op = 3 }, .state = .running, .timeout_s = 600, .start_ms = 0 };
    tasks[0].preview("sleep 600");
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    try ui.askRoom();
    ui.asking(.{ .cancel = tasks[0].id });
    // The worker saw the stop and finished before the runtime answered.
    tasks[0].state = .ready;
    try ui.setTasks(.{ .rows = &tasks, .total = tasks.len });
    try ui.update(.{ .bg_list = .{ .kind = .requested, .waiting = &.{tasks[0].id} } });
    try t.expect(rowOf(try committedRows(a, &ui, 60), "Stop task") == null);
    try ui.setTasks(.{});
    try ui.update(.{ .background_result = cancelledResult("bg-1-2-3") });
    const rows = try committedRows(a, &ui, 60);
    try t.expect(rowOf(rows, "  ⎿  sleep 600 · stopped") != null);
    try t.expect(rowOf(rows, "already finished") == null);
    try t.expectEqual(0, ui.stopping.count());
}

test "short task dock reserves a plain line for the hidden remainder" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 108, 8);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .tasks = fourTasks() };
    ui.palette().canvas(w);
    try ui.taskRows(a, w, Dock.layout(4, &ui, 0, 1), 10000);
    try t.expectEqualStrings("+2", try rowText(a, w, 3));
}

test "task dock counts all tasks beyond the first four even with room to spare" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 108, 12);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var tasks: [7]rt.TaskView = undefined;
    for (&tasks, 0..) |*task, i| task.* = .{ .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 300 };
    for ([_]usize{ 5, 7, 107 }) |total| {
        try ui.setTasks(.{ .rows = tasks[0..@min(tasks.len, total)], .total = total });
        const dock = Dock.layout(10, &ui, 0, 1);
        try t.expectEqual(total, dock.count);
        try t.expectEqual(5, dock.rows);
        ui.palette().canvas(w);
        try ui.taskRows(a, w, dock, 10000);
        for (tasks[0..4], 5..) |task, row| try t.expect(mem.find(u8, try rowText(a, w, @intCast(row)), try task.id.text(a)) != null);
        try t.expectEqualStrings(try a.print("+{d}", .{total - 4}), try rowText(a, w, 9));
    }
}

/// Six live tasks with the archive cases the dock must tell apart.
fn archiveTasks() [6]rt.TaskView {
    const cases = [_]m.task.Progress{
        // Exact fit at EOF: no cut.
        .{ .observed_bytes = 9, .saved_bytes = 9 },
        // One byte over the per-task limit.
        .{ .observed_bytes = 10, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .log_incomplete = true },
        // The live total was spent before this task's first byte.
        .{ .observed_bytes = 5, .saved_bytes = 0, .cut = .archive_total, .cut_offset = 0, .log_incomplete = true },
        .{ .observed_bytes = 4, .archive_error = .open, .log_incomplete = true },
        // A sync failure after a cut keeps both labels.
        .{ .observed_bytes = 20, .saved_bytes = 9, .cut = .archive_max, .cut_offset = 9, .archive_error = .sync, .log_incomplete = true },
        // Equal counts, still incomplete.
        .{ .observed_bytes = 4, .saved_bytes = 4, .archive_error = .sync, .log_incomplete = true },
    };
    var tasks: [6]rt.TaskView = undefined;
    for (&tasks, cases, 0..) |*task, p, i| {
        task.* = .{ .id = .{ .epoch = 12, .call = 3, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 300, .start_ms = 1000, .progress = p };
        task.preview("make");
    }
    return tasks;
}

test "dock rows show saved and observed bytes, each cut with its offset and an I/O failure apart from it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const want = [_][]const u8{
        "saved 9/9 B",
        "saved 9/10 B · cut archive_max at byte 9 (incomplete)",
        "saved 0/5 B · cut archive_total at byte 0 (incomplete)",
        "saved 0/4 B · archive I/O failure: open (incomplete)",
        "saved 9/20 B · cut archive_max at byte 9 · archive I/O failure: sync (incomplete)",
        "saved 4/4 B · archive I/O failure: sync (incomplete)",
    };
    // On a narrow row a cut or failure keeps its labels and drops the counts.
    const brief = [_][]const u8{
        "saved 9/9 B",
        "cut archive_max@9",
        "cut archive_total@0",
        "I/O failure: open",
        "cut archive_max@9 · I/O failure: sync",
        "I/O failure: sync",
    };
    const all = archiveTasks();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for ([_]usize{ 0, 2 }) |from| {
        try ui.setTasks(.{ .rows = all[from..][0..4], .total = 4 });
        for ([_]u16{ 160, 60 }) |cols| {
            const w = try testWindow(a, cols, 6);
            ui.palette().canvas(w);
            const d = Dock.layout(5, &ui, 0, 1);
            try ui.taskRows(a, w, d, 10000);
            for (0..4) |i| {
                const row = try rowText(a, w, d.top + @as(u16, @intCast(i)));
                const text = if (cols == 60) brief[from + i] else want[from + i];
                try t.expect(mem.find(u8, row, text) != null);
                // A narrow row keeps the state word and drops the command and static timeout.
                try t.expect(mem.find(u8, row, if (cols == 60) "  waiting  " else "make  waiting · timeout 300s") != null);
                const p = all[from + i].progress.?;
                const color = if (p.archive_error != null) ui.palette().@"error" else if (p.cut != null) ui.palette().warning else ui.palette().muted;
                try t.expectEqual(color, w.readCell(@intCast(theme.width(row[0..mem.find(u8, row, text).?])), d.top + @as(u16, @intCast(i))).?.style.fg);
            }
        }
    }
    // Restored results replay their own facts, whatever the limits are now.
    for (all) |task| try ui.update(.{ .background_result = .{
        .id = try task.id.text(a),
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 9,
        .observed_bytes = task.progress.?.observed_bytes,
        .saved_bytes = task.progress.?.saved_bytes,
        .cut = task.progress.?.cut,
        .cut_offset = task.progress.?.cut_offset,
        .archive_error = task.progress.?.archive_error,
        .archive = null,
        .log_incomplete = task.progress.?.log_incomplete,
    } });
    for (all, want) |task, text| {
        const b = ui.settled(task.id).?;
        try t.expectEqualStrings(text, try archiveText(a, b.bg.?, false));
        try t.expect(mem.find(u8, b.doc.text.items, text) != null);
    }
}

test "a narrow busy dock row keeps a cut and an I/O failure whole before its clock" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const all = archiveTasks();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.setTasks(.{ .rows = all[4..5], .total = 1 });
    const d = Dock.layout(2, &ui, 0, 1);
    const tick = 1000 + 299_000;
    const w = try testWindow(a, 60, 3);
    ui.palette().canvas(w);
    try ui.taskRows(a, w, d, tick);
    try t.expect(mem.find(u8, try rowText(a, w, d.top), "running  cut archive_max@9 · I/O failure: sync") != null);
    // With room for both labels, the clock stays.
    const wide = try testWindow(a, 80, 3);
    ui.palette().canvas(wide);
    try ui.taskRows(a, wide, d, tick);
    try t.expect(mem.find(u8, try rowText(a, wide, d.top), "running 4m59s/300s  cut archive_max@9 · I/O failure: sync") != null);
}

test "a staged or unknown row without facts shows its state, not 0/0" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tasks = archiveTasks();
    tasks[0] = .{ .id = tasks[0].id, .state = .staged, .timeout_s = 300 };
    tasks[1] = .{ .id = tasks[1].id, .state = .unknown, .timeout_s = 300 };
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try ui.setTasks(.{ .rows = tasks[0..2], .total = 2, .unknown = 1 });
    const w = try testWindow(a, 100, 4);
    ui.palette().canvas(w);
    const d = Dock.layout(3, &ui, 0, 1);
    try ui.taskRows(a, w, d, 10000);
    for ([_][]const u8{ "staged · timeout 300s", "unknown" }, 0..) |state, i| {
        const row = try rowText(a, w, d.top + @as(u16, @intCast(i)));
        try t.expect(mem.find(u8, row, state) != null and mem.find(u8, row, "saved") == null and mem.find(u8, row, "0/0") == null);
    }
}

test "task rows read the saved prefix by full ID, never discarded bytes or another task's file" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var tasks = archiveTasks();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    ui.session_dir = tmp.dir;
    var path: [128]u8 = undefined;
    const name = try m.task.archivePath(&path, try tasks[1].id.text(a));
    try tmp.dir.createDirPath(t.io, "artifacts/bg");
    // Nine saved bytes, then bytes a replaced file holds past the prefix.
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "ABCDEFGH\nDISCARDED\n" });
    try ui.setTasks(.{ .rows = tasks[0..2], .total = 2, .version = 1 });
    ui.refreshTails(a, 5000);
    try t.expectEqualStrings("ABCDEFGH", ui.taskTail(tasks[1].id));
    try t.expectEqualStrings("ABCDEFGH\n", try ui.followTask(a, tasks[1].id, 5000));
    // Only the observed count grows: the tail stays, the facts move.
    tasks[1].progress.?.observed_bytes = 90_000;
    try ui.setTasks(.{ .rows = tasks[0..2], .total = 2, .version = 2 });
    try t.expectEqualStrings("ABCDEFGH\n", try ui.followTask(a, tasks[1].id, 6000));
    try t.expectEqual(90_000, ui.findTask(tasks[1].id).?.progress.?.observed_bytes);
    // The slot's next occupant has another ID and never borrows this file.
    var reused = tasks[1];
    reused.id.op = 99;
    try ui.setTasks(.{ .rows = &.{ tasks[0], reused }, .total = 2, .version = 3 });
    ui.refreshTails(a, 7000);
    try t.expectEqualStrings("", ui.taskTail(reused.id));
    try t.expectEqualStrings("", try ui.followTask(a, tasks[1].id, 7000));
    // Settled, the result's own verified file is read, up to its saved prefix.
    try ui.update(.{ .background_result = .{
        .id = try tasks[1].id.text(a),
        .origin_head = @fromBackingInt(@intCast(1)),
        .branch_ref = "",
        .status = .exited,
        .exit_code = 0,
        .duration_ms = 9,
        .observed_bytes = 90_001,
        .saved_bytes = 9,
        .cut = .archive_max,
        .cut_offset = 9,
        .archive = name,
        .log_incomplete = true,
    } });
    try t.expectEqualStrings("ABCDEFGH\n", try ui.followTask(a, tasks[1].id, 9000));
}

test "the task window is copied, not borrowed, and the dock comes only from the first slot" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var rows: [150]rt.TaskView = undefined;
    for (&rows, 0..) |*task, i| task.* = .{ .slot = @intCast(i), .id = .{ .epoch = 1, .call = 1, .op = @intCast(i + 1) }, .state = .running, .timeout_s = 60 };
    try ui.setTasks(.{ .rows = rows[0..100], .total = 150, .next = 100, .version = 1 });
    try t.expect(ui.window_len == 100 and ui.window_next == 100 and ui.hidden_tasks == 146);
    rows[0].id.op = 250; // the runtime reuses its buffer
    try t.expectEqual(1, ui.window[0].id.op);
    try t.expectEqual(1, ui.tasks[0].?.id.op);
    // Progress asks for the next window; the dock keeps the first rows.
    ui.task_cursor = 100;
    try ui.setTasks(.{ .cursor = 100, .rows = rows[100..150], .total = 150, .version = 2 });
    try t.expect(ui.window_len == 50 and ui.window_cursor == 100 and ui.window_next == null);
    try t.expectEqual(1, ui.tasks[0].?.id.op);
    try t.expectEqual(1, ui.task_version);
    // A refresh of the first window from the owner leaves Progress's window alone.
    try ui.setTasks(.{ .rows = rows[0..100], .total = 150, .next = 100, .version = 3 });
    try t.expect(ui.window_cursor == 100 and ui.window[0].id.op == 101 and ui.task_version == 3);
}
