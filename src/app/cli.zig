const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const Role = runtime.Role;
const version = @import("features").version;

const Text = []const u8;
const Writer = std.Io.Writer;
const eq = std.mem.eql;
const Verb = enum { agent, advisor, models, task, probe, skills, log };
const Action = enum { run, models, task, probe, skills, log, help, version };

const Args = struct {
    action: Action = .run,
    /// The verb whose help was asked for; null is the top-level help.
    topic: ?Verb = null,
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
    version,
};

// Table order is also the order in which spelling suggestions are tried.
const option_list = [_]struct { Text, Option }{
    .{ "--", .literal },                 .{ "--help", .help },             .{ "-h", .help },                .{ "--version", .version },     .{ "-V", .version },
    .{ "-p", .once },                    .{ "--json-events", .events },    .{ "--resume", .resume_id },     .{ "-m", .short_id },           .{ "--model", .model },
    .{ "--json", .json },                .{ "--offline", .offline },       .{ "--refresh", .refresh },      .{ "--effort", .effort },       .{ "--reasoning-effort", .effort },
    .{ "--base-url", .base_url },        .{ "--extra-headers", .headers }, .{ "--api-key-env", .key_env },  .{ "--store", .boolean },       .{ "--no-store", .boolean },
    .{ "--auto-retry", .boolean },       .{ "--no-auto-retry", .boolean }, .{ "--transport", .value },      .{ "--theme", .value },         .{ "--retry-max", .value },
    .{ "--retry-max-delay-ms", .value }, .{ "--context-window", .value },  .{ "--context-budget", .value }, .{ "--ws-soft-ttl-s", .value }, .{ "--ws-idle-ttl-s", .value },
};
const options = std.StaticStringMap(Option).initComptime(option_list);

const Usage = error{
    UnknownOption,
    UnknownCommand,
    MissingOptionValue,
    DuplicateOption,
    ConflictingOptions,
    UnexpectedArgument,
    MissingPrompt,
    ExpectedSessionId,
    InvalidSession,
    InvalidConfig,
    MissingTaskCommand,
    UnknownTaskCommand,
    InvalidTaskRequest,
};

/// What a usage error is about; parse fills it before it returns one.
const Diag = struct {
    verb: ?Verb = null,
    action: Action = .run,
    arg: Text = "",
};

pub const Outcome = union(enum) { run: Args, exit: u8 };

/// Help and the version go to `out` with exit 0; usage errors go to `err` with exit 2.
pub fn start(a: std.mem.Allocator, argv: []const Text, tty: bool, out: *Writer, err: *Writer) !Outcome {
    var diag: Diag = .{};
    const args = parse(a, argv, tty, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |usage| {
            try report(err, usage, diag);
            try err.flush();
            return .{ .exit = 2 };
        },
    };
    switch (args.action) {
        .help => try out.writeAll(help(args.topic)),
        .version => try out.writeAll("hanu " ++ version ++ "\n"),
        else => return .{ .run = args },
    }
    try out.flush();
    return .{ .exit = 0 };
}

fn allows(action: Action, opt: Option) bool {
    return switch (opt) {
        .once, .events, .resume_id, .literal => action == .run,
        .offline, .json, .refresh, .short_id => action == .models,
        .value, .boolean => action != .models,
        .effort => action == .run or action == .probe,
        .base_url, .key_env, .headers, .model => true,
        .help, .version => false,
    };
}

fn takesValue(opt: Option) bool {
    return switch (opt) {
        .events, .json, .offline, .refresh, .boolean, .help, .version => false,
        else => true,
    };
}

/// A known option other than the help and version spellings, which arrived after
/// scripts could already pass them as values.
fn optionWord(word: Text) bool {
    const opt = options.get(word) orelse return false;
    return opt != .help and opt != .version;
}

fn verbAction(verb: ?Verb) Action {
    return switch (verb orelse return .run) {
        .agent, .advisor => .run,
        .models => .models,
        .task => .task,
        .probe => .probe,
        .skills => .skills,
        .log => .log,
    };
}

/// -h/--help and -V/--version count only where an option may stand: never as the
/// value of an option the verb takes, nor after `--`. task and log take no option
/// values except task's --timeout-s.
fn early(argv: []const Text, from: usize, verb: ?Verb) ?Action {
    const action = verbAction(verb);
    var i = from;
    while (i < argv.len) : (i += 1) {
        if ((action == .task or action == .log) and eq(u8, argv[i], "--")) return null;
        // --timeout-s takes the next word unless that word is the -- terminator.
        if (action == .task and eq(u8, argv[i], "--timeout-s")) {
            i += @intFromBool(i + 1 < argv.len and !eq(u8, argv[i + 1], "--"));
            continue;
        }
        const opt = options.get(argv[i]) orelse continue;
        switch (opt) {
            .help => return .help,
            .version => return .version,
            .literal => return null,
            // Mirror parse: -p takes any next word; other values must not be options.
            else => if (action != .task and action != .log and allows(action, opt) and takesValue(opt) and
                i + 1 < argv.len and (opt == .once or !optionWord(argv[i + 1])))
            {
                i += 1;
            },
        }
    }
    return null;
}

