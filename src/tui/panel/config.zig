//! Public projection of one config layer. The TTY owns the form and previews;
//! requests carry no references to the overlay past the view lock.
const std = @import("std");
const m = @import("hanu_model");
const v = @import("vaxis");
const i18n = @import("../i18n.zig");
const theme = @import("../theme.zig");
const Hit = @import("../hit.zig");
const Picker = @import("picker.zig");
const ListCursor = @import("../list_cursor.zig");
const Line = @import("../line_input.zig").LineInput(4096);
const A = std.mem.Allocator;
const Text = []const u8;
const Config = @This();

pub const Connection = @import("connection.zig");
pub const rate = @import("model.zig").rate;
pub const Hidden = @import("hidden.zig");

pub const Secret = struct {
    bytes: []u8,
    missing: bool = false,

    pub fn wipe(secret: *Secret) void {
        std.crypto.secureZero(u8, secret.bytes);
        secret.missing = true;
    }
};

/// Saved secrets stay in the file. Only replacements travel with a draft.
pub const Entry = struct {
    name: Text,
    saved: ?Text = null,
    // Equal paths can have different JSON spellings in the launch file.
    saved_index: ?usize = null,
    command: Text = "",
    bindings: Text = "",
    args: bool = false,
    secret: ?*Secret = null,

    pub fn clone(e: Entry, a: A) !Entry {
        var out: Entry = .{
            .name = try a.dupe(u8, e.name),
            .saved = try copy(a, e.saved),
            .saved_index = e.saved_index,
            .command = try a.dupe(u8, e.command),
            .bindings = try a.dupe(u8, e.bindings),
            .args = e.args,
        };
        if (e.secret) |secret| {
            out.secret = try a.create(Secret);
            out.secret.?.* = .{ .bytes = try a.dupe(u8, secret.bytes), .missing = secret.missing };
        }
        return out;
    }

    pub fn missing(e: Entry) bool {
        return if (e.secret) |secret| secret.missing else false;
    }
};

pub const Scope = enum { user, project };
pub const Group = enum { connection, model, retry, tools, appearance };
pub const Action = enum { none, load, scope, stage, reset, preview, save, restart };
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
    effective_count: usize = 0,
    entries: []const Entry = &.{},
    // A value-only change is invisible in the masked before/after summaries.
    changed: bool = false,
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
        return r.changed or (r.target == null) != (r.original == null) or
            !std.mem.eql(u8, r.target orelse "", r.original orelse "");
    }

    pub fn locked(r: Row, scope: Scope) bool {
        return (r.user_only and scope == .project) or r.env != null;
    }
};

pub const Change = struct { key: Text, text: ?Text = null, original: ?Text = null, entries: ?[]const Entry = null };
pub const Request = struct {
    /// Receives why a file was refused.
    hint: ?*?m.Refusal = null,
    action: Action = .load,
    scope: Scope = .user,
    version: ?[32]u8 = null,
    changes: []const Change = &.{},
    preview: Text = "",
    connection: Connection.Update = .{},
    picker: ?struct { add: bool, id: Text, prefix: Text = "" } = null,
};
pub const Result = struct {
    rows: []const Row,
    version: ?[32]u8,
    palette: ?theme.Active = null,
    language: ?i18n.Language = null,
    display: Display = .{},
    dir_sync_failed: bool = false,
    /// config.json as a staged request would leave it.
    config: ?Text = null,
    state: Connection.State = .{},
    restart: bool = false,
    partial: Text = "",
};
pub const Service = struct {
    ctx: *const anyopaque,
    apply: *const fn (*const anyopaque, A, Request) anyerror!Result,
};

pub const back_key: v.Key = .{ .codepoint = 'g', .mods = .{ .ctrl = true } };
pub const review_key: v.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } };

