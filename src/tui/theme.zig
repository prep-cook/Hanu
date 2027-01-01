//! A theme is a value: neither the display list nor the active palette borrows JSON.

const std = @import("std");
const v = @import("vaxis");
pub const ellipsis = "…";
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;

pub const Builtin = enum { main, moon, dawn, mist };

/// What `auto` follows. Null until the terminal has answered.
pub const Background = enum { dark, light, console };

pub const Palette = struct {
    text: v.Color,
    subtle: v.Color,
    muted: v.Color,
    border: v.Color,
    accent: v.Color,
    tool_bg: v.Color,
    overlay_bg: v.Color,
    user_bg: v.Color,
    selection_bg: v.Color,
    composer_bg: v.Color,
    diff_add_bg: v.Color,
    diff_del_bg: v.Color,
    user_fg: v.Color,
    user_border: v.Color,
    focus: v.Color,
    link: v.Color,
    tool_cmd: v.Color,
    code: v.Color,
    success: v.Color,
    warning: v.Color,
    @"error": v.Color,

    pub fn canvas(pal: *const Palette, w: v.Window) void {
        w.fill(.{ .style = .{ .fg = pal.text, .bg = .default } });
    }

    pub fn fill(_: *const Palette, w: v.Window, y: u16, start: u16, end: u16, glyph: []const u8, st: v.Style) void {
        var x = start;
        while (x < @min(w.width, end)) : (x += 1) w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = st });
    }

    pub fn bar(pal: *const Palette, w: v.Window, y: u16, color: v.Color) void {
        pal.fill(w, y, 0, w.width, " ", .{ .fg = pal.text, .bg = color });
    }

    /// Trusted or already sanitized single-line text only. Truncate at grapheme boundaries.
    pub fn write(pal: *const Palette, w: v.Window, y: u16, start: u16, s: []const u8, st: v.Style) u16 {
        return pal.writeLinked(w, y, start, s, st, .{});
    }

    pub fn writeLinked(pal: *const Palette, w: v.Window, y: u16, start: u16, s: []const u8, st: v.Style, link: v.Cell.Hyperlink) u16 {
        var x = start;
        var it = v.unicode.graphemeIterator(s);
        while (it.next()) |g| {
            const glyph = g.bytes(s);
            const n = v.gwidth.gwidth(glyph, .unicode);
            if (n == 0) continue;
            if (x >= w.width) break;
            const left = w.width - x;
            if (left < n or (left == n and g.start + glyph.len < s.len)) {
                pal.fill(w, y, x, x + 1, ellipsis, st);
                return x + 1;
            }
            glyphCell(w, x, y, glyph, n, st, link);
            x += n;
        }
        return x;
    }
};

/// Vaxis skips continuation cells when emitting a wide glyph. Keep both halves
/// clickable via the same readCell lookup, even when the label isn't ASCII.
pub fn glyphCell(w: v.Window, x: u16, y: u16, glyph: []const u8, n: u16, style: v.Style, link: v.Cell.Hyperlink) void {
    w.writeCell(x, y, .{ .char = .{ .grapheme = glyph, .width = @intCast(n) }, .style = style, .link = link });
    if (link.uri.len != 0) for (1..n) |i| w.writeCell(x + @as(u16, @intCast(i)), y, .{ .style = style, .link = link });
}

/// Vaxis forgets the active URI on a cursor reposition. Allow autowrap after
/// a linked right edge so the next cell emits the OSC 8 transition/close.
/// Both full-screen layouts reserve their bottom row for unlinked chrome.
pub fn wrapLinks(win: v.Window) void {
    if (win.width == 0 or win.height < 2) return;
    for (1..win.height) |i| {
        const y: u16 = @intCast(i);
        if (win.readCell(win.width - 1, y - 1).?.link.uri.len == 0) continue;
        var next = win.readCell(0, y).?;
        next.wrapped = true;
        win.writeCell(0, y, next);
    }
}

