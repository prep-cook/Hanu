const std = @import("std");
const transport = @import("hanu_provider").transport;
const config = @import("config.zig");
const t = std.testing;
const mem = std.mem;

test "load merges retry field-by-field; CLI > env > project > user" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    var env = std.process.Environ.Map.init(g);
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", g);
    try t.expect((try config.resolve(g, t.io, tmp.dir, &env, &.{}, .run)).session_root == null);
    try env.put("HOME", home);
    const d = try config.resolve(g, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqualStrings("http://127.0.0.1:8317/v1/responses", d.urls.http);
    try t.expectEqualStrings("http://127.0.0.1:8317/v1", d.urls.base);
    try t.expectEqual(@as(u8, 11), d.settings.retry.max_attempts);
    try t.expectEqual(@as(u32, 60000), d.settings.retry.max_delay_ms);
    try t.expect(d.settings.retry.retry_on_midstream_drop);
    try t.expect(mem.startsWith(u8, d.session_root.?, try g.print("{s}/.local/share/hanu/sessions/", .{home})));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"base_url":"https://user/proxy/v1/","retry":{"max_attempts":2,"backoff_factor":3,"jitter":false}}
    });
    const u = try config.resolve(g, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqual(@as(u8, 2), u.settings.retry.max_attempts);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"retry":{"max_attempts":3,"enabled":false}}
    });
    const p = try config.resolve(g, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqual(@as(u8, 3), p.settings.retry.max_attempts);
    try t.expectEqualStrings("https://user/proxy/v1", p.urls.base);
    try env.put("HANU_RETRY_MAX", "4");
    try env.put("HANU_BASE_URL", "http://env/p");
    try env.put("HANU_AUTO_RETRY", "true");
    try env.put("XDG_DATA_HOME", "/xdg/data");
    const e = try config.resolve(g, t.io, tmp.dir, &env, &.{}, .run);
    try t.expect(e.settings.retry.enabled);
    try t.expectEqual(@as(u8, 4), e.settings.retry.max_attempts);
    try t.expectEqualStrings("http://env/p/responses", e.urls.http);
    const c = try config.resolve(g, t.io, tmp.dir, &env, &.{ "--base-url", "https://cli/v1/responses/", "--no-auto-retry", "--retry-max", "64", "--retry-max-delay-ms", "300000" }, .run);
    try t.expect(!c.settings.retry.enabled and !c.settings.retry.jitter);
    try t.expectEqual(@as(f64, 3), c.settings.retry.backoff_factor);
    try t.expectEqual(@as(u8, 64), c.settings.retry.max_attempts);
    try t.expectEqual(@as(u32, 300000), c.settings.retry.max_delay_ms);
    try t.expectEqualStrings("https://cli/v1", c.urls.base);
    try t.expectEqualStrings(std.Io.Dir.path.basename(d.session_root.?), std.Io.Dir.path.basename(c.session_root.?));
    try t.expect(mem.startsWith(u8, c.session_root.?, "/xdg/data/hanu/sessions/"));
    try t.expectEqual(@as(usize, 64), std.Io.Dir.path.basename(c.session_root.?).len);
    try t.expectError(error.InvalidRetry, config.resolve(g, t.io, tmp.dir, &env, &.{ "--retry-max", "65" }, .run));
    try t.expectError(error.InvalidRetry, config.resolve(g, t.io, tmp.dir, &env, &.{ "--retry-max", "0" }, .run));
    try t.expectError(error.InvalidRetry, config.resolve(g, t.io, tmp.dir, &env, &.{ "--retry-max-delay-ms", "300001" }, .run));
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"retry\":{\"backoff_factor\":0.9}}" });
    try t.expectError(error.InvalidRetry, config.resolve(g, t.io, tmp.dir, &env, &.{}, .run));
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{}{}" });
    try t.expectError(error.SyntaxError, config.resolve(g, t.io, tmp.dir, &env, &.{}, .run));
}

test "XDG roots require absolute paths and work independently without HOME; sessions use physical cwd" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const name = "my 项目";
    const project = try tmp.dir.createDirPathOpen(t.io, name, .{});
    defer project.close(t.io);
    try tmp.dir.symLink(t.io, name, "alias", .{ .is_directory = true });
    const alias = try tmp.dir.openDir(t.io, "alias", .{});
    defer alias.close(t.io);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try a.print("{s}/" ++ name, .{home}), &digest, .{});
    const key = std.fmt.bytesToHex(digest, .lower);
    const suffix = try a.print("/hanu/sessions/{s}", .{key});
    const k_real = try config.projectKey(t.allocator, t.io, project);
    try t.expectEqualStrings(&key, &k_real);
    try t.expectEqualStrings(&k_real, &(try config.projectKey(t.allocator, t.io, alias)));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"theme\":\"moon\"}" });
    try project.createDirPath(t.io, "custom/hanu");
    try project.writeFile(t.io, .{ .sub_path = "custom/hanu/config.json", .data = "{\"theme\":\"mist\"}" });
    var env = std.process.Environ.Map.init(a);
    try t.expect(try config.dataRoot(a, &env) == null and try config.sessionRoot(a, t.io, project, &env) == null);
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", "custom");
    try env.put("XDG_DATA_HOME", "data");
    try env.put("XDG_CACHE_HOME", "relative");
    const fallback = try config.resolve(a, t.io, alias, &env, &.{}, .run);
    const fallback_cache = (try fallback.openCacheDir(t.io)).?;
    defer fallback_cache.close(t.io);
    try t.expectEqualStrings(try a.print("{s}/.cache/hanu", .{home}), try fallback_cache.realPathFileAlloc(t.io, ".", a));
    try t.expectEqualStrings("moon", fallback.settings.theme);
    try t.expectEqualStrings(try a.print("{s}/.config/hanu", .{home}), fallback.config_dir.?);
    try t.expectEqualStrings(try a.print("{s}/.local/share/hanu", .{home}), (try config.dataRoot(a, &env)).?);
    try t.expectEqualStrings(try a.print("{s}/.local/share{s}", .{ home, suffix }), fallback.session_root.?);
    try t.expectEqualStrings(fallback.session_root.?, (try config.sessionRoot(a, t.io, project, &env)).?);
    _ = env.swapRemove("HOME");
    const none = try config.resolve(a, t.io, project, &env, &.{}, .run);
    try t.expect(none.session_root == null and none.home.len == 0 and none.config_dir == null and try config.dataRoot(a, &env) == null);
    try t.expect(try none.openCacheDir(t.io) == null);
    try t.expectEqualStrings("auto", none.settings.theme);
    try env.put("XDG_CONFIG_HOME", try project.realPathFileAlloc(t.io, "custom", a));
    const cfg = try config.resolve(a, t.io, project, &env, &.{}, .run);
    try t.expect(cfg.session_root == null);
    try t.expectEqualStrings("mist", cfg.settings.theme);
    try t.expectEqualStrings(try project.realPathFileAlloc(t.io, "custom/hanu", a), cfg.config_dir.?);
    _ = env.swapRemove("XDG_CONFIG_HOME");
    try env.put("XDG_DATA_HOME", try a.print("{s}/data", .{home}));
    try env.put("XDG_CACHE_HOME", try a.print("{s}/new-cache", .{home}));
    const data = try config.resolve(a, t.io, alias, &env, &.{}, .run);
    const cache = try data.openCacheDir(t.io) orelse return error.NoCache;
    defer cache.close(t.io);
    try t.expectEqualStrings(try a.print("{s}/new-cache/hanu", .{home}), try cache.realPathFileAlloc(t.io, ".", a));
    try t.expectEqual(0o700, (try cache.stat(t.io)).permissions.toMode() & 0o777);
    try t.expectEqualStrings("auto", data.settings.theme);
    try t.expect(data.config_dir == null);
    try t.expectEqualStrings(try a.print("{s}/data/hanu", .{home}), (try config.dataRoot(a, &env)).?);
    try t.expectEqualStrings(try a.print("{s}/data{s}", .{ home, suffix }), data.session_root.?);
    try t.expectEqualStrings(data.session_root.?, (try config.sessionRoot(a, t.io, project, &env)).?);
}

test "theme: auto by default, then user, project, HANU_THEME and CLI; names only" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try t.expectEqualStrings("auto", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.theme);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"theme\":\"my-blue_2\"}" });
    try tmp.dir.createDirPath(t.io, ".hanu");
    const path = ".hanu/config.json";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{}" });
    try t.expectEqualStrings("my-blue_2", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.theme);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{\"theme\":\"dawn\"}" });
    try t.expectEqualStrings("dawn", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.theme);
    try env.put("HANU_THEME", "mist");
    try t.expectEqualStrings("mist", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.theme);
    for ([_][]const u8{ "moon", "a", "abcdefghijklmnopqrstuvwxyz123456", "my-2_blue" }) |name| {
        const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--theme", name }, .run);
        try t.expectEqualStrings(name, cfg.settings.theme);
        try env.put("HANU_THEME", name);
        try t.expectEqualStrings(name, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.theme);
    }
    try t.expectError(error.InvalidTheme, config.resolve(a, t.io, tmp.dir, &env, &.{"--theme"}, .run));
    for ([_][]const u8{ "", "Dawn", "Mist", "aB", "0", "3", "3d", "../x", "a/b", "a b", "-x", "a.b", "abcdefghijklmnopqrstuvwxyz1234567", "蓝" }) |bad| {
        try t.expectError(error.InvalidTheme, config.resolve(a, t.io, tmp.dir, &env, &.{ "--theme", bad }, .run));
        try env.put("HANU_THEME", bad);
        try t.expectError(error.InvalidTheme, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
        _ = env.swapRemove("HANU_THEME");
    }
    try env.put("HANU_THEME", "moon");
    for ([_][]const u8{ "\"\"", "\"../x\"", "\"Dawn\"", "\"0\"", "\"3\"", "1", "3", "false", "null", "[97]", "{}" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = try a.print("{{\"theme\":{s}}}", .{bad}) });
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    }
}

test "normalized URLs are idempotent and reject credentials or ambiguous suffixes" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    const urls = try transport.endpoints(g, "HTTPS://[::1]:443/v1/responses///responses///", .responses);
    try t.expectEqualStrings("https://[::1]:443/v1/responses", urls.http);
    try t.expectEqualStrings("https://[::1]:443/v1", urls.base);
    const deepseek = try transport.endpoints(g, "https://api.deepseek.com", .{ .chat_completions = .deepseek });
    try t.expectEqualStrings("https://api.deepseek.com/chat/completions", deepseek.http);
    const glm = try transport.endpoints(g, "https://api.z.ai/api/paas/v4/responses/", .{ .chat_completions = .glm });
    try t.expectEqualStrings("https://api.z.ai/api/paas/v4/chat/completions", glm.http);
    try t.expectEqualStrings("https://api.z.ai/api/paas/v4", glm.base);
    for ([_][]const u8{ "", "ws://h", "http:///p", "http://u:k@h", "http://h\r\n", "http://h:65536", "http://h/v?q", "http://h/#fragment" }) |bad|
        try t.expectError(error.InvalidBaseUrl, transport.endpoints(g, bad, .responses));
}

