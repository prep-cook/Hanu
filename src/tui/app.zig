//! One TTY owner: drain input and worker notifications, then paint one vaxis frame.

const std = @import("std");
const Region = @import("region.zig");
const Sessions = @import("panel/sessions.zig");
const proto = @import("term_proto");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const m = @import("hanu_model");
pub const theme = @import("theme.zig");
pub const ModelChoice = @import("model_choice.zig");
pub const Config = @import("panel/config.zig");
pub const Setup = @import("setup.zig");
pub const slash = @import("slash.zig");
const View = @import("view.zig");
const overlays = @import("panel/overlays.zig");
const Hit = @import("hit.zig");
const framing = @import("decoder.zig");
const Editor = @import("editor.zig").Editor;
const Io = std.Io;
const A = std.mem.Allocator;
const posix = std.posix;
const term = @import("term.zig");
const i18n = @import("i18n.zig");
const history = @import("transcript.zig");
const projection = @import("projection.zig");
const symbols = @import("symbols.zig");

const Opener = @import("opener.zig").Opener(App);
const External = @import("external.zig").External(App);
const Worker = @import("worker.zig").Worker(App);
const PanelIO = @import("panel_io.zig").PanelIO(App);
const Commands = @import("commands.zig").Commands(App);
const image_input = @import("image_input.zig");
const Images = image_input.Input(App);
const Files = @import("file_picker.zig").Input(App);
const Frame = @import("frame.zig").Frame(App);
const Terminal = term.Terminal(App);
const App = @This();

/// The command line /resume continues with; src/app/cli.zig tests it against the parser.
pub const relaunch = @import("relaunch.zig");
pub const Notice = View.Notice;

pub const recover = term.recover;

a: A,
io: Io,
engine: *rt,
view: View,
config_dir: ?[]const u8 = null,
config: ?Config.Service = null,
selection: ?ModelChoice.Service = null,
display: Config.Display = .{},
cache_dir: ?Io.Dir = null,
skills: []const []const u8,
wake_fds: [2]posix.fd_t,
editor: Editor = .{},
// Under view.mutex the TTY can lend its empty, preallocated storage to
// exactly one recall. Only the TTY publishes the resulting editor length.
request: u64 = 0,
loan: ?[]u8 = null,
received: usize = 0,
read_buf: [8192]u8 = undefined,
decoder: framing.Decoder = .{},
paste_overlay: ?u64 = null,
worker: ?Io.Future(void) = null,
/// When Progress or a live pager next reads the task window while idle.
poll_at: i64 = 0,
/// The last frame's wait ends at `poll_at`.
poll_wait: bool = false,
/// Under view.mutex: the page posted to the owner and not yet delivered.
/// Only another cursor posts again.
window_asked: ?u32 = null,
/// Under view.mutex: the page a full queue refused. Only the `poll_at` tick
/// posts it again, and only while Progress still asks for it.
window_refused: ?u32 = null,
openers: Io.Group = .init,
/// The copy tmux is taking.
copies: Io.Group = .init,
copying: bool = false, // protected by view.mutex
/// /export files being written. Shutdown waits for them.
exports: Io.Group = .init,
/// Pasted files or the clipboard, being read.
reading: ?*Images.Job = null,
/// The files for the `@` list, being read.
scan: ?*Files.Job = null,
/// /resume previews being read and laid out.
previews: Io.Group = .init,
/// The Git probe of the launch directory /resume made.
git_probe: Io.Group = .init,
/// Counts overlay changes: a Git probe applies only to the picker it was started for.
opened: std.atomic.Value(u64) = .init(0),
/// The directory this process was launched in.
launch_dir: []const u8 = "",
/// The Stats tab being read.
stats_load: Io.Group = .init,
/// The Agents ledger being read.
agents_load: Io.Group = .init,
/// Guards stats_load and agents_load, which the observer also cancels when
/// it replaces the panel. Taken before view.mutex, never under it.
readers: Io.Mutex = .init,
opening: u8 = 0, // protected by view.mutex, like the corresponding feedback
hits: ?*Hit = null,
pointer: ?framing.Mouse = null,
finished: std.atomic.Value(bool) = .init(false),
turn_ended: std.atomic.Value(bool) = .init(false), // the worker is only cleaning up before join
quitting: bool = false,
repaint: bool = true,
/// A frame reached the terminal, so the notices in it were seen.
drawn: bool = false,
overlay: ?overlays.Overlay = null,
esc_at: i64 = 0,
next_stream_frame: i64 = 0,
terminal: *v.Vaxis,
tty: *v.Tty,
/// Raw until release. No terminal I/O after Ctrl+Z or Ctrl+G until reacquire in the foreground.
held: bool = false,
/// Ctrl+Z or Ctrl+G handed the region back and no new one has started: where
/// its rows are now is unknown, so teardown paints none of it.
stale: bool = false,
/// The editor that has the draft and, until it ends, the terminal.
external: ?@import("external.zig").Job = null,
/// SIGHUP: the terminal may be gone or not reading, so no write may block.
hung_up: bool = false,
// The inline region on the primary screen, and where vaxis left the cursor
// before an overlay took the alternate screen.
region: Region,
saved: @FieldType(@FieldType(v.Vaxis, "state"), "cursor") = .{},
caret: ?[2]u16 = null,
alerts: m.Notify = .auto,
/// As the terminal last reported it, or null before the first report.
focused: ?bool = null,
/// When the last key or paste arrived.
last_key: i64 = 0,
page_break: bool = false,
/// The terminal's background, which `auto` follows. TTY only.
background: ?theme.Background = null,
/// `auto` waits for the background to choose its palette.
follow: bool = false,
/// When the background query without an answer yet was sent.
asked: ?i64 = null,
/// The prompt Hanu was started with, until it is submitted.
initial: ?[]const u8 = null,
/// The session to continue in a new process once this one has ended.
next: ?relaunch.Next = null,
/// Chosen here with /model or /effort, or before /tui reopened the session.
chosen: relaunch.Chosen = .{},
/// A signal asked Hanu to exit, which also stops a relaunch under way.
stopped: bool = false,
picture_id: u32 = 0,
picture_delete: ?u32 = null,
/// Under view.mutex: feedback submissions awaiting an acknowledgment, and failed writes.
fb_in_flight: usize = 0,
fb_failed: usize = 0,
/// Under view.mutex: active synchronous submit thread so worker acks cannot race it.
fb_submit_thread: ?std.Thread.Id = null,
fb_sync_refused: bool = false,

pub fn wake(s: *App) void {
    while (true) switch (posix.errno(posix.system.write(s.wake_fds[1], "\x01", 1))) {
        .SUCCESS, .AGAIN => return,
        .INTR => continue,
        else => return,
    };
}

/// Return the terminal before any worker or background joins; serve prints late receipts.
pub fn shutdown(s: *App) void {
    Opener.finishCopies(s);
    _ = Terminal.signaled(s); // a SIGHUP since the loop ended
    Terminal.release(s);
    External.stop(s);
    s.engine.exiting.store(true, .release);
    Worker.stop(s);
    s.engine.clearInputs();
}

pub fn note(s: *App, msg: []const u8) !void {
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.view.note(msg);
}

pub fn notify(s: *App, key: View.Prompt) !void {
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    try s.view.notify(key);
}

