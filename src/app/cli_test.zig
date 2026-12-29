const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const output = @import("output.zig");
const Role = runtime.Role;
const version = @import("features").version;
const Text = []const u8;
const Writer = std.Io.Writer;
const eq = std.mem.eql;
const cli = @import("cli.zig");
const parsing = @import("parse.zig");
const help = @import("help.zig").help;
const Args = cli.Args;
const Command = cli.Command;
const Action = cli.Action;
const Format = cli.Format;
const spec = cli.spec;
const Diag = parsing.Diag;
const parse = parsing.parse;
const start = parsing.start;

test "note requests conflict with hard limits; heartbeat is bounded and headless only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "--json-events", "--hard-limits", "--handoff-note" }, true));
    try t.expectError(error.UnexpectedArgument, testParse(a, &.{ "hanu", "--heartbeat", "2s" }, true));
    for ([_]Text{ "0s", "3601s" }) |s| try t.expectError(error.InvalidDuration, testParse(a, &.{ "hanu", "--json-events", "--heartbeat", s }, true));
    for ([_]Text{ "1s", "1h" }) |s| _ = try testParse(a, &.{ "hanu", "--json-events", "--heartbeat", s, "--no-handoff", "--handoff-note" }, true);
}

test "run limits are headless only and override environment values exactly" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_MAX_TURNS", "10000");
    try env.put("HANU_MAX_COST", "18446744073709.551615");
    try env.put("HANU_TIMEOUT", "3m");
    try env.put("HANU_HARD_LIMITS", "1");
    const inherited = try config.runLimits(&env, .{});
    try t.expect(inherited.hard and inherited.max_turns == 10000 and inherited.max_cost_microusd == std.math.maxInt(u64) and inherited.timeout_ms == 180000);
    const parsed = try testParse(a, &.{ "hanu", "--max-turns", "1", "--max-cost", "0.000001", "--timeout", "2s", "--json-events", "--hard-limits" }, true);
    const l = try config.runLimits(&env, parsed.limits);
    try t.expect(l.hard and l.max_turns == 1 and l.max_cost_microusd == 1 and l.timeout_ms == 2000);
    try t.expectError(error.UnexpectedArgument, testParse(a, &.{ "hanu", "--hard-limits" }, true));
    try t.expectError(error.UnexpectedArgument, testParse(a, &.{ "hanu", "--timeout", "1s", "prompt" }, true));
    for ([_]Text{ "0", "10001", "-1", "1_0" }) |n| try t.expectError(error.InvalidConfig, testParse(a, &.{ "hanu", "-p", "x", "--max-turns", n }, false));
    for ([_]Text{ "0", "0.000000", "0.0000001", "1e3", "-1", "1.", ".1", "18446744073709.551616" }) |n| try t.expectError(error.InvalidConfig, testParse(a, &.{ "hanu", "-p", "x", "--max-cost", n }, false));
    for ([_]Text{ "0s", "1", "18446744073709552s" }) |n| try t.expectError(error.InvalidDuration, testParse(a, &.{ "hanu", "-p", "x", "--timeout", n }, false));
}

test "inherited zero budgets allow unbounded explicit overrides" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("HANU_MAX_COST", "0");
    try env.put("HANU_MAX_TURNS", "0");
    try env.put("HANU_TIMEOUT", "0s");
    const zero = try config.runLimits(&env, .{});
    try t.expect(zero.max_turns == 0 and zero.max_cost_microusd == 0 and zero.timeout_ms == 0);
    const more = try config.runLimits(&env, .{ .max_turns = 50, .max_cost_microusd = 1, .timeout_ms = 1000 });
    try t.expect(more.max_turns == 50 and more.max_cost_microusd == 1 and more.timeout_ms == 1000);
}

test "each exhausted hard budget refuses startup with exit 3" {
    const t = std.testing;
    for ([_]Text{ "HANU_MAX_TURNS", "HANU_MAX_COST", "HANU_TIMEOUT" }) |name| {
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        try env.put(name, if (eq(u8, name, "HANU_TIMEOUT")) "0s" else "0");
        try env.put("HANU_HARD_LIMITS", "1");
        const limits = config.runLimits(&env, .{});
        try t.expectError(error.BudgetExhausted, limits);
        try t.expectEqual(3, @import("headless").startCode(error.BudgetExhausted));
    }
}

test "usage requires --agents and validates its optional session" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var diag: Diag = .{};
    try t.expectError(error.MissingArgument, parse(ar.allocator(), &.{ "hanu", "usage" }, false, &diag));
    try t.expectEqualStrings("--agents", diag.arg);
    try t.expectError(error.InvalidSession, testParse(ar.allocator(), &.{ "hanu", "usage", "--agents", "../" }, false));
    const args = try testParse(ar.allocator(), &.{ "hanu", "usage", "--agents", "sid", "-c", "cost" }, false);
    try t.expectEqualStrings("sid", args.targets[0]);
}

pub fn testParse(a: std.mem.Allocator, argv: []const Text, tty: bool) !Args {
    var diag: Diag = .{};
    return parse(a, argv, tty, &diag);
}

const Ran = struct { out: Text, err: Text, code: ?u8, args: ?Args };

fn testStart(a: std.mem.Allocator, argv: []const Text, tty: bool) !Ran {
    var out: Writer.Allocating = .init(a);
    var err: Writer.Allocating = .init(a);
    const o = try start(a, argv, tty, &out.writer, &err.writer);
    return .{
        .out = out.written(),
        .err = err.written(),
        .code = if (o == .exit) o.exit else null,
        .args = if (o == .run) o.run else null,
    };
}

fn show(a: std.mem.Allocator, argv: []const Text) Text {
    return std.mem.join(a, " ", argv) catch "?";
}

test "every object action parses to its command, targets and output options" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Want = struct {
        argv: []const Text,
        command: Command,
        targets: [2]Text = .{ "", "" },
        format: ?Format = null,
        columns: []const Text = &.{},
        older_s: u64 = 0,
        project: bool = false,
        cwd: ?Text = null,
        offline: bool = false,
        flags: usize = 0,
    };
    const cases = [_]Want{
        .{ .argv = &.{ "hanu", "session", "list" }, .command = .session_list },
        .{ .argv = &.{ "hanu", "session", "list", "-f", "json", "-c", "id", "--column", "name" }, .command = .session_list, .format = .json, .columns = &.{ "id", "name" } },
        .{ .argv = &.{ "hanu", "session", "show", "sid-1", "-c", "running" }, .command = .session_show, .targets = .{ "sid-1", "" }, .columns = &.{"running"} },
        .{ .argv = &.{ "hanu", "session", "log", "sid" }, .command = .session_log, .targets = .{ "sid", "" } },
        .{ .argv = &.{ "hanu", "session", "rm", "sid" }, .command = .session_rm, .targets = .{ "sid", "" } },
        .{ .argv = &.{ "hanu", "session", "prune", "--older", "30d" }, .command = .session_prune, .older_s = 30 * 86400 },
        .{ .argv = &.{ "hanu", "session", "prune", "--older", "12h" }, .command = .session_prune, .older_s = 12 * 3600 },
        .{ .argv = &.{ "hanu", "session", "export", "sid" }, .command = .session_export, .targets = .{ "sid", "" } },
        .{ .argv = &.{ "hanu", "session", "export", "sid", "-f", "md" }, .command = .session_export, .targets = .{ "sid", "" }, .format = .md },
        .{ .argv = &.{ "hanu", "model", "list", "--offline", "-c", "id", "-c", "window" }, .command = .model_list, .columns = &.{ "id", "window" }, .offline = true },
        .{ .argv = &.{ "hanu", "model", "show", "v/gpt-5.4", "-f", "json", "--base-url", "http://x/v1" }, .command = .model_show, .targets = .{ "v/gpt-5.4", "" }, .format = .json, .flags = 2 },
        .{ .argv = &.{ "hanu", "skill", "list" }, .command = .skill_list },
        .{ .argv = &.{ "hanu", "skill", "show", "review", "-f", "json" }, .command = .skill_show, .targets = .{ "review", "" }, .format = .json },
        .{ .argv = &.{ "hanu", "config", "show", "-c", "key", "-c", "source" }, .command = .config_show, .columns = &.{ "key", "source" } },
        .{ .argv = &.{ "hanu", "config", "get", "retry.max_attempts" }, .command = .config_get, .targets = .{ "retry.max_attempts", "" } },
        .{ .argv = &.{ "hanu", "config", "set", "theme", "dawn" }, .command = .config_set, .targets = .{ "theme", "dawn" } },
        .{ .argv = &.{ "hanu", "config", "set", "--project", "model", "m" }, .command = .config_set, .targets = .{ "model", "m" }, .project = true },
        .{ .argv = &.{ "hanu", "-C", "/tmp/p", "session", "list" }, .command = .session_list, .cwd = "/tmp/p" },
        .{ .argv = &.{ "hanu", "--cwd", "rel", "config", "show" }, .command = .config_show, .cwd = "rel" },
    };
    for ([_]bool{ true, false }) |tty| for (cases) |w| {
        const got = testParse(a, w.argv, tty) catch |e| {
            std.debug.print("{s}: {t}\n", .{ show(a, w.argv), e });
            return e;
        };
        try t.expect(got.action == .object);
        try t.expectEqual(w.command, got.command.?);
        for (w.targets, got.targets[0..w.targets.len]) |x, y| try t.expectEqualStrings(x, y);
        try t.expectEqual(w.format, got.format);
        try t.expectEqual(w.columns.len, got.columns.len);
        for (w.columns, got.columns) |x, y| try t.expectEqualStrings(x, y);
        try t.expectEqual(w.older_s, got.older_s);
        try t.expectEqual(w.project, got.project);
        try t.expectEqual(w.offline, got.query.offline);
        try t.expectEqual(w.flags, got.flags.len);
        if (w.cwd) |c| try t.expectEqualStrings(c, got.cwd.?) else try t.expect(got.cwd == null);
    };
    try t.expectEqualStrings("v/gpt-5.4", (try testParse(a, &.{ "hanu", "model", "show", "v/gpt-5.4" }, false)).query.id.?);
    // Bare verbs keep their grammar.
    try t.expect((try testParse(a, &.{ "hanu", "probe" }, false)).action == .probe);
    try t.expect((try testParse(a, &.{ "hanu", "task", "ls", "--cursor", "100" }, false)).action == .task);
    const task = try testParse(a, &.{ "hanu", "-C", "d", "task", "ls" }, false);
    try t.expect(task.action == .task and task.flags.len == 1 and eq(u8, task.cwd.?, "d"));
}

