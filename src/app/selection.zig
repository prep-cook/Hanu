//! The TUI model picker borrows the launch context, never a saved credential.
const std = @import("std");
const config = @import("config");
const schema = config.schema;
const tui = @import("tui");
const A = std.mem.Allocator;
const Text = []const u8;
const Selection = @This();
const rt = @import("hanu_runtime");
const launch_model = @import("launch_model.zig");
const Effort = config.models.Effort;
const Entry = config.models.Entry;
const Model = tui.ModelChoice;
const eql = std.mem.eql;

settings: *const @import("settings.zig"),
launch: *const config.Config,
saved_key: bool,

pub fn service(self: *const Selection) Model.Service {
    return .{ .ctx = self, .load = load, .confirm = confirm };
}

const Snapshot = struct {
    inputs: config.Inputs,
    compatible: bool,
};

fn sameHeaders(lhs: []const std.http.Header, rhs: []const std.http.Header) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |l, r| if (!std.ascii.eqlIgnoreCase(l.name, r.name) or !eql(u8, l.value, r.value)) return false;
    return true;
}

fn read(self: *const Selection, a: A, hint: config.files.Hint) !Snapshot {
    const ctx = &self.settings.source;
    const inputs = try config.inputs(a, ctx.io, ctx.project, ctx.env, ctx.flags, .{ .purpose = .run, .hint = hint }, true);
    var disk = inputs.settings;
    const fixed = self.launch.settings;
    // Compare the running gateway, not a new default from disk or a prefix it has since gained.
    disk.model = if (fixed.providerName() != null) fixed.model else "any";
    if (!eql(u8, disk.providerName() orelse "", fixed.providerName() orelse "")) return .{ .inputs = inputs, .compatible = false };
    const urls = disk.connection(a, .run, self.launch.api) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .inputs = inputs, .compatible = false },
    };
    const compatible = eql(u8, urls.base, self.launch.urls.base) and eql(u8, disk.api_key_env, fixed.api_key_env) and
        disk.store == fixed.store and disk.transport == fixed.transport and
        sameHeaders(disk.extra_headers, fixed.extra_headers);
    return .{ .inputs = inputs, .compatible = compatible };
}

/// Without a choice of model, `id` keeps the live connection whatever its prefix now names.
fn row(self: *const Selection, snap: *const Snapshot, live: rt.Selection, id: Text, chosen: bool) Model.Row {
    const settings = &snap.inputs.settings;
    const prefix = settings.providers.prefix(id);
    const gateway = prefix orelse "";
    const elsewhere = !eql(u8, gateway, self.launch.settings.providerName() orelse "");
    const reopens = chosen and elsewhere;
    const current = eql(u8, id, live.model) and !reopens;
    const found = config.models.capabilities(snap.inputs.directory, id, prefix);
    var entry = found orelse (if (reopens) null else self.launch.directory.get(id)) orelse Entry{};
    // Effort changes keep the live API and its already-authorized key.
    if (current) entry.api = switch (self.launch.api) {
        .messages => .messages,
        .chat_completions => .chat_completions,
        .responses => .responses,
    };
    const levels = entry.allowedEfforts();
    if (current) return .{
        .model = id,
        .notes = entry.notes,
        .levels = if (found == null) levels.intersectWith(live.levels) else levels,
        .effort = live.effort,
        .price = live.price,
        .context_window = live.context_window,
        .context_budget = live.context_budget,
        .max_tokens = live.max_tokens,
    };

    const api = entry.transportApi();
    const trusted = (config.models.capabilities(snap.inputs.trusted.user.?, id, prefix) orelse Entry{}).trustedApi();
    var s: schema.Settings = .{ .model = id };
    var invalid = false;
    // Saving a new default may already have rebound the unlisted
    // launch model's original settings on disk.
    const level = if (!reopens and found == null and eql(u8, id, self.launch.settings.model)) launch: {
        s = self.launch.settings;
        break :launch s.reasoning_effort;
    } else config.bind(&s, snap.inputs.layers, entry, false) catch blk: {
        invalid = true;
        break :blk null;
    };
    const effort = if (entry.selectEffort(level, false)) |name|
        std.meta.stringToEnum(Effort, name)
    else |_|
        null;
    const compatible = snap.compatible and std.meta.eql(api, self.launch.api) and
        (!self.saved_key or eql(u8, id, self.launch.settings.model) or (trusted != null and std.meta.eql(trusted.?, api)));
    return .{
        .model = id,
        .notes = entry.notes,
        .levels = levels,
        .effort = effort,
        .price = launch_model.startupPrice(api, entry.price, .{}) catch unreachable,
        .context_window = s.context_window,
        .context_budget = s.context_budget,
        .max_tokens = entry.max_tokens,
        .gateway = if (reopens) gateway else null,
        // The launch that reopens the session decides by itself.
        .disabled = if (reopens) null else if (!compatible) .restart else if (invalid) .budget else null,
    };
}

