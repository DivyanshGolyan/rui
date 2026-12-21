const std = @import("std");
const protocol = @import("../../protocol.zig");
const change_ring = @import("../../change_ring.zig");
const transition = @import("../transition.zig");
const rsql = @import("../rsql.zig");
const model_catalog = @import("../../model_catalog.zig");
const model_facts_domain = @import("../domain/model_facts.zig");
const store_core = @import("../Store.zig");
const engine = @import("../engine.zig");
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

test "a Run entered by hand commits what apply commits and releases its lane entry" {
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
            const by_hand = [_]model_catalog.Entry{.{ .id = "unit-by-hand", .context_window = 100, .efforts = .{}, .provider = "openai" }};
            var by_hand_save: Save = .{ .input = .{ .entries = &by_hand, .etag = "\"hand\"" } };
            var entered: transition.Run(Save) = undefined;
            try entered.enter(lane, &by_hand_save, .{});
            var outcome: (transition.Run(Save).Error || error{CanonicalRollbackFailed})!void = undefined;
            while (true) switch (entered.advance()) {
                .pending => {
                    if (!entered.answered()) entered.awaitAnswer();
                },
                .done => |result| {
                    outcome = entered.leave(result);
                    break;
                },
            };
            try outcome;
            try std.testing.expectEqual(@as(u64, 1), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 100), (try storage.modelFact(.{ .provider = "openai", .id = "unit-by-hand" })).?.context_window);

            var second = try store_core.enter(lane, .none);
            second.release();

            const by_apply = [_]model_catalog.Entry{.{ .id = "apply-after", .context_window = 200, .efforts = .{}, .provider = "openai" }};
            try transition.apply(lane, Save, .{ .entries = &by_apply, .etag = "\"apply\"" }, .{});
            try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 200), (try storage.modelFact(.{ .provider = "openai", .id = "apply-after" })).?.context_window);
        }
    }.run);
}

test "applySet with one item commits what apply commits" {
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
            const by_set = [_]model_catalog.Entry{.{ .id = "unit-by-set", .context_window = 300, .efforts = .{}, .provider = "openai" }};
            const inputs = [_]Save.Input{.{ .entries = &by_set, .etag = "\"set\"" }};
            var saves: [1]Save = undefined;
            var runs: [1]transition.Run(Save) = undefined;
            var answers: [1]transition.Run(Save).Answer = undefined;
            storage.applySet(Save, &.{lane}, &inputs, &saves, &runs, .{}, &answers);
            try answers[0];
            try std.testing.expectEqual(@as(u64, 1), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 300), (try storage.modelFact(.{ .provider = "openai", .id = "unit-by-set" })).?.context_window);

            const by_apply = [_]model_catalog.Entry{.{ .id = "apply-after-set", .context_window = 400, .efforts = .{}, .provider = "openai" }};
            try transition.apply(lane, Save, .{ .entries = &by_apply, .etag = "\"apply\"" }, .{});
            try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 400), (try storage.modelFact(.{ .provider = "openai", .id = "apply-after-set" })).?.context_window);
        }
    }.run);
}

const Fake = struct {
    pends: u8,
    lane_of: *engine.Engine,
    ready: bool = false,
    advances: u8 = 0,
    waits: u8 = 0,

    pub fn advance(f: *Fake) transition.Progress(void) {
        f.advances += 1;
        if (f.pends == 0) return .{ .done = {} };
        f.pends -= 1;
        return .pending;
    }

    pub fn settled(f: *Fake) bool {
        return switch (f.advance()) {
            .pending => false,
            .done => true,
        };
    }

    pub fn answered(f: *const Fake) bool {
        return f.ready;
    }

    pub fn awaitAnswer(f: *Fake) void {
        f.waits += 1;
        f.ready = true;
    }

    const Adapter = struct {
        fn advance(context: *anyopaque) bool {
            const f: *Fake = @ptrCast(@alignCast(context));
            return switch (f.advance()) {
                .pending => false,
                .done => true,
            };
        }

        fn answered(context: *anyopaque) bool {
            const f: *Fake = @ptrCast(@alignCast(context));
            return f.answered();
        }

        fn awaitAnswer(context: *anyopaque) void {
            const f: *Fake = @ptrCast(@alignCast(context));
            f.awaitAnswer();
        }
    };

    pub fn member(f: *Fake) engine.Member {
        return .{
            .context = f,
            .advance = Adapter.advance,
            .answered = Adapter.answered,
            .awaitAnswer = Adapter.awaitAnswer,
            .lane = f.lane_of,
        };
    }
};

const Waits = struct {
    var calls: usize = 0;
    var lanes_at_call: usize = 0;
    var lanes_matched: usize = 0;
    var answered_at_call: usize = 0;
    var reply: ?usize = null;
    var arrive: []const *Fake = &.{};

    fn reset() void {
        calls = 0;
        lanes_at_call = 0;
        lanes_matched = 0;
        answered_at_call = 0;
        reply = null;
        arrive = &.{};
    }

    fn wait(lanes: []const *engine.Engine) ?usize {
        calls += 1;
        lanes_at_call = lanes.len;
        for (arrive) |f| {
            if (std.mem.indexOfScalar(*engine.Engine, lanes, f.lane_of) != null) lanes_matched += 1;
            if (f.ready) answered_at_call += 1;
            f.ready = true;
        }
        return reply;
    }
};

