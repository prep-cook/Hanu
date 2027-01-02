//! One cell layout for the transcript. Each block is a cell: a fixed list of
//! rows at a given width, painted the same way wherever it is shown.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const Doc = @import("render_text.zig");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const Hit = @import("hit.zig");
const i18n = @import("i18n.zig");
const A = std.mem.Allocator;
const mem = std.mem;

const Bytes = std.ArrayList(u8);

pub const Bash = @import("bash_cell.zig").Bash(@This());
const changes = @import("turn_files.zig");
const Diff = changes.Diff(@This());
pub const Files = changes.Files;

pub const Kind = enum { header, user, assistant, thought, bash, divider, image, effects, interruption, background, summary, stop, exported };

/// How a `/bg cancel` or an interruption left a background task.
pub const Stop = enum { stopped, cancel_failed, already_finished };

/// A Bash call's place in a run of calls that `foldGroups` collapses to one
/// line. `none` is a cell of its own.
pub const Group = struct {
    role: enum { none, head, member, hidden } = .none,
    /// The group's last block: its rows end with the gap.
    last: bool = false,
    /// Indices into the current paint context, never a slice into a growable array.
    start: usize = 0,
    len: usize = 0,
    calls: usize = 0,
    failed: usize = 0,
    /// The closed line's dot: a cancel or an incomplete log is not green.
    dot: kit.Status = .done,
    /// Until text or the turn's end flushes it; an open group never commits.
    /// A single call at the end of a working turn is held the same way.
    open: bool = false,
    /// Block index of the command shown under the open group head.
    hint: ?usize = null,
    /// Its calls show in full under the group line.
    expanded: bool = false,
};

pub const Issue = enum {
    nonzero,
    timed_out,
    cancelled,
    no_exit,
    unknown,
    incomplete,
};

