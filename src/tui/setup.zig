//! The first run and `hanu setup`: four screens, then one save. It holds the
//! terminal like the chat, without a session or an engine.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const App = @import("app.zig");
const term = @import("term.zig");
const theme = @import("theme.zig");
const symbols = @import("symbols.zig");
const kit = @import("ui.zig");
const i18n = @import("i18n.zig");
const framing = @import("decoder.zig");
const ListCursor = @import("list_cursor.zig");
const Hidden = @import("panel/hidden.zig");
const Lines = @import("panel/help.zig").Lines;
const publicText = @import("panel/connection.zig").publicText;
const substitute = @import("turn_status.zig").substitute;
const duration = @import("turn_status.zig").duration;
const LineInput = @import("line_input.zig").LineInput;
const word = @import("editor.zig").word;
const A = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
const Key = v.Key;
const Setup = @This();
const Terminal = term.Terminal(Setup);
const eql = std.mem.eql;

pub const Service = enum {
    openai,
    anthropic,
    deepseek,
    glm,
    kimi,
    compatible,

    /// GLM and Kimi have separate hosts, and keys, for China.
    fn asksUrl(s: Service) bool {
        return s == .compatible or s == .glm or s == .kimi;
    }

    /// The same in every language, like the names in the config.
    pub fn label(s: Service) Text {
        return i18n.of(.en).setup.services[@backingInt(s)];
    }
};

/// What is configured for one service when setup opens.
pub const Offer = struct {
    url: Text,
    variable: Text,
    /// The variable holds a key.
    live: bool = false,
    /// The normalized URL a saved key belongs to. A new key replaces that one.
    record: ?Text = null,
};

pub const Draft = struct {
    service: Service,
    url: Text,
    key: union(enum) { environment, saved, typed: Text },
    model: Text = "",
    context_window: ?u64 = null,
    max_tokens: ?u64 = null,
    /// The user accepted plain HTTP to this URL.
    confirmed: bool = false,
    /// Null when unchanged.
    theme: ?Text = null,
    symbols: ?m.Symbols = null,
    background: ?theme.Background = null,
};

pub const Model = struct { id: Text, context_window: ?u64 = null, max_tokens: ?u64 = null };
pub const Found = struct {
    host: Text,
    models: []const Model,
    /// The row to select, or null to let the user choose.
    first: ?usize,
};

/// Settings the save removes, and the variable Bash would then see.
pub const Review = struct { drops: Text = "", exposed: Text = "" };

pub const Trouble = struct {
    why: std.meta.FieldEnum(@FieldType(i18n.Strings.Setup, "trouble")),
    detail: Text = "",
    /// The file at fault, named in place of `detail`.
    refusal: ?m.Refusal = null,

    /// The request failed, but the choices may still be right.
    fn skippable(t: Trouble) bool {
        return switch (t.why) {
            .rejected, .refused, .no_list, .status, .unreachable_host, .tls, .timeout, .empty, .unreadable => true,
            else => false,
        };
    }

    /// The files cannot be read or are no longer what setup opened with.
    fn final(t: Trouble) bool {
        return t.why == .changed or t.why == .partial or t.why == .unusable;
    }
};

pub const Destination = struct { url: Text, insecure: bool };

/// The application's half. `connect` runs on another thread; what the replies
/// point to lives in the given arena, which is wiped.
pub const Hooks = struct {
    ctx: *anyopaque,
    destination: *const fn (*anyopaque, A, Service, Text) ?Destination,
    connect: *const fn (*anyopaque, A, *const Draft) Reply,
    review: *const fn (*anyopaque, A, *const Draft) Review,
    save: *const fn (*anyopaque, A, *const Draft) ?Trouble,

    pub const Reply = union(enum) { found: Found, trouble: Trouble };
};

pub const Options = struct {
    language: m.Language,
    version: Text,
    config_dir: ?Text,
    theme: Text,
    symbols: m.Symbols,
    service: Service,
    offers: std.EnumArray(Service, Offer),
    /// Why these are not the current settings.
    start: ?Trouble = null,
    /// The chat starts after the save.
    first: bool,
};

/// Saved, or left without saving, with this exit code.
/// A save hands over the background, if the terminal answered, for the first session.
pub const Outcome = union(enum) { saved: ?theme.Background, quit: u8 };

const Ask = enum { http, replace };
const looks = [_]Text{ "auto", "main", "dawn" };

a: A,
io: Io,
opts: Options,
hooks: Hooks,
words: *const i18n.Strings.Setup,
active: theme.Active,
/// The terminal's background, which `auto` follows.
background: ?theme.Background = null,
/// Null keeps a theme outside the three.
look: ?usize,
/// What `symbols` resolved to at the start, and what is shown.
offered: symbols.Set,
set: symbols.Set,
step: enum { look, service, key, model } = .look,
service: Service,
/// The service the fields below belong to.
entered: ?Service = null,
url: LineInput(2048) = .{},
key: Hidden = .{},
in_url: bool = false,
bad_paste: bool = false,
ask: ?Ask = null,
/// The question on screen, so an Enter typed before it is not an answer.
seen: ?Ask = null,
agreed: std.EnumSet(Ask) = .empty,
trouble: ?Trouble = null,
/// The list was skipped: the model ID is typed.
typing: bool = false,
input: LineInput(256) = .{},
selected: ?usize = null,
list: ListCursor = .{},
found: ?Found = null,
/// The request's draft and reply. Wiped with the key.
memory: std.heap.ArenaAllocator,
draft: Draft = undefined,
reply: Hooks.Reply = undefined,
work: ?Io.Future(void) = null,
answered: std.atomic.Value(bool) = .init(false),
stopping: bool = false,
outcome: ?Outcome = null,