/// Take a copy while the TTY owns the view. A worker never changes selection.
pub fn modelCatalog(s: *App, a: A, typed: ?[]const u8, hint: ?*?m.Refusal) !ModelChoice.Catalog {
    const service = s.selection.?;
    const live = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        var copy = s.engine.selection();
        copy.model = try a.dupe(u8, copy.model);
        break :blk copy;
    };
    return service.load(service.ctx, a, live, typed, hint);
}

/// Synchronous on the TTY. Do not run endTurn (which can start another
/// worker) between checking the opening, saving and publishing the new view.
pub fn confirmModel(s: *App, a: A, opening: u64, choice: ModelChoice.Choice) !ModelChoice.Result {
    if (s.quitting or !try Worker.joinFinished(s) or s.worker != null) return error.Busy;
    const mail = s.engine.mail();
    if (mail.work and !mail.commands) try s.engine.drainCommands();
    // Draining can replace or dismiss the picker. No worker remains
    // to change it between this check and the synchronous save.
    const elsewhere = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        if (s.opened.load(.monotonic) != opening or s.overlay == null or s.overlay.? != .model) return error.StaleOpening;
        try s.view.hint.ensureTotalCapacity(s.a, @import("panel/model.zig").outcome_capacity);
        break :blk choice.model != null and s.overlay.?.model.form.row().gateway != null;
    };
    try s.engine.checkSelection();
    // Allocate before the save: nothing may fail between it and the restart.
    var next = if (elsewhere) try s.same() else null;
    defer if (next) |n| n.free(s.a);
    if (next) |*n| n.choice = try std.json.Stringify.valueAlloc(s.a, .{ .model = choice.model, .effort = @tagName(choice.effort) }, .{});
    const service = s.selection.?;
    const result = try service.confirm(service.ctx, a, s.engine.selection(), choice);
    if (result.install != null and next != null) {
        if (result.dir_sync_failed) std.log.warn("model saved, but the directory sync failed", .{});
        s.view.mutex.lockUncancelable(s.io);
        defer s.view.mutex.unlock(s.io);
        s.reopen(next.?);
        next = null;
    } else if (result.install) |selected| {
        var prepared = s.engine.prepareSelection(selected) catch |err| {
            std.log.warn("model switch: {t}; keeping current model", .{err});
            return err;
        };
        defer s.engine.finishSelection(&prepared);
        s.view.mutex.lockUncancelable(s.io);
        defer s.view.mutex.unlock(s.io);
        s.engine.installPrepared(&prepared);
        s.view.model = s.engine.opts.model;
        s.view.effort = s.engine.opts.reasoning_effort;
        s.view.budget = s.engine.budget;
        if (choice.model != null) s.view.selection_info.session_model = !choice.save;
        s.view.selection_info.session_effort = !choice.save;
        s.chosen = .{ .model = s.chosen.model or choice.model != null, .effort = true };
    }
    return result;
}

/// This session again, in the project directory it has now. The caller owns it.
pub fn same(s: *App) !relaunch.Next {
    const path = try s.engine.sessionDir().realPathFileAlloc(s.io, "..", s.a);
    defer s.a.free(path);
    const id = try s.a.dupe(u8, s.engine.opts.session_id);
    errdefer s.a.free(id);
    return .{ .id = id, .project = try s.a.dupe(u8, Io.Dir.path.basename(path)) };
}

/// End this process and continue `next` in a new one. Under view.mutex.
pub fn reopen(s: *App, next: relaunch.Next) void {
    s.next = next;
    s.closeOverlay();
    s.quitting = true;
}

/// Why this process cannot be replaced now, or null.
pub fn unsettled(s: *App) !?[]const u8 {
    const words = &i18n.of(s.view.lang).tui;
    if (!try Worker.joinFinished(s) or s.worker != null) return words.turn;
    if (s.engine.unsent.results.items.len != 0) return i18n.of(s.view.lang).shell.unsent;
    if (s.engine.steered != 0 or s.engine.mail().tail != 0) return words.queued;
    if (s.engine.readiness().pending != 0 or s.engine.canAutoWake()) return words.tasks;
    return null;
}

pub fn busy(s: *const App) bool {
    return s.worker != null and !s.turn_ended.load(.acquire);
}

/// The two hosts move the same state. Neither a resize nor an intervening
/// modal recreates the snapshot, page stack or pending confirmation.
pub fn fitPane(s: *App, cols: u16) void {
    const ui = &s.view.ui;
    if (!ui.fullscreen) return;
    if (s.overlay) |*o| {
        if (cols < View.pane_min) return;
        switch (o.*) {
            .reader => if (!o.reader.transcript and o.reader.picture == null) {
                ui.pane = .{ .content = .{ .reader = o.reader } };
            } else return,
            .progress => ui.pane = .{ .content = .{ .progress = o.progress } },
            else => return,
        }
        s.overlay = null;
    } else if (cols < View.pane_min and ui.pane != null) {
        if (s.busy()) history.pin(&s.view, &ui.chat);
        s.overlay = switch (ui.pane.?.content) {
            .reader => |r| .{ .reader = r },
            .progress => |p| .{ .progress = p },
        };
        ui.pane = null;
    } else return;
    _ = s.opened.fetchAdd(1, .monotonic);
}

pub fn visibleProgress(s: *App) ?*@import("panel/progress.zig") {
    if (s.overlay) |*o| return if (o.* == .progress) &o.progress else null;
    return if (s.view.progressPane()) &s.view.ui.pane.?.content.progress else null;
}

fn closePane(s: *App) void {
    s.view.closePane();
    s.poll_wait = false;
    _ = s.opened.fetchAdd(1, .monotonic);
}

pub fn picture(s: *App) ?*@import("picture.zig") {
    const o = if (s.overlay) |*o| o else return null;
    return if (o.* == .reader and o.reader.picture != null) &o.reader.picture.? else null;
}

pub fn deletePicture(s: *App, w: *Io.Writer) void {
    if (s.picture_delete) |id| {
        s.terminal.queueRefresh();
        if (id != 0) @import("picture.zig").delete(w, s.view.tmux, id);
    }
    s.picture_delete = null;
}

/// On the TTY.
pub fn closeOverlay(s: *App) void {
    s.dropOverlay();
    s.view.changes.window = false;
    s.view.task_cursor = if (s.view.changes.close_pane) 0 else s.view.paneWindow();
}

/// Under view.mutex, from any thread. Only the TTY writes a picture's deletion
/// and reads the pane, whose task window `syncUi` restores.
pub fn dropOverlay(s: *App) void {
    if (s.picture()) |p| s.picture_delete = if (p.offset != 0) p.id else s.picture_delete orelse 0;
    _ = s.opened.fetchAdd(1, .monotonic);
    if (s.overlay) |*o| {
        switch (o.*) {
            .transcript => s.view.changes.close = .transcript,
            .progress => s.view.changes.close = .progress,
            else => {},
        }
        o.deinit(s.a);
    }
    s.overlay = null;
    s.view.changes.window = true;
}

/// Under view.mutex, in fullscreen chat.
fn toggleGroup(s: *App, serial: ?usize) !void {
    const chat = &s.view.ui.chat;
    try Frame.ensureTranscript(s);
    if (!history.toggleGroup(&s.view, chat, serial)) return;
    // Leave no blank rows below the end, and follow it again there.
    try Frame.ensureTranscript(s);
    history.scroll(&s.view, chat, 0);
}

