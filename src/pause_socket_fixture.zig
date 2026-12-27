const std = @import("std");
const DispatchWake = @import("DispatchWake.zig");
const pause = @import("testing/pause.zig");
const socket = @import("testing/pause_socket.zig");

const Fixture = @This();

io: std.Io,
owner: *pause.PauseController,
output: std.Io.Mutex = .init,
output_failed: DispatchWake,

fn acknowledge(self: *Fixture, byte: u8) !void {
    self.output.lockUncancelable(self.io);
    defer self.output.unlock(self.io);
    return self.writeLocked(byte);
}

fn writeLocked(self: *Fixture, byte: u8) !void {
    if (self.output_failed.isSet()) return error.ControlWriteFailed;
    while (true) {
        const written = std.c.write(1, &.{byte}, 1);
        if (written == 1) return;
        if (written < 0 and std.posix.errno(written) == .INTR) continue;
        self.output_failed.signal();
        return error.ControlWriteFailed;
    }
}

fn wake(context: *anyopaque, _: u64) void {
    const self: *Fixture = @ptrCast(@alignCast(context));
    self.acknowledge('R') catch self.owner.close();
}

fn exchange(self: *Fixture, byte: u8) !void {
    const point = pause.Point.action_before_handoff;
    const context: pause.Context = .{ .action = byte };
    if (byte == 255) {
        const parked = try self.owner.beginReach(point, context) orelse return;
        try self.acknowledge('A');
        _ = parked.wait() catch |err| switch (err) {
            error.Closed => return self.acknowledge('C'),
            else => return err,
        };
        return self.acknowledge('R');
    }
    self.output.lockUncancelable(self.io);
    defer self.output.unlock(self.io);
    const result = try self.owner.poll(byte, point, context, .{ .context = self, .call = wake });
    if (result == .pending) try self.writeLocked('A');
}

fn run(self: *Fixture, fd: std.posix.fd_t) !void {
    const notification = self.output_failed.descriptor.?;
    if (notification.read_fd <= 1 or fd == notification.read_fd or fd == notification.write_fd) return error.MissingControlStream;
    const adapter = try socket.Adapter.start(std.heap.c_allocator, self.io, self.owner, fd);
    defer adapter.stop();
    while (true) {
        const flags = std.c.fcntl(fd, std.c.F.GETFD);
        if (flags < 0) {
            if (std.posix.errno(flags) == .INTR) continue;
            return error.SocketFlagsFailed;
        }
        if (flags & std.c.FD_CLOEXEC == 0) return error.DescriptorInherited;
        break;
    }
    try adapter.waitStart();
    var fds = [_]std.posix.pollfd{
        .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = notification.read_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        _ = try std.posix.poll(&fds, -1);
        if (fds[1].revents != 0) return error.ControlWriteFailed;
        var data: [1]u8 = undefined;
        const count = std.c.read(0, &data, 1);
        if (count == 0) return;
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return error.ControlReadFailed;
        }
        try self.exchange(data[0]);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const fd = try std.fmt.parseInt(std.posix.fd_t, args[1], 10);
    var owner = pause.PauseController.init(init.io, std.heap.c_allocator);
    defer owner.deinit();
    var fixture: Fixture = .{ .io = init.io, .owner = &owner, .output_failed = try DispatchWake.init() };
    defer fixture.output_failed.deinit();
    const outcome = fixture.run(fd);
    if (!fixture.output_failed.isSet()) return outcome;
    outcome catch |err| switch (err) {
        error.Closed, error.ControlWriteFailed => {},
        else => {
            std.log.err("pause acknowledgement also failed with {t}", .{error.ControlWriteFailed});
            return err;
        },
    };
    return error.ControlWriteFailed;
}
