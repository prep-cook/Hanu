//! The common schema has no defaults: a missing translation cannot compile.
/// The `/` popup's group titles.
group: struct { session: []const u8, settings: []const u8, view: []const u8, help: []const u8 },
/// The popup's key hints, flush right on its first row.
popup_keys: [4][]const u8,
/// Each command's one-line description, after its argument syntax.
about: About,
help_title: []const u8,
/// The /help body: rows of keys under headings.
help: Help,
/// The /help footer and find line. Other viewers show the English table.
viewer: Viewer,
/// Bash calls, background controls and stopped tasks.
activity: Activity,
settings: Settings,
turn: Turn,

/// N is the formatted value: a count, duration, clock reading or effort level.
pub const Turn = struct {
    live: [8][]const u8,
    past: [8][]const u8,
    seconds: []const u8,
    minutes: []const u8,
    call: []const u8,
    calls: []const u8,
    token: []const u8,
    tokens: []const u8,
    thinking: []const u8,
    thought: []const u8,
    interrupt: []const u8,
    todo: []const u8,
    done: []const u8,
    task: []const u8,
    tasks: []const u8,
    am: []const u8,
    pm: []const u8,
    paused: []const u8,
    nonzero: []const u8,
    timed_out: []const u8,
    timeouts: []const u8,
    cancelled: []const u8,
    no_exit: []const u8,
    unknown: []const u8,
    incomplete: []const u8,
};

/// `N` stands for a count and stays as written; the code puts the number in
/// its place. English has a singular and a plural form, Chinese one form for
/// both. The code adds the `…` and the ` · ` separators.
pub const Activity = struct {
    join: []const u8,
    created_pr: []const u8,
    read_one: []const u8,
    read_many: []const u8,
    searched_one: []const u8,
    searched_many: []const u8,
    edited_one: []const u8,
    edited_many: []const u8,
    committed: []const u8,
    pushed: []const u8,
    ran_tests: []const u8,
    ran_one: []const u8,
    ran_many: []const u8,
    running_one: []const u8,
    running_many: []const u8,
    failed: []const u8,
    expand: []const u8,
    move_hint: []const u8,
    move_hint_tmux: []const u8,
    move_unsupported: []const u8,
    move_unavailable: []const u8,
    moved: []const u8,
    stop_task: []const u8,
    stopped: []const u8,
    cancel_failed: []const u8,
    already_finished: []const u8,
};

/// /help: an intro line, groups of key rows, a note on the panels and the
/// warning. Every language lists the same rows in the same order.
pub const Help = struct {
    /// "Type ", "/", " for commands": the middle piece is drawn bold.
    intro: [3][]const u8,
    groups: [3]Group,
    panels: struct { title: []const u8, text: []const u8 },
    warning: []const u8,
};

pub const Group = struct { title: []const u8, rows: []const Row };

/// A key, or a short name for an input such as a large paste, and what it does.
pub const Row = struct { key: []const u8, about: []const u8 };

/// Key hints first, then find states.
pub const Viewer = struct {
    copy: []const u8,
    find: []const u8,
    next: []const u8,
    wheel: []const u8,
    close: []const u8,
    enter_find: []const u8,
    cancel: []const u8,
    match: []const u8,
    wrapped: []const u8,
    missing: []const u8,
    quit: []const u8,
};

/// One field per `/` command, named without the slash.
pub const About = struct {
    clear: []const u8,
    rewind: []const u8,
    branch: []const u8,
    @"resume": []const u8,
    rename: []const u8,
    segment: []const u8,
    cancel: []const u8,
    @"ack-effects": []const u8,
    theme: []const u8,
    retry: []const u8,
    context: []const u8,
    compact: []const u8,
    status: []const u8,
    config: []const u8,
    usage: []const u8,
    cost: []const u8,
    logs: []const u8,
    copy: []const u8,
    pager: []const u8,
    image: []const u8,
    bg: []const u8,
    help: []const u8,
    skill: []const u8,
    exit: []const u8,
};

pub const Settings = struct {
    tabs: [4][]const u8,
    labels: [10][]const u8,
    unnamed: []const u8,
    none: []const u8,
    setting: []const u8,
    source: []const u8,
    switch_tab: []const u8,
    scroll: []const u8,
    close: []const u8,
    switch_view: []const u8,
    refresh: []const u8,
    range: []const u8,
    modes: [2][]const u8,
    session: []const u8,
    loading: []const u8,
    ledger_failed: []const u8,
    worker: []const u8,
    workers: []const u8,
    no_workers: []const u8,
    agent_columns: [6][]const u8,
    invalid: []const u8,
    truncated: []const u8,
    columns: [5][]const u8,
    price_note: []const u8,
    price_help: []const u8,
    no_responses: []const u8,
    cache_hit: []const u8,
    request: []const u8,
    requests: []const u8,
    machine: []const u8,
    all_time: []const u8,
    stats_failed: []const u8,
    sessions: []const u8,
    active_days: []const u8,
    total: []const u8,
    empty_range: []const u8,
    unreadable: []const u8,
    unreadable_many: []const u8,
    months: [12][]const u8,
    days: [3][]const u8,
};
