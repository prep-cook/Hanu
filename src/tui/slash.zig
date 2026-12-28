//! The `/` command registry and the popup that lists it above the composer.

const std = @import("std");
const ListCursor = @import("list_cursor.zig");
const v = @import("vaxis");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const i18n = @import("i18n.zig");
const mem = std.mem;

pub const Group = enum { session, settings, view, help };

pub const Args = enum { none, optional, required };

pub const Command = struct {
    name: []const u8,
    group: Group,
    args: Args = .none,
    /// Argument syntax shown before the description; never translated.
    usage: []const u8 = "",
    /// Tab completes these after `name `.
    subs: []const []const u8 = &.{},
    /// Other names, without `/`. They find and run the command.
    aliases: []const []const u8 = &.{},
};

/// Registry order is completion order: Tab and Enter pick the first match.
pub const registry = [_]Command{
    .{ .name = "/clear", .group = .session, .aliases = &.{ "new", "reset" } },
    .{ .name = "/rewind", .group = .session, .args = .optional, .usage = "[ID]", .aliases = &.{ "undo", "checkpoint" } },
    .{ .name = "/branch", .group = .session, .args = .required, .usage = "NAME [ID]" },
    .{ .name = "/resume", .group = .session, .aliases = &.{ "sessions", "continue" } },
    .{ .name = "/rename", .group = .session, .args = .optional, .usage = "[NAME]" },
    .{ .name = "/segment", .group = .session },
    .{ .name = "/cancel", .group = .session, .aliases = &.{"stop"} },
    .{ .name = "/ack-effects", .group = .session },
    .{ .name = "/model", .group = .settings, .args = .optional, .usage = "[ID]", .aliases = &.{ "models", "provider" } },
    .{ .name = "/effort", .group = .settings, .aliases = &.{ "reasoning", "thinking" } },
    .{ .name = "/theme", .group = .settings, .args = .optional, .usage = "[NAME]", .aliases = &.{"colors"} },
    .{ .name = "/retry", .group = .settings, .args = .optional, .usage = "[on|off|status]", .subs = &.{ "status", "on", "off" } },
    .{ .name = "/tui", .group = .settings, .args = .optional, .usage = "[fullscreen|default]", .subs = &.{ "fullscreen", "default" }, .aliases = &.{"fullscreen"} },
    .{ .name = "/context", .group = .view, .aliases = &.{"ctx"} },
    // After /context: `/co` Enter must open the free view, not send a model turn.
    .{ .name = "/compact", .group = .view, .args = .optional, .usage = "[FOCUS]", .aliases = &.{"summarize"} },
    .{ .name = "/usage", .group = .view, .aliases = &.{"stats"} },
    // After /context and /compact: `/co` and `/com` keep their first match.
    .{ .name = "/cost", .group = .view },
    .{ .name = "/logs", .group = .view },
    .{ .name = "/copy", .group = .view, .args = .optional, .usage = "[code|bash]", .subs = &.{ "code", "bash" }, .aliases = &.{"clipboard"} },
    .{ .name = "/status", .group = .view },
    .{ .name = "/config", .group = .view, .aliases = &.{ "settings", "preferences" } },
    .{ .name = "/pager", .group = .view, .args = .optional, .usage = "[bg-ID]" },
    .{ .name = "/open", .group = .view, .args = .required, .usage = "PATH[:LINE]" },
    .{ .name = "/image", .group = .view, .args = .required, .usage = "PATH" },
    .{ .name = "/bg", .group = .view, .args = .optional, .usage = "[ls|cancel ID|cancel all]", .subs = &.{ "ls", "cancel ", "cancel all" }, .aliases = &.{ "tasks", "jobs" } },
    .{ .name = "/help", .group = .help, .aliases = &.{ "commands", "keys" } },
    .{ .name = "/skill", .group = .help, .args = .required, .usage = "NAME", .aliases = &.{"skills"} },
    .{ .name = "/exit", .group = .help, .aliases = &.{"quit"} },
    .{ .name = "/fb", .group = .help, .args = .optional, .usage = "[+|-|bug|model] [NOTE]", .subs = &.{ "+ ", "- ", "bug ", "model " }, .aliases = &.{"feedback"} },
    // After /effort and /exit: `/e` and `/ex` keep their first match.
    .{ .name = "/export", .group = .help, .args = .optional, .usage = "[PATH]" },
};

