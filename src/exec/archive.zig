//! One reader and writer per task. Only reservations and retained bytes cross tasks.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const task = @import("hanu_model").task;
const Atomic = std.atomic.Value;
const Archive = @This();

pub const buffer_size = 16 * 1024;
pub const Budget = Atomic(u64);

/// A short, copy-only lock: neither process supervision nor disk I/O holds it.
pub const Monitor = struct {
    mutex: Io.Mutex = .init,
    // EOF can publish a measured zero even while the process is running.
    progress: ?task.Progress = null,
    changed: *Atomic(u64),

    pub fn snapshot(m: *Monitor, io: Io) ?task.Progress {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        return m.progress;
    }
};

policy: task.Policy = .{},
shared: ?*Budget = null,
monitor: ?*Monitor = null,
progress: task.Progress = .{},
// A zero-space decision is irreversible, but EOF alone is not a cut.
discard: ?task.Cut = null,
done: Atomic(bool) = .init(false),
stop: Atomic(bool) = .init(false),
max_read: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},

pub fn publish(a: *Archive, io: Io) void {
    const m = a.monitor orelse return;
    m.mutex.lockUncancelable(io);
    m.progress = a.progress;
    m.mutex.unlock(io);
    _ = m.changed.fetchAdd(1, .release);
}

pub fn fail(a: *Archive, err: task.ArchiveError) void {
    a.progress.log_incomplete = true;
    if (a.progress.archive_error == null or err == .identity or err == .size) a.progress.archive_error = err;
}

pub fn begin(a: *Archive) void {
    if (a.shared) |total| if (total.load(.monotonic) >= a.policy.archive_total) {
        a.discard = .archive_total;
    };
}

fn reserve(a: *Archive) usize {
    return @intCast(a.reserveBytes(buffer_size));
}

fn reserveBytes(a: *Archive, bytes: u64) u64 {
    if (a.progress.archive_error != null or a.discard != null) return 0;
    const wanted = @min(bytes, a.policy.archive_max - a.progress.saved_bytes);
    if (wanted == 0) {
        a.discard = .archive_max;
        return 0;
    }
    const total = a.shared orelse return wanted;
    var used = total.load(.monotonic);
    while (used < a.policy.archive_total) {
        const n = @min(wanted, a.policy.archive_total - used);
        used = total.cmpxchgWeak(used, used + n, .monotonic, .monotonic) orelse return n;
    }
    a.discard = .archive_total;
    return 0;
}

fn refund(a: *Archive, bytes: u64) void {
    if (bytes != 0) if (a.shared) |total| {
        const old = total.fetchSub(bytes, .monotonic);
        std.debug.assert(old >= bytes);
    };
}

/// Called by the owner after join, including rollback. No journal operation owns a charge.
pub fn retire(a: *Archive) void {
    a.refund(a.progress.saved_bytes);
    a.shared = null;
}

fn accept(a: *Archive, w: *Io.Writer, bytes: []const u8) void {
    a.progress.observed_bytes += bytes.len;
    if (a.progress.archive_error != null) return;
    if (a.discard) |reason| {
        a.progress.cut = reason;
        a.progress.cut_offset = a.progress.saved_bytes;
        a.progress.log_incomplete = true;
        return;
    }
    // Production writers are unbuffered. Preserve every successful short write
    // even when the next write fails (e.g. ENOSPC).
    var rest = bytes;
    while (rest.len != 0) {
        const n = w.write(rest) catch return a.fail(.write);
        if (n == 0) return a.fail(.write);
        a.progress.saved_bytes += n;
        rest = rest[n..];
    }
}

/// The writer is paused at N. A spill already holds the prefix up to archive_max;
/// otherwise only the bounded raw sink spans need writing. Never replay the preview.
pub fn seed(a: *Archive, io: Io, sink: *const @import("sink.zig"), file: Io.File, w: *Io.Writer) void {
    const n = sink.total;
    if (n == 0) return;
    const keep = a.reserveBytes(n);
    defer a.refund(keep - a.progress.saved_bytes);
    defer a.progress.observed_bytes = n;
    if (sink.spilled) {
        if (keep < sink.saved) file.setLength(io, keep) catch return a.fail(.write);
        a.progress.saved_bytes = keep;
    } else {
        for (sink.rawPrefix()) |part| {
            const len = @min(part.len, keep - a.progress.saved_bytes);
            if (len != 0) a.accept(w, part[0..len]);
            if (a.progress.archive_error != null) return;
        }
    }
    if (keep < n) {
        a.discard = if (keep == a.policy.archive_max) .archive_max else .archive_total;
        a.progress.cut = a.discard;
        a.progress.cut_offset = keep;
        a.progress.log_incomplete = true;
    }
}