const task_commands = [_]Text{ "watch", "ls", "cancel" };

/// Reject a malformed request before the runtime opens the task handoff.
fn checkTask(a: std.mem.Allocator, args: []const Text, diag: *Diag) (Usage || std.mem.Allocator.Error)!void {
    if (args.len == 0) return error.MissingTaskCommand;
    diag.arg = args[0];
    for (task_commands) |c| {
        if (eq(u8, c, args[0])) break;
    } else return error.UnknownTaskCommand;
    _ = runtime.taskRequest(args, a, .{ .epoch = 1, .call = 1, .op = 1 }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidTaskRequest,
    };
}

fn sessionId(id: Text) !Text {
    if (id.len == 0 or id.len > 64) return error.InvalidSession;
    for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return error.InvalidSession;
    return id;
}

pub fn parse(a: std.mem.Allocator, argv: []const Text, tty: bool, diag: *Diag) (Usage || std.mem.Allocator.Error)!Args {
    const verb = if (argv.len > 1) std.meta.stringToEnum(Verb, argv[1]) else null;
    var i: usize = if (verb != null) 2 else 1;
    var args: Args = .{};
    diag.verb = verb;
    if (argv.len == 1 and !tty) return .{ .action = .help };
    if (early(argv, i, verb)) |action| return .{ .action = action, .topic = verb };
    args.action = verbAction(verb);
    if (verb) |cmd| switch (cmd) {
        .agent => args.role = .agent,
        .advisor => args.role = .advisor,
        .task => {
            try checkTask(a, argv[2..], diag);
            return .{ .action = .task, .flags = argv[2..] };
        },
        .models, .probe, .skills => {},
        .log => {
            if (argv.len != 3) return error.ExpectedSessionId;
            diag.arg = argv[2];
            return .{ .action = .log, .session = try sessionId(argv[2]) };
        },
    } else if (!tty and !std.mem.startsWith(u8, argv[1], "-")) {
        diag.arg = argv[1];
        return error.UnknownCommand;
    }
    diag.action = args.action;
    var flags: std.ArrayList(Text) = .empty;
    var seen: std.EnumSet(Option) = .empty;
    while (i < argv.len) {
        const arg = argv[i];
        i += 1;
        diag.arg = arg;
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (!tty or args.action != .run) return error.UnexpectedArgument;
            if (args.prompt != null) return error.DuplicateOption;
            args.prompt = arg;
            continue;
        }
        const opt = options.get(arg) orelse return error.UnknownOption;
        if (!allows(args.action, opt)) return error.UnknownOption;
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
        if (i >= argv.len or (opt != .literal and opt != .once and optionWord(argv[i]))) return error.MissingOptionValue;
        const v = argv[i];
        i += 1;
        switch (opt) {
            .literal, .once => {
                if (opt == .literal and (!tty or i != argv.len)) {
                    if (tty) diag.arg = argv[i];
                    return error.UnexpectedArgument;
                }
                if (args.prompt != null) return error.DuplicateOption;
                args.prompt = v;
                args.print_once = opt == .once;
            },
            .resume_id => {
                diag.arg = v;
                args.session = try sessionId(v);
            },
            else => {
                if (canonical == .model) {
                    diag.arg = v;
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

fn report(w: *Writer, e: Usage, d: Diag) Writer.Error!void {
    const name = if (d.verb) |v| @tagName(v) else "";
    const space = if (d.verb == null) "" else " ";
    var near: ?Text = null;
    switch (e) {
        error.UnknownOption => if (options.has(d.arg)) {
            try w.print("error: option '{f}' does not apply to 'hanu{s}{s}'\n", .{ quoted(d.arg), space, name });
        } else {
            try w.print("error: unknown option '{f}'\n", .{quoted(d.arg)});
            for (option_list) |entry| {
                const opt = entry[1];
                if (opt == .literal or !(opt == .help or opt == .version or allows(d.action, opt))) continue;
                near = closer(d.arg, entry[0], near);
            }
        },
        error.UnknownCommand => {
            try w.print("error: unknown command '{f}'\n", .{quoted(d.arg)});
            for (std.meta.tags(Verb)) |v| near = closer(d.arg, @tagName(v), near);
        },
        error.MissingOptionValue => try w.print("error: option '{f}' needs a value\n", .{quoted(d.arg)}),
        error.DuplicateOption => if (eq(u8, d.arg, "-p") or eq(u8, d.arg, "--") or !std.mem.startsWith(u8, d.arg, "-"))
            try w.writeAll("error: only one prompt is allowed\n")
        else
            try w.print("error: option '{f}' is given more than once\n", .{quoted(d.arg)}),
        error.ConflictingOptions => try w.writeAll("error: '--offline' and '--refresh' cannot be combined\n"),
        error.UnexpectedArgument => try w.print("error: unexpected argument '{f}'\n", .{quoted(d.arg)}),
        error.MissingPrompt => try w.writeAll("error: no prompt: use -p PROMPT or --resume SESSION\n"),
        error.ExpectedSessionId => try w.writeAll("error: 'hanu log' needs exactly one SESSION\n"),
        error.InvalidSession => try w.print("error: invalid session id '{f}'\n", .{quoted(d.arg)}),
        error.InvalidConfig => try w.print("error: invalid model id '{f}'\n", .{quoted(d.arg)}),
        error.MissingTaskCommand => try w.writeAll("error: missing task command: watch, ls or cancel\n"),
        error.UnknownTaskCommand => {
            try w.print("error: unknown task command '{f}'\n", .{quoted(d.arg)});
            for (task_commands) |c| near = closer(d.arg, c, near);
        },
        error.InvalidTaskRequest => try w.print("error: invalid arguments for 'hanu task {s}'\n", .{d.arg}),
    }
    if (near) |n| try w.print("Did you mean '{s}'?\n", .{n});
    if (d.verb) |_|
        try w.print("Run 'hanu {s} --help' for usage.\n", .{name})
    else
        try w.writeAll("Run 'hanu --help' (or 'hanu <verb> --help') for usage.\n");
}

/// Quote an argument for a diagnostic: control bytes, invalid UTF-8, format
/// characters and the backslash are escaped so an argument cannot forge terminal output.
fn quoted(text: Text) Quoted {
    return .{ .text = text };
}

const Quoted = struct {
    text: Text,

    pub fn format(self: Quoted, w: *Writer) Writer.Error!void {
        var i: usize = 0;
        while (i < self.text.len) {
            const n = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            if (n > 1 and i + n <= self.text.len) {
                const c = std.unicode.utf8Decode(self.text[i..][0..n]) catch 0;
                if (c >= 0xa0) {
                    if (invisible(c)) try w.print("\\u{{{x}}}", .{c}) else try w.writeAll(self.text[i..][0..n]);
                    i += n;
                    continue;
                }
            }
            const b = self.text[i];
            if (b == '\\') try w.writeAll("\\\\") else if (b >= 0x20 and b < 0x7f) try w.writeByte(b) else try w.print("\\x{x:0>2}", .{b});
            i += 1;
        }
    }
};

/// Format characters (Unicode category Cf) and line or paragraph separators that
/// can reorder, hide or break a diagnostic line.
fn invisible(c: u21) bool {
    const ranges = [_][2]u21{
        .{ 0xad, 0xad },       .{ 0x600, 0x605 },     .{ 0x61c, 0x61c },     .{ 0x6dd, 0x6dd },
        .{ 0x70f, 0x70f },     .{ 0x890, 0x891 },     .{ 0x8e2, 0x8e2 },     .{ 0x180e, 0x180e },
        .{ 0x200b, 0x200f },   .{ 0x2028, 0x202e },   .{ 0x2060, 0x2064 },   .{ 0x2066, 0x206f },
        .{ 0xfeff, 0xfeff },   .{ 0xfff9, 0xfffb },   .{ 0x110bd, 0x110bd }, .{ 0x110cd, 0x110cd },
        .{ 0x13430, 0x1343f }, .{ 0x1bca0, 0x1bca3 }, .{ 0x1d173, 0x1d17a }, .{ 0xe0001, 0xe0001 },
        .{ 0xe0020, 0xe007f },
    };
    for (ranges) |r| if (c >= r[0] and c <= r[1]) return true;
    return false;
}

/// Keep `best` unless `candidate` is a closer typo of `typed`. A typo is at most two
/// edits away and at most half the length of the word without its leading dashes.
fn closer(typed: Text, candidate: Text, best: ?Text) ?Text {
    const word = std.mem.trimStart(u8, typed, "-");
    const d = distance(typed, candidate);
    if (d > @min(2, word.len / 2)) return best;
    if (best) |b| if (distance(typed, b) <= d) return b;
    return candidate;
}

/// Case-insensitive optimal string alignment distance (adjacent swaps cost one).
fn distance(x: Text, y: Text) usize {
    const max = 32;
    if (x.len > max or y.len > max) return std.math.maxInt(usize);
    var d: [max + 1][max + 1]usize = undefined;
    for (0..x.len + 1) |i| d[i][0] = i;
    for (0..y.len + 1) |j| d[0][j] = j;
    const low = std.ascii.toLower;
    for (1..x.len + 1) |i| for (1..y.len + 1) |j| {
        const cost = @intFromBool(low(x[i - 1]) != low(y[j - 1]));
        var v = @min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost);
        if (i > 1 and j > 1 and low(x[i - 1]) == low(y[j - 2]) and low(x[i - 2]) == low(y[j - 1])) v = @min(v, d[i - 2][j - 2] + 1);
        d[i][j] = v;
    };
    return d[x.len][y.len];
}

fn help(topic: ?Verb) Text {
    const t = topic orelse return top_help;
    return switch (t) {
        .agent => agent_help,
        .advisor => advisor_help,
        .models => models_help,
        .probe => probe_help,
        .skills => skills_help,
        .log => log_help,
        .task => task_help,
    };
}

const top_help = "hanu " ++ version ++ " - a terminal coding agent whose one tool is bash\n" ++
    \\
    \\Usage: hanu [agent|advisor] [options] [FIRST_MESSAGE]
    \\       hanu <command> [options]        'hanu <command> --help' shows details
    \\
    \\Start
    \\  hanu                                 interactive TUI (agent role)
    \\  hanu 'fix the failing test'          TUI with a first message
    \\  hanu -- models                       first message that looks like a command or option
    \\  hanu advisor                         TUI as the Advisor (+ ~/.config/hanu/advisor.md)
    \\
    \\One-shot
    \\  hanu -p 'explain how tests run'      print the session id and answer, then exit
    \\  hanu -p 'list tests' --json-events   JSONL events without OSC sequences
    \\
    \\Sessions
    \\  hanu --resume SID                    resume a session from its launch directory
    \\  hanu --resume SID -p '/rewind ID'    rewind without the TUI (also /branch, /clear)
    \\  hanu log SID                         print published history as JSONL (no credentials)
    \\
    \\Models
    \\  hanu models [-m ID] [--json]         list gateway models with local metadata
    \\  hanu --model ID --effort high        choose the model and reasoning effort
    \\
    \\Setup and checks
    \\  hanu probe [--transport ws|sse]      test the gateway; exit 77 without a key
    \\  hanu skills                          list the local skill index
    \\
    \\Background tasks (inside the Advisor's bash tool)
    \\  hanu task watch --timeout-s 60 -- 'make test'
    \\  hanu task ls | hanu task cancel ID
    \\
    \\Options
    \\  --base-url URL  --api-key-env NAME  --model ID  --effort LEVEL
    \\  --transport auto|ws|sse  --context-window N  --context-budget VALUE
    \\  --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\  --store | --no-store  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\  --extra-headers JSON  --theme NAME  -h, --help  -V, --version
    \\  Inside the TUI, /help lists keys and slash commands.
    \\
    \\Environment: HANU_API_KEY, HANU_BASE_URL, HANU_MODEL, HANU_REASONING_EFFORT,
    \\  HANU_CONTEXT_WINDOW, HANU_CONTEXT_BUDGET, HANU_TRANSPORT, HANU_API_KEY_ENV,
    \\  HANU_AA_API_KEY_ENV, HANU_EXTRA_HEADERS, HANU_THEME, HANU_AUTO_RETRY,
    \\  HANU_RETRY_MAX, HANU_RETRY_MAX_DELAY_MS, HANU_STORE, HANU_WS_SOFT_TTL_S,
    \\  HANU_WS_IDLE_TTL_S
    \\Precedence: CLI > HANU_* environment > .hanu/config.json > ~/.config/hanu/config.json
    \\User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env (not in .hanu/config.json)
    \\Exit codes: 0 ok, 1 failure, 2 usage error, 77 skipped (no API key), 130 cancelled
    \\
;

const chat_options =
    \\Options
    \\  -p PROMPT              run one turn, print the session id and answer, then exit
    \\  --json-events          print JSONL events without OSC sequences
    \\  --resume SESSION       resume a session from its launch directory
    \\  --model ID  --effort LEVEL (alias --reasoning-effort)
    \\  --base-url URL  --api-key-env NAME  --extra-headers JSON
    \\  --transport auto|ws|sse  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\  --store | --no-store  --context-window N
    \\  --context-budget VALUE soft budget: 0 disables it, a token count, or a fraction
    \\                         like 0.5 (a fraction needs a known window; a token
    \\                         count cannot exceed it)
    \\  --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\  --theme NAME           TUI theme: main (default), moon, dawn, mist, or a user
    \\                         theme saved as ~/.config/hanu/themes/NAME.json
    \\
;

const agent_help =
    \\Usage: hanu [agent] [options] [FIRST_MESSAGE]
    \\       hanu [agent] -p PROMPT [--json-events] [options]
    \\       hanu [agent] --resume SESSION [-p PROMPT] [--json-events] [options]
    \\
    \\Chat in the default agent role: the TUI on a terminal, or one turn with -p.
    \\Use -- FIRST_MESSAGE when the message looks like a command or an option.
    \\
++ chat_options ++
    \\
    \\Examples
    \\  hanu agent 'fix the failing test'
    \\  hanu -p 'explain how tests run' --json-events
    \\  hanu --resume SESSION -p '/rewind 3'
    \\
;

const advisor_help =
    \\Usage: hanu advisor [options] [FIRST_MESSAGE]
    \\       hanu advisor -p PROMPT [--json-events] [options]
    \\       hanu advisor --resume SESSION [-p PROMPT] [--json-events] [options]
    \\
    \\Chat in the Advisor role: the Advisor prompt plus ~/.config/hanu/advisor.md.
    \\The interactive Advisor stages background tasks ('hanu task --help');
    \\inspect or stop them with /bg [ls|cancel ID|cancel all].
    \\
++ chat_options ++
    \\
    \\Examples
    \\  hanu advisor
    \\  hanu advisor -p 'review the plan in PLAN.md'
    \\
;

const models_help =
    \\Usage: hanu models [-m|--model ID] [--json] [--offline|--refresh] [options]
    \\
    \\List gateway models with local metadata from ~/.config/hanu/models.json and
    \\.hanu/models.json. AA metrics are estimates, not capability claims.
    \\
    \\Options
    \\  -m, --model ID         show one model
    \\  --json                 print JSON
    \\  --offline              read the cache only; send no request
    \\  --refresh              query the gateway now and update the cache
    \\  --base-url URL  --api-key-env NAME  --extra-headers JSON
    \\
    \\Examples
    \\  hanu models --refresh
    \\  hanu models -m gpt-5.4 --json
    \\
;

const probe_help =
    \\Usage: hanu probe [options]
    \\
    \\Send one authenticated store:false Responses request per selected transport;
    \\auto checks both. No retries. No key: SKIP (exit 77); any failed check: exit 1.
    \\
    \\Options
    \\  --transport auto|ws|sse  --model ID  --effort LEVEL (alias --reasoning-effort)
    \\  --base-url URL  --api-key-env NAME  --extra-headers JSON
    \\
    \\Examples
    \\  hanu probe
    \\  hanu probe --transport sse --base-url http://127.0.0.1:8317/v1
    \\
;

const skills_help =
    \\Usage: hanu skills
    \\
    \\Print the bounded, sorted local skill index (at most 64 entries) without a
    \\model request.
    \\
    \\Example
    \\  hanu skills
    \\
;

const log_help =
    \\Usage: hanu log SESSION
    \\
    \\Print a session's published history as JSONL. Run it from the session's launch
    \\directory. Reads no model or retry settings and no credentials.
    \\
    \\Example
    \\  hanu log 3f2a9c0d1e4b5a6978c0d1e2f3a4b5c6
    \\
;

const task_help =
    \\Usage: hanu task watch [--timeout-s N] -- 'ONE SHELL COMMAND'
    \\       hanu task ls
    \\       hanu task cancel ID
    \\
    \\Stage a background task for the interactive Advisor. Works only inside the
    \\Advisor's bash tool; up to 4 slots. watch prints the task id, ls prints the
    \\table as JSON, cancel stages a cancellation. The default timeout is 120 s.
    \\
    \\Examples
    \\  hanu task watch --timeout-s 60 -- 'make test'
    \\  hanu task cancel ID
    \\
;

test "explicit agent starts at the next argument; verbs only at argv[1]" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const agent = try testParse(a, &.{ "hanu", "agent" }, true);
    try t.expect(agent.role == .agent and agent.prompt == null);
    for ([_]bool{ true, false }) |tty| {
        const run = try testParse(a, &.{ "hanu", "agent", "-p", "models", "--effort", "low", "--json-events" }, tty);
        try t.expectEqualStrings("models", run.prompt.?);
        try t.expect(run.print_once and run.json and run.flags.len == 2);
        try t.expect((try testParse(a, &.{ "hanu", "advisor", "--help" }, tty)).action == .help);
        try t.expect((try testParse(a, &.{ "hanu", "log", "id-1" }, tty)).action == .log);
        const q = (try testParse(a, &.{ "hanu", "models", "-m", "v/id", "--json", "--offline" }, tty)).query;
        try t.expect(q.json and q.offline and eq(u8, q.id.?, "v/id"));
        try t.expect((try testParse(a, &.{ "hanu", "models", "--refresh" }, tty)).query.refresh);
    }
    try t.expectEqualStrings("agent", (try testParse(a, &.{ "hanu", "--", "agent" }, true)).prompt.?);
    try t.expect((try testParse(a, &.{ "hanu", "advisor", "x", "--resume", "sid" }, true)).role == .advisor);
    try t.expect((try testParse(a, &.{ "hanu", "--resume", "sid" }, false)).role == null);
    try t.expectError(error.MissingPrompt, testParse(a, &.{ "hanu", "agent" }, false));
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "agent", "--model", "-p", "x" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "agent", "x", "-p", "y" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "probe", "--effort", "low", "--reasoning-effort", "low" }, false));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "models", "-m", "a", "--model", "b" }, false));
    try t.expectError(error.ConflictingOptions, testParse(a, &.{ "hanu", "models", "--refresh", "--offline" }, true));
    for ([_]Text{ "-p", "--resume", "--effort", "--theme", "--json-events" }) |flag| try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "models", flag }, false));
    for ([_]Text{ "--base-url", "--api-key-env", "--model" }) |flag| try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "models", flag, "a", flag, "b" }, false));
    try t.expectEqual(4, (try testParse(a, &.{ "hanu", "models", "--extra-headers", "{}", "--extra-headers", "{}" }, false)).flags.len);
    try t.expectEqual(2, (try testParse(a, &.{ "hanu", "--store", "--no-store", "-p", "x" }, false)).flags.len);
}