/// The Hanu chick: 8 x 6 pixels drawn as three rows of half blocks in the
/// palette's own roles. `b` body (accent), `k` beak and feet (warning), `w`
/// wing (focus); `e` the eye and `.` stay the terminal background.
const chick_map = [_]*const [8]u8{
    ".bbbb...",
    "bbbbbb..",
    "bbebbbkk",
    "bwwwbb..",
    ".bbbbb..",
    "..k.k...",
};
pub const chick_rows = chick_map.len / 2;

fn chickColor(pal: *const Palette, pixel: u8) v.Color {
    return switch (pixel) {
        'b' => pal.accent,
        'k' => pal.warning,
        'w' => pal.focus,
        else => .default,
    };
}

pub fn chick(pal: *const Palette, w: v.Window, y: u16, row: usize) void {
    for (0..8) |x| {
        const upper = chickColor(pal, chick_map[2 * row][x]);
        const lower = chickColor(pal, chick_map[2 * row + 1][x]);
        if (upper == .default and lower == .default) continue;
        const cell: v.Cell = if (upper == .default)
            .{ .char = .{ .grapheme = "▄", .width = 1 }, .style = .{ .fg = lower } }
        else
            .{ .char = .{ .grapheme = "▀", .width = 1 }, .style = .{ .fg = upper, .bg = lower } };
        w.writeCell(@intCast(x), y, cell);
    }
}

fn rgb(hex: u24) v.Color {
    return .{ .rgb = .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex) } };
}

pub fn palette(name: Builtin) *const Palette {
    return palettes.getPtrConst(name);
}

const palettes = std.enums.EnumArray(Builtin, Palette).init(.{
    .main = .{
        .text = rgb(0xe0def4),
        .subtle = rgb(0x908caa),
        .muted = rgb(0x6e6a86),
        .border = rgb(0x403d52),
        .accent = rgb(0xc4a7e7),
        .tool_bg = rgb(0x1f1d2e),
        .overlay_bg = rgb(0x26233a),
        .user_bg = rgb(0x26233a),
        .selection_bg = rgb(0x393552),
        .composer_bg = .default,
        .diff_add_bg = rgb(0x1e2b2b),
        .diff_del_bg = rgb(0x2d1f2b),
        .user_fg = rgb(0x9ccfd8),
        .user_border = rgb(0x9ccfd8),
        .focus = rgb(0x9ccfd8),
        .link = rgb(0x9ccfd8),
        .tool_cmd = rgb(0x31748f),
        .code = rgb(0xebbcba),
        .success = rgb(0x9ad1b3),
        .warning = rgb(0xf6c177),
        .@"error" = rgb(0xeb6f92),
    },
    .moon = .{
        .text = rgb(0xe0def4),
        .subtle = rgb(0x908caa),
        .muted = rgb(0x6e6a86),
        .border = rgb(0x44415a),
        .accent = rgb(0xc4a7e7),
        .tool_bg = rgb(0x2a273f),
        .overlay_bg = rgb(0x393552),
        .user_bg = rgb(0x393552),
        .selection_bg = rgb(0x4b466a),
        .composer_bg = .default,
        .diff_add_bg = rgb(0x243436),
        .diff_del_bg = rgb(0x362538),
        .user_fg = rgb(0x9ccfd8),
        .user_border = rgb(0x9ccfd8),
        .focus = rgb(0x9ccfd8),
        .link = rgb(0x9ccfd8),
        .tool_cmd = rgb(0x3e8fb0),
        .code = rgb(0xea9a97),
        .success = rgb(0x9ad1b3),
        .warning = rgb(0xf6c177),
        .@"error" = rgb(0xeb6f92),
    },
    .dawn = .{
        .text = rgb(0x575279),
        .subtle = rgb(0x797593),
        .muted = rgb(0x878196),
        .border = rgb(0xb8b1b8),
        .accent = rgb(0x907aa9),
        .tool_bg = rgb(0xfffaf3),
        .overlay_bg = rgb(0xf2e9e1),
        .user_bg = rgb(0xf2e9e1),
        .selection_bg = rgb(0xdfdad9),
        .composer_bg = .default,
        .diff_add_bg = rgb(0xe6f0ea),
        .diff_del_bg = rgb(0xf6e4e7),
        .user_fg = rgb(0x286983),
        .user_border = rgb(0x56949f),
        .focus = rgb(0x56949f),
        .link = rgb(0x56949f),
        .tool_cmd = rgb(0x286983),
        .code = rgb(0xd7827e),
        .success = rgb(0x487464),
        .warning = rgb(0xa26511),
        .@"error" = rgb(0xa14d65),
    },
    .mist = .{
        .text = rgb(0x334155),
        .subtle = rgb(0x4b5c70),
        .muted = rgb(0x617284),
        .border = rgb(0x879eb2),
        .accent = rgb(0x62548a),
        .tool_bg = rgb(0xe5eff6),
        .overlay_bg = rgb(0xdce7f1),
        .user_bg = rgb(0xd4e4f4),
        .selection_bg = rgb(0xc2daf0),
        .composer_bg = .default,
        .diff_add_bg = rgb(0xdbece2),
        .diff_del_bg = rgb(0xf4dfe3),
        .user_fg = rgb(0x1e4b6b),
        .user_border = rgb(0x2d6e7e),
        .focus = rgb(0x2d6e7e),
        .link = rgb(0x1f5c7a),
        .tool_cmd = rgb(0x1f5c7a),
        .code = rgb(0x9c5560),
        .success = rgb(0x2f6856),
        .warning = rgb(0x9a6016),
        .@"error" = rgb(0xa63d57),
    },
});

