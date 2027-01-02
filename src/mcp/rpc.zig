const std = @import("std");
const mcp = @import("root.zig");
const Connection = @import("stdio.zig").Connection;
const Revision = mcp.Revision;
const Value = std.json.Value;
const A = std.mem.Allocator;
const Text = []const u8;
const modern: Revision = .@"2026-07-28";
const march: Revision = .@"2025-03-26";

const Info = struct { name: Text = "hanu", version: Text };
const Meta = struct {
    @"io.modelcontextprotocol/protocolVersion": Text = @tagName(modern),
    @"io.modelcontextprotocol/clientCapabilities": struct {} = .{},
    @"io.modelcontextprotocol/clientInfo": Info,
};

fn eq(left: Text, right: Text) bool {
    return std.mem.eql(u8, left, right);
}

// Retain number spellings in arguments, schemas and structured results. Bound
// depth before any re-encoding (Stringify has a fixed nesting stack).
fn parse(a: A, bytes: Text) !Value {
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| return if (err == error.OutOfMemory) err else error.ProtocolError;
        if (scanner.stackHeight() > 128) return error.ProtocolError;
        if (token == .end_of_document) break;
    }
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false }) catch |err|
        return if (err == error.OutOfMemory) err else error.ProtocolError;
}

pub fn arguments(a: A, bytes: Text) !Value {
    if (bytes.len > 64 * 1024) return error.InvalidArguments;
    const v = parse(a, bytes) catch |err| return if (err == error.ProtocolError) error.InvalidArguments else err;
    if (v != .object) return error.InvalidArguments;
    return v;
}

pub fn validName(name: Text) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '_') return false;
    return true;
}

fn field(v: Value, key: Text) !Value {
    if (v != .object) return error.ProtocolError;
    return v.object.get(key) orelse error.ProtocolError;
}

fn string(v: Value) !Text {
    if (v != .string) return error.ProtocolError;
    return v.string;
}

fn text(v: Value, key: Text) !Text {
    return string(try field(v, key));
}

fn array(v: Value) ![]const Value {
    if (v != .array) return error.ProtocolError;
    return v.array.items;
}

const Failure = struct {
    code: i64,
    data: ?Value,

    fn report(f: Failure, diag: *mcp.Diagnostic) error{ RpcError, NewerRevisionRequired } {
        diag.code = f.code;
        diag.effects_unknown = false;
        if (f.code == -32022 and f.onlyNewer()) return error.NewerRevisionRequired;
        return error.RpcError;
    }

    fn onlyNewer(f: Failure) bool {
        const supported = field(f.data orelse return false, "supported") catch return false;
        const versions = array(supported) catch return false;
        for (versions) |item| {
            const s = string(item) catch return false;
            if (s.len != 10 or std.mem.order(u8, s, @tagName(modern)) != .gt) return false;
            for (s, 0..) |ch, i| switch (i) {
                4, 7 => if (ch != '-') return false,
                else => if (!std.ascii.isDigit(ch)) return false,
            };
        }
        return versions.len > 0;
    }
};

const Reply = struct {
    id: u32,
    result: Value,
    failure: ?Failure,

    fn decode(obj: std.json.ObjectMap) !?Reply {
        const key = obj.get("id") orelse return error.ProtocolError;
        const result = obj.get("result");
        const fault = obj.get("error");
        if ((result == null) == (fault == null)) return error.ProtocolError;
        var failure: ?Failure = null;
        if (fault) |e| {
            const code = try field(e, "code");
            if (code != .number_string) return error.ProtocolError;
            _ = try text(e, "message");
            failure = .{
                .code = std.fmt.parseInt(i64, code.number_string, 10) catch return error.ProtocolError,
                .data = e.object.get("data"),
            };
        }
        // A string ID never matches one of our numeric request IDs.
        if (key == .string) return null;
        const id = std.fmt.parseInt(u32, key.number_string, 10) catch return null;
        return .{ .id = id, .result = result orelse .null, .failure = failure };
    }
};

const Response = struct {
    jsonrpc: Text = "2.0",
    id: Value,
    result: ?struct {} = null,
    @"error": ?struct { code: i32 = -32601, message: Text = "Method not found" } = null,
};

