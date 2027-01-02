//! Parse the command prefix, then consume each option and its operands once.
const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const output = @import("output.zig");
const version = @import("features").version;
const Text = []const u8;
const Writer = std.Io.Writer;
const eq = std.mem.eql;
const cli = @import("cli.zig");
const help = @import("help.zig").help;
const Args = cli.Args;
const Topic = cli.Topic;
const Object = cli.Object;
const Verb = cli.Verb;
const Command = cli.Command;
const Option = cli.Option;
const spec = cli.spec;

/// Removed spellings and the command that replaced each one.
const removed = [_]struct { Text, Text }{
    .{ "log", "hanu session log" },
    .{ "models", "hanu model list" },
    .{ "skills", "hanu skill list" },
};

/// Names and aliases in src/tui/slash.zig that `runtime.control` does not run.
pub const terminal_commands = [_]Text{
    "/new",       "/reset",  "/undo",      "/checkpoint", "/resume", "/sessions", "/continue",  "/rename",     "/stop",    "/model",    "/models",
    "/provider",  "/effort", "/reasoning", "/thinking",   "/theme",  "/colors",   "/tui",       "/fullscreen", "/context", "/ctx",      "/compact",
    "/summarize", "/usage",  "/stats",     "/cost",       "/logs",   "/copy",     "/clipboard", "/status",     "/config",  "/settings", "/preferences",
    "/pager",     "/open",   "/image",     "/tasks",      "/jobs",   "/help",     "/commands",  "/keys",       "/skill",   "/skills",   "/exit",
    "/quit",      "/fb",     "/feedback",  "/export",
};

const Usage = error{
    TuiOnly,
    UnknownSlashCommand,
    UnknownOption,
    UnknownCommand,
    UnknownAction,
    MissingAction,
    MissingArgument,
    UnknownColumn,
    UnknownKey,
    UserOnlyKey,
    InvalidFormat,
    InvalidOptionValue,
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
    ImageNeedsPrompt,
    InvalidSession,
    InvalidConfig,
    InvalidMcpArguments,
    MissingTaskCommand,
    UnknownTaskCommand,
    InvalidTaskRequest,
    MissingTimeout,
    InvalidRunPurpose,
    InvalidRating,
    InvalidKind,
    InvalidAcceptance,
    InvalidResolutionStatus,
    InvalidFeedbackId,
    NoteTooLarge,
    InvalidNote,
};

