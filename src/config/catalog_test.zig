//! Two distinct HTTP listeners. Observe real GET paths and headers, not an injected JSON provider.

const std = @import("std");
const t = std.testing;
const io = t.io;
const Io = std.Io;
const cache = @import("cache.zig");
const catalog = @import("hanu_provider").catalog;
const config = @import("config.zig");

const Text = []const u8;
const eq = std.mem.eql;
const gateway_secret = "test-gateway-marker";
const aa_secret = "test-aa-marker";

const Reply = struct {
    target: Text,
    body: Text = "{}",
    headers: ?Text = null,
    slow: enum { no, head, body } = .no,
};

const Peer = struct {
    script: []const Reply = &.{},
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
            if (p.script.len != 0) {
                const step = p.script[page - 1];
                try t.expectEqualStrings(step.target, r.head.target);
                if (step.slow != .head) {
                    if (step.headers) |headers| {
                        try wr.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n{s}\r\n{s}", .{ headers, step.body });
                        try wr.interface.flush();
                    } else try r.respond(step.body, .{
                        .status = status,
                        .keep_alive = false,
                        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
                    });
                }
                if (step.slow != .no) {
                    io.sleep(.fromSeconds(15), .awake) catch |err| if (err != error.Canceled) return err;
                }
                continue;
            }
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
            try r.respond(body, .{
                .status = if (page == n) status else .ok,
                .keep_alive = false,
                .extra_headers = &.{ .{ .name = "Content-Type", .value = "application/json; charset=utf-8" }, .{ .name = "Retry-After", .value = "120" } },
            });
        }
    }

    fn quiet(p: *Peer) !void {
        var fds = [_]std.posix.pollfd{.{ .fd = p.listener.socket.handle, .events = std.posix.POLL.IN }};
        try t.expectEqual(0, try std.posix.poll(&fds, 0));
    }
};

fn collect(a: std.mem.Allocator, input: config.catalog.Input, g: *Peer, aa: *Peer, gets: usize, gs: std.http.Status, pages: usize, status: std.http.Status) !config.catalog.Result {
    var first = try io.concurrent(Peer.serve, .{ g, gets, gs });
    defer _ = first.cancel(io) catch {};
    var second = try io.concurrent(Peer.serve, .{ aa, pages, status });
    defer _ = second.cancel(io) catch {};
    const result = try config.catalog.collect(t.allocator, a, io, input);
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
    var in: config.catalog.Input = .{
        .path = .{ .root = home, .relative = ".cache/hanu" },
        .base = base,
        .aa_url = try aa.url(a),
        .user_agent = "hanu/test",
        .headers = &.{.{ .name = "x-proxy", .value = "local" }},
        .query = .{},
        .directory = .empty,
        .gateway_key = gateway_secret,
        .aa_key = aa_secret,
    };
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
    try t.expect(cache.fresh(100000 + 3599, 100000, cache.gateway_ttl));
    try t.expect(!cache.fresh(100000 + 3600, 100000, cache.gateway_ttl));
    const hot = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expectEqual(4, hot.aa.variants.len);
    try t.expectEqual(first.gateway.listTime(), hot.gateway_status.fetched_at);
    in.query.id = "vendor/m?#%";
    const detail = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    try t.expectEqualStrings(in.query.id.?, detail.gateway.details[0].id);
    try t.expectEqual(first.gateway.listTime(), detail.gateway.listTime());
    try t.expect(st.inode != (try tmp.dir.statFile(io, name, .{})).inode);
    in.query = .{};
    var gw = detail.gateway;
    var disk = cache.Disk{ .gateways = (&gw)[0..1], .aa = detail.aa };
    gw.list.?.fetched_at -= 3600;
    disk.aa.fetched_at.? -= 120;
    try seed(tmp.dir, a, disk);
    _ = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    in.query.refresh = true;
    const partial = try collect(a, in, &g, &aa, 1, .ok, 3, .too_many_requests);
    try t.expect(partial.gateway.list.?.fetched_at >= first.now and partial.gateway.details.len == 0);
    try t.expect(partial.aa_status.reason == .rate_limited and partial.aa.fetched_at == disk.aa.fetched_at and partial.aa.variants.len == 4);
    try t.expect(partial.aa_status.refresh_failed and partial.aa_status.age_s.? >= 120);
    try t.expect(partial.aa.retry_at >= partial.gateway.list.?.fetched_at + 120 and partial.aa.retry_at <= partial.now + 120);
    const denied = try collect(a, in, &g, &aa, 1, .forbidden, 0, .ok);
    try t.expect(denied.gateway_status.reason == .denied and denied.aa_status.reason == .rate_limited);
    try t.expectEqual(partial.gateway.list.?.fetched_at, denied.gateway.list.?.fetched_at);
    try t.expect(denied.gateway_status.refresh_failed and denied.aa_status.refresh_failed);
    gw = denied.gateway;
    disk.aa = denied.aa;
    disk.aa.retry_at = denied.now;
    try seed(tmp.dir, a, disk);
    const reverse = try collect(a, in, &g, &aa, 1, .forbidden, 4, .ok);
    try t.expect(reverse.aa.fetched_at.? >= denied.now);
    try t.expectEqual(partial.gateway.list.?.fetched_at, reverse.gateway.list.?.fetched_at);
    gw = reverse.gateway;
    disk.aa = reverse.aa;
    gw.retry_at = 0;
    gw.list.?.fetched_at -= 86400;
    disk.aa.fetched_at.? -= 86400;
    try seed(tmp.dir, a, disk);
    in.query = .{ .offline = true };
    const offline = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(offline.gateway_status.state == .stale and offline.aa_status.state == .stale);
    in.base = try a.print("{s}/other", .{base});
    const other = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(other.gateway.list == null and other.aa.variants.len == 4);
    in.base = base;
    gw.list.?.fetched_at = reverse.now + 600;
    disk.aa.fetched_at = reverse.now + 600;
    try seed(tmp.dir, a, disk);
    const future = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(future.gateway_status.state == .stale and future.aa_status.state == .stale);
    in.query = .{};
    const held = try tmp.dir.openFile(io, ".cache/hanu/models-cache.lock", .{ .mode = .read_write, .lock = .exclusive });
    const busy = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    held.close(io);
    try t.expect(busy.warnings.len == 1 and busy.warnings[0] == .refresh_in_progress);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "broken" });
    const repaired = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    try t.expect(repaired.warnings[0] == .cache_invalid and repaired.aa.pages == 4);
    // A route failure in the gateway list invalidates even a fresh list, but not AA.
    var obsolete = repaired.gateway;
    obsolete.reason = .detail_unavailable;
    obsolete.retry_at = repaired.now + 300;
    try seed(tmp.dir, a, cache.Disk{ .gateways = &.{obsolete}, .aa = repaired.aa });
    const refetched = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    try t.expectEqualSlices(cache.Warning, &.{.cache_invalid}, refetched.warnings);
    try t.expect(refetched.gateway_status.state == .fresh and refetched.gateway.reason == null);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);
    try env.put("HANU_MODEL", "never-filter-by-this");
    try env.put("HANU_BASE_URL", base);
    try env.put("HANU_API_KEY", gateway_secret);
    try env.put(config.schema.default_aa_env, aa_secret);
    const route = try config.gateway(a, io, tmp.dir, &env, &.{}, .models, false);
    var out: Io.Writer.Allocating = .init(a);
    const r = try config.catalog.report(t.allocator, io, route, .{ .offline = true }, "hanu/test");
    defer r.arena.deinit();
    try t.expectEqual(0, r.code());
    try r.writeJson(&out.writer, r.rows);
    for ([_]Text{ gateway_secret, aa_secret, "astra-mini" }) |marker| try t.expect(std.mem.find(u8, out.written(), marker) == null);
    for ([_]Text{ "\"level\":\"max\"", "\"level\":\"none\"", "\"supported\":null", "\"context_window\":null" }) |value| try t.expect(std.mem.find(u8, out.written(), value) != null);
    try g.quiet();
    try aa.quiet();
}

