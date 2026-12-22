//! Foreground only. One merged pipe feeds the preview and head/tail rings.

const std = @import("std");
const m = @import("hanu_model");
const Writer = std.Io.Writer;
const Sink = @This();

pub const head_cap = 4096;
pub const tail_cap = 12288;
pub const preview_cap = 32768;
pub const payload_capacity = head_cap + tail_cap + preview_cap;

fn Ring(comptime cap: usize) type {
    return struct {
        data: [cap]u8 = undefined,
        end: usize = 0,
        len: usize = 0,

        fn add(r: *@This(), input: []const u8) void {
            const bytes = input[input.len - @min(cap, input.len) ..];
            const n = @min(bytes.len, cap - r.end);
            @memcpy(r.data[r.end..][0..n], bytes[0..n]);
            @memcpy(r.data[0 .. bytes.len - n], bytes[n..]);
            r.end = (r.end + bytes.len) % cap;
            r.len = @min(r.len + bytes.len, cap);
        }

        fn parts(r: *const @This()) [2][]const u8 {
            const start = (r.end + cap - r.len) % cap;
            const n = @min(cap - start, r.len);
            return .{ r.data[start..][0..n], r.data[0 .. r.len - n] };
        }
    };
}

head: [head_cap]u8 = undefined,
head_len: usize = 0,
tail: Ring(tail_cap) = .{},
preview: Ring(preview_cap) = .{},
total: u64 = 0,
newlines: u64 = 0,
spilled: bool = false,
archive_max: u64 = (m.task.Policy{}).archive_max,
saved: u64 = 0,
write_failed: bool = false,

pub fn cut(s: *const Sink) bool {
    return s.spilled and s.saved == s.archive_max and s.total > s.saved;
}

fn write(s: *Sink, w: *Writer, b: []const u8) void {
    if (s.write_failed) return;
    var rest = b[0..@min(b.len, s.archive_max - s.saved)];
    // Count each short write: the file keeps it even when the next one fails.
    while (rest.len != 0) {
        const n = w.write(rest) catch 0;
        if (n == 0) {
            s.write_failed = true;
            return;
        }
        s.saved += n;
        rest = rest[n..];
    }
}

pub fn rawPrefix(s: *const Sink) [3][]const u8 {
    std.debug.assert(!s.spilled);
    return .{s.head[0..s.head_len]} ++ s.tail.parts();
}

fn writePrefix(s: *Sink, w: *Writer) void {
    s.write(w, s.head[0..s.head_len]);
    for (s.tail.parts()) |p| s.write(w, p);
}

/// Drain the pipe directly into the ring. No fourth ingress payload buffer.
pub fn writable(s: *Sink) []u8 {
    return s.preview.data[s.preview.end..];
}

pub fn advance(s: *Sink, w: *Writer, count: usize) void {
    const b = s.writable()[0..count];
    if (b.len == 0) return;
    s.total += b.len;
    s.newlines += std.mem.count(u8, b, "\n");
    if (!s.spilled and (s.total > head_cap + tail_cap or s.newlines + @intFromBool(b[b.len - 1] != '\n') > 200)) {
        s.spilled = true;
        s.writePrefix(w);
    }
    if (s.spilled) s.write(w, b);
    const n = @min(b.len, head_cap - s.head_len);
    @memcpy(s.head[s.head_len..][0..n], b[0..n]);
    s.head_len += n;
    s.tail.add(b[n..]);
    s.preview.end = (s.preview.end + b.len) % preview_cap;
    s.preview.len = @min(preview_cap, s.preview.len + b.len);
}

pub fn finish(s: *Sink, w: *Writer) void {
    if (s.spilled) w.flush() catch {
        s.write_failed = true;
    };
}

/// Join physically wrapped spans before decoding, but never synthesize a codepoint across omitted bytes.
pub fn text(a: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    const raw = try std.mem.concat(a, u8, parts);
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    defer a.free(raw);
    return a.print("{f}", .{std.unicode.fmtUtf8(raw)});
}

pub fn headTail(s: *const Sink, a: std.mem.Allocator) ![]const u8 {
    const p = s.tail.parts();
    var buf: [48]u8 = undefined;
    const seam = if (s.total > head_cap + tail_cap) try std.fmt.bufPrint(&buf, "\n[... {d} bytes omitted ...]\n", .{s.total - head_cap - tail_cap}) else "";
    const spans = .{ s.head[0..s.head_len], seam, p[0], p[1] };
    if (!s.cut()) return text(a, &spans);
    const status = try m.feedback.archiveStatus(a, .{
        .saved_bytes = s.saved,
        .observed_bytes = s.total,
        .cut = .archive_max,
        .cut_offset = s.saved,
        .log_incomplete = true,
    });
    defer a.free(status);
    return text(a, &(spans ++ .{ "\n[archive: ", status, "]" }));
}

pub fn previewParts(s: *const Sink) [2][]const u8 {
    return s.preview.parts();
}

comptime {
    if (@sizeOf(@FieldType(Sink, "head")) + @sizeOf(@FieldType(Ring(tail_cap), "data")) + @sizeOf(@FieldType(Ring(preview_cap), "data")) != 48 * 1024) @compileError("unexpected sink payload size");
}
