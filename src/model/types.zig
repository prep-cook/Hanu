//! Domain values borrow immutable bytes; the caller owns their lifetime.

const std = @import("std");

pub const context = @import("context.zig");
pub const feedback = @import("feedback.zig");
pub const prompt = @import("prompt.zig");
pub const Refusal = @import("refusal.zig").Refusal;
pub const task = @import("task.zig");

pub const BackgroundResult = task.Result;
pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };
pub const model_id_limit = 256;
pub const Role = enum { agent, advisor };
/// The TUI's interface language. Configuration resolves it; headless output stays English.
pub const Language = enum {
    en,
    @"zh-TW",
    @"zh-CN",

    pub const jsonParse = ByName(Language).jsonParse;
};
/// The symbols the TUI draws with. `auto` follows the terminal.
pub const Symbols = enum {
    auto,
    unicode,
    nerd,
    ascii,

    pub const jsonParse = ByName(Symbols).jsonParse;
};

/// The exact name only: std.json alone would also read `1` or `"1"` as `zh-TW`.
fn ByName(comptime T: type) type {
    return struct {
        fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !T {
            if (try source.peekNextTokenType() != .string) return error.InvalidEnumTag;
            const name = try std.json.innerParse([]const u8, a, source, options);
            return std.meta.stringToEnum(T, name) orelse error.InvalidEnumTag;
        }
    };
}

/// Unicode space separators (Zs), not line breaks or controls.
pub fn isSpaceSeparator(cp: u21) bool {
    return switch (cp) {
        0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// C0, DEL, C1 and Unicode line/paragraph separators.
pub fn isControlOrLineBreak(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0) or cp == 0x2028 or cp == 0x2029;
}

/// Unicode White_Space. Decide admission without normalizing the user's bytes.
pub fn isBlank(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        9...13, 0x85, 0x2028, 0x2029 => {},
        else => if (!isSpaceSeparator(cp)) return false,
    };
    return true;
}

/// Return `text` unchanged when valid UTF-8, or allocate a copy with ill-formed
/// byte sequences replaced by U+FFFD (Unicode maximal subparts).
pub fn sanitizeUtf8(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    return a.print("{f}", .{std.unicode.fmtUtf8(text)});
}

/// Largest UTF-8 codepoint boundary `<= max_len` within a valid UTF-8 prefix.
pub fn utf8PrefixEnd(text: []const u8, max_len: usize) usize {
    if (text.len <= max_len) return text.len;
    var end = max_len;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

/// Return `text` unchanged when already valid UTF-8 and within `buf.len`.
/// Otherwise replace ill-formed sequences with U+FFFD into `buf`, truncating
/// at a UTF-8 boundary with `"…"` if the sanitized bytes exceed `buf.len`.
pub fn utf8Bound(buf: []u8, text: []const u8) []const u8 {
    const ellipsis = "…";
    std.debug.assert(buf.len >= ellipsis.len);
    if (text.len <= buf.len and std.unicode.utf8ValidateSlice(text)) return text;
    var w = std.Io.Writer.fixed(buf);
    // Every input byte produces at least one sanitized UTF-8 byte, so scanning
    // at most `buf.len + 1` bytes detects overflow without splitting any
    // codepoint starting at or before `buf.len - ellipsis.len`.
    const prefix = text[0..@min(text.len, buf.len + 1)];
    if (w.print("{f}", .{std.unicode.fmtUtf8(prefix)})) |_| {
        if (prefix.len == text.len) return w.buffered();
    } else |_| {}
    const cut = utf8PrefixEnd(w.buffered(), buf.len - ellipsis.len);
    @memcpy(buf[cut..][0..ellipsis.len], ellipsis);
    return buf[0 .. cut + ellipsis.len];
}

pub const NodeId = enum(u64) { root = 0, _ };
pub const Epoch = enum(u64) { initial = 1, _ };

pub const BlobHash = struct {
    digest: [32]u8,

    pub fn of(bytes: []const u8) BlobHash {
        var h: BlobHash = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h.digest, .{});
        return h;
    }

    pub fn hex(h: BlobHash) [64]u8 {
        return std.fmt.bytesToHex(h.digest, .lower);
    }

    pub fn parse(text: []const u8) !BlobHash {
        var h: BlobHash = undefined;
        if (text.len != 64) return error.InvalidHash;
        _ = std.fmt.hexToBytes(&h.digest, text) catch return error.InvalidHash;
        return h;
    }

    pub fn eql(a: BlobHash, b: BlobHash) bool {
        return std.mem.eql(u8, &a.digest, &b.digest);
    }
};