fn seed(dir: Io.Dir, a: std.mem.Allocator, disk: anytype) !void {
    const file = try dir.createFile(io, ".cache/hanu/models-cache.json", .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(a, disk, .{}));
}

const list_path = "/proxy/v1/models";
const first_page = "/free?page=1";
const page1 = "{\"pagination\":{\"page\":1,\"page_size\":1,\"total_pages\":2,\"has_more\":true},\"data\":[{\"slug\":\"m\",\"name\":\"M\"}]}";
const page2 = "{\"pagination\":{\"page\":2,\"page_size\":1,\"total_pages\":2,\"has_more\":false},\"data\":";
const model = "{\"slug\":\"n\",\"name\":\"N\"}";
const empty_list = "{\"data\":[]}";

fn peerInput(a: std.mem.Allocator, dir: Io.Dir, g: *Peer, aa: *Peer) !config.catalog.Input {
    return .{
        .path = .{ .root = try dir.realPathFileAlloc(io, ".", a), .relative = ".cache/hanu" },
        .base = try g.url(a),
        .aa_url = try aa.url(a),
        .user_agent = "hanu/test",
        .headers = &.{.{ .name = "x-proxy", .value = "local" }},
        .query = .{},
        .directory = .empty,
        .gateway_key = gateway_secret,
        .aa_key = aa_secret,
    };
}

