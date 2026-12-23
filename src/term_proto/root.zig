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

/// A desktop notification. OSC 9 carries one string, so only `dir` may be cut:
/// `result`, which is Hanu's own text, comes last.
pub fn notification(a: A, dir: []const u8, result: []const u8) ![]const u8 {
    var buf: [96]u8 = undefined;
    return a.print("\x1b]9;Hanu · {s} · {s}" ++ st, .{ clean(&buf, dir, false), result });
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
    try encode(a, &out, path, .path);
    try out.appendSlice(a, st);
    return out.toOwnedSlice(a);
}

fn encode(a: A, out: *std.ArrayList(u8), text: []const u8, kind: enum { path, fragment, uri }) !void {
    const hex = "0123456789ABCDEF";
    for (text) |b| {
        const keep = switch (kind) {
            .uri => b > ' ' and b < 127,
            .path, .fragment => std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "-._~", b) != null or (kind == .path and b == '/'),
        };
        if (keep) try out.append(a, b) else try out.appendSlice(a, &.{ '%', hex[b >> 4], hex[b & 15] });
    }
}

pub const max_link = 2048;

/// Scheme check shared with the bare-URL scanner. Not sufficient to emit an OSC.
pub fn isUrl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://") or std.mem.startsWith(u8, s, "file://");
}

