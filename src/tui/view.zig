//! Frontend projection only. Runtime events remain authoritative. Rows cache byte offsets;
//! an anchor survives appended blocks and reflow, not just a distance from the live tail.

const std = @import("std");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const Selection = @import("selection.zig");
const i18n = @import("i18n.zig");
const theme = @import("theme.zig");
const cells = @import("cells.zig");
const Popup = @import("slash.zig").Popup;
const UsageRow = @import("panel/report.zig").Row;
const Block = cells.Block;
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;

const View = @This();

/// A held log line, worded as std.log words it.
pub const Notice = struct { level: std.log.Level, text: []const u8, kind: enum { text, api_unconfirmed } = .text };
pub const Prompt = enum { exit_again, editor_limit, paste_limit, verify, invalid, branch_usage, no_name, skill_hint, no_skills, pager_usage, image_usage, copy_usage };
pub const frame_ms = @import("ui.zig").frame_ms;
const Bytes = std.ArrayList(u8);

pub fn put(a: A, b: *Bytes, s: []const u8) !void {
    b.clearRetainingCapacity();
    try b.appendSlice(a, s);
}

const Viewport = @import("viewport.zig");

/// A background task's command, kept after its slot settles.
const Title = struct { id: m.task.Id, command: [160]u8 };

a: A,
io: Io,
host: []const u8,
/// Whether Markdown images are read from disk; the /resume preview only names them.
read_images: bool = true,
feedback: Bytes = .empty,
feedback_id: usize = 0,
home_dir: []const u8 = "",
role: m.Role = .agent,
version: []const u8 = "",
selection_info: @import("panel/status.zig").Data = .{},
session_id: []const u8 = "",
session_name: Bytes = .empty,
model: []const u8,
usage_rows: std.ArrayList(UsageRow) = .empty,
effort: []const u8,
branch: Bytes = .empty,
mutex: Io.Mutex = .init,
blocks: std.ArrayList(Block) = .empty,
// Chronological Bash ordinals stay valid across block reallocations and reflow.
calls: std.ArrayList(usize) = .empty,
serial: usize = 0,
// Publication seals streamed cells; the following answer finishes them in place.
streams: struct {
    assistant: ?usize = null,
    thought: ?usize = null,
    sealed_assistant: ?usize = null,
    sealed_thought: ?usize = null,
} = .{},
running: ?usize = null,
movable: ?rt.Movable = null,
tmux: bool = false,
published_upto: usize = 0,
head: ?m.NodeId = null,
/// The runtime `restore` read, which delivers each turn's files to this view.
owner: ?*rt = null,
can_task: bool = false,
/// The head whose files were appended last, so a turn shows them once.
files_head: ?m.NodeId = null,
/// Files delivered while their turn still works, shown once it has ended.
held: ?struct { head: m.NodeId, files: cells.Files } = null,
/// Log lines held before the TUI started, shown under the header.
notices: []const Notice = &.{},
/// The interface language.
lang: m.Language = .en,
file_turn: usize = 0,
turn_start: usize = 0,
batch_start: usize = 0,
ready: bool = false,
status: std.meta.Tag(m.ProgramStatus) = .idle,
state_record: Bytes = .empty,
cwd: Bytes = .empty,
cwd_dirty: bool = false,
/// Not yet sent: a turn ended, and another may still follow at once.
alert: ?@import("alert.zig") = null,
/// When the first of the turns that followed one another at once began.
alert_since: i64 = 0,
pending: Bytes = .empty,
/// Inside tmux: the newest copy, until the TTY hands it to `tmux load-buffer`.
tmux_copy: ?[]const u8 = null,
previews: @import("previews.zig") = .{},
hint: Bytes = .empty,
prompt: ?Prompt = null,
problem: Bytes = .empty,
done_msg: Bytes = .empty,
unknown_effects: usize = 0,
unknown_bg: usize = 0,
bg_count: usize = 0,
/// The dock: the highest priority rows of the first owner window.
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
hidden_states: StateCounts = .initFill(0),
retry_reason: Bytes = .empty,
budget: m.Budget = .{},
queued: usize = 0,
steering: rt.SteeringView = .{},
wire: []const u8 = "offline",
seq: u64 = 0,
began: i64 = 0,
turn: @import("turn_status.zig") = .{},
reduced_motion: bool = false,
twelve_hour: bool = false,
zone: ?*const std.Tz = null,
retry_at: i64 = 0,
retry_n: u8 = 0,
retry_max: u8 = 0,
/// The model's plan, `working/todo.md`, read after each Bash call settles.
todo: @import("todo.zig") = .{},
/// The session directory, for background archive tails; null in tests.
session_dir: ?Io.Dir = null,
titles: std.ArrayList(Title) = .empty,
/// `/bg` commands the runtime accepted and has not answered, oldest first.
/// It answers them in order.
asked: std.ArrayList(Asked) = .empty,
/// Tasks whose cancellation was accepted, once each, until its result
/// arrives or a restore finds it gone.
stopping: std.AutoHashMapUnmanaged(m.task.Id, void) = .empty,

