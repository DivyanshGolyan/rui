const std = @import("std");
const model_capability = @import("model_capability.zig");

pub const Effort = model_capability.ReasoningEffort;

pub const Known = struct {
    binding: u64,
    revision: u64,
    first: ?Effort,
    last: ?Effort,
    override: ?Effort,

    pub const none: u64 = 0;
    pub const empty: Known = .{ .binding = none, .revision = 0, .first = null, .last = null, .override = null };
};

pub const Request = struct {
    binding: u64,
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
    derive: ?u64,
    known: struct { columns: Columns, next: Known },
};

pub fn binding(provider: []const u8, dialect: []const u8, model: []const u8) u64 {
    var hash: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ provider, dialect, model }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    return (hash.final() >> 1) | 1;
}

pub fn plan(known: ?Known, request: Request) Plan {
    const state = known orelse return .{ .derive = request.binding };
    if (state.binding == Known.none) return .{ .known = .{
        .columns = .{ .previous = null, .override = null, .update = false },
        .next = .{ .binding = request.binding, .revision = request.revision, .first = request.effort, .last = request.effort, .override = request.override },
    } };
    if (state.binding != request.binding or state.revision != request.revision) return .{ .derive = request.binding };
    const update = if (!request.reports_update or request.effort == null)
        false
    else if (state.last == state.first)
        state.last != request.effort
    else if (state.last != request.effort and state.first != request.effort)
        true
    else
        return .{ .derive = request.binding };
    var next = state;
    next.last = request.effort;
    return .{ .known = .{ .columns = .{ .previous = state.last, .override = state.override, .update = update }, .next = next } };
}

test "the state row answers a call's effort columns or sends it to the history SQL" {
    const a = binding("openai", "responses", "gpt");
    const b = binding("openai", "responses", "other");
    const seen: Known = .{ .binding = a, .revision = 3, .first = .low, .last = .low, .override = .low };
    const moved: Known = .{ .binding = a, .revision = 3, .first = .low, .last = .high, .override = .high };
    const Case = struct { known: ?Known, request: Request, plan: Plan };
    const ask = struct {
        fn of(on: u64, revision: u64, effort: ?Effort, reports: bool) Request {
            return .{ .binding = on, .revision = revision, .effort = effort, .override = effort, .reports_update = reports };
        }
    };
    const cases = [_]Case{
        .{ .known = null, .request = ask.of(a, 3, .low, true), .plan = .{ .derive = a } },
        .{ .known = .empty, .request = ask.of(a, 1, .medium, true), .plan = .{ .known = .{
            .columns = .{ .previous = null, .override = null, .update = false },
            .next = .{ .binding = a, .revision = 1, .first = .medium, .last = .medium, .override = .medium },
        } } },
        .{ .known = seen, .request = ask.of(b, 3, .low, true), .plan = .{ .derive = b } },
        .{ .known = seen, .request = ask.of(a, 4, .low, true), .plan = .{ .derive = a } },
        .{ .known = seen, .request = ask.of(a, 3, .low, true), .plan = .{ .known = .{ .columns = .{ .previous = .low, .override = .low, .update = false }, .next = seen } } },
        .{ .known = seen, .request = ask.of(a, 3, .high, true), .plan = .{ .known = .{
            .columns = .{ .previous = .low, .override = .low, .update = true },
            .next = .{ .binding = a, .revision = 3, .first = .low, .last = .high, .override = .low },
        } } },
        .{ .known = seen, .request = ask.of(a, 3, .high, false), .plan = .{ .known = .{
            .columns = .{ .previous = .low, .override = .low, .update = false },
            .next = .{ .binding = a, .revision = 3, .first = .low, .last = .high, .override = .low },
        } } },
        .{ .known = seen, .request = ask.of(a, 3, null, true), .plan = .{ .known = .{
            .columns = .{ .previous = .low, .override = .low, .update = false },
            .next = .{ .binding = a, .revision = 3, .first = .low, .last = null, .override = .low },
        } } },
        .{ .known = moved, .request = ask.of(a, 3, .medium, true), .plan = .{ .known = .{
            .columns = .{ .previous = .high, .override = .high, .update = true },
            .next = .{ .binding = a, .revision = 3, .first = .low, .last = .medium, .override = .high },
        } } },
        .{ .known = moved, .request = ask.of(a, 3, .high, true), .plan = .{ .derive = a } },
        .{ .known = moved, .request = ask.of(a, 3, .low, true), .plan = .{ .derive = a } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.plan, plan(case.known, case.request));
}

test "a binding is never the no-call marker" {
    try std.testing.expect(binding("", "", "") != Known.none);
    try std.testing.expect(binding("a", "b", "c") <= std.math.maxInt(i64));
}
