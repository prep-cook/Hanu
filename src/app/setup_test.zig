const std = @import("std");
const config = @import("config");
const Self = @import("setup.zig");
const Setup = @import("tui").Setup;
const Hidden = @import("tui").Config.Hidden;
const SyncFault = @import("sync_fault.zig");
const t = std.testing;
const Text = []const u8;

const typed = "offlineFixtureKey";
const dir = ".config/hanu/";

const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    s: Self = undefined,

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = t.tmpDir(.{}), .arena = .init(t.allocator), .env = undefined };
        f.env = .init(f.arena.allocator());
        try f.env.put("HOME", try f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator()));
        try f.tmp.dir.createDirPath(t.io, dir);
        try f.tmp.dir.createDirPath(t.io, ".hanu");
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
    fn put(f: *Fixture, path: Text, data: Text) !void {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }
    fn read(f: *Fixture, name: Text) !Text {
        return f.tmp.dir.readFileAlloc(t.io, try f.arena.allocator().print(dir ++ "{s}", .{name}), f.arena.allocator(), .unlimited);
    }
    fn open(f: *Fixture, flags: []const Text) !Setup.Service {
        return f.s.init(f.arena.allocator(), t.allocator, t.io, f.tmp.dir, &f.env, flags);
    }
    fn draft(f: *Fixture, service: Setup.Service, model: Text) Setup.Draft {
        return .{ .service = service, .url = f.s.offers.get(service).url, .key = .{ .typed = typed }, .model = model };
    }
    fn save(f: *Fixture, d: Setup.Draft) !?Setup.Trouble {
        return Self.save(&f.s, f.arena.allocator(), &d);
    }
    fn refuses(f: *Fixture, d: Setup.Draft, why: @FieldType(Setup.Trouble, "why"), detail: Text) !void {
        const trouble = (try f.save(d)).?;
        errdefer std.debug.print("{t} {s}\n", .{ trouble.why, trouble.detail });
        try t.expectEqual(why, trouble.why);
        try t.expectEqualStrings(detail, trouble.detail);
    }
    fn next(f: *Fixture) !config.auth.Gateway {
        return config.gateway(f.arena.allocator(), t.io, f.tmp.dir, &f.env, &.{}, .run, true);
    }
    fn opens(f: *Fixture, args: @import("cli.zig").Args) bool {
        return Self.opens(f.arena.allocator(), t.io, f.tmp.dir, &f.env, args);
    }
};

test "each service writes its own URL and API, and the next launch uses them" {
    for ([_]struct { Setup.Service, Text, Text, Text }{
        .{ .openai, "https://api.openai.com/v1/responses", "\"api\": \"responses\"", "OPENAI_API_KEY" },
        .{ .anthropic, "https://api.anthropic.com/v1/messages", "\"api\": \"messages\",\n      \"max_tokens\": 64000", "ANTHROPIC_API_KEY" },
        .{ .deepseek, "https://api.deepseek.com/chat/completions", "\"api\": \"chat_completions\",\n      \"profile\": \"deepseek\"", "DEEPSEEK_API_KEY" },
        .{ .glm, "https://api.z.ai/api/paas/v4/chat/completions", "\"api\": \"chat_completions\",\n      \"profile\": \"glm\"", "ZAI_API_KEY" },
        .{ .kimi, "https://api.moonshot.ai/v1/chat/completions", "\"api\": \"chat_completions\",\n      \"profile\": \"kimi\"", "MOONSHOT_API_KEY" },
        .{ .compatible, "https://relay.invalid/v1/responses", "\"api\": \"responses\"", "HANU_API_KEY" },
    }) |c| for ([_]bool{ true, false }) |paste| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        if (!paste) try f.env.put(c[3], typed);
        try t.expectEqual(if (paste) .openai else c[0], try f.open(&.{}));
        try t.expectEqual(!paste, f.s.offers.get(c[0]).live);
        var d = f.draft(c[0], "orion");
        if (c[0] == .compatible) d.url = "https://relay.invalid/v1";
        if (!paste) d.key = .environment;
        d.max_tokens = 64000;
        try t.expectEqual(null, try f.save(d));
        const next = try f.next();
        try t.expectEqualStrings(c[1], next.cfg.urls.http);
        try t.expectEqualStrings(typed, next.credential.key);
        try t.expectEqualStrings("orion", next.cfg.settings.model);
        try t.expect(std.mem.find(u8, try f.read("models.json"), c[2]) != null);
        const main = try f.read("config.json");
        try t.expect(std.mem.find(u8, main, if (paste) "\"HANU_API_KEY\"" else c[3]) != null);
        try t.expect(std.mem.find(u8, main, typed) == null and std.mem.find(u8, main, "theme") == null);
        if (paste) try t.expect(next.credential.source == .saved) else try t.expectError(error.FileNotFound, f.read("credentials"));
    };
}