// The owner publishes invalidations under mutex. Only the TTY consumes them;
// an unpublished /resume preview has its own private View until handoff.
changes: struct { first: usize = std.math.maxInt(usize), reset: bool = false, close_pane: bool = false, close: ?cells.Surface = null, window: bool = false } = .{},
ui: struct {
    /// Borrowed only while painting the real window.
    hits: ?*@import("hit.zig").Map = null,
    active: theme.Active = .{},
    link_pool: Doc.LinkPool = .{},
    /// Another view's pool to intern links in, one that outlives this view's
    /// painted cells: the /resume preview's links stay readable after it closes.
    borrowed_links: ?*Doc.LinkPool = null,
    fullscreen: bool = false,
    pane: ?struct {
        content: union(enum) { reader: @import("panel/reader.zig"), progress: @import("panel/progress.zig") },
        chat_focused: bool = false,
        /// The last frame painted an overlay instead of the pane.
        covered: bool = false,
    } = null,
    chat: Viewport = .{ .surface = .chat },
    transcript: Viewport = .{ .surface = .transcript },
    progress: Viewport = .{ .surface = .progress },
    layout: ?struct { key: Viewport.Layout, count: usize, wraps_valid: bool = true, hint_until: ?i64 = null } = null,
    // The primary screen owns rows before commit. Lineage requires publication.
    commit: struct { block: usize = 0, row: usize = 0 } = .{},
    live_top: u16 = 0, // first row of the bottom chrome
    live_rows: u16 = 0, // transcript rows at the top of the sheet
    /// The `/` popup above the composer.
    slash: Popup = .{},
    /// The `@` list, in the same place.
    files: @import("file_picker.zig").Picker = .{},
    popup_rows: u16 = 0, // rows of the popup in the last live frame
    /// Archive tails for the dock and the Progress follow view.
    tails: [4]struct { id: ?m.task.Id = null, line: [160]u8 = @splat(0), at: i64 = 0 } = @splat(.{}),
    followed: struct { id: ?m.task.Id = null, raw: std.ArrayList(u8) = .empty, at: i64 = 0 } = .{},
    command_visible: bool = false, // chat painted the open group's $ cmd row
    /// The call an open group's hint shows, and since when.
    hint_call: struct { serial: usize = 0, at: i64 = 0 } = .{},
} = .{},

pub fn links(s: *View) Doc.Links {
    return .{ .a = s.a, .pool = s.ui.borrowed_links orelse &s.ui.link_pool, .host = s.host, .cwd = s.cwd.items };
}

pub fn palette(s: *const View) *const theme.Palette {
    return &s.ui.active.colors;
}

pub fn now(s: *const View) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}

pub const StateCounts = std.enums.EnumArray(@FieldType(rt.TaskView, "state"), usize);
pub const DockTasks = [4]?rt.TaskView;

pub const Asked = @FieldType(rt.Command, "bg");

pub fn closePane(s: *View) void {
    if (s.ui.pane) |*p| switch (p.content) {
        .reader => |*file| file.deinit(s.a),
        .progress => s.task_cursor = 0,
    };
    s.ui.pane = null;
}

pub fn progressPane(s: *const View) bool {
    return s.ui.pane != null and s.ui.pane.?.content == .progress;
}

/// The task window the Progress pane lists, else the first. TTY only.
pub fn paneWindow(s: *const View) u32 {
    return if (s.progressPane()) s.ui.pane.?.content.progress.cursor else 0;
}

