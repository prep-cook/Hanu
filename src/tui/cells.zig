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
const i18n = @import("i18n.zig");
const A = std.mem.Allocator;
const mem = std.mem;

const Bytes = std.ArrayList(u8);

pub const Kind = enum { header, user, assistant, thought, bash, divider, image, effects, interruption, background, summary, stop };

/// How a `/bg cancel` or an interruption left a background task.
pub const Stop = enum { stopped, cancel_failed, already_finished };

/// A Bash call's place in a run of calls that `foldGroups` collapses to one
/// line. `none` is a cell of its own.
pub const Group = struct {
    role: enum { none, head, member, hidden } = .none,
    /// The group's last block: its rows end with the gap.
    last: bool = false,
    // The head's line.
    calls: usize = 0,
    failed: usize = 0,
    /// Until text or the turn's end flushes it; an open group never commits.
    /// A single call at the end of a working turn is held the same way.
    open: bool = false,
    /// The command the open group's hint row shows, on the call it names:
    /// the last block until the view holds an earlier one.
    hint: []const u8 = "",
};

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
    /// The call's `description`, its title instead of `Bash(cmd)` when set.
    description: []const u8 = "",
    /// The command under a described title, filled when first shown.
    cmd_doc: Doc = .{},
    group: Group = .{},
    /// Ends its group: the turn that ran it has ended.
    sealed: bool = false,
    stop: Stop = .stopped,
    state: m.CallState = .queued,
    expanded: bool = false,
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

    /// The /logs facts: duration, size, line count and the notes on its
    /// log; null before the call starts.
    pub fn facts(b: *const Block, a: A, tick: i64) !?[4][]const u8 {
        if (b.state == .not_started or b.state == .queued) return null;
        const note: []const u8 = if (b.archive == null)
            if (b.log_incomplete) "output incomplete" else ""
        else if (b.log_incomplete) "[log] · output incomplete" else "[log]";
        return .{ try a.print("{d}ms", .{b.elapsed(tick)}), try bytes(a, b.total), try a.print("{d}L", .{b.logical_lines}), note };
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

    pub fn finished(b: *const Block) bool {
        return switch (b.state) {
            .queued, .not_started, .running => false,
            else => true,
        };
    }
};

/// Document rows, without the empty row after a final newline.
fn docLines(d: *const Doc) usize {
    if (d.text.items.len == 0) return 0;
    const n = d.rows.items.len;
    return if (n > 0 and mem.endsWith(u8, d.text.items, "\n") and d.rows.items[n - 1].start == d.text.items.len) n - 1 else n;
}

/// A turn's changed files, copied from `Observer.files` with the hunks Git
/// kept, or from the journal as headers only.
pub const Files = struct {
    /// Why the whole list is missing (`timeout`, `scan incomplete`, …), or null.
    unavailable: ?[]const u8 = null,
    truncated: bool = false,
    list: std.ArrayList(File) = .empty,

    pub const File = struct {
        /// Root-relative, with control bytes and invalid UTF-8 escaped.
        path: []const u8,
        added: ?u64 = null,
        deleted: ?u64 = null,
        reason: ?[]const u8 = null,
        /// The hunks from the first `@@`, without terminal escapes or SGR.
        doc: Doc = .{},
        /// The path as the header shows it at `cols`, and whether the counts fit.
        shown: Bytes = .empty,
        counts: bool = true,
        cols: ?u16 = null,

        fn deinit(f: *File, a: A) void {
            a.free(f.path);
            if (f.reason) |r| a.free(r);
            f.doc.deinit(a);
            f.shown.deinit(a);
        }
    };

    /// Null for a clean turn or a directory outside Git: nothing to show.
    pub fn copy(a: A, value: m.TurnFiles) !?Files {
        switch (value.state) {
            .not_git => return null,
            .ok => if (value.files.len == 0 and !value.truncated) return null,
            .unavailable => {},
        }
        var out: Files = .{ .truncated = value.truncated };
        errdefer out.deinit(a);
        if (value.state == .unavailable) {
            out.unavailable = try a.dupe(u8, value.reason orelse "snapshot failed");
            return out;
        }
        try out.list.ensureTotalCapacity(a, value.files.len);
        for (value.files) |in| {
            var f: File = .{ .path = try escapePath(a, in.path), .added = in.added, .deleted = in.deleted };
            errdefer f.deinit(a);
            if (in.reason) |r| f.reason = try a.dupe(u8, r);
            try hunks(a, &f.doc, in.hunks);
            out.list.appendAssumeCapacity(f);
        }
        return out;
    }

    pub fn deinit(f: *Files, a: A) void {
        if (f.unavailable) |r| a.free(r);
        for (f.list.items) |*file| file.deinit(a);
        f.list.deinit(a);
    }
};

