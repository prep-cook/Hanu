//! Reduce live reports and replayed journal nodes into the same owned cells.

const std = @import("std");
const UsageRow = @import("panel/report.zig").Row;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const i18n = @import("i18n.zig");
const kit = @import("ui.zig");
const Turn = @import("turn_status.zig");
const cells = @import("cells.zig");
const Block = cells.Block;
const Kind = cells.Kind;
const Issue = cells.Issue;
const Labels = @import("image_input.zig").Labels;
const A = std.mem.Allocator;
const mem = std.mem;
const View = @import("view.zig");
const put = View.put;
const notices = @import("notices.zig");
const tasks = @import("tasks_view.zig");

fn findCall(s: *const View, id: []const u8) ?usize {
    var it = mem.reverseIterator(s.calls.items);
    while (it.next()) |i| if (mem.eql(u8, id, s.blocks.items[i].id)) return i;
    return null;
}

fn card(s: *View, id: []const u8) !*Block {
    if (findCall(s, id)) |i| {
        s.invalidate(i);
        return &s.blocks.items[i];
    }
    return newCard(s, id);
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
    if (k == .thought) {
        if (s.turn.thinking_since == null) s.turn.thinking_since = s.now();
    } else if (s.turn.thinking_since != null) s.turn.stopThinking(s.now());
    s.turn.streamed_bytes +|= delta.len;
    const which = if (k == .thought) &s.streams.thought else &s.streams.assistant;
    const i = which.* orelse blk: {
        s.streams.sealed_assistant = null;
        s.streams.sealed_thought = null;
        break :blk try s.block(k, "", true);
    };
    which.* = i;
    s.invalidate(i);
    try s.blocks.items[i].doc.append(s.a, delta);
}

pub fn final(s: *View, k: Kind, text: []const u8, incomplete: ?m.StopReason) !void {
    const which = if (k == .thought) &s.streams.thought else &s.streams.assistant;
    const sealed = if (k == .thought) &s.streams.sealed_thought else &s.streams.sealed_assistant;
    var i = which.* orelse sealed.* orelse try s.block(k, "", false);
    sealed.* = null;
    // A ready notice can precede either text stream. Seal in replay order
    // (thought, answer, calls), keeping the live documents and their identities.
    if (incomplete != null) {
        const from = i;
        while (i > 0 and s.blocks.items[i - 1].staged) i -= 1;
        if (i != from) {
            mem.rotate(Block, s.blocks.items[i .. from + 1], from - i);
            for ([_]*?usize{ &s.streams.assistant, &s.streams.sealed_assistant }) |ptr| if (ptr.*) |*idx| {
                if (idx.* >= i and idx.* < from) idx.* += 1;
            };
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
        if (findCall(s, c.call_id)) |i| if (s.blocks.items[i].state == .queued) {
            s.invalidate(i);
            break :blk &s.blocks.items[i];
        };
        break :blk try newCard(s, c.call_id);
    };
    const description = c.args.description orelse "";
    if (!mem.eql(u8, b.description, description)) {
        const text = try s.a.dupe(u8, description);
        b.preview_cols = null;
        s.invalidate(s.calls.items[b.ordinal - 1]);
        s.a.free(b.description);
        b.description = text;
    }
    if (!mem.eql(u8, b.cmd, c.args.command)) {
        const cmd = try s.a.dupe(u8, c.args.command);
        b.preview_cols = null;
        s.invalidate(s.calls.items[b.ordinal - 1]);
        s.a.free(b.cmd);
        b.cmd = cmd;
        b.cmd_doc.reset();
    }
    // A reordered preview can lose its base even when the command is unchanged.
    // The execution record supplies the definitive directory at publication.
    if (c.args.cwd) |cwd| {
        const path = std.Io.Dir.path;
        const base = if (path.isAbsolute(cwd)) try s.a.dupe(u8, cwd) else try path.join(s.a, &.{ s.cwd.items, cwd });
        s.a.free(b.base);
        b.base = base;
        b.preview_cols = null;
    } else if (b.ordinal == s.batch_start + 1 and b.base.len == 0) {
        b.base = try s.a.dupe(u8, s.cwd.items);
    }
    b.timeout = c.args.timeout_s;
    return b;
}

fn finishIncomplete(s: *View, text: []const u8, reasoning: []const u8, calls: []const m.Call, reason: m.StopReason) !void {
    if (reasoning.len != 0 or s.streams.thought != null) try final(s, .thought, reasoning, reason);
    try final(s, .assistant, text, reason);
    // Sparse or out-of-order previews are advisory; the sealed list is ordered.
    for (calls) |call| {
        const b = orderCall(s, try plan(s, call));
        b.state = .not_started;
        b.staged = false;
    }
    s.batch_start = s.calls.items.len;
}

// Execution and sealing are ordered; ready notices are not.
fn orderCall(s: *View, b: *Block) *Block {
    var first = b.ordinal - 1;
    while (first > 0 and s.callAt(first - 1).state == .queued) first -= 1;
    if (first == b.ordinal - 1) return b;
    const from = s.calls.items[b.ordinal - 1];
    const to = s.calls.items[first];
    const slot = &s.blocks.items[to];
    mem.swap(Block, b, slot);
    mem.swap(usize, &b.ordinal, &slot.ordinal);
    // The former first ready call is no longer first: its cwd is uncertain.
    s.a.free(b.base);
    b.base = "";
    b.preview_cols = null;
    s.invalidate(to);
    s.invalidate(from);
    return slot;
}

fn rollback(s: *View) void {
    s.turn.resetResponse();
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
        if (!b.staged) switch (b.kind) {
            .user, .assistant, .thought, .bash => break,
            else => continue, // local notices can sit between previews
        };
        s.invalidate(i);
        if (b.kind == .bash) _ = s.calls.pop();
        var removed = s.blocks.orderedRemove(i);
        s.previews.retire(&removed.doc.media_cache);
        removed.free(s.a);
    }
    s.streams = .{};
    s.running = null;
    s.movable = null;
}

