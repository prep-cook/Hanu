const std = @import("std");

// Keep dependency diagnostics from painting over the live terminal.
pub const std_options: std.Options = .{ .log_level = .warn };
const config = @import("config");
const provider = @import("hanu_provider");
const headless = @import("headless");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");

const usage =
    \\Usage: hanu [agent|advisor] [FIRST_MESSAGE] [--resume SESSION]  Start the interactive terminal UI.
    \\       hanu [agent|advisor] -p PROMPT [--json-events] [--resume SESSION] [options]
    \\       hanu --resume SESSION [--json-events]    Restore the session (interactive on a TTY unless --json-events).
    \\       hanu task watch [--timeout-s N] -- 'ONE SHELL COMMAND' | task ls | task cancel ID
    \\       hanu log SESSION                       Read published history as JSONL (no credentials).
    \\       hanu <probe|skills> [options]
    \\       hanu models [-m|--model ID] [--json] [--offline|--refresh] [gateway options]
    \\  models   List gateway models and local metadata. AA metrics are estimates, not capability claims.
    \\  advisor  Use the Advisor prompt (+ ~/.config/hanu/advisor.md); interactive /bg [ls|cancel ID|cancel all].
    \\  agent    Default role. Use -- FIRST_MESSAGE for a literal verb or option in the TUI.
    \\  probe    Send one authenticated store:false Responses request per selected transport.
    \\           auto checks both. No retries. No key: SKIP (exit 77); any failed check: exit 1.
    \\  skills   Print the bounded, sorted local skill index.
    \\Options: --base-url URL  --transport auto|ws|sse  --model MODEL  --api-key-env NAME
    \\         --context-window N  --context-budget VALUE (soft: 0 to disable, tokens, or a fraction like 0.5)
    \\         Fractions require a known window; token budgets cannot exceed a known window.
    \\         --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\         --effort LEVEL (alias --reasoning-effort)  --store | --no-store  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\         --extra-headers JSON. While busy, input lines steer; /retry on|off|status; Esc/Ctrl-C cancels.
    \\         TUI: --theme NAME (default main). Builtins: main|moon|dawn|mist.
    \\              User themes: ~/.config/hanu/themes/<name>.json.
    \\              /theme [name] selects, reloads or cycles; Tab completes names.
    \\         Local controls: /rewind ID, /branch NAME [ID], /segment, /clear (also with -p).
    \\         Navigation does not revert workspace files or Git.
    \\         /ack-effects unlocks a resumed session after you check pending effects; no automatic rerun.
    \\Environment: HANU_BASE_URL, HANU_MODEL, HANU_CONTEXT_WINDOW, HANU_CONTEXT_BUDGET, HANU_TRANSPORT,
    \\             HANU_API_KEY_ENV, HANU_AA_API_KEY_ENV, HANU_REASONING_EFFORT, HANU_THEME, HANU_AUTO_RETRY, HANU_RETRY_MAX, HANU_RETRY_MAX_DELAY_MS.
    \\Precedence: CLI > HANU_* environment > .hanu/config.json > ~/.config/hanu/config.json.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    const has_tui = @import("features").tui;
    const tty = has_tui and try std.Io.File.stdin().isTty(init.io) and try std.Io.File.stdout().isTty(init.io);
    const parsed = try cli.parse(arena, args, tty);
    const command = parsed.action;
    if (command == .help or command == .usage) {
        try out.writeAll(usage);
        try out.flush();
        return if (command == .help) 0 else 2;
    }
    if (command == .task) {
        const watch = runtime.taskCli(arena, init.io, init.environ_map, parsed.flags, out) catch |err| {
            std.log.err("{t}", .{err});
            return 1;
        };
        if (watch) std.Io.File.stderr().writeStreamingAll(init.io, "staged, not started\n") catch {};
        return 0;
    }
    const session = parsed.session;
    const prompt = parsed.prompt;
    const json = parsed.json;
    if (session) |id| {
        if (command == .log) {
            const root = try config.sessionRoot(arena, init.io, .cwd(), init.environ_map) orelse return error.MissingDataHome;
            const dir = try std.Io.Dir.openDirAbsolute(init.io, try std.Io.Dir.path.join(arena, &.{ root, id }), .{ .follow_symlinks = false });
            defer dir.close(init.io);
            try runtime.log(init.gpa, init.io, dir, out);
            try out.flush();
            return 0;
        }
    }
    const cfg = try config.resolve(arena, init.io, .cwd(), init.environ_map, parsed.flags, switch (command) {
        .run => .run,
        .models => .models,
        .skills => .skills,
        .probe => .probe,
        else => unreachable,
    });
    switch (command) {
        .log, .usage, .help, .task => unreachable,
        .models => {
            const code = try config.models.run(arena, init.io, cfg, init.environ_map, parsed.query, out);
            try out.flush();
            return code;
        },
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
                try init.io.randomSecure(&random);
                hex = std.fmt.bytesToHex(random, .lower);
                try root.?.createDir(init.io, &hex, .fromMode(0o700));
                break :new &hex;
            };
            const dir = resumed orelse try root.?.openDir(init.io, id, .{ .follow_symlinks = false });
            defer if (resumed == null) dir.close(init.io);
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
                    if (err == error.InvalidTheme and session == null) root.?.deleteDir(init.io, id) catch {};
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
        .skills => {
            const idx = try config.skills.scan(arena, init.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
            for (idx.entries[0..idx.len]) |*s| try out.print("{s}\n", .{s.text()});
            if (idx.truncated) std.log.warn("skill index truncated at 64 entries or 160 characters", .{});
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

test "app assembles the headless frontend and runtime" {
    _ = cli;
    _ = @import("headless");
    _ = @import("hanu_runtime");
}
