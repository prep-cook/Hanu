//! Pure Phase 3 temporary prompt-overlay schema, validation, compatibility and `profile_hash`.
//! L0 stays pure `std` + sibling `src/model/` imports only: no `std.Io`, filesystem or config imports.

const std = @import("std");
const m = @import("types.zig");
const prompt = @import("prompt.zig");
const uf = @import("user_feedback.zig");
const A = std.mem.Allocator;

pub const schema_version: u32 = 1;
pub const max_bytes: usize = 8 * 1024;
pub const advisory_text_bytes: usize = 2 * 1024;
pub const max_rules: usize = 64;
pub const max_evidence_refs: usize = 64;
pub const max_evidence_ref_bytes: usize = 128;

pub const Rule = struct {
    id: []const u8,
    text: []const u8,
    evidence_refs: []const []const u8 = &.{},
};

pub const Overlay = struct {
    version: u32 = schema_version,
    base_prompt_version: u32,
    role: m.Role,
    rules: []const Rule = &.{},

    pub fn textBytes(ov: Overlay) usize {
        var total: usize = 0;
        for (ov.rules) |rule| total += rule.text.len;
        return total;
    }

    pub fn exceedsAdvisoryLimit(ov: Overlay) bool {
        return ov.textBytes() > advisory_text_bytes;
    }

    pub fn deinit(ov: Overlay, a: A) void {
        for (ov.rules) |rule| {
            a.free(rule.id);
            a.free(rule.text);
            for (rule.evidence_refs) |ref| a.free(ref);
            if (rule.evidence_refs.len != 0) a.free(rule.evidence_refs);
        }
        if (ov.rules.len != 0) a.free(ov.rules);
    }
};

/// Verify `ov` matches this Hanu build's `base_prompt_version` and active/recovered `role`.
pub fn checkCompatibility(ov: Overlay, role: m.Role) !void {
    if (ov.base_prompt_version != prompt.base_prompt_version) return error.IncompatibleOverlayVersion;
    if (ov.role != role) return error.OverlayRoleMismatch;
}

/// Lowercase 64-hex SHA-256 of compact JSON `[version, base_prompt_version, role, [[id, text], ...]]`.
/// Excludes `evidence_refs`, file paths, timestamps and proposal IDs.
pub fn profileHash(a: A, ov: Overlay) ![64]u8 {
    const pairs = try a.alloc([2][]const u8, ov.rules.len);
    defer a.free(pairs);
    for (ov.rules, pairs) |rule, *dst| dst.* = .{ rule.id, rule.text };
    const canon = try std.json.Stringify.valueAlloc(a, .{
        ov.version,
        ov.base_prompt_version,
        @tagName(ov.role),
        pairs,
    }, .{});
    defer a.free(canon);
    return m.BlobHash.of(canon).hex();
}

/// Valid rule text: non-empty, non-blank valid UTF-8 with no NUL, no C0 except `\t`/`\n`,
/// and no DEL (`0x7f`) or C1 (`0x80..0x9f`).
pub fn validRuleText(text: []const u8) bool {
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text) or m.isBlank(text)) return false;
    var it = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == 0) return false;
        if (cp < 0x20 and cp != '\t' and cp != '\n') return false;
        if (cp >= 0x7f and cp <= 0x9f) return false;
    }
    return true;
}

/// Valid evidence reference: non-empty, non-blank clean UTF-8 `<= 128 B` without NUL, C0, DEL or C1.
pub fn validEvidenceRef(text: []const u8) bool {
    if (text.len == 0 or text.len > max_evidence_ref_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text) or m.isBlank(text)) return false;
    var it = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

