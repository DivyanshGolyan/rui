const std = @import("std");
const protocol = @import("../../protocol.zig");
const change_ring = @import("../../change_ring.zig");
const transition = @import("../transition.zig");
const rsql = @import("../rsql.zig");
const model_catalog = @import("../../model_catalog.zig");
const model_facts_domain = @import("../domain/model_facts.zig");
const store_core = @import("../Store.zig");
const store_testing = @import("../testing.zig");
const Store = store_core.Store;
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
    const Key = struct { session: change_ring.Id };
    const a: Key = .{ .session = "000001".* };
    const b: Key = .{ .session = "000002".* };
    const c: Key = .{ .session = "000003".* };
    const Case = struct { ready: []const Key, cap: usize = 2, credit: usize = 16, want: []const usize };
    for ([_]Case{
        .{ .ready = &.{}, .want = &.{} },
        .{ .ready = &.{a}, .want = &.{0} },
        .{ .ready = &.{a}, .credit = 0, .want = &.{} },
        .{ .ready = &.{ a, b }, .want = &.{ 0, 1 } },
        .{ .ready = &.{ a, b, c }, .want = &.{ 0, 1 } },
        .{ .ready = &.{ a, b, c }, .credit = 1, .want = &.{0} },
        .{ .ready = &.{ a, a, b }, .want = &.{ 0, 2 } },
        .{ .ready = &.{ a, a, a, b, b, c }, .cap = 3, .want = &.{ 0, 3, 5 } },
    }) |case| {
        const selected = transition.form(case.ready, case.cap, case.credit);
        try std.testing.expectEqualSlices(usize, case.want, selected.slice());
    }
}

test "a Unit driven by hand commits what apply commits and releases its lane entry" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const lane = storage.testingLane();
            const Save = model_facts_domain.Save;
            const by_hand = [_]model_catalog.Entry{.{ .id = "unit-by-hand", .context_window = 100, .efforts = .{}, .openai_listed = true }};
            var unit: transition.Unit(Save) = undefined;
            try unit.start(lane, .{ .entries = &by_hand, .etag = "\"hand\"" }, .{});
            var outcome: transition.Unit(Save).Error!void = undefined;
            while (true) switch (unit.advance()) {
                .pending => {
                    if (!unit.answered()) unit.awaitAnswer();
                },
                .done => |result| {
                    outcome = result;
                    break;
                },
            };
            try outcome;
            try std.testing.expectEqual(@as(u64, 1), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 100), (try storage.modelFact("unit-by-hand")).?.context_window);

            var second = try store_core.enter(lane, .none);
            second.release();

            const by_apply = [_]model_catalog.Entry{.{ .id = "apply-after", .context_window = 200, .efforts = .{}, .openai_listed = true }};
            try transition.apply(lane, Save, .{ .entries = &by_apply, .etag = "\"apply\"" }, .{});
            try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 200), (try storage.modelFact("apply-after")).?.context_window);
        }
    }.run);
}
