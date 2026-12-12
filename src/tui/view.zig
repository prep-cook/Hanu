//! Frontend projection only. Runtime events remain authoritative. Rows cache byte offsets;
//! an anchor survives appended blocks and reflow, not just a distance from the live tail.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Doc = @import("render_text.zig");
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
const Kind = enum { user, assistant, thought, bash, banner };
const Phase = enum { ready, running, finished };
const Block = struct {
    kind: Kind,
    doc: Doc = .{},
    id: []const u8 = "",
    cmd: []const u8 = "",
    phase: Phase = .ready,
    expanded: bool = false,
    failed: bool = false,
    archive: ?[]const u8 = null,
    code: ?u8 = null,
    total: u64 = 0,
    ms: u64 = 0,
    since: i64 = 0,
    timeout: u32 = 120,
    staged: bool = false,
    fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
        if (b.archive) |path| a.free(path);
    }
    fn lines(b: *const Block) usize {
        const n = b.doc.rows.items.len;
        return if (b.kind == .bash and n > 0 and b.doc.rows.items[n - 1].start == b.doc.text.items.len) n - 1 else n;
    }
    fn bodyCount(b: *const Block) usize {
        const n = b.lines();
        if (b.kind == .thought and !b.expanded) return 0;
        if (b.doc.text.items.len == 0) return 0;
        if (b.kind == .bash and !b.expanded) {
            return switch (b.phase) {
                .ready => 0,
                .running => @min(n, 10),
                .finished => if (n <= 10 and b.archive == null) n else @min(n, if (b.failed) @as(usize, 12) else 4),
            };
        }
        return n;
    }
    fn height(b: *const Block) usize {
        return 1 + b.bodyCount();
    }
};
const Anchor = struct { block: usize, byte: ?usize };
a: A,
io: Io,
host: []const u8,
model: []const u8,
effort: []const u8,
branch: Bytes = .empty,
mutex: Io.Mutex = .init,
blocks: std.ArrayList(Block) = .empty,
assistant: ?usize = null,
thought: ?usize = null,
running: ?usize = null,
anchor: ?Anchor = null,
shift: i64 = 0,
page_size: usize = 1,
ready: bool = false,
status: std.meta.Tag(m.ProgramStatus) = .idle,
state_record: Bytes = .empty,
cwd: Bytes = .empty,
cwd_dirty: bool = false,
pending: Bytes = .empty,
hint: Bytes = .empty,
retry_reason: Bytes = .empty,
meter: m.MeterSnapshot = .{},
queued: usize = 0,
wire: []const u8 = "offline",
seq: u64 = 0,
began: i64 = 0,
retry_at: i64 = 0,
retry_n: u8 = 0,
retry_max: u8 = 0,
fn now(s: *View) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}
pub fn deinit(s: *View) void {
    s.clearHistory();
    s.blocks.deinit(s.a);
    inline for (.{ "state_record", "branch", "cwd", "pending", "hint", "retry_reason" }) |f| @field(s, f).deinit(s.a);
}
pub fn clearHistory(s: *View) void {
    for (s.blocks.items) |*b| b.free(s.a);
    s.blocks.clearRetainingCapacity();
    s.anchor = null;
    s.shift = 0;
    s.assistant = null;
    s.thought = null;
    s.running = null;
}
fn block(s: *View, k: Kind, text: []const u8, staged: bool) !usize {
    var b: Block = .{ .kind = k, .staged = staged };
    errdefer b.free(s.a);
    try b.doc.append(s.a, text);
    const i = s.blocks.items.len;
    try s.blocks.append(s.a, b);
    return i;
}
pub fn banner(s: *View, text: []const u8) !void {
    _ = try s.block(.banner, text, false);
}
fn findCall(s: *View, id: []const u8) ?usize {
    var i = s.blocks.items.len;
    while (i != 0) {
        i -= 1;
        const b = &s.blocks.items[i];
        if (b.kind == .bash and mem.eql(u8, id, b.id)) return i;
    }
    return null;
}
fn card(s: *View, id: []const u8) !*Block {
    if (s.findCall(id)) |i| return &s.blocks.items[i];
    const i = try s.block(.bash, "", true);
    s.blocks.items[i].id = try s.a.dupe(u8, id);
    return &s.blocks.items[i];
}
fn stream(s: *View, k: Kind, delta: []const u8) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    const i = which.* orelse try s.block(k, "", true);
    which.* = i;
    try s.blocks.items[i].doc.append(s.a, delta);
}
fn final(s: *View, k: Kind, text: []const u8) !void {
    const which = if (k == .thought) &s.thought else &s.assistant;
    const i = which.* orelse try s.block(k, "", false);
    try s.blocks.items[i].doc.replace(s.a, text);
    s.blocks.items[i].staged = false;
    which.* = null;
}
fn rollback(s: *View) void {
    if (s.running) |i| {
        const b = &s.blocks.items[i];
        b.phase = .finished;
        b.failed = true;
        b.ms = @intCast(@max(0, s.now() - b.since));
    }
    while (s.blocks.getLastOrNull()) |b| {
        if (!b.staged) break;
        var removed = s.blocks.pop().?;
        removed.free(s.a);
    }
    s.assistant = null;
    s.thought = null;
    s.running = null;
}
pub fn note(s: *View, text: []const u8) !void {
    try put(s.a, &s.hint, text);
}
pub fn emitStatus(s: *View) !void {
    if (!s.ready) return;
    try s.pending.appendSlice(s.a, s.state_record.items);
}
pub fn update(s: *View, e: rt.Report) !void {
    switch (e) {
        .inspect, .reconciled => {}, // owner-synchronous actions handled by App
        .diagnostic => |text| try s.note(text),
        .status => |st| {
            const prev = s.status;
            s.status = st;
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
            if (st == .@"error" and prev == .working) s.rollback();
            if (st == .idle and prev == .working) {
                s.rollback();
                try s.note("turn cancelled");
            }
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
            _ = try s.block(.user, text, false);
            s.thought = null;
            s.assistant = null;
            try s.note("");
        },
        .text => |delta| try s.stream(.assistant, delta),
        .reasoning => |delta| try s.stream(.thought, delta),
        .reasoning_done => |text| try s.final(.thought, text),
        .answer => |text| try s.final(.assistant, text),
        .rollback => s.rollback(),
        .tool_call => |c| {
            const b = try s.card(c.call_id);
            if (!mem.eql(u8, b.cmd, c.args.command)) {
                const cmd = try s.a.dupe(u8, c.args.command);
                s.a.free(b.cmd);
                b.cmd = cmd;
            }
            b.timeout = c.args.timeout_s;
        },
        .tool_ready => {},
        .tool_started => |id| {
            const b = try s.card(id);
            b.phase = .running;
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
            b.phase = .finished;
            b.staged = false;
            b.failed = result.failed;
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
        .meter => |meter| s.meter = meter,
        .context_edited => try s.banner("── Context edited ──"),
        .connecting => |name| {
            if (s.seq == 0) s.wire = if (mem.eql(u8, name, "ws")) "ws?" else "sse?";
        },
        .link_state => |l| {
            if (s.seq != 0 and (l.seq != s.seq or !mem.eql(u8, l.name, s.wire))) {
                const msg = try s.a.print("── {s} segment #{d} ──", .{ l.name, l.seq });
                defer s.a.free(msg);
                try s.banner(msg);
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
}
pub fn restore(s: *View, r: *rt) !void {
    s.clearHistory();
    try put(s.a, &s.branch, r.session.meta.branch);
    s.wire = "offline";
    s.seq = 0;
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    for (try r.session.tree().lineage(a, r.session.meta.head)) |node| try s.restoreNode(a, node.kind);
    s.meter = r.meter;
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
        .context_edit => try s.update(.context_edited),
        .model_turn => |turn| {
            if (turn.reasoning_summary.len != 0) try s.final(.thought, turn.reasoning_summary);
            const text = if (turn.status == .incomplete) try a.print("[incomplete — not in model context]\n{s}", .{turn.assistant_text}) else turn.assistant_text;
            if (text.len != 0) try s.final(.assistant, text);
            for (turn.tool_calls) |call| try s.update(.{ .tool_call = call });
        },
        .tool_exec => |tool| {
            const data = try withoutMeter(a, tool.head_tail_output);
            try s.update(.{ .tool_summary = .{ .id = tool.call_id, .output = data, .failed = tool.exit_code != 0 or tool.cancelled or tool.timed_out, .code = tool.exit_code, .ms = tool.duration_ms, .bytes = tool.total_bytes, .archive = tool.spill_path } });
        },
    }
}
pub fn visibleBlock(s: *View, k: Kind) ?*Block {
    var i = s.blocks.items.len;
    if (s.anchor) |p| {
        i = @min(p.block, s.blocks.items.len);
        var remaining = s.page_size + 1;
        while (i < s.blocks.items.len and remaining != 0) : (i += 1) {
            remaining -|= s.blocks.items[i].height();
        }
    }
    while (i != 0) {
        i -= 1;
        if (s.blocks.items[i].kind == k) {
            return &s.blocks.items[i];
        }
    }
    return null;
}
pub fn toggle(s: *View, k: Kind) void {
    if (s.visibleBlock(k)) |b| b.expanded = !b.expanded;
}
pub fn scroll(s: *View, step: i64) void {
    s.shift +|= step;
}
pub fn home(s: *View) void {
    s.anchor = .{ .block = 0, .byte = null };
    s.shift = 0;
}
pub fn end(s: *View) void {
    s.anchor = null;
    s.shift = 0;
}
fn atOffset(b: *const Block, off: usize) usize {
    if (b.bodyCount() == 0) return 0;
    var lo = b.lines() - b.bodyCount();
    const start = lo;
    var hi = b.lines();
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (b.doc.rows.items[mid].start <= off) lo = mid + 1 else hi = mid;
    }
    return @max(lo - start, 1);
}
fn top(s: *View, total: usize, height: u16) usize {
    const bottom = total -| height;
    var pos = bottom;
    if (s.anchor) |p| {
        pos = 0;
        for (s.blocks.items, 0..) |*b, i| {
            if (i == p.block) {
                if (p.byte) |o| pos += atOffset(b, o);
                break;
            }
            pos += b.height();
        }
    }
    const offset: usize = @intCast(std.math.clamp(@as(i64, @intCast(pos)) +| s.shift, 0, @as(i64, @intCast(bottom))));
    s.shift = 0;
    if (offset == bottom) {
        s.anchor = null;
    } else {
        var rem = offset;
        for (s.blocks.items, 0..) |*b, i| {
            if (rem < b.height()) {
                s.anchor = .{ .block = i, .byte = if (rem == 0) null else b.doc.rows.items[b.lines() - b.bodyCount() + rem - 1].start };
                break;
            }
            rem -= b.height();
        }
    }
    return offset;
}
fn caption(_: *View, a: A, b: *Block, now_ms: i64) ![]const u8 {
    return switch (b.kind) {
        .user => "┃ you",
        .assistant => "◆ Hanu",
        .thought => try a.print("{s} Thinking · {d} bytes  Ctrl+T", .{ if (b.expanded) @as([]const u8, "▾") else "▸", b.doc.text.items.len }),
        .banner => "─ session ─",
        .bash => blk: {
            const command = mem.sliceTo(b.cmd, '\n');
            const brief = command[0..@min(command.len, 320)];
            const label_ = switch (b.phase) {
                .ready => "ready",
                .running => try a.print("{s} {d}ms / {d}s", .{ spinner(now_ms), @max(0, now_ms - b.since), b.timeout }),
                .finished => try a.print("{s} exit={?d} {d}ms · {d} bytes · {d}/{d} lines", .{ if (b.failed) @as([]const u8, "✗") else "✓", b.code, b.ms, b.total, b.bodyCount(), b.lines() }),
            };
            break :blk try a.print("{s} [{s}] Ctrl+P pager · Ctrl+O  $ {s}", .{ if (b.expanded) @as([]const u8, "▾") else "▸", label_, brief });
        },
    };
}
fn spinner(ms: i64) []const u8 {
    return ([_][]const u8{ "⠋", "⠙", "⠹", "⠸" })[@intCast(@mod(@divFloor(ms, 1000), 4))];
}
pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    if (win.height == 0 or win.width == 0) return;
    win.clear();
    const tick = s.now();
    const full = win.width;
    const header = try a.print(" Hanu │ {s} ({s}) │ {s} · {s}", .{ s.cwd.items, s.branch.items, s.model, s.effort });
    try Doc.label(a, win, 0, header, .{ .bold = true, .fg = .{ .index = 6 } });
    var ed: Doc = .{};
    try ed.replace(a, editor.bytes.items);
    const ew = @max(full -| 2, 1);
    try ed.layout(a, ew);
    const editor_rows: u16 = @intCast(@min(ed.rows.items.len, 4, @max(1, win.height / 3)));
    const footer = win.height - 1;
    const editor_y = footer -| editor_rows;
    const h = editor_y -| 1;
    s.page_size = @max(h -| 1, 1);
    var total: usize = 0;
    for (s.blocks.items) |*b| {
        if (b.kind != .thought or b.expanded) try b.doc.layout(s.a, full);
        total += b.height();
    }
    const first = s.top(total, h);
    var index: usize = 0;
    for (s.blocks.items) |*b| {
        const count = b.height();
        defer index += count;
        if (index + count <= first) continue;
        if (index >= first + h) break;
        const start = first -| index;
        const stop = @min(count, first + h - index);
        for (start..stop) |j| {
            const y: u16 = @intCast(1 + index + j - first);
            if (j == 0) {
                const st: v.Style = .{ .bold = b.kind != .thought, .dim = b.kind == .thought, .fg = .{ .index = if (b.kind == .user) 6 else if (b.failed) 1 else if (b.kind == .bash) 3 else 5 } };
                try Doc.label(a, win, y, try s.caption(a, b, tick), st);
            } else {
                const row = b.doc.rows.items[b.lines() - b.bodyCount() + j - 1];
                b.doc.paint(win, y, row, .{ .dim = b.kind == .thought });
            }
        }
    }
    if (total == 0 and h > 0) try Doc.label(a, win, 1, "Ask a question.  Enter sends · /help · Tab completes", .{ .dim = true });
    var caret_row: usize = 0;
    for (ed.rows.items, 0..) |row, i| {
        if (row.start <= editor.cursor) caret_row = i else break;
    }
    const from = caret_row + 1 -| editor_rows;
    const editor_window = win.child(.{ .x_off = @intCast(@min(2, full)), .y_off = @intCast(editor_y), .width = ew, .height = editor_rows });
    for (ed.rows.items[from..][0..@min(editor_rows, ed.rows.items.len - from)], 0..) |r, i| ed.paint(editor_window, @intCast(i), r, .{});
    try Doc.label(a, win, editor_y, ">", .{ .bold = true, .fg = .{ .index = 6 } });
    // Cursor is measured with the same Unicode cell policy as wrapping, not byte length.
    const line = ed.rows.items[caret_row];
    const cursor = @min(editor.cursor, line.end);
    const col = if (cursor >= line.start and std.unicode.utf8ValidateSlice(ed.text.items[line.start..cursor])) v.gwidth.gwidth(ed.text.items[line.start..cursor], .unicode) else 0;
    win.showCursor(@min(full - 1, 2 +| col), @min(footer, editor_y + @as(u16, @intCast(caret_row - from))));
    const mtr = s.meter;
    const pct = @as(u64, @intCast(@min(100, (@as(u128, mtr.cached) * 100) / @max(1, mtr.input))));
    // Unknown model capacity is not a context percentage. Label the bar as cached input instead.
    const fill: usize = if (mtr.capacity == 0) @intCast(pct * 6 / 100) else @intCast(@min(6, @as(u128, mtr.context) * 6 / mtr.capacity));
    var bar: [6]u8 = @splat('.');
    @memset(bar[0..fill], '#');
    const metrics = if (mtr.capacity == 0) try a.print("ctx {d}/? cache [{s}] {d}%", .{ mtr.context, &bar, pct }) else try a.print("ctx {d}/{d} [{s}] cache {d}%", .{ mtr.context, mtr.capacity, &bar, pct });
    const timer = if (s.retry_at != 0) try a.print("retry {d}/{d} in {d}ms ({s})", .{ s.retry_n, s.retry_max, @max(0, s.retry_at - tick), s.retry_reason.items }) else if (s.hint.items.len != 0) s.hint.items else @tagName(s.status);
    const elapsed = if (s.status == .working) @as(u64, @intCast(@divFloor(@max(0, tick - s.began), 1000))) else mtr.elapsed_s;
    const foot = try a.print("{s} │ {s} │ {s}#{d} │ {s} turn {d} {d}s steer {d}", .{ timer, s.model, s.wire, s.seq, metrics, mtr.turn, elapsed, s.queued });
    try Doc.label(a, win, footer, foot, .{ .reverse = true });
}

test "running Bash tail ten, folded success four, error twelve, short output inline" {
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
    try t.expectEqual(@as(usize, 10), b.bodyCount());
    for ([_]bool{ false, true }) |failed| {
        try ui.update(.{ .tool_summary = .{ .id = "k", .output = lines.items, .code = if (failed) @as(u8, 1) else 0, .failed = failed, .bytes = lines.items.len, .ms = 180 } });
        try b.doc.layout(a, 40);
        try t.expectEqual(if (failed) @as(usize, 12) else 4, b.bodyCount());
        ui.toggle(.bash);
        try t.expectEqual(@as(usize, 30), b.bodyCount());
        ui.toggle(.bash);
    }
    try b.doc.replace(a, "one\ntwo\n");
    try b.doc.layout(a, 40);
    try t.expectEqual(@as(usize, 2), b.bodyCount());
}

test "restore marks incomplete answers even when only reasoning survived" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "draft", .status = .incomplete } });
    try t.expectEqualStrings("[incomplete — not in model context]\ndraft", s.visibleBlock(.assistant).?.doc.text.items);
    try s.restoreNode(a, .{ .model_turn = .{ .reasoning_summary = "thinking", .status = .incomplete } });
    try t.expect(mem.startsWith(u8, s.visibleBlock(.assistant).?.doc.text.items, "[incomplete"));
    try s.restoreNode(a, .{ .model_turn = .{ .assistant_text = "answer" } });
    try t.expectEqualStrings("answer", s.visibleBlock(.assistant).?.doc.text.items);
}

test "restored Bash strips one meter line, retaining output and context rejection" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var s: View = .{ .a = a, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    const output = "before\n[meter printed by Bash]\nafter";
    const receipt = "\n[meter ctx=1/? result=exit:0]";
    const diagnostic = "\n[context edit rejected: InvalidJson]";
    try s.restoreNode(a, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0, .head_tail_output = output ++ receipt ++ diagnostic } });
    try t.expectEqualStrings(output ++ diagnostic, s.visibleBlock(.bash).?.doc.text.items);
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ receipt));
}
