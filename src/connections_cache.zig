const std = @import("std");
const connection = @import("connection.zig");
const connection_projection = @import("connection_settings_rows.zig");
const host_settings = @import("host_start.zig");
const protocol = @import("protocol.zig");
const Note = @import("connections_panel.zig").Note;

pub const Snapshot = struct {
    facts: protocol.Connections,
    now: u64,

    pub fn sameRoutes(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.facts.len != other.facts.len) return false;
        for (self.facts.slice(), other.facts.slice()) |a, b| if (!a.name.eql(b.name) or a.route != b.route) return false;
        return true;
    }
};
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

const SignOut = @import("chatgpt_plan_login.zig").BuiltinMethod;

pub const Target = union(enum) {
    saved: host_settings.SavedConnection,
    loaded: struct { name: connection.Name, sign_out: ?SignOut },

    pub fn from(row: connection_projection.Row) Target {
        if (row.saved) |saved| return .{ .saved = saved.* };
        return .{ .loaded = .{
            .name = row.name,
            .sign_out = if (row.retired) null else SignOut.fromConnection(row.name, row.loaded.?.route),
        } };
    }

    pub fn name(self: *const Target) *const connection.Name {
        return switch (self.*) {
            inline else => |*item| &item.name,
        };
    }

    pub fn signOut(self: *const Target) ?SignOut {
        return if (self.* == .loaded) self.loaded.sign_out else null;
    }

    pub fn resolve(self: *const Target, rows: []const connection_projection.Row) ?connection_projection.Row {
        for (rows) |row| {
            if (!row.name.eql(self.name().*)) continue;
            const current = from(row);
            const matches = switch (self.*) {
                .saved => |saved| current == .saved and std.mem.eql(u8, &saved.revision, &current.saved.revision),
                .loaded => current == .loaded and current.signOut() == self.signOut(),
            };
            return if (matches) row else null;
        }
        return null;
    }
};

pub const Drawn = struct {
    targets: [connection_projection.max_rows]Target = undefined,
    len: usize = 0,
    notes: [connection.max_served]Note = @splat(.{}),
    restart: RestartView = .idle,
    live: u8 = 0,
};
