const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const output = @import("output.zig");
const Role = runtime.Role;
const version = @import("features").version;
pub const user_agent = "hanu/" ++ version;

const Text = []const u8;
const Writer = std.Io.Writer;
const eq = std.mem.eql;
pub const Format = output.Format;

/// Bare verbs. Everything else that manages state is an object with actions.
const Verb = enum { agent, advisor, task, probe, status, help };
pub const Object = enum { session, model, skill, mcp, config, usage };
pub const Command = enum {
    session_list,
    session_show,
    session_log,
    session_rm,
    session_prune,
    session_export,
    model_list,
    model_show,
    skill_list,
    skill_show,
    mcp_ls,
    mcp_show,
    mcp_call,
    config_show,
    config_get,
    config_set,
    usage_agents,
};
pub const Action = enum { run, task, probe, status, object, help, version };

/// Removed spellings and the command that replaced each one.
const removed = [_]struct { Text, Text }{
    .{ "log", "hanu session log" },
    .{ "models", "hanu model list" },
    .{ "skills", "hanu skill list" },
};

pub const session_columns = [_]Text{ "id", "name", "last_activity", "role", "model", "first_message", "status", "launch_path", "head", "branch", "git_branch", "turns", "complete" };
const session_show_columns = session_columns ++ [_]Text{ "git_worktree", "git_common_dir", "forked_from", "running" };
pub const model_columns = [_]Text{ "id", "availability", "api", "profile", "window", "budget", "price", "efforts", "default", "owner", "family", "aa", "conflict", "ambiguous", "max_input_tokens", "max_tokens", "notes" };
const model_defaults = [_]Text{ "id", "availability", "api", "profile", "window", "efforts", "default", "aa" };
pub const skill_columns = [_]Text{ "name", "description", "path" };
pub const config_columns = [_]Text{ "key", "value", "source" };
const table_json = [_]Format{ .table, .json };
const json_md = [_]Format{ .json, .md };

pub const Spec = struct {
    object: Object,
    action: Text,
    args: []const Text = &.{},
    /// The first format is the default; empty means no -f.
    formats: []const Format = &.{},
    columns: []const Text = &.{},
    /// Table columns without -c; empty means all columns.
    defaults: []const Text = &.{},
    older: bool = false,
    project: bool = false,
    /// --offline, --refresh and the gateway options.
    catalog: bool = false,
    brief: Text,
    summary: Text,
    example: Text,
};

pub fn spec(c: Command) Spec {
    return switch (c) {
        .usage_agents => .{
            .object = .usage,
            .action = "--agents",
            .args = &.{"[SID]"},
            .formats = &table_json,
            .columns = &.{ "run", "session_id", "state", "model", "effort", "turns", "input", "cached", "output", "cost", "children_cost", "updated" },
            .brief = "worker usage and totals",
            .summary = "List worker runs and totals. Costs are in micro-USD. Inside Hanu Bash,\nomit SID to read the current session's ledger.",
            .example = "hanu usage --agents SESSION -f json",
        },
        .session_list => .{
            .object = .session,
            .action = "list",
            .formats = &table_json,
            .columns = &session_columns,
            .defaults = session_columns[0..6],
            .brief = "sessions of this directory, newest activity first",
            .summary = "List the sessions of this directory, newest activity first.",
            .example = "hanu session list -c id -c first_message",
        },
        .session_show => .{
            .object = .session,
            .action = "show",
            .args = &.{"SESSION"},
            .formats = &table_json,
            .columns = &session_show_columns,
            .brief = "one session's details",
            .summary = "Show one session: name, role, model, launch path, Git branch and\nworktree, fork source, head, turns, and whether a running Hanu holds it.",
            .example = "hanu session show SESSION -f json",
        },
        .session_log => .{
            .object = .session,
            .action = "log",
            .args = &.{"SESSION"},
            .brief = "published history as JSONL (no credentials)",
            .summary = "Print a session's published history as JSONL. Reads no model or retry\nsettings and no credentials.",
            .example = "hanu session log SESSION",
        },
        .session_rm => .{
            .object = .session,
            .action = "rm",
            .args = &.{"SESSION"},
            .brief = "delete a session that is not running",
            .summary = "Delete a session directory. A running session is never deleted.",
            .example = "hanu session rm SESSION",
        },
        .session_prune => .{
            .object = .session,
            .action = "prune",
            .older = true,
            .brief = "delete sessions idle for DURATION",
            .summary = "Delete the sessions of this directory with no activity for DURATION.\nRunning sessions are skipped.",
            .example = "hanu session prune --older 30d",
        },
        .session_export => .{
            .object = .session,
            .action = "export",
            .args = &.{"SESSION"},
            .formats = &json_md,
            .brief = "commands, exit codes, usage and last answer",
            .summary = "Export a session without a model call: status, launch path, head, the\ncommands run with exit codes, usage and the last answer. In JSON,\nusage_by_model groups tokens and costs by model. A journal line that\nfails verification is marked incomplete, never skipped.",
            .example = "hanu session export SESSION -f md",
        },
        .model_list => .{
            .object = .model,
            .action = "list",
            .formats = &table_json,
            .columns = &model_columns,
            .defaults = &model_defaults,
            .catalog = true,
            .brief = "gateway models with local metadata",
            .summary = "List gateway models with local metadata from ~/.config/hanu/models.json\nand .hanu/models.json. AA metrics are estimates, not capability claims.\nJSON keeps the versioned envelope; -c trims each model to those columns.",
            .example = "hanu model list --refresh -c id -c window",
        },
        .model_show => .{
            .object = .model,
            .action = "show",
            .args = &.{"ID"},
            .formats = &table_json,
            .columns = &model_columns,
            .catalog = true,
            .brief = "one model with its AA benchmark variants",
            .summary = "Show one model with its field sources and AA benchmark variants.",
            .example = "hanu model show gpt-5.4 -f json",
        },
        .skill_list => .{
            .object = .skill,
            .action = "list",
            .formats = &table_json,
            .columns = &skill_columns,
            .defaults = skill_columns[0..2],
            .brief = "the local skill index",
            .summary = "List the bounded, sorted local skill index (at most 64 entries) without\na model request.",
            .example = "hanu skill list -c name",
        },
        .skill_show => .{
            .object = .skill,
            .action = "show",
            .args = &.{"NAME"},
            .formats = &table_json,
            .columns = &skill_columns,
            .brief = "one skill and its SKILL.md path",
            .summary = "Show one indexed skill and the path of its SKILL.md.",
            .example = "hanu skill show NAME",
        },
        .mcp_ls => .{
            .object = .mcp,
            .action = "ls",
            .formats = &table_json,
            .columns = &.{ "server", "tool", "status" },
            .brief = "list live tools by server",
            .summary = "Start each configured server and list its tools. Unavailable servers\nget a row with no tool and make the command exit 1.",
            .example = "hanu mcp ls -f json",
        },
        .mcp_show => .{
            .object = .mcp,
            .action = "show",
            .args = &.{ "SERVER", "TOOL" },
            .formats = &table_json,
            .columns = &.{ "server", "tool", "description", "input_schema" },
            .brief = "show a description and input schema",
            .summary = "Fetch the live tool definition. Put -- before a tool starting with '-'.",
            .example = "hanu mcp show notes echo -c input_schema",
        },
        .mcp_call => .{
            .object = .mcp,
            .action = "call",
            .args = &.{ "SERVER", "TOOL", "JSON" },
            .formats = &table_json,
            .columns = &.{ "server", "tool", "is_error", "content", "structured_content" },
            .brief = "call a tool with one JSON object",
            .summary = "Send one JSON object ({} for no arguments). Put -- before a tool starting\nwith '-'. Print text by default, even with -f table. Use -c for fields or\n-f json for typed content. A tool error prints the result and exits 1.",
            .example = "hanu mcp call notes echo '{\"text\":\"hello\"}'",
        },
        .config_show => .{
            .object = .config,
            .action = "show",
            .formats = &table_json,
            .columns = &config_columns,
            .brief = "every value and the layer that set it",
            .summary = "Show the value a chat run would use for every key and the layer that\nset it: default, models.json, user, project, env or locale. Header values\nstay hidden.",
            .example = "hanu config show -c key -c source",
        },
        .config_get => .{
            .object = .config,
            .action = "get",
            .args = &.{"KEY"},
            .brief = "print one value",
            .summary = "Print the value a chat run would use for KEY.",
            .example = "hanu config get model",
        },
        .config_set => .{
            .object = .config,
            .action = "set",
            .args = &.{ "KEY", "VALUE" },
            .project = true,
            .brief = "write a value to the user or project config",
            .summary = "Write KEY to the user config, or with --project to .hanu/config.json.\nThe project file cannot take user-only keys: base_url, api_key_env,\nextra_headers, aa_api_key_env, worker_api_key_env and mcp_servers.\nSetting mcp_servers replaces the entire map of stdio servers.",
            .example = "hanu config set theme dawn",
        },
    };
}

