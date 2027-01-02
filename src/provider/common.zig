//! Shared request projection, Bash contract and per-attempt results for API codecs.
const std = @import("std");
const m = @import("hanu_model");
const A = std.mem.Allocator;
const Blob = m.context.ResolvedBlob;
const eq = std.mem.eql;

pub const Profile = enum { deepseek, glm, kimi };

pub fn field(v: std.json.Value, key: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

pub fn tokenCount(value: std.json.Value) !u64 {
    return switch (value) {
        .integer => |n| std.math.cast(u64, n) orelse error.InvalidUsage,
        .number_string => |n| std.fmt.parseInt(u64, n, 10) catch error.InvalidUsage,
        else => error.InvalidUsage,
    };
}

pub fn count(obj: std.json.ObjectMap, key: []const u8) !?u64 {
    const value = obj.get(key) orelse return null;
    return if (value == .null) null else try tokenCount(value);
}

pub const Usage = struct {
    input_tokens: u64,
    output_tokens: u64,
    total_tokens: ?u64 = null,
    reads: ?u64 = null,
    /// Included in input. Null means a billed count was not reported.
    writes: ?u64 = 0,
    reasoning_tokens: u64 = 0,

    pub fn validate(u: Usage) !void {
        const total = try std.math.add(u64, u.input_tokens, u.output_tokens);
        const reads = u.reads orelse 0;
        if (reads > u.input_tokens or (u.writes orelse 0) > u.input_tokens - reads) return error.InvalidUsage;
        if (u.reasoning_tokens > u.output_tokens) return error.InvalidUsage;
        if (u.total_tokens) |n| if (n != total) return error.InvalidUsage;
    }

    pub fn snapshot(u: Usage) m.MeterSnapshot {
        return .{ .input = u.input_tokens, .cached = u.reads orelse 0, .output = u.output_tokens, .context = u.input_tokens };
    }
};

/// A user message not yet in the history.
pub const Message = struct { text: []const u8, images: []const m.Image = &.{} };

pub const Input = struct {
    probe: bool = false,
    max_tokens: ?u32 = null,
    producer: ?Producer = null,
    running: ?usize = null,
    memory: m.task.Memory = .{},
    starts: []const m.task.Start = &.{},
    live: []const m.task.LiveNotice = &.{},
    background: []const m.BackgroundResult = &.{},
    history: []const m.context.Row = &.{},
    blobs: []const m.context.ResolvedBlob = &.{},
    messages: []const Message = &.{},
    environment_notice: bool = false,
    instructions: []const u8 = "",
    model: []const u8,
    cache_key: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    store: bool = false,

    pub fn rejectBackground(in: Input) !void {
        if (in.running != null or in.live.len != 0 or in.starts.len != 0 or in.background.len != 0) return error.BackgroundReplayUnsupported;
    }
};

/// An image of a request. Its base64 goes straight into the body.
pub const Picture = struct {
    type: m.Image.Type,
    data: []const u8,

    /// Refuse an image whose stored bytes are absent or differ from its descriptor.
    pub fn resolve(a: A, images: []const m.Image, blobs: []const Blob) ![]const Picture {
        const pictures = try a.alloc(Picture, images.len);
        for (images, pictures) |image, *picture| {
            const hash = m.BlobHash.parse(image.blob) catch return error.ImageUnavailable;
            picture.* = for (blobs) |blob| {
                if (blob.hash.eql(hash) and blob.bytes.len == image.bytes and m.Image.typeOf(blob.bytes) == image.type) break .{ .type = image.type, .data = blob.bytes };
            } else return error.ImageUnavailable;
        }
        return pictures;
    }

    /// A data URL.
    pub fn jsonStringify(image: Picture, j: *std.json.Stringify) !void {
        try j.beginWriteRaw();
        try j.writer.print("\"data:image/{t};base64,", .{image.type});
        try image.base64(j.writer);
        try j.writer.writeByte('"');
        j.endWriteRaw();
    }

    pub fn base64(image: Picture, w: *std.Io.Writer) !void {
        std.base64.standard.Encoder.encodeWriter(w, image.data) catch return error.WriteFailed;
    }
};

pub const FailureCode = enum {
    unknown,
    refusal,
    context_length_exceeded,
    rate_limit_exceeded,
    server_error,
    overloaded,
    auth_unavailable,
    websocket_connection_limit_reached,
    previous_response_not_found,
};

pub fn contextCode(name: []const u8) bool {
    return eq(u8, name, "context_length_exceeded") or eq(u8, name, "model_context_window_exceeded") or eq(u8, name, "context_window_exceeded");
}

/// Borrowed only for the lifetime of a request. Never copy these into Failure.
pub const Secrets = struct {
    key: []const u8 = "",
    headers: []const std.http.Header = &.{},

    /// A peer drops spaces around a header value, so it reflects the value without them.
    fn sentValue(h: std.http.Header) []const u8 {
        return std.mem.trim(u8, h.value, " \t");
    }

    pub fn prefix(secrets: Secrets, text: []const u8) usize {
        // A short header can be a prefix of another value or of the key.
        var len: usize = if (std.mem.startsWith(u8, text, secrets.key)) secrets.key.len else 0;
        for (secrets.headers) |h| {
            const value = sentValue(h);
            if (value.len > len and std.mem.startsWith(u8, text, value)) len = value.len;
        }
        return len;
    }

    pub fn reflected(secrets: Secrets, text: []const u8) bool {
        if (secrets.key.len != 0 and std.mem.find(u8, text, secrets.key) != null) return true;
        for (secrets.headers) |h| {
            const value = sentValue(h);
            if (value.len != 0 and std.mem.find(u8, text, value) != null) return true;
        }
        return false;
    }
};

/// Own the escaped bytes: neither the HTTP arena nor the stream scratch buffer survives a failure.
pub const Excerpt = struct {
    pub const limit = 200;
    bytes: [limit]u8 = @splat(0),
    len: u8 = 0,

    /// A cut body counts only as whole JSON: raw text could end inside a secret.
    pub fn fromBody(a: A, body: []const u8, complete: bool, secrets: Secrets) Excerpt {
        // Keep diagnostics independent of the API-specific retry code parser.
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .parse_numbers = false, .duplicate_field_behavior = .use_first }) catch {
            return if (!complete) .{} else fromText(htmlTitle(body) orelse body[0 .. std.mem.findAny(u8, body, "\r\n") orelse body.len], secrets);
        };
        const fault = field(root, "error");
        // A bare error string comes last: some servers put only the status name there.
        for ([_]std.json.Value{ if (fault == .object) fault else .null, field(root, "message"), field(root, "detail"), fault }) |value| {
            const excerpt = fromFault(value, secrets);
            if (excerpt.len != 0) return excerpt;
        }
        return .{};
    }

    fn htmlTitle(body: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t\r\n"), "<")) return null;
        const tag = body[std.ascii.findIgnoreCase(body, "<title") orelse return null ..];
        const text = tag[(std.mem.findScalar(u8, tag, '>') orelse return null) + 1 ..];
        const title = std.mem.trim(u8, text[0 .. std.ascii.findIgnoreCase(text, "</title") orelse return null], " \t\r\n");
        return if (title.len == 0) null else title;
    }

    /// Stream faults can be a bare string or an object with a string message.
    pub fn fromFault(fault: std.json.Value, secrets: Secrets) Excerpt {
        const message = if (fault == .string) fault else field(fault, "message");
        return if (message == .string) fromText(message.string, secrets) else .{};
    }

    fn append(result: *Excerpt, part: []const u8) bool {
        if (result.len + part.len > limit) return false;
        @memcpy(result.bytes[result.len..][0..part.len], part);
        result.len += @intCast(part.len);
        return true;
    }

    pub fn fromText(text: []const u8, secrets: Secrets) Excerpt {
        var result: Excerpt = .{};
        var rest = text;
        while (rest.len != 0) {
            // Match against the full input even when the key crosses the excerpt limit.
            const hidden = secrets.prefix(rest);
            if (hidden != 0) {
                if (!result.append("[redacted]")) break;
                rest = rest[hidden..];
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch break;
            if (n > rest.len) break;
            const cp = std.unicode.utf8Decode(rest[0..n]) catch break;
            var escape: [10]u8 = undefined;
            const part: []const u8 = switch (cp) {
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0...8, 11, 12, 14...31, 127...159 => std.fmt.bufPrint(&escape, "\\x{x:0>2}", .{cp}) catch unreachable,
                0x2028...0x202e, 0x2066...0x2069 => std.fmt.bufPrint(&escape, "\\u{x:0>4}", .{cp}) catch unreachable,
                else => rest[0..n],
            };
            if (!result.append(part)) break;
            rest = rest[n..];
        }
        return result;
    }
};

