//! Frontend projection only. Runtime events remain authoritative. Rows cache byte offsets;
//! an anchor survives appended blocks and reflow, not just a distance from the live tail.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Doc = @import("render_text.zig");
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
fn bashInset(width: u16) u16 {
    return if (width < 32) 1 else 2; // border plus optional padding
}
const Block = struct {
    kind: Kind,
    first_row: usize = 0,
    full_lines: ?usize = null,
    inset: u16 = 0,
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
    // Derived each layout. The first call owns the title, the last owns the footer and gap.
    group: struct {
        calls: usize = 0,
        ms: u64 = 0,
        running: usize = 0,
        queued: usize = 0,
        not_started: usize = 0,
        failed: usize = 0,
        timed_out: usize = 0,
        cancelled: usize = 0,
        last: bool = false,
    } = .{},
    fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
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
            if (b.state == .not_started) return 0;
            if (!b.expanded) return switch (b.state) {
                .queued, .not_started => 0,
                .running => @min(n, 5),
                // Reserving the scrollbar must not itself collapse a short success.
                .ok => if ((b.full_lines orelse n) <= 3 and b.archive == null) n else 0,
                .failed, .timed_out, .cancelled, .unknown => @min(n, 8),
            };
        }
        return n;
    }
    fn bodyRows(b: *const Block) []const Doc.Row {
        const n = b.lines();
        return b.doc.rows.items[n - b.bodyCount() .. n];
    }
    fn header(b: *const Block) usize {
        return switch (b.kind) {
            .bash => if (b.group.calls > 0) 2 else 1,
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
    fn accent(b: *const Block, pal: *const theme.Palette) v.Color {
        return switch (b.state) {
            .queued, .not_started => pal.muted,
            .running => pal.warning,
            .ok => pal.success,
            else => pal.@"error",
        };
    }
    fn brief(a: A, command: []const u8) ![]const u8 {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const line = mem.sliceTo(command[0..@min(command.len, 1024)], '\n');
        const clean = mem.trimStart(u8, try Doc.single(scratch.allocator(), line), " ");
        return if (line.len < command.len) try a.print("{s}…", .{clean}) else try a.dupe(u8, clean);
    }
    fn stats(b: *const Block, a: A, tick: i64, log_suffix: []const u8, available: u16) ![]const u8 {
        if (b.state == .not_started or available == 0) return "";
        // Logical lines don't depend on a prior transcript paint or the pane width.
        const text = b.doc.text.items;
        const count = mem.countScalar(u8, text, '\n') + @intFromBool(text.len != 0 and text[text.len - 1] != '\n');
        const full = try a.print("{d}ms · {s} · {d}L{s}{s}", .{ b.elapsed(tick), try bytes(a, b.total), count, if (b.archive != null) log_suffix else "", if (b.log_incomplete) " · output incomplete" else "" });
        if (theme.width(full) <= available) return full;
        if (b.log_incomplete) return if (available >= 10) "incomplete" else "!";
        return if (b.archive != null and available >= 5) "[log]" else "";
    }
    fn height(b: *const Block) usize {
        return b.heightFor(b.lines());
    }
    fn heightFor(b: *const Block, n: usize) usize {
        const after: usize = if (b.kind != .bash) 1 else if (b.group.last) 2 else 0;
        return b.header() + b.bodyFor(n) + after;
    }
    fn layout(b: *Block, s: *View, width: u16) !void {
        const cols = switch (b.kind) {
            .user, .effects, .interruption, .divider => width -| 2,
            .bash => width -| (2 * b.inset + 2),
            .thought => if (b.expanded) width -| 4 else return,
            else => width,
        };
        b.doc.media_cache.cwd = s.cwd.items;
        try b.doc.layout(s.a, cols);
    }
};
const Anchor = struct { block: usize, byte: ?usize, subrow: usize = 0 };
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
layout_tick: i64 = 0,
ready: bool = false,
status: std.meta.Tag(m.ProgramStatus) = .idle,
state_record: Bytes = .empty,
cwd: Bytes = .empty,
cwd_dirty: bool = false,
pending: Bytes = .empty,
hint: Bytes = .empty,
done_msg: Bytes = .empty,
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
    try b.doc.append(s.a, text);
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
        const cmd = try Block.brief(s.a, c.args.command);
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
        if (slot != b) mem.swap(Block, b, slot);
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
pub fn copyCommand(s: *View, arg: []const u8) !void {
    if (mem.eql(u8, arg, "bash")) {
        const i = s.calls.getLastOrNull() orelse return s.showFeedback("No Bash output to copy");
        const doc = &s.blocks.items[i].doc;
        return s.copyDoc(doc, doc.text.items);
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
            try put(s.a, &s.done_msg, if (st == .done) st.done.msg orelse "" else "");
            if (prev != .working and st == .working) s.began = s.now();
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
            const b = try s.card(preview.id);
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
    if (s.hidden_rows != 0) switch (e) {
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
pub fn toggle(s: *View, k: Kind) void {
    s.selection = .{};
    if (s.visibleBlock(k)) |b| {
        if (b.state != .not_started) b.expanded = !b.expanded;
        if (b.kind == .thought) b.full_lines = null;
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
    p.top = @intCast(std.math.clamp(@as(i64, @intCast(p.top)) +| step, 0, @as(i64, @intCast(bottom))));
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
    const off = p.byte orelse return @min(p.subrow, b.height() - 1);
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
                // Clamp the viewport, not the anchor: even a Bash command with
                // no body byte must survive a temporary fit on a taller screen.
                pos = @min(pos + atOffset(b, p), bottom);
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
    return a.print("{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000});
}
fn duration(a: A, ms: u64) ![]const u8 {
    if (ms < 1000) return a.print("{d}ms", .{ms});
    const tenths = ms / 100 % 10;
    if (tenths == 0) return a.print("{d}s", .{ms / 1000});
    return a.print("{d}.{d}s", .{ ms / 1000, tenths });
}
fn bashTitle(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block) !void {
    const g = &b.group;
    const quiet: v.Style = .{ .fg = pal.subtle, .bg = pal.tool_bg };
    const name = if (g.calls == 1) " Bash" else try a.print(" Bash · {d} calls", .{g.calls});
    var x = pal.write(w, y, 2, name, quiet);
    const counts = [_]struct { usize, []const u8, []const u8, v.Color }{
        .{ g.failed, "failed", "F", pal.@"error" },
        .{ g.timed_out, "timeout", "TO", pal.@"error" },
        .{ g.cancelled, "cancelled", "can", pal.@"error" },
        .{ g.running, "running", "run", pal.warning },
        .{ g.queued, "queued", "Q", pal.muted },
        .{ g.not_started, "not started", "NS", pal.muted },
    };
    // Lose the time and then the separators before shortening any status.
    var needed: usize = x + 1;
    var separators: usize = 0;
    for (counts) |entry| {
        const n, const label, _, _ = entry;
        if (n == 0) continue;
        needed += std.fmt.count(" {d} {s}", .{ n, label });
        separators += 2;
    }
    const sep = if (needed + separators <= w.width) " · " else " ";
    for (counts) |entry| {
        const n, const label, const short, const color = entry;
        if (n == 0) continue;
        x = pal.write(w, y, x, sep, quiet);
        const text = if (needed <= w.width) try a.print("{d} {s}", .{ n, label }) else try a.print("{d}{s}", .{ n, short });
        x = pal.write(w, y, x, text, .{ .fg = color, .bg = pal.tool_bg, .bold = true });
    }
    if (g.calls > g.not_started and (g.calls > 1 or separators > 0)) {
        const time = try duration(a, g.ms);
        if (w.width -| x >= time.len + 4) {
            x = pal.write(w, y, x, " · ", quiet);
            x = pal.write(w, y, x, time, quiet);
        }
    }
    _ = pal.write(w, y, x, " ", quiet);
}
fn bashBorder(a: A, pal: *const theme.Palette, w: v.Window, y: u16, title: ?*const Block) !void {
    const border: v.Style = .{ .fg = pal.border, .bg = pal.tool_bg };
    pal.fill(w, y, 0, w.width, "─", border);
    _ = pal.write(w, y, 0, if (title != null) "╭" else "╰", border);
    if (w.width < 2) return;
    _ = pal.write(w, y, w.width - 1, if (title != null) "╮" else "╯", border);
    if (title) |b| try bashTitle(a, pal, theme.strip(w, 0, w.width - 1), y, b);
}
// Layout does not depend on whether the command has ever entered the viewport.
const Command = struct { badge: []const u8, stat: []const u8, right: u16, cols: u16 };
fn commandLayout(a: A, b: *const Block, width: u16, tick: i64) !Command {
    const state = b.state;
    var badge: []const u8 = if (state == .ok) "" else try b.badge(a);
    if (state == .running) {
        const live = try a.print("RUN {d}ms/{d}s", .{ b.elapsed(tick), b.timeout });
        if (width >= live.len + 10) badge = live;
    }
    const size = theme.width(badge);
    const stat = if (state == .queued or state == .running) "" else try b.stats(a, tick, " · log", width -| size -| (if (b.log_incomplete) @as(u16, 11) else 20));
    var right = width;
    if (stat.len != 0) right -= theme.width(stat) + 2;
    if (size > 0 and right >= size + 2) right -= size + 2 else badge = "";
    var cols = right -| 4;
    if (theme.width(b.cmd) > cols) cols -|= 1; // ellipsis
    return .{ .badge = badge, .stat = stat, .right = right, .cols = cols };
}
fn bashCommand(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *Block, tick: i64) !void {
    const state = b.state;
    const glyph: []const u8 = switch (state) {
        .queued, .not_started => "○",
        .unknown => "?",
        .running => spinner(tick),
        .cancelled => "⊘",
        .timed_out => "!",
        .failed => "✗",
        .ok => "✓",
    };
    const accent: v.Style = .{ .fg = b.accent(pal), .bg = pal.tool_bg, .bold = state != .queued and state != .not_started };
    const quiet: v.Style = .{ .fg = pal.muted, .bg = pal.tool_bg };
    _ = pal.write(w, y, 0, glyph, accent);

    const layout = try commandLayout(a, b, w.width, tick);
    if (layout.stat.len != 0) _ = pal.write(w, y, w.width - theme.width(layout.stat), layout.stat, if (b.log_incomplete) .{ .fg = pal.warning, .bg = pal.tool_bg } else quiet);
    const right = layout.right;
    if (layout.badge.len != 0) _ = pal.write(w, y, right + 2, layout.badge, accent);
    const command = b.cmd;
    const verb = mem.sliceTo(command, ' ');
    const left = theme.strip(w, 0, right);
    _ = pal.write(left, y, 2, "$", quiet);
    // If the verb fills the whole slot, include the arguments in the truncation decision.
    const head = if (theme.width(verb) >= right -| 4) command else verb;
    const x = pal.write(left, y, 4, head, .{ .fg = pal.tool_cmd, .bg = pal.tool_bg, .bold = true });
    _ = pal.write(left, y, x, command[head.len..], .{ .fg = pal.text, .bg = pal.tool_bg });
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
        _ = pal.write(w, y, right, stat, .{ .fg = if (b.log_incomplete) pal.warning else pal.subtle, .bg = style.bg });
        right -= 2;
    }
    try Doc.label(a, pal, theme.strip(w, x, right -| x), y, b.cmd, style, s.links());
}
fn bashRow(s: *View, a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *Block, j: usize, tick: i64) !void {
    if (j == 0 and b.group.calls > 0) return bashBorder(a, pal, w, y, b);
    const end_row = b.header() + b.bodyCount();
    if (j == end_row) return bashBorder(a, pal, w, y, null);
    if (j > end_row) return; // group gap

    pal.bar(w, y, pal.tool_bg);
    const border: v.Style = .{ .fg = pal.border, .bg = pal.tool_bg };
    _ = pal.write(w, y, 0, "│", border);
    _ = pal.write(w, y, w.width -| 1, "│", border);
    const pad = b.inset;
    const inner = theme.strip(w, pad, w.width -| (2 * pad));
    if (j < b.header()) return bashCommand(a, pal, inner, y, b, tick);
    _ = pal.write(inner, y, 0, "│", .{ .fg = if (b.state == .ok or b.state == .running) pal.border else pal.@"error", .bg = pal.tool_bg });
    const row = b.bodyRows()[j - b.header()];
    b.doc.paint(pal, theme.strip(inner, 2, inner.width), y, row, .{ .fg = pal.text, .bg = pal.tool_bg }, s.links());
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
    const left = brand(pal, w, y) +| 2;
    const effort = try Doc.single(a, s.effort);
    var right = w.width;
    const size = theme.width(model) +| 3 +| theme.width(effort);
    if (right > left +| size +| 6) {
        right -= size;
        var x = pal.write(w, y, right, model, .{ .fg = pal.accent });
        x = pal.write(w, y, x, " · ", .{ .fg = pal.muted });
        _ = pal.write(w, y, x, effort, .{ .fg = pal.warning });
        right -= 2;
    }
    const branch = try a.print("({s})", .{try Doc.single(a, s.branch.items)});
    const stop = right -| (theme.width(branch) +| 1);
    const x = pal.write(theme.strip(w, 0, stop), y, left, cwd, .{ .fg = pal.text });
    _ = pal.write(theme.strip(w, 0, right), y, x +| 1, branch, .{ .fg = pal.focus });
}
fn welcome(a: A, pal: *const theme.Palette, w: v.Window, cwd: []const u8, model: []const u8) !void {
    _ = brand(pal, w, 0);
    _ = pal.write(w, 1, 0, try a.print("{s} · {s}", .{ model, cwd }), .{ .fg = pal.subtle });
    _ = pal.write(w, 3, 0, "Ask a question.", .{ .fg = pal.text });
    _ = pal.write(w, 4, 0, "Enter send · Alt+Enter newline · /help · Tab complete · ^O bash · ^P log", .{ .fg = pal.muted });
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
    if (s.anchor == null and index == s.selection.port.top and b.kind == .bash and !b.group.last) return null;
    const j = index - b.first_row;
    const width = s.selection.port.cols();
    if (j < b.header()) {
        if (b.kind != .bash or j + 1 != b.header()) return null;
        // Only bounded numeric stats and a badge, not the command itself.
        var buf: [512]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&buf);
        const layout = commandLayout(scratch.allocator(), b, width -| 2 * b.inset, s.layout_tick) catch unreachable;
        if (layout.cols == 0) return null;
        const x = b.inset + 4;
        return .{ .text = b.cmd, .x = x, .limit = x +| layout.cols };
    }
    if (j >= b.header() + b.bodyCount()) return null;
    const row = b.lines() - b.bodyCount() + j - b.header();
    var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
    content.x = switch (b.kind) {
        .user, .effects, .interruption => 2,
        .thought => 4,
        .bash => b.inset + 2,
        .divider => (width -| theme.width(content.text)) / 2,
        else => 0,
    };
    content.limit = if (b.kind == .bash) width -| b.inset else width;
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
fn measure(s: *View, width: u16, tick: i64) !usize {
    var total: usize = 0;
    const blocks = s.blocks.items;
    var group_start: usize = 0;
    for (blocks, 0..) |*b, i| {
        // Keep just the full-width line count, not a second display list.
        // Appending to the live tail must not reflow all preceding documents.
        if (width != s.selection.port.width or b.full_lines == null or b.doc.width == 0 or b.doc.laid != b.doc.text.items.len) {
            b.inset = bashInset(width);
            try b.layout(s, width);
            b.full_lines = b.lines();
        }
        if (b.kind == .bash) {
            b.group = .{ .last = i + 1 == blocks.len or blocks[i + 1].kind != .bash };
            const group = &blocks[group_start].group;
            group.calls += 1;
            group.ms +|= b.elapsed(tick);
            switch (b.state) {
                .running => group.running += 1,
                .queued => group.queued += 1,
                .not_started => group.not_started += 1,
                .unknown => {},
                .failed => group.failed += 1,
                .timed_out => group.timed_out += 1,
                .cancelled => group.cancelled += 1,
                .ok => {},
            }
        } else group_start = i + 1;
        total += b.heightFor(b.full_lines.?);
    }
    return total -| 1;
}
fn transcript(s: *View, a: A, win: v.Window, tick: i64, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    s.page_size = @max(win.height -| 1, 1);
    var p: Selection.Viewport = .{ .width = win.width, .height = win.height, .total = try s.measure(win.width, tick) };
    p.reserved = p.overflow(); // freeze the full-width decision across table fallback
    const w = theme.strip(win, 0, p.cols());
    const blocks = s.blocks.items;
    var total: usize = 0;
    for (blocks) |*b| {
        b.first_row = total;
        try b.layout(s, w.width);
        total += b.height();
    }
    s.layout_tick = tick;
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
        if (s.anchor == null and index <= first and b.kind == .bash and !b.group.last) {
            try s.blockRow(a, pal, w, 0, &blocks[group_start], 0, tick);
            start += 1;
        }
        for (start..stop) |j| try s.blockRow(a, pal, w, @intCast(index + j - first), b, j, tick);
    }
    pal.selection(win, &s.selection, s);
}
fn scrollHint(s: *const View, a: A, w: v.Window, y: u16) !void {
    const arrow: []const u8 = if (s.unread) "↓" else "↑";
    const tag = if (s.unread) "new" else arrow;
    const full = if (s.unread)
        try a.print(" ↓ new output · {d}L · End ", .{s.hidden_rows})
    else
        try a.print(" ↑ {d}L · End ↓ ", .{s.hidden_rows});
    const short = try a.print("{s} {d}L End", .{ tag, s.hidden_rows });
    const available = if (w.width >= 5) w.width - 2 else w.width;
    for ([_][]const u8{ full, short, short[0 .. short.len - " End".len], tag, arrow }) |label| {
        const width = theme.width(label);
        if (width > available) continue;
        const room = w.width - width;
        const pal = s.palette();
        _ = pal.write(w, y, room - @min(2, room / 2), label, .{ .fg = if (s.unread) pal.warning else pal.focus, .bold = s.unread });
        break;
    }
}
fn composer(s: *View, a: A, w: v.Window, editor: *const Editor) !u16 {
    const pal = s.palette();
    var ed: Doc = .{};
    try ed.replace(a, editor.bytes.items);
    const prompt: u16 = if (w.width > 2) 2 else 0;
    const ew = w.width - prompt;
    try ed.layout(a, ew);
    const rows: u16 = @intCast(@min(ed.rows.items.len, 4, @max(1, w.height / 3)));
    // From the bottom: identity, status, lower rule. The caret gets the last available row.
    const bottom = w.height -| 3;
    const y = bottom -| rows;
    const busy = s.status == .working;
    const accent = if (busy) pal.warning else pal.focus;
    if (y > 0) pal.rule(w, y - 1, if (busy) pal.warning else pal.border);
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
    return y -| 1;
}
fn footer(s: *View, a: A, w: v.Window, tick: i64) !void {
    const pal = s.palette();
    const y = if (w.height == 2) 1 else w.height - 2;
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
    } else if (s.done_msg.items.len != 0) blk: {
        accent = pal.warning;
        const summary = try a.print("● done · {s}", .{try Doc.single(a, s.done_msg.items)});
        break :blk if (hint.len > 0) try a.print("{s} · {s}", .{ summary, hint }) else summary;
    } else if (hint.len > 0) blk: {
        accent = pal.focus;
        break :blk hint;
    } else switch (s.status) {
        .working => blk: {
            accent = pal.warning;
            break :blk try a.print("{s} working {d}s", .{ flower(tick - s.began), @divFloor(@max(0, tick - s.began), 1000) });
        },
        .done => blk: {
            accent = pal.success;
            break :blk "● done";
        },
        else => "● idle",
    };
    const b = s.budget;
    const turn = try a.print("turn {d}", .{b.usage.turn});
    const tiny = w.width < 3;
    var left = pal.write(w, y, 0, if (tiny) mem.sliceTo(state, ' ') else state, .{ .fg = accent });
    const wire = if (s.seq == 0) s.wire else try a.print("{s}#{d}", .{ s.wire, s.seq });
    const color = if (mem.startsWith(u8, wire, "ws")) pal.focus else if (mem.startsWith(u8, wire, "sse")) pal.warning else pal.muted;
    if (w.width -| left >= theme.width(wire) + 4 + theme.width(turn)) left = pal.write(w, y, left + 2, wire, .{ .fg = color, .bg = pal.overlay_bg });
    left +|= 2;
    var right = w.width;
    const quiet: v.Style = .{ .fg = pal.subtle };
    if (s.queued > 0) {
        const steer = try a.print("steer {d}", .{s.queued});
        if (right -| left >= theme.width(steer)) {
            right -= theme.width(steer);
            _ = pal.write(w, y, right, steer, .{ .fg = pal.warning });
            right -|= 2;
        }
    }
    const room = right -| left;
    if (room < theme.width(turn)) return;

    const hot = b.file.bytes >= b.file.limit * 3 / 4;
    const file = if (hot or b.last_stale) blk: {
        const mib = 1024 * 1024;
        const size = if (b.file.bytes >= mib) try a.print("{d:.1}", .{@as(f64, @floatFromInt(b.file.bytes)) / mib}) else try bytes(a, b.file.bytes);
        break :blk try a.print("{s}file {s}/{d} MiB · ", .{ if (b.last_stale) "edited · " else "", size, b.file.limit / mib });
    } else "";
    const current = if (b.last_stale) "" else try a.print("{s}/{s} · ", .{
        if (b.last_in) |n| try tokens(a, n) else "—",
        if (b.capacity == 0) "?" else try tokens(a, b.capacity),
    });
    const totals = if (b.usage.turn == 0) "" else try a.print("Σ {s}/{s} · ", .{ try tokens(a, b.usage.input), try tokens(a, b.usage.output) });
    var cached: [20]u8 = undefined;
    const hit = if (b.last_stale or b.last_cached == null) "" else try a.print("hit {s} · ", .{m.feedback.lastCached(&cached, b)});
    const bar_len = 8;
    const pct = b.inputPercent();
    const percent = if (pct) |p| try a.print(" ~{d}%  ", .{p}) else "";
    var price: [24]u8 = undefined;
    const cost = if (b.capacity == 0) try a.print(" · cost {s}", .{m.feedback.cost(&price, b.usage.cost_microusd)}) else "";

    // Reserve complete labels, never fragments. Drop the bar before totals,
    // and retain the file warning in preference to the token readout.
    const minimum = theme.width(file) + theme.width(turn);
    const compact = minimum + theme.width(current);
    const detail = compact + theme.width(totals);
    const full = detail + theme.width(cost) + if (pct != null) bar_len + theme.width(percent) else 0;
    // Only add hit once the shortcuts can no longer expand and displace it.
    const full_keys = for ([_][]const u8{ "^O bash · ^P log · ^T think", "^O bash · ^P log", "^P log" }, [_]u16{ full, detail, minimum }, 0..) |keys, need, i| {
        if (room < theme.width(keys) + 2 + need) continue;
        right -= theme.width(keys);
        _ = pal.write(w, y, right, keys, .{ .fg = pal.muted });
        right -= 2;
        break i == 0;
    } else false;
    const avail = right - left;
    const wide = full + theme.width(hit);
    const show_hit = full_keys and avail >= wide;
    const size = if (show_hit) wide else if (avail >= full) full else if (avail >= detail) detail else if (avail >= compact) compact else if (avail >= minimum) minimum else theme.width(turn);
    var x = std.math.clamp((w.width - size) / 2, left, right - size);
    if (avail >= minimum) x = pal.write(w, y, x, file, .{ .fg = if (hot) pal.warning else pal.subtle });
    if (show_hit) x = pal.write(w, y, x, hit, quiet);
    if (avail >= full) {
        if (pct) |p| {
            const fill = (@as(u16, p) * bar_len + 50) / 100;
            pal.fill(w, y, x, x + fill, "━", .{ .fg = pal.accent });
            pal.fill(w, y, x + fill, x + bar_len, "─", .{ .fg = pal.border });
            x = pal.write(w, y, x + bar_len, percent, quiet);
        }
    }
    if (avail >= compact) x = pal.write(w, y, x, current, quiet);
    if (avail >= detail) x = pal.write(w, y, x, totals, quiet);
    x = pal.write(w, y, x, turn, quiet);
    if (avail >= full) _ = pal.write(w, y, x, cost, quiet);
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
    const top_rule = try s.composer(a, win, editor);
    if (top_rule == 0) {
        s.selection = .{};
    } else {
        try s.transcript(a, win.child(.{ .height = top_rule }), tick, cwd, model);
        if (s.hidden_rows != 0) try s.scrollHint(a, win, top_rule);
    }
    if (win.height >= 2) try s.footer(a, win, tick);
    if (win.height >= 3) try s.identity(a, win, cwd, model);
}

test "Bash folds long or archived successes, preserves short output and tails previews and failures" {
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
        try t.expectEqual(if (failed) @as(usize, 8) else 0, b.bodyCount());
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
        try t.expectEqualStrings("o", w.readCell(4, 4).?.char.grapheme);
        try t.expectEqual(pal.text, w.readCell(4, 4).?.style.fg);
        for (0..w.width) |i| {
            const x: u16 = @intCast(i);
            try t.expectEqual(pal.user_bg, w.readCell(x, 0).?.style.bg);
            try t.expectEqual(pal.tool_bg, w.readCell(x, 4).?.style.bg);
            for ([_]u16{ 11, 12 }) |y| try t.expectEqual(pal.composer_bg, w.readCell(x, y).?.style.bg);
        }
        try t.expectEqual(pal.text, w.readCell(2, 11).?.style.fg);
        try t.expectEqual(v.Color.default, w.readCell(0, 13).?.style.bg);
        try ui.render(a, w, &.{});
        try t.expectEqual(pal.composer_bg, w.readCell(2, 12).?.style.bg);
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
    try t.expectEqualStrings("⋮ two", try rowText(a, w, 5));
    try t.expectEqualStrings("  five", try rowText(a, w, 8));
    _ = try editor.press(a, .{ .codepoint = v.Key.up }, false, false, 0);
    try ui.render(a, w, &editor);
    try t.expectEqualStrings("❯ one", try rowText(a, w, 5));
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
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 3L · End ↓ ──"));
    try ui.update(.{ .text = "!" }); // no extra line
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↓ new output · 3L · End ──"));
    const narrow = theme.strip(w, 0, 14);
    try ui.render(a, narrow, &.{});
    try t.expectEqualStrings("──new 5L End──", try rowText(a, narrow, 4));
    try ui.render(a, tall, &.{});
    try expectRule(tall, 13);
    try t.expect(ui.anchor != null and !ui.unread);
    try ui.render(a, w, &.{});
    try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 3L · End ↓ ──"));
    ui.scroll(3);
    try ui.render(a, w, &.{});
    try expectRule(w, 4);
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
        try t.expect(mem.endsWith(u8, try rowText(a, w, 4), " ↑ 1L · End ↓ ──"));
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
    try expectRule(w, 4);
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
        try t.expect(mem.find(u8, try rowText(a, narrow, 4), "↑") != null);
        try ui.update(.{ .text = "!" });
        for ([_]u16{ 4, 1, 2, 3, 5, 6, 7, 8, 9 }) |rows| {
            const w = narrow.child(.{ .height = rows });
            try ui.render(a, w, &editor);
            if (rows >= 3) try t.expectEqualStrings("◆", w.readCell(0, rows - 1).?.char.grapheme);
            if (rows >= 2) try t.expectEqualStrings("●", w.readCell(0, if (rows == 2) 1 else rows - 2).?.char.grapheme);
            const y = rows -| 4;
            const x: u16 = if (cols > 2) 2 else 0;
            try t.expectEqualStrings("X", w.readCell(x, y).?.char.grapheme);
            try t.expect(w.screen.cursor_vis);
            try t.expectEqual(y, w.screen.cursor.row);
            try t.expectEqual(@min(x + 1, cols - 1), w.screen.cursor.col);
            if (cols > 2) try t.expectEqualStrings("❯", w.readCell(0, y).?.char.grapheme);
            if (rows >= 4) try expectRule(w, rows - 3);
            if (rows == 5) try expectRule(w, 0);
            if (rows >= 6) {
                try t.expect(mem.find(u8, try rowText(a, w, y - 1), if (cols < 3) "↓" else "new") != null);
                if (cols >= 5) for ([_]u16{ 0, cols - 1 }) |edge| try t.expectEqualStrings("─", w.readCell(edge, y - 1).?.char.grapheme);
            }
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
    for ([_][]const u8{ "first", "pin", "third", "fourth" }) |id| try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
    ui.scroll(-1);
    try ui.render(a, short, &.{});
    const pin = try rowText(a, theme.strip(short, 0, 79), 0);
    try t.expect(mem.find(u8, pin, "$ pin") != null);
    for ([_][]const u8{ "fifth", "sixth", "seventh" }) |id| {
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_started = id });
        for ([_][]const u8{ "1", "1\n2\n3", "1\n2\n3\n4\n5\n6" }) |preview| {
            try ui.update(.{ .tool_preview = .{ .id = id, .text = preview, .total = preview.len } });
            try ui.render(a, narrow, &.{});
            try t.expect(mem.find(u8, try rowText(a, narrow, 0), "$ pin") != null);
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
        try t.expect(mem.find(u8, try rowText(a, narrow, 0), "$ pin") != null);
        try ui.render(a, short, &.{});
        try t.expectEqualStrings(pin, try rowText(a, theme.strip(short, 0, 79), 0));
    }
}

fn expectBashBorder(w: v.Window, y: u16) !void {
    const t = std.testing;
    try t.expectEqualStrings("╰", w.readCell(0, y).?.char.grapheme);
    if (w.width == 1) return;
    for (1..w.width - 1) |x| try t.expectEqualStrings("─", w.readCell(@intCast(x), y).?.char.grapheme);
    try t.expectEqualStrings("╯", w.readCell(w.width - 1, y).?.char.grapheme);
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
        const output = text[0..@max(1, cols -| (2 * bashInset(cols) + 2))];
        try ui.update(.{ .tool_summary = .{ .id = "a", .output = output, .code = 0, .failed = false, .bytes = output.len, .ms = 1 } });
        try ui.render(a, w, &.{});
        try t.expectEqualStrings("┃", w.readCell(0, 0).?.char.grapheme);
        try t.expectEqual(pal.user_bg, w.readCell(right, 0).?.style.bg);
        if (cols > 4) {
            for ([_]u16{ 0, 3, 6 }) |y| try t.expectEqualStrings("x", w.readCell(right, y).?.char.grapheme);
        }
        try t.expectEqualStrings("◆", w.readCell(0, 5).?.char.grapheme);
        try t.expectEqualStrings("─", w.readCell(right, 7).?.char.grapheme);
        try t.expectEqualStrings("╭", w.readCell(0, 9).?.char.grapheme);
        try expectBashBorder(w, 12);
        if (cols > 1) {
            try t.expectEqualStrings("╮", w.readCell(right, 9).?.char.grapheme);
            for ([_]u16{ 10, 11 }) |y| {
                try t.expectEqualStrings("│", w.readCell(0, y).?.char.grapheme);
                try t.expectEqualStrings("│", w.readCell(right, y).?.char.grapheme);
            }
        }
        try expectRule(w, 19);
        try expectRule(w, 21);
        try t.expectEqualStrings("●", w.readCell(0, 22).?.char.grapheme);
        try t.expectEqualStrings("◆", w.readCell(0, 23).?.char.grapheme);
        if (cols >= 80) {
            try t.expect(mem.find(u8, try rowText(a, w, 22), "^O bash · ^P log") != null);
            try t.expectEqualStrings("k", w.readCell(right, 22).?.char.grapheme);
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

test "Bash siblings share one full-width surface and clean lower border, with distinct command, failure and preview styles" {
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
    try ui.update(.{ .user = "before" });
    try ui.update(.{ .tool_call = .{ .call_id = "a", .args = .{ .command = "sed -n 1,40p file" } } });
    try ui.update(.{ .tool_summary = .{ .id = "a", .output = "}\n}\n}\n}\n", .code = 0, .failed = false, .bytes = 8, .ms = 9 } });
    try ui.update(.{ .tool_call = .{ .call_id = "b", .args = .{ .command = "zig version" } } });
    try ui.update(.{ .tool_summary = .{ .id = "b", .output = "0.17.1\n", .code = 0, .failed = false, .bytes = 7, .ms = 7 } });
    try ui.update(.{ .tool_call = .{ .call_id = "c", .args = .{ .command = "git bad" } } });
    try ui.update(.{ .tool_summary = .{ .id = "c", .output = "failed\n", .code = 1, .failed = true, .bytes = 7, .ms = 4 } });
    try ui.update(.{ .answer = "after" });
    try ui.update(.{ .tool_call = .{ .call_id = "d", .args = .{ .command = "cat long-name-here" } } });
    try ui.update(.{ .tool_started = "d" });
    try ui.update(.{ .tool_preview = .{ .id = "d", .text = "1\n2\n3\n4\n5\n6\n", .total = 12 } });
    try vx.resize(a, tty.writer(), .{ .rows = 21, .cols = 186, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    for (std.enums.values(theme.Builtin)) |name| {
        ui.active = try theme.load(a, t.io, null, @tagName(name));
        const colors = ui.palette();
        colors.canvas(w);
        try ui.transcript(a, w, ui.now(), "", "");
        try t.expectEqual(colors.border, w.readCell(0, 2).?.style.fg);
        try t.expectEqual(colors.@"error", w.readCell(2, 6).?.style.fg);
        try t.expectEqual(colors.@"error", w.readCell(2, 7).?.style.fg);
        try t.expectEqual(colors.warning, w.readCell(2, 14).?.style.fg);
        for ([_]u16{ 2, 8, 13, 20 }) |y| {
            for (0..w.width) |x| try t.expectEqual(colors.tool_bg, w.readCell(@intCast(x), y).?.style.bg);
        }
    }
    const pal = ui.palette();
    try t.expectEqualStrings("", try rowText(a, w, 1));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 2), "╭─ Bash · 3 calls · 1 failed · 20ms ─"));
    try t.expectEqual(pal.subtle, w.readCell(3, 2).?.style.fg);
    for (3..8) |i| {
        const y: u16 = @intCast(i);
        try t.expectEqualStrings("│", w.readCell(0, y).?.char.grapheme);
        try t.expectEqualStrings("│", w.readCell(w.width - 1, y).?.char.grapheme);
        for (0..w.width) |x| try t.expectEqual(pal.tool_bg, w.readCell(@intCast(x), y).?.style.bg);
        try t.expect(mem.find(u8, try rowText(a, w, y), "^O") == null);
    }
    const first = try rowText(a, w, 3);
    try t.expect(mem.startsWith(u8, first, "│ ✓ $ sed -n 1,40p file"));
    try t.expect(mem.endsWith(u8, first, "9ms · 8 B · 4L │"));
    try t.expectEqual(pal.success, w.readCell(2, 3).?.style.fg);
    try t.expectEqual(pal.muted, w.readCell(4, 3).?.style.fg);
    try t.expectEqual(pal.tool_cmd, w.readCell(6, 3).?.style.fg);
    try t.expect(w.readCell(6, 3).?.style.bold);
    try t.expectEqual(pal.text, w.readCell(10, 3).?.style.fg);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 5), "│ │ 0.17.1"));
    try t.expectEqual(pal.text, w.readCell(4, 5).?.style.fg);
    const failed = try rowText(a, w, 6);
    const exit = mem.find(u8, failed, "exit=1") orelse return error.MissingExit;
    const code = w.readCell(theme.width(failed[0..exit]), 6).?.style;
    try t.expect(code.bold and v.Color.eql(code.fg, pal.@"error"));
    try expectBashBorder(w, 8);
    try t.expectEqualStrings("", try rowText(a, w, 9));
    try t.expectEqualStrings("◆ Hanu", try rowText(a, w, 10));
    try t.expect(mem.startsWith(u8, try rowText(a, w, 13), "╭─ Bash · 1 running · "));
    try t.expectEqualStrings("2", w.readCell(4, 15).?.char.grapheme);
    try t.expectEqualStrings("6", w.readCell(4, 19).?.char.grapheme);
    try t.expectEqualStrings("╯", w.readCell(w.width - 1, 20).?.char.grapheme);
    for (1..33) |cols| {
        const narrow = theme.strip(w, 0, @intCast(cols));
        pal.canvas(narrow);
        try ui.transcript(a, narrow, ui.now(), "", "");
        const inner = theme.strip(narrow, 0, ui.selection.port.cols());
        if (cols > 1) try t.expectEqualStrings("│", inner.readCell(inner.width - 1, 3).?.char.grapheme);
        if (cols == 14) try t.expect(mem.endsWith(u8, try rowText(a, inner, 3), "…│"));
    }
}

test "ten Bash calls: exclusive counts, restored results and narrow textual badges" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 12, .cols = 120, .x_pixel = 0, .y_pixel = 0 });
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const pal = ui.palette();
    for (0..10) |i| {
        const id = try a.print("call-{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = "printf a-very-long-command-with-wide-arguments-界" } } });
        switch (i) {
            0 => try ui.update(.{ .tool_summary = .{ .id = id, .output = "", .code = 7, .failed = true, .bytes = 1200000, .ms = 4000 } }),
            1 => try ui.restoreNode(a, .{ .tool_exec = .{ .call_id = id, .exit_code = 137, .timed_out = true } }),
            2 => try ui.restoreNode(a, .{ .tool_exec = .{ .call_id = id, .exit_code = 143, .timed_out = true, .cancelled = true } }),
            8 => try ui.update(.{ .tool_started = id }),
            9 => {},
            else => try ui.update(.{ .tool_summary = .{ .id = id, .output = "", .code = 0, .failed = false, .bytes = 0, .ms = 0 } }),
        }
    }
    const tick = ui.callAt(8).since + 1200;
    for ([_]u16{ 120, 116, 80, 76, 48, 44, 40 }) |cols| {
        const w = theme.strip(vx.window(), 0, cols);
        pal.canvas(w);
        try ui.transcript(a, w, tick, "", "");
        const title = try rowText(a, w, 0);
        try t.expect(mem.startsWith(u8, title, "╭─ Bash · 10 calls"));
        if (cols >= 80) {
            for ([_][]const u8{ "1 failed", "1 timeout", "1 cancelled", "1 running", "1 queued" }, [_]v.Color{ pal.@"error", pal.@"error", pal.@"error", pal.warning, pal.muted }) |label, color| {
                const pos = mem.find(u8, title, label) orelse return error.MissingCount;
                try t.expectEqual(color, w.readCell(theme.width(title[0..pos]), 0).?.style.fg);
            }
            if (cols == 120) try t.expect(mem.find(u8, title, " · 5.2s ") != null);
        }
        const cases = [_]struct { u16, []const u8, []const u8, v.Color }{
            .{ 1, "✗", "exit=7", pal.@"error" },
            .{ 2, "!", "TIMEOUT", pal.@"error" },
            .{ 3, "⊘", "CANCELLED", pal.@"error" },
            .{ 9, spinner(tick), "RUN 1200ms/120s", pal.warning },
            .{ 10, "○", "QUEUED", pal.muted },
        };
        for (cases) |case| {
            const y, const glyph, const label, const color = case;
            const text = try rowText(a, w, y);
            const cell = w.readCell(2, y).?;
            try t.expectEqualStrings(glyph, cell.char.grapheme);
            try t.expectEqual(color, cell.style.fg);
            try t.expect(mem.find(u8, text, "$ printf") != null);
            try t.expect(mem.find(u8, text, label) != null);
            if (y == 2 or y == 3) try t.expect(mem.find(u8, text, "exit=") == null);
            if (y == 10) try t.expect(mem.find(u8, text, spinner(tick)) == null);
        }
    }
    const split = vx.window().child(.{ .width = 76, .height = 6 });
    try ui.transcript(a, split, tick, "", "");
    try t.expect(mem.startsWith(u8, try rowText(a, split, 0), "╭─ Bash · 10 calls"));
    try t.expect(mem.find(u8, try rowText(a, split, 3), "RUN 1200ms/120s") != null);
    try t.expect(mem.find(u8, try rowText(a, split, 4), "QUEUED") != null);
    ui.scroll(-1);
    try ui.transcript(a, split, tick, "", "");
    try t.expect(mem.startsWith(u8, try rowText(a, split, 0), "│ ✓ $ printf"));
    ui.end();
    try ui.update(.{ .tool_summary = .{ .id = "call-0", .output = "", .code = null, .failed = true, .bytes = 0, .ms = 1 } });
    for ([_]u16{ 120, 116, 80, 76, 48, 44, 40 }) |cols| {
        const w = theme.strip(vx.window(), 0, cols);
        try ui.transcript(a, w, tick + 1000, "", "");
        try t.expect(mem.find(u8, try rowText(a, w, 1), "NO_EXIT") != null);
        try t.expectEqualStrings("○", w.readCell(2, 10).?.char.grapheme);
    }
}

