//! The `/` command registry and the popup that lists it above the composer.

const std = @import("std");
const v = @import("vaxis");
const theme = @import("theme.zig");
const kit = @import("ui.zig");
const mem = std.mem;

pub const Group = enum {
    session,
    settings,
    view,
    help,

    fn title(g: Group) []const u8 {
        return switch (g) {
            .session => "Session",
            .settings => "Model & settings",
            .view => "View",
            .help => "Help",
        };
    }
};

pub const Args = enum { none, optional, required };

pub const Command = struct {
    name: []const u8,
    group: Group,
    args: Args = .none,
    about: []const u8,
    /// Tab completes these after `name `.
    subs: []const []const u8 = &.{},
};

/// Registry order is completion order: Tab and Enter pick the first match.
pub const registry = [_]Command{
    .{ .name = "/clear", .group = .session, .about = "rewind to an empty history" },
    .{ .name = "/rewind", .group = .session, .args = .optional, .about = "[ID] · return to an earlier turn" },
    .{ .name = "/branch", .group = .session, .args = .required, .about = "NAME [ID] · fork a branch" },
    .{ .name = "/resume", .group = .session, .about = "switch to another session here" },
    .{ .name = "/rename", .group = .session, .args = .optional, .about = "[NAME] · name this session" },
    .{ .name = "/segment", .group = .session, .about = "start a fresh provider segment" },
    .{ .name = "/cancel", .group = .session, .about = "stop the current turn" },
    .{ .name = "/ack-effects", .group = .session, .about = "unlock after checking effects" },
    .{ .name = "/theme", .group = .settings, .args = .optional, .about = "[NAME] · switch the colour theme" },
    .{ .name = "/retry", .group = .settings, .args = .optional, .about = "[on|off|status] · automatic retry", .subs = &.{ "status", "on", "off" } },
    .{ .name = "/context", .group = .view, .about = "what the model sees" },
    // After /context: `/co` Enter must open the free view, not send a model turn.
    .{ .name = "/compact", .group = .view, .args = .optional, .about = "[FOCUS] · ask the model to compact its context" },
    .{ .name = "/usage", .group = .view, .about = "cost and tokens: this session, this machine" },
    // After /context and /compact: `/co` and `/com` keep their first match.
    .{ .name = "/cost", .group = .view, .about = "same as /usage" },
    .{ .name = "/logs", .group = .view, .about = "pick a Bash call" },
    .{ .name = "/copy", .group = .view, .args = .optional, .about = "[code|bash] · copy the last answer", .subs = &.{ "code", "bash" } },
    .{ .name = "/pager", .group = .view, .args = .optional, .about = "[bg-ID] · open output in the pager" },
    .{ .name = "/image", .group = .view, .args = .required, .about = "PATH · show an image" },
    .{ .name = "/bg", .group = .view, .args = .optional, .about = "[ls|cancel ID|cancel all] · background tasks", .subs = &.{ "ls", "cancel ", "cancel all" } },
    .{ .name = "/help", .group = .help, .about = "keys and commands" },
    .{ .name = "/skill", .group = .help, .args = .required, .about = "NAME · run a skill" },
    .{ .name = "/exit", .group = .help, .about = "quit Hanu" },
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

/// Keys shown flush right on the popup's first row, trailing ones dropped to fit.
const keys = [_][]const u8{ "↑/↓ select", "Tab complete", "Enter run", "Esc close" };

pub const Popup = struct {
    /// Index of the selected match.
    selected: usize = 0,
    /// First visible list row, headers included.
    top: usize = 0,
    /// The draft the selection belongs to.
    filter: u64 = 0,
    /// Esc closed the popup on this draft; it stays closed until the draft changes.
    dismissed: ?u64 = null,

    fn matches(draft: []const u8, c: *const Command) bool {
        return mem.startsWith(u8, c.name, draft);
    }

    pub fn count(draft: []const u8) usize {
        var n: usize = 0;
        for (&registry) |*c| n += @intFromBool(matches(draft, c));
        return n;
    }

    /// Whether the popup shows for this draft. A changed draft resets the
    /// selection and forgets an earlier Esc.
    pub fn active(p: *Popup, draft: []const u8, searching: bool) bool {
        const id = std.hash.Wyhash.hash(0, draft);
        if (id != p.filter) p.* = .{ .filter = id, .dismissed = if (p.dismissed == id) id else null };
        if (searching or p.dismissed == id) return false;
        if (!mem.startsWith(u8, draft, "/") or mem.findAny(u8, draft, " \n") != null) return false;
        return count(draft) != 0;
    }

    pub fn dismiss(p: *Popup, draft: []const u8) void {
        p.dismissed = std.hash.Wyhash.hash(0, draft);
    }

    /// Move the selection by one, wrapping at both ends.
    pub fn move(p: *Popup, draft: []const u8, down: bool) void {
        const n = count(draft);
        if (n == 0) return;
        p.selected = if (down) (p.selected + 1) % n else (p.selected + n - 1) % n;
    }

    pub fn selection(p: *const Popup, draft: []const u8) ?*const Command {
        var i: usize = 0;
        for (&registry) |*c| if (matches(draft, c)) {
            if (i == p.selected) return c;
            i += 1;
        };
        return null;
    }

    /// List rows: one header per group with matches, then its commands.
    pub fn rows(draft: []const u8) u16 {
        var n: u16 = 0;
        var last: ?Group = null;
        for (&registry) |*c| if (matches(draft, c)) {
            if (last != c.group) n += 1;
            last = c.group;
            n += 1;
        };
        return n;
    }

    /// Paint `height` rows from `y`, scrolled so the selection and its header show.
    pub fn paint(p: *Popup, pal: *const theme.Palette, w: v.Window, y: u16, height: u16, draft: []const u8) void {
        if (height == 0) return;
        // The selection's list row, and its header's when it opens a group.
        var at: usize = 0;
        var sel: usize = 0;
        var head: usize = 0;
        var i: usize = 0;
        var last: ?Group = null;
        for (&registry) |*c| if (matches(draft, c)) {
            if (last != c.group) {
                if (i == p.selected) head = at;
                at += 1;
            } else if (i == p.selected) head = at;
            last = c.group;
            if (i == p.selected) sel = at;
            at += 1;
            i += 1;
        };
        if (head < p.top) p.top = head;
        if (sel >= p.top + height) p.top = sel + 1 - height;
        at = 0;
        i = 0;
        last = null;
        // The first row's end and background, for the key hint.
        var first: struct { end: u16 = 0, bg: v.Color = .default } = .{};
        for (&registry) |*c| if (matches(draft, c)) {
            if (last != c.group) {
                if (at >= p.top and at < p.top + height) {
                    const end = kit.dim(pal, w, y + @as(u16, @intCast(at - p.top)), 0, c.group.title());
                    if (at == p.top) first = .{ .end = end };
                }
                at += 1;
            }
            last = c.group;
            if (at >= p.top and at < p.top + height) {
                const row = y + @as(u16, @intCast(at - p.top));
                const chosen = i == p.selected;
                const bg = kit.listRow(pal, w, row, chosen, .default);
                const end = kit.columns(pal, w, row, &.{
                    .{ .x = kit.item_x, .text = c.name, .style = .{ .fg = pal.text, .bg = bg, .bold = chosen } },
                    .{ .x = about_x, .text = c.about, .style = .{ .fg = pal.subtle, .bg = bg } },
                });
                if (at == p.top) first = .{ .end = end, .bg = bg };
            }
            at += 1;
            i += 1;
        };
        _ = kit.hintsRight(pal, w, y, &keys, first.end + 2, first.bg);
    }
};

test "the popup filters by prefix, wraps its selection and never selects a header" {
    const t = std.testing;
    var p: Popup = .{};
    try t.expect(p.active("/", false));
    try t.expectEqual(registry.len, Popup.count("/"));
    try t.expectEqual(registry.len + 4, Popup.rows("/"));
    try t.expectEqualStrings("/clear", p.selection("/").?.name);
    p.move("/", false);
    try t.expectEqualStrings("/exit", p.selection("/").?.name);
    p.move("/", true);
    try t.expectEqualStrings("/clear", p.selection("/").?.name);
    // A new filter starts again at its first match.
    p.move("/", true);
    try t.expect(p.active("/co", false));
    try t.expectEqualStrings("/context", p.selection("/co").?.name);
    try t.expectEqual(4, Popup.count("/co"));
    try t.expectEqual(5, Popup.rows("/co"));
    for ([_][]const u8{ "", "x", "/theme ", "/a\nb", "/nothing" }) |draft| try t.expect(!p.active(draft, false));
    // The session commands: /re still completes to /rewind first.
    try t.expectEqual(Group.session, find("/resume").?.group);
    try t.expectEqual(Args.optional, find("/rename").?.args);
    try t.expect(p.active("/re", false));
    try t.expectEqualStrings("/rewind", p.selection("/re").?.name);
    try t.expectEqual(4, Popup.count("/re"));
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
    try t.expectEqual(1, Popup.count("/com"));
    try t.expectEqual(Args.optional, find("/compact").?.args);
}

test "/usage and /cost are listed; /cos selects /cost, /u selects /usage" {
    const t = std.testing;
    var p: Popup = .{};
    try t.expect(p.active("/u", false));
    try t.expectEqualStrings("/usage", p.selection("/u").?.name);
    try t.expect(p.active("/cos", false));
    try t.expectEqualStrings("/cost", p.selection("/cos").?.name);
    try t.expectEqual(1, Popup.count("/cos"));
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
    p.paint(pal, w, 0, 4, "/");
    try t.expectEqualStrings("S", w.readCell(0, 0).?.char.grapheme); // "Session"
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 1).?.char.grapheme);
    try t.expectEqual(pal.selection_bg, w.readCell(30, 1).?.style.bg);
    try t.expectEqualStrings("r", w.readCell(about_x, 1).?.char.grapheme); // "rewind to an empty history"
    // Moving into the next group scrolls its header into view above the selection.
    for (0..8) |_| p.move("/", true);
    screen.clear();
    p.paint(pal, w, 0, 4, "/");
    try t.expectEqualStrings("M", w.readCell(0, 2).?.char.grapheme); // "Model & settings"
    try t.expectEqualStrings("/", w.readCell(2, 3).?.char.grapheme); // "/theme"
    try t.expectEqualStrings("t", w.readCell(3, 3).?.char.grapheme);
    try t.expectEqualStrings(kit.glyph.select, w.readCell(0, 3).?.char.grapheme);
}
