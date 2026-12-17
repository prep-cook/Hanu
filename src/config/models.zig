//! Static capabilities are local assertions. Remote observations never participate in startup.

const std = @import("std");
const config = @import("config.zig");
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const eq = std.mem.eql;
const Value = std.json.Value;
const Budget = config.SoftBudget;
const Price = @import("hanu_model").Price;

pub const Query = struct {
    id: ?Text = null,
    offline: bool = false,
    refresh: bool = false,
};

pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };
const transport = @import("hanu_provider").transport;
const Api = enum { responses, chat_completions, messages, unknown };
const Source = config.Target;

const Sources = struct {
    aa_slug: ?Source = null,
    context_window: ?Source = null,
    max_tokens: ?Source = null,
    context_budget: ?Source = null,
    price: ?Source = null,
    efforts: ?Source = null,
    default_effort: ?Source = null,
    api: ?Source = null,
    profile: ?Source = null,
    notes: ?Source = null,
};

pub const Entry = struct {
    aa_slug: ?Text = null,
    context_window: ?u64 = null,
    max_tokens: ?u32 = null,
    context_budget: ?Budget = null,
    price: ?Price = null,
    efforts: ?[]const Effort = null,
    default_effort: ?Effort = null,
    api: ?Api = null,
    profile: ?transport.Profile = null,
    notes: ?Text = null,
    field_sources: Sources = .{},

    fn validEffort(e: Entry, level: Effort) bool {
        return switch (e.api orelse .unknown) {
            .messages => level != .none and level != .minimal,
            .chat_completions => level == .low or level == .high or level == .max,
            else => true,
        };
    }

    fn supports(e: Entry, level: Effort) ?bool {
        if (!e.validEffort(level)) return false;
        return std.mem.findScalar(Effort, e.efforts orelse return null, level) != null;
    }

    pub fn transportApi(e: Entry) transport.Api {
        return switch (e.api orelse .unknown) {
            .unknown, .responses => .responses,
            .chat_completions => .{ .chat_completions = e.profile.? },
            .messages => .messages,
        };
    }

    pub fn selectEffort(e: Entry, level: ?Text, probe: bool) !Text {
        if (probe and e.api == .messages and level == null and (e.supports(.low) orelse true)) return "low";
        const fallback: Effort = if (e.api == .chat_completions) .high else .medium;
        const selected = if (level) |v| std.meta.stringToEnum(Effort, v) orelse return error.InvalidConfig else e.default_effort orelse fallback;
        if (!(e.supports(selected) orelse true)) {
            if (level != null) return error.UnsupportedEffort;
            std.log.warn("EffortRequired: choose --effort from {f}", .{std.json.fmt(e.efforts.?, .{})});
            return error.EffortRequired;
        }
        return @tagName(selected);
    }
};

pub const Directory = std.StringHashMapUnmanaged(Entry);

pub const validId = catalog.validId;

fn validSlug(s: Text) bool {
    if (s.len == 0 or s.len > 160 or s[0] == '-' or s[s.len - 1] == '-' or std.mem.find(u8, s, "--") != null) return false;
    for (s) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return true;
}

fn effort(v: Value) !Effort {
    if (v != .string) return error.InvalidEffort;
    return std.meta.stringToEnum(Effort, v.string) orelse error.InvalidEffort;
}

fn rate(v: Value) !u64 {
    if (v != .number_string) return error.InvalidPrice;
    const whole, const decimal = std.mem.cutScalar(u8, v.number_string, '.') orelse .{ v.number_string, "" };
    const fraction = std.mem.trimEnd(u8, decimal, "0");
    if (whole[0] == '-' or fraction.len > 9) return error.InvalidPrice;
    const units = try std.math.mul(u64, try std.fmt.parseUnsigned(u64, whole, 10), Price.scale);
    if (fraction.len == 0) return units;
    const subunits = try std.fmt.parseUnsigned(u64, fraction, 10) * std.math.pow(u64, 10, 9 - fraction.len);
    return std.math.add(u64, units, subunits);
}

const Fragment = struct {
    text: Text,
    escaped: bool = true,

    const limit = 64;

    pub fn format(f: Fragment, w: *Io.Writer) Io.Writer.Error!void {
        var text = f.text;
        var buf: [limit + "…".len]u8 = undefined;
        if (text.len > limit) {
            var end: usize = limit;
            while (text[end] & 0xc0 == 0x80) end -= 1;
            @memcpy(buf[0..end], text[0..end]);
            @memcpy(buf[end..][0.."…".len], "…");
            text = buf[0 .. end + "…".len];
        }
        if (f.escaped) return std.json.fmt(text, .{}).format(w);
        try w.print("\"{s}\"", .{text});
    }
};