/// Where parsing stood when it failed; parse fills it before it returns an error.
pub const Diag = struct {
    topic: Topic = .top,
    json: bool = false,
    arg: Text = "",
    other: Text = "",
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
            if (diag.json) try @import("headless").writeStartError(out, usage);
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
    var state: State = .{ .arena = a, .tty = tty, .diag = diag };
    const args = &state.args;
    var rest = argv[1..];
    var failure: ?Usage = null;
    // -C precedes even help. A bad operand still allows JSON error reporting.
    const first = if (rest.len != 0) cli.lookup(rest[0], .top) else null;
    if (first != null and first.?.kind == .cwd) {
        diag.arg = rest[0];
        rest = rest[1..];
        if (rest.len == 0) return error.MissingOptionValue;
        if (std.mem.startsWith(u8, rest[0], "-")) failure = error.MissingOptionValue;
        if (!cli.reserved(rest[0], false)) {
            args.cwd = rest[0];
            rest = rest[1..];
        }
    }
    const invalid_cwd = failure != null;
    if (rest.len == 0 and !tty and failure == null) return .{ .action = .help };
    const word = if (rest.len == 0) "" else rest[0];
    if (std.meta.stringToEnum(Verb, word)) |verb| {
        if (invalid_cwd and verb != .agent and verb != .advisor) return failure.?;
        if (!invalid_cwd) diag.topic = .{ .verb = verb };
        rest = rest[1..];
        switch (verb) {
            .help => {
                diag.topic = .top;
                return helpTopic(rest, diag);
            },
            .task => {
                args.action = .task;
                args.flags = rest;
            },
            .setup => args.action = .setup,
            .probe => args.action = .probe,
            .status => args.action = .status,
            .agent => args.role = .agent,
            .advisor => args.role = .advisor,
        }
    } else if (std.meta.stringToEnum(Object, word)) |object| {
        if (failure) |e| return e;
        args.action = .object;
        diag.topic = .{ .object = object };
        rest = rest[1..];
        const action = if (rest.len == 0) "" else rest[0];
        if (cli.commandOf(object, rest)) |match| {
            const c, const count = match;
            args.command = c;
            diag.topic = .{ .command = c };
            rest = rest[count..];
        } else if (object == .usage) {
            diag.arg = "--agents";
            failure = error.MissingArgument;
        } else if (action.len == 0 or action[0] == '-') {
            failure = error.MissingAction;
        } else {
            diag.arg = action;
            failure = error.UnknownAction;
        }
    } else if (failure == null and word.len != 0 and word[0] != '-' and (!tty or removedForm(word) != null)) {
        diag.arg = word;
        failure = error.UnknownCommand;
        rest = rest[1..];
    }

    // Freeze the first usage error but keep scanning: help/version preempt it,
    // and even a later --json-events determines the startup error protocol.
    const object = args.action == .object;
    const task = args.action == .task;
    var literal = false;
    while (rest.len != 0) {
        const arg = rest[0];
        rest = rest[1..];
        if (failure == null) diag.arg = arg;
        if (literal or !std.mem.startsWith(u8, arg, "-") or (object and arg.len == 1)) {
            if (!task and failure == null) state.positional(arg) catch |err| {
                failure = err;
            };
            continue;
        }
        const r = cli.lookup(arg, diag.topic) orelse {
            if (!task and failure == null) failure = error.UnknownOption;
            continue;
        };
        if (r.kind == .literal) literal = true;
        const allowed = r.allows(diag.topic);
        if (!allowed) {
            if (!task and failure == null) failure = if (r.kind == .cwd) error.MisplacedOption else error.UnknownOption;
        } else switch (r.kind) {
            .literal => if (object or task) continue,
            .help, .version => if (!invalid_cwd) return .{ .action = if (r.kind == .help) .help else .version, .topic = diag.topic },
            .events => diag.json = true,
            else => {},
        }
        const value = if (rest.len != 0 and r.takes(rest[0], allowed)) rest[0] else null;
        if (value != null) rest = rest[1..];
        if (failure != null or task) continue;
        state.apply(r, arg, value, rest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| failure = e,
        };
    }
    if (failure) |e| return e;
    if (task) try checkTask(a, args.flags, diag) else {
        args.carry = state.flags.items;
        args.flags = try choose(a, args.carry, args.resume_choice);
        args.columns = state.columns.items;
        args.images = state.images.items;
        args.refs = state.refs.items;
        args.contrary = state.contrary.items;
        args.project_refs = state.project_refs.items;
        if (args.command) |c| try state.checkObject(c) else try state.checkRun();
    }
    return args.*;
}

/// These options with `choice` typed in place of their own `--model` and `--effort`.
pub fn choose(a: std.mem.Allocator, flags: []const Text, choice: config.Choice) ![]const Text {
    if (choice.model == null and choice.effort == null) return flags;
    var out: std.ArrayList(Text) = .empty;
    var i: usize = 0;
    while (i < flags.len) {
        const r = cli.lookup(flags[i], .top).?;
        const end = i + @as(usize, if (r.operand == .none) 1 else 2);
        const replaced = switch (r.kind) {
            .model => choice.model != null,
            .effort => choice.effort != null,
            else => false,
        };
        if (!replaced) try out.appendSlice(a, flags[i..end]);
        i = end;
    }
    if (choice.model) |v| try out.appendSlice(a, &.{ "--model", v });
    if (choice.effort) |v| try out.appendSlice(a, &.{ "--effort", v });
    return out.items;
}

