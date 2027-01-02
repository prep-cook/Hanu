const std = @import("std");
const Io = std.Io;
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const uf = m.user_feedback;
const Controller = @import("controller.zig");
const HeadlessHost = @import("host.zig");

pub const json_line_max = 256 * 1024;
pub const user_max = 64 * 1024;

fn jsonString(token: std.json.Token) ?[]const u8 {
    return switch (token) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => null,
    };
}

fn jsonU64(token: std.json.Token) !u64 {
    const raw = switch (token) {
        .number => |s| s,
        .allocated_number => |s| s,
        else => return error.InvalidNodeId,
    };
    if (raw.len == 0) return error.InvalidNodeId;
    for (raw) |b| if (!std.ascii.isDigit(b)) return error.InvalidNodeId;
    return std.fmt.parseUnsigned(u64, raw, 10) catch return error.InvalidNodeId;
}

fn parseFeedback(a: std.mem.Allocator, scan: *std.json.Scanner) !rt.FeedbackInput {
    const Seen = struct {
        id: bool = false,
        source: bool = false,
        rating: bool = false,
        kind: bool = false,
        note: bool = false,
        acceptance: bool = false,
        target_type: bool = false,
        node_id: bool = false,
        call_id: bool = false,
    };
    var seen: Seen = .{};
    var id: ?[]const u8 = null;
    var source: uf.Source = .human;
    var rating: ?uf.Rating = null;
    var kind: uf.Kind = .unknown;
    var note: ?[]const u8 = null;
    var acceptance: ?uf.Acceptance = null;
    var target_type: ?uf.TargetType = null;
    var node_id: ?u64 = null;
    var call_id: ?[]const u8 = null;

    while (true) {
        const key_tok = try scan.nextAlloc(a, .alloc_if_needed);
        if (key_tok == .object_end) break;
        const field = jsonString(key_tok) orelse return error.InvalidFeedbackField;
        const val = try scan.nextAlloc(a, .alloc_if_needed);
        if (std.mem.eql(u8, field, "id")) {
            if (seen.id) return error.DuplicateFeedbackField;
            seen.id = true;
            if (val != .null) {
                const s = jsonString(val) orelse return error.InvalidFeedbackId;
                if (!uf.validId(s)) return error.InvalidFeedbackId;
                id = s;
            }
        } else if (std.mem.eql(u8, field, "source")) {
            if (seen.source) return error.DuplicateFeedbackField;
            seen.source = true;
            const s = jsonString(val) orelse return error.InvalidSource;
            source = std.meta.stringToEnum(uf.Source, s) orelse return error.InvalidSource;
        } else if (std.mem.eql(u8, field, "rating")) {
            if (seen.rating) return error.DuplicateFeedbackField;
            seen.rating = true;
            const s = jsonString(val) orelse return error.InvalidRating;
            rating = std.meta.stringToEnum(uf.Rating, s) orelse return error.InvalidRating;
        } else if (std.mem.eql(u8, field, "kind")) {
            if (seen.kind) return error.DuplicateFeedbackField;
            seen.kind = true;
            const s = jsonString(val) orelse return error.InvalidKind;
            kind = std.meta.stringToEnum(uf.Kind, s) orelse return error.InvalidKind;
        } else if (std.mem.eql(u8, field, "note")) {
            if (seen.note) return error.DuplicateFeedbackField;
            seen.note = true;
            if (val != .null) {
                const s = jsonString(val) orelse return error.InvalidNote;
                try uf.validateNote(s);
                note = s;
            }
        } else if (std.mem.eql(u8, field, "acceptance")) {
            if (seen.acceptance) return error.DuplicateFeedbackField;
            seen.acceptance = true;
            if (val != .null) {
                const s = jsonString(val) orelse return error.InvalidAcceptance;
                acceptance = std.meta.stringToEnum(uf.Acceptance, s) orelse return error.InvalidAcceptance;
            }
        } else if (std.mem.eql(u8, field, "target_type")) {
            if (seen.target_type) return error.DuplicateFeedbackField;
            seen.target_type = true;
            if (val != .null) {
                const s = jsonString(val) orelse return error.InvalidTargetType;
                target_type = std.meta.stringToEnum(uf.TargetType, s) orelse return error.InvalidTargetType;
            }
        } else if (std.mem.eql(u8, field, "node_id")) {
            if (seen.node_id) return error.DuplicateFeedbackField;
            seen.node_id = true;
            if (val != .null) node_id = try jsonU64(val);
        } else if (std.mem.eql(u8, field, "call_id")) {
            if (seen.call_id) return error.DuplicateFeedbackField;
            seen.call_id = true;
            if (val != .null) {
                const s = jsonString(val) orelse return error.InvalidCallId;
                if (s.len == 0 or s.len > uf.max_record_bytes or
                    std.mem.findScalar(u8, s, 0) != null or
                    !std.unicode.utf8ValidateSlice(s)) return error.InvalidCallId;
                call_id = s;
            }
        } else return error.UnknownFeedbackField;
    }

    const r = rating orelse return error.MissingRating;
    if (acceptance != null) {
        if (target_type) |tt| {
            if (!tt.allowsAcceptance()) return error.AcceptanceRequiresTaskTarget;
        }
        if (call_id != null) return error.AcceptanceRequiresTaskTarget;
    }
    return .{
        .id = id,
        .source = source,
        .rating = r,
        .kind = kind,
        .note = note,
        .acceptance = acceptance,
        .target_type = target_type,
        .node_id = node_id,
        .call_id = call_id,
    };
}

