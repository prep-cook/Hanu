const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const c = m.context;

const call = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"x\",\"args\":{\"command\":\"true\"}}]}\n";
const result = "{\"kind\":\"tool_output\",\"call_id\":\"x\",\"output\":\"\"}\n";
const user = "{\"kind\":\"user\",\"text\":\"hi\"}\n";
const note = "{\"kind\":\"note\",\"text\":\"summary\"}\n";
const done = "{\"kind\":\"assistant\",\"text\":\"ok\"}\n";

const h = blk: {
    @setEvalBranchQuota(10000);
    break :blk m.BlobHash.of("opaque");
};

test "closed working history rejects partial, repeated, crossing and unauthorized calls" {
    for ([_][]const u8{ "", note, user ++ done, user ++ call ++ result }) |ok| _ = try c.validateForTurn(t.allocator, ok, &.{}, &.{}, null);
    for ([_][]const u8{ "{}", user, result, call, call ++ user ++ result, call ++ result ++ result, call ++ result ++ call ++ result, "{\"kind\":\"other\"}\n" }) |bad| {
        if (c.validateForTurn(t.allocator, bad, &.{}, &.{}, null)) |_| return error.ExpectedInvalid else |_| {}
    }
    const text = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}\n", .{h.hex()});
    defer t.allocator.free(text);
    _ = try c.validateForTurn(t.allocator, text, &.{h}, &.{}, null);
    try t.expectError(error.UnauthorizedBlob, c.validateForTurn(t.allocator, text, &.{}, &.{}, null));
}

test "user_note_is_closed_not_output" {
    _ = try c.validateForTurn(t.allocator, note ++ user ++ note, &.{}, &.{}, null);
    _ = try c.validateForTurn(t.allocator, user ++ note, &.{}, &.{}, null);
    try t.expectError(error.UnclosedCalls, c.validateForTurn(t.allocator, call ++ note ++ result, &.{}, &.{}, null));
    try t.expectError(error.DuplicateCall, c.validateForTurn(t.allocator, call ++ result, &.{}, &.{"x"}, null));
}

test "one scan locates malformed lines and open groups without echoing draft content" {
    const pair = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"x\",\"args\":{\"command\":\"a\"}},{\"call_id\":\"y\",\"args\":{\"command\":\"b\"}}]}\n";
    const wrong = "{\"kind\":\"tool_output\",\"call_id\":\"y\",\"output\":\"\"}\n";
    const Case = struct { []const u8, anyerror, []const u8 };
    for ([_]Case{
        .{ "{", error.InvalidJsonl, "InvalidJsonl at line 1: syntax" },
        .{ note ++ "\n" ++ note, error.InvalidJsonl, "InvalidJsonl at line 2: syntax" },
        .{ "{\"role\":\"user\"}", error.InvalidJsonl, "InvalidJsonl at line 1: unknown field" },
        .{ "{\"type\":\"note\"}", error.InvalidJsonl, "InvalidJsonl at line 1: unknown field" },
        .{ note ++ "{}", error.InvalidJsonl, "InvalidJsonl at line 2: missing field" },
        .{ "{\"kind\":\"other\"}", error.InvalidJsonl, "InvalidJsonl at line 1: invalid value" },
        .{ "{\"kind\":\"note\",\"kind\":\"user\"}", error.InvalidJsonl, "InvalidJsonl at line 1: duplicate field" },
        .{ "{\"kind\":\"note\",\"text\":42}", error.InvalidJsonl, "InvalidJsonl at line 1: unexpected token" },
        .{ user, error.OpenTurn, "OpenTurn at EOF after 1; open user@1" },
        .{ call ++ note, error.UnclosedCalls, "UnclosedCalls at line 2; assistant@1 expects tool_output #1" },
        .{ pair ++ wrong ++ result, error.UnmatchedOutput, "UnmatchedOutput at line 2; assistant@1 expects tool_output #1" },
        .{ pair ++ result, error.OpenTurn, "OpenTurn at EOF after 2; assistant@1 expects tool_output #2" },
        .{ pair ++ result ++ result, error.UnmatchedOutput, "UnmatchedOutput at line 3; assistant@1 expects tool_output #2" },
        .{ pair ++ result ++ "{", error.InvalidJsonl, "InvalidJsonl at line 3: syntax; assistant@1 expects tool_output #2" },
    }) |case| {
        var pos: c.Position = undefined;
        var buf: [256]u8 = undefined;
        try t.expectError(case[1], c.validateForTurn(t.allocator, case[0], &.{}, &.{}, &pos));
        try t.expectEqualStrings(case[2], m.feedback.rejection(&buf, .{ .err = case[1], .at = pos }));
    }
}

test "receipt cwd is a single bounded JSON string or unknown, never a prefix" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const tool: m.ToolExec = .{ .call_id = "x", .exit_code = 1 };
    for ([_]m.ToolExec{
        .{ .call_id = "x", .cancelled = true, .exit_code = 0 },
        .{ .call_id = "x", .timed_out = true, .exit_code = 7 },
        .{ .call_id = "x" },
    }) |bad| {
        var invalid = bad;
        invalid.next_shell = .{ .cwd = "/bad" };
        try t.expectError(error.InvalidShellCommit, c.afterTool(.{ .cwd = "/" }, invalid));
    }
    const text = try m.feedback.formatForModel(ar.allocator(), .{}, tool, "/a \"\n\r\t\x1b\x7f\u{2028}", .{});
    try t.expectEqual(1, std.mem.countScalar(u8, text, '\n'));
    try t.expect(std.mem.endsWith(u8, text, " cwd=\"/a \\\"\\n\\r\\t\\u001b\\u007f\\u2028\"]"));
    for ([_][]const u8{ "/\xff", &@as([130]u8, @splat('\n')), &@as([256]u8, @splat('a')) }) |path| {
        try t.expect(std.mem.endsWith(u8, try m.feedback.formatForModel(ar.allocator(), .{}, tool, path, .{}), " cwd=?]"));
    }
}

