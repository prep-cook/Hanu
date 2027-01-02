const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const uf = m.user_feedback;

test "feedback enums reject numeric tags and resolution open state matches RFC" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    inline for (.{
        .{ uf.Source, "human", uf.Source.human },
        .{ uf.Rating, "down", uf.Rating.down },
        .{ uf.Kind, "hanu_bug", uf.Kind.hanu_bug },
        .{ uf.Acceptance, "accepted", uf.Acceptance.accepted },
        .{ uf.ResolutionStatus, "wontfix", uf.ResolutionStatus.wontfix },
        .{ uf.TargetType, "tool_call", uf.TargetType.tool_call },
        .{ uf.BindState, "missing_evidence", uf.BindState.missing_evidence },
        .{ uf.BindStatus, "unbound", uf.BindStatus.unbound },
        .{ uf.TurnOrigin, "auto", uf.TurnOrigin.auto },
        .{ m.StopReason, "error", m.StopReason.@"error" },
    }) |case| {
        const T, const name, const want = case;
        try t.expectEqual(want, try std.json.parseFromSliceLeaky(T, a, "\"" ++ name ++ "\"", .{}));
        try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(T, a, "0", .{}));
        try t.expectError(error.InvalidEnumTag, std.json.parseFromValueLeaky(T, a, .{ .integer = 0 }, .{}));
    }

    try t.expect(uf.ResolutionStatus.triaged.isOpen() and uf.ResolutionStatus.reverted.isOpen());
    try t.expect(!uf.ResolutionStatus.promoted.isOpen() and !uf.ResolutionStatus.rejected.isOpen() and !uf.ResolutionStatus.wontfix.isOpen());
}

test "validId and validateNote enforce exact byte, character and UTF-8 bounds" {
    const id_buf: [129]u8 = @splat('a');
    for ([_][]const u8{ "a", "fb-19", "fb_19.a-Z0", "...", id_buf[0..128] }) |ok| try t.expect(uf.validId(ok));
    for ([_][]const u8{ "", ".", "..", &id_buf, "a/b", "a b", "a:b", "a\x00b", "界", "-a\n" }) |bad| try t.expect(!uf.validId(bad));

    const note_buf: [1025]u8 = @splat('x');
    var utf8_1024: [1024]u8 = undefined;
    for (0..256) |i| @memcpy(utf8_1024[i * 4 ..][0..4], "🌐");
    try uf.validateNote("");
    try uf.validateNote("line1\n中文 🌐");
    try uf.validateNote(note_buf[0..1024]);
    try uf.validateNote(&utf8_1024);
    try t.expectError(error.NoteTooLarge, uf.validateNote(&note_buf));
    try t.expectError(error.InvalidNote, uf.validateNote("a\x00b"));
    try t.expectError(error.InvalidNote, uf.validateNote("\xff"));
    try t.expectError(error.InvalidNote, uf.validateNote("ok\xe2\x80"));
}

test "acceptance is accepted only on session and episode targets" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    for ([_]uf.TargetType{ .session, .episode }) |tt| {
        for ([_]uf.Acceptance{ .accepted, .rejected }) |acc| {
            const payload: uf.Payload = .{ .feedback = .{
                .id = "fb-ok",
                .ts_ms = 100,
                .rating = .up,
                .acceptance = acc,
                .target = .{ .type = tt, .session_id = "s1" },
            } };
            const decoded = try uf.Envelope.decode(a, try uf.Envelope.encode(a, payload));
            try t.expectEqualDeep(payload, decoded.payload);
        }
    }

    for ([_]uf.TargetType{ .model_turn, .tool_call, .host }) |tt| {
        const bad: uf.Payload = .{ .feedback = .{ .id = "fb-bad", .ts_ms = 100, .rating = .down, .acceptance = .rejected, .target = .{ .type = tt } } };
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.validatePayload(bad));
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.Envelope.encode(a, bad));
        const invalid = try std.json.Stringify.valueAlloc(a, uf.Envelope{ .hash = "", .payload = bad }, .{});
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.Envelope.decode(a, invalid));

        _ = try uf.Envelope.encode(a, .{ .feedback = .{ .id = "fb-plain", .ts_ms = 100, .rating = .down, .target = .{ .type = tt } } });
    }
}

