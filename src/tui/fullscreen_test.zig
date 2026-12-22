//! Fullscreen chat driven by terminal bytes: groups, selection, find and hints.

const std = @import("std");
const v = @import("vaxis");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const App = @import("app.zig");
const Frame = @import("frame.zig").Frame(App);
const Hit = @import("hit.zig");
const projection = @import("projection.zig");
const theme = @import("theme.zig");
const t = std.testing;

const rows = 24;
const cols = 80;

/// One app on a grid of 24 rows and 80 columns. Never move it: the app borrows its fields.
const Chat = struct {
    arena: std.heap.ArenaAllocator,
    tty: v.Tty,
    saved: std.Io.Writer,
    vx: v.Vaxis,
    hits: Hit = .{},
    app: App,

    /// The clock. Only `click` moves it, past the guard on quick presses.
    threadlocal var ms: i64 = 0;

    fn init(c: *Chat) !void {
        c.arena = .init(t.allocator);
        const a = c.arena.allocator();
        const clock = try a.create(std.Io.VTable);
        clock.* = t.io.vtable.*;
        clock.now = struct {
            fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
                return .fromNanoseconds(ms * std.time.ns_per_ms);
            }
        }.now;
        c.tty = try v.Tty.init(t.io, &.{});
        c.saved = c.tty.writer().*;
        c.tty.writer().* = .fixed(try a.alloc(u8, 1024 * 1024));
        const env = try a.create(std.process.Environ.Map);
        env.* = .init(a);
        c.vx = try v.init(t.io, t.allocator, env, .{});
        c.hits = .{};
        c.app = .{
            .a = t.allocator,
            .io = t.io,
            .engine = undefined,
            .view = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low", .ui = .{ .fullscreen = true } },
            .skills = &.{},
            .wake_fds = .{ -1, -1 },
            .terminal = &c.vx,
            .tty = &c.tty,
            .hits = &c.hits,
            .region = .{ .a = t.allocator },
        };
        c.app.io.vtable = clock;
        c.app.view.io.vtable = clock;
    }

    fn deinit(c: *Chat) void {
        c.app.closeOverlay();
        c.app.editor.deinit(t.allocator);
        c.app.view.deinit();
        c.app.region.deinit();
        c.vx.deinit(t.allocator, c.tty.writer());
        c.tty.writer().* = c.saved;
        c.tty.deinit();
        c.arena.deinit();
    }

    fn update(c: *Chat, report: rt.Report) !void {
        try projection.update(&c.app.view, report);
    }

    fn bash(c: *Chat, id: []const u8, cmd: []const u8, out: []const u8) !void {
        try c.update(.{ .tool_call = .{ .call_id = id, .args = .{ .command = cmd } } });
        try c.update(.{ .tool_started = id });
        try c.update(.{ .tool_summary = .{ .id = id, .output = out, .code = 0, .failed = false, .bytes = out.len, .ms = 5 } });
    }

    fn paint(c: *Chat) !void {
        c.tty.writer().end = 0;
        try Frame.paint(&c.app, c.arena.allocator(), c.tty.writer(), rows, cols, null);
    }

    fn send(c: *Chat, bytes: []const u8) !void {
        try c.app.decoder.feed(&c.app, bytes);
        try c.paint();
    }

    fn line(c: *Chat, y: u16) ![]const u8 {
        const w = c.vx.window();
        var out: std.ArrayList(u8) = .empty;
        var x: u16 = 0;
        while (x < w.width) {
            const cell = w.readCell(x, y).?;
            try out.appendSlice(c.arena.allocator(), if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
            x += @max(1, cell.char.width);
        }
        return std.mem.trimEnd(u8, out.items, " ");
    }

    /// Where `text` was painted, topmost first.
    fn find(c: *Chat, text: []const u8) ?struct { x: u16, y: u16 } {
        for (0..rows) |y| {
            const s = c.line(@intCast(y)) catch return null;
            const i = std.mem.find(u8, s, text) orelse continue;
            return .{ .x = theme.width(s[0..i]), .y = @intCast(y) };
        }
        return null;
    }

    fn mouse(c: *Chat, button: u8, x: u16, y: u16, up: bool) !void {
        try c.send(try std.fmt.allocPrint(c.arena.allocator(), "\x1b[<{d};{d};{d}{c}", .{ button, x + 1, y + 1, @as(u8, if (up) 'm' else 'M') }));
    }

    fn click(c: *Chat, text: []const u8) !void {
        const at = c.find(text) orelse {
            for (0..rows) |y| std.debug.print("|{s}\n", .{try c.line(@intCast(y))});
            return error.NotPainted;
        };
        ms += 500;
        try c.mouse(0, at.x, at.y, false);
        try c.mouse(0, at.x, at.y, true);
    }

    fn twoGroups(c: *Chat) !void {
        try c.update(.{ .user = "request" });
        try c.bash("a", "echo one", "one\n");
        try c.bash("b", "echo two", "two\n");
        try c.update(.{ .answer = "Between the groups." });
        try c.bash("c", "echo three", "three\n");
        try c.bash("d", "echo four", "four\n");
        try c.update(.{ .answer = "After the groups." });
        try c.paint();
    }
};