/// Names and aliases in src/tui/slash.zig that `rt.control` does not run.
pub const terminal_commands = [_][]const u8{
    "/new",       "/reset",  "/undo",      "/checkpoint", "/resume", "/sessions", "/continue",  "/rename",     "/stop",    "/model",    "/models",
    "/provider",  "/effort", "/reasoning", "/thinking",   "/theme",  "/colors",   "/tui",       "/fullscreen", "/context", "/ctx",      "/compact",
    "/summarize", "/usage",  "/stats",     "/cost",       "/logs",   "/copy",     "/clipboard", "/status",     "/config",  "/settings", "/preferences",
    "/pager",     "/open",   "/image",     "/tasks",      "/jobs",   "/help",     "/commands",  "/keys",       "/skill",   "/skills",   "/exit",
    "/quit",      "/fb",     "/feedback",  "/export",
};

/// Refuse a prompt whose first word is a terminal command, or whose only word
/// is an unknown command.
pub fn checkSlash(prompt: []const u8) error{ TuiOnly, UnknownSlashCommand }!void {
    var words = std.mem.tokenizeAny(u8, prompt, &std.ascii.whitespace);
    const word = words.next() orelse return;
    const name = std.mem.cutPrefix(u8, word, "/") orelse return;
    for (terminal_commands) |c| if (std.mem.eql(u8, c, word)) return error.TuiOnly;
    if (words.next() != null or name.len == 0) return;
    const control = rt.control(word) catch |err| return if (err == error.TuiOnly) error.TuiOnly;
    if (control != null) return;
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return;
    return error.UnknownSlashCommand;
}