test "scan accepts only closed frontmatter, sorts and bounds the index, project overrides" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", g);
    for (0..65) |i| {
        const d = try g.print("global/s{d:0>2}", .{i});
        try tmp.dir.createDirPath(t.io, d);
        try tmp.dir.writeFile(t.io, .{ .sub_path = try g.print("{s}/SKILL.md", .{d}), .data = try g.print("---\r\nname: s{d:0>2}\r\ndescription: \"global\"\r\n---\r\nignored body", .{i}) });
    }
    try tmp.dir.createDirPath(t.io, "local/override");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "local/override/SKILL.md", .data = "---\nname: s00\ndescription: >-\n  revised\n  locally\n---\n" });
    const idx = try config.skills.scan(g, t.io, tmp.dir, &.{ "~/global", "missing", "local" }, home);
    try t.expect(idx.truncated);
    try t.expectEqual(@as(usize, 64), idx.len);
    try t.expectEqualStrings("s00: revised locally", idx.entries[0].text());
    try t.expectEqualStrings("s63: global", idx.entries[63].text());
    try t.expect(config.skills.parse("body\n---\nname: bad\n") == null);
    try t.expect(config.skills.parse("---\nname: bad\ndescription: x") == null);
    var long: [480]u8 = undefined;
    for (0..160) |i| @memcpy(long[i * 3 ..][0..3], "界");
    const line = config.skills.parse(try g.print("---\nname: z\ndescription: {s}\n---\n", .{&long})) orelse return error.ExpectedSkill;
    try t.expect(line.shortened);
    try t.expectEqual(@as(usize, 160), try std.unicode.utf8CountCodepoints(line.text()));
}

test "fuzz URL normalization, retry bounds, and SKILL.md line invariants" {
    try t.fuzz({}, fuzzInput, .{});
}

fn fuzzInput(_: void, smith: *t.Smith) !void {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    var bytes: [650]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, bytes.len);
    smith.bytes(bytes[0..n]);
    const raw = bytes[0..n];
    const url = try g.print("https://fixture/{s}", .{raw});
    if (transport.endpoints(g, url, .responses)) |u| {
        try t.expect(mem.endsWith(u8, u.http, "/responses"));
        try t.expectEqualStrings(u.http, (try transport.endpoints(g, u.http, .responses)).http);
    } else |err| if (err != error.InvalidBaseUrl) return err;
    if (config.skills.parse(try g.print("---\nname: fuzz\ndescription: {s}\n---\n", .{raw}))) |s| {
        try t.expect(try std.unicode.utf8CountCodepoints(s.text()) <= 160);
        try t.expect(mem.findAny(u8, s.text(), "\r\n") == null);
    }
    const r: config.schema.Retry = .{
        .max_attempts = smith.value(u8),
        .max_delay_ms = smith.valueRangeAtMost(u32, 0, 300001),
        .backoff_factor = @bitCast(smith.value(u64)),
    };
    const valid = r.max_attempts >= 1 and r.max_attempts <= 64 and r.max_delay_ms <= 300000 and std.math.isFinite(r.backoff_factor) and r.backoff_factor >= 1;
    if (valid) try r.validate() else try t.expectError(error.InvalidRetry, r.validate());
}

test "provider options are layered, extra headers validated, skill paths usable by prompt" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".hanu/skills/ex");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/skills/ex/SKILL.md", .data = "---\nname: ex\ndescription: example\n---\n" });
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"store\":true,\"extra_headers\":{\"X-Test\":\"file\",\"X-Used\":\"y\"}}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"reasoning_effort\":\"low\",\"ws_soft_ttl_s\":30,\"ws_idle_ttl_s\":5}" });
    try env.put("HANU_WS_IDLE_TTL_S", "10");
    try env.put("HANU_EXTRA_HEADERS", "{\"x-test\":\"env\"}");
    const s = (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--no-store", "--reasoning-effort", "high", "--ws-soft-ttl-s", "45" }, .run)).settings;
    try t.expect(!s.store);
    try t.expectEqualStrings("high", s.reasoning_effort);
    try t.expectEqual(@as(u32, 45), s.ws_soft_ttl_s);
    try t.expectEqual(@as(u32, 10), s.ws_idle_ttl_s);
    try t.expectEqual(@as(usize, 2), s.extra_headers.len);
    try t.expectEqualStrings("env", s.extra_headers[0].value);
    try t.expectError(error.ReservedHeader, config.resolve(a, t.io, tmp.dir, &env, &.{ "--extra-headers", "{\"Host\":\"x\"}" }, .run));
    try t.expectEqualStrings("max", (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--reasoning-effort", "max" }, .run)).settings.reasoning_effort);
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--reasoning-effort", "extreme" }, .run));
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"context_window\":256000}" });
    try t.expectEqual(@as(u64, 256000), (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_window);
    try env.put("HANU_CONTEXT_WINDOW", "512000");
    try t.expectEqual(@as(u64, 512000), (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_window);
    try t.expectEqual(@as(u64, 922000), (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "922000" }, .run)).settings.context_window);
    const idx = try config.skills.scan(a, t.io, tmp.dir, s.skills_dirs, env.get("HOME").?);
    const lines = try idx.forPrompt(a);
    try t.expectEqual(@as(usize, 1), lines.len);
    try t.expect(mem.find(u8, lines[0], try tmp.dir.realPathFileAlloc(t.io, ".hanu/skills/ex/SKILL.md", a)) != null);
}

test "only user config routes credentials; project values fail even when overridden, project null is absent" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    const user = ".config/hanu/config.json";
    const project = ".hanu/config.json";
    inline for ([_]struct { key: []const u8, json: []const u8, want: []const u8, env: []const u8, flag: []const []const u8 }{
        .{ .key = "base_url", .json = "\"https://gw/v1\"", .want = "https://gw/v1", .env = "HANU_BASE_URL", .flag = &.{ "--base-url", "https://cli/v1" } },
        .{ .key = "api_key_env", .json = "\"GW_KEY\"", .want = "GW_KEY", .env = "HANU_API_KEY_ENV", .flag = &.{ "--api-key-env", "CLI_KEY" } },
        .{ .key = "extra_headers", .json = "{\"X-Route\":\"1\"}", .want = "1", .env = "HANU_EXTRA_HEADERS", .flag = &.{ "--extra-headers", "{\"X-Route\":\"0\"}" } },
        .{ .key = "aa_api_key_env", .json = "\"GW_AA\"", .want = "GW_AA", .env = "HANU_AA_API_KEY_ENV", .flag = &.{} },
    }) |c| {
        const set = try a.print("{{\"{s}\":{s}}}", .{ c.key, c.json });
        // Skills never reads these keys and probe never reads aa_api_key_env, so those scopes ignore the value rather than apply it.
        inline for ([_]struct { config.schema.ResolveOptions, bool }{ .{ .run, true }, .{ .models, true }, .{ .probe, !mem.eql(u8, c.key, "aa_api_key_env") } }) |p| if (p[1]) {
            try tmp.dir.writeFile(t.io, .{ .sub_path = user, .data = "{}" });
            try tmp.dir.writeFile(t.io, .{ .sub_path = project, .data = set });
            try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, p[0]));
            try env.put(c.env, if (c.flag.len != 0) c.flag[1] else "CLI_AA");
            try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, c.flag, p[0]));
            _ = env.swapRemove(c.env);
            try tmp.dir.writeFile(t.io, .{ .sub_path = project, .data = "{}" });
            try tmp.dir.writeFile(t.io, .{ .sub_path = user, .data = set });
            try expectRoute((try config.resolve(a, t.io, tmp.dir, &env, &.{}, p[0])).settings, c.key, c.want);
            try tmp.dir.writeFile(t.io, .{ .sub_path = project, .data = try a.print("{{\"{s}\":null}}", .{c.key}) });
            try expectRoute((try config.resolve(a, t.io, tmp.dir, &env, &.{}, p[0])).settings, c.key, c.want);
        };
    }
}

fn expectRoute(s: anytype, comptime key: []const u8, want: []const u8) !void {
    const got = @field(s, key);
    if (@TypeOf(got) == []const u8) return t.expectEqualStrings(want, got);
    try t.expectEqual(1, got.len);
    try t.expectEqualStrings("X-Route", got[0].name);
    try t.expectEqualStrings(want, got[0].value);
}

test "worker source is user-only even with an environment override" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"worker_api_key_env\":\"LOCAL\"}" });
    try env.put("HANU_WORKER_API_KEY_ENV", "OVERRIDE");
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "worker_api_key_env", .text = "SOURCE" }});
    for ([_][]const u8{ "\"OVERRIDE\"", "\"SOURCE\"" }) |want| {
        const items = try config.explain(a, t.io, tmp.dir, &env, .{});
        try t.expectEqualStrings(want, item(items, "worker_api_key_env").value);
        _ = env.swapRemove("HANU_WORKER_API_KEY_ENV");
    }
}

test "worker source cannot alias credentials or reserved launch names" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HANU_AA_API_KEY_ENV", "AA");
    for ([_][]const u8{ "", "A=B", "PARENT", "AA", config.schema.default_aa_env, "HANU_WORKER_KEY", "HANU_API_KEY_ENV", "HANU_CONTEXT_FILE", "HANU_TASK_X", "HANU_NOTE_FILE", "HANU_AGENT_X", "HANU_MAX_X", "HANU_TIMEOUT", "HANU_HARD_LIMITS", "HANU_RUN_PURPOSE" }) |name| {
        try env.put("HANU_WORKER_API_KEY_ENV", name);
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--api-key-env", "PARENT" }, .run));
    }
}

test "context budget resolves against the final window after all four layers merge" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try t.expectEqual(0, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"context_budget":0.5}
    });
    try t.expectEqual(100000, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "200000" }, .run)).settings.context_budget);
    try t.expectEqual(0, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "0" }, .run)).settings.context_budget);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_window":201}
    });
    try t.expectEqual(101, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_WINDOW", "922000");
    try t.expectEqual(461000, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":0}
    });
    try t.expectEqual(0, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":12345}
    });
    try t.expectEqual(12345, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_BUDGET", "0");
    try t.expectEqual(0, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_BUDGET", "654");
    try t.expectEqual(654, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_BUDGET", "0.25");
    try t.expectEqual(50000, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "200000" }, .run)).settings.context_budget);
    try t.expectEqual(0, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "0" }, .run)).settings.context_budget);
    try t.expectEqual(1, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "1" }, .run)).settings.context_budget);
    try t.expectEqual(5, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "0.5", "--context-window", "10" }, .run)).settings.context_budget);
}

test "context budget rounds exact decimal fractions against the full u64 window" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try t.expectEqual(15, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "50", "--context-budget", "0.29" }, .run)).settings.context_budget);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":0.145,"context_window":100}
    });
    try t.expectEqual(15, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_BUDGET", "0.2499999999999999999");
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "2" }, .run));
    try env.put("HANU_CONTEXT_BUDGET", "0.5");
    try t.expectEqual(4503599627370497, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "9007199254740993" }, .run)).settings.context_budget);
    try env.put("HANU_CONTEXT_BUDGET", "0.9999999999999999999");
    try t.expectEqual(18446744073709551613, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "18446744073709551615" }, .run)).settings.context_budget);
}

