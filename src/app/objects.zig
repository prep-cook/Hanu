//! `hanu session|model|skill|config ACTION`: read state, then print one table or JSON.

const std = @import("std");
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
    /// Terminal columns when stdout is a terminal; tables then never wrap.
    width: ?usize,
};

pub fn run(cx: Context, args: cli.Args) !u8 {
    const c = args.command.?;
    return switch (c) {
        .session_list, .session_show, .session_log, .session_rm, .session_prune, .session_export => session(cx, args, c),
        .model_list, .model_show => model(cx, args, c),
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
    const one = s.args.len != 0;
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
        if (s.turns) |n| .{ .int = n } else .none,
        .{ .flag = s.complete },
        if (running) |r| .{ .flag = r } else .none,
    };
    return a.dupe(Cell, if (running == null) cells[0 .. cells.len - 1] else &cells);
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
        .session_log => try runtime.log(cx.gpa, cx.io, dir, cx.out),
        .session_show => {
            const sv = try inv.read(a, cx.io, dir);
            const s = try inv.summarize(a, id, &sv, try inv.readName(a, cx.io, dir));
            try emit(cx, args, c, &.{try sessionCells(a, s, try inv.running(cx.io, dir))});
        },
        .session_export => {
            const sv = try inv.read(a, cx.io, dir);
            const e = try inv.exportOf(a, id, &sv);
            if ((args.format orelse .json) == .md) try markdown(cx.out, e) else {
                try std.json.Stringify.value(e, .{ .whitespace = .indent_2 }, cx.out);
                try cx.out.writeByte('\n');
            }
        },
        else => unreachable,
    }
    return 0;
}

/// The export as Markdown: the same fields as the JSON, for people.
fn markdown(w: *Writer, e: inv.Export) !void {
    try w.print("# Session {s}\n\n", .{e.session_id});
    try w.print("- Status: {s}\n- Complete: {s}\n", .{ e.status orelse "unknown", if (e.complete) "yes" else "no" });
    if (e.meta_error) |err| try w.print("- Meta: unreadable ({s})\n", .{err});
    try w.print("- Launch path: {s}\n- Role: {s}\n- Model: {s}\n", .{ e.launch_path orelse "unknown", if (e.role) |r| @tagName(r) else "unknown", e.model orelse "unknown" });
    if (e.branch) |b| try w.print("- Branch: {s}, head {?d}\n", .{ b, e.head });
    if (e.usage) |u| try w.print("- Usage: {d} turns; tokens in {d}, cached {d}, out {d}\n", .{ u.turn, u.input, u.cached, u.output });
    try w.writeAll("\n## Commands\n\n");
    if (e.commands.len == 0) try w.writeAll("None.\n") else {
        try w.writeAll("| Line | Node | Result | Command |\n|---|---|---|---|\n");
        for (e.commands) |cmd| {
            if (cmd.incomplete) {
                try w.print("| {d} | - | incomplete | (this batch failed verification) |\n", .{cmd.line});
                continue;
            }
            try w.print("| {d} | {?d} | ", .{ cmd.line, cmd.node });
            if (cmd.cancelled) try w.writeAll("cancelled") else if (cmd.timed_out) try w.writeAll("timeout") else if (cmd.exit_code) |code| try w.print("exit {d}", .{code}) else try w.writeAll("no exit code");
            try w.writeAll(" | `");
            for (cmd.command orelse "") |b| switch (b) {
                '|' => try w.writeAll("\\|"),
                '`' => try w.writeByte('\''),
                '\n', '\r' => try w.writeByte(' '),
                else => try w.writeByte(b),
            };
            try w.writeAll("` |\n");
        }
    }
    try w.print("\n## Last answer\n\n{s}\n", .{e.last_answer orelse "None."});
    if (e.incomplete.len != 0) {
        try w.writeAll("\n## Incomplete lines\n\n");
        for (e.incomplete) |bad| try w.print("- line {d}: {s}\n", .{ bad.line, bad.reason });
    }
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
    const cfg = try config.resolve(a, cx.io, .cwd(), cx.env, args.flags, .models);
    const r = try config.models.report(a, cx.io, cfg, cx.env, args.query);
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

fn settings(cx: Context, args: cli.Args, c: cli.Command) !u8 {
    const a = cx.arena;
    if (c == .config_set) {
        try config.set(a, cx.io, .cwd(), cx.env, args.targets[0], args.targets[1], if (args.project) .project else .user);
        return 0;
    }
    const items = try config.explain(a, cx.io, .cwd(), cx.env);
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