pub fn command(a: std.mem.Allocator, line: []const u8) !rt.Command {
    var scan = std.json.Scanner.initCompleteInput(a, line);
    defer scan.deinit();
    if (try scan.next() != .object_begin) return error.ExpectedOneKey;
    const key = jsonString(try scan.nextAlloc(a, .alloc_if_needed)) orelse return error.ExpectedOneKey;
    const value = try scan.nextAlloc(a, .alloc_if_needed);
    const cmd: rt.Command = if (std.mem.eql(u8, key, "user")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        if (text.len > user_max) return error.UserTooLong;
        if (m.isBlank(text)) return error.EmptyUser;
        try checkSlash(text);
        // `-p` runs or refuses these too.
        if (rt.control(text) catch return error.HeadlessCommand) |_| return error.HeadlessCommand;
        break :blk .{ .steer = text };
    } else if (std.mem.eql(u8, key, "cancel")) blk: {
        if (value != .true) return error.ExpectedTrue;
        break :blk .cancel;
    } else if (std.mem.eql(u8, key, "control")) blk: {
        const text = jsonString(value) orelse return error.ExpectedString;
        break :blk (rt.control(text) catch return error.InvalidControl) orelse return error.InvalidControl;
    } else if (std.mem.eql(u8, key, "feedback")) blk: {
        if (value != .object_begin) return error.ExpectedObject;
        break :blk .{ .feedback = try parseFeedback(a, &scan) };
    } else return error.UnknownKey;
    if (try scan.next() != .object_end or try scan.next() != .end_of_document) return error.ExpectedOneKey;
    return cmd;
}

pub fn submitLine(c: *Controller, bytes: []const u8, number: usize, overflow: bool) !void {
    var arena = std.heap.ArenaAllocator.init(c.r.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const reason = if (overflow) "line too long" else blk: {
        const cmd = command(a, bytes) catch |err| break :blk switch (err) {
            error.OutOfMemory => return err,
            error.UnknownKey => "unknown key",
            error.ExpectedOneKey => "expected exactly one key",
            error.ExpectedString => "expected string",
            error.ExpectedTrue => "expected true",
            error.ExpectedObject => "expected object",
            error.UserTooLong => "user text too long",
            error.EmptyUser => "empty user text",
            error.TuiOnly => "terminal interface command",
            error.UnknownSlashCommand => "unknown command",
            error.HeadlessCommand => "headless command; use control",
            error.InvalidControl => "invalid control",
            error.UnknownFeedbackField => "unknown feedback field",
            error.DuplicateFeedbackField => "duplicate feedback field",
            error.InvalidFeedbackField => "invalid feedback field",
            error.MissingRating => "missing feedback rating",
            error.InvalidFeedbackId => "invalid feedback id",
            error.InvalidRating => "invalid feedback rating",
            error.InvalidKind => "invalid feedback kind",
            error.InvalidSource => "invalid feedback source",
            error.InvalidTargetType => "invalid feedback target_type",
            error.InvalidNodeId => "invalid feedback node_id",
            error.InvalidCallId => "invalid feedback call_id",
            error.NoteTooLarge => "feedback note too long",
            error.InvalidNote => "invalid feedback note",
            error.InvalidAcceptance => "invalid feedback acceptance",
            error.AcceptanceRequiresTaskTarget => "acceptance requires task target",
            else => "invalid JSON",
        };
        return c.submit(cmd);
    };
    try HeadlessHost.emit(c.v, .{ .diagnostic = try a.print("InvalidInput at line {d}: {s}", .{ number, reason }) });
}

pub fn read(c: *Controller, in: Io.File) !void {
    defer c.finishInput();
    const a = c.r.gpa;
    var bytes: [4096]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    var number: usize = 1;
    var overflow = false;
    while (true) {
        // Read through the next line even if the FIFO is full. A non-cancel
        // line waits in submit; a cancel must reach the active turn first.
        const n = in.readStreaming(c.r.io, &.{&bytes}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var chunk = bytes[0..n];
        while (chunk.len != 0) {
            const end = std.mem.findScalar(u8, chunk, '\n') orelse chunk.len;
            if (end > json_line_max - line.items.len) overflow = true;
            if (!overflow) try line.appendSlice(a, chunk[0..end]);
            if (end == chunk.len) break;
            try submitLine(c, line.items, number, overflow);
            line.clearRetainingCapacity();
            overflow = false;
            number += 1;
            chunk = chunk[end + 1 ..];
        }
    }
    if (line.items.len != 0 or overflow) try submitLine(c, line.items, number, overflow);
}
