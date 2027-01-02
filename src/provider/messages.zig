//! Anthropic Messages request and SSE semantics. Slices live in the attempt arena.
const std = @import("std");
const m = @import("hanu_model");
const common = @import("common.zig");
const Frame = @import("wire_sse.zig").Frame;
const A = std.mem.Allocator;
const Text = []const u8;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const eq = std.mem.eql;
const stringify = std.json.Stringify.valueAlloc;

pub const Request = struct { body: Text, stream: Stream };

const Replay = struct {
    projection: Text,
    /// Digest of everything sent before this answer. Older blobs have none.
    prefix: ?Text = null,
    content: []const Value,
};

const Role = enum { user, assistant };
const Message = struct {
    role: Role,
    content: std.ArrayList(Block) = .empty,

    pub fn jsonStringify(msg: Message, j: *std.json.Stringify) !void {
        try j.write(.{ .role = @tagName(msg.role), .content = msg.content.items });
    }
};

const Base64 = struct {
    image: common.Picture,

    pub fn jsonStringify(data: Base64, j: *std.json.Stringify) !void {
        try j.beginWriteRaw();
        try j.writer.writeByte('"');
        try data.image.base64(j.writer);
        try j.writer.writeByte('"');
        j.endWriteRaw();
    }
};

const Block = union(enum) {
    text: Text,
    image: common.Picture,
    result: struct { id: Text, output: Text },
    call: m.Call,
    replay: Value,

    pub fn jsonStringify(block: Block, j: *std.json.Stringify) !void {
        switch (block) {
            .text => |text| try j.write(.{ .type = "text", .text = text }),
            .image => |image| try j.write(.{ .type = "image", .source = .{
                .type = "base64",
                .media_type = switch (image.type) {
                    inline else => |kind| "image/" ++ @tagName(kind),
                },
                .data = Base64{ .image = image },
            } }),
            .result => |r| try j.write(.{ .type = "tool_result", .tool_use_id = r.id, .content = r.output }),
            .call => |call| try j.write(.{ .type = "tool_use", .id = call.call_id, .name = call.name, .input = call.args }),
            .replay => |value| try j.write(value),
        }
    }
};

const History = struct {
    arena: A,
    producer: common.Producer,
    messages: std.ArrayList(Message) = .empty,
    pending: []const m.Call = &.{},
    sent: Sha256 = .init(.{}),

    // One JSON value per line. JSON escapes line feeds, so values cannot run together.
    fn hash(h: *History, value: anytype) !void {
        var buf: [4096]u8 = undefined;
        var out: std.Io.Writer.Hashing(Sha256) = .initHasher(h.sent, &buf);
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
        try out.writer.writeByte('\n');
        try out.writer.flush();
        h.sent = out.hasher;
    }

    fn prefix(h: *const History) !Text {
        return h.arena.dupe(u8, &std.fmt.bytesToHex(h.sent.peek(), .lower));
    }

    fn append(h: *History, role: Role, block: Block) !void {
        try h.hash(.{ @tagName(role), block });
        if (h.messages.items.len == 0 or h.messages.getLast().role != role)
            try h.messages.append(h.arena, .{ .role = role });
        try h.messages.items[h.messages.items.len - 1].content.append(h.arena, block);
    }

    fn assistant(h: *History, row: m.context.Row, blobs: []const m.context.ResolvedBlob) !void {
        const a = h.arena;
        const calls = row.tool_calls orelse &.{};
        const text = row.text orelse "";
        const projection = try common.assistantDigest(a, text, calls);
        var original: ?Replay = null;
        // Validate every reference. Only a row with exactly one can use it.
        for (row.refs()) |ref| {
            const replay = try h.producer.replay(Replay, a, ref, blobs) orelse continue;
            for (replay.content) |block| {
                if (block != .object) return error.PrivateHistoryMismatch;
                checkDepth(block, 0) catch return error.PrivateHistoryMismatch;
            }
            if (row.refs().len == 1 and eq(u8, replay.projection, projection)) original = replay;
        }
        if (original) |replay| {
            // A signature covers everything before its block, including earlier thinking.
            const keep = eq(u8, replay.prefix orelse "", try h.prefix());
            for (replay.content) |block| if (keep or !isThinking(block)) try h.append(.assistant, .{ .replay = block });
        } else {
            if (text.len != 0) try h.append(.assistant, .{ .text = try m.sanitizeUtf8(a, text) });
            for (calls) |call| try h.append(.assistant, .{ .call = call });
        }
        h.pending = calls;
    }

    fn add(h: *History, row: m.context.Row, blobs: []const m.context.ResolvedBlob) !void {
        const a = h.arena;
        if (h.pending.len != 0 and row.kind != .tool_output) return error.UnclosedCalls;
        switch (row.kind) {
            .background_result => return error.BackgroundReplayUnsupported,
            .user => {
                if (row.environment_notice orelse false) try h.append(.user, .{ .text = "Host: " ++ m.feedback.environment_notice });
                const text = try m.sanitizeUtf8(a, row.text orelse return error.InvalidRow);
                const images = try common.Picture.resolve(a, row.images orelse &.{}, blobs);
                // Some providers refuse an empty text block beside images.
                if (text.len != 0 or images.len == 0) try h.append(.user, .{ .text = text });
                for (images) |image| try h.append(.user, .{ .image = image });
            },
            .note => try h.append(.assistant, .{ .text = try common.noteText(a, row) }),
            .assistant => try h.assistant(row, blobs),
            .tool_output => {
                const id = row.call_id orelse return error.InvalidRow;
                if (h.pending.len == 0 or !eq(u8, id, h.pending[0].call_id)) return error.UnmatchedOutput;
                h.pending = h.pending[1..];
                try h.append(.user, .{ .result = .{ .id = id, .output = try m.sanitizeUtf8(a, row.output orelse return error.InvalidRow) } });
            },
        }
    }
};