test "scroll and toggle target a single call within a compact Bash group" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    var tty = try v.Tty.init(t.io, &.{});
    defer tty.deinit();
    var vx = try v.init(t.io, a, &env, .{});
    defer vx.deinit(a, tty.writer());
    try vx.resize(a, tty.writer(), .{ .rows = 4, .cols = 48, .x_pixel = 0, .y_pixel = 0 });
    const w = vx.window();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    for (1..9) |i| {
        const id = try a.print("call-{d}", .{i});
        try ui.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = id } } });
        try ui.update(.{ .tool_summary = .{ .id = id, .output = "first\nsecond\nthird\nfourth\nfifth\n", .code = 0, .failed = false, .bytes = 32, .ms = 1 } });
    }
    ui.home();
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqualStrings("call-3", ui.visibleBlock(.bash).?.id);
    try t.expectEqual(2, ui.visibleCall().?);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "╭─ Bash · 8 calls · 8ms ─"));
    ui.scroll(2);
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqualStrings("call-5", ui.visibleBlock(.bash).?.id);
    ui.toggle(.bash);
    ui.scroll(5);
    try ui.transcript(a, w, 0, "", "");
    try t.expectEqualStrings("call-5", ui.visibleBlock(.bash).?.id);
    try t.expectEqual(4, ui.anchor.?.block);
    try t.expectEqual(6, ui.anchor.?.byte.?);
    try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "│ │ second"));
    const anchor = ui.anchor.?;
    try ui.transcript(a, theme.strip(w, 0, 33), 0, "", "");
    try t.expectEqual(anchor, ui.anchor.?);
    ui.toggle(.bash);
    try ui.transcript(a, w, 0, "", "");
    try t.expect(mem.startsWith(u8, try rowText(a, w, 0), "│ ✓ $ call-5"));
    try t.expectEqualStrings("call-8", ui.visibleBlock(.bash).?.id);
    ui.end();
    try ui.transcript(a, w, 0, "", "");
    try t.expect(ui.anchor == null);
    try expectBashBorder(theme.strip(w, 0, 47), 3);
    try t.expectEqualStrings("▕", w.readCell(47, 3).?.char.grapheme);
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
    try s.copyCommand("bash");
    try t.expectEqualStrings(try proto.clipboard(a, output ++ diagnostic), s.pending.items);
    s.pending.clearRetainingCapacity();
    try s.restoreNode(a, .{ .tool_exec = .{ .call_id = "y", .exit_code = 0, .head_tail_output = output ++ receipt } });
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ receipt));
    try s.copyCommand("bash");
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
        ui.toggle(.bash);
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
        try t.expectEqualStrings("○", w.readCell(2, 6).?.char.grapheme);
        try t.expectEqual(ui.palette().muted, w.readCell(2, 6).?.style.fg);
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

