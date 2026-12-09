const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn canonical(allocator: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const buffer = try allocator.alloc(u8, std.fs.max_path_bytes);
    defer allocator.free(buffer);
    const length = try std.Io.Dir.cwd().realPathFile(io, path, buffer);
    if (!std.unicode.utf8ValidateSlice(buffer[0..length])) return error.InvalidUtf8;
    return allocator.dupe(u8, buffer[0..length]);
}

pub fn root(allocator: Allocator, io: std.Io, canonical_dir: []const u8) ![]const u8 {
    var directory = canonical_dir;
    while (true) {
        const marker = try std.fs.path.join(allocator, &.{ directory, ".git" });
        defer allocator.free(marker);
        const stat = std.Io.Dir.cwd().statFile(io, marker, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |value| if (value.kind == .directory or value.kind == .file) return directory;
        directory = std.fs.path.dirname(directory) orelse break;
    }
    return canonical_dir;
}