test "setup saves the gateway's window only where the model has none and every budget still resolves" {
    const entry = "{\"version\":1,\"models\":{\"orion\":{\"api\":\"responses\"";
    const kept = "{\"version\":1,\"models\":{\"orion\":{\"api\":\"messages\",\"max_tokens\":64000}}}";
    const Case = struct { window: ?u64, output: ?u64 = null, saved: u64 = 0, service: Setup.Service = .openai, config: Text = "{}", catalog: Text = entry ++ "}}}", budget: Text = "" };
    for ([_]Case{
        .{ .window = 272000, .output = 128000, .saved = 272000 },
        .{ .window = 4000, .output = 4000, .saved = 4000 },
        .{ .window = null },
        .{ .window = 4000, .output = 4001 },
        .{ .window = 272000, .saved = 9000, .catalog = entry ++ ",\"context_window\":9000}}}" },
        .{ .window = 272000, .catalog = entry ++ ",\"context_window\":0}}}" },
        .{ .window = 272000, .saved = 272000, .config = "{\"context_budget\":8000}" },
        .{ .window = 7999, .config = "{\"context_budget\":8000}" },
        .{ .window = 7999, .catalog = entry ++ ",\"context_budget\":8000}}}" },
        .{ .window = 4096, .catalog = entry ++ "},\"local/orion\":{\"context_budget\":8000}}}" },
        .{ .window = 32000, .output = 16000, .service = .anthropic, .catalog = kept },
        .{ .window = 64000, .output = 128000, .saved = 64000, .service = .anthropic, .catalog = kept },
        .{ .window = 7999, .budget = "8000" },
        .{ .window = 272000, .saved = 272000, .budget = "0.5" },
    }) |c| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        errdefer std.debug.print("{any} {s} {s} {s}\n", .{ c.window, c.config, c.catalog, c.budget });
        try f.put(dir ++ "config.json", c.config);
        try f.put(dir ++ "models.json", c.catalog);
        if (c.budget.len != 0) try f.env.put("HANU_CONTEXT_BUDGET", c.budget);
        _ = try f.open(&.{});
        var d = f.draft(c.service, "orion");
        d.context_window = c.window;
        d.max_tokens = c.output;
        try t.expectEqual(null, try f.save(d));
        try t.expectEqual(c.saved, (try f.next()).cfg.settings.context_window);
    }
}

test "a base URL is named after the service setup knows, else after its host" {
    for ([_][2]Text{
        .{ "https://api.openai.com/v1", "OpenAI" },
        .{ "https://api.anthropic.com", "Anthropic" },
        .{ "https://API.deepseek.com/beta", "DeepSeek" },
        .{ "https://api.z.ai/api/paas/v4", "GLM" },
        .{ "https://api.moonshot.ai/v1", "Kimi" },
        .{ "http://127.0.0.1:8080/v1", "127.0.0.1" },
        .{ "nowhere", "?" },
    }) |c| try t.expectEqualStrings(c[1], Self.serviceName(c[0]));
}

