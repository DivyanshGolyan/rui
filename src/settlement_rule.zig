//! Whether a model Operation's output may still settle: the facts the Store holds for the Operation, read in the
//! settlement's own transaction, must still describe the attempt the Host bound. store/domain/model_settlement.zig
//! reads the facts.
const std = @import("std");

pub const Refusal = error{ CorruptStore, StaleAttemptBinding };

/// The Operation's success facts as the Store holds them.
pub const Stored = struct {
    /// The Operation's success facts were found.
    found: bool,
    /// The Session revision the Operation was admitted under is still there.
    frozen: bool,
    /// The Operation's tool set holds a tool no owner can run, which no admission writes.
    invalid_owner: bool,
    /// The Operation's Session is filling from a history import.
    importing: bool,
};

/// The imported item a settlement claims to settle.
pub const Imported = struct {
    /// The item is its import's next.
    next: bool,
    /// The item's Session is the attempt's.
    same_session: bool,
};

/// A missing row or an impossible tool set is a damaged Store; anything else that disagrees means the attempt
/// was superseded. A settlement claims an imported item exactly when its Session imports, and then only the
/// import's next item, in the attempt's own Session.
pub fn admits(stored: Stored, imported: ?Imported) Refusal!void {
    if (!stored.found) return error.CorruptStore;
    if (!stored.frozen) return error.StaleAttemptBinding;
    if (stored.invalid_owner) return error.CorruptStore;
    if (stored.importing != (imported != null)) return error.StaleAttemptBinding;
    const item = imported orelse return;
    if (!item.next or !item.same_session) return error.StaleAttemptBinding;
}

test "a settlement admits only the Operation the Store still holds for its attempt" {
    const whole: Stored = .{ .found = true, .frozen = true, .invalid_owner = false, .importing = false };
    const importing: Stored = .{ .found = true, .frozen = true, .invalid_owner = false, .importing = true };
    const next: Imported = .{ .next = true, .same_session = true };
    const Case = struct { stored: Stored, imported: ?Imported = null, refusal: ?Refusal };
    const cases = [_]Case{
        .{ .stored = whole, .refusal = null },
        .{ .stored = importing, .imported = next, .refusal = null },
        .{ .stored = .{ .found = false, .frozen = true, .invalid_owner = false, .importing = false }, .refusal = error.CorruptStore },
        // A missing row is damage even when every other fact also disagrees.
        .{ .stored = .{ .found = false, .frozen = false, .invalid_owner = true, .importing = true }, .refusal = error.CorruptStore },
        .{ .stored = .{ .found = true, .frozen = false, .invalid_owner = false, .importing = false }, .refusal = error.StaleAttemptBinding },
        .{ .stored = .{ .found = true, .frozen = false, .invalid_owner = true, .importing = false }, .refusal = error.StaleAttemptBinding },
        .{ .stored = .{ .found = true, .frozen = true, .invalid_owner = true, .importing = false }, .refusal = error.CorruptStore },
        .{ .stored = .{ .found = true, .frozen = true, .invalid_owner = true, .importing = true }, .imported = next, .refusal = error.CorruptStore },
        .{ .stored = importing, .refusal = error.StaleAttemptBinding },
        .{ .stored = whole, .imported = next, .refusal = error.StaleAttemptBinding },
        .{ .stored = importing, .imported = .{ .next = false, .same_session = true }, .refusal = error.StaleAttemptBinding },
        .{ .stored = importing, .imported = .{ .next = true, .same_session = false }, .refusal = error.StaleAttemptBinding },
        .{ .stored = importing, .imported = .{ .next = false, .same_session = false }, .refusal = error.StaleAttemptBinding },
    };
    for (cases) |case| {
        if (case.refusal) |refusal| {
            try std.testing.expectError(refusal, admits(case.stored, case.imported));
        } else try admits(case.stored, case.imported);
    }
}
