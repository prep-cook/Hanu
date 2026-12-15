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
const media = @import("media.zig");
const Editor = @import("input.zig").Editor;
const A = std.mem.Allocator;
const Io = std.Io;
const mem = std.mem;
const View = @This();

const Bytes = std.ArrayList(u8);

fn put(a: A, b: *Bytes, s: []const u8) !void {
    b.clearRetainingCapacity();
    try b.appendSlice(a, s);
}

const Kind = enum { user, assistant, thought, bash, divider, image, effects, interruption, background };

// Only the first call owns the title and earlier summary. Other calls can
// contribute zero rows, but retain their own document, ID and log ordinal.
const Issue = enum {
    nonzero,
    timed_out,
    cancelled,
    no_exit,
    unknown,
    incomplete,

    fn label(i: Issue) []const u8 {
        return switch (i) {
            .nonzero => "exit≠0",
            .timed_out => "timeout",
            .cancelled => "cancelled",
            .no_exit => "no exit",
            .unknown => "unknown",
            .incomplete => "incomplete",
        };
    }
};

const Group = struct {
    calls: usize = 0,
    ms: u64 = 0,
    running: usize = 0,
    queued: usize = 0,
    not_started: usize = 0,
    issues: std.enums.EnumArray(Issue, usize) = .initFill(0),
    earlier: usize = 0,
    earlier_ok: usize = 0,
    earlier_nonzero: usize = 0,

    fn active(g: Group) bool {
        return g.running != 0 or g.queued != 0;
    }

    fn include(g: *Group, b: *const Block, tick: i64) void {
        g.calls += 1;
        g.ms +|= b.elapsed(tick);
        if (b.log_incomplete) g.issues.getPtr(.incomplete).* += 1;
        if (b.issue()) |i| g.issues.getPtr(i).* += 1;
        switch (b.state) {
            .running => g.running += 1,
            .queued => g.queued += 1,
            .not_started => g.not_started += 1,
            else => {},
        }
    }
};

const Role = enum { single, hidden, recent, row, expanded };

const Block = struct {
    kind: Kind,
    first_row: usize = 0,
    full_lines: ?usize = null,
    original_user: ?[]const u8 = null,
    ordinal: usize = 0,
    serial: usize = 0, // stable across reordering and reuse of advisory IDs
    base: []const u8 = "",
    logical_lines: usize = 0,
    skip: usize = 0,
    prefix_dirty: bool = false,
    preview: Bytes = .empty,
    preview_x: u16 = 0,
    preview_cols: ?u16 = null,
    doc: Doc = .{},
    id: []const u8 = "",
    cmd: []const u8 = "",
    state: m.CallState = .queued,
    expanded: bool = false,
    log_incomplete: bool = false,
    archive: ?[]const u8 = null,
    code: ?u8 = null,
    total: u64 = 0,
    ms: u64 = 0,
    since: i64 = 0,
    timeout: u32 = 120,
    staged: bool = false,
    incomplete: bool = false,
    edit_warning: bool = false,
    group: Group = .{},
    role: Role = .single,
    last: bool = true,
    pin: ?usize = null,
    // Measured identity of the last published row range, not a second layout.
    published: struct { header: usize = 0, first_body: usize = 0, height: usize = 0 } = .{},

    fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
        a.free(b.base);
        if (b.original_user) |text| a.free(text);
        b.preview.deinit(a);
        if (b.archive) |path| a.free(path);
    }

    fn lines(b: *const Block) usize {
        if (b.doc.text.items.len == 0) return 0;
        const n = b.doc.rows.items.len;
        return if (n > 0 and mem.endsWith(u8, b.doc.text.items, "\n") and b.doc.rows.items[n - 1].start == b.doc.text.items.len) n - 1 else n;
    }

    fn bodyCount(b: *const Block) usize {
        return b.bodyFor(b.lines());
    }

    fn bodyFor(b: *const Block, n: usize) usize {
        if (b.kind == .thought and !b.expanded) return 0;
        if (b.kind != .bash) return n;
        if (b.role == .hidden or b.state == .not_started or b.state == .queued) return 0;
        if (b.role == .single and b.expanded) return n;
        const limit: usize = if (b.hard()) 4 else if (b.state == .running) 5 else if (b.role == .single and (b.full_lines orelse n) <= 3 and b.archive == null) n else 0;
        // Pin only when the existing tail can no longer show this byte. A
        // drag inside the tail must not insert older rows under the pointer.
        if (b.pin) |off| if (n > limit and (limit == 0 or n > b.doc.rows.items.len or off < b.doc.rows.items[n - limit].start)) return n;
        return @min(n, limit);
    }

    fn bodyRows(b: *const Block) []const Doc.Row {
        const n = b.lines();
        return b.doc.rows.items[n - b.bodyCount() .. n];
    }

    fn header(b: *const Block) usize {
        return switch (b.kind) {
            .bash => @as(usize, @intFromBool(b.group.calls > 1)) + @intFromBool(b.group.earlier > 0) + @intFromBool(b.role != .hidden),
            .assistant, .thought => 1,
            else => 0,
        };
    }

    fn elapsed(b: *const Block, tick: i64) u64 {
        return if (b.state == .running) @intCast(@max(0, tick - b.since)) else b.ms;
    }

    fn badge(b: *const Block, a: A) ![]const u8 {
        return switch (b.state) {
            .queued => "QUEUED",
            .not_started => "NOT STARTED",
            .unknown => "UNKNOWN",
            .running => "RUN",
            .cancelled => "CANCELLED",
            .timed_out => "TIMEOUT",
            .failed => if (b.code) |code| try a.print("exit={d}", .{code}) else "NO_EXIT",
            .ok => "OK",
        };
    }

    fn issue(b: *const Block) ?Issue {
        return switch (b.state) {
            .failed => if (b.code == null) .no_exit else .nonzero,
            .timed_out => .timed_out,
            .cancelled => .cancelled,
            .unknown => .unknown,
            .running, .queued, .not_started, .ok => null,
        };
    }

    fn hard(b: *const Block) bool {
        return b.log_incomplete or (b.issue() orelse return false) != .nonzero;
    }

    pub fn exceptional(b: *const Block) bool {
        return b.state != .queued and b.state != .not_started and (b.hard() or b.state == .failed);
    }

    fn accent(b: *const Block, pal: *const theme.Palette) v.Color {
        if (b.hard()) return pal.@"error";
        return switch (b.state) {
            .running, .failed => pal.warning,
            .ok => pal.success,
            else => pal.muted,
        };
    }

    fn stats(b: *const Block, a: A, tick: i64, log_suffix: []const u8, available: u16) ![]const u8 {
        if (b.state == .not_started or b.state == .queued or available == 0) return "";
        const count = b.logical_lines;
        const full = try a.print("{d}ms · {s} · {d}L{s}{s}", .{ b.elapsed(tick), try bytes(a, b.total), count, if (b.archive != null) log_suffix else "", if (b.log_incomplete) " · output incomplete" else "" });
        if (theme.width(full) <= available) return full;
        if (b.log_incomplete) return if (available >= 10) "incomplete" else "!";
        return if (b.archive != null and available >= 5) "[log]" else "";
    }

    // A clipped group may repeat its summary at the live edge. Use the same
    // predicate for painting and selection; never overwrite an exception.
    fn sticky(b: *const Block) bool {
        return b.role != .single and !b.last and !b.hard() and b.state != .failed and b.state != .running;
    }

    fn height(b: *const Block) usize {
        return b.heightFor(b.lines());
    }

    fn heightFor(b: *const Block, n: usize) usize {
        const after: usize = @intFromBool(b.kind != .bash or b.last);
        return b.header() + b.bodyFor(n) + after;
    }

    fn layout(b: *Block, s: *View, width: u16) !void {
        const cols = switch (b.kind) {
            .user, .effects, .interruption, .background, .divider => width -| 2,
            .bash => width -| 4,
            .thought => if (b.expanded) width -| 4 else return,
            else => width,
        };
        b.doc.media_cache.cwd = s.cwd.items;
        try b.doc.layout(s.a, cols);
    }
};

const Anchor = struct { block: usize, byte: ?usize, subrow: usize = 0, on_command: bool = false };

a: A,
io: Io,
host: []const u8,
link_pool: Doc.LinkPool = .{},
feedback: Bytes = .empty,
feedback_id: usize = 0,
active: theme.Active = .{},
home_dir: []const u8 = "",
graphics: ?*media.Graphics = null,
role: m.Role = .agent,
model: []const u8,
effort: []const u8,
branch: Bytes = .empty,
mutex: Io.Mutex = .init,
blocks: std.ArrayList(Block) = .empty,
// Chronological Bash ordinals stay valid across block reallocations and reflow.
calls: std.ArrayList(usize) = .empty,
serial: usize = 0,
covered: ?usize = null,
assistant: ?usize = null,
thought: ?usize = null,
running: ?usize = null,
last_output_ms: ?i64 = null,
anchor: ?Anchor = null,
hidden_rows: usize = 0,
unread: bool = false,
shift: i64 = 0,
page_size: usize = 1,
selection: Selection = .{},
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
done_hard: bool = false,
unknown_effects: usize = 0,
unknown_bg: usize = 0,
bg_count: usize = 0,
tasks: rt.TaskViews = @splat(null),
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

pub fn links(s: *View) Doc.Links {
    return .{ .a = s.a, .pool = &s.link_pool, .host = s.host, .cwd = s.cwd.items };
}

pub fn palette(s: *const View) *const theme.Palette {
    return &s.active.colors;
}

fn now(s: *const View) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}

pub fn deinit(s: *View) void {
    s.clearHistory();
    if (s.graphics) |g| g.drain(s.a);
    s.link_pool.deinit(s.a);
    s.feedback.deinit(s.a);
    s.blocks.deinit(s.a);
    s.calls.deinit(s.a);
    inline for (.{ "state_record", "branch", "cwd", "pending", "hint", "problem", "done_msg", "retry_reason" }) |f| @field(s, f).deinit(s.a);
}

pub fn clearHistory(s: *View) void {
    s.selection = .{};
    s.laid_blocks = 0;
    s.covered = null;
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
    s.assistant = null;
    s.thought = null;
    s.running = null;
    s.last_output_ms = null;
}

fn block(s: *View, k: Kind, text: []const u8, staged: bool) !usize {
    var b: Block = .{ .kind = k, .staged = staged };
    errdefer b.free(s.a);
    if (k == .user or k == .thought or k == .divider or k == .effects or k == .interruption or k == .background) b.doc.mode = .prose;
    if (k == .assistant or k == .image) {
        b.doc.mode = .markdown;
        b.doc.preview = k == .image;
        b.doc.media_cache = .{ .io = s.io, .graphics = s.graphics };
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
    s.membersChanged(i);
    return &s.blocks.items[i];
}

fn stream(s: *View, k: Kind, delta: []const u8) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    const i = which.* orelse try s.block(k, "", true);
    which.* = i;
    s.invalidate(i);
    try s.blocks.items[i].doc.append(s.a, delta);
}

