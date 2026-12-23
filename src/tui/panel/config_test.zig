const std = @import("std");
const v = @import("vaxis");
const Config = @import("config.zig");

test "root brackets only switch scope; form brackets only cycle; busy freezes drafts" {
    const t = std.testing;
    var c: Config = .{ .rows = &.{.{ .key = "store", .source = "default", .value = "false", .choices = &.{ "false", "true" } }} };
    const next: v.Key = .{ .codepoint = ']' };
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    try t.expectEqual(Config.Action.scope, c.key(next, false));
    try t.expect(c.mode == .list and c.choice.selected == 0);
    _ = c.key(enter, false);
    _ = c.key(next, false);
    try t.expect(c.choice.selected == 1 and c.mode == .form);
    c.busy = true;
    _ = c.key(next, false);
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    try t.expect(c.choice.selected == 1 and c.mode == .form);
    c.busy = false;
    try t.expectEqual(Config.Action.stage, c.key(enter, false));
}

test "busy review cannot save; reset and pasted shortcuts never activate the wrong action" {
    const t = std.testing;
    var c: Config = .{ .rows = &.{.{ .key = "context_budget", .group = .model, .source = "user", .value = "test", .target = "test" }} };
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    try t.expectEqual(Config.Action.none, c.key(.{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false));
    try t.expectEqual(Config.Action.reset, c.key(.{ .codepoint = 'r' }, false));
    _ = c.key(enter, false);
    _ = c.key(.{ .codepoint = 'b', .mods = .{ .ctrl = true } }, false);
    _ = c.key(.{ .codepoint = '[', .text = "[r]漢" }, true);
    try t.expectEqualStrings("tes[r]漢t", c.input());
    _ = c.key(.{ .codepoint = v.Key.delete }, false);
    _ = c.key(.{ .codepoint = v.Key.backspace }, false);
    try t.expectEqualStrings("tes[r]", c.input());
    _ = c.key(enter, true);
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    try t.expectEqual(Config.Notice.too_long, c.notice);
    _ = c.key(.{ .codepoint = 'g', .mods = .{ .ctrl = true } }, false);
    _ = c.key(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, false);
    try t.expectEqual(Config.Mode.review, c.mode);
    c.busy = true;
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    c.busy = false;
    try t.expectEqual(Config.Action.save, c.key(enter, false));
}

test "unchanged forms keep inherited values out of the draft and preserve staged resets" {
    const t = std.testing;
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    var c: Config = .{ .rows = &.{
        .{ .key = "context_budget", .group = .model, .source = "flag", .value = "launch" },
        .{ .key = "theme", .source = "user", .value = "custom", .choices = &.{ "main", "moon" } },
        .{ .key = "store", .source = "default", .value = "false", .choices = &.{ "false", "true" }, .original = "true" },
    } };
    _ = c.key(enter, false);
    try t.expectEqualStrings("launch", c.input());
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    try t.expectEqual(Config.Mode.list, c.mode);
    c.selected = 1;
    try t.expectEqual(Config.Action.preview, c.key(enter, false));
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    try t.expectEqual(Config.Mode.list, c.mode);
    c.selected = 2;
    _ = c.key(enter, false);
    _ = c.key(.{ .codepoint = ']' }, false);
    _ = c.key(.{ .codepoint = '[' }, false);
    try t.expectEqual(Config.Action.none, c.key(enter, false));
    try t.expectEqual(Config.Mode.list, c.mode);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const req = try c.request(ar.allocator(), .save);
    try t.expectEqual(1, req.changes.len);
    try t.expectEqualStrings("store", req.changes[0].key);
    try t.expectEqual(null, req.changes[0].text);
}

test "hidden input and staged bytes are wiped on tab switch, save, replacement and teardown" {
    const t = std.testing;
    for (0..4) |i| {
        var bytes = "fake-secret".*;
        var secret: Config.Secret = .{ .bytes = &bytes };
        var c: Config = .{ .rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "X", .secret = &secret }} }} };
        try t.expect(c.hidden.line.insert(&bytes));
        switch (i) {
            0 => c.suspendSecrets(),
            1, 2 => c.accept(.init(t.allocator), .{ .action = if (i == 1) .save else .stage }, .{ .rows = &.{}, .version = null }),
            else => c.deinit(),
        }
        try t.expect(std.mem.allEqual(u8, &bytes, 0));
        try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
        if (i != 3) c.deinit();
    }
}