test "removed commands are unknown everywhere and point to the new form" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu --help' (or 'hanu <command> --help') for usage.\n";
    const cases = [_]struct { argv: []const Text, err: Text }{
        .{ .argv = &.{ "hanu", "log", "sid" }, .err = "error: unknown command 'log'\nDid you mean 'hanu session log'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "models", "--json" }, .err = "error: unknown command 'models'\nDid you mean 'hanu model list'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "models", "-m", "x" }, .err = "error: unknown command 'models'\nDid you mean 'hanu model list'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "skills" }, .err = "error: unknown command 'skills'\nDid you mean 'hanu skill list'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "help", "models" }, .err = "error: unknown command 'models'\nDid you mean 'hanu model list'?\n" ++ hint },
    };
    for ([_]bool{ true, false }) |tty| for (cases) |c| {
        const r = try testStart(a, c.argv, tty);
        t.expectEqualStrings(c.err, r.err) catch |e| {
            std.debug.print("argv: {s}\n", .{show(a, c.argv)});
            return e;
        };
        try t.expect(r.code == 2 and r.out.len == 0);
    };
    // A first message that happens to be an old command word still works after --.
    try t.expectEqualStrings("models", (try testParse(a, &.{ "hanu", "--", "models" }, true)).prompt.?);
}

test "-c continues at the top level and picks a column after an object action" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const bare = try testParse(a, &.{ "hanu", "-c" }, true);
    try t.expect(bare.action == .run and bare.cont and bare.columns.len == 0 and bare.prompt == null);
    // At the top level -c takes no value: the next word is the first message.
    const msg = try testParse(a, &.{ "hanu", "-c", "id" }, true);
    try t.expect(msg.cont and eq(u8, msg.prompt.?, "id"));
    const once = try testParse(a, &.{ "hanu", "advisor", "--continue", "-p", "go" }, false);
    try t.expect(once.cont and once.role == .advisor and once.print_once);
    try t.expect((try testParse(a, &.{ "hanu", "-c" }, false)).cont);
    const cols = try testParse(a, &.{ "hanu", "session", "list", "-c", "id" }, false);
    try t.expect(!cols.cont and cols.columns.len == 1);
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "session", "list", "-c" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "session", "log", "sid", "-c", "id" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "-c", "--continue" }, true));
}

test "only the /resume relaunch names the project it checked" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("aaaa", (try testParse(a, &.{ "hanu", "--resume", "sid", "--resume-project", "aaaa" }, true)).resume_project.?);
    try t.expectEqual(null, (try testParse(a, &.{ "hanu", "--resume", "sid" }, true)).resume_project);
    // The choice stands where the launch had typed its own, and another relaunch carries the launch's.
    const launch = [_]Text{ "hanu", "--theme", "main", "--reasoning-effort", "low", "--model", "a", "--store", "--resume", "sid", "--resume-choice" };
    const kept: []const Text = &.{ "--theme", "main", "--reasoning-effort", "low", "--model", "a", "--store" };
    for ([_]struct { Text, []const Text }{
        .{ "{\"model\":\"b\",\"effort\":\"high\"}", &.{ "--theme", "main", "--store", "--model", "b", "--effort", "high" } },
        .{ "{\"model\":null,\"effort\":\"high\"}", &.{ "--theme", "main", "--model", "a", "--store", "--effort", "high" } },
    }) |case| {
        const reopened = try testParse(a, &(launch ++ .{case[0]}), true);
        try t.expectEqualDeep(case[1], reopened.flags);
        try t.expectEqualDeep(kept, reopened.carry);
    }
    try t.expectError(error.InvalidOptionValue, testParse(a, &.{ "hanu", "--resume", "sid", "--resume-choice", "b" }, true));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "--resume-choice", "{\"model\":\"b\"}" }, true));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--resume", "sid", "--resume-project" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "--resume-project", "a", "--resume-project", "b" }, true));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "session", "list", "--resume-project", "a" }, false));
}

test "--image needs -p with a prompt" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_][]const Text{ &.{ "hanu", "look", "--image", "a.png" }, &.{ "hanu", "--json-events", "--image", "a.png" }, &.{ "hanu", "-p", " ", "--image", "a.png" } }) |argv|
        try t.expectError(error.ImageNeedsPrompt, testParse(ar.allocator(), argv, true));
}

test "--resume without an id opens the picker in a terminal; elsewhere it still needs one" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const picked = try testParse(a, &.{ "hanu", "--resume" }, true);
    try t.expect(picked.pick and picked.session == null and picked.action == .run);
    try t.expect((try testParse(a, &.{ "hanu", "--resume", "--model", "m" }, true)).pick);
    try t.expect((try testParse(a, &.{ "hanu", "advisor", "--resume" }, true)).pick);
    try t.expect(!(try testParse(a, &.{ "hanu", "--resume", "sid" }, true)).pick);
    try t.expectError(error.ResumeNeedsId, testParse(a, &.{ "hanu", "--resume" }, false));
    try t.expectError(error.ResumeNeedsId, testParse(a, &.{ "hanu", "--resume", "-p", "x" }, true));
    try t.expectError(error.ResumeNeedsId, testParse(a, &.{ "hanu", "--resume", "--json-events" }, true));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "--resume", "-c" }, true));
    // A bare --resume takes no word that starts with a dash as its id.
    const gw = try testParse(a, &.{ "hanu", "--resume", "--base-url", "http://gw/v1" }, true);
    try t.expect(gw.pick and gw.session == null);
    try t.expectEqualDeep(@as([]const Text, &.{ "--base-url", "http://gw/v1" }), gw.flags);
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "--resume", "-zz" }, true));
    try t.expectError(error.ResumeNeedsId, testParse(a, &.{ "hanu", "--resume", "-zz" }, false));
}

test "--resume-project without --resume is a usage error" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    try std.testing.expectError(error.UnknownOption, testParse(ar.allocator(), &.{ "hanu", "--resume-project", "aaaa" }, true));
}

test "parser carries every config flag spelling and keeps repeated options in argv order" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Take spellings (including aliases) from the parser table. The exhaustive
    // switch requires new option kinds to be classified as carried or not.
    for (cli.option_list) |entry| {
        const flag, const rule = entry;
        const value: ?Text = switch (rule.kind) {
            .boolean => null,
            .model => "gpt-6.2-sol",
            .effort => "high",
            .base_url => "http://gw/v1",
            .key_env => "WORK_KEY",
            .headers => "{}",
            .rsi_mode => "manual",
            .value => if (eq(u8, flag, "--transport")) "ws" else if (eq(u8, flag, "--theme")) "light" else "30",
            .literal,
            .once,
            .image,
            .resume_id,
            .fork,
            .events,
            .max_turns,
            .max_cost,
            .timeout,
            .hard_limits,
            .heartbeat,
            .handoff,
            .no_handoff,
            .handoff_note,
            .no_handoff_note,
            .resume_project,
            .resume_choice,
            .task_value,
            .cont,
            .column,
            .format,
            .older,
            .project,
            .name,
            .session_id,
            .cwd,
            .offline,
            .refresh,
            .run_purpose,
            .prompt_overlay,
            .memory,
            .global,
            .role,
            .base_rev,
            .receipt,
            .id,
            .family,
            .hypothesis,
            .rationale,
            .scope,
            .samples,
            .support,
            .contrary,
            .project_ref,
            .node,
            .rating,
            .kind,
            .note,
            .acceptance,
            .all,
            .since,
            .open,
            .include_implicit,
            .status,
            .proposal,
            .ref,
            .help,
            .version,
            => continue,
        };
        const words = [_]Text{ "hanu", flag, value orelse "" };
        const argv = words[0..if (value == null) 2 else 3];
        try t.expectEqualDeep(argv[1..], (try testParse(a, argv, true)).flags);
    }

    const repeated: []const Text = &.{ "hanu", "--retry-max-delay-ms", "500", "--no-store", "--retry-max-delay-ms", "100" };
    try t.expectEqualDeep(repeated[1..], (try testParse(a, repeated, true)).flags);
}