pub const Mode = enum { list, form, review, collection, entry, connect, models, model_edit, summary, http, restart, partial };
pub const Notice = enum { none, invalid, dirty, stale, failed, read_failed, saved, saved_unsynced, empty, too_long, bad_theme, bad_name, need_fields, taken, reserved, header_limit, bad_binding, bad_args, reenter, hidden_limit, bad_paste, duplicate, need_key, bad_key, binding, bad_price, bad_model, unsafe, no_env, no_store, repair };
net: Connection = .{},
partial: Text = "",
arena: ?std.heap.ArenaAllocator = null,
rows: []const Row = &.{},
version: ?[32]u8 = null,
scope: Scope = .user,
mode: Mode = .list,
notice: Notice = .none,
/// Set when `notice` is `.repair`.
repair: m.Refusal = undefined,
busy: bool = false,
selected: usize = 0,
list: ListCursor = .{},
review: Picker = .{},
choice: Picker = .{},
field: Line = .{},
items: Picker = .{},
operation: enum { add, edit, remove, earlier, later } = .add,
focus: usize = 0,
command: Line = .{},
bindings: Line = .{},
hidden: Hidden = .{},
require_secret: bool = false,
staged_palette: ?theme.Active = null,
staged_language: ?i18n.Language = null,
form_palette: ?theme.Active = null,

pub fn suspendSecrets(c: *Config) void {
    c.net.state.wipe();
    if (c.hidden.line.len != 0) c.require_secret = true;
    c.hidden.wipe();
    for (c.rows) |row| for (row.entries) |e| {
        if (e.secret) |secret| secret.wipe();
    };
    if (c.mode == .entry and c.operation == .edit and c.current().entries[c.items.selected].missing()) c.require_secret = true;
    if (c.rejected()) return;
    if (c.require_secret or c.missing()) {
        c.notice = .reenter;
        if (c.mode == .review or c.mode == .summary or c.mode == .http) c.mode = .list;
    }
}

fn missing(c: *const Config) bool {
    if (c.net.state.missing()) return true;
    for (c.rows) |row| for (row.entries) |e| {
        if (e.missing()) return true;
    };
    return false;
}

pub fn deinit(c: *Config) void {
    c.suspendSecrets();
    if (c.arena) |*ar| ar.deinit();
}

pub fn count(c: *const Config) usize {
    var n: usize = @intFromBool(c.net.state.catalog != null);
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
    if (action == .load) return .{ .scope = c.scope };
    if (action == .scope) return .{ .action = action, .scope = if (c.scope == .user) .project else .user };
    const net = try Connection.update(c, a, action);
    const connecting = Connection.stagingConnection(c, action);
    const choosing = action == .stage and (c.mode == .models or (c.mode == .model_edit and c.net.choosing));
    var changes: std.ArrayList(Change) = .empty;
    for (c.rows, 0..) |r, i| {
        if (Connection.special(r)) continue;
        const editing = i == c.selected and (action == .reset or (action == .stage and (c.mode == .form or c.mode == .entry or c.mode == .collection)));
        if (choosing and (r.is("model") or r.is("reasoning_effort"))) {
            const text: ?Text = if (net.patch) |patch| blk: {
                if (r.is("model")) break :blk patch.values.get(.id);
                const effort = patch.values.get(.default_effort);
                break :blk if (effort.len == 0) null else effort;
            } else if (r.is("model")) c.net.form.?.row().model else @tagName(c.net.form.?.effort.?);
            if (!r.locked(c.scope)) try changes.append(a, .{ .key = try a.dupe(u8, r.key), .text = try copy(a, text), .original = try copy(a, r.original) });
            continue;
        }
        if (connecting and c.net.at == .launch) {
            if (r.is("extra_headers") and c.net.clear_headers) {
                try changes.append(a, .{ .key = "extra_headers", .entries = &.{}, .original = try copy(a, r.original) });
                continue;
            }
            if (r.is("base_url") or r.is("api_key_env")) {
                const text = if (r.is("base_url")) net.binding.?.url else net.binding.?.variable;
                if (!std.mem.eql(u8, text, r.value)) {
                    try changes.append(a, .{ .key = try a.dupe(u8, r.key), .text = text, .original = try copy(a, r.original) });
                    continue;
                }
            }
        }
        if (!editing and !r.pending()) continue;
        if (r.collection and !(editing and action == .reset) and (editing or r.target != null)) {
            try changes.append(a, .{ .key = try a.dupe(u8, r.key), .original = try copy(a, r.original), .entries = try c.entries(a, r, editing) });
            continue;
        }
        const text = if (!editing) r.target else if (action == .reset) null else c.input();
        try changes.append(a, .{ .key = try a.dupe(u8, r.key), .text = try copy(a, text), .original = try copy(a, r.original) });
    }
    return .{ .action = action, .scope = c.scope, .version = c.version, .changes = changes.items, .connection = net };
}