fn final(s: *View, k: Kind, text: []const u8, incomplete: bool) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    var i = which.* orelse try s.block(k, "", false);
    // A ready notice can precede either text stream. Seal in replay order
    // (thought, answer, calls), keeping the live documents and their expansion.
    if (incomplete) {
        const from = i;
        while (i > 0 and s.blocks.items[i - 1].staged) i -= 1;
        if (i != from) {
            mem.rotate(Block, s.blocks.items[i .. from + 1], from - i);
            if (s.anchor) |*p| {
                if (p.block == from) p.block = i else if (p.block >= i and p.block < from) p.block += 1;
            }
            if (s.assistant) |*idx| {
                if (idx.* >= i and idx.* < from) idx.* += 1;
            }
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
    if (!mem.eql(u8, b.cmd, c.args.command)) {
        const cmd = try s.a.dupe(u8, c.args.command);
        b.preview_cols = null;
        s.membersChanged(s.calls.items[b.ordinal - 1]);
        s.a.free(b.cmd);
        b.cmd = cmd;
        // An override or a preceding tool in the same batch can make the
        // execution directory unknowable. Never rebase a historical command.
        if (c.args.cwd == null and b.ordinal == s.batch_start + 1 and b.base.len == 0)
            b.base = try s.a.dupe(u8, s.cwd.items);
    }
    b.timeout = c.args.timeout_s;
    return b;
}

fn finishIncomplete(s: *View, text: []const u8, reasoning: []const u8, calls: []const m.Call) !void {
    if (reasoning.len != 0 or s.thought != null) try s.final(.thought, reasoning, true);
    try s.final(.assistant, text, true);
    // Sparse or out-of-order previews are advisory; the sealed list is ordered.
    for (calls) |call| {
        const b = s.orderCall(try s.plan(call));
        b.state = .not_started;
        b.staged = false;
    }
    s.batch_start = s.calls.items.len;
}

fn membersChanged(s: *View, i: usize) void {
    const start = s.groupStart(i);
    s.blocks.items[start].prefix_dirty = true;
    s.laid_blocks = @min(s.laid_blocks, start);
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
    s.membersChanged(to);
    s.membersChanged(from);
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
        if (b.kind == .bash) {
            s.membersChanged(i);
            _ = s.calls.pop();
        } else s.invalidate(i);
        var removed = s.blocks.orderedRemove(i);
        removed.free(s.a);
    }
    s.assistant = null;
    s.thought = null;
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

// Offsets refer to a decoded, sliding snapshot. Match a unique bounded
// neighbourhood, never subtract a raw byte count from a display offset.
fn relocate(old: []const u8, text: []const u8, off: usize) ?usize {
    if (off >= old.len) return null;
    const start = off -| 64;
    const needle = old[start..@min(old.len, off + 64)];
    const pos = mem.find(u8, text, needle) orelse return null;
    if (needle.len == 0) return null;
    if (mem.findLast(u8, text, needle) != pos or mem.find(u8, old, needle) != start or mem.findLast(u8, old, needle) != start) return null;
    return pos + off - start;
}

fn replaceOutput(s: *View, b: *Block, bytes_in: []const u8, total: u64) !void {
    const reader = if (s.anchor) |*p| (if (p.block == s.calls.items[b.ordinal - 1] and p.byte != null) p else null) else null;
    var old: Doc = .{};
    defer old.deinit(s.a);
    if (reader != null) mem.swap(Doc, &old, &b.doc);
    try b.doc.replace(s.a, bytes_in);
    if (reader) |p| {
        const off = p.byte.?;
        const unchanged = b.total <= 4096 and (b.state != .running or total <= 4096) and mem.startsWith(u8, b.doc.text.items, old.text.items);
        p.byte = if (unchanged) off else if (total -| b.total >= 4096 and b.state == .running) null else relocate(old.text.items, b.doc.text.items, off);
        if (p.byte == null) {
            p.on_command = true;
            try s.showFeedback("Output moved; returned to command");
        }
    }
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
        .effects_unknown => |lost| {
            s.unknown_effects = lost.intents;
            s.unknown_bg += 1;
            s.bg_count -|= 1;
            const text = try m.feedback.unknownBackground(s.a, lost.bg_id);
            defer s.a.free(text);
            _ = try s.block(.effects, text, false);
        },
        .bg_count => |n| s.bg_count = n,
        .bg_list => |text| {
            _ = try s.block(.background, text, false);
        },
        .background_result => |result| {
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const i = try s.block(.background, try m.feedback.background(ar.allocator(), result), false);
            const b = &s.blocks.items[i];
            b.id = try s.a.dupe(u8, result.id);
            if (result.archive) |path| b.archive = try s.a.dupe(u8, path);
        },
        .turn_incomplete => |turn| try s.finishIncomplete(turn.text, turn.reasoning, turn.calls),
        .interrupted => |event| {
            const text = try m.feedback.interrupted(s.a, event);
            defer s.a.free(text);
            _ = try s.block(.interruption, text, false);
            try s.note("Turn interrupted · " ++ m.feedback.workspace);
        },
        .diagnostic => |text| try s.note(text),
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
            if (st == .done) {
                // Render the actual calls, not a rewrite of the runtime's wire message.
                var g: Group = .{};
                for (s.calls.items[@min(s.turn_start, s.calls.items.len)..]) |index| g.include(&s.blocks.items[index], 0);
                s.done_hard = false;
                if (st.done.msg) |msg| {
                    for ([_][]const u8{ m.task.paused, m.task.rapid }) |pause| {
                        if (mem.startsWith(u8, msg, pause)) try s.done_msg.appendSlice(s.a, pause);
                    }
                }
                for (std.enums.values(Issue)) |issue| {
                    const n = g.issues.get(issue);
                    if (n == 0) continue;
                    if (issue != .nonzero) s.done_hard = true;
                    const label = issue.label();
                    if (s.done_msg.items.len != 0) try s.done_msg.appendSlice(s.a, " · ");
                    try s.done_msg.print(s.a, "{d} {s}", .{ n, label });
                }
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
            try s.note("");
        },
        .text => |delta| try s.stream(.assistant, delta),
        .reasoning => |delta| try s.stream(.thought, delta),
        .reasoning_done => |text| try s.final(.thought, text, false),
        .answer => |text| try s.final(.assistant, text, false),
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
                const message = try s.a.print("▲ {s} · {s}", .{ warning, summary });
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

pub fn restore(s: *View, r: *rt) !void {
    s.clearHistory();
    try put(s.a, &s.branch, r.session.meta.branch);
    s.wire = "offline";
    s.seq = 0;
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    for (try r.session.tree().lineage(a, r.session.meta.head)) |node| {
        if (node.kind == .context_edit) {
            try s.update(.{ .context_edited = try r.session.editSummary(node.id) });
        } else try s.restoreNode(a, node.kind);
    }
    s.budget = r.budget;
    s.batch_start = s.calls.items.len;
    const intents = try r.session.pendingIntents(a);
    s.unknown_effects = intents.len;
    if (!r.session.unknown()) if (r.pauseReason()) |why| try s.note(why);
    s.tasks = r.taskViews();
    s.steering = r.steeringView();
    s.queued = s.steering.len;
    s.bg_count = r.session.meta.pending_bg.len;
    for (r.session.meta.pending_bg) |p| if (r.session.local[p.slot] == null) {
        try s.update(.{ .effects_unknown = .{ .intents = intents.len, .bg_id = p.id } });
    };
    if (intents.len != 0) {
        const i = try s.block(.effects, try m.feedback.pendingEffects(a, intents), false);
        if (r.session.meta.unpublished.len != 0) try s.blocks.items[i].doc.append(s.a, "\nUnpublished journal batches were not adopted as head.");
    }
}

fn withoutMeter(a: A, output: []const u8) ![]const u8 {
    const before, const rest = mem.cutLast(u8, output, "\n[meter ") orelse return output;
    const line = mem.sliceTo(rest, '\n');
    if (!mem.endsWith(u8, line, "]")) return output;
    if (line.len == rest.len) return before;
    return mem.concat(a, u8, &.{ before, rest[line.len..] });
}

fn restoreNode(s: *View, a: A, kind: m.NodeKind) !void {
    switch (kind) {
        .session_init => {},
        .background_result => |result| try s.update(.{ .background_result = result }),
        .user_message => |u| try s.update(.{ .user = u.text }),
        .context_edit => unreachable,
        .model_turn => |turn| {
            if (turn.status == .incomplete) return s.finishIncomplete(turn.assistant_text, turn.reasoning_summary, turn.tool_calls);
            if (turn.reasoning_summary.len != 0) try s.final(.thought, turn.reasoning_summary, false);
            if (turn.assistant_text.len != 0) try s.final(.assistant, turn.assistant_text, false);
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
            try s.update(.{ .tool_summary = .{
                .id = tool.call_id,
                .output = data,
                .failed = tool.state() != .ok,
                .log_incomplete = tool.log_incomplete,
                .timed_out = tool.timed_out,
                .cancelled = tool.cancelled,
                .code = tool.exit_code,
                .ms = tool.duration_ms,
                .bytes = tool.total_bytes,
                .archive = tool.spill_path,
            } });
        },
    }
}

fn visibleEnd(s: *const View) usize {
    var i = s.blocks.items.len;
    if (s.anchor) |p| {
        i = @min(p.block, s.blocks.items.len);
        var remaining: usize = @max(1, s.selection.port.height);
        if (i < s.blocks.items.len) remaining += atOffset(&s.blocks.items[i], p);
        while (i < s.blocks.items.len and remaining != 0) : (i += 1) {
            remaining -|= s.blocks.items[i].height();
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

fn bashGroup(s: *const View) ?usize {
    const ordinal = s.visibleCall() orelse return null;
    return s.groupStart(s.calls.items[ordinal]);
}

fn groupStart(s: *const View, index: usize) usize {
    var i = index;
    while (i > 0 and s.blocks.items[i - 1].kind == .bash) i -= 1;
    return i;
}

pub fn toggle(s: *View, k: Kind) void {
    s.selection = .{};
    if (k == .bash) {
        const i = s.bashGroup() orelse return;
        const first = &s.blocks.items[i];
        first.expanded = !first.expanded;
        // An explicit fold, unlike automatic compaction, can move a command
        // anchor to the summary. Never discard an unrelated history anchor.
        if (!first.expanded) if (s.anchor) |p| {
            if (p.block >= i and p.block < i + first.group.calls) s.anchor = .{ .block = i, .byte = null };
        };
    } else if (s.visibleBlock(k)) |b| {
        b.expanded = !b.expanded;
        b.full_lines = null;
    }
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

fn atOffset(b: *const Block, p: Anchor) usize {
    const count = b.bodyCount();
    if (p.on_command) return b.header() -| 1;
    const off = p.byte orelse return @min(p.subrow, b.height() -| 1);
    if (count == 0) return b.header() -| 1; // collapsed body anchors follow the command, not its group title
    const rows = b.bodyRows();
    var lo: usize = 0;
    var hi = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rows[mid].start < off) lo = mid + 1 else hi = mid;
    }
    var row = if (lo < rows.len and rows[lo].start == off) lo else lo -| 1;
    // A grid row or image can get shorter on resize. Keep the anchor inside it.
    while (row < lo + p.subrow and row + 1 < count and rows[row + 1].start == off) row += 1;
    return b.header() + row;
}

fn rowAnchor(b: *const Block, i: usize, row: usize) Anchor {
    const count = b.bodyCount();
    if (b.kind == .bash and b.role != .hidden and row + 1 == b.header()) return .{
        .block = i,
        .byte = null,
        .on_command = true,
    };
    if (row < b.header() or row >= b.header() + count) return .{ .block = i, .byte = null, .subrow = row };
    const rows = b.bodyRows();
    const r = row - b.header();
    var first = r;
    while (first > 0 and rows[first - 1].start == rows[r].start) first -= 1;
    return .{ .block = i, .byte = rows[r].start, .subrow = r - first };
}

fn top(s: *View, total: usize, height: u16) usize {
    const bottom = total -| height;
    var pos = bottom;
    if (s.anchor) |p| {
        pos = 0;
        for (s.blocks.items, 0..) |*b, i| {
            if (i == p.block) {
                // Keep the byte/command stable even when everything now fits.
                pos += atOffset(b, p);
                if (total == 0) {
                    s.end();
                    return 0;
                }
                if (pos >= total) {
                    pos = total - 1;
                    s.moveTo(pos, bottom);
                }
                if (s.shift == 0) return pos;
                break;
            }
            pos += b.height();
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
            if (rem < b.height()) {
                s.anchor = rowAnchor(b, i, rem);
                break;
            }
            rem -= b.height();
        }
    }
}

pub const frame_ms = 250;

fn flower(ms: i64) []const u8 {
    const frames = [_][]const u8{ "·", "✢", "✳", "∗", "✻", "✽", "✻", "∗", "✳", "✢" };
    return frames[@intCast(@mod(@divFloor(ms, frame_ms), frames.len))];
}

fn spinner(ms: i64) []const u8 {
    return ([_][]const u8{ "⠋", "⠙", "⠹", "⠸" })[@intCast(@mod(@divFloor(ms, 1000), 4))];
}

fn bytes(a: A, n: u64) ![]const u8 {
    if (n < 1024) return a.print("{d} B", .{n});
    const mib = n >= 1024 * 1024;
    const unit: f64 = if (mib) 1024 * 1024 else 1024;
    return a.print("{d:.1} {s}", .{ @as(f64, @floatFromInt(n)) / unit, if (mib) "MiB" else "KiB" });
}

fn tokens(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    if (n % 1000 == 0) return a.print("{d}k", .{n / 1000});
    return a.print("{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000});
}

fn duration(a: A, ms: u64) ![]const u8 {
    const seconds = ms / 1000;
    if (seconds < 60) return a.print("{d}s", .{seconds});
    if (seconds < 3600) return a.print("{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 });
    return a.print("{d}h{d:0>2}m", .{ seconds / 3600, seconds / 60 % 60 });
}

fn bashTitle(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block) !void {
    const g = &b.group;
    const quiet: v.Style = .{ .fg = pal.subtle };
    var x = pal.write(w, y, 2, if (b.expanded or g.active()) "▾ Bash" else "▸ Bash", .{ .fg = pal.subtle, .bold = true });
    x = pal.write(w, y, x, try a.print(" · {d} calls", .{g.calls}), quiet);
    const counts = [_]struct { usize, []const u8, []const u8, v.Color }{
        .{ g.issues.get(.nonzero), Issue.nonzero.label(), "≠0", pal.warning },
        .{ g.issues.get(.timed_out), Issue.timed_out.label(), "TO", pal.@"error" },
        .{ g.issues.get(.cancelled), Issue.cancelled.label(), "can", pal.@"error" },
        .{ g.issues.get(.no_exit), Issue.no_exit.label(), "NE", pal.@"error" },
        .{ g.issues.get(.unknown), Issue.unknown.label(), "?", pal.@"error" },
        .{ g.issues.get(.incomplete), Issue.incomplete.label(), "!", pal.@"error" },
        .{ g.running, "running", "run", pal.warning },
        .{ g.queued, "queued", "Q", pal.muted },
        .{ g.not_started, "not started", "NS", pal.muted },
    };
    var needed: usize = x;
    var separators: usize = 0;
    for (counts) |entry| {
        const n, const label, _, _ = entry;
        if (n == 0) continue;
        needed += theme.width(label) + std.fmt.count(" {d} ", .{n});
        separators += 2;
    }
    for (counts) |entry| {
        const n, const label, const short, const color = entry;
        if (n == 0) continue;
        x = pal.write(w, y, x, if (needed + separators <= w.width) " · " else " ", quiet);
        const text = if (needed <= w.width) try a.print("{d} {s}", .{ n, label }) else try a.print("{d}{s}", .{ n, short });
        x = pal.write(w, y, x, text, .{ .fg = color });
    }
    if (g.calls > g.not_started) {
        const time = try duration(a, g.ms);
        if (w.width -| x >= time.len + 3) {
            x = pal.write(w, y, x, " · ", quiet);
            x = pal.write(w, y, x, time, quiet);
        }
    }
    pal.fill(w, y, x +| 1, w.width, "─", .{ .fg = pal.border });
}

fn earlierRow(a: A, pal: *const theme.Palette, w: v.Window, y: u16, g: Group) !void {
    const quiet: v.Style = .{ .fg = pal.muted };
    var x = pal.write(w, y, 4, try a.print("… {d} earlier calls ({d} ok", .{ g.earlier, g.earlier_ok }), quiet);
    if (g.earlier_nonzero != 0) x = pal.write(w, y, x, try a.print(" · {d} exit≠0", .{g.earlier_nonzero}), .{ .fg = pal.warning });
    _ = pal.write(w, y, x, ")", quiet);
}

const Command = struct { left: []const u8, badge: []const u8, stat: []const u8, x: u16, cols: u16 };

fn commandLayout(a: A, b: *const Block, width: u16, tick: i64, last_output: ?i64) !Command {
    const number = b.role == .expanded or b.role == .recent;
    const expanded = b.role == .expanded or (b.role == .single and b.expanded);
    const status_badge = switch (b.state) {
        .ok => "",
        .running => if (width < 16) "RUN" else "",
        else => try b.badge(a),
    };
    const badge = if (!b.log_incomplete) status_badge else if (status_badge.len == 0) "incomplete" else try a.print("{s} incomplete", .{status_badge});
    const prefix = if (number) try a.print("#{d} ", .{b.ordinal}) else if (b.role == .single) "Bash " else if (b.state != .running) "  " else "";
    const left = if (width >= @max(16, 5 + theme.width(prefix) + theme.width(badge))) prefix else "";
    const x = 4 + theme.width(left) + if (badge.len != 0) theme.width(badge) + 1 else @as(u16, 0);
    const avail = width -| x;
    const diag = b.exceptional();
    const stat = if (b.state == .running) blk: {
        const elapsed = try a.print("{s}/{d}s", .{ try duration(a, b.elapsed(tick)), b.timeout });
        const detail = if (expanded) try b.stats(a, tick, "", avail -| theme.width(elapsed) -| 12) else "";
        const required = if (detail.len == 0) elapsed else try a.print("{s} · {s}", .{ elapsed, detail });
        if (last_output) |at| {
            const age = try duration(a, @intCast(@max(0, tick - at)));
            if (avail >= theme.width(required) + age.len + 30) break :blk try a.print("out {s} ago · {s}", .{ age, required });
        }
        break :blk required;
    } else if (expanded)
        try b.stats(a, tick, " · log", avail -| 10)
    else if (diag and !mem.startsWith(u8, left, "#"))
        try a.print("#{d} · log", .{b.ordinal})
    else if (b.archive != null) "log" else "";
    const keep = stat.len != 0 and avail >= theme.width(stat) + 6;
    return .{
        .left = left,
        .badge = badge,
        .stat = if (keep) stat else "",
        .x = x,
        .cols = if (keep) avail - theme.width(stat) - 2 else avail,
    };
}

fn bashCommand(pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block, tick: i64, layout: Command, bg: v.Color) void {
    const quiet: v.Style = .{ .fg = pal.muted, .bg = bg };
    const accent: v.Style = if (b.state == .ok and !b.log_incomplete) quiet else .{
        .fg = b.accent(pal),
        .bg = bg,
        .bold = b.hard() or b.state == .failed or b.state == .running,
    };
    const glyph = switch (b.state) {
        .queued, .not_started => "○",
        .running => spinner(tick),
        else => if (b.hard()) "!" else "·",
    };
    var x = pal.write(w, y, 2, layout.left, quiet);
    x = pal.write(w, y, x, glyph, accent) +| 1;
    if (layout.badge.len > 0) _ = pal.write(w, y, x, layout.badge, accent);
    if (layout.stat.len > 0) _ = pal.write(w, y, w.width - theme.width(layout.stat), layout.stat, if (b.state == .running) accent else quiet);
    const text = b.preview.items;
    var start = b.preview_x;
    const elided = mem.startsWith(u8, text, "… ");
    if (elided) start = pal.write(w, y, start, "… ", quiet);
    const cmd = if (elided) text["… ".len..] else text;
    const head = mem.sliceTo(cmd, ' ');
    const live = b.state == .running;
    start = pal.write(w, y, start, head, .{
        .fg = if (live or b.hard()) pal.tool_cmd else pal.subtle,
        .bg = bg,
        .bold = live,
    });
    _ = pal.write(w, y, start, cmd[head.len..], .{
        .fg = if (live or b.hard()) pal.text else pal.subtle,
        .bg = bg,
        .bold = live,
    });
}

pub fn logRow(s: *View, a: A, w: v.Window, y: u16, i: usize, style: v.Style) !void {
    const b = s.callAt(i);
    const pal = s.palette();
    const badge = try b.badge(a);
    const number = try a.print("#{d} ", .{i + 1});
    const marker: []const u8 = if (b.log_incomplete) "!" else "";
    var x: u16 = if (w.width >= number.len + badge.len + marker.len) pal.write(w, y, 0, number, style) else 0;
    x = pal.write(w, y, x, marker, .{ .fg = pal.@"error", .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, badge, .{ .fg = b.accent(pal), .bg = style.bg, .bold = true });
    x = pal.write(w, y, x, " $", style);
    const stat = try b.stats(a, s.now(), " [log]", w.width -| x -| 8);
    const size = theme.width(stat);
    var right = w.width;
    if (size > 0) {
        right -= size;
        _ = pal.write(w, y, right, stat, .{ .fg = if (b.log_incomplete) pal.@"error" else pal.subtle, .bg = style.bg });
        right -= 2;
    }
    try Doc.label(a, pal, theme.strip(w, x, right -| x), y, try command.literal(a, b.cmd), style, s.links());
}

fn bashRow(s: *View, a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *Block, j: usize, tick: i64, layouts: []const Command) !void {
    if (j >= b.header() + b.bodyCount()) return; // group gap
    const title = b.group.calls > 1 and j == 0;
    const earlier = b.group.earlier > 0 and j == 1;
    const highlight = !title and !earlier and j < b.header() and (b.state == .running or b.hard());
    const bg: v.Color = if (highlight) pal.tool_bg else .default;
    if (highlight) pal.bar(w, y, bg);
    const rail = if (title or earlier) pal.border else if (b.hard()) pal.@"error" else if (b.state == .running or b.state == .failed) pal.warning else pal.border;
    _ = pal.write(w, y, 0, "│", .{ .fg = rail, .bg = bg });
    if (title) return bashTitle(a, pal, w, y, b);
    if (earlier) return earlierRow(a, pal, w, y, b.group);
    if (j < b.header()) return bashCommand(pal, w, y, b, tick, layouts[b.ordinal - 1], bg);
    _ = pal.write(w, y, 2, "│", .{ .fg = pal.border, .bg = bg });
    const row = b.bodyRows()[j - b.header()];
    b.doc.paint(pal, theme.strip(w, 4, w.width), y, row, .{ .fg = pal.text, .bg = bg }, s.links());
}

fn brand(pal: *const theme.Palette, w: v.Window, y: u16) u16 {
    return pal.write(w, y, 0, if (w.width < 3) "◆" else "◆ Hanu", .{ .fg = pal.accent, .bold = true });
}

fn caption(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block) !void {
    switch (b.kind) {
        .assistant => {
            _ = brand(pal, w, y);
            if (b.incomplete) _ = pal.write(w, y, 8, m.feedback.incomplete, .{ .fg = pal.warning, .bg = pal.overlay_bg });
        },
        .thought => {
            const label = try a.print("{s} Thought · {s}", .{ if (b.expanded) @as([]const u8, "▾") else "▸", try bytes(a, b.doc.text.items.len) });
            const x = pal.write(w, y, 0, label, .{ .fg = pal.muted, .bg = pal.tool_bg });
            if (b.incomplete) _ = pal.write(w, y, x +| 2, m.feedback.incomplete, .{ .fg = pal.warning, .bg = pal.overlay_bg });
        },
        else => unreachable,
    }
}

fn blockRow(s: *View, a: A, pal: *const theme.Palette, win: v.Window, y: u16, b: *Block, j: usize, tick: i64, layouts: []const Command) !void {
    if (b.kind == .bash) return s.bashRow(a, pal, win, y, b, j, tick, layouts);
    if (j < b.header()) return caption(a, pal, win, y, b);
    if (j + 1 == b.height()) return; // breathing room
    const row = b.doc.rows.items[j - b.header()];
    switch (b.kind) {
        .divider => {
            // A warning is transcript content: reflow it instead of ellipsizing away the changes.
            const text = b.doc.text.items[row.start..row.end];
            const x = (win.width -| theme.width(text)) / 2;
            const color = if (b.edit_warning) pal.warning else pal.muted;
            const rule: v.Style = .{ .fg = if (b.edit_warning) pal.warning else pal.border };
            pal.fill(win, y, 0, x -| 1, "─", rule);
            const edge = pal.write(win, y, x, text, .{ .fg = color });
            pal.fill(win, y, edge +| 1, win.width, "─", rule);
        },
        .user, .effects, .interruption, .background => {
            const bg = if (b.kind == .user) pal.user_bg else pal.tool_bg;
            const fg = if (b.kind == .user) pal.user_fg else pal.text;
            const rail = if (b.kind == .user) pal.user_border else if (b.kind == .effects) pal.@"error" else if (b.kind == .background) pal.muted else pal.warning;
            if (bg != .default) pal.bar(win, y, bg);
            _ = pal.write(win, y, 0, "┃", .{ .fg = rail, .bg = bg });
            b.doc.paint(pal, theme.strip(win, 2, win.width), y, row, .{ .fg = fg, .bg = bg }, s.links());
            if (b.original_user != null and j == 0) {
                _ = pal.write(win, y, 2, mem.sliceTo(b.doc.text.items[0..row.end], ' '), .{
                    .fg = pal.user_border,
                    .bg = bg,
                    .bold = true,
                });
            }
        },
        .thought => {
            _ = pal.write(win, y, 2, "│", .{ .fg = pal.border });
            b.doc.paint(pal, theme.strip(win, 4, win.width), y, row, .{ .fg = pal.subtle, .italic = true }, s.links());
        },
        else => b.doc.paint(pal, win, y, row, .{ .fg = pal.subtle }, s.links()),
    }
}

fn shortCwd(s: *View, a: A) ![]const u8 {
    const cwd = try Doc.single(a, s.cwd.items);
    if (command.under(cwd, s.home_dir)) |rest| return a.print("~{s}", .{rest});
    return cwd;
}

fn identity(s: *View, a: A, w: v.Window, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    const y = w.height - 1;
    const b = s.budget;
    const hot = b.file.bytes >= b.file.limit * 3 / 4;
    const file = hot or b.last_stale;
    const core = if (file) blk: {
        const mib = 1024 * 1024;
        const size = if (b.file.bytes >= mib) try a.print("{d:.1}", .{@as(f64, @floatFromInt(b.file.bytes)) / mib}) else try bytes(a, b.file.bytes);
        const usage = try a.print("{s}/{d} MiB", .{ size, b.file.limit / mib });
        const prefix: []const u8 = if (b.last_stale) "edited · file " else "file ";
        if (w.width > theme.width(prefix) + theme.width(usage)) break :blk try a.print("{s}{s}", .{ prefix, usage });
        if (w.width > theme.width(usage)) break :blk usage;
        break :blk try a.print("{d}K/{d}M", .{ b.file.bytes / 1024, b.file.limit / mib });
    } else try a.print("{s}/{s}", .{
        if (b.last_in) |n| try tokens(a, n) else "—",
        if (b.capacity == 0) "?" else try tokens(a, b.capacity),
    });
    const pct = if (file) null else b.inputPercent();
    const percent = if (pct) |p| try a.print("~{d}%  ", .{p}) else "";
    const core_cols = theme.width(core);
    if (w.width <= core_cols) {
        // Never leave a partial number. Agent always keeps its leading diamond.
        if (s.role == .advisor and w.width == core_cols) {
            _ = pal.write(w, y, 0, core, .{ .fg = if (hot or b.softExceeded()) pal.warning else pal.subtle });
        } else _ = pal.write(w, y, 0, "◆", .{ .fg = pal.accent });
        return;
    }
    const room = w.width - core_cols;
    const name = identityName(s.role, room -| 2);
    const left = @min(room, pal.write(w, y, 0, name, .{ .fg = pal.accent, .bold = true }) + 2);
    const avail = w.width -| left;
    const show_pct = pct != null and avail >= core_cols + theme.width(percent);
    const bar: u16 = if (show_pct and w.width >= 60 and avail >= core_cols + theme.width(percent) + 9) 9 else 0;
    const size = core_cols + bar + if (show_pct) theme.width(percent) else @as(u16, 0);
    const effort = try Doc.single(a, s.effort);
    var right = w.width;
    const model_cols = theme.width(model) +| 3 +| theme.width(effort);
    if (avail >= size +| model_cols +| 14) {
        right -= model_cols;
        var x = pal.write(w, y, right, model, .{ .fg = pal.accent });
        x = pal.write(w, y, x, " · ", .{ .fg = pal.muted });
        _ = pal.write(w, y, x, effort, .{ .fg = pal.warning });
        right -= 2;
    }
    const branch = if (s.branch.items.len == 0) "" else try a.print("({s})", .{try Doc.single(a, s.branch.items)});
    const space = right -| left -| size -| 2;
    const repo = @min(space, theme.width(cwd) +| 1 +| theme.width(branch));
    if (repo >= theme.width(branch)) {
        const stop = left + repo - theme.width(branch);
        _ = pal.write(theme.strip(w, 0, stop -| 1), y, left, cwd, .{ .fg = pal.text });
        _ = pal.write(w, y, stop, branch, .{ .fg = pal.focus });
    } else if (space >= 4) _ = pal.write(theme.strip(w, 0, left + space), y, left, cwd, .{ .fg = pal.text });
    const center = (w.width -| size) / 2;
    var x = if (avail < size) left else @min(right - size, @max(left + repo + 2, center));
    if (bar != 0) {
        const fill = (@as(u16, pct.?) * 8 + 50) / 100;
        pal.fill(w, y, x, x + fill, "━", .{ .fg = pal.accent });
        pal.fill(w, y, x + fill, x + 8, "─", .{ .fg = pal.border });
        x += bar;
    }
    const fg = if (hot or b.softExceeded()) pal.warning else pal.subtle;
    if (show_pct) x = pal.write(w, y, x, percent, .{ .fg = fg });
    _ = pal.write(w, y, x, core, .{ .fg = fg });
}

fn identityName(role: m.Role, width: u16) []const u8 {
    const full: []const u8 = if (role == .agent) "◆ Hanu" else "◆ Hanu Advisor";
    if (theme.width(full) <= width) return full;
    return if (role == .advisor and theme.width("◆ Adv") <= width) "◆ Adv" else "◆";
}

fn welcome(s: *View, a: A, pal: *const theme.Palette, w: v.Window, cwd: []const u8, model: []const u8) !void {
    _ = pal.write(w, 0, 0, identityName(s.role, w.width), .{ .fg = pal.accent, .bold = true });
    _ = pal.write(w, 1, 0, try a.print("{s} · {s}", .{ model, cwd }), .{ .fg = pal.subtle });
    _ = pal.write(w, 3, 0, "Ask a question.", .{ .fg = pal.text });
    _ = pal.write(w, 4, 0, "Enter send · Alt+Enter newline · /help · Tab complete · ^O bash · ^P logs", .{ .fg = pal.muted });
}

// A block edit invalidates its own row identities and can move every later
// block, even if the number of rows stays the same. Do not invalidate history.
fn invalidate(s: *View, index: usize) void {
    // Completing a call can hide rows anywhere in its group, not only the
    // modified suffix. Don't let an in-flight drag keep stale row numbers.
    const first = if (s.blocks.items[index].kind == .bash) s.groupStart(index) else index;
    s.laid_blocks = @min(s.laid_blocks, first);
}

fn checkSelection(s: *View) !bool {
    const sel = &s.selection;
    const last = if (sel.range) |span| span.ordered().focus else sel.press orelse return false;
    if (s.laid_blocks != 0) {
        const b = &s.blocks.items[s.laid_blocks - 1];
        if (last.row < b.first_row + b.height()) return false;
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
    if (s.covered == index) return null;
    const j = index - b.first_row;
    const width = s.selection.port.cols();
    if (j < b.header()) {
        if (b.kind != .bash or b.role == .hidden or j + 1 != b.header() or b.preview.items.len == 0) return null;
        return .{ .text = b.preview.items, .x = b.preview_x, .limit = width };
    }
    if (j >= b.header() + b.bodyCount()) return null;
    const row = b.lines() - b.bodyCount() + j - b.header();
    var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
    if (j == b.header() and row != 0) {
        content.join = null;
        content.skipped = &.{};
    }
    content.x = switch (b.kind) {
        .user, .effects, .interruption, .background => 2,
        .thought => 4,
        .bash => 4,
        .divider => (width -| theme.width(content.text)) / 2,
        else => 0,
    };
    content.limit = width;
    if (content.x >= content.limit) return null;
    return content;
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
            try s.updateCover(p.top);
        },
    }
    return true;
}

fn beforeCommand(_: void, left: *Block, right: *Block) bool {
    return mem.lessThan(u8, left.cmd, right.cmd);
}

// Matching commands need not be consecutive. A longest prefix is shared
// with a neighbour in lexical order; sort references, never the blocks.
fn prefixes(a: A, calls: []Block) !void {
    const sorted = try a.alloc(*Block, calls.len);
    for (sorted, calls) |*ptr, *b| ptr.* = b;
    mem.sort(*Block, sorted, {}, beforeCommand);
    var prev: usize = 0;
    for (sorted, 0..) |b, i| {
        const next = if (i + 1 < sorted.len) command.common(b.cmd, sorted[i + 1].cmd) else 0;
        const skip = @max(prev, next);
        if (b.skip != skip) b.preview_cols = null;
        b.skip = skip;
        prev = next;
    }
}

fn groupCalls(s: *View, a: A, start: usize, end_index: usize, tick: i64) !void {
    const calls = s.blocks.items[start..end_index];
    const first = &calls[0];
    if (first.group.calls != calls.len or first.prefix_dirty) try prefixes(a, calls);
    first.prefix_dirty = false;
    var g: Group = .{};
    for (calls) |*b| {
        b.group = .{};
        b.last = false;
        g.include(b, tick);
    }
    calls[calls.len - 1].last = true;
    var tail: usize = if (g.active()) 3 else 0;
    var anchors: usize = 2;
    var queued = g.queued;
    var i = end_index;
    while (i > start) {
        i -= 1;
        const b = &s.blocks.items[i];
        b.pin = null;
        const pinned = if (s.anchor) |p| blk: {
            if (p.block != i) break :blk false;
            b.pin = p.byte;
            break :blk p.on_command or p.byte != null;
        } else false;
        const keep_number = pinned and b.role == .recent;
        b.role = if (calls.len == 1) .single else if (first.expanded) .expanded else .row;
        if (b.role != .row or b.state == .running) continue;
        if (b.state == .queued) {
            if (queued > 2 and !pinned) b.role = .hidden;
            queued -= 1;
            continue;
        }
        if (tail > 0 and b.state != .not_started) {
            tail -= 1;
            b.role = .recent;
            continue;
        }
        if (g.active() and b.state != .not_started) {
            g.earlier += 1;
            if (b.state == .ok and !b.log_incomplete) g.earlier_ok += 1;
            if (b.issue() == .nonzero) g.earlier_nonzero += 1;
        }
        if (keep_number) b.role = .recent;
        if (b.hard() or pinned) continue;
        if (b.state == .failed and anchors > 0) {
            anchors -= 1;
            continue;
        }
        b.role = .hidden;
    }
    first.group = g;
}

fn measure(s: *View, a: A, width: u16, tick: i64) !usize {
    var total: usize = 0;
    const blocks = s.blocks.items;
    var group_start: usize = 0;
    for (blocks, 0..) |*b, i| {
        if (b.kind == .bash and i == group_start) {
            while (group_start < blocks.len and blocks[group_start].kind == .bash) group_start += 1;
            try s.groupCalls(a, i, group_start, tick);
        } else if (b.kind != .bash) group_start = i + 1;
        // Most members have no body at all; don't wrap megabytes of hidden
        // output just to determine whether the scrollbar is needed.
        if (b.role != .single and b.bodyFor(1) == 0) {
            b.full_lines = null;
            total += b.heightFor(0);
            continue;
        }
        // Keep just the full-width line count, not a second display list.
        if (width != s.selection.port.width or b.full_lines == null or b.doc.width == 0 or b.doc.laid != b.doc.text.items.len) {
            try b.layout(s, width);
            b.full_lines = b.lines();
        }
        total += b.heightFor(b.full_lines.?);
    }
    return total -| 1;
}

fn cancelLayout(s: *View) !void {
    s.selection.clear();
    try s.showFeedback("Selection cancelled: layout changed");
}

fn updateCover(s: *View, first: usize) !void {
    const b = s.blockAt(first);
    const next: ?usize = if (s.anchor == null and b != null and b.?.sticky()) first else null;
    if (s.covered == next) return;
    for ([_]?usize{ s.covered, next }) |row| if (row) |i| {
        if (s.selection.touches(i, i + 1)) try s.cancelLayout();
    };
    s.covered = next;
}

fn transcript(s: *View, a: A, win: v.Window, tick: i64, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    s.page_size = @max(win.height -| 1, 1);
    var p: Selection.Viewport = .{
        .width = win.width,
        .y = @intCast(win.y_off),
        .height = win.height,
        .total = try s.measure(a, win.width, tick),
    };
    p.reserved = p.overflow(); // freeze the full-width decision across table fallback
    const w = theme.strip(win, 0, p.cols());
    const blocks = s.blocks.items;
    // Strings in a Command live for this frame only. Pointer events keep the
    // owned preview and its published origin, including for off-screen calls.
    const layouts = try a.alloc(Command, s.calls.items.len);
    var total: usize = 0;
    for (blocks) |*b| {
        if (b.kind != .bash or b.bodyCount() != 0) try b.layout(s, w.width);
        const height = b.height();
        const old = b.published;
        const first_body = b.lines() - b.bodyCount();
        if (s.selection.touches(b.first_row, b.first_row + old.height) and
            (b.first_row != total or old.header != b.header() or old.first_body != first_body or old.height != height)) try s.cancelLayout();
        if (b.kind == .bash and b.role != .hidden) {
            const layout = try commandLayout(a, b, w.width, tick, s.last_output_ms);
            layouts[b.ordinal - 1] = layout;
            const changed = b.preview_cols != layout.cols;
            const text = if (changed) try command.preview(a, b.cmd, b.skip, b.base, s.home_dir, layout.cols) else b.preview.items;
            const row = total + b.header() - 1;
            if (s.selection.touches(row, row + 1) and (layout.x != b.preview_x or !mem.eql(u8, text, b.preview.items))) try s.cancelLayout();
            if (changed) try put(s.a, &b.preview, text);
            b.preview_cols = layout.cols;
            b.preview_x = layout.x;
        }
        b.published = .{ .height = height, .header = b.header(), .first_body = first_body };
        b.first_row = total;
        total += height;
    }
    s.laid_blocks = blocks.len;
    total -|= 1;
    p.total = total;
    const first = s.top(total, w.height);
    p.top = first;
    if ((s.selection.port.cols() != p.cols() or s.selection.port.y != p.y or s.selection.port.height != p.height) and (s.selection.range != null or s.selection.press != null)) try s.cancelLayout();
    try s.updateCover(first);
    s.selection.place(p);
    var group_start: usize = 0;
    s.hidden_rows = total -| first -| w.height;
    if (s.hidden_rows == 0) s.unread = false;
    if (total == 0) return s.welcome(a, pal, w, cwd, model);
    for (blocks, 0..) |*b, i| {
        const index = b.first_row;
        if (b.group.calls != 0) group_start = i;
        const count = b.height();
        if (index + count <= first) continue;
        if (index >= first + w.height) break;
        var start = first -| index;
        const stop = @min(count, first + w.height - index);
        // Keep the summary at the live edge of a clipped group. Never displace
        // the last command or a row the user has explicitly scrolled to.
        if (s.covered == first and index <= first) {
            try s.blockRow(a, pal, w, 0, &blocks[group_start], 0, tick, layouts);
            start += 1;
        }
        for (start..stop) |j| try s.blockRow(a, pal, w, @intCast(index + j - first), b, j, tick, layouts);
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
    if (y >= 2) pal.rule(w, y - 1, if (busy) pal.warning else pal.border);
    if (w.height >= 4) pal.rule(w, bottom, pal.border);
    if (editor.search != null) {
        if (pal.composer_bg != .default) pal.bar(w, y, pal.composer_bg);
        if (prompt > 0) _ = pal.write(w, y, 0, "❯", .{ .fg = accent, .bg = pal.composer_bg, .bold = true });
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
    if (prompt > 0) _ = pal.write(w, y, 0, if (from > 0) "⋮" else if (busy) "↳" else "❯", .{
        .fg = accent,
        .bg = pal.composer_bg,
        .bold = true,
    });
    if (editor.bytes.items.len == 0) _ = pal.write(input, y, 0, if (busy) "Steer this turn…" else "Ask a question…  /help · Tab", .{ .fg = pal.muted, .bg = pal.composer_bg });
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
    const bg = pal.overlay_bg;
    for (p.top..p.top + 1 + p.matches) |y| pal.bar(w, @intCast(y), bg);
    const x = pal.write(w, p.top, 1, "History search", .{ .fg = pal.accent, .bg = bg, .bold = true });
    _ = pal.write(w, p.top, x, "  Ctrl+R/↑ older · ↓ newer · Enter edit · Esc cancel", .{ .fg = pal.muted, .bg = bg });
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
    const bg = if (current) pal.selection_bg else pal.overlay_bg;
    if (current) pal.bar(w, y, bg);
    const at = std.ascii.findIgnoreCase(entry, query) orelse 0;
    const start = if (mem.findScalarLast(u8, entry[0..at], '\n')) |i| i + 1 else 0;
    const line = try Doc.single(a, entry[start .. mem.findScalarPos(u8, entry, at, '\n') orelse entry.len]);
    var x = pal.write(w, y, 1, if (current) "› " else "  ", .{ .fg = pal.focus, .bg = bg, .bold = true });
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
        x = pal.write(w, y, x, "…", .{ .fg = pal.muted, .bg = bg });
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
    count: u16 = 0,
    unknown: u16 = 0,
    inputs: u16 = 0,

    fn layout(status_y: u16, tasks: rt.TaskViews, queued: usize) Dock {
        var d: Dock = .{ .top = status_y };
        for (tasks) |entry| if (entry) |task| {
            d.count += 1;
            d.unknown += @intFromBool(task.state == .unknown);
        };
        const room = status_y -| 1;
        // Prefer the editable tail, but keep a task row if both can fit.
        const reserve: u16 = @intFromBool(room >= 2 and d.count != 0);
        d.inputs = @intCast(@min(queued, 3, room - reserve));
        d.rows = @min(d.count, room - d.inputs);
        d.top -= d.rows + d.inputs;
        return d;
    }
};

fn taskRows(s: *View, a: A, w: v.Window, d: Dock, tick: i64) !void {
    const pal = s.palette();
    var row: u16 = 0;
    for (&s.tasks) |*entry| {
        if (row == d.rows) break;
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
        const color = switch (task.state) {
            .unknown => pal.@"error",
            .cancel_requested => pal.warning,
            .staged, .ready => pal.subtle,
            .running => pal.focus,
        };
        const icon: []const u8 = if (timed) flower(elapsed) else if (task.state == .unknown) "▲" else "○";
        const clock = if (timed) try a.print("{s}/{d}s", .{ try duration(a, @intCast(elapsed)), task.timeout_s }) else try a.print("timeout {d}s", .{task.timeout_s});
        const y = d.top + row;
        row += 1;
        const more = if (row == d.rows and row < d.count) try a.print("+{d} ", .{d.count - row}) else "";
        var x = pal.write(w, y, 0, try a.print("{s}{s} {s} ", .{ more, icon, label }), .{ .fg = color });
        x = pal.write(w, y, x, try a.print("{s}  {s}  ", .{ clock, try task.id.text(a) }), .{ .fg = pal.subtle });
        if (x < w.width) _ = pal.write(w, y, x, try Doc.single(a, mem.sliceTo(&task.command, 0)), .{ .fg = pal.text });
    }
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
        const prefix = try a.print("{s} {s}{s}#{d}  ", .{ if (tail) "›" else "│", if (q.held) "paused " else "queued ", folded, item.id });
        const hint = "Alt+↑ edit";
        const right = if (tail and w.width >= 48) w.width - theme.width(hint) else w.width;
        const line = theme.strip(w, 0, if (right == w.width) right else right - 1);
        const x = pal.write(line, y, 0, prefix, .{ .fg = color, .bold = tail });
        const text = try Doc.single(a, mem.sliceTo(&item.preview, 0));
        _ = pal.write(line, y, x, text, .{ .fg = if (tail) pal.text else pal.subtle });
        if (right != w.width) _ = pal.write(w, y, right, hint, .{ .fg = pal.focus });
    }
}

fn statusLine(s: *View, a: A, w: v.Window, y: u16, tick: i64, dock: Dock) !void {
    const pal = s.palette();
    const hint = try Doc.single(a, if (s.feedback.items.len != 0) s.feedback.items else s.hint.items);
    var accent = pal.focus;
    const unknown_bg = @max(s.unknown_bg, dock.unknown);
    const state: []const u8 = if (unknown_bg != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 46) "▲ unknown /ack-effects" else try a.print("▲ effects unknown ({d} + bg {d}) · /ack-effects", .{ s.unknown_effects, unknown_bg });
    } else if (s.unknown_effects != 0) blk: {
        accent = pal.@"error";
        break :blk if (w.width < 38) "▲ unknown /ack-effects" else try a.print("▲ effects unknown ({d}) · /ack-effects", .{s.unknown_effects});
    } else if (s.retry_at != 0) blk: {
        accent = pal.warning;
        break :blk try a.print("{s} retry {d}/{d} in {d}ms ({s})", .{ flower(tick - s.began), s.retry_n, s.retry_max, @max(0, s.retry_at - tick), try Doc.single(a, s.retry_reason.items) });
    } else if (s.status == .@"error" or s.status == .blocked) blk: {
        accent = pal.@"error";
        break :blk try a.print("▲ {s} {s}", .{ @tagName(s.status), try Doc.single(a, s.problem.items) });
    } else if (s.done_msg.items.len != 0) blk: {
        accent = if (s.done_hard) pal.@"error" else pal.warning;
        break :blk try a.print("● done · {s}", .{s.done_msg.items});
    } else switch (s.status) {
        .working => blk: {
            accent = pal.warning;
            break :blk try a.print("{s} working {s}", .{ flower(tick - s.began), try duration(a, @intCast(@max(0, tick - s.began))) });
        },
        .done => blk: {
            accent = pal.success;
            break :blk "● done";
        },
        else => "● idle",
    };
    const warning = unknown_bg != 0 or s.unknown_effects != 0;
    const reserve_arrow = s.hidden_rows > 0 and w.width >= 3 and (!warning or w.width >= theme.width(state) + 2);
    const left = if (reserve_arrow) theme.strip(w, 0, w.width - 2) else w;
    const steer = if (s.queued == 0) "" else if (s.steering.held and left.width >= 24) try a.print("steer {d} paused", .{s.queued}) else try a.print("steer {d}", .{s.queued});
    const show_steer = dock.inputs == 0 and steer.len > 0 and left.width >= steer.len + 2 and
        (!warning or left.width >= theme.width(state) + steer.len + 1);
    const reserved: u16 = if (show_steer) @intCast(steer.len + (if (left.width >= theme.width(state) + steer.len + 3) @as(usize, 3) else 1)) else 0;
    const available = left.width - reserved;
    const label = if (available < 3) mem.sliceTo(state, ' ') else state;
    var used = pal.write(theme.strip(left, 0, available), y, 0, label, .{ .fg = accent });
    if (show_steer) {
        if (reserved > steer.len + 1) used = pal.write(left, y, used, " ·", .{ .fg = pal.muted });
        used = pal.write(left, y, used + 1, steer, .{ .fg = pal.warning });
    }
    const known = dock.count - dock.unknown;
    if (dock.rows == 0 and known != 0 and left.width -| used >= 7) {
        used = pal.write(left, y, used, try a.print(" · bg {d}", .{known}), .{ .fg = pal.muted });
    }
    if (hint.len > 0 and left.width -| used > 3) {
        used = pal.write(left, y, used, " · ", .{ .fg = pal.muted });
        used = pal.write(left, y, used, hint, .{ .fg = pal.focus });
    }
    const room = w.width -| used -| 1;
    if (s.hidden_rows != 0) {
        const arrow: []const u8 = if (s.unread) "↓" else "↑";
        const tag = if (s.unread) "new" else arrow;
        const full = if (s.unread) try a.print("↓ new output · {d}L · End", .{s.hidden_rows}) else try a.print("↑ {d}L · End ↓", .{s.hidden_rows});
        const compact = try a.print("{s} {d}L End", .{ tag, s.hidden_rows });
        for ([_][]const u8{ full, compact, compact[0 .. compact.len - " End".len], tag, arrow }) |hint_text| {
            const size = theme.width(hint_text);
            if (size > room) continue;
            _ = pal.write(w, y, w.width - size, hint_text, .{ .fg = if (s.unread) pal.warning else pal.focus, .bold = s.unread });
            break;
        }
        return;
    }
    const action: []const u8 = if (s.bashGroup()) |index| blk: {
        const first = &s.blocks.items[index];
        break :blk if (first.expanded) "fold" else if (first.group.calls <= 1) "bash" else if (first.group.active()) "all" else "expand";
    } else "bash";
    const keys = try a.print("^O {s} · ^P logs", .{action});
    for ([_][]const u8{ try a.print("{s} · /context", .{keys}), keys, "^O · ^P", "^P" }) |text| {
        const size = theme.width(text);
        if (size > room) continue;
        _ = pal.write(w, y, w.width - size, text, .{ .fg = pal.muted });
        break;
    }
}

pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    if (win.height == 0 or win.width == 0) {
        s.selection = .{};
        return;
    }
    const pal = s.palette();
    pal.canvas(win);
    defer theme.wrapLinks(win);
    const tick = s.now();
    const cwd = try s.shortCwd(a);
    const model = try Doc.single(a, s.model);
    const status_y = try s.composer(a, win, editor);
    const search = Search.layout(editor, status_y);
    const dock = Dock.layout(if (search.top != 0) search.top else status_y, s.tasks, s.steering.len);
    if (dock.top == 0) {
        s.selection = .{};
        s.hidden_rows = 0;
    } else {
        // Keep card backgrounds out of terminal padding that extends row zero.
        const top_pad: u16 = @intFromBool(dock.top >= 3);
        const height = @max(1, dock.top - 1 - top_pad);
        try s.transcript(a, win.child(.{ .y_off = top_pad, .height = height }), tick, cwd, model);
        pal.selection(win, &s.selection, s); // viewport.y is already in screen coordinates
    }
    if (dock.rows != 0) try s.taskRows(a, win, dock, tick);
    if (dock.inputs != 0) try s.inputRows(a, win, dock);
    if (search.top != 0) try s.searchPanel(a, win, editor, search);
    if (win.height >= 2) try s.statusLine(a, win, status_y, tick, dock);
    if (win.height >= 3) try s.identity(a, win, cwd, model);
}

test "Bash folds long or archived successes, preserves short output and tails previews without blowing up nonzero exits" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    var lines: Bytes = .empty;
    for (1..31) |i| try lines.print(a, "row-{d}\n", .{i});
    try ui.update(.{ .tool_call = .{ .call_id = "k", .args = .{ .command = "test" } } });
    try ui.update(.{ .tool_started = "k" });
    try ui.update(.{ .tool_preview = .{ .id = "k", .text = lines.items, .total = lines.items.len } });
    const b = try ui.card("k");
    try b.doc.layout(a, 40);
    try t.expectEqual(@as(usize, 5), b.bodyCount());
    for ([_]bool{ false, true }) |failed| {
        try ui.update(.{ .tool_summary = .{
            .id = "k",
            .output = lines.items,
            .code = if (failed) @as(u8, 1) else 0,
            .failed = failed,
            .bytes = lines.items.len,
            .ms = 180,
        } });
        try b.doc.layout(a, 40);
        try t.expectEqual(0, b.bodyCount());
        ui.toggle(.bash);
        try t.expectEqual(@as(usize, 30), b.bodyCount());
        ui.toggle(.bash);
    }
    b.state = .ok;
    for ([_][]const u8{ "", "one", "one\ntwo\n", "one\ntwo\nthree", "1\n2\n3\n4\n" }, 0..) |text, n| {
        try b.doc.replace(a, text);
        try b.doc.layout(a, 40);
        try t.expectEqual(if (n <= 3) n else 0, b.bodyCount());
    }
    try ui.update(.{ .tool_summary = .{
        .id = "k",
        .output = "short\n",
        .code = 0,
        .failed = false,
        .bytes = 90000,
        .ms = 1,
        .archive = "out.log",
    } });
    try b.doc.layout(a, 40);
    try t.expectEqual(0, b.bodyCount());
    ui.toggle(.bash);
    try t.expectEqual(1, b.bodyCount());
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: Bytes = .empty;
    for (0..w.width) |x| try text.appendSlice(a, w.readCell(@intCast(x), y).?.char.grapheme);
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

fn expectBlank(w: v.Window, y: u16) !void {
    for (0..w.width) |x| {
        const cell = w.readCell(@intCast(x), y).?;
        try std.testing.expectEqual(v.Color.default, cell.style.bg);
        try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        try std.testing.expectEqualStrings("", cell.link.uri);
    }
}

fn expectRule(w: v.Window, y: u16) !void {
    for (0..w.width) |x| try std.testing.expectEqualStrings("─", w.readCell(@intCast(x), y).?.char.grapheme);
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
        try ui.render(a, w, &editor);
        try expectBlank(w, 0);
        try t.expectEqualStrings("┃ request", try rowText(a, w, 1));
        try t.expectEqual(pal.user_border, w.readCell(0, 1).?.style.fg);
        try t.expectEqual(pal.user_fg, w.readCell(2, 1).?.style.fg);
        try t.expectEqualStrings("o", w.readCell(4, 4).?.char.grapheme);
        try t.expectEqual(pal.text, w.readCell(4, 4).?.style.fg);
        for (0..w.width) |i| {
            const x: u16 = @intCast(i);
            try t.expectEqual(pal.user_bg, w.readCell(x, 1).?.style.bg);
            try t.expectEqual(v.Color.default, w.readCell(x, 4).?.style.bg);
            for ([_]u16{ 12, 13 }) |y| try t.expectEqual(pal.composer_bg, w.readCell(x, y).?.style.bg);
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
        "History search  Ctrl+R/↑ older · ↓ newer · Enter edit …",
        "› fix the failing test",
        "zig build test --summary all",
    };
    for (rows, 8..) |want, y| try t.expectEqualStrings(want, mem.trimStart(u8, try rowText(a, w, @intCast(y)), " "));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 11), "● idle"));
    const line = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, line, "❯ search: test ") and mem.endsWith(u8, line, " 2/3") and theme.width(line) == 56);
    try t.expect(w.screen.cursor.row == 13 and w.screen.cursor.col == 14);
    try t.expectEqual(ui.palette().selection_bg, w.readCell(55, 9).?.style.bg);
    try t.expectEqual(ui.palette().warning, w.readCell(19, 9).?.style.fg);
    // A long entry scrolls so the match stays in view; no match keeps the draft.
    try editor.remember(a, @as([120]u8, @splat('x')) ++ " test");
    editor.clear(a);
    _ = try editor.press(a, ctrl_r, false, false, 0);
    for ("test") |c| _ = try editor.press(a, .{ .codepoint = c, .text = &.{c} }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expect(mem.endsWith(u8, try rowText(a, w, 7), "x test"));
    _ = try editor.press(a, .{ .codepoint = 'q', .text = "q" }, false, false, 0);
    try ui.render(a, w, &editor);
    const none = try rowText(a, w, 13);
    try t.expect(mem.startsWith(u8, none, "❯ search: testq ") and mem.endsWith(u8, none, " no match"));
    try t.expect(mem.startsWith(u8, mem.trimStart(u8, try rowText(a, w, 10), " "), "History search"));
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

test "scroll hint counts visual rows and clears unread output on fit, End and restore" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const tall = try testWindow(a, 48, 18);
    const w = tall.child(.{ .height = 11 }); // four transcript rows
    try ui.update(.{ .text = "a\nb\nc\nd\ne\nf\ng\nabcdefghijklmnopqrstuvwxyz" });
    ui.scroll(-3);
    try ui.render(a, w, &.{});
    try ui.update(.{ .budget = .{} });
    try ui.render(a, w, &.{});
    try t.expectEqualStrings("b", try rowText(a, w, 1));
    try t.expect(mem.endsWith(u8, try rowText(a, w, 6), " ↑ 3L · End ↓"));
    try ui.update(.{ .text = "!" }); // no extra line
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 6), " ↓ new output · 3L · End"));
    const narrow = theme.strip(w, 0, 14);
    try ui.render(a, narrow, &.{});
    try t.expectEqualStrings("● idle  new 5L", try rowText(a, narrow, 6));
    try ui.render(a, tall, &.{});
    try expectRule(tall, 14);
    try t.expect(ui.anchor != null and !ui.unread);
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 6), " ↑ 3L · End ↓"));
    ui.scroll(3);
    try ui.render(a, w, &.{});
    try expectRule(w, 7);
    for ([_]rt.Report{
        .{ .reasoning = "thinking" },
        .{ .reasoning = "..." },
        .{ .tool_call = .{ .call_id = "x", .args = .{ .command = "echo" } } },
        .{ .tool_started = "x" },
        .{ .tool_preview = .{ .id = "x", .text = "live", .total = 4 } },
        .{ .tool_summary = .{ .id = "x", .output = "done", .code = 0, .failed = false, .bytes = 4, .ms = 1 } },
    }) |report| {
        ui.end();
        ui.scroll(-1);
        try ui.render(a, w, &.{});
        try t.expect(mem.endsWith(u8, try rowText(a, w, 6), " ↑ 1L · End ↓"));
        try ui.update(report);
        try ui.render(a, w, &.{});
        try t.expect(mem.find(u8, try rowText(a, w, 6), "new output") != null);
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    var engine = try rt.init(a, t.io, tmp.dir, &env, "/", .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    try ui.restore(&engine);
    try t.expect(ui.anchor == null and !ui.unread and ui.hidden_rows == 0);
    try ui.render(a, w, &.{});
    try expectRule(w, 7);
}

test "tiny chrome keeps the input and cursor clear of both footers and scroll hints" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    var editor: Editor = .{};
    try editor.set(a, "X");
    try ui.update(.{ .text = "a\nb\nc\nd\ne\nf" });
    const screen = try testWindow(a, 32, 9);
    for (0..32) |i| {
        const cols: u16 = @intCast(32 - i);
        const narrow = theme.strip(screen, 0, cols);
        ui.end();
        ui.home();
        try ui.render(a, narrow, &editor);
        if (cols >= 8) try t.expect(mem.find(u8, try rowText(a, narrow, 4), "↑") != null);
        try ui.update(.{ .text = "!" });
        for ([_]u16{ 4, 1, 2, 3, 5, 6, 7, 8, 9 }) |rows| {
            const w = narrow.child(.{ .height = rows });
            try ui.render(a, w, &editor);
            if (rows >= 6) {
                try t.expectEqual(@as(u16, @intFromBool(rows >= 8)), ui.selection.port.y);
                try t.expectEqual(@max(1, rows -| 7), ui.selection.port.height);
                if (rows >= 8) try expectBlank(w, 0);
                if (rows >= 7) try expectBlank(w, rows - 6);
            }
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 2) try t.expectEqualStrings("●", w.readCell(0, rows -| 5).?.char.grapheme);
            const y: u16 = if (rows < 4) @min(1, rows - 1) else rows - 3;
            const x: u16 = if (cols > 2) 2 else 0;
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis);
            try t.expectEqual(y, w.screen.cursor.row);
            try t.expectEqual(@min(x + 1, cols - 1), w.screen.cursor.col);
            if (cols > 2) try t.expectEqualStrings("❯", w.readCell(0, y).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 2);
            if (rows >= 5) try expectRule(w, y - 1);
            if (rows >= 6 and cols >= 10) try t.expect(mem.find(u8, try rowText(a, w, y - 2), "new") != null);
        }
    }
}

