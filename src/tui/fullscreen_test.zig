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

test "command hints run their commands and a task row opens its log" {
    var c: Chat = undefined;
    try c.init();
    defer c.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var engine = try rt.init(t.allocator, t.io, tmp.dir, &env, "/", .{
        .interactive = true,
        .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
        .session_id = "test",
        .model = "m",
    }, false, .{});
    defer engine.deinit();
    c.app.engine = &engine;
    c.app.worker = .{ .any_future = null, .result = {} };
    defer c.app.worker = null;
    defer engine.clearInputs();
    try c.update(.{ .status = .{ .working = .{} } });
    var task: rt.TaskView = .init("bg-3-1-1", 60);
    task.state = .running;
    task.start_ms = c.app.view.now();
    task.preview("make");
    c.app.view.tasks[0] = task;
    c.app.view.steering = .{ .len = 1 };
    c.app.view.steering.items[0].id = 7;
    try c.paint();

    try c.click("/bg to manage");
    const Case = struct { []const u8, std.meta.Tag(rt.Command) };
    try t.expectEqual(.bg, std.meta.activeTag(engine.queue.popCommandMatching(t.io, .all).?.data.command));
    for ([_]Case{ .{ "/context", .inspect }, .{ "Esc to interrupt", .cancel } }) |case| {
        try c.click(case[0]);
        const got = engine.queue.popCommandMatching(t.io, .all) orelse return error.NotPosted;
        defer got.release(t.allocator);
        try t.expectEqual(case[1], std.meta.activeTag(got.data.command));
    }
    try c.click("Alt+↑ edit"); // the engine has no such input: the key says so
    try t.expect(c.find("queue") != null);

    // Only typing the command cancels a task.
    try c.click("/bg cancel");
    try t.expect(engine.queue.popCommandMatching(t.io, .all) == null);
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
    engine.queue.movable = call.token;
    try c.mouse(0, at.x, at.y, true);
    try t.expect(engine.queue.popCommandMatching(t.io, .all) == null);
    try c.click("Ctrl+B");
    const got = engine.queue.popCommandMatching(t.io, .all) orelse return error.NotPosted;
    defer got.release(t.allocator);
    try t.expectEqualDeep(call.token, got.data.command.move_to_background);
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