fn replaceOutput(s: *View, b: *Block, bytes_in: []const u8, total: u64, task_id: ?[]const u8) !void {
    if (task_id) |id| {
        // On replay, limit notices or edit diagnostics can follow the receipt.
        var buf: [128]u8 = undefined;
        const marker = try m.BashHandover.marker(&buf, id);
        const before, const after = mem.cutLast(u8, bytes_in, marker) orelse .{ bytes_in, "" };
        try b.doc.replace(s.a, before);

        // An unfinished escape can swallow even the newline before the receipt.
        b.doc.decoder = .{};
        if (b.doc.text.getLastOrNull()) |last| {
            if (last != '\n') try b.doc.append(s.a, "\n");
        }
        try b.doc.append(s.a, i18n.of(s.lang).activity.moved);
        try b.doc.append(s.a, " ");
        try b.doc.append(s.a, id);
        try b.doc.append(s.a, after);
        try b.doc.finish(s.a);
    } else try b.doc.replace(s.a, bytes_in);
    const text = b.doc.text.items;
    b.logical_lines = mem.countScalar(u8, text, '\n') + @intFromBool(text.len != 0 and text[text.len - 1] != '\n');
    b.total = total;
}

pub fn update(s: *View, e: rt.Report) !void {
    switch (e) {
        .inspect, .reconciled, .effects_resolved => {}, // owner-synchronous actions handled by App
        .limit => {},
        .feedback_ack => |ack| {
            const msg = try feedbackAckMessage(s.a, s.lang, ack);
            defer s.a.free(msg);
            try s.showFeedback(msg);
        },
        .published => |head| publish(s, head),
        .effects_unknown => |lost| {
            s.unknown_effects = lost.intents;
            s.unknown_bg += 1;
            s.bg_count -|= 1;
            const text = if (s.lang == .en) try m.feedback.unknownBackground(s.a, lost.bg_id) else try Turn.substitute(s.a, s.words().lost, lost.bg_id);
            defer s.a.free(text);
            _ = try s.block(.effects, text, false);
        },
        .bg_count => |n| s.bg_count = n,
        .bg_list => |answer| {
            if (try tasks.bgAnswer(s, answer)) return;
            var ar = std.heap.ArenaAllocator.init(s.a);
            defer ar.deinit();
            const i = try s.block(.background, try notices.bgAnswer(ar.allocator(), s, answer), false);
            s.blocks.items[i].doc.mode = .lines;
        },
        .background_result => |settled| tasks.hydrate(s, try background(s, settled.result), settled.tail),
        .turn_incomplete => |turn| {
            try finishIncomplete(s, turn.text, turn.reasoning, turn.calls, turn.stop_reason);
            s.published_upto = s.blocks.items.len; // reported after its batch's commit
        },
        .interrupted => |event| {
            if (event.answer) |answer| {
                try finishIncomplete(s, answer, "", &.{}, .cancelled);
                s.published_upto = s.blocks.items.len;
                return;
            }
            // The cards of a cancelled turn already show its calls.
            const shown = event.action == .cancel and for (event.calls) |call| {
                const i = findCall(s, call.call_id) orelse break false;
                if (s.blocks.items[i].state != call.state) break false;
            } else true;
            const text = try notices.interrupted(s, .{ .action = event.action, .calls = if (shown) &.{} else event.calls });
            defer s.a.free(text);
            _ = try s.block(.interruption, text, false);
            try s.note(s.words().interrupted);
        },
        .diagnostic => |text| {
            // A hint would go when the turn ends.
            if (mem.eql(u8, text, m.feedback.picture_omitted)) return s.logLine(.{ .level = .warn, .text = s.words().picture_omitted });
            // A command the worker refuses reports its error name; only `/bg` raises this one.
            if (mem.eql(u8, text, "TaskUnavailable")) try tasks.bgRefused(s);
            const plain = notices.plain(s, text);
            // Anything without a space is a bare error name.
            if (mem.findScalar(u8, plain, ' ') != null or plain.ptr != text.ptr) {
                try s.note(plain);
            } else {
                const failed = try Turn.substitute(s.a, s.words().failed_with, plain);
                defer s.a.free(failed);
                try s.note(failed);
            }
        },
        .status => |st| {
            const prev = s.status;
            s.status = st;
            if (prev != s.status) {
                s.clearFeedback();
                if (st != .idle) s.clearHint();
            }
            s.problem.clearRetainingCapacity();
            s.done_msg.clearRetainingCapacity();
            if (prev != .working and st == .working) {
                s.began = s.now();
                if (s.alert == null) s.alert_since = s.began;
                s.alert = null;
                s.file_turn += 1;
                s.turn = Turn.init(s.budget.usage.turn +| 1);
                s.turn_start = s.calls.items.len;
            }
            if (prev == .working and st != .working) sealLast(s);
            // Cancelling leads to idle, as does a command the user typed.
            if (st == .blocked or (prev == .working and (st == .done or st == .@"error"))) s.alert = .{
                .what = switch (st) {
                    .done => .done,
                    .blocked => .blocked,
                    else => .failed,
                },
                .ms = if (prev == .working) @intCast(@max(0, s.now() - s.alert_since)) else null,
            };
            if (st == .done) {
                // Render the actual calls, not a rewrite of the runtime's wire message.
                var issues: std.enums.EnumArray(Issue, usize) = .initFill(0);
                for (s.calls.items[@min(s.turn_start, s.calls.items.len)..]) |index| {
                    const b = &s.blocks.items[index];
                    if (b.log_incomplete) issues.getPtr(.incomplete).* += 1;
                    if (b.issue()) |i| issues.getPtr(i).* += 1;
                }
                const words = &i18n.of(s.lang).turn;
                if (st.done.msg) |msg| if (m.task.pausedPrefix(msg)) |prefix| {
                    const counts = prefix[m.task.paused_prefix.len .. prefix.len - m.task.paused_suffix.len];
                    const paused = try Turn.substitute(s.a, words.paused, counts);
                    defer s.a.free(paused);
                    try s.done_msg.appendSlice(s.a, paused);
                };
                for (std.enums.values(Issue)) |issue| {
                    const n = issues.get(issue);
                    if (n == 0) continue;
                    const label = switch (issue) {
                        .timed_out => if (n == 1) words.timed_out else words.timeouts,
                        inline else => |tag| @field(words, @tagName(tag)),
                    };
                    if (s.done_msg.items.len != 0) try s.done_msg.appendSlice(s.a, kit.glyph.sep);
                    const issue_text = try Turn.counted(s.a, label, n);
                    defer s.a.free(issue_text);
                    try s.done_msg.appendSlice(s.a, issue_text);
                }
                try turnSummary(s);
            }
            if (st != .working) s.todo.finish();
            s.retry_at = 0;
            const record = try proto.status(s.a, st);
            defer s.a.free(record);
            try put(s.a, &s.state_record, record);
            try s.emitStatus();
            if (st == .@"error" or st == .blocked) {
                const msg = if (st == .blocked) st.blocked.msg else st.@"error".msg;
                try put(s.a, &s.problem, msg orelse "");
            }
            if ((st == .@"error" or st == .idle) and prev == .working) rollback(s);
            if (st != .working and st != .blocked) try appendHeld(s);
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
        .user, .user_images => {
            s.done_msg.clearRetainingCapacity();
            if (e == .user) _ = try s.block(.user, e.user, false) else try illustrated(s, e.user_images.text, e.user_images.images);
            s.streams = .{};
            try s.note("");
        },
        .text => |delta| try stream(s, .assistant, delta),
        .reasoning => |delta| try stream(s, .thought, delta),
        .reasoning_done => |text| {
            s.turn.stopThinking(s.now());
            try final(s, .thought, text, null);
        },
        .answer => |text| {
            s.turn.stopThinking(s.now());
            try final(s, .assistant, text, null);
            s.published_upto = s.blocks.items.len; // reported after its batch's commit
        },
        .rollback => rollback(s),
        .tool_call => |c| {
            s.turn.stopThinking(s.now());
            _ = try plan(s, c);
        },
        .user_command => |c| {
            s.turn.command = true;
            s.batch_start = s.calls.items.len;
            (try plan(s, c)).typed = .unsent;
            s.batch_start = s.calls.items.len;
        },
        .tool_ready => |id| (try card(s, id)).ready = true,
        .tool_started => |id| {
            const b = orderCall(s, try card(s, id));
            b.state = .running;
            s.movable = null;
            b.staged = false;
            b.since = s.now();
            s.turn.stopThinking(b.since);
            // The synchronous dispatch observer can see the provider measurement
            // before publication. Keep it out of the committed context budget.
            if (s.owner) |r| s.turn.measured = r.budget.last_out orelse 0;
            s.running = s.calls.items[b.ordinal - 1];
        },
        .tool_preview => |preview| {
            // Preview deltas cannot change which *earlier* siblings are
            // visible. A drag on their stable text need not be cancelled.
            const b = blk: {
                if (s.running) |i| {
                    const live = &s.blocks.items[i];
                    if (mem.eql(u8, live.id, preview.id)) {
                        s.invalidate(i);
                        break :blk live;
                    }
                }
                break :blk try card(s, preview.id);
            };
            try replaceOutput(s, b, preview.text, preview.total, null);
        },
        .tool_summary => |result| {
            const b = try card(s, result.id);
            const receipt: m.ToolExec = .{ .call_id = result.id, .cancelled = result.cancelled, .total_bytes = result.bytes, .head_tail_output = result.output };
            const skipped = receipt.neverStarted();
            b.state = if (skipped) .not_started else if (result.task_id != null) .handed_to_background else m.CallState.terminal(result.code, result.timed_out, result.cancelled);
            // The state line says it in the user's language. A `!` command has no marker of the host.
            const output = if (!result.cancelled or b.typed != null) result.output else if (mem.cutLast(u8, result.output, "\n" ++ m.ToolExec.stopped)) |cut| cut[0] else result.output;
            b.staged = false;
            b.log_incomplete = result.log_incomplete;
            b.code = result.code;
            b.ms = result.ms;
            const archive = if (result.archive) |path| try s.a.dupe(u8, path) else null;
            if (b.archive) |path| s.a.free(path);
            b.archive = archive;
            s.running = null;
            s.movable = null;
            // No commit follows a command the user typed, and a later cancel must not drop it.
            if (b.typed != null) s.published_upto = s.blocks.items.len;
            try replaceOutput(s, b, if (skipped) "" else output, result.bytes, result.task_id);
        },
        .tool_finished => {},
        .budget => |budget| {
            if (s.status == .working and budget.usage.turn > s.budget.usage.turn) {
                s.turn.commitResponse(budget.usage.output -| s.budget.usage.output);
            }
            s.budget = budget;
            s.batch_start = s.calls.items.len;
        },
        .context_edited => |edit| {
            const summary = try notices.edit(s, edit);
            defer s.a.free(summary);
            if (m.feedback.editWarning(edit) != null) {
                const warning = s.words().check_context;
                const message = try s.a.print(kit.glyph.warn ++ " {s} · {s}", .{ warning, summary });
                defer s.a.free(message);
                const i = try s.block(.divider, message, false);
                s.blocks.items[i].edit_warning = true;
            } else _ = try s.block(.divider, summary, false);
        },
        .connecting => |name| {
            if (s.seq == 0) s.wire = if (mem.eql(u8, name, "ws")) "ws?" else "sse?";
        },
        .link_state => |l| {
            s.wire = if (mem.eql(u8, l.name, "ws")) "ws" else "sse";
            s.seq = l.seq;
        },
        .steering_count => |n| s.queued = n,
        .steering_full => try s.note(s.words().steering_full),
        .retry_enabled => |on| try s.note(if (on) s.words().retry_on else s.words().retry_off),
        .retrying => |r| {
            s.retry_at = s.now() + r.wait_ms;
            s.retry_n = r.attempt;
            s.retry_max = r.max_attempts;
            try put(s.a, &s.retry_reason, r.reason);
        },
    }
}

/// A user cell that sets the images' labels in bold and lists the images below the text.
fn illustrated(s: *View, text: []const u8, images: []const m.Image) !void {
    const b = &s.blocks.items[try s.block(.user, "", false)];
    b.images = try s.a.dupe(m.Image, images);
    for (b.images) |*image| image.blob = ""; // the report owns the hash
    var found: Labels = .{ .text = text, .count = images.len };
    var at: usize = 0;
    while (found.next()) |span| {
        try b.doc.append(s.a, text[at..span[0]]);
        b.doc.decoder.style = .{ .bold = true };
        try b.doc.append(s.a, text[span[0]..span[1]]);
        b.doc.decoder.style = .{};
        at = span[1];
    }
    try b.doc.append(s.a, text[at..]);
}

/// The compact label and immutable diagnostic receipt share a single cell.
fn background(s: *View, result: m.BackgroundResult) !*Block {
    try tasks.stopEnded(s, result);
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    const b = &s.blocks.items[try s.block(.background, try notices.background(a, s.lang, result), false)];
    b.id = try s.a.dupe(u8, result.id);
    if (m.task.Id.parse(result.id) catch null) |id| {
        if (tasks.taskTitle(s, id)) |title| b.cmd = try s.a.dupe(u8, try @import("render_text.zig").single(a, title));
    }
    b.description = try s.a.dupe(u8, try notices.resultLabel(a, s.lang, result));
    if (result.archive) |path| b.archive = try s.a.dupe(u8, path);
    const p = result.progress();
    b.bg = p;
    b.code = result.exit_code;
    b.ms = result.duration_ms;
    b.state = switch (result.status) {
        .cancelled => .cancelled,
        .exited => if (result.exit_code == 0 and !tasks.damaged(p)) .ok else .failed,
        else => .failed,
    };
    return b;
}

/// History construction never opens a file per node. Only the last sixteen
/// settlements (including silent ones) can spend a 4 KiB read at startup.
fn hydrateRecent(s: *View) !void {
    if (s.session_dir == null) return;
    var left: usize = 16;
    var it = mem.reverseIterator(s.blocks.items);
    while (it.nextPtr()) |b| {
        if (b.bg == null) continue;
        var buf: [4096]u8 = undefined;
        tasks.hydrate(s, b, tasks.resultTail(s, b, &buf));
        left -= 1;
        if (left == 0) break;
    }
}

fn turnSummary(s: *View) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    var text: std.ArrayList(u8) = .empty;
    const words = &i18n.of(s.lang).turn;
    const elapsed = try Turn.duration(a, @intCast(@max(0, s.now() - s.began)), words);
    const now = @divFloor(std.Io.Clock.real.now(s.io).toMilliseconds(), 1000);
    const time = try Turn.clock(a, Turn.localTime(s.zone, now), s.twelve_hour, words);
    try text.print(a, kit.glyph.served ++ " {s} · {s} · {s}", .{
        try Turn.substitute(a, words.past[s.turn.verb], elapsed),
        try Turn.substitute(a, words.done, time),
        try s.turn.tokens(a, words),
    });
    const calls = s.calls.items.len -| s.turn_start;
    if (calls != 0) try text.print(a, kit.glyph.sep ++ "{s}", .{try Turn.counted(a, if (calls == 1) words.call else words.calls, calls)});
    if (s.bg_count != 0) try text.print(a, kit.glyph.sep ++ "{s}", .{try Turn.counted(a, if (s.bg_count == 1) words.task else words.tasks, s.bg_count)});
    if (s.done_msg.items.len != 0) try text.print(a, " · {s}", .{s.done_msg.items});
    if (s.todo.active()) {
        const done = s.todo.done();
        const total = s.todo.items.items.len;
        try text.print(a, kit.glyph.sep ++ "{s} {d}/{d}", .{ words.plan, done, total });
        if (done == total) try text.appendSlice(a, " " ++ kit.glyph.ok);
    }
    _ = try s.block(.summary, text.items, false);
}

