const std = @import("std");
const config = @import("config");
const Role = @import("hanu_runtime").Role;

const Text = []const u8;
const eq = std.mem.eql;
const Verb = enum { agent, advisor, models, task, probe, skills, log };

const Args = struct {
    action: enum { run, models, task, probe, skills, log, help, usage } = .run,
    role: ?Role = null,
    session: ?Text = null,
    prompt: ?Text = null,
    json: bool = false,
    print_once: bool = false,
    query: config.models.Query = .{},
    flags: []const Text = &.{},
};

const Option = enum {
    literal,
    once,
    resume_id,
    events,
    model,
    short_id,
    json,
    offline,
    refresh,
    base_url,
    key_env,
    headers,
    effort,
    boolean,
    value,
    help,
};

const options = std.StaticStringMap(Option).initComptime(.{
    .{ "--", .literal },            .{ "--help", .help },               .{ "-p", .once },                    .{ "--json-events", .events },    .{ "--resume", .resume_id },
    .{ "-m", .short_id },           .{ "--model", .model },             .{ "--json", .json },                .{ "--offline", .offline },       .{ "--refresh", .refresh },
    .{ "--effort", .effort },       .{ "--reasoning-effort", .effort }, .{ "--base-url", .base_url },        .{ "--extra-headers", .headers }, .{ "--api-key-env", .key_env },
    .{ "--store", .boolean },       .{ "--no-store", .boolean },        .{ "--auto-retry", .boolean },       .{ "--no-auto-retry", .boolean }, .{ "--transport", .value },
    .{ "--theme", .value },         .{ "--retry-max", .value },         .{ "--retry-max-delay-ms", .value }, .{ "--context-window", .value },  .{ "--context-budget", .value },
    .{ "--ws-soft-ttl-s", .value }, .{ "--ws-idle-ttl-s", .value },
});

fn sessionId(id: Text) !Text {
    if (id.len == 0 or id.len > 64) return error.InvalidSession;
    for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return error.InvalidSession;
    return id;
}

pub fn parse(a: std.mem.Allocator, argv: []const Text, tty: bool) !Args {
    const verb = if (argv.len > 1) std.meta.stringToEnum(Verb, argv[1]) else null;
    var i: usize = if (verb != null) 2 else 1;
    var args: Args = .{};
    if ((argv.len == 1 and !tty) or (i < argv.len and eq(u8, argv[i], "--help"))) return .{ .action = .help };
    if (verb) |cmd| switch (cmd) {
        .agent => args.role = .agent,
        .advisor => args.role = .advisor,
        .task => return .{ .action = .task, .flags = argv[2..] },
        .models => args.action = .models,
        .probe => args.action = .probe,
        .skills => args.action = .skills,
        .log => {
            if (argv.len != 3) return error.ExpectedSessionId;
            return .{ .action = .log, .session = try sessionId(argv[2]) };
        },
    } else if (!tty and !std.mem.startsWith(u8, argv[1], "-")) return .{ .action = .usage };
    var flags: std.ArrayList(Text) = .empty;
    var seen: std.EnumSet(Option) = .empty;
    while (i < argv.len) {
        const arg = argv[i];
        i += 1;
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (!tty or args.action != .run) return error.UnexpectedArgument;
            if (args.prompt != null) return error.DuplicateOption;
            args.prompt = arg;
            continue;
        }
        const opt = options.get(arg) orelse return error.UnknownOption;
        const allowed = switch (opt) {
            .once, .events, .resume_id, .literal => args.action == .run,
            .offline, .json, .refresh, .short_id => args.action == .models,
            .value, .boolean => args.action != .models,
            .effort => args.action == .run or args.action == .probe,
            .base_url, .key_env, .headers, .model => true,
            .help => false,
        };
        if (!allowed) return error.UnknownOption;
        const canonical = if (opt == .short_id) Option.model else opt;
        const single = switch (canonical) {
            .model, .effort, .once, .resume_id, .json, .offline, .refresh => true,
            .base_url, .key_env => args.action == .models,
            else => false,
        };
        if (single and seen.contains(canonical)) return error.DuplicateOption;
        seen.insert(canonical);
        switch (opt) {
            .json, .offline, .refresh => {
                const field = switch (opt) {
                    .json => &args.query.json,
                    .offline => &args.query.offline,
                    else => &args.query.refresh,
                };
                field.* = true;
                if (args.query.offline and args.query.refresh) return error.ConflictingOptions;
                continue;
            },
            .events => {
                args.json = true;
                continue;
            },
            .boolean => {
                try flags.append(a, arg);
                continue;
            },
            else => {},
        }
        if (i >= argv.len or (opt != .literal and opt != .once and options.has(argv[i]))) return if (eq(u8, arg, "--theme")) error.InvalidTheme else error.MissingOptionValue;
        const v = argv[i];
        i += 1;
        switch (opt) {
            .literal, .once => {
                if (opt == .literal and (!tty or i != argv.len)) return error.UnexpectedArgument;
                if (args.prompt != null) return error.DuplicateOption;
                args.prompt = v;
                args.print_once = opt == .once;
            },
            .resume_id => {
                args.session = try sessionId(v);
            },
            else => {
                if (canonical == .model) {
                    if (!config.models.validId(v)) return error.InvalidConfig;
                    if (args.action == .models) {
                        args.query.id = v;
                        continue;
                    }
                }
                try flags.appendSlice(a, &.{ arg, v });
            },
        }
    }
    if (args.action == .run and args.session == null and args.prompt == null and (!tty or args.json)) return error.MissingPrompt;
    args.flags = flags.items;
    return args;
}