pub fn accept(c: *Config, arena: std.heap.ArenaAllocator, req: Request, result: Result) void {
    const choosing = c.net.choosing;
    const provider = c.net.provider;
    const collection = req.action == .stage and (c.mode == .entry or c.mode == .collection);
    c.deinit();
    c.require_secret = false;
    c.arena = arena;
    c.rows = result.rows;
    c.net = .{ .state = result.state };
    c.partial = result.partial;
    c.selected = @min(c.selected, c.rows.len -| 1);
    c.version = result.version;
    c.scope = req.scope;
    c.mode = if (collection) .collection else .list;
    if (collection) {
        const n = c.current().entries.len;
        c.items.selected = @min(n -| 1, switch (c.operation) {
            .add => n -| 1,
            .earlier => c.items.selected -| 1,
            .later => c.items.selected + 1,
            else => c.items.selected,
        });
        c.items.list.reveal = true;
    }
    if (result.partial.len != 0) c.mode = .partial else if (result.restart) c.mode = .restart else if (req.connection.patch) |patch| {
        if (!choosing) {
            c.net.provider = provider;
            Connection.models(c, false, patch.values.get(.id));
        }
    }
    c.list.reveal = true;
    c.notice = if (result.dir_sync_failed) .saved_unsynced else if (req.action == .save) .saved else .none;
    c.form_palette = null;
    c.staged_palette = if (req.action == .save) null else result.palette;
    c.staged_language = if (req.action == .save) null else result.language;
    if (req.picker) |requested| {
        for (c.rows, 0..) |r, i| if (r.is("model")) {
            c.selected = i;
            break;
        };
        Connection.models(c, false, requested.id);
        if (!requested.add and (c.net.form == null or !std.mem.eql(u8, requested.id, c.net.form.?.row().model))) {
            c.notice = .stale;
            return;
        }
        Connection.edit(c, requested.add);
        if (requested.add) c.net.fields.getPtr(.id).set(requested.prefix);
    }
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
        .collection, .entry => c.items.list.scroll(by),
        .form => if (!c.busy) c.choice.list.scroll(by),
        .models => if (c.net.form) |*form| form.move(by),
        else => c.net.scroll.scroll(by),
    }
}

pub fn back(c: *Config) Action {
    if (c.mode == .partial) return .load;
    if (c.mode == .http) {
        c.mode = .summary;
        c.net.visible = false;
        c.net.scroll = .{};
        return .none;
    }
    if (c.mode == .model_edit) {
        c.mode = .models;
        c.notice = .none;
        return .none;
    }
    if (c.mode == .models and c.net.choosing) {
        c.mode = .connect;
        c.net.choosing = false;
        c.focus = if (c.net.op.paste()) 4 else 0;
        c.net.scroll = .{};
        c.notice = if (c.require_secret) .reenter else .none;
        return .none;
    }
    c.hidden.wipe();
    c.require_secret = false;
    c.mode = if (c.mode == .entry) .collection else .list;
    c.notice = .none;
    c.form_palette = null;
    return .none;
}

pub fn modelBase(c: *const Config) Hit.Target {
    return (Hit.Target{}).scoped(.{ c.scope, c.mode }).named(c.current().key).scoped(c.net.choosing);
}

/// A key hint addresses the active draft, including its selected item.
/// Do not inspect hidden input, even to distinguish two edits.
pub fn target(c: *const Config) Hit.Target {
    const n = &c.net;
    const base = (Hit.Target{}).scoped(.{ c.scope, c.mode });
    if (c.rows.len == 0) return base;
    const r = c.current();
    const row = base.named(r.key);
    return switch (c.mode) {
        .form => if (r.choices.len > 0) row.named(c.input()) else row,
        .entry, .collection => if (c.items.selected < r.entries.len) row.scoped(.{ c.focus, c.operation, c.items.selected }).named(r.entries[c.items.selected].name) else row.scoped(c.focus),
        .models => if (n.form) |*form| form.target(c.modelBase()) else row,
        .model_edit => row.scoped(.{ c.focus, n.api, n.adding, n.choosing }).named(n.fields.getPtrConst(.id).text()),
        .connect => row.scoped(.{ c.focus, n.at, n.provider, n.op, n.clear_headers, n.controlCount() }),
        .restart => row.scoped(n.restart),
        .http, .summary => row.scoped(.{ n.state.provider, n.state.reviewed().remote, n.state.op() }).named(n.state.reviewed().destination),
        else => row,
    };
}