/// The flat gateway first, then the named providers in config order.
fn rank(settings: *const schema.Settings, id: Text) usize {
    return if (settings.providers.prefix(id)) |name| settings.providers.entries.getIndex(name).? + 1 else 0;
}

fn less(settings: *const schema.Settings, l: Model.Row, r: Model.Row) bool {
    const at, const other = .{ rank(settings, l.model), rank(settings, r.model) };
    return if (at == other) std.mem.lessThan(u8, l.model, r.model) else at < other;
}

/// `rows` in the order of `less`. The flat gateway counts once it lists a model or its URL is set.
fn tabs(a: A, settings: *const schema.Settings, rows: []const Model.Row, live: Text, default: Text) ![]const Model.Tab {
    const names = settings.providers.entries.keys();
    var list: std.ArrayList(Model.Tab) = try .initCapacity(a, names.len + 1);
    var rest = rows;
    for (0..names.len + 1) |i| {
        var n: usize = 0;
        while (n < rest.len and rank(settings, rest[n].model) == i) n += 1;
        defer rest = rest[n..];
        if (i == 0 and n == 0 and settings.sources[comptime schema.keyIndex("base_url")] == .default) continue;
        const host = @import("setup.zig").serviceName(settings.base_url);
        // Two tabs never share a name.
        const label = if (i != 0) names[i - 1] else if (settings.providers.entries.contains(host)) settings.base_url else host;
        var tab: Model.Tab = .{ .prefix = if (i == 0) "" else try a.print("{s}/", .{label}), .label = try a.dupe(u8, label), .rows = rest[0..n] };
        for ([_]Text{ default, live }) |id| for (tab.rows, 0..) |r, at| if (eql(u8, r.model, id)) {
            tab.start = at;
        };
        list.appendAssumeCapacity(tab);
    }
    return if (list.items.len > 1) list.items else &.{};
}

fn userDefault(snap: *const Snapshot) Text {
    const user = snap.inputs.layers.get(.user);
    return if (user.raw == null) (schema.Settings{}).model else user.id;
}

fn validId(settings: *const schema.Settings, id: Text) bool {
    var s = settings.*;
    s.model = id;
    return config.models.validId(id) and config.models.validId(s.wireModel());
}

/// `typed` is listed even when no catalog has it, as `--model` accepts it.
fn load(ctx: *const anyopaque, a: A, live: rt.Selection, typed: ?Text, hint: config.files.Hint) !Model.Catalog {
    const self: *const Selection = @ptrCast(@alignCast(ctx));
    var scratch = std.heap.ArenaAllocator.init(tui.Config.Hidden.wiping(&self.settings.gpa));
    defer scratch.deinit();
    const snap = try self.read(scratch.allocator(), hint);
    const dir = snap.inputs.directory;
    const initial = self.launch.settings.model;
    var extra: [3]Text = undefined;
    var missing = std.ArrayList(Text).initBuffer(&extra);
    if (!dir.contains(live.model)) missing.appendAssumeCapacity(live.model);
    if (!eql(u8, initial, live.model) and !dir.contains(initial)) missing.appendAssumeCapacity(initial);
    if (typed) |id| {
        if (!validId(&snap.inputs.settings, id)) return error.UnknownModel;
        if (!dir.contains(id) and !eql(u8, id, live.model) and !eql(u8, id, initial)) missing.appendAssumeCapacity(id);
    }
    const rows = try a.alloc(Model.Row, dir.count() + missing.items.len);
    var ids = dir.keyIterator();
    for (rows) |*r| {
        const id = if (ids.next()) |key| key.* else missing.pop().?;
        r.* = self.row(&snap, live, try a.dupe(u8, id), true);
        if (r.notes) |notes| r.notes = try a.dupe(u8, notes);
        if (r.gateway) |name| r.gateway = try a.dupe(u8, name);
    }
    const settings = &snap.inputs.settings;
    std.mem.sort(Model.Row, rows, settings, less);
    return .{ .rows = rows, .versions = snap.inputs.versions(), .tabs = try tabs(a, settings, rows, live.model, userDefault(&snap)) };
}