// What `term.Terminal` and the decoder need.
tty: *v.Tty = undefined,
terminal: *v.Vaxis = undefined,
wake_fds: [2]std.posix.fd_t = .{ -1, -1 },
held: bool = false,
hung_up: bool = false,
quitting: bool = false,
stopped: bool = false,
repaint: bool = true,
decoder: framing.Decoder = .{},
read_buf: [4096]u8 = undefined,
esc_at: i64 = 0,
/// When the background query without an answer yet was sent.
asked: ?i64 = null,
drawn: bool = false,

pub const answer_ms = App.answer_ms;
pub const unanswered = App.unanswered;

pub fn run(gpa: A, io: Io, env: *std.process.Environ.Map, opts: Options, hooks: Hooks) !Outcome {
    const fds = Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch return error.NoWakeDescriptor;
    defer for (fds) |fd| Io.Threaded.closeFd(fd);
    const signals = term.Signals.arm(fds[1]);
    defer signals.disarm();
    var buffer: [16384]u8 = undefined;
    var tty = try term.open(io, &buffer, true);
    defer term.close(io, &tty);
    var vx = try term.init(io, gpa, env);
    defer term.deinit(&vx, gpa);
    const wiping = Hidden.wiping(&gpa);
    var s = try init(gpa, wiping, io, opts, hooks, symbols.resolve(env, opts.symbols));
    defer s.deinit();
    if (symbols.console(env)) {
        s.background = .console;
        try s.recolour();
    }
    s.tty = &tty;
    s.terminal = &vx;
    s.wake_fds = fds;
    s.held = true;
    defer {
        s.handBack();
        // `deinit` may wait for the request: from here a signal ends Hanu.
        signals.disarm();
    }
    try enter(&s, tty.writer());
    try vx.setBracketedPaste(tty.writer(), true);
    if (s.background == null) {
        s.asked = s.now();
        s.decoder.cpr_pending = 1;
        try tty.writer().writeAll(v.ctlseqs.osc11_query ++ v.ctlseqs.cursor_position_request);
    }
    try tty.writer().flush();
    return s.loop();
}

pub fn init(gpa: A, wiping: A, io: Io, opts: Options, hooks: Hooks, set: symbols.Set) !Setup {
    const own: ?theme.Active = theme.load(gpa, io, opts.config_dir, opts.theme, null) catch |err| if (err == error.InvalidTheme) null else return err;
    return .{
        .a = gpa,
        .io = io,
        .opts = opts,
        .hooks = hooks,
        .words = &i18n.of(opts.language).setup,
        .active = own orelse try theme.load(gpa, io, null, looks[0], null),
        .look = for (looks, 0..) |name, i| {
            if (eql(u8, name, opts.theme)) break i;
        } else if (own == null) 0 else null,
        .offered = set,
        .set = set,
        .service = opts.service,
        .trouble = opts.start,
        .memory = .init(wiping),
    };
}

pub fn deinit(s: *Setup) void {
    s.cancel();
    s.wipe();
    s.memory.deinit();
}

/// What `hanu setup` prints after a save.
pub fn done(language: m.Language) Text {
    return i18n.of(language).setup.done;
}

fn enter(s: *Setup, w: *Io.Writer) !void {
    try s.terminal.enterAltScreen(w);
}

fn leave(_: *Setup, _: *Io.Writer) bool {
    return true;
}

fn handBack(s: *Setup) void {
    Terminal.takeReply(s);
    Terminal.handBack(s, leave);
}

fn now(s: *Setup) i64 {
    return Io.Clock.awake.now(s.io).toMilliseconds();
}

pub fn loop(s: *Setup) !Outcome {
    var frame = std.heap.ArenaAllocator.init(s.a);
    defer frame.deinit();
    while (true) {
        if (Terminal.signaled(s)) return .{ .quit = 128 + term.Signals.last.load(.acquire) };
        if (s.hung_up) return .{ .quit = 128 + @as(u8, @intCast(@backingInt(std.posix.SIG.HUP))) };
        if (s.outcome) |outcome| {
            if (outcome != .saved) return outcome;
            // The wait of `handBack`, before the background is handed over.
            Terminal.takeReply(s);
            return .{ .saved = s.background };
        }
        if (!s.held and Terminal.foreground(s)) {
            try Terminal.take(s, enter);
            s.terminal.queueRefresh();
            s.repaint = true;
        }
        if (s.answered.load(.acquire)) s.finish();
        if (s.asked != null and s.unanswered(answer_ms) == 0) try s.answer(.dark);
        const hold = if (s.drawn) 0 else s.unanswered(App.hold_ms);
        if (s.repaint and s.held and hold == 0) {
            _ = frame.reset(.retain_capacity);
            try s.paint(frame.allocator());
            s.drawn = true;
        }
        // After "Stopping" is on screen: macOS cannot cancel a name lookup.
        if (s.stopping) {
            s.cancel();
            continue;
        }
        const lone = s.decoder.expires();
        // In the background, look for `fg` every second.
        var timeout: i64 = if (!s.held) 1000 else if (lone) @max(0, s.esc_at - s.now()) else -1;
        const reply = if (hold != 0) hold else s.unanswered(answer_ms);
        if (reply != 0) timeout = if (timeout < 0) reply else @min(reply, timeout);
        const ready = try term.waitReady(s.io, Terminal.ttyFd(s), s.wake_fds[0], @intCast(timeout));
        if (ready.count == 0 and lone and s.now() >= s.esc_at) try s.decoder.expire(s) else try s.pump(ready);
    }
}