test "every branch exposes only a closed prefix and resolved edit bytes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const calls = [_]m.Call{ .{ .call_id = "a", .args = .{ .command = "a" } }, .{ .call_id = "b", .args = .{ .command = "b" } } };
    const kinds = [_]m.NodeKind{ .{ .session_init = .{
        .initial_shell = .{ .cwd = "/" },
        .model = "m",
        .base_env_hash = h,
        .prompt_hash = h,
    } }, .{ .context_edit = .{ .prev_hash = m.BlobHash.of(""), .snapshot_blob = m.BlobHash.of(note) } }, .{ .user_message = .{ .text = "test" } }, .{ .model_turn = .{ .tool_calls = &calls } }, .{ .tool_exec = .{
        .call_id = "a",
        .exit_code = 0,
        .next_shell = .{ .cwd = "/next" },
    } }, .{ .tool_exec = .{ .call_id = "b" } }, .{ .model_turn = .{ .assistant_text = "alternate" } } };
    var nodes: [kinds.len]m.EventNode = undefined;
    for (&nodes, kinds, 0..) |*n, k, i| n.* = .{
        .id = @fromBackingInt(@intCast(i)),
        .parent_id = if (i == 0) null else @fromBackingInt(@intCast(if (i == 6) 1 else i - 1)),
        .kind = k,
    };
    const tree: m.EventTree = .{ .nodes = &nodes };
    const blobs = [_]c.ResolvedBlob{.{ .hash = m.BlobHash.of(note), .bytes = note }};
    const open = try c.materialize(a, tree, @fromBackingInt(@intCast(4)), &blobs);
    try t.expectEqualStrings(note, open.bytes);
    try t.expect(!open.closed);
    try t.expect(open.budget.usage.turn == 0 and open.budget.lineage_users == 0 and open.budget.last_in == null);
    try t.expectEqualStrings("/", open.shell.cwd);
    const whole = try c.materialize(a, tree, @fromBackingInt(@intCast(5)), &blobs);
    try t.expect(whole.closed);
    try t.expect(whole.budget.usage.turn == 1 and whole.budget.lineage_users == 1);
    try t.expectEqualStrings("/next", whole.shell.cwd);
    _ = try c.validateForTurn(a, whole.bytes, &.{}, &.{}, null);
    const branch = try c.materialize(a, tree, @fromBackingInt(@intCast(6)), &blobs);
    try t.expect(std.mem.find(u8, branch.bytes, "alternate") != null);
    try t.expectEqualStrings("/", branch.shell.cwd);
    try t.expectError(error.MissingBlob, c.materialize(a, tree, @fromBackingInt(@intCast(1)), &.{}));
}

test "start_dir is an escaped JSON string or unknown for invalid UTF-8" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const quoted = try m.prompt.build(ar.allocator(), "/a \"\\\n\t\x1b\u{2028}", "Linux", "bash", &.{}, .{});
    try t.expect(std.mem.startsWith(u8, quoted, "start_dir: \"/a \\\"\\\\\\n\\t\\u001b\\u2028\"\nos: Linux\n"));
    const invalid = try m.prompt.build(ar.allocator(), "/\xff", "Linux", "bash", &.{}, .{});
    try t.expect(std.mem.startsWith(u8, invalid, "start_dir: ?\nos: Linux\n"));
}

test "domain prompt and meter have bounded, shared facts" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const p = try m.prompt.build(a, "/tmp", "Linux", "bash", &.{"review: check changes"}, .{});
    try t.expect(std.mem.startsWith(u8, p, "start_dir: \"/tmp\"\nos: Linux\nshell: bash\n"));
    try t.expect(std.mem.find(u8, p, "$HANU_CONTEXT_FILE") != null);
    try t.expect(std.mem.find(u8, p, "Keep your plan in $HANU_TODO_FILE, one item per line: \"- [x] done\", \"- [>] current\", \"- [ ] pending\".") != null);
    try t.expect(std.mem.endsWith(u8, p, "- review: check changes\n"));
    for ([_][]const u8{ "kind", "note", "tool_calls", "tool_output", "opaque_refs", "last_in", "last_cached", "0*", "file", "total=", "?", "pre-edit" }) |fact| try t.expect(std.mem.find(u8, p, fact) != null);
    try t.expect(std.mem.find(u8, p, "soft=optional user budget") != null);
    for ([_][]const u8{ "461000", "922000", "600000" }) |value| try t.expect(std.mem.find(u8, p, value) == null);
    const initial: m.Budget = .{ .capacity = 123, .file = .{ .bytes = 47 } };
    const first = initial.measured(.{ .input = 6, .cached = 2, .output = 3, .cost_microusd = 41000 });
    var mixed = first.measured(.{ .input = 8, .output = 1, .elapsed_s = 3 });
    const tool: m.ToolExec = .{ .call_id = "x", .head_tail_output = "ok", .exit_code = 0 };
    try t.expectEqualStrings("ok\n[meter last_in=8/123(cfg) last_cached=0* file=47/8388608 total=14/2/4 cost=? turn=2 elapsed=3s result=exit:0]", try m.feedback.formatForModel(a, mixed, tool, null, .{}));
    try t.expectEqual(@as(?u8, 6), mixed.inputPercent());
    try t.expectEqual(@as(?u8, 14), mixed.cachePercent());
    mixed.last_stale = true;
    try t.expect(mixed.inputPercent() == null);
    try t.expectEqualStrings("ok\n[meter last_in=(pre-edit)/123(cfg) last_cached=? file=47/8388608 total=14/2/4 cost=? turn=2 elapsed=3s result=exit:0]", try m.feedback.formatForModel(a, mixed, tool, null, .{}));
    try t.expectEqualStrings("last_in=8(pre-edit)/123(cfg) last_cached=? last_out=1 · total_in=14 cached=2 (14%) total_out=4 cost=? turn=2 elapsed=3s · file=47/8388608 bytes rows=0 notes=0 users=0 lineage_users=0", try m.feedback.budgetSummary(a, mixed));
}

test "response charges round half up once before accumulation" {
    const price: m.Price = .{ .input = 150_000_000, .output = 50_000_000 };
    var usage: m.MeterSnapshot = .{ .input = 3, .output = 1 };
    var below = usage;
    (m.Price{ .input = price.input, .output = price.output - 1 }).charge(&below, true, 0);
    try t.expectEqual(@as(?u64, 0), below.cost_microusd);

    price.charge(&usage, true, 0);
    try t.expectEqual(@as(?u64, 1), usage.cost_microusd);
    var total: m.MeterSnapshot = .{};
    total.include(usage);
    total.include(usage);
    try t.expectEqual(@as(?u64, 2), total.cost_microusd);
}

test "cached tokens use the cache rate or fall back to the input rate" {
    var usage: m.MeterSnapshot = .{ .input = 5, .cached = 2, .output = 4 };
    const price: m.Price = .{ .input = 2 * m.Price.scale, .output = 3 * m.Price.scale };
    var discounted = price;
    discounted.cached_input = m.Price.scale;
    discounted.charge(&usage, true, 0);
    try t.expectEqual(@as(?u64, 20), usage.cost_microusd);

    price.charge(&usage, true, 0);
    try t.expectEqual(@as(?u64, 22), usage.cost_microusd);
}

