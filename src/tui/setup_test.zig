//! Setup is driven by terminal input and read back from its cells.
const std = @import("std");
const v = @import("vaxis");
const theme = @import("theme.zig");
const symbols = @import("symbols.zig");
const Setup = @import("setup.zig");
const Hidden = @import("panel/hidden.zig");
const t = std.testing;
const Text = []const u8;

const Fake = struct {
    ar: std.heap.ArenaAllocator,
    s: Setup,
    requests: usize = 0,
    saves: usize = 0,
    key: enum { none, environment, saved, typed } = .none,
    confirmed: bool = false,
    model: Text = "",
    theme: ?Text = null,
    reply: Setup.Hooks.Reply = .{ .found = .{ .host = "relay.example", .models = &.{ .{ .id = "atlas-2" }, .{ .id = "atlas-1" }, .{ .id = "borealis" } }, .first = 0 } },
    saving: ?Setup.Trouble = null,

    const secret = "offline-fixture-key";

    fn init(f: *Fake, service: Setup.Service) !void {
        f.* = .{ .ar = .init(t.allocator), .s = undefined };
        const offers = std.EnumArray(Setup.Service, Setup.Offer).init(.{
            .openai = .{ .url = "https://one.example/v1", .variable = "OPENAI_API_KEY" },
            .anthropic = .{ .url = "https://two.example", .variable = "ANTHROPIC_API_KEY", .live = true },
            .deepseek = .{ .url = "https://three.example", .variable = "DEEPSEEK_API_KEY", .record = "https://three.example" },
            .glm = .{ .url = "https://four.example", .variable = "ZAI_API_KEY" },
            .kimi = .{ .url = "https://five.example", .variable = "MOONSHOT_API_KEY" },
            .compatible = .{ .url = "", .variable = "HANU_API_KEY" },
        });
        f.s = try Setup.init(t.allocator, Hidden.wiping(&t.allocator), t.io, .{
            .language = .en,
            .version = "0",
            .config_dir = null,
            .theme = "auto",
            .symbols = .auto,
            .service = service,
            .offers = offers,
            .first = true,
        }, .{ .ctx = f, .destination = destination, .connect = connect, .review = review, .save = save }, .unicode);
    }

    fn deinit(f: *Fake) void {
        f.s.deinit();
        f.ar.deinit();
    }

    fn destination(_: *anyopaque, _: std.mem.Allocator, _: Setup.Service, url: Text) ?Setup.Destination {
        if (!std.mem.startsWith(u8, url, "http")) return null;
        return .{ .url = std.mem.trimEnd(u8, url, "/"), .insecure = std.mem.startsWith(u8, url, "http://") };
    }

    fn note(f: *Fake, d: *const Setup.Draft) void {
        f.confirmed = d.confirmed;
        f.theme = d.theme;
        f.key = switch (d.key) {
            .typed => |key| if (std.mem.eql(u8, key, secret)) .typed else .none,
            inline else => |_, tag| @field(@FieldType(Fake, "key"), @tagName(tag)),
        };
    }

    fn connect(ctx: *anyopaque, _: std.mem.Allocator, d: *const Setup.Draft) Setup.Hooks.Reply {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.requests += 1;
        f.note(d);
        return f.reply;
    }

    fn review(_: *anyopaque, a: std.mem.Allocator, d: *const Setup.Draft) Setup.Review {
        return .{ .drops = a.print("before {s}", .{d.model}) catch unreachable };
    }

    fn save(ctx: *anyopaque, _: std.mem.Allocator, d: *const Setup.Draft) ?Setup.Trouble {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.saves += 1;
        f.note(d);
        f.model = f.ar.allocator().dupe(u8, d.model) catch unreachable;
        return f.saving;
    }

    /// Feed one read, then take the reply it led to, if any.
    fn send(f: *Fake, bytes: Text) !void {
        try f.s.decoder.feed(&f.s, bytes);
        if (std.mem.eql(u8, bytes, "\x1b")) try f.s.decoder.expire(&f.s);
        if (f.s.work != null) f.s.finish();
    }

    fn drawn(f: *Fake, cols: u16, rows: u16) !v.Screen {
        const a = f.ar.allocator();
        var screen = try v.Screen.init(a, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        try f.s.draw(a, .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = cols, .height = rows, .screen = &screen });
        return screen;
    }

    fn cursorCol(f: *Fake) !u16 {
        const screen = try f.drawn(100, 30);
        try t.expect(screen.cursor_vis);
        return screen.cursor.col;
    }

    fn screenAt(f: *Fake, cols: u16, rows: u16) !Text {
        const a = f.ar.allocator();
        const screen = try f.drawn(cols, rows);
        var out: std.ArrayList(u8) = .empty;
        for (0..rows) |y| {
            var x: u16 = 0;
            while (x < cols) {
                const cell = screen.readCell(x, @intCast(y)).?;
                try out.appendSlice(a, if (cell.char.grapheme.len == 0) " " else cell.char.grapheme);
                x += @max(1, cell.char.width);
            }
            try out.append(a, '\n');
        }
        try t.expect(std.mem.find(u8, out.items, secret) == null);
        return out.items;
    }

    fn see(f: *Fake, text: Text) !void {
        const screen = try f.screenAt(100, 30);
        errdefer std.debug.print("missing {s} in\n{s}\n", .{ text, screen });
        try t.expect(std.mem.find(u8, screen, text) != null);
    }

    fn paste(f: *Fake, text: Text) !void {
        try f.send("\x1b[200~");
        try f.send(text);
        try f.send("\x1b[201~");
    }
};

