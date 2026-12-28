const std = @import("std");
const t = std.testing;
const Io = std.Io;
const Writer = Io.Writer;
const Text = []const u8;
const config = @import("config");
const runtime = @import("hanu_runtime");
const objects = @import("objects.zig");
const output = @import("output.zig");
const Cell = output.Cell;

test "tables pad columns, escape control bytes and count wide characters; a pipe cuts nothing" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    const long: [70]u8 = @splat('x');
    try output.table(&out.writer, a, &.{ "id", "first_message", "turns" }, &.{
        &.{ .{ .text = "a1" }, .{ .text = "修复\x1b[2J" }, .{ .int = 3 } },
        &.{ .{ .text = "b22" }, .{ .text = &long }, .none },
    }, null);
    try t.expectEqualStrings(
        "ID   FIRST MESSAGE" ++ @as([57]u8, @splat(' ')) ++ "  TURNS\n" ++
            "a1   修复\\x1b[2J" ++ @as([61]u8, @splat(' ')) ++ "3\n" ++
            "b22  " ++ long ++ "  -\n",
        out.written(),
    );
}

test "on a terminal only the last free-text column is cut, at a display-width boundary" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const id: [32]u8 = @splat('f');
    const rows = [_][]const Cell{
        &.{ .{ .text = &id }, .{ .text = "flaky" }, .{ .text = "修复解析器测试中的偶发失败问题" } },
        &.{ .{ .text = "short" }, .none, .{ .text = "e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}" } },
    };
    var out: Writer.Allocating = .init(a);
    // 32 + 2 + 5 + 2 = 41 columns before the message; 16 remain at width 57.
    try output.table(&out.writer, a, &.{ "id", "name", "first_message" }, &rows, 57);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| try t.expect(output.width(line) <= 57);
    // An odd budget never splits a wide character: 7 CJK (14) + … (1) = 15 of 16.
    try t.expect(std.mem.indexOf(u8, out.written(), &id ++ "  flaky  修复解析器测试…\n") != null);
    // Combining accents stay with their letter: 15 letters + … = 16 columns.
    try t.expect(std.mem.indexOf(u8, out.written(), "-      e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}e\u{301}…\n") != null);
    // Ids are never cut, even when nothing else can give way.
    out = .init(a);
    try output.table(&out.writer, a, &.{ "id", "name", "first_message" }, &rows, 20);
    try t.expect(std.mem.indexOf(u8, out.written(), &id) != null);
    // A table that fits is printed whole.
    out = .init(a);
    try output.table(&out.writer, a, &.{ "id", "first_message" }, &.{&.{ .{ .text = "a" }, .{ .text = "fits" } }}, 80);
    try t.expectEqualStrings("ID  FIRST MESSAGE\na   fits\n", out.written());
}

test "show prints whole values as field lines" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    try output.fields(&out.writer, a, &.{ "id", "last_activity", "complete" }, &.{ .{ .text = &@as([70]u8, @splat('x')) }, .{ .time_ms = 1765787412345 }, .{ .flag = false } });
    try t.expectEqualStrings("id" ++ @as([13]u8, @splat(' ')) ++ @as([70]u8, @splat('x')) ++ "\nlast_activity  2025-12-15 08:30Z\ncomplete" ++ @as([7]u8, @splat(' ')) ++ "no\n", out.written());
}

test "JSON keeps column names as keys and typed values" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    const all = [_]Text{ "id", "window", "efforts", "notes", "last_activity", "budget" };
    const row = [_]Cell{ .{ .text = "m\n" }, .{ .int = 200000 }, .{ .words = &.{ "low", "high" } }, .none, .{ .time_ms = 1765787412345 }, .{ .raw = "0.25" } };
    try output.jsonRows(&out.writer, &.{ "id", "window" }, &.{try output.pick(a, &all, &row, &.{ "id", "window" })});
    try output.jsonObject(&out.writer, &all, &row);
    try t.expectEqualStrings(
        \\[{"id":"m\n","window":200000}]
        \\{"id":"m\n","window":200000,"efforts":["low","high"],"notes":null,"last_activity":"2025-12-15T08:30:12Z","budget":0.25}
        \\
    , out.written());
}

test "session list -c git_branch prints only the saved Git branch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_DATA_HOME", cwd);
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    const init = try std.process.run(a, t.io, .{
        .argv = &.{ "git", "init", "-q", "-b", "topic/one", cwd },
        .environ_map = &env,
    });
    try t.expect(init.term.success());
    const root = (try config.sessionRoot(a, t.io, .cwd(), &env)).?;
    const dir = try Io.Dir.cwd().createDirPathOpen(t.io, try Io.Dir.path.join(a, &.{ root, "saved" }), .{});
    defer dir.close(t.io);
    var session_run = try runtime.init(t.allocator, t.io, dir, &env, cwd, .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "offline",
        .session_id = "saved",
    }, false, .{});
    session_run.deinit();

    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const parsed = try @import("parse.zig").start(a, &.{ "hanu", "session", "list", "-c", "git_branch" }, false, &out.writer, &err.writer);
    try t.expect(parsed == .run);
    try t.expectEqual(0, try objects.run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, parsed.run));
    try t.expectEqualStrings("GIT BRANCH\ntopic/one\n", out.written());
}

