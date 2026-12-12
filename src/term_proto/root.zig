//! Pure OSC records. Nothing here opens a terminal; clear is an output action, not domain state.
const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const st = "\x1b\\";
pub const clear = "\x1b]7501;state=clear:app=hanu" ++ st;
pub fn isStatusQuery(bytes: []const u8) bool {
    return std.mem.eql(u8, bytes, "\x1b]7501;?" ++ st) or std.mem.eql(u8, bytes, "\x1b]7501;?\x07");
}
fn clean(buf: []u8, text: []const u8, multiline: bool) []const u8 {
    var at: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var chars: []const u8 = "�";
        var n: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(text[i])) |len| {
            if (len <= text.len - i) {
                const s = text[i..][0..len];
                if (std.unicode.utf8Decode(s)) |cp| {
                    n = len;
                    chars = if (multiline and (cp == 10 or cp == 9)) s else if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) "" else s;
                } else |_| {}
            }
        } else |_| {}
        i += n;
        if (chars.len > buf.len - at) break;
        @memcpy(buf[at..][0..chars.len], chars);
        at += chars.len;
    }
    return buf[0..at];
}
pub fn printable(a: A, text: []const u8) ![]const u8 {
    return clean(try a.alloc(u8, try std.math.mul(usize, text.len, 3)), text, true);
}
pub fn status(a: A, s: m.ProgramStatus) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "\x1b]7501;state={t}:app=hanu", .{s});
    if (s == .blocked) try out.print(a, ":kind={t}", .{s.blocked.kind});
    if (s == .working) if (s.working.progress) |v| {
        try out.print(a, ":progress={d}", .{@min(v, 100)});
    };
    const msg = switch (s) {
        .idle => null,
        .working => |v| v.msg,
        .done => |v| v.msg,
        .blocked => |v| v.msg,
        .@"error" => |v| v.msg,
    };
    if (msg) |v| {
        var buf: [2048]u8 = undefined;
        const text = clean(&buf, v, false);
        if (text.len > 0) try out.print(a, ":msg={b64}", .{text});
    }
    try out.appendSlice(a, st);
    return out.toOwnedSlice(a);
}
pub fn title(a: A, text: []const u8) ![]const u8 {
    var buf: [192]u8 = undefined;
    return a.print("\x1b]2;{s}" ++ st, .{clean(&buf, text, false)});
}
fn validHost(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 253) return false;
    for (raw) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, ".:-[]", b) == null) return false;
    return true;
}
pub fn host(raw: []const u8) []const u8 {
    return if (validHost(raw)) raw else "localhost";
}
pub fn cwd(a: A, name: []const u8, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '/') return error.InvalidDirectory;
    if (!validHost(name)) return error.InvalidHost;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "\x1b]7;file://{s}", .{name});
    const hex = "0123456789ABCDEF";
    for (path) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "/-._~", b) != null) try out.append(a, b) else try out.appendSlice(a, &.{ '%', hex[b >> 4], hex[b & 15] });
    }
    try out.appendSlice(a, st);
    return out.toOwnedSlice(a);
}
test "domain types are available" {
    _ = m.NodeId.root;
}
test "local OSC 7 host fallback leaves explicit URI and directory checks strict" {
    const t = std.testing;
    const long: [254]u8 = @splat('a');
    for ([_][]const u8{ "work-1.example", "[::1]", long[0..253] }) |name|
        try t.expectEqualStrings(name, host(name));
    for ([_][]const u8{ "", "my mac", "my_mac", "a/b", "\x1b", "界", &long }) |name| {
        try t.expectEqualStrings("localhost", host(name));
        try t.expectError(error.InvalidHost, cwd(t.allocator, name, "/"));
    }
    try t.expectError(error.InvalidDirectory, cwd(t.allocator, host(""), "relative"));
}
test "complete OSC records: standard base64, clear outside L0 and escaped file URI" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqualStrings("\x1b]7501;state=blocked:app=hanu:kind=auth:msg=T0s=" ++ st, try status(a, .{ .blocked = .{ .kind = .auth, .msg = "O\x1b\r\nK" } }));
    try t.expectEqualStrings("\x1b]7501;state=working:app=hanu:progress=100" ++ st, try status(a, .{ .working = .{ .progress = 255 } }));
    try t.expectEqualStrings("\x1b]7;file://local/a%20b%23%25%E7%95%8C" ++ st, try cwd(a, "local", "/a b#%界"));
    try t.expectEqualStrings("\x1b]2;ab" ++ st, try title(a, "a\x07\x1bb"));
}
test "fuzz OSC 7501/7 sanitization" {
    try std.testing.fuzz({}, fuzz, .{});
}
fn fuzz(_: void, s: *std.testing.Smith) !void {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var raw: [2100]u8 = undefined;
    const v = raw[0..s.valueRangeAtMost(u16, 0, raw.len)];
    s.bytes(v);
    const dir = try cwd(a, "localhost", try a.print("/{s}", .{v}));
    const msg = try status(a, .{ .working = .{ .msg = v } });
    for ([_][]const u8{ dir, msg, try title(a, v) }) |rec| {
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rec, "\x1b"));
        try std.testing.expect(std.mem.findAny(u8, rec, "\x07\r\n") == null);
        try std.testing.expect(std.mem.endsWith(u8, rec, st));
    }
}
