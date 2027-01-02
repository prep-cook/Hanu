//! Chat Completions JSON and SSE semantics. All returned slices belong to the attempt arena.
const std = @import("std");
const m = @import("hanu_model");
const common = @import("common.zig");
const Frame = @import("wire_sse.zig").Frame;
const A = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const eq = std.mem.eql;
const stringify = std.json.Stringify.valueAlloc;

pub const Request = struct { body: []const u8, stream: Stream };

const ToolCall = struct {
    id: []const u8,
    type: []const u8 = "function",
    function: struct { name: []const u8 = "bash", arguments: []const u8 },
};

const Content = union(enum) {
    null,
    string: []const u8,
    pictured: struct { text: []const u8, images: []const common.Picture },

    pub fn jsonStringify(content: Content, j: *std.json.Stringify) !void {
        switch (content) {
            .null => try j.write(null),
            .string => |text| try j.write(text),
            .pictured => |p| {
                try j.beginArray();
                if (p.text.len != 0) try j.write(.{ .type = "text", .text = p.text });
                for (p.images) |image| try j.write(.{ .type = "image_url", .image_url = .{ .url = image } });
                try j.endArray();
            },
        }
    }
};

const Message = struct {
    role: []const u8,
    content: Content,
    reasoning_content: ?[]const u8 = null,
    tool_calls: ?[]const ToolCall = null,
    tool_call_id: ?[]const u8 = null,

    fn text(a: A, role: []const u8, bytes: []const u8) !Message {
        return .{ .role = role, .content = .{ .string = try m.sanitizeUtf8(a, bytes) } };
    }

    fn user(a: A, bytes: []const u8, images: []const m.Image, blobs: []const m.context.ResolvedBlob) !Message {
        if (images.len == 0) return text(a, "user", bytes);
        return .{ .role = "user", .content = .{ .pictured = .{ .text = try m.sanitizeUtf8(a, bytes), .images = try common.Picture.resolve(a, images, blobs) } } };
    }
};

// The projection normalizes null to empty text and parses arguments into CommandSpec.
// Restore their original spelling only on the assistant that produced this blob.
const Replay = struct {
    profile: common.Profile,
    projection: []const u8,
    previous: ?[]const u8 = null,
    null_content: bool,
    reasoning_content: ?[]const u8 = null,
    arguments: []const []const u8,
};

fn assistant(s: *Stream, row: m.context.Row, blobs: []const m.context.ResolvedBlob) !Message {
    const a = s.arena;
    const calls = row.tool_calls orelse &.{};
    const projection = try common.assistantDigest(a, row.text orelse "", calls);
    var replay: ?Replay = null;
    for (row.refs()) |ref| {
        const r = try s.producer.replay(Replay, a, ref, blobs) orelse continue;
        // An edit or reordering invalidates private replay, not the public row.
        if (r.profile != s.profile or !eq(u8, r.projection, projection) or !eq(u8, r.previous orelse "", s.previous orelse "")) continue;
        if (r.arguments.len != calls.len) return error.PrivateHistoryMismatch;
        replay = r;
    }
    s.previous = if (row.refs().len == 1) row.refs()[0] else projection;
    var msg = try Message.text(a, "assistant", row.text orelse "");
    if (replay) |r| {
        msg.reasoning_content = r.reasoning_content;
        if (r.null_content and (calls.len > 0 or s.profile == .kimi)) msg.content = .null;
    } else if (calls.len > 0 and row.text == null) msg.content = .null;
    if (calls.len > 0) {
        const out = try a.alloc(ToolCall, calls.len);
        for (out, calls, 0..) |*dst, call, i| {
            const args = if (replay) |r| r.arguments[i] else try stringify(a, call.args, .{ .emit_null_optional_fields = false });
            dst.* = .{ .id = call.call_id, .function = .{ .arguments = args } };
        }
        msg.tool_calls = out;
    }
    return msg;
}

