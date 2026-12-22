//! Buffer startup warnings until the first TUI frame or an early exit.
const std = @import("std");

/// Before the TUI starts, a log line would land above its header, and while
/// it runs one would paint over it, so an interactive run holds them: the TUI
/// shows the ones logged until its first frame, the rest reach stderr at exit.
pub var held: Held = .{};

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    tagged(.text, level, scope, format, args);
}

pub fn apiUnconfirmed() void {
    tagged(.api_unconfirmed, .warn, .default, "API unconfirmed; assuming Responses", .{});
}

fn tagged(kind: Held.Kind, comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    {
        var none: [0]u8 = .{};
        _ = std.debug.lockStderr(&none);
        defer std.debug.unlockStderr();
        if (held.keep(kind, level, scope, format, args)) return;
    }
    std.log.defaultLog(level, scope, format, args);
}

/// The held lines, for the TUI to show; holding goes on.
pub fn takeLog(a: std.mem.Allocator) error{OutOfMemory}![]const @import("tui").Notice {
    var none: [0]u8 = .{};
    _ = std.debug.lockStderr(&none);
    defer std.debug.unlockStderr();
    return held.take(@import("tui").Notice, a);
}

/// Write the held lines to stderr and stop holding: anything logged after
/// this, such as the error `main` returns, goes straight to stderr.
pub fn flushLog() void {
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    held.flush(&stderr.file_writer.interface);
}

/// Up to 16 log lines of up to 4224 bytes each, worded as std.log words them
/// without colour, and a count of the rest.
pub const Held = struct {
    on: bool = false,
    lines: [16]Line = undefined,
    len: usize = 0,
    dropped: usize = 0,

    pub const line_limit = 4096 + 128; // A complete HTTP destination plus the warning.
    const Kind = enum { text, api_unconfirmed };
    const Line = struct { kind: Kind, level: std.log.Level, text: [line_limit]u8, len: usize };

    /// Keep one line; false when not holding.
    pub fn keep(h: *Held, kind: Kind, comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) bool {
        if (!h.on) return false;
        if (h.len == h.lines.len) {
            h.dropped += 1;
            return true;
        }
        const line = &h.lines[h.len];
        var w: std.Io.Writer = .fixed(&line.text);
        std.log.defaultLogFileTerminal(level, scope, format, args, .{ .writer = &w, .mode = .no_color }) catch {};
        line.kind = kind;
        line.level = level;
        line.len = if (std.mem.endsWith(u8, w.buffered(), "\n")) w.end - 1 else w.end;
        h.len += 1;
        return true;
    }

    /// The kept lines as `T{ .kind, .level, .text }`, then the dropped count, and
    /// empty the store.
    pub fn take(h: *Held, comptime T: type, a: std.mem.Allocator) error{OutOfMemory}![]T {
        const lines = try a.alloc(T, h.len + @intFromBool(h.dropped != 0));
        for (h.lines[0..h.len], lines[0..h.len]) |*line, *out| out.* = .{ .kind = switch (line.kind) {
            inline else => |k| @field(@FieldType(T, "kind"), @tagName(k)),
        }, .level = line.level, .text = try a.dupe(u8, line.text[0..line.len]) };
        var buf: [64]u8 = undefined;
        if (h.dropped != 0) lines[h.len] = .{ .level = .warn, .text = try a.dupe(u8, h.droppedLine(&buf)) };
        h.len = 0;
        h.dropped = 0;
        return lines;
    }

    /// Write the kept lines in order and stop holding.
    pub fn flush(h: *Held, w: *std.Io.Writer) void {
        h.on = false;
        for (h.lines[0..h.len]) |*line| w.print("{s}\n", .{line.text[0..line.len]}) catch {};
        var buf: [64]u8 = undefined;
        if (h.dropped != 0) w.print("{s}\n", .{h.droppedLine(&buf)}) catch {};
        h.len = 0;
        h.dropped = 0;
    }

    fn droppedLine(h: *const Held, buf: *[64]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        std.log.defaultLogFileTerminal(.warn, .default, "{d} more log {s} dropped", .{ h.dropped, if (h.dropped == 1) "line" else "lines" }, .{ .writer = &w, .mode = .no_color }) catch {};
        return std.mem.trimEnd(u8, w.buffered(), "\n");
    }
};