comptime {
    @setEvalBranchQuota(20000);
    var seen: []const []const u8 = &.{};
    for (registry) |c| seen = seen ++ .{c.name[1..]};
    for (registry) |c| for (c.aliases) |alias| {
        if (alias.len > longest_name) @compileError("name too long: " ++ alias);
        for (seen) |taken| if (mem.eql(u8, alias, taken)) @compileError("command name used twice: " ++ alias);
        seen = seen ++ .{alias};
    };
}

/// Longer than any name or alias.
const longest_name = 16;

/// Edits from `a` to `b` ignoring ASCII case; swapping two neighbours is one.
fn distance(a: []const u8, b: []const u8) usize {
    var rows: [3][longest_name + 1]usize = undefined;
    for (&rows[0], 0..) |*cell, j| cell.* = j;
    for (a, 1..) |x, i| {
        const row = &rows[i % 3];
        const above = &rows[(i - 1) % 3];
        row[0] = i;
        for (b, 1..) |y, j| {
            row[j] = @min(above[j] + 1, row[j - 1] + 1, above[j - 1] + @intFromBool(std.ascii.toLower(x) != y));
            if (i > 1 and j > 1 and std.ascii.toLower(x) == b[j - 2] and std.ascii.toLower(a[i - 2]) == y)
                row[j] = @min(row[j], rows[(i - 2) % 3][j - 2] + 1);
        }
    }
    return rows[a.len % 3][b.len];
}

/// The command a complete name or alias stands for.
pub fn find(name: []const u8) ?*const Command {
    const text = mem.cutPrefix(u8, name, "/") orelse return null;
    for (&registry) |*c| {
        if (std.ascii.eqlIgnoreCase(c.name[1..], text)) return c;
        for (c.aliases) |alias| if (std.ascii.eqlIgnoreCase(alias, text)) return c;
    }
    return null;
}

/// `line` with a leading alias replaced by its command's name.
pub fn canonical(a: mem.Allocator, line: []const u8) ![]const u8 {
    const head = line[0 .. mem.findAny(u8, line, &std.ascii.whitespace) orelse line.len];
    const c = find(head) orelse return line;
    if (mem.eql(u8, c.name, head)) return line;
    return mem.concat(a, u8, &.{ c.name, line[head.len..] });
}

/// The text Tab puts in the draft: the name, plus a space when an argument
/// must follow, or may follow a name that is already complete.
pub fn completion(c: *const Command, draft: []const u8, buf: []u8) []const u8 {
    const space = c.args == .required or (c.args == .optional and find(draft) == c);
    @memcpy(buf[0..c.name.len], c.name);
    if (space) buf[c.name.len] = ' ';
    return buf[0 .. c.name.len + @intFromBool(space)];
}

/// Description column.
const about_x = 18;

/// The description column of each command in each language: the argument
/// syntax, then the line from the `about` field named after the command.
const descriptions = blk: {
    // No `about` field outlives its command.
    std.debug.assert(@typeInfo(i18n.Strings.About).@"struct".field_names.len == registry.len);
    const langs = std.enums.values(i18n.Language);
    var out: [langs.len][registry.len][]const u8 = undefined;
    for (langs) |lang| for (registry, 0..) |c, i| {
        const about = @field(i18n.of(lang).about, c.name[1..]);
        out[@backingInt(lang)][i] = if (c.usage.len == 0) about else c.usage ++ kit.glyph.sep ++ about;
    };
    break :blk out;
};

const Match = struct {
    /// 0 and 1 are close: a name or an alias starts with the text. The rest are guesses.
    rank: u3,
    /// The alias that matched, if the name did not.
    alias: []const u8 = "",
};

/// Whether `text` holds `letters` in order, ignoring ASCII case.
pub fn inOrder(text: []const u8, letters: []const u8) bool {
    var rest = text;
    for (letters) |b| rest = rest[(findLetter(rest, b) orelse return false) + 1 ..];
    return true;
}

/// Two vector searches: the `@` list looks through megabytes on each key.
pub fn findLetter(text: []const u8, letter: u8) ?usize {
    const lower = std.mem.findScalar(u8, text, std.ascii.toLower(letter));
    return std.mem.findScalar(u8, text[0 .. lower orelse text.len], std.ascii.toUpper(letter)) orelse lower;
}

