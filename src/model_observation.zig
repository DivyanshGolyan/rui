const std = @import("std");
const connection = @import("connection.zig");

pub const Source = enum {
    catalog,
    pending,
    catalog_fallback,
    live,
};

pub const CatalogStatus = enum { idle, pending, validated, failed };
pub const Status = enum { accepted, pending, succeeded, unlisted, failed, superseded, unknown, stale_instance };
pub const Cause = enum { none, no_answer, unauthorized, not_found, refused, unreadable };

pub const Observation = union(enum) {
    pending,
    succeeded,
    unlisted,
    failed: Cause,
    superseded,
    unknown,

    pub fn listed(self: Observation) bool {
        return switch (self) {
            .succeeded, .unlisted, .failed => true,
            .pending, .superseded, .unknown => false,
        };
    }

    pub fn status(self: Observation) Status {
        return switch (self) {
            .pending => .pending,
            .succeeded => .succeeded,
            .unlisted => .unlisted,
            .failed => .failed,
            .superseded => .superseded,
            .unknown => .unknown,
        };
    }

    pub fn cause(self: Observation) Cause {
        return switch (self) {
            .failed => |why| why,
            .pending, .succeeded, .unlisted, .superseded, .unknown => .none,
        };
    }
};

pub const Availability = struct {
    connection: connection.Name,
    source: ?Source,
    refresh: Observation,
    listed: bool = false,
    refused: bool = false,

    pub fn confirmed(self: Availability) bool {
        return self.listed and !self.refused and self.source == .live and self.refresh == .succeeded;
    }

    pub fn catalogued(self: Availability) bool {
        const source = self.source orelse return false;
        return self.listed and !self.refused and switch (source) {
            .catalog, .catalog_fallback => true,
            .pending, .live => false,
        };
    }
};

test "a refresh observation carries the model list only once the refresh has ended, reports its own status, and names a cause only when it failed" {
    const Row = struct { observation: Observation, listed: bool, status: Status, cause: Cause };
    for ([_]Row{
        .{ .observation = .pending, .listed = false, .status = .pending, .cause = .none },
        .{ .observation = .succeeded, .listed = true, .status = .succeeded, .cause = .none },
        .{ .observation = .unlisted, .listed = true, .status = .unlisted, .cause = .none },
        .{ .observation = .{ .failed = .no_answer }, .listed = true, .status = .failed, .cause = .no_answer },
        .{ .observation = .{ .failed = .unauthorized }, .listed = true, .status = .failed, .cause = .unauthorized },
        .{ .observation = .{ .failed = .not_found }, .listed = true, .status = .failed, .cause = .not_found },
        .{ .observation = .{ .failed = .refused }, .listed = true, .status = .failed, .cause = .refused },
        .{ .observation = .{ .failed = .unreadable }, .listed = true, .status = .failed, .cause = .unreadable },
        .{ .observation = .superseded, .listed = false, .status = .superseded, .cause = .none },
        .{ .observation = .unknown, .listed = false, .status = .unknown, .cause = .none },
    }) |row| {
        try std.testing.expectEqual(row.listed, row.observation.listed());
        try std.testing.expectEqual(row.status, row.observation.status());
        try std.testing.expectEqual(row.cause, row.observation.cause());
    }
}
