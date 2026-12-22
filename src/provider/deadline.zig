//! One I/O owner updates the deadline. One waiter cancels and joins it on expiry.
const std = @import("std");
const Io = std.Io;
const Deadline = @This();

io: Io,
idle_ms: u32,
wake: Io.Event = .unset,
until_ms: std.atomic.Value(i64) = .init(0),

pub fn beat(d: *Deadline) void {
    d.after(d.idle_ms);
}

pub fn after(d: *Deadline, ms: u32) void {
    const until_ms = Io.Clock.awake.now(d.io).toMilliseconds() + ms;
    // Extensions need no wakeup. A phase change can shorten the wait.
    if (d.until_ms.swap(until_ms, .acq_rel) > until_ms) d.wake.set(d.io);
}

pub fn finish(d: *Deadline) void {
    d.until_ms.store(0, .release);
    d.wake.set(d.io);
}

pub fn wait(d: *Deadline) !void {
    while (true) {
        d.wake.reset();
        const deadline = d.until_ms.load(.acquire);
        if (deadline == 0) return;
        const until: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(@as(i96, deadline) * std.time.ns_per_ms) };
        d.wake.waitTimeout(d.io, .{ .deadline = until }) catch |err| {
            if (err == error.Timeout and d.until_ms.load(.acquire) != deadline) continue;
            return err;
        };
    }
}