/// How `registry[n]` matches the text after `/`, ignoring ASCII case.
fn match(n: usize, text: []const u8, lang: i18n.Language) ?Match {
    const c = &registry[n];
    const name = c.name[1..];
    if (std.ascii.startsWithIgnoreCase(name, text)) return .{ .rank = 0 };
    for (c.aliases) |alias| if (std.ascii.startsWithIgnoreCase(alias, text)) return .{ .rank = 1, .alias = alias };
    // Two bytes: two letters, or one Chinese character.
    if (text.len < 2) return null;
    if (std.ascii.findIgnoreCase(name, text) != null) return .{ .rank = 2 };
    for (c.aliases) |alias| if (std.ascii.findIgnoreCase(alias, text) != null) return .{ .rank = 2, .alias = alias };
    if (inOrder(name, text)) return .{ .rank = 3 };
    const about = descriptions[@backingInt(lang)][n][if (c.usage.len == 0) 0 else c.usage.len + kit.glyph.sep.len..];
    return if (std.ascii.findIgnoreCase(about, text) != null) .{ .rank = 4 } else null;
}

/// The commands a draft finds, best first.
pub const Found = struct {
    items: [registry.len]u8 = undefined,
    len: usize = 0,
    /// Guesses only: Enter completes one and runs nothing.
    loose: bool = false,
    /// `/` alone lists by group.
    grouped: bool = false,

    pub fn at(f: *const Found, i: usize) *const Command {
        return &registry[f.items[i]];
    }

    /// Whether a row precedes entry `i`: a group header, or above a flat
    /// list the one row that keeps the key hints in view.
    pub fn headed(f: *const Found, i: usize) bool {
        return i == 0 or (f.grouped and f.at(i - 1).group != f.at(i).group);
    }
};

