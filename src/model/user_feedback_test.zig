const std = @import("std");
const t = std.testing;
const m = @import("types.zig");
const uf = m.user_feedback;

test "feedback schema limits match RFC v2 section 8" {
    try t.expectEqual(@as(u8, 1), uf.schema_version);
    try t.expectEqual(@as(usize, 128), uf.max_id_bytes);
    try t.expectEqual(@as(usize, 1024), uf.max_note_bytes);
    try t.expectEqual(@as(usize, 4096), uf.max_record_bytes);
    try t.expectEqual(@as(u64, 16 * 1024 * 1024), uf.max_segment_bytes);
    try t.expectEqual(@as(usize, 200), uf.max_export_segments);
    try t.expectEqual(@as(usize, 1024 * 1024), uf.max_export_bytes);
}

test "feedback enums require exact string names and resolution open state matches RFC" {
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
        const wire = try a.print("\"{s}\"", .{name});
        try t.expectEqual(want, try std.json.parseFromSliceLeaky(T, a, wire, .{}));
        try t.expectEqual(want, try std.json.parseFromValueLeaky(T, a, .{ .string = name }, .{}));
        for ([_][]const u8{ "0", "1", "\"0\"", "\"1\"", "\"unknown_tag\"", "true", "null" }) |bad| {
            try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(T, a, bad, .{}));
        }
        try t.expectError(error.InvalidEnumTag, std.json.parseFromValueLeaky(T, a, .{ .integer = 0 }, .{}));
        try t.expectError(error.InvalidEnumTag, std.json.parseFromValueLeaky(T, a, .{ .string = "0" }, .{}));
    }

    try t.expect(uf.ResolutionStatus.triaged.isOpen());
    try t.expect(uf.ResolutionStatus.reverted.isOpen());
    try t.expect(!uf.ResolutionStatus.promoted.isOpen());
    try t.expect(!uf.ResolutionStatus.rejected.isOpen());
    try t.expect(!uf.ResolutionStatus.wontfix.isOpen());
}

test "validId and validateNote enforce exact byte, character and UTF-8 bounds" {
    const max_id = &@as([128]u8, @splat('a'));
    const over_id = &@as([129]u8, @splat('a'));
    for ([_][]const u8{ "a", "fb-19", "fb_19.a-Z0", "...", max_id }) |ok| try t.expect(uf.validId(ok));
    for ([_][]const u8{ "", ".", "..", over_id, "a/b", "a b", "a:b", "a\x00b", "界", "-a\n" }) |bad| try t.expect(!uf.validId(bad));

    const max_note = &@as([1024]u8, @splat('x'));
    const over_note = &@as([1025]u8, @splat('x'));
    var utf8_1024: [1024]u8 = undefined;
    for (0..256) |i| @memcpy(utf8_1024[i * 4 ..][0..4], "🌐");
    try uf.validateNote("");
    try uf.validateNote("line1\n中文 🌐");
    try uf.validateNote(max_note);
    try uf.validateNote(&utf8_1024);
    try t.expectError(error.NoteTooLarge, uf.validateNote(over_note));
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
            const line = try uf.Envelope.encode(a, payload);
            const decoded = try uf.Envelope.decode(a, line);
            try t.expectEqualDeep(payload, decoded.payload);
        }
    }

    for ([_]uf.TargetType{ .model_turn, .tool_call, .host }) |tt| {
        const bad: uf.Payload = .{ .feedback = .{
            .id = "fb-bad",
            .ts_ms = 100,
            .rating = .down,
            .acceptance = .rejected,
            .target = .{ .type = tt },
        } };
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.validatePayload(bad));
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.Envelope.encode(a, bad));
        const invalid = try std.json.Stringify.valueAlloc(a, uf.Envelope{ .hash = "", .payload = bad }, .{});
        try t.expectError(error.AcceptanceRequiresTaskTarget, uf.Envelope.decode(a, invalid));

        const ok_without_acceptance: uf.Payload = .{ .feedback = .{
            .id = "fb-plain",
            .ts_ms = 100,
            .rating = .down,
            .target = .{ .type = tt },
        } };
        _ = try uf.Envelope.encode(a, ok_without_acceptance);
    }
}

