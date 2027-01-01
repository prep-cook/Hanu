//! Command grammar shared by argument parsing, diagnostics and help.
const std = @import("std");
const config = @import("config");
const runtime = @import("hanu_runtime");
const output = @import("output.zig");
const Role = runtime.Role;
const version = @import("features").version;
pub const user_agent = "hanu/" ++ version;

const Text = []const u8;
const eq = std.mem.eql;
pub const Format = output.Format;

/// Bare verbs. Everything else that manages state is an object with actions.
pub const Verb = enum { agent, advisor, task, setup, probe, status, help };
pub const Object = enum { session, model, skill, mcp, config, usage, feedback };
pub const Command = std.meta.FieldEnum(@TypeOf(commands));
pub const Action = enum { run, task, setup, probe, status, object, help, version };

pub const session_columns = [_]Text{ "id", "name", "last_activity", "role", "model", "first_message", "status", "launch_path", "head", "branch", "git_branch", "turns", "complete" };
const session_show_columns = session_columns ++ [_]Text{ "git_worktree", "git_common_dir", "forked_from", "running" };
pub const model_columns = [_]Text{ "id", "availability", "api", "profile", "window", "budget", "price", "efforts", "default", "owner", "family", "aa", "conflict", "ambiguous", "max_input_tokens", "max_tokens", "notes" };
const model_defaults = [_]Text{ "id", "availability", "api", "profile", "window", "max_input_tokens", "efforts", "default", "aa" };
pub const skill_columns = [_]Text{ "name", "description", "path" };
pub const config_columns = [_]Text{ "key", "value", "source" };
pub const feedback_add_columns = [_]Text{ "id", "saved", "binding", "target", "rating", "kind", "acceptance", "note" };
pub const feedback_list_columns = [_]Text{ "id", "created", "rating", "kind", "source", "acceptance", "binding", "status", "open", "project", "session_id", "target", "model", "route_key", "run_purpose", "note" };
const feedback_list_fields = [_]Text{ "created", "rating", "kind", "binding", "open", "target", "note" };
const feedback_list_defaults = [_]Text{"id"} ++ feedback_list_fields;
const feedback_list_all_defaults = [_]Text{ "id", "project" } ++ feedback_list_fields;
pub const feedback_show_columns = [_]Text{ "id", "project", "created", "source", "rating", "kind", "acceptance", "note", "binding", "status", "open", "target", "observed", "latest_bind", "model", "route_key", "served_model", "system_fingerprint", "effective_prompt_hash", "profile_hash", "run_purpose", "effort", "mixed_models", "route", "resolutions" };
pub const feedback_resolve_columns = [_]Text{ "id", "fb_id", "project", "status", "open", "saved", "proposal_id", "ref", "note" };
pub const feedback_mine_columns = [_]Text{ "route_key", "model", "project_key", "effort", "run_purpose", "mixed_models", "episodes", "verified_pass", "verified_fail", "verified_unknown", "accepted", "rejected", "acceptance_mixed", "fb_up", "fb_down", "low_friction", "timed_out", "interrupted", "incomplete", "steers", "off_lineage", "cost_microusd", "missing_cost", "drift_hint" };
const feedback_mine_fields = [_]Text{ "effort", "run_purpose", "episodes", "verified_pass", "verified_fail", "accepted", "rejected", "low_friction", "cost_microusd", "drift_hint" };
const feedback_mine_defaults = [_]Text{"model"} ++ feedback_mine_fields;
const feedback_mine_all_defaults = [_]Text{ "model", "project_key" } ++ feedback_mine_fields;
const table_json = [_]Format{ .table, .json };
const json_md = [_]Format{ .json, .md };
const jsonl_md = [_]Format{ .jsonl, .md };

const Spec = struct {
    args: []const Text = &.{},
    /// The first format is the default; empty means no -f.
    formats: []const Format = &.{},
    columns: []const Text = &.{},
    /// Table columns without -c; empty means all columns.
    defaults: []const Text = &.{},
    /// Override table defaults for --all, where rows can span projects.
    defaults_all: []const Text = &.{},
    older: bool = false,
    project: bool = false,
    prompt: bool = false,
    note: bool = false,
    /// --offline, --refresh and the gateway options.
    catalog: bool = false,
    brief: Text,
    summary: Text,
    example: Text,
};

