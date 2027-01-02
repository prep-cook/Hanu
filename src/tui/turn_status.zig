//! One foreground turn can span several measured model responses.
const std = @import("std");
const i18n = @import("i18n.zig");
const m = @import("hanu_model");
const cells = @import("cells.zig");
const kit = @import("ui.zig");
const theme = @import("theme.zig");
const A = std.mem.Allocator;
const Text = []const u8;
const Words = i18n.Strings.Turn;
const Turn = @This();

verb: usize = 0,
/// Not a turn: a command the user typed runs.
command: bool = false,
committed: Count = .{},
streamed_bytes: u64 = 0,
measured: u64 = 0,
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
    t.measured = 0;
    t.thinking_since = null;
}

/// A status error for the screen: its fixed words translated, the provider's
/// own message kept. Headless and JSON output keep the English text.
pub fn problem(a: A, lang: m.Language, msg: Text) !Text {
    const words = &i18n.of(lang).chat;
    const trouble = &i18n.of(lang).setup.trouble;
    const sep: Text = if (lang == .en) ": " else "：";
    var rest = msg;
    var billed: Text = "";
    if (std.mem.cutSuffix(u8, rest, "; attempt may have been billed; cost unknown")) |head| {
        rest = head;
        billed = try a.print(" · {s}", .{words.billed});
    }
    if (std.mem.cut(u8, rest, " attempts timed out: ")) |parts| if (std.mem.cutLast(u8, parts[0], ": ")) |said| {
        if (std.fmt.parseUnsigned(u8, said[1], 10)) |n| {
            const text = try a.print("{s}{s}{s}", .{ try counted(a, words.timeouts, n), sep, try timeout(a, words, parts[1]) orelse parts[1] });
            if (std.mem.eql(u8, said[0], "drop")) return a.print("{s}{s}", .{ text, billed });
            rest = try a.print("{s}: {s}", .{ said[0], text });
        } else |_| {}
    };
    // After an HTTP status comes the provider's own text.
    const own = !std.mem.startsWith(u8, rest, "http ");
    if (own) {
        if (std.mem.cut(u8, rest, ": no gateway request sent; run hanu setup, or export ")) |parts| {
            if (std.mem.cut(u8, parts[1], " with your API key")) |env| return substitute(a, words.no_request, env[0]);
        }
        if (std.mem.find(u8, rest, ": no gateway request sent; set worker_api_key_env to ") != null) return a.dupe(u8, words.no_worker_key);
        if (std.mem.find(u8, rest, ": no gateway request sent; ") != null and std.mem.endsWith(u8, rest, "; worker keys are for the flat gateway only")) return a.dupe(u8, words.flat_worker_key);
    }
    if (std.mem.cutPrefix(u8, rest, "cannot connect to ")) |target| if (std.mem.cutLast(u8, target, ": ")) |parts| {
        const hint = if (std.mem.startsWith(u8, parts[1], "connection refused")) words.connect_refused else if (std.mem.find(u8, parts[1], "timed out") != null) words.connect_timeout else parts[1];
        return a.print("{s}{s}{s}", .{ try substitute(a, trouble.unreachable_host, parts[0]), sep, hint });
    };
    if (std.mem.cutPrefix(u8, rest, "drop: ")) |text| if (try timeout(a, words, text)) |said| return a.print("{s}{s}", .{ said, billed });
    if (std.mem.startsWith(u8, rest, "protocol: sse ToolCallIndexGap")) return a.print("{s}{s}", .{ words.call_gap, billed });
    if (std.mem.startsWith(u8, rest, "InvalidToolCalls: ")) return words.invalid_calls;
    const known: []const struct { Text, Text } = &.{ .{ "http 401", trouble.rejected }, .{ "http 403", trouble.refused }, .{ "http 429", words.limited } };
    for (known) |k| {
        const tail = std.mem.cutPrefix(u8, rest, k[0]) orelse continue;
        const head, const said = std.mem.cut(u8, tail, ": ") orelse .{ tail, "" };
        const wait = if (std.mem.cutPrefix(u8, head, ", retry after ")) |n| try substitute(a, words.retry_after, n) else null;
        // Without its number the 429 label leaves a narrow status line room for the wait.
        const label = if (wait == null) k[1] else std.mem.cutSuffix(u8, k[1], " (429)") orelse std.mem.cutSuffix(u8, k[1], "（429）") orelse k[1];
        return a.print("{s}{s}{s}{s}{s}", .{ label, wait orelse head, if (said.len == 0) "" else sep, said, billed });
    }
    return a.print("{s}{s}", .{ rest, billed });
}

