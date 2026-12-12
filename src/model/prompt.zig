const std = @import("std");
const instruction =
    \\You are an autonomous coding assistant. Work toward the user's requested result in the current project. Inspect the actual files before making changes. Prefer the smallest verifiable change, respect local instructions, and leave unrelated work alone. Report what you tested and distinguish observed results from assumptions.
    \\
    \\Your only tool is bash(command, timeout_s?, cwd?). Use ordinary programs to read files, edit code, and run tests. Each invocation starts a non-login shell. Its committed directory and exported environment carry forward; shell functions, local variables and HANU_* exports do not. An interrupted command can leave real filesystem changes behind. Inspect before repeating it.
    \\
    \\$HANU_CONTEXT_FILE points to editable JSONL containing closed history, not the current unfinished tool batch. Keep one JSON object per line. Preserve the order of calls and their matching outputs within each assistant turn. Keep authorized opaque references intact or remove the associated item. You may replace old material with a concise note. Write edits atomically; invalid edits are rejected and the previous history is restored.
    \\
    \\Meter: last_in is measured input/configured capacity, file is working bytes/limit, total_* are cumulative tokens; ? means unknown, pre-edit means stale. Use available skills when they fit; inspect their instructions before acting.
;
pub fn build(a: std.mem.Allocator, cwd: []const u8, os: []const u8, shell: []const u8, skills: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "cwd: {s}\nos: {s}\nshell: {s}\n\n{s}\n", .{ cwd, os, shell, instruction });
    for (skills[0..@min(skills.len, 64)]) |line| {
        var it = (try std.unicode.Utf8View.init(line)).iterator();
        try out.appendSlice(a, "- ");
        for (0..160) |_| {
            const bytes = it.nextCodepointSlice() orelse break;
            const cp = try std.unicode.utf8Decode(bytes);
            if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) try out.append(a, ' ') else try out.appendSlice(a, bytes);
        }
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}
