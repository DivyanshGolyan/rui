const std = @import("std");

pub const Refusal = error{ CorruptStore, StaleAttemptBinding };

pub const Stored = struct {
    found: bool,
    frozen: bool,
    invalid_owner: bool,
    importing: bool,
};

pub const Imported = struct {
    next: bool,
    same_session: bool,
};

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
