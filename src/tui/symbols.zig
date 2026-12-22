//! The symbols this terminal can draw. One cell replaces one cell as rows are
//! printed; the transcript and the committed rows keep the original text.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const mem = std.mem;
const Env = std.process.Environ.Map;

pub const Set = enum { unicode, nerd, ascii };

/// The bare Linux console: 16 colours and one small font.
pub fn console(env: *const Env) bool {
    return mem.eql(u8, env.get("TERM") orelse "", "linux");
}

/// `auto` is ASCII on the Linux console and in a locale that is not UTF-8. An
/// unset locale counts as UTF-8, since containers often set none. No terminal
/// reports its font, so Nerd Font icons are only ever chosen by name.
pub fn resolve(env: *const Env, requested: m.Symbols) Set {
    switch (requested) {
        .auto => {},
        inline else => |set| return @field(Set, @tagName(set)),
    }
    if (console(env)) return .ascii;
    const locale = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        if (env.get(name)) |value| if (value.len != 0) break value;
    } else return .unicode;
    for ([_][]const u8{ "UTF-8", "UTF8" }) |charset| if (std.ascii.findIgnoreCase(locale, charset) != null) return .unicode;
    return .ascii;
}

const Table = std.StaticStringMap([]const u8);

/// Only the pictures. `≈` in an answer stays a sign, so the working mark
/// stands still on `≋`.
const nerd = Table.initComptime(.{
    .{ "≋", "\u{f065a}" }, // pot-steam
    .{ "◒", "\u{f0617}" }, // bowl
    .{ "✓", "\u{f012c}" }, // check
    .{ "❯", "\u{f0142}" }, // chevron-right
});

/// The console's default font has light box lines, blocks, arrows, `·` and
/// `≈`; the rest of what Hanu draws is replaced.
const ascii = Table.initComptime(.{
    .{ "❯", ">" },
    .{ "›", ">" },
    .{ "‹", "<" },
    .{ "▸", ">" },
    .{ "●", "*" },
    .{ "◆", "*" },
    .{ "○", "o" },
    .{ "◇", "o" },
    .{ "◐", "%" },
    .{ "◒", "u" },
    .{ "▲", "!" },
    .{ "✓", "+" },
    .{ "⎿", "\\" },
    .{ "∼", "~" },
    .{ "≋", "~" },
    .{ "⋮", ":" },
    .{ "⌕", "/" },
    .{ "…", "." },
    .{ "•", "-" },
    .{ "−", "-" },
    .{ "–", "-" },
    .{ "—", "-" },
    .{ "×", "x" },
    .{ "≠", "!" },
    .{ "“", "\"" },
    .{ "”", "\"" },
    .{ "‘", "'" },
    .{ "’", "'" },
    .{ "╭", "┌" },
    .{ "╮", "┐" },
    .{ "╰", "└" },
    .{ "╯", "┘" },
    .{ "━", "=" },
    .{ "▔", "─" },
    .{ "▕", "│" },
    .{ "▎", "│" },
    .{ "🖼", "#" },
});

pub fn glyph(set: Set, g: []const u8) []const u8 {
    if (g.len < 2) return g;
    return switch (set) {
        .unicode => g,
        .nerd => nerd.get(g) orelse g,
        .ascii => ascii.get(g) orelse g,
    };
}

/// Every frame reaches the terminal through here.
pub fn render(set: Set, vx: *v.Vaxis, w: *std.Io.Writer) !void {
    if (set != .unicode) for (vx.screen.buf) |*cell| {
        if (cell.char.width == 1) cell.char.grapheme = glyph(set, cell.char.grapheme);
        // The console dims every background, so two halves of one colour would differ.
        if (set == .ascii and cell.style.fg.eql(cell.style.bg) and mem.eql(u8, cell.char.grapheme, "▀")) cell.char.grapheme = "█";
    };
    try vx.render(w);
}

/// What the replaced text may still hold: glyphs of the kernel's own font.
pub const console_font = "·─│├┤┬┴┼┌┐└┘▀▄█░▒▓↑↓←→≈Σé";

test "auto draws ASCII on the console and outside UTF-8, and a named set always wins" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    try t.expectEqual(.unicode, resolve(&env, .auto));
    for ([_]struct { []const u8, []const u8, Set }{
        .{ "LANG", "C", .ascii },
        .{ "LANG", "en_US.UTF-8", .unicode },
        .{ "LC_CTYPE", "en_US.ISO-8859-1", .ascii },
        .{ "LC_CTYPE", "UTF-8", .unicode }, // macOS over SSH
        .{ "LC_ALL", "POSIX", .ascii },
        .{ "LC_ALL", "zh_TW.utf8", .unicode },
        .{ "TERM", "xterm", .unicode },
        .{ "TERM", "linux", .ascii },
    }) |case| {
        try env.put(case[0], case[1]);
        try t.expectEqual(case[2], resolve(&env, .auto));
        for ([_]m.Symbols{ .unicode, .nerd, .ascii }) |named| try t.expectEqualStrings(@tagName(named), @tagName(resolve(&env, named)));
    }
}

fn onConsole(text: []const u8) !void {
    var it = v.unicode.graphemeIterator(text);
    while (it.next()) |g| {
        const shown = glyph(.ascii, g.bytes(text));
        errdefer std.debug.print("not on the console: {s} in {s}\n", .{ shown, text });
        try std.testing.expect(shown.len == 1 or mem.find(u8, console_font, shown) != null);
        try std.testing.expectEqual(1, v.gwidth.gwidth(g.bytes(text), .unicode));
        try std.testing.expectEqual(1, v.gwidth.gwidth(shown, .unicode));
    }
}

fn everyString(value: anytype) !void {
    const T = @TypeOf(value);
    if (T == []const u8) return onConsole(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names) |name| try everyString(@field(value, name)),
        .array => for (value) |item| try everyString(item),
        .pointer => |info| if (info.size == .slice) for (value) |item| try everyString(item),
        .optional => if (value) |item| try everyString(item),
        else => {},
    }
}

test "the console can draw every glyph and every English line, one cell for one cell" {
    const glyphs = @import("ui.zig").glyph;
    inline for (@typeInfo(glyphs).@"struct".decl_names) |name| {
        const value = @field(glyphs, name);
        if (@TypeOf(value) == [4][]const u8 or @TypeOf(value) == [5][]const u8) {
            for (value) |g| try onConsole(g);
        } else try onConsole(value);
    }
    try everyString(@import("i18n.zig").of(.en).*);
    // Markdown and images spell their own.
    try onConsole("•─│├┤┬┴┼╭╮╰╯▀▄▎🖼×…“”‘’–—");
    for (nerd.values()) |icon| try std.testing.expectEqual(1, v.gwidth.gwidth(icon, .unicode));
}
