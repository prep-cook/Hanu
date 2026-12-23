//! Gateway credentials. Only Source crosses the status display boundary.
const std = @import("std");
const schema = @import("settings.zig");
const Config = schema.Config;
const credentials = @import("credentials.zig");
const validateKey = @import("hanu_provider").catalog.validateKey;
const Text = []const u8;

pub const Source = union(enum) { none, env: Text, saved };
pub const Credential = struct { key: Text = "", source: Source = .none };

pub const Gateway = struct {
    cfg: Config,
    credential: Credential,
    aa_key: []const u8 = "",
    worker: error{ InvalidConfig, SameWorkerKey }!WorkerKey = .none,
};

/// Null permits saved lookup. Workers without a live key stop at none.
pub fn environment(cfg: Config, env: *const std.process.Environ.Map) !?Credential {
    const s = cfg.settings;
    const name = s.api_key_env;
    if (s.providerName() == null) {
        if (s.providerForVariable(name)) |id| {
            std.log.warn("{f} belongs to provider {s}; use a different --api-key-env or HANU_API_KEY_ENV for the flat gateway", .{ std.json.fmt(name, .{}), id });
            return error.InvalidConfig;
        }
        // A flat override is not permission to reuse a named gateway's secrets.
        const headers_source = s.sources[comptime schema.keyIndex("extra_headers")];
        if (headers_source == .env or headers_source == .flag) for (s.providers.entries.values()) |p| {
            const key = env.get(p.api_key_env) orelse "";
            for (s.extra_headers) |h| {
                if (key.len != 0 and std.mem.find(u8, h.value, key) != null) return error.InvalidConfig;
                for (p.extra_headers) |other| if (other.value.len != 0 and std.mem.eql(u8, other.value, h.value)) return error.InvalidConfig;
            }
        };
    }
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

pub const WorkerKey = union(enum) { none, withheld, delegated: Text };

pub fn workerKey(env: *const std.process.Environ.Map, s: *const schema.Settings, key: Text) !WorkerKey {
    const name = s.worker_api_key_env orelse return .none;
    if (nested(env) or std.mem.eql(u8, s.api_key_env, "HANU_WORKER_KEY")) return .none;
    const value = env.get(name) orelse "";
    if (s.providerName() != null) return if (value.len == 0) .none else .withheld;
    if (value.len == 0) return error.InvalidConfig;
    if (std.mem.eql(u8, value, key)) return error.SameWorkerKey;
    return .{ .delegated = value };
}