test "write pricing partitions input and skips the write rate only at zero" {
    var p: m.Price = .{ .input = 4 * m.Price.scale, .cached_input = m.Price.scale, .output = 8 * m.Price.scale };
    var u: m.MeterSnapshot = .{ .input = 10, .cached = 3, .output = 7 };
    p.charge(&u, true, 0);
    try t.expectEqual(@as(?u64, 87), u.cost_microusd);
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
    p.cache_write = 5 * m.Price.scale;
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, 89), u.cost_microusd);
    p.charge(&u, true, null);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
    p.cached_input = null;
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, 98), u.cost_microusd);
    p.cache_write = 0;
    u.cached = 0;
    p.charge(&u, false, 2);
    try t.expectEqual(@as(?u64, 88), u.cost_microusd);
    try t.expect(u.cost_estimated);
}

test "write pricing rounds all four terms together half up" {
    var p: m.Price = .{ .input = 100_000_000, .cached_input = 100_000_000, .cache_write = 200_000_000, .output = 100_000_000 };
    var u: m.MeterSnapshot = .{ .input = 3, .cached = 1, .output = 1 };
    p.charge(&u, true, 1);
    try t.expectEqual(@as(?u64, 1), u.cost_microusd);
    p.cache_write = 199_999_999;
    p.charge(&u, true, 1);
    try t.expectEqual(@as(?u64, 0), u.cost_microusd);
}

test "write pricing rejects overflow rather than wrapping at u64 limits" {
    const max = std.math.maxInt(u64);
    var p: m.Price = .{ .input = max, .cache_write = m.Price.scale, .output = max };
    var u: m.MeterSnapshot = .{ .input = max };
    p.charge(&u, true, max);
    try t.expectEqual(@as(?u64, max), u.cost_microusd);
    p.cache_write = max;
    p.charge(&u, true, max);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
    u.input = m.Price.scale;
    p.charge(&u, true, m.Price.scale);
    try t.expectEqual(@as(?u64, max), u.cost_microusd);
    u.cached = 1;
    p.charge(&u, true, max);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
}

test "write pricing rejects overflowing token totals even at zero rates" {
    var u: m.MeterSnapshot = .{ .input = std.math.maxInt(u64), .output = 1 };
    (m.Price{ .input = 0, .output = 0 }).charge(&u, true, 0);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
}

test "an explicit zero price is known and displays as $0" {
    var usage: m.MeterSnapshot = .{ .input = 5, .cached = 2, .output = 4 };
    (m.Price{ .input = 0, .output = 0 }).charge(&usage, true, 0);
    var total: m.MeterSnapshot = .{};
    total.include(usage);
    try t.expectEqual(@as(?u64, 0), total.cost_microusd);
    var buf: [24]u8 = undefined;
    try t.expectEqualStrings("$0", m.feedback.cost(&buf, total));
}

test "missing cache reporting marks the charge and later totals as estimates" {
    const price: m.Price = .{ .input = 2 * m.Price.scale, .cached_input = m.Price.scale, .output = 0 };
    var exact: m.MeterSnapshot = .{ .input = 3 };
    var estimated = exact;
    price.charge(&exact, true, 0);
    price.charge(&estimated, false, 0);
    try t.expect(!exact.cost_estimated);
    try t.expect(estimated.cost_estimated);
    try t.expectEqual(@as(?u64, 6), estimated.cost_microusd);

    var total: m.MeterSnapshot = .{};
    total.include(exact);
    total.include(estimated);
    total.include(exact);
    var buf: [24]u8 = undefined;
    try t.expectEqualStrings("~$0.000018", m.feedback.cost(&buf, total));
}

test "an unknown charge makes the cumulative cost stay unknown" {
    const estimated: m.MeterSnapshot = .{ .cost_microusd = 7, .cost_estimated = true };
    var buf: [24]u8 = undefined;
    for ([_][2]m.MeterSnapshot{ .{ .{}, estimated }, .{ estimated, .{} } }) |turns| {
        var total: m.MeterSnapshot = .{};
        for (turns) |turn_usage| total.include(turn_usage);
        try t.expectEqual(@as(?u64, null), total.cost_microusd);
        try t.expectEqualStrings("?", m.feedback.cost(&buf, total));
    }
}

test "soft budget truncates only the latest input, without a 100 percent ceiling" {
    const root: m.Budget = .{ .capacity = 922000, .soft_budget = 461000 };
    try t.expect(root.softPercent() == null and !root.softExceeded());
    var b = root;
    for ([_]u64{ 0, 460999, 461000, 600000, 922000 }, [_]u128{ 0, 99, 100, 130, 200 }) |used, pct| {
        b = b.measured(.{ .input = used, .cached = used });
        try t.expectEqual(pct, b.softPercent().?);
        try t.expectEqual(pct >= 100, b.softExceeded());
    }
    const off = b.configured(922000, 0);
    try t.expect(off.softPercent() == null and !off.softExceeded());
    const max = std.math.maxInt(u64);
    try t.expectEqual(@as(u128, max), b.configured(0, 100).measured(.{ .input = max }).softPercent().?);
}

test "one-token soft budget preserves the entire percentage beyond u64" {
    var buf: [64]u8 = undefined;
    inline for ([_]u64{ std.math.maxInt(u64), 184467440737095516, 184467440737095517 }, .{
        "1844674407370955161500%", "18446744073709551600%", "18446744073709551700%",
    }) |used, rate| {
        const b: m.Budget = .{ .last_in = used, .soft_budget = 1 };
        try t.expectEqual(@as(u128, used) * 100, b.softPercent().?);
        try t.expectEqualStrings(" soft=1(" ++ rate ++ ")", m.feedback.softShare(&buf, b, .model));
        try t.expectEqualStrings(" · soft 1 (" ++ rate ++ ")", m.feedback.softShare(&buf, b, .human));
    }
}

test "soft meter and budget summary distinguish fresh, pre-edit and unknown input" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root: m.Budget = .{ .capacity = 922000, .soft_budget = 461000 };
    const b = root.measured(.{ .input = 600000, .cached = 300000 });
    const stale = b.projected(.{}, 0);
    const tool: m.ToolExec = .{ .call_id = "x", .exit_code = 0 };
    for ([_]m.Budget{ b, stale, root }, [_][]const u8{
        "last_in=600000/922000(cfg) soft=461000(130%) last_cached=300000",
        "last_in=(pre-edit)/922000(cfg) soft=461000(?) last_cached=?",
        "last_in=?/922000(cfg) soft=461000(?) last_cached=?",
    }, [_][]const u8{ "130%", "pre-edit (stale)", "?" }) |view, meter, share| {
        try t.expectStringStartsWith(try m.feedback.formatForModel(a, view, tool, null, .{}), try a.print("\n[meter {s} ", .{meter}));
        const fact = try a.print(" · soft 461000 ({s}) · ", .{share});
        try t.expect(std.mem.find(u8, try m.feedback.budgetSummary(a, view), fact) != null);
    }
    try t.expect(stale.softPercent() == null and !stale.softExceeded());
}