pub const Popup = struct {
    /// Index of the selected match.
    selected: usize = 0,
    /// First visible list row, headers included.
    list: ListCursor = .{},
    /// The draft the selection belongs to.
    filter: u64 = 0,
    /// Esc closed the popup on this draft; it stays closed until the draft changes.
    dismissed: ?u64 = null,
    /// This session's role can never run background tasks.
    no_bg: bool = false,

    /// The interface language, whose descriptions are searched.
    lang: i18n.Language = .en,

    pub fn found(p: *const Popup, draft: []const u8) Found {
        var f: Found = .{ .grouped = draft.len == 1 };
        const text = mem.cutPrefix(u8, draft, "/") orelse return f;
        for (0..5) |rank| {
            // Guesses only when nothing is close.
            if (rank == 2) {
                if (f.len != 0) break;
                f.loose = true;
            }
            for (&registry, 0..) |*c, n| {
                if (p.no_bg and mem.eql(u8, c.name, "/bg")) continue;
                const m = match(n, text, p.lang) orelse continue;
                if (m.rank != rank) continue;
                f.items[f.len] = @intCast(n);
                f.len += 1;
            }
        }
        return f;
    }

    /// The command a mistyped name, without `/`, most likely meant.
    pub fn similar(p: *const Popup, name: []const u8) ?*const Command {
        if (name.len > longest_name) return null;
        // One edit for a short name, else two; the first command wins a tie.
        var bound: usize = if (name.len <= 3) 2 else 3;
        var out: ?*const Command = null;
        for (&registry) |*c| {
            if (p.no_bg and mem.eql(u8, c.name, "/bg")) continue;
            var d = distance(name, c.name[1..]);
            for (c.aliases) |alias| d = @min(d, distance(name, alias));
            if (d < bound) {
                bound = d;
                out = c;
            }
        }
        return out;
    }

    pub fn count(p: *const Popup, draft: []const u8) usize {
        return p.found(draft).len;
    }

    /// Whether the popup shows for this draft. A changed draft resets the
    /// selection and forgets an earlier Esc.
    pub fn active(p: *Popup, draft: []const u8, searching: bool) bool {
        const id = std.hash.Wyhash.hash(0, draft);
        if (id != p.filter) p.* = .{ .filter = id, .dismissed = if (p.dismissed == id) id else null, .no_bg = p.no_bg, .lang = p.lang };
        if (searching or p.dismissed == id) return false;
        if (!mem.startsWith(u8, draft, "/") or mem.findAny(u8, draft, " \n") != null) return false;
        return p.count(draft) != 0;
    }

    pub fn dismiss(p: *Popup, draft: []const u8) void {
        p.dismissed = std.hash.Wyhash.hash(0, draft);
    }

    /// Move the selection by one, wrapping at both ends.
    pub fn move(p: *Popup, draft: []const u8, down: bool) void {
        const n = p.count(draft);
        if (n == 0) return;
        p.selected = ListCursor.cycle(p.selected, n, !down);
    }

    pub fn selection(p: *const Popup, draft: []const u8) ?*const Command {
        const f = p.found(draft);
        return if (p.selected < f.len) f.at(p.selected) else null;
    }

    /// List rows: the matches and the rows that head them.
    pub fn rows(p: *const Popup, draft: []const u8) u16 {
        const f = p.found(draft);
        var n: usize = f.len;
        for (0..f.len) |i| n += @intFromBool(f.headed(i));
        return @intCast(n);
    }

    /// Paint `height` rows from `y`, scrolled so the selection and its header show.
    pub fn paint(p: *Popup, pal: *const theme.Palette, lang: i18n.Language, w: v.Window, y: u16, height: u16, draft: []const u8) void {
        const words = i18n.of(lang);
        if (height == 0) return;
        const f = p.found(draft);
        // The selection's list row, and its header's when it opens a group.
        var at: usize = 0;
        var sel: usize = 0;
        var head: usize = 0;
        for (0..f.len) |i| {
            if (i == p.selected) head = at;
            at += @intFromBool(f.headed(i));
            if (i == p.selected) sel = at;
            at += 1;
        }
        p.list.page = height;
        // In a one-row popup the command takes precedence over its header.
        p.list.fit(std.math.maxInt(usize), if (height == 1) sel else head, sel + 1);
        at = 0;
        // The first row's end and background, for the key hint.
        var first: struct { end: u16 = 0, bg: v.Color = .default } = .{};
        for (f.items[0..f.len], 0..) |n, i| {
            const c = &registry[n];
            if (f.headed(i)) {
                if (p.list.at(at, y)) |row| {
                    const end = if (!f.grouped) 0 else kit.dim(pal, w, row, 0, switch (c.group) {
                        inline else => |g| @field(words.group, @tagName(g)),
                    });
                    if (at == p.list.top) first = .{ .end = end };
                }
                at += 1;
            }
            if (p.list.at(at, y)) |row| {
                const chosen = i == p.selected;
                const bg = kit.listRow(pal, w, row, chosen, .default);
                const alias = match(n, draft[1..], lang).?.alias;
                const about = descriptions[@backingInt(lang)][n];
                const style: v.Style = .{ .fg = pal.subtle, .bg = bg };
                var end = kit.columns(pal, w, row, &.{
                    .{ .x = kit.item_x, .text = c.name, .style = .{ .fg = pal.text, .bg = bg, .bold = chosen } },
                    .{ .x = about_x, .text = if (alias.len == 0) about else alias, .style = if (alias.len == 0) style else .{ .fg = pal.muted, .bg = bg } },
                });
                if (alias.len != 0) end = pal.write(w, row, pal.write(w, row, end, kit.glyph.sep, style), about, style);
                if (at == p.list.top) first = .{ .end = end, .bg = bg };
            }
            at += 1;
        }
        const selected = p.selection(draft) orelse return;
        const exact = find(draft) != null;
        var hints = words.popup_keys;
        if (f.loose or (selected.args == .required and !exact)) hints[2] = words.chat.complete;
        const start: usize = if (f.len > 1) 0 else if (exact and selected.args == .none) 2 else 1;
        // Tab and Enter do the same to a guess, so name Enter only.
        if (f.loose) {
            const keys = [_][]const u8{ hints[0], hints[2], hints[3] };
            _ = kit.hintsRight(pal, w, y, keys[@intFromBool(f.len == 1)..], first.end + 2, first.bg);
            return;
        }
        // Enter submits an exact name; without a required argument this
        // only yields a usage error. Tab still supplies the space.
        if (exact and selected.args == .required) {
            _ = kit.hintsRight(pal, w, y, &.{ hints[1], hints[3] }, first.end + 2, first.bg);
            return;
        }
        _ = kit.hintsRight(pal, w, y, hints[start..], first.end + 2, first.bg);
    }
};

