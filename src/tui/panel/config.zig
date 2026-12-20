//! Public projection of one config layer. The TTY owns the form and previews;
//! requests carry no references to the overlay past the view lock.
const std = @import("std");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const theme = @import("../theme.zig");
const Picker = @import("picker.zig");
const ListCursor = @import("../list_cursor.zig");
const Line = @import("../line_input.zig").LineInput(4096);
const A = std.mem.Allocator;
const Text = []const u8;
const Config = @This();

pub const Scope = enum { user, project };
pub const Group = enum { connection, model, retry, tools, appearance };
pub const Action = enum { none, load, scope, stage, reset, preview, save };
pub const Display = struct { requested: Text = "default", source: Text = "default" };
pub const Row = struct {
    group: Group = .connection,
    key: Text,
    source: Text,
    value: Text,
    target: ?Text = null,
    original: ?Text = null,
    choices: []const Text = &.{},
    user_only: bool = false,
    collection: bool = false,
    env: ?Text = null,

    pub fn is(r: Row, name: Text) bool {
        return std.mem.eql(u8, r.key, name);
    }

    pub fn boolean(r: Row) bool {
        return r.choices.len == 2 and std.mem.eql(u8, r.choices[0], "false");
    }

    fn initialChoice(r: Row) usize {
        for (r.choices, 0..) |option, i| {
            if (std.mem.eql(u8, r.target orelse r.value, option)) return i;
        }
        return 0;
    }

    pub fn pending(r: Row) bool {
        return (r.target == null) != (r.original == null) or
            !std.mem.eql(u8, r.target orelse "", r.original orelse "");
    }

    pub fn locked(r: Row, scope: Scope) bool {
        return (r.user_only and scope == .project) or r.env != null or r.collection or
            r.is("base_url") or r.is("api_key_env") or r.is("worker_api_key_env") or r.is("aa_api_key_env");
    }
};

pub const Change = struct { key: Text, text: ?Text, original: ?Text };
pub const Request = struct {
    action: Action = .load,
    scope: Scope = .user,
    version: ?[32]u8 = null,
    changes: []const Change = &.{},
    preview: Text = "",
};
pub const Result = struct {
    rows: []const Row,
    version: ?[32]u8,
    palette: ?theme.Active = null,
    language: ?i18n.Language = null,
    display: Display = .{},
    dir_sync_failed: bool = false,
};
pub const Service = struct {
    ctx: *const anyopaque,
    apply: *const fn (*const anyopaque, A, Request) anyerror!Result,
};

pub const Mode = enum { list, form, review };
pub const Notice = enum { none, invalid, dirty, stale, failed, read_failed, saved, saved_unsynced, empty, too_long, bad_theme };
arena: ?std.heap.ArenaAllocator = null,
rows: []const Row = &.{},
version: ?[32]u8 = null,
scope: Scope = .user,
mode: Mode = .list,
notice: Notice = .none,
busy: bool = false,
selected: usize = 0,
list: ListCursor = .{},
review: Picker = .{},
choice: Picker = .{},
field: Line = .{},
staged_palette: ?theme.Active = null,
staged_language: ?i18n.Language = null,
form_palette: ?theme.Active = null,

pub fn deinit(c: *Config) void {
    if (c.arena) |*ar| ar.deinit();
}

pub fn count(c: *const Config) usize {
    var n: usize = 0;
    for (c.rows) |r| n += @intFromBool(r.pending());
    return n;
}

pub fn current(c: *const Config) Row {
    if (c.mode != .review) return c.rows[c.selected];
    var n: usize = 0;
    for (c.rows) |r| if (r.pending()) {
        if (n == c.review.selected) return r;
        n += 1;
    };
    unreachable;
}

pub fn input(c: *const Config) Text {
    const choices = c.current().choices;
    return if (choices.len > 0) choices[c.choice.selected] else c.field.text();
}

pub fn language(c: *const Config, active: i18n.Language) i18n.Language {
    if (c.mode == .form and c.current().is("language")) return std.meta.stringToEnum(i18n.Language, c.input()).?;
    return c.staged_language orelse active;
}

pub fn palette(c: *const Config, active: *const theme.Palette) *const theme.Palette {
    if (c.form_palette) |*p| return &p.colors;
    if (c.staged_palette) |*p| return &p.colors;
    return active;
}

fn copy(a: A, s: ?Text) !?Text {
    return if (s) |value| try a.dupe(u8, value) else null;
}

