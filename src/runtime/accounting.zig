//! Attempt ledger, inherited budgets, limit transitions and run handoff.

const std = @import("std");
const m = @import("hanu_model");
const Store = @import("hanu_store");
const ledger = @import("ledger.zig");
const exec = @import("hanu_exec");
const bg = @import("background.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub fn Accounting(comptime Runtime: type) type {
    return struct {
        const inventory = Store.inventory;
        pub fn publishUsage(r: *const Runtime, state: ledger.State) void {
            const path = r.opts.parent_ledger orelse return;
            const parent = r.opts.parent_run orelse return;
            ledger.write(r.io, path, .{
                .schema = 1,
                .parent_run = parent,
                .child_run = &r.run_id,
                .session_id = r.opts.session_id,
                .launch_path = r.launch_path,
                .model = r.opts.model,
                .effort = r.opts.reasoning_effort,
                .started_ms = r.wall_start_ms,
                .updated_ms = Io.Clock.real.now(r.io).toMilliseconds(),
                .state = state,
                .turns = r.spend.turns,
                .input = r.spend.input,
                .cached = r.spend.cached,
                .output = r.spend.output,
                .cost_microusd = r.spend.cost_microusd,
                .estimated = r.spend.estimated,
                .children_cost_microusd = r.costs().children,
            }) catch |err| std.log.warn("agent usage: {t}", .{err});
        }

        pub fn childEnv(r: *const Runtime, buf: *bg.ChildEnv, elapsed_ms: u64) []const m.EnvEntry {
            const limits = r.opts.limits;
            var env: std.ArrayList(m.EnvEntry) = .initBuffer(&buf.entries);
            env.appendAssumeCapacity(.{ .key = "HANU_AGENT_LEDGER", .value = r.ledger_path });
            env.appendAssumeCapacity(.{ .key = "HANU_AGENT_RUN", .value = &r.run_id });
            if (limits.max_turns) |turns| env.appendAssumeCapacity(.{ .key = "HANU_MAX_TURNS", .value = std.fmt.bufPrint(&buf.turns, "{d}", .{@as(u64, turns) -| r.spend.turns}) catch unreachable });
            if (limits.max_cost_microusd) |max| {
                const spent = r.costs().total;
                const left = max -| (spent orelse max);
                if (spent != null or limits.hard) env.appendAssumeCapacity(.{ .key = "HANU_MAX_COST", .value = if (left == 0) "0" else m.feedback.dollars(&buf.cost, left)[1..] });
            }
            if (limits.timeout_ms) |ms| env.appendAssumeCapacity(.{ .key = "HANU_TIMEOUT", .value = std.fmt.bufPrint(&buf.timeout, "{d}s", .{(ms -| elapsed_ms) / 1000}) catch unreachable });
            if (limits.hard) env.appendAssumeCapacity(.{ .key = "HANU_HARD_LIMITS", .value = "1" });
            return env.items;
        }

        pub const LimitState = struct {
            report: enum { pending, reached, unknown } = .pending,
            crossed: bool = false,
            noticed: bool = false,
        };

        pub fn beginLimits(r: *Runtime) void {
            r.limit_hit = null;
            r.retry_expired = false;
            for (&r.limit_state.values) |*state| state.crossed = false;
        }

        pub fn elapsedMs(r: *const Runtime) u64 {
            return @intCast(Io.Clock.awake.now(r.io).toMilliseconds() - r.started_ms);
        }

        /// Milliseconds before a soft time limit stops retries. A hard limit cancels the turn instead.
        pub fn retryLeft(r: *const Runtime) u64 {
            const limits = r.opts.limits;
            if (limits.hard) return std.math.maxInt(u64);
            return (limits.timeout_ms orelse return std.math.maxInt(u64)) -| elapsedMs(r);
        }

        const Costs = struct { own: ?u64, children: ?u64, total: ?u64, truncated: bool = false };

        pub fn costs(r: *const Runtime) Costs {
            const own = r.spend.cost_microusd;
            const unknown: Costs = .{ .own = own, .children = null, .total = null };
            const agents = r.session.dir.openDir(r.io, "agents", .{ .follow_symlinks = false }) catch return unknown;
            defer agents.close(r.io);
            const dir = agents.openDir(r.io, &r.run_id, .{ .iterate = true, .follow_symlinks = false }) catch return unknown;
            defer dir.close(r.io);
            const sum = ledger.scan(r.gpa, r.io, dir, &r.run_id) catch return unknown;
            const children = if (sum.truncated and r.opts.limits.hard) null else ledger.add(sum.own, sum.descendants);
            if (sum.truncated) std.log.warn("agent ledger truncated at 256 entries", .{});
            return .{ .own = own, .children = children, .total = ledger.add(own, children), .truncated = sum.truncated };
        }

        pub fn strongest(set_: m.LimitSet) ?m.LimitKind {
            for ([_]m.LimitKind{ .time, .cost, .turns }) |k| if (set_.contains(k)) return k;
            return null;
        }

        pub fn limitView(r: *const Runtime, cost: Costs) m.LimitView {
            const limits = r.opts.limits;
            var v: m.LimitView = .{ .limits = limits, .own = r.spend, .total_cost_microusd = cost.total, .elapsed_ms = if (limits.timeout_ms != null) elapsedMs(r) else 0 };
            v.note_file = r.note_file != null;
            if (limits.max_turns) |n| if (r.spend.turns >= n) v.announce.insert(.turns);
            if (limits.max_cost_microusd) |n| if (if (v.total_cost_microusd) |spent| spent >= n else limits.hard) v.announce.insert(.cost);
            if (limits.timeout_ms) |ms| if (v.elapsed_ms >= ms) v.announce.insert(.time);
            return v;
        }

        pub fn observeLimits(r: *Runtime, idle: bool) !void {
            const cost = r.costs();
            const v = limitView(r, cost);
            for (std.enums.values(m.LimitKind)) |kind| {
                const state = r.limit_state.getPtr(kind);
                const unknown = kind == .cost and v.limits.max_cost_microusd != null and cost.total == null;
                const reached = v.announce.contains(kind);
                if (!unknown and !reached) continue;
                const next: @TypeOf(state.report) = if (unknown) .unknown else .reached;
                if (state.report == next) continue;
                if (state.report == .pending) state.crossed = reached;
                state.report = next;
                try r.report(.{ .limit = .{
                    .kind = kind,
                    .hard = v.limits.hard,
                    .idle = idle,
                    .known = cost.total != null,
                    .cost_own = cost.own,
                    .cost_children = cost.children,
                    .cost_total = cost.total,
                    .max_microusd = v.limits.max_cost_microusd,
                    .ledger_truncated = cost.truncated,
                } });
            }
        }

        pub fn beforeSend(r: *Runtime) !void {
            if (!r.opts.limits.hard) return;
            const hit = strongest(limitView(r, r.costs()).announce) orelse return;
            r.limit_hit = hit;
            try r.observeLimits(false);
            return error.LimitReached;
        }

        pub const HandoffRun = struct {
            dir: []const u8,
            nonce: [32]u8,
            cwd: []const u8,
            head: u64,
            git_start: ?Io.Future(anyerror!exec.GitState) = null,

            pub fn init(a: A, r: *const Runtime, cwd: []const u8, dest: ?[]const u8) !HandoffRun {
                const dir = if (dest) |d|
                    if (Io.Dir.path.isAbsolute(d)) d else try Io.Dir.path.join(a, &.{ cwd, d })
                else
                    try Io.Dir.path.join(a, &.{ try r.session.dir.realPathFileAlloc(r.io, ".", a), "handoff" });
                return .{ .dir = dir, .nonce = r.run_id, .cwd = cwd, .head = @backingInt(r.session.meta.head) };
            }

            pub fn prepareNote(info: *const HandoffRun, a: A, io: Io) ![]const u8 {
                _ = try Io.Dir.cwd().createDirPathStatus(io, info.dir, .fromMode(0o700));
                return Io.Dir.path.join(a, &.{ info.dir, try a.print("{s}-note.md", .{info.nonce}) });
            }

            pub fn probe(info: *HandoffRun, a: A, r: *const Runtime) void {
                info.git_start = r.io.concurrent(exec.gitState, .{ a, r.io, r.base, info.cwd, null }) catch null;
            }

            pub fn cancel(info: *HandoffRun, io: Io) void {
                if (info.git_start) |*f| _ = f.cancel(io) catch {};
            }

            fn changed(info: *HandoffRun, a: A, r: *const Runtime) !m.ChangedFiles {
                const start = if (info.git_start) |*f| try f.await(r.io) else return error.ConcurrencyUnavailable;
                const end = try exec.gitState(a, r.io, r.base, info.cwd, start);
                const paths = end.dirty.values();
                return .{ .git_head_start = start.head, .git_head_end = end.head, .paths = paths[0..@min(200, paths.len)], .truncated = start.truncated or end.truncated or paths.len > 200 };
            }
        };

        pub const HandoffPaths = struct { json: []const u8, md: []const u8 };

        pub fn turnNote(r: *const Runtime, a: A, since_ns: i96) ?[]const u8 {
            const path = r.note_file orelse return null;
            return Store.fs.readNote(a, r.io, .cwd(), path, since_ns) catch null;
        }

        pub fn writeHandoff(r: *const Runtime, a: A, info: *HandoffRun, turn: u64, status: []const u8, reason: m.StopReason, unknown: bool, crossed: []const m.LimitKind, note: ?[]const u8) !HandoffPaths {
            const dir = try Io.Dir.cwd().createDirPathOpen(r.io, info.dir, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true, .follow_symlinks = false } });
            defer dir.close(r.io);
            const cost = r.costs();
            var facts: inventory.RunFacts = .{
                .launch_path = info.cwd,
                .start_head = info.head,
                .status = status,
                .stop_reason = reason,
                .effects_unknown = unknown,
                .limits_crossed = crossed,
                .note = note,
                .ledger_truncated = cost.truncated,
                .usage = .{ .own = r.spend, .children_cost_microusd = cost.children, .elapsed_ms = elapsedMs(r) },
            };
            if (info.changed(a, r)) |files| facts.changed_files = files else |err| {
                if (err == error.Canceled) return err;
                facts.changed_files_error = @errorName(err);
            }
            const sv = try inventory.read(a, r.io, r.session.dir);
            const h = try inventory.handoffOf(a, r.opts.session_id, &sv, facts);
            const stem = try a.print("{s}-t{d}", .{ info.nonce, turn });
            try inventory.writeHandoff(a, r.io, dir, stem, h);
            const base = try Io.Dir.path.join(a, &.{ info.dir, stem });
            return .{ .json = try a.print("{s}.json", .{base}), .md = try a.print("{s}.md", .{base}) };
        }
    };
}