const model_id_limit = m.model_id_limit;

pub fn validModelId(id: []const u8, source: enum { catalog, served }) bool {
    if (id.len == 0 or id.len > model_id_limit or eq(u8, id, ".") or eq(u8, id, "..")) return false;
    var it = (std.unicode.Utf8View.init(id) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (m.isControlOrLineBreak(cp) or m.isSpaceSeparator(cp)) return false;
        if (source == .served) switch (cp) {
            0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => return false,
            else => {},
        };
    }
    return true;
}

/// Display metadata only. Neither frame scratch nor the attempt arena survives a tool continuation.
pub const ServedModel = struct {
    bytes: [model_id_limit]u8 = undefined,
    len: usize = 0,

    pub fn observe(self: *ServedModel, value: std.json.Value, secrets: Secrets) void {
        if (value != .string or !validModelId(value.string, .served) or secrets.reflected(value.string)) return;
        self.len = value.string.len;
        @memcpy(self.bytes[0..self.len], value.string);
    }

    pub fn name(self: *const ServedModel) ?[]const u8 {
        return if (self.len == 0) null else self.bytes[0..self.len];
    }
};

pub const fingerprint_limit = 128;

pub fn validSystemFingerprint(s: []const u8) bool {
    if (s.len == 0 or s.len > fingerprint_limit) return false;
    for (s) |b| if (b < 0x20 or b > 0x7e) return false;
    return !m.isBlank(s);
}

