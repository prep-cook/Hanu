const std = @import("std");
const testParse = @import("cli_test.zig").testParse;
const objects = @import("objects.zig");
const t = std.testing;
const Text = []const u8;

test "offline model inspection does not open a gateway or create data; off precedes lookup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_RSI_MODE", "off");
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const cx: objects.Context = .{ .project = tmp.dir, .gpa = t.allocator, .arena = a, .io = t.io, .env = &env, .out = &out.writer, .err = &err.writer, .width = null };
    for ([_][]const Text{
        &.{ "hanu", "model", "prompt", "promote", "m", "missing" },
        &.{ "hanu", "model", "memory", "rebuild", "m" },
        &.{ "hanu", "model", "list", "--memory" },
        &.{ "hanu", "feedback", "list" },
    }) |argv| {
        err.clearRetainingCapacity();
        try t.expectEqual(1, try objects.run(cx, try testParse(a, argv, false)));
        try t.expectEqualStrings("error: RsiDisabled: RSI is disabled (rsi.mode = off); pass --rsi-mode manual, set HANU_RSI_MODE=manual, or run 'hanu config set rsi.mode manual'\n", err.written());
    }
    const route = &@as([64]u8, @splat('a'));
    try t.expectEqual(0, try objects.run(cx, try testParse(a, &.{ "hanu", "model", "prompt", "show", route, "--role", "advisor", "--rsi-mode", "manual", "-f", "json" }, false)));
    const result = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{})).object;
    try t.expectEqualStrings(route, result.get("route_key").?.string);
    try t.expectEqualStrings("advisor", result.get("role").?.string);
    try t.expect(result.get("binding").? == .null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".local/share/hanu", .{}));
}