pub const EnvEntry = struct { key: []const u8, value: ?[]const u8 }; // null means unset, not empty
pub const ShellSnapshot = struct { cwd: []const u8, env_delta: []const EnvEntry = &.{} };

pub fn reservedEnv(key: []const u8, private: []const []const u8) bool {
    for (private) |name| if (std.mem.eql(u8, key, name)) return true;
    for ([_][]const u8{ "HANU_TASK_", "HANU_AGENT_", "HANU_MAX_" }) |prefix| if (std.mem.startsWith(u8, key, prefix)) return true;
    for ([_][]const u8{ "HANU_WORKER_KEY", "HANU_API_KEY_ENV", "HANU_EXTRA_HEADERS", "HANU_CONTEXT_FILE", "HANU_TODO_FILE", "HANU_NOTE_FILE", "HANU_TIMEOUT", "HANU_HARD_LIMITS" }) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

pub const StopReason = enum { done, turn_limit, cost_limit, timeout, cancelled, stream_dropped_after_tool, @"error" };

pub const GitLaunch = struct {
    git_branch: []const u8 = "",
    git_worktree: []const u8 = "",
    git_common_dir: []const u8 = "",
};

/// Net workspace changes for one foreground turn. Hunks are transient.
pub const TurnFiles = struct {
    head: NodeId = .root,
    state: enum { ok, unavailable, not_git } = .ok,
    reason: ?[]const u8 = null,
    truncated: bool = false,
    files: []const File = &.{},

    pub const File = struct {
        path: []const u8,
        status: enum { A, M, D, T, unknown },
        added: ?u64 = null,
        deleted: ?u64 = null,
        reason: ?[]const u8 = null,
        hunks: []const u8 = "",
    };
};

pub const ChangedFiles = struct {
    git_head_start: ?[]const u8,
    git_head_end: ?[]const u8,
    paths: []const Path,
    truncated: bool,

    pub const Path = struct { path: []const u8, status: []const u8, preexisting: bool };
};

pub const ProgramStatus = union(enum) {
    idle,
    working: struct { msg: ?[]const u8 = null, progress: ?u8 = null },
    done: struct { msg: ?[]const u8 = null },
    blocked: struct { kind: enum { permission, question, auth, limit }, msg: ?[]const u8 = null },
    @"error": struct { msg: ?[]const u8 = null },
};

pub const LimitKind = enum { turns, cost, time };
pub const LimitSet = std.EnumSet(LimitKind);
pub const Limits = struct {
    max_turns: ?u32 = null,
    max_cost_microusd: ?u64 = null,
    timeout_ms: ?u64 = null,
    hard: bool = false,
};

pub const LimitView = struct {
    limits: Limits = .{},
    own: Spend = .{},
    total_cost_microusd: ?u64 = 0,
    elapsed_ms: u64 = 0,
    announce: LimitSet = .empty,
    note_file: bool = false,
};

pub const Spend = struct {
    turns: u64 = 0,
    input: u64 = 0,
    cached: u64 = 0,
    output: u64 = 0,
    cost_microusd: ?u64 = 0,
    estimated: bool = false,

    pub fn include(s: *Spend, u: MeterSnapshot, completed: bool) void {
        s.turns += @intFromBool(completed);
        s.input +|= u.input;
        s.cached +|= u.cached;
        s.output +|= u.output;
        s.estimated = s.estimated or u.cost_estimated;
        s.cost_microusd = if (s.cost_microusd != null and u.cost_microusd != null)
            std.math.add(u64, s.cost_microusd.?, u.cost_microusd.?) catch null
        else
            null;
    }
};

pub const Price = struct {
    /// Rates in billionths of a USD per million tokens.
    pub const scale = 1_000_000_000;

    input: u64,
    cached_input: ?u64 = null,
    cache_write: ?u64 = null,
    output: u64,

    pub fn charge(p: Price, usage: *MeterSnapshot, cached_reported: bool, writes: ?u64) void {
        usage.cost_microusd = null;
        usage.cost_estimated = false;
        const w = writes orelse return;
        if (usage.cached > usage.input or w > usage.input - usage.cached) return;
        if (usage.output > std.math.maxInt(u64) - usage.input) return;

        // At most maxInt(u64) tokens at maxInt(u64) each leaves room for the half unit.
        const total = @as(u128, usage.input - usage.cached - w) * p.input +
            @as(u128, usage.cached) * (p.cached_input orelse p.input) +
            (if (w == 0) 0 else @as(u128, w) * (p.cache_write orelse return)) +
            @as(u128, usage.output) * p.output;
        usage.cost_microusd = std.math.cast(u64, (total + scale / 2) / scale) orelse return;
        usage.cost_estimated = !cached_reported;
    }

    pub fn jsonStringify(p: Price, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (.{ "input", "cached_input", "cache_write", "output" }) |field| {
            const optional: ?u64 = @field(p, field);
            if (optional) |n| {
                try j.objectField(field);
                if (n % scale == 0) {
                    try j.write(n / scale);
                } else {
                    var buf: [9]u8 = undefined;
                    const fraction = std.fmt.bufPrint(&buf, "{d:0>9}", .{n % scale}) catch unreachable;
                    try j.print("{d}.{s}", .{ n / scale, std.mem.trimEnd(u8, fraction, "0") });
                }
            }
        }
        try j.endObject();
    }
};

pub const MeterSnapshot = struct {
    context: u64 = 0,
    capacity: u64 = 0,
    input: u64 = 0,
    cached: u64 = 0,
    output: u64 = 0,
    cost_microusd: ?u64 = null,
    cost_estimated: bool = false,
    turn: u64 = 0,
    elapsed_s: u64 = 0,

    pub fn include(m: *MeterSnapshot, turn_usage: MeterSnapshot) void {
        m.input +|= turn_usage.input;
        m.cached +|= turn_usage.cached;
        m.output +|= turn_usage.output;
        m.cost_microusd = if (m.turn == 0) turn_usage.cost_microusd else if (m.cost_microusd != null and turn_usage.cost_microusd != null)
            std.math.add(u64, m.cost_microusd.?, turn_usage.cost_microusd.?) catch null
        else
            null;
        m.cost_estimated = m.cost_estimated or turn_usage.cost_estimated;
        m.turn += 1;
        m.context = turn_usage.context;
        m.capacity = turn_usage.capacity;
        m.elapsed_s = turn_usage.elapsed_s;
    }
};

test "response charges round half up once before accumulation" {
    const price: Price = .{ .input = 150_000_000, .output = 50_000_000 };
    var usage: MeterSnapshot = .{ .input = 3, .output = 1 };
    var below = usage;
    (Price{ .input = price.input, .output = price.output - 1 }).charge(&below, true, 0);
    try std.testing.expectEqual(@as(?u64, 0), below.cost_microusd);

    price.charge(&usage, true, 0);
    try std.testing.expectEqual(@as(?u64, 1), usage.cost_microusd);
    var total: MeterSnapshot = .{};
    total.include(usage);
    total.include(usage);
    try std.testing.expectEqual(@as(?u64, 2), total.cost_microusd);
}

test "cached tokens use the cache rate or fall back to the input rate" {
    var usage: MeterSnapshot = .{ .input = 5, .cached = 2, .output = 4 };
    const price: Price = .{ .input = 2 * Price.scale, .output = 3 * Price.scale };
    var discounted = price;
    discounted.cached_input = Price.scale;
    discounted.charge(&usage, true, 0);
    try std.testing.expectEqual(@as(?u64, 20), usage.cost_microusd);

    price.charge(&usage, true, 0);
    try std.testing.expectEqual(@as(?u64, 22), usage.cost_microusd);
}

test "write pricing partitions input and skips the write rate only at zero" {
    const t = std.testing;
    var p: Price = .{ .input = 4 * Price.scale, .cached_input = Price.scale, .output = 8 * Price.scale };
    var u: MeterSnapshot = .{ .input = 10, .cached = 3, .output = 7 };
    p.charge(&u, true, 0);
    try t.expectEqual(@as(?u64, 87), u.cost_microusd);
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
    p.cache_write = 5 * Price.scale;
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, 89), u.cost_microusd);
    p.charge(&u, true, null);
    try t.expectEqual(@as(?u64, null), u.cost_microusd);
    p.cached_input = null;
    p.charge(&u, true, 2);
    try t.expectEqual(@as(?u64, 98), u.cost_microusd);
    p.cache_write = 0;
    u.cached = 0;
    p.charge(&u, false, 2);
    try t.expectEqual(@as(?u64, 88), u.cost_microusd);
    try t.expect(u.cost_estimated);
}

