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
const Kind = enum { user, assistant, thought, bash, divider, image, effects, interruption };
// Only the first call owns the title and earlier summary. Other calls can
// contribute zero rows, but retain their own document, ID and log ordinal.
const Group = struct {
    calls: usize = 0,
    ms: u64 = 0,
    running: usize = 0,
    queued: usize = 0,
    not_started: usize = 0,
    nonzero: usize = 0,
    timed_out: usize = 0,
    cancelled: usize = 0,
    unknown: usize = 0,
    incomplete: usize = 0,
    earlier: usize = 0,
    earlier_ok: usize = 0,
    earlier_nonzero: usize = 0,

    fn active(g: Group) bool {
        return g.running != 0 or g.queued != 0;
    }
    fn include(g: *Group, b: *const Block, tick: i64) void {
        g.calls += 1;
        g.ms +|= b.elapsed(tick);
        if (b.log_incomplete) g.incomplete += 1;
        switch (b.state) {
            .running => g.running += 1,
            .queued => g.queued += 1,
            .not_started => g.not_started += 1,
            .unknown => g.unknown += 1,
            .failed => if (b.code != null) {
                g.nonzero += 1;
            } else {
                g.unknown += 1;
            },
            .timed_out => g.timed_out += 1,
            .cancelled => g.cancelled += 1,
            .ok => {},
        }
    }
};
const Block = struct {
    kind: Kind,
    first_row: usize = 0,
    full_lines: ?usize = null,
    original_user: ?[]const u8 = null,
    ordinal: usize = 0,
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
    multi: bool = false,
    last: bool = true,
    shown: bool = true,
    pinned_body: bool = false,
    fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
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
        if (b.kind == .bash) {
            if (!b.shown or b.state == .not_started or b.state == .queued) return 0;
            if (b.pinned_body or (!b.multi and b.expanded)) return n;
            if (b.hard()) return @min(n, 4);
            if (b.state == .running) return @min(n, 5);
            // Reserving the scrollbar must not itself collapse a short success.
            if (b.multi or (b.full_lines orelse n) > 3 or b.archive != null) return 0;
        }
        return n;
    }
    fn bodyRows(b: *const Block) []const Doc.Row {
        const n = b.lines();
        return b.doc.rows.items[n - b.bodyCount() .. n];
    }
    fn header(b: *const Block) usize {
        return switch (b.kind) {
            .bash => @as(usize, @intFromBool(b.group.calls > 1)) + @intFromBool(b.group.earlier > 0) + @intFromBool(b.shown),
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
    fn hard(b: *const Block) bool {
        return b.log_incomplete or b.state == .timed_out or b.state == .cancelled or b.state == .unknown or (b.state == .failed and b.code == null);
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
        // Logical lines don't depend on a prior transcript paint or the pane width.
        const text = b.doc.text.items;
        const count = mem.countScalar(u8, text, '\n') + @intFromBool(text.len != 0 and text[text.len - 1] != '\n');
        const full = try a.print("{d}ms · {s} · {d}L{s}{s}", .{ b.elapsed(tick), try bytes(a, b.total), count, if (b.archive != null) log_suffix else "", if (b.log_incomplete) " · output incomplete" else "" });
        if (theme.width(full) <= available) return full;
        if (b.log_incomplete) return if (available >= 10) "incomplete" else "!";
        return if (b.archive != null and available >= 5) "[log]" else "";
    }
    // A clipped group may repeat its summary at the live edge. Use the same
    // predicate for painting and selection; never overwrite an exception.
    fn sticky(b: *const Block) bool {
        return b.multi and !b.last and !b.hard() and b.state != .failed and b.state != .running;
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
            .user, .effects, .interruption, .divider => width -| 2,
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
model: []const u8,
effort: []const u8,
branch: Bytes = .empty,
mutex: Io.Mutex = .init,
blocks: std.ArrayList(Block) = .empty,
// Chronological Bash ordinals stay valid across block reallocations and reflow.
calls: std.ArrayList(usize) = .empty,
assistant: ?usize = null,
thought: ?usize = null,
running: ?usize = null,
anchor: ?Anchor = null,
hidden_rows: usize = 0,
unread: bool = false,
shift: i64 = 0,
page_size: usize = 1,
selection: Selection = .{},
laid_blocks: usize = 0, // immutable prefix of the published layout
turn_start: usize = 0,
ready: bool = false,
status: std.meta.Tag(m.ProgramStatus) = .idle,
state_record: Bytes = .empty,
cwd: Bytes = .empty,
cwd_dirty: bool = false,
pending: Bytes = .empty,
hint: Bytes = .empty,
done_msg: Bytes = .empty,
done_hard: bool = false,
unknown_effects: usize = 0,
retry_reason: Bytes = .empty,
budget: m.Budget = .{},
queued: usize = 0,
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
    inline for (.{ "state_record", "branch", "cwd", "pending", "hint", "done_msg", "retry_reason" }) |f| @field(s, f).deinit(s.a);
}
pub fn clearHistory(s: *View) void {
    s.selection = .{};
    s.laid_blocks = 0;
    for (s.blocks.items) |*b| b.free(s.a);
    s.blocks.clearRetainingCapacity();
    s.calls.clearRetainingCapacity();
    s.turn_start = 0;
    s.unknown_effects = 0;
    s.done_msg.clearRetainingCapacity();
    s.end();
    s.assistant = null;
    s.thought = null;
    s.running = null;
}
fn block(s: *View, k: Kind, text: []const u8, staged: bool) !usize {
    var b: Block = .{ .kind = k, .staged = staged };
    errdefer b.free(s.a);
    if (k == .user or k == .thought or k == .divider or k == .effects or k == .interruption) b.doc.mode = .prose;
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
        const index = s.calls.items[b.ordinal - 1];
        const start = s.groupStart(index);
        s.blocks.items[start].prefix_dirty = true;
        s.invalidate(start);
        s.a.free(b.cmd);
        b.cmd = cmd;
    }
    b.timeout = c.args.timeout_s;
    return b;
}
fn finishIncomplete(s: *View, text: []const u8, reasoning: []const u8, calls: []const m.Call) !void {
    if (reasoning.len != 0 or s.thought != null) try s.final(.thought, reasoning, true);
    try s.final(.assistant, text, true);
    // Sparse or out-of-order previews are advisory; the sealed list is ordered.
    var first = s.calls.items.len;
    while (first != 0 and s.callAt(first - 1).staged) first -= 1;
    for (calls, first..) |call, ordinal| {
        const b = try s.plan(call);
        b.state = .not_started;
        b.staged = false;
        const index = s.calls.items[ordinal];
        s.invalidate(index);
        const slot = &s.blocks.items[index];
        if (slot != b) {
            mem.swap(Block, b, slot);
            mem.swap(usize, &b.ordinal, &slot.ordinal);
        }
    }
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
        if (b.kind == .image or b.kind == .divider) continue;
        if (!b.staged) break;
        s.invalidate(i);
        if (b.kind == .bash) _ = s.calls.pop();
        var removed = s.blocks.orderedRemove(i);
        removed.free(s.a);
    }
    s.assistant = null;
    s.thought = null;
    s.running = null;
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
const too_large = "Cannot copy: OSC 52 limit is 1 MiB";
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
pub fn copyCommand(s: *View, arg: []const u8, runtime: *rt) !void {
    if (mem.eql(u8, arg, "bash")) {
        const i = s.calls.getLastOrNull() orelse return s.showFeedback("No Bash output to copy");
        const b = &s.blocks.items[i];
        if (b.archive) |path| {
            // The transcript can contain only head+tail. Copy a complete
            // bounded archive or explicitly decline; never copy that omission.
            const file = runtime.session.openArchive(path) catch return s.showFeedback("Cannot open Bash log");
            defer file.close(s.io);
            const size = file.length(s.io) catch return s.showFeedback("Cannot read Bash log");
            if (size > proto.max_clipboard) return s.showFeedback(too_large);
            var doc: Doc = .{};
            defer doc.deinit(s.a);
            var reader = file.reader(s.io, &.{});
            var buf: [8192]u8 = undefined;
            @import("pager.zig").read(&doc, s.a, &reader.interface, size, &buf) catch return s.showFeedback("Cannot read Bash log");
            try doc.finish(s.a);
            return s.copyDoc(&doc, doc.text.items);
        }
        return s.copyDoc(&b.doc, b.doc.text.items);
    }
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
pub fn emitStatus(s: *View) !void {
    if (!s.ready) return;
    try s.pending.appendSlice(s.a, s.state_record.items);
}
pub fn update(s: *View, e: rt.Report) !void {
    switch (e) {
        .inspect, .reconciled, .effects_resolved => {}, // owner-synchronous actions handled by App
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
            s.done_msg.clearRetainingCapacity();
            if (prev != .working and st == .working) {
                s.began = s.now();
                s.turn_start = s.calls.items.len;
            }
            if (st == .done) {
                // Render the actual calls, not a rewrite of the runtime's wire message.
                var g: Group = .{};
                for (s.calls.items[@min(s.turn_start, s.calls.items.len)..]) |index| g.include(&s.blocks.items[index], 0);
                s.done_hard = g.timed_out + g.cancelled + g.unknown + g.incomplete > 0;
                for ([_]usize{ g.nonzero, g.timed_out, g.cancelled, g.unknown, g.incomplete }, [_][]const u8{ "exit≠0", "timeout", "cancelled", "unknown", "incomplete" }) |n, label| {
                    if (n == 0) continue;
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
                try s.note(msg orelse @tagName(st));
            }
            if ((st == .@"error" or st == .idle) and prev == .working) s.rollback();
        },
        .cwd => |path| {
            try put(s.a, &s.cwd, path);
            for (s.calls.items) |idx| s.blocks.items[idx].preview_cols = null;
            if (s.calls.items.len > 0) s.invalidate(s.calls.items[0]);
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
            const b = try s.card(id);
            b.state = .running;
            b.staged = false;
            b.since = s.now();
            s.running = s.findCall(id);
        },
        .tool_preview => |preview| {
            // Preview deltas cannot change which *earlier* siblings are
            // visible. A drag on their stable text need not be cancelled.
            const b = blk: {
                if (s.running) |i| {
                    const live = &s.blocks.items[i];
                    if (mem.eql(u8, live.id, preview.id)) {
                        s.laid_blocks = @min(s.laid_blocks, i);
                        break :blk live;
                    }
                }
                break :blk try s.card(preview.id);
            };
            b.total = preview.total;
            try b.doc.replace(s.a, preview.text);
        },
        .tool_summary => |result| {
            const b = try s.card(result.id);
            b.state = m.CallState.terminal(result.code, result.timed_out, result.cancelled);
            b.staged = false;
            b.log_incomplete = result.log_incomplete;
            b.code = result.code;
            b.total = result.bytes;
            b.ms = result.ms;
            const archive = if (result.archive) |path| try s.a.dupe(u8, path) else null;
            if (b.archive) |path| s.a.free(path);
            b.archive = archive;
            try b.doc.replace(s.a, result.output);
            s.running = null;
        },
        .tool_finished => {},
        .budget => |budget| s.budget = budget,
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
    const intents = try r.session.pendingIntents(a);
    s.unknown_effects = intents.len;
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
        var remaining = s.page_size + 1;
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
    if (b.kind == .bash and b.shown and row + 1 == b.header()) return .{ .block = i, .byte = null, .on_command = true };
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
    const quiet: v.Style = .{ .fg = pal.subtle, .bg = pal.tool_bg };
    var x = pal.write(w, y, 2, if (b.expanded or g.active()) "▾ Bash" else "▸ Bash", .{ .fg = pal.subtle, .bg = pal.tool_bg, .bold = true });
    x = pal.write(w, y, x, try a.print(" · {d} calls", .{g.calls}), quiet);
    const counts = [_]struct { usize, []const u8, []const u8, v.Color }{
        .{ g.nonzero, "exit≠0", "≠0", pal.warning },
        .{ g.timed_out, "timeout", "TO", pal.@"error" },
        .{ g.cancelled, "cancelled", "can", pal.@"error" },
        .{ g.unknown, "unknown", "?", pal.@"error" },
        .{ g.incomplete, "incomplete", "!", pal.@"error" },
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
        x = pal.write(w, y, x, text, .{ .fg = color, .bg = pal.tool_bg });
    }
    if (g.calls > g.not_started) {
        const time = try duration(a, g.ms);
        if (w.width -| x >= time.len + 3) {
            x = pal.write(w, y, x, " · ", quiet);
            x = pal.write(w, y, x, time, quiet);
        }
    }
    const keys = if (b.expanded) "^O fold · ^P logs" else if (g.active()) "^O all · ^P logs" else "^O expand · ^P logs";
    const size = theme.width(keys);
    if (w.width -| x >= size + 2) _ = pal.write(w, y, w.width - size, keys, .{ .fg = pal.muted, .bg = pal.tool_bg });
}
fn earlierRow(a: A, pal: *const theme.Palette, w: v.Window, y: u16, g: Group) !void {
    const quiet: v.Style = .{ .fg = pal.muted, .bg = pal.tool_bg };
    var x = pal.write(w, y, 4, try a.print("… {d} earlier calls ({d} ok", .{ g.earlier, g.earlier_ok }), quiet);
    if (g.earlier_nonzero != 0) x = pal.write(w, y, x, try a.print(" · {d} exit≠0", .{g.earlier_nonzero}), .{ .fg = pal.warning, .bg = pal.tool_bg });
    _ = pal.write(w, y, x, ")", quiet);
}
const Command = struct { left: []const u8, badge: []const u8, stat: []const u8, x: u16, cols: u16 };
fn commandLayout(a: A, b: *const Block, width: u16, tick: i64) !Command {
    const number = b.multi and b.expanded;
    const left = if (number) try a.print("#{d} ", .{b.ordinal}) else if (!b.multi and width >= 16) "Bash " else if (b.multi and b.state != .running) "  " else "";
    const status_badge = switch (b.state) {
        .ok, .running, .queued => "",
        else => try b.badge(a),
    };
    const badge = if (!b.log_incomplete) status_badge else if (status_badge.len == 0) "incomplete" else try a.print("{s} incomplete", .{status_badge});
    const x = 4 + theme.width(left) + if (badge.len != 0) theme.width(badge) + 1 else @as(u16, 0);
    const avail = width -| x;
    const diag = b.hard() or b.state == .failed;
    const stat = if (b.state == .running) blk: {
        const elapsed = try a.print("{s}/{d}s", .{ try duration(a, b.elapsed(tick)), b.timeout });
        const detail = if (number) try b.stats(a, tick, "", avail -| theme.width(elapsed) -| 12) else "";
        break :blk if (detail.len == 0) elapsed else try a.print("{s} · {s}", .{ elapsed, detail });
    } else if (b.expanded)
        try b.stats(a, tick, " · log", avail -| 10)
    else if (diag)
        try a.print("#{d} · log", .{b.ordinal})
    else if (b.archive != null) "log" else "";
    const keep = stat.len != 0 and avail >= theme.width(stat) + 6;
    return .{ .left = left, .badge = badge, .stat = if (keep) stat else "", .x = x, .cols = if (keep) avail - theme.width(stat) - 2 else avail };
}
fn bashCommand(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block, tick: i64) !void {
    const layout = try commandLayout(a, b, w.width, tick);
    const quiet: v.Style = .{ .fg = pal.muted, .bg = pal.tool_bg };
    const accent: v.Style = if (b.state == .ok and !b.log_incomplete) quiet else .{ .fg = b.accent(pal), .bg = pal.tool_bg, .bold = b.hard() or b.state == .failed or b.state == .running };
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
    start = pal.write(w, y, start, head, .{ .fg = pal.tool_cmd, .bg = pal.tool_bg, .bold = live });
    _ = pal.write(w, y, start, cmd[head.len..], .{ .fg = pal.text, .bg = pal.tool_bg, .bold = live });
}
pub fn logRow(s: *View, a: A, w: v.Window, y: u16, i: usize, style: v.Style) !void {
    const b = s.callAt(i);
    const pal = s.palette();
    var x = pal.write(w, y, 0, try a.print("#{d} ", .{i + 1}), style);
    x = pal.write(w, y, x, try b.badge(a), .{ .fg = b.accent(pal), .bg = style.bg, .bold = true });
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
fn bashRow(s: *View, a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *Block, j: usize, tick: i64) !void {
    if (j >= b.header() + b.bodyCount()) return; // group gap
    pal.bar(w, y, pal.tool_bg);
    const title = b.group.calls > 1 and j == 0;
    const earlier = b.group.earlier > 0 and j == 1;
    const rail = if (title or earlier) pal.border else if (b.hard()) pal.@"error" else if (b.state == .running or b.state == .failed) pal.warning else pal.border;
    _ = pal.write(w, y, 0, "│", .{ .fg = rail, .bg = pal.tool_bg });
    if (title) return bashTitle(a, pal, w, y, b);
    if (earlier) return earlierRow(a, pal, w, y, b.group);
    if (j < b.header()) return bashCommand(a, pal, w, y, b, tick);
    _ = pal.write(w, y, 2, "│", .{ .fg = pal.border, .bg = pal.tool_bg });
    const row = b.bodyRows()[j - b.header()];
    b.doc.paint(pal, theme.strip(w, 4, w.width), y, row, .{ .fg = pal.text, .bg = pal.tool_bg }, s.links());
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
fn blockRow(s: *View, a: A, pal: *const theme.Palette, win: v.Window, y: u16, b: *Block, j: usize, tick: i64) !void {
    if (b.kind == .bash) return s.bashRow(a, pal, win, y, b, j, tick);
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
        .user, .effects, .interruption => {
            const bg = if (b.kind == .user) pal.user_bg else pal.tool_bg;
            const fg = if (b.kind == .user) pal.user_fg else pal.text;
            const rail = if (b.kind == .user) pal.user_border else if (b.kind == .effects) pal.@"error" else pal.warning;
            if (bg != .default) pal.bar(win, y, bg);
            _ = pal.write(win, y, 0, "┃", .{ .fg = rail, .bg = bg });
            b.doc.paint(pal, theme.strip(win, 2, win.width), y, row, .{ .fg = fg, .bg = bg }, s.links());
            if (b.original_user != null and j == 0) {
                _ = pal.write(win, y, 2, mem.sliceTo(b.doc.text.items[0..row.end], ' '), .{ .fg = pal.user_border, .bg = bg, .bold = true });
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
    const dir = mem.trimEnd(u8, s.home_dir, "/");
    if (dir.len > 0 and mem.startsWith(u8, cwd, dir) and (cwd.len == dir.len or cwd[dir.len] == '/')) return a.print("~{s}", .{cwd[dir.len..]});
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
        break :blk try a.print("{s}file {s}/{d} MiB", .{ if (b.last_stale) "edited · " else "", size, b.file.limit / mib });
    } else try a.print("{s}/{s}", .{
        if (b.last_in) |n| try tokens(a, n) else "—",
        if (b.capacity == 0) "?" else try tokens(a, b.capacity),
    });
    const pct = if (file) null else b.inputPercent();
    const percent = if (pct) |p| try a.print("~{d}%  ", .{p}) else "";
    const core_cols = theme.width(core);
    const small = w.width < 8 + core_cols;
    const left = if (small) pal.write(w, y, 0, "◆", .{ .fg = pal.accent }) + 1 else brand(pal, w, y) + 2;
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
    if (show_pct) x = pal.write(w, y, x, percent, .{ .fg = pal.subtle });
    _ = pal.write(w, y, x, core, .{ .fg = if (hot) pal.warning else pal.subtle });
}
fn welcome(a: A, pal: *const theme.Palette, w: v.Window, cwd: []const u8, model: []const u8) !void {
    _ = brand(pal, w, 0);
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
pub fn selectionRow(s: *const View, index: usize) ?Selection.Row {
    if (index >= s.selection.port.total) return null;
    var lo: usize = 0;
    var hi = @min(s.blocks.items.len, s.laid_blocks);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (s.blocks.items[mid].first_row <= index) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const b = &s.blocks.items[lo - 1];
    if (s.anchor == null and index == s.selection.port.top and b.sticky()) return null;
    const j = index - b.first_row;
    const width = s.selection.port.cols();
    if (j < b.header()) {
        if (b.kind != .bash or !b.shown or j + 1 != b.header() or b.preview.items.len == 0) return null;
        return .{ .text = b.preview.items, .x = b.preview_x, .limit = width };
    }
    if (j >= b.header() + b.bodyCount()) return null;
    const row = b.lines() - b.bodyCount() + j - b.header();
    var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
    content.x = switch (b.kind) {
        .user, .effects, .interruption => 2,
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
        b.multi = calls.len > 1;
        b.expanded = first.expanded;
        g.include(b, tick);
    }
    calls[calls.len - 1].last = true;
    var tail: usize = if (g.active()) 3 else 0;
    var anchors: usize = 2;
    var i = end_index;
    while (i > start) {
        i -= 1;
        const b = &s.blocks.items[i];
        const pinned = if (s.anchor) |p| p.block == i and (p.on_command or p.byte != null) else false;
        b.pinned_body = pinned and s.anchor.?.byte != null;
        b.shown = true;
        if (!b.multi or b.expanded or b.state == .running or b.state == .queued) continue;
        if (tail > 0 and b.state != .not_started) {
            tail -= 1;
            continue;
        }
        if (g.active() and b.state != .not_started) {
            g.earlier += 1;
            if (b.state == .ok and !b.log_incomplete) g.earlier_ok += 1;
            if (b.state == .failed and b.code != null) g.earlier_nonzero += 1;
        }
        if (b.hard() or pinned) continue;
        if (b.state == .failed and anchors > 0) {
            anchors -= 1;
            continue;
        }
        b.shown = false;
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
        if (b.multi and b.bodyFor(1) == 0) {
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
fn transcript(s: *View, a: A, win: v.Window, tick: i64, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    s.page_size = @max(win.height -| 1, 1);
    var p: Selection.Viewport = .{ .width = win.width, .height = win.height, .total = try s.measure(a, win.width, tick) };
    p.reserved = p.overflow(); // freeze the full-width decision across table fallback
    const w = theme.strip(win, 0, p.cols());
    const blocks = s.blocks.items;
    var total: usize = 0;
    for (blocks) |*b| {
        b.first_row = total;
        if (b.kind == .bash and b.shown) {
            const layout = try commandLayout(a, b, w.width, tick);
            if (b.preview_cols != layout.cols) {
                try put(s.a, &b.preview, try command.preview(a, b.cmd, b.skip, s.cwd.items, s.home_dir, layout.cols));
                b.preview_cols = layout.cols;
            }
            b.preview_x = layout.x;
        }
        if (b.kind != .bash or b.bodyCount() != 0) try b.layout(s, w.width);
        total += b.height();
    }
    s.laid_blocks = blocks.len;
    total -|= 1;
    p.total = total;
    const first = s.top(total, w.height);
    p.top = first;
    if (s.selection.port.cols() != p.cols() and (s.selection.range != null or s.selection.press != null))
        try s.showFeedback("Selection cancelled: layout changed");
    s.selection.place(p);
    var group_start: usize = 0;
    s.hidden_rows = total -| first -| w.height;
    if (s.hidden_rows == 0) s.unread = false;
    if (total == 0) return welcome(a, pal, w, cwd, model);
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
        if (s.anchor == null and index <= first and b.sticky()) {
            try s.blockRow(a, pal, w, 0, &blocks[group_start], 0, tick);
            start += 1;
        }
        for (start..stop) |j| try s.blockRow(a, pal, w, @intCast(index + j - first), b, j, tick);
    }
    pal.selection(win, &s.selection, s);
}
fn composer(s: *View, a: A, w: v.Window, editor: *const Editor) !u16 {
    const pal = s.palette();
    var ed: Doc = .{};
    try ed.replace(a, editor.bytes.items);
    const prompt: u16 = if (w.width > 2) 2 else 0;
    const ew = w.width - prompt;
    try ed.layout(a, ew);
    const rows: u16 = @intCast(@min(ed.rows.items.len, 4, @max(1, w.height / 3)));
    // At 1..4 rows, keep the caret first, then status, identity and rules.
    const bottom = if (w.height >= 4) w.height - 2 else @min(2, w.height);
    const y = bottom - rows;
    const busy = s.status == .working;
    const accent = if (busy) pal.warning else pal.focus;
    if (y >= 2) pal.rule(w, y - 1, if (busy) pal.warning else pal.border);
    if (w.height >= 4) pal.rule(w, bottom, pal.border);
    var caret: usize = 0;
    for (ed.rows.items, 0..) |row, i| {
        if (row.start <= editor.cursor) caret = i else break;
    }
    const from = caret + 1 -| rows;
    const input = theme.strip(w, prompt, ew);
    for (ed.rows.items[from..][0..@min(rows, ed.rows.items.len - from)], 0..) |r, i| {
        const line_y = y + @as(u16, @intCast(i));
        if (pal.composer_bg != .default) pal.bar(w, line_y, pal.composer_bg);
        ed.paint(pal, input, line_y, r, .{ .fg = pal.text, .bg = pal.composer_bg }, null);
    }
    if (prompt > 0) _ = pal.write(w, y, 0, if (from > 0) "⋮" else if (busy) "↳" else "❯", .{ .fg = accent, .bg = pal.composer_bg, .bold = true });
    if (editor.bytes.items.len == 0) _ = pal.write(input, y, 0, if (busy) "Steer this turn…" else "Ask a question…  /help · Tab", .{ .fg = pal.muted, .bg = pal.composer_bg });
    const line = ed.rows.items[caret];
    const cursor = @min(editor.cursor, line.end);
    const col = if (cursor >= line.start and std.unicode.utf8ValidateSlice(ed.text.items[line.start..cursor])) theme.width(ed.text.items[line.start..cursor]) else 0;
    w.showCursor(@min(w.width - 1, prompt +| col), @min(w.height - 1, y + @as(u16, @intCast(caret - from))));
    return y -| 2;
}
fn statusLine(s: *View, a: A, w: v.Window, y: u16, tick: i64) !void {
    const pal = s.palette();
    const hint = try Doc.single(a, if (s.feedback.items.len != 0) s.feedback.items else s.hint.items);
    var accent = pal.focus;
    const state: []const u8 = if (s.unknown_effects != 0) blk: {
        accent = pal.@"error";
        const label = if (w.width < 38) "▲ unknown /ack-effects" else try a.print("▲ effects unknown ({d}) · /ack-effects", .{s.unknown_effects});
        break :blk if (hint.len > 0) try a.print("{s} · {s}", .{ label, hint }) else label;
    } else if (s.retry_at != 0 and hint.len == 0) blk: {
        accent = pal.warning;
        break :blk try a.print("{s} retry {d}/{d} in {d}ms ({s})", .{ flower(tick - s.began), s.retry_n, s.retry_max, @max(0, s.retry_at - tick), try Doc.single(a, s.retry_reason.items) });
    } else if (s.status == .@"error" or s.status == .blocked) blk: {
        accent = pal.@"error";
        break :blk try a.print("▲ {s} {s}", .{ @tagName(s.status), hint });
    } else if (s.done_msg.items.len != 0 and hint.len == 0) blk: {
        accent = if (s.done_hard) pal.@"error" else pal.warning;
        break :blk try a.print("● done · {s}", .{s.done_msg.items});
    } else if (hint.len > 0) blk: {
        accent = pal.focus;
        break :blk hint;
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
    const primary = if (s.queued != 0) try a.print("{s} · steer {d}", .{ state, s.queued }) else state;
    const icon = mem.sliceTo(primary, ' ');
    const short = w.width < 3 or (s.hidden_rows != 0 and w.width == 3);
    const label = if (short) icon else primary;
    const left = if (s.hidden_rows > 0 and w.width >= 3) theme.strip(w, 0, w.width - 2) else w;
    const used = pal.write(left, y, 0, label, .{ .fg = accent });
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
        break :blk if (first.expanded) "fold" else if (first.group.calls > 1 and first.group.active()) "all" else "bash";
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
    if (status_y == 0) {
        s.selection = .{};
        s.hidden_rows = 0;
    } else try s.transcript(a, win.child(.{ .height = status_y }), tick, cwd, model);
    if (win.height >= 2) try s.statusLine(a, win, status_y, tick);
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
        try ui.update(.{ .tool_summary = .{ .id = "k", .output = lines.items, .code = if (failed) @as(u8, 1) else 0, .failed = failed, .bytes = lines.items.len, .ms = 180 } });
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
    try ui.update(.{ .tool_summary = .{ .id = "k", .output = "short\n", .code = 0, .failed = false, .bytes = 90000, .ms = 1, .archive = "out.log" } });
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
    return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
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
    try ui.update(.{ .tool_summary = .{ .id = "x", .output = "ok", .code = 0, .failed = false, .bytes = 2, .ms = 1 } });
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
        try t.expectEqualStrings("┃ request", try rowText(a, w, 0));
        try t.expectEqual(pal.user_border, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(pal.user_fg, w.readCell(2, 0).?.style.fg);
        try t.expectEqualStrings("o", w.readCell(4, 3).?.char.grapheme);
        try t.expectEqual(pal.text, w.readCell(4, 3).?.style.fg);
        for (0..w.width) |i| {
            const x: u16 = @intCast(i);
            try t.expectEqual(pal.user_bg, w.readCell(x, 0).?.style.bg);
            try t.expectEqual(pal.tool_bg, w.readCell(x, 3).?.style.bg);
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

test "scroll hint counts visual rows and clears unread output on fit, End and restore" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const tall = try testWindow(a, 48, 18);
    const w = tall.child(.{ .height = 9 }); // four transcript rows
    try ui.update(.{ .text = "a\nb\nc\nd\ne\nf\ng\nabcdefghijklmnopqrstuvwxyz" });
    ui.scroll(-3);
    try ui.render(a, w, &.{});
    try ui.update(.{ .budget = .{} });
    try ui.render(a, w, &.{});
    try t.expectEqualStrings("b", try rowText(a, w, 0));
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 3L · End ↓"));
    try ui.update(.{ .text = "!" }); // no extra line
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↓ new output · 3L · End"));
    const narrow = theme.strip(w, 0, 14);
    try ui.render(a, narrow, &.{});
    try t.expectEqualStrings("● idle  new 5L", try rowText(a, narrow, 4));
    try ui.render(a, tall, &.{});
    try expectRule(tall, 14);
    try t.expect(ui.anchor != null and !ui.unread);
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 3L · End ↓"));
    ui.scroll(3);
    try ui.render(a, w, &.{});
    try expectRule(w, 5);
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
        try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 1L · End ↓"));
        try ui.update(report);
        try ui.render(a, w, &.{});
        try t.expect(mem.find(u8, try rowText(a, w, 4), "new output") != null);
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    var engine = try rt.init(a, t.io, tmp.dir, &env, "/", .{ .link = .{ .url = "http://fixture.invalid", .key = "" }, .session_id = "test", .model = "m" }, false, .{});
    defer engine.deinit();
    try ui.restore(&engine);
    try t.expect(ui.anchor == null and !ui.unread and ui.hidden_rows == 0);
    try ui.render(a, w, &.{});
    try expectRule(w, 5);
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
    const short = tall.child(.{ .height = 8 });
    const narrow = theme.strip(short, 0, 24);
    for ([_][]const u8{ "first", "pin", "second", "third", "fourth" }) |id| try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    ui.scroll(-1);
    try ui.render(a, short, &.{});
    const pin = try rowText(a, theme.strip(short, 0, 79), 0);
    try t.expect(mem.find(u8, pin, "○ pin") != null);
    for ([_][]const u8{ "fifth", "sixth", "seventh" }) |id| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_started = id });
        for ([_][]const u8{ "1", "1\n2\n3", "1\n2\n3\n4\n5\n6" }) |preview| {
            try ui.update(.{ .tool_preview = .{ .id = id, .text = preview, .total = preview.len } });
            try ui.render(a, narrow, &.{});
            try t.expect(mem.find(u8, try rowText(a, narrow, 0), "○ pin") != null);
            try ui.render(a, tall, &.{});
            try ui.render(a, short, &.{});
            try t.expectEqualStrings(pin, try rowText(a, theme.strip(short, 0, 79), 0));
        }
        try ui.update(.{ .tool_summary = .{ .id = id, .output = "ok", .code = 0, .failed = false, .bytes = 2, .ms = 1 } });
    }
    try ui.update(.{ .text = "| Name | Value |\n|---|---|\n" });
    for (0..5) |_| {
        try ui.update(.{ .text = "| **item** | a longer wrapped value |\n" });
        try ui.render(a, narrow, &.{});
        try t.expect(mem.find(u8, try rowText(a, narrow, 0), "○ pin") != null);
        try ui.render(a, short, &.{});
        try t.expectEqualStrings(pin, try rowText(a, theme.strip(short, 0, 79), 0));
    }
}

test "transcript starts at the origin and both footer rows reach the viewport edges" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .active = try theme.load(a, t.io, null, "dawn") };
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
        try ui.update(.{ .tool_summary = .{ .id = "a", .output = output, .code = 0, .failed = false, .bytes = output.len, .ms = 1 } });
        try ui.render(a, w, &.{});
        try t.expectEqualStrings("┃", w.readCell(0, 0).?.char.grapheme);
        try t.expectEqual(pal.user_bg, w.readCell(right, 0).?.style.bg);
        if (cols > 4) {
            for ([_]u16{ 0, 3, 6 }) |y| try t.expectEqualStrings("x", w.readCell(right, y).?.char.grapheme);
        }
        try t.expectEqualStrings("◆", w.readCell(0, 5).?.char.grapheme);
        try t.expectEqualStrings("─", w.readCell(right, 7).?.char.grapheme);
        for ([_]u16{ 9, 10 }) |y| try t.expectEqualStrings("│", w.readCell(0, y).?.char.grapheme);
        if (cols > 4) try t.expectEqualStrings("x", w.readCell(right, 10).?.char.grapheme);
        try t.expectEqualStrings("", try rowText(a, w, 11));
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
        try ui.update(.{ .tool_summary = .{ .id = id, .output = "not shown\n", .code = if (i % 2 == 0) 0 else 1, .failed = i % 2 != 0, .bytes = 10, .ms = 20000 } });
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
        try t.expect(mem.endsWith(u8, title, "^O expand · ^P logs"));
        try t.expectEqual(pal.border, w.readCell(0, 0).?.style.fg);
        for ([_]u16{ 1, 2 }, [_][]const u8{ "#6 · log", "#8 · log" }) |y, label| {
            const row = try rowText(a, w, y);
            try t.expect(mem.startsWith(u8, row, "│   · exit=1 read 1,40p file-"));
            try t.expect(mem.endsWith(u8, row, label));
            try t.expectEqual(pal.warning, w.readCell(0, y).?.style.fg);
            try t.expectEqual(pal.warning, w.readCell(6, y).?.style.fg);
            for (0..w.width) |x| try t.expectEqual(pal.tool_bg, w.readCell(@intCast(x), y).?.style.bg);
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
        try t.expectEqualStrings("│", narrow.readCell(0, 0).?.char.grapheme);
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
            0...3 => try ui.restoreNode(a, .{ .tool_exec = .{ .call_id = id, .exit_code = if (i == 2) null else 137, .timed_out = i < 2, .cancelled = i == 1, .log_incomplete = i == 3, .head_tail_output = "1\n2\n3\n4\n5\n6\n" } }),
            10 => try ui.update(.{ .tool_started = id }),
            11 => {},
            else => try ui.update(.{ .tool_summary = .{ .id = id, .output = "hidden", .code = 0, .failed = false, .bytes = 6, .ms = 0 } }),
        }
    }
    const tick = ui.callAt(10).since + 1200;
    try ui.transcript(a, w, tick, "", "");
    const title = try rowText(a, w, 0);
    for ([_][]const u8{ "1 timeout", "1 cancelled", "1 unknown", "1 incomplete", "1 running", "1 queued" }) |label| try t.expect(mem.find(u8, title, label) != null);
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
    try t.expectEqualStrings("│   · echo 7", try rowText(a, w, 22));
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
    const w = try testWindow(a, 80, 9);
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
            try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "│   · call-2"));
            if (i > 5) try t.expect(mem.find(u8, try rowText(a, w, 4), "↓ new output") != null);
        }
        try ui.update(.{ .tool_summary = .{ .id = id, .output = "done", .code = 0, .failed = false, .bytes = 4, .ms = 1 } });
        try ui.render(a, w, &.{});
        if (i >= 5) try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "│   · call-2"));
    }
    ui.end();
    try ui.render(a, w, &.{});
    try t.expectEqual(1, ui.selection.port.total);
    ui.toggle(.bash);
    try ui.render(a, w, &.{});
    try t.expectEqual(13, ui.selection.port.total);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "│ ▾ Bash · 12 calls"));
    try t.expect(mem.find(u8, try rowText(a, w, 3), "#12 · call-11") != null);
    ui.home();
    try ui.render(a, w, &.{});
    try t.expectEqual(2, ui.visibleCall().?);
    try t.expect(mem.find(u8, try rowText(a, w, 1), "1ms · 4 B · 1L") != null);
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
    const fresh = try m.feedback.formatForModel(a, .{}, .{ .call_id = "x", .head_tail_output = output, .exit_code = 0 }, "/a\"\n]");
    try s.restoreNode(a, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0, .head_tail_output = try mem.concat(a, u8, &.{ fresh, diagnostic }) } });
    try t.expectEqualStrings(output ++ diagnostic, s.visibleBlock(.bash).?.doc.text.items);
    try s.copyCommand("bash", undefined);
    try t.expectEqualStrings(try proto.clipboard(a, output ++ diagnostic), s.pending.items);
    s.pending.clearRetainingCapacity();
    try s.restoreNode(a, .{ .tool_exec = .{ .call_id = "y", .exit_code = 0, .head_tail_output = output ++ receipt } });
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ receipt));
    try s.copyCommand("bash", undefined);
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
        try t.expectEqualStrings("T", win.readCell(0, 1).?.char.grapheme);
        for ([_]u16{ 0, 2, 63 }) |x| {
            const style = win.readCell(x, 1).?.style;
            try t.expectEqual(v.Color.default, style.bg);
            try t.expectEqual(fg, style.fg.rgb);
        }
        try t.expectEqual(pal.overlay_bg, win.readCell(5, 1).?.style.bg);
        try t.expectEqual(pal.code, win.readCell(5, 1).?.style.fg);
        try t.expectEqual(pal.success, win.readCell(2, 3).?.style.fg);
        try t.expectEqual(pal.@"error", win.readCell(2, 4).?.style.fg);
        try t.expectEqual(pal.diff_add_bg, win.readCell(2, 3).?.style.bg);
        try t.expectEqual(pal.diff_del_bg, win.readCell(2, 4).?.style.bg);
        try t.expectEqual(pal.border, win.readCell(0, 2).?.style.fg);
        try t.expectEqual(v.Color.default, win.readCell(0, 2).?.style.bg);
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
    try t.expectEqual(RGB{ 0x11, 0x22, 0x33 }, win.readCell(5, 1).?.style.fg.rgb);
    try t.expectEqual(v.Color.default, win.readCell(5, 1).?.style.bg);
    try t.expectEqual(RGB{ 0x65, 0x43, 0x21 }, win.readCell(2, 4).?.style.fg.rgb);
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
            try ui.restoreNode(a, .{ .model_turn = .{ .status = .incomplete, .assistant_text = "draft", .reasoning_summary = "why", .tool_calls = &calls } });
        } else {
            try ui.update(.{ .status = .{ .working = .{} } });
            try ui.update(.{ .tool_call = calls[1] }); // first preview missing
            try ui.update(.{ .text = "dr" });
            try ui.update(.{ .reasoning = "wh" });
            try ui.update(.{ .turn_incomplete = .{ .text = "draft", .reasoning = "why", .calls = &calls, .reason = "drop" } });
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
    try ui.restoreNode(a, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0, .log_incomplete = true, .spill_path = "out.log" } });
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
    try ui.update(.{ .tool_summary = .{ .id = "x", .output = "", .code = 1, .failed = true, .bytes = 0, .ms = 7 } });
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
    const b: m.Budget = .{ .capacity = 922000, .last_in = 150200, .last_cached = 75000, .last_out = 50, .usage = .{ .context = 150250, .input = 420000, .output = 18400, .cached = 400000, .turn = 12 } };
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
    try ui.update(.{ .budget = b.configured(0) });
    try ui.render(a, screen, &editor);
    const unknown = try rowText(a, screen, 8);
    try t.expect(mem.find(u8, unknown, "150.2k/?") != null);
    for ([_][]const u8{ "%", "━", "─", "cache", "$0" }) |bad| try t.expect(mem.find(u8, unknown, bad) == null);
}