/// Provider-reported backend fingerprint. Neither frame scratch nor the attempt arena survives a tool continuation.
pub const SystemFingerprint = struct {
    bytes: [fingerprint_limit]u8 = undefined,
    len: u8 = 0,

    pub fn observe(self: *SystemFingerprint, value: std.json.Value, secrets: Secrets) void {
        if (value != .string or !validSystemFingerprint(value.string) or secrets.reflected(value.string)) return;
        self.len = @intCast(value.string.len);
        @memcpy(self.bytes[0..self.len], value.string);
    }

    pub fn name(self: *const SystemFingerprint) ?[]const u8 {
        return if (self.len == 0) null else self.bytes[0..self.len];
    }
};

pub const Complete = struct {
    served_model: ServedModel = .{},
    system_fingerprint: SystemFingerprint = .{},
    model: m.ModelTurn,
    blobs: []const m.context.ResolvedBlob,
    /// Null means no valid report, not a report of zero tokens.
    usage: ?Usage,
    /// The response held a picture, which was left out.
    picture: bool = false,

    pub fn init(a: A, model: m.ModelTurn, blobs: []const Blob, usage: ?Usage, served_model: ServedModel, system_fingerprint: SystemFingerprint) !Complete {
        const hashes = try a.alloc(m.BlobHash, blobs.len);
        for (hashes, blobs) |*h, b| h.* = b.hash;
        var turn = model;
        turn.opaque_blobs = hashes;
        if (usage) |u| turn.usage = u.snapshot();
        return .{ .served_model = served_model, .system_fingerprint = system_fingerprint, .model = turn, .blobs = blobs, .usage = usage };
    }
};
pub const Notice = union(enum) { text: []const u8, reasoning: []const u8, ready: m.Call };
// Invalid usage affects accounting, not the provider's failure or retry decision.
pub const FailedUsage = error{InvalidUsage}!?Usage;

pub const Update = union(enum) {
    ignored,
    none, // Liveness only, including usage and Messages pings.
    content, // Private reasoning or tool data without a public preview.
    notice: Notice,
    completed: Complete,
    failed: struct { code: FailureCode, status: u16, incomplete: bool, retry_after: ?[]const u8 = null, excerpt: Excerpt = .{} },
};

// Only a terminal event can make an interim usage report final.
pub fn markFinished(stream: anytype) void {
    stream.finished = true;
    if (stream.invalid_usage and (stream.latest_usage catch null) == null) stream.latest_usage = error.InvalidUsage;
}

pub const item_limit = 1024;
/// The most bytes of one SSE line or event.
pub const event_limit = 1024 * 1024;
/// A Responses event can carry a whole picture.
pub const responses_event_limit = 8 * 1024 * 1024;

