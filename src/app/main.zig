const std = @import("std");

// Keep dependency diagnostics from painting over the live terminal.
pub const std_options: std.Options = .{ .log_level = .warn, .logFn = log };

/// A crash hands the terminal back, then writes the held log lines before
/// the panic message.
pub const panic = std.debug.FullPanic(crash);

fn crash(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (@import("features").tui) @import("tui").recover();
    flushLog();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// Before the TUI starts, a log line would land above its header, and while
/// it runs one would paint over it, so an interactive run holds them: the TUI
/// shows the ones logged until its first frame, the rest reach stderr at exit.
var held: Held = .{};

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    {
        var none: [0]u8 = .{};
        _ = std.debug.lockStderr(&none);
        defer std.debug.unlockStderr();
        if (held.keep(level, scope, format, args)) return;
    }
    std.log.defaultLog(level, scope, format, args);
}

/// The held lines, for the TUI to show; holding goes on.
fn takeLog(a: std.mem.Allocator) error{OutOfMemory}![]const @import("tui").Notice {
    var none: [0]u8 = .{};
    _ = std.debug.lockStderr(&none);
    defer std.debug.unlockStderr();
    return held.take(@import("tui").Notice, a);
}

/// Write the held lines to stderr and stop holding: anything logged after
/// this, such as the error `main` returns, goes straight to stderr.
fn flushLog() void {
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    held.flush(&stderr.file_writer.interface);
}

/// Up to 16 log lines of up to 4224 bytes each, worded as std.log words them
/// without colour, and a count of the rest.
const Held = struct {
    on: bool = false,
    lines: [16]Line = undefined,
    len: usize = 0,
    dropped: usize = 0,

    const line_limit = 4096 + 128; // A complete HTTP destination plus the warning.
    const Line = struct { level: std.log.Level, text: [line_limit]u8, len: usize };

    /// Keep one line; false when not holding.
    fn keep(h: *Held, comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) bool {
        if (!h.on) return false;
        if (h.len == h.lines.len) {
            h.dropped += 1;
            return true;
        }
        const line = &h.lines[h.len];
        var w: std.Io.Writer = .fixed(&line.text);
        std.log.defaultLogFileTerminal(level, scope, format, args, .{ .writer = &w, .mode = .no_color }) catch {};
        line.level = level;
        line.len = if (std.mem.endsWith(u8, w.buffered(), "\n")) w.end - 1 else w.end;
        h.len += 1;
        return true;
    }

    /// The kept lines as `T{ .level, .text }`, then the dropped count, and
    /// empty the store.
    fn take(h: *Held, comptime T: type, a: std.mem.Allocator) error{OutOfMemory}![]T {
        const lines = try a.alloc(T, h.len + @intFromBool(h.dropped != 0));
        for (h.lines[0..h.len], lines[0..h.len]) |*line, *out| out.* = .{ .level = line.level, .text = try a.dupe(u8, line.text[0..line.len]) };
        var buf: [64]u8 = undefined;
        if (h.dropped != 0) lines[h.len] = .{ .level = .warn, .text = try a.dupe(u8, h.droppedLine(&buf)) };
        h.len = 0;
        h.dropped = 0;
        return lines;
    }

    /// Write the kept lines in order and stop holding.
    fn flush(h: *Held, w: *std.Io.Writer) void {
        h.on = false;
        for (h.lines[0..h.len]) |*line| w.print("{s}\n", .{line.text[0..line.len]}) catch {};
        var buf: [64]u8 = undefined;
        if (h.dropped != 0) w.print("{s}\n", .{h.droppedLine(&buf)}) catch {};
        h.len = 0;
        h.dropped = 0;
    }

    fn droppedLine(h: *const Held, buf: *[64]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        std.log.defaultLogFileTerminal(.warn, .default, "{d} more log {s} dropped", .{ h.dropped, if (h.dropped == 1) "line" else "lines" }, .{ .writer = &w, .mode = .no_color }) catch {};
        return std.mem.trimEnd(u8, w.buffered(), "\n");
    }
};

const config = @import("config");
const provider = @import("hanu_provider");
const headless = @import("headless");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");