fn modelSpec(group: enum { memory, prompt }, mode: enum { show, diff, edit }, action: Spec) Spec {
    var s = action;
    if (s.args.len == 0) s.args = &.{"MODEL"};
    if (mode != .edit) s.formats = &table_json;
    s.prompt = group == .prompt;
    s.project = s.prompt and mode != .show;
    s.note = s.prompt and mode == .edit;
    return s;
}

// Field names are OBJECT_ACTION, in help and suggestion order.
const commands = .{
    .session_list = Spec{
        .columns = &session_columns,
        .defaults = session_columns[0..6],
        .brief = "sessions of this directory, newest activity first",
        .summary = "List the sessions of this directory, newest activity first.",
        .example = "hanu session list -c id -c first_message",
    },
    .session_show = Spec{
        .args = &.{"SESSION"},
        .columns = &session_show_columns,
        .brief = "one session's details",
        .summary = "Show one session: name, role, model, launch path, Git branch and\nworktree, fork source, head, turns, and whether a running Hanu holds it.",
        .example = "hanu session show SESSION -f json",
    },
    .session_log = Spec{
        .args = &.{"SESSION"},
        .brief = "published history as JSONL (no credentials)",
        .summary = "Print a session's published history as JSONL. Reads no model or retry\nsettings and no credentials.",
        .example = "hanu session log SESSION",
    },
    .session_rm = Spec{
        .args = &.{"SESSION"},
        .brief = "delete a session that is not running",
        .summary = "Delete a session directory. A running session is never deleted.",
        .example = "hanu session rm SESSION",
    },
    .session_prune = Spec{
        .older = true,
        .brief = "delete sessions idle for DURATION",
        .summary = "Delete the sessions of this directory with no activity for DURATION.\nRunning sessions are skipped.",
        .example = "hanu session prune --older 30d",
    },
    .session_export = Spec{
        .args = &.{"SESSION"},
        .formats = &json_md,
        .brief = "commands, exit codes, usage and last answer",
        .summary = "Export a session without a model call: status, launch path, head, the\ncommands run with exit codes, usage and the last answer. In JSON,\nusage_by_model groups tokens and costs by model. A journal line that\nfails verification is marked incomplete, never skipped.",
        .example = "hanu session export SESSION -f md",
    },
    .model_list = Spec{
        .columns = &model_columns,
        .defaults = &model_defaults,
        .catalog = true,
        .brief = "gateway models with local metadata",
        .summary = "List gateway models with local metadata from ~/.config/hanu/models.json\nand .hanu/models.json. AA metrics are estimates, not capability claims.\nJSON keeps the versioned envelope; -c trims each model to those columns.",
        .example = "hanu model list --refresh -c id -c window",
    },
    .model_show = Spec{
        .args = &.{"ID"},
        .columns = &model_columns,
        .catalog = true,
        .brief = "one model with its AA benchmark variants",
        .summary = "Show one model with its field sources and AA benchmark variants.",
        .example = "hanu model show gpt-5.4 -f json",
    },
    .model_memory_show = modelSpec(.memory, .show, .{
        .brief = "local hypotheses and observations",
        .summary = "Inspect this route's assessments and last observation snapshot offline.",
        .example = "hanu model memory show MODEL -f json",
    }),
    .model_memory_add = modelSpec(.memory, .edit, .{
        .brief = "add or replace an assessment by ID",
        .summary = "Record advice, never prompt text. Global assessments need at least two\ndistinct supporting project keys.",
        .example = "hanu model memory add MODEL --id h1 --family tests \\\n      --hypothesis 'Run CI' --rationale 'Prior failure' --ref fb-1",
    }),
    .model_memory_obsolete = modelSpec(.memory, .edit, .{
        .brief = "retire an assessment by ID",
        .summary = "Mark an entry obsolete without deleting it.",
        .example = "hanu model memory obsolete MODEL --id h1",
    }),
    .model_memory_rebuild = modelSpec(.memory, .edit, .{
        .brief = "rebuild local observations",
        .summary = "Recompute observations from local sessions without editing assessments.",
        .example = "hanu model memory rebuild MODEL",
    }),
    .model_prompt_show = modelSpec(.prompt, .show, .{
        .brief = "effective binding and prompt rules",
        .summary = "Resolve project, then global, then base, without contacting a gateway.",
        .example = "hanu model prompt show MODEL --role advisor",
    }),
    .model_prompt_diff = modelSpec(.prompt, .diff, .{
        .args = &.{ "MODEL", "REV_A", "REV_B" },
        .brief = "compare rule revisions",
        .summary = "Compare revisions within one scope and role. Revision 0 means base.",
        .example = "hanu model prompt diff MODEL 0 1 --global",
    }),
    .model_prompt_promote = modelSpec(.prompt, .edit, .{
        .args = &.{ "MODEL", "FILE" },
        .brief = "activate a reviewed overlay",
        .summary = "Publish a compatible overlay and switch the binding if still current.",
        .example = "hanu model prompt promote MODEL rules.json --base-rev 0",
    }),
    .model_prompt_pin_base = modelSpec(.prompt, .edit, .{
        .brief = "pin the unmodified base prompt",
        .summary = "Bind base explicitly, blocking inheritance of a global profile.",
        .example = "hanu model prompt pin-base MODEL --project",
    }),
    .model_prompt_revert = modelSpec(.prompt, .edit, .{
        .args = &.{ "MODEL", "REV" },
        .brief = "restore a revision as a new revision",
        .summary = "Reactivate a prior revision in the selected scope without erasing history.",
        .example = "hanu model prompt revert MODEL 1",
    }),
    .skill_list = Spec{
        .columns = &skill_columns,
        .defaults = skill_columns[0..2],
        .brief = "the local skill index",
        .summary = "List the bounded, sorted local skill index (at most 64 entries) without\na model request.",
        .example = "hanu skill list -c name",
    },
    .skill_show = Spec{
        .args = &.{"NAME"},
        .columns = &skill_columns,
        .brief = "one skill and its SKILL.md path",
        .summary = "Show one indexed skill and the path of its SKILL.md.",
        .example = "hanu skill show NAME",
    },
    .mcp_ls = Spec{
        .columns = &.{ "server", "tool", "status" },
        .brief = "list live tools by server",
        .summary = "Start each configured server and list its tools. Unavailable servers\nget a row with no tool and make the command exit 1.",
        .example = "hanu mcp ls -f json",
    },
    .mcp_show = Spec{
        .args = &.{ "SERVER", "TOOL" },
        .columns = &.{ "server", "tool", "description", "input_schema" },
        .brief = "show a description and input schema",
        .summary = "Fetch the live tool definition. Put -- before a tool starting with '-'.",
        .example = "hanu mcp show notes echo -c input_schema",
    },
    .mcp_call = Spec{
        .args = &.{ "SERVER", "TOOL", "JSON" },
        .columns = &.{ "server", "tool", "is_error", "content", "structured_content" },
        .brief = "call a tool with one JSON object",
        .summary = "Send one JSON object ({} for no arguments). Put -- before a tool starting\nwith '-'. Print text by default, even with -f table. Use -c for fields or\n-f json for typed content. A tool error prints the result and exits 1.",
        .example = "hanu mcp call notes echo '{\"text\":\"hello\"}'",
    },
    .config_show = Spec{
        .columns = &config_columns,
        .brief = "every value and the layer that set it",
        .summary = "Show the value a chat run would use for every key and the layer that\nset it: default, models.json, user, project, env or locale. Header values\nstay hidden.",
        .example = "hanu config show -c key -c source",
    },
    .config_get = Spec{
        .args = &.{"KEY"},
        .brief = "print one value",
        .summary = "Print the value a chat run would use for KEY.",
        .example = "hanu config get model",
    },
    .config_set = Spec{
        .args = &.{ "KEY", "VALUE" },
        .project = true,
        .brief = "write a value to the user or project config",
        .summary = "Write KEY to the user config, or with --project to .hanu/config.json.\nThe project file cannot take user-only keys: base_url, api_key_env,\nextra_headers, aa_api_key_env, worker_api_key_env, providers, store, tui,\nsymbols, notify, rsi.mode and mcp_servers.\nSetting mcp_servers replaces the entire map of stdio servers.",
        .example = "hanu config set theme dawn",
    },
    .usage_agents = Spec{
        .args = &.{"[SID]"},
        .columns = &.{ "run", "session_id", "state", "model", "effort", "turns", "input", "cached", "output", "cost", "children_cost", "updated" },
        .brief = "worker usage and totals",
        .summary = "List worker runs and totals. Costs are in micro-USD. Inside Hanu Bash,\nomit SID to read the current session's ledger.",
        .example = "hanu usage --agents SESSION -f json",
    },
    .feedback_add = Spec{
        .note = true,
        .args = &.{"SID"},
        .columns = &feedback_add_columns,
        .brief = "record explicit feedback on a session or node",
        .summary = "Record explicit feedback for a published session or node. Without --node,\ntargets the latest published user task in SID and fails if none exists.\n--acceptance applies only to task or session targets.",
        .example = "hanu feedback add SID --rating down --kind prompt --note 'lost rule'",
    },
    .feedback_list = Spec{
        .columns = &feedback_list_columns,
        .defaults = &feedback_list_defaults,
        .defaults_all = &feedback_list_all_defaults,
        .project = true,
        .brief = "list recorded feedback (newest first)",
        .summary = "List explicit feedback for this project, or all projects with --all.\nFolded resolutions set status and open; deleted targets show\nmissing_evidence.",
        .example = "hanu feedback list --open --since 7d -f json",
    },
    .feedback_show = Spec{
        .args = &.{"FB_ID"},
        .columns = &feedback_show_columns,
        .brief = "one feedback record with provenance and resolutions",
        .summary = "Show one feedback record by ID (searching this project, _global, then other\nprojects), including target provenance, binding state and resolutions.",
        .example = "hanu feedback show FB_ID -f json",
    },
    .feedback_resolve = Spec{
        .note = true,
        .args = &.{"FB_ID"},
        .columns = &feedback_resolve_columns,
        .brief = "append a resolution status to a feedback record",
        .summary = "Append a resolution record to FB_ID without editing earlier ratings.\ntriaged and reverted remain open; promoted, rejected and wontfix close it.",
        .example = "hanu feedback resolve FB_ID --status triaged --note 'investigating'",
    },
    .feedback_export = Spec{
        .formats = &jsonl_md,
        .project = true,
        .brief = "export redacted feedback as JSONL or Markdown",
        .summary = "Export explicit feedback (and implicit episodes with --include-implicit)\nwith keys from the environment, extra_headers and private_env redacted,\nexcluding blobs/ and credentials. Bounded to 200 segments and 1 MiB JSONL.",
        .example = "hanu feedback export --all --since 30d -f md",
    },
    .feedback_mine = Spec{
        .columns = &feedback_mine_columns,
        .defaults = &feedback_mine_defaults,
        .defaults_all = &feedback_mine_all_defaults,
        .project = true,
        .brief = "mine episodes, friction, cost and fingerprint drift",
        .summary = "Mine published sessions and feedback read-only into stratified outcomes,\nfriction, spend and fingerprint drift without locking live sessions.\nJSON prints the full MineReport; -c trims to selected stratum columns.",
        .example = "hanu feedback mine --all --since 30d -f json",
    },
};