pub const CatalogDiagnostic = struct {
    raw: Text,
    escaped: Text,

    fn init(a: A, comptime fmt: Text, args: anytype) !CatalogDiagnostic {
        var raw_args = args;
        inline for (0..args.len) |i| {
            if (@TypeOf(args[i]) == Fragment) raw_args[i].escaped = false;
        }
        const raw = try a.print(fmt, raw_args);
        errdefer a.free(raw);
        return .{ .raw = raw, .escaped = try a.print(fmt, args) };
    }
};

fn prices(v: Value, d: Diagnostic) !Price {
    if (v != .object) return d.invalid("price: expected an object", .{});
    var p: Price = undefined;
    var fields: usize = 0;
    inline for (.{ "input", "output", "cached_input", "cache_write" }) |key| {
        if (v.object.get(key)) |value| {
            @field(p, key) = rate(value) catch return d.invalid("price: " ++ key ++ " rate must be a nonnegative decimal with at most nine fractional digits, no exponent, and fit in u64 after scaling", .{});
            fields += 1;
        } else if (comptime eq(u8, key, "input") or eq(u8, key, "output")) {
            return d.invalid("price: missing " ++ key ++ " rate", .{});
        } else @field(p, key) = null;
    }
    if (v.object.count() != fields) return d.invalid("price: only input, output, cached_input, and cache_write are allowed", .{});
    return p;
}

fn overlay(e: *Entry, obj: Value, d: Diagnostic) !void {
    if (obj != .object) return d.invalid("entry must be an object", .{});
    var fields = obj.object.iterator();
    while (fields.next()) |pair| {
        const v = pair.value_ptr.*;
        const key = std.meta.stringToEnum(std.meta.FieldEnum(Sources), pair.key_ptr.*) orelse
            return d.invalid("unknown field {f}", .{Fragment{ .text = pair.key_ptr.* }});
        switch (key) {
            .aa_slug => e.aa_slug = if (v == .null) null else if (v == .string and validSlug(v.string)) v.string else return d.invalid("aa_slug: expected null or a lowercase slug of up to 160 characters with single interior hyphens", .{}),
            .context_window => {
                const message = "context_window: expected an unsigned 64-bit integer";
                if (v != .number_string) return d.invalid(message, .{});
                e.context_window = std.fmt.parseUnsigned(u64, v.number_string, 10) catch return d.invalid(message, .{});
            },
            .max_tokens => {
                const message = "max_tokens: expected a nonzero unsigned 32-bit integer";
                if (v != .number_string) return d.invalid(message, .{});
                const limit = std.fmt.parseUnsigned(u32, v.number_string, 10) catch return d.invalid(message, .{});
                if (limit == 0) return d.invalid(message, .{});
                e.max_tokens = limit;
            },
            .context_budget => {
                const message = "context_budget: expected an unsigned 64-bit token count or a decimal ratio between 0 and 1";
                if (v != .number_string) return d.invalid(message, .{});
                e.context_budget = Budget.parse(v.number_string) catch return d.invalid(message, .{});
            },
            .price => e.price = try prices(v, d),
            .efforts => {
                if (v != .array or v.array.items.len == 0 or v.array.items.len > 7)
                    return d.invalid("efforts: expected an array of one to seven effort levels", .{});
                const set = try d.a.alloc(Effort, v.array.items.len);
                for (v.array.items, 0..) |level, i| {
                    set[i] = effort(level) catch {
                        if (level != .string) return d.invalid("efforts: levels must be strings", .{});
                        return d.invalid("effort {f} is not a valid level", .{Fragment{ .text = level.string }});
                    };
                    if (std.mem.findScalar(Effort, set[0..i], set[i]) != null)
                        return d.invalid("efforts: duplicate level \"{t}\"", .{set[i]});
                }
                e.efforts = set;
            },
            .default_effort => e.default_effort = effort(v) catch {
                if (v != .string) return d.invalid("default_effort: expected a string", .{});
                return d.invalid("default_effort: {f} is not a valid level", .{Fragment{ .text = v.string }});
            },
            .api => e.api = (if (v == .string) std.meta.stringToEnum(Api, v.string) else null) orelse
                return d.invalid("api: expected responses, chat_completions, messages, or unknown", .{}),
            .profile => e.profile = (if (v == .string) std.meta.stringToEnum(transport.Profile, v.string) else null) orelse
                return d.invalid("profile: expected deepseek, glm, or kimi", .{}),
            .notes => e.notes = if (v == .string and catalog.clean(v.string, 1024)) v.string else return d.invalid("notes: expected a string of up to 1024 bytes without control characters", .{}),
        }
        switch (key) {
            inline else => |k| @field(e.field_sources, @tagName(k)) = d.source,
        }
    }
}

