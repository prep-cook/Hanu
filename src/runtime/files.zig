//! Owner-only plan access and asynchronous turn file capture.

const std = @import("std");
const m = @import("hanu_model");
const exec = @import("hanu_exec");
const Io = std.Io;
const A = std.mem.Allocator;

pub fn Files(comptime Runtime: type) type {
    return struct {
        /// The model's plan in the working directory, `$HANU_TODO_FILE`.
        pub const todo_file = "todo.md";

        /// Read the plan file into `buf`; empty when it is missing, a symlink, not a
        /// regular file or unreadable. A FIFO never blocks the read.
        pub fn readTodo(r: *Runtime, buf: []u8) []const u8 {
            const io = r.io;
            const dir = r.session.working;
            const fd = std.posix.openat(dir.handle, todo_file, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0) catch return "";
            const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
            defer file.close(io);
            const stat = file.stat(io) catch return "";
            if (stat.kind != .file) return "";
            return buf[0 .. file.readPositionalAll(io, buf, 0) catch return ""];
        }

        pub fn clearTodo(r: *Runtime) void {
            r.session.working.deleteFile(r.io, todo_file) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.log.warn("todo clear: {t}", .{err}),
            };
        }

        pub const TurnCapture = struct {
            // Only the owner touches these fields. A rejected turn can overlap the
            // previous worker's cleanup, but never uses its result or events.
            active: bool = false,
            rejected: bool = false,
            head: ?m.NodeId = null,
            worker: ?Io.Future(void) = null,

            ready: Io.Event = .unset,
            close: Io.Event = .unset,
            stop: Io.Event = .unset,

            fn endpoints(r: *Runtime, a: A) !m.TurnFiles {
                if (try Runtime.worktreeRoot(r.io, r.launch_path) == null) return error.NotWorktree;
                var d = try exec.TurnDiff.start(a, r.io, r.base, r.launch_path, .{ .stop = &r.capture.stop });
                defer d.deinit();
                r.capture.ready.set(r.io);
                try r.capture.close.wait(r.io);
                return d.finish();
            }

            pub fn run(r: *Runtime) void {
                var arena = std.heap.ArenaAllocator.init(r.gpa);
                const files = endpoints(r, arena.allocator()) catch |err| exec.TurnDiff.failure(err);
                // Even an early discovery failure belongs to the eventual published head.
                r.capture.ready.set(r.io);
                r.capture.close.waitUncancelable(r.io);
                r.queue.postFiles(r.io, .{ .arena = arena, .value = files });
                if (r.observer.notifyIdle) |notify| notify(r.observer.ptr.?);
            }
        };

        pub fn startFiles(r: *Runtime) void {
            if (!r.opts.record_files and r.observer.files == null) return;
            const c = &r.capture;
            if (c.active) return;
            c.active = true;
            if (c.worker != null) {
                c.rejected = true;
                return;
            }
            c.* = .{ .active = true };
            c.worker = r.io.concurrent(TurnCapture.run, .{r}) catch {
                c.rejected = true;
                return;
            };
        }

        pub fn checkBaseline(r: *Runtime) void {
            const c = &r.capture;
            if (!c.active or c.rejected or c.ready.isSet()) return;
            c.rejected = true;
            c.stop.set(r.io);
        }

        fn deliverFiles(r: *Runtime, value: m.TurnFiles) void {
            const head = r.capture.head orelse return;
            r.capture.head = null;
            var walk = r.published();
            while (walk.next() catch return) |node| {
                if (node.id == head) break;
            } else return;
            var files = value;
            files.head = head;
            if (r.opts.record_files) r.session.appendTurnFiles(files) catch |err| std.log.warn("turn files: {t}", .{err});
            if (r.observer.files) |notify| notify(r.observer.ptr.?, files);
        }

        /// The controller may call run more than once for one headless result.
        pub fn closeFiles(r: *Runtime) void {
            const c = &r.capture;
            if (!c.active) return;
            checkBaseline(r);
            c.active = false;
            if (c.head == null) c.stop.set(r.io);
            c.close.set(r.io);
            if (c.rejected) deliverFiles(r, exec.TurnDiff.failure(error.Canceled));
        }

        fn awaitFiles(r: *Runtime) void {
            if (r.capture.worker) |*job| {
                job.await(r.io);
                r.capture.worker = null;
            }
        }

        /// Never join a live probe. A mailbox receipt means all Git work is over.
        pub fn drainFiles(r: *Runtime) void {
            var result = r.queue.takeFiles(r.io) orelse return;
            defer result.arena.deinit();
            awaitFiles(r);
            if (!r.capture.active) deliverFiles(r, result.value);
        }

        pub fn retireFiles(r: *Runtime) void {
            r.drainFiles();
            const c = &r.capture;
            c.active = false;
            c.stop.set(r.io);
            c.close.set(r.io);
            deliverFiles(r, exec.TurnDiff.failure(error.Canceled));
        }

        /// Shutdown runs after output, while the observer and session are still alive.
        pub fn shutdownFiles(r: *Runtime) void {
            r.closeFiles();
            awaitFiles(r);
            r.drainFiles();
        }

        /// The file headers the journal keeps for `head`: the session reads back
        /// that one record. Hunks are never journaled; a changed line shows nothing.
        pub fn journalFiles(r: *const Runtime, a: A, head: m.NodeId) !?m.TurnFiles {
            const f = r.session.turnFiles(a, head) catch |err| {
                if (err == error.OutOfMemory) return err;
                return null;
            } orelse return null;
            const files = try a.alloc(m.TurnFiles.File, f.files.len);
            for (files, f.files) |*to, from| to.* = .{ .path = from.path, .status = from.status, .added = from.added, .deleted = from.deleted, .reason = from.reason };
            return .{ .head = f.head, .state = f.state, .reason = f.reason, .truncated = f.truncated, .files = files };
        }
    };
}
