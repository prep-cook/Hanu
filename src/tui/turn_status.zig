//! One foreground turn can span several measured model responses.
const std = @import("std");
const i18n = @import("i18n.zig");
const cells = @import("cells.zig");
const kit = @import("ui.zig");
const theme = @import("theme.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const Words = i18n.Strings.Turn;
const Turn = @This();

verb: usize = 0,
committed: u64 = 0,
streamed_bytes: u64 = 0,
measured: ?u64 = null,
thinking_since: ?i64 = null,
thought_ms: ?u64 = null,

pub fn init(id: u64) Turn {
    var random = std.Random.DefaultPrng.init(id);
    return .{ .verb = random.random().uintLessThan(usize, i18n.of(.en).turn.live.len) };
}

pub fn stopThinking(t: *Turn, now: i64) void {
    const since = t.thinking_since orelse return;
    t.thought_ms = (t.thought_ms orelse 0) +| @as(u64, @intCast(@max(0, now - since)));
    t.thinking_since = null;
}

pub fn resetResponse(t: *Turn) void {
    t.streamed_bytes = 0;
    t.measured = null;
    t.thinking_since = null;
}

pub fn substitute(a: A, pattern: Text, value: Text) !Text {
    return std.mem.replaceOwned(u8, a, pattern, "N", value);
}

pub fn tokens(t: Turn, a: A, words: *const Words) !Text {
    // Estimate only the unmeasured stream. Never add the provider count to its estimate.
    const n = t.committed +| (t.measured orelse (t.streamed_bytes +| 3) / 4);
    return substitute(a, if (n == 1) words.token else words.tokens, try cells.tokens(a, n));
}

pub fn duration(a: A, ms: u64) !Text {
    if (ms < 1000) return cells.secs(a, ms);
    const seconds = ms / 1000;
    if (seconds < 60) return a.print("{d}s", .{seconds});
    return a.print("{d}m {d}s", .{ seconds / 60, seconds % 60 });
}

pub fn detail(t: Turn, a: A, words: *const Words, effort: Text, elapsed: u64, room: u16) !Text {
    const thought = if (t.thinking_since != null)
        try substitute(a, words.thinking, effort)
    else if (t.thought_ms) |ms|
        try substitute(a, words.thought, try a.print("{d}s", .{ms / 1000}))
    else
        "";
    const tail = try a.print("↓ {s}{s}{s})" ++ kit.glyph.sep ++ "{s}", .{ try t.tokens(a, words), if (thought.len == 0) "" else kit.glyph.sep, thought, words.interrupt });
    if (elapsed >= 5000) {
        const timer = try duration(a, elapsed);
        if (theme.width(timer) +| 5 +| theme.width(tail) <= room) return a.print(" ({s}" ++ kit.glyph.sep ++ "{s}", .{ timer, tail });
    }
    return a.print(" ({s}", .{tail});
}

pub fn timeLocale(env: *const std.process.Environ.Map) bool {
    for ([_]Text{ "LC_ALL", "LC_TIME", "LANG" }) |key| {
        const locale = env.get(key) orelse continue;
        if (locale.len != 0) return twelveHour(locale);
    }
    return false;
}

fn twelveHour(locale: Text) bool {
    // Use the locale territory even on hosts without installed locale data.
    var parts = std.mem.tokenizeAny(u8, std.mem.sliceTo(std.mem.sliceTo(locale, '.'), '@'), "_-");
    const lang = parts.next() orelse return false;
    var territory = parts.next() orelse return std.ascii.eqlIgnoreCase(lang, "en");
    if (territory.len == 4) territory = parts.next() orelse return std.ascii.eqlIgnoreCase(territory, "Hant");
    if (std.ascii.eqlIgnoreCase(lang, "fr") and std.ascii.eqlIgnoreCase(territory, "CA")) return false;
    // Territories that normally use a 12-hour short time (CLDR).
    const regions = "AE AG AL AS AU BB BD BH BM BN BO BS BT CA CO CR CU CY DJ DM DO DZ EC EG EH ER ET " ++
        "FJ FM GD GH GM GR GT GU GY HK HN IN IQ JM JO KH KI KN KP KR KW KY LB LC LR LS LY MH MO MP MR MW " ++
        "MX MY NA NI NZ OM PA PE PG PH PK PR PS PW QA SA SB SD SG SL SO SS SV SY SZ TC TD TN TO TT TW UM " ++
        "US VC VE VG VI VU WS YE";
    var it = std.mem.tokenizeScalar(u8, regions, ' ');
    while (it.next()) |region| {
        if (std.ascii.eqlIgnoreCase(territory, region)) return true;
    }
    return false;
}

/// Read the system zone once, before the TTY loop. No filesystem access during paint.
pub fn zone(a: A, io: std.Io, tz: ?Text) !std.Tz {
    var buf: [512]u8 = undefined;
    const path = if (tz) |name| blk: {
        const id = std.mem.cutPrefix(u8, name, ":") orelse name;
        if (std.mem.find(u8, id, "..") != null) return error.InvalidZone;
        if (std.mem.startsWith(u8, id, "/usr/share/zoneinfo/")) break :blk id;
        break :blk try std.fmt.bufPrint(&buf, "/usr/share/zoneinfo/{s}", .{id});
    } else "/etc/localtime";
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &buf);
    return std.Tz.parse(a, &reader.interface);
}

