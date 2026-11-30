//! Which view the session screen shows, as one table over plain state.
const std = @import("std");

pub const Kind = enum { feed, inspection, details, action, message };
pub const FileView = enum { inspection, details, action };

/// What the view decision reads: the current view and whether an Action is held.
pub const State = struct { view: Kind, held: bool };
pub const Event = union(enum) { show_message, leave_message, show_file: FileView, latest, adopt_action, release_action, withdraw_action };
/// `open` loads a file into the browsing document; `reopen_action` reloads the held Action and keeps how far it was read.
pub const Step = union(enum) { view: Kind, open: FileView, reopen_action };

/// The one decision table for the screen's view; every writer of `view` goes through it.
pub fn next(state: State, event: Event) Step {
    return switch (event) {
        .show_message => .{ .view = .message },
        .leave_message, .latest => if (state.held) .reopen_action else .{ .view = .feed },
        .show_file => |file| .{ .open = file },
        .adopt_action => if (state.view == .feed) .{ .open = .action } else .{ .view = state.view },
        .release_action => .{ .view = .feed },
        .withdraw_action => .{ .view = if (state.view == .action) .feed else state.view },
    };
}

test "SUI-242 the view table covers every view, with and without a held Action, against every event" {
    const feed: Step = .{ .view = .feed };
    const reopen: Step = .reopen_action;
    var covered: std.EnumSet(std.meta.Tag(Event)) = .empty;
    for (std.enums.values(Kind)) |view| for ([_]bool{ false, true }) |held| {
        const stay: Step = .{ .view = view };
        const left: Step = if (held) reopen else feed;
        for ([_]struct { Event, Step }{
            .{ .show_message, .{ .view = .message } },
            .{ .leave_message, left },
            .{ .{ .show_file = .inspection }, .{ .open = .inspection } },
            .{ .{ .show_file = .details }, .{ .open = .details } },
            .{ .{ .show_file = .action }, .{ .open = .action } },
            .{ .latest, left },
            .{ .adopt_action, if (view == .feed) .{ .open = .action } else stay },
            .{ .release_action, feed },
            .{ .withdraw_action, if (view == .action) feed else stay },
        }) |row| {
            covered.insert(std.meta.activeTag(row[0]));
            try std.testing.expectEqualDeep(row[1], next(.{ .view = view, .held = held }, row[0]));
        }
    };
    try std.testing.expect(covered.eql(.full));
}
