//! Resolve the launch directory and session, then transfer startup ownership to the frontend.
const std = @import("std");
const config = @import("config");
const launch_model = @import("launch_model.zig");
const headless = @import("headless");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const output = @import("output.zig");

const startup = @import("startup_log.zig");
pub const Issue = runtime.inventory.Issue;

// A child cannot infer this from its environment: the source variable is always filtered.
const withheld = "HANU_AGENT_WORKER_KEY_WITHHELD";

pub fn missingCredential(a: std.mem.Allocator, cfg: config.Config, env: *const std.process.Environ.Map) ![]const u8 {
    if (config.auth.nested(env)) {
        if (env.contains(withheld) or cfg.settings.providerName() != null) return a.print("{s}: no gateway request sent; {f} is unset or empty; worker keys are for the flat gateway only", .{ launch_model.providerName(cfg), output.safe(cfg.settings.api_key_env) });
        return a.print("{s}: no gateway request sent; set worker_api_key_env to the variable that holds the worker key and restart Hanu", .{launch_model.providerName(cfg)});
    }
    return a.print("{s}: no gateway request sent; run hanu setup, or export {f} with your API key and restart Hanu", .{ launch_model.providerName(cfg), output.safe(cfg.settings.api_key_env) });
}

/// Format the resolved selection for display without taking the key value.
pub fn selection(a: std.mem.Allocator, cfg: config.Config, source: config.auth.Source) !struct { provider: []const u8, key_source: []const u8 } {
    const name = launch_model.providerName(cfg);
    const label: []const u8 = switch (source) {
        .none => "none",
        .env => |variable| try a.print("env {f}", .{output.safe(variable)}),
        .saved => try a.print("saved ({s})", .{name}),
    };
    return .{ .provider = name, .key_source = label };
}

fn runningStatus(arena: std.mem.Allocator, cfg: config.Config, source: config.auth.Source) !@import("tui").Status.Data {
    const display = try selection(arena, cfg, source);
    var sources: std.ArrayList([]const u8) = .empty;
    for (cfg.settings.sources) |winner| {
        for (sources.items) |seen| {
            if (std.mem.eql(u8, seen, @tagName(winner))) break;
        } else try sources.append(arena, @tagName(winner));
    }
    const names = try arena.alloc([]const u8, cfg.settings.mcp_servers.len);
    for (cfg.settings.mcp_servers, names) |server, *name| name.* = server.name;
    return .{
        .provider = display.provider,
        .key_source = display.key_source,
        .servers = try std.mem.join(arena, ", ", names),
        .sources = try std.mem.join(arena, ", ", sources.items),
    };
}

test "rendered Status rows show the key source without a single credential byte" {
    if (!@import("features").tui) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    // Every byte is distinct from the labels and public values in this fixture.
    const key = "!@#$%^&*~";
    try env.put("HANU_API_KEY", key);
    const route = try config.gateway(a, t.io, tmp.dir, &env, &.{}, .run, true);
    const cfg = route.cfg;
    const credential = route.credential;
    try t.expectEqualStrings(key, credential.key);
    const status = try runningStatus(a, cfg, credential.source);
    const rows = try @import("tui").Status.lines(a, 56, .{ .status = status, .model = cfg.settings.model });
    var found_source = false;
    for (rows) |row| {
        for (row) |part| {
            try t.expect(std.mem.findAny(u8, part.text, key) == null);
            if (std.mem.eql(u8, part.text, "env HANU_API_KEY")) found_source = true;
        }
    }
    try t.expect(found_source);
}