fn pump(s: *Setup, ready: term.Ready) !void {
    if (ready.wake_events != 0) {
        try Terminal.drainWake(s, ready.wake_events);
        s.repaint = true;
    }
    if (!ready.tty) return;
    const got = s.tty.read(&s.read_buf) catch |err| switch (@as(anyerror, err)) {
        error.EndOfStream, error.InputOutput => 0,
        else => return err,
    };
    if (got == 0) {
        s.hung_up = true;
        return;
    }
    defer std.crypto.secureZero(u8, s.read_buf[0..got]);
    try s.decoder.feed(s, s.read_buf[0..got]);
    s.esc_at = s.now() + @as(i64, if (s.decoder.len == 1 and s.decoder.buf[0] == 27) 25 else 500);
}

/// Like the chat's fields, a typed key does not survive the shell.
fn pause(s: *Setup) void {
    s.handBack();
    s.cancel();
    if (s.key.line.len != 0) {
        s.wipe();
        if (s.step == .key or s.step == .model) {
            s.step = .key;
            s.fail(.wiped);
        }
    }
    std.posix.raise(.TSTP) catch {};
}

pub fn event(s: *Setup, e: framing.Event) !void {
    // Input read together with the last Enter belongs to no one. A reply is Hanu's.
    if (s.outcome != null and e != .background) return;
    s.repaint = true;
    switch (e) {
        .key => |k| try s.press(k.k, k.pasted),
        .paste_start => s.bad_paste = false,
        .paste_end => if (s.step == .key and !s.in_url and s.work == null and (s.bad_paste or s.decoder.paste_changed)) {
            const full = !s.decoder.paste_changed and s.key.line.len == s.key.line.buf.len;
            s.key.wipe();
            s.fail(if (full) .long_paste else .bad_paste);
        },
        // Terminals answer in order: one that skipped the colour has none to give.
        .cursor_position => if (s.asked != null) try s.answer(.dark),
        .background => |light| {
            s.background = null;
            try s.answer(if (light) .light else .dark);
        },
        else => {},
    }
}

fn answer(s: *Setup, background: theme.Background) !void {
    s.asked = null;
    s.background = s.background orelse background;
    try s.recolour();
}

fn recolour(s: *Setup) !void {
    s.active = theme.load(s.a, s.io, s.opts.config_dir, if (s.look) |i| looks[i] else s.opts.theme, s.background) catch |err| if (err == error.InvalidTheme) theme.plain(s.background) else return err;
}

fn press(s: *Setup, k: Key, pasted: bool) !void {
    if (!pasted and k.matches('c', .{ .ctrl = true })) {
        s.outcome = .{ .quit = 130 };
        return;
    }
    if (!pasted and k.matches('z', .{ .ctrl = true })) return s.pause();
    const accept = !pasted and k.matchExact(Key.enter, .{});
    const escape = !pasted and k.matchExact(Key.escape, .{});
    if (s.trouble) |t| if (t.final()) {
        if (accept or escape) s.outcome = .{ .quit = 1 };
        return;
    };
    if (s.work != null) {
        // The request reads the fields' copy, so they stay as they are.
        s.stopping = s.stopping or escape;
        return;
    }
    if (pasted) return s.edit(k, true);
    if (escape) return s.back();
    const by = ListCursor.delta(k.codepoint, s.list.page);
    switch (s.step) {
        .look => {
            if (accept) {
                s.step = .service;
            } else if (k.codepoint == Key.up or k.codepoint == Key.down) {
                s.look = if (s.look) |i| @min(ListCursor.move(i, by.?), looks.len - 1) else 0;
                try s.recolour();
            } else if (k.codepoint == Key.left or k.codepoint == Key.right) {
                const n = std.enums.values(symbols.Set).len;
                s.set = @fromBackingInt(@intCast((@as(usize, @backingInt(s.set)) + if (k.codepoint == Key.left) n - 1 else 1) % n));
            }
        },
        .service => {
            if (accept) return s.open();
            if (by) |n| s.service = @fromBackingInt(@intCast(@min(ListCursor.move(@backingInt(s.service), n), std.enums.values(Service).len - 1)));
        },
        .key => {
            if (accept) return s.connect();
            if (k.matchExact('s', .{ .ctrl = true })) {
                if (s.trouble) |t| if (t.skippable()) {
                    s.typing = true;
                    s.input.set("");
                    s.trouble = null;
                    s.step = .model;
                };
                return;
            }
            if (k.codepoint == Key.tab or k.codepoint == Key.up or k.codepoint == Key.down) {
                if (s.service.asksUrl()) s.in_url = !s.in_url;
                return;
            }
            try s.edit(k, false);
        },
        .model => {
            if (accept) return s.save();
            if (!s.typing) if (by) |n| {
                const rows = s.filter();
                s.selected = if (s.selected) |i| @min(ListCursor.move(i, n), rows.typed + rows.hits - 1) else 0;
                s.list.reveal = true;
                s.trouble = null;
                return;
            };
            try s.edit(k, false);
        },
    }
}

