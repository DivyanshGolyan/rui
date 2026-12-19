//! Zig: the segfault handler always asks for the alternate stack, and Zig's own `signal_stack_size`
//! keeps one in static TLS, which glibc zeroes for every thread.
const std = @import("std");
const os = @import("os");

const size: usize = if (std.options.enable_segfault_handler) 1 << 18 else 0;

const Stack = []align(std.heap.page_size_min) u8;

pub fn attachMain() std.posix.MMapError!void {
    install(try map());
}

pub fn spawn(config: std.Thread.SpawnConfig, comptime function: anytype, args: anytype) std.Thread.SpawnError!std.Thread {
    const Args = @TypeOf(args);
    const Entry = struct {
        fn run(stack: Stack, entry_args: Args) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            install(stack);
            defer release(stack);
            return @call(.auto, function, entry_args);
        }
    };
    const stack = map() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.LockedMemoryLimitExceeded => error.LockedMemoryLimitExceeded,
        else => error.Unexpected,
    };
    errdefer if (stack.len != 0) std.posix.munmap(stack);
    var sized = config;
    sized.stack_size = stackSizeFor(config.stack_size, staticTlsBytes());
    return std.Thread.spawn(sized, Entry.run, .{ stack, args });
}

// glibc: static TLS is carved out of the requested thread stack, so the request must include it.
fn stackSizeFor(requested: usize, tls: usize) usize {
    return requested + tls;
}

fn staticTlsBytes() usize {
    if (comptime !os.glibc_static_tls) return 0;
    for (std.posix.getSelfPhdrs()) |phdr| {
        if (phdr.type == .TLS) return std.mem.alignForward(usize, @intCast(phdr.memsz), std.heap.pageSize()) + @as(usize, @intCast(phdr.@"align"));
    }
    return 0;
}

fn map() std.posix.MMapError!Stack {
    if (size == 0) return &.{};
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
}

noinline fn install(stack: Stack) void {
    if (stack.len == 0) return;
    std.posix.sigaltstack(&.{ .sp = stack.ptr, .flags = 0, .size = @intCast(stack.len) }, null) catch |err|
        std.debug.panic("sigaltstack install failed: {t} (size {d})", .{ err, stack.len });
}

fn release(stack: Stack) void {
    if (stack.len == 0) return;
    std.posix.sigaltstack(&.{ .sp = stack.ptr, .flags = std.c.SS.DISABLE, .size = @intCast(stack.len) }, null) catch |err|
        std.debug.panic("sigaltstack release failed: {t} (size {d})", .{ err, stack.len });
    std.posix.munmap(stack);
}

test "signal_stack spawn adds glibc static TLS to the requested stack" {
    if (comptime !os.glibc_static_tls) return error.SkipZigTest;
    const tls = staticTlsBytes();
    try std.testing.expect(tls > 0);
    try std.testing.expectEqual((1 << 20) + tls, stackSizeFor(1 << 20, tls));
}