pub fn enter(init: std.process.Init, parsed: cli.Args, path: []const u8, out: *std.Io.Writer) !?u8 {
    const arena = init.arena.allocator();
    // Everything below (config, prompt, sessions, bash) starts from this directory.
    const dir = std.Io.Dir.cwd().openDir(init.io, path, .{}) catch |err| {
        const msg = try arena.print("cannot enter directory '{f}': {t}", .{ output.safe(path), err });
        return try reportFailure(parsed.json, out, err, try sourceMessage(arena, parsed, parsed.session, msg));
    };
    defer dir.close(init.io);
    if (parsed.fork) {
        const from = std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena) catch |err| return try startFailure(parsed.json, out, err);
        const to = dir.realPathFileAlloc(init.io, ".", arena) catch |err| return try startFailure(parsed.json, out, err);
        if (foreignWorktree(init.io, from, to) catch |err| return try startFailure(parsed.json, out, err)) |worktree| {
            // Resolve -c here, before changing directory, only for the handoff hint.
            var found: usize = 0;
            const sid = if (parsed.session) |want|
                resolve(arena, init.io, parsed, config.sessionRoot(arena, init.io, .cwd(), init.environ_map) catch null, want, &found) catch null
            else
                newest(arena, init.io, init.environ_map, parsed.role, true, false) catch null;
            const hint = if (sid) |id| try arena.print("Export a handoff (hanu session export {s} -f md) and start a new session there.", .{id}) else "Start a new session there.";
            const msg = try arena.print("--fork stays in DIR's project; you are in worktree {f}. {s}", .{ output.safe(worktree), hint });
            return try reportFailure(parsed.json, out, error.CrossWorktree, msg);
        }
    }
    std.process.setCurrentDir(init.io, dir) catch |err| return try startFailure(parsed.json, out, err);
    return null;
}

pub fn foreignWorktree(io: std.Io, from: []const u8, to: []const u8) !?[]const u8 {
    const original = try runtime.worktreeRoot(io, from) orelse return null;
    const target = try runtime.worktreeRoot(io, to) orelse return original;
    return if (std.mem.eql(u8, original, target)) null else original;
}

// Only the frontend knows when startup ends. After that, even a failed
// turn or a broken output stream must leave the session recoverable.
pub const Launch = struct {
    sid: ?[]const u8 = null,
    started: bool = false,
    storing: bool = false,
    /// The terminal's background, from the setup that ran first.
    background: if (@import("features").tui) ?@import("tui").theme.Background else void = if (@import("features").tui) null else {},
};

