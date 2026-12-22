//! Config's connection and catalog forms. Only a new replacement travels with
//! a request; the resolved key never leaves the application adapter.
const std = @import("std");
const v = @import("vaxis");
const Config = @import("config.zig");
const Effort = @import("hanu_model").Effort;
const Model = @import("model.zig");
const Choice = @import("../model_choice.zig");
const List = @import("../list_cursor.zig");
const Line = @import("../line_input.zig").LineInput(256);
const Text = []const u8;
const A = std.mem.Allocator;
const eql = std.mem.eql;
const Connection = @This();

pub const Provider = enum {
    responses,
    deepseek,
    glm,
    kimi,
    messages,

    pub fn label(p: Provider) Text {
        return switch (p) {
            .responses => "Responses",
            .deepseek => "DeepSeek",
            .glm => "GLM",
            .kimi => "Kimi",
            .messages => "Claude Messages",
        };
    }
};
pub const Operation = enum {
    keep,
    environment,
    save,
    replace,
    remove,
    pub fn paste(op: Operation) bool {
        return op == .save or op == .replace;
    }
    pub fn writes(op: Operation) bool {
        return op.paste() or op == .remove;
    }
};
pub const Binding = struct {
    name: Text = "",
    provider: Provider,
    url: Text,
    variable: Text,
    op: Operation,
    secret: ?*Config.Secret = null,

    pub fn clone(b: Binding, a: A) !Binding {
        var out: Binding = .{ .name = try a.dupe(u8, b.name), .provider = b.provider, .op = b.op, .url = try a.dupe(u8, b.url), .variable = try a.dupe(u8, b.variable) };
        if (b.secret) |s| {
            out.secret = try a.create(Config.Secret);
            out.secret.?.* = .{ .bytes = try a.dupe(u8, s.bytes), .missing = s.missing };
        }
        return out;
    }
};

pub const Field = enum { id, provider, efforts, default_effort, context_window, max_tokens, input, output, cached_input, cache_write };
pub const Fields = std.EnumArray(Field, Text);
pub const Patch = struct {
    add: bool,
    provider: Provider,
    values: Fields,
};
pub const Revision = struct {
    files: [4]?[32]u8,
    credentials: ?[32]u8,
};
pub const Update = struct {
    revision: ?Revision = null,
    catalog: ?Text = null,
    patch: ?Patch = null,
    binding: ?Binding = null,
    confirmed_base: ?Text = null,
};

pub const State = struct {
    name: Text = "",
    project: bool = false,
    revision: ?Revision = null,
    catalog: ?Text = null,
    binding: ?Binding = null,
    provider: Provider = .responses,
    url: Text = "",
    base: Text = "",
    destination: Text = "",
    variable: Text = "",
    headers: Text = "",
    exposed: []const Text = &.{},
    source_kind: enum { none, env, saved } = .none,
    model: Text = "",
    remote: bool = false,
    mask_url: bool = false,
    edited: Text = "",
    allowed: std.EnumArray(Provider, std.EnumSet(Effort)) = .initFill(.full),
    saved: std.EnumSet(Provider) = .empty,
    models: []Choice.Row = &.{},

    pub fn missing(s: *const State) bool {
        const b = s.binding orelse return false;
        return b.op.paste() and (b.secret == null or b.secret.?.missing);
    }
    pub fn op(s: *const State) Operation {
        return if (s.binding) |b| b.op else .keep;
    }
    pub fn wipe(s: *State) void {
        if (s.binding) |b| if (b.secret) |secret| secret.wipe();
    }
};

state: State = .{},
provider: Provider = .responses,
op: Operation = .keep,
clear_headers: bool = false,
choosing: bool = false,
form: ?Model.Form = null,
adding: bool = false,
api: Provider = .responses,
fields: std.EnumArray(Field, Line) = .initFill(.{}),
scroll: List = .{},
visible: bool = false,
restart: bool = false,

/// Keep bidi overrides and line controls out of editable destinations.
pub fn publicText(bytes: Text) bool {
    var it = (std.unicode.Utf8View.init(bytes) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069, 0x273b => return false,
        else => {},
    };
    return true;
}

