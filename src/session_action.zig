//! What a chat action does before its own effect runs: an Upgrade hold refuses the actions that
//! read the chat (recover, expand), and Escape and End go back one layer at a time.

const std = @import("std");
const session_keys = @import("session_keys.zig");
const session_upgrade = @import("session_upgrade.zig");
const Say = @import("marks.zig").Say;
const Draft = @import("slash_commands.zig").conversation.Draft;

pub const Action = session_keys.Action;

/// What the chat shows when the action comes; the shell reads each from its own owner.
pub const Facts = struct {
    upgrade: session_upgrade.Phase = .active,
    /// The Upgrade panel offers a cancel, so Escape cancels the Upgrade.
    upgrade_takes_escape: bool = false,
    /// What the draft is to the slash menu.
    draft: Draft = .message,
    /// The feed is followed and nothing else holds the screen (`settledView`), so Escape leaves.
    settled: bool = false,
    /// An opened message fills the screen.
    message_view: bool = false,
};

pub const Plan = union(enum) {
    /// The action's own effect.
    run,
    refused: Say,
    cancel_upgrade,
    /// A drawn slash menu closes first, and `clears` the draft when it is a slash word or command;
    /// with no menu drawn the chat goes `back`.
    close_menu: struct { clears: bool, back: Back },
    back: Back,
};

/// Going back drops an asked message read and puts the consent row on its selector, then asks to
/// leave when `leave`; staying, it goes `to` the feed from a message or to the newest.
pub const Back = struct { leave: bool, to: enum { feed, latest } };

pub fn plan(action: Action, facts: Facts) Plan {
    return switch (action) {
        .recover, .expand => if (facts.upgrade != .active) .{ .refused = session_upgrade.refusal(facts.upgrade) } else .run,
        .latest => .{ .back = .{ .leave = false, .to = .latest } },
        .close => if (facts.upgrade_takes_escape) .cancel_upgrade else .{ .close_menu = .{
            .clears = facts.draft != .message,
            .back = .{ .leave = facts.settled, .to = if (facts.message_view) .feed else .latest },
        } },
        else => .run,
    };
}

test "an Upgrade hold refuses only the actions that read the chat, and Escape goes back one layer at a time" {
    const Expected = union(enum) { run, refused, cancel_upgrade, close_menu: struct { clears: bool, back: Back }, back: Back };
    const Case = struct { action: Action, facts: Facts, expected: Expected };
    const cases = [_]Case{
        .{ .action = .recover, .facts = .{}, .expected = .run },
        .{ .action = .expand, .facts = .{}, .expected = .run },
        .{ .action = .recover, .facts = .{ .upgrade = .quiescing }, .expected = .refused },
        .{ .action = .expand, .facts = .{ .upgrade = .blocked }, .expected = .refused },
        .{ .action = .expand, .facts = .{ .upgrade = .reobserving }, .expected = .refused },
        .{ .action = .stop, .facts = .{ .upgrade = .blocked }, .expected = .run },
        .{ .action = .archive, .facts = .{ .upgrade = .quiescing }, .expected = .run },
        .{ .action = .next, .facts = .{ .upgrade = .blocked, .upgrade_takes_escape = true }, .expected = .run },
        .{ .action = .latest, .facts = .{ .upgrade_takes_escape = true, .settled = true, .message_view = true }, .expected = .{ .back = .{ .leave = false, .to = .latest } } },
        .{ .action = .close, .facts = .{ .upgrade = .quiescing, .upgrade_takes_escape = true, .settled = true }, .expected = .cancel_upgrade },
        .{ .action = .close, .facts = .{}, .expected = .{ .close_menu = .{ .clears = false, .back = .{ .leave = false, .to = .latest } } } },
        .{ .action = .close, .facts = .{ .draft = .word }, .expected = .{ .close_menu = .{ .clears = true, .back = .{ .leave = false, .to = .latest } } } },
        .{ .action = .close, .facts = .{ .draft = .command }, .expected = .{ .close_menu = .{ .clears = true, .back = .{ .leave = false, .to = .latest } } } },
        .{ .action = .close, .facts = .{ .settled = true }, .expected = .{ .close_menu = .{ .clears = false, .back = .{ .leave = true, .to = .latest } } } },
        .{ .action = .close, .facts = .{ .message_view = true }, .expected = .{ .close_menu = .{ .clears = false, .back = .{ .leave = false, .to = .feed } } } },
        .{ .action = .close, .facts = .{ .upgrade = .blocked, .settled = true, .message_view = true }, .expected = .{ .close_menu = .{ .clears = false, .back = .{ .leave = true, .to = .feed } } } },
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
