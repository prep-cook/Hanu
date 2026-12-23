//! The launcher's public projection plus live session fields. No config or auth access.
const std = @import("std");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const report = @import("report.zig");

pub const Data = struct {
    provider: []const u8 = "",
    key_source: []const u8 = "none",
    servers: []const u8 = "",
    sources: []const u8 = "",
    session_model: bool = false,
    session_effort: bool = false,
};

pub const Input = struct {
    hits: ?*@import("../hit.zig").Map = null,
    lang: i18n.Language = .en,
    version: []const u8 = "",
    name: []const u8 = "",
    id: []const u8 = "",
    cwd: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    status: Data = .{},
    meter: @import("hanu_model").MeterSnapshot = .{},
    rows: []const report.Row = &.{},
};

pub fn lines(a: std.mem.Allocator, width: u16, input: Input) ![]const report.Line {
    const words = &i18n.of(input.lang).settings;
    const picker = &i18n.of(input.lang).picker;
    var out: report.Lines = .{ .a = a };
    const values = [_][]const u8{
        input.version,
        if (input.name.len == 0) words.unnamed else input.name,
        input.id,
        input.cwd,
        if (input.status.session_model) try a.print("{s} ({s})", .{ input.model, picker.temporary }) else input.model,
        input.status.provider,
        if (input.status.session_effort) try a.print("{s} ({s})", .{ input.effort, picker.temporary }) else input.effort,
        input.status.key_source,
        if (input.status.servers.len == 0) words.none else input.status.servers,
        try a.print("({s}) {s}", .{ picker.sources, input.status.sources }),
    };
    var longest: u16 = 0;
    for (words.labels) |label| longest = @max(longest, theme.width(label));
    for (words.labels, values) |label, value| try out.pair(width, longest, label, value);
    return out.list.items;
}
