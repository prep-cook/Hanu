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
};

/// Registry order is completion order: Tab and Enter pick the first match.
pub const registry = [_]Command{
    .{ .name = "/clear", .group = .session },
    .{ .name = "/rewind", .group = .session, .args = .optional, .usage = "[ID]" },
    .{ .name = "/branch", .group = .session, .args = .required, .usage = "NAME [ID]" },
    .{ .name = "/resume", .group = .session },
    .{ .name = "/rename", .group = .session, .args = .optional, .usage = "[NAME]" },
    .{ .name = "/segment", .group = .session },
    .{ .name = "/cancel", .group = .session },
    .{ .name = "/ack-effects", .group = .session },
    .{ .name = "/model", .group = .settings, .args = .optional, .usage = "[ID]" },
    .{ .name = "/effort", .group = .settings },
    .{ .name = "/theme", .group = .settings, .args = .optional, .usage = "[NAME]" },
    .{ .name = "/retry", .group = .settings, .args = .optional, .usage = "[on|off|status]", .subs = &.{ "status", "on", "off" } },
    .{ .name = "/tui", .group = .settings, .args = .optional, .usage = "[fullscreen|default]", .subs = &.{ "fullscreen", "default" } },
    .{ .name = "/context", .group = .view },
    // After /context: `/co` Enter must open the free view, not send a model turn.
    .{ .name = "/compact", .group = .view, .args = .optional, .usage = "[FOCUS]" },
    .{ .name = "/usage", .group = .view },
    // After /context and /compact: `/co` and `/com` keep their first match.
    .{ .name = "/cost", .group = .view },
    .{ .name = "/logs", .group = .view },
    .{ .name = "/copy", .group = .view, .args = .optional, .usage = "[code|bash]", .subs = &.{ "code", "bash" } },
    .{ .name = "/status", .group = .view },
    .{ .name = "/config", .group = .view },
    .{ .name = "/pager", .group = .view, .args = .optional, .usage = "[bg-ID]" },
    .{ .name = "/image", .group = .view, .args = .required, .usage = "PATH" },
    .{ .name = "/bg", .group = .view, .args = .optional, .usage = "[ls|cancel ID|cancel all]", .subs = &.{ "ls", "cancel ", "cancel all" } },
    .{ .name = "/help", .group = .help },
    .{ .name = "/skill", .group = .help, .args = .required, .usage = "NAME" },
    .{ .name = "/exit", .group = .help },
};

pub fn find(name: []const u8) ?*const Command {
    for (&registry) |*c| if (mem.eql(u8, c.name, name)) return c;
    return null;
}