test "an interactive run keeps every flag a /resume relaunch carries, and nothing that chose the session" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Case = struct { []const Text, []const Text };
    const cases = [_]Case{
        // The gateway, key variable and model stay, as spelled; -C, the role,
        // the name and the first prompt do not.
        .{
            &.{ "hanu", "-C", "proj", "advisor", "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "-n", "old", "--reasoning-effort", "high", "--model", "gpt-6.2-sol", "fix the test" },
            &.{ "--base-url", "http://gw/v1", "--api-key-env", "WORK_KEY", "--reasoning-effort", "high", "--model", "gpt-6.2-sol" },
        },
        .{ &.{ "hanu", "-c", "--effort", "high", "--store" }, &.{ "--effort", "high", "--store" } },
        .{ &.{ "hanu", "--continue", "--fork", "--theme", "light", "--no-auto-retry" }, &.{ "--theme", "light", "--no-auto-retry" } },
        .{ &.{ "hanu", "--resume", "prev", "--theme", "light", "--", "-starts with a dash" }, &.{ "--theme", "light" } },
        .{ &.{ "hanu", "agent", "--session-id", "fixed", "--extra-headers", "X-A: 1", "hello" }, &.{ "--extra-headers", "X-A: 1" } },
        .{ &.{"hanu"}, &.{} },
        // A bare --resume, which opened the picker, takes no word that starts with a dash.
        .{ &.{ "hanu", "--resume", "--base-url", "http://gw/v1" }, &.{ "--base-url", "http://gw/v1" } },
        .{ &.{ "hanu", "--theme", "light", "--resume" }, &.{ "--theme", "light" } },
        // A process a relaunch started relaunches again: the old project goes.
        .{ &.{ "hanu", "--resume", "prev", "--resume-project", "aaaa", "--theme", "light" }, &.{ "--theme", "light" } },
    };
    for (cases) |c| try t.expectEqualDeep(c[1], (try testParse(a, c[0], true)).flags);
}

test "new sessions take a name and a caller-chosen id; -C comes first" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const named = try testParse(a, &.{ "hanu", "-C", "/w", "-n", "flaky test", "--session-id", "run-7", "-p", "x" }, false);
    try t.expectEqualStrings("flaky test", named.name.?);
    try t.expectEqualStrings("run-7", named.new_id.?);
    try t.expectEqualStrings("/w", named.cwd.?);
    try t.expectError(error.InvalidSession, testParse(a, &.{ "hanu", "--session-id", "a/b", "-p", "x" }, false));
    try t.expectError(error.InvalidName, testParse(a, &.{ "hanu", "-n", "bad\nname", "-p", "x" }, false));
    try t.expectError(error.InvalidName, testParse(a, &.{ "hanu", "-n", "\u{202e}x", "-p", "x" }, false));
    // The rule /rename applies: no space at either end.
    for ([_][]const u8{ " padded", "padded ", "\u{a0}padded", "padded\u{3000}" }) |name|
        try t.expectError(error.InvalidName, testParse(a, &.{ "hanu", "-n", name, "-p", "x" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "--resume", "s", "-n", "x" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "-c", "--session-id", "x" }, true));
    try t.expectError(error.MisplacedOption, testParse(a, &.{ "hanu", "session", "list", "-C", "/w" }, false));
    try t.expectError(error.MisplacedOption, testParse(a, &.{ "hanu", "-p", "x", "--cwd", "/w" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "-C" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "-C", "--help" }, false));
    // -C alone behaves like a bare hanu: help without a terminal, the TUI with one.
    try t.expect((try testParse(a, &.{ "hanu", "-C", "/w" }, false)).action == .help);
    try t.expectEqualStrings("/w", (try testParse(a, &.{ "hanu", "-C", "/w" }, true)).cwd.?);
}

test "object usage errors name the problem and the command" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = "Run 'hanu --help' (or 'hanu <command> --help') for usage.\n";
    const cases = [_]struct { argv: []const Text, tty: bool = false, err: Text }{
        .{ .argv = &.{ "hanu", "modle" }, .err = "error: unknown command 'modle'\nDid you mean 'model'?\n" ++ top },
        .{ .argv = &.{ "hanu", "sesion", "list" }, .err = "error: unknown command 'sesion'\nDid you mean 'session'?\n" ++ top },
        .{ .argv = &.{ "hanu", "session", "lst" }, .err = "error: unknown action 'lst' for 'hanu session'\nDid you mean 'list'?\nRun 'hanu session --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session" }, .err = "error: missing action for 'hanu session': list show log rm prune export\nRun 'hanu session --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "config", "-f", "json" }, .err = "error: missing action for 'hanu config': show get set\nRun 'hanu config --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "show" }, .err = "error: 'hanu session show' needs SESSION\nRun 'hanu session show --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "config", "set", "theme" }, .err = "error: 'hanu config set' needs VALUE\nRun 'hanu config set --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "prune" }, .err = "error: 'hanu session prune' needs --older DURATION\nRun 'hanu session prune --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "prune", "--older", "30x" }, .err = "error: invalid duration '30x': use a whole number followed by s, m, h, d or w, like 30d\nRun 'hanu session prune --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "list", "-c", "nme" }, .err = "error: unknown column 'nme' for 'hanu session list'\nDid you mean 'name'?\nColumns: id name last_activity role model first_message status launch_path head branch git_branch turns complete\nRun 'hanu session list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "list", "-f", "yaml" }, .err = "error: invalid format 'yaml' for 'hanu session list': use table or json\nRun 'hanu session list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "export", "sid", "-f", "table" }, .err = "error: invalid format 'table' for 'hanu session export': use json or md\nRun 'hanu session export --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "rm", "../x" }, .err = "error: invalid session id '../x'\nRun 'hanu session rm --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "rm", "a", "b" }, .err = "error: unexpected argument 'b'\nRun 'hanu session rm --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "config", "set", "base_url", "http://x", "--project" }, .err = "error: 'base_url' is a user-only key; .hanu/config.json cannot set it\nRun 'hanu config set --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "config", "set", "--project", "extra_headers", "{}" }, .err = "error: 'extra_headers' is a user-only key; .hanu/config.json cannot set it\nRun 'hanu config set --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "config", "get", "them" }, .err = "error: unknown config key 'them'\nDid you mean 'theme'?\nRun 'hanu config get --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "model", "list", "-p", "x" }, .err = "error: option '-p' does not apply to 'hanu model list'\nRun 'hanu model list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "model", "list", "--ofline" }, .err = "error: unknown option '--ofline'\nDid you mean '--offline'?\nRun 'hanu model list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "model", "list", "--offline", "--refresh" }, .err = "error: '--offline' and '--refresh' cannot be combined\nRun 'hanu model list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "model", "list", "--base-url", "a", "--base-url", "b" }, .err = "error: option '--base-url' is given more than once\nRun 'hanu model list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "session", "list", "-C", "x" }, .err = "error: '-C' must come first, as in 'hanu -C DIR session list'\nRun 'hanu session list --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "--resume" }, .err = "error: '--resume' needs a session id; 'hanu session list' shows the sessions here\n" ++ top },
        .{ .argv = &.{ "hanu", "--resume", "-p", "x" }, .err = "error: '--resume' needs a session id; 'hanu session list' shows the sessions here\n" ++ top },
        .{ .argv = &.{ "hanu", "-c", "--resume", "s" }, .tty = true, .err = "error: '-c' and '--resume' cannot be combined\n" ++ top },
        .{ .argv = &.{ "hanu", "help", "session", "lst" }, .err = "error: unknown action 'lst' for 'hanu session'\nDid you mean 'list'?\nRun 'hanu session --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "help", "session", "list", "x" }, .err = "error: unexpected argument 'x'\nRun 'hanu session list --help' for usage.\n" },
    };
    for (cases) |c| {
        const r = try testStart(a, c.argv, c.tty);
        t.expectEqualStrings(c.err, r.err) catch |e| {
            std.debug.print("argv: {s}\n", .{show(a, c.argv)});
            return e;
        };
        try t.expect(r.code == 2 and r.out.len == 0);
    }
}