test "setup opens for a chat without config and key, and for nothing else" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(f.opens(.{}));
    for ([_]@import("cli.zig").Args{ .{ .session = "x" }, .{ .cont = true }, .{ .fork = true }, .{ .pick = true } }) |args| try t.expect(!f.opens(args));
    // One variable alone is only a preset.
    try f.env.put("HANU_API_KEY", typed);
    try t.expect(f.opens(.{}));
    try t.expect(!f.opens(.{ .flags = &.{ "--base-url", "https://relay.invalid" } }));
    try f.env.put("HANU_BASE_URL", "https://relay.invalid");
    try t.expect(!f.opens(.{}));
    _ = f.env.swapRemove("HANU_API_KEY");
    try t.expect(f.opens(.{}));
    try f.env.put("HANU_AGENT_RUN", "1");
    try t.expect(!f.opens(.{}));
    _ = f.env.swapRemove("HANU_AGENT_RUN");
    for ([_]Text{ "config.json", "credentials" }) |name| {
        for ([_]Text{ "{}", "{" }) |data| {
            const path = try f.arena.allocator().print(dir ++ "{s}", .{name});
            try f.put(path, data);
            try t.expect(!f.opens(.{}));
            try f.tmp.dir.deleteFile(t.io, path);
        }
    }
    try t.expect(f.opens(.{}));
    try f.env.put("HOME", "relative");
    try t.expect(!f.opens(.{}));
}

test "a new service drops what it cannot use, keeps the rest and shows what Bash will see" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("RELAY_KEY", "relay-fixture");
    try f.put(dir ++ "config.json",
        \\{"base_url":"https://relay.invalid/v1","api_key_env":"RELAY_KEY","model":"old","theme":"moon","store":true,
        \\ "transport":"ws","reasoning_effort":"medium","extra_headers":{"X-Relay":"header-fixture"},"skills_dirs":["a"]}
    );
    try f.put(dir ++ "models.json",
        \\{"version":1,"models":{"old":{"api":"responses","efforts":["medium"],"notes":"kept"}}}
    );
    try t.expectEqual(.compatible, try f.open(&.{}));
    try t.expect(f.s.offers.get(.compatible).live);
    try t.expectEqualStrings("RELAY_KEY", f.s.offers.get(.compatible).variable);
    // The same choice again removes nothing.
    var same = f.draft(.compatible, "old");
    same.key = .environment;
    try t.expectEqual(null, try f.save(same));
    try t.expect(std.mem.find(u8, try f.read("config.json"), "header-fixture") != null);

    _ = try f.open(&.{});
    var d = f.draft(.deepseek, "");
    d.url = "http://127.0.0.1:1/v1";
    try t.expect(Self.connect(&f.s, f.arena.allocator(), &d).trouble.why == .unreachable_host);
    d.model = "old";
    try t.expectEqualStrings("RELAY_KEY", Self.review(&f.s, f.arena.allocator(), &d).exposed);
    try t.expectEqual(null, try f.save(d));
    const main = try f.read("config.json");
    for ([_]Text{ "extra_headers", "transport", "store", "reasoning_effort" }) |gone| try t.expect(std.mem.find(u8, main, gone) == null);
    for ([_]Text{ "moon", "skills_dirs" }) |kept| try t.expect(std.mem.find(u8, main, kept) != null);
    const catalog = try f.read("models.json");
    try t.expect(std.mem.find(u8, catalog, "efforts") == null and std.mem.find(u8, catalog, "kept") != null);
    _ = try f.next();
}

