//! Which part of the Settings dialog the person has open: its rows, or one of the references a row
//! leads to. The dialog's widget draws whichever this names; only the person's keys and clicks move it.
const std = @import("std");

pub const Reference = enum { keys, connections };

/// The dialog's rows, top to bottom.
pub const Row = enum { model, effort, permissions, notifications, sign_in, version, memory, keys, connections };

pub const State = struct {
    open: ?Reference = null,

    pub fn referenceOpen(self: State) bool {
        return self.open != null;
    }

    pub fn connectionsOpen(self: State) bool {
        return self.open == .connections;
    }

    pub fn update(self: *State, event: Event) void {
        self.open = switch (event) {
            .opened => |reference| reference,
            .closed => null,
        };
    }
};

pub const Event = union(enum) {
    /// The person activated the Keys or Connections row.
    opened: Reference,
    /// The person left the reference, or the dialog closed it.
    closed,
};

test "the open reference follows the person's last open or close" {
    const Case = struct { from: ?Reference, event: Event, open: ?Reference, connections: bool };
    for ([_]Case{
        .{ .from = null, .event = .{ .opened = .keys }, .open = .keys, .connections = false },
        .{ .from = null, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .keys, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .connections, .event = .closed, .open = null, .connections = false },
        .{ .from = null, .event = .closed, .open = null, .connections = false },
    }) |case| {
        var state: State = .{ .open = case.from };
        state.update(case.event);
        try std.testing.expectEqual(case.open, state.open);
        try std.testing.expectEqual(case.open != null, state.referenceOpen());
        try std.testing.expectEqual(case.connections, state.connectionsOpen());
    }
}
