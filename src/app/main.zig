const std = @import("std");
const config = @import("config");
const provider = @import("hanu_provider");
const usage =
    \\Usage: hanu <probe|skills> [options]
    \\  probe    Send one authenticated store:false Responses request per selected transport.
    \\           auto checks both. No retries. No key: SKIP (exit 77); any failed check: exit 1.
    \\  skills   Print the bounded, sorted local skill index.
    \\Options: --base-url URL  --transport auto|ws|sse  --model MODEL  --api-key-env NAME
    \\         --auto-retry | --no-auto-retry  --retry-max N  --retry-max-delay-ms MS
    \\Environment: HANU_BASE_URL, HANU_MODEL, HANU_TRANSPORT, HANU_API_KEY_ENV,
    \\             HANU_AUTO_RETRY, HANU_RETRY_MAX, HANU_RETRY_MAX_DELAY_MS.
    \\Precedence: CLI > HANU_* environment > .hanu/config.json > ~/.config/hanu/config.json.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &stdout.interface;
    if (args.len < 2 or std.mem.eql(u8, args[1], "--help")) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    const command = std.meta.stringToEnum(enum { skills, probe }, args[1]) orelse {
        try out.writeAll(usage);
        try out.flush();
        return 2;
    };
    const cfg = try config.load(arena, init.io, .cwd(), init.environ_map, args[2..]);
    switch (command) {
        .skills => {
            const idx = try config.skills.scan(arena, init.io, .cwd(), cfg.settings.skills_dirs, cfg.home);
            for (idx.entries[0..idx.len]) |*s| try out.print("{s}\n", .{s.text()});
            if (idx.truncated) std.log.warn("skill index truncated at 64 entries or 160 characters", .{});
        },
        .probe => {
            const key = init.environ_map.get(cfg.settings.api_key_env) orelse "";
            if (key.len == 0) {
                try out.print("SKIP: {s} is unset or empty; no gateway request sent\n", .{cfg.settings.api_key_env});
                try out.flush();
                return 77;
            }
            var failed = false;
            for ([_]provider.Wire{ .ws, .sse }) |wire| {
                if ((cfg.settings.transport == .ws and wire == .sse) or (cfg.settings.transport == .sse and wire == .ws)) continue;
                const result = provider.run(init.gpa, init.io, .{ .http_url = cfg.urls.http, .key = key, .model = cfg.settings.model, .wire = wire }) catch |err| {
                    try out.print("{t} FAIL: {t}\n", .{ wire, err });
                    failed = true;
                    continue;
                };
                switch (result) {
                    .http_status => |s| {
                        try out.print("{t} FAIL: HTTP {d}\n", .{ wire, @backingInt(s) });
                        failed = true;
                    },
                    .completed => |u| try out.print("{t} PASS: response.completed; store=false requested; input={d} output={d}\n", .{ wire, u.input_tokens, u.output_tokens }),
                }
            }
            try out.flush();
            return @intFromBool(failed);
        },
    }
    try out.flush();
    return 0;
}

test "app assembles the headless frontend and runtime" {
    _ = @import("headless");
    _ = @import("hanu_runtime");
}
