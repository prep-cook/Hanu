//! One attempt: fence, stream progress, terminal result and receiver lifetime.
const std = @import("std");
const m = @import("hanu_model");
const Io = std.Io;
const http = @import("http.zig");
const common = @import("common.zig");
const seg = @import("segment.zig");
const ws = @import("wire_ws.zig");
const sse = @import("wire_sse.zig");
const codec = @import("codec.zig");
const Exchange = @This();

pub const Fence = struct {
    serial: std.atomic.Value(u64) = .init(0),

    pub fn invalidate(f: *Fence) void {
        _ = f.serial.fetchAdd(1, .acq_rel);
    }

    pub fn issue(f: *Fence) Ticket {
        return .{ .source = f, .generation = f.serial.fetchAdd(1, .acq_rel) + 1 };
    }
};

pub const Ticket = struct {
    source: *Fence,
    generation: u64,
    sent: ?*std.atomic.Value(bool) = null,

    pub fn check(t: Ticket) !void {
        if (t.source.serial.load(.acquire) != t.generation) return error.Canceled;
    }

    pub fn wait(t: Ticket, io: Io, ms: u32) !Ticket {
        try io.sleep(.fromMilliseconds(ms), .awake);
        return t;
    }

    pub fn create(t: Ticket, io: Io, w: *Io.Writer, body: []const u8) !void {
        try t.check();
        try ws.write(io, w, 1, body);
    }
};

pub const Observer = struct {
    ptr: ?*anyopaque = null,
    notify: ?*const fn (*anyopaque, common.Notice) void = null,

    fn emit(o: Observer, n: common.Notice) void {
        if (o.notify) |cb| cb(o.ptr.?, n);
    }
};

pub const Outcome = union(enum) { complete: common.Complete, failed: struct { why: seg.Failure, partial: m.ModelTurn, usage: common.FailedUsage = null } };

pub const Stream = union(enum) { responses: codec.Stream, chat_completions: @import("chat.zig").Stream, messages: @import("messages.zig").Stream };

stream: Stream,
obs: Observer,
done: Io.Event = .unset,
idle_timeout_ms: u32,
deadline_ms: std.atomic.Value(i64) = .init(0),
result: ?Outcome = null,

pub fn fail(x: *Exchange, f: seg.Failure) void {
    // Preserve a decoded terminal response, not the receiver's teardown error.
    switch (x.stream) {
        inline else => |*stream| {
            if (stream.finished and x.result != null) return;
            var why = f;
            why.partial = stream.seen;
            x.result = .{ .failed = .{ .why = why, .partial = stream.partial(), .usage = stream.latest_usage } };
        },
    }
}

pub fn advance(x: *Exchange, io: Io) void {
    x.deadline_ms.store(Io.Clock.awake.now(io).toMilliseconds() + x.idle_timeout_ms, .release);
}

// Only the receiver advances the deadline. No wakeup per delta: on expiry
// the owner rechecks progress, even if the receiver is blocked mid-frame.
pub fn wait(x: *Exchange, io: Io) !void {
    while (!x.done.isSet()) {
        const deadline = x.deadline_ms.load(.acquire);
        const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(@as(i96, deadline) * std.time.ns_per_ms) };
        x.done.waitTimeout(io, .{ .deadline = until }) catch |err| {
            if (err == error.Timeout and x.deadline_ms.load(.acquire) > deadline) continue;
            return err;
        };
    }
}

pub fn feedResponses(x: *Exchange, io: Io, raw: []const u8) !void {
    x.apply(io, try x.stream.responses.feed(raw));
}

pub fn feedSse(x: *Exchange, io: Io, frame: sse.Frame) !void {
    switch (x.stream) {
        .responses => try x.feedResponses(io, codec.sseData(frame) catch return x.fail(.{ .kind = .drop })),
        .messages => |*stream| x.apply(io, try stream.feed(frame)),
        .chat_completions => |*stream| {
            x.apply(io, try stream.feed(frame));
            while (stream.nextReady()) |notice| x.obs.emit(notice);
        },
    }
}

pub fn secrets(x: *const Exchange) common.Secrets {
    return switch (x.stream) {
        inline else => |stream| stream.secrets,
    };
}

pub fn peekType(raw: []const u8) ?[]const u8 {
    // Best-effort diagnostic tag only; caller redacts and escapes via Excerpt.fromText.
    const needle = "\"type\"";
    const key = std.mem.find(u8, raw, needle) orelse return null;
    var rest = std.mem.trimStart(u8, raw[key + needle.len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != ':') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    if (rest.len < 2 or rest[0] != '"') return null;
    rest = rest[1..];
    const end = std.mem.findAny(u8, rest, "\"\\") orelse return null;
    if (rest[end] != '"' or end == 0) return null;
    return rest[0..@min(end, 48)];
}

fn apply(x: *Exchange, io: Io, update: common.Update) void {
    switch (update) {
        .ignored => return,
        .none => {},
        .notice => |n| x.obs.emit(n),
        .completed => |v| x.result = .{ .complete = v },
        .failed => |c| {
            const retry_after = if (c.retry_after) |raw|
                http.retryAfter(raw, @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000), 300_000)
            else
                null;
            x.fail(.{ .kind = if (c.incomplete) .incomplete else .remote, .code = c.code, .status = c.status, .retry_after = retry_after, .excerpt = c.excerpt });
        },
    }
    x.advance(io);
}

pub fn receiveSse(x: *Exchange, io: Io, a: std.mem.Allocator, opened: *http.Opened) void {
    defer x.done.set(io);
    var resp: std.http.Client.Response = .{ .request = &opened.req, .head = opened.head };
    var buf: [8192]u8 = undefined;
    const r = resp.reader(&buf);
    var frames: sse.Frames = .{};
    defer frames.deinit(a);
    while (x.result == null) {
        const frame = frames.next(a, r) catch |err| return x.fail(seg.classify(err, false));
        x.feedSse(io, frame) catch |err| x.fail(seg.protocolFailure("sse", err, frame.event orelse peekType(frame.data), x.secrets()));
    }
}
