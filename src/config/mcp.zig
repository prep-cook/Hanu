//! User-owned stdio definitions. Validate offline, never read credentials here.
const std = @import("std");
const A = std.mem.Allocator;
const Text = []const u8;
const Value = std.json.Value;
const Reference = struct { target: Text, source: Text };

pub const Server = struct {
    name: Text,
    argv: []const Text,
    env: []const Reference,

    fn before(_: void, lhs: Server, rhs: Server) bool {
        return std.mem.lessThan(u8, lhs.name, rhs.name);
    }
};

fn string(v: Value) !Text {
    if (v != .string) return error.InvalidConfig;
    const view = std.unicode.Utf8View.init(v.string) catch return error.InvalidConfig;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (c < 32 or (127 <= c and c <= 159)) return error.InvalidConfig;
    return v.string;
}

fn variable(name: Text) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (ch != '_' and !std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

fn references(a: A, value: Value) ![]const Reference {
    if (value != .object) return error.InvalidConfig;
    const refs = try a.alloc(Reference, value.object.count());
    for (value.object.keys(), value.object.values(), refs) |target, v, *ref| {
        const source = try string(v);
        if (!variable(source) or !std.mem.startsWith(u8, source, "MCP_") or source.len == 4) return error.InvalidConfig;
        if (!variable(target) or std.mem.eql(u8, target, "PATH") or std.mem.eql(u8, target, "HOME")) return error.InvalidConfig;
        for ([_]Text{ "LD_", "DYLD_", "HANU_" }) |prefix| if (std.mem.startsWith(u8, target, prefix)) return error.InvalidConfig;
        ref.* = .{ .target = target, .source = source };
    }
    return refs;
}

pub fn parse(a: A, value: Value) ![]const Server {
    if (value != .object or value.object.count() > 16) return error.InvalidConfig;
    const servers = try a.alloc(Server, value.object.count());
    for (value.object.keys(), value.object.values(), servers) |name, v, *server| {
        if (name.len == 0 or name.len > 64 or !std.ascii.isAlphanumeric(name[0])) return error.InvalidConfig;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return error.InvalidConfig;
        if (v != .object) return error.InvalidConfig;
        const fields = v.object;
        for (fields.keys()) |key| {
            for ([_]Text{ "transport", "command", "args", "env" }) |allowed| {
                if (std.mem.eql(u8, key, allowed)) break;
            } else return error.InvalidConfig;
        }
        const transport = try string(fields.get("transport") orelse return error.InvalidConfig);
        if (!std.mem.eql(u8, transport, "stdio")) return error.InvalidConfig;
        const command = try string(fields.get("command") orelse return error.InvalidConfig);
        if (!std.Io.Dir.path.isAbsolute(command)) return error.InvalidConfig;
        const args = fields.get("args") orelse Value{ .array = .init(a) };
        if (args != .array) return error.InvalidConfig;
        const argv = try a.alloc(Text, 1 + args.array.items.len);
        argv[0] = command;
        for (args.array.items, argv[1..]) |arg, *slot| slot.* = try string(arg);
        server.* = .{ .name = name, .argv = argv, .env = if (fields.get("env")) |env| try references(a, env) else &.{} };
    }
    std.mem.sort(Server, servers, {}, Server.before);
    return servers;
}

pub fn summary(a: A, servers: []const Server) !Text {
    var out: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    for (servers) |server| {
        try s.objectField(server.name);
        try s.write(.{ .transport = "stdio" });
    }
    try s.endObject();
    return out.written();
}
