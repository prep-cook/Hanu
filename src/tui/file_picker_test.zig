//! The `@` list in the composer: opening, keys, clicks, late scans and what never opens it.

const std = @import("std");
const v = @import("vaxis");
const t = std.testing;
const mem = std.mem;
const rt = @import("hanu_runtime");
const App = @import("app.zig");
const Files = @import("file_picker.zig").Input(App);
const Worker = @import("worker.zig").Worker(App);
const Frame = @import("frame.zig").Frame(App);
const Hit = @import("hit.zig");
const chrome = @import("chrome.zig");
const i18n = @import("i18n.zig");
const kit = @import("ui.zig");

/// An app in a repository of its own, painted on a sheet.
const Rig = struct {
    tmp: t.TmpDir,
    ar: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    engine: rt,
    s: App,
    win: v.Window = undefined,
    cols: u16 = 80,
    rows: u16 = 24,

    fn init(r: *Rig) !void {
        r.* = .{ .tmp = t.tmpDir(.{ .iterate = true }), .ar = .init(t.allocator), .env = undefined, .engine = undefined, .s = undefined };
        const a = r.ar.allocator();
        r.env = .init(a);
        try r.env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
        for ([_][]const u8{ "work/src", "work/data", "work/docs/taxes", "state" }) |dir| try r.tmp.dir.createDirPath(t.io, dir);
        for ([_][]const u8{ "src/tax.zig", "src/tax_test.zig", "data/tax-rates.json", "docs/syntax.md", "docs/taxes/2026.md", "!run me" }) |name|
            try r.tmp.dir.writeFile(t.io, .{ .sub_path = try a.print("work/{s}", .{name}), .data = "" });
        const init_git = try std.process.run(a, t.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .path = try r.tmp.dir.realPathFileAlloc(t.io, "work", a) }, .environ_map = &r.env });
        try t.expect(init_git.term.success());
        const state = try r.tmp.dir.openDir(t.io, "state", .{ .iterate = true });
        defer state.close(t.io);
        r.engine = try rt.init(t.allocator, t.io, state, &r.env, "/", .{
            .interactive = true,
            .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
            .session_id = "test",
            .model = "m",
        }, false, .{ .ptr = r, .receive = receive });
        r.s = @import("app_test.zig").testApp(&r.engine);
        try r.at("work");
    }

    fn receive(_: *anyopaque, e: rt.Report) !void {
        if (e == .connecting) return error.StopBeforeTransport;
    }

    fn at(r: *Rig, dir: []const u8) !void {
        r.s.view.cwd.clearRetainingCapacity();
        try r.s.view.cwd.appendSlice(t.allocator, try r.tmp.dir.realPathFileAlloc(t.io, dir, r.ar.allocator()));
    }

    fn deinit(r: *Rig) void {
        Worker.stop(&r.s);
        r.s.view.deinit();
        r.engine.deinit();
        r.ar.deinit();
        r.tmp.cleanup();
    }

    /// One turn of the TTY loop.
    fn paint(r: *Rig) !void {
        try Files.update(&r.s, false);
        r.win = try Frame.sheet(r.ar.allocator(), r.cols, r.rows);
        if (r.s.hits) |hits| r.s.view.ui.hits = hits.begin(r.win, r.s.opened.load(.monotonic));
        defer r.s.view.ui.hits = null;
        try chrome.render(&r.s.view, r.ar.allocator(), r.win, &r.s.editor);
        if (r.s.hits) |hits| hits.publish();
    }

    fn input(r: *Rig, keys: []const u8) !void {
        try r.s.decoder.feed(&r.s, keys);
        try r.paint();
    }

    fn typed(r: *Rig, keys: []const u8) !void {
        try r.input(keys);
        while (r.s.scan) |job| {
            try job.done.wait(t.io);
            try r.paint();
        }
    }

    fn row(r: *Rig, y: u16) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var x: u16 = 0;
        while (x < r.win.width) {
            const cell = r.win.readCell(x, y).?;
            try text.appendSlice(r.ar.allocator(), cell.char.grapheme);
            x += @max(1, cell.char.width);
        }
        return mem.trimEnd(u8, text.items, " ");
    }

    fn top(r: *Rig) u16 {
        return r.win.height - 4 - r.s.view.ui.popup_rows;
    }

    fn draft(r: *Rig, want: []const u8) !void {
        try t.expectEqualStrings(want, r.s.editor.bytes.items);
    }

    fn open(r: *Rig, want: bool) !void {
        try t.expectEqual(want, Files.shown(&r.s) != null);
    }
};