test "write pricing rounds all four terms together half up" {
    var p: Price = .{ .input = 100_000_000, .cached_input = 100_000_000, .cache_write = 200_000_000, .output = 100_000_000 };
    var u: MeterSnapshot = .{ .input = 3, .cached = 1, .output = 1 };
    p.charge(&u, true, 1);
    try std.testing.expectEqual(@as(?u64, 1), u.cost_microusd);
    p.cache_write = 199_999_999;
    p.charge(&u, true, 1);
    try std.testing.expectEqual(@as(?u64, 0), u.cost_microusd);
}

test "write pricing rejects overflow rather than wrapping at u64 limits" {
    const max = std.math.maxInt(u64);
    var p: Price = .{ .input = max, .cache_write = Price.scale, .output = max };
    var u: MeterSnapshot = .{ .input = max };
    p.charge(&u, true, max);
    try std.testing.expectEqual(@as(?u64, max), u.cost_microusd);
    p.cache_write = max;
    p.charge(&u, true, max);
    try std.testing.expectEqual(@as(?u64, null), u.cost_microusd);
    u.input = Price.scale;
    p.charge(&u, true, Price.scale);
    try std.testing.expectEqual(@as(?u64, max), u.cost_microusd);
    u.cached = 1;
    p.charge(&u, true, max);
    try std.testing.expectEqual(@as(?u64, null), u.cost_microusd);
}

