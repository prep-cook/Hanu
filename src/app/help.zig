//! Render the command grammar at compile time.
const std = @import("std");
const config = @import("config");
const cli = @import("cli.zig");
const version = @import("features").version;
const Text = []const u8;
const Object = cli.Object;
const Command = cli.Command;
const Format = cli.Format;
const spec = cli.spec;

fn about(o: Object) Text {
    return switch (o) {
        .session => "Sessions belong to the directory Hanu started in; -C DIR picks another.",
        .usage => "Show usage reported by workers.",
        .model => "Models come from the gateway, a local cache and local metadata files.",
        .mcp => "MCP servers come from mcp_servers in user config. Even ls runs local\nprograms as you, without a sandbox. No model key is needed.",
        .skill => "Skills come from skills_dirs (default ~/.agents/skills and .hanu/skills).",
        .config => "Precedence: CLI > HANU_* environment > .hanu/config.json > user config >\ndefaults. The user config is ~/.config/hanu/config.json.",
        .feedback => "Feedback records live under <data_root>/feedback/<project_key>.jsonl\nand feedback/_global.jsonl. Queries default to the current project.",
    };
}

pub fn help(topic: cli.Topic) Text {
    return switch (topic) {
        .top => top_help,
        .verb => |v| switch (v) {
            .agent => agent_help,
            .advisor => advisor_help,
            .probe => probe_help,
            .setup => setup_help,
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
    var u: Text = "hanu " ++ @tagName(cli.path(c).object) ++ " " ++ cli.path(c).action;
    for (s.args) |arg| u = u ++ " " ++ arg;
    switch (c) {
        .model_memory_add => return u ++ " --id ID --family FAMILY\n       --hypothesis TEXT --rationale TEXT [options]",
        .model_memory_obsolete => return u ++ " --id ID [options]",
        .model_list => u = u ++ " [--memory]",
        .feedback_add => return u ++ " --rating up|down|note [options]",
        .feedback_list => return u ++ " [--project|--all] [--open] [options]",
        .feedback_resolve => return u ++ " --status STATUS [options]",
        .feedback_export => return u ++ " [--project|--all] [--include-implicit] [options]",
        .feedback_mine => return u ++ " [--project|--all] [--model ID] [options]",
        else => {},
    }
    if (s.older) u = u ++ " --older DURATION";
    if (s.formats.len != 0) u = u ++ " [-f " ++ join(s.formats, "|") ++ "]";
    if (s.columns.len != 0) u = u ++ " [-c COLUMN]...";
    if (cli.isPrompt(c)) u = u ++ "\n       [--role agent|advisor]";
    if (s.project) u = u ++ (if (cli.isPrompt(c)) " [--project|--global]" else " [--project]");
    if (cli.isPrompt(c) and s.formats.len == 0) u = u ++ " [options]";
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
    switch (c) {
        .model_list => opts = opts ++ pad("  --memory", 26) ++ "local routes, memory and bindings only;\n" ++
            pad("", 26) ++ "no gateway options, refresh or columns\n",
        .model_memory_add => opts = opts ++
            pad("  --scope project|global", 26) ++ "assessment scope (default project)\n" ++
            pad("  --samples N", 26) ++ "sample count (default 1)\n" ++
            pad("  --ref REF", 26) ++ "supporting reference (repeat; default manual)\n" ++
            pad("  --contrary REF", 26) ++ "contrary reference (repeatable)\n" ++
            pad("  --project-ref KEY", 26) ++ "supporting project key (repeatable)\n",
        .model_prompt_promote => opts = opts ++
            pad("  --base-rev N", 26) ++ "require this effective baseline revision\n" ++
            pad("  --receipt PATH", 26) ++ "require matching passing eval receipt\n",
        .feedback_add => opts = opts ++
            pad("  --rating up|down|note", 26) ++ "feedback rating (required)\n" ++
            pad("  --node ID", 26) ++ "published node ID (default: latest task)\n" ++
            pad("  --kind KIND", 26) ++ "unknown, model, prompt, plugin, project,\n" ++
            pad("", 26) ++ "hanu_bug or other (default unknown)\n" ++
            pad("  --note TEXT", 26) ++ "note text (valid UTF-8, <= 1024 bytes)\n" ++
            pad("  --acceptance VALUE", 26) ++ "accepted or rejected (task/session only)\n",
        .feedback_list => opts = opts ++
            pad("  --project", 26) ++ "limit to the current project (default)\n" ++
            pad("  --all", 26) ++ "include all projects and _global\n" ++
            pad("  --since DURATION", 26) ++ "records from the last DURATION, like 7d\n" ++
            pad("  --open", 26) ++ "only unresolved, triaged or reverted\n",
        .feedback_export => opts = opts ++
            pad("  --project", 26) ++ "limit to the current project (default)\n" ++
            pad("  --all", 26) ++ "include all projects and _global\n" ++
            pad("  --since DURATION", 26) ++ "records from the last DURATION, like 7d\n" ++
            pad("  --open", 26) ++ "only unresolved, triaged or reverted\n" ++
            pad("  --include-implicit", 26) ++ "include mined episodes and drift summaries\n",
        .feedback_mine => opts = opts ++
            pad("  --project", 26) ++ "limit to the current project (default)\n" ++
            pad("  --all", 26) ++ "mine sessions across all projects\n" ++
            pad("  --since DURATION", 26) ++ "episodes from the last DURATION, like 7d\n" ++
            pad("  --model ID", 26) ++ "filter by model, wire model or route key\n",
        .feedback_resolve => opts = opts ++
            pad("  --status STATUS", 26) ++ "triaged, promoted, rejected, reverted\n" ++
            pad("", 26) ++ "or wontfix (required)\n" ++
            pad("  --proposal ID", 26) ++ "linked proposal ID (1..128 safe chars)\n" ++
            pad("  --ref REF", 26) ++ "reference text (<= 1024 bytes)\n" ++
            pad("  --note TEXT", 26) ++ "resolution note (<= 1024 bytes)\n",
        else => {},
    }
    if (cli.supportsRsi(c)) opts = opts ++ pad("  --rsi-mode off|manual", 26) ++ "override user RSI mode for this command\n";
    if (cli.path(c).object == .model and !s.catalog) text = text ++ "MODEL is a model ID or a 64-hex route key. No gateway request is sent.\n";
    if (cli.isPrompt(c)) {
        opts = opts ++ pad("  --role agent|advisor", 26) ++ "prompt role (default agent)\n";
        if (s.project) opts = opts ++ pad("  --project | --global", 26) ++ "binding scope (default project)\n";
        if (s.formats.len == 0) opts = opts ++ pad("  --note TEXT", 26) ++ "record a note on the new revision\n";
    }
    if (s.formats.len != 0) opts = opts ++ pad("  -f, --format " ++ join(s.formats, "|"), 26) ++ "output format (default " ++ @tagName(s.formats[0]) ++ ")\n";
    if (s.columns.len != 0) opts = opts ++ pad("  -c, --column COLUMN", 26) ++ "show this column; repeat to pick more\n";
    if (s.older) opts = opts ++ pad("  --older DURATION", 26) ++ "a whole number and s, m, h, d or w, like 30d\n";
    if (c == .config_set) opts = opts ++ pad("  --project", 26) ++ "write .hanu/config.json, not the user config\n";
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
        if (cli.path(c).object != o) continue;
        var left: Text = "  " ++ cli.path(c).action;
        for (s.args) |arg| left = left ++ " " ++ arg;
        if (s.older) left = left ++ " --older DUR";
        text = text ++ pad(left, if (o == .model) 34 else 26) ++ s.brief ++ "\n";
    }
    return text ++ "\nRun 'hanu " ++ @tagName(o) ++ " <action> --help' for its options and columns.\n";
}

fn environmentHelp() Text {
    var names: [config.keys.len + 2]Text = undefined;
    names[0] = "HANU_API_KEY";
    var n = 1;
    for (config.keys) |key| if (key.env) |name| {
        names[n] = name;
        n += 1;
    };
    names[n] = "HANU_RUN_PURPOSE";
    n += 1;
    return wrapList("Environment:", names[0..n]);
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
    \\  hanu feedback add SID --rating up|down|note
    \\  hanu feedback list | show FB_ID | resolve FB_ID | export | mine
    \\  hanu usage --agents [SID]            worker usage and totals in micro-USD
    \\
    \\Models, skills, MCP and config
    \\  hanu model list | model show ID      gateway models with local metadata
    \\  hanu model list --memory             local route and binding summaries
    \\  hanu model memory show|add|obsolete|rebuild MODEL
    \\  hanu model prompt show|diff|promote|pin-base|revert MODEL
    \\  hanu --model ID --effort high        choose the model and reasoning effort
    \\  hanu skill list | skill show NAME    the local skill index
    \\  hanu mcp ls                          run configured servers to list tools
    \\  hanu mcp show SERVER TOOL            describe a tool and its input schema
    \\  hanu mcp call SERVER TOOL JSON       call once and print text
    \\  hanu config show | get KEY | set KEY VALUE [--project]
    \\  list and show print a table; -f json for scripts, -c COLUMN to pick columns
    \\
    \\Setup and checks
    \\  hanu setup                           choose the look, provider, key and model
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
    \\  --extra-headers JSON  --theme NAME  --run-purpose normal|eval|rsi
    \\  --rsi-mode off|manual
    \\  --prompt-overlay FILE  -C, --cwd DIR  -h, --help  -V, --version
    \\  Inside the TUI, /help lists keys and slash commands.
    \\
    \\
++ environmentHelp() ++
    \\Precedence: CLI > HANU_* environment > .hanu/config.json > ~/.config/hanu/config.json
    \\User-only keys: base_url, api_key_env, extra_headers, aa_api_key_env, worker_api_key_env,
    \\  providers, mcp_servers, store, tui, symbols, notify, rsi.mode (not in .hanu/config.json)
    \\Exit codes: 0 ok, 1 failure, 2 usage error, 3 hard limit, 4 unknown effects,
    \\  77 no API key, 124 hard timeout, 130 cancelled
    \\
;

const chat_options =
    \\Options
    \\  -p PROMPT              run one plain turn or start the first JSONL turn
    \\  --image PATH           send this PNG or JPEG with -p; repeat for more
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
    \\  --rsi-mode off|manual  RSI mode (default: manual; or HANU_RSI_MODE)
    \\  --run-purpose PURPOSE  tag turns as normal (default), eval or rsi
    \\                         (or HANU_RUN_PURPOSE; never saved in config.json)
    \\  --prompt-overlay FILE  temporary prompt rules JSON for this run only
    \\                         (<= 8 KiB, never saved in config.json)
    \\  --model ID  --effort LEVEL (alias --reasoning-effort)
    \\  --base-url URL  --api-key-env NAME  --extra-headers JSON
    \\  --transport auto|ws|sse  --ws-soft-ttl-s S  --ws-idle-ttl-s S
    \\  --store | --no-store  --context-window N
    \\  --context-budget VALUE soft budget: 0 disables it, a token count, or a fraction
    \\                         like 0.5 (a fraction needs a known window; a token
    \\                         count cannot exceed it)
    \\  --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\  --theme NAME           TUI theme: auto (default; main or dawn after the terminal's
    \\                         background), main, moon, dawn, mist, or a user theme
    \\                         saved as ~/.config/hanu/themes/NAME.json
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

const setup_help =
    \\Usage: hanu [-C DIR] setup
    \\
    \\Choose the look, provider, key and model on a terminal, then save them in
    \\~/.config/hanu. It asks the provider for its models and sends no prompt.
    \\Nothing is written before the last screen. The first plain 'hanu' without a
    \\user config or a saved key starts the same way.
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
    \\  --context-window N  --context-budget VALUE  --theme NAME  --rsi-mode off|manual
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