test "run limits replace only selected lineage fields and preserve unknown and estimated cost" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const tool: m.ToolExec = .{ .call_id = "x", .exit_code = 0 };
    var v: m.LimitView = .{ .limits = .{ .max_turns = 10, .max_cost_microusd = 500000, .timeout_ms = 1800000 }, .own = .{ .turns = 8, .estimated = true }, .total_cost_microusd = 420000, .elapsed_ms = 1473000 };
    const text = try m.feedback.formatForModel(ar.allocator(), .{}, tool, null, v);
    try t.expect(std.mem.find(u8, text, "cost=~$0.42/$0.50 turns=8/10 time=24m33s/30m result=exit:0]") != null);
    v.total_cost_microusd = null;
    v.limits.max_turns = null;
    v.limits.timeout_ms = null;
    try t.expect(std.mem.find(u8, try m.feedback.formatForModel(ar.allocator(), .{}, tool, null, v), "cost=?/$0.50 turn=0 elapsed=0s") != null);
}

test "same output distinguishes all Bash terminal states in the new meter" {
    const meter: m.Budget = .{};
    for ([_]?u8{ 0, 7, 137, 143, null }, [_]bool{ false, false, true, true, false }, [_]bool{ false, false, false, true, false }, [_][]const u8{ "exit:0", "exit:7", "timeout", "cancelled", "no_exit_code" }) |code, timeout, cancel, status| {
        const output = try m.feedback.formatForModel(t.allocator, meter, .{
            .call_id = "x",
            .head_tail_output = "same",
            .exit_code = code,
            .timed_out = timeout,
            .cancelled = cancel,
        }, null, .{});
        defer t.allocator.free(output);
        var buf: [160]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&buf, "same\n[meter last_in=?/? last_cached=? file=0/8388608 total=0/0/0 cost=? turn=0 elapsed=0s result={s}]", .{status}), output);
    }
}

test "pre-Wave-A history retains byte-identical context hash" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const old = "same\n[meter ctx=0/0 in=0 cached=0 out=0 cost=$0.000000 turn=0 elapsed=0s]";
    const nodes = [_]m.EventNode{
        .{
            .id = .root,
            .parent_id = null,
            .kind = .{ .session_init = .{
                .initial_shell = .{ .cwd = "/" },
                .model = "m",
                .base_env_hash = h,
                .prompt_hash = h,
            } },
        },
        .{
            .id = @fromBackingInt(1),
            .parent_id = .root,
            .kind = .{ .model_turn = .{ .tool_calls = &.{.{ .call_id = "x", .args = .{ .command = "false" } }} } },
        },
        .{
            .id = @fromBackingInt(2),
            .parent_id = @fromBackingInt(1),
            .kind = .{ .tool_exec = .{
                .call_id = "x",
                .head_tail_output = old,
                .exit_code = 1,
            } },
        },
    };
    const journal = try std.json.Stringify.valueAlloc(ar.allocator(), nodes, .{});
    try t.expect(std.mem.find(u8, journal, "\"description\"") == null);
    const snap = try c.materialize(ar.allocator(), .{ .nodes = &nodes }, nodes[2].id, &.{});
    const golden =
        \\{"kind":"assistant","text":"","tool_calls":[{"call_id":"x","name":"bash","args":{"command":"false","timeout_s":120}}]}
        \\{"kind":"tool_output","call_id":"x","output":"same\n[meter ctx=0/0 in=0 cached=0 out=0 cost=$0.000000 turn=0 elapsed=0s]"}
        \\
    ;
    try t.expectEqualStrings(golden, snap.bytes);
}

test "fuzz closed JSONL and arbitrary bytes" {
    try t.fuzz({}, fuzz, .{});
}

fn fuzz(_: void, s: *t.Smith) !void {
    var buf: [256]u8 = undefined;
    const n = s.valueRangeAtMost(u16, 0, 256);
    s.bytes(buf[0..n]);
    if (c.validateForTurn(t.allocator, buf[0..n], &.{}, &.{}, null)) |_| {} else |err| if (err == error.OutOfMemory) return err;
    const call2 = "{\"kind\":\"assistant\",\"tool_calls\":[{\"call_id\":\"a\",\"args\":{\"command\":\"a\"}},{\"call_id\":\"b\",\"args\":{\"command\":\"b\"}}]}\n";
    const shape = s.value(enum { valid, swapped, orphan, crossed, missing, duplicate });
    const a = t.allocator;
    const output = try std.json.Stringify.valueAlloc(a, .{
        .kind = "tool_output",
        .call_id = if (shape == .swapped) @as([]const u8, "b") else "a",
        .output = buf[0..n],
    }, .{});
    defer a.free(output);
    const tail = "{\"kind\":\"tool_output\",\"call_id\":\"b\",\"output\":\"\"}\n";
    const script = try std.mem.concat(a, u8, &.{ if (shape == .orphan) @as([]const u8, "") else user ++ call2, output, "\n", if (shape == .crossed) @as([]const u8, user) else "", if (shape == .missing) @as([]const u8, "") else tail, if (shape == .duplicate) @as([]const u8, tail) else "" });
    defer a.free(script);
    if (c.validateForTurn(a, script, &.{}, &.{}, null)) |_| try t.expect(shape == .valid) else |err| {
        if (err == error.OutOfMemory) return err;
        try t.expect(shape != .valid);
    }
}

test "edit cannot jump over an unfinished turn or borrow a future opaque reference" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const bytes = try a.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\"}}\n", .{h.hex()});
    const blobs = [_]c.ResolvedBlob{.{ .hash = m.BlobHash.of(bytes), .bytes = bytes }};
    var nodes = [_]m.EventNode{ .{
        .id = .root,
        .parent_id = null,
        .kind = .{ .session_init = .{
            .initial_shell = .{ .cwd = "/" },
            .model = "m",
            .prompt_hash = h,
            .base_env_hash = h,
        } },
    }, .{
        .id = @fromBackingInt(@intCast(1)),
        .parent_id = .root,
        .kind = .{ .user_message = .{ .text = "pending" } },
    }, .{
        .id = @fromBackingInt(@intCast(2)),
        .parent_id = @fromBackingInt(@intCast(1)),
        .kind = .{ .context_edit = .{ .prev_hash = m.BlobHash.of(""), .snapshot_blob = blobs[0].hash } },
    }, .{
        .id = @fromBackingInt(@intCast(3)),
        .parent_id = @fromBackingInt(@intCast(2)),
        .kind = .{ .model_turn = .{ .opaque_blobs = &.{h} } },
    } };
    try t.expectError(error.InvalidEditBase, c.materialize(a, .{ .nodes = &nodes }, nodes[3].id, &blobs));
    nodes[2].parent_id = .root;
    try t.expectError(error.UnauthorizedBlob, c.materialize(a, .{ .nodes = &nodes }, nodes[3].id, &blobs));
}

