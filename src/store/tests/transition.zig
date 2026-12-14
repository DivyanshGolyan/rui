const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const change_ring = @import("../../change_ring.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const rsql = @import("../rsql.zig");
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
test "a transition's rounds run in declared order and only a paged round repeats" {
    const R = transition.rounds(.{
        .a = .{ .always, error.TestingRead },
        .b = .{ .paged, error.TestingRead },
        .c = .{ .branch, error.TestingRead },
    });
    const At = R.At;
    const cases = [_]struct { last: ?At, allowed: [3]bool }{
        .{ .last = null, .allowed = .{ true, true, true } },
        .{ .last = .a, .allowed = .{ false, true, true } },
        .{ .last = .b, .allowed = .{ false, true, true } },
        .{ .last = .c, .allowed = .{ false, false, false } },
    };
    for (cases) |row| for ([_]At{ .a, .b, .c }, row.allowed) |next, allowed| {
        try std.testing.expectEqual(allowed, R.follows(row.last, next));
    };
}

test "SH-205 plan formation spends credit in order and never overtakes a conflicting deferred key" {
    const Key = transition.Key;
    const a: Key = .{ .session = "000001".* };
    const b: Key = .{ .session = "000002".* };
    const c: Key = .{ .session = "000003".* };
    const ab: Key = .{ .session = a.session, .link = b.session };
    const Case = struct { ready: []const Key, cap: usize = 2, credit: usize = 16, want: []const usize };
    for ([_]Case{
        .{ .ready = &.{}, .want = &.{} },
        .{ .ready = &.{a}, .want = &.{0} },
        .{ .ready = &.{a}, .credit = 0, .want = &.{} },
        .{ .ready = &.{ a, b }, .want = &.{ 0, 1 } },
        .{ .ready = &.{ a, b, c }, .want = &.{ 0, 1 } },
        .{ .ready = &.{ a, b, c }, .credit = 1, .want = &.{0} },
        .{ .ready = &.{ a, a, b }, .want = &.{ 0, 2 } },
        .{ .ready = &.{ a, ab, b, c }, .want = &.{ 0, 3 } },
    }) |case| {
        const selected = transition.form(case.ready, case.cap, case.credit);
        try std.testing.expectEqualSlices(usize, case.want, selected.slice());
        const before_gap = if (case.want.len == 2 and case.want[1] > 1) 1 else case.want.len;
        try std.testing.expectEqual(before_gap, selected.orderedPrefix());
    }
}