/// Show control bytes, invalid UTF-8 and the backslash itself as escapes, so
/// a file name can neither drive the terminal nor pass for another name.
fn escapePath(a: A, raw: []const u8) ![]const u8 {
    var out: Bytes = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) {
        const n = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        // C1 controls and the line and paragraph separators stay escaped.
        const cp: u21 = if (n > 1 and n <= raw.len - i) std.unicode.utf8Decode(raw[i..][0..n]) catch 0 else 0;
        if (cp >= 0xa0 and cp != 0x2028 and cp != 0x2029) {
            try out.appendSlice(a, raw[i..][0..n]);
            i += n;
            continue;
        }
        const b = raw[i];
        switch (b) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '\t' => try out.appendSlice(a, "\\t"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            0x20...0x5b, 0x5d...0x7e => try out.append(a, b),
            else => try out.print(a, "\\x{x:0>2}", .{b}),
        }
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// File content is literal: an escape sequence never runs past its line and
/// SGR never colors it. Only the diff sign styles a row.
fn hunks(a: A, d: *Doc, raw: []const u8) !void {
    var lines_ = mem.splitScalar(u8, mem.trimEnd(u8, raw, "\n"), '\n');
    var first = true;
    while (lines_.next()) |line| {
        d.decoder = .{};
        if (!first) try d.append(a, "\n");
        first = false;
        try d.append(a, line);
        try d.finish(a);
    }
    d.decoder = .{};
    d.runs.clearRetainingCapacity();
}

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
const cmd_x = body_x + 2; // the command after `$ ` under a described title
/// Command lines under a described title before `…`.
const cmd_lines = 3;

const ok_lines = 5;
/// Changed files listed under a summary before `+N files`.
const files_shown = 5;
const fail_lines = 6;
const hard_lines = 4;
const cancel_lines = 3;
pub const live_lines = 3;
pub const queued_shown = 2;

/// Show the first two queued calls of a run; fold the rest into one row.
/// The Ctrl+O view shows them all.
pub fn foldQueued(blocks: []Block, fold: Fold) void {
    var run: usize = 0;
    for (blocks, 0..) |*b, i| {
        b.hidden = false;
        b.more = 0;
        if (fold == .expanded or b.kind != .bash or b.state != .queued or b.dropped) {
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

/// Whether a block joins, passes or ends a run of Bash calls.
fn joins(b: *const Block) enum { call, pass, stop } {
    if (b.dropped) return .pass;
    return switch (b.kind) {
        .bash => switch (b.state) {
            .queued => .pass,
            .not_started => .stop,
            else => .call,
        },
        .thought => .pass,
        .assistant => if (mem.trim(u8, b.doc.text.items, " \t\r\n").len == 0) .pass else .stop,
        // A notice commits in order: the group before it must close.
        .user, .divider, .interruption, .summary, .header, .effects, .background, .image, .stop => .stop,
    };
}

/// Mark runs of Bash calls with no assistant text between them. Thinking does
/// not end a run; text, a user message, a notice, the turn summary or the end
/// of the turn does. Outside the Ctrl+O view a run of two or more shows one line:
/// its first call is the head, thinking and blank text inside it are hidden, and each call
/// keeps only what `stepBody` shows. While `working`, the last run stays open,
/// even a single call, which the next batch can join; otherwise its last call
/// is sealed so later calls start a new run. A group with a call still running
/// stays open too: its line is not final.
///
/// A head marked `expanded` keeps its run as single cells: the seam for an
/// in-place toggle.
pub fn foldGroups(blocks: []Block, working: bool, fold: Fold) void {
    for (blocks) |*b| b.group = .{};
    var head: ?usize = null;
    var last: usize = 0;
    var calls: usize = 0;
    for (0..blocks.len + 1) |i| {
        const kind = if (i == blocks.len) .stop else joins(&blocks[i]);
        switch (kind) {
            .pass => {},
            .call => {
                if (head == null) {
                    head = i;
                    calls = 0;
                }
                calls += 1;
                last = i;
                if (blocks[i].sealed) {
                    collapse(blocks[head.?..][0 .. last - head.? + 1], calls, false, fold);
                    head = null;
                }
            },
            .stop => if (head) |h| {
                const open = i == blocks.len and working;
                if (i == blocks.len and !working) blocks[last].sealed = true;
                collapse(blocks[h..][0 .. last - h + 1], calls, open, fold);
                head = null;
            },
        }
    }
}

fn collapse(run: []Block, calls: usize, open: bool, fold: Fold) void {
    if (fold == .expanded or run[0].expanded) return;
    if (calls < 2) {
        // A later call can still join it and put a group line on top: hold it.
        run[0].group.open = open;
        return;
    }
    var failed: usize = 0;
    var running = false;
    var latest: []const u8 = "";
    for (run) |*b| {
        if (b.dropped) continue;
        switch (b.kind) {
            .bash => if (b.state != .queued) {
                b.group.role = .member;
                failed += @intFromBool(b.failure());
                running = running or b.state == .running;
                latest = b.cmd;
            },
            // Inside a run, text is blank.
            .thought, .assistant => b.group.role = .hidden,
            else => {},
        }
    }
    run[0].group = .{ .role = .head, .calls = calls, .failed = failed, .open = open or running };
    // The hint sits on the last call, right above the running call's lines.
    run[run.len - 1].group.last = true;
    run[run.len - 1].group.open = open or running;
    if (open or running) run[run.len - 1].group.hint = latest;
}

const Label = struct { text: []const u8, style: v.Style };

/// Output rows below a Bash header. Rows are document rows: the first `head`,
/// then the fold line, then the last `tail`. A label takes the elbow row.
const Body = struct {
    /// Which call a label speaks of, before it on the label row.
    step: ?Label = null,
    label: ?Label = null,
    head: usize = 0,
    fold: ?Label = null,
    tail: usize = 0,
    text: v.Style = .{},
    elbow: bool = true,
    /// Rows take their style from the diff sign that starts their line.
    diff: bool = false,

    fn count(p: Body) usize {
        return @intFromBool(p.label != null) + p.head + @intFromBool(p.fold != null) + p.tail;
    }
};

/// Paint row `k` of a body: the elbow, a label, the first `head` document
/// rows, the fold line, then the last `tail`.
fn paintBody(c: Ctx, w: v.Window, y: u16, d: *const Doc, p: Body, row: usize) void {
    const pal = c.pal;
    var k = row;
    if (k == 0 and p.elbow) _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
    const out = theme.strip(w, body_x, w.width);
    if (p.label) |label| {
        if (k == 0) {
            var x: u16 = 0;
            if (p.step) |step| x = kit.separator(pal, out, y, pal.write(out, y, 0, step.text, step.style), .default);
            _ = pal.write(out, y, x, label.text, label.style);
            return;
        }
        k -= 1;
    }
    if (k < p.head) return docRow(c, out, y, d, p, k);
    k -= p.head;
    if (p.fold) |fold| {
        if (k == 0) {
            _ = pal.write(out, y, 0, fold.text, fold.style);
            return;
        }
        k -= 1;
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
fn selectBody(d: *const Doc, p: Body, row_: usize, width: u16) ?Selection.Row {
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

fn expand(a: A, n: usize, earlier: bool, size: []const u8) ![]const u8 {
    return a.print(kit.glyph.ellipsis ++ " +{d} {s}{s}{s} (ctrl+o to expand)", .{ n, if (earlier) "earlier " else "", if (n == 1) "line" else "lines", size });
}

fn bashBody(b: *const Block, c: Ctx) !Body {
    var p = try outputBody(b, c);
    // The viewer shows retained output; the archive opens from /logs.
    if (b.archive != null and b.finished() and viewed(b, c))
        p.fold = .{ .text = try c.a.print(kit.glyph.ellipsis ++ " full log · {s} (ctrl+p for logs)", .{try bytes(c.a, b.total)}), .style = .{ .fg = c.pal.muted } };
    return p;
}

fn outputBody(b: *const Block, c: Ctx) !Body {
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

/// What a call inside a collapsed group shows: a running call's last lines,
/// and a failure's tail under a label naming the call, live or committed.
fn stepBody(b: *const Block, c: Ctx) !Body {
    if (b.state == .running) return .{ .tail = @min(b.lines(), live_lines), .text = .{ .fg = c.pal.subtle }, .elbow = false };
    if (!b.exceptional()) return .{};
    var committed = c;
    if (c.fold == .live) committed.fold = .committed;
    var p = try bashBody(b, committed);
    const label = p.label orelse return p;
    const room = b.width -| body_x -| theme.width(kit.glyph.sep) -| theme.width(label.text);
    if (room < 8) return p;
    const name = if (b.description.len != 0)
        try cut(c.a, try Doc.single(c.a, b.description), room)
    else
        try c.a.print("$ {s}", .{try command.preview(c.a, b.cmd, b.base, c.home, room - 2)});
    p.step = .{ .text = name, .style = .{ .fg = c.pal.subtle } };
    return p;
}

/// `N` in a table entry, the count, replaced by `n`.
fn counted(a: A, text: []const u8, n: usize) ![]const u8 {
    var from: usize = 0;
    while (mem.findPos(u8, text, from, "N")) |at| : (from = at + 1) {
        const before = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const after = at + 1 == text.len or !std.ascii.isAlphanumeric(text[at + 1]);
        if (before and after) return a.print("{s}{d}{s}", .{ text[0..at], n, text[at + 1 ..] });
    }
    return text;
}

/// The hunks below one file's header: the first five rows and a fold line,
/// all of them in the Ctrl+O view. A patch over its size limit keeps its
/// counts and says so instead. Label texts are filled in when painted.
fn fileBody(f: *const Files.File, pal: *const theme.Palette, fold: Fold) Body {
    const n = docLines(&f.doc);
    const note: ?Label = if (f.added != null and f.reason != null) .{ .text = "", .style = .{ .fg = pal.warning } } else null;
    if (fold == .expanded or n <= ok_lines) return .{ .label = note, .head = n, .diff = true };
    return .{ .label = note, .head = ok_lines, .fold = .{ .text = "", .style = .{ .fg = pal.muted } }, .diff = true };
}

/// Files listed one by one: five, or every retained file in the Ctrl+O view.
fn listed(f: *const Files, fold: Fold) []const Files.File {
    return f.list.items[0..if (fold == .expanded) f.list.items.len else @min(f.list.items.len, files_shown)];
}

/// Locate a file by painted row, or the same file after reflow. The end
/// position (no file) is also where the optional list notices start.
const Target = union(enum) { row: usize, file: usize };
const FileAt = struct { start: usize, index: usize, file: ?*const Files.File = null, body: Body = .{} };

fn fileAt(f: *const Files, pal: *const theme.Palette, fold: Fold, target: Target) FileAt {
    const shown = listed(f, fold);
    var start: usize = 0;
    for (shown, 0..) |*file, i| {
        const body = fileBody(file, pal, fold);
        const end = start + 1 + body.count();
        if (switch (target) {
            .row => |j| j < end,
            .file => |index| i == index,
        })
            return .{ .start = start, .index = i, .file = file, .body = body };
        start = end;
    }
    return .{ .start = start, .index = shown.len };
}

fn filesCount(f: *const Files, c: Ctx) usize {
    if (f.unavailable != null) return 1;
    const end = fileAt(f, c.pal, c.fold, .{ .file = f.list.items.len });
    return end.start + @intFromBool(end.index < f.list.items.len) + @intFromBool(f.truncated);
}

/// What row `j` of a files cell shows.
const Spot = union(enum) {
    unavailable: []const u8,
    header: *const Files.File,
    body: struct { file: *const Files.File, p: Body, k: usize },
    more: usize,
    truncated,
    none,
};

fn spot(f: *const Files, c: Ctx, j: usize) Spot {
    if (f.unavailable) |why| return if (j == 0) .{ .unavailable = why } else .none;
    const at = fileAt(f, c.pal, c.fold, .{ .row = j });
    var k = j - at.start;
    if (at.file) |file| {
        if (k == 0) return .{ .header = file };
        return .{ .body = .{ .file = file, .p = at.body, .k = k - 1 } };
    }
    if (at.index < f.list.items.len) {
        if (k == 0) return .{ .more = f.list.items.len - at.index };
        k -= 1;
    }
    return if (k == 0 and f.truncated) .truncated else .none;
}

/// `+3 −1`, or why a file has no counts.
fn countsText(a: A, f: *const Files.File) ![]const u8 {
    if (f.added) |n| return a.print("+{d} " ++ kit.glyph.minus ++ "{d}", .{ n, f.deleted orelse 0 });
    return a.print("unavailable ({s})", .{f.reason orelse "unknown"});
}

const header_gap = 2;

/// Fit a file header into `cols`: the whole path, then with its leading
/// directories elided, then without the counts, then cut on a grapheme.
fn fitHeader(f: *Files.File, gpa: A, a: A, cols: u16) !void {
    f.cols = cols;
    f.shown.clearRetainingCapacity();
    const counts = theme.width(try countsText(a, f)) + header_gap;
    if (cols > counts) if (elided(a, f.path, cols - counts)) |path| {
        f.counts = true;
        return f.shown.appendSlice(gpa, path);
    };
    f.counts = false;
    const base = if (mem.findScalarLast(u8, f.path, '/')) |i| f.path[i + 1 ..] else f.path;
    const last = if (base.len == f.path.len) base else try mem.concat(a, u8, &.{ kit.glyph.ellipsis ++ "/", base });
    try f.shown.appendSlice(gpa, try cut(a, last, cols));
}

/// `path`, or `…/rest` dropping whole leading directories, within `cols`.
fn elided(a: A, path: []const u8, cols: u16) ?[]const u8 {
    if (theme.width(path) <= cols) return path;
    var at: usize = 0;
    while (mem.findScalarPos(u8, path, at, '/')) |i| : (at = i + 1) {
        const rest = path[i + 1 ..];
        if (rest.len == 0) break;
        // A path of escapes can saturate the width: never add past it.
        if (theme.width(rest) +| theme.width(kit.glyph.ellipsis ++ "/") <= cols) return mem.concat(a, u8, &.{ kit.glyph.ellipsis ++ "/", rest }) catch null;
    }
    return null;
}

/// `text` within `cols`, ending in `…` when cut, never inside a grapheme.
fn cut(a: A, text: []const u8, cols: u16) ![]const u8 {
    if (theme.width(text) <= cols) return text;
    if (cols == 0) return "";
    var used: u16 = 0;
    var end: usize = 0;
    var it = v.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const n = v.gwidth.gwidth(g.bytes(text), .unicode);
        if (used +| n > cols - 1) break;
        used += n;
        end = g.start + g.bytes(text).len;
    }
    return mem.concat(a, u8, &.{ text[0..end], kit.glyph.ellipsis });
}

fn paintFiles(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    const f = &b.files.?;
    const x = indent(b);
    switch (spot(f, c, j)) {
        .none => {},
        .unavailable => |why| _ = pal.write(w, y, x, try c.a.print("Diff unavailable ({s})", .{why}), .{ .fg = pal.warning }),
        .more => |n| _ = kit.dim(pal, w, y, x, try c.a.print("+{d} {s}", .{ n, if (n == 1) "file" else "files" })),
        .truncated => _ = pal.write(w, y, x, "File list truncated", .{ .fg = pal.warning }),
        .header => |file| {
            var end = pal.write(w, y, x, file.shown.items, .{ .fg = pal.text });
            if (!file.counts) return;
            end += header_gap;
            if (file.added) |n| {
                end = pal.write(w, y, end, try c.a.print("+{d}", .{n}), .{ .fg = pal.success });
                _ = pal.write(w, y, end + 1, try c.a.print(kit.glyph.minus ++ "{d}", .{file.deleted orelse 0}), .{ .fg = pal.@"error" });
            } else _ = pal.write(w, y, end, try countsText(c.a, file), .{ .fg = pal.warning });
        },
        .body => |at| {
            var p = at.p;
            if (p.label) |*label| label.text = try c.a.print("patch unavailable ({s})", .{at.file.reason.?});
            if (p.fold) |*more| more.text = try expand(c.a, docLines(&at.file.doc) - p.head, false, "");
            paintBody(c, w, y, &at.file.doc, p, at.k);
        },
    }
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
        .interruption, .bash, .stop => body_x,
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
    if (b.files) |*f| for (f.list.items) |*file| {
        try file.doc.layout(c.gpa, width -| body_x);
        if (file.cols != width -| indent(b)) try fitHeader(file, c.gpa, c.a, width -| indent(b));
    };
    if (b.kind != .bash) return;
    const suffix = try compact(b, c) orelse "";
    // A described title starts at column 2; `Bash(cmd)` leaves room for `)`.
    const cols = if (b.description.len != 0) width -| 2 -| theme.width(suffix) else width -| head_x -| 1 -| theme.width(suffix);
    if (b.preview_cols != cols) {
        const text = if (b.description.len != 0)
            try cut(c.a, try Doc.single(c.a, b.description), cols)
        else
            try command.preview(c.a, b.cmd, b.base, c.home, cols);
        b.preview.clearRetainingCapacity();
        try b.preview.appendSlice(c.gpa, text);
        b.preview_cols = cols;
    }
    if (!commandShown(b, c)) return;
    if (b.cmd_doc.text.items.len == 0) try b.cmd_doc.replace(c.gpa, b.cmd);
    // One column stays free for the `…` after the last line shown.
    try b.cmd_doc.layout(c.gpa, width -| cmd_x -| 1);
}

/// Whether `⎿ $ cmd` rows follow the title: under a description, and in the
/// Ctrl+O view whenever the title cuts or rewrites the command.
fn commandShown(b: *const Block, c: Ctx) bool {
    if (b.description.len != 0) return true;
    return viewed(b, c) and !mem.eql(u8, b.preview.items, b.cmd);
}

/// Shown in full: in the Ctrl+O view, or marked expanded.
fn viewed(b: *const Block, c: Ctx) bool {
    return b.expanded or c.fold == .expanded;
}

/// Rows of the command under the title: the first three, all in the Ctrl+O view.
fn commandRows(b: *const Block, c: Ctx) usize {
    if (!commandShown(b, c)) return 0;
    const n = docLines(&b.cmd_doc);
    return if (viewed(b, c)) n else @min(n, cmd_lines);
}

fn thoughtOpen(b: *const Block, c: Ctx) bool {
    return b.expanded or (c.fold == .expanded and c.thinking);
}

/// Only `lines` index the primary document. Captions and synthetic rows
/// participate in layout but never map to document bytes.
pub const Metrics = struct { header: usize = 0, lines: usize = 0, trailer: usize = 0 };

pub fn anchorMetrics(b: *const Block, c: Ctx) Metrics {
    return switch (b.kind) {
        .header => .{ .header = headerRows(b.width) },
        .bash => .{ .header = 1 },
        .stop => .{ .header = 1, .trailer = 1 },
        .thought => .{ .header = 1, .lines = if (thoughtOpen(b, c)) b.lines() else 0 },
        .assistant => .{ .lines = b.lines(), .trailer = @intFromBool(b.incomplete != null) },
        .summary => if (b.files) |*f| .{ .trailer = filesCount(f, c) } else .{ .lines = b.lines() },
        else => .{ .lines = b.lines() },
    };
}

/// A file has its own header and document. Never index the empty summary
/// document with a hunk row, or an assistant document with its stop marker.
pub const Span = struct { start: usize = 0, header: usize = 0, text: []const Doc.Row = &.{}, file: ?usize = null };

pub fn anchorSpan(b: *const Block, pal: *const theme.Palette, fold: Fold, target: Target) Span {
    if (b.files) |*f| {
        const at = fileAt(f, pal, fold, target);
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
    switch (b.group.role) {
        .none => {},
        .hidden => return 0,
        .head, .member => return groupRows(b, c),
    }
    if (b.kind == .bash and (try compact(b, c) != null or (b.state == .queued and !viewed(b, c)))) return 1;
    const mtr = anchorMetrics(b, c);
    const extra = if (b.kind == .bash) commandRows(b, c) + (try bashBody(b, c)).count() else mtr.trailer;
    return mtr.header + mtr.lines + extra + 1;
}

/// A grouped call's rows: the head's line, the open group's hint on its held
/// call, what `stepBody` shows, and the gap after the group's last block.
fn groupRows(b: *const Block, c: Ctx) !usize {
    return groupTop(b) + (try stepBody(b, c)).count() + @intFromBool(b.group.last);
}

/// Rows before a grouped call's body: the head's line, then the hint.
fn groupTop(b: *const Block) usize {
    return @as(usize, @intFromBool(b.group.role == .head)) + @intFromBool(hinted(b));
}

fn hinted(b: *const Block) bool {
    return b.group.hint.len != 0;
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
        .stop => return paintStop(b, c, w, y, j),
        .header => return paintHeader(c, w, y, j),
        .summary => if (b.files != null) return paintFiles(b, c, w, y, j),
        .thought => if (j == 0) return caption(c, w, y, b),
        else => {},
    }
    const mtr = anchorMetrics(b, c);
    const k = j - mtr.header;
    if (k >= mtr.lines + mtr.trailer) return; // breathing room
    if (k >= mtr.lines) {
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
    if (b.group.role != .none) return paintGroup(b, c, w, y, j);
    if (j == 0) {
        const dot = kit.mark(pal, status(b));
        const color = dot.color;
        _ = pal.write(w, y, 0, dot.glyph, .{ .fg = color });
        const live = b.state == .queued or b.state == .not_started;
        var x: u16 = 2;
        if (b.description.len != 0) {
            x = pal.write(w, y, x, b.preview.items, .{ .fg = if (live) pal.muted else pal.text, .bold = !live });
        } else {
            x = pal.write(w, y, x, "Bash", .{ .fg = if (live) pal.muted else pal.text, .bold = !live });
            x = pal.write(w, y, x, "(", .{ .fg = pal.muted });
            x = pal.write(w, y, x, b.preview.items, .{ .fg = if (live) pal.muted else pal.tool_cmd });
            x = pal.write(w, y, x, ")", .{ .fg = pal.muted });
        }
        if (try compact(b, c)) |suffix| _ = pal.write(w, y, x, suffix, .{ .fg = if (b.state == .ok) pal.muted else color });
        return;
    }
    const shown = commandRows(b, c);
    if (j - 1 < shown) return commandRow(b, c, w, y, j - 1, shown);
    var p = try bashBody(b, c);
    if (shown != 0) p.elbow = false;
    if (j - 1 - shown < p.count()) paintBody(c, w, y, &b.doc, p, j - 1 - shown);
}

/// Row `i` of the command under a described title: `⎿  $ ` before the
/// first, and `…` after the last one shown when more follow.
fn commandRow(b: *const Block, c: Ctx, w: v.Window, y: u16, i: usize, shown: usize) void {
    const pal = c.pal;
    if (i == 0) {
        _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
        _ = kit.dim(pal, w, y, body_x, "$");
    }
    const out = theme.strip(w, cmd_x, w.width);
    const row = b.cmd_doc.rows.items[i];
    b.cmd_doc.paint(pal, out, y, row, .{ .fg = pal.tool_cmd }, null);
    if (i + 1 == shown and shown < docLines(&b.cmd_doc))
        _ = kit.dim(pal, out, y, theme.width(b.cmd_doc.text.items[row.start..row.end]), kit.glyph.ellipsis);
}

/// A collapsed group: the head's `● Ran N shell commands · K failed` line,
/// or `Running…` while open; what each call keeps; and above the open group's
/// held call a dim hint with its command.
fn paintGroup(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    var k = j;
    if (b.group.role == .head) {
        if (k == 0) return groupLine(b, c, w, y);
        k -= 1;
    }
    if (hinted(b)) {
        if (k == 0) {
            _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
            const cmd = try command.preview(c.a, b.group.hint, "", c.home, w.width -| body_x -| 2);
            _ = kit.dim(pal, w, y, body_x, try c.a.print("$ {s}", .{cmd}));
            return;
        }
        k -= 1;
    }
    const p = try stepBody(b, c);
    if (k < p.count()) paintBody(c, w, y, &b.doc, p, k);
}

fn groupLine(b: *const Block, c: Ctx, w: v.Window, y: u16) !void {
    const pal = c.pal;
    const text = i18n.of(c.lang).activity;
    const g = b.group;
    const dot = kit.mark(pal, if (g.open) .running else if (g.failed != 0) .failed else .done);
    _ = pal.write(w, y, 0, dot.glyph, .{ .fg = dot.color });
    const words = if (g.open)
        try c.a.print("{s}" ++ kit.glyph.ellipsis, .{try counted(c.a, if (g.calls == 1) text.running_one else text.running_many, g.calls)})
    else
        try counted(c.a, if (g.calls == 1) text.ran_one else text.ran_many, g.calls);
    var x = pal.write(w, y, 2, words, .{ .fg = pal.text, .bold = true });
    if (g.failed != 0) {
        x = kit.separator(pal, w, y, x, .default);
        x = pal.write(w, y, x, try counted(c.a, text.failed, g.failed), .{ .fg = pal.@"error" });
    }
    if (!g.open) _ = kit.dim(pal, w, y, x, try c.a.print(" ({s})", .{text.expand}));
}

/// `● Stop task`, then the task's command and what became of it.
fn paintStop(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
    const pal = c.pal;
    const text = i18n.of(c.lang).activity;
    switch (j) {
        0 => {
            const dot = kit.mark(pal, if (b.stop == .cancel_failed) .failed else .cancelled);
            _ = pal.write(w, y, 0, dot.glyph, .{ .fg = dot.color });
            _ = pal.write(w, y, 2, text.stop_task, .{ .fg = pal.text, .bold = true });
        },
        1 => {
            _ = kit.dim(pal, w, y, elbow_x, kit.glyph.elbow);
            const outcome = switch (b.stop) {
                .stopped => text.stopped,
                .cancel_failed => text.cancel_failed,
                .already_finished => text.already_finished,
            };
            const room = w.width -| body_x -| theme.width(kit.glyph.sep) -| theme.width(outcome);
            const x = pal.write(w, y, body_x, try command.preview(c.a, b.cmd, "", c.home, room), .{ .fg = pal.subtle });
            const end = kit.separator(pal, w, y, x, .default);
            _ = pal.write(w, y, end, outcome, .{ .fg = if (b.stop == .cancel_failed) pal.@"error" else pal.muted });
        },
        else => {},
    }
}

/// The text a reader can select on row `j`, or null for chrome and labels.
pub fn selectable(b: *const Block, c: Ctx, width: u16, j: usize) !?Selection.Row {
    if (b.kind == .stop) return null;
    if (b.kind == .bash and b.group.role != .none) {
        const top_rows = groupTop(b);
        if (j < top_rows) return null;
        return selectBody(&b.doc, try stepBody(b, c), j - top_rows, width);
    }
    if (b.kind == .bash) {
        if (j == 0) {
            if (b.preview.items.len == 0) return null;
            return .{ .text = b.preview.items, .x = if (b.description.len != 0) 2 else head_x, .limit = width };
        }
        const shown = commandRows(b, c);
        if (j - 1 < shown) {
            var content = Selection.Row.fromDoc(&b.cmd_doc, j - 1) orelse return null;
            if (j == 1) {
                content.join = null;
                content.skipped = &.{};
            }
            content.x = cmd_x;
            content.limit = width;
            return if (content.x < content.limit) content else null;
        }
        return selectBody(&b.doc, try bashBody(b, c), j - 1 - shown, width);
    }
    if (b.files) |*f| return switch (spot(f, c, j)) {
        .header => |file| if (file.shown.items.len == 0) null else .{ .text = file.shown.items, .x = indent(b), .limit = width },
        .body => |at| selectBody(&at.file.doc, at.p, at.k, width),
        else => null,
    };
    const mtr = anchorMetrics(b, c);
    if (j < mtr.header or j >= mtr.header + mtr.lines) return null;
    const row = j - mtr.header;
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

test "a described call shows its description, then `$ cmd` cut at three lines, then the output" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    var b = try testBash(a, "cd src\nls\nwc -l *.zig\nsort -n\nhead", .ok, 2);
    b.description = try a.dupe(u8, "Count the lines of each source file");
    const cell = try render(a, &b, c, 60);
    const want = [_][]const u8{ "● Count the lines of each source file", "  ⎿  $ cd src", "       ls", "       wc -l *.zig…", "     row-1", "     row-2", "" };
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    try t.expectEqualStrings("Count the lines of each source file", (try selectable(&b, c, 60, 0)).?.text);
    try t.expectEqualStrings("ls", (try selectable(&b, c, 60, 2)).?.text);
    // The Ctrl+O view shows the whole command, then the whole output.
    const all = try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded }, 60);
    try t.expectEqual(1 + 5 + 2 + 1, all.len);
    try t.expectEqualStrings("       head", all[5]);
    try t.expectEqualStrings("     row-1", all[6]);
    // A long line wraps; three rows and `…` show, the rest in Ctrl+O.
    var long = try testBash(a, "printf '%s\\n' alpha beta gamma delta epsilon zeta eta theta iota kappa", .ok, 0);
    long.description = try a.dupe(u8, "Print the Greek letters");
    const wrapped = try render(a, &long, c, 30);
    try t.expectEqual(1 + 3 + 1 + 1, wrapped.len);
    try t.expect(mem.endsWith(u8, wrapped[3], kit.glyph.ellipsis) and theme.width(wrapped[3]) <= 30);
    try t.expectEqualStrings("     (no output) · 1.2s", wrapped[4]);
    try t.expect((try render(a, &long, .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded }, 30)).len > wrapped.len);
    // A failure keeps its label and tail under the command.
    var fail = try testBash(a, "zig build test", .failed, 8);
    fail.code = 1;
    fail.description = try a.dupe(u8, "Run the tests");
    const failed = try render(a, &fail, c, 60);
    for ([_][]const u8{ "● Run the tests", "  ⎿  $ zig build test", "     exit 1", "     … +2 earlier lines (ctrl+o to expand)", "     row-3" }, failed[0..5]) |line, got| try t.expectEqualStrings(line, got);
    // The live area keeps a finished call to one row; queued calls too.
    b.preview_cols = null;
    try t.expectEqualStrings("● Count the lines of each source file · exit 0 · 1.2s", (try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .fold = .live }, 60))[0]);
    var queued = try testBash(a, "make", .queued, 0);
    queued.description = try a.dupe(u8, "Build");
    try t.expectEqualStrings("○ Build", (try render(a, &queued, c, 60))[0]);
    // No description, or an empty one, keeps `Bash(cmd)`.
    var plain = try testBash(a, "ls", .ok, 1);
    try t.expectEqualStrings("● Bash(ls)", (try render(a, &plain, c, 60))[0]);
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &plain, c, 60))[1]);
}