pub fn countPayload(bytes: *usize, len: usize, limit: usize) !void {
    if (len > limit or bytes.* + len > 16 * 1024 * 1024) return error.StreamLimit;
    bytes.* += len;
}

pub const bash_description = "Run a shell command and return its bounded output.";

pub const ArgSchema = .{
    .type = "object",
    .properties = .{
        .command = .{ .type = "string" },
        .timeout_s = .{
            .type = "integer",
            .minimum = 1,
            .maximum = 86400,
        },
        .cwd = .{ .type = "string" },
        .description = .{
            .type = "string",
            .description = "Clear, concise description of what this command does in active voice, 5–10 words (for example: 'List files in the current directory', 'Run the test suite').",
        },
    },
    .required = .{"command"},
    .additionalProperties = false,
};

pub fn noteText(a: A, row: m.context.Row) ![]const u8 {
    return a.print("[context note]\n{s}", .{try m.sanitizeUtf8(a, row.text orelse return error.InvalidRow)});
}

pub fn rows(a: A, bytes: []const u8, tail: ?usize) ![]const m.context.Row {
    var out: std.ArrayList(m.context.Row) = .empty;
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (out.items.len < (tail orelse std.math.maxInt(usize))) {
        const line = lines.next() orelse break;
        if (line.len != 0) {
            const row = try std.json.parseFromSliceLeaky(m.context.Row, a, line, .{});
            try row.checkSpelling(line);
            try out.append(a, row);
        }
    }
    if (tail) |n| if (n != out.items.len) return error.InvalidContinuation;
    std.mem.reverse(m.context.Row, out.items);
    return out.items;
}

fn cleanDescription(a: A, text: []const u8) !?[]const u8 {
    var buf: [160]u8 = undefined;
    var len: usize = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const cp = try std.unicode.utf8Decode(bytes);
        const part = if (m.isControlOrLineBreak(cp) or m.isSpaceSeparator(cp)) " " else bytes;
        if (part[0] == ' ' and (len == 0 or buf[len - 1] == ' ')) continue;
        if (len + part.len > buf.len) break;
        @memcpy(buf[len..][0..part.len], part);
        len += part.len;
    }
    const clean = std.mem.trimEnd(u8, buf[0..len], " ");
    return if (clean.len == 0) null else try a.dupe(u8, clean);
}

pub fn asCall(a: A, call_id: ?[]const u8, name: ?[]const u8, args: []const u8) !m.Call {
    // A typed optional byte slice would also accept explicit null and JSON arrays.
    return callFromValue(a, call_id, name, std.json.parseFromSliceLeaky(std.json.Value, a, args, .{ .parse_numbers = false }), args);
}

/// A call that cannot run keeps its ID and carries its own result, so that the
/// model can correct it. Without a usable ID no result can name the call.
/// `sent` is the text of the arguments, if there was any.
pub fn callFromValue(a: A, call_id: ?[]const u8, name: ?[]const u8, parsed: anyerror!std.json.Value, sent: []const u8) !m.Call {
    const id = call_id orelse return error.InvalidCall;
    if (id.len == 0 or id.len > 256) return error.InvalidCall;
    var call: m.Call = .{ .call_id = id, .args = .{ .command = "" } };
    const reason = if (!eq(u8, name orelse "", "bash"))
        try a.print("there is no tool \"{s}\", only \"bash\"", .{try quote(a, name orelse "")})
    else if (parsed) |value| switch (try commandSpec(a, value)) {
        .spec => |spec| return .{ .call_id = id, .args = spec },
        .refused => |why| why,
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        error.MissingArguments => "the arguments are missing",
        error.ArgumentsNotString => "the arguments must be a string that holds a JSON object",
        else => try a.print("the arguments are not valid JSON ({t})", .{err}),
    };
    const received = if (sent.len == 0) "" else try a.print(" Received {d} bytes: {s}", .{ sent.len, try quote(a, sent) });
    call.invalid = try a.print(m.ToolExec.invalid_call ++ "{s}. No command ran.{s}", .{ reason, received });
    return call;
}

/// The start of what the model sent, on one line.
fn quote(a: A, text: []const u8) ![]const u8 {
    const excerpt: Excerpt = .fromText(text, .{});
    return a.dupe(u8, excerpt.bytes[0..excerpt.len]);
}

