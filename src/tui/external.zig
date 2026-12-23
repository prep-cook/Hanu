//! The draft in the person's own editor, which has the terminal until it ends.
//! Hanu holds no lock and paints nothing meanwhile, so a running turn goes on.

const std = @import("std");
const proto = @import("term_proto");
const rt = @import("hanu_runtime");
const term = @import("term.zig");
const Editor = @import("editor.zig").Editor;
const Io = std.Io;
const posix = std.posix;

const file = "draft.md";

pub const Job = struct {
    /// A private directory for `file` and what the editor leaves beside it.
    path: []const u8,
    dir: Io.Dir,
    /// What `file` held at the start.
    text: []const u8,
    /// The editor's process, which leads its own group.
    pid: posix.pid_t,
    waiter: ?Io.Future(void) = null,
    status: u32 = 0,
    ended: std.atomic.Value(bool) = .init(false),
};

pub fn External(comptime App: type) type {
    return struct {
        const Terminal = term.Terminal(App);

        pub fn open(s: *App) !void {
            start(s) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => try s.note(s.view.words().edit_failed),
            };
        }

        fn start(s: *App) !void {
            const env = s.engine.base;
            const text = try s.editor.expand(s.a) orelse try s.a.dupe(u8, s.editor.bytes.items);
            errdefer s.a.free(text);
            const id = try rt.inventory.newId(s.a, s.io);
            defer s.a.free(id);
            const tmp = env.get("TMPDIR") orelse "";
            const path = try s.a.print("{s}/hanu-{s}", .{ if (Io.Dir.path.isAbsolute(tmp)) tmp else "/tmp", id });
            errdefer s.a.free(path);
            try Io.Dir.createDirAbsolute(s.io, path, .fromMode(0o700));
            errdefer Io.Dir.cwd().deleteTree(s.io, path) catch {};
            const dir = try Io.Dir.openDirAbsolute(s.io, path, .{});
            errdefer dir.close(s.io);
            try dir.writeFile(s.io, .{ .sub_path = file, .data = text, .flags = .{ .permissions = .fromMode(0o600) } });
            const name = try s.a.print("{s}/" ++ file, .{path});
            defer s.a.free(name);
            const editor = for ([_][]const u8{ "VISUAL", "EDITOR" }) |key| {
                if (env.get(key)) |value| if (value.len != 0) break value;
            } else "$(command -v nano >/dev/null && echo nano || echo vi)";
            // The value may carry arguments, as Git allows.
            const command = try s.a.print("{s} \"$1\"", .{editor});
            defer s.a.free(command);

            // Not Hanu's own /dev/tty, which kqueue refuses on macOS. Hanu starts
            // the TUI only with a terminal on stdin and stdout.
            const tty_stderr = Io.File.stderr().isTty(s.io) catch false;
            Terminal.release(s);
            s.stale = true;
            const child = try std.process.spawn(s.io, .{
                .argv = &.{ "/bin/sh", "-c", command, "hanu", name },
                .environ_map = env,
                .stderr = if (tty_stderr) .inherit else .{ .file = .stdout() },
                .pgid = 0,
            });
            s.external = .{ .path = path, .dir = dir, .text = text, .pid = child.id.? };
            const job = &s.external.?;
            Terminal.give(s, job.pid);
            job.waiter = s.io.concurrent(wait, .{ s, job }) catch {
                posix.kill(-job.pid, .KILL) catch {};
                return wait(s, job);
            };
        }

        /// Reaps the editor. One that stopped, on its own or because it used the
        /// terminal before `give`, goes on: no shell is there to continue it.
        fn wait(s: *App, job: *Job) void {
            while (true) {
                var status: c_int = 0;
                switch (posix.errno(posix.system.waitpid(job.pid, &status, posix.W.UNTRACED))) {
                    .SUCCESS => {},
                    .INTR => continue,
                    else => break,
                }
                job.status = @bitCast(status);
                if (!posix.W.IFSTOPPED(job.status)) break;
                posix.kill(-job.pid, .CONT) catch {};
            }
            job.ended.store(true, .release);
            s.wake();
        }

        /// Once the editor has ended: its text becomes the draft, or a notice says why not.
        pub fn finish(s: *App) !void {
            const job = if (s.external) |*j| j else return;
            if (!job.ended.load(.acquire)) return;
            const exited = posix.W.IFEXITED(job.status);
            defer close(s);
            const words = s.view.words();
            if (!exited or posix.W.EXITSTATUS(job.status) != 0) return s.note(words.edit_failed);
            var arena = std.heap.ArenaAllocator.init(s.a);
            defer arena.deinit();
            const text = read(arena.allocator(), s.io, job) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                error.StreamTooLong => return s.note(words.edit_limit),
                else => return s.note(words.edit_unreadable),
            };
            if (std.mem.eql(u8, text, job.text)) return;
            if (!try s.editor.rewrite(s.a, try proto.printable(arena.allocator(), text))) return s.note(words.edit_limit);
            s.view.ui.slash.dismiss(s.editor.bytes.items);
        }

        fn read(a: std.mem.Allocator, io: Io, job: *const Job) ![]const u8 {
            // The editor may have put anything there: no link, and no wait for a FIFO.
            const fd = try posix.openat(job.dir.handle, file, .{
                .ACCMODE = .RDONLY,
                .NOFOLLOW = true,
                .NONBLOCK = true,
                .CLOEXEC = true,
                .NOCTTY = true,
            }, 0);
            const f: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
            defer f.close(io);
            const stat = try f.stat(io);
            if (stat.kind != .file) return error.NotRegular;
            if (stat.size > Editor.limit) return error.StreamTooLong;
            const buf = try a.alloc(u8, @intCast(stat.size));
            const text = buf[0..try f.readPositionalAll(io, buf, 0)];
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            return if (std.mem.endsWith(u8, job.text, "\n")) text else std.mem.cutSuffix(u8, text, "\n") orelse text;
        }

        /// At exit: end the editor with all of its group, then take the terminal back.
        pub fn stop(s: *App) void {
            const job = if (s.external) |*j| j else return;
            posix.kill(-job.pid, .TERM) catch {};
            for (0..100) |_| {
                posix.kill(-job.pid, @fromBackingInt(0)) catch break;
                s.io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            posix.kill(-job.pid, .KILL) catch {};
            close(s);
        }

        fn close(s: *App) void {
            const job = &s.external.?;
            if (job.waiter) |*w| w.await(s.io);
            Terminal.reclaim(s);
            job.dir.close(s.io);
            Io.Dir.cwd().deleteTree(s.io, job.path) catch |err| std.log.warn("cannot remove {s}: {t}", .{ job.path, err });
            s.a.free(job.path);
            s.a.free(job.text);
            s.external = null;
        }
    };
}
