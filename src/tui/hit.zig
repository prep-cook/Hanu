//! TTY-owned controls. Store only cells, bindings and IDs, never a frame borrow.
const std = @import("std");
const v = @import("vaxis");
const Mouse = @import("decoder.zig").Mouse;
const Hit = @This();

/// Node ID, call serial, immutable context file index or complete task ID.
pub const Target = struct {
    id: u64 = 0,
    call: u16 = 0,
    op: u8 = 0,
    control: Control = .key,
    arg: u32 = 0,

    pub const Control = enum(u8) { key, model, effort };

    /// Qualify controls with public identities, not labels or screen positions.
    pub fn scoped(t: Target, identity: anytype) Target {
        var h = std.hash.Wyhash.init(t.id);
        std.hash.autoHash(&h, identity);
        return .{ .id = h.final() };
    }

    pub fn named(t: Target, name: []const u8) Target {
        return .{ .id = std.hash.Wyhash.hash(t.id, name) };
    }

    pub fn pick(t: Target, control: Control, arg: usize) Target {
        return .{ .id = t.id, .control = control, .arg = @intCast(arg) };
    }
};

pub const Entry = struct {
    target: Target,
    left: u16,
    right: u16,
    row: u16,
    cp: u21, // zero selects a list item directly
    ctrl: bool,

    pub fn key(e: Entry) v.Key {
        return .{ .codepoint = e.cp, .mods = .{ .ctrl = e.ctrl } };
    }
};
comptime {
    std.debug.assert(@sizeOf(Entry) <= 32);
}

pub const Map = struct {
    entries: [256]Entry = undefined,
    len: usize = 0,
    overflow: bool = false,
    opening: u64 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn add(map: *Map, w: v.Window, y: u16, left: u16, right: u16, key: v.Key, target: Target) void {
        if (map.overflow or y >= w.height or left >= right or right > w.width) return;
        const x = @as(i32, w.x_off) + left;
        const end = @as(i32, w.x_off) + right;
        const row = @as(i32, w.y_off) + y;
        if (x < 0 or end > map.width or row < 0 or row >= map.height) return;
        if (map.len == map.entries.len) {
            map.len = 0;
            map.overflow = true;
            return;
        }
        map.entries[map.len] = .{ .left = @intCast(x), .right = @intCast(end), .row = @intCast(row), .cp = key.codepoint, .ctrl = key.mods.ctrl, .target = target };
        map.len += 1;
    }

    pub fn item(map: *Map, w: v.Window, y: u16, active: bool, target: Target) void {
        map.add(w, y, 0, w.width, .{ .codepoint = if (active) v.Key.enter else 0 }, target);
    }

    pub fn at(map: *const Map, m: Mouse) ?Entry {
        var i = map.len;
        while (i > 0) {
            i -= 1;
            const e = map.entries[i];
            if (m.row == e.row and m.col >= e.left and m.col < e.right) return e;
        }
        return null;
    }
};

maps: [2]Map = .{ .{}, .{} },
front: u1 = 0,
press: ?Mouse = null,

pub fn current(h: *const Hit) *const Map {
    return &h.maps[h.front];
}

pub fn invalidate(h: *Hit) void {
    h.maps[h.front].len = 0;
    h.press = null;
}

pub fn begin(h: *Hit, win: v.Window, opening: u64) *Map {
    const map = &h.maps[~h.front];
    map.len = 0;
    map.overflow = false;
    map.opening = opening;
    map.width = win.width;
    map.height = win.height;
    return map;
}

pub fn publish(h: *Hit) void {
    const old = h.current();
    h.front = ~h.front;
    const new = h.current();
    if (h.press) |p| {
        if (old.opening != new.opening or old.width != new.width or old.height != new.height or
            !std.meta.eql(old.at(p), new.at(p))) h.press = null;
    }
}

pub const Result = union(enum) { pass, consume, click: Entry };

pub fn mouse(h: *Hit, m: Mouse) Result {
    const p = h.press;
    h.press = null;
    if (m.kind == .wheel_up or m.kind == .wheel_down) h.invalidate();
    if (m.button != .left or m.shift or m.alt or m.ctrl) return .pass;
    if (m.kind == .press and h.current().at(m) != null) {
        h.press = m;
        return .consume;
    }
    if (p) |start| {
        if (m.kind == .release and start.col == m.col and start.row == m.row)
            return .{ .click = h.current().at(m).? };
        return .consume;
    }
    return .pass;
}

test "nested half-open spans, last paint wins, overflow drops even underlying targets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const win = try @import("frame.zig").Frame(@import("app.zig")).sheet(arena.allocator(), 40, 10);
    var hits: Hit = .{};
    const map = hits.begin(win, 0);
    const w = win.child(.{ .x_off = 2, .y_off = 2 }).child(.{ .x_off = 1, .y_off = 1 });
    const m: Mouse = .{ .kind = .press, .button = .left, .col = 3, .row = 3 };
    for (0..256) |i| map.add(w, 0, 0, 1, .{ .codepoint = 'x' }, .{ .id = i });
    try t.expectEqual(255, map.at(m).?.target.id);
    var other = m;
    other.col += 1;
    try t.expect(map.at(other) == null);
    hits.publish();
    try t.expect(hits.mouse(m) == .consume);
    const next = hits.begin(win, 0);
    for (0..257) |_| next.item(w, 0, true, .{});
    hits.publish();
    try t.expect(next.overflow and next.at(m) == null and hits.press == null);
}