pub fn event(s: *App, e: framing.Event) !void {
    if (e == .focus_in or e == .focus_out) s.focused = e == .focus_in;
    if (e == .focus_out) return;
    if (e == .key or e == .paste_start) s.last_key = s.view.now();
    // The prompt Hanu was started with goes before keys that beat the first frame.
    if (e == .key or e == .paste_start) try s.submitInitial();
    // Input read together with the key that quit or switched sessions belongs
    // to neither this session nor the next.
    if (s.quitting) return;
    var click: ?Hit.Entry = null;
    if (e == .mouse) {
        if (s.hits) |hits| {
            const map = hits.current();
            if (s.held and map.len != 0 and (e.mouse.kind == .press or e.mouse.kind == .release)) {
                const size = try @import("frame.zig").ttySize(s.tty);
                if (map.width != size.cols or map.height != size.rows) hits.invalidate();
            }
            const press = hits.press;
            switch (hits.mouse(e.mouse, s.view.now())) {
                .pass => {},
                .consume => {
                    // A drag that leaves a chat control selects from where it began.
                    if (e.mouse.kind == .drag) if (press) |start| {
                        try s.view.mutex.lock(s.io);
                        const chat = s.overlay == null or s.overlay.? == .transcript;
                        s.view.mutex.unlock(s.io);
                        if (chat) {
                            try Opener.mouseEvent(s, start);
                            return Opener.mouseEvent(s, e.mouse);
                        }
                    };
                    s.pointer = e.mouse;
                    return;
                },
                .click => |entry| click = entry,
            }
        }
        if (click == null) {
            // On the primary screen the cells are the region's, not the terminal's: no link under Ctrl+click.
            if (e.mouse.ctrl and e.mouse.kind == .press and !s.terminal.state.alt_screen) return;
            return Opener.mouseEvent(s, e.mouse);
        }
    } else if (e == .key or e == .paste_start) {
        if (s.hits) |hits| hits.invalidate();
    }
    if (e == .unbound) return s.editor.interrupt();
    s.repaint = true;
    switch (e) {
        .paste_start => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            s.loan = null;
            Worker.receiveEdit(s);
            s.paste_overlay = if (s.overlay != null or (s.view.ui.pane != null and !s.view.ui.pane.?.chat_focused)) s.opened.load(.monotonic) else null;
            if (s.paste_overlay == null) s.editor.startPaste();
        },
        .invalid_text => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            if (s.overlay) |*o| if (o.* == .settings) o.settings.config.rejectHiddenInput();
        },
        .paste_end => {
            if (s.paste_overlay) |opening| {
                if (s.decoder.paste_changed) {
                    try s.view.mutex.lock(s.io);
                    defer s.view.mutex.unlock(s.io);
                    if (s.opened.load(.monotonic) == opening) {
                        if (s.overlay) |*o| if (o.* == .settings) o.settings.config.rejectHiddenInput();
                    }
                }
            } else if (!try Images.paste(s) and try s.editor.endPaste(s.a) == .too_long) try s.notify(.paste_limit);
            s.paste_overlay = null;
        },
        .cursor_position => |p| {
            s.caret = .{ p.row, p.col };
            // Terminals answer in order: one that skipped the colour has none to give.
            if (s.asked != null) s.background = s.background orelse .dark;
            s.asked = null;
        },
        .background => |light| {
            s.background = if (light) .light else .dark;
            s.follow = s.follow or s.view.ui.active.name.auto();
        },
        .query => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            try s.view.emitStatus();
        },
        .focus_in, .graphics => {
            try s.view.mutex.lock(s.io);
            defer s.view.mutex.unlock(s.io);
            // Only tmux can show the same session in another terminal.
            if (e == .graphics) s.view.previews.reply(e.graphics, s.view.now()) else if (s.view.tmux) s.view.previews.reset();
            if (s.picture()) |p| {
                if (e == .focus_in) {
                    p.reset(s.tty.writer());
                    s.terminal.queueRefresh();
                } else p.reply(e.graphics, s.view.now());
            }
        },
        .keyboard => {
            if (!s.terminal.caps.kitty_keyboard) {
                s.terminal.caps.kitty_keyboard = true;
                try s.terminal.enableDetectedFeatures(s.tty.writer());
            }
        },
        .unbound, .focus_out => unreachable,
        .mouse, .key => {
            const k: @FieldType(framing.Event, "key") = if (click) |entry| .{ .k = entry.key(), .pasted = false } else e.key;
            // A key that never reaches the editor still ends its edit chains.
            var pressed = false;
            defer if (!pressed) s.editor.interrupt();
            // Before any overlay: Ctrl+Z suspends from every view.
            if (!k.pasted and k.k.matches('z', .{ .ctrl = true })) return Terminal.pause(s);
            var opening: u64 = undefined;
            var move: ?rt.MoveToken = null;
            var picked: ?Sessions.Action = null;
            var config_request: ?Config.Request = null;
            var model_request: ?ModelChoice.Choice = null;
            var feedback_request: ?rt.FeedbackInput = null;
            var command: ?Hit.Target = null;
            var clip = false;
            var kept = std.heap.ArenaAllocator.init(Config.Hidden.wiping(&s.a));
            defer kept.deinit();
            const modal: ?overlays.Action = blk: {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                // Outside Settings, /model and /fb, backtab is unbound and only interrupts edit chains.
                if (k.k.matchExact(v.Key.tab, .{ .shift = true }) and (s.overlay == null or (s.overlay.? != .settings and s.overlay.? != .model and s.overlay.? != .feedback))) return;
                try s.view.syncUi();
                if (click) |entry| {
                    const hits = s.hits.?;
                    hits.invalidate(); // no second activation before a new paint
                    if (hits.current().opening != s.opened.load(.monotonic)) return;
                    if (entry.target.control != .file) if (s.overlay) |*o| if (!try o.resolve(&s.view, entry)) return;
                    hits.last = .{ .entry = entry, .cell = e.mouse, .opening = hits.current().opening, .until = s.view.now() + 500 };
                }
                if (s.overlay == null) if (click) |entry| {
                    if (entry.target.control != .file) if (s.view.ui.pane) |*pane| {
                        pane.chat_focused = e.mouse.col < s.view.chatCols(s.terminal.screen.width);
                        if (!pane.chat_focused and pane.content == .progress and !try pane.content.progress.resolve(&s.view, entry)) return;
                    };
                    switch (entry.target.control) {
                        .slash => s.view.ui.slash.selected = entry.target.arg,
                        .path => if (!s.view.ui.files.choose(entry.target)) return,
                        .command => command = entry.target,
                        else => {},
                    }
                };
                Worker.receiveEdit(s);
                if (s.loan != null and !k.pasted and k.k.matchExact(v.Key.up, .{ .alt = true })) return;
                s.loan = null; // claim won, or this key revokes it before touching the editor
                s.view.clearFeedback();
                // Dismiss transient hints with the next input, without an idle timer.
                s.view.clearHint();
                if (s.overlay == null and (!s.view.progressPane() or s.view.ui.pane.?.chat_focused)) s.view.ui.chat.selection.clear();
                opening = s.opened.load(.monotonic);
                if (click) |entry| if (entry.target.control == .file) break :blk null;
                if (k.pasted and s.paste_overlay != null and s.paste_overlay.? != opening) return;
                const o = if (s.overlay) |*o| o else {
                    if (s.view.ui.pane) |*pane| {
                        if (!k.pasted and k.k.matchExact(v.Key.tab, .{}) and
                            (!pane.chat_focused or !(s.editor.tabCompletes() or Files.shown(s) != null)))
                        {
                            pane.chat_focused = !pane.chat_focused;
                            return;
                        }
                        if (!k.pasted and k.k.matches('t', .{ .ctrl = true }) and pane.content == .progress) return s.closePane();
                        if (!pane.chat_focused and (k.pasted or !k.k.matchesAny(&.{ 'c', 'o', 't', 'f', 'p' }, .{ .ctrl = true }))) {
                            switch (pane.content) {
                                .reader => |*file| {
                                    const back = click != null and e.mouse.row == 0 and k.k.codepoint == v.Key.escape;
                                    if (!back and try file.text.key(&s.view, null, true, k.k, k.pasted)) return;
                                    if (k.k.codepoint == v.Key.escape or k.k.matches('q', .{})) s.closePane();
                                    return;
                                },
                                .progress => |*p| {
                                    const action = try overlays.progressKey(p, &s.view, k.k, k.pasted);
                                    if (action == .close) return s.closePane();
                                    if (action == .task_log) _ = try Commands.openTask(s, action.task_log, true);
                                    break :blk action;
                                },
                            }
                        }
                    }
                    if (command != null) break :blk null;
                    // Not through the editor: a history search keeps its state.
                    if (click != null and click.?.target.control == .group) return toggleGroup(s, click.?.target.id);
                    // Default tmux consumes the first Ctrl+B and forwards the second.
                    if (!k.pasted and s.editor.search == null and k.k.matches('b', .{ .ctrl = true })) {
                        const info = s.view.movable orelse {
                            const text = i18n.of(s.view.lang).activity;
                            return s.view.note(if (s.engine.opts.canTask()) text.move_unavailable else text.move_unsupported);
                        };
                        // A click moves the call its hint was painted for, or none.
                        if (click) |entry| if (!std.meta.eql(entry.target, Hit.Target.scoped(.{}, info.token))) return;
                        move = info.token;
                        break :blk null;
                    }
                    if (s.editor.search == null and k.k.matches('v', .{ .ctrl = true })) {
                        clip = true;
                        break :blk null;
                    }
                    if (!k.pasted and s.view.ui.fullscreen and (click != null or s.editor.search == null) and k.k.matchExact('f', .{ .ctrl = true })) {
                        const at: ?usize = if (click) |entry| (for (s.view.blocks.items, 0..) |*b, i| {
                            if (b.serial == entry.target.id and !b.dropped) break i;
                        } else return) else null;
                        s.closeOverlay();
                        s.overlay = overlays.findView(&s.view, at);
                        try Frame.ensureTranscript(s);
                        history.scroll(&s.view, &s.view.ui.transcript, 0);
                        return;
                    }
                    if (!k.pasted and k.k.matches('p', .{ .ctrl = true })) {
                        if (s.view.ui.fullscreen and s.view.ui.chat.anchor != null) try Frame.ensureTranscript(s);
                        _ = try Commands.openLog(s, .smart);
                        return;
                    }
                    break :blk null;
                };
                if (o.* == .settings) o.settings.config.busy = s.busy();
                if (!k.pasted) switch (k.k.codepoint) {
                    v.Key.up, v.Key.down, v.Key.page_up, v.Key.page_down, v.Key.home, v.Key.end => try Frame.ensureTranscript(s),
                    v.Key.enter, 'n', 'N' => if (o.* == .transcript) try Frame.ensureTranscript(s),
                    else => {},
                };
                const act: overlays.Action = if (click != null and click.?.cp == 0 and o.* == .settings)
                    overlays.Overlay.settingsAction(o.settings.pick(click.?, e.mouse.col))
                else if (click != null and e.mouse.row == 0 and o.* == .pager and o.pager.previous != null and k.k.matches('b', .{}))
                    .back_progress
                else
                    o.key(&s.view, k.k, k.pasted) catch |err| close: {
                        try s.view.noteError(err);
                        break :close .close;
                    };
                switch (act) {
                    .none, .agents, .stats, .cancel_task => {},
                    .task_log => |id| _ = try Commands.openTask(s, id, true),
                    .back_progress => {
                        const prior = o.pager.previous.?;
                        s.closeOverlay();
                        s.overlay = .{ .progress = prior };
                        s.view.task_cursor = prior.cursor;
                        if (s.view.ui.fullscreen) s.fitPane(s.terminal.screen.width);
                    },
                    // The overlay owns the text; keep a copy past the lock.
                    .catalog => |add| {
                        if (s.busy()) return;
                        const id = try kept.allocator().dupe(u8, o.model.form.row().model);
                        const prefix = try kept.allocator().dupe(u8, o.model.form.prefix());
                        s.closeOverlay();
                        s.overlay = .{ .settings = .{ .tab = .config } };
                        opening = s.opened.load(.monotonic);
                        config_request = .{ .picker = .{ .add = add, .id = id, .prefix = prefix } };
                    },
                    .model => |save| model_request = try o.model.request(kept.allocator(), save),
                    .config => |action| if (action == .restart) {
                        if (!s.busy()) {
                            if (s.engine.unsent.results.items.len != 0) {
                                s.closeOverlay();
                                try s.view.note(i18n.of(s.view.lang).shell.unsent);
                                break :blk .close;
                            }
                            var next = try s.same();
                            errdefer next.free(s.a);
                            next.choice = try Commands.choice(s);
                            s.reopen(next);
                            break :blk .close;
                        }
                    } else {
                        config_request = try o.settings.config.request(kept.allocator(), action);
                    },
                    .session => |asked| picked = try asked.copy(kept.allocator()),
                    .feedback => feedback_request = try o.feedback.request(kept.allocator()),
                    .close, .rewind => {
                        const back = o.* == .reader and o.reader.transcript;
                        s.closeOverlay();
                        if (back) s.overlay = .transcript;
                    },
                    .logs => {
                        if (o.* == .transcript and s.view.ui.transcript.anchor != null) try Frame.ensureTranscript(s);
                        _ = try Commands.openLog(s, .logs);
                    },
                    .pager => _ = try Commands.openLog(s, .pager),
                }
                break :blk act;
            };
            if (click) |entry| if (entry.target.control == .file) return PanelIO.openFile(s, "", entry.target, opening);
            if (modal) |action| {
                // A closed settings panel leaves no read behind; joined outside the lock they take.
                if (action == .close) PanelIO.stopReaders(s);
                if (model_request) |req| PanelIO.modelAction(s, kept.allocator(), opening, req);
                if (config_request) |req| PanelIO.configAction(s, opening, req);
                if (action == .agents) PanelIO.readAgents(s, opening);
                if (action == .stats) PanelIO.readStats(s, opening);
                if (action == .cancel_task and click == null and !k.pasted and k.k.matchExact(v.Key.enter, .{}) and s.engine.opts.canTask()) {
                    _ = Worker.ctl(s, .{ .bg = .{ .cancel = action.cancel_task } }) catch |err| return Worker.refusal(s, err);
                }
                if (action == .rewind) _ = try Worker.ctl(s, .{ .rewind = action.rewind });
                if (picked) |act| try PanelIO.sessionAction(s, act);
                if (feedback_request) |req| try PanelIO.feedbackAction(s, opening, req);
                try Worker.askWindow(s, .ask);
                return; // never forward modal keys (including Esc) to the editor/runtime
            }
            if (command) |target| {
                switch (@as(Hit.Target.Command, @fromBackingInt(target.arg))) {
                    .context => return Commands.submit(s, "/context"),
                    .bg => return Commands.submit(s, "/bg"),
                    // A card stays clickable beside a draft, which submitting would clear.
                    .pager => {
                        try s.view.mutex.lock(s.io);
                        defer s.view.mutex.unlock(s.io);
                        if (!try Commands.openTask(s, .{ .epoch = target.id, .call = target.call, .op = target.op }, false)) return;
                    },
                }
                return Worker.askWindow(s, .ask);
            }
            if (move) |token| {
                _ = try Worker.ctl(s, .{ .move_to_background = token });
                return;
            }
            if (clip) return Images.clipboard(s);
            if (!k.pasted and (try Commands.slashKey(s, k.k) or try Files.key(s, k.k))) return;
            const now = Io.Clock.awake.now(s.io).toMilliseconds();
            pressed = true;
            s.editor.lang = s.view.lang;
            const browsing = s.editor.search != null or k.k.matches(v.Key.up, .{}) or k.k.matches(v.Key.down, .{});
            const action = try s.editor.press(s.a, k.k, k.pasted, s.busy(), now);
            try Files.update(s, s.editor.chain == .word);
            // A draft recalled from history or search does not open the popup.
            if (browsing or action == .recall) s.view.ui.slash.dismiss(s.editor.bytes.items);
            switch (action) {
                .none => {},
                .submit => {
                    if (try Images.awaited(s)) return s.note(i18n.of(s.view.lang).images.reading);
                    const full = try s.editor.expand(s.a);
                    defer if (full) |text| s.a.free(text);
                    const text = full orelse s.editor.bytes.items;
                    // Only Enter in the editor runs a command. Text from anywhere else is a message.
                    // So is a draft that starts with a space or a collapsed paste.
                    if (s.editor.hasImage()) {
                        try Commands.illustrated(s, text);
                    } else if (s.editor.isCommand()) {
                        try Commands.shell(s, text);
                    } else if (!std.mem.startsWith(u8, s.editor.bytes.items, "/")) {
                        try Commands.message(s, text);
                    } else if (!try Commands.mistyped(s, text)) {
                        var arena = std.heap.ArenaAllocator.init(s.a);
                        defer arena.deinit();
                        try Commands.submit(s, try slash.canonical(arena.allocator(), text));
                    }
                },
                .recall => try Worker.recall(s),
                .exit => s.quitting = true,
                .hint => try s.notify(.exit_again),
                .cancel => _ = try Worker.ctl(s, .cancel),
                .complete => try Commands.complete(s),
                .edit => {
                    if (try Images.awaited(s)) return s.note(i18n.of(s.view.lang).images.reading);
                    try External.open(s);
                },
                .too_long => try s.notify(.editor_limit),
                .page_up, .home, .page_down, .end, .thinking, .card => {
                    try s.view.mutex.lock(s.io);
                    defer s.view.mutex.unlock(s.io);
                    // An observer may have replaced chat and even closed its panel again.
                    if (s.opened.load(.monotonic) != opening or s.overlay != null) return;
                    if (action == .thinking) {
                        s.view.closePane();
                        s.closeOverlay();
                        s.overlay = overlays.progressView(&s.view);
                        if (s.view.ui.fullscreen) s.fitPane(s.terminal.screen.width);
                        if (s.busy() and s.overlay != null) history.pin(&s.view, &s.view.ui.chat);
                    } else if (s.view.ui.fullscreen and (action != .card or s.view.ui.pane == null)) {
                        if (action == .card) return toggleGroup(s, null);
                        try Frame.ensureTranscript(s);
                        history.navigate(&s.view, &s.view.ui.chat, k.k.codepoint);
                    } else if (action == .card or action == .page_up or action == .home) {
                        s.closeOverlay();
                        s.overlay = overlays.transcript(&s.view);
                        if (action == .card) return;
                        try Frame.ensureTranscript(s);
                        _ = try s.overlay.?.key(&s.view, k.k, false);
                    }
                },
            }
            // Progress may open on the window of an earlier page.
            if (action == .thinking) try Worker.askWindow(s, .ask);
        },
    }
}

