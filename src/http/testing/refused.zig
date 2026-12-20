const std = @import("std");

// Darwin (#999): tcp_input drops a SYN to a port bound but never listened on,
// without a reset; a port whose listener just closed refuses at once.
pub fn refusedPort() !u16 {
    const io = std.testing.io;
    var listener = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}