pub fn main(init: std.process.Init) !u8 {
    raiseDescriptors() catch |err| std.log.warn("RLIMIT_NOFILE: {t}", .{err});
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    const has_tui = @import("features").tui;
    const tty = has_tui and try std.Io.File.stdin().isTty(init.io) and try std.Io.File.stdout().isTty(init.io);
    var ebuf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &ebuf);
    const err_writer = &stderr.interface;
    const parsed = switch (try cli.start(arena, args, tty, out, err_writer)) {
        .exit => |code| return code,
        .run => |p| p,
    };
    held.on = holdsLog(parsed, tty, try std.Io.File.stderr().isTty(init.io));
    defer flushLog();
    if (parsed.cwd) |path| {
        // Everything below (config, prompt, sessions, bash) starts from this directory.
        const dir = std.Io.Dir.cwd().openDir(init.io, path, .{}) catch |err| {
            const msg = try arena.print("cannot enter directory '{f}': {t}", .{ output.safe(path), err });
            return reportFailure(parsed.json, out, err, try sourceMessage(arena, parsed, parsed.session, msg));
        };
        defer dir.close(init.io);
        if (parsed.fork) {
            const from = std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena) catch |err| return startFailure(parsed.json, out, err);
            const to = dir.realPathFileAlloc(init.io, ".", arena) catch |err| return startFailure(parsed.json, out, err);
            if (foreignWorktree(init.io, from, to) catch |err| return startFailure(parsed.json, out, err)) |worktree| {
                // Resolve -c here, before changing directory, only for the handoff hint.
                const sid = parsed.session orelse (newest(arena, init.io, init.environ_map, parsed.role, true) catch null);
                const hint = if (sid) |id| try arena.print("Export a handoff (hanu session export {s} -f md) and start a new session there.", .{id}) else "Start a new session there.";
                const msg = try arena.print("--fork stays in DIR's project; you are in worktree {f}. {s}", .{ output.safe(worktree), hint });
                return reportFailure(parsed.json, out, error.CrossWorktree, msg);
            }
        }
        std.process.setCurrentDir(init.io, dir) catch |err| return startFailure(parsed.json, out, err);
    }
    const command = parsed.action;
    if (command == .task) {
        var cap: u32 = 0;
        const watch = runtime.taskCli(arena, init.io, init.environ_map, parsed.flags, out, &cap) catch |err| {
            if (err != error.MaxTasks) {
                std.log.err("{t}", .{err});
            } else if (cap != 0) {
                std.log.err("max_tasks: background.max_tasks={d} reached", .{cap});
            } else std.log.err("max_tasks: structural ceiling of 65,536 tasks reached", .{});
            return 1;
        };
        if (watch) std.Io.File.stderr().writeStreamingAll(init.io, "staged, not started\n") catch {};
        return 0;
    }
    const project = std.Io.Dir.cwd().openDir(init.io, ".", .{}) catch |err| return startFailure(parsed.json, out, err);
    defer project.close(init.io);
    var config_diagnostic: ?config.CatalogDiagnostic = null;
    var launch: Launch = .{};
    const json = command == .run and parsed.json;
    const code = switch (command) {
        .object => objects.run(.{
            .project = project,
            .gpa = init.gpa,
            .arena = arena,
            .io = init.io,
            .env = init.environ_map,
            .out = out,
            .err = err_writer,
            .config_diagnostic = &config_diagnostic,
            .width = if (try std.Io.File.stdout().isTty(init.io)) columns(init.io, std.Io.File.stdout()) else null,
        }, parsed),
        .run => runAgent(init, project, parsed, tty, out, err_writer, &launch, &config_diagnostic),
        .status => status(init, project, parsed.flags, out, &config_diagnostic),
        .probe => probe(init, project, parsed.flags, out, &config_diagnostic),
        else => unreachable,
    } catch |err| {
        if (command == .object) {
            out.flush() catch {};
            err_writer.flush() catch {};
        }
        if (config_diagnostic) |diagnostic| return reportCatalogFailure(json, out, err_writer, err, diagnostic);
        if (command == .object) {
            std.log.err("{t}", .{err});
            return 1;
        }
        if (command == .run) {
            if (launch.sid) |sid| {
                if (!launch.started and (parsed.fork or err == error.BaseEnvironmentMismatch or err == error.RecordHashMismatch))
                    return sessionFailure(arena, sid, json, out, err);
            }
            if (err == error.WriteFailed) return err;
        }
        return startFailure(json, out, err);
    };
    if (command == .object) {
        try out.flush();
        try err_writer.flush();
    }
    return code;
}

fn foreignWorktree(io: std.Io, from: []const u8, to: []const u8) !?[]const u8 {
    const original = try runtime.worktreeRoot(io, from) orelse return null;
    const target = try runtime.worktreeRoot(io, to) orelse return original;
    return if (std.mem.eql(u8, original, target)) null else original;
}

// Only the frontend knows when startup ends. After that, even a failed
// turn or a broken output stream must leave the session recoverable.
const Launch = struct {
    sid: ?[]const u8 = null,
    started: bool = false,
};

