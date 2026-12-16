//! English, the source language.

const Strings = @import("../i18n.zig").Strings;
const workspace = @import("hanu_model").feedback.workspace;

pub const strings: Strings = .{
    .group = .{ .session = "Session", .settings = "Model & settings", .view = "View", .help = "Help" },
    .popup_keys = .{ "↑/↓ select", "Tab complete", "Enter run", "Esc close" },
    .about = .{
        .clear = "rewind to an empty history",
        .rewind = "return to an earlier turn",
        .branch = "fork a branch",
        .@"resume" = "switch to another session here",
        .rename = "name this session",
        .segment = "start a fresh provider segment",
        .cancel = "stop the current turn",
        .@"ack-effects" = "unlock after checking effects",
        .theme = "switch the color theme",
        .retry = "set or show automatic retry",
        .context = "what the model sees",
        .compact = "ask the model to compact its context",
        .usage = "cost and tokens: this session, this machine",
        .cost = "same as /usage",
        .logs = "pick a Bash call",
        .copy = "copy the last answer",
        .pager = "open output in the pager",
        .image = "preview a local image",
        .bg = "list or cancel background tasks",
        .help = "keys and commands",
        .skill = "run a skill",
        .exit = "quit Hanu",
    },
    .help_title = "Help · Hanu",
    .help = "/retry [on|off|status] · /clear · /skill NAME (Tab) · /theme [main|moon|dawn|mist] or /theme NAME (Tab) · /help\n" ++
        "/rewind [ID] · /branch NAME [ID] · /context · /compact [FOCUS] · /segment · /image PATH\n" ++
        "/resume: type to search · Enter resume · Space preview · Ctrl+R rename · Ctrl+A all projects · Ctrl+B current branch · Ctrl+W all worktrees · Esc clear/close · /rename [NAME]\n" ++
        "/usage or /cost: Session, Agents (this session's workers) and Stats (this machine) · ←/→ or Tab switch · ↑/↓ scroll · r refresh Agents, all time/7d/30d in Stats · Esc close\n" ++
        "/rewind, /branch and /clear: " ++ workspace ++ "\n" ++
        "/ack-effects unlocks a session after you check pending effects; never reruns commands\n" ++
        "Advisor: /bg [ls|cancel ID|cancel all] · /pager bg-ID opens a background archive\n" ++
        "/logs pick a Bash call · /pager current · Ctrl+P log or picker · c command · b calls\n" ++
        "Logs: f issues only · / filter #, command, retained output · b/Esc back from pager · q closes\n" ++
        "Ctrl+O transcript (PgUp/Home on an empty draft) · Ctrl+T thinking in it · Alt/Shift+Enter newline\n" ++
        "Ctrl+T progress: 1-9 jump · Enter open · o follow · [ ] prev/next · Esc back\n" ++
        "/context: largest rows first · r file order · Enter open row · i raw file · y copy file · Esc back\n" ++
        "Up/Down lines or history at edges · Ctrl+A/E line start/end · Ctrl+U/K erase to start/end\n" ++
        "Ctrl+R search history: type to narrow · Ctrl+R/↑ older · Enter edit · Esc/Ctrl+G keep draft\n" ++
        "A paste of 20+ lines or 2 KiB shows as [pasted N lines] or [pasted N KiB]; sent in full\n" ++
        "Alt+↑ with empty editor: edit newest queued input · Esc/Ctrl+C while busy pauses unsent inputs\n" ++
        "Send a message to continue in order (paused inputs first); not saved on exit\n" ++
        "Ctrl/Alt+Left/Right or Alt+B/F move by word · Ctrl+W or Alt+Backspace erase word\n" ++
        "Ctrl+Y yank text erased by Ctrl+U/K/W · Alt+Y older yank · Ctrl+_ or Ctrl+/ undo\n" ++
        "/copy [code|bash] · in Ctrl+O: drag to copy · double click word · triple click line · Ctrl+click link\n" ++
        "/ lists commands: ↑/↓ select · Tab complete · Enter run · Esc close · /exit quits\n" ++
        "Pager, context and help: / find (smart case) · Enter find · n/N next/previous · Esc cancel\n" ++
        "y copy selection or loaded text · Esc/q close",
    .viewer = .{
        .copy = "y copy",
        .find = "/ find",
        .next = "n/N next/prev",
        .wheel = "wheel",
        .close = "Esc/q close",
        .enter_find = "Enter find",
        .cancel = "Esc cancel",
        .match = "match",
        .wrapped = "wrapped",
        .missing = "not found",
        .quit = "q close",
    },
    .activity = .{
        .ran_one = "Ran N shell command",
        .ran_many = "Ran N shell commands",
        .running_one = "Running N shell command",
        .running_many = "Running N shell commands",
        .failed = "N failed",
        .expand = "ctrl+o to expand",
        .stop_task = "Stop task",
        .stopped = "stopped",
        .cancel_failed = "cancel failed",
        .already_finished = "already finished",
    },
};
