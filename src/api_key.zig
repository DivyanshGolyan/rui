const std = @import("std");
const private_file = @import("private_file.zig");

const blocking_io = std.Io.Threaded.global_single_threaded.io();

pub const max_key_bytes = @import("secret_value.zig").max_key_bytes;

pub const Key = @import("secret_value.zig").Key;
pub const valid = @import("secret_value.zig").valid;

pub fn read(file: []const u8, key: *Key) !bool {
    var buffer: [max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const bytes = try private_file.read(blocking_io, file, &buffer) orelse return false;
    const trimmed = trimNewline(bytes);
    if (!valid(trimmed)) return error.InvalidApiKey;
    @memcpy(key.bytes[0..trimmed.len], trimmed);
    key.len = trimmed.len;
    return true;
}

pub fn present(file: []const u8) !bool {
    var key: Key = .{ .len = 0 };
    defer key.wipe();
    return try read(file, &key);
}

pub fn install(file: []const u8, key: []const u8) !void {
    if (!valid(key)) return error.InvalidApiKey;
    var buffer: [max_key_bytes + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    @memcpy(buffer[0..key.len], key);
    buffer[key.len] = '\n';
    try private_file.publish(blocking_io, file, buffer[0 .. key.len + 1]);
}

pub fn create(file: []const u8, key: []const u8, published: *bool, fault: ?private_file.Fault) !bool {
    if (!valid(key)) return error.InvalidApiKey;
    var bytes: [max_key_bytes + 1]u8 = undefined;
    var previous: [max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    defer std.crypto.secureZero(u8, &previous);
    @memcpy(bytes[0..key.len], key);
    bytes[key.len] = '\n';
    return private_file.create(blocking_io, file, bytes[0 .. key.len + 1], &previous, published, fault);
}

pub fn trimNewline(bytes: []const u8) []const u8 {
    const without_lf = if (std.mem.endsWith(u8, bytes, "\n")) bytes[0 .. bytes.len - 1] else bytes;
    return if (std.mem.endsWith(u8, without_lf, "\r")) without_lf[0 .. without_lf.len - 1] else without_lf;
}

test "a pasted line keeps only the key" {
    try std.testing.expectEqualStrings("sk-1", trimNewline("sk-1\n"));
    try std.testing.expectEqualStrings("sk-1", trimNewline("sk-1\r\n"));
    try std.testing.expectEqualStrings("sk-1\n", trimNewline("sk-1\n\n"));
}

test "an installed key reads back, an absent one is not there, and an open file is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    defer private.close(io);
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var file_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buffer, "{s}/private/openai.key", .{root});
    var key: Key = .{ .len = 0 };
    try std.testing.expect(!try read(file, &key));
    try std.testing.expect(!try present(file));
    try install(file, "sk-test-1");
    try std.testing.expect(try present(file));
    try std.testing.expect(try read(file, &key));
    try std.testing.expectEqualStrings("sk-test-1", key.slice());
    try std.testing.expectError(error.InvalidApiKey, install(file, "two words"));
    try private.writeFile(io, .{ .sub_path = "openai.key", .data = "two words\n" });
    try std.testing.expectError(error.InvalidApiKey, present(file));
    try install(file, "sk-test-1");
    try private.setFilePermissions(io, "openai.key", .fromMode(0o644), .{});
    try std.testing.expectError(error.InsecureCredentialFile, read(file, &key));
    try std.testing.expectError(error.InsecureCredentialFile, present(file));
}

test "overlapping installs each publish a whole key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    defer private.close(io);
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var file_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buffer, "{s}/private/openai.key", .{root});
    const keys = [_][]const u8{ "sk-" ++ @as([max_key_bytes - 3]u8, @splat('a')), "sk-" ++ @as([max_key_bytes - 3]u8, @splat('b')) };
    const Installer = struct {
        fn run(destination: []const u8, key: []const u8, failed: *?anyerror) void {
            for (0..50) |_| install(destination, key) catch |err| {
                failed.* = err;
                return;
            };
        }
    };
    var failures: [keys.len]?anyerror = @splat(null);
    var threads: [keys.len]std.Thread = undefined;
    for (&threads, keys, &failures) |*thread, key, *failed| thread.* = try std.Thread.spawn(.{}, Installer.run, .{ file, key, failed });
    for (threads) |thread| thread.join();
    for (failures) |failed| try std.testing.expectEqual(@as(?anyerror, null), failed);
    var key: Key = .{ .len = 0 };
    try std.testing.expect(try read(file, &key));
    try std.testing.expect(std.mem.eql(u8, key.slice(), keys[0]) or std.mem.eql(u8, key.slice(), keys[1]));
}
