//! What the Settings dialog last read about connections from the Host, and what its last draw of
//! the Connections reference showed. Both are kept by the terminal widget beside its model: the
//! first is fetched data, the second the widget's own memory of its frame. Nothing here is a choice
//! the person made.
const std = @import("std");
const connection = @import("connection.zig");
const connection_projection = @import("connection_settings_rows.zig");
const host_settings = @import("host_start.zig");
const protocol = @import("protocol.zig");
const Note = @import("connections_panel.zig").Note;

pub const Snapshot = struct { facts: protocol.Connections, now: u64 };
pub const RestartView = union(enum) { idle, running, done: @import("host_activation.zig").Category };

/// The Host's answers: the connections it serves, the saved list, and whether either changed
/// since the reference was last drawn.
pub const Fetched = struct {
    facts: ?Snapshot = null,
    saved: ?host_settings.SavedConnections = null,
    saved_unreadable: bool = false,
    changed: bool = false,
};

/// A button on the Connections reference. The selected connection's own buttons sit on a row under it, Remove apart at
/// the row's end; Add connection ends the list; Restart Host sits in the Host's group below. Its place in this enum is its
/// place in Tab order, which is the order the page shows them.
pub const Button = enum {
    edit,
    check,
    up,
    down,
    remove,
    add,
    restart,

    pub const per_connection = [_]Button{ .edit, .check, .up, .down, .remove };

    pub fn bit(self: Button) u8 {
        return @as(u8, 1) << @backingInt(self);
    }

    pub fn label(self: Button) []const u8 {
        return switch (self) {
            .add => "Add connection",
            .restart => "Restart Host",
            .edit => "Edit",
            .remove => "Remove",
            .check => "Check",
            .up => "Move up",
            .down => "Move down",
        };
    }
};

/// What the last draw showed: the saved entry behind each row, each connection's note and the
/// Host's restart line, so a tick redraws only when one of them moves, and the toolbar's actions.
pub const Drawn = struct {
    saved: [connection_projection.max_rows]?host_settings.SavedConnection = @splat(null),
    notes: [connection.max_served]Note = @splat(.{}),
    restart: RestartView = .idle,
    /// Bit N set when button N (`Button` order) acts now, as last drawn, so Tab skips the idle ones.
    live: u8 = 0,
};