test "the gateway's limits and levels show under each name, and a bad value costs no list" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    in.aa_key = "";
    const Case = struct { fields: Text, window: ?u64 = null, output: ?u64 = null, efforts: ?[]const config.models.Effort = null };
    const cases = [_]Case{
        .{ .fields = "\"context_length\":272000,\"max_completion_tokens\":128000,\"thinking\":{\"levels\":[\"high\",\"low\",\"low\",\"persistent\",7]}", .window = 272000, .output = 128000, .efforts = &.{ .low, .high } },
        .{ .fields = "\"inputTokenLimit\":1048576,\"outputTokenLimit\":65536", .window = 1048576, .output = 65536 },
        .{ .fields = "\"max_model_len\":32768", .window = 32768 },
        .{ .fields = "\"max_model_len\":4,\"inputTokenLimit\":3,\"context_length\":2,\"max_input_tokens\":1", .window = 1 },
        .{ .fields = "\"max_input_tokens\":0,\"context_length\":9000", .window = 9000 },
        .{ .fields = "\"capabilities\":{\"effort\":{\"supported\":true,\"max\":{\"supported\":true},\"xhigh\":{\"supported\":false},\"high\":null}}", .efforts = &.{.max} },
        .{ .fields = "\"context_length\":\"128k\",\"max_completion_tokens\":-1,\"thinking\":{\"levels\":\"high\"},\"capabilities\":[]" },
        .{ .fields = "\"context_length\":4294967296,\"max_completion_tokens\":1.5,\"thinking\":{\"levels\":[]}" },
    };
    var body: Io.Writer.Allocating = .init(a);
    try body.writer.writeAll("{\"data\":[{\"id\":\"own\",\"thinking\":{\"levels\":[\"max\"]}}");
    for (cases, 0..) |c, i| try body.writer.print(",{{\"id\":\"m{d}\",{s}}}", .{ i, c.fields });
    try body.writer.writeAll("]}");
    g.script = &.{.{ .target = list_path, .body = body.written() }};
    _ = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);

    // What a later command reads back from the cache. The catalog's own levels win.
    try tmp.dir.createDirPath(io, ".hanu");
    try tmp.dir.writeFile(io, .{ .sub_path = ".hanu/models.json", .data = "{\"version\":1,\"models\":{\"own\":{\"efforts\":[\"low\"]}}}" });
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, ".", a));
    try env.put("HANU_BASE_URL", in.base);
    const route = try config.gateway(a, io, tmp.dir, &env, &.{}, .models, false);
    const r = try config.catalog.report(t.allocator, io, route, .{ .offline = true }, "hanu/test");
    defer r.arena.deinit();
    try t.expectEqual(0, r.warnings.len);
    try t.expectEqual(cases.len + 1, r.rows.len);
    for (r.rows[0..cases.len], cases) |row, c| {
        errdefer std.debug.print("{s}\n", .{c.fields});
        try t.expectEqual(c.window, row.max_input_tokens);
        try t.expectEqual(c.output, row.max_tokens);
        try t.expectEqualDeep(c.efforts, row.efforts);
        // Nothing a launch would use, and nothing attributed to a file.
        try t.expect(row.context_window == null and row.field_sources.efforts == null);
    }
    try t.expectEqualSlices(config.models.Effort, &.{.low}, r.rows[cases.len].efforts.?);
    // The observed levels restrict no launch.
    try t.expectEqualStrings("xhigh", (try config.resolve(a, io, tmp.dir, &env, &.{ "--model", "m0", "--effort", "xhigh" }, .run)).settings.reasoning_effort);
}

test "listing one gateway keeps the windows of another, and listing it again replaces only its own" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var first = try Peer.init(false);
    defer first.listener.deinit(io);
    var second = try Peer.init(false);
    defer second.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &first, &aa);
    in.aa_key = "";
    in.query.refresh = true;
    const bases = [_]Text{ in.base, try second.url(a) };
    const Step = struct { peer: usize, status: std.http.Status = .ok, body: Text = "{}", want: [2][2]?u64 };
    for ([_]Step{
        .{ .peer = 0, .body = "{\"data\":[{\"id\":\"m\",\"context_length\":1000},{\"id\":\"n\",\"context_length\":1001}]}", .want = .{ .{ 1000, 1001 }, .{ null, null } } },
        .{ .peer = 1, .body = "{\"data\":[{\"id\":\"m\",\"context_length\":2000}]}", .want = .{ .{ 1000, 1001 }, .{ 2000, null } } },
        .{ .peer = 0, .body = "{\"data\":[{\"id\":\"m\",\"context_length\":3000}]}", .want = .{ .{ 3000, null }, .{ 2000, null } } },
        .{ .peer = 1, .status = .internal_server_error, .want = .{ .{ 3000, null }, .{ 2000, null } } },
    }) |step| {
        const peer = ([_]*Peer{ &first, &second })[step.peer];
        peer.script = &.{.{ .target = list_path, .body = step.body }};
        in.base = bases[step.peer];
        const r = try collect(a, in, peer, &aa, 1, step.status, 0, .ok);
        try t.expectEqual(0, r.warnings.len);
        for (bases, step.want) |base, want| {
            const seen = try config.catalog.cached(a, io, in.path, base);
            for ([_]Text{ "m", "n" }, want) |id, window| try t.expectEqual(window, config.catalog.reported(io, seen, id).max_input_tokens);
        }
    }
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    tx.load(a, io, in.path);
    try t.expectEqual(2, tx.disk.gateways.len);
}

