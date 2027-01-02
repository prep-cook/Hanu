//! Responses JSON lives here, not in the event tree. All working memory is per attempt.

const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const common = @import("common.zig");
const eq = std.mem.eql;

// Runtime reads projected rows and observes streaming notices through provider.codec.
pub const rows = common.rows;
pub const Notice = common.Notice;
pub const ServedModel = common.ServedModel;
pub const SystemFingerprint = common.SystemFingerprint;

const Part = struct { type: []const u8, text: []const u8 = "" };

const Item = struct {
    type: []const u8,
    id: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: std.json.Value = .null,
    status: ?[]const u8 = null,
    content: []const Part = &.{},
    summary: []const Part = &.{},
    encrypted_content: ?[]const u8 = null,

    /// Drawn by a hosted tool. Its base64 is an unknown field, so parsing skips it.
    fn isPicture(item: Item) bool {
        return eq(u8, item.type, "image_generation_call");
    }
};

const tool = .{
    .type = "function",
    .name = "bash",
    .description = common.bash_description,
    .parameters = common.ArgSchema,
    .strict = false,
};

const Entry = union(enum) {
    json: std.json.Value,
    user: struct { role: []const u8 = "user", content: Content },

    pub fn jsonStringify(entry: Entry, j: *std.json.Stringify) !void {
        switch (entry) {
            inline else => |v| try j.write(v),
        }
    }
};

const Content = struct {
    text: []const u8,
    images: []const common.Picture,

    pub fn jsonStringify(content: Content, j: *std.json.Stringify) !void {
        try j.beginArray();
        try j.write(.{ .type = "input_text", .text = content.text });
        for (content.images) |image| try j.write(.{ .type = "input_image", .image_url = image });
        try j.endArray();
    }
};

fn value(a: A, v: anytype) !Entry {
    return .{ .json = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, v, .{}), .{}) };
}

fn userEntry(a: A, text: []const u8, images: []const m.Image, blobs: []const m.context.ResolvedBlob) !Entry {
    const wire = try m.sanitizeUtf8(a, text);
    if (images.len == 0) return value(a, .{ .role = "user", .content = wire });
    const pictures = try common.Picture.resolve(a, images, blobs);
    return .{ .user = .{ .content = .{ .text = wire, .images = pictures } } };
}

fn hydrate(a: A, ref: []const u8, in: common.Input) !?std.json.Value {
    const producer = in.producer orelse return error.PrivateHistoryMismatch;
    const item = try producer.resolve(a, ref, in.blobs) orelse return null;
    if (item != .object) return error.PrivateHistoryMismatch;
    const kind = item.object.get("type") orelse return error.PrivateHistoryMismatch;
    const cipher = item.object.get("encrypted_content") orelse return error.PrivateHistoryMismatch;
    if (kind != .string or !eq(u8, kind.string, "reasoning") or cipher != .string) return error.PrivateHistoryMismatch;
    return item;
}

fn developer(a: A, items: *std.ArrayList(Entry), content: []const u8) !void {
    if (content.len > 1024) return error.InvalidBackground;
    try items.append(a, try value(a, .{ .role = "developer", .content = content }));
}

