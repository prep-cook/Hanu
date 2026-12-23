//! Images in the composer: pasted paths, chips, sending, refusals and the sent cell.

const std = @import("std");
const t = std.testing;
const Io = std.Io;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const App = @import("app.zig");
const image_input = @import("image_input.zig");
const Images = image_input.Input(App);
const Commands = @import("commands.zig").Commands(App);
const Worker = @import("worker.zig").Worker(App);
const Editor = @import("editor.zig").Editor;
const Frame = @import("frame.zig").Frame(App);
const chrome = @import("chrome.zig");
const theme = @import("theme.zig");
const app_test = @import("app_test.zig");

const png = "\x89PNG\r\n\x1a\n";
const jpeg = "\xff\xd8\xff\xe0";

/// A directory of files, and an app over a runtime that stops before any request.
const Rig = struct {
    tmp: t.TmpDir,
    ar: std.heap.ArenaAllocator,
    dir: []const u8,
    env: std.process.Environ.Map,
    engine: rt,
    s: App,
    sent: ?struct { text: []const u8, images: []const m.Image } = null,

    fn init(r: *Rig) !void {
        r.* = .{ .tmp = t.tmpDir(.{}), .ar = .init(t.allocator), .dir = undefined, .env = undefined, .engine = undefined, .s = undefined };
        const a = r.ar.allocator();
        r.dir = try r.tmp.dir.realPathFileAlloc(t.io, ".", a);
        r.env = .init(a);
        for ([_][2][]const u8{ .{ "my shot.png", png ++ "a" }, .{ "it's.txt", jpeg }, .{ "note.png", "text" } }) |file|
            try r.tmp.dir.writeFile(t.io, .{ .sub_path = file[0], .data = file[1] });
        r.engine = try rt.init(t.allocator, t.io, r.tmp.dir, &r.env, "/", .{
            .interactive = true,
            .link = .{ .url = "http://fixture.invalid", .key = "fixture" },
            .session_id = "test",
            .model = "m",
        }, false, .{ .ptr = r, .receive = receive });
        r.s = app_test.testApp(&r.engine);
        r.s.view.home_dir = r.dir;
    }

    fn receive(ptr: *anyopaque, e: rt.Report) !void {
        const r: *Rig = @ptrCast(@alignCast(ptr));
        if (e == .user_images) {
            const a = r.ar.allocator();
            const images = try a.dupe(m.Image, e.user_images.images);
            for (images) |*image| image.blob = try a.dupe(u8, image.blob);
            r.sent = .{ .text = try a.dupe(u8, e.user_images.text), .images = images };
        }
        if (e == .connecting) return error.StopBeforeTransport;
    }

    fn finish(r: *Rig) void {
        r.s.worker.?.await(t.io);
        r.s.worker = null;
    }

    fn deinit(r: *Rig) void {
        Worker.stop(&r.s);
        r.s.view.deinit();
        r.engine.deinit();
        r.ar.deinit();
        r.tmp.cleanup();
    }

    /// Paste `text` with every `@` as the directory, then type `keys`.
    fn paste(r: *Rig, text: []const u8, keys: []const u8) !void {
        const a = r.ar.allocator();
        try r.s.decoder.feed(&r.s, try a.print("\x1b[200~{s}\x1b[201~{s}", .{ try std.mem.replaceOwned(u8, a, text, "@", r.dir), keys }));
    }

    fn draft(r: *Rig) ![]const u8 {
        return try r.s.editor.expand(r.ar.allocator()) orelse r.s.editor.bytes.items;
    }

    fn big(r: *Rig, name: []const u8, size: u64) !void {
        const file = try r.tmp.dir.createFile(t.io, name, .{});
        defer file.close(t.io);
        try file.writeStreamingAll(t.io, png);
        try file.setLength(t.io, size);
    }
};

