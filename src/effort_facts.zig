const std = @import("std");
const model_capability = @import("model_capability.zig");

pub const Effort = model_capability.ReasoningEffort;

pub const Newest = union(enum) {
    none,
    rederive,
    call: struct {
        same_binding: bool,
        revision: u64,
        first: ?Effort,
        last: ?Effort,
        override: ?Effort,
    },
};

pub const Request = struct {
    revision: u64,
    effort: ?Effort,
    override: ?Effort,
    reports_update: bool,
};

pub const Columns = struct {
    previous: ?Effort,
    override: ?Effort,
    update: bool,
};

pub const Plan = union(enum) {
    derive,
    known: struct { columns: Columns, revision: u64, first: ?Effort },
};

pub fn plan(newest: Newest, request: Request) Plan {
    const call = switch (newest) {
        .rederive => return .derive,
        .none => return .{ .known = .{
            .columns = .{ .previous = null, .override = null, .update = false },
            .revision = request.revision,
            .first = request.effort,
        } },
        .call => |call| call,
    };
    if (!call.same_binding or call.revision != request.revision) return .derive;
    const update = if (!request.reports_update or request.effort == null)
        false
    else if (call.last == call.first)
        call.last != request.effort
    else if (call.last != request.effort and call.first != request.effort)
        true
    else
        return .derive;
    return .{ .known = .{
        .columns = .{ .previous = call.last, .override = call.override, .update = update },
        .revision = call.revision,
        .first = call.first,
    } };
}

test "the newest call answers a call's effort columns or sends it to the history SQL" {
    const seen: Newest = .{ .call = .{ .same_binding = true, .revision = 3, .first = .low, .last = .low, .override = .low } };
    const moved: Newest = .{ .call = .{ .same_binding = true, .revision = 3, .first = .low, .last = .high, .override = .high } };
    const elsewhere: Newest = .{ .call = .{ .same_binding = false, .revision = 3, .first = .low, .last = .low, .override = .low } };
    const Case = struct { newest: Newest, request: Request, plan: Plan };
    const ask = struct {
        fn of(revision: u64, effort: ?Effort, reports: bool) Request {
            return .{ .revision = revision, .effort = effort, .override = effort, .reports_update = reports };
        }
    };
    const answer = struct {
        fn of(previous: ?Effort, override: ?Effort, update: bool) Plan {
            return .{ .known = .{ .columns = .{ .previous = previous, .override = override, .update = update }, .revision = 3, .first = .low } };
        }
    };
    const cases = [_]Case{
        .{ .newest = .rederive, .request = ask.of(3, .low, true), .plan = .derive },
        .{ .newest = .none, .request = ask.of(1, .medium, true), .plan = .{ .known = .{
            .columns = .{ .previous = null, .override = null, .update = false },
            .revision = 1,
            .first = .medium,
        } } },
        .{ .newest = elsewhere, .request = ask.of(3, .low, true), .plan = .derive },
        .{ .newest = seen, .request = ask.of(4, .low, true), .plan = .derive },
        .{ .newest = seen, .request = ask.of(3, .low, true), .plan = answer.of(.low, .low, false) },
        .{ .newest = seen, .request = ask.of(3, .high, true), .plan = answer.of(.low, .low, true) },
        .{ .newest = seen, .request = ask.of(3, .high, false), .plan = answer.of(.low, .low, false) },
        .{ .newest = seen, .request = ask.of(3, null, true), .plan = answer.of(.low, .low, false) },
        .{ .newest = moved, .request = ask.of(3, .medium, true), .plan = answer.of(.high, .high, true) },
        .{ .newest = moved, .request = ask.of(3, .high, true), .plan = .derive },
        .{ .newest = moved, .request = ask.of(3, .low, true), .plan = .derive },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.plan, plan(case.newest, case.request));
}
