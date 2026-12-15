const std = @import("std");

// Keep dependency diagnostics from painting over the live terminal.
pub const std_options: std.Options = .{ .log_level = .warn };
const config = @import("config");
const provider = @import("hanu_provider");
const headless = @import("headless");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    const has_tui = @import("features").tui;
    const tty = has_tui and try std.Io.File.stdin().isTty(init.io) and try std.Io.File.stdout().isTty(init.io);
    var ebuf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &ebuf);
    const parsed = switch (try cli.start(arena, args, tty, out, &stderr.interface)) {
        .exit => |code| return code,
        .run => |p| p,
    };
    if (parsed.cwd) |path| {
        // Everything below (config, prompt, sessions, bash) starts from this directory.
        const dir = std.Io.Dir.cwd().openDir(init.io, path, .{}) catch |err| {
            std.log.err("cannot enter directory '{f}': {t}", .{ output.safe(path), err });
            if (parsed.json) try headless.writeStartError(out, err);
            return 1;
        };
        defer dir.close(init.io);
        std.process.setCurrentDir(init.io, dir) catch |err| return startFailure(parsed.json, out, err);
    }
    const command = parsed.action;
    if (command == .task) {
        const watch = runtime.taskCli(arena, init.io, init.environ_map, parsed.flags, out) catch |err| {
            std.log.err("{t}", .{err});
            return 1;
        };
        if (watch) std.Io.File.stderr().writeStreamingAll(init.io, "staged, not started\n") catch {};
        return 0;
    }
    if (command == .object) {
        const code = objects.run(.{
            .gpa = init.gpa,
            .arena = arena,
            .io = init.io,
            .env = init.environ_map,
            .out = out,
            .err = &stderr.interface,
            .width = if (try std.Io.File.stdout().isTty(init.io)) columns(init.io, std.Io.File.stdout()) else null,
        }, parsed) catch |err| {
            out.flush() catch {};
            stderr.interface.flush() catch {};
            std.log.err("{t}", .{err});
            return 1;
        };
        try out.flush();
        try stderr.interface.flush();
        return code;
    }
    return switch (command) {
        .run => runAgent(init, args, parsed, tty, out, &stderr.interface) catch |err| {
            if (err == error.WriteFailed) return err;
            return startFailure(parsed.json, out, err);
        },
        .probe => probe(init, parsed.flags, out),
        else => unreachable,
    };
}

