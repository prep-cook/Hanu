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
    project: Io.Dir = .cwd(),
    gpa: A,
    arena: A,
    io: Io,
    env: *const std.process.Environ.Map,
    out: *Writer,
    err: *Writer,
    config_diagnostic: ?*?config.models.CatalogDiagnostic = null,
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
        .model_show => model(cx, args, c),
        .model_list => if (args.memory) @import("model_rsi_cmd.zig").run(cx, args, c) else model(cx, args, c),
        .model_memory_show,
        .model_memory_add,
        .model_memory_obsolete,
        .model_memory_rebuild,
        .model_prompt_show,
        .model_prompt_diff,
        .model_prompt_promote,
        .model_prompt_pin_base,
        .model_prompt_revert,
        => @import("model_rsi_cmd.zig").run(cx, args, c) catch |err| {
            switch (err) {
                error.RevisionNotFound => try cx.err.writeAll("error: no such prompt revision for this model, role and scope\n"),
                error.MemoryEntryNotFound => try cx.err.print("error: no memory entry '{f}' for this model\n", .{output.safe(args.memory_id.?)}),
                else => return err,
            }
            return 1;
        },
        .mcp_ls, .mcp_show, .mcp_call => mcpCommand(cx, args, c),
        .skill_list, .skill_show => skill(cx, args, c),
        .config_show, .config_get, .config_set => settings(cx, args, c),
        .feedback_add, .feedback_list, .feedback_show, .feedback_resolve, .feedback_export, .feedback_mine => @import("feedback_cmd.zig").run(cx, args, c),
    };
}

pub fn rsiEnabled(cx: Context, args: cli.Args) !bool {
    if (try config.rsiMode(cx.arena, cx.io, cx.project, cx.env, args.flags, cx.config_diagnostic) != .off) return true;
    try cx.err.writeAll("error: RsiDisabled: RSI is disabled (rsi.mode = off); pass --rsi-mode manual, set HANU_RSI_MODE=manual, or run 'hanu config set rsi.mode manual'\n");
    return false;
}

pub fn openDataRootOptional(cx: Context) !?Io.Dir {
    const path = try config.dataRoot(cx.arena, cx.env) orelse return error.MissingDataHome;
    return runtime.feedback.openDataRoot(cx.io, path, false) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn collectRedactSecrets(cx: Context) !runtime.feedback.RedactSecrets {
    const a = cx.arena;
    var names: std.ArrayList(Text) = .empty;
    try names.appendSlice(a, &.{ "HANU_API_KEY", "HANU_WORKER_KEY", "HANU_EXTRA_HEADERS", config.schema.default_aa_env });
    for ([_]Text{ "HANU_API_KEY_ENV", "HANU_WORKER_API_KEY_ENV", "HANU_AA_API_KEY_ENV" }) |indirect| {
        if (cx.env.get(indirect)) |name| if (name.len != 0) try names.append(a, name);
    }
    // Never authenticate here: that reads the saved key. Take the settings before a named provider
    // replaces the flat headers. The variables can replace what the config file names, so read the
    // file alone too. Any error ends the export: the redactor would miss secrets.
    var files_env: std.process.Environ.Map = .init(a);
    for ([_]Text{ "HOME", "XDG_CONFIG_HOME" }) |name| if (cx.env.get(name)) |v| try files_env.put(name, v);
    var headers: std.ArrayList(Text) = .empty;
    var private: []const Text = names.items;
    for ([_]*const std.process.Environ.Map{ cx.env, &files_env }) |env| {
        const in = try config.inputs(a, cx.io, cx.project, env, &.{}, .{ .purpose = .run, .diagnostic = cx.config_diagnostic, .project = env == cx.env }, false);
        for (in.settings.extra_headers) |h| try headers.append(a, h.value);
        for (in.settings.providers.entries.values()) |p| for (p.extra_headers) |h| try headers.append(a, h.value);
        private = try in.settings.credentialNames(a, private);
    }
    return .{ .extra_header_values = headers.items, .private_env_names = private, .env = cx.env };
}

/// Column names for this output: -c, else the table defaults, else every column.
fn chosen(args: cli.Args, c: cli.Command) []const Text {
    const s = cli.spec(c);
    if (args.columns.len != 0) return args.columns;
    if ((args.format orelse s.formats[0]) == .table) {
        if (args.all and s.defaults_all.len != 0) return s.defaults_all;
        if (s.defaults.len != 0) return s.defaults;
    }
    return s.columns;
}

/// Print rows (or the one row of a show) in the chosen format and columns.
pub fn emit(cx: Context, args: cli.Args, c: cli.Command, rows: []const []const Cell) !void {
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
        .jsonl, .md => unreachable,
    }
}