test "explicit agent starts at the next argument; verbs only at argv[1]" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const agent = try parse(a, &.{ "hanu", "agent" }, true);
    try t.expect(agent.role == .agent and agent.prompt == null);
    for ([_]bool{ true, false }) |tty| {
        const run = try parse(a, &.{ "hanu", "agent", "-p", "models", "--effort", "low", "--json-events" }, tty);
        try t.expectEqualStrings("models", run.prompt.?);
        try t.expect(run.print_once and run.json and run.flags.len == 2);
        try t.expect((try parse(a, &.{ "hanu", "advisor", "--help" }, tty)).action == .help);
        try t.expect((try parse(a, &.{ "hanu", "log", "id-1" }, tty)).action == .log);
        const q = (try parse(a, &.{ "hanu", "models", "-m", "v/id", "--json", "--offline" }, tty)).query;
        try t.expect(q.json and q.offline and eq(u8, q.id.?, "v/id"));
        try t.expect((try parse(a, &.{ "hanu", "models", "--refresh" }, tty)).query.refresh);
    }
    try t.expectEqualStrings("agent", (try parse(a, &.{ "hanu", "--", "agent" }, true)).prompt.?);
    try t.expect((try parse(a, &.{ "hanu", "advisor", "x", "--resume", "sid" }, true)).role == .advisor);
    try t.expect((try parse(a, &.{ "hanu", "--resume", "sid" }, false)).role == null);
    try t.expectError(error.MissingPrompt, parse(a, &.{ "hanu", "agent" }, false));
    try t.expectError(error.MissingOptionValue, parse(a, &.{ "hanu", "agent", "--model", "-p", "x" }, true));
    try t.expectError(error.DuplicateOption, parse(a, &.{ "hanu", "agent", "x", "-p", "y" }, true));
    try t.expectError(error.DuplicateOption, parse(a, &.{ "hanu", "probe", "--effort", "low", "--reasoning-effort", "low" }, false));
    try t.expectError(error.DuplicateOption, parse(a, &.{ "hanu", "models", "-m", "a", "--model", "b" }, false));
    try t.expectError(error.ConflictingOptions, parse(a, &.{ "hanu", "models", "--refresh", "--offline" }, true));
    for ([_]Text{ "-p", "--resume", "--effort", "--theme", "--json-events" }) |flag| try t.expectError(error.UnknownOption, parse(a, &.{ "hanu", "models", flag }, false));
    for ([_]Text{ "--base-url", "--api-key-env", "--model" }) |flag| try t.expectError(error.DuplicateOption, parse(a, &.{ "hanu", "models", flag, "a", flag, "b" }, false));
    try t.expectEqual(4, (try parse(a, &.{ "hanu", "models", "--extra-headers", "{}", "--extra-headers", "{}" }, false)).flags.len);
    try t.expectEqual(2, (try parse(a, &.{ "hanu", "--store", "--no-store", "-p", "x" }, false)).flags.len);
}