/// The text Tab puts in the draft: the name, plus a space when an argument
/// must follow, or may follow a name that is already complete.
pub fn completion(c: *const Command, draft: []const u8, buf: []u8) []const u8 {
    const space = c.args == .required or (c.args == .optional and mem.eql(u8, draft, c.name));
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

    pub fn matches(p: *const Popup, draft: []const u8, c: *const Command) bool {
        return mem.startsWith(u8, c.name, draft) and !(p.no_bg and mem.eql(u8, c.name, "/bg"));
    }

    pub fn count(p: *const Popup, draft: []const u8) usize {
        var n: usize = 0;
        for (&registry) |*c| n += @intFromBool(p.matches(draft, c));
        return n;
    }

    /// Whether the popup shows for this draft. A changed draft resets the
    /// selection and forgets an earlier Esc.
    pub fn active(p: *Popup, draft: []const u8, searching: bool) bool {
        const id = std.hash.Wyhash.hash(0, draft);
        if (id != p.filter) p.* = .{ .filter = id, .dismissed = if (p.dismissed == id) id else null, .no_bg = p.no_bg };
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
        p.selected = if (down) (p.selected + 1) % n else (p.selected + n - 1) % n;
    }

    pub fn selection(p: *const Popup, draft: []const u8) ?*const Command {
        var i: usize = 0;
        for (&registry) |*c| if (p.matches(draft, c)) {
            if (i == p.selected) return c;
            i += 1;
        };
        return null;
    }

    /// List rows: one header per group with matches, then its commands.
    pub fn rows(p: *const Popup, draft: []const u8) u16 {
        var n: u16 = 0;
        var last: ?Group = null;
        for (&registry) |*c| if (p.matches(draft, c)) {
            if (last != c.group) n += 1;
            last = c.group;
            n += 1;
        };
        return n;
    }

    /// Paint `height` rows from `y`, scrolled so the selection and its header show.
    pub fn paint(p: *Popup, pal: *const theme.Palette, lang: i18n.Language, w: v.Window, y: u16, height: u16, draft: []const u8) void {
        const words = i18n.of(lang);
        if (height == 0) return;
        // The selection's list row, and its header's when it opens a group.
        var at: usize = 0;
        var sel: usize = 0;
        var head: usize = 0;
        var i: usize = 0;
        var last: ?Group = null;
        for (&registry) |*c| if (p.matches(draft, c)) {
            if (last != c.group) {
                if (i == p.selected) head = at;
                at += 1;
            } else if (i == p.selected) head = at;
            last = c.group;
            if (i == p.selected) sel = at;
            at += 1;
            i += 1;
        };
        p.list.page = height;
        // In a one-row popup the command takes precedence over its header.
        p.list.fit(std.math.maxInt(usize), if (height == 1) sel else head, sel + 1);
        at = 0;
        i = 0;
        last = null;
        // The first row's end and background, for the key hint.
        var first: struct { end: u16 = 0, bg: v.Color = .default } = .{};
        for (&registry, 0..) |*c, n| if (p.matches(draft, c)) {
            if (last != c.group) {
                if (p.list.at(at, y)) |row| {
                    const end = kit.dim(pal, w, row, 0, switch (c.group) {
                        inline else => |g| @field(words.group, @tagName(g)),
                    });
                    if (at == p.list.top) first = .{ .end = end };
                }
                at += 1;
            }
            last = c.group;
            if (p.list.at(at, y)) |row| {
                const chosen = i == p.selected;
                const bg = kit.listRow(pal, w, row, chosen, .default);
                const end = kit.columns(pal, w, row, &.{
                    .{ .x = kit.item_x, .text = c.name, .style = .{ .fg = pal.text, .bg = bg, .bold = chosen } },
                    .{ .x = about_x, .text = descriptions[@backingInt(lang)][n], .style = .{ .fg = pal.subtle, .bg = bg } },
                });
                if (at == p.list.top) first = .{ .end = end, .bg = bg };
            }
            at += 1;
            i += 1;
        };
        const selected = p.selection(draft) orelse return;
        const exact = find(draft) != null;
        var hints = words.popup_keys;
        if (selected.args == .required and !exact) hints[2] = words.chat.complete;
        const start: usize = if (p.count(draft) > 1) 0 else if (exact and selected.args == .none) 2 else 1;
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
    try t.expectEqualStrings("/exit", p.selection("/").?.name);
    p.move("/", true);
    try t.expectEqualStrings("/clear", p.selection("/").?.name);
    // A new filter starts again at its first match.
    p.move("/", true);
    try t.expect(p.active("/co", false));
    try t.expectEqualStrings("/context", p.selection("/co").?.name);
    try t.expectEqual(5, (Popup{}).count("/co"));
    try t.expectEqual(6, (Popup{}).rows("/co"));
    for ([_][]const u8{ "", "x", "/theme ", "/a\nb", "/nothing" }) |draft| try t.expect(!p.active(draft, false));
    // The session commands: /re still completes to /rewind first.
    try t.expectEqual(Group.session, find("/resume").?.group);
    try t.expectEqual(Args.optional, find("/rename").?.args);
    try t.expect(p.active("/re", false));
    try t.expectEqualStrings("/rewind", p.selection("/re").?.name);
    try t.expectEqual(4, (Popup{}).count("/re"));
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
    try t.expectEqual(1, (Popup{}).count("/com"));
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
    try t.expect(find("/stats") == null);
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