pub fn localTime(tz: ?*const std.Tz, now: i64) i64 {
    const z = tz orelse return now;
    var it = std.mem.reverseIterator(z.transitions);
    while (it.next()) |transition| {
        if (transition.ts <= now) return now + transition.timetype.offset;
    }
    return now + z.timetypes[0].offset;
}

pub fn clock(a: A, seconds: i64, twelve: bool, words: *const Words) !Text {
    const minute: u16 = @intCast(@divFloor(@mod(seconds, 86400), 60));
    const hour = minute / 60;
    if (!twelve) return a.print("{d:0>2}:{d:0>2}", .{ hour, minute % 60 });
    const time = try a.print("{d}:{d:0>2}", .{ (hour + 11) % 12 + 1, minute % 60 });
    return substitute(a, if (hour < 12) words.am else words.pm, time);
}

test "turn id freezes a cooking pair across repaints and languages" {
    const t = std.testing;
    const first = init(1);
    var different = false;
    for (1..32) |id| {
        const turn = init(id);
        try t.expectEqual(turn.verb, init(id).verb);
        different = different or turn.verb != first.verb;
    }
    try t.expect(different);
}

test "turn duration and local clock boundaries" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]u64{ 500, 12000, 65000 }, [_][]const u8{ "0.5s", "12s", "1m 5s" }) |ms, want| {
        try t.expectEqualStrings(want, try duration(a, ms));
    }
    const pm = 23 * 3600 + 9 * 60;
    const en = &i18n.of(.en).turn;
    try t.expectEqualStrings("11:09 PM", try clock(a, pm, twelveHour("en_US.UTF-8"), en));
    try t.expectEqualStrings("23:09", try clock(a, pm, twelveHour("en_GB.UTF-8"), en));
    try t.expectEqualStrings("00:09", try clock(a, 540, false, en));
    try t.expectEqualStrings("12:00 AM", try clock(a, 0, true, en));
    try t.expectEqualStrings("12:00 PM", try clock(a, 43200, true, en));
    try t.expectEqualStrings("下午 11:09", try clock(a, pm, twelveHour("zh_TW"), &i18n.of(.@"zh-TW").turn));
    try t.expectEqualStrings("23:09", try clock(a, pm, twelveHour("zh_CN"), &i18n.of(.@"zh-CN").turn));
}

test "LC_ALL overrides LC_TIME, which overrides LANG independently of message language" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("LANG", "en_US.UTF-8");
    try env.put("LC_MESSAGES", "zh_CN");
    try t.expect(timeLocale(&env));
    try env.put("LC_TIME", "en_GB");
    try t.expect(!timeLocale(&env));
    try env.put("LC_ALL", "zh-Hant-TW");
    try t.expect(timeLocale(&env));
}