test "encoded envelopes over 4 KiB are rejected on encode and raw decode" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // 1024 control bytes pass validateNote (<= 1024 B, valid UTF-8, no NUL)
    // but expand to 6144 bytes of \u0001 JSON escapes, triggering RecordTooLarge.
    const ctrl_1024: [1024]u8 = @splat(0x01);
    try uf.validateNote(&ctrl_1024);
    try t.expectError(error.RecordTooLarge, uf.Envelope.encode(a, .{ .feedback = .{
        .id = "fb-huge-json",
        .ts_ms = 1,
        .rating = .note,
        .note = &ctrl_1024,
        .target = .{ .type = .host },
    } }));

    // Raw lines longer than 4096 B are rejected by parse before decoding.
    const line = try uf.Envelope.encode(a, .{ .feedback = .{ .id = "fb-ok", .ts_ms = 1, .rating = .note, .target = .{ .type = .host } } });
    const padded = try a.alloc(u8, uf.max_record_bytes + 1);
    @memset(padded, ' ');
    @memcpy(padded[0..line.len], line);
    try t.expectError(error.RecordTooLarge, uf.Envelope.decode(a, padded));
}

test "envelope JSON round-trips feedback, bind and resolution with canonical checksums" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const payloads = [_]uf.Payload{
        .{ .feedback = .{
            .id = "fb-19",
            .ts_ms = 1798430000000,
            .source = .human,
            .rating = .down,
            .kind = .unknown,
            .note = "The offline build requirement disappeared after trimming.",
            .target = .{ .type = .tool_call, .project_key = "p1", .session_id = "s1", .node_id = 42, .call_id = "call-7" },
            .observed = .{ .head = 45, .branch = "main" },
            .binding = .bound,
        } },
        .{ .feedback = .{
            .id = "fb-20",
            .ts_ms = 1798430000005,
            .source = .advisor,
            .rating = .up,
            .kind = .prompt,
            .acceptance = .accepted,
            .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = std.math.maxInt(u64), .run_id = "run-9", .turn_seq = 3 },
            .binding = .pending,
        } },
        .{ .bind = .{
            .id = "bind-1",
            .fb_id = "fb-20",
            .ts_ms = 1798430000010,
            .status = .bound,
            .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 6 },
        } },
        .{ .bind = .{ .id = "bind-2", .fb_id = "fb-20", .ts_ms = 1798430000015, .status = .unbound, .reason = "cancelled before publication" } },
        .{ .resolution = .{ .id = "res-1", .fb_id = "fb-19", .ts_ms = 1798430000020, .status = .promoted, .proposal_id = "prop-4", .ref = "commit:abc123", .note = "fixed by rule ctx-keep-constraints" } },
    };

    var first_line: []const u8 = undefined;
    for (payloads, 0..) |p, i| {
        const line = try uf.Envelope.encode(a, p);
        if (i == 0) first_line = line;
        try t.expect(std.mem.find(u8, line, "\"type\":\"") != null);
        try t.expect(std.mem.find(u8, line, ":null") == null);

        const decoded = try uf.Envelope.decode(a, line);
        try t.expectEqual(@as(u8, uf.schema_version), decoded.v);
        try t.expectEqualDeep(p, decoded.payload);
        try t.expectEqualStrings(line, try std.json.Stringify.valueAlloc(a, decoded, .{}));
    }

    // Verify GPA-owned std.json.parseFromSlice + verify path once.
    var parsed = try std.json.parseFromSlice(uf.Envelope, t.allocator, first_line, .{});
    defer parsed.deinit();
    try parsed.value.verify(t.allocator);
    try t.expectEqualDeep(payloads[0], parsed.value.payload);

    // Reordered keys (with "type" last in payload) parse and verify against pinned canonical checksum.
    const fb: uf.Payload = .{ .feedback = .{
        .id = "fb-order",
        .ts_ms = 7,
        .source = .eval,
        .rating = .note,
        .kind = .other,
        .target = .{ .type = .host },
        .binding = .bound,
    } };
    const hash = m.BlobHash.of(
        \\{"v":1,"payload":{"type":"feedback","id":"fb-order","ts_ms":7,"source":"eval","rating":"note","kind":"other","target":{"type":"host"},"binding":"bound"}}
    ).hex();
    const reordered = try a.print(
        "{{\"payload\":{{\"binding\":\"bound\",\"target\":{{\"type\":\"host\"}},\"kind\":\"other\",\"rating\":\"note\",\"source\":\"eval\",\"ts_ms\":7,\"id\":\"fb-order\",\"type\":\"feedback\"}},\"hash\":\"{s}\",\"v\":1}}",
        .{&hash},
    );
    try t.expectEqualDeep(fb, (try uf.Envelope.decode(a, reordered)).payload);

    // Tampered payload or version fails verify.
    const good_line = try uf.Envelope.encode(a, fb);
    var tampered = try uf.Envelope.parse(a, good_line);
    tampered.payload.feedback.rating = .down;
    try t.expectError(error.RecordHashMismatch, tampered.verify(a));

    var wrong_v = try uf.Envelope.parse(a, good_line);
    wrong_v.v = 2;
    try t.expectError(error.UnsupportedSchemaVersion, wrong_v.verify(a));
}