/// Progress is beside the chat in this frame, so the chat drops the dock.
pub fn progressShown(s: *const View) bool {
    return s.progressPane() and !s.ui.pane.?.covered;
}

pub const pane_min = 121;

pub fn chatCols(s: *const View, cols: u16) u16 {
    if (s.ui.pane == null or cols < pane_min) return cols;
    // Reserve the divider, a space and at least 56 columns for the pane.
    return @min(cols - 58, @as(u32, cols) * 55 / 100);
}

pub fn deinit(s: *View) void {
    s.closePane();
    s.clearHistory();
    s.previews.deinit(s.a);
    s.ui.link_pool.deinit(s.a);
    s.session_name.deinit(s.a);
    if (s.tmux_copy) |text| s.a.free(text);
    s.feedback.deinit(s.a);
    s.blocks.deinit(s.a);
    s.calls.deinit(s.a);
    s.titles.deinit(s.a);
    s.asked.deinit(s.a);
    s.stopping.deinit(s.a);
    s.ui.followed.raw.deinit(s.a);
    s.usage_rows.deinit(s.a);
    inline for (.{ "state_record", "branch", "cwd", "pending", "hint", "problem", "done_msg", "retry_reason" }) |f| @field(s, f).deinit(s.a);
}

pub fn clearHistory(s: *View) void {
    UsageRow.clear(&s.usage_rows, s.a);
    s.changes = .{ .reset = true, .window = s.changes.window };
    for (s.blocks.items) |*b| {
        s.previews.retire(&b.doc.media_cache);
        b.free(s.a);
    }
    s.blocks.clearRetainingCapacity();
    s.calls.clearRetainingCapacity();
    s.turn_start = 0;
    s.turn = .{};
    s.batch_start = 0;
    s.unknown_effects = 0;
    s.unknown_bg = 0;
    s.bg_count = 0;
    s.tasks = @splat(null);
    s.hidden_tasks = 0;
    s.hidden_states = .initFill(0);
    s.steering = .{};
    s.queued = 0;
    s.done_msg.clearRetainingCapacity();
    s.published_upto = 0;
    s.streams = .{};
    s.running = null;
    s.movable = null;
    s.files_head = null;
    s.dropHeld();
    s.todo.deinit(s.a);
}