/// `auto` on the Linux console, which rounds every colour to one of 16. These
/// round to distinct ones; most of `main` would become white.
const console_palette: Palette = .{
    .text = rgb(0xffffff),
    .subtle = rgb(0xaaaaaa),
    .muted = rgb(0xaaaaaa),
    .border = rgb(0x555555),
    .accent = rgb(0xff55ff),
    .tool_bg = .default,
    .overlay_bg = .default,
    .user_bg = .default,
    .selection_bg = rgb(0x0000aa),
    .composer_bg = .default,
    .diff_add_bg = .default,
    .diff_del_bg = .default,
    .user_fg = rgb(0x55ffff),
    .user_border = rgb(0x55ffff),
    .focus = rgb(0x55ffff),
    .link = rgb(0x55ffff),
    .tool_cmd = rgb(0x55ffff),
    .code = rgb(0x55ffff),
    .success = rgb(0x55ff55),
    .warning = rgb(0xffff55),
    .@"error" = rgb(0xff5555),
};

/// Width of sanitized text. Unlike gwidth on a whole log line, cannot overflow u16.
pub fn width(s: []const u8) u16 {
    var it = v.unicode.graphemeIterator(s);
    var n: u16 = 0;
    while (it.next()) |g| n +|= v.gwidth.gwidth(g.bytes(s), .unicode);
    return n;
}

pub fn strip(w: v.Window, x: u16, cols: u16) v.Window {
    return w.child(.{ .x_off = x, .y_off = 0, .width = @min(cols, w.width -| x), .height = w.height });
}

fn literal(s: []const u8) !v.Color {
    if (s.len == 0) return .default;
    if (s.len != 7 or s[0] != '#') return error.InvalidTheme;
    var bytes: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, s[1..]) catch return error.InvalidTheme;
    return .{ .rgb = bytes };
}

