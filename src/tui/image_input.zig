//! Images for the composer: a paste that names image files, a picture in the clipboard, and the images' labels.

const std = @import("std");
const m = @import("hanu_model");
const i18n = @import("i18n.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const mem = std.mem;

/// A longer paste is text. Nothing looks at the disk for it.
const path_limit = 4096;
/// How long a paste waits for its files. After that it is text.
const wait: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };
/// How long the programs that read the clipboard have together.
const clip_wait: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

pub fn free(a: A, list: []const []const u8) void {
    for (list) |bytes| a.free(bytes);
    a.free(list);
}

/// Image `n` of a message, as the draft shows it and the model reads it.
pub fn label(buf: *[32]u8, lang: m.Language, n: usize) []const u8 {
    return std.fmt.bufPrint(buf, "[{s} #{d}]", .{ i18n.of(lang).images.name, n }) catch unreachable;
}

/// Finds the labels of a sent message's images, in order and in any language.
pub const Labels = struct {
    text: []const u8,
    count: usize,
    n: usize = 0,
    at: usize = 0,

    /// The start and end of the next label.
    pub fn next(l: *Labels) ?[2]usize {
        while (l.n < l.count) {
            l.n += 1;
            var buf: [32]u8 = undefined;
            for (std.enums.values(m.Language)) |lang| {
                const text = label(&buf, lang, l.n);
                const start = mem.findPos(u8, l.text, l.at, text) orelse continue;
                l.at = start + text.len;
                return .{ start, l.at };
            }
        }
        return null;
    }
};

/// `text` for the input history, which keeps no images. Each label goes with the space after it.
pub fn withoutLabels(a: A, text: []const u8, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var found: Labels = .{ .text = text, .count = count };
    var at: usize = 0;
    while (found.next()) |span| {
        try out.appendSlice(a, text[at..span[0]]);
        at = span[1] + @intFromBool(mem.startsWith(u8, text[span[1]..], " "));
    }
    try out.appendSlice(a, text[at..]);
    return out.toOwnedSlice(a);
}

/// The next word of `line` as a shell reads it, which is how terminals write a dropped file.
fn word(a: A, line: []const u8, at: *usize) !?[]const u8 {
    var i = mem.findNonePos(u8, line, at.*, " \t") orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == quote) {
            quote = 0;
            continue;
        }
        if (quote == 0) switch (c) {
            ' ', '\t' => break,
            '\'', '"' => {
                quote = c;
                continue;
            },
            else => {},
        };
        const escaped = c == '\\' and quote != '\'' and i + 1 < line.len and
            (quote == 0 or mem.findScalar(u8, "\"\\$`", line[i + 1]) != null);
        i += @intFromBool(escaped);
        try out.append(a, line[i]);
    }
    if (quote != 0) return error.NotImages;
    at.* = i;
    return out.items;
}

/// Opens `path` if it is a regular PNG or JPEG file by its first bytes. A terminal
/// writes a dropped file's full path; any other word is text and never looked up.
fn open(a: A, io: Io, home: []const u8, path: []const u8) !Io.File {
    const name = if (mem.cutPrefix(u8, path, "file://")) |url| blk: {
        const local = mem.cutPrefix(u8, url, "localhost") orelse url;
        break :blk std.Uri.percentDecodeInPlace(try a.dupe(u8, local));
    } else if (mem.cutPrefix(u8, path, "~/")) |rest| try a.print("{s}/{s}", .{ home, rest }) else path;
    if (!Io.Dir.path.isAbsolute(name)) return error.NotImages;
    // The standard library panics on a name this long instead of refusing it.
    var names = mem.tokenizeScalar(u8, name, '/');
    while (names.next()) |part| if (part.len > 255) return error.NotImages;
    const file = try @import("media.zig").openRegular(io, name);
    errdefer file.close(io);
    var head: [8]u8 = undefined;
    const n = try file.readPositionalAll(io, &head, 0);
    if (m.Image.typeOf(head[0..n]) == null) return error.NotImages;
    return file;
}