pub fn spec(c: Command) Spec {
    var s = switch (c) {
        inline else => |known| @field(commands, @tagName(known)),
    };
    if (s.columns.len != 0) s.formats = &table_json;
    return s;
}

pub fn path(c: Command) struct { object: Object, action: Text } {
    @setEvalBranchQuota(10000);
    return switch (c) {
        inline else => |known| comptime blk: {
            const object, const action = std.mem.cutScalar(u8, @tagName(known), '_').?;
            const words = switch (known) {
                .usage_agents => "--agents",
                .model_prompt_pin_base => "prompt pin-base",
                else => if (std.mem.cutScalar(u8, action, '_')) |parts| parts[0] ++ " " ++ parts[1] else action,
            };
            break :blk .{ .object = std.meta.stringToEnum(Object, object).?, .action = words };
        },
    };
}

/// Return the action together with the number of words it consumes.
pub fn commandOf(o: Object, words: []const Text) ?struct { Command, usize } {
    if (words.len == 0) return null;
    for (std.meta.tags(Command)) |c| {
        const s = path(c);
        if (s.object != o) continue;
        if (std.mem.cutScalar(u8, s.action, ' ')) |parts| {
            if (words.len >= 2 and eq(u8, parts[0], words[0]) and eq(u8, parts[1], words[1])) return .{ c, 2 };
        } else if (eq(u8, s.action, words[0])) return .{ c, 1 };
    }
    return null;
}