fn runAgent(init: std.process.Init, project: std.Io.Dir, parsed: cli.Args, tty: bool, out: *std.Io.Writer, err_writer: *std.Io.Writer, launch: *Launch, config_diagnostic: *?config.CatalogDiagnostic) !u8 {
    const arena = init.arena.allocator();
    const session = if (parsed.cont) (try newest(arena, init.io, init.environ_map, parsed.role, parsed.fork)) orelse {
        return reportFailure(parsed.json, out, error.SessionNotFound, "no session to continue in this directory; 'hanu session list' shows them");
    } else parsed.session;
    launch.sid = session;
    const prompt = parsed.prompt;
    const json = parsed.json;
    const cfg = try config.resolve(arena, init.io, project, init.environ_map, parsed.flags, .{ .purpose = .run, .diagnostic = config_diagnostic });
    if (!sameProject(parsed.resume_project, cfg.session_root)) {
        const msg = "this directory no longer leads to the project /resume checked; run hanu --resume from the session's own directory";
        return reportFailure(json, out, error.ProjectMoved, try sourceMessage(arena, parsed, session, msg));
    }
    const limits: config.Limits = if (parsed.print_once or json) config.runLimits(init.environ_map, parsed.limits) catch |err| {
        if (err == error.BudgetExhausted) return err;
        const msg = try arena.print("invalid value for {s}", .{@errorName(err)});
        return reportFailure(json, out, error.InvalidRunLimit, try sourceMessage(arena, parsed, session, msg));
    } else .{};
    const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
    const price = startupPrice(cfg.api, entry.price, limits) catch |err| {
        const field = if (entry.price == null) "price" else "price.cache_write";
        const msg = try arena.print("{t}: set {s} for this model in models.json", .{ err, field });
        return reportFailure(json, out, err, msg);
    };
    const interactive = runsTui(parsed, tty);
    const has_tui = @import("features").tui;
    const cwd = try project.realPathFileAlloc(init.io, ".", arena);
    const resumed = if (session) |sid| dir: {
        const path = try std.Io.Dir.path.join(arena, &.{ cfg.session_root orelse return error.MissingDataHome, sid });
        break :dir std.Io.Dir.openDirAbsolute(init.io, path, .{ .follow_symlinks = false }) catch |err| {
            if (err != error.FileNotFound) return err;
            const msg = try arena.print("no session {s} in this project ({f}); sessions are stored per project, so resume from the directory the session ran in", .{ sid, output.safe(cwd) });
            try err_writer.print("hanu: {s}\n", .{msg});
            try err_writer.flush();
            if (json) try headless.writeStartMessage(out, error.SessionNotFound, msg);
            return headless.startCode(error.SessionNotFound);
        };
    } else null;
    defer if (resumed) |d| d.close(init.io);
    const identity: runtime.Identity = if (resumed) |d| try runtime.inspectIdentity(init.gpa, init.io, d) else .{ .role = parsed.role orelse .agent };
    if (parsed.role) |role| if (role != identity.role) return error.RoleMismatch;
    const advisor: config.advisor.Override = if (identity.role == .advisor) try config.advisor.load(arena, init.io, cfg.home) else .{};
    const control = if (!interactive and prompt != null) try runtime.control(prompt.?) else null;
    const credential: config.auth.Credential = if (interactive or json or (prompt != null and control == null))
        try config.auth.load(arena, init.io, cfg, init.environ_map, null)
    else
        .{};
    const key = credential.key;
    config.auth.warnHttp(cfg.urls.http, key, cfg.settings.extra_headers);
    if (try checkCredential(key, interactive, json, prompt, control, parsed.fork, if (json) out else err_writer)) |code| return code;
    const idx = if (identity.role == .advisor) try config.skills.advisor(arena, init.io, cfg.home) else try config.skills.scan(arena, init.io, project, cfg.settings.skills_dirs, cfg.home);
    const lines = try idx.forPrompt(arena);
    const source = cfg.settings.worker_api_key_env;
    const worker = workerKey(init.environ_map, cfg.settings.api_key_env, key, source) catch |err| {
        const msg = switch (err) {
            error.SameWorkerKey => "worker key equals the parent key",
            error.InvalidConfig => "worker key is unset or empty",
        };
        if (parsed.fork) return reportFailure(json, out, error.InvalidConfig, try sourceMessage(arena, parsed, session, msg));
        std.log.err("InvalidConfig: {s}", .{msg});
        if (json) try headless.writeStartMessage(out, error.InvalidConfig, msg);
        return 1;
    };
    const parent = cfg.settings.api_key_env;
    const gateway: []const []const u8 = if (source) |name| &.{ parent, name } else &.{parent};
    const credentials = cfg.settings.credentialNames();
    const private: []const []const u8 = if (source) |name| &(credentials ++ [_][]const u8{name}) else &credentials;
    // Version 1 counted AA variables in the digest, never in Bash.
    var base = try runtime.baseEnvironment(arena, init.environ_map, gateway);
    const legacy = if (identity.env_hash_version == 1) try runtime.fingerprint(init.gpa, &base) else null;
    _ = base.swapRemove(config.default_aa_env);
    _ = base.swapRemove(cfg.settings.aa_api_key_env);
    if (entry.api == null or entry.api == .unknown) std.log.warn("API unconfirmed; assuming Responses", .{});
    if (parsed.fork) try runtime.checkEnvironment(init.gpa, init.io, resumed.?, try runtime.baseHash(init.gpa, &base, identity, legacy));
    const creating = session == null or parsed.fork;
    const id = if (creating) parsed.new_id orelse try runtime.inventory.newId(arena, init.io) else session.?;
    launch.sid = id;
    const root = if (creating) try std.Io.Dir.cwd().createDirPathOpen(init.io, cfg.session_root orelse return error.MissingDataHome, .{ .permissions = .fromMode(0o700) }) else null;
    defer if (root) |d| d.close(init.io);
    if (root) |d| d.createDir(init.io, id, .fromMode(0o700)) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        const msg = try arena.print("session '{s}' already exists; resume it with --resume {s}", .{ id, id });
        return reportFailure(json, out, err, msg);
    };
    // Arm cleanup only after exclusive creation. Never remove a collision,
    // a resume target or a session whose frontend has started.
    defer if (creating and !launch.started) {
        if (parsed.fork) {
            root.?.deleteTree(init.io, id) catch |err| std.log.err("cannot remove fork {s}: {t}", .{ id, err });
        } else {
            root.?.deleteDir(init.io, id) catch {};
        }
    };
    const dir = if (root) |d| try d.openDir(init.io, id, .{ .follow_symlinks = false }) else resumed.?;
    defer if (root != null) dir.close(init.io);
    defer if (creating and !parsed.fork and !launch.started) dir.deleteFile(init.io, runtime.inventory.name_file) catch {};
    if (creating) if (parsed.name) |name| try runtime.inventory.writeName(init.io, dir, name);
    if (parsed.fork) {
        var failure: runtime.ForkFailure = .{};
        runtime.fork(init.gpa, init.io, resumed.?, session.?, dir, &failure) catch |err| {
            const cause = switch (err) {
                error.UnsettledEffects => "source has unsettled effects; settle or /ack-effects in the source first",
                error.ArchiveSizeMismatch => try arena.print("ArchiveSizeMismatch: {f}", .{output.safe(failure.path[0..failure.len])}),
                else => @errorName(err),
            };
            const msg = try arena.print("cannot fork session {s} into {s}: {s}", .{ session.?, id, cause });
            return reportFailure(json, out, err, msg);
        };
    }
    const opts: runtime.Options = .{
        .background = cfg.settings.background,
        .record_files = runtime.Session.appendTurnFiles,
        .interactive = interactive,
        .link = .{
            .api = cfg.api,
            .url = cfg.urls.http,
            .key = key,
            .headers = cfg.settings.extra_headers,
            .user_agent = cli.user_agent,
            .mode = cfg.settings.transport,
            .policy = cfg.settings.retry,
            .soft_s = cfg.settings.ws_soft_ttl_s,
            .idle_s = cfg.settings.ws_idle_ttl_s,
        },
        .model = cfg.settings.model,
        .price = price,
        .limits = limits,
        .parent_ledger = if (interactive) null else init.environ_map.get("HANU_AGENT_LEDGER"),
        .parent_run = if (interactive) null else init.environ_map.get("HANU_AGENT_RUN"),
        .context_window = cfg.settings.context_window,
        .max_tokens = entry.max_tokens,
        .context_budget = cfg.settings.context_budget,
        .session_id = id,
        .reasoning_effort = cfg.settings.reasoning_effort,
        .store = cfg.settings.store,
        .skills = lines,
        .identity = identity,
        .legacy_hash = legacy,
        .private_env = private,
        .worker_env = if (worker) |value| &.{
            .{ .key = "HANU_API_KEY_ENV", .value = "HANU_WORKER_KEY" },
            .{ .key = "HANU_WORKER_KEY", .value = value },
        } else &.{},
        .advisor_text = advisor.text,
        .replace_advisor = advisor.replace,
    };
    if (has_tui and interactive) {
        const code = try @import("tui").run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, .{
            .theme = cfg.settings.theme,
            .language = cfg.settings.language.?,
            .started = &launch.started,
            .config_dir = cfg.config_dir,
            .home = cfg.home,
            .pick = parsed.pick,
            .take_log = takeLog,
            .flush_log = flushLog,
        }, out, .{ .moved = parsed.cwd != null, .flags = parsed.flags });
        try out.flush();
        return code;
    }
    return headless.run(init.gpa, init.io, dir, &base, cwd, opts, .{
        .version = @import("features").version,
        .resumed = session != null,
        .forked_from = if (parsed.fork) session else null,
        .started = &launch.started,
        .prompt = prompt,
        .json = json,
        .heartbeat_ms = parsed.heartbeat_ms,
        .heartbeat_fd = if (json) std.Io.File.stdout().handle else std.Io.File.stderr().handle,
        .handoff = parsed.handoff,
        .handoff_dir = parsed.handoff_dir,
        .handoff_note = cfg.settings.handoff_note,
        .out = out,
        .err = err_writer,
    });
}

