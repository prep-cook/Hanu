const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const po = m.prompt_overlay;

test "prompt_overlay parses valid agent and advisor overlays with optional evidence_refs" {
    const raw =
        \\{
        \\  "version": 1,
        \\  "base_prompt_version": 1,
        \\  "role": "agent",
        \\  "rules": [
        \\    {
        \\      "id": "ctx-keep-constraints",
        \\      "text": "When trimming context, keep active build requirements.\nKeep\ttabs too.",
        \\      "evidence_refs": ["fb-19", "ctx-01"]
        \\    },
        \\    {
        \\      "id": "unicode-rule_2.0",
        \\      "text": "保留离线构建约束 — keep UTF-8 clean."
        \\    }
        \\  ]
        \\}
    ;
    const ov = try po.parse(t.allocator, raw);
    defer ov.deinit(t.allocator);

    try t.expectEqual(@as(u32, 1), ov.version);
    try t.expectEqual(@as(u32, 1), ov.base_prompt_version);
    try t.expectEqual(m.Role.agent, ov.role);
    try t.expectEqual(@as(usize, 2), ov.rules.len);
    try t.expectEqualStrings("ctx-keep-constraints", ov.rules[0].id);
    try t.expectEqualStrings("When trimming context, keep active build requirements.\nKeep\ttabs too.", ov.rules[0].text);
    try t.expectEqual(@as(usize, 2), ov.rules[0].evidence_refs.len);
    try t.expectEqualStrings("fb-19", ov.rules[0].evidence_refs[0]);
    try t.expectEqualStrings("ctx-01", ov.rules[0].evidence_refs[1]);
    try t.expectEqual(@as(usize, 0), ov.rules[1].evidence_refs.len);
    try po.checkCompatibility(ov, .agent);
    try t.expectError(error.OverlayRoleMismatch, po.checkCompatibility(ov, .advisor));

    // Empty rules array is valid for both roles.
    const empty = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}");
    defer empty.deinit(t.allocator);
    try t.expectEqual(m.Role.advisor, empty.role);
    try t.expectEqual(@as(usize, 0), empty.rules.len);
    try po.checkCompatibility(empty, .advisor);
    try t.expectError(error.OverlayRoleMismatch, po.checkCompatibility(empty, .agent));

    // Distinct base_prompt_version parses cleanly, then fails checkCompatibility.
    const v2 = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":2,\"role\":\"agent\",\"rules\":[]}");
    defer v2.deinit(t.allocator);
    try t.expectError(error.IncompatibleOverlayVersion, po.checkCompatibility(v2, .agent));
}

test "prompt_overlay rejects unknown fields, core_mode, duplicate keys, bad types, trailing tokens and bad UTF-8" {
    const invalid_cases = [_][]const u8{
        // Not an object or syntax error
        "",
        "[]",
        "null",
        "{",
        // Missing required fields
        "{}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\"}",
        "{\"version\":1,\"base_prompt_version\":1,\"rules\":[]}",
        "{\"version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        // Forbidden / unknown top-level fields
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[],\"core_mode\":\"replace\"}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[],\"timestamp\":123}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[],\"proposal_id\":\"p1\"}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[],\"extra\":true}",
        // Duplicate keys (top-level and nested)
        "{\"version\":1,\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"id\":\"r2\",\"text\":\"hi\"}]}",
        // Trailing tokens
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]} {}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]} 1",
        // Floats, strings, booleans or invalid ints for numeric fields
        "{\"version\":\"1\",\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1.0,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1e0,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":true,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":0,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":-1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":1.0,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":\"1\",\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":4294967296,\"role\":\"agent\",\"rules\":[]}",
        // Invalid role or rules container
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"worker\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":1,\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":{}}",
        // Invalid rule entries
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[\"raw\"]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"text\":\"hi\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"hi\",\"core_mode\":\"replace\"}]}",
        // Invalid rule IDs
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"\",\"text\":\"hi\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\".\",\"text\":\"hi\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"..\",\"text\":\"hi\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"a/b\",\"text\":\"hi\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"a b\",\"text\":\"hi\"}]}",
        // Invalid rule text: empty, blank, NUL, C0 (CR, ESC, BEL), DEL, C1
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"   \\t\\n  \"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"\\u3000\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0000b\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\rb\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u001bb\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0007b\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u007fb\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0080b\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0085b\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u009fb\"}]}",
        // Invalid UTF-8 bytes
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"bad\xffbyte\"}]}",
        // Invalid evidence_refs: null, non-array, blank, control, multiline
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":null}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":\"fb-1\"}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"\"]}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"   \"]}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"a\\nb\"]}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"a\\tb\"]}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"a\\u007fb\"]}]}",
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[123]}]}",
    };
    for (invalid_cases) |bad| {
        try t.expectError(error.InvalidOverlay, po.parse(t.allocator, bad));
    }

    // Unsupported schema version integers map to UnsupportedOverlayVersion.
    for ([_][]const u8{
        "{\"version\":0,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":2,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":-1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
    }) |bad_ver| {
        try t.expectError(error.UnsupportedOverlayVersion, po.parse(t.allocator, bad_ver));
    }

    // Duplicate rule IDs map to DuplicateOverlayRuleId.
    const dup_id =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"one"},{"id":"r1","text":"two"}]}
    ;
    try t.expectError(error.DuplicateOverlayRuleId, po.parse(t.allocator, dup_id));
}