/// Hanu's own words for a wait that ran out.
fn timeout(a: A, words: *const i18n.Strings.Chat, text: Text) !?Text {
    if (std.mem.eql(u8, text, "response headers timed out")) return words.response_timeout;
    const n = std.mem.cutSuffix(u8, std.mem.cutPrefix(u8, text, "no data for ") orelse return null, " s") orelse return null;
    return try substitute(a, words.no_data, n);
}

/// `pattern` with its placeholder `N` replaced by `value`. `N` stands alone,
/// so `No` stays, or starts a unit that is the whole pattern, such as `Ns`.
pub fn substitute(a: A, pattern: Text, value: Text) !Text {
    const unit = std.mem.findScalar(u8, pattern, ' ') == null;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, pattern, from, 'N')) |at| : (from = at + 1) {
        const before = at == 0 or !std.ascii.isAlphanumeric(pattern[at - 1]);
        const after = unit or at + 1 == pattern.len or !std.ascii.isAlphanumeric(pattern[at + 1]);
        if (before and after) return a.print("{s}{s}{s}", .{ pattern[0..at], value, pattern[at + 1 ..] });
    }
    return a.dupe(u8, pattern);
}

pub fn counted(a: A, pattern: Text, n: u64) !Text {
    var buf: [20]u8 = undefined;
    return substitute(a, pattern, try std.fmt.bufPrint(&buf, "{d}", .{n}));
}

const Count = struct { value: u64 = 0, estimated: bool = false };

fn total(t: Turn, output: u64) Count {
    // Chat commits an empty usage snapshot when the provider supplies no valid counts.
    const estimate = output == 0 and t.streamed_bytes != 0;
    return .{
        .value = t.committed.value +| if (estimate) (t.streamed_bytes +| 3) / 4 else output,
        .estimated = t.committed.estimated or estimate,
    };
}

pub fn commitResponse(t: *Turn, output: u64) void {
    t.committed = t.total(output);
    t.resetResponse();
}

pub fn tokens(t: Turn, a: A, words: *const Words) !Text {
    const count = t.total(t.measured);
    const n = try cells.tokens(a, count.value);
    const value = if (count.estimated) try a.print("~{s}", .{n}) else n;
    return substitute(a, if (count.value == 1) words.token else words.tokens, value);
}

pub fn duration(a: A, ms: u64, words: *const Words) !Text {
    const seconds = ms / 1000;
    if (ms < 1000) return substitute(a, words.seconds, try a.print("0.{d}", .{ms / 100}));
    const secs = try counted(a, words.seconds, seconds % 60);
    if (seconds < 60) return secs;
    const mins = try counted(a, words.minutes, seconds / 60);
    return a.print("{s} {s}", .{ mins, secs });
}

pub fn detail(t: Turn, a: A, words: *const Words, effort: Text, elapsed: u64, room: u16) !Text {
    const thought = if (t.thinking_since != null)
        try substitute(a, words.thinking, effort)
    else if (t.thought_ms) |ms|
        try substitute(a, words.thought, try duration(a, ms, words))
    else
        "";
    const tail = try a.print("↓ {s}{s}{s})", .{ try t.tokens(a, words), if (thought.len == 0) "" else kit.glyph.sep, thought });
    if (elapsed >= 5000) {
        const timer = try duration(a, elapsed, words);
        if (theme.width(timer) +| 5 +| theme.width(tail) <= room) return a.print(" ({s}" ++ kit.glyph.sep ++ "{s}", .{ timer, tail });
    }
    return a.print(" ({s}", .{tail});
}

pub fn timeLocale(a: A, io: std.Io, env: *const std.process.Environ.Map) bool {
    for ([_]Text{ "LC_ALL", "LC_TIME", "LANG" }) |key| {
        const locale = env.get(key) orelse continue;
        if (locale.len != 0) return twelveHour(a, io, locale) catch false;
    }
    return false;
}

