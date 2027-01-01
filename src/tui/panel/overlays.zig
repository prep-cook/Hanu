//! Only the runtime owner builds tree/context snapshots; key handling
//! and painting never traverse a mutating store. No second renderer or editor shortcuts.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const Doc = @import("../render_text.zig");
const history = @import("../transcript.zig");
const View = @import("../view.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Archive = @import("pager.zig");
const Progress = @import("progress.zig");
const Ledger = @import("context.zig");
const report = @import("report.zig");
const Sessions = @import("sessions.zig");
const Settings = @import("settings.zig");
const Picker = @import("picker.zig");
const FeedbackPicker = @import("feedback_picker.zig");
const Call = Picker.Call;
const TextViewer = @import("text_viewer.zig");
const Mouse = @import("../decoder.zig").Mouse;

/// `session` is what /resume asks of the app; its text lives as long as the overlay.
/// `agents` and `stats` request a reader after the view lock is released.
pub const Action = union(enum) { none, close, logs, pager, task_log: m.task.Id, cancel_task: m.task.Id, back_progress, agents, stats, model: bool, catalog: bool, config: @import("config.zig").Action, rewind: m.NodeId, session: Sessions.Action, feedback };

/// App lends the view under its mutex. Keep ordinals, never pointers into
/// the growing transcript or copies of unselected logs.
pub const Overlay = union(enum) {
    tree: Picker.Tree,
    logs: Picker.Logs,
    context: struct { ledger: Ledger, text: TextViewer = .{} },
    pager: Pager,
    command: struct { call: Call, text: TextViewer = .{} },
    help: struct { marks: TextViewer.Marks = .{}, text: TextViewer = .{} },
    reader: @import("reader.zig"),
    transcript,
    progress: Progress,
    sessions: Sessions,
    settings: Settings,
    model: @import("model.zig"),
    feedback: FeedbackPicker,

    pub fn deinit(o: *Overlay, a: A) void {
        switch (o.*) {
            inline .tree, .logs, .reader => |*p| p.deinit(a),
            inline .sessions, .settings, .model, .feedback => |*p| p.deinit(),
            .transcript, .progress => {},
            inline .context, .pager, .help, .command => |*p, tag| {
                if (tag == .context) p.ledger.deinit();
                if (tag == .pager) if (p.archive) |arc| arc.close(a);
                if (tag == .help) p.marks.items.deinit(a);
                p.text.deinit(a);
            },
        }
    }

    pub fn call(o: *const Overlay, ui: *const View) ?Call {
        return switch (o.*) {
            .logs => |*p| p.call(ui),
            .pager => |*p| if (p.source == .call) p.source.call else null,
            .command => |*p| p.call,
            .context, .tree, .help, .reader, .transcript, .progress, .sessions, .settings, .model, .feedback => null,
        };
    }

    pub fn focusedCall(o: *const Overlay, ui: *const View) ?usize {
        const i = (o.call(ui) orelse return null).raw;
        return if (i < ui.calls.items.len) ui.callAt(i).serial else null;
    }

    fn canListCalls(o: *const Overlay, ui: *const View) bool {
        const c = o.call(ui) orelse return false;
        return c.raw < ui.calls.items.len and (o.* == .command or c.back != null or ui.calls.items.len > 1);
    }

    pub fn followCall(o: *Overlay, ui: *const View, serial: ?usize) void {
        var raw = (o.call(ui) orelse return).raw;
        if (serial != null and o.focusedCall(ui) != serial) {
            raw = for (0..ui.calls.items.len) |i| {
                if (ui.callAt(i).serial == serial) break i;
            } else std.math.maxInt(usize);
        }
        switch (o.*) {
            .pager => |*p| p.source.call.raw = raw,
            .command => |*p| p.call.raw = raw,
            .logs => |*p| if (p.matches == null and p.remap == null) {
                p.picker.selected = @min(raw, ui.calls.items.len -| 1);
            } else {
                p.remap = raw;
            },
            else => unreachable,
        }
    }

    pub fn task(o: *const Overlay) ?m.task.Id {
        return if (o.* == .pager and o.pager.source == .background) o.pager.source.background.task else null;
    }

    pub fn scroll(o: *Overlay, ui: *View, by: i64) !void {
        switch (o.*) {
            .transcript => history.scroll(ui, &ui.ui.transcript, by),
            .progress => |*p| p.scroll(by),
            .sessions => |*p| p.scroll(by),
            .model => |*p| {
                p.notice = .none;
                p.form.move(by);
            },
            .feedback => |*p| p.scroll(by),
            .settings => |*p| if (p.tab == .config) p.config.scroll(by) else p.cursor().scroll(by),
            .context => |*p| if (p.ledger.open == .list) p.ledger.list.scroll(by) else try p.text.scroll(ui.a, null, by),
            .pager => |*p| try p.text.scroll(ui.a, if (p.archive) |*arc| arc else null, by),
            inline .help, .command, .reader => |*p| try p.text.scroll(ui.a, null, by),
            .tree => |*p| p.picker.move(p.entries.items.len, by),
            .logs => |*p| {
                try p.refresh(ui);
                p.picker.move(p.count(ui), by);
            },
        }
    }

    pub fn mouse(o: *Overlay, ui: *View, event: Mouse) !bool {
        return switch (o.*) {
            .transcript => history.mouse(ui, &ui.ui.transcript, event),
            .settings => |*s| s.mouse(event),
            .progress, .sessions, .model => false,
            .feedback => |*p| p.picker.mouse(ui, event),
            .tree => |*p| p.picker.mouse(ui, event),
            .logs => |*p| blk: {
                if (p.remap != null) {
                    try p.refresh(ui);
                    p.picker.sync(p.count(ui));
                }
                break :blk p.picker.mouse(ui, event);
            },
            .context => |*p| if (p.ledger.open == .list) false else p.text.mouse(ui, event),
            inline .command, .pager, .help, .reader => |*p| p.text.mouse(ui, event),
        };
    }

    /// Selection has no single keystroke. Resolve it by identity, never by
    /// screen row. Return true only for keys still addressing the same item.
    pub fn resolve(o: *Overlay, ui: *View, e: @import("../hit.zig").Entry) !bool {
        const id = e.target.id;
        switch (o.*) {
            .settings => |*s| return s.valid(e),
            .sessions => |*p| return p.resolve(e),
            .model => |*p| {
                if (e.cp != 0) return p.form.target(.{}).id == id;
                if (p.form.pick(.{}, e.target)) p.notice = .none;
            },
            .feedback => |*p| {
                if (e.cp == 0 and e.target.control == .item and e.target.arg < p.choices.len) {
                    p.picker.selected = e.target.arg;
                    p.picker.sync(p.choices.len);
                    p.focus = .target;
                    p.clearNotice();
                    return false;
                }
            },
            .logs => |*p| {
                if (p.remap != null and e.cp != 'q') return false;
                if (e.cp == 0) {
                    for (0..p.count(ui)) |i| if (ui.callAt(p.rawIndex(i)).serial == id) {
                        p.picker.selected = i;
                        p.picker.sync(p.count(ui));
                        break;
                    };
                } else if (p.filter.input == null and (e.cp == v.Key.enter or e.cp == 'c')) return o.focusedCall(ui) == id;
            },
            .tree => |*p| if (e.cp == 0) {
                for (p.entries.items, 0..) |entry, i| if (@backingInt(entry.id) == id) {
                    p.picker.selected = i;
                    p.picker.sync(p.entries.items.len);
                    break;
                };
            } else if (e.cp == v.Key.enter) return @backingInt(p.entries.items[p.picker.selected].id) == id,
            .context => |*p| if (e.cp == 0 and id < p.ledger.rows.len) {
                p.ledger.current = id;
                p.ledger.list.reveal = true;
            },
            .progress => |*p| return p.resolve(ui, e),
            .pager, .command => {
                if (o.* == .pager and o.pager.previous != null and e.cp == 'b') return true;
                if (e.cp == 'b' or e.cp == 'c') return o.focusedCall(ui) == id;
            },
            else => {},
        }
        return e.cp != 0;
    }

    pub fn settingsAction(action: Settings.Action) Action {
        return switch (action) {
            .none => .none,
            .close => .close,
            .agents => .agents,
            .stats => .stats,
            .config => |request| .{ .config = request },
        };
    }

    pub fn key(o: *Overlay, ui: *View, k: v.Key, pasted: bool) !Action {
        const esc = k.codepoint == v.Key.escape;
        switch (o.*) {
            .transcript => return viewerKey(ui, k, pasted),
            .progress => |*p| return progressKey(p, ui, k, pasted),
            .model => |*p| {
                if (!pasted and p.form.mode == .model and p.form.visible and (k.matchExact('a', .{}) or (p.form.rows.len != 0 and k.matchExact('e', .{})))) return .{ .catalog = k.codepoint == 'a' };
                const before = p.form;
                const action = p.form.key(k, pasted);
                if (before.shown != p.form.shown or before.picker.selected != p.form.picker.selected or before.effort != p.form.effort) p.notice = .none;
                return switch (action) {
                    .none => .none,
                    .cancel => .close,
                    .accept => .{ .model = true },
                    .session => .{ .model = false },
                };
            },
            .settings => |*u| return settingsAction(try u.keyWithView(ui, k, pasted)),
            .sessions => |*c| return switch (try c.key(k, pasted)) {
                .none => .none,
                .close => .close,
                else => |act| .{ .session = act },
            },
            .feedback => |*p| return switch (p.key(k, pasted, &i18n.of(ui.lang).feedback)) {
                .none => .none,
                .cancel => .close,
                .submit => .feedback,
            },
            inline .logs, .tree => |*p, tag| {
                const pick = &p.picker;
                pick.selection.clear();
                if (tag == .logs and try p.edit(ui, k, pasted)) return .none;
                if (pasted) return .none;
                const n = if (tag == .logs) p.count(ui) else p.entries.items.len;
                if (pick.selected < n) {
                    if (k.codepoint == v.Key.enter) return if (tag == .logs) .pager else .{ .rewind = p.entries.items[pick.selected].id };
                    if (tag == .logs and k.matches('c', .{})) return o.showCommand(ui, p.call(ui));
                }
                _ = pick.navigate(n, k.codepoint);
            },
            inline .context, .pager, .command, .help, .reader => |*p, tag| {
                if (tag == .reader) if (p.picture) |pic| {
                    if (pasted) return .none;
                    if (k.matches('y', .{})) try ui.enqueueCopy(pic.card.path);
                    return if (esc or k.matches('q', .{})) .close else .none;
                };
                if (tag == .context and p.ledger.open == .list) return o.contextKey(ui, k, pasted);
                const arc = if (tag == .pager and p.archive != null) &p.archive.? else null;
                const whole = tag != .pager or p.source == .call or (p.source.background.task == null and !p.source.background.facts.log_incomplete);
                if (try p.text.key(ui, arc, whole, k, pasted)) return .none;
                if (tag == .pager and p.previous != null and (esc or k.matches('b', .{}) or k.matches(v.Key.backspace, .{}))) return .back_progress;
                if (esc and tag == .context) {
                    try o.contextOpen(ui.a, .list);
                    return .none;
                }
                if (o.call(ui)) |c| {
                    if (tag == .pager and k.matches('c', .{}) and c.raw < ui.calls.items.len) return o.showCommand(ui, c);
                    if (esc and c.back != null) return .logs;
                    if (o.canListCalls(ui) and (k.matches('b', .{}) or k.matches(v.Key.backspace, .{}))) return .logs;
                }
            },
        }
        return if (esc or k.matches('q', .{})) .close else .none;
    }

    fn showCommand(o: *Overlay, ui: *View, c: Call) !Action {
        var next: Overlay = .{ .command = .{ .call = c } };
        errdefer next.deinit(ui.a);
        try next.command.text.body.replace(ui.a, ui.callAt(c.raw).cmd);
        o.deinit(ui.a);
        o.* = next;
        return .none;
    }

    pub fn render(o: *Overlay, ui: *View, frame: A, win: v.Window, pal: *const theme.Palette) !void {
        const words = &i18n.of(ui.lang).viewer;
        switch (o.*) {
            .reader => |*p| try p.text.render(ui, frame, win, pal, .{ .title = "", .reader = p }),
            .transcript => try history.viewer(ui, &ui.ui.transcript, frame, win),
            .progress => |*p| try p.render(frame, win, ui),
            .sessions => |*p| try p.render(frame, win, pal, ui.feedback.items, ui.ui.hits),
            .model => |*p| try p.render(frame, win, pal, i18n.of(ui.lang), ui.ui.hits),
            .feedback => |*p| try p.render(ui, frame, win, pal),
            .settings => |*p| try p.render(frame, win, pal, .{
                .lang = ui.lang,
                .hits = ui.ui.hits,
                .status = ui.selection_info,
                .version = ui.version,
                .name = ui.session_name.items,
                .id = ui.session_id,
                .cwd = ui.cwd.items,
                .model = ui.model,
                .effort = ui.effort,
                .meter = ui.budget.usage,
                .rows = ui.usage_rows.items,
            }),
            inline .logs, .tree => |*p| try Picker.render(p, ui, frame, win, pal),
            .context => |*p| switch (p.ledger.open) {
                .list => try p.ledger.render(frame, win, pal, ui),
                .row => try p.text.render(ui, frame, win, pal, .{ .title = words.context_title, .badge = try p.ledger.rowFacts(frame), .back = true }),
                .raw => try p.text.render(ui, frame, win, pal, .{ .title = words.raw_title, .badge = words.snapshot, .back = true }),
            },
            .command => |*p| try p.text.render(ui, frame, win, pal, .{ .title = words.command_title, .serial = o.focusedCall(ui) orelse 0, .calls = o.canListCalls(ui), .back = p.call.back != null }),
            .help => |*p| try p.text.render(ui, frame, win, pal, .{ .title = i18n.of(ui.lang).help_title, .marks = &p.marks }),
            .pager => |*p| {
                const bg = p.source == .background;
                const to_progress = p.previous != null;
                try p.text.render(ui, frame, win, pal, .{
                    .title = if (bg) words.background_title else words.log_title,
                    .badge = if (p.archive != null) words.archive else if (bg) words.no_file else words.inline_badge,
                    .calls = o.canListCalls(ui),
                    .command = !bg and o.focusedCall(ui) != null,
                    .serial = o.focusedCall(ui) orelse 0,
                    .back = if (bg) to_progress else p.source.call.back != null,
                    .to_progress = to_progress,
                });
            },
        }
    }

    fn contextOpen(self: *Overlay, a: A, open: Ledger.Open) !void {
        const c = &self.context.ledger;
        const o = &self.context.text;
        o.selection = .{};
        o.find = .{};
        o.top = 0;
        o.body.mode = .raw;
        o.info.reset();
        switch (open) {
            .list => o.body.reset(),
            .row => {
                const r = c.chosen() orelse return;
                if (r.kind != .bash) o.body.mode = .prose;
                try o.body.replace(a, r.full);
            },
            .raw => {
                o.info.mode = .prose;
                try o.info.replace(a, c.ledger);
                try o.body.replace(a, c.file);
            },
        }
        c.open = open;
    }

    fn contextKey(o: *Overlay, ui: *View, k: v.Key, pasted: bool) !Action {
        if (pasted) return .none;
        const c = &o.context.ledger;
        switch (c.key(k)) {
            .none => {},
            .close => return .close,
            .open => try o.contextOpen(ui.a, .row),
            .raw => try o.contextOpen(ui.a, .raw),
            .copy => try ui.copy(c.file),
        }
        return .none;
    }
};

pub fn contextInfo(a: A, head: m.NodeId, b: m.Budget, blobs: usize, shell: m.ShellSnapshot, lang: m.Language) ![]const u8 {
    const chat = &i18n.of(lang).chat;
    const words = &i18n.of(lang).viewer.ledger;
    const f = b.file;
    const u = b.usage;
    const fill = try Ledger.percent(a, f.bytes, f.limit);
    const hit = if (b.cachePercent()) |rate| try a.print("{d}%", .{rate}) else "?";
    const provenance = if (f.users != b.lineage_users)
        try a.print("\n" ++ kit.glyph.warn ++ " {s} · {s}", .{ words.users_differ, words.original })
    else if (b.context_edits != 0)
        try a.print("\n{s} · {s}", .{ chat.context_edited, words.original })
    else
        "";
    var input: [20]u8 = undefined;
    var cached: [20]u8 = undefined;
    var output: [20]u8 = undefined;
    const cap = if (b.capacity == 0) "?" else try a.print("{d}{s}", .{ b.capacity, words.configured });
    const share = if (b.last_stale) words.pre_edit else try m.feedback.inputShare(a, b);
    const soft = if (b.soft_budget == 0) "" else blk: {
        const rate = if (b.softPercent()) |pct| try a.print("{d}%", .{pct}) else if (b.last_stale) words.pre_edit else "?";
        break :blk try a.print(" · {s} {d} ({s})", .{ words.soft, b.soft_budget, rate });
    };
    var info: Io.Writer.Allocating = .init(a);
    const w = &info.writer;
    try w.print("{s} #{d} · {s} {d} · {s} {d} · {d} {s} · {s} {d}\n", .{ words.head, @backingInt(head), chat.rows, f.rows, chat.notes, f.notes, blobs, if (blobs == 1) words.blob else words.blobs, words.edited, b.context_edits });
    try w.print("{s} {d} bytes / {d} MiB ({s}) · {s} {d} · {s} {d}{s}\n", .{ words.file, f.bytes, f.limit / (1024 * 1024), fill, words.users, f.users, words.history, b.lineage_users, provenance });
    try w.print("{s} {s}/{s} · {s}{s} · {s} {s} · {s} {s}\n", .{
        words.last_in,
        m.feedback.amount(&input, b.last_in),
        cap,
        share,
        soft,
        words.cached,
        m.feedback.lastCached(&cached, b),
        words.out,
        m.feedback.amount(&output, b.last_out),
    });
    try w.print("Σ {s} {d} · {s} {d} ({s}) · {s} {d} · {s} {s} · {s} {d}\n", .{ words.in, u.input, words.cached, u.cached, hit, words.out, u.output, words.cost, try report.dollars(a, u.cost_microusd, u.cost_estimated), words.turn, u.turn });
    try w.print("{s} {s} · {s} {d}", .{ words.cwd, try Doc.single(a, shell.cwd), words.env, shell.env_delta.len });
    return info.written();
}

pub fn context(a: A, r: *rt, ui: *const View) !Overlay {
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    const tmp = ar.allocator();
    const snap = try r.committed(tmp); // committed head, NOT the live Bash edit draft
    const wire = if (ui.seq == 0) ui.wire else try tmp.print("{s}#{d}", .{ ui.wire, ui.seq });
    return contextView(a, snap.bytes, .{
        .budget = snap.budget,
        .head = r.position().head,
        .shell = snap.shell,
        .wire = wire,
        .lang = ui.lang,
    });
}

/// Commit snapshot: rank once; Enter shows a row, `i` shows the file.
pub fn contextView(a: A, bytes: []const u8, facts: Ledger.Facts) !Overlay {
    var o: Overlay = .{ .context = .{ .ledger = try Ledger.init(a, bytes, facts) } };
    errdefer o.deinit(a);
    const c = &o.context.ledger;
    const arena = c.arena.allocator();
    c.ledger = try arena.print("{s} · {s}", .{ try contextInfo(arena, facts.head, facts.budget, c.blobs, facts.shell, facts.lang), facts.wire });
    return o;
}

/// Ctrl+O borrows the transcript and opens at its end.
pub fn transcript(view: *View) Overlay {
    view.ui.transcript.reset();
    return .transcript;
}

/// Ctrl+F in fullscreen chat: the viewer at block `at`, else where chat
/// stands, with its find prompt open. Chat keeps its own position.
pub fn findView(view: *View, at: ?usize) Overlay {
    const o = transcript(view);
    const vp = &view.ui.transcript;
    vp.anchor = if (at) |i| .{ .block = i, .serial = view.blocks.items[i].serial } else view.ui.chat.anchor;
    vp.find = .{};
    return o;
}

/// Ctrl+T Progress: the lines of work, read live from the view.
pub fn progressView(view: *View) Overlay {
    view.ui.progress.reset();
    return .{ .progress = .{} };
}

pub fn progressKey(p: *Progress, view: *View, k: v.Key, pasted: bool) !Action {
    if (pasted) return .none;
    return switch (try p.key(view, k)) {
        .none => .none,
        .close => .close,
        .pager => |id| .{ .task_log = id },
        .cancel => |id| .{ .cancel_task = id },
    };
}

fn viewerKey(view: *View, k: v.Key, pasted: bool) !Action {
    if (view.ui.transcript.find) |*f| {
        const vp = &view.ui.transcript;
        if (f.prompt.input != null) {
            vp.selection.clear();
            // Nothing found yet: the first Esc goes back to chat.
            if (!pasted and k.codepoint == v.Key.escape and f.prompt.query.line.len == 0) return .close;
            const accepted = f.prompt.edit(k, pasted);
            if (!pasted and k.codepoint == v.Key.enter) f.moved();
            if (accepted) try history.seek(view, vp, false);
            return .none;
        }
        const prev = k.matches('N', .{}) or k.matches('n', .{ .shift = true });
        if (!pasted and (prev or k.matches('n', .{}))) {
            vp.selection.clear();
            try history.seek(view, vp, prev);
            return .none;
        }
        if (!pasted and (k.matches('/', .{}) or k.matches('f', .{ .ctrl = true }))) {
            vp.selection.clear();
            f.prompt.input = .{};
            return .none;
        }
    }
    if (pasted) return .none;
    if (k.matches('y', .{})) {
        try history.copy(view, &view.ui.transcript);
        return .none;
    }
    view.ui.transcript.selection.clear();
    if (k.matches('q', .{}) or k.codepoint == v.Key.escape or k.matches('o', .{ .ctrl = true })) return .close;
    // Archived output: /logs on the last call shown, Enter opens its log.
    if (k.matches('p', .{ .ctrl = true })) return .logs;
    if (k.matches('t', .{ .ctrl = true })) view.ui.transcript.thinking = !view.ui.transcript.thinking;
    history.navigate(view, &view.ui.transcript, k.codepoint);
    return .none;
}

const Pager = struct {
    previous: ?Progress = null,
    text: TextViewer = .{},
    archive: ?Archive = null,
    source: union(enum) {
        call: Call,
        background: struct { task: ?m.task.Id, facts: m.task.Progress, lang: m.Language, missing: ?[]const u8 = null },
    } = .{ .call = .{} },

    fn describeMissing(p: *Pager, a: A) !void {
        const bg = &p.source.background;
        var label: Io.Writer.Allocating = .init(a);
        defer label.deinit();
        const chat = &i18n.of(bg.lang).chat;
        const failed: ?[]const u8 = if (bg.missing) |name| try @import("../turn_status.zig").substitute(a, chat.failed_with, name) else null;
        defer if (failed) |text| a.free(text);
        try label.writer.print("{s}\n", .{failed orelse i18n.of(bg.lang).viewer.no_archive});
        try Archive.writeStatus(&label.writer, bg.lang, bg.facts);
        try p.text.info.replace(a, label.written());
    }

    /// A settled path must still name the open file. Reopen replacements at
    /// EOF; follow a growing prefix only if the reader was at its end.
    pub fn backgroundFacts(p: *Pager, a: A, runtime: *rt, path: ?[]const u8, facts: m.task.Progress, live: bool) !void {
        const o = &p.text;
        const bg = &p.source.background;
        if (!live) bg.task = null;
        bg.facts = facts;
        if (p.archive) |arc| if (path == null or (!live and !(arc.names(runtime, path.?) catch false))) {
            arc.close(a);
            p.archive = null;
            bg.missing = null;
            o.body.reset();
            o.selection = .{};
            o.top = 0;
        };
        const opened = p.archive == null and path != null;
        if (opened) p.archive = Archive.open(a, runtime, bg.lang, path.?, facts) catch |err| blk: {
            bg.missing = @errorName(err);
            break :blk null;
        };
        const arc = if (p.archive) |*arc| arc else return p.describeMissing(a);
        const tail = opened or (o.top >= o.last() and arc.end == arc.size);
        if (!(try arc.refresh(facts) or opened) or !tail) return arc.describe(a, &o.info);
        const width = o.body.width;
        o.selection = .{};
        _ = try arc.window(a, &o.body, &o.info, .{ .raw = arc.size });
        if (width == 0) return;
        try o.layout(a, width);
        o.top = o.last();
        o.selection.port.top = o.top;
    }
};

pub fn pager(a: A, runtime: *rt, lang: m.Language, archive: ?[]const u8, inline_doc: *const Doc) !Overlay {
    var next: Overlay = .{ .pager = .{} };
    errdefer next.deinit(a);
    const o = &next.pager.text;
    if (archive) |path| {
        next.pager.archive = try Archive.open(a, runtime, lang, path, null);
        _ = try next.pager.archive.?.window(a, &o.body, &o.info, .{ .raw = 0 });
    } else {
        try o.info.replace(a, i18n.of(lang).viewer.inline_output);
        try o.body.text.appendSlice(a, inline_doc.text.items);
        try o.body.runs.appendSlice(a, inline_doc.runs.items);
        try o.body.tabs.appendSlice(a, inline_doc.tabs.items);
    }
    return next;
}

/// A background task's archive: a live task's (`live`) or a settled result's.
/// A missing or refused file still shows the task's archive facts.
pub fn backgroundPager(a: A, runtime: *rt, lang: m.Language, path: ?[]const u8, facts: m.task.Progress, live: ?m.task.Id) !Overlay {
    var next: Overlay = .{ .pager = .{ .source = .{ .background = .{ .task = live, .lang = lang, .facts = facts } } } };
    errdefer next.deinit(a);
    const o = &next.pager;
    if (path) |p| if (Archive.open(a, runtime, lang, p, facts)) |arc| {
        o.archive = arc;
        _ = try o.archive.?.window(a, &o.text.body, &o.text.info, .{ .raw = 0 });
        return next;
    } else |err| {
        o.source.background.missing = @errorName(err);
    };
    try o.describeMissing(a);
    return next;
}