/// Encode a closed projection followed by pending user messages. The stream inherits
/// the same producer and preceding assistant as the request it will complete.
pub fn encode(a: A, profile: common.Profile, endpoint: []const u8, in: common.Input) !Request {
    try in.rejectBackground();
    var stream: Stream = .{
        .arena = a,
        .scratch = .init(a),
        .producer = try common.Producer.init(a, "chat_completions", endpoint, in.model),
        .profile = profile,
    };
    var messages: std.ArrayList(Message) = .empty;
    if (in.instructions.len != 0) try messages.append(a, try Message.text(a, "system", in.instructions));
    for (in.history) |row| try messages.append(a, switch (row.kind) {
        .background_result => return error.BackgroundReplayUnsupported,
        .user => blk: {
            if (row.environment_notice orelse false) try messages.append(a, try Message.text(a, "system", m.feedback.environment_notice));
            break :blk try Message.user(a, row.text orelse return error.InvalidRow, row.images orelse &.{}, in.blobs);
        },
        .note => .{ .role = "assistant", .content = .{ .string = try common.noteText(a, row) } },
        .assistant => try assistant(&stream, row, in.blobs),
        .tool_output => blk: {
            var msg = try Message.text(a, "tool", row.output orelse return error.InvalidRow);
            msg.tool_call_id = row.call_id orelse return error.InvalidRow;
            break :blk msg;
        },
    });
    if (in.environment_notice) try messages.append(a, try Message.text(a, "system", m.feedback.environment_notice));
    for (in.messages) |msg| try messages.append(a, try Message.user(a, msg.text, msg.images, in.blobs));
    const tool = .{ .type = "function", .function = .{ .name = "bash", .description = common.bash_description, .parameters = common.ArgSchema } };
    const body = try stringify(a, .{
        .model = in.model,
        .stream = true,
        .messages = messages.items,
        .tools = .{tool},
        .reasoning_effort = in.effort orelse "high",
        .max_tokens = if (profile == .kimi) @as(?u32, 16_384) else null,
        .thinking = if (profile == .kimi) null else .{ .type = "enabled", .clear_thinking = if (profile == .glm) @as(?bool, false) else null },
        .tool_stream = if (profile == .glm) @as(?bool, true) else null,
        .stream_options = if (profile == .glm) null else .{ .include_usage = true },
    }, .{ .emit_null_optional_fields = false });
    return .{ .body = body, .stream = stream };
}

fn object(obj: Object, key: []const u8) !Object {
    return switch (obj.get(key) orelse return .empty) {
        .null => .empty,
        .object => |v| v,
        else => error.UnexpectedToken,
    };
}

fn array(obj: Object, key: []const u8) ![]const Value {
    return switch (obj.get(key) orelse return &.{}) {
        .null => &.{},
        .array => |v| v.items,
        else => error.UnexpectedToken,
    };
}

fn string(obj: Object, key: []const u8) !?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .null => null,
        .string => |v| v,
        else => error.UnexpectedToken,
    };
}

fn usage(profile: common.Profile, value: Value) !common.Usage {
    if (value != .object) return error.InvalidUsage;
    const obj = value.object;
    const input = try common.count(obj, "prompt_tokens") orelse return error.InvalidUsage;
    const output = try common.count(obj, "completion_tokens") orelse return error.InvalidUsage;
    const details: Object = if (obj.get("prompt_tokens_details")) |v| switch (v) {
        .object => |d| d,
        .null => if (profile == .kimi) return error.InvalidUsage else .empty,
        else => return error.InvalidUsage,
    } else .empty;
    var cached = try common.count(details, "cached_tokens");
    for ([_][]const u8{ "cached_tokens", "prompt_cache_hit_tokens" }) |key| {
        const n = try common.count(obj, key) orelse continue;
        if (cached != null and cached.? != n) return error.InvalidUsage;
        cached = n;
    }
    if (try common.count(obj, "prompt_cache_miss_tokens")) |miss| {
        if (miss > input or input - miss != (cached orelse 0)) return error.InvalidUsage;
    }
    const report: common.Usage = .{
        .input_tokens = input,
        .output_tokens = output,
        .total_tokens = try common.count(obj, "total_tokens"),
        .reads = cached,
        // Moonshot reports writes only for models that bill them.
        .writes = if (profile == .kimi) try common.tokenCount(details.get("cache_write_tokens") orelse .{ .integer = 0 }) else 0,
    };
    try report.validate();
    return report;
}