/// Whether this run starts the TUI; `tty` already folds in a build without it.
fn runsTui(parsed: cli.Args, tty: bool) bool {
    return tty and !parsed.print_once and !parsed.json;
}

/// Whether this launch holds its log lines for the TUI: only when stderr is
/// a terminal too, so `hanu 2>hanu.log` still logs as it goes.
fn holdsLog(parsed: cli.Args, tty: bool, stderr_tty: bool) bool {
    return stderr_tty and parsed.action == .run and runsTui(parsed, tty);
}

/// Whether this launch resolves to `want`, the project /resume checked
/// before it started this process, which a directory replaced since would
/// not. Any other start has nothing to check.
fn sameProject(want: ?[]const u8, session_root: ?[]const u8) bool {
    const project = want orelse return true;
    const root = session_root orelse return false;
    return std.mem.eql(u8, project, std.Io.Dir.path.basename(root));
}

fn sourceMessage(arena: std.mem.Allocator, parsed: cli.Args, sid: ?[]const u8, msg: []const u8) ![]const u8 {
    if (parsed.fork and sid != null) return arena.print("session {s}: {s}", .{ sid.?, msg });
    return msg;
}

fn sessionFailure(arena: std.mem.Allocator, id: []const u8, json: bool, out: *std.Io.Writer, err: anyerror) !u8 {
    const msg = switch (err) {
        error.BaseEnvironmentMismatch => try arena.print("session {s}: a compared environment variable changed (e.g. PATH, HOME or an API key); restore it or start a new session", .{id}),
        error.RecordHashMismatch => try arena.print("session {s} cannot be resumed (RecordHashMismatch): the journal is damaged or was written by an older Hanu; start a new session", .{id}),
        error.MissingCredential => try arena.print("session {s}: missing credential; no request sent", .{id}),
        else => try arena.print("session {s}: {t}", .{ id, err }),
    };
    return reportFailure(json, out, err, msg);
}