test "the popup filters by prefix, wraps its selection and never selects a header" {
    const t = std.testing;
    var p: Popup = .{};
    try t.expect(p.active("/", false));
    try t.expectEqual(registry.len, (Popup{}).count("/"));
    try t.expectEqual(registry.len + 4, (Popup{}).rows("/"));
    try t.expectEqualStrings("/clear", p.selection("/").?.name);
    p.move("/", false);
    try t.expectEqualStrings("/export", p.selection("/").?.name);
    p.move("/", true);
    try t.expectEqualStrings("/clear", p.selection("/").?.name);
    // A new filter starts again at its first match.
    p.move("/", true);
    try t.expect(p.active("/co", false));
    try t.expectEqualStrings("/context", p.selection("/co").?.name);
    try t.expectEqual(8, (Popup{}).count("/co"));
    try t.expectEqual(9, (Popup{}).rows("/co"));
    for ([_][]const u8{ "", "x", "/theme ", "/a\nb", "/nothing" }) |draft| try t.expect(!p.active(draft, false));
    // The session commands: /re still completes to /rewind first.
    try t.expectEqual(Group.session, find("/resume").?.group);
    try t.expectEqual(Args.optional, find("/rename").?.args);
    try t.expect(p.active("/re", false));
    try t.expectEqualStrings("/rewind", p.selection("/re").?.name);
    try t.expectEqual(6, (Popup{}).count("/re"));
    try t.expect(!p.active("/", true)); // Ctrl+R search owns the keys
    // Esc keeps it closed until the draft changes.
    try t.expect(p.active("/he", false));
    p.dismiss("/he");
    try t.expect(!p.active("/he", false));
    try t.expect(p.active("/h", false));
    try t.expect(p.active("/he", false));
}

test "/co selects the free /context view first; /com selects /compact" {
    const t = std.testing;
    var p: Popup = .{};
    try t.expect(p.active("/co", false));
    try t.expectEqualStrings("/context", p.selection("/co").?.name);
    try t.expect(p.active("/com", false));
    try t.expectEqualStrings("/compact", p.selection("/com").?.name);
    try t.expectEqual(2, (Popup{}).count("/com")); // and /help, as `commands`
    try t.expectEqual(Args.optional, find("/compact").?.args);
}

test "/usage and /cost are listed; /cos selects /cost, /u selects /usage" {
    const t = std.testing;
    var p: Popup = .{};
    try t.expect(p.active("/u", false));
    try t.expectEqualStrings("/usage", p.selection("/u").?.name);
    try t.expect(p.active("/cos", false));
    try t.expectEqualStrings("/cost", p.selection("/cos").?.name);
    try t.expectEqual(1, (Popup{}).count("/cos"));
    try t.expectEqual(Args.none, find("/cost").?.args);
    try t.expectEqual(Group.view, find("/usage").?.group);
}

test "Tab adds a space when an argument must or may follow a complete name" {
    const t = std.testing;
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("/theme", completion(find("/theme").?, "/th", &buf));
    try t.expectEqualStrings("/theme ", completion(find("/theme").?, "/theme", &buf));
    try t.expectEqualStrings("/skill ", completion(find("/skill").?, "/sk", &buf));
    try t.expectEqualStrings("/help", completion(find("/help").?, "/help", &buf));
}

test "a short popup scrolls with the selection and shows its group header" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var screen = try v.Screen.init(a, .{ .cols = 60, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{ .screen = &screen, .width = 60, .height = 4, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    const pal = theme.palette(.main);
    var p: Popup = .{};
    _ = p.active("/", false);
    p.paint(pal, .en, w, 0, 4, "/");
    try t.expectEqualStrings("S", w.readCell(0, 0).?.char.grapheme); // "Session"
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 1).?.char.grapheme);
    try t.expectEqual(pal.selection_bg, w.readCell(30, 1).?.style.bg);
    try t.expectEqualStrings("r", w.readCell(about_x, 1).?.char.grapheme); // "rewind to an empty history"
    // Moving into the next group scrolls its header into view above the selection.
    for (0..8) |_| p.move("/", true);
    screen.clear();
    p.paint(pal, .en, w, 0, 4, "/");
    try t.expectEqualStrings("M", w.readCell(0, 2).?.char.grapheme); // "Model & settings"
    try t.expectEqualStrings("/", w.readCell(2, 3).?.char.grapheme); // "/model"
    try t.expectEqualStrings("m", w.readCell(3, 3).?.char.grapheme);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 3).?.char.grapheme);
}

