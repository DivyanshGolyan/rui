const std = @import("std");

const handled = .{ std.posix.SIG.INT, std.posix.SIG.TERM, std.posix.SIG.HUP };
var stop: std.atomic.Value(bool) = .init(false);

pub const Previous = [handled.len]std.posix.Sigaction;

pub fn install(previous: *Previous) void {
    stop.store(false, .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    inline for (handled, 0..) |signal, index| std.posix.sigaction(signal, &action, &previous[index]);
}

pub fn restore(previous: *const Previous, which: enum { all, keep_hangup }) void {
    inline for (handled, 0..) |signal, index| {
        if (which == .all or signal != std.posix.SIG.HUP) std.posix.sigaction(signal, &previous[index], null);
    }
}

pub fn requested() bool {
    return stop.load(.acquire);
}

fn handle(_: std.posix.SIG) callconv(.c) void {
    stop.store(true, .release);
}
