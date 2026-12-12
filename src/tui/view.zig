//! Frontend projection only. Runtime events remain authoritative. Rows cache byte offsets;
//! an anchor survives appended blocks and reflow, not just a distance from the live tail.
const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const Doc = @import("render_text.zig");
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
const Kind = enum { user, assistant, thought, bash, banner, divider, image };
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
    incomplete: bool = false,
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
        const n = b.lines();
        if ((b.kind == .thought and !b.expanded) or b.kind == .divider) return 0;
        if (b.kind == .bash and !b.expanded) {
            return switch (b.phase) {
                .ready => 0,
                .running => @min(n, 10),
                .finished => if (n <= 8 and b.archive == null) n else @min(n, if (b.failed) @as(usize, 8) else 3),
            };
        }
        return n;
    }
    fn header(b: *const Block) usize {
        return switch (b.kind) {
            .assistant, .bash, .thought, .divider => 1,
            else => 0,
        };
    }
    fn folded(b: *const Block) bool {
        return b.kind == .bash and b.phase == .finished and (b.archive != null or b.lines() > b.bodyCount());
    }
    // Include a gap after each block; the transcript drops the very last gap.
    fn height(b: *const Block) usize {
        return b.header() + b.bodyCount() + @as(usize, @intFromBool(b.folded())) + 1;
    }
    fn layout(b: *Block, s: *View, width: u16) !void {
        const cols = switch (b.kind) {
            .user => @min(width, 116) -| 2,
            .bash => width -| 4,
            .thought => if (b.expanded) @min(width, 116) -| 4 else return,
            .divider => return,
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
theme_name: theme.Name = .main,
home_dir: []const u8 = "",
graphics: ?*media.Graphics = null,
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
pub fn palette(s: *const View) *const theme.Palette {
    return theme.palette(s.theme_name);
}
fn now(s: *View) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}
pub fn deinit(s: *View) void {
    s.clearHistory();
    if (s.graphics) |g| g.drain(s.a);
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
pub fn banner(s: *View, text: []const u8) !void {
    _ = try s.block(.banner, text, false);
}
pub fn previewImage(s: *View, path: []const u8) !void {
    _ = try s.block(.image, path, false);
    s.end();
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
    var i = s.blocks.items.len;
    while (i > 0) {
        i -= 1;
        const b = &s.blocks.items[i];
        if (b.kind == .image or b.kind == .banner) continue;
        if (!b.staged) break;
        var removed = s.blocks.orderedRemove(i);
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
        .context_edited => _ = try s.block(.divider, "context edited", false),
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
            if (turn.assistant_text.len != 0 or turn.status == .incomplete) {
                try s.final(.assistant, turn.assistant_text);
                s.blocks.items[s.blocks.items.len - 1].incomplete = turn.status == .incomplete;
            }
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
        if (i < s.blocks.items.len) remaining += atOffset(&s.blocks.items[i], p);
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
fn atOffset(b: *const Block, p: Anchor) usize {
    const count = b.bodyCount();
    const off = p.byte orelse return @min(p.subrow, b.height() - 1);
    if (count == 0) return 0;
    const rows = b.doc.rows.items[b.lines() - count ..][0..count];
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
    const rows = b.doc.rows.items[b.lines() - count ..][0..count];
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
                pos += atOffset(b, p);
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
                s.anchor = rowAnchor(b, i, rem);
                break;
            }
            rem -= b.height();
        }
    }
    return offset;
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
fn bashHeader(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block, tick: i64) !void {
    const done = b.phase == .finished;
    const glyph: []const u8 = if (!done) spinner(tick) else if (b.failed) "✗" else "✓";
    _ = pal.write(w, y, 0, if (b.expanded) "▾" else "▸", .{ .fg = pal.muted });
    _ = pal.write(w, y, 2, glyph, .{ .fg = if (!done) pal.gold else if (b.failed) pal.love else pal.sage });
    const stat = switch (b.phase) {
        .ready => "ready",
        .running => try a.print("{d}ms / {d}s", .{ @max(0, tick - b.since), b.timeout }),
        .finished => try a.print("{d}ms · {s} · {d}L{s}", .{ b.ms, try bytes(a, b.total), b.lines(), if (b.archive != null) " · log" else "" }),
    };
    const exit = if (b.code != null and b.code.? != 0) try a.print("exit={d}", .{b.code.?}) else "";
    var right = w.width;
    if (right >= theme.width(stat) + theme.width(exit) + 15) {
        right -= theme.width(stat);
        _ = pal.write(w, y, right, stat, .{ .fg = pal.muted });
        right -= 2;
    }
    if (exit.len > 0 and right >= theme.width(exit) + 6) {
        right -= theme.width(exit);
        _ = pal.write(w, y, right, exit, .{ .fg = pal.love });
        right -= 1;
    }
    const brief = mem.sliceTo(b.cmd[0..@min(b.cmd.len, 1024)], '\n');
    const command = try Doc.single(a, brief);
    _ = pal.write(theme.strip(w, 0, right), y, 4, try a.print("$ {s}{s}", .{ command, if (brief.len < b.cmd.len) "…" else "" }), .{ .fg = pal.text });
}
fn caption(a: A, pal: *const theme.Palette, w: v.Window, y: u16, b: *const Block, tick: i64) !void {
    switch (b.kind) {
        .assistant => {
            _ = pal.write(w, y, 0, "◆ Hanu", .{ .fg = pal.iris, .bold = true });
            if (b.incomplete) _ = pal.write(w, y, 8, " incomplete · not in context ", .{ .fg = pal.gold, .bg = pal.overlay });
        },
        .thought => {
            const label = try a.print("{s} Thought · {s}", .{ if (b.expanded) @as([]const u8, "▾") else "▸", try bytes(a, b.doc.text.items.len) });
            _ = pal.write(w, y, 0, label, .{ .fg = pal.muted, .bg = pal.surface });
        },
        .divider => {
            const msg = try a.print(" {s} ", .{b.doc.text.items});
            pal.rule(w, y, pal.highlight_med);
            _ = pal.write(w, y, (w.width -| theme.width(msg)) / 2, msg, .{ .fg = pal.muted });
        },
        .bash => try bashHeader(a, pal, w, y, b, tick),
        else => unreachable,
    }
}
fn blockRow(a: A, pal: *const theme.Palette, win: v.Window, y: u16, b: *const Block, j: usize, tick: i64) !void {
    if (j < b.header()) return caption(a, pal, win, y, b, tick);
    if (j + 1 == b.height()) return; // breathing room
    const index = j - b.header();
    const count = b.bodyCount();
    if (index == count) {
        const more = b.lines() - count;
        const what = if (more != 0) try a.print("{d} more lines", .{more}) else "full log archived";
        const tail = try a.print("  ╰ … {s} ({s}^P log)", .{ what, if (more != 0) "^O expand · " else "" });
        _ = pal.write(win, y, 0, tail, .{ .fg = pal.muted });
        return;
    }
    const row = b.doc.rows.items[b.lines() - count + index];
    const narrow = theme.strip(win, 0, @min(win.width, 116));
    switch (b.kind) {
        .user => {
            pal.bar(narrow, y, pal.surface);
            _ = pal.write(narrow, y, 0, "┃", .{ .fg = pal.foam, .bg = pal.surface });
            b.doc.paint(pal, theme.strip(narrow, 2, narrow.width), y, row, .{ .fg = pal.text, .bg = pal.surface });
        },
        .bash, .thought => {
            const thought = b.kind == .thought;
            const w = if (thought) narrow else win;
            _ = pal.write(w, y, 2, "│", .{ .fg = if (b.failed) pal.love else pal.highlight_med });
            b.doc.paint(pal, theme.strip(w, 4, w.width), y, row, .{ .fg = if (thought) pal.subtle else if (b.expanded) pal.text else pal.muted, .italic = thought });
        },
        else => b.doc.paint(pal, win, y, row, .{ .fg = pal.subtle }),
    }
}
fn shortCwd(s: *View, a: A) ![]const u8 {
    const cwd = try Doc.single(a, s.cwd.items);
    const dir = mem.trimEnd(u8, s.home_dir, "/");
    if (dir.len > 0 and mem.startsWith(u8, cwd, dir) and (cwd.len == dir.len or cwd[dir.len] == '/')) return a.print("~{s}", .{cwd[dir.len..]});
    return cwd;
}
fn header(s: *View, a: A, w: v.Window, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    pal.bar(w, 0, pal.surface);
    pal.rule(w, 1, pal.highlight_med);
    const left = pal.write(w, 0, 1, "◆ Hanu", .{ .fg = pal.iris, .bold = true, .bg = pal.surface }) +| 2;
    const effort = try Doc.single(a, s.effort);
    var right = w.width -| 1;
    const size = theme.width(model) +| 3 +| theme.width(effort);
    if (right > left +| size +| 6) {
        right -= size;
        var x = pal.write(w, 0, right, model, .{ .fg = pal.rose, .bg = pal.surface });
        x = pal.write(w, 0, x, " · ", .{ .fg = pal.muted, .bg = pal.surface });
        _ = pal.write(w, 0, x, effort, .{ .fg = pal.gold, .bg = pal.surface });
        right -= 2;
    }
    const branch = try a.print("({s})", .{try Doc.single(a, s.branch.items)});
    const stop = right -| (theme.width(branch) +| 1);
    const x = pal.write(theme.strip(w, 0, stop), 0, left, cwd, .{ .fg = pal.text, .bg = pal.surface });
    _ = pal.write(theme.strip(w, 0, right), 0, x +| 1, branch, .{ .fg = pal.foam, .bg = pal.surface });
}
fn welcome(a: A, pal: *const theme.Palette, w: v.Window, cwd: []const u8, model: []const u8) !void {
    const y: u16 = if (w.height > 5) 1 else 0;
    _ = pal.write(w, y, 2, "◆ Hanu", .{ .fg = pal.iris, .bold = true });
    _ = pal.write(w, y + 1, 2, try a.print("{s} · {s}", .{ model, cwd }), .{ .fg = pal.subtle });
    _ = pal.write(w, y + 3, 2, "Ask a question.", .{ .fg = pal.text });
    _ = pal.write(w, y + 4, 2, "Enter send · Alt+Enter newline · /help · Tab complete · ^O bash · ^P log", .{ .fg = pal.muted });
}
fn transcript(s: *View, a: A, w: v.Window, tick: i64, cwd: []const u8, model: []const u8) !void {
    const pal = s.palette();
    s.page_size = @max(w.height -| 1, 1);
    var total: usize = 0;
    for (s.blocks.items) |*b| {
        try b.layout(s, w.width);
        total += b.height();
    }
    total -|= 1;
    const first = s.top(total, w.height);
    if (total == 0) return welcome(a, pal, w, cwd, model);
    var index: usize = 0;
    for (s.blocks.items) |*b| {
        const count = b.height();
        defer index += count;
        if (index + count <= first) continue;
        if (index >= first + w.height) break;
        const start = first -| index;
        const stop = @min(count, first + w.height - index);
        for (start..stop) |j| try blockRow(a, pal, w, @intCast(index + j - first), b, j, tick);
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
    const bottom = w.height -| 2;
    const y = bottom -| rows;
    const busy = s.status == .working;
    const accent = if (busy) pal.gold else pal.foam;
    if (y != 0) pal.rule(w, y - 1, accent);
    pal.rule(w, bottom, pal.highlight_med);
    var caret: usize = 0;
    for (ed.rows.items, 0..) |row, i| {
        if (row.start <= editor.cursor) caret = i else break;
    }
    const from = caret + 1 -| rows;
    const input = theme.strip(w, prompt, ew);
    for (ed.rows.items[from..][0..@min(rows, ed.rows.items.len - from)], 0..) |r, i| {
        const line_y = y + @as(u16, @intCast(i));
        pal.bar(w, line_y, pal.surface);
        ed.paint(pal, input, line_y, r, .{ .fg = pal.text, .bg = pal.surface });
    }
    if (prompt > 0) _ = pal.write(w, y, 0, if (busy) "↳" else "❯", .{ .fg = accent, .bg = pal.surface, .bold = true });
    if (editor.bytes.items.len == 0) _ = pal.write(input, y, 0, if (busy) "Steer this turn…" else "Ask a question…  /help · Tab", .{ .fg = pal.muted, .bg = pal.surface });
    const line = ed.rows.items[caret];
    const cursor = @min(editor.cursor, line.end);
    const col = if (cursor >= line.start and std.unicode.utf8ValidateSlice(ed.text.items[line.start..cursor])) theme.width(ed.text.items[line.start..cursor]) else 0;
    w.showCursor(@min(w.width - 1, prompt +| col), @min(w.height - 1, y + @as(u16, @intCast(caret - from))));
    return y -| 1;
}
fn footer(s: *View, a: A, w: v.Window, tick: i64) !void {
    const pal = s.palette();
    const y = w.height - 1;
    pal.bar(w, y, pal.surface);
    const hint = try Doc.single(a, s.hint.items);
    var accent = pal.foam;
    const state: []const u8 = if (s.retry_at != 0 and hint.len == 0) blk: {
        accent = pal.gold;
        break :blk try a.print("◐ retry {d}/{d} in {d}ms ({s})", .{ s.retry_n, s.retry_max, @max(0, s.retry_at - tick), try Doc.single(a, s.retry_reason.items) });
    } else if (s.status == .@"error" or s.status == .blocked) blk: {
        accent = pal.love;
        break :blk try a.print("▲ {s} {s}", .{ @tagName(s.status), hint });
    } else if (hint.len > 0) blk: {
        accent = pal.rose;
        break :blk hint;
    } else switch (s.status) {
        .working => blk: {
            accent = pal.gold;
            break :blk try a.print("◐ working {d}s", .{@divFloor(@max(0, tick - s.began), 1000)});
        },
        .done => blk: {
            accent = pal.sage;
            break :blk "● done";
        },
        else => "● idle",
    };
    var left = pal.write(w, y, 1, state, .{ .fg = accent, .bg = pal.surface });
    const wire = if (s.seq == 0) s.wire else try a.print("{s}#{d}", .{ s.wire, s.seq });
    const color = if (mem.startsWith(u8, wire, "ws")) pal.pine else if (mem.startsWith(u8, wire, "sse")) pal.gold else pal.muted;
    if (w.width -| left >= theme.width(wire) + 3) left = pal.write(w, y, left + 2, wire, .{ .fg = color, .bg = pal.overlay });
    left +|= 2;
    var right = w.width - 1;
    const quiet: v.Style = .{ .fg = pal.subtle, .bg = pal.surface };
    if (s.queued > 0) {
        const steer = try a.print("steer {d}", .{s.queued});
        if (right -| left >= theme.width(steer)) {
            right -= theme.width(steer);
            _ = pal.write(w, y, right, steer, .{ .fg = pal.gold, .bg = pal.surface });
            right -|= 2;
        }
    }
    const mtr = s.meter;
    const turn = try a.print("turn {d}", .{mtr.turn});
    const metrics = try a.print("ctx {s}/{s} · {s}", .{ try tokens(a, mtr.context), if (mtr.capacity == 0) "?" else try tokens(a, mtr.capacity), turn });
    const bar_len = 8;
    const cache = mtr.capacity == 0;
    const used = if (cache) mtr.cached else mtr.context;
    const limit = if (cache) mtr.input else mtr.capacity;
    const pct: u16 = @intCast(@min(100, @as(u128, used) * 100 / @max(1, limit)));
    const percent = try a.print(" {d}%{s}  ", .{ pct, if (cache) " cache" else "" });
    const meter_width = theme.width(metrics) + bar_len + theme.width(percent);
    const room = right -| left;
    for ([_][]const u8{ "^O bash · ^P log · ^T think", "^O bash · ^P log", "^P log" }, 0..) |keys, i| {
        if (room < theme.width(keys) + 2 + (if (i == 2) theme.width(turn) else if (i == 1) theme.width(metrics) else meter_width)) continue;
        right -= theme.width(keys);
        _ = pal.write(w, y, right, keys, .{ .fg = pal.muted, .bg = pal.surface });
        right -= 2;
        break;
    }
    const avail = right -| left;
    const text = if (avail >= theme.width(metrics)) metrics else turn;
    if (avail < theme.width(text)) return;
    const size = if (avail >= meter_width) meter_width else theme.width(text);
    var x = std.math.clamp((w.width - size) / 2, left, right - size);
    if (avail >= meter_width) {
        const fill = (pct * bar_len + 50) / 100;
        pal.fill(w, y, x, x + fill, "━", .{ .fg = pal.iris, .bg = pal.surface });
        pal.fill(w, y, x + fill, x + bar_len, "─", .{ .fg = pal.highlight_med, .bg = pal.surface });
        x = pal.write(w, y, x + bar_len, percent, quiet);
    }
    _ = pal.write(w, y, x, text, quiet);
}
pub fn render(s: *View, a: A, win: v.Window, editor: *const Editor) !void {
    if (win.height == 0 or win.width == 0) return;
    s.palette().canvas(win);
    const tick = s.now();
    const cwd = try s.shortCwd(a);
    const model = try Doc.single(a, s.model);
    try s.header(a, win, cwd, model);
    const top_rule = try s.composer(a, win, editor);
    const pad: u16 = if (win.width < 32) 0 else 2;
    const body = win.child(.{ .x_off = pad, .y_off = 2, .width = @min(win.width - 2 * pad, 144), .height = top_rule -| 2 });
    try s.transcript(a, body, tick, cwd, model);
    try s.footer(a, win, tick);
}

test "running Bash tail ten, folded success three, error eight, short output inline" {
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
        try t.expectEqual(if (failed) @as(usize, 8) else 3, b.bodyCount());
        ui.toggle(.bash);
        try t.expectEqual(@as(usize, 30), b.bodyCount());
        ui.toggle(.bash);
    }
    try b.doc.replace(a, "one\ntwo\n");
    try b.doc.layout(a, 40);
    try t.expectEqual(@as(usize, 2), b.bodyCount());
    try b.doc.replace(a, "");
    try b.doc.layout(a, 40);
    try t.expect(b.lines() == 0 and !b.folded());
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
    const output = "before\n[meter printed by Bash]\nafter";
    const receipt = "\n[meter ctx=1/? result=exit:0]";
    const diagnostic = "\n[context edit rejected: InvalidJson]";
    try s.restoreNode(a, .{ .tool_exec = .{ .call_id = "x", .exit_code = 0, .head_tail_output = output ++ receipt ++ diagnostic } });
    try t.expectEqualStrings(output ++ diagnostic, s.visibleBlock(.bash).?.doc.text.items);
    try t.expectEqualStrings(output, try withoutMeter(a, output ++ receipt));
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
    const cases = [_]struct { theme.Name, RGB, RGB }{
        .{ .main, .{ 0x19, 0x17, 0x24 }, .{ 0xe0, 0xde, 0xf4 } },
        .{ .moon, .{ 0x23, 0x21, 0x36 }, .{ 0xe0, 0xde, 0xf4 } },
        .{ .dawn, .{ 0xfa, 0xf4, 0xed }, .{ 0x57, 0x52, 0x79 } },
    };
    for (cases) |case| {
        const name, const bg, const fg = case;
        s.theme_name = name;
        try s.render(a, win, &.{});
        const pal = s.palette();
        try t.expectEqualStrings("T", win.readCell(2, 3).?.char.grapheme);
        for ([_]u16{ 0, 2, 63 }) |x| {
            const style = win.readCell(x, 3).?.style;
            try t.expectEqual(bg, style.bg.rgb);
            try t.expectEqual(fg, style.fg.rgb);
        }
        try t.expectEqual(pal.overlay, win.readCell(7, 3).?.style.bg);
        try t.expectEqual(pal.rose, win.readCell(7, 3).?.style.fg);
        try t.expectEqual(pal.diff_add_bg, win.readCell(4, 5).?.style.bg);
        try t.expectEqual(pal.diff_del_bg, win.readCell(4, 6).?.style.bg);
        try t.expectEqual(pal.surface, win.readCell(0, 0).?.style.bg);
        try t.expectEqual(pal.surface, win.readCell(0, 15).?.style.bg);
        for (vx.screen.buf) |cell| try t.expect(cell.style.bg == .rgb and cell.style.fg == .rgb);
    }
}
