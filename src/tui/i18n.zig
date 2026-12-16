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
    /// The /help footer and find line. Other viewers show the English table.
    viewer: Viewer,
    /// Transcript cells: grouped Bash calls and stopped background tasks.
    activity: Activity,
};

/// `N` stands for a count and stays as written; the code puts the number in
/// its place. English has a singular and a plural form, Chinese one form for
/// both. The code adds the `…` and the ` · ` separators.
pub const Activity = struct {
    ran_one: []const u8,
    ran_many: []const u8,
    running_one: []const u8,
    running_many: []const u8,
    failed: []const u8,
    expand: []const u8,
    stop_task: []const u8,
    stopped: []const u8,
    cancel_failed: []const u8,
    already_finished: []const u8,
};

/// Key hints first, then find states.
pub const Viewer = struct {
    copy: []const u8,
    find: []const u8,
    next: []const u8,
    wheel: []const u8,
    close: []const u8,
    enter_find: []const u8,
    cancel: []const u8,
    match: []const u8,
    wrapped: []const u8,
    missing: []const u8,
    quit: []const u8,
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

/// Every string of a table in field order. A field is a string, an array of
/// strings or a struct of strings.
fn entries(comptime s: Strings) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (@typeInfo(Strings).@"struct".field_names) |name| {
        const value = @field(s, name);
        out = out ++ switch (@typeInfo(@TypeOf(value))) {
            .pointer => &[_][]const u8{value},
            .array => &value,
            else => blk: {
                var fields: []const []const u8 = &.{};
                for (@typeInfo(@TypeOf(value)).@"struct".field_names) |f| fields = fields ++ &[_][]const u8{@field(value, f)};
                break :blk fields;
            },
        };
    }
    return out;
}

/// Words that are neither symbols nor single letters yet stay English: key
/// names and the argument placeholders.
const literal = [_][]const u8{ "Esc", "Tab", "Enter", "Space", "Backspace", "Home", "End", "PgUp", "PgDn", "Up", "Down", "Left", "Right", "Ctrl", "Alt", "Shift", "NAME", "ID", "PATH", "FOCUS", "KiB", "MiB" };

/// Whether a word of English must appear unchanged in a translation: a
/// literal, a single-letter key, or anything with a digit or symbol, such as
/// `/retry`, `[ID]`, `Ctrl+R`, `↑` or `1-9`.
fn kept(word: []const u8) bool {
    // `a` and `A` are the article.
    if (word.len == 0 or std.mem.eql(u8, word, "a") or std.mem.eql(u8, word, "A")) return false;
    if (word.len == 1) return true;
    for (word) |c| if (!std.ascii.isAlphabetic(c) and c != '\'') return true;
    for (literal) |l| if (std.mem.eql(u8, l, word)) return true;
    return false;
}

/// Whether `c` continues an ASCII word. A hyphen does, so `/usage` is not
/// found in `/usage-extra`.
fn inWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

/// Occurrences of `word` in `text` not inside a longer ASCII word.
fn count(text: []const u8, word: []const u8) usize {
    var n: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| : (from = at + 1) {
        const end = at + word.len;
        const before = at == 0 or !inWord(text[at - 1]);
        const after = end == text.len or !inWord(text[end]);
        n += @intFromBool(before and after);
    }
    return n;
}

/// The first English entry whose translation is empty, has another line count
/// or holds a kept word fewer times. English words split at spaces, then at
/// inner slashes: `Esc/q` keeps `Esc` and `q`; `/retry` and `Ctrl+/` stay whole.
fn mismatch(comptime en: Strings, comptime tr: Strings) ?[]const u8 {
    for (comptime entries(en), comptime entries(tr)) |source, text| {
        if (text.len == 0 or std.mem.countScalar(u8, source, '\n') != std.mem.countScalar(u8, text, '\n')) return source;
        var words = std.mem.tokenizeAny(u8, source, " \n");
        while (words.next()) |w| {
            const word = std.mem.trim(u8, w, ",.:;()&");
            var start: usize = 0;
            for (word, 0..) |c, i| {
                if (c != '/' or i == 0 or i + 1 == word.len) continue;
                if (kept(word[start..i]) and count(text, word[start..i]) < count(source, word[start..i])) return source;
                start = i + 1;
            }
            if (kept(word[start..]) and count(text, word[start..]) < count(source, word[start..])) return source;
        }
    }
    return null;
}

test "every translation keeps the English lines, keys, letters, placeholders and symbols" {
    inline for (comptime std.enums.values(Language)) |lang| if (mismatch(comptime of(.en).*, comptime of(lang).*)) |source| {
        std.debug.print("{t} breaks: {s}\n", .{ lang, source });
        return error.TestUnexpectedResult;
    };
}

fn swap(comptime text: []const u8, comptime old: []const u8, comptime new: []const u8) []const u8 {
    const at = std.mem.find(u8, text, old).?;
    return text[0..at] ++ new ++ text[at + old.len ..];
}

test "a translation that drops a key, a letter key, a placeholder or a line, or renames a command, fails" {
    const tw = comptime of(.@"zh-TW").*;
    const wrong = comptime blk: {
        var arrows = tw;
        arrows.popup_keys[0] = "選擇";
        var letter = tw;
        letter.help = swap(tw.help, "r 重新整理", "重新整理");
        var name = tw;
        name.help = swap(tw.help, "/skill NAME", "/skill");
        var line = tw;
        line.help = swap(tw.help, "\n", " ");
        var command = tw;
        command.about.cost = swap(tw.about.cost, "/usage", "/usage-extra");
        break :blk [_]Strings{ arrows, letter, name, line, command };
    };
    inline for (wrong, 0..) |tr, i| if (mismatch(comptime of(.en).*, tr) == null) {
        std.debug.print("wrong translation {d} passed\n", .{i});
        return error.TestUnexpectedResult;
    };
}