test "four screens in order; Esc goes back and leaves from the first; only the last Enter saves" {
    var f: Fake = undefined;
    try f.init(.openai);
    defer f.deinit();
    try f.see("● Look");
    try f.send("\x1b[B");
    try f.send("\r");
    try f.see("● Provider");
    try f.send("\r");
    try f.see("● Key");
    try f.see("sent only to https://one.example/v1");
    try f.send("\r");
    try f.see("Paste a key");
    try f.paste(Fake.secret);
    try f.send("\r");
    try t.expectEqual(1, f.requests);
    try t.expectEqual(.typed, f.key);
    try f.see("Connected to relay.example · 3 models");
    try f.send("\x1b");
    try f.see("● Key");
    try f.send("\r");
    try t.expectEqual(0, f.saves);
    try f.send("bor");
    try f.see("⌕ bor · 1 model");
    // What follows the last Enter in the same read reaches nothing.
    try f.send("\r\r");
    try t.expectEqual(1, f.saves);
    try t.expectEqualStrings("borealis", f.model);
    try t.expectEqualStrings("main", f.theme.?);
    try t.expect(f.s.outcome.? == .saved);

    var g: Fake = undefined;
    try g.init(.openai);
    defer g.deinit();
    try g.send("\r");
    try g.send("\x1b");
    try g.see("● Look");
    try g.send("\x1b");
    try t.expectEqual(130, g.s.outcome.?.quit);
}

test "an existing variable and a matching saved key need no typing; an unchanged look is not saved" {
    inline for (.{ .{ .anthropic, .environment, "Uses key from ANTHROPIC_API_KEY" }, .{ .deepseek, .saved, "Uses saved key" } }) |c| {
        var f: Fake = undefined;
        try f.init(c[0]);
        defer f.deinit();
        try f.send("\r");
        try f.send("\r");
        try f.see(c[2]);
        try f.see(try f.ar.allocator().print("Sent only to {s}", .{f.s.opts.offers.get(c[0]).url}));
        try f.send("\r");
        try t.expectEqual(c[1], f.key);
        try f.send("\r");
        try t.expectEqual(c[1], f.key);
        try t.expectEqual(null, f.theme);
        try t.expectEqualStrings("atlas-2", f.model);
    }
}