pub fn supportsRsi(c: Command) bool {
    return switch (path(c).object) {
        .model => c != .model_show,
        .feedback => true,
        else => false,
    };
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
    /// Image files to send with `-p`.
    images: []const Text = &.{},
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
    query: config.catalog.Query = .{},
    /// Options for config, as spelled, with what `--resume-choice` replaces.
    flags: []const Text = &.{},
    /// The same without that choice: what a relaunch carries over.
    carry: []const Text = &.{},
    /// The project directory the relaunching process had; only a relaunch
    /// passes `--resume-project`.
    resume_project: ?Text = null,
    /// What /model or /effort chose before /tui reopened this session. It
    /// takes the place of `--model` and `--effort`, for this session only.
    resume_choice: config.Choice = .{},
    /// `--resume` without a session id: open the /resume picker at start.
    pick: bool = false,
    /// Per-run tag (`normal`, `eval`, or `rsi`); never saved in `config.json`.
    run_purpose: ?config.RunPurpose = null,
    /// Temporary prompt overlay JSON file; never saved in `config.json` or carried on relaunch.
    prompt_overlay: ?Text = null,
    /// Offline model inspection and manual edits.
    memory: bool = false,
    global: bool = false,
    base_rev: ?u64 = null,
    receipt: ?Text = null,
    revisions: [2]u64 = .{ 0, 0 },
    memory_id: ?Text = null,
    family: ?Text = null,
    hypothesis: ?Text = null,
    rationale: ?Text = null,
    samples: u64 = 1,
    refs: []const Text = &.{},
    contrary: []const Text = &.{},
    project_refs: []const Text = &.{},
    /// Feedback command options.
    fb_node: ?u64 = null,
    fb_rating: ?runtime.feedback.uf.Rating = null,
    fb_kind: runtime.feedback.uf.Kind = .unknown,
    /// Also used for manual binding revisions.
    fb_note: ?Text = null,
    fb_acceptance: ?runtime.feedback.uf.Acceptance = null,
    fb_status: ?runtime.feedback.uf.ResolutionStatus = null,
    fb_proposal: ?Text = null,
    fb_ref: ?Text = null,
    fb_model: ?Text = null,
    all: bool = false,
    since_s: ?u64 = null,
    open_only: bool = false,
    include_implicit: bool = false,
};