/// The images that `text` names, if it names nothing else, with `used` bytes in
/// the draft already. `a` owns the images, `tmp` everything else.
fn read(a: A, tmp: A, io: Io, home: []const u8, text: []const u8, used: usize) ![]const []u8 {
    var files: std.ArrayList(Io.File) = .empty;
    defer for (files.items) |file| file.close(io);
    var lines = mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        try files.ensureUnusedCapacity(tmp, 1);
        // Some terminals leave the spaces in a path as they are.
        if (open(tmp, io, home, line)) |file| {
            files.appendAssumeCapacity(file);
            continue;
        } else |err| if (err == error.Canceled) return err;
        var at: usize = 0;
        while (try word(tmp, line, &at)) |path| {
            try files.ensureUnusedCapacity(tmp, 1);
            files.appendAssumeCapacity(try open(tmp, io, home, path));
        }
    }
    if (files.items.len == 0) return error.NotImages;
    const sizes = try tmp.alloc(usize, files.items.len);
    var room = m.Image.max_replay -| used;
    for (files.items, sizes) |file, *size| {
        const length = try file.length(io);
        if (length > m.Image.max_bytes) return error.ImageTooLarge;
        size.* = @intCast(length);
        room = std.math.sub(usize, room, size.*) catch return error.TooManyImageBytes;
    }
    const images = try a.alloc([]u8, files.items.len);
    @memset(images, &.{});
    errdefer free(a, images);
    for (files.items, sizes, images) |file, size, *bytes| {
        bytes.* = try a.alloc(u8, size);
        if (try file.readPositionalAll(io, bytes.*, 0) != size) return error.FileChanged;
    }
    return images;
}

pub const Tools = []const []const []const u8;
pub const mac: Tools = &.{&.{ "osascript", "-e", "the clipboard as «class PNGf»" }};
pub const linux: Tools = &.{
    &.{ "wl-paste", "--type", "image/png" },
    &.{ "wl-paste", "--type", "image/jpeg" },
    &.{ "xclip", "-selection", "clipboard", "-o", "-t", "image/png" },
    &.{ "xclip", "-selection", "clipboard", "-o", "-t", "image/jpeg" },
};

/// The picture that the first of `tools` finds in the clipboard. Memory as for `read`.
pub fn clip(a: A, tmp: A, io: Io, env: *const std.process.Environ.Map, tools: Tools, used: usize, limit: Io.Timeout) ![]const []u8 {
    const timeout = limit.toDeadline(io);
    var found = false;
    for (tools) |tool| {
        const out = std.process.run(tmp, io, .{
            .argv = try mem.concat(tmp, []const u8, &.{ &.{"/usr/bin/env"}, tool }), // searches PATH
            .environ_map = env, // without the provider key
            .cwd = .{ .path = "/" }, // PATH can name the current directory
            .stdout_limit = .limited(2 * m.Image.max_bytes + 64), // osascript prints hex
            .stderr_limit = .limited(64 * 1024),
            .timeout = timeout,
        }) catch |err| return if (err == error.StreamTooLong) error.ImageTooLarge else err;
        if (out.term != .exited or out.term.exited != 127) found = true;
        if (!out.term.success()) continue;
        const bytes = if (mem.cutPrefix(u8, out.stdout, "«data PNGf")) |hex|
            std.fmt.hexToBytes(out.stdout, mem.sliceTo(hex, 0xc2)) catch continue
        else
            out.stdout;
        if (m.Image.typeOf(bytes) == null) continue;
        if (bytes.len > m.Image.max_bytes) return error.ImageTooLarge;
        if (bytes.len > m.Image.max_replay -| used) return error.TooManyImageBytes;
        const images = try a.alloc([]u8, 1);
        errdefer a.free(images);
        images[0] = try a.dupe(u8, bytes);
        return images;
    }
    return if (found) error.NoPicture else error.NoTool;
}