pub fn special(row: Config.Row) bool {
    return row.is("provider") or row.is("api_key");
}
pub fn connectionRow(row: Config.Row) bool {
    return special(row) or row.is("base_url") or row.is("api_key_env");
}

pub fn review(c: *const Config) bool {
    const s = &c.net.state;
    if (s.catalog != null or s.op().writes()) return true;
    for (c.rows) |r| if (r.pending() and (r.group == .connection or r.is("model"))) return true;
    return false;
}

pub fn open(c: *Config) void {
    const n = &c.net;
    if (n.state.mask_url) {
        c.notice = .unsafe;
        return;
    }
    n.choosing = false;
    n.provider = n.state.provider;
    n.op = n.state.op();
    n.clear_headers = false;
    if (n.state.variable.len > c.command.buf.len) {
        c.notice = .too_long;
        return;
    }
    c.field.set(n.state.url);
    c.command.set(n.state.variable);
    c.focus = if (c.current().is("base_url")) 1 else if (c.current().is("api_key_env")) 2 else if (c.current().is("api_key")) 3 else 0;
    c.mode = .connect;
    c.hidden.wipe();
    c.require_secret = n.state.missing();
    n.scroll = .{};
}

fn less(_: void, l: Choice.Row, r: Choice.Row) bool {
    return std.mem.lessThan(u8, l.model, r.model);
}

pub fn models(c: *Config, choosing: bool, id: ?Text) void {
    const n = &c.net;
    n.choosing = choosing;
    n.form = null;
    // Only one picker is open. Move matches to the front of its own catalog
    // and sort just that slice. Reopening the full list sorts all rows again.
    var rows = n.state.models;
    if (choosing) {
        var count: usize = 0;
        for (rows) |*row| if (row.provider == n.provider) {
            std.mem.swap(Choice.Row, row, &rows[count]);
            count += 1;
        };
        rows = rows[0..count];
    }
    std.mem.sortUnstable(Choice.Row, rows, {}, less);
    if (rows.len != 0) {
        var selected: usize = 0;
        for (rows, 0..) |r, i| if (eql(u8, r.model, id orelse n.state.model)) {
            selected = i;
            break;
        };
        const row = rows[selected];
        n.form = Model.Form.init(rows, row.model, row.model, row.effort, .embedded) catch unreachable;
    }
    c.mode = .models;
    c.notice = .none;
}

pub fn edit(c: *Config, add: bool) void {
    const n = &c.net;
    if (!add and n.form == null) return;
    if (!add and !publicText(n.form.?.row().model)) {
        c.notice = .unsafe;
        return;
    }
    n.adding = add;
    n.api = if (add) (if (n.choosing) n.provider else n.state.provider) else n.form.?.row().provider;
    for (std.enums.values(Field)) |f| n.fields.getPtr(f).set(if (add) "" else n.form.?.row().fields.get(f));
    c.focus = 0;
    n.scroll = .{};
    c.mode = .model_edit;
    c.notice = .none;
}

pub fn update(c: *const Config, a: A, action: Config.Action) !Update {
    const n = &c.net;
    var out: Update = .{ .revision = n.state.revision };
    if (n.state.catalog) |raw| out.catalog = try a.dupe(u8, raw);
    if (c.mode == .http) out.confirmed_base = try a.dupe(u8, n.state.base);
    if (c.mode == .model_edit) {
        var patch: Patch = .{ .add = n.adding, .provider = n.api, .values = undefined };
        for (std.enums.values(Field)) |f| patch.values.set(f, try a.dupe(u8, n.fields.getPtrConst(f).text()));
        out.patch = patch;
    }
    if (stagingConnection(c, action)) {
        var b: Binding = .{ .name = try a.dupe(u8, n.state.name), .provider = n.provider, .url = try a.dupe(u8, c.field.text()), .variable = try a.dupe(u8, c.command.text()), .op = n.op };
        if (n.op.paste()) {
            b.secret = try a.create(Config.Secret);
            b.secret.?.* = .{ .bytes = try a.dupe(u8, c.hidden.line.text()) };
        }
        out.binding = b;
    } else if (action == .reset and (connectionRow(c.current()) or c.current().is("model"))) {
        // Reset can expose another layer's URL, profile or variable.
        out.binding = null;
    } else if (action == .stage and c.mode == .models and n.form.?.row().provider != n.state.provider) {
        out.binding = null;
    } else if (out.patch != null and eql(u8, n.state.model, out.patch.?.values.get(.id)) and n.api != n.state.provider) {
        out.binding = null;
    } else if (n.state.binding) |b| {
        out.binding = try b.clone(a);
    }
    return out;
}

