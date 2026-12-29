//! Safe loader and containment validator for temporary Phase 3 `--prompt-overlay FILE`.

const std = @import("std");
const m = @import("hanu_model");
const Io = std.Io;
const posix = std.posix;
const A = std.mem.Allocator;

pub const Overlay = m.prompt_overlay.Overlay;
pub const Rule = m.prompt_overlay.Rule;
pub const profileHash = m.prompt_overlay.profileHash;
pub const max_bytes = m.prompt_overlay.max_bytes;
pub const advisory_text_bytes = m.prompt_overlay.advisory_text_bytes;

fn validatePath(raw_path: []const u8) !void {
    if (raw_path.len == 0) return error.UnsafePath;
    if (std.mem.findScalar(u8, raw_path, 0) != null) return error.UnsafePath;
    var parts = std.mem.splitScalar(u8, raw_path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
    }
    if (raw_path[raw_path.len - 1] == '/') return error.UnsafeFile;
}

fn isInside(root: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, root, "/");
    return path.len > base.len + 1 and std.mem.startsWith(u8, path, base) and path[base.len] == '/';
}

/// True when `raw_path` is relative or lexically traverses through `launch_real`
/// (including via a logical symlink alias such as `/tmp` -> `/private/tmp`).
fn mustStayInsideLaunch(io: Io, launch_real: []const u8, raw_path: []const u8) bool {
    if (!Io.Dir.path.isAbsolute(raw_path)) return true;
    var cur: ?[]const u8 = Io.Dir.path.dirname(raw_path);
    var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    while (cur) |dir_path| : (cur = Io.Dir.path.dirname(dir_path)) {
        if (std.mem.eql(u8, dir_path, launch_real)) return true;
        if (Io.Dir.realPathFileAbsolute(io, dir_path, &real_buf)) |n| {
            if (std.mem.eql(u8, real_buf[0..n], launch_real)) return true;
        } else |_| {}
        if (std.mem.eql(u8, dir_path, "/")) break;
    }
    return false;
}

/// Open, contain, read, strictly parse and compatibility-check a temporary prompt overlay file.
/// Never falls back to base on missing, unsafe, invalid, incompatible or mismatched overlays.
pub fn load(a: A, io: Io, project: Io.Dir, raw_path: []const u8, role: m.Role) !Overlay {
    try validatePath(raw_path);
    const launch_real = try project.realPathFileAlloc(io, ".", a);
    defer a.free(launch_real);

    const fd = posix.openat(project.handle, raw_path, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
        .NOCTTY = true,
    }, 0) catch |err| return switch (err) {
        error.SymLinkLoop, error.IsDir, error.NoDevice => error.UnsafeFile,
        else => err,
    };
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) return error.UnsafeFile;
    if (st.size > max_bytes) return error.OverlayTooLarge;

    if (mustStayInsideLaunch(io, launch_real, raw_path)) {
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const resolved = real_buf[0..try file.realPath(io, &real_buf)];
        if (!isInside(launch_real, resolved)) return error.UnsafeFile;
    }

    var buf: [max_bytes + 1]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    if (n > max_bytes) return error.OverlayTooLarge;
    const end = try file.stat(io);
    if (@as(u64, n) != st.size or end.size != st.size or !std.meta.eql(st.ctime, end.ctime)) return error.FileChanged;

    const ov = try m.prompt_overlay.parse(a, buf[0..n]);
    errdefer ov.deinit(a);
    try m.prompt_overlay.checkCompatibility(ov, role);
    return ov;
}

test "prompt_overlay.load accepts relative and external absolute regular files and checks compatibility" {
    const t = std.testing;
    var launch_dir = t.tmpDir(.{});
    defer launch_dir.cleanup();
    var external_dir = t.tmpDir(.{});
    defer external_dir.cleanup();

    const agent_json =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"Keep offline build rules.","evidence_refs":["fb-1"]}]}
    ;
    try launch_dir.dir.createDirPath(t.io, "sub");
    try launch_dir.dir.writeFile(t.io, .{ .sub_path = "sub/overlay.json", .data = agent_json });
    const ov = try load(t.allocator, t.io, launch_dir.dir, "sub/overlay.json", .agent);
    defer ov.deinit(t.allocator);
    try t.expectEqual(@as(u32, 1), ov.version);
    try t.expectEqual(@as(u32, 1), ov.base_prompt_version);
    try t.expectEqual(m.Role.agent, ov.role);
    try t.expectEqual(@as(usize, 1), ov.rules.len);
    try t.expectEqualStrings("r1", ov.rules[0].id);
    try t.expectEqualStrings("Keep offline build rules.", ov.rules[0].text);
    try t.expect(!ov.exceedsAdvisoryLimit());

    // Role mismatch fails strictly without falling back.
    try t.expectError(error.OverlayRoleMismatch, load(t.allocator, t.io, launch_dir.dir, "sub/overlay.json", .advisor));

    // Incompatible base_prompt_version fails strictly.
    try launch_dir.dir.writeFile(t.io, .{
        .sub_path = "old.json",
        .data = "{\"version\":1,\"base_prompt_version\":2,\"role\":\"agent\",\"rules\":[]}",
    });
    try t.expectError(error.IncompatibleOverlayVersion, load(t.allocator, t.io, launch_dir.dir, "old.json", .agent));

    // External absolute regular file outside launch dir is permitted (evaluator workflow).
    const advisor_json =
        \\{"version":1,"base_prompt_version":1,"role":"advisor","rules":[{"id":"adv-1","text":"Verify actual files."}]}
    ;
    try external_dir.dir.writeFile(t.io, .{ .sub_path = "candidate.json", .data = advisor_json });
    const ext_path = try external_dir.dir.realPathFileAlloc(t.io, "candidate.json", t.allocator);
    defer t.allocator.free(ext_path);
    const ext_ov = try load(t.allocator, t.io, launch_dir.dir, ext_path, .advisor);
    defer ext_ov.deinit(t.allocator);
    try t.expectEqual(m.Role.advisor, ext_ov.role);
    try t.expectEqualStrings("adv-1", ext_ov.rules[0].id);

    // Missing file fails strictly.
    try t.expectError(error.FileNotFound, load(t.allocator, t.io, launch_dir.dir, "missing.json", .agent));
}

