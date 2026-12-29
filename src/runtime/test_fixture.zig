//! Shared runtime test sessions and scripted loopback SSE responses. Tests only.

const std = @import("std");
const m = @import("hanu_model");
const provider = @import("hanu_provider");
const Runtime = @import("engine.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub const project_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

pub const TestEnv = struct {
    tmp: std.testing.TmpDir,
    data_root_path: [:0]u8,
    session_dir: Io.Dir,
    base: std.process.Environ.Map,
    cwd: [:0]u8,

    pub fn init(a: A, io: Io, sid: []const u8) !TestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const data_dir = try tmp.dir.createDirPathOpen(io, "data", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        defer data_dir.close(io);
        const data_root_path = try tmp.dir.realPathFileAlloc(io, "data", a);
        errdefer a.free(data_root_path);
        const rel_session = try std.fmt.allocPrint(a, "data/sessions/{s}/{s}", .{ project_key, sid });
        defer a.free(rel_session);
        const session_dir = try tmp.dir.createDirPathOpen(io, rel_session, .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
        errdefer session_dir.close(io);
        const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(cwd);
        var base = std.process.Environ.Map.init(a);
        errdefer base.deinit();
        if (std.testing.environ.getPosix("PATH")) |path| try base.put("PATH", path);
        return .{
            .tmp = tmp,
            .data_root_path = data_root_path,
            .session_dir = session_dir,
            .base = base,
            .cwd = cwd,
        };
    }

    pub fn deinit(e: *TestEnv, a: A, io: Io) void {
        e.base.deinit();
        e.session_dir.close(io);
        a.free(e.data_root_path);
        a.free(e.cwd);
        e.tmp.cleanup();
    }

    pub fn options(e: *const TestEnv, url: []const u8, sid: []const u8, purpose: m.RunPurpose) Runtime.Options {
        return .{
            .model = "openai/gpt-test",
            .provider_name = "openai",
            .session_id = sid,
            .data_root = e.data_root_path,
            .project_key = project_key,
            .base_url = provider.transport.baseUrl(url),
            .run_purpose = purpose,
            .link = .{
                .mode = .sse,
                .url = url,
                .key = "sk-secret-fixture-key",
                .policy = .{ .max_attempts = 1 },
            },
        };
    }
};

pub const PeerScript = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    /// If non-null, write `body` in raw SSE chunk 1, wait on `gate`, then write `tail` (or close if `tail == null`).
    gate: ?*Io.Event = null,
    entered: ?*Io.Event = null,
    tail: ?[]const u8 = null,
};

pub fn serveScript(listener: *Io.net.Server, a: A, script: PeerScript) !void {
    const t = std.testing;
    const stream = try listener.accept(t.io);
    defer stream.close(t.io);
    var in: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    var reader = stream.reader(t.io, &in);
    var writer = stream.writer(t.io, &out);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    _ = try request.readerExpectNone(&.{}).allocRemaining(a, .limited(2 * 1024 * 1024));
    if (script.status != .ok) {
        if (script.entered) |ev| ev.set(t.io);
        if (script.gate) |ev| ev.wait(t.io) catch return;
        const err_body = if (script.body.len != 0) script.body else "{\"error\":{\"code\":\"server_error\"}}";
        try request.respond(err_body, .{ .status = script.status, .keep_alive = false });
        return;
    }
    if (script.gate == null) {
        try request.respond(script.body, .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/event-stream" }},
        });
        return;
    }
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
    try writer.interface.writeAll(script.body);
    try writer.interface.flush();
    if (script.entered) |ev| ev.set(t.io);
    script.gate.?.wait(t.io) catch return;
    if (script.tail) |tail| {
        try writer.interface.writeAll(tail);
        try writer.interface.flush();
    }
}

pub fn serveScripts(listener: *Io.net.Server, a: A, scripts: []const PeerScript) !void {
    for (scripts) |script| try serveScript(listener, a, script);
}