pub fn stagingConnection(c: *const Config, action: Config.Action) bool {
    return action == .stage and (c.mode == .connect or (c.net.choosing and (c.mode == .models or c.mode == .model_edit)));
}

/// Changes to text or API invalidate the paste, even if later undone.
fn invalidate(c: *Config) void {
    c.net.state.wipe();
    c.hidden.wipe();
    c.require_secret = false;
    c.net.op = .keep;
    c.notice = .none;
}

fn step(index: usize, count: usize, back: bool) usize {
    return (index + (if (back) count - 1 else 1)) % count;
}

/// A click and a cycle key both choose directly. In particular, changing
/// provider or key operation must run the same draft invalidation.
pub fn choose(c: *Config, index: usize) void {
    const n = &c.net;
    const providers = std.enums.values(Provider);
    if (c.mode == .model_edit) {
        switch (n.fieldAt(c.focus)) {
            .provider => {
                if (n.choosing or index >= providers.len or providers[index] == n.api) return;
                if (!n.adding and eql(u8, n.state.model, n.fields.getPtrConst(.id).text())) n.state.wipe();
                n.api = providers[index];
                for ([_]Field{ .efforts, .default_effort, .max_tokens }) |field| n.fields.getPtr(field).set("");
            },
            .default_effort => {
                var options: EffortOptions = undefined;
                const values = n.efforts(&options);
                if (index >= values.len) return;
                n.fields.getPtr(.default_effort).set(values[index]);
            },
            else => return,
        }
    } else if (c.focus == 0) {
        if (index >= providers.len or providers[index] == n.provider) return;
        invalidate(c);
        n.provider = providers[index];
        c.field.set(if (n.provider == n.state.provider) n.state.url else "");
        c.command.set(if (n.provider == n.state.provider) n.state.variable else "HANU_API_KEY");
    } else if (c.focus == 3) {
        const ops = n.operations();
        if (index >= ops.len or ops[index] == n.op) return;
        n.state.wipe();
        c.hidden.wipe();
        c.require_secret = false;
        n.op = ops[index];
    }
    c.notice = .none;
}

pub fn operations(n: *const Connection) []const Operation {
    return if (n.state.saved.contains(n.provider)) &.{ .keep, .environment, .replace, .remove } else &.{ .keep, .environment, .save };
}

pub const EffortOptions = [std.enums.values(Effort).len + 2]Text; // Inherit and a possibly stale draft.

/// The empty value removes the explicit default. Use the same choices for
/// navigation and display, including edits to the supported levels above.
pub fn efforts(n: *const Connection, options: *EffortOptions) []const Text {
    const supported = n.fields.getPtrConst(.efforts).text();
    var levels = n.state.allowed.get(n.api);
    if (supported.len != 0) {
        var selected: std.EnumSet(Effort) = .empty;
        var parts = std.mem.splitScalar(u8, supported, ',');
        while (parts.next()) |part| {
            if (std.meta.stringToEnum(Effort, std.mem.trim(u8, part, " "))) |level| selected.insert(level);
        }
        levels.setIntersection(selected);
    }
    options[0] = "";
    var count: usize = 1;
    var it = levels.iterator();
    while (it.next()) |level| {
        options[count] = @tagName(level);
        count += 1;
    }
    return options[0..count];
}

pub fn effortIndex(n: *const Connection, options: []const Text) ?usize {
    const current = n.fields.getPtrConst(.default_effort).text();
    for (options, 0..) |value, i| if (eql(u8, value, current)) return i;
    return null;
}

