//! Stage an exact single-layer edit. Only interactive save re-resolves the full launch.
const std = @import("std");
const Io = std.Io;
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const files = @import("files.zig");
const schema = @import("settings.zig");
const models = @import("models.zig");
const mcp = @import("mcp.zig");
const Target = files.Target;
const max_file = schema.max_file;

pub fn Edit(comptime config: type) type {
    return struct {
        const Self = @This();
        pub const Change = struct {
            name: []const u8,
            /// Null removes this field from the target, restoring inheritance.
            text: ?[]const u8,
            preserve_entries: bool = false,
            /// For each new directory, its position in the original file, if any.
            path_indices: ?[]const ?usize = null,
        };

        target: Target,
        write: files.Write,

        /// The Config panel checks the complete next launch.
        pub fn save(edit: Self, a: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, additional: files.Writes, completed: *files.Completed) !void {
            completed.* = .empty;
            var writes = additional;
            writes.set(.@"config.json", edit.write);
            if (edit.target == .project and writes.get(.credentials) != null) return error.UserOnlyKey;
            const catalog = writes.get(.@"models.json");
            if (catalog) |c| {
                if (c.access != edit.write.access or !mem.eql(u8, c.path.root, edit.write.path.root) or
                    !mem.eql(u8, c.path.relative, edit.write.path.relative)) return error.InvalidConfig;
            }
            _ = try config.explain(a, io, project, env, .{
                .target = edit.target,
                .flags = flags,
                .config_json = edit.write.bytes,
                .models_json = if (catalog) |c| c.bytes else null,
            });
            try files.publish(a, io, project, writes, completed, null);
        }

        pub const Saved = struct {
            project: bool,
            flag: bool,
            effort_flag: bool = false,
            launch_error: ?anyerror,
            dir_sync_failed: bool = false,
        };

        /// Only the User layer decides whether a model default is valid.
        /// The merged launch reports overrides and failures, never run values.
        pub fn saveSelection(edit: Self, a: Allocator, io: Io, project: Io.Dir, env: *const Env, flags: []const []const u8, versions: [4]?[32]u8, writes_model: bool) !Saved {
            if (edit.target != .user) return error.UserOnlyKey;
            if (!std.meta.eql(versions[0], config.version(edit.write.original))) return error.FileChanged;
            var preview: schema.Preview = .{ .options = .{ .config_json = edit.write.bytes } };
            const staged = try config.inputs(a, io, project, env, flags, .{ .purpose = .run, .preview = &preview }, true);
            var expected = versions;
            expected[0] = config.version(edit.write.bytes);
            if (!std.meta.eql(expected, staged.versions())) return error.FileChanged;

            const catalog = staged.trusted.user.?;
            try models.validateUser(a, catalog);
            var user: schema.Settings = .{};
            var layers = config.Layers.initFill(.{});
            try user.apply(a, edit.write.bytes, layers.getPtr(.user), true, .run);
            _ = try config.resolveModel(a, &user, layers, catalog.get(user.model) orelse .{}, .run);

            var next = staged.settings;
            const entry = staged.directory.get(next.model) orelse models.Entry{};
            const launch_error: ?anyerror = if (config.resolveModel(a, &next, staged.layers, entry, .run)) |_| null else |err| switch (err) {
                error.OutOfMemory => return err,
                else => err,
            };
            const model = next.sources[comptime schema.keyIndex("model")];
            const effort = next.sources[comptime schema.keyIndex("reasoning_effort")];
            const changes_model = writes_model and !mem.eql(u8, user.model, next.model);
            // Read the winning layer even if the merged budget or effort was invalid.
            const changes_effort = if (staged.layers.get(effort).effort) |value| !mem.eql(u8, user.reasoning_effort, value) else false;
            var saved: Saved = .{
                .project = (changes_model and model == .project) or (changes_effort and effort == .project),
                .flag = (changes_model and model == .flag) or (changes_effort and effort == .flag),
                .launch_error = launch_error,
                .effort_flag = effort == .flag,
            };
            edit.publish(a, io, project) catch |err| {
                if (err != error.DirectorySyncFailed) return err;
                saved.dir_sync_failed = true;
            };
            return saved;
        }

        pub fn publish(edit: Self, a: Allocator, io: Io, project: Io.Dir) !void {
            var writes = files.Writes.initFill(null);
            writes.set(.@"config.json", edit.write);
            var completed: files.Completed = undefined;
            try files.publish(a, io, project, writes, &completed, null);
        }

        /// Stage a single layer without creating any files or directories.
        pub fn prepare(arena: Allocator, io: Io, project: Io.Dir, env: *const Env, target: Target, changes: []const Change, hint: files.Hint) !Self {
            const home = schema.absolute(env, "HOME") orelse "";
            const path: files.Path = switch (target) {
                .user => schema.location(env, "XDG_CONFIG_HOME", home, ".config/hanu") orelse return error.MissingConfigHome,
                .project => .{ .relative = ".hanu" },
            };
            const access: files.Access = if (target == .user) .user else .project;
            const old = try original(arena, io, project, path, access, hint);
            var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, old orelse "{}", .{ .parse_numbers = false });
            if (root != .object) return error.InvalidConfig;
            var preserve = false;
            var members: Members = .{};
            for (changes) |change| {
                preserve = preserve or change.preserve_entries;
                if (change.path_indices) |indices| members.path_indices = indices;
                const k = schema.findKey(change.name) orelse return error.UnknownKey;
                if (k.user_only and target == .project) return error.UserOnlyKey;
                const section, const name = mem.cutScalar(u8, k.name, '.') orelse .{ "", k.name };
                const fields = if (section.len != 0) blk: {
                    if (change.text == null and !root.object.contains(section)) continue;
                    const slot = try root.object.getOrPut(arena, section);
                    if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
                    if (slot.value_ptr.* != .object) return error.InvalidConfig;
                    break :blk &slot.value_ptr.object;
                } else &root.object;
                if (change.text) |text| {
                    try fields.put(arena, name, try parseValue(arena, k, text));
                } else _ = fields.orderedRemove(name);
            }
            var bytes: []const u8 = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 });
            if (old) |original_bytes| if (preserve) {
                try members.scan(arena, original_bytes, null);
                var out: Io.Writer.Allocating = .init(arena);
                try members.scan(arena, bytes, &out.writer);
                bytes = out.written();
            };
            if (bytes.len >= max_file) return error.InvalidConfig;
            var s: schema.Settings = .{};
            var layer: schema.Layer = .{};
            s.apply(arena, bytes, &layer, target == .user, .run) catch |err| return if (err == error.OutOfMemory) err else error.InvalidConfig;
            if (target == .project and mem.findScalar(u8, s.model, '/') != null) {
                var user: schema.Settings = .{};
                if (schema.location(env, "XDG_CONFIG_HOME", home, ".config/hanu")) |dir| {
                    var defaults: schema.Layer = .{};
                    try user.read(arena, io, project, try Io.Dir.path.join(arena, &.{ dir.root, dir.relative, "config.json" }), &defaults, .user, .models);
                    _ = try user.projectModel(arena, s.model);
                }
            }
            _ = schema.validate(arena, s, .run, .responses) catch |err| return if (err == error.OutOfMemory) err else error.InvalidConfig;
            if (layer.effort) |v| if (std.meta.stringToEnum(models.Effort, v) == null) return error.InvalidConfig;
            return .{ .target = target, .write = .{
                .path = path,
                .access = access,
                .limit = max_file,
                .original = old,
                .bytes = try mem.concat(arena, u8, &.{ bytes, "\n" }),
            } };
        }
    };
}

