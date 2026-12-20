//! Read-only provenance, in config schema order. Values stay in the launcher.
const std = @import("std");
const theme = @import("../theme.zig");
const Words = @import("../i18n.zig").Strings.Settings;
const report = @import("report.zig");
const Setting = @import("status.zig").Setting;

pub fn lines(a: std.mem.Allocator, width: u16, words: *const Words, settings: []const Setting) ![]const report.Line {
    var out: report.Lines = .{ .a = a };
    var longest = theme.width(words.setting);
    for (settings) |row| longest = @max(longest, theme.width(row.key));
    try out.blank();
    if (width >= longest + 10) {
        try out.put(words.setting, .accent);
        try out.at(longest + 2, words.source, .accent, null);
        try out.end();
    }
    for (settings) |row| try out.pair(width, longest, row.key, row.source);
    return out.list.items;
}
