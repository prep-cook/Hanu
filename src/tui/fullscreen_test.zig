//! Fullscreen chat driven by terminal bytes: groups, selection, find and hints.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const proto = @import("term_proto");
const App = @import("app.zig");
const Frame = @import("frame.zig").Frame(App);
const Hit = @import("hit.zig");
const projection = @import("projection.zig");
const tasks_view = @import("tasks_view.zig");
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
    width: u16,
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
        c.width = cols;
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
        try Frame.paint(&c.app, c.arena.allocator(), c.tty.writer(), rows, c.width, null);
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

    fn clickAt(c: *Chat, x: u16, y: u16) !void {
        ms += 500;
        try c.mouse(0, x, y, false);
        try c.mouse(0, x, y, true);
    }

    fn click(c: *Chat, text: []const u8) !void {
        const at = c.find(text) orelse {
            for (0..rows) |y| std.debug.print("|{s}\n", .{try c.line(@intCast(y))});
            return error.NotPainted;
        };
        try c.clickAt(at.x, at.y);
    }

    fn expire(c: *Chat) !void {
        try c.app.decoder.expire(&c.app);
        try c.paint();
    }

    fn esc(c: *Chat) !void {
        try c.send("\x1b");
        try c.expire();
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

fn copied(c: *Chat) ![]const u8 {
    const bytes = c.tty.writer().buffered();
    const start = std.mem.find(u8, bytes, "\x1b]52;c;") orelse return "";
    const text = bytes[start + 7 ..];
    const body = text[0..std.mem.findAny(u8, text, "\x07\x1b").?];
    const out = try c.arena.allocator().alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(body));
    try std.base64.standard.Decoder.decode(out, body);
    return out;
}

/// Paint like the main loop, which writes pending records first.
fn release(c: *Chat, x: u16, y: u16) ![]const u8 {
    try c.app.decoder.feed(&c.app, try std.fmt.allocPrint(c.arena.allocator(), "\x1b[<0;{d};{d}m", .{ x + 1, y + 1 }));
    c.tty.writer().end = 0;
    try c.tty.writer().writeAll(c.app.view.pending.items);
    c.app.view.pending.clearRetainingCapacity();
    const text = try copied(c);
    try c.paint();
    return text;
}

fn selected(c: *Chat, x: u16, y: u16) bool {
    return c.vx.window().readCell(x, y).?.style.bg.eql(c.app.view.palette().selection_bg);
}

fn fill(c: *Chat, n: usize) !void {
    var text: std.ArrayList(u8) = .empty;
    for (0..n) |i| try text.print(c.arena.allocator(), "row {d:0>3} word\n", .{i});
    try c.update(.{ .user = text.items });
    try c.paint();
}

test "a drag selects chat text, copies on release and leaves the rows in place" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 60);
    const at = c.find("row 050").?;
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 6, at.y + 1, false);
    try t.expectEqualStrings("row 050 word\nrow 051", try release(&c, at.x + 6, at.y + 1));
    // The notice took a row, and the selection stayed under the pointer.
    try t.expect(c.find("copied") != null);
    try t.expectEqual(at.y, c.find("row 050").?.y);
    try t.expect(selected(&c, at.x, at.y) and selected(&c, at.x + 6, at.y + 1) and !selected(&c, at.x + 7, at.y + 1));
    try t.expect(c.find("End") == null);
    // A key ends the selection, types as usual and follows the end again.
    try c.send("x");
    try t.expectEqualStrings("x", c.app.editor.bytes.items);
    try t.expect(c.app.view.ui.chat.selection.range == null);
    try t.expect(c.find("row 059") != null and c.find("copied") == null);
}

test "double and triple clicks select a word and a line, also after a notice" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 60);
    const at = c.find("050 word").?;
    for (0..2) |_| {
        try c.mouse(0, at.x, at.y, false);
        try t.expectEqualStrings("", try release(&c, at.x, at.y));
        try c.mouse(0, at.x, at.y, false);
        try t.expectEqualStrings("050", try release(&c, at.x, at.y));
        try c.mouse(0, at.x, at.y, false);
        try t.expectEqualStrings("row 050 word", try release(&c, at.x, at.y));
        // The next click is a first one again.
        Chat.ms += 500;
    }
}

test "a second click on text that replaced the first is not a double click" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.update(.{ .user = "request" });
    try c.update(.{ .status = .{ .working = .{} } });
    try c.update(.{ .text = "oldtext" });
    try c.paint();
    const at = c.find("oldtext").?;
    try c.mouse(0, at.x, at.y, false);
    try t.expectEqualStrings("", try release(&c, at.x, at.y));
    try c.update(.rollback);
    try c.update(.{ .text = "newtext" });
    try c.paint();
    try t.expectEqualDeep(at, c.find("newtext").?);
    try c.mouse(0, at.x, at.y, false);
    try t.expectEqualStrings("", try release(&c, at.x, at.y));
    try c.mouse(0, at.x, at.y, false);
    try t.expectEqualStrings("newtext", try release(&c, at.x, at.y));
}

test "a drag from a group line selects the text it reaches and never toggles" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.twoGroups();
    const at = c.find("Ran 2 shell commands").?;
    const text = c.find("Between the groups.").?;
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 1, at.y, false);
    try c.mouse(32, text.x + 6, text.y, false);
    try t.expectEqualStrings("Between", try release(&c, text.x + 6, text.y));
    try t.expect(c.find("collapse") == null);
    // Back on the pressed cell, it is still a drag.
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 1, at.y, false);
    _ = try release(&c, at.x, at.y);
    try t.expect(c.find("collapse") == null);
}

test "text in an open group copies without its indent" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.twoGroups();
    try c.click("Ran 2 shell commands");
    const from = c.find("echo one").?;
    const to = c.find("two").?;
    try c.mouse(0, from.x, from.y, false);
    try c.mouse(32, to.x + 2, c.find("⎿  two").?.y, false);
    try t.expectEqualStrings("echo one\none\necho two\ntwo", try release(&c, to.x + 2, c.find("⎿  two").?.y));
}

test "Ctrl+C keeps its meaning with chat text selected" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 5);
    try c.send("draft");
    const at = c.find("row 001").?;
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 2, at.y, false);
    try t.expectEqualStrings("row", try release(&c, at.x + 2, at.y));
    try c.send("\x03");
    try t.expectEqualStrings("", c.app.editor.bytes.items);
    try t.expect(c.app.view.ui.chat.selection.range == null and !c.app.quitting);
}

fn found(c: *Chat, text: []const u8, current: bool) !u16 {
    const at = c.find(text) orelse return error.NotPainted;
    const pal = c.app.view.palette();
    try t.expect(c.vx.window().readCell(at.x, at.y).?.style.bg.eql(if (current) pal.warning else pal.focus));
    return at.y;
}

test "Ctrl+F finds across the conversation and Esc returns to the same chat rows" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 60);
    try c.bash("a", "echo Needle", "needle in output\n");
    try c.bash("b", "echo two", "two\n");
    try c.update(.{ .answer = "A **needle** in the answer." });
    try c.send("draft");
    try c.send("\x1b[<64;5;5M\x1b[<64;5;5M");
    const before = try c.line(0);
    try c.send("\x06");
    try t.expect(c.app.overlay != null and c.app.overlay.? == .transcript);
    try t.expect(c.find("Esc cancel") != null);
    try t.expect(c.find(before) != null);
    try c.send("needle\r");
    _ = try found(&c, "Needle", true);
    try t.expect(c.find("match · /needle · n next · N prev") != null);
    try c.send("n");
    _ = try found(&c, "needle in output", true);
    try c.send("n");
    _ = try found(&c, "needle in the answer", true);
    try c.send("n"); // past the end
    _ = try found(&c, "Needle", true);
    try t.expect(c.find("wrapped · ") != null);
    try c.send("N");
    _ = try found(&c, "needle in the answer", true);
    try c.send("/row 003\r");
    _ = try found(&c, "row 003", true);
    try c.send("/absent\r");
    try t.expect(c.find("not found · /absent") != null);
    try c.send("\x1b");
    try c.app.decoder.expire(&c.app);
    try c.paint();
    try t.expect(c.app.overlay == null);
    try t.expectEqualStrings(before, try c.line(0));
    try t.expectEqualStrings("draft", c.app.editor.bytes.items);
}

test "find holds its match while output arrives and joins soft wraps" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const text: [cols - 10]u8 = @splat('x');
    try c.update(.{ .user = text ++ " split match" });
    try c.update(.{ .status = .{ .working = .{} } });
    try c.update(.{ .text = "tail\n" });
    try c.paint();
    try c.send("\x06\x1b[200~split match\x1b[201~\r");
    const y = try found(&c, "split", true);
    try t.expectEqual(y + 1, try found(&c, "match", true));
    for (0..40) |_| try c.update(.{ .text = "more\n\n" });
    try c.paint();
    try t.expectEqual(y, try found(&c, "split", true));
    // The first Esc leaves an empty prompt, and chat still follows the end.
    try c.app.decoder.feed(&c.app, "q");
    try c.send("\x06");
    try c.app.decoder.feed(&c.app, "\x1b");
    try c.app.decoder.expire(&c.app);
    try c.paint();
    try t.expect(c.app.overlay == null and c.app.view.ui.chat.anchor == null);
}

test "find keeps its match and keeps it on screen when the width changes" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (0..100) |n| try out.print(c.arena.allocator(), "{s} {d} with some words that wrap in a narrow window\n", .{ if (n == 70) "target" else "line", n });
    try c.bash("a", "echo needle and some more words before the zebra", "a needle in output\n");
    try c.bash("b", "seq 100", out.items);
    try c.update(.{ .answer = "After." });
    try c.paint();
    try c.send("\x06needle\rn");
    _ = try found(&c, "needle in output", true);
    // Too narrow for its title, the command shows again in full below it.
    c.width = 34;
    try c.paint();
    try t.expect(c.find("zebra)") == null and c.find("$ echo needle") != null);
    _ = try found(&c, "needle in output", true);
    try c.send("N");
    _ = try found(&c, "needle in output", false);
    c.width = cols;
    try c.paint();
    // A match the title loses is the same byte of the command.
    try c.send("/zebra\r");
    _ = try found(&c, "zebra)", true);
    c.width = 34;
    try c.paint();
    _ = try found(&c, "zebra", true);
    c.width = cols;
    try c.paint();
    _ = try found(&c, "zebra)", true);
    try c.send("/target\r");
    _ = try found(&c, "target", true);
    for ([_]u16{ 34, 60, cols }) |width| {
        c.width = width;
        try c.paint();
        _ = try found(&c, "target", true);
    }
}