test "a click opens one command group in place and a second click closes it" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.twoGroups();
    const head = "Ran 2 shell commands (Ctrl+O to expand)";
    const at = c.find(head).?;
    const answer = c.find("Between the groups.").?.y;
    try c.click(head);
    try t.expectEqualDeep(at, c.find("Ran 2 shell commands (Ctrl+O to collapse)").?);
    try t.expectEqualStrings("  ● Bash(echo one)", try c.line(at.y + 1));
    try t.expectEqualStrings("    ⎿  one", try c.line(at.y + 2));
    try t.expectEqualStrings("", try c.line(at.y + 3));
    try t.expectEqualStrings("  ● Bash(echo two)", try c.line(at.y + 4));
    try t.expect(c.find("three") == null);
    try t.expect(c.app.overlay == null);
    try c.click("Ran 2 shell commands (Ctrl+O to collapse)");
    try t.expectEqualDeep(at, c.find(head).?);
    try t.expectEqual(answer, c.find("Between the groups.").?.y);
    try t.expect(c.find("echo one") == null);
    try t.expect(c.app.view.ui.chat.anchor == null);
}

test "Ctrl+O toggles the latest visible group, then the one it opened" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.send("\x0f"); // no group: nothing to do
    try t.expect(c.app.overlay == null);
    try c.twoGroups();
    try c.send("\x0f");
    try t.expect(c.find("Bash(echo three)") != null and c.find("Bash(echo one)") == null);
    try c.send("\x0f");
    try t.expect(c.find("Bash(echo three)") == null);
    // A click moves the focus.
    try c.click("Ran 2 shell commands");
    try t.expect(c.find("Bash(echo one)") != null);
    try c.send("\x0f");
    try t.expect(c.find("Bash(echo one)") == null and c.find("Bash(echo three)") == null);
    try t.expect(c.app.overlay == null);
    // A click leaves a history search as it is.
    try c.app.editor.remember(t.allocator, "earlier");
    try c.send("\x12");
    try c.click("Ran 2 shell commands");
    try t.expect(c.find("Bash(echo one)") != null);
    try t.expect(c.app.editor.search != null and c.app.editor.bytes.items.len == 0);
}

test "an open group keeps its header row while output arrives and closes from inside it" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var long: std.ArrayList(u8) = .empty;
    for (0..40) |n| try long.print(c.arena.allocator(), "out {d}\n", .{n});
    try c.update(.{ .status = .{ .working = .{} } });
    try c.update(.{ .user = "request" });
    try c.bash("a", "seq 40", long.items);
    try c.update(.{ .tool_call = .{ .call_id = "b", .args = .{ .command = "sleep 9" } } });
    try c.update(.{ .tool_started = "b" });
    try c.paint();
    const y = c.find("Running 2 shell commands").?.y;
    try c.click("Running 2 shell commands");
    try t.expectEqual(y, c.find("Running 2 shell commands… (Ctrl+O to collapse)").?.y);
    try c.update(.{ .tool_preview = .{ .id = "b", .text = "tick\n", .total = 5 } });
    try c.paint();
    try t.expectEqual(y, c.find("Running 2 shell commands").?.y);
    // Scrolled into the output, the header is above the viewport.
    for (0..5) |_| try c.send("\x1b[<65;5;5M");
    try t.expect(c.find("Running 2 shell commands") == null);
    try c.send("\x0f");
    try t.expect(c.find("Running 2 shell commands… (Ctrl+O to expand)") != null);
    try t.expect(c.find("out 1") == null);
    try t.expect(c.app.view.ui.chat.anchor == null);
}

test "a group of one stays open after its turn moves on" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.update(.{ .status = .{ .working = .{} } });
    try c.update(.{ .user = "request" });
    try c.bash("a", "seq 8", "1\n2\n3\n4\n5\n6\n7\n8\n");
    try c.paint();
    try c.click("Running 1 shell command");
    try c.update(.{ .answer = "Done." });
    try c.paint();
    try t.expect(c.find("Ran 1 shell command (Ctrl+O to collapse)") != null);
    try t.expect(c.find("       8") != null);
    try c.send("\x0f");
    try t.expect(c.find("● Bash(seq 8)") != null);
}

test "inline Ctrl+O still opens the transcript viewer" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    c.app.view.ui.fullscreen = false;
    try c.app.region.start(&c.vx, c.tty.writer(), rows, cols, 0);
    try c.twoGroups();
    try t.expect(c.hits.current().len == 0);
    try c.app.decoder.feed(&c.app, "\x0f");
    try t.expect(c.app.overlay != null and c.app.overlay.? == .transcript);
}
