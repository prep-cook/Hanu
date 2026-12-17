//! A single bounded sample. No process launch, timers or admission policy.
const std = @import("std");
const Memory = @import("hanu_model").task.Memory;
const Text = []const u8;
const Io = std.Io;

test "memory converts KiB and pages and clamps cgroup headroom" {
    const t = std.testing;
    const host = meminfo("MemTotal: 4096 kB\nMemFree: 1 kB\nMemAvailable: 1024 kB\n");
    try t.expectEqual(1024 * 1024, host.available.?);
    try t.expectEqual(4096 * 1024, host.total.?);
    try t.expect(host.host);
    try t.expectEqual(100, constrained(host, 200, 100).available.?);
    try t.expectEqual(0, constrained(host, 200, 300).available.?);
    try t.expectEqual(host.available, constrained(host, 3000000, 1).available);
    try t.expectEqual(3000000, constrained(host, 3000000, 1).total.?);
    try t.expect(constrained(host, 100, null).available == null);
    try t.expect(meminfo("MemAvailable: 18446744073709551615 kB\n").available == null);
    try t.expectEqual(6 * 16384, pages(1, 2, 3, 16384).?);
    try t.expect(pages(1, 2, 3, std.math.maxInt(u64)) == null);
}

pub fn sample(io: Io) Memory {
    return switch (@import("builtin").os.tag) {
        .linux => linux(io),
        .macos => macos(),
        else => .{},
    };
}

fn read(io: Io, path: Text, buf: []u8) ?Text {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    // procfs reports size zero even for nonempty files.
    const n = f.readPositionalAll(io, buf, 0) catch return null;
    return if (n == buf.len) null else std.mem.trim(u8, buf[0..n], "\n");
}

fn number(text: Text) ?u64 {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseUnsigned(u64, text, 10) catch null;
}

fn meminfo(text: Text) Memory {
    var result: Memory = .{ .host = true };
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const key = fields.next() orelse continue;
        const n = number(fields.next() orelse continue) orelse continue;
        if (!std.mem.eql(u8, fields.next() orelse continue, "kB")) continue;
        const bytes = std.math.mul(u64, n, 1024) catch continue;
        if (std.mem.eql(u8, key, "MemAvailable:")) result.available = bytes;
        if (std.mem.eql(u8, key, "MemTotal:")) result.total = bytes;
    }
    return result;
}

fn constrained(host: Memory, limit: u64, used: ?u64) Memory {
    return .{
        .total = limit,
        .available = if (host.available != null and used != null) @min(host.available.?, limit -| used.?) else null,
    };
}

fn linux(io: Io) Memory {
    var info: [8192]u8 = undefined;
    const host = meminfo(read(io, "/proc/meminfo", &info) orelse "");
    var lines = std.mem.tokenizeScalar(u8, read(io, "/proc/self/cgroup", &info) orelse return host, '\n');
    while (lines.next()) |line| {
        var group = std.mem.cutPrefix(u8, line, "0::") orelse continue;
        if (!std.mem.startsWith(u8, group, "/") or std.mem.find(u8, group, "/../") != null or std.mem.endsWith(u8, group, "/..")) return host;
        var path: [4096]u8 = undefined;
        var buf: [64]u8 = undefined;
        // A service can be unlimited inside a constrained parent slice.
        var result = host;
        var remaining: u64 = std.math.maxInt(u64);
        for (0..64) |_| {
            const max_path = std.fmt.bufPrint(&path, "/sys/fs/cgroup{s}/memory.max", .{group}) catch return result;
            if (number(read(io, max_path, &buf) orelse "")) |limit| {
                const current_path = std.fmt.bufPrint(&path, "/sys/fs/cgroup{s}/memory.current", .{group}) catch return result;
                const used = number(read(io, current_path, &buf) orelse "");
                if (used == null) return constrained(host, limit, null);
                if (limit -| used.? <= remaining) {
                    remaining = limit -| used.?;
                    result = constrained(host, limit, used);
                }
            }
            group = Io.Dir.path.dirname(group) orelse break;
        }
        return result;
    }
    return host;
}

fn pages(free: u32, inactive: u32, purgeable: u32, size: u64) ?u64 {
    return std.math.mul(u64, @as(u64, free) + inactive + purgeable, size) catch null;
}

// Darwin's vm_statistics64_data_t prefix through revision 1. The count is
// in 32-bit integers, not bytes. Leave room for newer counters at the end.
const Vm = extern struct {
    free: u32,
    active: u32,
    inactive: u32,
    wired: u32,
    counters: [9]u64,
    purgeable: u32,
    tail: [41]u32,
};
extern "c" fn host_statistics64(host: u32, flavor: c_int, info: *Vm, count: *u32) c_int;

fn macos() Memory {
    const c = std.c;
    var result: Memory = .{};
    var total: u64 = undefined;
    var len: usize = @sizeOf(u64);
    if (c.sysctlbyname("hw.memsize", &total, &len, null, 0) == 0 and len == @sizeOf(u64)) result.total = total;
    const host = c.mach_host_self();
    defer _ = c.mach_port_deallocate(c.mach_task_self(), host);
    var size: u64 = undefined;
    var vm: Vm = undefined;
    var count: u32 = @sizeOf(Vm) / 4;
    const host_vm_info64 = 4;
    if (c._host_page_size(host, &size) == 0 and host_statistics64(host, host_vm_info64, &vm, &count) == 0 and count * 4 >= @offsetOf(Vm, "tail"))
        result.available = pages(vm.free, vm.inactive, vm.purgeable, size);
    return result;
}