fn isThinking(block: Value) bool {
    const kind = common.field(block, "type");
    return kind == .string and (eq(u8, kind.string, "thinking") or eq(u8, kind.string, "redacted_thinking"));
}

pub fn encode(a: A, endpoint: Text, in: common.Input) !Request {
    try in.rejectBackground();
    if (in.effort) |effort| {
        if (eq(u8, effort, "none")) return error.MessagesUnsupportedEffortNone;
        if (eq(u8, effort, "minimal")) return error.MessagesUnsupportedEffortMinimal;
    }
    const producer = try common.Producer.init(a, "messages", endpoint, in.model);
    const instructions = try m.sanitizeUtf8(a, in.instructions);
    const tool = .{ .name = "bash", .description = common.bash_description, .input_schema = common.ArgSchema };
    var history: History = .{ .arena = a, .producer = producer };
    try history.hash(.{ instructions, tool });
    for (in.history) |row| try history.add(row, in.blobs);
    if (history.pending.len != 0) return error.UnclosedCalls;
    if (in.environment_notice) try history.append(.user, .{ .text = "Host: " ++ m.feedback.environment_notice });
    for (in.messages) |msg| try history.add(.{ .kind = .user, .text = msg.text, .images = msg.images }, in.blobs);
    const cache = .{ .type = "ephemeral" };
    const system = .{ .type = "text", .text = instructions, .cache_control = cache };
    const body = try stringify(a, .{
        .model = in.model,
        .stream = true,
        .max_tokens = if (in.probe) 1 else in.max_tokens orelse 16_384,
        .thinking = .{ .type = "adaptive", .display = "summarized" },
        .output_config = if (in.effort) |effort| .{ .effort = effort } else null,
        .tool_choice = if (in.probe) null else .{ .type = "auto" },
        .tools = if (in.probe) null else .{tool},
        .system = if (in.instructions.len == 0) null else .{system},
        .messages = history.messages.items,
        .cache_control = cache,
    }, .{ .emit_null_optional_fields = false });
    return .{ .body = body, .stream = .{ .arena = a, .scratch = .init(a), .producer = producer, .prefix = try history.prefix(), .probe = in.probe } };
}

fn object(obj: Object, key: Text) !Object {
    const v = obj.get(key) orelse return error.UnexpectedToken;
    return if (v == .object) v.object else error.UnexpectedToken;
}

fn string(obj: Object, key: Text) !Text {
    const v = obj.get(key) orelse return error.UnexpectedToken;
    return if (v == .string) v.string else error.UnexpectedToken;
}

fn cacheWrites(obj: Object) !?u64 {
    const total = try common.count(obj, "cache_creation_input_tokens");
    if ((obj.get("cache_creation") orelse .null) == .null) return total;
    const tiers = try object(obj, "cache_creation");
    var sum: u64 = 0;
    for (tiers.keys()) |key| {
        const tokens = try common.count(tiers, key) orelse return error.InvalidUsage;
        sum = try std.math.add(u64, sum, tokens);
    }
    if (total != null and total != sum) return error.InvalidUsage;
    return total orelse sum;
}