/// Append matching turn files once, after the last cell; never rewrite scrollback.
pub fn receiveFiles(s: *View, value: m.TurnFiles) void {
    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);
    if (!sameLineage(s, s.owner orelse return)) return;
    if (s.status == .working) return holdFiles(s, value) catch {};
    appendFiles(s, value) catch return;
}

/// A navigation retires the capture before the runtime reports how the turn
/// ended. Keep those files until the turn's last cell is in place.
fn holdFiles(s: *View, value: m.TurnFiles) !void {
    if (s.files_head == value.head) return;
    const files = try cells.Files.copy(s.a, value) orelse return;
    s.dropHeld();
    s.held = .{ .head = value.head, .files = files };
}

fn appendHeld(s: *View) !void {
    var h = s.held orelse return;
    s.held = null;
    if (s.files_head == h.head) return h.files.deinit(s.a);
    errdefer h.files.deinit(s.a);
    try showFiles(s, h.head, h.files);
}

/// A summary cell with the turn's files. Clean turns and directories outside
/// Git add nothing.
pub fn appendFiles(s: *View, value: m.TurnFiles) !void {
    if (s.files_head == value.head) return;
    var files = try cells.Files.copy(s.a, value) orelse return;
    errdefer files.deinit(s.a);
    try showFiles(s, value.head, files);
}