/// Calls in a row with no text between them, each with eight lines of output.
fn testRun(a: A, states: []const struct { m.CallState, ?u8 }) ![]Block {
    const blocks = try a.alloc(Block, states.len);
    for (blocks, states, 0..) |*b, s, i| {
        b.* = try testBash(a, try a.print("step {d}", .{i + 1}), s[0], 8);
        b.code = s[1];
        b.timeout = 30;
    }
    return blocks;
}

test "a group counts failed calls: a non-zero exit, no exit code, a timeout and an unknown outcome; not a cancel" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 1 }, .{ .failed, null }, .{ .timed_out, null }, .{ .unknown, null }, .{ .cancelled, null }, .{ .ok, 0 } });
    foldGroups(blocks, false, .committed);
    try t.expectEqual(7, blocks[0].group.calls);
    try t.expectEqual(4, blocks[0].group.failed);
    try t.expect(!blocks[0].group.open and blocks[6].group.last and blocks[6].sealed);
    const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main) };
    try t.expectEqualStrings("● Ran 7 shell commands · 4 failed (ctrl+o to expand)", (try render(a, &blocks[0], c, 60))[0]);
    // Each failure, and the cancel, keeps its tail under a label naming the call.
    const labels = [_]?[]const u8{ null, "$ step 2 · exit 1", "$ step 3 · no exit code", "$ step 4 · timed out after 30s", "$ step 5 · outcome unknown", "$ step 6 · cancelled after 1.2s · partial output", null };
    for (blocks, labels) |*b, label| {
        const cell = try render(a, b, c, 60);
        const first = if (b.group.role == .head) cell[1..] else cell;
        if (label) |text| try t.expectEqualStrings(text, first[0]["  ⎿  ".len..]) else try t.expect(first.len == @intFromBool(b.group.last) and (first.len == 0 or first[0].len == 0));
    }
    // A clean group is green with no count.
    const clean = try testRun(a, &.{ .{ .ok, 0 }, .{ .ok, 0 } });
    foldGroups(clean, false, .committed);
    const lines = try render(a, &clean[0], c, 60);
    try t.expectEqualStrings("● Ran 2 shell commands (ctrl+o to expand)", lines[0]);
    try t.expectEqual(1, lines.len);
    try t.expectEqual(1, (try render(a, &clean[1], c, 60)).len);
}