fn rowText(a: std.mem.Allocator, w: v.Window, y: u16) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var x: u16 = 0;
    while (x < w.width) {
        const cell = w.readCell(x, y).?;
        try text.appendSlice(a, cell.char.grapheme);
        x += @max(1, cell.char.width);
    }
    return mem.trimEnd(u8, text.items, " ");
}

test "the popup fits 60 and 120 columns in every language, cutting descriptions with an ellipsis" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    const height = (Popup{}).rows("/");
    var cut: usize = 0;
    inline for (comptime std.enums.values(i18n.Language)) |lang| for ([_]u16{ 60, 120 }) |cols| {
        const words = i18n.of(lang);
        var screen = try v.Screen.init(a, .{ .cols = cols, .rows = height, .x_pixel = 0, .y_pixel = 0 });
        const w: v.Window = .{ .screen = &screen, .width = cols, .height = height, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
        var p: Popup = .{};
        _ = p.active("/", false);
        p.paint(pal, lang, w, 0, height, "/");
        var y: u16 = 0;
        var last: ?Group = null;
        inline for (registry, 0..) |c, i| {
            if (last != c.group) {
                const title = switch (c.group) {
                    inline else => |g| @field(words.group, @tagName(g)),
                };
                const row = try rowText(a, w, y);
                // The first row also carries the key hints, never over the title.
                try t.expect(mem.eql(u8, row, title) or mem.startsWith(u8, row, try a.print("{s}  ", .{title})));
                y += 1;
            }
            last = c.group;
            const lead = if (i == 0) kit.glyph.select ++ " " else "  ";
            const pad = about_x - kit.item_x - c.name.len;
            const blank = "                ";
            const about = @field(words.about, c.name[1..]);
            const want = try mem.concat(a, u8, &.{ lead, c.name, blank[0..pad], c.usage, if (c.usage.len == 0) "" else kit.glyph.sep, about });
            const row = try rowText(a, w, y);
            try t.expect(theme.width(row) <= cols);
            if (theme.width(want) <= cols) {
                try t.expectEqualStrings(want, row);
            } else {
                const kept = mem.cutSuffix(u8, row, kit.glyph.ellipsis) orelse {
                    std.debug.print("{t} at {d}: no ellipsis: {s}\n", .{ lang, cols, row });
                    return error.TestUnexpectedResult;
                };
                try t.expect(mem.startsWith(u8, want, kept));
                cut += 1;
            }
            y += 1;
        }
    };
    // The longest descriptions are cut at 60 columns.
    try t.expect(cut != 0);
}

test "settings entries leave command prefixes unambiguous" {
    const t = std.testing;
    const p: Popup = .{};
    try t.expect(find("/status") != null and find("/config") != null);
    try t.expectEqualStrings("/usage", find("/stats").?.name);
    try t.expectEqualStrings("/model", p.selection("/m").?.name);
    try t.expectEqualStrings("/effort", p.selection("/e").?.name);
    try t.expectEqualStrings("/effort", p.selection("/ef").?.name);
    try t.expectEqualStrings("/exit", p.selection("/ex").?.name);
    try t.expectEqualStrings("/compact", p.selection("/com").?.name);
}

test "a role that cannot run background tasks is not offered /bg" {
    const t = std.testing;
    var p: Popup = .{ .no_bg = true };
    try t.expect(!p.active("/bg", false));
    try t.expect(p.active("/b", false));
    try t.expectEqual(1, p.count("/b"));
    try t.expect(p.no_bg);
}

/// The names a draft lists, in order, without the slash.
fn listed(a: mem.Allocator, p: *const Popup, draft: []const u8) ![]const u8 {
    const f = p.found(draft);
    var out: std.ArrayList(u8) = .empty;
    for (0..f.len) |i| try out.print(a, "{s} ", .{f.at(i).name[1..]});
    return mem.trimEnd(u8, out.items, " ");
}