pub fn urlSpace(cp: u21) bool {
    return switch (cp) {
        0...32, 127...0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn validUrl(s: []const u8, file: bool) bool {
    if (std.mem.findAny(u8, s, "<>\"\\") != null) return false;
    const rest = s[std.mem.find(u8, s, "://").? + 3 ..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    if (file and !std.mem.startsWith(u8, rest[authority.len..], "/")) return false;
    if (authority.len == 0) return file;
    // No userinfo, ambiguous ports or percent escapes in the host. No DNS lookup.
    const end = if (authority[0] == '[') blk: {
        const close = std.mem.findScalar(u8, authority, ']') orelse return false;
        _ = std.Io.net.Ip6Address.parse(authority[1..close], 0) catch return false;
        break :blk close + 1;
    } else blk: {
        const name = std.mem.sliceTo(authority, ':');
        std.Io.net.HostName.validate(name) catch return false;
        break :blk name.len;
    };
    if (end == authority.len) return true;
    if (file or authority[end] != ':') return false;
    const port = authority[end + 1 ..];
    for (port) |b| if (!std.ascii.isDigit(b)) return false;
    _ = std.fmt.parseUnsigned(u16, port, 10) catch return false;
    return true;
}

/// Return an owned, bounded ASCII URI. Only explicit Markdown targets can reach
/// the local path branch. The terminal writes this value verbatim inside OSC 8.
pub fn linkUri(a: A, host_name: []const u8, base_cwd: []const u8, raw: []const u8) !?[]const u8 {
    if (raw.len > max_link) return null;
    const s = std.mem.trim(u8, raw, " ");
    if (s.len == 0) return null;
    const url = isUrl(s);
    const file = std.mem.startsWith(u8, s, "file://");
    var it = (std.unicode.Utf8View.init(s) catch return null).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 32 or (cp >= 127 and cp <= 159) or cp == 0x2028 or cp == 0x2029) return null;
        if (url and !file and urlSpace(cp)) return null;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    if (url) {
        if (!validUrl(s, file)) return null;
        try encode(a, &out, s, .uri);
    } else {
        const path = std.mem.sliceTo(s, '#');
        if (path.len == 0 or std.mem.startsWith(u8, path, "//") or std.mem.findScalar(u8, path, '\\') != null or
            std.mem.findScalar(u8, std.mem.sliceTo(path, '/'), ':') != null) return null;
        const base = if (path[0] == '/') "/" else base_cwd;
        if (base.len > max_link or !std.mem.startsWith(u8, base, "/")) return null;
        const full = try std.Io.Dir.path.resolveAllocPosix(a, &.{ base, path });
        defer a.free(full);
        try out.print(a, "file://{s}", .{host(host_name)});
        try encode(a, &out, full, .path);
        if (path.len + 1 < s.len) {
            try out.append(a, '#');
            try encode(a, &out, s[path.len + 1 ..], .fragment);
        }
    }
    if (out.items.len > max_link) return null;
    return try out.toOwnedSlice(a);
}

pub const max_clipboard = 1024 * 1024;

pub fn clipboard(a: A, text: []const u8) ![]const u8 {
    if (text.len > max_clipboard) return error.ClipboardTooLarge;
    return a.print("\x1b]52;c;{b64}" ++ st, .{text});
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
    try t.expectEqualStrings("\x1b]7501;state=blocked:app=hanu:kind=limit" ++ st, try status(a, .{ .blocked = .{ .kind = .limit } }));
    try t.expectEqualStrings("\x1b]7501;state=working:app=hanu:progress=100" ++ st, try status(a, .{ .working = .{ .progress = 255 } }));
    try t.expectEqualStrings("\x1b]7;file://local/a%20b%23%25%E7%95%8C" ++ st, try cwd(a, "local", "/a b#%界"));
    try t.expectEqualStrings("\x1b]2;ab" ++ st, try title(a, "a\x07\x1bb"));
}

test "OSC 8 admits only well formed web and absolute file URIs or escaped local targets" {
    const t = std.testing;
    const a = t.allocator;
    for ([_][2][]const u8{
        .{ " http://local:8080/a%20b ", "http://local:8080/a%20b" },
        .{ "https://[::1]:443/a(b)?q=x&n=y#z", "https://[::1]:443/a(b)?q=x&n=y#z" },
        .{ "file:///etc/hosts", "file:///etc/hosts" },
        .{ "file://local/tmp/a b", "file://local/tmp/a%20b" },
        .{ "./src/../a b%界#L3-L9", "file://localhost/repo/a%20b%25%E7%95%8C#L3-L9" },
        .{ "/tmp//./x#a #b", "file://localhost/tmp/x#a%20%23b" },
    }) |pair| {
        const uri = (try linkUri(a, "bad host", "/repo", pair[0])).?;
        defer a.free(uri);
        try t.expectEqualStrings(pair[1], uri);
    }
    const long: [2049]u8 = @splat('x');
    for ([_][]const u8{
        "",                " ",                &long,             "//foo",          "#here",        "javascript:alert(1)", "data:text/html,foo", "mailto:x",         "ssh://host/x",        "javascript:/x",
        "https://",        "http:///x",        "https://:44",     "http://x..y",    "https://a@b/", "http://[::1]x",       "http://foo:123456",  "http://bad host/", "http://a/b\u{3000}c", "file://",
        "file://relative", "file://host?x=/p", "file:///a\x1b\\", "https://x/\x07", "http://x/\r",  "\na",                 "x\tfile",            "\x7f",             "\x9c",                "xy\u{9c}z",
        "x\x00y",
    }) |bad| try t.expect(try linkUri(a, "local", "/repo", bad) == null);
    try t.expect(try linkUri(a, "local", "relative", "name") == null);
}

test "OSC 52 is standard base64 with a 1 MiB input limit" {
    const t = std.testing;
    const a = t.allocator;
    const record = try clipboard(a, "a\x1b\x07\n");
    defer a.free(record);
    try t.expectEqualStrings("\x1b]52;c;YRsHCg==" ++ st, record);
    const bytes = try a.alloc(u8, max_clipboard + 1);
    defer a.free(bytes);
    @memset(bytes, 0xff);
    try t.expectError(error.ClipboardTooLarge, clipboard(a, bytes));
    const large = try clipboard(a, bytes[1..]);
    defer a.free(large);
    try t.expectEqual(9 + std.base64.standard.Encoder.calcSize(bytes.len - 1), large.len);
}

test "fuzz OSC 7501/7/2/8/52 sanitization" {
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
    for ([_][]const u8{ v, try a.print("https://host/{s}", .{v}), try a.print("file:///{s}", .{v}) }) |target| {
        if (try linkUri(a, v, "/tmp", target)) |uri| {
            try std.testing.expect(isUrl(uri) and uri.len <= max_link);
            for (uri) |b| try std.testing.expect(b > 32 and b < 127);
        }
    }
    for ([_][]const u8{ dir, msg, try title(a, v), try clipboard(a, v) }) |rec| {
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rec, "\x1b"));
        try std.testing.expect(std.mem.findAny(u8, rec, "\x07\r\n") == null);
        try std.testing.expect(std.mem.endsWith(u8, rec, st));
    }
}