test "opaque spellings are mutually exclusive even when both refs are authorized" {
    const other = m.BlobHash.of("two");
    const bytes = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_ref\":\"{s}\",\"opaque_refs\":[\"{s}\"]}}", .{ h.hex(), other.hex() });
    defer t.allocator.free(bytes);
    try t.expectError(error.InvalidRow, c.validateForTurn(t.allocator, bytes, &.{ h, other }, &.{}, null));
    const plural = try t.allocator.print("{{\"kind\":\"assistant\",\"opaque_refs\":[\"{s}\",\"{s}\"]}}", .{ h.hex(), other.hex() });
    defer t.allocator.free(plural);
    _ = try c.validateForTurn(t.allocator, plural, &.{ h, other }, &.{}, null);
}

test "one execution vocabulary for terminal lines, interruptions and done" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var summary: m.TurnSummary = .{};
    try t.expect(try m.feedback.failureSummary(a, summary) == null);
    const results = [_]m.ToolExec{
        .{ .call_id = "ok", .exit_code = 0 },
        .{ .call_id = "fail", .exit_code = 7, .log_incomplete = true },
        .{ .call_id = "timeout", .exit_code = 143, .timed_out = true },
        .{ .call_id = "stop", .exit_code = 143, .timed_out = true, .cancelled = true },
        .{ .call_id = "no_exit" },
    };
    for (results, [_]m.CallState{ .ok, .failed, .timed_out, .cancelled, .failed }) |tool, expected| {
        try t.expectEqual(expected, tool.state());
        summary.include(tool);
    }
    try t.expectEqualStrings("Bash: 5 calls · 2 failed · 1 timed out · 1 cancelled", (try m.feedback.failureSummary(a, summary)).?);
    const line = try m.feedback.toolLine(a, .finished(results[1]));
    try t.expect(std.mem.find(u8, line, "failed exit=7") != null and std.mem.find(u8, line, "output incomplete") != null);
    const report = try m.feedback.interrupted(a, .{ .action = .cancel, .calls = &.{ .finished(results[0]), .finished(results[3]), .{
        .call_id = "last",
        .state = .not_started,
        .command = "echo deferred",
    } } });
    for ([_][]const u8{ "Result available", "partial side effects possible", "never started; no side effects", "Workspace files and Git are not reverted" }) |msg| try t.expect(std.mem.find(u8, report, msg) != null);
    try t.expectEqualStrings("incomplete · not in model context", m.feedback.incomplete(.@"error"));
    try t.expectEqualStrings("incomplete · stream cut off after tool work ran", m.feedback.incomplete(.stream_dropped_after_tool));
}

test "legacy IDs keep their positions and pending guidance quotes controls" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const intents = try m.Intent.join(a, &.{ "x", "old", "z" }, &.{ .{ .call_id = "z", .command = "echo \x1b" }, .{ .call_id = "x", .cwd = "/here" } });
    try t.expectEqualStrings("/here", intents[0].cwd);
    try t.expectEqualStrings("old", intents[1].call_id);
    try t.expectEqualStrings("", intents[1].command);
    const msg = try m.feedback.pendingEffects(a, intents);
    try t.expect(std.mem.findScalar(u8, msg, 27) == null);
    for ([_][]const u8{ "old", "/here", "echo", "not automatically rerun", "git status", "/ack-effects", "new session" }) |part| try t.expect(std.mem.find(u8, msg, part) != null);
}

test "unknown measurement, capacity, cost and cache denominator are not zero" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const root: m.Budget = .{};
    const zero = root.measured(.{ .output = 2 });
    try t.expect(root.last_in == null and root.last_cached == null and root.last_out == null);
    try t.expect(root.usage.turn == 0 and root.capacity == 0 and root.configured(1024, 0).inputPercent() == null);
    try t.expect(zero.last_in == 0 and zero.last_cached == 0 and zero.last_out == 2);
    for ([_]m.Budget{ root, zero }) |b| {
        try t.expect(b.inputPercent() == null and b.cachePercent() == null);
        const summary = try m.feedback.budgetSummary(a, b);
        try t.expect(std.mem.find(u8, summary, "cached=0 (?)") != null);
        try t.expect(std.mem.find(u8, summary, "cost=?") != null and std.mem.find(u8, summary, "$0") == null);
        if (b.usage.turn == 0) try t.expect(std.mem.startsWith(u8, summary, "last_in=?/? last_cached=? last_out=?"));
    }
    const absent = uncounted: {
        const before = root.configured(100, 10).measured(.{ .input = 50, .cached = 5, .output = 3, .cost_microusd = 7 });
        break :uncounted before.measured(.unreported);
    };
    try t.expect(absent.last_in == null and absent.last_cached == null and absent.last_out == null);
    try t.expect(absent.inputPercent() == null and absent.softPercent() == null and !absent.softExceeded());
    try t.expect(absent.usage.turn == 2 and absent.usage.input == 50 and absent.usage.cost_microusd == null and !absent.usage.cost_estimated);
    try t.expectEqual(0, root.measured(.{}).last_in.?);
    const uncached = zero.measured(.{ .input = 1 });
    try t.expect(uncached.cachePercent() == 0 and uncached.inputPercent() == null);
    try t.expectEqual(@as(?u8, 100), uncached.measured(.{ .input = std.math.maxInt(u64), .cached = std.math.maxInt(u64) }).cachePercent());
}

test "edit comparison matches repeated users by decoded text and compares every call argument" {
    const base = user ++ user ++ call ++ result;
    const reformatted = "{ \"text\" : \"h\\u0069\", \"kind\": \"user\" }\n";
    const changed = try c.editSummary(t.allocator, base, reformatted ++ done);
    try t.expectEqual(1, changed.users_removed);
    try t.expectEqual(0, changed.users_added);
    try t.expectEqual(0, changed.tools_altered);
    const extra = try c.editSummary(t.allocator, base, user ++ reformatted ++ user ++ done);
    try t.expectEqual(0, extra.users_removed);
    try t.expectEqual(1, extra.users_added);
    for ([_][]const u8{ ",\"cwd\":\"\"", ",\"timeout_s\":42", "" }, [_]usize{ 1, 1, 0 }) |args, expected| {
        const candidate = try t.allocator.print("{{\"kind\":\"assistant\",\"tool_calls\":[{{\"call_id\":\"x\",\"args\":{{\"command\":\"true\"{s}}}}}]}}\n" ++ "{s}", .{ args, result });
        defer t.allocator.free(candidate);
        const summary = try c.editSummary(t.allocator, base, candidate);
        try t.expectEqual(expected, summary.tools_altered);
    }
}

