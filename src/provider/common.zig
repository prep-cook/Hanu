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

    fn prefix(secrets: Secrets, text: []const u8) usize {
        // A short header can be a prefix of another value or of the key.
        var len: usize = if (std.mem.startsWith(u8, text, secrets.key)) secrets.key.len else 0;
        for (secrets.headers) |h| {
            if (h.value.len > len and std.mem.startsWith(u8, text, h.value)) len = h.value.len;
        }
        return len;
    }

    pub fn reflected(secrets: Secrets, text: []const u8) bool {
        if (secrets.key.len != 0 and std.mem.find(u8, text, secrets.key) != null) return true;
        for (secrets.headers) |h| {
            if (h.value.len != 0 and std.mem.find(u8, text, h.value) != null) return true;
        }
        return false;
    }
};

/// Own the escaped bytes: neither the HTTP arena nor the stream scratch buffer survives a failure.
pub const Excerpt = struct {
    pub const limit = 200;
    bytes: [limit]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromBody(a: A, body: []const u8, secrets: Secrets) Excerpt {
        // Keep diagnostics independent of the API-specific retry code parser.
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .parse_numbers = false, .duplicate_field_behavior = .use_first }) catch {
            return fromText(body[0 .. std.mem.findAny(u8, body, "\r\n") orelse body.len], secrets);
        };
        return fromMessage(field(field(root, "error"), "message"), secrets);
    }

    pub fn fromMessage(message: std.json.Value, secrets: Secrets) Excerpt {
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

test "served model IDs reject every bidi control and keep their neighbours" {
    const t = std.testing;
    for ([_]u21{ 0x061c, 0x200e, 0x200f, 0x202a, 0x202e, 0x2066, 0x2069 }) |cp| {
        var buf: [16]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, buf[4..]);
        @memcpy(buf[0..4], "gpt-");
        try t.expect(!validModelId(buf[0 .. 4 + n], .served));
    }
    for ([_]u21{ 0x061b, 0x061d, 0x200d, 0x2010, 0x2029, 0x202f, 0x2065, 0x206a }) |cp| {
        var buf: [16]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, buf[4..]);
        @memcpy(buf[0..4], "gpt-");
        try t.expectEqual(validModelId(buf[0 .. 4 + n], .catalog), validModelId(buf[0 .. 4 + n], .served));
    }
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

test "served model rejects invalid IDs and reflected credentials" {
    const secrets: Secrets = .{ .key = "secret", .headers = &.{.{ .name = "x-test", .value = "token" }} };
    var model: ServedModel = .{};
    for ([_][]const u8{ "", "x\n[done]", &@as([257]u8, @splat('a')), "my-secret", "token-x" }) |name| {
        model.observe(.{ .string = name }, secrets);
        try std.testing.expect(model.name() == null);
    }
}