fn testParse(a: std.mem.Allocator, argv: []const Text, tty: bool) !Args {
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

test "-h and --help print the help of their verb in any option position" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const top = "Usage: hanu [agent|advisor]";
    const cases = [_]struct { argv: []const Text, head: Text }{
        .{ .argv = &.{ "hanu", "-h" }, .head = top },
        .{ .argv = &.{ "hanu", "--help" }, .head = top },
        .{ .argv = &.{ "hanu", "-p", "x", "--help" }, .head = top },
        .{ .argv = &.{ "hanu", "--modle", "x", "-h" }, .head = top },
        .{ .argv = &.{ "hanu", "agent", "x", "--help" }, .head = "Usage: hanu [agent]" },
        .{ .argv = &.{ "hanu", "advisor", "-h" }, .head = "Usage: hanu advisor" },
        .{ .argv = &.{ "hanu", "models", "--json", "-h" }, .head = "Usage: hanu models" },
        .{ .argv = &.{ "hanu", "probe", "--help" }, .head = "Usage: hanu probe" },
        .{ .argv = &.{ "hanu", "skills", "-h" }, .head = "Usage: hanu skills" },
        .{ .argv = &.{ "hanu", "log", "--help" }, .head = "Usage: hanu log" },
        .{ .argv = &.{ "hanu", "log", "sid", "-h" }, .head = "Usage: hanu log" },
        .{ .argv = &.{ "hanu", "task", "--help" }, .head = "Usage: hanu task" },
        .{ .argv = &.{ "hanu", "task", "watch", "-h", "--", "make" }, .head = "Usage: hanu task" },
    };
    for ([_]bool{ true, false }) |tty| for (cases) |c| {
        const r = try testStart(a, c.argv, tty);
        t.expect(r.code == 0 and r.err.len == 0) catch |e| {
            std.debug.print("{s}: code={?d} err={s}\n", .{ try std.mem.join(a, " ", c.argv), r.code, r.err });
            return e;
        };
        try t.expect(std.mem.indexOf(u8, r.out, c.head) != null);
        // Verb help is short and differs from the top-level text.
        if (c.head.ptr != top.ptr) try t.expect(std.mem.indexOf(u8, r.out, top) == null);
    };
    // Literal text is never an option: the -p value, after --, and a task command.
    const literal = (try testStart(a, &.{ "hanu", "-p", "--help" }, false)).args.?;
    try t.expectEqualStrings("--help", literal.prompt.?);
    try t.expectEqualStrings("-h", (try testStart(a, &.{ "hanu", "--", "-h" }, true)).args.?.prompt.?);
    const task = (try testStart(a, &.{ "hanu", "task", "watch", "--", "-h" }, false)).args.?;
    try t.expect(task.action == .task and task.flags.len == 3);
}