test "the saved gateways are bounded by count and size, and the one stored longest ago goes first" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    in.aa_key = "";
    var keys: [cache.max_gateways + 1]Text = undefined;
    for (&keys, 0..) |*key, i| key.* = try cache.baseKey(a, try a.print("https://gateway-{d}.test/v1", .{i}));
    var disk: cache.Disk = .{};
    for (keys[0..cache.max_gateways]) |key| disk.gateways = try cache.put(a, disk.gateways, .{ .base_key = key, .list = .{ .fetched_at = 1, .rows = &.{} } });
    disk.gateways = try cache.put(a, disk.gateways, .{ .base_key = keys[0], .list = .{ .fetched_at = 2, .rows = &.{} } });
    try t.expectEqual(cache.max_gateways, disk.gateways.len);
    _ = try tmp.dir.createDirPathStatus(io, ".cache/hanu", .fromMode(0o700));
    try seed(tmp.dir, a, disk);

    // A gateway that fails takes no place from one that answered.
    _ = try collect(a, in, &g, &aa, 1, .internal_server_error, 0, .ok);
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    tx.load(a, io, in.path);
    try t.expectEqualDeep(disk, tx.disk);

    disk.gateways = try cache.put(a, disk.gateways, .{ .base_key = keys[cache.max_gateways], .list = .{ .fetched_at = 3, .rows = &.{} } });
    disk = try store(a, in, disk);
    try t.expectEqual(cache.max_gateways, disk.gateways.len);
    for (keys, 0..) |key, i| try t.expectEqual(i != 1, cache.visible(disk, key).list != null);

    // Each list is about 1 MiB, so they do not all fit in the file.
    const rows = try a.alloc(catalog.Model, 4096);
    for (rows, 0..) |*row, i| row.* = .{ .id = try a.print("model-{d}", .{i}), .owned_by = &@as([200]u8, @splat('o')) };
    for (keys[0..cache.max_gateways]) |key| disk.gateways = try cache.put(a, disk.gateways, .{ .base_key = key, .list = .{ .fetched_at = 4, .rows = rows } });
    const saved = (try store(a, in, disk)).gateways;
    try t.expect(saved.len > 1 and saved.len < cache.max_gateways);
    try t.expectEqualDeep(disk.gateways[0..saved.len], saved);
}

/// What the file holds after a successful query left `disk`.
fn store(a: std.mem.Allocator, in: config.catalog.Input, disk: cache.Disk) !cache.Disk {
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    try tx.prepare(a, io, in.path);
    tx.disk = disk;
    try tx.publish(a, io, disk);
    tx.load(a, io, in.path);
    try t.expect(!tx.invalid);
    return tx.disk;
}

test "a failed query is not stored when the file has no room for it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    in.aa_key = "";
    in.query.refresh = true;
    const known = in.base;
    const fresh = try a.print("{s}/other", .{known});

    // Ten bytes short of the limit, less than a failure takes.
    const rows = try a.alloc(catalog.Model, 4096);
    for (rows, 0..) |*row, i| row.* = .{ .id = try a.print("model-{d:0>4}", .{i}), .owned_by = &@as([256]u8, @splat('o')) };
    const last = try a.dupe(catalog.Model, rows);
    var gateways: [cache.max_gateways]cache.Gateway = undefined;
    for (&gateways, 0..) |*item, i| item.* = .{
        .base_key = try cache.baseKey(a, if (i == 1) known else try a.print("https://gateway-{d}.test/v1", .{i})),
        .list = .{ .fetched_at = 1, .rows = rows },
    };
    const target = 8 * 1024 * 1024 - 10;
    var n: usize = 2;
    while (try size(a, gateways[0..n]) < target) n += 1;
    try t.expect(n < cache.max_gateways);
    const oldest = &gateways[n - 1].list.?;
    const full = try size(a, gateways[0..n]);
    oldest.rows = last[0 .. last.len - 1];
    const each = full - try size(a, gateways[0..n]);
    oldest.rows = last[0 .. last.len - (full - target) / each];
    var rest = (full - target) % each;
    for (last) |*row| {
        const cut = @min(rest, 256);
        row.owned_by = row.owned_by.?[cut..];
        rest -= cut;
    }
    try t.expectEqual(target, try size(a, gateways[0..n]));
    _ = try tmp.dir.createDirPathStatus(io, ".cache/hanu", .fromMode(0o700));
    try seed(tmp.dir, a, cache.Disk{ .gateways = gateways[0..n] });
    const name = ".cache/hanu/models-cache.json";
    const before = try tmp.dir.readFileAlloc(io, name, a, .unlimited);
    for ([_]Text{ fresh, known }, [_]Text{ "/proxy/v1/other/models", list_path }) |base, path| {
        in.base = base;
        g.script = &.{.{ .target = path }};
        const r = try collect(a, in, &g, &aa, 1, .internal_server_error, 0, .ok);
        try t.expect(r.gateway_status.reason == .server_error and r.warnings.len == 0);
        try t.expect(eq(u8, before, try tmp.dir.readFileAlloc(io, name, a, .unlimited)));
    }
}

fn size(a: std.mem.Allocator, gateways: []const cache.Gateway) !usize {
    return (try std.json.Stringify.valueAlloc(a, cache.Disk{ .gateways = gateways }, .{})).len;
}

