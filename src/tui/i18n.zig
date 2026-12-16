//! The TUI's own words in each interface language, compiled in: one source
//! file per language, English first. Slash command names, keys, flags, paths,
//! model IDs and config keys stay as written in every language.

const std = @import("std");
const m = @import("hanu_model");

pub const Language = m.Language;

/// Every string the TUI translates. No field has a default, so a language
/// that leaves one out does not compile.
pub const Strings = struct {
    /// The `/` popup's group titles.
    group: struct { session: []const u8, settings: []const u8, view: []const u8, help: []const u8 },
    /// The popup's key hints, flush right on its first row.
    popup_keys: [4][]const u8,
    /// Each command's one-line description, after its argument syntax.
    about: About,
    help_title: []const u8,
    /// The /help body, one topic per line.
    help: []const u8,
};

/// One field per `/` command, named without the slash.
pub const About = struct {
    clear: []const u8,
    rewind: []const u8,
    branch: []const u8,
    @"resume": []const u8,
    rename: []const u8,
    segment: []const u8,
    cancel: []const u8,
    @"ack-effects": []const u8,
    theme: []const u8,
    retry: []const u8,
    context: []const u8,
    compact: []const u8,
    usage: []const u8,
    cost: []const u8,
    logs: []const u8,
    copy: []const u8,
    pager: []const u8,
    image: []const u8,
    bg: []const u8,
    help: []const u8,
    skill: []const u8,
    exit: []const u8,
};

pub fn of(lang: Language) *const Strings {
    return switch (lang) {
        .en => &@import("i18n/en.zig").strings,
        .@"zh-TW" => &@import("i18n/zh_TW.zig").strings,
        .@"zh-CN" => &@import("i18n/zh_CN.zig").strings,
    };
}

/// Every string of a table in field order, with its field path.
fn flat(comptime value: anytype, comptime path: []const u8) []const [2][]const u8 {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |s| blk: {
            var out: []const [2][]const u8 = &.{};
            for (s.field_names) |name| out = out ++ flat(@field(value, name), path ++ "." ++ name);
            break :blk out;
        },
        .array => blk: {
            var out: []const [2][]const u8 = &.{};
            for (value, 0..) |item, i| out = out ++ flat(item, std.fmt.comptimePrint("{s}[{d}]", .{ path, i }));
            break :blk out;
        },
        else => &.{.{ path, value }},
    };
}

/// The parts no translation may change, sorted: `{…}` placeholders, `[…]`
/// argument syntax, `/command` names and key names, once per occurrence.
fn kept(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    const keys = [_][]const u8{ "Ctrl", "Alt", "Shift", "Esc", "Tab", "Enter", "Space", "PgUp", "Home", "Up", "Down", "Backspace" };
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        const before = i == 0 or !std.ascii.isAlphanumeric(text[i - 1]);
        if (c == '{' or c == '[') {
            const close = std.mem.findScalarPos(u8, text, i, if (c == '{') '}' else ']') orelse return error.Unbalanced;
            try out.append(a, text[i .. close + 1]);
            i = close + 1;
        } else if (c == '/' and before and i + 1 < text.len and std.ascii.isLower(text[i + 1])) {
            var end = i + 1;
            while (end < text.len and (std.ascii.isLower(text[end]) or text[end] == '-')) end += 1;
            try out.append(a, text[i..end]);
            i = end;
        } else if (before and std.ascii.isUpper(c)) {
            var end = i;
            while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
            const word = text[i..end];
            for (keys) |k| if (std.mem.eql(u8, k, word)) {
                // A chord runs to the next space or non-ASCII character: `Ctrl+R/↑`, `Alt/Shift+Enter`.
                while (end < text.len and text[end] > ' ' and text[end] < 0x80) end += 1;
                try out.append(a, std.mem.trimEnd(u8, text[i..end], ",.:;)"));
                break;
            };
            i = end;
        } else i += 1;
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.items;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "every language has every string, with the same placeholders, commands, keys and lines" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const source = comptime flat(of(.en).*, "");
    var bad: usize = 0;
    inline for (comptime std.enums.values(Language)) |lang| {
        const table = comptime flat(of(lang).*, "");
        comptime std.debug.assert(table.len == source.len);
        for (source, table) |en, tr| {
            const want = try kept(a, en[1]);
            const got = try kept(a, tr[1]);
            const same = want.len == got.len and for (want, got) |x, y| {
                if (!std.mem.eql(u8, x, y)) break false;
            } else true;
            const lines = std.mem.countScalar(u8, en[1], '\n') == std.mem.countScalar(u8, tr[1], '\n');
            if (tr[1].len == 0 or !same or !lines) {
                std.debug.print("{t}{s}: kept {f} want {f}; lines {}\n", .{ lang, tr[0], std.json.fmt(got, .{}), std.json.fmt(want, .{}), lines });
                bad += 1;
            }
        }
    }
    try t.expectEqual(0, bad);
}

test "the kept parts of a string" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const got = try kept(ar.allocator(), "/rewind [ID] · Ctrl+R/↑ older, Esc/q close {d} files · Alt/Shift+Enter · PgUp/Home · Esc/q · 按 Tab 補全");
    const want = [_][]const u8{ "/rewind", "Alt/Shift+Enter", "Ctrl+R/", "Esc/q", "Esc/q", "PgUp/Home", "Tab", "[ID]", "{d}" };
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}