test "envelope strict JSON parsing rejects malformed wire shapes, duplicates and self-referencing IDs" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const env = "{\"v\":1,\"hash\":\"abc\",\"payload\":{";
    const fb_tail = "\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}";
    const fb_body = "\"type\":\"feedback\",\"id\":\"fb-1\"," ++ fb_tail;

    for ([_][]const u8{
        // Missing / unknown type discriminator, unknown envelope / payload fields
        env ++ "\"id\":\"fb-1\"," ++ fb_tail,
        env ++ "\"type\":\"other\",\"id\":\"fb-1\"}}",
        "{\"v\":1,\"hash\":\"abc\",\"extra\":true,\"payload\":{" ++ fb_body,
        env ++ "\"extra\":1," ++ fb_body,
        // Duplicate fields in payload and nested target
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"id\":\"fb-2\"," ++ fb_tail,
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\",\"type\":\"session\"},\"binding\":\"bound\"}}",
        // Ordinal enum, quoted ints, negative u64, float v, byte-array string, missing required, trailing doc
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":0,\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":\"1\",\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"model_turn\",\"node_id\":\"5\"},\"binding\":\"bound\"}}",
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"model_turn\",\"node_id\":-1},\"binding\":\"bound\"}}",
        "{\"v\":1.0,\"hash\":\"abc\",\"payload\":{" ++ fb_body,
        "{\"v\":1,\"hash\":[97],\"payload\":{" ++ fb_body,
        env ++ "\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        env ++ "\"type\":\"bind\",\"id\":\"b1\",\"fb_id\":\"f1\",\"ts_ms\":1,\"status\":\"unbound\"}}{}",
    }) |bad| {
        if (uf.Envelope.parse(a, bad)) |_| return error.ExpectedParseFailure else |_| {}
    }

    // Bind/resolution cannot reuse fb_id as their own record ID; inverted episode range rejected.
    try t.expectError(error.InvalidFeedbackId, uf.validatePayload(.{ .bind = .{ .id = "fb-1", .fb_id = "fb-1", .ts_ms = 1, .status = .unbound } }));
    try t.expectError(error.InvalidFeedbackId, uf.validatePayload(.{ .resolution = .{ .id = "fb-1", .fb_id = "fb-1", .ts_ms = 1, .status = .triaged } }));
    try t.expectError(error.InvalidTarget, uf.validatePayload(.{ .feedback = .{
        .id = "fb-inv",
        .ts_ms = 1,
        .rating = .down,
        .target = .{ .type = .episode, .start_node = 10, .end_node = 5 },
    } }));
}

