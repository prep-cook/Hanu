//! TTY-owned controls. Store only cells, bindings and IDs, never a frame borrow.
const std = @import("std");
const v = @import("vaxis");
const model = @import("hanu_model");
const Mouse = @import("decoder.zig").Mouse;
const Hit = @This();

/// Public identity plus a direct pick or a task ID. Never borrow the row.
pub const Target = struct {
    id: u64 = 0,
    call: u16 = 0,
    op: u8 = 0,
    control: Control = .key,
    arg: u32 = 0,

    pub const Control = enum(u8) { key, model, effort, tab, setting, choice, item, focus, cursor, option, group, slash, path, command, file };
    /// The command a `command` target submits, with the task it names.
    pub const Command = enum(u32) { context, bg, pager };

    /// Qualify controls with public identities, not labels or screen positions.
    pub fn scoped(t: Target, identity: anytype) Target {
        var h = std.hash.Wyhash.init(t.id);
        std.hash.autoHash(&h, identity);
        return .{ .id = h.final() };
    }

    pub fn named(t: Target, name: []const u8) Target {
        return .{ .id = std.hash.Wyhash.hash(t.id, name) };
    }

    pub fn command(which: Command, task: ?model.task.Id) Target {
        const id = task orelse return .{ .control = .command, .arg = @backingInt(which) };
        return .{ .id = id.epoch, .call = id.call, .op = id.op, .control = .command, .arg = @backingInt(which) };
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
    alt: bool = false,

    fn sameTarget(old: Entry, candidate: ?Entry) bool {
        const e = candidate orelse return false;
        // Selecting a row can change both the draft ID and the Enter binding.
        if (old.cp == 0 and old.target.control != .key and old.target.control != .file)
            return old.target.control == e.target.control and old.target.arg == e.target.arg;
        return std.meta.eql(old.target, e.target) and (old.cp == 0 or (old.cp == e.cp and old.ctrl == e.ctrl));
    }

    pub fn key(e: Entry) v.Key {
        return .{ .codepoint = e.cp, .mods = .{ .ctrl = e.ctrl, .alt = e.alt } };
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
        map.entries[map.len] = .{ .left = @intCast(x), .right = @intCast(end), .row = @intCast(row), .cp = key.codepoint, .ctrl = key.mods.ctrl, .alt = key.mods.alt, .target = target };
        map.len += 1;
    }

    /// Leave room for the footer even when every word on screen is a path.
    pub fn file(map: *Map, w: v.Window, y: u16, x: u16, label: []const u8, target: Target) bool {
        if (map.len >= map.entries.len - 32 or map.overflow) return false;
        const end = x +| @import("theme.zig").width(label);
        const before = map.len;
        map.add(w, y, x, end, .{ .codepoint = 0 }, target);
        if (map.len == before) return false;
        for (x..end) |col| {
            var cell = w.readCell(@intCast(col), y).?;
            cell.style.ul_style = .single;
            w.writeCell(@intCast(col), y, cell);
        }
        return true;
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
last: ?struct { entry: Entry, cell: Mouse, opening: u64, until: i64 } = null,

pub fn current(h: *const Hit) *const Map {
    return &h.maps[h.front];
}

/// Forget the painted controls, never the last accepted click: only its time ends that guard.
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

pub fn mouse(h: *Hit, m: Mouse, now: i64) Result {
    const p = h.press;
    h.press = null;
    if (m.kind == .wheel_up or m.kind == .wheel_down) h.invalidate();
    if (m.button != .left or m.shift or m.alt or m.ctrl) return .pass;
    if (m.kind == .press) {
        const map = h.current();
        const entry = map.at(m) orelse return .pass;
        if (h.last) |last| {
            // A second press where the first one landed must not reach what replaced the clicked control.
            if (now < last.until and m.row == last.cell.row and @max(m.col, last.cell.col) - @min(m.col, last.cell.col) <= 2 and
                (last.opening != map.opening or !last.entry.sameTarget(entry))) return .consume;
        }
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
    try t.expect(hits.mouse(m, 0) == .consume);
    const next = hits.begin(win, 0);
    for (0..257) |_| next.item(w, 0, true, .{});
    hits.publish();
    try t.expect(next.overflow and next.at(m) == null and hits.press == null);
}

test "for 500 ms a press where the first one landed reaches only the clicked target" {
    const t = std.testing;
    var hits: Hit = .{};
    const map = &hits.maps[0];
    const at = struct {
        fn entry(row: u16, col: u16, cp: u21) Entry {
            return .{ .row = row, .left = col, .right = col + 1, .target = .{}, .cp = cp, .ctrl = false };
        }
    };
    map.entries[0..4].* = .{ at.entry(0, 0, 'a'), at.entry(0, 2, 'b'), at.entry(0, 3, 'c'), at.entry(1, 0, 'd') };
    map.len = 4;
    var m: Mouse = .{ .kind = .press, .button = .left, .row = 0, .col = 0 };
    hits.last = .{ .entry = map.entries[0], .cell = m, .opening = 0, .until = 500 };
    const press = struct {
        fn accepted(h: *Hit, event: Mouse, col: u16, row: u16, now: i64) bool {
            var e = event;
            e.col = col;
            e.row = row;
            _ = h.mouse(e, now);
            return h.press != null;
        }
    };
    try t.expect(press.accepted(&hits, m, 0, 0, 499)); // the clicked target itself
    try t.expect(!press.accepted(&hits, m, 2, 0, 499)); // something else two columns away
    try t.expect(press.accepted(&hits, m, 3, 0, 499));
    try t.expect(press.accepted(&hits, m, 0, 1, 499));
    try t.expect(press.accepted(&hits, m, 2, 0, 500));
    map.opening += 1;
    try t.expect(!press.accepted(&hits, m, 0, 0, 499));
    try t.expect(press.accepted(&hits, m, 3, 0, 499));
    // Only time ends the guard.
    hits.invalidate();
    map.len = 4;
    m.col = 2;
    try t.expect(hits.mouse(m, 499) == .consume and hits.press == null);
}