const State = struct {
    arena: std.mem.Allocator,
    tty: bool,
    diag: *Diag,
    args: Args = .{},
    flags: std.ArrayList(Text) = .empty,
    columns: std.ArrayList(Text) = .empty,
    images: std.ArrayList(Text) = .empty,
    refs: std.ArrayList(Text) = .empty,
    contrary: std.ArrayList(Text) = .empty,
    project_refs: std.ArrayList(Text) = .empty,
    spelled: std.EnumArray(Option, ?Text) = .initFill(null),
    n: usize = 0,

    fn positional(st: *State, arg: Text) Usage!void {
        if (st.args.command) |c| {
            if (st.n == spec(c).args.len) return error.UnexpectedArgument;
            st.args.targets[st.n] = arg;
            st.n += 1;
        } else {
            if (!st.tty or st.args.action != .run) return error.UnexpectedArgument;
            if (st.args.prompt != null) return error.DuplicateOption;
            st.args.prompt = arg;
        }
    }

    fn apply(st: *State, r: cli.Rule, arg: Text, value: ?Text, rest: []const Text) (Usage || std.mem.Allocator.Error)!void {
        const args = &st.args;
        const diag = st.diag;
        const opt = r.kind;
        if (!r.repeatable(args.command) and st.spelled.get(opt) != null) return error.DuplicateOption;
        st.spelled.set(opt, arg);
        if (opt == .resume_id and value == null) {
            if (!st.tty) return error.ResumeNeedsId;
            args.pick = true;
            return;
        }
        const v = value orelse if (r.operand == .none) "" else return error.MissingOptionValue;
        if (opt == .handoff and v.len == 0) return error.MissingOptionValue;
        switch (r.operand) {
            .unsigned => _ = std.fmt.parseUnsigned(u64, v, 10) catch return error.InvalidOptionValue,
            .budget => _ = config.models.SoftBudget.parse(v) catch return error.InvalidOptionValue,
            else => {},
        }
        // Turn and cost errors identify the option; other value errors quote the operand.
        if (value != null and opt != .once and opt != .literal and opt != .max_turns and opt != .max_cost) diag.arg = v;
        switch (opt) {
            .cwd, .help, .version, .task_value => unreachable,
            .events => args.json = true,
            .hard_limits => args.limits.hard = true,
            .fork => args.fork = true,
            .cont => args.cont = true,
            .no_handoff => args.handoff = false,
            .handoff_note, .no_handoff_note, .boolean => try st.flags.append(st.arena, arg),
            .resume_project => args.resume_project = v,
            .resume_choice => args.resume_choice = std.json.parseFromSliceLeaky(config.Choice, st.arena, v, .{}) catch return error.InvalidOptionValue,
            .max_turns => args.limits.max_turns = try config.maxTurns(v),
            .max_cost => args.limits.max_cost_microusd = try config.maxCost(v),
            .timeout, .heartbeat => {
                const ms = try config.timeoutMs(v);
                if (opt == .timeout) args.limits.timeout_ms = ms else {
                    if (ms > 3600000) return error.InvalidDuration;
                    args.heartbeat_ms = ms;
                }
            },
            .handoff => args.handoff_dir = v,
            .image => try st.images.append(st.arena, v),
            .literal, .once => {
                if (opt == .literal and (!st.tty or rest.len != 0)) {
                    if (st.tty) diag.arg = rest[0];
                    return error.UnexpectedArgument;
                }
                if (args.prompt != null) return error.DuplicateOption;
                args.prompt = v;
                args.print_once = opt == .once;
            },
            .resume_id => args.session = if (runtime.inventory.validId(v)) v else try sessionName(v),
            .session_id => args.new_id = try sessionId(v),
            .name => args.name = try sessionName(v),
            .offline, .refresh => {
                if (opt == .offline) args.query.offline = true else args.query.refresh = true;
                if (args.query.offline and args.query.refresh) {
                    diag.arg = st.spelled.get(.offline).?;
                    diag.other = st.spelled.get(.refresh).?;
                    return error.ConflictingOptions;
                }
            },
            .project => args.project = true,
            .memory => args.memory = true,
            .global => args.global = true,
            .role => args.role = std.meta.stringToEnum(runtime.Role, v) orelse return error.InvalidOptionValue,
            .receipt => args.receipt = v,
            .base_rev => args.base_rev = std.fmt.parseUnsigned(u64, v, 10) catch return error.InvalidOptionValue,
            .id => {
                if (!runtime.feedback.uf.validId(v)) return error.InvalidOptionValue;
                args.memory_id = v;
            },
            .family => args.family = v,
            .hypothesis => args.hypothesis = v,
            .rationale => args.rationale = v,
            .scope => {
                args.global = eq(u8, v, "global");
                if (!args.global and !eq(u8, v, "project")) return error.InvalidOptionValue;
            },
            .samples => {
                args.samples = std.fmt.parseUnsigned(u64, v, 10) catch return error.InvalidOptionValue;
                if (args.samples == 0) return error.InvalidOptionValue;
            },
            .support => try st.refs.append(st.arena, v),
            .contrary => try st.contrary.append(st.arena, v),
            .project_ref => try st.project_refs.append(st.arena, v),
            .format => {
                const f = std.meta.stringToEnum(cli.Format, v) orelse return error.InvalidFormat;
                if (std.mem.findScalar(cli.Format, spec(args.command.?).formats, f) == null) return error.InvalidFormat;
                args.format = f;
            },
            .column => {
                for (spec(args.command.?).columns) |name| {
                    if (eq(u8, name, v)) break;
                } else return error.UnknownColumn;
                try st.columns.append(st.arena, v);
            },
            .older => args.older_s = try config.duration(v),
            .run_purpose => args.run_purpose = try config.parseRunPurpose(v),
            .prompt_overlay => args.prompt_overlay = v,
            .node => args.fb_node = std.fmt.parseUnsigned(u64, v, 10) catch return error.InvalidOptionValue,
            .rating => args.fb_rating = std.meta.stringToEnum(runtime.feedback.uf.Rating, v) orelse return error.InvalidRating,
            .kind => args.fb_kind = std.meta.stringToEnum(runtime.feedback.uf.Kind, v) orelse return error.InvalidKind,
            .acceptance => args.fb_acceptance = std.meta.stringToEnum(runtime.feedback.uf.Acceptance, v) orelse return error.InvalidAcceptance,
            .status => args.fb_status = std.meta.stringToEnum(runtime.feedback.uf.ResolutionStatus, v) orelse return error.InvalidResolutionStatus,
            .proposal => {
                if (!runtime.feedback.uf.validId(v)) return error.InvalidFeedbackId;
                args.fb_proposal = v;
            },
            .note, .ref => {
                runtime.feedback.uf.validateNote(v) catch |err| {
                    diag.arg = arg;
                    return switch (err) {
                        error.NoteTooLarge => error.NoteTooLarge,
                        error.InvalidNote => error.InvalidNote,
                    };
                };
                if (opt == .note) args.fb_note = v else args.fb_ref = v;
            },
            .all => args.all = true,
            .since => args.since_s = try config.duration(v),
            .open => args.open_only = true,
            .include_implicit => args.include_implicit = true,
            .model => {
                if (!config.models.validId(v)) return error.InvalidConfig;
                if (args.command == .feedback_mine) {
                    args.fb_model = v;
                } else {
                    try st.flags.appendSlice(st.arena, &.{ arg, v });
                }
            },
            .effort, .base_url, .key_env, .headers, .value, .rsi_mode => {
                if (opt == .rsi_mode) _ = config.parseRsiMode(v) catch {
                    diag.arg = arg;
                    return error.InvalidOptionValue;
                };
                try st.flags.appendSlice(st.arena, &.{ arg, v });
            },
        }
    }

    fn checkRun(st: *State) Usage!void {
        const args = &st.args;
        const diag = st.diag;
        if (!args.print_once and !args.json) {
            for ([_]Option{ .max_turns, .max_cost, .timeout, .hard_limits, .heartbeat, .handoff, .no_handoff, .handoff_note, .no_handoff_note }) |opt| if (st.spelled.get(opt) != null) {
                diag.arg = st.spelled.get(opt).?;
                return error.UnexpectedArgument;
            };
        }
        if (args.fork and !args.cont and args.session == null) return error.ForkNeedsSource;
        const conflicts = [_][2]Option{ .{ .cont, .resume_id }, .{ .name, .resume_id }, .{ .session_id, .resume_id }, .{ .name, .cont }, .{ .session_id, .cont }, .{ .hard_limits, .handoff_note } };
        for (conflicts) |pair| if (st.spelled.get(pair[0]) != null and st.spelled.get(pair[1]) != null) {
            if (args.fork and (pair[0] == .name or pair[0] == .session_id)) continue;
            diag.arg = st.spelled.get(pair[0]).?;
            diag.other = st.spelled.get(pair[1]).?;
            return error.ConflictingOptions;
        };
        if (args.images.len != 0 and (!args.print_once or runtime.isBlank(args.prompt.?))) return error.ImageNeedsPrompt;
        if (args.prompt) |prompt| if (args.print_once or args.json) {
            if (runtime.isBlank(prompt)) return error.MissingPrompt;
            try checkSlash(prompt, diag);
        };
        if (args.pick and (args.prompt != null or args.json)) return error.ResumeNeedsId;
        // Only a relaunch passes them, always with --resume: anywhere else they are unknown.
        for ([_]Option{ .resume_project, .resume_choice }) |opt| if (st.spelled.get(opt) != null and args.session == null) {
            diag.arg = st.spelled.get(opt).?;
            return error.UnknownOption;
        };
        if (args.action == .run and args.session == null and !args.cont and args.prompt == null and !st.tty and !args.json) return error.MissingPrompt;
    }

    fn checkObject(st: *State, c: Command) (Usage || std.mem.Allocator.Error)!void {
        const s = spec(c);
        const args = &st.args;
        const diag = st.diag;
        const n = st.n;
        const a = st.arena;
        if (n < s.args.len and c != .usage_agents) {
            diag.arg = s.args[n];
            return error.MissingArgument;
        }
        if (s.older and st.spelled.get(.older) == null) {
            diag.arg = "--older DURATION";
            return error.MissingArgument;
        }
        if (args.project and args.global) {
            diag.arg = "--project";
            diag.other = "--global";
            return error.ConflictingOptions;
        }
        if (args.memory) for ([_]Option{ .refresh, .column, .base_url, .key_env, .headers }) |opt| {
            if (st.spelled.get(opt)) |spelling| {
                diag.arg = "--memory";
                diag.other = spelling;
                return error.ConflictingOptions;
            }
        };
        diag.arg = args.targets[0];
        if (cli.path(c).object == .model and c != .model_list and !config.models.validId(diag.arg)) return error.InvalidConfig;
        switch (c) {
            .session_show, .session_log, .session_rm, .session_export => _ = try sessionId(args.targets[0]),
            .usage_agents => if (n != 0) {
                _ = try sessionId(args.targets[0]);
            },
            .model_show => args.query.id = args.targets[0],
            .model_memory_add, .model_memory_obsolete => {
                const required = [_]struct { Option, Text }{
                    .{ .id, "--id ID" },
                    .{ .family, "--family FAMILY" },
                    .{ .hypothesis, "--hypothesis TEXT" },
                    .{ .rationale, "--rationale TEXT" },
                };
                for (required[0..if (c == .model_memory_add) required.len else 1]) |field| {
                    if (st.spelled.get(field[0]) != null) continue;
                    diag.arg = field[1];
                    return error.MissingArgument;
                }
            },
            .model_prompt_diff, .model_prompt_revert => {
                for (args.targets[1..n], 0..) |raw, i| {
                    diag.arg = raw;
                    args.revisions[i] = std.fmt.parseUnsigned(u64, raw, 10) catch return error.InvalidOptionValue;
                    if (c == .model_prompt_revert and args.revisions[i] == 0) return error.InvalidOptionValue;
                }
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
                const k = config.schema.findKey(args.targets[0]) orelse return error.UnknownKey;
                if (args.project and k.user_only) return error.UserOnlyKey;
            },
            .feedback_add => {
                _ = try sessionId(args.targets[0]);
                if (args.fb_rating == null) {
                    diag.arg = "--rating up|down|note";
                    return error.MissingArgument;
                }
            },
            .feedback_list, .feedback_export, .feedback_mine => if (args.project and args.all) {
                diag.arg = st.spelled.get(.project).?;
                diag.other = st.spelled.get(.all).?;
                return error.ConflictingOptions;
            },
            .feedback_show => if (!runtime.feedback.uf.validId(args.targets[0])) return error.InvalidFeedbackId,
            .feedback_resolve => {
                if (!runtime.feedback.uf.validId(args.targets[0])) return error.InvalidFeedbackId;
                if (args.fb_status == null) {
                    diag.arg = "--status STATUS";
                    return error.MissingArgument;
                }
            },
            else => {},
        }
    }
};

