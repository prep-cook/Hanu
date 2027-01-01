const std = @import("std");
const config = @import("config");
const provider = @import("hanu_provider");
const runtime = @import("hanu_runtime");
const cli = @import("cli.zig");
const objects = @import("objects.zig");
const output = @import("output.zig");

const startup = @import("startup_log.zig");
const agent = @import("launch.zig");

// Keep dependency diagnostics from painting over the live terminal.
pub const std_options: std.Options = .{ .log_level = .warn, .logFn = startup.log };

/// A crash hands the terminal back, then writes the held log lines before
/// the panic message.
pub const panic = std.debug.FullPanic(crash);

fn crash(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (@import("features").tui) @import("tui").recover();
    startup.flushLog();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !u8 {
    // Other processes of this user must not read the keys in this one. An exec resets it.
    if (@import("builtin").os.tag == .linux) _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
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
    const parsed = switch (try @import("parse.zig").start(arena, args, tty, out, err_writer)) {
        .exit => |code| return code,
        .run => |p| p,
    };
    startup.held.on = agent.holdsLog(parsed, tty, try std.Io.File.stderr().isTty(init.io));
    defer startup.flushLog();
    if (parsed.cwd) |path| if (try agent.enter(init, parsed, path, out)) |code| return code;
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
    const project = std.Io.Dir.cwd().openDir(init.io, ".", .{}) catch |err| return agent.startFailure(parsed.json, out, err);
    defer project.close(init.io);
    var launch: agent.Launch = .{};
    if (has_tui and command == .run and agent.runsTui(parsed, tty)) {
        const first = @import("setup.zig");
        if (first.opens(arena, init.io, project, init.environ_map, parsed)) {
            switch (first.run(init.gpa, init.io, project, init.environ_map, parsed.flags, true, out) catch |err| return agent.startFailure(false, out, err)) {
                .quit => |code| return code,
                .saved => |background| launch.background = background,
            }
        }
    }
    var config_diagnostic: ?config.models.CatalogDiagnostic = null;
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
        .setup => setup(init, project, parsed.flags, tty, out),
        .run => agent.runAgent(init, project, parsed, tty, out, err_writer, &launch, &config_diagnostic),
        .status => status(init, project, parsed.flags, out, &config_diagnostic),
        .probe => probe(init, project, parsed.flags, out, &config_diagnostic),
        else => unreachable,
    } catch |err| {
        if (command == .object) {
            out.flush() catch {};
            err_writer.flush() catch {};
        }
        if (err == error.ProviderBaseConflict) {
            const msg = "drop --base-url to use the named provider, or drop the provider prefix from --model";
            std.log.err("{s}", .{msg});
            if (json) try @import("headless").writeStartMessage(out, err, msg);
            return 2;
        }
        if (config_diagnostic) |diagnostic| return agent.reportCatalogFailure(json, out, err_writer, err, diagnostic);
        if (!parsed.project) if (config.faultyFile(arena, init.io, project, init.environ_map, err)) |file|
            return agent.reportFailure(json, out, err, try arena.print("{s} does not work: {t}; correct it{s}", .{ file, err, if (std.fs.path.isAbsolute(file)) " or run hanu setup" else "" }));
        if (command == .object) {
            std.log.err("{t}", .{err});
            return 1;
        }
        if (command == .run) {
            if (launch.sid) |sid| {
                if (!launch.started and (parsed.fork or err == error.SessionRunning or agent.Issue.from(err) != null))
                    return agent.sessionFailure(arena, sid, json, out, err);
            }
            if (err == error.WriteFailed) return err;
        }
        return agent.startFailure(json, out, err);
    };
    if (command == .object) {
        try out.flush();
        try err_writer.flush();
    }
    return code;
}

fn setup(init: std.process.Init, project: std.Io.Dir, flags: []const []const u8, tty: bool, out: *std.Io.Writer) !u8 {
    if (config.auth.nested(init.environ_map)) {
        std.log.err("hanu setup is for the user, not for an agent's Bash tool", .{});
        return 2;
    }
    if (@import("features").tui and tty) return (try @import("setup.zig").run(init.gpa, init.io, project, init.environ_map, flags, false, out)).quit;
    std.log.err("hanu setup needs a terminal; in scripts, export HANU_BASE_URL and HANU_API_KEY", .{});
    return 2;
}

fn status(init: std.process.Init, project: std.Io.Dir, flags: []const []const u8, out: *std.Io.Writer, diagnostic: *?config.models.CatalogDiagnostic) !u8 {
    const a = init.arena.allocator();
    const gateway = try config.gateway(a, init.io, project, init.environ_map, flags, .{ .purpose = .run, .diagnostic = diagnostic }, true);
    try out.print("{s}\n", .{try selectionText(a, gateway.cfg, gateway.credential.source)});
    try out.flush();
    return 0;
}

/// Format the same public fields as the running session, without a credential.
pub fn selectionText(a: std.mem.Allocator, cfg: config.Config, source: config.auth.Source) ![]const u8 {
    const display = try agent.selection(a, cfg, source);
    return a.print("Model: {f}\nProvider: {s}\nEffort: {s}\nKey: {s}", .{
        output.safe(cfg.settings.model), display.provider, cfg.settings.reasoning_effort, display.key_source,
    });
}

fn probe(init: std.process.Init, project: std.Io.Dir, flags: []const []const u8, out: *std.Io.Writer, config_diagnostic: *?config.models.CatalogDiagnostic) !u8 {
    const gateway = try config.gateway(init.arena.allocator(), init.io, project, init.environ_map, flags, .{ .purpose = .probe, .diagnostic = config_diagnostic }, true);
    const cfg = gateway.cfg;
    const key = gateway.credential.key;
    config.auth.warnHttp(cfg.urls.http, key, cfg.settings.extra_headers);
    if (key.len == 0) return agent.skipCredential(try agent.missingCredential(init.arena.allocator(), cfg, init.environ_map), false, out);
    const entry = cfg.directory.get(cfg.settings.model) orelse config.models.Entry{};
    if (entry.api == null or entry.api == .unknown) startup.apiUnconfirmed();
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
            .model = cfg.settings.wireModel(),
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

const NoFile = struct {
    fn apply(_: @This(), limit: std.posix.rlimit) bool {
        std.posix.setrlimit(.NOFILE, limit) catch return false;
        return true;
    }
};

pub fn raiseSoft(limit: std.posix.rlimit, setter: anytype) void {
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

test {
    _ = @import("cli_test.zig");
    _ = @import("output_test.zig");
    _ = @import("feedback_cmd_test.zig");
    _ = @import("model_rsi_cmd_test.zig");
    if (@import("features").tui) {
        _ = @import("settings.zig");
        _ = @import("selection_test.zig");
        _ = @import("setup_test.zig");
    }
    _ = @import("main_test.zig");
}