test "eqlSubmission compares semantic fields while ignoring ts_ms, observed and binding" {
    const base: uf.FeedbackRecord = .{
        .id = "fb-1",
        .ts_ms = 1000,
        .source = .human,
        .rating = .down,
        .kind = .model,
        .note = "trimmed constraint",
        .acceptance = .rejected,
        .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 4 },
        .observed = .{ .head = 4, .branch = "main" },
        .binding = .bound,
    };

    var retry = base;
    retry.id = "fb-other";
    retry.ts_ms = 9999;
    retry.observed = .{ .head = 12, .branch = "other" };
    retry.binding = .pending;
    try t.expect(uf.eqlSubmission(base, retry));

    var diffs = [_]uf.FeedbackRecord{ base, base, base, base, base, base };
    diffs[0].source = .advisor;
    diffs[1].rating = .up;
    diffs[2].kind = .prompt;
    diffs[3].note = null;
    diffs[4].acceptance = .accepted;
    diffs[5].target.end_node = 5;
    for (diffs) |d| try t.expect(!uf.eqlSubmission(base, d));

    var empty_note = diffs[3];
    empty_note.note = "";
    try t.expect(!uf.eqlSubmission(diffs[3], empty_note));
}

test "fold reduces pending, bind and open/closed resolution transitions in append order" {
    const records = [_]uf.Payload{
        .{ .feedback = .{
            .id = "fb-1",
            .ts_ms = 10,
            .source = .human,
            .rating = .down,
            .kind = .prompt,
            .acceptance = .rejected,
            .note = "lost constraint",
            .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .run_id = "r1", .turn_seq = 2 },
            .binding = .pending,
        } },
        .{ .feedback = .{
            .id = "fb-2",
            .ts_ms = 11,
            .rating = .note,
            .target = .{ .type = .tool_call, .project_key = "p1", .session_id = "s1", .call_id = "c1", .run_id = "r1", .turn_seq = 2 },
            .binding = .pending,
        } },
        // Orphan bind and resolution for an unknown ID are ignored.
        .{ .bind = .{ .id = "bind-orphan", .fb_id = "fb-missing", .ts_ms = 12, .status = .unbound, .reason = "gone" } },
        .{ .resolution = .{ .id = "res-orphan", .fb_id = "fb-missing", .ts_ms = 13, .status = .wontfix } },
        // Bind fb-1 to published nodes and mark fb-2 unbound on cancel.
        .{ .bind = .{ .id = "bind-1", .fb_id = "fb-1", .ts_ms = 20, .status = .bound, .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 3, .end_node = 8, .run_id = "r1", .turn_seq = 2 } } },
        .{ .bind = .{ .id = "bind-2", .fb_id = "fb-2", .ts_ms = 21, .status = .unbound, .reason = "cancelled" } },
        // Resolution history on fb-1: triaged (open) -> duplicate ignored -> promoted (closed) -> reverted (open) -> wontfix (closed).
        .{ .resolution = .{ .id = "res-1", .fb_id = "fb-1", .ts_ms = 30, .status = .triaged } },
        .{ .resolution = .{ .id = "res-1", .fb_id = "fb-1", .ts_ms = 30, .status = .triaged } },
        .{ .resolution = .{ .id = "res-2", .fb_id = "fb-1", .ts_ms = 40, .status = .promoted, .proposal_id = "prop-1" } },
        .{ .resolution = .{ .id = "res-3", .fb_id = "fb-1", .ts_ms = 50, .status = .reverted, .proposal_id = "prop-1", .note = "regressed" } },
        .{ .resolution = .{ .id = "res-4", .fb_id = "fb-1", .ts_ms = 60, .status = .wontfix, .note = "obsolete" } },
    };

    // Step Folder.apply incrementally and verify every open/closed transition on fb-1.
    var folder: uf.Folder = .{};
    defer folder.deinit(t.allocator);
    var applied: usize = 0;
    for ([_]struct { len: usize, status: ?uf.ResolutionStatus, open: bool }{
        .{ .len = 6, .status = null, .open = true },
        .{ .len = 7, .status = .triaged, .open = true },
        .{ .len = 9, .status = .promoted, .open = false },
        .{ .len = 10, .status = .reverted, .open = true },
        .{ .len = 11, .status = .wontfix, .open = false },
    }) |st| {
        while (applied < st.len) : (applied += 1) try folder.apply(t.allocator, records[applied]);
        try t.expectEqual(@as(usize, 2), folder.entries.count());
        const s = folder.entries.getPtr("fb-1").?;
        const cur: uf.FoldedEntry = .{
            .feedback = s.feedback,
            .binding = s.binding,
            .target = s.target,
            .latest_bind = s.latest_bind,
            .resolutions = s.resolutions.items,
        };
        try t.expectEqual(st.status, cur.status());
        try t.expectEqual(st.open, cur.isOpen());
        try t.expectEqual(uf.Rating.down, cur.feedback.rating);
        try t.expectEqual(@as(?uf.Acceptance, .rejected), cur.feedback.acceptance);
    }

    const full = try folder.finish(t.allocator);
    defer uf.freeFolded(t.allocator, full);
    const via_fold = try uf.fold(t.allocator, &records);
    defer uf.freeFolded(t.allocator, via_fold);
    try t.expectEqualDeep(full, via_fold);

    try t.expectEqual(uf.BindState.bound, full[0].binding);
    try t.expectEqual(@as(?u64, 3), full[0].target.start_node);
    try t.expectEqual(@as(?u64, 8), full[0].target.end_node);
    try t.expectEqualStrings("bind-1", full[0].latest_bind.?.id);
    try t.expectEqual(@as(usize, 4), full[0].resolutions.len);

    try t.expectEqualStrings("fb-2", full[1].feedback.id);
    try t.expectEqual(uf.BindState.unbound, full[1].binding);
    try t.expectEqualStrings("c1", full[1].target.call_id.?);
    try t.expectEqualStrings("cancelled", full[1].latest_bind.?.reason.?);
    try t.expectEqual(@as(?uf.ResolutionStatus, null), full[1].status());
    try t.expect(full[1].isOpen());
}