fn showFiles(s: *View, head: m.NodeId, files: cells.Files) !void {
    const i = try s.block(.summary, "", false);
    s.blocks.items[i].files = files;
    s.files_head = head;
    // The record covers the turn, not individual commands. Report it once,
    // and only if the last call's group hasn't scrolled away before paint.
    if (files.truncated or files.unavailable != null) return;
    var it = mem.reverseIterator(s.calls.items[@min(s.turn_start, s.calls.items.len)..]);
    while (it.next()) |index| {
        const b = &s.blocks.items[index];
        if (b.dropped or !b.finished()) continue;
        s.invalidate(index);
        b.edited = files.list.items.len;
        break;
    }
}

/// Every block so far belongs to a durable batch. Text streamed before it
/// is final: a later model turn starts a new cell.
fn publish(s: *View, head: m.NodeId) void {
    s.published_upto = s.blocks.items.len;
    s.head = head;
    const sent = if (s.owner) |r| r.unsent.results.items.len == 0 else true;
    for (s.blocks.items, 0..) |*b, i| {
        if (b.kind == .assistant or b.kind == .thought) b.staged = false;
        if (b.typed == .unsent and sent) {
            b.typed = .sent;
            s.invalidate(i);
        }
    }
    s.streams.sealed_assistant = s.streams.assistant;
    s.streams.sealed_thought = s.streams.thought;
    s.streams.assistant = null;
    s.streams.thought = null;
}

