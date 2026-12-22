//! The only credentials store. XDG and the project never choose its location.
const std = @import("std");
const provider = @import("hanu_provider");
const transport = provider.transport;
const Config = @import("settings.zig").Config;
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const Api = transport.Api;
const eql = std.mem.eql;
// One bound for the whole file, including JSON escaping.
const limit = 128 * 1024;

fn flatName(api: Api) Text {
    return switch (api) {
        .chat_completions => |profile| @tagName(profile),
        else => @tagName(api),
    };
}

fn recordName(buf: *[33]u8, provider_name: ?Text, api: Api) Text {
    const name = provider_name orelse return flatName(api);
    return std.fmt.bufPrint(buf, "{s}/", .{name}) catch unreachable;
}

fn string(v: Value, field: Text) !Text {
    const value = v.object.get(field) orelse return error.InvalidCredentials;
    if (value != .string) return error.InvalidCredentials;
    return value.string;
}

fn recordApi(record: Value) !Api {
    const tag = try string(record, "api");
    if (eql(u8, tag, "chat_completions")) {
        if (record.object.count() != 4) return error.InvalidCredentials;
        return .{ .chat_completions = std.meta.stringToEnum(transport.Profile, try string(record, "profile")) orelse return error.InvalidCredentials };
    }
    if (record.object.count() != 3) return error.InvalidCredentials;
    if (eql(u8, tag, "responses")) return .responses;
    if (eql(u8, tag, "messages")) return .messages;
    return error.InvalidCredentials;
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
        const api = try recordApi(record);
        if (std.mem.cutSuffix(u8, id, "/")) |name| {
            if (!@import("settings.zig").validNamePart(name)) return error.InvalidCredentials;
        } else if (!eql(u8, id, flatName(api))) return error.InvalidCredentials;
        const base = try string(record, "base");
        if (!eql(u8, (try transport.endpoints(a, base, api)).base, base)) return error.InvalidCredentials;
        try provider.catalog.validateKey(try string(record, "key"));
    }
    return providers.object;
}

/// Keep this snapshot in wiping scratch. Only presence and the version
/// digest belong in the panel, never the records themselves.
pub const Store = struct {
    original: ?Text = null,
    providers: std.json.ObjectMap = .empty,

    pub fn has(store: Store, provider_name: ?Text, api: Api) bool {
        var buf: [33]u8 = undefined;
        return store.providers.contains(recordName(&buf, provider_name, api));
    }

    /// The API of the key saved under this name.
    pub fn savedApi(store: Store, provider_name: Text) ?Api {
        var buf: [33]u8 = undefined;
        return recordApi(store.providers.get(recordName(&buf, provider_name, .responses)) orelse return null) catch null;
    }

    /// The URL the flat gateway's saved record for this API belongs to.
    pub fn base(store: Store, api: Api) ?Text {
        return (store.providers.get(flatName(api)) orelse return null).object.get("base").?.string;
    }

    pub fn matchingKey(store: Store, cfg: Config) ?Text {
        if (!std.meta.eql(cfg.trusted_api orelse return null, cfg.api)) return null;
        var buf: [33]u8 = undefined;
        const record = store.providers.get(recordName(&buf, cfg.settings.providerName(), cfg.api)) orelse return null;
        if (!std.meta.eql(recordApi(record) catch return null, cfg.api)) return null;
        if (!eql(u8, record.object.get("base").?.string, cfg.urls.base)) return null;
        return record.object.get("key").?.string;
    }

    pub fn reflected(store: Store, text: Text) bool {
        for (store.providers.values()) |record| {
            if (std.mem.find(u8, text, record.object.get("key").?.string) != null) return true;
        }
        return false;
    }
};

pub fn read(a: A, io: Io, home: Text, hint: files.Hint) !Store {
    const dir = files.credentialDirectory(io, home, false, hint) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(io);
    const path: files.Path = .{ .root = home, .relative = ".config/hanu" };
    const bytes = try files.snapshot(a, io, dir, .credentials, .credentials, limit, path, hint) orelse return .{};
    const providers = parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidCredentials,
    };
    return .{ .original = bytes, .providers = providers };
}

fn warn(err: anyerror) void {
    if (err == error.ReadableCredentials) {
        std.log.warn("ignoring {f}", .{files.readable});
    } else std.log.warn("ignoring credentials: {t}; check $HOME/.config/hanu/credentials", .{err});
}

/// A live key never needs a file read. Check permissions only, for the repair hint.
pub fn checkPermissions(io: Io, home: Text) void {
    const dir = files.credentialDirectory(io, home, false, null) catch return;
    defer dir.close(io);
    const st = dir.statFile(io, "credentials", .{ .follow_symlinks = false }) catch return;
    if (st.kind == .file and st.nlink == 1 and st.permissions.toMode() & 0o044 != 0) warn(error.ReadableCredentials);
}

/// read validates every record, including its key, before selection.
pub fn get(a: A, io: Io, cfg: Config) !?Text {
    if (cfg.home.len == 0) return null;
    var hint: ?files.Refusal = null;
    const store = read(a, io, cfg.home, &hint) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (hint) |message| std.log.warn("ignoring credentials: {f}", .{message}) else warn(err);
        return null;
    };
    if (store.providers.count() == 0) return null;
    if (store.matchingKey(cfg)) |key| return key;
    std.log.warn("no matching saved key; check the provider and base_url in your setup", .{});
    return null;
}

fn loopback(base: Text) bool {
    const uri = std.Uri.parse(base) catch return false;
    const host = (uri.host orelse return false).percent_encoded;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const ip = Io.net.IpAddress.parseLiteral(host) catch return false;
    return switch (ip) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| std.mem.eql(u8, &v.bytes, &Io.net.Ip6Address.loopback(0).bytes),
    };
}

pub fn insecureHttp(url: Text) bool {
    return std.mem.startsWith(u8, url, "http://") and !loopback(url);
}

/// Stage a pasted key (or explicit removal) for files.publish. Never write on review.
pub fn prepare(a: A, io: Io, home: Text, provider_name: ?Text, api: Api, url: Text, paste: ?Text, confirmed_base: ?Text) !files.Write {
    var store = try read(a, io, home, null);
    var buf: [33]u8 = undefined;
    const id = recordName(&buf, provider_name, api);
    if (paste) |key| {
        try provider.catalog.validateKey(key);
        const base = (try transport.endpoints(a, url, api)).base;
        if (insecureHttp(base)) {
            if (!eql(u8, base, confirmed_base orelse return error.InsecureHttp)) return error.InsecureHttp;
        }
        var record: std.json.ObjectMap = .empty;
        try record.put(a, "api", .{ .string = @tagName(api) });
        if (api == .chat_completions) try record.put(a, "profile", .{ .string = @tagName(api.chat_completions) });
        try record.put(a, "base", .{ .string = base });
        try record.put(a, "key", .{ .string = key });
        try store.providers.put(a, id, .{ .object = record });
    } else if (!store.providers.orderedRemove(id)) return error.MissingCredential;
    const bytes = try std.json.Stringify.valueAlloc(a, .{ .version = 1, .providers = Value{ .object = store.providers } }, .{});
    return .{ .path = .{ .root = home, .relative = ".config/hanu" }, .access = .credentials, .limit = limit, .original = store.original, .bytes = bytes };
}