pub const Block = struct {
    kind: Kind,
    first_row: usize = 0,
    original_user: ?[]const u8 = null,
    /// The images sent with a user message, by type and size.
    images: []m.Image = &.{},
    ordinal: usize = 0,
    turn: usize = 0,
    serial: usize = 0, // stable across reordering and reuse of advisory IDs
    base: []const u8 = "",
    logical_lines: usize = 0,
    preview: Bytes = .empty,
    preview_cols: ?u16 = null,
    doc: Doc = .{},
    id: []const u8 = "",
    cmd: []const u8 = "",
    /// The user ran it with `!`; `unsent` until a message carries its output.
    typed: ?enum { unsent, sent } = null,
    /// The call's `description`, its title instead of `Bash(cmd)` when set.
    description: []const u8 = "",
    /// The command under a described title, filled when first shown.
    cmd_doc: Doc = .{},
    group: Group = .{},
    /// The reader opened this group or settlement in fullscreen chat.
    opened: bool = false,
    /// Ends its group: the turn that ran it has ended.
    sealed: bool = false,
    /// Complete turn-file count on the turn's last call only.
    edited: usize = 0,
    stop: Stop = .stopped,
    state: m.CallState = .queued,
    ready: bool = false,
    log_incomplete: bool = false,
    archive: ?[]const u8 = null,
    /// A background result's archive facts: saved and observed bytes, cut, I/O failure.
    bg: ?m.task.Progress = null,
    code: ?u8 = null,
    total: u64 = 0,
    ms: u64 = 0,
    since: i64 = 0,
    timeout: u32 = 120,
    staged: bool = false,
    incomplete: ?m.StopReason = null,
    edit_warning: bool = false,
    /// An effects cell that shows a log line, painted by its level.
    level: ?std.log.Level = null,
    // Queued calls past the first two fold into one `+N queued` row on the
    // first hidden one (`more`); the rest take no rows.
    hidden: bool = false,
    more: usize = 0,
    dropped: bool = false, // an unpublished block a reconcile discarded
    /// A turn's changed files: a summary cell that follows the turn summary.
    files: ?Files = null,
    width: u16 = 0, // of the last layout
    // Measured identity of the last published row range, not a second layout.
    published: struct { height: usize = 0, metrics: Metrics = .{} } = .{},

    pub fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        b.cmd_doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
        a.free(b.description);
        a.free(b.base);
        if (b.original_user) |text| a.free(text);
        a.free(b.images);
        b.preview.deinit(a);
        if (b.archive) |path| a.free(path);
        if (b.files) |*f| f.deinit(a);
    }

    pub fn lines(b: *const Block) usize {
        return docLines(&b.doc);
    }

    pub fn elapsed(b: *const Block, tick: i64) u64 {
        return if (b.state == .running) @intCast(@max(0, tick - b.since)) else b.ms;
    }

    pub fn badge(b: *const Block, a: A, lang: m.Language) ![]const u8 {
        const words = &i18n.of(lang).chat;
        return switch (b.state) {
            .queued => words.badges[0],
            .not_started => words.badges[1],
            .unknown => words.badges[2],
            .running => words.badges[3],
            .handed_to_background => words.badges[4],
            .cancelled => words.badges[5],
            .timed_out => words.badges[6],
            .failed => if (b.code) |code| try a.print("{s} {d}", .{ i18n.of(lang).viewer.exit, code }) else words.badges[8],
            .ok => words.badges[7],
        };
    }

    pub fn issue(b: *const Block) ?Issue {
        return switch (b.state) {
            .failed => if (b.code == null) .no_exit else .nonzero,
            .timed_out => .timed_out,
            .cancelled => .cancelled,
            .unknown => .unknown,
            .running, .queued, .not_started, .ok, .handed_to_background => null,
        };
    }

    pub fn hard(b: *const Block) bool {
        return b.log_incomplete or (b.issue() orelse return false) != .nonzero;
    }

    pub fn exceptional(b: *const Block) bool {
        return b.state != .queued and b.state != .not_started and (b.hard() or b.state == .failed);
    }

    pub fn accent(b: *const Block, pal: *const theme.Palette) v.Color {
        if (b.hard()) return pal.@"error";
        return switch (b.state) {
            .running, .failed => pal.warning,
            .ok => pal.success,
            else => pal.muted,
        };
    }

    /// The /logs facts: duration, size, line count and the notes on its
    /// log; null before the call starts.
    pub fn facts(b: *const Block, a: A, tick: i64, words: *const i18n.Strings.Chat) !?[4][]const u8 {
        if (b.state == .not_started or b.state == .queued) return null;
        const note: []const u8 = if (b.archive == null)
            if (b.log_incomplete) words.incomplete_output else ""
        else if (b.log_incomplete) try a.print("[log] · {s}", .{words.incomplete_output}) else "[log]";
        return .{ try secs(a, b.elapsed(tick)), try bytes(a, b.total), try a.print("{d}L", .{b.logical_lines}), note };
    }

    /// What a /logs row too narrow for its facts keeps in `available` columns.
    pub fn shortFacts(b: *const Block, available: u16) []const u8 {
        if (b.state == .not_started or b.state == .queued) return "";
        if (b.log_incomplete) return if (available >= 10) "incomplete" else if (available >= 1) "!" else "";
        return if (b.archive != null and available >= 5) "[log]" else "";
    }

    /// Exited non-zero or without an exit code, timed out, or has an unknown outcome.
    pub fn failure(b: *const Block) bool {
        return switch (b.state) {
            .failed, .timed_out, .unknown => true,
            else => false,
        };
    }

    /// The host refused this call, so no command ran.
    pub fn invalid(b: *const Block) bool {
        return b.state == .failed and b.code == null and b.cmd.len == 0 and mem.startsWith(u8, b.doc.text.items, m.ToolExec.invalid_call);
    }

    pub fn finished(b: *const Block) bool {
        return switch (b.state) {
            .queued, .not_started, .running => false,
            else => true,
        };
    }
};

/// Document rows, without the empty row after a final newline.
pub fn docLines(d: *const Doc) usize {
    if (d.text.items.len == 0) return 0;
    const n = d.rows.items.len;
    return if (n > 0 and mem.endsWith(u8, d.text.items, "\n") and d.rows.items[n - 1].start == d.text.items.len) n - 1 else n;
}

/// Where a cell is shown. `expanded` (the Ctrl+O view) never folds output.
pub const Surface = enum { chat, transcript, progress };
pub const Fold = enum { committed, live, expanded };

pub const Ctx = struct {
    blocks: []const Block = &.{},
    gpa: A, // owns documents and command previews
    a: A, // frame allocator; labels live until the frame is rendered
    pal: *const theme.Palette,
    links: ?Doc.Links = null,
    tick: i64 = 0,
    fold: Fold = .committed,
    /// Fullscreen chat, where Ctrl+O only opens groups.
    full: bool = false,
    /// Where it records its controls, each with the serial of the cell being painted.
    hits: ?*Hit.Map = null,
    /// Fullscreen chat, the only place whose cards can be sharp.
    sharp: ?@import("previews.zig").Painter = null,
    paths: ?*Hit.Map = null,
    serial: usize = 0,
    surface: Surface = .chat,
    thinking: bool = true, // the viewer's Ctrl+T
    home: []const u8 = "",
    head: Head = .{},
    lang: m.Language = .en,
};

