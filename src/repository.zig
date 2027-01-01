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
    return findRoot(allocator, io, canonical_dir, .skip);
}

pub const Missing = enum {
    skip,
    verify,

    pub fn check(self: Missing, io: std.Io, path: []const u8) !void {
        if (self == .skip) return;
        _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        return error.FileNotFound;
    }
};

pub fn findRoot(allocator: Allocator, io: std.Io, canonical_dir: []const u8, missing: Missing) ![]const u8 {
    var directory = canonical_dir;
    while (true) {
        const marker = try std.fs.path.join(allocator, &.{ directory, ".git" });
        defer allocator.free(marker);
        if (std.Io.Dir.cwd().statFile(io, marker, .{})) |stat| {
            if (stat.kind == .directory or stat.kind == .file) return directory;
        } else |err| switch (err) {
            error.FileNotFound => try missing.check(io, marker),
            else => return err,
        }
        directory = std.fs.path.dirname(directory) orelse break;
    }
    return canonical_dir;
}