fn expectHelpWidth(topic: cli.Topic) !void {
    var lines = std.mem.splitScalar(u8, help(topic), '\n');
    while (lines.next()) |line| {
        if (output.width(line) > 80) {
            std.debug.print("Help exceeds 80 columns: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
}

test "every help page fits an 80-column terminal" {
    try expectHelpWidth(.top);
    for (std.meta.tags(cli.Verb)) |v| try expectHelpWidth(.{ .verb = v });
    for (std.meta.tags(cli.Object)) |o| try expectHelpWidth(.{ .object = o });
    for (std.meta.tags(Command)) |c| try expectHelpWidth(.{ .command = c });
}

test "help OBJECT [ACTION] prints the same page as --help" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const pairs = [_][2][]const Text{
        .{ &.{ "hanu", "help" }, &.{ "hanu", "--help" } },
        .{ &.{ "hanu", "help", "session" }, &.{ "hanu", "session", "--help" } },
        .{ &.{ "hanu", "help", "session", "list" }, &.{ "hanu", "session", "list", "--help" } },
        .{ &.{ "hanu", "help", "session", "list" }, &.{ "hanu", "session", "list", "-c", "id", "-h" } },
        .{ &.{ "hanu", "help", "model", "show" }, &.{ "hanu", "model", "show", "x", "-h" } },
        .{ &.{ "hanu", "help", "config", "set" }, &.{ "hanu", "config", "set", "--project", "--help" } },
        .{ &.{ "hanu", "help", "config" }, &.{ "hanu", "config", "nope", "-h" } },
        .{ &.{ "hanu", "help", "task" }, &.{ "hanu", "task", "--help" } },
        .{ &.{ "hanu", "help", "advisor" }, &.{ "hanu", "advisor", "-h" } },
    };
    for (pairs) |p| {
        const x = try testStart(a, p[0], false);
        const y = try testStart(a, p[1], false);
        t.expect(x.code == 0 and y.code == 0 and x.err.len == 0 and eq(u8, x.out, y.out)) catch |e| {
            std.debug.print("{s} vs {s}:\n{s}\n---\n{s}{s}\n", .{ show(a, p[0]), show(a, p[1]), x.out, y.out, y.err });
            return e;
        };
    }
    for (std.meta.tags(Command)) |c| {
        const page = help(.{ .command = c });
        try t.expect(std.mem.startsWith(u8, page, "Usage: hanu "));
        try t.expect(std.mem.indexOf(u8, page, spec(c).example) != null);
        try t.expect(std.mem.indexOf(u8, help(.{ .object = cli.path(c).object }), spec(c).brief) != null);
    }
    try t.expect(std.mem.indexOf(u8, help(.{ .command = .session_export }), "usage_by_model") != null);
    const models = help(.{ .command = .model_list });
    const synopsis = "Usage: hanu model list [-f table|json] [-c COLUMN]... [options]\n" ++
        "       hanu model list --memory [-f table|json] [--rsi-mode off|manual]\n";
    try t.expect(std.mem.startsWith(u8, models, synopsis));
    const list = help(.{ .command = .session_list });
    try t.expect(std.mem.indexOf(u8, list, "Usage: hanu session list [-f table|json] [-c COLUMN]...\n") != null);
    try t.expect(std.mem.indexOf(u8, list, "Table default: id, name, last_activity, role, model, first_message\n") != null);
}

test "chat lines parse as before" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Want = struct {
        argv: []const Text,
        tty: bool = false,
        action: Action,
        role: ?Role = null,
        session: ?Text = null,
        prompt: ?Text = null,
        json: bool = false,
        once: bool = false,
        images: []const Text = &.{},
        flags: []const Text = &.{},
    };
    const cases = [_]Want{
        .{ .argv = &.{"hanu"}, .tty = true, .action = .run },
        .{ .argv = &.{ "hanu", "fix it" }, .tty = true, .action = .run, .prompt = "fix it" },
        .{ .argv = &.{ "hanu", "--", "session" }, .tty = true, .action = .run, .prompt = "session" },
        .{ .argv = &.{ "hanu", "advisor" }, .tty = true, .action = .run, .role = .advisor },
        .{ .argv = &.{ "hanu", "-p", "explain" }, .action = .run, .prompt = "explain", .once = true },
        .{ .argv = &.{ "hanu", "-p", "list", "--json-events" }, .action = .run, .prompt = "list", .once = true, .json = true },
        .{ .argv = &.{ "hanu", "-p", "look", "--image", "a.png", "--image", "b.jpg" }, .action = .run, .prompt = "look", .once = true, .images = &.{ "a.png", "b.jpg" } },
        .{ .argv = &.{ "hanu", "--json-events" }, .action = .run, .json = true },
        .{ .argv = &.{ "hanu", "--resume", "sid" }, .action = .run, .session = "sid" },
        .{ .argv = &.{ "hanu", "--resume", "sid", "-p", "/rewind 3" }, .action = .run, .session = "sid", .prompt = "/rewind 3", .once = true },
        .{ .argv = &.{ "hanu", "--model", "m", "--effort", "high", "-p", "x" }, .action = .run, .prompt = "x", .once = true, .flags = &.{ "--model", "m", "--effort", "high" } },
        .{ .argv = &.{ "hanu", "--no-auto-retry", "--retry-max", "3", "-p", "x" }, .action = .run, .prompt = "x", .once = true, .flags = &.{ "--no-auto-retry", "--retry-max", "3" } },
        .{ .argv = &.{ "hanu", "--theme", "dawn" }, .tty = true, .action = .run, .flags = &.{ "--theme", "dawn" } },
        .{ .argv = &.{ "hanu", "status", "--model", "m", "--effort", "high" }, .action = .status, .flags = &.{ "--model", "m", "--effort", "high" } },
        .{ .argv = &.{ "hanu", "probe", "--transport", "ws" }, .action = .probe, .flags = &.{ "--transport", "ws" } },
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "60", "--", "make test" }, .action = .task, .flags = &.{ "watch", "--timeout-s", "60", "--", "make test" } },
    };
    for (cases) |w| {
        const got = try testParse(a, w.argv, w.tty);
        try t.expectEqual(w.action, got.action);
        try t.expectEqual(w.role, got.role);
        try t.expectEqual(w.json, got.json);
        try t.expectEqual(w.once, got.print_once);
        try t.expectEqualDeep(w.images, got.images);
        if (w.session) |s| try t.expectEqualStrings(s, got.session.?) else try t.expect(got.session == null);
        if (w.prompt) |s| try t.expectEqualStrings(s, got.prompt.?) else try t.expect(got.prompt == null);
        try t.expectEqual(w.flags.len, got.flags.len);
        for (w.flags, got.flags) |x, y| try t.expectEqualStrings(x, y);
    }
    try t.expectEqualStrings("agent", (try testParse(a, &.{ "hanu", "--", "agent" }, true)).prompt.?);
    try t.expect((try testParse(a, &.{ "hanu", "advisor", "x", "--resume", "sid" }, true)).role == .advisor);
    try t.expectError(error.MissingPrompt, testParse(a, &.{ "hanu", "agent" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "agent", "--model", "-p", "x" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "agent", "x", "-p", "y" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "probe", "--effort", "low", "--reasoning-effort", "low" }, false));
    try t.expectEqual(2, (try testParse(a, &.{ "hanu", "--store", "--no-store", "-p", "x" }, false)).flags.len);
    try t.expectEqual(4, (try testParse(a, &.{ "hanu", "model", "list", "--extra-headers", "{}", "--extra-headers", "{}" }, false)).flags.len);
    for ([_]Text{ "-p", "--resume", "--effort", "--theme", "--json-events", "--model" }) |flag| try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "model", "list", flag }, false));
}