pub fn draw(s: *App, frame: *std.heap.ArenaAllocator) !i32 {
    _ = frame.reset(.retain_capacity);
    var size = try @import("frame.zig").ttySize(s.tty);
    // The picker's state is read only under the lock.
    const alternate = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        s.deletePicture(s.tty.writer());
        break :blk s.view.ui.fullscreen or Frame.fullWindow(s);
    };
    // Ask for the caret on the primary screen, not the alternate one.
    const moved = !alternate and (size.rows != s.region.rows or size.cols != s.region.cols);
    if (moved and s.terminal.state.alt_screen) try Frame.leaveOverlay(s, s.tty.writer(), size.rows, size.cols);
    var caret: ?[2]u16 = null;
    if (!alternate and s.region.change(size.rows, size.cols) == .taller) {
        caret = try s.awaitCaret(200);
        // A signal or a Ctrl+Z read while waiting: paint nothing.
        if (s.quitting or !s.held) return -1;
        // The wait may have taken the wake of another resize. A caret from
        // before it says nothing about the new size, which then reprints.
        const now = try s.tty.getWinsize();
        if (now.rows != 0 and now.cols != 0 and (now.rows != size.rows or now.cols != size.cols)) {
            size = now;
            caret = null;
        }
    }
    try Worker.pollTasks(s, Io.Clock.awake.now(s.io).toMilliseconds());
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    Worker.receiveEdit(s);
    const w = s.tty.writer();
    // hc 0.1.17 reports its immutable launch directory and separately samples the
    // foreground process cwd. Mirror only committed cwd, never an in-flight Bash cd.
    if (s.view.cwd_dirty) {
        s.view.cwd_dirty = false;
        std.process.setCurrentPath(s.io, s.view.cwd.items) catch |err| try s.view.noteError(err);
    }
    if (s.view.pending.items.len != 0) {
        try w.writeAll(s.view.pending.items);
        try w.flush();
        s.view.pending.clearRetainingCapacity();
    }
    Opener.startCopy(s);
    if (s.picture()) |p| try p.prepare(s.a, w, size, s.view.tmux);
    s.view.previews.resize(size);
    if (s.overlay == null and !s.view.progressPane()) @import("tasks_view.zig").refreshTails(&s.view, frame.allocator(), s.view.now());
    try Frame.paint(s, frame.allocator(), w, size.rows, size.cols, caret);
    if (!s.view.ready) {
        s.view.ready = true;
        try s.view.emitStatus();
        try w.writeAll(s.view.pending.items);
        try w.flush();
        s.view.pending.clearRetainingCapacity();
    } // first idle only after the first rendered, input-ready frame
    s.repaint = false;
    // A purely decorative repaint must leave a quiet interval for hc's input-settle gate.
    // Keyboard, resize and phase changes wake poll without waiting for this timeout.
    s.poll_wait = false;
    if (s.view.status == .working) {
        if (s.overlay == null) return if (s.view.reduced_motion) 1000 else View.frame_ms;
        const overlay = &s.overlay.?;
        // A final delta inside the worker's coalescing window sends no wake.
        // Flush it once in viewers that show the stream, without running the spinner.
        if (overlay.* == .transcript or overlay.* == .logs) {
            const left = s.next_stream_frame - Io.Clock.awake.now(s.io).toMilliseconds();
            if (left > 0) return @intCast(left);
        }
    }
    // Progress and a running task's pager keep their clocks, facts and
    // followed output live while idle too.
    s.poll_wait = Worker.watching(s);
    return Worker.pollWait(s, -1);
}

