//! Which part of the Settings dialog the person has open: its rows, or one of the references a row
//! leads to. The dialog's widget draws whichever this names; only the person's keys and clicks move it.
const std = @import("std");

pub const Reference = enum { keys, connections };

/// The dialog's rows, top to bottom.
pub const Row = enum { model, effort, permissions, notifications, sign_in, version, memory, keys, connections };

pub const State = struct {
    open: ?Reference = null,
    /// The entry of the open reference the person is on (a key, a connection); opening one starts at the top.
    picked: usize = 0,

    pub fn referenceOpen(self: State) bool {
        return self.open != null;
    }

    pub fn connectionsOpen(self: State) bool {
        return self.open == .connections;
    }

    pub fn pickedEntry(self: State) usize {
        return self.picked;
    }

    pub fn update(self: *State, event: Event) void {
        switch (event) {
            .opened => |reference| self.* = .{ .open = reference },
            .closed => self.* = .{},
            .picked => |entry| self.picked = entry,
        }
    }
};

pub const Event = union(enum) {
    /// The person activated the Keys or Connections row.
    opened: Reference,
    /// The person left the reference, or the dialog closed it.
    closed,
    /// The person moved to another entry of the open reference (keys or a click).
    picked: usize,
};

test "the open reference and the entry picked in it follow the person's last open, close or pick" {
    const Case = struct { from: ?Reference, picked: usize = 0, event: Event, open: ?Reference, connections: bool, now_picked: usize = 0 };
    for ([_]Case{
        .{ .from = null, .event = .{ .opened = .keys }, .open = .keys, .connections = false },
        .{ .from = null, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .keys, .picked = 3, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .connections, .picked = 2, .event = .{ .opened = .connections }, .open = .connections, .connections = true },
        .{ .from = .connections, .picked = 2, .event = .closed, .open = null, .connections = false },
        .{ .from = null, .event = .closed, .open = null, .connections = false },
        .{ .from = .connections, .event = .{ .picked = 4 }, .open = .connections, .connections = true, .now_picked = 4 },
        .{ .from = .keys, .picked = 4, .event = .{ .picked = 1 }, .open = .keys, .connections = false, .now_picked = 1 },
    }) |case| {
        var state: State = .{ .open = case.from, .picked = case.picked };
        state.update(case.event);
        try std.testing.expectEqual(case.open, state.open);
        try std.testing.expectEqual(case.open != null, state.referenceOpen());
        try std.testing.expectEqual(case.connections, state.connectionsOpen());
        try std.testing.expectEqual(case.now_picked, state.picked);
    }
}