/// Whether `r` still has the head and branch this view shows.
pub fn sameLineage(s: *const View, r: *rt) bool {
    const head = s.head orelse return false;
    const pos = r.position();
    return head == pos.head and mem.eql(u8, s.branch.items, pos.branch);
}

/// A reconcile to the same head: keep the committed cells, discard the
/// unpublished lineage blocks (notices stay), refresh the counters.
pub fn restoreState(s: *View, r: *rt) !void {
    dropUnpublished(s);
    try syncState(s, r);
}

fn syncState(s: *View, r: *rt) !void {
    const pos = r.readiness();
    s.budget = r.budget;
    s.batch_start = s.calls.items.len;
    s.unknown_effects = pos.intents;
    var pause_buf: [64]u8 = undefined;
    if (!pos.unknown) if (r.pauseReason(&pause_buf)) |why| try s.note(why);
    try tasks.setTasks(s, r.taskWindow(0));
    tasks.dropGoneStops(s, r);
    s.steering = r.steeringView();
    s.queued = s.steering.len;
    s.bg_count = pos.pending;
}

pub fn dropUnpublished(s: *View) void {
    rollback(s);
    const start = @min(s.published_upto, s.blocks.items.len);
    for (s.blocks.items[start..], start..) |*b, i| switch (b.kind) {
        .user, .assistant, .thought, .bash => {
            s.invalidate(i);
            b.dropped = true;
        },
        else => {},
    };
}

