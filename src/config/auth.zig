//! Gateway credentials. Only Source crosses the status display boundary.
const std = @import("std");
const Config = @import("settings.zig").Config;
const credentials = @import("credentials.zig");
const validateKey = @import("hanu_provider").catalog.validateKey;
const Text = []const u8;

pub const Source = union(enum) { none, env: Text, saved };
pub const Credential = struct { key: Text = "", source: Source = .none };

/// Null permits saved lookup. Workers without a live key stop at none.
pub fn environment(cfg: Config, env: *const std.process.Environ.Map) !?Credential {
    const name = cfg.settings.api_key_env;
    if (env.get(name)) |key| if (key.len != 0) {
        try validateKey(key);
        return .{ .key = key, .source = .{ .env = name } };
    };
    if (nested(env) or std.mem.eql(u8, name, "HANU_WORKER_KEY")) return Credential{};
    return null;
}

pub fn load(a: std.mem.Allocator, io: std.Io, cfg: Config, env: *const std.process.Environ.Map) !Credential {
    if (try environment(cfg, env)) |live| {
        if (!nested(env) and !std.mem.eql(u8, cfg.settings.api_key_env, "HANU_WORKER_KEY")) credentials.checkPermissions(io, cfg.home);
        return live;
    }
    const key = try credentials.get(a, io, cfg) orelse return .{};
    return .{ .key = key, .source = .saved };
}

/// Bash injects the ledger identity even when no worker key was delegated.
pub fn nested(env: *const std.process.Environ.Map) bool {
    return env.contains("HANU_AGENT_RUN") or env.contains("HANU_AGENT_LEDGER");
}

pub fn unencryptedDestination(destination: Text, key: Text, headers: []const std.http.Header) ?Text {
    if (key.len == 0 or !credentials.insecureHttp(destination)) return null;
    const secrets: @import("hanu_provider").transport.Secrets = .{ .key = key, .headers = headers };
    return if (secrets.reflected(destination)) "[redacted]" else destination;
}

pub fn warnHttp(destination: Text, key: Text, headers: []const std.http.Header) void {
    const shown = unencryptedDestination(destination, key, headers) orelse return;
    std.log.warn("HTTP sends the gateway key unencrypted to {s}", .{shown});
}