pub fn runAgent(init: std.process.Init, project: std.Io.Dir, parsed: cli.Args, tty: bool, out: *std.Io.Writer, err_writer: *std.Io.Writer, launch: *Launch, config_diagnostic: *?config.models.CatalogDiagnostic) !u8 {
    const arena = init.arena.allocator();
    const asked = if (parsed.cont) (try newest(arena, init.io, init.environ_map, parsed.role, parsed.fork, true)) orelse {
        return reportFailure(parsed.json, out, error.SessionNotFound, "no session to continue in this directory; 'hanu session list' shows them");
    } else parsed.session;
    launch.sid = asked;
    const prompt = parsed.prompt;
    const json = parsed.json;
    const interactive = runsTui(parsed, tty);
    const control = if (!interactive and prompt != null) runtime.control(prompt.?) catch |err| {
        if (err != error.InvalidCommand) return err;
        var words = std.mem.tokenizeAny(u8, prompt.?, &std.ascii.whitespace);
        const verb = words.next().?;
        if (std.mem.eql(u8, verb, "/branch")) return reportFailure(json, out, err, "InvalidCommand: usage: /branch NAME [ID]; NAME is 1 to 96 ASCII letters, digits or - . _ /");
        return reportFailure(json, out, err, try arena.print("InvalidCommand: invalid arguments for '{f}'", .{output.safe(verb)}));
    } else null;
    if (control != null and parsed.images.len != 0) return reportFailure(json, out, error.InvalidCommand, "--image needs a prompt, not a command");
    var image_path: []const u8 = "";
    const images = readImages(arena, init.io, parsed.images, &image_path) catch |err| {
        const why = switch (err) {
            error.ImageTooLarge => "larger than 10 MiB",
            error.TooManyImageBytes => "larger than 16 MiB together with the images before it",
            error.UnsafeFile => "not a regular file",
            error.UnsupportedImage => "not a PNG or JPEG file",
            else => @errorName(err),
        };
        return reportFailure(json, out, err, try arena.print("image '{f}': {s}", .{ output.safe(image_path), why }));
    };
    const session_root = if (asked != null) try config.sessionRoot(arena, init.io, project, init.environ_map) else null;
    if (!sameProject(parsed.resume_project, session_root)) {
        const msg = "this directory no longer leads to the project /resume checked; run hanu --resume from the session's own directory";
        return reportFailure(json, out, error.ProjectMoved, try sourceMessage(arena, parsed, asked, msg));
    }
    const has_tui = @import("features").tui;
    const cwd = try project.realPathFileAlloc(init.io, ".", arena);
    var found: usize = 0;
    const session = if (asked) |want| try resolve(arena, init.io, parsed, session_root, want, &found) orelse {
        if (found > 1) return reportFailure(json, out, error.AmbiguousSession, try arena.print("{d} sessions are named '{f}'; --resume needs an ID", .{ found, output.safe(want) }));
        const msg = try arena.print("no session {f} in this project ({f}); --resume takes an ID or a unique name, and 'hanu session list' shows IDs and names; sessions are stored per project, so resume from the directory the session ran in", .{ output.safe(want), output.safe(cwd) });
        try err_writer.print("hanu: {s}\n", .{msg});
        try err_writer.flush();
        if (json) try headless.writeStartMessage(out, error.SessionNotFound, msg);
        return headless.startCode(error.SessionNotFound);
    } else null;
    launch.sid = session;
    const resumed = if (session) |sid| try std.Io.Dir.openDirAbsolute(init.io, try std.Io.Dir.path.join(arena, &.{ session_root.?, sid }), .{ .follow_symlinks = false }) else null;
    defer if (resumed) |d| d.close(init.io);
    const prior = if (resumed) |d| try runtime.inspectLaunch(init.gpa, arena, init.io, d, parsed.role) else null;
    const identity: runtime.Identity = if (prior) |r| r.identity else .{ .role = parsed.role orelse .agent };
    const last = if (prior) |r| r.last else null;
    const gateway = config.gateway(arena, init.io, project, init.environ_map, parsed.flags, .{
        .purpose = .run,
        .diagnostic = config_diagnostic,
        .last = last,
        .interactive = interactive,
    }, interactive or json or (prompt != null and control == null)) catch |err| {
        if (err != error.ProviderRemoved) return err;
        const msg = try arena.print("session {s}: provider for {f} changed or was removed; choose a model with --model", .{ session.?, output.safe(last.?.model) });
        return reportFailure(json, out, err, msg);
    };
    const cfg = gateway.cfg;
    const rsi_enabled = cfg.settings.rsi.mode != .off;
    if (!rsi_enabled and parsed.prompt_overlay != null) {
        const msg = "RSI is disabled (rsi.mode = off); enable rsi.mode=manual or pass --rsi-mode manual";
        return reportFailure(json, out, error.RsiDisabled, if (json) msg else "RsiDisabled: " ++ msg);
    }
    const prompt_overlay: ?config.prompt_overlay.Overlay = if (parsed.prompt_overlay) |overlay_path| blk: {
        const ov = config.prompt_overlay.load(arena, init.io, project, overlay_path, identity.role) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const why = switch (err) {
                error.UnsafePath => "unsafe path (empty, NUL, or '..' is forbidden)",
                error.UnsafeFile => "not a safe regular file (symlinks, special files, and escaping paths are forbidden)",
                error.FileNotFound => "file not found",
                error.FileChanged => "file changed while being read",
                error.OverlayTooLarge => "exceeds 8 KiB limit",
                error.UnsupportedOverlayVersion => "unsupported overlay schema version (expected 1)",
                error.IncompatibleOverlayVersion => "base_prompt_version does not match this Hanu build",
                error.OverlayRoleMismatch => "overlay role does not match the active session role",
                error.DuplicateOverlayRuleId => "duplicate rule id",
                error.InvalidOverlay => "invalid prompt overlay JSON or schema",
                else => @errorName(err),
            };
            const msg = try arena.print("prompt overlay '{f}': {s}", .{ output.safe(overlay_path), why });
            return reportFailure(json, out, err, try sourceMessage(arena, parsed, session, msg));
        };
        if (ov.exceedsAdvisoryLimit()) {
            startup.log(.warn, .default, "prompt overlay '{f}' rule text is {d} bytes (advisory target <= {d} bytes)", .{
                output.safe(overlay_path),
                ov.textBytes(),
                config.prompt_overlay.advisory_text_bytes,
            });
        }
        break :blk ov;
    } else null;
    const limits: config.Limits = if (parsed.print_once or json) config.runLimits(init.environ_map, parsed.limits) catch |err| {
        if (err == error.BudgetExhausted) return err;
        const msg = try arena.print("invalid value for {s}", .{@errorName(err)});
        return reportFailure(json, out, error.InvalidRunLimit, try sourceMessage(arena, parsed, session, msg));
    } else .{};
    const run_purpose = config.runPurpose(init.environ_map, parsed.run_purpose) catch |err| {
        const msg = "invalid value for HANU_RUN_PURPOSE: use normal, eval or rsi";
        return reportFailure(json, out, err, try sourceMessage(arena, parsed, session, msg));
    };
    const data_root = try config.dataRoot(arena, init.environ_map);
    const project_key_buf = try config.projectKey(arena, init.io, project);
    const project_key = try arena.dupe(u8, &project_key_buf);
    const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
    const price = launch_model.startupPrice(cfg.api, entry.price, limits) catch |err| {
        const field = if (entry.price == null) "price" else "price.cache_write";
        const msg = try arena.print("{t}: set {s} for this model in models.json", .{ err, field });
        return reportFailure(json, out, err, msg);
    };
    const advisor: config.advisor.Override = if (identity.role == .advisor) try config.advisor.load(arena, init.io, cfg.home) else .{};
    const credential = gateway.credential;
    const key = credential.key;
    config.auth.warnHttp(cfg.urls.http, key, cfg.settings.extra_headers);
    const hint = if (key.len == 0) try missingCredential(arena, cfg, init.environ_map) else "";
    if (key.len == 0 and !interactive and control == null and (prompt != null or json)) {
        if (parsed.fork) return reportFailure(json, out, error.MissingCredential, try sourceMessage(arena, parsed, session, hint));
        return skipCredential(hint, json, if (json) out else err_writer);
    }
    const idx = if (identity.role == .advisor) try config.skills.advisor(arena, init.io, cfg.home) else try config.skills.scan(arena, init.io, project, cfg.settings.skills_dirs, cfg.home);
    const lines = try idx.forPrompt(arena);
    const worker = gateway.worker catch |err| {
        const msg = switch (err) {
            error.SameWorkerKey => "worker key equals the parent key",
            error.InvalidConfig => "worker key is unset or empty",
        };
        if (parsed.fork) return reportFailure(json, out, error.InvalidConfig, try sourceMessage(arena, parsed, session, msg));
        std.log.err("InvalidConfig: {s}", .{msg});
        if (json) try headless.writeStartMessage(out, error.InvalidConfig, msg);
        return 1;
    };
    const private = try cfg.settings.credentialNames(arena, if (prior) |r| r.names else &.{});
    var base = try runtime.baseEnvironment(arena, init.environ_map, private);
    if (entry.api == null or entry.api == .unknown) startup.apiUnconfirmed();
    const creating = session == null or parsed.fork;
    const id = if (creating) parsed.new_id orelse try runtime.inventory.newId(arena, init.io) else session.?;
    launch.sid = id;
    const sessions = cfg.session_root orelse return error.MissingDataHome;
    const root = if (creating) std.Io.Dir.cwd().createDirPathOpen(init.io, sessions, .{ .permissions = .fromMode(0o700) }) catch |err| return notStarted(arena, parsed, session, sessions, out, err) else null;
    defer if (root) |d| d.close(init.io);
    if (root) |d| d.createDir(init.io, id, .fromMode(0o700)) catch |err| {
        if (err != error.PathAlreadyExists) return notStarted(arena, parsed, session, sessions, out, err);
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
    if (creating) if (parsed.name) |name| runtime.inventory.writeName(init.io, dir, name) catch |err| return notStarted(arena, parsed, session, sessions, out, err);
    if (parsed.fork) {
        var failure: runtime.ForkFailure = .{};
        runtime.fork(init.gpa, init.io, resumed.?, session.?, dir, &failure) catch |err| {
            const cause = switch (err) {
                error.UnsettledEffects => "source has unsettled effects; settle or /ack-effects in the source first",
                error.ArchiveSizeMismatch => try arena.print("ArchiveSizeMismatch: {f}", .{output.safe(failure.path[0..failure.len])}),
                else => if (Issue.from(err)) |why| why.text() else @errorName(err),
            };
            const msg = try arena.print("cannot fork session {s} into {s}: {s}", .{ session.?, id, cause });
            return reportFailure(json, out, err, msg);
        };
    }
    const opts: runtime.Options = .{
        .missing_credential = hint,
        .background = cfg.settings.background,
        .record_files = true,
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
        .provider_name = cfg.settings.providerName(),
        .price = price,
        .limits = limits,
        .parent_ledger = if (interactive) null else init.environ_map.get("HANU_AGENT_LEDGER"),
        .parent_run = if (interactive) null else init.environ_map.get("HANU_AGENT_RUN"),
        .context_window = cfg.settings.context_window,
        .max_tokens = entry.max_tokens,
        .context_budget = cfg.settings.context_budget,
        .session_id = id,
        .storing = &launch.storing,
        .reasoning_effort = cfg.settings.reasoning_effort,
        .levels = entry.allowedEfforts(),
        .store = cfg.settings.store,
        .skills = lines,
        .identity = identity,
        .expected_head = if (prior) |r| r.head else null,
        .private_env = private,
        .self_exe = std.process.executablePathAlloc(init.io, arena) catch null,
        .worker_env = switch (worker) {
            .none => &.{},
            .withheld => &.{.{ .key = withheld, .value = "1" }},
            .delegated => |value| &.{
                .{ .key = "HANU_MODEL", .value = cfg.settings.model },
                .{ .key = "HANU_BASE_URL", .value = cfg.urls.base },
                .{ .key = "HANU_API_KEY_ENV", .value = "HANU_WORKER_KEY" },
                .{ .key = "HANU_WORKER_KEY", .value = value },
            },
        },
        .advisor_text = advisor.text,
        .replace_advisor = advisor.replace,
        .data_root = data_root,
        .project_key = project_key,
        .base_url = cfg.urls.base,
        .run_purpose = run_purpose,
        .rsi_mode = cfg.settings.rsi.mode,
        .prompt_overlay = prompt_overlay,
    };
    if (has_tui and interactive) {
        const cache_dir = try cfg.openCacheDir(init.io);
        defer if (cache_dir) |cache| cache.close(init.io);
        const settings: @import("settings.zig") = .{
            .gpa = init.gpa,
            // The next start, without what a relaunch chose for this session.
            .source = .{ .io = init.io, .project = project, .env = init.environ_map, .flags = parsed.carry },
            .config_dir = cfg.config_dir,
        };
        const models: @import("selection.zig") = .{ .settings = &settings, .launch = &cfg, .saved_key = credential.source == .saved };
        const code = @import("tui").run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, .{
            .config = settings.service(),
            .selection = models.service(),
            .display = .{ .requested = @tagName(cfg.settings.tui), .source = @tagName(cfg.settings.sources[comptime config.schema.keyIndex("tui")]) },
            .status = try runningStatus(arena, cfg, credential.source),
            .theme = cfg.settings.theme,
            .background = launch.background,
            .symbols = cfg.settings.symbols,
            .notify = cfg.settings.notify,
            .language = cfg.settings.language.?,
            .started = &launch.started,
            .config_dir = cfg.config_dir,
            .cache_dir = cache_dir,
            .home = cfg.home,
            .pick = parsed.pick,
            .chosen = .{ .model = parsed.resume_choice.model != null, .effort = parsed.resume_choice.effort != null },
            .scratch_root = if (session == null and parsed.new_id == null) root else null,
            .take_log = startup.takeLog,
            .flush_log = startup.flushLog,
        }, out, .{ .moved = parsed.cwd != null, .flags = parsed.carry }) catch |err| {
            if (launch.storing) return notStarted(arena, parsed, session, sessions, out, err);
            if (err != error.InvalidTheme) return err;
            const msg = try arena.print("InvalidTheme: cannot load theme '{f}'; choose another with --theme, HANU_THEME or hanu config set theme", .{output.safe(cfg.settings.theme)});
            return reportFailure(json, out, err, try sourceMessage(arena, parsed, id, msg));
        };
        try out.flush();
        return code;
    }
    return headless.run(init.gpa, init.io, dir, &base, cwd, opts, .{
        .version = @import("features").version,
        .resumed = session != null,
        .forked_from = if (parsed.fork) session else null,
        .started = &launch.started,
        .prompt = prompt,
        .images = images,
        .json = json,
        .heartbeat_ms = parsed.heartbeat_ms,
        .heartbeat_fd = if (json) std.Io.File.stdout().handle else std.Io.File.stderr().handle,
        .handoff = parsed.handoff,
        .handoff_dir = parsed.handoff_dir,
        .handoff_note = cfg.settings.handoff_note,
        .out = out,
        .err = err_writer,
    }) catch |err| if (launch.storing) notStarted(arena, parsed, session, sessions, out, err) else err;
}