/// What the session header shows.
pub const Head = struct {
    role: m.Role = .agent,
    version: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    cwd: []const u8 = "",
    branch: []const u8 = "",
};

pub fn bytes(a: A, n: u64) ![]const u8 {
    return formatBytes(a, n, .compact);
}

/// Archive limits must not round to a different byte count.
pub fn exactBytes(a: A, n: u64) ![]const u8 {
    return formatBytes(a, n, .exact);
}

fn formatBytes(a: A, n: u64, comptime style: enum { compact, exact }) ![]const u8 {
    inline for (.{ "GiB", "MiB", "KiB" }, .{ 1 << 30, 1 << 20, 1 << 10 }) |unit, scale| {
        if (n >= scale) switch (style) {
            .exact => if (n % scale == 0) return a.print("{d} " ++ unit, .{n / scale}),
            .compact => if (scale <= 1 << 20) return a.print("{d:.1} " ++ unit, .{@as(f64, @floatFromInt(n)) / scale}),
        };
    }
    return a.print("{d} B", .{n});
}

pub fn tokens(a: A, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    if (n % 1000 == 0) return a.print("{d}k", .{n / 1000});
    return a.print("{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000});
}

pub fn duration(a: A, ms: u64) ![]const u8 {
    const seconds = ms / 1000;
    if (seconds < 60) return a.print("{d}s", .{seconds});
    if (seconds < 3600) return a.print("{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 });
    return a.print("{d}h{d:0>2}m", .{ seconds / 3600, seconds / 60 % 60 });
}

/// Tenths below a minute: a 0.4 s command is not "0s".
pub fn secs(a: A, ms: u64) ![]const u8 {
    if (ms >= 60_000) return duration(a, ms);
    return a.print("{d}.{d}s", .{ ms / 1000, ms / 100 % 10 });
}

// Bash geometry: the status dot at 0, `Bash(` at 2, the `⎿` elbow at 2 and output at 5.
pub const elbow_x = 2;
pub const body_x = 5;
pub const ok_lines = 5;
pub const Label = struct { text: []const u8, style: v.Style, hint: ?Hint = null };

/// A key hint after a cell's text. `group` names the group's head call.
pub const Hint = union(enum) { fold, logs, thinking, group: *const Block };

/// Output rows below a Bash header. Rows are document rows: the first `head`,
/// then the fold line, then the last `tail` and a note. A label takes the elbow row.
pub const Body = struct {
    /// Which call a label speaks of, before it on the label row.
    step: ?Label = null,
    label: ?Label = null,
    head: usize = 0,
    fold: ?Label = null,
    tail: usize = 0,
    note: ?Label = null,
    text: v.Style = .{},
    elbow: bool = true,
    /// Rows take their style from the diff sign that starts their line.
    diff: bool = false,

    pub fn count(p: Body) usize {
        return @intFromBool(p.label != null) + p.head + @intFromBool(p.fold != null) + p.tail + @intFromBool(p.note != null);
    }
};

/// Paint row `k` of a body: the elbow, a label, the first `head` document
/// rows, the fold line, then the last `tail`.
pub fn paintBody(c: Ctx, w: v.Window, y: u16, d: *const Doc, p: Body, row: usize) void {
    const pal = c.pal;
    var k = row;
    if (k == 0 and p.elbow) _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
    const out = theme.strip(w, body_x, w.width);
    if (p.label) |label| {
        if (k == 0) {
            var x: u16 = 0;
            if (p.step) |step| x = kit.separator(pal, out, y, pal.write(out, y, 0, step.text, step.style), .default);
            x = pal.write(out, y, x, label.text, label.style);
            if (label.hint) |hint| _ = action(c, out, y, x, hint);
            return;
        }
        k -= 1;
    }
    if (k < p.head) return docRow(c, out, y, d, p, k);
    k -= p.head;
    if (p.fold) |fold| {
        if (k == 0) {
            const x = pal.write(out, y, 0, fold.text, fold.style);
            if (fold.hint) |hint| _ = action(c, out, y, x, hint);
            return;
        }
        k -= 1;
    }
    if (k == p.tail) {
        _ = pal.write(out, y, 0, p.note.?.text, p.note.?.style);
        return;
    }
    docRow(c, out, y, d, p, docLines(d) - p.tail + k);
}

fn docRow(c: Ctx, out: v.Window, y: u16, d: *const Doc, p: Body, i: usize) void {
    const row = d.rows.items[i];
    if (!p.diff) return d.paint(c.pal, out, y, row, p.text, c.links);
    const style = diffStyle(c.pal, d.text.items, row.start);
    if (style.bg != .default) c.pal.bar(out, y, style.bg);
    d.paint(c.pal, out, y, row, style, null);
}

/// The style of a hunk row from the first byte of its logical line: a
/// wrapped row continues the line it wraps.
fn diffStyle(pal: *const theme.Palette, text: []const u8, start: usize) v.Style {
    const at = if (mem.findScalarLast(u8, text[0..start], '\n')) |i| i + 1 else 0;
    return switch (if (at < text.len) text[at] else 0) {
        '@' => .{ .fg = pal.focus, .bold = true },
        '+' => .{ .fg = pal.success, .bg = pal.diff_add_bg },
        '-' => .{ .fg = pal.@"error", .bg = pal.diff_del_bg },
        else => .{ .fg = pal.subtle },
    };
}

/// The selectable text of body row `k`, joining soft wraps only with the
/// document row painted just above.
pub fn selectBody(d: *const Doc, p: Body, row_: usize, width: u16) ?Selection.Row {
    var k = row_;
    if (k >= p.count()) return null;
    if (p.label != null) {
        if (k == 0) return null;
        k -= 1;
    }
    var row = k;
    var joined = k != 0;
    if (k >= p.head) {
        k -= p.head;
        if (p.fold != null) {
            if (k == 0) return null;
            k -= 1;
        }
        if (k == p.tail) return null;
        row = docLines(d) - p.tail + k;
        joined = k != 0 or (p.fold == null and p.head + p.tail == docLines(d));
    }
    var content = Selection.Row.fromDoc(d, row) orelse return null;
    if (!joined) {
        content.join = null;
        content.skipped = &.{};
    }
    content.x = body_x;
    content.limit = width;
    return if (content.x < content.limit) content else null;
}

/// A cell action is separate from the label: never clip it or wrap the row.
pub fn action(c: Ctx, w: v.Window, y: u16, x: u16, hint: Hint) u16 {
    const words = i18n.of(c.lang);
    const key: []const u8, const cp: u21 = switch (hint) {
        .group => |head| .{ if (head.opened) words.activity.collapse else words.activity.expand, 'o' },
        .fold => if (c.full) .{ words.activity.transcript, 'f' } else .{ words.activity.expand, 'o' },
        .logs => .{ words.viewer.logs, 'p' },
        .thinking => .{ words.chat.show, 't' },
    };
    if (c.surface == .progress or w.width -| x < theme.width(key) + 3) return x;
    const start = kit.dim(c.pal, w, y, x, " (");
    const end = kit.dim(c.pal, w, y, start, key);
    if (c.hits) |hits| hits.add(w, y, start, end, .{ .codepoint = cp, .mods = .{ .ctrl = true } }, if (hint == .group) .{ .control = .group, .id = hint.group.serial } else .{ .id = c.serial });
    return kit.dim(c.pal, w, y, end, ")");
}

pub fn folded(c: Ctx, text: []const u8) Label {
    return .{ .text = text, .style = .{ .fg = c.pal.muted }, .hint = .fold };
}

pub fn expand(c: Ctx, n: usize, earlier: bool, size: []const u8) !Label {
    const words = &i18n.of(c.lang).chat;
    const unit = if (earlier) (if (n == 1) words.earlier else words.earlier_many) else if (n == 1) words.line else words.lines;
    return folded(c, try c.a.print(kit.glyph.ellipsis ++ " +{d} {s}{s}", .{ n, unit, size }));
}

fn incomplete(c: Ctx, reason: m.StopReason) []const u8 {
    const words = &i18n.of(c.lang).chat;
    return switch (reason) {
        .cancelled => words.answer_interrupted,
        .stream_dropped_after_tool => words.stream_cut,
        else => words.incomplete,
    };
}

/// Column where a cell's document starts. Glyphs sit at column 0 (or the
/// elbow at 2), so text lines up across cells.
fn indent(b: *const Block) u16 {
    return switch (b.kind) {
        .user, .assistant, .effects, .divider, .exported => 2,
        .background => if (b.bg != null) body_x else 2,
        .summary => if (b.files == null) 0 else 2,
        .interruption, .bash, .stop => body_x,
        .thought => 4,
        .image, .header => 0,
    };
}

/// Lay out the document and the Bash command preview for `width`.
pub fn layout(b: *Block, c: Ctx, width: u16, cwd: []const u8) !void {
    b.width = if (b.group.expanded) width -| Bash.inset else width;
    if (b.kind == .header) return;
    if (b.kind != .thought or thoughtOpen(c)) {
        b.doc.media_cache.cwd = cwd;
        try b.doc.layout(c.gpa, b.width -| indent(b));
    }
    if (b.files) |*f| try Diff.layout(f, c, width, indent(b));
    if (b.kind == .bash) try Bash.layout(b, c, b.width);
}

fn thoughtOpen(c: Ctx) bool {
    return c.fold == .expanded and c.thinking;
}

/// Only `lines` index the primary document. Captions and synthetic rows
/// participate in layout but never map to document bytes.
pub const Metrics = struct { header: usize = 0, lines: usize = 0, trailer: usize = 0 };

pub fn anchorMetrics(b: *const Block, c: Ctx) Metrics {
    return switch (b.kind) {
        .header => .{ .header = headerRows(b.width) },
        .bash => .{ .header = 1 },
        .background => if (b.bg != null) .{
            .header = 2 + b.logical_lines,
            .lines = if (c.fold == .expanded or (c.full and b.opened)) b.lines() else 0,
        } else .{ .lines = b.lines() },
        .stop => .{ .header = 1, .trailer = 1 },
        .thought => .{ .header = 1, .lines = if (thoughtOpen(c)) b.lines() else 0 },
        .user => .{ .lines = b.lines(), .trailer = b.images.len },
        .assistant => .{ .lines = b.lines(), .trailer = @intFromBool(b.incomplete != null) },
        .summary => if (b.files) |*f| .{ .trailer = Diff.count(f, c) } else .{ .lines = b.lines() },
        else => .{ .lines = b.lines() },
    };
}

/// A file has its own header and document. Never index the empty summary
/// document with a hunk row, or an assistant document with its stop marker.
pub const Span = struct { start: usize = 0, header: usize = 0, text: []const Doc.Row = &.{}, file: ?usize = null };

pub fn anchorSpan(b: *const Block, pal: *const theme.Palette, fold: Fold, target: changes.Target) Span {
    if (b.files) |*f| {
        const at = Diff.fileAt(f, pal, fold, target);
        const file = at.file orelse return .{ .start = at.start, .file = at.index };
        return .{
            .start = at.start,
            .header = 1 + @as(usize, @intFromBool(at.body.label != null)),
            .text = file.doc.rows.items[0..at.body.head],
            .file = at.index,
        };
    }
    const mtr = b.published.metrics;
    return .{ .header = mtr.header, .text = b.doc.rows.items[0..@min(mtr.lines, b.doc.rows.items.len)] };
}

/// Rows of the cell at the width of its last `layout`, including the blank
/// row that separates it from the next cell.
pub fn rows(b: *const Block, c: Ctx) !usize {
    if (b.hidden or b.dropped) return 0;
    if (b.kind == .bash) return Bash.rows(b, c, anchorMetrics(b, c).header);
    if (b.group.role == .hidden) return 0;
    const mtr = anchorMetrics(b, c);
    // A streaming answer can use the last row above status. Its separator
    // becomes necessary only when another cell follows or the answer commits.
    const last = c.fold == .live and b.kind == .assistant and c.blocks.len != 0 and b == &c.blocks[c.blocks.len - 1];
    return mtr.header + mtr.lines + mtr.trailer + @intFromBool(!last);
}

/// Rows of a header cell laid out `width` columns wide, without its gap.
pub fn headerRows(width: u16) u16 {
    return if (width >= chick_min) theme.chick_rows else 1;
}

const chick_min = 40;
/// The chick starts at the same indent as panel bodies, so it never touches the edge.
const head_chick_x = 2;
const head_text_x = head_chick_x + 8 + 3;

/// Paint row `j` of the cell at `y`. The window is the cell's full width.
pub fn paint(b: *const Block, ctx: Ctx, w: v.Window, y: u16, j: usize) !void {
    var c = ctx;
    c.serial = b.serial;
    const pal = c.pal;
    switch (b.kind) {
        .bash => return Bash.paint(b, c, w, y, j),
        .stop => return Bash.paintStop(b, c, w, y, j),
        .background => if (b.bg != null and j < 2 + b.logical_lines) return resultRow(b, c, w, y, j),
        .header => return paintHeader(c, w, y, j),
        .summary => if (b.files) |*f| return Diff.paint(f, c, w, y, indent(b), j),
        .thought => if (j == 0) return caption(c, w, y, b),
        else => {},
    }
    const mtr = anchorMetrics(b, c);
    const k = j - mtr.header;
    if (k >= mtr.lines + mtr.trailer) return; // breathing room
    if (k >= mtr.lines) {
        if (b.kind == .user) return paintImage(c, w, y, b.images[k - mtr.lines], k - mtr.lines + 1);
        // The assistant's incomplete marker.
        _ = kit.dim(pal, w, y, 2, incomplete(c, b.incomplete.?));
        return;
    }
    const row = b.doc.rows.items[k];
    const out = theme.strip(w, indent(b), w.width);
    switch (b.kind) {
        .divider => {
            // A warning is transcript content: reflow it instead of ellipsizing away the changes.
            const text = b.doc.text.items[row.start..row.end];
            kit.divider(pal, w, y, text, if (b.edit_warning) pal.warning else pal.border, if (b.edit_warning) pal.warning else pal.muted);
        },
        .user => {
            const bg = pal.user_bg;
            if (bg != .default) pal.bar(w, y, bg);
            if (k == 0) _ = pal.write(w, y, 0, kit.glyph.prompt, .{ .fg = pal.user_border, .bg = bg, .bold = true });
            b.doc.paint(pal, out, y, row, .{ .fg = pal.user_fg, .bg = bg }, c.links);
            if (b.original_user != null and k == 0) {
                _ = pal.write(out, y, 0, mem.sliceTo(b.doc.text.items[0..row.end], ' '), .{ .fg = pal.user_border, .bg = bg, .bold = true });
            }
        },
        .assistant, .image => {
            if (b.kind == .assistant and k == 0) _ = pal.write(w, y, 0, kit.glyph.assistant, .{ .fg = pal.accent });
            const parts = b.doc.parts.items[row.first..][0..row.count];
            // A card is the only part of its rows.
            const shown = if (parts.len != 0) parts[0].card else null;
            if (shown) |card| try card.paint(pal, out, y, parts[0].x, c.sharp) else b.doc.paint(pal, out, y, row, .{ .fg = pal.text }, c.links);
            if (c.paths) |map| for (parts) |part| {
                if (part.card) |card| {
                    if (card.rows == 0 or map.len >= map.entries.len - 32) continue;
                    const edge = card.edgeAt(out);
                    map.add(out, y, 0, edge, .{ .codepoint = 0 }, .{ .control = .file, .id = b.serial, .arg = @intCast(row.start), .op = 1 });
                    const hint = i18n.of(c.lang).viewer.click_open;
                    // On the title row, between the name and the corner.
                    if (part.x == 0 and edge -| card.label_width >= theme.width(hint) + 9)
                        _ = kit.dim(pal, out, y, 3 + card.label_width, try c.a.print(" ({s}) ", .{hint}));
                    continue;
                }
                const path = part.file orelse continue;
                const at = offset(b.doc.text.items, path) orelse continue;
                _ = map.file(out, y, part.x, part.text, .{ .control = .file, .id = b.serial, .arg = @intCast(at), .call = @intCast(path.len) });
            };
        },
        .effects => {
            const fg = if (b.level) |level| switch (level) {
                .err => pal.@"error",
                .warn => pal.warning,
                .info, .debug => pal.muted,
            } else pal.@"error";
            if (k == 0) _ = pal.write(w, y, 0, kit.glyph.warn, .{ .fg = fg });
            b.doc.paint(pal, out, y, row, .{ .fg = fg }, c.links);
        },
        .background => {
            if (k == 0 and b.bg == null) _ = pal.write(w, y, 0, kit.glyph.task, .{ .fg = pal.muted });
            if (b.doc.mode == .lines) {
                _ = pal.write(out, y, 0, try kit.cut(c.a, b.doc.text.items[row.start..row.end], out.width), .{ .fg = pal.subtle });
            } else b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle }, c.links);
        },
        .interruption => {
            if (k == 0) _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
            b.doc.paint(pal, out, y, row, .{ .fg = pal.muted }, c.links);
        },
        .summary => {
            b.doc.paint(pal, out, y, row, .{ .fg = pal.muted }, c.links);
            if (k == 0 and mem.startsWith(u8, b.doc.text.items, kit.glyph.served)) _ = pal.write(w, y, 0, kit.glyph.served, .{ .fg = pal.warning });
        },
        .exported => {
            if (k == 0) _ = pal.write(w, y, 0, kit.glyph.call, .{ .fg = pal.success });
            // The path follows the first space and can wrap.
            const text = b.doc.text.items;
            const start = if (mem.findScalar(u8, text, ' ')) |n| n + 1 else 0;
            const from = std.math.clamp(start, row.start, row.end);
            const x = pal.write(out, y, 0, text[row.start..from], .{ .fg = pal.text });
            const path = text[from..row.end];
            _ = pal.write(out, y, x, path, .{ .fg = pal.code, .bg = pal.overlay_bg });
            if (c.paths) |map| _ = map.file(out, y, x, path, .{ .control = .file, .id = b.serial, .arg = @intCast(start), .call = @intCast(text.len - start) });
        },
        .thought => {
            _ = pal.write(w, y, 2, kit.glyph.gutter, .{ .fg = pal.border });
            b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle, .italic = true }, c.links);
        },
        else => b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle }, c.links),
    }
}