test "done owns its failure message in the warning color until the next turn; clean done stays green" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    const w = try testWindow(a, 80, 8);
    var msg = "1 failed".*;
    try ui.update(.{ .status = .{ .done = .{ .msg = &msg } } });
    @memset(&msg, 'x');
    try ui.render(a, w, &.{});
    try t.expect(mem.find(u8, try rowText(a, w, 6), "● done · 1 failed") != null);
    try t.expectEqual(ui.palette().warning, w.readCell(0, 6).?.style.fg);
    try ui.update(.{ .user = "new" });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .done = .{} } });
    try ui.render(a, w, &.{});
    try t.expectEqual(ui.palette().success, w.readCell(0, 6).?.style.fg);
    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    try ui.update(.{ .status = .idle });
    try t.expectEqual(0, ui.done_msg.items.len);
    try ui.update(.{ .status = .{ .done = .{ .msg = "bad" } } });
    ui.clearHistory();
    try t.expectEqual(0, ui.done_msg.items.len);
}

test "footer keeps last input, totals and shortcuts distinct through width changes" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const screen = try testWindow(a, 120, 9);
    var editor: Editor = .{};
    try editor.set(a, "X");
    for ([_]u64{ 0, 922000 }, [_][]const u8{ "—/? · turn 0", "—/922.0k · turn 0" }) |cap, expected| {
        try ui.update(.{ .budget = .{ .capacity = cap } });
        try ui.render(a, screen, &editor);
        const line = try rowText(a, screen, 7);
        try t.expect(mem.find(u8, line, expected) != null);
        for ([_][]const u8{ "%", "━", "─", "cache", "Σ", "hit" }) |bad| try t.expect(mem.find(u8, line, bad) == null);
    }
    const b: m.Budget = .{ .capacity = 922000, .last_in = 150200, .last_cached = 75000, .last_out = 50, .usage = .{ .context = 150250, .input = 420000, .output = 18400, .cached = 400000, .turn = 12 } };
    try ui.update(.{ .budget = b });
    var tiers: [5]bool = @splat(false);
    var previous: usize = 0;
    for (1..121) |cols| {
        const w = theme.strip(screen, 0, @intCast(cols));
        try ui.render(a, w, &editor);
        const line = try rowText(a, w, 7);
        try t.expectEqualStrings("X", w.readCell(if (cols < 3) 0 else 2, 5).?.char.grapheme);
        try t.expectEqualStrings("●", w.readCell(0, 7).?.char.grapheme);
        if (cols >= 10) try t.expect(mem.find(u8, line, "● idle") != null);
        const tier: usize = if (mem.find(u8, line, "~16%") != null) 4 else if (mem.find(u8, line, "Σ") != null) 3 else if (mem.find(u8, line, "150.2k") != null) 2 else @intFromBool(mem.find(u8, line, "turn 12") != null);
        try t.expect(tier >= previous);
        tiers[tier] = true;
        previous = tier;
        if (tier >= 2) try t.expect(mem.find(u8, line, "150.2k/922.0k") != null);
        if (tier >= 3) try t.expect(mem.find(u8, line, "Σ 420.0k/18.4k · turn 12") != null);
        try t.expectEqual(tier == 4, mem.find(u8, line, "━─────── ~16%") != null);
        if (cols >= 100) try t.expectEqual(4, tier);
        if (cols <= 64) try t.expect(mem.find(u8, line, "hit") == null);
        if (cols == 120 or mem.find(u8, line, "hit") != null) try t.expect(mem.find(u8, line, "hit 75000 · ") != null);
        if (cols >= 110) try t.expect(mem.endsWith(u8, line, "^O bash · ^P log · ^T think"));
    }
    for (tiers) |seen| try t.expect(seen);
    try ui.update(.{ .budget = b.configured(0) });
    try ui.render(a, screen, &editor);
    const unknown = try rowText(a, screen, 7);
    try t.expect(mem.find(u8, unknown, "150.2k/? · Σ 420.0k/18.4k · turn 12 · cost ?") != null);
    for ([_][]const u8{ "%", "━", "─", "cache", "$0" }) |bad| try t.expect(mem.find(u8, unknown, bad) == null);
}