test "a paste becomes chips only if it names PNG or JPEG files and nothing else" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", "pipe" }, .cwd = .{ .dir = r.tmp.dir } });
    _ = try fifo.wait(t.io);
    const url = try std.mem.replaceOwned(u8, r.ar.allocator(), r.dir, "/", "%2F");
    for ([_]struct { []const u8, []const u8 }{
        .{ "@/my shot.png", "a" },
        .{ "@/my\\ shot.png  \n", "a" },
        .{ "'@/my shot.png'", "a" },
        .{ "\"@/my shot.png\"", "a" },
        .{ "file://@/my%20shot.png", "a" },
        .{ "file://localhost@/my%20shot.png", "a" },
        .{ try r.ar.allocator().print("file:///{s}/it%27s.txt", .{url[3..]}), "j" },
        .{ "~/my\\ shot.png", "a" },
        .{ "@/it\\'s.txt '@/it'\\''s.txt' \"@/my shot.png\"", "jja" },
        .{ "@/it's.txt\r\n\n@/my shot.png\n", "ja" },
    }) |case| {
        try r.paste(case[0], "");
        const files = try r.s.editor.images(r.ar.allocator());
        try t.expectEqual(case[1].len, files.len);
        for (case[1], files) |kind, bytes| try t.expectEqualStrings(if (kind == 'a') png ++ "a" else jpeg, bytes);
        r.s.editor.clear(r.s.a);
    }
    for ([_][]const u8{
        "@/note.png",
        "@/my shot.png and more",
        "see @/my\\ shot.png",
        "@/my\\ shot.png @/note.png",
        "@/my\\ shot.png\n@/gone.png",
        "'@/my shot.png",
        "file://host@/my%20shot.png",
        "file://@/my%20shot.png%00",
        "@",
        "@/pipe",
        "/dev/null",
        " \n ",
        "@/" ++ @as([256]u8, @splat('x')),
        "@/my shot.png" ++ @as([4096]u8, @splat(' ')),
    }) |text| {
        try r.paste(text, "");
        try t.expect(!r.s.editor.hasImage());
        try t.expectEqualStrings(try std.mem.replaceOwned(u8, r.ar.allocator(), text, "@", r.dir), try r.draft());
        r.s.editor.clear(r.s.a);
    }
    // A command takes the path itself.
    for ([_][]const u8{ "! file ", "/image " }) |command| {
        try r.s.decoder.feed(&r.s, command);
        try r.paste("@/my shot.png", "");
        try t.expect(std.mem.endsWith(u8, try r.draft(), "/my shot.png"));
        r.s.editor.clear(r.s.a);
    }
}

test "an image over 10 MiB, or images over 16 MiB, leave the draft as it was" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const words = &@import("i18n.zig").of(.en).images;
    try r.big("full.png", m.Image.max_bytes);
    try r.big("over.png", m.Image.max_bytes + 1);
    try r.big("rest.png", m.Image.max_replay - m.Image.max_bytes);
    try r.paste("@/over.png", "x");
    try t.expectEqualStrings("x", try r.draft());
    try r.paste("@/over.png", "");
    try t.expectEqualStrings(words.too_large, r.s.view.hint.items);
    try r.paste("@/full.png @/full.png", "");
    try t.expectEqualStrings(words.too_many, r.s.view.hint.items);
    try r.paste("@/full.png", "");
    try r.paste("@/full.png", "");
    try t.expectEqualStrings(words.too_many, r.s.view.hint.items);
    try r.paste("@/rest.png", "");
    try t.expectEqualStrings("x[Image #1][Image #2]", try r.draft());
    // Undo can bring back what a draft deletes, up to 64 MiB of it.
    r.s.editor.clear(r.s.a);
    for (0..7) |i| {
        try r.paste("@/full.png", "");
        try t.expectEqual(i < 6, r.s.editor.hasImage());
        try r.s.decoder.feed(&r.s, "\x15");
    }
}

test "keys typed while a slow file is read follow its chip, or the text once the wait ends" {
    const Slow = struct {
        var ms: i64 = 0;
        fn stat(ptr: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            try Io.sleep(t.io, .fromMilliseconds(ms), .awake);
            return t.io.vtable.dirStatFile(ptr, dir, path, options);
        }
    };
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var vtable = t.io.vtable.*;
    vtable.dirStatFile = Slow.stat;
    r.s.io = .{ .userdata = t.io.userdata, .vtable = &vtable };
    Slow.ms = 50;
    try r.paste("@/my shot.png", " ab");
    try t.expectEqualStrings("[Image #1] ab", try r.draft());
    Slow.ms = 60_000;
    for (0..2) |_| {
        r.s.editor.clear(r.s.a);
        const start = r.s.view.now();
        try r.paste("@/my shot.png", " ab");
        try t.expect(std.mem.endsWith(u8, try r.draft(), "/my shot.png ab"));
        try t.expect(r.s.view.now() - start < 10_000);
        r.s.reading.?.used += 1;
    }
    try t.expectEqual(2, r.s.reading.?.used); // the second paste left the first one's read alone
}

/// One image for each byte of `names`.
fn attach(e: *Editor, names: []const u8) !void {
    var files: [2][]u8 = undefined;
    for (names, files[0..names.len]) |name, *bytes| bytes.* = try t.allocator.dupe(u8, &.{name});
    try t.expect(try e.attach(t.allocator, files[0..names.len]));
}

fn press(e: *Editor, text: []const u8) !void {
    const Sink = struct {
        e: *Editor,
        pub fn event(s: *@This(), ev: @import("decoder.zig").Event) !void {
            if (ev == .key) _ = try s.e.press(t.allocator, ev.key.k, false, false, 0);
        }
    };
    var sink: Sink = .{ .e = e };
    var d: @import("decoder.zig").Decoder = .{};
    try d.feed(&sink, text);
}

fn expectDraft(e: *Editor, text: []const u8, names: []const u8) !void {
    const full = try e.expand(t.allocator);
    defer if (full) |b| t.allocator.free(b);
    try t.expectEqualStrings(text, full orelse e.bytes.items);
    const got = try e.images(t.allocator);
    defer t.allocator.free(got);
    try t.expectEqual(names.len, got.len);
    for (names, got) |name, bytes| try t.expectEqualStrings(&.{name}, bytes);
    try t.expectEqual(e.extraIn(e.bytes.items), e.extra);
}