test "whatever overrides the choice is named, and nothing is written" {
    const Case = struct { env: ?[2]Text = null, flags: []const Text = &.{}, says: Text };
    for ([_]Case{
        .{ .env = .{ "HANU_BASE_URL", "https://else.invalid" }, .says = "HANU_BASE_URL" },
        .{ .env = .{ "HANU_API_KEY_ENV", "OTHER" }, .says = "HANU_API_KEY_ENV" },
        .{ .env = .{ "HANU_API_KEY", "other-fixture" }, .says = "HANU_API_KEY" },
        .{ .env = .{ "HANU_MODEL", "else" }, .says = "HANU_MODEL" },
        .{ .flags = &.{ "--base-url", "https://else.invalid" }, .says = "--base-url" },
        .{ .flags = &.{ "--api-key-env", "OTHER" }, .says = "--api-key-env" },
        .{ .flags = &.{ "--model", "else" }, .says = "--model" },
    }) |c| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        if (c.env) |pair| try f.env.put(pair[0], pair[1]);
        _ = try f.open(c.flags);
        try f.refuses(f.draft(.anthropic, "orion"), .overridden, c.says);
        for ([_]Text{ "config.json", "models.json", "credentials" }) |name| try t.expectError(error.FileNotFound, f.read(name));
    }
}

test "a save stops on changed or unsafe files, reflections and named providers, and names a partial write" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.open(&.{});
    try f.refuses(f.draft(.openai, "x-" ++ typed), .reflected, "");
    try f.refuses(f.draft(.openai, "not an id"), .bad_model, "");
    var plain = f.draft(.compatible, "orion");
    plain.url = "http://relay.invalid/v1";
    try f.refuses(plain, .failed, "InsecureHttp");
    var late: SyncFault = .init(.credentials);
    defer late.deinit();
    f.s.files.source.io = late.io();
    try f.refuses(f.draft(.openai, "orion"), .partial, "models.json, credentials");
    // Never again from the same snapshot.
    try f.refuses(f.draft(.openai, "orion"), .changed, "");
    try t.expectError(error.FileNotFound, f.read("config.json"));

    // OpenAI and compatible gateways share one saved record.
    _ = try f.open(&.{});
    try t.expectEqualStrings("https://api.openai.com/v1", f.s.offers.get(.compatible).record.?);
    var last: SyncFault = .init(.@"config.json");
    defer last.deinit();
    f.s.files.source.io = last.io();
    plain.confirmed = true;
    try t.expectEqual(null, try f.save(plain)); // written, only the sync failed

    try f.put(dir ++ "config.json",
        \\{"providers":{"one":{"base_url":"https://one.invalid","api_key_env":"ONE"}}}
    );
    _ = try f.open(&.{});
    try f.refuses(f.draft(.openai, "one/x"), .collision, "");
    try f.put(dir ++ "credentials", "{");
    _ = try f.open(&.{});
    try f.refuses(f.draft(.openai, "orion"), .unsafe, "");
    try t.expectEqualStrings("{", try f.read("credentials"));
}