/// Settlement headers and cached output have fixed row counts. Only the
/// expanded diagnostic document reflows. No archive access on this path.
fn resultRow(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    switch (j) {
        0 => {
            const dot = kit.mark(pal, switch (b.state) {
                .ok => .done,
                .cancelled => .cancelled,
                else => .failed,
            });
            _ = pal.write(w, y, 0, dot.glyph, .{ .fg = dot.color });
            const words = i18n.of(c.lang);
            const hint = if (c.full and b.opened) words.activity.collapse else words.activity.expand;
            const room = theme.width(hint) + 3;
            const width = if (c.fold != .expanded and w.width >= room + 14) w.width - room else w.width;
            const cut_title = try kit.cut(c.a, if (b.cmd.len == 0) b.id else b.cmd, width -| (4 + theme.width(words.chat.background)));
            const title = try c.a.print("{s}({s})", .{ words.chat.background, cut_title });
            const x = pal.write(theme.strip(w, 0, width), y, 2, title, .{ .fg = pal.text, .bold = true });
            if (c.fold != .expanded) _ = action(c, w, y, x, if (c.full) .{ .group = b } else .fold);
        },
        1 => {
            _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
            const color = if (b.state == .failed) pal.@"error" else @import("tasks_view.zig").archiveColor(pal, b.bg.?);
            const x = pal.write(w, y, body_x, b.description, .{ .fg = color });
            if (b.archive != null) {
                const id = m.task.Id.parse(b.id) catch return;
                const hint = try c.a.print("/pager {s}", .{b.id});
                if (w.width -| x >= theme.width(hint) + 2) _ = kit.dim(pal, w, y, x + 2, hint);
                if (c.hits) |hits| hits.add(w, y, elbow_x, w.width, .{ .codepoint = 0 }, .command(.pager, id));
            }
        },
        else => _ = kit.dim(pal, w, y, body_x, resultLine(b, j - 2)),
    }
}

