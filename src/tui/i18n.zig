//! The TUI's own words in each interface language, compiled in: one source
//! file per language, English first. Slash command names, keys, flags, paths,
//! model IDs and config keys stay as written in every language.

const std = @import("std");
const m = @import("hanu_model");

pub const Language = m.Language;

pub const Strings = @import("i18n/strings.zig");

pub fn of(lang: Language) *const Strings {
    return switch (lang) {
        .en => &@import("i18n/en.zig").strings,
        .@"zh-TW" => &@import("i18n/zh_TW.zig").strings,
        .@"zh-CN" => &@import("i18n/zh_CN.zig").strings,
    };
}

/// Every string of a table in field order, walking structs, arrays and slices.
fn entries(comptime value: anytype) []const []const u8 {
    @setEvalBranchQuota(20000);
    const T = @TypeOf(value);
    if (T == []const u8) return &.{value};
    var out: []const []const u8 = &.{};
    switch (@typeInfo(T)) {
        .@"struct" => for (@typeInfo(T).@"struct".field_names) |f| {
            out = out ++ entries(@field(value, f));
        },
        .array => for (value) |item| {
            out = out ++ entries(item);
        },
        .pointer => for (value) |item| {
            out = out ++ entries(item);
        },
        else => @compileError("not a string table: " ++ @typeName(T)),
    }
    return out;
}

/// Words that are neither symbols nor single letters yet stay English: key
/// names and the argument placeholders.
const literal = [_][]const u8{ "Esc", "Tab", "Enter", "Space", "Backspace", "Home", "End", "PgUp", "PgDn", "Up", "Down", "Left", "Right", "Ctrl", "Alt", "Shift", "NAME", "ID", "PATH", "FOCUS", "NOTE", "KiB", "MiB" };