test "footer hit stays visible as wider shortcuts appear" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var ui: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const screen = try testWindow(a, 120, 9);
    const root: m.Budget = .{ .capacity = 100 };
    for ([_]u64{ 0, 5 }, [_][]const u8{ "hit 0* · ", "hit 5 · " }) |cached, label| {
        try ui.update(.{ .budget = root.measured(.{ .input = 43, .cached = cached, .output = 6 }) });
        var visible = false;
        for (1..121) |cols| {
            const w = theme.strip(screen, 0, @intCast(cols));
            try ui.render(a, w, &.{});
            const line = try rowText(a, w, 7);
            const shown = mem.find(u8, line, label) != null;
            try t.expect(!visible or shown);
            visible = shown;
        }
        try t.expect(visible);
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
            const line = try rowText(a, w, 7);
            try t.expectEqual(!stale, mem.find(u8, line, "~43%  43/100") != null);
            try t.expectEqual(!stale, mem.find(u8, line, "hit 0* · ") != null);
            try t.expectEqual(stale, mem.find(u8, line, "edited · file ") != null);
            try t.expect(mem.find(u8, line, "Σ 43/6 · turn 1") != null);
            if (stale) {
                for ([_][]const u8{ "%", "─", "━", "43/100" }) |bad| try t.expect(mem.find(u8, line, bad) == null);
                if (size == 123) try t.expect(mem.find(u8, line, "123 B/8 MiB") != null);
            }
            if (mem.find(u8, line, "file ")) |at| {
                try t.expectEqual(if (size == threshold) ui.palette().warning else ui.palette().subtle, w.readCell(theme.width(line[0..at]), 7).?.style.fg);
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
    try expectRule(w, 8);
    try t.expectEqualStrings("❯ " ++ line, try rowText(a, w, 9));
    try expectRule(w, 10);
    const status = try rowText(a, w, 11);
    const identity_line = try rowText(a, w, 12);
    try t.expect(mem.startsWith(u8, status, "● idle") and mem.endsWith(u8, status, "^T think"));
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
            try ui.footer(a, w, ui.began + elapsed);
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
            try ui.footer(a, w, ui.began + tick);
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
