const std = @import("std");

pub fn workspacePath(dir: std.Io.Dir, buffer: []u8) ![]const u8 {
    const name = "quote \" slash \\ café";
    try dir.createDir(std.testing.io, name, .default_dir);
    return buffer[0..try dir.realPathFile(std.testing.io, name, buffer)];
}

pub fn replaceField(bytes: *[]u8, key: []const u8, value: []const u8, replacement: []const u8) !void {
    return replaceAfter(bytes, "", key, value, replacement);
}

pub fn replaceAfter(bytes: *[]u8, comptime prefix: []const u8, key: []const u8, value: []const u8, replacement: []const u8) !void {
    const a = std.testing.allocator;
    const needle = try std.fmt.allocPrint(a, "{s}\"{s}\":{f}", .{ prefix, key, std.json.fmt(value, .{}) });
    defer a.free(needle);
    const field = try std.fmt.allocPrint(a, "{s}\"{s}\":{f}", .{ prefix, key, std.json.fmt(replacement, .{}) });
    defer a.free(field);
    const result = try std.mem.replaceOwned(u8, a, bytes.*, needle, field);
    a.free(bytes.*);
    bytes.* = result;
}

test "wire golden replacement keeps equal labels, escaped field text and member order" {
    var bytes = try std.testing.allocator.dupe(u8,
        \\{"workspace":"a\"b\\c","label":"a\"b\\c","nested":{"workspace":"a\"b\\c"},"text":"\"workspace\":\"a\""}
    );
    defer std.testing.allocator.free(bytes);
    try replaceField(&bytes, "workspace", "a\"b\\c", "<workspace>");
    try std.testing.expectEqualStrings(
        \\{"workspace":"<workspace>","label":"a\"b\\c","nested":{"workspace":"<workspace>"},"text":"\"workspace\":\"a\""}
    , bytes);
}