test "-h and --help print the help of their command in any option position" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = "Usage: hanu [-C DIR] [agent|advisor]";
    const cases = [_]struct { argv: []const Text, head: Text }{
        .{ .argv = &.{ "hanu", "-h" }, .head = top },
        .{ .argv = &.{ "hanu", "--help" }, .head = top },
        .{ .argv = &.{ "hanu", "-C", "/x", "--help" }, .head = top },
        .{ .argv = &.{ "hanu", "-p", "x", "--help" }, .head = top },
        .{ .argv = &.{ "hanu", "--modle", "x", "-h" }, .head = top },
        .{ .argv = &.{ "hanu", "agent", "x", "--help" }, .head = "Usage: hanu [-C DIR] [agent]" },
        .{ .argv = &.{ "hanu", "advisor", "-h" }, .head = "Usage: hanu [-C DIR] advisor" },
        .{ .argv = &.{ "hanu", "model", "list", "--offline", "-h" }, .head = "Usage: hanu model list" },
        .{ .argv = &.{ "hanu", "help", "status" }, .head = "Usage: hanu status" },
        .{ .argv = &.{ "hanu", "probe", "--help" }, .head = "Usage: hanu probe" },
        .{ .argv = &.{ "hanu", "skill", "-h" }, .head = "Usage: hanu skill <action>" },
        .{ .argv = &.{ "hanu", "session", "log", "--help" }, .head = "Usage: hanu session log SESSION" },
        .{ .argv = &.{ "hanu", "session", "log", "sid", "-h" }, .head = "Usage: hanu session log SESSION" },
        .{ .argv = &.{ "hanu", "task", "--help" }, .head = "Usage: hanu task" },
        .{ .argv = &.{ "hanu", "task", "watch", "-h", "--", "make" }, .head = "Usage: hanu task" },
    };
    for ([_]bool{ true, false }) |tty| for (cases) |c| {
        const r = try testStart(a, c.argv, tty);
        t.expect(r.code == 0 and r.err.len == 0) catch |e| {
            std.debug.print("{s}: code={?d} err={s}\n", .{ show(a, c.argv), r.code, r.err });
            return e;
        };
        try t.expect(std.mem.indexOf(u8, r.out, c.head) != null);
        if (c.head.ptr != top.ptr) try t.expect(std.mem.indexOf(u8, r.out, top) == null);
    };
    // Literal text is never an option: the -p value, after --, and a task command.
    const literal = (try testStart(a, &.{ "hanu", "-p", "--help" }, false)).args.?;
    try t.expectEqualStrings("--help", literal.prompt.?);
    try t.expectEqualStrings("-h", (try testStart(a, &.{ "hanu", "--", "-h" }, true)).args.?.prompt.?);
    const task = (try testStart(a, &.{ "hanu", "task", "watch", "--timeout-s", "5", "--", "-h" }, false)).args.?;
    try t.expect(task.action == .task and task.flags.len == 5);
}

test "-V and --version print the build version and exit 0" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const Text{
        &.{ "hanu", "-V" },
        &.{ "hanu", "--version" },
        &.{ "hanu", "model", "list", "--version" },
        &.{ "hanu", "-p", "x", "-V" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        try t.expect(r.code == 0 and r.err.len == 0);
        try t.expectEqualStrings("hanu " ++ version ++ "\n", r.out);
    }
}

test "chat usage errors name the argument, suggest a near match and exit 2 on stderr" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu --help' (or 'hanu <command> --help') for usage.\n";
    const cases = [_]struct { argv: []const Text, tty: bool = false, err: Text }{
        .{ .argv = &.{ "hanu", "--modle", "x" }, .err = "error: unknown option '--modle'\nDid you mean '--model'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "-p", "x", "--model" }, .err = "error: option '--model' needs a value\n" ++ hint },
        .{ .argv = &.{ "hanu", "foo" }, .err = "error: unknown command 'foo'\n" ++ hint },
        .{ .argv = &.{ "hanu", "--xyzzy" }, .err = "error: unknown option '--xyzzy'\n" ++ hint },
        .{ .argv = &.{ "hanu", "-v" }, .err = "error: unknown option '-v'\nDid you mean '-V'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "--theme" }, .tty = true, .err = "error: option '--theme' needs a value\n" ++ hint },
        .{ .argv = &.{ "hanu", "agent" }, .err = "error: no prompt: use -p PROMPT, --json-events or --resume SESSION\nRun 'hanu agent --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "look", "--image", "x" }, .tty = true, .err = "error: --image requires -p PROMPT\n" ++ hint },
        .{ .argv = &.{ "hanu", "-p", "x", "extra" }, .err = "error: unexpected argument 'extra'\n" ++ hint },
        .{ .argv = &.{ "hanu", "--resume", "a/b" }, .err = "error: invalid session id 'a/b'\n" ++ hint },
    };
    for (cases) |c| {
        const r = try testStart(a, c.argv, c.tty);
        t.expectEqualStrings(c.err, r.err) catch |e| {
            std.debug.print("argv: {s}\n", .{show(a, c.argv)});
            return e;
        };
        try t.expect(r.code == 2 and r.out.len == 0);
    }
}

test "option values keep -h and -V as text; help follows the command's grammar" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const Text{
        &.{ "hanu", "--model", "-h" },
        &.{ "hanu", "session", "list", "-c", "-V" },
        &.{ "hanu", "-p", "x", "--effort", "-V" },
        &.{ "hanu", "task", "watch", "--timeout-s", "-h", "--", "true" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        t.expect(r.out.len == 0) catch |e| {
            std.debug.print("{s}: printed {s}\n", .{ show(a, argv), r.out });
            return e;
        };
    }
    // A bare --resume takes no word that starts with a dash: -h asks for help.
    try t.expectEqualStrings(help(.top), (try testStart(a, &.{ "hanu", "--resume", "-h" }, false)).out);
    try t.expectEqualStrings("--help", (try testStart(a, &.{ "hanu", "agent", "-p", "--help" }, false)).args.?.prompt.?);
    // model list takes no prompt, so -p does not swallow the help request.
    const models = try testStart(a, &.{ "hanu", "model", "list", "-p", "--help" }, false);
    try t.expect(models.code == 0 and std.mem.startsWith(u8, models.out, "Usage: hanu model list"));
}

test "malformed task requests are usage errors" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu task --help' for usage.\n";
    const cases = [_]struct { argv: []const Text, err: Text }{
        .{ .argv = &.{ "hanu", "task", "lss" }, .err = "error: unknown task command 'lss'\nDid you mean 'ls'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "task" }, .err = "error: missing task command: watch, ls or cancel\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "watch", "true" }, .err = "error: invalid arguments for 'hanu task watch'\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "watch", "--", "true" }, .err = "error: watch needs --timeout-s N (estimate the run time; 1..86400)\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "0", "--", "true" }, .err = "error: invalid arguments for 'hanu task watch'\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "cancel", "7" }, .err = "error: invalid arguments for 'hanu task cancel'\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "ls", "--cursor", "-h" }, .err = "error: invalid arguments for 'hanu task ls'\n" ++ hint },
        // -- ends option scanning even where --timeout-s expects its value.
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "--", "-h" }, .err = "error: invalid arguments for 'hanu task watch'\n" ++ hint },
    };
    for (cases) |c| {
        const r = try testStart(a, c.argv, false);
        try t.expectEqualStrings(c.err, r.err);
        try t.expect(r.code == 2 and r.out.len == 0);
    }
    for ([_][]const Text{ &.{ "hanu", "task", "ls" }, &.{ "hanu", "task", "cancel", "bg-1-2-1" }, &.{ "hanu", "task", "watch", "--timeout-s", "60", "--", "make test" } }) |argv|
        try t.expect((try testStart(a, argv, false)).args.?.action == .task);
}

test "diagnostics escape control bytes in quoted arguments" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu --help' (or 'hanu <command> --help') for usage.\n";
    try t.expectEqualStrings("error: unknown option '--bad\\x0aforged'\n" ++ hint, (try testStart(a, &.{ "hanu", "--bad\nforged" }, false)).err);
    try t.expectEqualStrings("error: unknown command '\\x1b[2J\\x7f\\\\'\n" ++ hint, (try testStart(a, &.{ "hanu", "\x1b[2J\x7f\\" }, false)).err);
    try t.expectEqualStrings("error: unknown command '\\xc2\\x9b修复'\n" ++ hint, (try testStart(a, &.{ "hanu", "\u{9b}修复" }, false)).err);
    // Bidi and other format characters could reorder or hide the line.
    try t.expectEqualStrings("error: unknown command '\\u{202e}ab\\u{2066}\\u{200b}'\n" ++ hint, (try testStart(a, &.{ "hanu", "\u{202e}ab\u{2066}\u{200b}" }, false)).err);
}

test "help lists every HANU_* setting and the user-only keys" {
    const t = std.testing;
    for ([_]Text{ "HANU_STORE", "HANU_WS_SOFT_TTL_S", "HANU_WS_IDLE_TTL_S", "HANU_EXTRA_HEADERS", "User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env,\n  worker_api_key_env" }) |want|
        try t.expect(std.mem.indexOf(u8, help(.top), want) != null);
    try t.expect(std.mem.indexOf(u8, help(.{ .verb = .probe }), "--reasoning-effort") != null);
    try t.expect(std.mem.indexOf(u8, help(.{ .verb = .agent }), "themes/<name>.json") == null);
    // Every user-only key in config is listed in the help line and refused by set --project.
    for (config.keys) |k| if (k.user_only) try t.expect(std.mem.indexOf(u8, help(.top), k.name) != null);
}

