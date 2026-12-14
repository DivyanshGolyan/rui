const std = @import("std");
const session_keys = @import("session_keys.zig");
const session_upgrade = @import("session_upgrade.zig");
const Say = @import("marks.zig").Say;
const Draft = @import("slash_commands.zig").conversation.Draft;

pub const Action = session_keys.Action;

pub const Facts = struct {
    upgrade: session_upgrade.Phase = .active,
    upgrade_takes_escape: bool = false,
    draft: Draft = .message,
    settled: bool = false,
};

pub const Plan = union(enum) {
    run,
    refused: Say,
    cancel_upgrade,
    close_menu: struct { clears: bool, back: Back },
    back: Back,
};

pub const Back = enum { latest, history, list };

pub fn plan(action: Action, facts: Facts) Plan {
    return switch (action) {
        .recover => if (facts.upgrade != .active) .{ .refused = session_upgrade.refusal(facts.upgrade) } else .run,
        .latest => .{ .back = .latest },
        .close, .back_to_list => if (facts.upgrade_takes_escape) .cancel_upgrade else .{ .close_menu = .{
            .clears = facts.draft != .message,
            .back = if (!facts.settled) .latest else if (action == .back_to_list) .list else .history,
        } },
        else => .run,
    };
}

test "an Upgrade hold refuses only the actions that read the chat, and Escape goes back one layer at a time" {
    const Expected = union(enum) { run, refused, cancel_upgrade, close_menu: struct { clears: bool, back: Back }, back: Back };
    const Case = struct { action: Action, facts: Facts, expected: Expected };
    const cases = [_]Case{
        .{ .action = .recover, .facts = .{}, .expected = .run },
        .{ .action = .recover, .facts = .{ .upgrade = .quiescing }, .expected = .refused },
        .{ .action = .stop, .facts = .{ .upgrade = .blocked }, .expected = .run },
        .{ .action = .archive, .facts = .{ .upgrade = .quiescing }, .expected = .run },
        .{ .action = .next, .facts = .{ .upgrade = .blocked, .upgrade_takes_escape = true }, .expected = .run },
        .{ .action = .latest, .facts = .{ .upgrade_takes_escape = true, .settled = true }, .expected = .{ .back = .latest } },
        .{ .action = .close, .facts = .{ .upgrade = .quiescing, .upgrade_takes_escape = true, .settled = true }, .expected = .cancel_upgrade },
        .{ .action = .close, .facts = .{}, .expected = .{ .close_menu = .{ .clears = false, .back = .latest } } },
        .{ .action = .close, .facts = .{ .draft = .word }, .expected = .{ .close_menu = .{ .clears = true, .back = .latest } } },
        .{ .action = .close, .facts = .{ .draft = .command }, .expected = .{ .close_menu = .{ .clears = true, .back = .latest } } },
        .{ .action = .close, .facts = .{ .settled = true }, .expected = .{ .close_menu = .{ .clears = false, .back = .history } } },
        .{ .action = .back_to_list, .facts = .{}, .expected = .{ .close_menu = .{ .clears = false, .back = .latest } } },
        .{ .action = .back_to_list, .facts = .{ .settled = true }, .expected = .{ .close_menu = .{ .clears = false, .back = .list } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        const got = plan(case.action, case.facts);
        try std.testing.expectEqualStrings(@tagName(case.expected), @tagName(got));
        switch (case.expected) {
            .run, .cancel_upgrade => {},
            .refused => try std.testing.expectEqualStrings(session_upgrade.refusal(case.facts.upgrade).words, got.refused.words),
            .close_menu => |close| {
                try std.testing.expectEqual(close.clears, got.close_menu.clears);
                try std.testing.expectEqual(close.back, got.close_menu.back);
            },
            .back => |back| try std.testing.expectEqual(back, got.back),
        }
    }
}
