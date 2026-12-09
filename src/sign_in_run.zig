const std = @import("std");
const core = @import("sign_in.zig");
const landing = @import("sign_in_landing.zig");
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

    fn host(self: *const Activation) landing.Host {
        if (self.launch) |*launch| if (launch.outcome == .failed) return .failed;
        return if (self.pending) .pending else .active;
    }
};
pub const Frozen = struct { intent: selection.Intent, provider: core.Provider, model: []const u8, key: host_start.ConnectionKey, endpoint: host_start.EndpointEdit };
pub const Published = struct {
    defaults: anyerror!void,
    activation: anyerror!Activation,
    connection: ?host_start.ConnectionSave = null,

    pub fn landed(self: *const Published, saved: bool) landing.Facts {
        return .{
            .connection = if (self.connection) |connection| switch (connection) {
                .saved => .saved,
                .uncertain => .uncertain,
                .failed => |failure| if (failure.cleanup == null) .failed else .failed_uncleaned,
            } else null,
            .default_failed = if (self.defaults) |_| false else |_| true,
            .host = if (self.activation) |*activation| activation.host() else |_| .failed,
            .saved = saved,
        };
    }
};
pub const Outcome = union(enum) { cancelled, failed: struct { cause: anyerror, shown: ?core.Failure = null }, published: Published };

frozen: ?Frozen = null,
saved: ?host_start.ConnectionSave = null,
outcome: ?Outcome = null,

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

test "a published sign-in reads its connection, default and Host as the facts its landing judges" {
    const started: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined } } } };
    const refused: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
    const pending: Activation = .{ .binding = .{}, .store = .{}, .pending = true };
    const serving: Activation = .{ .binding = .{}, .store = .{} };
    const Row = struct { published: Published, saved: bool, want: landing.Facts };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = started }, .saved = true, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = true } },
        .{ .published = .{ .defaults = {}, .activation = pending }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .pending, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = refused }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .failed, .saved = false } },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = error.HostReadinessUnconfirmed }, .saved = false, .want = .{ .connection = null, .default_failed = true, .host = .failed, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .saved = .{} } }, .saved = false, .want = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .uncertain = .{ .connection = .{}, .cause = error.InputOutput } } }, .saved = false, .want = .{ .connection = .uncertain, .default_failed = false, .host = .failed, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .saved = false, .want = .{ .connection = .failed, .default_failed = false, .host = .failed, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied, .cleanup = .{ .cause = error.InputOutput, .key_file = .{} } } } }, .saved = false, .want = .{ .connection = .failed_uncleaned, .default_failed = false, .host = .failed, .saved = false } },
    };
    for (&rows) |*row| try std.testing.expectEqual(row.want, row.published.landed(row.saved));
}
