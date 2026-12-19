const std = @import("std");
const builtin = @import("builtin");
const openssl = @import("tls_client").c;
const tls = @import("tls.zig");
const socket_os = @import("os").socket;
const Faults = @import("testing/Faults.zig");
const Wire = @This();

socket: std.posix.fd_t,
ssl: ?*openssl.SSL,
wants_write: bool,
serial: u64,
faults: if (builtin.is_test) ?*Faults else void,
received: u64 = 0,

pub const Transfer = union(enum) { bytes: usize, again, closed: tls.Closure };

pub const closed_wire: Wire = .{ .socket = -1, .ssl = null, .wants_write = false, .serial = 0, .faults = if (builtin.is_test) null else {} };

pub fn readSome(self: *Wire, buffer: []u8) Transfer {
    const transfer = if (builtin.is_test) self.withFaults(.read, buffer, readSocket) else self.readSocket(buffer);
    if (transfer == .bytes) self.received += transfer.bytes;
    return transfer;
}

pub fn writeSome(self: *Wire, bytes: []const u8) Transfer {
    if (!builtin.is_test) return self.writeSocket(bytes);
    return self.withFaults(.write, bytes, writeSocket);
}

pub fn noteTls(self: *Wire, status: anytype) void {
    self.wants_write = std.meta.activeTag(status) == .want_write;
}

pub fn pending(self: *const Wire) bool {
    const ssl = self.ssl orelse return false;
    return openssl.SSL_pending(ssl) > 0;
}

fn withFaults(self: *Wire, comptime direction: Faults.Direction, bytes: anytype, transfer: fn (*Wire, @TypeOf(bytes)) Transfer) Transfer {
    const faults = self.faults orelse return transfer(self, bytes);
    const allowed = switch (faults.admit(self.serial, direction, bytes.len, self.ssl != null)) {
        .pass => |count| count,
        .again => return .again,
        .closed => return .{ .closed = .failed },
    };
    const result = transfer(self, bytes[0..allowed]);
    if (result == .bytes) faults.moved(self.serial, direction, result.bytes);
    return result;
}

fn readSocket(self: *Wire, buffer: []u8) Transfer {
    if (self.ssl) |ssl| {
        const status = tls.read(ssl, buffer);
        self.noteTls(status);
        return switch (status) {
            .bytes => |count| .{ .bytes = count },
            .want_read, .want_write => .again,
            .closed => |reason| .{ .closed = reason },
        };
    }
    while (true) {
        const read = std.c.recv(self.socket, buffer.ptr, buffer.len, 0);
        if (read > 0) return .{ .bytes = @intCast(read) };
        if (read == 0) return .{ .closed = .eof };
        switch (std.posix.errno(read)) {
            .AGAIN => return .again,
            .INTR => continue,
            else => return .{ .closed = .failed },
        }
    }
}

fn writeSocket(self: *Wire, bytes: []const u8) Transfer {
    if (self.ssl) |ssl| return switch (tls.write(ssl, bytes)) {
        .bytes => |count| .{ .bytes = count },
        .want_read, .want_write => .again,
        .closed => |reason| .{ .closed = reason },
    };
    while (true) {
        const sent = std.c.send(self.socket, bytes.ptr, bytes.len, socket_os.send_flags);
        if (sent >= 0) return .{ .bytes = @intCast(sent) };
        switch (std.posix.errno(sent)) {
            .AGAIN => return .again,
            .INTR => continue,
            else => return .{ .closed = .failed },
        }
    }
}

test "cleartext reads distinguish peer EOF from socket failure" {
    var sockets: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &sockets));
    defer _ = std.c.close(sockets[0]);
    _ = std.c.close(sockets[1]);

    var wire = closed_wire;
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(Transfer{ .closed = .failed }, wire.readSome(&buffer));
    wire.socket = sockets[0];
    try std.testing.expectEqual(Transfer{ .closed = .eof }, wire.readSome(&buffer));
}
