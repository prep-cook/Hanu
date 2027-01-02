//! RFC 6455 client framing; a control frame does not disturb fragmented message state.

const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;

pub const limit = @import("common.zig").responses_event_limit; // no other API uses WS

pub const Frame = union(enum) {
    text: []const u8,
    ping: []const u8,
    pong: []const u8,
    close: []const u8,
};

pub const Frames = struct {
    data: std.ArrayList(u8) = .empty,
    control: [125]u8 = undefined,
    fragment: bool = false,

    pub fn deinit(s: *Frames, a: A) void {
        s.data.deinit(a);
    }

    pub fn next(s: *Frames, a: A, r: *Io.Reader) !Frame {
        if (!s.fragment) s.data.clearRetainingCapacity();
        while (true) {
            const b = try r.takeByte();
            const l = try r.takeByte();
            if (b & 0x70 != 0 or l & 0x80 != 0) return error.InvalidFrame;
            const op = b & 15;
            const fin = b & 128 != 0;
            const n: u64 = switch (l) {
                126 => n: {
                    const x = try r.takeInt(u16, .big);
                    if (x < 126) return error.InvalidFrame;
                    break :n x;
                },
                127 => n: {
                    const x = try r.takeInt(u64, .big);
                    if (x < 65536 or x >> 63 != 0) return error.InvalidFrame;
                    break :n x;
                },
                else => l,
            };
            if (op >= 8) {
                if (!fin or n > 125) return error.InvalidFrame;
                const p = s.control[0..@intCast(n)];
                try r.readSliceAll(p);
                return switch (op) {
                    8 => blk: {
                        if (p.len == 1) return error.InvalidFrame;
                        if (p.len >= 2) {
                            const code = std.mem.readInt(u16, p[0..2], .big);
                            if (code < 1000 or code >= 5000 or (code >= 1016 and code < 3000) or code == 1004 or code == 1005 or code == 1006 or code == 1015 or !std.unicode.utf8ValidateSlice(p[2..])) return error.InvalidFrame;
                        }
                        break :blk .{ .close = p };
                    },
                    9 => .{ .ping = p },
                    10 => .{ .pong = p },
                    else => error.InvalidFrame,
                };
            }
            if ((op == 0 and !s.fragment) or (op == 1 and s.fragment) or (op != 0 and op != 1)) return error.InvalidFrame;
            if (n > limit - s.data.items.len) return error.MessageTooLong;
            const dest = try s.data.addManyAsSlice(a, @intCast(n));
            try r.readSliceAll(dest);
            s.fragment = !fin;
            if (fin) {
                if (!std.unicode.utf8ValidateSlice(s.data.items)) return error.InvalidFrame;
                return .{ .text = s.data.items };
            }
        }
    }
};

pub fn write(io: Io, w: *Io.Writer, op: u4, p: []const u8, upload: ?*@import("deadline.zig")) !void {
    if (op >= 8 and p.len > 125) return error.InvalidFrame;
    var key: [4]u8 = undefined;
    try io.randomSecure(&key);
    try w.writeByte(128 | @as(u8, op));
    if (p.len < 126) try w.writeByte(128 | @as(u8, @intCast(p.len))) else if (p.len < 65536) {
        try w.writeByte(254);
        try w.writeInt(u16, @intCast(p.len), .big);
    } else {
        try w.writeByte(255);
        try w.writeInt(u64, p.len, .big);
    }
    try w.writeAll(&key);
    var buf: [2048]u8 = undefined;
    var at: usize = 0;
    while (at < p.len) {
        const n = @min(buf.len, p.len - at);
        for (buf[0..n], p[at..][0..n], at..) |*b, v, i| b.* = v ^ key[i % 4];
        try w.writeAll(buf[0..n]);
        if (upload) |h| h.beat();
        at += n;
    }
    try w.flush();
}

pub fn checkUpgrade(head: std.http.Client.Response.Head, key: []const u8) !void {
    if (head.status != .switching_protocols) return error.InvalidUpgrade;
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var want: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&want, &sha.finalResult());
    var upgrade = false;
    var conn = false;
    var accept = false;
    var h = head.iterateHeaders();
    while (h.next()) |v| {
        if (std.ascii.eqlIgnoreCase(v.name, "Upgrade")) upgrade = std.ascii.eqlIgnoreCase(v.value, "websocket");
        if (std.ascii.eqlIgnoreCase(v.name, "Sec-WebSocket-Accept")) {
            if (accept or !std.mem.eql(u8, v.value, &want)) return error.InvalidUpgrade;
            accept = true;
        }
        if (std.ascii.eqlIgnoreCase(v.name, "Sec-WebSocket-Extensions") or std.ascii.eqlIgnoreCase(v.name, "Sec-WebSocket-Protocol")) return error.InvalidUpgrade;
        if (std.ascii.eqlIgnoreCase(v.name, "Connection")) {
            var list = std.mem.tokenizeAny(u8, v.value, ", \t");
            while (list.next()) |tok| if (std.ascii.eqlIgnoreCase(tok, "Upgrade")) {
                conn = true;
            };
        }
    }
    if (!upgrade or !conn or !accept) return error.InvalidUpgrade;
}