test "write pricing rejects overflowing token totals even at zero rates" {
    var u: MeterSnapshot = .{ .input = std.math.maxInt(u64), .output = 1 };
    (Price{ .input = 0, .output = 0 }).charge(&u, true, 0);
    try std.testing.expectEqual(@as(?u64, null), u.cost_microusd);
}

test "an explicit zero price is known and displays as $0" {
    var usage: MeterSnapshot = .{ .input = 5, .cached = 2, .output = 4 };
    (Price{ .input = 0, .output = 0 }).charge(&usage, true, 0);
    var total: MeterSnapshot = .{};
    total.include(usage);
    try std.testing.expectEqual(@as(?u64, 0), total.cost_microusd);
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("$0", feedback.cost(&buf, total));
}

test "missing cache reporting marks the charge and later totals as estimates" {
    const price: Price = .{ .input = 2 * Price.scale, .cached_input = Price.scale, .output = 0 };
    var exact: MeterSnapshot = .{ .input = 3 };
    var estimated = exact;
    price.charge(&exact, true, 0);
    price.charge(&estimated, false, 0);
    try std.testing.expect(!exact.cost_estimated);
    try std.testing.expect(estimated.cost_estimated);
    try std.testing.expectEqual(@as(?u64, 6), estimated.cost_microusd);

    var total: MeterSnapshot = .{};
    total.include(exact);
    total.include(estimated);
    total.include(exact);
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("~$0.000018", feedback.cost(&buf, total));
}

test "an unknown charge makes the cumulative cost stay unknown" {
    const estimated: MeterSnapshot = .{ .cost_microusd = 7, .cost_estimated = true };
    var buf: [24]u8 = undefined;
    for ([_][2]MeterSnapshot{ .{ .{}, estimated }, .{ estimated, .{} } }) |turns| {
        var total: MeterSnapshot = .{};
        for (turns) |turn_usage| total.include(turn_usage);
        try std.testing.expectEqual(@as(?u64, null), total.cost_microusd);
        try std.testing.expectEqualStrings("?", feedback.cost(&buf, total));
    }
}

