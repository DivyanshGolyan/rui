//! The sign-in attempt the worker thread runs: what the form held when the person submitted it, the connection
//! the last attempt saved, and how the attempt ended. Runtime the worker reads and writes, not a person's choice.
const std = @import("std");
const core = @import("sign_in.zig");
const host_start = @import("host_start.zig");
const host_launch = @import("host_launch.zig");
const protocol = @import("protocol.zig");
const selection = @import("new_session_selection.zig");

pub const Activation = struct {
    binding: selection.Binding,
    store: protocol.Bounded(protocol.max_store_bytes),
    default_failed: bool = false,
    launch: ?host_launch.Result = null,
    pending: bool = false,
};
/// The submitted inputs, copied so the worker never reads the live form.
pub const Frozen = struct { intent: selection.Intent, provider: core.Provider, model: []const u8, key: host_start.ConnectionKey, endpoint: host_start.EndpointEdit };
pub const Published = struct { defaults: anyerror!void, activation: anyerror!Activation, connection: ?host_start.ConnectionSave = null };
pub const Outcome = union(enum) { cancelled, failed: struct { cause: anyerror, shown: ?core.Failure = null }, published: Published };

frozen: ?Frozen = null,
saved: ?host_start.ConnectionSave = null,
outcome: ?Outcome = null,

/// The connection a retry reuses: the one the last attempt saved, even when its save is uncertain.
pub fn savedConnection(self: *const @This()) ?*const host_start.Connection {
    if (self.saved) |*saved_| return switch (saved_.*) {
        .saved => &saved_.saved,
        .uncertain => &saved_.uncertain.connection,
        .failed => null,
    };
    return null;
}

test "a failed save leaves no connection to reuse" {
    var run: @This() = .{ .saved = .{ .saved = .{} } };
    try std.testing.expect(run.savedConnection() != null);
    run.saved = .{ .failed = .{ .cause = error.AccessDenied } };
    try std.testing.expect(run.savedConnection() == null);
}
