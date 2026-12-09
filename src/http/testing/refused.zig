const std = @import("std");

/// A loopback TCP port that refuses a connection at once on Linux and on
/// Darwin: one whose listener just closed. A port bound but never listened
/// on refuses only on Linux; Darwin's tcp_input drops a SYN to it without a
/// reset, so a connect waits out its deadline (#999).
pub fn refusedPort() !u16 {
    const io = std.testing.io;
    var listener = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}
