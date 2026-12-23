const std = @import("std");
const v = @import("vaxis");
const Config = @import("config.zig");
const Net = Config.Connection;
const Choice = @import("../model_choice.zig");
const Text = []const u8;

test "key drafts wipe on dependent edits, tab switches, cancellation and teardown" {
    const t = std.testing;
    var bytes = [_]u8{ 'T', 'e', 's', 't' };
    var secret: Config.Secret = .{ .bytes = &bytes };
    var c: Config = .{ .rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }} };
    c.net.state.binding = .{ .url = "https://a.invalid", .provider = .responses, .variable = "TOKEN", .op = .save, .secret = &secret };
    Net.open(&c);
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.key(.{ .codepoint = ']' }, false);
    try t.expect(c.net.provider == .deepseek and c.net.op == .keep);
    try t.expect(std.mem.allEqual(u8, &bytes, 0) and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    c.focus = 1;
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.key(.{ .codepoint = 'h' }, false);
    try t.expect(c.net.op == .keep and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    c.suspendSecrets();
    try t.expect(c.require_secret and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.back();
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    c.deinit();
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
}

test "leaving the filtered picker cannot use a wiped key or a price offset as the key field" {
    const t = std.testing;
    var c: Config = .{ .rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }} };
    defer c.deinit();
    Net.open(&c);
    c.net.provider = .messages;
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("only-for-this-provider"));
    Net.models(&c, true, null);
    Net.edit(&c, true);
    c.focus = c.net.fieldCount() - 1;
    c.suspendSecrets();
    try t.expectEqual(Config.Mode.model_edit, c.mode);
    try t.expectEqual(Config.Action.none, c.key(.{ .codepoint = v.Key.enter }, false));
    _ = c.back();
    _ = c.back();
    try t.expect(Net.hidden(&c));
    try t.expect(c.hidden.line.len == 0 and c.require_secret);
}

test "one Config catalog supports filtered and full model lists in ID order" {
    const t = std.testing;
    var rows: [3]Choice.Row = undefined;
    for (&rows, [_]Text{ "cedar", "birch", "ash" }) |*row, name| {
        row.* = .{ .model = name, .provider = if (name[0] == 'b') .messages else .responses, .effort = .high, .levels = .full, .price = null, .notes = null, .context_window = 0, .context_budget = 0, .max_tokens = null };
    }
    var c: Config = .{};
    defer c.deinit();
    c.net.state.models = &rows;
    Net.models(&c, true, "cedar");
    try t.expect(c.net.form != null);
    try t.expectEqual(2, c.net.form.?.rows.len);
    try t.expectEqualStrings("cedar", c.net.form.?.row().model);
    c.net.provider = .glm;
    Net.models(&c, true, null);
    try t.expect(c.net.form == null);
    Net.models(&c, false, null);
    for (c.net.form.?.rows, [_]Text{ "ash", "birch", "cedar" }) |row, name| try t.expectEqualStrings(name, row.model);
}

test "model and connection reject line separators, bidi controls and the reserved mark" {
    const t = std.testing;
    for ([_]u21{ 0, 31, 127, 159, 0x61c, 0x200e, 0x200f, 0x2028, 0x2029, 0x202a, 0x202e, 0x2066, 0x2069, 0x273b }) |cp| {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, &buf);
        try t.expect(Choice.unsafeCodepoint(cp));
        try t.expect(!Net.publicText(buf[0..n]));
    }
    try t.expect(Net.publicText("a b界\u{200d}\u{2027}\u{202f}\u{2065}\u{206a}"));
    try t.expect(!Net.publicText("\xff"));
}

test "entry and binding clones own independent copies including the missing flag" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = "draft".*;
    var original: Config.Secret = .{ .bytes = &bytes };
    const entry = try (Config.Entry{ .name = "X", .secret = &original }).clone(a);
    const binding: Net.Binding = .{ .provider = .responses, .url = "https://example.invalid", .variable = "X", .op = .save, .secret = &original };
    const copy = try binding.clone(a);
    original.wipe();
    try t.expectEqualStrings("draft", entry.secret.?.bytes);
    entry.secret.?.wipe();
    try t.expectEqualStrings("draft", copy.secret.?.bytes);
    copy.secret.?.wipe();
    const missing = try binding.clone(a);
    try t.expect(missing.secret.?.missing and std.mem.allEqual(u8, missing.secret.?.bytes, 0));
}