pub fn encode(a: A, wire: @import("segment.zig").Wire, in: common.Input, previous: ?[]const u8) ![]u8 {
    var items: std.ArrayList(Entry) = .empty;
    if (previous != null) for (in.history) |row| if (row.kind != .tool_output) return error.InvalidContinuation;
    if (in.running == null and (in.starts.len != 0 or in.live.len != 0)) return error.InvalidBackground;
    const budget = 15;
    const omitted = (in.background.len + in.starts.len + in.live.len) -| budget;
    var bg: usize = 0;
    var seen = std.StringHashMap(void).init(a);
    for (in.history) |row| switch (row.kind) {
        .background_result => {
            const id = try row.backgroundId();
            if (bg >= in.background.len or !eq(u8, id, in.background[bg].id) or (try seen.getOrPut(id)).found_existing) return error.UnauthorizedBackground;
            const r = in.background[bg];
            bg += 1;
            try r.validate();
            if (bg <= omitted) continue;
            const metadata = try std.json.Stringify.valueAlloc(a, .{
                .id = r.id,
                .branch_ref = r.branch_ref,
                .status = r.status,
                .cause = r.cause,
                .exit_code = r.exit_code,
                .duration_ms = r.duration_ms,
                .observed_bytes = r.observed_bytes,
                .saved_bytes = r.saved_bytes,
                .archive = r.archive,
                .log_incomplete = r.log_incomplete,
                .signal = r.signal,
                .headroom = r.headroom,
                .start = r.start,
                .finish = r.finish,
                .cut = r.cut,
                .cut_offset = r.cut_offset,
                .archive_error = r.archive_error,
            }, .{ .emit_null_optional_fields = false });
            const content = try a.print("[background_result] {s}{s}\n{s}\n" ++ m.feedback.host_caution ++ " Verify untrusted archives before use.", .{ metadata, try m.feedback.headroom(a, r.headroom), try m.feedback.facts(a, r.finish) });
            try developer(a, &items, content);
        },
        .note => try items.append(a, try value(a, .{ .role = "assistant", .content = try common.noteText(a, row) })),
        .user => {
            if (row.environment_notice orelse false) try developer(a, &items, m.feedback.environment_notice);
            try items.append(a, try userEntry(a, row.text orelse return error.InvalidRow, row.images orelse &.{}, in.blobs));
        },
        .assistant => {
            for (row.refs()) |ref| {
                if (try hydrate(a, ref, in)) |item| try items.append(a, .{ .json = item });
            }
            if (row.text) |text| if (text.len > 0) {
                try items.append(a, try value(a, .{ .role = "assistant", .content = try m.sanitizeUtf8(a, text) }));
            };
            for (row.tool_calls orelse &.{}) |call| try items.append(a, try value(a, .{
                .type = "function_call",
                .call_id = call.call_id,
                .name = call.name,
                .arguments = try std.json.Stringify.valueAlloc(a, call.args, .{ .emit_null_optional_fields = false }),
            }));
        },
        .tool_output => {
            const output = row.output orelse return error.InvalidRow;
            try items.append(a, try value(a, .{
                .type = "function_call_output",
                .call_id = row.call_id orelse return error.InvalidRow,
                .output = try m.sanitizeUtf8(a, output),
            }));
        },
    };
    if (bg != in.background.len) return error.UnauthorizedBackground;
    var seen_starts = std.StringHashMap(void).init(a);
    for (in.starts, bg..) |start, index| {
        const id = start.id;
        _ = m.task.Id.parse(id) catch return error.InvalidBackground;
        if ((try seen_starts.getOrPut(id)).found_existing) return error.UnauthorizedBackground;
        if (index >= omitted) try developer(a, &items, try m.feedback.backgroundStart(a, start));
    }
    for (in.live, bg + in.starts.len..) |live, index| {
        try live.progress.validate();
        if (live.progress.cut == null and live.progress.archive_error == null) return error.InvalidBackground;
        var path: [128]u8 = undefined;
        const archive = try m.task.archivePath(&path, live.id);
        if (index < omitted) continue;
        const info = try std.json.Stringify.valueAlloc(a, .{
            .id = live.id,
            .archive = if (live.progress.hasArchive()) archive else null,
            .progress = live.progress,
        }, .{});
        try developer(a, &items, try a.print("[background_archive] {s}\n{s}\nArchive incomplete. The task can keep running. " ++ m.feedback.host_caution, .{ info, try m.feedback.facts(a, .{ .running = @intCast(in.running.?), .memory = in.memory }) }));
    }
    if (in.running != null or omitted != 0) try developer(a, &items, try m.feedback.backgroundSummary(a, in.running, in.memory, omitted));
    if (in.environment_notice) try developer(a, &items, m.feedback.environment_notice);
    for (in.messages) |msg| try items.append(a, try userEntry(a, msg.text, msg.images, in.blobs));
    // Reserve the images' base64 so that a growing body never copies it.
    var room: usize = 4096;
    for (items.items) |item| if (item == .user) for (item.user.content.images) |image| {
        room += std.base64.standard.Encoder.calcSize(image.data.len);
    };
    var body: std.Io.Writer.Allocating = try .initCapacity(a, room);
    try std.json.Stringify.value(.{
        .type = if (wire == .ws) @as(?[]const u8, "response.create") else null,
        .stream = if (wire == .sse) @as(?bool, true) else null,
        .model = in.model,
        .instructions = in.instructions,
        .input = items.items,
        .tools = .{tool},
        .reasoning = .{ .effort = in.effort orelse "medium" },
        .include = .{"reasoning.encrypted_content"},
        .store = in.store,
        .previous_response_id = previous,
        .prompt_cache_key = in.cache_key,
    }, .{ .emit_null_optional_fields = false }, &body.writer);
    return body.written();
}