test "plain HTTP and a replaced key each need a second Enter after their question was shown" {
    var f: Fake = undefined;
    try f.init(.compatible);
    defer f.deinit();
    try f.send("\r");
    try f.send("\r");
    try f.paste("http://relay.example/v1/");
    try f.send("\t");
    try f.paste(Fake.secret);
    // Both Enters were typed before any warning.
    try f.send("\r\r");
    try t.expectEqual(0, f.requests);
    try f.see("Unencrypted URL");
    try f.send("\r");
    try t.expectEqual(1, f.requests);
    try t.expect(f.confirmed);

    // Another URL takes the key and the consent with it.
    try f.send("\x1b");
    try f.send("\t");
    try f.send("\x7f");
    try t.expectEqual(0, f.s.key.line.len);
    try f.send("2\t");
    try f.paste(Fake.secret);
    try f.send("\r");
    try t.expectEqual(1, f.requests);
    try f.see("Unencrypted URL");

    var g: Fake = undefined;
    try g.init(.deepseek);
    defer g.deinit();
    try g.send("\r");
    try g.send("\r");
    try g.paste(Fake.secret);
    try g.send("\r");
    try t.expectEqual(0, g.requests);
    try g.see("Replaces saved key for https://three.example");
    try g.send("\r");
    try t.expectEqual(1, g.requests);
}

test "another service starts without the key, and its URL never holds the key" {
    var f: Fake = undefined;
    try f.init(.kimi);
    defer f.deinit();
    try f.send("\r");
    try f.send("\r");
    try f.paste(Fake.secret);
    try f.send("\x1b");
    try f.send("\x1b[A");
    try f.send("\r");
    try f.see("https://four.example");
    try t.expect(std.mem.allEqual(u8, &f.s.key.line.buf, 0));
    try f.send("\t");
    try f.paste("/" ++ Fake.secret[0..3]);
    try f.send("\t");
    try f.send(Fake.secret[0..3]);
    try f.send("\r");
    try f.see("contains the key");
    try t.expectEqual(0, f.requests);
}

test "Auto follows the background the terminal answers with" {
    var f: Fake = undefined;
    try f.init(.openai);
    defer f.deinit();
    try t.expectEqualDeep(theme.plain(null).colors, f.s.active.colors);
    try f.s.event(.{ .background = true });
    try t.expectEqualDeep(theme.plain(.light).colors, f.s.active.colors);
    // The first session starts with it.
    for ([_]Text{ "\r", "\r", "\r" }) |keys| try f.send(keys);
    try f.paste(Fake.secret);
    for ([_]Text{ "\r", "\r" }) |keys| try f.send(keys);
    // The test terminal can only be read on Linux.
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    try t.expectEqual(.light, (try f.s.loop()).saved.?);
}

test "a background read together with the last Enter still reaches the first session" {
    var f: Fake = undefined;
    try f.init(.openai);
    defer f.deinit();
    for ([_]Text{ "\r", "\r", "\r" }) |keys| try f.send(keys);
    try f.paste(Fake.secret);
    for ([_]Text{ "\r", "\r" }) |keys| try f.send(keys);
    try t.expectEqual(null, f.s.outcome.?.saved);
    try f.s.event(.{ .background = true });
    // The test terminal can only be read on Linux.
    if (comptime !@hasField(v.Tty, "pipe_write")) return error.SkipZigTest;
    try t.expectEqual(.light, (try f.s.loop()).saved.?);
}

test "Ctrl+A, Ctrl+E, Ctrl+K and Ctrl+W edit the URL, the key and the filter; a cut key leaves no bytes" {
    var f: Fake = undefined;
    try f.init(.compatible);
    defer f.deinit();
    // Ctrl+W takes the word and leaves the space before it.
    const cuts = [_]Text{ "\x05zz\x1b[D\x1b[D\x0b", "\x05 zz\x17\x7f" };
    const cut = cuts[0] ++ cuts[1];
    for (0..2) |_| try f.send("\r");
    try f.send("relay.example/v1\x01https://" ++ cut);
    try t.expectEqualStrings("https://relay.example/v1", f.s.url.text());
    try f.send("\t" ++ Fake.secret[3..] ++ "\x01" ++ Fake.secret[0..3]);
    const key = &f.s.key.line;
    for (cuts) |keys| {
        try f.send(keys);
        try t.expectEqualStrings(Fake.secret, key.text());
        try t.expect(std.mem.allEqual(u8, key.buf[key.len..], 0));
    }
    try f.send("\r");
    try t.expectEqual(.typed, f.key);
    // The cursor is drawn where the next key acts.
    for ([_]struct { Text, u16 }{ .{ "las-1", 11 }, .{ "\x01", 6 }, .{ "at", 8 }, .{ "\x05", 13 } }) |case| {
        try f.send(case[0]);
        try t.expectEqual(case[1], try f.cursorCol());
    }
    try f.send("\x01" ++ cut ++ "\r");
    try t.expectEqualStrings("atlas-1", f.model);
}