pub fn fieldAt(n: *const Connection, pos: usize) Field {
    return @fromBackingInt(@intCast(if (n.api != .messages and pos >= @backingInt(Field.max_tokens)) pos + 1 else pos));
}
pub fn fieldCount(n: *const Connection) usize {
    const end: usize = if (n.state.project) @backingInt(Field.input) else std.enums.values(Field).len;
    return end - @as(usize, @intFromBool(n.api != .messages));
}
pub fn controlCount(n: *const Connection) usize {
    return 4 + @as(usize, @intFromBool(n.op.paste())) + @as(usize, @intFromBool(n.state.headers.len != 0));
}
pub fn hidden(c: *const Config) bool {
    return c.mode == .connect and c.focus == 4 and c.net.op.paste();
}

fn move(c: *Config, cp: u21, count: usize) bool {
    if (List.delta(cp, c.net.scroll.page)) |by| {
        c.focus = @min(List.move(c.focus, by), count - 1);
        c.net.scroll.reveal = true;
        return true;
    }
    return false;
}

pub fn key(c: *Config, k: v.Key, pasted: bool) Config.Action {
    const n = &c.net;
    const cp = k.codepoint;
    const plain = !pasted and k.matchExact(cp, .{});
    const enter = plain and cp == v.Key.enter;
    const change = plain and (cp == '[' or cp == ']' or cp == ' ');
    if (c.mode == .summary or c.mode == .http or c.mode == .partial) {
        if (!plain) return .none;
        if (c.mode == .partial) return if (enter) .load else .none;
        if (enter and n.visible and !c.busy) {
            if (c.mode == .summary and n.state.remote) {
                c.mode = .http;
                n.scroll = .{};
                n.visible = false;
                return .none;
            }
            return .save;
        }
        if (List.delta(cp, n.scroll.page)) |by| n.scroll.scroll(by) else if (cp == v.Key.home) n.scroll.top = 0 else if (cp == v.Key.end) n.scroll.top = std.math.maxInt(u32);
        return .none;
    }
    if (c.mode == .restart) {
        if (plain and (cp == v.Key.up or cp == v.Key.home)) n.restart = false;
        if (plain and (cp == v.Key.down or cp == v.Key.end)) n.restart = true;
        if (change) n.restart = !n.restart;
        if (enter and n.restart) return if (n.visible and !c.busy) .restart else .none;
        if (enter) c.mode = .list;
        return .none;
    }
    if (c.busy) return .none;
    if (n.choosing and enter and n.op.paste() and c.hidden.line.len == 0) {
        c.notice = .reenter;
        return .none;
    }
    if (c.mode == .models) {
        if (plain and (cp == 'a' or cp == 'e')) {
            edit(c, cp == 'a');
            return .none;
        }
        const form = if (n.form) |*f| f else return .none;
        return switch (form.key(k, pasted)) {
            .accept => .stage,
            .cancel => c.back(),
            else => .none,
        };
    }
    if (c.rejected()) return c.recover(k, pasted);
    if (c.notice == .too_long and (enter or (plain and List.delta(cp, 1) != null))) return .none;
    if (c.mode == .model_edit) {
        if (enter) return .stage;
        if (plain and move(c, cp, n.fieldCount())) return .none;
        const f = n.fieldAt(c.focus);
        if (f == .provider) {
            if (change) choose(c, step(@backingInt(n.api), std.enums.values(Provider).len, cp == '['));
        } else if (f == .default_effort) {
            if (change) {
                var options: EffortOptions = undefined;
                const values = n.efforts(&options);
                const i = step(n.effortIndex(values) orelse 0, values.len, cp == '[');
                choose(c, i);
            }
        } else if (f != .id or n.adding) return c.textKey(n.fields.getPtr(f), k, pasted, false);
        return .none;
    }
    if (enter) {
        if (n.op.paste() and c.hidden.line.len == 0) {
            c.notice = if (c.require_secret) .reenter else .need_key;
            return .none;
        }
        if (n.provider != n.state.provider) {
            models(c, true, null);
            return .none;
        }
        return .stage;
    }
    if (plain and move(c, cp, n.controlCount())) return .none;
    if (hidden(c)) {
        const action = c.textKey(&c.hidden.line, k, pasted, true);
        if (c.hidden.line.len != 0) n.state.wipe();
        return action;
    }
    if (c.focus == 1 or c.focus == 2) {
        const line = c.lineAt(c.focus);
        const len = line.len;
        _ = c.textKey(line, k, pasted, false);
        if (line.len != len) invalidate(c);
        return .none;
    }
    if (plain and (cp == v.Key.home or cp == v.Key.end)) {
        c.focus = if (cp == v.Key.home) 0 else n.controlCount() - 1;
        n.scroll.reveal = true;
        return .none;
    }
    if (change) {
        c.notice = .none;
        if (c.focus == 0) {
            choose(c, step(@backingInt(n.provider), std.enums.values(Provider).len, cp == '['));
        } else if (c.focus == 3) {
            const ops = n.operations();
            const i = std.mem.findScalar(Operation, ops, n.op) orelse 0;
            choose(c, step(i, ops.len, cp == '['));
        } else n.clear_headers = !n.clear_headers;
    }
    return .none;
}