/// The argument is a lookup hint, never sufficient to identify a row.
pub fn valid(c: *const Config, e: Hit.Entry) bool {
    const base = c.target();
    const t = e.target;
    const i = t.arg;
    return switch (t.control) {
        .setting => i < c.rows.len and (c.mode == .list or (c.mode == .review and c.rows[i].pending())) and base.named(c.rows[i].key).id == t.id,
        .choice => c.mode == .form and i < c.current().choices.len and base.named(c.current().choices[i]).id == t.id,
        .item => c.mode == .collection and i < c.current().entries.len and base.named(c.current().entries[i].name).id == t.id,
        .model => c.mode == .models and c.net.form != null and i < c.net.form.?.rows.len and base.named(c.net.form.?.rows[i].model).id == t.id,
        else => base.id == t.id,
    };
}

pub fn canFocus(c: *const Config) bool {
    return !c.busy and !c.rejected() and c.notice != .too_long;
}

fn selectedChoice(c: *Config) Action {
    c.choice.list.reveal = true;
    c.choice.sync(c.current().choices.len);
    c.notice = .none;
    return if (c.current().is("theme")) .preview else .none;
}

pub fn lineAt(c: *Config, i: usize) *Line {
    if (c.mode == .connect) return switch (c.net.controlAt(i)) {
        .name => &c.bindings,
        .url => &c.field,
        .variable => &c.command,
        else => unreachable,
    };
    return ([_]*Line{ &c.field, &c.command, &c.bindings })[i];
}

pub fn pick(c: *Config, e: Hit.Entry, col: u16) Action {
    const i = e.target.arg;
    const n = &c.net;
    switch (e.target.control) {
        .setting => if (c.mode == .review) {
            var at: usize = 0;
            for (c.rows[0..i]) |r| at += @intFromBool(r.pending());
            c.review.selected = at;
            c.review.list.reveal = true;
        } else {
            c.selected = i;
            c.notice = .none;
            c.list.reveal = true;
        },
        .choice => if (!c.busy) {
            c.choice.selected = i;
            return c.selectedChoice();
        },
        .item => {
            c.items.selected = i;
            c.items.list.reveal = true;
            c.notice = .none;
        },
        .focus, .cursor => if (c.canFocus()) {
            const active = c.mode == .form or c.focus == i;
            if (c.mode != .form) c.focus = i;
            n.scroll.reveal = true;
            if (e.target.control == .cursor) {
                const width = e.right - e.left;
                const x = col - e.left;
                if (c.mode == .model_edit)
                    n.fields.getPtr(n.fieldAt(i)).place(active, width, x)
                else
                    c.lineAt(i).place(active, width, x);
            }
        },
        .option => if (c.canFocus()) Connection.choose(c, i),
        .model, .effort => if (!c.busy) {
            _ = n.form.?.pick(c.modelBase(), e.target);
        },
        else => {},
    }
    return .none;
}