test "a theme that is missing gives way to Auto, and that is saved" {
    var f: Fake = undefined;
    try f.init(.anthropic);
    defer f.deinit();
    var opts = f.s.opts;
    opts.theme = "missing";
    const hooks = f.s.hooks;
    f.s.deinit();
    f.s = try Setup.init(t.allocator, Hidden.wiping(&t.allocator), t.io, opts, hooks, .unicode);
    try f.see("❯ Auto");
    for (0..4) |_| try f.send("\r");
    try t.expectEqualStrings("auto", f.theme.?);
}

test "typing a filter selects its first match" {
    var f: Fake = undefined;
    try f.init(.anthropic);
    defer f.deinit();
    for (0..3) |_| try f.send("\r");
    try f.send("\x1b[B");
    try f.send("atlas\r");
    try t.expectEqualStrings("atlas-2", f.model);
}

test "the first row offers the typed ID unless it is listed; a listed ID selects itself" {
    const many = @as([20]Setup.Model, @splat(.{ .id = "other" })) ++ [_]Setup.Model{ .{ .id = "chat-atlas-1" }, .{ .id = "atlas-1", .context_window = 9000 }, .{ .id = "Atlas" } };
    for ([_]struct { keys: Text, row: Text, count: Text, offered: bool, saved: Text }{
        .{ .keys = "atlas", .row = "❯ chat-atlas-1", .count = " · 3 models", .offered = true, .saved = "chat-atlas-1" },
        .{ .keys = "atlas\x1b[A", .row = "❯ Use atlas", .count = " · 3 models", .offered = true, .saved = "atlas" },
        .{ .keys = "atlas-1", .row = "❯ atlas-1", .count = " · 2 models", .offered = false, .saved = "atlas-1" },
        .{ .keys = "Atlas", .row = "❯ Atlas", .count = " · 3 models", .offered = false, .saved = "Atlas" },
    }) |case| {
        var f: Fake = undefined;
        try f.init(.anthropic);
        defer f.deinit();
        f.reply.found.models = &many;
        for (0..3) |_| try f.send("\r");
        // A scrolled list shows the first row again.
        try f.send("\x1b[6~\x1b[6~");
        _ = try f.screenAt(66, 24);
        try f.send(case.keys);
        for ([_]Text{ case.row, case.count }) |text| try f.see(text);
        try t.expectEqual(case.offered, std.mem.find(u8, try f.screenAt(66, 24), " Use ") != null);
        try f.send("\r");
        try t.expectEqualStrings(case.saved, f.model);
    }
}

test "the arrows stop at the ends, read one at a time or together" {
    for ([_]bool{ false, true }) |together| {
        for ([_]struct { []const Text, Text }{
            .{ &.{ "bor", "\x1b[B", "\x1b[A" }, "bor" },
            .{ &.{ "\x1b[6~", "\x1b[6~", "\x1b[A" }, "atlas-1" },
        }) |case| {
            var f: Fake = undefined;
            try f.init(.anthropic);
            defer f.deinit();
            for (0..3) |_| try f.send("\r");
            _ = try f.screenAt(66, 24);
            if (together) try f.send(try std.mem.concat(f.ar.allocator(), u8, case[0])) else for (case[0]) |keys| {
                try f.send(keys);
                _ = try f.screenAt(66, 24);
            }
            try f.send("\r");
            try t.expectEqualStrings(case[1], f.model);
        }
    }
}