test "find keeps the same one of several matches in one output across a resize" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const filler = "some words that wrap in a narrow window but not here\n";
    try c.bash("a", "make", "hit one\n" ++ filler ++ "hit two\n" ++ filler ++ "hit three\n");
    try c.paint();
    try c.send("\x06hit\rn");
    for ([_]u16{ cols, 34, cols }) |width| {
        c.width = width;
        try c.paint();
        _ = try found(&c, "hit one", false);
        _ = try found(&c, "hit two", true);
        _ = try found(&c, "hit three", false);
    }
}

test "find brings every row of a wrapped match into view" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const wide: [cols - 10]u8 = @splat('x');
    // The match starts on the last of the viewer's 21 rows.
    const above: [20][4]u8 = @splat("row\n".*);
    const below: [40][4]u8 = @splat("row\n".*);
    try c.update(.{ .user = try std.mem.concat(c.arena.allocator(), u8, &.{ @ptrCast(&above), &wide, " split match\n", @ptrCast(&below) }) });
    try c.paint();
    try c.send("\x1b[H\x06split match\r");
    const y = try found(&c, "split", true);
    try t.expectEqual(y + 1, try found(&c, "match", true));
}

test "hiding the thought that holds the current match drops it" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.update(.{ .user = "request" });
    try c.update(.{ .reasoning = "a needle in a thought" });
    try c.update(.{ .answer = "A needle in the answer." });
    try c.paint();
    try c.send("\x06needle\r");
    _ = try found(&c, "needle in a thought", true);
    try c.send("\x14");
    try t.expect(c.find("needle in a thought") == null and c.find("match · ") == null);
    _ = try found(&c, "needle in the answer", false);
    try c.send("n");
    _ = try found(&c, "needle in the answer", true);
    try t.expect(c.find("match · ") != null);
}

test "painting matches reads only the rows around the viewport" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const wide: [cols - 10]u8 = @splat('x');
    var text: std.ArrayList(u8) = .empty;
    for (0..2000) |_| try text.print(c.arena.allocator(), "{s} split match\n", .{wide});
    try c.update(.{ .user = text.items });
    try c.paint();
    try c.send("\x06split match\r");
    var frame = std.heap.ArenaAllocator.init(t.allocator);
    defer frame.deinit();
    try Frame.paint(&c.app, frame.allocator(), c.tty.writer(), rows, cols, null);
    try t.expect(frame.queryCapacity() < 1024 * 1024);
    // A match keeps its mark when only its second row is in view.
    for (0..2) |_| {
        if (std.mem.startsWith(u8, try c.line(2), "  match")) break;
        try c.send("\x1b[B");
    }
    try t.expect(std.mem.startsWith(u8, try c.line(2), "  match"));
    try t.expectEqual(2, try found(&c, "match", false));
}

test "a fold hint opens the cell it was pressed on, or nothing" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 30);
    const long = "1\n2\n3\n4\n5\n6\n7\n8\n9\n";
    const hint = "Ctrl+F to open transcript";
    try c.bash("a", "echo old", long);
    try c.update(.{ .answer = "After." });
    try c.paint();
    const at = c.find(hint).?;
    // The next cell is not painted yet.
    try c.mouse(0, at.x, at.y, false);
    try c.bash("b", "echo new", long);
    try c.update(.{ .answer = "After." });
    try c.app.decoder.feed(&c.app, try std.fmt.allocPrint(c.arena.allocator(), "\x1b[<0;{d};{d}m", .{ at.x + 1, at.y + 1 }));
    try c.paint();
    try t.expect(c.find("Bash(echo old)") != null and c.find("Bash(echo old)").?.y < 5);
    c.app.closeOverlay();
    try c.paint();
    // It is, with its hint in the same place.
    Chat.ms += 500;
    try c.mouse(0, at.x, at.y, false);
    try c.bash("c", "echo newer", long);
    try c.update(.{ .answer = "After." });
    try c.paint();
    try t.expectEqualStrings("Bash(echo newer)", std.mem.trimStart(u8, (try c.line(c.find("Bash(echo newer)").?.y))["● ".len..], " "));
    try c.mouse(0, at.x, at.y, true);
    try t.expect(c.app.overlay == null);
}

test "folded text outside a group names Ctrl+F, and a click opens the transcript there" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try fill(&c, 30);
    try c.bash("a", "seq 9", "1\n2\n3\n4\n5\n6\n7\n8\n9\n");
    try c.update(.{ .answer = "After." });
    try c.paint();
    try c.click("Ctrl+F to open transcript");
    try t.expect(c.app.overlay != null and c.app.overlay.? == .transcript);
    try t.expect(c.find("Bash(seq 9)") != null and c.find("     9") != null);
}

test "Ctrl+F does nothing inline, in a paste or during history search" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.app.editor.remember(t.allocator, "old");
    try c.send("\x1b[200~\x06\x1b[201~");
    try t.expect(c.app.overlay == null);
    try c.send("\x12\x06");
    try t.expect(c.app.overlay == null);
    c.app.view.ui.fullscreen = false;
    try c.app.decoder.feed(&c.app, "\x06");
    try t.expect(c.app.overlay == null);
}

test "a click in the slash popup completes the command and never runs it" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.send("/re");
    // The first row starts out selected, so a click on it must not act as Enter.
    try c.click("/rewind");
    try t.expectEqualStrings("/rewind", c.app.editor.bytes.items);
    try c.send("\x15/re");
    try c.click("/resume");
    try t.expectEqualStrings("/resume", c.app.editor.bytes.items);
    try c.click("/resume");
    try t.expectEqualStrings("/resume", c.app.editor.bytes.items);
    try t.expect(c.app.overlay == null and c.app.next == null and c.app.worker == null);
}

test "footer hints act as their keys" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.app.editor.remember(t.allocator, "earlier");
    try fill(&c, 60);
    try c.click("Ctrl+R history");
    try t.expect(c.app.editor.search != null);
    try c.click("Esc cancel");
    try t.expect(c.app.editor.search == null);
    try c.send("one");
    try c.click("Alt+Enter new line");
    try t.expectEqualStrings("one\n", c.app.editor.bytes.items);
    try c.send("\x15\x7f\x15\x1b[H");
    try t.expect(c.app.view.ui.chat.anchor != null);
    try c.click("End ↓");
    try t.expect(c.app.view.ui.chat.anchor == null);
    // The exit reminder names a key that a click must not press.
    try c.send("\x03");
    const y = c.find("Ctrl+C again").?.y;
    for (c.hits.current().entries[0..c.hits.current().len]) |e| try t.expect(e.row != y);
}

const TestEngine = struct {
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    engine: rt,

    fn init(e: *TestEngine, c: *Chat, role: m.Role) !void {
        e.tmp = t.tmpDir(.{});
        errdefer e.tmp.cleanup();
        e.env = .init(t.allocator);
        e.engine = try rt.init(t.allocator, t.io, e.tmp.dir, &e.env, "/", .{
            .interactive = true,
            .identity = .{ .role = role },
            .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
            .session_id = "test",
            .model = "m",
        }, false, .{});
        c.app.engine = &e.engine;
        c.app.view.session_dir = e.tmp.dir;
        c.app.view.can_task = e.engine.opts.canTask();
    }

    fn deinit(e: *TestEngine) void {
        e.engine.deinit();
        e.tmp.cleanup();
    }

    fn archive(e: *TestEngine, a: std.mem.Allocator, id: []const u8, data: []const u8) ![]const u8 {
        var buf: [128]u8 = undefined;
        const path = try a.dupe(u8, try m.task.archivePath(&buf, id));
        try e.tmp.dir.createDirPath(t.io, "artifacts/bg");
        try e.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        return path;
    }

    fn pop(e: *TestEngine) !rt.Command {
        const ev = e.engine.queue.popCommandMatching(t.io, .all) orelse return error.MissingCommand;
        defer ev.release(t.allocator);
        return ev.data.command;
    }
};

fn runningTask(id: []const u8, timeout_s: u32, cmd: []const u8) rt.TaskView {
    var task: rt.TaskView = .init(id, timeout_s);
    task.state = .running;
    if (cmd.len != 0) task.preview(cmd);
    return task;
}

test "command hints run their commands and a task row opens its log" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var env: TestEngine = undefined;
    try env.init(&c, .agent);
    defer env.deinit();
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    defer env.engine.clearInputs();
    try c.update(.{ .status = .{ .working = .{} } });
    var task = runningTask("bg-3-1-1", 60, "make");
    task.start_ms = c.app.view.now();
    c.app.view.role = .advisor;
    c.app.view.tasks[0] = task;
    c.app.view.steering = .{ .len = 1 };
    c.app.view.steering.items[0].id = 7;
    try c.paint();

    const Case = struct { []const u8, std.meta.Tag(rt.Command) };
    for ([_]Case{ .{ "/bg", .bg }, .{ "/context", .inspect }, .{ "Esc to interrupt", .cancel } }) |case| {
        try c.click(case[0]);
        try t.expectEqual(case[1], std.meta.activeTag(try env.pop()));
    }
    try c.click("Alt+↑ edit"); // the engine has no such input: the key says so
    try t.expect(c.find("queue") != null);

    // Only typing the command cancels a task.
    try t.expect(c.find("/bg cancel") == null and env.engine.queue.len == 0);
    // Without an archive the row has no log to open.
    try c.click("make");
    try t.expect(c.app.overlay == null);
    c.app.view.tasks[0].?.progress = .{ .observed_bytes = 5, .saved_bytes = 5 };
    try c.paint();
    try c.click("make");
    try t.expect(c.app.overlay != null and c.app.overlay.? == .pager);

    // The hint moves the call it was painted for, never the one after it.
    c.app.closeOverlay();
    var call: rt.Movable = .{ .token = .{ .key = .{ .epoch = .initial, .attempt = 1 }, .ordinal = 1 }, .start_ms = c.app.view.now() - 2001 };
    c.app.view.movable = call;
    try c.paint();
    const at = c.find("Ctrl+B").?;
    Chat.ms += 500;
    try c.mouse(0, at.x, at.y, false);
    call.token.ordinal = 2;
    c.app.view.movable = call;
    env.engine.queue.movable = call.token;
    try c.mouse(0, at.x, at.y, true);
    try t.expectEqual(0, env.engine.queue.len);
    try c.click("Ctrl+B");
    try t.expectEqualDeep(call.token, (try env.pop()).move_to_background);
}

