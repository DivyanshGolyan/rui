const std = @import("std");

pub const Wake = struct {
    event: *std.Io.Event,
    io: std.Io,
};

var wake: std.atomic.Value(?*const Wake) = .init(null);
var writing: std.atomic.Value(u32) = .init(0);
var installed: std.atomic.Value(bool) = .init(false);
var exits: std.atomic.Value(u64) = .init(0);

/// Replaces any inherited SIGCHLD disposition, including SIG_IGN, which would
/// let the kernel reap Bash leaders before Rui observes them.
pub fn install() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.NOCLDSTOP,
    };
    std.posix.sigaction(.CHLD, &action, null);
    installed.store(true, .seq_cst);
}

pub fn restore() void {
    installed.store(false, .seq_cst);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.CHLD, &action, null);
}

/// Counts SIGCHLD deliveries while the handler is installed, so a caller that
/// read the count before probing its children knows a later exit moves it.
/// Null without the handler: no exit would move the count.
pub fn exitCount() ?u64 {
    if (!installed.load(.seq_cst)) return null;
    return exits.load(.seq_cst);
}

pub fn attach(target: *const Wake) void {
    wake.store(target, .seq_cst);
}

pub fn detach(target: *const Wake) void {
    _ = wake.cmpxchgStrong(target, null, .seq_cst, .seq_cst);
    while (writing.load(.seq_cst) != 0) std.atomic.spinLoopHint();
}

/// Setting an Event is an atomic swap and, when a waiter sleeps, one futex
/// wake: both are async-signal-safe.
fn handle(_: std.posix.SIG) callconv(.c) void {
    _ = writing.fetchAdd(1, .seq_cst);
    defer _ = writing.fetchSub(1, .seq_cst);
    _ = exits.fetchAdd(1, .seq_cst);
    const target = wake.load(.seq_cst) orelse return;
    const saved = std.c._errno().*;
    target.event.set(target.io);
    std.c._errno().* = saved;
}

test "a child's exit sets the attached wake and leaves the child waitable" {
    install();
    defer restore();
    var event: std.Io.Event = .unset;
    const target: Wake = .{ .event = &event, .io = std.testing.io };
    attach(&target);
    defer detach(&target);
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(7);
    event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |err| return err;
    try std.testing.expect(event.isSet());
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 7), (status >> 8) & 0xff);
}

test "a child's exit moves the exit count only while the handler is installed" {
    try std.testing.expectEqual(@as(?u64, null), exitCount());
    install();
    var event: std.Io.Event = .unset;
    const target: Wake = .{ .event = &event, .io = std.testing.io };
    attach(&target);
    const before = exitCount().?;
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(0);
    event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |err| return err;
    try std.testing.expect(exitCount().? > before);
    detach(&target);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    restore();
    try std.testing.expectEqual(@as(?u64, null), exitCount());
}

test "a child's exit with no attached wake changes nothing" {
    install();
    defer restore();
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(0);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
}