test "without a usual model no row is selected and Enter only asks for a choice" {
    for ([_]struct { Text, Text }{ .{ "\x1b[B", "atlas-2" }, .{ "\x1b[A", "atlas-2" }, .{ "\x1b[6~", "atlas-2" }, .{ "bor", "borealis" } }) |case| {
        var f: Fake = undefined;
        try f.init(.anthropic);
        defer f.deinit();
        f.reply.found.first = null;
        for (0..3) |_| try f.send("\r");
        try f.see("  atlas-2");
        // A filter typed and cleared chooses nothing either.
        try f.send("bor");
        try f.send("\x15");
        try t.expect(std.mem.find(u8, try f.screenAt(100, 30), "❯") == null);
        try f.send("\r");
        try t.expect(f.s.outcome == null and f.saves == 0);
        for ([_]u16{ 3, 5, 30 }) |rows| try t.expect(std.mem.find(u8, try f.screenAt(20, rows), "Choose a model") != null);
        try f.send(case[0]);
        try t.expect(std.mem.find(u8, try f.screenAt(100, 30), "Choose a model") == null);
        try f.send("\r");
        try t.expectEqualStrings(case[1], f.model);
    }
}

test "a filter without a match saves the typed ID from one selected row" {
    var f: Fake = undefined;
    try f.init(.anthropic);
    defer f.deinit();
    for (0..3) |_| try f.send("\r");
    try f.send("\x1b[B");
    try f.send("my-model");
    try f.see("❯ Use my-model");
    try f.see("my-model · No matching model");
    try f.see("before my-model");
    for ([_]u16{ 3, 5, 9 }) |rows| try t.expect(std.mem.find(u8, try f.screenAt(20, rows), "❯ Use my-model") != null);
    // One row: the arrows stay on it.
    try f.send("\x1b[B");
    // The checks of the save apply. Its refusal leaves the row.
    f.saving = .{ .why = .bad_model };
    try f.send("\r");
    try t.expect(f.s.outcome == null and f.saves == 1);
    try f.see("❯ Use my-model");
    f.saving = null;
    try f.send("\r");
    try t.expect(f.saves == 2);
    try t.expectEqualStrings("my-model", f.model);
}

test "the selected row and the field with the cursor stay in the smallest windows" {
    var f: Fake = undefined;
    try f.init(.compatible);
    defer f.deinit();
    for ([_]Text{ "❯ Auto", "❯ OpenAI comp", ".example/v1", "••••", "❯ atlas-2" }, 0..) |wanted, i| {
        if (i == 2) try f.paste("https://relay.example/v1");
        for ([_]u16{ 3, 5, 9 }) |rows| {
            const screen = try f.screenAt(20, rows);
            errdefer std.debug.print("{d} rows\n{s}\n", .{ rows, screen });
            try t.expect(std.mem.find(u8, screen, wanted) != null);
        }
        if (i == 2) {
            try f.send("\t");
            try f.paste(Fake.secret);
        } else try f.send("\r");
    }
    // A question that does not fit was not asked.
    var g: Fake = undefined;
    try g.init(.compatible);
    defer g.deinit();
    for (0..2) |_| try g.send("\r");
    try g.paste("http://relay.example/v1");
    try g.send("\t");
    try g.paste(Fake.secret);
    try g.send("\r");
    _ = try g.screenAt(20, 3);
    try g.send("\r");
    try t.expectEqual(0, g.requests);
}

test "a changed paste is refused whole" {
    var f: Fake = undefined;
    try f.init(.openai);
    defer f.deinit();
    try f.send("\r");
    try f.send("\r");
    try f.paste(Fake.secret ++ "\n");
    try t.expectEqual(0, f.s.key.line.len);
    try f.see("paste again");
    try f.paste(&@as([8193]u8, @splat('x')));
    try t.expectEqual(0, f.s.key.line.len);
    try f.see("too long");
}

