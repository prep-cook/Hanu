const std = @import("std");
// Keep dependency diagnostics from painting over the live terminal.
pub const std_options: std.Options = .{ .log_level = .warn };
const config = @import("config");
const provider = @import("hanu_provider");
const headless = @import("headless");
const runtime = @import("hanu_runtime");
const usage =
    \\Usage: hanu [FIRST_MESSAGE] [--resume SESSION]  Start the interactive terminal UI.
    \\       hanu -p PROMPT [--json-events] [--resume SESSION] [options]
    \\       hanu --resume SESSION [--json-events]    Restore the session (interactive on a TTY unless --json-events).
    \\       hanu log SESSION                       Read published history as JSONL (no credentials).
    \\       hanu <probe|skills> [options]
    \\  probe    Send one authenticated store:false Responses request per selected transport.
    \\           auto checks both. No retries. No key: SKIP (exit 77); any failed check: exit 1.
    \\  skills   Print the bounded, sorted local skill index.
    \\Options: --base-url URL  --transport auto|ws|sse  --model MODEL  --api-key-env NAME
    \\         --context-window N  --context-budget VALUE (soft: 0 to disable, tokens, or a fraction like 0.5)
    \\         Fractions require a known window; token budgets cannot exceed a known window.
    \\         --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\         --reasoning-effort LEVEL  --store | --no-store  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\         --extra-headers JSON. While busy, input lines steer; /retry on|off|status; Esc/Ctrl-C cancels.
    \\         TUI: --theme NAME (default main). Builtins: main|moon|dawn|mist.
    \\              User themes: ~/.config/hanu/themes/<name>.json.
    \\              /theme [name] selects, reloads or cycles; Tab completes names.
    \\         Local controls: /rewind ID, /branch NAME [ID], /segment, /clear (also with -p).
    \\         Navigation does not revert workspace files or Git.
    \\         /ack-effects unlocks a resumed session after you check pending effects; no automatic rerun.
    \\Environment: HANU_BASE_URL, HANU_MODEL, HANU_CONTEXT_WINDOW, HANU_CONTEXT_BUDGET, HANU_TRANSPORT,
    \\             HANU_API_KEY_ENV, HANU_THEME, HANU_AUTO_RETRY, HANU_RETRY_MAX, HANU_RETRY_MAX_DELAY_MS.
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
    if ((args.len < 2 and !tty) or (args.len >= 2 and std.mem.eql(u8, args[1], "--help"))) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    const Kind = enum { skills, probe, log, agent };
    const command = if (args.len == 1) Kind.agent else std.meta.stringToEnum(Kind, args[1]) orelse if (tty or std.mem.startsWith(u8, args[1], "-")) Kind.agent else {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    };
    var session: ?[]const u8 = null;
    var prompt: ?[]const u8 = null;
    var json = false;
    var print_once = false;
    var flags: std.ArrayList([]const u8) = .empty;
    if (command == .agent) {
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const f = args[i];
            if (tty and !std.mem.startsWith(u8, f, "-")) {
                if (prompt != null) return error.DuplicateOption;
                prompt = f;
                continue;
            }
            if (std.mem.eql(u8, f, "--json-events")) {
                json = true;
                continue;
            }
            if (std.mem.eql(u8, f, "-p") or std.mem.eql(u8, f, "--resume")) {
                i += 1;
                if (i >= args.len) return error.MissingOptionValue;
                if (std.mem.eql(u8, f, "-p")) {
                    if (prompt != null) return error.DuplicateOption;
                    prompt = args[i];
                    print_once = true;
                } else {
                    if (session != null) return error.DuplicateOption;
                    session = args[i];
                }
                continue;
            }
            try flags.append(arena, f);
            if (!std.mem.eql(u8, f, "--auto-retry") and !std.mem.eql(u8, f, "--no-auto-retry") and !std.mem.eql(u8, f, "--store") and !std.mem.eql(u8, f, "--no-store")) {
                i += 1;
                if (i >= args.len) return if (std.mem.eql(u8, f, "--theme")) error.InvalidTheme else error.MissingOptionValue;
                try flags.append(arena, args[i]);
            }
        }
        if (session == null and prompt == null and (!tty or json)) return error.MissingPrompt;
    } else if (command == .log) {
        if (args.len != 3) return error.ExpectedSessionId;
        session = args[2];
    } else try flags.appendSlice(arena, args[2..]);
    if (session) |id| {
        if (id.len == 0 or id.len > 64) return error.InvalidSession;
        for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return error.InvalidSession;
        if (command == .log) {
            const root = try config.sessionRoot(arena, init.io, .cwd(), init.environ_map) orelse return error.MissingDataHome;
            const dir = try std.Io.Dir.openDirAbsolute(init.io, try std.Io.Dir.path.join(arena, &.{ root, id }), .{ .follow_symlinks = false });
            defer dir.close(init.io);
            try runtime.log(init.gpa, init.io, dir, out);
            try out.flush();
            return 0;
        }
    }
    const cfg = try config.load(arena, init.io, .cwd(), init.environ_map, flags.items);
    switch (command) {
        .log => unreachable,
        .agent => {
            const interactive = tty and !print_once and !json;
            const key = if (interactive or prompt != null) init.environ_map.get(cfg.settings.api_key_env) orelse "" else "";
            if (!interactive and prompt != null and key.len == 0 and try runtime.control(prompt.?) == null) {
                try out.writeAll(if (json) "{\"skip\":\"missing credential; no request sent\"}\n" else "SKIP: missing credential; no request sent\n");
                try out.flush();
                return 77;
            }
            const root_path = cfg.session_root orelse return error.MissingDataHome;
            const root = if (session != null) try std.Io.Dir.openDirAbsolute(init.io, root_path, .{}) else try std.Io.Dir.cwd().createDirPathOpen(init.io, root_path, .{ .permissions = .fromMode(0o700) });
            defer root.close(init.io);
            var random: [16]u8 = undefined;
            var hex: [32]u8 = undefined;
            const id = session orelse new: {
                try init.io.randomSecure(&random);
                hex = std.fmt.bytesToHex(random, .lower);
                try root.createDir(init.io, &hex, .fromMode(0o700));
                break :new &hex;
            };
            const dir = try root.openDir(init.io, id, .{ .follow_symlinks = false });
            defer dir.close(init.io);
            var base = try init.environ_map.clone(arena);
            _ = base.swapRemove(cfg.settings.api_key_env);
            const idx = try config.skills.scan(arena, init.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
            const opts: runtime.Options = .{ .link = .{ .url = cfg.urls.http, .key = key, .headers = cfg.settings.extra_headers, .mode = cfg.settings.transport, .policy = cfg.settings.retry, .soft_s = cfg.settings.ws_soft_ttl_s, .idle_s = cfg.settings.ws_idle_ttl_s }, .model = cfg.settings.model, .context_window = cfg.settings.context_window, .context_budget = cfg.settings.context_budget, .session_id = id, .reasoning_effort = cfg.settings.reasoning_effort, .store = cfg.settings.store, .skills = try idx.forPrompt(arena) };
            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena);
            if (has_tui and interactive) {
                @import("tui").run(init.gpa, init.io, dir, &base, cwd, opts, session != null, prompt, .{ .theme = cfg.settings.theme, .config_dir = cfg.config_dir, .home = cfg.home }, out) catch |err| {
                    // Theme loading precedes session initialization. Only rmdir
                    // our own still-empty directory, never a --resume target.
                    if (err == error.InvalidTheme and session == null) root.deleteDir(init.io, id) catch {};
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
                const result = provider.run(init.gpa, init.io, .{ .http_url = cfg.urls.http, .headers = cfg.settings.extra_headers, .effort = cfg.settings.reasoning_effort, .key = key, .model = cfg.settings.model, .wire = wire }) catch |err| {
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
    _ = @import("headless");
    _ = @import("hanu_runtime");
}
