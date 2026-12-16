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

pub fn add(a: ?u64, b: ?u64) ?u64 {
    return std.math.add(u64, a orelse return null, b orelse return null) catch null;
}

pub const Summary = struct {
    own: ?u64 = 0,
    descendants: ?u64 = 0,
    truncated: bool = false,
    invalid: bool = false,
    entries: std.ArrayList(Entry) = .empty,
};

fn validRun(id: Text) bool {
    if (id.len != 32) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn read(a: std.mem.Allocator, io: Io, dir: Io.Dir, name: Text) !Entry {
    const file = try Store.fs.bounded(a, io, dir, name, max_bytes);
    if (file.oversize) return error.InvalidEntry;
    const e = try std.json.parseFromSliceLeaky(Entry, a, file.bytes, .{});
    if (e.schema != 1 or e.updated_ms < 0 or e.updated_ms > 253402300799999 or
        !validRun(e.parent_run) or !validRun(e.child_run) or
        !std.mem.eql(u8, name[0 .. name.len - ".json".len], e.child_run) or !Store.inventory.validId(e.session_id)) return error.InvalidEntry;
    return e;
}

/// The CLI keeps rows in its arena. Enforcement retains only the current run's sums.
pub fn scan(a: std.mem.Allocator, io: Io, dir: Io.Dir, parent: ?Text) !Summary {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var result: Summary = .{};
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |file| {
        if (!std.mem.endsWith(u8, file.name, ".json")) continue;
        if (count == 256) {
            result.truncated = true;
            break;
        }
        count += 1;
        _ = scratch.reset(.retain_capacity);
        const e = read(if (parent != null) scratch.allocator() else a, io, dir, file.name) catch {
            result.invalid = true;
            result.own = null;
            result.descendants = null;
            continue;
        };
        if (parent) |id| {
            if (!std.mem.eql(u8, id, e.parent_run)) continue;
        } else try result.entries.append(a, e);
        result.own = add(result.own, e.cost_microusd);
        result.descendants = add(result.descendants, e.children_cost_microusd);
    }
    return result;
}
