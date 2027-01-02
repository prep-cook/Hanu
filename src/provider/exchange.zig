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
const Deadline = @import("deadline.zig");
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
    exchange: ?*Exchange = null,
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
        try ws.write(io, w, 1, body, if (t.exchange) |x| &x.deadline else null);
    }
};

pub const Observer = struct {
    ptr: ?*anyopaque = null,
    notify: ?*const fn (*anyopaque, common.Notice) void = null,

    fn emit(o: Observer, n: common.Notice) void {
        if (o.notify) |cb| cb(o.ptr.?, n);
    }
};

pub const Outcome = union(enum) {
    complete: common.Complete,
    failed: struct {
        why: seg.Failure,
        partial: m.ModelTurn,
        usage: common.FailedUsage = null,
        served_model: common.ServedModel = .{},
        system_fingerprint: common.SystemFingerprint = .{},
    },
};

pub const Stream = union(enum) { responses: codec.Stream, chat_completions: @import("chat.zig").Stream, messages: @import("messages.zig").Stream };

stream: Stream,
obs: Observer,
deadline: Deadline,
phase: seg.Phase = .opening,
result: ?Outcome = null,

pub fn fail(x: *Exchange, f: seg.Failure) void {
    // Preserve a decoded terminal response, not the receiver's teardown error.
    switch (x.stream) {
        inline else => |*stream| {
            if (stream.finished and x.result != null) return;
            var why = f;
            const interrupted = x.phase == .sent and !stream.finished and f.kind != .http;
            why.partial = interrupted or stream.seen;
            x.result = .{ .failed = .{
                .why = why,
                .partial = stream.partial(),
                .usage = if (interrupted) null else stream.latest_usage,
                .served_model = stream.served_model,
                .system_fingerprint = stream.system_fingerprint,
            } };
        },
    }
}

/// Explain and count an idle timeout after a full send.
pub fn idled(x: *const Exchange, err: anyerror, f: seg.Failure, earlier: u8) seg.Failure {
    // The wait for the reason of a definitive rejection is not the idle timeout.
    if (err != error.Timeout or x.phase != .sent or (f.kind == .http and seg.definitive(f.status))) return f;
    var why = f;
    why.timeouts = earlier + 1;
    if (f.excerpt.len == 0) {
        var buf: [32]u8 = undefined;
        why.excerpt = .fromText(std.fmt.bufPrint(&buf, "no data for {d} s", .{x.deadline.idle_ms / 1000}) catch unreachable, .{});
    }
    return why;
}

pub fn uploading(x: *Exchange) void {
    x.phase = .upload;
    x.deadline.beat();
}

/// Flush completed locally. The peer may have received only part of the request.
pub fn sent(x: *Exchange, t: Ticket) void {
    x.phase = .sent;
    if (t.sent) |flag| flag.store(true, .release);
    x.deadline.advance();
}

pub fn feedResponses(x: *Exchange, raw: []const u8) !void {
    x.apply(try x.stream.responses.feed(raw));
}

pub fn feedSse(x: *Exchange, frame: sse.Frame) !void {
    switch (x.stream) {
        .responses => try x.feedResponses(codec.sseData(frame) catch return x.fail(.{ .kind = .drop })),
        .messages => |*stream| x.apply(try stream.feed(frame)),
        .chat_completions => |*stream| {
            x.apply(try stream.feed(frame));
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

fn apply(x: *Exchange, update: common.Update) void {
    switch (update) {
        .ignored => return,
        .none => return x.deadline.beat(),
        .content => {},
        .notice => |n| {
            x.obs.emit(n);
            switch (n) {
                .text, .reasoning => |bytes| if (bytes.len == 0) return x.deadline.beat(),
                .ready => {},
            }
        },
        .completed => |v| x.result = .{ .complete = v },
        .failed => |c| {
            const retry_after = if (c.retry_after) |raw|
                http.retryAfter(raw, @divFloor(Io.Clock.real.now(x.deadline.io).toMilliseconds(), 1000), std.math.maxInt(u32))
            else
                null;
            x.fail(.{ .kind = if (c.incomplete) .incomplete else .remote, .code = c.code, .status = c.status, .retry_after = retry_after, .excerpt = c.excerpt });
        },
    }
    x.deadline.advance();
}

pub fn receiveSse(x: *Exchange, a: std.mem.Allocator, opened: *http.Opened) void {
    defer x.deadline.finish();
    var resp: std.http.Client.Response = .{ .request = &opened.req, .head = opened.head };
    var buf: [8192]u8 = undefined;
    const r = resp.reader(&buf);
    var frames: sse.Frames = .{ .heartbeat = &x.deadline, .limit = if (x.stream == .responses) common.responses_event_limit else common.event_limit };
    defer frames.deinit(a);
    while (x.result == null) {
        const frame = frames.next(a, r) catch |err| return x.fail(seg.readFailure(err, frames.limit));
        x.feedSse(frame) catch |err| x.fail(seg.protocolFailure("sse", err, frame.event orelse peekType(frame.data), x.secrets(), frames.limit));
    }
}
