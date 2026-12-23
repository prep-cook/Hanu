const std = @import("std");
const owner = @import("ownership.zig");

test "owned accepts current user descriptors and rejects foreign or invalid descriptors" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "self", .{});
    defer file.close(t.io);
    try t.expect(owner.owned(tmp.dir.handle));
    try t.expect(owner.owned(file.handle));
    try t.expect(!owner.owned(-1));
    if (owner.euid() == 0) {
        const foreign = try tmp.dir.createDirPathOpen(t.io, "foreign", .{ .open_options = .{ .iterate = true } });
        defer foreign.close(t.io);
        try foreign.setOwner(t.io, 65534, null);
        try t.expect(!owner.owned(foreign.handle));
    } else {
        const root = try std.Io.Dir.openDirAbsolute(t.io, "/", .{});
        defer root.close(t.io);
        try t.expect(!owner.owned(root.handle));
    }
}