pub const Complete = struct {
    served_model: ServedModel = .{},
    model: m.ModelTurn,
    blobs: []const m.context.ResolvedBlob,
    /// Null means no valid report, not a report of zero tokens.
    usage: ?Usage,

    pub fn init(a: A, model: m.ModelTurn, blobs: []const Blob, usage: ?Usage, served_model: ServedModel) !Complete {
        const hashes = try a.alloc(m.BlobHash, blobs.len);
        for (hashes, blobs) |*h, b| h.* = b.hash;
        var turn = model;
        turn.opaque_blobs = hashes;
        if (usage) |u| turn.usage = u.snapshot();
        return .{ .served_model = served_model, .model = turn, .blobs = blobs, .usage = usage };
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

pub fn countPayload(bytes: *usize, len: usize) !void {
    if (len > 1024 * 1024 or bytes.* + len > 16 * 1024 * 1024) return error.StreamLimit;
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

// Legacy JSON byte arrays can decode to non-UTF-8 slices. Wire text must stay a string.
pub fn wireText(a: A, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return a.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

pub fn noteText(a: A, row: m.context.Row) ![]const u8 {
    return a.print("[context note]\n{s}", .{try wireText(a, row.text orelse return error.InvalidRow)});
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
        const part = if (cp < 32 or (cp >= 127 and cp <= 159) or m.isBlank(bytes)) " " else bytes;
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
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, args, .{ .parse_numbers = false });
    return callFromValue(a, call_id, name, value);
}

pub fn callFromValue(a: A, call_id: ?[]const u8, name: ?[]const u8, value: std.json.Value) !m.Call {
    const id = call_id orelse return error.InvalidCall;
    if (id.len == 0 or id.len > 256 or !eq(u8, name orelse "", "bash")) return error.InvalidCall;
    if (value != .object) return error.InvalidArguments;
    if (value.object.get("description")) |d| if (d != .string) return error.InvalidArguments;
    var command = try std.json.parseFromValueLeaky(m.CommandSpec, a, value, .{});
    if (command.description) |text| command.description = try cleanDescription(a, text);
    if (command.timeout_s == 0 or command.timeout_s > 86400 or std.mem.findScalar(u8, command.command, 0) != null) return error.InvalidArguments;
    if (command.cwd) |p| if (p.len == 0 or std.mem.findScalar(u8, p, 0) != null) return error.InvalidArguments;
    return .{ .call_id = id, .args = command };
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
    pub fn complete(p: Producer, a: A, model: m.ModelTurn, usage: ?Usage, served_model: ServedModel, item: anytype) !Update {
        const blobs = try a.alloc(Blob, 1);
        blobs[0] = try p.bind(a, item);
        return .{ .completed = try Complete.init(a, model, blobs, usage, served_model) };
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

test "Bash description collapses controls and treats blank text as absent" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const call = try asCall(a, "id", "bash",
        \\{"command":"printf '\\n'","description":" \tList\r\n \u0000files\u001b\u007f\u0085in\u2028this\u2029目录  "}
    );
    try t.expectEqualStrings("List files in this 目录", call.args.description.?);
    try t.expectEqualStrings("printf '\\n'", call.args.command);
    for ([_][]const u8{
        \\{"command":"pwd"}
        ,
        \\{"command":"pwd","description":""}
        ,
        \\{"command":"pwd","description":" \t\r\n\u0000 "}
    }) |args| try t.expect((try asCall(a, "id", "bash", args)).args.description == null);
}

test "Bash description caps ASCII at 160 bytes" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const text: [160]u8 = @splat('x');
    const call = try asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ text ++ "more\"}");
    try t.expectEqualStrings(&text, call.args.description.?);
}

test "Bash description cuts only at UTF-8 boundaries" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const prefix: [157]u8 = @splat('x');
    const fits = try asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ prefix ++ "界!\"}");
    try t.expectEqualStrings(prefix ++ "界", fits.args.description.?);
    const cut = try asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":\"" ++ prefix ++ "x界\"}");
    try t.expectEqualStrings(prefix ++ "x", cut.args.description.?);
}

test "Bash description rejects non-strings including null and byte arrays" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    inline for (.{ "null", "false", "12", "{}", "[65]" }) |value| {
        try t.expectError(error.InvalidArguments, asCall(ar.allocator(), "id", "bash", "{\"command\":\"pwd\",\"description\":" ++ value ++ "}"));
    }
}

test "private replay omits foreign items and treats legacy items as Responses" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const responses = try Producer.init(a, "responses", "https://example.org", "m");
    const other = try Producer.init(a, "other", "https://example.org", "m");
    const item = .{ .text = "private" };
    const bound = try responses.bind(a, item);
    try t.expect(!bound.hash.eql((try other.bind(a, item)).hash));
    const foreign = try other.resolve(a, &bound.hash.hex(), &.{bound});
    try t.expect(foreign == null);

    const raw = try std.json.Stringify.valueAlloc(a, item, .{});
    const legacy: Blob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    const own = try responses.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expectEqualStrings("private", own.?.object.get("text").?.string);
    const omitted = try other.resolve(a, &legacy.hash.hex(), &.{legacy});
    try t.expect(omitted == null);
}

test "private replay rejects malformed refs and bindings even on another API" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const other = try Producer.init(a, "other", "https://example.org", "m");
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, "bad", &.{}));
    const raw =
        \\{"version":1,"producer":"not a fingerprint","item":{}}
    ;
    const damaged: Blob = .{ .hash = m.BlobHash.of(raw), .bytes = raw };
    try t.expectError(error.PrivateHistoryMismatch, other.resolve(a, &damaged.hash.hex(), &.{damaged}));
}

test "HTTP redaction matches full decoded headers before escaping or cutting at 200 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const secrets: Secrets = .{ .key = "fixture", .headers = &.{
        .{ .name = "X-Empty", .value = "" },
        .{ .name = "X-Short", .value = "fix" },
        .{ .name = "X-Long", .value = "fixture-proxy" },
    } };
    const decoded = Excerpt.fromBody(arena.allocator(),
        \\{"error":{"message":"fixture\nfixture\u002dproxy"}}
    , secrets);
    try std.testing.expect(std.mem.eql(u8, decoded.bytes[0..decoded.len], "[redacted]\\n[redacted]"));
    const truncated = Excerpt.fromBody(arena.allocator(), &@as([195]u8, @splat('a')) ++ "fixture-proxy", secrets);
    try std.testing.expectEqual(195, truncated.len);
}
