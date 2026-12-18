const std = @import("std");
const builtin = @import("builtin");

/// Linux: raises SIGPIPE on a send to a peer that went away unless the send
/// passes MSG_NOSIGNAL; Darwin turns it off per socket instead.
pub const send_flags: c_int = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;

pub fn suppressSigpipe(fd: std.c.fd_t) bool {
    if (builtin.os.tag.isDarwin()) {
        const one: c_int = 1;
        return std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int)) == 0;
    }
    return true;
}

pub fn configure(fd: std.c.fd_t, tcp: bool) bool {
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return false;
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (flags < 0 or std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return false;
    const one: c_int = 1;
    if (tcp and std.c.setsockopt(fd, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &one, @sizeOf(c_int)) != 0) return false;
    return suppressSigpipe(fd);
}

/// Darwin: reads a backlog of 0 as the system maximum and refuses a connect
/// beyond a full backlog, which Linux queues instead.
pub fn listen(fd: std.c.fd_t, backlog: u31) bool {
    return std.c.listen(fd, backlog) == 0;
}

pub fn unreadBytes(fd: std.c.fd_t) ?c_int {
    const fionread = if (builtin.os.tag.isDarwin()) 0x4004667f else std.os.linux.T.FIONREAD;
    var bytes: c_int = 0;
    return if (std.c.ioctl(fd, fionread, &bytes) == 0) bytes else null;
}

pub fn unacknowledgedBytes(fd: std.c.fd_t) ?c_int {
    const siocoutq = 0x5411;
    const so_nwrite = 0x1024;
    var bytes: c_int = 0;
    var size: std.c.socklen_t = @sizeOf(c_int);
    const status = if (builtin.os.tag.isDarwin())
        std.c.getsockopt(fd, std.c.SOL.SOCKET, so_nwrite, @ptrCast(&bytes), &size)
    else
        std.c.ioctl(fd, siocoutq, &bytes);
    return if (status == 0) bytes else null;
}

pub const Shutdown = enum { done, peer_gone, failed };

/// Darwin: shutdown returns ENOTCONN once the peer has closed, where Linux
/// succeeds; either way the connection is down.
pub fn shutdown(fd: std.c.fd_t, how: c_int) Shutdown {
    if (std.c.shutdown(fd, how) == 0) return .done;
    return if (std.c.errno(-1) == .NOTCONN) .peer_gone else .failed;
}

test "shutdown of an unconnected socket reports the peer gone" {
    const fd = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try std.testing.expectEqual(Shutdown.peer_gone, shutdown(fd, std.c.SHUT.RDWR));
    try std.testing.expectEqual(Shutdown.failed, shutdown(-1, std.c.SHUT.RDWR));
}
