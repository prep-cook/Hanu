//! Commands the user runs with `!`. Results wait in memory for the next human
//! message; only the commit that carries them records them.

const std = @import("std");
const m = @import("hanu_model");
const exec = @import("hanu_exec");

pub fn Shell(comptime Runtime: type) type {
    return struct {
        const Controls = @import("controls.zig").Controls(Runtime);
        const Files = @import("files.zig").Files(Runtime);
        const Turn = @import("turn.zig").Turn(Runtime);
        const Job = @import("handover.zig").Job(Runtime);

        pub const Unsent = struct {
            pub const limit = 32;

            mem: std.heap.ArenaAllocator,
            results: std.ArrayList(m.ToolExec) = .empty,
            /// Never reused, so no two archives share a name.
            count: usize = 0,

            pub fn clear(u: *Unsent) void {
                u.results = .empty;
                _ = u.mem.reset(.free_all);
            }
        };

        /// Owner only, between turns.
        pub fn checkShell(r: *const Runtime) !void {
            if (!r.session.usable) return error.ReopenRequired;
            if (r.session.unknown()) return error.EffectsUnknown;
            if (r.unsent.results.items.len == Unsent.limit) return error.UnsentFull;
        }

        /// Run one command from the committed directory and environment. Neither
        /// changes: the next model call starts where the last one ended.
        pub fn runShell(r: *Runtime, command: []const u8) !void {
            try checkShell(r);
            try Files.retireFiles(r); // the last turn's files exclude this command's
            r.stop.store(false, .release);
            try r.set(.{ .working = .{} });
            const ran = execute(r, command);
            if (Controls.takeTarget(r)) |nav| try Controls.reconcileTo(r, nav, null) else if (r.session.usable) try r.set(.idle);
            return ran;
        }

        fn execute(r: *Runtime, command: []const u8) !void {
            var ar = std.heap.ArenaAllocator.init(r.gpa);
            defer ar.deinit();
            const a = r.unsent.mem.allocator();
            try r.unsent.results.ensureUnusedCapacity(a, 1);
            const shell = (try r.session.snapshot(ar.allocator())).shell;
            r.unsent.count += 1;
            const epoch = r.session.meta.epoch;
            const call: m.Call = .{
                .call_id = try a.print("user-{d}-{d}", .{ @backingInt(epoch), r.unsent.count }),
                .args = .{ .command = try a.dupe(u8, command), .timeout_s = 86400 },
            };
            const log = try Turn.Artifact.create(r, a, epoch, call.call_id);
            defer log.file.close(r.io);
            const key: @import("queue.zig").Key = .{ .epoch = r.epoch, .attempt = r.fence.issue().generation };
            const job = try Job.create(r, .{ .key = key, .ordinal = 1 }, call, shell, log.file, log.path, &.{}, null);
            defer job.destroy();
            try r.report(.{ .user_command = call });
            try r.report(.{ .tool_started = call.call_id });
            job.authorized.set(r.io);
            var f = try r.io.concurrent(Job.run, .{job});
            const waited = Turn.wait(r, key, .exec, &f);
            const cwd = try a.dupe(u8, shell.cwd);
            var result = job.result(a, call, cwd, log.path) catch |err| try Turn.launchFailure(a, call, cwd, err);
            result.next_shell = null;
            // Keep it before anything else can fail.
            r.unsent.results.appendAssumeCapacity(result);
            if (result.spill_path == null) try r.session.dir.deleteFile(r.io, log.name);
            try r.report(Runtime.Report.tool(result, result.head_tail_output));
            _ = try waited;
        }
    };
}