fn isJsonInteger(text: []const u8) bool {
    if (text.len == 0) return false;
    const digits = if (text[0] == '-') text[1..] else text;
    if (digits.len == 0) return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Strictly parse and validate a Phase 3 prompt overlay JSON document.
/// Returned slices are owned by `a` (independent of `raw`) and can be freed via `Overlay.deinit`
/// or released with an arena allocator.
pub fn parse(a: A, raw: []const u8) !Overlay {
    if (raw.len > max_bytes) return error.OverlayTooLarge;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidOverlay;

    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var scanner = std.json.Scanner.initCompleteInput(sa, raw);
    defer scanner.deinit();
    const root = std.json.parseFromTokenSourceLeaky(std.json.Value, sa, &scanner, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidOverlay,
    };
    const tail = scanner.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidOverlay,
    };
    if (tail != .end_of_document) return error.InvalidOverlay;

    if (root != .object or root.object.count() != 4) return error.InvalidOverlay;
    const version_val = root.object.get("version") orelse return error.InvalidOverlay;
    const bpv_val = root.object.get("base_prompt_version") orelse return error.InvalidOverlay;
    const role_val = root.object.get("role") orelse return error.InvalidOverlay;
    const rules_val = root.object.get("rules") orelse return error.InvalidOverlay;

    if (version_val != .number_string or !isJsonInteger(version_val.number_string)) return error.InvalidOverlay;
    const ver = std.fmt.parseUnsigned(u32, version_val.number_string, 10) catch return error.UnsupportedOverlayVersion;
    if (ver != schema_version) return error.UnsupportedOverlayVersion;

    if (bpv_val != .number_string or !isJsonInteger(bpv_val.number_string)) return error.InvalidOverlay;
    const base_prompt_version = std.fmt.parseUnsigned(u32, bpv_val.number_string, 10) catch return error.InvalidOverlay;
    if (base_prompt_version < 1) return error.InvalidOverlay;

    if (role_val != .string) return error.InvalidOverlay;
    const role = std.meta.stringToEnum(m.Role, role_val.string) orelse return error.InvalidOverlay;

    if (rules_val != .array) return error.InvalidOverlay;
    if (rules_val.array.items.len > max_rules) return error.InvalidOverlay;

    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    var total_text_bytes: usize = 0;

    // Validate every rule completely before allocating caller-owned output.
    for (rules_val.array.items) |item| {
        if (item != .object) return error.InvalidOverlay;
        const id_val = item.object.get("id") orelse return error.InvalidOverlay;
        const text_val = item.object.get("text") orelse return error.InvalidOverlay;
        const refs_opt = item.object.get("evidence_refs");
        const expected_fields: usize = if (refs_opt != null) 3 else 2;
        if (item.object.count() != expected_fields) return error.InvalidOverlay;

        if (id_val != .string or !uf.validId(id_val.string)) return error.InvalidOverlay;
        if ((try seen_ids.getOrPut(sa, id_val.string)).found_existing) return error.DuplicateOverlayRuleId;

        if (text_val != .string or !validRuleText(text_val.string)) return error.InvalidOverlay;
        total_text_bytes = std.math.add(usize, total_text_bytes, text_val.string.len) catch return error.OverlayTooLarge;
        if (total_text_bytes > max_bytes) return error.OverlayTooLarge;

        if (refs_opt) |refs_val| {
            if (refs_val != .array or refs_val.array.items.len > max_evidence_refs) return error.InvalidOverlay;
            for (refs_val.array.items) |ref_val| {
                if (ref_val != .string or !validEvidenceRef(ref_val.string)) return error.InvalidOverlay;
            }
        }
    }

    if (rules_val.array.items.len == 0) {
        return .{
            .version = ver,
            .base_prompt_version = base_prompt_version,
            .role = role,
            .rules = &.{},
        };
    }

    const out = try a.alloc(Rule, rules_val.array.items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |rule| {
            a.free(rule.id);
            a.free(rule.text);
            for (rule.evidence_refs) |ref| a.free(ref);
            if (rule.evidence_refs.len != 0) a.free(rule.evidence_refs);
        }
        a.free(out);
    }

    for (rules_val.array.items, out) |item, *dst| {
        const id_copy = try a.dupe(u8, item.object.get("id").?.string);
        errdefer a.free(id_copy);
        const text_copy = try a.dupe(u8, item.object.get("text").?.string);
        errdefer a.free(text_copy);

        const refs_copy: []const []const u8 = if (item.object.get("evidence_refs")) |refs_val| blk: {
            if (refs_val.array.items.len == 0) break :blk &.{};
            const list = try a.alloc([]const u8, refs_val.array.items.len);
            var n_refs: usize = 0;
            errdefer {
                for (list[0..n_refs]) |ref| a.free(ref);
                a.free(list);
            }
            for (refs_val.array.items, list) |ref_val, *rdst| {
                rdst.* = try a.dupe(u8, ref_val.string);
                n_refs += 1;
            }
            break :blk list;
        } else &.{};

        dst.* = .{
            .id = id_copy,
            .text = text_copy,
            .evidence_refs = refs_copy,
        };
        built += 1;
    }

    return .{
        .version = ver,
        .base_prompt_version = base_prompt_version,
        .role = role,
        .rules = out,
    };
}
