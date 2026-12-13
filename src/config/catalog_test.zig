//! Two distinct HTTP listeners. Observe real GET paths and headers, not an injected JSON provider.
const std = @import("std");
const t = std.testing;
const io = t.io;
const Io = std.Io;
const cache = @import("cache.zig");
const config = @import("config.zig");
const Text = []const u8;
const eq = std.mem.eql;
const gateway_secret = "test-gateway-marker";
const aa_secret = "test-aa-marker";
const Peer = struct {
    listener: Io.net.Server,
    aa: bool,
    fn init(aa: bool) !Peer {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try address.listen(io, .{}), .aa = aa };
    }
    fn url(p: *Peer, a: std.mem.Allocator) !Text {
        return a.print("http://127.0.0.1:{d}{s}", .{ p.listener.socket.address.getPort(), if (p.aa) "/free" else "/proxy/v1" });
    }
    fn serve(p: *Peer, n: usize, status: std.http.Status) !void {
        for (1..n + 1) |page| {
            const stream = try p.listener.accept(io);
            defer stream.close(io);
            var in: [4096]u8 = undefined;
            var out: [4096]u8 = undefined;
            var rd = stream.reader(io, &in);
            var wr = stream.writer(io, &out);
            var server = std.http.Server.init(&rd.interface, &wr.interface);
            var r = try server.receiveHead();
            try t.expect(r.head.method == .GET);
            var auth = false;
            var header = false;
            var key = false;
            var it = r.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                    try t.expect(!p.aa and eq(u8, h.value, "Bearer " ++ gateway_secret));
                    auth = true;
                }
                if (std.ascii.eqlIgnoreCase(h.name, "x-api-key")) {
                    try t.expect(p.aa and eq(u8, h.value, aa_secret));
                    key = true;
                }
                if (std.ascii.eqlIgnoreCase(h.name, "x-proxy")) {
                    try t.expect(!p.aa and eq(u8, h.value, "local"));
                    header = true;
                }
            }
            try t.expect(if (p.aa) key and !auth and !header else auth and header and !key);
            var buf: [2048]u8 = undefined;
            const body: Text = if (p.aa) blk: {
                var target: [64]u8 = undefined;
                try t.expectEqualStrings(try std.fmt.bufPrint(&target, "/free?page={d}", .{page}), r.head.target);
                const rows = [_]Text{
                    \\{"slug":"gpt-6-3-astra","name":"Astra (Max)","evaluations":{"artificial_analysis_intelligence_index":64,"artificial_analysis_coding_index":null},"performance_v3":{"mean_output_tokens_per_second":59},"artificial_analysis_intelligence_index_cost":{"cost_per_task":{"total_cost":6.13}}}
                    ,
                    \\{"slug":"gpt-6-3-astra-xhigh","name":"Astra (Xhigh)","pricing":{"price_1m_input_tokens":8}}
                    ,
                    \\{"slug":"gpt-6-1-terra-non-reasoning","name":"Terra (Non-reasoning)"}
                    ,
                    \\{"slug":"gpt-6-3-astra-mini","name":"Astra Mini"}
                };
                break :blk try std.fmt.bufPrint(&buf, "{{\"pagination\":{{\"page\":{d},\"page_size\":1,\"total_pages\":4,\"has_more\":{}}},\"data\":[{s}]}}", .{ page, page < 4, rows[page - 1] });
            } else if (eq(u8, r.head.target, "/proxy/v1/models"))
                \\{"data":[{"id":"gpt-6.3-astra","object":"model","created":123,"owned_by":"unit"},{"id":"gpt-6.1-terra"}]}
            else blk: {
                try t.expectEqualStrings("/proxy/v1/models/vendor%2Fm%3F%23%25", r.head.target);
                break :blk "{\"id\":\"vendor/m?#%\"}";
            };
            try r.respond(body, .{ .status = if (page == n) status else .ok, .keep_alive = false, .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/json; charset=utf-8" }, .{ .name = "Retry-After", .value = "120" } } });
        }
    }
    fn quiet(p: *Peer) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = p.listener.socket.handle, .events = std.posix.POLL.IN }};
        try t.expectEqual(0, try std.posix.poll(&fds, 0));
    }
};

fn collect(a: std.mem.Allocator, input: cache.Input, g: *Peer, aa: *Peer, gets: usize, gs: std.http.Status, pages: usize, status: std.http.Status) !cache.Result {
    var first = try io.concurrent(Peer.serve, .{ g, gets, gs });
    defer _ = first.cancel(io) catch {};
    var second = try io.concurrent(Peer.serve, .{ aa, pages, status });
    defer _ = second.cancel(io) catch {};
    const result = try cache.collect(a, io, input);
    // Cancel also joins: a missing connection must fail the test rather than hanging it.
    try first.cancel(io);
    try second.cancel(io);
    try g.quiet();
    try aa.quiet();
    return result;
}