pub fn parseJson(a: A, bytes: []const u8) !Palette {
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidTheme,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTheme;
    const obj = parsed.value.object;
    for (obj.keys()) |key| {
        if (std.meta.stringToEnum(enum { base, vars, colors }, key) == null) return error.InvalidTheme;
    }
    const colors = obj.get("colors") orelse return error.InvalidTheme;
    if (colors != .object) return error.InvalidTheme;
    const base = obj.get("base");
    if (base == null and colors.object.count() != std.meta.fieldNames(Palette).len) return error.InvalidTheme;
    var pal = if (base) |b| blk: {
        if (b != .string) return error.InvalidTheme;
        break :blk palette(std.meta.stringToEnum(Builtin, b.string) orelse return error.InvalidTheme).*;
    } else palette(.main).*;

    const vars = obj.get("vars") orelse std.json.Value{ .object = .empty };
    if (vars != .object) return error.InvalidTheme;
    // Validate even unused variables. Variables are literals, never other lookups.
    for (vars.object.values()) |value| {
        if (value != .string) return error.InvalidTheme;
        _ = try literal(value.string);
    }
    var it = colors.object.iterator();
    while (it.next()) |entry| {
        const role = std.meta.stringToEnum(std.meta.FieldEnum(Palette), entry.key_ptr.*) orelse return error.InvalidTheme;
        if (entry.value_ptr.* != .string) return error.InvalidTheme;
        const s = entry.value_ptr.string;
        const value = if (s.len == 0 or s[0] == '#') s else (vars.object.get(s) orelse return error.InvalidTheme).string;
        const color = try literal(value);
        switch (role) {
            inline else => |key| @field(pal, @tagName(key)) = color,
        }
    }
    return pal;
}

// Copy stems out of the editor / directory iterator. Recheck the configuration
// grammar here since commands and directory entries never pass through config.
const Name = struct {
    bytes: [32]u8 = undefined,
    len: usize,

    fn init(s: []const u8) ?Name {
        if (s.len == 0 or s.len > 32 or !std.ascii.isLower(s[0])) return null;
        for (s[1..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return null;
        var result: Name = .{ .len = s.len };
        @memcpy(result.bytes[0..s.len], s);
        return result;
    }

    pub fn text(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }

    /// `auto` follows the terminal's background: `main` on dark, `dawn` on light.
    pub fn auto(name: *const Name) bool {
        return mem.eql(u8, name.text(), "auto");
    }
};

pub const Active = struct {
    name: Name = Name.init("main").?,
    colors: Palette = palette(.main).*,
};

fn openThemes(io: Io, config_dir: ?[]const u8, iterate: bool) !Io.Dir {
    const root = config_dir orelse return error.FileNotFound;
    if (!Io.Dir.path.isAbsolute(root)) return error.InvalidTheme;
    const config = try Io.Dir.openDirAbsolute(io, root, .{});
    defer config.close(io);
    return config.openDir(io, "themes", .{ .iterate = iterate, .follow_symlinks = false });
}

const file_limit = 16 * 1024;

fn loadUser(a: A, io: Io, config_dir: ?[]const u8, name: Name) !Palette {
    const dir = try openThemes(io, config_dir, false);
    defer dir.close(io);
    var path_buf: [32 + ".json".len]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}.json", .{name.text()});
    // Open nonblocking before verifying the descriptor: a FIFO must not stall the TTY.
    const fd = try std.posix.openat(dir.handle, path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0);
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > file_limit) return error.InvalidTheme;
    var buf: [file_limit]u8 = undefined;
    const n = try file.readPositionalAll(io, buf[0..@intCast(stat.size)], 0);
    if (n != stat.size or try file.length(io) != n) return error.InvalidTheme;
    return parseJson(a, buf[0..n]);
}

/// `auto` in Hanu's own colours: the background is not known yet, or the
/// user's file for it is broken.
pub fn plain(background: ?Background) Active {
    return .{ .name = Name.init("auto").?, .colors = switch (background orelse .dark) {
        .dark => palette(.main).*,
        .light => palette(.dawn).*,
        .console => console_palette,
    } };
}