test "key drafts wipe on dependent edits, tab switches, cancellation and teardown" {
    const t = std.testing;
    var bytes = [_]u8{ 'T', 'e', 's', 't' };
    var secret: Config.Secret = .{ .bytes = &bytes };
    var c: Config = .{ .rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }} };
    c.net.state.binding = .{ .url = "https://a.invalid", .provider = .responses, .variable = "TOKEN", .op = .save, .secret = &secret };
    open(&c);
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.key(.{ .codepoint = ']' }, false);
    try t.expect(c.net.provider == .deepseek and c.net.op == .keep);
    try t.expect(std.mem.allEqual(u8, &bytes, 0) and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    c.focus = 1;
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.key(.{ .codepoint = 'h' }, false);
    try t.expect(c.net.op == .keep and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    c.suspendSecrets();
    try t.expect(c.require_secret and std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    _ = c.back();
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
    try t.expect(c.hidden.line.insert("example-only"));
    c.deinit();
    try t.expect(std.mem.allEqual(u8, &c.hidden.line.buf, 0));
}

test "leaving the filtered picker cannot use a wiped key or a price offset as the key field" {
    const t = std.testing;
    var c: Config = .{ .rows = &.{.{ .key = "provider", .value = "Responses", .source = "models.json" }} };
    defer c.deinit();
    open(&c);
    c.net.provider = .messages;
    c.net.op = .save;
    try t.expect(c.hidden.line.insert("only-for-this-provider"));
    models(&c, true, null);
    edit(&c, true);
    c.focus = c.net.fieldCount() - 1;
    c.suspendSecrets();
    try t.expectEqual(Config.Mode.model_edit, c.mode);
    try t.expectEqual(Config.Action.none, c.key(.{ .codepoint = v.Key.enter }, false));
    _ = c.back();
    _ = c.back();
    try t.expect(hidden(&c));
    try t.expect(c.hidden.line.len == 0 and c.require_secret);
}

test "one Config catalog supports filtered and full model lists in ID order" {
    const t = std.testing;
    var rows: [3]Choice.Row = undefined;
    for (&rows, [_]Text{ "cedar", "birch", "ash" }) |*row, name| {
        row.* = .{ .model = name, .provider = if (name[0] == 'b') .messages else .responses, .effort = .high, .levels = .full, .price = null, .notes = null, .context_window = 0, .context_budget = 0, .max_tokens = null };
    }
    var c: Config = .{};
    defer c.deinit();
    c.net.state.models = &rows;
    models(&c, true, "cedar");
    try t.expect(c.net.form != null);
    try t.expectEqual(2, c.net.form.?.rows.len);
    try t.expectEqualStrings("cedar", c.net.form.?.row().model);
    c.net.provider = .glm;
    models(&c, true, null);
    try t.expect(c.net.form == null);
    models(&c, false, null);
    for (c.net.form.?.rows, [_]Text{ "ash", "birch", "cedar" }) |row, name| try t.expectEqualStrings(name, row.model);
}