test "a file in another format counts as missing, and one gateway twice as damaged" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    const good = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    in.query.offline = true;
    try seed(tmp.dir, a, .{ .version = 1, .gateway = good.gateway, .aa = good.aa });
    const old = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(old.warnings.len == 0 and old.gateway.list == null and old.aa.fetched_at == null);
    try seed(tmp.dir, a, cache.Disk{ .gateways = &.{ good.gateway, good.gateway }, .aa = good.aa });
    const twice = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expectEqualSlices(cache.Warning, &.{.cache_invalid}, twice.warnings);
    try t.expect(twice.gateway.list == null);
}

test "short Content-Length with valid JSON cannot publish an empty gateway list" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    in.aa_key = "";
    const good = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    in.query.id = "vendor/m?#%";
    _ = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    in.query = .{ .refresh = true };
    for ([_]Reply{
        .{ .target = list_path, .headers = "Content-Length: 12\r\n", .body = empty_list },
        .{ .target = list_path, .headers = "Content-Length: 2097153\r\n", .body = empty_list },
        .{ .target = list_path, .body = "{\"data\":[],\"has_more\":\"true\"}" },
        .{ .target = list_path, .body = "{\"data\":[],\"has_more\":null}" },
        .{ .target = list_path, .body = "{\"data\":[{\"id\":\"M\\u00a0N\"}]}" },
    }) |reply| {
        g.script = &.{reply};
        const fail = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
        try t.expect(fail.gateway_status.refresh_failed);
        try t.expectEqualDeep(good.gateway.list, fail.gateway.list);
        try t.expectEqual(1, fail.gateway.details.len);
    }
    g.script = &.{.{ .target = list_path, .body = empty_list }};
    const redirect = try collect(a, in, &g, &aa, 1, .found, 0, .ok);
    try t.expect(redirect.gateway_status.refresh_failed);
    try t.expectEqualDeep(good.gateway.list, redirect.gateway.list);
    for ([_]Reply{
        .{ .target = list_path, .headers = "", .body = empty_list },
        .{
            .target = list_path,
            .headers = "Transfer-Encoding: chunked\r\n",
            .body = "b\r\n" ++ empty_list ++ "\r\n0\r\n\r\n",
        },
    }) |reply| {
        g.script = &.{reply};
        const ok = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
        try t.expect(!ok.gateway_status.refresh_failed and ok.gateway.list.?.rows.len == 0 and ok.gateway.details.len == 0);
    }
}

test "AA pages reject changing shape, wrong number, repeated projection and typed containers atomically" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    const good = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    in.query.refresh = true;
    in.gateway_key = "";
    for ([_]Text{
        page2 ++ "{\"models\":[" ++ model ++ "]}}",
        "{\"pagination\":{\"page\":1,\"page_size\":1,\"total_pages\":2,\"has_more\":false},\"data\":[" ++ model ++ "]}",
        page2 ++ "[{\"slug\":\"m\",\"name\":\"M\"}]}",
        page2 ++ "[]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"model_creator\":[]}]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"pricing\":[]}]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"evaluations\":false}]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"performance_v3\":7}]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"artificial_analysis_intelligence_index_cost\":[]}]}",
        page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"artificial_analysis_intelligence_index_cost\":{\"cost_per_task\":false}}]}",
    }) |body| {
        aa.script = &.{ .{ .target = first_page, .body = page1 }, .{ .target = "/free?page=2", .body = body } };
        const fail = try collect(a, in, &g, &aa, 0, .ok, 2, .ok);
        try t.expect(fail.aa_status.refresh_failed);
        try t.expectEqual(good.aa.fetched_at, fail.aa.fetched_at);
        try t.expectEqualDeep(good.aa.variants, fail.aa.variants);
    }
    aa.script = &.{ .{ .target = first_page, .body = page1 }, .{ .target = "/free?page=2", .body = page2 ++ "[{\"slug\":\"n\",\"name\":\"N\",\"pricing\":null}]}" } };
    const after = try collect(a, in, &g, &aa, 0, .ok, 2, .ok);
    try t.expect(!after.aa_status.refresh_failed and after.aa.variants.len == 2);
}

test "catalog rejects empty credentials before either GET" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var failure: catalog.Failure = .{};
    const auth: catalog.GatewayAuth = .{ .api = .messages, .key = "", .headers = &.{} };
    try t.expectError(error.InvalidCredential, catalog.gateway(t.allocator, ar.allocator(), io, "invalid", null, .all, auth, "hanu/test", &failure));
    try t.expectError(error.InvalidCredential, catalog.artificialAnalysis(t.allocator, ar.allocator(), io, "invalid", "", "hanu/test", &failure));
}