const symbols = @import("symbols.zig");

/// Every cell as painted, for a comparison with the same frame in another set.
fn cells(c: *Chat) ![]v.Cell {
    return c.arena.allocator().dupe(v.Cell, c.vx.screen.buf);
}

/// The frame again in ASCII: same widths and styles, and only what the console draws.
fn sameInAscii(c: *Chat) !void {
    c.app.region.symbols = .unicode;
    try c.paint();
    const before = try cells(c);
    c.app.region.symbols = .ascii;
    try c.paint();
    var replaced: usize = 0;
    for (before, c.vx.screen.buf) |was, now| {
        const g = now.char.grapheme;
        try t.expectEqual(was.char.width, now.char.width);
        try t.expect(was.style.eql(now.style));
        const whole = std.mem.eql(u8, was.char.grapheme, "▀") and was.style.fg.eql(was.style.bg);
        try t.expectEqualStrings(if (whole) "█" else symbols.glyph(.ascii, was.char.grapheme), g);
        try t.expect(g.len < 2 or std.mem.find(u8, symbols.console_font, g) != null);
        replaced += @intFromBool(!std.mem.eql(u8, was.char.grapheme, g));
    }
    try t.expect(replaced != 0);
}

test "ASCII replaces glyphs cell for cell in chat, panels, inline and late rows, and never in the text" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.twoGroups();
    try c.update(.{ .answer = "Done ✓ and saved…\n\n> quoted\n\n- item\n\n| a | b |\n|---|---|\n| 1 | 2 |" });
    try sameInAscii(&c);
    const at = c.find("Done + and saved.").?;
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 16, at.y, false);
    try t.expectEqualStrings("Done ✓ and saved…", try release(&c, at.x + 16, at.y));
    try c.send("\x0f"); // the open group
    try sameInAscii(&c);
    try c.send("\x06"); // find, in the transcript viewer
    try sameInAscii(&c);
    c.app.closeOverlay();
    try c.send("/"); // the popup
    try sameInAscii(&c);
    try c.send("\x15");

    // The primary screen, whose committed rows keep the original.
    try c.vx.exitAltScreen(c.tty.writer());
    c.app.view.ui.fullscreen = false;
    try c.app.region.start(&c.vx, c.tty.writer(), rows, cols, 0);
    try sameInAscii(&c);
    var kept = false;
    for (c.app.region.tail.items) |row| kept = kept or std.mem.find(u8, row.bytes, "Done ✓ and saved…") != null;
    try t.expect(kept);
    try c.update(.{ .answer = "Late ✓" });
    try c.update(.{ .status = .{ .done = .{} } });
    c.tty.writer().end = 0;
    Frame.printLate(&c.app);
    try t.expect(std.mem.find(u8, c.tty.writer().buffered(), "* Late +\n") != null);
}

test "a half block of one colour is a full block on the console, whose backgrounds are dim" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.paint();
    const w = c.vx.window();
    w.clear();
    theme.chick(theme.palette(.main), w, 0, 1);
    try symbols.render(.ascii, &c.vx, c.tty.writer());
    try t.expectEqualStrings("█▀▄▀██▀▀", try c.line(0));
}

test "Nerd Font replaces only the pictures" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    try c.update(.{ .user = "request" });
    try c.update(.{ .answer = "π ≈ 3.14 ✓" });
    c.app.region.symbols = .nerd;
    try c.paint();
    try t.expect(c.find("\u{f0142} request") != null);
    try t.expect(c.find("◆ π ≈ 3.14 \u{f012c}") != null);
}

const Reader = @import("panel/reader.zig");

test "reader paths are relative to launch or root and follow links; refuses unsafe content at the exact limits" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = tmp.dir;
    try dir.createDirPath(t.io, ".git");
    try dir.createDirPath(t.io, "sub");
    const home = try dir.realPathFileAlloc(t.io, ".", a);
    const sub = try dir.realPathFileAlloc(t.io, "sub", a);
    try dir.writeFile(t.io, .{ .sub_path = "name here", .data = "OK" });
    try dir.symLink(t.io, "../name here", "sub/alias", .{});
    for ([_][]const u8{ "name here", "~/name here", "alias", try a.print("{s}/alias", .{sub}) }) |path| {
        var snap = try Reader.load(t.allocator, a, t.io, sub, home, .{ .path = path });
        defer snap.reader.deinit(t.allocator);
        try t.expectEqualStrings("OK", snap.raw);
    }
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", "pipe" }, .cwd = .{ .dir = dir } });
    try t.expectEqual(0, (try fifo.wait(t.io)).exited);
    try t.expectError(error.InvalidSize, Reader.load(a, a, t.io, home, home, .{ .path = "pipe" }));
    try t.expectError(error.InvalidSize, Reader.load(a, a, t.io, home, home, .{ .path = "sub" }));
    try t.expectError(error.FileNotFound, Reader.load(a, a, t.io, home, home, .{ .path = "missing" }));
    try t.expectError(error.NameTooLong, Reader.load(a, a, t.io, home, home, .{ .path = &@as([256]u8, @splat(97)) }));
    const unreadable = try dir.createFile(t.io, "closed", .{});
    defer unreadable.close(t.io);
    try unreadable.setPermissions(t.io, .fromMode(0));
    if (dir.openFile(t.io, "closed", .{})) |file| {
        file.close(t.io); // privileged test runner
    } else |err| try t.expectError(err, Reader.load(a, a, t.io, home, home, .{ .path = "closed" }));
    const max = 1024 * 1024;
    const data = try a.alloc(u8, max + 1);
    @memset(data, 'a');
    for ([_]struct { []const u8, anyerror }{ .{ "a\x00", error.Binary }, .{ "\xff", error.InvalidUtf8 }, .{ data, error.TextTooLong }, .{ &@as([max / 4 + 1]u8, @splat(9)), error.TextTooLong } }) |case| {
        try dir.writeFile(t.io, .{ .sub_path = "file", .data = case[0] });
        try t.expectError(case[1], Reader.load(a, a, t.io, home, home, .{ .path = "file" }));
    }
    try dir.writeFile(t.io, .{ .sub_path = "file", .data = data[0..max] });
    const snap = try Reader.load(a, a, t.io, home, home, .{ .path = "file" });
    try t.expectEqual(max, snap.reader.text.body.text.items.len);
    try dir.writeFile(t.io, .{ .sub_path = "file", .data = "\x1b]ignored\n\x1b[31mred\n" });
    const clean = try Reader.load(a, a, t.io, home, home, .{ .path = "file" });
    try t.expectEqualStrings("\nred\n", clean.reader.text.body.text.items);
    try t.expectEqual(0, clean.reader.text.body.runs.items.len);
}

test "reader compares every added line in several hunks before painting marks" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const raw = "context\n+aa\n\nother\nnext\n\tend\n";
    const patch = "@@ -1,2 +1,3 @@\n context\n-old\n++aa\n+\n@@ -5 +6 @@ label\n-last\n+\tend\n\\ No newline at end of file\n";
    for ([_][]const u8{ raw, "context\n+aa\n\nother\nnext\n    end\n", "context\n+aa\n\n" }, 0..) |bytes, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = bytes });
        var snap = try Reader.load(a, a, t.io, root, root, .{ .path = "file" });
        const r = &snap.reader;
        r.mark(bytes, patch);
        try t.expectEqual(i != 0, r.changed);
        for (r.lines, 1..) |line, n| try t.expectEqual(i == 0 and (n == 2 or n == 3 or n == 6), line.added);
    }
}

fn readerFile(c: *Chat, name: []const u8, content: []const u8) !t.TmpDir {
    var tmp = t.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, ".git");
    c.app.launch_dir = try tmp.dir.realPathFileAlloc(t.io, ".", c.arena.allocator());
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = content });
    return tmp;
}

test "reader skips stale clicks and resolves wrapped suffixes by byte offset" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const name = "long-file-name-that-wraps.txt";
    var tmp = try readerFile(&c, name, "one\ntwo\n");
    defer tmp.cleanup();
    c.width = 23;
    try c.update(.{ .text = "`./" ++ name ++ ":2`" });
    try c.paint();
    const at = c.find(":2").?;
    try t.expect(at.y > c.find("long-file").?.y);
    try t.expectEqual(.single, c.vx.window().readCell(at.x, at.y).?.style.ul_style);
    try c.mouse(0, at.x, at.y, false);
    try c.update(.{ .text = " done" });
    try c.mouse(0, at.x, at.y, true);
    try t.expect(c.app.overlay == null);
    try c.click(":2");
    try t.expectEqual(2, c.app.overlay.?.reader.jump);
    try t.expectEqualStrings("./" ++ name, c.app.overlay.?.reader.path);
}

test "reader keeps wide glyphs clear of the gutter, paints continuations and searches the body" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "read.txt", "first\n界界界界界界界\nlast\n");
    defer tmp.cleanup();
    c.width = 20;
    try c.update(.{ .answer = "`./read.txt:99`" });
    try projection.appendFiles(&c.app.view, .{ .files = &.{.{ .status = .M, .path = "read.txt", .hunks = "@@ -2 +2 @@\n-before\n+界界界界界界界\n", .added = 1, .deleted = 1 }} });
    try c.paint();
    try t.expect(c.find("click to open") == null);
    try c.click("./read.txt");
    try c.send("m");
    try t.expect(c.app.overlay.?.reader.text.markdown == null);
    try t.expectEqualStrings("  2 + 界界界界界界", try c.line(3));
    try t.expectEqualStrings("      界", try c.line(4));
    try t.expectEqualStrings("  3   last", try c.line(5));
    const w = c.vx.window();
    const pal = c.app.view.palette();
    try t.expect(w.readCell(6, 4).?.style.bg.eql(pal.diff_add_bg));
    const number = w.readCell(2, 5).?.style;
    try t.expect(number.bold and number.fg.eql(pal.accent) and number.bg.eql(pal.selection_bg));
    try t.expect(w.readCell(6, 5).?.style.bg.eql(pal.selection_bg));
    try c.send("/first\r");
    try t.expectEqual(0, c.app.overlay.?.reader.text.find.hit.?);
    try t.expect(w.readCell(6, 2).?.style.bg.eql(pal.warning));
    try c.send("/2\r");
    try t.expect(c.app.overlay.?.reader.text.find.hit == null);
    try c.send("/");
    try c.click("back");
    try t.expect(c.app.overlay.?.reader.text.find.prompt.input == null);
    try c.click("back");
    try t.expect(c.app.overlay == null);
}