test "project prompt renders the relative path and truncation marker before skills" {
    const base = try m.prompt.build(t.allocator, "/repo/sub/deep", "Linux", "bash", &.{}, .{});
    defer t.allocator.free(base);
    const prompt = try m.prompt.build(t.allocator, "/repo/sub/deep", "Linux", "bash", &.{"demo"}, .{
        .project = .{ .parent_levels = 2, .text = "Run tests.", .truncated = true },
    });
    defer t.allocator.free(prompt);
    try t.expectStringStartsWith(prompt, base);
    try t.expectEqualStrings("\nProject instructions (AGENTS.md at ../../AGENTS.md):\nRun tests.\n[AGENTS.md truncated at 32 KiB]\n- demo\n", prompt[base.len..]);
}

test "S1 advisor can retrieve omitted notices" {
    const a = t.allocator;
    const text = try m.prompt.build(a, "/", "linux", "bash", &.{}, .{ .role = .advisor, .can_task = true });
    defer a.free(text);
    for ([_][]const u8{ "--cursor", "next_cursor", "running", "occupied" }) |term| try t.expect(std.mem.find(u8, text, term) != null);
    try t.expect(std.mem.find(u8, text, "Limit:") == null);
    const limited = try m.prompt.build(a, "/", "linux", "bash", &.{}, .{ .role = .advisor, .can_task = true, .auto_limit = 12800 });
    defer a.free(limited);
    try t.expect(std.mem.find(u8, limited, "Limit: 12800 automatic requests including tool follow-ups per human turn. ") != null);
}

test "Advisor core is fifteen lines; replacing it does not replace host facts" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const prompt = try m.prompt.build(a, "/", "Linux", "bash", &.{}, .{ .role = .advisor, .extra = "APPEND" });
    const body = std.mem.cut(u8, prompt, "You are Hanu Advisor.").?[1];
    try t.expectEqual(16, std.mem.count(u8, std.mem.cut(u8, body, "APPEND").?[0], "\n"));
    const replacement = try m.prompt.build(a, "/", "Linux", "bash", &.{}, .{
        .role = .advisor,
        .extra = "REPLACE",
        .replace = true,
    });
    try t.expect(std.mem.find(u8, replacement, "You are Hanu Advisor.") == null);
    try t.expect(std.mem.find(u8, replacement, "REPLACE\nHost: background tasks disabled.") != null);
    try t.expect(std.mem.find(u8, replacement, "$HANU_CONTEXT_FILE") != null);
}

test "both roles get one fixed Hanu CLI discovery line after the Bash paragraph" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    for ([_]m.Role{ .agent, .advisor }) |role| {
        const p = try m.prompt.build(ar.allocator(), "/", "Linux", "bash", &.{}, .{ .role = role });
        try t.expectEqual(1, std.mem.count(u8, p, "MCP"));
        try t.expect(std.mem.find(u8, p, "Inspect before repeating it.\nIf you need Hanu subcommands (MCP tools, skills, models, sessions, config, or feedback), run hanu --help in Bash.\n") != null);
    }
}

test "space separators and single-line controls differ from blank input" {
    for ([_]u21{ 0x20, 0xa0, 0x1680, 0x2000, 0x200a, 0x202f, 0x205f, 0x3000 }) |cp| {
        try t.expect(m.isSpaceSeparator(cp) and !m.isControlOrLineBreak(cp));
    }
    for ([_]u21{ 0, 9, 10, 0x1f, 0x7f, 0x85, 0x9f, 0x2028, 0x2029 }) |cp| {
        try t.expect(!m.isSpaceSeparator(cp) and m.isControlOrLineBreak(cp));
    }
    for ([_]u21{ 0x21, 0x7e, 0x200b, 0x202a, 0xfeff, '界' }) |cp| {
        try t.expect(!m.isSpaceSeparator(cp) and !m.isControlOrLineBreak(cp));
    }
    try t.expect(!m.isBlank("\x00") and m.isBlank("\t\u{2029}"));
}

test "a tool record without saved_bytes keeps its original bytes" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const old =
        \\{"call_id":"x","command":"true","effective_cwd":"/","exit_code":0,"timed_out":false,"cancelled":false,"head_tail_output":"ok","total_bytes":9,"spill_path":"artifacts/x.log","log_incomplete":true,"duration_ms":1,"next_shell":null}
    ;
    const tool = try std.json.parseFromSliceLeaky(m.ToolExec, a, old, .{});
    try t.expectEqualStrings(old, try std.json.Stringify.valueAlloc(a, tool, .{}));
}

test "a refusal prints its English text with the path in place" {
    const place = "~/.config/hanu";
    const file = place ++ "/config.json";
    inline for (comptime std.enums.values(m.Refusal.Cause), .{
        .{ place, place ++ " is a symbolic link; use a real directory" },
        .{ place, place ++ " is not a directory" },
        .{ place, place ++ " is not owned by you" },
        .{ place, "Group can write " ++ place ++ "; run chmod g-w " ++ place },
        .{ place, place ++ " is writable by others; run chmod o-w " ++ place },
        .{ place, place ++ " is writable by everyone; run chmod go-w " ++ place },
        .{ place, place ++ ": permission denied" },
        .{ file, "config.json: symbolic link; edit its target directly" },
        .{ file, file ++ " is not owned by you" },
        .{ file, "config.json is writable by others; run chmod go-w " ++ file },
        .{ file, "config.json: multiple hard links; edit the file directly" },
        .{ file, file ++ " is a symbolic link; use a regular file" },
        .{ "\"$HOME/x\"", "Credentials are readable by others; run chmod 600 \"$HOME/x\"" },
    }) |cause, case| try t.expectFmt(case[1], "{f}", .{m.Refusal{ .cause = cause, .path = case[0] }});
}

test "a user message without a command result keeps its bytes; one with it reads back" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const u8{
        \\{"user_message":{"text":"hi","source":"prompt"}}
        ,
        \\{"user_message":{"text":"hi","source":"steer","environment_notice":true}}
        ,
    }) |old| {
        const kind = try std.json.parseFromSliceLeaky(m.NodeKind, a, old, .{});
        try t.expectEqualStrings(old, try std.json.Stringify.valueAlloc(a, kind, .{}));
    }
    const kind: m.NodeKind = .{ .user_message = .{ .text = "", .shell = .{ .call_id = "user-1-1", .command = "ls", .exit_code = 0, .head_tail_output = "a.txt" } } };
    const text = try std.json.Stringify.valueAlloc(a, kind, .{});
    try t.expectEqualDeep(kind, try std.json.parseFromSliceLeaky(m.NodeKind, a, text, .{}));
}

const png = "\x89PNG\r\n\x1a\n";