test "catalog frees each AA page before fetching the next, retaining only decoded rows" {
    const page_size = 512 * 1024;
    // Count returns to zero after a full body. Freeing everything just once on
    // return, or bypassing the supplied gpa, cannot satisfy this check.
    const Meter = struct {
        live: usize = 0,
        peak: usize = 0,
        released: usize = 0,

        fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = t.allocator.rawAlloc(n, alignment, ra) orelse return null;
            self.live += n;
            self.peak = @max(self.peak, self.live);
            return ptr;
        }

        fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            t.allocator.rawFree(mem, alignment, ra);
            self.live -= mem.len;
            if (self.live == 0) {
                if (self.peak >= page_size) self.released += 1;
                self.peak = 0;
            }
        }
    };
    var meter: Meter = .{};
    const A = std.mem.Allocator;
    const gpa: A = .{ .ptr = &meter, .vtable = &.{ .alloc = Meter.alloc, .free = Meter.free, .resize = A.noResize, .remap = A.noRemap } };
    var fixtures = std.heap.ArenaAllocator.init(t.allocator);
    defer fixtures.deinit();
    const a = fixtures.allocator();
    var script: [8]Reply = undefined;
    for (&script, 1..) |*step, page| {
        const body = try a.alloc(u8, page_size);
        const json = try std.fmt.bufPrint(body,
            \\{{"pagination":{{"page":{d},"page_size":1,"total_pages":8,"has_more":{}}},"data":[{{"slug":"m{d}","name":"M"}}]}}
        , .{ page, page < script.len, page });
        @memset(body[json.len..], ' ');
        step.* = .{ .target = try a.print("/free?page={d}", .{page}), .body = body };
    }
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    aa.script = &script;
    var server = try io.concurrent(Peer.serve, .{ &aa, script.len, .ok });
    defer _ = server.cancel(io) catch {};
    var storage: [64 * 1024]u8 = undefined;
    var output = std.heap.FixedBufferAllocator.init(&storage);
    var failure: catalog.Failure = .{};
    const data = try catalog.artificialAnalysis(gpa, output.allocator(), io, try aa.url(a), aa_secret, "hanu/test", &failure);
    try server.cancel(io);
    try t.expectEqual(0, meter.live);
    try t.expectEqual(script.len, meter.released);
    try t.expectEqual(script.len, data.variants.len);
    for (data.variants, 1..) |v, page| try t.expectEqualStrings(try a.print("m{d}", .{page}), v.slug);
}

test "bounded GET interrupts a slow gateway head and an incomplete AA body" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    g.script = &.{.{ .target = list_path, .slow = .head }};
    aa.script = &.{.{ .target = first_page, .headers = "Content-Length: 300\r\n", .slow = .body }};
    var first = try io.concurrent(Peer.serve, .{ &g, 1, .ok });
    defer _ = first.cancel(io) catch {};
    var second = try io.concurrent(Peer.serve, .{ &aa, 1, .ok });
    defer _ = second.cancel(io) catch {};
    var failure: catalog.Failure = .{};
    try t.expectError(error.Timeout, catalog.gateway(t.allocator, a, io, try g.url(a), null, .all, .{ .api = .responses, .key = gateway_secret, .headers = &.{.{ .name = "x-proxy", .value = "local" }} }, "hanu/test", &failure));
    try first.cancel(io);
    try t.expectError(error.Timeout, catalog.artificialAnalysis(t.allocator, a, io, try aa.url(a), aa_secret, "hanu/test", &failure));
    try second.cancel(io);
}

const Output = struct {
    version: u8,
    query: ?Text,
    sources: struct { gateway: cache.Status, aa: cache.Status },
    models: []const struct { id: Text, availability: Text, owned_by: ?Text },
    @"error": ?Text,
};

fn query(a: std.mem.Allocator, route: config.auth.Gateway, q: config.catalog.Query, code: u8) !Output {
    var out: Io.Writer.Allocating = .init(a);
    const r = try config.catalog.report(t.allocator, io, route, q, "hanu/test");
    defer r.arena.deinit();
    try t.expectEqual(code, r.code());
    try r.writeJson(&out.writer, r.rows);
    const reply = try std.json.parseFromSliceLeaky(Output, a, out.written(), .{ .ignore_unknown_fields = true });
    try t.expectEqual(1, reply.version);
    try t.expectEqualDeep(q.id, reply.query);
    return reply;
}