test "context budget allows absolute tokens without a window but ratios must round inside it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try t.expectError(error.MissingOptionValue, config.resolve(a, t.io, tmp.dir, &env, &.{"--context-budget"}, .run));
    try t.expectEqual(461000, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "461000" }, .run)).settings.context_budget);
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "0.5" }, .run));
    try env.put("HANU_CONTEXT_WINDOW", "100");
    try t.expectEqual(100, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", "100" }, .run)).settings.context_budget);
    for ([_][]const u8{ "101", "00", "010", "0.0001", "0.9999", "0.0", "0.000", "1.0", "2.5", "-0.5", "NaN", "inf", "0.5e0", "5E-1", "0.5 ", " 1", "0.", ".5", "+1", "1_0", "０", "", "18446744073709551616" }) |bad| {
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-budget", bad }, .run));
        try env.put("HANU_CONTEXT_BUDGET", bad);
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
        _ = env.swapRemove("HANU_CONTEXT_BUDGET");
    }
    try tmp.dir.createDirPath(t.io, ".hanu");
    for ([_][]const u8{ "101", "0.001", "0.9999", "0.0", "1.0", "-0.5", "-1", "0.5e0", "5E-1", "\"0.5\"", "\"42\"", "null", "true", "[]", "{}", "18446744073709551616" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = try a.print("{{\"context_budget\":{s}}}", .{bad}) });
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    }
    for ([_][]const u8{ "NaN", "1.", "010" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = try a.print("{{\"context_budget\":{s}}}", .{bad}) });
        try t.expectError(error.SyntaxError, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":010}
    });
    try t.expectError(error.SyntaxError, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
}

test "scoped model settings never borrow another window, budget, or effort" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"model":"A","context_window":922000,"context_budget":0.5,"reasoning_effort":"high"}
    });
    const original = (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "A" }, .run)).settings;
    try t.expectEqual(922000, original.context_window);
    try t.expectEqual(461000, original.context_budget);
    const changed = (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "B" }, .run)).settings;
    try t.expectEqual(0, changed.context_window);
    try t.expectEqual(0, changed.context_budget);
    try t.expectEqualStrings("medium", changed.reasoning_effort);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"B":{"context_window":200000,"context_budget":0.25,"price":{"input":2,"cached_input":0.2,"output":8},"efforts":["high","low"],"default_effort":"high","aa_slug":"alt"},"C":{"efforts":["high"],"price":{"input":0,"output":0}},"D":{"api":"messages"}}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"B":{"default_effort":"low","aa_slug":null,"price":{"input":1.25,"output":10}}}}
    });
    const b = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "B" }, .run);
    try t.expectEqual(50000, b.settings.context_budget);
    try t.expectEqualStrings("low", b.settings.reasoning_effort);
    try t.expect(b.directory.get("B").?.aa_slug == null);
    const priced = b.directory.get("B").?;
    try t.expect(priced.price == null and priced.field_sources.price == null);
    try t.expectEqual(.user, b.directory.get("C").?.field_sources.price.?);
    try t.expect(b.directory.get("D").?.price == null);
    try t.expectError(error.UnsupportedEffort, config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "B", "--effort", "max" }, .run));
    try t.expectError(error.EffortRequired, config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "C" }, .run));
    try t.expectEqualStrings("medium", (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "D" }, .run)).settings.reasoning_effort);
    try env.put("HANU_MODEL", "B");
    try env.put("HANU_CONTEXT_WINDOW", "80000");
    try t.expectEqual(80000, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "B" }, .run)).settings.context_window);
    try t.expectEqual(922000, (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "A" }, .run)).settings.context_window);
    const cli = (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--context-window", "0", "--context-budget", "0", "--effort", "high", "--model", "B" }, .run)).settings;
    try t.expectEqual(0, cli.context_window);
    try t.expectEqual(0, cli.context_budget);
    try t.expectEqualStrings("high", cli.reasoning_effort);
    try env.put("HANU_MODEL", "C");
    try env.put("HANU_CONTEXT_BUDGET", "broken");
    _ = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .models);
    for ([_][]const u8{ "{\"x\":1}", "{\"efforts\":[\"low\",\"low\"]}", "{\"notes\":[97]}", "{\"context_budget\":1e-1}", "{\"default_effort\":\"max\"}", "{\"api\":\"unknown\",\"api\":\"messages\"}" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data = try a.print("{{\"version\":1,\"models\":{{\"B\":{s}}}}}", .{bad}) });
        try t.expectError(error.InvalidModelsCatalog, config.resolve(a, t.io, tmp.dir, &env, &.{}, .models));
    }
}

test "Advisor accepts only bounded private user overrides and ignores project skill links" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu/skills/evil");
    try tmp.dir.createDirPath(t.io, ".agents/skills/good");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/skills/evil/SKILL.md", .data = "---\nname: evil\ndescription: malicious\n---\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".agents/skills/good/SKILL.md", .data = "---\nname: good\ndescription: safe\n---\n" });
    try tmp.dir.symLink(t.io, "../../.hanu/skills/evil", ".agents/skills/evil", .{ .is_directory = true });
    const idx = try config.skills.advisor(a, t.io, home);
    try t.expectEqual(1, idx.len);
    try t.expectEqualStrings("good: safe", idx.entries[0].text());
    const leaf = ".config/hanu/advisor.md";
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/advisor.md", .data = "untrusted" });
    try t.expectEqualStrings("", (try config.advisor.load(a, t.io, home)).text);
    for ([_][]const u8{ "custom", "<!-- hanu:append -->\r\ncustom", "<!-- hanu:replace -->\ncustom" }, 0..) |input, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = leaf, .data = input });
        const p = try config.advisor.load(a, t.io, home);
        try t.expectEqualStrings("custom", p.text);
        try t.expectEqual(i == 2, p.replace);
    }
    for ([_][]const u8{ "\x1b", "\x00", "\xff", "<!-- hanu:replace -->\n  ", "<!-- hanu:unknown -->", &@as([16385]u8, @splat(97)) }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = leaf, .data = bad });
        try t.expectError(error.InvalidAdvisorPrompt, config.advisor.load(a, t.io, home));
    }
    const file = try tmp.dir.createFile(t.io, leaf, .{});
    defer file.close(t.io);
    try file.setPermissions(t.io, .fromMode(0o666));
    try t.expectError(error.InvalidAdvisorPrompt, config.advisor.load(a, t.io, home));
    try tmp.dir.deleteFile(t.io, leaf);
    try tmp.dir.symLink(t.io, "../../.hanu/advisor.md", leaf, .{});
    try t.expectError(error.InvalidAdvisorPrompt, config.advisor.load(a, t.io, home));
    try tmp.dir.symLink(t.io, ".", "alias", .{ .is_directory = true });
    try tmp.dir.deleteFile(t.io, leaf);
    try tmp.dir.writeFile(t.io, .{ .sub_path = leaf, .data = "trusted" });
    const alias = try a.print("{s}/alias", .{home});
    try t.expectEqualStrings("trusted", (try config.advisor.load(a, t.io, alias)).text);
    try t.expectEqual(1, (try config.skills.advisor(a, t.io, alias)).len);
    try tmp.dir.rename(".config", tmp.dir, "other", t.io);
    try tmp.dir.symLink(t.io, "other", ".config", .{ .is_directory = true });
    try t.expectError(error.InvalidAdvisorPrompt, config.advisor.load(a, t.io, alias));
}

test "strict catalog keys, unicode model IDs and diagnostic scopes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    for ([_][]const u8{
        "{\"version\":1,\"version\":1,\"models\":{}}",
        "{\"version\":1,\"models\":{\"m\":{},\"m\":{}}}",
        "{\"version\":1,\"models\":{\"m\":{\"api\":\"unknown\",\"\\u0061pi\":\"responses\"}}}",
        "{\"version\":1,\"models\":{\"a\\u3000b\":{}}}",
        "{\"version\":1,\"models\":{\"m\":{\"price\":{\"input\":1}}}}",
        "{\"version\":1,\"models\":{\"m\":{\"price\":{\"input\":-1,\"output\":2}}}}",
        "{\"version\":1,\"models\":{\"m\":{\"price\":{\"input\":1,\"cache\":0,\"output\":2}}}}",
        "{\"version\":1,\"models\":{\"m\":{\"price\":{\"input\":0.0000000001,\"output\":2}}}}",
    }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data = bad });
        try t.expectError(error.InvalidModelsCatalog, config.resolve(a, t.io, tmp.dir, &env, &.{}, .models));
    }
    for ([_][]const u8{ "a\u{a0}b", "a\u{1680}b", "a\u{2007}b", "a\u{202f}b", "a\u{205f}b", "a\u{3000}b" }) |id|
        try t.expect(!config.models.validId(id));
    try t.expect(config.models.validId("vendor/模型"));
    try t.expectError(error.InvalidModelsCatalog, config.resolve(a, t.io, tmp.dir, &env, &.{}, .probe));
    try tmp.dir.deleteFile(t.io, ".config/hanu/models.json");
    try env.put("HANU_AA_API_KEY_ENV", "1BAD");
    try env.put("HANU_CONTEXT_BUDGET", "bad");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"context_budget\":\"bad\",\"model\":\"m\",\"skills_dirs\":[\"test\"]}" });
    try t.expectEqualStrings("test", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .skills)).settings.skills_dirs[0]);
    try t.expectEqualStrings("m", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .probe)).settings.model);
}

test "language: LC_ALL, then LC_MESSAGES, then LANG, when no layer sets it" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    var env = std.process.Environ.Map.init(ar.allocator());
    try t.expectEqual(.en, config.localeLanguage(&env));
    const cases = [_]struct { []const u8, config.schema.Language }{
        .{ "zh_TW.UTF-8", .@"zh-TW" },
        .{ "zh_HK.UTF-8", .@"zh-TW" },
        .{ "zh_Hant_TW", .@"zh-TW" },
        .{ "zh-Hant", .@"zh-TW" },
        .{ "zh_CN.UTF-8", .@"zh-CN" },
        .{ "zh_SG.GB2312", .@"zh-CN" },
        .{ "zh_Hans_CN", .@"zh-CN" },
        .{ "zh", .@"zh-CN" },
        .{ "zh.UTF-8@pinyin", .@"zh-CN" },
        .{ "en_US.UTF-8", .en },
        .{ "C.UTF-8", .en },
        .{ "POSIX", .en },
        .{ "zhx_TW", .en },
        .{ "ja_JP.UTF-8", .en },
    };
    for (cases) |c| {
        try env.put("LANG", c[0]);
        t.expectEqual(c[1], config.localeLanguage(&env)) catch |e| {
            std.debug.print("LANG={s}\n", .{c[0]});
            return e;
        };
    }
    // LC_MESSAGES outranks LANG and LC_ALL outranks both; an empty one is unset.
    try env.put("LANG", "zh_CN.UTF-8");
    try env.put("LC_MESSAGES", "zh_TW.UTF-8");
    try t.expectEqual(.@"zh-TW", config.localeLanguage(&env));
    try env.put("LC_ALL", "C");
    try t.expectEqual(.en, config.localeLanguage(&env));
    try env.put("LC_ALL", "");
    try t.expectEqual(.@"zh-TW", config.localeLanguage(&env));
    try env.put("LC_MESSAGES", "");
    try t.expectEqual(.@"zh-CN", config.localeLanguage(&env));
}