/// std.json reports DuplicateField but does not give the key. Rescan only on
/// that error, checking decoded keys in their own object (not array) scope.
fn duplicateKey(a: A, raw: Text) !?Text {
    const Frame = struct { keys: ?std.StringHashMapUnmanaged(void), want_key: bool = true };
    var stack: std.ArrayList(Frame) = .empty;
    var scanner = std.json.Scanner.initCompleteInput(a, raw);
    defer scanner.deinit();
    while (true) {
        const token = try scanner.peekNextTokenType();
        if (stack.items.len != 0) {
            const frame = &stack.items[stack.items.len - 1];
            if (frame.keys) |*keys| {
                if (frame.want_key and token == .string) {
                    const key = (try scanner.nextAlloc(a, .alloc_always)).allocated_string;
                    if ((try keys.getOrPut(a, key)).found_existing) return key;
                    frame.want_key = false;
                    continue;
                }
                frame.want_key = true;
            }
        }
        switch (token) {
            .object_begin, .array_begin => {
                _ = try scanner.next();
                try stack.append(a, .{ .keys = if (token == .object_begin) .empty else null });
            },
            .object_end, .array_end => {
                _ = try scanner.next();
                _ = stack.pop();
            },
            .end_of_document => return null,
            else => try scanner.skipValue(),
        }
    }
}

const filename = "models.json";
const project_dir = ".hanu";
const project_file = project_dir ++ "/" ++ filename;
const file_limit = 256 * 1024;

fn readFile(d: Diagnostic, io: Io, project: Io.Dir, path: files.Path) !Text {
    var reason: ?Text = null;
    const dir = files.directory(io, project, path, false, &reason) catch |err| return d.readFailure(err, reason orelse switch (err) {
        error.AccessDenied => "permission denied opening catalog directory",
        error.SymLinkLoop => "catalog directory must not be a symbolic link",
        error.NotDir => "a catalog path component is not a directory or is a symbolic link",
        else => null,
    });
    defer dir.close(io);
    const access: files.Access = if (d.source == .user) .user else .project;
    const raw = files.read(d.a, io, dir, filename, access, file_limit, &reason) catch |err| return d.readFailure(err, reason orelse switch (err) {
        error.AccessDenied => "permission denied reading file",
        error.SymLinkLoop => "file must not be a symbolic link",
        error.FileTooLarge => "file exceeds 256 KiB",
        error.FileChanged => "file changed while being read",
        else => null,
    });
    files.checkDir(io, dir, access, &reason) catch |err| return d.readFailure(err, reason);
    return raw;
}

fn loadFile(d: Diagnostic, io: Io, project: Io.Dir, path: files.Path, dir: *Directory, staged: ?Text) !void {
    const a = d.a;
    const raw = staged orelse try readFile(d, io, project, path);
    if (raw.len > file_limit) return d.invalid("file exceeds 256 KiB", .{});
    var scanner = std.json.Scanner.initCompleteInput(a, raw);
    defer scanner.deinit();
    var pos: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&pos);
    const root = std.json.parseFromTokenSourceLeaky(Value, a, &scanner, .{ .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return err;
        if (d.out == null) return error.InvalidModelsCatalog;
        if (err == error.DuplicateField) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            if (duplicateKey(scratch.allocator(), raw) catch null) |key|
                return d.invalid("duplicate key {f}", .{Fragment{ .text = key }});
            return d.invalid("duplicate key at line {d}", .{pos.getLine()});
        }
        return d.invalid("not valid JSON at line {d}", .{pos.getLine()});
    };
    const keys = "top level must have exactly \"version\" and \"models\"";
    if (root != .object or root.object.count() != 2) return d.invalid(keys, .{});
    const version = root.object.get("version") orelse return d.invalid(keys, .{});
    const entries = root.object.get("models") orelse return d.invalid(keys, .{});
    if (version != .number_string or !eq(u8, version.number_string, "1")) return d.invalid("version must be 1", .{});
    if (entries != .object) return d.invalid("models must be an object", .{});
    if (entries.object.count() > 1024) return d.invalid("models must have at most 1024 entries", .{});
    var it = entries.object.iterator();
    while (it.next()) |p| {
        const id = p.key_ptr.*;
        if (!validId(id)) return d.invalid("model id {f} is not allowed", .{Fragment{ .text = id }});
        const stored = try dir.getOrPut(a, id);
        if (!stored.found_existing) stored.value_ptr.* = .{};
        var entry = d;
        entry.model = id;
        try overlay(stored.value_ptr, p.value_ptr.*, entry);
    }
}