test "Bash command anchor survives growing groups, live previews, tables and temporary fit" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const tall = try testWindow(a, 80, 48);
    const short = tall.child(.{ .height = 10 });
    const narrow = theme.strip(short, 0, 24);
    for ([_][]const u8{ "first", "pin", "second", "third", "fourth" }) |id| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "",
            .failed = false,
            .code = 0,
            .bytes = 0,
            .ms = 1,
        } });
    }
    ui.toggle(.bash);
    ui.scroll(-1);
    try ui.render(a, short, &.{});
    const pin = try rowText(a, theme.strip(short, 0, 79), 1);
    try t.expect(mem.find(u8, pin, "#2 · pin") != null);
    for ([_][]const u8{ "fifth", "sixth", "seventh" }) |id| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_started = id });
        for ([_][]const u8{ "1", "1\n2\n3", "1\n2\n3\n4\n5\n6" }) |preview| {
            try ui.update(.{ .tool_preview = .{ .id = id, .text = preview, .total = preview.len } });
            try ui.render(a, narrow, &.{});
            try t.expect(mem.find(u8, try rowText(a, narrow, 1), "#2 · pin") != null);
            try ui.render(a, tall, &.{});
            try ui.render(a, short, &.{});
            try t.expectEqualStrings(pin, try rowText(a, theme.strip(short, 0, 79), 1));
        }
        try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "ok",
            .code = 0,
            .failed = false,
            .bytes = 2,
            .ms = 1,
        } });
    }
    try ui.update(.{ .text = "| Name | Value |\n|---|---|\n" });
    for (0..5) |_| {
        try ui.update(.{ .text = "| **item** | a longer wrapped value |\n" });
        try ui.render(a, narrow, &.{});
        try t.expect(mem.find(u8, try rowText(a, narrow, 1), "#2 · pin") != null);
        try ui.render(a, short, &.{});
        try t.expectEqualStrings(pin, try rowText(a, theme.strip(short, 0, 79), 1));
    }
}