/// A projection, never part of a journal node. Preserve usage verbatim for
/// meta; neither its historical context nor its capacity drives this view.
pub const Budget = struct {
    usage: MeterSnapshot = .{},
    capacity: u64 = 0,
    soft_budget: u64 = 0,
    last_in: ?u64 = null,
    last_cached: ?u64 = null,
    last_out: ?u64 = null,
    last_stale: bool = false,
    file: context.FileStats = .{},
    lineage_users: usize = 0,
    context_edits: u64 = 0,

    pub fn configured(b: Budget, window: u64, soft: u64) Budget {
        var view = b;
        view.capacity = window;
        view.soft_budget = soft;
        return view;
    }

    pub fn measured(b: Budget, u: MeterSnapshot) Budget {
        var next = b;
        next.usage.include(u);
        next.last_in = u.input;
        next.last_cached = u.cached;
        next.last_out = u.output;
        next.last_stale = false;
        return next;
    }

    /// An edit precedes the turn whose tools made it in the journal. Only the
    /// second completed turn after that node has measured the changed input.
    pub fn projected(b: Budget, file: context.FileStats, last_edit: ?u64) Budget {
        var view = b;
        view.file = file;
        if (last_edit) |at| view.last_stale = view.usage.turn - at <= 1;
        return view;
    }

    fn percent(used: ?u64, limit: u64) ?u8 {
        if (limit == 0) return null;
        return @intCast(@min(100, @as(u128, used orelse return null) * 100 / limit));
    }

    pub fn inputPercent(b: Budget) ?u8 {
        return if (b.last_stale) null else percent(b.last_in, b.capacity);
    }

    /// Unlike the capacity bar, a soft budget reports the full overrun.
    pub fn softPercent(b: Budget) ?u128 {
        if (b.soft_budget == 0 or b.last_stale) return null;
        const used = b.last_in orelse return null;
        return @as(u128, used) * 100 / b.soft_budget;
    }

    pub fn softExceeded(b: Budget) bool {
        return !b.last_stale and b.soft_budget != 0 and (b.last_in orelse 0) >= b.soft_budget;
    }

    pub fn cachePercent(b: Budget) ?u8 {
        return percent(b.usage.cached, b.usage.input);
    }
};

pub const EditSummary = struct {
    before_bytes: usize = 0,
    after_bytes: usize = 0,
    before_rows: usize = 0,
    after_rows: usize = 0,
    after_notes: usize = 0,
    users_removed: usize = 0,
    users_added: usize = 0,
    tools_altered: usize = 0,
};

/// Preserve existing nulls in journal hashes and JSONL, but omit absent fields added later.
pub fn writeCallFields(value: anytype, j: *std.json.Stringify) !void {
    try j.beginObject();
    inline for (@typeInfo(@TypeOf(value.*)).@"struct".field_names) |name| {
        const field = @field(value, name);
        const omit_null = !j.options.emit_null_optional_fields or comptime (std.mem.eql(u8, name, "description") or std.mem.eql(u8, name, "task_id") or std.mem.eql(u8, name, "saved_bytes"));
        if (@typeInfo(@TypeOf(field)) != .optional or field != null or !omit_null) {
            try j.objectField(name);
            try j.write(field);
        }
    }
    try j.endObject();
}

pub const CommandSpec = struct {
    command: []const u8,
    timeout_s: u32 = 120,
    cwd: ?[]const u8 = null,
    description: ?[]const u8 = null,

    pub const jsonStringify = writeCallFields;
};
pub const Call = struct { call_id: []const u8, name: []const u8 = "bash", args: CommandSpec };

pub const Intent = struct {
    call_id: []const u8,
    command: []const u8 = "",
    description: ?[]const u8 = null,
    cwd: []const u8 = "",

    pub const jsonStringify = writeCallFields;

    /// IDs are authoritative. A legacy or partially detailed list is still locked.
    pub fn join(a: std.mem.Allocator, ids: []const []const u8, details: []const Intent) ![]const Intent {
        var positions = std.StringHashMap(usize).init(a);
        defer positions.deinit();
        const out = try a.alloc(Intent, ids.len);
        errdefer a.free(out);
        for (ids, 0..) |id, i| {
            const entry = try positions.getOrPut(id);
            if (id.len == 0 or entry.found_existing) return error.InvalidIntent;
            entry.value_ptr.* = i;
            out[i] = .{ .call_id = id };
        }
        for (details) |detail| {
            const entry = positions.fetchRemove(detail.call_id) orelse return error.InvalidIntent;
            out[entry.value] = detail;
        }
        return out;
    }
};

pub const Action = enum { cancel, rewind, branch, clear, segment };

pub const CallState = enum {
    queued,
    not_started,
    handed_to_background,
    running,
    ok,
    failed,
    timed_out,
    cancelled,
    unknown,

    /// A returned tool with no exit code failed; an unreaped intent is unknown.
    pub fn terminal(code: ?u8, timed_out: bool, cancelled: bool) CallState {
        if (cancelled) return .cancelled;
        if (timed_out) return .timed_out;
        return if (code != 0) .failed else .ok;
    }
};