fn read(a: *Archive, fd: posix.fd_t, w: *Io.Writer, buf: *[buffer_size]u8) !bool {
    const reserved = a.reserve();
    const before = a.progress.saved_bytes;
    defer a.refund(reserved - (a.progress.saved_bytes - before));
    const len = if (reserved == 0) buf.len else reserved;
    if (@import("builtin").is_test) a.max_read = @max(a.max_read, len);
    const n = posix.read(fd, buf[0..len]) catch |err| switch (err) {
        error.WouldBlock => return true,
        else => return err,
    };
    if (n == 0) return false;
    a.accept(w, buf[0..n]);
    return true;
}

pub fn drain(a: *Archive, io: Io, fd: posix.fd_t, w: *Io.Writer, wake: *Io.Event) void {
    defer {
        w.flush() catch a.fail(.flush);
        a.publish(io);
        a.done.store(true, .release);
        wake.set(io);
    }
    var buf: [buffer_size]u8 = undefined;
    var polls = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN }};
    while (!a.stop.load(.acquire)) {
        // No reservation while quiet. This timeout only bounds cleanup of
        // an escaped pipe holder. The supervisor wakes separately for controls.
        const ready = posix.poll(&polls, 250) catch return a.fail(.read);
        if (ready == 0) continue;
        if (!(a.read(fd, w, &buf) catch return a.fail(.read))) return;
        a.publish(io);
        wake.set(io);
    }
    a.fail(.drain);
}

test "S3 exhausted reservation is not a wait queue or a temporary cut" {
    const t = std.testing;
    var total = Budget.init(0);
    var first: Archive = .{ .policy = .{ .archive_total = 9 }, .shared = &total };
    var second = first;
    try t.expectEqual(9, first.reserve());
    second.begin();
    first.refund(9);
    try t.expectEqual(0, second.reserve());
    try t.expect(!second.progress.log_incomplete);
    var w: Io.Writer = .failing;
    second.accept(&w, "x");
    try t.expectEqual(.archive_total, second.progress.cut.?);
    try t.expectEqual(0, second.progress.cut_offset.?);
    try t.expectEqual(1, second.progress.observed_bytes);
    try t.expect(second.progress.archive_error == null);
}

test "handover prefix cut charges saved bytes once; write failure refunds the rest" {
    const t = std.testing;
    const Sink = @import("sink.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "spill", .{});
    defer file.close(t.io);
    var total = Budget.init(1);
    var sink: Sink = .{};
    var failed: Io.Writer = .failing;
    @memcpy(sink.writable()[0..5], "hello");
    sink.advance(&failed, 5);
    var bad: Archive = .{ .shared = &total };
    bad.seed(t.io, &sink, file, &failed);
    try t.expectEqual(.write, bad.progress.archive_error.?);
    try t.expectEqual(5, bad.progress.observed_bytes);
    try t.expectEqual(1, total.load(.acquire));
    for ([_]bool{ false, true }) |spilled| {
        var ok: Archive = .{ .shared = &total, .policy = .{ .archive_max = 3, .archive_total = 10 } };
        sink.spilled = spilled;
        if (spilled) {
            try file.writePositionalAll(t.io, "hello", 0);
            sink.saved = 5;
        }
        var writer = file.writerStreaming(t.io, &.{});
        ok.seed(t.io, &sink, file, &writer.interface);
        try t.expectEqual(.archive_max, ok.progress.cut.?);
        try t.expectEqual(3, ok.progress.cut_offset.?);
        try t.expectEqual(3, try file.length(t.io));
        try t.expectEqual(4, total.load(.acquire));
        ok.retire();
        try t.expectEqual(1, total.load(.acquire));
    }
}