test "typing @ lists paths, narrows them and inserts the plain path" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const s = &r.s;
    try r.typed("把稅率表移到 @tax");
    const list = [_][]const u8{ "❯ src/tax.zig", "  src/tax_test.zig", "  data/tax-rates.json", "  docs/taxes/", "  docs/syntax.md", "  docs/taxes/2026.md" };
    for (list, 1..) |want, i| try t.expectEqualStrings(want, try r.row(r.top() + @as(u16, @intCast(i))));
    try t.expectEqualStrings("↑/↓ select · Tab or Enter insert · Esc close", mem.trimStart(u8, try r.row(r.top()), " "));
    const pal = s.view.palette();
    const y = r.top() + 1;
    try t.expectEqual(pal.subtle, r.win.readCell(2, y).?.style.fg);
    try t.expectEqual(pal.focus, r.win.readCell(6, y).?.style.fg);
    try t.expect(r.win.readCell(6, y).?.style.bold and !r.win.readCell(6, y + 1).?.style.bold);
    try t.expectEqual(pal.selection_bg, r.win.readCell(70, y).?.style.bg);
    try t.expectEqual(pal.text, r.win.readCell(6, y + 1).?.style.fg);
    // The Enter of the list is not the one that sends.
    try t.expect(mem.find(u8, try r.row(r.win.height - 1), "Enter") == null);
    try r.input("\x1b[B\t");
    try r.draft("把稅率表移到 src/tax_test.zig ");
    try r.open(false);
    try t.expect(s.view.ui.files.arena == null);
    // Undo takes the path back as one step.
    try r.input("\x1f");
    try r.draft("把稅率表移到 @tax");
    // Up wraps, and the space already there is used.
    s.editor.clear(s.a);
    try r.input(" 改\x1b[D\x1b[D");
    try r.typed("(@tax");
    try r.input("\x1b[A\r");
    try r.draft("(docs/taxes/2026.md 改");
    try t.expect(s.worker == null);
}

test "a leading ! name becomes ./ and quoted; it never runs" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.typed("@!");
    try r.input("\r");
    try r.draft("'./!run me' ");
    try t.expect(!r.s.editor.isCommand());
    // A command reads the rest of its line as the path.
    r.s.editor.clear(r.s.a);
    try r.typed("/open @run");
    try r.input("\t");
    try r.draft("/open !run me ");
}

test "Esc closes the list for the word, zero matches show none, and Enter then sends" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.typed("@ta");
    try r.open(true);
    try r.input("\x1b[27u");
    try r.open(false);
    try r.typed("x");
    try r.open(false);
    // The next word opens again.
    try r.typed(" @ta");
    try r.open(true);
    try r.typed("xyz");
    try r.open(false);
    try r.input("\x7f\x7f\x7f");
    try r.open(true);
    try r.input("zz");
    // The list these keys bring back has not been painted: Enter sends.
    try r.input("\x7f\x7f\r");
    try r.draft("");
    try t.expect(r.s.worker != null);
}

test "a paste, a recalled draft, an email address and a command do not open the list" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const s = &r.s;
    for ([_][]const u8{ "\x1b[200~see @tax\x1b[201~", "me@tax", "!cat @tax" }) |keys| {
        try r.typed(keys);
        try t.expect(s.scan == null);
        try r.open(false);
        try s.editor.remember(s.a, "old @tax");
        s.editor.clear(s.a);
    }
    try r.typed("\x1b[A");
    try r.draft("old @tax");
    try r.open(false);
    try r.typed("\x12tax\r");
    try r.open(false);
    // Typing in the pasted word opens it.
    s.editor.clear(s.a);
    try r.typed("\x1b[200~@ta\x1b[201~x");
    try r.open(true);
    // A chip ends the word and stays.
    try t.expect(try s.editor.attach(s.a, &.{try s.a.dupe(u8, "x")}));
    try r.open(false);
    try r.input("\x1b[D");
    try r.open(true);
    try r.input("\t");
    try t.expect(mem.startsWith(u8, s.editor.bytes.items, "src/tax.zig ") and s.editor.hasImage());
}

test "a key pressed before the next frame does not insert a path from the folder the shell left" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    for ([_][]const u8{ "\t", "\r" }) |k| {
        try r.at("work");
        r.s.editor.clear(r.s.a);
        try r.typed("@tax");
        try r.open(true);
        try r.at("work/src");
        try r.s.decoder.feed(&r.s, k);
        try r.draft("@tax");
        try r.typed("");
        try r.input(k);
        try r.draft("tax.zig ");
    }
}