test "clock boundaries and steering stay on the status row" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low", .queued = 2, .status = .working };
    const w = try testWindow(a, 108, 9);
    for ([_]u64{ 999, 59000, 60000, 1408000, 3599999, 3900000 }, [_][]const u8{ "0s", "59s", "1m00s", "23m28s", "59m59s", "1h05m" }) |tick, expected| {
        ui.palette().canvas(w);
        try ui.statusLine(a, w, 4, @intCast(tick));
        try t.expect(mem.find(u8, try rowText(a, w, 4), try a.print("working {s} · steer 2", .{expected})) != null);
    }
}

test "footer replaces stale share with file size and warns from exactly six MiB" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const w = try testWindow(a, 120, 9);
    const root: m.Budget = .{ .capacity = 100 };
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
    try t.expectEqualStrings("◆ Hanu", try rowText(a, w, 0));
    try t.expectEqualStrings("fixture · /repo", try rowText(a, w, 1));
    try t.expectEqualStrings("Ask a question.", try rowText(a, w, 3));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 4), "Enter send"));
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
        if (retry) try ui.update(.{ .retrying = .{ .epoch = .initial, .attempt = 2, .max_attempts = 3, .wait_ms = 5000, .reason = "drop" } });
        for (expected, 0..) |glyph, i| {
            const elapsed: i64 = @intCast(i * frame_ms);
            ui.palette().canvas(w);
            try ui.statusLine(a, w, 6, ui.began + elapsed);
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
            try ui.statusLine(a, w, 6, ui.began + tick);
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
    try ui.update(.{ .tool_summary = .{ .id = "a", .output = body, .code = 0, .failed = false, .bytes = body.len, .ms = 1 } });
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
    const w = try testWindow(a, 15, 4);
    ui.home();
    try ui.transcript(a, w, 0, "", "");
    for (0..4) |x| {
        const pt: Selection.Point = .{ .row = 1, .col = @intCast(x) };
        ui.selection.range = .{ .anchor = pt, .focus = pt };
        try ui.transcript(a, w, 0, "", "");
        const text = try ui.selection.range.?.extract(a, &ui);
        try t.expectEqualStrings(if (x < 2) "界" else "👩‍🚀", text.items);
        for (0..2) |i| {
            const cell = w.readCell(@intCast((x & 2) + i), 1).?;
            try t.expectEqual(ui.palette().selection_bg, cell.style.bg);
            try t.expectEqualStrings("https://example.test", cell.link.uri);
        }
        ui.palette().canvas(w);
    }
    try t.expect(try ui.mouse(.{ .col = 14, .row = 0, .kind = .press, .button = .left }));
    try t.expect(try ui.mouse(.{ .col = 10, .row = 3, .kind = .drag, .button = .left }));
    try t.expect(try ui.mouse(.{ .col = 10, .row = 3, .kind = .release, .button = .left }));
    try ui.transcript(a, w, 0, "", "");
    try t.expect(ui.anchor == null and ui.selection.range == null and ui.pending.items.len == 0);
    try t.expectEqualStrings("▕", w.readCell(14, 3).?.char.grapheme);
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
                try ui.update(.{ .tool_preview = .{ .id = "demo", .text = "one\ntwo\nthree\nfour\nfive", .total = 23 } });
            } else try ui.update(.{ .text = if (case == 1) "**hello" else "abc def" });
            try ui.transcript(a, w, 0, "", "");
            const y: u16 = switch (case) {
                2 => 4,
                3 => 0,
                else => 3,
            };
            _ = try ui.mouse(.{ .row = if (case == 0) 0 else y, .col = if (case == 2) 4 else 2, .kind = .press, .button = .left });
            _ = try ui.mouse(.{ .row = y, .col = switch (case) {
                0 => 2,
                3 => 4,
                else => 6,
            }, .kind = .drag, .button = .left });
            try t.expect(ui.selection.range != null);
            if (case == 2) {
                try ui.update(.{ .tool_preview = .{ .id = "demo", .text = "one\ntwo\nthree\nfour\nfive\nsix", .total = 27 } });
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
        const w = try testWindow(a, 24, 9);
        try ui.update(.{ .answer = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj" });
        try ui.render(a, w, &.{});
        try t.expectEqual(7, ui.selection.port.top);
        _ = try ui.mouse(.{ .row = 2, .col = 0, .kind = .press, .button = .left });
        ui.scroll(-3);
        if (paint) try ui.render(a, w, &.{});
        _ = try ui.mouse(.{ .row = 0, .col = 0, .kind = .drag, .button = .left });
        _ = try ui.mouse(.{ .row = 0, .col = 0, .kind = .release, .button = .left });
        try t.expectEqual(3, ui.selection.port.top);
        try t.expectEqualStrings(try proto.clipboard(a, "c\nd\ne\nf\ng\nh\ni"), ui.pending.items);
    }
    const w = try testWindow(a, 40, 9);
    var ui: View = .{ .a = a, .io = t.io, .host = "host", .model = "m", .effort = "low" };
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "demo" } } });
    try ui.update(.{ .tool_summary = .{ .id = "a", .output = "data", .code = 0, .failed = false, .bytes = 4, .ms = 1 } });
    try ui.update(.{ .answer = "a\nb\nc\nd\ne" });
    try ui.render(a, w, &.{});
    _ = try ui.mouse(.{ .row = 2, .col = 0, .kind = .press, .button = .left });
    for (0..10) |_| _ = try ui.mouse(.{ .row = 0, .col = 0, .kind = .drag, .button = .left });
    _ = try ui.mouse(.{ .row = 0, .col = 0, .kind = .release, .button = .left });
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
        _ = ui.selection.mouse(&ui, .{ .row = 5, .col = 1, .kind = .release, .button = .left }, @intCast(ms), true);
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
    _ = try ui.mouse(.{ .row = 0, .col = 4, .kind = .press, .button = .left });
    _ = try ui.mouse(.{ .row = 2, .col = 0, .kind = .drag, .button = .left });
    _ = try ui.mouse(.{ .row = 2, .col = 0, .kind = .release, .button = .left });
    try t.expectEqualStrings(try proto.clipboard(a, "cdef"), ui.pending.items);
    try ui.render(a, try testWindow(a, 2, 12), &.{});
    try t.expect(ui.selectionRow(0) == null);
    ui.clearHistory();
    try ui.update(.{ .answer = "|A|B|\n|---|---|\n|1|2|" });
    const w = try testWindow(a, 7, 10);
    for (0..2) |_| {
        try ui.render(a, w, &.{});
        const port = ui.selection.port;
        try t.expectEqual(6, ui.blocks.items[0].doc.width);
        try t.expectEqual(ui.blocks.items[0].doc.width, port.cols());
        try t.expectEqual(port.height, port.thumb().?.len);
        try t.expectEqualStrings("▕", w.readCell(port.cols(), 0).?.char.grapheme);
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
    try t.expectEqualStrings("┃ hc:t86  See …/a1/brief.md", try rowText(a, win, 0));
    try t.expectEqualStrings(url, win.readCell(2, 1).?.link.uri);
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
    for ([_][]const u8{ setup ++ "make", "rg needle /tmp/project/tree", raw }, 0..) |cmd, i| {
        const id = try a.print("{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
    }
    try ui.update(.{ .cwd = "/tmp/project" });
    const w = try testWindow(a, 80, 15);
    for ([_]u16{ 80, 20, 13, 80 }) |cols| {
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
        try t.expectEqualStrings("…", win.readCell(line.x, 3).?.char.grapheme);
    }
}