test "usage --agents reads the Bash ledger and ends table and JSON with totals" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_DATA_HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const root = (try config.sessionRoot(a, t.io, .cwd(), &env)).?;
    const agents = try Io.Dir.path.join(a, &.{ root, "sid", "agents" });
    const first = try Io.Dir.path.join(a, &.{ agents, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" });
    const second = try Io.Dir.path.join(a, &.{ agents, "cccccccccccccccccccccccccccccccc" });
    try Io.Dir.cwd().createDirPath(t.io, second);
    const dir = try Io.Dir.cwd().createDirPathOpen(t.io, first, .{ .open_options = .{ .iterate = true } });
    defer dir.close(t.io);
    try env.put("HANU_AGENT_LEDGER", first);
    const data =
        \\{"schema":1,"child_run":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","parent_run":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","session_id":"child","state":"running","launch_path":"/","model":"fixture","effort":"high","turns":1,"input":2,"cached":1,"output":3,"cost_microusd":12,"children_cost_microusd":4,"estimated":false,"started_ms":1,"updated_ms":2}
    ;
    try dir.writeFile(t.io, .{ .sub_path = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", .data = data });
    var other = try std.json.parseFromSliceLeaky(runtime.ledger.Entry, a, data, .{});
    other.parent_run = "cccccccccccccccccccccccccccccccc";
    other.child_run = "dddddddddddddddddddddddddddddddd";
    try runtime.ledger.write(t.io, second, other);
    for ([_]Text{ "json", "table" }) |fmt| {
        var out: Writer.Allocating = .init(a);
        var err: Writer.Allocating = .init(a);
        const parsed = try @import("parse.zig").start(a, &.{ "hanu", "usage", "--agents", "-f", fmt, "-c", "run", "-c", "cost", "-c", "children_cost" }, false, &out.writer, &err.writer);
        try t.expect(parsed == .run);
        const args = parsed.run;
        try t.expectEqual(0, try objects.run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, args));
        if (std.mem.eql(u8, fmt, "json")) {
            const rows = try std.json.parseFromSliceLeaky([]const struct { run: Text, cost: u64, children_cost: u64 }, a, out.written(), .{});
            try t.expectEqual(2, rows.len);
            try t.expectEqualStrings("total", rows[1].run);
            try t.expect(rows[0].cost == 12 and rows[1].cost == 12 and rows[1].children_cost == 4);
        } else {
            var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
            _ = lines.next();
            try t.expect(std.mem.startsWith(u8, lines.next().?, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
            try t.expect(std.mem.startsWith(u8, lines.next().?, "total"));
            try t.expect(lines.next() == null);
        }
    }
    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const parsed = try @import("parse.zig").start(a, &.{ "hanu", "usage", "--agents", "sid", "-f", "json" }, false, &out.writer, &err.writer);
    try t.expectEqual(0, try objects.run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, parsed.run));
    const rows = try std.json.parseFromSliceLeaky([]const struct { run: Text, cost: u64, children_cost: u64 }, a, out.written(), .{ .ignore_unknown_fields = true });
    try t.expectEqual(3, rows.len);
    try t.expect(!std.mem.eql(u8, rows[0].run, rows[1].run));
    try t.expectEqualStrings("total", rows[2].run);
    try t.expect(rows[2].cost == 24 and rows[2].children_cost == 8);
    const invalid = try std.mem.replaceOwned(u8, a, data, "\"updated_ms\":2", "\"updated_ms\":9223372036854775807");
    try dir.writeFile(t.io, .{ .sub_path = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", .data = invalid });
    const sum = try runtime.ledger.scan(a, t.io, dir, null);
    try t.expect(sum.invalid and sum.own == null);
}

test "feedback note column trims on narrow terminals while preserving id" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: Writer.Allocating = .init(a);
    const id = "fb-0123456789abcdef";
    try output.table(&out.writer, a, &.{ "id", "rating", "note" }, &.{
        &.{ .{ .text = id }, .{ .text = "down" }, .{ .text = "this is a long feedback note that must be trimmed on narrow terminals" } },
    }, 40);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| try t.expect(output.width(line) <= 40);
    try t.expect(std.mem.indexOf(u8, out.written(), id) != null);
    try t.expect(std.mem.indexOf(u8, out.written(), "…") != null);
}