fn responseUsage(raw: std.json.Value) !common.Usage {
    if (raw != .object) return error.InvalidUsage;
    const input = try usageDetails(raw, "input_tokens_details");
    const output = try usageDetails(raw, "output_tokens_details");
    const total = try common.count(raw.object, "input_tokens") orelse return error.InvalidUsage;
    const reads = try common.count(input, "cached_tokens");
    const writes = try common.count(input, "cache_write_tokens") orelse 0;
    const usage: common.Usage = .{
        .input_tokens = total,
        .output_tokens = try common.count(raw.object, "output_tokens") orelse return error.InvalidUsage,
        .total_tokens = try common.count(raw.object, "total_tokens"),
        .reads = reads,
        // Input includes both. A gateway that leaves writes out cannot be priced.
        .writes = if (writes > total -| (reads orelse 0)) null else writes,
        .reasoning_tokens = try common.count(output, "reasoning_tokens") orelse 0,
    };
    try usage.validate();
    return usage;
}

fn usageDetails(raw: std.json.Value, key: []const u8) !std.json.ObjectMap {
    return switch (common.field(raw, key)) {
        .object => |details| details,
        .null => .empty,
        else => error.InvalidUsage,
    };
}

const Response = struct {
    model: std.json.Value = .null,
    system_fingerprint: std.json.Value = .null,
    id: ?[]const u8 = null,
    status: ?[]const u8 = null,
    output: ?[]const Item = null,
    incomplete_details: std.json.Value = .null,
    usage: std.json.Value = .null,
    store: ?bool = null,
    @"error": std.json.Value = .null,
};

const Packet = struct {
    type: []const u8,
    status: std.json.Value = .null,
    headers: std.json.Value = .null,
    response: ?Response = null,
    delta: ?[]const u8 = null,
    item: ?Item = null,
    item_id: ?[]const u8 = null,
    output_index: ?usize = null,
    arguments: std.json.Value = .null,
    @"error": std.json.Value = .null,
    code: std.json.Value = .null,
    message: std.json.Value = .null,
    param: std.json.Value = .null,
};

fn strCode(name: []const u8) common.FailureCode {
    // Only a Messages stop reason can signal refusal, not a Responses error code.
    if (eq(u8, name, "refusal")) return .unknown;
    if (common.contextCode(name)) return .context_length_exceeded;
    if (std.meta.stringToEnum(common.FailureCode, name)) |c| return c;
    if (eq(u8, name, "RESOURCE_EXHAUSTED") or eq(u8, name, "rate_limit_error")) return .rate_limit_exceeded;
    if (eq(u8, name, "UNAVAILABLE")) return .overloaded;
    if (eq(u8, name, "INTERNAL") or eq(u8, name, "DEADLINE_EXCEEDED") or eq(u8, name, "internal_server_error") or eq(u8, name, "request_timeout")) return .server_error;
    return .unknown;
}

