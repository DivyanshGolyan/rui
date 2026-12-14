const std = @import("std");
const store = @import("store.zig");

pub const Value = store.Store.ActionValue;

pub const AttemptDelivery = struct { binding: store.ActionAttemptBinding, agents_md: []const store.AgentsMdCandidate = &.{} };

pub const Delivery = union(enum) {
    attempt: AttemptDelivery,
    core: store.ActionAttemptBinding,
};

pub const Settlement = union(enum) {
    attempt: store.ActionSettlement,
    core: bool,
};

pub fn deliver(database: *store.Store, delivery: Delivery, code: store.ActionResolutionCode, value: Value, faults: store.Faults) !Settlement {
    return switch (delivery) {
        .core => |binding| .{ .core = switch (value) {
            .text => |text| switch (code) {
                .succeeded => try database.succeedCoreCall(binding, text, faults),
                .failed => try database.failCoreCall(binding, text, faults),
                else => unreachable,
            },
            .parts => unreachable,
        } },
        .attempt => |attempt| .{ .attempt = try database.settleActionAttemptResult(attempt.binding, code, .{
            .value = value,
            .agents_md = attempt.agents_md,
        }, faults) },
    };
}

pub fn deliverContinuing(database: *store.Store, attempt: AttemptDelivery, code: store.ActionResolutionCode, value: Value, faults: store.Faults) !store.SettledThenAdmitted {
    return store.settleActionAttemptAdmitting(database, attempt.binding, code, .{ .value = value, .agents_md = attempt.agents_md }, faults);
}

test "core runners use the shared settlement boundary" {
    const sources = .{ @embedFile("read_transcript.zig"), @embedFile("stop_action_tool.zig") };
    inline for (sources) |source| {
        const production = source[0..std.mem.indexOf(u8, source, "\ntest ").?];
        inline for (.{ "succeed" ++ "CoreCall", "fail" ++ "CoreCall", "resolve" ++ "CoreCall", "settle" ++ "ActionAttempt" }) |entry| {
            try std.testing.expect(std.mem.indexOf(u8, production, entry) == null);
        }
    }
}