/// How long a reply to the background query may take, and how much of that the
/// first frame waits.
pub const answer_ms = 500;
pub const hold_ms = 100;

/// What is left of `ms` since the background query, 0 once answered.
pub fn unanswered(s: anytype, ms: i64) i32 {
    const at = s.asked orelse return 0;
    return @intCast(std.math.clamp(at + ms - Io.Clock.awake.now(s.io).toMilliseconds(), 0, ms));
}

/// The caller sends `CSI 6n` next, whose reply ends the wait for this one.
fn askBackground(s: *App) !void {
    s.follow = true;
    s.asked = Io.Clock.awake.now(s.io).toMilliseconds();
    try s.tty.writer().writeAll(v.ctlseqs.osc11_query);
}

/// Under `auto`, ask for the background once and load the palette it decides.
/// No answer in time counts as dark.
fn followBackground(s: *App) !void {
    const running = s.view.ui.active.name.auto();
    if (s.background == null) {
        if (!running and !s.follow) return;
        if (s.asked == null) {
            try s.askBackground();
            return s.askCaret();
        }
        if (s.unanswered(answer_ms) != 0) return;
        s.background = .dark;
    }
    if (!s.follow) return;
    s.follow = false;
    const active = theme.load(s.a, s.io, s.config_dir, "auto", s.background) catch |err| switch (err) {
        error.InvalidTheme => blk: {
            try s.note(s.view.words().bad_theme);
            if (!running) return;
            break :blk theme.plain(s.background);
        },
        else => return err,
    };
    if (!running) return s.chooseTheme(active);
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    s.view.ui.active = active;
    s.repaint = true;
}