test "routeKey is deterministic, sensitive to every tuple component, and matches RouteDescriptor" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const base: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.example.test/v1",
        .api = "responses",
        .profile = null,
        .wire_model = "gpt-5.4",
    };
    const k1 = try uf.routeKey(t.allocator, base);
    try t.expectEqualStrings(&k1, &(try uf.routeKey(t.allocator, base)));
    try t.expectEqualStrings(&m.BlobHash.of("[1,\"https://api.example.test/v1\",\"responses\",null,\"gpt-5.4\"]").hex(), &k1);

    // Every field (and null vs empty profile) changes routeKey.
    for ([_]uf.RouteIdentity{
        .{ .version = 2, .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = "https://other.example.test/v1", .api = base.api, .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = "chat_completions", .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = "", .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = "glm", .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = null, .wire_model = "gpt-5.4-mini" },
    }) |v| {
        try t.expect(!std.mem.eql(u8, &k1, &(try uf.routeKey(t.allocator, v))));
    }

    // RouteDescriptor omits null profile and emits non-null profile.
    const desc_null = base.descriptor(&k1);
    try desc_null.verify(t.allocator);
    const json_null = try std.json.Stringify.valueAlloc(a, desc_null, .{});
    try t.expect(std.mem.find(u8, json_null, "\"profile\"") == null);
    try t.expectEqualDeep(desc_null, try std.json.parseFromSliceLeaky(uf.RouteDescriptor, a, json_null, .{}));

    const profiled: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.z.ai/api/paas/v4",
        .api = "chat_completions",
        .profile = "glm",
        .wire_model = "glm-4.7",
    };
    const kp = try uf.routeKey(t.allocator, profiled);
    const desc_prof = profiled.descriptor(&kp);
    try desc_prof.verify(t.allocator);
    const json_prof = try std.json.Stringify.valueAlloc(a, desc_prof, .{});
    try t.expect(std.mem.find(u8, json_prof, "\"profile\":\"glm\"") != null);
    try t.expectEqualDeep(desc_prof, try std.json.parseFromSliceLeaky(uf.RouteDescriptor, a, json_prof, .{}));

    var bad_key = desc_prof;
    bad_key.route_key = &k1;
    try t.expectError(error.InvalidRouteDescriptor, bad_key.verify(t.allocator));
    var bad_ver = desc_prof;
    bad_ver.version = 2;
    try t.expectError(error.UnsupportedSchemaVersion, bad_ver.verify(t.allocator));
}

