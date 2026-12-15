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
            return 1;
        };
        defer dir.close(init.io);
        try std.process.setCurrentDir(init.io, dir);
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
    const session = if (parsed.cont) (try newest(arena, init.io, init.environ_map, parsed.role)) orelse {
        std.log.err("no session to continue in this directory; 'hanu session list' shows them", .{});
        return 1;
    } else parsed.session;
    const prompt = parsed.prompt;
    const json = parsed.json;
    const cfg = try config.resolve(arena, init.io, .cwd(), init.environ_map, parsed.flags, switch (command) {
        .run => .run,
        .probe => .probe,
        else => unreachable,
    });
    switch (command) {
        .help, .version, .task, .object => unreachable,
        .run => {
            const interactive = tty and !parsed.print_once and !json;
            const resumed = if (session) |sid| try std.Io.Dir.openDirAbsolute(init.io, try std.Io.Dir.path.join(arena, &.{ cfg.session_root orelse return error.MissingDataHome, sid }), .{ .follow_symlinks = false }) else null;
            defer if (resumed) |d| d.close(init.io);
            const identity: runtime.Identity = if (resumed) |d| try runtime.inspectIdentity(init.gpa, init.io, d) else .{ .role = parsed.role orelse .agent };
            if (parsed.role) |role| if (role != identity.role) return error.RoleMismatch;
            const advisor: config.advisor.Override = if (identity.role == .advisor) try config.advisor.load(arena, init.io, cfg.home) else .{};
            const key = if (interactive or prompt != null) init.environ_map.get(cfg.settings.api_key_env) orelse "" else "";
            if (!interactive and prompt != null and (runtime.control(prompt.?) catch |err| {
                std.log.err("{t}", .{err});
                return 1;
            }) == null and key.len == 0) {
                try out.writeAll(if (json) "{\"skip\":\"missing credential; no request sent\"}\n" else "SKIP: missing credential; no request sent\n");
                try out.flush();
                return 77;
            }
            const idx = if (identity.role == .advisor) try config.skills.advisor(arena, init.io, cfg.home) else try config.skills.scan(arena, init.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
            const lines = try idx.forPrompt(arena);
            var base = try init.environ_map.clone(arena);
            _ = base.swapRemove(cfg.settings.api_key_env);
            const legacy = if (identity.env_hash_version == 1) try runtime.fingerprint(init.gpa, &base) else null;
            const private = [_][]const u8{ cfg.settings.api_key_env, config.default_aa_env, cfg.settings.aa_api_key_env };
            for (private) |name| _ = base.swapRemove(name);
            _ = base.swapRemove("HANU_CONTEXT_FILE");
            _ = base.swapRemove("HANU_TODO_FILE");
            var it = init.environ_map.iterator();
            while (it.next()) |entry| if (std.mem.startsWith(u8, entry.key_ptr.*, "HANU_TASK_")) {
                _ = base.swapRemove(entry.key_ptr.*);
            };
            const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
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
                .context_window = cfg.settings.context_window,
                .context_budget = cfg.settings.context_budget,
                .session_id = id,
                .reasoning_effort = cfg.settings.reasoning_effort,
                .store = cfg.settings.store,
                .skills = lines,
                .identity = identity,
                .legacy_hash = legacy,
                .private_env = &private,
                .advisor_text = advisor.text,
                .replace_advisor = advisor.replace,
            };
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena);
            if (has_tui and interactive) {
                @import("tui").run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, .{
                    .theme = cfg.settings.theme,
                    .config_dir = cfg.config_dir,
                    .home = cfg.home,
                }, out) catch |err| {
                    // Theme loading precedes session initialization. Only rmdir
                    // our own still-empty directory, never a --resume target.
                    if (err == error.InvalidTheme and session == null) {
                        dir.deleteFile(init.io, runtime.inventory.name_file) catch {};
                        root.?.deleteDir(init.io, id) catch {};
                    }
                    return err;
                };
            } else headless.run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, json, out) catch |err| switch (err) {
                error.Canceled => return 130,
                else => {
                    std.log.err("{t}", .{err});
                    return 1;
                },
            };
        },
        .probe => {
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
        },
    }
    try out.flush();
    return 0;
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

test "app assembles the headless frontend and runtime" {
    _ = cli;
    _ = objects;
    _ = output;
    _ = @import("headless");
    _ = @import("hanu_runtime");
}