pub fn key(c: *Config, k: v.Key, pasted: bool) Action {
    if (c.rows.len == 0) return .none;
    const cp = k.codepoint;
    const plain = k.matchExact(cp, .{});
    if (!pasted and k.matchExact('g', .{ .ctrl = true })) return c.back();
    if (c.mode == .models and !c.net.choosing and !pasted and k.matchExact('s', .{ .ctrl = true })) c.mode = .list;
    switch (c.mode) {
        .list, .form, .review, .collection, .entry => {},
        else => return Connection.key(c, k, pasted),
    }
    if (c.mode == .collection or c.mode == .entry) return c.collectionKey(k, pasted);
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
        if (r.choices.len == 0) return c.textKey(&c.field, k, pasted, false);
        if (pasted or !plain) return .none;
        const n = r.choices.len;
        if (cp == '[' or cp == ']' or (cp == ' ' and r.boolean())) {
            c.choice.selected = (c.choice.selected + (if (cp == '[') n - 1 else 1)) % n;
        } else if (!flat(&c.choice, n, cp)) return .none;
        return c.selectedChoice();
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
        if (c.missing()) {
            c.notice = .reenter;
        } else if (c.net.state.reviewed().mask_url and Connection.review(c)) {
            c.notice = .unsafe;
        } else if (c.count() == 0) {
            c.notice = .empty;
        } else {
            c.notice = .none;
            c.mode = if (Connection.review(c)) .summary else .review;
            c.net.scroll = .{};
            c.net.visible = false;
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
            if (cp == 'r') {
                if (Connection.gatewayRow(r)) return if (r.pending()) .reset else .none;
                if (Connection.special(r)) return .none;
                if (r.target != null and (r.is("base_url") or r.is("api_key_env") or r.is("model"))) c.net.state.wipe();
                return if (r.target != null) .reset else .none;
            }
            if (Connection.connectionRow(r)) {
                Connection.open(c);
                return .none;
            }
            if (r.is("model")) {
                Connection.models(c, false, null);
                return .none;
            }
            if (r.collection) {
                c.items = .{};
                c.mode = .collection;
                return .none;
            }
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

fn entries(c: *const Config, a: A, r: Row, editing: bool) ![]const Entry {
    const adding = editing and c.operation == .add;
    const removing = editing and c.operation == .remove;
    const out = try a.alloc(Entry, r.entries.len + @as(usize, @intFromBool(adding)) - @as(usize, @intFromBool(removing)));
    const i = c.items.selected;
    var n: usize = 0;
    for (r.entries, 0..) |e, j| {
        if (removing and j == i) continue;
        if (!editing or c.operation != .edit or j != i) out[n] = try e.clone(a);
        n += 1;
    }
    if (!editing) return out;
    switch (c.operation) {
        .remove => {},
        .earlier => std.mem.swap(Entry, &out[i], &out[i - 1]),
        .later => std.mem.swap(Entry, &out[i], &out[i + 1]),
        .add, .edit => {
            var e: Entry = if (adding) .{ .name = "" } else r.entries[i];
            e.name = c.field.text();
            e.command = c.command.text();
            e.bindings = c.bindings.text();
            const slot = &out[if (adding) n else i];
            if (c.hidden.line.len != 0) e.secret = null;
            slot.* = try e.clone(a);
            if (c.hidden.line.len != 0) {
                slot.secret = try a.create(Secret);
                slot.secret.?.* = .{ .bytes = try a.dupe(u8, c.hidden.line.text()) };
            }
        },
    }
    return out;
}

pub fn fields(c: *const Config) usize {
    return if (c.current().is("skills_dirs")) 1 else if (c.current().is("extra_headers")) 2 else 4;
}

fn openEntry(c: *Config, add: bool) void {
    const e: Entry = if (add) .{ .name = "" } else c.current().entries[c.items.selected];
    c.operation = if (add) .add else .edit;
    c.focus = 0;
    c.require_secret = e.missing();
    c.hidden.wipe();
    for ([_]*Line{ &c.field, &c.command, &c.bindings }, [_]Text{ e.name, e.command, e.bindings }) |line, text| {
        line.* = .{};
        if (text.len != 0 and !line.insert(text)) {
            c.notice = .too_long;
            return;
        }
    }
    c.mode = .entry;
    if (c.require_secret) c.notice = .reenter;
}

pub fn rejected(c: *const Config) bool {
    return c.notice == .hidden_limit or c.notice == .bad_paste;
}

pub fn rejectHiddenInput(c: *Config) void {
    if (c.rejected()) return;
    if (!Connection.hidden(c) and (c.mode != .entry or c.focus == 0 or c.focus != c.fields() - 1)) return;
    c.hidden.wipe();
    c.require_secret = true;
    c.notice = .bad_paste;
}

fn collectionKey(c: *Config, k: v.Key, pasted: bool) Action {
    const cp = k.codepoint;
    const plain = !pasted and k.matchExact(cp, .{});
    const r = c.current();
    const n = r.entries.len;
    if (c.mode == .collection) {
        if (!plain) return .none;
        c.notice = .none;
        if (flat(&c.items, n, cp) or c.busy) return .none;
        if (cp == 'a') c.openEntry(true) else if (n != 0) switch (cp) {
            'e', v.Key.enter => c.openEntry(false),
            'd' => {
                c.operation = .remove;
                return .stage;
            },
            '[', ']' => {
                if (!r.is("skills_dirs") or (if (cp == '[') c.items.selected == 0 else c.items.selected + 1 >= n)) return .none;
                c.operation = if (cp == '[') .earlier else .later;
                return .stage;
            },
            else => {},
        };
        return .none;
    }
    if (c.busy) return .none;
    // Ordinary keys may be the tail of a paste without bracket markers.
    // Neither a new paste nor a focus change can acknowledge the error.
    if (c.rejected()) return c.recover(k, pasted);
    const fields_len = c.fields();
    if (plain and (cp == v.Key.up or cp == v.Key.down)) {
        if (c.notice != .too_long) c.focus = if (cp == v.Key.up) c.focus -| 1 else @min(fields_len - 1, c.focus + 1);
        return .none;
    }
    if (plain and cp == v.Key.enter) {
        if (c.notice == .too_long) return .none;
        if (c.field.len == 0) {
            c.notice = .invalid;
            return .none;
        }
        if (c.hidden.line.len == 0 and (c.require_secret or (fields_len == 2 and c.operation == .add))) {
            c.notice = .reenter;
            c.focus = fields_len - 1;
            return .none;
        }
        if (c.operation == .edit) {
            const e = r.entries[c.items.selected];
            if (c.hidden.line.len == 0 and std.mem.eql(u8, e.name, c.field.text()) and std.mem.eql(u8, e.command, c.command.text()) and std.mem.eql(u8, e.bindings, c.bindings.text())) return c.back();
        }
        return .stage;
    }
    if (c.focus != 0 and c.focus == fields_len - 1) return c.textKey(&c.hidden.line, k, pasted, true);
    return c.textKey(c.lineAt(c.focus), k, pasted, false);
}

pub fn recover(c: *Config, k: v.Key, pasted: bool) Action {
    if (!pasted and (k.matchExact(v.Key.backspace, .{}) or k.matchExact('u', .{ .ctrl = true }))) {
        c.hidden.wipe();
        c.notice = .none;
    }
    return .none;
}

pub fn textKey(c: *Config, f: anytype, k: v.Key, pasted: bool, comptime hidden: bool) Action {
    const limit: Notice = if (hidden) .hidden_limit else .too_long;
    const cp = k.codepoint;
    if (pasted and cp == v.Key.enter) {
        if (hidden) c.rejectHiddenInput() else c.notice = limit;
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
                if (hidden) std.crypto.secureZero(u8, f.buf[f.len..]);
                c.notice = .none;
                return .none;
            },
            else => {},
        } else if (!k.matchExact(cp, .{ .shift = true })) return .none;
    }
    var buf: [4]u8 = undefined;
    defer if (hidden) std.crypto.secureZero(u8, &buf);
    const bytes = Line.keyText(k, &buf) orelse {
        if (hidden and (pasted or cp < 32 or (cp >= 127 and cp <= 159))) c.rejectHiddenInput();
        return .none;
    };
    if (c.notice == limit) return .none;
    if (!hidden and !Connection.publicText(bytes)) {
        c.notice = limit;
        return .none;
    }
    if (f.insert(bytes)) {
        c.notice = .none;
    } else {
        if (hidden) c.rejectHiddenInput();
        c.notice = limit;
    }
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
    var c: Config = .{ .rows = &.{.{ .key = "context_budget", .group = .model, .source = "user", .value = "test", .target = "test" }} };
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
        .{ .key = "context_budget", .group = .model, .source = "flag", .value = "launch" },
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

test "hidden input and staged bytes are wiped on tab switch, save, replacement and teardown" {
    const t = std.testing;
    for (0..4) |i| {
        var bytes = "fake-secret".*;
        var secret: Secret = .{ .bytes = &bytes };
        var c: Config = .{ .rows = &.{.{ .key = "extra_headers", .value = "{}", .source = "user", .collection = true, .entries = &.{.{ .name = "X", .secret = &secret }} }} };
        try t.expect(c.hidden.line.insert(&bytes));
        switch (i) {
            0 => c.suspendSecrets(),
            1, 2 => c.accept(.init(t.allocator), .{ .action = if (i == 1) .save else .stage }, .{ .rows = &.{}, .version = null }),
            else => c.deinit(),
        }
        try t.expect(std.mem.allEqual(u8, &bytes, 0));
        try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
        if (i != 3) c.deinit();
    }
}
