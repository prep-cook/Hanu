//! Plain host facts. Quote untrusted fields as data, not terminal instructions.
const std = @import("std");
const m = @import("types.zig");
const A = std.mem.Allocator;
const Text = std.ArrayList(u8);

pub const workspace = "Workspace files and Git are NOT reverted.";
pub const navigation = "Rewinds conversation tree, working/context.jsonl, ShellSnapshot and WS chain ONLY. " ++ workspace;
pub const incomplete = "incomplete · not in model context";

pub fn pendingEffects(a: A, intents: []const m.Intent) ![]const u8 {
    var out: Text = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "EffectsUnknown: these commands may have run. Hanu will not automatically rerun them.");
    for (intents) |v| {
        try out.print(a, "\n  call_id={f}", .{std.json.fmt(v.call_id, .{})});
        if (v.cwd.len != 0) try out.print(a, " cwd={f}", .{std.json.fmt(v.cwd, .{})});
        if (v.command.len != 0) try out.print(a, " command={f}", .{std.json.fmt(v.command, .{})});
    }
    try out.appendSlice(a, "\nCheck running processes, workspace files, git status/diff and external effects first. Then use /ack-effects to unlock without rerunning, or start a new session.");
    return out.toOwnedSlice(a);
}

fn appendCall(out: *Text, a: A, call: m.CallFact) !void {
    try out.print(a, "Bash {f} · {t}", .{ std.json.fmt(call.call_id, .{}), call.state });
    switch (call.state) {
        .ok, .failed, .timed_out, .cancelled => {
            if (call.code) |code| try out.print(a, " exit={d}", .{code}) else try out.appendSlice(a, " no exit code");
            try out.print(a, " · {d}ms · {d} bytes", .{ call.ms, call.bytes });
            if (call.archive) |path| try out.print(a, " · archive={f}", .{std.json.fmt(path, .{})});
            if (call.log_incomplete) try out.appendSlice(a, " · output incomplete");
        },
        .queued, .not_started, .running, .unknown => {},
    }
    try out.print(a, " · {f}", .{std.json.fmt(call.command, .{})});
}

pub fn toolLine(a: A, call: m.CallFact) ![]const u8 {
    var out: Text = .empty;
    errdefer out.deinit(a);
    try appendCall(&out, a, call);
    return out.toOwnedSlice(a);
}

pub fn interrupted(a: A, event: m.Interruption) ![]const u8 {
    var out: Text = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Interrupted (/{t})", .{event.action});
    for (event.calls) |call| {
        try out.appendSlice(a, switch (call.state) {
            .ok, .failed, .timed_out => "\n  Result available: ",
            .cancelled => "\n  Cancelled while running; partial side effects possible: ",
            .not_started => "\n  Planned but never started; no side effects: ",
            .queued, .running, .unknown => unreachable,
        });
        try appendCall(&out, a, call);
    }
    try out.appendSlice(a, "\n" ++ navigation);
    return out.toOwnedSlice(a);
}

pub fn failureSummary(a: A, s: m.TurnSummary) !?[]const u8 {
    if (s.failed == 0 and s.timed_out == 0 and s.cancelled == 0) return null;
    return try a.print("Bash: {d} call{s} · {d} failed · {d} timed out · {d} cancelled", .{ s.total, if (s.total == 1) "" else "s", s.failed, s.timed_out, s.cancelled });
}