pub fn load(a: A, io: Io, config_dir: ?[]const u8, raw: []const u8, background: ?Background) !Active {
    const name = Name.init(raw) orelse return error.InvalidTheme;
    if (name.auto() and (background == null or background == .console)) return plain(background);
    const file = if (!name.auto()) name else Name.init(if (background == .light) "dawn" else "main").?;
    const colors = loadUser(a, io, config_dir, file) catch |err| switch (err) {
        error.FileNotFound => palette(std.meta.stringToEnum(Builtin, file.text()) orelse return error.InvalidTheme).*,
        error.Canceled, error.OutOfMemory => return err,
        else => return error.InvalidTheme,
    };
    return .{ .name = name, .colors = colors };
}

const Names = struct {
    items: [64]Name = undefined,
    len: usize = 0,

    pub fn next(names: *const Names, current: []const u8) []const u8 {
        for (names.items[0..names.len], 0..) |*name, i| {
            if (mem.eql(u8, name.text(), current)) return names.items[(i + 1) % names.len].text();
        }
        return names.items[0].text(); // The active file was removed.
    }
};

pub fn listNames(io: Io, config_dir: ?[]const u8) !Names {
    var names: Names = .{ .len = 1 };
    names.items[0] = Name.init("auto").?;
    for (std.enums.values(Builtin)) |b| {
        names.items[names.len] = Name.init(@tagName(b)).?;
        names.len += 1;
    }
    const first_user = names.len;
    const dir = openThemes(io, config_dir, true) catch |err| switch (err) {
        error.FileNotFound => return names,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const stem = mem.cutSuffix(u8, entry.name, ".json") orelse continue;
        const name = Name.init(stem) orelse continue;
        if (name.auto() or std.meta.stringToEnum(Builtin, stem) != null) continue;
        const kind = if (entry.kind == .unknown)
            (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind
        else
            entry.kind;
        if (kind != .file) continue;
        // Keep the lexicographically first stems regardless of readdir order.
        var i = names.len;
        while (i > first_user and mem.lessThan(u8, stem, names.items[i - 1].text())) i -= 1;
        if (i == names.items.len) continue;
        names.len = @min(names.len + 1, names.items.len);
        mem.copyBackwards(Name, names.items[i + 1 .. names.len], names.items[i .. names.len - 1]);
        names.items[i] = name;
    }
    return names;
}

test "builtins keep transparent chrome and composer with independent user and tool roles" {
    const t = std.testing;
    try t.expectEqual(21, std.meta.fieldNames(Palette).len);
    var screen = try v.Screen.init(t.allocator, .{ .cols = 2, .rows = 1, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(t.allocator);
    const w: v.Window = .{
        .screen = &screen,
        .width = 2,
        .height = 1,
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
    };
    for (std.enums.values(Builtin), [_]u24{ 0x403d52, 0x44415a, 0xb8b1b8, 0x879eb2 }, [_]u24{ 0x393552, 0x4b466a, 0xdfdad9, 0xc2daf0 }) |name, border, selection| {
        const pal = palette(name);
        try t.expectEqual(rgb(border), pal.border);
        try t.expectEqual(rgb(selection), pal.selection_bg);
        try t.expectEqual(v.Color.default, pal.composer_bg);
        pal.bar(w, 0, pal.tool_bg);
        _ = pal.write(w, 0, 0, "x", .{ .fg = .default });
        try t.expectEqual(v.Color.default, w.readCell(0, 0).?.style.fg);
        try t.expectEqual(v.Color.default, w.readCell(0, 0).?.style.bg);
        try t.expectEqual(pal.text, w.readCell(1, 0).?.style.fg);
        try t.expect(!v.Color.eql(pal.user_bg, pal.tool_bg));
        try t.expect(!v.Color.eql(pal.user_fg, pal.text));
    }
}

test "JSON supports one builtin base, flat variables, transparent defaults and all 21 roles" {
    const t = std.testing;
    const patch = try parseJson(t.allocator,
        \\{"base":"moon","vars":{"ink":"#a0B1c2","clear":""},
        \\ "colors":{"text":"ink","tool_bg":"clear","error":"","code":"#000001"}}
    );
    var expected = palette(.moon).*;
    expected.text = rgb(0xa0b1c2);
    expected.tool_bg = .default;
    expected.@"error" = .default;
    expected.code = rgb(1);
    try t.expectEqualDeep(expected, patch);
    const full = try parseJson(t.allocator,
        \\{"colors":{"text":"#334155","subtle":"#4b5c70","muted":"#617284","border":"#879eb2","accent":"#62548a",
        \\ "tool_bg":"#e5eff6","overlay_bg":"#dce7f1","user_bg":"#d4e4f4","selection_bg":"#c2daf0","composer_bg":"",
        \\ "diff_add_bg":"#dbece2","diff_del_bg":"#f4dfe3","user_fg":"#1e4b6b","user_border":"#2d6e7e","focus":"#2d6e7e",
        \\ "link":"#1f5c7a","tool_cmd":"#1f5c7a","code":"#9c5560","success":"#2f6856","warning":"#9a6016","error":"#a63d57"}}
    );
    try t.expectEqualDeep(palette(.mist).*, full);
}

test "JSON rejects missing roles without a base and malformed or unknown fields" {
    const t = std.testing;
    const invalid =
        \\{
        \\[]
        \\null
        \\{}
        \\{"colors":{"text":"#123456"}}
        \\{"base":"main"}
        \\{"base":"custom","colors":{}}
        \\{"base":null,"colors":{}}
        \\{"base":"main","extra":true,"colors":{}}
        \\{"base":"main","vars":[],"colors":{}}
        \\{"base":"mist","vars":{"a":"#abcdef","b":"a"},"colors":{}}
        \\{"base":"main","vars":{"unused":null},"colors":{}}
        \\{"base":"main","colors":[]}
        \\{"base":"main","colors":{"unknown":"#123456"}}
        \\{"base":"moon","colors":{"text":"missing"}}
        \\{"base":"dawn","colors":{"text":42}}
        \\{"base":"main","colors":{"text":"","text":"#123456"}}
    ;
    var lines = mem.splitScalar(u8, invalid, '\n');
    while (lines.next()) |bad| try t.expectError(error.InvalidTheme, parseJson(t.allocator, bad));
    for ([_][]const u8{ "123456", "#abc", "#x23456", "#0000000", "#aa_bb1", "#12345g", "#012345 " }) |bad| {
        const json = try t.allocator.print("{{\"base\":\"main\",\"colors\":{{\"text\":\"{s}\"}}}}", .{bad});
        defer t.allocator.free(json);
        try t.expectError(error.InvalidTheme, parseJson(t.allocator, json));
    }
}

test "only missing files fall back to builtins; a bad shadow, oversized file or FIFO is invalid" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try t.expectEqualDeep(palette(.main).*, (try load(t.allocator, t.io, root, "main", null)).colors);
    try t.expectError(error.InvalidTheme, load(t.allocator, t.io, null, "absent", null));
    try t.expectError(error.InvalidTheme, load(t.allocator, t.io, root, "../main", null));
    try tmp.dir.createDir(t.io, "themes", .default_dir);
    const path = "themes/main.json";
    const json =
        \\{"base":"main","colors":{"text":"#123456"}}
    ;
    var buf: [file_limit + 1]u8 = @splat(' ');
    @memcpy(buf[0..json.len], json);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = buf[0..file_limit] });
    try t.expectEqual(rgb(0x123456), (try load(t.allocator, t.io, root, "main", null)).colors.text);
    for ([_][]const u8{ "{", "{}", &buf }) |data| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
        try t.expectError(error.InvalidTheme, load(t.allocator, t.io, root, "main", null));
    }
    try tmp.dir.deleteFile(t.io, path);
    try t.expectEqualDeep(palette(.main).*, (try load(t.allocator, t.io, root, "main", null)).colors);
    var fifo = try std.process.spawn(t.io, .{ .argv = &.{ "mkfifo", path }, .cwd = .{ .dir = tmp.dir } });
    try t.expectEqual(std.process.Child.Term{ .exited = 0 }, try fifo.wait(t.io));
    try t.expectError(error.InvalidTheme, load(t.allocator, t.io, root, "main", null));
}