// The static Linux build has no libc. Ask the system for T_FMT once at startup.
fn twelveHour(a: A, io: std.Io, locale: Text) !bool {
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("LC_ALL", locale);
    const result = try std.process.run(a, io, .{
        .argv = &.{ "/usr/bin/locale", "t_fmt" },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(200) } },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success() or result.stderr.len != 0 or result.stdout.len == 0) return error.LocaleUnavailable;
    return twelveHourFormat(result.stdout);
}

fn twelveHourFormat(format: Text) bool {
    var rest = format;
    while (std.mem.findScalar(u8, rest, '%')) |i| {
        rest = std.mem.trimStart(u8, rest[i + 1 ..], "-_0EO");
        if (rest.len == 0) break;
        if (std.mem.findScalar(u8, "rIlpP", rest[0]) != null) return true;
        rest = rest[1..];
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
    const en = &i18n.of(.en).turn;
    for ([_]u64{ 500, 12000, 65000 }, [_][]const u8{ "0.5s", "12s", "1m 5s" }) |ms, want| {
        try t.expectEqualStrings(want, try duration(a, ms, en));
    }
    const pm = 23 * 3600 + 9 * 60;
    try t.expectEqualStrings("11:09 PM", try clock(a, pm, true, en));
    try t.expectEqualStrings("23:09", try clock(a, pm, false, en));
    try t.expectEqualStrings("00:09", try clock(a, 540, false, en));
    try t.expectEqualStrings("12:00 AM", try clock(a, 0, true, en));
    try t.expectEqualStrings("12:00 PM", try clock(a, 43200, true, en));
    try t.expectEqualStrings("下午 11:09", try clock(a, pm, true, &i18n.of(.@"zh-TW").turn));
    try t.expectEqualStrings("23:09", try clock(a, pm, false, &i18n.of(.@"zh-CN").turn));
}

test "T_FMT uses a 12-hour directive or a period marker" {
    const t = std.testing;
    for ([_]Text{ "%r", "%I:%M:%S %p", "%p %l:%M", "%OI:%M" }) |fmt| try t.expect(twelveHourFormat(fmt));
    for ([_]Text{ "%T", "%H:%M:%S", "%%r", "" }) |fmt| try t.expect(!twelveHourFormat(fmt));
}

test "installed US and Australian clock formats follow LC_ALL, LC_TIME, then LANG" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("LANG", "en_US.UTF-8");
    try env.put("LC_MESSAGES", "zh_CN");
    try env.put("LC_ALL", "missing_LOCALE");
    try t.expect(!timeLocale(t.allocator, t.io, &env));
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    _ = twelveHour(t.allocator, t.io, "en_US.UTF-8") catch return error.SkipZigTest;
    _ = twelveHour(t.allocator, t.io, "en_AU.UTF-8") catch return error.SkipZigTest;
    try env.put("LC_ALL", "");
    try t.expect(timeLocale(t.allocator, t.io, &env));
    try env.put("LC_TIME", "en_AU.UTF-8");
    try t.expect(!timeLocale(t.allocator, t.io, &env));
    try env.put("LC_ALL", "en_US.UTF-8");
    try t.expect(timeLocale(t.allocator, t.io, &env));
}

test "Chinese duration precedes the local completion time" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]i18n.Language{ .@"zh-TW", .@"zh-CN" }, [_]Text{ "燜煮了 5 秒", "焖煮了 5 秒" }) |lang, want| {
        const words = &i18n.of(lang).turn;
        try t.expectEqualStrings("1 分 5 秒", try duration(a, 65000, words));
        try t.expectEqualStrings("0.5 秒", try duration(a, 500, words));
        try t.expectEqualStrings(want, try substitute(a, words.past[6], try duration(a, 5000, words)));
        try t.expectEqualStrings("上午 10:06 完成", try substitute(a, words.done, try clock(a, 36360, true, words)));
    }
}