test "detail 404 is local: A then list then B; a 5xx is not a negative observation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, ".", a));
    try env.put("HANU_BASE_URL", try g.url(a));
    try env.put("HANU_EXTRA_HEADERS", "{\"x-proxy\":\"local\"}");
    try env.put("HANU_API_KEY", gateway_secret);
    const route = try config.gateway(a, io, tmp.dir, &env, &.{}, .models, true);
    const Case = struct {
        id: ?Text,
        status: std.http.Status,
        body: Text = "{}",
        result: ?Text = null,
        reason: ?cache.Reason = null,
        refresh: bool = false,
    };
    for ([_]Case{
        .{ .id = "A", .status = .not_found, .reason = .detail_unavailable },
        .{ .id = null, .status = .ok, .body = "{\"data\":[{\"id\":\"M\"}]}", .result = "M" },
        .{ .id = "B", .status = .ok, .body = "{\"id\":\"B\"}", .result = "B" },
        .{ .id = "B", .status = .not_found, .result = "B", .reason = .detail_unavailable, .refresh = true },
        .{ .id = "C", .status = .internal_server_error, .reason = .server_error },
    }) |case| {
        g.script = &.{.{ .target = if (case.id) |id| try a.print(list_path ++ "/{s}", .{id}) else list_path, .body = case.body }};
        var server = try io.concurrent(Peer.serve, .{ &g, 1, case.status });
        defer _ = server.cancel(io) catch {};
        const reply = try query(a, route, .{
            .id = case.id,
            .refresh = case.refresh,
        }, @intFromBool(case.result == null));
        try server.cancel(io);
        try g.quiet();
        try t.expectEqual(case.reason, reply.sources.gateway.reason);
        try t.expectEqual(case.reason != null, reply.sources.gateway.refresh_failed);
        if (case.result) |id| {
            try t.expect(reply.@"error" == null and reply.models.len == 1);
            try t.expectEqualStrings(id, reply.models[0].id);
        } else {
            try t.expectEqualStrings(if (case.status == .not_found) "ModelNotFound" else "CatalogUnavailable", reply.@"error".?);
            try t.expectEqual(0, reply.models.len);
        }
    }
}

test "one observation drives rollback, exact hits, unlisted static rows and detail eviction" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    in.aa_key = "";
    const good = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    var gw = good.gateway;
    const now = good.now;
    gw.list.?.fetched_at = now - 50;
    const id = "gpt-6.3-astra";
    try gw.upsert(a, .{ .id = id, .owned_by = "future" }, now + 60);
    try seed(tmp.dir, a, cache.Disk{ .gateways = &.{gw} });
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", in.path.?.root);
    try env.put("HANU_BASE_URL", in.base);
    try env.put("HANU_API_KEY", gateway_secret);
    var route = try config.gateway(a, io, tmp.dir, &env, &.{}, .models, true);
    try route.cfg.directory.put(a, "static", .{});
    const hit = try query(a, route, .{ .id = id }, 0);
    try t.expectEqualStrings("unit", hit.models[0].owned_by.?);
    try t.expectEqualStrings("listed", hit.models[0].availability);
    try t.expectEqual(now - 50, hit.sources.gateway.fetched_at.?);
    for ([_]?Text{ null, "static" }) |target| {
        const result = try query(a, route, .{ .offline = true, .id = target }, 0);
        try t.expect(result.sources.gateway.state == .fresh);
        for (result.models) |item| {
            if (eq(u8, item.id, "static")) {
                try t.expectEqualStrings("not_listed", item.availability);
                break;
            }
        } else return error.ExpectedStatic;
    }
    try g.quiet();
    var full: [256]@TypeOf(gw.details[0]) = undefined;
    for (&full, 0..) |*d, i| {
        const name = try a.print("old-{d}", .{i});
        d.* = .{ .id = name, .row = .{ .id = name }, .fetched_at = now + 120 };
    }
    gw.details = &full;
    try seed(tmp.dir, a, cache.Disk{ .gateways = &.{gw} });
    in.query.id = "vendor/m?#%";
    const confirmed = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    try t.expect(confirmed.known.get(in.query.id.?).?.detail);
    try t.expect(confirmed.gateway_status.state == .fresh);
    in.query.offline = true;
    const saved = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expectEqual(256, saved.gateway.details.len);
    try t.expect(!saved.known.contains(in.query.id.?));
}

test "bad AA source or page count drops only AA; lock rereads and write failures are not busy" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var g = try Peer.init(false);
    defer g.listener.deinit(io);
    var aa = try Peer.init(true);
    defer aa.listener.deinit(io);
    var in = try peerInput(a, tmp.dir, &g, &aa);
    const good = try collect(a, in, &g, &aa, 1, .ok, 4, .ok);
    in.query.offline = true;
    const many = try a.alloc(@import("hanu_provider").catalog.Variant, 251);
    @memset(many, good.aa.variants[0]);
    inline for (.{
        .{ .fetched_at = good.now, .pages = 4, .variants = good.aa.variants },
        .{ .source = good.aa.source, .fetched_at = good.now, .pages = 5, .variants = good.aa.variants },
        .{ .source = good.aa.source, .fetched_at = good.now, .pages = 1, .variants = many },
    }) |bad| {
        try seed(tmp.dir, a, .{ .version = 2, .gateways = &[_]cache.Gateway{good.gateway}, .aa = bad });
        const partial = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
        try t.expectEqualDeep(good.gateway, partial.gateway);
        try t.expect(partial.aa.fetched_at == null and partial.warnings[0] == .cache_invalid);
    }
    var stale = good.gateway;
    stale.list.?.fetched_at -= 7200;
    const old = cache.Disk{ .gateways = &.{stale}, .aa = good.aa };
    {
        var tx: cache.Transaction = .{};
        defer tx.deinit(io);
        tx.load(a, io, in.path);
        try t.expect(tx.invalid);
        try seed(tmp.dir, a, old);
        try tx.prepare(a, io, in.path);
        try t.expect(!tx.invalid);
        try t.expectEqualDeep(old, tx.disk);
    }
    const lock = ".cache/hanu/models-cache.lock";
    try tmp.dir.deleteFile(io, lock);
    try tmp.dir.createDir(io, lock, .fromMode(0o700));
    in.query.offline = false;
    const unavailable = try collect(a, in, &g, &aa, 0, .ok, 0, .ok);
    try t.expect(unavailable.warnings[0] == .cache_unavailable and unavailable.gateway_status.reason == .cache_unavailable);
    try t.expectEqualDeep(stale, unavailable.gateway);
    try tmp.dir.deleteDir(io, lock);
    const name = ".cache/hanu/models-cache.json";
    try tmp.dir.deleteFile(io, name);
    try tmp.dir.createDir(io, name, .fromMode(0o700));
    in.query.refresh = true;
    in.aa_key = "";
    const transient = try collect(a, in, &g, &aa, 1, .ok, 0, .ok);
    try t.expect(transient.gateway_status.state == .fresh);
    try t.expect(std.mem.findScalar(cache.Warning, transient.warnings, .cache_write_failed) != null);
}