test "a project changes neither what setup saves nor what it refuses" {
    const catalog = "{\"version\":1,\"models\":{\"orion\":{\"api\":\"responses\"";
    const Case = struct { service: Setup.Service = .glm, config: Text = "{}", catalog: Text = catalog ++ "}}}", refused: bool = false };
    for ([_]Case{
        .{},
        .{ .config = "{\"model\":\"orion\",\"transport\":\"ws\",\"theme\":\"moon\"}" },
        .{ .service = .openai, .config = "{\"reasoning_effort\":\"medium\"}", .catalog = catalog ++ ",\"efforts\":[\"high\"],\"default_effort\":\"high\"}}}" },
        .{ .service = .openai, .config = "{\"context_budget\":8000}", .catalog = catalog ++ ",\"context_window\":10000}}}" },
        .{ .service = .openai, .catalog = catalog ++ ",\"efforts\":[\"high\"]}}}", .refused = true },
    }) |c| {
        var outside: [3]Text = undefined;
        var kept = std.heap.ArenaAllocator.init(t.allocator);
        defer kept.deinit();
        for ([_][2]Text{
            .{ "config.json", "{}" },
            .{ "config.json", "{\"model\":\"else\"}" },
            .{ "config.json", "{\"model\":\"orion\",\"reasoning_effort\":\"high\"}" },
            .{ "config.json", "{\"reasoning_effort\":\"low\"}" },
            .{ "config.json", "{\"context_window\":4000,\"context_budget\":1000}" },
            .{ "config.json", "{\"theme\":\"missing\"}" },
            .{ "config.json", "{" },
            .{ "models.json", "{\"version\":1,\"models\":{\"orion\":{\"api\":\"chat_completions\",\"profile\":\"glm\"}}}" },
            .{ "models.json", "{\"version\":1,\"models\":{\"orion\":{\"efforts\":[\"medium\"],\"context_window\":4000}}}" },
        }, 0..) |project, i| {
            var f: Fixture = undefined;
            try f.init();
            defer f.deinit();
            errdefer std.debug.print("{s} in a project with {s}\n", .{ c.config, project[1] });
            try f.put(dir ++ "config.json", c.config);
            try f.put(dir ++ "models.json", c.catalog);
            const path = try f.arena.allocator().print(".hanu/{s}", .{project[0]});
            try f.put(path, project[1]);
            try t.expectEqual(.openai, try f.open(&.{}));
            try t.expectEqual(null, f.s.start);
            const trouble = try f.save(f.draft(c.service, "orion"));
            if (c.refused) try t.expectEqual(.effort, trouble.?.why) else try t.expectEqual(null, trouble);
            for ([_]Text{ "config.json", "models.json", "credentials" }, &outside) |name, *expected| {
                const bytes = f.read(name) catch "";
                if (i == 0) expected.* = try kept.allocator().dupe(u8, bytes) else try t.expectEqualStrings(expected.*, bytes);
            }
            try f.tmp.dir.deleteFile(t.io, path);
            if (!c.refused) try t.expectEqual(f.s.offers.get(c.service).url.len, (try f.next()).cfg.settings.base_url.len);
        }
    }
}

test "a save that the next chat would refuse is refused" {
    for ([_][3]Text{
        .{ "HANU_WORKER_API_KEY_ENV", "UNSET", "worker_api_key_env" },
        .{ "HANU_THEME", "missing", "HANU_THEME" },
    }) |c| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.env.put(c[0], c[1]);
        _ = try f.open(&.{});
        const trouble = (try f.save(f.draft(.openai, "orion"))) orelse return error.Saved;
        try t.expectEqualStrings(c[2], trouble.detail);
        try t.expectError(error.FileNotFound, f.read("config.json"));
    }
}

test "setup repairs files that no longer fit together, and never replaces one it cannot read" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Stopped after models.json: the model has its new API, config.json the old transport.
    try f.put(dir ++ "config.json", "{\"base_url\":\"https://relay.invalid/v1\",\"model\":\"orion\",\"transport\":\"ws\",\"theme\":\"moon\"}");
    try f.put(dir ++ "models.json", "{\"version\":1,\"models\":{\"orion\":{\"api\":\"chat_completions\",\"profile\":\"glm\"}}}");
    try t.expectError(error.InvalidConfig, f.next());
    try t.expectEqual(.openai, try f.open(&.{}));
    try t.expectEqualStrings("defaults", @tagName(f.s.start.?.why));
    try t.expectEqual(null, try f.save(f.draft(.glm, "orion")));
    try t.expectEqualStrings("https://api.z.ai/api/paas/v4/chat/completions", (try f.next()).cfg.urls.http);
    try t.expect(std.mem.find(u8, try f.read("config.json"), "moon") != null);

    for ([_]Text{ "{", "{\"theme\":5}" }) |broken| {
        try f.put(dir ++ "config.json", broken);
        _ = try f.open(&.{});
        try t.expectEqualStrings("unusable", @tagName(f.s.start.?.why));
        try f.refuses(f.draft(.glm, "orion"), .unusable, "");
        try t.expectEqualStrings(broken, try f.read("config.json"));
    }
}