test "node targets distinguish prompt, steer and shell; clone owns all identifiers" {
    var node: m.EventNode = .{ .id = @fromBackingInt(1), .parent_id = .root, .kind = .{ .user_message = .{ .text = "task" } } };
    try t.expect(node.isTaskStart());
    try t.expectEqual(uf.TargetType.episode, (try uf.Target.fromNode(&node, "project", "session")).type);
    node.kind.user_message.source = .steer;
    try t.expect(!node.isTaskStart());
    try t.expectError(error.InvalidTarget, uf.Target.fromNode(&node, "project", "session"));
    node.kind = .{ .user_message = .{ .text = "", .shell = .{ .call_id = "shell" } } };
    try t.expect(!node.isTaskStart());
    var target = try uf.Target.fromNode(&node, "project", "session");
    try t.expectEqual(uf.TargetType.tool_call, target.type);
    try t.expectEqualStrings("shell", target.call_id.?);
    target.run_id = "run";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const copy = try target.clone(arena.allocator());
    try t.expect(target.eql(copy));
    inline for (.{ "project_key", "session_id", "call_id", "run_id" }) |field| {
        try t.expect(@field(target, field).?.ptr != @field(copy, field).?.ptr);
    }
}

test "fold keeps reused-ID feedback on the turn that saved it" {
    const B = struct {
        fn bound(id: []const u8, run_id: []const u8, turn_seq: u64, end: u64) uf.Payload {
            return .{ .bind = .{ .id = id, .fb_id = "x", .ts_ms = 2, .status = .bound, .target = .{ .type = .episode, .start_node = 1, .end_node = end, .run_id = run_id, .turn_seq = turn_seq } } };
        }
        fn unbound(id: []const u8) uf.Payload {
            return .{ .bind = .{ .id = id, .fb_id = "x", .ts_ms = 2, .status = .unbound, .reason = "cancelled" } };
        }
    };
    const live: uf.FeedbackRecord = .{ .id = "x", .ts_ms = 1, .rating = .down, .target = .{ .type = .episode, .run_id = "r1", .turn_seq = 1 }, .binding = .pending };
    const idle: uf.FeedbackRecord = .{ .id = "x", .ts_ms = 1, .rating = .down, .target = .{ .type = .episode, .start_node = 1, .end_node = 3 } };

    const cases = [_]struct { name: []const u8, fb: uf.FeedbackRecord = live, binds: [2]uf.Payload, want: uf.BindState = .bound, by: ?[]const u8, end: ?u64 = 3 }{
        .{ .name = "another turn", .binds = .{ B.bound("own", "r1", 1, 3), B.bound("other", "r1", 2, 9) }, .by = "own" },
        .{ .name = "repeated later in the same turn", .binds = .{ B.bound("own", "r1", 1, 3), B.bound("again", "r1", 1, 9) }, .by = "own" },
        .{ .name = "two sessions, the saved one ends first", .binds = .{ B.bound("own", "r1", 1, 3), B.bound("other", "r2", 1, 9) }, .by = "own" },
        .{ .name = "two sessions, the refused one ends first", .binds = .{ B.bound("other", "r2", 1, 9), B.bound("own", "r1", 1, 3) }, .by = "own" },
        // The first run stopped before its bind. A resumed session counts turns from 1 again.
        .{ .name = "resumed session", .binds = .{ B.bound("other", "r2", 1, 9), B.bound("later", "r2", 2, 12) }, .want = .pending, .by = null, .end = null },
        .{ .name = "unbound, then bound", .binds = .{ B.unbound("other"), B.bound("own", "r1", 1, 3) }, .by = "own" },
        .{ .name = "unbound, then another turn of the same run", .binds = .{ B.unbound("own"), B.bound("other", "r1", 2, 9) }, .want = .unbound, .by = "own", .end = null },
        .{ .name = "bound, then unbound", .binds = .{ B.bound("own", "r1", 1, 3), B.unbound("other") }, .by = "own" },
        .{ .name = "saved while idle", .fb = idle, .binds = .{ B.bound("other", "r1", 1, 9), B.unbound("late") }, .by = null },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const folded = try uf.fold(t.allocator, &.{ .{ .feedback = c.fb }, c.binds[0], c.binds[1] });
        defer uf.freeFolded(t.allocator, folded);
        try t.expectEqual(c.want, folded[0].binding);
        try t.expectEqual(c.end, folded[0].target.end_node);
        try t.expectEqualDeep(c.by, if (folded[0].latest_bind) |b| b.id else null);
    }
}

