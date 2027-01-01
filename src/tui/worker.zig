//! Turn ownership, runtime callbacks, control admission and task-window polling.

const std = @import("std");
const View = @import("view.zig");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
const Editor = @import("editor.zig").Editor;
const image_input = @import("image_input.zig");
const Io = std.Io;
const i18n = @import("i18n.zig");
const notices = @import("notices.zig");
const projection = @import("projection.zig");
const task_view = @import("tasks_view.zig");

pub fn Worker(comptime App: type) type {
    return struct {
        const PanelIO = @import("panel_io.zig").PanelIO(App);

        pub fn resized(ptr: *anyopaque) void {
            const s: *App = @ptrCast(@alignCast(ptr));
            s.wake();
        }

        pub fn observer(s: *App) rt.Observer {
            return .{ .ptr = s, .receive = observe, .movable = observeMovable, .files = observeFiles, .notifyIdle = resized, .tasks = observeTasks, .steering = observeSteering, .recall = transfer, .feedback_targets = observeFeedbackTargets, .ended = observeEnded };
        }

        fn observeFeedbackTargets(ptr: *anyopaque, choices: []const rt.FeedbackTargetChoice) !void {
            const s: *App = @ptrCast(@alignCast(ptr));
            if (s.engine.exiting.load(.acquire)) return;
            try PanelIO.installFeedback(s, choices);
            s.wake();
        }

        fn observeMovable(ptr: *anyopaque, info: rt.Movable) !void {
            const s: *App = @ptrCast(@alignCast(ptr));
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.view.running != null) s.view.movable = info;
        }

        fn observeFiles(ptr: *anyopaque, value: m.TurnFiles) void {
            const s: *App = @ptrCast(@alignCast(ptr));
            projection.receiveFiles(&s.view, value);
        }

        fn observeEnded(ptr: *anyopaque) void {
            const s: *App = @ptrCast(@alignCast(ptr));
            s.turn_ended.store(true, .release);
        }

        pub fn observeTasks(ptr: *anyopaque, tasks: rt.TaskViews) void {
            const s: *App = @ptrCast(@alignCast(ptr));
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.window_asked == tasks.cursor) s.window_asked = null;
            // An unchanged version still brings the window Progress asked for.
            const asked = tasks.cursor == s.view.task_cursor and tasks.cursor != s.view.window_cursor;
            if (s.view.task_version == tasks.version and !asked) return;
            task_view.setTasks(&s.view, tasks) catch {};
            // A refresh of another window also rereads the one Progress lists.
            if (tasks.cursor != s.view.task_cursor) ownWindow(s) catch {};
            s.wake();
        }

        fn observeSteering(ptr: *anyopaque, queued: rt.SteeringView, invalidate: bool) void {
            const s: *App = @ptrCast(@alignCast(ptr));
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (invalidate) s.loan = null;
            if (std.meta.eql(s.view.steering, queued)) return;
            s.view.steering = queued;
            s.view.queued = queued.len;
            s.wake();
        }

        fn transfer(ptr: *anyopaque, request: u64, raw: ?[]const u8) bool {
            const s: *App = @ptrCast(@alignCast(ptr));
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.request != request) return false;
            const buf = s.loan orelse return false;
            s.loan = null;
            const text = raw orelse return false;
            if (s.overlay != null or s.received != 0 or text.len == 0 or text.len > buf.len) return false;
            @memcpy(buf[0..text.len], text);
            s.received = text.len;
            return true;
        }

        pub fn receiveEdit(s: *App) void {
            if (s.received == 0) return;
            std.debug.assert(s.editor.bytes.items.len == 0 and s.editor.draft == null);
            s.editor.forget(s.a);
            s.editor.bytes.items.len = s.received;
            s.editor.drafts +%= 1;
            s.editor.cursor = s.editor.own(0, s.received);
            s.editor.armed = null;
            s.editor.goal = null;
            s.received = 0;
        }

        pub fn recall(s: *App) !void {
            const req: rt.Command = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (s.overlay != null or s.loan != null) return;
                if (s.editor.bytes.items.len != 0 or s.editor.draft != null) return s.view.note(s.view.words().empty_editor);
                const tail = s.engine.mail().tail;
                if (tail == 0) return s.view.note(s.view.words().not_queued);
                try s.editor.bytes.ensureTotalCapacity(s.a, Editor.limit);
                s.request = try std.math.add(u64, s.request, 1);
                s.loan = s.editor.bytes.allocatedSlice();
                break :blk .{ .recall = .{ .tail = tail, .request = s.request } };
            };
            // Idle ctl drains synchronously, so never post while holding view.mutex.
            const accepted = ctl(s, req);
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            receiveEdit(s);
            _ = accepted catch |err| {
                s.loan = null;
                if (err == error.QueueFull) return s.view.note(s.view.words().queue_full);
                return err;
            };
        }

        pub fn observe(ptr: *anyopaque, e: rt.Report) !void {
            const s: *App = @ptrCast(@alignCast(ptr));
            // These replace the overlay: the settings readers end first, before
            // view.mutex, which they take to deliver.
            const replaces = switch (e) {
                .inspect, .reconciled, .effects_resolved => true,
                else => false,
            };
            if (replaces) s.readers.lockUncancelable(s.io);
            defer if (replaces) s.readers.unlock(s.io);
            if (e == .inspect) {
                try PanelIO.inspect(s, e.inspect);
                return s.wake();
            }
            // A cancelled command can take seconds to end: keep a panel opened meanwhile.
            const keeps = e == .reconciled and e.reconciled.action == .cancel;
            if (replaces and !keeps) PanelIO.cancelReaders(s);
            const should_wake = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                switch (e) {
                    .inspect => unreachable,
                    .reconciled, .effects_resolved => {
                        const same = projection.sameLineage(&s.view, s.engine);
                        // The runtime drops these when the lineage changes.
                        const lost = !same and for (s.view.blocks.items) |*b| {
                            if (b.typed == .unsent) break true;
                        } else false;
                        const serial = if (s.overlay) |*o| o.focusedCall(&s.view) else null;
                        if (!keeps or !same) s.closeOverlay();
                        // closeOverlay queues only the departing surface. A replacement
                        // also queues a history reset; the TTY consumes both under this lock.
                        if (same) try projection.restoreState(&s.view, s.engine) else {
                            try projection.restore(&s.view, s.engine);
                            s.page_break = true;
                        }
                        if (s.overlay) |*o| o.followCall(&s.view, serial);
                        if (e == .reconciled) switch (e.reconciled.action) {
                            .clear, .rewind, .branch => {
                                s.view.todo.deinit(s.a);
                                s.view.changes.close_pane = true;
                                s.view.task_cursor = 0;
                            },
                            .cancel, .segment => {},
                        };
                        if (e == .effects_resolved) {
                            const ack = e.effects_resolved;
                            const receipt = try s.a.print("{s} {s} #{d} · {s} {d} · {s}", .{ s.view.words().unlocked, ack.branch, @backingInt(ack.head), s.view.words().acknowledged, ack.cleared, s.view.words().workspace });
                            defer s.a.free(receipt);
                            try s.view.note(receipt);
                        } else if (e.reconciled.action != .cancel) {
                            const text = try s.a.print("{s}{s}", .{ if (lost) i18n.of(s.view.lang).shell.dropped else "", s.view.words().workspace });
                            defer s.a.free(text);
                            try s.view.note(text);
                        }
                    },
                    else => {
                        const serial = if (s.overlay) |*o| o.focusedCall(&s.view) else null;
                        if (e == .published) {
                            var walk = s.engine.published();
                            while (try walk.next()) |node| {
                                if (node.id == s.view.head) break;
                                if (node.kind == .tool_exec) try projection.setCallBase(&s.view, node.kind.tool_exec);
                                try projection.includeUsage(&s.view, node);
                            }
                        }
                        if (e == .feedback_ack) {
                            const ack = e.feedback_ack;
                            s.fb_in_flight -|= 1;
                            if (!ack.saved) {
                                s.fb_failed += 1;
                                // An earlier write can fail while this thread submits the next one.
                                if (!ack.written) if (s.fb_submit_thread) |tid| {
                                    if (tid == std.Thread.getCurrentId()) s.fb_sync_refused = true;
                                };
                            }
                        }
                        try projection.update(&s.view, e);
                        if (s.overlay) |*o| switch (e) {
                            .tool_call, .tool_started, .tool_preview, .tool_summary, .turn_incomplete, .rollback, .status => o.followCall(&s.view, serial),
                            else => {},
                        };
                    },
                }
                // Update the view on every report, but wake for passive streams at most once per
                // 1000 ms settle window. Keys, resize and phase changes do not wait for that window.
                switch (e) {
                    .text, .reasoning, .tool_preview => {
                        const ms = Io.Clock.awake.now(s.io).toMilliseconds();
                        if (ms < s.next_stream_frame) break :blk false;
                        s.next_stream_frame = ms + 1000;
                    },
                    .tool_started, .user, .user_images => s.next_stream_frame = 0,
                    else => {},
                }
                break :blk true;
            };
            if (e == .tool_summary) try PanelIO.readTodo(s);
            if (should_wake) s.wake();
        }

        pub fn refusal(target: anytype, err: anyerror) !void {
            if (err == error.EffectsUnknown) return target.notify(.verify);
            const view = if (@TypeOf(target) == *View) target else &target.view;
            const text = try @import("turn_status.zig").substitute(view.a, view.words().failed_with, @errorName(err));
            defer view.a.free(text);
            return target.note(text);
        }

        /// Without an origin, `msg` is a command the user typed.
        fn turn(s: *App, origin: ?rt.Origin, msg: ?[]const u8, images: []const []const u8) void {
            defer {
                if (msg) |b| s.a.free(b);
                image_input.free(s.a, images);
                s.finished.store(true, .release);
                s.wake();
            }
            const ran = if (origin) |from| s.engine.runWithImages(from, msg, images) else s.engine.runShell(msg.?);
            ran catch |err| {
                if (err != error.Canceled and err != error.ProviderFailed and err != error.MissingCredential) {
                    s.view.mutex.lockUncancelable(s.io);
                    defer s.view.mutex.unlock(s.io);
                    refusal(&s.view, err) catch {};
                }
            };
        }

        pub fn startTurn(s: *App, origin: ?rt.Origin, msg: ?[]const u8, images: []const []const u8) !void {
            const owned = if (msg) |b| try s.a.dupe(u8, b) else null;
            errdefer if (owned) |b| s.a.free(b);
            const copies = try s.a.alloc([]const u8, images.len);
            @memset(copies, "");
            errdefer image_input.free(s.a, copies);
            for (images, copies) |b, *copy| copy.* = try s.a.dupe(u8, b);
            s.finished.store(false, .release);
            s.turn_ended.store(false, .release);
            s.worker = try s.io.concurrent(turn, .{ s, origin, owned, copies });
        }

        pub fn joinFinished(s: *App) !bool {
            if (s.worker == null or !s.finished.load(.acquire)) return true;
            s.worker.?.await(s.io);
            s.worker = null;
            // A poisoned store cannot publish a final status. Close the local clock
            // after the owner has returned, without writing to the store or Report.
            if (!s.engine.readiness().usable) {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (s.view.status == .working) {
                    try projection.update(&s.view, .{ .status = .{ .@"error" = .{ .msg = "ReopenRequired" } } });
                    s.repaint = true;
                }
            }
            const drained = try drain(s);
            try bgSettled(s);
            return drained;
        }

        pub fn endTurn(s: *App) !void {
            if (!try joinFinished(s) or s.worker != null) return;
            if (s.engine.mail().work and !try drain(s)) return;
            const ready = s.engine.readiness();
            if (!ready.usable or ready.unknown) return s.engine.clearInputs();
            if (s.quitting or s.engine.held) return;
            if (s.engine.steered != 0) return startTurn(s, .human, null, &.{});
            if (s.engine.canAutoWake()) try startTurn(s, .background, null, &.{});
        }

        pub fn stop(s: *App) void {
            s.openers.cancel(s.io);
            s.exports.await(s.io) catch {};
            image_input.Input(App).stop(s);
            @import("file_picker.zig").Input(App).stop(s);
            s.previews.cancel(s.io);
            s.git_probe.cancel(s.io);
            PanelIO.stopReaders(s);
            if (s.worker) |*f| {
                s.engine.post(.cancel) catch unreachable; // coalesces even at capacity
                f.await(s.io);
            }
            s.closeOverlay();
            s.editor.deinit(s.a);
        }

        fn drain(s: *App) !bool {
            while (true) {
                s.engine.drainCommands() catch |err| switch (err) {
                    error.NotCommittedBoundary, error.TaskUnavailable => {
                        try s.note(notices.plain(&s.view, @errorName(err)));
                        // With the worker joined, only the TTY posts commands. A
                        // refusal before the last command is not its admission result.
                        if (s.engine.mail().commands) continue;
                        return false;
                    },
                    error.EffectsUnknown, error.ReopenRequired => {
                        try refusal(s, err);
                        if (s.engine.mail().work) s.wake();
                        return false;
                    },
                    else => return err,
                };
                return true;
            }
        }

        pub fn ctl(s: *App, c: rt.Command) !bool {
            if (c == .bg) {
                // Remembered before the worker can answer it, and only once accepted.
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                try s.view.asked.ensureUnusedCapacity(s.a, 1);
                try s.engine.post(c);
                s.view.asked.appendAssumeCapacity(c.bg);
            } else if (c == .move_to_background) {
                s.engine.moveToBackground(c.move_to_background) catch |err| {
                    if (err != error.QueueFull) return err;
                    try s.note(s.view.words().queue_full);
                    return false;
                };
            } else try s.engine.post(c);
            if (c == .move_to_background or c == .cancel) {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                // A move only consumes its own token, not a new sibling's.
                if (s.view.movable) |info| {
                    if (c == .cancel or std.meta.eql(info.token, c.move_to_background)) s.view.movable = null;
                }
            }
            if (s.worker != null) return true;
            const accepted = try drain(s);
            try bgSettled(s);
            return accepted;
        }

        pub const FeedbackOutcome = enum { accepted, queue_full, refused };

        /// Submit feedback non-blocking via the runtime mailbox. While idle, synchronous
        /// refusals (such as writer queue full or unavailable storage) are detected on this
        /// thread so callers can keep the draft or picker open.
        pub fn submitFeedback(s: *App, input: rt.FeedbackInput) !FeedbackOutcome {
            {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                s.fb_in_flight += 1;
                s.fb_submit_thread = std.Thread.getCurrentId();
                s.fb_sync_refused = false;
            }
            defer {
                s.view.mutex.lockUncancelable(s.io);
                defer s.view.mutex.unlock(s.io);
                s.fb_submit_thread = null;
            }
            _ = ctl(s, .{ .feedback = input }) catch |err| {
                s.view.mutex.lockUncancelable(s.io);
                defer s.view.mutex.unlock(s.io);
                s.fb_in_flight -|= 1;
                if (err == error.QueueFull) return .queue_full;
                return err;
            };
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            return if (s.fb_sync_refused) .refused else .accepted;
        }

        /// With the worker joined and the queue empty, every `/bg` command has its
        /// answer: one still waiting was refused.
        fn bgSettled(s: *App) !void {
            if (s.engine.mail().commands) return;
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try task_view.bgSettled(&s.view);
        }

        /// Coalesce Progress and live-pager requests by cursor. Only a poll tick retries a refused post.
        pub fn askWindow(s: *App, why: enum { ask, retry }) !void {
            const cursor = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (!watching(s)) return;
                const at = s.view.task_cursor;
                switch (why) {
                    .ask => if (s.window_refused == at) return,
                    .retry => {
                        const refused = s.window_refused orelse return;
                        s.window_refused = null;
                        if (refused != at) return;
                    },
                }
                if (at == s.view.window_cursor or s.window_asked == at) return;
                s.window_asked = at;
                break :blk at;
            };
            // Idle ctl drains synchronously, so never post while holding view.mutex.
            _ = ctl(s, .{ .task_window = cursor }) catch |err| {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (s.window_asked == cursor) s.window_asked = null;
                if (err != error.QueueFull) return err;
                s.window_refused = cursor;
            };
        }

        /// A slow frame must not push back the absolute deadline of a live panel.
        pub fn pollWait(s: *const App, interval: i32) i32 {
            if (!s.poll_wait) return interval;
            const left = s.poll_at - Io.Clock.awake.now(s.io).toMilliseconds();
            return @intCast(std.math.clamp(left, 1, 1000));
        }

        /// Progress, or the pager on a running background task.
        pub fn watching(s: *const App) bool {
            if (s.overlay) |*o| return o.* == .progress or o.task() != null;
            return s.view.progressPane();
        }

        /// Once per second, refresh Progress and the live pager. While idle the TTY
        /// owns the runtime; during turns retry refused posts and use copied rows.
        /// A key redraw before the deadline touches no file.
        pub fn pollTasks(s: *App, now: i64) !void {
            const cursor = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                if (!watching(s)) return;
                // A key's redraw before the deadline reads neither the window nor the pager's file.
                if (now < s.poll_at) return;
                s.poll_at = now + 1000;
                if (s.worker != null or s.view.owner == null) break :blk null;
                break :blk s.view.task_cursor;
            };
            if (cursor == null and s.worker != null) try askWindow(s, .retry);
            // Borrowed until the next call; copied under the view lock.
            const tasks = if (cursor) |at| s.engine.taskWindow(at) else null;
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (tasks) |rows| try task_view.setTasks(&s.view, rows);
            if (s.visibleProgress()) |p| return p.refreshTail(&s.view, now);
            const o = if (s.overlay) |*o| o else return;
            const id = o.task() orelse return;
            if (task_view.settled(&s.view, id)) |b| return o.pager.backgroundFacts(s.a, s.engine, b.archive, b.bg.?, false);
            const facts = (task_view.findTask(&s.view, id) orelse return).progress orelse return;
            var buf: [128]u8 = undefined;
            try o.pager.backgroundFacts(s.a, s.engine, try livePath(&buf, id, facts), facts, true);
        }

        /// A running task's own archive by full ID, once it has one.
        pub fn livePath(buf: *[128]u8, id: m.task.Id, facts: m.task.Progress) !?[]const u8 {
            if (!facts.hasArchive()) return null;
            var name: [64]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&name);
            return try m.task.archivePath(buf, try id.text(fixed.allocator()));
        }

        /// On the owner's thread: the window Progress asked for. Caller holds view.mutex.
        fn ownWindow(s: *App) !void {
            try task_view.setTasks(&s.view, s.engine.taskWindow(s.view.task_cursor));
        }
    };
}
