const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const Map = std.process.Environ.Map;
const mem = std.mem;

pub const marker = "\x00HANU_END\x00";

fn hook(k: []const u8) bool {
    return mem.eql(u8, k, "BASH_ENV") or mem.eql(u8, k, "ENV") or mem.eql(u8, k, "SHELLOPTS") or mem.eql(u8, k, "BASHOPTS") or mem.startsWith(u8, k, "BASH_FUNC_");
}

fn stable(k: []const u8) bool {
    if (hook(k)) return false;
    for ([_][]const u8{ "HANU_", "HC_", "REX_", "__h_" }) |pre| if (mem.startsWith(u8, k, pre)) return false;
    for ([_][]const u8{ "_", "SHLVL", "PWD", "OLDPWD", "PPID", "BASHPID", "EUID", "UID" }) |name| if (mem.eql(u8, k, name)) return false;
    return true;
}

// Pinentry opens the terminal that GPG_TTY names. Bash has none (child.zig).
fn dropped(k: []const u8, private: []const []const u8) bool {
    return mem.eql(u8, k, "GPG_TTY") or m.reservedEnv(k, private);
}

// Ignore terminal and connection changes for notices, not for shell overrides.
fn fingerprinted(k: []const u8) bool {
    if (!stable(k) or mem.startsWith(u8, k, "MOSH_")) return false;
    for ([_][]const u8{
        "TMUX",
        "TMUX_PANE",
        "STY",
        "WINDOW",
        "ZELLIJ",
        "ZELLIJ_SESSION_NAME",
        "ZELLIJ_PANE_ID",
        "WEZTERM_PANE",
        "WEZTERM_EXECUTABLE",
        "KITTY_WINDOW_ID",
        "KITTY_PID",
        "KITTY_LISTEN_ON",
        "ALACRITTY_WINDOW_ID",
        "ALACRITTY_SOCKET",
        "WINDOWID",
        "TERM",
        "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID",
        "ITERM_SESSION_ID",
        "LC_TERMINAL",
        "LC_TERMINAL_VERSION",
        "COLORTERM",
        "VTE_VERSION",
        "GNOME_TERMINAL_SCREEN",
        "GNOME_TERMINAL_SERVICE",
        "KONSOLE_DBUS_SESSION",
        "KONSOLE_DBUS_WINDOW",
        "COLUMNS",
        "LINES",
        "SSH_CLIENT",
        "SSH_CONNECTION",
        "SSH_TTY",
        "SSH_AUTH_SOCK",
        "GPG_TTY",
        "XDG_SESSION_ID",
        "XDG_VTNR",
        "DISPLAY",
        "WAYLAND_DISPLAY",
    }) |name| if (mem.eql(u8, k, name)) return false;
    return true;
}

fn byKey(_: void, l: m.EnvEntry, r: m.EnvEntry) bool {
    return mem.lessThan(u8, l.key, r.key);
}

/// The stable launch environment is compared on resume without persisting its values.
pub fn fingerprint(a: A, base: *const Map) !m.BlobHash {
    var rows: std.ArrayList(m.EnvEntry) = .empty;
    defer rows.deinit(a);
    var it = base.iterator();
    while (it.next()) |e| {
        if (fingerprinted(e.key_ptr.*)) try rows.append(a, .{ .key = e.key_ptr.*, .value = e.value_ptr.* });
    }
    mem.sort(m.EnvEntry, rows.items, {}, byKey);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (rows.items) |r| {
        hash.update(r.key);
        hash.update("\x00");
        hash.update(r.value.?);
        hash.update("\x00");
    }
    return .{ .digest = hash.finalResult() };
}

fn set(map: *Map, e: m.EnvEntry) !void {
    if (e.key.len == 0 or mem.findAny(u8, e.key, "=\x00") != null) return error.InvalidEnvironment;
    if (e.value) |v| {
        if (mem.findScalar(u8, v, 0) != null) return error.InvalidEnvironment;
        try map.put(e.key, v);
    } else _ = map.swapRemove(e.key);
}

pub fn baseEnvironment(a: A, base: *const Map, private: []const []const u8) !Map {
    var env = Map.init(a);
    errdefer env.deinit();
    var it = base.iterator();
    while (it.next()) |e| {
        if (!m.reservedEnv(e.key_ptr.*, private)) try env.put(e.key_ptr.*, e.value_ptr.*);
    }
    return env;
}