fn resultLine(b: *const Block, n: usize) []const u8 {
    var lines = mem.splitScalar(u8, b.preview.items, '\n');
    for (0..n) |_| _ = lines.next();
    return lines.next().?;
}

fn paintImage(c: Ctx, w: v.Window, y: u16, image: m.Image, n: usize) !void {
    const size = if (image.bytes < 1_000_000) try c.a.print("{d} KB", .{(image.bytes + 999) / 1000}) else try c.a.print("{d:.1} MB", .{@as(f64, @floatFromInt(image.bytes)) / 1_000_000});
    _ = kit.dim(c.pal, w, y, elbow_x, kit.glyph.elbow);
    _ = kit.dim(c.pal, w, y, body_x, try c.a.print("{s} #{d}" ++ kit.glyph.sep ++ "{s}" ++ kit.glyph.sep ++ "{s}", .{ i18n.of(c.lang).images.name, n, switch (image.type) {
        .png => "PNG",
        .jpeg => "JPEG",
    }, size }));
}

fn caption(c: Ctx, w: v.Window, y: u16, b: *const Block) !void {
    const pal = c.pal;
    const words = i18n.of(c.lang);
    var x = kit.dim(pal, w, y, 0, kit.glyph.thought ++ " ");
    x = kit.dim(pal, w, y, x, words.chat.thought);
    if (!thoughtOpen(c)) {
        x = kit.separator(pal, w, y, x, .default);
        x = kit.dim(pal, w, y, x, try bytes(c.a, b.doc.text.items.len));
        x = action(c, w, y, x, if (c.fold == .expanded) .thinking else .fold);
    }
    if (b.incomplete) |reason| _ = kit.dim(pal, w, y, kit.separator(pal, w, y, x, .default), incomplete(c, reason));
}

