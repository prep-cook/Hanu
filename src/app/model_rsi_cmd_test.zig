const std = @import("std");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const t = std.testing;
const Text = []const u8;

fn parse(a: std.mem.Allocator, argv: []const Text) !cli.Args {
    var diag: @import("parse.zig").Diag = .{};
    return @import("parse.zig").parse(a, argv, false, &diag);
}

test "model actions share help and parser paths; only memory add accepts repeated evidence" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const add = try parse(a, &.{ "hanu", "model", "memory", "add", "demo", "--id", "m", "--family", "build", "--hypothesis", "use CI", "--rationale", "logs", "--ref", "a", "--contrary", "x", "--ref", "b", "--project-ref", "key", "--rsi-mode", "manual" });
    try t.expectEqual(.model_memory_add, add.command.?);
    try t.expectEqualDeep(@as([]const Text, &.{ "a", "b" }), add.refs);
    try t.expectEqualStrings("x", add.contrary[0]);
    try t.expectEqualStrings("key", add.project_refs[0]);
    try t.expectEqualDeep(@as([]const Text, &.{ "--rsi-mode", "manual" }), add.flags);
    try t.expectError(error.DuplicateOption, parse(a, &.{ "hanu", "feedback", "resolve", "fb", "--status", "triaged", "--ref", "a", "--ref", "b" }));
    try t.expectError(error.MissingArgument, parse(a, &.{ "hanu", "model", "memory", "add", "m", "--id", "a" }));
    try t.expectError(error.ConflictingOptions, parse(a, &.{ "hanu", "model", "prompt", "pin-base", "m", "--global", "--project" }));
    try t.expectError(error.InvalidOptionValue, parse(a, &.{ "hanu", "model", "prompt", "diff", "m", "0", "bad" }));
    try t.expectError(error.UnknownOption, parse(a, &.{ "hanu", "model", "prompt", "show", "m", "--receipt", "r" }));
    for ([_][]const Text{ &.{ "hanu", "help", "model", "prompt", "pin-base" }, &.{ "hanu", "model", "prompt", "pin-base", "--help" } }) |argv| {
        const page = try parse(a, argv);
        try t.expectEqual(.model_prompt_pin_base, page.topic.command);
    }
}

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
        try t.expectEqual(1, try objects.run(cx, try parse(a, argv)));
        try t.expect(std.mem.startsWith(u8, err.written(), "error: RsiDisabled:"));
    }
    const route = &@as([64]u8, @splat('a'));
    try t.expectEqual(0, try objects.run(cx, try parse(a, &.{ "hanu", "model", "prompt", "show", route, "--role", "advisor", "--rsi-mode", "manual", "-f", "json" })));
    const result = (try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{})).object;
    try t.expectEqualStrings(route, result.get("route_key").?.string);
    try t.expectEqualStrings("advisor", result.get("role").?.string);
    try t.expect(result.get("binding").? == .null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".local/share/hanu", .{}));
}