pub fn environment(a: A, base: *const Map, shell: m.ShellSnapshot, private: []const []const u8, host: []const m.EnvEntry, worker: []const m.EnvEntry) !Map {
    var env = try baseEnvironment(a, base, private);
    errdefer env.deinit();
    var it = base.iterator();
    while (it.next()) |e| {
        if (hook(e.key_ptr.*) or dropped(e.key_ptr.*, private)) _ = env.swapRemove(e.key_ptr.*);
    }
    if (shell.env_delta.len > 512) return error.DeltaTooLarge;
    var size: usize = 0;
    for (shell.env_delta) |e| {
        size += e.key.len + (if (e.value) |v| v.len else 0) + 2;
        if (size > 65536) return error.DeltaTooLarge;
        // A prior shell may have exported a now-private name, or an older Hanu GPG_TTY.
        if (dropped(e.key, private)) continue;
        if (!stable(e.key)) return error.ReservedEnvironmentKey;
        try set(&env, e);
    }
    for ([_][]const m.EnvEntry{ host, worker }) |entries| for (entries) |e| {
        if (!mem.startsWith(u8, e.key, "HANU_")) return error.InvalidHostKey;
        try set(&env, e);
    };
    return env;
}

/// Not first and not last, so `${PATH#*:}` and `${PATH%:*}` cut an entry of the user's.
pub fn addFolder(a: A, path: []const u8, dir: []const u8) ![]const u8 {
    const at = mem.findScalarLast(u8, path, ':') orelse path.len;
    return mem.concat(a, u8, &.{ path[0..at], ":", dir, path[at..] });
}

fn withoutFolder(a: A, path: []const u8, dir: []const u8) ![]const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var entries = mem.splitScalar(u8, path, ':');
    while (entries.next()) |e| if (!mem.eql(u8, e, dir)) try kept.append(a, e);
    return mem.join(a, ":", kept.items);
}

fn retained(key: []const u8, private_env: []const []const u8) bool {
    return stable(key) and !dropped(key, private_env);
}

/// Capture format: physical pwd including its one output LF, NUL, env -0, a distinct trailer.
/// Return slices owned by the result arena, not by the capture file or base map.
/// `link_dir` is the session's own folder for the `hanu` link. PATH is stored without it.
pub fn parse(a: A, base: *const Map, private_env: []const []const u8, link_dir: ?[]const u8, bytes: []const u8) !m.ShellSnapshot {
    const body = mem.cutSuffix(u8, bytes, marker) orelse return error.IncompleteCapture;
    var fields = mem.splitScalar(u8, body, 0);
    const cwd = mem.cutSuffix(u8, fields.next() orelse return error.InvalidCapture, "\n") orelse return error.InvalidCapture;
    if (!std.Io.Dir.path.isAbsolute(cwd) or fields.rest().len == 0 or !mem.endsWith(u8, body, "\x00")) return error.InvalidCapture;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var seen = std.StringHashMap(void).init(tmp);
    var diff: std.ArrayList(m.EnvEntry) = .empty;
    var size: usize = 0;
    while (fields.next()) |f| {
        if (f.len == 0 and fields.index == null) break;
        const kv = mem.cutScalar(u8, f, '=') orelse return error.InvalidCapture;
        if (kv[0].len == 0) return error.InvalidCapture;
        if (!retained(kv[0], private_env)) continue;
        if ((try seen.getOrPut(kv[0])).found_existing) return error.InvalidCapture;
        const value = if (link_dir != null and mem.eql(u8, kv[0], "PATH")) try withoutFolder(tmp, kv[1], link_dir.?) else kv[1];
        if (base.get(kv[0])) |old| {
            if (mem.eql(u8, old, value)) continue;
        }
        try addDelta(tmp, &diff, &size, .{ .key = kv[0], .value = value });
    }
    var it = base.iterator();
    while (it.next()) |e| {
        if (retained(e.key_ptr.*, private_env) and !seen.contains(e.key_ptr.*)) try addDelta(tmp, &diff, &size, .{ .key = e.key_ptr.*, .value = null });
    }
    mem.sort(m.EnvEntry, diff.items, {}, byKey);
    const result = try a.alloc(m.EnvEntry, diff.items.len);
    for (result, diff.items) |*out, e| out.* = .{ .key = try a.dupe(u8, e.key), .value = if (e.value) |v| try a.dupe(u8, v) else null };
    return .{ .cwd = try a.dupe(u8, cwd), .env_delta = result };
}

fn addDelta(a: A, list: *std.ArrayList(m.EnvEntry), size: *usize, e: m.EnvEntry) !void {
    size.* += e.key.len + (if (e.value) |v| v.len else 0) + 2;
    if (list.items.len >= 512 or size.* > 65536) return error.DeltaTooLarge;
    try list.append(a, e);
}