test "a repository whose .git is a link is listed by Git" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.rename("work/.git", r.tmp.dir, "elsewhere", t.io);
    try r.tmp.dir.symLink(t.io, "../elsewhere", "work/.git", .{});
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = "work/.gitignore", .data = "tax_test.zig\n" });
    try r.at("work/src");
    try r.typed("@tax_");
    try r.open(false);
    try r.typed("\x15@tax");
    try r.open(true);
}

test "keys never wait for a scan; a result for an earlier word or folder is dropped" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const s = &r.s;
    // A Git that hangs until the test lets it answer.
    const a = r.ar.allocator();
    const dir = try r.tmp.dir.realPathFileAlloc(t.io, ".", a);
    try r.tmp.dir.createDirPath(t.io, "bin");
    const script = try a.print("#!/bin/sh\nwhile [ ! -e '{s}/go' ]; do /bin/sleep 0.01; done\nprintf 'tax-%s\\0' \"$(/bin/cat '{s}/go')\"\n", .{ dir, dir });
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = "bin/git", .data = script, .flags = .{ .permissions = .executable_file } });
    try r.env.put("PATH", try a.print("{s}/bin", .{dir}));
    try r.input("a @tax");
    try t.expect(s.scan != null);
    try r.draft("a @tax");
    try r.open(false);
    const first = s.scan.?;
    // Another word asks again and stops the first scan, without waiting for it.
    try r.input("\x15@ta");
    try t.expect(s.scan == first and first.stop.isSet());
    try first.done.wait(t.io);
    try r.paint();
    try t.expect(s.scan != null and s.scan.?.opening == s.view.ui.files.opening);
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = "go", .data = "one" });
    try r.typed("");
    try t.expectEqualStrings("❯ tax-one", try r.row(r.top() + 1));
    // The shell moved: the old paths go at once and the list is read again.
    try r.at("work/src");
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = "go", .data = "two" });
    try r.input("");
    try r.open(false);
    try r.typed("");
    try t.expectEqualStrings("❯ tax-two", try r.row(r.top() + 1));
    // Even a complete result is dropped if another word waits by then.
    s.editor.clear(s.a);
    try r.input("@t");
    try s.scan.?.done.wait(t.io);
    s.view.ui.files.opening += 1;
    try Files.update(s, false);
    try t.expectEqual(0, s.view.ui.files.paths.len);
    try r.typed("");
    try r.open(true);
    // Shutdown ends a scan that still hangs.
    try r.tmp.dir.deleteFile(t.io, "go");
    s.editor.clear(s.a);
    try r.input("@");
    try t.expect(s.scan != null);
}

test "a click inserts the painted path in fullscreen, and nothing once the list has moved on" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const s = &r.s;
    const hits = try r.ar.allocator().create(Hit);
    hits.* = .{};
    s.hits = hits;
    s.view.ui.fullscreen = true;
    try r.typed("see @tax");
    const y = r.top() + 2;
    const entry = hits.current().at(.{ .button = .left, .kind = .press, .row = y, .col = 5 }).?;
    try t.expect(entry.target.control == .path and s.view.ui.files.choose(entry.target));
    try r.input(try r.ar.allocator().print("\x1b[<0;6;{d}M\x1b[<0;6;{d}m", .{ y + 1, y + 1 }));
    try r.draft("see src/tax_test.zig ");
    try r.typed("@syn");
    try t.expect(!s.view.ui.files.choose(entry.target));
}

test "46 columns keep the keys and the end of a long path; a short window scrolls to the selection" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.cols = 46;
    try r.tmp.dir.createDirPath(t.io, "work/one/very/long/folder/name/that/does/not/fit");
    try r.tmp.dir.writeFile(t.io, .{ .sub_path = "work/one/very/long/folder/name/that/does/not/fit/taxonomy.md", .data = "" });
    for (std.enums.values(i18n.Language)) |lang| {
        r.s.view.lang = lang;
        r.s.editor.clear(r.s.a);
        try r.typed("@taxo");
        const shown = try r.row(r.top() + 1);
        try t.expect(mem.startsWith(u8, shown, "❯ …") and mem.endsWith(u8, shown, "/taxonomy.md"));
        try r.input("\x7f");
        const keys = i18n.of(lang).path_keys;
        try t.expect(mem.endsWith(u8, try r.row(r.top()), try mem.join(r.ar.allocator(), kit.glyph.sep, &keys)));
    }
    r.rows = 9;
    try r.input("\x1b[B\x1b[B\x1b[B");
    try t.expectEqual(3, r.s.view.ui.popup_rows);
    try t.expect(mem.startsWith(u8, try r.row(r.top() + 2), "❯"));
}