/// The session header: the chick and three lines at 40 columns or more, one line below.
fn paintHeader(c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    const h = c.head;
    const name: []const u8 = if (h.role == .advisor) "Hanu Advisor" else "Hanu";
    const place = if (h.branch.len == 0) h.cwd else try c.a.print("{s} ({s})", .{ h.cwd, h.branch });
    if (w.width < chick_min) {
        if (j != 0) return;
        var x = pal.write(w, y, 0, kit.glyph.assistant ++ " ", .{ .fg = pal.accent });
        x = pal.write(w, y, x, name, .{ .fg = pal.text, .bold = true });
        _ = pal.write(w, y, x, try c.a.print("  {s} · {s} · {s}", .{ h.model, h.effort, place }), .{ .fg = pal.subtle });
        return;
    }
    if (j >= theme.chick_rows) return;
    theme.chick(pal, theme.strip(w, head_chick_x, 8), y, j);
    const text = theme.strip(w, head_text_x, w.width -| head_text_x);
    switch (j) {
        0 => {
            const x = pal.write(text, y, 0, name, .{ .fg = pal.text, .bold = true });
            _ = pal.write(text, y, x, try c.a.print(" {s}", .{h.version}), .{ .fg = pal.muted });
        },
        1 => _ = pal.write(text, y, 0, try c.a.print("{s} · {s}", .{ h.model, try @import("turn_status.zig").substitute(c.a, i18n.of(c.lang).chat.effort, h.effort) }), .{ .fg = pal.subtle }),
        else => _ = pal.write(text, y, 0, place, .{ .fg = pal.subtle }),
    }
}