test "a chip moves, deletes, kills, yanks and undoes as one unit, numbered by its place" {
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    try press(&e, "ab\x1b[D");
    try attach(&e, "12");
    try expectDraft(&e, "a[Image #1] [Image #2]b", "12");
    try press(&e, "\x1b[D\x1b[D\x1b[D");
    try t.expectEqual(1, e.cursor);
    try press(&e, "\x1b[3~");
    try expectDraft(&e, "a [Image #1]b", "2");
    try press(&e, "\x1f");
    try expectDraft(&e, "a[Image #1] [Image #2]b", "12");
    // Moved behind the second one, the first becomes the second.
    try press(&e, "\x05\x17\x01\x19\x19");
    try expectDraft(&e, "[Image #1]b[Image #2]ba[Image #3] ", "221");
    try press(&e, "\x17\x19\x1by");
    try expectDraft(&e, "[Image #1]ba[Image #2] ", "21");
    try press(&e, "\x1f");
    try expectDraft(&e, "a[Image #1] ", "1");
    try press(&e, "\x05\x15");
    try expectDraft(&e, "", "");
    // A yank in the next draft leaves no chip without its image.
    e.clear(t.allocator);
    try attach(&e, "3");
    try press(&e, "\x1f");
    try expectDraft(&e, "", "");
    try attach(&e, "3");
    try press(&e, "\x19\x1by");
    try t.expectEqual(1, e.chips(e.bytes.items.len));
    try t.expect(std.mem.find(u8, e.bytes.items, "b") != null);
}

test "a chip is as wide as its label for the caret, in every language" {
    var e: Editor = .{};
    defer e.deinit(t.allocator);
    for (std.enums.values(m.Language)) |lang| {
        e.clear(t.allocator);
        e.lang = lang;
        try press(&e, "0123456789abcdef\x1b\r");
        try attach(&e, "1");
        var buf: [32]u8 = undefined;
        const width = theme.width(image_input.label(&buf, lang, 1));
        try press(&e, "\x1b[A");
        try t.expectEqual(width, e.cursor);
    }
}

test "Enter sends the text with labels and the images in chip order; history keeps the text alone" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.s.view.lang = .@"zh-TW";
    try r.paste("@/my shot.png", " why?\x01");
    try r.paste("@/it's.txt", " \r");
    r.finish();
    try t.expectEqualStrings("[圖片 #1] [圖片 #2] why?", r.sent.?.text);
    try t.expectEqualDeep(@as([]const m.Image, &.{ try .init(r.ar.allocator(), jpeg), try .init(r.ar.allocator(), png ++ "a") }), r.sent.?.images);
    try t.expectEqual(0, r.s.editor.bytes.items.len);
    try t.expectEqualStrings("why?", r.s.editor.history.items[0]);
    // A draft of chips alone is a message, and leaves nothing to recall. So is one that starts like a command.
    for ([_][]const u8{ "\r", "\x01/exit \r", "\x01!ls \r" }) |rest| {
        r.sent = null;
        try r.paste("@/it's.txt", rest);
        r.finish();
        try t.expect(r.sent.?.images.len == 1 and !r.s.quitting);
    }
    try t.expectEqual(3, r.s.editor.history.items.len);
}

test "a refused draft keeps its text and images" {
    const words = &@import("i18n.zig").of(.en).images;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const s = &r.s;
    try r.paste("@/my shot.png", " now");
    s.worker = .{ .any_future = null, .result = {} };
    try s.decoder.feed(s, "\r");
    try t.expectEqualStrings(words.busy, s.view.hint.items);
    s.view.status = .working;
    const a = r.ar.allocator();
    const win = try Frame.sheet(a, 120, 16);
    try chrome.render(&s.view, a, win, &s.editor);
    for (0..16) |y| try t.expect(std.mem.find(u8, try app_test.screenRow(a, win, @intCast(y)), "Enter queue") == null);
    s.worker = null;
    // The images already sent count too.
    const old = try a.alloc(u8, m.Image.max_replay);
    @memset(old, 0);
    var images: [2]m.Image = undefined;
    for ([_][]u8{ old[0..m.Image.max_bytes], old[m.Image.max_bytes..] }, &images) |bytes, *image| {
        @memcpy(bytes[0..png.len], png);
        _ = try r.engine.session.putBlob(bytes);
        image.* = try .init(a, bytes);
    }
    _ = try r.engine.session.commit(try r.engine.session.begin(a, .human), &.{ .{ .user_message = .{ .text = "old", .images = &images } }, .{ .model_turn = .{} } }, 0);
    try s.decoder.feed(s, "\r");
    try t.expectEqualStrings(words.session, s.view.hint.items);
    try t.expectEqualStrings("[Image #1] now", try r.draft());
}