test "a launch takes only an unset window from the cache, whatever its age" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Text{ ".config/hanu", ".hanu" }) |dir| try tmp.dir.createDirPath(io, dir);
    _ = try tmp.dir.createDirPathStatus(io, ".cache/hanu", .fromMode(0o700));
    const base = "https://gateway.test/v1";
    const key = try cache.baseKey(a, base);
    const now = @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000);
    const Case = struct {
        want: u64,
        source: Text = "cache",
        list: ?i64 = 1,
        limit: u64 = 1000,
        detail: ?i64 = null,
        base_key: ?Text = null,
        user: Text = "",
        models: Text = "",
        project: Text = "{}",
        env: ?Text = null,
        flags: []const Text = &.{},
    };
    for ([_]Case{
        .{ .want = 1000 },
        .{ .want = 2000, .list = null, .detail = 1 },
        .{ .want = 2000, .list = now - 9, .detail = now - 5 },
        .{ .want = 1000, .list = now - 5, .detail = now - 9 },
        .{ .want = 1000, .list = now - 5, .detail = now + 900 },
        .{ .want = 0, .source = "default", .base_key = &@as([64]u8, @splat('0')) },
        .{ .want = 0, .source = "default", .base_key = "corrupt" },
        .{ .want = 0, .source = "default", .limit = 0 },
        .{ .want = std.math.maxInt(u32), .limit = std.math.maxInt(u32) },
        .{ .want = 0, .source = "default", .limit = std.math.maxInt(u32) + 1 },
        // A budget is checked against the configured window only.
        .{ .want = 1000, .user = ",\"context_budget\":5000" },
        .{ .want = 7, .source = "models.json", .models = "\"m\":{\"context_window\":7}" },
        .{ .want = 0, .source = "models.json", .models = "\"m\":{\"context_window\":0}" },
        .{ .want = 7, .source = "user", .user = ",\"context_window\":7" },
        .{ .want = 0, .source = "user", .user = ",\"context_window\":0" },
        .{ .want = 7, .source = "project", .project = "{\"context_window\":7}" },
        .{ .want = 7, .source = "env", .env = "7" },
        .{ .want = 7, .source = "flag", .flags = &.{ "--context-window", "7" } },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = ".config/hanu/config.json", .data = try a.print("{{\"model\":\"m\",\"base_url\":\"{s}\"{s}}}", .{ base, case.user }) });
        try tmp.dir.writeFile(io, .{ .sub_path = ".config/hanu/models.json", .data = try a.print("{{\"version\":1,\"models\":{{{s}}}}}", .{case.models}) });
        try tmp.dir.writeFile(io, .{ .sub_path = ".hanu/config.json", .data = case.project });
        const details = [_]struct { id: Text, fetched_at: i64, row: catalog.Model }{.{ .id = "m", .fetched_at = case.detail orelse 0, .row = .{ .id = "m", .max_input_tokens = 2000 } }};
        try seed(tmp.dir, a, .{ .version = 2, .gateways = .{.{
            .base_key = case.base_key orelse key,
            .list = if (case.list) |at| .{ .fetched_at = at, .rows = &[_]catalog.Model{ .{ .id = "other", .max_input_tokens = 9 }, .{ .id = "m", .max_input_tokens = case.limit } } } else null,
            .details = details[0..@intFromBool(case.detail != null)],
        }} });
        var env = std.process.Environ.Map.init(a);
        try env.put("HOME", try tmp.dir.realPathFileAlloc(io, ".", a));
        if (case.env) |v| try env.put("HANU_CONTEXT_WINDOW", v);
        const s = (try config.resolve(a, io, tmp.dir, &env, case.flags, .run)).settings;
        try t.expectEqual(case.want, s.context_window);
        try t.expectEqualStrings(case.source, @tagName(s.sources[comptime config.schema.keyIndex("context_window")]));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".hanu/config.json", .data = "{\"context_budget\":0.5}" });
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(io, ".", a));
    try t.expectError(error.InvalidConfig, config.resolve(a, io, tmp.dir, &env, &.{}, .run));
}