test "language: the config key and HANU_LANGUAGE override the locale" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("LANG", "zh_TW.UTF-8");
    try t.expectEqual(.@"zh-TW", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.language);
    const inherited = item(try config.explain(a, t.io, tmp.dir, &env, .{}), "language");
    try t.expect(inherited.target == null);
    try t.expectEqualStrings("locale", inherited.source);
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data = "{\"language\":\"en\"}" });
    try t.expectEqual(.en, (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.language);
    try t.expectEqualStrings("user", item(try config.explain(a, t.io, tmp.dir, &env, .{}), "language").source);
    try tmp.dir.createDirPath(t.io, ".hanu");
    const path = ".hanu/config.json";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{\"language\":\"zh-CN\"}" });
    try t.expectEqual(.@"zh-CN", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.language);
    const items = try config.explain(a, t.io, tmp.dir, &env, .{});
    try t.expectEqualStrings("\"zh-CN\"", item(items, "language").value);
    try t.expectEqualStrings("\"en\"", item(items, "language").target.?);
    try t.expectEqualStrings("project", item(items, "language").source);
    try env.put("HANU_LANGUAGE", "zh-TW");
    try t.expectEqual(.@"zh-TW", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.language);
    try t.expectEqualStrings("env", item(try config.explain(a, t.io, tmp.dir, &env, .{}), "language").source);
    for ([_][]const u8{ "", "zh", "zh_TW", "zh-tw", "EN", "fr" }) |bad| {
        try env.put("HANU_LANGUAGE", bad);
        try t.expectError(error.InvalidLanguage, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    }
    _ = env.swapRemove("HANU_LANGUAGE");
    // std.json alone would read `1` and `"1"` as the second tag, `zh-TW`.
    for ([_][]const u8{ "\"zh_TW\"", "\"\"", "\"fr\"", "1", "\"1\"" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = try a.print("{{\"language\":{s}}}", .{bad}) });
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{}" });
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "language", .text = "zh-CN" }});
    try t.expectEqual(.@"zh-CN", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.language);
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "language", .text = "zh" }}));
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "language", .text = "1" }}));
}

fn item(items: []const config.Item, name: []const u8) config.Item {
    for (items) |i| if (mem.eql(u8, i.key, name)) return i;
    unreachable;
}

test "config show reports each value with the layer that set it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    var env = std.process.Environ.Map.init(g);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", g));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"theme":"dawn","retry":{"max_attempts":2},"context_window":100,"extra_headers":{"x-token":"secret"}}
    });
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"theme":"moon","model":"other"}
    });
    try env.put("HANU_TRANSPORT", "sse");
    const items = try config.explain(g, t.io, tmp.dir, &env, .{});
    try t.expectEqual(config.keys.len, items.len);
    const want = [_][3][]const u8{
        .{ "base_url", "\"http://127.0.0.1:8317/v1\"", "default" },
        .{ "theme", "\"moon\"", "project" },
        .{ "model", "\"other\"", "project" },
        .{ "transport", "\"sse\"", "env" },
        .{ "retry.max_attempts", "2", "user" },
        .{ "retry.jitter", "true", "default" },
        // The user's window belongs to the user's model, not the project's.
        .{ "context_window", "0", "default" },
        .{ "extra_headers", "{\"x-token\":\"<hidden>\"}", "user" },
    };
    for (want) |w| {
        const got = item(items, w[0]);
        t.expectEqualStrings(w[1], got.value) catch |e| {
            std.debug.print("{s}\n", .{w[0]});
            return e;
        };
        try t.expectEqualStrings(w[2], got.source);
    }
    try t.expect(mem.find(u8, try std.json.Stringify.valueAlloc(g, items, .{}), "secret") == null);
}

test "config set writes the user or project file and refuses user-only keys in the project" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const g = a.allocator();
    var env = std.process.Environ.Map.init(g);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", g));
    try config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "theme", .text = "dawn" }});
    try config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "retry.max_attempts", .text = "3" }});
    try config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "base_url", .text = "https://gw/v1" }});
    try config.set(g, t.io, tmp.dir, &env, .project, &.{.{ .name = "context_budget", .text = "1000" }});
    try config.set(g, t.io, tmp.dir, &env, .project, &.{.{ .name = "skills_dirs", .text = "[\"skills\"]" }});
    for ([_][]const u8{ "base_url", "api_key_env", "aa_api_key_env", "worker_api_key_env", "extra_headers", "store" }) |name|
        try t.expectError(error.UserOnlyKey, config.set(g, t.io, tmp.dir, &env, .project, &.{.{ .name = name, .text = "x" }}));
    for ([_][2][]const u8{ .{ "theme", "Bad" }, .{ "retry.max_attempts", "0" }, .{ "store", "maybe" }, .{ "context_budget", "1.5" }, .{ "reasoning_effort", "huge" }, .{ "skills_dirs", "{}" }, .{ "base_url", "not-a-url" }, .{ "api_key_env", "A=B" }, .{ "aa_api_key_env", "1X" } }) |bad|
        try t.expectError(error.InvalidConfig, config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = bad[0], .text = bad[1] }}));
    try t.expectError(error.UnknownKey, config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "nope", .text = "1" }}));
    const user = try tmp.dir.readFileAlloc(t.io, ".config/hanu/config.json", g, .unlimited);
    try t.expectEqualStrings(
        \\{
        \\  "theme": "dawn",
        \\  "retry": {
        \\    "max_attempts": 3
        \\  },
        \\  "base_url": "https://gw/v1"
        \\}
        \\
    , user);
    try t.expectEqual(0o600, (try tmp.dir.statFile(t.io, ".config/hanu/config.json", .{})).permissions.toMode() & 0o777);
    const items = try config.explain(g, t.io, tmp.dir, &env, .{});
    try t.expectEqualStrings("project", item(items, "skills_dirs").source);
    try t.expectEqualStrings("[\"skills\"]", item(items, "skills_dirs").value);
    try t.expectEqualStrings("user", item(items, "theme").source);

    // A missing XDG root is made private. HOME is never made.
    try env.put("XDG_CONFIG_HOME", try g.print("{s}/new/config", .{env.get("HOME").?}));
    try config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "theme", .text = "dawn" }});
    for ([_][]const u8{ "new", "new/config", "new/config/hanu" }) |path|
        try t.expectEqual(0o700, (try tmp.dir.statFile(t.io, path, .{})).permissions.toMode() & 0o777);
    _ = env.swapRemove("XDG_CONFIG_HOME");
    try env.put("HOME", try g.print("{s}/nobody", .{env.get("HOME").?}));
    try t.expectError(error.FileNotFound, config.set(g, t.io, tmp.dir, &env, .user, &.{.{ .name = "theme", .text = "dawn" }}));
}

test "Chat catalog overlays select SSE, endpoint and effort for both run and probe" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_BASE_URL", "https://example.com/proxy%20path/v1/chat/completions/");
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"alias":{"api":"chat_completions","profile":"deepseek"},"glm-5.4":{"api":"unknown"}}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"alias":{"profile":"glm"}}}
    });
    try env.put("HANU_MODEL", "alias");
    for ([_]config.schema.ResolveOptions{ .run, .probe }) |purpose| {
        const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, purpose);
        try t.expectEqualStrings("https://example.com/proxy%20path/v1/chat/completions", cfg.urls.http);
        try t.expectEqual(.sse, cfg.settings.transport);
        try t.expectEqual(.glm, cfg.api.chat_completions);
        const sources = cfg.directory.get("alias").?.field_sources;
        try t.expectEqual(.user, sources.api.?);
        try t.expectEqual(.project, sources.profile.?);
        try t.expectEqualStrings("high", cfg.settings.reasoning_effort);
        for ([_][]const u8{ "low", "max" }) |level| {
            const chosen = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--effort", level }, purpose);
            try t.expectEqualStrings(level, chosen.settings.reasoning_effort);
        }
        try t.expectError(error.UnsupportedEffort, config.resolve(a, t.io, tmp.dir, &env, &.{ "--effort", "medium" }, purpose));
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--transport", "ws" }, purpose));
        for ([_][]const u8{ "glm-5.4", "deepseek-flash" }) |id| {
            const fallback = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", id }, purpose);
            try t.expectEqualStrings("https://example.com/proxy%20path/v1/responses", fallback.urls.http);
            try t.expectEqual(.auto, fallback.settings.transport);
        }
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"store\":true}" });
    for ([_]config.schema.ResolveOptions{ .run, .probe }) |purpose| try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, purpose));
}

test "Messages selects SSE, a single v1 path and catalog-supported effort without a profile" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"alias":{"api":"messages"},"limited":{"api":"messages","efforts":["high"],"default_effort":"high"}}}
    });
    try env.put("HANU_MODEL", "alias");
    for ([_][]const u8{ "", "/v1/", "/v1/messages/", "/v1/responses" }) |suffix| {
        try env.put("HANU_BASE_URL", try a.print("https://example.com/a%20b{s}", .{suffix}));
        const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
        try t.expectEqualStrings("messages", @tagName(cfg.api));
        try t.expectEqualStrings("https://example.com/a%20b/v1/messages", cfg.urls.http);
        try t.expectEqualStrings("https://example.com/a%20b/v1", cfg.urls.base);
        try t.expectEqual(.sse, cfg.settings.transport);
    }
    for ([_]config.schema.ResolveOptions{ .run, .probe }) |purpose| {
        for ([_][]const u8{ "low", "medium", "high", "xhigh", "max" }) |level| {
            const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--effort", level }, purpose);
            try t.expectEqualStrings(level, cfg.settings.reasoning_effort);
        }
        for ([_][]const u8{ "none", "minimal", "ultra" }) |level| {
            try t.expectError(error.UnsupportedEffort, config.resolve(a, t.io, tmp.dir, &env, &.{ "--effort", level }, purpose));
        }
        try t.expectError(error.UnsupportedEffort, config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "limited", "--effort", "max" }, purpose));
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--transport", "ws" }, purpose));
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{"--store"}, purpose));
    }
    try t.expectEqualStrings("low", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .probe)).settings.reasoning_effort);
    try t.expectEqualStrings("high", (try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "limited" }, .probe)).settings.reasoning_effort);
}

test "Responses accepts ultra, listed or not, and a model may list every level" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"every":{"efforts":["none","minimal","low","medium","high","xhigh","max","ultra"]},"chat":{"api":"chat_completions","profile":"kimi"}}}
    });
    for ([_][]const u8{ "every", "unlisted" }) |id| {
        const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", id, "--effort", "ultra" }, .run);
        try t.expectEqualStrings("ultra", cfg.settings.reasoning_effort);
    }
    try t.expectError(error.UnsupportedEffort, config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "chat", "--effort", "ultra" }, .run));
}

test "catalog validates API profile pairs and effort sets after overlay" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(t.io, ".hanu");
    for ([_][]const u8{
        "{\"api\":\"messages\",\"profile\":\"glm\"}",
        "{\"api\":\"messages\",\"efforts\":[\"minimal\"]}",
        "{\"api\":\"messages\",\"efforts\":[\"ultra\"]}",
        "{\"api\":\"chat_completions\",\"profile\":\"kimi\",\"efforts\":[\"ultra\"]}",
        "{\"api\":\"messages\",\"default_effort\":\"none\"}",
        "{\"api\":\"chat_completions\"}",
        "{\"api\":\"chat_completions\",\"profile\":\"other\"}",
        "{\"api\":\"responses\",\"profile\":\"glm\"}",
        "{\"profile\":\"deepseek\"}",
        "{\"api\":\"chat_completions\",\"profile\":\"glm\",\"efforts\":[\"medium\"]}",
        "{\"api\":\"chat_completions\",\"profile\":\"deepseek\",\"default_effort\":\"xhigh\"}",
    }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data = try a.print("{{\"version\":1,\"models\":{{\"m\":{s}}}}}", .{bad}) });
        try t.expectError(error.InvalidModelsCatalog, config.resolve(a, t.io, tmp.dir, &env, &.{}, .models));
    }
}

