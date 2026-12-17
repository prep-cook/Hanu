//! The only credentials store. XDG and the project never choose its location.
const std = @import("std");
const provider = @import("hanu_provider");
const transport = provider.transport;
const config = @import("config.zig");
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const Api = transport.Api;
const eql = std.mem.eql;
// Five 8 KiB keys plus bases, including JSON escaping.
const limit = 128 * 1024;

fn name(api: Api) Text {
    return switch (api) {
        .chat_completions => |profile| @tagName(profile),
        else => @tagName(api),
    };
}

fn string(v: Value, field: Text) !Text {
    const value = v.object.get(field) orelse return error.InvalidCredentials;
    if (value != .string) return error.InvalidCredentials;
    return value.string;
}

/// Validate every record, not just the one selected. Retain the map for edits.
fn parse(a: A, bytes: Text) !std.json.ObjectMap {
    const root = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false });
    if (root != .object or root.object.count() != 2) return error.InvalidCredentials;
    const version = root.object.get("version") orelse return error.InvalidCredentials;
    if (version != .number_string or !eql(u8, version.number_string, "1")) return error.InvalidCredentials;
    const providers = root.object.get("providers") orelse return error.InvalidCredentials;
    if (providers != .object) return error.InvalidCredentials;
    var it = providers.object.iterator();
    while (it.next()) |pair| {
        const record = pair.value_ptr.*;
        if (record != .object) return error.InvalidCredentials;
        const id = pair.key_ptr.*;
        const api: Api = if (eql(u8, id, "responses")) .responses else if (eql(u8, id, "messages")) .messages else .{
            .chat_completions = std.meta.stringToEnum(transport.Profile, id) orelse return error.InvalidCredentials,
        };
        if (!eql(u8, try string(record, "api"), @tagName(api))) return error.InvalidCredentials;
        if (api == .chat_completions) {
            if (record.object.count() != 4 or !eql(u8, try string(record, "profile"), id)) return error.InvalidCredentials;
        } else if (record.object.count() != 3) return error.InvalidCredentials;
        const base = try string(record, "base");
        if (!eql(u8, (try transport.endpoints(a, base, api)).base, base)) return error.InvalidCredentials;
        try provider.catalog.validateKey(try string(record, "key"));
    }
    return providers.object;
}

const Store = struct { original: ?Text = null, providers: std.json.ObjectMap = .empty };

fn read(a: A, io: Io, home: Text) !Store {
    const dir = files.credentialDirectory(io, home, false) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(io);
    const bytes = try files.snapshot(a, io, dir, "credentials", .credentials, limit) orelse return .{};
    const providers = parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidCredentials,
    };
    return .{ .original = bytes, .providers = providers };
}

fn warn(err: anyerror) void {
    if (err == error.ReadableCredentials) {
        std.log.warn("ignoring readable credentials; run chmod 600 \"$HOME/.config/hanu/credentials\"", .{});
    } else std.log.warn("ignoring credentials: {t}; check $HOME/.config/hanu/credentials", .{err});
}

/// A live key never needs a file read. Check permissions only, for the repair hint.
pub fn checkPermissions(io: Io, home: Text) void {
    const dir = files.credentialDirectory(io, home, false) catch return;
    defer dir.close(io);
    const st = dir.statFile(io, "credentials", .{ .follow_symlinks = false }) catch return;
    if (st.kind == .file and st.nlink == 1 and st.permissions.toMode() & 0o044 != 0) warn(error.ReadableCredentials);
}

pub const Reader = struct {
    arena: A,
    io: Io,

    pub fn lookup(reader: *Reader) config.auth.Lookup {
        return .{ .context = reader, .get = get };
    }

    fn get(context: ?*anyopaque, cfg: config.Config) !?Text {
        if (cfg.home.len == 0) return null;
        const reader: *Reader = @ptrCast(@alignCast(context.?));
        const store = read(reader.arena, reader.io, cfg.home) catch |err| {
            if (err == error.OutOfMemory) return err;
            warn(err);
            return null;
        };
        if (store.providers.count() == 0) return null;
        if (cfg.trusted_api != null and std.meta.eql(cfg.trusted_api.?, cfg.api)) {
            if (store.providers.get(name(cfg.api))) |record| {
                if (eql(u8, try string(record, "base"), cfg.urls.base)) return try string(record, "key");
            }
        }
        std.log.warn("no matching saved key; check the provider and base_url in your setup", .{});
        return null;
    }
};

fn loopback(base: Text) bool {
    const uri = std.Uri.parse(base) catch return false;
    const host = uri.host.?.percent_encoded;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const ip = Io.net.IpAddress.parseLiteral(host) catch return false;
    return switch (ip) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| std.mem.eql(u8, &v.bytes, &Io.net.Ip6Address.loopback(0).bytes),
    };
}

/// Review receives the complete normalized destination, never the paste.
pub const Confirm = *const fn (base: Text) bool;

/// Stage a pasted key (or explicit removal) for files.publish. Never write on review.
pub fn prepare(a: A, io: Io, home: Text, api: Api, url: Text, paste: ?Text, confirm: ?Confirm) !files.Write {
    var store = try read(a, io, home);
    const id = name(api);
    if (paste) |key| {
        try provider.catalog.validateKey(key);
        const base = (try transport.endpoints(a, url, api)).base;
        if (std.mem.startsWith(u8, base, "http://") and !loopback(base)) {
            const review = confirm orelse return error.InsecureHttp;
            if (!review(base)) return error.InsecureHttp;
        }
        var record: std.json.ObjectMap = .empty;
        try record.put(a, "api", .{ .string = @tagName(api) });
        if (api == .chat_completions) try record.put(a, "profile", .{ .string = id });
        try record.put(a, "base", .{ .string = base });
        try record.put(a, "key", .{ .string = key });
        try store.providers.put(a, id, .{ .object = record });
    } else if (!store.providers.orderedRemove(id)) return error.MissingCredential;
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .version = 1, .providers = Value{ .object = store.providers } }, .{});
    return .{ .path = .{ .root = home, .relative = ".config/hanu" }, .access = .credentials, .limit = limit, .original = store.original, .bytes = bytes };
}

test "Reader.get requires both the saved base and the trusted API to match" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_BASE_URL", "https://example.test/proxy/v1");
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    var writes = files.Writes.initFill(null);
    writes.set(.credentials, try prepare(a, t.io, cfg.home, cfg.api, cfg.urls.base, "fixture", null));
    var done: files.Completed = .empty;
    try files.publish(a, t.io, tmp.dir, writes, &done);

    var reader: Reader = .{ .arena = a, .io = t.io };
    try t.expectEqualStrings("fixture", (try Reader.get(&reader, cfg)).?);
    var other_base = cfg;
    other_base.urls = try transport.endpoints(a, "https://example.test/other/v1", cfg.api);
    try t.expectEqual(null, try Reader.get(&reader, other_base));
    var other_api = cfg;
    other_api.trusted_api = .messages;
    try t.expectEqual(null, try Reader.get(&reader, other_api));
}