/// Only the execution record knows the directory after overrides and earlier calls.
pub fn setCallBase(s: *View, tool: m.ToolExec) !void {
    const i = findCall(s, tool.call_id) orelse return;
    const b = &s.blocks.items[i];
    if (mem.eql(u8, b.base, tool.effective_cwd)) return;
    const base = try s.a.dupe(u8, tool.effective_cwd);
    s.a.free(b.base);
    b.base = base;
    b.preview_cols = null;
    s.invalidate(i);
}

pub fn includeUsage(s: *View, node: *const m.EventNode) !void {
    if (node.kind != .model_turn) return;
    const turn = node.kind.model_turn;
    if (turn.status == .completed) (try UsageRow.get(&s.usage_rows, s.a, turn.model)).add(turn.usage);
}

/// Rebuild the cells from the lineage: under the session header at start,
/// under a divider after a change of head or branch.
pub fn restore(s: *View, r: *rt) !void {
    const first = s.head == null;
    const pos = r.position();
    s.clearHistory();
    if (first) {
        _ = try s.block(.header, "", false);
        for (s.notices) |n| try s.logLine(n);
        s.notices = &.{};
    } else {
        const line = try s.a.print("{s} {s}" ++ kit.glyph.sep ++ "#{d}", .{ s.words().branch, pos.branch, @backingInt(pos.head) });
        defer s.a.free(line);
        _ = try s.block(.divider, line, false);
    }
    s.head = pos.head;
    try put(s.a, &s.branch, pos.branch);
    s.wire = "offline";
    s.seq = 0;
    s.owner = r;
    s.can_task = r.opts.canTask();
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    const a = ar.allocator();
    // One journal record at a time: the cell keeps its own copy.
    var record = std.heap.ArenaAllocator.init(s.a);
    defer record.deinit();
    const history = try r.replay(a);
    var edits = history.edits;
    for (history.nodes) |node| {
        try includeUsage(s, node);
        if (node.kind == .user_message or node.kind == .background_result) s.turn_start = s.calls.items.len;
        if (node.kind == .context_edit) {
            try update(s, .{ .context_edited = edits[0].summary });
            edits = edits[1..];
        } else try restoreNode(s, a, node.kind);
        defer _ = record.reset(.retain_capacity);
        if (try r.journalFiles(record.allocator(), node.id)) |value| {
            try appendFiles(s, value);
            s.turn_start = s.calls.items.len;
        }
    }
    try hydrateRecent(s);
    try syncState(s, r);
    const effects = try r.effects(a);
    const intents = effects.intents;
    for (effects.missing) |p| try update(s, .{ .effects_unknown = .{ .intents = intents.len, .bg_id = p.id } });
    if (intents.len != 0) {
        const i = try s.block(.effects, try notices.pending(a, s.lang, intents), false);
        if (r.readiness().unpublished) {
            try s.blocks.items[i].doc.append(s.a, "\n");
            try s.blocks.items[i].doc.append(s.a, s.words().unpublished);
        }
    }
    s.published_upto = s.blocks.items.len;
}