test "names, then other names, then guesses only when nothing is close" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var p: Popup = .{};
    for ([_][2][]const u8{
        .{ "/settings", "config" },
        .{ "/SetT", "config" },
        .{ "/set", "config" },
        .{ "/r", "rewind resume rename retry clear effort" },
        .{ "/co", "context compact cost copy config resume theme help" },
        .{ "/m", "model" },
        .{ "/quit", "exit" },
        .{ "/cfg", "config" },
        // Contains ("fig") before letters in order; one letter guesses nothing.
        .{ "/fig", "config" },
        // Inside another name, not letters in order in the name.
        .{ "/ference", "config" },
        .{ "/q", "exit" },
        .{ "/z", "" },
    }) |case| try t.expectEqualStrings(case[1], try listed(a, &p, case[0]));
    for ([_][]const u8{ "/settings", "/REW", "/set", "/r", "/co", "/m", "/quit" }) |draft| try t.expect(!p.found(draft).loose);
    try t.expect(p.found("/cfg").loose);
    // A name or alias holding the text outranks letters in order.
    try t.expect(mem.startsWith(u8, try listed(a, &p, "/et"), "clear retry config "));
    p.lang = .@"zh-TW";
    try t.expectEqualStrings("config", try listed(a, &p, "/設定"));
    try t.expect(p.found("/設定").loose);
    p.lang = .@"zh-CN";
    try t.expectEqualStrings("config", try listed(a, &p, "/设置"));
    p.no_bg = true;
    for ([_][]const u8{ "/tasks", "/jobs", "/bg" }) |draft| try t.expect(mem.find(u8, try listed(a, &p, draft), "bg") == null);
    try t.expectEqualStrings("/model local/x", try canonical(a, "/models local/x"));
    try t.expectEqualStrings("/modelsx", try canonical(a, "/modelsx"));
}

test "typed text gives one flat list; a matched alias leads the description, also at 60 columns" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pal = theme.palette(.main);
    var screen = try v.Screen.init(a, .{ .cols = 60, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    const w: v.Window = .{ .screen = &screen, .width = 60, .height = 4, .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
    var p: Popup = .{};
    try t.expect(p.active("/settings", false));
    try t.expectEqual(2, p.rows("/settings"));
    p.paint(pal, .en, w, 0, 1, "/settings");
    const row = try rowText(a, w, 0);
    try t.expect(mem.startsWith(u8, row, kit.glyph.select ++ " /config         settings · edit"));
    try t.expectEqual(pal.muted, w.readCell(about_x, 0).?.style.fg);
    try t.expectEqual(pal.subtle, w.readCell(about_x + "settings".len + 1, 0).?.style.fg);
    // A guess names Enter as completion, not as a run.
    screen.clear();
    try t.expect(p.active("/cfg", false));
    p.paint(pal, .en, w, 0, 1, "/cfg");
    const guess = try rowText(a, w, 0);
    try t.expect(mem.find(u8, guess, "Enter run") == null and mem.find(u8, guess, "Tab") == null);
    // Eight matches across groups: no group headers, one row for the keys.
    try t.expect(p.active("/co", false));
    try t.expectEqual(9, p.rows("/co"));
}

test "/fb sits before /export with /feedback alias, optional args, and quick subcommands" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Preserves .session count (index 8 stays /model) and keeps /export last.
    try t.expectEqualStrings("/model", registry[8].name);
    try t.expectEqualStrings("/fb", registry[registry.len - 2].name);
    try t.expectEqualStrings("/export", registry[registry.len - 1].name);

    const fb = find("/fb").?;
    try t.expectEqual(Group.help, fb.group);
    try t.expectEqual(Args.optional, fb.args);
    try t.expectEqualStrings("[+|-|bug|model] [NOTE]", fb.usage);
    try t.expectEqual(fb, find("/feedback").?);
    try t.expectEqualDeep(&[_][]const u8{ "+ ", "- ", "bug ", "model " }, fb.subs);

    try t.expectEqualStrings("/fb", try canonical(a, "/feedback"));
    try t.expectEqualStrings("/fb + great", try canonical(a, "/feedback + great"));
    try t.expectEqualStrings("/fb bug crash", try canonical(a, "/feedback bug crash"));

    var p: Popup = .{};
    try t.expect(p.active("/fb", false));
    try t.expectEqualStrings("/fb", p.selection("/fb").?.name);
    try t.expect(p.active("/feedback", false));
    try t.expectEqualStrings("/fb", p.selection("/feedback").?.name);

    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("/fb ", completion(fb, "/fb", &buf));
}