test "transcript starts below the transparent top margin and both footer rows reach the viewport edges" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    var ui: View = .{
        .a = a,
        .io = t.io,
        .host = "local",
        .model = "m",
        .effort = "low",
        .active = try theme.load(a, t.io, null, "dawn"),
    };
    const pal = ui.palette();
    const text: [200]u8 = @splat('x');
    for ([_]u16{ 200, 80, 32, 31, 14, 3, 2, 1 }) |cols| {
        ui.clearHistory();
        try vx.resize(a, tty.writer(), .{ .rows = 24, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        const w = vx.window();
        const right = cols - 1;
        try ui.update(.{ .user = text[0..@max(1, cols -| 2)] });
        try ui.update(.{ .reasoning_done = text[0..@max(1, cols -| 4)] });
        ui.toggle(.thought);
        try ui.update(.{ .answer = try a.print("{s}\n---", .{text[0..cols]}) });
        try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "echo" } } });
        const output = text[0..@max(1, cols -| (4))];
        try ui.update(.{ .tool_summary = .{
            .id = "a",
            .output = output,
            .code = 0,
            .failed = false,
            .bytes = output.len,
            .ms = 1,
        } });
        try ui.render(a, w, &.{});
        try expectBlank(w, 0);
        try t.expectEqualStrings("┃", w.readCell(0, 1).?.char.grapheme);
        try t.expectEqual(pal.user_bg, w.readCell(right, 1).?.style.bg);
        if (cols > 4) {
            for ([_]u16{ 1, 4, 7 }) |y| try t.expectEqualStrings("x", w.readCell(right, y).?.char.grapheme);
        }
        try t.expectEqualStrings("◆", w.readCell(0, 6).?.char.grapheme);
        try t.expectEqualStrings("─", w.readCell(right, 8).?.char.grapheme);
        for ([_]u16{ 10, 11 }) |y| try t.expectEqualStrings("│", w.readCell(0, y).?.char.grapheme);
        if (cols > 4) try t.expectEqualStrings("x", w.readCell(right, 11).?.char.grapheme);
        try t.expectEqualStrings("", try rowText(a, w, 12));
        try expectRule(w, 20);
        try expectRule(w, 22);
        try t.expectEqualStrings("●", w.readCell(0, 19).?.char.grapheme);
        try t.expectEqualStrings("◆", w.readCell(0, 23).?.char.grapheme);
        if (cols >= 80) {
            try t.expect(mem.endsWith(u8, try rowText(a, w, 19), "^O bash · ^P logs · /context"));
            try t.expect(mem.endsWith(u8, try rowText(a, w, 23), "m · low"));
            try t.expectEqualStrings("w", w.readCell(right, 23).?.char.grapheme);
        }
    }
}