fn reportFailure(json: bool, out: *std.Io.Writer, err: anyerror, msg: []const u8) !u8 {
    std.log.err("{s}", .{msg});
    if (json) try headless.writeStartMessage(out, err, msg);
    return headless.startCode(err);
}

fn reportCatalogFailure(json: bool, out: *std.Io.Writer, stderr: *std.Io.Writer, err: anyerror, diagnostic: config.CatalogDiagnostic) !u8 {
    // Keep JSON backslash escapes intact while escaping terminal control characters.
    var parts = std.mem.splitScalar(u8, diagnostic.escaped, '\\');
    try stderr.print("hanu: {f}", .{output.safe(parts.first())});
    while (parts.next()) |part| try stderr.print("\\{f}", .{output.safe(part)});
    try stderr.writeByte('\n');
    try stderr.flush();
    if (json) try headless.writeStartMessage(out, err, diagnostic.raw);
    return headless.startCode(err);
}

fn startFailure(json: bool, out: *std.Io.Writer, err: anyerror) !u8 {
    std.log.err("{t}", .{err});
    if (!json and err != error.BudgetExhausted) return 1;
    if (json) try headless.writeStartError(out, err);
    return headless.startCode(err);
}

const RunPrice = @FieldType(runtime.Options, "price");

fn startupPrice(api: provider.transport.Api, price: RunPrice, limits: config.Limits) error{CostUnenforceable}!RunPrice {
    if (price) |p| {
        if (!api.billsWrites() or p.cache_write != null) return p;
    }
    if (limits.hard and limits.max_cost_microusd != null) return error.CostUnenforceable;
    return null;
}

fn workerKey(env: *const std.process.Environ.Map, parent: []const u8, key: []const u8, source: ?[]const u8) !?[]const u8 {
    const name = source orelse return null;
    if (config.auth.nested(env) or std.mem.eql(u8, parent, "HANU_WORKER_KEY")) return null;
    const value = env.get(name) orelse return error.InvalidConfig;
    if (value.len == 0) return error.InvalidConfig;
    if (std.mem.eql(u8, value, key)) return error.SameWorkerKey;
    return value;
}

fn checkCredential(key: []const u8, interactive: bool, json: bool, prompt: ?[]const u8, control: ?runtime.Command, fork: bool, w: *std.Io.Writer) !?u8 {
    if (key.len != 0 or interactive or control != null or (prompt == null and !json)) return null;
    if (fork) return error.MissingCredential;
    if (json) {
        try headless.writeStartError(w, error.MissingCredential);
    } else {
        try w.writeAll("SKIP: missing credential; no request sent\n");
        try w.flush();
    }
    return 77;
}

fn status(init: std.process.Init, project: std.Io.Dir, flags: []const []const u8, out: *std.Io.Writer, diagnostic: *?config.CatalogDiagnostic) !u8 {
    const a = init.arena.allocator();
    const cfg = try config.resolve(a, init.io, project, init.environ_map, flags, .{ .purpose = .run, .diagnostic = diagnostic });
    const credential = try config.auth.load(a, init.io, cfg, init.environ_map, null);
    try out.print("{s}\n", .{try selectionText(a, cfg, credential.source)});
    try out.flush();
    return 0;
}

fn providerName(cfg: config.Config) []const u8 {
    return switch (cfg.api) {
        .responses => "Responses",
        .messages => "Messages",
        .chat_completions => |profile| switch (profile) {
            .deepseek => "DeepSeek",
            .glm => "GLM",
            .kimi => "Kimi",
        },
    };
}

/// Format the resolved selection for display without taking the key value.
pub fn selectionText(a: std.mem.Allocator, cfg: config.Config, source: config.auth.Source) ![]const u8 {
    const name = providerName(cfg);
    const label: []const u8 = switch (source) {
        .none => "none",
        .env => |variable| try a.print("env {f}", .{output.safe(variable)}),
        .saved => try a.print("saved ({s})", .{name}),
    };
    return a.print("Model: {f}\nProvider: {s}\nEffort: {s}\nKey: {s}", .{
        output.safe(cfg.settings.model), name, cfg.settings.reasoning_effort, label,
    });
}

fn probe(init: std.process.Init, project: std.Io.Dir, flags: []const []const u8, out: *std.Io.Writer, config_diagnostic: *?config.CatalogDiagnostic) !u8 {
    const cfg = try config.resolve(init.arena.allocator(), init.io, project, init.environ_map, flags, .{ .purpose = .probe, .diagnostic = config_diagnostic });
    const key = (try config.auth.load(init.arena.allocator(), init.io, cfg, init.environ_map, null)).key;
    config.auth.warnHttp(cfg.urls.http, key, cfg.settings.extra_headers);
    if (key.len == 0) {
        try out.print("SKIP: {s} is unset or empty; no gateway request sent\n", .{cfg.settings.api_key_env});
        try out.flush();
        return 77;
    }
    const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
    if (entry.api == null or entry.api == .unknown) std.log.warn("API unconfirmed; assuming Responses", .{});
    var failed = false;
    for ([_]provider.Wire{ .ws, .sse }) |wire| {
        if ((cfg.settings.transport == .ws and wire == .sse) or (cfg.settings.transport == .sse and wire == .ws)) continue;
        const result = provider.run(init.gpa, init.io, .{
            .api = cfg.api,
            .http_url = cfg.urls.http,
            .headers = cfg.settings.extra_headers,
            .user_agent = cli.user_agent,
            .effort = cfg.settings.reasoning_effort,
            .key = key,
            .model = cfg.settings.model,
            .wire = wire,
        }) catch |err| {
            try out.print("{t} FAIL: api={s}; {t}\n", .{ wire, @tagName(cfg.api), err });
            failed = true;
            continue;
        };
        switch (result) {
            .http_status => |s| {
                try out.print("{t} FAIL: api={s}; HTTP {d}\n", .{ wire, @tagName(cfg.api), @backingInt(s) });
                failed = true;
            },
            .completed => |u| {
                try out.print("{t} PASS: api={s}; input={d} cached={?d} output={d}", .{ wire, @tagName(cfg.api), u.input_tokens, u.reads, u.output_tokens });
                if (cfg.api.billsWrites()) try out.print(" writes={?d}", .{u.writes});
                if (cfg.api == .messages) try out.print(" model={s} max_tokens=1 effort={s}", .{ cfg.settings.model, cfg.settings.reasoning_effort });
                try out.writeByte('\n');
            },
        }
    }
    try out.flush();
    return @intFromBool(failed);
}