fn runAgent(init: std.process.Init, args: []const [:0]const u8, parsed: cli.Args, tty: bool, out: *std.Io.Writer, err_writer: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const session = if (parsed.cont) (try newest(arena, init.io, init.environ_map, parsed.role)) orelse {
        std.log.err("no session to continue in this directory; 'hanu session list' shows them", .{});
        if (parsed.json) try headless.writeStartError(out, error.SessionNotFound);
        return 1;
    } else parsed.session;
    const prompt = parsed.prompt;
    const json = parsed.json;
    const cfg = try config.resolve(arena, init.io, .cwd(), init.environ_map, parsed.flags, .run);
    if (!sameProject(parsed.resume_project, cfg.session_root)) {
        const msg = "this directory no longer leads to the project /resume checked; run hanu --resume from the session's own directory";
        std.log.err(msg, .{});
        if (json) try headless.writeStartMessage(out, error.ProjectMoved, msg);
        return 1;
    }
    const limits: config.Limits = if (parsed.print_once or json) config.runLimits(init.environ_map, parsed.limits) catch |err| {
        const msg = try arena.print("invalid value for {s}", .{@errorName(err)});
        std.log.err("{s}", .{msg});
        if (json) try headless.writeStartMessage(out, error.InvalidRunLimit, msg);
        return 2;
    } else .{};
    const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
    if (limits.hard and limits.max_cost_microusd != null and entry.price == null) return error.CostUnenforceable;
    const interactive = tty and !parsed.print_once and !json;
    const has_tui = @import("features").tui;
    const resumed = if (session) |sid| try std.Io.Dir.openDirAbsolute(init.io, try std.Io.Dir.path.join(arena, &.{ cfg.session_root orelse return error.MissingDataHome, sid }), .{ .follow_symlinks = false }) else null;
    defer if (resumed) |d| d.close(init.io);
    const identity: runtime.Identity = if (resumed) |d| try runtime.inspectIdentity(init.gpa, init.io, d) else .{ .role = parsed.role orelse .agent };
    if (parsed.role) |role| if (role != identity.role) return error.RoleMismatch;
    const advisor: config.advisor.Override = if (identity.role == .advisor) try config.advisor.load(arena, init.io, cfg.home) else .{};
    const key = if (interactive or prompt != null or json) init.environ_map.get(cfg.settings.api_key_env) orelse "" else "";
    const control = if (!interactive and prompt != null) try runtime.control(prompt.?) else null;
    if (try checkCredential(key, interactive, json, prompt, control, if (json) out else err_writer)) |code| return code;
    const idx = if (identity.role == .advisor) try config.skills.advisor(arena, init.io, cfg.home) else try config.skills.scan(arena, init.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
    const lines = try idx.forPrompt(arena);
    const source = cfg.settings.worker_api_key_env;
    const worker = workerKey(init.environ_map, cfg.settings.api_key_env, source) catch |err| {
        const msg = switch (err) {
            error.SameWorkerKey => "worker key equals the parent key",
            error.InvalidConfig => "worker key is unset or empty",
        };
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
    const root = if (session == null) try std.Io.Dir.cwd().createDirPathOpen(init.io, cfg.session_root orelse return error.MissingDataHome, .{ .permissions = .fromMode(0o700) }) else null;
    defer if (root) |d| d.close(init.io);
    var random: [16]u8 = undefined;
    var hex: [32]u8 = undefined;
    const id = session orelse new: {
        if (parsed.new_id) |chosen| {
            root.?.createDir(init.io, chosen, .fromMode(0o700)) catch |err| {
                if (err != error.PathAlreadyExists) return err;
                std.log.err("session '{s}' already exists; resume it with --resume {s}", .{ chosen, chosen });
                if (json) try headless.writeStartError(out, err);
                return 1;
            };
            break :new chosen;
        }
        try init.io.randomSecure(&random);
        hex = std.fmt.bytesToHex(random, .lower);
        try root.?.createDir(init.io, &hex, .fromMode(0o700));
        break :new &hex;
    };
    const dir = resumed orelse try root.?.openDir(init.io, id, .{ .follow_symlinks = false });
    defer if (resumed == null) dir.close(init.io);
    if (parsed.name) |name| try runtime.inventory.writeName(init.io, dir, name);
    const opts: runtime.Options = .{
        .interactive = interactive,
        .link = .{
            .url = cfg.urls.http,
            .key = key,
            .headers = cfg.settings.extra_headers,
            .mode = cfg.settings.transport,
            .policy = cfg.settings.retry,
            .soft_s = cfg.settings.ws_soft_ttl_s,
            .idle_s = cfg.settings.ws_idle_ttl_s,
        },
        .model = cfg.settings.model,
        .price = entry.price,
        .limits = limits,
        .context_window = cfg.settings.context_window,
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
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena);
    if (has_tui and interactive) {
        @import("tui").run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, .{
            .theme = cfg.settings.theme,
            .config_dir = cfg.config_dir,
            .home = cfg.home,
            .pick = parsed.pick,
        }, out, args) catch |err| {
            if (err == error.BaseEnvironmentMismatch) return environmentMismatch(arena, id, json, out);
            // Theme loading precedes session initialization. Only rmdir
            // our own still-empty directory, never a --resume target.
            if (err == error.InvalidTheme and session == null) {
                dir.deleteFile(init.io, runtime.inventory.name_file) catch {};
                root.?.deleteDir(init.io, id) catch {};
            }
            return err;
        };
        try out.flush();
        return 0;
    }
    return headless.run(init.gpa, init.io, dir, &base, cwd, opts, .{
        .version = @import("features").version,
        .resumed = session != null,
        .prompt = prompt,
        .json = json,
        .heartbeat_ms = parsed.heartbeat_ms,
        .handoff = parsed.handoff,
        .handoff_dir = parsed.handoff_dir,
        .handoff_note = parsed.handoff_note orelse cfg.settings.handoff_note,
        .out = out,
        .err = err_writer,
    }) catch |err| {
        if (err == error.BaseEnvironmentMismatch) return environmentMismatch(arena, id, json, out);
        return err;
    };
}

/// Whether this launch resolves to `want`, the project /resume checked
/// before it started this process, which a directory replaced since would
/// not. Any other start has nothing to check.
fn sameProject(want: ?[]const u8, session_root: ?[]const u8) bool {
    const project = want orelse return true;
    const root = session_root orelse return false;
    return std.mem.eql(u8, project, std.Io.Dir.path.basename(root));
}

fn environmentMismatch(arena: std.mem.Allocator, id: []const u8, json: bool, out: *std.Io.Writer) !u8 {
    const msg = try arena.print("session {s}: a compared environment variable changed (e.g. PATH, HOME or an API key); restore it or start a new session", .{id});
    std.log.err("{s}", .{msg});
    if (json) try headless.writeStartMessage(out, error.BaseEnvironmentMismatch, msg);
    return 1;
}

fn startFailure(json: bool, out: *std.Io.Writer, err: anyerror) !u8 {
    std.log.err("{t}", .{err});
    if (!json) return if (err == error.CostUnenforceable) 2 else 1;
    try headless.writeStartError(out, err);
    return headless.startCode(err);
}

fn workerKey(env: *const std.process.Environ.Map, parent: []const u8, source: ?[]const u8) !?[]const u8 {
    const name = source orelse return null;
    if (std.mem.eql(u8, parent, "HANU_WORKER_KEY")) return null;
    const value = env.get(name) orelse return error.InvalidConfig;
    if (value.len == 0) return error.InvalidConfig;
    if (std.mem.eql(u8, value, env.get(parent) orelse "")) return error.SameWorkerKey;
    return value;
}

fn checkCredential(key: []const u8, interactive: bool, json: bool, prompt: ?[]const u8, control: ?runtime.Command, w: *std.Io.Writer) !?u8 {
    if (key.len != 0 or interactive or control != null or (prompt == null and !json)) return null;
    if (json) {
        try headless.writeStartError(w, error.MissingCredential);
    } else {
        try w.writeAll("SKIP: missing credential; no request sent\n");
        try w.flush();
    }
    return 77;
}

fn probe(init: std.process.Init, flags: []const []const u8, out: *std.Io.Writer) !u8 {
    const cfg = try config.resolve(init.arena.allocator(), init.io, .cwd(), init.environ_map, flags, .probe);
    const key = init.environ_map.get(cfg.settings.api_key_env) orelse "";
    if (key.len == 0) {
        try out.print("SKIP: {s} is unset or empty; no gateway request sent\n", .{cfg.settings.api_key_env});
        try out.flush();
        return 77;
    }
    var failed = false;
    for ([_]provider.Wire{ .ws, .sse }) |wire| {
        if ((cfg.settings.transport == .ws and wire == .sse) or (cfg.settings.transport == .sse and wire == .ws)) continue;
        const result = provider.run(init.gpa, init.io, .{
            .http_url = cfg.urls.http,
            .headers = cfg.settings.extra_headers,
            .effort = cfg.settings.reasoning_effort,
            .key = key,
            .model = cfg.settings.model,
            .wire = wire,
        }) catch |err| {
            try out.print("{t} FAIL: {t}\n", .{ wire, err });
            failed = true;
            continue;
        };
        switch (result) {
            .http_status => |s| {
                try out.print("{t} FAIL: HTTP {d}\n", .{ wire, @backingInt(s) });
                failed = true;
            },
            .completed => |u| try out.print("{t} PASS: response.completed; store=false requested; input={d} output={d}\n", .{ wire, u.input_tokens, u.output_tokens }),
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

/// The newest session here that no running Hanu holds, of `role` when one is given.
fn newest(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, role: ?runtime.Role) !?[]const u8 {
    const path = try config.sessionRoot(a, io, .cwd(), env) orelse return error.MissingDataHome;
    const root = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close(io);
    for (try runtime.inventory.list(a, io, root)) |s| {
        if (role != null and s.role != role) continue;
        const dir = root.openDir(io, s.id, .{ .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        if (!try runtime.inventory.running(io, dir)) return s.id;
    }
    return null;
}

test "worker key must be present, nonempty and different from the parent" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("PARENT", "fixture");
    try t.expectError(error.InvalidConfig, workerKey(&env, "PARENT", "SOURCE"));
    try env.put("SOURCE", "");
    try t.expectError(error.InvalidConfig, workerKey(&env, "PARENT", "SOURCE"));
    try env.put("SOURCE", "fixture");
    try t.expectError(error.SameWorkerKey, workerKey(&env, "PARENT", "SOURCE"));
    try env.put("SOURCE", "distinct");
    try t.expectEqualStrings("distinct", (try workerKey(&env, "PARENT", "SOURCE")).?);
}

test "an inherited worker key never authorizes another generation" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("HANU_WORKER_KEY", "fixture");
    try t.expect(try workerKey(&env, "PARENT", null) == null);
    try t.expect(try workerKey(&env, "HANU_WORKER_KEY", "SOURCE") == null);
    try env.put("SOURCE", "other");
    try t.expect(try workerKey(&env, "HANU_WORKER_KEY", "SOURCE") == null);
}

test "missing credential is one schema-2 start error for prompt and idle JSON" {
    const t = std.testing;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    for ([_]?[]const u8{ null, "hi" }) |prompt| {
        out.clearRetainingCapacity();
        const code = (try checkCredential("", false, true, prompt, null, &out.writer)).?;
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

test "app assembles the headless frontend and runtime" {
    _ = cli;
    _ = objects;
    _ = output;
    _ = @import("headless");
    _ = @import("hanu_runtime");
}