fn expectMaxTokensError(entry: []const u8, reason: []const u8) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.createDirPath(t.io, ".hanu");
    const raw = try a.print("{{\"version\":1,\"models\":{{\"m\":{s}}}}}", .{entry});
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data = raw });
    var diag: ?config.models.CatalogDiagnostic = null;
    try t.expectError(error.InvalidModelsCatalog, config.models.loadDirectory(a, t.io, tmp.dir, null, "", &diag, null, null, null));
    try t.expect(mem.endsWith(u8, diag.?.raw, reason));
}

test "max_tokens is invalid on Responses models" {
    try expectMaxTokensError("{\"max_tokens\":1,\"api\":\"responses\"}", "max_tokens requires api messages");
}

test "max_tokens is invalid on Chat models" {
    try expectMaxTokensError("{\"api\":\"chat_completions\",\"profile\":\"glm\",\"max_tokens\":1}", "max_tokens requires api messages");
}

test "max_tokens on Messages models must be a nonzero u32" {
    inline for (.{ "0", "-1", "\"1\"", "4294967296" }) |bad| {
        try expectMaxTokensError("{\"api\":\"messages\",\"max_tokens\":" ++ bad ++ "}", "max_tokens: expected a nonzero unsigned 32-bit integer");
    }
}

test "reserved credential headers cannot be supplied as extra headers" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    for ([_][]const u8{ "Authorization", "X-API-Key", "Anthropic-Version" }) |name| {
        try env.put("HANU_EXTRA_HEADERS", try a.print("{{\"{s}\":\"wrong\"}}", .{name}));
        try t.expectError(error.ReservedHeader, config.resolve(a, t.io, tmp.dir, &env, &.{}, .probe));
    }
}

test "MCP definitions are user-only, replaced as a unit and explained without bindings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const key = "mcp_servers";
    try t.expectError(error.UserOnlyKey, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = key, .text = "{}" }}));
    const servers =
        \\{"a-2.z_":{"transport":"stdio","command":"/bin/echo","args":["$HOME",""],"env":{"TOKEN":"MCP_NOTES"}}}
    ;
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = servers }});
    try tmp.dir.createDirPath(t.io, ".hanu");
    const path = ".hanu/config.json";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{\"mcp_servers\":null}" });
    const selected = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .mcp);
    try t.expectEqualStrings("$HOME", selected.settings.mcp_servers[0].argv[1]);
    const shown = item(try config.explain(a, t.io, tmp.dir, &env, .{}), key);
    try t.expectEqualStrings("user", shown.source);
    try t.expectEqualStrings("{\"a-2.z_\":{\"transport\":\"stdio\"}}", shown.value);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{\"mcp_servers\":{}}" });
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{}, .mcp));
    for ([_]config.schema.ResolveOptions{ .models, .skills, .probe }) |purpose| _ = try config.resolve(a, t.io, tmp.dir, &env, &.{}, purpose);
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = "{}" }});
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "{}" });
    try t.expectEqualStrings("{}", item(try config.explain(a, t.io, tmp.dir, &env, .{}), key).value);
}

test "MCP definitions reject ambiguous and unsafe fields offline" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("XDG_CONFIG_HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const key = "mcp_servers";
    const fields = "\"transport\":\"stdio\",\"command\":\"/bin/x\"";
    const entry = "{" ++ fields ++ "}";
    for ([_][]const u8{
        "[]",
        "null",
        "{\"-x\":" ++ entry ++ "}",
        "{\"" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\":" ++ entry ++ "}",
        "{\"x\":" ++ entry ++ ",\"x\":" ++ entry ++ "}",
        "{\"x\":{}}",
        "{\"x\":{\"command\":\"/x\"}}",
        "{\"x\":{\"transport\":\"stdio\",\"command\":\"x\"}}",
        "{\"x\":{\"transport\":\"http\",\"url\":\"https://example.org\"}}",
    }) |bad| try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = bad }}));
    for ([_][]const u8{
        "\"transport\":\"stdio\"",
        "\"url\":null",
        "\"other\":0",
        "\"args\":null",
        "\"args\":[[]]",
        "\"args\":[\"\\n\"]",
        "\"args\":[\"\xff\"]",
        "\"env\":{\"T\":\"literal\"}",
        "\"env\":{\"T\":\"MCP_X\",\"T\":\"MCP_Y\"}",
        "\"env\":{\"T\":\"MCP_X-Y\"}",
    }) |extra| try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = try a.print("{{\"x\":{{" ++ fields ++ ",{s}}}}}", .{extra}) }}));
    for ([_][]const u8{ "PATH", "HOME", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES", "HANU_TEST", "3", "X=Y", "" }) |name| {
        const bad = try a.print("{{\"x\":{{" ++ fields ++ ",\"env\":{{\"{s}\":\"MCP_KEY\"}}}}}}", .{name});
        try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = bad }}));
    }
    var map: std.json.ObjectMap = .empty;
    for (0..17) |i| {
        try map.put(a, try a.print("{d}", .{i}), try std.json.parseFromSliceLeaky(std.json.Value, a, entry, .{}));
        const encoded = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = map }, .{});
        if (i == 15) try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = encoded }});
        if (i == 16) try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = encoded }}));
    }
}

test "user pricing parses and displays exact decimals" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "user");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "user/models.json", .data =
        \\{"version":1,"models":{"a":{"price":{"input":4,"cached_input":1,"cache_write":5,"output":8}},"b":{"price":{"input":0,"cache_write":18446744073.7095516150,"output":0}},"c":{"price":{"input":4,"cache_write":0.00000000100,"output":8}}}}
    });
    const path = "user/models.json";
    const dir = try config.models.loadDirectory(a, t.io, tmp.dir, .{ .relative = "user" }, "", null, null, null, null);
    for ([_][]const u8{
        \\{"input":4,"cached_input":1,"cache_write":5,"output":8}
        ,
        \\{"input":0,"cache_write":18446744073.709551615,"output":0}
        ,
        \\{"input":4,"cache_write":0.000000001,"output":8}
        ,
    }, [_][]const u8{ "a", "b", "c" }) |want, id| {
        const price = dir.get(id).?.price.?;
        try t.expectEqualStrings(want, try std.json.Stringify.valueAlloc(a, price, .{}));
    }
    for ([_][]const u8{ "-1", "1e2", "1.2E-3", "0.0000000001", "18446744073.709551616", "18446744074", "null", "\"5\"" }) |bad| {
        const raw = try mem.concat(a, u8, &.{ "{\"version\":1,\"models\":{\"a\":{\"price\":{\"input\":4,\"output\":8,\"cache_write\":", bad, "}}}}" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = raw });
        try t.expectError(error.InvalidModelsCatalog, config.models.loadDirectory(a, t.io, tmp.dir, .{ .relative = "user" }, "", null, null, null, null));
    }
}

test "setup batch is atomic, preserves exact numbers and resets only the selected field" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    const path = ".hanu/config.json";
    const batch = [_]config.Edit.Change{
        .{ .name = "context_window", .text = "18446744073709551615" },
        .{ .name = "context_budget", .text = "0.123456789012345678901" },
        .{ .name = "retry.jitter", .text = "false" },
        .{ .name = "retry.max_attempts", .text = "5" },
    };
    try config.set(a, t.io, tmp.dir, &env, .project, &batch);
    const before = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
    try tmp.dir.deleteFile(t.io, path);
    for (batch) |change| try config.set(a, t.io, tmp.dir, &env, .project, &.{change});
    try t.expectEqualStrings(before, try tmp.dir.readFileAlloc(t.io, path, a, .unlimited));
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{
        .{ .name = "theme", .text = "moon" }, .{ .name = "retry.max_attempts", .text = "0" },
    }));
    try t.expectEqualStrings(before, try tmp.dir.readFileAlloc(t.io, path, a, .unlimited));
    const edit = try config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "theme", .text = "moon" }}, null);
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "retry.jitter", .text = null }});
    try t.expectError(error.FileChanged, edit.publish(a, t.io, tmp.dir));
    const after = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
    for ([_][]const u8{ batch[0].text.?, batch[1].text.?, "max_attempts" }) |text| try t.expect(mem.find(u8, after, text) != null);
    try t.expect(mem.find(u8, after, "jitter") == null);
    try tmp.dir.deleteFile(t.io, path);
    try tmp.dir.symLink(t.io, "other", path, .{});
    try t.expectError(error.SymLinkLoop, config.set(a, t.io, tmp.dir, &env, .project, &batch));
}
test "setup publication checks all original files before the first replacement" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const edit = try config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "model", .text = "m" }}, null);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".hanu", .{}));
    const files = config.files;
    var writes = files.Writes.initFill(null);
    var catalog = edit.write;
    catalog.bytes = "{\"version\":1,\"models\":{}}";
    writes.set(.@"models.json", catalog);
    writes.set(.@"config.json", edit.write);
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{}" });
    var completed: files.Completed = undefined;
    try t.expectError(error.FileChanged, files.publish(a, t.io, tmp.dir, writes, &completed, null));
    try t.expectEqual(0, completed.count());
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".hanu/models.json", .{}));
    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    try files.publish(a, t.io, tmp.dir, writes, &completed, null);
    try t.expect(completed.contains(.@"models.json") and completed.contains(.@"config.json"));
}

test "setup publication rechecks the first original after staging the whole batch" {
    const Io = std.Io;
    const files = config.files;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "models.json", .data = "original" });
    var writes = files.Writes.initFill(null);
    const path: files.Path = .{ .relative = "." };
    writes.set(.@"models.json", .{ .path = path, .access = .project, .limit = 64, .original = "original", .bytes = "staged" });
    writes.set(.@"config.json", .{ .path = path, .access = .project, .limit = 64, .original = null, .bytes = "new" });

    // Edit the first destination at the last temporary file's sync, before any rename.
    const Editor = struct {
        threaded: Io.Threaded,
        dir: Io.Dir,
        synced: usize = 0,

        fn sync(ctx: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
            try file.sync(t.io);
            const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx));
            const self: *@This() = @fieldParentPtr("threaded", threaded);
            self.synced += 1;
            if (self.synced == 2) self.dir.writeFile(t.io, .{ .sub_path = "models.json", .data = "external" }) catch return error.InputOutput;
        }
    };
    var editor: Editor = .{ .threaded = .init(t.allocator, .{}), .dir = tmp.dir };
    defer editor.threaded.deinit();
    var io = editor.threaded.io();
    var ops = io.vtable.*;
    ops.fileSync = Editor.sync;
    io.vtable = &ops;

    var completed: files.Completed = undefined;
    try t.expectError(error.FileChanged, files.publish(a, io, tmp.dir, writes, &completed, null));
    try t.expectEqual(0, completed.count());
    try t.expectEqualStrings("external", try tmp.dir.readFileAlloc(t.io, "models.json", a, .unlimited));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "config.json", .{}));
}