/// Install what `/theme` named and say so.
pub fn chooseTheme(s: *App, active: theme.Active) !void {
    s.follow = false;
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    s.view.ui.active = active;
    s.repaint = true;
    var buf: [64]u8 = undefined;
    try s.view.note(try std.fmt.bufPrint(&buf, "{s}{s}", .{ s.view.words().theme, active.name.text() }));
}

fn askCaret(s: *App) !void {
    s.decoder.cpr_pending +|= 1;
    try s.tty.writer().writeAll(v.ctlseqs.cursor_position_request);
    try s.tty.writer().flush();
}

/// Send `CSI 6n` and read input until the reply or the deadline. Keys that
/// arrive meanwhile are handled as usual.
pub fn awaitCaret(s: *App, ms: i64) !?[2]u16 {
    // vaxis's test tty has no descriptor outside Linux; there is no terminal to ask.
    if (comptime !@hasField(v.Tty, "fd")) return null;
    s.caret = null;
    try s.askCaret();
    const deadline = Io.Clock.awake.now(s.io).toMilliseconds() + ms;
    // A Ctrl+Z read meanwhile releases the terminal: stop reading it.
    // An earlier request's reply says nothing about now: wait for the last.
    while (s.decoder.cpr_pending != 0 and !s.quitting and s.held) {
        const left: i32 = @intCast(@max(0, deadline - Io.Clock.awake.now(s.io).toMilliseconds()));
        const ready = try term.waitReady(s.io, Terminal.ttyFd(s), s.wake_fds[0], @min(left, s.escapeWait() orelse left));
        if (ready.count != 0) {
            if (!try s.pump(ready)) break;
        } else if (s.escapeWait() == 0) {
            try s.decoder.expire(s);
        } else if (left == 0) {
            s.caret = null;
            s.decoder.cpr_pending = 0;
        }
    }
    s.repaint = true;
    return s.caret;
}

/// How long the decoder still holds a partial sequence, or null for none that expires.
fn escapeWait(s: *App) ?i32 {
    if (!s.decoder.expires()) return null;
    return @intCast(std.math.clamp(s.esc_at - Io.Clock.awake.now(s.io).toMilliseconds(), 0, 1000));
}

/// Treat EOF and terminal read errors as SIGHUP, including during a caret wait.
fn pump(s: *App, ready: term.Ready) !bool {
    if (ready.wake_events != 0) {
        try Terminal.drainWake(s, ready.wake_events);
        if (Terminal.signaled(s)) return false;
        _ = try Worker.joinFinished(s);
        s.repaint = true;
    }
    if (!ready.tty) return true;
    const buf = &s.read_buf;
    const got = s.tty.read(buf) catch |err| switch (@as(anyerror, err)) {
        error.EndOfStream, error.InputOutput => 0,
        else => return err,
    };
    if (got == 0) {
        s.hung_up = true;
        s.quitting = true;
        return false;
    }
    defer std.crypto.secureZero(u8, buf[0..got]);
    try s.decoder.feed(s, buf[0..got]);
    s.esc_at = Io.Clock.awake.now(s.io).toMilliseconds() + @as(i64, if (s.decoder.len == 1 and s.decoder.buf[0] == 27) 25 else 500);
    return true;
}

/// Submit the prompt Hanu was started with, by exactly the editor's grammar.
fn submitInitial(s: *App) !void {
    const msg = s.initial orelse return;
    s.initial = null;
    if (std.mem.startsWith(u8, msg, "/")) try Commands.submit(s, msg) else try Commands.message(s, msg);
}

/// One graphics command or chunk of the picture page or the chat.
pub fn sendPicture(s: *App) !bool {
    var buf: [4352]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const sent = blk: {
        try s.view.mutex.lock(s.io);
        defer s.view.mutex.unlock(s.io);
        const p = s.picture();
        // The page's own transfer must not be interrupted.
        if (p == null or p.?.phase != .sending) switch (try s.view.previews.step(s.a, &w, s.view.tmux, &s.picture_id, s.view.now(), s.overlay != null)) {
            .idle => {},
            .sent => break :blk true,
            .placed => {
                s.repaint = true;
                break :blk true;
            },
        };
        const page = p orelse break :blk false;
        const sent = try page.step(&w, &s.picture_id, s.view.now());
        if (sent and page.phase == .sharp) s.repaint = true;
        break :blk sent;
    };
    if (w.end != 0) {
        try s.tty.writer().writeAll(w.buffered());
        try s.tty.writer().flush();
    }
    return sent;
}

pub fn loop(s: *App) !void {
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    var interval: i32 = -1;
    var painted: i64 = 0;
    while (!s.quitting) {
        // A signal that arrived while the job was stopped, or between waits.
        if (Terminal.signaled(s)) break;
        try Worker.endTurn(s);
        try @import("alert.zig").send(s);
        try Images.deliver(s);
        try External.finish(s);
        try Files.update(s, false);
        // After Ctrl+Z nothing touches the terminal until this job owns it.
        if (!s.held) try Terminal.reacquire(s);
        if (s.quitting) break;
        if (s.held) try s.followBackground();
        const hold = if (s.drawn) 0 else s.unanswered(hold_ms);
        if (s.repaint and s.held and hold == 0) {
            interval = try s.draw(&frame);
            painted = s.view.now();
            s.drawn = true;
        }
        try PanelIO.refreshPreview(s);
        // Keys read while the frame waited for the caret may have quit.
        if (s.quitting) break;
        var timeout = Worker.pollWait(s, interval);
        if (s.initial != null) {
            // After the initial idle frame. Local controls may not wake a worker.
            try s.submitInitial();
            if (s.worker == null) {
                s.repaint = true;
                continue;
            }
        }
        const reply = if (hold != 0) hold else s.unanswered(answer_ms);
        if (reply != 0) timeout = if (timeout < 0) reply else @min(reply, timeout);
        // Even an otherwise idle terminal needs one frame when Ctrl+C expires.
        if (s.editor.armed != null) {
            const left = s.editor.exitWait(s.view.now());
            if (left == 0) s.editor.armed = null;
            timeout = if (timeout < 0) left else @min(left, timeout);
        }
        if (s.escapeWait()) |left| timeout = if (timeout < 0) left else @min(left, timeout);
        // In the background, check for `fg` on each wake and every second.
        if (!s.held) timeout = 1000;
        const sent = s.held and s.escapeWait() == null and try s.sendPicture();
        if (sent) {
            // The spinner and streamed text keep moving during a transfer.
            if (timeout >= 0 and s.view.now() - painted >= timeout) s.repaint = true;
            timeout = 0;
        }
        var ready = try term.waitReady(s.io, Terminal.ttyFd(s), s.wake_fds[0], timeout);
        if (ready.count == 0 and !sent) s.repaint = true;
        if (ready.count == 0 and s.escapeWait() == 0) try s.decoder.expire(s);
        while (ready.count > 0 and !s.quitting) {
            if (!try s.pump(ready)) return;
            ready = try term.waitReady(s.io, Terminal.ttyFd(s), s.wake_fds[0], 0);
        }
    }
}

