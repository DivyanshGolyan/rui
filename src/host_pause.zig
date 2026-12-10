const std = @import("std");

const ns_per_ms: u64 = 1_000_000;

pub const Reply = union(enum) {
    acknowledged,
    draining: u64,
    instance_changed,
    unavailable,
};

pub const Retiring = struct { within_ns: u64, drained: bool };

pub const Refusal = enum {
    instance_changed,
    unavailable,

    pub fn words(self: Refusal) []const u8 {
        return switch (self) {
            .instance_changed => "rui: Host instance changed; replacement was not paused. Inspect rui host status before any new intent.\n",
            .unavailable => "rui: Host pause unavailable; shutdown/completion unconfirmed. Inspect rui host status; do not switch the retry target.\n",
        };
    }
};

pub const Landing = union(enum) {
    retiring: Retiring,
    refused: Refusal,
};

pub fn land(reply: Reply, now_unix_ms: i64, drain_asked: bool, shutdown_ns: u64) Landing {
    return switch (reply) {
        .acknowledged => .{ .retiring = .{ .within_ns = shutdown_ns, .drained = drain_asked } },
        .draining => |until_unix_ms| {
            const now: u64 = @intCast(@max(0, now_unix_ms));
            return .{ .retiring = .{ .within_ns = ((until_unix_ms -| now) *| ns_per_ms) +| shutdown_ns, .drained = true } };
        },
        .instance_changed => .{ .refused = .instance_changed },
        .unavailable => .{ .refused = .unavailable },
    };
}

test "a pause reply waits the shutdown grace for retirement, plus what is left of a drain, or refuses a changed or unavailable Host" {
    const max = std.math.maxInt(u64);
    const shutdown_ns: u64 = 10_000_000_000;
    const Row = struct { reply: Reply, at: i64, drain_asked: bool, want: Landing };
    for ([_]Row{
        .{ .reply = .acknowledged, .at = 1_000, .drain_asked = false, .want = .{ .retiring = .{ .within_ns = shutdown_ns, .drained = false } } },
        .{ .reply = .acknowledged, .at = 1_000, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = 5_000 }, .at = 1_000, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = 4_000 * ns_per_ms + shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = 5_000 }, .at = 1_000, .drain_asked = false, .want = .{ .retiring = .{ .within_ns = 4_000 * ns_per_ms + shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = 1_000 }, .at = 1_000, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = 1_000 }, .at = 9_000, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = 5_000 }, .at = -7, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = 5_000 * ns_per_ms + shutdown_ns, .drained = true } } },
        .{ .reply = .{ .draining = max }, .at = 0, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = max, .drained = true } } },
        .{ .reply = .{ .draining = max / ns_per_ms }, .at = 0, .drain_asked = true, .want = .{ .retiring = .{ .within_ns = max, .drained = true } } },
        .{ .reply = .instance_changed, .at = 0, .drain_asked = true, .want = .{ .refused = .instance_changed } },
        .{ .reply = .unavailable, .at = 0, .drain_asked = false, .want = .{ .refused = .unavailable } },
    }) |row| try std.testing.expectEqualDeep(row.want, land(row.reply, row.at, row.drain_asked, shutdown_ns));
}

test "a refused pause says the replacement was not paused when the instance changed, and not to switch target when the pause was unavailable" {
    const Row = struct { refusal: Refusal, want: []const u8 };
    for ([_]Row{
        .{ .refusal = .instance_changed, .want = "rui: Host instance changed; replacement was not paused. Inspect rui host status before any new intent.\n" },
        .{ .refusal = .unavailable, .want = "rui: Host pause unavailable; shutdown/completion unconfirmed. Inspect rui host status; do not switch the retry target.\n" },
    }) |row| try std.testing.expectEqualStrings(row.want, row.refusal.words());
}