test "Markdown reader opens answers rendered and line and turn requests as source" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "Notes.MarkDown", "# Intro\n**new**\n");
    defer tmp.cleanup();
    try c.update(.{ .answer = "See ./Notes.MarkDown" });
    try projection.appendFiles(&c.app.view, .{ .files = &.{.{ .status = .M, .path = "Notes.MarkDown", .hunks = "@@ -1 +2 @@\n-old\n+**new**\n", .added = 1 }} });
    try c.paint();
    try c.click("./Notes.MarkDown");
    try t.expectEqualStrings("  Intro", try c.line(2));
    try t.expectEqualStrings("  new", try c.line(3));
    const w = c.vx.window();
    try t.expect(w.readCell(2, 2).?.style.bold);
    try t.expect(w.readCell(10, 3).?.style.bg == .default);
    try c.click("m source");
    try t.expectEqualStrings("  2 + **new**", try c.line(3));
    try c.send("q");
    try c.click("Notes.MarkDown  +1");
    try t.expectEqualStrings("  2 + **new**", try c.line(3));
    try c.send("q/open Notes.MarkDown:2\r");
    try t.expectEqualStrings("  2   **new**", try c.line(3));
    try c.click("m preview");
    try t.expect(c.find("1/2") != null and !selected(&c, 10, 3));
    try c.send("q");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Notes.MarkDown", .data = "# Changed\ntext\n" });
    try c.click("./Notes.MarkDown");
    try t.expect(c.find("File changed after this turn") != null);
    try t.expectEqualStrings("  Changed", try c.line(2));
}

test "Markdown reader maps source hits to visible glyphs, not hidden markup or padding" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const content = "- **粗** `x`界match! [site](https://example.org)\n![alt](local.png)\n";
    var tmp = try readerFile(&c, "notes.MD", content);
    defer tmp.cleanup();
    try c.send("/open notes.MD\r");
    try t.expectEqualStrings("  • 粗 x界match! site", try c.line(2));
    try t.expectEqualStrings("  ![alt](local.png)", try c.line(3));
    const doc = &c.app.overlay.?.reader.text.body;
    try t.expect(doc.media_cache.head == null and doc.media_cache.io == null);
    const w = c.vx.window();
    const link = c.find("site").?;
    try t.expectEqualStrings("https://example.org", w.readCell(link.x, link.y).?.link.uri);
    try c.send("/match\r");
    const pal = c.app.view.palette();
    for (2..24) |x| try t.expectEqual(x >= 10 and x < 15, w.readCell(@intCast(x), 2).?.style.bg.eql(pal.warning));
    for ([_][]const u8{ "粗", "x", "界" }) |s| {
        try c.send(try c.arena.allocator().print("/{s}\r", .{s}));
        _ = try found(&c, s, true);
    }
    try c.send("/**\r");
    try t.expectEqual(2, c.app.overlay.?.reader.text.find.hit.?);
    for (2..24) |x| {
        const bg = w.readCell(@intCast(x), 2).?.style.bg;
        try t.expect(!bg.eql(pal.warning) and !bg.eql(pal.focus));
    }
    try c.send("m");
    _ = try found(&c, "**粗", true);
    try c.send("m");
    try c.send("y");
    try t.expectEqualSlices(u8, try proto.clipboard(c.arena.allocator(), content), c.app.view.pending.items);
    c.app.view.pending.clearRetainingCapacity();
    try c.mouse(0, 2, 2, false);
    try c.mouse(32, 23, 2, false);
    try t.expectEqualStrings("粗 x界match! site", try release(&c, 23, 2));
}

test "Markdown reader preserves a scrolled source line and the current hit through reflow" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const data = &("| key | value |\n| --- | --- |\n| first | ".* ++ repeated("word ", 100) ++ "|\n# section\n".* ++ repeated("plain\n", 25) ++ "**second**\n".* ++ repeated("tail\n", 25));
    var tmp = try readerFile(&c, "test.md", data);
    defer tmp.cleanup();
    c.width = 24;
    try c.send("/open test.md\r");
    try c.send("/first\r");
    try t.expectEqual(2, try found(&c, "first", true));
    try c.send("\x1b[B\x1b[B");
    const text = &c.app.overlay.?.reader.text;
    const byte = text.firstByte();
    try c.send("m");
    try t.expect(byte > 48 and text.firstByte() <= byte and text.body.rows.items[text.top].end >= byte);
    try c.send("m");
    try c.send("/section\r\x1b[B");
    try t.expect(c.find("5/55") != null);
    try c.send("m");
    try t.expectEqualStrings("   5   plain", try c.line(2));
    try c.send("m");
    try c.send("/**\r");
    try t.expectEqualStrings("  second", try c.line(2));
    try c.send("m");
    try c.send("/second\r");
    const at = c.app.overlay.?.reader.text.find.hit.?;
    for ([_]u16{ 24, 121, 136, 80 }) |width| {
        c.width = width;
        try c.paint();
        try c.send("m");
        const r = if (c.app.overlay) |*o| &o.reader else &c.app.view.ui.pane.?.content.reader;
        try t.expectEqual(at, r.text.find.hit.?);
        try t.expectEqual(2, try found(&c, "second", true));
        try t.expect(c.find("30/55") != null);
    }
}

test "reader returns to the identical find match and fold in fullscreen or inline transcript" {
    for ([_]bool{ true, false }) |full| {
        var c: Chat = undefined;
        try c.init();
        defer c.deinit();
        var tmp = try readerFile(&c, "notes", "note\n");
        defer tmp.cleanup();
        c.app.view.ui.fullscreen = full;
        c.width = 140;
        try c.twoGroups();
        if (full) try c.click("Ran 2 shell commands");
        try c.update(.{ .answer = "See ./notes" });
        try fill(&c, 60);
        if (full) try c.send("\x06notes\r") else try c.send("\x0f\x1b[H");
        const vp = &c.app.view.ui.transcript;
        const before = vp.*;
        const at = c.find("./notes").?;
        try c.click("./notes");
        try t.expect(c.app.view.ui.pane == null);
        try c.send("/note\rq");
        try t.expect(c.app.overlay.? == .transcript);
        try t.expectEqualDeep(before.anchor, vp.anchor);
        try t.expectEqualDeep(before.find, vp.find);
        try t.expectEqualDeep(at, c.find("./notes").?);
        try c.send("q");
        try t.expect(c.app.overlay == null);
        if (full) try t.expect(c.app.view.blocks.items[c.app.view.calls.items[0]].group.expanded);
    }
}

test "reader pins the chat when output arrives underneath it" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", "note\n");
    defer tmp.cleanup();
    try fill(&c, 60);
    try c.update(.{ .answer = "See ./notes" });
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    try c.paint();
    const top = try c.line(0);
    try c.click("./notes");
    try c.update(.{ .text = "new output\nmore lines\n" });
    try c.send("q");
    try t.expectEqualStrings(top, try c.line(0));
    try c.send("\x1b[F");
    try t.expect(c.find("more lines") != null);
}

test "reader uses only the clicked turn and /open has no marks" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "sample", "one\ntwo\n");
    defer tmp.cleanup();
    for ([_][]const u8{ "@@ -0,0 +1 @@\n+one\n", "@@ -1 +2 @@\n+two\n" }, 1..) |patch, i| {
        try c.update(.{ .status = .{ .working = .{} } });
        try c.update(.{ .answer = if (i == 1) "First ./sample:1" else "Then ./sample:2" });
        try projection.appendFiles(&c.app.view, .{ .head = @fromBackingInt(i), .files = &.{.{ .path = "sample", .hunks = patch, .status = .M, .added = 1 }} });
        try c.update(.{ .status = .idle });
    }
    try c.paint();
    const header = c.find("sample  +1").?;
    try t.expectEqual(.single, c.vx.window().readCell(header.x, header.y).?.style.ul_style);
    try t.expect(c.find("(click to open)") != null);
    try c.click("./sample:1");
    try t.expectEqualStrings("  1 + one", try c.line(2));
    try t.expectEqualStrings("  2   two", try c.line(3));
    try c.send("q");
    try c.click("./sample:2");
    try t.expectEqualStrings("  1   one", try c.line(2));
    try t.expectEqualStrings("  2 + two", try c.line(3));
    try c.send("q/open sample:2\r");
    try t.expectEqualStrings("  1   one", try c.line(2));
    try t.expectEqualStrings("  2   two", try c.line(3));
    try c.send("q");
    try fill(&c, 55);
    try c.send("\x1b[5~");
    const top = try c.line(0);
    try c.send("/open sample\r");
    try c.send("q");
    try t.expectEqualStrings(top, try c.line(0));
    try c.send("/open not-found\r");
    try t.expect(c.app.overlay == null and c.find("File not found") != null);
}

test "reader stops underlining before exhausting the click map" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (0..400) |_| try text.appendSlice(c.arena.allocator(), "./a ");
    try c.update(.{ .answer = text.items });
    try c.paint();
    const map = c.hits.current();
    try t.expect(!map.overflow);
    var active: usize = 0;
    var plain: usize = 0;
    for (0..rows) |y| {
        for (0..cols) |x| {
            const cell = c.vx.window().readCell(@intCast(x), @intCast(y)).?;
            if (!std.mem.eql(u8, cell.char.grapheme, "a")) continue;
            const hit = map.at(.{ .kind = .press, .button = .left, .col = @intCast(x), .row = @intCast(y) });
            if (hit != null and hit.?.target.control == .file) {
                try t.expectEqual(.single, cell.style.ul_style);
                active += 1;
            } else if (y < 15) {
                try t.expectEqual(.off, cell.style.ul_style);
                plain += 1;
            }
        }
    }
    try t.expect(active >= 200 and plain > 0);
}

test "reader opens empty files and the last valid line of a long one" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "empty", "");
    defer tmp.cleanup();
    try c.send("/open empty:1\r");
    try t.expect(c.find("0/0") != null);
    var data: std.ArrayList(u8) = .empty;
    for (0..80) |n| try data.print(c.arena.allocator(), "line {d}\n", .{n + 1});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "long", .data = data.items });
    try c.send("q/open long:1000\r");
    try t.expect(c.find("80/80") != null and c.find("line 80") != null);
    try c.send("/line 11\r");
    try t.expect(c.find("11/80") != null and c.find("line 11") != null);
}

fn repeated(comptime text: []const u8, comptime n: usize) [text.len * n]u8 {
    return @bitCast(@as([n][text.len]u8, @splat(text[0..text.len].*)));
}

