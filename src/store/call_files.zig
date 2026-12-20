//! A movable command can keep writing long after its Guard has closed. Never
//! expose a shared draft or todo path to it, even briefly before the move.
const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const fs = @import("files.zig");
const Files = @This();
const A = std.mem.Allocator;
const context_limit = m.context.max_bytes + 1;
const todo_limit = 64 * 1024;

io: Io,
dir: Io.Dir,
draft: []const u8,
context: []const u8,
todo: []const u8,

pub fn create(a: A, io: Io, dir: Io.Dir, draft: []const u8) !Files {
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const nonce = std.fmt.bytesToHex(random, .lower);
    const base = Io.Dir.path.dirname(draft).?;
    const files: Files = .{ .io = io, .dir = dir, .draft = Io.Dir.path.basename(draft), .context = try a.print("{s}/call-{s}.jsonl", .{ base, nonce }), .todo = try a.print("{s}/call-{s}.md", .{ base, nonce }) };
    errdefer files.close();
    try files.copy(a, files.draft, Io.Dir.path.basename(files.context), context_limit);
    try files.copy(a, "todo.md", Io.Dir.path.basename(files.todo), todo_limit);
    return files;
}

fn copy(f: Files, a: A, from: []const u8, to: []const u8, limit: usize) !void {
    const read = fs.bounded(a, f.io, f.dir, from, limit) catch |err| switch (err) {
        error.FileNotFound, error.NotRegular => {
            f.dir.deleteFile(f.io, to) catch |e| if (e != error.FileNotFound) return e;
            return;
        },
        else => return err,
    };
    try fs.atomic(f.io, f.dir, to, read.bytes);
}

pub fn accept(f: Files, a: A) !void {
    try f.copy(a, Io.Dir.path.basename(f.context), f.draft, context_limit);
    try f.copy(a, Io.Dir.path.basename(f.todo), "todo.md", todo_limit);
}

pub fn close(f: Files) void {
    f.dir.deleteFile(f.io, Io.Dir.path.basename(f.context)) catch {};
    f.dir.deleteFile(f.io, Io.Dir.path.basename(f.todo)) catch {};
}