pub fn text(v: ?Text) Cell {
    return if (v) |x| .{ .text = x } else .none;
}

fn sessions(cx: Context) !?Io.Dir {
    const path = try config.sessionRoot(cx.arena, cx.io, cx.project, cx.env) orelse return error.MissingDataHome;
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

fn modelCells(a: A, row: config.catalog.Row) ![]const Cell {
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
        if (row.max_input_tokens) |v| .{ .int = v } else .none,
        if (row.max_tokens) |v| .{ .int = v } else .none,
        text(row.notes),
    });
}

const show_key_width = blk: {
    var n: usize = 0;
    for (cli.model_columns) |name| n = @max(n, name.len);
    break :blk n + 2;
};

fn writeBenchmarks(w: *Writer, row: config.catalog.Row) !void {
    if (row.variants.len == 0) return;
    try w.writeAll("AA benchmark (not billing): level supported IQ Eng Coding Agentic USD/task in out hit write (USD/M) tok/s TTFT-s first-answer-s slug\n");
    for (row.variants) |v| {
        const r = v.metrics;
        try w.print("  {s} {s}", .{ if (v.level) |l| @tagName(l) else "?", if (v.supported) |b| if (b) "yes" else "no" else "?" });
        for ([_]?f64{ r.iq, r.engineering, r.coding, r.agentic, r.usd_per_task, r.input, r.output, r.cache_hit, r.cache_write, r.tokens_per_s, r.ttft_s, r.first_answer_s }) |n| {
            if (n) |val| try w.print(" {d}", .{val}) else try w.writeAll(" ?");
        }
        try w.print(" {f} {f}{s}\n", .{ output.safe(r.slug), output.safe(r.creator orelse "?"), if (v.ambiguous) " ambiguous" else "" });
    }
}

fn model(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    const gateway = try config.gateway(a, cx.io, cx.project, cx.env, args.flags, .{ .purpose = .models, .catalog_id = args.query.id, .diagnostic = cx.config_diagnostic }, !args.query.offline);
    const r = try config.catalog.report(cx.gpa, cx.io, gateway, args.query, cli.user_agent);
    defer r.arena.deinit();
    if (r.code() == 77) try cx.err.print("{s}\n", .{try @import("launch.zig").missingCredential(a, gateway.cfg, cx.env)});
    const json = (args.format orelse .table) == .json;
    if (json and args.columns.len == 0) {
        try r.writeJson(cx.out, r.rows);
        return r.code();
    }
    const rows = try a.alloc([]const Cell, r.rows.len);
    for (r.rows, rows) |row, *cells| cells.* = try modelCells(a, row);
    if (json) {
        for (rows) |*row| row.* = try output.pick(a, &cli.model_columns, row.*, args.columns);
        try r.writeJson(cx.out, output.JsonRows{ .columns = args.columns, .rows = rows });
        return r.code();
    }
    try r.writeSources(cx.err);
    if (c == .model_list or rows.len != 0) try emit(cx, args, c, rows);
    if (c == .model_show and args.columns.len == 0) for (r.rows) |row| {
        // Line up with the key column `emit` pads to the longest column name.
        try cx.out.print("{s:<" ++ std.fmt.comptimePrint("{d}", .{show_key_width}) ++ "}{f}\n", .{ "sources", std.json.fmt(row.field_sources, .{ .emit_null_optional_fields = false }) });
        try writeBenchmarks(cx.out, row);
    };
    if (r.problem) |p| {
        if (r.query != null and r.sources.gateway.reason == .detail_unavailable)
            try cx.err.print("error: the gateway answered 404 for model '{f}'; check the name and base_url\n", .{output.safe(r.query.?)})
        else
            try cx.err.print("error: {s}\n", .{p});
    }
    return r.code();
}