test "the Ctrl+O view and an expanded head keep every call its own cell; one call is never a group" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 1 } });
    foldGroups(blocks, false, .expanded);
    for (blocks) |*b| try t.expect(b.group.role == .none);
    foldGroups(blocks, false, .committed);
    try t.expect(blocks[0].group.role == .head);
    blocks[0].expanded = true;
    foldGroups(blocks, false, .committed);
    for (blocks) |*b| try t.expect(b.group.role == .none);
    const one = try testRun(a, &.{.{ .failed, 1 }});
    foldGroups(one, true, .committed);
    try t.expect(one[0].group.role == .none);
}

test "a stop-task cell names the task and what became of it, cut to fit at 60 and 120 columns in every language" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var b: Block = .{ .kind = .stop, .cmd = "sleep 600" };
    const c: Ctx = .{ .gpa = a, .a = a, .pal = pal };
    for ([_]Stop{ .stopped, .cancel_failed, .already_finished }, [_][]const u8{ "stopped", "cancel failed", "already finished" }) |outcome, word| {
        b.stop = outcome;
        const cell = try render(a, &b, c, 60);
        try t.expectEqual(3, cell.len);
        try t.expectEqualStrings("● Stop task", cell[0]);
        try t.expectEqualStrings(try a.print("  ⎿  sleep 600 · {s}", .{word}), cell[1]);
    }
    b.stop = .cancel_failed;
    const w = try testWindow(a, 60, 3);
    for (0..3) |j| try paint(&b, c, w, @intCast(j), j);
    try t.expectEqual(pal.@"error", w.readCell(0, 0).?.style.fg);
    b.cmd = "while true; do printf 'a very long background command that will not fit\\n'; sleep 5; done";
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| {
        const text = i18n.of(lang).activity;
        const cell = try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .lang = lang }, cols);
        try t.expectEqualStrings(try a.print("● {s}", .{text.stop_task}), cell[0]);
        try t.expect(theme.width(cell[1]) <= cols and mem.endsWith(u8, cell[1], text.cancel_failed));
    };
}

