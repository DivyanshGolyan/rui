const std = @import("std");

const prefix = @import("build_options").fixture_reach_prefix;

const Sections = struct {
    extern const __start___sancov_cntrs: u8;
    extern const __stop___sancov_cntrs: u8;
};

var mapped: ?[]u8 = null;

pub fn start() void {
    if (comptime prefix.len != 0) {
        const count = @intFromPtr(&Sections.__stop___sancov_cntrs) - @intFromPtr(&Sections.__start___sancov_cntrs);
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}{d}.pcs", .{ prefix, std.c.getpid() }, 0) catch return;
        const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(count)) != 0) return;
        const memory = std.c.mmap(null, count, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (memory == std.c.MAP_FAILED) return;
        mapped = @as([*]u8, @ptrCast(memory))[0..count];
        const thread = std.Thread.spawn(.{}, run, .{}) catch return;
        thread.detach();
    }
}

pub fn finish() void {
    if (comptime prefix.len != 0) copy();
}

fn run() void {
    var mask = std.posix.sigfillset();
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, null);
    while (true) {
        copy();
        var remaining: std.c.timespec = .{ .sec = 0, .nsec = 200 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&remaining, &remaining);
    }
}

fn copy() void {
    const record = mapped orelse return;
    const counters: [*]const volatile u8 = @ptrCast(&Sections.__start___sancov_cntrs);
    for (record, 0..) |*byte, index| byte.* = counters[index];
}
