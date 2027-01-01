//! Bash calls, queued and collapsed runs, and stop-task cells.

const std = @import("std");
const v = @import("vaxis");
const Doc = @import("render_text.zig");
const command = @import("command.zig");
const Selection = @import("selection.zig");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const substitute = @import("turn_status.zig").substitute;
const counted = @import("turn_status.zig").counted;
const activity = @import("bash_activity.zig");
const i18n = @import("i18n.zig");
const A = std.mem.Allocator;
const mem = std.mem;

pub fn Bash(comptime C: type) type {
    return struct {
        const Block = C.Block;
        const Ctx = C.Ctx;
        const Fold = C.Fold;
        const head_x = 7; // first column of the command inside `Bash(`
        const cmd_x = C.body_x + 2; // the command after `$ ` under a described title
        /// Command lines under a described title before `…`.
        const cmd_lines = 3;

        const fail_lines = 6;
        const hard_lines = 4;
        const cancel_lines = 3;
        pub const queued_shown = 2;
        /// How far an open group's calls sit in from its line.
        pub const inset = 2;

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
                // Dispatch also sends tool_call, immediately followed by tool_started.
                // Only a ready preview should scroll the transcript for a queued row.
                if (!b.ready) {
                    b.hidden = true;
                    continue;
                }
                run += 1;
                if (run <= queued_shown) continue;
                if (run == queued_shown + 1) {
                    var n: usize = 1;
                    while (i + n < blocks.len and blocks[i + n].kind == .bash and blocks[i + n].state == .queued and blocks[i + n].ready) n += 1;
                    b.more = n;
                } else b.hidden = true;
            }
        }

        /// Whether a block joins, passes or ends a run of Bash calls.
        fn joins(b: *const Block) enum { call, pass, stop } {
            if (b.dropped) return .pass;
            return switch (b.kind) {
                .bash => if (b.typed != null) .stop else switch (b.state) {
                    .queued => .pass,
                    .not_started => .stop,
                    else => .call,
                },
                .thought => .pass,
                .assistant => if (mem.trim(u8, b.doc.text.items, " \t\r\n").len == 0) .pass else .stop,
                // A notice commits in order: the group before it must close.
                .user, .divider, .interruption, .summary, .header, .effects, .background, .image, .stop, .exported => .stop,
            };
        }

        /// A sibling edit can change a group summary or a queued count.
        pub fn dirtyStart(blocks: []const Block, index: usize) usize {
            var i = index;
            var first = index;
            while (i != 0) {
                i -= 1;
                const b = &blocks[i];
                if (b.sealed or joins(b) == .stop) break;
                if (b.kind == .bash) first = i;
            }
            return first;
        }

        /// Fold adjacent calls across thoughts and whitespace. Hold even a
        /// single trailing call open while working; seal completed runs so
        /// later turns cannot join them. Expanded heads never collapse.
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
                            collapse(head.?, blocks[head.?..][0 .. last - head.? + 1], calls, false, fold);
                            head = null;
                        }
                    },
                    .stop => if (head) |h| {
                        const open = i == blocks.len and working;
                        if (i == blocks.len and !working) blocks[last].sealed = true;
                        // Thinking and blank deltas between batches belong to the open run.
                        if (open and fold != .expanded) {
                            for (blocks[last + 1 .. i]) |*b| {
                                if (b.kind == .thought or b.kind == .assistant) b.group.role = .hidden;
                            }
                        }
                        collapse(h, blocks[h..][0 .. last - h + 1], calls, open, fold);
                        head = null;
                    },
                }
            }
        }

        fn collapse(start: usize, run: []Block, calls: usize, open: bool, fold: Fold) void {
            if (fold == .expanded) return;
            // A group the reader opened stays one until it is closed.
            if (calls == 1 and !open and run[0].state != .running and !run[0].opened) return;
            var failed: usize = 0;
            var running = false;
            var dot: kit.Status = .done;

            for (run) |*b| {
                if (b.dropped) continue;
                switch (b.kind) {
                    .bash => if (b.state != .queued) {
                        b.group = .{ .role = .member, .start = start };
                        failed += @intFromBool(b.failure());
                        if (b.failure() or b.log_incomplete) dot = .failed else if (b.state == .cancelled and dot == .done) dot = .cancelled;
                        running = running or b.state == .running;
                    },
                    // Inside a run, text is blank.
                    .thought, .assistant => b.group.role = .hidden,
                    else => {},
                }
            }
            run[0].group = .{ .role = .head, .start = start, .len = run.len, .calls = calls, .failed = failed, .dot = dot, .open = open or running };
            run[run.len - 1].group.last = true;
            if ((open or running) and !run[run.len - 1].invalid()) run[0].group.hint = start + run.len - 1;
        }

        /// Show the calls of each group the reader opened, for fullscreen chat only.
        pub fn openGroups(blocks: []Block) void {
            for (blocks, 0..) |*head, start| {
                if (head.group.role != .head or !head.opened) continue;
                head.group.hint = null;
                for (blocks[start..][0..head.group.len]) |*b| {
                    if (b.group.role == .head or b.group.role == .member) b.group.expanded = true;
                }
            }
        }

        fn full(c: Ctx) Ctx {
            var inner = c;
            inner.fold = .expanded;
            return inner;
        }

        fn groupHead(b: *const Block, c: Ctx) *const Block {
            return if (b.group.role == .head) b else &c.blocks[b.group.start];
        }

        fn bashBody(b: *const Block, c: Ctx) !C.Body {
            var p = try outputBody(b, c);
            // The viewer shows retained output; the archive opens from /logs.
            if (b.archive != null and b.finished() and c.fold == .expanded)
                p.fold = .{ .text = try c.a.print(kit.glyph.ellipsis ++ " {s} · {s}", .{ i18n.of(c.lang).chat.full_log, try C.bytes(c.a, b.total) }), .style = .{ .fg = c.pal.muted } };
            if (b.typed != null and b.failure() and asksPassword(b, p))
                p.note = .{ .text = i18n.of(c.lang).shell.password, .style = .{ .fg = c.pal.warning } };
            return p;
        }

        /// The rows on screen mention a password.
        fn asksPassword(b: *const Block, p: C.Body) bool {
            const text = if (p.tail == 0) b.doc.text.items else b.doc.text.items[b.doc.rows.items[b.lines() - p.tail].start..];
            for ([_][]const u8{ "password", "passphrase" }) |word| if (std.ascii.findIgnoreCase(text, word) != null) return true;
            return false;
        }

        fn outputBody(b: *const Block, c: Ctx) !C.Body {
            const pal = c.pal;
            const n = b.lines();
            const words = &i18n.of(c.lang).chat;
            const quiet: v.Style = .{ .fg = pal.subtle };
            const fold = c.fold;
            switch (b.state) {
                .queued => return .{},
                .not_started => return .{ .label = .{ .text = words.not_started, .style = .{ .fg = pal.muted } } },
                // A login code must show while its command still waits.
                .running => return .{ .head = if (fold == .expanded) n else 0, .tail = if (fold != .expanded and b.typed != null) @min(n, C.ok_lines) else 0, .text = quiet },
                .handed_to_background => return .{
                    .tail = if (fold == .expanded) n else @min(n, C.ok_lines),
                    .fold = if (fold != .expanded and n > C.ok_lines) try C.expand(c, n - C.ok_lines, true, "") else null,
                    .text = quiet,
                },
                else => {},
            }
            const hard_style: v.Style = .{ .fg = pal.@"error", .bold = true };
            const issue: ?[]const u8 = switch (b.state) {
                .timed_out => try substitute(c.a, words.timed_out, try c.a.print("{d}s", .{b.timeout})),
                .unknown => words.outcome,
                .failed => if (b.code) |code| try c.a.print("{s} {d}", .{ i18n.of(c.lang).viewer.exit, code }) else if (b.invalid()) words.invalid_call else words.no_exit,
                else => null,
            };
            const label: ?[]const u8 = if (b.log_incomplete)
                (if (issue) |text| try c.a.print("{s} · {s}", .{ text, words.incomplete_output }) else words.incomplete_output)
            else
                issue;
            const cancelled = b.state == .cancelled;
            if (cancelled or label != null) {
                const muted: v.Style = .{ .fg = pal.muted };
                const nonzero = !b.hard();
                const keep: usize = if (cancelled) cancel_lines else if (nonzero) fail_lines else hard_lines;
                const style: v.Style = if (cancelled) muted else if (nonzero) .{ .fg = pal.@"error" } else quiet;
                const text = if (!cancelled) label.? else if (b.typed == null)
                    try c.a.print("{s}{s}{s}", .{ words.cancel_warning, kit.glyph.sep, try C.secs(c.a, b.ms) })
                else
                    try c.a.print("{s}{s}{s}", .{ try substitute(c.a, words.cancelled, try C.secs(c.a, b.ms)), if (n == 0) "" else kit.glyph.sep, if (n == 0) "" else words.partial });
                var body: C.Body = .{ .label = .{ .text = text, .style = if (cancelled) muted else hard_style }, .text = style };
                if (fold == .expanded) body.head = n else {
                    body.tail = @min(n, keep);
                    if (n > keep) body.fold = try C.expand(c, n - keep, true, "");
                }
                return body;
            }
            if (n == 0) return .{ .label = .{ .text = try c.a.print("({s}) · {s}", .{ words.empty_output, try C.secs(c.a, b.ms) }), .style = .{ .fg = pal.muted } } };
            if (fold == .expanded or (n <= C.ok_lines and b.archive == null)) return .{ .head = n, .text = quiet };
            const head = @min(n, C.ok_lines);
            const size = if (b.archive != null) try c.a.print(" · {s}", .{try C.bytes(c.a, b.total)}) else "";
            const more = if (n > head) try C.expand(c, n - head, false, size) else C.folded(c, try c.a.print(kit.glyph.ellipsis ++ " {s}", .{size[kit.glyph.sep.len..]}));
            return .{ .head = head, .fold = more, .text = quiet };
        }

        /// A group keeps handover receipts and labelled failure tails.
        fn stepBody(b: *const Block, c: Ctx) !C.Body {
            if (b.state == .handed_to_background) {
                var receipt = try outputBody(b, c);
                if (receipt.fold) |*fold| fold.hint = .{ .group = groupHead(b, c) };
                // An open group may already name this call on its hint line.
                const hinted = if (groupHead(b, c).group.hint) |i| &c.blocks[i] == b else false;
                if (!hinted) receipt.label = .{ .text = try stepName(b, c, b.width -| C.body_x), .style = .{ .fg = c.pal.subtle } };
                return receipt;
            }
            if (!b.exceptional()) return .{};
            var p = try bashBody(b, c);
            if (p.fold) |*fold| fold.hint = .{ .group = groupHead(b, c) };
            const label = p.label orelse return p;
            if (b.failure()) p.label.?.hint = .logs;
            if (b.invalid()) return p;
            const room = b.width -| C.body_x -| theme.width(kit.glyph.sep) -| theme.width(label.text);
            if (room < 8) return p;
            p.step = .{ .text = try stepName(b, c, room), .style = .{ .fg = c.pal.subtle } };
            return p;
        }

        /// The call's description, or its command, in `room` columns.
        fn stepName(b: *const Block, c: Ctx, room: u16) ![]const u8 {
            return if (b.description.len != 0)
                try kit.cut(c.a, try Doc.single(c.a, b.description), room)
            else
                try c.a.print("$ {s}", .{try command.preview(c.a, b.cmd, b.base, c.home, room -| 2)});
        }

        fn status(b: *const Block) kit.Status {
            return switch (b.state) {
                .queued, .not_started => .pending,
                .running => .running,
                .ok, .handed_to_background => if (b.log_incomplete) .failed else .done,
                .cancelled => .cancelled,
                .unknown => .unknown,
                .failed, .timed_out => .failed,
            };
        }

        /// Where the title's text starts: after the dot, `! ` or `Bash(`.
        fn titleX(b: *const Block) u16 {
            return if (b.description.len != 0) 2 else if (b.typed != null) 4 else head_x;
        }

        pub fn layout(b: *Block, ctx: Ctx, width: u16) !void {
            const c = if (b.group.expanded) full(ctx) else ctx;
            // `Bash(cmd)` leaves room for `)`.
            const cols = width -| titleX(b) -| @intFromBool(titleX(b) == head_x);
            if (b.preview_cols != cols) {
                const text = if (b.description.len != 0)
                    try kit.cut(c.a, try Doc.single(c.a, b.description), cols)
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
            return c.fold == .expanded and !mem.eql(u8, b.preview.items, b.cmd);
        }

        /// Rows of the command under the title: the first three, all in the Ctrl+O view.
        fn commandRows(b: *const Block, c: Ctx) usize {
            if (!commandShown(b, c)) return 0;
            const n = C.docLines(&b.cmd_doc);
            return if (c.fold == .expanded) n else @min(n, cmd_lines);
        }

        pub fn rows(b: *const Block, c: Ctx, header: usize) !usize {
            return switch (b.group.role) {
                .hidden => 0,
                .head, .member => if (b.group.expanded)
                    groupTop(b) + try callRows(b, full(c), header)
                else
                    groupTop(b) + (try stepBody(b, c)).count() + @intFromBool(b.group.last),
                .none => if (b.state == .queued and c.fold != .expanded) 1 else try callRows(b, c, header),
            };
        }

        fn callRows(b: *const Block, c: Ctx, header: usize) !usize {
            return header + commandRows(b, c) + (try bashBody(b, c)).count() + 1;
        }

        /// Rows before a grouped call's body: the head's line, then the hint.
        fn groupTop(b: *const Block) usize {
            return @as(usize, @intFromBool(b.group.role == .head)) + @intFromBool(b.group.hint != null);
        }

        pub fn paint(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
            const pal = c.pal;
            if (b.more != 0) {
                const x = kit.dim(pal, w, y, 2, try c.a.print("+{d} {s}", .{ b.more, i18n.of(c.lang).chat.queued }));
                _ = C.action(c, w, y, x, .fold);
                return;
            }
            if (b.group.expanded) {
                const top_rows = groupTop(b);
                if (j < top_rows) return groupLine(b, c, w, y);
                return paintCall(b, full(c), theme.strip(w, inset, w.width), y, j - top_rows);
            }
            if (b.group.role != .none) return paintGroup(b, c, w, y, j);
            return paintCall(b, c, w, y, j);
        }

        fn paintCall(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
            const pal = c.pal;
            if (j == 0) {
                const dot = kit.mark(pal, status(b));
                const color = dot.color;
                _ = pal.write(w, y, 0, dot.glyph, .{ .fg = color });
                const live = b.state == .queued or b.state == .not_started;
                var x: u16 = 2;
                if (b.description.len != 0) {
                    x = pal.write(w, y, x, b.preview.items, .{ .fg = if (live) pal.muted else pal.text, .bold = !live });
                } else if (b.typed != null) {
                    _ = pal.write(w, y, x, "!", .{ .fg = pal.warning, .bold = true });
                    x = pal.write(w, y, titleX(b), b.preview.items, .{ .fg = pal.text, .bold = true });
                } else {
                    x = pal.write(w, y, x, "Bash", .{ .fg = if (live) pal.muted else pal.text, .bold = !live });
                    x = pal.write(w, y, x, "(", .{ .fg = pal.muted });
                    x = pal.write(w, y, x, b.preview.items, .{ .fg = if (live) pal.muted else pal.tool_cmd });
                    x = pal.write(w, y, x, ")", .{ .fg = pal.muted });
                }
                if (c.fold != .expanded and !live) {
                    if (C.docLines(&b.cmd_doc) > cmd_lines or (b.description.len == 0 and !mem.eql(u8, b.preview.items, b.cmd)))
                        x = C.action(c, w, y, x, .fold);
                    if (b.failure()) _ = C.action(c, w, y, x, .logs);
                }
                return;
            }
            const shown = commandRows(b, c);
            if (j - 1 < shown) return commandRow(b, c, w, y, j - 1, shown);
            var p = try bashBody(b, c);
            if (shown != 0) p.elbow = false;
            if (j - 1 - shown < p.count()) C.paintBody(c, w, y, &b.doc, p, j - 1 - shown);
        }

        /// Row `i` of the command under a described title: `⎿  $ ` before the
        /// first, and `…` after the last one shown when more follow.
        fn commandRow(b: *const Block, c: Ctx, w: v.Window, y: u16, i: usize, shown: usize) void {
            const pal = c.pal;
            if (i == 0) {
                _ = kit.dim(pal, w, y, C.elbow_x, kit.glyph.elbow);
                _ = kit.dim(pal, w, y, C.body_x, "$");
            }
            const out = theme.strip(w, cmd_x, w.width);
            const row = b.cmd_doc.rows.items[i];
            b.cmd_doc.paint(pal, out, y, row, .{ .fg = pal.tool_cmd }, null);
            if (i + 1 == shown and shown < C.docLines(&b.cmd_doc))
                _ = kit.dim(pal, out, y, theme.width(b.cmd_doc.text.items[row.start..row.end]), kit.glyph.ellipsis);
        }

        /// The group line, open hint and retained output of this step.
        fn paintGroup(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
            const pal = c.pal;
            var k = j;
            if (b.group.role == .head) {
                if (k == 0) return groupLine(b, c, w, y);
                k -= 1;
            }
            if (b.group.hint) |index| {
                if (k == 0) {
                    _ = kit.dim(pal, w, y, C.elbow_x, kit.glyph.elbow);
                    const cmd = try command.preview(c.a, c.blocks[index].cmd, "", c.home, w.width -| cmd_x);
                    _ = kit.dim(pal, w, y, C.body_x, try c.a.print("$ {s}", .{cmd}));
                    return;
                }
                k -= 1;
            }
            const p = try stepBody(b, c);
            if (k < p.count()) C.paintBody(c, w, y, &b.doc, p, k);
        }

        fn groupLine(b: *const Block, c: Ctx, w: v.Window, y: u16) !void {
            const pal = c.pal;
            const text = i18n.of(c.lang).activity;
            const g = b.group;
            const dot = kit.mark(pal, if (g.open) .running else g.dot);
            _ = pal.write(w, y, 0, dot.glyph, .{ .fg = dot.color });
            const words = if (g.open)
                try c.a.print("{s}" ++ kit.glyph.ellipsis, .{try counted(c.a, if (g.calls == 1) text.running_one else text.running_many, g.calls)})
            else
                try activity.summary(c.a, c.blocks[g.start..][0..g.len], text);
            const failure = if (g.failed == 0) "" else try counted(c.a, text.failed, g.failed);
            const reserve = if (g.failed == 0) 0 else theme.width(kit.glyph.sep) + theme.width(failure);
            const label = try kit.cut(c.a, words, w.width -| 2 -| reserve);
            var x = pal.write(w, y, 2, label, .{ .fg = pal.text, .bold = true });
            if (g.failed != 0) {
                x = kit.separator(pal, w, y, x, .default);
                x = pal.write(w, y, x, failure, .{ .fg = pal.@"error" });
            }
            // The whole line is the control. Its hint only names the key.
            if (c.hits) |hits| hits.add(w, y, 0, w.width, .{ .codepoint = 'o', .mods = .{ .ctrl = true } }, .{ .control = .group, .id = b.serial });
            _ = C.action(c, w, y, x, .{ .group = b });
        }

        /// `● Stop task`, then the task's command and what became of it.
        pub fn paintStop(b: *const Block, c: Ctx, w: v.Window, y: u16, j: usize) !void {
            const pal = c.pal;
            const text = i18n.of(c.lang).activity;
            switch (j) {
                0 => {
                    const dot = kit.mark(pal, if (b.stop == .cancel_failed) .failed else .cancelled);
                    _ = pal.write(w, y, 0, dot.glyph, .{ .fg = dot.color });
                    _ = pal.write(w, y, 2, text.stop_task, .{ .fg = pal.text, .bold = true });
                },
                1 => {
                    _ = kit.dim(pal, w, y, C.elbow_x, kit.glyph.elbow);
                    const outcome = switch (b.stop) {
                        .stopped => text.stopped,
                        .cancel_failed => text.cancel_failed,
                        .already_finished => text.already_finished,
                    };
                    const room = w.width -| C.body_x -| theme.width(kit.glyph.sep) -| theme.width(outcome);
                    const x = pal.write(w, y, C.body_x, try command.preview(c.a, b.cmd, "", c.home, room), .{ .fg = pal.subtle });
                    const end = kit.separator(pal, w, y, x, .default);
                    _ = pal.write(w, y, end, outcome, .{ .fg = if (b.stop == .cancel_failed) pal.@"error" else pal.muted });
                },
                else => {},
            }
        }

        pub fn selectable(b: *const Block, c: Ctx, width: u16, j: usize) !?Selection.Row {
            if (b.group.role != .none) {
                const top_rows = groupTop(b);
                if (j < top_rows) return null;
                if (b.group.expanded) {
                    var row = try selectCall(b, full(c), width -| inset, j - top_rows) orelse return null;
                    row.x += inset;
                    row.limit += inset;
                    return row;
                }
                return C.selectBody(&b.doc, try stepBody(b, c), j - top_rows, width);
            }
            return selectCall(b, c, width, j);
        }

        fn selectCall(b: *const Block, c: Ctx, width: u16, j: usize) !?Selection.Row {
            if (j == 0) {
                if (b.preview.items.len == 0) return null;
                return .{ .text = b.preview.items, .x = titleX(b), .limit = width };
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
            return C.selectBody(&b.doc, try bashBody(b, c), j - 1 - shown, width);
        }
    };
}
