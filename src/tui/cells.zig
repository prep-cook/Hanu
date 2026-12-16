//! One cell layout for the transcript. Each block is a cell: a fixed list of
//! rows at a given width, painted the same way wherever it is shown.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const A = std.mem.Allocator;
const mem = std.mem;

const Bytes = std.ArrayList(u8);

pub const Kind = enum { header, user, assistant, thought, bash, divider, image, effects, interruption, background, summary };

pub const Issue = enum {
    nonzero,
    timed_out,
    cancelled,
    no_exit,
    unknown,
    incomplete,

    pub fn label(i: Issue) []const u8 {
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

pub const Block = struct {
    kind: Kind,
    first_row: usize = 0,
    original_user: ?[]const u8 = null,
    ordinal: usize = 0,
    serial: usize = 0, // stable across reordering and reuse of advisory IDs
    base: []const u8 = "",
    logical_lines: usize = 0,
    preview: Bytes = .empty,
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
    incomplete: ?m.StopReason = null,
    edit_warning: bool = false,
    /// An effects cell that shows a log line, painted by its level.
    level: ?std.log.Level = null,
    // Queued calls past the first two fold into one `+N queued` row on the
    // first hidden one (`more`); the rest take no rows.
    hidden: bool = false,
    more: usize = 0,
    dropped: bool = false, // an unpublished block a reconcile discarded
    width: u16 = 0, // of the last layout
    // Measured identity of the last published row range, not a second layout.
    published: struct { header: usize = 0, first_body: usize = 0, height: usize = 0 } = .{},

    pub fn free(b: *Block, a: A) void {
        b.doc.deinit(a);
        a.free(b.id);
        a.free(b.cmd);
        a.free(b.base);
        if (b.original_user) |text| a.free(text);
        b.preview.deinit(a);
        if (b.archive) |path| a.free(path);
    }

    pub fn lines(b: *const Block) usize {
        if (b.doc.text.items.len == 0) return 0;
        const n = b.doc.rows.items.len;
        return if (n > 0 and mem.endsWith(u8, b.doc.text.items, "\n") and b.doc.rows.items[n - 1].start == b.doc.text.items.len) n - 1 else n;
    }

    pub fn elapsed(b: *const Block, tick: i64) u64 {
        return if (b.state == .running) @intCast(@max(0, tick - b.since)) else b.ms;
    }

    pub fn badge(b: *const Block, a: A) ![]const u8 {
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

    pub fn issue(b: *const Block) ?Issue {
        return switch (b.state) {
            .failed => if (b.code == null) .no_exit else .nonzero,
            .timed_out => .timed_out,
            .cancelled => .cancelled,
            .unknown => .unknown,
            .running, .queued, .not_started, .ok => null,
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

    pub fn stats(b: *const Block, a: A, tick: i64, log_suffix: []const u8, available: u16) ![]const u8 {
        if (b.state == .not_started or b.state == .queued or available == 0) return "";
        const count = b.logical_lines;
        const full = try a.print("{d}ms · {s} · {d}L{s}{s}", .{ b.elapsed(tick), try bytes(a, b.total), count, if (b.archive != null) log_suffix else "", if (b.log_incomplete) " · output incomplete" else "" });
        if (theme.width(full) <= available) return full;
        if (b.log_incomplete) return if (available >= 10) "incomplete" else "!";
        return if (b.archive != null and available >= 5) "[log]" else "";
    }

    pub fn finished(b: *const Block) bool {
        return switch (b.state) {
            .queued, .not_started, .running => false,
            else => true,
        };
    }
};

/// Where a cell is shown. `expanded` (the Ctrl+O view) never folds output.
pub const Fold = enum { committed, live, expanded };

pub const Ctx = struct {
    gpa: A, // owns documents and command previews
    a: A, // frame allocator; labels live until the frame is rendered
    pal: *const theme.Palette,
    links: ?Doc.Links = null,
    tick: i64 = 0,
    fold: Fold = .committed,
    thinking: bool = true, // the viewer's Ctrl+T
    home: []const u8 = "",
    head: Head = .{},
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
    if (n < 1024) return a.print("{d} B", .{n});
    const mib = n >= 1024 * 1024;
    const unit: f64 = if (mib) 1024 * 1024 else 1024;
    return a.print("{d:.1} {s}", .{ @as(f64, @floatFromInt(n)) / unit, if (mib) "MiB" else "KiB" });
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
const elbow_x = 2;
const body_x = 5;
const head_x = 7; // first column of the command inside `Bash(`

const ok_lines = 5;
const fail_lines = 6;
const hard_lines = 4;
const cancel_lines = 3;
pub const live_lines = 3;
pub const queued_shown = 2;

/// Show the first two queued calls of a run; fold the rest into one row.
pub fn foldQueued(blocks: []Block) void {
    var run: usize = 0;
    for (blocks, 0..) |*b, i| {
        b.hidden = false;
        b.more = 0;
        if (b.kind != .bash or b.state != .queued or b.dropped) {
            run = 0;
            continue;
        }
        run += 1;
        if (run <= queued_shown) continue;
        if (run == queued_shown + 1) {
            var n: usize = 1;
            while (i + n < blocks.len and blocks[i + n].kind == .bash and blocks[i + n].state == .queued) n += 1;
            b.more = n;
        } else b.hidden = true;
    }
}

const Label = struct { text: []const u8, style: v.Style };

/// Output rows below a Bash header. Rows are document rows: the first `head`,
/// then the fold line, then the last `tail`. A label takes the elbow row.
const Body = struct {
    label: ?Label = null,
    head: usize = 0,
    fold: ?Label = null,
    tail: usize = 0,
    text: v.Style = .{},
    elbow: bool = true,

    fn count(p: Body) usize {
        return @intFromBool(p.label != null) + p.head + @intFromBool(p.fold != null) + p.tail;
    }
};

fn expand(a: A, n: usize, earlier: bool, size: []const u8) ![]const u8 {
    return a.print(kit.glyph.ellipsis ++ " +{d} {s}{s}{s} (ctrl+o to expand)", .{ n, if (earlier) "earlier " else "", if (n == 1) "line" else "lines", size });
}

fn bashBody(b: *const Block, c: Ctx) !Body {
    const pal = c.pal;
    const n = b.lines();
    const quiet: v.Style = .{ .fg = pal.subtle };
    const fold = if (b.expanded) Fold.expanded else c.fold;
    switch (b.state) {
        .queued => return .{},
        .not_started => return .{ .label = .{ .text = "not started", .style = .{ .fg = pal.muted } } },
        .running => return .{
            .head = if (fold == .expanded) n else 0,
            .tail = if (fold == .expanded) 0 else @min(n, live_lines),
            .text = quiet,
            .elbow = fold == .expanded,
        },
        else => {},
    }
    if (fold == .live) return .{};
    const hard_style: v.Style = .{ .fg = pal.@"error", .bold = true };
    const issue: ?[]const u8 = switch (b.state) {
        .timed_out => try c.a.print("timed out after {d}s", .{b.timeout}),
        .unknown => "outcome unknown",
        .failed => if (b.code) |code| try c.a.print("exit {d}", .{code}) else "no exit code",
        else => null,
    };
    const label: ?[]const u8 = if (b.log_incomplete)
        (if (issue) |text| try c.a.print("{s} · output incomplete", .{text}) else "output incomplete")
    else
        issue;
    if (b.state == .cancelled) {
        const muted: v.Style = .{ .fg = pal.muted };
        const text = if (n == 0) try c.a.print("cancelled after {s}", .{try secs(c.a, b.ms)}) else try c.a.print("cancelled after {s} · partial output", .{try secs(c.a, b.ms)});
        if (fold == .expanded) return .{ .label = .{ .text = text, .style = muted }, .head = n, .text = muted };
        return .{
            .label = .{ .text = text, .style = muted },
            .fold = if (n > cancel_lines) .{ .text = try expand(c.a, n - cancel_lines, true, ""), .style = muted } else null,
            .tail = @min(n, cancel_lines),
            .text = muted,
        };
    }
    if (label) |text| {
        const nonzero = !b.hard();
        const keep: usize = if (nonzero) fail_lines else hard_lines;
        const style: v.Style = if (nonzero) .{ .fg = pal.@"error" } else quiet;
        if (fold == .expanded) return .{ .label = .{ .text = text, .style = hard_style }, .head = n, .text = style };
        return .{
            .label = .{ .text = text, .style = hard_style },
            .fold = if (n > keep) .{ .text = try expand(c.a, n - keep, true, ""), .style = .{ .fg = pal.muted } } else null,
            .tail = @min(n, keep),
            .text = style,
        };
    }
    if (n == 0) return .{ .label = .{ .text = try c.a.print("(no output) · {s}", .{try secs(c.a, b.ms)}), .style = .{ .fg = pal.muted } } };
    if (fold == .expanded or (n <= ok_lines and b.archive == null)) return .{ .head = n, .text = quiet };
    const head = @min(n, ok_lines);
    const size = if (b.archive != null) try c.a.print(" · {s}", .{try bytes(c.a, b.total)}) else "";
    const more = if (n > head) try expand(c.a, n - head, false, size) else try c.a.print(kit.glyph.ellipsis ++ " {s} (ctrl+o to expand)", .{size[kit.glyph.sep.len..]});
    return .{ .head = head, .fold = .{ .text = more, .style = .{ .fg = pal.muted } }, .text = quiet };
}

/// The live area shows a finished call it cannot commit yet as one row.
fn compact(b: *const Block, c: Ctx) !?[]const u8 {
    if (c.fold != .live or b.expanded or !b.finished()) return null;
    const what: []const u8 = switch (b.state) {
        .ok => "exit 0",
        .failed => if (b.code) |code| try c.a.print("exit {d}", .{code}) else "no exit code",
        .timed_out => "timed out",
        .cancelled => "cancelled",
        else => "unknown",
    };
    return try c.a.print(" · {s} · {s}", .{ what, try secs(c.a, b.ms) });
}

fn status(b: *const Block) kit.Status {
    return switch (b.state) {
        .queued, .not_started => .pending,
        .running => .running,
        .ok => if (b.log_incomplete) .failed else .done,
        .cancelled => .cancelled,
        .unknown => .unknown,
        .failed, .timed_out => .failed,
    };
}

/// Column where a cell's document starts. Glyphs sit at column 0 (or the
/// elbow at 2), so text lines up across cells.
fn indent(b: *const Block) u16 {
    return switch (b.kind) {
        .user, .assistant, .effects, .background, .summary, .divider => 2,
        .interruption, .bash => body_x,
        .thought => 4,
        .image, .header => 0,
    };
}

/// Lay out the document and the Bash command preview for `width`.
pub fn layout(b: *Block, c: Ctx, width: u16, cwd: []const u8) !void {
    b.width = width;
    if (b.kind == .header) return;
    if (b.kind != .thought or thoughtOpen(b, c)) {
        b.doc.media_cache.cwd = cwd;
        try b.doc.layout(c.gpa, width -| indent(b));
    }
    if (b.kind != .bash) return;
    const suffix = try compact(b, c) orelse "";
    const cols = width -| head_x -| 1 -| theme.width(suffix);
    if (b.preview_cols == cols) return;
    const text = try command.preview(c.a, b.cmd, 0, b.base, c.home, cols);
    b.preview.clearRetainingCapacity();
    try b.preview.appendSlice(c.gpa, text);
    b.preview_cols = cols;
}

fn thoughtOpen(b: *const Block, c: Ctx) bool {
    return b.expanded or (c.fold == .expanded and c.thinking);
}

/// Rows above the document: the Bash header and the thought caption.
fn top(b: *const Block) usize {
    return switch (b.kind) {
        .bash, .thought => 1,
        else => 0,
    };
}

fn bodyCount(b: *const Block, c: Ctx) !usize {
    return switch (b.kind) {
        .bash => (try bashBody(b, c)).count(),
        .thought => if (thoughtOpen(b, c)) b.lines() else 0,
        .header => rowsOf(b),
        .assistant => b.lines() + @intFromBool(b.incomplete != null),
        else => b.lines(),
    };
}

/// Rows of the cell at the width of its last `layout`, including the blank
/// row that separates it from the next cell.
pub fn rows(b: *const Block, c: Ctx) !usize {
    if (b.hidden or b.dropped) return 0;
    if (b.kind == .bash and (try compact(b, c) != null or b.state == .queued)) return 1;
    return top(b) + try bodyCount(b, c) + 1;
}

/// Rows of a header cell, without its gap: the chick, or one line when narrow.
pub fn rowsOf(b: *const Block) usize {
    return headerRows(b.width);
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
pub fn paint(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    switch (b.kind) {
        .bash => return paintBash(b, c, w, y, j),
        .header => return paintHeader(c, w, y, j),
        .thought => if (j == 0) return caption(c, w, y, b),
        else => {},
    }
    const k = j - top(b);
    if (k >= try bodyCount(b, c)) return; // breathing room
    if (k >= b.lines()) {
        // The assistant's incomplete marker.
        _ = kit.dim(pal, w, y, 2, m.feedback.incomplete(b.incomplete.?));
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
        .assistant => {
            if (k == 0) _ = pal.write(w, y, 0, kit.glyph.assistant, .{ .fg = pal.accent });
            b.doc.paint(pal, out, y, row, .{ .fg = pal.text }, c.links);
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
            if (k == 0) _ = pal.write(w, y, 0, kit.glyph.task, .{ .fg = pal.muted });
            b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle }, c.links);
        },
        .interruption => {
            if (k == 0) _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
            b.doc.paint(pal, out, y, row, .{ .fg = pal.muted }, c.links);
        },
        .summary => b.doc.paint(pal, out, y, row, .{ .fg = pal.muted }, c.links),
        .thought => {
            _ = pal.write(w, y, 2, kit.glyph.gutter, .{ .fg = pal.border });
            b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle, .italic = true }, c.links);
        },
        else => b.doc.paint(pal, out, y, row, .{ .fg = pal.subtle }, c.links),
    }
}

fn caption(c: Ctx, w: v.Window, y: u16, b: *const Block) !void {
    const pal = c.pal;
    const key: []const u8 = if (c.fold == .expanded) "ctrl+t" else "ctrl+o";
    const label = if (thoughtOpen(b, c)) kit.glyph.thought ++ " Thought" else try c.a.print(kit.glyph.thought ++ " Thought · {s} ({s})", .{ try bytes(c.a, b.doc.text.items.len), key });
    const x = kit.dim(pal, w, y, 0, label);
    if (b.incomplete) |reason| _ = kit.dim(pal, w, y, kit.separator(pal, w, y, x, .default), m.feedback.incomplete(reason));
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
        1 => _ = pal.write(text, y, 0, try c.a.print("{s} · {s} effort", .{ h.model, h.effort }), .{ .fg = pal.subtle }),
        else => _ = pal.write(text, y, 0, place, .{ .fg = pal.subtle }),
    }
}

fn paintBash(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    if (b.more != 0) {
        _ = kit.dim(pal, w, y, 2, try c.a.print("+{d} queued", .{b.more}));
        return;
    }
    if (j == 0) {
        const dot = kit.mark(pal, status(b));
        const color = dot.color;
        _ = pal.write(w, y, 0, dot.glyph, .{ .fg = color });
        const live = b.state == .queued or b.state == .not_started;
        var x = pal.write(w, y, 2, "Bash", .{ .fg = if (live) pal.muted else pal.text, .bold = !live });
        x = pal.write(w, y, x, "(", .{ .fg = pal.muted });
        x = pal.write(w, y, x, b.preview.items, .{ .fg = if (live) pal.muted else pal.tool_cmd });
        x = pal.write(w, y, x, ")", .{ .fg = pal.muted });
        if (try compact(b, c)) |suffix| _ = pal.write(w, y, x, suffix, .{ .fg = if (b.state == .ok) pal.muted else color });
        return;
    }
    const p = try bashBody(b, c);
    var k = j - 1;
    if (k >= p.count()) return;
    if (k == 0 and p.elbow) _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
    const out = theme.strip(w, body_x, w.width);
    if (p.label) |label| {
        if (k == 0) {
            _ = pal.write(out, y, 0, label.text, label.style);
            return;
        }
        k -= 1;
    }
    if (k < p.head) return b.doc.paint(pal, out, y, b.doc.rows.items[k], p.text, c.links);
    k -= p.head;
    if (p.fold) |fold| {
        if (k == 0) {
            _ = pal.write(out, y, 0, fold.text, fold.style);
            return;
        }
        k -= 1;
    }
    const n = b.lines();
    b.doc.paint(pal, out, y, b.doc.rows.items[n - p.tail + k], p.text, c.links);
}

/// The text a reader can select on row `j`, or null for chrome and labels.
pub fn selectable(b: *const Block, c: Ctx, width: u16, j: usize) !?Selection.Row {
    if (b.kind == .bash) {
        if (j == 0) {
            if (b.preview.items.len == 0) return null;
            return .{ .text = b.preview.items, .x = head_x, .limit = width };
        }
        const p = try bashBody(b, c);
        var k = j - 1;
        if (k >= p.count()) return null;
        if (p.label != null) {
            if (k == 0) return null;
            k -= 1;
        }
        // Join soft wraps only with the document row painted just above.
        var row = k;
        var joined = k != 0;
        if (k >= p.head) {
            k -= p.head;
            if (p.fold != null) {
                if (k == 0) return null;
                k -= 1;
            }
            row = b.lines() - p.tail + k;
            joined = k != 0 or (p.fold == null and p.head + p.tail == b.lines());
        }
        var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
        if (!joined) {
            content.join = null;
            content.skipped = &.{};
        }
        content.x = body_x;
        content.limit = width;
        return if (content.x < content.limit) content else null;
    }
    if (b.kind == .header or j < top(b)) return null;
    const row = j - top(b);
    if (row >= b.lines()) return null;
    var content = Selection.Row.fromDoc(&b.doc, row) orelse return null;
    content.x = if (b.kind == .divider) (width -| theme.width(content.text)) / 2 else indent(b);
    content.limit = width;
    if (content.x >= content.limit) return null;
    return content;
}

fn testWindow(a: A, cols: u16, rows_: u16) !v.Window {
    const screen = try a.create(v.Screen);
    screen.* = try v.Screen.init(a, .{ .rows = rows_, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    return .{ .screen = screen, .width = cols, .height = rows_, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
}

fn rowText(a: A, w: v.Window, y: u16) ![]const u8 {
    var text: Bytes = .empty;
    var x: u16 = 0;
    while (x < w.width) : (x += 1) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width) - 1;
    }
    return mem.trimEnd(u8, text.items, " ");
}

/// Paint every row of `b` into a fresh window and return the rows as text.
fn render(a: A, b: *Block, c: Ctx, width: u16) ![]const []const u8 {
    try layout(b, c, width, "");
    const n = try rows(b, c);
    const w = try testWindow(a, width, @intCast(n));
    for (0..n) |j| try paint(b, c, w, @intCast(j), j);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*line, j| line.* = try rowText(a, w, @intCast(j));
    return out;
}

fn testBash(a: A, cmd: []const u8, state: m.CallState, out_lines: usize) !Block {
    var b: Block = .{ .kind = .bash, .cmd = try a.dupe(u8, cmd), .state = state, .ms = 1200, .total = 0 };
    var text: Bytes = .empty;
    for (1..out_lines + 1) |i| try text.print(a, "row-{d}\n", .{i});
    try b.doc.replace(a, text.items);
    b.total = text.items.len;
    return b;
}

test "a finished call folds to five lines, archived output names its size, short and empty output stay whole" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    var b = try testBash(a, "zig build test", .ok, 30);
    const long = try render(a, &b, c, 60);
    try t.expectEqual(8, long.len);
    try t.expectEqualStrings("● Bash(zig build test)", long[0]);
    try t.expectEqualStrings("  ⎿  row-1", long[1]);
    try t.expectEqualStrings("     row-5", long[5]);
    try t.expectEqualStrings("     … +25 lines (ctrl+o to expand)", long[6]);
    try t.expectEqualStrings("", long[7]);
    b.archive = try a.dupe(u8, "x.log");
    b.total = 90000;
    b.preview_cols = null;
    try t.expectEqualStrings("     … +25 lines · 87.9 KiB (ctrl+o to expand)", (try render(a, &b, c, 60))[6]);
    try b.doc.replace(a, "short\n");
    try t.expectEqualStrings("     … 87.9 KiB (ctrl+o to expand)", (try render(a, &b, c, 60))[2]);
    b.archive = null;
    var short = try testBash(a, "ls", .ok, 3);
    const whole = try render(a, &short, c, 60);
    try t.expectEqual(5, whole.len);
    try t.expectEqualStrings("     row-3", whole[3]);
    var empty = try testBash(a, "true", .ok, 0);
    empty.ms = 230;
    try t.expectEqualStrings("  ⎿  (no output) · 0.2s", (try render(a, &empty, c, 60))[1]);
    // The Ctrl+O view never folds.
    const all = try render(a, &b, .{ .gpa = a, .a = a, .pal = c.pal, .fold = .expanded }, 60);
    try t.expectEqual(3, all.len);
    var full = try testBash(a, "zig build test", .ok, 30);
    try t.expectEqual(32, (try render(a, &full, .{ .gpa = a, .a = a, .pal = c.pal, .fold = .expanded }, 60)).len);
}

test "failures keep the last six lines in red under the exit code; hard outcomes keep four" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var b = try testBash(a, "zig build test", .failed, 44);
    b.code = 1;
    const rows_ = try render(a, &b, c, 60);
    try t.expectEqual(10, rows_.len);
    try t.expectEqualStrings("● Bash(zig build test)", rows_[0]);
    try t.expectEqualStrings("  ⎿  exit 1", rows_[1]);
    try t.expectEqualStrings("     … +38 earlier lines (ctrl+o to expand)", rows_[2]);
    try t.expectEqualStrings("     row-39", rows_[3]);
    try t.expectEqualStrings("     row-44", rows_[8]);
    const w = try testWindow(a, 60, 10);
    for (0..10) |j| try paint(&b, c, w, @intCast(j), j);
    try t.expectEqual(pal.@"error", w.readCell(0, 0).?.style.fg);
    try t.expect(w.readCell(5, 1).?.style.bold and std.meta.eql(pal.@"error", w.readCell(5, 1).?.style.fg));
    try t.expectEqual(pal.@"error", w.readCell(5, 3).?.style.fg);
    try t.expectEqual(pal.muted, w.readCell(5, 2).?.style.fg);
    const cases = [_]struct { m.CallState, ?u8, bool, []const u8 }{
        .{ .timed_out, null, false, "timed out after 30s" },
        .{ .failed, null, false, "no exit code" },
        .{ .unknown, null, false, "outcome unknown" },
        .{ .ok, 0, true, "output incomplete" },
        .{ .failed, 2, true, "exit 2 · output incomplete" },
    };
    for (cases) |case| {
        var hard = try testBash(a, "make", case[0], 10);
        hard.code = case[1];
        hard.log_incomplete = case[2];
        hard.timeout = 30;
        const lines_ = try render(a, &hard, c, 60);
        try t.expectEqual(1 + 1 + 1 + 4 + 1, lines_.len);
        try t.expectEqualStrings(case[3], lines_[1]["  ⎿  ".len..]);
        try t.expectEqualStrings("     … +6 earlier lines (ctrl+o to expand)", lines_[2]);
        try t.expectEqualStrings("     row-7", lines_[3]);
    }
}

test "a cancelled call is muted with three lines; running shows its last three lines; queued and not started" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var cancelled = try testBash(a, "sleep 9", .cancelled, 5);
    const stopped = try render(a, &cancelled, c, 60);
    try t.expectEqualStrings("  ⎿  cancelled after 1.2s · partial output", stopped[1]);
    try t.expectEqualStrings("     … +2 earlier lines (ctrl+o to expand)", stopped[2]);
    try t.expectEqualStrings("     row-5", stopped[5]);
    try t.expectEqual(7, stopped.len);
    var running = try testBash(a, "make e2e", .running, 10);
    const live = try render(a, &running, c, 60);
    try t.expectEqual(5, live.len);
    try t.expectEqualStrings("● Bash(make e2e)", live[0]);
    try t.expectEqualStrings("     row-8", live[1]);
    try t.expectEqualStrings("     row-10", live[3]);
    var queued = try testBash(a, "next step", .queued, 0);
    const wait = try render(a, &queued, c, 60);
    try t.expectEqual(1, wait.len);
    try t.expectEqualStrings("○ Bash(next step)", wait[0]);
    var skipped = try testBash(a, "never", .not_started, 0);
    const never = try render(a, &skipped, c, 60);
    try t.expectEqualStrings("○ Bash(never)", never[0]);
    try t.expectEqualStrings("  ⎿  not started", never[1]);
    // The live area shows a finished call it may not commit yet as one row.
    var done = try testBash(a, "ls", .ok, 3);
    done.ms = 1234;
    const lc: Ctx = .{ .gpa = a, .a = a, .pal = pal, .fold = .live };
    const one = try render(a, &done, lc, 60);
    try t.expectEqual(1, one.len);
    try t.expectEqualStrings("● Bash(ls) · exit 0 · 1.2s", one[0]);
}