const Fault = struct {
    type: ?[]const u8 = null,
    code: ?Value = null,
    status: ?u16 = null,

    fn fromValue(v: Value) Fault {
        if (v != .object) return .{};
        const obj = v.object;
        const code = obj.get("code");
        const status: ?u16 = st: {
            if (obj.get("status")) |v_st| if (v_st == .integer and v_st.integer >= 100 and v_st.integer <= 599) break :st @intCast(v_st.integer);
            if (code) |c| if (c == .integer and c.integer >= 400 and c.integer <= 599) break :st @intCast(c.integer);
            break :st null;
        };
        return .{
            .type = if (obj.get("type")) |t| (if (t == .string) t.string else null) else null,
            .code = code,
            .status = status,
        };
    }

    fn classify(f: Fault) common.FailureCode {
        const code = if (f.code) |v| switch (v) {
            .string => |name| name,
            .integer => |n| switch (n) {
                429, 1302 => return .rate_limit_exceeded,
                529, 1305 => return .overloaded,
                408, 500, 502, 503, 504 => return .server_error,
                else => "",
            },
            else => "",
        } else "";
        for ([_][]const u8{ code, f.type orelse "" }) |name| {
            if (common.contextCode(name)) return .context_length_exceeded;
            if (eq(u8, name, "rate_limit_exceeded") or eq(u8, name, "rate_limit_reached_error") or eq(u8, name, "1302")) return .rate_limit_exceeded;
            if (eq(u8, name, "engine_overloaded_error") or eq(u8, name, "1305")) return .overloaded;
            if (eq(u8, name, "server_error")) return .server_error;
        }
        return .unknown;
    }
};

pub fn httpError(a: A, body: []const u8) common.FailureCode {
    const parsed = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return .unknown;
    return Fault.fromValue(common.field(parsed, "error")).classify();
}

fn choiceZero(packet: Object) !?Object {
    const choices = try array(packet, "choices");
    if (choices.len == 0) return null;
    if (choices.len != 1 or choices[0] != .object) return error.InvalidChoice;
    const choice = choices[0].object;
    if (try common.count(choice, "index") != 0) return error.InvalidChoice;
    return choice;
}

fn refused(obj: Object) !bool {
    const value = try string(obj, "refusal") orelse return false;
    return value.len > 0;
}

fn toolIdentity(obj: Object, key: []const u8) !?[]const u8 {
    const value = try string(obj, key) orelse return null;
    return if (value.len == 0) null else value;
}

const Slot = struct {
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    args: std.ArrayList(u8) = .empty,
    /// The provider sent arguments that are not a string.
    not_text: bool = false,
    /// False for a slot that only fills a gap in the numbering.
    sent: bool = false,
};

// A peer can split a code point between two JSON string deltas. On those frames
// only, carry raw high bytes through the UTF-8 validating scanner as private-use
// characters. Reserve this range against collisions with escaped input.
fn shield(a: A, raw: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var escaped = false;
    for (raw, 0..) |b, i| {
        if (escaped and (std.mem.startsWith(u8, raw[i..], "ue0") or std.mem.startsWith(u8, raw[i..], "uE0"))) return error.InvalidUtf8;
        escaped = b == '\\' and !escaped;
        if (b < 128) {
            try buf.append(a, b);
        } else {
            var dst: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(0xe000 + @as(u21, b), &dst);
            try buf.appendSlice(a, dst[0..n]);
        }
    }
    return buf.items;
}

fn append(a: A, buf: *std.ArrayList(u8), bytes: []const u8, shielded: bool) !void {
    if (!shielded) return buf.appendSlice(a, bytes);
    var it = (try std.unicode.Utf8View.init(bytes)).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = try std.unicode.utf8Decode(slice);
        if (cp >= 0xe080 and cp <= 0xe0ff) {
            try buf.append(a, @truncate(cp));
        } else try buf.appendSlice(a, slice);
    }
}

fn stable(a: A, dst: *?[]const u8, field: ?[]const u8, shielded: bool) !void {
    const v = field orelse return;
    var bytes: std.ArrayList(u8) = .empty;
    if (shielded) try append(a, &bytes, v, true);
    const value = if (shielded) bytes.items else v;
    if (dst.*) |prior| {
        if (!eq(u8, prior, value)) return error.ItemMismatch;
    } else {
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidCall;
        dst.* = try a.dupe(u8, value);
    }
}

const Finish = enum { stop, tool_calls, length, model_context_window_exceeded, aborted, network_error, insufficient_system_resource, content_filter, sensitive };

