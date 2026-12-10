const std = @import("std");
const host_settings = @import("host_settings.zig");

pub const Path = host_settings.OsBytes(host_settings.max_runtime_dir_bytes);

pub fn derived(name: []const u8) bool {
    if (name.len != 32) return false;
    for (name) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

pub fn neighbour(runtime: []const u8, name: []const u8, directory: bool, own: ?[]const u8) ?Path {
    if (!directory or !derived(name)) return null;
    var buffer: [Path.max_bytes]u8 = undefined;
    var path: Path = .{};
    path.set(std.fmt.bufPrint(&buffer, "{s}/{s}", .{ runtime, name }) catch return null) catch return null;
    if (own) |skipped| if (std.mem.eql(u8, skipped, path.slice())) return null;
    return path;
}

test "a derived endpoint name is 32 lowercase hex digits" {
    const Row = struct { name: []const u8, want: bool };
    for ([_]Row{
        .{ .name = "0123456789abcdef0123456789abcdef", .want = true },
        .{ .name = "ffffffffffffffffffffffffffffffff", .want = true },
        .{ .name = "0123456789abcdef0123456789abcde", .want = false },
        .{ .name = "0123456789abcdef0123456789abcdef0", .want = false },
        .{ .name = "0123456789ABCDEF0123456789abcdef", .want = false },
        .{ .name = "0123456789abcdeg0123456789abcdef", .want = false },
        .{ .name = "", .want = false },
    }) |row| try std.testing.expectEqual(row.want, derived(row.name));
}

test "a census counts a runtime entry as a neighbour only when it is a derived-name directory whose path fits and is not the caller's own" {
    const name = "0123456789abcdef0123456789abcdef";
    const long: [Path.max_bytes]u8 = @splat('r');
    const Row = struct { runtime: []const u8 = "/run/rui", name: []const u8 = name, directory: bool = true, own: ?[]const u8 = null, want: ?[]const u8 };
    for ([_]Row{
        .{ .want = "/run/rui/" ++ name },
        .{ .own = "/run/rui/ffffffffffffffffffffffffffffffff", .want = "/run/rui/" ++ name },
        .{ .own = "/run/rui/" ++ name, .want = null },
        .{ .directory = false, .want = null },
        .{ .name = "rui.sock", .want = null },
        .{ .name = "0123456789ABCDEF0123456789abcdef", .want = null },
        .{ .runtime = long[0 .. long.len - name.len - 1], .want = long[0 .. long.len - name.len - 1] ++ "/" ++ name },
        .{ .runtime = long[0 .. long.len - name.len], .want = null },
    }) |row| {
        const found = neighbour(row.runtime, row.name, row.directory, row.own);
        if (row.want) |want| try std.testing.expectEqualStrings(want, found.?.slice()) else try std.testing.expectEqual(null, found);
    }
}