test "reader pane keeps both positions, the search and marks across 120 and 121 columns" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", &(repeated("a\n", 30) ++ "needle\n".* ++ repeated("b\n", 40)));
    defer tmp.cleanup();
    c.width = 120;
    try fill(&c, 60);
    try c.update(.{ .answer = "See ./notes" });
    try projection.appendFiles(&c.app.view, .{ .files = &.{.{ .status = .M, .path = "notes", .hunks = "@@ -31 +31 @@\n-before\n+needle\n", .added = 1 }} });
    try c.paint();
    try c.mouse(64, 5, 8, false);
    const top = try c.line(0);
    try t.expect(c.app.view.ui.chat.anchor != null and top.len > 0);
    try c.click("./notes");
    try c.send("/needle\r");
    const hit = c.app.overlay.?.reader.text.find.hit.?;
    try tmp.dir.deleteFile(t.io, "notes");
    for (0..2) |_| {
        try t.expect(c.find("Tab chat") == null);
        try t.expectEqual(hit, c.app.overlay.?.reader.text.find.hit.?);
        try t.expectEqual(2, c.find("31 + needle").?.y);
        c.width = 121;
        try c.paint();
        try t.expectEqual(hit, c.app.view.ui.pane.?.content.reader.text.find.hit.?);
        try t.expectEqual(2, c.find("31 + needle").?.y);
        try t.expectEqual(63, c.app.view.ui.chat.selection.port.width);
        try t.expect(std.mem.startsWith(u8, try c.line(0), top));
        try t.expect(c.find("Tab chat") != null);
        c.width = 120;
        try c.paint();
    }
    try c.send("q");
    try t.expectEqualStrings(top, try c.line(0));
}

test "reader pane routes keys, paste, completion, panel shortcuts and clicks by focus" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "first", "red\n");
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "second", .data = "blue\n" });
    c.width = 140;
    try c.update(.{ .answer = "See ./first and ./second" });
    try c.paint();
    try c.click("./first");
    try c.send("x\x1b[200~abc");
    // The draft takes no part of it, so an empty paste cannot attach the clipboard's picture.
    try t.expect(c.app.editor.paste == null);
    try c.send("\x1b[201~");
    try t.expect(!c.vx.screen.cursor_vis and c.find("Tab reader") == null);
    try t.expectEqualStrings("", c.app.editor.bytes.items);
    try c.send("\x0f");
    try t.expect(c.app.overlay.? == .transcript and c.find("← back") == null);
    try c.send("q");
    try c.click("Tab chat");
    try c.send("q\x1b[200~abc\x1b[201~");
    try t.expectEqualStrings("qabc", c.app.editor.bytes.items);
    try t.expect(c.vx.screen.cursor_vis and c.vx.screen.cursor.col < 77 and c.find("Tab chat") == null);
    try c.send("\x1b");
    try c.app.decoder.expire(&c.app);
    try c.paint();
    try t.expect(c.app.view.ui.pane != null);
    try c.click("Tab reader");
    try c.send("\x03");
    try t.expectEqualStrings("", c.app.editor.bytes.items);
    try c.click("See");
    try c.send("/hel\t");
    try t.expectEqualStrings("/help", c.app.editor.bytes.items);
    try c.send("\x15/tui f\t");
    try t.expectEqualStrings("/tui fullscreen", c.app.editor.bytes.items);
    try c.send("\x15\x0f");
    try t.expect(c.app.overlay.? == .transcript and c.find("← back") == null);
    try c.send("q");
    try t.expect(c.find("Tab reader") != null and c.find("1   red") != null);
    try c.click("./second");
    try t.expect(c.find("1   blue") != null and c.find("1   red") == null and !c.vx.screen.cursor_vis);
    try c.send("\tdraft");
    try c.click("blue");
    try c.send("zq");
    try t.expect(c.app.view.ui.pane == null);
    try t.expectEqualStrings("draft", c.app.editor.bytes.items);
    try c.click("./first");
    try c.send("\x1b");
    try c.app.decoder.expire(&c.app);
    try c.paint();
    try t.expect(c.app.view.ui.pane == null);
    try c.click("./first");
    try c.send("/red\t");
    try t.expect(c.find("Tab reader") != null);
    try c.click("back");
    try t.expect(c.app.view.ui.pane == null);
}

test "reader pane scrolls under the pointer and copies only where the drag started" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", &repeated("file text\n", 50));
    defer tmp.cleanup();
    c.width = 140;
    try fill(&c, 60);
    try c.send("/open notes\r");
    const pane = &c.app.view.ui.pane.?;
    try Frame.ensureTranscript(&c.app);
    try t.expectEqual(77, c.app.view.ui.chat.selection.port.width);
    const p = &c.app.view.ui.chat.selection.port;
    const bottom = p.top;
    try c.mouse(64, 5, 5, false);
    try t.expectEqual(bottom - 3, p.top);
    try t.expect(!pane.chat_focused and pane.content.reader.text.top == 0);
    const row = c.find("row 050").?;
    try c.mouse(0, row.x, row.y, false);
    try c.mouse(32, 100, row.y, false);
    try t.expectEqualStrings("row 050 word", try release(&c, 100, row.y));
    try c.mouse(65, 100, 5, false);
    try t.expect(pane.chat_focused and pane.content.reader.text.top == 3);
    try t.expect(c.find("End ↓") != null and c.find("Tab reader") != null);
    try t.expectEqual(bottom - 3, p.top);
    const file = c.find("file text").?;
    try c.mouse(0, file.x + 3, file.y + 1, false);
    try c.mouse(32, 5, file.y + 1, false);
    try t.expectEqualStrings("file", try release(&c, 5, file.y + 1));
    try t.expect(!pane.chat_focused);
}

test "reader pane leaves a border and a gap beside wide glyphs as a turn streams" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", &repeated("界", 64));
    defer tmp.cleanup();
    c.width = 140;
    try fill(&c, 60);
    try c.update(.{ .text = "See ./notes\n" });
    try c.paint();
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    try c.click("./notes");
    try c.update(.{ .text = &(repeated("界", 96) ++ "\nstreamed".*) });
    try c.paint();
    try t.expect(c.find("streamed").?.x < 77);
    const w = c.vx.window();
    for (0..rows) |i| {
        const y: u16 = @intCast(i);
        const line = w.readCell(77, y).?;
        try t.expectEqualStrings("│", line.char.grapheme);
        try t.expect(line.style.fg.eql(c.app.view.palette().border));
        try t.expect(w.readCell(76, y).?.char.width <= 1);
        try t.expect(std.mem.trim(u8, w.readCell(78, y).?.char.grapheme, " ").len == 0);
    }
    try t.expectEqualStrings("界", w.readCell(85, 2).?.char.grapheme);
}

test "reader stays a full page in wide inline mode" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", "one\ntwo\n");
    defer tmp.cleanup();
    c.app.view.ui.fullscreen = false;
    c.width = 140;
    try c.send("/open notes\r");
    try t.expect(c.app.view.ui.pane == null and c.app.overlay.? == .reader);
    try t.expectEqualStrings("  1   one", try c.line(2));
    try t.expect(c.find("Tab chat") == null);
}

test "picture query accepts just a timely matching OK and wraps all Kitty commands for tmux" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var img = try v.zigimg.Image.create(t.allocator, 40, 32, .rgba32);
    defer img.deinit(t.allocator);
    @memset(img.pixels.rgba32, .{ .r = 9, .g = 7, .b = 5, .a = 255 });
    var buf: [8192]u8 = undefined;
    const data = try img.writeToMemory(t.allocator, &buf, .{ .qoi = .{} });
    var tmp = try readerFile(&c, "file", data);
    defer tmp.cleanup();
    try c.send("/open file\r");
    const p = c.app.picture().?;
    const w = c.tty.writer();
    w.end = 0;
    const size: v.Winsize = .{ .cols = cols, .rows = rows, .x_pixel = 800, .y_pixel = 384 };
    try p.prepare(t.allocator, w, size, true);
    const prefix = "\x1bPtmux;\x1b\x1b_G";
    const end = "\x1b\x1b\\\x1b\\";
    const ok = "\x1b_Gi=33554464;OK\x1b\\";
    var nonce: u32 = 0x01000020;
    const start = Chat.ms;
    try t.expect(!try p.step(w, &nonce, start));
    try t.expectEqualStrings(prefix ++ "a=q,i=33554464,s=1,v=1,t=d,f=24;AAAA" ++ end, w.buffered());
    w.end = 0;
    for ([_][]const u8{ "", "\x1b_Gi=50331680;OK\x1b\\", "\x1b_Gi=33554464;OK\x07", "\x1b_Gi=33554464x;OK\x1b\\", "\x1b_Gi=33554464;OKx\x1b\\", "\x1b_Gi=33554464;EINVAL:unsupported\x1b\\" }) |bad| {
        p.phase = .waiting;
        try c.app.decoder.feed(&c.app, bad);
        try t.expect(!try p.step(w, &nonce, start));
        try t.expectEqual(0, w.end);
    }
    try c.app.decoder.feed(&c.app, ok);
    try t.expectEqual(.blocks, p.phase);
    p.phase = .waiting;
    Chat.ms = start + 500;
    try c.app.decoder.feed(&c.app, ok);
    try t.expectEqual(.waiting, p.phase);
    Chat.ms = start + 499;
    for (ok) |b| try c.app.decoder.feed(&c.app, &.{b});
    try t.expect(try p.step(w, &nonce, start));
    try t.expect(try p.step(w, &nonce, start));
    try t.expect(!try p.step(w, &nonce, start));
    try t.expect(std.mem.startsWith(u8, w.buffered(), prefix ++ "a=t,i=33554464,f=32,s=40,v=32,q=2,m=1;CQcF/wkHBf8"));
    try t.expect(std.mem.find(u8, w.buffered(), end ++ prefix ++ "q=2,m=0;") != null);
    try t.expect(std.mem.endsWith(u8, w.buffered(), end ++ prefix ++ "a=p,U=1,i=33554464,c=4,r=2,q=2" ++ end));
    try c.paint();
    const win = c.vx.window();
    const first = win.readCell(38, 11).?;
    try t.expectEqualStrings("\u{10eeee}\u{305}\u{305}\u{30e}", first.char.grapheme);
    try t.expectEqual(32, first.style.fg.index);
    try t.expectEqualStrings("\u{10eeee}\u{30d}\u{310}\u{30e}", win.readCell(41, 12).?.char.grapheme);
    try t.expectEqual(8, std.mem.count(u8, w.buffered(), "\u{10eeee}"));
    // /tui closes the overlay before terminal handback, without another draw.
    c.app.view.tmux = true;
    c.app.held = true;
    c.app.reopen(.{ .id = "same" });
    w.end = 0;
    @import("term.zig").Terminal(App).release(&c.app);
    try t.expect(std.mem.startsWith(u8, w.buffered(), prefix ++ "a=d,d=I,i=33554464,q=2" ++ end));
}