test "prompt_overlay enforces 8 KiB hard limit, 2 KiB advisory threshold, 64 rules and 64/128 B evidence_refs" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Exactly 8192 bytes raw JSON succeeds; 8193 fails with OverlayTooLarge.
    const base_prefix = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}";
    const pad_ok = try a.alloc(u8, po.max_bytes);
    @memcpy(pad_ok[0..base_prefix.len], base_prefix);
    @memset(pad_ok[base_prefix.len..], ' ');
    const ok_max = try po.parse(t.allocator, pad_ok);
    defer ok_max.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), ok_max.rules.len);

    const pad_big = try a.alloc(u8, po.max_bytes + 1);
    @memcpy(pad_big[0..base_prefix.len], base_prefix);
    @memset(pad_big[base_prefix.len..], ' ');
    try t.expectError(error.OverlayTooLarge, po.parse(t.allocator, pad_big));

    // Advisory 2 KiB rule-text boundary: 2048 false, 2049 true (still parses).
    const txt_2048 = try a.alloc(u8, po.advisory_text_bytes);
    @memset(txt_2048, 'x');
    const json_2048 = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"{s}\"}}]}}", .{txt_2048});
    const ov_2048 = try po.parse(t.allocator, json_2048);
    defer ov_2048.deinit(t.allocator);
    try t.expect(!ov_2048.exceedsAdvisoryLimit());

    const txt_2049 = try a.alloc(u8, po.advisory_text_bytes + 1);
    @memset(txt_2049, 'x');
    const json_2049 = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"{s}\"}}]}}", .{txt_2049});
    const ov_2049 = try po.parse(t.allocator, json_2049);
    defer ov_2049.deinit(t.allocator);
    try t.expect(ov_2049.exceedsAdvisoryLimit());
    try t.expectEqual(po.advisory_text_bytes + 1, ov_2049.textBytes());

    // 64 rules accepted; 65 rejected.
    for ([_]usize{ 64, 65 }) |count| {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[");
        for (0..count) |i| {
            if (i != 0) try buf.append(a, ',');
            try buf.print(a, "{{\"id\":\"r-{d}\",\"text\":\"ok\"}}", .{i});
        }
        try buf.appendSlice(a, "]}");
        if (count == 64) {
            const ov = try po.parse(t.allocator, buf.items);
            defer ov.deinit(t.allocator);
            try t.expectEqual(@as(usize, 64), ov.rules.len);
        } else {
            try t.expectError(error.InvalidOverlay, po.parse(t.allocator, buf.items));
        }
    }

    // 64 evidence_refs of 128 B accepted; 65 or 129 B rejected.
    const ref_128 = try a.alloc(u8, po.max_evidence_ref_bytes);
    @memset(ref_128, 'r');
    const ref_129 = try a.alloc(u8, po.max_evidence_ref_bytes + 1);
    @memset(ref_129, 'r');
    const ok_128_json = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"{s}\"]}}]}}", .{ref_128});
    const ov_128 = try po.parse(t.allocator, ok_128_json);
    defer ov_128.deinit(t.allocator);
    const bad_129_json = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"{s}\"]}}]}}", .{ref_129});
    try t.expectError(error.InvalidOverlay, po.parse(t.allocator, bad_129_json));

    var refs65: std.ArrayList(u8) = .empty;
    try refs65.appendSlice(a, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[");
    for (0..65) |i| {
        if (i != 0) try refs65.append(a, ',');
        try refs65.print(a, "\"e{d}\"", .{i});
    }
    try refs65.appendSlice(a, "]}]}");
    try t.expectError(error.InvalidOverlay, po.parse(t.allocator, refs65.items));
}

test "profileHash matches canonical JSON SHA-256 and ignores evidence_refs and formatting" {
    const raw_a =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"Keep \"offline\"\tbuild\n规则 — ok","evidence_refs":["fb-1"]}]}
    ;
    const raw_b =
        \\{
        \\  "rules": [
        \\    {
        \\      "evidence_refs": ["fb-99", "ctx-02"],
        \\      "text": "Keep \"offline\"\tbuild\n规则 — ok",
        \\      "id": "r1"
        \\    }
        \\  ],
        \\  "role": "agent",
        \\  "base_prompt_version": 1,
        \\  "version": 1
        \\}
    ;
    const ov_a = try po.parse(t.allocator, raw_a);
    defer ov_a.deinit(t.allocator);
    const ov_b = try po.parse(t.allocator, raw_b);
    defer ov_b.deinit(t.allocator);

    const ha = try po.profileHash(t.allocator, ov_a);
    const hb = try po.profileHash(t.allocator, ov_b);
    try t.expectEqualStrings(&ha, &hb);

    // Must equal SHA-256 of compact JSON `[1,1,"agent",[["r1","Keep \"offline\"\tbuild\n规则 — ok"]]]`.
    const expected_canon = "[1,1,\"agent\",[[\"r1\",\"Keep \\\"offline\\\"\\tbuild\\n规则 — ok\"]]]";
    const expected_hash = m.BlobHash.of(expected_canon).hex();
    try t.expectEqualStrings(&expected_hash, &ha);

    // Empty rules still produce deterministic hash of `[1,1,"agent",[]]`.
    const empty = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}");
    defer empty.deinit(t.allocator);
    const empty_hash = try po.profileHash(t.allocator, empty);
    try t.expectEqualStrings(&m.BlobHash.of("[1,1,\"agent\",[]]").hex(), &empty_hash);

    // Changing rule order or role changes profileHash.
    const order_1 = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"a\",\"text\":\"1\"},{\"id\":\"b\",\"text\":\"2\"}]}");
    defer order_1.deinit(t.allocator);
    const order_2 = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"b\",\"text\":\"2\"},{\"id\":\"a\",\"text\":\"1\"}]}");
    defer order_2.deinit(t.allocator);
    const h1 = try po.profileHash(t.allocator, order_1);
    const h2 = try po.profileHash(t.allocator, order_2);
    try t.expect(!std.mem.eql(u8, &h1, &h2));

    const adv = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}");
    defer adv.deinit(t.allocator);
    const adv_hash = try po.profileHash(t.allocator, adv);
    try t.expect(!std.mem.eql(u8, &empty_hash, &adv_hash));
}

