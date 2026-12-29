const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const po = m.prompt_overlay;

test "prompt_overlay parses valid agent and advisor overlays with optional evidence_refs" {
    const raw =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[
        \\  {"id":"ctx-keep-constraints","text":"When trimming context, keep active build requirements.\nKeep\ttabs too.","evidence_refs":["fb-19","ctx-01"]},
        \\  {"id":"unicode-rule_2.0","text":"保留离线构建约束 — keep UTF-8 clean."}
        \\]}
    ;
    const ov = try po.parse(t.allocator, raw);
    defer ov.deinit(t.allocator);

    try t.expect(ov.version == 1 and ov.base_prompt_version == 1 and ov.role == .agent and ov.rules.len == 2);
    try t.expectEqualStrings("ctx-keep-constraints", ov.rules[0].id);
    try t.expectEqualStrings("When trimming context, keep active build requirements.\nKeep\ttabs too.", ov.rules[0].text);
    try t.expectEqual(@as(usize, 2), ov.rules[0].evidence_refs.len);
    try t.expectEqualStrings("fb-19", ov.rules[0].evidence_refs[0]);
    try t.expectEqualStrings("ctx-01", ov.rules[0].evidence_refs[1]);
    try t.expectEqual(@as(usize, 0), ov.rules[1].evidence_refs.len);
    try po.checkCompatibility(ov, .agent);
    try t.expectError(error.OverlayRoleMismatch, po.checkCompatibility(ov, .advisor));

    // Empty rules array is valid for both roles; distinct base_prompt_version fails checkCompatibility.
    const empty = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}");
    defer empty.deinit(t.allocator);
    try t.expect(empty.role == .advisor and empty.rules.len == 0);
    try po.checkCompatibility(empty, .advisor);
    try t.expectError(error.OverlayRoleMismatch, po.checkCompatibility(empty, .agent));

    const v2 = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":2,\"role\":\"agent\",\"rules\":[]}");
    defer v2.deinit(t.allocator);
    try t.expectError(error.IncompatibleOverlayVersion, po.checkCompatibility(v2, .agent));
}

test "prompt_overlay rejects unknown fields, core_mode, duplicate keys, bad types, trailing tokens and bad UTF-8" {
    const hdr = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",";
    const invalid_cases = [_][]const u8{
        // Syntax, non-object, missing required fields
        "{",
        "[]",
        "{}",
        // Forbidden / unknown top-level fields, duplicate keys, trailing token
        hdr ++ "\"rules\":[],\"core_mode\":\"replace\"}",
        hdr ++ "\"rules\":[],\"extra\":true}",
        "{\"version\":1,\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"id\":\"r2\",\"text\":\"hi\"}]}",
        hdr ++ "\"rules\":[]} {}",
        // Non-integer / out-of-range numeric fields
        "{\"version\":1.0,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":0,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":1.0,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":1,\"base_prompt_version\":4294967296,\"role\":\"agent\",\"rules\":[]}",
        // Invalid role, rules container, rule entry, unknown rule field, validId wiring
        "{\"version\":1,\"base_prompt_version\":1,\"role\":\"worker\",\"rules\":[]}",
        hdr ++ "\"rules\":{}}",
        hdr ++ "\"rules\":[\"raw\"]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"hi\",\"core_mode\":\"replace\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"a/b\",\"text\":\"hi\"}]}",
        // Rule text: empty, blank (ASCII + Unicode), NUL, C0, DEL, C1, bad UTF-8
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"   \\t\\n\\u3000\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0000b\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u001bb\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u007fb\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"a\\u0085b\"}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"bad\xffbyte\"}]}",
        // evidence_refs: non-array, non-string, empty, blank, C0, DEL
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":null}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[123]}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"\"]}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"   \"]}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"a\\nb\"]}]}",
        hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"a\\u007fb\"]}]}",
    };
    for (invalid_cases) |bad| try t.expectError(error.InvalidOverlay, po.parse(t.allocator, bad));

    for ([_][]const u8{
        "{\"version\":0,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":2,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
        "{\"version\":-1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}",
    }) |bad_ver| {
        try t.expectError(error.UnsupportedOverlayVersion, po.parse(t.allocator, bad_ver));
    }

    try t.expectError(
        error.DuplicateOverlayRuleId,
        po.parse(t.allocator, hdr ++ "\"rules\":[{\"id\":\"r1\",\"text\":\"one\"},{\"id\":\"r1\",\"text\":\"two\"}]}"),
    );
}