test "-V and --version print the build version and exit 0" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const Text{
        &.{ "hanu", "-V" },
        &.{ "hanu", "--version" },
        &.{ "hanu", "models", "--version" },
        &.{ "hanu", "-p", "x", "-V" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        try t.expect(r.code == 0 and r.err.len == 0);
        try t.expectEqualStrings("hanu " ++ version ++ "\n", r.out);
    }
}

test "usage errors name the argument, suggest a near match and exit 2 on stderr" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu --help' (or 'hanu <verb> --help') for usage.\n";
    const cases = [_]struct { argv: []const Text, tty: bool = false, err: Text }{
        .{ .argv = &.{ "hanu", "--modle", "x" }, .err = "error: unknown option '--modle'\nDid you mean '--model'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "-p", "x", "--model" }, .err = "error: option '--model' needs a value\n" ++ hint },
        .{ .argv = &.{ "hanu", "modle" }, .err = "error: unknown command 'modle'\nDid you mean 'models'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "foo" }, .err = "error: unknown command 'foo'\n" ++ hint },
        .{ .argv = &.{ "hanu", "--xyzzy" }, .err = "error: unknown option '--xyzzy'\n" ++ hint },
        .{ .argv = &.{ "hanu", "-v" }, .err = "error: unknown option '-v'\nDid you mean '-V'?\n" ++ hint },
        .{ .argv = &.{ "hanu", "--theme" }, .tty = true, .err = "error: option '--theme' needs a value\n" ++ hint },
        .{ .argv = &.{ "hanu", "models", "--jsno" }, .err = "error: unknown option '--jsno'\nDid you mean '--json'?\nRun 'hanu models --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "models", "-p", "x" }, .err = "error: option '-p' does not apply to 'hanu models'\nRun 'hanu models --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "models", "--base-url", "a", "--base-url", "b" }, .err = "error: option '--base-url' is given more than once\nRun 'hanu models --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "models", "--offline", "--refresh" }, .err = "error: '--offline' and '--refresh' cannot be combined\nRun 'hanu models --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "agent" }, .err = "error: no prompt: use -p PROMPT or --resume SESSION\nRun 'hanu agent --help' for usage.\n" },
        .{ .argv = &.{ "hanu", "-p", "x", "extra" }, .err = "error: unexpected argument 'extra'\n" ++ hint },
        .{ .argv = &.{ "hanu", "--resume", "a/b" }, .err = "error: invalid session id 'a/b'\n" ++ hint },
        .{ .argv = &.{ "hanu", "log" }, .err = "error: 'hanu log' needs exactly one SESSION\nRun 'hanu log --help' for usage.\n" },
    };
    for (cases) |c| {
        const r = try testStart(a, c.argv, c.tty);
        t.expectEqualStrings(c.err, r.err) catch |e| {
            std.debug.print("argv: {s}\n", .{try std.mem.join(a, " ", c.argv)});
            return e;
        };
        try t.expect(r.code == 2 and r.out.len == 0);
    }
}

test "valid command lines parse as before" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Want = struct {
        argv: []const Text,
        tty: bool = false,
        action: @TypeOf(@as(Args, .{}).action),
        role: ?Role = null,
        session: ?Text = null,
        prompt: ?Text = null,
        json: bool = false,
        once: bool = false,
        flags: []const Text = &.{},
    };
    const cases = [_]Want{
        .{ .argv = &.{"hanu"}, .tty = true, .action = .run },
        .{ .argv = &.{ "hanu", "fix it" }, .tty = true, .action = .run, .prompt = "fix it" },
        .{ .argv = &.{ "hanu", "--", "models" }, .tty = true, .action = .run, .prompt = "models" },
        .{ .argv = &.{ "hanu", "advisor" }, .tty = true, .action = .run, .role = .advisor },
        .{ .argv = &.{ "hanu", "-p", "explain" }, .action = .run, .prompt = "explain", .once = true },
        .{ .argv = &.{ "hanu", "-p", "list", "--json-events" }, .action = .run, .prompt = "list", .once = true, .json = true },
        .{ .argv = &.{ "hanu", "--resume", "sid" }, .action = .run, .session = "sid" },
        .{ .argv = &.{ "hanu", "--resume", "sid", "-p", "/rewind 3" }, .action = .run, .session = "sid", .prompt = "/rewind 3", .once = true },
        .{ .argv = &.{ "hanu", "--model", "m", "--effort", "high", "-p", "x" }, .action = .run, .prompt = "x", .once = true, .flags = &.{ "--model", "m", "--effort", "high" } },
        .{ .argv = &.{ "hanu", "--no-auto-retry", "--retry-max", "3", "-p", "x" }, .action = .run, .prompt = "x", .once = true, .flags = &.{ "--no-auto-retry", "--retry-max", "3" } },
        .{ .argv = &.{ "hanu", "--theme", "dawn" }, .tty = true, .action = .run, .flags = &.{ "--theme", "dawn" } },
        .{ .argv = &.{ "hanu", "probe", "--transport", "ws" }, .action = .probe, .flags = &.{ "--transport", "ws" } },
        .{ .argv = &.{ "hanu", "skills" }, .action = .skills },
        .{ .argv = &.{ "hanu", "log", "sid" }, .action = .log, .session = "sid" },
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "60", "--", "make test" }, .action = .task, .flags = &.{ "watch", "--timeout-s", "60", "--", "make test" } },
    };
    for (cases) |w| {
        const got = try testParse(a, w.argv, w.tty);
        try t.expectEqual(w.action, got.action);
        try t.expectEqual(w.role, got.role);
        try t.expectEqual(w.json, got.json);
        try t.expectEqual(w.once, got.print_once);
        if (w.session) |s| try t.expectEqualStrings(s, got.session.?) else try t.expect(got.session == null);
        if (w.prompt) |s| try t.expectEqualStrings(s, got.prompt.?) else try t.expect(got.prompt == null);
        try t.expectEqual(w.flags.len, got.flags.len);
        for (w.flags, got.flags) |x, y| try t.expectEqualStrings(x, y);
    }
}

