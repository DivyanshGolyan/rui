const std = @import("std");
const builtin = @import("builtin");
const native = @import("posix");

/// `soft_limit` is always finite: an unlimited soft limit reads as the platform ceiling.
pub const Observation = struct {
    open_descriptors: usize,
    soft_limit: usize,
};

extern "c" fn rui_raise_descriptor_limit(required: usize) c_int;
extern "c" fn rui_descriptor_ceiling(ceiling: *usize) c_int;

/// Asks for `required` descriptors; the C side clamps the request to the platform ceiling and the hard limit.
pub fn raise(required: usize) void {
    _ = rui_raise_descriptor_limit(required);
}

pub fn platformCeiling() !usize {
    var ceiling: usize = 0;
    if (rui_descriptor_ceiling(&ceiling) != 0) return error.DescriptorLimitQueryFailed;
    if (ceiling == 0) return error.InvalidDescriptorLimit;
    return ceiling;
}

pub fn convertQuery(result: c_int, current: u128, infinity: u128) !?usize {
    if (result != 0) return error.DescriptorLimitQueryFailed;
    if (current == infinity) return null;
    if (current > std.math.maxInt(usize)) return error.InvalidDescriptorLimit;
    return @intCast(current);
}

pub fn observe(io: std.Io) !Observation {
    const directory_path = switch (builtin.os.tag) {
        .linux => "/proc/self/fd",
        .macos => "/dev/fd",
        else => return error.UnsupportedDescriptorPlatform,
    };
    var limit = std.mem.zeroes(native.struct_rlimit);
    const soft_limit = (try convertQuery(
        native.getrlimit(native.RLIMIT_NOFILE, &limit),
        @intCast(limit.rlim_cur),
        @intCast(native.RLIM_INFINITY),
    )) orelse try platformCeiling();
    return .{
        .open_descriptors = try countOpenDescriptors(io, directory_path, soft_limit),
        .soft_limit = soft_limit,
    };
}

fn countOpenDescriptors(io: std.Io, directory_path: []const u8, soft_limit: usize) !usize {
    var descriptors = std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true }) catch |err| {
        if (builtin.os.tag == .linux) return countFiniteLimit(soft_limit);
        return err;
    };
    defer descriptors.close(io);
    var count: usize = 0;
    var iterator = descriptors.iterate();
    while (try iterator.next(io)) |entry| {
        const descriptor = std.fmt.parseInt(std.posix.fd_t, entry.name, 10) catch continue;
        if (descriptor != descriptors.handle) count = try std.math.add(usize, count, 1);
    }
    return count;
}

fn countFiniteLimit(limit: usize) !usize {
    const fd_max: usize = @intCast(std.math.maxInt(std.posix.fd_t));
    const end = @min(limit, try std.math.add(usize, fd_max, 1));
    var count: usize = 0;
    for (0..end) |raw_fd| {
        const fd: std.posix.fd_t = @intCast(raw_fd);
        while (true) {
            const result = std.posix.system.fcntl(fd, std.posix.F.GETFD, @as(usize, 0));
            switch (std.posix.errno(result)) {
                .SUCCESS => {
                    count = try std.math.add(usize, count, 1);
                    break;
                },
                .BADF => break,
                .INTR => continue,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
    return count;
}

test "native limit conversion preserves finite and unlimited results" {
    try std.testing.expectEqual(@as(?usize, 256), try convertQuery(0, 256, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(?usize, null), try convertQuery(0, std.math.maxInt(u64), std.math.maxInt(u64)));
}

test "native limit conversion rejects invalid queries and values" {
    try std.testing.expectError(error.DescriptorLimitQueryFailed, convertQuery(-1, 0, std.math.maxInt(u64)));
    if (@sizeOf(usize) < @sizeOf(u128)) {
        try std.testing.expectError(
            error.InvalidDescriptorLimit,
            convertQuery(0, @as(u128, std.math.maxInt(usize)) + 1, std.math.maxInt(u128)),
        );
    }
}

test "descriptor enumeration agrees with independent finite-limit scan" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const observation = try observe(std.testing.io);
    try std.testing.expectEqual(observation.open_descriptors, try countFiniteLimit(observation.soft_limit));
    if (builtin.os.tag == .linux) {
        try std.testing.expectEqual(
            observation.open_descriptors,
            try countOpenDescriptors(std.testing.io, "/rui-test-missing-procfs", observation.soft_limit),
        );
    }
}

test "platform descriptor ceiling is finite and bounds the observed soft limit" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const ceiling = try platformCeiling();
    try std.testing.expect(ceiling > 0);
    const observation = try observe(std.testing.io);
    try std.testing.expect(observation.open_descriptors <= observation.soft_limit);
}
