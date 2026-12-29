//! Session names, summaries and lock-checked removal. Only a full listing invokes recovery checks.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const A = mem.Allocator;
const m = @import("hanu_model");
const fs = @import("files.zig");
const scan = @import("scan.zig");
const report = @import("report.zig");

pub fn Inventory(comptime verify: anytype) type {
    return struct {
        pub const each = scan.each;
        pub const eachIn = scan.eachIn;
        pub const validId = scan.validId;
        pub const Bad = scan.Bad;
        pub const Issue = enum {
            version,
            denied,
            damaged,
            checksum,

            pub fn text(issue: Issue) []const u8 {
                return switch (issue) {
                    .version => "written by another version",
                    .denied => "permission denied",
                    .damaged => "damaged",
                    // Older encoders hashed different bytes for the same nodes.
                    .checksum => "damaged or written by an older version",
                };
            }

            pub fn from(err: anyerror) ?Issue {
                return switch (err) {
                    error.IncompatibleSession, error.UnknownField => .version,
                    error.AccessDenied, error.PermissionDenied => .denied,
                    error.RecordHashMismatch => .checksum,
                    error.InvalidMeta, error.InvalidHead, error.InvalidBranch, error.InvalidIntent => .damaged,
                    error.InvalidNode, error.InvalidBatch, error.MissingSessionInit, error.EmptyBatch => .damaged,
                    error.InvalidBackground, error.InvalidTask, error.InvalidCall, error.UnmatchedOutput => .damaged,
                    error.OpenTurn, error.UnclosedCalls, error.InvalidParent, error.InvalidEdit => .damaged,
                    error.InvalidTurnFiles, error.InvalidTurnEnd, error.InvalidTurnHead, error.DuplicateTurnFiles, error.DuplicateTurnEnd => .damaged,
                    error.RecordTooLarge, error.UnexpectedToken, error.SyntaxError, error.UnexpectedEndOfInput => .damaged,
                    error.MissingField, error.DuplicateField, error.InvalidCharacter, error.InvalidEnumTag => .damaged,
                    error.FileNotFound, error.NotRegular, error.NotDir, error.SymLinkLoop => .damaged,
                    else => null,
                };
            }
        };
        pub const Salvage = scan.Salvage;
        pub const peek = scan.peek;
        pub const peekUpTo = scan.peekUpTo;
        pub const glance = scan.glance;
        pub const head_bytes = scan.head_bytes;
        pub const stream = scan.stream;
        pub const Reads = scan.Reads;
        pub const streamCounted = scan.streamCounted;
        pub const Command = report.Command;
        pub const Export = report.Export;
        pub const exportOf = report.exportOf;
        pub const RunFacts = report.RunFacts;
        pub const Handoff = report.Handoff;
        pub const handoffOf = report.handoffOf;
        pub const render = report.render;
        pub const writeHandoff = report.writeHandoff;
        pub const saveConversation = report.saveConversation;

        /// A session's optional display name, written once at creation beside the journal.
        pub const name_file = "name";
        pub const max_name = 64;

        pub fn read(a: A, io: Io, dir: Io.Dir) !Salvage {
            var sv = try peek(a, io, dir);
            sv.complete = if (verify(a, io, dir)) true else |err| if (err == error.OutOfMemory) return err else false;
            return sv;
        }

        pub fn readName(a: A, io: Io, dir: Io.Dir) !?[]const u8 {
            const r = fs.bounded(a, io, dir, name_file, max_name) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            };
            return r.bytes;
        }

        pub const name_rule = "1 to 64 bytes of printable text, no space at either end";

        /// Controls and format marks are never printable. Interior spaces are allowed.
        pub fn validName(name: []const u8) bool {
            if (name.len == 0 or name.len > max_name) return false;
            var it = (std.unicode.Utf8View.init(name) catch return false).iterator();
            var first = true;
            while (it.nextCodepoint()) |cp| {
                if (m.isControlOrLineBreak(cp) or invisible(cp)) return false;
                if ((first or it.i == name.len) and m.isSpaceSeparator(cp)) return false;
                first = false;
            }
            return true;
        }

        /// Format characters (Cf) that can reorder or hide text.
        fn invisible(cp: u21) bool {
            return switch (cp) {
                0xad, 0x600...0x605, 0x61c, 0x6dd, 0x70f, 0x890...0x891, 0x8e2, 0x180e => true,
                0x200b...0x200f, 0x202a...0x202e, 0x2060...0x2064, 0x2066...0x206f, 0xfeff, 0xfff9...0xfffb => true,
                0x110bd, 0x110cd, 0x13430...0x1343f, 0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0001, 0xe0020...0xe007f => true,
                else => false,
            };
        }

        pub fn writeName(io: Io, dir: Io.Dir, name: []const u8) !void {
            if (!validName(name)) return error.InvalidName;
            // A path-only descriptor cannot be synced; reopen it readable.
            const d = try dir.openDir(io, ".", .{ .iterate = true });
            defer d.close(io);
            try fs.atomic(io, d, name_file, name);
        }

        pub const Summary = struct {
            id: []const u8,
            name: ?[]const u8,
            last_activity_ms: ?i64,
            role: ?m.Role,
            model: ?[]const u8,
            first_message: ?[]const u8,
            status: ?[]const u8,
            launch_path: ?[]const u8,
            git_branch: ?[]const u8,
            git_worktree: ?[]const u8,
            git_common_dir: ?[]const u8,
            forked_from: ?[]const u8,
            head: ?u64,
            branch: ?[]const u8,
            branched: bool,
            turns: ?u64,
            complete: bool,
            issue: ?Issue = null,
        };

        /// A fresh session already has a main branch. Only additional branches count.
        pub fn resumable(name: ?[]const u8, first: ?[]const u8, branched: bool) bool {
            return name != null or first != null or branched;
        }

        const Activity = struct { last: ?i64, first: ?[]const u8 = null };

        fn activity(sv: *const Salvage) Activity {
            var found: Activity = .{ .last = null };
            for (sv.batches) |b| if (b.verified and b.published) {
                for (b.nodes) |*n| {
                    if (n.ts_ms > (found.last orelse 0)) found.last = n.ts_ms;
                    if (found.first == null and n.kind == .user_message and n.kind.user_message.shell == null) found.first = n.kind.user_message.text;
                }
            };
            if (found.last == null) found.last = sv.journal_mtime_ms;
            return found;
        }

        pub fn summarize(a: A, id: []const u8, sv: *const Salvage, name: ?[]const u8) !Summary {
            const found = activity(sv);
            const init = sv.root();
            const md = sv.meta;
            return .{
                .id = try a.dupe(u8, id),
                .name = if (name) |v| try a.dupe(u8, v) else null,
                .last_activity_ms = found.last,
                .role = if (md) |v| v.role orelse .agent else null,
                .model = if (init) |v| try a.dupe(u8, v.model) else null,
                .first_message = if (found.first) |text| try a.dupe(u8, firstLine(text)) else null,
                .status = if (md) |v| @tagName(v.status) else null,
                .launch_path = if (init) |v| try a.dupe(u8, v.initial_shell.cwd) else null,
                .git_branch = if (md) |v| try a.dupe(u8, v.git_branch) else null,
                .git_worktree = if (md) |v| try a.dupe(u8, v.git_worktree) else null,
                .git_common_dir = if (md) |v| try a.dupe(u8, v.git_common_dir) else null,
                .forked_from = if (sv.forkedFrom()) |sid| try a.dupe(u8, sid) else null,
                .head = if (md) |v| @backingInt(v.head) else null,
                .branch = if (md) |v| try a.dupe(u8, v.branch) else null,
                .branched = if (md) |v| v.branches.len > 1 else false,
                .turns = if (md) |v| v.turn_count else null,
                .complete = sv.complete,
                .issue = problem(sv),
            };
        }

        /// Glance can diagnose incompatible metadata and corrupt early records.
        /// Full verification on Enter also checks the remaining records and head.
        pub fn problem(sv: *const Salvage) ?Issue {
            if (sv.read_error) |err| return Issue.from(err) orelse .damaged;
            for (sv.bad) |bad| {
                if (mem.eql(u8, bad.reason, "Truncated")) continue;
                return if (mem.eql(u8, bad.reason, "RecordHashMismatch")) .checksum else .damaged;
            }
            return null;
        }

        fn firstLine(text: []const u8) []const u8 {
            const trimmed = mem.trimStart(u8, text, " \t\r\n");
            return mem.trimEnd(u8, trimmed[0 .. mem.findScalar(u8, trimmed, '\n') orelse trimmed.len], " \t\r");
        }

        /// Every session directory under `sessions`, newest activity first.
        pub fn list(a: A, io: Io, sessions: Io.Dir) ![]Summary {
            var out: std.ArrayList(Summary) = .empty;
            var it = sessions.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .directory) continue;
                var ar = std.heap.ArenaAllocator.init(a);
                defer ar.deinit();
                const tmp = ar.allocator();
                const dir = sessions.openDir(io, entry.name, .{ .follow_symlinks = false }) catch continue;
                defer dir.close(io);
                const sv = try read(tmp, io, dir);
                const name = readName(tmp, io, dir) catch |err| switch (err) {
                    error.AccessDenied, error.PermissionDenied => null,
                    else => return err,
                };
                var row = try summarize(a, entry.name, &sv, name);
                // A missing journal or unreadable publication has no reliable activity time.
                if (sv.read_error != null) row.last_activity_ms = (try dir.stat(io)).mtime.toMilliseconds();
                try out.append(a, row);
            }
            std.mem.sort(Summary, out.items, {}, newer);
            return out.items;
        }

        fn newer(_: void, x: Summary, y: Summary) bool {
            const p = x.last_activity_ms orelse std.math.minInt(i64);
            const q = y.last_activity_ms orelse std.math.minInt(i64);
            return if (p != q) p > q else mem.lessThan(u8, x.id, y.id);
        }

        pub fn newId(a: A, io: Io) ![]const u8 {
            var bytes: [16]u8 = undefined;
            try io.randomSecure(&bytes);
            return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
        }

        /// True while a writer holds the journal lock (a live or starting session).
        pub fn running(io: Io, dir: Io.Dir) !bool {
            const f = dir.openFile(io, "session.jsonl", .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.WouldBlock => return true,
                error.FileNotFound => return false,
                else => return err,
            };
            f.close(io);
            return false;
        }

        /// A session directory opened under its journal lock, the lock a running Hanu holds.
        const Held = struct {
            dir: Io.Dir,
            journal: Io.File,

            /// No journal means the session is still starting (or never started): nothing to lock.
            fn take(io: Io, sessions: Io.Dir, id: []const u8) !Held {
                const dir = try sessions.openDir(io, id, .{ .follow_symlinks = false });
                errdefer dir.close(io);
                const journal = dir.openFile(io, "session.jsonl", .{ .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| return switch (err) {
                    error.WouldBlock => error.SessionRunning,
                    error.FileNotFound => error.NoJournal,
                    else => err,
                };
                return .{ .dir = dir, .journal = journal };
            }

            fn release(h: Held, io: Io) void {
                h.journal.close(io);
                h.dir.close(io);
            }
        };

        /// Name a session that no running Hanu holds, under its journal lock;
        /// `error.SessionRunning` when one does.
        pub fn renameIdle(io: Io, sessions: Io.Dir, id: []const u8, name: []const u8) !void {
            const held = try Held.take(io, sessions, id);
            defer held.release(io);
            try writeName(io, held.dir, name);
        }

        /// Delete one session directory while holding its journal lock.
        pub fn remove(io: Io, sessions: Io.Dir, id: []const u8) !void {
            if (!validId(id)) return error.InvalidSession;
            const held = try Held.take(io, sessions, id);
            defer held.release(io);
            try sessions.deleteTree(io, id);
        }

        /// Delete a session last active before `cutoff_ms`, judged under its journal lock so a
        /// session resumed meanwhile stays. Only a valid id with a journal is ever a candidate.
        pub fn removeIdle(a: A, io: Io, sessions: Io.Dir, id: []const u8, cutoff_ms: i64) !bool {
            if (!validId(id)) return false;
            const held = Held.take(io, sessions, id) catch |err| return if (err == error.NoJournal) false else err;
            defer held.release(io);
            const sv = try read(a, io, held.dir);
            if ((activity(&sv).last orelse return false) >= cutoff_ms) return false;
            try sessions.deleteTree(io, id);
            return true;
        }
    };
}