test "an image is a PNG or JPEG by signature, up to 10 MiB, and 16 MiB fit one replay" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try t.expectEqual(.png, (try m.Image.init(a, png)).type);
    try t.expectEqual(.jpeg, (try m.Image.init(a, "\xff\xd8\xff\xe0")).type);
    for ([_][]const u8{ "", "GIF89a", png[0..7], "\xff\xd8", "photo.png" }) |bad| try t.expectError(error.UnsupportedImage, m.Image.init(a, bad));
    const data = try a.alloc(u8, m.Image.max_bytes + 1);
    @memset(data, 0);
    @memcpy(data[0..png.len], png);
    try t.expectError(error.ImageTooLarge, m.Image.init(a, data));
    var image = try m.Image.init(a, data[0..m.Image.max_bytes]);
    try t.expectEqual(10 << 20, image.bytes);
    const room = try m.Image.fit(m.Image.max_replay, &.{image});
    image.bytes = 6 << 20;
    try t.expectEqual(0, try m.Image.fit(room, &.{image}));
    image.bytes += 1;
    try t.expectError(error.TooManyImageBytes, m.Image.fit(room, &.{image}));
}

test "edits keep, move or drop the parent's images and never add one" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const x = try m.Image.init(a, png ++ "x");
    const y = try m.Image.init(a, png ++ "y");
    const row = struct {
        fn of(arena: std.mem.Allocator, text: []const u8, images: []const m.Image) ![]const u8 {
            return arena.print("{{\"kind\":\"user\",\"text\":\"{s}\",\"images\":{f}}}\n{{\"kind\":\"assistant\",\"text\":\"\"}}\n", .{ text, std.json.fmt(images, .{}) });
        }
    }.of;
    const dropped = "{\"kind\":\"user\",\"text\":\"one\"}\n{\"kind\":\"assistant\",\"text\":\"\"}\n";
    const kinds = [_]m.NodeKind{
        .{ .session_init = .{ .initial_shell = .{ .cwd = "/" }, .model = "m", .base_env_hash = h, .prompt_hash = h } },
        .{ .user_message = .{ .text = "one", .images = &.{ x, y } } },
        .{ .model_turn = .{} },
        .{ .user_message = .{ .text = "two", .images = &.{x} } },
        .{ .model_turn = .{ .status = .interrupted, .assistant_text = "cut" } },
        .{ .user_message = .{ .text = "lost", .images = &.{y} } },
        .{ .model_turn = .{ .status = .incomplete } },
        .{ .user_message = .{ .text = "plain" } },
        .{ .model_turn = .{} },
        .{ .context_edit = .{ .prev_hash = h, .snapshot_blob = m.BlobHash.of(dropped) } },
        .{ .context_edit = .{ .prev_hash = h, .snapshot_blob = m.BlobHash.of(try row(a, "one", &.{x})) } },
    };
    var nodes: [kinds.len]m.EventNode = undefined;
    for (&nodes, kinds, 0..) |*n, kind, i| n.* = .{ .id = @fromBackingInt(@intCast(i)), .parent_id = if (i == 0) null else @fromBackingInt(@intCast(i - 1)), .kind = kind };
    try t.expectEqualDeep(kinds[1], try std.json.parseFromSliceLeaky(m.NodeKind, a, try std.json.Stringify.valueAlloc(a, kinds[1], .{}), .{}));

    // An interrupted turn keeps its image. An incomplete one drops its message and image.
    const snap = try c.materialize(a, .{ .nodes = &nodes }, @fromBackingInt(8), &.{});
    try t.expectEqualDeep(@as([]const m.Image, &.{ x, y, x }), snap.images);
    try t.expect(std.mem.startsWith(u8, snap.bytes, try row(a, "one", &.{ x, y })));
    try t.expect(std.mem.endsWith(u8, snap.bytes, "}\n{\"kind\":\"user\",\"text\":\"plain\"}\n{\"kind\":\"assistant\",\"text\":\"\"}\n"));
    try t.expect(std.mem.find(u8, snap.bytes, "lost") == null);
    try t.expectEqual(2, (try c.materialize(a, .{ .nodes = &nodes }, @fromBackingInt(3), &.{})).images.len); // its turn is open

    var forged = x;
    forged.bytes -= 1;
    var retyped = x;
    retyped.type = .jpeg;
    const z = try m.Image.init(a, png ++ "z");
    for ([_]struct { []const m.Image, ?anyerror }{
        .{ &.{ x, y, x }, null },
        .{ &.{ x, x, y }, null },
        .{ &.{y}, null },
        .{ &.{}, null },
        .{ &.{ y, y }, error.UnauthorizedImage },
        .{ &.{ x, x, x }, error.UnauthorizedImage },
        .{ &.{z}, error.UnauthorizedImage },
        .{ &.{forged}, error.UnauthorizedImage },
        .{ &.{retyped}, error.UnauthorizedImage },
    }) |case| {
        const checked = c.validateEdit(a, try row(a, "moved", case[0]), &.{}, &.{}, null, &.{}, snap.images, null);
        if (case[1]) |err| try t.expectError(err, checked) else _ = try checked;
    }
    try t.expectError(error.InvalidRow, c.validateEdit(a, "{\"kind\":\"note\",\"text\":\"\",\"images\":[]}\n", &.{}, &.{}, null, &.{}, snap.images, null));

    // The second edit's parent no longer holds the image that the first one dropped.
    const blobs = [_]c.ResolvedBlob{ .{ .hash = m.BlobHash.of(dropped), .bytes = dropped }, .{ .hash = kinds[10].context_edit.snapshot_blob, .bytes = try row(a, "one", &.{x}) } };
    try t.expectEqual(0, (try c.materialize(a, .{ .nodes = &nodes }, @fromBackingInt(9), &blobs)).images.len);
    try t.expectError(error.UnauthorizedImage, c.materialize(a, .{ .nodes = &nodes }, @fromBackingInt(10), &blobs));

    const summary = try c.editSummary(a, try row(a, "one", &.{x}), dropped);
    try t.expect(summary.users_removed == 1 and summary.users_added == 1);
    try t.expectEqual(0, (try c.editSummary(a, try row(a, "one", &.{}), dropped)).users_removed);
    // Text that spells out a row with an image is still another row.
    const spelled = try std.json.Stringify.valueAlloc(a, .{ "one", &[_]m.Image{x} }, .{});
    const plain = try a.print("{{\"kind\":\"user\",\"text\":{f}}}\n{{\"kind\":\"assistant\",\"text\":\"\"}}\n", .{std.json.fmt(spelled, .{})});
    try t.expectEqual(1, (try c.editSummary(a, try row(a, "one", &.{x}), plain)).users_removed);
}

test "human input rejects only Unicode White_Space" {
    try t.expect(m.isBlank("\t\n\x0b\x0c\r \u{85}\u{a0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}"));
    for ([_][]const u8{ " \xff", "hi\u{3000}there", "\u{200b}", "\u{feff}" }) |s| try t.expect(!m.isBlank(s));
}