/// Check the size of every file before reading any. On failure `at` names the file.
fn readImages(a: std.mem.Allocator, io: std.Io, paths: []const []const u8, at: *[]const u8) ![]const []const u8 {
    const images = try a.alloc([]u8, paths.len);
    const sizes = try a.alloc(usize, paths.len);
    var files: std.ArrayList(std.Io.File) = try .initCapacity(a, paths.len);
    defer for (files.items) |file| file.close(io);
    var room: usize = runtime.Image.max_replay;
    for (paths, sizes) |path, *size| {
        at.* = path;
        const file = try config.files.follow(io, .cwd(), path);
        files.appendAssumeCapacity(file);
        const length = try file.length(io);
        if (length > runtime.Image.max_bytes) return error.ImageTooLarge;
        size.* = @intCast(length);
        room = std.math.sub(usize, room, size.*) catch return error.TooManyImageBytes;
    }
    for (paths, files.items, sizes, images) |path, file, size, *bytes| {
        at.* = path;
        bytes.* = try a.alloc(u8, size);
        if (try file.readPositionalAll(io, bytes.*, 0) != size) return error.FileChanged;
        if (runtime.Image.typeOf(bytes.*) == null) return error.UnsupportedImage;
    }
    return images;
}

/// Whether this run starts the TUI; `tty` already folds in a build without it.
pub fn runsTui(parsed: cli.Args, tty: bool) bool {
    return tty and !parsed.print_once and !parsed.json;
}