test "prose wraps whole words and retains its byte anchor across append and resize" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 12, .cols = 14, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try ui.update(.{ .user = "0123456789 change" });
    try ui.update(.{ .reasoning = "a successful" });
    ui.toggle(.thought);
    ui.palette().canvas(w);
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqualStrings("┃ 0123456789", try rowText(a, w, 0));
    try t.expectEqualStrings("┃ change", try rowText(a, w, 1));
    try t.expectEqualStrings("  │ a", try rowText(a, w, 4));
    try t.expectEqualStrings("  │ successful", try rowText(a, w, 5));

    ui.clearHistory();
    try ui.update(.{ .text = "alpha change beta gamma delta epsilon\nmore\nmore\nmore" });
    ui.home();
    ui.scroll(2);
    for ([_]u16{ 7, 12, 9, 7 }, 0..) |width, i| {
        if (i != 0) try ui.update(.{ .text = " tail" });
        const pane = w.child(.{ .width = width + 1, .height = 3 }); // one extra column for the thumb
        ui.palette().canvas(pane);
        try ui.transcript(a, pane, 0, "", "");
        try t.expectEqual(6, ui.anchor.?.byte.?);
        try t.expectEqualStrings(if (width == 12) "alpha change" else "change", try rowText(a, theme.strip(pane, 0, width), 0));
        if (i == 1) try ui.transcript(a, w, 0, "", ""); // even when everything temporarily fits
    }
}

test "completed siblings collapse to one summary and two amber anchors, live single shows five lines" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const w = try testWindow(a, 108, 26);
    for (0..8) |i| {
        const id = try a.print("id-{d}", .{i});
        const cmd = try a.print("sed -n 1,40p file-{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
        try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "not shown\n",
            .code = if (i % 2 == 0) 0 else 1,
            .failed = i % 2 != 0,
            .bytes = 10,
            .ms = 20000,
        } });
    }
    try ui.update(.{ .answer = "after" });
    try ui.update(.{ .tool_call = .{ .call_id = "d", .args = .{ .command = "cat foo" } } });
    try ui.update(.{ .tool_started = "d" });
    try ui.update(.{ .tool_preview = .{ .id = "d", .text = "1\n2\n3\n4\n5\n6\n", .total = 12 } });
    const tick = ui.callAt(8).since + 23000;
    for (std.enums.values(theme.Builtin)) |name| {
        ui.active = try theme.load(a, t.io, null, @tagName(name));
        const pal = ui.palette();
        pal.canvas(w);
        try ui.transcript(a, w, tick, "", "");
        const title = try rowText(a, w, 0);
        try t.expect(mem.startsWith(u8, title, "│ ▸ Bash · 8 calls · 4 exit≠0 · 2m40s"));
        try t.expect(mem.endsWith(u8, title, "───") and mem.find(u8, title, "^O") == null);
        try t.expectEqual(pal.border, w.readCell(0, 0).?.style.fg);
        for ([_]u16{ 1, 2 }, [_][]const u8{ "#6 · log", "#8 · log" }) |y, label| {
            const row = try rowText(a, w, y);
            try t.expect(mem.startsWith(u8, row, "│   · exit=1 read 1,40p file-"));
            try t.expect(mem.endsWith(u8, row, label));
            try t.expectEqual(pal.warning, w.readCell(0, y).?.style.fg);
            try t.expectEqual(pal.warning, w.readCell(6, y).?.style.fg);
            for (0..w.width) |x| try t.expectEqual(v.Color.default, w.readCell(@intCast(x), y).?.style.bg);
        }
        try t.expectEqualStrings("", try rowText(a, w, 3));
        try t.expectEqualStrings("◆ Hanu", try rowText(a, w, 4));
        try t.expectEqualStrings("after", try rowText(a, w, 5));
        const live = try rowText(a, w, 7);
        try t.expect(mem.find(u8, live, "read foo") != null and mem.endsWith(u8, live, "23s/120s"));
        try t.expectEqual(pal.warning, w.readCell(0, 7).?.style.fg);
        try t.expectEqualStrings("2", w.readCell(4, 8).?.char.grapheme);
        try t.expectEqualStrings("6", w.readCell(4, 12).?.char.grapheme);
    }
    for (1..41) |cols| {
        const narrow = theme.strip(w, 0, @intCast(cols));
        try ui.render(a, narrow, &.{});
        try t.expectEqualStrings("│", narrow.readCell(0, 1).?.char.grapheme);
    }
}

test "hard outcomes stay visible with four tail lines, exclusive counts and actual log ordinals" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 144, 38);
    for (0..12) |i| {
        const id = try a.print("call-{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = try a.print("echo {d}", .{i}) } } });
        switch (i) {
            0...3 => try ui.restoreNode(a, .{ .tool_exec = .{
                .call_id = id,
                .exit_code = if (i == 2) null else 137,
                .timed_out = i < 2,
                .cancelled = i == 1,
                .log_incomplete = i == 3,
                .head_tail_output = "1\n2\n3\n4\n5\n6\n",
            } }),
            10 => try ui.update(.{ .tool_started = id }),
            11 => {},
            else => try ui.update(.{ .tool_summary = .{
                .id = id,
                .output = "hidden",
                .code = 0,
                .failed = false,
                .bytes = 6,
                .ms = 0,
            } }),
        }
    }
    const tick = ui.callAt(10).since + 1200;
    try ui.transcript(a, w, tick, "", "");
    const title = try rowText(a, w, 0);
    for ([_][]const u8{ "1 timeout", "1 cancelled", "1 no exit", "1 incomplete", "1 running", "1 queued" }) |label| try t.expect(mem.find(u8, title, label) != null);
    try t.expectEqualStrings("│   … 7 earlier calls (3 ok · 1 exit≠0)", try rowText(a, w, 1));
    for ([_][]const u8{ "TIMEOUT", "CANCELLED", "NO_EXIT", "incomplete" }, 0..) |label, i| {
        const y: u16 = @intCast(2 + 5 * i);
        const row = try rowText(a, w, y);
        try t.expect(mem.find(u8, row, label) != null);
        try t.expect(mem.endsWith(u8, row, try a.print("#{d} · log", .{i + 1})));
        try t.expectEqual(ui.palette().@"error", w.readCell(0, y).?.style.fg);
        try t.expectEqualStrings("3", w.readCell(4, y + 1).?.char.grapheme);
        try t.expectEqualStrings("6", w.readCell(4, y + 4).?.char.grapheme);
    }
    try t.expectEqualStrings("│ #8 · echo 7", try rowText(a, w, 22));
    try t.expectEqualStrings(spinner(tick), w.readCell(2, 25).?.char.grapheme);
    try t.expectEqualStrings("○", w.readCell(4, 26).?.char.grapheme);
    try ui.update(.rollback);
    ui.palette().canvas(w);
    try ui.transcript(a, w, tick, "", "");
    try t.expect(mem.find(u8, try rowText(a, w, 21), "UNKNOWN") != null);
    try t.expectEqual(22, ui.selection.port.total);
}

test "a command remains anchored when new calls displace the live tail and the group finishes" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 80, 11);
    for (0..12) |i| {
        const id = try a.print("call-{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_started = id });
        try ui.update(.{ .tool_preview = .{ .id = id, .text = "1\n2\n3", .total = 5 } });
        try ui.render(a, w, &.{});
        if (i == 5) ui.scroll(-3);
        if (i >= 5) {
            try ui.render(a, w, &.{});
            try t.expectEqual(2, ui.anchor.?.block);
            try t.expect(mem.startsWith(u8, try rowText(a, w, 1), "│ #3 · call-2"));
            if (i > 5) try t.expect(mem.find(u8, try rowText(a, w, 6), "↓ new output") != null);
        }
        try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "done",
            .code = 0,
            .failed = false,
            .bytes = 4,
            .ms = 1,
        } });
        try ui.render(a, w, &.{});
        if (i >= 5) try t.expect(mem.startsWith(u8, try rowText(a, w, 1), "│ #3 · call-2"));
    }
    ui.end();
    try ui.render(a, w, &.{});
    try t.expectEqual(1, ui.selection.port.total);
    ui.toggle(.bash);
    try ui.render(a, w, &.{});
    try t.expectEqual(13, ui.selection.port.total);
    try expectBlank(w, 0);
    try t.expect(ui.covered == ui.selection.port.top);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 1), "│ ▾ Bash · 12 calls"));
    try t.expect(mem.find(u8, try rowText(a, w, 4), "#12 · call-11") != null);
    ui.home();
    try ui.render(a, w, &.{});
    try t.expectEqual(2, ui.visibleCall().?);
    try t.expect(mem.find(u8, try rowText(a, w, 2), "1ms · 4 B · 1L") != null);
    ui.toggle(.bash);
    try ui.render(a, w, &.{});
    try t.expectEqual(1, ui.selection.port.total);
}