/// The terminal's width, or 80 when it does not say.
fn columns(io: std.Io, file: std.Io.File) usize {
    var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = (io.operate(.{ .device_io_control = .{
        .file = file,
        .code = std.posix.T.IOCGWINSZ,
        .arg = &size,
    } }) catch return 80).device_io_control;
    return if (rc >= 0 and size.col != 0) size.col else 80;
}

/// A fork may read a live session. Never even probe its journal lock.
fn newest(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, role: ?runtime.Role, fork: bool) !?[]const u8 {
    const path = try config.sessionRoot(a, io, .cwd(), env) orelse return error.MissingDataHome;
    const root = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close(io);
    for (try runtime.inventory.list(a, io, root)) |s| {
        if (role != null and s.role != role) continue;
        if (fork) {
            // A copy has a journal well before it has a verified publication.
            if (s.complete and runtime.inventory.validId(s.id)) return s.id;
            continue;
        }
        const dir = root.openDir(io, s.id, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        if (!try runtime.inventory.running(io, dir)) return s.id;
    }
    return null;
}

test "startup rejects incomplete pricing only for a hard cost cap" {
    const t = std.testing;
    const kimi: provider.transport.Api = .{ .chat_completions = .kimi };
    const cap: config.Limits = .{ .hard = true, .max_cost_microusd = 1 };
    const base: RunPrice = .{ .input = 4, .output = 8 };
    try t.expectError(error.CostUnenforceable, startupPrice(kimi, base, cap));
    try t.expectError(error.CostUnenforceable, startupPrice(.responses, null, cap));
    try t.expectEqual(null, try startupPrice(kimi, base, .{ .max_cost_microusd = 1 }));
    try t.expectEqual(null, try startupPrice(kimi, base, .{ .hard = true }));
    try t.expectEqualDeep(base, try startupPrice(.responses, base, cap));
    const free_writes: RunPrice = .{ .input = 4, .output = 8, .cache_write = 0 };
    try t.expectEqualDeep(free_writes, try startupPrice(kimi, free_writes, cap));
}

test "worker key must be present, nonempty and different from the parent" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try t.expectError(error.InvalidConfig, workerKey(&env, "PARENT", "fixture", "SOURCE"));
    try env.put("SOURCE", "");
    try t.expectError(error.InvalidConfig, workerKey(&env, "PARENT", "fixture", "SOURCE"));
    try env.put("SOURCE", "fixture");
    try t.expectError(error.SameWorkerKey, workerKey(&env, "PARENT", "fixture", "SOURCE"));
    try env.put("SOURCE", "distinct");
    try t.expectEqualStrings("distinct", (try workerKey(&env, "PARENT", "fixture", "SOURCE")).?);
}

test "an inherited worker key never authorizes another generation" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("HANU_WORKER_KEY", "fixture");
    try t.expect(try workerKey(&env, "PARENT", "fixture", null) == null);
    try t.expect(try workerKey(&env, "HANU_WORKER_KEY", "fixture", "SOURCE") == null);
    try env.put("SOURCE", "other");
    try t.expect(try workerKey(&env, "HANU_WORKER_KEY", "fixture", "SOURCE") == null);
}

test "missing credential is one schema-2 start error for prompt and idle JSON" {
    const t = std.testing;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    for ([_]?[]const u8{ null, "hi" }) |prompt| {
        out.clearRetainingCapacity();
        const code = (try checkCredential("", false, true, prompt, null, false, &out.writer)).?;
        try t.expectEqual(77, code);
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\n"));
        const row = try std.json.parseFromSlice(std.json.Value, t.allocator, text, .{});
        defer row.deinit();
        const failure = row.value.object.get("start_error").?.object;
        try t.expectEqual(2, failure.get("schema").?.integer);
        try t.expectEqualStrings("MissingCredential", failure.get("code").?.string);
    }
}

test "a /resume relaunch refuses a launch directory that now maps to another project" {
    const t = std.testing;
    try t.expect(sameProject("aaaa", "/data/hanu/sessions/aaaa"));
    try t.expect(!sameProject("aaaa", "/data/hanu/sessions/bbbb"));
    try t.expect(!sameProject("aaaa", null));
}