fn commandSpec(a: A, value: std.json.Value) !union(enum) { spec: m.CommandSpec, refused: []const u8 } {
    if (value != .object) return .{ .refused = "the arguments must be a JSON object" };
    const fields = value.object;
    if (!fields.contains("command")) return .{ .refused = "\"command\" is missing" };
    for ([_][]const u8{ "command", "description", "cwd" }) |key| if (fields.get(key)) |v| {
        if (v != .string and (v != .null or !eq(u8, key, "cwd"))) return .{ .refused = try a.print("\"{s}\" must be a string", .{key}) };
    };
    const bad_timeout = "\"timeout_s\" must be an integer from 1 to 86400";
    // Some models add keys although the schema forbids them.
    var command = std.json.parseFromValueLeaky(m.CommandSpec, a, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .refused = bad_timeout }, // the only field that is not a string
    };
    if (command.timeout_s == 0 or command.timeout_s > 86400) return .{ .refused = bad_timeout };
    if (std.mem.findScalar(u8, command.command, 0) != null) return .{ .refused = "\"command\" contains a NUL byte" };
    if (command.cwd) |p| if (p.len == 0 or std.mem.findScalar(u8, p, 0) != null) return .{ .refused = "\"cwd\" is empty or contains a NUL byte" };
    if (command.description) |text| command.description = try cleanDescription(a, text);
    return .{ .spec = command };
}

pub fn assistantDigest(a: A, text: []const u8, calls: []const m.Call) ![]const u8 {
    const bytes = try std.json.Stringify.valueAlloc(a, .{ text, calls }, .{});
    return a.dupe(u8, &m.BlobHash.of(bytes).hex());
}

// The journal hash covers both producer and payload.
pub const Producer = struct {
    api: []const u8,
    fingerprint: m.BlobHash,

    pub fn init(a: A, api: []const u8, endpoint: []const u8, model: []const u8) !Producer {
        const identity = try std.json.Stringify.valueAlloc(a, .{ api, endpoint, model }, .{});
        return .{ .api = api, .fingerprint = m.BlobHash.of(identity) };
    }

    pub fn bind(p: Producer, a: A, item: anytype) !Blob {
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .version = 1,
            .producer = &p.fingerprint.hex(),
            .item = item,
        }, .{ .emit_null_optional_fields = false });
        return .{ .hash = m.BlobHash.of(bytes), .bytes = bytes };
    }

    /// Chat and Messages seal one replay blob for the entire assistant turn.
    pub fn complete(p: Producer, a: A, model: m.ModelTurn, usage: ?Usage, served_model: ServedModel, system_fingerprint: SystemFingerprint, item: anytype) !Update {
        const blobs = try a.alloc(Blob, 1);
        blobs[0] = try p.bind(a, item);
        return .{ .completed = try Complete.init(a, model, blobs, usage, served_model, system_fingerprint) };
    }

    pub fn replay(p: Producer, comptime T: type, a: A, ref: []const u8, blobs: []const Blob) !?T {
        const item = try p.resolve(a, ref, blobs) orelse return null;
        return std.json.parseFromValueLeaky(T, a, item, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.PrivateHistoryMismatch,
        };
    }

    /// A foreign item stays in the session but does not enter this request.
    pub fn resolve(p: Producer, a: A, ref: []const u8, blobs: []const Blob) !?std.json.Value {
        const hash = m.BlobHash.parse(ref) catch return error.PrivateHistoryMismatch;
        const bytes = for (blobs) |b| {
            if (hash.eql(b.hash)) break b.bytes;
        } else return error.PrivateHistoryMismatch;

        // Signed tool inputs must retain their number spelling through replay.
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.PrivateHistoryMismatch,
        };
        if (value != .object) return error.PrivateHistoryMismatch;
        const obj = value.object;
        const version = obj.get("version") orelse {
            // Only Responses wrote bare items.
            if (obj.contains("producer")) return error.PrivateHistoryMismatch;
            return if (std.mem.eql(u8, p.api, "responses")) value else null;
        };
        if (version != .number_string or !eq(u8, version.number_string, "1")) return error.PrivateHistoryMismatch;
        const producer = obj.get("producer") orelse return error.PrivateHistoryMismatch;
        if (producer != .string) return error.PrivateHistoryMismatch;
        const fingerprint = m.BlobHash.parse(producer.string) catch return error.PrivateHistoryMismatch;
        const item = obj.get("item") orelse return error.PrivateHistoryMismatch;
        return if (fingerprint.eql(p.fingerprint)) item else null;
    }
};