test "auto takes the user's own main or dawn after the background, and is never a file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    for ([_]?Background{ null, .dark, .light }, [_]Builtin{ .main, .main, .dawn }) |found, name| {
        const active = try load(t.allocator, t.io, root, "auto", found);
        try t.expect(active.name.auto());
        try t.expectEqualDeep(palette(name).*, active.colors);
    }
    try tmp.dir.createDir(t.io, "themes", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "themes/auto.json", .data = "{" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "themes/dawn.json", .data =
        \\{"base":"dawn","colors":{"text":"#123456"}}
    });
    try t.expectEqual(rgb(0x123456), (try load(t.allocator, t.io, root, "auto", .light)).colors.text);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "themes/main.json", .data = "{" });
    // main.json may not be the one to read.
    try t.expectEqualDeep(plain(null).colors, (try load(t.allocator, t.io, root, "auto", null)).colors);
    try tmp.dir.deleteFile(t.io, "themes/main.json");
    try t.expectEqualDeep(console_palette, (try load(t.allocator, t.io, root, "auto", .console)).colors);
    try t.expectEqual(palette(.main).text, (try load(t.allocator, t.io, root, "main", .console)).colors.text);
}

test "dawn is legible on white" {
    const contrast = struct {
        fn light(c: v.Color) f64 {
            var sum: f64 = 0;
            for (c.rgb, [_]f64{ 0.2126, 0.7152, 0.0722 }) |byte, weight| {
                const x = @as(f64, @floatFromInt(byte)) / 255;
                sum += weight * if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
            }
            return sum;
        }
        fn of(fg: v.Color, bg: v.Color) f64 {
            return (light(bg) + 0.05) / (light(fg) + 0.05);
        }
    }.of;
    const t = std.testing;
    const pal = palette(.dawn);
    for ([_]v.Color{ rgb(0xffffff), rgb(0xfafafa) }) |white| {
        for ([_]v.Color{ pal.text, pal.warning, pal.success, pal.@"error" }) |fg| try t.expect(contrast(fg, white) >= 4.5);
        try t.expect(contrast(pal.muted, white) >= 3.5);
    }
    try t.expect(contrast(pal.success, pal.diff_add_bg) >= 4.5);
    try t.expect(contrast(pal.@"error", pal.diff_del_bg) >= 4.5);
}

test "discovery keeps builtin order then sorted valid user stems, bounded independently of iteration order" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const dir = try tmp.dir.createDirPathOpen(t.io, "themes", .{});
    defer dir.close(t.io);
    try dir.createDir(t.io, "dir.json", .default_dir);
    for ([_][]const u8{ "z.json", "auto.json", "a-0_b.json", "main.json", "B.json", "3.json", "bad.a.json", "skip", "space y.json", ".json" }) |file|
        try dir.writeFile(t.io, .{ .sub_path = file, .data = "{}" });
    const names = try listNames(t.io, root);
    try t.expectEqual(7, names.len);
    for (names.items[0..names.len], [_][]const u8{ "auto", "main", "moon", "dawn", "mist", "a-0_b", "z" }) |*name, expected|
        try t.expectEqualStrings(expected, name.text());
    try t.expectEqualStrings("auto", names.next("disappeared"));
    for (0..70) |i| {
        var buf: [32]u8 = undefined;
        try dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&buf, "b{d:0>2}.json", .{69 - i}), .data = "{}" });
    }
    const capped = try listNames(t.io, root);
    try t.expectEqual(64, capped.len);
    try t.expectEqualStrings("b57", capped.items[63].text());
}
