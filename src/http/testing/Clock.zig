const std = @import("std");

threadlocal var awake_ns: i96 = 0;
threadlocal var vtable: std.Io.VTable = undefined;

pub fn start() std.Io {
    awake_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    vtable = std.testing.io.vtable.*;
    vtable.now = now;
    return .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
}

fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    if (clock != .awake) return std.testing.io.vtable.now(userdata, clock);
    return .{ .nanoseconds = awake_ns };
}

pub fn advance(ns: u64) void {
    awake_ns += ns;
}