test "picture final chunk can fill exactly 4096 base64 bytes" {
    const Picture = @import("picture.zig");
    const bytes: [6145]u8 = @splat(0);
    for ([_]usize{ 3070, 3071, 3072, 3073, 6144, 6145 }) |len| {
        var p: Picture = .{ .card = .{ .next = null, .path = "", .width = 4, .height = 4 }, .png = bytes[0..len], .phase = .sending, .id = 1, .size = .{ .cols = 4, .rows = 4, .x_pixel = 0, .y_pixel = 0 } };
        var nonce: u32 = 1;
        var buf: [4352]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var n: usize = 0;
        while (try p.step(&w, &nonce, 0)) : (w.end = 0) {
            const data = w.buffered();
            const start = std.mem.findScalar(u8, data, ';').?;
            const chunk = std.mem.sliceTo(data[start + 1 ..], 27);
            try t.expectEqual(@min(4096, std.base64.standard.Encoder.calcSize(len - n)), chunk.len);
            n += @min(len - n, 3072);
            try t.expectEqual(@as(u8, if (n == len) '0' else '1'), data[start - 1]);
            try t.expectEqual(n == len, std.mem.find(u8, data, "a=p,U=1") != null);
        }
        try t.expectEqual(len, n);
    }
}

test "picture smaller than a cell keeps its pixels centered on transparent padding" {
    var img = try v.zigimg.Image.create(t.allocator, 2, 2, .rgba32);
    defer img.deinit(t.allocator);
    @memset(img.pixels.rgba32, .{ .r = 1, .g = 2, .b = 3, .a = 255 });
    var buf: [8192]u8 = undefined;
    const png = try img.writeToMemory(t.allocator, &buf, .{ .png = .{} });
    var p = try @import("picture.zig").load(t.allocator, "small", png);
    defer p.deinit(t.allocator);
    var nonce: u32 = 0x01000020;
    var w: std.Io.Writer = .fixed(&buf);
    try p.prepare(t.allocator, &w, .{ .cols = 10, .rows = 10, .x_pixel = 40, .y_pixel = 40 }, false);
    _ = try p.step(&w, &nonce, 0);
    p.reply("Gi=33554464;OK", 1);
    try t.expect(try p.step(&w, &nonce, 1));
    var padded: [64]u8 = @splat(0);
    for ([_]usize{ 20, 24, 36, 40 }) |i| @memcpy(padded[i..][0..4], "\x01\x02\x03\xff");
    var encoded: [88]u8 = undefined;
    try t.expect(std.mem.find(u8, w.buffered(), "f=32,s=4,v=4,") != null);
    try t.expect(std.mem.find(u8, w.buffered(), std.base64.standard.Encoder.encode(&encoded, &padded)) != null);
    try p.prepare(t.allocator, &w, .{ .cols = 10, .rows = 10, .x_pixel = 20, .y_pixel = 20 }, false);
    try t.expectEqual(0, p.padding.len);
}

/// A chat whose answer shows `shot.png`, noise that takes two chunks, or fills one with zeros.
const Shots = struct {
    c: Chat,
    tmp: t.TmpDir,

    fn init(s: *Shots, fullscreen: bool) !void {
        try s.c.init();
        errdefer s.c.deinit();
        var prng: std.Random.DefaultPrng = .init(1);
        var img = try v.zigimg.Image.create(t.allocator, 40, 32, .rgba32);
        defer img.deinit(t.allocator);
        prng.random().bytes(std.mem.sliceAsBytes(img.pixels.rgba32));
        var buf: [16384]u8 = undefined;
        s.tmp = try readerFile(&s.c, "shot.png", try img.writeToMemory(t.allocator, &buf, .{ .png = .{} }));
        try s.tmp.dir.writeFile(t.io, .{ .sub_path = "note", .data = "note body\n" });
        const view = &s.c.app.view;
        view.ui.fullscreen = fullscreen;
        s.c.app.held = true;
        s.c.app.picture_id = 0x01000020;
        try view.cwd.appendSlice(t.allocator, s.c.app.launch_dir);
        try s.c.update(.{ .text = "![shot](shot.png)\n" });
        try s.c.paint();
    }

    fn deinit(s: *Shots) void {
        s.c.app.held = false;
        s.c.deinit();
        s.tmp.cleanup();
    }

    /// What one loop turn sends.
    fn turn(s: *Shots) ![]const u8 {
        s.c.tty.writer().end = 0;
        _ = try s.c.app.sendPicture();
        return s.c.tty.writer().buffered();
    }

    fn feed(s: *Shots, bytes: []const u8) !void {
        try s.c.app.decoder.feed(&s.c.app, bytes);
    }

    fn sharpen(s: *Shots) !void {
        try t.expectEqualStrings("\x1b_Ga=q,i=33554464,s=1,v=1,t=d,f=24;AAAA\x1b\\", try s.turn());
        try s.feed("\x1b_Gi=33554464;OK\x1b\\");
        try t.expect(std.mem.startsWith(u8, try s.turn(), "\x1b_Ga=t,i=50331680,"));
        s.c.app.repaint = false;
        try t.expect(std.mem.endsWith(u8, try s.turn(), "\x1b_Ga=p,U=1,i=50331680,c=40,r=16,q=2\x1b\\"));
        try t.expect(s.c.app.repaint);
        try s.c.paint();
        try t.expectEqual(40 * 16, s.marks());
    }

    fn marks(s: *Shots) usize {
        const w = s.c.vx.window();
        var n: usize = 0;
        for (0..w.height) |y| for (0..w.width) |x| {
            n += @intFromBool(std.mem.startsWith(u8, w.readCell(@intCast(x), @intCast(y)).?.char.grapheme, "\u{10eeee}"));
        };
        return n;
    }
};

const first_gone = "\x1b_Ga=d,d=I,i=50331680,q=2\x1b\\";

test "a sharp card stays sharp beside a file and under /model; Ctrl+O shows half blocks" {
    var s: Shots = undefined;
    try s.init(true);
    defer s.deinit();
    try s.sharpen();
    s.c.width = 140;
    try s.c.send("/open note\r");
    try t.expect(s.c.app.view.ui.pane != null);
    try t.expectEqual(40 * 16, s.marks());
    try s.c.send("\x0f");
    try t.expect(s.c.app.overlay.? == .transcript);
    try t.expectEqual(0, s.marks());
    try t.expect(s.c.find("▀▀▀▀") != null);
    try s.c.send("q");
    try t.expectEqual(40 * 16, s.marks());
    s.c.app.overlay = .{ .model = .{
        .arena = .init(t.allocator),
        .versions = @splat(null),
        .form = try @import("panel/model.zig").Form.init(&.{.{ .model = "m", .notes = null, .levels = .full, .effort = .low, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null }}, "m", "m", .low, .model),
    } };
    try s.c.paint();
    try t.expect(s.marks() > 0);
    try t.expectEqualStrings("", try s.turn());
    // Its rows are on screen, but the chat is covered: only the deletion goes out.
    s.c.app.view.previews.reset();
    try s.c.paint();
    try t.expect(s.c.find("▀▀▀▀") != null);
    try t.expectEqualStrings(first_gone, try s.turn());
    try t.expectEqualStrings("", try s.turn());
}

test "a transfer stops under an overlay and before the picture page's query" {
    var s: Shots = undefined;
    try s.init(true);
    defer s.deinit();
    _ = try s.turn();
    try s.feed("\x1b_Gi=33554464;OK\x1b\\");
    try t.expect(std.mem.startsWith(u8, try s.turn(), "\x1b_Ga=t,i=50331680,"));
    try s.c.send("\x14");
    try t.expect(s.c.app.overlay.? == .progress);
    try t.expectEqualStrings(first_gone, try s.turn());
    try t.expectEqualStrings("", try s.turn());
    try s.c.send("q");
    try t.expect(std.mem.startsWith(u8, try s.turn(), "\x1b_Ga=t,i=67108896,"));
    try s.c.send("/open shot.png\r");
    try s.c.app.picture().?.prepare(t.allocator, s.c.tty.writer(), .{ .cols = cols, .rows = rows, .x_pixel = 640, .y_pixel = 384 }, false);
    try t.expectEqualStrings("\x1b_Ga=d,d=I,i=67108896,q=2\x1b\\", try s.turn());
    try t.expectEqualStrings("\x1b_Ga=q,i=83886112,s=1,v=1,t=d,f=24;AAAA\x1b\\", try s.turn());
    // The page's transfer goes on although the chat has an image to delete.
    try s.feed("\x1b_Gi=83886112;OK\x1b\\");
    try s.c.app.view.previews.items.append(t.allocator, .{ .card = null, .cols = 1, .rows = 1, .bytes = 4, .id = 9 });
    try t.expect(std.mem.startsWith(u8, try s.turn(), "\x1b_Ga=t,i=83886112,f=100,"));
    try t.expect(std.mem.endsWith(u8, try s.turn(), "\x1b_Ga=p,U=1,i=83886112,c=5,r=2,q=2\x1b\\"));
    try t.expectEqualStrings("\x1b_Ga=d,d=I,i=9,q=2\x1b\\", try s.turn());
}

test "focus, a cleared history and a withdrawn answer replace the picture; release deletes it" {
    for (0..4) |case| {
        var s: Shots = undefined;
        try s.init(true);
        defer s.deinit();
        try s.sharpen();
        switch (case) {
            0 => {
                try s.feed("\x1b[I");
                try s.c.paint();
                try t.expectEqual(40 * 16, s.marks());
                try t.expectEqualStrings("", try s.turn());
                // Only in tmux can that be another terminal.
                s.c.app.view.tmux = true;
                try s.feed("\x1b[I");
                s.c.app.view.tmux = false;
            },
            1 => s.c.app.view.clearHistory(),
            2 => try s.c.update(.rollback),
            else => {
                s.c.tty.writer().end = 0;
                @import("term.zig").Terminal(App).release(&s.c.app);
                const out = s.c.tty.writer().buffered();
                try t.expectEqual(1, std.mem.count(u8, out, "\x1b_G"));
                try t.expect(std.mem.find(u8, out, first_gone).? < std.mem.find(u8, out, v.ctlseqs.rmcup).?);
                try s.c.paint();
                try t.expectEqual(0, s.marks());
                continue;
            },
        }
        // Not while its cells are on screen.
        try t.expectEqualStrings("", try s.turn());
        try s.c.paint();
        try t.expectEqual(0, s.marks());
        try t.expectEqualStrings(first_gone, try s.turn());
        try t.expectEqualStrings(if (case == 0) "\x1b_Ga=q,i=67108896,s=1,v=1,t=d,f=24;AAAA\x1b\\" else "", try s.turn());
    }
}