test "prompt_overlay enforces 8 KiB hard limit, 2 KiB advisory threshold, 64 rules and 64/128 B evidence_refs" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Exactly 8192 B succeeds; 8193 B fails with OverlayTooLarge.
    const base_prefix = "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[]}";
    var pad_buf: [po.max_bytes + 1]u8 = @splat(' ');
    @memcpy(pad_buf[0..base_prefix.len], base_prefix);
    const ok_max = try po.parse(t.allocator, pad_buf[0..po.max_bytes]);
    defer ok_max.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), ok_max.rules.len);
    try t.expectError(error.OverlayTooLarge, po.parse(t.allocator, &pad_buf));

    // Advisory 2 KiB rule-text boundary: 2048 false, 2049 true (still parses).
    const txt: [po.advisory_text_bytes + 1]u8 = @splat('x');
    for ([_]usize{ po.advisory_text_bytes, po.advisory_text_bytes + 1 }) |len| {
        const json = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"{s}\"}}]}}", .{txt[0..len]});
        const ov = try po.parse(t.allocator, json);
        defer ov.deinit(t.allocator);
        try t.expectEqual(len > po.advisory_text_bytes, ov.exceedsAdvisoryLimit());
        try t.expectEqual(len, ov.textBytes());
    }

    // 64 rules accepted; 65 rejected.
    for ([_]usize{ po.max_rules, po.max_rules + 1 }) |count| {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[");
        for (0..count) |i| {
            if (i != 0) try buf.append(a, ',');
            try buf.print(a, "{{\"id\":\"r-{d}\",\"text\":\"ok\"}}", .{i});
        }
        try buf.appendSlice(a, "]}");
        if (count == po.max_rules) {
            const ov = try po.parse(t.allocator, buf.items);
            defer ov.deinit(t.allocator);
            try t.expectEqual(po.max_rules, ov.rules.len);
        } else {
            try t.expectError(error.InvalidOverlay, po.parse(t.allocator, buf.items));
        }
    }

    // 128 B evidence_ref accepted, 129 B rejected; 64 refs accepted, 65 rejected.
    const ref: [po.max_evidence_ref_bytes + 1]u8 = @splat('r');
    for ([_]usize{ po.max_evidence_ref_bytes, po.max_evidence_ref_bytes + 1 }) |len| {
        const json = try a.print("{{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[\"{s}\"]}}]}}", .{ref[0..len]});
        if (len == po.max_evidence_ref_bytes) {
            const ov = try po.parse(t.allocator, json);
            ov.deinit(t.allocator);
        } else {
            try t.expectError(error.InvalidOverlay, po.parse(t.allocator, json));
        }
    }
    for ([_]usize{ po.max_evidence_refs, po.max_evidence_refs + 1 }) |count| {
        var refs: std.ArrayList(u8) = .empty;
        try refs.appendSlice(a, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"agent\",\"rules\":[{\"id\":\"r1\",\"text\":\"ok\",\"evidence_refs\":[");
        for (0..count) |i| {
            if (i != 0) try refs.append(a, ',');
            try refs.print(a, "\"e{d}\"", .{i});
        }
        try refs.appendSlice(a, "]}]}");
        if (count == po.max_evidence_refs) {
            const ov = try po.parse(t.allocator, refs.items);
            defer ov.deinit(t.allocator);
            try t.expectEqual(po.max_evidence_refs, ov.rules[0].evidence_refs.len);
        } else try t.expectError(error.InvalidOverlay, po.parse(t.allocator, refs.items));
    }
}