test "setup words a refused file in the interface language" {
    const refusal: @import("hanu_model").Refusal = .{ .cause = .group, .path = "~/.config/hanu" };
    for ([_]Setup.Trouble{ .{ .why = .failed, .refusal = refusal }, .{ .why = .unusable, .refusal = refusal } }, [_]Text{ "設定失敗：", @import("ui.zig").glyph.warn ++ " " }) |trouble, before| {
        var f: Fake = undefined;
        try f.init(.openai);
        defer f.deinit();
        f.s.opts.language = .@"zh-TW";
        f.s.words = &@import("i18n.zig").of(.@"zh-TW").setup;
        f.s.trouble = trouble;
        try f.see(try f.ar.allocator().print("{s}群組可寫入 ~/.config/hanu · 執行 chmod g-w ~/.config/hanu", .{before}));
    }
}

test "a failure stays on the key screen; Ctrl+S goes on with a typed model" {
    var f: Fake = undefined;
    try f.init(.openai);
    defer f.deinit();
    f.reply = .{ .trouble = .{ .why = .status, .detail = "500" } };
    try f.send("\r");
    try f.send("\r");
    try f.send("\x13");
    try f.see("● Key");
    try f.paste(Fake.secret);
    try f.send("\r");
    try f.see("HTTP status 500");
    try f.see("Ctrl+S save anyway");
    try f.send("\x13");
    try f.see("Model ID");
    try f.send("my-model");
    try f.see("Saving removes settings this choice cannot use: before my-model");
    try f.send("\r");
    try t.expectEqualStrings("my-model", f.model);
    try t.expectEqual(.typed, f.key);
}

test "a paste during the request changes nothing" {
    var f: Fake = undefined;
    try f.init(.compatible);
    defer f.deinit();
    try f.send("\r");
    try f.send("\r");
    try f.paste("https://relay.example/v1");
    try f.send("\t");
    try f.paste(Fake.secret);
    // One read: the Enter that starts the request, then two pastes.
    try f.send("\r\x1b[200~x\n\x1b[201~\t\x1b[200~y\x1b[201~");
    try t.expectEqual(.typed, f.key);
    try t.expectEqualStrings(Fake.secret, f.s.key.line.text());
    try t.expectEqualStrings("https://relay.example/v1", f.s.url.text());
    try f.see("Connected to");
}

test "after a changed or partly written file setup only leaves, with exit 1" {
    var f: Fake = undefined;
    try f.init(.anthropic);
    defer f.deinit();
    f.saving = .{ .why = .partial, .detail = "models.json" };
    for (0..4) |_| try f.send("\r");
    try f.see("Only these files were written: models.json");
    try f.send("\x1b");
    try t.expectEqual(1, f.saves);
    try t.expectEqual(1, f.s.outcome.?.quit);
}

test "every screen fits 60 columns and a short window keeps its fields and hints" {
    for ([_]@import("hanu_model").Language{ .en, .@"zh-TW", .@"zh-CN" }) |lang| {
        var f: Fake = undefined;
        try f.init(.compatible);
        defer f.deinit();
        f.s.opts.language = lang;
        f.s.words = &@import("i18n.zig").of(lang).setup;
        const keys = &f.s.words.keys;
        try t.expect(std.mem.find(u8, try f.screenAt(60, 25), f.s.words.preview) != null);
        const steps = [_][]const Text{
            &.{ keys.symbols, keys.quit },          &.{ f.s.words.about[5], keys.back }, &.{ f.s.words.url, f.s.words.key, keys.back },
            &.{ "atlas-2", keys.start, keys.back },
        };
        for (steps, 0..) |wanted, i| {
            for ([_]u16{ 12, 24 }) |rows| {
                const screen = try f.screenAt(60, rows);
                errdefer std.debug.print("{s}\n", .{screen});
                try t.expect(std.mem.find(u8, screen, "…") == null);
                for (wanted) |text| try t.expect(std.mem.find(u8, screen, text) != null);
            }
            if (i == 2) {
                try f.paste("https://relay.example/v1");
                try f.send("\t");
                try f.paste(Fake.secret);
            }
            try f.send("\r");
        }
    }
}