test "a status error translates its fixed words and keeps the provider's message" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][2]Text{
        .{ "Responses: no gateway request sent; run hanu setup, or export HANU_API_KEY with your API key and restart Hanu", "未傳送請求 · 執行 hanu setup 或設定 HANU_API_KEY" },
        .{ "http 401: bad key", "金鑰不正確（401）：bad key" },
        .{ "http 429: slow down", "請求過多（429）：slow down" },
        .{ "http 429, retry after 46m18s: slow down: later", "請求過多，46m18s 後可重試：slow down: later" },
        .{ "http 429, retry after 46m18s", "請求過多，46m18s 後可重試" },
        .{ "http 401, retry after 46m18s: bad key", "金鑰不正確（401），46m18s 後可重試：bad key" },
        .{ "http 503, retry after 46m18s: busy", "http 503, retry after 46m18s: busy" },
        .{ "cannot connect to http://127.0.0.1:1: connection refused; set base_url or run a gateway there", "連不上 http://127.0.0.1:1：連線被拒 · 檢查 base_url" },
        .{ "drop: response headers timed out; attempt may have been billed; cost unknown", "回應逾時 · 本次嘗試可能已計費，費用未知" },
        .{ "protocol: sse ToolCallIndexGap (type=function); attempt may have been billed; cost unknown", "工具呼叫編號有空缺，未執行 · 本次嘗試可能已計費，費用未知" },
        .{ "InvalidToolCalls: 3 consecutive responses had only invalid tool calls", "連續 3 次回應只有無效的工具呼叫，均未執行" },
        .{ "http 400: protocol: sse ToolCallIndexGap", "http 400: protocol: sse ToolCallIndexGap" },
        .{ "drop: no data for 300 s; attempt may have been billed; cost unknown", "300 秒內無資料 · 本次嘗試可能已計費，費用未知" },
        .{ "drop: 2 attempts timed out: no data for 300 s; attempt may have been billed; cost unknown", "2 次逾時：300 秒內無資料 · 本次嘗試可能已計費，費用未知" },
        .{ "drop: 2 attempts timed out: response headers timed out", "2 次逾時：回應逾時" },
        .{ "http 503: 2 attempts timed out: no data for 300 s", "http 503: 2 次逾時：300 秒內無資料" },
        .{ "http 503: 2 attempts timed out: busy", "http 503: 2 次逾時：busy" },
        .{ "http 429: 2 attempts timed out: no data for 300 s", "請求過多（429）：2 次逾時：300 秒內無資料" },
        .{ "http 500: many attempts timed out: busy", "http 500: many attempts timed out: busy" },
        .{ "http 500: oops", "http 500: oops" },
        .{ "http 429: upstream response headers timed out, trace 4", "請求過多（429）：upstream response headers timed out, trace 4" },
        .{ "http 504: response headers timed out", "http 504: response headers timed out" },
    }) |case| try std.testing.expectEqualStrings(case[1], try problem(a, .@"zh-TW", case[0]));
    try std.testing.expectEqualStrings("2 次超时：300 秒内无数据", try problem(a, .@"zh-CN", "drop: 2 attempts timed out: no data for 300 s"));
    const long = "http 429, retry after 46m18s: usage limit reached";
    try std.testing.expectEqualStrings("Too many requests, retry after 46m18s: usage limit reached", try problem(a, .en, long));
    try std.testing.expectEqualStrings("请求过多，46m18s 后可重试：usage limit reached", try problem(a, .@"zh-CN", long));
    const no_key = "Responses: no gateway request sent; set worker_api_key_env to the variable that holds the worker key and restart Hanu";
    const flat_only = "gw: no gateway request sent; GW_KEY is unset or empty; worker keys are for the flat gateway only";
    for ([_]i18n.Language{ .@"zh-TW", .@"zh-CN" }, [_][2]Text{
        .{ "尚未送出 · 未設定 worker 金鑰（worker_api_key_env）", "尚未送出 · worker 金鑰僅適用於頂層 base_url" },
        .{ "尚未发送 · 未设置 worker 密钥（worker_api_key_env）", "尚未发送 · worker 密钥仅适用于顶层 base_url" },
    }) |lang, want| {
        try std.testing.expectEqualStrings(want[0], try problem(a, lang, no_key));
        try std.testing.expectEqualStrings(want[1], try problem(a, lang, flat_only));
    }
}
