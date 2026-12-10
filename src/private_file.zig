const std = @import("std");
const c = @import("posix");
const private_mode = @import("private_mode.zig");

pub fn openParent(io: std.Io, path: []const u8) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.PathMustBeAbsolute;
    const basename = std.fs.path.basename(path);
    if (basename.len == 0 or basename.len > std.Io.Dir.max_name_bytes or
        std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, ".."))
        return error.InvalidCredentialPath;
    const parent_path = std.fs.path.dirname(path) orelse return error.InvalidCredentialPath;
    var parent = try std.Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true, .follow_symlinks = false });
    errdefer parent.close(io);
    try validateDirectory(io, parent);
    return parent;
}

pub fn read(io: std.Io, path: []const u8, buffer: []u8) !?[]u8 {
    var parent = openParent(io, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer parent.close(io);
    return readAt(io, parent, std.fs.path.basename(path), buffer) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn readAt(io: std.Io, parent: std.Io.Dir, name: []const u8, buffer: []u8) ![]u8 {
    const file: std.Io.File = .{ .handle = try std.posix.openat(parent.handle, name, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0), .flags = .{ .nonblocking = true } };
    defer file.close(io);
    try validateFile(io, file);
    const stat = try file.stat(io);
    if (stat.size >= buffer.len) return error.CredentialFileTooLarge;
    const bytes = buffer[0..@intCast(stat.size + 1)];
    errdefer std.crypto.secureZero(u8, bytes);
    const count = try file.readPositionalAll(io, bytes, 0);
    if (count != stat.size) return error.CredentialFileChanged;
    std.crypto.secureZero(u8, bytes[count..]);
    return bytes[0..count];
}

pub fn validateDirectory(io: std.Io, dir: std.Io.Dir) !void {
    const stat = try dir.stat(io);
    if (stat.kind != .directory or !private_mode.keepsOthersOut(stat.permissions.toMode()))
        return error.InsecureCredentialDirectory;
    try validateOwner(dir.handle);
}

pub fn validateFile(io: std.Io, file: std.Io.File) !void {
    const stat = try file.stat(io);
    if (stat.kind != .file or !private_mode.keepsOthersOut(stat.permissions.toMode()))
        return error.InsecureCredentialFile;
    try validateOwner(file.handle);
}

fn validateOwner(handle: anytype) !void {
    if (!@import("os").supported) return error.UnsupportedPlatform;
    var stat: c.struct_stat = undefined;
    if (c.fstat(handle, &stat) != 0) return error.StatFailed;
    if (stat.st_uid != c.geteuid()) return error.NotOwnedByCurrentUser;
}