fn about(o: Object) Text {
    return switch (o) {
        .session => "Sessions belong to the directory Hanu started in; -C DIR picks another.",
        .usage => "Show usage reported by workers.",
        .model => "Models come from the gateway, a local cache and local metadata files.",
        .mcp => "MCP servers come from mcp_servers in user config. Even ls runs local\nprograms as you, without a sandbox. No model key is needed.",
        .skill => "Skills come from skills_dirs (default ~/.agents/skills and .hanu/skills).",
        .config => "Precedence: CLI > HANU_* environment > .hanu/config.json > user config >\ndefaults. The user config is ~/.config/hanu/config.json.",
    };
}

fn commandOf(o: Object, word: Text) ?Command {
    for (std.meta.tags(Command)) |c| {
        const s = spec(c);
        if (s.object == o and eq(u8, s.action, word)) return c;
    }
    return null;
}

pub const Topic = union(enum) { top, verb: Verb, object: Object, command: Command };

pub const Args = struct {
    action: Action = .run,
    command: ?Command = null,
    /// What help was asked for.
    topic: Topic = .top,
    /// -C DIR: enter it before reading config, prompts or sessions.
    cwd: ?Text = null,
    role: ?Role = null,
    session: ?Text = null,
    /// -c: continue the newest session of the directory.
    cont: bool = false,
    fork: bool = false,
    name: ?Text = null,
    new_id: ?Text = null,
    prompt: ?Text = null,
    json: bool = false,
    print_once: bool = false,
    limits: config.Limits = .{},
    heartbeat_ms: ?u64 = null,
    handoff: bool = true,
    handoff_dir: ?Text = null,
    /// Positional arguments of an object action.
    targets: [3]Text = @splat(""),
    format: ?Format = null,
    columns: []const Text = &.{},
    older_s: u64 = 0,
    project: bool = false,
    query: config.models.Query = .{},
    /// Options for config, as spelled; a /resume relaunch carries them over.
    flags: []const Text = &.{},
    /// The project /resume checked before it started this process; only its
    /// relaunch passes `--resume-project`.
    resume_project: ?Text = null,
    /// `--resume` without a session id: open the /resume picker at start.
    pick: bool = false,
};

/// Added by the /resume relaunch alone, so neither listed nor suggested.
const resume_project = "--resume-project";

const Option = enum {
    literal,
    once,
    resume_id,
    fork,
    events,
    max_turns,
    max_cost,
    timeout,
    hard_limits,
    heartbeat,
    handoff,
    no_handoff,
    handoff_note,
    no_handoff_note,
    /// -c: --continue in a chat run, --column after an object action.
    c_short,
    cont,
    column,
    format,
    older,
    project,
    name,
    session_id,
    cwd,
    model,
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
    .{ "--", .literal },                        .{ "--help", .help },            .{ "-h", .help },                 .{ "--version", .version },
    .{ "-V", .version },                        .{ "-C", .cwd },                 .{ "--cwd", .cwd },               .{ "-p", .once },
    .{ "--json-events", .events },              .{ "--resume", .resume_id },     .{ "-c", .c_short },              .{ "--continue", .cont },
    .{ "-n", .name },                           .{ "--name", .name },            .{ "--session-id", .session_id }, .{ "-f", .format },
    .{ "--format", .format },                   .{ "--column", .column },        .{ "--older", .older },           .{ "--project", .project },
    .{ "--model", .model },                     .{ "--offline", .offline },      .{ "--refresh", .refresh },       .{ "--effort", .effort },
    .{ "--reasoning-effort", .effort },         .{ "--base-url", .base_url },    .{ "--extra-headers", .headers }, .{ "--api-key-env", .key_env },
    .{ "--store", .boolean },                   .{ "--no-store", .boolean },     .{ "--auto-retry", .boolean },    .{ "--no-auto-retry", .boolean },
    .{ "--transport", .value },                 .{ "--theme", .value },          .{ "--retry-max", .value },       .{ "--retry-max-delay-ms", .value },
    .{ "--context-window", .value },            .{ "--context-budget", .value }, .{ "--ws-soft-ttl-s", .value },   .{ "--ws-idle-ttl-s", .value },
    .{ "--max-turns", .max_turns },             .{ "--max-cost", .max_cost },    .{ "--timeout", .timeout },       .{ "--hard-limits", .hard_limits },
    .{ "--heartbeat", .heartbeat },             .{ "--handoff", .handoff },      .{ "--no-handoff", .no_handoff }, .{ "--handoff-note", .handoff_note },
    .{ "--no-handoff-note", .no_handoff_note }, .{ "--fork", .fork },
};
const options = std.StaticStringMap(Option).initComptime(option_list);