test "restore marks incomplete answers even when only reasoning survived" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "draft", .status = .incomplete } });
    try t.expect(s.visibleBlock(.assistant).?.incomplete);
    try t.expectEqualStrings("draft", s.visibleBlock(.assistant).?.doc.text.items);
    try s.restoreNode(a, .{ .model_turn = .{ .reasoning_summary = "thinking", .status = .incomplete } });
    try t.expect(s.visibleBlock(.assistant).?.incomplete);
    try t.expectEqualStrings("", s.visibleBlock(.assistant).?.doc.text.items);
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "answer" } });
    try t.expect(!s.visibleBlock(.assistant).?.incomplete);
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
    }, "/a\"\n]");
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
        try s.render(a, win, &.{});
        const pal = s.palette();
        try t.expectEqualStrings("T", win.readCell(0, 2).?.char.grapheme);
        for ([_]u16{ 0, 2, 63 }) |x| {
            const style = win.readCell(x, 2).?.style;
            try t.expectEqual(v.Color.default, style.bg);
            try t.expectEqual(fg, style.fg.rgb);
        }
        try t.expectEqual(pal.overlay_bg, win.readCell(5, 2).?.style.bg);
        try t.expectEqual(pal.code, win.readCell(5, 2).?.style.fg);
        try t.expectEqual(pal.success, win.readCell(2, 4).?.style.fg);
        try t.expectEqual(pal.@"error", win.readCell(2, 5).?.style.fg);
        try t.expectEqual(pal.diff_add_bg, win.readCell(2, 4).?.style.bg);
        try t.expectEqual(pal.diff_del_bg, win.readCell(2, 5).?.style.bg);
        try t.expectEqual(pal.border, win.readCell(0, 3).?.style.fg);
        try t.expectEqual(v.Color.default, win.readCell(0, 3).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 12).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 14).?.style.bg);
        try t.expectEqual(v.Color.default, win.readCell(0, 15).?.style.bg);
        for (vx.screen.buf) |cell| try t.expect(cell.style.fg == .rgb);
    }
    s.active.colors = try theme.parseJson(a,
        \\{"base":"mist","colors":{"code":"#112233","overlay_bg":"","error":"#654321"}}
    );
    try s.render(a, win, &.{});
    try t.expectEqual(RGB{ 0x11, 0x22, 0x33 }, win.readCell(5, 2).?.style.fg.rgb);
    try t.expectEqual(v.Color.default, win.readCell(5, 2).?.style.bg);
    try t.expectEqual(RGB{ 0x65, 0x43, 0x21 }, win.readCell(2, 5).?.style.fg.rgb);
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
        try t.expect(thought.incomplete and answer.incomplete and !thought.staged and !answer.staged);
        try t.expectEqualStrings("why", thought.doc.text.items);
        try t.expectEqualStrings("draft", answer.doc.text.items);
        try t.expectEqual(2, ui.calls.items.len);
        for (calls, 0..) |call, i| {
            const b = ui.callAt(i);
            try t.expectEqualStrings(call.call_id, b.id);
            try t.expect(b.state == .not_started and !b.staged and !b.expanded and b.bodyCount() == 0);
        }
        const w = try testWindow(a, 80, 12);
        try ui.transcript(a, w, 0, "", "");
        for ([_]u16{ 0, 2 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), m.feedback.incomplete) != null);
        const title = try rowText(a, w, 5);
        try t.expect(mem.find(u8, title, "2 not started") != null and mem.find(u8, title, "0ms") == null);
        try t.expectEqual(6, ui.selection.port.total);
        ui.toggle(.bash);
        try ui.transcript(a, w, 0, "", "");
        try t.expectEqualStrings("○", w.readCell(5, 6).?.char.grapheme);
        try t.expectEqual(ui.palette().muted, w.readCell(5, 6).?.style.fg);
        try ui.logRow(a, w, 10, 0, .{});
        for ([_]u16{ 6, 7, 10 }) |y| {
            const row = try rowText(a, w, y);
            try t.expect(mem.find(u8, row, "NOT STARTED") != null);
            try t.expect(mem.find(u8, row, "0ms") == null and mem.find(u8, row, "0 B") == null);
        }
        try ui.transcript(a, theme.strip(w, 0, 28), 0, "", "");
        try t.expect(mem.find(u8, try rowText(a, w, 5), "2NS") != null);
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
        try ui.transcript(a, w, 0, "", "");
        try ui.logRow(a, w, 5, 0, .{});
        for ([_]u16{ 0, 5 }) |y| try t.expect(mem.find(u8, try rowText(a, w, y), "incomplete") != null);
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
        for ([_]u16{ 3, 7, 11, 20 }) |width| {
            const w = try testWindow(a, width, 40);
            try ui.transcript(a, w, 0, "", "");
            try t.expectEqual(.prose, ui.blocks.items[0].doc.mode);
            var visible: Bytes = .empty;
            for (0..ui.blocks.items[0].bodyCount()) |i| {
                const y: u16 = @intCast(i);
                const rail = w.readCell(0, y).?;
                try t.expectEqualStrings("┃", rail.char.grapheme);
                try t.expectEqual(if (kind == .effects) pal.@"error" else pal.warning, rail.style.fg);
                try t.expectEqual(pal.tool_bg, w.readCell(width - 1, y).?.style.bg);
                try t.expectEqual(pal.text, w.readCell(2, y).?.style.fg);
                try visible.appendSlice(a, try rowText(a, theme.strip(w, 2, width - 2), y));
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

test "done projects exit counts without rewriting the wire status; clean done stays green" {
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
    try t.expect(mem.find(u8, try rowText(a, w, 3), "● done · 1 exit≠0") != null);
    try t.expectEqual(ui.palette().warning, w.readCell(0, 3).?.style.fg);
    try ui.update(.{ .user = "new" });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .working = .{} } });
    try ui.update(.{ .status = .{ .done = .{} } });
    try ui.render(a, w, &.{});
    try t.expectEqual(ui.palette().success, w.readCell(0, 3).?.style.fg);
    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    try ui.update(.{ .status = .idle });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    ui.clearHistory();
    try t.expectEqual(0, ui.done_msg.items.len);
}

test "one bottom bar keeps input share, not exact telemetry, separate from status and keys" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const screen = try testWindow(a, 120, 9);
    var editor: Editor = .{};
    try editor.set(a, "X");
    for ([_]u64{ 0, 922000 }, [_][]const u8{ "—/?", "—/922k" }) |cap, expected| {
        try ui.update(.{ .budget = .{ .capacity = cap } });
        try ui.render(a, screen, &editor);
        const line = try rowText(a, screen, 8);
        try t.expect(mem.find(u8, line, expected) != null);
        for ([_][]const u8{ "%", "━", "─", "cache", "Σ", "hit" }) |bad| try t.expect(mem.find(u8, line, bad) == null);
    }
    const b: m.Budget = .{
        .capacity = 922000,
        .last_in = 150200,
        .last_cached = 75000,
        .last_out = 50,
        .usage = .{
            .context = 150250,
            .input = 420000,
            .output = 18400,
            .cached = 400000,
            .turn = 12,
        },
    };
    try ui.update(.{ .budget = b });
    for (1..121) |cols| {
        const w = theme.strip(screen, 0, @intCast(cols));
        try ui.render(a, w, &editor);
        const line = try rowText(a, w, 8);
        const status = try rowText(a, w, 4);
        try t.expectEqualStrings("X", w.readCell(if (cols < 3) 0 else 2, 6).?.char.grapheme);
        try t.expectEqualStrings("●", w.readCell(0, 4).?.char.grapheme);
        try t.expectEqualStrings("◆", w.readCell(0, 8).?.char.grapheme);
        if (cols >= 16) try t.expect(mem.find(u8, line, "150.2k/922k") != null);
        try t.expectEqual(cols >= 60, mem.find(u8, line, "━─────── ~16%") != null);
        for ([_][]const u8{ "hit ", "turn ", "Σ", "ws#", "cost", "^P" }) |bad| try t.expect(mem.find(u8, line, bad) == null);
        if (cols >= 40) try t.expect(mem.endsWith(u8, status, "^O bash · ^P logs · /context"));
        if (cols == 17) try t.expect(mem.endsWith(u8, status, "^O · ^P"));
        if (cols == 10) try t.expect(mem.endsWith(u8, status, "^P"));
    }
    try ui.update(.{ .budget = b.configured(0, 0) });
    try ui.render(a, screen, &editor);
    const unknown = try rowText(a, screen, 8);
    try t.expect(mem.find(u8, unknown, "150.2k/?") != null);
    for ([_][]const u8{ "%", "━", "─", "cache", "$0" }) |bad| try t.expect(mem.find(u8, unknown, bad) == null);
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
        try t.expect(mem.find(u8, try rowText(a, w, 4), try a.print("working {s} · steer 2", .{expected})) != null);
    }
}

test "soft threshold changes only the footer usage color, not the bar or text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 100, 9);
    const pal = ui.palette();
    var baseline: ?[]const u8 = null;
    for ([_]u64{ 0, 44, 43, 30 }, [_]bool{ false, false, true, true }) |soft, warn| {
        try ui.update(.{ .budget = .{ .capacity = 100, .last_in = 43, .soft_budget = soft } });
        try ui.render(a, w, &.{});
        const line = try rowText(a, w, 8);
        if (baseline) |text| try t.expectEqualStrings(text, line) else baseline = line;
        const at = mem.find(u8, line, "━━━───── ~43%  43/100").?;
        const x = theme.width(line[0..at]);
        try t.expectEqual(pal.accent, w.readCell(x, 8).?.style.fg);
        try t.expectEqual(pal.border, w.readCell(x + 7, 8).?.style.fg);
        const color = if (warn) pal.warning else pal.subtle;
        try t.expectEqual(color, w.readCell(x + 9, 8).?.style.fg);
        try t.expectEqual(color, w.readCell(x + 15, 8).?.style.fg);

        try ui.update(.{ .budget = .{ .last_in = 43, .soft_budget = soft } });
        for ([_]u16{ 5, 12, 32, 59, 60, 100 }) |cols| {
            const narrow = theme.strip(w, 0, cols);
            try ui.render(a, narrow, &.{});
            const unknown = try rowText(a, narrow, 8);
            const pos = mem.find(u8, unknown, "43/?").?;
            try t.expectEqual(color, narrow.readCell(theme.width(unknown[0..pos]), 8).?.style.fg);
            for ([_][]const u8{ "%", "━", "─" }) |bad| try t.expect(mem.find(u8, unknown, bad) == null);
        }
    }
    try ui.update(.{ .budget = .{ .soft_budget = 1 } });
    try ui.render(a, w, &.{});
    const line = try rowText(a, w, 8);
    const at = mem.find(u8, line, "—/?").?;
    try t.expectEqual(pal.subtle, w.readCell(theme.width(line[0..at]), 8).?.style.fg);
}

test "footer replaces stale share with file size and warns from exactly six MiB" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 120, 9);
    const root: m.Budget = .{ .capacity = 100, .soft_budget = 43 };
    var b = root.measured(.{ .input = 43, .output = 6 });
    const threshold = 6 * 1024 * 1024;
    for ([_]bool{ false, true }) |stale| {
        b.last_stale = stale;
        for ([_]usize{ 123, threshold - 1, threshold }) |size| {
            b.file.bytes = size;
            try ui.update(.{ .budget = b });
            try ui.render(a, w, &.{});
            const line = try rowText(a, w, 8);
            try t.expectEqual(!stale and size < threshold, mem.find(u8, line, "~43%  43/100") != null);
            try t.expect(mem.find(u8, line, "hit") == null);
            try t.expectEqual(stale, mem.find(u8, line, "edited · file ") != null);
            try t.expect(mem.find(u8, line, "Σ") == null);
            if (stale) {
                for ([_][]const u8{ "%", "─", "━", "43/100" }) |bad| try t.expect(mem.find(u8, line, bad) == null);
                if (size == 123) try t.expect(mem.find(u8, line, "123 B/8 MiB") != null);
            }
            if (mem.find(u8, line, "file ")) |at| {
                try t.expectEqual(if (size == threshold) ui.palette().warning else ui.palette().subtle, w.readCell(theme.width(line[0..at]), 8).?.style.fg);
            } else try t.expect(!stale and size < threshold);
        }
    }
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
            try ui.transcript(a, w, 0, "", "");
            var text: Bytes = .empty;
            for (0..ui.blocks.items[0].bodyCount()) |y| {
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

test "welcome and identity use the left edge and leave the full-width composer clear" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "high" };
    try ui.update(.{ .cwd = "/repo" });
    try put(a, &ui.branch, "topic");
    const w = try testWindow(a, 108, 13);
    var editor: Editor = .{};
    const line: [106]u8 = @splat('x');
    try editor.set(a, &line);
    try ui.render(a, w, &editor);
    try expectBlank(w, 0);
    try t.expectEqualStrings("◆ Hanu", try rowText(a, w, 1));
    try t.expectEqualStrings("fixture · /repo", try rowText(a, w, 2));
    try t.expectEqualStrings("Ask a question.", try rowText(a, w, 4));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 5), "Enter send"));
    try expectRule(w, 9);
    try t.expectEqualStrings("❯ " ++ line, try rowText(a, w, 10));
    try expectRule(w, 11);
    const status = try rowText(a, w, 8);
    const identity_line = try rowText(a, w, 12);
    try t.expect(mem.startsWith(u8, status, "● idle") and mem.endsWith(u8, status, "/context"));
    try t.expect(mem.startsWith(u8, identity_line, "◆ Hanu  /repo (topic)") and mem.endsWith(u8, identity_line, "fixture · high"));
    try t.expectEqual(w.width, theme.width(status));
    try t.expectEqual(w.width, theme.width(identity_line));
}

test "Advisor branding preserves the budget on narrow screens" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "fixture", .effort = "low", .role = .advisor };
    var editor: Editor = .{};
    ui.budget = .{ .last_in = 42, .capacity = 200 };
    for ([_]u16{ 108, 16, 9, 6, 5, 4, 3 }) |width| {
        const w = try testWindow(a, width, 13);
        try ui.render(a, w, &editor);
        const footer = try rowText(a, w, 12);
        if (width >= 6) try t.expect(mem.find(u8, footer, "42/200") != null) else try t.expectEqualStrings("◆", footer);
        if (width <= 6) try t.expectEqualStrings(if (width < 5) "◆" else "◆ Adv", try rowText(a, w, 1));
        if (width == 108) {
            try t.expectEqualStrings("◆ Hanu Advisor", try rowText(a, w, 1));
            try t.expect(mem.startsWith(u8, footer, "◆ Hanu Advisor"));
        } else if (width == 16) try t.expect(mem.startsWith(u8, footer, "◆ Adv"));
    }
}

test "working and retry breathe one cell per frame and static states do not animate" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 110, 8);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const expected = [_][]const u8{ "·", "✢", "✳", "∗", "✻", "✽", "✻", "∗", "✳", "✢", "·" };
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
            try t.expectEqual(ui.palette().warning, icon.style.fg);
            const label = if (retry) " retry 2/3 in " else try a.print(" working {d}s", .{@divFloor(elapsed, 1000)});
            try t.expect(mem.startsWith(u8, try rowText(a, w, 6), try a.print("{s}{s}", .{ glyph, label })));
        }
    }
    for ([_]m.ProgramStatus{ .idle, .{ .done = .{} }, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }, [_][]const u8{ "● idle", "● done", "▲ blocked", "▲ error" }) |state, label| {
        try ui.update(.{ .status = state });
        for ([_]i64{ 0, frame_ms, 1900 }) |tick| {
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 6, ui.began + tick, .{});
            try t.expect(mem.startsWith(u8, try rowText(a, w, 6), label));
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
        try ui.transcript(a, win, 0, "", "");
        const span: Selection.Range = .{ .focus = .{ .row = 0, .col = 0 }, .anchor = .{ .row = ui.selection.port.total - 1, .col = width - 1 } };
        const result = try span.extract(a, &ui);
        try t.expectEqualStrings("Start\n" ++ prompt ++ "\nthinking\necho hi\n" ++ body ++ "\nA heading\nalpha   change and label beta\n  abcdefghijklmnopqrstuvwxyz", result.items);
    }
}