test "option values keep -h and -V as text; help follows the verb's grammar" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const Text{
        &.{ "hanu", "--model", "-h" },
        &.{ "hanu", "models", "--offline", "-m", "-V" },
        &.{ "hanu", "-p", "x", "--effort", "-V" },
        &.{ "hanu", "task", "watch", "--timeout-s", "-h", "--", "true" },
    }) |argv| {
        const r = try testStart(a, argv, false);
        t.expect(r.out.len == 0) catch |e| {
            std.debug.print("{s}: printed {s}\n", .{ try std.mem.join(a, " ", argv), r.out });
            return e;
        };
    }
    try t.expectEqualStrings("-h", (try testStart(a, &.{ "hanu", "--resume", "-h" }, false)).args.?.session.?);
    try t.expectEqualStrings("--help", (try testStart(a, &.{ "hanu", "agent", "-p", "--help" }, false)).args.?.prompt.?);
    // models takes no prompt, so -p does not swallow the help request.
    const models = try testStart(a, &.{ "hanu", "models", "-p", "--help" }, false);
    try t.expect(models.code == 0 and std.mem.startsWith(u8, models.out, "Usage: hanu models"));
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
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "0", "--", "true" }, .err = "error: invalid arguments for 'hanu task watch'\n" ++ hint },
        .{ .argv = &.{ "hanu", "task", "cancel", "7" }, .err = "error: invalid arguments for 'hanu task cancel'\n" ++ hint },
        // -- ends option scanning even where --timeout-s expects its value.
        .{ .argv = &.{ "hanu", "task", "watch", "--timeout-s", "--", "-h" }, .err = "error: invalid arguments for 'hanu task watch'\n" ++ hint },
    };
    for (cases) |c| {
        const r = try testStart(a, c.argv, false);
        try t.expectEqualStrings(c.err, r.err);
        try t.expect(r.code == 2 and r.out.len == 0);
    }
    for ([_][]const Text{ &.{ "hanu", "task", "ls" }, &.{ "hanu", "task", "cancel", "bg-1-2-1" }, &.{ "hanu", "task", "watch", "--", "make test" } }) |argv|
        try t.expect((try testStart(a, argv, false)).args.?.action == .task);
}