pub fn request(c: *const Config, a: A, action: Action) !Request {
    if (action == .preview) return .{ .action = action, .preview = try a.dupe(u8, c.input()) };
    if (action == .load or action == .scope) return .{ .action = action, .scope = if (action == .scope and c.scope == .user) .project else .user };
    var changes: std.ArrayList(Change) = .empty;
    for (c.rows, 0..) |r, i| {
        const editing = i == c.selected and action != .save;
        if (!editing and !r.pending()) continue;
        const text = if (!editing) r.target else if (action == .reset) null else c.input();
        try changes.append(a, .{ .key = try a.dupe(u8, r.key), .text = try copy(a, text), .original = try copy(a, r.original) });
    }
    return .{ .action = action, .scope = c.scope, .version = c.version, .changes = changes.items };
}

pub fn accept(c: *Config, arena: std.heap.ArenaAllocator, req: Request, result: Result) void {
    c.deinit();
    c.arena = arena;
    c.rows = result.rows;
    c.version = result.version;
    c.scope = req.scope;
    c.mode = .list;
    c.list.reveal = true;
    c.notice = if (result.dir_sync_failed) .saved_unsynced else if (req.action == .save) .saved else .none;
    c.form_palette = null;
    c.staged_palette = if (req.action == .save) null else result.palette;
    c.staged_language = if (req.action == .save) null else result.language;
}

fn flat(p: *Picker, n: usize, cp: u21) bool {
    p.list.reveal = true;
    if (ListCursor.delta(cp, p.list.page)) |by| p.move(n, by) else switch (cp) {
        v.Key.home, v.Key.end => {
            p.selected = if (cp == v.Key.home) 0 else n -| 1;
            p.sync(n);
        },
        else => return false,
    }
    return true;
}

pub fn scroll(c: *Config, by: i64) void {
    switch (c.mode) {
        .list => c.list.scroll(by),
        .review => c.review.list.scroll(by),
        .form => if (!c.busy) c.choice.list.scroll(by),
    }
}

fn back(c: *Config) Action {
    c.mode = .list;
    c.notice = .none;
    c.form_palette = null;
    return .none;
}

pub fn key(c: *Config, k: v.Key, pasted: bool) Action {
    if (c.rows.len == 0) return .none;
    const cp = k.codepoint;
    const plain = k.matchExact(cp, .{});
    if (!pasted and k.matchExact('g', .{ .ctrl = true })) return c.back();
    if (c.mode == .form) {
        if (c.busy) return .none;
        const r = c.current();
        if (!pasted and plain and cp == v.Key.enter) {
            if (c.notice == .too_long) return .none;
            const unchanged = if (r.choices.len == 0)
                std.mem.eql(u8, c.field.text(), r.target orelse r.value)
            else
                c.choice.selected == r.initialChoice();
            return if (unchanged) c.back() else .stage;
        }
        if (r.choices.len == 0) return c.textKey(k, pasted);
        if (pasted or !plain) return .none;
        const n = r.choices.len;
        if (cp == '[' or cp == ']' or (cp == ' ' and r.boolean())) {
            c.choice.selected = (c.choice.selected + (if (cp == '[') n - 1 else 1)) % n;
            c.choice.list.reveal = true;
            c.choice.sync(n);
        } else if (!flat(&c.choice, n, cp)) return .none;
        c.notice = .none;
        return if (r.is("theme")) .preview else .none;
    }
    if (pasted) return .none;
    if (c.mode == .review) {
        if (!plain) return .none;
        if (cp == v.Key.enter and !c.busy) return .save;
        _ = flat(&c.review, c.count(), cp);
        return .none;
    }
    if (k.matchExact('s', .{ .ctrl = true })) {
        if (c.busy) return .none;
        if (c.count() == 0) {
            c.notice = .empty;
        } else {
            c.notice = .none;
            c.mode = .review;
            c.review = .{};
        }
        return .none;
    }
    if (!plain) return .none;
    c.list.reveal = true;
    c.notice = .none;
    const n = c.rows.len;
    if (ListCursor.delta(cp, c.list.page)) |by| {
        c.selected = @min(ListCursor.move(c.selected, by), n - 1);
    } else switch (cp) {
        v.Key.home, v.Key.end => c.selected = if (cp == v.Key.home) 0 else n - 1,
        '[', ']' => {
            if (c.count() == 0) return .scope;
            c.notice = .dirty;
        },
        v.Key.enter, 'r' => {
            const r = c.current();
            if (c.busy or r.locked(c.scope)) return .none;
            if (cp == 'r') return if (r.target != null) .reset else .none;
            c.choice = .{ .selected = r.initialChoice() };
            if (r.choices.len == 0) {
                const value = r.target orelse r.value;
                c.field = .{};
                if (value.len != 0 and !c.field.insert(value)) {
                    c.notice = .too_long;
                    return .none;
                }
            }
            c.mode = .form;
            if (r.is("theme")) return .preview;
        },
        else => {},
    }
    return .none;
}

