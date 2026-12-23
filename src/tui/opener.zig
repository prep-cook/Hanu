//! Overlay mouse input and bounded, shell-free link opening.

const std = @import("std");
const proto = @import("term_proto");
const framing = @import("decoder.zig");
const history = @import("transcript.zig");
const Io = std.Io;

pub fn Opener(comptime App: type) type {
    return struct {
        const Frame = @import("frame.zig").Frame(App);

        const desktop = switch (@import("builtin").os.tag) {
            .macos => .{ .opener = "open", .linux = false },
            .linux => .{ .opener = "xdg-open", .linux = true },
            else => @compileError("unsupported Hanu host"),
        };

        fn nonempty(env: *const std.process.Environ.Map, name: []const u8) bool {
            const value = env.get(name) orelse return false;
            return value.len != 0;
        }

        pub fn copyOnly(env: *const std.process.Environ.Map) bool {
            return nonempty(env, "SSH_CONNECTION") or nonempty(env, "SSH_TTY") or
                (desktop.linux and !nonempty(env, "DISPLAY") and !nonempty(env, "WAYLAND_DISPLAY"));
        }

        fn copyLink(s: *App, uri: []const u8, remote: bool) !void {
            try s.view.enqueueCopy(uri);
            try s.view.showFeedback(if (remote) s.view.words().link_remote else s.view.words().link_fallback);
        }

        fn spawnOpener(s: *App, uri: []const u8) !std.process.Child {
            // Never search the (possibly tool-changed) cwd, or pass the provider key.
            var paths = std.mem.splitScalar(u8, s.engine.base.get("PATH") orelse "", ':');
            while (paths.next()) |dir| {
                if (!Io.Dir.path.isAbsolute(dir)) continue;
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const exe = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, desktop.opener }) catch continue;
                Io.Dir.accessAbsolute(s.io, exe, .{ .execute = true }) catch |err| switch (err) {
                    error.Canceled => return err,
                    else => continue,
                };
                return std.process.spawn(s.io, .{
                    .argv = &.{ exe, uri },
                    .environ_map = s.engine.base,
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                }) catch |err| {
                    // Zig 0.17 on Linux returns exec failure without the forked PID.
                    // Reap only this opener task's child, never a runtime worker's Bash.
                    if (desktop.linux) {
                        const linux = std.os.linux;
                        const nothread = 0x20000000; // __WNOTHREAD
                        var status: i32 = undefined;
                        while (linux.errno(linux.wait4(0, &status, nothread, null)) == .INTR) {}
                    }
                    return err;
                };
            }
            return error.FileNotFound;
        }

        /// The URI is interned until after stop joins this group. Only the TTY owner
        /// writes the queued OSC. Neither PATH lookup nor waiting holds the view lock.
        fn launch(s: *App, uri: []const u8, id: usize) void {
            var result: ?bool = null;
            defer {
                s.view.mutex.lockUncancelable(s.io);
                defer s.view.mutex.unlock(s.io);
                s.opening -= 1;
                if (id == s.view.feedback_id) {
                    if (result) |ok| {
                        s.view.clearFeedback();
                        s.view.feedback.print(s.a, "{s} {s}", .{ if (ok) s.view.words().link_opened else s.view.words().link_failed, uri }) catch {};
                    } else copyLink(s, uri, false) catch {};
                    s.wake();
                }
            }
            var child = spawnOpener(s, uri) catch return;
            result = false;
            // Threaded.wait invalidates its handle even on cancellation. Retain the
            // original for uncancelable cleanup if shutdown interrupted the wait.
            var waiter = child;
            const term = waiter.wait(s.io) catch {
                std.posix.kill(child.id.?, .KILL) catch {};
                child.kill(s.io);
                return;
            };
            result = term == .exited and term.exited == 0;
        }

        pub fn mouseEvent(s: *App, mouse: framing.Mouse) !void {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.overlay == null and !s.view.ui.fullscreen) return;
            try s.view.syncUi();
            s.pointer = mouse;
            switch (mouse.kind) {
                .release, .drag, .press => {
                    if (mouse.button != .left) return;
                    // In chat the notice has a row of its own: clearing it on a press
                    // would move the text a double click aims at.
                    if (mouse.kind == .press and (s.overlay != null or mouse.ctrl) and s.view.feedback.items.len > 0) {
                        s.view.clearFeedback();
                        s.repaint = true;
                    }
                    if (s.overlay == null) if (s.view.ui.pane) |*pane| {
                        const width = s.view.chatCols(s.terminal.screen.width);
                        // A drag and its release belong to the side that took the press.
                        if (mouse.kind == .press) {
                            if (mouse.col == width or mouse.col == width + 1) return;
                            pane.chat_focused = mouse.col < width;
                            s.repaint = true;
                        }
                        if (!pane.chat_focused) {
                            var local = mouse;
                            local.col -|= width + 2;
                            if (try pane.file.text.mouse(&s.view, local)) s.repaint = true;
                            return;
                        }
                    };
                    if (s.overlay) |*o| {
                        if (try o.mouse(&s.view, mouse)) {
                            if (o.* == .settings) if (s.hits) |hits| {
                                hits.invalidate();
                            };
                            s.repaint = true;
                        }
                    } else if (try history.mouse(&s.view, &s.view.ui.chat, mouse)) s.repaint = true;
                    if (!mouse.ctrl or mouse.kind != .press or (s.overlay != null and s.overlay.? == .model)) return;
                    const uri = if (s.terminal.window().readCell(mouse.col, mouse.row)) |cell| cell.link.uri else return;
                    if (!proto.isUrl(uri)) return;
                    s.repaint = true;
                    if (copyOnly(s.engine.base)) return copyLink(s, uri, true);
                    if (s.opening >= 4) return s.view.showFeedback(s.view.words().link_busy);
                    try s.view.feedback.print(s.a, "{s} {s}", .{ s.view.words().link_opening, uri });
                    s.openers.concurrent(s.io, launch, .{ s, uri, s.view.feedback_id }) catch return copyLink(s, uri, false);
                    s.opening += 1;
                },
                .wheel_up, .wheel_down => {
                    const by: i64 = if (mouse.kind == .wheel_up) -3 else 3;
                    if (s.overlay == null) if (s.view.ui.pane) |*pane| {
                        const width = s.view.chatCols(s.terminal.screen.width);
                        if (mouse.col >= width) {
                            if (mouse.col >= width + 2) try pane.file.text.scroll(s.a, null, by);
                            s.repaint = true;
                            return;
                        }
                    };
                    try Frame.ensureTranscript(s);
                    if (s.overlay) |*o| {
                        o.scroll(&s.view, by) catch |err| {
                            s.closeOverlay();
                            try s.view.noteError(err);
                        };
                    } else history.scroll(&s.view, &s.view.ui.chat, by);
                },
                .move => {
                    if (!Frame.syncPointer(s)) return;
                    // OSC 22 alone: don't schedule a new paint for hover.
                    if (s.held) {
                        const vx = s.terminal;
                        const w = s.tty.writer();
                        try w.print(@import("vaxis").ctlseqs.osc22_mouse_shape, .{@tagName(vx.screen.mouse_shape)});
                        try w.flush();
                        vx.screen_last.mouse_shape = vx.screen.mouse_shape;
                    }
                    return;
                },
            }
            s.repaint = true;
        }
    };
}