const Counts = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,

    fn merge(counts: *Counts, value: Value) !?common.Usage {
        if (value != .object) return error.InvalidUsage;
        const obj = value.object;
        inline for (@typeInfo(Counts).@"struct".field_names) |key| {
            const n = if (comptime eq(u8, key, "cache_creation_input_tokens")) try cacheWrites(obj) else try common.count(obj, key);
            if (n) |tokens| @field(counts, key) = @max(tokens, @field(counts, key) orelse 0);
        }
        const fresh = counts.input_tokens orelse return null;
        const reads = counts.cache_read_input_tokens;
        const writes = counts.cache_creation_input_tokens;
        const input = try std.math.add(u64, fresh, reads orelse 0);
        const report: common.Usage = .{
            .input_tokens = try std.math.add(u64, input, writes orelse 0),
            .reads = reads,
            .writes = writes,
            .output_tokens = counts.output_tokens orelse return null,
        };
        try report.validate();
        return report;
    }
};

const Fault = struct {
    code: common.FailureCode = .unknown,
    status: u16 = 0,

    fn classify(detail: Value) Fault {
        const kind = common.field(detail, "type");
        const name = if (kind == .string) kind.string else "";
        const code = common.field(detail, "code");
        if (common.contextCode(name) or (code == .string and common.contextCode(code.string))) return .{ .code = .context_length_exceeded };
        if (eq(u8, name, "rate_limit_error")) return .{ .code = .rate_limit_exceeded, .status = 429 };
        if (eq(u8, name, "api_error")) return .{ .code = .server_error, .status = 500 };
        if (eq(u8, name, "timeout_error")) return .{ .code = .server_error, .status = 504 };
        if (eq(u8, name, "overloaded_error")) return .{ .code = .overloaded, .status = 529 };
        return .{};
    }
};

pub fn httpError(a: A, body: Text) common.FailureCode {
    const parsed = std.json.parseFromSliceLeaky(struct { @"error": Value }, a, body, .{ .ignore_unknown_fields = true }) catch return .unknown;
    return Fault.classify(parsed.@"error").code;
}

const Event = enum { ping, message_start, content_block_start, content_block_delta, content_block_stop, message_delta, message_stop, @"error" };
const Stop = enum { end_turn, stop_sequence, tool_use, max_tokens, model_context_window_exceeded, refusal, pause_turn };
const Kind = enum { text, thinking, redacted_thinking, tool_use };

// Stringify has a fixed nesting stack. Leave room for the request and blob
// envelopes around fields we carry through without interpreting them.
fn checkDepth(value: Value, depth: usize) !void {
    const children = switch (value) {
        .object => |obj| obj.values(),
        .array => |arr| arr.items,
        else => return,
    };
    if (depth >= 128) return error.StreamLimit;
    for (children) |child| try checkDepth(child, depth + 1);
}

const Open = struct {
    kind: Kind,
    fields: Object,
    data: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
};