test "dual loopback catalog: exact GETs, disjoint credentials, hot cache, failure cooldown, and base isolation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const base = try g.url(a);
    var in: cache.Input = .{ .path = try a.print("{s}/.cache/hanu", .{home}), .base = base, .aa_url = try aa.url(a), .headers = &.{.{ .name = "x-proxy", .value = "local" }}, .query = .{}, .directory = .empty, .gateway_key = gateway_secret, .aa_key = aa_secret, .now = 100000 };
    const first = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    try t.expect(first.gateway_status.state == .fresh and first.aa_status.state == .fresh);
    try t.expectEqual(4, first.aa.variants.len);
    try t.expect(first.aa.variants[0].iq == 64 and first.aa.variants[0].coding == null and first.aa.variants[0].usd_per_task == 6.13 and first.aa.variants[0].tokens_per_s == 59);
    try t.expect(first.aa.variants[1].input == 8);
    const name = ".cache/hanu/models-cache.json";
    const file = try tmp.dir.openFile(io, name, .{});
    defer file.close(io);
    const st = try file.stat(io);
    try t.expectEqual(0o600, st.permissions.toMode() & 0o777);
    const raw = try tmp.dir.readFileAlloc(io, name, a, .unlimited);
    for ([_]Text{ gateway_secret, aa_secret, "x-proxy", base }) |marker| try t.expect(std.mem.find(u8, raw, marker) == null);
    in.query.id = "gpt-6.3-astra";
    in.now += 3599;
    const hot = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expectEqual(4, hot.aa.variants.len);
    try t.expectEqual(100000, hot.gateway_status.fetched_at.?);
    in.query.id = "vendor/m?#%";
    const detail = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    try t.expectEqualStrings(in.query.id.?, detail.gateway.details[0].id);
    try t.expectEqual(100000, detail.gateway.list.?.fetched_at);
    try t.expect(st.inode != (try tmp.dir.statFile(io, name, .{})).inode);
    in.query = .{};
    in.now += 1;
    _ = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    in.query.refresh = true;
    in.now += 1;
    const partial = try collect(a, in, &g, &aa, 1, .ok, 3, .too_many_requests);
    try t.expectEqual(in.now, partial.gateway.list.?.fetched_at);
    try t.expect(partial.aa_status.reason == .rate_limited and partial.aa.fetched_at == 100000 and partial.aa.variants.len == 4);
    try t.expectEqual(in.now + 120, partial.aa.retry_at);
    in.now += 1;
    const denied = try collect(a, in, &g, &aa, 1, .forbidden, 0, .ok);
    try t.expect(denied.gateway_status.reason == .denied and denied.aa_status.reason == .rate_limited);
    try t.expectEqual(partial.gateway.list.?.fetched_at, denied.gateway.list.?.fetched_at);
    in.now += 120;
    const reverse = try collect(a, in, &g, &aa, 1, .forbidden, 4, .ok);
    try t.expectEqual(in.now, reverse.aa.fetched_at.?);
    try t.expectEqual(partial.gateway.list.?.fetched_at, reverse.gateway.list.?.fetched_at);
    in.now += 86400;
    in.query = .{ .offline = true };
    const offline = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(offline.gateway_status.state == .stale and offline.aa_status.state == .stale);
    in.base = try a.print("{s}/other", .{base});
    const other = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(other.gateway.list == null and other.aa.variants.len == 4);
    in.base = base;
    in.now = 99000;
    const future = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(future.gateway_status.state == .stale and future.aa_status.state == .stale);
    in.query = .{};
    const held = try tmp.dir.openFile(io, ".cache/hanu/models-cache.lock", .{ .lock = .exclusive });
    const busy = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    held.close(io);
    try t.expect(busy.warnings.len == 1 and busy.warnings[0] == .refresh_in_progress);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "broken" });
    const repaired = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    try t.expect(repaired.warnings[0] == .cache_invalid and repaired.aa.pages == 4);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);
    try env.put("HANU_MODEL", "never-filter-by-this");
    try env.put("HANU_BASE_URL", base);
    try env.put("HANU_API_KEY", gateway_secret);
    try env.put(config.default_aa_env, aa_secret);
    const cfg = try config.load(a, io, tmp.dir, &env, &.{});
    var out: Io.Writer.Allocating = .init(a);
    try t.expectEqual(0, try config.models.run(a, io, cfg, &env, .{ .offline = true, .json = true }, &out.writer));
    for ([_]Text{ gateway_secret, aa_secret, "astra-mini" }) |marker| try t.expect(std.mem.find(u8, out.written(), marker) == null);
    for ([_]Text{ "\"level\":\"max\"", "\"level\":\"none\"", "\"supported\":null", "\"context_window\":null" }) |value| try t.expect(std.mem.find(u8, out.written(), value) != null);
    try g.quiet();
    try aa.quiet();
}
