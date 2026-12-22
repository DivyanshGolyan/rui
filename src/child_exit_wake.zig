const std = @import("std");

const DispatchWake = @import("DispatchWake.zig");
const Link = std.atomic.Value(?*Wake);

pub const Wake = struct {
    dispatch: DispatchWake.Sender,
    next: Link = .init(null),
};

var wake: Link = .init(null);
var writing: std.atomic.Value(u32) = .init(0);

/// POSIX: an inherited SIGCHLD disposition of SIG_IGN lets the kernel reap children
/// before they can be waited for.
pub fn install() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.NOCLDSTOP,
    };
    std.posix.sigaction(.CHLD, &action, null);
}

pub fn restore() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.CHLD, &action, null);
}

const editing = 1 << 31;

fn beginEdit() void {
    while (writing.fetchOr(editing, .seq_cst) & editing != 0) std.atomic.spinLoopHint();
}

fn endEdit() void {
    _ = writing.fetchAnd(~@as(u32, editing), .seq_cst);
}

pub fn attach(target: *Wake) void {
    beginEdit();
    defer endEdit();
    target.next.store(wake.load(.seq_cst), .seq_cst);
    wake.store(target, .seq_cst);
}

pub fn detach(target: *Wake) void {
    beginEdit();
    defer endEdit();
    var link = &wake;
    while (link.load(.seq_cst)) |node| {
        if (node == target) {
            link.store(node.next.load(.seq_cst), .seq_cst);
            break;
        }
        link = &node.next;
    }
    while (writing.load(.seq_cst) != editing) std.atomic.spinLoopHint();
}

fn handle(_: std.posix.SIG) callconv(.c) void {
    _ = writing.fetchAdd(1, .seq_cst);
    defer _ = writing.fetchSub(1, .seq_cst);
    const saved = std.c._errno().*;
    defer std.c._errno().* = saved;
    var current = wake.load(.seq_cst);
    while (current) |node| : (current = node.next.load(.seq_cst)) node.dispatch.signal();
}

test "a child's exit sets the attached wake and leaves the child waitable" {
    install();
    defer restore();
    var event = try DispatchWake.init();
    defer event.deinit();
    var target: Wake = .{ .dispatch = event.sender() };
    attach(&target);
    defer detach(&target);
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(7);
    var wait = event.waitUntil(DispatchWake.afterMs(10_000));
    try std.testing.expect(try wait.poll());
    try std.testing.expect(event.isSet());
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 7), (status >> 8) & 0xff);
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

test "child exit signals all attached loops and skips a detached loop" {
    var first = try DispatchWake.init();
    defer first.deinit();
    var second = try DispatchWake.init();
    defer second.deinit();
    var a: Wake = .{ .dispatch = first.sender() };
    var b: Wake = .{ .dispatch = second.sender() };
    attach(&a);
    attach(&b);
    defer detach(&b);
    handle(.CHLD);
    detach(&a);
    try std.testing.expect(first.isSet() and second.isSet());
    first.reset();
    second.reset();
    handle(.CHLD);
    try std.testing.expect(!first.isSet() and second.isSet());
}