test "the group line fits 60 and 120 columns in every language" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for (std.enums.values(m.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| for ([_]bool{ false, true }) |open| {
        const text = i18n.of(lang).activity;
        const blocks = try testRun(a, &.{ .{ .ok, 0 }, .{ .failed, 2 }, .{ if (open) .running else .ok, 0 } });
        foldGroups(blocks, open, .live);
        const c: Ctx = .{ .gpa = a, .a = a, .pal = theme.palette(.main), .lang = lang, .fold = .live };
        const line = (try render(a, &blocks[0], c, cols))[0];
        const words = try counted(a, if (open) text.running_many else text.ran_many, 3);
        try t.expect(mem.startsWith(u8, line, "● "));
        try t.expect(mem.find(u8, line, words) != null and mem.find(u8, line, try counted(a, text.failed, 1)) != null);
        try t.expect(theme.width(line) <= cols);
        try t.expectEqual(open, mem.find(u8, line, text.expand) == null);
    };
}

test "the Ctrl+O view shows the literal command under a title that cuts or rewrites it" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const expanded: Ctx = .{ .gpa = a, .a = a, .pal = pal, .home = "/home/me", .fold = .expanded };
    var b = try testBash(a, "sed -n '1,9p' /home/me/repository/x", .ok, 2);
    b.base = "/home/me/repo";
    const want = [_][]const u8{ "● Bash(read '1,9p' ~/repository/x)", "  ⎿  $ sed -n '1,9p' /home/me/repository/x", "     row-1", "     row-2", "" };
    const cell = try render(a, &b, expanded, 60);
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    // Outside the viewer the title alone stands for the command.
    b.preview_cols = null;
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &b, .{ .gpa = a, .a = a, .pal = pal, .home = "/home/me" }, 60))[1]);
    // A command the title shows whole gets no second row.
    var plain = try testBash(a, "ls", .ok, 1);
    try t.expectEqualStrings("  ⎿  row-1", (try render(a, &plain, expanded, 60))[1]);
}

test "the Ctrl+O view ends a spilled log with a row that points at /logs" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const expanded: Ctx = .{ .gpa = a, .a = a, .pal = pal, .fold = .expanded };
    var b = try testBash(a, "ls", .ok, 1);
    b.archive = try a.dupe(u8, "artifacts/1.log");
    b.total = 2048;
    const want = [_][]const u8{ "● Bash(ls)", "  ⎿  row-1", "     … full log · 2.0 KiB (ctrl+p for logs)", "" };
    const cell = try render(a, &b, expanded, 60);
    try t.expectEqual(want.len, cell.len);
    for (want, cell) |line, got| try t.expectEqualStrings(line, got);
    // A failure keeps its label first.
    var failed = try testBash(a, "ls", .failed, 1);
    failed.code = 2;
    failed.archive = try a.dupe(u8, "artifacts/2.log");
    failed.total = 2048;
    const fail = try render(a, &failed, expanded, 60);
    try t.expectEqualStrings("  ⎿  exit 2", fail[1]);
    try t.expectEqualStrings("     … full log · 2.0 KiB (ctrl+p for logs)", fail[3]);
}
