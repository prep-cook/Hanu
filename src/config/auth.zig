//! Gateway credentials. Only Source crosses the status display boundary.
const std = @import("std");
const config = @import("config.zig");
const validateKey = @import("hanu_provider").catalog.validateKey;
const Text = []const u8;

pub const Source = union(enum) { none, env: Text, saved };
pub const Credential = struct { key: Text = "", source: Source = .none };

/// A reader must match the selected provider and final destination. Its result
/// borrows the launch arena. Absence is different from a read failure.
pub const Lookup = struct {
    context: ?*anyopaque = null,
    get: *const fn (?*anyopaque, config.Config) anyerror!?Text,
};

pub fn resolve(cfg: config.Config, env: *const std.process.Environ.Map, lookup: ?Lookup) !Credential {
    const name = cfg.settings.api_key_env;
    if (env.get(name)) |key| {
        if (key.len != 0) {
            try validateKey(key);
            return .{ .key = key, .source = .{ .env = name } };
        }
    }
    if (std.mem.eql(u8, name, "HANU_WORKER_KEY")) return .{};
    const reader = lookup orelse return .{};
    const key = try reader.get(reader.context, cfg) orelse return .{};
    try validateKey(key);
    return .{ .key = key, .source = .saved };
}