pub const Status = @import("panel/status.zig");

pub const Preferences = struct {
    scratch_root: ?Io.Dir = null,
    config: ?Config.Service = null,
    selection: ?ModelChoice.Service = null,
    display: Config.Display = .{},
    status: Status.Data = .{},
    started: ?*bool = null,
    theme: []const u8,
    /// What the setup before this session found out.
    background: ?theme.Background = null,
    symbols: m.Symbols = .auto,
    notify: m.Notify = .auto,
    language: m.Language,
    config_dir: ?[]const u8,
    /// Borrowed until run returns; null without a private cache.
    cache_dir: ?Io.Dir = null,
    home: []const u8,
    /// `hanu --resume` without an id: open /resume under the header.
    pick: bool = false,
    /// What the relaunch that reopened this session carried in.
    chosen: relaunch.Chosen = .{},
    /// The log lines held so far, which leave the store; holding goes on.
    take_log: *const fn (A) error{OutOfMemory}![]const Notice = nothing,
    /// Writes log lines held during the run to stderr before a /resume relaunch replaces this process.
    flush_log: *const fn () void = noop,
};

fn nothing(_: A) error{OutOfMemory}![]const Notice {
    return &.{};
}

fn noop() void {}

/// The exit status: 1 when a /resume relaunch failed, which stderr has said.
pub fn run(gpa: A, io: Io, dir: Io.Dir, base: *std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, initial: ?[]const u8, prefs: Preferences, out: *Io.Writer, carry: relaunch.Carry) !u8 {
    var next: ?relaunch.Next = null;
    defer if (next) |n| n.free(gpa);
    try serve(gpa, io, dir, base, cwd, opts, resuming, initial, prefs, out, &next);
    const then = next orelse return 0;
    prefs.flush_log();
    var buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    return relaunchOrSay(gpa, io, cwd, carry, then, &stderr.interface);
}

/// Replace this process with the next session. Every failure is
/// reported here, once, with the command that resumes that session by hand.
pub fn relaunchOrSay(gpa: A, io: Io, cwd: []const u8, carry: relaunch.Carry, next: relaunch.Next, stderr: *Io.Writer) u8 {
    relaunch.exec(gpa, io, cwd, carry, next) catch |err| {
        // Typed for the session, it would run in the shell.
        term.dropInput();
        stderr.print("could not relaunch: {t} · hanu --resume {s}\n", .{ err, next.id }) catch {};
        stderr.flush() catch {};
    };
    return 1;
}

fn drop(gpa: A, next: *?relaunch.Next) void {
    if (next.*) |n| n.free(gpa);
    next.* = null;
}

const Tokens = struct { input: u64, output: u64 };

pub fn writeExitLine(out: *Io.Writer, lang: m.Language, id: []const u8, tokens: ?Tokens) void {
    const words = &@import("i18n.zig").of(lang).chat;
    if (tokens) |t| {
        out.print("{s} {s} · {d} {s} / {d} {s} · hanu --resume {s}\n", .{ words.exit_session, id, t.input, words.exit_input, t.output, words.exit_output, id }) catch {};
    } else out.print("{s} {s} · hanu --resume {s} · hanu session log {s}\n", .{ words.exit_session, id, id, id }) catch {};
    out.flush() catch {};
}

pub fn writeFeedbackExitWarning(out: *Io.Writer, lang: m.Language, unsaved: usize, failed: usize) void {
    if (unsaved == 0 and failed == 0) return;
    const words = &@import("i18n.zig").of(lang).feedback;
    const Turn = @import("turn_status.zig");
    var stack: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack);
    const a = fba.allocator();
    out.writeAll(words.exit_prefix) catch {};
    if (unsaved != 0) {
        const tmpl = if (unsaved == 1) words.exit_unsaved_one else words.exit_unsaved_many;
        if (Turn.counted(a, tmpl, unsaved)) |msg| out.writeAll(msg) catch {} else |_| out.writeAll(tmpl) catch {};
    }
    if (unsaved != 0 and failed != 0) out.writeAll(@import("ui.zig").glyph.sep) catch {};
    if (failed != 0) {
        const tmpl = if (failed == 1) words.exit_failed_one else words.exit_failed_many;
        if (Turn.counted(a, tmpl, failed)) |msg| out.writeAll(msg) catch {} else |_| out.writeAll(tmpl) catch {};
    }
    out.writeByte('\n') catch {};
    out.flush() catch {};
}