/// Refuse a prompt whose first word is a terminal command, or whose only word
/// is an unknown command.
fn checkSlash(prompt: Text, diag: *Diag) Usage!void {
    var words = std.mem.tokenizeAny(u8, prompt, &std.ascii.whitespace);
    const word = words.next() orelse return;
    const name = std.mem.cutPrefix(u8, word, "/") orelse return;
    diag.arg = word;
    for (terminal_commands) |c| if (eq(u8, c, word)) return error.TuiOnly;
    if (words.next() != null or name.len == 0) return;
    const control = runtime.control(word) catch |err| return if (err == error.TuiOnly) error.TuiOnly;
    if (control != null) return;
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return;
    return error.UnknownSlashCommand;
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
    if (rest.len == 1 or (object == .model and rest.len == 2 and (eq(u8, rest[1], "memory") or eq(u8, rest[1], "prompt"))))
        return .{ .action = .help, .topic = .{ .object = object } };
    diag.topic = .{ .object = object };
    diag.arg = rest[1];
    const c, const count = cli.commandOf(object, rest[1..]) orelse return error.UnknownAction;
    if (rest.len > 1 + count) {
        diag.topic = .{ .command = c };
        diag.arg = rest[1 + count];
        return error.UnexpectedArgument;
    }
    return .{ .action = .help, .topic = .{ .command = c } };
}