/// Whether this launch holds its log lines for the TUI: only when stderr is
/// a terminal too, so `hanu 2>hanu.log` still logs as it goes.
pub fn holdsLog(parsed: cli.Args, tty: bool, stderr_tty: bool) bool {
    return stderr_tty and (parsed.action == .run or parsed.action == .setup) and runsTui(parsed, tty);
}

/// Whether this launch resolves to `want`, the project /resume checked
/// before it started this process, which a directory replaced since would
/// not. Any other start has nothing to check.
pub fn sameProject(want: ?[]const u8, session_root: ?[]const u8) bool {
    const project = want orelse return true;
    const root = session_root orelse return false;
    return std.mem.eql(u8, project, std.Io.Dir.path.basename(root));
}

/// Report a failure to create the session in `sessions`.
fn notStarted(arena: std.mem.Allocator, parsed: cli.Args, source: ?[]const u8, sessions: []const u8, out: *std.Io.Writer, err: anyerror) !u8 {
    const msg = try arena.print("cannot start a session in {f}: {t}", .{ output.safe(sessions), err });
    return reportFailure(parsed.json, out, err, try sourceMessage(arena, parsed, source, msg));
}

fn sourceMessage(arena: std.mem.Allocator, parsed: cli.Args, sid: ?[]const u8, msg: []const u8) ![]const u8 {
    if (parsed.fork and sid != null) return arena.print("session {s}: {s}", .{ sid.?, msg });
    return msg;
}

