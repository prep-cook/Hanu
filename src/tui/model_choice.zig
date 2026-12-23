//! Only public, caller-owned model data crosses the settings callback.
const std = @import("std");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const Text = []const u8;
const A = std.mem.Allocator;

const Connection = @import("panel/connection.zig");

pub const Row = struct {
    provider: Connection.Provider = .responses,
    fields: Connection.Fields = .initFill(""),
    model: Text,
    notes: ?Text,
    levels: std.EnumSet(m.Effort),
    effort: ?m.Effort,
    price: ?m.Price,
    context_window: u64,
    context_budget: u64,
    max_tokens: ?u32,
    /// The provider to restart on when it is not the running one; empty for the flat gateway.
    gateway: ?Text = null,
    disabled: ?enum { restart, budget } = null,
};

/// One provider in `/model`.
pub const Tab = struct {
    /// What its model IDs start with; empty for the flat gateway.
    prefix: Text,
    label: Text,
    /// Its part of the catalog's rows.
    rows: []const Row,
    /// Its running or default model, else its first.
    start: usize = 0,
};

pub const Catalog = struct {
    rows: []Row,
    versions: [4]?[32]u8,
    /// Empty with a single provider. Together the tabs hold every row in order.
    tabs: []const Tab = &.{},
};

pub const Choice = struct {
    versions: [4]?[32]u8,
    model: ?Text = null, // null pins the running model and edits only effort
    effort: m.Effort,
    save: bool,
    /// Receives why a file was refused.
    hint: ?*?m.Refusal = null,
};

pub const Result = struct {
    install: ?rt.Selection,
    effort_flag: bool = false,
    launch_error: ?anyerror = null,
    /// Name of the environment variable that prevented a save.
    env: ?Text = null,
    /// The other gateway has no key. Nothing was saved.
    no_key: ?struct { provider: Text, variable: Text } = null,
    project: bool = false,
    flag: bool = false,
    dir_sync_failed: bool = false,
};

pub const Service = struct {
    ctx: *const anyopaque,
    /// `typed` is a model ID to list too.
    load: *const fn (*const anyopaque, A, rt.Selection, typed: ?Text, hint: ?*?m.Refusal) anyerror!Catalog,
    confirm: *const fn (*const anyopaque, A, rt.Selection, Choice) anyerror!Result,
};