test "fold corrects a log in which an earlier version saved a second bind" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const lines = [_][]const u8{
        \\{"v":1,"hash":"8d27457968ede9e13de94d5f3a834d43cc24b46654c267fd29200825e80301fa","payload":{"type":"feedback","id":"fb-old","ts_ms":10,"source":"human","rating":"down","kind":"unknown","note":"first","target":{"type":"episode","project_key":"p1","session_id":"s1","run_id":"0123456789abcdef0123456789abcdef","turn_seq":1},"observed":{"head":0,"branch":"main"},"binding":"pending"}}
        ,
        \\{"v":1,"hash":"92874e639c5c18d783cfa3801fa6c047c8a5b2f4f8b221d77359d2c9d4915ec0","payload":{"type":"bind","id":"bind-old-1","fb_id":"fb-old","ts_ms":11,"status":"bound","target":{"type":"episode","project_key":"p1","session_id":"s1","start_node":1,"end_node":2,"run_id":"0123456789abcdef0123456789abcdef","turn_seq":1}}}
        ,
        \\{"v":1,"hash":"84b671027fc39996eb7e8ea2c052f357fff7d858753972d5998cb76f4c642a7e","payload":{"type":"bind","id":"bind-old-2","fb_id":"fb-old","ts_ms":12,"status":"bound","target":{"type":"episode","project_key":"p1","session_id":"s1","start_node":3,"end_node":4,"run_id":"0123456789abcdef0123456789abcdef","turn_seq":2}}}
        ,
    };
    var records: [lines.len]uf.Payload = undefined;
    for (lines, &records) |line, *rec| rec.* = (try uf.Envelope.decode(a, line)).payload;
    const folded = try uf.fold(a, &records);
    try t.expectEqual(uf.BindState.bound, folded[0].binding);
    try t.expectEqual(@as(?u64, 1), folded[0].target.turn_seq);
    try t.expectEqual(@as(?u64, 2), folded[0].target.end_node);
}