pub const Stream = struct {
    arena: A,
    scratch: std.heap.ArenaAllocator,
    producer: common.Producer,
    prefix: Text,
    probe: bool = false,
    secrets: common.Secrets = .{},
    served_model: common.ServedModel = .{},
    system_fingerprint: common.SystemFingerprint = .{},
    bytes: usize = 0,
    seen: bool = false,
    finished: bool = false,
    phase: enum { initial, blocks, tail } = .initial,
    reason: ?Stop = null,
    open: ?Open = null,
    content: std.ArrayList(Value) = .empty,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(m.Call) = .empty,
    ids: std.StringHashMapUnmanaged(void) = .empty,
    counts: Counts = .{},
    latest_usage: common.FailedUsage = null,
    invalid_usage: bool = false,

    pub fn partial(s: *const Stream) m.ModelTurn {
        if (s.reason == .refusal) return .{ .status = .incomplete };
        return .{ .status = .incomplete, .assistant_text = s.text.items, .reasoning_summary = s.reasoning.items, .tool_calls = s.calls.items };
    }

    fn usage(s: *Stream, obj: Object) void {
        const value = obj.get("usage") orelse return;
        if (value == .null) return;
        var next = s.counts;
        const report = next.merge(value) catch {
            s.invalid_usage = true;
            return;
        };
        s.counts = next;
        if (report) |valid| s.latest_usage = valid;
    }

    fn visible(s: *Stream, comptime kind: enum { text, reasoning }, bytes: Text) !common.Update {
        if (bytes.len == 0) return .none;
        s.seen = true;
        const list = &@field(s, @tagName(kind));
        const start = list.items.len;
        try list.appendSlice(s.arena, bytes);
        return .{ .notice = @unionInit(common.Notice, @tagName(kind), list.items[start..]) };
    }

    fn begin(s: *Stream, raw: Text) !common.Update {
        if (s.open != null) return error.InvalidBlock;
        if (s.content.items.len >= common.item_limit) return error.StreamLimit;
        // Only block headers survive the frame. Retain even fields we do not
        // interpret, such as caller metadata on a tool_use.
        const header = try std.json.parseFromSliceLeaky(struct { content_block: Value }, s.arena, raw, .{ .ignore_unknown_fields = true, .parse_numbers = false });
        if (header.content_block != .object) return error.InvalidBlock;
        try checkDepth(header.content_block, 0);
        const fields = header.content_block.object;
        const kind = std.meta.stringToEnum(Kind, try string(fields, "type")) orelse return error.InvalidBlock;
        s.open = .{ .fields = fields, .kind = kind };
        const b = &s.open.?;
        switch (kind) {
            .text => {
                const text = try string(fields, "text");
                try b.data.appendSlice(s.arena, text);
                return s.visible(.text, text);
            },
            .thinking => {
                const text = try string(fields, "thinking");
                try b.data.appendSlice(s.arena, text);
                if (fields.contains("signature")) try b.signature.appendSlice(s.arena, try string(fields, "signature"));
                if (text.len != 0) return s.visible(.reasoning, text);
            },
            .redacted_thinking => if ((try string(fields, "data")).len == 0) return error.InvalidBlock,
            .tool_use => {},
        }
        s.seen = true;
        return .content;
    }

    fn delta(s: *Stream, d: Object) !common.Update {
        const b = if (s.open) |*v| v else return error.InvalidBlock;
        const kind = try string(d, "type");
        const before = b.data.items.len + b.signature.items.len;
        switch (b.kind) {
            .text => {
                if (!eq(u8, kind, "text_delta")) return error.InvalidBlock;
                const text = try string(d, "text");
                try b.data.appendSlice(s.arena, text);
                return s.visible(.text, text);
            },
            .thinking => {
                if (eq(u8, kind, "signature_delta")) {
                    try b.signature.appendSlice(s.arena, try string(d, "signature"));
                } else if (eq(u8, kind, "thinking_delta") and b.signature.items.len == 0) {
                    const text = try string(d, "thinking");
                    try b.data.appendSlice(s.arena, text);
                    return s.visible(.reasoning, text);
                } else return error.InvalidBlock;
            },
            .tool_use => {
                const input = b.fields.get("input") orelse .null;
                if (!eq(u8, kind, "input_json_delta") or (input == .object and input.object.count() != 0)) return error.InvalidBlock;
                try b.data.appendSlice(s.arena, try string(d, "partial_json"));
            },
            .redacted_thinking => return error.InvalidBlock,
        }
        return if (b.data.items.len + b.signature.items.len > before) .content else .none;
    }

    fn seal(s: *Stream) !common.Update {
        const a = s.arena;
        var b = s.open orelse return error.InvalidBlock;
        var update: common.Update = .none;
        switch (b.kind) {
            .text => try b.fields.put(a, "text", .{ .string = b.data.items }),
            .thinking => {
                if (b.signature.items.len == 0) return error.MissingSignature;
                try b.fields.put(a, "thinking", .{ .string = b.data.items });
                try b.fields.put(a, "signature", .{ .string = b.signature.items });
            },
            .redacted_thinking => {},
            .tool_use => {
                const sent = b.data.items;
                const header = b.fields.get("input") orelse .null;
                const input: anyerror!Value = if (header != .object or sent.len == 0) header else std.json.parseFromSliceLeaky(Value, a, sent, .{ .parse_numbers = false });
                const call = try common.callFromValue(a, try string(b.fields, "id"), if ((b.fields.get("name") orelse .null) == .null) null else try string(b.fields, "name"), input, sent);
                // The API refuses a request whose history has another tool or an input that is no object.
                // `assistant` refuses to replay a block that is nested too deep.
                const keep = if (input) |v| v == .object and !std.meta.isError(checkDepth(v, 1)) else |_| false;
                try b.fields.put(a, "input", if (keep) try input else .{ .object = .empty });
                if (call.invalid != null) try b.fields.put(a, "name", .{ .string = call.name });
                if ((try s.ids.getOrPut(a, call.call_id)).found_existing) return error.DuplicateCall;
                try s.calls.append(a, call);
                update = .{ .notice = .{ .ready = call } };
            },
        }
        try s.content.append(a, .{ .object = b.fields });
        s.open = null;
        return update;
    }

    fn done(s: *Stream) !common.Update {
        common.markFinished(s);
        switch (s.reason orelse return error.InvalidFinish) {
            .refusal => return .{ .failed = .{ .incomplete = true, .code = .refusal, .status = 0 } },
            .end_turn, .stop_sequence => if (s.calls.items.len != 0) return error.InvalidFinish,
            .tool_use => if (s.probe or s.calls.items.len == 0) return error.InvalidFinish,
            // A one-token probe can hit the limit. Still require message_stop and valid usage.
            .max_tokens => if (!s.probe or s.calls.items.len != 0) return .{ .failed = .{
                .incomplete = true,
                .code = .unknown,
                .status = 0,
                .excerpt = .fromText("output limit reached; raise max_tokens for this model in models.json", .{}),
            } },
            .model_context_window_exceeded => return .{ .failed = .{ .incomplete = true, .code = .context_length_exceeded, .status = 0 } },
            else => return .{ .failed = .{ .incomplete = true, .code = .unknown, .status = 0 } },
        }
        // The counts are cumulative, so an unusable report also casts doubt on earlier ones.
        const report = if (s.invalid_usage) null else try s.latest_usage;
        if (s.probe) return .{ .completed = .{ .served_model = s.served_model, .system_fingerprint = s.system_fingerprint, .model = .{}, .blobs = &.{}, .usage = report } };
        const a = s.arena;
        return s.producer.complete(a, .{ .assistant_text = s.text.items, .reasoning_summary = s.reasoning.items, .tool_calls = s.calls.items }, report, s.served_model, s.system_fingerprint, Replay{
            .projection = try common.assistantDigest(a, s.text.items, s.calls.items),
            .prefix = s.prefix,
            .content = s.content.items,
        });
    }

    /// Tool previews are provisional until the matching stop reason and message_stop.
    pub fn feed(s: *Stream, frame: Frame) !common.Update {
        if (s.finished) return error.InvalidFinish;
        errdefer common.markFinished(s);
        try common.countPayload(&s.bytes, frame.data.len, common.event_limit);
        const tmp = s.scratch.allocator();
        defer _ = s.scratch.reset(.retain_capacity);
        const value = try std.json.parseFromSliceLeaky(Value, tmp, frame.data, .{});
        if (value != .object) return error.UnexpectedToken;
        const p = value.object;
        const name = try string(p, "type");
        if (frame.event) |event| if (!eq(u8, event, name)) return error.EventMismatch;
        const event = std.meta.stringToEnum(Event, name) orelse return .ignored;
        switch (event) {
            .ping => return .none,
            .@"error" => {
                const detail = p.get("error") orelse .null;
                var fault = Fault.classify(detail);
                if (fault.status == 0) {
                    const raw = (if (detail == .object) detail.object.get("code") else null) orelse (p.get("status") orelse .null);
                    if (raw == .integer and raw.integer >= 400 and raw.integer <= 599) fault.status = @intCast(raw.integer);
                }
                common.markFinished(s);
                return .{ .failed = .{
                    .code = fault.code,
                    .status = fault.status,
                    .incomplete = false,
                    .excerpt = .fromFault(detail, s.secrets),
                } };
            },
            .message_start => {
                if (s.phase != .initial) return error.InvalidStart;
                const message = try object(p, "message");
                s.served_model.observe(message.get("model") orelse .null, s.secrets);
                s.system_fingerprint.observe(message.get("system_fingerprint") orelse .null, s.secrets);
                s.usage(message);
                if ((message.get("stop_reason") orelse .null) != .null) return error.InvalidStart;
                if (message.get("content")) |blocks| if (blocks != .array or blocks.array.items.len != 0) return error.InvalidStart;
                if (message.contains("type") and !eq(u8, try string(message, "type"), "message")) return error.InvalidStart;
                if (message.contains("role") and !eq(u8, try string(message, "role"), "assistant")) return error.InvalidStart;
                s.phase = .blocks;
            },
            .content_block_start, .content_block_delta, .content_block_stop => {
                if (s.phase != .blocks or try common.count(p, "index") != s.content.items.len) return error.InvalidBlock;
                switch (event) {
                    .content_block_start => return s.begin(frame.data),
                    .content_block_delta => return s.delta(try object(p, "delta")),
                    .content_block_stop => return s.seal(),
                    else => unreachable,
                }
            },
            .message_delta => {
                if (s.phase == .initial or s.open != null) return error.InvalidFinish;
                s.phase = .tail;
                s.usage(p);
                const d = try object(p, "delta");
                if ((d.get("stop_reason") orelse .null) != .null) {
                    const reason = std.meta.stringToEnum(Stop, try string(d, "stop_reason")) orelse return error.InvalidFinish;
                    if (s.reason != null and s.reason != reason) return error.InvalidFinish;
                    s.reason = reason;
                }
            },
            .message_stop => return s.done(),
        }
        return .none;
    }
};