test "--fork requires a source and gives the new session its own name and id" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try testParse(a, &.{ "hanu", "--resume", "old", "--fork", "-n", "trial", "--session-id", "new" }, true);
    try t.expectEqualStrings("old", p.session.?);
    try t.expectEqualStrings("new", p.new_id.?);
    try t.expectEqualStrings("trial", p.name.?);
    const recent = try testParse(a, &.{ "hanu", "--fork", "-c", "--session-id", "fork", "-n", "saved" }, false);
    try t.expect(recent.cont and recent.fork and p.fork);
    try t.expectError(error.ForkNeedsSource, testParse(a, &.{ "hanu", "--fork" }, true));
    try t.expectError(error.ForkNeedsSource, testParse(a, &.{ "hanu", "--resume", "--fork" }, true));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "--resume", "old", "--fork", "-c" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "-c", "--fork", "--fork" }, false));
}

test "MCP help aliases, literal tool names and three call arguments" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "", "ls", "show", "call" }) |action| {
        const x = try testStart(a, if (action.len == 0) &.{ "hanu", "help", "mcp" } else &.{ "hanu", "help", "mcp", action }, false);
        const y = try testStart(a, if (action.len == 0) &.{ "hanu", "mcp", "--help" } else &.{ "hanu", "mcp", action, "--help" }, false);
        try t.expectEqual(0, x.code);
        try t.expectEqualStrings(x.out, y.out);
    }
    for ([_]Text{ "[]", "{} {}", "{", "{\"x\":1,\"x\":2}" }) |bad| {
        const result = try testStart(a, &.{ "hanu", "mcp", "call", "notes", "echo", bad }, false);
        try t.expectEqual(2, result.code);
        try t.expect(std.mem.find(u8, result.err, "JSON object") != null);
    }
    const args = try testParse(a, &.{ "hanu", "-C", "/tmp", "mcp", "call", "notes", "--format", "json", "-c", "tool", "--column", "content", "--", "--help", "{}" }, false);
    try t.expectEqualStrings("/tmp", args.cwd.?);
    try t.expectEqual(Format.json, args.format.?);
    try t.expectEqualStrings("tool", args.columns[0]);
    try t.expectEqualStrings("content", args.columns[1]);
    try t.expectEqualStrings("--help", args.targets[1]);
    try t.expectEqualStrings("{}", args.targets[2]);
}

test "value options consume help and version tokens even when probe rejects the option" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const numeric = [_]Text{ "--retry-max", "--retry-max-delay-ms", "--context-window", "--context-budget", "--ws-soft-ttl-s", "--ws-idle-ttl-s" };
    for ([_]Text{ "-h", "--help", "-V", "--version", "--model", "bad" }) |operand| {
        for (numeric ++ [_]Text{ "--theme", "--max-turns" }) |flag| {
            const probe = try testStart(a, &.{ "hanu", "probe", flag, operand }, false);
            try t.expectEqual(2, probe.code);
            try t.expectEqualStrings("", probe.out);
            try t.expect(std.mem.find(u8, probe.err, "does not apply to 'hanu probe'") != null);
        }
        for (numeric) |flag| {
            const status = try testStart(a, &.{ "hanu", "status", flag, operand }, false);
            try t.expectEqual(2, status.code);
            try t.expect(std.mem.startsWith(u8, status.err, "error: invalid value for '"));
        }
    }
    const later = try testStart(a, &.{ "hanu", "probe", "--retry-max", "bad", "-h" }, false);
    try t.expectEqualStrings(help(.{ .verb = .probe }), later.out);
}

test "probe rejects the nine run settings but carries both store modes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{ "--theme", "--retry-max", "--retry-max-delay-ms", "--context-window", "--context-budget", "--ws-soft-ttl-s", "--ws-idle-ttl-s", "--auto-retry", "--no-auto-retry" }) |flag| {
        var args = [_]Text{ "hanu", "probe", flag, if (eq(u8, flag, "--theme")) "dawn" else "3" };
        const n: usize = if (std.mem.endsWith(u8, flag, "auto-retry")) 3 else 4;
        const result = try testStart(a, args[0..n], false);
        try t.expectEqual(2, result.code);
        try t.expect(std.mem.find(u8, result.err, "does not apply to 'hanu probe'") != null);
        args[1] = "status";
        try t.expectEqualDeep(@as([]const Text, args[2..n]), (try testParse(a, args[0..n], false)).flags);
    }
    for ([_]Text{ "--store", "--no-store" }) |flag| {
        const probe = try testParse(a, &.{ "hanu", "probe", flag }, false);
        try t.expectEqual(.probe, probe.action);
        try t.expectEqualStrings(flag, probe.flags[0]);
    }
}

test "object option terminators keep dash-prefixed targets literal" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{ "session", "model", "skill" }) |object| {
        const args = try testParse(a, &.{ "hanu", object, "show", "-f", "json", "--", "-weird" }, false);
        try t.expectEqualStrings("-weird", args.targets[0]);
        try t.expectEqual(.json, args.format.?);
        try t.expectEqualStrings("--help", (try testParse(a, &.{ "hanu", object, "show", "--", "--help" }, false)).targets[0]);
        try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", object, "show", "-weird" }, false));
        _ = try testParse(a, &.{ "hanu", object, "list", "--" }, false);
    }
    try t.expectEqualStrings("-V", (try testParse(a, &.{ "hanu", "config", "set", "model", "--", "-V" }, false)).targets[1]);
    try t.expectEqualStrings("-sid", (try testParse(a, &.{ "hanu", "usage", "--agents", "--", "-sid" }, false)).targets[0]);
    try t.expectError(error.UnexpectedArgument, testParse(a, &.{ "hanu", "session", "list", "--", "--help" }, false));
}

test "gateway options repeat on runs but not catalog queries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Text{ "--base-url", "--api-key-env" }) |flag| {
        const run = try testParse(a, &.{ "hanu", "-p", "x", flag, "first", flag, "last" }, false);
        try t.expectEqualDeep(@as([]const Text, &.{ flag, "first", flag, "last" }), run.flags);
        try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "model", "list", flag, "first", flag, "last" }, false));
    }
}

test "top help covers the config environment and hard budget exit codes" {
    const t = std.testing;
    for (config.keys) |key| if (key.env) |name| try t.expect(std.mem.find(u8, help(.top), name) != null);
    for ([_]Text{ "HANU_LANGUAGE", "HANU_HANDOFF_NOTE", "3 hard limit", "124 hard timeout" }) |text|
        try t.expect(std.mem.find(u8, help(.top), text) != null);
}

test "late help or JSON events survive earlier usage errors but not literal prompts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try testStart(a, &.{ "hanu", "--handoff", "", "--json-events" }, false);
    try t.expect(std.mem.startsWith(u8, missing.err, "error: option '--handoff' needs a value\n"));
    const json = try testStart(a, &.{ "hanu", "--bad", "--json-events" }, false);
    try t.expectEqual(2, json.code);
    try t.expect(std.mem.find(u8, json.out, "UnknownOption") != null);
    for ([_]Text{ "--", "-p" }) |marker| {
        const plain = try testStart(a, &.{ "hanu", "--bad", marker, "--json-events" }, false);
        try t.expectEqual(2, plain.code);
        try t.expectEqualStrings("", plain.out);
    }
    try t.expectEqualStrings(help(.top), (try testStart(a, &.{ "hanu", "--model", "-p", "x", "-h" }, false)).out);
    try t.expectEqual(2, (try testStart(a, &.{ "hanu", "-C", "-h" }, false)).code);
}