fn skill(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    const cfg = try config.resolve(a, cx.io, cx.project, cx.env, &.{}, .{ .purpose = .skills, .diagnostic = cx.config_diagnostic });
    const idx = try config.skills.scan(a, cx.io, cx.project, cfg.settings.skills_dirs, cfg.home);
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

fn failure(cx: Context, name: Text, opts: mcp.Options, diag: mcp.Diagnostic, err: anyerror) !void {
    const w = cx.err;
    try w.print("error: {s}: {s}: {t}", .{ name, diag.method, err });
    if (diag.code) |code| try w.print(" ({d})", .{code});
    if (diag.term) |term| try w.print("; the server {f}", .{term});
    if (diag.effects_unknown) try w.writeAll("; effects unknown, check before retrying");
    try w.writeByte('\n');
    if (diag.stderr.len != 0 and try Io.File.stderr().isTty(cx.io)) try printTail(cx.arena, w, opts.env, diag.stderr, diag.stderr_cut);
}

/// Redact before splitting: configured values can overlap and span lines.
fn printTail(a: A, w: *Writer, env: []const mcp.Binding, tail: Text, cut: bool) !void {
    const values = try a.alloc(std.http.Header, env.len);
    var longest: usize = 0;
    for (values, env) |*value, binding| {
        value.* = .{ .name = binding.name, .value = std.mem.trim(u8, binding.value, " \t\r\n") };
        longest = @max(longest, binding.value.len);
    }
    // The first line of a cut tail can hold the end of a value, and so can the next lines.
    const from = if (cut) std.mem.findScalarPos(u8, tail, longest, '\n') orelse tail.len else 0;
    const secrets: @import("hanu_provider").Secrets = .{ .headers = values };
    var shown: std.ArrayList(u8) = .empty;
    var end: usize = 0; // of the values found so far
    for (tail, 0..) |byte, i| {
        const begins = i == 0 or i > end;
        end = @max(end, i + secrets.prefix(tail[i..]));
        if (i < from or (i < end and !begins)) continue;
        if (i < end) try shown.appendSlice(a, "[redacted]") else try shown.append(a, byte);
    }
    const all = std.mem.trimEnd(u8, shown.items, "\r\n");
    var start = all.len;
    for (0..5) |_| start = std.mem.findScalarLast(u8, all[0..start], '\n') orelse 0;
    var lines = std.mem.tokenizeScalar(u8, all[start..], '\n');
    while (lines.next()) |line| try w.print("  stderr: {f}\n", .{output.safe(std.mem.trimEnd(u8, line, "\r"))});
}

fn listTools(cx: Context, cmd: *mcp.Command, server: config.mcp.Server) !?mcp.List {
    const opts = try options(cx, server) orelse return null;
    const list = cmd.list(cx.arena, opts) catch |err| {
        if (err == error.Canceled) return err;
        try failure(cx, server.name, opts, cmd.diagnostic, err);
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
    const cfg = try config.resolve(a, cx.io, cx.project, cx.env, &.{}, .{ .purpose = .mcp, .diagnostic = cx.config_diagnostic });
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
        try failure(cx, name, opts, cmd.diagnostic, err);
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
        var hint: ?config.files.Refusal = null;
        const edit = config.Edit.prepare(a, cx.io, cx.project, cx.env, if (args.project) .project else .user, &.{.{ .name = args.targets[0], .text = args.targets[1], .diagnostic = cx.config_diagnostic }}, &hint) catch |err| {
            try cx.err.print("hanu: {f}\n", .{hint orelse return err});
            return 1;
        };
        if (@import("features").tui and std.mem.eql(u8, args.targets[0], "theme")) {
            const user = config.schema.location(cx.env, "XDG_CONFIG_HOME", config.schema.absolute(cx.env, "HOME") orelse "", ".config/hanu");
            const config_dir = if (user) |path| try Io.Dir.path.join(a, &.{ path.root, path.relative }) else null;
            _ = @import("tui").theme.load(a, cx.io, config_dir, args.targets[1], null) catch |err| {
                if (err != error.InvalidTheme) return err;
                try cx.err.print("error: cannot load theme '{f}'\n", .{output.safe(args.targets[1])});
                return 1;
            };
        }
        edit.publish(a, cx.io, cx.project) catch |err| {
            const dir = edit.write.path;
            const file = try Io.Dir.path.join(a, &.{ if (args.project) "" else dir.root, dir.relative, "config.json" });
            try cx.err.print("error: {f}: {t}\n", .{ output.safe(file), err });
            return 1;
        };
        return 0;
    }
    const items = try config.explain(a, cx.io, cx.project, cx.env, .{ .diagnostic = cx.config_diagnostic });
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

test "MCP stderr hides configured values, even split or cut, and escapes controls" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env: []const mcp.Binding = &.{ .{ .name = "A", .value = "key" }, .{ .name = "B", .value = "key-one\ntwo" } };
    var out: Writer.Allocating = .init(a);
    try printTail(a, &out.writer, env, "bad key-one\ntwo\r\n\n\x1b[2Jkey \xff", false);
    try std.testing.expectEqualStrings("  stderr: bad [redacted]\n  stderr: \\x1b[2J[redacted] \\xff\n", out.written());
    out.clearRetainingCapacity();
    // The cut can fall in any line of a value.
    try printTail(a, &out.writer, env, "one\ntwo\nrest\nend", true);
    try std.testing.expectEqualStrings("  stderr: end\n", out.written());
    out.clearRetainingCapacity();
    try printTail(a, &out.writer, &.{.{ .name = "A", .value = "sk-private" }}, "ivate and more\nend", true);
    try std.testing.expectEqualStrings("  stderr: end\n", out.written());
    out.clearRetainingCapacity();
    try printTail(a, &out.writer, &.{ .{ .name = "A", .value = "prod-s" }, .{ .name = "B", .value = "sk-private\n" } }, "0\n1\n2\n3\n4\n(prod-sk-private) prod-sprod-s", false);
    try std.testing.expectEqualStrings("  stderr: 1\n  stderr: 2\n  stderr: 3\n  stderr: 4\n  stderr: ([redacted]) [redacted]\n", out.written());
}

test "model benchmark output escapes Unicode bidi and ANSI control sequences" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const Matched = std.meta.Child(@FieldType(config.catalog.Row, "variants"));
    const Variant = std.meta.Child(@FieldType(Matched, "metrics"));
    const variant: Variant = .{
        .slug = "bad\x1b[31m-slug\u{202e}x",
        .name = "Bad",
        .creator = "Evil\u{202e}Corp\x1b[2J",
        .iq = 60,
    };
    const row: config.catalog.Row = .{
        .id = "bad",
        .availability = .configured_only,
        .owned_by = null,
        .created = null,
        .max_input_tokens = null,
        .max_tokens = null,
        .api = null,
        .profile = null,
        .context_window = null,
        .context_budget = null,
        .price = null,
        .efforts = null,
        .default_effort = null,
        .notes = null,
        .field_sources = .{},
        .aa_slug = "bad",
        .match_source = .manual,
        .variants = &.{.{ .level = .high, .supported = true, .metrics = &variant }},
        .conflict = false,
        .ambiguous = false,
    };
    var direct: Writer.Allocating = .init(a);
    try writeBenchmarks(&direct.writer, row);
    try t.expect(std.mem.find(u8, direct.written(), "bad\\x1b[31m-slug\\u{202e}x") != null);
    try t.expect(std.mem.find(u8, direct.written(), "Evil\\u{202e}Corp\\x1b[2J") != null);
    try t.expect(std.mem.findScalar(u8, direct.written(), '\x1b') == null);
    try t.expect(std.mem.find(u8, direct.written(), "\u{202e}") == null);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"astra":{"aa_slug":"astra"}}}
    });
    const cache_dir = try tmp.dir.createDirPathOpen(t.io, ".cache/hanu", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer cache_dir.close(t.io);
    try cache_dir.setPermissions(t.io, .fromMode(0o700));
    const cache_file = try cache_dir.createFile(t.io, "models-cache.json", .{ .permissions = .fromMode(0o600) });
    defer cache_file.close(t.io);
    try cache_file.setPermissions(t.io, .fromMode(0o600));
    try cache_file.writeStreamingAll(t.io,
        \\{"version":1,"gateway":null,"aa":{"source":"aa-v2-language-free-v1","fetched_at":1700000000,"pages":1,"variants":[{"slug":"astra-high","name":"Astra (High)","creator":"Evil\u202eCorp","iq":60}]}}
    );

    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);
    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const parsed = try @import("parse.zig").start(a, &.{ "hanu", "model", "show", "astra", "--offline" }, false, &out.writer, &err.writer);
    try t.expect(parsed == .run);
    try t.expectEqual(0, try run(.{ .project = tmp.dir, .arena = a, .gpa = t.allocator, .env = &env, .out = &out.writer, .err = &err.writer, .io = t.io, .width = null }, parsed.run));
    try t.expect(std.mem.find(u8, out.written(), "AA benchmark (not billing):") != null);
    try t.expect(std.mem.find(u8, out.written(), "astra-high Evil\\u{202e}Corp") != null);
    try t.expect(std.mem.find(u8, out.written(), "\u{202e}") == null);
}
