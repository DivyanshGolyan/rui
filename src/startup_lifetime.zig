//! The stop request a Host or a private child process takes from INT, TERM, HUP or a closed stdin.
const std = @import("std");
const socket_os = @import("os").socket;
const product_defaults = @import("product_defaults.zig");
const host_settings = @import("host_settings.zig");
const child_exit_wake = @import("child_exit_wake.zig");

/// INT, TERM and HUP become one stop request a Host or a private child polls.
pub const StopSignals = struct {
    pub const signals = .{ std.posix.SIG.INT, std.posix.SIG.TERM, std.posix.SIG.HUP };

    pub var asked: std.atomic.Value(bool) = .init(false);
    var wake: std.atomic.Value(std.posix.fd_t) = .init(-1);
    var writing: std.atomic.Value(u32) = .init(0);

    var previous: [signals.len]std.posix.Sigaction = undefined;

    pub noinline fn install() void {
        var blocked = std.posix.sigemptyset();
        inline for (signals) |signal| std.posix.sigaddset(&blocked, signal);
        var previous_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &previous_mask);
        defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
        asked.store(false, .release);
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = handle }, .mask = std.posix.sigemptyset(), .flags = 0 };
        inline for (signals, 0..) |signal, i| std.posix.sigaction(signal, &action, &previous[i]);
    }

    pub noinline fn restore() void {
        inline for (signals, 0..) |signal, i| std.posix.sigaction(signal, &previous[i], null);
    }

    pub fn handle(_: std.posix.SIG) callconv(.c) void {
        asked.store(true, .seq_cst);
        _ = writing.fetchAdd(1, .seq_cst);
        defer _ = writing.fetchSub(1, .seq_cst);
        const fd = wake.load(.seq_cst);
        if (fd < 0) return;
        const saved = std.c._errno().*;
        hint(fd);
        std.c._errno().* = saved;
    }

    /// Coalesced: a full nonblocking socket is already readable. Never raises
    /// SIGPIPE: MSG_NOSIGNAL on Linux, SO_NOSIGPIPE set by `Intake.init` on
    /// Darwin.
    fn hint(fd: std.posix.fd_t) void {
        _ = std.c.send(fd, "x", 1, socket_os.send_flags);
    }

    pub fn attach(fd: std.posix.fd_t) void {
        wake.store(fd, .seq_cst);
        if (asked.load(.seq_cst)) hint(fd);
    }

    pub fn detach() void {
        wake.store(-1, .seq_cst);
        while (writing.load(.seq_cst) != 0) std.atomic.spinLoopHint();
    }
};

fn armShutdownAlarm() void {
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.ALRM, &default, null);
    _ = std.c.alarm(product_defaults.host_shutdown_seconds);
}

pub const StartupLifetime = struct {
    stop: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),
    deadline_armed: std.atomic.Value(bool) = .init(false),
    lifetime: host_settings.Interface.Lifetime = .detached,
    thread: ?std.Thread = null,

    pub fn start(self: *StartupLifetime, lifetime: host_settings.Interface.Lifetime) !void {
        self.* = .{ .lifetime = lifetime };
        child_exit_wake.install();
        StopSignals.install();
        errdefer {
            StopSignals.restore();
            child_exit_wake.restore();
        }
        if (lifetime == .stdin) {
            self.observe(0);
            if (!self.closed.load(.acquire)) self.thread = try std.Thread.spawn(.{}, watch, .{self});
        }
    }

    pub fn cancellation(_: *StartupLifetime) *const std.atomic.Value(bool) {
        return &StopSignals.asked;
    }

    fn watch(self: *StartupLifetime) void {
        while (!self.stop.load(.acquire) and !self.closed.load(.acquire)) self.observe(25);
    }

    fn observe(self: *StartupLifetime, timeout: c_int) void {
        var pollfd: std.c.pollfd = .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 };
        if (std.c.poll(@as(*[1]std.c.pollfd, &pollfd), 1, timeout) <= 0 or pollfd.revents == 0) return;
        var bytes: [256]u8 = undefined;
        const count = std.c.read(0, &bytes, bytes.len);
        if (count > 0 or (count < 0 and std.posix.errno(count) == .INTR)) return;
        self.closed.store(true, .release);
        self.armShutdownDeadline();
        StopSignals.handle(.HUP);
    }

    pub fn armShutdownDeadline(self: *StartupLifetime) void {
        if (self.lifetime != .stdin or self.deadline_armed.swap(true, .acq_rel)) return;
        armShutdownAlarm();
    }

    pub fn deinit(self: *StartupLifetime) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| thread.join();
        StopSignals.restore();
        child_exit_wake.restore();
    }
};

test "stdin lifetime arms one deadline across repeated stop requests" {
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        var detached: StartupLifetime = .{};
        detached.armShutdownDeadline();
        if (std.c.alarm(0) != 0) std.c._exit(1);
        var lifetime: StartupLifetime = .{ .lifetime = .stdin };
        lifetime.armShutdownDeadline();
        const first = std.c.alarm(3);
        if (first == 0 or first > product_defaults.host_shutdown_seconds) std.c._exit(2);
        lifetime.armShutdownDeadline();
        const remaining = std.c.alarm(0);
        if (remaining == 0 or remaining > 3) std.c._exit(3);
        std.c._exit(0);
    }
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
}