/// Added by a relaunch alone, so neither listed nor suggested.
pub const resume_project = "--resume-project";
pub const resume_choice = "--resume-choice";

pub const Option = enum {
    literal,
    once,
    image,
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
    resume_project,
    resume_choice,
    task_value,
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
    run_purpose,
    rsi_mode,
    prompt_overlay,
    memory,
    global,
    role,
    base_rev,
    receipt,
    id,
    family,
    hypothesis,
    rationale,
    scope,
    samples,
    support,
    contrary,
    project_ref,
    node,
    rating,
    kind,
    note,
    acceptance,
    all,
    since,
    open,
    include_implicit,
    status,
    proposal,
    ref,
    help,
    version,
};

const Scope = enum { any, first, end, run, settings, selection, model_opt, gateway, catalog, columns, formats, older, project, task, fb_add, fb_scope, fb_open, fb_export, fb_resolve, note, rsi, model_list, memory_id, memory_add, prompt, binding, promote };
const Operand = enum { none, value, unsigned, budget, prompt, resume_id, task, internal };
const Repeat = enum { single, many, outside_catalog };

pub const Rule = struct {
    kind: Option,
    scope: Scope,
    operand: Operand,
    repeat: Repeat,

    pub fn allows(r: Rule, topic: Topic) bool {
        const verb = if (topic == .verb) topic.verb else null;
        const run = topic == .top or verb == .agent or verb == .advisor;
        const settings = run or verb == .status;
        const selection = settings or verb == .probe;
        const c = if (topic == .command) topic.command else null;
        const s = if (c) |cmd| spec(cmd) else null;
        return switch (r.scope) {
            .any => true,
            .first => false,
            .end => run or topic == .command or verb == .task,
            .run => run,
            .settings => settings,
            .selection => selection,
            .model_opt => selection or c == .feedback_mine,
            .gateway => selection or (s != null and s.?.catalog),
            .catalog => s != null and s.?.catalog,
            .columns => s != null and s.?.columns.len != 0,
            .formats => s != null and s.?.formats.len != 0,
            .older => s != null and s.?.older,
            .project => s != null and s.?.project,
            .task => verb == .task,
            .fb_add => c == .feedback_add,
            .fb_scope => c == .feedback_list or c == .feedback_export or c == .feedback_mine,
            .fb_open => c == .feedback_list or c == .feedback_export,
            .fb_export => c == .feedback_export,
            .fb_resolve => c == .feedback_resolve,
            .rsi => settings or (c != null and supportsRsi(c.?)),
            .model_list => c == .model_list,
            .memory_id => c == .model_memory_add or c == .model_memory_obsolete,
            .memory_add => c == .model_memory_add,
            .prompt => s != null and s.?.prompt,
            .binding => s != null and s.?.prompt and s.?.project,
            .promote => c == .model_prompt_promote,
            .note => s != null and s.?.note,
        };
    }

    pub fn repeatable(r: Rule, c: ?Command) bool {
        return switch (r.repeat) {
            .single => false,
            .many => true,
            .outside_catalog => c == null or !spec(c.?).catalog,
        };
    }

    pub fn takes(r: Rule, word: Text, allowed: bool) bool {
        // Unsupported options still own their required values, but not a run prompt.
        if (!allowed) return r.operand == .value or r.operand == .unsigned or r.operand == .budget;
        return switch (r.operand) {
            .none => false,
            .prompt, .unsigned, .budget => true,
            .resume_id => !std.mem.startsWith(u8, word, "-"),
            .task => !eq(u8, word, "--"),
            .internal => !reserved(word, true),
            .value => !reserved(word, false),
        };
    }
};