fn original(a: Allocator, io: Io, project: Io.Dir, path: files.Path, access: files.Access, hint: files.Hint) !?[]const u8 {
    const dir = files.checkedDirectory(io, project, path, false, access, hint) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    return files.snapshot(a, io, dir, .@"config.json", access, max_file, path, hint);
}

fn parseValue(a: Allocator, k: schema.Key, text: []const u8) !std.json.Value {
    return switch (k.kind) {
        .string => .{ .string = text },
        .integer => blk: {
            const n = std.fmt.parseUnsigned(u64, text, 10) catch return error.InvalidConfig;
            break :blk .{ .number_string = try a.print("{d}", .{n}) };
        },
        .count, .size => blk: {
            const n = schema.unsignedDecimal(text) catch {
                if (k.kind != .size) return error.InvalidConfig;
                _ = try schema.sizeString(text);
                break :blk .{ .string = text };
            };
            break :blk .{ .number_string = try a.print("{d}", .{n}) };
        },
        .budget => blk: {
            _ = try models.SoftBudget.parse(text);
            break :blk .{ .number_string = text };
        },
        .float => blk: {
            _ = std.fmt.parseFloat(f64, text) catch return error.InvalidConfig;
            break :blk .{ .number_string = text };
        },
        .boolean => .{ .bool = schema.parseBool(text) catch return error.InvalidConfig },
        .list, .headers, .servers, .providers => blk: {
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.InvalidConfig;
            if (k.kind == .servers) _ = try mcp.parse(a, v);
            const want: std.meta.Tag(std.json.Value) = if (k.kind == .list) .array else .object;
            if (std.meta.activeTag(v) != want) return error.InvalidConfig;
            break :blk v;
        },
    };
}