/// The turn has ended: its last call closes its group, so a later turn's
/// calls never join a group already committed.
fn sealLast(s: *View) void {
    var it = mem.reverseIterator(s.calls.items);
    while (it.next()) |i| {
        const b = &s.blocks.items[i];
        if (b.state == .queued) continue;
        if (!b.sealed) s.invalidate(i);
        b.sealed = true;
        return;
    }
}

pub fn feedbackAckMessage(a: A, lang: m.Language, ack: rt.FeedbackAck) ![]const u8 {
    const words = &i18n.of(lang).feedback;
    if (ack.saved) return a.dupe(u8, if (ack.deduplicated) words.deduplicated else if (ack.binding == .pending) words.saved_pending else words.saved);
    const err_name = ack.@"error" orelse "WriteFailed";
    for ([_][2][]const u8{
        .{ "FeedbackQueueFull", words.queue_full },
        .{ "QueueFull", words.queue_full },
        .{ "RsiDisabled", words.disabled },
        .{ "FeedbackUnavailable", words.unavailable },
        .{ "FeedbackWriterUnavailable", words.unavailable },
        .{ "NoteTooLarge", words.note_too_long },
        .{ "InvalidNote", words.note_invalid },
    }) |entry| if (mem.eql(u8, err_name, entry[0])) return a.dupe(u8, entry[1]);
    return Turn.substitute(a, words.failed, err_name);
}