pub fn sessionFailure(arena: std.mem.Allocator, id: []const u8, json: bool, out: *std.Io.Writer, err: anyerror) !u8 {
    const msg = if (err == error.SessionRunning)
        try arena.print("session {s} is running in another process", .{id})
    else if (Issue.from(err)) |why|
        switch (why) {
            .damaged, .checksum => try arena.print("session {s} cannot be resumed: {s}; 'hanu session export {s}' prints what is still readable", .{ id, why.text(), id }),
            .version, .denied => try arena.print("session {s} cannot be resumed: {s}", .{ id, why.text() }),
        }
    else
        try arena.print("session {s}: {t}", .{ id, err });
    return reportFailure(json, out, err, msg);
}

pub fn reportFailure(json: bool, out: *std.Io.Writer, err: anyerror, msg: []const u8) !u8 {
    startup.log(.err, .default, "{s}", .{msg});
    if (json) try headless.writeStartMessage(out, err, msg);
    return headless.startCode(err);
}

pub fn reportCatalogFailure(json: bool, out: *std.Io.Writer, stderr: *std.Io.Writer, err: anyerror, diagnostic: config.models.CatalogDiagnostic) !u8 {
    // Keep JSON backslash escapes intact while escaping terminal control characters.
    var parts = std.mem.splitScalar(u8, diagnostic.escaped, '\\');
    try stderr.print("hanu: {f}", .{output.safe(parts.first())});
    while (parts.next()) |part| try stderr.print("\\{f}", .{output.safe(part)});
    try stderr.writeByte('\n');
    try stderr.flush();
    if (json) try headless.writeStartMessage(out, err, diagnostic.raw);
    return headless.startCode(err);
}