test "selection hits either half of a cluster, preserves both OSC 8 cells and scrolls back to live" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .answer = "[界👩‍🚀](https://example.test)\n2\n3\n4\n5\n6" });
    const w = try testWindow(a, 15, 11);
    ui.home();
    try ui.render(a, w, &.{});
    try t.expectEqualStrings("▕", w.readCell(14, 1).?.char.grapheme);
    for (0..4) |x| {
        const pt: Selection.Point = .{ .row = 1, .col = @intCast(x) };
        ui.selection.range = .{ .anchor = pt, .focus = pt };
        try ui.render(a, w, &.{});
        const text = try ui.selection.range.?.extract(a, &ui);
        try t.expectEqualStrings(if (x < 2) "界" else "👩‍🚀", text.items);
        for (0..2) |i| {
            const cell = w.readCell(@intCast((x & 2) + i), 2).?;
            try t.expectEqual(ui.palette().selection_bg, cell.style.bg);
            try t.expectEqualStrings("https://example.test", cell.link.uri);
        }
        try expectBlank(w, 0);
    }
    try t.expect(try ui.mouse(.{ .col = 14, .row = 1, .kind = .press, .button = .left }));
    try t.expect(try ui.mouse(.{ .col = 10, .row = 4, .kind = .drag, .button = .left }));
    try t.expect(try ui.mouse(.{ .col = 10, .row = 4, .kind = .release, .button = .left }));
    try ui.render(a, w, &.{});
    try t.expect(ui.anchor == null and ui.selection.range == null and ui.pending.items.len == 0);
    try t.expectEqualStrings("▕", w.readCell(14, 4).?.char.grapheme);
}

test "streaming invalidation cancels the entire drag before or after reflow, not static history" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const w = try testWindow(a, 48, 14);
    for ([_]bool{ false, true }) |paint| {
        for (0..4) |case| {
            var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
            try ui.update(.{ .user = "ask" });
            if (case == 2) {
                try ui.update(.{ .tool_started = "demo" });
                try ui.update(.{ .tool_preview = .{
                    .id = "demo",
                    .text = "one\ntwo\nthree\nfour\nfive",
                    .total = 23,
                } });
            } else try ui.update(.{ .text = if (case == 1) "**hello" else "abc def" });
            try ui.transcript(a, w, 0, "", "");
            const y: u16 = switch (case) {
                2 => 4,
                3 => 0,
                else => 3,
            };
            _ = try ui.mouse(.{
                .row = if (case == 0) 0 else y,
                .col = if (case == 2) 4 else 2,
                .kind = .press,
                .button = .left,
            });
            _ = try ui.mouse(.{ .row = y, .col = switch (case) {
                0 => 2,
                3 => 4,
                else => 6,
            }, .kind = .drag, .button = .left });
            try t.expect(ui.selection.range != null);
            if (case == 2) {
                try ui.update(.{ .tool_preview = .{
                    .id = "demo",
                    .text = "one\ntwo\nthree\nfour\nfive\nsix",
                    .total = 27,
                } });
            } else try ui.update(.{ .text = if (case == 1) "**" else "g" });
            if (paint) try ui.transcript(a, w, 0, "", "");
            _ = try ui.mouse(.{ .row = y, .col = 6, .kind = .release, .button = .left });
            if (case == 3) {
                try t.expectEqualStrings(try proto.clipboard(a, "ask"), ui.pending.items);
            } else {
                try t.expectEqual(0, ui.pending.items.len);
                try t.expect(ui.selection.range == null and ui.selection.press == null);
                try t.expectEqualStrings("Selection cancelled: output changed", ui.feedback.items);
            }
        }
    }
}

test "wheel then drag is frame independent and can select an unpainted Bash command" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]bool{ false, true }) |paint| {
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
        const w = try testWindow(a, 24, 11);
        try ui.update(.{ .answer = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj" });
        try ui.render(a, w, &.{});
        try t.expectEqual(7, ui.selection.port.top);
        _ = try ui.mouse(.{ .row = 3, .col = 0, .kind = .press, .button = .left });
        ui.scroll(-3);
        if (paint) try ui.render(a, w, &.{});
        _ = try ui.mouse(.{ .row = 1, .col = 0, .kind = .drag, .button = .left });
        _ = try ui.mouse(.{ .row = 1, .col = 0, .kind = .release, .button = .left });
        try t.expectEqual(3, ui.selection.port.top);
        try t.expectEqualStrings(try proto.clipboard(a, "c\nd\ne\nf\ng\nh\ni"), ui.pending.items);
    }
    const w = try testWindow(a, 40, 11);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "demo" } } });
    try ui.update(.{ .tool_summary = .{
        .id = "a",
        .output = "data",
        .code = 0,
        .failed = false,
        .bytes = 4,
        .ms = 1,
    } });
    try ui.update(.{ .answer = "a\nb\nc\nd\ne" });
    try ui.render(a, w, &.{});
    _ = try ui.mouse(.{ .row = 3, .col = 0, .kind = .press, .button = .left });
    for (0..10) |_| _ = try ui.mouse(.{ .row = 1, .col = 0, .kind = .drag, .button = .left });
    _ = try ui.mouse(.{ .row = 1, .col = 0, .kind = .release, .button = .left });
    const text = "demo\ndata\na\nb\nc\nd";
    try t.expectEqualStrings(try proto.clipboard(a, text), ui.pending.items);
    try ui.render(a, w, &.{});
    try t.expectEqualStrings(text, (try ui.selection.range.?.extract(a, &ui)).items);
}

test "table selection retains empty slots, logical records, clipped glyphs and skipped span spaces" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const examples = [_]struct { u16, []const u8, []const u8 }{
        .{ 40, "|A|B|C|\n|---|---|---|\n|X||Z|\n||Y||\n||||", "A\tB\tC\nX\t\tZ\n\tY\t\n\t\t" },
        .{ 6, "**abc **   def\nabc   **def**", "abc    def\nabc   def" },
        .{ 7, "|A|B|\n|---|---|\n|abcd|WXYZ|\n|a b|**cd**|", "A\tB\nabcd\tWXYZ\na b\tcd" },
    };
    for (examples) |case| {
        ui.clearHistory();
        try ui.update(.{ .answer = case[1] });
        try ui.transcript(a, try testWindow(a, case[0], 20), 0, "", "");
        const reverse: Selection.Range = .{ .anchor = .{ .row = ui.selection.port.total - 1, .col = case[0] - 1 }, .focus = .{ .row = 0, .col = 0 } };
        try t.expectEqualStrings(case[2], (try reverse.extract(a, &ui)).items);
    }
    const partial: Selection.Range = .{ .anchor = .{ .row = 4, .col = 2 }, .focus = .{ .row = 4, .col = 4 } };
    try t.expectEqualStrings("b\tW", (try partial.extract(a, &ui)).items);
    for (0..3) |ms| {
        _ = ui.selection.mouse(&ui, .{ .row = 5, .col = 1, .kind = .press, .button = .left }, @intCast(ms), true);
        _ = ui.selection.mouse(&ui, .{
            .row = 5,
            .col = 1,
            .kind = .release,
            .button = .left,
        }, @intCast(ms), true);
    }
    try t.expectEqualStrings("abcd\tWXYZ", (try ui.selection.range.?.extract(a, &ui)).items);
}

test "selection ends at actual last column, skips invisible bodies and uses one table width per frame" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .user = "abcdef" });
    try ui.render(a, try testWindow(a, 20, 12), &.{});
    _ = try ui.mouse(.{ .row = 1, .col = 4, .kind = .press, .button = .left });
    _ = try ui.mouse(.{ .row = 3, .col = 0, .kind = .drag, .button = .left });
    _ = try ui.mouse(.{ .row = 3, .col = 0, .kind = .release, .button = .left });
    try t.expectEqualStrings(try proto.clipboard(a, "cdef"), ui.pending.items);
    try ui.render(a, try testWindow(a, 2, 12), &.{});
    try t.expect(ui.selectionRow(0) == null);
    ui.clearHistory();
    try ui.update(.{ .answer = "|A|B|\n|---|---|\n|1|2|" });
    const w = try testWindow(a, 7, 12);
    for (0..2) |_| {
        try ui.render(a, w, &.{});
        const port = ui.selection.port;
        try t.expectEqual(6, ui.blocks.items[0].doc.width);
        try t.expectEqual(ui.blocks.items[0].doc.width, port.cols());
        try t.expectEqual(port.height, port.thumb().?.len);
        try t.expectEqualStrings("▕", w.readCell(port.cols(), 1).?.char.grapheme);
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
    try ui.transcript(a, w, 0, "", "");
    const h = w.readCell(0, 1).?;
    const q = w.readCell(2, 2).?;
    try t.expect(h.style.bold and q.style.italic and h.style.ul_style == .off and q.style.ul_style == .off);
    try t.expectEqual(ui.palette().accent, h.style.fg);
    try t.expectEqual(ui.palette().subtle, q.style.fg);
    try t.expectEqualStrings(url ++ "%E3%80%82", w.readCell(0, 3).?.link.uri);
    try t.expectEqualStrings(url, w.readCell(2, 3).?.link.uri);
    try t.expectEqual(ui.palette().link, w.readCell(0, 3).?.style.fg);
    try t.expectEqual(.single, w.readCell(0, 3).?.style.ul_style);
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
    try ui.render(a, win, &.{});
    try t.expectEqualStrings(request, ui.blocks.items[0].original_user.?);
    for (ui.blocks.items[1..]) |b| try t.expect(b.original_user == null);
    try t.expectEqualStrings("┃ hc:t86  See …/a1/brief.md", try rowText(a, win, 1));
    try t.expectEqualStrings(url, win.readCell(2, 2).?.link.uri);
    const span: Selection.Range = .{ .anchor = .{ .row = 0, .col = 14 }, .focus = .{ .row = 0, .col = 26 } };
    try t.expectEqualStrings("…/a1/brief.md", (try span.extract(a, &ui)).items);
}

test "nonconsecutive prefixes, wide glyphs and clipping share one preview with selection, never raw log text" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    defer ui.deinit();
    const setup = "export PROJECT=/very/long/path && ";
    const raw = setup ++ "cat 界界-target.txt\nnext";
    try ui.update(.{ .cwd = "/tmp/project" });
    for ([_][]const u8{ setup ++ "make", "rg needle /tmp/project/tree", raw }, 0..) |cmd, i| {
        const id = try a.print("{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
        if (i == 2) try ui.update(.{ .tool_started = id }) else {
            try ui.update(.{ .tool_summary = .{
                .id = id,
                .output = "",
                .failed = false,
                .code = 0,
                .bytes = 0,
                .ms = 1,
            } });
            try ui.update(.{ .budget = .{} });
        }
    }
    try ui.update(.{ .cwd = "/else" });
    const w = try testWindow(a, 80, 15);
    for ([_]u16{ 80, 24, 15, 80 }) |cols| {
        const win = theme.strip(w, 0, cols);
        try ui.render(a, win, &.{});
        try t.expectEqualStrings(raw, ui.callAt(2).cmd);
        const line = ui.selectionRow(3).?;
        const span: Selection.Range = .{ .anchor = .{ .row = 3, .col = 0 }, .focus = .{ .row = 3, .col = cols - 1 } };
        try t.expectEqualStrings(line.text, (try span.extract(a, &ui)).items);
        try t.expectEqualStrings("… cat ", line.text[0.."… cat ".len]);
        if (cols == 80) {
            try t.expectEqualStrings("search needle tree", ui.selectionRow(2).?.text);
            try t.expectEqualStrings("… cat 界界-target.txt…", line.text);
        } else try t.expect(mem.endsWith(u8, line.text, "…"));
        try t.expectEqualStrings("…", win.readCell(line.x, 4).?.char.grapheme);
    }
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
        try ui.transcript(a, win, 0, "", "");
        _ = try ui.mouse(.{ .row = 1, .col = 4, .kind = .press, .button = .left });
        _ = try ui.mouse(.{ .row = 0, .col = 4, .kind = .drag, .button = .left });
        if (paint) try ui.transcript(a, win, 1000, "", "");
        _ = try ui.mouse(.{ .row = 0, .col = 4, .kind = .release, .button = .left });
        try t.expectEqualStrings(try proto.clipboard(a, "5\n6\n7"), ui.pending.items);
    };
}

test "timer changes cancel only a drag whose command preview changes" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]i64{ 9000, 59000 }, [_]u16{ 22, 23 }) |ms, width| {
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
        const win = try testWindow(a, width, 5);
        try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "abcdefghijklmno" } } });
        try ui.update(.{ .tool_started = "x" });
        const tick = ui.callAt(0).since + ms;
        try ui.transcript(a, win, tick - 1000, "", "");
        _ = try ui.mouse(.{ .row = 0, .col = 9, .kind = .press, .button = .left });
        _ = try ui.mouse(.{ .row = 0, .col = 12, .kind = .drag, .button = .left });
        try ui.transcript(a, win, tick, "", "");
        try t.expectEqualStrings("abc…", (try ui.selection.range.?.extract(a, &ui)).items);
        try ui.transcript(a, win, tick + 1000, "", "");
        _ = try ui.mouse(.{ .row = 0, .col = 12, .kind = .release, .button = .left });
        try t.expect(ui.selection.range == null and ui.pending.items.len == 0);
        try t.expectEqualStrings("Selection cancelled: layout changed", ui.feedback.items);
    }
}

test "moving sticky mask never copies a subset of a drag on prior calls" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    for ([_][]const u8{ "one", "two", "three", "last" }, 0..) |id, i| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        if (i < 3) try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "",
            .code = 0,
            .failed = false,
            .bytes = 0,
            .ms = 1,
        } });
    }
    try ui.update(.{ .tool_started = "last" });
    const win = try testWindow(a, 50, 4);
    try ui.transcript(a, win, 0, "", "");
    try t.expectEqual(1, ui.covered.?);
    _ = try ui.mouse(.{ .row = 1, .col = 0, .kind = .press, .button = .left });
    _ = try ui.mouse(.{ .row = 2, .col = 30, .kind = .drag, .button = .left });
    try ui.update(.{ .tool_preview = .{ .id = "last", .text = "pulse", .total = 5 } });
    try t.expect(ui.selection.range != null);
    try ui.transcript(a, win, 0, "", "");
    try t.expectEqual(2, ui.covered.?);
    _ = try ui.mouse(.{ .row = 2, .col = 30, .kind = .release, .button = .left });
    try t.expect(ui.selection.range == null and ui.pending.items.len == 0);
    try t.expectEqualStrings("Selection cancelled: layout changed", ui.feedback.items);
}

test "cut soft tail starts a new selection and the 4096 byte snapshot has a moving origin" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .tool_call = .{ .call_id = "x", .args = .{ .command = "cmd" } } });
    try ui.update(.{ .tool_started = "x" });
    const data: [48]u8 = @splat('a');
    try ui.update(.{ .tool_preview = .{ .id = "x", .text = &data, .total = data.len } });
    try ui.transcript(a, try testWindow(a, 12, 9), 0, "", "");
    const span: Selection.Range = .{ .anchor = .{ .row = 0, .col = 0 }, .focus = .{ .row = 1, .col = 11 } };
    try t.expectEqualStrings("cmd\naaaaaaaa", (try span.extract(a, &ui)).items);
    var text: Bytes = .empty;
    for (1..514) |i| try text.print(a, "{d:0>7}\n", .{i});
    try ui.update(.{ .tool_preview = .{ .id = "x", .text = text.items[0..4096], .total = 4096 } });
    const w = try testWindow(a, 40, 3);
    try ui.transcript(a, w, 0, "", "");
    ui.scroll(-1);
    try t.expectEqual(4064, ui.anchor.?.byte.?);
    try ui.update(.{ .tool_preview = .{ .id = "x", .text = text.items[8..], .total = 4104 } });
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqual(4056, ui.anchor.?.byte.?);
    try t.expectEqualStrings("0000509", ui.selectionRow(ui.selection.port.top).?.text);
    try ui.update(.{ .tool_summary = .{
        .id = "x",
        .output = text.items,
        .code = 0,
        .failed = false,
        .bytes = 4104,
        .ms = 50,
    } });
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqualStrings("0000509", ui.selectionRow(ui.selection.port.top).?.text);
    try ui.update(.{ .tool_summary = .{
        .id = "x",
        .output = "unrelated",
        .code = 0,
        .failed = false,
        .bytes = 9,
        .ms = 50,
    } });
    try t.expect(ui.anchor.?.on_command and ui.anchor.?.byte == null);
    try t.expect(mem.find(u8, ui.feedback.items, "returned to command") != null);
}