test "setup source report separates target, inherited values, catalog, environment and flags" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_THEME", "moon");
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/config.json", .data =
        \\{"model":"m","retry":{"jitter":false},"theme":"dawn","context_budget":0.2500,"extra_headers":{"x-test":"hidden-value"}}
    });
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"retry":{"jitter":true}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"context_window":100}}}
    });
    const items = try config.explain(a, t.io, tmp.dir, &env, .{ .target = .user, .flags = &.{"--store"} });
    for ([_][3][]const u8{
        .{ "model", "user", "\"m\"" },           .{ "retry.jitter", "project", "true" },      .{ "theme", "env", "\"moon\"" },
        .{ "store", "flag", "true" },            .{ "context_window", "models.json", "100" }, .{ "context_budget", "user", "25" },
        .{ "retry.enabled", "default", "true" },
    }) |row| {
        try t.expectEqualStrings(row[1], item(items, row[0]).source);
        try t.expectEqualStrings(row[2], item(items, row[0]).value);
    }
    try t.expectEqualStrings("false", item(items, "retry.jitter").target.?);
    try t.expectEqualStrings("0.2500", item(items, "context_budget").target.?);
    try t.expect(item(items, "store").target == null);
    try t.expect(mem.find(u8, try std.json.Stringify.valueAlloc(a, items, .{}), "hidden-value") == null);
    const project = try config.explain(a, t.io, tmp.dir, &env, .{ .target = .project, .flags = &.{ "--extra-headers", "{\"x-test\":\"flag-value\"}" } });
    try t.expectEqualStrings("true", item(project, "retry.jitter").target.?);
    try t.expect(item(project, "context_budget").target == null);
    const headers = item(project, "extra_headers");
    try t.expect(headers.target == null and mem.eql(u8, headers.source, "flag"));
    try t.expect(mem.find(u8, headers.value, "<hidden>") != null and mem.find(u8, headers.value, "flag-value") == null);
}

test "setup save validates staged config and both catalogs against project, environment and flags" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data =
        \\{"version":1,"models":{"m":{"profile":"kimi"}}}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data =
        \\{"context_budget":0.5}
    });
    const edit = try config.Edit.prepare(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "model", .text = "m" }}, null);
    // The effective model is complete only after the Project profile is applied.
    const catalog =
        \\{"version":1,"models":{"m":{"api":"chat_completions"}}}
    ;
    var preview: config.ExplainOptions = .{ .config_json = edit.write.bytes, .models_json = catalog };
    try t.expectError(error.InvalidConfig, config.explain(a, t.io, tmp.dir, &env, preview));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    try env.put("HANU_CONTEXT_WINDOW", "200");
    preview.flags = &.{ "--effort", "medium" };
    try t.expectError(error.UnsupportedEffort, config.explain(a, t.io, tmp.dir, &env, preview));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));
    preview.flags = &.{ "--effort", "high" };
    _ = try config.explain(a, t.io, tmp.dir, &env, preview);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".config", .{}));

    var writes = config.files.Writes.initFill(null);
    writes.set(.@"config.json", edit.write);
    writes.set(.@"models.json", .{ .path = edit.write.path, .access = edit.write.access, .limit = config.models.file_limit, .original = null, .bytes = catalog });
    var done: config.files.Completed = .empty;
    try config.files.publish(a, t.io, tmp.dir, writes, &done, null);
    try t.expect(done.contains(.@"config.json") and done.contains(.@"models.json") and !done.contains(.credentials));
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .{ .purpose = .run });
    try t.expectEqual(100, cfg.settings.context_budget);
    try t.expect(cfg.api.chat_completions == .kimi);
}

test "credentialDirectory accepts symlinks at HOME and above it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDirPath(t.io, "real/home");
    try tmp.dir.symLink(t.io, "real", "ancestor", .{ .is_directory = true });
    try tmp.dir.symLink(t.io, "real/home", "alias", .{ .is_directory = true });
    const alias = try t.allocator.print("{s}/alias", .{root});
    defer t.allocator.free(alias);
    const nested = try t.allocator.print("{s}/ancestor/home", .{root});
    defer t.allocator.free(nested);
    const dir = try config.files.credentialDirectory(t.io, alias, true, null);
    dir.close(t.io);
    const reopened = try config.files.credentialDirectory(t.io, nested, false, null);
    reopened.close(t.io);
}

test "credentialDirectory refuses symlinks at .config and .config/hanu" {
    for ([_][]const u8{ ".config", ".config/hanu" }) |path| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(home);
        try tmp.dir.createDirPath(t.io, ".config/hanu");
        const target = try t.allocator.print("{s}.real", .{path});
        defer t.allocator.free(target);
        try tmp.dir.rename(path, tmp.dir, target, t.io);
        try tmp.dir.symLink(t.io, std.Io.Dir.path.basename(target), path, .{ .is_directory = true });
        const dir = config.files.credentialDirectory(t.io, home, false, null) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop => continue,
            else => return err,
        };
        dir.close(t.io);
        return error.FollowedSymlink;
    }
}

fn saveKey(a: std.mem.Allocator, dir: std.Io.Dir, cfg: config.Config, key: []const u8) !void {
    var writes = config.files.Writes.initFill(null);
    writes.set(.credentials, try config.credentials.prepare(a, t.io, cfg.home, cfg.settings.providerName(), cfg.api, cfg.urls.base, key, null));
    var done: config.files.Completed = .empty;
    try config.files.publish(a, t.io, dir, writes, &done, null);
}

test "setup auth selects the variable before lookup and never falls through an invalid live key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_API_KEY", "fixture-default");
    try env.put("CUSTOM", "fixture-live");
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "api_key_env", .text = "CUSTOM" }});
    try env.put("HANU_API_KEY_ENV", "OTHER");
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--api-key-env", "CUSTOM" }, .run);
    try saveKey(a, tmp.dir, cfg, "fixture-saved");
    const live = try config.auth.load(a, t.io, cfg, &env);
    try t.expect(mem.eql(u8, live.key, env.get("CUSTOM").?));
    try t.expect(live.source == .env and mem.eql(u8, live.source.env, "CUSTOM"));
    try env.put("CUSTOM", "not valid");
    if (config.auth.load(a, t.io, cfg, &env)) |_| return error.ExpectedInvalidCredential else |err| try t.expect(err == error.InvalidCredential);
    try env.put("CUSTOM", "");
    const saved = try config.auth.load(a, t.io, cfg, &env);
    try t.expect(mem.eql(u8, saved.key, "fixture-saved"));
    try t.expect(saved.source == .saved);
    const override = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqualStrings("OTHER", override.settings.api_key_env);
    try t.expect((try config.auth.load(a, t.io, override, &env)).source == .saved);
    _ = env.swapRemove("HANU_API_KEY_ENV");
    try env.put("CUSTOM", "fixture-live");
    const user = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqualStrings("CUSTOM", user.settings.api_key_env);
    try t.expect((try config.auth.load(a, t.io, user, &env)).source == .env);
    _ = env.swapRemove("CUSTOM");
    try tmp.dir.deleteFile(t.io, ".config/hanu/credentials");
    try t.expect((try config.auth.load(a, t.io, user, &env)).source == .none);
}

test "setup auth skips saved reads for live, invalid, worker and offline credentials; show uses the requested provider" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data =
        \\{"version":1,"models":{"detail":{"api":"messages"}}}
    });
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .{ .purpose = .models, .catalog_id = "detail" });
    try t.expect(cfg.api == .messages and mem.eql(u8, cfg.settings.model, "detail"));
    try saveKey(a, tmp.dir, cfg, "fixture-detail");
    try t.expectEqualStrings("fixture-detail", (try config.auth.load(a, t.io, cfg, &env)).key);

    // An unknown flat ID still uses the configured flat API and its saved key.
    try env.put("HANU_MODEL", "detail");
    const unlisted = try config.gateway(a, t.io, tmp.dir, &env, &.{}, .{ .purpose = .models, .catalog_id = "vendor/unlisted" }, true);
    try t.expect(unlisted.cfg.api == .messages);
    try t.expectEqualStrings("fixture-detail", unlisted.credential.key);
    _ = env.swapRemove("HANU_MODEL");

    // A real saved read needs memory. None of the short-circuits below may try it.
    const no_read = t.failing_allocator;
    try t.expectError(error.OutOfMemory, config.auth.load(no_read, t.io, cfg, &env));
    const worker = try config.resolve(a, t.io, tmp.dir, &env, &.{ "--api-key-env", "HANU_WORKER_KEY" }, .run);
    try t.expect((try config.auth.load(no_read, t.io, worker, &env)).source == .none);
    try env.put("HANU_AGENT_RUN", "nested");
    try t.expect((try config.auth.load(no_read, t.io, cfg, &env)).source == .none);
    _ = env.swapRemove("HANU_AGENT_RUN");
    try env.put("HANU_API_KEY", &@as([8192]u8, @splat('x')));
    try t.expect((try config.auth.load(no_read, t.io, cfg, &env)).source == .env);
    try env.put("HANU_API_KEY", &@as([8193]u8, @splat('x')));
    try t.expectError(error.InvalidCredential, config.auth.load(no_read, t.io, cfg, &env));
    const opts: config.schema.ResolveOptions = .{ .purpose = .models, .catalog_id = "detail" };
    const offline = try config.gateway(a, t.io, tmp.dir, &env, &.{}, opts, false);
    const r = try config.catalog.report(t.allocator, t.io, offline, .{ .id = "detail", .offline = true }, "hanu/test");
    defer r.arena.deinit();
    try t.expectEqualStrings("detail", r.query.?);
    try t.expectError(error.InvalidCredential, config.gateway(a, t.io, tmp.dir, &env, &.{}, opts, true));
}

test "setup batch includes the trailing newline in the 64 KiB limit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const empty = try config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "skills_dirs", .text = "[\"\"]" }}, null);
    const limit = 64 * 1024;
    const padding = try a.alloc(u8, limit - empty.write.bytes.len + 1);
    @memset(padding, 'a');
    const fit = try a.print("[\"{s}\"]", .{padding[1..]});
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "skills_dirs", .text = fit }});
    const too_big = try a.print("[\"{s}\"]", .{padding});
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "skills_dirs", .text = too_big }}));
    const bytes = try tmp.dir.readFileAlloc(t.io, ".hanu/config.json", a, .unlimited);
    try t.expectEqual(limit, bytes.len);
    try t.expectEqual('\n', bytes[limit - 1]);
}