pub const CallFact = struct {
    call_id: []const u8,
    command: []const u8,
    description: ?[]const u8 = null,
    state: CallState,
    task_id: ?[]const u8 = null,
    code: ?u8 = null,
    bytes: u64 = 0,
    ms: u64 = 0,
    archive: ?[]const u8 = null,
    log_incomplete: bool = false,

    pub const jsonStringify = writeCallFields;

    pub fn finished(tool: ToolExec) CallFact {
        return .{
            .call_id = tool.call_id,
            .command = tool.command,
            .description = tool.description,
            .state = tool.state(),
            .task_id = tool.task_id,
            .code = tool.exit_code,
            .bytes = tool.total_bytes,
            .ms = tool.duration_ms,
            .archive = tool.spill_path,
            .log_incomplete = tool.log_incomplete,
        };
    }
};

pub const Interruption = struct {
    action: Action,
    calls: []const CallFact,
    answer: ?[]const u8 = null,

    // The interactive answer is absent from headless JSONL.
    pub fn jsonStringify(event: Interruption, j: *std.json.Stringify) !void {
        if (event.answer) |text| return j.write(.{ .action = event.action, .calls = event.calls, .answer = text });
        try j.write(.{ .action = event.action, .calls = event.calls });
    }
};

pub const TurnSummary = struct {
    total: usize = 0,
    failed: usize = 0,
    timed_out: usize = 0,
    cancelled: usize = 0,
    handed_to_background: usize = 0,

    pub fn include(s: *TurnSummary, tool: ToolExec) void {
        s.total += 1;
        switch (tool.state()) {
            .ok => {},
            .handed_to_background => s.handed_to_background += 1,
            .failed => s.failed += 1,
            .timed_out => s.timed_out += 1,
            .cancelled => s.cancelled += 1,
            .queued, .running, .not_started, .unknown => unreachable,
        }
    }
};

/// Strip only the provider selected for this reference, not slashes in the model ID.
pub fn wireModel(id: []const u8, provider_name: ?[]const u8) []const u8 {
    const name = provider_name orelse return id;
    return id[name.len + 1 ..];
}

pub const SessionInit = struct {
    initial_shell: ShellSnapshot,
    base_env_hash: BlobHash,
    model: []const u8,
    prompt_hash: BlobHash,
    key_names: []const []const u8 = &.{},

    // Old roots must still serialize to exactly the bytes their checksum covers.
    pub fn jsonStringify(root: SessionInit, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(SessionInit).@"struct".field_names) |field| {
            if (!std.mem.eql(u8, field, "key_names") or root.key_names.len != 0) {
                try j.objectField(field);
                try j.write(@field(root, field));
            }
        }
        try j.endObject();
    }
};

pub const ModelTurn = struct {
    pub const Selection = struct { model: []const u8, provider: ?[]const u8, effort: Effort };

    model: []const u8 = "",
    provider: ?[]const u8 = null,
    effort: ?Effort = null,
    assistant_text: []const u8 = "",
    reasoning_summary: []const u8 = "",
    tool_calls: []const Call = &.{},
    opaque_blobs: []const BlobHash = &.{},
    usage: MeterSnapshot = .{},
    status: enum { completed, incomplete, interrupted } = .completed,

    pub fn projectedText(turn: ModelTurn, a: std.mem.Allocator) ![]const u8 {
        const suffix = "\n\n[The user interrupted this response here.]";
        if (turn.status == .interrupted) return a.print("{s}" ++ suffix, .{turn.assistant_text});
        return turn.assistant_text;
    }

    // Do not add null fields to the bytes covered by old journal hashes.
    pub fn jsonStringify(turn: ModelTurn, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(ModelTurn).@"struct".field_names) |name| {
            const field = @field(turn, name);
            if (@typeInfo(@TypeOf(field)) != .optional or field != null) {
                try j.objectField(name);
                try j.write(field);
            }
        }
        try j.endObject();
    }
};

pub const ToolExec = struct {
    call_id: []const u8,
    command: []const u8 = "",
    description: ?[]const u8 = null,
    effective_cwd: []const u8 = "",
    exit_code: ?u8 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    head_tail_output: []const u8 = "",
    total_bytes: u64 = 0,
    spill_path: ?[]const u8 = null,
    log_incomplete: bool = false,
    /// Archive size when log_incomplete. Older records lack it.
    saved_bytes: ?u64 = null,
    duration_ms: u64 = 0,
    next_shell: ?ShellSnapshot = null,
    task_id: ?[]const u8 = null,

    pub const jsonStringify = writeCallFields;

    pub fn state(tool: ToolExec) CallState {
        if (tool.task_id != null) return .handed_to_background;
        return CallState.terminal(tool.exit_code, tool.timed_out, tool.cancelled);
    }
};

