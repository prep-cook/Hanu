const std = @import("std");
const Store = @import("hanu_store");
const Io = std.Io;
const Text = []const u8;
const max_bytes = 4096;

pub const State = enum { running, exited };

pub const Entry = struct {
    schema: u8,
    parent_run: Text,
    child_run: Text,
    session_id: Text,
    launch_path: Text,
    model: Text,
    effort: Text,
    started_ms: i64,
    updated_ms: i64,
    state: State,
    turns: u64,
    input: u64,
    cached: u64,
    output: u64,
    cost_microusd: ?u64,
    estimated: bool,
    children_cost_microusd: ?u64,
};

pub fn write(io: Io, path: Text, entry: Entry) !void {
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var buf: [max_bytes]u8 = undefined;
    var name: [32 + ".json".len]u8 = undefined;
    const data = try std.fmt.bufPrint(&buf, "{f}", .{std.json.fmt(entry, .{})});
    try Store.fs.atomic(io, dir, try std.fmt.bufPrint(&name, "{s}.json", .{entry.child_run}), data);
}
