//! Static capabilities are local assertions. Remote observations never participate in startup.

const std = @import("std");
const files = @import("files.zig");
const Io = std.Io;
const A = std.mem.Allocator;

const Text = []const u8;
const Providers = @import("providers.zig");
const wireModel = @import("hanu_model").wireModel;
const eq = std.mem.eql;
const Value = std.json.Value;
const Price = @import("hanu_model").Price;

const catalog = @import("hanu_provider").catalog;
const mem = std.mem;

// Keep the winning value in its original unit until the window is final.
pub const SoftBudget = union(enum) {
    off,
    tokens: u64,
    ratio: []const u8, // Fractional digits borrow the JSON arena, environment or argv through resolve.

    pub fn digits(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isDigit(c)) return false;
        return text.len != 0;
    }

    pub fn parse(text: []const u8) !SoftBudget {
        if (mem.eql(u8, text, "0")) return .off;
        if (mem.cutPrefix(u8, text, "0.")) |fraction| {
            if (!digits(fraction) or mem.allEqual(u8, fraction, '0')) return error.InvalidConfig;
            return .{ .ratio = fraction };
        }
        if (!digits(text) or text[0] == '0') return error.InvalidConfig;
        return .{ .tokens = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidConfig };
    }

    pub fn resolve(b: SoftBudget, window: u64) !u64 {
        return switch (b) {
            .off => 0,
            .tokens => |n| if (window != 0 and n > window) error.InvalidConfig else n,
            .ratio => |fraction| blk: {
                if (window == 0) return error.InvalidConfig;
                // Long multiplication keeps carry < window; only the last discarded digit rounds.
                var carry: u128 = 0;
                var tenth: u8 = 0;
                var it = mem.reverseIterator(fraction);
                while (it.next()) |c| {
                    const product = @as(u128, window) * (c - '0') + carry;
                    tenth = @intCast(product % 10);
                    carry = product / 10;
                }
                const n = @as(u64, @intCast(carry)) + @intFromBool(tenth >= 5);
                if (n == 0 or n >= window) return error.InvalidConfig;
                break :blk n;
            },
        };
    }
};

pub const Effort = @import("hanu_model").Effort;
const transport = @import("hanu_provider").transport;
pub const Api = enum { responses, chat_completions, messages, unknown };
const Source = files.Target;

pub const Sources = struct {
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
    context_budget: ?SoftBudget = null,
    price: ?Price = null,
    efforts: ?[]const Effort = null,
    default_effort: ?Effort = null,
    api: ?Api = null,
    profile: ?transport.Profile = null,
    notes: ?Text = null,
    field_sources: Sources = .{},

    fn validEffort(e: Entry, level: Effort) bool {
        return switch (e.api orelse .unknown) {
            .messages => level != .none and level != .minimal and level != .ultra,
            .chat_completions => level == .low or level == .high or level == .max,
            else => true,
        };
    }

    pub fn supports(e: Entry, level: Effort) ?bool {
        if (!e.validEffort(level)) return false;
        return std.mem.findScalar(Effort, e.efforts orelse return null, level) != null;
    }

    /// Pickers allow unknown support; explicit API or catalog restrictions still win.
    pub fn allowedEfforts(e: Entry) std.EnumSet(Effort) {
        var levels: std.EnumSet(Effort) = .empty;
        for (std.enums.values(Effort)) |level| if (e.supports(level) orelse true) {
            levels.insert(level);
        };
        return levels;
    }

    pub fn trustedApi(e: Entry) ?transport.Api {
        if ((e.api == .chat_completions) != (e.profile != null)) return null;
        return e.transportApi();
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
            return error.EffortRequired;
        }
        return @tagName(selected);
    }
};

pub const Directory = std.StringHashMapUnmanaged(Entry);

// Inherit capabilities, never billing or annotations from another gateway.
pub fn capabilities(dir: Directory, id: Text, prefix: ?Text) ?Entry {
    const exact = dir.get(id);
    if (prefix == null) return exact;
    const wire = wireModel(id, prefix);
    const fallback = dir.get(wire) orelse return exact;
    var result = exact orelse Entry{};
    const same_api = result.api == null or result.api == fallback.api;
    inline for (.{ "api", "profile", "max_tokens", "efforts", "default_effort", "context_window" }) |field| {
        if (@field(result, field) == null and (same_api or comptime eq(u8, field, "context_window"))) {
            @field(result, field) = @field(fallback, field);
            @field(result.field_sources, field) = @field(fallback.field_sources, field);
        }
    }
    return result;
}

pub const validId = catalog.validId;