pub fn block(s: *View, k: cells.Kind, text: []const u8, staged: bool) !usize {
    s.serial += 1;
    var b: Block = .{ .serial = s.serial, .turn = s.file_turn, .kind = k, .staged = staged };
    errdefer b.free(s.a);
    if (k == .user or k == .thought or k == .divider or k == .effects or k == .interruption or k == .background or k == .summary or k == .exported) b.doc.mode = .prose;
    if (k == .assistant or k == .image) {
        b.doc.mode = .markdown;
        b.doc.preview = k == .image;
        b.doc.media_cache = .{ .io = if (s.read_images) s.io else null };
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
    s.invalidate(i);
    return i;
}

pub fn previewImage(s: *View, path: []const u8) !void {
    _ = try s.block(.image, path, false);
    s.ui.chat.end();
}

pub fn callAt(s: *const View, ordinal: usize) *const Block {
    return &s.blocks.items[s.calls.items[ordinal]];
}

pub fn clearFeedback(s: *View) void {
    s.feedback_id +%= 1;
    s.feedback.clearRetainingCapacity();
    if (s.prompt == .copy_usage) s.prompt = null;
}

pub fn words(s: *const View) *const i18n.Strings.Chat {
    return &i18n.of(s.lang).chat;
}

pub fn note(s: *View, text: []const u8) !void {
    s.clearFeedback();
    s.prompt = null;
    try put(s.a, &s.hint, text);
}

pub fn clearHint(s: *View) void {
    s.hint.clearRetainingCapacity();
    s.prompt = null;
}

pub fn notify(s: *View, key: Prompt) !void {
    const message = switch (key) {
        inline else => |k| @field(s.words(), @tagName(k)),
    };
    if (key == .copy_usage) try s.showFeedback(message) else try s.note(message);
    s.prompt = key;
}

pub fn noteError(s: *View, err: anyerror) !void {
    const text = try @import("turn_status.zig").substitute(s.a, s.words().failed_with, @errorName(err));
    defer s.a.free(text);
    try s.note(text);
}

pub fn showError(s: *View, err: anyerror) !void {
    const text = try @import("turn_status.zig").substitute(s.a, s.words().failed_with, @errorName(err));
    defer s.a.free(text);
    try s.showFeedback(text);
}

/// A log line as a transcript cell.
pub fn logLine(s: *View, n: Notice) !void {
    const i = try s.block(.effects, switch (n.kind) {
        .text => n.text,
        .api_unconfirmed => s.words().api_warning,
    }, false);
    s.blocks.items[i].level = n.level;
}

pub fn showFeedback(s: *View, text: []const u8) !void {
    s.clearFeedback();
    try s.feedback.appendSlice(s.a, text);
}

pub fn enqueueCopy(s: *View, text: []const u8) !void {
    if (!s.tmux) return s.enqueueOsc52(text);
    if (text.len > proto.max_clipboard) return error.ClipboardTooLarge;
    const owned = try s.a.dupe(u8, text);
    if (s.tmux_copy) |older| s.a.free(older);
    s.tmux_copy = owned;
}

pub fn enqueueOsc52(s: *View, text: []const u8) !void {
    const record = try proto.clipboard(s.a, text);
    defer s.a.free(record);
    try s.pending.appendSlice(s.a, record);
}

pub fn copy(s: *View, text: []const u8) !void {
    if (text.len == 0) return s.showFeedback(i18n.of(s.lang).viewer.nothing_to_copy);
    s.enqueueCopy(text) catch |err| switch (err) {
        error.ClipboardTooLarge => return s.showFeedback(i18n.of(s.lang).viewer.copy_limit),
        else => return err,
    };
    const msg = try @import("turn_status.zig").counted(s.a, i18n.of(s.lang).viewer.copied, try std.unicode.utf8CountCodepoints(text));
    defer s.a.free(msg);
    try s.showFeedback(msg);
}

pub fn copySelection(s: *View, src: anytype, span: *Selection) !void {
    var out = (span.range orelse return).extract(s.a, src) catch |err| switch (err) {
        error.ClipboardTooLarge => return s.showFeedback(i18n.of(s.lang).viewer.copy_limit),
        else => return err,
    };
    defer out.deinit(s.a);
    if (out.items.len == 0) {
        span.range = null;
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
    if (size > proto.max_clipboard) return s.showFeedback(i18n.of(s.lang).viewer.copy_limit);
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
            try s.showFeedback(s.words().no_result);
        } else if (b.log_incomplete) {
            try s.showFeedback(s.words().copy_incomplete);
        } else if (b.archive != null) return b else try s.copyDoc(&b.doc, b.doc.text.items);
    } else try s.showFeedback(s.words().no_bash);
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
        return s.copyDoc(&b.doc, @import("markdown.zig").lastCode(text) orelse return s.showFeedback(s.words().no_code));
    }
    return s.showFeedback(s.words().no_answer);
}

pub fn emitStatus(s: *View) !void {
    if (!s.ready) return;
    try s.pending.appendSlice(s.a, s.state_record.items);
}

pub fn dropHeld(s: *View) void {
    if (s.held) |*h| h.files.deinit(s.a);
    s.held = null;
}

pub fn cellCtx(s: *const View, vp: *const Viewport, a: A, tick: i64) cells.Ctx {
    const cwd = s.shortCwd(a) catch "";
    return .{ .gpa = s.a, .a = a, .pal = s.palette(), .links = @constCast(s).links(), .tick = tick, .home = s.home_dir, .blocks = s.blocks.items, .fold = vp.fold, .full = s.ui.fullscreen and vp.surface == .chat, .paths = if (vp.surface != .progress) s.ui.hits else null, .hits = if (vp.surface == .chat) s.ui.hits else null, .sharp = if (s.ui.fullscreen and vp.surface == .chat) .{ .previews = &@constCast(s).previews, .gpa = s.a, .frame = a } else null, .surface = vp.surface, .thinking = vp.thinking, .lang = s.lang, .head = .{
        .role = s.role,
        .version = s.version,
        .model = Doc.single(a, s.model) catch "",
        .effort = Doc.single(a, s.effort) catch "",
        .cwd = cwd,
        .branch = Doc.single(a, s.branch.items) catch "",
    } };
}

