//! The notification that a turn has ended or needs the user, for one who is
//! not looking at the terminal. A status query never repeats it.

const std = @import("std");
const m = @import("hanu_model");
const proto = @import("term_proto");
const i18n = @import("i18n.zig");
const turn_status = @import("turn_status.zig");
const A = std.mem.Allocator;
const Env = std.process.Environ.Map;

/// How long a turn must take. With the focus unknown, also how long without a key counts as away.
pub const min_ms = 10_000;

const Alert = @This();

what: enum { done, failed, blocked },
/// How long the turn took, with the turns that steering or background results
/// started right after it. Null if it was blocked before its first request.
ms: ?u64,

const Channel = enum { bell, osc9 };

/// Whether the terminal shows OSC 9 is only known by its name. tmux shows none
/// but marks the window of a bell; Sumie shows them only on Wayland.
pub fn channel(mode: m.Notify, env: *const Env, tmux: bool, macos: bool) ?Channel {
    if (mode == .off) return null;
    if (mode == .bell or tmux) return .bell;
    for ([_][]const u8{ "TERM_PROGRAM", "TERM" }) |key| {
        const name = env.get(key) orelse continue;
        for ([_][]const u8{ "ghostty", "kitty", "iterm", "wezterm", "sumie" }) |known| {
            if (std.ascii.findIgnoreCase(name, known) == null) continue;
            return if (macos and std.mem.eql(u8, known, "sumie")) .bell else .osc9;
        }
    }
    return .bell;
}

/// Without a focus report, a user who pressed no key for a while is away.
pub fn away(focused: ?bool, idle_ms: i64) bool {
    return !(focused orelse (idle_ms < min_ms));
}

/// What to write for `alert`, or null for nothing. Without the answer, a
/// command or the error: a lock screen may show it.
pub fn record(alert: Alert, a: A, how: ?Channel, lang: m.Language, dir: []const u8) !?[]const u8 {
    if (alert.ms) |ms| if (ms < min_ms) return null;
    switch (how orelse return null) {
        .bell => return "\x07",
        .osc9 => {},
    }
    const words = i18n.of(lang);
    const took = try turn_status.duration(a, alert.ms orelse 0, &words.turn);
    const body = switch (alert.what) {
        inline .done, .failed => |tag| try turn_status.substitute(a, @field(words.alert, @tagName(tag)), took),
        .blocked => words.alert.blocked,
    };
    const name = std.Io.Dir.path.basename(dir);
    return try proto.notification(a, if (name.len == 0) dir else name, body);
}

/// On the TTY, after steering and background results had their chance to start
/// the next turn: tell the user about the one that ended.
pub fn send(s: anytype) !void {
    if (!s.held or s.worker != null) return;
    try s.view.mutex.lock(s.io);
    defer s.view.mutex.unlock(s.io);
    const alert = s.view.alert orelse return;
    s.view.alert = null;
    if (!away(s.focused, s.view.now() - s.last_key)) return;
    var arena = std.heap.ArenaAllocator.init(s.a);
    defer arena.deinit();
    const how = channel(s.alerts, s.engine.base, s.view.tmux, @import("builtin").os.tag == .macos);
    const w = s.tty.writer();
    try w.writeAll(try alert.record(arena.allocator(), how, s.view.lang, s.launch_dir) orelse return);
    try w.flush();
}