test "driveSet waits on all unfinished lanes at once only when none has an answer" {
    Waits.reset();
    var lane_a: engine.Engine = undefined;
    var lane_b: engine.Engine = undefined;
    var a = Fake{ .pends = 2, .lane_of = &lane_a };
    var b = Fake{ .pends = 1, .lane_of = &lane_b };
    var arrive = [_]*Fake{ &a, &b };
    Waits.arrive = &arrive;
    var members = [_]engine.Member{ Fake.member(&a), Fake.member(&b) };
    engine.driveSetWith(&members, Waits.wait);
    try std.testing.expectEqual(@as(usize, 1), Waits.calls);
    try std.testing.expectEqual(@as(usize, 2), Waits.lanes_at_call);
    try std.testing.expectEqual(@as(usize, 2), Waits.lanes_matched);
    try std.testing.expectEqual(@as(usize, 0), Waits.answered_at_call);
    try std.testing.expectEqual(@as(u8, 3), a.advances);
    try std.testing.expectEqual(@as(u8, 2), b.advances);
    try std.testing.expectEqual(@as(u8, 0), a.waits + b.waits);
}

test "driveSet keeps advancing without waiting while one unfinished member has an answer" {
    Waits.reset();
    var lane_a: engine.Engine = undefined;
    var lane_b: engine.Engine = undefined;
    var a = Fake{ .pends = 1, .lane_of = &lane_a, .ready = true };
    var b = Fake{ .pends = 1, .lane_of = &lane_b };
    var members = [_]engine.Member{ Fake.member(&a), Fake.member(&b) };
    engine.driveSetWith(&members, Waits.wait);
    try std.testing.expectEqual(@as(usize, 0), Waits.calls);
    try std.testing.expectEqual(@as(u8, 2), a.advances);
    try std.testing.expectEqual(@as(u8, 2), b.advances);
    try std.testing.expectEqual(@as(u8, 0), a.waits + b.waits);
}

test "driveSet of one member advances and awaits exactly as drive does" {
    var lane_a: engine.Engine = undefined;
    var twin = Fake{ .pends = 2, .lane_of = &lane_a };
    transition.drive(void, &twin);
    var solo = Fake{ .pends = 2, .lane_of = &lane_a };
    var members = [_]engine.Member{Fake.member(&solo)};
    engine.driveSet(&members);
    try std.testing.expectEqual(twin.advances, solo.advances);
    try std.testing.expectEqual(twin.waits, solo.waits);
    try std.testing.expectEqual(@as(u8, 1), solo.waits);
}

test "Member.of drives a fake resumable exactly as a hand-built Member does" {
    var lane_a: engine.Engine = undefined;
    var twin = Fake{ .pends = 2, .lane_of = &lane_a };
    var hand = [_]engine.Member{Fake.member(&twin)};
    engine.driveSet(&hand);
    var solo = Fake{ .pends = 2, .lane_of = &lane_a };
    const m: engine.Member = .of(Fake, &solo, &lane_a);
    try std.testing.expectEqual(@as(*anyopaque, &solo), m.context);
    try std.testing.expectEqual(@as(*engine.Engine, &lane_a), m.lane);
    var members = [_]engine.Member{m};
    engine.driveSet(&members);
    try std.testing.expectEqual(twin.advances, solo.advances);
    try std.testing.expectEqual(twin.waits, solo.waits);
    try std.testing.expectEqual(@as(u8, 1), solo.waits);
}

test "driveSet waits on only the lane the wait reports as failed" {
    Waits.reset();
    var lane_a: engine.Engine = undefined;
    var lane_b: engine.Engine = undefined;
    var a = Fake{ .pends = 1, .lane_of = &lane_a };
    var b = Fake{ .pends = 1, .lane_of = &lane_b };
    Waits.reply = 1;
    var members = [_]engine.Member{ Fake.member(&a), Fake.member(&b) };
    engine.driveSetWith(&members, Waits.wait);
    try std.testing.expectEqual(@as(usize, 1), Waits.calls);
    try std.testing.expectEqual(@as(u8, 0), a.waits);
    try std.testing.expectEqual(@as(u8, 1), b.waits);
}

test "driveSet drives a Run on a Store lane to the commit apply makes" {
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
            const by_set = [_]model_catalog.Entry{.{ .id = "run-by-set", .context_window = 100, .efforts = .{}, .provider = "openai" }};
            var set_save: Save = .{ .input = .{ .entries = &by_set, .etag = "\"set\"" } };
            var entered: transition.Run(Save) = undefined;
            try entered.enter(lane, &set_save, .{});
            var members = [_]engine.Member{entered.member()};
            try std.testing.expectEqual(&lane.engine, members[0].lane);
            engine.driveSet(&members);
            _ = try entered.leave(entered.outcome);
            try std.testing.expectEqual(@as(u64, 1), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 100), (try storage.modelFact(.{ .provider = "openai", .id = "run-by-set" })).?.context_window);

            var second = try store_core.enter(lane, .none);
            second.release();

            const by_apply = [_]model_catalog.Entry{.{ .id = "apply-after-set", .context_window = 200, .efforts = .{}, .provider = "openai" }};
            try transition.apply(lane, Save, .{ .entries = &by_apply, .etag = "\"apply\"" }, .{});
            try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 200), (try storage.modelFact(.{ .provider = "openai", .id = "apply-after-set" })).?.context_window);
        }
    }.run);
}