fn back(s: *Setup) void {
    if (s.ask != null) {
        s.ask = null;
        return;
    }
    s.trouble = null;
    switch (s.step) {
        .look => s.outcome = .{ .quit = 130 },
        .service => s.step = .look,
        .key => s.step = .service,
        .model => s.step = .key,
    }
}

fn offer(s: *const Setup) Offer {
    return s.opts.offers.get(s.service);
}

/// Open the key screen, with its fields empty for another service.
fn open(s: *Setup) void {
    s.step = .key;
    if (s.entered == s.service) return;
    s.wipe();
    s.entered = s.service;
    s.url.set(s.offer().url);
    s.in_url = s.service.asksUrl() and s.url.len == 0;
}

/// Forget the key and all that was agreed or fetched with it.
fn wipe(s: *Setup) void {
    s.key.wipe();
    s.found = null;
    _ = s.memory.reset(.free_all);
    s.ask = null;
    s.agreed = .empty;
    s.trouble = null;
}

fn edit(s: *Setup, k: Key, pasted: bool) !void {
    switch (s.step) {
        .look, .service => {},
        .key => if (s.in_url) {
            if (type_(&s.url, k, pasted)) s.wipe();
        } else {
            const before = s.key.line.len;
            const changed = type_(&s.key.line, k, pasted);
            if (s.key.line.len < before) std.crypto.secureZero(u8, s.key.line.buf[s.key.line.len..]);
            if (changed) {
                s.ask = null;
                s.agreed.remove(.replace);
                s.trouble = null;
            } else if (pasted) s.bad_paste = true;
        },
        .model => if (type_(&s.input, k, pasted)) {
            s.trouble = null;
            if (!s.typing) {
                s.selected = if (s.input.len == 0) s.found.?.first else s.filter().nearest;
                s.list.top = 0; // the typed ID is the first row
            }
        },
    }
}

/// Edit one field. False when nothing changed.
fn type_(line: anytype, k: Key, pasted: bool) bool {
    if (!pasted) text: {
        const before = line.len;
        switch (k.codepoint) {
            Key.left, Key.right => line.step(k.codepoint == Key.right),
            Key.home => line.cursor = 0,
            Key.end => line.cursor = line.len,
            Key.backspace, Key.delete => line.remove(k.codepoint == Key.backspace),
            else => if (k.matchExact('u', .{ .ctrl = true })) {
                line.set("");
            } else if (k.matchExact('a', .{ .ctrl = true })) {
                line.cursor = 0;
            } else if (k.matchExact('e', .{ .ctrl = true })) {
                line.cursor = line.len;
            } else if (k.matchExact('k', .{ .ctrl = true })) {
                line.len = line.cursor;
            } else if (k.matchExact('w', .{ .ctrl = true })) {
                line.cut(word(line.text()[0..line.cursor], false), line.cursor);
            } else if (!k.mods.ctrl and !k.mods.alt) break :text,
        }
        return line.len != before;
    }
    var one: [4]u8 = undefined;
    defer std.crypto.secureZero(u8, &one);
    const bytes = @TypeOf(line.*).keyText(k, &one) orelse return false;
    return publicText(bytes) and line.insert(bytes);
}

/// The key this screen would use, or null without one.
fn source(s: *const Setup, to: Destination) ?@FieldType(Draft, "key") {
    if (s.key.line.len != 0) return .{ .typed = s.key.line.text() };
    if (s.offer().live) return .environment;
    return if (eql(u8, s.offer().record orelse return null, to.url)) .saved else null;
}

fn fail(s: *Setup, why: @FieldType(Trouble, "why")) void {
    s.trouble = .{ .why = why };
}

fn connect(s: *Setup) !void {
    s.trouble = null;
    var scratch = std.heap.ArenaAllocator.init(s.a);
    defer scratch.deinit();
    const to = s.hooks.destination(s.hooks.ctx, scratch.allocator(), s.service, s.url.text()) orelse {
        s.in_url = s.service.asksUrl();
        return s.fail(.bad_url);
    };
    const key = s.source(to) orelse {
        if (!s.in_url) s.fail(.no_key);
        s.in_url = false;
        return;
    };
    if (key == .typed and std.mem.find(u8, to.url, key.typed) != null) return s.fail(.reflected);
    if (s.service.asksUrl()) s.url.set(to.url);
    for (std.enums.values(Ask)) |ask| {
        const needed = switch (ask) {
            .http => to.insecure,
            .replace => key == .typed and s.offer().record != null,
        };
        if (!needed or s.agreed.contains(ask)) continue;
        if (s.ask != ask or s.seen != ask) {
            s.ask = ask;
            return;
        }
        s.agreed.insert(ask);
        s.ask = null;
    }
    s.found = null;
    _ = s.memory.reset(.free_all);
    const a = s.memory.allocator();
    s.draft = s.choices();
    s.draft.url = try a.dupe(u8, s.url.text());
    s.draft.key = if (key == .typed) .{ .typed = try a.dupe(u8, key.typed) } else key;
    s.answered.store(false, .release);
    s.work = s.io.concurrent(request, .{s}) catch |err| {
        s.trouble = .{ .why = .failed, .detail = @errorName(err) };
        return;
    };
}