const Diagnostic = struct {
    a: A,
    user: ?files.Path,
    home: Text,
    out: ?*?CatalogDiagnostic,
    source: Source = .project,
    related: ?Source = null,
    model: ?Text = null,

    fn userFile(d: Diagnostic) !Text {
        const user = d.user.?;
        const path = try Io.Dir.path.join(d.a, &.{ user.root, user.relative, filename });
        if (d.home.len != 0) {
            const prefix = std.mem.trimEnd(u8, d.home, "/");
            if (std.mem.cutPrefix(u8, path, prefix)) |suffix| {
                if (std.mem.startsWith(u8, suffix, "/")) return d.a.print("~/{s}", .{std.mem.trimStart(u8, suffix, "/")});
            }
        }
        return path;
    }

    fn invalid(d: Diagnostic, comptime fmt: Text, args: anytype) error{InvalidModelsCatalog} {
        if (d.out) |out| {
            const both = d.related != null and d.related.? != d.source;
            const path = if (both or d.source == .user) d.userFile() catch return error.InvalidModelsCatalog else project_file;
            const paths = .{ path, if (both) " and " ++ project_file else "" };
            const prefix = "invalid models catalog {s}{s}: ";
            out.* = if (d.model) |id|
                CatalogDiagnostic.init(d.a, prefix ++ "model {f}: " ++ fmt, paths ++ .{Fragment{ .text = id }} ++ args) catch null
            else
                CatalogDiagnostic.init(d.a, prefix ++ fmt, paths ++ args) catch null;
        }
        return error.InvalidModelsCatalog;
    }

    fn conflict(d: Diagnostic, source: Source, related: ?Source, comptime fmt: Text, args: anytype) error{InvalidModelsCatalog} {
        var at = d;
        at.source = source;
        at.related = related;
        return at.invalid(fmt, args);
    }

    fn readFailure(d: Diagnostic, err: anyerror, reason: ?Text) error{ FileNotFound, OutOfMemory, InvalidModelsCatalog } {
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.OutOfMemory => error.OutOfMemory,
            else => if (reason) |msg| d.invalid("{s}", .{msg}) else d.invalid("cannot read catalog ({t})", .{err}),
        };
    }
};

const Staged = struct { target: Source, bytes: Text };

/// Capture the API before project fields overwrite the user catalog. Incomplete
/// user entries may be valid after the merge, but cannot authorize a saved key.
pub const Selection = struct {
    id: Text,
    detail: ?Text,
    api: ?transport.Api = null,

    fn capture(s: *Selection, dir: Directory) void {
        const target = if (s.detail) |id| dir.get(id) else null;
        const entry = target orelse dir.get(s.id) orelse Entry{};
        if ((entry.api == .chat_completions) != (entry.profile != null)) return;
        s.api = entry.transportApi();
    }
};

pub fn loadDirectory(a: A, io: Io, project: Io.Dir, user: ?files.Path, home: Text, diagnostic: ?*?CatalogDiagnostic, staged: ?Staged, trusted: ?*Selection) !Directory {
    var d: Diagnostic = .{ .a = a, .user = user, .home = home, .out = diagnostic };
    var dir: Directory = .empty;
    for ([_]Source{ .user, .project }) |source| {
        if (source == .project) {
            if (trusted) |selection| selection.capture(dir);
        }
        d.source = source;
        const path = if (source == .user) user orelse continue else files.Path{ .relative = project_dir };
        const bytes = if (staged != null and staged.?.target == source) staged.?.bytes else null;
        loadFile(d, io, project, path, &dir, bytes) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
    }
    var it = dir.iterator();
    while (it.next()) |pair| {
        d.model = pair.key_ptr.*;
        const e = pair.value_ptr;
        const src = e.field_sources;
        if (e.api == .chat_completions and e.profile == null)
            return d.conflict(src.api.?, null, "api chat_completions needs a profile", .{});
        if (e.profile != null and e.api != .chat_completions)
            return d.conflict(src.profile.?, src.api, "profile requires api chat_completions", .{});
        if (e.max_tokens != null and e.api != .messages)
            return d.conflict(src.max_tokens.?, src.api, "max_tokens requires api messages", .{});
        for (e.efforts orelse &.{}) |level| {
            if (!e.validEffort(level))
                return d.conflict(src.efforts.?, src.api, "effort \"{t}\" is not valid for api {t}", .{ level, e.api.? });
        }
        if (e.default_effort) |level| {
            if (!e.validEffort(level))
                return d.conflict(src.default_effort.?, src.api, "default_effort \"{t}\" is not valid for api {t}", .{ level, e.api.? });
            if (!(e.supports(level) orelse true))
                return d.conflict(src.default_effort.?, src.efforts, "default_effort \"{t}\" is not in its efforts", .{level});
        }
    }
    return dir;
}

const catalog = @import("hanu_provider").catalog;
const cache = @import("cache.zig");

fn family(entry: Entry, id: Text, buf: *[256]u8) ?Text {
    if (entry.field_sources.aa_slug != null) return entry.aa_slug;
    if (id.len > buf.len) return null;
    for (id, 0..) |b, i| buf[i] = if (b == '.') '-' else std.ascii.toLower(b);
    return if (validSlug(buf[0..id.len])) buf[0..id.len] else null;
}

fn namedLevel(name: Text) ?Effort {
    const prefix = std.mem.cutSuffix(u8, std.mem.trimEnd(u8, name, " \t"), ")") orelse return null;
    const pair = std.mem.cutLast(u8, prefix, "(") orelse return null;
    const word = std.mem.trim(u8, pair[1], " \t");
    if (std.ascii.eqlIgnoreCase(word, "non-reasoning")) return .none;
    for (std.enums.values(Effort)) |level| if (std.ascii.eqlIgnoreCase(word, @tagName(level))) return level;
    return null;
}