test "--run-purpose parses normal|eval|rsi, stays out of config flags, and rejects config.json" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    for ([_]struct { Text, config.RunPurpose }{
        .{ "normal", .normal },
        .{ "eval", .eval },
        .{ "rsi", .rsi },
    }) |case| {
        const p = try testParse(a, &.{ "hanu", "--run-purpose", case[0], "-p", "hi" }, false);
        try t.expectEqual(case[1], p.run_purpose.?);
        try t.expectEqual(@as(usize, 0), p.flags.len);
        try t.expectEqual(@as(usize, 0), p.carry.len);
        const adv = try testParse(a, &.{ "hanu", "advisor", "--run-purpose", case[0] }, true);
        try t.expectEqual(case[1], adv.run_purpose.?);
    }

    var env = std.process.Environ.Map.init(a);
    try t.expectEqual(config.RunPurpose.normal, try config.runPurpose(&env, null));
    try env.put("HANU_RUN_PURPOSE", "rsi");
    try t.expectEqual(config.RunPurpose.rsi, try config.runPurpose(&env, null));
    try t.expectEqual(config.RunPurpose.eval, try config.runPurpose(&env, .eval));

    try t.expectError(error.InvalidRunPurpose, testParse(a, &.{ "hanu", "--run-purpose", "bogus", "-p", "x" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "--run-purpose", "eval", "--run-purpose", "rsi", "-p", "x" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--run-purpose" }, true));
    for ([_][]const Text{
        &.{ "hanu", "probe", "--run-purpose", "eval" },
        &.{ "hanu", "status", "--run-purpose", "eval" },
        &.{ "hanu", "session", "list", "--run-purpose", "eval" },
        &.{ "hanu", "feedback", "list", "--run-purpose", "eval" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        try t.expectEqual(2, r.code);
        try t.expect(std.mem.find(u8, r.err, "does not apply") != null);
    }
    try t.expectError(error.UnknownKey, testParse(a, &.{ "hanu", "config", "set", "run_purpose", "eval" }, false));
    try t.expect(std.mem.find(u8, help(.top), "HANU_RUN_PURPOSE") != null);
    try t.expect(std.mem.find(u8, help(.top), "--run-purpose") != null);
}

test "Phase 1 feedback CLI grammar parses all actions and validates bounds" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const added = try testParse(a, &.{
        "hanu",   "feedback", "add",    "sid-1",     "--node",       "42",       "--rating", "down",
        "--kind", "prompt",   "--note", "lost rule", "--acceptance", "rejected", "-f",       "json",
    }, false);
    try t.expectEqual(Command.feedback_add, added.command.?);
    try t.expectEqualStrings("sid-1", added.targets[0]);
    try t.expectEqual(@as(?u64, 42), added.fb_node);
    try t.expectEqual(runtime.feedback.uf.Rating.down, added.fb_rating.?);
    try t.expectEqual(runtime.feedback.uf.Kind.prompt, added.fb_kind);
    try t.expectEqualStrings("lost rule", added.fb_note.?);
    try t.expectEqual(runtime.feedback.uf.Acceptance.rejected, added.fb_acceptance.?);
    try t.expectEqual(Format.json, added.format.?);

    const listed = try testParse(a, &.{ "hanu", "feedback", "list", "--all", "--since", "7d", "--open", "-f", "json", "-c", "id", "-c", "note" }, false);
    try t.expectEqual(Command.feedback_list, listed.command.?);
    try t.expect(listed.all and !listed.project and listed.open_only);
    try t.expectEqual(@as(?u64, 7 * 86400), listed.since_s);
    try t.expectEqual(@as(usize, 2), listed.columns.len);

    const shown = try testParse(a, &.{ "hanu", "feedback", "show", "fb-19", "-f", "json" }, false);
    try t.expectEqual(Command.feedback_show, shown.command.?);
    try t.expectEqualStrings("fb-19", shown.targets[0]);
    try t.expectEqual(Format.json, shown.format.?);

    const resolved = try testParse(a, &.{
        "hanu",       "feedback", "resolve", "fb-19",      "--status", "promoted",
        "--proposal", "prop-7",   "--ref",   "commit-abc", "--note",   "fixed",
    }, false);
    try t.expectEqual(Command.feedback_resolve, resolved.command.?);
    try t.expectEqualStrings("fb-19", resolved.targets[0]);
    try t.expectEqual(runtime.feedback.uf.ResolutionStatus.promoted, resolved.fb_status.?);
    try t.expectEqualStrings("prop-7", resolved.fb_proposal.?);
    try t.expectEqualStrings("commit-abc", resolved.fb_ref.?);
    try t.expectEqualStrings("fixed", resolved.fb_note.?);

    const exp_default = try testParse(a, &.{ "hanu", "feedback", "export", "--project", "--since", "24h", "--open" }, false);
    try t.expectEqual(Command.feedback_export, exp_default.command.?);
    try t.expect(exp_default.project and !exp_default.all and exp_default.open_only);
    try t.expectEqual(@as(?Format, null), exp_default.format);
    const exp_md = try testParse(a, &.{ "hanu", "feedback", "export", "--all", "-f", "md" }, false);
    try t.expectEqual(Format.md, exp_md.format.?);
    const exp_jsonl = try testParse(a, &.{ "hanu", "feedback", "export", "-f", "jsonl" }, false);
    try t.expectEqual(Format.jsonl, exp_jsonl.format.?);

    // Usage errors & validation bounds.
    try t.expectError(error.MissingArgument, testParse(a, &.{ "hanu", "feedback", "add", "sid-1" }, false));
    try t.expectError(error.InvalidSession, testParse(a, &.{ "hanu", "feedback", "add", "../bad", "--rating", "up" }, false));
    try t.expectError(error.InvalidRating, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "meh" }, false));
    try t.expectError(error.InvalidKind, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "up", "--kind", "bogus" }, false));
    try t.expectError(error.InvalidAcceptance, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "up", "--acceptance", "maybe" }, false));
    try t.expectError(error.InvalidOptionValue, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--node", "-1", "--rating", "up" }, false));
    const long_note: [1025]u8 = @splat('x');
    try t.expectError(error.NoteTooLarge, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "down", "--note", &long_note }, false));
    try t.expectError(error.InvalidNote, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "down", "--note", "a\x00b" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "feedback", "list", "--project", "--all" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "feedback", "export", "--project", "--all" }, false));
    try t.expectError(error.InvalidDuration, testParse(a, &.{ "hanu", "feedback", "list", "--since", "0s" }, false));
    try t.expectError(error.InvalidFeedbackId, testParse(a, &.{ "hanu", "feedback", "show", "../x" }, false));
    try t.expectError(error.MissingArgument, testParse(a, &.{ "hanu", "feedback", "resolve", "fb-1" }, false));
    try t.expectError(error.InvalidResolutionStatus, testParse(a, &.{ "hanu", "feedback", "resolve", "fb-1", "--status", "done" }, false));
    try t.expectError(error.InvalidFeedbackId, testParse(a, &.{ "hanu", "feedback", "resolve", "fb-1", "--status", "triaged", "--proposal", "a/b" }, false));
    try t.expectError(error.NoteTooLarge, testParse(a, &.{ "hanu", "feedback", "resolve", "fb-1", "--status", "triaged", "--ref", &long_note }, false));
    try t.expectError(error.InvalidFormat, testParse(a, &.{ "hanu", "feedback", "export", "-f", "table" }, false));
    try t.expectError(error.InvalidFormat, testParse(a, &.{ "hanu", "feedback", "export", "-f", "json" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "export", "-c", "id" }, false));

    // Help parity for feedback object help.
    for ([_]Text{ "", "add", "list", "show", "resolve", "export", "mine" }) |act| {
        const x = try testStart(a, if (act.len == 0) &.{ "hanu", "help", "feedback" } else &.{ "hanu", "help", "feedback", act }, false);
        const y = try testStart(a, if (act.len == 0) &.{ "hanu", "feedback", "--help" } else &.{ "hanu", "feedback", act, "--help" }, false);
        try t.expectEqual(0, x.code);
        try t.expectEqualStrings(x.out, y.out);
    }
}