test "ready queue bounds, hidden width cache, retired gap and prefix invalidation" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 108, 20);
    for ([_]usize{ 64, 100, 128 }) |count| {
        ui.clearHistory();
        for (0..count) |i| {
            const id = try a.print("job-{d}", .{i});
            try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
            try ui.update(.{ .tool_ready = id });
        }
        try ui.update(.{ .tool_started = "job-0" });
        try ui.update(.{ .tool_preview = .{ .id = "job-0", .text = "1\n2\n3\n4\n5", .total = 9 } });
        try ui.transcript(a, w, 0, "", "");
        try t.expectEqualStrings("job-0", ui.selectionRow(1).?.text);
        try t.expectEqualStrings("5", ui.selectionRow(6).?.text);
        try t.expectEqual(count - 1, ui.callAt(0).group.queued);
        try t.expectEqual(9, ui.selection.port.total);
        ui.toggle(.bash);
        try ui.transcript(a, w, 0, "", "");
        try t.expectEqual(count + 6, ui.selection.port.total);
    }
    ui.clearHistory();
    const setup = "export a_repeated_long_prefix=1 && ";
    const data: [64]u8 = @splat('a');
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = setup ++ "cat a" } } });
    try ui.update(.{ .tool_summary = .{
        .id = "a",
        .output = &data,
        .code = 0,
        .failed = false,
        .bytes = 64,
        .ms = 0,
    } });
    try ui.transcript(a, w, 0, "", "");
    try ui.update(.{ .tool_call = .{ .call_id = "b", .args = .{ .command = setup ++ "cat b" } } });
    const narrow = try testWindow(a, 16, 5);
    try ui.transcript(a, narrow, 0, "", "");
    try t.expect(ui.callAt(0).skip > 0 and ui.callAt(0).full_lines == null);
    try ui.update(.rollback);
    try ui.update(.{ .tool_call = .{ .call_id = "c", .args = .{ .command = "" } } });
    try ui.transcript(a, narrow, 0, "", "");
    try t.expectEqual(0, ui.callAt(0).skip);
    try ui.update(.rollback);
    try ui.transcript(a, narrow, 0, "", "");
    try t.expectEqual(0, ui.callAt(0).bodyCount());
    try t.expectEqual(16, ui.selection.port.cols());
    try ui.update(.{ .text = "1\n2\n3\n4" });
    const small = try testWindow(a, 90, 3);
    try ui.transcript(a, small, 0, "", "");
    ui.scroll(-3);
    try t.expectEqual(2, ui.selection.port.top);
    try ui.update(.rollback);
    try ui.transcript(a, small, 0, "", "");
    try t.expectEqual(1, ui.selection.port.top);
    try t.expectEqualStrings(&data, ui.selectionRow(1).?.text);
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
    try t.expect(mem.find(u8, try rowText(a, w, 6), "done · 1 no exit") != null);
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
    try t.expectEqualStrings("◆150.2k/922k", try rowText(a, narrow, 10));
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
        var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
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
        try ui.transcript(a, w, 0, "", "");
        const alert = try rowText(a, w, 1);
        try t.expect(mem.find(u8, alert, "exit=7 second") != null and mem.endsWith(u8, alert, "#2 · log"));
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
    const w = try testWindow(a, 16, 6);
    ui.home();
    ui.scroll(1);
    try ui.transcript(a, w.child(.{ .height = 1 }), 0, "", "");
    try t.expect(ui.visibleCall() == null);
    ui.end();
    try ui.transcript(a, w, 0, "", "");
    try t.expect(mem.find(u8, try rowText(a, w, 2), "QUEUED") != null);
    ui.blocks.items[1].state = .not_started;
    try ui.transcript(a, w, 0, "", "");
    try t.expect(mem.find(u8, try rowText(a, w, 2), "NOT STARTED") != null);
    ui.blocks.items[1].state = .ok;
    ui.blocks.items[1].log_incomplete = true;
    try ui.logRow(a, w, 5, 0, .{});
    try t.expect(mem.find(u8, try rowText(a, w, 5), "!OK") != null);
}

test "quiet history is transparent, only running and hard heads fill, observation age resets" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    for ([_][]const u8{ "hard", "ok", "exit", "live" }, 0..) |id, i| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        if (i < 3) try ui.update(.{ .tool_summary = .{
            .id = id,
            .output = "body",
            .code = if (i == 2) 7 else 0,
            .timed_out = i == 0,
            .failed = i != 1,
            .ms = 5,
            .bytes = 4,
        } });
    }
    try ui.update(.{ .tool_started = "live" });
    try t.expect(ui.last_output_ms == null);
    const win = try testWindow(a, 108, 26);
    try ui.render(a, win, &.{});
    try t.expect(mem.find(u8, try rowText(a, win, 6), " ago") == null);
    try ui.update(.{ .tool_preview = .{ .id = "live", .text = "preview", .total = 7 } });
    const at = ui.last_output_ms.?;
    try ui.update(.{ .tool_preview = .{ .id = "live", .text = "preview", .total = 7 } });
    try t.expectEqual(at, ui.last_output_ms.?);
    for ([_]theme.Builtin{ .mist, .moon }) |name| {
        ui.active.colors = theme.palette(name).*;
        const pal = ui.palette();
        pal.canvas(win);
        try ui.transcript(a, win, at + 12000, "", "");
        for (0..7) |i| for (0..win.width) |x| {
            const bg = win.readCell(@intCast(x), @intCast(i)).?.style.bg;
            try t.expectEqual(if (i == 1 or i == 5) pal.tool_bg else v.Color.default, bg);
        };
        try t.expect(mem.find(u8, try rowText(a, win, 5), "out 12s ago") != null);
        try t.expectEqualStrings("│ #3 · exit=7 exit", try rowText(a, win, 4));
        try t.expectEqual(pal.border, win.readCell(107, 0).?.style.fg);
        try t.expectEqualStrings("─", win.readCell(107, 0).?.char.grapheme);
    }
    try ui.update(.{ .tool_summary = .{
        .id = "live",
        .output = "finished",
        .code = 0,
        .failed = false,
        .bytes = 8,
        .ms = 12345,
    } });
    try t.expect(ui.last_output_ms == null);
    try ui.render(a, win, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, win, 21), "^O expand · ^P logs · /context"));
    try ui.update(.{ .tool_started = "another" });
    try ui.update(.{ .tool_preview = .{ .id = "another", .text = "1", .total = 1 } });
    try ui.update(.rollback);
    try t.expect(ui.last_output_ms == null);
}

test "transparent margins bound the transcript, track and edge drag" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    const w = try testWindow(a, 108, 26);
    for (0..45) |_| try ui.update(.{ .text = "transcript\n" });
    try ui.render(a, w, &.{});
    try expectBlank(w, 0);
    try t.expectEqual(1, ui.selection.port.y);
    try t.expectEqual(19, ui.selection.port.height);
    try t.expectEqualStrings("▕", w.readCell(107, 19).?.char.grapheme);
    try expectBlank(w, 20);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 21), "● idle"));
    // Neither margin belongs to the track. Clicking the first track row
    // moves to the beginning without selecting any text.
    for ([_]u16{ 0, 20 }) |y| {
        _ = try ui.mouse(.{ .row = y, .col = 107, .kind = .press, .button = .left });
        try t.expect(ui.selection.grab == null and ui.anchor == null);
    }
    _ = try ui.mouse(.{ .row = 1, .col = 107, .kind = .press, .button = .left });
    _ = try ui.mouse(.{ .row = 1, .col = 107, .kind = .release, .button = .left });
    try t.expectEqual(0, ui.selection.port.top);
    try t.expect(ui.pending.items.len == 0);
    _ = try ui.mouse(.{ .row = 3, .col = 0, .kind = .press, .button = .left });
    for ([_]u16{ 18, 19, 20, 1, 0 }, [_]usize{ 0, 1, 2, 1, 0 }) |y, expected_top| {
        _ = try ui.mouse(.{ .row = y, .col = 2, .kind = .drag, .button = .left });
        try ui.render(a, w, &.{});
        try t.expectEqual(expected_top, ui.selection.port.top);
        try expectBlank(w, 0);
        try expectBlank(w, 20);
    }
}

test "lost live background receipt replaces working OSC and survives transient feedback until ack" {
    const t = std.testing;
    const Observer = struct {
        fn tasks(ptr: *anyopaque, rows: rt.TaskViews) void {
            const ui: *View = @ptrCast(@alignCast(ptr));
            ui.tasks = rows;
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
    r.slots[0].awaitWorker();
    r.slots[0].result = null;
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

fn fourTasks() rt.TaskViews {
    var tasks: rt.TaskViews = @splat(null);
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
    const dock = Dock.layout(4, ui.tasks, 0);
    const full = Dock.layout(5, ui.tasks, 0);
    try t.expect(dock.rows == 3 and full.rows == 4);
    try ui.update(.{ .status = .{ .working = .{} } });
    ui.began = 9000;
    ui.palette().canvas(w);
    try ui.taskRows(a, w, full, 10000);
    const first = try rowText(a, w, 1);
    try t.expect(mem.find(u8, first, "running 9s/300s  bg-12-3-1  echo 界") != null);
    try t.expect(mem.find(u8, try rowText(a, w, 2), "cancel requested 8s/300s") != null);
    const staged = try rowText(a, w, 3);
    const ready = try rowText(a, w, 4);
    try t.expect(mem.find(u8, staged, "staged timeout 300s") != null and mem.find(u8, ready, "ready timeout 300s") != null);
    try ui.taskRows(a, w, full, 10000 + frame_ms);
    try t.expect(!mem.eql(u8, first, try rowText(a, w, 1)));
    for ([_]m.ProgramStatus{ .{ .done = .{} }, .idle, .{ .blocked = .{ .kind = .auth } }, .{ .@"error" = .{} } }) |status| {
        try ui.update(.{ .status = status });
        ui.palette().canvas(w);
        try ui.taskRows(a, w, full, 11000);
        const waiting = try rowText(a, w, 1);
        const cancelling = try rowText(a, w, 2);
        try t.expect(mem.find(u8, waiting, "waiting timeout 300s") != null);
        try t.expect(mem.find(u8, cancelling, "cancel requested timeout 300s") != null);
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
    try t.expectEqualStrings("▲ unknown timeout 300s  bg-12-3-3", try rowText(a, w, 3));
    try t.expectEqualStrings(ready, try rowText(a, w, 4));
    try t.expect(ui.pending.items.len == 0);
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
    const status = try rowText(a, w, 21);
    try t.expect(mem.find(u8, status, " · bg 4") == null);
    try t.expect(mem.find(u8, status, "steer 2") == null);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 20), "› queued #2"));
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(15 + i)), try ui.tasks[i].?.id.text(a)) != null);
    const short = w.child(.{ .height = 6 });
    try ui.render(a, short, &.{});
    try t.expect(mem.find(u8, try rowText(a, short, 1), "steer 2 · bg 4") != null);
    ui.tasks[0].?.state = .unknown;
    try ui.render(a, short, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, short, 1), "▲ effects unknown (0 + bg 1) · /ack-effects"));
    try ui.render(a, w, &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 21), "▲ effects unknown (0 + bg 1) · /ack-effects"));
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
            if (rows >= 2) try t.expectEqualStrings("●", w.readCell(0, rows -| 5).?.char.grapheme);
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 2);
            if (rows >= 5) try expectRule(w, y - 1);
            if (rows >= 6) {
                try t.expectEqualStrings("Z", w.readCell(0, 0).?.char.grapheme);
                try t.expect(ui.selection.port.y == 0 and ui.selection.port.height == 1);
            }
            if (rows >= 7 and cols >= 4) try t.expect(mem.startsWith(u8, try rowText(a, w, rows - 6), try a.print("+{d} ", .{10 - rows})));
        }
    }
    try editor.set(a, "1\n2\n3\n4");
    try ui.render(a, screen, &editor);
    try t.expect(screen.screen.cursor.row == 6 and ui.selection.port.height == 1);
    try t.expect(mem.startsWith(u8, try rowText(a, screen, 1), "+3 "));
}

test "task dock 0 to 4 to 0 preserves a byte anchor across scrollbar changes and stays outside selection" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 108, 26);
    try ui.update(.{ .text = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\nn\no\np\nq\nr" });
    ui.home();
    try ui.render(a, w.child(.{ .height = 12 }), &.{});
    ui.scroll(1);
    try ui.render(a, w.child(.{ .height = 12 }), &.{});
    const anchor = ui.anchor.?;
    try t.expect(anchor.byte != null);
    try ui.render(a, w, &.{});
    try t.expect(ui.selection.port.height == 19 and ui.selection.port.cols() == 108);
    const first = try rowText(a, w, 1);
    const point: Selection.Point = .{ .row = 2, .col = 0 };
    ui.selection.range = .{ .anchor = point, .focus = point };
    ui.tasks = fourTasks();
    try ui.render(a, w, &.{});
    try t.expect(ui.selection.range == null and ui.selection.port.height == 15 and ui.selection.port.cols() == 107);
    try t.expectEqualStrings("Selection cancelled: layout changed", ui.feedback.items);
    try t.expectEqualDeep(anchor, ui.anchor.?);
    try t.expectEqualStrings(first, try rowText(a, w, 1));
    try expectBlank(w, 0);
    try expectBlank(w, 16);
    try t.expect(ui.page_size == 14 and !ui.unread);
    for (17..21) |y| {
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 0, .kind = .press, .button = .left });
        try t.expect(ui.selection.press == null and ui.selection.grab == null);
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 5, .kind = .release, .button = .left });
    }
    try ui.update(.{ .status = .{ .working = .{} } });
    ui.selection.range = .{ .anchor = point, .focus = point };
    for (&ui.tasks) |*item| item.*.?.start_ms = ui.now();
    try ui.render(a, w, &.{});
    for (&ui.tasks) |*item| item.*.?.start_ms.? -= 65000;
    try ui.render(a, w, &.{});
    try t.expectEqualStrings("b", (try ui.selection.range.?.extract(a, &ui)).items);
    ui.tasks = @splat(null);
    try ui.render(a, w, &.{});
    try t.expect(ui.selection.range == null and ui.selection.port.height == 19 and ui.selection.port.cols() == 108);
    try t.expectEqualDeep(anchor, ui.anchor.?);
    try t.expectEqualStrings(first, try rowText(a, w, 1));
    try expectBlank(w, 20);
    try t.expect(!ui.unread and ui.blocks.items.len == 1 and ui.pending.items.len == 0);
    ui.tasks = fourTasks();
    ui.steering = queuedInputs();
    ui.queued = ui.steering.len;
    ui.selection.range = .{ .anchor = point, .focus = point };
    try ui.render(a, w, &.{});
    try t.expect(ui.selection.range == null and ui.selection.port.height == 12);
    try t.expectEqualDeep(anchor, ui.anchor.?);
    try t.expectEqualStrings(first, try rowText(a, w, 1));
    ui.selection.range = .{ .anchor = point, .focus = point };
    ui.steering.held = true;
    try ui.render(a, w, &.{});
    try t.expectEqualStrings("b", (try ui.selection.range.?.extract(a, &ui)).items);
    try t.expect(!ui.unread and ui.blocks.items.len == 1 and ui.pending.items.len == 0);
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
    try t.expect(ui.selection.port.y == 1 and ui.selection.port.height == 12);
    for (0..4) |i| try t.expect(mem.find(u8, try rowText(a, w, @intCast(14 + i)), try ui.tasks[i].?.id.text(a)) != null);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 18), "│ queued +13 #14"));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 19), "│ queued #15"));
    const tail = try rowText(a, w, 20);
    try t.expect(mem.startsWith(u8, tail, "› queued #16  https://") and mem.endsWith(u8, tail, "Alt+↑ edit"));
    const status = try rowText(a, w, 21);
    try t.expect(mem.find(u8, status, "steer 16") == null and mem.find(u8, status, " · bg 4") == null);
    for (18..21) |y| {
        for (0..108) |x| try t.expect(w.readCell(@intCast(x), @intCast(y)).?.link.uri.len == 0);
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 24, .kind = .press, .button = .left });
        _ = try ui.mouse(.{ .row = @intCast(y), .col = 30, .kind = .release, .button = .left });
        try t.expect(ui.selection.press == null and ui.selection.range == null);
    }
    ui.steering.held = true;
    try ui.render(a, w.child(.{ .height = 7 }), &.{});
    try t.expect(mem.startsWith(u8, try rowText(a, w, 1), "› paused +15 #16"));
    const only_tail = try rowText(a, w, 2);
    try t.expect(mem.find(u8, only_tail, "steer 16") == null and mem.find(u8, only_tail, " · bg 4") != null);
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
        try t.expectEqual(13 - n, ui.selection.port.height);
        try t.expect(mem.startsWith(u8, try rowText(a, screen, @intCast(21 - n)), "› queued #16"));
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
            const status_y: u16 = rows -| 4 -| @as(u16, @intCast(@min(n, @max(1, rows / 3))));
            if (rows >= 2) try t.expectEqualStrings("●", w.readCell(0, status_y).?.char.grapheme);
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 2);
            if (status_y != 0) {
                try t.expect(ui.selection.port.y == 0 and ui.selection.port.height == 1);
                try t.expectEqualStrings("Z", w.readCell(0, 0).?.char.grapheme);
            }
            if (status_y > 1 and cols > 1) try t.expectEqualStrings("›", w.readCell(0, status_y - 1).?.char.grapheme);
        };
    }
}

test "short unknown warning takes priority over scroll arrows at 22 and 23 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const screen = try testWindow(a, 24, 1);
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .hidden_rows = 8 };
    for ([_]bool{ false, true }) |bg| {
        ui.unknown_effects = @intFromBool(!bg);
        for ([_]u16{ 22, 23, 24 }) |cols| {
            const w = theme.strip(screen, 0, cols);
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 0, 0, .{ .count = @intFromBool(bg), .unknown = @intFromBool(bg) });
            const text = try rowText(a, w, 0);
            try t.expect(mem.startsWith(u8, text, "▲ unknown /ack-effects"));
            if (cols == 24) try t.expect(mem.endsWith(u8, text, "↑"));
        }
    }
}
