//! Compose inline and alternate screens; commit finished rows to scrollback.

const std = @import("std");
const Region = @import("region.zig");
const Sessions = @import("panel/sessions.zig");
const chrome = @import("chrome.zig");
const v = @import("vaxis");
const overlays = @import("panel/overlays.zig");
const cells = @import("cells.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const history = @import("transcript.zig");
const symbols = @import("symbols.zig");
const term = @import("term.zig");

pub fn ttySize(tty: *v.Tty) !v.Winsize {
    var sz = try tty.getWinsize();
    if (sz.cols == 0) sz.cols = 80;
    if (sz.rows == 0) sz.rows = 24;
    return sz;
}

pub fn Frame(comptime App: type) type {
    return struct {
        const PanelIO = @import("panel_io.zig").PanelIO(App);

        /// Cells the joins published, such as a cancellation's receipt, as plain
        /// lines below the rows `release` left. The caller has checked `owns`.
        pub fn printLate(s: *App) void {
            if (s.region.rows == 0) return;
            var frame = std.heap.ArenaAllocator.init(s.a);
            defer frame.deinit();
            const a = frame.allocator();
            s.view.mutex.lockUncancelable(s.io);
            defer s.view.mutex.unlock(s.io);
            s.view.syncUi() catch {};
            const w = s.tty.writer();
            const rows = sheet(a, @max(1, s.region.cols - 1), @max(1, s.region.rows)) catch return;
            while (history.committing(&s.view)) {
                rows.clear();
                const n = history.commitInto(&s.view, a, rows) catch break;
                if (n == 0) break;
                for (0..n) |y| {
                    var line: Io.Writer.Allocating = .init(a);
                    var x: u16 = 0;
                    while (x < rows.width) {
                        const cell = rows.readCell(x, @intCast(y)).?;
                        line.writer.writeAll(if (cell.char.grapheme.len == 0) " " else symbols.glyph(s.region.symbols, cell.char.grapheme)) catch return;
                        x += @max(1, cell.char.width);
                    }
                    w.print("{s}\n", .{std.mem.trimEnd(u8, line.written(), " ")}) catch return;
                }
            }
            w.flush() catch {};
        }

        pub fn syncPointer(s: *App) bool {
            const mouse = s.pointer orelse return false;
            const uri = if (!s.terminal.state.alt_screen) "" else if (s.terminal.window().readCell(mouse.col, mouse.row)) |cell| cell.link.uri else "";
            const map = s.view.ui.hits orelse if (s.hits) |hits| hits.current() else null;
            const shape: v.Mouse.Shape = if (uri.len != 0 or (map != null and map.?.at(mouse) != null)) .pointer else .default;
            if (s.terminal.screen.mouse_shape == shape) return false;
            s.terminal.setMouseShape(shape);
            return true;
        }

        fn winsize(rows: u16, cols: u16) v.Winsize {
            return .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 };
        }

        pub fn sheet(a: A, cols: u16, rows: u16) !v.Window {
            const screen = try a.create(v.Screen);
            screen.* = try v.Screen.init(a, winsize(rows, cols));
            return .{ .screen = screen, .width = cols, .height = rows, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
        }

        /// The model picker and the /resume list cover the bottom of chat. The /resume
        /// preview fills the window like the other overlays.
        pub fn panel(s: *App) ?*overlays.Overlay {
            if (s.overlay != null and s.overlay.? == .model) return &s.overlay.?;
            const list = PanelIO.sessionList(s) orelse return null;
            return if (list.mode == .preview) null else &s.overlay.?;
        }

        /// A panel that replaces chat rather than covering its bottom rows.
        pub fn fullWindow(s: *App) bool {
            return s.overlay != null and panel(s) == null;
        }

        /// Rows of chat left above a bottom panel. The /resume list leaves the
        /// header and gap visible only if the full list fits.
        fn panelKeep(o: *const overlays.Overlay, rows: u16, cols: u16) u16 {
            if (o.* == .model) return rows -| o.model.height();
            const keep = cells.headerRows(cols -| 1) + 1;
            return if (rows >= keep + Sessions.full_rows) keep else 0;
        }

        /// Called under view.mutex, like paint. Scrolling changes the anchor,
        /// not the measured rows, so successive steps share a frame.
        pub fn ensureTranscript(s: *App) !void {
            const view = if (s.overlay) |*o| switch (o.*) {
                .transcript => &s.view,
                .sessions => |*list| list.shown orelse return,
                else => return,
            } else &s.view;
            const size = if (s.held)
                try ttySize(s.tty)
            else if (s.view.ui.fullscreen)
                winsize(s.terminal.screen.height, s.terminal.screen.width)
            else
                winsize(s.region.rows, s.region.cols);
            if (size.cols == 0 or size.rows == 0) return;
            var frame = std.heap.ArenaAllocator.init(s.a);
            defer frame.deinit();
            const a = frame.allocator();
            const o = if (s.overlay) |*overlay| overlay else return chrome.ensureChat(view, a, view.chatCols(size.cols), size.rows, &s.editor);
            const vp = &view.ui.transcript;
            const port = vp.selection.port;
            const height = history.bodyHeight(size.rows);
            if (height == 0 and !view.current(vp)) return;
            if (history.ready(view, vp) and port.width == size.cols and port.height == height) return;
            // Only the frame after the movement reaches the terminal.
            try o.render(&s.view, a, try sheet(a, size.cols, size.rows), s.view.palette());
        }

        pub fn enter(s: *App, w: *Io.Writer, size: v.Winsize) !void {
            const vx = s.terminal;
            s.saved = vx.state.cursor;
            try vx.enterAltScreen(w);
            if (!vx.state.mouse) try vx.setMouseMode(w, true);
            try vx.resize(s.a, w, size);
        }

        /// Under view.mutex. Fullscreen and its panels share one grid.
        pub fn paint(s: *App, a: A, w: *Io.Writer, rows: u16, cols: u16, caret: ?[2]u16) !void {
            try s.view.syncUi();
            const vx = s.terminal;
            s.fitPane(cols);
            if (s.view.ui.pane) |*pane| {
                pane.covered = s.overlay != null;
                if (pane.content == .progress) pane.content.progress.prompted = null;
            }
            const modal = fullWindow(s);
            // A bottom panel, /model, /effort or /resume, takes the mouse while open.
            const bottom = panel(s) != null;
            if (s.overlay != null and s.overlay.? == .model) s.overlay.?.model.busy = s.busy();
            errdefer resetMouse(s, w) catch {};
            const chat = s.view.ui.fullscreen and s.overlay == null;
            if (!modal and !bottom and !chat) if (s.hits) |hits| hits.invalidate();
            defer s.view.ui.hits = null;
            if (s.view.ui.fullscreen or modal) {
                s.view.previews.begin();
                if (!vx.state.alt_screen) try enter(s, w, winsize(rows, cols));
                if (vx.screen.width != cols or vx.screen.height != rows) {
                    // Resize replaces both screens, not the terminal's actual OSC 22 shape.
                    const sent = vx.screen_last.mouse_shape;
                    try vx.resize(s.a, w, winsize(rows, cols));
                    vx.screen_last.mouse_shape = sent;
                }
                // In fullscreen restore already put the divider in the transcript.
                if (s.view.ui.fullscreen) s.page_break = false;

                if (modal) {
                    if (s.hits) |hits| s.view.ui.hits = hits.begin(vx.window(), s.opened.load(.monotonic));
                    const o = &s.overlay.?;
                    if (o.* == .settings) o.settings.config.busy = s.busy();
                    try o.render(&s.view, a, vx.window(), s.view.palette());
                } else {
                    if (chat) if (s.hits) |hits| {
                        s.view.ui.hits = hits.begin(vx.window(), s.opened.load(.monotonic));
                    };
                    const win = vx.window();
                    if (chat and s.view.ui.pane != null) {
                        const pane = &s.view.ui.pane.?;
                        const width = s.view.chatCols(cols);
                        const pal = s.view.palette();
                        @import("ui.zig").paneDivider(pal, win.child(.{ .x_off = width, .width = 2 }));
                        const side = win.child(.{ .x_off = width + 2 });
                        switch (pane.content) {
                            .reader => |*file| try file.text.render(&s.view, a, side, pal, .{ .title = "", .reader = file }),
                            .progress => |*progress| try progress.render(a, side, &s.view),
                        }
                        try chrome.render(&s.view, a, win.child(.{ .width = width }), &s.editor);
                        if (!pane.chat_focused) win.hideCursor();
                    } else try chrome.render(&s.view, a, win, &s.editor);
                    if (bottom) if (s.hits) |hits| {
                        s.view.ui.hits = hits.begin(vx.window(), s.opened.load(.monotonic));
                    };
                    if (panel(s)) |o| try o.render(&s.view, a, vx.window().child(.{ .y_off = panelKeep(o, rows, cols) }), s.view.palette());
                }
                _ = syncPointer(s);
                try symbols.render(s.region.symbols, vx, w);
                if (s.hits) |hits| {
                    try w.flush();
                    hits.publish();
                }
                return;
            }
            if (vx.state.alt_screen) try leaveOverlay(s, w, rows, cols);
            if (bottom != vx.state.mouse) {
                if (bottom) try vx.setMouseMode(w, true) else try resetMouse(s, w);
            }
            const r = &s.region;
            const reprint = switch (r.change(rows, cols)) {
                .none => false,
                .taller => !try r.taller(vx, w, rows, if (caret) |c| c[0] else null),
                .reprint => true,
            };
            // A reprint goes out in one write: until then the old screen stays.
            var whole: Io.Writer.Allocating = .init(s.a);
            defer whole.deinit();
            const out = if (reprint) &whole.writer else w;
            try out.writeAll(v.ctlseqs.sync_set);
            if (reprint) {
                // Clear the screen and the scrollback, then commit every cell again
                // at the new size.
                try r.reprint(vx, out, rows, cols);
                s.view.ui.commit = .{};
            }
            if (s.page_break) {
                s.page_break = false;
                try r.pageBreak(vx, out);
            }
            try commit(s, a, out);
            // Only the popup and bottom panels may cover committed rows.
            const live = try sheet(a, r.cols, r.rows);
            var top: u16 = undefined;
            var live_rows: u16 = 0;
            var cover: usize = undefined;
            if (panel(s)) |o| {
                const keep = panelKeep(o, r.rows, r.cols);
                top = keep;
                cover = r.tail.items.len -| keep;
                // This sheet already uses terminal coordinates. After settle,
                // row y is copied to y - origin in the region at origin.
                if (s.hits) |hits| {
                    s.view.ui.hits = hits.begin(live, s.opened.load(.monotonic));
                }
                try o.render(&s.view, a, live.child(.{ .y_off = top }), s.view.palette());
            } else {
                try chrome.render(&s.view, a, live, &s.editor);
                top = s.view.ui.live_top;
                live_rows = s.view.ui.live_rows;
                cover = s.view.ui.popup_rows;
            }
            const live_h = live_rows + (r.rows - top);
            try r.settle(vx, out, live_h, @intCast(@min(cover, live_h)));
            const win = vx.window();
            win.clear();
            // Settle may scroll off shell or tail rows. Only now do we know
            // where the next committed row would land.
            const start = @min(r.height() - live_h, r.tail.items.len);
            r.paintTail(win, start);
            for (0..live_rows) |y| copyRow(win, start + y, live, y);
            for (top..r.rows) |y| copyRow(win, y - r.origin, live, y);
            const cursor = live.screen.cursor;
            if (live.screen.cursor_vis and cursor.row >= top and cursor.row < r.rows) {
                win.showCursor(cursor.col, cursor.row - r.origin);
            } else win.hideCursor();
            if (bottom) _ = syncPointer(s);
            try symbols.render(s.region.symbols, vx, out);
            // With no cell or cursor change vaxis emits nothing, leaving our
            // sync_set buffered. Close it before flushing the picker map.
            if (bottom and !reprint and out.end != 0) try out.writeAll(v.ctlseqs.sync_reset);
            if (reprint) {
                try w.writeAll(whole.written());
                try w.flush();
            }
            if (bottom) if (s.hits) |hits| {
                try w.flush();
                hits.publish();
            };
        }

        fn copyRow(win: v.Window, to: usize, src: v.Window, from: usize) void {
            for (0..src.width) |x| win.writeCell(@intCast(x), @intCast(to), src.readCell(@intCast(x), @intCast(from)).?);
        }

        /// Commit finished cells a screen of rows at a time, each painted before it
        /// can scroll away.
        fn commit(s: *App, a: A, w: *Io.Writer) !void {
            const vx = s.terminal;
            const r = &s.region;
            if (!history.committing(&s.view)) return;
            // One sheet for every chunk: a reprint commits the whole transcript.
            const rows_ = try sheet(a, @max(1, r.cols - 1), r.rows);
            while (history.committing(&s.view)) {
                rows_.clear();
                const n = try history.commitInto(&s.view, a, rows_);
                if (n == 0) break;
                // Settle between chunks only. The caller fits the last chunk and
                // the live area together so they scroll just once.
                if (r.tail.items.len > r.height()) try r.settle(vx, w, 0, 0);
                for (0..n) |y| {
                    const row = try Region.capture(r.a, rows_, @intCast(y));
                    errdefer row.deinit(r.a);
                    try r.tail.append(r.a, row);
                }
            }
        }

        pub fn resetMouse(s: *App, w: *Io.Writer) !void {
            const vx = s.terminal;
            s.pointer = null;
            if (s.hits) |hits| hits.invalidate();
            if (vx.screen_last.mouse_shape != .default) try w.print(v.ctlseqs.osc22_mouse_shape, .{"default"});
            vx.screen.mouse_shape = .default;
            vx.screen_last.mouse_shape = .default;
            if (vx.state.mouse) {
                try vx.setMouseMode(w, false);
                vx.state.mouse = false; // vaxis leaves the flag set
                // Its reset ends focus reports too. A terminal may answer this at
                // once, so not when the terminal goes to another program.
                if (s.held) try w.writeAll(term.focus_set);
            }
        }

        /// Restore the saved primary cursor before repainting the region.
        pub fn leaveOverlay(s: *App, w: *Io.Writer, rows: u16, cols: u16) !void {
            const vx = s.terminal;
            try resetMouse(s, w);
            try vx.exitAltScreen(w);
            vx.state.cursor = s.saved;
            // Resized meanwhile: paint reprints, or finds a taller region from the
            // caret. Moving up by the saved row could pass the region's top.
            if (rows == s.region.rows and cols == s.region.cols) try s.region.regrid(vx, w);
        }

        /// Leave only the committed rows on screen at exit.
        pub fn finishScreen(s: *App) void {
            const w = s.tty.writer();
            const size = s.tty.getWinsize() catch winsize(s.region.rows, s.region.cols);
            finishTo(s, w, size.rows, size.cols) catch {};
            w.flush() catch {};
        }

        /// The terminal may have changed size behind an overlay: leave it at the
        /// current size and reprint, as a frame would.
        pub fn finishTo(s: *App, w: *Io.Writer, rows: u16, cols: u16) !void {
            // A start that failed before the region began left nothing on screen.
            if (s.region.rows == 0 or s.stale) return;
            try s.view.syncUi();
            if (s.terminal.state.alt_screen) leaveOverlay(s, w, rows, cols) catch {};
            if (rows != 0 and cols != 0 and s.region.change(rows, cols) != .none) {
                try s.region.reprint(s.terminal, w, rows, cols);
                s.view.ui.commit = .{};
            }
            // Cells published while an overlay was open have not committed yet.
            var frame = std.heap.ArenaAllocator.init(s.a);
            defer frame.deinit();
            try commit(s, frame.allocator(), w);
            try s.region.settle(s.terminal, w, 0, 0);
            try s.region.finish(s.terminal, w);
        }
    };
}
