//! What the Settings dialog last read about connections from the Host, and what its last draw of
//! the Connections reference showed. Both are kept by the terminal widget beside its model: the
//! first is fetched data, the second the widget's own memory of its frame. Nothing here is a choice
//! the person made.
const std = @import("std");
const connection = @import("connection.zig");
const keymap = @import("keymap.zig");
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

/// A connection action the toolbar under the Connections reference offers.
pub const Action = enum {
    add,
    edit,
    remove,

    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .add => comptime std.fmt.comptimePrint("{u} Add connection", .{keymap.letter(.add)}),
            .edit => comptime std.fmt.comptimePrint("{u} Edit", .{keymap.letter(.edit)}),
            .remove => comptime std.fmt.comptimePrint("{u} Remove", .{keymap.letter(.remove)}),
        };
    }

    pub fn shortcut(self: Action) u21 {
        return switch (self) {
            .add => keymap.letter(.add),
            .edit => keymap.letter(.edit),
            .remove => keymap.letter(.remove),
        };
    }
};

/// What the last draw showed: the saved entry behind each row, each connection's note and the
/// Host's restart line, so a tick redraws only when one of them moves, and the toolbar's actions.
pub const Drawn = struct {
    saved: [connection_projection.max_rows]?host_settings.SavedConnection = @splat(null),
    notes: [connection.max_served]Note = @splat(.{}),
    restart: RestartView = .idle,
    /// The toolbar's actions, in drawn order, so a click or shortcut names the action it hit.
    actions: []const Action = &.{},
};