fn choices(s: *const Setup) Draft {
    return .{
        .service = s.service,
        .url = s.url.text(),
        .key = .saved,
        .confirmed = s.agreed.contains(.http),
        .background = s.background,
        .theme = if (s.look) |i| if (eql(u8, looks[i], s.opts.theme)) null else looks[i] else null,
        .symbols = if (s.set == s.offered) null else switch (s.set) {
            inline else => |set| @field(m.Symbols, @tagName(set)),
        },
    };
}

fn request(s: *Setup) void {
    s.reply = s.hooks.connect(s.hooks.ctx, s.memory.allocator(), &s.draft);
    s.answered.store(true, .release);
    if (s.wake_fds[1] >= 0) _ = std.posix.system.write(s.wake_fds[1], "\x01", 1);
}

fn cancel(s: *Setup) void {
    if (s.work) |*work| work.cancel(s.io);
    s.work = null;
    s.answered.store(false, .release);
    s.stopping = false;
    s.repaint = true;
}

pub fn finish(s: *Setup) void {
    s.work.?.await(s.io);
    s.work = null;
    s.answered.store(false, .release);
    s.repaint = true;
    switch (s.reply) {
        .trouble => |t| s.trouble = t,
        .found => |found| {
            if (found.models.len == 0) return s.fail(.empty);
            s.found = found;
            s.typing = false;
            s.input.set("");
            s.selected = found.first;
            s.list = .{};
            s.step = .model;
        },
    }
}

/// What Enter saves, apart from the key.
fn chosen(s: *const Setup, a: A) !Draft {
    var draft = s.choices();
    if (s.typing) {
        draft.model = s.input.text();
    } else if (s.selected) |i| {
        const row = (try s.matches(a))[i];
        draft.model = row.id;
        draft.context_window = row.context_window;
        draft.max_tokens = row.max_tokens;
    }
    return draft;
}