const Matched = struct {
    level: ?Effort,
    supported: ?bool,
    ambiguous: bool = false,
    metrics: *const catalog.Variant,

    fn less(_: void, x: Matched, y: Matched) bool {
        if (x.level != y.level) return if (x.level) |l| y.level == null or @backingInt(l) < @backingInt(y.level.?) else false;
        const order = std.mem.order(u8, x.metrics.slug, y.metrics.slug);
        return if (order == .eq) std.mem.lessThan(u8, x.metrics.name, y.metrics.name) else order == .lt;
    }
};

const Index = std.StringHashMapUnmanaged(std.ArrayList(*const catalog.Variant));

fn indexAA(a: A, rows: []const catalog.Variant) !Index {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var index: Index = .empty;
    for (rows) |*row| {
        const complete = try std.json.Stringify.valueAlloc(a, row.*, .{});
        if ((try seen.getOrPut(a, complete)).found_existing) continue;
        const group = try index.getOrPut(a, try std.ascii.allocLowerString(a, row.slug));
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(a, row);
    }
    return index;
}

const Match = struct {
    variants: []const Matched = &.{},
    conflict: bool = false,
    ambiguous: bool = false,
};

fn match(a: A, index: Index, key: Text, entry: Entry) !Match {
    var result: Match = .{};
    var rows: std.ArrayList(Matched) = .empty;
    var counts: [8]u16 = @splat(0);
    var creator: ?Text = null;
    var different_creators = false;
    // Exact lookups only. Never strip a supposed model or effort suffix from the gateway ID.
    for ([_]Text{ "", "none", "minimal", "low", "medium", "high", "xhigh", "max", "non-reasoning" }) |suffix| {
        var buf: [192]u8 = undefined;
        const slug = if (suffix.len == 0) key else try std.fmt.bufPrint(&buf, "{s}-{s}", .{ key, suffix });
        const candidates = index.get(slug) orelse continue;
        const by_slug = if (eq(u8, suffix, "non-reasoning")) Effort.none else std.meta.stringToEnum(Effort, suffix);
        for (candidates.items) |row| {
            const by_name = namedLevel(row.name);
            if (by_slug != null and by_name != null and by_slug != by_name) {
                result.conflict = true;
                continue;
            }
            if (row.creator) |c| {
                if (creator) |prior| if (!eq(u8, prior, c)) {
                    different_creators = true;
                };
                creator = c;
            }
            const level = by_name orelse by_slug;
            counts[if (level) |v| @backingInt(v) else 7] += 1;
            try rows.append(a, .{
                .level = level,
                .supported = if (level) |v| entry.supports(v) else null,
                .metrics = row,
            });
        }
    }
    for (rows.items) |*row| {
        row.ambiguous = different_creators or counts[if (row.level) |v| @backingInt(v) else 7] > 1;
        result.ambiguous = result.ambiguous or row.ambiguous;
    }
    std.mem.sort(Matched, rows.items, {}, Matched.less);
    result.variants = rows.items;
    return result;
}

const Observation = struct { row: ?catalog.Model = null, at: ?i64 = null, detail: bool = false };

pub const Row = struct {
    id: Text,
    availability: enum { listed, detail, stale, configured_only, not_listed },
    owned_by: ?Text,
    created: ?u64,
    max_input_tokens: ?u64,
    max_tokens: ?u64,
    api: ?Api,
    profile: ?transport.Profile,
    context_window: ?u64,
    context_budget: ?Value,
    price: ?Price,
    efforts: ?[]const Effort,
    default_effort: ?Effort,
    notes: ?Text,
    field_sources: Sources,
    aa_slug: ?Text,
    match_source: enum { disabled, manual, normalized, unmatched, unavailable },
    variants: []const Matched,
    conflict: bool,
    ambiguous: bool,

    pub fn jsonStringify(row: Row, j: *std.json.Stringify) !void {
        try j.beginObject();
        inline for (@typeInfo(Row).@"struct".field_names) |field| {
            const is_price = comptime eq(u8, field, "price");
            if (!is_price or row.price != null) {
                try j.objectField(field);
                try j.write(@field(row, field));
            }
        }
        try j.endObject();
    }
};

fn budgetNumber(a: A, b: Budget) !Value {
    return .{ .number_string = switch (b) {
        .tokens => |n| try a.print("{d}", .{n}),
        .off => "0",
        .ratio => |r| try a.print("0.{s}", .{r}),
    } };
}