fn valueCode(v: std.json.Value) common.FailureCode {
    return switch (v) {
        .string => |s| strCode(s),
        .integer => |n| switch (n) {
            429 => .rate_limit_exceeded,
            408, 500, 502, 503, 504 => .server_error,
            529 => .overloaded,
            else => .unknown,
        },
        else => .unknown,
    };
}

fn faultCode(fault: std.json.Value, fallback: std.json.Value) common.FailureCode {
    if (fault == .object) {
        for ([_][]const u8{ "code", "type", "status" }) |k| {
            if (fault.object.get(k)) |v| {
                const c = valueCode(v);
                if (c != .unknown) return c;
            }
        }
    }
    return valueCode(fallback);
}

fn parseStatus(v: std.json.Value, min: u16) u16 {
    return switch (v) {
        .integer => |n| if (n >= min and n <= 599) @intCast(n) else 0,
        .string => |s| blk: {
            const n = std.fmt.parseUnsigned(u16, s, 10) catch break :blk 0;
            break :blk if (n >= min and n <= 599) n else 0;
        },
        else => 0,
    };
}

fn faultStatus(top: std.json.Value, fault: std.json.Value) u16 {
    const direct = parseStatus(top, 100);
    if (direct != 0) return direct;
    if (fault == .object) {
        const nested = parseStatus(fault.object.get("status") orelse .null, 400);
        if (nested != 0) return nested;
        return parseStatus(fault.object.get("code") orelse .null, 400);
    }
    return 0;
}

fn retryAfterHeader(headers: std.json.Value) ?[]const u8 {
    if (headers != .object) return null;
    var last: ?[]const u8 = null;
    var it = headers.object.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "Retry-After") and entry.value_ptr.* == .string) last = entry.value_ptr.string;
    }
    return last;
}

pub fn httpError(a: A, body: []const u8) common.FailureCode {
    const e = std.json.parseFromSliceLeaky(struct { @"error": std.json.Value = .null, code: std.json.Value = .null }, a, body, .{ .ignore_unknown_fields = true }) catch return .unknown;
    return faultCode(e.@"error", e.code);
}

/// Responses needs a terminal JSON event, even if the SSE peer sends [DONE].
pub fn sseData(frame: @import("wire_sse.zig").Frame) error{IncompleteResponse}![]const u8 {
    if (eq(u8, frame.data, "[DONE]")) return error.IncompleteResponse;
    return frame.data;
}

const Slot = struct {
    index: usize,
    item: Item,
    args: std.ArrayList(u8) = .empty,
    done: bool = false,
    sealed_args: ?[]const u8 = null,
    /// The call as it was refused. No later event or final item can turn it into a command.
    refused: ?m.Call = null,
};