pub fn startFailure(json: bool, out: *std.Io.Writer, err: anyerror) !u8 {
    std.log.err("{t}", .{err});
    if (!json and err != error.BudgetExhausted) return 1;
    if (json) try headless.writeStartError(out, err);
    return headless.startCode(err);
}

pub fn skipCredential(hint: []const u8, json: bool, w: *std.Io.Writer) !u8 {
    if (json) {
        try headless.writeStartMessage(w, error.MissingCredential, hint);
    } else {
        try w.print("SKIP: {s}\n", .{hint});
        try w.flush();
    }
    return 77;
}

/// The ID of the session with the ID `want`, or else of the only one named
/// `want`. `found` counts the names that match. A name never becomes a path.
/// Only a user types a name: -c and a relaunch already chose the ID.
fn resolve(a: std.mem.Allocator, io: std.Io, parsed: cli.Args, sessions: ?[]const u8, want: []const u8, found: *usize) !?[]const u8 {
    const path = sessions orelse return error.MissingDataHome;
    if (runtime.inventory.validId(want)) {
        // Opening the session reports any other error.
        if (std.Io.Dir.accessAbsolute(io, try std.Io.Dir.path.join(a, &.{ path, want }), .{})) |_| return want else |err| if (err != error.FileNotFound) return want;
    }
    if (parsed.cont or parsed.resume_project != null) return null;
    const root = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close(io);
    var names: Names = .{ .a = a, .want = want, .found = found };
    try runtime.inventory.eachIn(io, root, "", &names);
    return if (found.* == 1) names.id else null;
}

test "only a typed operand falls back to a session name" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDir(t.io, "other", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other/name", .data = "gone" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_]struct { cli.Args, ?[]const u8 }{
        .{ .{ .action = .run, .session = "gone" }, "other" },
        .{ .{ .action = .run, .cont = true }, null },
        .{ .{ .action = .run, .session = "gone", .resume_project = "project" }, null },
    }) |c| {
        var found: usize = 0;
        const id = try resolve(a, t.io, c[0], root, "gone", &found);
        try t.expectEqualDeep(c[1], id);
        // An ID is an ID from any of them.
        try t.expectEqualStrings("other", (try resolve(a, t.io, c[0], root, "other", &found)).?);
    }
}

const Names = struct {
    a: std.mem.Allocator,
    want: []const u8,
    found: *usize,
    id: ?[]const u8 = null,

    pub fn visit(n: *Names, io: std.Io, _: []const u8, id: []const u8, dir: std.Io.Dir) !void {
        const name = runtime.inventory.readName(n.a, io, dir) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return, // 'hanu session list' shows no name for it either
        };
        if (!std.mem.eql(u8, name orelse return, n.want)) return;
        n.found.* += 1;
        n.id = try n.a.dupe(u8, id);
    }
};

/// A fork may read a live session. Never even probe its journal lock.
fn newest(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, role: ?runtime.Role, fork: bool, report: bool) !?[]const u8 {
    const path = try config.sessionRoot(a, io, .cwd(), env) orelse return error.MissingDataHome;
    const root = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close(io);
    for (try runtime.inventory.list(a, io, root)) |s| {
        if (!runtime.inventory.validId(s.id) or (role != null and s.role != null and s.role != role)) continue;
        if (!s.complete) {
            if (report) std.log.warn("skipped {s}: {s}", .{ s.id, (s.issue orelse Issue.damaged).text() });
            continue;
        }
        if (!runtime.inventory.resumable(s.name, s.first_message, s.branched)) continue;
        if (fork) return s.id;
        const busy = sessionBusy(io, root, s.id) catch |err| {
            const why = Issue.from(err) orelse return err;
            if (report) std.log.warn("skipped {s}: {s}", .{ s.id, why.text() });
            continue;
        };
        if (!busy) return s.id;
    }
    return null;
}

fn sessionBusy(io: std.Io, root: std.Io.Dir, id: []const u8) !bool {
    const dir = try root.openDir(io, id, .{ .follow_symlinks = false });
    defer dir.close(io);
    return runtime.inventory.running(io, dir);
}