test "inline chat sends no graphics command" {
    var s: Shots = undefined;
    try s.init(false);
    defer s.deinit();
    try t.expect(s.c.app.view.blocks.items[0].doc.media_cache.head.?.rows == 16);
    try t.expect(std.mem.find(u8, s.c.tty.writer().buffered(), "\x1b_G") == null);
    try t.expectEqualStrings("", try s.turn());
    try s.c.send("\x0f");
    try t.expectEqualStrings("", try s.turn());
    try s.feed("\x1b[I");
    try t.expectEqualStrings("", try s.turn());
}

test "tmux passes every graphics command of the chat through" {
    var s: Shots = undefined;
    try s.init(true);
    defer s.deinit();
    s.c.app.view.tmux = true;
    const wrapped = "\x1bPtmux;\x1b\x1b_G";
    for ([_][]const u8{ "a=q,i=33554464,", "a=t,i=50331680,", "q=2,m=0;" }) |head| {
        const out = try s.turn();
        try t.expect(std.mem.startsWith(u8, out, wrapped));
        try t.expect(std.mem.startsWith(u8, out[wrapped.len..], head));
        try t.expectEqual(std.mem.count(u8, out, "\x1b_G"), std.mem.count(u8, out, wrapped));
        try s.feed("\x1b_Gi=33554464;OK\x1b\\");
    }
    s.c.tty.writer().end = 0;
    @import("term.zig").Terminal(App).release(&s.c.app);
    try t.expect(std.mem.find(u8, s.c.tty.writer().buffered(), wrapped ++ "a=d,d=I,i=50331680,q=2") != null);
}

test "history that goes during a transfer takes the image with it, before any repaint" {
    for ([_]bool{ false, true }) |rollback| {
        var s: Shots = undefined;
        try s.init(true);
        defer s.deinit();
        _ = try s.turn();
        try s.feed("\x1b_Gi=33554464;OK\x1b\\");
        try t.expect(std.mem.startsWith(u8, try s.turn(), "\x1b_Ga=t,i=50331680,"));
        if (rollback) try s.c.update(.rollback) else s.c.app.view.clearHistory();
        try t.expectEqualStrings(first_gone, try s.turn());
        try t.expectEqualStrings("", try s.turn());
    }
}

test "a chat too narrow for a card shows no picture; one that fits keeps its borders" {
    var s: Shots = undefined;
    try s.init(true);
    defer s.deinit();
    try s.sharpen();
    for ([_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 12, 20 }) |width| {
        s.c.width = width;
        try s.c.paint();
        const card = s.c.app.view.blocks.items[0].doc.media_cache.head.?;
        while ((try s.turn()).len != 0) {}
        try s.c.paint();
        try t.expectEqual(if (width < 7) 0 else @as(usize, card.cols) * card.rows, s.marks());
        if (width < 7) continue;
        const w = s.c.vx.window();
        for (0..rows) |y| for (0..w.width) |x| {
            if (!std.mem.startsWith(u8, w.readCell(@intCast(x), @intCast(y)).?.char.grapheme, "\u{10eeee}")) continue;
            try t.expectEqualStrings("│", w.readCell(2, @intCast(y)).?.char.grapheme);
            const edge: u16 = @intCast(2 + card.edgeAt(w.child(.{ .x_off = 2 })) - 1);
            try t.expectEqualStrings("│", w.readCell(edge, @intCast(y)).?.char.grapheme);
        };
    }
}

test "every symbol set sends the ID of a picture as a palette index" {
    var s: Shots = undefined;
    try s.init(true);
    defer s.deinit();
    s.c.vx.sgr = .legacy;
    try s.sharpen();
    for ([_]@FieldType(@TypeOf(s.c.app.region), "symbols"){ .unicode, .nerd, .ascii }) |set| {
        s.c.app.region.symbols = set;
        s.c.vx.queueRefresh();
        try s.c.paint();
        const out = s.c.tty.writer().buffered();
        const at = std.mem.find(u8, out, "\u{10eeee}\u{305}\u{305}\u{310}").?;
        try t.expect(std.mem.findLast(u8, out[0..at], "\x1b[38;").? == std.mem.findLast(u8, out[0..at], "\x1b[38;5;32m").?);
        try t.expectEqual(40 * 16, std.mem.count(u8, out, "\u{10eeee}"));
    }
}

test "background settlement opens by Ctrl+O and collapses by click without changing the focused task" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var path: [128]u8 = undefined;
    try c.update(.{ .background_result = .{ .result = .{ .id = "bg-2-1-1", .origin_head = @fromBackingInt(7), .branch_ref = "", .status = .signaled, .signal = 15, .exit_code = null, .observed_bytes = 5, .saved_bytes = 5, .duration_ms = 9000, .archive = try m.task.archivePath(&path, "bg-2-1-1"), .log_incomplete = false } } });
    try c.paint();
    try t.expect(c.find("Background(bg-2-1-1) (Ctrl+O to expand)") != null and c.find("origin #7") == null and c.find("signal 15") != null);
    const link = c.find("/pager bg-2-1-1").?;
    const hit = c.hits.current().at(.{ .row = link.y, .col = link.x, .button = .left, .kind = .press }).?;
    try t.expectEqualDeep(Hit.Target.command(.pager, .{ .epoch = 2, .call = 1, .op = 1 }), hit.target);
    try c.send("\x0f");
    try t.expect(c.find("origin #7") != null and c.find("saved 5/5 B") != null);
    try c.click("Ctrl+O to collapse");
    try t.expect(c.find("origin #7") == null and c.find("Ctrl+O to expand") != null);
}

test "a click on a settlement card opens its pager and keeps the draft, its paste and the history" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var env: TestEngine = undefined;
    try env.init(&c, .agent);
    defer env.deinit();
    const path = try env.archive(c.arena.allocator(), "bg-2-1-1", "done\n");
    try c.update(.{ .background_result = .{ .result = .{ .id = "bg-2-1-1", .origin_head = @fromBackingInt(7), .branch_ref = "", .status = .exited, .exit_code = 0, .observed_bytes = 5, .saved_bytes = 5, .duration_ms = 9000, .archive = path, .log_incomplete = false } } });
    const e = &c.app.editor;
    try e.remember(t.allocator, "earlier");
    const lines = comptime repeated("line\n", 20);
    for ([_][]const u8{ "draft \x1b[200~", &lines, "\x1b[201~ tail\x1b[D" }) |bytes| try c.send(bytes);
    const draft = try c.arena.allocator().dupe(u8, e.bytes.items);
    const cursor = e.cursor;
    try t.expect(e.pastes.items.len == 1 and cursor == draft.len - 1);
    try c.click("/pager bg-2-1-1");
    try t.expect(c.app.overlay != null and c.app.overlay.? == .pager);
    try t.expectEqualStrings(draft, e.bytes.items);
    try t.expect(e.cursor == cursor and e.pastes.items.len == 1);
    try t.expectEqualStrings(&lines, e.pastes.items[0].bytes);
    try t.expect(e.history.items.len == 1);
}

test "the dock returns while a bottom panel covers the Progress pane" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const ui = &c.app.view;
    c.width = 121;
    // Four tasks: the heading stays above the eight rows of /effort.
    const task = runningTask("bg-9-1-1", 120, "make");
    try tasks_view.setTasks(ui, .{ .rows = &.{ task, task, task, task }, .total = 4 });
    try c.send("\x14");
    try t.expect(ui.progressPane() and c.find("  Background  4 running") == null);
    c.app.overlay = .{ .model = .{
        .arena = .init(t.allocator),
        .versions = @splat(null),
        .form = try @import("panel/model.zig").Form.init(&.{.{ .model = "m", .notes = null, .levels = .full, .effort = .low, .price = null, .context_window = 0, .context_budget = 0, .max_tokens = null }}, "m", "m", .low, .effort),
    } };
    try c.paint();
    try t.expect(ui.progressPane() and c.find("  Background  4 running") != null);
    c.app.closeOverlay();
    try c.paint();
    try t.expect(c.find("Tab chat") != null and c.find("  Background  4 running") == null);
}

test "Progress at 121 suppresses only the dock, preserves the chat layout and selection even following main" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    const ui = &c.app.view;
    c.width = 121;
    try fill(&c, 60);
    try ui.todo.update(ui.a, "- [>] build\n- [ ] test", ui.now());
    try tasks_view.setTasks(ui, .{ .rows = &.{runningTask("bg-9-1-1", 120, "make")}, .total = 1 });
    ui.steering.len = 1;
    ui.steering.items[0].id = 3;
    ui.queued = 1;
    try c.paint();
    try t.expect(c.find("Plan  ") != null and c.find("Background  ") != null);
    try c.click("Ctrl+T");
    try t.expect(ui.progressPane() and c.app.overlay == null and !ui.ui.pane.?.chat_focused and !c.vx.screen.cursor_vis and c.find("Tab chat") != null);
    try t.expectEqual(63, ui.chatCols(c.width));
    try t.expectEqualStrings("│", c.vx.window().readCell(63, 1).?.char.grapheme);
    try t.expect(c.find("queued #3").?.x < 63);
    for (0..rows) |y| {
        const left = try c.line(@intCast(y));
        for ([_][]const u8{ "Plan  ", "Background", "todo 0/2", "bg 1", "Ctrl+T" }) |duplicate| {
            if (std.mem.find(u8, left, duplicate)) |at| try t.expect(theme.width(left[0..at]) > 63);
        }
    }
    try c.send("o");
    try t.expect(c.app.visibleProgress().?.follow);
    const at = c.find("row 050").?;
    try c.mouse(0, at.x, at.y, false);
    try c.mouse(32, at.x + 6, at.y + 1, false);
    const key = ui.ui.layout.?.key;
    for (0..3) |_| {
        try c.paint();
        try t.expect(ui.current(&ui.ui.chat) and ui.ui.chat.selection.range != null and selected(&c, at.x, at.y));
        try t.expectEqualDeep(key, ui.ui.layout.?.key);
    }
    try t.expectEqualStrings("row 050 word\nrow 051", try release(&c, at.x + 6, at.y + 1));
    try t.expect(c.find("Tab progress") != null and c.vx.screen.cursor_vis);
    try c.send("draft\x1b[200~ pasted\x1b[201~");
    try t.expectEqualStrings("draft pasted", c.app.editor.bytes.items);
    try c.send("\x14");
    try t.expect(ui.ui.pane == null and c.app.overlay == null and c.find("Plan  ") != null);
    for ([_][]const u8{ "\x14\x0f", "\x14" }) |seq| {
        try c.send(seq);
        try t.expect(c.app.overlay.? == .transcript and ui.progressPane());
    }
    try c.send("q");
    try t.expect(ui.progressPane() and c.find("Tab chat") != null);
    try c.send("\x14");
    try t.expect(ui.ui.pane == null and c.app.overlay == null);
}

