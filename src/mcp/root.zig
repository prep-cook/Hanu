//! Synchronous MCP operations over a fresh stdio connection per server.
const std = @import("std");
const rpc = @import("rpc.zig");
const Text = []const u8;
const Value = std.json.Value;

/// An explicit, already resolved child environment binding.
pub const Binding = struct { name: Text, value: Text };
/// Absolute executable in argv[0]. Only PATH and HOME come from environ.
/// Supply the build version for clientInfo. No server input is evaluated.
pub const Options = struct {
    argv: []const Text,
    environ: *const std.process.Environ.Map,
    env: []const Binding = &.{},
    version: Text,
};

pub const Revision = enum { @"2025-03-26", @"2025-06-18", @"2025-11-25", @"2026-07-28" };
pub const Tool = struct { name: Text, description: ?Text, input_schema: Value };
pub const List = struct { revision: Revision, tools: []const Tool, skipped: usize };
pub const CallResult = struct {
    revision: Revision,
    is_error: bool,
    content: []const Value,
    structured_content: ?Value,
};
/// Local method names and numeric codes, never RPC messages or error data.
/// A lost call reply sets effects_unknown. A tool-level isError is a normal result.
pub const Diagnostic = struct {
    method: Text = "server/discover",
    code: ?i64 = null,
    effects_unknown: bool = false,
    /// How the server ended, if it did so before the handshake.
    term: ?std.process.Child.Term = null,
    /// The unredacted end of the server's stderr if the handshake failed. Lives in Command.
    stderr: Text = "",
    stderr_cut: bool = false,
};
/// Keep at least this much of a longer stderr.
pub const stderr_tail = 1024;

/// Share one command across sequential server contacts to share the time and
/// wire budgets. The caller can signal interruption via cancel or Io cancellation.
pub const Command = struct {
    io: std.Io,
    started_ms: i64,
    cancel: ?*const std.atomic.Value(bool) = null,
    remaining: usize = 4 * 1024 * 1024,
    diagnostic: Diagnostic = .{},
    stderr: [2 * stderr_tail]u8 = undefined,
    stderr_len: usize = 0,

    /// Start the monotonic budget before any contact with a server.
    pub fn start(io: std.Io) Command {
        return .{ .io = io, .started_ms = std.Io.Clock.awake.now(io).toMilliseconds() };
    }

    /// Read all pages or fail. List callable tools and count unsupported names in skipped.
    /// All returned data lives in arena.
    pub fn list(cmd: *Command, arena: std.mem.Allocator, opts: Options) !List {
        var client = try rpc.Client.connect(cmd, arena, opts, 30_000);
        defer _ = client.conn.close();
        return client.list();
    }

    /// Validate one JSON object before spawning. Pass "{}" for no arguments.
    /// Results live in arena. Never retry a call, even on EOF.
    pub fn call(cmd: *Command, arena: std.mem.Allocator, opts: Options, name: Text, arguments: Text) !CallResult {
        cmd.diagnostic = .{};
        if (!rpc.validName(name)) return error.InvalidToolName;
        const args = try rpc.arguments(arena, arguments);
        var client = try rpc.Client.connect(cmd, arena, opts, 60_000);
        defer _ = client.conn.close();
        return client.call(name, args);
    }
};

test {
    _ = @import("client_test.zig");
}
