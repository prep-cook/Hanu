//! Why Hanu refused one of the user's files, as data. Each frontend words it.

const std = @import("std");
const Text = []const u8;

pub const Refusal = struct {
    cause: Cause,
    /// As shown to the user. It names a variable and never holds its value.
    path: Text,

    pub const Cause = std.meta.FieldEnum(Words);

    /// `{path}` stands for the whole path, `{file}` for its last part.
    pub const Words = struct {
        symlink: Text,
        not_dir: Text,
        owner: Text,
        group: Text,
        other: Text,
        both: Text,
        denied: Text,
        file_symlink: Text,
        file_owner: Text,
        file_writable: Text,
        hard_links: Text,
        credentials_symlink: Text,
        credentials_readable: Text,
    };

    pub const english: Words = .{
        .symlink = "{path} is a symbolic link; use a real directory",
        .not_dir = "{path} is not a directory; use a real directory",
        .owner = "{path} is not yours; use a directory you own",
        .group = "{path} is writable by its group; run chmod g-w {path}",
        .other = "{path} is writable by others; run chmod o-w {path}",
        .both = "{path} is writable by everyone; run chmod go-w {path}",
        .denied = "{path}: permission denied; check ownership and access permissions",
        .file_symlink = "{file}: Hanu does not write through a symbolic link; edit its target directly",
        .file_owner = "{path} is not yours; use a file you own",
        .file_writable = "{file} is writable by others; run chmod go-w {path}",
        .hard_links = "{file}: Hanu does not replace a file with several hard links; edit it directly",
        .credentials_symlink = "{path} is a symbolic link; use a regular file",
        .credentials_readable = "readable credentials; run chmod 600 {path}",
    };

    /// `{f}` prints English, for the CLI and logs.
    pub fn format(r: Refusal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return r.write(w, &english);
    }

    pub fn text(r: Refusal, a: std.mem.Allocator, words: *const Words) error{OutOfMemory}!Text {
        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        r.write(&out.writer, words) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn write(r: Refusal, w: *std.Io.Writer, words: *const Words) std.Io.Writer.Error!void {
        const pattern = switch (r.cause) {
            inline else => |cause| @field(words, @tagName(cause)),
        };
        var parts = std.mem.splitAny(u8, pattern, "{}");
        while (parts.next()) |part| {
            try w.writeAll(part);
            const name = parts.next() orelse break;
            try w.writeAll(if (std.mem.eql(u8, name, "path")) r.path else std.Io.Dir.path.basename(r.path));
        }
    }
};