test "diagnostics escape control bytes in quoted arguments" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const hint = "Run 'hanu --help' (or 'hanu <verb> --help') for usage.\n";
    try t.expectEqualStrings("error: unknown option '--bad\\x0aforged'\n" ++ hint, (try testStart(a, &.{ "hanu", "--bad\nforged" }, false)).err);
    try t.expectEqualStrings("error: unknown command '\\x1b[2J\\x7f\\\\'\n" ++ hint, (try testStart(a, &.{ "hanu", "\x1b[2J\x7f\\" }, false)).err);
    try t.expectEqualStrings("error: unknown command '\\xc2\\x9b修复'\n" ++ hint, (try testStart(a, &.{ "hanu", "\u{9b}修复" }, false)).err);
    // Bidi and other format characters could reorder or hide the line.
    try t.expectEqualStrings("error: unknown command '\\u{202e}ab\\u{2066}\\u{200b}'\n" ++ hint, (try testStart(a, &.{ "hanu", "\u{202e}ab\u{2066}\u{200b}" }, false)).err);
}

test "help lists every HANU_* setting and the user-only keys" {
    const t = std.testing;
    for ([_]Text{ "HANU_STORE", "HANU_WS_SOFT_TTL_S", "HANU_WS_IDLE_TTL_S", "HANU_EXTRA_HEADERS", "User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env" }) |want|
        try t.expect(std.mem.indexOf(u8, help(null), want) != null);
    try t.expect(std.mem.indexOf(u8, help(.probe), "--reasoning-effort") != null);
    try t.expect(std.mem.indexOf(u8, help(.agent), "themes/<name>.json") == null);
}