test "profileHash matches canonical JSON SHA-256 and ignores evidence_refs and formatting" {
    const raw_a =
        \\{"version":1,"base_prompt_version":1,"role":"agent","rules":[{"id":"r1","text":"Keep \"offline\"\tbuild\n规则 — ok","evidence_refs":["fb-1"]}]}
    ;
    const raw_b =
        \\{ "rules": [ { "evidence_refs": ["fb-99", "ctx-02"], "text": "Keep \"offline\"\tbuild\n规则 — ok", "id": "r1" } ], "role": "agent", "base_prompt_version": 1, "version": 1 }
    ;
    const ov_a = try po.parse(t.allocator, raw_a);
    defer ov_a.deinit(t.allocator);
    const ov_b = try po.parse(t.allocator, raw_b);
    defer ov_b.deinit(t.allocator);

    const ha = try po.profileHash(t.allocator, ov_a);
    const hb = try po.profileHash(t.allocator, ov_b);
    try t.expectEqualStrings(&ha, &hb);

    // Must equal SHA-256 of compact JSON `[1,1,"agent",[["r1","Keep \"offline\"\tbuild\n规则 — ok"]]]`.
    const expected_hash = m.BlobHash.of("[1,1,\"agent\",[[\"r1\",\"Keep \\\"offline\\\"\\tbuild\\n规则 — ok\"]]]").hex();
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
    try t.expect(!std.mem.eql(u8, &(try po.profileHash(t.allocator, order_1)), &(try po.profileHash(t.allocator, order_2))));

    const adv = try po.parse(t.allocator, "{\"version\":1,\"base_prompt_version\":1,\"role\":\"advisor\",\"rules\":[]}");
    defer adv.deinit(t.allocator);
    try t.expect(!std.mem.eql(u8, &empty_hash, &(try po.profileHash(t.allocator, adv))));
}

test "prompt.build with empty overlay_rules is byte-identical to baseline and inserts rules before AGENTS.md and skills" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const project: m.prompt.ProjectInstructions = .{ .parent_levels = 1, .text = "Follow repo rules.", .truncated = false };
    const skills = [_][]const u8{"review (/repo/SKILL.md): check diffs"};

    // Byte-identical for Agent and Advisor when overlay_rules is empty.
    try t.expectEqualStrings(
        try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{ .mode = .interactive, .project = project }),
        try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{ .mode = .interactive, .project = project, .overlay_rules = &.{} }),
    );
    try t.expectEqualStrings(
        try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{ .role = .advisor, .extra = "Custom advisor instructions.", .replace = true, .can_task = true, .auto_limit = 5 }),
        try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{ .role = .advisor, .extra = "Custom advisor instructions.", .replace = true, .can_task = true, .auto_limit = 5, .overlay_rules = &.{} }),
    );

    // Non-empty overlay rules insert right after role/Advisor block and BEFORE AGENTS.md & skills,
    // excluding evidence_refs and avoiding duplicate newlines.
    const rules = [_]po.Rule{
        .{ .id = "r1", .text = "Keep offline build rule.", .evidence_refs = &.{"secret-ref-only"} },
        .{ .id = "r2", .text = "Drop obsolete notes.\n" },
    };
    const needle = "\nAdditional instructions:\n- Keep offline build rule.\n- Drop obsolete notes.\n";
    const agent_with = try m.prompt.build(a, "/repo/sub", "Linux", "bash", &skills, .{ .mode = .unattended, .project = project, .overlay_rules = &rules });
    const overlay_pos = std.mem.indexOf(u8, agent_with, needle).?;
    const project_pos = std.mem.indexOf(u8, agent_with, "\nProject instructions (AGENTS.md at ../AGENTS.md):").?;
    const skill_pos = std.mem.indexOf(u8, agent_with, "- review (/repo/SKILL.md): check diffs\n").?;
    try t.expect(overlay_pos < project_pos and project_pos < skill_pos);
    try t.expect(std.mem.indexOf(u8, agent_with, "secret-ref-only") == null);

    // Advisor places overlay rules right after Host line and before skills.
    const advisor_with = try m.prompt.build(a, "/repo", "Linux", "bash", &skills, .{ .role = .advisor, .extra = "ADVISOR-EXTRA", .overlay_rules = &rules });
    const host_pos = std.mem.indexOf(u8, advisor_with, "Host: background tasks disabled.\n").?;
    const adv_overlay_pos = std.mem.indexOf(u8, advisor_with, needle).?;
    const adv_skill_pos = std.mem.indexOf(u8, advisor_with, "- review (/repo/SKILL.md): check diffs\n").?;
    try t.expect(host_pos < adv_overlay_pos and adv_overlay_pos < adv_skill_pos);
}