/// A closed ownership change, not another model output. The ID encodes epoch and ordinal.
pub const BashHandover = struct {
    call_id: []const u8,
    task_id: []const u8,
    slot: u32,
    branch: []const u8,
    command_hash: BlobHash,
    timeout_s: u32,
    total_bytes: u64,
    receipt: []const u8,
    outcome: enum { handed_to_background },

    pub fn validate(h: BashHandover) !void {
        const id = try task.Id.parse(h.task_id);
        if (id.op != task.handover_op or !id.validSlot(h.slot) or !task.validBranch(h.branch) or h.call_id.len == 0 or h.timeout_s == 0 or h.timeout_s > 86400 or h.receipt.len > 50 * 1024) return error.InvalidBackground;
        var buf: [128]u8 = undefined;
        const marker = try std.fmt.bufPrint(&buf, "moved to background by the user, task ID {s}", .{h.task_id});
        const text = std.mem.cutSuffix(u8, h.receipt, marker) orelse return error.InvalidBackground;
        if ((h.total_bytes == 0) != (text.len == 0) or (text.len != 0 and text[text.len - 1] != '\n')) return error.InvalidBackground;
    }

    pub fn matches(h: BashHandover, tool: ToolExec) bool {
        return std.mem.eql(u8, h.call_id, tool.call_id) and std.mem.eql(u8, h.task_id, tool.task_id orelse return false) and
            h.command_hash.eql(BlobHash.of(tool.command)) and h.total_bytes == tool.total_bytes and
            tool.next_shell == null and tool.exit_code == null and !tool.cancelled and !tool.timed_out and
            tool.spill_path == null and std.mem.startsWith(u8, tool.head_tail_output, h.receipt);
    }
};

/// An image in a user message. The journal and projection hold this descriptor; the bytes stay in blobs/.
pub const Image = struct {
    /// SHA-256 of the bytes, in hex.
    blob: []const u8,
    type: Type,
    bytes: u32,

    pub const Type = enum { png, jpeg };
    pub const max_bytes = 10 * 1024 * 1024;
    /// A full replay sends every image in the selected history in one request.
    pub const max_replay = 16 * 1024 * 1024;

    pub fn init(a: std.mem.Allocator, data: []const u8) !Image {
        if (data.len > max_bytes) return error.ImageTooLarge;
        return .{
            .type = typeOf(data) orelse return error.UnsupportedImage,
            .blob = try a.dupe(u8, &BlobHash.of(data).hex()),
            .bytes = @intCast(data.len),
        };
    }

    /// The type by signature.
    pub fn typeOf(data: []const u8) ?Type {
        if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
        return if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) .jpeg else null;
    }

    /// `session log` clears `blob` to show the type and size alone.
    pub fn jsonStringify(image: Image, j: *std.json.Stringify) !void {
        if (image.blob.len == 0) return j.write(.{ .type = image.type, .bytes = image.bytes });
        try j.write(.{ .blob = image.blob, .type = image.type, .bytes = image.bytes });
    }

    pub fn eql(x: Image, y: Image) bool {
        return std.mem.eql(u8, x.blob, y.blob) and x.type == y.type and x.bytes == y.bytes;
    }

    /// The part of `room` that `images` leave free.
    pub fn fit(room: usize, images: []const Image) !usize {
        var left = room;
        for (images) |image| left = std.math.sub(usize, left, image.bytes) catch return error.TooManyImageBytes;
        return left;
    }
};

pub const NodeKind = union(enum) {
    bash_handover: BashHandover,
    session_init: SessionInit,
    user_message: struct {
        text: []const u8,
        source: enum { prompt, steer } = .prompt,
        environment_notice: bool = false,
        /// A command the user ran with `!`. Its message has no text of its own.
        shell: ?ToolExec = null,
        images: []const Image = &.{},

        // Keep the exact checksum input for messages written before these fields.
        pub fn jsonStringify(msg: @This(), j: *std.json.Stringify) !void {
            try j.beginObject();
            inline for (.{ "text", "source" }) |name| {
                try j.objectField(name);
                try j.write(@field(msg, name));
            }
            if (msg.environment_notice) {
                try j.objectField("environment_notice");
                try j.write(true);
            }
            if (msg.shell) |tool| {
                try j.objectField("shell");
                try j.write(tool);
            }
            if (msg.images.len != 0) {
                try j.objectField("images");
                try j.write(msg.images);
            }
            try j.endObject();
        }
    },
    model_turn: ModelTurn,
    tool_exec: ToolExec,
    context_edit: struct { prev_hash: BlobHash, snapshot_blob: BlobHash }, // snapshot_blob is also the post hash
    background_result: BackgroundResult,

    /// The foreground command this node records, run by the model or the user.
    pub fn ran(kind: *const NodeKind) ?ToolExec {
        return switch (kind.*) {
            .tool_exec => |tool| tool,
            .user_message => |msg| msg.shell,
            else => null,
        };
    }
};

