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
    var report = entry;
    const data = while (true) {
        break std.fmt.bufPrint(&buf, "{f}", .{std.json.fmt(report, .{})}) catch |err| {
            // Only shorten the path, and only if the escaped JSON would overflow.
            const launch = report.launch_path;
            if (launch.len == 0) return err;
            var end = @min(launch.len, max_bytes) / 2;
            while (end > 0 and launch[end] & 0xc0 == 0x80) end -= 1;
            report.launch_path = launch[0..end];
            continue;
        };
    };
    try Store.fs.atomic(io, dir, try std.fmt.bufPrint(&name, "{s}.json", .{entry.child_run}), data);
}

test "an escape-heavy 5000-byte launch path leaves a complete priced report" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const path: [1000][5]u8 = @splat("\"界/".*);
    const launch = std.mem.asBytes(&path);
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try write(t.io, try tmp.dir.realPathFileAlloc(t.io, ".", a), .{ .schema = 1, .parent_run = id, .child_run = id, .session_id = "child", .launch_path = launch, .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 0, .cost_microusd = 27, .estimated = false, .children_cost_microusd = 5 });
    const report = try read(a, t.io, tmp.dir, id ++ ".json");
    try t.expect(report.launch_path.len > 0 and report.launch_path.len < launch.len);
    try t.expect(std.mem.startsWith(u8, launch, report.launch_path) and std.unicode.utf8ValidateSlice(report.launch_path));
    try t.expect(report.cost_microusd == 27 and report.children_cost_microusd == 5);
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
    var result: Summary = .{};
    try scanRun(a, io, dir, parent, &result);
    return result;
}

pub fn scanSession(a: std.mem.Allocator, io: Io, agents: Io.Dir) !Summary {
    var result: Summary = .{};
    var it = agents.iterate();
    while (try it.next(io)) |run| {
        if (!validRun(run.name)) continue;
        const dir = try agents.openDir(io, run.name, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        try scanRun(a, io, dir, null, &result);
    }
    return result;
}

fn scanRun(a: std.mem.Allocator, io: Io, dir: Io.Dir, parent: ?Text, result: *Summary) !void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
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
        const e = read(if (parent != null) scratch.allocator() else a, io, dir, file.name) catch |err| {
            // A cancel is not a bad report; it is delivered once and must end the scan.
            if (err == error.Canceled) return error.Canceled;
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
}

fn scanInvalid(io: Io, agents: Io.Dir) !bool {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    return (try scanSession(ar.allocator(), io, agents)).invalid;
}

test "a cancel during a scan ends it with error.Canceled, never an invalid report" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const parents = [_]Text{ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "cccccccccccccccccccccccccccccccc" };
    for (parents) |parent| {
        const sub = try a.print("agents/{s}", .{parent});
        (try tmp.dir.createDirPathOpen(t.io, sub, .{})).close(t.io);
        const path = try tmp.dir.realPathFileAlloc(t.io, sub, a);
        for (0..256) |i| {
            var id: [32]u8 = undefined;
            _ = try std.fmt.bufPrint(&id, "{x:0>32}", .{i});
            try write(t.io, path, .{ .schema = 1, .parent_run = parent, .child_run = &id, .session_id = "child", .launch_path = "/", .model = "fixture", .effort = "high", .started_ms = 1, .updated_ms = 2, .state = .exited, .turns = 1, .input = 1, .cached = 0, .output = 0, .cost_microusd = 1, .estimated = false, .children_cost_microusd = 0 });
        }
    }
    const agents = try tmp.dir.openDir(t.io, "agents", .{ .iterate = true });
    defer agents.close(t.io);
    try t.expect(!try scanInvalid(t.io, agents));
    // Cancel at points spread over the scan; most land inside a report read.
    var canceled: usize = 0;
    for (0..40) |i| {
        var scan_ = try t.io.concurrent(scanInvalid, .{ t.io, agents });
        try t.io.sleep(.fromNanoseconds(@intCast(i * 100_000)), .awake);
        if (scan_.cancel(t.io)) |invalid| try t.expect(!invalid) else |err| {
            try t.expectEqual(error.Canceled, err);
            canceled += 1;
        }
    }
    try t.expect(canceled != 0);
}