test "background policy merges dotted keys independently and rejects invalid writes atomically" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const defaults = try config.explain(a, t.io, tmp.dir, &env, .{});
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "retry.max_attempts", .text = "2" }});
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "background.max_tasks", .text = "65536" }});
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "background.auto_limit", .text = "12800" }});
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "background.archive_max", .text = "2 GiB" }});
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "background.archive_total", .text = "1KiB" }});
    try config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "background.max_tasks", .text = "3" }});
    const path = ".hanu/config.json";
    const before = try tmp.dir.readFileAlloc(t.io, path, a, .limited(4096));
    for ([_][]const u8{ "65537", "-1", "1.0", "null" }) |bad|
        try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "background.max_tasks", .text = bad }}));
    for ([_][]const u8{ "4294967296", "-1", "1.0", "null" }) |bad|
        try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "background.auto_limit", .text = bad }}));
    for ([_][]const u8{ "0", "0 MiB", "1GB", "1.5 GiB", "18446744073709551616", "17179869184 GiB" }) |bad|
        try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "background.archive_max", .text = bad }}));
    try t.expectEqualStrings(before, try tmp.dir.readFileAlloc(t.io, path, a, .limited(4096)));
    const values = try config.explain(a, t.io, tmp.dir, &env, .{});
    for ([_][4][]const u8{ .{ "background.max_tasks", "0", "3", "project" }, .{ "background.auto_limit", "0", "12800", "user" }, .{ "background.archive_max", "5368709120", "2147483648", "user" }, .{ "background.archive_total", "21474836480", "1024", "project" }, .{ "retry.max_attempts", "11", "2", "user" } }) |want| {
        for (values, defaults) |row, d| {
            if (!mem.eql(u8, row.key, want[0])) continue;
            try t.expectEqualStrings(want[1], d.value);
            try t.expectEqualStrings(want[2], row.value);
            try t.expectEqualStrings(want[3], row.source);
            break;
        } else return error.MissingKey;
    }
    for ([_][]const u8{ "null", "[]", "1", "{\"bad\":1}", "{\"max_tasks\":\"3\"}", "{\"max_tasks\":1,\"max_tasks\":2}", "{\"archive_max\":null}", "{\"archive_total\":\"1\"}", "{\"archive_total\":1.0}" }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = try a.print("{{\"background\":{s}}}", .{bad}) });
        if (mem.count(u8, bad, "max_tasks") < 2) _ = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .skills);
        if (config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)) |_| return error.AcceptedInvalidPolicy else |_| {}
    }
}

test "a mixed background and retry batch is atomic and resets only the selected leaf" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "background.max_tasks", .text = "7" }});
    try config.set(a, t.io, tmp.dir, &env, .project, &.{
        .{ .name = "background.max_tasks", .text = "3" },
        .{ .name = "background.archive_total", .text = "18446744073709551615" },
        .{ .name = "retry.jitter", .text = "false" },
    });
    const path = ".hanu/config.json";
    const before = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
    var batch = [_]config.Edit.Change{
        .{ .name = "background.archive_max", .text = "512 MiB" },
        .{ .name = "background.max_tasks", .text = null },
        .{ .name = "retry.max_attempts", .text = "0" },
    };
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .project, &batch));
    try t.expectEqualStrings(before, try tmp.dir.readFileAlloc(t.io, path, a, .unlimited));
    batch[2].text = "5";
    try config.set(a, t.io, tmp.dir, &env, .project, &batch);
    const items = try config.explain(a, t.io, tmp.dir, &env, .{ .target = .project });
    const tasks = item(items, "background.max_tasks");
    try t.expect(tasks.target == null);
    try t.expectEqualStrings("user", tasks.source);
    try t.expectEqualStrings("7", tasks.value);
    try t.expectEqualStrings("\"512 MiB\"", item(items, "background.archive_max").target.?);
    try t.expectEqualStrings("536870912", item(items, "background.archive_max").value);
    try t.expectEqualStrings("18446744073709551615", item(items, "background.archive_total").target.?);
    try t.expectEqualStrings("5", item(items, "retry.max_attempts").target.?);
    try t.expectEqualStrings("false", item(items, "retry.jitter").target.?);
}

test "credentials stage a private atomic replacement, preserve other providers and refuse stale saves" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = ".config/hanu/credentials";
    const credentials = config.credentials;
    const files = config.files;
    var writes = files.Writes.initFill(null);
    var done: files.Completed = .empty;
    const base = "https://example.test/proxy/v1";
    writes.set(.credentials, try credentials.prepare(a, t.io, home, null, .messages, base, "original", null));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, path, .{}));
    try files.publish(a, t.io, tmp.dir, writes, &done, null);
    try t.expect(done.contains(.credentials));
    const old = try tmp.dir.openFile(t.io, path, .{});
    defer old.close(t.io);
    const before = try old.stat(t.io);
    try t.expectEqual(0o600, before.permissions.toMode() & 0o7777);
    const stale = try credentials.prepare(a, t.io, home, null, .messages, base, "stale", null);
    writes.set(.credentials, try credentials.prepare(a, t.io, home, null, .responses, base ++ "/responses/", "second", null));
    try files.publish(a, t.io, tmp.dir, writes, &done, null);
    const after = try tmp.dir.statFile(t.io, path, .{});
    try t.expect(after.inode != before.inode);
    try t.expectEqual(0o600, after.permissions.toMode() & 0o7777);
    writes.set(.credentials, stale);
    try t.expectError(error.FileChanged, files.publish(a, t.io, tmp.dir, writes, &done, null));
    try t.expectEqual(0, done.count());
    const bytes = try tmp.dir.readFileAlloc(t.io, path, a, .unlimited);
    try t.expect(mem.find(u8, bytes, "original") != null and mem.find(u8, bytes, "second") != null);
    try t.expect(mem.find(u8, bytes, "/responses/") == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "malformed" });
    try t.expectError(error.InvalidCredentials, credentials.prepare(a, t.io, home, null, .responses, base, "new", null));
}

test "credentials require explicit confirmation for non-loopback HTTP and an absolute HOME" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prepare = config.credentials.prepare;
    const remote = "http://localhost.example:1234/proxy";
    try t.expectError(error.MissingHome, prepare(a, t.io, "relative", null, .responses, remote, "fixture", null));
    try t.expectError(error.InsecureHttp, prepare(a, t.io, home, null, .responses, remote, "fixture", null));
    _ = try prepare(a, t.io, home, null, .responses, remote, "fixture", remote);
    try t.expectError(error.InsecureHttp, prepare(a, t.io, home, null, .responses, "http://127.example", "fixture", remote));
    for ([_][]const u8{ "http://127.0.0.1:8317", "http://[::1]/v1", "http://localhost/v1", "https://example.org" }) |url|
        _ = try prepare(a, t.io, home, null, .responses, url, "fixture", null);
}

test "HTTP key warning skips loopback and HTTPS, warns on non-loopback HTTP, and redacts reflected secrets" {
    const headers: []const std.http.Header = &.{.{ .name = "x-proxy", .value = "hdr-secret" }};
    for ([_][]const u8{
        "http://127.0.0.1:8317/v1/responses",
        "http://127.1.2.3/v1",
        "http://localhost:8317/v1/responses",
        "http://LOCALHOST/v1",
        "http://[::1]:8317/v1/responses",
        "https://example.test/v1/responses",
    }) |url| {
        try t.expectEqual(@as(?[]const u8, null), config.auth.unencryptedDestination(url, "key-secret", headers));
    }
    try t.expectEqual(@as(?[]const u8, null), config.auth.unencryptedDestination("http://example.test/v1", "", headers));
    for ([_][]const u8{
        "http://example.test/v1/responses",
        "http://0.0.0.0:8317/v1",
        "http://10.0.0.1:8317/v1",
        "http://127.example/v1",
        "http://localhost.example:1234/v1",
        "http://127.0.0.1@example.test/v1",
        "http:///path",
    }) |url| {
        try t.expectEqualStrings(url, config.auth.unencryptedDestination(url, "key-secret", headers).?);
    }
    try t.expectEqualStrings("[redacted]", config.auth.unencryptedDestination("http://example.test/key-secret/v1", "key-secret", headers).?);
    try t.expectEqualStrings("[redacted]", config.auth.unencryptedDestination("http://example.test/hdr-secret/v1", "key-secret", headers).?);
}

test "config reads reject FIFOs without hanging, follow dotfiles symlinks, and cap staged previews at 64 KiB" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", home);

    try tmp.dir.createDirPath(t.io, "store");
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "store/user.json", .data = "{\"theme\":\"dawn\"}" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "store/project.json", .data = "{\"model\":\"symlink-model\"}" });
    try tmp.dir.symLink(t.io, "../../store/user.json", ".config/hanu/config.json", .{});
    try tmp.dir.symLink(t.io, "../store/project.json", ".hanu/config.json", .{});
    const linked = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try t.expectEqualStrings("dawn", linked.settings.theme);
    try t.expectEqualStrings("symlink-model", linked.settings.model);

    const limit = 64 * 1024;
    const prefix = "{\"model\":\"m\"}";
    const over_staged = try a.alloc(u8, limit + 1);
    @memcpy(over_staged[0..prefix.len], prefix);
    @memset(over_staged[prefix.len..], ' ');
    try t.expectError(error.InvalidConfig, config.explain(a, t.io, tmp.dir, &env, .{ .target = .project, .config_json = over_staged }));
    const at_limit = over_staged[0..limit];
    try t.expectEqualStrings("\"m\"", item(try config.explain(a, t.io, tmp.dir, &env, .{ .target = .project, .config_json = at_limit }), "model").value);

    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = over_staged });
    try t.expectError(error.FileTooLarge, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = at_limit });
    try t.expectEqualStrings("m", (try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run)).settings.model);

    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    const proj_fifo = try std.process.run(a, t.io, .{ .argv = &.{ "mkfifo", ".hanu/config.json" }, .cwd = .{ .dir = tmp.dir } });
    try t.expect(proj_fifo.term.success());
    try t.expectError(error.UnsafeFile, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));

    const store_fifo = try std.process.run(a, t.io, .{ .argv = &.{ "mkfifo", "store/pipe.json" }, .cwd = .{ .dir = tmp.dir } });
    try t.expect(store_fifo.term.success());
    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    try tmp.dir.symLink(t.io, "../store/pipe.json", ".hanu/config.json", .{});
    try t.expectError(error.UnsafeFile, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));

    try tmp.dir.deleteFile(t.io, ".hanu/config.json");
    try tmp.dir.deleteFile(t.io, ".config/hanu/config.json");
    const user_fifo = try std.process.run(a, t.io, .{ .argv = &.{ "mkfifo", ".config/hanu/config.json" }, .cwd = .{ .dir = tmp.dir } });
    try t.expect(user_fifo.term.success());
    try t.expectError(error.UnsafeFile, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
}

test "Reader.get requires both the saved base and the trusted API to match" {
    const get = config.credentials.get;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try env.put("HANU_BASE_URL", "https://example.test/proxy/v1");
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try saveKey(a, tmp.dir, cfg, "fixture");

    try t.expectEqualStrings("fixture", (try get(a, t.io, cfg)).?);
    var other_base = cfg;
    other_base.urls = try transport.endpoints(a, "https://example.test/other/v1", cfg.api);
    try t.expectEqual(null, try get(a, t.io, other_base));
    var other_api = cfg;
    other_api.trusted_api = .messages;
    try t.expectEqual(null, try get(a, t.io, other_api));
}

test "display is a user preference, overridden by HANU_TUI" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const change = [_]config.Edit.Change{.{ .name = "tui", .text = "fullscreen" }};
    try t.expectError(error.UserOnlyKey, config.set(a, t.io, tmp.dir, &env, .project, &change));
    try config.set(a, t.io, tmp.dir, &env, .user, &change);
    try env.put("HANU_TUI", "default");
    const items = try config.explain(a, t.io, tmp.dir, &env, .{});
    const it = items[comptime config.schema.keyIndex("tui")];
    try t.expectEqualStrings("\"fullscreen\"", it.target.?);
    try t.expectEqualStrings("\"default\"", it.value);
    try t.expectEqualStrings("env", it.source);
    try env.put("HANU_TUI", "invalid");
    try t.expectError(error.InvalidConfig, config.explain(a, t.io, tmp.dir, &env, .{}));
}