test "Progress moves across 121 without resetting its page, folds, selected task or secondary mode" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    c.width = 120;
    const ui = &c.app.view;
    const task = runningTask("bg-2-1-1", 30, "");
    try tasks_view.setTasks(ui, .{ .rows = &.{task}, .total = 1 });
    try ui.todo.update(ui.a, "- [ ] test", 0);
    ui.can_task = true;
    try fill(&c, 50);
    try c.send("\x14\rd2x");
    try t.expect(c.app.overlay.? == .progress and ui.ui.pane == null);
    const panel = c.app.visibleProgress().?;
    try t.expect(ui.todo.collapsed and panel.show_done and panel.confirm != null);
    panel.cursor = 100;
    panel.depth = 1;
    panel.pages[0] = 0;
    ui.task_cursor = 100;
    ui.window_cursor = 100;
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    for ([_]u16{ 121, 120, 160 }) |width| {
        c.width = width;
        try c.paint();
        try t.expectEqual(width >= 121, ui.progressPane());
        const p = c.app.visibleProgress().?;
        try t.expect(ui.todo.collapsed and p.show_done and p.cursor == 100 and p.depth == 1 and p.pages[0] == 0);
        try t.expectEqualDeep(task.id, p.current.?);
        try t.expectEqualDeep(task.id, p.confirm.?);
        if (width == 120) try t.expect(ui.ui.chat.anchor != null);
    }
    try c.esc();
    try t.expect(ui.progressPane() and c.app.visibleProgress().?.confirm == null);
    try c.send("o");
    for ([_]u16{ 110, 130 }) |width| {
        c.width = width;
        try c.paint();
        try t.expectEqual(width >= 121, ui.progressPane());
        if (width < 121) try t.expect(c.app.overlay.? == .progress);
        try t.expect(c.app.visibleProgress().?.follow);
    }
    try c.send("\x14");
    try t.expect(ui.ui.pane == null and ui.task_cursor == 0);
}

test "Progress and Reader replace each other, wheel stays local and the left draft keeps completion" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = try readerFile(&c, "notes", "compiler notes");
    defer tmp.cleanup();
    c.width = 140;
    const ui = &c.app.view;
    try fill(&c, 60);
    try ui.todo.update(ui.a, &repeated("- [ ] task\n", 30), 0);
    try c.send("/open notes\r");
    try t.expect(ui.ui.pane.?.content == .reader);
    const generation = c.app.opened.load(.monotonic);
    try c.send("\x14");
    try t.expect(ui.progressPane() and generation < c.app.opened.load(.monotonic));
    const top = ui.ui.chat.selection.port.top;
    try c.mouse(64, 4, 6, false);
    try t.expectEqual(top - 3, ui.ui.chat.selection.port.top);
    try t.expect(!ui.ui.pane.?.chat_focused);
    try c.send("\t");
    try c.mouse(65, 100, 5, false);
    try t.expect(ui.ui.pane.?.chat_focused and c.app.visibleProgress().?.list.top == 3);
    try c.send("/the\t");
    try t.expect(std.mem.startsWith(u8, c.app.editor.bytes.items, "/theme") and ui.ui.pane.?.chat_focused);
    try c.send("\x15/open notes\r");
    try t.expect(ui.ui.pane.?.content == .reader and ui.task_cursor == 0);
}

test "Progress routes cancellation only on keyboard confirmation and leaves busy chat Esc alone" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var env: TestEngine = undefined;
    try env.init(&c, .advisor);
    defer env.deinit();
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    const ui = &c.app.view;
    try t.expect(ui.can_task);
    var task = runningTask("bg-8-1-1", 30, "build");
    task.start_ms = 0;
    try tasks_view.setTasks(ui, .{ .rows = &.{task}, .total = 1 });
    c.width = 121;
    try c.update(.{ .status = .{ .working = .{} } });
    try c.paint();
    try c.send("\x14\t\x1b");
    try c.expire();
    try t.expect(ui.progressPane() and ui.ui.pane.?.chat_focused and try env.pop() == .cancel);
    try c.send("\t2");
    try t.expect(c.find("x cancel") != null);
    try c.send("x");
    try t.expect(c.find("Cancel bg-8-1-1") != null);
    for ([_][]const u8{ "Enter confirm", "bg-8-1-1" }) |target| {
        try c.click(target);
        try t.expect(env.engine.queue.len == 0 and c.app.visibleProgress().?.confirm != null);
    }
    try c.esc();
    try t.expect(ui.progressPane() and c.app.visibleProgress().?.confirm == null);
    try c.send("x1");
    try t.expect(c.app.visibleProgress().?.confirm == null);
    try c.send("2x");
    ui.window[0].state = .cancel_requested;
    try c.send("\r");
    try t.expect(env.engine.queue.len == 0 and c.app.visibleProgress().?.confirm == null);
    ui.window[0].state = .staged;
    // No frame shows the prompt between these keys: none was painted, or the transcript was.
    try c.send("x\r");
    try t.expect(env.engine.queue.len == 0);
    for ([_][]const u8{ "x", "\x0f", "q\r" }) |keys| try c.send(keys);
    try t.expect(c.app.overlay == null and env.engine.queue.len == 0);
    try c.send("x");
    try c.send("\r");
    try t.expectEqualDeep(task.id, (try env.pop()).bg.cancel);
    try t.expect(env.engine.queue.len == 0 and c.find("x cancel") == null);
}

test "Progress pager returns to the same ID from either host, refreshes live >100-task windows and restores pane cursor" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var env: TestEngine = undefined;
    try env.init(&c, .advisor);
    defer env.deinit();
    const ui = &c.app.view;
    const path = try env.archive(c.arena.allocator(), "bg-7-2-1", "saved\nnot saved\n");
    try c.update(.{ .background_result = .{ .result = .{ .id = "bg-7-2-1", .origin_head = @fromBackingInt(7), .branch_ref = "", .status = .exited, .exit_code = 0, .observed_bytes = 6, .saved_bytes = 6, .duration_ms = 2500, .archive = path, .log_incomplete = false } } });
    const Step = struct { open: ?[]const u8, back: ?[]const u8 };
    for ([_]u16{ 120, 121 }) |width| {
        c.width = width;
        try c.paint();
        try c.send("\x14d2");
        const id = c.app.visibleProgress().?.current.?;
        for ([_]Step{
            .{ .open = "\r", .back = "\x1b" },
            .{ .open = "p", .back = "b" },
            .{ .open = "\r", .back = "\x7f" },
            .{ .open = null, .back = null },
        }) |step| {
            if (step.open) |open| try c.send(open) else {
                const at = c.find("bg-7-2-1").?;
                try c.clickAt(if (width < 121) at.x else 75, if (width < 121) at.y else 4);
            }
            try t.expect(c.app.overlay != null and c.app.overlay.? == .pager and c.find("← Progress") != null and c.find("not saved") == null);
            if (step.back) |back| {
                try c.send(back);
                try c.expire();
            } else try c.click("← Progress");
            try t.expectEqual(width >= 121, ui.progressPane());
            const p = c.app.visibleProgress().?;
            try t.expect(p.show_done and p.selected == 1);
            try t.expectEqualDeep(id, p.current.?);
            if (width == 121) try t.expect(!ui.ui.pane.?.chat_focused);
        }
        try c.send("pq");
        try t.expect(c.app.overlay == null and ui.ui.pane == null);
    }
    // At >=121 cols: row-0 back click bypasses find, coalesced b+\t restores side pane, refused /pager keeps draft.
    c.width = 121;
    try c.paint();
    try c.send("\x14d2p/find");
    try c.click("← Progress");
    try t.expect(ui.progressPane() and c.app.overlay == null);
    try c.send("p");
    try t.expect(c.app.overlay.? == .pager);
    try c.send("b\tdraft");
    try t.expect(ui.progressPane() and ui.ui.pane.?.chat_focused);
    try t.expectEqualStrings("draft", c.app.editor.bytes.items);
    try c.send("\x15/pager bg-999-1-1\r");
    try t.expect(c.app.overlay == null);
    try t.expectEqualStrings("/pager bg-999-1-1", c.app.editor.bytes.items);
    // Live /pager refreshes across >100-task windows and restores the pane cursor on close.
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    const live_path = try env.archive(c.arena.allocator(), "bg-1-1-1", "hello\n");
    var task = runningTask("bg-1-1-1", 30, "");
    task.slot = 105;
    task.progress = .{ .saved_bytes = 6, .observed_bytes = 6 };
    c.app.visibleProgress().?.cursor = 100;
    ui.task_cursor = 100;
    try tasks_view.setTasks(ui, .{ .cursor = 100, .rows = &.{task}, .total = 106, .version = 1 });
    try c.send("\x15/pager bg-1-1-1\r");
    try t.expect(c.app.overlay.? == .pager and ui.task_cursor == 105);
    try t.expectEqual(@as(u32, 105), (try env.pop()).task_window);
    try env.tmp.dir.writeFile(t.io, .{ .sub_path = live_path, .data = "hello\nworld\n" });
    task.progress = .{ .saved_bytes = 12, .observed_bytes = 12 };
    const Worker = @import("worker.zig").Worker(App);
    Worker.observeTasks(&c.app, .{ .cursor = 105, .rows = &.{task}, .total = 106, .version = 2 });
    c.app.poll_at = 0;
    try Worker.pollTasks(&c.app, 2000);
    try c.paint();
    try t.expect(c.find("world") != null);
    try c.send("q");
    try t.expect(c.app.overlay == null and ui.progressPane() and ui.task_cursor == 100);
    try t.expectEqual(@as(u32, 100), (try env.pop()).task_window);
}