fn report(w: *Writer, e: Usage, d: Diag) Writer.Error!void {
    var near: ?Text = null;
    var columns: []const Text = &.{};
    switch (e) {
        error.UnknownOption => if (cli.reserved(d.arg, true)) {
            try w.print("error: option '{f}' does not apply to '", .{output.safe(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("'\n");
        } else {
            try w.print("error: unknown option '{f}'\n", .{output.safe(d.arg)});
            for (cli.option_list) |entry| {
                const r = cli.lookup(entry[0], d.topic).?;
                if (r.kind == .literal or !cli.reserved(entry[0], true) or !r.allows(d.topic)) continue;
                near = closer(d.arg, entry[0], near);
            }
        },
        error.TuiOnly => try w.print("error: '{f}' works only in the terminal interface; to send it as a prompt, put a word before it\n", .{output.safe(d.arg)}),
        error.UnknownSlashCommand => try w.print("error: unknown command '{f}'; to send it as a prompt, put a word before it\n", .{output.safe(d.arg)}),
        error.UnknownCommand => {
            try w.print("error: unknown command '{f}'\n", .{output.safe(d.arg)});
            near = removedForm(d.arg);
            if (near == null) {
                for (std.meta.tags(Verb)) |v| near = closer(d.arg, @tagName(v), near);
                for (std.meta.tags(Object)) |o| near = closer(d.arg, @tagName(o), near);
            }
            if (near == null) try w.writeAll("To send a prompt without a terminal, use -p PROMPT.\n");
        },
        error.UnknownAction => {
            const o = d.topic.object;
            try w.print("error: unknown action '{f}' for 'hanu {t}'\n", .{ output.safe(d.arg), o });
            for (std.meta.tags(Command)) |c| if (cli.path(c).object == o) {
                near = closer(d.arg, cli.path(c).action, near);
            };
        },
        error.MissingAction => {
            const o = d.topic.object;
            try w.print("error: missing action for 'hanu {t}':", .{o});
            for (std.meta.tags(Command)) |c| if (cli.path(c).object == o) try w.print(" {s}", .{cli.path(c).action});
            try w.writeByte('\n');
        },
        error.MissingArgument => {
            try w.writeAll("error: '");
            try commandName(w, d.topic);
            try w.print("' needs {s}\n", .{d.arg});
        },
        error.UnknownColumn => {
            try w.print("error: unknown column '{f}' for '", .{output.safe(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("'\n");
            columns = spec(d.topic.command).columns;
            for (columns) |c| near = closer(d.arg, c, near);
        },
        error.UnknownKey => {
            try w.print("error: unknown config key '{f}'\n", .{output.safe(d.arg)});
            for (config.keys) |k| near = closer(d.arg, k.name, near);
        },
        error.UserOnlyKey => try w.print("error: '{s}' is a user-only key; .hanu/config.json cannot set it\n", .{d.arg}),
        error.InvalidOptionValue => try w.print("error: invalid value for '{f}'\n", .{output.safe(d.arg)}),
        error.InvalidFormat => {
            try w.print("error: invalid format '{f}' for '", .{output.safe(d.arg)});
            try commandName(w, d.topic);
            try w.writeAll("': use");
            const formats = spec(d.topic.command).formats;
            for (formats, 0..) |f, i| try w.print("{s}{t}", .{ if (i == 0) " " else " or ", f });
            try w.writeByte('\n');
        },
        error.InvalidDuration => try w.print("error: invalid duration '{f}': use a whole number followed by s, m, h, d or w, like 30d\n", .{output.safe(d.arg)}),
        error.InvalidName => try w.print("error: invalid session name '{f}': use " ++ runtime.inventory.name_rule ++ "\n", .{output.safe(d.arg)}),
        error.MisplacedOption => try w.print("error: '{s}' must come first, as in 'hanu -C DIR session list'\n", .{d.arg}),
        error.ForkNeedsSource => try w.writeAll("error: '--fork' requires --resume SID or -c\n"),
        error.ResumeNeedsId => try w.writeAll("error: '--resume' needs a session ID or name; 'hanu session list' shows the sessions here\n"),
        error.MissingOptionValue => try w.print("error: option '{f}' needs a value\n", .{output.safe(d.arg)}),
        error.DuplicateOption => if (eq(u8, d.arg, "-p") or eq(u8, d.arg, "--") or !std.mem.startsWith(u8, d.arg, "-"))
            try w.writeAll("error: only one prompt is allowed\n")
        else
            try w.print("error: option '{f}' is given more than once\n", .{output.safe(d.arg)}),
        error.ConflictingOptions => try w.print("error: '{s}' and '{s}' cannot be combined\n", .{ d.arg, d.other }),
        error.UnexpectedArgument => try w.print("error: unexpected argument '{f}'\n", .{output.safe(d.arg)}),
        error.ImageNeedsPrompt => try w.writeAll("error: --image requires -p PROMPT\n"),
        error.MissingPrompt => try w.writeAll("error: no prompt: use -p PROMPT, --json-events or --resume SESSION\n"),
        error.InvalidSession => try w.print("error: invalid session id '{f}'; 'hanu session list' shows IDs and names\n", .{output.safe(d.arg)}),
        error.InvalidMcpArguments => try w.writeAll("error: expected one JSON object of at most 64 KiB\n"),
        error.InvalidConfig => if (eq(u8, d.arg, "--max-turns") or eq(u8, d.arg, "--max-cost"))
            try w.print("error: invalid value for '{s}'\n", .{d.arg})
        else
            try w.print("error: invalid model id '{f}'\n", .{output.safe(d.arg)}),
        error.MissingTaskCommand => try w.writeAll("error: missing task command: watch, ls or cancel\n"),
        error.UnknownTaskCommand => {
            try w.print("error: unknown task command '{f}'\n", .{output.safe(d.arg)});
            for (task_commands) |c| near = closer(d.arg, c, near);
        },
        error.MissingTimeout => try w.writeAll("error: watch needs --timeout-s N (estimate the run time; 1..86400)\n"),
        error.InvalidTaskRequest => try w.print("error: invalid arguments for 'hanu task {s}'\n", .{d.arg}),
        error.InvalidRunPurpose => try w.print("error: invalid run purpose '{f}': use normal, eval or rsi\n", .{output.safe(d.arg)}),
        error.InvalidRating => try w.print("error: invalid rating '{f}': use up, down or note\n", .{output.safe(d.arg)}),
        error.InvalidKind => try w.print("error: invalid kind '{f}': use unknown, model, prompt, plugin, project, hanu_bug or other\n", .{output.safe(d.arg)}),
        error.InvalidAcceptance => try w.print("error: invalid acceptance '{f}': use accepted or rejected\n", .{output.safe(d.arg)}),
        error.InvalidResolutionStatus => try w.print("error: invalid status '{f}': use triaged, promoted, rejected, reverted or wontfix\n", .{output.safe(d.arg)}),
        error.InvalidFeedbackId => try w.print("error: invalid id '{f}'\n", .{output.safe(d.arg)}),
        error.NoteTooLarge => try w.print("error: '{s}' exceeds 1024 bytes\n", .{d.arg}),
        error.InvalidNote => try w.print("error: invalid value for '{s}': must be valid UTF-8 without NUL bytes\n", .{d.arg}),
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
        .command => |c| try w.print(" {t} {s}", .{ cli.path(c).object, cli.path(c).action }),
    }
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