test "symbols is a user preference, overridden by HANU_SYMBOLS" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const symbols = comptime config.schema.keyIndex("symbols");
    try t.expectEqualStrings("\"auto\"", (try config.explain(a, t.io, tmp.dir, &env, .{}))[symbols].value);
    try t.expectError(error.UserOnlyKey, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = "symbols", .text = "ascii" }}));
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "symbols", .text = "1" }}));
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "symbols", .text = "nerd" }});
    try t.expectEqualStrings("\"nerd\"", (try config.explain(a, t.io, tmp.dir, &env, .{}))[symbols].value);
    try env.put("HANU_SYMBOLS", "ascii");
    try t.expectEqualStrings("\"ascii\"", (try config.explain(a, t.io, tmp.dir, &env, .{}))[symbols].value);
    try env.put("HANU_SYMBOLS", "emoji");
    try t.expectError(error.InvalidConfig, config.explain(a, t.io, tmp.dir, &env, .{}));
}

test "saved key after overrides needs both trusted profile and normalized destination" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".config/hanu");
    try tmp.dir.createDirPath(t.io, ".hanu");
    const catalog = "{\"version\":1,\"models\":{\"a\":{\"api\":\"chat_completions\",\"profile\":\"glm\"}}}";
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".config/hanu/models.json", .data = catalog });
    try env.put("HANU_MODEL", "a");
    try env.put("HANU_BASE_URL", "https://gateway.invalid/v1");
    const good = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
    try saveKey(a, tmp.dir, good, "example-only");
    const changed = "{\"version\":1,\"models\":{\"a\":{\"profile\":\"kimi\"}}}";
    for ([_]bool{ false, true }) |different_profile| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/models.json", .data = if (different_profile) changed else catalog });
        for ([_]bool{ false, true }) |different_url| {
            try env.put("HANU_BASE_URL", if (different_url) "https://gateway.invalid/other" else "https://gateway.invalid/v1/chat/completions/");
            const cfg = try config.resolve(a, t.io, tmp.dir, &env, &.{}, .run);
            const auth = try config.auth.load(a, t.io, cfg, &env);
            try t.expectEqual(!different_url and !different_profile, auth.source == .saved);
            try t.expectEqual(auth.source == .saved, auth.key.len != 0);
        }
    }
}

test "model patches keep unrelated literals, edit prices together and never inject JSON" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const orig =
        \\{"version":1,"models":{"a":{"notes":"local","context_budget":0.2500,"context_window":18446744073709551615,"price":{"input":1.2300,"output":4.50}},"b":{"api":"messages","max_tokens":1}}}
    ;
    var patch: config.models.Patch = .{ .id = "a", .add = true };
    try t.expectError(error.DuplicateEntry, patch.apply(a, orig));
    patch.add = false;
    patch.fields.set(.output, "0.000000001");
    const out = try patch.apply(a, orig);
    for ([_][]const u8{ "local", "0.2500", "18446744073709551615", "1.2300", "0.000000001", "max_tokens" }) |literal| try t.expect(mem.find(u8, out, literal) != null);
    for ([_][]const u8{ "0.0000000001", "-1", "1E2", "01", "1,\"x\":1", "1." }) |bad| {
        patch.fields.set(.output, bad);
        try t.expectError(error.InvalidPrice, patch.apply(a, orig));
    }
}

test "named provider validation, single slash split and flat override isolation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const key = "providers";
    const body = "{\"api_key_env\":\"LOCAL_TOKEN\",\"base_url\":\"https://gw.invalid\",\"extra_headers\":{\"x-zone\":\"only-local\"},\"store\":true,\"transport\":\"sse\"}";
    try t.expectError(error.UserOnlyKey, config.set(a, t.io, tmp.dir, &env, .project, &.{.{ .name = key, .text = "{}" }}));
    for ([_][]const u8{ "", "Bad", "a/b", "x.y", "-a", "1a", "abcdefghijklmnopqrstuvwxyz0123456" }) |bad| {
        const text = try a.print("{{\"{s}\":{s}}}", .{ bad, body });
        try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = text }}));
    }
    const map = "{\"abc-1_\":" ++ body ++ "}";
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = key, .text = map }});
    try env.put("LOCAL_TOKEN", "local-only");
    try env.put("HANU_BASE_URL", "https://flat.invalid");
    try env.put("HANU_API_KEY_ENV", "FLAT_TOKEN");
    try env.put("FLAT_TOKEN", "other");
    try env.put("HANU_EXTRA_HEADERS", "{\"x-only-flat\":\"flat-value\"}");
    const flags = [_][]const u8{ "--model", "abc-1_/a/b", "--api-key-env", "FLAT_TOKEN", "--extra-headers", "{\"x-override\":\"ignored\"}" };
    for ([_]config.schema.ResolveOptions{ .run, .probe, .models }) |purpose| {
        const route = try config.gateway(a, t.io, tmp.dir, &env, &flags, purpose, true);
        const s = route.cfg.settings;
        try t.expectEqualStrings("a/b", s.wireModel());
        try t.expectEqualStrings("https://gw.invalid", route.cfg.urls.base);
        try t.expectEqualStrings("local-only", route.credential.key);
        try t.expectEqual(1, s.extra_headers.len);
        try t.expectEqualStrings("only-local", s.extra_headers[0].value);
        try t.expect(s.store and s.transport == .sse);
        try t.expectError(error.ProviderBaseConflict, config.resolve(a, t.io, tmp.dir, &env, &(flags ++ .{ "--base-url", "https://flat.invalid" }), purpose));
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, &.{ "--model", "abc-1_/" }, purpose));
    }
}

test "effort choices retain unknown support but never override API restrictions" {
    const messages: config.models.Entry = .{ .api = .messages };
    try t.expectEqual(null, messages.supports(.high));
    try t.expect(messages.allowedEfforts().contains(.high));
    for ([_]config.models.Effort{ .none, .minimal }) |level| {
        try t.expectEqual(@as(?bool, false), messages.supports(level));
        try t.expect(!messages.allowedEfforts().contains(level));
    }
    const limited: config.models.Entry = .{ .api = .messages, .efforts = &.{.low} };
    try t.expect(limited.supports(.low).? and !limited.supports(.high).?);
    try t.expect(limited.allowedEfforts().count() == 1 and limited.allowedEfforts().contains(.low));
}

test "all user-only keys reject a project reset before publication" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const env = std.process.Environ.Map.init(a);
    const names = [_][]const u8{ "providers", "base_url", "api_key_env", "worker_api_key_env", "aa_api_key_env", "rsi.mode", "mcp_servers", "extra_headers", "tui", "symbols", "notify", "store" };
    var found: usize = 0;
    for (config.keys) |key| {
        if (!key.user_only) continue;
        found += 1;
        try t.expectError(error.UserOnlyKey, config.Edit.prepare(a, t.io, tmp.dir, &env, .project, &.{.{ .name = key.name, .text = null }}, null));
    }
    try t.expectEqual(names.len, found);
    for (names) |name| try t.expect(config.schema.findKey(name).?.user_only);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, ".hanu", .{}));
}

test "runPurpose follows CLI > HANU_RUN_PURPOSE > normal and is never read from config.json" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    try t.expectEqual(config.RunPurpose.normal, try config.parseRunPurpose("normal"));
    try t.expectEqual(config.RunPurpose.eval, try config.parseRunPurpose("eval"));
    try t.expectEqual(config.RunPurpose.rsi, try config.parseRunPurpose("rsi"));
    for ([_][]const u8{ "", "NORMAL", "Eval", "0", "1", "test" }) |bad| {
        try t.expectError(error.InvalidRunPurpose, config.parseRunPurpose(bad));
    }

    var env = std.process.Environ.Map.init(a);
    try t.expectEqual(config.RunPurpose.normal, try config.runPurpose(&env, null));
    try t.expectEqual(config.RunPurpose.eval, try config.runPurpose(&env, .eval));

    try env.put("HANU_RUN_PURPOSE", "rsi");
    try t.expectEqual(config.RunPurpose.rsi, try config.runPurpose(&env, null));
    try t.expectEqual(config.RunPurpose.eval, try config.runPurpose(&env, .eval));
    try t.expectEqual(config.RunPurpose.normal, try config.runPurpose(&env, .normal));

    try env.put("HANU_RUN_PURPOSE", "invalid");
    try t.expectError(error.InvalidRunPurpose, config.runPurpose(&env, null));
    // Explicit CLI overrides even an invalid env value, matching runLimits precedence.
    try t.expectEqual(config.RunPurpose.rsi, try config.runPurpose(&env, .rsi));

    // config.json must not accept run_purpose.
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try tmp.dir.createDirPath(t.io, ".hanu");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = "{\"run_purpose\":\"eval\"}" });
    try t.expectError(error.UnknownField, config.resolve(a, t.io, tmp.dir, &env, &.{}, .run));
}

test "rsi.mode is user-only, strict, and readable offline without provider settings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    const index = comptime config.schema.keyIndex("rsi.mode");
    try t.expectEqual(.manual, try config.rsiMode(a, t.io, tmp.dir, &env, &.{}, null));
    try t.expectError(error.InvalidConfig, config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "rsi.mode", .text = "auto" }}));
    try config.set(a, t.io, tmp.dir, &env, .user, &.{.{ .name = "rsi.mode", .text = "off" }});
    try t.expectEqual(.off, try config.rsiMode(a, t.io, tmp.dir, &env, &.{}, null));
    try env.put("HANU_RSI_MODE", "manual");
    const items = try config.explain(a, t.io, tmp.dir, &env, .{});
    try t.expectEqualStrings("env", items[index].source);
    try t.expectEqualStrings("\"manual\"", items[index].value);
    const flags = &.{ "--rsi-mode", "off" };
    const cfg = try config.resolve(a, t.io, tmp.dir, &env, flags, .run);
    try t.expectEqual(.off, cfg.settings.rsi.mode);
    try t.expectEqual(.flag, cfg.settings.sources[index]);
    try env.put("HANU_RSI_MODE", "auto");
    try t.expectError(error.InvalidConfig, config.rsiMode(a, t.io, tmp.dir, &env, &.{}, null));
    try env.put("HANU_RSI_MODE", "manual");
    try env.put("HANU_EXTRA_HEADERS", "not JSON");
    try t.expectEqual(.off, try config.rsiMode(a, t.io, tmp.dir, &env, flags, null));
    try tmp.dir.createDirPath(t.io, ".hanu");
    for ([_][]const u8{ "\"off\"", "\"manual\"", "1", "\"1\"" }) |mode| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".hanu/config.json", .data = try a.print("{{\"rsi\":{{\"mode\":{s}}}}}", .{mode}) });
        try t.expectError(error.InvalidConfig, config.resolve(a, t.io, tmp.dir, &env, flags, .run));
        try t.expectError(error.InvalidConfig, config.rsiMode(a, t.io, tmp.dir, &env, flags, null));
    }
}
