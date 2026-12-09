const std = @import("std");
const connection = @import("connection.zig");
const connection_projection = @import("connection_settings_rows.zig");
const host_settings = @import("host_start.zig");
const protocol = @import("protocol.zig");
const Note = @import("connections_panel.zig").Note;

pub const Snapshot = struct { facts: protocol.Connections, now: u64 };
pub const RestartView = union(enum) { idle, running, done: @import("host_activation.zig").Category };

pub const Fetched = struct {
    facts: ?Snapshot = null,
    saved: ?host_settings.SavedConnections = null,
    saved_unreadable: bool = false,
    changed: bool = false,
};

pub const Button = enum {
    add,
    restart,

    pub fn bit(self: Button) u8 {
        return @as(u8, 1) << @backingInt(self);
    }

    pub fn label(self: Button) []const u8 {
        return switch (self) {
            .add => "Add connection",
            .restart => "Restart Host",
        };
    }
};

pub const Drawn = struct {
    saved: [connection_projection.max_rows]?host_settings.SavedConnection = @splat(null),
    notes: [connection.max_served]Note = @splat(.{}),
    restart: RestartView = .idle,
    live: u8 = 0,
};