pub fn withoutMeter(a: A, output: []const u8) ![]const u8 {
    const before, const rest = mem.cutLast(u8, output, "\n[meter ") orelse return output;
    const line = mem.sliceTo(rest, '\n');
    if (!mem.endsWith(u8, line, "]")) return output;
    if (line.len == rest.len) return before;
    return mem.concat(a, u8, &.{ before, rest[line.len..] });
}

/// Cells for `nodes`, a lineage read from another session's journal, as
/// `restore` builds them; a context edit is skipped, having no summary here.
pub fn replay(s: *View, nodes: []const *const m.EventNode) !void {
    var ar = std.heap.ArenaAllocator.init(s.a);
    defer ar.deinit();
    for (nodes) |node| if (node.kind != .context_edit) {
        try s.io.checkCancel();
        try restoreNode(s, ar.allocator(), node.kind);
    };
    try hydrateRecent(s);
}

pub fn restoreNode(s: *View, a: A, kind: m.NodeKind) !void {
    switch (kind) {
        .bash_handover, .session_init => {},
        .background_result => |result| _ = try background(s, result),
        .user_message => |u| if (u.shell) |tool| {
            try update(s, .{ .user_command = .{ .call_id = tool.call_id, .args = .{ .command = tool.command, .timeout_s = 86400 } } });
            s.blocks.items[s.blocks.items.len - 1].typed = .sent;
            try setCallBase(s, tool);
            try update(s, rt.Report.tool(tool, tool.head_tail_output));
        } else try update(s, if (u.images.len == 0) .{ .user = u.text } else .{ .user_images = .{ .text = u.text, .images = u.images } }),
        .context_edit => unreachable,
        .model_turn => |turn| {
            if (turn.status == .interrupted) return finishIncomplete(s, turn.assistant_text, "", &.{}, .cancelled);
            if (turn.status == .incomplete) return finishIncomplete(s, turn.assistant_text, turn.reasoning_summary, turn.tool_calls, .@"error");
            if (turn.reasoning_summary.len != 0) try final(s, .thought, turn.reasoning_summary, null);
            if (turn.assistant_text.len != 0) try final(s, .assistant, turn.assistant_text, null);
            for (turn.tool_calls) |call| try update(s, .{ .tool_call = call });
        },
        .tool_exec => |tool| {
            const data = try withoutMeter(a, tool.head_tail_output);
            try setCallBase(s, tool);
            try update(s, rt.Report.tool(tool, data));
        },
    }
}
