const std = @import("std");
const process = @import("os/process.zig");
const ChildObservation = extern struct { kind: c_int, value: c_int };
extern fn rui_bash_observe(pid: c_int, observation: *ChildObservation) c_int;
pub const Cancel = *const std.atomic.Value(bool);
pub const Deadline = std.Io.Clock.Timestamp;
const max_helper_output = 64 * 1024;
pub const Options = struct { cwd: std.process.Child.Cwd = .inherit, discard_stderr: bool = false };

pub fn helper(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, output: []u8, deadline: Deadline, cancel: Cancel, options: Options) !usize {
    return helperWithClock(io, env, argv, output, deadline, cancel, RealHelperClock{}, options);
}

pub const RealHelperClock = struct {
    pub fn now(_: RealHelperClock, io: std.Io, clock: std.Io.Clock) std.Io.Timestamp {
        return clock.now(io);
    }
};

fn checkHelper(io: std.Io, deadline: Deadline, cancel: Cancel, clock: anytype) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
    if (clock.now(io, deadline.clock).nanoseconds >= deadline.raw.nanoseconds) return error.Timeout;
}

pub fn helperWithClock(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, output: []u8, deadline: Deadline, cancel: Cancel, clock: anytype, options: Options) !usize {
    try checkHelper(io, deadline, cancel, clock);
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .ignore, .stdout = .pipe, .stderr = if (options.discard_stderr) .ignore else .pipe, .cwd = options.cwd, .pgid = 0 }) catch return error.SpawnFailed;
    defer {
        if (child.id) |pid| {
            _ = process.signalGroup(pid, .KILL);
            var status: c_int = undefined;
            while (std.c.waitpid(pid, &status, 0) < 0) {
                if (std.posix.errno(-1) != .INTR) break;
            }
        }
        if (child.stdout) |file| file.close(io);
        if (child.stderr) |file| file.close(io);
    }
    for ([_]?std.posix.fd_t{ child.stdout.?.handle, if (child.stderr) |file| file.handle else null }) |maybe_fd| {
        const fd = maybe_fd orelse continue;
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
        if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.SystemResources;
    }
    var buffers: [2][4096]u8 = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&buffers));
    var closed = [2]bool{ false, options.discard_stderr };
    var used: usize = 0;
    var stderr_size: usize = 0;
    while (!closed[0] or !closed[1]) {
        try checkHelper(io, deadline, cancel, clock);
        var progressed = false;
        for ([_]?std.posix.fd_t{ child.stdout.?.handle, if (child.stderr) |file| file.handle else null }, 0..) |maybe_fd, i| {
            if (closed[i]) continue;
            const fd = maybe_fd orelse continue;
            const n = std.c.read(fd, &buffers[i], buffers[i].len);
            if (n < 0) {
                const e = std.posix.errno(n);
                if (e == .AGAIN or e == .INTR) continue;
                return error.InputOutput;
            }
            if (n == 0) {
                closed[i] = true;
                continue;
            }
            progressed = true;
            const count: usize = @intCast(n);
            if (i == 0) {
                if (count > output.len - used) return error.HelperOutputTooLong;
                @memcpy(output[used..][0..count], buffers[i][0..count]);
                used += count;
            } else {
                if (count > max_helper_output - stderr_size) return error.HelperOutputTooLong;
                stderr_size += count;
            }
        }
        if (!progressed) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    // Observe exit without reaping: the unreaped leader reserves the group
    // ID until any descendants have been killed, including on success.
    while (true) {
        try checkHelper(io, deadline, cancel, clock);
        var observation: ChildObservation = undefined;
        const observed = rui_bash_observe(child.id.?, &observation);
        if (observed < 0) {
            // ECHILD means another owner reaped it; do not signal a group ID
            // that may now have been recycled.
            if (observed == -@as(c_int, @intCast(@backingInt(std.posix.E.CHILD)))) child.id = null;
            return error.ProcessFailed;
        }
        if (observed == 1) {
            _ = process.signalGroup(child.id.?, .KILL);
            var status: c_int = undefined;
            const waited = std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG);
            if (waited < 0 and std.posix.errno(waited) == .CHILD) child.id = null;
            if (waited <= 0) return error.ProcessFailed;
            child.id = null;
            const bits: u32 = @bitCast(status);
            if (!std.posix.W.IFEXITED(bits) or std.posix.W.EXITSTATUS(bits) != 0) return error.ProcessFailed;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    return used;
}