fn rule(kind: Option, scope: Scope, operand: Operand, repeat: Repeat) Rule {
    return .{ .kind = kind, .scope = scope, .operand = operand, .repeat = repeat };
}

// Order also breaks ties in spelling suggestions. -c takes its object rule from --column.
pub const option_list = [_]struct { Text, Rule }{
    .{ "--", rule(.literal, .end, .prompt, .many) },
    .{ "--help", rule(.help, .any, .none, .many) },
    .{ "-h", rule(.help, .any, .none, .many) },
    .{ "--version", rule(.version, .any, .none, .many) },
    .{ "-V", rule(.version, .any, .none, .many) },
    .{ "-C", rule(.cwd, .first, .value, .single) },
    .{ "--cwd", rule(.cwd, .first, .value, .single) },
    .{ "-p", rule(.once, .run, .prompt, .single) },
    .{ "--image", rule(.image, .run, .value, .many) },
    .{ "--json-events", rule(.events, .run, .none, .many) },
    .{ "--resume", rule(.resume_id, .run, .resume_id, .single) },
    .{ "-c", rule(.cont, .run, .none, .single) },
    .{ "--continue", rule(.cont, .run, .none, .single) },
    .{ "-n", rule(.name, .run, .value, .single) },
    .{ "--name", rule(.name, .run, .value, .single) },
    .{ "--session-id", rule(.session_id, .run, .value, .single) },
    .{ "-f", rule(.format, .formats, .value, .single) },
    .{ "--format", rule(.format, .formats, .value, .single) },
    .{ "--column", rule(.column, .columns, .value, .many) },
    .{ "--older", rule(.older, .older, .value, .single) },
    .{ "--project", rule(.project, .project, .none, .single) },
    .{ "--model", rule(.model, .model_opt, .value, .single) },
    .{ "--offline", rule(.offline, .catalog, .none, .single) },
    .{ "--refresh", rule(.refresh, .catalog, .none, .single) },
    .{ "--effort", rule(.effort, .selection, .value, .single) },
    .{ "--reasoning-effort", rule(.effort, .selection, .value, .single) },
    .{ "--base-url", rule(.base_url, .gateway, .value, .outside_catalog) },
    .{ "--extra-headers", rule(.headers, .gateway, .value, .many) },
    .{ "--api-key-env", rule(.key_env, .gateway, .value, .outside_catalog) },
    .{ "--store", rule(.boolean, .selection, .none, .many) },
    .{ "--no-store", rule(.boolean, .selection, .none, .many) },
    .{ "--auto-retry", rule(.boolean, .settings, .none, .many) },
    .{ "--no-auto-retry", rule(.boolean, .settings, .none, .many) },
    .{ "--transport", rule(.value, .selection, .value, .many) },
    .{ "--rsi-mode", rule(.rsi_mode, .rsi, .value, .single) },
    .{ "--theme", rule(.value, .settings, .value, .many) },
    .{ "--retry-max", rule(.value, .settings, .unsigned, .many) },
    .{ "--retry-max-delay-ms", rule(.value, .settings, .unsigned, .many) },
    .{ "--context-window", rule(.value, .settings, .unsigned, .many) },
    .{ "--context-budget", rule(.value, .settings, .budget, .many) },
    .{ "--ws-soft-ttl-s", rule(.value, .settings, .unsigned, .many) },
    .{ "--ws-idle-ttl-s", rule(.value, .settings, .unsigned, .many) },
    .{ "--max-turns", rule(.max_turns, .run, .value, .single) },
    .{ "--max-cost", rule(.max_cost, .run, .value, .single) },
    .{ "--timeout", rule(.timeout, .run, .value, .single) },
    .{ "--hard-limits", rule(.hard_limits, .run, .none, .single) },
    .{ "--heartbeat", rule(.heartbeat, .run, .value, .single) },
    .{ "--handoff", rule(.handoff, .run, .value, .single) },
    .{ "--no-handoff", rule(.no_handoff, .run, .none, .many) },
    .{ "--handoff-note", rule(.handoff_note, .run, .none, .many) },
    .{ "--no-handoff-note", rule(.no_handoff_note, .run, .none, .many) },
    .{ "--fork", rule(.fork, .run, .none, .single) },
    .{ "--run-purpose", rule(.run_purpose, .run, .value, .single) },
    .{ "--prompt-overlay", rule(.prompt_overlay, .run, .value, .single) },
    .{ "--memory", rule(.memory, .model_list, .none, .single) },
    .{ "--global", rule(.global, .binding, .none, .single) },
    .{ "--role", rule(.role, .prompt, .value, .single) },
    .{ "--base-rev", rule(.base_rev, .promote, .unsigned, .single) },
    .{ "--receipt", rule(.receipt, .promote, .value, .single) },
    .{ "--id", rule(.id, .memory_id, .value, .single) },
    .{ "--family", rule(.family, .memory_add, .value, .single) },
    .{ "--hypothesis", rule(.hypothesis, .memory_add, .value, .single) },
    .{ "--rationale", rule(.rationale, .memory_add, .value, .single) },
    .{ "--scope", rule(.scope, .memory_add, .value, .single) },
    .{ "--samples", rule(.samples, .memory_add, .unsigned, .single) },
    .{ "--contrary", rule(.contrary, .memory_add, .value, .many) },
    .{ "--project-ref", rule(.project_ref, .memory_add, .value, .many) },
    .{ "--node", rule(.node, .fb_add, .unsigned, .single) },
    .{ "--rating", rule(.rating, .fb_add, .value, .single) },
    .{ "--kind", rule(.kind, .fb_add, .value, .single) },
    .{ "--note", rule(.note, .note, .value, .single) },
    .{ "--acceptance", rule(.acceptance, .fb_add, .value, .single) },
    .{ "--all", rule(.all, .fb_scope, .none, .single) },
    .{ "--since", rule(.since, .fb_scope, .value, .single) },
    .{ "--open", rule(.open, .fb_open, .none, .single) },
    .{ "--include-implicit", rule(.include_implicit, .fb_export, .none, .single) },
    .{ "--status", rule(.status, .fb_resolve, .value, .single) },
    .{ "--proposal", rule(.proposal, .fb_resolve, .value, .single) },
    .{ "--ref", rule(.ref, .fb_resolve, .value, .single) },
    .{ resume_project, rule(.resume_project, .run, .internal, .single) },
    .{ resume_choice, rule(.resume_choice, .run, .internal, .single) },
    .{ "--cursor", rule(.task_value, .task, .task, .many) },
    .{ "--timeout-s", rule(.task_value, .task, .task, .many) },
};
const options = std.StaticStringMap(Rule).initComptime(option_list);

pub fn lookup(word: Text, topic: Topic) ?Rule {
    const object = topic == .object or topic == .command;
    const r = options.get(if (object and eq(u8, word, "-c")) "--column" else word) orelse return null;
    // A resolution has one text reference; a memory entry has a list of evidence IDs.
    if (r.kind == .ref and topic == .command and topic.command == .model_memory_add)
        return rule(.support, .memory_add, .value, .many);
    return r;
}

// Ordinary values may be -h or -V. Internal relaunch and task spellings
// were never reserved words in the public grammar.
pub fn reserved(word: Text, include_help: bool) bool {
    const r = options.get(word) orelse return false;
    return switch (r.kind) {
        .resume_project, .resume_choice, .task_value => false,
        .help, .version => include_help,
        else => true,
    };
}