/// Where text starts in a cell: which of its texts, in the order a reader
/// meets them, and the byte. It survives reflow and appended output.
pub const Place = struct { part: usize = 0, byte: usize = 0 };

/// The place of `text`, borrowed from a row of `selectable`.
pub fn placeOf(b: *const Block, text: []const u8) Place {
    const own = [_][]const u8{ b.preview.items, b.cmd_doc.text.items, b.doc.text.items };
    for (own, 0..) |whole, part| if (offset(whole, text)) |byte| return .{ .part = part, .byte = byte };
    if (b.files) |*f| for (f.list.items, 0..) |*file, i| {
        for ([_][]const u8{ file.shown.items, file.doc.text.items }, 0..) |whole, n| {
            if (offset(whole, text)) |byte| return .{ .part = own.len + 2 * i + n, .byte = byte };
        }
    };
    return .{};
}

pub fn offset(whole: []const u8, text: []const u8) ?usize {
    const at = @intFromPtr(text.ptr) -% @intFromPtr(whole.ptr);
    return if (at < whole.len) at else null;
}

/// Whether both places are in one text. A title without a description is the
/// start of the command, which shows in full below it when the title is cut.
pub fn sameText(b: *const Block, x: Place, y: Place) bool {
    return x.part == y.part or (b.description.len == 0 and x.part < 2 and y.part < 2);
}

/// The text a reader can select on row `j`, or null for chrome and labels.
pub fn selectable(b: *const Block, c: Ctx, width: u16, j: usize) !?Selection.Row {
    if (b.kind == .stop) return null;
    if (b.bg != null and j >= 2 and j < 2 + b.logical_lines and width > body_x) {
        const line = resultLine(b, j - 2);
        return .{ .x = body_x, .limit = width - @intFromBool(theme.width(line) > width - body_x), .text = line };
    }
    if (b.kind == .bash) return Bash.selectable(b, c, width, j);
    if (b.files) |*f| return Diff.selectable(f, c, width, indent(b), j);
    const mtr = anchorMetrics(b, c);
    if (j < mtr.header or j >= mtr.header + mtr.lines) return null;
    const row = j - mtr.header;
    var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
    content.x = if (b.kind == .divider) (width -| theme.width(content.text)) / 2 else indent(b);
    content.limit = width - @intFromBool(b.doc.mode == .lines and theme.width(content.text) > width -| content.x);
    return if (content.x < content.limit) content else null;
}