fn serve(gpa: A, io: Io, dir: Io.Dir, base: *std.process.Environ.Map, cwd: []const u8, opts: rt.Options, resuming: bool, initial: ?[]const u8, prefs: Preferences, out: *Io.Writer, next: *?relaunch.Next) !void {
    var started = false;
    // Log lines taken for the screen that no frame showed still reach stderr.
    var logs = std.heap.ArenaAllocator.init(gpa);
    defer logs.deinit();
    var taken: std.ArrayList(Notice) = .empty;
    var shown = false;
    defer if (!shown) {
        var buffer: [64]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        for (taken.items) |n| stderr.file_writer.interface.print("{s}\n", .{n.text}) catch {};
    };
    const set = symbols.resolve(base, prefs.symbols);
    // Never ask the console: an old kernel prints an OSC it does not know.
    const background: ?theme.Background = if (symbols.console(base)) .console else prefs.background;
    const active = try theme.load(gpa, io, prefs.config_dir, prefs.theme, background);
    const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch return error.NoWakeDescriptor;
    defer for (fds) |fd| Io.Threaded.closeFd(fd);
    const signals = term.Signals.arm(fds[1]);
    defer signals.disarm();
    const uts = posix.uname();
    const host = proto.host(std.mem.sliceTo(&uts.nodename, 0));
    const launch_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer launch_dir.close(io);
    defer std.process.setCurrentDir(io, launch_dir) catch {};
    var ttybuf: [16384]u8 = undefined;
    const fullscreen = std.mem.eql(u8, prefs.display.requested, "fullscreen");
    var tty = try term.open(io, &ttybuf, fullscreen);
    // Whether Hanu still owned the terminal once shutdown had joined everything.
    var owned = false;
    var tokens: ?Tokens = null;
    var discarded = false;
    var fb_unsaved: usize = 0;
    var fb_failed: usize = 0;
    var lang = prefs.language;
    defer {
        term.close(io, &tty);
        // From here a signal kills Hanu, so none can be missed before exec.
        signals.disarm();
        if (term.Signals.exit.load(.acquire)) drop(gpa, next);
        const again = if (next.*) |n| n.reopens(opts.session_id) else false;
        if (started and owned and !again) {
            if (discarded) {
                out.print("{s}\n", .{@import("i18n.zig").of(lang).chat.exit_unsaved}) catch {};
                out.flush() catch {};
            } else writeExitLine(out, lang, opts.session_id, tokens);
        }
        if (owned and (fb_unsaved != 0 or fb_failed != 0)) {
            var fb_buf: [256]u8 = undefined;
            const stderr = std.debug.lockStderr(&fb_buf);
            defer std.debug.unlockStderr();
            writeFeedbackExitWarning(&stderr.file_writer.interface, lang, fb_unsaved, fb_failed);
        }
    }
    var vx = try term.init(io, gpa, base);
    defer term.deinit(&vx, gpa);
    const Turn = @import("turn_status.zig");
    var zone = Turn.zone(gpa, io, base.get("TZ")) catch null;
    defer if (zone) |*z| z.deinit();
    const hits = try gpa.create(Hit);
    defer gpa.destroy(hits);
    hits.* = .{};
    var app: App = .{
        .hits = hits,
        // Spread, so that two sessions in one terminal start apart.
        .picture_id = @truncate(@as(u64, @bitCast(Io.Clock.awake.now(io).toMilliseconds())) *% 0x9e3779b97f4a7c15 >> 32),
        .a = gpa,
        .io = io,
        .engine = undefined,
        .view = .{
            .a = gpa,
            .io = io,
            .host = host,
            .ui = .{ .active = active, .fullscreen = fullscreen },
            .lang = prefs.language,
            .tmux = if (base.get("TMUX")) |value| value.len != 0 else false,
            .zone = if (zone) |*z| z else null,
            .twelve_hour = Turn.timeLocale(gpa, io, base),
            .reduced_motion = set == .nerd or if (base.get("NO_MOTION")) |value| value.len != 0 else false,
            .home_dir = prefs.home,
            .role = opts.identity.role,
            .version = @import("features").version,
            .session_id = opts.session_id,
            .selection_info = prefs.status,
            .model = opts.model,
            .effort = opts.reasoning_effort,
        },
        .config_dir = prefs.config_dir,
        .background = background,
        .config = prefs.config,
        .selection = prefs.selection,
        .display = prefs.display,
        .alerts = prefs.notify,
        .cache_dir = prefs.cache_dir,
        .skills = opts.skills,
        .wake_fds = fds,
        .terminal = &vx,
        .tty = &tty,
        .held = true, // raw since term.open
        .region = .{ .a = gpa, .symbols = set },
        .chosen = prefs.chosen,
        .initial = initial,
    };
    defer app.view.deinit();
    defer shown = app.drawn;
    defer app.region.deinit();
    // Every way out, an early error included; shutdown has usually done it.
    defer Terminal.release(&app);
    var engine = rt.init(gpa, io, dir, base, cwd, opts, resuming, Worker.observer(&app)) catch |err| {
        // Another Hanu took the session, as after a /resume that raced it.
        if (resuming and (rt.inventory.running(io, dir) catch false)) return error.SessionRunning;
        return err;
    };
    defer {
        if (prefs.scratch_root) |root| {
            // Restart now and /tui reopen this same session. A picker switch opens another.
            if (next.* == null or !next.*.?.reopens(opts.session_id))
                discarded = engine.session.discardUntouched(root, opts.session_id) catch false;
        }
        owned = Terminal.stopEngine(&app, &engine, owned);
        if (started and app.view.ui.fullscreen) {
            const usage = app.view.budget.usage;
            tokens = .{ .input = usage.input, .output = usage.output };
        }
        // No relaunch starts a TUI without the terminal, or after a signal.
        if (!owned) term.disown(io);
        if (!owned or app.stopped) drop(gpa, next);
    }
    app.engine = &engine;
    app.launch_dir = cwd;
    defer {
        lang = app.view.lang;
        app.shutdown();
        engine.shutdownBackground() catch |err| std.log.err("background shutdown: {t}", .{err});
        const fb_flush = engine.flushFeedback(2000);
        app.view.mutex.lockUncancelable(io);
        fb_unsaved = @max(fb_flush.unsaved, app.fb_in_flight);
        fb_failed = @max(fb_flush.failed, app.fb_failed);
        app.view.mutex.unlock(io);
        // The receipts of stopped background slots too, unless the terminal
        // is not Hanu's any more: then nothing is written.
        owned = Terminal.owns(&app);
        if (!owned) term.disown(io) else if (!app.view.ui.fullscreen) Frame.printLate(&app);
    }
    // Startup lines sit under the header.
    app.view.notices = try prefs.take_log(logs.allocator());
    try taken.appendSlice(logs.allocator(), app.view.notices);
    app.view.session_dir = dir;
    try projection.restore(&app.view, &engine);
    if (engine.session.environment_changed) _ = try app.view.block(.summary, @import("i18n.zig").of(prefs.language).environment_notice, false);
    if (rt.inventory.readName(logs.allocator(), io, dir) catch null) |name| {
        if (rt.inventory.validName(name)) try app.view.session_name.appendSlice(gpa, name);
    }
    try PanelIO.readTodo(&app);
    // Seed once from the selected lineage, never on a later branch switch or rewind.
    for (app.view.blocks.items) |*b| if (b.kind == .user) {
        const text = try image_input.withoutLabels(gpa, b.original_user orelse b.doc.text.items, b.images.len);
        defer gpa.free(text);
        try app.editor.remember(gpa, text);
    };
    try projection.update(&app.view, .{ .cwd = engine.position().cwd });
    try projection.update(&app.view, .{ .status = .idle });
    // Layout supplies measured grapheme widths. Do not force an unqueried global terminal mode.
    if (app.view.ui.fullscreen) try Frame.enter(&app, tty.writer(), try @import("frame.zig").ttySize(&tty));
    try vx.enableDetectedFeatures(tty.writer());
    try vx.setBracketedPaste(tty.writer(), true);
    try tty.writer().writeAll(term.focus_set);
    try tty.writer().writeAll("\x1b[?u");
    try tty.writer().flush();
    // From here on input is handled: a session may hold a message or be left for another.
    started = true;
    if (prefs.started) |ready| ready.* = true;
    defer next.* = app.next;
    if (!app.view.ui.fullscreen) {
        if (app.background == null and active.name.auto()) try app.askBackground();
        const caret = try app.awaitCaret(answer_ms);
        if (app.quitting) return;
        // After a Ctrl+Z read while waiting, the loop starts the region on `fg`.
        if (app.held) try Terminal.startRegion(&app, try @import("frame.zig").ttySize(&tty), caret);
    }
    // Lines logged since, as during the caret wait, follow the restored history.
    const late = try prefs.take_log(logs.allocator());
    try taken.appendSlice(logs.allocator(), late);
    for (late) |n| try app.view.logLine(n);
    if (prefs.pick) try PanelIO.openSessions(&app);
    try app.loop();
}

test {
    _ = @import("app_test.zig");
    _ = @import("image_test.zig");
    _ = @import("file_picker_test.zig");
    _ = @import("setup_test.zig");
}