test "prompt.build with empty overlay_rules is byte-identical to baseline and inserts rules before AGENTS.md and skills" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const project: m.prompt.ProjectInstructions = .{
        .parent_levels = 1,
        .text = "Follow repo rules.",
        .truncated = false,
    };
    const skills = [_][]const u8{"review (/repo/SKILL.md): check diffs"};

    // Byte-identical for Agent across all modes (+ AGENTS.md + skills).
    for ([_]@FieldType(m.prompt.Options, "mode"){ .interactive, .unattended, .steerable }) |mode| {
        const base = try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{
            .mode = mode,
            .project = project,
        });
        const with_empty = try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{
            .mode = mode,
            .project = project,
            .overlay_rules = &.{},
        });
        try t.expectEqualStrings(base, with_empty);
    }

    // Byte-identical for Advisor across extra/replace/can_task combinations.
    for ([_]bool{ false, true }) |replace| {
        for ([_]bool{ false, true }) |can_task| {
            const base = try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{
                .role = .advisor,
                .extra = "Custom advisor instructions.",
                .replace = replace,
                .can_task = can_task,
                .auto_limit = 5,
            });
            const with_empty = try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{
                .role = .advisor,
                .extra = "Custom advisor instructions.",
                .replace = replace,
                .can_task = can_task,
                .auto_limit = 5,
                .overlay_rules = &.{},
            });
            try t.expectEqualStrings(base, with_empty);
        }
    }

    // Non-empty overlay rules insert right after role/Advisor block and BEFORE AGENTS.md & skills,
    // excluding evidence_refs and avoiding duplicate newlines.
    const rules = [_]po.Rule{
        .{ .id = "r1", .text = "Keep offline build rule.", .evidence_refs = &.{"secret-ref-only"} },
        .{ .id = "r2", .text = "Drop obsolete notes.\n" },
    };
    const agent_with = try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{
        .mode = .unattended,
        .project = project,
        .overlay_rules = &rules,
    });
    const needle = "\nAdditional instructions:\n- Keep offline build rule.\n- Drop obsolete notes.\n";
    const overlay_pos = std.mem.indexOf(u8, agent_with, needle).?;
    const project_pos = std.mem.indexOf(u8, agent_with, "\nProject instructions (AGENTS.md at ../AGENTS.md):").?;
    const skill_pos = std.mem.indexOf(u8, agent_with, "- review (/repo/SKILL.md): check diffs\n").?;
    try t.expect(overlay_pos < project_pos);
    try t.expect(project_pos < skill_pos);
    try t.expect(std.mem.indexOf(u8, agent_with, "secret-ref-only") == null);

    // Advisor places overlay rules right after Host line and before skills.
    const advisor_with = try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{
        .role = .advisor,
        .extra = "ADVISOR-EXTRA",
        .overlay_rules = &rules,
    });
    const host_pos = std.mem.indexOf(u8, advisor_with, "Host: background tasks disabled.\n").?;
    const adv_overlay_pos = std.mem.indexOf(u8, advisor_with, needle).?;
    const adv_skill_pos = std.mem.indexOf(u8, advisor_with, "- review (/repo/SKILL.md): check diffs\n").?;
    try t.expect(host_pos < adv_overlay_pos);
    try t.expect(adv_overlay_pos < adv_skill_pos);
}