test "a first save makes a missing XDG_CONFIG_HOME" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("XDG_CONFIG_HOME", try f.arena.allocator().print("{s}/xdg/config", .{f.env.get("HOME").?}));
    _ = try f.open(&.{});
    try t.expectEqual(null, try f.save(f.draft(.openai, "orion")));
    try t.expectEqualStrings("orion", (try f.next()).cfg.settings.model);
}

test "a request needs neither a model nor the exact spelling of the URL" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = "{\"base_url\":\"https://relay.invalid/v1\",\"model\":\"old\",\"context_budget\":0.5}";
    try f.put(dir ++ "config.json", before);
    try f.put(dir ++ "models.json", "{\"version\":1,\"models\":{\"old\":{\"api\":\"responses\",\"context_window\":1000}}}");
    for (0..2) |_| {
        _ = try f.open(&.{});
        var d = f.draft(.compatible, "");
        d.url = "http://127.0.0.1:1/v1";
        const trouble = Self.connect(&f.s, f.arena.allocator(), &d).trouble;
        errdefer std.debug.print("{t} {s}\n", .{ trouble.why, trouble.detail });
        try t.expectEqual(.unreachable_host, trouble.why);
        try f.env.put("HANU_BASE_URL", "http://127.0.0.1:1/v1/");
    }
}

test "a save leaves no copy of the key in memory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const storage = try f.arena.allocator().alloc(u8, 4 * 1024 * 1024);
    @memset(storage, 0);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    const gpa = fixed.allocator();
    var memory = std.heap.ArenaAllocator.init(Hidden.wiping(&gpa));
    _ = try f.s.init(memory.allocator(), gpa, t.io, f.tmp.dir, &f.env, &.{});
    const d = f.draft(.openai, "orion");
    try t.expectEqual(null, Self.save(&f.s, memory.allocator(), &d));
    memory.deinit();
    try t.expect(std.mem.find(u8, storage, typed) == null);
}

test "setup explains a refused credentials directory before connecting or saving" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.rename(".config", f.tmp.dir, "dotfiles", t.io);
    try f.tmp.dir.symLink(t.io, "dotfiles", ".config", .{ .is_directory = true });
    try f.env.put("XDG_CONFIG_HOME", try f.arena.allocator().print("{s}/xdg", .{f.env.get("HOME").?}));
    _ = try f.open(&.{});
    var draft = f.draft(.compatible, "orion");
    draft.url = "http://127.0.0.1:1/v1";
    const trouble = Self.connect(&f.s, f.arena.allocator(), &draft).trouble;
    const want: config.files.Refusal = .{ .cause = .symlink, .path = "~/.config" };
    try t.expectEqualDeep(want, trouble.refusal.?);
    try t.expectEqualDeep(trouble, (try f.save(draft)).?);
}

test "setup names settings others can change, at the start and while it is open" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put(dir ++ "config.json", "{}");
    const file = try f.tmp.dir.openFile(t.io, dir ++ "config.json", .{ .mode = .read_write });
    defer file.close(t.io);
    const want: config.files.Refusal = .{ .cause = .file_writable, .path = "~/.config/hanu/config.json" };
    _ = try f.open(&.{});
    const draft = f.draft(.openai, "orion");
    try file.setPermissions(t.io, .fromMode(0o666));
    try t.expectEqualDeep(Setup.Trouble{ .why = .failed, .refusal = want }, (try f.save(draft)).?);
    _ = try f.open(&.{});
    try t.expectEqualDeep(Setup.Trouble{ .why = .unusable, .refusal = want }, (try f.save(draft)).?);
    try t.expectEqualStrings("{}", try f.read("config.json"));
}
