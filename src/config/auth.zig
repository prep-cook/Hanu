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
    if (nested(env) or std.mem.eql(u8, name, "HANU_WORKER_KEY")) return .{};
    const reader = lookup orelse return .{};
    const key = try reader.get(reader.context, cfg) orelse return .{};
    try validateKey(key);
    return .{ .key = key, .source = .saved };
}

/// Bash injects the ledger identity even when no worker key was delegated.
pub fn nested(env: *const std.process.Environ.Map) bool {
    return env.contains("HANU_AGENT_RUN") or env.contains("HANU_AGENT_LEDGER");
}

pub fn load(a: std.mem.Allocator, io: std.Io, cfg: config.Config, env: *const std.process.Environ.Map, lookup: ?Lookup) !Credential {
    var reader: config.credentials.Reader = .{ .arena = a, .io = io };
    const credential = try resolve(cfg, env, lookup orelse reader.lookup());
    if (credential.source == .env and !nested(env) and !std.mem.eql(u8, cfg.settings.api_key_env, "HANU_WORKER_KEY"))
        config.credentials.checkPermissions(io, cfg.home);
    return credential;
}

pub fn warnHttp(destination: Text, key: Text, headers: []const std.http.Header) void {
    if (key.len == 0 or !std.mem.startsWith(u8, destination, "http://")) return;
    const secrets: @import("hanu_provider").transport.Secrets = .{ .key = key, .headers = headers };
    std.log.warn("HTTP sends the gateway key unencrypted to {s}", .{if (secrets.reflected(destination)) "[redacted]" else destination});
}
