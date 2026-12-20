//! The launcher's public projection plus live session fields. No config or auth access.
const std = @import("std");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const report = @import("report.zig");

pub const Setting = struct { key: []const u8, source: []const u8 };
pub const Data = struct {
    provider: []const u8 = "",
    key_source: []const u8 = "none",
    servers: []const u8 = "",
    sources: []const u8 = "",
    settings: []const Setting = &.{},
};

pub fn lines(a: std.mem.Allocator, width: u16, input: @import("settings.zig").Input) ![]const report.Line {
    const words = &i18n.of(input.lang).settings;
    var out: report.Lines = .{ .a = a };
    try out.blank();
    const values = [_][]const u8{
        input.version,
        if (input.name.len == 0) words.unnamed else input.name,
        input.id,
        input.cwd,
        input.model,
        input.status.provider,
        input.effort,
        input.status.key_source,
        if (input.status.servers.len == 0) words.none else input.status.servers,
        input.status.sources,
    };
    var longest: u16 = 0;
    for (words.labels) |label| longest = @max(longest, theme.width(label));
    for (words.labels, values) |label, value| try out.pair(width, longest, label, value);
    return out.list.items;
}