test "Phase 2 feedback mine and export --include-implicit grammar and scope bounds" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Default `hanu feedback mine`.
    const bare = try testParse(a, &.{ "hanu", "feedback", "mine" }, false);
    try t.expectEqual(Command.feedback_mine, bare.command.?);
    try t.expect(!bare.project and !bare.all and bare.since_s == null and bare.fb_model == null);
    try t.expectEqual(@as(?Format, null), bare.format);
    try t.expectEqual(@as(usize, 0), bare.columns.len);
    try t.expectEqual(@as(usize, 0), bare.flags.len);
    try t.expectEqual(@as(usize, 0), bare.carry.len);

    // Full option set on `mine`; `--model` routes to `args.fb_model`, NOT `args.flags`.
    const mined = try testParse(a, &.{
        "hanu",    "feedback",   "mine", "--project", "--since", "7d",
        "--model", "gpt-5.4",    "-f",   "json",      "-c",      "model",
        "-c",      "drift_hint",
    }, false);
    try t.expectEqual(Command.feedback_mine, mined.command.?);
    try t.expect(mined.project and !mined.all);
    try t.expectEqual(@as(?u64, 7 * 86400), mined.since_s);
    try t.expectEqualStrings("gpt-5.4", mined.fb_model.?);
    try t.expectEqual(Format.json, mined.format.?);
    try t.expectEqual(@as(usize, 2), mined.columns.len);
    try t.expectEqualStrings("model", mined.columns[0]);
    try t.expectEqualStrings("drift_hint", mined.columns[1]);
    try t.expectEqual(@as(usize, 0), mined.flags.len);
    try t.expectEqual(@as(usize, 0), mined.carry.len);

    // `--model` accepts provider/model and 64-hex route_key; `-C` works before `feedback mine`.
    const route_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const by_route = try testParse(a, &.{ "hanu", "-C", "/tmp/p", "feedback", "mine", "--all", "--model", route_key, "-f", "table" }, false);
    try t.expectEqualStrings("/tmp/p", by_route.cwd.?);
    try t.expect(by_route.all and !by_route.project);
    try t.expectEqualStrings(route_key, by_route.fb_model.?);
    try t.expectEqual(Format.table, by_route.format.?);
    try t.expectEqual(@as(usize, 0), by_route.flags.len);

    const by_prov = try testParse(a, &.{ "hanu", "feedback", "mine", "--model", "openai/gpt-5.4" }, false);
    try t.expectEqualStrings("openai/gpt-5.4", by_prov.fb_model.?);

    // `export --include-implicit` with jsonl and md.
    const imp_md = try testParse(a, &.{ "hanu", "feedback", "export", "--include-implicit", "--all", "--since", "24h", "--open", "-f", "md" }, false);
    try t.expectEqual(Command.feedback_export, imp_md.command.?);
    try t.expect(imp_md.include_implicit and imp_md.all and imp_md.open_only);
    try t.expectEqual(@as(?u64, 24 * 3600), imp_md.since_s);
    try t.expectEqual(Format.md, imp_md.format.?);

    const imp_jsonl = try testParse(a, &.{ "hanu", "feedback", "export", "--include-implicit", "-f", "jsonl" }, false);
    try t.expect(imp_jsonl.include_implicit and imp_jsonl.format.? == .jsonl);

    // Scope & validation boundaries.
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "feedback", "mine", "--project", "--all" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "mine", "--open" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "mine", "--include-implicit" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "list", "--include-implicit" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "up", "--include-implicit" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "feedback", "export", "--include-implicit", "--include-implicit" }, false));
    // `--model` MUST remain rejected on `model list` and non-`mine` feedback actions.
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "model", "list", "--model", "gpt-5.4" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "list", "--model", "gpt-5.4" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "export", "--model", "gpt-5.4" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "show", "fb-1", "--model", "gpt-5.4" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "feedback", "add", "sid-1", "--rating", "up", "--model", "gpt-5.4" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "feedback", "mine", "--model", "a", "--model", "b" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "feedback", "mine", "--model" }, false));
    try t.expectError(error.InvalidConfig, testParse(a, &.{ "hanu", "feedback", "mine", "--model", "" }, false));
    try t.expectError(error.InvalidConfig, testParse(a, &.{ "hanu", "feedback", "mine", "--model", "bad model" }, false));
    try t.expectError(error.InvalidConfig, testParse(a, &.{ "hanu", "feedback", "mine", "--model", ".." }, false));
    try t.expectError(error.InvalidFormat, testParse(a, &.{ "hanu", "feedback", "mine", "-f", "md" }, false));
    try t.expectError(error.InvalidFormat, testParse(a, &.{ "hanu", "feedback", "mine", "-f", "jsonl" }, false));
    try t.expectError(error.UnknownColumn, testParse(a, &.{ "hanu", "feedback", "mine", "-c", "bogus" }, false));
    try t.expectError(error.InvalidDuration, testParse(a, &.{ "hanu", "feedback", "mine", "--since", "0s" }, false));
    try t.expectError(error.UnexpectedArgument, testParse(a, &.{ "hanu", "feedback", "mine", "extra" }, false));
    try t.expectError(error.MisplacedOption, testParse(a, &.{ "hanu", "feedback", "mine", "-C", "/tmp" }, false));

    // Help mentions Phase 2 surfaces.
    try t.expect(std.mem.find(u8, help(.top), "export | mine") != null);
    try t.expect(std.mem.find(u8, help(.{ .object = .feedback }), "mine") != null);
    try t.expect(std.mem.find(u8, help(.{ .command = .feedback_export }), "--include-implicit") != null);
    const mine_help = help(.{ .command = .feedback_mine });
    for ([_]Text{ "--project", "--all", "--since", "--model", "MineReport" }) |needle| {
        try t.expect(std.mem.find(u8, mine_help, needle) != null);
    }
    for (cli.feedback_mine_columns) |col| {
        try t.expect(std.mem.find(u8, mine_help, col) != null);
    }
}

test "--prompt-overlay parses for runs only, stays out of flags/carry/config.json, and has no env var" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const p = try testParse(a, &.{ "hanu", "--prompt-overlay", "cand.json", "-p", "hi" }, false);
    try t.expectEqualStrings("cand.json", p.prompt_overlay.?);
    try t.expectEqual(@as(usize, 0), p.flags.len);
    try t.expectEqual(@as(usize, 0), p.carry.len);

    const adv = try testParse(a, &.{ "hanu", "advisor", "--prompt-overlay", "/tmp/adv.json", "--theme", "dawn" }, true);
    try t.expectEqualStrings("/tmp/adv.json", adv.prompt_overlay.?);
    try t.expectEqualDeep(@as([]const Text, &.{ "--theme", "dawn" }), adv.flags);
    try t.expectEqualDeep(@as([]const Text, &.{ "--theme", "dawn" }), adv.carry);

    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "--prompt-overlay", "a.json", "--prompt-overlay", "b.json", "-p", "x" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--prompt-overlay" }, true));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--prompt-overlay", "-p", "x" }, false));

    for ([_][]const Text{
        &.{ "hanu", "probe", "--prompt-overlay", "a.json" },
        &.{ "hanu", "status", "--prompt-overlay", "a.json" },
        &.{ "hanu", "session", "list", "--prompt-overlay", "a.json" },
        &.{ "hanu", "model", "list", "--prompt-overlay", "a.json" },
        &.{ "hanu", "feedback", "list", "--prompt-overlay", "a.json" },
        &.{ "hanu", "feedback", "mine", "--prompt-overlay", "a.json" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        try t.expectEqual(2, r.code);
        try t.expect(std.mem.find(u8, r.err, "does not apply") != null);
    }

    // Never a config key, never an environment variable.
    try t.expectError(error.UnknownKey, testParse(a, &.{ "hanu", "config", "set", "prompt_overlay", "a.json" }, false));
    try t.expect(std.mem.find(u8, help(.top), "--prompt-overlay") != null);
    try t.expect(std.mem.find(u8, help(.top), "HANU_PROMPT_OVERLAY") == null);
    for ([_]cli.Topic{ .top, .{ .verb = .agent }, .{ .verb = .advisor } }) |topic| {
        const page = help(topic);
        try t.expect(std.mem.find(u8, page, "--prompt-overlay FILE") != null);
    }
}

test "model actions share help and parser paths; only memory add accepts repeated evidence" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const add = try testParse(a, &.{ "hanu", "model", "memory", "add", "demo", "--id", "m", "--family", "build", "--hypothesis", "use CI", "--rationale", "logs", "--ref", "a", "--contrary", "x", "--ref", "b", "--project-ref", "key", "--rsi-mode", "manual" }, false);
    try t.expectEqual(.model_memory_add, add.command.?);
    try t.expectEqualDeep(@as([]const Text, &.{ "a", "b" }), add.refs);
    try t.expectEqualStrings("x", add.contrary[0]);
    try t.expectEqualStrings("key", add.project_refs[0]);
    try t.expectEqualDeep(@as([]const Text, &.{ "--rsi-mode", "manual" }), add.flags);
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "feedback", "resolve", "fb", "--status", "triaged", "--ref", "a", "--ref", "b" }, false));
    try t.expectError(error.MissingArgument, testParse(a, &.{ "hanu", "model", "memory", "add", "m", "--id", "a" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "model", "prompt", "pin-base", "m", "--global", "--project" }, false));
    try t.expectError(error.InvalidOptionValue, testParse(a, &.{ "hanu", "model", "prompt", "diff", "m", "0", "bad" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "model", "prompt", "show", "m", "--receipt", "r" }, false));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "model", "prompt", "diff", "m", "0", "1", "--note", "n" }, false));
    for ([_][]const Text{
        &.{ "hanu", "model", "prompt", "pin-base", "m", "--note", "n" },
        &.{ "hanu", "model", "prompt", "revert", "m", "1", "--note", "n" },
        &.{ "hanu", "model", "prompt", "promote", "m", "rules.json", "--note", "n" },
    }) |argv| {
        const edit = try testParse(a, argv, false);
        try t.expectEqualStrings("n", edit.fb_note.?);
    }
    for ([_][]const Text{ &.{ "hanu", "help", "model", "prompt", "pin-base" }, &.{ "hanu", "model", "prompt", "pin-base", "--help" } }) |argv| {
        const page = try testParse(a, argv, false);
        try t.expectEqual(.model_prompt_pin_base, page.topic.command);
    }
}

test "--rsi-mode is a standard setting, not a run-purpose override" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_]Text{ "off", "manual" }) |mode| {
        const p = try testParse(a, &.{ "hanu", "advisor", "--rsi-mode", mode }, true);
        try t.expectEqualDeep(@as([]const Text, &.{ "--rsi-mode", mode }), p.flags);
        try t.expectEqualDeep(p.flags, p.carry);
        try t.expect(p.run_purpose == null);
    }
    try t.expectError(error.InvalidOptionValue, testParse(a, &.{ "hanu", "--rsi-mode", "auto" }, true));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--rsi-mode" }, true));
    try t.expectError(error.UserOnlyKey, testParse(a, &.{ "hanu", "config", "set", "--project", "rsi.mode", "off" }, false));
    try t.expect(std.mem.find(u8, help(.top), "--rsi-mode off|manual") != null);
}