test "a start without the relaunch's project is never refused" {
    const t = std.testing;
    try t.expect(sameProject(null, "/data/hanu/sessions/aaaa"));
    try t.expect(sameProject(null, null));
}

test "parsed launch flags reach /resume relaunch argv without the old session or fork" {
    if (!@import("features").tui) return error.SkipZigTest;
    const relaunch = @import("tui").relaunch;
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var out: std.Io.Writer = .failing;
    var err: std.Io.Writer = .failing;
    const args: []const []const u8 = &.{ "hanu", "-C", "rel", "--retry-max-delay-ms", "500", "--no-store", "--resume", "old", "--fork" };
    const parsed = switch (try cli.start(a, args, true, &out, &err)) {
        .run => |p| p,
        .exit => return error.TestUnexpectedResult,
    };
    // Match the Carry that main passes to tui.run after entering -C.
    const carry: relaunch.Carry = .{ .moved = parsed.cwd != null, .flags = parsed.flags };
    const got = try relaunch.argv(a, "/opt/hanu", "/work/rel", carry, "next", null, "bbbb");
    const want: []const []const u8 = &.{ "/opt/hanu", "-C", "/work/rel", "--retry-max-delay-ms", "500", "--no-store", "--resume", "next", "--resume-project", "bbbb" };
    try t.expectEqualDeep(want, got);
}

test "the held HTTP key warning fits a 4096-byte destination" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const prefix = "http://example.test/";
    const path: [4096 - prefix.len - "/responses".len]u8 = @splat('x');
    const urls = try provider.transport.endpoints(ar.allocator(), prefix ++ path, .responses);
    try t.expectEqual(4096, urls.http.len);

    var h: Held = .{ .on = true };
    try t.expect(h.keep(.warn, .default, "HTTP sends the gateway key unencrypted to {s}", .{urls.http}));
    const line = &h.lines[0];
    try t.expect(std.mem.endsWith(u8, line.text[0..line.len], urls.http));
}

test "an interactive start keeps warnings for the TUI, bounded, and counts the rest" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Notice = struct { level: std.log.Level, text: []const u8 };
    var h: Held = .{ .on = true };
    try t.expect(h.keep(.warn, .default, "API unconfirmed; assuming {s}", .{"Responses"}));
    const long: [Held.line_limit + 1]u8 = @splat('x');
    try t.expect(h.keep(.err, .vaxis, "{s}", .{&long}));
    for (0..16) |i| try t.expect(h.keep(.warn, .default, "line {d}", .{i}));
    const lines = try h.take(Notice, a);
    try t.expectEqual(17, lines.len);
    try t.expectEqualDeep(Notice{ .level = .warn, .text = "warning: API unconfirmed; assuming Responses" }, lines[0]);
    try t.expectEqual(.err, lines[1].level);
    try t.expectEqualStrings("error(vaxis): " ++ long[0 .. Held.line_limit - "error(vaxis): ".len], lines[1].text);
    try t.expectEqualStrings("warning: line 13", lines[15].text);
    try t.expectEqualDeep(Notice{ .level = .warn, .text = "warning: 2 more log lines dropped" }, lines[16]);
    // Holding goes on: a line logged after this take shows in the next.
    try t.expectEqual(0, (try h.take(Notice, a)).len);
    try t.expect(h.keep(.warn, .vaxis, "late", .{}));
    try t.expectEqualStrings("warning(vaxis): late", (try h.take(Notice, a))[0].text);
}

test "an exit before the TUI starts writes the kept lines to stderr in order" {
    const t = std.testing;
    var h: Held = .{ .on = true };
    try t.expect(h.keep(.warn, .default, "API unconfirmed; assuming Responses", .{}));
    try t.expect(h.keep(.err, .default, "no session to continue in this directory", .{}));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    h.flush(&w);
    try t.expectEqualStrings("warning: API unconfirmed; assuming Responses\nerror: no session to continue in this directory\n", w.buffered());
    // Anything later, such as a returned error, goes straight to stderr.
    try t.expect(!h.on and !h.keep(.err, .default, "late", .{}));
}

test "headless runs, other commands and a redirected stderr log straight to stderr" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { argv: []const []const u8, tty: bool, stderr_tty: bool = true, holds: bool };
    for ([_]Case{
        .{ .argv = &.{"hanu"}, .tty = true, .holds = true },
        .{ .argv = &.{"hanu"}, .tty = true, .stderr_tty = false, .holds = false },
        .{ .argv = &.{ "hanu", "-p", "x" }, .tty = true, .holds = false },
        .{ .argv = &.{ "hanu", "--json-events" }, .tty = true, .holds = false },
        .{ .argv = &.{ "hanu", "session", "list" }, .tty = true, .holds = false },
    }) |case| {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const parsed = (try cli.start(a, case.argv, case.tty, &w, &w)).run;
        try t.expectEqual(case.holds, holdsLog(parsed, case.tty, case.stderr_tty));
    }
    var h: Held = .{};
    try t.expect(!h.keep(.warn, .default, "API unconfirmed; assuming Responses", .{}));
}

test "app assembles the headless frontend and runtime" {
    _ = cli;
    _ = objects;
    _ = output;
    _ = @import("headless");
    _ = @import("hanu_runtime");
}