// Match whole members by decoded key and value. Copy from the original only
// after a match, including escapes, internal spacing and optional MCP fields.
const Members = struct {
    const Text = []const u8;
    path_indices: ?[]const ?usize = null,
    index: std.StringHashMapUnmanaged(Text) = .empty,

    fn scan(m: *Members, a: Allocator, bytes: Text, out: ?*Io.Writer) !void {
        var s = std.json.Scanner.initCompleteInput(a, bytes);
        defer s.deinit();
        const options: std.json.ParseOptions = .{ .allocate = .alloc_if_needed, .max_value_len = bytes.len, .parse_numbers = false };
        _ = try s.next(); // Both inputs are parsed root objects.
        var copied: usize = 0;
        while (try s.peekNextTokenType() != .object_end) {
            const key = try std.json.innerParse(Text, a, &s, options);
            const token = try s.peekNextTokenType();
            const list = mem.eql(u8, key, "skills_dirs") and token == .array_begin;
            if (!list and !(token == .object_begin and (mem.eql(u8, key, "extra_headers") or mem.eql(u8, key, "mcp_servers")))) {
                try s.skipValue();
                continue;
            }
            _ = try s.next();
            const end: std.json.TokenType = if (list) .array_end else .object_end;
            var i: usize = 0;
            while (try s.peekNextTokenType() != end) : (i += 1) {
                const start = s.cursor;
                const name = if (list) "" else try std.json.innerParse(Text, a, &s, options);
                const value = try std.json.innerParse(std.json.Value, a, &s, options);
                var position: ?usize = if (list) i else null;
                if (list and out != null) if (m.path_indices) |indices| {
                    if (i >= indices.len) return error.InvalidConfig;
                    position = indices[i] orelse continue;
                };
                const id = try std.json.Stringify.valueAlloc(a, .{ key, name, position, value }, .{});
                if (out) |writer| {
                    const span = m.index.get(id) orelse continue;
                    try writer.writeAll(bytes[copied..start]);
                    try writer.writeAll(span);
                    copied = s.cursor;
                } else {
                    try m.index.put(a, id, bytes[start..s.cursor]);
                }
            }
            _ = try s.next();
        }
        if (out) |writer| try writer.writeAll(bytes[copied..]);
    }
};
