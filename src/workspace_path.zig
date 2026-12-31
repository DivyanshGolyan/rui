const std = @import("std");

pub const max_bytes = 4096;

pub fn validOrigin(path: []const u8) bool {
    return path.len == 0 or (path.len <= max_bytes and std.fs.path.isAbsolute(path) and std.unicode.utf8ValidateSlice(path));
}
