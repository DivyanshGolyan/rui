const std = @import("std");

const Store = @import("bounded.zig").Bounded(@import("store_path.zig").max_bytes);
const Choice = @import("chat_choice.zig").Choice;

pub const Intent = struct { text: []const u8, remember: ?Remember = null };

pub const Original = struct {
    key: [36]u8,
    store: Store,
};

pub const Accepted = struct { store: Store, choice: Choice };
pub const Resolved = struct { original: Original, accepted: bool, choice: ?Choice = null };

pub const Remember = struct {
    revision: ?u64,
    connection: @import("connection.zig").Name,
    also_default_effort: bool = false,

    pub fn confirmed(self: Remember, accepted: Accepted) ?Confirmed {
        if (!self.connection.eql(accepted.choice.connection)) return null;
        return .{ .revision = self.revision, .accepted = accepted, .also_default_effort = self.also_default_effort };
    }
};

pub const Confirmed = struct { revision: ?u64, accepted: Accepted, also_default_effort: bool };

pub const Outcome = union(enum) {
    accepted: ?Accepted,
    rejected,
    not_sent,
    unconfirmed: Original,
};

pub fn failed(original: Original, may_have_reached_host: bool) Outcome {
    return if (may_have_reached_host) .{ .unconfirmed = original } else .not_sent;
}

test "SUI-135 configure failure retains the original key exactly when the outcome is uncertain" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const original: Original = .{ .key = key, .store = try .from("/store-a") };
    for ([_]bool{ false, true }) |may_have_reached_host| {
        const actual = failed(original, may_have_reached_host);
        if (may_have_reached_host) {
            try std.testing.expectEqual(key, actual.unconfirmed.key);
            try std.testing.expect(actual.unconfirmed.store.eql("/store-a"));
        } else try std.testing.expect(actual == .not_sent);
    }
}