test "the command is cut to one line and the elbow keeps wide and combining glyphs whole at the edge" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    var multi = try testBash(a, "echo one\necho two", .ok, 1);
    try t.expectEqualStrings("● Bash(echo one…)", (try render(a, &multi, c, 40))[0]);
    var long = try testBash(a, "printf '%s\\n' alpha beta gamma delta epsilon zeta eta theta", .ok, 1);
    const head = (try render(a, &long, c, 30))[0];
    try t.expectEqual(30, theme.width(head));
    try t.expect(mem.endsWith(u8, head, "…)"));
    const cmd = (try selectable(&long, c, 30, 0)).?;
    try t.expect(cmd.x == 7 and mem.endsWith(u8, cmd.text, "…") and theme.width(cmd.text) == 22);
    for ([_][]const u8{ "界", "👍🏽", "é" }) |glyph| {
        var b: Block = .{ .kind = .bash, .cmd = try a.dupe(u8, "cat"), .state = .ok };
        // Output starts at column 5: the first glyph ends exactly at the right edge,
        // the second, one column later, moves whole to the next row.
        const fill = 40 - 5 - theme.width(glyph);
        try b.doc.replace(a, try a.print("{s}{s}\n{s}{s}\n", .{ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"[0..fill], glyph, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"[0 .. fill + 1], glyph }));
        try layout(&b, c, 40, "");
        const n = try rows(&b, c);
        try t.expectEqual(5, n);
        const w = try testWindow(a, 40, @intCast(n));
        for (0..n) |j| try paint(&b, c, w, @intCast(j), j);
        try t.expectEqualStrings(glyph, w.readCell(40 - theme.width(glyph), 1).?.char.grapheme);
        try t.expectEqualStrings(glyph, w.readCell(5, 3).?.char.grapheme);
    }
}