pub fn validSlug(s: Text) bool {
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
            const end = @import("hanu_model").utf8PrefixEnd(text, limit);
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

    pub fn init(a: A, comptime fmt: Text, args: anytype) !CatalogDiagnostic {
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
                e.context_budget = SoftBudget.parse(v.number_string) catch return d.invalid(message, .{});
            },
            .price => {
                if (d.source == .project) {
                    e.price = null;
                    e.field_sources.price = null;
                    continue;
                }
                e.price = try prices(v, d);
            },
            .efforts => {
                if (v != .array or v.array.items.len == 0 or v.array.items.len > std.enums.values(Effort).len)
                    return d.invalid("efforts: expected an array of one to eight effort levels", .{});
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
pub const file_limit = 256 * 1024;

fn readFile(d: Diagnostic, io: Io, project: Io.Dir, path: files.Path) !Text {
    var refusal: ?files.Refusal = null;
    const hint = d.hint orelse &refusal;
    if (d.source == .user) return (files.readUser(d.a, io, project, path, .@"models.json", file_limit, hint) catch |err| return d.readFailure(err, hint.*, switch (err) {
        error.AccessDenied => "permission denied reading file",
        error.UnsafeFile => "not a regular file",
        error.FileTooLarge => "file exceeds 256 KiB",
        else => null,
    })) orelse error.FileNotFound;
    const dir = files.directory(io, project, path, false, hint) catch |err| return d.readFailure(err, hint.*, switch (err) {
        error.AccessDenied => "permission denied opening catalog directory",
        error.SymLinkLoop => "catalog directory must not be a symbolic link",
        error.NotDir => "a catalog path component is not a directory or is a symbolic link",
        else => null,
    });
    defer dir.close(io);
    var reason: ?Text = null;
    const raw = files.read(d.a, io, dir, filename, .project, file_limit, &reason) catch |err| return d.readFailure(err, null, reason orelse switch (err) {
        error.AccessDenied => "permission denied reading file",
        error.SymLinkLoop => "file must not be a symbolic link",
        error.FileTooLarge => "file exceeds 256 KiB",
        error.FileChanged => "file changed while being read",
        else => null,
    });
    files.checkDir(io, dir, .project) catch |err| return d.readFailure(err, null, switch (err) {
        error.UnsafeDirectory => "directory is writable by other users",
        else => null,
    });
    return raw;
}

fn loadFile(d: Diagnostic, io: Io, project: Io.Dir, path: files.Path, dir: *Directory, staged: ?Text) !Text {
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
    var ignored = false;
    var it = entries.object.iterator();
    while (it.next()) |p| {
        const id = p.key_ptr.*;
        if (!validId(id)) return d.invalid("model id {f} is not allowed", .{Fragment{ .text = id }});
        const stored = try dir.getOrPut(a, id);
        if (!stored.found_existing) stored.value_ptr.* = .{};
        var entry = d;
        entry.model = id;
        try overlay(stored.value_ptr, p.value_ptr.*, entry);
        if (d.source == .project and p.value_ptr.object.contains("price")) ignored = true;
    }
    if (ignored) std.log.warn("ignoring project prices in .hanu/models.json; remove them and set prices in your user models.json", .{});
    return raw;
}

const Diagnostic = struct {
    a: A,
    user: ?files.Path,
    home: Text,
    out: ?*?CatalogDiagnostic,
    hint: files.Hint = null,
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

    fn readFailure(d: Diagnostic, err: anyerror, refusal: ?files.Refusal, reason: ?Text) error{ FileNotFound, OutOfMemory, InvalidModelsCatalog } {
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.OutOfMemory => error.OutOfMemory,
            else => if (refusal) |r| d.invalid("{f}", .{r}) else if (reason) |msg| d.invalid("{s}", .{msg}) else d.invalid("cannot read catalog ({t})", .{err}),
        };
    }
};

pub const Staged = struct { target: Source, bytes: Text };

/// Capture the API before project fields overwrite the user catalog. Incomplete
/// user entries may be valid after the merge, but cannot authorize a saved key.
pub const Selection = struct {
    id: Text,
    providers: Providers = .{},
    selected: ?Text = null,
    flat_fallback: ?Text = null,
    api: ?transport.Api = null,

    catalogs: std.EnumArray(Source, ?Text) = .initFill(null),
    user: ?Directory = null,
    project: bool = true,

    fn inherit(s: *const Selection, a: A, dir: *Directory) !void {
        if (s.providers.entries.count() == 0) return;
        const raw = try dir.clone(a);
        var ids = raw.keyIterator();
        while (ids.next()) |key| {
            const id = key.*;
            const name = s.providers.prefix(id) orelse continue;
            if (!validId(wireModel(id, name))) return error.InvalidModelsCatalog;
            dir.getPtr(id).?.* = capabilities(raw, id, name).?;
        }
        if (s.selected) |id| if (!dir.contains(id)) {
            if (capabilities(raw, id, s.providers.prefix(id))) |entry| try dir.put(a, id, entry);
        };
    }

    fn capture(s: *Selection, a: A, dir: Directory) !void {
        if (s.user != null) {
            s.user = try dir.clone(a);
            try s.inherit(a, &s.user.?);
        }
        const entry = capabilities(dir, s.id, s.providers.prefix(s.id)) orelse dir.get(s.flat_fallback orelse "") orelse Entry{};
        s.api = entry.trustedApi();
    }
};

pub fn loadDirectory(a: A, io: Io, project: Io.Dir, user: ?files.Path, home: Text, diagnostic: ?*?CatalogDiagnostic, hint: files.Hint, staged: ?Staged, trusted: ?*Selection) !Directory {
    var d: Diagnostic = .{ .a = a, .user = user, .home = home, .out = diagnostic, .hint = hint };
    var dir: Directory = .empty;
    for ([_]Source{ .user, .project }) |source| {
        if (source == .project) if (trusted) |selection| {
            try selection.capture(a, dir);
            if (!selection.project) continue;
        };
        d.source = source;
        const path = if (source == .user) user orelse continue else files.Path{ .relative = project_dir };
        const bytes = if (staged != null and staged.?.target == source) staged.?.bytes else null;
        const raw = loadFile(d, io, project, path, &dir, bytes) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (trusted) |selection| selection.catalogs.set(source, raw);
    }
    if (trusted) |selection| try selection.inherit(a, &dir);
    try validateDirectory(dir, &d);
    return dir;
}

pub fn validateUser(a: A, dir: Directory) !void {
    var d: Diagnostic = .{ .a = a, .home = "", .user = null, .out = null };
    try validateDirectory(dir, &d);
}

fn validateDirectory(dir: Directory, d: *Diagnostic) !void {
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
}

/// Only changed fields cross the layer boundary.
pub const Patch = struct {
    id: Text,
    add: bool,
    api: ?transport.Api = null,
    fields: std.EnumArray(Field, ?Text) = .initFill(null),

    pub const Field = enum { efforts, default_effort, context_window, max_tokens, input, output, cached_input, cache_write };

    fn priceNumber(text: Text) !Value {
        const whole, const fraction = mem.cutScalar(u8, text, '.') orelse .{ text, "0" };
        if (!SoftBudget.digits(whole) or !SoftBudget.digits(fraction) or (whole.len > 1 and whole[0] == '0')) return error.InvalidPrice;
        const v: Value = .{ .number_string = text };
        _ = rate(v) catch return error.InvalidPrice;
        return v;
    }

    /// Input is the parsed layer's original JSON. The caller validates the
    /// result with loadDirectory before returning a preview or publishing.
    pub fn apply(p: Patch, a: A, original: ?Text) !Text {
        if (!validId(p.id)) return error.InvalidModelsCatalog;
        var root = try std.json.parseFromSliceLeaky(Value, a, original orelse "{\"version\":1,\"models\":{}}", .{ .parse_numbers = false });
        const entries = &root.object.getPtr("models").?.object;
        const slot = try entries.getOrPut(a, p.id);
        if (p.add and slot.found_existing) return error.DuplicateEntry;
        if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
        const obj = &slot.value_ptr.object;
        if (p.api) |api| {
            try obj.put(a, "api", .{ .string = @tagName(api) });
            if (api == .chat_completions) try obj.put(a, "profile", .{ .string = @tagName(api.chat_completions) }) else _ = obj.orderedRemove("profile");
        }
        var price = obj.get("price") orelse Value{ .object = .empty };
        var changed_price = false;
        for (std.enums.values(Field)) |field| {
            const value = p.fields.get(field) orelse continue;
            const name = @tagName(field);
            const rates = switch (field) {
                .input, .output, .cached_input, .cache_write => true,
                else => false,
            };
            changed_price = changed_price or rates;
            const dest = if (rates) &price.object else obj;
            if (value.len == 0) {
                _ = dest.orderedRemove(name);
                continue;
            }
            try dest.put(a, name, switch (field) {
                .efforts => blk: {
                    var list: Value = .{ .array = std.array_list.Managed(Value).init(a) };
                    var parts = mem.splitScalar(u8, value, ',');
                    while (parts.next()) |part| try list.array.append(.{ .string = mem.trim(u8, part, " ") });
                    break :blk list;
                },
                .default_effort => .{ .string = value },
                .context_window, .max_tokens => blk: {
                    if (!SoftBudget.digits(value) or (value.len > 1 and value[0] == '0')) return error.InvalidModelsCatalog;
                    break :blk .{ .number_string = value };
                },
                else => try priceNumber(value),
            });
        }
        if (changed_price) {
            if (price.object.count() == 0) _ = obj.orderedRemove("price") else try obj.put(a, "price", price);
        }
        const bytes = try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_2 });
        if (bytes.len >= file_limit) return error.FileTooLarge;
        return mem.concat(a, u8, &.{ bytes, "\n" });
    }
};
