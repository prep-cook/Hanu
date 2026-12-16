//! Read state, then print one table or JSON.

const std = @import("std");
const mcp = @import("hanu_mcp");
const config = @import("config");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const output = @import("output.zig");
const inv = runtime.inventory;
const Io = std.Io;
const Writer = Io.Writer;
const A = std.mem.Allocator;
const Text = []const u8;
const Cell = output.Cell;

pub const Context = struct {
    gpa: A,
    arena: A,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Writer,
    err: *Writer,
    config_diagnostic: ?*?config.CatalogDiagnostic = null,
    /// Terminal columns when stdout is a terminal; tables then never wrap.
    width: ?usize,
};

pub fn run(cx: Context, args: cli.Args) !u8 {
    const c = args.command.?;
    return switch (c) {
        .usage_agents => if (args.targets[0].len == 0) blk: {
            const path = cx.env.get("HANU_AGENT_LEDGER") orelse {
                try cx.err.writeAll("error: 'hanu usage --agents' needs SID outside Hanu Bash\n");
                return 2;
            };
            const dir = try Io.Dir.cwd().openDir(cx.io, path, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(cx.io);
            break :blk usage(cx, args, try runtime.ledger.scan(cx.arena, cx.io, dir, null));
        } else session(cx, args, c),
        .session_list, .session_show, .session_log, .session_rm, .session_prune, .session_export => session(cx, args, c),
        .model_list, .model_show => model(cx, args, c),
        .mcp_ls, .mcp_show, .mcp_call => mcpCommand(cx, args, c),
        .skill_list, .skill_show => skill(cx, args, c),
        .config_show, .config_get, .config_set => settings(cx, args, c),
    };
}

/// Column names for this output: -c, else the table defaults, else every column.
fn chosen(args: cli.Args, c: cli.Command) []const Text {
    const s = cli.spec(c);
    if (args.columns.len != 0) return args.columns;
    if ((args.format orelse s.formats[0]) == .table and s.defaults.len != 0) return s.defaults;
    return s.columns;
}

/// Print rows (or the one row of a show) in the chosen format and columns.
fn emit(cx: Context, args: cli.Args, c: cli.Command, rows: []const []const Cell) !void {
    const s = cli.spec(c);
    const columns = chosen(args, c);
    const picked = try cx.arena.alloc([]const Cell, rows.len);
    for (rows, picked) |row, *p| p.* = try output.pick(cx.arena, s.columns, row, columns);
    const one = s.args.len != 0 and c != .usage_agents;
    switch (args.format orelse s.formats[0]) {
        .table => if (one) {
            for (picked) |row| try output.fields(cx.out, cx.arena, columns, row);
        } else try output.table(cx.out, cx.arena, columns, picked, cx.width),
        .json => if (one) {
            for (picked) |row| try output.jsonObject(cx.out, columns, row);
        } else try output.jsonRows(cx.out, columns, picked),
        .md => unreachable,
    }
}

fn text(v: ?Text) Cell {
    return if (v) |x| .{ .text = x } else .none;
}

fn sessions(cx: Context) !?Io.Dir {
    const path = try config.sessionRoot(cx.arena, cx.io, .cwd(), cx.env) orelse return error.MissingDataHome;
    return Io.Dir.openDirAbsolute(cx.io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn sessionCells(a: A, s: inv.Summary, running: ?bool) ![]const Cell {
    const cells = [_]Cell{
        .{ .text = s.id },
        text(s.name),
        if (s.last_activity_ms) |ms| .{ .time_ms = ms } else .none,
        text(if (s.role) |r| @tagName(r) else null),
        text(s.model),
        text(s.first_message),
        text(s.status),
        text(s.launch_path),
        if (s.head) |h| .{ .int = h } else .none,
        text(s.branch),
        text(s.git_branch),
        if (s.turns) |n| .{ .int = n } else .none,
        .{ .flag = s.complete },
        text(s.git_worktree),
        text(s.git_common_dir),
        text(s.forked_from),
        if (running) |r| .{ .flag = r } else .none,
    };
    return a.dupe(Cell, if (running == null) cells[0..cli.session_columns.len] else &cells);
}

fn missing(cx: Context, id: Text) !u8 {
    try cx.err.print("error: no session '{s}' in this directory; 'hanu session list' shows them\n", .{id});
    return 1;
}

fn session(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    const root = try sessions(cx);
    defer if (root) |d| d.close(cx.io);
    const id = args.targets[0];
    if (c == .session_list or c == .session_prune) {
        const all: []const inv.Summary = if (root) |d| try inv.list(a, cx.io, d) else &.{};
        if (c == .session_list) {
            const rows = try a.alloc([]const Cell, all.len);
            for (all, rows) |s, *row| row.* = try sessionCells(a, s, null);
            try emit(cx, args, c, rows);
            return 0;
        }
        const now = Io.Clock.real.now(cx.io).toMilliseconds();
        const cutoff = now - @as(i64, @intCast(@min(args.older_s, std.math.maxInt(i64) / 1000))) * 1000;
        for (all) |s| {
            if ((s.last_activity_ms orelse continue) >= cutoff) continue;
            const removed = inv.removeIdle(a, cx.io, root.?, s.id, cutoff) catch |err| switch (err) {
                error.SessionRunning => {
                    try cx.err.print("skipped {s}: running\n", .{s.id});
                    continue;
                },
                else => return err,
            };
            if (removed) try cx.out.print("removed {s}\n", .{s.id});
        }
        return 0;
    }
    const parent = root orelse return missing(cx, id);
    if (c == .session_rm) {
        inv.remove(cx.io, parent, id) catch |err| switch (err) {
            error.SessionRunning => {
                try cx.err.print("error: session '{s}' is running; not removed\n", .{id});
                return 1;
            },
            error.NoJournal => {
                try cx.err.print("error: session '{s}' has no journal yet (starting, or never started); not removed\n", .{id});
                return 1;
            },
            error.FileNotFound => return missing(cx, id),
            else => return err,
        };
        return 0;
    }
    const dir = parent.openDir(cx.io, id, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return missing(cx, id),
        else => return err,
    };
    defer dir.close(cx.io);
    switch (c) {
        .usage_agents => {
            const agents = dir.openDir(cx.io, "agents", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return usage(cx, args, .{}),
                else => return err,
            };
            defer agents.close(cx.io);
            return usage(cx, args, try runtime.ledger.scanSession(a, cx.io, agents));
        },
        .session_log => try runtime.log(cx.gpa, cx.io, dir, cx.out),
        .session_show => {
            const sv = try inv.read(a, cx.io, dir);
            const s = try inv.summarize(a, id, &sv, try inv.readName(a, cx.io, dir));
            try emit(cx, args, c, &.{try sessionCells(a, s, try inv.running(cx.io, dir))});
        },
        .session_export => {
            const sv = try inv.read(a, cx.io, dir);
            const e = try inv.exportOf(a, id, &sv);
            try inv.render(cx.out, e, (args.format orelse .json) == .md);
        },
        else => unreachable,
    }
    return 0;
}

fn amount(v: ?u64) Cell {
    return if (v) |n| .{ .int = n } else .none;
}

fn usage(cx: Context, args: cli.Args, sum: runtime.ledger.Summary) !u8 {
    const a = cx.arena;
    if (sum.invalid) try cx.err.writeAll("warning: invalid agent report; total cost unknown\n");
    if (sum.truncated) try cx.err.writeAll("warning: agent ledger truncated at 256 entries\n");
    const rows = try a.alloc([]const Cell, sum.entries.items.len + 1);
    var totals: [4]u64 = @splat(0);
    for (sum.entries.items, 0..) |e, i| {
        const row = try a.alloc(Cell, cli.spec(.usage_agents).columns.len);
        row[0..5].* = .{ text(e.child_run), text(e.session_id), text(@tagName(e.state)), text(e.model), text(e.effort) };
        for ([_]u64{ e.turns, e.input, e.cached, e.output }, &totals, row[5..9]) |n, *total, *cell| {
            total.* +|= n;
            cell.* = .{ .int = n };
        }
        row[9..12].* = .{ amount(e.cost_microusd), amount(e.children_cost_microusd), .{ .time_ms = e.updated_ms } };
        rows[i] = row;
    }
    rows[rows.len - 1] = &.{ text("total"), .none, .none, .none, .none, amount(totals[0]), amount(totals[1]), amount(totals[2]), amount(totals[3]), amount(sum.own), amount(sum.descendants), .none };
    try emit(cx, args, .usage_agents, rows);
    return 0;
}

test "session list -c git_branch prints only the saved Git branch" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_DATA_HOME", cwd);
    try env.put("PATH", t.environ.getPosix("PATH") orelse return error.NoPath);
    const init = try std.process.run(a, t.io, .{
        .argv = &.{ "git", "init", "-q", "-b", "topic/one", cwd },
        .environ_map = &env,
    });
    try t.expect(init.term.success());
    const root = (try config.sessionRoot(a, t.io, .cwd(), &env)).?;
    const dir = try Io.Dir.cwd().createDirPathOpen(t.io, try Io.Dir.path.join(a, &.{ root, "saved" }), .{});
    defer dir.close(t.io);
    var session_run = try runtime.init(t.allocator, t.io, dir, &env, cwd, .{
        .link = .{ .url = "http://fixture.invalid", .key = "" },
        .model = "offline",
        .session_id = "saved",
    }, false, .{});
    session_run.deinit();

    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const parsed = try cli.start(a, &.{ "hanu", "session", "list", "-c", "git_branch" }, false, &out.writer, &err.writer);
    try t.expect(parsed == .run);
    try t.expectEqual(0, try run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, parsed.run));
    try t.expectEqualStrings("GIT BRANCH\ntopic/one\n", out.written());
}

test "usage --agents reads the Bash ledger and ends table and JSON with totals" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_DATA_HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const root = (try config.sessionRoot(a, t.io, .cwd(), &env)).?;
    const agents = try Io.Dir.path.join(a, &.{ root, "sid", "agents" });
    const first = try Io.Dir.path.join(a, &.{ agents, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" });
    const second = try Io.Dir.path.join(a, &.{ agents, "cccccccccccccccccccccccccccccccc" });
    try Io.Dir.cwd().createDirPath(t.io, second);
    const dir = try Io.Dir.cwd().createDirPathOpen(t.io, first, .{ .open_options = .{ .iterate = true } });
    defer dir.close(t.io);
    try env.put("HANU_AGENT_LEDGER", first);
    const data =
        \\{"schema":1,"child_run":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","parent_run":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","session_id":"child","state":"running","launch_path":"/","model":"fixture","effort":"high","turns":1,"input":2,"cached":1,"output":3,"cost_microusd":12,"children_cost_microusd":4,"estimated":false,"started_ms":1,"updated_ms":2}
    ;
    try dir.writeFile(t.io, .{ .sub_path = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", .data = data });
    var other = try std.json.parseFromSliceLeaky(runtime.ledger.Entry, a, data, .{});
    other.parent_run = "cccccccccccccccccccccccccccccccc";
    other.child_run = "dddddddddddddddddddddddddddddddd";
    try runtime.ledger.write(t.io, second, other);
    for ([_]Text{ "json", "table" }) |fmt| {
        var out: Writer.Allocating = .init(a);
        var err: Writer.Allocating = .init(a);
        const parsed = try cli.start(a, &.{ "hanu", "usage", "--agents", "-f", fmt, "-c", "run", "-c", "cost", "-c", "children_cost" }, false, &out.writer, &err.writer);
        try t.expect(parsed == .run);
        const args = parsed.run;
        try t.expectEqual(0, try run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, args));
        if (std.mem.eql(u8, fmt, "json")) {
            const rows = try std.json.parseFromSliceLeaky([]const struct { run: Text, cost: u64, children_cost: u64 }, a, out.written(), .{});
            try t.expectEqual(2, rows.len);
            try t.expectEqualStrings("total", rows[1].run);
            try t.expect(rows[0].cost == 12 and rows[1].cost == 12 and rows[1].children_cost == 4);
        } else {
            var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
            _ = lines.next();
            try t.expect(std.mem.startsWith(u8, lines.next().?, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
            try t.expect(std.mem.startsWith(u8, lines.next().?, "total"));
            try t.expect(lines.next() == null);
        }
    }
    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const parsed = try cli.start(a, &.{ "hanu", "usage", "--agents", "sid", "-f", "json" }, false, &out.writer, &err.writer);
    try t.expectEqual(0, try run(.{ .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, parsed.run));
    const rows = try std.json.parseFromSliceLeaky([]const struct { run: Text, cost: u64, children_cost: u64 }, a, out.written(), .{ .ignore_unknown_fields = true });
    try t.expectEqual(3, rows.len);
    try t.expect(!std.mem.eql(u8, rows[0].run, rows[1].run));
    try t.expectEqualStrings("total", rows[2].run);
    try t.expect(rows[2].cost == 24 and rows[2].children_cost == 8);
    const invalid = try std.mem.replaceOwned(u8, a, data, "\"updated_ms\":2", "\"updated_ms\":9223372036854775807");
    try dir.writeFile(t.io, .{ .sub_path = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json", .data = invalid });
    const sum = try runtime.ledger.scan(a, t.io, dir, null);
    try t.expect(sum.invalid and sum.own == null);
}

fn modelCells(a: A, row: config.models.Row) ![]const Cell {
    const efforts: ?[]const Text = if (row.efforts) |set| blk: {
        const words = try a.alloc(Text, set.len);
        for (set, words) |v, *word| word.* = @tagName(v);
        break :blk words;
    } else null;
    return a.dupe(Cell, &.{
        .{ .text = row.id },
        .{ .text = @tagName(row.availability) },
        text(if (row.api) |v| @tagName(v) else null),
        text(if (row.profile) |v| @tagName(v) else null),
        if (row.context_window) |v| .{ .int = v } else .none,
        if (row.context_budget) |b| .{ .raw = try std.json.Stringify.valueAlloc(a, b, .{}) } else .none,
        if (row.price) |p| .{ .raw = try std.json.Stringify.valueAlloc(a, p, .{}) } else .none,
        if (efforts) |words| .{ .words = words } else .none,
        text(if (row.default_effort) |v| @tagName(v) else null),
        text(row.owned_by),
        text(row.aa_slug),
        .{ .int = row.variants.len },
        .{ .flag = row.conflict },
        .{ .flag = row.ambiguous },
        text(row.notes),
    });
}

fn model(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    const cfg = try config.resolve(a, cx.io, .cwd(), cx.env, args.flags, .{ .purpose = .models, .diagnostic = cx.config_diagnostic });
    const r = try config.models.report(a, cx.io, cfg, cx.env, args.query, cli.user_agent);
    const rows = try a.alloc([]const Cell, r.rows.len);
    for (r.rows, rows) |row, *cells| cells.* = try modelCells(a, row);
    if ((args.format orelse .table) == .json) {
        if (args.columns.len == 0) {
            try r.writeJson(cx.out);
            return r.code();
        }
        // The same envelope as without -c; only each model is trimmed.
        var s: std.json.Stringify = .{ .writer = cx.out };
        try s.beginObject();
        try s.objectField("version");
        try s.write(1);
        try s.objectField("query");
        try s.write(r.query);
        try s.objectField("sources");
        try s.write(r.sources);
        try s.objectField("models");
        try s.beginArray();
        for (rows) |row| try output.object(&s, args.columns, try output.pick(a, &cli.model_columns, row, args.columns));
        try s.endArray();
        try s.objectField("warnings");
        try s.write(r.warnings);
        try s.objectField("error");
        try s.write(r.problem);
        try s.endObject();
        try cx.out.writeByte('\n');
        return r.code();
    }
    try r.writeSources(cx.err);
    if (c == .model_list or rows.len != 0) try emit(cx, args, c, rows);
    if (c == .model_show and args.columns.len == 0) for (r.rows) |row| {
        try cx.out.print("sources       {f}\n", .{std.json.fmt(row.field_sources, .{ .emit_null_optional_fields = false })});
        try config.models.writeBenchmarks(cx.out, row);
    };
    if (r.problem) |p| try cx.err.print("error: {s}\n", .{p});
    return r.code();
}

fn skill(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    const cfg = try config.resolve(a, cx.io, .cwd(), cx.env, &.{}, .skills);
    const idx = try config.skills.scan(a, cx.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
    if (idx.truncated) try cx.err.writeAll("warning: skill index truncated at 64 entries or 160 characters\n");
    var rows: std.ArrayList([]const Cell) = .empty;
    for (idx.entries[0..idx.len]) |*s| {
        const name = s.text()[0..s.name_len];
        if (c == .skill_show and !std.mem.eql(u8, name, args.targets[0])) continue;
        try rows.append(a, try a.dupe(Cell, &.{ .{ .text = name }, .{ .text = s.text()[s.name_len + 2 ..] }, .{ .text = s.path } }));
    }
    if (c == .skill_show and rows.items.len == 0) {
        try cx.err.print("error: no skill named '{f}' in the index; 'hanu skill list' shows them\n", .{output.safe(args.targets[0])});
        return 1;
    }
    try emit(cx, args, c, rows.items);
    return 0;
}

// Object commands run synchronously on the main thread, before chat startup.
// A handler must not interrupt cleanup or attempt protocol I/O itself.
const Interrupt = struct {
    var canceled: std.atomic.Value(bool) = .init(false);

    fn signal(_: std.posix.SIG) callconv(.c) void {
        canceled.store(true, .release);
    }
};

fn mcpCommand(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const posix = std.posix;
    Interrupt.canceled.store(false, .release);
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Interrupt.signal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    var int: posix.Sigaction = undefined;
    var term: posix.Sigaction = undefined;
    posix.sigaction(.INT, &action, &int);
    defer posix.sigaction(.INT, &int, null);
    posix.sigaction(.TERM, &action, &term);
    defer posix.sigaction(.TERM, &term, null);
    var cmd = mcp.Command.start(cx.io);
    cmd.cancel = &Interrupt.canceled;

    // Escaping and projections can expand even a bounded reply. Publish only
    // complete output, including the final newline of a JSON document.
    const buf = try cx.arena.alloc(u8, 4 * 1024 * 1024);
    var out = Writer.fixed(buf);
    var local = cx;
    local.out = &out;
    const code = mcpRun(local, args, c, &cmd) catch |err| switch (err) {
        error.Canceled => return 130,
        error.WriteFailed => return error.OutputLimit,
        else => return err,
    };
    if (Interrupt.canceled.load(.acquire)) return 130;
    try cx.out.writeAll(out.buffered());
    return code;
}

fn options(cx: Context, server: config.mcp.Server) !?mcp.Options {
    const env = try cx.arena.alloc(mcp.Binding, server.env.len);
    for (env, server.env) |*binding, ref| {
        const value = cx.env.get(ref.source) orelse "";
        if (value.len == 0) {
            try cx.err.print("error: {s}: MissingEnvironment: {s} is unset or empty\n", .{ server.name, ref.source });
            return null;
        }
        binding.* = .{ .name = ref.target, .value = value };
    }
    return .{ .argv = server.argv, .environ = cx.env, .env = env, .version = @import("features").version };
}

fn failure(w: *Writer, name: Text, diag: mcp.Diagnostic, err: anyerror) !void {
    try w.print("error: {s}: {s}: {t}", .{ name, diag.method, err });
    if (diag.code) |code| try w.print(" ({d})", .{code});
    if (diag.effects_unknown) try w.writeAll("; effects unknown, check before retrying");
    try w.writeByte('\n');
}

fn listTools(cx: Context, cmd: *mcp.Command, server: config.mcp.Server) !?mcp.List {
    const opts = try options(cx, server) orelse return null;
    const list = cmd.list(cx.arena, opts) catch |err| {
        if (err == error.Canceled) return err;
        try failure(cx.err, server.name, cmd.diagnostic, err);
        return null;
    };
    if (list.skipped != 0) try cx.err.print("warning: {s}: skipped {d} unsupported tool names\n", .{ server.name, list.skipped });
    return list;
}

fn toolBefore(_: void, lhs: []const Cell, rhs: []const Cell) bool {
    return std.mem.lessThan(u8, lhs[1].text, rhs[1].text);
}

fn mcpRun(cx: Context, args: cli.Args, c: cli.Command, cmd: *mcp.Command) !u8 {
    const a = cx.arena;
    const cfg = try config.resolve(a, cx.io, .cwd(), cx.env, &.{}, .mcp);
    const servers = cfg.settings.mcp_servers;
    if (c == .mcp_ls) {
        var rows: std.ArrayList([]const Cell) = .empty;
        var code: u8 = 0;
        for (servers) |server| {
            const name = text(server.name);
            const list = try listTools(cx, cmd, server) orelse {
                try rows.append(a, try a.dupe(Cell, &.{ name, .none, text("unavailable") }));
                code = 1;
                continue;
            };
            const start = rows.items.len;
            for (list.tools) |tool| try rows.append(a, try a.dupe(Cell, &.{ name, text(tool.name), text("live") }));
            std.mem.sort([]const Cell, rows.items[start..], {}, toolBefore);
            if (list.tools.len == 0) try rows.append(a, try a.dupe(Cell, &.{ name, .none, text("live") }));
        }
        try emit(cx, args, c, rows.items);
        return code;
    }

    const name, const tool, const json = args.targets;
    const server = for (servers) |s| {
        if (std.mem.eql(u8, s.name, name)) break s;
    } else {
        try cx.err.print("error: no MCP server named '{f}'\n", .{output.safe(name)});
        return 1;
    };
    if (c == .mcp_show) {
        const list = try listTools(cx, cmd, server) orelse return 1;
        for (list.tools) |entry| {
            if (!std.mem.eql(u8, tool, entry.name)) continue;
            try emit(cx, args, c, &.{&.{ text(name), text(tool), text(entry.description), try encoded(a, entry.input_schema) }});
            return 0;
        }
        try cx.err.print("error: {s}: no tool named '{f}'\n", .{ name, output.safe(tool) });
        return 1;
    }

    const opts = try options(cx, server) orelse return 1;
    const result = cmd.call(a, opts, tool, json) catch |err| {
        if (err == error.InvalidArguments or err == error.InvalidToolName) {
            try cx.err.print("error: {t}: expected a tool name and one JSON object\n", .{err});
            return 2;
        }
        try failure(cx.err, name, cmd.diagnostic, err);
        return 1;
    };
    if (args.format != .json and args.columns.len == 0) {
        try output.blocks(cx.out, result.content, result.structured_content != null);
    } else {
        try emit(cx, args, c, &.{&.{ text(name), text(tool), .{ .flag = result.is_error }, try encoded(a, result.content), try encoded(a, result.structured_content) }});
    }
    return @intFromBool(result.is_error);
}

fn encoded(a: A, value: anytype) !Cell {
    return .{ .raw = try std.json.Stringify.valueAlloc(a, value, .{}) };
}

fn settings(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    if (c == .config_set) {
        try config.set(a, cx.io, .cwd(), cx.env, args.targets[0], args.targets[1], if (args.project) .project else .user);
        return 0;
    }
    const items = try config.explain(a, cx.io, .cwd(), cx.env, cx.config_diagnostic);
    if (c == .config_get) {
        for (items) |item| if (std.mem.eql(u8, item.key, args.targets[0])) {
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, item.value, .{});
            if (v == .string) try cx.out.print("{f}\n", .{output.safe(v.string)}) else try cx.out.print("{s}\n", .{item.value});
            return 0;
        };
        unreachable; // The parser accepts only known keys.
    }
    const rows = try a.alloc([]const Cell, items.len);
    for (items, rows) |item, *row| row.* = try a.dupe(Cell, &.{ .{ .text = item.key }, .{ .raw = item.value }, .{ .text = item.source } });
    try emit(cx, args, c, rows);
    return 0;
}