pub fn Input(comptime App: type) type {
    return struct {
        const Worker = @import("worker.zig").Worker(App);

        /// One read off the TTY thread. It can outlast the paste that asked for it.
        pub const Job = struct {
            s: *App,
            /// The paste, or null to read the clipboard, which wakes the TTY when done.
            text: ?[]u8,
            /// The draft that asked, by `Editor.drafts`.
            draft: u32,
            used: usize = 0,
            result: anyerror![]const []u8 = error.Canceled,
            done: Io.Event = .unset,
            task: Io.Future(void) = undefined,

            fn run(job: *Job) void {
                const s = job.s;
                defer {
                    job.done.set(s.io);
                    if (job.text == null) s.wake();
                }
                var tmp = std.heap.ArenaAllocator.init(s.a);
                defer tmp.deinit();
                job.result = if (job.text) |text|
                    read(s.a, tmp.allocator(), s.io, s.view.home_dir, text, job.used)
                else
                    clip(s.a, tmp.allocator(), s.io, s.engine.base, if (@import("builtin").os.tag == .macos) mac else linux, job.used, clip_wait);
            }

            fn deinit(job: *Job) void {
                if (job.result) |images| free(job.s.a, images) else |_| {}
                if (job.text) |text| job.s.a.free(text);
                job.s.a.destroy(job);
            }
        };

        /// Put images in the draft if the paste that just ended names image files
        /// and nothing else. False leaves it to the editor as text.
        pub fn paste(s: *App) !bool {
            const text = (s.editor.paste orelse return false).items;
            // A command takes the path itself.
            if (text.len == 0 or text.len > path_limit or inCommand(s)) return false;
            try deliver(s);
            if (!try start(s, text)) return false;
            const job = s.reading.?;
            job.done.waitTimeout(s.io, wait) catch |err| return if (err == error.Timeout) false else err;
            defer stop(s);
            if (!try take(s, job)) return false;
            s.editor.dropPaste(s.a);
            return true;
        }

        /// Ctrl+V: read the clipboard of this computer. `deliver` puts the picture in the draft.
        pub fn clipboard(s: *App) !void {
            const words = &i18n.of(s.view.lang).images;
            if (inCommand(s)) return s.note(words.command);
            try deliver(s);
            const reading = try start(s, null) or try awaited(s);
            try s.note(if (reading) words.reading else words.no_answer);
        }

        fn inCommand(s: *App) bool {
            return mem.startsWith(u8, s.editor.bytes.items, "!") or mem.startsWith(u8, s.editor.bytes.items, "/");
        }

        /// Whether a picture from the clipboard is still to come for this draft.
        pub fn awaited(s: *App) !bool {
            try deliver(s);
            return if (s.reading) |job| job.text == null and job.draft == s.editor.drafts else false;
        }

        /// Put a picture that the clipboard has answered with at the cursor.
        pub fn deliver(s: *App) !void {
            const job = s.reading orelse return;
            if (job.text != null or !job.done.isSet()) return;
            defer stop(s);
            s.repaint = true;
            const words = &i18n.of(s.view.lang).images;
            {
                try s.view.mutex.lock(s.io);
                defer s.view.mutex.unlock(s.io);
                Worker.receiveEdit(s); // a recalled message replaces the draft
                if (job.draft == s.editor.drafts) s.loan = null; // as a paste
            }
            try s.note("");
            if (job.draft != s.editor.drafts) return;
            if (inCommand(s)) return s.note(words.command);
            if (!try take(s, job)) try s.note(if (job.result) |_| words.too_many else |err| switch (err) {
                error.NoTool => words.no_tool,
                error.Timeout => words.no_answer,
                else => words.none,
            });
        }

        /// Read `text`'s files, or the clipboard. False while an earlier read goes on.
        fn start(s: *App, text: ?[]const u8) !bool {
            if (s.reading) |job| {
                const stale = job.text == null and job.draft != s.editor.drafts;
                if (!stale and !job.done.isSet()) return false;
                stop(s);
            }
            const files = try s.editor.images(s.a);
            defer s.a.free(files);
            const job = try s.a.create(Job);
            job.* = .{ .s = s, .draft = s.editor.drafts, .text = if (text) |b| s.a.dupe(u8, b) catch |err| {
                s.a.destroy(job);
                return err;
            } else null };
            for (files) |bytes| job.used += bytes.len;
            job.task = s.io.concurrent(Job.run, .{job}) catch {
                job.deinit();
                return false;
            };
            s.reading = job;
            return true;
        }

        /// Move the images read into the draft, or say why not. False: nothing done or said.
        fn take(s: *App, job: *Job) !bool {
            const words = &i18n.of(s.view.lang).images;
            const images = job.result catch |err| {
                try s.note(switch (err) {
                    error.ImageTooLarge => words.too_large,
                    error.TooManyImageBytes => words.too_many,
                    else => return false,
                });
                return true;
            };
            if (!try s.editor.attach(s.a, images)) return false;
            job.result = error.Canceled; // the draft owns the images now
            s.a.free(images);
            return true;
        }

        pub fn stop(s: *App) void {
            const job = s.reading orelse return;
            s.reading = null;
            job.task.cancel(s.io);
            job.deinit();
        }
    };
}
