const std = @import("std");
const fs = @import("files.zig");
const mem = std.mem;
const Io = std.Io;

const Text = []const u8;
pub const Override = struct { text: Text = "", replace: bool = false };

pub fn load(a: mem.Allocator, io: Io, home: Text) !Override {
    if (!Io.Dir.path.isAbsolute(home)) return .{};
    return read(a, io, home) catch |err| switch (err) {
        error.FileNotFound => .{},
        error.OutOfMemory => return err,
        else => error.InvalidAdvisorPrompt,
    };
}

fn read(a: mem.Allocator, io: Io, home: Text) !Override {
    const dir = try fs.directory(io, .cwd(), .{ .root = home, .relative = ".config/hanu" }, false, null);
    defer dir.close(io);
    try fs.checkDir(io, dir, .user, null);
    const raw = try fs.read(a, io, dir, "advisor.md", .user, 16384, null);
    const bytes = try mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    var it = (try std.unicode.Utf8View.init(bytes)).iterator();
    while (it.nextCodepoint()) |cp| if ((cp < 32 and cp != '\t' and cp != '\n') or (cp >= 127 and cp <= 159)) return error.InvalidControl;
    const marker = mem.sliceTo(bytes, '\n');
    if (!mem.startsWith(u8, marker, "<!-- hanu:")) return .{ .text = bytes };
    const replace = mem.eql(u8, marker, "<!-- hanu:replace -->");
    if (!replace and !mem.eql(u8, marker, "<!-- hanu:append -->")) return error.InvalidDirective;
    const text = bytes[@min(bytes.len, marker.len + 1)..];
    if (replace and mem.trim(u8, text, " \t\n").len == 0) return error.EmptyReplacement;
    return .{ .text = text, .replace = replace };
}