pub const Client = struct {
    arena: A,
    conn: Connection,
    info: Info,
    revision: ?Revision = null,
    next_id: u32 = 1,

    pub fn connect(cmd: *mcp.Command, arena: A, opts: mcp.Options, duration_ms: i64) !Client {
        cmd.diagnostic = .{};
        cmd.stderr_len = 0;
        var client: Client = .{
            .arena = arena,
            .info = .{ .version = opts.version },
            .conn = try Connection.open(cmd, opts, duration_ms),
        };
        client.revision = client.negotiate() catch |err| {
            const term = client.conn.close();
            // After any other failure the server may end only because Hanu closed stdin.
            if (err == error.EndOfStream or err == error.BrokenPipe) cmd.diagnostic.term = term;
            cmd.diagnostic.stderr = cmd.stderr[0..cmd.stderr_len];
            return err;
        };
        return client;
    }

    fn meta(self: *Client) ?Meta {
        if (self.revision != null and self.revision != modern) return null;
        return .{ .@"io.modelcontextprotocol/clientInfo" = self.info };
    }

    fn send(self: *Client, method: Text, params: anytype) !u32 {
        const id = self.next_id;
        self.next_id += 1;
        self.conn.cmd.diagnostic.method = method;
        try self.conn.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
        return id;
    }

    fn initialize(self: *Client) !u32 {
        return self.send("initialize", .{ .protocolVersion = "2025-11-25", .capabilities = struct {}{}, .clientInfo = self.info });
    }

    fn negotiate(self: *Client) !Revision {
        const discover = try self.send("server/discover", .{ ._meta = self.meta() });
        const probe_end = self.conn.now() + 3000;
        var probe: ?u32 = discover;
        var init_id: ?u32 = null;
        var init_error: ?Failure = null;
        const diag = &self.conn.cmd.diagnostic;
        while (true) {
            // Silence permits a second request but does not retire discovery.
            // Even an initialize error cannot rule out a slow modern peer.
            const until = if (init_id == null) probe_end else self.conn.deadline;
            const pending = self.receive(init_id orelse discover, probe, until) catch |err| {
                if (probe != null and (err == error.Canceled or err == error.Timeout)) self.conn.cancel(discover);
                return err;
            };
            const reply = pending orelse {
                init_id = self.initialize() catch |err| {
                    if (err == error.Canceled or err == error.Timeout) self.conn.cancel(discover);
                    return err;
                };
                continue;
            };
            if (reply.id == discover) {
                probe = null;
                diag.method = "server/discover";
                if (reply.failure) |failure| {
                    switch (failure.code) {
                        -32020, -32021, -32022 => return failure.report(diag),
                        else => {},
                    }
                    diag.method = "initialize";
                    if (init_error) |f| return f.report(diag);
                    if (init_id == null) init_id = try self.initialize();
                    continue;
                }
                try requireTools(reply.result);
                const versions = try array(try field(reply.result, "supportedVersions"));
                var supported = false;
                for (versions) |version| {
                    if (eq(try string(version), @tagName(modern))) supported = true;
                }
                if (!supported) return error.ProtocolError;
                return modern;
            }
            if (reply.failure) |failure| {
                if (probe == null) return failure.report(diag);
                init_error = failure;
                continue;
            }
            try requireTools(reply.result);
            const server = try field(reply.result, "serverInfo");
            _ = try text(server, "name");
            _ = try text(server, "version");
            const rev = std.meta.stringToEnum(Revision, try text(reply.result, "protocolVersion")) orelse return error.ProtocolError;
            if (rev == modern) return error.ProtocolError;
            try self.conn.send(.{ .jsonrpc = "2.0", .method = "notifications/initialized" });
            return rev;
        }
    }

    fn requireTools(result: Value) !void {
        if (try field(try field(result, "capabilities"), "tools") != .object) return error.ProtocolError;
    }

    // Read through notifications and unrelated responses. Only March permits
    // a batch; collect its server-request responses into one reply array.
    fn receive(self: *Client, id: u32, probe: ?u32, until: i64) !?Reply {
        while (try self.conn.readLine(until)) |line| {
            const frame = try parse(self.arena, line);
            const batch = frame == .array;
            if (batch and (self.revision != march or frame.array.items.len == 0)) return error.ProtocolError;
            const items: []const Value = if (batch) frame.array.items else &.{frame};
            var responses: std.ArrayList(Response) = .empty;
            var found: ?Reply = null;
            for (items) |item| {
                if (!eq(try text(item, "jsonrpc"), "2.0")) return error.ProtocolError;
                const obj = item.object;
                const key = obj.get("id");
                if (key) |k| if (k != .number_string and k != .string) return error.ProtocolError;
                if (obj.get("method")) |method| {
                    if (method != .string or obj.contains("result") or obj.contains("error")) return error.ProtocolError;
                    if (obj.get("params")) |p| if (p != .object and p != .array) return error.ProtocolError;
                    const request_id = key orelse continue;
                    var response: Response = .{ .id = request_id };
                    if (eq(method.string, "ping")) {
                        response.result = .{};
                    } else {
                        if (self.revision == modern or probe != null) return error.ProtocolError;
                        response.@"error" = .{};
                    }
                    try responses.append(self.arena, response);
                    continue;
                }
                const reply = try Reply.decode(obj) orelse continue;
                if (reply.id != id and reply.id != probe) continue;
                if (found != null) return error.ProtocolError;
                found = reply;
            }
            if (responses.items.len > 0) {
                if (batch) try self.conn.send(responses.items) else try self.conn.send(responses.items[0]);
            }
            if (found) |reply| return reply;
        }
        return null;
    }

    fn request(self: *Client, method: Text, params: anytype) !Value {
        const id = try self.send(method, params);
        const diag = &self.conn.cmd.diagnostic;
        diag.effects_unknown = eq(method, "tools/call");
        const pending = self.receive(id, null, self.conn.deadline) catch |err| {
            if (err == error.Canceled or err == error.Timeout) self.conn.cancel(id);
            return err;
        };
        const reply = pending orelse return error.Timeout;
        if (reply.failure) |f| return f.report(diag);
        if (reply.result != .object) return error.ProtocolError;
        diag.effects_unknown = false;
        return reply.result;
    }

    pub fn list(self: *Client) !mcp.List {
        var tools: std.ArrayList(mcp.Tool) = .empty;
        var skipped: usize = 0;
        var cursor: ?Text = null;
        for (0..32) |_| {
            const page = try self.request("tools/list", .{ ._meta = self.meta(), .cursor = cursor });
            const entries = try array(try field(page, "tools"));
            if (entries.len > 256 - tools.items.len - skipped) return error.OutputLimit;
            for (entries) |entry| {
                const name = try text(entry, "name");
                if (!validName(name)) {
                    skipped += 1;
                    continue;
                }
                for (tools.items) |tool| if (eq(tool.name, name)) return error.ProtocolError;
                const schema = try field(entry, "inputSchema");
                if (!eq(try text(schema, "type"), "object")) return error.ProtocolError;
                if (schema.object.get("properties")) |p| if (p != .object) return error.ProtocolError;
                if (schema.object.get("required")) |required| {
                    for (try array(required)) |key| _ = try string(key);
                }
                try tools.append(self.arena, .{
                    .name = name,
                    .description = if (entry.object.get("description")) |s| try string(s) else null,
                    .input_schema = schema,
                });
            }
            const next = page.object.get("nextCursor") orelse Value.null;
            if (next == .null) return .{ .tools = tools.items, .skipped = skipped, .revision = self.revision.? };
            cursor = try string(next);
        }
        return error.OutputLimit;
    }

    pub fn call(self: *Client, name: Text, args: Value) !mcp.CallResult {
        const result = try self.request("tools/call", .{ ._meta = self.meta(), .name = name, .arguments = args });
        const rev = self.revision.?;
        if (result.object.get("resultType")) |kind| {
            if (!eq(try string(kind), "complete")) return error.ProtocolError;
        } else if (rev == modern) return error.ProtocolError;
        const is_error = result.object.get("isError") orelse Value{ .bool = false };
        if (is_error != .bool) return error.ProtocolError;
        const structured = result.object.get("structuredContent");
        if (structured) |v| if (rev == march or (rev != modern and v != .object)) return error.ProtocolError;
        const content = try array(try field(result, "content"));
        for (content) |block| try validateBlock(self.arena, rev, block);
        return .{ .revision = rev, .content = content, .structured_content = structured, .is_error = is_error.bool };
    }
};

fn validateBlock(a: A, rev: Revision, block: Value) !void {
    const kind = try text(block, "type");
    if (eq(kind, "text")) {
        _ = try text(block, "text");
    } else if (eq(kind, "image") or eq(kind, "audio")) {
        _ = try text(block, "mimeType");
        try validateBase64(a, try text(block, "data"));
    } else if (eq(kind, "resource")) {
        const res = try field(block, "resource");
        _ = try text(res, "uri");
        if (res.object.get("mimeType")) |mime| _ = try string(mime);
        if (res.object.get("blob")) |blob| {
            if (res.object.contains("text")) return error.ProtocolError;
            try validateBase64(a, try string(blob));
        } else _ = try text(res, "text");
    } else if (eq(kind, "resource_link") and rev != march) {
        _ = try text(block, "name");
        _ = try text(block, "uri");
        if (block.object.get("mimeType")) |mime| _ = try string(mime);
    } else return error.ProtocolError;
}

fn validateBase64(a: A, data: Text) !void {
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(data) catch return error.ProtocolError;
    const bytes = try a.alloc(u8, len);
    defer a.free(bytes);
    decoder.decode(bytes, data) catch return error.ProtocolError;
}