fn save(s: *Setup) !void {
    var scratch = std.heap.ArenaAllocator.init(s.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    var draft = try s.chosen(a);
    if (draft.model.len == 0) return s.fail(if (s.typing) .bad_model else .no_choice);
    const to = s.hooks.destination(s.hooks.ctx, a, s.service, s.url.text()) orelse return s.fail(.bad_url);
    draft.key = s.source(to) orelse return s.fail(.no_key);
    if (s.hooks.save(s.hooks.ctx, s.memory.allocator(), &draft)) |t| s.trouble = t else s.outcome = .{ .saved = s.background };
}

/// The rows of the list: the typed text, unless it is a listed ID, then the models it matches.
fn matches(s: *const Setup, a: A) ![]const Model {
    var rows: std.ArrayList(Model) = .empty;
    if (s.filter().typed != 0) try rows.append(a, .{ .id = s.input.text() });
    for (s.found.?.models) |row| if (s.hit(row)) try rows.append(a, row);
    return rows.items;
}

fn hit(s: *const Setup, row: Model) bool {
    return std.ascii.findIgnoreCase(row.id, s.input.text()) != null;
}

/// How many rows offer the typed text (0 or 1) and how many match it, and the row to
/// select: the typed ID if it is listed, else the first match, else the typed text.
fn filter(s: *const Setup) struct { typed: usize, hits: usize, nearest: usize } {
    var hits: usize = 0;
    var listed: ?usize = null;
    for (s.found.?.models) |row| if (s.hit(row)) {
        if (eql(u8, row.id, s.input.text())) listed = hits;
        hits += 1;
    };
    return .{ .typed = @intFromBool(s.input.len != 0 and listed == null), .hits = hits, .nearest = listed orelse @intFromBool(hits != 0) };
}

fn paint(s: *Setup, a: A) !void {
    const vx = s.terminal;
    const w = s.tty.writer();
    const sz = try @import("frame.zig").ttySize(s.tty);
    if (sz.cols != vx.screen.width or sz.rows != vx.screen.height) try vx.resize(s.a, w, sz);
    const win = vx.window();
    win.hideCursor();
    try s.draw(a, win);
    try symbols.render(s.set, vx, w);
    try w.flush();
    s.repaint = false;
}

/// One frame from the top. In a short window the blank lines go first.
const Page = struct {
    a: A,
    w: v.Window,
    pal: *const theme.Palette,
    y: u16 = 0,
    spare: u16 = 0,

    fn gap(p: *Page) void {
        if (p.spare == 0) return;
        p.spare -= 1;
        p.y += 1;
    }

    fn write(p: *Page, x: u16, text: Text, fg: v.Color) u16 {
        return p.pal.write(p.w, p.y, x, text, .{ .fg = fg });
    }

    fn row(p: *Page, on: bool, name: Text, x: u16, note: Text) void {
        const pal = p.pal;
        const bg: v.Color = if (on) pal.overlay_bg else .default;
        if (on) {
            pal.bar(p.w, p.y, bg);
            _ = pal.write(p.w, p.y, 2, kit.glyph.select, .{ .fg = pal.accent, .bg = bg });
        }
        _ = pal.write(p.w, p.y, 4, name, .{ .fg = pal.text, .bg = bg, .bold = on });
        _ = pal.write(p.w, p.y, x, note, .{ .fg = if (on) pal.subtle else pal.muted, .bg = bg });
        p.y += 1;
    }

    fn border(p: *Page, ends: [2]Text, label: Text, on: bool) void {
        const pal = p.pal;
        const line = if (on) pal.accent else pal.muted;
        const last = p.w.width -| 3;
        kit.rule(pal, p.w.child(.{ .x_off = 2, .y_off = p.y, .width = last -| 2, .height = 1 }), 0, line, &.{});
        _ = p.write(2, ends[0], line);
        _ = p.write(last, ends[1], line);
        if (label.len != 0) _ = p.write(p.write(p.write(3, " ", line), label, if (on) pal.text else pal.subtle), " ", line);
        p.y += 1;
    }

    fn top(p: *Page, label: Text, on: bool) void {
        p.border(.{ kit.glyph.top_left, kit.glyph.top_right }, label, on);
    }

    fn bottom(p: *Page, on: bool) void {
        p.border(.{ kit.glyph.bottom_left, kit.glyph.bottom_right }, "", on);
    }

    /// The inside of a box row, between its borders.
    fn inside(p: *Page, on: bool) v.Window {
        const line = if (on) p.pal.accent else p.pal.muted;
        _ = p.write(2, kit.glyph.gutter, line);
        _ = p.write(p.w.width -| 3, kit.glyph.gutter, line);
        defer p.y += 1;
        return p.w.child(.{ .x_off = 4, .y_off = p.y, .width = p.w.width -| 8, .height = 1 });
    }

    fn field(p: *Page, label: Text, on: bool, text: Text, caret: u16) void {
        p.top(label, on);
        const box = p.inside(on);
        _ = p.pal.write(box, 0, 0, text, .{ .fg = p.pal.text });
        if (on) box.showCursor(@min(caret, box.width -| 1), 0);
        p.bottom(on);
    }

    /// Whole hints only, the key brighter than its action.
    fn hints(p: *Page, items: []const Text) void {
        var x: u16 = 2;
        for (items, 0..) |item, i| {
            const sep = if (i == 0) 0 else theme.width(kit.glyph.sep);
            if (x + sep + theme.width(item) > p.w.width) return;
            if (i != 0) x = p.write(x, kit.glyph.sep, p.pal.muted);
            const at = std.mem.findScalar(u8, item, ' ').?;
            x = p.write(p.write(x, item[0..at], p.pal.text), item[at..], p.pal.muted);
        }
    }
};

const chick_x = 2;
const text_x = 13;
const preview_rows = 8;

pub fn draw(s: *Setup, a: A, window: v.Window) !void {
    const pal = &s.active.colors;
    const words = s.words;
    pal.canvas(window);

    // What the screen says below its fields decides how much room is left.
    var below: std.ArrayList(Note) = .empty;
    for (try s.notes(a)) |note| {
        var it: Lines = .{ .text = note.text, .cols = window.width -| 4 };
        while (it.next()) |line| try below.append(a, .{ .text = line, .fg = note.fg });
    }
    const rows: []const Model = if (s.step == .model and !s.typing) try s.matches(a) else &.{};
    const fixed: usize = 2 + below.items.len + switch (s.step) { // the steps and the hints
        .look => 5,
        .service => 1 + std.enums.values(Service).len,
        .key => 3 + 3 * @as(usize, @intFromBool(s.service.asksUrl())),
        .model => 2 + @as(usize, @intFromBool(s.typing)),
    };
    if (s.step == .model and !s.typing) {
        s.list.page = std.math.clamp(window.height -| fixed, 1, 10);
        const at = s.selected orelse 0;
        s.list.fit(rows.len, at, at + 1);
    }
    // The row under a list: the filter, or how much is left out.
    const more = rows.len > s.list.page;
    const tail = s.input.len != 0 or more;
    var need = fixed + @min(rows.len, s.list.page);
    if (s.step == .model and !s.typing and !tail) need -= 1;
    const preview = s.step == .look and window.height >= need + preview_rows;
    if (preview) need += preview_rows;
    const head = window.width >= 40 and window.height >= need + theme.chick_rows;
    if (head) need += theme.chick_rows;

    // A window too short for the rest scrolls to the focused row, or to a message about it.
    const focus: usize = switch (s.step) {
        .look => 3 + (s.look orelse 0),
        .service => 3 + @as(usize, @backingInt(s.service)),
        .key => if (s.service.asksUrl() and !s.in_url) 7 else 4,
        .model => if (s.typing) 4 else 3 + (s.selected orelse 0) - s.list.top,
    };
    const message = s.trouble != null or s.ask != null or s.work != null;
    const hidden = (if (message) need - 1 else focus) -| window.height;
    const w = window.child(.{ .y_off = -@as(i17, @intCast(hidden)) });
    var p: Page = .{ .a = a, .w = w, .pal = pal, .spare = @intCast(window.height -| need) };

    if (head) {
        p.gap();
        for (0..theme.chick_rows) |i| {
            theme.chick(pal, theme.strip(w, chick_x, 8), p.y, i);
            switch (i) {
                0 => _ = p.write(pal.write(w, p.y, text_x, words.welcome, .{ .fg = pal.text, .bold = true }), try a.print(" {s}", .{s.opts.version}), pal.muted),
                1 => _ = p.write(text_x, words.intro, pal.subtle),
                else => _ = p.write(text_x, words.again, pal.muted),
            }
            p.y += 1;
        }
    }
    p.gap();
    var x: u16 = 2;
    for (words.steps, 0..) |name, i| {
        const at = @backingInt(s.step);
        if (i != 0) x = p.write(x, " " ++ kit.glyph.rule ++ kit.glyph.rule ++ " ", pal.muted);
        const icon, const colour = if (i < at) .{ kit.glyph.ok, pal.success } else if (i == at) .{ kit.glyph.call, pal.warning } else .{ kit.glyph.queued, pal.muted };
        x = p.write(p.write(x, icon, colour), " ", pal.muted);
        x = pal.write(w, p.y, x, name, .{ .fg = if (i < at) pal.subtle else if (i == at) pal.text else pal.muted, .bold = i == at });
    }
    p.y += 1;
    p.gap();

    switch (s.step) {
        .look => try s.drawLook(&p, preview),
        .service => {
            _ = p.write(2, words.service, pal.text);
            p.y += 1;
            p.gap();
            for (words.services, words.about, 0..) |name, about, i| p.row(i == @backingInt(s.service), name, 24, about);
        },
        .key => {
            if (s.service.asksUrl()) {
                const shown = s.url.visible(w.width -| 8);
                p.field(words.url, s.in_url, shown, theme.width(s.url.text()[s.url.len - shown.len .. s.url.cursor]));
            }
            // Always the same dots: their number says nothing about the key.
            const dots = if (s.set == .ascii) "********************" else "••••••••••••••••••••";
            const typed = s.key.line.len != 0;
            p.field(words.key, !s.in_url, if (typed) dots else "", if (typed) 20 else 0);
        },
        .model => if (s.typing) {
            const shown = s.input.visible(w.width -| 8);
            p.field(words.model, true, shown, theme.width(s.input.text()[s.input.len - shown.len .. s.input.cursor]));
        } else {
            const found = s.found.?;
            var end = p.write(p.write(2, kit.glyph.ok, pal.success), " ", pal.muted);
            end = p.write(end, try substitute(a, words.connected, found.host), pal.text);
            _ = p.write(p.write(end, kit.glyph.sep, pal.muted), try substitute(a, words.models[@intFromBool(found.models.len != 1)], try a.print("{d}", .{found.models.len})), pal.muted);
            p.y += 1;
            p.gap();
            const last = @min(rows.len, s.list.top + s.list.page);
            const typed = s.filter().typed;
            for (rows[s.list.top..last], s.list.top..) |row, i| p.row(i == s.selected, if (i < typed) try substitute(a, words.use, row.id) else row.id, w.width, "");
            var at: u16 = 4;
            if (s.input.len != 0) {
                at = p.write(at, kit.glyph.search ++ " ", pal.muted);
                w.showCursor(@min(at + theme.width(s.input.text()[0..s.input.cursor]), w.width -| 1), p.y);
                at = p.write(at, s.input.text(), pal.text);
                at = p.write(at, kit.glyph.sep, pal.muted);
                const found_rows = rows.len - typed;
                _ = p.write(at, if (found_rows == 0) words.no_match else try substitute(a, words.models[@intFromBool(found_rows != 1)], try a.print("{d}", .{found_rows})), pal.muted);
            } else if (more) _ = p.write(at, try substitute(a, words.more, try a.print("{d}", .{rows.len - s.list.page})), pal.muted);
            if (tail) p.y += 1;
        },
    }
    if (s.step == .model and below.items.len != 0) p.gap();
    for (below.items) |line| {
        _ = p.write(2, line.text, line.fg);
        p.y += 1;
    }
    p.gap();
    p.hints(try s.keys(a));
    s.seen = if (below.items.len <= window.height) s.ask else null;
}

fn drawLook(s: *const Setup, p: *Page, preview: bool) !void {
    const pal = p.pal;
    const words = s.words;
    _ = p.write(2, words.look, pal.text);
    p.y += 1;
    p.gap();
    for (words.looks, 0..) |name, i| p.row(s.look == i, name, 14, if (i == 0) words.follows[@intFromBool(s.background == .light)] else "");
    p.gap();
    _ = p.write(4, words.symbols, pal.text);
    var x = p.write(14, kit.glyph.previous ++ " ", pal.muted);
    x = pal.write(p.w, p.y, x, words.sets[@backingInt(s.set)], .{ .fg = pal.text, .bold = true });
    x = p.write(x, " " ++ kit.glyph.newest, pal.muted) + 2;
    for ([_]struct { Text, v.Color }{
        .{ kit.glyph.still, pal.warning }, .{ kit.glyph.served, pal.warning }, .{ kit.glyph.ok, pal.success },
        .{ kit.glyph.call, pal.text },     .{ kit.glyph.select, pal.accent },
    }) |sample| x = p.write(x + 1, sample[0], sample[1]);
    p.y += 1;
    if (!preview) return;
    p.gap();
    p.top(words.preview, false);
    var box = p.inside(false);
    _ = pal.write(box, 0, pal.write(box, 0, 0, kit.glyph.prompt ++ " ", .{ .fg = pal.focus }), words.prompt, .{ .fg = pal.text });
    box = p.inside(false);
    x = pal.write(box, 0, pal.write(box, 0, 0, kit.glyph.call ++ " ", .{ .fg = pal.text }), "Bash", .{ .fg = pal.text, .bold = true });
    _ = pal.write(box, 0, x, "(zig build test)", .{ .fg = pal.tool_cmd });
    box = p.inside(false);
    x = pal.write(box, 0, pal.write(box, 0, 2, kit.glyph.elbow ++ " ", .{ .fg = pal.muted }), kit.glyph.ok ++ " ", .{ .fg = pal.success });
    _ = pal.write(box, 0, x, words.passed, .{ .fg = pal.subtle });
    for ([_]struct { Text, Text, v.Color, v.Color }{
        .{ "- ", "timeout = 10;", pal.@"error", pal.diff_del_bg },
        .{ "+ ", "timeout = 30;", pal.success, pal.diff_add_bg },
    }) |line| {
        box = p.inside(false);
        pal.bar(box, 0, line[3]);
        _ = pal.write(box, 0, pal.write(box, 0, 2, line[0], .{ .fg = line[2], .bg = line[3] }), line[1], .{ .fg = pal.text, .bg = line[3] });
    }
    box = p.inside(false);
    const turn = &i18n.of(s.opts.language).turn;
    const simmered = try substitute(p.a, turn.past[2], try duration(p.a, 20_000, turn));
    _ = pal.write(box, 0, pal.write(box, 0, 0, kit.glyph.served ++ " ", .{ .fg = pal.warning }), simmered, .{ .fg = pal.muted });
    p.bottom(false);
}

const Note = struct { text: Text, fg: v.Color };

/// The lines under a screen's fields.
fn notes(s: *Setup, a: A) ![]const Note {
    const pal = &s.active.colors;
    const words = s.words;
    var out: std.ArrayList(Note) = .empty;
    if (s.trouble) |t| {
        const detail = if (t.refusal) |r| try r.text(a, &i18n.of(s.opts.language).config.refusal) else t.detail;
        const text = if (t.why == .unusable and t.refusal != null) "N" else switch (t.why) {
            inline else => |why| @field(words.trouble, @tagName(why)),
        };
        try out.append(a, .{ .text = try a.print(kit.glyph.warn ++ " {s}", .{if (detail.len == 0) text else try substitute(a, text, detail)}), .fg = pal.@"error" });
    } else if (s.step == .key) {
        if (s.work != null) {
            try out.append(a, .{ .text = try a.print(kit.glyph.still ++ " {s}", .{if (s.stopping) words.stopping else words.connecting}), .fg = pal.warning });
        } else if (s.ask) |ask| {
            const text = if (ask == .http) words.http else try substitute(a, words.replace, s.offer().record.?);
            try out.append(a, .{ .text = try a.print(kit.glyph.warn ++ " {s}", .{text}), .fg = pal.warning });
        } else {
            const to = s.hooks.destination(s.hooks.ctx, a, s.service, s.url.text());
            const from = if (to) |t| s.source(t) else null;
            if (from) |key| switch (key) {
                .environment => try out.append(a, .{ .text = try substitute(a, words.variable, s.offer().variable), .fg = pal.muted }),
                .saved => try out.append(a, .{ .text = words.saved, .fg = pal.muted }),
                .typed => {},
            };
            const mine = from == null or from.? == .typed;
            if (to) |t| try out.append(a, .{ .text = try substitute(a, if (mine) words.stored else words.sent, t.url), .fg = pal.muted });
        }
    }
    if (s.step == .model and s.trouble == null) {
        const draft = try s.chosen(a);
        const after = s.hooks.review(s.hooks.ctx, a, &draft);
        if (after.drops.len != 0) try out.append(a, .{ .text = try substitute(a, words.drops, after.drops), .fg = pal.warning });
        if (after.exposed.len != 0) try out.append(a, .{ .text = try substitute(a, words.exposed, after.exposed), .fg = pal.warning });
    }
    return out.items;
}

fn keys(s: *const Setup, a: A) ![]const Text {
    const k = &s.words.keys;
    if (s.trouble) |t| if (t.final()) return a.dupe(Text, &.{k.quit});
    if (s.work != null) return a.dupe(Text, if (s.stopping) &.{} else &.{k.cancel});
    return a.dupe(Text, switch (s.step) {
        .look => &.{ k.look, k.symbols, k.next, k.quit },
        .service => &.{ k.choose, k.next, k.back },
        .key => if (s.ask != null) &.{ k.confirm, k.cancel } else if (s.trouble != null and s.trouble.?.skippable()) &.{ k.retry, k.skip, k.back } else if (s.service.asksUrl()) &.{ k.connect, k.field, k.back } else &.{ k.connect, k.back },
        .model => &.{ if (s.opts.first) k.start else k.save, k.back },
    });
}