fn listRows(a: A, dir: Directory, res: Result) ![]const Row {
    const known = res.known;
    const now = res.now;
    const index = try indexAA(a, res.aa.variants);
    var rows: std.ArrayList(Row) = .empty;
    for (known.keys(), known.values()) |id, observed| {
        const e = dir.get(id) orelse Entry{};
        var buf: [256]u8 = undefined;
        const key = if (family(e, id, &buf)) |k| try a.dupe(u8, k) else null;
        const m = if (key) |k| try match(a, index, k, e) else Match{};
        try rows.append(a, .{
            .id = id,
            .availability = if (observed.row == null) (if (cache.fresh(now, res.gateway.listTime(), cache.gateway_ttl)) .not_listed else .configured_only) else if (!cache.fresh(now, observed.at, cache.gateway_ttl)) .stale else if (observed.detail) .detail else .listed,
            .owned_by = if (observed.row) |r| r.owned_by else null,
            .created = if (observed.row) |r| r.created else null,
            .max_input_tokens = if (observed.row) |r| r.max_input_tokens else null,
            .max_tokens = if (e.max_tokens) |limit| limit else if (observed.row) |r| r.max_tokens else null,
            .api = e.api,
            .profile = e.profile,
            .context_window = e.context_window,
            .context_budget = if (e.context_budget) |b| try budgetNumber(a, b) else null,
            .price = e.price,
            .efforts = e.efforts,
            .default_effort = e.default_effort,
            .notes = e.notes,
            .field_sources = e.field_sources,
            .aa_slug = key,
            .match_source = if (e.field_sources.aa_slug != null and key == null) .disabled else if (res.aa.fetched_at == null) .unavailable else if (m.variants.len == 0) .unmatched else if (e.aa_slug != null) .manual else .normalized,
            .variants = m.variants,
            .conflict = m.conflict,
            .ambiguous = m.ambiguous,
        });
    }
    const Order = struct {
        fn less(_: void, x: Row, y: Row) bool {
            if (x.availability != y.availability) return @backingInt(x.availability) < @backingInt(y.availability);
            return std.mem.lessThan(u8, x.id, y.id);
        }
    };
    std.mem.sort(Row, rows.items, {}, Order.less);
    return rows.items;
}

fn label(v: anytype) Text {
    return if (v) |x| @tagName(x) else "?";
}

fn metric(w: *Io.Writer, n: ?f64) !void {
    if (n) |v| try w.print(" {d}", .{v}) else try w.writeAll(" ?");
}

/// The AA benchmark rows behind one model, as `hanu model show` prints them.
pub fn writeBenchmarks(w: *Io.Writer, row: Row) !void {
    if (row.variants.len == 0) return;
    try w.writeAll("AA benchmark (not billing): level supported IQ Eng Coding Agentic USD/task in out hit write (USD/M) tok/s TTFT-s first-answer-s slug\n");
    for (row.variants) |v| {
        const r = v.metrics;
        try w.print("  {s} {s}", .{ label(v.level), if (v.supported) |b| if (b) "yes" else "no" else "?" });
        for ([_]?f64{ r.iq, r.engineering, r.coding, r.agentic, r.usd_per_task, r.input, r.output, r.cache_hit, r.cache_write, r.tokens_per_s, r.ttft_s, r.first_answer_s }) |n| try metric(w, n);
        try w.print(" {s} {s}{s}\n", .{ r.slug, r.creator orelse "?", if (v.ambiguous) " ambiguous" else "" });
    }
}

pub const Input = struct {
    path: ?files.Path,
    base: Text,
    headers: []const std.http.Header,
    user_agent: Text,
    aa_url: Text = catalog.aa_url,
    api: transport.Api = .responses,
    gateway_key: Text,
    aa_key: Text,
    query: Query,
    directory: Directory,
};

const Known = std.StringArrayHashMapUnmanaged(Observation);

pub const Result = struct {
    gateway: cache.Gateway,
    aa: cache.Analysis,
    known: Known,
    now: i64,
    gateway_status: cache.Status,
    aa_status: cache.Status,
    warnings: []const cache.Warning,
};

fn seconds(io: Io) i64 {
    return @divFloor(Io.Clock.real.now(io).toMilliseconds(), 1000);
}

// A complete list is the baseline. On clock rollback prefer usable observations
// over future ones; equal seconds favor the detail (list refresh clears details).
fn preferDetail(now: i64, list: ?i64, detail: i64) bool {
    const stamp = list orelse return true;
    if ((stamp <= now) != (detail <= now)) return detail <= now;
    return detail >= stamp;
}

const Plan = struct {
    known: Known = .empty,
    at: ?i64,
    gateway: cache.Fetch,
    aa: cache.Fetch,
};