pub const Stream = struct {
    arena: A,
    secrets: common.Secrets = .{},
    served_model: common.ServedModel = .{},
    system_fingerprint: common.SystemFingerprint = .{},
    scratch: std.heap.ArenaAllocator,
    producer: common.Producer,
    profile: common.Profile,
    previous: ?[]const u8 = null,
    bytes: usize = 0,
    seen: bool = false,
    finished: bool = false,
    id: ?[]const u8 = null,
    latest_usage: common.FailedUsage = null,
    invalid_usage: bool = false,
    finish: ?Finish = null,
    refused: bool = false,
    text: std.ArrayList(u8) = .empty,
    visible: usize = 0,
    has_text: bool = false,
    reasoning: std.ArrayList(u8) = .empty,
    has_reasoning: bool = false,
    slots: std.ArrayList(Slot) = .empty,
    ready: []const m.Call = &.{},
    previewed: usize = 0,

    /// One finish can seal several calls. Drain their previews after feeding the frame.
    pub fn nextReady(s: *Stream) ?common.Notice {
        if (s.previewed >= s.ready.len) return null;
        defer s.previewed += 1;
        return .{ .ready = s.ready[s.previewed] };
    }

    pub fn partial(s: *const Stream) m.ModelTurn {
        return .{ .assistant_text = s.text.items[0..s.visible], .tool_calls = s.ready, .status = .incomplete };
    }

    fn tool(s: *Stream, item: Value, shielded: bool) !void {
        if (item != .object) return error.InvalidCall;
        const d = item.object;
        const index = try common.count(d, "index") orelse return error.MissingIndex;
        if (index >= common.item_limit) return error.StreamLimit;
        if (try string(d, "type")) |kind| if (!eq(u8, kind, "function")) return error.InvalidCall;
        while (s.slots.items.len <= index) try s.slots.append(s.arena, .{});
        const slot = &s.slots.items[@intCast(index)];
        slot.sent = true;
        try stable(s.arena, &slot.id, try toolIdentity(d, "id"), shielded);
        const f = try object(d, "function");
        try stable(s.arena, &slot.name, try toolIdentity(f, "name"), shielded);
        switch (f.get("arguments") orelse .null) {
            .null => {},
            .string => |args| try append(s.arena, &slot.args, args, shielded),
            else => slot.not_text = true,
        }
    }

    fn seal(s: *Stream) !void {
        if (s.slots.items.len == 0) return error.InvalidFinish;
        const calls = try s.arena.alloc(m.Call, s.slots.items.len);
        var ids = std.StringHashMap(void).init(s.arena);
        for (s.slots.items, calls) |slot, *call| {
            if (!slot.sent) return error.ToolCallIndexGap;
            if (slot.id == null and slot.name == null and slot.args.items.len == 0) return error.EmptyToolCall;
            call.* = if (slot.not_text)
                try common.callFromValue(s.arena, slot.id, slot.name, error.ArgumentsNotString, "")
            else
                try common.asCall(s.arena, slot.id, slot.name, slot.args.items);
            if ((try ids.getOrPut(call.call_id)).found_existing) return error.DuplicateCall;
        }
        s.ready = calls;
    }

    fn done(s: *Stream) !common.Update {
        common.markFinished(s);
        if (s.refused) return .{ .failed = .{ .incomplete = true, .code = .unknown, .status = 0 } };
        switch (s.finish orelse return error.InvalidFinish) {
            .stop, .tool_calls => {},
            .model_context_window_exceeded => return .{ .failed = .{ .incomplete = true, .code = .context_length_exceeded, .status = 0 } },
            .network_error => return .{ .failed = .{ .incomplete = false, .code = .server_error, .status = 0 } },
            .insufficient_system_resource => return .{ .failed = .{ .incomplete = false, .code = .overloaded, .status = 0 } },
            .length => return .{ .failed = .{ .incomplete = true, .code = .unknown, .status = 0, .excerpt = .fromText("output limit reached", .{}) } },
            else => return .{ .failed = .{ .incomplete = true, .code = .unknown, .status = 0 } },
        }
        const u = s.latest_usage catch null;
        if (s.visible != s.text.items.len or !std.unicode.utf8ValidateSlice(s.reasoning.items)) return error.InvalidUtf8;
        const a = s.arena;
        const args = try a.alloc([]const u8, s.slots.items.len);
        // A provider can refuse a request that replays broken arguments.
        for (args, s.slots.items, s.ready) |*arg, slot, call| arg.* = if (call.invalid == null) slot.args.items else try stringify(a, call.args, .{ .emit_null_optional_fields = false });
        return s.producer.complete(a, .{ .assistant_text = s.text.items, .tool_calls = s.ready }, u, s.served_model, s.system_fingerprint, Replay{
            .profile = s.profile,
            .previous = s.previous,
            .projection = try common.assistantDigest(a, s.text.items, s.ready),
            .null_content = !s.has_text,
            .reasoning_content = if (s.has_reasoning) s.reasoning.items else null,
            .arguments = args,
        });
    }

    /// Only [DONE] authorizes completion. Calls sealed on a prior frame are previews.
    pub fn feed(s: *Stream, frame: Frame) !common.Update {
        if (s.finished) return error.InvalidFinish;
        errdefer common.markFinished(s);
        try common.countPayload(&s.bytes, frame.data.len, common.event_limit);
        if (eq(u8, frame.data, "[DONE]")) return s.done();
        // Temporary JSON trees must not accumulate over thousands of tiny deltas.
        const tmp = s.scratch.allocator();
        defer _ = s.scratch.reset(.retain_capacity);
        const shielded = !std.unicode.utf8ValidateSlice(frame.data);
        const raw = if (shielded) try shield(tmp, frame.data) else frame.data;
        const packet = try std.json.parseFromSliceLeaky(Value, tmp, raw, .{});
        if (packet != .object) return error.UnexpectedToken;
        const p = packet.object;
        if (!shielded) {
            s.served_model.observe(p.get("model") orelse .null, s.secrets);
            s.system_fingerprint.observe(p.get("system_fingerprint") orelse .null, s.secrets);
        }
        const problem = p.get("error") orelse .null;
        if (problem == .null) try stable(s.arena, &s.id, try string(p, "id"), shielded);
        // A malformed choice must not mask a remote failure or its root usage.
        const choice = choiceZero(p) catch |err| if (problem != .null) null else return err;
        var report = p.get("usage") orelse .null;
        if (report == .null and choice != null) report = choice.?.get("usage") orelse .null;
        if (report != .null) {
            s.latest_usage = usage(s.profile, report) catch unusable: {
                // Counts are cumulative, so an earlier report would be too low.
                s.invalid_usage = true;
                break :unusable null;
            };
        }
        if (problem != .null) {
            const fault = Fault.fromValue(problem);
            const status = (common.count(p, "status") catch null) orelse 0;
            common.markFinished(s);
            return .{ .failed = .{
                .incomplete = s.refused,
                .code = fault.classify(),
                .status = fault.status orelse std.math.cast(u16, status) orelse 0,
                .excerpt = .fromFault(problem, s.secrets),
            } };
        }
        if (choice == null) return if (report != .null) .none else .ignored;
        if (s.id == null) return error.InvalidChoice;
        return s.apply(choice.?, shielded, report != .null);
    }

    fn apply(s: *Stream, choice: Object, shielded: bool, reported: bool) !common.Update {
        const d = try object(choice, "delta");
        const message = try object(choice, "message");
        const finish_name = try string(choice, "finish_reason");
        const finish = if (finish_name) |reason| std.meta.stringToEnum(Finish, reason) else null;
        if (try refused(d) or try refused(message) or finish == .content_filter or finish == .sensitive) {
            s.refused = true;
            s.seen = true;
            s.visible = 0;
            s.ready = &.{};
        }
        if (s.refused) return .none;
        if (finish_name != null and finish == null) return error.InvalidFinish;
        if (s.finish != null) {
            if (reported and finish == null and d.count() == 0 and message.count() == 0) return .none;
            return error.InvalidFinish;
        }
        if ((d.get("function_call") orelse .null) != .null or (message.get("function_call") orelse .null) != .null) return error.InvalidCall;
        const content = try string(d, "content");
        const reasoning = try string(d, "reasoning_content");
        const tools = try array(d, "tool_calls");
        if (content == null and reasoning == null and tools.len == 0 and finish == null and !reported) return .ignored;
        const start = s.visible;
        if (content) |text| {
            s.has_text = true;
            try append(s.arena, &s.text, text, shielded);
            while (s.visible < s.text.items.len) {
                const n = try std.unicode.utf8ByteSequenceLength(s.text.items[s.visible]);
                if (s.visible + n > s.text.items.len) break;
                _ = try std.unicode.utf8Decode(s.text.items[s.visible..][0..n]);
                s.visible += n;
            }
        }
        if (reasoning) |text| {
            s.has_reasoning = true;
            try append(s.arena, &s.reasoning, text, shielded);
        }
        s.seen = s.seen or s.text.items.len != 0 or s.reasoning.items.len != 0 or tools.len != 0;
        for (tools) |delta| try s.tool(delta, shielded);
        if (finish) |reason| {
            s.finish = reason;
            switch (reason) {
                .stop => if (s.slots.items.len != 0) return error.InvalidFinish,
                .tool_calls => try s.seal(),
                else => {},
            }
        }
        // A queued preview may outlive the next resize of the text buffer.
        if (s.visible != start) return .{ .notice = .{ .text = try s.arena.dupe(u8, s.text.items[start..s.visible]) } };
        if (tools.len != 0 or (reasoning != null and reasoning.?.len != 0) or (content != null and content.?.len != 0)) return .content;
        return .none;
    }
};