pub fn shortCwd(s: *const View, a: A) ![]const u8 {
    const cwd = try Doc.single(a, s.cwd.items);
    if (command.under(cwd, s.home_dir)) |rest| return a.print("~{s}", .{rest});
    return cwd;
}

// A block edit invalidates its own row identities and can move every later
// block, even if the number of rows stays the same. Do not invalidate history.
pub fn invalidate(s: *View, index: usize) void {
    s.changes.first = @min(s.changes.first, index);
}

fn surface(s: *View, which: cells.Surface) *Viewport {
    return switch (which) {
        .chat => &s.ui.chat,
        .transcript => &s.ui.transcript,
        .progress => &s.ui.progress,
    };
}

pub fn matchesLayout(s: *const View, vp: *const Viewport) bool {
    const layout = s.ui.layout orelse return false;
    return std.meta.eql(layout.key, vp.key(vp.selection.port.cols()));
}

pub fn current(s: *const View, vp: *const Viewport) bool {
    return s.matchesLayout(vp) and s.ui.layout.?.wraps_valid;
}

/// A surface switch ends the old selection. Inline commits only invalidate wraps.
pub fn forgetLayout(s: *View) void {
    const layout = s.ui.layout orelse return;
    s.surface(layout.key.surface).selection.clear();
    s.ui.layout = null;
}

/// Under mutex before input or paint. Consume each notification for all surfaces.
pub fn syncUi(s: *View) !void {
    const changes = s.changes;
    s.changes = .{};
    if (changes.close_pane) s.closePane();
    if (changes.window) s.task_cursor = s.paneWindow();
    if (changes.reset) {
        s.ui.layout = null;
        s.ui.commit = .{};
        s.ui.chat.reset();
        s.ui.transcript.reset();
        s.ui.progress.reset();
        return;
    }
    if (changes.close) |which| {
        if (s.ui.layout) |l| if (l.key.surface == which) {
            s.ui.layout = null;
        };
        s.surface(which).reset();
    }
    if (changes.first == std.math.maxInt(usize)) return;
    const blocks = s.blocks.items;
    const first = @min(changes.first, blocks.len);
    const folded = cells.Bash.dirtyStart(blocks, first);
    for ([_]*Viewport{ &s.ui.chat, &s.ui.transcript, &s.ui.progress }) |vp| {
        vp.invalidate(blocks, if (vp.fold == .expanded) first else folded);
    }
    const layout = s.ui.layout orelse return;
    const owner = s.surface(layout.key.surface);
    if (s.selectionChanged(owner)) {
        owner.selection.clear();
        try s.showFeedback(s.words().selection_changed);
    }
}

/// Reports and mouse events can both move a selection into the dirty suffix.
pub fn selectionChanged(s: *const View, vp: *const Viewport) bool {
    const sel = &vp.selection;
    const last = if (sel.range) |span| span.ordered().focus else sel.press orelse return false;
    if (vp.laid_blocks == 0) return true;
    const b = &s.blocks.items[vp.laid_blocks - 1];
    return last.row >= b.first_row + b.published.height;
}

/// Locate a measured row without scanning history for every line of a copy.
pub fn blockAt(s: *const View, vp: *const Viewport, index: usize) ?usize {
    var lo: usize = 0;
    var hi = @min(s.blocks.items.len, vp.laid_blocks);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (s.blocks.items[mid].first_row <= index) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const b = &s.blocks.items[lo - 1];
    return if (index - b.first_row < b.published.height) lo - 1 else null;
}

pub const Rows = struct {
    view: *const View,
    vp: *const Viewport,

    pub fn selectionRow(src: Rows, index: usize) ?Selection.Row {
        const s = src.view;
        const vp = src.vp;
        if (!s.current(vp) or index >= vp.selection.port.total) return null;
        const b = &s.blocks.items[s.blockAt(vp, index) orelse return null];
        var buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        return cells.selectable(b, s.cellCtx(vp, fba.allocator(), 0), vp.selection.port.cols(), index - b.first_row) catch null;
    }
};

pub fn rows(s: *const View, vp: *const Viewport) Rows {
    return .{ .view = s, .vp = vp };
}

test {
    _ = @import("view_test.zig");
}