test "UTF-8 sanitization and bounding match full U+FFFD replacement at every boundary" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    try t.expectEqualStrings("plain", try m.sanitizeUtf8(a, "plain"));
    try t.expectEqualStrings("a\u{fffd}b", try m.sanitizeUtf8(a, "a\xffb"));

    var small: [10]u8 = undefined;
    try t.expectEqualStrings("a\u{fffd}b", m.utf8Bound(&small, "a\xffb"));
    try t.expectEqualStrings("aaaaaaa…", m.utf8Bound(&small, "aaaaaaaaa\xff"));
    try t.expectEqualStrings("🌐…", m.utf8Bound(&small, "🌐🌐🌐"));
    try t.expectEqualStrings("…", m.utf8Bound(small[0..3], "abcd"));
    try t.expectEqualStrings("a\u{fffd}\u{fffd}…", m.utf8Bound(&small, "a\x80\x80\x80\x80"));

    const cases = [_][]const u8{
        "",
        "abc",
        "\xff",
        "\x80\x80\x80\x80\x80",
        "a\xf0\x9f\x8c\x90b",
        "aa\xf0\x9f\x8c\x90\xff",
        "abc\xe2\x80",
        "界界界界",
        "🌐🌐\xff",
        "\xed\xa0\x80\xc0\xaf\xf4\x90\x80\x80",
    };
    for (cases) |input| {
        const full = try a.print("{f}", .{std.unicode.fmtUtf8(input)});
        for (3..14) |cap| {
            var buf: [14]u8 = undefined;
            const got = m.utf8Bound(buf[0..cap], input);
            try t.expect(got.len <= cap);
            try t.expect(std.unicode.utf8ValidateSlice(got));
            const expected = if (full.len <= cap)
                full
            else
                try a.print("{s}…", .{full[0..m.utf8PrefixEnd(full, cap - "…".len)]});
            try t.expectEqualStrings(expected, got);
        }
    }
}

test "bounded reads discard only an unfinished final codepoint on truncation" {
    const text = "ab¢界🌐";
    for ([_]usize{ 0, 1, 2, 2, 4, 4, 4, 7, 7, 7, 7, 11 }, 0..) |end, n| {
        try t.expectEqual(end, m.utf8PrefixEnd(text, n));
        try t.expectEqualStrings(text[0..end], try m.utf8ReadPrefix(text[0..n], true));
        if (n != end) try t.expectError(error.InvalidUtf8, m.utf8ReadPrefix(text[0..n], false));
    }
    try t.expectError(error.InvalidUtf8, m.utf8ReadPrefix("\xffa\xe2", true));
    try t.expectError(error.Utf8InvalidStartByte, m.utf8ReadPrefix("a\x80\x80\x80\x80", true));
}

test "handover receipt requires the exact final marker even when tool output has later diagnostics" {
    const id = "bg-18446744073709551615-1024-17";
    const line = "moved to background by the user, task ID " ++ id;
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings(line, try m.BashHandover.marker(&buf, id));
    try t.expectError(error.NoSpaceLeft, m.BashHandover.marker(&buf, &@as([256]u8, @splat('x'))));
    var move: m.BashHandover = .{
        .call_id = "run",
        .task_id = id,
        .slot = 0,
        .branch = "main",
        .command_hash = m.BlobHash.of("pwd"),
        .timeout_s = 1,
        .total_bytes = 0,
        .receipt = line,
        .outcome = .handed_to_background,
    };
    try move.validate();
    const later = line ++ "\n[limit]";
    try t.expect(move.matches(.{ .call_id = "run", .command = "pwd", .task_id = id, .head_tail_output = later }));
    move.receipt = later;
    try t.expectError(error.InvalidBackground, move.validate());
    move.receipt = "moved to background by the user, task ID bg-1-1-17";
    try t.expectError(error.InvalidBackground, move.validate());
    move.receipt = "x\n" ++ line;
    try t.expectError(error.InvalidBackground, move.validate());
    move.total_bytes = 1;
    try move.validate();
    move.receipt = "x" ++ line;
    try t.expectError(error.InvalidBackground, move.validate());
}

test "legacy ModelTurn reserializes byte-identically with unchanged checksum when new provenance fields are null" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const legacies = [_][]const u8{
        \\{"model":"gpt-5.4","assistant_text":"ok","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":10,"capacity":4096,"input":8,"cached":2,"output":2,"cost_microusd":null,"cost_estimated":false,"turn":1,"elapsed_s":1},"status":"completed"}
        ,
        \\{"model":"openai/gpt-5.4","provider":"openai","effort":"high","assistant_text":"cut","reasoning_summary":"","tool_calls":[],"opaque_blobs":[],"usage":{"context":0,"capacity":0,"input":0,"cached":0,"output":0,"cost_microusd":null,"cost_estimated":false,"turn":0,"elapsed_s":0},"status":"interrupted"}
        ,
    };
    for (legacies) |old| {
        const turn = try std.json.parseFromSliceLeaky(m.ModelTurn, a, old, .{});
        try t.expect(turn.route_key == null and turn.effective_prompt_hash == null and turn.run_purpose == null and turn.served_model == null and turn.system_fingerprint == null and turn.profile_hash == null);
        const reserialized = try std.json.Stringify.valueAlloc(a, turn, .{});
        try t.expectEqualStrings(old, reserialized);
        try t.expect(m.BlobHash.of(old).eql(m.BlobHash.of(reserialized)));
    }

    const with_provenance: m.ModelTurn = .{
        .model = "gpt-5.4",
        .effort = .high,
        .assistant_text = "done",
        .route_key = &m.BlobHash.of("route").hex(),
        .effective_prompt_hash = &m.BlobHash.of("prompt").hex(),
        .run_purpose = .eval,
        .served_model = "gpt-5.4-2026-01-01",
        .system_fingerprint = "fp_abc123",
        .profile_hash = &m.BlobHash.of("profile").hex(),
    };
    const encoded = try std.json.Stringify.valueAlloc(a, with_provenance, .{});
    try t.expect(std.mem.indexOf(u8, encoded, "\"profile_hash\":\"") != null);
    const decoded = try std.json.parseFromSliceLeaky(m.ModelTurn, a, encoded, .{});
    try t.expectEqualDeep(with_provenance, decoded);
}

test "RunPurpose parses strictly by name and HANU_RUN_PURPOSE is reserved" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    try t.expectEqual(m.RunPurpose.normal, try std.json.parseFromSliceLeaky(m.RunPurpose, a, "\"normal\"", .{}));
    try t.expectEqual(m.RunPurpose.eval, try std.json.parseFromSliceLeaky(m.RunPurpose, a, "\"eval\"", .{}));
    try t.expectEqual(m.RunPurpose.rsi, try std.json.parseFromSliceLeaky(m.RunPurpose, a, "\"rsi\"", .{}));
    for ([_][]const u8{ "0", "1", "\"0\"", "\"1\"", "\"NORMAL\"", "\"other\"" }) |bad| {
        try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(m.RunPurpose, a, bad, .{}));
    }
    try t.expect(m.reservedEnv("HANU_RUN_PURPOSE", &.{}));
}