fn plan(a: A, in: Input, g: cache.Gateway, aa: cache.Analysis, now: i64, blocked: ?cache.Reason) !Plan {
    const q = in.query;
    var known: Known = .empty;
    if (q.id) |id| {
        if (in.directory.contains(id)) try known.put(a, id, .{});
    } else {
        var ids = in.directory.keyIterator();
        while (ids.next()) |id| try known.put(a, id.*, .{});
    }
    if (g.list) |list| for (list.rows) |item| {
        if (q.id) |id| if (!eq(u8, id, item.id)) continue;
        try known.put(a, item.id, .{ .row = item, .at = list.fetched_at });
    };
    var latest: ?i64 = null;
    for (g.details) |d| {
        if (q.id) |id| if (!eq(u8, id, d.id)) continue;
        if (!preferDetail(now, g.listTime(), d.fetched_at)) continue;
        try known.put(a, d.id, .{ .row = d.row, .at = d.fetched_at, .detail = true });
        if (preferDetail(now, latest, d.fetched_at)) latest = d.fetched_at;
    }
    const at = if (q.id) |id| (known.get(id) orelse Observation{}).at else g.listTime();
    var buf: [256]u8 = undefined;
    const candidate = for (known.keys()) |id| {
        if (family(in.directory.get(id) orelse .{}, id, &buf) != null) break true;
    } else false;
    return .{
        .known = known,
        .at = at orelse g.listTime() orelse latest,
        .gateway = cache.schedule(g, now, at, cache.gateway_ttl, q.refresh, in.gateway_key.len != 0, blocked),
        .aa = if (candidate) cache.schedule(aa, now, aa.fetched_at, cache.aa_ttl, q.refresh, in.aa_key.len != 0, blocked) else .skip,
    };
}

pub fn collect(a: A, io: Io, in: Input) !Result {
    const q = in.query;
    const key = try cache.baseKey(a, in.base);
    var tx: cache.Transaction = .{};
    defer tx.deinit(io);
    tx.load(a, io, in.path);
    var warnings: std.ArrayList(cache.Warning) = .empty;
    var blocked: ?cache.Reason = if (q.offline) .offline else null;
    var g = cache.visible(tx.disk, key);
    var work = try plan(a, in, g, tx.disk.aa, seconds(io), blocked);
    if (work.gateway == .get or work.aa == .get) {
        tx.prepare(a, io, in.path) catch |err| {
            const busy = err == error.WouldBlock;
            try warnings.append(a, if (busy) .refresh_in_progress else .cache_unavailable);
            const old = cache.visible(tx.disk, key);
            if (busy) blocked = .refresh_in_progress else if (!q.refresh and (old.list != null or old.details.len != 0 or tx.disk.aa.fetched_at != null)) blocked = .cache_unavailable;
        };
        g = cache.visible(tx.disk, key);
        work = try plan(a, in, g, tx.disk.aa, seconds(io), blocked);
    }
    if (tx.invalid) try warnings.append(a, .cache_invalid);
    var dirty = false;
    const gateway = work.gateway;
    var gr = gateway.reason();
    if (gateway == .get) {
        config.auth.warnHttp(in.base, in.gateway_key, in.headers);
        var failure: catalog.Failure = .{};
        if (catalog.gateway(a, io, in.base, q.id, .{ .api = in.api, .key = in.gateway_key, .headers = in.headers }, in.user_agent, &failure)) |rows| {
            const at = seconds(io);
            if (q.id != null) try g.upsert(a, rows[0], at) else g = .{ .base_key = key, .list = .{ .fetched_at = at, .rows = rows } };
            g.reason = null;
            g.retry_at = 0;
            work = try plan(a, in, g, tx.disk.aa, at, blocked);
            dirty = true;
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            if (failure.status == 404 and q.id != null) {
                gr = .detail_unavailable;
            } else {
                cache.failed(&g, seconds(io), failure);
                gr = g.reason;
                dirty = tx.disk.gateway == null or eq(u8, tx.disk.gateway.?.base_key, key);
            }
        }
        if (dirty) tx.disk.gateway = g;
    }
    const aa = &tx.disk.aa;
    var ar = work.aa.reason();
    if (work.aa == .get) {
        var failure: catalog.Failure = .{};
        if (catalog.artificialAnalysis(a, io, in.aa_url, in.aa_key, in.user_agent, &failure)) |data| {
            aa.* = .{ .fetched_at = seconds(io), .variants = data.variants, .pages = data.pages };
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            cache.failed(aa, seconds(io), failure);
            ar = aa.reason;
        }
        dirty = true;
    }
    if (dirty) tx.publish(a, io) catch try warnings.append(a, .cache_write_failed);
    const now = seconds(io);
    return .{
        .gateway = g,
        .aa = aa.*,
        .known = work.known,
        .now = now,
        .warnings = warnings.items,
        .gateway_status = cache.status(now, work.at, cache.gateway_ttl, gr, gr != null and (q.refresh or gateway == .get)),
        .aa_status = cache.status(now, aa.fetched_at, cache.aa_ttl, ar, ar != null and (q.refresh or work.aa == .get)),
    };
}

pub const Freshness = struct { gateway: cache.Status, aa: cache.Status };