fn textKey(c: *Config, k: v.Key, pasted: bool) Action {
    const f = &c.field;
    const cp = k.codepoint;
    if (pasted and cp == v.Key.enter) {
        c.notice = .too_long;
        return .none;
    }
    if (!pasted) {
        if (k.matchExact('b', .{ .ctrl = true }) or k.matchExact('f', .{ .ctrl = true })) {
            f.step(cp == 'f');
            return .none;
        }
        if (k.matchExact(cp, .{})) switch (cp) {
            v.Key.home, v.Key.end => {
                f.cursor = if (cp == v.Key.home) 0 else f.len;
                return .none;
            },
            v.Key.backspace, v.Key.delete => {
                f.remove(cp == v.Key.backspace);
                c.notice = .none;
                return .none;
            },
            else => {},
        } else if (!k.matchExact(cp, .{ .shift = true })) return .none;
    }
    var buf: [4]u8 = undefined;
    const bytes = Line.keyText(k, &buf) orelse return .none;
    if (c.notice != .too_long) c.notice = if (f.insert(bytes)) .none else .too_long;
    return .none;
}

test "root brackets only switch scope; form brackets only cycle; busy freezes drafts" {
    const t = std.testing;
    var c: @This() = .{ .rows = &.{.{ .key = "store", .source = "default", .value = "false", .choices = &.{ "false", "true" } }} };
    const next: v.Key = .{ .codepoint = ']' };
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    try t.expectEqual(Action.scope, c.key(next, false));
    try t.expect(c.mode == .list and c.choice.selected == 0);
    _ = c.key(enter, false);
    _ = c.key(next, false);
    try t.expect(c.choice.selected == 1 and c.mode == .form);
    c.busy = true;
    _ = c.key(next, false);
    try t.expectEqual(Action.none, c.key(enter, false));
    try t.expect(c.choice.selected == 1 and c.mode == .form);
    c.busy = false;
    try t.expectEqual(Action.stage, c.key(enter, false));
}

test "busy review cannot save; reset and pasted shortcuts never activate the wrong action" {
    const t = std.testing;
    var c: Config = .{ .rows = &.{.{ .key = "model", .source = "user", .value = "test", .target = "test" }} };
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    try t.expectEqual(Action.none, c.key(.{ .codepoint = 'r', .mods = .{ .ctrl = true } }, false));
    try t.expectEqual(Action.reset, c.key(.{ .codepoint = 'r' }, false));
    _ = c.key(enter, false);
    _ = c.key(.{ .codepoint = 'b', .mods = .{ .ctrl = true } }, false);
    _ = c.key(.{ .codepoint = '[', .text = "[r]漢" }, true);
    try t.expectEqualStrings("tes[r]漢t", c.input());
    _ = c.key(.{ .codepoint = v.Key.delete }, false);
    _ = c.key(.{ .codepoint = v.Key.backspace }, false);
    try t.expectEqualStrings("tes[r]", c.input());
    _ = c.key(enter, true);
    try t.expectEqual(Action.none, c.key(enter, false));
    try t.expectEqual(Notice.too_long, c.notice);
    _ = c.key(.{ .codepoint = 'g', .mods = .{ .ctrl = true } }, false);
    _ = c.key(.{ .codepoint = 's', .mods = .{ .ctrl = true } }, false);
    try t.expectEqual(Mode.review, c.mode);
    c.busy = true;
    try t.expectEqual(Action.none, c.key(enter, false));
    c.busy = false;
    try t.expectEqual(Action.save, c.key(enter, false));
}

test "unchanged forms keep inherited values out of the draft and preserve staged resets" {
    const t = std.testing;
    const enter: v.Key = .{ .codepoint = v.Key.enter };
    var c: Config = .{ .rows = &.{
        .{ .key = "model", .source = "flag", .value = "launch" },
        .{ .key = "theme", .source = "user", .value = "custom", .choices = &.{ "main", "moon" } },
        .{ .key = "store", .source = "default", .value = "false", .choices = &.{ "false", "true" }, .original = "true" },
    } };
    _ = c.key(enter, false);
    try t.expectEqualStrings("launch", c.input());
    try t.expectEqual(Action.none, c.key(enter, false));
    try t.expectEqual(Mode.list, c.mode);
    c.selected = 1;
    try t.expectEqual(Action.preview, c.key(enter, false));
    try t.expectEqual(Action.none, c.key(enter, false));
    try t.expectEqual(Mode.list, c.mode);
    c.selected = 2;
    _ = c.key(enter, false);
    _ = c.key(.{ .codepoint = ']' }, false);
    _ = c.key(.{ .codepoint = '[' }, false);
    try t.expectEqual(Action.none, c.key(enter, false));
    try t.expectEqual(Mode.list, c.mode);
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const req = try c.request(ar.allocator(), .save);
    try t.expectEqual(1, req.changes.len);
    try t.expectEqualStrings("store", req.changes[0].key);
    try t.expectEqual(null, req.changes[0].text);
}