/// Resolve the launch that reopens this session with `choice` typed, over the staged User
/// file if any. Without a key the result names the variable; null means it can start.
fn refusal(self: *const Selection, tmp: A, a: A, choice: config.Choice, staged: ?Text) !?Model.Result {
    const ctx = &self.settings.source;
    const flags = try @import("parse.zig").choose(tmp, ctx.flags, choice);
    var preview: schema.Preview = .{ .options = .{ .config_json = staged } };
    const next = try config.gateway(tmp, ctx.io, ctx.project, ctx.env, flags, .{ .purpose = .run, .interactive = true, .preview = &preview }, true);
    if (next.credential.key.len == 0) return .{ .install = null, .no_key = .{
        .provider = try a.dupe(u8, launch_model.providerName(next.cfg)),
        .variable = try a.dupe(u8, next.cfg.settings.api_key_env),
    } };
    _ = next.worker catch return error.WorkerKey;
    return null;
}

fn confirm(ctx: *const anyopaque, a: A, live: rt.Selection, choice: Model.Choice) !Model.Result {
    const self: *const Selection = @ptrCast(@alignCast(ctx));
    const adapter = &self.settings.source;
    var scratch = std.heap.ArenaAllocator.init(tui.Config.Hidden.wiping(&self.settings.gpa));
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const snap = try self.read(tmp, choice.hint);
    if (!std.meta.eql(choice.versions, snap.inputs.versions())) return error.FileChanged;
    const id = choice.model orelse live.model;
    if (!validId(&snap.inputs.settings, id)) return error.UnknownModel;
    const candidate = self.row(&snap, live, id, choice.model != null);
    if (candidate.disabled) |reason| return switch (reason) {
        .restart => error.RestartRequired,
        .budget => error.InvalidConfig,
    };
    const reopens = candidate.gateway != null;
    if (!reopens and !candidate.levels.contains(choice.effort)) return error.UnsupportedEffort;
    const typed: config.Choice = .{ .model = id, .effort = @tagName(choice.effort) };
    const selected: rt.Selection = .{
        .model = try a.dupe(u8, id),
        .effort = choice.effort,
        .levels = candidate.levels,
        .price = candidate.price,
        .context_window = candidate.context_window,
        .context_budget = candidate.context_budget,
        .max_tokens = candidate.max_tokens,
    };
    if (!choice.save) {
        if (reopens) if (try self.refusal(tmp, a, typed, null)) |refused| return refused;
        return .{ .install = selected };
    }

    // Match Config's locks on the effective settings before staging.
    var disk = snap.inputs.settings;
    _ = config.bind(&disk, snap.inputs.layers, snap.inputs.directory.get(disk.model) orelse .{}, false) catch null;
    const model_key = comptime schema.keyIndex("model");
    const effort_key = comptime schema.keyIndex("reasoning_effort");
    const needs_model = choice.model == null and !eql(u8, live.model, userDefault(&snap));
    if ((choice.model != null or needs_model) and disk.sources[model_key] == .env) return .{ .install = null, .env = schema.keys[model_key].env };
    if (disk.sources[effort_key] == .env) return .{ .install = null, .env = schema.keys[effort_key].env };
    if (needs_model) return error.NotDefaultModel;
    const changes = [_]config.Edit.Change{
        .{ .name = "model", .text = choice.model },
        .{ .name = "reasoning_effort", .text = @tagName(choice.effort) },
    };
    const edit = try config.Edit.prepare(tmp, adapter.io, adapter.project, adapter.env, .user, if (choice.model == null) changes[1..] else &changes, choice.hint);
    if (reopens) if (try self.refusal(tmp, a, typed, edit.write.bytes)) |refused| return refused;
    const saved = try edit.saveSelection(tmp, adapter.io, adapter.project, adapter.env, adapter.flags, choice.versions, choice.model != null);
    return .{
        .install = if (saved.project) null else selected,
        .project = saved.project,
        .flag = saved.flag,
        .effort_flag = saved.effort_flag,
        .launch_error = saved.launch_error,
        .dir_sync_failed = saved.dir_sync_failed,
    };
}