pub const Report = struct {
    query: ?Text,
    rows: []const Row,
    sources: Freshness,
    warnings: []const cache.Warning,
    problem: ?Text,

    /// 77 when only a credential is missing, 1 for any other problem.
    pub fn code(r: Report) u8 {
        const err = r.problem orelse return 0;
        return if (eq(u8, err, "MissingCredential")) 77 else 1;
    }

    /// The versioned envelope scripts read; `models` holds the selected rows and columns.
    pub fn writeJson(r: Report, w: *Io.Writer, rows: anytype) !void {
        try std.json.Stringify.value(.{
            .version = 1,
            .query = r.query,
            .sources = r.sources,
            .models = rows,
            .warnings = r.warnings,
            .@"error" = r.problem,
        }, .{}, w);
        try w.writeByte('\n');
    }

    /// Freshness of both sources and any cache warnings, one per line.
    pub fn writeSources(r: Report, w: *Io.Writer) !void {
        inline for (.{ "gateway", "aa" }) |name| {
            const st = @field(r.sources, name);
            try w.print("{s}={t} age_s={?d} fetched_at={?d} refresh_failed={} reason={s}\n", .{ name, st.state, st.age_s, st.fetched_at, st.refresh_failed, label(st.reason) });
        }
        for (r.warnings) |warn| try w.print("warning: {t}\n", .{warn});
    }
};

pub fn report(a: A, io: Io, cfg: config.Config, env: *const std.process.Environ.Map, q: Query, user_agent: Text, lookup: ?config.auth.Lookup) !Report {
    const res = try collect(a, io, .{
        .path = cfg.cache_dir,
        .base = cfg.urls.base,
        .api = cfg.api,
        .headers = cfg.settings.extra_headers,
        .user_agent = user_agent,
        .gateway_key = if (q.offline) "" else (try config.auth.load(a, io, cfg, env, lookup)).key,
        .aa_key = if (q.offline) "" else env.get(cfg.settings.aa_api_key_env) orelse "",
        .query = q,
        .directory = cfg.directory,
    });
    const rows = try listRows(a, cfg.directory, res);
    const sources: Freshness = .{ .gateway = res.gateway_status, .aa = res.aa_status };
    const problem: ?Text = if (rows.len != 0 or (q.id == null and res.gateway.list != null))
        null
    else if (q.offline)
        "OfflineMiss"
    else if (sources.gateway.reason != .missing_key)
        "CatalogUnavailable"
    else if (cache.fresh(res.now, res.gateway.listTime(), cache.gateway_ttl))
        "ModelNotFound"
    else
        "MissingCredential";
    return .{ .query = q.id, .rows = rows, .sources = sources, .warnings = res.warnings, .problem = problem };
}

test "AA exact families, non-reasoning alias, conflicts, duplicates and support" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const index = try indexAA(a, &.{
        .{ .slug = "gpt-6-1-sol-mini", .name = "Sol Mini" },
        .{ .slug = "gpt-6-1-sol-mini-high", .name = "Sol Mini (High)" },
        .{ .slug = "gpt-6-1-sol-preview", .name = "Sol Preview" },
        .{ .slug = "gpt-6-1-terra-non-reasoning", .name = "GPT-6.1 Terra" },
        .{ .slug = "gpt-6-3-astra", .name = "Astra (Max)", .iq = 64 },
        .{ .slug = "gpt-6-3-astra", .name = "Astra (Max)", .iq = 64 },
        .{ .slug = "gpt-6-3-astra-low", .name = "Astra (Low)", .iq = 43 },
        .{ .slug = "gpt-6-3-astra-high", .name = "Astra (LOW)" },
        .{ .slug = "other", .name = "Other (Max) Preview" },
        .{ .slug = "other-low", .name = "Other (Low)", .iq = 1 },
        .{ .slug = "other-low", .name = "Other (Low)", .iq = 2 },
        .{ .slug = "cross", .name = "Cross", .creator = "one" },
        .{ .slug = "cross-none", .name = "Cross (None)", .creator = "two" },
    });
    try t.expectEqual(0, (try match(a, index, "gpt-6-1-sol", .{})).variants.len);
    const terra = try match(a, index, "gpt-6-1-terra", .{});
    try t.expectEqual(1, terra.variants.len);
    try t.expect(terra.variants[0].level == .none and terra.variants[0].supported == null);
    try t.expect(namedLevel("Terra (Non-reasoning)") == .none);
    var buf: [256]u8 = undefined;
    const astra = try match(a, index, family(.{}, "GPT-6.3-Astra", &buf).?, .{ .efforts = &.{.low} });
    try t.expect(astra.conflict and !astra.ambiguous);
    try t.expectEqual(2, astra.variants.len);
    try t.expect(astra.variants[0].level == .low and astra.variants[0].supported.?);
    try t.expect(astra.variants[1].level == .max and !astra.variants[1].supported.?);
    try t.expect(family(.{}, "vendor/gpt-6.3-astra", &buf) == null);
    const other = try match(a, index, "other", .{});
    try t.expect(other.ambiguous and other.variants.len == 3 and other.variants[2].level == null);
    try t.expect((try match(a, index, "cross", .{})).ambiguous);
}