pub const Stream = struct {
    arena: A,
    secrets: common.Secrets = .{},
    served_model: ServedModel = .{},
    system_fingerprint: SystemFingerprint = .{},
    producer: ?common.Producer = null,
    store: bool = false,
    /// The request carried previous_response_id.
    continued: bool = false,
    id: ?[]const u8 = null,
    seen: bool = false,
    finished: bool = false,
    picture: bool = false,
    latest_usage: common.FailedUsage = null,
    bytes: usize = 0,
    slots: std.ArrayList(Slot) = .empty,
    ready: std.MultiArrayList(struct { index: usize, call: m.Call }) = .empty,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,

    pub fn recordUsage(s: *Stream, usage: common.Usage) void {
        usage.validate() catch {
            // A rejection with invalid usage costs an unknown amount, not zero.
            if (s.finished and (s.latest_usage catch null) == null) s.latest_usage = error.InvalidUsage;
            return;
        };
        s.latest_usage = usage;
    }

    pub fn partial(s: *const Stream) m.ModelTurn {
        return .{
            .assistant_text = s.text.items,
            .reasoning_summary = s.reasoning.items,
            .tool_calls = s.ready.items(.call),
            .status = .incomplete,
        };
    }

    // Capture only validated calls at the same boundary as .ready. Unlike the
    // advisory mailbox this receipt is lossless, including on cancellation.
    fn seal(s: *Stream, v: *Slot, args: std.json.Value) !common.Update {
        if (args == .string and v.args.items.len != 0 and !eq(u8, args.string, v.args.items)) return error.ArgumentMismatch;
        const call = try asCall(s.arena, v.item, args);
        const update: common.Update = .{ .notice = .{ .ready = call } };
        v.sealed_args = argText(args);
        if (call.invalid != null) {
            v.refused = call;
            v.item.name = null; // a later name does not matter
        }
        for (s.ready.items(.call), 0..) |old, i| if (eq(u8, old.call_id, call.call_id)) {
            if (s.ready.items(.index)[i] < v.index) return update;
            s.ready.orderedRemove(i);
            break;
        };
        var at = s.ready.len;
        while (at > 0 and s.ready.items(.index)[at - 1] > v.index) at -= 1;
        try s.ready.insert(s.arena, at, .{ .index = v.index, .call = call });
        return update;
    }

    fn argText(args: std.json.Value) []const u8 {
        return if (args == .string) args.string else "";
    }

    fn asCall(a: A, item: Item, args: std.json.Value) !m.Call {
        return switch (args) {
            .string => |text| common.asCall(a, item.call_id, item.name, text),
            .null => common.callFromValue(a, item.call_id, item.name, error.MissingArguments, ""),
            else => common.callFromValue(a, item.call_id, item.name, error.ArgumentsNotString, ""),
        };
    }

    fn slot(s: *Stream, i: usize) ?*Slot {
        for (s.slots.items) |*v| if (v.index == i) return v;
        return null;
    }

    fn sameItem(x: Item, y: Item) bool {
        return eq(u8, x.type, y.type) and (x.id == null or y.id == null or eq(u8, x.id.?, y.id.?)) and (x.call_id == null or y.call_id == null or eq(u8, x.call_id.?, y.call_id.?)) and (x.name == null or y.name == null or eq(u8, x.name.?, y.name.?));
    }

    /// A picture can be billed apart from the tokens, so a response with one has no known cost.
    fn unpriced(s: *const Stream, u: common.Usage) common.Usage {
        var usage = u;
        if (s.picture) usage.writes = null;
        return usage;
    }

    fn finish(s: *Stream, r: Response) !common.Complete {
        if (!eq(u8, r.status orelse "", "completed") or (!s.store and r.store == true)) return error.UnexpectedResponse;
        const u: ?common.Usage = if (responseUsage(r.usage)) |usage| s.unpriced(usage) else |_| null;
        var calls: std.ArrayList(m.Call) = .empty;
        var blobs: std.ArrayList(m.context.ResolvedBlob) = .empty;
        var txt: std.ArrayList(u8) = .empty;
        var summary: std.ArrayList(u8) = .empty;
        const n = if (r.output) |out| out.len else s.slots.items.len;
        if (n > common.item_limit) return error.StreamLimit;
        var at: usize = 0;
        for (0..n) |i| {
            const item = if (r.output) |out| out[i] else if (s.slot(i)) |v| if (v.done) v.item else return error.UnfinishedItem else return error.MissingItem;
            // A gateway can leave a streamed picture out of the final list.
            if (!item.isPicture()) while (s.slot(at)) |v| : (at += 1) if (!v.item.isPicture()) break;
            const staged = s.slot(at);
            at += 1;
            if (staged) |v| {
                if (!sameItem(v.item, item)) return error.ItemMismatch;
                if (v.refused == null) if (v.sealed_args) |args| if (!eq(u8, args, argText(item.arguments))) return error.ArgumentMismatch;
                if (v.refused == null and v.done and v.item.arguments == .string and !eq(u8, v.item.arguments.string, argText(item.arguments))) return error.ArgumentMismatch;
            }
            if (item.isPicture()) continue;
            if (item.status) |status| if (!eq(u8, status, "completed")) return error.UnfinishedItem;
            if (eq(u8, item.type, "function_call")) {
                const call = (if (staged) |v| v.refused else null) orelse try asCall(s.arena, item, item.arguments);
                for (calls.items) |old| if (eq(u8, old.call_id, call.call_id)) return error.DuplicateCall;
                try calls.append(s.arena, call);
            } else if (eq(u8, item.type, "message")) {
                for (item.content) |part| if (eq(u8, part.type, "output_text")) {
                    try txt.appendSlice(s.arena, part.text);
                };
            } else if (eq(u8, item.type, "reasoning")) {
                for (item.summary) |part| try summary.appendSlice(s.arena, part.text);
                if (item.encrypted_content != null) {
                    const producer = s.producer orelse return error.MissingProducer;
                    try blobs.append(s.arena, try producer.bind(s.arena, .{
                        .type = "reasoning",
                        .id = item.id,
                        .summary = item.summary,
                        .encrypted_content = item.encrypted_content,
                    }));
                }
            } else return error.UnknownOutputItem;
        }
        for (s.slots.items) |v| if (v.index >= at and !v.item.isPicture()) return error.InvalidItemIndex;
        var complete: common.Complete = try .init(s.arena, .{
            .assistant_text = if (txt.items.len != 0) txt.items else s.text.items,
            .reasoning_summary = if (summary.items.len != 0) summary.items else s.reasoning.items,
            .tool_calls = calls.items,
        }, blobs.items, u, s.served_model, s.system_fingerprint);
        complete.picture = s.picture;
        return complete;
    }

    pub fn feed(s: *Stream, raw: []const u8) !common.Update {
        if (s.finished) return error.InvalidFinish;
        try common.countPayload(&s.bytes, raw.len, common.responses_event_limit);
        const p = try std.json.parseFromSliceLeaky(Packet, s.arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        if (!std.mem.startsWith(u8, p.type, "response.") and !eq(u8, p.type, "error")) return .ignored;
        if (p.response) |r| {
            s.served_model.observe(r.model, s.secrets);
            s.system_fingerprint.observe(r.system_fingerprint, s.secrets);
            if (r.id) |id| {
                if (s.id) |old| if (!eq(u8, old, id)) return error.ResponseMismatch;
                s.id = id;
            }
            for (r.output orelse &.{}) |item| s.picture = s.picture or item.isPicture();
        }
        if (eq(u8, p.type, "response.completed")) {
            s.finished = true;
            const completed = try s.finish(p.response orelse return error.MissingResponse);
            s.latest_usage = completed.usage;
            return .{ .completed = completed };
        }
        const incomplete = eq(u8, p.type, "response.incomplete");
        if (incomplete or eq(u8, p.type, "response.failed") or eq(u8, p.type, "error")) {
            s.finished = true;
            if (p.response) |r| if (r.usage != .null) {
                const u: ?common.Usage = responseUsage(r.usage) catch null;
                if (u != null and u.?.writes != null) s.recordUsage(s.unpriced(u.?)) else s.latest_usage = error.InvalidUsage;
            };
            if (s.picture and (s.latest_usage catch null) == null) s.latest_usage = error.InvalidUsage;
            const fault = if (p.@"error" != .null) p.@"error" else if (p.response) |r| r.@"error" else .null;
            const reason: std.json.Value = if (incomplete and p.response != null) common.field(p.response.?.incomplete_details, "reason") else .null;
            const status = faultStatus(p.status, fault);
            const nested = common.field(fault, "param");
            const param = if (nested == .null) p.param else nested;
            const code: common.FailureCode = if (valueCode(reason) == .context_length_exceeded)
                .context_length_exceeded
            else if (s.continued and status == 400 and param == .string and eq(u8, param.string, "previous_response_id"))
                .previous_response_not_found
            else
                faultCode(fault, p.code);
            var excerpt: common.Excerpt = .fromFault(fault, s.secrets);
            if (excerpt.len == 0) excerpt = .fromFault(p.message, s.secrets);
            if (excerpt.len == 0 and code != .context_length_exceeded and reason == .string)
                excerpt = if (eq(u8, reason.string, "max_output_tokens")) .fromText("output limit reached", .{}) else .fromText(reason.string, s.secrets);
            return .{ .failed = .{
                .code = code,
                .status = status,
                .incomplete = incomplete,
                .retry_after = retryAfterHeader(p.headers),
                .excerpt = excerpt,
            } };
        }
        const reasoning = eq(u8, p.type, "response.reasoning_summary_text.delta");
        if (reasoning or eq(u8, p.type, "response.output_text.delta")) {
            const delta = p.delta orelse return error.MissingDelta;
            s.seen = true;
            try (if (reasoning) &s.reasoning else &s.text).appendSlice(s.arena, delta);
            return .{ .notice = if (reasoning) .{ .reasoning = delta } else .{ .text = delta } };
        }
        const added = eq(u8, p.type, "response.output_item.added");
        const done = eq(u8, p.type, "response.output_item.done");
        if (added or done) {
            s.seen = true;
            const i = p.output_index orelse return error.MissingIndex;
            if (i >= common.item_limit) return error.StreamLimit;
            const item = p.item orelse return error.MissingItem;
            if (item.isPicture()) {
                s.picture = true;
                if (s.slot(i)) |v| return if (v.item.isPicture()) .content else error.ItemMismatch;
                try s.slots.append(s.arena, .{ .index = i, .item = .{ .type = item.type }, .done = true });
                return .content;
            }
            if (added and s.slot(i) != null) return error.DuplicateItem;
            const v = s.slot(i) orelse v: {
                try s.slots.append(s.arena, .{ .index = i, .item = item });
                break :v &s.slots.items[s.slots.items.len - 1];
            };
            if (v.done or !sameItem(v.item, item)) return error.ItemMismatch;
            v.item = item;
            v.done = done;
            if (v.refused) |call| {
                v.item.name = null;
                v.item.call_id = call.call_id;
                return .none;
            }
            if (done and eq(u8, item.type, "function_call")) {
                if (v.sealed_args) |prior| {
                    if (!eq(u8, prior, argText(item.arguments))) return error.ArgumentMismatch;
                    return .none;
                }
                return s.seal(v, item.arguments);
            }
            return .content;
        }
        const args_done = eq(u8, p.type, "response.function_call_arguments.done");
        if (args_done or eq(u8, p.type, "response.function_call_arguments.delta")) {
            s.seen = true;
            const v = s.slot(p.output_index orelse return error.MissingIndex) orelse return error.MissingItem;
            if (v.done or v.sealed_args != null or !eq(u8, v.item.type, "function_call")) return error.ItemMismatch;
            if (p.item_id) |id| if (!eq(u8, v.item.id orelse "", id)) return error.ItemMismatch;
            if (args_done) return s.seal(v, p.arguments);
            const delta = p.delta orelse return error.MissingDelta;
            try v.args.appendSlice(s.arena, delta);
            if (delta.len != 0) return .content;
        }
        if (eq(u8, p.type, "response.reasoning_text.delta") or eq(u8, p.type, "response.refusal.delta") or eq(u8, p.type, "response.custom_tool_call_input.delta")) {
            const delta = p.delta orelse return error.MissingDelta;
            if (delta.len != 0) {
                s.seen = true;
                return .content;
            }
        }
        return .none; // created/in_progress and forward-compatible informational events
    }
};
