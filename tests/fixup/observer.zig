//! Test executable: exercise the normal Runtime/Observer API against an isolated wire peer.

const std = @import("std");
const R = @import("hanu_runtime");

const Obs = struct {
    fail_cwd: bool = false,

    fn receive(ptr: *anyopaque, e: R.Report) !void {
        const o: *Obs = @ptrCast(@alignCast(ptr));
        if (e == .cwd and o.fail_cwd) {
            o.fail_cwd = false;
            return error.ObserverRejected;
        }
        if (e == .tool_started and std.mem.eql(u8, e.tool_started, "second")) return error.ObserverRejected;
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const dir = std.Io.Dir.cwd();
    const cwd = try dir.realPathFileAlloc(init.io, ".", a);
    const opts: R.Options = .{
        .link = .{
            .url = args[2],
            .key = "fixture-only",
            .mode = .ws,
        },
        .session_id = "observed",
        .model = "fixture",
    };
    var obs: Obs = .{};
    {
        var r = try R.init(init.gpa, init.io, dir, init.environ_map, cwd, opts, false, .{ .ptr = &obs, .receive = Obs.receive });
        defer r.deinit();
        if (std.mem.eql(u8, args[1], "rewind")) {
            try r.run(.human, "ONE");
            const head = r.session.meta.head;
            try r.run(.human, "TWO");
            try r.post(.{ .steer = "discarded steering" });
            try r.post(.{ .rewind = head });
            obs.fail_cwd = true;
            try std.testing.expectError(error.ObserverRejected, r.drainCommands());
            try r.run(.human, "THREE"); // do not mask a reset regression by recreating the runtime
            try std.testing.expectEqual(@as(u64, 2), r.budget.usage.turn);
            return;
        }
        try std.testing.expectError(error.ObserverRejected, r.run(.human, "BATCH"));
        try std.testing.expect(r.session.usable and !r.session.active and r.session.meta.intents.len == 0);
    }
    var resumed = try R.init(init.gpa, init.io, dir, init.environ_map, cwd, opts, true, .{});
    defer resumed.deinit();
    try resumed.run(.human, "NEXT");
}