const Usage = error{
    UnknownOption,
    UnknownCommand,
    UnknownAction,
    MissingAction,
    MissingArgument,
    UnknownColumn,
    UnknownKey,
    UserOnlyKey,
    InvalidFormat,
    InvalidDuration,
    InvalidName,
    MisplacedOption,
    ResumeNeedsId,
    ForkNeedsSource,
    MissingOptionValue,
    DuplicateOption,
    ConflictingOptions,
    UnexpectedArgument,
    MissingPrompt,
    InvalidSession,
    InvalidConfig,
    InvalidMcpArguments,
    MissingTaskCommand,
    UnknownTaskCommand,
    InvalidTaskRequest,
    MissingTimeout,
};

/// Where parsing stood when it failed; parse fills it before it returns an error.
const Diag = struct {
    topic: Topic = .top,
    ctx: Ctx = .{},
    arg: Text = "",
    other: Text = "",
};

/// The grammar an option is checked against.
const Ctx = struct { action: Action = .run, command: ?Command = null };

pub const Outcome = union(enum) { run: Args, exit: u8 };

/// Help and the version go to `out` with exit 0; usage errors go to `err` with exit 2.
pub fn start(a: std.mem.Allocator, argv: []const Text, tty: bool, out: *Writer, err: *Writer) !Outcome {
    var diag: Diag = .{};
    const args = parse(a, argv, tty, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |usage| {
            try report(err, usage, diag);
            try err.flush();
            if (diag.ctx.action == .run and wantsJson(argv)) try @import("headless").writeStartError(out, usage);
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

// The parser may fail before it reaches --json-events. Skip option operands
// so a literal prompt or value named --json-events cannot select the protocol.
fn wantsJson(argv: []const Text) bool {
    var i: usize = 1;
    if (i + 1 < argv.len and options.get(argv[i]) == .cwd and !optionWord(argv[i + 1])) i += 2;
    if (i < argv.len) {
        if (std.meta.stringToEnum(Object, argv[i]) != null) return false;
        if (std.meta.stringToEnum(Verb, argv[i])) |verb| switch (verb) {
            .agent, .advisor => i += 1,
            else => return false,
        };
    }
    while (i < argv.len) : (i += 1) {
        const opt = options.get(argv[i]) orelse continue;
        switch (opt) {
            .events => return true,
            .literal => return false,
            .once => i += 1,
            else => if (takesValue(.{}, opt) and i + 1 < argv.len and !optionWord(argv[i + 1])) {
                i += 1;
            },
        }
    }
    return false;
}

fn allows(x: Ctx, opt: Option) bool {
    const run = x.action == .run;
    const selection = run or x.action == .probe or x.action == .status;
    const s: ?Spec = if (x.command) |c| spec(c) else null;
    const catalog = if (s) |v| v.catalog else false;
    return switch (opt) {
        .literal, .once, .events, .resume_id, .cont, .fork, .name, .session_id, .max_turns, .max_cost, .timeout, .hard_limits => run,
        .heartbeat, .handoff, .no_handoff, .handoff_note, .no_handoff_note => run,
        .c_short => run or (s != null and s.?.columns.len != 0),
        .column => s != null and s.?.columns.len != 0,
        .format => s != null and s.?.formats.len != 0,
        .older => s != null and s.?.older,
        .project => s != null and s.?.project,
        .offline, .refresh => catalog,
        .base_url, .key_env, .headers => selection or catalog,
        .model, .effort, .value, .boolean => selection,
        .cwd, .help, .version => false,
    };
}

fn takesValue(x: Ctx, opt: Option) bool {
    return switch (opt) {
        .events, .hard_limits, .offline, .refresh, .boolean, .project, .cont, .fork, .help, .version => false,
        .no_handoff, .handoff_note, .no_handoff_note => false,
        .c_short => x.action != .run,
        else => true,
    };
}

/// A known option other than the help and version spellings, which arrived after
/// scripts could already pass them as values.
fn optionWord(word: Text) bool {
    const opt = options.get(word) orelse return false;
    return opt != .help and opt != .version;
}

/// -h/--help and -V/--version count only where an option may stand: never as the
/// value of an option the command takes, nor after `--`. task takes no option values
/// except --timeout-s and --cursor.
fn early(argv: []const Text, from: usize, x: Ctx) ?Action {
    const task = x.action == .task;
    var i = from;
    while (i < argv.len) : (i += 1) {
        if (task and eq(u8, argv[i], "--")) return null;
        // Each takes the next word unless that word is the -- terminator.
        if (task and (eq(u8, argv[i], "--timeout-s") or eq(u8, argv[i], "--cursor"))) {
            i += @intFromBool(i + 1 < argv.len and !eq(u8, argv[i + 1], "--"));
            continue;
        }
        const opt = options.get(argv[i]) orelse continue;
        switch (opt) {
            .help => return .help,
            .version => return .version,
            .literal => return null,
            // Mirror parse: -p takes any next word, --resume no word that
            // starts with a dash; other values must not be options.
            else => if (!task and allows(x, opt) and takesValue(x, opt) and i + 1 < argv.len and switch (opt) {
                .once => true,
                .resume_id => resumeId(argv[i + 1]),
                else => !optionWord(argv[i + 1]),
            }) {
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
        error.MissingTimeout => return error.MissingTimeout,
        else => return error.InvalidTaskRequest,
    };
}

/// Whether `word` after a bare `--resume` is its session id: never a word
/// that starts with a dash.
fn resumeId(word: Text) bool {
    return !std.mem.startsWith(u8, word, "-");
}

fn sessionId(id: Text) !Text {
    return if (runtime.inventory.validId(id)) id else error.InvalidSession;
}

/// The rule /rename applies too.
fn sessionName(name: Text) !Text {
    return if (runtime.inventory.validName(name)) name else error.InvalidName;
}

fn removedForm(word: Text) ?Text {
    for (removed) |r| if (eq(u8, r[0], word)) return r[1];
    return null;
}

pub fn parse(a: std.mem.Allocator, argv: []const Text, tty: bool, diag: *Diag) (Usage || std.mem.Allocator.Error)!Args {
    var args: Args = .{};
    var i: usize = 1;
    // -C applies before everything else, so it must come first.
    if (i < argv.len and options.get(argv[i]) == .cwd) {
        diag.arg = argv[i];
        if (i + 1 >= argv.len or std.mem.startsWith(u8, argv[i + 1], "-")) return error.MissingOptionValue;
        args.cwd = argv[i + 1];
        i += 2;
    }
    if (i == argv.len and !tty) return .{ .action = .help };
    const word = if (i < argv.len) argv[i] else "";
    if (std.meta.stringToEnum(Verb, word)) |verb| {
        diag.topic = .{ .verb = verb };
        i += 1;
        switch (verb) {
            .help => {
                diag.topic = .top;
                return helpTopic(argv[i..], diag);
            },
            .task => {
                if (early(argv, i, .{ .action = .task })) |act| return .{ .action = act, .topic = diag.topic };
                try checkTask(a, argv[i..], diag);
                return .{ .action = .task, .cwd = args.cwd, .flags = argv[i..] };
            },
            .probe => args.action = .probe,
            .status => args.action = .status,
            .agent => args.role = .agent,
            .advisor => args.role = .advisor,
        }
    } else if (std.meta.stringToEnum(Object, word)) |object| {
        return parseObject(a, argv, i + 1, object, args, diag);
    } else if (word.len != 0 and !std.mem.startsWith(u8, word, "-") and (!tty or removedForm(word) != null)) {
        if (early(argv, i + 1, .{})) |act| return .{ .action = act };
        diag.arg = word;
        return error.UnknownCommand;
    }
    const x: Ctx = .{ .action = args.action };
    diag.ctx = x;
    if (early(argv, i, x)) |act| return .{ .action = act, .topic = diag.topic };
    var flags: std.ArrayList(Text) = .empty;
    var seen: std.EnumSet(Option) = .empty;
    var spelled: std.EnumArray(Option, Text) = .initFill("");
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
        if (args.action == .run and eq(u8, arg, resume_project)) {
            if (args.resume_project != null) return error.DuplicateOption;
            if (i >= argv.len or optionWord(argv[i])) return error.MissingOptionValue;
            args.resume_project = argv[i];
            i += 1;
            continue;
        }
        const opt = options.get(arg) orelse return error.UnknownOption;
        if (opt == .cwd) return error.MisplacedOption;
        if (!allows(x, opt)) return error.UnknownOption;
        const canonical = if (opt == .c_short) Option.cont else opt;
        const single = switch (canonical) {
            .model, .effort, .once, .resume_id, .cont, .fork, .name, .session_id, .max_turns, .max_cost, .timeout, .hard_limits => true,
            .heartbeat, .handoff => true,
            else => false,
        };
        if (single and seen.contains(canonical)) return error.DuplicateOption;
        seen.insert(canonical);
        spelled.set(canonical, arg);
        switch (canonical) {
            .hard_limits => {
                args.limits.hard = true;
                continue;
            },
            .events => {
                args.json = true;
                continue;
            },
            .fork => {
                args.fork = true;
                continue;
            },
            .cont => {
                args.cont = true;
                continue;
            },
            .no_handoff => {
                args.handoff = false;
                continue;
            },
            .handoff_note, .no_handoff_note, .boolean => {
                try flags.append(a, arg);
                continue;
            },
            else => {},
        }
        if (canonical == .resume_id and (i >= argv.len or !resumeId(argv[i]))) {
            // In a terminal, as `claude --resume`: pick the session at start.
            if (!tty) return error.ResumeNeedsId;
            args.pick = true;
            continue;
        }
        if (i >= argv.len or (opt != .literal and opt != .once and optionWord(argv[i]))) return error.MissingOptionValue;
        const v = argv[i];
        i += 1;
        switch (canonical) {
            .max_turns => args.limits.max_turns = try config.maxTurns(v),
            .max_cost => args.limits.max_cost_microusd = try config.maxCost(v),
            .timeout => {
                diag.arg = v;
                args.limits.timeout_ms = try config.timeoutMs(v);
            },
            .heartbeat => {
                diag.arg = v;
                const ms = try config.timeoutMs(v);
                if (ms > 3600000) return error.InvalidDuration;
                args.heartbeat_ms = ms;
            },
            .handoff => {
                if (v.len == 0) return error.MissingOptionValue;
                args.handoff_dir = v;
            },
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
            .session_id => {
                diag.arg = v;
                args.new_id = try sessionId(v);
            },
            .name => {
                diag.arg = v;
                args.name = try sessionName(v);
            },
            else => {
                if (canonical == .model) {
                    diag.arg = v;
                    if (!config.models.validId(v)) return error.InvalidConfig;
                }
                try flags.appendSlice(a, &.{ arg, v });
            },
        }
    }
    if (!args.print_once and !args.json) {
        for ([_]Option{ .max_turns, .max_cost, .timeout, .hard_limits, .heartbeat, .handoff, .no_handoff, .handoff_note, .no_handoff_note }) |opt| if (seen.contains(opt)) {
            diag.arg = spelled.get(opt);
            return error.UnexpectedArgument;
        };
    }
    if (args.fork and !args.cont and args.session == null) return error.ForkNeedsSource;
    const conflicts = [_][2]Option{ .{ .cont, .resume_id }, .{ .name, .resume_id }, .{ .session_id, .resume_id }, .{ .name, .cont }, .{ .session_id, .cont }, .{ .hard_limits, .handoff_note } };
    for (conflicts) |pair| if (seen.contains(pair[0]) and seen.contains(pair[1])) {
        if (args.fork and (pair[0] == .name or pair[0] == .session_id)) continue;
        diag.arg = spelled.get(pair[0]);
        diag.other = spelled.get(pair[1]);
        return error.ConflictingOptions;
    };
    if (args.pick and (args.prompt != null or args.json)) return error.ResumeNeedsId;
    // Only the relaunch passes it, always with --resume: anywhere else it is unknown.
    if (args.resume_project != null and args.session == null) {
        diag.arg = resume_project;
        return error.UnknownOption;
    }
    if (args.action == .run and args.session == null and !args.cont and args.prompt == null and !tty and !args.json) return error.MissingPrompt;
    args.flags = flags.items;
    return args;
}

fn parseObject(a: std.mem.Allocator, argv: []const Text, from: usize, object: Object, base: Args, diag: *Diag) (Usage || std.mem.Allocator.Error)!Args {
    var args = base;
    var i = from;
    diag.topic = .{ .object = object };
    const word = if (i < argv.len) argv[i] else "";
    const c = commandOf(object, word) orelse {
        if (early(argv, i, .{ .action = .object })) |act| return .{ .action = act, .topic = diag.topic };
        if (object == .usage) {
            diag.arg = "--agents";
            return error.MissingArgument;
        }
        if (word.len == 0 or std.mem.startsWith(u8, word, "-")) return error.MissingAction;
        diag.arg = word;
        return error.UnknownAction;
    };
    i += 1;
    const s = spec(c);
    const x: Ctx = .{ .action = .object, .command = c };
    diag.topic = .{ .command = c };
    diag.ctx = x;
    if (early(argv, i, x)) |act| return .{ .action = act, .topic = diag.topic };
    args.action = .object;
    args.command = c;
    var flags: std.ArrayList(Text) = .empty;
    var columns: std.ArrayList(Text) = .empty;
    var seen: std.EnumSet(Option) = .empty;
    var spelled: std.EnumArray(Option, Text) = .initFill("");
    var n: usize = 0;
    var literal = false;
    while (i < argv.len) {
        const arg = argv[i];
        i += 1;
        diag.arg = arg;
        if (!literal and object == .mcp and eq(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (literal or arg.len < 2 or arg[0] != '-') {
            if (n == s.args.len) return error.UnexpectedArgument;
            args.targets[n] = arg;
            n += 1;
            continue;
        }
        const opt = options.get(arg) orelse return error.UnknownOption;
        if (opt == .cwd) return error.MisplacedOption;
        if (!allows(x, opt)) return error.UnknownOption;
        const canonical = if (opt == .c_short) Option.column else opt;
        const single = switch (canonical) {
            .format, .older, .project, .offline, .refresh, .base_url, .key_env => true,
            else => false,
        };
        if (single and seen.contains(canonical)) return error.DuplicateOption;
        seen.insert(canonical);
        spelled.set(canonical, arg);
        switch (canonical) {
            .offline, .refresh => {
                if (canonical == .offline) args.query.offline = true else args.query.refresh = true;
                if (args.query.offline and args.query.refresh) {
                    diag.arg = spelled.get(.offline);
                    diag.other = spelled.get(.refresh);
                    return error.ConflictingOptions;
                }
                continue;
            },
            .project => {
                args.project = true;
                continue;
            },
            else => {},
        }
        if (i >= argv.len or optionWord(argv[i])) return error.MissingOptionValue;
        const v = argv[i];
        i += 1;
        diag.arg = v;
        switch (canonical) {
            .format => {
                const f = std.meta.stringToEnum(Format, v) orelse return error.InvalidFormat;
                if (std.mem.findScalar(Format, s.formats, f) == null) return error.InvalidFormat;
                args.format = f;
            },
            .column => {
                for (s.columns) |name| {
                    if (eq(u8, name, v)) break;
                } else return error.UnknownColumn;
                try columns.append(a, v);
            },
            .older => args.older_s = try config.duration(v),
            else => try flags.appendSlice(a, &.{ arg, v }),
        }
    }
    if (n < s.args.len and c != .usage_agents) {
        diag.arg = s.args[n];
        return error.MissingArgument;
    }
    if (s.older and !seen.contains(.older)) {
        diag.arg = "--older DURATION";
        return error.MissingArgument;
    }
    diag.arg = args.targets[0];
    switch (c) {
        .session_show, .session_log, .session_rm, .session_export => _ = try sessionId(args.targets[0]),
        .usage_agents => if (n != 0) {
            _ = try sessionId(args.targets[0]);
        },
        .model_show => {
            if (!config.models.validId(args.targets[0])) return error.InvalidConfig;
            args.query.id = args.targets[0];
        },
        .mcp_call => {
            // Report usage errors before looking up a server or its environment.
            const json = args.targets[2];
            if (json.len > 64 * 1024) return error.InvalidMcpArguments;
            const value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .parse_numbers = false }) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidMcpArguments;
            if (value != .object) return error.InvalidMcpArguments;
        },
        .config_get, .config_set => {
            const k = config.findKey(args.targets[0]) orelse return error.UnknownKey;
            if (args.project and k.user_only) return error.UserOnlyKey;
        },
        else => {},
    }
    args.columns = columns.items;
    args.flags = flags.items;
    return args;
}

/// `hanu help [OBJECT [ACTION]]` names the same page as `--help`.
fn helpTopic(rest: []const Text, diag: *Diag) Usage!Args {
    if (rest.len == 0) return .{ .action = .help };
    diag.arg = rest[0];
    if (std.meta.stringToEnum(Verb, rest[0])) |v| {
        if (rest.len > 1) {
            diag.arg = rest[1];
            return error.UnexpectedArgument;
        }
        return .{ .action = .help, .topic = if (v == .help) .top else .{ .verb = v } };
    }
    const object = std.meta.stringToEnum(Object, rest[0]) orelse return error.UnknownCommand;
    if (rest.len == 1) return .{ .action = .help, .topic = .{ .object = object } };
    diag.topic = .{ .object = object };
    diag.arg = rest[1];
    const c = commandOf(object, rest[1]) orelse return error.UnknownAction;
    if (rest.len > 2) {
        diag.topic = .{ .command = c };
        diag.arg = rest[2];
        return error.UnexpectedArgument;
    }
    return .{ .action = .help, .topic = .{ .command = c } };
}

fn report(w: *Writer, e: Usage, d: Diag) Writer.Error!void {
    var near: ?Text = null;
    var columns: []const Text = &.{};
    switch (e) {
        error.UnknownOption => if (options.has(d.arg)) {
            try w.print("error: option '{f}' does not apply to '", .{quoted(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("'\n");
        } else {
            try w.print("error: unknown option '{f}'\n", .{quoted(d.arg)});
            for (option_list) |entry| {
                const opt = entry[1];
                if (opt == .literal or !(opt == .help or opt == .version or allows(d.ctx, opt))) continue;
                near = closer(d.arg, entry[0], near);
            }
        },
        error.UnknownCommand => {
            try w.print("error: unknown command '{f}'\n", .{quoted(d.arg)});
            near = removedForm(d.arg);
            if (near == null) {
                for (std.meta.tags(Verb)) |v| near = closer(d.arg, @tagName(v), near);
                for (std.meta.tags(Object)) |o| near = closer(d.arg, @tagName(o), near);
            }
        },
        error.UnknownAction => {
            const o = d.topic.object;
            try w.print("error: unknown action '{f}' for 'hanu {t}'\n", .{ quoted(d.arg), o });
            for (std.meta.tags(Command)) |c| if (spec(c).object == o) {
                near = closer(d.arg, spec(c).action, near);
            };
        },
        error.MissingAction => {
            const o = d.topic.object;
            try w.print("error: missing action for 'hanu {t}':", .{o});
            for (std.meta.tags(Command)) |c| if (spec(c).object == o) try w.print(" {s}", .{spec(c).action});
            try w.writeByte('\n');
        },
        error.MissingArgument => {
            try w.writeAll("error: '");
            try commandName(w, d.topic);
            try w.print("' needs {s}\n", .{d.arg});
        },
        error.UnknownColumn => {
            try w.print("error: unknown column '{f}' for '", .{quoted(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("'\n");
            columns = spec(d.ctx.command.?).columns;
            for (columns) |c| near = closer(d.arg, c, near);
        },
        error.UnknownKey => {
            try w.print("error: unknown config key '{f}'\n", .{quoted(d.arg)});
            for (config.keys) |k| near = closer(d.arg, k.name, near);
        },
        error.UserOnlyKey => try w.print("error: '{s}' is a user-only key; .hanu/config.json cannot set it\n", .{d.arg}),
        error.InvalidFormat => {
            try w.print("error: invalid format '{f}' for '", .{quoted(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("': use");
            const formats = spec(d.ctx.command.?).formats;
            for (formats, 0..) |f, i| try w.print("{s}{t}", .{ if (i == 0) " " else " or ", f });
            try w.writeByte('\n');
        },
        error.InvalidDuration => try w.print("error: invalid duration '{f}': use a whole number followed by s, m, h, d or w, like 30d\n", .{quoted(d.arg)}),
        error.InvalidName => try w.print("error: invalid session name '{f}': use " ++ runtime.inventory.name_rule ++ "\n", .{quoted(d.arg)}),
        error.MisplacedOption => try w.print("error: '{s}' must come first, as in 'hanu -C DIR session list'\n", .{d.arg}),
        error.ForkNeedsSource => try w.writeAll("error: '--fork' requires --resume SID or -c\n"),
        error.ResumeNeedsId => try w.writeAll("error: '--resume' needs a session id; 'hanu session list' shows the sessions here\n"),
        error.MissingOptionValue => try w.print("error: option '{f}' needs a value\n", .{quoted(d.arg)}),
        error.DuplicateOption => if (eq(u8, d.arg, "-p") or eq(u8, d.arg, "--") or !std.mem.startsWith(u8, d.arg, "-"))
            try w.writeAll("error: only one prompt is allowed\n")
        else
            try w.print("error: option '{f}' is given more than once\n", .{quoted(d.arg)}),
        error.ConflictingOptions => try w.print("error: '{s}' and '{s}' cannot be combined\n", .{ d.arg, d.other }),
        error.UnexpectedArgument => try w.print("error: unexpected argument '{f}'\n", .{quoted(d.arg)}),
        error.MissingPrompt => try w.writeAll("error: no prompt: use -p PROMPT, --json-events or --resume SESSION\n"),
        error.InvalidSession => try w.print("error: invalid session id '{f}'\n", .{quoted(d.arg)}),
        error.InvalidMcpArguments => try w.writeAll("error: expected one JSON object of at most 64 KiB\n"),
        error.InvalidConfig => if (eq(u8, d.arg, "--max-turns") or eq(u8, d.arg, "--max-cost"))
            try w.print("error: invalid value for '{s}'\n", .{d.arg})
        else
            try w.print("error: invalid model id '{f}'\n", .{quoted(d.arg)}),
        error.MissingTaskCommand => try w.writeAll("error: missing task command: watch, ls or cancel\n"),
        error.UnknownTaskCommand => {
            try w.print("error: unknown task command '{f}'\n", .{quoted(d.arg)});
            for (task_commands) |c| near = closer(d.arg, c, near);
        },
        error.MissingTimeout => try w.writeAll("error: watch needs --timeout-s N (estimate the run time; 1..86400)\n"),
        error.InvalidTaskRequest => try w.print("error: invalid arguments for 'hanu task {s}'\n", .{d.arg}),
    }
    if (near) |n| try w.print("Did you mean '{s}'?\n", .{n});
    if (columns.len != 0) {
        try w.writeAll("Columns:");
        for (columns) |c| try w.print(" {s}", .{c});
        try w.writeByte('\n');
    }
    if (d.topic == .top) return w.writeAll("Run 'hanu --help' (or 'hanu <command> --help') for usage.\n");
    try w.writeAll("Run '");
    try commandName(w, d.topic);
    try w.writeAll(" --help' for usage.\n");
}

/// `hanu`, `hanu probe`, `hanu session` or `hanu session list`.
fn commandName(w: *Writer, topic: Topic) Writer.Error!void {
    try w.writeAll("hanu");
    switch (topic) {
        .top => {},
        .verb => |v| try w.print(" {t}", .{v}),
        .object => |o| try w.print(" {t}", .{o}),
        .command => |c| try w.print(" {t} {s}", .{ spec(c).object, spec(c).action }),
    }
}

/// Quote an argument for a diagnostic: control bytes, invalid UTF-8, format
/// characters and the backslash are escaped so an argument cannot forge terminal output.
fn quoted(text: Text) output.Safe {
    return output.safe(text);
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

pub fn help(topic: Topic) Text {
    return switch (topic) {
        .top => top_help,
        .verb => |v| switch (v) {
            .agent => agent_help,
            .advisor => advisor_help,
            .probe => probe_help,
            .status => status_help,
            .task => task_help,
            .help => top_help,
        },
        .object => |o| switch (o) {
            inline else => |known| comptime objectHelp(known),
        },
        .command => |c| switch (c) {
            inline else => |known| comptime actionHelp(known),
        },
    };
}

fn join(comptime items: anytype, comptime sep: Text) Text {
    var text: Text = "";
    for (items, 0..) |item, i| text = text ++ (if (i == 0) "" else sep) ++ (if (@TypeOf(item) == Format) @tagName(item) else item);
    return text;
}

/// `head a, b, c` wrapped before column 79, continuation lines indented.
fn wrapList(comptime head: Text, comptime items: []const Text) Text {
    var text: Text = head;
    var used = head.len;
    for (items, 0..) |item, i| {
        const piece = item ++ (if (i + 1 < items.len) "," else "");
        if (used + 1 + piece.len > 78) {
            text = text ++ "\n ";
            used = 1;
        }
        text = text ++ " " ++ piece;
        used += 1 + piece.len;
    }
    return text ++ "\n";
}

fn pad(comptime left: Text, comptime width: usize) Text {
    return left ++ @as([if (left.len < width) width - left.len else 1]u8, @splat(' '));
}

fn usageLine(comptime c: Command) Text {
    const s = spec(c);
    var u: Text = "hanu " ++ @tagName(s.object) ++ " " ++ s.action;
    for (s.args) |arg| u = u ++ " " ++ arg;
    if (s.older) u = u ++ " --older DURATION";
    if (s.formats.len != 0) u = u ++ " [-f " ++ join(s.formats, "|") ++ "]";
    if (s.columns.len != 0) u = u ++ " [-c COLUMN]...";
    if (s.project) u = u ++ " [--project]";
    if (s.catalog) u = u ++ " [options]";
    return u;
}

fn actionHelp(comptime c: Command) Text {
    @setEvalBranchQuota(100_000);
    const s = spec(c);
    var text: Text = "Usage: " ++ usageLine(c) ++ "\n\n" ++ s.summary ++ "\n";
    if (s.columns.len != 0) {
        text = text ++ "\n" ++ wrapList("Columns:", s.columns);
        if (s.defaults.len != 0) text = text ++ wrapList("Table default:", s.defaults);
    }
    var opts: Text = "";
    if (s.formats.len != 0) opts = opts ++ pad("  -f, --format " ++ join(s.formats, "|"), 26) ++ "output format (default " ++ @tagName(s.formats[0]) ++ ")\n";
    if (s.columns.len != 0) opts = opts ++ pad("  -c, --column COLUMN", 26) ++ "show this column; repeat to pick more\n";
    if (s.older) opts = opts ++ pad("  --older DURATION", 26) ++ "a whole number and s, m, h, d or w, like 30d\n";
    if (s.project) opts = opts ++ pad("  --project", 26) ++ "write .hanu/config.json, not the user config\n";
    if (s.catalog) opts = opts ++ pad("  --offline", 26) ++ "read the cache only; send no request\n" ++
        pad("  --refresh", 26) ++ "query the gateway now and update the cache\n" ++
        "  --base-url URL  --api-key-env NAME  --extra-headers JSON\n";
    if (opts.len != 0) text = text ++ "\nOptions\n" ++ opts;
    return text ++ "\nExample\n  " ++ s.example ++ "\n";
}

fn objectHelp(comptime o: Object) Text {
    @setEvalBranchQuota(100_000);
    var text: Text = "Usage: hanu " ++ @tagName(o) ++ " <action> [options]\n\n" ++ about(o) ++ "\n\nActions\n";
    for (std.meta.tags(Command)) |c| {
        const s = spec(c);
        if (s.object != o) continue;
        var left: Text = "  " ++ s.action;
        for (s.args) |arg| left = left ++ " " ++ arg;
        if (s.older) left = left ++ " --older DUR";
        text = text ++ pad(left, 26) ++ s.brief ++ "\n";
    }
    return text ++ "\nRun 'hanu " ++ @tagName(o) ++ " <action> --help' for its options and columns.\n";
}

const top_help = "hanu " ++ version ++ " - a terminal coding agent whose one tool is bash\n" ++
    \\
    \\Usage: hanu [-C DIR] [agent|advisor] [options] [FIRST_MESSAGE]
    \\       hanu [-C DIR] <command> [<action>] [options]
    \\'hanu help <command>' or 'hanu <command> --help' shows the details.
    \\
    \\Start
    \\  hanu                                 interactive TUI (agent role)
    \\  hanu 'fix the failing test'          TUI with a first message
    \\  hanu -- session                      first message that looks like a command or option
    \\  hanu advisor                         TUI as the Advisor (+ ~/.config/hanu/advisor.md)
    \\  hanu -n NAME | --session-id ID       name a new session or choose its id
    \\
    \\Headless
    \\  hanu -p 'explain how tests run'      print only the final answer to stdout
    \\  hanu --json-events                   read JSONL from stdin and write JSONL events
    \\
    \\Sessions (kept per launch directory; -C DIR picks another)
    \\  hanu -c                              continue the newest session here
    \\  hanu --resume SID                    resume a session
    \\  hanu --resume SID --fork             copy history into a new session; files stay shared
    \\  hanu --resume SID -p '/rewind ID'    rewind without the TUI (also /branch, /clear)
    \\  hanu session list | show SID | log SID | export SID
    \\  hanu session rm SID | prune --older 30d
    \\  hanu usage --agents [SID]            worker usage and totals in micro-USD
    \\
    \\Models, skills, MCP and config
    \\  hanu model list | model show ID      gateway models with local metadata
    \\  hanu --model ID --effort high        choose the model and reasoning effort
    \\  hanu skill list | skill show NAME    the local skill index
    \\  hanu mcp ls                          run configured servers to list tools
    \\  hanu mcp show SERVER TOOL            describe a tool and its input schema
    \\  hanu mcp call SERVER TOOL JSON       call once and print text
    \\  hanu config show | get KEY | set KEY VALUE [--project]
    \\  list and show print a table; -f json for scripts, -c COLUMN to pick columns
    \\
    \\Setup and checks
    \\  hanu status                          show the next launch and key source offline
    \\  hanu probe [--transport ws|sse]      test the gateway; exit 77 without a key
    \\
    \\Background tasks (inside the Advisor's bash tool)
    \\  hanu task watch --timeout-s 60 -- 'make test'
    \\  hanu task ls [--cursor N] | hanu task cancel ID
    \\
    \\Options
    \\  --base-url URL  --api-key-env NAME  --model ID  --effort LEVEL
    \\  --transport auto|ws|sse  --context-window N  --context-budget VALUE
    \\  --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\  --store | --no-store  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\  --extra-headers JSON  --theme NAME  -C, --cwd DIR  -h, --help  -V, --version
    \\  Inside the TUI, /help lists keys and slash commands.
    \\
    \\Environment: HANU_API_KEY, HANU_BASE_URL, HANU_MODEL, HANU_REASONING_EFFORT,
    \\  HANU_CONTEXT_WINDOW, HANU_CONTEXT_BUDGET, HANU_TRANSPORT, HANU_API_KEY_ENV,
    \\  HANU_AA_API_KEY_ENV, HANU_WORKER_API_KEY_ENV, HANU_EXTRA_HEADERS, HANU_THEME, HANU_AUTO_RETRY,
    \\  HANU_RETRY_MAX, HANU_RETRY_MAX_DELAY_MS, HANU_STORE, HANU_WS_SOFT_TTL_S,
    \\  HANU_WS_IDLE_TTL_S
    \\Precedence: CLI > HANU_* environment > .hanu/config.json > ~/.config/hanu/config.json
    \\User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env, worker_api_key_env,
    \\  mcp_servers (not in .hanu/config.json)
    \\Exit codes: 0 ok, 1 failure, 2 usage error, 4 unknown effects, 77 no API key, 130 cancelled
    \\
;

const chat_options =
    \\Options
    \\  -p PROMPT              run one plain turn or start the first JSONL turn
    \\  --json-events          read JSONL from non-terminal stdin; emit JSONL without OSC
    \\  --max-turns N          completed responses, 1..10000 (-p or --json-events)
    \\  --max-cost USD         positive decimal, up to six fractional digits (headless)
    \\  --timeout DURATION     process time including idle, e.g. 30s or 5m (headless)
    \\  --hard-limits          stop before the next send; cancel on timeout (headless)
    \\  --heartbeat DURATION   report quiet active turns (1s to 1h, headless)
    \\  --handoff DIR          export stopped turns here (default: session's handoff/)
    \\  --no-handoff           disable automatic headless exports
    \\  --handoff-note | --no-handoff-note  request a note at a soft limit (default off)
    \\  --resume [SESSION]     resume a session; without one, pick it from a list
    \\  -c, --continue         resume the newest session of this directory
    \\  --fork                 with --resume SID or -c, copy history into a new session
    \\                         Both sessions edit the same files.
    \\  -n, --name NAME        name a new session (shown by 'hanu session list')
    \\  --session-id ID        choose a new session's id (letters, digits, - and _)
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
    \\Usage: hanu [-C DIR] [agent] [options] [FIRST_MESSAGE]
    \\       hanu [agent] -p PROMPT [options]
    \\       hanu [agent] --json-events [-p PROMPT] [options]
    \\       hanu [agent] --resume SESSION|-c [-p PROMPT] [--json-events] [options]
    \\
    \\Chat in the default agent role: the TUI on a terminal, or one turn with -p.
    \\Use -- FIRST_MESSAGE when the message looks like a command or an option.
    \\
++ chat_options ++
    \\
    \\Examples
    \\  hanu agent 'fix the failing test'
    \\  hanu -n flaky-test -p 'explain how tests run' --json-events
    \\  hanu -c -p '/rewind 3'
    \\
;

const advisor_help =
    \\Usage: hanu [-C DIR] advisor [options] [FIRST_MESSAGE]
    \\       hanu advisor -p PROMPT [options]
    \\       hanu advisor --json-events [-p PROMPT] [options]
    \\       hanu advisor --resume SESSION|-c [-p PROMPT] [--json-events] [options]
    \\
    \\Chat in the Advisor role: the Advisor prompt plus ~/.config/hanu/advisor.md.
    \\The interactive Advisor stages background tasks ('hanu task --help');
    \\inspect or stop them with /bg [ls|cancel ID|cancel all]. With -c, the newest
    \\Advisor session continues.
    \\
++ chat_options ++
    \\
    \\Examples
    \\  hanu advisor
    \\  hanu advisor -p 'review the plan in PLAN.md'
    \\
;

const status_help =
    \\Usage: hanu status [options]
    \\
    \\Show the model, provider, reasoning effort and key source for the next launch.
    \\No session or network request.
    \\
    \\Options
    \\  --model ID  --effort LEVEL (alias --reasoning-effort)  --api-key-env NAME
    \\  --base-url URL  --transport auto|ws|sse  --extra-headers JSON
    \\  --context-window N  --context-budget VALUE  --theme NAME
    \\  --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\  --store | --no-store  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\
;

const probe_help =
    \\Usage: hanu probe [options]
    \\
    \\Send one authenticated request per selected transport. With auto, Responses
    \\checks WS and SSE; Chat Completions and Messages check SSE only. No retries.
    \\No key: SKIP (exit 77); any failed check: exit 1.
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

const task_help =
    \\Usage: hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'
    \\       hanu task ls [--cursor N]
    \\       hanu task cancel ID
    \\
    \\Stage a background task for the interactive Advisor. Works only inside the
    \\Advisor's bash tool. watch prints the task ID (timeout 1..86400 s).
    \\watch and cancel take effect after a normal zero exit and batch publication.
    \\ls costs no operations. It prints JSON with running and occupied counts,
    \\remaining_ops and up to 100 slots and notices combined. Pass next_cursor
    \\to --cursor until it is null to see all IDs and omitted notices.
    \\
    \\Examples
    \\  hanu task watch --timeout-s 60 -- 'make test'
    \\  hanu task cancel ID
    \\
;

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
    const cli = try testParse(a, &.{ "hanu", "--max-turns", "1", "--max-cost", "0.000001", "--timeout", "2s", "--json-events", "--hard-limits" }, true);
    const l = try config.runLimits(&env, cli.limits);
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
    try t.expectError(error.MissingOptionValue, testParse(a, &.{ "hanu", "--resume", "sid", "--resume-project" }, true));
    try t.expectError(error.DuplicateOption, testParse(a, &.{ "hanu", "--resume-project", "a", "--resume-project", "b" }, true));
    try t.expectError(error.UnknownOption, testParse(a, &.{ "hanu", "session", "list", "--resume-project", "a" }, false));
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
    for (option_list) |entry| {
        const flag, const opt = entry;
        const value: ?Text = switch (opt) {
            .boolean => null,
            .model => "gpt-6.2-sol",
            .effort => "high",
            .base_url => "http://gw/v1",
            .key_env => "WORK_KEY",
            .headers => "{}",
            .value => if (eq(u8, flag, "--transport")) "ws" else if (eq(u8, flag, "--theme")) "light" else "30",
            .literal,
            .once,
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
            .c_short,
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
        try t.expect(std.mem.indexOf(u8, help(.{ .object = spec(c).object }), spec(c).brief) != null);
        // Pages fit an 80-column terminal.
        var lines = std.mem.splitScalar(u8, page, '\n');
        while (lines.next()) |line| try t.expect(output.width(line) <= 80);
    }
    try t.expect(std.mem.indexOf(u8, help(.{ .command = .session_export }), "usage_by_model") != null);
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
        flags: []const Text = &.{},
    };
    const cases = [_]Want{
        .{ .argv = &.{"hanu"}, .tty = true, .action = .run },
        .{ .argv = &.{ "hanu", "fix it" }, .tty = true, .action = .run, .prompt = "fix it" },
        .{ .argv = &.{ "hanu", "--", "session" }, .tty = true, .action = .run, .prompt = "session" },
        .{ .argv = &.{ "hanu", "advisor" }, .tty = true, .action = .run, .role = .advisor },
        .{ .argv = &.{ "hanu", "-p", "explain" }, .action = .run, .prompt = "explain", .once = true },
        .{ .argv = &.{ "hanu", "-p", "list", "--json-events" }, .action = .run, .prompt = "list", .once = true, .json = true },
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
    try t.expectEqualStrings(top_help, (try testStart(a, &.{ "hanu", "--resume", "-h" }, false)).out);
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
    for ([_]Text{ "HANU_STORE", "HANU_WS_SOFT_TTL_S", "HANU_WS_IDLE_TTL_S", "HANU_EXTRA_HEADERS", "User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env, worker_api_key_env" }) |want|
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