/// Whether a word of English must appear unchanged in a translation: a
/// literal, a single-letter key, or anything with a digit or symbol, such as
/// `/retry`, `[ID]`, `Ctrl+R`, `↑` or `1-9`.
fn kept(word: []const u8) bool {
    // `a` and `A` are the article.
    if (word.len == 0 or std.mem.eql(u8, word, "a") or std.mem.eql(u8, word, "A")) return false;
    if (word.len == 1) return true;
    // A hyphen in prose is not a shortcut or a flag.
    if (std.mem.eql(u8, word, "re-reads") or std.mem.eql(u8, word, "read-only") or std.mem.eql(u8, word, "auto-retry") or std.mem.eql(u8, word, "pre-edit")) return false;
    // The count of hidden dock rows reads as a phrase, without the plus sign.
    if (std.mem.eql(u8, word, "+N")) return false;
    // The paste label in /help is translated as in the composer.
    if (std.mem.eql(u8, word, "[pasted") or std.mem.eql(u8, word, "lines]")) return false;
    // Accented cooking verbs are words, not literal symbols.
    var parts = std.mem.splitSequence(u8, word, "é");
    while (parts.next()) |part| {
        for (part) |c| if (!std.ascii.isAlphabetic(c) and c != '\'') return true;
    }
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
/// A translation with another number of /help rows fails on its first entry.
fn mismatch(comptime en: Strings, comptime tr: Strings) ?[]const u8 {
    @setEvalBranchQuota(4000);
    for (en.help.groups, tr.help.groups) |source, translated| {
        if (source.rows.len != translated.rows.len) return source.title;
    }
    if (en.help.fullscreen.len != tr.help.fullscreen.len) return en.help_title;
    const sources = comptime entries(en);
    const texts = comptime entries(tr);
    if (sources.len != texts.len) return sources[0];
    for (sources, texts) |source, text| {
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

    const t = std.testing;
    try t.expectEqualStrings("只回溯對話 · 工作區檔案和 Git 不會還原", of(.@"zh-TW").viewer.navigation);
    try t.expectEqualStrings("只回退对话 · 工作区文件和 Git 不会还原", of(.@"zh-CN").viewer.navigation);
}

fn swap(comptime text: []const u8, comptime old: []const u8, comptime new: []const u8) []const u8 {
    const at = std.mem.find(u8, text, old).?;
    return text[0..at] ++ new ++ text[at + old.len ..];
}

test "a translation that drops a key, a letter key, a line or a /help row, or renames a command, fails" {
    const tw = comptime of(.@"zh-TW").*;
    const wrong = comptime blk: {
        var arrows = tw;
        arrows.popup_keys[0] = "選擇";
        var letter = tw;
        letter.viewer.copy = swap(tw.viewer.copy, "y ", "");
        var line = tw;
        line.about.skill = tw.about.skill ++ "\n";
        var key = tw;
        const rows = renamed: {
            var r = tw.help.groups[0].rows[0..tw.help.groups[0].rows.len].*;
            r[0].key = "送出";
            break :renamed r;
        };
        key.help.groups[0].rows = &rows;
        var short = tw;
        short.help.groups[1].rows = tw.help.groups[1].rows[1..];
        // Same flattened length, wrong group boundaries.
        var regrouped = tw;
        const first = tw.help.groups[0].rows;
        regrouped.help.groups[0].rows = first[0 .. first.len - 1];
        regrouped.help.groups[1].rows = first[first.len - 1 ..] ++ tw.help.groups[1].rows;
        var command = tw;
        command.about.cost = swap(tw.about.cost, "/usage", "/usage-extra");
        break :blk [_]Strings{ arrows, letter, line, key, short, regrouped, command };
    };
    inline for (wrong, 0..) |tr, i| if (mismatch(comptime of(.en).*, tr) == null) {
        std.debug.print("wrong translation {d} passed\n", .{i});
        return error.TestUnexpectedResult;
    };
}

test "every placeholder takes its value in every language" {
    @setEvalBranchQuota(20000);
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const substitute = @import("turn_status.zig").substitute;
    inline for (comptime std.enums.values(Language)) |lang| {
        for (comptime entries(of(.en).*), comptime entries(of(lang).*)) |source, text| {
            const n = count(text, "N");
            if (count(source, "N") == 0) continue;
            const out = try substitute(a, text, "7");
            try t.expectEqual(n - 1, count(out, "N"));
            try t.expect(std.mem.find(u8, out, "7") != null);
        }
        for (of(lang).settings.duration_units ++ .{ of(lang).turn.seconds, of(lang).turn.minutes }) |unit| {
            const out = try substitute(a, unit, "7");
            try t.expect(out[0] == '7' and std.mem.eql(u8, out[1..], unit[1..]));
        }
    }
    const words = &of(.en).setup.trouble;
    try t.expectEqualStrings("No secure connection to 127.0.0.1:1", try substitute(a, words.tls, "127.0.0.1:1"));
    try t.expectEqualStrings(words.no_list, try substitute(a, words.no_list, "x"));
    try t.expect(std.mem.endsWith(u8, try substitute(a, of(.en).chat.lost, "bg-1-1-1"), "No rerun or rollback."));
    try t.expectEqualStrings("无法和 h 建立加密连接", try substitute(a, of(.@"zh-CN").setup.trouble.tls, "h"));
}

test "every refusal keeps its path and command in every language" {
    const t = std.testing;
    const a = t.allocator;
    for (std.enums.values(Language)) |lang| for (std.enums.values(m.Refusal.Cause)) |cause| {
        const refusal: m.Refusal = .{ .cause = cause, .path = "~/.config/hanu/x" };
        const en = try refusal.text(a, &of(.en).config.refusal);
        defer a.free(en);
        const text = try refusal.text(a, &of(lang).config.refusal);
        defer a.free(text);
        try t.expectEqual(lang == .en, std.mem.eql(u8, en, text));
        try t.expect(std.mem.findAny(u8, text, "{}") == null);
        try t.expectEqual(count(en, "x"), count(text, "x"));
        if (std.mem.find(u8, en, "chmod")) |at| try t.expect(std.mem.endsWith(u8, text, en[at..]));
    };
}

test "/help shows the paste label as the composer draws it" {
    const t = std.testing;
    const a = t.allocator;
    var e: @import("editor.zig").Editor = .{};
    defer e.deinit(a);
    e.startPaste();
    for (0..20) |_| _ = try e.press(a, .{ .codepoint = 0, .text = "x\n" }, true, false, 0);
    _ = try e.endPaste(a);
    for (std.enums.values(Language)) |lang| {
        var buf: [32]u8 = undefined;
        const label = try std.mem.replaceOwned(u8, a, e.label(&buf, .{ .text = "", .slot = 0 }, lang), "20", "N");
        defer a.free(label);
        var found = false;
        for (of(lang).help.groups) |g| for (g.rows) |row| {
            found = found or std.mem.startsWith(u8, row.about, label);
        };
        try t.expect(found);
    }
}

test "time, display mode and viewer source have independent Chinese meanings" {
    const t = std.testing;
    const en = of(.en);
    try t.expectEqualStrings(en.sessions.now, en.viewer.now);
    try t.expectEqualStrings(en.tui.modes.default, en.viewer.inline_badge);
    for ([_]Language{ .@"zh-CN", .@"zh-TW" }, [_][4][]const u8{
        .{ "刚刚", "当前", "行内", "内嵌" },
        .{ "剛剛", "目前", "行內", "內嵌" },
    }) |lang, expected| {
        const words = of(lang);
        try t.expectEqualStrings(expected[0], words.sessions.now);
        try t.expectEqualStrings(expected[1], words.viewer.now);
        try t.expectEqualStrings(expected[2], words.tui.modes.default);
        try t.expectEqualStrings(expected[3], words.viewer.inline_badge);
    }
}
