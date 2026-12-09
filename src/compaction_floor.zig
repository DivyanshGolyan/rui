//! Which history floor a model admission reads before it freezes its offer. store/domain/model_admission.zig reads
//! the floor this names.
const std = @import("std");
const turn_policy = @import("turn_policy.zig");

pub const Read = enum {
    /// Search below the previous compaction's floor: its summary still overflowed the context.
    deepen,
    /// Take the floor the Session's history already holds.
    inherit,
    /// A response reads no floor.
    none,
};

/// A compaction that follows a compaction of the same model whose Turn is still active and overflowed the context
/// must drop more history than that one did; any other compaction keeps the Session's floor.
pub fn of(purpose: turn_policy.Purpose, previous: ?turn_policy.Previous) Read {
    if (purpose != .compaction) return .none;
    const before = previous orelse return .inherit;
    return if (before.purpose == .compaction and before.context_overflow and before.turn_active) .deepen else .inherit;
}

test "a compaction deepens the floor only after an active compaction that overflowed" {
    const purposes = [_]turn_policy.Purpose{ .assistant_response, .compaction };
    for (purposes) |purpose| {
        try std.testing.expectEqual(if (purpose == .compaction) Read.inherit else Read.none, of(purpose, null));
        for (purposes) |before| for ([_]bool{ false, true }) |overflow| for ([_]bool{ false, true }) |active| for ([_]bool{ false, true }) |same_prefix| {
            const previous: turn_policy.Previous = .{ .purpose = before, .context_overflow = overflow, .turn_active = active, .same_input_prefix = same_prefix };
            const expected: Read = if (purpose != .compaction) .none else if (before == .compaction and overflow and active) .deepen else .inherit;
            try std.testing.expectEqual(expected, of(purpose, previous));
        };
    }
    // The rows that name the rule outright.
    try std.testing.expectEqual(Read.deepen, of(.compaction, .{ .purpose = .compaction, .context_overflow = true, .turn_active = true, .same_input_prefix = false }));
    try std.testing.expectEqual(Read.inherit, of(.compaction, .{ .purpose = .compaction, .context_overflow = true, .turn_active = false, .same_input_prefix = false }));
    try std.testing.expectEqual(Read.inherit, of(.compaction, .{ .purpose = .compaction, .context_overflow = false, .turn_active = true, .same_input_prefix = true }));
    try std.testing.expectEqual(Read.inherit, of(.compaction, .{ .purpose = .assistant_response, .context_overflow = true, .turn_active = true, .same_input_prefix = true }));
    try std.testing.expectEqual(Read.none, of(.assistant_response, .{ .purpose = .compaction, .context_overflow = true, .turn_active = true, .same_input_prefix = false }));
}