test "encoded envelopes over 4 KiB and notes over 1024 B are rejected" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    // Note > 1024 B rejected with NoteTooLarge.
    const over_note = &@as([1025]u8, @splat('a'));
    try t.expectError(error.NoteTooLarge, uf.Envelope.encode(a, .{ .feedback = .{
        .id = "fb-note-over",
        .ts_ms = 1,
        .rating = .note,
        .note = over_note,
        .target = .{ .type = .host },
    } }));

    // 1024 control bytes pass validateNote (<= 1024 B, valid UTF-8, no NUL)
    // but expand to 6144 bytes of \u0001 JSON escapes, triggering RecordTooLarge.
    const ctrl_1024 = &@as([1024]u8, @splat(0x01));
    try uf.validateNote(ctrl_1024);
    const oversized: uf.Payload = .{ .feedback = .{
        .id = "fb-huge-json",
        .ts_ms = 1,
        .rating = .note,
        .note = ctrl_1024,
        .target = .{ .type = .host },
    } };
    try t.expectError(error.RecordTooLarge, uf.Envelope.encode(a, oversized));

    // A 1024-byte plain ASCII note stays comfortably under 4096 B and round-trips.
    const ok_1024 = &@as([1024]u8, @splat('a'));
    const line = try uf.Envelope.encode(a, .{ .feedback = .{
        .id = "fb-note-max",
        .ts_ms = 1,
        .rating = .note,
        .note = ok_1024,
        .target = .{ .type = .host },
    } });
    try t.expect(line.len <= uf.max_record_bytes);
    _ = try uf.Envelope.decode(a, line);

    // Raw lines longer than 4096 B are rejected by parse before decoding.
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
            .target = .{
                .type = .tool_call,
                .project_key = "p1",
                .session_id = "s1",
                .node_id = 42,
                .call_id = "call-7",
            },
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
            .target = .{
                .type = .episode,
                .project_key = "p1",
                .session_id = "s1",
                .start_node = 1,
                .end_node = std.math.maxInt(u64),
                .run_id = "run-9",
                .turn_seq = 3,
            },
            .binding = .pending,
        } },
        .{ .bind = .{
            .id = "bind-1",
            .fb_id = "fb-20",
            .ts_ms = 1798430000010,
            .status = .bound,
            .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 1, .end_node = 6 },
        } },
        .{ .bind = .{
            .id = "bind-2",
            .fb_id = "fb-20",
            .ts_ms = 1798430000015,
            .status = .unbound,
            .reason = "cancelled before publication",
        } },
        .{ .resolution = .{
            .id = "res-1",
            .fb_id = "fb-19",
            .ts_ms = 1798430000020,
            .status = .promoted,
            .proposal_id = "prop-4",
            .ref = "commit:abc123",
            .note = "fixed by rule ctx-keep-constraints",
        } },
    };

    for (payloads) |p| {
        const line = try uf.Envelope.encode(a, p);
        try t.expect(std.mem.find(u8, line, "\"type\":\"") != null);
        // Optional null fields must not appear in serialized JSON.
        try t.expect(std.mem.find(u8, line, ":null") == null);

        // Round-trip through Envelope.decode and through std.json.parseFromSlice (GPA).
        const decoded = try uf.Envelope.decode(a, line);
        try t.expectEqual(@as(u8, uf.schema_version), decoded.v);
        try t.expectEqualDeep(p, decoded.payload);
        try t.expectEqualStrings(line, try std.json.Stringify.valueAlloc(a, decoded, .{}));

        var parsed = try std.json.parseFromSlice(uf.Envelope, t.allocator, line, .{});
        defer parsed.deinit();
        try parsed.value.verify(t.allocator);
        try t.expectEqualDeep(p, parsed.value.payload);
    }

    // Reordered keys (with "type" last in payload) parse and verify cleanly.
    const fb: uf.Payload = .{ .feedback = .{
        .id = "fb-order",
        .ts_ms = 7,
        .source = .eval,
        .rating = .note,
        .kind = .other,
        .target = .{ .type = .host },
        .binding = .bound,
    } };
    // Pin field order and omission against the legacy checksum input, not the encoder under test.
    const hash = m.BlobHash.of(
        \\{"v":1,"payload":{"type":"feedback","id":"fb-order","ts_ms":7,"source":"eval","rating":"note","kind":"other","target":{"type":"host"},"binding":"bound"}}
    ).hex();
    const reordered = try a.print(
        "{{\"payload\":{{\"binding\":\"bound\",\"target\":{{\"type\":\"host\"}},\"kind\":\"other\",\"rating\":\"note\",\"source\":\"eval\",\"ts_ms\":7,\"id\":\"fb-order\",\"type\":\"feedback\"}},\"hash\":\"{s}\",\"v\":1}}",
        .{&hash},
    );
    const parsed_reordered = try uf.Envelope.decode(a, reordered);
    try t.expectEqualDeep(fb, parsed_reordered.payload);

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

    for ([_][]const u8{
        // Missing type discriminator
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Unknown type discriminator
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"other\",\"id\":\"fb-1\"}}",
        // Unknown field in envelope
        "{\"v\":1,\"hash\":\"abc\",\"extra\":true,\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Unknown field in payload
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"extra\":1,\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Duplicate field in payload
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"id\":\"fb-2\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Duplicate field in nested target
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\",\"type\":\"session\"},\"binding\":\"bound\"}}",
        // Ordinal enum tag
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":0,\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Quoted integer for ts_ms
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":\"1\",\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Quoted integer for node_id
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"model_turn\",\"node_id\":\"5\"},\"binding\":\"bound\"}}",
        // Negative node_id
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"model_turn\",\"node_id\":-1},\"binding\":\"bound\"}}",
        // Float for v
        "{\"v\":1.0,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Byte array for string field
        "{\"v\":1,\"hash\":[97],\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"kind\":\"unknown\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Missing required field
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"feedback\",\"id\":\"fb-1\",\"ts_ms\":1,\"source\":\"human\",\"rating\":\"up\",\"target\":{\"type\":\"host\"},\"binding\":\"bound\"}}",
        // Trailing document
        "{\"v\":1,\"hash\":\"abc\",\"payload\":{\"type\":\"bind\",\"id\":\"b1\",\"fb_id\":\"f1\",\"ts_ms\":1,\"status\":\"unbound\"}}{}",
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

    var diff_source = base;
    diff_source.source = .advisor;
    try t.expect(!uf.eqlSubmission(base, diff_source));

    var diff_rating = base;
    diff_rating.rating = .up;
    try t.expect(!uf.eqlSubmission(base, diff_rating));

    var diff_kind = base;
    diff_kind.kind = .prompt;
    try t.expect(!uf.eqlSubmission(base, diff_kind));

    var diff_note = base;
    diff_note.note = null;
    try t.expect(!uf.eqlSubmission(base, diff_note));

    var empty_note = diff_note;
    empty_note.note = "";
    try t.expect(!uf.eqlSubmission(diff_note, empty_note));

    var diff_acc = base;
    diff_acc.acceptance = .accepted;
    try t.expect(!uf.eqlSubmission(base, diff_acc));

    var diff_target = base;
    diff_target.target.end_node = 5;
    try t.expect(!uf.eqlSubmission(base, diff_target));
}

test "fold reduces pending, bind and open/closed resolution transitions in append order" {
    const records = [_]uf.Payload{
        // First feedback starts pending during an active turn.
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
        // Second feedback starts pending and ends unbound after cancel.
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
        // Bind fb-1 to published episode nodes.
        .{ .bind = .{
            .id = "bind-1",
            .fb_id = "fb-1",
            .ts_ms = 20,
            .status = .bound,
            .target = .{ .type = .episode, .project_key = "p1", .session_id = "s1", .start_node = 3, .end_node = 8 },
        } },
        // Mark fb-2 unbound on cancellation without inventing a head.
        .{ .bind = .{
            .id = "bind-2",
            .fb_id = "fb-2",
            .ts_ms = 21,
            .status = .unbound,
            .reason = "cancelled",
        } },
        // Resolution history on fb-1: triaged (open) -> promoted (closed) -> reverted (open) -> rejected (closed).
        .{ .resolution = .{ .id = "res-1", .fb_id = "fb-1", .ts_ms = 30, .status = .triaged } },
        .{ .resolution = .{ .id = "res-1", .fb_id = "fb-1", .ts_ms = 30, .status = .triaged } }, // duplicate ID ignored
        .{ .resolution = .{ .id = "res-2", .fb_id = "fb-1", .ts_ms = 40, .status = .promoted, .proposal_id = "prop-1" } },
        .{ .resolution = .{ .id = "res-3", .fb_id = "fb-1", .ts_ms = 50, .status = .reverted, .proposal_id = "prop-1", .note = "regressed" } },
        .{ .resolution = .{ .id = "res-4", .fb_id = "fb-1", .ts_ms = 60, .status = .wontfix, .note = "obsolete" } },
    };

    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var decoded: [records.len]uf.Payload = undefined;
    for (records, &decoded) |record, *dst| {
        dst.* = (try uf.Envelope.decode(a, try uf.Envelope.encode(a, record))).payload;
    }

    // Prefix checks verify every open/closed transition on fb-1.
    const stages = [_]struct { len: usize, status: ?uf.ResolutionStatus, open: bool }{
        .{ .len = 6, .status = null, .open = true },
        .{ .len = 7, .status = .triaged, .open = true },
        .{ .len = 9, .status = .promoted, .open = false },
        .{ .len = 10, .status = .reverted, .open = true },
        .{ .len = 11, .status = .wontfix, .open = false },
    };
    for (stages) |st| {
        const folded = try uf.fold(t.allocator, decoded[0..st.len]);
        defer uf.freeFolded(t.allocator, folded);
        try t.expectEqual(@as(usize, 2), folded.len);
        try t.expectEqualStrings("fb-1", folded[0].feedback.id);
        try t.expectEqual(st.status, folded[0].status());
        try t.expectEqual(st.open, folded[0].isOpen());
        // Closing feedback never alters its original rating or acceptance.
        try t.expectEqual(uf.Rating.down, folded[0].feedback.rating);
        try t.expectEqual(@as(?uf.Acceptance, .rejected), folded[0].feedback.acceptance);
    }

    // Check full folded state of both entries.
    const full = try uf.fold(t.allocator, &decoded);
    defer uf.freeFolded(t.allocator, full);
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
    const k2 = try base.key(t.allocator);
    try t.expectEqualStrings(&k1, &k2);
    // Must match SHA-256 of canonical JSON array [1,"https://api.example.test/v1","responses",null,"gpt-5.4"].
    const expected = m.BlobHash.of("[1,\"https://api.example.test/v1\",\"responses\",null,\"gpt-5.4\"]").hex();
    try t.expectEqualStrings(&expected, &k1);

    // Every field (and null vs empty profile, and delimiter boundaries) changes routeKey.
    const variants = [_]uf.RouteIdentity{
        .{ .version = 2, .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = "https://other.example.test/v1", .api = base.api, .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = "chat_completions", .profile = null, .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = "", .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = "glm", .wire_model = base.wire_model },
        .{ .normalized_base_url = base.normalized_base_url, .api = base.api, .profile = null, .wire_model = "gpt-5.4-mini" },
    };
    for (variants) |v| {
        const kv = try uf.routeKey(t.allocator, v);
        try t.expect(!std.mem.eql(u8, &k1, &kv));
    }

    // RouteDescriptor omits null profile and emits non-null profile.
    const desc_null = base.descriptor(&k1);
    try desc_null.verify(t.allocator);
    const json_null = try std.json.Stringify.valueAlloc(a, desc_null, .{});
    try t.expect(std.mem.find(u8, json_null, "\"profile\"") == null);
    const parsed_null = try std.json.parseFromSliceLeaky(uf.RouteDescriptor, a, json_null, .{});
    try t.expectEqualDeep(desc_null, parsed_null);

    const profiled: uf.RouteIdentity = .{
        .normalized_base_url = "https://api.z.ai/api/paas/v4",
        .api = "chat_completions",
        .profile = "glm",
        .wire_model = "glm-4.7",
    };
    const kp = try profiled.key(t.allocator);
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

test "TurnEnd round-trips strictly with named origin and stop_reason" {
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const te: uf.TurnEnd = .{ .head = @fromBackingInt(7), .origin = .human, .stop_reason = .@"error" };
    const wire = try std.json.Stringify.valueAlloc(a, te, .{});
    try t.expectEqualStrings("{\"head\":7,\"origin\":\"human\",\"stop_reason\":\"error\"}", wire);
    try t.expectEqualDeep(te, try std.json.parseFromSliceLeaky(uf.TurnEnd, a, wire, .{}));

    try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(uf.TurnEnd, a, "{\"head\":7,\"origin\":0,\"stop_reason\":\"done\"}", .{}));
    try t.expectError(error.InvalidEnumTag, std.json.parseFromSliceLeaky(uf.TurnEnd, a, "{\"head\":7,\"origin\":\"human\",\"stop_reason\":0}", .{}));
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