pub const EventNode = struct { id: NodeId, parent_id: ?NodeId, kind: NodeKind, ts_ms: i64 = 0 };

pub const EventTree = struct {
    nodes: []const EventNode,
    pending: []const EventNode = &.{}, // read-only candidate suffix; never published by a projection

    pub const Walk = struct {
        tree: EventTree,
        id: ?NodeId,

        pub fn next(w: *Walk) !?*const EventNode {
            const n = try w.tree.get(w.id orelse return null);
            w.id = n.parent_id;
            return n;
        }
    };

    pub fn ancestors(tree: EventTree, head: NodeId) Walk {
        return .{ .tree = tree, .id = head };
    }

    pub fn lineage(tree: EventTree, arena: std.mem.Allocator, head: NodeId) ![]const *const EventNode {
        var path: std.ArrayList(*const EventNode) = .empty;
        var walk = tree.ancestors(head);
        while (try walk.next()) |n| try path.append(arena, n);
        std.mem.reverse(*const EventNode, path.items);
        return path.items;
    }

    pub fn get(tree: EventTree, id: NodeId) !*const EventNode {
        const i = @backingInt(id);
        const n = if (i < tree.nodes.len) &tree.nodes[i] else if (i - tree.nodes.len < tree.pending.len) &tree.pending[i - tree.nodes.len] else return error.InvalidNode;
        if (n.id != id or (i == 0) != (n.kind == .session_init) or (i == 0) != (n.parent_id == null)) return error.InvalidNode;
        if (n.parent_id) |p| if (@backingInt(p) >= i) return error.InvalidParent;
        return n;
    }
};

test {
    _ = context;
    _ = task;
    _ = prompt;
    _ = @import("model_test.zig");
}

test "human input rejects only Unicode White_Space" {
    try std.testing.expect(isBlank("\t\n\x0b\x0c\r \u{85}\u{a0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}"));
    for ([_][]const u8{ " \xff", "hi\u{3000}there", "\u{200b}", "\u{feff}" }) |s| try std.testing.expect(!isBlank(s));
}

test "UTF-8 sanitization and bounding match full U+FFFD replacement at every boundary" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    try t.expectEqualStrings("plain", try sanitizeUtf8(a, "plain"));
    try t.expectEqualStrings("a\u{fffd}b", try sanitizeUtf8(a, "a\xffb"));

    var small: [10]u8 = undefined;
    try t.expectEqualStrings("a\u{fffd}b", utf8Bound(&small, "a\xffb"));
    try t.expectEqualStrings("aaaaaaa…", utf8Bound(&small, "aaaaaaaaa\xff"));
    try t.expectEqualStrings("🌐…", utf8Bound(&small, "🌐🌐🌐"));
    try t.expectEqualStrings("…", utf8Bound(small[0..3], "abcd"));
    try t.expectEqualStrings("a\u{fffd}\u{fffd}…", utf8Bound(&small, "a\x80\x80\x80\x80"));

    const cases = [_][]const u8{
        "",
        "abc",
        "\xff",
        "\x80\x80\x80\x80\x80",
        "a\xf0\x9f\x8c\x90b",
        "aa\xf0\x9f\x8c\x90\xff",
        "abc\xe2\x80",
        "界界界界",
        "🌐🌐\xff",
        "\xed\xa0\x80\xc0\xaf\xf4\x90\x80\x80",
    };
    for (cases) |input| {
        const full = try a.print("{f}", .{std.unicode.fmtUtf8(input)});
        for (3..14) |cap| {
            var buf: [14]u8 = undefined;
            const got = utf8Bound(buf[0..cap], input);
            try t.expect(got.len <= cap);
            try t.expect(std.unicode.utf8ValidateSlice(got));
            const expected = if (full.len <= cap)
                full
            else
                try a.print("{s}…", .{full[0..utf8PrefixEnd(full, cap - "…".len)]});
            try t.expectEqualStrings(expected, got);
        }
    }
}