test "prompt_overlay.load rejects unsafe paths, leaf symlinks, escaping dir symlinks, dirs, FIFOs and oversize files" {
    const t = std.testing;
    var launch_dir = t.tmpDir(.{});
    defer launch_dir.cleanup();
    var outside_dir = t.tmpDir(.{});
    defer outside_dir.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const valid_json = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}";
    try launch_dir.dir.writeFile(t.io, .{ .sub_path = "real.json", .data = valid_json });
    try outside_dir.dir.writeFile(t.io, .{ .sub_path = "secret.json", .data = valid_json });
    const outside_real = try outside_dir.dir.realPathFileAlloc(t.io, ".", a);
    const launch_real = try launch_dir.dir.realPathFileAlloc(t.io, ".", a);

    // Unsafe paths: empty, NUL, '..' components (relative or absolute).
    for ([_][]const u8{ "", "a\x00b", "..", "../real.json", "sub/../real.json", "/tmp/../real.json" }) |bad_path| {
        try t.expectError(error.UnsafePath, load(t.allocator, t.io, launch_dir.dir, bad_path, .agent));
    }

    // Leaf symlink inside launch dir and external absolute leaf symlink rejected via O_NOFOLLOW.
    try launch_dir.dir.symLink(t.io, "real.json", "leaf_link.json", .{});
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, "leaf_link.json", .agent));
    try outside_dir.dir.symLink(t.io, "secret.json", "ext_leaf.json", .{});
    const ext_leaf = try Io.Dir.path.join(a, &.{ outside_real, "ext_leaf.json" });
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, ext_leaf, .agent));

    // Escaping relative intermediate directory symlink rejected via open-FD realPath containment.
    try launch_dir.dir.symLink(t.io, outside_real, "escape_dir", .{});
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, "escape_dir/secret.json", .agent));

    // Escaping absolute path lexically inside launch_real (and via a symlink alias to launch_real) rejected.
    const abs_escape = try Io.Dir.path.join(a, &.{ launch_real, "escape_dir", "secret.json" });
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, abs_escape, .agent));
    try outside_dir.dir.symLink(t.io, launch_real, "launch_alias", .{});
    const alias_escape = try Io.Dir.path.join(a, &.{ outside_real, "launch_alias", "escape_dir", "secret.json" });
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, alias_escape, .agent));

    // Directory path rejected as non-regular file.
    try launch_dir.dir.createDirPath(t.io, "adir");
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, "adir", .agent));
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, "adir/", .agent));

    // FIFO rejected immediately without blocking (O_NONBLOCK + fstat kind check).
    const mkfifo = try std.process.run(a, t.io, .{ .argv = &.{ "mkfifo", "overlay.fifo" }, .cwd = .{ .dir = launch_dir.dir } });
    try t.expect(mkfifo.term == .exited and mkfifo.term.exited == 0);
    try t.expectError(error.UnsafeFile, load(t.allocator, t.io, launch_dir.dir, "overlay.fifo", .agent));

    // Oversize file (> 8192 bytes) rejected.
    const big = try a.alloc(u8, max_bytes + 1);
    @memset(big, ' ');
    try launch_dir.dir.writeFile(t.io, .{ .sub_path = "big.json", .data = big });
    try t.expectError(error.OverlayTooLarge, load(t.allocator, t.io, launch_dir.dir, "big.json", .agent));

    // Advisory oversize (2049 bytes of rule text) loads cleanly and flags exceedsAdvisoryLimit().
    const adv_text = try a.alloc(u8, advisory_text_bytes + 1);
    @memset(adv_text, 'a');
    const adv_json = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"big-rule\",\"text\":\"{s}\"}}]}}", .{adv_text});
    try launch_dir.dir.writeFile(t.io, .{ .sub_path = "advisory.json", .data = adv_json });
    const adv_ov = try load(t.allocator, t.io, launch_dir.dir, "advisory.json", .agent);
    defer adv_ov.deinit(t.allocator);
    try t.expect(adv_ov.exceedsAdvisoryLimit());
    try t.expectEqual(advisory_text_bytes + 1, adv_ov.textBytes());
}