test "-C with --fork refuses another worktree even when .git is a file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDirPath(t.io, "repo/.git");
    try tmp.dir.createDirPath(t.io, "repo/sub");
    try tmp.dir.createDirPath(t.io, "repo/other/deep");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/other/.git", .data = "gitdir: ../.git/worktrees/other" });
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const sub = try tmp.dir.realPathFileAlloc(t.io, "repo/sub", a);
    const other = try tmp.dir.realPathFileAlloc(t.io, "repo/other/deep", a);
    try t.expectEqual(null, try foreignWorktree(t.io, sub, repo));
    try t.expectEqualStrings(repo, (try foreignWorktree(t.io, sub, other)).?);
    try t.expectEqualStrings(try tmp.dir.realPathFileAlloc(t.io, "repo/other", a), (try foreignWorktree(t.io, other, repo)).?);
}

test "status identifies the running provider and key source" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"chat_completions","profile":"glm"}}}
    });
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "m" }, .run);
    const lookup: config.auth.Lookup = .{ .get = struct {
        fn get(_: ?*anyopaque, _: config.Config) !?[]const u8 {
            return "fixture-saved";
        }
    }.get };
    const saved = try config.auth.resolve(cfg, &env, lookup);
    const text = try selectionText(a, cfg, saved.source);
    try t.expectEqualStrings("Model: m\nProvider: GLM\nEffort: high\nKey: saved (GLM)", text);
    try env.put("HANU_API_KEY", "fixture-live");
    const live = try config.auth.resolve(cfg, &env, lookup);
    const next = try selectionText(a, cfg, live.source);
    try t.expect(std.mem.endsWith(u8, next, "Key: env HANU_API_KEY"));
}

test "fork removes the recovered copy if writing the start event fails" {
    // Calling runAgent directly would instantiate the real TUI against libvaxis's test TTY.
    if (@import("features").tui) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_API_KEY", "fixture");
    try env.put("HANU_MODEL", "m");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"api":"responses"}}}
    });
    const init: std.process.Init = .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{} } },
        .arena = &ar,
        .gpa = t.allocator,
        .io = t.io,
        .environ_map = &env,
        .preopens = .empty,
    };
    var messages: std.Io.Writer.Allocating = .init(a);
    var source: Launch = .{};
    var diagnostic: ?config.CatalogDiagnostic = null;
    try t.expectEqual(0, try runAgent(init, tmp.dir, .{ .new_id = "source" }, false, &messages.writer, &messages.writer, &source, &diagnostic));

    // The JSON start event follows recovery but precedes the startup commit.
    var prefix: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&prefix);
    var launch: Launch = .{};
    const args: cli.Args = .{ .session = "source", .fork = true, .new_id = "copy", .json = true };
    try t.expectError(error.WriteFailed, runAgent(init, tmp.dir, args, false, &out, &messages.writer, &launch, &diagnostic));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "{\"start\":"));
    try t.expect(!launch.started);
    const sessions = (try config.sessionRoot(a, t.io, tmp.dir, &env)).?;
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, try a.print("{s}/copy", .{sessions}), .{}));
    _ = try tmp.dir.statFile(t.io, try a.print("{s}/source/session.jsonl", .{sessions}), .{});
}

test "NOFILE fallback preserves hard, never lowers soft and stops at the kernel ceiling" {
    const Sim = struct {
        limit: std.posix.rlimit,
        ceiling: u64,
        calls: usize = 0,

        fn apply(self: *@This(), limit: std.posix.rlimit) bool {
            std.debug.assert(limit.max == self.limit.max and limit.cur > self.limit.cur);
            self.calls += 1;
            if (limit.cur > self.ceiling) return false;
            self.limit = limit;
            return true;
        }
    };
    for ([_]u64{ 256, 10233, 65535 }) |ceiling| {
        var sim: Sim = .{ .limit = .{ .cur = 256, .max = 65535 }, .ceiling = ceiling };
        raiseSoft(sim.limit, &sim);
        try std.testing.expectEqual(ceiling, sim.limit.cur);
        try std.testing.expect(sim.calls <= 17);
        sim.limit.cur = sim.limit.max;
        sim.calls = 0;
        raiseSoft(sim.limit, &sim);
        try std.testing.expectEqual(0, sim.calls);
    }
}

const NoFile = struct {
    fn apply(_: @This(), limit: std.posix.rlimit) bool {
        std.posix.setrlimit(.NOFILE, limit) catch return false;
        return true;
    }
};

fn raiseSoft(limit: std.posix.rlimit, setter: anytype) void {
    if (limit.cur >= limit.max) return;
    var next = limit;
    next.cur = limit.max;
    if (setter.apply(next)) return;
    // Darwin can reject an infinite hard limit as a soft value. Never
    // replace the hard field with the kernel's per-process ceiling.
    var lo = limit.cur;
    var hi: std.posix.rlim_t = @min(limit.max - 1, std.math.maxInt(std.posix.fd_t));
    while (lo < hi) {
        next.cur = lo + (hi - lo + 1) / 2;
        if (setter.apply(next)) lo = next.cur else hi = next.cur - 1;
    }
}

fn raiseDescriptors() !void {
    const old = try std.posix.getrlimit(.NOFILE);
    if (old.cur == old.max) return;
    raiseSoft(old, NoFile{});
    const actual = try std.posix.getrlimit(.NOFILE);
    if (actual.cur != actual.max) std.log.warn("RLIMIT_NOFILE: using soft limit {d}, hard limit {d}", .{ actual.cur, actual.max });
}
