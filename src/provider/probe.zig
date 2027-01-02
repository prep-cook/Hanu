//! The explicit M0 diagnostic is a one-attempt consumer of the production provider.

const std = @import("std");

pub const catalog = @import("catalog.zig");
pub const codec = @import("codec.zig");
pub const segment = @import("segment.zig");
pub const transport = @import("transport.zig");

pub const Wire = segment.Wire;
pub const Usage = @import("common.zig").Usage;
pub const Message = @import("common.zig").Message;
pub const Secrets = @import("common.zig").Secrets;
pub const Result = union(enum) { completed: Usage, http_status: std.http.Status };

pub const Options = struct {
    api: transport.Api,
    user_agent: []const u8,
    headers: []const std.http.Header = &.{},
    effort: []const u8 = "medium",
    http_url: []const u8,
    key: []const u8,
    model: []const u8,
    wire: Wire,
};

pub fn run(a: std.mem.Allocator, io: std.Io, opts: Options) !Result {
    var s = try transport.Session.init(a, io, .{
        .api = opts.api,
        .url = opts.http_url,
        .key = opts.key,
        .headers = opts.headers,
        .user_agent = opts.user_agent,
        .mode = if (opts.wire == .ws) .ws else .sse,
        .policy = .{ .enabled = false, .max_attempts = 1 },
    });
    defer s.deinit();
    var ar = std.heap.ArenaAllocator.init(a);
    defer ar.deinit();
    var fence: transport.Fence = .{};
    const Race = union(enum) { request: anyerror!transport.Outcome, timeout: std.Io.Cancelable!void };
    var buf: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &buf);
    defer race.cancelDiscard();
    const request = try s.prepare(ar.allocator(), try s.budget(true, opts.model, null), .{
        .probe = true,
        .effort = opts.effort,
        .model = opts.model,
        .messages = &.{.{ .text = "Reply OK." }},
    });
    try race.concurrent(.request, transport.Session.attempt, .{ &s, request, fence.issue(), transport.Observer{} });
    try race.concurrent(.timeout, std.Io.sleep, .{ io, .fromSeconds(20), .awake });
    const res = switch (try race.await()) {
        .request => |r| try r,
        .timeout => |r| {
            try r;
            return error.ProbeTimedOut;
        },
    };
    return switch (res) {
        .complete => |v| .{ .completed = v.usage orelse return error.MissingUsage },
        .failed => |f| if (f.why.kind == .http) .{ .http_status = @fromBackingInt(@intCast(f.why.status)) } else error.ProbeFailed,
    };
}

test {
    _ = @import("transport_test.zig");
    _ = @import("semantics_test.zig");
    _ = @import("wire_test.zig");
}
