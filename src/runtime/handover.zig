//! Only the owner can transfer a live Bash future. The worker lends its sink
//! between reads and waits for publication without taking the mailbox lock.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const A = std.mem.Allocator;
const m = @import("hanu_model");
const exec = @import("hanu_exec");
const Store = @import("hanu_store");
const Mail = @import("queue.zig");
const bg = @import("background.zig");

fn entries(a: A, src: []const m.EnvEntry) ![]const m.EnvEntry {
    const copy = try a.dupe(m.EnvEntry, src);
    for (copy) |*entry| {
        entry.key = try a.dupe(u8, entry.key);
        if (entry.value) |v| entry.value = try a.dupe(u8, v);
    }
    return copy;
}

pub fn Job(comptime Runtime: type) type {
    return struct {
        const Self = @This();
        const Tasks = @import("tasks.zig").Tasks(Runtime);
        r: *Runtime,
        mem: *std.heap.ArenaAllocator,
        token: Mail.MoveToken,
        start_ms: i64 = 0,
        call: m.Call,
        shell: m.ShellSnapshot,
        file: Io.File,
        writer: Io.File.Writer,
        opts: exec.Options,
        transfer: exec.Transfer,
        authorized: Io.Event = .unset,
        slot: ?*bg.Slot = null,
        out: anyerror!m.ToolExec = error.NotStarted,
        started: bool = false,
        private: ?Store.CallFiles = null,

        pub fn create(r: *Runtime, token: Mail.MoveToken, call: m.Call, shell: m.ShellSnapshot, file: Io.File, dest: []const u8, env: []const m.EnvEntry, private: ?Store.CallFiles) !*Self {
            const mem = try r.gpa.create(std.heap.ArenaAllocator);
            errdefer r.gpa.destroy(mem);
            mem.* = .init(r.gpa);
            errdefer mem.deinit();
            const a = mem.allocator();
            const j = try a.create(Self);
            const id = try a.dupe(u8, call.call_id);
            j.* = .{
                .r = r,
                .mem = mem,
                .token = token,
                .file = file,
                .writer = file.writerStreaming(r.io, &.{}),
                .call = .{
                    .call_id = id,
                    .args = .{
                        .command = try a.dupe(u8, call.args.command),
                        .timeout_s = call.args.timeout_s,
                        .cwd = if (call.args.cwd) |v| try a.dupe(u8, v) else null,
                        .description = if (call.args.description) |v| try a.dupe(u8, v) else null,
                    },
                },
                .shell = .{ .cwd = try a.dupe(u8, shell.cwd), .env_delta = try entries(a, shell.env_delta) },
                .transfer = .{ .ptr = j, .spawned = spawned },
                .opts = .{
                    .spawned = &j.started,
                    .scratch = r.session.dir,
                    .host_env = try entries(a, env),
                    .private_env = r.opts.private_env,
                    .worker_env = r.opts.worker_env,
                    .self_exe = r.opts.self_exe,
                    .archive_max = r.opts.background.archive_max,
                    .spill = &j.writer.interface,
                    .spill_path = try a.dupe(u8, dest),
                    .call_id = id,
                    .cancel = &r.stop,
                    .activity = &r.activity,
                },
            };
            if (private) |files| {
                if (builtin.is_test) j.transfer.spawning = spawning;
                j.private = files;
                j.private.?.draft = try a.dupe(u8, files.draft);
                j.private.?.context = try a.dupe(u8, files.context);
                j.private.?.todo = try a.dupe(u8, files.todo);
                j.opts.transfer = &j.transfer;
            }
            if (r.observer.receive != null) j.opts.preview = .{ .ptr = j, .update = preview };
            return j;
        }

        pub fn destroy(j: *Self) void {
            const mem = j.mem;
            const a = j.r.gpa;
            mem.deinit();
            a.destroy(mem);
        }

        fn spawning(ptr: *anyopaque) !void {
            const j: *Self = @ptrCast(@alignCast(ptr));
            if (j.r.move_probe) |probe| try probe(j.r.observer.ptr.?, .spawning, j.token, null);
        }

        fn spawned(ptr: *anyopaque, ms: i64) void {
            const j: *Self = @ptrCast(@alignCast(ptr));
            j.start_ms = ms;
            j.r.queue.post(j.r.io, j.r.gpa, .{ .key = j.token.key, .data = .{ .spawned = .{ .token = j.token, .start_ms = ms } } }) catch unreachable;
        }

        fn preview(ptr: *anyopaque, parts: [2][]const u8, total: u64) void {
            const j: *Self = @ptrCast(@alignCast(ptr));
            j.r.queue.output(j.r.io, j.r.gpa, j.token.key, j.call.call_id, parts, total);
        }

        fn execute(j: *Self) !m.ToolExec {
            const r = j.r;
            {
                r.queue.mutex.lockUncancelable(r.io);
                defer r.queue.mutex.unlock(r.io);
                if (r.exiting.load(.acquire)) return error.Canceled;
                r.command_count += 1;
            }
            defer {
                r.queue.mutex.lockUncancelable(r.io);
                r.command_count -= 1;
                r.queue.mutex.unlock(r.io);
            }
            return exec.run(j.mem.allocator(), r.io, r.base, j.shell, j.call.args, j.opts);
        }

        pub fn run(j: *Self) void {
            const r = j.r;
            j.authorized.wait(r.io) catch return;
            j.out = j.execute();
            if (j.slot) |s| {
                j.private.?.close();
                s.finish(j.file, j.out);
                s.bg.archive.retire();
                if (r.queue.complete(r.io, s.token)) {
                    if (r.observer.notifyIdle) |wake| wake(r.observer.ptr.?);
                }
            } else {
                // Exit, spawn failure or an expired deadline may beat the pause.
                j.transfer.paused.set(r.io);
                r.queue.post(r.io, r.gpa, .{ .key = j.token.key, .data = .{ .ended = .exec } }) catch unreachable;
            }
        }

        /// Ordinary results outlive this job but not the batch.
        pub fn result(j: *Self, a: A, call: m.Call, cwd: []const u8, dest: []const u8) !m.ToolExec {
            var tool = try j.out;
            tool.call_id = call.call_id;
            tool.command = call.args.command;
            tool.description = call.args.description;
            tool.effective_cwd = cwd;
            tool.head_tail_output = try a.dupe(u8, tool.head_tail_output);
            if (tool.spill_path != null) tool.spill_path = dest;
            if (tool.next_shell) |*next| {
                next.cwd = try a.dupe(u8, next.cwd);
                next.env_delta = try entries(a, next.env_delta);
            }
            return tool;
        }

        pub const Request = struct {
            job: *Self,
            batch: *Runtime.Batch,
            a: A,
            cwd: []const u8,
            receipt: ?m.ToolExec = null,
        };

        fn live(r: *Runtime, b: exec.Boundary) !bool {
            r.queue.mutex.lockUncancelable(r.io);
            defer r.queue.mutex.unlock(r.io);
            return !r.queue.stoppingLocked() and !r.stop.load(.acquire) and !r.exiting.load(.acquire) and Io.Clock.awake.now(r.io).toMilliseconds() < b.deadline and !try b.exited();
        }

        pub fn move(req: *Request, f: *Io.Future(void)) !void {
            const j = req.job;
            const r = j.r;
            const a = req.a;
            const batch = req.batch;
            const call = batch.planned[j.token.ordinal - 1];
            const id = try (m.task.Id{ .epoch = @backingInt(batch.guard.epoch), .call = j.token.ordinal, .op = m.task.handover_op }).text(a);
            try r.queue.reserve(r.io, r.gpa, 1);
            const i = try r.slots.adopt(&r.session, id, call.args, batch.shell, req.cwd);
            defer if (req.receipt == null) {
                r.slots.release(i, false);
                r.slots.compact();
            };
            const slot = r.slots.get(i).?;
            const x = &j.transfer;
            x.requested.store(true, .release);
            x.paused.waitUncancelable(r.io);
            const b = x.boundary orelse return;
            defer {
                if (req.receipt == null) {
                    // Cancellation during failed publication still belongs to Bash.
                    r.queue.mutex.lockUncancelable(r.io);
                    if (r.queue.stoppingLocked() or !r.session.usable) r.stop.store(true, .release);
                    r.queue.mutex.unlock(r.io);
                }
                x.release.set(r.io);
            }
            const text = try b.sink.headTail(a);
            var buf: [128]u8 = undefined;
            const marker = try m.BashHandover.marker(&buf, id);
            const output = try a.print("{s}{s}{s}", .{ text, if (text.len == 0 or text[text.len - 1] == '\n') "" else "\n", marker });
            const tool: m.ToolExec = .{
                .call_id = call.call_id,
                .command = call.args.command,
                .description = call.args.description,
                .effective_cwd = req.cwd,
                .head_tail_output = output,
                .total_bytes = b.sink.total,
                .duration_ms = @intCast(@max(0, Io.Clock.awake.now(r.io).toMilliseconds() - j.start_ms)),
                .task_id = id,
            };
            if (builtin.is_test) if (r.move_probe) |probe| try probe(r.observer.ptr.?, .claiming, j.token, b);
            if (!try live(r, b)) return;
            if (builtin.is_test) if (r.move_probe) |probe| try probe(r.observer.ptr.?, .claimed, j.token, b);
            try r.session.handover(&batch.guard, tool, call.args.timeout_s, i);
            // From here through release nothing can fail. Only the slot may join.
            Tasks.claim(r, i, slot, batch.guard.pre_head);
            slot.phase = .running;
            slot.start_ms = j.start_ms;
            slot.future = f.*;
            slot.adopted = j.mem;
            slot.bg.spawned = true;
            slot.monitor.changed = &r.archive_version;
            slot.bg.archive = .{ .policy = r.opts.background, .shared = &r.live_saved, .monitor = &slot.monitor };
            r.queue.expect(r.io, slot.token);
            r.queue.started(r.io, slot.token);
            j.seed(slot, b.sink);
            j.slot = slot;
            x.destination = .{ .bg = &slot.bg, .stop = &slot.stop };
            req.receipt = tool;
        }

        fn seed(j: *Self, s: *bg.Slot, sink: *exec.Sink) void {
            const a = &s.bg.archive;
            defer a.publish(s.io);
            a.begin();
            sink.finish(&j.writer.interface);
            if (sink.write_failed) {
                a.progress.observed_bytes = sink.total;
                return a.fail(.write);
            }
            Store.adoptArchive(s.io, s.scratch, j.file, j.opts.spill_path, s.id, sink.saved) catch {
                a.progress.observed_bytes = sink.total;
                return a.fail(.identity);
            };
            a.seed(s.io, sink, j.file, &j.writer.interface);
        }
    };
}
